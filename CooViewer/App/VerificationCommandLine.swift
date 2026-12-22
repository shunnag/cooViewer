import AppKit
import SwiftUI

/// 動作検証用の隠し引数(スクリーンショット権限なしで描画結果を確認するため。一覧と意味は
/// 開発ガイド §2)。起動時の引数を一度だけ読む。XCTest・監査の判定からも参照するため、
/// どのアクターからでも読める値にしておく
struct VerificationCommandLine: Sendable {
    /// --then-* の 1 手。コマンドラインに書いた順に実行する
    enum NavigationStep: Equatable, Sendable {
        case openAdjacentBook(forward: Bool)
        case nextPage
        case toggleSlideshow
        case toggleThumbnails
        case rapidThumbnails(count: Int)
        case sideClick(button: Int64, dx: Double)
        case toggleNarration
        case showPageBarBubble(fraction: Double)
        case goToPercent(Double)
        case goToPage(Int)
        case toggleLoupe
        case toggleHalftone
        case toggleBookmark
        case goToBookmark(next: Bool)
        case search(String)
        case nextHit
        case previousHit
    }

    static let current = VerificationCommandLine(CommandLine.arguments)

    private let arguments: [String]
    let navigationSteps: [NavigationStep]
    /// 連打ステップの所要時間(N×70ms)+整定のぶん、撮影を遅らせる秒数
    let rapidThumbnailWait: Double

    init(_ arguments: [String]) {
        self.arguments = arguments
        navigationSteps = Self.navigationSteps(in: arguments)
        rapidThumbnailWait = Self.rapidThumbnailWait(in: arguments)
    }

    func contains(_ flag: String) -> Bool { arguments.contains(flag) }

    /// 最初に現れたフラグの直後の引数。末尾にあって値が無ければ nil
    func value(after flag: String) -> String? {
        guard let index = arguments.firstIndex(of: flag), index + 1 < arguments.count else { return nil }
        return arguments[index + 1]
    }

    /// スナップショット系の検証実行。網点処理の統計の書き出し(--dump-print-appearance-stats)は
    /// --snapshot なしでも使うので同じ扱いにする(更新確認・全画面起動・WebKit の予熱を起動しない)
    var isSnapshotRun: Bool {
        contains("--snapshot") || contains("--dump-print-appearance-stats")
    }

    /// 実ファイルなしで固定の画面を出す検証。前回の本を開くと画面を上書きしてしまう
    var showsFixedOpenState: Bool {
        contains("--show-open-failure") || contains("--show-partial-open")
            || contains("--show-open-failure-volume") || contains("--show-opening-retry")
    }

    /// 検索の後に次/前の hit へ進む検証では、着地先の N/M を stdout へ出す
    var dumpsSearchLanding: Bool {
        contains("--then-search") && (contains("--then-next-hit") || contains("--then-previous-hit"))
    }

    // --then-previous-book / --then-next-book: 前/次の本へ(Ctrl+D 相当)
    // --then-next-page: ページ送り(EPUB はリフローのページ送りに分岐)
    // --then-toggle-slideshow: スライドショーの開始/停止を直接切り替える
    // --then-goto-percent N: 比率ジャンプ(数字キー 0-9 の goToPercent 経路)
    // --then-search Q / --then-next-hit / --then-previous-hit: EPUB 本文検索
    private static func navigationSteps(in arguments: [String]) -> [NavigationStep] {
        var steps: [NavigationStep] = []
        var index = 0
        /// 直後の引数を値として読めたときだけ読み進める。読めなければ、次の周回で通常の引数として見る
        func consume<Value>(_ parse: (String) -> Value?) -> Value? {
            guard index + 1 < arguments.count, let value = parse(arguments[index + 1]) else { return nil }
            index += 1
            return value
        }
        while index < arguments.count {
            switch arguments[index] {
            case "--then-previous-book":
                steps.append(.openAdjacentBook(forward: false))
            case "--then-next-book":
                steps.append(.openAdjacentBook(forward: true))
            case "--then-next-page":
                steps.append(.nextPage)
            case "--then-toggle-slideshow":
                steps.append(.toggleSlideshow)
            case "--then-show-thumbnails":
                steps.append(.toggleThumbnails)
            case "--then-rapid-thumbnails":
                if let count = consume({ Int($0) }) { steps.append(.rapidThumbnails(count: count)) }
            case "--then-side-click":
                if let button = consume({ Int64($0) }) {
                    steps.append(.sideClick(button: button, dx: consume { Double($0) } ?? 0))
                }
            case "--then-play-narration":
                steps.append(.toggleNarration)
            case "--then-show-bubble":
                if let fraction = consume({ Double($0) }) { steps.append(.showPageBarBubble(fraction: fraction)) }
            case "--then-goto-percent":
                if let percent = consume({ Double($0) }) { steps.append(.goToPercent(percent)) }
            case "--then-goto-page":
                if let page = consume({ Int($0) }) { steps.append(.goToPage(page)) }
            case "--then-toggle-loupe":
                steps.append(.toggleLoupe)
            case "--then-toggle-halftone":
                steps.append(.toggleHalftone)
            case "--then-toggle-bookmark":
                steps.append(.toggleBookmark)
            case "--then-next-bookmark":
                steps.append(.goToBookmark(next: true))
            case "--then-previous-bookmark":
                steps.append(.goToBookmark(next: false))
            case "--then-search":
                if let query = consume({ $0 }) { steps.append(.search(query)) }
            case "--then-next-hit":
                steps.append(.nextHit)
            case "--then-previous-hit":
                steps.append(.previousHit)
            default:
                break
            }
            index += 1
        }
        return steps
    }

