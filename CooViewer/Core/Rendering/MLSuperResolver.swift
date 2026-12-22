import Accelerate
import CoreGraphics
import CoreML
import CryptoKit
import Foundation
import ImageIO
import os
import UniformTypeIdentifiers

/// 圧縮ノイズ低減「最高」の実体: Real-ESRGAN x4plus anime 6B(CoreML)。
/// アニメ・マンガ絵向けの超解像 GAN で、JPEG ノイズを除去しつつ 4 倍へ
/// 拡大する(その後の表示縮小で実質的な画質向上になる)。waifu2x(強)より
/// 大幅に高品質だが重い(1 タイル 256×256 を約 46ms、1 ページ数秒)。
///
/// モデル(約 9MB)はアプリに同梱せず、「最高」を初回選択して同意した後の
/// **必要時にのみ**本リポジトリのリリース資産(models-1 タグ)から
/// ダウンロードする。元モデルは xinntao/Real-ESRGAN(BSD-3-Clause)で、
/// CoreML への変換は Scripts/convert-realesrgan.py(fp16、PyTorch との
/// パリティ最大誤差 0.003 を確認済み)。
///
/// 処理が重いため結果は HEIC でディスクキャッシュし
/// (Caches/jp.coo.cooViewer/SuperRes/)、サムネイルと同じ保持日数で
/// 起動時にトリムし、書き込み時にも 2GiB の容量 LRU を適用する(設計書 §5)。
/// 未導入・失敗・元画像が大きすぎる場合は nil を
/// 返し、呼び出し側(ImageResampler)が「強」相当へフォールバックする。
actor MLSuperResolver {
    static let shared = MLSuperResolver()

    /// この長辺(px)を超える元画像は処理しない(タイル数と時間が伸び
    /// すぎるため「強」へフォールバックさせる)。十分に大きい画像は
    /// そもそも超解像の恩恵が小さい
    static let maxSourceEdge = 2048
    /// 拡大倍率(モデル固有)
    static let scale = 4
    /// モデル入力の一辺(px。モデル固有)
    static let inputSide = 256
    /// タイル継ぎ目の文脈マージン(入力側 px)。畳み込みの受容野による
    /// タイル端の乱れを、隣接タイルと重ねて捨てることで消す
    static let margin = 8
    /// 1 タイルで確定する内容領域の一辺(入力側 px)
    static let contentSide = inputSide - 2 * margin

    private let installer = MLModelInstaller(
        specification: .init(
            downloadURL: URL(string:
                "https://github.com/shunnag/cooViewer/releases/download/models-1/realesrgan_anime6b_256.mlmodel")!,
            sha256: "d33e0d579cd4deb3595cffa797f57f5aed0ec093ac7d8c86ea0bac088fc8fb63",
            fileName: "realesrgan_anime6b_256.mlmodel"),
        status: MLModelInstallStatus.superResolution)

    /// 暗号化キャッシュ用の鍵(初回にキーチェーンから取得してから保持)。
    /// 一度ロードしたら再取得しない。loaded=true かつ value=nil は「鍵取得不可=
    /// 暗号化キャッシュ無効」を意味し、その場合はメモリのみで動く(平文で書かない)
    private var cacheKeyLoaded = false
    private var cacheKeyValue: SymmetricKey?

    private func diskEncryptionKey() -> SymmetricKey? {
        if !cacheKeyLoaded {
            cacheKeyValue = SuperResCacheKeyStore.loadOrCreateKey()
            cacheKeyLoaded = true
        }
        return cacheKeyValue
    }

    private let diskRoot: URL
    private let diskWriter: DeferredImageWriter
    private let diskRead: (@Sendable (URL) -> CGImage?)?
    private let diskWrite: (@Sendable (CGImage, URL, SymmetricKey?) async throws -> Void)?
    private let upscaleOverride: (@Sendable (CGImage) async -> CGImage?)?
    private let jobs = SRJobQueue()

    init(diskRoot: URL? = nil, diskWriter: DeferredImageWriter = .shared,
         cacheEncryptionKey: SymmetricKey? = nil,
         diskRead: (@Sendable (URL) -> CGImage?)? = nil,
         diskWrite: (@Sendable (CGImage, URL, SymmetricKey?) async throws -> Void)? = nil,
         upscaleOverride: (@Sendable (CGImage) async -> CGImage?)? = nil) {
        cacheKeyLoaded = cacheEncryptionKey != nil
        cacheKeyValue = cacheEncryptionKey
        self.diskRoot = diskRoot ?? Self.cacheDirectory
        self.diskWriter = diskWriter
        self.diskRead = diskRead
        self.diskWrite = diskWrite
        self.upscaleOverride = upscaleOverride
    }

    // MARK: - 導入

    /// モデルを使える状態にする(必要ならダウンロード→検証→コンパイル→ロード)
    @discardableResult
    func ensureModel() async -> Bool {
        await installer.ensureModel() != nil
    }

    // MARK: - 推論

    /// image を 4 倍へ超解像した画像を返す。cacheKey を渡すとディスク
    /// キャッシュを使う(キーは呼び出し側が画像サイズまで含めて一意にする)。
    /// 大きすぎる画像・モデル未導入・失敗時は nil。
    /// 保存済みの画像の読み出しと復号は actor の外で行い、保存が無いときだけ actor に入って推論する。
    /// 1 ページの復号や遅いディスクが、別のページの推論と読み出しを止めないようにする(設計書 §5)
    nonisolated func upscale(_ image: CGImage, cacheKey: String?,
                 encrypted: Bool = false, displaySize: CGSize? = nil,
                 writeGeneration: UUID? = nil,
                 request: SRJobRequest = SRJobRequest()) async -> CGImage? {
        let writeGeneration = writeGeneration ?? diskWriter.generation
        guard !Task.isCancelled, image.width > 0, image.height > 0,
              max(image.width, image.height) <= Self.maxSourceEdge else {
            return nil
        }
        // 暗号化が要る本(パスワード付き書庫)は、キーチェーンのランダム鍵で
        // 暗号化してからディスクに残す(復号済みページを平文で残さない。CWE-312)。
        // 鍵が取得できないときはディスクキャッシュを諦めメモリのみで動く
        // (平文で書き出すことは絶対にしない)。非暗号化本は従来どおり平文。
        let encryptionKey = encrypted ? await diskEncryptionKey() : nil
        let diskKey = (encrypted && encryptionKey == nil) ? nil : cacheKey
        if let diskKey {
            let url = Self.cacheFileURL(for: diskKey, at: diskRoot)
            if let pending = diskWriter.image(at: url) { return pending }
            // 要求の優先度で走らせる。先読みに表示が合流したときの引き上げは request が受け持つ
            let read = diskRead, directory = diskRoot
            if let cached = await ImageResampler.runOffActor(request: request, {
                if let read { return read(url) }
                return Self.readDiskCache(at: url, directory: directory,
                    encryptionKey: encryptionKey, maxPixelSize: Self.decodeCap(for: displaySize))
            }) {
                return cached
            }
        }
        return await infer(image, diskKey: diskKey, encryptionKey: encryptionKey,
                           writeGeneration: writeGeneration, request: request)
    }

    /// 保存済みの画像が無かったページを推論し、結果を遅延保存に渡す
    private func infer(_ image: CGImage, diskKey: String?, encryptionKey: SymmetricKey?,
                       writeGeneration: UUID, request: SRJobRequest) async -> CGImage? {
        // 読み出しの間に同じキーの推論が終わっていたら、その結果を使う
        if let diskKey, let pending = diskWriter.image(at: Self.cacheFileURL(for: diskKey, at: diskRoot)) {
            return pending
        }
        if ProcessInfo.processInfo.environment["COO_TRACE"] != nil {
            NSLog("SR start %@ (%dx%d)", diskKey ?? "-", image.width, image.height)
        }
        let result: CGImage?
        if let upscaleOverride { result = await upscaleOverride(image) }
        else if let loaded = await installer.ensureModel() {
            // 完成画像の返却を次の先読みタイルで遅らせないよう、解放は返却後に行う(設計書 §5)。
            defer { Task { await jobs.finish(request) } }
            if await jobs.nextTile(for: request), !Task.isCancelled {
                result = await runTiled(model: loaded.model, image: image, request: request)
            } else { result = nil }
        } else { result = nil }
        guard !Task.isCancelled, let result else { return nil }
        if let diskKey, Self.prepareDiskCache(at: diskRoot) {
            let directory = diskRoot
            let write = diskWrite
            let destinationURL = Self.cacheFileURL(for: diskKey, at: directory)
            diskWriter.enqueue(result, at: destinationURL,
                               generation: writeGeneration, write: { image, temporary in
                if let write { try await write(image, temporary, encryptionKey) }
                else { try Self.writeDiskCache(image, at: temporary, encryptionKey: encryptionKey) }
            }, didWrite: {
                let writtenBytes = Int64((try? destinationURL.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
                Self.trimDiskCacheAfterWrite(at: directory, addedBytes: writtenBytes)
            })
        }
        if ProcessInfo.processInfo.environment["COO_TRACE"] != nil {
            NSLog("SR done %@", diskKey ?? "-")
        }
        return result
    }

    /// タイル推論の本体(モデルの入出力は変換時と probe で確認済み:
    /// 入力 "input" [1,3,256,256] の 0-1、出力 "output" [1,3,1024,1024])。
    /// 各タイルは周囲 margin px の文脈を含めて推論し、中心の contentSide
    /// 相当だけを出力へ確定する。画像端は端画素の複製で埋める
    private func runTiled(model: MLModel, image: CGImage,
                          request: SRJobRequest) async -> CGImage? {
        let width = image.width
        let height = image.height
        guard let context = CGContext(
                data: nil, width: width, height: height,
                bitsPerComponent: 8, bytesPerRow: width * 4,
                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let sourceData = { () -> UnsafeMutablePointer<UInt8>? in
                  context.draw(image, in: CGRect(x: 0, y: 0,
                                                 width: width, height: height))
                  return context.data?.assumingMemoryBound(to: UInt8.self)
              }() else { return nil }
        // 中断中も生ポインタの所有者を保持し、再開時の解放済み参照を防ぐ(設計書 §7.3)。
        defer { withExtendedLifetime(context) {} }
        let sourceBytesPerRow = width * 4

        let outWidth = width * Self.scale
        let outHeight = height * Self.scale
        let outBytesPerRow = outWidth * 4
        let outBuffer = UnsafeMutableRawPointer.allocate(
            byteCount: outBytesPerRow * outHeight, alignment: 16)
        let out = outBuffer.assumingMemoryBound(to: UInt8.self)

        guard let input = try? MLMultiArray(
            shape: [1, 3, NSNumber(value: Self.inputSide),
                    NSNumber(value: Self.inputSide)],
            dataType: .float32) else {
            outBuffer.deallocate()
            return nil
        }
        let inputPointer = input.dataPointer.assumingMemoryBound(to: Float.self)
        let planeStride = Self.inputSide * Self.inputSide

        for origin in Self.tileOrigins(width: width, height: height) {
            // 表示があればここで実行権を渡す。部分出力と入力は再開まで保持する(設計書 §5)。
            guard await jobs.nextTile(for: request), !Task.isCancelled else {
                outBuffer.deallocate()
                return nil
            }
            // 入力: 内容領域の周囲 margin を含めて集める。画像端は端画素を複製
            for row in 0..<Self.inputSide {
                let sourceY = min(max(origin.y + row - Self.margin, 0), height - 1)
                for column in 0..<Self.inputSide {
                    let sourceX = min(max(origin.x + column - Self.margin, 0),
                                      width - 1)
                    let pixel = sourceY * sourceBytesPerRow + sourceX * 4
                    let position = row * Self.inputSide + column
                    inputPointer[position] = Float(sourceData[pixel]) / 255
                    inputPointer[planeStride + position] =
                        Float(sourceData[pixel + 1]) / 255
                    inputPointer[planeStride * 2 + position] =
                        Float(sourceData[pixel + 2]) / 255
                }
            }
            let tileSucceeded: Bool = autoreleasepool {
                guard let provider = try? MLDictionaryFeatureProvider(
                        dictionary: ["input": MLFeatureValue(multiArray: input)]),
                      let prediction = try? Self.predict(model: model,
                                                         provider: provider),
                      let result = prediction.featureValue(for: "output")?
                          .multiArrayValue else {
                    return false
                }
                Self.writeTile(result, into: out, bytesPerRow: outBytesPerRow,
                               origin: origin, width: width, height: height)
                return true
            }
            guard tileSucceeded else {
                outBuffer.deallocate()
                return nil
            }
        }

        guard !Task.isCancelled else {
            outBuffer.deallocate()
            return nil
        }

        guard let provider = CGDataProvider(
            dataInfo: nil, data: outBuffer,
            size: outBytesPerRow * outHeight,
            releaseData: { _, data, _ in data.deallocate() }) else {
            outBuffer.deallocate()
            return nil
        }
        return CGImage(
            width: outWidth, height: outHeight,
            bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: outBytesPerRow,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: true,
            intent: .defaultIntent)
    }

    /// 同期版 prediction の明示呼び出し(async 文脈では await 版へ解決されて
    /// 非 Sendable の MLModel を送ることになるため、同期関数で束ねる)
    private nonisolated static func predict(
        model: MLModel, provider: MLFeatureProvider) throws -> MLFeatureProvider {
        try model.prediction(from: provider)
    }

    /// 出力タイル([1,3,1024,1024]。Float32/Double 両対応)を出力バッファへ書く。
    ///
    /// GAN はタイル毎に平坦部のトーンがごくわずかに揺れるため、マージンを
    /// 捨ててハードに継ぐだけでは Δ1〜2 階調の帯が内容境界に見える(実測)。
    /// そこで各タイルは内容領域に加えて右・下へ margin 分を余計に書き、
    /// 次のタイルが左・上の同じ幅を前のタイルと**線形フェザーで合成**して
    /// 継ぎ目を消す(処理順は行優先なので左・上は常に書き込み済み)
    static func writeTile(_ result: MLMultiArray,
                          into out: UnsafeMutablePointer<UInt8>,
                          bytesPerRow: Int, origin: (x: Int, y: Int),
                          width: Int, height: Int) {
        let contentWidth = min(contentSide, width - origin.x)
        let contentHeight = min(contentSide, height - origin.y)
        // 右・下への延長幅(ソース px)。画像端では残りに合わせて切り詰める
        let extendRight = min(margin, width - origin.x - contentWidth)
        let extendBottom = min(margin, height - origin.y - contentHeight)
        let outSide = inputSide * scale
        let outMargin = margin * scale
        let planeStride = outSide * outSide
        /// フェザー幅(出力 px)= 前のタイルの延長幅と同じ
        let blend = margin * scale
        // 8bit 量子化では Δ1 階調の段差がフェザー後も 1 本の線として残る。
        // Bayer 8×8 の秩序ディザで丸めを空間分散させて見えなくする
        // (乱数を使わない決定的な処理なので結果は再現可能)
        func component(_ value: Float, _ x: Int, _ y: Int) -> UInt8 {
            let threshold = (Float(bayer8[(y & 7) * 8 + (x & 7)]) + 0.5) / 64
            return UInt8(min(255, max(0, (value * 255 + threshold).rounded(.down))))
        }
        func write(floatPointer: UnsafePointer<Float>? = nil, sample: (Int) -> Float) {
            withUnsafeTemporaryAllocation(of: Float.self, capacity: outSide) { scratch in
                for row in 0..<((contentHeight + extendBottom) * scale) {
                    let outY = origin.y * scale + row
                    let outRow = outY * bytesPerRow
                    let tileRow = (outMargin + row) * outSide
                    // 上端のフェザー重み(最初のタイル行では合成相手がないので 1)
                    let rowWeight = (origin.y > 0 && row < blend)
                        ? Float(row + 1) / Float(blend + 1) : 1
                    let columns = (contentWidth + extendRight) * scale
                    // フェザー帯だけは既存の演算順で合成し、他は連続した平面のまま変換する(設計書 §5)。
                    let scalarColumns = floatPointer == nil || rowWeight < 1
                        ? columns : min(origin.x > 0 ? blend : 0, columns)
                    for column in 0..<scalarColumns {
                        let columnWeight = (origin.x > 0 && column < blend)
                            ? Float(column + 1) / Float(blend + 1) : 1
                        let weight = rowWeight * columnWeight
                        let outX = origin.x * scale + column
                        let position = tileRow + outMargin + column
                        let pixel = outRow + outX * 4
                        if weight >= 1 {
                            out[pixel] = component(sample(position), outX, outY)
                            out[pixel + 1] = component(
                                sample(planeStride + position), outX, outY)
                            out[pixel + 2] = component(
                                sample(planeStride * 2 + position), outX, outY)
                        } else {
                            // 既存(左・上のタイルの延長)と新しい値を線形合成
                            let inverse = 1 - weight
                            out[pixel] = component(
                                sample(position) * weight
                                + Float(out[pixel]) / 255 * inverse, outX, outY)
                            out[pixel + 1] = component(
                                sample(planeStride + position) * weight
                                + Float(out[pixel + 1]) / 255 * inverse, outX, outY)
                            out[pixel + 2] = component(
                                sample(planeStride * 2 + position) * weight
                                + Float(out[pixel + 2]) / 255 * inverse, outX, outY)
                        }
                        out[pixel + 3] = 255
                    }
                    if let floatPointer, scalarColumns < columns {
                        let count = vDSP_Length(columns - scalarColumns)
                        let position = tileRow + outMargin + scalarColumns
                        let pixel = outRow + (origin.x * scale + scalarColumns) * 4
                        let phase = (origin.x * scale + scalarColumns) & 7
                        bayerThresholdRows[outY & 7].withUnsafeBufferPointer { thresholds in
                            var multiplier: Float = 255, low: Float = 0, high: Float = 255
                            for channel in 0..<3 {
                                vDSP_vsma(floatPointer + channel * planeStride + position, 1,
                                          &multiplier, thresholds.baseAddress! + phase, 1,
                                          scratch.baseAddress!, 1, count)
                                vDSP_vclip(scratch.baseAddress!, 1, &low, &high,
                                           scratch.baseAddress!, 1, count)
                                // 切り捨て前に負値を飽和させれば従来の床関数と一致する(設計書 §5)。
                                vDSP_vfixu8(scratch.baseAddress!, 1, out + pixel + channel, 4, count)
                            }
                        }
                        for column in scalarColumns..<columns {
                            out[outRow + (origin.x * scale + column) * 4 + 3] = 255
                        }
                    }
                }
            }
        }
        switch result.dataType {
        case .float32:
            let pointer = result.dataPointer.assumingMemoryBound(to: Float.self)
            write(floatPointer: pointer) { pointer[$0] }
        case .double:
            let pointer = result.dataPointer.assumingMemoryBound(to: Double.self)
            write { Float(pointer[$0]) }
        default:
            break
        }
    }

    /// Bayer 8×8 行列(値 0-63。秩序ディザのしきい値に使う)
    private static let bayer8: [UInt8] = [
         0, 32,  8, 40,  2, 34, 10, 42,
        48, 16, 56, 24, 50, 18, 58, 26,
        12, 44,  4, 36, 14, 46,  6, 38,
        60, 28, 52, 20, 62, 30, 54, 22,
         3, 35, 11, 43,  1, 33,  9, 41,
        51, 19, 59, 27, 49, 17, 57, 25,
        15, 47,  7, 39, 13, 45,  5, 37,
        63, 31, 55, 23, 61, 29, 53, 21,
    ]

    /// 行単位の変換で全位相を参照できる長さを一度だけ用意する(設計書 §5、§7.7)。
    private static let bayerThresholdRows: [[Float]] = (0..<8).map { y in
        (0..<(inputSide * scale + 7)).map { x in
            (Float(bayer8[y * 8 + (x & 7)]) + 0.5) / 64
        }
    }

    /// タイルの左上座標列(内容領域単位。純関数・テスト対象)
    nonisolated static func tileOrigins(width: Int, height: Int)
        -> [(x: Int, y: Int)] {
        guard width > 0, height > 0 else { return [] }
        var origins: [(x: Int, y: Int)] = []
        for y in stride(from: 0, to: height, by: contentSide) {
            for x in stride(from: 0, to: width, by: contentSide) {
                origins.append((x, y))
            }
        }
        return origins
    }

    // MARK: - ディスクキャッシュ(重い処理の再計算を避ける)

    private nonisolated static var cacheDirectory: URL {
        FileManager.default
            .userDomainDirectory(.cachesDirectory)
            .appendingPathComponent("jp.coo.cooViewer/SuperRes")
    }

    /// 超解像ディスクキャッシュの件数・合計バイト(アクティビティ窓向け。
    /// FS 走査。集計 API が無いためここで数える)
    nonisolated static func diskCacheStats(at directory: URL? = nil) -> (count: Int, bytes: Int64) {
        guard let items = try? FileManager.default.contentsOfDirectory(
            at: directory ?? cacheDirectory, includingPropertiesForKeys: [.fileSizeKey]) else {
            return (0, 0)
        }
        var count = 0
        var bytes: Int64 = 0
        for url in items where url.pathExtension == "heic" {
            count += 1
            bytes += Int64((try? url.resourceValues(forKeys: [.fileSizeKey]))?
                .fileSize ?? 0)
        }
        return (count, bytes)
    }

    /// キャッシュファイルの場所(キーのハッシュをファイル名にする)
    nonisolated static func cacheFileURL(for key: String, at directory: URL? = nil) -> URL {
        let digest = SHA256.hash(data: Data(key.utf8)).lowercaseHex
        return (directory ?? cacheDirectory).appendingPathComponent(digest + ".heic")
    }

    /// encryptionKey が非 nil なら暗号化エントリとして読み、復号してからデコードする。
    /// nil なら従来どおり平文 HEIC を読む(非暗号化本)。
    nonisolated static func readDiskCache(at url: URL, directory: URL,
                                         encryptionKey: SymmetricKey?,
                                         maxPixelSize: Int? = nil) -> CGImage? {
        guard prepareDiskCache(at: directory) else { return nil }
        // 未キャッシュは正常系: 先に存在確認しないと ImageIO が
        // 「can't open (fileExists == false)」をコンソールへ吐いて紛らわしい
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let image: CGImage?
        if let encryptionKey {
            // 暗号化エントリ: ファイルを読み復号してから HEIC をデコード。鍵違い・
            // 改竄・旧平文ファイルは復号に失敗するので nil(=ミス扱いで再計算)
            guard let blob = try? Data(contentsOf: url),
                  let heic = SuperResCacheCrypto.open(blob, using: encryptionKey),
                  let source = CGImageSourceCreateWithData(heic as CFData, nil) else {
                return nil
            }
            image = decodeCacheImage(source, maxPixelSize: maxPixelSize)
        } else {
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else {
                return nil
            }
            image = decodeCacheImage(source, maxPixelSize: maxPixelSize)
        }
        guard let image else { return nil }
        // 利用のたびに更新日時を進めて、起動時トリムの対象から外す
        try? FileManager.default.setAttributes(
            [.modificationDate: Date()], ofItemAtPath: url.path)
        return image
    }

    /// encryptionKey が非 nil なら HEIC をメモリ上に作ってから暗号化して書き出す
    /// (平文 HEIC をディスクに一切残さない)。nil なら従来どおり平文で書く。
    nonisolated static func writeDiskCache(_ image: CGImage, at url: URL,
                                          encryptionKey: SymmetricKey?) throws {
        let options = [kCGImageDestinationLossyCompressionQuality: 0.9] as CFDictionary
        if let encryptionKey {
            let heic = NSMutableData()
            guard let destination = CGImageDestinationCreateWithData(
                heic as CFMutableData, UTType.heic.identifier as CFString, 1, nil)
            else { throw CocoaError(.fileWriteUnknown) }
            CGImageDestinationAddImage(destination, image, options)
            // 設計書 §5: 平文 HEIC はメモリだけに置き、暗号化失敗時は保存しない。
            guard CGImageDestinationFinalize(destination),
                  let sealed = SuperResCacheCrypto.seal(heic as Data, using: encryptionKey) else {
                throw CocoaError(.fileWriteUnknown)
            }
            try Task.checkCancellation()
            try sealed.write(to: url)
        } else {
            guard let destination = CGImageDestinationCreateWithURL(
                url as CFURL, UTType.heic.identifier as CFString, 1, nil) else {
                throw CocoaError(.fileWriteUnknown)
            }
            CGImageDestinationAddImage(destination, image, options)
            guard CGImageDestinationFinalize(destination) else { throw CocoaError(.fileWriteUnknown) }
        }
    }

    /// 保存キーは元画像と色空間のまま、復号だけを表示長辺の二倍に絞る(設計書 §5)。
    nonisolated static func decodeCap(for displaySize: CGSize?) -> Int? {
        guard let displaySize else { return nil }
        let edge = max(displaySize.width, displaySize.height)
        guard edge.isFinite, edge > 0 else { return nil }
        return Int(min(CGFloat(Int32.max), ceil(edge * 2)))
    }

    private nonisolated static func decodeCacheImage(_ source: CGImageSource,
                                                     maxPixelSize: Int?) -> CGImage? {
        guard let maxPixelSize else { return CGImageSourceCreateImageAtIndex(source, 0, nil) }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
        ] as CFDictionary)
    }

    /// 設計書 §5: 表示プロファイル別の複製にも共通の容量上限を掛ける。
    nonisolated static let diskCacheByteLimit: Int64 = 2 << 30
    private nonisolated static let maintenanceLock = NSLock()
    private nonisolated static let preparedDirectories = OSAllocatedUnfairLock(initialState: Set<String>())
    private nonisolated static let trackedDirectoryBytes = OSAllocatedUnfairLock(initialState: [String: Int64]())
    private nonisolated static let profileVersionMarker = ".color-profile-key-v1"

    /// 設計書 §5: ハッシュ名から旧キーは復元できないため、初回だけ既存 HEIC を回収する。
    /// 暗号化済みも同じ拡張子である。移行印は年齢トリムの対象から除外する。
    @discardableResult
    nonisolated static func prepareDiskCache(at directory: URL) -> Bool {
        let dirPath = directory.path
        // 既に準備済みのディレクトリは maintenanceLock を取らずに即返す(背景トリムとの競合回避)。
        if preparedDirectories.withLock({ $0.contains(dirPath) }),
           FileManager.default.fileExists(atPath: directory.appendingPathComponent(profileVersionMarker).path) {
            return true
        }
        return maintenanceLock.withLock {
            let manager = FileManager.default
            let marker = directory.appendingPathComponent(profileVersionMarker)
            if manager.fileExists(atPath: marker.path) {
                preparedDirectories.withLock { _ = $0.insert(dirPath) }
                return true
            }
            do {
                try manager.createDirectory(at: directory, withIntermediateDirectories: true)
                let files = try manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
                for file in files where file.pathExtension == "heic" {
                    try manager.removeItem(at: file)
                }
                try Data().write(to: marker, options: .atomic)
                preparedDirectories.withLock { _ = $0.insert(dirPath) }
                return true
            } catch { return false }
        }
    }

    /// 書き込み直後の容量トリム: 既知の合計サイズが上限内なら全件走査を省く。
    private nonisolated static func trimDiskCacheAfterWrite(at directory: URL, addedBytes: Int64) {
        let dirPath = directory.path
        let needsScan = trackedDirectoryBytes.withLock { map -> Bool in
            guard let known = map[dirPath] else { return true }
            let sum = known.addingReportingOverflow(max(0, addedBytes))
            let next = sum.overflow ? Int64.max : sum.partialValue
            if next <= diskCacheByteLimit {
                map[dirPath] = next
                return false
            }
            return true
        }
        if needsScan { trimDiskCache(at: directory) }
    }

    /// 設計書 §5: 利用時に進めた更新日時を LRU として、期限切れと容量超過を回収する。
    nonisolated static func trimDiskCache(at directory: URL, olderThanDays days: Int? = nil,
                                         byteLimit: Int64 = diskCacheByteLimit, now: Date = Date()) {
        guard prepareDiskCache(at: directory) else { return }
        maintenanceLock.withLock {
            let manager = FileManager.default
            guard let children = try? manager.contentsOfDirectory(at: directory,
                includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey]) else { return }
            let cutoff = days.map { now.addingTimeInterval(-Double($0) * 86400) }
            var retained: [(url: URL, date: Date, bytes: Int64)] = []
            var total: Int64 = 0
            for child in children where child.pathExtension == "heic" {
                guard let values = try? child.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
                else { continue }
                let date = values.contentModificationDate ?? .distantPast
                if let cutoff, date < cutoff {
                    do {
                        try manager.removeItem(at: child)
                        continue
                    } catch { }
                }
                let bytes = Int64(max(0, values.fileSize ?? 0))
                retained.append((child, date, bytes))
                let sum = total.addingReportingOverflow(bytes)
                total = sum.overflow ? Int64.max : sum.partialValue
            }
            for entry in retained.sorted(by: { $0.date < $1.date }) where total > max(0, byteLimit) {
                do {
                    try manager.removeItem(at: entry.url)
                    total -= entry.bytes
                } catch { continue }
            }
            if byteLimit == diskCacheByteLimit {
                let finalTotal = total
                trackedDirectoryBytes.withLock { $0[directory.path] = finalTotal }
            }
        }
    }

    /// 起動時は保持日数と容量の両方を検査する。旧キーと複製も同じ上限内に収める(設計書 §5)。
    nonisolated static func trimDiskCache(olderThanDays days: Int) {
        trimDiskCache(at: cacheDirectory, olderThanDays: days)
    }
}
