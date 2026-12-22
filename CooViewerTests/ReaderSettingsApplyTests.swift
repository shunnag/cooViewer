import AppKit
import PrintAppearanceKit
import Washi
import XCTest
@testable import cooViewer

/// 設定の反映(設計書 §7.5)。変わった設定は種類ごとに即時反映し、無関係な defaults の書込(ウインドウ枠の
/// 自動保存など)では何も適用し直さない(cooViewer-b4xr)。本番では defaults の変更通知が runloop ごとに
/// 1 回 applySettings を呼ぶので、ここでは同じ入口を直接呼ぶ。
@MainActor
final class ReaderSettingsApplyTests: XCTestCase {
    // MARK: - 無関係な書込

    func testUnrelatedWriteDoesNotReapplyAnything() async throws {
        let reader = try await makeReader()
        reader.controller.applySettings()
        await settle()

        let marker = NSColor(srgbRed: 1, green: 0, blue: 1, alpha: 1)
        reader.controller.bindings = Self.emptyBindings
        reader.controller.pageLabel.font = .systemFont(ofSize: 31)
        reader.controller.pageLabel.textColor = marker
        reader.controller.readerViewForInput.backgroundColor = marker
        reader.pageBar.readColor = marker
        reader.controller.pageLabel.isHidden = true
        reader.book.prefetchAhead = 99
        reader.defaults.set("0 0 640 480 0 0 1920 1080 ", forKey: "NSWindow Frame ReaderWindow")
        reader.defaults.set(true, forKey: "LastWindowWasFullscreen")
        reader.controller.applySettings()
        await settle()

        XCTAssertTrue(reader.controller.bindings.keyNormal.isEmpty)
        XCTAssertEqual(reader.controller.pageLabel.font?.pointSize, 31)
        XCTAssertEqual(reader.controller.pageLabel.textColor, marker)
        XCTAssertEqual(reader.controller.readerViewForInput.backgroundColor, marker)
        XCTAssertEqual(reader.pageBar.readColor, marker)
        XCTAssertTrue(reader.controller.pageLabel.isHidden)
        XCTAssertEqual(reader.book.prefetchAhead, 99)

        // 変わった種類だけを適用し、ほかの種類は巻き込まない
        reader.defaults.set(20.0, forKey: "PageNumFontSize")
        reader.controller.applySettings()
        await settle()

        XCTAssertEqual(reader.controller.pageLabel.font?.pointSize, 20)
        XCTAssertTrue(reader.controller.bindings.keyNormal.isEmpty)
        XCTAssertEqual(reader.controller.readerViewForInput.backgroundColor, marker)
        XCTAssertTrue(reader.controller.pageLabel.isHidden)
        XCTAssertEqual(reader.book.prefetchAhead, 99)
    }

    /// 開いている途中に変わった設定は、次の反映で採用済みの本へ届く(設定が同じでも本が替われば照合する)
    func testReplacedBookIsBroughtUpToDateWithoutAnotherSettingChange() async throws {
        let reader = try await makeReader()
        reader.defaults.set(600, forKey: "SingleSetting")
        reader.defaults.set(true, forKey: "SpreadCoverSingle")
        reader.controller.applySettings()

        let next = try await Book.open(source: SettingsProbeSource())
        XCTAssertNotEqual(next.singleSetting, 600)
        reader.controller.replaceBook(next)
        reader.controller.applySettings()

        XCTAssertEqual(next.singleSetting, 600)
        XCTAssertTrue(next.coverSingleFirst)
        XCTAssertEqual(next.printAppearanceLevel, nil)
    }

    /// 先読みの深さは表示寸法からも決まる。リサイズの後は設定の書込を待たずに組み直す(設計書 §5)
    func testResizeRecomputesPrefetchDepthWithoutASettingsWrite() async throws {
        let reader = try await makeReader()
        let controller = reader.controller
        try await assertRecomputesPrefetchDepth(reader) {
            controller.windowDidEndLiveResize(
                Notification(name: NSWindow.didEndLiveResizeNotification, object: controller.window))
        }
        // ズームのようなライブでないリサイズは終了の通知が来ない
        try await assertRecomputesPrefetchDepth(reader) {
            controller.windowDidResize(Notification(name: NSWindow.didResizeNotification, object: controller.window))
        }
    }