    private static func rapidThumbnailWait(in arguments: [String]) -> Double {
        var wait = 0.0
        for (flag, value) in zip(arguments, arguments.dropFirst()) where flag == "--then-rapid-thumbnails" {
            if let count = Int(value) { wait += Double(count) * 0.07 + 2 }
        }
        return wait
    }
}

/// 隠し引数の実行。各フラグの遅延と、フラグどうしの順序は撮影結果を左右するため、
/// 変えるときは開発ガイド §2 の一覧で撮り比べる
@MainActor
final class VerificationRunner {
    /// AppDelegate が持つ窓のうち、検証で開いて撮るもの
    struct AppWindows {
        /// 設定ウインドウを開いて返す
        let showSettings: () -> NSWindow?
        let showActivity: () -> Void
        /// アクティビティ窓を開くまでは nil
        let activityMonitor: () -> ActivityMonitor?
    }

    private let commandLine: VerificationCommandLine
    private let controller: ReaderWindowController
    private let windows: AppWindows
    /// 検証用スナップショットの一時ウインドウ(設定ウインドウとは別管理)
    private var previewWindow: NSWindow?

    init(commandLine: VerificationCommandLine, controller: ReaderWindowController, windows: AppWindows) {
        self.commandLine = commandLine
        self.controller = controller
        self.windows = windows
    }

    /// --open <path> で本を開き、--snapshot <path> で 2 秒後に contentView を PNG 出力して終了する。
    /// openLastBook は本の指定も固定画面の指定も無いとき、つまり通常の起動でも呼ぶ。
    /// `--engine` だけは Finder 経由の文書オープンより先に必要なため、
    /// applicationWillFinishLaunching で適用済みとする(設計書 §2.4)。
    func run(openLastBook: () -> Void) {
        scheduleStateDumps()
        applyAppearance()
        if let path = commandLine.value(after: "--open") {
            // --at-page <1 始まり> で開始ページも指定できる(検証用)
            let page = commandLine.value(after: "--at-page").flatMap { Int($0) }.map { $0 - 1 }
            controller.openBook(at: URL(fileURLWithPath: path), atPage: page)
        } else if !commandLine.showsFixedOpenState {
            openLastBook()
        }
        scheduleOverlays()
        let navigation = scheduleNavigation()
        schedulePresentations()
        scheduleDialogSnapshot()
        scheduleSecondBook()
        scheduleStatsDump(after: navigation)
        scheduleSnapshot(after: navigation)
        scheduleSettingsSnapshot()
    }

    private func schedule(after delay: Duration, _ operation: @escaping @MainActor () async -> Void) {
        Task { @MainActor in
            try? await Task.sleep(for: delay)
            await operation()
        }
    }

    // MARK: - 状態の書き出しと外観

