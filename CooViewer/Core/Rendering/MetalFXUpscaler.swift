import CoreImage
import Foundation
import Metal
import MetalFX
import MetalKit

/// MetalFX Spatial Scaler による拡大(設計書 §5 描画品質)。
/// 1〜2 倍の拡大を GPU の空間アップスケーラで行う。対応外の環境や失敗時は
/// 呼び出し側(ImageResampler)が CG の高品質補間へフォールバックする。
final class MetalFXUpscaler: @unchecked Sendable {
    /// 対応外 GPU だけを恒久的な CG 代替とする。資源不足による初期化失敗は含めない。
    static var deviceIsUnsupported: Bool {
        guard FileDescriptorHeadroom.isAvailable(), let device = MTLCreateSystemDefaultDevice() else { return false }
        return !MTLFXSpatialScalerDescriptor.supportsDevice(device)
    }
    private let device: any MTLDevice
    private let queue: any MTLCommandQueue
    private let loader: MTKTextureLoader
    private let ciContext: CIContext
    let maximumTextureDimension: Int

    /// 入力の転送からコマンドバッファの完了までの GPU の区間を 1 本ずつにする錠。ImageResampler は upscale を
    /// 並行キューで呼ぶが、共有のスケーラを未完了の 2 本のコマンドバッファへエンコードしてよいか、
    /// MTKTextureLoader を並行に呼んでよいかは確かめられていないため、2.0b57(actor の上で 1 本ずつ)と
    /// 同じく直列にする。Core Image による読み出しは錠の外で並行に行う
    private let gpuLock = NSLock()
    /// 2 倍超の段階拡大でも各パスのスケーラを使い回せるよう最大 4 件まで保持する(gpuLock の下でだけ触る)。
    /// 失敗した探索では既存キャッシュを壊さない。
    private var scalerEntries: [(key: String, scaler: any MTLFXSpatialScaler)] = []
    private static let maxCachedScalers = 4

    /// 既定は直接倍率を扱えるデバイスの画質を保つ。倍率制限のあるデバイスの
    /// 複数段経路も同じ実スケーラで検証できるよう、生成可否の境界を注入する。
    private let supportsStep: @Sendable (Int, Int, Int, Int) -> Bool

    init?(supportsStep: @escaping @Sendable (Int, Int, Int, Int) -> Bool = { _, _, _, _ in true }) {
        self.supportsStep = supportsStep
        guard let resources = SharedMetalCI.metalResources(),
              MTLFXSpatialScalerDescriptor.supportsDevice(resources.device) else { return nil }
        self.device = resources.device
        // Apple の Metal Feature Set Tables: Apple10 は 32768、それ以前と Mac2 は 16384。
        // バイト予算に収まる細長い画像でも、長辺超過の texture は assert で停止し得る。
        self.maximumTextureDimension = resources.device.supportsFamily(.apple10) ? 32768 : 16384
        self.queue = resources.queue
        self.loader = MTKTextureLoader(device: resources.device)
        self.ciContext = resources.context
    }

