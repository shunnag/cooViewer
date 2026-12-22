import AppKit
import PrintAppearanceKit
import SwiftUI
import Washi

/// 解析できなかった EPUB を既存の空ページ状態へ載せるための最小ソース
/// (cooViewer-oxr.41)。隣の本への移動に必要な URL だけを保持する。
private struct EPUBParseFailureSource: BookSource {
    let url: URL
    let supportsDateSort = false

    func entries() async throws -> [PageEntry] { [] }

    func image(for entry: PageEntry, maxPixelSize: Int?) async throws -> CGImage {
        throw BookSourceError.unreadable(url)
    }
}

/// EPUB の形式振り分け結果。画像パイプラインへ渡す場合も、Washi の解析済み
/// publication を保持して二重解析を避ける（cooViewer-oxr.42、設計書 §2.4）。
private enum EPUBRouting {
    case handled
    case notHandled(preparsed: EPUBPublication)
}

/// メインウインドウ。本のオープンフロー・表示更新・メニューアクションを担う。
/// 旧 Controller の表示/ナビゲーション部分に相当する(仕様書 §4.1-4.3)。
@MainActor
final class ReaderWindowController: NSWindowController {
    // 先行表示を操作中も、旧本の画像とモデルは正式な採用まで残す。
    // 通常のページ操作・編集・保存には、いま表示している完全な本だけを渡す。
    var book: Book? { openingVolumeView?.ownsPageInput == true ? nil : adoptedBook }
    private var adoptedBook: Book? {
        didSet {
            // 本の切替後に旧世代の保存を公開しない(設計書 §5、§7.3)。
            if oldValue !== adoptedBook { DeferredImageWriter.shared.cancelAll() }
        }
    }
    /// 同期保存で不完全な一覧を確定位置と誤認しないため、復元時の観測を保持する(設計書 §7.4)。
    var imageBookPersistence: ImageBookPersistence?
    /// 現在の本がパスワード付き書庫か(ロック解除前の isEncrypted で判定)。
    /// 超解像ディスクキャッシュを暗号化して残すかの判断に使う(復号済みページを
    /// 平文で残さない。CWE-312)。ロック解除後は isEncrypted が false を返す実装
    /// (PDFSource: isLocked 依存)があるため解除前の値を保持する。ルーペ配線
    /// (別ファイルの extension)から参照するため getter は internal
    private(set) var currentBookIsEncrypted = false
    private let readerView = ReaderView()
    private let pageBar = PageBarView()
    let pageLabel = NSTextField(labelWithString: "")  // +EPUB からも更新する
    /// 開けなかった本の理由等をウインドウ中央に表示するラベル
    private let statusLabel = NSTextField(wrappingLabelWithString: "")
    private let failureButtons = NSStackView()
    private var failureButtonsLeadingConstraint: NSLayoutConstraint?
    private var failureButtonsCenterConstraint: NSLayoutConstraint?
    private let reloadButton = NSButton(title: String(localized: "Reload"), target: nil, action: nil)

    private let partialOpenButton = NSButton(title: String(localized: "Open Without Unreadable Volumes"), target: nil, action: nil)
    private let readerNotice = NSTextField(wrappingLabelWithString: "")
    private var readerNoticeTask: Task<Void, Never>?
    private(set) var lastReaderNotice: String?

    struct OpenRequest {
        let url: URL
        let atPage: Int?
        let atLastPage: Bool
        let allowCollectionDrill: Bool
        let autoOpenDepth: Int
        /// 失敗表示で連続再生は停止済みなので、再読込の要求では常に false を保存する(設計書 §7.4)。
        let fromSlideshow: Bool
        let initialPageURL: URL?
    }

    struct PartialBookState {
        let entries: [PageEntry]
        let sortMode: SortMode
        let readMode: ReadMode
        var missingVolumeCount: Int { entries.filter { $0.unreadableVolume != nil }.count }
        var incompleteSuffix: String { Book.incompleteSuffix(missingVolumeCount: missingVolumeCount) }
    }

    struct FailedOpen {
        let id = UUID()
        let originalPath: String
        let canonicalPath: String
        var url: URL { URL(fileURLWithPath: canonicalPath, isDirectory: false) }
        let source: any BookSource
        let request: OpenRequest
        let failure: AssemblyFailure
        // EPUB 中はページ列だけを持ち回り、画像本の PageCache を保持しない(設計書 §2.4、§7.4)。
        weak var placeholder: Book?
        var partialState: PartialBookState?
        var isPartial: Bool { partialState != nil }
        var isSynthetic = false
        var partialAvailable = false
        let bookWasMissing: Bool
        let sourceReusable: Bool
        var automaticRetryAllowed: Bool
        var autoRetryUsed: Bool
        var automaticRetryArmed: Bool { automaticRetryAllowed && !autoRetryUsed }

        func matches(requestURL: URL, canonicalPath: String) -> Bool {
            originalPath == requestURL.standardizedFileURL.path || self.canonicalPath == canonicalPath
        }
    }

    private(set) var failedOpen: FailedOpen?
    var canOpenWithoutUnreadableVolumes: Bool {
        guard let failed = failedOpen else { return false }
        // ArchiveSource は成功子を保持しないため部分オープンを提供できない(設計書 §7.4)。
        return failed.source is NestedFolderSource && !failed.failure.volumeUnavailable
            && failed.partialAvailable && book === failed.placeholder && book?.isPartial == false
            && failedOpenRetryGeneration == nil
    }
    var partialOpenButtonPresentation: (hidden: Bool, key: String, refusesFocus: Bool) {
        (partialOpenButton.isHidden, partialOpenButton.keyEquivalent, partialOpenButton.refusesFirstResponder)
    }
    private func displaysFailedBook(_ failed: FailedOpen) -> Bool {
        (book != nil && book === failed.placeholder) || (isEPUBMode
            && epubCollectionContext?.partialRecovery?.id == failed.id)
    }

    func partialRecoverySnapshot(for book: Book) -> FailedOpen? {
        guard book.isPartial, var recovery = failedOpen, recovery.placeholder === book else { return nil }
        recovery.partialState = PartialBookState(entries: book.entries, sortMode: book.sortMode,
                                                readMode: book.readMode)
        failedOpen = recovery
        return recovery
    }

    func restorePartialCollectionRecovery() {
        guard let context = epubCollectionContext, let recovery = context.partialRecovery, recovery.isPartial,
              context.source.url == recovery.source.url,
              CanonicalPath.normalize(context.folderURL.path) == CanonicalPath.normalize(recovery.source.url.path) else {
            // 単体 EPUB には合本の同意を引き継がず、保持中の子ソースも解放する(設計書 §7.4、§2.4)。
            clearFailedOpen()
            return
        }
        if failedOpen?.id != recovery.id { failedOpen = recovery }
        epubSession?.collectionContext?.partialRecovery = failedOpen
        observeOpenFailure(generation: openGeneration)
    }

    private(set) var failedOpenRetryGeneration: Int?
    var confirmLastPageRestore: (Int) -> Bool = { page in
        let alert = NSAlert()
        alert.messageText = String(localized: "Go to page \(page + 1)?")
        alert.addButton(withTitle: String(localized: "Go"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        return alert.runModal() == .alertFirstButtonReturn
    }
    private var openBookTask: Task<Void, Never>?
    private var openFailureProbe: (id: UUID, task: Task<Void, Never>)?
    private var openFailureProbeNeedsRecheck = false
    private var openFailureObservers: [any NSObjectProtocol] = []
    var workspaceNotificationCenter = NSWorkspace.shared.notificationCenter
    var openFailureObserverCount: Int { openFailureObservers.count }
    var openFailurePresentation: (text: String, statusHidden: Bool, buttonsHidden: Bool) {
        (statusLabel.stringValue, statusLabel.isHidden, failureButtons.isHidden)
    }
    var bookStatusLayout: (label: NSRect, buttons: NSRect, alignment: NSTextAlignment, fittingWidth: CGFloat) {
        // 制約は描画枠の余白を除く配置枠へ適用されるため、同じ枠同士で照合する(設計書 §7.4)。
        let fitting = statusLabel.alignmentRect(forFrame: NSRect(origin: .zero, size: statusLabel.fittingSize))
        return (statusLabel.alignmentRect(forFrame: statusLabel.frame),
            failureButtons.alignmentRect(forFrame: failureButtons.frame), statusLabel.alignment, fitting.width)
    }
    /// 実ファイルや待機時間に依存せず通常の失敗経路を検証する(設計書 §7.4)。
    var manualRetryMinimumDuration: Duration = .milliseconds(500)
    var manualRetryNow: @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now }
    var manualRetrySleep: @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    private struct RetryFeedback {
        var generation: Int
        let deadline: ContinuousClock.Instant
        let now: @Sendable () -> ContinuousClock.Instant
        let sleep: @Sendable (Duration) async throws -> Void
        var task: Task<Void, Never>?
    }
    private var minimumRetryFeedback: RetryFeedback?
    var openingProgressIsVisible: Bool { !openingProgressBox.isHidden }
    var openReachabilityPolicy = AssemblyRetryPolicy.default
    var openMountPointExists: @Sendable (URL) async -> Bool = { url in
        await FileManagerProbe.queue(for: url).run { FileManager.default.fileExists(atPath: url.path) }
    }
    struct SourceRequest {
        let url: URL
        let readSubFolders: Bool
        let passwordProvider: NestedPasswordProvider?
        let publication: EPUBPublication?
        let unlocker: NestedUnlocker?
    }
    var openSourceFactory: (SourceRequest) async throws -> any BookSource = { request in
        try await BookSourceFactory.make(for: request.url, readSubFolders: request.readSubFolders,
            nestedPasswordProvider: request.passwordProvider, preparsedEPUB: request.publication,
            unlocker: request.unlocker)
    }

    /// オープン進捗 HUD(大書庫入りフォルダの統合など、開くのに時間が
    /// かかるときだけ中央に表示。設計書 §2.4 補)
    private let openingProgressBox = NSView()
    private let openingProgressSpinner = NSProgressIndicator()
    private let openingProgressLabel = NSTextField(labelWithString: "")
    /// ドラッグジェスチャの方向 HUD(+Input から駆動。設計書 §2.4 の新規機能)
    let gestureHUD = GestureHUDView()
    private var pendingOpeningVolume: (volume: NestedFolderSource.OpeningVolume, readsFromLeft: Bool)?
    private(set) var openingVolumeView: OpeningVolumeView?
    /// 進捗表示を所有しているオープン処理の世代(nil = 進行中なし)
    private var openingFlowGeneration: Int?
    private var openingProgressName = ""
    private var openingProgressCounts: (done: Int, total: Int)?
    private var openingRetryName: String?

    let settings: SettingsStore
    /// 網かけの表示の切 ↔ 入でエンジンを準備・解放する契機(設計書 §5)。テストは記録用に差し替える
    var printAppearanceLifecycle = PrintAppearanceLifecycle.shared
    /// 本の保存先を明示する。通常は共有ストア、検証時は隔離ストアを渡す。
    let history: BookHistoryStore
    var bindings = BindingConfiguration.load()

    /// 入力ディスパッチ(+Input.swift)からのビューアクセス
    var readerViewForInput: ReaderView { readerView }

    // MARK: リフロー EPUB モード(実装は +EPUB.swift。設計書 §2.4 EPUB 対応)
    /// リフロー EPUB の表示ビュー(初回オープン時に生成し readerView と入替表示)
    var epubView: EPUBReaderView?
    /// EPUB の WebKit 内容を拡大するルーペと、その非ヒットテストホスト
    var epubLoupe: LoupeController?
    var epubLoupeHost: EPUBLoupeHostView?
    /// 一冊の読書状態。ビューと入力モニタはウインドウで再利用する。
    var epubSession: EPUBReadingSession?
    /// ナビゲーション側が読む本の識別情報は同じセッションから取得する。
    var epubPublication: EPUBPublication? { epubSession?.publication }
    var epubBookURL: URL? { epubSession?.url }
    var epubCollectionContext: EPUBCollectionContext? { epubSession?.collectionContext }

    /// WKWebView がキーイベントを食うため、EPUB モード中はローカルモニタで拾う
    var epubKeyMonitor: Any?
    /// EPUB モード中、readerView が隠れて拾えなくなるハードウェアの
    /// スワイプ/回転ジェスチャをローカルモニタで拾い直す(監査 #10)
    var epubGestureMonitor: Any?
    /// EPUB モードの 2 本指水平スクロールを必要時だけ横取りするモニタ
    var epubScrollMonitor: Any?
    var epubScrollGesture = EPUBScrollGestureRecognizer()
    /// EPUB モードの中・サイドボタンを画像本と同じ規則で拾うモニタ(設計書 §2.4)
    var epubMouseMonitor: Any?
    /// 中・サイドボタンの押下〜解放を分類し、EPUB 退出時にリセットする
    var epubMouseRecognizer = MouseGestureRecognizer()
    /// EPUB モードで拾った回転ジェスチャの累積。前の本の途中の角度は次の提示へ持ち越さない
    var epubRotationGesture = RotationGestureAccumulator()
    /// EPUB 提示の世代。presentReflowableEPUB へ至る全入口(単体オープン・合本
    /// 自動入場・合本横断)で採番し、提示直前で照合する。合本内の EPUB↔EPUB 移動は
    /// openBookFlow(openGeneration)を通らないため、提示専用にもう 1 本持つ
    /// (last-request-wins を保証。ThumbnailOverlayModel.presentationEpoch と同型)
    var epubPresentEpoch = 0
    /// 同一 URL の並行 EPUB 解析を 1 本に束ねる(往復連打での無制限並走を防ぐ)
    let epubParseCoalescer = EPUBParseCoalescer()
    /// 合本の往来と失敗マーカーは、個別 EPUB の提示をまたいで保持する。
    let collectionNavigation = CollectionNavigationState()
    /// コレクション一覧の展開(census 収集 → 差し替え)の進行タスク
    var collectionOverlayTask: Task<Void, Never>?
    /// 表示中の展開済みコレクション一覧(refreshDisplay の follow が
    /// 未展開へ巻き戻さないための対応表)
    var activeCollectionOverlay: ActiveCollectionOverlay?
    /// ページバー・本文位置の全体基準化。サムネイルの寿命とは独立して構築する。
    let collectionPageMaps = CollectionPageMapState()

    /// フルスクリーンのカーソル自動非表示(仕様書 §3.3)
    private lazy var cursorHideTimer = AutoHideTimer(interval: 3) {
        NSCursor.setHiddenUntilMouseMoves(true)
    }
    /// アプリと同寿命のため解除しない(Swift 6 の nonisolated deinit 制約)
    private var settingsObserver: (any NSObjectProtocol)?
    private var appliedSpoolSettings: (book: ObjectIdentifier, settings: ReaderSettingsSnapshot.Spool)?
    private var powerStateObserver: (any NSObjectProtocol)?
    private var memoryPressureObserver: (any NSObjectProtocol)?
    /// ウインドウの隠蔽・アプリの前面性(先読みの実行モードを変える)
    private var activityObservers: [any NSObjectProtocol] = []
    var slideshowTimer: Timer?
    /// 2 本指スワイプ(ページ間スワイプ)の追跡状態(+Input.swift)
    var swipeTrackingActive = false
    var swipeTrackingDeltaX: CGFloat = 0
    var originalSizePanel: NSPanel?
    /// ファイル情報パネル(File > ファイル情報を表示)
    var fileInfoPanel: NSPanel?
    /// ファイル情報を再要求した場合、先の取得結果でパネルを上書きしない。
    var fileInfoGeneration = 0
    /// 検証用: 最後に表示したファイル情報(--show-file-info のスナップショット。
    /// ヘッドレス実行ではパネルのレイヤーが描画されないため ImageRenderer で描く)
    var fileInfoDebugDetails: PageFileInfo.Details?

    /// サムネイルオーバーレイ(ウインドウ内表示。仕様書 §4.8)
    let thumbnailOverlayModel: ThumbnailOverlayModel
    var thumbnailHostingView: NSHostingView<ThumbnailOverlayView>?

    /// しおり編集シート(仕様書 §4.7.2)
    var bookmarkEditorWindow: NSWindow?

    /// 事前準備済みの「次の本」(巻末接近時にバックグラウンドでスプール開始)。
    var preparedNextBook: (path: String, source: any BookSource)?
    /// 次の EPUB は展開せず publication の解析だけ先行する
    /// （cooViewer-oxr.45、設計書 §2.4）。
    private(set) var backgroundPreparationTask: Task<Void, Never>?
    var preparedNextEPUB: (path: String, publication: EPUBPublication)?
    var preparingNextBookPath: String?
    /// 同フォルダの本一覧のキャッシュ(+Library。巻末付近の毎ページ走査対策)
    var cachedSiblings: (parent: String, paths: [String], timestamp: Double)?
    /// 進行中の兄弟走査(親フォルダ単位の単一飛行。巻末付近の毎ページ呼び出しが
    /// NAS への走査を並列に積まないため。設計書 §7.3)
    var siblingScan: (parent: String, task: Task<[String], Never>)?
    /// ディレクトリ列挙・存在判定の注入点(テストは遅延する偽物へ差し替える)
    var fileSystemProbe: any FileSystemProbing = FileManagerProbe()
    var mediaProbe: @MainActor (URL, Bool) async -> MediaSpeedProbe.Resolution = MediaSpeedProbe.resolve

    /// ページバーホバーのサムネイルバブル(仕様書 §3.4)
    private let pageBarBubble = NSView()
    private let bubbleImageView = NSImageView()
    private let bubbleLabel = NSTextField(labelWithString: "")
    /// 吹き出しが指す先。画像本と EPUB、合本全体と 1 冊では同じ番号でも別の画面なので区別する。
    enum BubbleHoverKey: Equatable {
        case imageBookPage(Int)
        case epubCollectionPage(Int)
        case epubBookPage(Int)
        /// census 未完了で進行率だけを出している
        case epubProgress
    }
    private var bubbleHoverKey: BubbleHoverKey?
    /// ホバーサムネイルの進行中/待機中ジョブ(スクラブで EPUB のオフスクリーン
    /// レンダー FIFO にジョブを積み残さないよう、常に in-flight 1 本+最新 1 本
    /// にコアレスする。配達ガードだけでは「結果」しか捨てられない)。
    /// bubbleThumbnailTask が nil でない間が in-flight
    private var bubbleThumbnailTask: (id: UUID, task: Task<Void, Never>)?
    private var bubbleThumbnailPending: (key: BubbleHoverKey, request: () async -> CGImage?)?

    /// 壊れページ用の実行時生成プレースホルダ(多言語対応。旧 broken.png の置換)
    private lazy var brokenPlaceholder: CGImage? = PlaceholderImage.make(
        text: String(localized: "This page could not be loaded."))

    /// 開けなかった本の理由(空の本の汎用メッセージと区別するため保持)
    private var lockedBookReason: String?

    /// 直近に表示したスプレッドのページ index 列(サムネイルの強調に使う)
    private(set) var lastSpreadIndices: [Int] = []
    /// アニメページの読み込み時実効キャップ(entry.id → px)。ウインドウ拡大
    /// での再デコード判定に使う(本切替時にリセット)
    var loadedAnimationFrameCaps: [Int: Int] = [:]

    /// 開くフローの世代(連打時に古いフローが新しい本を上書きしないための番号)
    var openGeneration = 0  // +EPUB(コレクション自動入場)も競合ガードに読む
    /// 次/前の本要求の番号(+Library.swift openAdjacentBook)。兄弟一覧待ちで失効した
    /// 要求が、後発の要求が立てた合本復帰フラグを消さないための所有者照合
    var adjacentBookRequest = 0
    /// 本の切替中はスライドショーの tick を保留する。世代付きの一時状態であり、
    /// 表示確定または後発オープンによる世代失効後に openBookFlow が解除する
    var isOpeningBook = false
    /// 消費したスワイプの慣性イベントを飲み込むあいだ true(+Input.swift)
    var swipeConsumeMomentum = false

    /// 表示更新の世代。連打時に古い await 結果が新しい表示を上書きしないための番号
    private(set) var displayGeneration = 0

    /// 次の refreshDisplay に伝えるページ送りの向き(ページ送り系アクションが
    /// 設定し、消費されたら nil に戻る)。nil のままの再表示(ジャンプ・
    /// 設定変更等)ではめくり効果を付けない
    var pendingTurnForward: Bool?

    /// スワイプ追従カールの状態(+Input.swift の状態機械)
    enum InteractiveCurlPhase: Equatable {
        case starting  // モデル移動と準備が非同期進行中
        case active    // オーバーレイを指に追従中
        case finished                 // オーバーレイなしで切替済み(以後何もしない)
        case unavailable              // この操作では従来動作(離した時に判定)
    }
    var interactiveCurlPhase: InteractiveCurlPhase?
    var interactiveCurlProgress: CGFloat = 0
    /// await をまたぐ準備・表示・取消は、このセッションを所有する間だけ行う。
    final class InteractiveCurlSession {
        let book: Book
        let forward: Bool
        var origin: Book.NavigationCheckpoint?
        var destination: Book.NavigationCheckpoint?
        var oldContent: CGImage?
        var task: Task<Void, Never>?
        let preceding: InteractiveCurlSession?
        var committed = false

        init(book: Book, forward: Bool, preceding: InteractiveCurlSession?) {
            self.book = book
            self.forward = forward
            self.preceding = preceding
        }
    }
    var interactiveCurlSession: InteractiveCurlSession?
    var pendingCommittedCurl: InteractiveCurlSession?
    /// マウスドラッグ起点のカール追従(interactiveCurlPhase はスワイプと共有。
    /// 設計書 §2.4 の新規機能)
    var mouseCurlTracking = false
    var mouseCurlDelta: CGFloat = 0
    /// カール追従がドラッグを消費した(直後のクリック/ジェスチャ発火を抑止)
    var mouseCurlConsumedGesture = false
    /// スマートズーム直後の非同期再デコードでスクロール位置が先頭へ戻される
    /// 場合に再適用するアンカー(同一スプレッドのときだけ消費)
    var pendingScrollAnchor: (ratio: CGPoint, index: Int)?
    /// 連続ピンチズーム確定時の cap 上昇再デコードで、setPages が zoomScale=1 に
    /// 落とすため、倍率とアンカーを再適用する(同一スプレッドのときだけ消費)
    var pendingZoom: (scale: CGFloat, ratio: CGPoint, index: Int)?
    /// クイックルーペ(深押し中のみ表示)を保持中か。解放で畳む。
    /// ⌘L 等の常時表示トグルで出したルーペは対象外
    var forceClickLoupeHeld = false
    /// ルーペの倍率・ページ・本の変更で旧画像取得を失効させる。
    var loupeImageTask: Task<Void, Never>?
    var loupeImageGeneration = 0

    /// ページ番号/ページバーの位置・寸法制約(設定変更で組み直す。仕様書 §3.4)
    private var indicatorConstraints: [NSLayoutConstraint] = []
    /// リサンプル進行中インジケーター(ページバーの横。設計書 §5 描画品質)。
    /// 白いページ上でも見えるよう、半透過の角丸黒背景(box)に載せる
    private let resampleSpinner = NSProgressIndicator()
    private let resampleSpinnerBox = NSView()
    private var resampleSpinnerShowTask: Task<Void, Never>?
    /// 表示中スプレッドの処理が進行中か(濃い表示)
    private var displayResampleActive = false
    /// 先読みの処理が進行中か(薄い表示。ソフト停止で新旧タスクが
    /// 重なることがあるためカウントで持つ)
    private var prefetchResampleCount = 0
    /// 先読みリサンプルの計画枚数と処理済み枚数(アクティビティ窓の残数用)
    private var prefetchPlannedPages = 0
    private var prefetchDonePages = 0
    /// アクティビティ窓向け: 先読みリサンプルの進行中件数
    var prefetchResampleActiveCount: Int { prefetchResampleCount }
    /// アクティビティ窓向け: 先読みリサンプルの計画枚数(M)と残り枚数(N)。
    /// 先読み中でなければ (0, 0)
    var prefetchPlannedPageCount: Int { prefetchPlannedPages }
    var prefetchRemainingPageCount: Int { max(0, prefetchPlannedPages - prefetchDonePages) }
    /// アクティビティ窓向け: 先読みが処理中のエントリ ID(直列 1 件)
    var preresamplingEntryIDValue: Int? { preresamplingEntryID }
    /// アクティビティ窓向け: 表示中スプレッドのリサンプルが進行中か
    var displayResampleActiveValue: Bool { displayResampleActive }
    /// 事前リサンプルの実行モード(アクティビティ窓の計画が実際と同じ入力を使うため)
    var currentPreresampleModeValue: PreresamplePolicy.Mode? {
        book.map(currentPreresampleMode(for:))
    }
    /// アクティビティ窓向け: 開いている本の書庫ソース(スプール統計用。
    /// フォルダ/PDF/ネスト統合では nil)
    var currentArchiveSource: ArchiveSource? { book?.source as? ArchiveSource }
    /// 再計画は止めても、新計画に残るページ処理は別の所有者で保つ(設計書 §5)。
    private var preresampleTask: Task<Void, Never>?
    private var animationTasks: [UUID: Task<Void, Never>] = [:]
    private(set) var imageBookUnloadTask: Task<Void, Never>?
    let preresampleJobs = PreresampleJobs()
    private var preresamplingEntryID: Int? { preresampleJobs.currentEntryID }
    /// 旧計画が後から新しいページを始めたり、新計画の保持対象を変えないための世代(設計書 §7.3)。
    private var preresampleRun = 0
    /// 直近の計画時の実行モード(可視性・前面性の通知が同じモードなら組み直さない)
    private var lastPreresampleMode: PreresamplePolicy.Mode?
    /// 表示中スプレッドのエントリ ID 集合(上記判定に使う)
    private var displayedEntryIDs: Set<Int> = []
    private var appliedIndicatorLayout: ReaderSettingsSnapshot.IndicatorLayout?
    /// 自動隠し(仕様書 §3.4: マウス移動で復活+2 秒で非表示)
    private lazy var indicatorHideTimer = AutoHideTimer(interval: 2) { [weak self] in
        guard let self else { return }
        self.indicatorsTemporarilyVisible = false
        self.updateIndicatorVisibility()
    }
    private var indicatorsTemporarilyVisible = true
    /// applySettings の一括化フラグ(defaults 連続書込対策)
    private var applySettingsScheduled = false
    /// 最後に適用した設定と、そのときの表示対象。設定が同じでも、本・ページの有無・EPUB モードが
    /// 変わっていれば、表示対象に依存する種類だけを適用し直す(オープン中の設定変更は新しい本へ届いていない)
    private struct AppliedSettings {
        let settings: ReaderSettingsSnapshot
        /// 解放後に同じ番地へ作られた別の本と取り違えないよう、識別子ではなく弱参照で照合する
        weak var book: Book?
        let hasPages: Bool
        let isEPUBMode: Bool
    }
    private var appliedSettings: AppliedSettings?

    init(window: NSWindow?, history: BookHistoryStore = .shared, settings: SettingsStore = .shared,
         thumbnailOverlayModel: ThumbnailOverlayModel = ThumbnailOverlayModel()) {
        self.history = history
        self.settings = settings
        self.thumbnailOverlayModel = thumbnailOverlayModel
        super.init(window: window)
    }

    required init?(coder: NSCoder) {
        history = .shared
        settings = .shared
        thumbnailOverlayModel = ThumbnailOverlayModel()
        super.init(coder: coder)
    }

    convenience init() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 900, height: 700),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "cooViewer"
        window.collectionBehavior = [.fullScreenPrimary]
        window.minSize = NSSize(width: 300, height: 200)
        // macOS 26 のタイル状態(フィル等)は復元前に autosave 文字列から外す。
        // フレーム自体は保存値のまま使うので終了時の見た目どおりに復元されるが、
        // tilingState 付きのまま復元すると WindowManager がタイルを再確立して
        // 保存し直し、以後ウインドウを動かしても古いフィルが毎回蘇る
        // (自己永続化)ため、タイルとしては復活させない
        Self.untileSavedWindowFrame()
        window.setFrameAutosaveName("ReaderWindow")
        window.isReleasedWhenClosed = false  // 閉じても解放せず再表示できるように
        self.init(window: window)