    private func scheduleStateDumps() {
        if let path = commandLine.value(after: "--dump-window-state") {
            // 検証用: 全画面遷移が落ち着いた後のウインドウ状態を書き出して終了
            schedule(after: .seconds(3)) { [self] in
                if let window = controller.window {
                    let state = "fullscreen=\(window.styleMask.contains(.fullScreen))\nframe=\(window.frame)\n"
                    try? state.write(toFile: path, atomically: true, encoding: .utf8)
                }
                NSApp.terminate(nil)
            }
        }
        if let path = commandLine.value(after: "--dump-first-responder") {
            // 検証用: キーウインドウの first responder 型名を書き出して終了
            // (EPUB⇔画像本のモード切替でフォーカスが戻るかの確認)
            schedule(after: .seconds(3)) { [self] in
                let name = controller.window?.firstResponder
                    .map { String(describing: type(of: $0)) } ?? "nil"
                try? name.write(toFile: path, atomically: true, encoding: .utf8)
                NSApp.terminate(nil)
            }
        }
    }

    private func applyAppearance() {
        guard let name = commandLine.value(after: "--appearance") else { return }
        // 検証用: 外観を強制(dark / light)。EPUB テーマ追従等の確認
        NSApp.appearance = NSAppearance(named: name == "dark" ? .darkAqua : .aqua)
    }

    // MARK: - 本を開いた後の表示

    private func scheduleOverlays() {
        if commandLine.contains("--show-thumbnails") {
            // 本のロード完了を待ってからサムネイルオーバーレイを開く
            // (EPUB モードなら画面単位の一覧)
            schedule(after: .seconds(1)) { [self] in controller.toggleThumbnailOverlay() }
        }
        if commandLine.contains("--show-bookmark-editor") {
            // 検証用: シートではなく通常ウインドウで表示する(シートの
            // NSHostingView は layer.render/cacheDisplay のどちらでも写らないため)
            schedule(after: .seconds(1)) { [self] in
                guard let book = controller.book else { return }
                let window = NSWindow(contentViewController: NSHostingController(
                    rootView: BookmarkEditorView(
                        bookmarks: [
                            .init(name: "bookmark1", pageIndex: 1),
                            .init(name: "お気に入りの見開き", pageIndex: 3),
                        ],
                        pageCount: book.pageCount,
                        onSave: { _ in }, onClose: {})))
                window.makeKeyAndOrderFront(nil)
                previewWindow = window
            }
        }
    }

    private func schedulePresentations() {
        if commandLine.contains("--then-toggle-cover-single") {
            // 検証用: 表示後に「表紙を単ページで表示」を切り替え、現在の
            // 見開きが即座に組み直されることをスナップショットで確認する
            schedule(after: .seconds(1)) { [self] in controller.toggleCoverSingleMenu(nil) }
        }
        if commandLine.contains("--show-file-info") {
            // 検証用: ファイル情報パネルを開く(--snapshot はパネルを撮る)
            schedule(after: .seconds(1)) { [self] in controller.showFileInfo() }
        }
        if commandLine.contains("--show-opening-progress") || commandLine.contains("--show-opening-retry") {
            // 検証用: オープン進捗 HUD を固定内容で表示(スナップショット撮影)
            schedule(after: .seconds(1)) { [self] in
                controller.debugShowOpeningProgress(retrying: commandLine.contains("--show-opening-retry"))
            }
        }
        if commandLine.contains("--show-open-failure") || commandLine.contains("--show-open-failure-volume") {
            schedule(after: .seconds(1)) { [self] in
                await controller.debugShowOpenFailure(
                    volumeUnavailable: commandLine.contains("--show-open-failure-volume"))
            }
        }
        if commandLine.contains("--show-partial-open") {
            schedule(after: .seconds(1)) { [self] in await controller.debugShowPartialOpen() }
        }
        if commandLine.contains("--show-activity") {
            // 検証用: アクティビティ窓を開いて撮る(更新ループが本データを
            // 拾うまで少し早めに開く)
            schedule(after: .seconds(0.4)) { [self] in windows.showActivity() }
        }
        if let scale = commandLine.value(after: "--zoom").flatMap({ Double($0) }) {
            // 検証用: 中心を基点に指定倍率へ連続ズームした状態で撮る
            schedule(after: .seconds(1)) { [self] in
                controller.readerViewForInput.debugSetZoom(CGFloat(scale))
            }
        }
        if let direction = commandLine.value(after: "--show-gesture-hud") {
            // 検証用: ジェスチャ方向 HUD を表示した状態で撮影する
            // (方向は left|right|up|down。割当名は実際のバインディングを引く)
            schedule(after: .seconds(1)) { [self] in controller.debugShowGestureHUD(named: direction) }
        }
    }

