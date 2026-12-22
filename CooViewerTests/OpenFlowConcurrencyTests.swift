import AppKit
import XCTest
@testable import cooViewer

@MainActor
final class OpenFlowConcurrencyTests: XCTestCase {
    func testUnknownMediaBenchmarkStartsAfterARealPageIsVisible() async throws {
        let directory = try TestFixtures.makeTempDir()
        defer { try? FileManager.default.removeItem(at: directory) }
        let suite = "test.cooViewer.media-refinement.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: "AdaptiveMediaTuning")
        let url = directory.appendingPathComponent("page.png")
        try TestFixtures.pngData(width: 24, height: 32).write(to: url)
        let controller = ReaderWindowController(window: nil,
            history: BookHistoryStore(defaults: defaults, directory: directory.appendingPathComponent("history")),
            settings: SettingsStore(defaults: defaults))
        defer { controller.windowWillClose(Notification(name: NSWindow.willCloseNotification)) }
        let refined = expectation(description: "Benchmark started after rendering")
        controller.mediaProbe = { [weak controller] _, allowBenchmark in
            if allowBenchmark {
                XCTAssertFalse(controller?.readerViewForInput.images.isEmpty ?? true)
                refined.fulfill()
                return .init(profile: MediaProfile(mediaClass: .fastLocal))
            }
            return .init(profile: MediaProfile(mediaClass: .slowLocal), needsBenchmark: true)
        }
        await controller.openBook(at: url, atPage: 0).value
        await fulfillment(of: [refined], timeout: 5)
        await controller.backgroundPreparationTask?.value
        XCTAssertEqual(controller.book?.mediaProfile.mediaClass, .fastLocal)
    }

    /// 本を開いてから状態を保存するまで、保存先の鍵のためにメインアクターでリンクを解決しない。
    /// 応答しないマウントではこの解決が時間切れまで戻らない(設計書 §7.3)
    func testOpeningAndSavingABookDoesNotResolveItsPathOnTheMainActor() async throws {
        let directory = try TestFixtures.makeTempDir()
        let suite = "test.cooViewer.history-key.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        defaults.set(1, forKey: "GoToLastPage")
        defaults.set(10, forKey: "OpenRecentLimit")
        defaults.set(true, forKey: "RememberBookSettings")
        let states = directory.appendingPathComponent("states")
        let collection = directory.appendingPathComponent("collection")
        try FileManager.default.createDirectory(at: collection, withIntermediateDirectories: true)
        let archive = directory.appendingPathComponent("book.zip")
        let pages = (0..<3).map { (Array("\($0).png".utf8), TestFixtures.pngData(width: 24, height: 32)) }
        for url in [archive, collection.appendingPathComponent("1.zip"), collection.appendingPathComponent("2.zip")] {
            try TestFixtures.storedZip(entries: pages).write(to: url)
        }
        for url in [archive, collection] {
            BookHistoryStore(defaults: defaults, directory: states).noteClosed(path: url.path, pageIndex: 2)
            let history = BookHistoryStore(defaults: defaults, directory: states)
            let controller = ReaderWindowController(window: nil, history: history,
                                                    settings: SettingsStore(defaults: defaults))
            let resolutions = BookHistoryKey.mainThreadResolutionCount
            await controller.openBook(at: url).value
            let book = try XCTUnwrap(controller.book)
            XCTAssertEqual(book.currentIndex, 2, "前回の位置を同じ鍵で復元する")
            controller.toggleBookmark()
            book.goTo(index: 1)
            controller.windowWillClose(Notification(name: NSWindow.willCloseNotification))
            XCTAssertEqual(BookHistoryKey.mainThreadResolutionCount - resolutions, 0, url.lastPathComponent)

            let reopened = BookHistoryStore(defaults: defaults, directory: states)
            XCTAssertEqual(reopened.savedPage(forPath: url.path, inRecents: true)?.page, 1)
            XCTAssertEqual(reopened.settings(displayName: "", path: url.path)?.bookmarks.map(\.pageIndex), [2])
            XCTAssertEqual(reopened.recentPaths().first, CanonicalPath.normalize(url.path))
        }
    }

