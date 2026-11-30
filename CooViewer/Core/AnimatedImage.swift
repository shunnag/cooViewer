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

    /// 複数フレームを持つ場合のみ返す。メモリ保護のためフレーム数・解像度・
    /// 合計デコードバイト数(既定 192 MiB)に上限を設ける。
    static func load(from data: Data, maxPixelSize: Int? = nil,
                     maxFrames: Int = 120,
                     maxTotalBytes: Int = 192 << 20) -> AnimatedImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else {
            return nil
        }
        let count = CGImageSourceGetCount(source)
        guard count > 1 else { return nil }

        let pixelCap = min(maxPixelSize ?? 2048, 2048)
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: pixelCap,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        var frames: [CGImage] = []
        var delays: [Double] = []
        var totalBytes = 0
        for index in 0..<min(count, maxFrames) {
            guard let frame = CGImageSourceCreateThumbnailAtIndex(
                source, index, options as CFDictionary) else { continue }
            let frameBytes = frame.bytesPerRow * frame.height
            if !frames.isEmpty, totalBytes + frameBytes > maxTotalBytes { break }
            totalBytes += frameBytes
            frames.append(frame)
            delays.append(delay(source: source, index: index))
        }
        guard frames.count > 1 else { return nil }
        return AnimatedImage(frames: frames, delays: delays)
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