    private func scheduleDialogSnapshot() {
        guard let path = commandLine.value(after: "--show-password-dialog") else { return }
        // 検証用: パスワードダイアログ(保存チェックボックス付き)を
        // レイアウトして撮る(runModal せずウインドウ内容を撮影)
        schedule(after: .seconds(1)) { [self] in
            writeCachedSnapshot(of: controller.debugPasswordAccessory(), to: path)
            NSApp.terminate(nil)
        }
    }

    private func scheduleSecondBook() {
        guard let path = commandLine.value(after: "--then-open") else { return }
        // 検証用: 最初の本(とサムネイル)を表示した後に別の本へ切り替える
        // (本の切替をまたぐサムネイル一覧の描画確認のため)
        schedule(after: .seconds(1.5)) { [self] in controller.openBook(at: URL(fileURLWithPath: path)) }
    }

    // MARK: - --then-* の逐次実行

    /// --then-* のナビゲーション系フラグをコマンドライン順に、1 秒の最低間隔と表示整定待ちを
    /// 挟んで逐次実行する(組合せ・繰り返しの検証: 例
    /// --then-goto-percent 100 --then-next-page で巻末超えの着地確認)
    private func scheduleNavigation() -> Task<Void, Never>? {
        guard !commandLine.navigationSteps.isEmpty else { return nil }
        return Task { @MainActor in
            for step in commandLine.navigationSteps {
                try? await Task.sleep(for: .seconds(1))
                await controller.debugAwaitDisplaySettled()
                perform(step)
            }
            // 最終 hit の非同期着地と didMoveTo まで待ち、実表示の N/M を出す。
            if commandLine.dumpsSearchLanding {
                await controller.debugAwaitDisplaySettled()
                if let output = controller.debugEPUBSearchLandingOutput() {
                    print(output)
                }
            }
        }
    }

    private func perform(_ step: VerificationCommandLine.NavigationStep) {
        switch step {
        case .openAdjacentBook(let forward):
            controller.openAdjacentBook(forward: forward)
        case .nextPage:
            controller.nextPage(nil)
        case .toggleSlideshow:
            controller.toggleSlideshow()
        case .toggleThumbnails:
            // サムネイル一覧のトグル(EPUB 入場後に開く検証用)
            controller.toggleThumbnailOverlay()
        case .rapidThumbnails(let count):
            // 検証用: サムネイル一覧を約 70ms 間隔で N 回トグルする
            // (t キー連打の再現。奇数なら開いた状態で終わる)。
            // 連打は fire-and-forget(1 秒間隔の逐次実行の唯一の例外)。
            // 撮影は rapidThumbnailWait が所要時間ぶん遅延を補償する
            Task { @MainActor in
                for _ in 0..<max(0, count) {
                    controller.toggleThumbnailOverlay()
                    try? await Task.sleep(for: .milliseconds(70))
                }
            }
        case .sideClick(let button, let dx):
            sendSideClick(button: button, dx: CGFloat(dx))
        case .toggleNarration:
            // 音声メディアオーバーレイ再生を開始(SMIL 同期ハイライトの検証用)
            controller.toggleMediaOverlayMenu(nil)
        case .showPageBarBubble(let fraction):
            // ページバーのホバーバブル表示(ホバーは再現不能のため)
            controller.debugShowPageBarBubble(fraction: fraction)
        case .goToPercent(let percent):
            controller.performEPUB(.goToPercent, value: percent, leftHalf: nil)
        case .goToPage(let page):
            // ページ番号ジャンプ(§5.8 の EPUB 版。モーダルを介さず
            // epubGoToPage を直接叩いて着地を確認する)
            controller.epubGoToPage(page)
        case .toggleLoupe:
            // ヘッドレスではマウス位置が不定なので EPUB 画面中央へ固定する
            controller.debugToggleEPUBLoupeAtCenter()
        case .toggleHalftone:
            // 網かけの表示をキー操作 55 と同じ経路で切り替える(defaults を書き、applySettings が
            // 表示を差し替える。設計書 §5)。引数ドメインの -HalftoneDisplayMode は書き込みを覆い隠すので
            // 併用しない
            controller.perform(.toggleHalftoneDisplay, value: nil, leftHalf: nil)
        case .toggleBookmark:
            // リフローしおりのトグルを直接叩く E2E 検証用(仕様書 §4.7.1)
            controller.toggleEPUBBookmark()
        case .goToBookmark(let next):
            controller.goToEPUBBookmark(next: next)
        case .search(let query):
            controller.debugSearchEPUB(query)
        case .nextHit:
            controller.findNextEPUBMenu(nil)
        case .previousHit:
            controller.findPreviousEPUBMenu(nil)
        }
    }