        setUpContentViews(in: window)
        // 初回起動(保存フレームがまだ無い)のときだけ中央へ。以降は
        // setFrameAutosaveName が前回の位置・サイズを復元する。AppKit は復元時に
        // constrainFrameRect でウインドウを必ず画面内へ収める(解像度変更・ディスプレイ
        // 取り外し後も画面外に出ない。隔離クローンで実測確認済み)ので、独自の画面解像度
        // ゲートは冗長。かつて不一致時に呼んでいた window.center() は autosave の保存位置を
        // 上書きしてしまい、クラッシュ/強制終了で解像度記録が残らないと毎回中央へ
        // リセットされていた(b19 の「位置が保存されない・リセットされる」報告の原因)。
        if UserDefaults.standard.string(forKey: "NSWindow Frame ReaderWindow") == nil {
            window.center()
        }
        window.delegate = self
        readerView.delegate = self
        applySettings()
        settingsObserver = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                // 1 runloop 内の連続書込(スライダー操作・ウインドウ枠保存等)を
                // 1 回の適用にまとめる(続けて書く複数のキーの途中の組合せを適用しない)
                guard let self, !self.applySettingsScheduled else { return }
                self.applySettingsScheduled = true
                DispatchQueue.main.async {
                    self.applySettingsScheduled = false
                    self.applySettings()
                }
            }
        }
        _ = PowerStateMonitor.shared
        powerStateObserver = NotificationCenter.default.addObserver(
            forName: PowerStateMonitor.didChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.replanForPowerState() }
        }
        // 圧迫源は本やキャッシュより先に起動しておく(shared は遅延生成)
        _ = MemoryPressureMonitor.shared
        memoryPressureObserver = NotificationCenter.default.addObserver(
            forName: MemoryPressureMonitor.didChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.replanForMemoryPressure() }
        }
        // 隠蔽・最小化・アプリ非表示では先読みを止め、非前面では次の見開きだけに
        // 絞る(設計書 §5)。可視に戻ったときの再計画もこの一本で行う
        let activity: [(Notification.Name, AnyObject?)] = [
            (NSWindow.didChangeOcclusionStateNotification, window),
            (NSApplication.didBecomeActiveNotification, nil),
            (NSApplication.didResignActiveNotification, nil),
        ]
        activityObservers = activity.map { name, object in
            NotificationCenter.default.addObserver(forName: name, object: object, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.replanPreresampleForActivity() }
            }
        }
    }

    /// 可視性・前面性の変化で再計画し、隠蔽時はページ処理も止める(設計書 §5)。
    /// 可視のまま届く隠蔽通知では、モードが変わらなければ組み直さない。
    private func replanPreresampleForActivity() {
        guard book.map(currentPreresampleMode(for:)) != lastPreresampleMode else { return }
        preresampleAdjacentSpread()
    }

    /// いまの可視性・前面性・省エネ条件から先読みの実行モードを決める(設計書 §5)
    private func currentPreresampleMode(for book: Book) -> PreresamplePolicy.Mode {
        PreresamplePolicy.mode(
            windowVisible: window?.occlusionState.contains(.visible) ?? false,
            appActive: NSApp.isActive,
            conserveEnergy: book.mediaProfile.shouldConserveEnergy)
    }

    /// 電力変更は先読みだけを再計画し、表示中ページと既存 reader は保つ(設計書 §5)。
    /// 方針の変更は Washi の画面外方針も変えるため、生きている EPUB ビューとアトラスへ渡す
    /// (Washi は次のジョブから反映し、進行中の census を捨てない)。
    private func replanForPowerState() {
        let offscreenPolicy = EPUBOffscreenSettings.energyPolicy
        epubView?.offscreenEnergyPolicy = offscreenPolicy
        EPUBAtlasStore.shared.applyEnergyPolicy(offscreenPolicy)
        guard let book else { return }
        applyAdvancedSettings(to: book)
        // 省エネ条件の切替で先読み深さを即座に組み直す(次のめくりまで媒体既定値のままにしない)
        updatePrefetchDepth(book: book, images: readerViewForInput.images)
        book.reschedulePrefetch()
        preresampleAdjacentSpread()
        thumbnailOverlayModel.applyMediaProfile(book.mediaProfile)
        Task { [weak self] in
            await book.source.applyMediaProfile(book.mediaProfile)
            guard let self, self.book === book else { return }
            book.reschedulePrefetch()
        }
    }

    /// 圧迫段階の変化はデコード先読みの深さだけを一度組み直す(設計書 §5)。
    /// PageCache 自身の追従は MainActor へ跳ぶ Task なので順序が保証されない。先に同期で
    /// 適用して、計画が新しい実効上限を読むようにする(二重適用は冪等)
    private func replanForMemoryPressure() {
        guard let book else { return }
        book.applyMemoryPressure(MemoryPressureMonitor.shared.memoryPressureLevel)
        updatePrefetchDepth(book: book, images: readerViewForInput.images)
        book.reschedulePrefetch()
    }

    /// 版面余白プリセット(EPUBPageMargins: 0=狭い/1=標準/2=広い)→ Washi の
    /// insets。下辺はノンブルの居場所として最低限を確保する
    static func epubInsets(forMargins preset: Int) -> EPUBReaderInsets {
        switch preset {
        case 0: EPUBReaderInsets(top: 28, left: 24, bottom: 30, right: 24)
        case 2: EPUBReaderInsets(top: 76, left: 96, bottom: 64, right: 96)
        default: EPUBReaderInsets(top: 56, left: 56, bottom: 52, right: 56)
        }
    }

    /// 設定を即時反映する(設計書 §2.4: 旧 Cancel ロールバック方式からの仕様変更)。
    /// defaults の変更通知のたびに呼ばれるので、設定の控えが前回と同じなら何もせず、違えば変わった種類だけを
    /// 適用する(cooViewer-b4xr)。設定は控えからだけ使う(ReaderSettingsSnapshot)
    func applySettings() {
        // 同名のプロパティを隠し、控えに無い設定をここで使えないようにする
        let settings = ReaderSettingsSnapshot(self.settings)
        // サムネイルのセルサイズ(設定スライダ → 開いている一覧へ即時反映。
        // 一覧側のピンチ確定が書いた同値は equality ガードで無視される)。
        // 未確定のピンチで動く一覧側の値と照合するため、控えが同じでも通す
        thumbnailOverlayModel.syncCellSize(settings.thumbnailCellSize)
        let hasPages = (book?.pageCount ?? 0) > 0
        let previous = appliedSettings?.settings
        let contextChanged = appliedSettings.map {
            $0.book !== book || $0.hasPages != hasPages || $0.isEPUBMode != isEPUBMode
        } ?? true
        guard contextChanged || previous != settings else { return }
        appliedSettings = AppliedSettings(settings: settings, book: book, hasPages: hasPages, isEPUBMode: isEPUBMode)

        if previous?.bindings != settings.bindings {
            bindings = BindingConfiguration.load(from: settings.bindings)  // 編集タブの変更を即時反映
        }
        // EPUB は設定どうしだけを比べ、表示対象の変化では適用し直さない。入場直後の無関係な書込
        // (ウインドウ枠の保存)で検索着地を消さないため(cooViewer-oxr.83)
        let epubSettingsChanged = Self.epubSettingsActuallyChanged(
            previous: previous?.epub, current: settings.epub)
        let epubThumbnailSettingsChanged = Self.epubThumbnailSettingsActuallyChanged(
            previous: previous?.epub, current: settings.epub)
        // EPUB 表示モード中のみ設定を反映する(退出後の隠れたビューへ流すと、
        // 見えない本の再ページ割り+全文 census が走る。再入場時は
        // presentReflowableEPUB が syncEPUBViewSettings で追い付かせる)
        if epubSettingsChanged {
            if isEPUBMode {
                clearEPUBSearchHighlight()
                if !settings.epub.footnotePopover {
                    // 表示中に設定を OFF にした場合も旧ポップオーバーと抽出 Task を
                    // 直ちに畳む(cooViewer-oxr.32、設計書 §2.4)。
                    dismissEPUBFootnote()
                }
                syncEPUBViewSettings(settings.epub)
            }
        }
        if epubThumbnailSettingsChanged {
            refreshVisibleEPUBThumbnailOverlay()
        }
        // ルーペの内容は版面・配色か倍率が変わったときだけ取り直す
        if epubThumbnailSettingsChanged || previous?.loupeRate != settings.loupeRate {
            refreshEPUBLoupeSnapshot()
        }
        let display = settings.display
        let filterChanged = readerView.interpolation != display.interpolation
            || readerView.noiseReductionLevel != display.noiseReductionLevel
        readerView.interpolation = display.interpolation
        readerView.noiseReductionLevel = display.noiseReductionLevel
        // 描画品質が変われば新条件で再計画し、同じキーでも処理条件を照合する(設計書 §5)。
        if filterChanged {
            preresampleAdjacentSpread()
        }
        // 網点処理を入れたらエンジンの準備を積み、切ったら手放す。本の有無によらず、切 ↔ 入の変わり目だけ
        // (設計書 §5)。準備は直列キューで、続いて積まれる新しい見開きの処理より先に走る
        printAppearanceLifecycle.observe(enabled: display.printAppearanceRequest != nil)
        // 本はすでに同じ段階で読み込まれていることがあるので、本の側の値と比べる
        if let book, book.printAppearanceLevel != display.printAppearanceRequest {
            applyPrintAppearance(display, to: book)
        }
        if previous?.viewBackgroundColor != settings.viewBackgroundColor {
            readerView.backgroundColor = settings.viewBackgroundColor
        }
        if previous?.indicatorStyle != settings.indicatorStyle {
            applyIndicatorStyle(settings.indicatorStyle)
        }
        layoutPageIndicators(settings.indicatorLayout)
        if contextChanged || previous?.indicatorVisibility != settings.indicatorVisibility {
            updateIndicatorVisibility(settings.indicatorVisibility)
        }
        // 表示モードは設定ウインドウ/メニューのどちらからでも変わる
        // (共に defaults "FitMode" 経由。ここが唯一の反映点)
        if readerView.fitMode != display.fitMode {
            readerView.fitMode = display.fitMode
            refreshDisplayIfCapRaised()
        }
        if let book, book.pageCount > 0 {
            // 見開きしきい値・表紙単ページの変更は現表示を再判定する(仕様書 §6.3)
            var pairingChanged = false
            if book.singleSetting != display.singleSetting {
                book.singleSetting = display.singleSetting
                pairingChanged = true
            }
            if book.coverSingleFirst != display.spreadCoverSingle {
                book.coverSingleFirst = display.spreadCoverSingle
                pairingChanged = true
            }
            if pairingChanged {
                // ページの区切り(偶奇)も先頭起点で組み直してから再表示する
                // (途中ページで切り替えても 3-4 → 2-3 のように即座に変わる)
                Task {
                    guard await book.reanchorToLeadingPartition(), book === self.book else { return }
                    await refreshDisplay()
                }
            }
            if contextChanged || previous?.display != display {
                applyAdvancedSettings(display, to: book)
            }
            // オープン側も同じ控え(appliedSpoolSettings)へ刻印するので、比較は受け手に任せる
            applySpoolSettings(settings.spool, to: book)
        }
        readerView.singleSetting = display.singleSetting
    }

    /// ページ番号/ページバーの見た目(仕様書 §3.4, §6.1)
    private func applyIndicatorStyle(_ settings: ReaderSettingsSnapshot.IndicatorStyle) {
        pageLabel.font = settings.pageNumFont
        pageLabel.textColor = settings.pageNumTextColor
        pageLabel.backgroundColor = settings.pageNumBackgroundColor
        pageLabel.layer?.borderColor = settings.pageNumBorderColor.cgColor
        pageLabel.layer?.borderWidth = 1
        pageBar.backgroundColor = settings.pageBarBackgroundColor
        pageBar.borderColor = settings.pageBarBorderColor
        pageBar.readColor = settings.pageBarReadColor
    }

    /// 網点処理の設定の反映(設計書 §5)。表示先の色の変更と同じ手順: 本のキャッシュを新しい印へ替え、
    /// 進行中の表示・事前リサンプル・ルーペの要求を失効させてから表示し直す。表示中の見開きは
    /// 新しい見開きが揃うまで残り、一度に差し替わる(未処理の画素や古い印の画素を挟まない)。
    /// 先読みの深さも先に組み直し、切っていたときの深さで最初の先読みを計画しない
    private func applyPrintAppearance(_ settings: ReaderSettingsSnapshot.Display, to book: Book) {
        guard book.updatePrintAppearance(settings.printAppearanceRequest) else { return }
        invalidatePendingDisplay()
        cancelPreresampling()
        updatePrefetchDepth(settings, book: book, images: readerViewForInput.images)
        // EPUB 表示モード中は隠れた画像の表示を作り直さない(戻るときの refreshDisplay が新しい印で読む)
        guard !isEPUBMode else { return }
        Task { [weak self] in await self?.refreshDisplay() }
    }

    private func applySpoolSettings(to book: Book, refineProfile: Bool = false) {
        applySpoolSettings(.init(settings), to: book, refineProfile: refineProfile)
    }

    private func applySpoolSettings(_ settings: ReaderSettingsSnapshot.Spool, to book: Book,
                                    refineProfile: Bool = false) {
        let limit = settings.archiveSpoolSizeLimit
        let id = ObjectIdentifier(book)
        if !refineProfile, let appliedSpoolSettings, appliedSpoolSettings.book == id,
           appliedSpoolSettings.settings == settings { return }
        appliedSpoolSettings = (id, settings)
        // 設定変更前に先読み準備済みの次巻書庫は古いスプール設定を抱えるため破棄する(cooViewer-lskj)。
        preparedNextBook = nil
        backgroundPreparationTask?.cancel()
        backgroundPreparationTask = Task { [weak self, weak book] in
            guard let self, let book, self.book === book, !Task.isCancelled else { return }
            let profile = await self.effectiveMediaProfile(for: book.source.url)
            guard self.book === book, !Task.isCancelled else { return }
            let profileChanged = book.mediaProfile != profile
            book.mediaProfile = profile
            await book.source.applyMediaProfile(profile)
            guard self.book === book, !Task.isCancelled else { return }
            if profileChanged {
                self.applyAdvancedSettings(to: book)
                self.thumbnailOverlayModel.applyMediaProfile(profile)
                book.reschedulePrefetch()
            }
            guard self.book === book, !Task.isCancelled else { return }
            await book.source.configureSpooling(sizeLimit: limit)
            guard self.book === book, !Task.isCancelled else { return }
            await book.source.beginBackgroundPreparation(spoolSizeLimit: limit)
        }
    }

    /// UserDefaults 全体の通知から EPUB に関係する変更だけを抽出する
    /// (cooViewer-oxr.83)。初回は同期が必要なので変更ありとして扱う。
    nonisolated static func epubSettingsActuallyChanged(
        previous: EPUBSettingsFingerprint?,
        current: EPUBSettingsFingerprint
    ) -> Bool {
        previous != current
    }

    /// サムネイル画像へ影響しない操作設定では一覧を作り直さない
    /// (cooViewer-oxr.64 / cooViewer-oxr.63、設計書 §2.4 EPUB 対応)。
    nonisolated static func epubThumbnailSettingsActuallyChanged(
        previous: EPUBSettingsFingerprint?,
        current: EPUBSettingsFingerprint
    ) -> Bool {
        guard let previous else { return true }
        return previous.fontScale != current.fontScale
            || previous.showsPageFurniture != current.showsPageFurniture
            || previous.pageMargins != current.pageMargins
            || previous.defaultFontFamily != current.defaultFontFamily
            || previous.theme != current.theme
            || previous.forcesReadableColors != current.forcesReadableColors
            || previous.hidesFootnoteAsides != current.hidesFootnoteAsides
            || previous.lineHeightScale != current.lineHeightScale
            || previous.letterSpacing != current.letterSpacing
            || previous.paragraphSpacing != current.paragraphSpacing
            || previous.forceFont != current.forceFont
            || previous.hidesRuby != current.hidesRuby
            || previous.showsPrintPage != current.showsPrintPage
    }

    /// 位置(4 隅)と寸法の制約を設定から組み直す(仕様書 §6.1
    /// PageNumPosition/PageBarPosition: 0=左上/1=右上/2=左下/3=右下)。
    /// 同じ隅を指すときはページ番号とバーを縦に積む(旧既定の並び)
    private func layoutPageIndicators(_ settings: ReaderSettingsSnapshot.IndicatorLayout) {
        guard let contentView = window?.contentView, settings != appliedIndicatorLayout else { return }
        appliedIndicatorLayout = settings
        let numPosition = settings.pageNumPosition
        let barPosition = settings.pageBarPosition
        let barSize = settings.pageBarSize

        NSLayoutConstraint.deactivate(indicatorConstraints)
        var constraints = [
            pageBar.widthAnchor.constraint(equalToConstant: barSize.width),
            pageBar.heightAnchor.constraint(equalToConstant: barSize.height),
        ]
        func pinHorizontally(_ view: NSView, position: Int) {
            constraints.append(position % 2 == 0
                ? view.leadingAnchor.constraint(
                    equalTo: contentView.leadingAnchor, constant: 8)
                : view.trailingAnchor.constraint(
                    equalTo: contentView.trailingAnchor, constant: -8))
        }
        pinHorizontally(pageLabel, position: numPosition)
        pinHorizontally(pageBar, position: barPosition)
        // 進行スピナーはページバーの内側(ウインドウ中央寄り)にバーと同じ高さで
        constraints += [
            resampleSpinnerBox.widthAnchor.constraint(equalToConstant: barSize.height),
            resampleSpinnerBox.heightAnchor.constraint(equalToConstant: barSize.height),
            resampleSpinnerBox.centerYAnchor.constraint(equalTo: pageBar.centerYAnchor),
            barPosition % 2 == 0
                ? resampleSpinnerBox.leadingAnchor.constraint(
                    equalTo: pageBar.trailingAnchor, constant: 6)
                : resampleSpinnerBox.trailingAnchor.constraint(
                    equalTo: pageBar.leadingAnchor, constant: -6),
        ]
        let stacked = numPosition == barPosition
        // 長いファイル名対策(仕様書 §3.4 のファイル名併記が横へ伸びる):
        // (a) ラベルはウインドウの反対端を超えない(必須制約。圧縮耐性を
        //     下げてあるので超過分は尾部省略に落ちる)。
        // (b) バーと同じ上下帯の別コーナーに置かれたときは、バー内側の
        //     スピナー箱(常設・バーに隣接)との間隔も強制して食い込みを防ぐ。
        //     バー非表示設定では張らない(不要な切り詰めを避ける)
        constraints.append(numPosition % 2 == 0
            ? pageLabel.trailingAnchor.constraint(
                lessThanOrEqualTo: contentView.trailingAnchor, constant: -8)
            : pageLabel.leadingAnchor.constraint(
                greaterThanOrEqualTo: contentView.leadingAnchor, constant: 8))
        let sameBand = !stacked && (numPosition < 2) == (barPosition < 2)
        if sameBand && settings.showPageBar {
            constraints.append(numPosition % 2 == 0
                ? resampleSpinnerBox.leadingAnchor.constraint(
                    greaterThanOrEqualTo: pageLabel.trailingAnchor, constant: 8)
                : pageLabel.leadingAnchor.constraint(
                    greaterThanOrEqualTo: resampleSpinnerBox.trailingAnchor,
                    constant: 8))
        }
        if numPosition < 2 {
            constraints.append(pageLabel.topAnchor.constraint(
                equalTo: contentView.topAnchor, constant: 6))
        } else if stacked {
            constraints.append(pageLabel.bottomAnchor.constraint(
                equalTo: pageBar.topAnchor, constant: -4))
        } else {
            constraints.append(pageLabel.bottomAnchor.constraint(
                equalTo: contentView.bottomAnchor, constant: -6))
        }
        if barPosition >= 2 {
            constraints.append(pageBar.bottomAnchor.constraint(
                equalTo: contentView.bottomAnchor, constant: -6))
        } else if stacked {
            constraints.append(pageBar.topAnchor.constraint(
                equalTo: pageLabel.bottomAnchor, constant: 4))
        } else {
            constraints.append(pageBar.topAnchor.constraint(
                equalTo: contentView.topAnchor, constant: 6))
        }
        NSLayoutConstraint.activate(constraints)
        indicatorConstraints = constraints
    }

    /// ShowNumber/ShowPageBar と自動隠し状態から表示可否を決める
    /// (ページのない本では常に隠す。EPUB モードからも呼ぶため internal)。
    /// EPUB モードのページ番号ラベルは census の全体 N/M(章題)を画像本と同じ
    /// 位置設定で出す(下記 epubHasNumber)。各ページ下部中央の素のノンブルは
    /// Washi が担うが、下配置(2/3)では帯が重なるため currentEPUBReaderSettings が
    /// ノンブル側を抑止する(epubShowsFolio。設計書 §2.4)
    func updateIndicatorVisibility() {
        updateIndicatorVisibility(.init(settings))
    }

    private func updateIndicatorVisibility(_ settings: ReaderSettingsSnapshot.IndicatorVisibility) {
        let hasPages = (book?.pageCount ?? 0) > 0
        // EPUB は census(全文ページ数の実測)完了後に N/M を表示できる
        let epubHasNumber = isEPUBMode && epubSession?.pageLabelText != nil
        pageLabel.isHidden = !(hasPages || epubHasNumber) || !settings.showNumber
            || (settings.pageNumAutoHide && !indicatorsTemporarilyVisible)
        pageBar.isHidden = !(hasPages || isEPUBMode) || !settings.showPageBar
            || (settings.pageBarAutoHide && !indicatorsTemporarilyVisible)
    }

    /// EPUB モードのページバー更新(+EPUB.swift から。進捗は本全体の進行率)
    func updateEPUBPageBar(progress: Double, readsFromLeft: Bool) {
        pageBar.progress = min(max(progress, 0), 1)
        pageBar.readsFromLeft = readsFromLeft
        updateIndicatorVisibility()
    }

    /// 検証用: ページバーのホバーバブルを指定位置で表示する
    /// (--then-show-bubble。マウスホバーは CLI から再現できないため)
    func debugShowPageBarBubble(fraction: Double) {
        pageBar.onHover?((x: pageBar.bounds.width * CGFloat(fraction),
                          fraction: fraction))
    }

    /// 検証用: 表示中のページインジケータの画像と位置(EPUB スナップショット
    /// への合成用。WKWebView 合成には contentView のオーバーレイが写らないため)
    func debugIndicatorOverlays() -> [(image: NSImage, frame: NSRect)] {
        [pageBar, pageLabel, pageBarBubble].compactMap { view in
            guard !view.isHidden, view.bounds.width > 0,
                  let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds)
            else { return nil }
            view.cacheDisplay(in: view.bounds, to: rep)
            let image = NSImage(size: view.bounds.size)
            image.addRepresentation(rep)
            return (image, view.frame)
        }
    }

    /// 画像の読み込み〜補間(ML 高画質化含む)完成までの控えめな進行表示
    /// (表示中スプレッドの処理)。ReaderView の通知が実状態を反映する
    func setResampleIndicator(_ active: Bool) {
        displayResampleActive = active
        updateResampleIndicator()
    }

    /// 先読みの処理開始・終了(薄い表示の駆動源。先読みタスクから呼ぶ)
    func setPrefetchIndicator(_ active: Bool) {
        prefetchResampleCount = max(0, prefetchResampleCount + (active ? 1 : -1))
        // 先読みが終わったら残数表示もクリアする(次の先読みで再設定)
        if prefetchResampleCount == 0 {
            prefetchPlannedPages = 0
            prefetchDonePages = 0
        }
        updateResampleIndicator()
    }

    /// 先読みループから計画枚数・処理済みを更新する(残数表示用)
    func notePrefetchPlan(planned: Int) { prefetchPlannedPages = planned }
    func notePrefetchProgress(done: Int) { prefetchDonePages = done }

    /// 進行表示の実体: 表示中ページの処理が濃い(0.85)、先読みのみは
    /// 薄い(0.4)。キャッシュ命中等で瞬時に終わるケースでチラつかないよう
    /// 表示は 250ms 遅らせ、完了時は即座に消す
    private func updateResampleIndicator() {
        let visible = displayResampleActive || prefetchResampleCount > 0
        if visible {
            let alpha: CGFloat = displayResampleActive ? 0.85 : 0.4
            if !resampleSpinnerBox.isHidden {
                resampleSpinnerBox.alphaValue = alpha  // 濃さだけ即時更新
                return
            }
            // 表示予約中なら維持(二重通知で遅延タイマーを巻き戻さない。
            // 濃さは表示時点の状態から改めて決まる)
            guard resampleSpinnerShowTask == nil else { return }
            resampleSpinnerShowTask = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(250))
                guard let self, !Task.isCancelled else { return }
                self.resampleSpinnerShowTask = nil
                guard self.displayResampleActive || self.prefetchResampleCount > 0
                else { return }
                self.resampleSpinnerBox.alphaValue =
                    self.displayResampleActive ? 0.85 : 0.4
                self.resampleSpinnerBox.isHidden = false
                self.resampleSpinner.startAnimation(nil)
            }
        } else {
            resampleSpinnerShowTask?.cancel()
            resampleSpinnerShowTask = nil
            resampleSpinner.stopAnimation(nil)
            resampleSpinnerBox.isHidden = true
        }
    }

    /// 自動隠し: マウス移動で表示を復活させ、2 秒後に隠す(仕様書 §3.4)
    func noteMouseMovedForIndicators() {
        guard settings.pageNumAutoHide || settings.pageBarAutoHide else { return }
        if !indicatorsTemporarilyVisible {
            indicatorsTemporarilyVisible = true
            updateIndicatorVisibility()
        }
        indicatorHideTimer.restart()
    }

    /// 実効メディアプロファイル: 自動調整の判定結果に、高度設定の明示値
    /// (スプール方針の三択)を上書きしたもの。整合規則は「明示は自動に勝つ」。
    /// 自動調整 OFF でも明示のスプール方針は効く
    func effectiveMediaProfile(for url: URL) async -> MediaProfile {
        await mediaResolution(for: url, allowBenchmark: true).profile
    }

    private func mediaResolution(for url: URL, allowBenchmark: Bool) async -> MediaSpeedProbe.Resolution {
        // 方針は判定を待った後の値を使うので、前後で別々に読む
        var resolution = ReaderSettingsSnapshot.Spool(settings).adaptiveMediaTuning
            ? await mediaProbe(url, allowBenchmark) : MediaSpeedProbe.Resolution(profile: .unknown)
        resolution.profile.spoolOverride = ReaderSettingsSnapshot.Spool(settings).spoolOverride
        return resolution
    }

    /// 設定「高度」の値を本へ反映する(キャッシュ上限は開き直しで反映)。
    /// 高度設定 OFF のときの先読み深さは、まず置き場所の速度プロファイルの
    /// 既定値(遅い媒体ほど深く)を初期値にし、ページ実サイズが判明した
    /// refreshDisplay で updatePrefetchDepth がメモリ予算連動へ引き上げる。
    /// ON なら明示値を尊重する
    private func applyAdvancedSettings(to book: Book) {
        applyAdvancedSettings(.init(settings), to: book)
    }

    private func applyAdvancedSettings(_ settings: ReaderSettingsSnapshot.Display, to book: Book) {
        if !settings.advancedSettingsEnabled, book === self.book, !readerView.images.isEmpty {
            // 表示中の本では、updatePrefetchDepth が引き上げた先読み深さを媒体別下限へ
            // 戻さないよう、現在表示中の画像から実効値を組み直す(次の表示更新まで浅いままにしない)
            updatePrefetchDepth(settings, book: book, images: readerView.images)
        } else {
            let depth = book.mediaProfile.prefetchDepth(
                explicitAhead: settings.advancedSettingsEnabled ? settings.prefetchAheadCount : nil,
                explicitBehind: settings.advancedSettingsEnabled ? settings.prefetchBehindCount : nil)
            book.prefetchAhead = depth.ahead
            book.prefetchBehind = depth.behind
        }
        // 準備中の本へ設定を反映しても、現在表示中の別の本は再描画しない。
        // 採用後の refreshDisplay が新しい本のキャップを評価する。
        if book === self.book { refreshDisplayIfCapRaised() }
    }

    /// デコード先読みの深さをメモリ条件に合わせて更新する(設計書 §5)。
    /// 実測のデコード済みページサイズと表示リサンプルの実効ページ数から、
    /// 事前リサンプルが常にデコード済みへ命中する深さを確保する
    /// (固定 12-20 ページのままでは大容量機でリサンプル先読みに追い越され、
    /// I/O と ML 計算が直列化していた)。高度設定 ON は明示値を尊重
    private func updatePrefetchDepth(book: Book, images: [CGImage]) {
        updatePrefetchDepth(.init(settings), book: book, images: images)
    }

    private func updatePrefetchDepth(_ settings: ReaderSettingsSnapshot.Display, book: Book, images: [CGImage]) {
        if settings.advancedSettingsEnabled {
            book.prefetchAhead = settings.prefetchAheadCount
            book.prefetchBehind = settings.prefetchBehindCount
            return
        }
        guard let first = images.first else { return }
        let usesDisplayedSources = images.count == readerView.images.count
            && zip(images, readerView.images).allSatisfy { $0 === $1 }
        let decodedBytes = usesDisplayedSources
            ? readerView.decodedPageCosts.first ?? first.bytesPerRow * first.height
            : first.bytesPerRow * first.height
        // 表示リサンプルの実効ページ数(補間なし/低では事前リサンプル自体が
        // 無いので 0 = 媒体別下限と PageCache 予算だけで決まる)
        var resamplePages = 0
        let conserveEnergy = book.mediaProfile.shouldConserveEnergy
        if let targets = readerView.predictedResampleSizes(
            for: usesDisplayedSources ? readerView.sourceImageSizes
                : images.map { CGSize(width: $0.width, height: $0.height) }),
           let firstTarget = targets.first {
            // ML 品質ではリサンプル先読みが浅いので、デコード先読みも同じ枚数から導く
            resamplePages = PreresamplePolicy.pageBudget(
                bytesPerPage: Int(firstTarget.width) * Int(firstTarget.height) * 4,
                physicalMemory: ProcessInfo.processInfo.physicalMemory,
                usesML: settings.noiseReductionLevel.usesMachineLearning,
                conserveEnergy: conserveEnergy,
                memoryPressure: MemoryPressureMonitor.shared.memoryPressureLevel)
        }
        var normalProfile = book.mediaProfile
        normalProfile.conserveEnergy = false
        // 予算は本のキャッシュの実効上限(設定値に圧迫段階を適用済み。設計書 §5)
        // 網点処理の要求があるときは予算の項を使わず、ジャンプ後に処理するページ数を抑える(設計書 §5)
        // 進行方向は SSD だけ予算の項を外し、逆方向は 2.0b57 の値を保つ(cooViewer-dku0、設計書 §5)
        let depth = PreresamplePolicy.decodeDepth(
            resamplePages: resamplePages,
            decodedPageBytes: decodedBytes,
            pageCacheByteLimit: book.pageCacheStats().limit,
            mediaFloor: normalProfile.defaultPrefetchAhead,
            conserveEnergy: conserveEnergy,
            printAppearance: book.printAppearanceLevel != nil,
            mediaClass: book.mediaProfile.mediaClass)
        book.prefetchAhead = depth.ahead
        book.prefetchBehind = depth.behind
    }

    /// いまのウインドウ実寸・原寸表示設定から適切なデコード上限を求める
    private func currentDisplayPixelCap() -> Int {
        let settings = ReaderSettingsSnapshot.Display(self.settings)
        let scale = window?.backingScaleFactor ?? 2
        let size = window?.contentView?.bounds.size ?? .zero
        // 連続ズーム確定時は拡大ぶんだけ長辺を段階的(1x/2x/4x)に引き上げて
        // くっきり再描画する(毎フレームは isLiveZooming ガードで抑止済み)
        let bucket = ZoomMath.capBucket(zoom: readerView.zoomScale)
        let edge = Int((max(size.width, size.height) * scale * bucket).rounded(.up))
        // ウインドウに収まらない描画をするモードは従来のユーザー上限のまま。
        // ズーム中(bucket>1)も収まらないので同様にユーザー上限でクランプする
        let modeUsesUserCap = switch readerView.fitMode {
        case .noScale, .fitWidth, .fitWidthDivide: true
        default: false
        }
        let usesUserCap = bucket > 1 || modeUsesUserCap
        return DisplayCapPolicy.cap(
            windowLongEdgePixels: edge,
            userCap: settings.displayPixelCap,
            usesUserCap: usesUserCap)
    }

    func setUpContentViews(in window: NSWindow) {
        guard let contentView = window.contentView else { return }
        readerView.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(readerView)

        // ページバー/ページ番号の位置・寸法は layoutPageIndicators が設定から組む
        pageLabel.translatesAutoresizingMaskIntoConstraints = false
        pageLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        pageLabel.textColor = .white
        pageLabel.backgroundColor = .black.withAlphaComponent(0.8)
        pageLabel.drawsBackground = true
        pageLabel.wantsLayer = true
        pageLabel.layer?.cornerRadius = 4
        pageLabel.layer?.masksToBounds = true
        // 長いファイル名はラベル側を尾部省略で切り詰める(番号が先頭の書式
        // 「N/M (名前)」なので N/M は必ず残る)。layoutPageIndicators の
        // 必須の間隔制約に負けて省略が起きるよう圧縮耐性を下げる
        pageLabel.lineBreakMode = .byTruncatingTail
        pageLabel.setContentCompressionResistancePriority(.defaultLow,
                                                          for: .horizontal)
        pageLabel.isHidden = true
        contentView.addSubview(pageLabel)

        pageBar.translatesAutoresizingMaskIntoConstraints = false
        pageBar.isHidden = true
        contentView.addSubview(pageBar)

        // リサンプル(ML 高画質化含む)進行中の控えめなスピナー。
        // ページバーの横に同じ高さで置く(layoutPageIndicators が制約を組む)。
        // 白いページ上でも見えるよう半透過の角丸黒背景に載せ、濃さは
        // 表示中ページ処理=濃い/先読みのみ=薄い の 2 段階
        resampleSpinnerBox.wantsLayer = true
        resampleSpinnerBox.layer?.backgroundColor =
            CGColor(gray: 0, alpha: 0.35)
        resampleSpinnerBox.layer?.cornerRadius = 4
        // 黒背景の上ではスピナーを明色で描かせる
        resampleSpinnerBox.appearance = NSAppearance(named: .darkAqua)
        resampleSpinnerBox.translatesAutoresizingMaskIntoConstraints = false
        resampleSpinnerBox.isHidden = true
        contentView.addSubview(resampleSpinnerBox)
        resampleSpinner.style = .spinning
        resampleSpinner.isIndeterminate = true
        resampleSpinner.isDisplayedWhenStopped = false
        resampleSpinner.translatesAutoresizingMaskIntoConstraints = false
        resampleSpinnerBox.addSubview(resampleSpinner)
        NSLayoutConstraint.activate([
            resampleSpinner.centerXAnchor.constraint(
                equalTo: resampleSpinnerBox.centerXAnchor),
            resampleSpinner.centerYAnchor.constraint(
                equalTo: resampleSpinnerBox.centerYAnchor),
            resampleSpinner.widthAnchor.constraint(
                equalTo: resampleSpinnerBox.widthAnchor, constant: -4),
            resampleSpinner.heightAnchor.constraint(
                equalTo: resampleSpinnerBox.heightAnchor, constant: -4),
        ])

        statusLabel.translatesAutoresizingMaskIntoConstraints = false
        statusLabel.alignment = .center
        statusLabel.font = .systemFont(ofSize: 14)
        statusLabel.textColor = .white
        statusLabel.isHidden = true
        contentView.addSubview(statusLabel)

        // 次段階の除外ボタンも同じ行へ追加でき、Return のページ操作を奪わない(設計書 §7.4)。
        failureButtons.orientation = .horizontal
        failureButtons.spacing = 12
        failureButtons.translatesAutoresizingMaskIntoConstraints = false
        failureButtons.isHidden = true
        reloadButton.target = self
        reloadButton.action = #selector(reloadBook(_:))
        reloadButton.bezelStyle = .rounded
        reloadButton.keyEquivalent = ""
        reloadButton.refusesFirstResponder = true
        failureButtons.addArrangedSubview(reloadButton)
        partialOpenButton.target = self
        partialOpenButton.action = #selector(openWithoutUnreadableVolumes(_:))
        partialOpenButton.bezelStyle = .rounded
        partialOpenButton.keyEquivalent = ""
        partialOpenButton.refusesFirstResponder = true
        partialOpenButton.isHidden = true
        failureButtons.addArrangedSubview(partialOpenButton)
        contentView.addSubview(failureButtons)
        readerNotice.translatesAutoresizingMaskIntoConstraints = false
        readerNotice.textColor = .white
        readerNotice.backgroundColor = .black.withAlphaComponent(0.85)
        readerNotice.drawsBackground = true
        readerNotice.alignment = .center
        readerNotice.isHidden = true
        contentView.addSubview(readerNotice)
        NSLayoutConstraint.activate([
            readerNotice.centerXAnchor.constraint(equalTo: contentView.centerXAnchor),
            readerNotice.centerYAnchor.constraint(equalTo: contentView.centerYAnchor),
            readerNotice.widthAnchor.constraint(lessThanOrEqualTo: contentView.widthAnchor, multiplier: 0.8),
        ])
        failureButtonsLeadingConstraint = failureButtons.leadingAnchor.constraint(equalTo: statusLabel.leadingAnchor)
        let centeredButtons = failureButtons.centerXAnchor.constraint(equalTo: statusLabel.centerXAnchor)
        failureButtonsCenterConstraint = centeredButtons

        openingProgressBox.translatesAutoresizingMaskIntoConstraints = false
        openingProgressBox.wantsLayer = true
        openingProgressBox.layer?.backgroundColor =
            NSColor.black.withAlphaComponent(0.78).cgColor
        openingProgressBox.layer?.cornerRadius = 10
        openingProgressBox.isHidden = true
        openingProgressSpinner.translatesAutoresizingMaskIntoConstraints = false
        openingProgressSpinner.style = .spinning
        openingProgressSpinner.controlSize = .small
        openingProgressSpinner.isIndeterminate = true
        openingProgressSpinner.appearance = NSAppearance(named: .darkAqua)
        openingProgressLabel.translatesAutoresizingMaskIntoConstraints = false
        openingProgressLabel.font = .monospacedDigitSystemFont(ofSize: 13,
                                                               weight: .regular)
        openingProgressLabel.textColor = .white
        openingProgressLabel.maximumNumberOfLines = 2
        openingProgressLabel.usesSingleLineMode = false
        openingProgressLabel.lineBreakMode = .byTruncatingMiddle
        openingProgressBox.addSubview(openingProgressSpinner)
        openingProgressBox.addSubview(openingProgressLabel)
        contentView.addSubview(openingProgressBox)
        contentView.addSubview(gestureHUD)

        NSLayoutConstraint.activate([
            readerView.topAnchor.constraint(equalTo: contentView.topAnchor),
            readerView.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),
            readerView.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            readerView.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),

            statusLabel.centerXAnchor.constraint(equalTo: contentView.centerXAnchor),
            statusLabel.centerYAnchor.constraint(equalTo: contentView.centerYAnchor),
            statusLabel.widthAnchor.constraint(lessThanOrEqualToConstant: 640),
            statusLabel.widthAnchor.constraint(lessThanOrEqualTo: contentView.widthAnchor, constant: -80),
            centeredButtons,
            failureButtons.topAnchor.constraint(equalTo: statusLabel.bottomAnchor, constant: 16),

            openingProgressBox.centerXAnchor.constraint(
                equalTo: contentView.centerXAnchor),
            openingProgressBox.centerYAnchor.constraint(
                equalTo: contentView.centerYAnchor),
            openingProgressBox.widthAnchor.constraint(lessThanOrEqualToConstant: 480),
            openingProgressSpinner.leadingAnchor.constraint(
                equalTo: openingProgressBox.leadingAnchor, constant: 14),
            openingProgressSpinner.centerYAnchor.constraint(
                equalTo: openingProgressBox.centerYAnchor),
            openingProgressLabel.leadingAnchor.constraint(
                equalTo: openingProgressSpinner.trailingAnchor, constant: 8),
            openingProgressLabel.trailingAnchor.constraint(
                equalTo: openingProgressBox.trailingAnchor, constant: -16),
            openingProgressLabel.topAnchor.constraint(
                equalTo: openingProgressBox.topAnchor, constant: 12),
            openingProgressLabel.bottomAnchor.constraint(
                equalTo: openingProgressBox.bottomAnchor, constant: -12),

            gestureHUD.centerXAnchor.constraint(equalTo: contentView.centerXAnchor),
            gestureHUD.centerYAnchor.constraint(equalTo: contentView.centerYAnchor),
        ])

        // ホバーバブル(フレームベース配置。ホバー中のみ表示)
        pageBarBubble.wantsLayer = true
        pageBarBubble.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.85).cgColor
        pageBarBubble.layer?.cornerRadius = 8
        pageBarBubble.frame = NSRect(x: 0, y: 0, width: 148, height: 190)
        pageBarBubble.isHidden = true
        bubbleImageView.imageScaling = .scaleProportionallyUpOrDown
        bubbleImageView.frame = NSRect(x: 8, y: 28, width: 132, height: 154)
        pageBarBubble.addSubview(bubbleImageView)
        bubbleLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        bubbleLabel.textColor = .white
        bubbleLabel.alignment = .center
        bubbleLabel.frame = NSRect(x: 0, y: 6, width: 148, height: 18)
        pageBarBubble.addSubview(bubbleLabel)
        contentView.addSubview(pageBarBubble)

        pageBar.onHover = { [weak self] info in
            self?.handlePageBarHover(info)
        }
        readerView.onResampleActivityChanged = { [weak self] active in
            self?.setResampleIndicator(active)
        }
        readerView.onResampledDisplayContextChanged = { [weak self] in
            guard let self, let book = self.book else { return }
            self.updateResampledDisplayContext(book: book)
        }
        pageBar.onJump = { [weak self] fraction in
            guard let self else { return }
            if self.isEPUBMode {
                self.epubJump(toBookFraction: fraction)  // 合本文脈は全体基準
                return
            }
            // 合本にマップがあれば全体基準(EPUB の途中への直接ジャンプ込み)
            if let map = self.activeCollectionPageMap() {
                self.jumpToCollectionFraction(fraction, map: map)
                return
            }
            guard let book = self.book else { return }
            if book.goToPercent(fraction) == .moved {
                Task { await self.refreshDisplay() }
            }
        }
    }

    static func nestedPasswordMessage(name: String) -> String {
        let name = EntryNameFormatter.forDisplay(name, limit: 80)
        return String(localized: "“\(name)” in this book is password-protected.")
    }

    // MARK: - 本を開く

    /// 登録した枠の寸法を、現在の画面の利用可能領域内で左上を基準に適用する。
    func applyBookWindowSize() {
        guard let size = settings.bookWindowSize, let window,
              !window.styleMask.contains(.fullScreen),
              let visible = (window.screen ?? NSScreen.main)?.visibleFrame else { return }
        let current = window.frame
        let width = min(max(size.width, window.minSize.width), visible.width)
        let height = min(max(size.height, window.minSize.height), visible.height)
        guard current.size != NSSize(width: width, height: height) else { return }
        let frame = NSRect(x: min(max(current.minX, visible.minX), visible.maxX - width),
                           y: min(max(current.maxY - height, visible.minY), visible.maxY - height),
                           width: width, height: height)
        window.setFrame(frame, display: true)
    }

    /// URL から本を開く。単一画像は親フォルダに読み替える(仕様書 §4.1.2 手順 2)。
    /// allowCollectionDrill: 画像ゼロのコレクションフォルダで中の本へ自動で
    /// 潜るか(設計書 §2.4)。Finder/ダイアログ等の明示オープンのみ true。
    /// 次/前の本ナビゲーションは false — フォルダ自身に着地して階層を保つ
    /// (潜ると以後の兄弟走査が別の深さで行われ、元の階層に戻れなくなる)
    /// fromSlideshow は巻末継続時だけ true とし、旧タイマーを本切替後も維持する
    @discardableResult
    func openBook(at url: URL, atPage page: Int? = nil, atLastPage: Bool = false,
                  allowCollectionDrill: Bool = true, fromSlideshow: Bool = false)
        -> Task<Void, Never> {
        // Task の実行前に閉窓/次の要求が来ても、古い要求を開始しない。
        openGeneration &+= 1
        let generation = openGeneration
        discardOpeningVolume()
        beginOpeningFromFailure(generation: generation, name: url.lastPathComponent)
        openBookTask?.cancel()
        let task = Task {
            await openBookFlow(url: url, atPage: page, atLastPage: atLastPage,
                               generation: generation,
                               allowCollectionDrill: allowCollectionDrill,
                               fromSlideshow: fromSlideshow)
        }
        openBookTask = task
        return task
    }

    private func openBookFlow(url: URL, atPage: Int?, atLastPage: Bool,
                              generation: Int,
                              allowCollectionDrill: Bool = true,
                              autoOpenDepth: Int = 0,
                              fromSlideshow: Bool = false,
                              initialPageURL requestedInitialPageURL: URL? = nil,
                              retrying: FailedOpen? = nil) async {
        await performOpenBookFlow(url: url, atPage: atPage, atLastPage: atLastPage,
            generation: generation, allowCollectionDrill: allowCollectionDrill, autoOpenDepth: autoOpenDepth,
            fromSlideshow: fromSlideshow, initialPageURL: requestedInitialPageURL, retrying: retrying)
        _ = await waitForRetryFeedback(generation: generation)
        finishOpeningFromFailure(generation: generation)
    }

    private func performOpenBookFlow(url: URL, atPage: Int?, atLastPage: Bool, generation: Int,
                                    allowCollectionDrill: Bool, autoOpenDepth: Int, fromSlideshow: Bool,
                                    initialPageURL requestedInitialPageURL: URL?, retrying: FailedOpen?) async {
        guard generation == openGeneration, !Task.isCancelled else { return }
        // ウインドウが閉じられた後の「最近使った本」「関連付けから開く」でも
        // 必ず再表示する(仕様書 §4.1.2 手順 1: window 前面化)
        showWindow(nil)
        resetInteractiveCurl()
        isOpeningBook = true
        // 合本復帰フラグの不変条件=「復帰オープンが in-flight の間だけ true」。
        // このオープン試行が(成功・失敗・早期 return いずれでも)終わったら必ず
        // 消す唯一の合流点。DRM/壊れ EPUB の routeEPUBIfNeeded 早期 return や
        // 世代失効 return も含めて残さない。世代ガードは、この古いフローの defer が
        // より新しいオープンの立てたフラグを潰さないため(cooViewer-s7j/ari)
        defer { endOpenAttempt(generation: generation) }
        // EPUB 提示専用のエポックも進める。画像本オープンでも採番するのは、
        // dismissEPUBMode より前に in-flight の openCollectionEPUB のパースが
        // 完走して古い EPUB が画像本 commit の前に提示されるのを防ぐため
        epubPresentEpoch += 1
        let presentEpoch = epubPresentEpoch

        var bookURL = url
        var initialPageURL = requestedInitialPageURL
        let isSynthetic = retrying?.isSynthetic == true

        // 開く対象の stat もメインアクター外で、他の照会と同じ probe(既定実装は専用
        // キュー)を通す: NAS では数 ms、死んだマウントでは SMB タイムアウトまで止まり、
        // 協調スレッドを塞がせない(設計書 §7.3)。待つ間に後発のオープンが来たら降りる
        let probe = fileSystemProbe
        let (exists, isDirectory) = await Task.detached(priority: .userInitiated) {
            await probe.itemKind(at: url)
        }.value
        guard generation == openGeneration else { return }
        guard exists else {
            // 保存先の切断を削除と誤認して最近の本から隠さない(設計書 §7.4、§2.3)。
            let storage = try? await probeStorage(at: url)
            let reachable = storage?.isReachable ?? false
            guard await waitForRetryFeedback(generation: generation) else { return }
            endAnyOpeningProgress()
            if reachable, !isSynthetic {
                history.noteMissing(normalizedPath: url.path)
                if let canonical = storage?.canonicalPath, canonical != url.path {
                    history.noteMissing(normalizedPath: canonical)
                }
            }
            // 連続再生では消えた隣巻を飛ばし、現在の表示とタイマーを保つ(仕様書 §4.17、設計書 §7.4)。
            guard !fromSlideshow else { return }
            let canonical = storage?.canonicalPath ?? url.standardizedFileURL.path
            guard generation == openGeneration, !Task.isCancelled else { return }
            if let retrying, book !== retrying.placeholder { return }
            let matchingRetry = retrying.flatMap { $0.matches(requestURL: url, canonicalPath: canonical) ? $0 : nil }
            let canonicalURL = URL(fileURLWithPath: canonical, isDirectory: false)
            let failure = AssemblyFailure(failures: [], total: 0,
                volumeUnavailable: !reachable, sourceURL: canonicalURL)
            let request = OpenRequest(url: url, atPage: atPage, atLastPage: atLastPage,
                allowCollectionDrill: allowCollectionDrill, autoOpenDepth: autoOpenDepth,
                fromSlideshow: false, initialPageURL: initialPageURL)
            presentOpenFailure(source: matchingRetry?.source ?? EPUBParseFailureSource(url: url),
                failure: failure, canonicalPath: canonical, request: request, bookWasMissing: true,
                sourceReusable: matchingRetry?.sourceReusable ?? false,
                automaticRetryAllowed: storage?.timedOut == false,
                autoRetryUsed: matchingRetry?.autoRetryUsed ?? false, isSynthetic: isSynthetic)
            return
        }
        if !isDirectory, !SupportedTypes.isBookFile(url),
           SupportedTypes.isImageFile(url.lastPathComponent) {
            bookURL = url.deletingLastPathComponent()
            initialPageURL = url
        }

        let isEPUBFile = !isDirectory && SupportedTypes.isEPUB(bookURL)
        if let prepared = preparedNextEPUB,
           CanonicalPath.normalize(prepared.path)
            != CanonicalPath.normalize(bookURL.path) {
            // cooViewer-oxr.45: 現在の本が変わる要求では、旧本から先読みした
            // publication を残さない。
            preparedNextEPUB = nil
        }
        var preparsedEPUB: EPUBPublication?
        // cooViewer-oxr.45: NAS 上の EPUB 解析より前に HUD を武装する。
        if isEPUBFile {
            beginOpeningProgress(generation: generation,
                                 name: bookURL.lastPathComponent)
        }

        // EPUB の形式振り分け(設計書 追補: Washi 統合)。全オープン入口が
        // openBook(at:) に合流するため、分岐はこの 1 点に集約する:
        // リフロー → 同ウインドウの EPUB 表示モード(+EPUB.swift)へ、
        // 固定レイアウト → EPUBSource で通常の画像パイプラインへ
        if isEPUBFile {
            switch await routeEPUBIfNeeded(
                bookURL, generation: generation,
                atPage: atPage, atLastPage: atLastPage,
                epoch: presentEpoch, fromSlideshow: fromSlideshow
            ) {
            case .handled:
                return
            case .notHandled(let publication):
                preparsedEPUB = publication
            }
        }

        // ドロップ/関連付けで開いた画像が**現在の本のページ**なら、本を
        // 開き直さずそのページへジャンプする(大量の書庫を含むフォルダの
        // 統合を再構築しない)。サブフォルダ読み込みの下層画像も実ファイル
        // URL の照合で拾う。一覧に無い(=開いた後に追加された)場合は
        // 従来どおり開き直され、結果として一覧も更新される
        if let initialPageURL, let book {
            let targetPath = initialPageURL.standardizedFileURL.path
            if let index = book.entries.firstIndex(where: {
                $0.fileURL?.standardizedFileURL.path == targetPath
            }) {
                book.goTo(index: index)
                await refreshDisplay()
                return
            }
        }

        // 時間のかかるオープン(大書庫入りフォルダの統合等)の進捗表示を武装
        if !isEPUBFile {
            beginOpeningProgress(generation: generation,
                                 name: bookURL.lastPathComponent)
        }

        let canonical = await canonicalBookPath(bookURL)
        guard generation == openGeneration, !Task.isCancelled else { return }
        if let retrying, book !== retrying.placeholder { return }
        let matchingRetry = retrying.flatMap { $0.matches(requestURL: url, canonicalPath: canonical) ? $0 : nil }
        let request = OpenRequest(url: url, atPage: atPage, atLastPage: atLastPage,
            allowCollectionDrill: allowCollectionDrill, autoOpenDepth: autoOpenDepth,
            fromSlideshow: false, initialPageURL: initialPageURL)
        var attemptedSource: (any BookSource)?
        func makeSource(unlocker: NestedUnlocker? = nil) async throws -> any BookSource {
            try await openSourceFactory(SourceRequest(url: bookURL, readSubFolders: settings.readSubFolder,
                passwordProvider: nestedPasswordProvider(), publication: preparsedEPUB,
                unlocker: unlocker))
        }
        do {
            let source: any BookSource
            var reusingUnlockedSource = false
            var returningToCollection = false
            if let retrying = matchingRetry, retrying.sourceReusable {
                let allMissing = !retrying.failure.failures.isEmpty
                    && retrying.failure.failures.allSatisfy { $0.cause == .notFound }
                var reachable = false
                if allMissing, retrying.source is NestedFolderSource {
                    reachable = (try? await AssemblyRetry.sourceIsReachable(
                        bookURL, policy: openReachabilityPolicy)) ?? false
                }
                guard generation == openGeneration, !Task.isCancelled else { return }
                guard book === retrying.placeholder else { return }
                if reachable {
                    // フォルダ候補はスナップショットなので、消えた巻だけなら一覧を取り直す(設計書 §2.4、§7.4)。
                    source = try await makeSource(unlocker: (retrying.source as? NestedFolderSource)?.unlocker)
                } else {
                    source = retrying.source
                    reusingUnlockedSource = true
                    await source.attachNestedPasswordProvider(nestedPasswordProvider())
                }
            } else if collectionNavigation.returnPending, let context = epubCollectionContext,
               CanonicalPath.normalize(context.folderURL.path)
                   == CanonicalPath.normalize(bookURL.path) {
                // EPUB(合本内の巻)から同じ合本へ戻る復帰は、入場時に文脈へ
                // 保持した合本ソースをそのまま使い回す。作り直すと NestedUnlocker
                // の状態(解錠済みの子・パスワード入力のキャンセル記憶)が失われ、
                // 「キャンセル後は同じ本で再度尋ねない」(設計書 §2.4)に反して
                // 復帰のたびにダイアログが出てしまう。巨大フォルダの統合再構築の
                // 待ちも避けられる。provider は最新のものへ付け替える
                // (setProvider はキャンセル状態を変えない)。スプールの再開始は
                // beginSpooling の spoolTask ガードが冪等に吸収する。
                // returnPending はこの試行の defer(:openBookFlow 冒頭)で必ず消える
                // ため、断念しても残らない(旧コメントは「残ってよい」と誤記していた。
                // 残ると didReachBookEdge のガードを塞ぐ。cooViewer-s7j/ari)
                await context.source.attachNestedPasswordProvider(
                    nestedPasswordProvider())
                source = context.source
                returningToCollection = true
            } else if let prepared = preparedNextBook,
                      prepared.path == bookURL.path {
                preparedNextBook = nil
                if await prepared.source.hasSkippedLockedContent() {
                    // バックグラウンド準備(パスワード UI なし)がロック済みの
                    // ネスト書庫を外して組んでいた場合は使い回さず、通常経路で
                    // 開き直してダイアログを出す(ページの黙落ち防止)
                    source = try await makeSource()
                } else {
                    // 事前スプール済みの本を再利用(切替を待ちなしに。設計書 §5)。
                    // まだ組んでいない場合に備えてパスワード UI を後付けする
                    await prepared.source.attachNestedPasswordProvider(
                        nestedPasswordProvider())
                    source = prepared.source
                }
            } else {
                // prepared が今回開く本と一致せず、しかも別フォルダの本を開いた
                // ときは、旧フォルダの隣接書庫を握り続けない(スプール済み一時
                // データを抱えたまま居座るリーク。監査 #11)。同フォルダ内なら
                // 巻末で maybePrepareNextBook が置換するので保持のままでよい
                if let prepared = preparedNextBook,
                   URL(fileURLWithPath: prepared.path).deletingLastPathComponent().path
                    != bookURL.deletingLastPathComponent().path {
                    preparedNextBook = nil
                }
                source = try await makeSource(unlocker: (matchingRetry?.source as? NestedFolderSource)?.unlocker)
            }
            attemptedSource = source
            guard generation == openGeneration, !Task.isCancelled else { return }
            // 復号済みページの暗号化ディスクキャッシュ判定に使うため、ロック解除前に
            // 暗号化状態を控える(PDFSource は解除後 isEncrypted が false を返すため)
            let bookIsEncrypted = await source.isEncrypted()
            guard generation == openGeneration else { return }
            // 合本の失敗は解錠後にしか保存しない。暗号化フラグが残る書庫も再質問しない(設計書 §2.4、§7.4)。
            let unlockResult: UnlockResult
            if reusingUnlockedSource { unlockResult = .unlocked }
            else { unlockResult = await unlock(source, generation: generation) }
            // 取消/試行超過も表示を変更するため、成功と同じ所有権で守る。
            guard generation == openGeneration else { return }
            if let reason = unlockResult.failureReason {
                guard await waitForRetryFeedback(generation: generation) else { return }
                // 読めない本も開けなかった本と同じ空の状態で見せ、次の本へ進める
                // (§4.17 の無音 beep では保存パスワードが「失敗」したように見える)
                endOpeningProgress(generation: generation)
                presentLockedPlaceholder(source: source, reason: reason)
                return
            }

            guard generation == openGeneration else { return }

            // 統合ソースの組み立て(全書庫の一覧取得)の進捗を HUD へ流す
            await bindAssemblyHandlers(source: source, generation: generation)
            guard generation == openGeneration else { return }

            let returningPartial = collectionNavigation.returnPending
                ? epubCollectionContext?.partialRecovery : nil
            // 旧本の後始末(仕様書 §4.1.2 手順 4)
            if !fromSlideshow { stopSlideshow() }
            self.book?.cancelPrefetch()  // 旧本のバックグラウンド I/O を止める
            saveCurrentBookState()
            dismissEPUBMode()  // EPUB モード中なら位置を保存して画像表示へ戻す

            // 初表示が準備を開始できるので、組み立て前に実プロファイルと設定を確定する(設計書 §5)。
            let mediaSetup = await configureMedia(of: source, at: bookURL)
            guard generation == openGeneration, !Task.isCancelled else { return }
            if let collection = source as? NestedFolderSource,
               !isThumbnailOverlayVisible, failedOpen == nil, window?.attachedSheet == nil,
               !returningToCollection, retrying == nil, !fromSlideshow, !isSynthetic {
                await requestOpeningVolume(from: collection, initialPageURL: initialPageURL, atPage: atPage,
                                           atLastPage: atLastPage, generation: generation)
                guard generation == openGeneration, !Task.isCancelled else { return }
            }
            let book: Book
            if let returningPartial, let previous = returningPartial.partialState,
               returningPartial.source.url == source.url {
                let prepared = await Book.prepareOffMain(url: source.url, entries: previous.entries,
                                                         sortMode: previous.sortMode, probe: fileSystemProbe)
                book = Book(source: source, prepared: prepared, sortMode: previous.sortMode,
                            cacheByteLimit: settings.pageCacheByteLimit,
                            printAppearance: settings.printAppearanceRequest)
                book.isSyntheticPreview = returningPartial.isSynthetic
            } else {
                book = try await withTaskCancellationHandler {
                    try await Book.open(source: source, sortMode: settings.sortMode,
                                        cacheByteLimit: settings.pageCacheByteLimit, probe: fileSystemProbe,
                                        printAppearance: settings.printAppearanceRequest)
                } onCancel: {
                    (source as? ArchiveSource)?.abandonAssembly()
                }
            }
            book.isSyntheticPreview = book.isSyntheticPreview || isSynthetic
            guard generation == openGeneration else { return }
            // 画像ゼロのフォルダ(コレクションフォルダ)は中の最初の本を開く
            // (旧実装は開くのを拒否 §4.1.2 手順 3。設計書 §2.4 の仕様変更)。
            // ただしパスワード入力のキャンセル等でネスト書庫を外した結果の
            // 空ならそのまま(自動で開き直すと同じダイアログが即再表示される)
            // 統合ソース(フォルダ内書庫/PDF の合本)が 0 ページなのは組み立て
            // 失敗(壊れ書庫の黙殺 §4.17 等)であり、ドリルダウンすると中の
            // 書庫を「単体の本」として開いてしまい階層がずれる。ドリルは
            // 純粋なコレクション(直下も配下も画像・書庫なし=FolderSource)のみ
            if book.pageCount == 0, allowCollectionDrill, autoOpenDepth < 4,
               !(source is NestedFolderSource),
               await !source.hasSkippedLockedContent() {
                // 候補選定は再帰走査を含むためメインスレッドから外す
                // (NAS/HDD でのビーチボール防止)。死んだマウントでは走査が
                // SMB タイムアウトまで戻らないので、detached task(協調スレッドを
                // 奪う)ではなく、そのボリュームのプローブキューで走らせる(設計書 §7.3)
                let scanURL = bookURL
                let inner = await FileManagerProbe.queue(for: scanURL).run {
                    Self.innerBook(in: scanURL)
                }
                guard generation == openGeneration else { return }
                if let inner {
                    // HUD は畳まない: 再帰側の beginOpeningProgress が
                    // 新しい世代で引き継ぐ(走査〜内側の本のオープンまで連続表示)
                    openGeneration &+= 1
                    if failedOpenRetryGeneration == generation { failedOpenRetryGeneration = openGeneration }
                    if minimumRetryFeedback?.generation == generation { minimumRetryFeedback?.generation = openGeneration }
                    await openBookFlow(url: inner, atPage: nil, atLastPage: atLastPage,
                                       generation: openGeneration,
                                       allowCollectionDrill: true,
                                       autoOpenDepth: autoOpenDepth + 1,
                                       fromSlideshow: fromSlideshow)
                    return
                }
            }
            book.readMode = settings.readMode
            // ComicInfo の読み方向ヒント(オプトイン時のみ)。全体既定の上に載せ、
            // 本ごとに保存された読み方向(ユーザーの明示設定)が後で最優先で上書き
            // する = saved > ComicInfo > 既定(cooViewer-4fi.4)
            if settings.respectComicInfoReadingDirection,
               let rtl = await book.comicInfo()?.manga.readsRightToLeft {
                book.readMode = book.readMode.withDirection(readsRightToLeft: rtl)
            }
            // ComicInfo 由来の状態(章メニュー・見開き補助)を構築(4fi.6 / bt1)
            await book.loadComicInfoState(
                useLayoutHints: settings.useComicInfoLayoutHints)
            book.singleSetting = settings.singleSetting
            book.coverSingleFirst = settings.spreadCoverSingle
            book.mediaProfile = mediaSetup.profile
            applyAdvancedSettings(to: book)
            // comicInfo/loadComicInfoState/applyMediaProfile の await を跨いだ間に
            // 新しいオープンが始まっていたら、ここで自己状態を commit しない
            // (連打で「先に押した遅い本」が最後に押した本を上書きするのを防ぐ)
            guard generation == openGeneration else { return }
            // フォルダ内やネスト書庫内の暗号化書庫/PDF を解除して束ねた本も
            // 暗号化キャッシュ対象にする(組み立て後に確定。表示より前に反映する)
            var hasProtectedContent = bookIsEncrypted
            if !hasProtectedContent {
                hasProtectedContent = await source.containsProtectedContent()
            }
            guard generation == openGeneration else { return }
            let skipPageRestore = initialPageURL != nil || atPage != nil || atLastPage
            let persistence = book.isSyntheticPreview ? nil : await restoreBookState(
                for: book, skipPageRestore: skipPageRestore, generation: generation)
            guard generation == openGeneration else { return }

            // 単一画像から開いた場合: まず実ファイル URL、次に名前で探す
            // (サブフォルダ読み込みで同名ファイルがあっても正しいページへ)
            if let initialPageURL {
                let targetPath = initialPageURL.standardizedFileURL.path
                if let index = book.entries.firstIndex(where: {
                    $0.fileURL?.standardizedFileURL.path == targetPath
                }) ?? book.entries.firstIndex(where: {
                    $0.name == initialPageURL.lastPathComponent
                }) {
                    book.goTo(index: index)
                }
            } else if let atPage {
                book.goTo(index: atPage)
            } else if atLastPage {
                // 後退到達(前の本を末尾から)の意図を代理ページ入場へ伝える。
                // 末尾が合本内リフロー EPUB のとき、これが無いと refreshDisplay の
                // forward 既定が true になり EPUB が先頭で開いてしまう(監査 #1)
                await book.goToLast()
            }
            guard generation == openGeneration else { return }  // goToLast の await をカバー
            let bookTitle = await book.displayTitle()  // ComicInfo 優先(cooViewer-4fi.3)
            guard generation == openGeneration else { return }  // displayTitle の await をカバー
            guard await waitForRetryFeedback(generation: generation) else { return }
            // 準備中の Book は閉窓時の保存対象にしない。保護状態・保存設定・
            // 初期位置・タイトルが揃い、最後の世代照合を通った後に同期で採用する。
            // プレビューで実際に表示できた移動先だけを完全な合本へ引き継ぐ。
            if let path = openingVolumeView?.navigatedPath,
               let index = book.entries.firstIndex(where: { $0.pathInBook == path }) {
                book.goTo(index: index)
            }
            let handoff = openingVolumeView
            handoff?.freeze()
            endOpeningProgress(generation: generation, keepingVolume: handoff != nil)
            defer {
                if let handoff, openingVolumeView === handoff { discardOpeningVolume() }
            }
            preparedNextEPUB = nil
            replaceBook(book, persistence: persistence)
            if !returningToCollection { applyBookWindowSize() }
            commitAdoptedBook(book, mediaSetup: mediaSetup, encrypted: hasProtectedContent, title: bookTitle)
            if book.isPartial, let returningPartial {
                retainPartialRecovery(returningPartial, for: book, generation: generation)
            }
            if atLastPage { collectionNavigation.arrivalForward = false }
            await refreshDisplay()
            guard generation == openGeneration else { return }  // refreshDisplay 後の UI 変異を守る

            startBackgroundPreparation(for: book, mediaSetup: mediaSetup, generation: generation)
            // サムネイル表示中に本が切り替わったら一覧も新しい本で組み直す。
            // 非表示中はスナップショットを空にして旧本のソース保持を解く
            // (書庫のスプール/ネスト展開の一時ファイル回収のため)
            if isThumbnailOverlayVisible, book.pageCount > 0 {
                presentThumbnailOverlay(for: book)
            } else {
                hideThumbnailOverlay()
                thumbnailOverlayModel.clear()
            }
        } catch {
            guard await waitForRetryFeedback(generation: generation) else {
                endOpeningProgress(generation: generation)
                return
            }
            endOpeningProgress(generation: generation)
            if !Task.isCancelled, let failure = SourceReadFailure.assemblyFailure(in: error) {
                let partialAvailable = await (attemptedSource as? NestedFolderSource)?.canOpenPartial ?? false
                guard generation == openGeneration, !Task.isCancelled else { return }
                presentOpenFailure(source: attemptedSource ?? EPUBParseFailureSource(
                    url: URL(fileURLWithPath: canonical, isDirectory: false)),
                    failure: failure, canonicalPath: canonical, request: request,
                    automaticRetryAllowed: matchingRetry?.automaticRetryAllowed ?? true,
                    autoRetryUsed: matchingRetry?.autoRetryUsed ?? false,
                    partialAvailable: partialAvailable, isSynthetic: isSynthetic)
                return
            }
            // 旧実装のエラー黙殺方針(仕様書 §4.17): ダイアログは出さない
            // オープンのキャンセルは読めない本として通知しない。
            if !(error is CancellationError), !Task.isCancelled { NSSound.beep() }
        }
    }

    /// EPUB の事前判定。リフローなら同じウインドウの EPUB 表示モードで処理し、
    /// 固定レイアウト／画像のみなら解析済み publication を通常フローへ渡す。
    /// DRM 保護は対処可能性をユーザーへ伝える(黙殺 §4.17 の例外:
    /// ファイル自体は正常で、原因がストア側の保護だと分かるため)
    private func routeEPUBIfNeeded(_ url: URL, generation: Int,
                                   atPage: Int? = nil,
                                   atLastPage: Bool = false,
                                   epoch: Int,
                                   fromSlideshow: Bool = false) async -> EPUBRouting {
        let preparedCandidate: (path: String, publication: EPUBPublication)?
        if let candidate = preparedNextEPUB,
           CanonicalPath.normalize(candidate.path)
            == CanonicalPath.normalize(url.path) {
            preparedCandidate = candidate
        } else {
            preparedCandidate = nil
        }
        let publicationResult = await epubParseCoalescer.publication(
            at: url, preparsed: preparedCandidate?.publication)
        // 解析の await 中に新しいオープンが始まっていたら、この古いフローは
        // 何も起こさず終える(連打時の巻き戻り防止。openBookFlow と同じ規則)
        guard generation == openGeneration else {
            // 新しい要求が既に所有する HUD を旧解析の完了で消さない
            // (cooViewer-oxr.45、設計書 §2.4)。
            endOpeningProgress(generation: generation)
            return .handled
        }
        if let preparedCandidate,
           preparedNextEPUB?.publication === preparedCandidate.publication {
            // 同じ先読み結果へ並行要求が合流できるよう、最新要求の確定後に
            // 消費する（cooViewer-oxr.45）。
            preparedNextEPUB = nil
        }
        let publication: EPUBPublication
        switch publicationResult {
        case .success(let parsed):
            publication = parsed
        case .failure(let error):
            guard await waitForRetryFeedback(generation: generation) else { return .handled }
            endAnyOpeningProgress()
            presentLockedPlaceholder(
                source: EPUBParseFailureSource(url: url),
                reason: Self.epubOpenFailureMessage(
                    description: error.localizedDescription))
            return .handled
        }
        if publication.isDRMProtected {
            guard await waitForRetryFeedback(generation: generation) else { return .handled }
            endAnyOpeningProgress()  // ドリルダウンから引き継いだ HUD を畳む
            let alert = NSAlert()
            alert.messageText = String(localized: "This book is protected by DRM.")
            alert.informativeText = publication.drmSchemeName ?? ""
            alert.runModal()
            return .handled
        }
        guard !publication.isFixedLayout,
              !EPUBImageOnlyHeuristic.qualifies(publication) else {
            // cooViewer-oxr.42 / cooViewer-oxr.44: 同じ解析結果を factory と
            // 画像パイプラインへ引き渡す（設計書 §2.4）。
            return .notHandled(preparsed: publication)
        }
        let historyKeys = await EPUBHistoryKeys.resolve(for: url)
        guard await waitForRetryFeedback(generation: generation) else { return .handled }
        endAnyOpeningProgress()
        await presentReflowableEPUB(publication, url: url, historyKeys: historyKeys,
                                    atPage: atPage, atLastPage: atLastPage, epoch: epoch,
                                    fromSlideshow: fromSlideshow)
        return .handled
    }

    /// EPUB 解析エラーを状態ラベルへ渡す文面(cooViewer-oxr.41)。
    nonisolated static func epubOpenFailureMessage(description: String) -> String {
        "この EPUB を開けません: \(description)"
    }

    /// EPUB モードへ入る前に画像本を落とす(+EPUB.swift から使用。
    /// openBookFlow の「旧本の後始末」と同じ手順 + 表示のリセット)。
    /// スライドショー起点の代理 EPUB 入場ではタイマーだけ維持する
    func unloadImageBookForEPUB(fromSlideshow: Bool = false) {
        if !fromSlideshow { stopSlideshow() }
        resetInteractiveCurl()
        book?.cancelPrefetch()
        saveCurrentBookState()
        replaceBook(nil, preservingPartialRecovery: failedOpen?.isPartial == true)
        // cooViewer-oxr.45: 旧 Book 由来の次巻 publication は EPUB 入場時にも
        // 解放する（設計書 §2.4）。
        preparedNextEPUB = nil
        hideThumbnailOverlay()
        thumbnailOverlayModel.clear()
        clearBookStatusMessage()
    }

    /// 開けなかった本(パスワードのキャンセル/試行超過)を「現在の本」として
    /// 空の状態で表示する。これによりページ送りや「次の本」でこの本を
    /// 飛ばして先へ進める。履歴・設定には記録しない。
    private func presentLockedPlaceholder(source: any BookSource, reason: String) {
        stopSlideshow()
        resetInteractiveCurl()
        saveCurrentBookState()
        dismissEPUBMode()
        // 空のプレースホルダは stat を省いて作る(ページが無くキャッシュキーは使われない)
        let placeholder = Book(source: source, prepared: .empty(for: source.url),
                               printAppearance: settings.printAppearanceRequest)
        replaceBook(placeholder)
        hideThumbnailOverlay()
        thumbnailOverlayModel.clear()
        lockedBookReason = reason
        window?.title = placeholder.displayName
        readerView.setPages([], readsFromLeft: false, keyPrefix: placeholder.renderKey,
                            printAppearanceTag: placeholder.printAppearanceTag)
        showBookStatusMessage(reason)
    }

    private func presentOpenFailure(source: any BookSource, failure: AssemblyFailure,
                                    canonicalPath: String, request: OpenRequest, bookWasMissing: Bool = false,
                                    sourceReusable: Bool = true, automaticRetryAllowed: Bool = true,
                                    autoRetryUsed: Bool = false, partialAvailable: Bool = false, isSynthetic: Bool = false) {
        let automaticRetryAllowed = automaticRetryAllowed && !failure.reachabilityTimedOut
        let bookName = bookWasMissing ? request.url.lastPathComponent : source.displayName
        let reason = bookWasMissing
            ? OpenFailureMessage.textForNotFound(bookName: bookName,
                volumeUnavailable: failure.volumeUnavailable, automaticRetryArmed: automaticRetryAllowed && !autoRetryUsed)
            : OpenFailureMessage.text(for: failure, bookName: bookName, automaticRetryArmed: automaticRetryAllowed && !autoRetryUsed)
        presentLockedPlaceholder(source: source, reason: reason)
        guard let placeholder = book else { return }
        failedOpen = FailedOpen(originalPath: request.url.standardizedFileURL.path,
            canonicalPath: canonicalPath, source: source, request: request, failure: failure,
            placeholder: placeholder, bookWasMissing: bookWasMissing, sourceReusable: sourceReusable,
            automaticRetryAllowed: automaticRetryAllowed, autoRetryUsed: autoRetryUsed)
        failedOpen?.partialAvailable = partialAvailable
        failedOpen?.isSynthetic = isSynthetic
        placeholder.isSyntheticPreview = isSynthetic
        restoreOpenFailurePresentation()
    }

    private func restoreOpenFailurePresentation() {
        guard let failed = failedOpen, displaysFailedBook(failed) else { return }
        if failed.isPartial {
            statusLabel.isHidden = true
            failureButtons.isHidden = true
            observeOpenFailure(generation: openGeneration)
            return
        }
        let name = failed.bookWasMissing ? failed.request.url.lastPathComponent : failed.source.displayName
        let reason = failed.bookWasMissing
            ? OpenFailureMessage.textForNotFound(bookName: name,
                volumeUnavailable: failed.failure.volumeUnavailable, automaticRetryArmed: failed.automaticRetryArmed)
            : OpenFailureMessage.text(for: failed.failure, bookName: name, automaticRetryArmed: failed.automaticRetryArmed)
        lockedBookReason = reason
        showBookStatusMessage(reason)
        failureButtons.isHidden = false
        partialOpenButton.isHidden = !canOpenWithoutUnreadableVolumes
        window?.makeFirstResponder(readerView)
        observeOpenFailure(generation: openGeneration)
        NSAccessibility.post(element: statusLabel, notification: .announcementRequested,
            userInfo: [.announcement: statusLabel.stringValue,
                       .priority: NSAccessibilityPriorityLevel.high.rawValue])
    }

    private func removeOpenFailureObservers() {
        for observer in openFailureObservers { workspaceNotificationCenter.removeObserver(observer) }
        openFailureObservers.removeAll()
    }

    /// 失敗画面が抱える最低表示の待機・監視・到達確認だけを止める。失敗の記録は
    /// 捨てる場合と新しい本の採用まで保つ場合があるため、呼び出し側が扱う(設計書 §7.4)。
    private func cancelOpenFailureWork() {
        minimumRetryFeedback?.task?.cancel()
        minimumRetryFeedback = nil
        removeOpenFailureObservers()
        openFailureProbe?.task.cancel()
        openFailureProbe = nil
        openFailureProbeNeedsRecheck = false
    }

    private func clearFailedOpen() {
        cancelOpenFailureWork()
        failedOpenRetryGeneration = nil
        failedOpen = nil
        failureButtons.isHidden = true
    }

    private func canonicalBookPath(_ url: URL) async -> String {
        await FileManagerProbe.queue(for: url).run {
            // URL の末尾区切りは実在するディレクトリかで変わるため、正規化文字列で照合する(設計書 §7.4)。
            OpenFailureStorage.resolvedPath(for: url.path)
        }
    }

    private func probeStorage(at url: URL) async throws -> OpenFailureStorage.Result {
        try await OpenFailureStorage.probe(at: url, policy: openReachabilityPolicy,
                                          mountPointExists: openMountPointExists)
    }

    private func beginOpeningFromFailure(generation: Int, name: String) {
        guard let failed = failedOpen, displaysFailedBook(failed) else { clearFailedOpen(); return }
        // 別の本を開く操作も失敗し得るため、新しい本の採用までは元の操作手段を保持する(設計書 §7.4)。
        cancelOpenFailureWork()
        failedOpenRetryGeneration = generation
        statusLabel.isHidden = true
        failureButtons.isHidden = true
        beginOpeningProgress(generation: generation, name: name)
    }

    private func waitForRetryFeedback(generation: Int) async -> Bool {
        guard generation == openGeneration, !Task.isCancelled else { return false }
        if let minimum = minimumRetryFeedback, minimum.generation == generation {
            var waiting = minimum.task
            if waiting == nil {
                // 読み込みに費やした時間も含め、結果が揃ってから残りの表示時間だけ待つ(設計書 §7.4)。
                let remaining = minimum.now().duration(to: minimum.deadline)
                if remaining > .zero {
                    let sleep = minimum.sleep
                    waiting = Task { try? await sleep(remaining) }
                    minimumRetryFeedback?.task = waiting
                }
            }
            await waiting?.value
        }
        // 待機中の別要求や閉窓に、古い結果で表示を戻さない(設計書 §7.4)。
        return generation == openGeneration && !Task.isCancelled
    }

    /// 失効した試行の終了処理は、より新しいオープンが立てたフラグに触れない(cooViewer-s7j/ari)。
    private func endOpenAttempt(generation: Int) {
        guard openGeneration == generation else { return }
        collectionNavigation.returnPending = false
        isOpeningBook = false
    }

    private func finishOpeningFromFailure(generation: Int) {
        guard openGeneration == generation, failedOpenRetryGeneration == generation else { return }
        failedOpenRetryGeneration = nil
        endOpenAttempt(generation: generation)
        endOpeningProgress(generation: generation)
        restoreOpenFailurePresentation()
    }

    @objc func reloadBook(_ sender: Any?) { retryFailedOpen() }

    @discardableResult
    func retryFailedOpen(userInitiated: Bool = true) -> Task<Void, Never>? {
        guard let failed = failedOpen, displaysFailedBook(failed),
              failedOpenRetryGeneration == nil else { return nil }
        if failed.isPartial { return completePartialBook(failed, userInitiated: userInitiated) }
        openGeneration &+= 1
        let generation = openGeneration
        beginOpeningFromFailure(generation: generation, name: failed.source.displayName)
        if userInitiated {
            // 即座に終わる再失敗も操作への応答が見えるよう、読み込み前に最低表示期限を記録する(設計書 §7.4)。
            minimumRetryFeedback = RetryFeedback(generation: generation,
                deadline: manualRetryNow().advanced(by: manualRetryMinimumDuration),
                now: manualRetryNow, sleep: manualRetrySleep)
            revealOpeningProgress()
        }
        return Task {
            let request = failed.request
            await openBookFlow(url: request.url, atPage: request.atPage, atLastPage: request.atLastPage,
                generation: generation, allowCollectionDrill: request.allowCollectionDrill,
                autoOpenDepth: request.autoOpenDepth, fromSlideshow: false,
                initialPageURL: request.initialPageURL, retrying: failed)
        }
    }

    private func observeOpenFailure(generation: Int) {
        removeOpenFailureObservers()
        guard failedOpen?.automaticRetryArmed == true, failedOpenRetryGeneration == nil else { return }
        let center = workspaceNotificationCenter
        openFailureObservers.append(center.addObserver(forName: NSWorkspace.didWakeNotification,
            object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.automaticallyRetryFailedOpen(generation: generation)
                }
            })
        openFailureObservers.append(center.addObserver(forName: NSWorkspace.didMountNotification,
            object: nil, queue: .main) { [weak self] notification in
                guard let volume = notification.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL else { return }
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    let mounted = await self.canonicalBookPath(volume)
                    self.automaticallyRetryFailedOpen(generation: generation, mountedPath: mounted,
                        originalMountedPath: volume.standardizedFileURL.path)
                }
            })
    }

    @discardableResult
    func automaticallyRetryFailedOpen(generation: Int, mountedPath: String? = nil,
                                      originalMountedPath: String? = nil) -> Task<Void, Never>? {
        guard generation == openGeneration, let failed = failedOpen,
              displaysFailedBook(failed), failed.automaticRetryArmed,
              failedOpenRetryGeneration == nil else { return nil }
        if let mountedPath {
            let mountedPaths = [mountedPath, originalMountedPath].compactMap { $0 }
            guard mountedPaths.contains(where: { mounted in
                let prefix = mounted == "/" ? "/" : mounted + "/"
                return [failed.originalPath, failed.canonicalPath].contains { $0 == mounted || $0.hasPrefix(prefix) }
            }) else { return nil }
        }
        if let pending = openFailureProbe {
            // 復帰確認中に届いたマウントを捨てず、まだ到達不能なら最新の接続状態を再確認する(設計書 §7.4)。
            if mountedPath != nil { openFailureProbeNeedsRecheck = true }
            return pending.task
        }
        let id = UUID()
        let policy = openReachabilityPolicy
        let mountPointExists = openMountPointExists
        let location = failed.request.url
        let task = Task { [weak self] in
            defer {
                if let self, self.openFailureProbe?.id == id {
                    self.openFailureProbe = nil
                    self.openFailureProbeNeedsRecheck = false
                }
            }
            while true {
                let storage = try? await OpenFailureStorage.probe(at: location, policy: policy,
                    mountPointExists: mountPointExists)
                let reachable = storage?.isReachable ?? false
                guard let self, self.openFailureProbe?.id == id else { return }
                guard !Task.isCancelled, self.openGeneration == generation,
                      self.displaysFailedBook(failed), self.failedOpen?.autoRetryUsed == false else { return }
                if !reachable, self.openFailureProbeNeedsRecheck {
                    self.openFailureProbeNeedsRecheck = false
                    continue
                }
                self.openFailureProbe = nil
                self.openFailureProbeNeedsRecheck = false
                guard reachable else {
                    if storage?.timedOut == true {
                        self.failedOpen?.automaticRetryAllowed = false
                        self.epubSession?.collectionContext?.partialRecovery?.automaticRetryAllowed = false
                        self.restoreOpenFailurePresentation()
                    }
                    return
                }
                self.failedOpen?.autoRetryUsed = true
                self.epubSession?.collectionContext?.partialRecovery?.autoRetryUsed = true
                if let retry = self.retryFailedOpen(userInitiated: false) { await retry.value }
                return
            }
        }
        openFailureProbe = (id, task)
        return task
    }

    /// 実在しない固定ソースなので、撮影で利用者の本や履歴へ触れない(設計書 §7.4)。
    func debugShowOpenFailure(volumeUnavailable: Bool = false) async {
        openGeneration &+= 1
        endAnyOpeningProgress()
        let (source, base) = await NestedFolderSource.syntheticFailure()
        let failure = AssemblyFailure(failures: base.failures, total: base.total,
            volumeUnavailable: volumeUnavailable, sourceURL: source.url)
        presentOpenFailure(source: source, failure: failure, canonicalPath: source.url.path,
            request: OpenRequest(url: source.url, atPage: nil, atLastPage: false, allowCollectionDrill: false,
                autoOpenDepth: 0, fromSlideshow: false, initialPageURL: nil), partialAvailable: true, isSynthetic: true)
    }

    func debugShowPartialOpen() async {
        openGeneration &+= 1
        endAnyOpeningProgress()
        let (source, _) = await NestedFolderSource.syntheticFailure()
        guard let entries = try? await source.partialEntries() else { return }
        let prepared = Book.prepare(url: source.url, entries: entries, sortMode: .name, identity: .init())
        let partial = Book(source: source, prepared: prepared, printAppearance: settings.printAppearanceRequest)
        partial.isSyntheticPreview = true
        partial.readMode = .leftToRightSpread
        partial.goTo(index: 1)
        replaceBook(partial)
        window?.title = partial.displayName + partial.incompleteSuffix
        clearBookStatusMessage()
        await refreshDisplay()
    }

    // MARK: - 終了処理(§7.7 の保存漏れを塞ぐ)

    /// キャップが上がる変化(ウインドウ拡大・原寸表示切替)なら再デコード
    func refreshDisplayIfCapRaised() {
        if let book { updateResampledDisplayContext(book: book) }
        Task { [weak self] in
            guard let self, let book = self.book else { return }
            if book.updateDisplayPixelCap(self.currentDisplayPixelCap()) {
                await self.refreshDisplay()  // 再表示がアニメも再デコードする
            } else {
                // 先読みの深さは表示寸法からも決まる。リサイズや画面の移動の後に組み直すのを、
                // ウインドウ枠の自動保存が起こす設定の再適用に頼らない(cooViewer-b4xr、設計書 §5)
                self.updatePrefetchDepth(book: book, images: self.readerView.images)
                // バケット内のリサイズでもアニメの表示枠は伸び得る
                self.restartAnimationsIfFrameGrew()
            }
        }
    }

    func windowDidEndLiveResize(_ notification: Notification) {
        // cooViewer-a5p: 検索パネルも同じ delegate を使うため、親窓以外の
        // リサイズ通知で本文再描画や EPUB ルーペ再取得を走らせない。
        guard (notification.object as? NSWindow) === window else { return }
        clearEPUBSearchHighlight()
        refreshVisibleEPUBThumbnailOverlay()
        refreshDisplayIfCapRaised()
        refreshEPUBLoupeSnapshot()
    }

    func windowDidResize(_ notification: Notification) {
        // cooViewer-a5p: inLiveResize の判定対象と通知元を親窓に揃える。
        guard (notification.object as? NSWindow) === window else { return }
        if let book { updateResampledDisplayContext(book: book) }
        // 矩形は旧版面の座標なので、ライブリサイズ中も最初の通知で破棄する。
        clearEPUBSearchHighlight()
        // ズーム等の非ライブリサイズ(ライブ中は終了時にまとめて処理)
        guard window?.inLiveResize == false else { return }
        refreshVisibleEPUBThumbnailOverlay()
        refreshDisplayIfCapRaised()
        refreshEPUBLoupeSnapshot()
    }

    func windowDidChangeBackingProperties(_ notification: Notification) {
        refreshDisplayColorTarget(notification)
        refreshDisplayIfCapRaised()
        // EPUB ルーペの内容は backing scale の原寸なので、移った先の画面で取り直す。ウインドウ枠の
        // 自動保存が起こす設定の再適用には頼らない(cooViewer-b4xr)
        refreshEPUBLoupeSnapshot()
    }

    func windowDidChangeScreen(_ notification: Notification) {
        refreshDisplayColorTarget(notification)
    }

    /// 同じ倍率の画面間でもプロファイルは変わる。旧先読みと表示世代を失効させる(設計書 §5)。
    private func refreshDisplayColorTarget(_ notification: Notification) {
        guard (notification.object as? NSWindow) === window,
              readerView.invalidateDisplayColorSpace() else { return }
        invalidatePendingDisplay()
        cancelPreresampling()
        Task { [weak self] in await self?.refreshDisplay() }
    }

    func windowWillClose(_ notification: Notification) {
        if let closingWindow = notification.object as? NSWindow,
           closingWindow === epubSession?.search.panel {
            teardownEPUBSearch(closePanel: false)
            return
        }
        // 閉じた窓を遅いオープン/EPUB 提示で再構成しない。未開始 Task も失効する。
        openGeneration &+= 1
        openBookTask?.cancel()
        openBookTask = nil
        clearFailedOpen()
        epubPresentEpoch &+= 1
        isOpeningBook = false
        collectionNavigation.returnPending = false
        fileInfoGeneration &+= 1
        endAnyOpeningProgress()
        resetInteractiveCurl()?.cancel()
        stopSlideshow()
        collectionOverlayTask?.cancel()  // 全冊 census をウインドウ亡き後に残さない
        collectionPageMaps.cancel(resetAttempts: true)
        // 閉窓でも本は保持されるため、計画の世代を進め、所有するページ処理も止める(設計書 §5)。
        cancelPreresampling()
        book?.cancelPrefetch()
        DeferredImageWriter.shared.cancelAll()
        epubView?.stopMediaOverlay()  // ウインドウを閉じたら音声も止める
        epubView?.cancelPageCensus()
        saveCurrentBookState()
        saveEPUBState()
        epubSession?.cancelTransientWork()
    }

    func saveStateBeforeTermination() {
        resetInteractiveCurl()?.cancel()
        saveCurrentBookState()
        saveEPUBState()
        // 終了直前の通知で保存された値より、終了時の実状態を優先する(設計書 §2.4)。
        SettingsStore.shared.lastWindowWasFullscreen = window?.styleMask.contains(.fullScreen) ?? false
    }

    // MARK: - ウインドウのタイル状態除去(macOS 26)

    /// autosave 文字列にタイル状態(macOS 26 の tilingState JSON)が付いて
    /// いたら、フレーム欄は保存値のまま JSON だけを落とす。フレームを保つので
    /// フィル等で終了したときは同じ見た目で復元されるが、タイルとしては復活
    /// させない(復活させると WindowManager がタイル状態を保存し直し、その後
    /// ウインドウを動かしても古いフィルが毎回蘇る自己永続化が起きるため)
    static func untileSavedWindowFrame() {
        let key = "NSWindow Frame ReaderWindow"
        let defaults = UserDefaults.standard
        guard let saved = defaults.string(forKey: key),
              let sanitized = untiledFrameString(from: saved) else { return }
        defaults.set(sanitized, forKey: key)
    }

    /// 純粋変換部(テスト用に分離)。差し替え不要・解析不能なら nil。
    /// 文字列は "x y w h sx sy sw sh {JSON}" 形式(JSON は付いていれば)
    nonisolated static func untiledFrameString(from saved: String) -> String? {
        guard let braceIndex = saved.firstIndex(of: "{") else { return nil }
        let fields = saved[..<braceIndex].split(separator: " ").map(String.init)
        guard fields.count == 8,
              let data = saved[braceIndex...].data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data)
                  as? [String: Any],
              json["tilingState"] != nil else { return nil }
        // 末尾の空白も AppKit の書式に合わせる
        return fields.joined(separator: " ") + " "
    }

    /// パスワードのモーダルを出さずキャンセル扱いにする無人実行か。ヘッダ暗号化書庫も isEncrypted に
    /// なったため、--snapshot の検証が入力待ちで止まらないよう XCTest と同じに扱う(cooViewer-p2r1)。
    nonisolated static func suppressesPasswordModal(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        isXCTest: Bool = AutomatedRun.isXCTest,
        isSnapshot: Bool = AutomatedRun.isSnapshot
    ) -> Bool {
        environment["COOVIEWER_UI_TEST_CANCEL_PASSWORD"] != nil || isXCTest || isSnapshot
    }

    private enum UnlockResult {
        case unlocked
        case cancelled
        case attemptsExceeded
        case limitExceeded
        /// 保存パスワードの検証プローブが二度続けて読めなかった(cooViewer-3tfd)
        case unreadable

        /// 開けなかった本の状態表示に出す理由。解錠できたときだけ nil
        var failureReason: String? {
            switch self {
            case .unlocked: nil
            case .cancelled: String(localized: "Password entry was canceled.")
            case .attemptsExceeded: String(localized: "Too many failed password attempts.")
            case .limitExceeded: String(localized: "This archive exceeds the reading limits.")
            case .unreadable:
                String(localized:
                    "This archive could not be read. Check the connection and try opening it again.")
            }
        }
    }

    /// ネスト書庫/PDF 用のパスワード入力コールバック(仕様書 §4.1.3 のネスト版)。
    /// 本を開くフロー(entries() 構築)中に呼ばれ、MainActor でダイアログを出す。
    func nestedPasswordProvider() -> NestedPasswordProvider {
        // ソースを組み立てている旧オープンが、後発要求/閉窓の後に尋ねない。
        let vaultEnabled = settings.passwordVaultEnabled
        let generation = openGeneration
        return { [weak self] name, attempt in
            await MainActor.run {
                guard let self, generation == self.openGeneration else { return nil }
                // UI 検証用の隠しフック/XCTest/--snapshot 実行(モーダルを出さずキャンセル扱い)
                if Self.suppressesPasswordModal() { return nil }
                guard let answer = self.runPasswordAlert(
                    message: Self.nestedPasswordMessage(name: name),
                    // 2 回目以降は誤入力を伝える(外側書庫のダイアログと同じ書式)
                    informative: attempt == 1
                        ? String(localized: "Enter the password to include it.")
                        : String(localized: "Wrong password. \(4 - attempt) attempts left."),
                    dismissTitle: String(localized: "Skip"), vaultEnabled: vaultEnabled),
                      generation == self.openGeneration else { return nil }
                if vaultEnabled { self.settings.passwordVaultSaveByDefault = answer.save }
                return NestedPasswordAnswer(password: answer.password,
                                            saveRequested: answer.save)
            }
        }
    }

    /// 本(unlock)とネスト書庫/PDF に共通のパスワード入力。OK 以外は nil。
    /// モーダルの間に別のオープンが始まり得るため、世代の照合と、それを通った後の
    /// 「保存」の記憶は呼び出し側が行う
    private func runPasswordAlert(message: String, informative: String, dismissTitle: String,
                                  vaultEnabled: Bool) -> (password: String, save: Bool)? {
        let alert = NSAlert()
        alert.messageText = message
        alert.informativeText = informative
        alert.addButton(withTitle: String(localized: "OK"))
        alert.addButton(withTitle: dismissTitle)
        let field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 240, height: 24))
        let saveCheckbox = makeSaveCheckbox()
        alert.accessoryView = vaultEnabled
            ? Self.passwordAccessory(field: field, checkbox: saveCheckbox)
            : field
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        return (field.stringValue, vaultEnabled && saveCheckbox.state == .on)
    }

    /// パスワードダイアログの「保存」チェックボックス(既定は前回の選択。
    /// 初期値はオフ=保存はユーザーの明示チェックから。設計書 §2.4)
    private func makeSaveCheckbox() -> NSButton {
        let checkbox = NSButton(
            checkboxWithTitle: String(
                localized: "Save this password (unlock automatically next time)"),
            target: nil, action: nil)
        checkbox.state = settings.passwordVaultSaveByDefault ? .on : .off
        return checkbox
    }

    /// 検証用: 保存チェックボックス付きアクセサリビューを組んで返す
    /// (--show-password-dialog)。ダイアログ本文と同じ配色の枠に載せる
    func debugPasswordAccessory() -> NSView {
        let field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 240, height: 24))
        field.placeholderString = String(localized: "Enter the password to open it.")
        let accessory = Self.passwordAccessory(
            field: field, checkbox: makeSaveCheckbox())
        let container = NSView(frame: accessory.frame.insetBy(dx: -20, dy: -20))
        container.wantsLayer = true
        container.layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
        accessory.setFrameOrigin(NSPoint(x: 20, y: 20))
        container.addSubview(accessory)
        return container
    }

    private static func passwordAccessory(field: NSSecureTextField,
                                          checkbox: NSButton) -> NSView {
        let stack = NSStackView(views: [field, checkbox])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        // 入力欄の幅はチェックボックスのラベル幅に合わせる(下限 240)。
        // frame をラベルより狭く固定するとラベル右側が切れるため、
        // アクセサリ全体を実サイズ(fittingSize)に合わせる
        let width = ceil(max(240, checkbox.intrinsicContentSize.width))
        field.widthAnchor.constraint(equalToConstant: width).isActive = true
        let fitting = stack.fittingSize
        stack.frame = NSRect(x: 0, y: 0, width: fitting.width, height: fitting.height)
        return stack
    }

    /// パスワード書庫のロック解除(仕様書 §4.1.3)。
    /// 旧実装の「正解かキャンセルまで無限に再表示」をやめ、3 回で打ち切る。
    /// 保存済みパスワード(PasswordVault)があれば先に無言で試し、成功なら
    /// ダイアログを出さない(自動解錠。設計書 §2.4)
    private func unlock(_ source: any BookSource, generation: Int) async -> UnlockResult {
        // UI 検証用の隠しフック/XCTest/--snapshot 実行(モーダルを出さずキャンセル扱いにする)
        if Self.suppressesPasswordModal(), await source.isEncrypted() {
            return .cancelled
        }
        let vaultKey = PasswordVault.Key.file(path: source.url.path)
        if settings.passwordVaultEnabled, await source.isEncrypted(),
           let saved = await PasswordVault.shared.password(for: vaultKey) {
            // 一時的な読み取り失敗は一度だけやり直す(cooViewer-3tfd)
            switch await SavedPasswordPolicy.verify({ await source.checkAndSetPassword(saved) }) {
            case .accepted:
                // 保存済み=同意済み。同じパスワードのネスト子にも保存を展延
                await source.notePasswordSaveConsent(saved)
                return .unlocked
            case .limitExceeded:
                return .limitExceeded
            case .unreadable:
                // 正否が判っていないので保存パスワードは残し、ダイアログも出さない
                return .unreadable
            case .rejected:
                // パスワードが変更された書庫: 無言で従来のダイアログへ
                // (試行回数は消費しない。成功時に上書き保存される)
                break
            }
        }
        var attemptsLeft = 3
        var prompt = String(localized: "Enter the password to open it.")
        while await source.isEncrypted() {
            guard generation == openGeneration else { return .cancelled }
            guard attemptsLeft > 0 else { return .attemptsExceeded }
            let vaultEnabled = settings.passwordVaultEnabled
            guard let answer = runPasswordAlert(
                message: String(localized: "This archive is password-protected."),
                informative: prompt, dismissTitle: String(localized: "Cancel"),
                vaultEnabled: vaultEnabled),
                  generation == openGeneration else { return .cancelled }
            // チェック状態は誤入力でも記憶する(ネスト側ダイアログと同じ)
            if vaultEnabled { settings.passwordVaultSaveByDefault = answer.save }
            switch await source.checkAndSetPassword(answer.password) {
            case .accepted:
                if answer.save {
                    await PasswordVault.shared.save(answer.password, for: vaultKey)
                    await source.notePasswordSaveConsent(answer.password)
                }
                return .unlocked
            case .rejected:
                attemptsLeft -= 1
                prompt = String(localized: "Wrong password. \(attemptsLeft) attempts left.")
            case .limitExceeded:
                return .limitExceeded
            case .unreadable:
                // 正否が判っていないので試行回数は消費せず、原因を伝えて再入力を待つ
                prompt = String(localized:
                    "This archive could not be read. Check the connection and enter the password again.")
            }
        }
        return .unlocked
    }

    /// 画像ゼロのフォルダ内にある「本」(名前順の最初)。フォルダ以外は nil。
    /// サブフォルダは中のどこかに画像か本があるものだけを候補にする
    /// (.app 等のパッケージや無関係なディレクトリへ潜って、行き止まりの
    /// 深い階層に置き去りになるのを防ぐ)
    nonisolated static func innerBook(in url: URL) -> URL? {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory),
              isDirectory.boolValue,
              let names = try? FileManager.default.contentsOfDirectory(atPath: url.path)
        else { return nil }
        return names
            .filter { !$0.hasPrefix(".") }
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
            .map { url.appendingPathComponent($0) }
            .first { candidate in
                let values = try? candidate.resourceValues(
                    forKeys: [.isDirectoryKey, .isPackageKey])
                if values?.isPackage == true { return false }
                if values?.isDirectory == true {
                    return folderLeadsToBookContent(at: candidate)
                }
                return SupportedTypes.isBookFile(candidate)
            }
    }

    /// フォルダのどこかに画像か本(書庫/PDF)があるか。最初の 1 件で打ち切る。
    /// 巨大ツリーは 2000 項目で走査をやめ **true**(=候補として許容)を返す:
    /// ここでの誤判定はドリル先の選択を左右するため、「大きすぎて判定不能」は
    /// 実際に開いてみる側へ倒す(false だと本のある巨大フォルダを不当に飛ばす)
    nonisolated static func folderLeadsToBookContent(at url: URL) -> Bool {
        guard let enumerator = FileManager.default.enumerator(
            at: url, includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles, .skipsPackageDescendants]
        ) else { return false }
        var visited = 0
        for case let fileURL as URL in enumerator {
            visited += 1
            if visited > 2000 { return true }
            let isDirectory = (try? fileURL.resourceValues(
                forKeys: [.isDirectoryKey]))?.isDirectory ?? false
            guard !isDirectory else { continue }
            if SupportedTypes.isImageFile(fileURL.lastPathComponent)
                || SupportedTypes.isBookFile(fileURL) {
                return true
            }
        }
        return false
    }

    // MARK: - 表示更新

    func replaceBook(_ book: Book?, persistence: ImageBookPersistence? = nil,
                     preservingPartialRecovery: Bool = false) {
        let preresampleDrain = cancelPreresampling()
        if adoptedBook !== book, let previous = adoptedBook {
            // 画像本を降ろす入口を集約し、先読み以外の長寿命処理も取り消して解放完了を待てるようにする(設計書 §5、§7.3)。
            let drain = previous.close()
            // 次の表示が中断されても空で閉じられない一覧を残さず、旧本の参照は非表示にしてから解放する(設計書 §5、§7.3)。
            let thumbnails = hideThumbnailOverlay()
            thumbnailOverlayModel.clear()
            let tasks = [backgroundPreparationTask,
                         loupeImageTask, collectionOverlayTask, bubbleThumbnailTask?.task,
                         thumbnails].compactMap { $0 }
                + Array(animationTasks.values)
            for task in tasks { task.cancel() }
            animationTasks.removeAll()
            bubbleThumbnailTask = nil
            resetPageBarBubble()
            let pending = imageBookUnloadTask
            imageBookUnloadTask = Task(priority: .utility) {
                await pending?.value
                await drain.value
                await preresampleDrain.value
                for task in tasks { await task.value }
            }
        }
        if !preservingPartialRecovery { clearFailedOpen() }
        backgroundPreparationTask?.cancel()
        backgroundPreparationTask = nil
        readerNoticeTask?.cancel()
        readerNotice.isHidden = true
        lastReaderNotice = nil
        resetInteractiveCurl()
        adoptedBook = book
        // 本と同時に採用し、破棄された準備結果で現在の保存判断を変えない(設計書 §7.4)。
        imageBookPersistence = book.flatMap { current in
            persistence.flatMap { $0.bookID == ObjectIdentifier(current) ? $0 : nil }
        }
    }

    func invalidatePendingDisplay() {
        displayGeneration &+= 1
        cancelLoupeHighResolution()
    }

    /// landAtEnd はページの末尾から表示する指定。この呼び出しの表示だけに効き、追い越されて捨てられれば一緒に消える。
    /// pendingTurnForward のように後の表示へは引き継がないので、無関係なページを末尾から開くことがない
    func refreshDisplay(interactiveCurl session: InteractiveCurlSession? = nil, landAtEnd: Bool = false) async {
        guard let book, !Task.isCancelled else { return }
        if let session, !ownsInteractiveCurlDestination(session) { return }
        // 旧計画だけを止め、ページ処理の取消しは新しい予測との照合後に決める(設計書 §5)。
        // 計画に残る SR は保持し、表示要求への譲歩はタイル境界の優先キューに任せる。
        preresampleRun += 1
        preresampleTask?.cancel()
        // 読み込み〜補間完成までの進行表示(表示予約。デコードとリサンプルが
        // 速ければ 250ms の猶予内に ReaderView 側の通知が消すので出ない)
        if book.pageCount > 0 {
            setResampleIndicator(true)
        }
        // ウインドウ実寸に応じたデコード上限の自己修復(拡大時は再デコード)
        _ = book.updateDisplayPixelCap(currentDisplayPixelCap())
        _ = book.updateDisplayColorTarget(readerView.displayColorTarget)
        // 設定の変更より前に用意された本も、今の網点処理の設定で読み込む(設計書 §5)
        _ = book.updatePrintAppearance(settings.printAppearanceRequest)
        updateResampledDisplayContext(book: book)
        displayGeneration += 1
        let generation = displayGeneration
        let position = book.navigationCheckpoint
        func stillCurrent() -> Bool {
            generation == displayGeneration && book === self.book && !Task.isCancelled
                && book.isAtNavigationCheckpoint(position)
        }
        var cachedSpread: Book.Spread?
        if pendingZoom == nil, readerView.allowsResampledDisplay,
           let candidate = book.resampledDisplayCandidate() {
            let pages = await cachedDisplayPages(book: book, indices: candidate.indices, sources: candidate.sources)
            guard stillCurrent() else { return }
            if let pages { cachedSpread = book.acceptResampledDisplay(candidate, pages: pages) }
            else { book.clearResampledDisplayMiss(candidate) }
        }
        let spread: Book.Spread
        if let cachedSpread { spread = cachedSpread }
        else { spread = await book.currentSpread() }
        // 連打等でより新しい表示更新が始まっていたら、この結果は捨てる
        guard stillCurrent() else { return }
        if let session, !ownsInteractiveCurlDestination(session) { return }
        // 画像とキーは同じ Book の状態から組にする: 以降のキーはすべて見開きを読み込んだときの renderKey と
        // その印で作り、網点処理の設定が変わっていたら表示しない(設計書 §5)
        let renderKey = spread.renderKey
        guard renderKey == book.renderKey else { return }
        let printAppearanceTag = book.printAppearanceTag

        // 壊れページも元のページ番号に対応するプレースホルダで表示する。
        let images = spread.images.map { $0 ?? brokenPlaceholder }.compactMap(\.self)
        let ids = spread.indices.map { book.entries[$0].id }
        // リサンプル済みキャッシュの事前引き当て(照会のみ。事前リサンプルが
        // 温めた完成画像があれば、最初のレイアウト=めくり効果のスナップショット
        // からフィルタ済みの絵を使える)
        var preResampled: [ResampledPage?] = spread.resampledPages?.map { $0 } ?? []
        let colorTarget = readerView.displayColorTarget
        var preparedDisplayImages: [CGImage?] = []
        for (position, image) in images.enumerated() where spread.resampledPages == nil {
            if colorTarget.matches(image) {
                preparedDisplayImages.append(image)
            } else {
                let prepared = await ImageResampler.shared.displayImage(
                    image, cacheKey: Book.pageKey(renderKey: renderKey, entryID: ids[position]), target: colorTarget)
                preparedDisplayImages.append(prepared)
            }
        }
        if spread.resampledPages == nil, let targets = readerView.predictedResampleSizes(
            for: images.map { CGSize(width: $0.width, height: $0.height) }) {
            let processing = readerView.imageProcessingSettings(printAppearanceTag: printAppearanceTag)
            for (position, image) in images.enumerated() {
                let hit = await ImageResampler.shared.cached(
                    image, to: targets[position],
                    cacheKey: Book.pageKey(renderKey: renderKey, entryID: ids[position]),
                    upscaleWithMetalFX: processing.interpolation == .high,
                    noiseReduction: processing.noiseReduction, displayTarget: colorTarget)
                preResampled.append(hit.map {
                    ResampledPage(size: targets[position], image: $0, processing: processing, colorTarget: colorTarget)
                })
            }
        }
        // キャッシュ照会も await。表示・位置・カール所有者を再照合した後に
        // 一回消費フラグやビューを更新し、古い pass の書き込みを一括で防ぐ。
        guard generation == displayGeneration, book === self.book, !Task.isCancelled,
              book.isAtNavigationCheckpoint(position), renderKey == book.renderKey else { return }
        guard colorTarget == readerView.displayColorTarget else { return }
        if let pages = spread.resampledPages, let sources = spread.decodedSources,
           !readerView.canDisplayResampled(pages, sources: sources, printAppearanceTag: printAppearanceTag) { return }
        if let session, !ownsInteractiveCurlDestination(session) { return }

        // 一回消費フラグ(めくり向き・合本到達方向・先頭強制)は、連打・競合を
        // 弾く supersession ガードを通過した「勝ち残る表示」でだけ消費する。
        // ガードより前で消費すると、await 中に後発の表示が displayGeneration を
        // 進めた場合に本 pass は上の guard で return して意味を失い、勝ち残る
        // pass には nil が渡る(合本の後退到達が末尾でなく先頭で開く等の取り
        // こぼし)。代理ページ以外へ着地しても必ずここで消費・クリアするため、
        // 残留が後の自動入場を汚染することはない
        let turnForward = pendingTurnForward
        pendingTurnForward = nil
        let arrival = collectionNavigation.takeArrival()
        let collectionArrival = arrival.forward
        let collectionArrivalAtFirst = arrival.atFirst

        // コレクション(合本)内のリフロー EPUB 代理ページ: 表示せず EPUB
        // モードへ切り替える(前進到達は先頭/復元、後退到達は末尾から。
        // 代理ページは常に単独スプレッドなので素通りしない)。
        // 恒久に開けない本(FXL/DRM)は自動入場せず静的な表紙として表示する
        // (CollectionNavigationState)。一過性失敗は「今回だけ」表紙にして、
        // 次回の意図的な着地で再入場を試みる
        if let (entryIndex, epubURL) = spread.indices.lazy.compactMap({ index in
            book.entries.indices.contains(index)
                ? book.entries[index].reflowEPUBURL.map { (index, $0) } : nil
        }).first, !collectionNavigation.hasPermanentFailure(for: epubURL) {
            // 一過性失敗直後の再着地は「今回だけ」代理表紙として通常描画へ流す
            // (消費式)。マーカーを消費したら、return せず下の通常描画で
            // 表紙を出す。恒久ブラックリスト(FXL/DRM)と違い消費後の再着地では
            // また入場を試みる。消費は必ず「入場判断の直前」で(位置がずれると
            // ループ再発)
            if !collectionNavigation.consumeTransientFailure(for: epubURL) {
                setResampleIndicator(false)  // この表示は Web ビューが担う(消し忘れ防止)
                cancelPreresampling()
                enterCollectionReflowEPUB(url: epubURL, entryIndex: entryIndex,
                                          forward: collectionArrival ?? turnForward ?? true,
                                          atFirst: collectionArrivalAtFirst,
                                          fromSlideshow: slideshowTimer != nil)
                return
            }
        }

        if spread.indices.isEmpty {
            preresampleJobs.cancelAll()
            // ページのない本: 理由をウインドウ中央に表示する
            // (旧 empty.png 方式 §4.17 を多言語メッセージに置換)
            readerView.setPages([], readsFromLeft: book.readMode.readsFromLeft, keyPrefix: book.renderKey,
                                printAppearanceTag: book.printAppearanceTag)
            let reason = lockedBookReason
                ?? String(localized: "This book contains no displayable images.")
            showBookStatusMessage(reason)
            updatePageIndicators(spread: spread)
            // サブフォルダに画像があるならヒントを添える(走査があるので非同期。
            // 走査はそのボリュームのプローブキューで: 死んだマウントで協調スレッドを
            // 塞がない 設計書 §7.3)
            if lockedBookReason == nil, !settings.readSubFolder,
               book.source is FolderSource {
                let url = book.source.url
                Task { [weak self, weak book] in
                    let found = await FileManagerProbe.queue(for: url).run {
                        FolderSource.subfoldersContainImages(at: url)
                    }
                    guard found, let self, let book, book === self.book,
                          book.pageCount == 0 else { return }
                    self.showBookStatusMessage(reason + "\n" + String(localized:
                        "Subfolders contain images. Turn on “Read subfolders” in Settings to include them."))
                }
            }
            return
        }
        statusLabel.isHidden = true
        failureButtons.isHidden = true
        displayedEntryIDs = Set(ids)
        // デコード先読みの深さを実ページサイズ・メモリ条件へ追従させる
        if spread.resampledPages == nil { updatePrefetchDepth(book: book, images: images) }
        // 表示対象外でも次の先読み計画に残るページは捨てない(設計書 §5)。
        // preresampleAdjacentSpread が新しい予測を確定してから計画外だけを停止する。
        // めくり効果: ページ送りで来た表示のみ。「視差効果を減らす」尊重
        let turn: ReaderView.PageTurn? = {
            guard let turnForward else { return nil }
            let animation = settings.pageTurnAnimation
            guard animation != .none,
                  !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            else { return nil }
            return ReaderView.PageTurn(animation: animation, forward: turnForward)
        }()
        if let session, let oldContent = session.oldContent {
            readerView.pendingInteractiveCurl = (oldContent, session.forward)
        }
        readerView.setPages(images, ids: ids,
                            readsFromLeft: book.readMode.readsFromLeft,
                            keyPrefix: renderKey,
                            printAppearanceTag: printAppearanceTag,
                            preResampled: preResampled,
                            preparedDisplayImages: preparedDisplayImages,
                            decodedSources: spread.decodedSources,
                            originalLoader: { [weak book] position in
                                // 網点処理の設定が変わった後は、この見開きの名前空間へ別の印の画素を渡さない(設計書 §5)
                                guard let book, book.renderKey == renderKey,
                                      spread.indices.indices.contains(position) else { return nil }
                                let index = spread.indices[position]
                                guard book.entries.indices.contains(index), book.entries[index].id == ids[position] else { return nil }
                                let image = await PageRequestIntent.$isDisplay.withValue(true) { await book.image(at: index) }
                                return book.renderKey == renderKey ? image : nil
                            },
                            landAtEnd: landAtEnd,
                            turn: turn)
        if spread.resampledPages != nil { updatePrefetchDepth(book: book, images: readerView.images) }
        // スマートズーム直後の再デコード(キャップ上昇)では setPages が
        // スクロールを先頭へ戻すため、同一スプレッドに限りアンカーを再適用する
        if let pending = pendingScrollAnchor {
            pendingScrollAnchor = nil
            if book.currentIndex == pending.index {
                readerView.scroll(toAnchorRatio: pending.ratio)
            }
        }
        // 連続ピンチズーム確定の再デコード: 倍率とアンカーを復元する
        // (setPages が zoomScale=1 に落とすため。同一スプレッドのみ)
        if let pending = pendingZoom {
            pendingZoom = nil
            if book.currentIndex == pending.index {
                readerView.restoreZoom(scale: pending.scale, anchorRatio: pending.ratio)
            }
        }
        readerView.window?.makeFirstResponder(readerView)
        updatePageIndicators(spread: spread)
        if readerView.isLoupeEnabled {
            requestLoupeHighResolution()
        }
        maybePrepareNextBook()
        startAnimationsIfNeeded(spread: spread)
        // サムネイル表示中は本の変化に追従する(%ジャンプ・しおり移動のほか、
        // ソート変更等でエントリ列が変わった場合は一覧を組み直す)
        lastSpreadIndices = spread.indices
        if isThumbnailOverlayVisible {
            if let active = activeCollectionOverlay {
                if active.matches(book: book) {
                    // 展開一覧: エントリ列が合本と異なるため follow に渡さない
                    // (渡すと未展開へ巻き戻り、残った plan ベースの onJump が
                    // 誤ジャンプする)。セルへ写像して強調・画面追従だけ更新
                    thumbnailOverlayModel.focus(
                        currentIndex: active.plan.overlayIndex(
                            forBookPage: book.currentIndex),
                        displayedIndices: spread.indices.map {
                            active.plan.overlayIndex(forBookPage: $0)
                        })
                } else {
                    // 並び替え等でエントリ列が変わった: onJump ごと組み直し、
                    // 展開も再スケジュールする
                    presentThumbnailOverlay(for: book)
                }
            } else {
                thumbnailOverlayModel.follow(book: book,
                                             displayedIndices: spread.indices)
            }
        }
        preresampleAdjacentSpread()
        scheduleDecodedOriginalRetention()
    }

    /// 完成画像をそのまま表示できる条件。Book は中身を見ず、前回と等しいかだけを比べる(設計書 §5)。
    private struct ResampledDisplayContext: Hashable {
        let viewSize: CGSize
        let backingScale: CGFloat
        let fitMode: ReaderFitMode
        let singleSetting: Int
        let spreadLayoutRevision: Int
        /// 網点処理の印を含む
        let processing: ImageProcessingSettings
        let colorIdentity: String
    }

    /// 設計書 §5: サイズ・配置・色・品質が変わると、復号先読みの省略条件も一緒に失効させる。
    private func updateResampledDisplayContext(book: Book) {
        let context = readerView.allowsResampledDisplay
            ? ResampledDisplayContext(
                viewSize: readerView.bounds.size,
                backingScale: readerView.window?.backingScaleFactor ?? 2,
                fitMode: readerView.fitMode,
                singleSetting: readerView.singleSetting,
                spreadLayoutRevision: book.spreadLayoutRevision,
                processing: readerView.imageProcessingSettings(printAppearanceTag: book.printAppearanceTag),
                colorIdentity: readerView.displayColorTarget.identity)
            : nil
        book.updateResampledDisplayContext(context)
    }

    private func cachedDisplayPages(book: Book, indices: [Int], sources: [DecodedPageInfo]) async -> [ResampledPage]? {
        guard readerView.allowsResampledDisplay, indices.count == sources.count,
              let sizes = readerView.predictedResampleSizes(for: sources.map(\.size)) else { return nil }
        // 照会のキーと処理条件は同じ Book の状態(網点処理の印)から作る(設計書 §5)
        let processing = readerView.imageProcessingSettings(printAppearanceTag: book.printAppearanceTag)
        let target = readerView.displayColorTarget
        let ids = indices.map { book.entries[$0].id }
        let keys = ids.map { book.pageKey(forEntryID: $0) }
        var pages: [ResampledPage] = []
        for position in indices.indices {
            guard !Task.isCancelled, let image = await ImageResampler.shared.cached(
                source: sources[position], to: sizes[position], cacheKey: keys[position],
                upscaleWithMetalFX: processing.interpolation == .high,
                noiseReduction: processing.noiseReduction, displayTarget: target) else { return nil }
            pages.append(ResampledPage(size: sizes[position], image: image, processing: processing, colorTarget: target))
        }
        return readerView.canDisplayResampled(pages, sources: sources,
                                              printAppearanceTag: processing.printAppearanceTag) ? pages : nil
    }

    /// 設計書 §5、§7.3: 常駐索引を同期照会して ImageResampler の LRU を温めずに不要入力を解放する。
    private func scheduleDecodedOriginalRetention() {
        guard let book, readerView.allowsResampledDisplay else { return }
        updateResampledDisplayContext(book: book)
        let candidates = book.decodedRetentionCandidates()
        guard !candidates.isEmpty else { return }
        let processing = readerView.imageProcessingSettings(printAppearanceTag: book.printAppearanceTag)
        let target = readerView.displayColorTarget
        let shown = Set(displayedEntryIDs.map { book.pageKey(forEntryID: $0) })
        let protected = shown.union(preresampleJobs.protectedPageKeys)
        for candidate in candidates {
            guard candidate.indices.count == candidate.sources.count,
                  candidate.sources.allSatisfy({ !$0.preservesHDR }),
                  let sizes = readerView.predictedResampleSizes(for: candidate.sources.map(\.size)),
                  sizes.count == candidate.indices.count else { continue }
            let allReady = candidate.indices.indices.allSatisfy { position in
                let index = candidate.indices[position]
                guard book.entries.indices.contains(index) else { return false }
                let id = book.entries[index].id
                guard let key = ImageResampler.cacheIdentity(
                    source: candidate.sources[position], to: sizes[position],
                    cacheKey: book.pageKey(forEntryID: id),
                    processing: processing, displayTarget: target
                ) else { return false }
                return ImageResampler.shared.cacheResidency.contains(key)
            }
            guard allReady else { continue }
            book.evictDecodedOriginalsUsingResidency(
                candidate: candidate, sizes: sizes, processing: processing,
                colorTarget: target, protectedPageKeys: protected)
        }
    }

    /// 本・窓・表示先の失効では、計画と所有するページ処理の両方を止める(設計書 §5、§7.3)。
    @discardableResult
    private func cancelPreresampling() -> Task<Void, Never> {
        preresampleRun += 1
        preresampleTask?.cancel()
        preresampleTask = nil
        return preresampleJobs.cancelAllAndDrain()
    }

    /// 事前リサンプル 1 ページの処理条件。同じページでもこれが変わったら、進行中の処理をやり直す(設計書 §5)。
    private struct PreresampleConfiguration: Hashable {
        let sourceWidth: Int
        let sourceHeight: Int
        let targetSize: CGSize
        let useMetalFX: Bool
        let noiseReduction: NoiseReductionLevel
        let isEncrypted: Bool
        let colorIdentity: String
        /// 切っているときは空
        let printAppearanceTag: String
    }

    /// 進行方向の隣のスプレッド列を表示ピクセルサイズへ事前リサンプルして
    /// ImageResampler の LRU に載せる(設計書 §5 描画品質)。めくった直後の
    /// 最初の描画から等倍のシャープな画像になる(従来は一瞬 CALayer の
    /// trilinear 表示 → リサンプル完成後に差し替えだった)。
    /// 先へ進む量はメモリ予算(PreresamplePolicy: 1 ページの表示サイズ ×
    /// 枚数が物理メモリの 1/8・最大 4GB に収まる数。ページ数上限 64 は
    /// 小さすぎるページでの保険)まで。ML 品質は 1 ページ数秒かかるため次の
    /// 2 見開き、省エネ時・非前面時は次の見開きだけ、ウインドウが見えていなければ
    /// 行わない(設計書 §5)。近いスプレッドから順に行い、現スプレッドのリサンプル
    /// (scheduleHighQualityResample)と GPU を奪い合わないよう少し遅らせて
    /// 始め、表示が先へ進んでいたら計画を差し替える
    private func preresampleAdjacentSpread() {
        let settings = ReaderSettingsSnapshot.Display(self.settings)
        guard let book, book.pageCount > 0 else { return }
        let forward = book.lastMoveForward
        let generation = displayGeneration
        // 計画の差し替えはページ処理を取り消さない。新予測の確定後に不要分を外す(設計書 §5)。
        preresampleRun += 1
        let run = preresampleRun
        preresampleTask?.cancel()
        let mode = currentPreresampleMode(for: book)
        lastPreresampleMode = mode
        guard mode != .paused else {
            preresampleJobs.cancelAll()
            return
        }
        let conserveEnergy = mode == .conserving
        let colorTarget = readerView.displayColorTarget
        let reduction = settings.noiseReductionLevel
        let usesML = reduction.usesMachineLearning
        // 計画の画像とキーは計画を立てたときの網点処理の印で組にする。読み込みのたびに照合し、
        // 設定が変わっていたら計画をやめる(次の refreshDisplay が立て直す。設計書 §5)
        let renderKey = book.renderKey
        let printAppearanceTag = book.printAppearanceTag
        preresampleTask = preresampleJobs.startPlan { [weak self, weak book] in
            guard let self, let book, !Task.isCancelled,
                  generation == self.displayGeneration, run == self.preresampleRun,
                  book === self.book, book.renderKey == renderKey else { return }
            @MainActor func stillCurrent() -> Bool {
                !Task.isCancelled && generation == self.displayGeneration
                    && run == self.preresampleRun && book === self.book
            }
            let maxPages = PreresamplePolicy.pageLimit(usesML: usesML, conserveEnergy: conserveEnergy)
            let predicted = await book.predictedAdjacentSpreads(forward: forward, maxPages: maxPages)
            let spreads = PreresamplePolicy.spreadsToProcess(
                predicted, usesML: usesML, conserveEnergy: conserveEnergy)
            guard stillCurrent() else { return }
            @MainActor func retainPlannedJobs(pageLimit: Int) {
                var remaining = pageLimit
                let planned = spreads.prefix { spread in
                    guard spread.count <= remaining else { return false }
                    remaining -= spread.count
                    return true
                }
                let entries = Set(planned.flatMap { $0 }.map { book.entries[$0].id })
                    .union(self.displayedEntryIDs)
                self.preresampleJobs.replacePlan(Set(entries.map { Book.pageKey(renderKey: renderKey, entryID: $0) }))
            }
            // 待機前に計画外を停止し、残るページは同じ処理へ合流できるよう保持する(設計書 §5)。
            retainPlannedJobs(pageLimit: maxPages)
            self.scheduleDecodedOriginalRetention()
            guard !spreads.isEmpty else { return }
            defer {
                if run == self.preresampleRun {
                    self.preresampleJobs.replacePlan(Set(self.displayedEntryIDs.map {
                        Book.pageKey(renderKey: renderKey, entryID: $0)
                    }))
                    self.scheduleDecodedOriginalRetention()
                }
            }
            try? await Task.sleep(for: .milliseconds(250))
            // 表示優先は SRJobQueue が保証する。新しい先読みの開始だけを遅らせる(設計書 §5)。
            while self.readerViewForInput.isResamplingDisplayedPages, !Task.isCancelled {
                await self.readerViewForInput.waitForDisplayedResampleIdle()
            }
            guard stillCurrent() else { return }
            // 先読み処理中の薄い進行表示(タスク終了時に必ず対で消す)
            self.setPrefetchIndicator(true)
            defer { self.setPrefetchIndicator(false) }
            let useMetalFX = ReaderSettingsSnapshot.Display(self.settings).interpolation == .high
            // ページ数の予算は最初のスプレッドの表示サイズが判明した時点で確定する
            var pageLimit = maxPages
            var limitComputed = false
            var resampledPages = 0
            // 計画枚数(残数表示用)。予算確定前は maxPages 内での見込み
            let plannedPages = min(spreads.reduce(0) { $0 + $1.count },
                                   maxPages)
            self.notePrefetchPlan(planned: plannedPages)
            for indices in spreads {
                // 設計書 §5: 戻り読みの先行リサンプルも完成画像を照会し、解放済み入力を埋め直さない。
                if book.hasMissingOriginal(at: indices), let sources = book.decodedSources(at: indices),
                   await self.cachedDisplayPages(book: book, indices: indices, sources: sources) != nil {
                    guard stillCurrent() else { return }
                    book.noteResampleLayout(indices)
                    resampledPages += indices.count
                    self.notePrefetchProgress(done: resampledPages)
                    continue
                }
                var images: [CGImage] = []
                for index in indices {
                    // 先読み済みならキャッシュ命中、未了なら進行中のデコードに
                    // 合流。HDR(>8bit)ページは通常表示側もリサンプルしないので
                    // 対象外(以降はさらに遠いページなので打ち切ってよい)
                    // 先読みと同じく、開始予定のスプールより先に solid の主展開へ進ませない(CV4-1)。
                    let loaded = await PageRequestIntent.$isPrefetch.withValue(true) {
                        await book.image(at: index)
                    }
                    // 待つ間に網点処理の設定が変わっていたら、この画像を計画のキーで処理しない(設計書 §5)
                    guard book.renderKey == renderKey, let image = loaded,
                          image.bitsPerComponent <= 8 else { return }
                    images.append(image)
                }
                // デコード待ちの間に表示が進んでいたら残りを破棄する
                // (次の refreshDisplay が改めて予約する)
                guard stillCurrent() else { return }
                let sizes = images.map { CGSize(width: $0.width, height: $0.height) }
                guard let targets = self.readerViewForInput.predictedResampleSizes(
                    for: sizes) else { return }
                book.noteResampleLayout(indices)
                if !limitComputed, let first = targets.first {
                    let bytesPerPage = Int(first.width) * Int(first.height) * 4
                    pageLimit = PreresamplePolicy.pageBudget(
                        bytesPerPage: bytesPerPage,
                        physicalMemory: ProcessInfo.processInfo.physicalMemory,
                        usesML: usesML, conserveEnergy: conserveEnergy,
                        memoryPressure: MemoryPressureMonitor.shared.memoryPressureLevel)
                    limitComputed = true
                    retainPlannedJobs(pageLimit: pageLimit)
                    // 予算確定で計画枚数を精緻化(残数表示に反映)
                    self.notePrefetchPlan(
                        planned: min(spreads.reduce(0) { $0 + $1.count }, pageLimit))
                }
                guard resampledPages + indices.count <= pageLimit else { return }
                for (position, image) in images.enumerated() {
                    // 旧計画は新たなページを始めず、進行中の仕事だけ次の計画へ渡す(設計書 §5)。
                    guard !Task.isCancelled,
                          generation == self.displayGeneration,
                          run == self.preresampleRun else { return }
                    let index = indices[position]
                    guard book.entries.indices.contains(index) else { continue }
                    // ページの所有者を計画から分離し、再計画の取消しで SR を失わない(設計書 §5)。
                    let entryID = book.entries[index].id
                    let key = Book.pageKey(renderKey: renderKey, entryID: entryID)
                    let target = targets[position]
                    let encrypted = self.currentBookIsEncrypted
                    // 網点処理の印も処理の同一性に入れる
                    let configuration = PreresampleConfiguration(
                        sourceWidth: image.width, sourceHeight: image.height, targetSize: target,
                        useMetalFX: useMetalFX, noiseReduction: reduction, isEncrypted: encrypted,
                        colorIdentity: colorTarget.identity, printAppearanceTag: printAppearanceTag)
                    await self.preresampleJobs.run(key: key, entryID: entryID, configuration: configuration) {
                        _ = await ImageResampler.shared.resample(
                            image, to: target, cacheKey: key, upscaleWithMetalFX: useMetalFX,
                            noiseReduction: reduction, superResEncrypted: encrypted,
                            displayTarget: colorTarget, priority: .prefetch)
                    }
                    guard !Task.isCancelled, run == self.preresampleRun else { return }
                    resampledPages += 1
                    self.notePrefetchProgress(done: resampledPages)  // 残数表示に反映
                }
                guard resampledPages < pageLimit else { return }
            }
        }
    }

    /// アニメーション画像(GIF/WebP 等)の再生(設定でオフ可。設計書 §5)
    private func startAnimationsIfNeeded(spread: Book.Spread) {
        guard settings.playAnimatedImages, let book else { return }
        for (position, index) in spread.indices.enumerated() {
            guard book.entries.indices.contains(index) else { continue }
            let entry = book.entries[index]
            // 一度「静止画」と判定したページは再判定しない(PNG が大半の本で
            // 表示のたびに生データを読み直す無駄の防止)
            guard !book.probedStaticAnimationIDs.contains(entry.id) else { continue }
            let ext = (entry.name as NSString).pathExtension.lowercased()
            guard AnimatedImage.candidateExtensions.contains(ext) else { continue }
            // デコード(最大 120 フレーム)はメインアクターの外で行う。
            // 解像度はページレイヤの実ピクセルに合わせる(全フレーム常駐のため、
            // 一律 2048px より大幅に省メモリ)
            let source = book.source
            let frameCap: Int? = readerViewForInput.pageFramePixelSize(at: position)
                .map { Int(max($0.width, $0.height).rounded(.up)) }
                .flatMap { $0 > 0 ? $0 : nil }
            // 実効キャップ(AnimatedImage 側の上限 2048 を反映)を記録し、
            // ウインドウ拡大時の再デコード要否判定(下記)に使う
            loadedAnimationFrameCaps[entry.id] = min(frameCap ?? 2048, 2048)
            let taskID = UUID()
            animationTasks[taskID] = Task.detached(priority: .userInitiated) { [weak self, weak book] in
                let data = Task.isCancelled ? nil : await source.imageData(for: entry)
                let animation = data.flatMap {
                    Task.isCancelled ? nil : AnimatedImage.load(from: $0, maxPixelSize: frameCap)
                }
                await MainActor.run {
                    self?.animationTasks[taskID] = nil
                    guard !Task.isCancelled, data != nil, let self, let book, book === self.book else { return }
                    guard let animation else {
                        book.probedStaticAnimationIDs.insert(entry.id)
                        return
                    }
                    self.readerViewForInput.applyAnimation(
                        frames: animation.frames, delays: animation.delays,
                        forPageAt: position, id: entry.id)
                }
            }
        }
    }

    /// ウインドウ拡大でアニメページの表示枠が読み込み時キャップを超えたら
    /// 再デコードする。表示キャップのバケット(1024 刻み・最低 2048)が
    /// 変わらないリサイズでは refreshDisplay が走らないため、ここで補う
    func restartAnimationsIfFrameGrew() {
        let settings = ReaderSettingsSnapshot.Display(self.settings)
        guard settings.playAnimatedImages, let book else { return }
        for (position, index) in lastSpreadIndices.enumerated() {
            guard book.entries.indices.contains(index) else { continue }
            let id = book.entries[index].id
            guard let loaded = loadedAnimationFrameCaps[id], loaded < 2048,
                  let size = readerViewForInput.pageFramePixelSize(at: position)
            else { continue }
            let needed = min(Int(max(size.width, size.height).rounded(.up)), 2048)
            // 1.25 倍以上の拡大でだけ再デコード(微小リサイズの連発を防ぐ)
            if needed > loaded + loaded / 4 {
                startAnimationsIfNeeded(
                    spread: .init(indices: lastSpreadIndices, images: [], renderKey: book.renderKey))
                return
            }
        }
    }

    /// 吹き出しを閉じ、待機中の要求を捨てる。進行中の 1 本は結果だけがキーの照合で捨てられる。
    private func resetPageBarBubble() {
        pageBarBubble.isHidden = true
        bubbleHoverKey = nil
        bubbleThumbnailPending = nil
    }

    /// ページバーホバー: ページ番号+サムネイルの吹き出し(仕様書 §3.4)
    private func handlePageBarHover(_ info: (x: CGFloat, fraction: Double)?) {
        guard let info, let contentView = window?.contentView else {
            resetPageBarBubble()
            return
        }
        if isEPUBMode {
            handleEPUBPageBarHover(info, contentView: contentView)
            return
        }
        guard let book, book.pageCount > 0 else {
            resetPageBarBubble()
            return
        }
        // 合本の全体マップがあるときは吹き出しも全体基準に揃える
        // (バーの進捗・クリック着地と同じ式。ずれるとプレビューと違う場所へ飛ぶ)
        let map = activeCollectionPageMap()
        let globalPage: Int
        let totalLabel: Int
        var thumbnailRequest: (() async -> CGImage?)?
        let imageThumbnail: (Int) -> (() async -> CGImage?)? = { index in
            guard book.entries.indices.contains(index) else { return nil }
            let entry = book.entries[index]
            let source = book.source
            let bookKey = book.cacheKey
            return {
                // ホバー中のプレビューは対話的要求 → 生成ゲートの優先レーンへ
                await ThumbnailCache.shared.thumbnail(
                    for: entry, in: source, bookKey: bookKey, urgent: true)
            }
        }
        if let map {
            globalPage = Int((min(max(info.fraction, 0), 1)
                * Double(max(1, map.total - 1))).rounded())
            totalLabel = map.total
            switch map.target(forGlobalPage: globalPage) {
            case .bookPage(let bookIndex):
                thumbnailRequest = imageThumbnail(bookIndex)
            case .epubPage(let url, _, let spineIndex, let pageInItem, _):
                // EPUB 区間は該当画面の実プレビュー(代理表紙ではなく)
                thumbnailRequest = atlasThumbnailRequest(
                    url: url, spineIndex: spineIndex, pageInItem: pageInItem,
                    source: book.source, contentView: contentView)
            }
        } else {
            globalPage = min(book.pageCount - 1,
                             max(0, Int(info.fraction * Double(book.pageCount))))
            totalLabel = book.pageCount
            thumbnailRequest = imageThumbnail(globalPage)
        }
        if let request = thumbnailRequest {
            thumbnailRequest = { [weak self, weak book] in
                let image = await request()
                // 本の切替を跨いだ配達を防ぐ(キーは本をまたいで重複し得る)
                guard let book else { return nil }
                return self?.book === book ? image : nil
            }
        }
        presentPageBarBubble(hoverX: info.x, label: "\(globalPage + 1)/\(totalLabel)",
                             key: .imageBookPage(globalPage), contentView: contentView,
                             request: thumbnailRequest)
    }

    /// リーダーで開いていない EPUB の画面プレビュー。版面と配色はホバー時点で確定し、
    /// 全体マップの census と同一メトリクスで整合させる
    private func atlasThumbnailRequest(url: URL, spineIndex: Int, pageInItem: Int,
                                       source: any BookSource,
                                       contentView: NSView) -> () async -> CGImage? {
        let metrics = EPUBScreenMetrics(
            viewportSize: contentView.bounds.size,
            settings: plannedEPUBSettings())
        let isDark = isDarkWindowAppearance
        return {
            // 対象本の spread 派生はアトラス内で行うため基底値を渡す
            let preparsed = await source
                .preparsedReflowPublication(for: url)
            return await EPUBAtlasStore.shared.thumbnail(
                for: url, spineIndex: spineIndex,
                pageInItem: pageInItem, metrics: metrics,
                isDark: isDark, maxPixelSize: 296, preparsed: preparsed)
        }
    }

    /// 吹き出しの表示(画像本/EPUB 共用)。位置と番号は毎回合わせ、サムネイルは指す先が変わったときだけ取り直す
    private func presentPageBarBubble(hoverX: CGFloat, label: String, key: BubbleHoverKey,
                                      contentView: NSView, request: (() async -> CGImage?)?) {
        let showsThumbnail = settings.pageBarShowThumbnail && request != nil
        layoutPageBarBubble(hoverX: hoverX, label: label,
                            showsThumbnail: showsThumbnail,
                            contentView: contentView)
        guard key != bubbleHoverKey else { return }
        bubbleHoverKey = key
        bubbleImageView.image = nil
        guard showsThumbnail, let request else { return }
        requestBubbleThumbnail(hoverKey: key, request: request)
    }

    /// バブルの寸法・位置・番号の共通レイアウト(画像本/EPUB 共用)。
    /// サムネイル無しのときは番号だけの小さなバブルにする(§6.1 PageBarShowThumbnail)
    private func layoutPageBarBubble(hoverX: CGFloat, label: String,
                                     showsThumbnail: Bool, contentView: NSView) {
        bubbleImageView.isHidden = !showsThumbnail
        pageBarBubble.setFrameSize(showsThumbnail
            ? NSSize(width: 148, height: 190) : NSSize(width: 96, height: 30))
        bubbleLabel.frame = NSRect(x: 0, y: 6, width: pageBarBubble.frame.width,
                                   height: 18)
        let barFrame = pageBar.frame
        var x = barFrame.minX + hoverX - pageBarBubble.frame.width / 2
        x = min(max(8, x), contentView.bounds.width - pageBarBubble.frame.width - 8)
        // バーが画面下半分なら上側へ出す(下配置設定への対応)
        let bubbleY = barFrame.midY < contentView.bounds.midY
            ? barFrame.maxY + 6
            : barFrame.minY - pageBarBubble.frame.height - 6
        pageBarBubble.setFrameOrigin(NSPoint(x: x, y: bubbleY))
        bubbleLabel.stringValue = label
        pageBarBubble.isHidden = false
    }

    /// ホバーサムネイルの要求(画像本/EPUB 共用)。最新の要求だけを残し、
    /// 完了時に待機分があれば 1 本だけ流す。EPUB の画面レンダラは FIFO 直列で
    /// キャンセル不能のため、要求側で本数を絞らないとスクラブで放棄ジョブが
    /// 積もり、最後のプレビューが全排出後まで届かない(レビュー指摘)
    func requestBubbleThumbnail(hoverKey: BubbleHoverKey,
                                request: @escaping () async -> CGImage?) {
        bubbleThumbnailPending = (hoverKey, request)
        pumpBubbleThumbnail()
    }

    private func pumpBubbleThumbnail() {
        guard bubbleThumbnailTask == nil,
              let pending = bubbleThumbnailPending else { return }
        bubbleThumbnailPending = nil
        let id = UUID()
        let task = Task { [weak self] in
            let image = await pending.request()
            // 取消し済みの旧本が、新しい本のプレビュー待機を解除しないよう同一性を照合する(設計書 §7.3)。
            guard let self, self.bubbleThumbnailTask?.id == id, !Task.isCancelled else { return }
            self.bubbleThumbnailTask = nil
            if self.bubbleHoverKey == pending.key, let image {
                self.bubbleImageView.image = NSImage(
                    cgImage: image,
                    size: NSSize(width: image.width, height: image.height))
            }
            self.pumpBubbleThumbnail()
        }
        bubbleThumbnailTask = (id, task)
    }

    /// EPUB モードのページバーホバー。合本マップがあれば全体基準
    /// (バー進捗・クリック着地と同じ式)、単体はリーダー census の
    /// 本単位、census 未完了は進行率のみの小バブル。プレビューは
    /// 実ページ=ThumbnailCache / 同一 EPUB=画面レンダラ / 別 EPUB=アトラス
    private func handleEPUBPageBarHover(_ info: (x: CGFloat, fraction: Double),
                                        contentView: NSView) {
        guard let epubView else {
            resetPageBarBubble()
            return
        }
        let fraction = min(max(info.fraction, 0), 1)
        let label: String
        let hoverKey: BubbleHoverKey
        var thumbnailRequest: (() async -> CGImage?)?
        if let map = activeCollectionPageMap(),
           epubView.currentGlobalPageRange != nil,
           let context = epubCollectionContext {
            // 合本全体基準
            let page = Int((fraction * Double(max(1, map.total - 1))).rounded())
            label = "\(page + 1)/\(map.total)"
            hoverKey = .epubCollectionPage(page)
            switch map.target(forGlobalPage: page) {
            case .bookPage(let index):
                if context.entries.indices.contains(index) {
                    let entry = context.entries[index]
                    let source = context.source
                    // 未展開一覧と同じキー(キャッシュ共有)
                    let bookKey =
                        "col:\(context.folderURL.path)#raw\(context.entries.count)"
                    thumbnailRequest = {
                        // ホバープレビューは対話的要求 → 優先レーンへ
                        await ThumbnailCache.shared.thumbnail(
                            for: entry, in: source, bookKey: bookKey, urgent: true)
                    }
                }
            case .epubPage(let url, _, let spineIndex, let pageInItem, _):
                if url == epubBookURL {
                    thumbnailRequest = { [weak epubView] in
                        await epubView?.screenThumbnail(
                            spineIndex: spineIndex, pageInItem: pageInItem,
                            maxPixelSize: 296)
                    }
                } else {
                    thumbnailRequest = atlasThumbnailRequest(
                        url: url, spineIndex: spineIndex, pageInItem: pageInItem,
                        source: context.source, contentView: contentView)
                }
            }
        } else if let counts = epubView.pageCensus,
                  let total = epubView.censusTotalPages, total > 0 {
            // 本単位(単体 EPUB、または合本マップ未構築)
            let page = Int((fraction * Double(max(1, total - 1))).rounded())
            label = "\(page + 1)/\(total)"
            hoverKey = .epubBookPage(page)
            var spineIndex = max(0, counts.count - 1)
            var pageInItem = max(0, max(1, counts.last ?? 1) - 1)
            var cursor = page
            for (item, count) in counts.enumerated() {
                let pages = max(1, count)
                if cursor < pages {
                    spineIndex = item
                    pageInItem = cursor
                    break
                }
                cursor -= pages
            }
            let targetSpine = spineIndex
            let targetPage = pageInItem
            thumbnailRequest = { [weak epubView] in
                await epubView?.screenThumbnail(
                    spineIndex: targetSpine, pageInItem: targetPage, maxPixelSize: 296)
            }
        } else {
            // census 未完了: 進行率だけ(バー表示と同じ近似基準)
            label = "\(Int((fraction * 100).rounded()))%"
            hoverKey = .epubProgress
        }
        presentPageBarBubble(hoverX: info.x, label: label, key: hoverKey,
                             contentView: contentView, request: thumbnailRequest)
    }

    // MARK: - オープン進捗 HUD

    private func requestOpeningVolume(from source: NestedFolderSource, initialPageURL: URL?, atPage: Int?,
                                      atLastPage: Bool, generation: Int) async {
        // この時点では本がまだ無いので、保存先の鍵をここでもメインアクターの外で作る(設計書 §7.3)。
        let key = await BookHistoryKey.resolve(for: source.url.path)
        guard generation == openGeneration, !Task.isCancelled else { return }
        let saved = history.settings(forKey: key)
        let sort = saved?.sortMode ?? settings.sortMode
        let readsFromLeft = (saved?.readMode ?? settings.readMode).readsFromLeft
        var landing: NestedFolderSource.OpeningLanding = .index(0)
        if let initialPageURL { landing = .file(initialPageURL) }
        else if let atPage { landing = .index(atPage) }
        else if atLastPage { landing = .last }
        else if settings.goToLastPageMode < 2, history.savedPage(forKey: key, inRecents: true) != nil {
            let inRecents = await history.isWithinRecentLimit(key: key)
            if let saved = history.savedPage(forKey: key, inRecents: inRecents) {
                // 確認前に一方のページへ着地しない。自動復元の旧番号は先行巻の合計で解決する。
                guard settings.goToLastPageMode == 1 else { return }
                landing = saved.pagePath.map(NestedFolderSource.OpeningLanding.path) ?? .index(saved.page)
            }
        }
        guard generation == openGeneration, !Task.isCancelled else { return }
        await source.requestOpeningVolume(landing: landing, sort: sort) { [weak self] volume in
            Task { @MainActor [weak self] in
                guard let self, self.openGeneration == generation, self.openingFlowGeneration == generation else { return }
                self.pendingOpeningVolume = (volume, readsFromLeft)
                self.showOpeningVolumeIfReady()
            }
        }
    }

    private func showOpeningVolumeIfReady() {
        guard !openingProgressBox.isHidden, openingFlowGeneration == openGeneration,
              let pending = pendingOpeningVolume, let content = window?.contentView else { return }
        pendingOpeningVolume = nil
        let preview = OpeningVolumeView(volume: pending.volume, readsFromLeft: pending.readsFromLeft)
        preview.frame = content.bounds
        preview.autoresizingMask = [.width, .height]
        preview.progress.stringValue = openingProgressLabel.stringValue
        content.addSubview(preview)
        openingVolumeView = preview
        preview.start()
    }

    private func discardOpeningVolume() {
        pendingOpeningVolume = nil
        openingVolumeView?.discard()
        openingVolumeView = nil
    }

    /// オープン処理の開始を記録し、0.35 秒経っても終わらなければ HUD を出す
    /// (即終わる本でのちらつき防止)。大書庫入りフォルダの統合は全書庫の
    /// 一覧取得を伴い数十秒かかり得るため、無反応に見えるのを防ぐ
    func beginOpeningProgress(generation: Int, name: String) {
        openingFlowGeneration = generation
        openingProgressName = name
        openingProgressCounts = nil
        openingRetryName = nil
        // ドリルダウンからの引き継ぎで既に表示中なら名前だけ差し替える
        if !openingProgressBox.isHidden {
            updateOpeningProgressText()
            return
        }
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(350))
            guard let self, self.openingFlowGeneration == generation,
                  self.openingProgressBox.isHidden else { return }
            self.revealOpeningProgress()
        }
    }

    /// 統合ソースの組み立て進捗(完了書庫数/総数)を反映する
    func noteOpeningProgress(generation: Int, done: Int, total: Int) {
        guard openingFlowGeneration == generation else { return }
        openingProgressCounts = (done, total)
        if !openingProgressBox.isHidden {
            updateOpeningProgressText()
        }
    }

    func noteOpeningRetry(generation: Int, relativePath: String) {
        guard generation == openGeneration, openingFlowGeneration == generation else { return }
        openingRetryName = (relativePath as NSString).lastPathComponent
        if !openingProgressBox.isHidden { updateOpeningProgressText() }
    }

    /// オープン処理の終了(成功・失敗・ドリル前とも)。HUD を畳む
    func endOpeningProgress(generation: Int, keepingVolume: Bool = false) {
        guard openingFlowGeneration == generation else { return }
        endAnyOpeningProgress(keepingVolume: keepingVolume)
    }

    /// 世代を問わず HUD を畳む(ドリル先の消失など、引き継ぎ先のない失敗用)
    private func endAnyOpeningProgress(keepingVolume: Bool = false) {
        if !keepingVolume { discardOpeningVolume() }
        minimumRetryFeedback?.task?.cancel()
        minimumRetryFeedback = nil
        openingFlowGeneration = nil
        openingRetryName = nil
        openingProgressBox.isHidden = true
        openingProgressSpinner.stopAnimation(nil)
    }

    private func revealOpeningProgress() {
        updateOpeningProgressText()
        openingProgressBox.isHidden = false
        openingProgressSpinner.startAnimation(nil)
        showOpeningVolumeIfReady()
    }

    private func updateOpeningProgressText() {
        defer { openingVolumeView?.progress.stringValue = openingProgressLabel.stringValue }
        let name = openingProgressName
        if let counts = openingProgressCounts, counts.total > 0 {
            openingProgressLabel.stringValue = String(
                localized: "Opening “\(name)”… \(counts.done)/\(counts.total) books")
        } else {
            openingProgressLabel.stringValue = String(localized: "Opening “\(name)”…")
        }
        if let name = openingRetryName {
            openingProgressLabel.stringValue += "\n" + String(localized: "Retrying “\(name)”…")
        }
    }

    /// 検証用: HUD を固定内容で表示する(--show-opening-progress)
    func debugShowOpeningProgress(retrying: Bool = false) {
        openingFlowGeneration = -1
        openingProgressName = "サンプルシリーズ"
        openingProgressCounts = (done: 12, total: 34)
        openingRetryName = retrying ? "A-017.zip" : nil
        revealOpeningProgress()
    }

    // 検証用: --then 発火前に表示が整定したか(cooViewer-n7k)
    var debugDisplaySettled: Bool {
        if isEPUBMode {
            return epubSession?.contentLoaded == true && epubSession?.search.task == nil
                && epubSession?.search.landingTask == nil && epubSession?.search.pendingLanding == nil
        }
        guard let book else { return false }
        let i = book.currentIndex
        // 代理ページは決してスプレッド化されない(Book.swift の isSmallFromIndex が
        // 強制 isSmall=false)ため currentIndex 単独判定で refreshDisplay の
        // spread.indices 走査と等価。
        if book.entries.indices.contains(i),
           let url = book.entries[i].reflowEPUBURL,
           !collectionNavigation.hasPermanentFailure(for: url) {
            return false  // 代理ページに着地→自動入場待ち
        }
        return true
    }

    func debugAwaitDisplaySettled(timeout: Duration = .seconds(12)) async {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        while !debugDisplaySettled, clock.now < deadline {
            try? await Task.sleep(for: .milliseconds(50))
        }
    }

    /// 開けなかった本の理由と操作を畳み、ページ番号とページバーの表示へ戻す。
    private func clearBookStatusMessage() {
        lockedBookReason = nil
        statusLabel.isHidden = true
        failureButtons.isHidden = true
        updateIndicatorVisibility()
    }

    /// ページのない本(空/開けなかった)の理由と操作案内を中央に表示する
    func showBookStatusMessage(_ reason: String) {
        let text = reason + "\n" + String(localized: "Turn the page or use Next Book to continue.")
        let hasBullets = failedOpen.map {
            book === $0.placeholder && !$0.bookWasMissing && !$0.failure.volumeUnavailable
                && !$0.failure.failures.isEmpty
        } ?? false
        // 幅は最長行に合わせて中央へ寄せ、箇条書きだけを一つの左揃えの列として読む(設計書 §7.4)。
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = hasBullets ? .left : .center
        // 箇条書きのない案内は中央で読み終えるため、ボタンもその中央へ揃える(設計書 §7.4)。
        if hasBullets {
            failureButtonsCenterConstraint?.isActive = false
            failureButtonsLeadingConstraint?.isActive = true
        } else {
            failureButtonsLeadingConstraint?.isActive = false
            failureButtonsCenterConstraint?.isActive = true
        }
        statusLabel.alignment = paragraph.alignment
        statusLabel.attributedStringValue = NSAttributedString(string: text, attributes: [
            .paragraphStyle: paragraph, .font: NSFont.systemFont(ofSize: 14), .foregroundColor: NSColor.white])
        statusLabel.isHidden = failedOpenRetryGeneration != nil
        failureButtons.isHidden = failedOpen == nil || failedOpenRetryGeneration != nil
        pageLabel.isHidden = true
        pageBar.isHidden = true
    }

    private func updatePageIndicators(spread: Book.Spread) {
        updatePageIndicators(indices: spread.indices)
    }

    func updatePageIndicators(indices: [Int]) {
        guard let book, book.pageCount > 0 else {
            pageLabel.stringValue = ""
            pageBar.progress = 0
            return
        }
        // 合本に展開マップがあれば「全体ページ」基準(EPUB を census
        // ページ数で数える。書庫内 zip と同じ §3.4 の意味論)。
        // 無ければ従来どおり合本ページ基準(census が揃うまでの繋ぎ)
        ensureCollectionPageMap()
        let map = activeCollectionPageMap()
        let pageNumber: (Int) -> Int = { index in
            map.map { $0.globalStart(forEntry: index) + 1 } ?? (index + 1)
        }
        let totalPages = map?.total ?? book.pageCount
        let shown = indices.map { String(pageNumber($0)) }
        let numbers = shown.count == 2 ? "\(shown[0])-\(shown[1])" : (shown.first ?? "-")
        // 旧実装のページ番号表示は「#N-M/総数 (ファイル名 / ファイル名)」と
        // 表示中のファイル名を併記していた(仕様書 §3.4)。読み順に並べる
        let relativePaths = settings.showRelativePaths
        let names = indices.compactMap { index in
            book.entries.indices.contains(index)
                ? book.entries[index].displayTitle(relativePath: relativePaths) : nil
        }.joined(separator: " / ")
        pageLabel.stringValue = names.isEmpty
            ? " \(numbers)/\(totalPages)\(book.incompleteSuffix) "
            : " \(numbers)/\(totalPages) (\(names))\(book.incompleteSuffix) "
        let lastShown = pageNumber(indices.last ?? 0)
        pageBar.progress = Double(lastShown) / Double(totalPages)
        pageBar.readsFromLeft = book.readMode.readsFromLeft
    }

    // MARK: - ナビゲーション

    private func showNext() {
        guard let book else { return }
        switch book.moveNext() {
        case .moved:
            pendingTurnForward = true
            Task { await refreshDisplay() }
        case .hitEnd:
            handleEndOfBook()
        case .hitStart, .superseded:
            break
        }
    }

    /// 前ページへ戻る。landAtEnd(ページ内スクロールで先頭を超えたとき)は、
    /// PrevPageMode=1 ならページ末尾から表示する(仕様書 §6.1)
    func showPrevious(landAtEnd: Bool = false) {
        guard let book else { return }
        Task { await showPrevious(in: book, landAtEnd: landAtEnd) }
    }

    /// showPrevious の本体。移動先の表示を終えてから戻る(テストは、めくり効果の層が片付く前にここで調べる)
    func showPrevious(in book: Book, landAtEnd: Bool) async {
        let result = await book.movePrevious()
        guard book === self.book else { return }
        switch result {
        case .moved:
            pendingTurnForward = false
            let landAtEnd = landAtEnd && settings.prevPageMode == 1
            let destination = book.navigationCheckpoint
            await refreshDisplay(landAtEnd: landAtEnd)
            // 着地は setPages が済ませている。その後の処理が動かした位置を末尾へ戻すためにもう一度揃えるが、
            // 読み込みを待つ間に別のページへ移っていたら、そのページには触れない
            if landAtEnd, book === self.book, book.isAtNavigationCheckpoint(destination) {
                readerView.scrollToEnd()
            }
        case .hitStart:
            handleStartOfBook()
        case .hitEnd, .superseded:
            break
        }
    }

    /// 巻末超え(仕様書 §4.3.4)
    func handleEndOfBook() {
        guard let book else { return }
        // 開けなかった本(空)はループ設定に関わらずスキップして次へ
        if book.pageCount == 0 {
            openAdjacentBook(forward: true)
            return
        }
        switch settings.loopPolicy.atEnd {
        case .wrap:
            book.goToFirst()
            // 先頭が合本内リフロー EPUB 代理なら、前方ループは「先頭巻を最初から」
            // 開く(保存位置の復元・確認ダイアログをバイパス)。EPUB 側の巻末ラップ
            // openCollectionEntry(at:0, forward:true, atFirst:true)と対称。設定なしだと
            // 巻中復元や『前回位置から?』ダイアログがループ途中で出る(cooViewer-zfl)
            collectionNavigation.arrivalForward = true
            collectionNavigation.arrivalAtFirst = true
            Task { await refreshDisplay() }
        case .openAdjacent(let openLast):
            openAdjacentBook(forward: true, openLast: openLast)
        case .stop:
            break
        }
    }

    func handleStartOfBook() {
        guard let book else { return }
        if book.pageCount == 0 {
            openAdjacentBook(forward: false)
            return
        }
        switch settings.loopPolicy.atStart {
        case .wrap:
            Task {
                // 巻頭ループで同じ合本の末尾へ戻る。末尾が代理 EPUB のとき
                // 後退到達として末尾から開く(監査 #1。設定なしだと先頭で開く)
                collectionNavigation.arrivalForward = false
                guard await book.goToLast(), book === self.book else { return }
                await refreshDisplay()
            }
        case .openAdjacent(let openLast):
            openAdjacentBook(forward: false, openLast: openLast)
        case .stop:
            break
        }
    }

    /// ジャンプ系アクション後の再表示(+Input.swift から使用)
    func refreshAfterJump() {
        Task { await refreshDisplay() }
    }

    // MARK: - メニューアクション

    /// 拡大中のページ送りは「引いてからめくる」: 先にズームを 1.0 へ戻し、
    /// フィットになってから実際の送り(=設定のめくり演出)を行う(設計書 §2.4)。
    /// 等倍・視差効果オフのときは即実行(animateZoomOut が判定)
    private func turningPage(_ body: @escaping () -> Void) {
        // めくり効果が「なし」のときは、ズームアウト演出も付けず即座に送る
        // (「効果なし」を一貫させる。setPages が zoomScale を 1 に戻す)。
        // 視差効果オフ・等倍時の即実行は animateZoomOut 側が判定する
        guard settings.pageTurnAnimation != .none else {
            body()
            return
        }
        readerView.animateZoomOut(completion: body)
    }

    @objc func nextPage(_ sender: Any?) {
        if isEPUBMode { epubGoForward(); return }
        turningPage { [weak self] in self?.showNext() }
    }
    @objc func previousPage(_ sender: Any?) {
        if isEPUBMode { epubGoBackward(); return }
        turningPage { [weak self] in self?.showPrevious() }
    }

    @objc func halfNextPage(_ sender: Any?) {
        if isEPUBMode { epubGoForward(); return }
        turningPage { [weak self] in
            guard let self, let book = self.book else { return }
            if book.moveHalfNext() == .moved {
                self.pendingTurnForward = true
                Task { await self.refreshDisplay() }
            }
        }
    }

    @objc func halfPreviousPage(_ sender: Any?) {
        if isEPUBMode { epubGoBackward(); return }
        turningPage { [weak self] in
            guard let self, let book = self.book else { return }
            if book.moveHalfPrevious() == .moved {
                self.pendingTurnForward = false
                Task { await self.refreshDisplay() }
            }
        }
    }

    @objc func goToFirstPage(_ sender: Any?) {
        if isEPUBMode { epubGoToFirst(); return }
        book?.goToFirst()
        Task { await refreshDisplay() }
    }

    @objc func goToLastPage(_ sender: Any?) {
        if isEPUBMode { epubGoToLast(); return }
        guard let book else { return }
        Task {
            guard await book.goToLast(), book === self.book else { return }
            // 最終ページが合本内リフロー EPUB 代理なら、末尾到達として末尾から
            // 開く(前進到達=先頭ではない)。handleStartOfBook の goToLast 経路や
            // openBookFlow の atLastPage 経路と対称。設定なしだと先頭/復元位置で
            // 開いてしまう(cooViewer-zfl)。代理でなければ refreshDisplay が
            // 消費するだけで無害
            collectionNavigation.arrivalForward = false
            await refreshDisplay()
        }
    }

    @objc func changeFitMode(_ sender: NSMenuItem) {
        guard let mode = ReaderFitMode(rawValue: sender.tag) else { return }
        setFitMode(mode)
    }

    /// 表示モードの唯一の変更経路(メニュー/キー巡回/設定)。ビューへ即時
    /// 反映しつつ defaults へ保存する(applySettings 側は同値なら何もしない)
    func setFitMode(_ mode: ReaderFitMode) {
        settings.fitMode = mode
        guard readerView.fitMode != mode else { return }
        readerView.fitMode = mode
        refreshDisplayIfCapRaised()
    }

    @objc func changeReadMode(_ sender: NSMenuItem) {
        guard let book, let mode = ReadMode(rawValue: sender.tag) else { return }
        book.readMode = mode
        Task { await refreshDisplay() }
    }

    @objc func cycleReadMode(_ sender: Any?) {
        guard let book else { return }
        book.readMode = book.readMode.cycled
        Task { await refreshDisplay() }
    }

    /// 補間(描画品質)の切替。ML 段階は設定ペインと同じ規則で
    /// 初回に同意を取ってから設定する(§7.5 メニューと設定の同値性)
    @objc func changeInterpolation(_ sender: NSMenuItem) {
        guard let quality = RenderQuality(rawValue: sender.tag) else { return }
        let defaults = UserDefaults.standard
        switch quality {
        case .mlDenoise:
            if !defaults.bool(forKey: "NoiseReductionMLAccepted") {
                guard confirmMLDownload(
                    title: String(localized: "Use the “Very High (ML denoise)” level?"),
                    message: String(localized:
                        "A small model (about 1.2 MB) will be downloaded on first use. This method is much heavier: displaying a page can take a few seconds.")
                ) else { return }
                defaults.set(true, forKey: "NoiseReductionMLAccepted")
            }
            settings.renderQuality = quality
            Task { await MLNoiseReducer.shared.ensureModel() }
        case .mlSuperRes:
            if !defaults.bool(forKey: "NoiseReductionSRAccepted") {
                guard confirmMLDownload(
                    title: String(localized: "Use the “Maximum (×4 ML upscale)” level?"),
                    message: String(localized:
                        "A model (about 9 MB) will be downloaded on first use. Each page is upscaled 4× by a neural network — this is the heaviest level: a page can take several seconds, and results are cached on disk.")
                ) else { return }
                defaults.set(true, forKey: "NoiseReductionSRAccepted")
            }
            settings.renderQuality = quality
            Task { await MLSuperResolver.shared.ensureModel() }
        case .none, .standard, .high:
            settings.renderQuality = quality
        }
    }

    /// ML モデルのダウンロード同意ダイアログ(メニュー経由の切替用)
    private func confirmMLDownload(title: String, message: String) -> Bool {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: String(localized: "Download and Use"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        return alert.runModal() == .alertFirstButtonReturn
    }

    /// 表紙を単ページで表示(見開きモード時のみ効果。設定と同じ defaults を共有)
    @objc func toggleCoverSingleMenu(_ sender: Any?) {
        settings.spreadCoverSingle.toggle()
    }

    @objc func toggleInterpolationMenu(_ sender: Any?) {
        settings.toggleInterpolationNone()
    }

    /// 網かけの表示(タグ 0 = スキャンのまま / 1 = 本の見え方に近づける)。設定ペインと同じ defaults を
    /// 書くだけで、表示は applySettings が新しい見開きが揃ったところで一度に差し替える(設計書 §5・§7.5)
    @objc func changeHalftoneDisplayMode(_ sender: NSMenuItem) {
        settings.halftoneDisplayEnabled = sender.tag == 1
    }

    /// 網かけの表示の強さ(タグは HalftoneDisplayStrength の値)
    @objc func changeHalftoneDisplayStrength(_ sender: NSMenuItem) {
        guard let level = PrintAppearanceLevel(rawValue: sender.tag) else { return }
        settings.halftoneDisplayStrength = level
    }

    /// ページめくり効果の切替(設定「表示」ペインと同じ defaults を共有)
    @objc func changePageTurnAnimation(_ sender: NSMenuItem) {
        guard let animation = PageTurnAnimation(rawValue: sender.tag) else { return }
        settings.pageTurnAnimation = animation
    }

    /// ルーペの切替(キー割当 l と同じ toggleLoupe。⌘L)
    @objc func toggleLoupeMenu(_ sender: Any?) {
        toggleLoupe()
    }

    /// ドラッグ中のジェスチャ方向 HUD の表示切替(設定「操作」と同じ defaults を共有)
    @objc func toggleGestureHUDMenu(_ sender: Any?) {
        settings.gestureHUDEnabled.toggle()
    }

    /// 音声メディアオーバーレイ(SMIL)の再生⇔一時停止(既定オフ。EPUB で
    /// オーバーレイを持つ項目のときだけ有効。切替式なので既定は再生していない)
    @objc func toggleMediaOverlayMenu(_ sender: Any?) {
        guard isEPUBMode else { return }
        epubView?.toggleMediaOverlayPlayback()
    }

    @objc func rotateLeft(_ sender: Any?) {
        readerView.rotation += 1  // 仕様書 §4.15: rotateLeft はインクリメント
    }

    @objc func rotateRight(_ sender: Any?) {
        readerView.rotation -= 1
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        switch menuItem.action {
        case #selector(reloadBook(_:)):
            return failedOpen.map { displaysFailedBook($0) && failedOpenRetryGeneration == nil } ?? false
        case #selector(openWithoutUnreadableVolumes(_:)):
            return canOpenWithoutUnreadableVolumes
        case #selector(showEPUBSearchMenu(_:)):
            return isEPUBMode
        case #selector(useSelectionForEPUBFindMenu(_:)):
            // cooViewer-oxr.34: 設計書 §2.4 の EPUB 選択だけを ⌘E へ渡す。
            return isEPUBMode && epubSession?.latestSelectionText != nil
        case #selector(findNextEPUBMenu(_:)), #selector(findPreviousEPUBMenu(_:)):
            return isEPUBMode && epubSession?.search.panel != nil
                && !(epubSession?.search.model?.hits.isEmpty ?? true)
        case #selector(epubGoBackMenu(_:)):
            // cooViewer-oxr.31: 通常のページ戻りとリンク履歴を混同しない。
            return isEPUBMode && (epubView?.canGoBack ?? false)
        // ---- 画像表示専用の設定項目: EPUB モードでは無効(灰色)にする。
        // かつては validate 対象外で「有効表示のまま無効果」だった
        // (cooViewer-c6s.20。回転は非表示の readerView に効いて画像モード
        // 復帰時に残る副作用まであった)
        case #selector(changeFitMode(_:)):
            menuItem.state = readerView.fitMode.rawValue == menuItem.tag ? .on : .off
            return !isEPUBMode
        case #selector(changeReadMode(_:)):
            menuItem.state = book?.readMode.rawValue == menuItem.tag ? .on : .off
            return book != nil
        case #selector(changeInterpolation(_:)):
            menuItem.state = settings.renderQuality.rawValue == menuItem.tag ? .on : .off
            return !isEPUBMode
        case #selector(toggleInterpolationMenu(_:)),
             #selector(rotateLeft(_:)), #selector(rotateRight(_:)):
            return !isEPUBMode
        // 網かけの表示はスキャン画像のページだけに効くので、リフロー EPUB では全項目を無効にする。
        // 強さは切っている間は無効(選んだ値はチェックで示したまま。設計書 §2.4)
        case #selector(changeHalftoneDisplayMode(_:)):
            menuItem.state = (settings.halftoneDisplayEnabled ? 1 : 0) == menuItem.tag ? .on : .off
            return !isEPUBMode
        case #selector(changeHalftoneDisplayStrength(_:)):
            menuItem.state = settings.halftoneDisplayStrength.rawValue == menuItem.tag ? .on : .off
            return !isEPUBMode && settings.halftoneDisplayEnabled
        case #selector(toggleCoverSingleMenu(_:)):
            menuItem.state = settings.spreadCoverSingle ? .on : .off
            return !isEPUBMode
        case #selector(toggleMediaOverlayMenu(_:)):
            // 再生中はチェック。オーバーレイを持つ EPUB 項目のときだけ有効
            menuItem.state = (epubView?.isPlayingMediaOverlay ?? false) ? .on : .off
            return isEPUBMode && (epubView?.hasMediaOverlayForCurrentItem ?? false)
        case #selector(changePageTurnAnimation(_:)):
            menuItem.state = settings.pageTurnAnimation.rawValue == menuItem.tag
                ? .on : .off
            return true  // めくり効果は EPUB でも有効(カール含む)
        case #selector(toggleLoupeMenu(_:)):
            menuItem.state = isEPUBMode
                ? ((epubLoupe?.isEnabled ?? false) ? .on : .off)
                : (readerView.isLoupeEnabled ? .on : .off)
            return (book?.pageCount ?? 0) > 0 || isEPUBMode
        case #selector(toggleGestureHUDMenu(_:)):
            menuItem.state = settings.gestureHUDEnabled ? .on : .off
            return !isEPUBMode  // EPUB ではドラッグの HUD を表示しない
        case #selector(nextPage(_:)), #selector(previousPage(_:)),
             #selector(halfNextPage(_:)), #selector(halfPreviousPage(_:)),
             #selector(goToFirstPage(_:)), #selector(goToLastPage(_:)):
            // ページ送り系は EPUB モードでも有効
            return (book?.pageCount ?? 0) > 0 || isEPUBMode
        // ---- 本(Book)前提の機能: 空の本・EPUB モードでは無効。
        // かつて default(常に有効)だった項目も guard book で無反応だったため
        // 明示的に灰色へ(しおり・スライドショー・ファイル情報等。c6s.20)
        case #selector(showThumbnailsMenu(_:)):
            // サムネイル一覧は EPUB(画面単位の一覧)でも有効
            return (book?.pageCount ?? 0) > 0 || isEPUBMode
        case #selector(toggleSlideshowMenu(_:)):
            // スライドショーは EPUB モードでも有効(§4.9。c6s.21 ⑪)
            return (book?.pageCount ?? 0) > 0 || isEPUBMode
        case #selector(goToBookmarkListItem(_:)):
            return book != nil && menuItem.representedObject is Int
        case #selector(editBookmarksMenu(_:)),
             #selector(addRemoveBookmarkMenu(_:)),
             #selector(nextBookmarkMenu(_:)), #selector(previousBookmarkMenu(_:)):
            // リフロー EPUB も専用ハンドラでしおりを扱う(仕様書 §4.7)。
            // validate だけ有効で本体が無反応だった c6s.20 の再発を避ける
            return (book?.pageCount ?? 0) > 0 || isEPUBMode
        case #selector(showFileInfoMenu(_:)):
            // cooViewer-oxr.37: 設計書 §2.4 の EPUB メタデータも情報パネルで扱う。
            return (book?.pageCount ?? 0) > 0 || isEPUBMode
        case #selector(cycleReadMode(_:)), #selector(showOtherPageInFinderMenu(_:)):
            return (book?.pageCount ?? 0) > 0
        default:
            return true
        }
    }

    // MARK: - フルスクリーンのカーソル自動非表示(仕様書 §3.3)

    func windowDidEnterFullScreen(_ notification: Notification) {
        settings.lastWindowWasFullscreen = true
        scheduleCursorHide()
        // 出入りの記録は適用する設定に含まれず、上の書込では何も組み直されない。遷移中のリサイズ通知にも頼らず、
        // 最終の寸法で表示キャップ・先読みの深さ・EPUB ルーペを合わせる(cooViewer-b4xr、設計書 §5)
        refreshDisplayIfCapRaised()
        refreshEPUBLoupeSnapshot()
    }

    func windowDidExitFullScreen(_ notification: Notification) {
        settings.lastWindowWasFullscreen = false
        cursorHideTimer.cancel()
        // 入ったときと同じく、最終の寸法で合わせ直す
        refreshDisplayIfCapRaised()
        refreshEPUBLoupeSnapshot()
    }

    func noteMouseMoved() {
        guard window?.styleMask.contains(.fullScreen) == true else { return }
        scheduleCursorHide()
    }

    private func scheduleCursorHide() {
        cursorHideTimer.restart()
    }

}