    /// 全画面の出入りの記録(LastWindowWasFullscreen)は控えの外なので、最終の寸法での組み直しは自分で行う
    func testFullScreenTransitionsRecomputePrefetchDepthWithoutASettingsWrite() async throws {
        let reader = try await makeReader()
        let controller = reader.controller
        try await assertRecomputesPrefetchDepth(reader) {
            controller.windowDidEnterFullScreen(
                Notification(name: NSWindow.didEnterFullScreenNotification, object: controller.window))
        }
        XCTAssertTrue(controller.settings.lastWindowWasFullscreen)
        try await assertRecomputesPrefetchDepth(reader) {
            controller.windowDidExitFullScreen(
                Notification(name: NSWindow.didExitFullScreenNotification, object: controller.window))
        }
        XCTAssertFalse(controller.settings.lastWindowWasFullscreen)
    }

    private func assertRecomputesPrefetchDepth(_ reader: Reader, line: UInt = #line,
                                               after event: () -> Void) async throws {
        reader.controller.applySettings()
        await reader.controller.refreshDisplay()
        await settle()
        XCTAssertFalse(reader.controller.readerViewForInput.images.isEmpty, line: line)
        let depth = reader.book.prefetchAhead
        reader.book.prefetchAhead = 99
        event()
        let recomputed = await waitUntil { reader.book.prefetchAhead == depth }
        XCTAssertTrue(recomputed, line: line)
    }

    /// 本や EPUB モードの出入りだけでも、ページ番号とバーの有無を次の反映で合わせる
    func testIndicatorsFollowTheDisplayedContextWithoutASettingChange() async throws {
        let reader = try await makeReader()
        let controller = reader.controller
        func assertVisible(label: Bool, bar: Bool, line: UInt = #line) {
            controller.applySettings()
            XCTAssertEqual(!controller.pageLabel.isHidden, label, "ページ番号", line: line)
            XCTAssertEqual(!reader.pageBar.isHidden, bar, "ページバー", line: line)
        }
        assertVisible(label: true, bar: true)
        controller.replaceBook(nil)
        assertVisible(label: false, bar: false)
        // 全文の実測が済むまで EPUB の番号は出せないが、バーは本全体の進捗を示す
        controller.epubSession = try makeEPUBSession()
        assertVisible(label: false, bar: true)
        controller.epubSession?.end()
        controller.epubSession = nil
        assertVisible(label: false, bar: false)
        controller.replaceBook(try await Book.open(source: SettingsProbeSource()))
        assertVisible(label: true, bar: true)
    }

    // MARK: - 控えの範囲

    /// 適用に使う設定はどれも控えの比較に入り、読書や起動だけに使う設定は入らない
    func testSnapshotChangesExactlyForTheSettingsItApplies() throws {
        let suite = "test.cooViewer.settings-snapshot.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsStore(defaults: defaults)
        settings.registerDefaults()
        func check(_ values: [String: Any], changes: Bool, line: UInt = #line) {
            let base = ReaderSettingsSnapshot(settings)
            for (key, value) in values {
                defaults.set(value, forKey: key)
                XCTAssertEqual(ReaderSettingsSnapshot(settings) != base, changes, key, line: line)
                defaults.removeObject(forKey: key)
                XCTAssertEqual(ReaderSettingsSnapshot(settings), base, key, line: line)
            }
        }
        let color = [0.25, 0.5, 0.75, 1]
        check([
            "LoupeRate": 3.0, "ViewBackgroundColorSRGB": [0.25, 0.5, 0.75], "ThumbnailCellSize": 240.0,
            "PageNumFontFamily": "Helvetica", "PageNumFontSize": 18.0, "TextColorSRGBA": color,
            "TextBGColorSRGBA": color, "TextBorderColorSRGBA": color, "PageBarBGColorSRGBA": color,
            "PageBarBorderColorSRGBA": color, "PageBarReadedColorSRGBA": color,
            "PageNumPosition": 3, "PageBarPosition": 3, "PageBarSize": ["width": 320.0, "height": 24.0],
            "ShowNumber": false, "ShowPageBar": false, "PageNumAutoHide": true, "PageBarAutoHide": true,
            "Interpolation": 3, "NoiseReductionLevel": 1, "HalftoneDisplayMode": 1, "FitMode": 1,
            "SingleSetting": 650, "SpreadCoverSingle": true, "PlayAnimatedImages": false,
            "AdvancedSettingsEnabled": true, "AdaptiveMediaTuning": false,
        ], changes: true)
        check([
            "PageTurnAnimation": 2, "EPUBFontScale": 1.5, "EPUBPinchFontScale": false, "EPUBPageMargins": 2,
            "EPUBDefaultFont": "Hiragino Mincho ProN", "EPUBTheme": 2, "EPUBForceReadableColors": false,
            "EPUBFootnotePopover": false, "EPUBHidesFootnoteAsides": true, "EPUBLineHeightScale": 1.5,
            "EPUBLetterSpacing": 1, "EPUBParagraphSpacing": 1, "EPUBForceFont": true, "EPUBHidesRuby": true,
            "EPUBShowsPrintPage": true, "WheelSensitivity": 0.0, "SwipeToTurnPage": false,
            "FlipSwipeDirection": false,
        ], changes: true)
        check([
            "NSWindow Frame ReaderWindow": "0 0 640 480 0 0 1920 1080 ", "LastWindowWasFullscreen": true,
            "ReadMode": 2, "SortMode": 1, "SlideshowDelay": 5.0, "WheelSensitivity": 2.0,
            "HalftoneDisplayStrength": 2, "AdvancedPrefetchAhead": 20,
        ], changes: false)

        // 親の設定が入のときだけ効く設定
        defaults.set(1, forKey: "HalftoneDisplayMode")
        defaults.set(true, forKey: "AdvancedSettingsEnabled")
        check([
            "HalftoneDisplayStrength": 2, "AdvancedPrefetchAhead": 20, "AdvancedPrefetchBehind": 7,
            "AdvancedDisplayPixelCap": 8192, "AdvancedSpoolLimitGB": 3, "AdvancedSpoolPolicy": 2,
        ], changes: true)
        check(["AdvancedPrepareNextBookPages": 9, "AdvancedThumbnailCacheDays": 9], changes: false)
    }

