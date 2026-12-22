import AppKit
import Foundation

/// サムネイルオーバーレイの状態(仕様書 §4.8 の近代化版)。
/// 本のスナップショット・表示中画面・絞り込みトグル・先読みを所有し、
/// ビュー(ThumbnailOverlayView)は本モデルの描画に徹する。
/// 行×列は固定設定ではなく、グリッド領域の実寸とセルサイズ
/// (ThumbnailCellSize。ピンチ/設定スライダで可変)から自動算出する
/// (Photos 風。設計書 §2.4 — 旧 Thumbnail{row, column} §6.1 は凍結)。
@MainActor
final class ThumbnailOverlayModel: ObservableObject {
    /// オーバーレイが必要とする本の状態の写し(Book 本体は保持しない)
    struct Snapshot {
        var entries: [PageEntry] = []
        var source: (any BookSource)?
        var bookKey = ""
        /// 本の現在ページ(スプレッド先頭)。開いたときの初期画面の決定に使う
        var currentIndex = 0
        /// いま表示中のスプレッドの全ページ(見開きなら 2 枚。強調表示に使う)
        var displayedIndices: Set<Int> = []
        var bookmarkedPages: Set<Int> = []
        var readsFromLeft = false
        /// 見開き判定用(旧 mangaMode の isSmallImage 規則。§4.2.1/§4.8)
        var marks = PageMarks()
        var singleSetting = PageLayout.defaultSingleSetting
        /// 表紙(先頭ページ)を単ページにする(Book.coverSingleFirst と同期)
        var coverSingle = false
        /// 先読み並列度(本の置き場所の速度プロファイル由来)
        var prefetchConcurrency = MediaProfile.unknown.thumbnailPrefetchConcurrency
        /// 提示世代(present ごとに増える)。セルの読み込みタスクの id に含め、
        /// 一覧を開き直したときに全セルが読み直すようにする — 再挑戦を使い切って
        /// プレースホルダのまま残ったセルが、開き直しで(その後の先読み成功分を
        /// 含めて)回復できるように。キャッシュ命中は即時なのでチラつかない
        var presentationEpoch = 0
        /// follow(book:) で entries の全件比較を避けるための Book 同一性・世代印
        var sourceBookID: ObjectIdentifier?
        var entriesGeneration: Int?
    }

    @Published private(set) var snapshot = Snapshot()
    /// 表示中のサムネイル画面(0 始まり)
    @Published private(set) var screen = 0
    /// セル幅(pt)。ピンチと設定スライダで変わり、ThumbnailCellSize に保存
    @Published private(set) var cellSize: CGFloat
    /// グリッド領域の実寸(ビューが onGeometryChange で報告する)
    @Published private(set) var viewportSize: CGSize = .zero
    /// 画面先頭のセル組インデックス(ズーム/リサイズをまたぐ表示アンカー)。
    /// 明示的なページ送り・ジャンプだけが動かし、ズームやリサイズによる
    /// 行列の変化は screen をここから導出する。screen×旧セル数→新セル数の
    /// 逐次換算だと床関数の丸めが 60Hz のピンチで累積し、表示が先頭方向へ
    /// 這うため(アンカー固定でドリフトを断つ)
    private var anchorGroup = 0
    /// ピンチ開始時のセルサイズ(非 nil = ジェスチャ中)。ビューは描画方式の
    /// 切替(固定サイズ/余白吸収)に使い、defaults 同期はジェスチャ中を避ける
    @Published private(set) var pinchBaseCellSize: CGFloat?
    /// サムネイル生成で計測したページの縦横比(幅/高さ)。見開きモードの
    /// ペア判定に使い、レイアウトが漸進的に旧仕様へ収束する。marks は
    /// ここに混ぜず表示時に適用する(マーク変更に即追従するため)。
    /// 背景先読みで画面外の通常ページが届くたびにグリッド全体を再描画しないよう、
    /// 変更通知は初回段階表示中または見開きレイアウトが変わる横長検出時だけ送る
    private(set) var measuredAspects: [Int: CGFloat] = [:]
    /// 設計書 §5・§7.3: 初回の可視セルを SwiftUI の task 起動順に生成させない。
    /// モデルの近い順の生成で完成したセルから表示し、その波が終われば通常要求へ戻す。
    @Published private(set) var initialPrefetchPending = true
    @Published private(set) var serialReadyPages: Set<Int>?
    private let thumbnailCacheOverride: ThumbnailCache?
    var thumbnailCache: ThumbnailCache { thumbnailCacheOverride ?? .shared }

