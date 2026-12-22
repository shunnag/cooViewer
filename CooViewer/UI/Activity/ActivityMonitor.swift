import AppKit
import Foundation

/// アクティビティ窓に映す、ある時点の実態スナップショット(値型)。
/// 表示する値はすべて実在の内部状態から取得したもので、取れないもの
/// (ヒット率・ML タイル進捗等)は持たない(捏造しない。設計書 §2.4)
struct ActivitySnapshot: Sendable, Equatable {
    struct BookInfo: Sendable, Equatable {
        let name: String
        let kind: String
        let media: String
        let pageCount: Int
        let currentPage: Int      // 1 始まり
        let encrypted: Bool
    }
    struct Loading: Sendable, Equatable {
        let planAhead: Int        // 計画: 設定
        let planBehind: Int
        let actualAhead: Int      // 実態: 媒体で注入された実効値
        let actualBehind: Int
        let concurrency: Int      // 計画: 媒体別の並列度
        let inFlightDecodes: Int  // 実態
        let displayCount: Int     // 実態: 表示中スプレッド枚数
    }
    struct Resample: Sendable, Equatable {
        let interpolation: String // 計画
        let noiseLevel: String    // 計画
        let displayActive: Bool   // 実態: 表示中リサンプル進行
        let inFlightRequests: Int // 実態
        let completed: Int        // 実態: 完成枚数(最大 displayCount)
        let prefetchActive: Int   // 実態: 先読みリサンプル進行中
        let prefetchRemaining: Int // 実態: 先読みリサンプルの残りページ数
        let prefetchPlanned: Int   // 実態: 先読みリサンプルの計画ページ数
        let processingEntryID: Int? // 実態: 先読み処理中のページID
    }
    struct LRU: Sendable, Equatable {
        let count: Int
        let usedBytes: Int
        let limitBytes: Int
    }
    /// 事前リサンプルの計画。実際の先読みと同じ入力(ML 品質か・省エネ扱いか・圧迫段階)で
    /// PreresamplePolicy を再計算する(設計書 §5)。入力を省くと ML の 4/2 ページが 64 と
    /// 表示される食い違いが起きるため、既定値は持たせない
    struct PrefetchPlan: Sendable, Equatable {
        let pageBudget: Int       // 計画: pageLimit(ML / 省エネ)
        let byteBudget: Int       // 計画: byteBudget(同じ入力 + 圧迫段階)

        init(physicalMemory: UInt64, usesML: Bool, conserveEnergy: Bool,
             memoryPressure: MemoryPressureLevel) {
            pageBudget = PreresamplePolicy.pageLimit(usesML: usesML, conserveEnergy: conserveEnergy)
            byteBudget = PreresamplePolicy.byteBudget(
                physicalMemory: physicalMemory, usesML: usesML, conserveEnergy: conserveEnergy,
                memoryPressure: memoryPressure)
        }
    }
    struct Spool: Sendable, Equatable {
        let spooled: Int
        let total: Int
        let bytes: Int64
        let limitBytes: Int64     // 計画
        let active: Bool
        var paused: Bool = false
    }
    struct ML: Sendable, Equatable {
        let noiseState: String
        let superResState: String
        let diskCount: Int
        let diskBytes: Int64
        let encrypted: Bool
    }
    /// アプリ全体の資源上限(本を開いていなくても映す。設計書 §5): メモリ圧迫の段階(実態。
    /// 各キャッシュの実効上限を決める)と、以後 open する書庫の先行復号予算(計画。開いた
    /// 書庫ごと・開いている reader は open 時の値を固定しているので実態ではない)
    struct Resources: Sendable, Equatable {
        struct Row: Sendable, Equatable {
            let label: String
            let value: String     // 計画=📐 / 実態=● を含む表示文字列
        }
        let pressure: MemoryPressureLevel
        let primaryDecodeBytes: Int     // 主書庫 1 つあたり
        let extractorDecodeBytes: Int   // 展開係 1 つあたり