    /// サイド/中ボタンのクリックをウインドウ中央へ送る。dx で押下中の微動を再現する
    private func sendSideClick(button: Int64, dx: CGFloat) {
        guard let window = controller.window, let contentView = window.contentView else { return }
        let center = contentView.convert(
            NSPoint(x: contentView.bounds.midX, y: contentView.bounds.midY),
            to: nil)
        let end = NSPoint(x: center.x + dx, y: center.y)
        let timestamp = ProcessInfo.processInfo.systemUptime
        var events: [(NSEvent.EventType, NSPoint, TimeInterval)] = [
            (.otherMouseDown, center, timestamp),
        ]
        if dx != 0 {
            events.append((.otherMouseDragged, end, timestamp + 0.05))
        }
        events.append((.otherMouseUp, end, timestamp + 0.1))
        for (type, location, eventTimestamp) in events {
            guard let event = NSEvent.mouseEvent(
                with: type, location: location, modifierFlags: [],
                timestamp: eventTimestamp, windowNumber: window.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: 0),
                  let cgEvent = event.cgEvent else { return }
            // NSEvent の生成 API にはボタン番号の引数がないため、下位イベントに設定する。
            cgEvent.setIntegerValueField(.mouseEventButtonNumber, value: button)
            guard let inputEvent = NSEvent(cgEvent: cgEvent) else { return }
            // 前面化に依存せず、押下から解放までを同じ処理経路へ同期配送する。
            if controller.isEPUBMode {
                _ = controller.handleEPUBMouseEvent(inputEvent)
            } else {
                let readerView = controller.readerViewForInput
                switch type {
                case .otherMouseDown:
                    readerView.otherMouseDown(with: inputEvent)
                case .otherMouseDragged:
                    readerView.otherMouseDragged(with: inputEvent)
                case .otherMouseUp:
                    readerView.otherMouseUp(with: inputEvent)
                default:
                    break
                }
            }
        }
    }

    // MARK: - 撮影

    private func scheduleStatsDump(after navigation: Task<Void, Never>?) {
        guard let path = commandLine.value(after: "--dump-print-appearance-stats"),
              !commandLine.contains("--snapshot") else { return }
        // 検証用: --snapshot なしでも、--then の完了と表示整定を待ち、さらに 2 秒後に網点処理の統計を
        // JSON で書き出して終了する(撮影と同じ時点。性能の測定で使う。設計書 §5)
        Task { @MainActor in
            await navigation?.value
            await controller.debugAwaitDisplaySettled()
            try? await Task.sleep(for: .seconds(2))
            writePrintAppearanceStats(to: path)
            NSApp.terminate(nil)
        }
    }

    private func scheduleSnapshot(after navigation: Task<Void, Never>?) {
        guard let path = commandLine.value(after: "--snapshot") else { return }
        Task { @MainActor in
            await navigation?.value
            await controller.debugAwaitDisplaySettled()
            try? await Task.sleep(for: .seconds(2 + commandLine.rapidThumbnailWait))
            await dumpStateAtSnapshot()
            await writeReaderSnapshot(to: path)
            NSApp.terminate(nil)
        }
    }

    /// 撮影と同じ時点の状態を stdout とファイルへ出す
    private func dumpStateAtSnapshot() async {
        // 検証用: スライドショーが別の本へ移ったかを stdout で判定する
        if commandLine.contains("--dump-current-book") {
            print(controller.currentBookFileURL?.lastPathComponent ?? "nil")
        }
        // 検証用: サムネイル機構の内部状態を stdout へ出力
        // (--dump-thumbnail-stats。欠けセルの原因判別用)
        if commandLine.contains("--dump-thumbnail-stats") {
            let stats = await ThumbnailCache.shared.debugStats()
            var protectedFlag = "n/a"
            if let source = controller.book?.source {
                protectedFlag = String(await source.containsProtectedContent())
            }
            print("[thumbnail-stats] protected=\(protectedFlag)\n\(stats)")
        }
        // 検証用: 網点処理の統計を JSON で書き出す(撮影と同じ時点。設計書 §5)
        if let path = commandLine.value(after: "--dump-print-appearance-stats") {
            writePrintAppearanceStats(to: path)
        }
    }

