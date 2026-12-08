import CoreGraphics
import Foundation
import os

/// 設計書 §5: 別窓やメモリ圧迫による失効を、描画 actor を待たずに先読み側で確認する。
final class ResampleCacheResidency: Sendable {
    private let keys = OSAllocatedUnfairLock(initialState: Set<String>())

    func contains(_ key: String) -> Bool { keys.withLock { $0.contains(key) } }
    fileprivate func insert(_ key: String) { keys.withLock { _ = $0.insert(key) } }
    fileprivate func remove(_ key: String) { keys.withLock { _ = $0.remove(key) } }
}

/// 表示ピクセルサイズへの高品質リサンプル(設計書 §5 描画品質)。
/// CALayer の trilinear 拡縮(モアレ・甘さが出る)の代わりに、
/// 縮小は GPU の Lanczos(CG はフォールバック)、拡大は MetalFX Spatial
/// (任意)で事前リサンプルした等倍画像を作る。
/// 結果はバイト基準の LRU に保持する: 現スプレッド+先行リサンプル
/// (PreresamplePolicy の予算・最大 4GB)+ルーペ超解像が互いに
/// 追い出し合わない量を確保しつつ、メモリ圧迫の段階で実効上限を下げる(設計書 §5)。
actor ImageResampler {
    static let shared = ImageResampler()
    nonisolated let cacheResidency = ResampleCacheResidency()

    private var cache: [String: CGImage] = [:]
    private var order: [String] = []  // 末尾が最新(MRU)
    private var costs: [String: Int] = [:]
    private var totalCost = 0
    /// 進行中の計算(key → タスク)。同一キーの並行 resample を1本の計算へ
    /// 合流させ、ML/CI の二重実行を避ける(preresample と表示要求が同じページを
    /// 同時に要求する経路。cooViewer-pag)。id は完了時の自己退去照合用
    /// (ThumbnailCache.inFlight と同型)
    private struct InFlight {
        let task: Task<CGImage?, Never>
        let id: UUID
        let request: SRJobRequest
        var waiters: [UUID: SRJobPriority]
    }
    private var inFlight: [String: InFlight] = [:]
    /// 合流と取消しの到達を決定的に検証するための待ち手数(設計書 §7.6)。
    var inFlightWaiterCount: Int { inFlight.values.reduce(0) { $0 + $1.waiters.count } }
    /// 検証用: 実計算(computeResample)に入った回数。合流が効けば同一キーの
    /// 並行要求で 1 回になる(stats().computeCount で参照)
    private var computeCount = 0
    /// 検証用: reducedSource(ノイズ低減の実計算)に入った回数。.strong の中間
    /// 結果キャッシュが効けば、同一元画像を別 target で複数回リサンプルしても
    /// 1 回になる(cooViewer-kli)
    private var reducedSourceCount = 0
    /// ML 恒久失敗中に ML 系キーへ焼いた CI フォールバックのキー(最終・中間とも)。
    /// モデルが .ready へ回復したら removeMLFallbackEntries で捨て、本物の ML で
    /// 作り直させる(cooViewer-emx)。追い出し時は removeEntry が同期して外す
    private var mlFallbackKeys: Set<String> = []
    /// 別窓の本を巻き込まず、本ごとの現在・隣接見開きに原寸中間画像を残す(設計書 §5)。
    private var strongRetainedPageKeys: [String: (revision: UInt64, pageKeys: Set<String>)] = [:]
    private var strongIntermediatePageKeys: [String: String] = [:]

    @discardableResult
    func retainStrongIntermediates(bookKey: String, pageKeys: Set<String>, revision: UInt64) -> Bool {
        guard revision > (strongRetainedPageKeys[bookKey]?.revision ?? 0) else { return false }
        strongRetainedPageKeys[bookKey] = (revision, pageKeys)
        for (key, pageKey) in strongIntermediatePageKeys
            where Self.bookKey(for: pageKey) == bookKey && !pageKeys.contains(pageKey) {
            removeEntry(key)
        }
        return true
    }

    /// close の取消し済み更新を排出してから呼び、閉じた本の保持条件と原寸中間画像を解放する(設計書 §7.3)。
    func removeStrongIntermediateRetention(bookKey: String) {
        strongRetainedPageKeys.removeValue(forKey: bookKey)
        let doomed = strongIntermediatePageKeys.compactMap { key, pageKey in
            Self.bookKey(for: pageKey) == bookKey ? key : nil
        }
        for key in doomed { removeEntry(key) }
    }

    /// 表示・先読み共通の「本キー#エントリ ID」から所有する本だけを取り出す。
    private static func bookKey(for pageKey: String) -> String? {
        pageKey.lastIndex(of: "#").map { String(pageKey[..<$0]) }
    }

    private func retainsStrongIntermediate(pageKey: String) -> Bool {
        guard let bookKey = Self.bookKey(for: pageKey),
              let retained = strongRetainedPageKeys[bookKey] else { return true }
        return retained.pageKeys.contains(pageKey)
    }
    /// 設定上の合計バイト上限(既定: 物理メモリの 1/5、最大 12GB)。
    /// リサンプル済み(高品質化・ML 超解像)画像は再計算が高価なため、
    /// 行き来で作り直さずに済むよう広めに確保する(旧: 1/6・最大 4.5GB は
    /// アクティビティ窓でデコードキャッシュ 16GB に比べ使用率が高く、
    /// 大容量メモリ機でキャップが早く効いていた)。メモリ圧迫時は実効上限を
    /// 1/2・1/4 に下げて保つ安全弁があるため、先読み予算(1/8・最大 4GB)+
    /// 表示・ルーペ分に余裕を持たせても実使用は圧に応じて縮む(設計書 §5)
    private let configuredByteLimit: Int
    /// 実効上限 = MemoryBudgetPolicy(configured, 圧迫段階)
    private var byteLimit: Int
    private let pressureObservation: MemoryPressureObservation
    private var metalFX: MetalFXUpscaler?
    private var lanczos: LanczosDownscaler?
    private var didPrewarm = false
    private var noiseReducer: NoiseReducer?
    private let noiseReductionOverride: (@Sendable (CGImage, NoiseReductionLevel) -> CGImage?)?
    private let upscaleOverride: (@Sendable (CGImage, CGSize) -> CGImage?)?
    private let superResolver: MLSuperResolver

    /// GPU/CPU の重い画像処理は actor の外で実行し、前景の cached / displayImage / stats /
    /// メモリ圧迫処理が背景の先行リサンプルで詰まらないようにする。
    /// 表示・ルーペの要求は userInitiated のキューで実行する
    private static let workQueue = DispatchQueue(
        label: "jp.coo.cooViewer.imageResampler.work",
        qos: .userInitiated,
        attributes: .concurrent
    )
    /// 先読み(.prefetch)の要求は utility のキューで実行する。省エネを前提にした先行リサンプル
    /// (設計書 §5)を、表示と同じ優先度で性能コアへ載せないため。処理の開始時点で表示要求が
    /// 合流済み(昇格済み)なら表示側のキューを使う
    private static let prefetchWorkQueue = DispatchQueue(
        label: "jp.coo.cooViewer.imageResampler.prefetch",
        qos: .utility,
        attributes: .concurrent
    )

    private nonisolated static func runOffActor<T: Sendable>(
        priority: SRJobPriority,
        _ work: @escaping @Sendable () -> T
    ) async -> T {
        let queue = priority == .prefetch ? prefetchWorkQueue : workQueue
        return await withCheckedContinuation { continuation in
            queue.async {
                continuation.resume(returning: work())
            }
        }
    }

    private func ensureMetalFX() -> MetalFXUpscaler? {
        if metalFX == nil { metalFX = MetalFXUpscaler() }
        return metalFX
    }

    private func ensureLanczos() -> LanczosDownscaler? {
        if lanczos == nil { lanczos = LanczosDownscaler() }
        return lanczos
    }

    private func ensureNoiseReducer() -> NoiseReducer? {
        if noiseReducer == nil { noiseReducer = NoiseReducer() }
        return noiseReducer
    }

    /// 共有タスク完了時に inFlight を確実に片付ける(待ち手が先に離脱した場合の残留防止)。
    private func runInFlightResample(
        id: UUID, image: CGImage, width: Int, height: Int, key: String,
        cacheKey: String, upscaleWithMetalFX: Bool,
        noiseReduction: NoiseReductionLevel, superResEncrypted: Bool,
        displayTarget: DisplayColorTarget?, writeGeneration: UUID,
        request: SRJobRequest
    ) async -> CGImage? {
        defer {
            if inFlight[key]?.id == id { inFlight[key] = nil }
        }
        return await computeResample(
            image: image, width: width, height: height, key: key,
            cacheKey: cacheKey, upscaleWithMetalFX: upscaleWithMetalFX,
            noiseReduction: noiseReduction, superResEncrypted: superResEncrypted,
            displayTarget: displayTarget, writeGeneration: writeGeneration,
            request: request)
    }

    /// アクティビティ窓向けの読み取り専用スナップショット(O(1))
    struct Stats: Sendable, Equatable {
        let count: Int
        let usedBytes: Int
        let limitBytes: Int
        let computeCount: Int
        let reducedSourceCount: Int
    }
    func stats() -> Stats {
        Stats(count: cache.count, usedBytes: totalCost, limitBytes: byteLimit,
              computeCount: computeCount, reducedSourceCount: reducedSourceCount)
    }

    init(byteLimit: Int = min(
            12 << 30,
            Int(clamping: ProcessInfo.processInfo.physicalMemory) / 5),
         pressure: any MemoryPressureProviding = MemoryPressureMonitor.shared,
         center: NotificationCenter = .default,
         noiseReductionOverride: (@Sendable (CGImage, NoiseReductionLevel) -> CGImage?)? = nil,
         upscaleOverride: (@Sendable (CGImage, CGSize) -> CGImage?)? = nil,
         superResolver: MLSuperResolver = .shared) {
        self.noiseReductionOverride = noiseReductionOverride
        self.upscaleOverride = upscaleOverride
        self.superResolver = superResolver
        configuredByteLimit = max(1, byteLimit)
        self.byteLimit = MemoryBudgetPolicy.effectiveLimit(
            configured: configuredByteLimit, level: pressure.memoryPressureLevel)
        let observation = MemoryPressureObservation(center: center)
        pressureObservation = observation
        // 通知は圧迫源の utility キューで届くので actor へ跳び、跳んだ後に現在値を読む
        observation.setHandler({ [weak self] provider in
            Task { await self?.applyMemoryPressure(from: provider) }
        }, provider: pressure)
    }

    /// actor へ跳んだ後に現在値を読み、遅れて届いた処理も最新の段階を適用する。
    func applyMemoryPressure(from provider: any MemoryPressureProviding) {
        applyMemoryPressure(provider.memoryPressureLevel)
    }

    /// 圧迫段階の変化: 実効上限を置き直し、下げたときはそこまで追い出す。
    /// normal への復帰は上限を戻すだけで埋め直さない(設計書 §5)
    func applyMemoryPressure(_ level: MemoryPressureLevel) {
        byteLimit = MemoryBudgetPolicy.effectiveLimit(configured: configuredByteLimit, level: level)
        if level != .normal {
            // 進行中の GPU 処理は自分の参照を保持し、完了後にスケーラも解放する。
            metalFX = nil
            evictIfNeeded()
        }
    }

    /// 設計書 §5・§7.3: 初回の表示要求より先に小さな RGB/L8 で通常経路を温める。
    /// FD 保護は通常経路と共通にし、省エネ・メモリ圧迫・取消しでは未開始分を省く。
    /// 同期 GPU 処理中の取消しは完了後に反映し、合成画像は LRU に残さない。
    func prewarm(displayTarget: DisplayColorTarget,
                 power: any PowerStateProviding = PowerStateMonitor.shared,
                 pressure: any MemoryPressureProviding = MemoryPressureMonitor.shared) async {
        guard !didPrewarm, !Task.isCancelled, !power.shouldConserveEnergy,
              pressure.memoryPressureLevel == .normal else { return }
        didPrewarm = true
        for gray in [false, true] {
            guard !Task.isCancelled, !power.shouldConserveEnergy,
                  pressure.memoryPressureLevel == .normal else { return }
            let space = CGColorSpace(name: gray
                ? CGColorSpace.genericGrayGamma2_2 : CGColorSpace.sRGB)!
            let alpha = gray ? CGImageAlphaInfo.none : .premultipliedLast
            guard let context = CGContext(data: nil, width: 96, height: 144,
                bitsPerComponent: 8, bytesPerRow: 0, space: space,
                bitmapInfo: alpha.rawValue) else { continue }
            context.setFillColor(gray: 0.5, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: 96, height: 144))
            guard let image = context.makeImage() else { continue }
            let cacheKey = "launch-prewarm:\(gray)"
            _ = await resample(image, to: CGSize(width: 64, height: 96),
                               cacheKey: cacheKey, upscaleWithMetalFX: false,
                               displayTarget: displayTarget, priority: .prefetch)
            removeEntry(Self.makeKey(cacheKey: cacheKey, image: image,
                width: 64, height: 96, upscaleWithMetalFX: false,
                noiseReduction: .none, displayTarget: displayTarget))
        }
    }

    /// image を pixelSize(デバイスピクセル)へリサンプルする。
    /// 同サイズ(かつノイズ低減なし)なら image をそのまま返す。
    /// upscaleWithMetalFX は拡大時のみ有効で、使えない場合は CG へ
    /// フォールバックする。noiseReduction を指定するとリサンプルの前に
    /// 圧縮ノイズ低減を掛ける(拡大時にノイズを増幅させないため前段で行う)
    func resample(_ image: CGImage, to pixelSize: CGSize,
                  cacheKey: String, upscaleWithMetalFX: Bool,
                  noiseReduction: NoiseReductionLevel = .none,
                  superResEncrypted: Bool = false,
                  displayTarget: DisplayColorTarget? = nil,
                  priority: SRJobPriority = .display) async -> CGImage? {
        guard !Task.isCancelled else { return nil }
        guard let size = BitmapDimensions(pixelSize, rounding: .toNearestOrAwayFromZero) else { return nil }
        let width = size.width
        let height = size.height
        if displayTarget != nil, DisplayColorTarget.preservesHDR(image) { return image }
        if width == image.width, height == image.height,
           noiseReduction == .none, displayTarget?.matches(image) ?? true { return image }

        let key = Self.makeKey(cacheKey: cacheKey, image: image,
                               width: width, height: height,
                               upscaleWithMetalFX: upscaleWithMetalFX,
                               noiseReduction: noiseReduction, displayTarget: displayTarget)
        if let hit = touch(key) { return hit }
        // 同一キーの計算が進行中なら合流する(ML/CI の二重実行を避ける。
        // preresample と表示要求が同じページを同時に要求する経路。cooViewer-pag)。
        // touch ミス・in-flight 照合・タスク生成・登録は最初の中断より前の同期
        // アクター操作なので、再入で重複タスクが割り込むことはない
        let waiter = UUID()
        if var running = inFlight[key] {
            running.waiters[waiter] = priority
            if priority == .display { running.request.promote() }
            inFlight[key] = running
            return await waitForResample(running, key: key, waiter: waiter)
        }
        let id = UUID()
        let request = SRJobRequest(priority: priority)
        // 共有タスクが actor を待つ間に本を閉じても、旧要求の保存を復活させない(設計書 §7.3)。
        let writeGeneration = DeferredImageWriter.shared.generation
        let task = Task { [weak self] () -> CGImage? in
            guard let self else { return nil }
            return await self.runInFlightResample(
                id: id, image: image, width: width, height: height, key: key,
                cacheKey: cacheKey, upscaleWithMetalFX: upscaleWithMetalFX,
                noiseReduction: noiseReduction, superResEncrypted: superResEncrypted,
                displayTarget: displayTarget, writeGeneration: writeGeneration,
                request: request)
        }
        let running = InFlight(task: task, id: id, request: request, waiters: [waiter: priority])
        inFlight[key] = running
        return await waitForResample(running, key: key, waiter: waiter)
    }

    /// 最後の待ち手が離れたら共有計算も取り消し、SR の次のタイル境界へ伝える(設計書 §5、§7.3)。
    private func waitForResample(_ running: InFlight, key: String,
                                 waiter: UUID) async -> CGImage? {
        let result = await withTaskCancellationHandler {
            await running.task.value
        } onCancel: {
            Task { await self.removeWaiter(waiter, key: key, id: running.id) }
        }
        return Task.isCancelled ? nil : result
    }

    private func removeWaiter(_ waiter: UUID, key: String, id: UUID) {
        guard var running = inFlight[key], running.id == id else { return }
        running.waiters[waiter] = nil
        if running.waiters.isEmpty {
            inFlight[key] = nil
            running.task.cancel()
        } else {
            running.request.setPriority(running.waiters.values.contains(.display) ? .display : .prefetch)
            inFlight[key] = running
        }
    }

    /// 初回表示用にも同じ LRU とプロファイル同一性を使う。色変換本体は actor の外で実行する(設計書 §5)。
    func displayImage(_ image: CGImage, cacheKey: String,
                      target: DisplayColorTarget) async -> CGImage? {
        if target.matches(image) { return image }
        let key = "\(cacheKey)|\(image.width)x\(image.height)|display|src-cs:\(image.colorSpace.map(DisplayColorTarget.identity) ?? "none")|cs:\(target.identity)"
        if let hit = touch(key) { return hit }
        guard let result = await Self.runOffActor(priority: .display, { target.converted(image) })
        else { return nil }
        if let hit = touch(key) { return hit }
        insert(result, for: key)
        return result
    }

    /// 同一キーの共有計算。取消し後の代替画像を ML 完成キーへ保存しない(設計書 §5、§7.3)。
    private func computeResample(
        image: CGImage, width: Int, height: Int, key: String,
        cacheKey: String, upscaleWithMetalFX: Bool,
        noiseReduction: NoiseReductionLevel, superResEncrypted: Bool,
        displayTarget: DisplayColorTarget?, writeGeneration: UUID,
        request: SRJobRequest
    ) async -> CGImage? {
        guard !Task.isCancelled else { return nil }
        computeCount += 1
        // .strong のノイズ低減(waifu2x)中間結果は元画像サイズ依存で target 非依存。
        // 結果キャッシュは target 込みキーなので、ウインドウリサイズ(別 target)ごとに
        // フル CNN を再実行していた(cooViewer-kli)。中間結果を元サイズキーで
        // キャッシュし、リサイズ間で再利用する(.maximum は SR ディスク層が担う)
        let nrKey: String? = noiseReduction == .strong
            ? Self.strongIntermediateKey(cacheKey: cacheKey, image: image) : nil
        let source: CGImage
        let usedMLFallback: Bool
        let sourceCacheable: Bool
        if let nrKey, let cached = cache[nrKey] {
            source = cached
            // 恒久失敗中は CI の中間結果も保持する。派生する別サイズにも
            // 代替結果の印を引き継ぎ、モデル回復時にまとめて破棄する。
            usedMLFallback = mlFallbackKeys.contains(nrKey)
            sourceCacheable = true
            _ = touch(nrKey)
        } else {
            reducedSourceCount += 1
            // 圧縮ノイズ低減(JPEG のブロックノイズ)。最高・強は CoreML モデル、
            // 弱/中(およびモデル未導入時のフォールバック)は CINoiseReduction
            (source, usedMLFallback, sourceCacheable) = await reducedSource(
                of: image, level: noiseReduction, cacheKey: cacheKey,
                encrypted: superResEncrypted, displaySize: CGSize(width: width, height: height),
                writeGeneration: writeGeneration, request: request)
            guard !Task.isCancelled else { return nil }
            // 中間結果のキャッシュ可否は最終結果と同じ 7n1.2 規則。恒久失敗機
            // (.failed/XCTest)は CI 中間も焼いてリサイズ再計算を防ぐ、一過性
            // フォールバック(未導入/DL 中)はモデル完成後の本物に譲るため焼かない
            if sourceCacheable, let nrKey,
               await resolvedCacheable(usedMLFallback: usedMLFallback,
                                       image: image, level: noiseReduction) {
                guard !Task.isCancelled else { return nil }
                // 推論待ちの間にめくられても、遠い中間画像を復活させない(設計書 §5)。
                if retainsStrongIntermediate(pageKey: cacheKey) {
                    insert(source, for: nrKey)
                    if cache[nrKey] != nil { strongIntermediatePageKeys[nrKey] = cacheKey }
                    if usedMLFallback { mlFallbackKeys.insert(nrKey) }  // 回復時に捨てる(emx)
                }
            }
        }
        guard !Task.isCancelled else { return nil }
        // モデル推論の await 中に別経路が同じキーを入れていたら使い回す
        if let hit = cache[key] { return hit }

        // 設計書 §5: 中間処理が RGB を返しても、元が不透明な灰色なら最終出力は一成分に保つ。
        let outputSpace = displayTarget?.space(for: image)
        let isUpscale = width > source.width || height > source.height
        let shouldMetalFX = isUpscale && upscaleWithMetalFX && width >= source.width && height >= source.height
        let metalFXInstance = shouldMetalFX && upscaleOverride == nil ? ensureMetalFX() : nil
        let lanczosInstance = !isUpscale && (width != source.width || height != source.height) ? ensureLanczos() : nil
        let upscaleOverride = self.upscaleOverride

        let (result, resizeCacheable): (CGImage?, Bool) = await Self.runOffActor(priority: request.priority) {
            var rendered: CGImage?
            var cacheable = true
            if width == source.width, height == source.height {
                rendered = source  // ノイズ低減のみ(サイズ変更なし)
            }
            if rendered == nil, shouldMetalFX {
                if let upscaleOverride {
                    rendered = upscaleOverride(source, CGSize(width: width, height: height))
                } else {
                    rendered = metalFXInstance?.upscale(source, to: CGSize(width: width, height: height))
                }
                // 一過性の MetalFX 失敗を CG の完成結果として固定しない。
                let unsupportedSize = metalFXInstance.map {
                    !$0.supportsDimensions(source, width: width, height: height)
                } ?? false
                cacheable = rendered != nil || (upscaleOverride == nil
                    && (unsupportedSize || MetalFXUpscaler.deviceIsUnsupported))
            }
            // 縮小は GPU の Lanczos を最優先(CPU の CG 高品質補間はフォールバック)
            if rendered == nil, !isUpscale {
                rendered = lanczosInstance?.downscale(source, to: CGSize(width: width, height: height),
                                                      displayTarget: displayTarget,
                                                      outputColorSpace: outputSpace)
            }
            if rendered == nil {
                rendered = Self.cgResample(source, width: width, height: height,
                                           displayTarget: displayTarget, outputColorSpace: outputSpace)
            }
            // 設計書 §5: ML/MetalFX と同寸法の経路も、表示キャッシュへ入れる前に統一する。
            if let displayTarget, let current = rendered {
                rendered = displayTarget.converted(current, colorSpace: outputSpace)
            }
            return (rendered, cacheable)
        }
        guard !Task.isCancelled else { return nil }
        if sourceCacheable, resizeCacheable, let result,
           await resolvedCacheable(usedMLFallback: usedMLFallback,
                                   image: image, level: noiseReduction) {
            guard !Task.isCancelled else { return nil }
            insert(result, for: key)
            if usedMLFallback { mlFallbackKeys.insert(key) }  // 回復時に捨てる(emx)
        }
        return result
    }

    /// ML モデルが .ready へ回復したときに呼ぶ(MLModelInstaller から)。恒久失敗中に
    /// ML 系キーへ焼いた CI フォールバックを捨て、次回要求で本物の ML により作り直す
    /// (cooViewer-emx。7n1.2 のトレードオフの隙間 = 一時失敗→回復で CI が残る問題)
    func removeMLFallbackEntries() {
        let keys = mlFallbackKeys
        mlFallbackKeys.removeAll()
        for key in keys { removeEntry(key) }
    }

    /// ML 一過性フォールバック(モデル未導入/DL 中)は ML 用キーに焼き付けない
    /// — モデル完成後に再計算させる(cooViewer-2za item5)。ただし ML が恒久失敗
    /// (.failed)した機では毎表示 CI 再計算になるため、恒久失敗なら焼き付けを許可
    /// する(cooViewer-7n1.2)。XCTest は ML 即 failed で決定的に許可
    /// (testResamplerCachesSeparatelyPerReductionLevel の === 判定を保つため)。
    /// 最終結果と .strong 中間結果で共通の判定(cooViewer-kli で切り出し)
    private func resolvedCacheable(usedMLFallback: Bool, image: CGImage,
                                   level: NoiseReductionLevel) async -> Bool {
        let retryPossible: Bool
        if !usedMLFallback {
            retryPossible = true
        } else if AutomatedRun.isXCTest {
            retryPossible = false
        } else {
            let srApplicable = max(image.width, image.height)
                <= MLSuperResolver.maxSourceEdge
            retryPossible = await Self.mlRetryPossible(
                for: level, superResApplicable: srApplicable)
        }
        return Self.cachesFallback(
            usedMLFallback: usedMLFallback, mlRetryPossible: retryPossible)
    }

    /// ML 階層を要求したが一過性に CI へ落ちた結果をキャッシュしてよいか。
    /// mlRetryPossible な間はキャッシュせず(完成後に再計算)、恒久不可なら許可する
    static func cachesFallback(usedMLFallback: Bool, mlRetryPossible: Bool) -> Bool {
        !(usedMLFallback && mlRetryPossible)
    }

    /// ML 恒久失敗(.failed)なら再試行不可 → キャッシュ許可。未導入/DL 中は再試行の
    /// 見込みがあるので焼き付けない。@MainActor の導入状態をアクタ境界越しに 1 回だけ
    /// 読み、比較結果の Bool だけを持ち帰る(State 型をアクタ境界に跨がせない)。
    /// 最高は超解像・ノイズの双方が「再試行不可」になって初めて false(=キャッシュ許可)。
    /// ただし超解像は元画像が大きすぎると(maxSourceEdge 超)モデル .ready でも常に nil を
    /// 返すので、その画像では超解像を「再試行可能」に数えない(毎表示再計算の再発防止)。
    static func mlRetryPossible(for level: NoiseReductionLevel,
                                superResApplicable: Bool) async -> Bool {
        await MainActor.run {
            switch level {
            case .maximum:
                return (superResApplicable
                        && MLModelInstallStatus.superResolution.state != .failed)
                    || MLModelInstallStatus.noise.state != .failed
            default:
                return MLModelInstallStatus.noise.state != .failed
            }
        }
    }

    /// リサンプル済みキャッシュの照会のみ(計算はしない。命中は MRU 更新)。
    /// ページめくり効果の最初のフレームから完成画像を使うための引き当てで、
    /// resample と同じ引数から同じキーを組み立てる
    func cached(_ image: CGImage, to pixelSize: CGSize,
                cacheKey: String, upscaleWithMetalFX: Bool,
                noiseReduction: NoiseReductionLevel = .none,
                displayTarget: DisplayColorTarget? = nil) -> CGImage? {
        cached(source: DecodedPageInfo(image), to: pixelSize, cacheKey: cacheKey,
               upscaleWithMetalFX: upscaleWithMetalFX, noiseReduction: noiseReduction,
               displayTarget: displayTarget)
    }

    /// 設計書 §5: 元画像を復号し直さず、同じ入力寸法・プロファイルの完成画像だけを引き当てる。
    func cached(source: DecodedPageInfo, to pixelSize: CGSize,
                cacheKey: String, upscaleWithMetalFX: Bool,
                noiseReduction: NoiseReductionLevel = .none,
                displayTarget: DisplayColorTarget? = nil) -> CGImage? {
        guard let size = BitmapDimensions(pixelSize, rounding: .toNearestOrAwayFromZero) else { return nil }
        let width = size.width
        let height = size.height
        return touch(Self.makeKey(cacheKey: cacheKey, source: source,
                                  width: width, height: height,
                                  upscaleWithMetalFX: upscaleWithMetalFX,
                                  noiseReduction: noiseReduction, displayTarget: displayTarget))
    }

    /// 設計書 §5: 常駐索引の照合も resample / cached と同じキーで行い、旧サイズ・旧品質を混ぜない。
    nonisolated static func cacheIdentity(source: DecodedPageInfo, to pixelSize: CGSize,
                                         cacheKey: String, processing: ImageProcessingSettings,
                                         displayTarget: DisplayColorTarget?) -> String? {
        guard let size = BitmapDimensions(pixelSize, rounding: .toNearestOrAwayFromZero) else { return nil }
        return makeKey(cacheKey: cacheKey, source: source, width: size.width, height: size.height,
            upscaleWithMetalFX: processing.interpolation == .high,
            noiseReduction: processing.noiseReduction, displayTarget: displayTarget)
    }

    /// 強のノイズ低減の原寸中間画像のキー(元画像の寸法と色空間に依存し、表示先には依存しない)。
    /// cacheKey はページキーなので網点処理の印を含む(設計書 §5)
    nonisolated static func strongIntermediateKey(cacheKey: String, image: CGImage) -> String {
        "\(cacheKey)|\(image.width)x\(image.height)|nr-strong|cs:\(image.colorSpace.map(DisplayColorTarget.identity) ?? "none")"
    }

    /// 超解像(×4)のディスクキャッシュのキー。印を含むページキーから作るので、網点処理の有無と段階ごとに
    /// 別のファイルになる(設計書 §5)
    nonisolated static func superResolutionKey(cacheKey: String, image: CGImage) -> String {
        "\(cacheKey)|\(image.width)x\(image.height)|sr4|cs:\(image.colorSpace.map(DisplayColorTarget.identity) ?? "none")"
    }

    private nonisolated static func makeKey(cacheKey: String, image: CGImage,
                                width: Int, height: Int,
                                upscaleWithMetalFX: Bool,
                                noiseReduction: NoiseReductionLevel,
                                displayTarget: DisplayColorTarget?) -> String {
        makeKey(cacheKey: cacheKey, source: DecodedPageInfo(image), width: width, height: height,
                upscaleWithMetalFX: upscaleWithMetalFX, noiseReduction: noiseReduction,
                displayTarget: displayTarget)
    }

    private nonisolated static func makeKey(cacheKey: String, source: DecodedPageInfo,
                                width: Int, height: Int, upscaleWithMetalFX: Bool,
                                noiseReduction: NoiseReductionLevel,
                                displayTarget: DisplayColorTarget?) -> String {
        "\(cacheKey)|\(source.width)x\(source.height)|\(width)x\(height)"
            + "|\(upscaleWithMetalFX)|nr\(noiseReduction.rawValue)"
            + "|src-cs:\(source.colorSpaceIdentity)"
            + "|cs:\(displayTarget?.identity ?? "source")"
    }

    /// 命中エントリを MRU に上げて返す
    private func touch(_ key: String) -> CGImage? {
        guard let hit = cache[key] else { return nil }
        if let index = order.firstIndex(of: key) {
            order.remove(at: index)
            order.append(key)
        }
        return hit
    }

    /// リサイズを伴わない圧縮ノイズ低減(ルーペ・原寸表示用)。
    /// なし指定・失敗時はそのまま返す。「最高」は縮小表示前の ×4 拡大が
    /// 前提の仕組みのため、等倍系のこの経路では「強」として扱う
    func reduceNoise(_ image: CGImage, level: NoiseReductionLevel) async -> CGImage {
        // このメソッドは共有キーでキャッシュしないため fallback フラグは無視
        await reducedSource(of: image, level: level.cappedForOriginalSize,
                            cacheKey: nil).image
    }

    /// ノイズ低減の実処理の振り分け。
    /// 最高 = Real-ESRGAN ×4 超解像(結果は 4 倍サイズ。後段の縮小で画質向上)、
    /// 強 = waifu2x ノイズ除去。ML 系は未導入・失敗・画像過大で 1 段ずつ
    /// フォールバックする(最高→強→中相当の CI)。
    /// usedMLFallback = ML 階層(.strong/.maximum)を要求したが ML 経路が nil で
    /// CI 近似に落ちたか(呼び出し側がキャッシュ可否を判断する。.weak/.medium は
    /// CI が本来の結果なので false)
    private func reducedSource(of image: CGImage,
                               level: NoiseReductionLevel,
                               cacheKey: String?,
                               encrypted: Bool = false, displaySize: CGSize? = nil,
                               writeGeneration: UUID? = nil,
                               request: SRJobRequest = SRJobRequest())
        async -> (image: CGImage, usedMLFallback: Bool, cacheable: Bool) {
        guard level != .none else { return (image, false, true) }
        if level == .maximum {
            // 設計書 §5: Book の入力は表示先へ変換済みなので SR もプロファイル別に保持する。
            // 原画を別保持する変更は復号・予算・暗号化の責務まで広がるため行わない。
            // 旧キーは一度だけ回収し、複製は MLSuperResolver の容量 LRU と保持日数で制限する。
            let srKey = cacheKey.map { Self.superResolutionKey(cacheKey: $0, image: image) }
            if let upscaled = await superResolver.upscale(
                image, cacheKey: srKey, encrypted: encrypted, displaySize: displaySize,
                writeGeneration: writeGeneration, request: request) {
                return (upscaled, false, true)
            }
        }
        guard !Task.isCancelled else { return (image, false, false) }
        if level == .strong || level == .maximum,
           let reduced = await MLNoiseReducer.shared.reduce(image) {
            return (reduced, false, true)
        }
        guard !Task.isCancelled else { return (image, false, false) }
        let requestedML = level == .strong || level == .maximum
        let noiseOverride = self.noiseReductionOverride
        let reducerInstance = noiseOverride == nil ? ensureNoiseReducer() : nil
        let reduced: CGImage? = await Self.runOffActor(priority: request.priority) {
            if let noiseOverride { return noiseOverride(image, level) }
            return reducerInstance?.reduce(image, level: level)
        }
        // 一時的な GPU 不足で未処理の原画を返しても、「ノイズ低減済み」へ焼かない。
        if let reduced { return (reduced, requestedML, true) }
        return (image, requestedML, false)
    }

    // MARK: - バイト基準 LRU(PageCache と同じ方針)

    private func insert(_ image: CGImage, for key: String) {
        removeEntry(key)
        let cost = image.bytesPerRow * image.height
        cache[key] = image
        costs[key] = cost
        totalCost += cost
        order.append(key)
        evictIfNeeded()
        if cache[key] != nil { cacheResidency.insert(key) }
    }

    /// 上限超過分を古い順に破棄。1 枚だけで超過する場合はその 1 枚は保持
    /// (再リサンプルの繰り返しを防ぐ)
    private func evictIfNeeded() {
        while totalCost > byteLimit, order.count > 1 {
            removeEntry(order[0])
        }
    }

    private func removeEntry(_ key: String) {
        cacheResidency.remove(key)
        guard cache[key] != nil else { return }
        cache.removeValue(forKey: key)
        totalCost -= costs.removeValue(forKey: key) ?? 0
        if let index = order.firstIndex(of: key) {
            order.remove(at: index)
        }
        mlFallbackKeys.remove(key)  // 追い出したキーは回復対象から外す(emx)
        strongIntermediatePageKeys.removeValue(forKey: key)
    }

    /// CG の高品質補間(Lanczos 相当)によるリサンプル
    static func cgResample(_ image: CGImage, width: Int, height: Int,
                           displayTarget: DisplayColorTarget? = nil,
                           outputColorSpace: CGColorSpace? = nil) -> CGImage? {
        if let space = outputColorSpace ?? displayTarget?.space(for: image) {
            return DisplayColorTarget.draw(image, width: width, height: height, space: space)
        }
        guard BitmapDimensions(width: width, height: height) != nil else { return nil }
        // グレースケール/CMYK は RGBA コンテキストを作れないため sRGB へ変換する
        let sourceSpace = image.colorSpace
        let space = (sourceSpace?.model == .rgb ? sourceSpace : nil)
            ?? CGColorSpace(name: CGColorSpace.sRGB)!
        guard let context = CGContext(
            data: nil, width: width, height: height,
            bitsPerComponent: 8, bytesPerRow: 0,
            space: space,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()
    }
}
