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

    /// スナップショット系の検証実行(統計だけの書き出しも含む)
    static var isSnapshot: Bool { VerificationCommandLine.current.isSnapshotRun }

    static var isArchiveAudit: Bool { VerificationCommandLine.current.contains("--audit-archives") }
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
    private var suppressRelayedDocumentOpens = VerificationCommandLine.current.contains("--open")
    /// 検証用に開いた一時ウインドウを、終了まで持たせる
    private var verificationRunner: VerificationRunner?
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
        checkArchiveEngineArgument()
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
            runVerificationCommandLine(for: controller)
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

    /// 検証用の隠し引数を実行する(開発ガイド §2)。本を開く順番を引数と揃えるため、
    /// 引数の無い通常の起動で前回の本を開くのもここから始める
    private func runVerificationCommandLine(for controller: ReaderWindowController) {
        let runner = VerificationRunner(
            commandLine: .current, controller: controller,
            windows: .init(
                showSettings: { [weak self] in
                    self?.showSettings(nil)
                    return self?.settingsWindow
                },
                showActivity: { [weak self] in self?.showActivity(nil) },
                activityMonitor: { [weak self] in self?.activityMonitor }))
        verificationRunner = runner
        runner.run(openLastBook: openLastBookIfEnabled)
    }

    /// 起動時に前回の本を開く(仕様書 §6.1 OpenLastFolder、既定 YES)。
    /// XCTest のホストとしての起動では開かない: ユーザーの実データに
    /// 触れない・履歴を汚さない・モーダルでテストを止めないため。
    /// 実在確認(死んだ NAS では SMB タイムアウトまで返らない)はメイン
    /// アクター外で行い、待つ間に書類が開かれていたら譲る
    private func openLastBookIfEnabled() {
        guard SettingsStore.shared.openLastFolder,
              !AutomatedRun.isXCTest, !didOpenDocumentAtLaunch else { return }
        Task { @MainActor in
            guard let recent = await BookHistoryStore.shared.mostRecentExistingBook(),
                  !self.didOpenDocumentAtLaunch,
                  let controller = self.readerWindowController,
                  !controller.isOpeningBook, controller.currentBookFileURL == nil
            else { return }
            controller.openBook(at: URL(fileURLWithPath: recent.path))
        }
    }

    /// 互換用の `--engine` を受理し、未知の名前だけ警告する(設計書 §2.4)。実装は KaitoKit のみなので
    /// 選択には影響せず、UserDefaults へも保存しない。
    private func checkArchiveEngineArgument() {
        guard let name = VerificationCommandLine.current.value(after: "--engine") else { return }
        if ArchiveEngineKind(rawValue: name) == nil {
            Logger(subsystem: "jp.coo.cooViewer", category: "ArchiveEngine").warning(
                "Ignoring unsupported archive engine: \(name, privacy: .public); this version uses KaitoKit only")
        }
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