    // MARK: - 種類ごとの即時反映

    func testBindingChangesApplyLive() async throws {
        let reader = try await makeReader()
        // 割当は標準の defaults から読むので、保存領域に触れない引数ドメインで差し替える
        let previous = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
        defer { UserDefaults.standard.setVolatileDomain(previous, forName: UserDefaults.argumentDomain) }
        func save(_ values: [String: Any]) {
            UserDefaults.standard.setVolatileDomain(previous.merging(values) { _, new in new },
                                                    forName: UserDefaults.argumentDomain)
            reader.controller.applySettings()
        }
        func key(_ name: String) -> [[String: Any]] { [["action": 0, "key": name, "modifier": 0]] }
        let mouse: [[String: Any]] = [["action": 0, "button": 0, "modifier": 0]]

        var values: [String: Any] = ["KeyArray": key("n"), "KeyArrayUserEdited": true,
                                     "MouseArray": mouse, "MouseArrayUserEdited": false]
        save(values)
        XCTAssertEqual(reader.controller.bindings.keyNormal.map(\.key), ["n"])
        XCTAssertEqual(reader.controller.bindings.mouseNormal.map(\.button), [0, 3, 4], "未編集なら既定を補う")

        values["KeyArray"] = key("m")
        save(values)
        XCTAssertEqual(reader.controller.bindings.keyNormal.map(\.key), ["m"])

        values["MouseArrayUserEdited"] = true
        save(values)
        XCTAssertEqual(reader.controller.bindings.mouseNormal.map(\.button), [0], "印だけの変更も読み直す")

        values["KeyArrayUserEdited"] = false
        save(values)
        XCTAssertGreaterThan(reader.controller.bindings.keyNormal.count, 1)

        for name in ["KeyArrayMode2", "KeyArrayMode3"] { values[name] = key("v") }
        for name in ["MouseArrayMode2", "MouseArrayMode3"] { values[name] = mouse }
        save(values)
        XCTAssertEqual(reader.controller.bindings.keyMode2.map(\.key), ["v"])
        XCTAssertEqual(reader.controller.bindings.keyMode3.map(\.key), ["v"])
        XCTAssertEqual(reader.controller.bindings.mouseMode2.map(\.button), [0])
        XCTAssertEqual(reader.controller.bindings.mouseMode3.map(\.button), [0])
    }

