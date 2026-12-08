import AppKit
import os
import Sparkle
import SwiftUI
import Washi

/// 自動実行(XCTest / スナップショット検証 / 書庫監査)の判定。
/// テストホストがユーザーの実データ(最後に開いた本)に触ったり、
/// モーダル(Sparkle 許可・パスワード)で停止したりしないための共通ゲート
enum AutomatedRun {
    static var isXCTest: Bool {
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
            || ProcessInfo.processInfo.environment["XCTestBundlePath"] != nil
    }

    /// スナップショット系の検証実行。網点処理の統計の書き出し(--dump-print-appearance-stats)は
    /// --snapshot なしでも使うので同じ扱いにする(更新確認・全画面起動・WebKit の予熱を起動しない)
    static var isSnapshot: Bool {
        CommandLine.arguments.contains("--snapshot")
            || CommandLine.arguments.contains("--dump-print-appearance-stats")
    }

    static var isArchiveAudit: Bool {
        CommandLine.arguments.contains("--audit-archives")
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    /// NSApplicationMain より先に終了することで、復元・履歴移行・更新確認を起動しない。
    /// 書庫パーサー設定だけは通常起動と共通にする(開発ガイド §2.1)。
    static func runArchiveAuditIfRequested() {
        guard AutomatedRun.isArchiveAudit else { return }
        SettingsStore.shared.registerDefaults()
        SettingsStore.shared.applyArchiveParserSettings()
        SettingsStore.shared.applyPowerPolicy()
        exit(ArchiveAuditCommand.run(arguments: CommandLine.arguments))
    }

    private var readerWindowController: ReaderWindowController?
    private var settingsWindow: NSWindow?
    private var activityWindow: NSWindow?
    private var activityMonitor: ActivityMonitor?
    /// 起動時に文書オープン(Finder ダブルクリック等)を受け取ったか。
    /// 受け取っていたら「前回の本を開く」(§6.1)は行わない
    private var didOpenDocumentAtLaunch = false
    /// ウインドウ生成前に届いた文書オープンの保留分(起動完了時に開く)
    private var pendingLaunchOpenURL: URL?
    /// --open 検証実行の起動直後だけ、AppKit が引数パスを文書として中継して
    /// くる分を無視する(起動完了から猶予を置いて解除)
    private var suppressRelayedDocumentOpens = CommandLine.arguments.contains("--open")
    /// 検証用スナップショットの一時ウインドウ(設定ウインドウとは別管理)
    private var debugPreviewWindow: NSWindow?
    private(set) var renderingPrewarmTask: Task<Void, Never>?
    private(set) var webKitPrewarmTask: Task<Void, Never>?
    private(set) var printAppearancePrewarmTask: Task<Void, Never>?
    private var webKitPrewarmer: EPUBWebKitPrewarmer?

    /// Sparkle の自動更新(設計書 §配布)。フィード URL と EdDSA 公開鍵は
    /// Info.plist(SUFeedURL / SUPublicEDKey)。初回は Sparkle 標準の
    /// 許可ダイアログでユーザーが自動チェックを選ぶ。検証用スナップショット
    /// 実行(--snapshot)・書庫監査・XCTest 実行では、許可ダイアログ(モーダル)が
    /// 写り込み・ハングの原因になるため起動しない
    let updaterController = SPUStandardUpdaterController(
        startingUpdater: !AutomatedRun.isSnapshot && !AutomatedRun.isXCTest && !AutomatedRun.isArchiveAudit,
        updaterDelegate: nil, userDriverDelegate: nil)

    /// メニュー「アップデートを確認…」(MainMenuBuilder から使用)
    @objc func checkForUpdates(_ sender: Any?) {
        updaterController.checkForUpdates(sender)
    }

    func applicationWillFinishLaunching(_ notification: Notification) {
        SettingsStore.shared.registerDefaults()
        SettingsStore.shared.applyArchiveParserSettings()
        SettingsStore.shared.applyPowerPolicy()
        applyArchiveEngineArgumentOverride()
        // 旧形式の本の状態(BookSettings/RecentItems/LastPages)を v2 へ
        // 一括インポート(初回のみ。旧キーは 1.x 用に凍結保持)
        BookHistoryStore.shared.migrateLegacyDataIfNeeded()
        NSApp.mainMenu = MainMenuBuilder.build()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let controller = ReaderWindowController()
        readerWindowController = controller
        controller.showWindow(nil)
        if SettingsStore.entersFullscreenAtLaunch(
            mode: SettingsStore.shared.launchWindowMode,
            lastWasFullscreen: SettingsStore.shared.lastWindowWasFullscreen),
           !AutomatedRun.isSnapshot, !AutomatedRun.isXCTest {
            // 初回表示直後の同期呼び出しは AppKit に無視されることがあるため、
            // 起動時だけ次の実行ループで全画面へ入る(設計書 §2.4)。
            DispatchQueue.main.async {
                guard let window = controller.window,
                      !window.styleMask.contains(.fullScreen) else { return }
                window.toggleFullScreen(nil)
            }
        }
        cleanUpCaches()
        scheduleLaunchPrewarming(for: controller)
        if let pending = pendingLaunchOpenURL {
            // 起動前に届いていた文書オープンを確定する(§6.1)
            pendingLaunchOpenURL = nil
            controller.openBook(at: pending)
        } else {
            handleDebugArguments()
        }
        if suppressRelayedDocumentOpens {
            // AppKit の引数中継は起動シーケンス内で届く。猶予を置いて解除し、
            // 以後の(本物の)文書オープンは通常どおり受け付ける
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(3))
                self.suppressRelayedDocumentOpens = false
            }
        }
    }

    /// 設計書 §5・§7.6: XCTest・監査では予熱のタスクや共有描画資源を作らない。
    /// 通常の起動入口と検証が同じガードを通るよう、予約をここに集約する。
    func scheduleLaunchPrewarming(for controller: ReaderWindowController) {
        guard !AutomatedRun.isXCTest, !AutomatedRun.isArchiveAudit else { return }
        // 設計書 §5: ML・MetalFX は起動せず、表示先に合わせた縮小経路だけを
        // 背面で一度温める。XCTest・書庫監査には不要な GPU 処理を持ち込まない。
        if !PowerStateMonitor.shared.shouldConserveEnergy {
            let target = DisplayColorTarget.current(window: controller.window)
            renderingPrewarmTask = Task.detached(priority: .utility) {
                await ImageResampler.shared.prewarm(displayTarget: target)
            }
        }
        // 設計書 §5: 網かけの表示を入れて起動したら、最初のページより先に網点処理のエンジンを準備する。
        // 最初のページもパイプラインを要するので、描画の予熱と違い省エネ中も行う(合成ページを処理するかは
        // サービスが省エネの判定で決める)。スナップショット実行でも行う。コンパイルはサービスが
        // userInitiated で積む(utility のコンパイルの後ろで最初のページが待たないように)
        if SettingsStore.shared.printAppearanceRequest != nil {
            printAppearancePrewarmTask = Task.detached(priority: .utility) {
                PrintAppearanceService.shared.prepareIfNeeded()
            }
        }
        if !AutomatedRun.isSnapshot {
            // 設計書 §5・§7.3: 起動直後の本や利用者の操作と競合しない時だけ
            // WebKit を予熱する。履歴の拡張子だけを見て NAS への照会は行わない。
            webKitPrewarmTask = Task(priority: .userInitiated) { @MainActor [weak self, weak controller] in
                guard (try? await Task.sleep(for: .seconds(3))) != nil,
                      let self, let controller else { return }
                let lastEvent = NSApp.currentEvent?.timestamp ?? 0
                let idle = ProcessInfo.processInfo.systemUptime - lastEvent >= 2
                    && !controller.isOpeningBook && !controller.isEPUBMode
                    && controller.window?.attachedSheet == nil
                let prewarmer = EPUBWebKitPrewarmer()
                self.webKitPrewarmer = prewarmer
                prewarmer.beginIfUseful(recentPaths: BookHistoryStore.shared.recentPaths(),
                                        isIdle: idle)
            }
        }
    }

    /// 起動時のキャッシュ掃除: 生存していないプロセスのスプール残骸
    /// (仕様書 §4.17 の temp 残り問題への対策)と古いサムネイルを回収する。
    private func cleanUpCaches() {
        Task.detached(priority: .utility) {
            // 旧 PNG サムネイルキャッシュは丸ごと削除(v2 HEIC で作り直す)
            ThumbnailCache.removeLegacyCacheDirectory()
            // 実際に生きている cooViewer の pid 集合と照合する(Debug の ad-hoc
            // ビルドも同じ bundle id。pid 再利用の誤判定については
            // removeStaleSpoolDirectories の注記)
            let livePids = Set(NSRunningApplication.runningApplications(
                withBundleIdentifier: "jp.coo.cooViewer")
                .map { $0.processIdentifier })
            ArchiveSource.removeStaleSpoolDirectories(
                in: ArchiveSource.spoolRoot(), livePids: livePids)
            let cacheDays = await SettingsStore.shared.thumbnailCacheDays
            await ThumbnailCache.shared.trimDiskCache(olderThanDays: cacheDays)
            // 超解像キャッシュもサムネイルと同じ保持日数で回収する
            MLSuperResolver.trimDiskCache(olderThanDays: cacheDays)
        }
    }

    /// 動作検証用の隠し引数(スクリーンショット権限なしで描画結果を確認するため):
    /// --open <path> で本を開き、--snapshot <path> で 2 秒後に contentView を
    /// PNG 出力して終了する。
    /// `--engine` だけは Finder 経由の文書オープンより先に必要なため、
    /// applicationWillFinishLaunching で適用済みとする(設計書 §2.4)。
    private func handleDebugArguments() {
        let arguments = CommandLine.arguments
        if let index = arguments.firstIndex(of: "--dump-window-state"),
           index + 1 < arguments.count {
            // 検証用: 全画面遷移が落ち着いた後のウインドウ状態を書き出して終了
            let path = arguments[index + 1]
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(3))
                if let window = self.readerWindowController?.window {
                    let state = "fullscreen=\(window.styleMask.contains(.fullScreen))\nframe=\(window.frame)\n"
                    try? state.write(toFile: path, atomically: true, encoding: .utf8)
                }
                NSApp.terminate(nil)
            }
        }
        if let index = arguments.firstIndex(of: "--dump-first-responder"),
           index + 1 < arguments.count {
            // 検証用: キーウインドウの first responder 型名を書き出して終了
            // (EPUB⇔画像本のモード切替でフォーカスが戻るかの確認)
            let path = arguments[index + 1]
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(3))
                let name = self.readerWindowController?.window?.firstResponder
                    .map { String(describing: type(of: $0)) } ?? "nil"
                try? name.write(toFile: path, atomically: true, encoding: .utf8)
                NSApp.terminate(nil)
            }
        }
        if let index = arguments.firstIndex(of: "--appearance"),
           index + 1 < arguments.count {
            // 検証用: 外観を強制(dark / light)。EPUB テーマ追従等の確認
            NSApp.appearance = NSAppearance(
                named: arguments[index + 1] == "dark" ? .darkAqua : .aqua)
        }
        if let index = arguments.firstIndex(of: "--open"), index + 1 < arguments.count {
            // --at-page <1 始まり> で開始ページも指定できる(検証用)
            var page: Int?
            if let pageIndex = arguments.firstIndex(of: "--at-page"),
               pageIndex + 1 < arguments.count, let number = Int(arguments[pageIndex + 1]) {
                page = number - 1
            }
            readerWindowController?.openBook(
                at: URL(fileURLWithPath: arguments[index + 1]), atPage: page)
        } else if SettingsStore.shared.openLastFolder,
                  !arguments.contains("--show-open-failure"),
                  !arguments.contains("--show-partial-open"),
                  !arguments.contains("--show-open-failure-volume"),
                  !arguments.contains("--show-opening-retry"),
                  !AutomatedRun.isXCTest, !didOpenDocumentAtLaunch {
            // 起動時に前回の本を開く(仕様書 §6.1 OpenLastFolder、既定 YES)。
            // XCTest のホストとしての起動では開かない: ユーザーの実データに
            // 触れない・履歴を汚さない・モーダルでテストを止めないため。
            // 実在確認(死んだ NAS では SMB タイムアウトまで返らない)はメイン
            // アクター外で行い、待つ間に書類が開かれていたら譲る
            Task { @MainActor in
                guard let recent = await BookHistoryStore.shared.mostRecentExistingBook(),
                      !self.didOpenDocumentAtLaunch,
                      let controller = self.readerWindowController,
                      !controller.isOpeningBook, controller.currentBookFileURL == nil
                else { return }
                controller.openBook(at: URL(fileURLWithPath: recent.path))
            }
        }
        if arguments.contains("--show-thumbnails") {
            // 本のロード完了を待ってからサムネイルオーバーレイを開く
            // (EPUB モードなら画面単位の一覧)
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(1))
                self.readerWindowController?.toggleThumbnailOverlay()
            }
        }
        if arguments.contains("--show-bookmark-editor") {
            // 検証用: シートではなく通常ウインドウで表示する(シートの
            // NSHostingView は layer.render/cacheDisplay のどちらでも写らないため)
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(1))
                guard let book = self.readerWindowController?.book else { return }
                let window = NSWindow(contentViewController: NSHostingController(
                    rootView: BookmarkEditorView(
                        bookmarks: [
                            .init(name: "bookmark1", pageIndex: 1),
                            .init(name: "お気に入りの見開き", pageIndex: 3),
                        ],
                        pageCount: book.pageCount,
                        onSave: { _ in }, onClose: {})))
                window.makeKeyAndOrderFront(nil)
                self.debugPreviewWindow = window
            }
        }
        // 検証用: --then-* のナビゲーション系フラグはコマンドライン順に、
        // 1 秒の最低間隔と表示整定待ちを挟んで逐次実行する(組合せ・繰り返しの検証: 例
        // --then-goto-percent 100 --then-next-page で巻末超えの着地確認)。
        // --then-previous-book / --then-next-book: 前/次の本へ(Ctrl+D 相当)
        // --then-next-page: ページ送り(EPUB はリフローのページ送りに分岐)
        // --then-toggle-slideshow: スライドショーの開始/停止を直接切り替える
        // --then-goto-percent N: 比率ジャンプ(数字キー 0-9 の goToPercent 経路)
        // --then-search Q / --then-next-hit / --then-previous-hit: EPUB 本文検索
        var navigationSteps: [@MainActor () -> Void] = []
        var argIndex = 0
        while argIndex < arguments.count {
            switch arguments[argIndex] {
            case "--then-previous-book", "--then-next-book":
                let forward = arguments[argIndex] == "--then-next-book"
                navigationSteps.append { [weak self] in
                    self?.readerWindowController?.openAdjacentBook(forward: forward)
                }
            case "--then-next-page":
                navigationSteps.append { [weak self] in
                    self?.readerWindowController?.nextPage(nil)
                }
            case "--then-toggle-slideshow":
                navigationSteps.append { [weak self] in
                    self?.readerWindowController?.toggleSlideshow()
                }
            case "--then-show-thumbnails":
                // サムネイル一覧のトグル(EPUB 入場後に開く検証用)
                navigationSteps.append { [weak self] in
                    self?.readerWindowController?.toggleThumbnailOverlay()
                }
            case "--then-rapid-thumbnails":
                // 検証用: サムネイル一覧を約 70ms 間隔で N 回トグルする
                // (t キー連打の再現。奇数なら開いた状態で終わる)
                if argIndex + 1 < arguments.count,
                   let count = Int(arguments[argIndex + 1]) {
                    argIndex += 1
                    // 連打は fire-and-forget(1 秒間隔の逐次実行の唯一の例外)。
                    // 撮影は rapidWait が所要時間ぶん遅延を補償する
                    navigationSteps.append { [weak self] in
                        Task { @MainActor in
                            for _ in 0..<max(0, count) {
                                self?.readerWindowController?.toggleThumbnailOverlay()
                                try? await Task.sleep(for: .milliseconds(70))
                            }
                        }
                    }
                }
            case "--then-side-click":
                if argIndex + 1 < arguments.count,
                   let button = Int64(arguments[argIndex + 1]) {
                    argIndex += 1
                    let dx: CGFloat
                    if argIndex + 1 < arguments.count,
                       let offset = Double(arguments[argIndex + 1]) {
                        argIndex += 1
                        dx = CGFloat(offset)
                    } else {
                        dx = 0
                    }
                    navigationSteps.append { [weak self] in
                        guard let readerWindowController = self?.readerWindowController,
                              let window = readerWindowController.window,
                              let contentView = window.contentView else { return }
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
                            if readerWindowController.isEPUBMode {
                                _ = readerWindowController.handleEPUBMouseEvent(inputEvent)
                            } else {
                                let readerView = readerWindowController.readerViewForInput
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
                }
            case "--then-play-narration":
                // 音声メディアオーバーレイ再生を開始(SMIL 同期ハイライトの検証用)
                navigationSteps.append { [weak self] in
                    self?.readerWindowController?.toggleMediaOverlayMenu(nil)
                }
            case "--then-show-bubble":
                // ページバーのホバーバブル表示(ホバーは再現不能のため)
                if argIndex + 1 < arguments.count,
                   let fraction = Double(arguments[argIndex + 1]) {
                    argIndex += 1
                    navigationSteps.append { [weak self] in
                        self?.readerWindowController?
                            .debugShowPageBarBubble(fraction: fraction)
                    }
                }
            case "--then-goto-percent":
                if argIndex + 1 < arguments.count,
                   let percent = Double(arguments[argIndex + 1]) {
                    argIndex += 1
                    navigationSteps.append { [weak self] in
                        self?.readerWindowController?.performEPUB(
                            .goToPercent, value: percent, leftHalf: nil)
                    }
                }
            case "--then-goto-page":
                // ページ番号ジャンプ(§5.8 の EPUB 版。モーダルを介さず
                // epubGoToPage を直接叩いて着地を確認する)
                if argIndex + 1 < arguments.count,
                   let page = Int(arguments[argIndex + 1]) {
                    argIndex += 1
                    navigationSteps.append { [weak self] in
                        self?.readerWindowController?.epubGoToPage(page)
                    }
                }
            case "--then-toggle-loupe":
                // ヘッドレスではマウス位置が不定なので EPUB 画面中央へ固定する
                navigationSteps.append { [weak self] in
                    self?.readerWindowController?.debugToggleEPUBLoupeAtCenter()
                }
            case "--then-toggle-halftone":
                // 網かけの表示をキー操作 55 と同じ経路で切り替える(defaults を書き、applySettings が
                // 表示を差し替える。設計書 §5)。引数ドメインの -HalftoneDisplayMode は書き込みを覆い隠すので
                // 併用しない
                navigationSteps.append { [weak self] in
                    self?.readerWindowController?.perform(.toggleHalftoneDisplay, value: nil, leftHalf: nil)
                }
            case "--then-toggle-bookmark":
                // リフローしおりのトグルを直接叩く E2E 検証用(仕様書 §4.7.1)
                navigationSteps.append { [weak self] in
                    self?.readerWindowController?.toggleEPUBBookmark()
                }
            case "--then-next-bookmark":
                navigationSteps.append { [weak self] in
                    self?.readerWindowController?.goToEPUBBookmark(next: true)
                }
            case "--then-previous-bookmark":
                navigationSteps.append { [weak self] in
                    self?.readerWindowController?.goToEPUBBookmark(next: false)
                }
            case "--then-search":
                if argIndex + 1 < arguments.count {
                    let query = arguments[argIndex + 1]
                    argIndex += 1
                    navigationSteps.append { [weak self] in
                        self?.readerWindowController?.debugSearchEPUB(query)
                    }
                }
            case "--then-next-hit":
                navigationSteps.append { [weak self] in
                    self?.readerWindowController?.findNextEPUBMenu(nil)
                }
            case "--then-previous-hit":
                navigationSteps.append { [weak self] in
                    self?.readerWindowController?.findPreviousEPUBMenu(nil)
                }
            default:
                break
            }
            argIndex += 1
        }
        var navTask: Task<Void, Never>?
        if !navigationSteps.isEmpty {
            let shouldDumpSearchLanding = arguments.contains("--then-search")
                && (arguments.contains("--then-next-hit")
                    || arguments.contains("--then-previous-hit"))
            navTask = Task { @MainActor in
                for step in navigationSteps {
                    try? await Task.sleep(for: .seconds(1))
                    await self.readerWindowController?.debugAwaitDisplaySettled()
                    step()
                }
                // 最終 hit の非同期着地と didMoveTo まで待ち、実表示の N/M を出す。
                if shouldDumpSearchLanding {
                    await self.readerWindowController?.debugAwaitDisplaySettled()
                    if let output = self.readerWindowController?
                        .debugEPUBSearchLandingOutput() {
                        print(output)
                    }
                }
            }
        }
        if arguments.contains("--then-toggle-cover-single") {
            // 検証用: 表示後に「表紙を単ページで表示」を切り替え、現在の
            // 見開きが即座に組み直されることをスナップショットで確認する
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(1))
                self.readerWindowController?.toggleCoverSingleMenu(nil)
            }
        }
        if arguments.contains("--show-file-info") {
            // 検証用: ファイル情報パネルを開く(--snapshot はパネルを撮る)
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(1))
                self.readerWindowController?.showFileInfo()
            }
        }
        if arguments.contains("--show-opening-progress") || arguments.contains("--show-opening-retry") {
            // 検証用: オープン進捗 HUD を固定内容で表示(スナップショット撮影)
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(1))
                self.readerWindowController?.debugShowOpeningProgress(
                    retrying: arguments.contains("--show-opening-retry"))
            }
        }
        if arguments.contains("--show-open-failure") || arguments.contains("--show-open-failure-volume") {
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(1))
                await self.readerWindowController?.debugShowOpenFailure(
                    volumeUnavailable: arguments.contains("--show-open-failure-volume"))
            }
        }
        if arguments.contains("--show-partial-open") {
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(1))
                await self.readerWindowController?.debugShowPartialOpen()
            }
        }
        if arguments.contains("--show-activity") {
            // 検証用: アクティビティ窓を開いて撮る(更新ループが本データを
            // 拾うまで少し早めに開く)
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(0.4))
                self.showActivity(nil)
            }
        }
        if let index = arguments.firstIndex(of: "--zoom"), index + 1 < arguments.count,
           let scale = Double(arguments[index + 1]) {
            // 検証用: 中心を基点に指定倍率へ連続ズームした状態で撮る
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(1))
                self.readerWindowController?.readerViewForInput
                    .debugSetZoom(CGFloat(scale))
            }
        }
        if let index = arguments.firstIndex(of: "--show-gesture-hud"),
           index + 1 < arguments.count {
            // 検証用: ジェスチャ方向 HUD を表示した状態で撮影する
            // (方向は left|right|up|down。割当名は実際のバインディングを引く)
            let direction = arguments[index + 1]
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(1))
                self.readerWindowController?.debugShowGestureHUD(named: direction)
            }
        }
        if let index = arguments.firstIndex(of: "--show-password-dialog"),
           index + 1 < arguments.count {
            // 検証用: パスワードダイアログ(保存チェックボックス付き)を
            // レイアウトして撮る(runModal せずウインドウ内容を撮影)
            let path = arguments[index + 1]
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(1))
                guard let accessory = self.readerWindowController?
                    .debugPasswordAccessory()
                else { NSApp.terminate(nil); return }
                self.writeCachedSnapshot(of: accessory, to: path)
                NSApp.terminate(nil)
            }
        }
        if let index = arguments.firstIndex(of: "--then-open"), index + 1 < arguments.count {
            // 検証用: 最初の本(とサムネイル)を表示した後に別の本へ切り替える
            // (本の切替をまたぐサムネイル一覧の描画確認のため)
            let path = arguments[index + 1]
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(1.5))
                self.readerWindowController?.openBook(at: URL(fileURLWithPath: path))
            }
        }
        if let index = arguments.firstIndex(of: "--dump-print-appearance-stats"), index + 1 < arguments.count,
           !arguments.contains("--snapshot") {
            // 検証用: --snapshot なしでも、--then の完了と表示整定を待ち、さらに 2 秒後に網点処理の統計を
            // JSON で書き出して終了する(撮影と同じ時点。性能の測定で使う。設計書 §5)
            let path = arguments[index + 1]
            let statsNavigationTask = navTask
            Task { @MainActor in
                await statsNavigationTask?.value
                await self.readerWindowController?.debugAwaitDisplaySettled()
                try? await Task.sleep(for: .seconds(2))
                self.writePrintAppearanceStats(to: path)
                NSApp.terminate(nil)
            }
        }
        if let index = arguments.firstIndex(of: "--snapshot"), index + 1 < arguments.count {
            let path = arguments[index + 1]
            // 連打ステップは自分の所要時間(N×70ms)+整定のぶん撮影を遅らせる
            var rapidWait = 0.0
            var scanIndex = 0
            while scanIndex < arguments.count {
                if arguments[scanIndex] == "--then-rapid-thumbnails",
                   scanIndex + 1 < arguments.count,
                   let count = Int(arguments[scanIndex + 1]) {
                    rapidWait += Double(count) * 0.07 + 2
                }
                scanIndex += 1
            }
            let snapshotNavigationTask = navTask
            Task { @MainActor in
                await snapshotNavigationTask?.value
                await self.readerWindowController?.debugAwaitDisplaySettled()
                try? await Task.sleep(for: .seconds(2 + rapidWait))
                // 検証用: スライドショーが別の本へ移ったかを stdout で判定する
                if arguments.contains("--dump-current-book") {
                    print(self.readerWindowController?.currentBookFileURL?
                        .lastPathComponent ?? "nil")
                }
                // 検証用: サムネイル機構の内部状態を stdout へ出力
                // (--dump-thumbnail-stats。欠けセルの原因判別用)
                if arguments.contains("--dump-thumbnail-stats") {
                    let stats = await ThumbnailCache.shared.debugStats()
                    var protectedFlag = "n/a"
                    if let source = self.readerWindowController?.book?.source {
                        protectedFlag = String(await source.containsProtectedContent())
                    }
                    print("[thumbnail-stats] protected=\(protectedFlag)\n\(stats)")
                }
                // 検証用: 網点処理の統計を JSON で書き出す(撮影と同じ時点。設計書 §5)
                if let statsIndex = arguments.firstIndex(of: "--dump-print-appearance-stats"),
                   statsIndex + 1 < arguments.count {
                    self.writePrintAppearanceStats(to: arguments[statsIndex + 1])
                }
                // アクティビティ窓が開いていれば ImageRenderer で撮る
                // (NSHostingView + ScrollView はヘッドレスの cacheDisplay で
                // テキストが写らないため。FileInfoView と同じ流儀)
                if let monitor = self.activityMonitor {
                    let renderer = ImageRenderer(
                        content: ActivityView(monitor: monitor, embedInScroll: false)
                            .frame(width: 420)
                            .background(Color(nsColor: .windowBackgroundColor)))
                    renderer.scale = 2
                    if let cgImage = renderer.cgImage {
                        try? NSBitmapImageRep(cgImage: cgImage)
                            .representation(using: .png, properties: [:])?
                            .write(to: URL(fileURLWithPath: path))
                    }
                    NSApp.terminate(nil)
                    return
                }
                // しおり編集シート/ファイル情報パネルが開いていればそちらを撮る
                // (NSHostingView は反転補正)
                if self.readerWindowController?.isEPUBMode == true {
                    // EPUB モードは WKWebView のため layer.render に写らない。
                    // takeSnapshot 合成(EPUBReaderView.snapshot)で撮る
                    if let image = await self.readerWindowController?.epubDebugSnapshot(),
                       let tiff = image.tiffRepresentation,
                       let rep = NSBitmapImageRep(data: tiff) {
                        try? rep.representation(using: .png, properties: [:])?
                            .write(to: URL(fileURLWithPath: path))
                    }
                    NSApp.terminate(nil)
                    return
                }
                if let sheet = self.readerWindowController?.bookmarkEditorWindow {
                    self.writeCachedSnapshot(of: sheet.contentView, to: path)
                } else if let details = self.readerWindowController?
                    .fileInfoDebugDetails {
                    // パネルはヘッドレスでは表示パスを通らずレイヤーが空のため、
                    // 内容ビューを ImageRenderer で直接描画する
                    let renderer = ImageRenderer(
                        content: FileInfoContent(details: details)
                            .frame(width: FileInfoView.contentWidth)
                            .background(Color(nsColor: .windowBackgroundColor)))
                    renderer.scale = 2
                    if let cgImage = renderer.cgImage {
                        let rep = NSBitmapImageRep(cgImage: cgImage)
                        try? rep.representation(using: .png, properties: [:])?
                            .write(to: URL(fileURLWithPath: path))
                    }
                } else {
                    self.writeSnapshot(of: self.readerWindowController?.window?.contentView,
                                       to: path)
                }
                NSApp.terminate(nil)
            }
        }
        if let index = arguments.firstIndex(of: "--snapshot-settings"), index + 1 < arguments.count {
            let path = arguments[index + 1]
            showSettings(nil)
            // 検証用: --snapshot-settings-height <pt> で窓を縦に伸ばし、長いペインの下の方の行も撮る
            // (撮影はスクロール位置の外を写さないため)
            if let heightIndex = arguments.firstIndex(of: "--snapshot-settings-height"),
               heightIndex + 1 < arguments.count, let height = Double(arguments[heightIndex + 1]), height > 0,
               let window = settingsWindow {
                window.setContentSize(NSSize(width: window.contentLayoutRect.width, height: height))
            }
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(2))
                // サイドバーの NSVisualEffectView は layer.render に写らないため
                // cacheDisplay ベースで撮る(上下反転補正も不要になる)
                self.writeCachedSnapshot(of: self.settingsWindow?.contentView, to: path)
                NSApp.terminate(nil)
            }
        }
    }

    /// 網点処理の統計(PrintAppearanceService.stats() と設定・先読みの実効値)を JSON で書き出す
    private func writePrintAppearanceStats(to path: String) {
        let report = ActivitySnapshot.Halftone.current(book: readerWindowController?.book)
        try? PrintAppearanceStatsReport.json(report).write(to: URL(fileURLWithPath: path))
    }

    /// 互換用の CLI 指定を UserDefaults へ保存せず、このプロセスで今後開く本だけに
    /// 適用する。起動時の文書イベントより先に固定する(設計書 §2.4)。
    private func applyArchiveEngineArgumentOverride() {
        let arguments = CommandLine.arguments
        guard let index = arguments.firstIndex(of: "--engine"),
              index + 1 < arguments.count else { return }
        let name = arguments[index + 1]
        guard let engine = ArchiveEngineKind(rawValue: name) else {
            Logger(subsystem: "jp.coo.cooViewer", category: "ArchiveEngine").warning(
                "Ignoring unsupported archive engine: \(name, privacy: .public); this version uses KaitoKit only")
            return
        }
        SettingsStore.shared.overrideArchiveEngineForCurrentRun(engine)
    }

    /// draw(_:) ベースのビュー(SwiftUI シート等)は cacheDisplay で撮る
    private func writeCachedSnapshot(of targetView: NSView?, to path: String) {
        guard let view = targetView else { return }
        // ヘッドレス実行ではパネルが描画前のことがあるためレイアウトを確定させる
        view.layoutSubtreeIfNeeded()
        view.displayIfNeeded()
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?
            .write(to: URL(fileURLWithPath: path))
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
        let rep = NSBitmapImageRep(cgImage: image)
        try? rep.representation(using: .png, properties: [:])?
            .write(to: URL(fileURLWithPath: path))
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        // 検証実行(--open)では AppKit が起動時に引数パスを文書として渡して
        // くることがあり、--at-page 指定なしの open が後追いで発行されて開始
        // ページ指定を上書きしてしまうため、起動直後の分だけ無視する
        // (恒久ガードにすると、その後の Finder からのオープンまで捨ててしまう)
        guard !suppressRelayedDocumentOpens else { return }
        guard let url = urls.first else { return }
        // 起動時のダブルクリック起動では didFinishLaunching(前回の本の
        // 自動オープン)より先に届くことがある。後から前回の本で上書き
        // されないよう記録する(仕様書 §6.1)
        didOpenDocumentAtLaunch = true
        if let controller = readerWindowController {
            controller.openBook(at: url)
        } else {
            // didFinishLaunching より先に届いた場合はウインドウがまだ無い。
            // 落とさず保留し、起動完了時に開く
            pendingLaunchOpenURL = url
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        renderingPrewarmTask?.cancel()
        webKitPrewarmTask?.cancel()
        webKitPrewarmer?.cancel()
        DeferredImageWriter.shared.cancelAll(stopping: true)
        readerWindowController?.saveStateBeforeTermination()
        // 開いたままの EPUB のステージングコピーは参照が残り deinit で消えないので、
        // 次回起動の掃除を待たずここで消す(設計書 §5 後始末。書庫スプールは従来どおり)
        EPUBStagingArea.shared.removeDirectoryAtTermination()
    }

    /// Dock アイコンクリック等での再オープン(ウインドウを閉じた後の再表示)
    func applicationShouldHandleReopen(_ sender: NSApplication,
                                       hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            readerWindowController?.showWindow(nil)
        }
        return true
    }

    // MARK: - Actions

    @objc func showSettings(_ sender: Any?) {
        if settingsWindow == nil {
            // 自動アップデート設定は起動済み updater 経由で即時反映する。未起動の
            // スナップショット/XCTest では nil を渡し UserDefaults 直読みに委ねる
            let settingsUpdater: SPUUpdater? =
                (AutomatedRun.isSnapshot || AutomatedRun.isXCTest) ? nil : updaterController.updater
            let window = NSWindow(contentViewController: NSHostingController(
                rootView: SettingsView(updater: settingsUpdater, readerWindow: readerWindowController?.window)))
            window.title = String(localized: "Settings")
            // システム設定風のサイドバー+詳細構成のためリサイズ可
            window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
            window.isReleasedWhenClosed = false
            window.setContentSize(NSSize(width: 780, height: 560))
            window.center()
            settingsWindow = window
        }
        settingsWindow?.makeKeyAndOrderFront(nil)
    }

    /// アクティビティ窓(バックグラウンド処理・メモリの計画と実態)。
    /// 開いている間だけ更新し、閉じたら停止する
    @objc func showActivity(_ sender: Any?) {
        if activityWindow == nil {
            let monitor = ActivityMonitor(controller: readerWindowController)
            activityMonitor = monitor
            let window = NSWindow(contentViewController: NSHostingController(
                rootView: ActivityView(monitor: monitor,
                                       setAlwaysOnTop: { [weak self] on in
                                           self?.activityWindow?.level = on ? .floating : .normal
                                       })))
            window.title = String(localized: "Activity")
            window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
            window.isReleasedWhenClosed = false
            window.setContentSize(NSSize(width: 420, height: 560))
            window.center()
            // 位置・サイズを保存(初回だけ中央、以降は AppKit の frame autosave で
            // 復元。リーダー窓と同じ流儀)。保存済みフレームがあれば center を上書き
            window.setFrameAutosaveName("ActivityWindow")
            // 保存済みの「常に最前面」を反映(onAppear でも設定するが初期化時にも)
            window.level = UserDefaults.standard.bool(forKey: "ActivityAlwaysOnTop")
                ? .floating : .normal
            window.delegate = self
            activityWindow = window
        }
        activityMonitor?.start()
        activityWindow?.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        // アクティビティ窓を閉じたら更新ループを止める(actor への query 停止)
        if (notification.object as? NSWindow) === activityWindow {
            activityMonitor?.stop()
        }
    }

    @objc func openRecentBook(_ sender: NSMenuItem) {
        guard let path = sender.representedObject as? String else { return }
        readerWindowController?.openBook(at: URL(fileURLWithPath: path))
    }

    /// Debug メニューから現在の書庫エンジンと mmap→file 再試行履歴を表示する。
    /// 読み込み調査用の診断面で、通常 UI へ実装詳細を露出させない
    /// (設計書 §2.4)。
    @objc func showArchiveEngineStatus(_ sender: Any?) {
        let currentBook = readerWindowController?.book
        Task { @MainActor in
            let diagnostics = ArchiveEngineDiagnostics.snapshot()
            var currentEngine: String?
            if let currentBook,
               currentBook.entries.indices.contains(currentBook.currentIndex) {
                let entry = currentBook.entries[currentBook.currentIndex]
                currentEngine = await currentBook.source
                    .archiveEngineKind(for: entry)?.displayName
            }
            let alert = NSAlert()
            alert.alertStyle = .informational
            alert.messageText = String(localized: "Archive Engine Status")
            let engine = currentEngine ?? String(localized: "No archive is open")
            let error = diagnostics.lastError ?? String(localized: "None")
            alert.informativeText = [
                String(format: String(localized:
                    "Engine in use for the current book: %@"), engine),
                String(format: String(localized: "Memory-map retries: %lld"),
                       Int64(diagnostics.mmapRetryCount)),
                String(format: String(localized: "Last error: %@"), error),
            ].joined(separator: "\n")
            alert.addButton(withTitle: String(localized: "OK"))
            alert.runModal()
        }
    }

    @objc func openDocument(_ sender: Any?) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.message = String(localized: "Choose a folder, archive, or PDF to read.")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        readerWindowController?.openBook(at: url)
    }
}
