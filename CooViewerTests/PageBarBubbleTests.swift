import AppKit
import XCTest
@testable import cooViewer

/// ページバーの吹き出し(仕様書 §3.4)。マウスは再現できないため検証用の入口からホバーを送る。
@MainActor
final class PageBarBubbleTests: XCTestCase {
    private let thumbnailSize = NSSize(width: 148, height: 190)
    private let numberSize = NSSize(width: 96, height: 30)

    func testScrubbingRequestsOnlyTheFirstAndLatestPageUntilBookIsReplaced() async throws {
        let requested = expectation(description: "進行中と最新のプレビュー要求")
        requested.expectedFulfillmentCount = 2
        let source = HoveredPageSource(requested: requested)
        let controller = try makeController(showsThumbnail: true)
        controller.replaceBook(try await Book.open(source: source))

        for fraction in [0.1, 0.5, 0.9] { controller.debugShowPageBarBubble(fraction: fraction) }

        XCTAssertTrue(overlaySizes(controller).contains(thumbnailSize))
        await fulfillment(of: [requested], timeout: 3)
        let ids = await source.requestedIDs
        XCTAssertEqual(ids, [0, 2], "スクラブ途中のページは生成待ちに積まない")

        controller.replaceBook(nil)
        XCTAssertFalse(overlaySizes(controller).contains(thumbnailSize))
        controller.debugShowPageBarBubble(fraction: 0.5)
        XCTAssertFalse(overlaySizes(controller).contains(thumbnailSize), "本がなければ吹き出しを出さない")
    }

    func testDisabledThumbnailShowsTheNumberOnly() async throws {
        let requested = expectation(description: "プレビューを要求しない")
        requested.isInverted = true
        let controller = try makeController(showsThumbnail: false)
        controller.replaceBook(try await Book.open(source: HoveredPageSource(requested: requested)))

        controller.debugShowPageBarBubble(fraction: 0.5)

        XCTAssertTrue(overlaySizes(controller).contains(numberSize))
        await fulfillment(of: [requested], timeout: 0.2)
    }

    private func overlaySizes(_ controller: ReaderWindowController) -> [NSSize] {
        controller.debugIndicatorOverlays().map(\.frame.size)
    }

    private func makeController(showsThumbnail: Bool) throws -> ReaderWindowController {
        let suite = "test.cooViewer.bubble.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.set(showsThumbnail, forKey: "PageBarShowThumbnail")
        let directory = try TestFixtures.makeTempDir()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 480),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let controller = ReaderWindowController(
            window: window, history: BookHistoryStore(defaults: defaults, directory: directory),
            settings: SettingsStore(defaults: defaults))
        controller.setUpContentViews(in: window)
        addTeardownBlock { @MainActor in
            controller.replaceBook(nil)
            window.orderOut(nil)
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        return controller
    }
}

/// 要求されたページだけを記録する。画像は返さず、共有のサムネイルキャッシュへ書き込ませない。
private actor HoveredPageSource: BookSource {
    nonisolated let url = URL(fileURLWithPath: "/synthetic/bubble-\(UUID()).zip")
    nonisolated var supportsDateSort: Bool { false }
    private let requested: XCTestExpectation
    private(set) var requestedIDs: [Int] = []

    init(requested: XCTestExpectation) { self.requested = requested }

    func entries() async throws -> [PageEntry] {
        (0..<3).map {
            PageEntry(id: $0, name: "\($0).png", pathInBook: "\($0).png",
                      fileURL: nil, creationDate: nil, modificationDate: nil)
        }
    }

    func image(for entry: PageEntry, maxPixelSize: Int?) async throws -> CGImage {
        requestedIDs.append(entry.id)
        requested.fulfill()
        throw CocoaError(.fileReadCorruptFile)
    }
}
