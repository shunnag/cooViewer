import AppKit
import os
import XCTest
@testable import cooViewer

@MainActor
final class OpeningVolumeTests: XCTestCase {
    func testSavedVolumeOpensFirstAndHandsOffTheDisplayedPath() async throws {
        let root = try TestFixtures.makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let image = TestFixtures.pngData(width: 4, height: 6)
        let zip = TestFixtures.storedZip(entries: ["p10.png", "p2.png", "p1.png"].map { (Array($0.utf8), image) })
        for name in ["a.zip", "z.zip"] { try zip.write(to: root.appendingPathComponent(name)) }

        let suite = "test.opening-volume." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: "AlwaysRememberLastPage")
        defaults.set(true, forKey: "RememberBookSettings")
        defaults.set(1, forKey: "GoToLastPage")
        let history = BookHistoryStore(defaults: defaults, directory: root.appendingPathComponent("states"))
        let bookmark = PageBookmark(name: "other", pageIndex: 1, pagePath: "a.zip/p2.png")
        history.saveImageBook(path: root.path, snapshot: .init(displayName: root.lastPathComponent,
            pageIndex: 90, pagePath: "z.zip/p2.png", settings: .init(readMode: .leftToRightSingle,
            sortMode: .name, marks: PageMarks(), bookmarks: [bookmark])))
        let gate = AssemblyTestGate()
        var policy = AssemblyRetryPolicy.default
        policy.beforeChildAttempt = { if $0 == "a.zip" { await gate.wait() } }
        let source = NestedFolderSource(folder: try FolderSource(url: root, readSubFolders: false), retryPolicy: policy)
        let window = NSWindow(contentRect: NSRect(x: -20000, y: -20000, width: 640, height: 480),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        let controller = ReaderWindowController(window: window, history: history, settings: SettingsStore(defaults: defaults))
        controller.setUpContentViews(in: window)
        controller.openSourceFactory = { _ in source }
        defer { controller.replaceBook(nil); window.orderOut(nil) }

        await NestedFolderSource.$testingAssemblyLanes.withValue(1) {
            let opened = controller.openBook(at: root, allowCollectionDrill: false)
            let deadline = ContinuousClock.now + .seconds(5)
            while controller.openingVolumeView?.displayedIndex != 1, ContinuousClock.now < deadline {
                try? await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertEqual(controller.openingVolumeView?.displayedIndex, 1)
            XCTAssertNil(controller.book)
            controller.openingVolumeView?.turn(forward: true)
            let turned = ContinuousClock.now + .seconds(5)
            while controller.openingVolumeView?.navigatedPath == nil, ContinuousClock.now < turned {
                try? await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertEqual(controller.openingVolumeView?.navigatedPath, "z.zip/p10.png")
            // 全巻が揃う前の位置・しおりの保存を拒む。
            controller.saveCurrentBookState()
            XCTAssertEqual(history.savedPage(forPath: root.path, inRecents: true)?.pagePath, "z.zip/p2.png")
            await gate.open()
            await opened.value
        }
        let book = try XCTUnwrap(controller.book)
        XCTAssertEqual(book.entries.count, 6)
        XCTAssertEqual(book.entries[book.currentIndex].pathInBook, "z.zip/p10.png")
        XCTAssertEqual(book.bookmarks.first?.pagePath, bookmark.pagePath)
        XCTAssertEqual(book.bookmarks.first?.pageIndex, 1)
        XCTAssertNil(controller.openingVolumeView)
    }
    func testAnotherOpenDiscardsThePreviewAndCancelsRemainingWork() async throws {
        let root = try TestFixtures.makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let png = TestFixtures.pngData(width: 5, height: 7)
        let zip = TestFixtures.storedZip(entries: [(Array("p1.png".utf8), png)])
        for name in ["vol10.zip", "vol2.zip", "vol20.zip"] {
            try zip.write(to: root.appendingPathComponent(name))
        }
        let replacement = root.appendingPathComponent("replacement", isDirectory: true)
        try FileManager.default.createDirectory(at: replacement, withIntermediateDirectories: false)
        try png.write(to: replacement.appendingPathComponent("new.png"))
        let suite = "test.superseded-volume." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let history = BookHistoryStore(defaults: defaults, directory: root.appendingPathComponent("states"))
        let cancelled = OSAllocatedUnfairLock(initialState: false)
        var policy = AssemblyRetryPolicy.default
        policy.beforeChildAttempt = { path in
            if path == "vol10.zip" {
                do { try await Task.sleep(for: .seconds(4)) }
                catch { cancelled.withLock { $0 = true }; throw error }
            }
        }
        let source = NestedFolderSource(folder: try FolderSource(url: root, readSubFolders: false), retryPolicy: policy)
        let window = NSWindow(contentRect: NSRect(x: -20000, y: -20000, width: 640, height: 480),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        let controller = ReaderWindowController(window: window, history: history, settings: SettingsStore(defaults: defaults))
        controller.setUpContentViews(in: window)
        controller.openSourceFactory = { request in
            if request.url == root { return source }
            return try FolderSource(url: request.url, readSubFolders: false)
        }
        defer { controller.replaceBook(nil); window.orderOut(nil) }
        await NestedFolderSource.$testingAssemblyLanes.withValue(1) {
            let old = controller.openBook(at: root)
            let deadline = ContinuousClock.now + .seconds(3)
            while controller.openingVolumeView?.displayedIndex == nil, ContinuousClock.now < deadline {
                try? await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertEqual(controller.openingVolumeView?.volume.path, "vol2.zip")
            let fresh = controller.openBook(at: replacement)
            XCTAssertNil(controller.openingVolumeView)
            await fresh.value
            await old.value
        }
        XCTAssertTrue(cancelled.withLock { $0 })
        XCTAssertEqual(controller.book?.entries.first?.pathInBook, "new.png")
        XCTAssertNil(controller.openingVolumeView)
    }

    func testExistingBookSurvivesCancellationAndItsHistorySurvivesAssemblyFailure() async throws {
        for ending in [Ending.cancel, .fail, .complete] { try await switchFromExistingBook(ending) }
    }

    private enum Ending { case cancel, fail, complete }

    private func switchFromExistingBook(_ ending: Ending) async throws {
        let root = try TestFixtures.makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let previousURL = root.appendingPathComponent("previous", isDirectory: true)
        let collection = root.appendingPathComponent("collection", isDirectory: true)
        for url in [previousURL, collection] {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        }
        let png = TestFixtures.pngData(width: 10, height: 12)
        for file in ["first.png", "last.png"] { try png.write(to: previousURL.appendingPathComponent(file)) }
        let zip = TestFixtures.storedZip(entries: ["a.png", "b.png"].map { (Array($0.utf8), png) })
        for file in ["A.zip", "B.zip"] { try zip.write(to: collection.appendingPathComponent(file)) }

        let suite = "test.switch-opening-volume." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: "RememberBookSettings")
        defaults.set(true, forKey: "AlwaysRememberLastPage")
        defaults.set(ReadMode.leftToRightSingle.rawValue, forKey: "ReadMode")
        let history = BookHistoryStore(defaults: defaults, directory: root.appendingPathComponent("states"))
        let window = NSWindow(contentRect: NSRect(x: -20000, y: -20000, width: 640, height: 480),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        let controller = ReaderWindowController(window: window, history: history, settings: SettingsStore(defaults: defaults))
        controller.workspaceNotificationCenter = NotificationCenter()
        controller.setUpContentViews(in: window)
        defer { controller.replaceBook(nil); window.orderOut(nil) }
        await controller.openBook(at: previousURL, atPage: 1).value
        let previous = try XCTUnwrap(controller.book)
        let previousImage = try XCTUnwrap(controller.readerViewForInput.images.first)
        previous.bookmarks = [.init(name: "previous", pageIndex: 1, pagePath: "last.png")]

        let gate = AssemblyTestGate()
        var policy = AssemblyRetryPolicy.immediate
        policy.beforeChildAttempt = { path in
            if path == "B.zip" {
                await gate.wait()
                try Task.checkCancellation()
                if ending == .fail { throw POSIXError(.ENOSPC) }
            }
        }
        let source = NestedFolderSource(folder: try FolderSource(url: collection, readSubFolders: false), retryPolicy: policy)
        controller.openSourceFactory = { _ in source }
        let open = controller.openBook(at: collection, atPage: 0)
        let deadline = ContinuousClock.now + .seconds(4)
        while controller.openingVolumeView?.displayedIndex == nil, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(controller.openingVolumeView?.displayedIndex, 0)
        XCTAssertNil(controller.book)
        controller.toggleBookmark()
        controller.saveCurrentBookState()
        XCTAssertEqual(previous.bookmarks.count, 1)
        XCTAssertEqual(history.savedPage(forPath: previousURL.path, inRecents: true)?.pagePath, "last.png")
        XCTAssertNil(history.savedPage(forPath: collection.path, inRecents: true, pathOnly: true))
        if ending == .cancel { open.cancel() }
        await gate.open()
        await open.value
        XCTAssertNil(controller.openingVolumeView)
        XCTAssertEqual(history.settings(displayName: previous.displayName, path: previousURL.path)?.bookmarks.first?.pagePath,
                       "last.png")
        switch ending {
        case .cancel:
            XCTAssertTrue(controller.book === previous)
            XCTAssertEqual(controller.book?.currentIndex, 1)
            XCTAssertTrue(controller.readerViewForInput.images.first === previousImage)
            XCTAssertNil(controller.failedOpen)
        case .fail:
            XCTAssertNotNil(controller.failedOpen)
            XCTAssertTrue(controller.canOpenWithoutUnreadableVolumes)
            XCTAssertEqual(controller.book?.pageCount, 0)
            XCTAssertTrue(controller.readerViewForInput.images.isEmpty)
        case .complete:
            XCTAssertEqual(controller.book?.entries.count, 4)
            XCTAssertEqual(controller.book?.entries.first?.pathInBook, "A.zip/a.png")
        }
    }

    func testNumberedLandingUsesSortedVolumeCountsAndShuffleRequiresAPath() async throws {
        let root = try TestFixtures.makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let image = TestFixtures.pngData(width: 4, height: 7)
        let archive = TestFixtures.storedZip(entries: ["p10.png", "p1.png"].map { (Array($0.utf8), image) })
        for name in ["vol10.zip", "vol2.zip", "vol1.zip"] { try archive.write(to: root.appendingPathComponent(name)) }
        let cases: [(NestedFolderSource.OpeningLanding, SortMode, String?, Bool)] = [
            (.index(3), .name, "vol2.zip/p10.png", true),
            (.index(2), .literalName, "vol10.zip/p1.png", true),
            (.last, .creationDate, "vol10.zip/p10.png", true),
            (.path("vol2.zip/p1.png"), .shuffle, "vol2.zip/p1.png", false),
            (.index(1), .shuffle, nil, false)
        ]
        for (landing, sort, expected, turns) in cases {
            let source = NestedFolderSource(folder: try FolderSource(url: root, readSubFolders: false))
            let received = OSAllocatedUnfairLock<NestedFolderSource.OpeningVolume?>(initialState: nil)
            await source.requestOpeningVolume(landing: landing, sort: sort) { volume in received.withLock { $0 = volume } }
            let complete = try await source.entries()
            let preview = received.withLock { $0 }
            let path = preview.map { $0.path + "/" + $0.entries[$0.initialIndex].pathInBook }
            XCTAssertEqual(path, expected)
            XCTAssertEqual(preview?.allowsTurns ?? false, turns)
            let sorted = PageSorter.sorted(complete, mode: sort)
            switch landing {
            case .index(let index) where sort != .shuffle: XCTAssertEqual(path, sorted[index].pathInBook)
            case .last: XCTAssertEqual(path, sorted.last?.pathInBook)
            default: break
            }
        }
    }

    func testFinderEquivalentVolumeNamesWaitForGlobalSort() async throws {
        let root = try TestFixtures.makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let image = TestFixtures.pngData(width: 4, height: 7)
        for (file, page) in [("vol2.zip", "z.png"), ("vol02.zip", "a.png")] {
            try TestFixtures.storedZip(entries: [(Array(page.utf8), image)]).write(to: root.appendingPathComponent(file))
        }
        let source = NestedFolderSource(folder: try FolderSource(url: root, readSubFolders: false))
        let delivered = OSAllocatedUnfairLock(initialState: false)
        await source.requestOpeningVolume(landing: .index(0), sort: .name) { _ in delivered.withLock { $0 = true } }
        let complete = try await source.entries()
        XCTAssertFalse(delivered.withLock { $0 })
        XCTAssertEqual(PageSorter.sorted(complete, mode: .name).first?.pathInBook, "vol02.zip/a.png")
    }

    func testMixedLooseImagesUseTheFinalSortAndExactFileTarget() async throws {
        let root = try TestFixtures.makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let image = TestFixtures.pngData(width: 4, height: 6)
        let loose = root.appendingPathComponent("b.png")
        try image.write(to: loose)
        let zip = TestFixtures.storedZip(entries: [(Array("p.png".utf8), image)])
        for name in ["a.zip", "c.zip"] { try zip.write(to: root.appendingPathComponent(name)) }
        let cases: [(NestedFolderSource.OpeningLanding, SortMode, String)] = [
            (.index(1), .name, "b.png"), (.index(2), .literalName, "c.zip/p.png"),
            (.index(0), .modificationDate, "b.png"), (.path("b.png"), .shuffle, "b.png"),
            (.file(loose), .shuffle, "b.png"), (.last, .name, "c.zip/p.png")
        ]
        for (landing, sort, expected) in cases {
            let source = NestedFolderSource(folder: try FolderSource(url: root, readSubFolders: false))
            let received = OSAllocatedUnfairLock<String?>(initialState: nil)
            await source.requestOpeningVolume(landing: landing, sort: sort) { volume in
                let page = volume.entries[volume.initialIndex].pathInBook
                received.withLock { $0 = volume.path.isEmpty ? page : volume.path + "/" + page }
            }
            _ = try await source.entries()
            XCTAssertEqual(received.withLock { $0 }, expected)
        }
    }

}
