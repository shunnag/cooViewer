import CoreGraphics
import Foundation
import Washi

/// WebKit を起動せずキャッシュ更新を検証するためのアトラス差替口。
@MainActor
protocol EPUBScreenAtlasing: AnyObject, Sendable {
    var publication: EPUBPublication { get }
    func screenPlan(
        metrics: EPUBScreenMetrics
    ) async -> (counts: [Int], pagesPerScreen: Int)?
    func thumbnail(spineIndex: Int, pageInItem: Int,
                   metrics: EPUBScreenMetrics, isDark: Bool,
                   maxPixelSize: Int) async -> CGImage?
    func invalidate()
    /// 電力方針の変更を生きているアトラスへ渡すため(設計書 §5)
    var offscreenEnergyPolicy: EPUBOffscreenEnergyPolicy { get set }
}

extension EPUBScreenAtlas: EPUBScreenAtlasing {}

/// リーダー外で EPUB の画面計画・サムネイルを引くためのアトラス共有
/// (コレクションの一覧展開用。設計書 §2.4 EPUB 対応)。
/// 本の解析(EPUBPublication)と census は重いので、正規化パスをキーに
/// 少数を LRU 保持して同じフォルダの開き直しを速くする
@MainActor
final class EPUBAtlasStore {
    static let shared = EPUBAtlasStore()

    private struct FileIdentity: Equatable, Sendable {
        let modificationDate: Date
        let size: UInt64
    }

    private struct CachedAtlas: Sendable {
        let atlas: any EPUBScreenAtlasing
        let fileIdentity: FileIdentity?
        var lastIdentityCheck: TimeInterval
    }

    private struct LoadingTask {
        let id: UUID
        let task: Task<CachedAtlas?, Never>
        /// 生成完了を待って合流した要求の数。公開時に生成者の分と合わせて inUse へ積む
        var joiners = 0
    }

    private let makeAtlas: @MainActor (EPUBPublication) -> any EPUBScreenAtlasing
    private let identityRecheckInterval: TimeInterval
    private let now: @MainActor () -> TimeInterval
    private var atlases: [String: CachedAtlas] = [:]
    private var order: [String] = []
    private var loading: [String: LoadingTask] = [:]
    /// 使用中のアトラス参照カウント(await 中に LRU 追い出しで invalidate されて
    /// 空セル+オフスクリーン蘇りを招かないよう、使っている間は退避しない)
    private var inUse: [String: Int] = [:]
    private let configuredLimit = 8
    /// メモリ圧迫段階に応じた実効保持上限(normal=8, warning=4, critical=1)
    private var limit: Int
    private let pressureObservation: MemoryPressureObservation

    /// cooViewer-oxr.66: 同名ファイル差替えと再検査間隔を WebKit 抜きで
    /// 検証できるよう、アトラス生成器と単調時計を差し替え可能にする。
    init(
        makeAtlas: @escaping @MainActor (EPUBPublication) -> any EPUBScreenAtlasing = {
            EPUBOffscreenSettings.makeAtlas(publication: $0)
        },
        identityRecheckInterval: TimeInterval = 5,
        now: @escaping @MainActor () -> TimeInterval = {
            ProcessInfo.processInfo.systemUptime
        },
        pressure: any MemoryPressureProviding = MemoryPressureMonitor.shared,
        center: NotificationCenter = .default
    ) {
        self.makeAtlas = makeAtlas
        self.identityRecheckInterval = max(0, identityRecheckInterval)
        self.now = now
        limit = Self.effectiveLimit(configured: configuredLimit,
                                    level: pressure.memoryPressureLevel)
        let observation = MemoryPressureObservation(center: center)
        pressureObservation = observation
        observation.setHandler({ [weak self] provider in
            Task { @MainActor in
                self?.applyMemoryPressure(provider.memoryPressureLevel)
            }
        }, provider: pressure)
    }

