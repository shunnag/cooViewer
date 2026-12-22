import Accelerate
import CoreGraphics
import Foundation
import ImageIO

// ページの受け付け(設計書 §5): どのファイルを処理するか、エンジンへ渡す輝度、処理済みのページの縮小。
// 1 画素ずつの処理はすべてここに置く(アプリの Debug 構成は最適化なしで、そこで回すと遅いため)。
//
// 判定の順(先に決まったものを返す。デコードの前に決まる理由ほど先に調べる):
//   ImageIO で開けない・フレームが 1 つでない → format
//   辺が 128 px 未満 → small
//   EXIF の向きが 1 以外 → orientation(エンジンは保存されたラスタをそのまま扱い、向きを変えた見え方で
//     確かめていないため)
//   深さが 8 bit 以外、色モデルがグレーと RGB 以外 → format
//   画素数が maxPixels を超える → tooLarge
//   幅 / 高さが 0.5〜1.6 の外 → aspect(画素から距離への換算はページの高さを 173 mm とみなす。単ページと
//     1 枚の見開きでは成り立つが、縦長の帯や横長のパノラマでは成り立たず、強くまとめすぎるため)
//   HDR のゲインマップ → format
//   デコードしてから: 8 bit でない・HDR の色空間・グレーと RGB と索引色以外 → format、不透明でない画素 → transparency、
//     色のあるページ → colour。
//
// 輝度と色の判定は検証済みの実装と同じ規則・同じ呼び出しで行う:
//   デコードは CGImageSourceCreateImageAtIndex(ShouldCacheImmediately だけ。表示先の色変換も縮小もしない)。
//   ヘッダを読んだソースとは別の、何も問い合わせていないソースでデコードする。同じソースで先に
//   CGImageSourceCopyPropertiesAtIndex やゲインマップの問い合わせをすると、JPEG によってはデコード結果が
//   ±1 変わる(実測)。検証済みの実装とアプリの上限なしの経路(ImageDecoding の最後の分岐)は問い合わせずに
//   デコードする。上限ありの経路は先にヘッダを読むので、素通しの raw はそちらとは一致しないことがある。
//   ヘッダの色モデルがグレーのページだけは、同じく何も問い合わせていないソースから ShouldCache を切った
//   遅延デコードの画像を作り、輝度の領域へ描く中でデコードする(全面のデコード結果を ImageIO が malloc に
//   作らないため。設計書 §5。輝度・判定・raw が従来の呼び出しと同じになることをコーパスの全ページで確かめた)。
//   輝度: 8 bit・不透明・1 チャンネルで色空間の名前が Generic Gray Gamma 2.2 の画像は標本のバイトをそのまま使う
//     (同じ形式・同じ色空間の文脈へ等倍で描いて得る)。
//     それ以外は 0 で埋めた 8 bit sRGB RGBA(premultipliedLast)の文脈へ描き直し、
//     Y = (299 R + 587 G + 114 B + 500) / 1000 を整数で求める。
//   色: ヘッダの色モデルがグレー、または不透明な 1 チャンネルのデコードは色なし。それ以外は同じ描き直しの上で
//     max - min >= 32 の画素の割合が 0.5% を超えれば色あり。描き直しは 1 回で、輝度・色・透明度に使う。
//
// 完成画像の色(設計書 §5。変えるのは明るさだけで、ファイルの色は保つ):
//   1 チャンネルのグレーのソース(ヘッダの色モデルがグレー、または不透明な 1 チャンネルのデコード)は
//     グレーの L' にする。描き直しは輝度を求めたら手放す。
//   それ以外(RGB と索引色)で色なしと判定したページは、描き直しをページに持たせて recolour まで保ち、
//     各画素に輝度の差 d = L' - L を足した sRGB の RGB にする(PageOutput.swift)。薄い色のインクで刷った
//     ページや、黄ばんだ紙のページの色を灰色にしないため。

