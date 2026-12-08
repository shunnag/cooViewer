import AppKit
import XCTest
@testable import cooViewer

/// 起動時のフレーム復元と、本を開いたときのサイズ指定の検証。
final class WindowFrameRestoreTests: XCTestCase {
    @MainActor
    func testOpenUsesSavedSizeForImageBookAndReflowEPUB() async throws {
        let directory = try TestFixtures.makeTempDir()
        let suite = "test.cooViewer.window-size.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        let folder = directory.appendingPathComponent("images", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let page = folder.appendingPathComponent("page.png")
        try TestFixtures.pngData(width: 24, height: 32).write(to: page)
        let epub = directory.appendingPathComponent("second.epub")
        try EPUBAtlasStoreTests.epubData(identifier: "size-test", body: "Text").write(to: epub)

        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 420, height: 300),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.center()
        let history = BookHistoryStore(defaults: defaults, directory: directory.appendingPathComponent("states"))
        let controller = ReaderWindowController(window: window, history: history, settings: SettingsStore(defaults: defaults))
        controller.setUpContentViews(in: window)
        defer {
            controller.windowWillClose(Notification(name: NSWindow.willCloseNotification, object: window))
            window.close()
        }

        let original = window.frame
        await controller.openBook(at: folder, atPage: 0).value
        XCTAssertEqual(controller.book?.pageCount, 1)
        XCTAssertEqual(window.frame, original)

        let preferred = NSSize(width: 400, height: 265)
        defaults.set(NSStringFromSize(preferred), forKey: SettingsStore.bookWindowSizeKey)
        await controller.openBook(at: folder, atPage: 0).value
        XCTAssertEqual(window.frame.size, preferred)
        XCTAssertEqual(window.frame.minX, original.minX)
        XCTAssertEqual(window.frame.maxY, original.maxY)

        window.setFrame(original, display: false)
        await controller.openBook(at: page).value
        XCTAssertEqual(window.frame, original, "同じ本のページへ移動するときはリサイズしない")
        await controller.openBook(at: epub, atPage: 0).value
        XCTAssertTrue(controller.isEPUBMode)
        XCTAssertEqual(window.frame.size, preferred)

        defaults.removeObject(forKey: SettingsStore.bookWindowSizeKey)
        window.setFrame(original, display: false)
        await controller.openBook(at: folder, atPage: 0).value
        XCTAssertEqual(window.frame, original)
    }

    @MainActor
    func testOversizedPreferenceFitsCurrentScreenWithoutChangingSavedSize() throws {
        let suite = "test.cooViewer.window-size.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 420, height: 300),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.center()
        let visible = try XCTUnwrap(window.screen).visibleFrame
        let preferred = NSSize(width: visible.width + 500, height: visible.height + 500)
        let store = SettingsStore(defaults: defaults)
        defaults.set(NSStringFromSize(preferred), forKey: SettingsStore.bookWindowSizeKey)
        ReaderWindowController(window: window, settings: store).applyBookWindowSize()
        XCTAssertEqual(window.frame, visible)
        XCTAssertEqual(store.bookWindowSize, preferred)
    }

    // MARK: - タイル状態の除去(macOS 26 の tilingState 付き autosave)

    func testTiledFrameKeepsFrameAndDropsTilingState() {
        // フィルタイルのまま終了した保存値 → フレームはそのまま、JSON だけ除去
        // (見た目は終了時どおりに復元し、タイルとしては復活させない)
        let saved = "0 51 1728 1033 0 0 1728 1084 "
            + #"{"tilingState":{"tilingPosition":9,"normalizedSize":1,"#
            + #""untiledFrame":"{{513, 409}, {1215, 657}}"}}"#
        XCTAssertEqual(ReaderWindowController.untiledFrameString(from: saved),
                       "0 51 1728 1033 0 0 1728 1084 ")
    }

    func testPlainFrameIsLeftAlone() {
        XCTAssertNil(ReaderWindowController.untiledFrameString(
            from: "300 400 900 700 0 0 1728 1084 "))
    }

    func testMalformedTilingInfoIsLeftAlone() {
        // JSON が壊れている/tilingState 以外の JSON → 触らない(従来動作)
        XCTAssertNil(ReaderWindowController.untiledFrameString(
            from: "0 51 1728 1033 0 0 1728 1084 {not-json"))
        XCTAssertNil(ReaderWindowController.untiledFrameString(
            from: #"0 51 1728 1033 0 0 1728 1084 {"unknownKey":1}"#))
    }
}