// MARK: - NSWindowDelegate

extension ReaderWindowController: NSWindowDelegate {}

// MARK: - NSMenuItemValidation

extension ReaderWindowController: NSMenuItemValidation {}

// MARK: - ReaderViewDelegate

extension ReaderWindowController: ReaderViewDelegate {
    func readerView(_ view: ReaderView, didReceiveDropped url: URL) {
        openBook(at: url)
    }

    func readerViewMouseMoved(_ view: ReaderView) {
        noteMouseMoved()
        noteMouseMovedForIndicators()
    }

    func readerView(_ view: ReaderView, handleKey event: NSEvent) -> Bool {
        handleKeyEvent(event)
    }

    func readerView(_ view: ReaderView, clickedButton button: Int,
                    modifiers: Int, leftHalf: Bool) {
        handleClick(button: button, modifiers: modifiers, leftHalf: leftHalf)
    }

    func readerView(_ view: ReaderView, gesture virtualButton: Int, modifiers: Int,
                    leftHalf: Bool) {
        handleGesture(virtualButton: virtualButton, modifiers: modifiers, leftHalf: leftHalf)
    }

    func readerView(_ view: ReaderView, dragGesture directionModifier: Int,
                    baseModifiers: Int, button: Int, leftHalf: Bool) {
        handleDragGesture(directionModifier: directionModifier, baseModifiers: baseModifiers,
                          button: button, leftHalf: leftHalf)
    }