enum PageInput {
    static func prepare(_ data: Data, maxPixels: Int) throws -> PrintAppearancePreparation {
        guard let (source, header) = readHeader(data) else { return .passThrough(.format, raw: nil) }
        if let verdict = header.verdict(maxPixels: maxPixels) { return .passThrough(verdict, raw: nil) }
        if hasGainMap(source) { return .passThrough(.format, raw: nil) }
        let width = header.width, height = header.height, headerGray = header.isGray
        // ヘッダがグレーのページは遅延デコードの画像から輝度の領域へ直接描く(デコードはその描画の中で起き、
        // ImageIO が全面のデコード結果を malloc に作らない。手放したそれが large-entry キャッシュに残るため。
        // 設計書 §5)。グレーのページは色で素通しにならないので、素通しの raw が要るのはまれな透明度・形式の
        // ときだけで、そのときは従来と同じ呼び出しでデコードし直す。RGB のヘッダのページは色のページとして
        // 素通しになりうる(raw を表示に使う)ので、従来どおり先にデコードする
        let options = (headerGray ? [kCGImageSourceShouldCache: false]
            : [kCGImageSourceShouldCacheImmediately: true]) as CFDictionary
        guard let decoder = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(decoder, 0, options) else {
            return .passThrough(.format, raw: nil)
        }
        func raw() -> CGImage? { headerGray ? fullDecode(data) : image }
        if let verdict = decodedVerdict(image, width: width, height: height) {
            return .passThrough(verdict, raw: raw())
        }
        if let luma = try directLuma(image) {
            return .ready(PrintAppearancePage(checked: luma, width: width, height: height))
        }
        switch try redrawnLuma(image, mayBeColour: !headerGray && !isOpaqueOneChannel(image)) {
        case .transparent:
            return .passThrough(.transparency, raw: raw())
        case .colour:
            return .passThrough(.colour, raw: raw())
        case .luma(let luma, let redraw):
            return .ready(PrintAppearancePage(checked: luma, width: width, height: height, redraw: redraw))
        }
    }

    /// 何も問い合わせていない新しいソースからの全面のデコード(ShouldCacheImmediately だけ。素通しの raw)
    static func fullDecode(_ data: Data) -> CGImage? {
        guard let decoder = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(decoder, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
    }

    /// 作業域の予約に使う大きさ(PrintAppearance.reservationSize)。ゲインマップの問い合わせはしない
    /// (まれな HDR の画像で予約が無駄になるだけで、判定は prepare が行う)
    static func reservationSize(_ data: Data, maxPixels: Int) -> (width: Int, height: Int, grayHeader: Bool)? {
        guard let (_, header) = readHeader(data), header.verdict(maxPixels: maxPixels) == nil else { return nil }
        return (header.width, header.height, header.isGray)
    }

    /// ヘッダから読む判定の材料。prepare と予約の大きさが同じ判定を使う
    struct HeaderFacts {
        let width: Int
        let height: Int
        /// EXIF の向き(無ければ 1)
        let orientation: Int
        /// 1 成分のビット数(無ければ 8 とみなし、デコードした画像で確かめる)
        let depth: Int
        /// 色モデル(無ければ nil。デコードした画像で確かめる)
        let model: String?

        /// 幅か高さが無ければ nil
        init?(_ properties: [CFString: Any]) {
            func number(_ key: CFString) -> Int? { (properties[key] as? NSNumber)?.intValue }
            guard let width = number(kCGImagePropertyPixelWidth), let height = number(kCGImagePropertyPixelHeight),
                  width > 0, height > 0 else { return nil }
            self.width = width
            self.height = height
            orientation = number(kCGImagePropertyOrientation) ?? 1
            depth = number(kCGImagePropertyDepth) ?? 8
            model = properties[kCGImagePropertyColorModel] as? String
        }

        var isGray: Bool { model == (kCGImagePropertyColorModelGray as String) }

        /// デコードせずに決まる素通しの理由(ゲインマップを除く。先に決まったものを返す)
        func verdict(maxPixels: Int) -> PrintAppearancePassReason? {
            if min(width, height) < N { return .small }
            if orientation != 1 { return .orientation }
            if depth != 8 { return .format }
            if let model, !isGray, model != (kCGImagePropertyColorModelRGB as String) { return .format }
            let (pixels, overflow) = width.multipliedReportingOverflow(by: height)
            if overflow || pixels > maxPixels { return .tooLarge }
            return isAcceptedAspect(width: width, height: height) ? nil : .aspect
        }
    }

    /// 新しいソースを作ってヘッダを読む。読めない・フレームが 1 つでない・大きさが無いなら nil。
    /// 返すソースは問い合わせ済みなので、デコードには使わない(先頭の説明を参照)
    private static func readHeader(_ data: Data) -> (source: CGImageSource, facts: HeaderFacts)? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetCount(source) == 1,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let facts = HeaderFacts(properties) else { return nil }
        return (source, facts)
    }