    func testIndicatorSettingsApplyLive() async throws {
        let reader = try await makeReader()
        let controller = reader.controller
        let content = try XCTUnwrap(controller.window?.contentView)
        controller.applySettings()
        content.layoutSubtreeIfNeeded()
        XCTAssertFalse(controller.pageLabel.isHidden)
        XCTAssertFalse(reader.pageBar.isHidden)
        XCTAssertLessThan(controller.pageLabel.frame.minX, content.bounds.midX)

        // 見た目
        let color = NSColor(srgbRed: 0.25, green: 0.5, blue: 0.75, alpha: 1)
        let components = [0.25, 0.5, 0.75, 1]
        for key in ["TextColorSRGBA", "TextBGColorSRGBA", "TextBorderColorSRGBA", "PageBarBGColorSRGBA",
                    "PageBarBorderColorSRGBA", "PageBarReadedColorSRGBA"] {
            reader.defaults.set(components, forKey: key)
        }
        reader.defaults.set(18.0, forKey: "PageNumFontSize")
        controller.applySettings()
        XCTAssertEqual(controller.pageLabel.textColor, color)
        XCTAssertEqual(controller.pageLabel.backgroundColor, color)
        XCTAssertEqual(controller.pageLabel.layer?.borderColor, color.cgColor)
        XCTAssertEqual(controller.pageLabel.font?.pointSize, 18)
        XCTAssertEqual(reader.pageBar.backgroundColor, color)
        XCTAssertEqual(reader.pageBar.borderColor, color)
        XCTAssertEqual(reader.pageBar.readColor, color)

        // 位置と寸法
        reader.defaults.set(3, forKey: "PageNumPosition")
        reader.defaults.set(2, forKey: "PageBarPosition")
        reader.defaults.set(["width": 320.0, "height": 24.0], forKey: "PageBarSize")
        controller.applySettings()
        content.layoutSubtreeIfNeeded()
        XCTAssertEqual(controller.pageLabel.frame.maxX, content.bounds.maxX - 8, accuracy: 1)
        XCTAssertEqual(reader.pageBar.frame.minX, 8, accuracy: 1)
        XCTAssertEqual(reader.pageBar.frame.size, CGSize(width: 320, height: 24))

        // 表示の有無
        reader.defaults.set(false, forKey: "ShowNumber")
        controller.applySettings()
        XCTAssertTrue(controller.pageLabel.isHidden)
        XCTAssertFalse(reader.pageBar.isHidden)
        reader.defaults.set(false, forKey: "ShowPageBar")
        controller.applySettings()
        XCTAssertTrue(reader.pageBar.isHidden)
        reader.defaults.set(true, forKey: "ShowNumber")
        reader.defaults.set(true, forKey: "ShowPageBar")
        controller.applySettings()
        XCTAssertFalse(controller.pageLabel.isHidden)
        XCTAssertFalse(reader.pageBar.isHidden)
    }

    /// 自動で隠れた後の切り替えも、マウスを動かさずに反映する(仕様書 §3.4)
    func testIndicatorAutoHideAppliesLive() async throws {
        let reader = try await makeReader()
        let controller = reader.controller
        for key in ["PageNumAutoHide", "PageBarAutoHide"] { reader.defaults.set(true, forKey: key) }
        controller.applySettings()
        XCTAssertFalse(controller.pageLabel.isHidden)
        controller.noteMouseMovedForIndicators()
        let hidden = await waitUntil { controller.pageLabel.isHidden && reader.pageBar.isHidden }
        XCTAssertTrue(hidden)

        reader.defaults.set(false, forKey: "PageNumAutoHide")
        controller.applySettings()
        XCTAssertFalse(controller.pageLabel.isHidden)
        XCTAssertTrue(reader.pageBar.isHidden)
        reader.defaults.set(false, forKey: "PageBarAutoHide")
        controller.applySettings()
        XCTAssertFalse(reader.pageBar.isHidden)
        reader.defaults.set(true, forKey: "PageNumAutoHide")
        controller.applySettings()
        XCTAssertTrue(controller.pageLabel.isHidden)
        XCTAssertFalse(reader.pageBar.isHidden)
    }

