import CoreImage
import Metal
import MetalFX
import MetalKit
import os
import XCTest
@testable import cooViewer

/// MetalFX の拡大(補間 高 以上)の画素が 2.0b57 と変わらないことの検査。2.0b57 は RGBA8 premultipliedLast の
/// RGB をバイトのまま MTKTextureLoader で転送し、それ以外の形式は CG で RGBA8 に描き直してから転送していた。
/// Core Image で入力テクスチャへ描くと色の変換の往復で入力が少し動き、MetalFX の鮮鋭化で広がる
/// (スナップショットで 4〜9% の画素、最大 26〜37 階調)。参照は 2.0b57 の手順をそのまま写したもので、
/// 細かい模様と雑音の画像で比べる(一様な色では違いが出ない)
final class MetalFXUpscalerParityTests: XCTestCase {
    /// sRGB と Display P3 の不透明、半透明(premultipliedLast)、BGRA(premultipliedFirst)、グレーの入力が、
    /// 1.5 倍と 2 倍超の直接対応時のどちらでも 2.0b57 の手順と 1 階調以内で一致する
    func testUpscaleMatchesTheB57Recipe() throws {
        guard let upscaler = MetalFXUpscaler() else { throw XCTSkip("MetalFX が使えない環境") }
        let reference = try XCTUnwrap(B57Reference())
        let sRGB = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let p3 = try XCTUnwrap(CGColorSpace(name: CGColorSpace.displayP3))
        let inputs: [(String, CGImage)] = [
            ("sRGB 不透明", try Self.rgbaImage(width: 96, height: 72, space: sRGB, translucent: false, seed: 1)),
            ("P3 不透明", try Self.rgbaImage(width: 96, height: 72, space: p3, translucent: false, seed: 2)),
            ("sRGB 半透明", try Self.rgbaImage(width: 96, height: 72, space: sRGB, translucent: true, seed: 3)),
            ("BGRA", try Self.bgraImage(width: 96, height: 72, seed: 4)),
            ("グレー", try Self.grayImage(width: 96, height: 72, seed: 5)),
        ]
        for (name, image) in inputs {
            for target in [CGSize(width: 144, height: 108), CGSize(width: 300, height: 225)] {
                let actual = try XCTUnwrap(upscaler.upscale(image, to: target), "\(name) \(target)")
                let expected = try XCTUnwrap(reference.upscale(image, to: target), "\(name) \(target)")
                XCTAssertEqual(actual.width, expected.width)
                XCTAssertEqual(actual.height, expected.height)
                XCTAssertEqual(actual.colorSpace?.name, expected.colorSpace?.name, "\(name) \(target)")
                let difference = try Self.difference(actual, expected)
                print("MetalFXUpscalerParityTests: \(name) \(Int(target.width))x\(Int(target.height)) "
                      + "差のある画素 \(difference.pixels) / 最大 \(difference.max)")
                XCTAssertLessThanOrEqual(difference.max, 1, "\(name) \(target): 差のある画素 \(difference.pixels)")
            }
        }
    }

    /// 同じ画像を同じインスタンスで並行に拡大しても、順に拡大したときと同じバイトになる
    /// (スケーラのキャッシュを複数の呼び出しが共有するため。ImageResampler は並行キューから呼ぶ)
    func testConcurrentUpscalesMatchSerialOnes() throws {
        guard let upscaler = MetalFXUpscaler() else { throw XCTSkip("MetalFX が使えない環境") }
        let sRGB = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let image = try Self.rgbaImage(width: 96, height: 72, space: sRGB, translucent: false, seed: 6)
        let targets = [CGSize(width: 144, height: 108), CGSize(width: 300, height: 225)]
        var serial: [[UInt8]] = []
        for target in targets {
            serial.append(try Self.bytes(try XCTUnwrap(upscaler.upscale(image, to: target))))
        }
        let rounds = 8
        let results = OSAllocatedUnfairLock(initialState: [Int: [UInt8]]())
        DispatchQueue.concurrentPerform(iterations: rounds * targets.count) { @Sendable index in
            guard let output = upscaler.upscale(image, to: targets[index % targets.count]),
                  let bytes = try? Self.bytes(output) else { return }
            results.withLock { $0[index] = bytes }
        }
        let concurrent = results.withLock { $0 }
        XCTAssertEqual(concurrent.count, rounds * targets.count, "並行の拡大が失敗した")
        for (index, bytes) in concurrent {
            XCTAssertEqual(bytes, serial[index % targets.count], "\(index)")
        }
    }