        /// ArchiveDecodeBudget の純関数をそのまま映す(スレッド数は不要なので組み立てない)
        init(physicalMemory: UInt64, pressure: MemoryPressureLevel) {
            self.pressure = pressure
            primaryDecodeBytes = Int(clamping: ArchiveDecodeBudget.parallelDecodeMemory(
                role: .primary, physicalMemory: physicalMemory, memoryPressure: pressure))
            extractorDecodeBytes = Int(clamping: ArchiveDecodeBudget.parallelDecodeMemory(
                role: .extractor(poolSize: 1), physicalMemory: physicalMemory, memoryPressure: pressure))
        }

        var rows: [Row] {
            [Row(label: String(localized: "Memory pressure"), value: "● " + pressure.displayName),
             Row(label: String(localized: "Archive decode · primary"),
                 value: "📐 " + Self.byteText(primaryDecodeBytes)),
             Row(label: String(localized: "Archive decode · each extractor"),
                 value: "📐 " + Self.byteText(extractorDecodeBytes))]
        }

        var scopeText: String {
            String(localized: "Per opened archive, for new readers. Existing readers keep their opening budgets.")
        }

        private static func byteText(_ bytes: Int) -> String {
            ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .memory)
        }
    }
    struct Memory: Sendable, Equatable {
        let physical: Int64
        let resident: Int64?      // 取れないときは nil(行を出さない)
        let pageCacheCount: Int
        let pageCacheBytes: Int
        let pageCacheLimit: Int   // 実効上限(圧迫段階適用後)
        let displayCap: Int?      // 実態(最後に適用された値)
        let zoomScale: Double
    }

    var book: BookInfo?
    var loading: Loading?
    var resample: Resample?
    var lru: LRU?
    var prefetchPlan: PrefetchPlan?
    var spool: Spool?
    var ml: ML
    var memory: Memory?
    var resources: Resources
    /// 網かけの表示(入れているか、エンジンが動いたことがあるときだけ。設計書 §5)
    var halftone: Halftone?

    /// 本を開いていない時の空スナップショット(ML の導入状態と資源上限は常に映す)
    static func empty(ml: ML,
                      physicalMemory: UInt64 = ProcessInfo.processInfo.physicalMemory,
                      pressure: MemoryPressureLevel = MemoryPressureMonitor.shared.memoryPressureLevel
    ) -> ActivitySnapshot {
        ActivitySnapshot(book: nil, loading: nil, resample: nil, lru: nil,
                         prefetchPlan: nil, spool: nil, ml: ml, memory: nil,
                         resources: Resources(physicalMemory: physicalMemory, pressure: pressure))
    }
}

extension MemoryPressureLevel {
    /// アクティビティ窓の表示名(括弧内はキャッシュの実効上限への影響)
    var displayName: String {
        switch self {
        case .normal: String(localized: "Normal")
        case .warning: String(localized: "Warning (limits halved)")
        case .critical: String(localized: "Critical (limits quartered)")
        }
    }
}

/// アクティビティ窓のデータ供給。窓が開いている間だけ ~0.7s 間隔で
/// スナップショットを更新し、閉じたら停止する(actor への query を止める)。
/// Timer で Task を積み上げず、単一の逐次ループで重なりを防ぐ
@MainActor
final class ActivityMonitor: ObservableObject {
    @Published private(set) var snapshot: ActivitySnapshot

    private weak var controller: ReaderWindowController?
    private var refreshTask: Task<Void, Never>?
    private let scanDiskCache: @Sendable () -> (count: Int, bytes: Int64)
    private let now: @MainActor () -> TimeInterval
    /// 直近の走査の結果と、それを得た時刻
    private var scannedDiskCache: (stats: (count: Int, bytes: Int64), at: TimeInterval)?
    /// ディスクキャッシュを走査し直す間隔(秒)
    private static let diskCacheScanInterval: TimeInterval = 5