    func readerView(_ view: ReaderView, dragTracking dx: CGFloat, dy: CGFloat,
                    button: Int, modifiers: Int, elapsed: TimeInterval) {
        handleDragTracking(dx: dx, dy: dy, button: button, modifiers: modifiers,
                           elapsed: elapsed)
    }

    func readerViewDragTrackingEnded(_ view: ReaderView) {
        handleDragTrackingEnded()
    }

    func readerViewSmartMagnify(_ view: ReaderView, at point: CGPoint) {
        handleSmartZoom(at: point)
    }

    func readerViewZoomWillBegin(_ view: ReaderView) {
        // 進行中のカール追従・保留めくりを畳む(ズームとは別系統)
        pendingTurnForward = nil
    }

    func readerViewZoomDidEnd(_ view: ReaderView, scale: CGFloat) {
        // 確定倍率に見合う解像度へ段階引き上げ(cap 上昇時のみ再デコード)。
        // 再デコードは setPages を通り zoomScale=1 に落とすため、復元予約を置く
        if scale > 1, let book {
            pendingZoom = (scale, view.currentZoomAnchorRatio, book.currentIndex)
        }
        refreshDisplayIfCapRaised()
    }

    func readerViewForceClick(_ view: ReaderView, at point: CGPoint) -> Bool {
        handleForceClick()
    }