    private struct KnownLargeKey: Equatable {
        let entriesRevision: UInt64
        let marks: PageMarks
        let coverSingle: Bool
        let singleSetting: Int
        let aspectsRevision: UInt64
    }

    private struct LayoutCacheKey: Equatable {
        let entryCount: Int
        let bookmarkedPages: Set<Int>
        let onlyBookmarks: Bool
        let comicMode: Bool
        let rows: Int
        let columns: Int
        /// 組み方を変える横長ページそのもの(見開きモード以外では使わないので空)。計測の世代を鍵にすると、
        /// 初回の波でサムネイルが 1 枚届くたびに、同じ結果を全ページぶん組み直してしまう
        let largePages: Set<Int>
    }

    private var snapshotEntriesRevision: UInt64 = 0
    private var measuredAspectsRevision: UInt64 = 0
    private var unreadableVolumeIndices: Set<Int> = []
    private var cachedKnownLargePages: (key: KnownLargeKey, pages: Set<Int>)?
    private var cachedLayout: (key: LayoutCacheKey, layout: ThumbnailGridLayout)?
    #if DEBUG
    /// 検証用: グリッド構成を組んだ回数(サムネイルが 1 枚届くたびに全ページぶん組み直していないかの確認)
    private(set) var layoutBuildCount = 0
    /// 検証用: 一覧のセルの body を評価した回数(更新のたびに全セルを作り直していないかの確認)。
    /// body の中で増やしても次の更新は起きない: このモデルは ObservableObject なので、SwiftUI が見るのは
    /// objectWillChange だけで、@Published を付けない変数の変更はそれを送らない(Observation も使っていない)
    var cellBodyCount = 0
    #endif

    private var currentKnownLargeKey: KnownLargeKey {
        KnownLargeKey(
            entriesRevision: snapshotEntriesRevision,
            marks: snapshot.marks,
            coverSingle: snapshot.coverSingle,
            singleSetting: snapshot.singleSetting,
            aspectsRevision: measuredAspectsRevision)
    }

    /// 見開きモードでペアにしないページ(計測済みの横長+強制単ページ。
    /// 強制ペア指定は縦横比に優先する。旧 isSmallImage 規則 §4.2.1)
    var knownLargePages: Set<Int> {
        let key = currentKnownLargeKey
        if let cached = cachedKnownLargePages, cached.key == key {
            return cached.pages
        }
        var large = Set(snapshot.marks.forcedSingleIndices)
        let paired = Set(snapshot.marks.forcedPairMemberIndices)
        // 表紙単ページ設定は先頭ページを単独セルにする(強制ペア指定が優先)
        if snapshot.coverSingle, !paired.contains(0) {
            large.insert(0)
        }
        let threshold = CGFloat(snapshot.singleSetting) / 1000
        for (index, ratio) in measuredAspects
            where ratio > threshold && !paired.contains(index) && !large.contains(index) {
            large.insert(index)
        }
        // 欠落巻のカードも独立した移動先として残し、隣ページのセルへ埋め込まない(仕様書 §4.17、設計書 §7.4、§2.4)。
        large.formUnion(unreadableVolumeIndices)
        cachedKnownLargePages = (key, large)
        return large
    }

    /// しおり付きページのみ表示(旧 ThumbnailOnlyBookmark)
    @Published var onlyBookmarks: Bool {
        didSet {
            guard onlyBookmarks != oldValue else { return }
            defaults.set(onlyBookmarks, forKey: "ThumbnailOnlyBookmark")
            screen = 0  // 絞り込みの切替では先頭画面へ(旧挙動)
            anchorGroup = 0
            prefetchAroundScreen()
        }
    }

    /// 見開き 2 ページを 1 セルに束ねる(旧 ThumbnailComicMode。§4.8 mangaMode)
    @Published var comicMode: Bool {
        didSet {
            guard comicMode != oldValue else { return }
            defaults.set(comicMode, forKey: "ThumbnailComicMode")
            showScreenContainingCurrentPage()
            prefetchAroundScreen()
        }
    }

