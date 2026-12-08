import CoreGraphics
import Foundation
import ImageIO

/// アニメーション画像(GIF/APNG/WebP/HEICS/AVIF シーケンス)の全フレーム読込。
/// 再生は ReaderView が CAKeyframeAnimation で行う(設計書 §5 描画品質)。
struct AnimatedImage {
    static let candidateExtensions: Set<String> = ["gif", "png", "apng", "webp", "heics", "avif", "avifs"]

    let frames: [CGImage]
    let delays: [Double]

    var duration: Double { delays.reduce(0, +) }

    /// ヘッダのみで複数フレーム(アニメーション)か判定する。
    static func hasMultipleFrames(_ data: Data) -> Bool {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return false }
        return CGImageSourceGetCount(source) > 1
    }

    /// 全コマの復号バイトを均等に割り当てる。範囲外の本は先頭の静止画で表示する。
    static func load(from data: Data, maxPixelSize: Int? = nil,
                     maxFrames: Int = 120, byteLimit: Int = 192 << 20) -> AnimatedImage? {
        let sourceOptions = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, sourceOptions) else { return nil }
        let count = CGImageSourceGetCount(source)
        guard count > 1, count <= maxFrames, byteLimit >= count else { return nil }

        let perFrameLimit = byteLimit / count
        var pixelCap = min(maxPixelSize ?? 2048, 2048)
        var frames: [CGImage] = []
        var delays: [Double] = []
        for index in 0..<count {
            guard !Task.isCancelled, let frame = autoreleasepool(invoking: {
                thumbnail(source: source, index: index, pixelCap: &pixelCap, byteLimit: perFrameLimit)
            }) else { return nil }
            frames.append(frame)
            delays.append(delay(source: source, index: index))
        }
        return AnimatedImage(frames: frames, delays: delays)
    }

    /// 行末のパディングや色深度を含む実サイズから長辺を決め、以降のコマにも使う。
    private static func thumbnail(source: CGImageSource, index: Int,
                                  pixelCap: inout Int, byteLimit: Int) -> CGImage? {
        while pixelCap > 0 {
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: pixelCap,
                kCGImageSourceShouldCacheImmediately: true,
            ]
            guard let frame = CGImageSourceCreateThumbnailAtIndex(source, index, options as CFDictionary),
                  frame.bytesPerRow > 0, frame.height > 0 else { return nil }
            if frame.height <= byteLimit / frame.bytesPerRow { return frame }
            let bytes = Double(frame.bytesPerRow) * Double(frame.height)
            let side = max(frame.width, frame.height)
            pixelCap = min(pixelCap - 1, Int(Double(side) * sqrt(Double(byteLimit) / bytes)))
        }
        return nil
    }

    /// フレーム表示時間。形式別の辞書から unclamped → clamped の順で読む
    private static func delay(source: CGImageSource, index: Int) -> Double {
        let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil)
            as? [CFString: Any] ?? [:]
        let containers: [(CFString, CFString, CFString)] = [
            (kCGImagePropertyGIFDictionary,
             kCGImagePropertyGIFUnclampedDelayTime, kCGImagePropertyGIFDelayTime),
            (kCGImagePropertyPNGDictionary,
             kCGImagePropertyAPNGUnclampedDelayTime, kCGImagePropertyAPNGDelayTime),
            (kCGImagePropertyWebPDictionary,
             kCGImagePropertyWebPUnclampedDelayTime, kCGImagePropertyWebPDelayTime),
            (kCGImagePropertyHEICSDictionary,
             kCGImagePropertyHEICSUnclampedDelayTime, kCGImagePropertyHEICSDelayTime),
            ("{AVIS}" as CFString, "UnclampedDelayTime" as CFString, "DelayTime" as CFString),
        ]
        for (dictionaryKey, unclampedKey, clampedKey) in containers {
            guard let dictionary = properties[dictionaryKey] as? [CFString: Any] else {
                continue
            }
            let value = (dictionary[unclampedKey] as? Double)
                ?? (dictionary[clampedKey] as? Double) ?? 0
            if value > 0 { return max(0.02, value) }
        }
        return 0.1
    }
}