    func testDisplaySettingsApplyLive() async throws {
        let reader = try await makeReader()
        let controller = reader.controller
        let view = controller.readerViewForInput
        controller.applySettings()

        reader.defaults.set(ImageInterpolation.high.rawValue, forKey: "Interpolation")
        controller.applySettings()
        XCTAssertEqual(view.interpolation, .high)
        reader.defaults.set(NoiseReductionLevel.light.rawValue, forKey: "NoiseReductionLevel")
        controller.applySettings()
        XCTAssertEqual(view.noiseReductionLevel, .light)
        reader.defaults.set([1.0, 0.5, 0.25], forKey: "ViewBackgroundColorSRGB")
        controller.applySettings()
        XCTAssertEqual(view.backgroundColor, NSColor(srgbRed: 1, green: 0.5, blue: 0.25, alpha: 1))
        reader.defaults.set(240.0, forKey: ThumbnailZoomSetting.defaultsKey)
        controller.applySettings()
        XCTAssertEqual(controller.thumbnailOverlayModel.cellSize, 240)
        reader.defaults.set(ReaderFitMode.fitWidth.rawValue, forKey: "FitMode")
        controller.applySettings()
        XCTAssertEqual(view.fitMode, .fitWidth)
        reader.defaults.set(650, forKey: "SingleSetting")
        controller.applySettings()
        XCTAssertEqual(reader.book.singleSetting, 650)
        XCTAssertEqual(view.singleSetting, 650)
        reader.defaults.set(true, forKey: "SpreadCoverSingle")
        controller.applySettings()
        XCTAssertTrue(reader.book.coverSingleFirst)
        reader.defaults.set(1, forKey: "HalftoneDisplayMode")
        controller.applySettings()
        XCTAssertEqual(reader.book.printAppearanceLevel, .standard)
        reader.defaults.set(PrintAppearanceLevel.strong.rawValue, forKey: "HalftoneDisplayStrength")
        controller.applySettings()
        XCTAssertEqual(reader.book.printAppearanceLevel, .strong)
    }

    func testReadingResourceSettingsApplyLive() async throws {
        let reader = try await makeReader()
        let controller = reader.controller
        reader.defaults.set(ReaderFitMode.noScale.rawValue, forKey: "FitMode")
        controller.applySettings()
        await settle()

        reader.defaults.set(20, forKey: "AdvancedPrefetchAhead")
        reader.defaults.set(7, forKey: "AdvancedPrefetchBehind")
        reader.defaults.set(true, forKey: "AdvancedSettingsEnabled")
        controller.applySettings()
        XCTAssertEqual(reader.book.prefetchAhead, 20)
        XCTAssertEqual(reader.book.prefetchBehind, 7)
        reader.defaults.set(24, forKey: "AdvancedPrefetchAhead")
        controller.applySettings()
        XCTAssertEqual(reader.book.prefetchAhead, 24)

        reader.defaults.set(8192, forKey: "AdvancedDisplayPixelCap")
        controller.applySettings()
        let capped = await waitUntil { reader.book.displayPixelCap == 8192 }
        XCTAssertTrue(capped)

        reader.defaults.set(3, forKey: "AdvancedSpoolLimitGB")
        controller.applySettings()
        let limited = await waitUntil { await reader.source.spoolLimits.last == 3 << 30 }
        XCTAssertTrue(limited)
        reader.defaults.set(SettingsStore.SpoolPolicy.never.rawValue, forKey: "AdvancedSpoolPolicy")
        controller.applySettings()
        let policy = await waitUntil { reader.book.mediaProfile.spoolOverride == false }
        XCTAssertTrue(policy)
        reader.defaults.set(false, forKey: "AdaptiveMediaTuning")
        controller.applySettings()
        let fixed = await waitUntil { reader.book.mediaProfile.mediaClass == .unknown }
        XCTAssertTrue(fixed, "自動調整を切ると判定した媒体を使わない")
    }