    var onJump: (@MainActor (Int) -> Void)?
    var onClose: (@MainActor () -> Void)?

    private let defaults: UserDefaults
    private var prefetchTask: Task<Void, Never>?
    private var defaultsSyncPrefetchTask: Task<Void, Never>?
    private var prefetchRun = 0
    /// pausePrefetch〜present の間 true(一覧が閉じている間の先読み再開防止)
    private var prefetchPaused = false
    /// 提示世代の通し番号(Snapshot.presentationEpoch の供給元)
    private var presentationCounter = 0

    init(defaults: UserDefaults = .standard, thumbnailCache: ThumbnailCache? = nil) {
        self.defaults = defaults
        thumbnailCacheOverride = thumbnailCache
        onlyBookmarks = defaults.bool(forKey: "ThumbnailOnlyBookmark")
        comicMode = defaults.bool(forKey: "ThumbnailComicMode")
        cellSize = ThumbnailZoomSetting.read(from: defaults)
    }

    /// 現在の状態から組んだグリッド構成。入力(エントリ数・しおり・トグル・
    /// ビューポート・セルサイズ・見開きモードの横長ページ)が変わらない限り
    /// キャッシュを返し、ピンチや SwiftUI 再描画のたびに全ページを走査しない
    var layout: ThumbnailGridLayout {
        // ジオメトリ到着前(初回表示の 1 レイアウトパスだけ)は旧既定の 3×4
        let grid = viewportSize == .zero
            ? (rows: 3, columns: 4)
            : ThumbnailGridLayout.dimensions(for: viewportSize, cellSize: cellSize)
        let largePages = comicMode ? knownLargePages : []
        let key = LayoutCacheKey(
            entryCount: snapshot.entries.count,
            bookmarkedPages: snapshot.bookmarkedPages,
            onlyBookmarks: onlyBookmarks,
            comicMode: comicMode,
            rows: grid.rows,
            columns: grid.columns,
            largePages: largePages)
        if let cached = cachedLayout, cached.key == key {
            return cached.layout
        }
        let built = ThumbnailGridLayout(
            entryCount: snapshot.entries.count,
            bookmarkedPages: snapshot.bookmarkedPages,
            onlyBookmarks: onlyBookmarks,
            comicMode: comicMode,
            rows: grid.rows,
            columns: grid.columns,
            knownLargePages: largePages)
        cachedLayout = (key, built)
        #if DEBUG
        layoutBuildCount += 1
        #endif
        return built
    }

    // MARK: - ズームとビューポート

    /// グリッド領域の実寸の報告(ビューの onGeometryChange から。
    /// ウインドウリサイズにも同経路で追従する)
    func updateViewport(_ size: CGSize) {
        guard size != viewportSize else { return }
        let hadViewport = viewportSize != .zero
        let oldCellsPerScreen = layout.cellsPerScreen
        viewportSize = size
        if !hadViewport {
            // 初回のジオメトリ到着: フォールバック 3×4 で組んだ画面は捨てて
            // 現在ページ基準で取り直す(アンカー換算だと現在ページが画面外に
            // 落ちることがある)
            showScreenContainingCurrentPage()
            prefetchAroundScreen()
        } else if layout.cellsPerScreen != oldCellsPerScreen {
            deriveScreenFromAnchor()
            prefetchAroundScreen()
        }
    }

    /// セルサイズの変更(ピンチ/設定スライダ)。commit=false(ジェスチャ中)は
    /// 保存も先読みもしない — 60Hz で走るため、保存はジェスチャ終了時のみ。
    /// 表示は anchorGroup 起点を保つ
    func setCellSize(_ size: CGFloat, commit: Bool) {
        let clamped = ThumbnailZoomSetting.clamp(size)
        if clamped != cellSize {
            cellSize = clamped
            deriveScreenFromAnchor()
        }
        if commit {
            ThumbnailZoomSetting.write(clamped, to: defaults)
            prefetchAroundScreen()
        }
    }

    /// ピンチの進行(ビューの MagnifyGesture から)。倍率は開始時サイズ起点
    func pinchChanged(magnification: CGFloat) {
        let base = pinchBaseCellSize ?? cellSize
        if pinchBaseCellSize == nil { pinchBaseCellSize = base }
        setCellSize(base * magnification, commit: false)
    }