    /// 圧迫段階の変化: 保持上限を下げて未使用のアトラス(不可視ウインドウ/WebContent)を即退避する。
    /// normal 復帰時は上限だけ戻す(設計書 §5)
    func applyMemoryPressure(_ level: MemoryPressureLevel) {
        let previousLimit = limit
        limit = Self.effectiveLimit(configured: configuredLimit, level: level)
        if level != .normal {
            // critical への移行時は以前のアイドル分を解放する。その後は直近の 1 冊を
            // 共有し、連続するサムネイルごとに WebKit を起動し直さない。
            evictIfNeeded(keepingAtMost: level == .critical && previousLimit > limit ? 0 : limit)
        }
    }

    private static func effectiveLimit(configured: Int, level: MemoryPressureLevel) -> Int {
        switch level {
        case .normal: configured
        case .warning: max(1, configured / 2)
        case .critical: 1
        }
    }

    /// 電力方針の変更を保持中の全アトラスへ適用する。次のジョブから反映され、
    /// 進行中の census もサムネイルも捨てない(設計書 §5)
    func applyEnergyPolicy(_ policy: EPUBOffscreenEnergyPolicy) {
        for cached in atlases.values { cached.atlas.offscreenEnergyPolicy = policy }
    }

    /// 項目別ページ数と本固有の画面内ページ数を一括取得する。
    /// アトラス参照は MainActor のこのストア内に留める
    func screenPlan(
        for url: URL, metrics: EPUBScreenMetrics,
        preparsed: EPUBPublication? = nil
    ) async -> (counts: [Int], pagesPerScreen: Int)? {
        guard let (key, atlas) = await atlas(for: url, preparsed: preparsed)
        else { return nil }
        defer { release(key) }
        return await atlas.screenPlan(metrics: metrics)
    }

    /// 画面サムネイル(同上。EPUBScreenAtlas は NSWindow/WKWebView を抱える
    /// ため、非分離文脈に参照を渡して保持・解放させない)
    func thumbnail(for url: URL, spineIndex: Int, pageInItem: Int,
                   metrics: EPUBScreenMetrics, isDark: Bool,
                   maxPixelSize: Int,
                   preparsed: EPUBPublication? = nil) async -> CGImage? {
        guard let (key, atlas) = await atlas(for: url, preparsed: preparsed)
        else { return nil }
        defer { release(key) }
        return await atlas.thumbnail(
            spineIndex: spineIndex, pageInItem: pageInItem,
            metrics: metrics, isDark: isDark, maxPixelSize: maxPixelSize)
    }