    func testBackgroundPreparationUsesSettingsAtBookAdoption() async throws {
        let directory = try TestFixtures.makeTempDir()
        let suite = "test.cooViewer.open-spool.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        defaults.set(false, forKey: "AdaptiveMediaTuning")
        defaults.set(true, forKey: "AdvancedSettingsEnabled")
        let settings = SettingsStore(defaults: defaults)
        let history = BookHistoryStore(defaults: defaults, directory: directory.appendingPathComponent("states"))
        for changeDuringOpen in [false, true] {
            defaults.set(1, forKey: "AdvancedSpoolPolicy")
            defaults.set(2, forKey: "AdvancedSpoolLimitGB")
            let url = directory.appendingPathComponent("\(changeDuringOpen).zip")
            try Data().write(to: url)
            let source = ProtectedContentPreparationSource(url: url)
            let controller = ReaderWindowController(window: nil, history: history, settings: settings)
            controller.openSourceFactory = { _ in source }
            let opening = controller.openBook(at: url, atPage: 0)
            await fulfillment(of: [source.paused], timeout: 5)
            if changeDuringOpen {
                defaults.set(2, forKey: "AdvancedSpoolPolicy")
                defaults.set(1, forKey: "AdvancedSpoolLimitGB")
            }
            await source.resume()
            await opening.value
            await controller.backgroundPreparationTask?.value
            let book = try XCTUnwrap(controller.book)
            let profiles = await source.profileOverrides
            let limits = await source.preparationLimits
            XCTAssertEqual(book.mediaProfile.spoolOverride, !changeDuringOpen)
            XCTAssertEqual(profiles, changeDuringOpen ? [true, false] : [true])
            XCTAssertEqual(limits, [settings.archiveSpoolSizeLimit])
            controller.windowWillClose(Notification(name: NSWindow.willCloseNotification))
        }
    }

    func testCloseDuringProtectedContentPreparationPreservesSavedState() async throws {
        try await checkAbandonedPreparation(closesWindow: true)
    }

    func testLaterOpenDiscardsPreparedBookWithoutChangingItsHistory() async throws {
        try await checkAbandonedPreparation(closesWindow: false)
    }

    private func checkAbandonedPreparation(closesWindow: Bool) async throws {
        let directory = try TestFixtures.makeTempDir()
        let suite = "test.cooViewer.open-preparation.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        defaults.set(true, forKey: "RememberBookSettings")
        defaults.set(true, forKey: "AlwaysRememberLastPage")
        let url = directory.appendingPathComponent("prepared.zip")
        try Data().write(to: url)
        let stateDirectory = directory.appendingPathComponent("BookStates")
        let history = BookHistoryStore(defaults: defaults, directory: stateDirectory)
        let saved = SavedBookSettings(
            readMode: .leftToRightSingle, sortMode: .literalName,
            marks: PageMarks(), bookmarks: [.init(name: "kept", pageIndex: 2, pagePath: "2.png")])
        history.saveImageBook(path: url.path, snapshot: .init(
            displayName: url.lastPathComponent, pageIndex: 2, pagePath: "2.png", settings: saved))
        let otherURL = directory.appendingPathComponent("recent.zip")
        try Data().write(to: otherURL)
        history.noteOpened(path: otherURL.path)
        let recentsBefore = history.recentBookPaths()
        let writesBefore = history.stateFileWriteCount
        let source = ProtectedContentPreparationSource(url: url)
        let missingURL = URL(fileURLWithPath: CanonicalPath.normalize(
            url.appendingPathExtension("missing").path), isDirectory: false)
        let controller = ReaderWindowController(window: nil, history: history)
        controller.preparedNextBook = (url.path, source)
        let opening = controller.openBook(at: url, atPage: 1)
        await fulfillment(of: [source.paused], timeout: 2)
        XCTAssertNil(controller.book, "保護状態の準備中は新しい本を現在の本にしない")
        if closesWindow {
            controller.windowWillClose(Notification(name: NSWindow.willCloseNotification))
        } else {
            await controller.openBook(at: missingURL).value
        }
        await source.resume()
        await opening.value
        if closesWindow {
            XCTAssertNil(controller.book)
        } else {
            let placeholder = try XCTUnwrap(controller.book)
            XCTAssertEqual(placeholder.pageCount, 0)
            XCTAssertEqual(placeholder.source.url, missingURL)
            XCTAssertFalse((placeholder.source as AnyObject) === source,
                           "失効した準備結果を新要求の本にしない")
            XCTAssertEqual(controller.failedOpen?.bookWasMissing, true)
        }
        XCTAssertEqual(history.stateFileWriteCount, writesBefore)
        let restored = BookHistoryStore(defaults: defaults, directory: stateDirectory)
        XCTAssertEqual(restored.savedPage(forPath: url.path)?.page, 2)
        XCTAssertEqual(restored.settings(displayName: url.lastPathComponent, path: url.path)?.bookmarks,
                       saved.bookmarks, "未確定の本で保存済みのしおりを上書きしない")
        XCTAssertEqual(restored.recentBookPaths(), recentsBefore,
                       "未確定のオープンで最近の一覧を並べ替えない")
    }

    func testCloseDuringUnlockDoesNotInstallLatePlaceholder() async throws {
        let source = try makeSource()
        defer { try? FileManager.default.removeItem(at: source.url) }
        let controller = makeController(source: source)
        let opening = controller.openBook(at: source.url)
        await fulfillment(of: [source.paused], timeout: 2)
        controller.windowWillClose(Notification(name: NSWindow.willCloseNotification))
        await source.resume()
        await opening.value
        XCTAssertNil(controller.book, "閉窓後に旧解除結果の本を確定しない")
        XCTAssertFalse(controller.isOpeningBook)
    }