    /// HDR のゲインマップがあるか
    private static func hasGainMap(_ source: CGImageSource) -> Bool {
        CGImageSourceCopyAuxiliaryDataInfoAtIndex(source, 0, kCGImageAuxiliaryDataTypeHDRGainMap) != nil
            || CGImageSourceCopyAuxiliaryDataInfoAtIndex(source, 0, kCGImageAuxiliaryDataTypeISOGainMap) != nil
    }

    /// 幅 / 高さが 0.5 以上 1.6 以下(整数で比べるので境界は厳密)
    static func isAcceptedAspect(width: Int, height: Int) -> Bool {
        2 * width >= height && 5 * width <= 8 * height
    }

    /// デコードした画像で決まる素通しの理由(透明度と色は描き直しで調べる)
    static func decodedVerdict(_ image: CGImage, width: Int, height: Int) -> PrintAppearancePassReason? {
        guard image.width == width, image.height == height, image.bitsPerComponent == 8,
              image.bitmapInfo.intersection(.floatComponents).isEmpty,
              let space = image.colorSpace else { return .format }
        if space.isHDR() || CGColorSpaceUsesITUR_2100TF(space) { return .format }
        switch space.model {
        case .monochrome, .rgb:
            return nil
        case .indexed:
            let base = space.baseColorSpace?.model
            return base == .monochrome || base == .rgb ? nil : .format
        default:
            return .format
        }
    }

    /// 不透明な 1 チャンネルの画像(アプリのグレーの判定と同じ)。描き直しても無彩色のままなので色を数えない
    static func isOpaqueOneChannel(_ image: CGImage) -> Bool {
        image.colorSpace?.model == .monochrome && image.alphaInfo == .none
            && image.bitsPerComponent <= 8 && image.bitsPerPixel == image.bitsPerComponent
    }

    /// 8 bit・不透明・1 チャンネル・Generic Gray Gamma 2.2 の画像の標本のバイト(行の詰め物を除く)。
    /// この画像を sRGB へ描き直すと v はそのまま v になるので、描き直しと同じ輝度になる。
    /// 輝度は仮想記憶の領域に置き(設計書 §5)、同じ形式・同じ色空間の文脈へ等倍で描いて得る: 色の変換も
    /// 補間も起きないので標本のバイトそのものになり(コーパスの全ページで確かめた)、遅延デコードの画像では
    /// デコードがこの描画の中で起きる
    static func directLuma(_ image: CGImage) throws -> PageBuffer? {
        guard image.bitsPerComponent == 8, image.bitsPerPixel == 8, image.alphaInfo == .none,
              let space = image.colorSpace, space.model == .monochrome,
              (space.name as String?) == (CGColorSpace.genericGrayGamma2_2 as String),
              image.bitmapInfo.intersection(.floatComponents).isEmpty else { return nil }
        let w = image.width, h = image.height
        let out = try PageBuffer(byteCount: w * h)
        // 文脈は領域を保持しないので、描き終えるまで持ち主を保つ(戻り値で保たれる)
        guard let context = CGContext(data: out.base, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                                      space: space, bitmapInfo: CGImageAlphaInfo.none.rawValue) else {
            throw PrintAppearanceError.allocationFailed("輝度の文脈 \(w)x\(h)")
        }
        context.interpolationQuality = .none
        context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return out
    }