    /// 開いているものに応じて撮り方を選ぶ(アクティビティ窓 → EPUB → しおり編集 → ファイル情報 → 本)
    private func writeReaderSnapshot(to path: String) async {
        // アクティビティ窓が開いていれば ImageRenderer で撮る
        // (NSHostingView + ScrollView はヘッドレスの cacheDisplay で
        // テキストが写らないため。FileInfoView と同じ流儀)
        if let monitor = windows.activityMonitor() {
            writeRendered(ActivityView(monitor: monitor, embedInScroll: false).frame(width: 420), to: path)
            return
        }
        if controller.isEPUBMode {
            // EPUB モードは WKWebView のため layer.render に写らない。
            // takeSnapshot 合成(EPUBReaderView.snapshot)で撮る
            if let image = await controller.epubDebugSnapshot(),
               let tiff = image.tiffRepresentation,
               let rep = NSBitmapImageRep(data: tiff) {
                writePNG(rep, to: path)
            }
            return
        }
        // しおり編集シート/ファイル情報パネルが開いていればそちらを撮る
        // (NSHostingView は反転補正)
        if let sheet = controller.bookmarkEditorWindow {
            writeCachedSnapshot(of: sheet.contentView, to: path)
        } else if let details = controller.fileInfoDebugDetails {
            // パネルはヘッドレスでは表示パスを通らずレイヤーが空のため、
            // 内容ビューを ImageRenderer で直接描画する
            writeRendered(FileInfoContent(details: details).frame(width: FileInfoView.contentWidth), to: path)
        } else {
            writeSnapshot(of: controller.window?.contentView, to: path)
        }
    }

    private func scheduleSettingsSnapshot() {
        guard let path = commandLine.value(after: "--snapshot-settings") else { return }
        let window = windows.showSettings()
        // 検証用: --snapshot-settings-height <pt> で窓を縦に伸ばし、長いペインの下の方の行も撮る
        // (撮影はスクロール位置の外を写さないため)
        if let height = commandLine.value(after: "--snapshot-settings-height").flatMap({ Double($0) }),
           height > 0, let window {
            window.setContentSize(NSSize(width: window.contentLayoutRect.width, height: height))
        }
        schedule(after: .seconds(2)) { [self] in
            // サイドバーの NSVisualEffectView は layer.render に写らないため
            // cacheDisplay ベースで撮る(上下反転補正も不要になる)
            writeCachedSnapshot(of: window?.contentView, to: path)
            NSApp.terminate(nil)
        }
    }

    // MARK: - 書き出し

    /// 網点処理の統計(PrintAppearanceService.stats() と設定・先読みの実効値)を JSON で書き出す
    private func writePrintAppearanceStats(to path: String) {
        let report = ActivitySnapshot.Halftone.current(book: controller.book)
        try? PrintAppearanceStatsReport.json(report).write(to: URL(fileURLWithPath: path))
    }

    private func writePNG(_ rep: NSBitmapImageRep, to path: String) {
        try? rep.representation(using: .png, properties: [:])?
            .write(to: URL(fileURLWithPath: path))
    }

    /// 画面に出さずに SwiftUI の内容を窓の背景色の上へ 2 倍で描く
    private func writeRendered(_ content: some View, to path: String) {
        let renderer = ImageRenderer(content: content.background(Color(nsColor: .windowBackgroundColor)))
        renderer.scale = 2
        guard let cgImage = renderer.cgImage else { return }
        writePNG(NSBitmapImageRep(cgImage: cgImage), to: path)
    }

    /// draw(_:) ベースのビュー(SwiftUI シート等)は cacheDisplay で撮る
    private func writeCachedSnapshot(of targetView: NSView?, to path: String) {
        guard let view = targetView else { return }
        // ヘッドレス実行ではパネルが描画前のことがあるためレイアウトを確定させる
        view.layoutSubtreeIfNeeded()
        view.displayIfNeeded()
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: rep)
        writePNG(rep, to: path)
    }

    private func writeSnapshot(of targetView: NSView?, to path: String, flipped: Bool = false) {
        guard let view = targetView, let layer = view.layer else { return }
        let size = view.bounds.size
        guard let context = CGContext(
            data: nil, width: Int(size.width * 2), height: Int(size.height * 2),
            bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return }
        context.scaleBy(x: 2, y: 2)
        if flipped {
            context.translateBy(x: 0, y: size.height)
            context.scaleBy(x: 1, y: -1)
        }
        layer.render(in: context)
        guard let image = context.makeImage() else { return }
        writePNG(NSBitmapImageRep(cgImage: image), to: path)
    }
}