    func testEPUBSettingsApplyLive() async throws {
        let reader = try await makeReader()
        let controller = reader.controller
        controller.applySettings()
        let view = EPUBReaderView()
        controller.epubView = view
        controller.epubSession = try makeEPUBSession()

        // モードへ入っただけでは同期しない(入場の側が済ませる。cooViewer-oxr.83 と同じ巻き込みを避ける)
        view.settings.fontScale = 2.5
        reader.defaults.set("0 0 640 480 0 0 1920 1080 ", forKey: "NSWindow Frame ReaderWindow")
        controller.applySettings()
        XCTAssertEqual(view.settings.fontScale, 2.5)

        reader.defaults.set(1.5, forKey: "EPUBFontScale")
        reader.defaults.set(2, forKey: "EPUBTheme")
        reader.defaults.set(PageTurnAnimation.slide.rawValue, forKey: "PageTurnAnimation")
        controller.applySettings()
        XCTAssertEqual(view.settings.fontScale, 1.5)
        XCTAssertEqual(view.settings.theme, EPUBReaderTheme(rawValue: 2))
        XCTAssertEqual(view.settings.pageTurnStyle, .slide)
        XCTAssertTrue(view.settings.wheelTurnsPages)

        reader.defaults.set(0.0, forKey: "WheelSensitivity")
        let reversed = view.settings.reversesHorizontalWheelTurn
        reader.defaults.set(!controller.settings.flipSwipeDirection, forKey: "FlipSwipeDirection")
        controller.applySettings()
        XCTAssertFalse(view.settings.wheelTurnsPages)
        XCTAssertNotEqual(view.settings.reversesHorizontalWheelTurn, reversed)

        let showsFolio = view.settings.showsPageFurniture
        XCTAssertTrue(showsFolio)
        reader.defaults.set(2, forKey: "PageNumPosition")
        controller.applySettings()
        XCTAssertFalse(view.settings.showsPageFurniture, "下配置では番号の帯と重なるノンブルを出さない")
    }

    // MARK: - 部品

    private struct Reader {
        let controller: ReaderWindowController
        let defaults: UserDefaults
        let book: Book
        let source: SettingsProbeSource
        let pageBar: PageBarView
    }

    private static let emptyBindings = BindingConfiguration(
        keyNormal: [], keyMode2: [], keyMode3: [], mouseNormal: [], mouseMode2: [], mouseMode3: [])

    /// 隔離した defaults と固定の媒体判定を持つウインドウ。変更通知は購読しない(convenience init だけが購読する)
    private func makeReader() async throws -> Reader {
        let suite = "test.cooViewer.settings-apply.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let settings = SettingsStore(defaults: defaults)
        settings.registerDefaults()
        let directory = try TestFixtures.makeTempDir()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 480),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let controller = ReaderWindowController(
            window: window, history: BookHistoryStore(defaults: defaults, directory: directory),
            settings: settings, thumbnailOverlayModel: ThumbnailOverlayModel(defaults: defaults))
        controller.mediaProbe = { _, _ in .init(profile: MediaProfile(mediaClass: .fastLocal)) }
        controller.setUpContentViews(in: window)
        let source = SettingsProbeSource()
        let book = try await Book.open(source: source)
        book.mediaProfile = MediaProfile(mediaClass: .fastLocal)
        controller.replaceBook(book)
        addTeardownBlock { @MainActor in
            controller.epubSession?.end()
            controller.epubSession = nil
            controller.replaceBook(nil)
            await controller.imageBookUnloadTask?.value
            window.orderOut(nil)
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        let pageBar = try XCTUnwrap(window.contentView?.subviews.lazy.compactMap { $0 as? PageBarView }.first)
        return Reader(controller: controller, defaults: defaults, book: book, source: source, pageBar: pageBar)
    }

    private func makeEPUBSession() throws -> EPUBReadingSession {
        let url = URL(fileURLWithPath: "/test/settings-apply.epub")
        return EPUBReadingSession(
            publication: try EPUBPublication(
                data: EPUBAtlasStoreTests.epubData(identifier: "settings-apply", body: "本文"), displayURL: url),
            url: url)
    }

    /// 反映が積んだ短い Task(表示キャップの照合、準備のやり直し)を先に終わらせる
    private func settle() async {
        try? await Task.sleep(for: .milliseconds(50))
    }

    private func waitUntil(_ condition: @MainActor () async -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(2))
        }
        return await condition()
    }
}

/// 渡されたスプール上限を記録する 3 ページの本
private actor SettingsProbeSource: BookSource {
    nonisolated let url = URL(fileURLWithPath: "/synthetic/settings-\(UUID()).zip")
    nonisolated var supportsDateSort: Bool { false }
    private(set) var spoolLimits: [Int64] = []

    func entries() async throws -> [PageEntry] {
        (0..<3).map {
            PageEntry(id: $0, name: "\($0).png", pathInBook: "\($0).png",
                      fileURL: nil, creationDate: nil, modificationDate: nil)
        }
    }

    func image(for entry: PageEntry, maxPixelSize: Int?) async throws -> CGImage {
        try ImageDecoding.decode(TestFixtures.pngData(width: 20, height: 30), maxPixelSize: maxPixelSize)
    }

    func configureSpooling(sizeLimit: Int64) async { spoolLimits.append(sizeLimit) }
}