    enum Redrawn {
        /// 輝度と、色を戻すための描き直し(mayBeColour のときだけ。グレーのソースは nil)
        case luma(PageBuffer, SRGBRedraw?)
        case colour
        case transparent
    }

    /// sRGB RGBA へ 1 回描き直し、透明度・輝度・色を調べる。mayBeColour(RGB のソース)で色なしなら、
    /// 完成画像の色に使うので描き直しを返す。
    /// 描き直しと輝度は仮想記憶の領域に置く(設計書 §5)。行のバイト数は、文脈に領域を任せたときに
    /// CoreGraphics が選ぶ値(4 * 幅を 32 バイトに揃えたもの)と同じにし、描き方を変えない
    static func redrawnLuma(_ image: CGImage, mayBeColour: Bool) throws -> Redrawn {
        let w = image.width, h = image.height
        let bpr = (w * 4 + 31) & ~31
        let buffer = try PageBuffer(byteCount: bpr * h)
        // 文脈は領域を保持しないので、描いて読み終えるまで持ち主を保つ
        defer { withExtendedLifetime(buffer) {} }
        guard let sRGB = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: buffer.base, width: w, height: h, bitsPerComponent: 8, bytesPerRow: bpr,
                                      space: sRGB, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            throw PrintAppearanceError.allocationFailed("描き直しの文脈 \(w)x\(h)")
        }
        let base = buffer.bytes
        context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        let hasAlpha: Bool
        switch image.alphaInfo {
        case .none, .noneSkipFirst, .noneSkipLast: hasAlpha = false
        default: hasAlpha = true
        }
        if hasAlpha {
            for y in 0..<h {
                let row = base + y * bpr
                for x in 0..<w where row[x * 4 + 3] != 255 { return .transparent }
            }
        }
        let level = UInt8(Params.printAppearance.colourLevel)
        let out = try PageBuffer(byteCount: w * h)
        var colourPixels = 0
        let totalPixels = Double(w * h)
        let colourFrac = Params.printAppearance.colourFrac
        let op = out.bytes
        for y in 0..<h {
            let row = base + y * bpr
            let outRow = op + y * w
            guard mayBeColour else {
                lumaRow(row, to: outRow, width: w)
                continue
            }
            colourPixels += lumaRow(row, to: outRow, width: w, countingSpread: level)
            // カラーページは閾値を超えた行で即座に打ち切り、残りの画素走査と仮想記憶フォルトを省く。
            if Double(colourPixels) / totalPixels > colourFrac { return .colour }
        }
        return .luma(out, mayBeColour ? SRGBRedraw(buffer: buffer, bytesPerRow: bpr, width: w, height: h) : nil)
    }

    // 1 行の輝度と色の画素の数。行の中は SIMD になる形に保つ(cooViewer-b4xr.12。13.4 MP の輝度と色で
    // 11.2 → 3.8 ms): 32 bit で計算し、UInt8 への変換と引き算は範囲の検査を付けない(検査の分岐が残ると
    // 1 画素ずつの処理になる。輝度は (255000 + 500) / 1000 = 255 以下、max >= min なので検査は要らない)。
    // 色の画素は輝度と同じ走査で数える: 数えるだけの走査に分けると SIMD にならず、分ける前より遅かった(実測)

    /// 1 画素の輝度 Y = (299 R + 587 G + 114 B + 500) / 1000
    @inline(__always)
    private static func luma(_ r: UInt8, _ g: UInt8, _ b: UInt8) -> UInt8 {
        // 式を分ける: 1 つの式のままだと Xcode 26 の型検査が時間切れになる(値は同じ)
        let red = UInt32(r), green = UInt32(g), blue = UInt32(b)
        let weighted: UInt32 = 299 * red + 587 * green + 114 * blue + 500
        return UInt8(truncatingIfNeeded: weighted / 1000)
    }

    /// RGBA の 1 行の輝度
    static func lumaRow(_ row: UnsafePointer<UInt8>, to out: UnsafeMutablePointer<UInt8>, width: Int) {
        for x in 0..<width {
            let p = row + x * 4
            out[x] = luma(p[0], p[1], p[2])
        }
    }

    /// RGBA の 1 行の輝度と、max - min が level 以上の画素の数
    static func lumaRow(_ row: UnsafePointer<UInt8>, to out: UnsafeMutablePointer<UInt8>, width: Int,
                        countingSpread level: UInt8) -> Int {
        var count: UInt32 = 0
        for x in 0..<width {
            let p = row + x * 4
            let r = p[0], g = p[1], b = p[2]
            out[x] = luma(r, g, b)
            if max(r, g, b) &- min(r, g, b) >= level { count &+= 1 }
        }
        return Int(count)
    }

    // MARK: - 縮小

    static func reduce(_ page: PrintAppearanceGray, width: Int, height: Int) throws -> PrintAppearanceGray {
        guard width > 0, height > 0 else { throw PrintAppearanceError.invalidPage("縮小先の大きさ \(width)x\(height)") }
        if width == page.width && height == page.height { return page }
        let rowBytes = PrintAppearanceGray.alignedRowBytes(width)
        let pixels = try resampled(page.pixels, width: page.width, height: page.height, rowBytes: page.bytesPerRow,
                                   toWidth: width, height: height, rowBytes: rowBytes, with: vImageScale_Planar8)
        return PrintAppearanceGray(width: width, height: height, bytesPerRow: rowBytes, pixels: pixels,
                                   changed: page.changed)
    }

    /// vImageScale_Planar8 と vImageScale_ARGB8888 の形
    typealias VImageScale = (UnsafePointer<vImage_Buffer>, UnsafePointer<vImage_Buffer>, UnsafeMutableRawPointer?,
                             vImage_Flags) -> vImage_Error

    /// 高品質の再標本化。グレーと RGB の縮小が画素の形に合う scale を渡して使う。
    /// 出力と vImage の一時領域は仮想記憶に置く(設計書 §5。一時領域を渡しても結果は同じ)
    static func resampled(_ pixels: Data, width: Int, height: Int, rowBytes: Int, toWidth: Int, height toHeight: Int,
                          rowBytes toRowBytes: Int, with scale: VImageScale) throws -> Data {
        try PageMemory.zeroedData(byteCount: toRowBytes * toHeight) { dst in
            let error = pixels.withUnsafeBytes { src in
                var s = vImage_Buffer(data: UnsafeMutableRawPointer(mutating: src.baseAddress!),
                                      height: vImagePixelCount(height), width: vImagePixelCount(width), rowBytes: rowBytes)
                var d = vImage_Buffer(data: dst, height: vImagePixelCount(toHeight), width: vImagePixelCount(toWidth),
                                      rowBytes: toRowBytes)
                let flags = vImage_Flags(kvImageHighQualityResampling)
                return withScaleTemp(scale(&s, &d, nil, flags | vImage_Flags(kvImageGetTempBufferSize))) {
                    scale(&s, &d, $0, flags)
                }
            }
            guard error == kvImageNoError else { throw PrintAppearanceError.allocationFailed("vImageScale: \(error)") }
        }
    }

    /// vImageScale の一時領域を仮想記憶に用意して scale を呼ぶ。size は kvImageGetTempBufferSize の答え
    /// (負なら誤りの番号として返す。0 なら一時領域なしで呼ぶ)
    private static func withScaleTemp(_ size: vImage_Error, _ scale: (UnsafeMutableRawPointer?) -> vImage_Error) -> vImage_Error {
        guard size > 0 else { return size < 0 ? size : scale(nil) }
        guard let temp = try? PageBuffer(byteCount: size) else { return vImage_Error(kvImageMemoryAllocationError) }
        return withExtendedLifetime(temp) { scale(temp.base) }
    }
}