    func readerViewForceClickEnded(_ view: ReaderView) {
        handleForceClickEnded()
    }

    func readerViewShouldDragScroll(_ view: ReaderView, button: Int, modifiers: Int) -> Bool {
        shouldDragScroll(button: button, modifiers: modifiers)
    }

    func readerView(_ view: ReaderView, scrollWheel event: NSEvent) {
        handleScrollWheel(event)
    }
}

extension ReaderWindowController {
    func showReaderNotice(_ message: String) {
        lastReaderNotice = message
        readerNoticeTask?.cancel()
        readerNotice.stringValue = "  " + message + "  "
        readerNotice.isHidden = false
        // 一覧やしおり編集からの拒否も読者に届くよう、案内を最前面へ戻す(設計書 §7.4、§2.4)。
        readerNotice.superview?.addSubview(readerNotice, positioned: .above, relativeTo: nil)
        NSAccessibility.post(element: readerNotice, notification: .announcementRequested,
            userInfo: [.announcement: message, .priority: NSAccessibilityPriorityLevel.high.rawValue])
        readerNoticeTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(3)) } catch { return }
            self?.readerNotice.isHidden = true
        }
    }

    @objc func openWithoutUnreadableVolumes(_ sender: Any?) { openPartialBook() }

    /// 同意はこの失敗画面に限り有効で、本の保存状態へ加えない(仕様書 §4.17、設計書 §7.4、§2.4)。
    @discardableResult
    func openPartialBook() -> Task<Void, Never>? {
        guard canOpenWithoutUnreadableVolumes, let failed = failedOpen,
              let source = failed.source as? NestedFolderSource else { return nil }
        openGeneration &+= 1
        let generation = openGeneration
        removeOpenFailureObservers()
        failedOpenRetryGeneration = generation
        partialOpenButton.isEnabled = false
        return Task {
            defer { partialOpenButton.isEnabled = true }
            do {
                let entries = try await source.partialEntries()
                let sortMode = settings.sortMode
                let prepared = await Book.prepareOffMain(url: source.url, entries: entries,
                                                         sortMode: sortMode, probe: fileSystemProbe)
                guard openGeneration == generation, book === failed.placeholder, !Task.isCancelled else { return }
                let partial = Book(source: source, prepared: prepared, sortMode: sortMode,
                    cacheByteLimit: settings.pageCacheByteLimit, printAppearance: settings.printAppearanceRequest)
                await adoptRecoveredBook(partial, replacing: failed, generation: generation)
            } catch {
                guard openGeneration == generation else { return }
                failedOpenRetryGeneration = nil
                restoreOpenFailurePresentation()
            }
        }
    }

    /// 完全な一覧が揃うまで現在の部分本を保持し、再失敗を空の本に置き換えない(設計書 §7.4)。
    private func completePartialBook(_ failed: FailedOpen, userInitiated: Bool) -> Task<Void, Never> {
        openGeneration &+= 1
        let generation = openGeneration
        beginOpeningFromFailure(generation: generation, name: failed.source.displayName)
        if userInitiated {
            minimumRetryFeedback = RetryFeedback(generation: generation,
                deadline: manualRetryNow().advanced(by: manualRetryMinimumDuration),
                now: manualRetryNow, sleep: manualRetrySleep)
            revealOpeningProgress()
        }
        return Task {
            defer { finishOpeningFromFailure(generation: generation) }
            do {
                await bindAssemblyHandlers(source: failed.source, generation: generation)
                guard generation == openGeneration, !Task.isCancelled else { return }
                // 切断中のボリュームでは媒体の判定に時間がかかり得るため、変わった上限は判定を待たずに渡す(設計書 §5、§7.3)。
                await failed.source.configureSpooling(sizeLimit: settings.archiveSpoolSizeLimit)
                await failed.source.applyMediaProfile(await mediaResolution(for: failed.source.url, allowBenchmark: false).profile)
                guard generation == openGeneration, !Task.isCancelled else { return }
                let complete = try await Book.open(source: failed.source,
                    sortMode: failed.placeholder?.sortMode ?? failed.partialState?.sortMode ?? settings.sortMode,
                    cacheByteLimit: settings.pageCacheByteLimit, probe: fileSystemProbe,
                    printAppearance: settings.printAppearanceRequest)
                guard await waitForRetryFeedback(generation: generation), displaysFailedBook(failed) else { return }
                await adoptRecoveredBook(complete, replacing: failed, generation: generation)
            } catch {
                guard await waitForRetryFeedback(generation: generation), displaysFailedBook(failed) else { return }
                if userInitiated {
                    let failure = SourceReadFailure.assemblyFailure(in: error)
                    let count = failure.map { $0.failures.count + $0.unchecked }
                        ?? failed.partialState?.missingVolumeCount ?? 0
                    showReaderNotice(String(localized: "Still unable to read \(count) volumes"))
                }
            }
        }
    }

    /// 採用した本の初表示が済んでから呼ぶ。refreshDisplay を待つ間の失効は呼び出し側が照合する。
    private func startBackgroundPreparation(for book: Book, mediaSetup: AdoptedMediaSetup, generation: Int) {
        if mediaSetup.resolution.needsBenchmark { applySpoolSettings(to: book, refineProfile: true) }
        // 初表示の待機中に方針や容量が変わっても、その変更を適用するタスクが準備まで担当する。
        applySpoolSettings(to: book)
        guard backgroundPreparationTask == nil else { return }
        let limit = settings.archiveSpoolSizeLimit
        backgroundPreparationTask = Task { [weak self, weak book] in
            guard let self, let book, !Task.isCancelled,
                  self.openGeneration == generation, self.book === book else { return }
            await book.source.beginBackgroundPreparation(spoolSizeLimit: limit)
        }
    }

    private func bindAssemblyHandlers(source: any BookSource, generation: Int) async {
        await source.setAssemblyProgressHandler { [weak self] done, total in
            Task { @MainActor [weak self] in
                self?.noteOpeningProgress(generation: generation, done: done, total: total)
            }
        }
        await source.setAssemblyRetryHandler { [weak self] path in
            Task { @MainActor [weak self] in
                self?.noteOpeningRetry(generation: generation, relativePath: path)
            }
        }
    }

    private func adoptRecoveredBook(_ next: Book, replacing failed: FailedOpen, generation: Int) async {
        next.isSyntheticPreview = failed.isSynthetic
        next.readMode = settings.readMode
        let mediaSetup = await configureMedia(of: next.source, at: next.source.url)
        next.mediaProfile = mediaSetup.profile
        // 読み方向は巻の欠落でずれないため、番号ヒントと分けて従来の優先順位を保つ(設計書 §7.4、§2.4)。
        if settings.respectComicInfoReadingDirection,
           let rtl = await next.comicInfo()?.manga.readsRightToLeft {
            next.readMode = next.readMode.withDirection(readsRightToLeft: rtl)
        }
        next.singleSetting = settings.singleSetting
        next.coverSingleFirst = settings.spreadCoverSingle
        await next.loadComicInfoState(useLayoutHints: settings.useComicInfoLayoutHints)
        applyAdvancedSettings(to: next)
        let encrypted = await next.source.containsProtectedContent()
        guard generation == openGeneration, displaysFailedBook(failed), !Task.isCancelled else { return }
        // 完全版へ設定を復元する前に今回の並び順を保存し、部分本での変更を旧設定で戻さない(設計書 §7.4、§2.4)。
        if failed.isPartial { saveCurrentBookState() }
        let persistence = next.isSyntheticPreview ? nil : await restoreBookState(
            for: next, skipPageRestore: failed.isPartial, generation: generation)
        let title = await next.displayTitle()
        guard generation == openGeneration, displaysFailedBook(failed), !Task.isCancelled else { return }
        if failed.isPartial {
            let previous = failed.placeholder
            next.readMode = previous?.readMode ?? failed.partialState?.readMode ?? settings.readMode
            // 実際に復元したカードの内部だけ元の錨を使い、それ以外は表示中のページを保つ(設計書 §7.4、§2.4)。
            let anchor = previous.flatMap { previous in
                imageBookPersistence.flatMap { snapshot -> String? in
                    guard snapshot.bookID == ObjectIdentifier(previous),
                          snapshot.navigationRevision == previous.explicitNavigationRevision,
                          previous.entries.indices.contains(previous.currentIndex),
                          let marker = previous.entries[previous.currentIndex].unreadableVolume,
                          let anchor = snapshot.landedOnCardAnchor,
                          anchor.hasPrefix(marker.relativePath + "/") else { return nil }
                    return anchor
                }
            }
            let current: PageEntry? = previous.flatMap {
                $0.entries.indices.contains($0.currentIndex) ? $0.entries[$0.currentIndex] : nil
            } ?? epubCollectionContext.flatMap {
                $0.entries.indices.contains($0.entryIndex) ? $0.entries[$0.entryIndex] : nil
            }
            let index = anchor.flatMap { path in next.entries.firstIndex { $0.pathInBook == path } }
                ?? current.flatMap { current in
                    next.entries.firstIndex { $0.pathInBook == current.pathInBook }
                        ?? current.unreadableVolume.flatMap { marker in
                            next.entries.firstIndex { $0.pathInBook.hasPrefix(marker.relativePath + "/") }
                        }
                }
            if let index { next.goTo(index: index) }
        }
        failed.placeholder?.cancelPrefetch()
        dismissEPUBMode()
        endOpeningProgress(generation: generation)
        preparedNextEPUB = nil
        replaceBook(next, persistence: persistence)
        if !failed.isPartial { applyBookWindowSize() }
        commitAdoptedBook(next, mediaSetup: mediaSetup, encrypted: encrypted, title: title)
        if next.isPartial {
            retainPartialRecovery(failed, for: next, generation: generation)
            let count = next.missingVolumeCount
            let name = next.displayName
            NSAccessibility.post(element: readerView, notification: .announcementRequested,
                userInfo: [.announcement: String(localized: "Opened “\(name)” without \(count) unreadable volumes."),
                           .priority: NSAccessibilityPriorityLevel.high.rawValue])
        }
        window?.makeFirstResponder(readerView)
        await refreshDisplay()
        guard generation == openGeneration, book === next else { return }
        startBackgroundPreparation(for: next, mediaSetup: mediaSetup, generation: generation)
        if isThumbnailOverlayVisible { presentThumbnailOverlay(for: next) }
        else { thumbnailOverlayModel.clear() }
    }

    /// 本へ適用した準備設定の控え。待つ前の設定値を持ち、採用時の刻印に使う。
    private struct AdoptedMediaSetup {
        let spoolLimit: Int64
        let adaptive: Bool
        let resolution: MediaSpeedProbe.Resolution
        var profile: MediaProfile { resolution.profile }
    }

    /// 初表示が準備を開始できるので、表示より前に実プロファイルとスプール上限をソースへ渡す(設計書 §5)。
    /// 設定は最初の await より前に読む。待つ間の変更は採用時の刻印との差で追従する(cooViewer-lskj)。
    private func configureMedia(of source: any BookSource, at url: URL) async -> AdoptedMediaSetup {
        let spoolLimit = settings.archiveSpoolSizeLimit
        let adaptive = settings.adaptiveMediaTuning
        let resolution = await mediaResolution(for: url, allowBenchmark: false)
        await source.configureSpooling(sizeLimit: spoolLimit)
        await source.applyMediaProfile(resolution.profile)
        return AdoptedMediaSetup(spoolLimit: spoolLimit, adaptive: adaptive, resolution: resolution)
    }

    /// replaceBook の直後に、採用した本の設定・保護状態・履歴・タイトルを同期で揃える。
    /// 世代の照合は呼び出し側が replaceBook より前に済ませ、ここまでに await を挟まない。
    private func commitAdoptedBook(_ book: Book, mediaSetup: AdoptedMediaSetup, encrypted: Bool, title: String) {
        // オープン前に実際に適用したスプール設定を刻印し、オープン中に設定が変わっていれば即座に追従する(cooViewer-lskj)。
        appliedSpoolSettings = (ObjectIdentifier(book), .init(
            archiveSpoolSizeLimit: mediaSetup.spoolLimit, spoolOverride: mediaSetup.profile.spoolOverride,
            adaptiveMediaTuning: mediaSetup.adaptive))
        applySpoolSettings(to: book)
        loadedAnimationFrameCaps.removeAll()
        currentBookIsEncrypted = encrypted
        readerView.superResDiskCacheEncrypted = encrypted
        if !book.isSyntheticPreview { history.noteOpened(key: book.historyKey) }
        window?.title = title + book.incompleteSuffix
        clearBookStatusMessage()
    }

    /// 採用した部分本へ失敗の記録を付け替え、欠けた巻の復帰を引き続き待つ(設計書 §7.4)。
    private func retainPartialRecovery(_ recovery: FailedOpen, for book: Book, generation: Int) {
        var retained = recovery
        retained.placeholder = book
        retained.partialState = PartialBookState(entries: book.entries, sortMode: book.sortMode,
                                                 readMode: book.readMode)
        failedOpen = retained
        observeOpenFailure(generation: generation)
    }
}