    /// image を target(ピクセル)へ拡大する。拡大でない場合や失敗時は nil。
    /// 目的寸法のスケーラを直接作れない場合は、CGImage への往復を
    /// せず **テクスチャのまま** ≤2 倍ずつ段階適用する(往復すると
    /// MTKTextureLoader のバイト順解釈で色化けするため。回帰テストあり)。
    /// 段階適用も 1 本のコマンドバッファにまとめてエンコードする。
    func upscale(_ image: CGImage, to target: CGSize) -> CGImage? {
        guard let size = BitmapDimensions(target) else { return nil }
        let outWidth = size.width
        let outHeight = size.height
        guard outWidth >= image.width, outHeight >= image.height,
              outWidth > image.width || outHeight > image.height,
              supportsDimensions(image, width: outWidth, height: outHeight) else { return nil }
        guard FileDescriptorHeadroom.isAvailable() else { return nil }

        // MTKTextureLoader は premultipliedFirst(BGRA 系)の CGImage
        // (ImageIO のサムネイルデコード経路など)でバイト順を誤読するため、
        // 既知の RGBA8 形式へ正規化してから渡す(回帰テストあり)。
        // 既に RGBA8/premultipliedLast/既定バイト順ならフル再描画を省き、バイトのまま転送する。
        // Core Image で入力テクスチャへ描くと色の変換の往復で画素が少し動き、MetalFX の鮮鋭化で
        // 数十階調に広がるため使わない(2.0b57 と同じ画素。回帰テストあり)
        let alreadyRGBA8 = image.bitsPerComponent == 8
            && image.bitsPerPixel == 32
            && image.alphaInfo == .premultipliedLast
            && image.bitmapInfo.intersection(.byteOrderMask) == []
            && image.colorSpace?.model == .rgb
        let normalized: CGImage
        if alreadyRGBA8 {
            normalized = image
        } else if let redrawn = ImageResampler.cgResample(
            image, width: image.width, height: image.height) {
            normalized = redrawn
        } else {
            return nil
        }
        guard let output = scale(normalized, outputWidth: outWidth, outputHeight: outHeight) else { return nil }

        // CMYK / Gray を RGB へ正規化した後は、その色空間を使う。
        // 元の非 RGB 空間を RGBA texture / bitmap へ指定すると描画が失敗する。
        let colorSpace = normalized.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB)!
        guard var ciImage = CIImage(mtlTexture: output, options: [.colorSpace: colorSpace])
        else { return nil }
        // MTLTexture 由来の CIImage は上下反転している(MTKTextureLoader は画像の上端をテクスチャの先頭に置く)
        ciImage = ciImage.transformed(
            by: CGAffineTransform(scaleX: 1, y: -1)
                .translatedBy(x: 0, y: -ciImage.extent.height))
        // createCGImage はテクスチャのピクセルフォーマット解釈で色化けし得るため、
        // 明示的に RGBA8 としてレンダリングして CGImage を組み立てる
        // 出力バッファは malloc 領域へ直接レンダリングし、CGImage に所有権ごと
        // 渡す(従来は [UInt8] → Data → CFData で全画素を 2 回コピーしていた)
        return BitmapRendering.render(ciImage, context: ciContext, size: size, colorSpace: colorSpace)
    }

    // MARK: - 内部

    func supportsDimensions(_ image: CGImage, width: Int, height: Int) -> Bool {
        width > 0 && height > 0 && width <= maximumTextureDimension && height <= maximumTextureDimension
            && image.width <= maximumTextureDimension && image.height <= maximumTextureDimension
    }

    /// 正規化済みの画像をテクスチャへ転送し、目標の大きさまで拡大した完了済みのテクスチャを返す。
    /// まず目標サイズへの単発適用を試し、スケーラを作れなければ ≤2 倍ずつ段階適用する
    private func scale(_ normalized: CGImage, outputWidth: Int, outputHeight: Int) -> (any MTLTexture)? {
        gpuLock.lock()
        defer { gpuLock.unlock() }
        guard let input = try? loader.newTexture(cgImage: normalized, options: [
            .textureUsage: NSNumber(value: MTLTextureUsage.shaderRead.rawValue),
            .textureStorageMode: NSNumber(value: MTLStorageMode.private.rawValue),
            .SRGB: false,
        ]), let commandBuffer = queue.makeCommandBuffer() else { return nil }

        var current: any MTLTexture = input
        while current.width < outputWidth || current.height < outputHeight {
            let stepWidth: Int
            let stepHeight: Int
            let stepScaler: any MTLFXSpatialScaler
            if let direct = acquireScaler(inputWidth: current.width, inputHeight: current.height,
                                          outputWidth: outputWidth, outputHeight: outputHeight,
                                          format: current.pixelFormat) {
                stepWidth = outputWidth
                stepHeight = outputHeight
                stepScaler = direct
            } else {
                stepWidth = min(outputWidth, current.width * 2)
                stepHeight = min(outputHeight, current.height * 2)
                guard let fallback = acquireScaler(inputWidth: current.width, inputHeight: current.height,
                                                   outputWidth: stepWidth, outputHeight: stepHeight,
                                                   format: current.pixelFormat) else { return nil }
                stepScaler = fallback
            }
            let outDescriptor = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: current.pixelFormat, width: stepWidth, height: stepHeight, mipmapped: false)
            outDescriptor.usage = [.renderTarget, .shaderRead]
            outDescriptor.storageMode = .private
            guard let next = device.makeTexture(descriptor: outDescriptor) else { return nil }

            stepScaler.colorTexture = current
            stepScaler.inputContentWidth = current.width
            stepScaler.inputContentHeight = current.height
            stepScaler.outputTexture = next
            stepScaler.encode(commandBuffer: commandBuffer)
            // エンコード直後にテクスチャ参照を外し、キャッシュしたスケーラがプライベート VRAM を持ち続けないようにする
            stepScaler.colorTexture = nil
            stepScaler.outputTexture = nil
            current = next
        }

        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()
        guard commandBuffer.status == .completed else { return nil }
        return current
    }

    /// スケーラ生成は高価なため、同一サイズ構成の間は使い回す(失敗時は既存キャッシュを保つ)。gpuLock の下で呼ぶ
    private func acquireScaler(inputWidth: Int, inputHeight: Int,
                               outputWidth: Int, outputHeight: Int,
                               format: MTLPixelFormat) -> (any MTLFXSpatialScaler)? {
        guard supportsStep(inputWidth, inputHeight, outputWidth, outputHeight) else { return nil }
        let key = "\(inputWidth)x\(inputHeight)->\(outputWidth)x\(outputHeight)-\(format.rawValue)"
        if let index = scalerEntries.firstIndex(where: { $0.key == key }) {
            let entry = scalerEntries.remove(at: index)
            scalerEntries.append(entry)
            return entry.scaler
        }
        guard FileDescriptorHeadroom.isAvailable() else { return nil }
        let descriptor = MTLFXSpatialScalerDescriptor()
        descriptor.inputWidth = inputWidth
        descriptor.inputHeight = inputHeight
        descriptor.outputWidth = outputWidth
        descriptor.outputHeight = outputHeight
        descriptor.colorTextureFormat = format
        descriptor.outputTextureFormat = format
        descriptor.colorProcessingMode = .perceptual
        guard let created = descriptor.makeSpatialScaler(device: device) else { return nil }
        if scalerEntries.count >= Self.maxCachedScalers { scalerEntries.removeFirst() }
        scalerEntries.append((key, created))
        return created
    }
}