    /// リフロー EPUB のアトラス(解析失敗・FXL・DRM は nil)。同じ URL の並行
    /// 要求は解析に合流する。返す各経路で inUse を +1 する(呼び出し元での増分
    /// では atlas 取得〜使用開始の間に退避される窓が残るため、ここで増やす。
    /// 生成と合流の経路では生成タスクが公開と同時に積む)。
    /// 呼び出し元は使い終えたら必ず release(key) すること
    private func atlas(
        for url: URL, preparsed: EPUBPublication?
    ) async -> (key: String, atlas: any EPUBScreenAtlasing)? {
        if !url.isFileURL, preparsed?.url != url { return nil }
        let key = url.isFileURL ? CanonicalPath.normalize(url.path) : url.absoluteString
        var canUsePreparsed = true
        if var hit = atlases[key] {
            let checkTime = now()
            if url.isFileURL, checkTime - hit.lastIdentityCheck >= identityRecheckInterval {
                // cooViewer-oxr.66: NAS への stat はキーごとに最大 5 秒に 1 回。
                // 差替えを検知した古いアトラスは即座に止め、同じ要求で再構築する。
                hit.lastIdentityCheck = checkTime
                atlases[key] = hit
                if fileIdentity(for: url) != hit.fileIdentity {
                    invalidateCachedAtlas(for: key)
                    // 呼び出し元が古い代理 publication を握ったままでも、差替え後の
                    // identity と旧内容を結び付けないよう、この再構築だけは再解析する。
                    canUsePreparsed = false
                }
            }
            if let current = atlases[key] {
                touch(key)
                inUse[key, default: 0] += 1
                return (key, current.atlas)
            }
        }
        if let running = loading[key] {
            // 生成タスク自体が MainActor で atlases[key] へ公開してから返るため、
            // 継続順による偽 nil を防ぎつつ、待機中に失効・退避された旧アトラスを
            // 再挿入(蘇り)させない。参照は公開時に生成タスクが積んだものを引き継ぐ
            loading[key]?.joiners += 1
            guard let loaded = await running.task.value else { return nil }
            guard let current = atlases[key], current.atlas === loaded.atlas else {
                release(key)
                return nil
            }
            touch(key)
            evictIfNeeded()
            return (key, current.atlas)
        }
        // cooViewer-oxr.42 / 設計書 §2.4: 代理ソースが保持する解析済み
        // publication は同じ正規化パスに限って使い、EPUB の再解析を避ける。
        let supplied = canUsePreparsed ? preparsed.flatMap {
            (url.isFileURL ? CanonicalPath.normalize($0.url.path) == key : $0.url == url) ? $0 : nil
        } : nil
        let taskID = UUID()
        let task = Task { [weak self] () -> CachedAtlas? in
            let publication: EPUBPublication?
            if let supplied {
                publication = supplied
            } else {
                publication = await Task.detached(priority: .userInitiated) {
                    try? await EPUBStagingArea.shared.openPublication(at: url)
                }.value
            }
            guard let self, let publication, !publication.isFixedLayout,
                  !publication.isDRMProtected else { return nil }
            let created = CachedAtlas(
                atlas: self.makeAtlas(publication),
                fileIdentity: self.fileIdentity(for: url),
                lastIdentityCheck: self.now())
            guard let pending = self.loading[key], pending.id == taskID else {
                created.atlas.invalidate()
                return nil
            }
            // 公開と同時に生成者と合流者の分の参照を積む(設計書 §5)。公開から各継続の
            // 再開までに別の要求の evictIfNeededが走っても、
            // まだ受け取っていない新しいアトラスを退避して呼び出し元へ nil を返さない
            self.loading[key] = nil
            self.atlases[key] = created
            self.inUse[key, default: 0] += 1 + pending.joiners
            self.touch(key)
            return created
        }
        loading[key] = LoadingTask(id: taskID, task: task)
        let loaded = await task.value
        if loading[key]?.id == taskID { loading[key] = nil }
        guard let loaded else { return nil }
        // 公開時に積まれた参照を引き継ぐ。差替え検出で既に失効していたら返して nil
        guard let current = atlases[key], current.atlas === loaded.atlas else {
            release(key)
            return nil
        }
        touch(key)
        evictIfNeeded()
        return (key, current.atlas)
    }

    private func fileIdentity(for url: URL) -> FileIdentity? {
        guard url.isFileURL, let attributes = try? FileManager.default.attributesOfItem(
            atPath: url.path),
              let modificationDate = attributes[.modificationDate] as? Date,
              let size = (attributes[.size] as? NSNumber)?.uint64Value
        else { return nil }
        return FileIdentity(modificationDate: modificationDate, size: size)
    }

    private func invalidateCachedAtlas(for key: String) {
        atlases.removeValue(forKey: key)?.atlas.invalidate()
        order.removeAll { $0 == key }
    }

    private func release(_ key: String) {
        if let n = inUse[key] {
            inUse[key] = n > 1 ? n - 1 : nil
            if inUse[key] == nil, order.count > limit {
                evictIfNeeded()
            }
        }
    }

    private func touch(_ key: String) {
        order.removeAll { $0 == key }
        order.append(key)
    }

    private func evictIfNeeded(keepingAtMost maximum: Int? = nil) {
        let maximum = maximum ?? limit
        var i = 0
        while order.count > maximum && i < order.count {
            let key = order[i]
            // 使用中のアトラスは退避しない(一時的な上限超過は許容)。await 中の
            // screenPlan/thumbnail が nil を掴む・オフスクリーンが蘇るのを防ぐ
            if (inUse[key] ?? 0) > 0 { i += 1; continue }
            order.remove(at: i)
            // 進行中の実測・レンダーを止め、オフスクリーンの不可視ウインドウと
            // WebContent プロセスを確実に畳んでから手放す(Washi の契約)
            atlases.removeValue(forKey: key)?.atlas.invalidate()
        }
    }
}