    func testThreeRealMetalFXEncodesMatchSeparateCommandBuffers() throws {
        let accepted = OSAllocatedUnfairLock(initialState: [[Int]]())
        guard let upscaler = MetalFXUpscaler(supportsStep: { w, h, outW, outH in
            let allowed = outW <= w * 2 && outH <= h * 2
            if allowed { accepted.withLock { $0.append([outW, outH]) } }
            return allowed
        }) else { throw XCTSkip("MetalFX が使えない環境") }
        let reference = try XCTUnwrap(B57Reference())
        let image = try Self.rgbaImage(width: 64, height: 48, space: XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB)),
                                      translucent: true, seed: 5)
        let size = CGSize(width: 320, height: 216)
        let actual = try Self.bytes(XCTUnwrap(upscaler.upscale(image, to: size)))
        let expected = try Self.bytes(XCTUnwrap(reference.upscale(image, to: size, maximumStep: 2)))
        XCTAssertEqual(accepted.withLock { $0 }, [[128, 96], [256, 192], [320, 216]])
        XCTAssertEqual(actual.count, expected.count)
        XCTAssertLessThanOrEqual(zip(actual, expected).map { abs(Int($0) - Int($1)) }.max() ?? 0, 1)
    }

    // MARK: - 2.0b57 の手順

    /// 2.0b57 の MetalFXUpscaler.upscale の写し(手順と設定を変えない。段階ごとにコマンドバッファを完了させる)
    private final class B57Reference {
        private let device: any MTLDevice
        private let queue: any MTLCommandQueue
        private let loader: MTKTextureLoader
        private let ciContext: CIContext

        init?() {
            guard let device = MTLCreateSystemDefaultDevice(),
                  MTLFXSpatialScalerDescriptor.supportsDevice(device),
                  let queue = device.makeCommandQueue() else { return nil }
            self.device = device
            self.queue = queue
            loader = MTKTextureLoader(device: device)
            ciContext = CIContext(mtlDevice: device, options: [.cacheIntermediates: false])
        }

        func upscale(_ image: CGImage, to target: CGSize, maximumStep: Int? = nil) -> CGImage? {
            guard let size = BitmapDimensions(target) else { return nil }
            let alreadyRGBA8 = image.bitsPerComponent == 8
                && image.bitsPerPixel == 32
                && image.alphaInfo == .premultipliedLast
                && image.bitmapInfo.intersection(.byteOrderMask) == []
                && image.colorSpace?.model == .rgb
            let normalized: CGImage
            if alreadyRGBA8 {
                normalized = image
            } else if let redrawn = ImageResampler.cgResample(image, width: image.width, height: image.height) {
                normalized = redrawn
            } else {
                return nil
            }
            guard var current = try? loader.newTexture(cgImage: normalized, options: [
                .textureUsage: NSNumber(value: MTLTextureUsage.shaderRead.rawValue),
                .textureStorageMode: NSNumber(value: MTLStorageMode.private.rawValue),
                .SRGB: false,
            ]) else { return nil }
            while current.width < size.width || current.height < size.height {
                let allowed = maximumStep.map { size.width <= current.width * $0 && size.height <= current.height * $0 } ?? true
                let direct = allowed && makeScaler(current.width, current.height, size.width, size.height,
                                        current.pixelFormat) != nil
                let stepWidth = direct ? size.width : min(size.width, current.width * 2)
                let stepHeight = direct ? size.height : min(size.height, current.height * 2)
                guard let scaler = makeScaler(current.width, current.height, stepWidth, stepHeight,
                                              current.pixelFormat) else { return nil }
                let descriptor = MTLTextureDescriptor.texture2DDescriptor(
                    pixelFormat: current.pixelFormat, width: stepWidth, height: stepHeight, mipmapped: false)
                descriptor.usage = [.renderTarget, .shaderRead]
                descriptor.storageMode = .private
                guard let output = device.makeTexture(descriptor: descriptor),
                      let commandBuffer = queue.makeCommandBuffer() else { return nil }
                scaler.colorTexture = current
                scaler.inputContentWidth = current.width
                scaler.inputContentHeight = current.height
                scaler.outputTexture = output
                scaler.encode(commandBuffer: commandBuffer)
                commandBuffer.commit()
                commandBuffer.waitUntilCompleted()
                guard commandBuffer.status == .completed else { return nil }
                current = output
            }
            let colorSpace = normalized.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB)!
            guard var ciImage = CIImage(mtlTexture: current, options: [.colorSpace: colorSpace]) else { return nil }
            ciImage = ciImage.transformed(
                by: CGAffineTransform(scaleX: 1, y: -1).translatedBy(x: 0, y: -ciImage.extent.height))
            return BitmapRendering.render(ciImage, context: ciContext, size: size, colorSpace: colorSpace)
        }

        private func makeScaler(_ inputWidth: Int, _ inputHeight: Int, _ outputWidth: Int, _ outputHeight: Int,
                                _ format: MTLPixelFormat) -> (any MTLFXSpatialScaler)? {
            let descriptor = MTLFXSpatialScalerDescriptor()
            descriptor.inputWidth = inputWidth
            descriptor.inputHeight = inputHeight
            descriptor.outputWidth = outputWidth
            descriptor.outputHeight = outputHeight
            descriptor.colorTextureFormat = format
            descriptor.outputTextureFormat = format
            descriptor.colorProcessingMode = .perceptual
            return descriptor.makeSpatialScaler(device: device)
        }
    }

    // MARK: - 入力の画像

    /// 細かい模様(8 px の市松と斜めの階調)に雑音を足した値。チャンネル c ごとに位相をずらす
    private static func pattern(_ x: Int, _ y: Int, _ c: Int, _ rng: inout SplitMix64) -> Int {
        let checker = ((x / 8 + y / 8 + c) % 2 == 0) ? 60 : 0
        let ramp = (x * 3 + y * 2 + c * 40) % 160
        return min(255, max(0, 20 + checker + ramp + Int(rng.next() % 31) - 15))
    }

    /// RGBA8 premultipliedLast(既定のバイト順)。translucent なら α を 40〜255 で変え、色を α で乗算する
    private static func rgbaImage(width: Int, height: Int, space: CGColorSpace, translucent: Bool,
                                  seed: UInt64) throws -> CGImage {
        var rng = SplitMix64(seed: seed)
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let i = (y * width + x) * 4
                let alpha = translucent ? 40 + (x * 7 + y * 5) % 216 : 255
                for c in 0..<3 { bytes[i + c] = UInt8(pattern(x, y, c, &rng) * alpha / 255) }
                bytes[i + 3] = UInt8(alpha)
            }
        }
        return try image(bytes, width: width, height: height, bitsPerPixel: 32, space: space,
                         info: CGImageAlphaInfo.premultipliedLast.rawValue)
    }

    /// BGRA8 premultipliedFirst・リトルエンディアン(ImageIO のデコードでよく出る形式。CG で描き直す経路)
    private static func bgraImage(width: Int, height: Int, seed: UInt64) throws -> CGImage {
        var rng = SplitMix64(seed: seed)
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let i = (y * width + x) * 4
                bytes[i + 2] = UInt8(pattern(x, y, 0, &rng))
                bytes[i + 1] = UInt8(pattern(x, y, 1, &rng))
                bytes[i] = UInt8(pattern(x, y, 2, &rng))
                bytes[i + 3] = 255
            }
        }
        return try image(bytes, width: width, height: height, bitsPerPixel: 32,
                         space: try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB)),
                         info: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
    }

    /// 8 bit のグレー(CG で sRGB の RGBA8 に描き直す経路)
    private static func grayImage(width: Int, height: Int, seed: UInt64) throws -> CGImage {
        var rng = SplitMix64(seed: seed)
        var bytes = [UInt8](repeating: 0, count: width * height)
        for y in 0..<height {
            for x in 0..<width { bytes[y * width + x] = UInt8(pattern(x, y, 0, &rng)) }
        }
        return try image(bytes, width: width, height: height, bitsPerPixel: 8,
                         space: try XCTUnwrap(CGColorSpace(name: CGColorSpace.genericGrayGamma2_2)),
                         info: CGImageAlphaInfo.none.rawValue)
    }

    private static func image(_ bytes: [UInt8], width: Int, height: Int, bitsPerPixel: Int, space: CGColorSpace,
                              info: UInt32) throws -> CGImage {
        let provider = try XCTUnwrap(CGDataProvider(data: Data(bytes) as CFData))
        return try XCTUnwrap(CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: bitsPerPixel,
                                     bytesPerRow: width * bitsPerPixel / 8, space: space,
                                     bitmapInfo: CGBitmapInfo(rawValue: info), provider: provider, decode: nil,
                                     shouldInterpolate: true, intent: .defaultIntent))
    }

    // MARK: - 比較

    /// 行の詰め物を除いた画素のバイト列(RGBA8)
    private static func bytes(_ image: CGImage) throws -> [UInt8] {
        let data = try XCTUnwrap(image.dataProvider?.data as Data?)
        let rowBytes = image.width * image.bitsPerPixel / 8
        var out: [UInt8] = []
        out.reserveCapacity(rowBytes * image.height)
        for y in 0..<image.height {
            out.append(contentsOf: data[(y * image.bytesPerRow)..<(y * image.bytesPerRow + rowBytes)])
        }
        return out
    }

    /// 1 チャンネルでも違う画素の数と、チャンネルの差の最大
    private static func difference(_ a: CGImage, _ b: CGImage) throws -> (pixels: Int, max: Int) {
        XCTAssertEqual(a.bitsPerPixel, 32)
        XCTAssertEqual(b.bitsPerPixel, 32)
        let x = try bytes(a), y = try bytes(b)
        guard x.count == y.count else { return (Int.max, Int.max) }
        var pixels = 0, maximum = 0
        for p in stride(from: 0, to: x.count, by: 4) {
            var differs = false
            for c in 0..<4 {
                let d = abs(Int(x[p + c]) - Int(y[p + c]))
                if d > 0 { differs = true }
                maximum = max(maximum, d)
            }
            if differs { pixels += 1 }
        }
        return (pixels, maximum)
    }
}
