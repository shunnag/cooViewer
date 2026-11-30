import CoreImage
import Foundation
import Metal
import MetalFX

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
    private let ciContext: CIContext
    let maximumTextureDimension: Int

    /// 2 倍超の段階拡大でも各パスのスケーラを使い回せるよう最大 4 件まで保持する。
    /// 失敗した探索では既存キャッシュを壊さない。
    private let scalerLock = NSLock()
    private var scalerEntries: [(key: String, scaler: any MTLFXSpatialScaler)] = []
    private static let maxCachedScalers = 4

    init?() {
        guard let resources = SharedMetalCI.metalResources(),
              MTLFXSpatialScalerDescriptor.supportsDevice(resources.device) else { return nil }
        self.device = resources.device
        // Apple の Metal Feature Set Tables: Apple10 は 32768、それ以前と Mac2 は 16384。
        // バイト予算に収まる細長い画像でも、長辺超過の texture は assert で停止し得る。
        self.maximumTextureDimension = resources.device.supportsFamily(.apple10) ? 32768 : 16384
        self.queue = resources.queue
        self.ciContext = resources.context
    }

    /// image を target(ピクセル)へ拡大する。拡大でない場合や失敗時は nil。
    /// 入力 CGImage(BGRA8・Gray・CMYK 等を含む)は CoreImage で GPU テクスチャへ直接描き込み、
    /// CPU 再描画と MTKTextureLoader の転送を省く。2 倍超の段階適用も 1 本のコマンドバッファへ
    /// まとめてエンコードする。
    func upscale(_ image: CGImage, to target: CGSize) -> CGImage? {
        guard let size = BitmapDimensions(target) else { return nil }
        let outWidth = size.width
        let outHeight = size.height
        guard outWidth >= image.width, outHeight >= image.height,
              outWidth > image.width || outHeight > image.height,
              supportsDimensions(image, width: outWidth, height: outHeight) else { return nil }
        guard FileDescriptorHeadroom.isAvailable() else { return nil }

        // CMYK / Gray は sRGB へ正規化し、RGB 系は元の色空間を保つ。
        let sourceSpace = image.colorSpace
        let colorSpace = (sourceSpace?.model == .rgb ? sourceSpace : nil)
            ?? CGColorSpace(name: CGColorSpace.sRGB)!

        let inDescriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba8Unorm, width: image.width, height: image.height, mipmapped: false)
        inDescriptor.usage = [.renderTarget, .shaderRead, .shaderWrite]
        inDescriptor.storageMode = .private
        guard let inputTexture = device.makeTexture(descriptor: inDescriptor),
              let commandBuffer = queue.makeCommandBuffer() else { return nil }

        // CoreImage の MTLTexture 書き出しと CIImage(mtlTexture:) はどちらも左下原点で揃うため、
        // 往復での上下反転補正は不要(向きの回帰テストあり)。
        let inputBounds = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        ciContext.render(CIImage(cgImage: image), to: inputTexture,
                         commandBuffer: commandBuffer, bounds: inputBounds, colorSpace: colorSpace)

        var current: any MTLTexture = inputTexture
        while current.width < outWidth || current.height < outHeight {
            let directScaler = acquireScaler(inputWidth: current.width, inputHeight: current.height,
                                             outputWidth: outWidth, outputHeight: outHeight,
                                             format: current.pixelFormat)
            let stepWidth: Int
            let stepHeight: Int
            let stepScaler: any MTLFXSpatialScaler
            if let directScaler {
                stepWidth = outWidth
                stepHeight = outHeight
                stepScaler = directScaler
            } else {
                stepWidth = min(outWidth, current.width * 2)
                stepHeight = min(outHeight, current.height * 2)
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

            // 共有スケーラのプロパティ設定〜encode は短時間だけロックし、エンコード直後に
            // テクスチャ参照を外してプライベート VRAM の残留を防ぐ。
            scalerLock.lock()
            stepScaler.colorTexture = current
            stepScaler.inputContentWidth = current.width
            stepScaler.inputContentHeight = current.height
            stepScaler.outputTexture = next
            stepScaler.encode(commandBuffer: commandBuffer)
            stepScaler.colorTexture = nil
            stepScaler.outputTexture = nil
            scalerLock.unlock()

            current = next
        }

        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()
        guard commandBuffer.status == .completed else { return nil }

        guard let ciImage = CIImage(mtlTexture: current, options: [.colorSpace: colorSpace])
        else { return nil }
        return BitmapRendering.render(ciImage, context: ciContext, size: size, colorSpace: colorSpace)
    }

    // MARK: - 内部

    func supportsDimensions(_ image: CGImage, width: Int, height: Int) -> Bool {
        width > 0 && height > 0 && width <= maximumTextureDimension && height <= maximumTextureDimension
            && image.width <= maximumTextureDimension && image.height <= maximumTextureDimension
    }

    /// スケーラ生成は高価なため、同一サイズ構成の間は使い回す(失敗時は既存キャッシュを保つ)
    private func acquireScaler(inputWidth: Int, inputHeight: Int,
                               outputWidth: Int, outputHeight: Int,
                               format: MTLPixelFormat) -> (any MTLFXSpatialScaler)? {
        let key = "\(inputWidth)x\(inputHeight)->\(outputWidth)x\(outputHeight)-\(format.rawValue)"
        scalerLock.lock()
        if let index = scalerEntries.firstIndex(where: { $0.key == key }) {
            let entry = scalerEntries.remove(at: index)
            scalerEntries.append(entry)
            scalerLock.unlock()
            return entry.scaler
        }
        scalerLock.unlock()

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

        scalerLock.lock()
        defer { scalerLock.unlock() }
        if let existing = scalerEntries.first(where: { $0.key == key }) { return existing.scaler }
        if scalerEntries.count >= Self.maxCachedScalers { scalerEntries.removeFirst() }
        scalerEntries.append((key, created))
        return created
    }
}