    func testLaterOpenIsNotReplacedByEarlierUnlockCancellation() async throws {
        let source = try makeSource()
        defer { try? FileManager.default.removeItem(at: source.url) }
        let controller = makeController(source: source)
        let opening = controller.openBook(at: source.url)
        await fulfillment(of: [source.paused], timeout: 2)
        let replacement = Book(source: source, entries: [])
        controller.replaceBook(replacement)
        // 新要求の不在表示を、遅れて届く旧解除結果で上書きさせない(設計書 §7.4)。
        let missing = URL(fileURLWithPath: CanonicalPath.normalize(
            source.url.appendingPathExtension("missing").path), isDirectory: false)
        await controller.openBook(at: missing).value
        let missingPlaceholder = try XCTUnwrap(controller.book)
        await source.resume()
        await opening.value
        XCTAssertTrue(controller.book === missingPlaceholder, "旧フローの取消表示で新要求を上書きしない")
        XCTAssertFalse(controller.book === replacement)
        XCTAssertEqual(controller.book?.pageCount, 0)
        XCTAssertEqual(controller.book?.source.url, missing)
        XCTAssertEqual(controller.failedOpen?.bookWasMissing, true)
    }

    func testCloseBeforeOpeningTaskStartsPreventsSourceAccess() async throws {
        let source = try makeSource(pauses: false)
        defer { try? FileManager.default.removeItem(at: source.url) }
        let controller = makeController(source: source)
        let opening = controller.openBook(at: source.url)
        controller.windowWillClose(Notification(name: NSWindow.willCloseNotification))
        await opening.value
        let checks = await source.encryptionChecks
        XCTAssertEqual(checks, 0, "まだ走っていない要求も閉窓で失効する")
        XCTAssertNil(controller.book)
    }

    private func makeSource(pauses: Bool = true) throws -> OpeningBookSource {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("cooviewer-open-review-\(UUID()).zip")
        try Data().write(to: url)
        return OpeningBookSource(url: url, pauses: pauses)
    }

    private func makeController(source: OpeningBookSource) -> ReaderWindowController {
        let controller = ReaderWindowController(window: nil)
        controller.preparedNextBook = (source.url.path, source)
        return controller
    }
}

private actor ProtectedContentPreparationSource: BookSource {
    private(set) var profileOverrides: [Bool?] = []
    private(set) var preparationLimits: [Int64] = []

    func applyMediaProfile(_ profile: MediaProfile) { profileOverrides.append(profile.spoolOverride) }
    func beginBackgroundPreparation(spoolSizeLimit: Int64) { preparationLimits.append(spoolSizeLimit) }
    nonisolated let url: URL
    nonisolated var supportsDateSort: Bool { false }
    nonisolated let paused = XCTestExpectation(description: "保護コンテンツの準備を停止")
    private var continuation: CheckedContinuation<Void, Never>?

    init(url: URL) { self.url = url }

    func entries() async throws -> [PageEntry] {
        (0..<3).map { .init(id: $0, name: "\($0).png", pathInBook: "\($0).png",
                           fileURL: nil, creationDate: nil, modificationDate: nil) }
    }

    func image(for entry: PageEntry, maxPixelSize: Int?) async throws -> CGImage {
        throw BookSourceError.unreadable(url)
    }

    func containsProtectedContent() async -> Bool {
        await withCheckedContinuation {
            continuation = $0
            paused.fulfill()
        }
        return true
    }

    func resume() {
        continuation?.resume()
        continuation = nil
    }
}

private actor OpeningBookSource: BookSource {
    nonisolated let url: URL
    nonisolated var supportsDateSort: Bool { false }
    nonisolated let paused = XCTestExpectation(description: "解除判定の暗号化状態を停止")
    private let pauses: Bool
    private var continuation: CheckedContinuation<Void, Never>?
    private(set) var encryptionChecks = 0

    init(url: URL, pauses: Bool) {
        self.url = url
        self.pauses = pauses
    }

    func entries() async throws -> [PageEntry] { [] }

    func image(for entry: PageEntry, maxPixelSize: Int?) async throws -> CGImage {
        throw BookSourceError.unreadable(url)
    }

    func isEncrypted() async -> Bool {
        encryptionChecks += 1
        if pauses && encryptionChecks == 2 {
            await withCheckedContinuation {
                continuation = $0
                paused.fulfill()
            }
        }
        // XCTest の既存抑止経路により、パスワード UI は出ず取消扱いになる。
        return true
    }

    func resume() {
        continuation?.resume()
        continuation = nil
    }
}
