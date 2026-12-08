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
            XCTAssertEqual(probeB.state.withLock { $0.primaryReads }, [0],
                           "兄弟の表示は進行中の子を待たず、2 つ目の対話枠も取らない")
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

    func testRootAndGrandchildrenShareTheLimitAcrossConcurrentStarts() async throws {
        let image = TestFixtures.pngData(width: 4, height: 6)
        func zip(_ entries: [(String, Data)]) -> Data {
            TestFixtures.storedZip(entries: entries.map { (Array($0.0.utf8), $0.1) })
        }
        let grandchild = zip([("g1.png", image), ("g2.png", image)])
        let child = zip([("c1.png", image), ("c2.png", image), ("grandchild.zip", grandchild)])
        let source = try ArchiveSource(data: zip([("root.png", image), ("child.zip", child)]),
            name: "outer.zip", nestingDepth: 0, unlocker: NestedUnlocker(),
            persistenceKey: .file(path: "/nested-budget.zip"))
        let pages = try await source.entries()
        XCTAssertEqual(pages.count, 5)
        let children = await source.nestedArchivesForTesting
        let nested = try XCTUnwrap(children.first)
        let grandchildren = await nested.nestedArchivesForTesting
        let leaf = try XCTUnwrap(grandchildren.first)
        let limit = 3 * Int64(image.count + 28)
        await source.applyMediaProfile(MediaProfile(mediaClass: .slowLocal, spoolOverride: true))
        await source.configureSpooling(sizeLimit: limit)
        await source.beginSpooling(sizeLimit: limit, interactive: false)
        await source.waitForSpoolCompletion()
        async let a = nested.beginSpooling(sizeLimit: limit, interactive: false)
        async let b = leaf.beginSpooling(sizeLimit: limit, interactive: false)
        _ = await (a, b)
        await nested.waitForSpoolCompletion()
        await leaf.waitForSpoolCompletion()
        let parentBytes = await source.spoolStats().bytes
        let childBytes = await nested.spoolStats().bytes
        let grandchildBytes = await leaf.spoolStats().bytes
        XCTAssertEqual(parentBytes, Int64(image.count + 28))
        XCTAssertEqual(parentBytes + childBytes + grandchildBytes, limit)
        for page in pages {
            let data = await source.imageData(for: page)
            XCTAssertEqual(data, image)
        }
    }

    func testFullBudgetMovesToDisplayedSiblingAndBack() async throws {
        let child = SpoolEngineProbe()
        let parent = SpoolEngineProbe(fileExtension: "7z", data: Data([1]))
        let factory = ArchiveEngineFactory(openFile: { _, _, _ in nil }, openData: { _, data, _ in
            SpoolTestArchiveEngine(groups: [0, 0], probe: data == Data([0]) ? parent : child)
        })
        try await ArchiveSource.$testingInteractiveSpoolGate.withValue(SourceReadGate(limit: 2)) {
            let source = try ArchiveSource(data: Data([0]), name: "outer.7z", nestingDepth: 0,
                unlocker: NestedUnlocker(), persistenceKey: .file(path: "/nested-budget-reuse.7z"),
                engineFactory: factory)
            let limit = 2 * Int64(child.data.count + 28)
            await source.configureSpooling(sizeLimit: limit)
            await source.applyMediaProfile(MediaProfile(mediaClass: .fastLocal, spoolOverride: true))
            let pages = try await source.entries()
            let children = await source.nestedArchivesForTesting
            XCTAssertEqual(children.count, 2)
            for (index, page) in [(0, 0), (1, 2), (0, 1)] {
                let displayed = await PageRequestIntent.$isDisplay.withValue(true) { await source.imageData(for: pages[page]) }
                XCTAssertEqual(displayed, child.data)
                let deadline = ContinuousClock.now + .seconds(3)
                while !children[index].hasFinishedSpool && ContinuousClock.now < deadline {
                    try await Task.sleep(for: .milliseconds(10))
                }
                let current = await children[index].spoolStats()
                let other = await children[1 - index].spoolStats()
                XCTAssertEqual(current.bytes, limit)
                XCTAssertEqual(other.bytes, 0)
            }

            // 上限を下げた後に移った巻は先頭部分だけ保存し、設定を広げるだけで続きが進む。
            let pageBytes = limit / 2
            await source.configureSpooling(sizeLimit: pageBytes)
            let data = await PageRequestIntent.$isDisplay.withValue(true) { await source.imageData(for: pages[2]) }
            XCTAssertEqual(data, child.data)
            let deadline = ContinuousClock.now + .seconds(3)
            while !(await children[1].spoolStats().paused) && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            let partial = await children[1].spoolStats()
            XCTAssertEqual(partial.bytes, pageBytes)
            await source.configureSpooling(sizeLimit: limit)
            await children[1].waitForSpoolCompletion()
            let resumed = await children[1].spoolStats()
            XCTAssertEqual(resumed.bytes, limit)
        }
    }

    func testFolderCollectionSpoolsOnlyItsDirectVolumesBeforeAndAfterWindowPreparation() async throws {
        let directory = try TestFixtures.makeTempDir()
        defer { try? FileManager.default.removeItem(at: directory) }
        let probe = SpoolEngineProbe()
        let solidMarker = Data([0x41])
        let embedded = (Array("embedded.7z".utf8), solidMarker)
        let cover = (Array("cover.png".utf8), probe.data)
        try TestFixtures.storedZip(entries: [embedded]).write(to: directory.appendingPathComponent("A.zip"))
        try TestFixtures.storedZip(entries: [cover, embedded]).write(to: directory.appendingPathComponent("B.zip"))
        let factory = ArchiveEngineFactory(openFile: { kind, path, role in
            if (path as NSString).pathExtension == "7z" {
                return SpoolTestArchiveEngine(groups: [0, 0], probe: probe)
            }
            return try ArchiveEngineFactory.live.openFile(kind, path, role)
        }, openData: { kind, data, role in
            if data == solidMarker { return SpoolTestArchiveEngine(groups: [0, 0], probe: probe) }
            return try ArchiveEngineFactory.live.openData(kind, data, role)
        })
        let collection = NestedFolderSource(folder: try FolderSource(url: directory, readSubFolders: false),
                                            engineFactory: factory)
        let limit = Int64(probe.data.count)
        await collection.configureSpooling(sizeLimit: limit)
        await collection.applyMediaProfile(MediaProfile(mediaClass: .network, spoolOverride: true))
        let pages = try await collection.entries()
        let first = try XCTUnwrap(pages.first { $0.pathInBook == "A.zip/embedded.7z/page-0.avifs" })
        let next = try XCTUnwrap(pages.first { $0.pathInBook == "B.zip/embedded.7z/page-1.avifs" })
        let rootA = await collection.archiveChild(for: first)
        let rootB = await collection.archiveChild(for: next)
        let parents = [try XCTUnwrap(rootA), try XCTUnwrap(rootB)]

        // 表示経路から親を開始できない状態(直下画像がない巻)でも、孫は独自の枠を取らない。
        let firstData = await PageRequestIntent.$isDisplay.withValue(true) { await collection.imageData(for: first) }
        XCTAssertEqual(firstData, probe.data)
        await collection.noteReadingPosition(current: next, next: nil, previous: first, forward: false, sequence: 1)
        await collection.beginBackgroundPreparation(spoolSizeLimit: limit)
        _ = await collection.waitForSpoolCompletion()
        let afterPreparation = try await PageRequestIntent.$isDisplay.withValue(true) {
            try await collection.image(for: next, maxPixelSize: nil)
        }
        XCTAssertEqual(afterPreparation.width, 4)
        let back = try await PageRequestIntent.$isDisplay.withValue(true) {
            try await collection.loupeImage(for: first, pixelScale: 1)
        }
        XCTAssertEqual(back.width, 4)
        _ = await collection.waitForSpoolCompletion()
        let noOuterImages = await parents[0].spoolStats()
        let mixed = await parents[1].spoolStats()
        XCTAssertEqual(noOuterImages.bytes, 0)
        XCTAssertEqual(mixed.bytes, limit)
        for parent in parents {
            let nested = await parent.nestedArchivesForTesting
            let child = try XCTUnwrap(nested.first)
            await child.waitForSpoolCompletion()
            let spoolDirectory = await child.spoolDirectoryForTesting
            XCTAssertNil(spoolDirectory)
        }
        XCTAssertTrue(probe.state.withLock { $0.spoolReads.isEmpty })
    }
}