    /// ピンチの確定(指を離した)。ここで初めて保存・先読みする
    func pinchEnded(magnification: CGFloat) {
        let base = pinchBaseCellSize ?? cellSize
        pinchBaseCellSize = nil
        setCellSize(base * magnification, commit: true)
    }

    /// 保存値 → モデルの同期(設定スライダの変更を開いている一覧へ反映する。
    /// ReaderWindowController.applySettings から呼ばれる)。自身の commit も
    /// defaults 変更通知を起こすため、同値なら何もしない。ピンチ中は未確定の
    /// 一時値と保存値が常に異なるため、無関係な defaults 書込(ウインドウ枠の
    /// autosave 等)で表示が保存値へスナップしないよう同期しない
    func syncCellSize(_ stored: CGFloat) {
        guard pinchBaseCellSize == nil else { return }
        guard stored != cellSize else { return }
        setCellSize(stored, commit: false)
        // 設定スライダの連続ドラッグ中は先読みを毎フレーム打ち直さず 150ms 束ねる
        defaultsSyncPrefetchTask?.cancel()
        defaultsSyncPrefetchTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(150))
            guard let self, !Task.isCancelled else { return }
            self.defaultsSyncPrefetchTask = nil
            self.prefetchAroundScreen()
        }
    }

    /// ズーム/リサイズ後の画面番号をアンカーから導出する
    private func deriveScreenFromAnchor() {
        let layout = layout
        screen = layout.clamped(screen: anchorGroup / layout.cellsPerScreen)
    }

    // MARK: - 操作

    /// 設計書 §7.3: 再表示前のレイアウトが旧一覧のセルを追加しても生成を再開させない。
    func prepareForPresentation() {
        pausePrefetch()
        initialPrefetchPending = true
        measuredAspects = [:]
        measuredAspectsRevision &+= 1
    }

    /// book の内容でオーバーレイを組み(直す)。本の切替時にも使う
    func present(book: Book, displayedIndices: [Int] = []) {
        present(snapshot: Snapshot(
            entries: book.entries,
            source: book.source,
            bookKey: book.cacheKey,
            currentIndex: book.currentIndex,
            displayedIndices: displayedIndices.isEmpty
                ? [book.currentIndex] : Set(displayedIndices),
            bookmarkedPages: Set(book.resolvedBookmarkIndices),
            readsFromLeft: book.readMode.readsFromLeft,
            marks: book.marks,
            singleSetting: book.singleSetting,
            coverSingle: book.coverSingleFirst,
            prefetchConcurrency: book.mediaProfile.thumbnailPrefetchConcurrency,
            sourceBookID: ObjectIdentifier(book),
            entriesGeneration: book.entriesGeneration))
    }

    /// スナップショット直渡しの組み直し(EPUB リフローの画面単位一覧など、
    /// Book を持たない供給元用。設計書 §2.4 EPUB 対応)
    func present(snapshot newSnapshot: Snapshot) {
        initialPrefetchPending = true
        presentationCounter &+= 1
        snapshotEntriesRevision &+= 1
        unreadableVolumeIndices = Set(
            newSnapshot.entries.enumerated().compactMap { $0.element.unreadableVolume != nil ? $0.offset : nil }
        )
        snapshot = newSnapshot
        snapshot.presentationEpoch = presentationCounter
        measuredAspects = [:]
        measuredAspectsRevision &+= 1
        cachedKnownLargePages = nil
        cachedLayout = nil
        prefetchPaused = false
        pinchBaseCellSize = nil  // 閉じ方によっては onEnded が来ないため
        showScreenContainingCurrentPage()
        prefetchAroundScreen()
    }

    /// 表示中の本の更新に追従する(リーダーの表示更新ごとに呼ばれる)。
    /// ソート変更・シャッフル(仕様書 §4.4)等でエントリ列が変わっていたら
    /// スナップショットごと組み直す。古い並びのまま放置すると、一覧の表示も
    /// クリックでのジャンプ先も実際の本とずれる(別の画像に飛ぶ)ため。
    /// 並びが同じなら現在ページの強調と画面追従だけを更新する。
    func follow(book: Book, displayedIndices: [Int]) {
        let entriesUnchanged: Bool
        if let bookID = snapshot.sourceBookID,
           let generation = snapshot.entriesGeneration {
            entriesUnchanged = bookID == ObjectIdentifier(book)
                && snapshot.bookKey == book.cacheKey
                && generation == book.entriesGeneration
        } else {
            entriesUnchanged = snapshot.entries == book.entries
        }
        if !entriesUnchanged {
            present(book: book, displayedIndices: displayedIndices)
        } else {
            // しおり・マーク(見開き強制)・読み方向・見開きしきい値は本側で
            // 変わり得るので併せて追従する
            let bookmarked = Set(book.resolvedBookmarkIndices)
            if snapshot.bookmarkedPages != bookmarked {
                snapshot.bookmarkedPages = bookmarked
            }
            if snapshot.marks != book.marks {
                snapshot.marks = book.marks
            }
            if snapshot.readsFromLeft != book.readMode.readsFromLeft {
                snapshot.readsFromLeft = book.readMode.readsFromLeft
            }
            if snapshot.singleSetting != book.singleSetting {
                snapshot.singleSetting = book.singleSetting
            }
            if snapshot.coverSingle != book.coverSingleFirst {
                snapshot.coverSingle = book.coverSingleFirst
            }
            focusCurrentIndex(book.currentIndex, displayedIndices: displayedIndices)
        }
    }

    /// 本のページ移動(0-9 の % ジャンプ・しおり移動等)に追従して、
    /// そのページを含む画面へ飛び、現在ページ強調も更新する
    private func focusCurrentIndex(_ index: Int, displayedIndices: [Int] = []) {
        let displayed = displayedIndices.isEmpty ? [index] : Set(displayedIndices)
        guard snapshot.currentIndex != index
            || snapshot.displayedIndices != displayed else { return }
        snapshot.currentIndex = index
        snapshot.displayedIndices = displayed
        showScreenContainingCurrentPage()
        prefetchAroundScreen()
    }

    /// 現在ページ強調と画面追従だけを更新する(展開一覧など、エントリ列が
    /// book と一致しないスナップショットの追従用。follow の代替)
    func focus(currentIndex: Int, displayedIndices: [Int] = []) {
        focusCurrentIndex(currentIndex, displayedIndices: displayedIndices)
    }

    /// 電力変更で先読み幅を更新し、表示セルの要求はそのまま保つ(設計書 §5)。
    func applyMediaProfile(_ profile: MediaProfile) {
        snapshot.prefetchConcurrency = profile.thumbnailPrefetchConcurrency
        prefetchAroundScreen()
    }

    /// 先読みだけを止める(オーバーレイを閉じたときに呼ぶ)。低速媒体で
    /// 閉じた後もサムネイル読みがページ表示と帯域を奪い合うのを防ぐ。
    /// 次に開いたときは present が先読みを再開する。停止中は設定スライダの
    /// 同期・非表示中のリサイズ経由でも再開しない(prefetchPaused)
    @discardableResult
    func pausePrefetch() -> Task<Void, Never>? {
        let pending = prefetchTask
        prefetchPaused = true
        defaultsSyncPrefetchTask?.cancel()
        defaultsSyncPrefetchTask = nil
        prefetchTask?.cancel()
        prefetchTask = nil
        return pending
    }

    /// スナップショットを空にして本への参照を解く。オーバーレイ非表示のまま
    /// 本が切り替わったときに呼ぶ: 古い Snapshot.source(ArchiveSource)を
    /// 持ち続けると、その本のスプール/ネスト展開の一時ファイル(数 GB になり得る)が
    /// deinit で回収されないため。次回表示時は present が組み直す。
    @discardableResult
    func clear() -> Task<Void, Never>? {
        // 閉じた本の生成処理まで待てるよう、取消し前の親タスクを呼び出し側へ返す(設計書 §5、§7.3)。
        let pending = prefetchTask
        defaultsSyncPrefetchTask?.cancel()
        defaultsSyncPrefetchTask = nil
        prefetchTask?.cancel()
        prefetchTask = nil
        snapshotEntriesRevision &+= 1
        unreadableVolumeIndices = []
        snapshot = Snapshot()
        onJump = nil
        onClose = nil
        measuredAspects = [:]
        measuredAspectsRevision &+= 1
        cachedKnownLargePages = nil
        cachedLayout = nil
        initialPrefetchPending = true
        screen = 0
        anchorGroup = 0
        return pending
    }

    /// サムネイル画面のページ送り(ページ送りキー・フッターの矢印)
    func moveScreen(by delta: Int) {
        let layout = layout
        screen = layout.clamped(screen: screen + delta)
        anchorGroup = screen * layout.cellsPerScreen
        prefetchAroundScreen()
    }

    // MARK: - 先読み

    private static let prefetchScreenOffsets = [0, 1, -1, 2, -2, 3, -3]

    /// セルサイズと画面の backingScale から必要なサムネイル px を出す(cooViewer-vbv)。
    /// ThumbnailCache が 256/512 バケットへ量子化する。先読み(モデル)とセル表示
    /// (ビュー)で同じ値を使い、同一バケット=キャッシュ共有にするため一箇所で持つ。
    /// 画面スケールは主画面のもの(2 バケットの粗さが多画面の差を吸収する)
    var thumbnailTargetPixelSize: Int {
        let scale = NSScreen.main?.backingScaleFactor ?? 2
        return Int((cellSize * ThumbnailZoomSetting.cellHeightFactor * scale).rounded())
    }

    /// 現在±3 画面分のサムネイルを近い順に先読みする。
    /// キャッシュ経由なので生成済み分は即座に飛ばされ、画面が移れば
    /// 前回の先読みは打ち切られる(未着手分はキャッシュ側で脱落する)
    private func prefetchAroundScreen() {
        defaultsSyncPrefetchTask?.cancel()
        defaultsSyncPrefetchTask = nil
        prefetchTask?.cancel()
        prefetchRun &+= 1
        let run = prefetchRun
        // ジオメトリ未到着の間は先読みしない: フォールバック 3×4 の画面割りで
        // 組んだ対象は実寸グリッド確定で即キャンセルされ、生成のやり直しと
        // チラつきの churn を生むだけのため(到着時に updateViewport が起動する)
        guard !prefetchPaused, viewportSize != .zero,
              let source = snapshot.source else { return }
        let layout = layout
        // 自動グリッドでは 1 画面のセル数が大きく(60 超もある)、±3 画面分を
        // 全部積むとメモリ LRU(ThumbnailCache は 400 枚)を 1 波で追い越して
        // 可視画面のぶんまで追い出してしまう。近い順に上限を掛けて LRU と
        // 生成行列の圧を抑える(可視セルはセル側の urgent 要求が別途保証する)。
        // 上限は「現在画面の 2 面ぶん」を下限 180 で確保する: 極小セルの巨大
        // グリッドでも現在画面全体の縦横比計測(ペア判定 §4.2.1)が欠けない
        // ようにしつつ、LRU(400)は超えない
        let budget = min(max(180, layout.cellsPerScreen * 2), 360)
        let targets: [(index: Int, entry: PageEntry)] = Array(
            Self.prefetchScreenOffsets.flatMap { offset in
                layout.groups(onScreen: screen + offset).flatMap(\.self).compactMap {
                    snapshot.entries.indices.contains($0)
                        ? (index: $0, entry: snapshot.entries[$0]) : nil
                }
            }.prefix(budget))
        let bookKey = snapshot.bookKey
        // 並列度は本の置き場所の速度プロファイル由来(SSD=6 / HDD・NW=2)。
        // 書庫ソースは actor で直列化されるため過剰要求にはならない
        let concurrency = max(1, snapshot.prefetchConcurrency)
        // セル追従の目標解像度。先読みとセル表示で同一値=同一バケットにする(vbv)
        let targetPixel = thumbnailTargetPixelSize
        // 設計書 §5: 初回の可視セルはモデルが順番に依頼しても対話レーンを維持する。
        let visible = Set(layout.groups(onScreen: screen).flatMap { $0 })
        let initialVisible = initialPrefetchPending ? visible : []
        let thumbnailCache = thumbnailCache
        let archive = source as? any ArchiveThumbnailOrdering
        if archive != nil { serialReadyPages = [] }
        else if serialReadyPages != nil { serialReadyPages = nil }
        prefetchTask = Task {
            guard !Task.isCancelled, run == self.prefetchRun else { return }
            let ordered = await archive?.serialThumbnailOrder(for: targets.map { $0.entry.id })
            guard !Task.isCancelled, run == self.prefetchRun else { return }
            if ordered == nil, self.serialReadyPages != nil { self.serialReadyPages = nil }
            var queue = targets
            if let ordered {
                let byID = Dictionary(targets.map { ($0.entry.id, $0) }, uniquingKeysWith: { first, _ in first })
                let physical = ordered.compactMap { byID[$0] }
                let shown = physical.filter { visible.contains($0.index) }
                // 可視分を物理順に出したら、最後の可視ページから末尾へ進み、先頭側は最後に一度だけ補う。
                if let end = physical.lastIndex(where: { visible.contains($0.index) }) {
                    queue = shown + physical.suffix(from: end + 1) + physical[..<end].filter { !visible.contains($0.index) }
                } else { queue = physical }
            }
            // 常時 prefetchConcurrency 本を維持しつつ 1 件ずつ流し込む。
            // 生成結果の寸法は見開きモードのペア判定へ反映する(旧 isSmallImage)
            await withTaskGroup(of: Void.self) { group in
                var iterator = queue.makeIterator()
                let fetchOne: @Sendable ((index: Int, entry: PageEntry)) async -> Void = {
                    target in
                    guard !Task.isCancelled else { return }
                    guard let image = await thumbnailCache.thumbnail(
                        for: target.entry, in: source, bookKey: bookKey,
                        targetPixelSize: targetPixel,
                        urgent: initialVisible.contains(target.index) || (ordered != nil && visible.contains(target.index))) else { return }
                    if ordered != nil, visible.contains(target.index) {
                        await self.allowSerialThumbnail(target.index, run: run)
                    }
                    await self.noteThumbnailSize(
                        bookKey: bookKey, index: target.index, entryID: target.entry.id,
                        size: CGSize(width: image.width, height: image.height))
                }
                for _ in 0..<(ordered == nil ? concurrency : 1) {
                    guard let target = iterator.next() else { break }
                    group.addTask { await fetchOne(target) }
                }
                while await group.next() != nil {
                    guard !Task.isCancelled, let target = iterator.next() else { continue }
                    group.addTask { await fetchOne(target) }
                }
            }
            // 設計書 §7.3: リサイズ・再提示で取り消した古い波は、新しい提示を解放しない。
            guard !Task.isCancelled, run == self.prefetchRun else { return }
            self.initialPrefetchPending = false
            if self.serialReadyPages != nil { self.serialReadyPages = nil }
        }
    }

    private func allowSerialThumbnail(_ index: Int, run: Int) {
        guard run == prefetchRun else { return }
        serialReadyPages?.insert(index)
    }

    /// 生成済みサムネイルの寸法から縦横比を記録する(§4.2.1 の判定材料)。
    /// 縮小生成でも縦横比は保たれるため判定に使える。本の切替や並び替えを
    /// またいで届いた古い完了は bookKey とエントリ id の照合で捨てる
    private func noteThumbnailSize(bookKey: String, index: Int, entryID: Int,
                                   size: CGSize) {
        guard bookKey == snapshot.bookKey,
              snapshot.entries.indices.contains(index),
              snapshot.entries[index].id == entryID,
              size.height > 0,
              measuredAspects[index] == nil else { return }
        let ratio = size.width / size.height
        let threshold = CGFloat(snapshot.singleSetting) / 1000
        let affectsLayout = comicMode && ratio > threshold
        if initialPrefetchPending || affectsLayout {
            objectWillChange.send()
        }
        measuredAspects[index] = ratio
        measuredAspectsRevision &+= 1
    }

    /// セルが自分でサムネイルを要求してよいか(設計書 §5)。初回の波の間は、順序付きの先読みが
    /// 用意し終えたページだけを受け取らせる
    func allowsCellRequest(for index: Int) -> Bool {
        if let serialReadyPages { return serialReadyPages.contains(index) }
        return !initialPrefetchPending || measuredAspects[index] != nil
    }

    /// テスト・診断用: 先読みの完了を待つ
    func waitForPrefetch() async {
        await prefetchTask?.value
    }

    // MARK: - 内部

    /// 本の現在ページを含む画面から表示する(§4.8)。絞り込みで
    /// 現在ページが非表示の場合は先頭画面
    private func showScreenContainingCurrentPage() {
        let layout = layout
        screen = layout.screen(containing: snapshot.currentIndex) ?? 0
        anchorGroup = screen * layout.cellsPerScreen
    }
}