    init(controller: ReaderWindowController?,
         scanDiskCache: @escaping @Sendable () -> (count: Int, bytes: Int64) = { MLSuperResolver.diskCacheStats() },
         now: @escaping @MainActor () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.controller = controller
        self.scanDiskCache = scanDiskCache
        self.now = now
        snapshot = .empty(ml: Self.mlSnapshot(encrypted: false, disk: (0, 0)))
    }

    func start() {
        guard refreshTask == nil else { return }
        refreshTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                let next = await self.makeSnapshot()
                if next != self.snapshot { self.snapshot = next }
                try? await Task.sleep(for: .milliseconds(700))
            }
        }
    }

    func stop() {
        refreshTask?.cancel()
        refreshTask = nil
    }

    // MARK: - スナップショット構築

    private static func mlSnapshot(
        encrypted: Bool, disk: (count: Int, bytes: Int64)
    ) -> ActivitySnapshot.ML {
        ActivitySnapshot.ML(
            noiseState: describe(MLModelInstallStatus.noise.state),
            superResState: describe(MLModelInstallStatus.superResolution.state),
            diskCount: disk.count, diskBytes: disk.bytes, encrypted: encrypted)
    }

    private static func describe(_ state: MLModelInstallStatus.State) -> String {
        switch state {
        case .notInstalled: String(localized: "Not installed")
        case .downloading: String(localized: "Downloading…")
        case .ready: String(localized: "Ready")
        case .failed: String(localized: "Unavailable")
        }
    }

    /// 超解像のディスクキャッシュの件数とサイズ。数千件になり得るフォルダの列挙なので、
    /// 更新のたびには行わず、間隔内は直近の結果を返す。数えるのは常に実際のフォルダで、
    /// 掃除の判断用の概算(MLSuperResolver.trackedDirectoryBytes)は件数を持たず、ずれるので使わない
    func diskCacheStats() async -> (count: Int, bytes: Int64) {
        if let last = scannedDiskCache, now() - last.at < Self.diskCacheScanInterval { return last.stats }
        let scan = scanDiskCache
        let stats = await Task.detached(priority: .utility) { scan() }.value
        scannedDiskCache = (stats, now())
        return stats
    }

    private func makeSnapshot() async -> ActivitySnapshot {
        let encrypted = controller?.currentBookIsEncrypted ?? false
        let disk = await diskCacheStats()
        let ml = Self.mlSnapshot(encrypted: encrypted, disk: disk)
        let openBook = controller?.book.flatMap { $0.pageCount > 0 ? $0 : nil }
        let halftone = ActivitySnapshot.Halftone.current(book: openBook)
        let relevantHalftone = ActivitySnapshot.Halftone.isRelevant(enabled: halftone.enabled,
                                                                    stats: halftone.stats) ? halftone : nil
        guard let controller, let book = openBook else {
            var empty = ActivitySnapshot.empty(ml: ml)
            empty.halftone = relevantHalftone
            return empty
        }
        let view = controller.readerViewForInput
        let settings = SettingsStore()
        let physical = Int64(clamping: ProcessInfo.processInfo.physicalMemory)

        let bookInfo = ActivitySnapshot.BookInfo(
            name: book.displayName,
            kind: Self.kind(of: book.source),
            media: Self.media(book.mediaProfile),
            pageCount: book.pageCount,
            currentPage: book.currentPageIndex + 1,
            encrypted: encrypted)

        let loading = ActivitySnapshot.Loading(
            planAhead: settings.prefetchAheadCount,
            planBehind: settings.prefetchBehindCount,
            actualAhead: book.prefetchAhead,
            actualBehind: book.prefetchBehind,
            concurrency: book.mediaProfile.bookPrefetchConcurrency,
            inFlightDecodes: book.inFlightLoadCount,
            displayCount: book.displayedPageCount)

        let resample = ActivitySnapshot.Resample(
            interpolation: Self.interpolationName(view.interpolation),
            noiseLevel: Self.noiseLevelName(view.noiseReductionLevel),
            displayActive: controller.displayResampleActiveValue,
            inFlightRequests: view.resampleInFlightCount,
            completed: view.resampledCompletedCount,
            prefetchActive: controller.prefetchResampleActiveCount,
            prefetchRemaining: controller.prefetchRemainingPageCount,
            prefetchPlanned: controller.prefetchPlannedPageCount,
            processingEntryID: controller.preresamplingEntryIDValue)

        let stats = await ImageResampler.shared.stats()
        let lru = ActivitySnapshot.LRU(count: stats.count, usedBytes: stats.usedBytes,
                                       limitBytes: stats.limitBytes)

        let pressureLevel = MemoryPressureMonitor.shared.memoryPressureLevel
        // 実際の先読みと同じ判定(controller の currentPreresampleMode)。paused(不可視)は
        // 始めないので、再開時の最小計画 = 省エネ扱いの数字を出す
        let prefetchPlan = ActivitySnapshot.PrefetchPlan(
            physicalMemory: ProcessInfo.processInfo.physicalMemory,
            usesML: settings.noiseReductionLevel.usesMachineLearning,
            conserveEnergy: controller.currentPreresampleModeValue != .normal,
            memoryPressure: pressureLevel)

        var spool: ActivitySnapshot.Spool?
        let archive: ArchiveSource?
        if let collection = book.source as? NestedFolderSource, book.entries.indices.contains(book.currentPageIndex) {
            // 診断だけが子へ問い合わせる。表示経路では合本 actor の応答を待たない(設計書 §5)。
            archive = await collection.archiveChild(for: book.entries[book.currentPageIndex])
        } else { archive = controller.currentArchiveSource }
        if let archive {
            let s = await archive.spoolStats()
            spool = ActivitySnapshot.Spool(
                spooled: s.spooled, total: s.total, bytes: s.bytes,
                limitBytes: settings.archiveSpoolSizeLimit, active: s.active, paused: s.paused)
        }

        let cacheStats = book.pageCacheStats()
        let memory = ActivitySnapshot.Memory(
            physical: physical,
            resident: MemoryFootprint.residentBytes(),
            pageCacheCount: cacheStats.count,
            pageCacheBytes: cacheStats.cost,
            pageCacheLimit: cacheStats.limit,
            displayCap: book.displayPixelCap,
            zoomScale: Double(view.currentZoomScale))

        return ActivitySnapshot(
            book: bookInfo, loading: loading, resample: resample,
            lru: lru, prefetchPlan: prefetchPlan, spool: spool, ml: ml, memory: memory,
            resources: ActivitySnapshot.Resources(
                physicalMemory: ProcessInfo.processInfo.physicalMemory, pressure: pressureLevel),
            halftone: relevantHalftone)
    }

    // MARK: - 表示名の整形

    private static func kind(of source: any BookSource) -> String {
        switch source {
        case is FolderSource: String(localized: "Folder")
        case is NestedFolderSource: String(localized: "Collection folder")
        case is ArchiveSource: String(localized: "Archive")
        case is PDFSource: String(localized: "PDF")
        default: String(localized: "Book")
        }
    }

    private static func media(_ profile: MediaProfile) -> String {
        switch profile.mediaClass {
        case .fastLocal: String(localized: "SSD / fast local")
        case .slowLocal: String(localized: "HDD / slow local")
        case .network: String(localized: "Network")
        case .unknown: String(localized: "Unknown")
        }
    }

    private static func interpolationName(_ i: ImageInterpolation) -> String {
        switch i {
        case .none: String(localized: "None")
        case .low: String(localized: "Low")
        case .systemDefault: String(localized: "Standard")
        case .high: String(localized: "High (MetalFX)")
        }
    }

    private static func noiseLevelName(_ l: NoiseReductionLevel) -> String {
        switch l {
        case .none: String(localized: "Off")
        case .light: String(localized: "Weak")
        case .medium: String(localized: "Medium")
        case .strong: String(localized: "Very High (ML)")
        case .maximum: String(localized: "Maximum (×4 ML)")
        }
    }
}
