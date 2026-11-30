import Foundation
import os
import XCTest
@testable import cooViewer

/// 書庫内書庫の子スプールが、兄弟の子の表示で止まったままにならないこと(cooViewer-9jsb の回帰)。
final class NestedArchiveSpoolTests: XCTestCase {
    /// 子 A を読んだ後に子 B を表示しても A のスプールは最後まで進み、A へ戻ったページを
    /// solid の主展開で読み直さない(親が兄弟を窓取消しすると A は .paused のまま再開しなかった)。
    func testSiblingDisplayDoesNotLeaveEarlierChildSpoolPaused() async throws {
        let entered = expectation(description: "子 A のスプールが 2 枚目の展開で止まる")
        entered.assertForOverFulfill = false
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let probeA = SpoolEngineProbe(beforeSpoolRead: { index in
            if index == 1 { entered.fulfill(); _ = release.wait(timeout: .now() + 10) }
        })
        let probeB = SpoolEngineProbe(data: TestFixtures.pngData(width: 5, height: 7))
        let parentProbe = SpoolEngineProbe(fileExtension: "7z", data: Data([1]))
        let opened = OSAllocatedUnfairLock(initialState: 0)
        let factory = ArchiveEngineFactory(openFile: { _, _, _ in nil }, openData: { _, data, _ in
            if data == Data([0]) { return SpoolTestArchiveEngine(groups: [0, 0], probe: parentProbe) }
            // 子は候補順に一つずつ開かれるため、開いた順で観測器を対応させる(内容は同じバイト列)。
            let order = opened.withLock { count in
                defer { count += 1 }
                return count
            }
            return SpoolTestArchiveEngine(groups: [0, 0, 0, 0], probe: order == 0 ? probeA : probeB)
        })
        try await ArchiveSource.$testingInteractiveSpoolGate.withValue(SourceReadGate(limit: 2)) {
            let source = try ArchiveSource(data: Data([0]), name: "outer.7z", nestingDepth: 0,
                unlocker: NestedUnlocker(), persistenceKey: .file(path: "/nested-sibling-spool.7z"),
                engineFactory: factory)
            await source.configureSpooling(sizeLimit: 1 << 30)
            await source.applyMediaProfile(MediaProfile(mediaClass: .network, spoolOverride: true))
            let pages = try await source.entries()
            XCTAssertEqual(pages.count, 8)
            let first = await PageRequestIntent.$isDisplay.withValue(true) { await source.imageData(for: pages[0]) }
            XCTAssertEqual(first, probeA.data)
            await fulfillment(of: [entered], timeout: 5)
            let other = await PageRequestIntent.$isDisplay.withValue(true) { await source.imageData(for: pages[4]) }
            XCTAssertEqual(other, probeB.data)
            release.signal()
            let nested = await source.nestedArchivesForTesting
            XCTAssertEqual(nested.count, 2)
            let childA = try XCTUnwrap(nested.first)
            await childA.waitForSpoolCompletion()
            let back = await PageRequestIntent.$isDisplay.withValue(true) { await source.imageData(for: pages[3]) }
            XCTAssertEqual(back, probeA.data)
            await childA.waitForSpoolCompletion()
            let stats = await childA.spoolStats()
            XCTAssertEqual(stats.spooled, 4, "兄弟の表示で止めず、子 A のスプールを最後まで進める")
            XCTAssertFalse(stats.paused)
            XCTAssertEqual(probeA.state.withLock { $0.primaryReads }, [], "戻ったページを solid の主展開で読まない")
            for child in nested { await child.waitForSpoolCompletion() }
        }
    }
}
