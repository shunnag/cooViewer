import AppKit
import Darwin
import KaitoKit
import PDFKit
import XCTest
import os
@testable import cooViewer

final class ArchiveSourceTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = try TestFixtures.makeTempDir()
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: tempDir)
    }

    private func writeZip(named name: String,
                          entries: [(nameBytes: [UInt8], data: Data)]) throws -> URL {
        let url = tempDir.appendingPathComponent(name)
        try TestFixtures.storedZip(entries: entries).write(to: url)
        return url
    }

    private func writeZip(_ data: Data, name: String) throws -> URL {
        let url = tempDir.appendingPathComponent(name)
        try data.write(to: url)
        return url
    }

    func testMetadataParsesRootComicInfo() async throws {
        // ルートの ComicInfo.xml を metadata() が解析し、画像一覧には混ざらないこと(4fi.2)
        let xml = Data("<ComicInfo><Series>統合テスト</Series><Number>2</Number><Manga>YesAndRightToLeft</Manga><Pages><Page Image=\"0\" Bookmark=\"序章\"/></Pages></ComicInfo>".utf8)
        let url = try writeZip(named: "meta.cbz", entries: [
            (Array("ComicInfo.xml".utf8), xml),
            (Array("p1.png".utf8), TestFixtures.pngData(width: 4, height: 6)),
        ])
        let source = try ArchiveSource(url: url)
        let entries = try await source.entries()
        XCTAssertEqual(entries.map(\.pathInBook), ["p1.png"], "ComicInfo.xml はページに混ざらない")
        let fetched = await source.metadata()
        let info = try XCTUnwrap(fetched)
        XCTAssertEqual(info.series, "統合テスト")
        XCTAssertEqual(info.number, "2")
        XCTAssertEqual(info.manga, .yesAndRightToLeft)
        XCTAssertEqual(info.chapters.map(\.name), ["序章"])
    }

    func testMetadataNilWithoutComicInfo() async throws {
        let url = try writeZip(named: "plain.cbz", entries: [
            (Array("p1.png".utf8), TestFixtures.pngData(width: 4, height: 6)),
        ])
        let source = try ArchiveSource(url: url)
        let info = await source.metadata()
        XCTAssertNil(info)
    }

    func testListsImagesAndSkipsJunkEntries() async throws {
        let png = TestFixtures.pngData(width: 4, height: 6)
        let url = try writeZip(named: "book.zip", entries: [
            (Array("cover.png".utf8), png),
            (Array("sub/page1.png".utf8), png),
            (Array("__MACOSX/._cover.png".utf8), Data([0, 1, 2])),
            (Array("notes.txt".utf8), Data("x".utf8)),
        ])
        let source = try ArchiveSource(url: url)
        let entries = try await source.entries()
        XCTAssertEqual(Set(entries.map(\.pathInBook)), ["cover.png", "sub/page1.png"])
        let sub = try XCTUnwrap(entries.first { $0.pathInBook == "sub/page1.png" })
        XCTAssertEqual(sub.containerPath, "sub")
        XCTAssertNil(sub.fileURL)
    }

    func testImageExtractsAndDecodes() async throws {
        let png = TestFixtures.pngData(width: 4, height: 6)
        let url = try writeZip(named: "book.zip", entries: [(Array("a.png".utf8), png)])
        let source = try ArchiveSource(url: url)
        let entry = try await source.entries()[0]
        let image = try await source.image(for: entry, maxPixelSize: nil)
        XCTAssertEqual(image.width, 4)
        XCTAssertEqual(image.height, 6)
    }

    func testParallelZipLoadsDecodeCorrectlyThroughPool() async throws {
        // エントリ独立圧縮(zip)は展開プールで並列展開しても、全ページが
        // 正しい内容で届くこと(ページ幅にエントリ番号を埋めて照合する)
        var entries: [(nameBytes: [UInt8], data: Data)] = []
        for page in 0..<12 {
            entries.append((Array(String(format: "p%02d.png", page).utf8),
                            TestFixtures.pngData(width: 4 + page, height: 6)))
        }
        let url = try writeZip(named: "pool.zip", entries: entries)
        let source = try ArchiveSource(url: url)
        let pages = try await source.entries()
        XCTAssertEqual(pages.count, 12)
        try await withThrowingTaskGroup(of: (Int, Int).self) { group in
            for (offset, entry) in pages.enumerated() {
                group.addTask {
                    let image = try await source.image(for: entry, maxPixelSize: nil)
                    return (offset, image.width)
                }
            }
            for try await (offset, width) in group {
                XCTAssertEqual(width, 4 + offset)
            }
        }
        // プールは成長してもコア数連動の上限まで
        let extractorCount = await source.extractorCount
        XCTAssertGreaterThanOrEqual(extractorCount, 1)
        XCTAssertLessThanOrEqual(extractorCount, ArchiveSource.extractorPoolSize(conserveEnergy: false))
    }

    func testExtractorsReusePrimaryOpenForFileAndData() async throws {
        let png = TestFixtures.pngData(width: 4, height: 6)
        let data = TestFixtures.storedZip(entries: [(Array("page.avifs".utf8), png)])
        let url = try writeZip(data, name: "roles.cbr")
        // 低電力・温度圧迫のどちらでも、両方でも、展開係のプール幅は同じ省エネ判定に従う(設計書 §5)
        let powerStates = [
            FixedPowerState(),
            FixedPowerState(isLowPowerModeEnabled: true),
            FixedPowerState(isThermalPressureActive: true),
            FixedPowerState(isLowPowerModeEnabled: true, isThermalPressureActive: true),
        ]
        for power in powerStates {
            let roles = OSAllocatedUnfairLock(initialState: [ArchiveReaderRole]())
            let factory = ArchiveEngineFactory(
                openFile: { path, role in
                    roles.withLock { $0.append(role) }
                    return try ArchiveEngineFactory.live.openFile(path, role)
                },
                openData: { data, role in
                    roles.withLock { $0.append(role) }
                    return try ArchiveEngineFactory.live.openData(data, role)
                })
            let sources = [
                try ArchiveSource(url: url, engineFactory: factory, powerState: power),
                try ArchiveSource(data: data, name: "roles.cbz", nestingDepth: 0, unlocker: NestedUnlocker(),
                                  persistenceKey: .file(path: url.path),
                                  engineFactory: factory, powerState: power)
            ]
            for source in sources {
                let entry = try await source.entries()[0]
                let image = try await source.image(for: entry, maxPixelSize: nil)
                XCTAssertEqual(image.width, 4)
                XCTAssertEqual(image.height, 6)
                let count = await source.extractorCount
                XCTAssertEqual(count, 1)
            }
            XCTAssertEqual(roles.withLock { $0 }, [.primary, .primary])
        }
    }

    func testPowerChangeRestrictsExistingExtractorPoolWithoutReopening() async throws {
        try XCTSkipIf(ProcessInfo.processInfo.activeProcessorCount < 3,
                      "協調スレッドを2本塞いでもテストを進行できるよう、3 CPU以上で実行する")
        // CIの3 CPUでも協調スレッドを1本残す。本番の数値ではなく縮小の仕組みを検証する。
        let normalCount = 2
        let reducedCount = 1
        let png = TestFixtures.pngData(width: 4, height: 6)
        let url = try writeZip(named: "power-pool.zip", entries: (0..<normalCount).map {
            (Array("page-\($0).avifs".utf8), png)
        })
        let state = OSAllocatedUnfairLock(initialState: (low: false, used: Set<Int>()))
        let opens = OSAllocatedUnfairLock(initialState: 0)
        let center = NotificationCenter()
        let power = PowerStateMonitor(center: center, readState: {
            PowerConditions(isLowPowerModeEnabled: state.withLock { $0.low }, isThermalPressureActive: false)
        })
        let warmed = expectation(description: "通常時の全係を同時使用")
        warmed.expectedFulfillmentCount = normalCount
        let reduced = expectation(description: "低電力時の枠内の係を同時使用")
        reduced.expectedFulfillmentCount = reducedCount
        let release = DispatchSemaphore(value: 0)
        defer { for _ in 0..<normalCount { release.signal() } }
        let factory = ArchiveEngineFactory(
            openFile: ArchiveEngineFactory.live.openFile,
            openData: { data, role in
                guard let engine = try ArchiveEngineFactory.live.openData(data, role) else { return nil }
                // 生成窓口で係の使用を計測し、電力変更時の貸し出しを検証する(設計書 §5)。
                guard case .extractor = role else { return PoolTestArchiveEngine(engine: engine) }
                let id = opens.withLock { $0 += 1; return $0 }
                return PoolTestArchiveEngine(engine: engine, pauseOnce: false) {
                    let (low, firstUse) = state.withLock {
                        ($0.low, $0.used.insert(id).inserted)
                    }
                    if firstUse { (low ? reduced : warmed).fulfill() }
                    XCTAssertEqual(release.wait(timeout: .now() + 10), .success)
                }
            })
        let source = try ArchiveSource(
            url: url, persistenceKey: .file(path: url.path), engineFactory: factory, powerState: power,
            extractorPoolSizing: { $0 ? reducedCount : normalCount })
        let pages = try await source.entries()
        let warmTasks = pages.map { entry in
            Task { try await source.image(for: entry, maxPixelSize: nil) }
        }
        await fulfillment(of: [warmed], timeout: 3)
        for _ in 0..<normalCount { release.signal() }
        for task in warmTasks { _ = try await task.value }
        state.withLock { $0 = (low: true, used: []) }
        center.post(name: .NSProcessInfoPowerStateDidChange, object: nil)
        let lowTasks = pages.map { entry in
            Task { try await source.image(for: entry, maxPixelSize: nil) }
        }
        await fulfillment(of: [reduced], timeout: 3)
        XCTAssertEqual(state.withLock { $0.used }, Set(1...reducedCount))
        for _ in 0..<normalCount { release.signal() }
        for task in lowTasks { _ = try await task.value }
        XCTAssertEqual(state.withLock { $0.used }, Set(1...reducedCount))
        XCTAssertEqual(opens.withLock { $0 }, normalCount)
        let retainedCount = await source.extractorCount
        XCTAssertEqual(retainedCount, normalCount)
    }

    func testSerialZipReadsKeepPoolMinimal() async throws {
        // 直列読みでは展開係が 1 つより増えないこと(余計に書庫を開かない)
        let png = TestFixtures.pngData(width: 4, height: 6)
        let url = try writeZip(named: "serial.zip", entries: [
            (Array("a.png".utf8), png), (Array("b.png".utf8), png)])
        let source = try ArchiveSource(url: url)
        for entry in try await source.entries() {
            _ = try await source.image(for: entry, maxPixelSize: nil)
        }
        let count = await source.extractorCount
        XCTAssertLessThanOrEqual(count, 1)
    }

    func testCancelledOpenDoesNotRecordFailureOrRetry() async throws {
        defer { ArchiveEngineDiagnostics.resetForTesting() }
        let zip = TestFixtures.storedZip(entries: [
            (Array("a.png".utf8), TestFixtures.pngData(width: 4, height: 6)),
            (Array("b.png".utf8), TestFixtures.pngData(width: 5, height: 6)),
        ])
        let mappedURL = try writeZip(zip, name: "cancelled.zip")
        // 拡張子だけ変えて file 入口も通す。内容は同じ ZIP のまま。
        let fileURL = try writeZip(zip, name: "cancelled.cbr")
        XCTAssertTrue(ArchiveSource.shouldMemoryMap(url: mappedURL))
        XCTAssertFalse(ArchiveSource.shouldMemoryMap(url: fileURL))
        let calls = OSAllocatedUnfairLock(initialState: [String]())
        let factory = ArchiveEngineFactory(
            openFile: { path, role in
                calls.withLock { $0.append("file") }
                return try ArchiveEngineFactory.live.openFile(path, role)
            },
            openData: { data, role in
                calls.withLock { $0.append("data") }
                return try ArchiveEngineFactory.live.openData(data, role)
            })
        for route in 0..<3 {
            ArchiveEngineDiagnostics.resetForTesting()
            calls.withLock { $0.removeAll() }
            let task = Task {
                withUnsafeCurrentTask { $0?.cancel() }
                do {
                    if route == 2 {
                        _ = try ArchiveSource(
                            data: zip, name: "nested.zip", nestingDepth: 1,
                            unlocker: NestedUnlocker(),
                            persistenceKey: .file(path: mappedURL.path).nested(entryPath: "nested.zip"),
                            engineFactory: factory)
                    } else {
                        _ = try ArchiveSource(url: route == 0 ? mappedURL : fileURL,
                                              engineFactory: factory)
                    }
                    XCTFail("キャンセル済みのオープンが成功した: \(route)")
                } catch {
                    XCTAssertTrue(error is CancellationError, "\(route): \(error)")
                }
            }
            await task.value
            XCTAssertEqual(ArchiveEngineDiagnostics.snapshot(),
                           .init(mmapRetryCount: 0, lastError: nil), "入口 \(route)")
            XCTAssertEqual(calls.withLock { $0 }, route == 1 ? ["file"] : ["data"])
        }
    }

    func testUncancelledPoolOpenFailureStillDisablesGrowth() async throws {
        let url = try writeZip(named: "failed-pool.zip", entries: (0..<3).map {
            (Array("p\($0).avifs".utf8), TestFixtures.pngData(width: 4 + $0, height: 6))
        })
        let opens = OSAllocatedUnfairLock(initialState: 0)
        let factory = ArchiveEngineFactory(
            openFile: ArchiveEngineFactory.live.openFile,
            openData: { data, role in
                let ordinal = opens.withLock { $0 += 1; return $0 }
                guard ordinal == 1 else { return nil }
                guard let engine = try ArchiveEngineFactory.live.openData(data, role) else { return nil }
                return PoolTestArchiveEngine(engine: engine)
            })
        let source = try ArchiveSource(url: url, engineFactory: factory)
        for (offset, entry) in try await source.entries().enumerated() {
            let image = try await source.image(for: entry, maxPixelSize: nil)
            XCTAssertEqual(image.width, 4 + offset)
        }
        XCTAssertEqual(opens.withLock { $0 }, 2, "通常の失敗では従来どおり増設を停止する")
        let count = await source.extractorCount
        XCTAssertEqual(count, 0)
    }

    func testCancelledPoolGrowthCanBeRetried() async throws {
        // OS の型情報サービスに依存しない拡張子を使い、PNG の実デコードは通す。
        let url = try writeZip(named: "cancelled-pool.zip", entries: (0..<4).map {
            (Array("p\($0).avifs".utf8), TestFixtures.pngData(width: 4 + $0, height: 6))
        })
        try await assertCancelledPoolGrowthCanBeRetried(
            url: url, cancelledPage: 1, expectedWidths: [4, 5, 6, 7])
    }

    func testCancelledSolidGroupAssignmentCanBeRetried() async throws {
        // 別の solid グループへ一時的に相乗りしても、その割当を固定しない。
        try await assertCancelledPoolGrowthCanBeRetried(
            url: fixture("blocks"), cancelledPage: 2, expectedWidths: [4, 4, 4, 4])
    }

    func testResourceFailureDuringPoolGrowthCanBeRetried() async throws {
        let url = try writeZip(named: "resource-pool.zip", entries: (0..<4).map {
            (Array("p\($0).avifs".utf8), TestFixtures.pngData(width: 4 + $0, height: 6))
        })
        try await assertCancelledPoolGrowthCanBeRetried(
            url: url, cancelledPage: 1, expectedWidths: [4, 5, 6, 7], resourceFailure: true)
    }

    func testResourceFailureCreatingFirstExtractorDoesNotDisableFutureGrowth() async throws {
        let url = try writeZip(named: "resource-first.zip", entries: [
            (Array("page.avifs".utf8), TestFixtures.pngData(width: 4, height: 6)),
        ])
        let opens = OSAllocatedUnfairLock(initialState: 0)
        let factory = ArchiveEngineFactory(openFile: ArchiveEngineFactory.live.openFile,
            openData: { data, role in
                let ordinal = opens.withLock { $0 += 1; return $0 }
                if ordinal == 2 { throw KaitoError.io(EMFILE) }
                guard let engine = try ArchiveEngineFactory.live.openData(data, role) else { return nil }
                return PoolTestArchiveEngine(engine: engine)
            })
        let source = try ArchiveSource(url: url, engineFactory: factory)
        let pages = try await source.entries()
        _ = try await source.image(for: pages[0], maxPixelSize: nil)
        let before = await source.extractorCount
        XCTAssertEqual(before, 0)
        _ = try await source.image(for: pages[0], maxPixelSize: nil)
        let after = await source.extractorCount
        XCTAssertEqual(after, 1)
    }

    func testCancelledFirstExtractorFailureIsTransient() async throws {
        let url = try writeZip(named: "first-cancel.zip", entries: [
            (Array("page.avifs".utf8), TestFixtures.pngData(width: 4, height: 6)),
        ])
        let opens = OSAllocatedUnfairLock(initialState: 0)
        let factory = ArchiveEngineFactory(
            openFile: ArchiveEngineFactory.live.openFile,
            openData: { data, role in
                let ordinal = opens.withLock { $0 += 1; return $0 }
                if ordinal == 2 { withUnsafeCurrentTask { $0?.cancel() } }
                guard let engine = try ArchiveEngineFactory.live.openData(data, role) else { return nil }
                return PoolTestArchiveEngine(engine: engine)
            })
        let source = try ArchiveSource(url: url, engineFactory: factory)
        let entries = try await source.entries()
        let entry = try XCTUnwrap(entries.first)
        let cancelled = Task { try await source.image(for: entry, maxPixelSize: nil) }
        do {
            _ = try await cancelled.value
            XCTFail("メイン書庫への退避も失敗したキャンセルは伝播する")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
        let image = try await source.image(for: entry, maxPixelSize: nil)
        XCTAssertEqual(image.width, 4)
        let count = await source.extractorCount
        XCTAssertEqual(count, 1, "最初の展開係の生成失敗も一時的に扱う")
    }

    private func assertCancelledPoolGrowthCanBeRetried(
        url: URL, cancelledPage: Int, expectedWidths: [Int], resourceFailure: Bool = false
    ) async throws {
        let busy = expectation(description: "最初の展開係を使用中にする")
        let cancelledOpen = expectation(description: "増設オープンをキャンセル済み Task で実行")
        let regrown = expectation(description: "後続の要求で増設を再試行")
        regrown.assertForOverFulfill = false
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let opens = OSAllocatedUnfairLock(initialState: 0)
        let factory = ArchiveEngineFactory(
            openFile: ArchiveEngineFactory.live.openFile,
            openData: { data, role in
                let ordinal = opens.withLock { $0 += 1; return $0 }
                if ordinal == 3, resourceFailure {
                    cancelledOpen.fulfill()
                    throw KaitoError.io(EMFILE)
                }
                // image() 入口の検査を通過後、KaitoKit を開く直前にキャンセルする。
                // actor 待機中にキャンセルされる競合を、時間待ちなしで再現する。
                if ordinal == 3 { withUnsafeCurrentTask { $0?.cancel() } }
                let engine: (any ArchiveEngine)?
                do {
                    engine = try ArchiveEngineFactory.live.openData(data, role)
                } catch {
                    if ordinal == 3 {
                        XCTAssertTrue(Task.isCancelled)
                        XCTAssertTrue(error is CancellationError, "キャンセルの理由を factory が保持する")
                        cancelledOpen.fulfill()
                    }
                    throw error
                }
                if ordinal == 3 {
                    XCTAssertTrue(Task.isCancelled)
                    XCTAssertNil(engine, "KaitoKit の実際のキャンセル契約を通す")
                    cancelledOpen.fulfill()
                }
                if ordinal >= 4 { regrown.fulfill() }
                guard let engine else { return nil }
                if ordinal == 2 {
                    return PoolTestArchiveEngine(engine: engine) {
                        busy.fulfill()
                        XCTAssertEqual(release.wait(timeout: .now() + 10), .success)
                    }
                }
                return PoolTestArchiveEngine(engine: engine)
            })
        let source = try ArchiveSource(url: url, engineFactory: factory)
        let pages = try await source.entries()
        XCTAssertEqual(pages.count, expectedWidths.count)
        guard pages.count == expectedWidths.count else { return }
        let first = Task { try await source.image(for: pages[0], maxPixelSize: nil) }
        await fulfillment(of: [busy], timeout: 3)
        let cancelled = Task {
            do {
                let image = try await source.image(for: pages[cancelledPage], maxPixelSize: nil)
                if resourceFailure {
                    XCTAssertEqual(image.width, expectedWidths[cancelledPage])
                } else { XCTFail("キャンセルされた展開の nil を成功扱いしない") }
            } catch {
                XCTAssertTrue(error is CancellationError, "\(error)")
            }
        }
        await fulfillment(of: [cancelledOpen], timeout: 3)
        let countAfterCancellation = await source.extractorCount
        XCTAssertEqual(countAfterCancellation, 1)

        // 最初の係を保持したまま再要求するので、正常なら必ず 2 個以上へ成長する。
        let later = pages[2...].map { entry in
            Task { try await source.image(for: entry, maxPixelSize: nil) }
        }
        await fulfillment(of: [regrown], timeout: 3)
        let count = await source.extractorCount
        XCTAssertGreaterThan(count, 1, "キャンセル 1 回で増設を恒久停止しない")
        release.signal()
        let firstImage = try await first.value
        XCTAssertEqual(firstImage.width, expectedWidths[0])
        await cancelled.value
        for (offset, task) in later.enumerated() {
            let image = try await task.value
            XCTAssertEqual(image.width, expectedWidths[2 + offset])
        }
    }

    func testCancelledWaiterDoesNotDropNestedPages() async throws {
        let png = TestFixtures.pngData(width: 4, height: 6)
        let nested = TestFixtures.storedZip(entries: [(Array("page.avifs".utf8), png)])
        let url = try writeZip(named: "nested-cancel.zip", entries: [
            (Array("cover.avifs".utf8), png), (Array("nested.zip".utf8), nested),
        ])
        let source = try ArchiveSource(url: url)
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await source.entries()
        }
        // 一覧構築はキャンセルを継承しない共有 Task。途中結果を恒久保存しない。
        let cancelledEntries = try await task.value
        let laterEntries = try await source.entries()
        XCTAssertEqual(cancelledEntries.map(\.pathInBook), ["cover.avifs", "nested.zip/page.avifs"])
        XCTAssertEqual(laterEntries.map(\.pathInBook), cancelledEntries.map(\.pathInBook))
    }

    func testShiftJISEntryNamesAreAutoDetected() async throws {
        // UTF-8 フラグなしの DOS ホスト ZIP に Shift-JIS 名を入れると、
        // KaitoKit が文字コードを自動判定する(仕様書 §4.17、設計書 §2.4)
        let png = TestFixtures.pngData(width: 2, height: 2)
        let sjis = { (s: String) in [UInt8](s.data(using: .shiftJIS)!) }
        let url = try writeZip(named: "sjis.zip", entries: [
            (sjis("画像1.png"), png),
            (sjis("画像2.png"), png),
            (sjis("漫画テスト絵巻.png"), png),
        ])
        let source = try ArchiveSource(url: url)
        let names = try await source.entries().map(\.name)
        XCTAssertEqual(Set(names), ["画像1.png", "画像2.png", "漫画テスト絵巻.png"])
    }

    func testUnflaggedUTF8Names() async throws {
        // UTF-8 フラグ(汎用ビット 11)を立てずに UTF-8 バイトの CJK 名を格納した ZIP。
        // KaitoKit の文字コード自動判定で、短い CJK 名も正しく復号することを確認する。
        // 1 文字名・日中韓・4 バイトの絵文字まで含める(設計書 §2.4)。
        let png = TestFixtures.pngData(width: 2, height: 2)
        let u8 = { (s: String) in [UInt8](s.utf8) }
        let url = try writeZip(named: "utf8noflag.zip", entries: [
            (u8("図.png"), png),        // 1 文字(推定器が最も外しやすい)
            (u8("目次.png"), png),      // 日本語
            (u8("封面.png"), png),      // 中国語
            (u8("표지.png"), png),      // 韓国語
            (u8("絵🎉.png"), png),      // 3 バイト + 4 バイト(絵文字)
        ])
        let source = try ArchiveSource(url: url)
        let names = try await source.entries().map(\.name)
        XCTAssertEqual(Set(names), ["図.png", "目次.png", "封面.png", "표지.png", "絵🎉.png"])
    }

    func testEncryptedZipPasswordFlow() async throws {
        // ZipCrypto 暗号化 ZIP を zip CLI で生成
        let plain = tempDir.appendingPathComponent("secret.png")
        try TestFixtures.pngData(width: 3, height: 3).write(to: plain)
        let zipURL = tempDir.appendingPathComponent("locked.zip")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        process.currentDirectoryURL = tempDir
        process.arguments = ["-j", "-P", "hunter2", zipURL.path, plain.path]
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)

        let source = try ArchiveSource(url: zipURL)
        let encrypted = await source.isEncrypted()
        XCTAssertTrue(encrypted)
        let wrong = await source.checkAndSetPassword("wrong")
        XCTAssertEqual(wrong, .rejected)
        let right = await source.checkAndSetPassword("hunter2")
        XCTAssertEqual(right, .accepted)
        let entry = try await source.entries()[0]
        let image = try await source.image(for: entry, maxPixelSize: nil)
        XCTAssertEqual(image.width, 3)
    }

    /// 画像も書庫/PDF もない暗号化書庫: 検証プローブがないので通す
    /// (拒否すると正しいパスワードでも「試行超過」と誤表示されるため)
    func testEncryptedZipWithNothingToVerifyAcceptsPassword() async throws {
        let text = tempDir.appendingPathComponent("notes.txt")
        try Data("hello".utf8).write(to: text)
        let zipURL = tempDir.appendingPathComponent("textonly.zip")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        process.currentDirectoryURL = tempDir
        process.arguments = ["-j", "-P", "hunter2", zipURL.path, text.path]
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)

        let source = try ArchiveSource(url: zipURL)
        let accepted = await source.checkAndSetPassword("anything")
        XCTAssertEqual(accepted, .accepted)
        let entries = try await source.entries()
        XCTAssertTrue(entries.isEmpty, "本としては空(表示できる画像なし)")
    }

    /// 高速ローカル判定では zip のスプールを省き(直読みで十分)、
    /// 低速判定では従来どおり全ページをローカル展開すること
    func testMediaProfileControlsZipSpooling() async throws {
        let png = TestFixtures.pngData(width: 4, height: 6)
        let entries: [(nameBytes: [UInt8], data: Data)] = [
            (Array("a.png".utf8), png), (Array("b.png".utf8), png),
        ]

        let fastURL = try writeZip(named: "fast.zip", entries: entries)
        let fast = try ArchiveSource(url: fastURL)
        await fast.applyMediaProfile(MediaProfile(mediaClass: .fastLocal))
        await fast.beginBackgroundPreparation(spoolSizeLimit: 1 << 30)
        await fast.waitForSpoolCompletion()
        let fastSpooled = await fast.spooledEntryCount
        XCTAssertEqual(fastSpooled, 0, "高速ローカルの zip はスプールしない")

        let slowURL = try writeZip(named: "slow.zip", entries: entries)
        let slow = try ArchiveSource(url: slowURL)
        await slow.applyMediaProfile(MediaProfile(mediaClass: .slowLocal))
        await slow.beginBackgroundPreparation(spoolSizeLimit: 1 << 30)
        await slow.waitForSpoolCompletion()
        let slowSpooled = await slow.spooledEntryCount
        XCTAssertEqual(slowSpooled, 2, "低速媒体は従来どおり全ページ展開する")
    }

    /// 高度設定のスプール方針(明示)は自動判定より優先されること
    func testSpoolOverrideBeatsProfileClass() async throws {
        let png = TestFixtures.pngData(width: 4, height: 6)
        let entries: [(nameBytes: [UInt8], data: Data)] = [
            (Array("a.png".utf8), png),
        ]

        // 「行わない」: 低速媒体でも展開しない
        let neverURL = try writeZip(named: "never.zip", entries: entries)
        let never = try ArchiveSource(url: neverURL)
        await never.applyMediaProfile(
            MediaProfile(mediaClass: .slowLocal, spoolOverride: false))
        await never.beginBackgroundPreparation(spoolSizeLimit: 1 << 30)
        await never.waitForSpoolCompletion()
        let neverSpooled = await never.spooledEntryCount
        XCTAssertEqual(neverSpooled, 0)

        // 「常に行う」: 高速ローカルの zip でも展開する
        let alwaysURL = try writeZip(named: "always.zip", entries: entries)
        let always = try ArchiveSource(url: alwaysURL)
        await always.applyMediaProfile(
            MediaProfile(mediaClass: .fastLocal, spoolOverride: true))
        await always.beginBackgroundPreparation(spoolSizeLimit: 1 << 30)
        await always.waitForSpoolCompletion()
        let alwaysSpooled = await always.spooledEntryCount
        XCTAssertEqual(alwaysSpooled, 1)
    }

    func testSpoolingServesPagesFromLocalFiles() async throws {
        let png = TestFixtures.pngData(width: 4, height: 6)
        let url = try writeZip(named: "book.zip", entries: [
            (Array("a.png".utf8), png),
            (Array("b.png".utf8), png),
            (Array("c.png".utf8), png),
        ])
        let source = try ArchiveSource(url: url)
        await source.beginSpooling(sizeLimit: 1 << 30)
        await source.waitForSpoolCompletion()
        let spooled = await source.spooledEntryCount
        XCTAssertEqual(spooled, 3)
        // スプール後もページは正しくデコードできる
        let entry = try await source.entries()[1]
        let image = try await source.image(for: entry, maxPixelSize: nil)
        XCTAssertEqual(image.width, 4)
        XCTAssertEqual(image.height, 6)
    }

    func testSpoolingSkippedWhenOverSizeLimit() async throws {
        let png = TestFixtures.pngData(width: 4, height: 6)
        let url = try writeZip(named: "book.zip", entries: [(Array("a.png".utf8), png)])
        let source = try ArchiveSource(url: url)
        await source.beginSpooling(sizeLimit: 1)  // 上限超過 → スプールしない
        await source.waitForSpoolCompletion()
        let spooled = await source.spooledEntryCount
        XCTAssertEqual(spooled, 0)
        // オンデマンド経路は従来どおり動く
        let entry = try await source.entries()[0]
        let image = try await source.image(for: entry, maxPixelSize: nil)
        XCTAssertEqual(image.width, 4)
    }

    func testSpoolStatusFinishesAndRepeatedStartDoesNotRestart() async throws {
        let png = TestFixtures.pngData(width: 4, height: 6)
        let url = try writeZip(named: "status.zip", entries: [
            (Array("a.png".utf8), png), (Array("b.png".utf8), png),
        ])
        let source = try ArchiveSource(url: url)
        let initial = await source.spoolStats()
        XCTAssertFalse(initial.active)
        let started = await source.startSpoolingAndReadStats()
        XCTAssertTrue(started.active)
        await source.waitForSpoolCompletion()
        let finished = await source.spoolStats()
        XCTAssertFalse(finished.active, "完了後は実行中と報告しない")
        XCTAssertEqual(finished.spooled, 2)
        XCTAssertEqual(finished.bytes, Int64(png.count * 2))
        let repeated = await source.startSpoolingAndReadStats()
        XCTAssertFalse(repeated.active, "完了済みの準備を再実行しない")
        XCTAssertEqual(repeated, finished)
    }

    func testAnimatedPageDataReusesDisplayExtraction() async throws {
        let probe = SpoolEngineProbe()
        let source = try Self.spoolSource(groups: [0, 0], probe: probe)
        await source.applyMediaProfile(MediaProfile(mediaClass: .network, spoolOverride: false))
        let page = try await source.entries()[1]
        _ = try await source.image(for: page, maxPixelSize: nil)
        let data = await source.imageData(for: page)
        XCTAssertEqual(data, probe.data)
        XCTAssertEqual(probe.state.withLock { $0.primaryReads }, [1])
    }

    func testRecentRawDataSkipsStillExtensionsAndOversizedEntries() async throws {
        var large = TestFixtures.pngData(width: 4, height: 6)
        large.append(Data(count: 33 << 20))
        for probe in [SpoolEngineProbe(fileExtension: "jpg"), SpoolEngineProbe(data: large)] {
            let source = try Self.spoolSource(groups: [0, 0], probe: probe)
            await source.applyMediaProfile(MediaProfile(mediaClass: .network, spoolOverride: false))
            let page = PageEntry(id: 0, name: "page.\(probe.fileExtension)", pathInBook: "page.\(probe.fileExtension)",
                                 fileURL: nil, creationDate: nil, modificationDate: nil)
            _ = try await source.image(for: page, maxPixelSize: nil)
            let data = await source.imageData(for: page)
            XCTAssertEqual(data, probe.data)
            XCTAssertEqual(probe.state.withLock { $0.primaryReads }, [0, 0])
        }
    }

    func testRecentRawDataSurvivesPrefetchOfNeighbours() async throws {
        let probe = SpoolEngineProbe()
        let source = try Self.spoolSource(groups: Array(repeating: 0, count: 8), probe: probe)
        await source.applyMediaProfile(MediaProfile(mediaClass: .network, spoolOverride: false))
        let pages = try await source.entries()
        for page in pages.prefix(7) { _ = try await source.image(for: page, maxPixelSize: nil) }
        let data = await source.imageData(for: pages[0])
        XCTAssertEqual(data, probe.data)
        XCTAssertEqual(probe.state.withLock { $0.primaryReads }, Array(Int32(0)..<7))
    }

    func testRecentRawDataIsBoundedAndDroppedOnIdleRelease() async throws {
        let probe = SpoolEngineProbe()
        let source = try Self.spoolSource(groups: Array(repeating: 0, count: 9), probe: probe)
        await source.applyMediaProfile(MediaProfile(mediaClass: .network, spoolOverride: false))
        let pages = try await source.entries()
        for page in pages { _ = try await source.image(for: page, maxPixelSize: nil) }
        _ = await source.imageData(for: pages[0])
        XCTAssertEqual(probe.state.withLock { $0.primaryReads }, Array(Int32(0)..<9) + [0])
        _ = await source.releaseIdleDecodedState()
        _ = await source.imageData(for: pages[8])
        XCTAssertEqual(probe.state.withLock { $0.primaryReads.last }, 8)

        let started = expectation(description: "生データ解放中のスプール")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let activeProbe = SpoolEngineProbe(beforeSpoolRead: { index in
            if index == 0 { started.fulfill(); _ = release.wait(timeout: .now() + 10) }
        })
        let activeSource = try Self.spoolSource(groups: [0, 0], probe: activeProbe)
        let activePages = try await activeSource.entries()
        await activeSource.beginSpooling(sizeLimit: 1 << 30)
        await fulfillment(of: [started], timeout: 3)
        let released = await activeSource.releaseIdleDecodedState()
        XCTAssertFalse(released)
        let reader = Task { await activeSource.imageData(for: activePages[1]) }
        await Self.waitForWaiters(1, source: activeSource)
        await activeSource.pauseSpooling()
        let activeData = await reader.value
        XCTAssertEqual(activeData, activeProbe.data)
        XCTAssertEqual(activeProbe.state.withLock { $0.primaryReads }, [1])
        release.signal()
        await activeSource.waitForSpoolCompletion()

        // 件数だけでなく総バイト量も制限する(cooViewer-wlwp)。
        var large = TestFixtures.pngData(width: 4, height: 6)
        large.append(Data(count: 23 << 20))
        let largeProbe = SpoolEngineProbe(data: large)
        let largeSource = try Self.spoolSource(groups: [0, 0, 0], probe: largeProbe)
        await largeSource.applyMediaProfile(MediaProfile(mediaClass: .network, spoolOverride: false))
        let largePages = try await largeSource.entries()
        for page in largePages { _ = try await largeSource.image(for: page, maxPixelSize: nil) }
        _ = await largeSource.imageData(for: largePages[0])
        XCTAssertEqual(largeProbe.state.withLock { $0.primaryReads }, [0, 1, 2, 0])
    }

    func testSerialDisplayWaitsForRunningSpoolInsteadOfPrimary() async throws {
        let started = expectation(description: "専用復号器で先頭ページを展開中")
        let displayRequested = expectation(description: "表示要求を投入")
        displayRequested.expectedFulfillmentCount = 2
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let probe = SpoolEngineProbe(beforeSpoolRead: { index in
            if index == 0 {
                started.fulfill()
                XCTAssertEqual(release.wait(timeout: .now() + 10), .success)
            }
        })
        let source = try Self.spoolSource(groups: Array(repeating: 0, count: 64), probe: probe)
        let pages = try await source.entries()
        await source.beginSpooling(sizeLimit: 1 << 30)
        await fulfillment(of: [started], timeout: 3)
        let display = Task(priority: .userInitiated) {
            displayRequested.fulfill()
            return try await source.image(for: pages[62], maxPixelSize: nil)
        }
        let imageData = Task(priority: .userInitiated) {
            displayRequested.fulfill()
            return await source.imageData(for: pages[63])
        }
        await fulfillment(of: [displayRequested], timeout: 3)
        await Self.waitForWaiters(2, source: source)
        release.signal()
        let image = try await display.value
        let data = await imageData.value
        XCTAssertEqual(image.width, 4)
        XCTAssertEqual(data, probe.data)
        await source.waitForSpoolCompletion()
        let state = probe.state.withLock { $0 }
        XCTAssertEqual(state.reopenCalls, 1)
        XCTAssertEqual(state.primaryReads, [], "表示は単調前進するスプールへ合流する")
        XCTAssertEqual(state.spoolReads, Array(Int32(0)..<64), "スプールは専用復号器で単調増加する")
        XCTAssertEqual(state.liveSpoolEngines, 0, "ソースを保持していても完了で専用復号器を解放する")
        XCTAssertEqual(state.primaryDiscards, 1, "完了時の主書庫の復号状態解放を維持する")
        let stats = await source.spoolStats()
        XCTAssertEqual(stats.spooled, 64)
        XCTAssertFalse(stats.active)
    }

    private static func waitForWaiters(_ count: Int, source: ArchiveSource) async {
        // 遅い CI では固定回数の yield が低優先度タスクの実行開始前に尽きるため、期限まで短く休止する。
        let deadline = ContinuousClock.now + .seconds(10)
        while ContinuousClock.now < deadline {
            if await source.spoolWaiterCount == count { return }
            try? await Task.sleep(for: .milliseconds(1))
        }
        let observedCount = await source.spoolWaiterCount
        XCTFail("待ち手が登録されない（期待: \(count)、実際: \(observedCount)）")
    }

    func testSerialSpoolAdoptsPrimaryThenBackfillsPrefix() async throws {
        let started = expectation(description: "引き渡した位置から再開")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let probe = SpoolEngineProbe(beforePrimaryRead: { index in
            if index == 11 { started.fulfill(); _ = release.wait(timeout: .now() + 10) }
        })
        let source = try Self.spoolSource(groups: Array(repeating: 0, count: 16), probe: probe)
        let pages = try await source.entries()
        await source.applyMediaProfile(MediaProfile(mediaClass: .network, spoolOverride: false))
        _ = await source.imageData(for: pages[10])
        await source.applyMediaProfile(MediaProfile(mediaClass: .network, spoolOverride: true))
        await source.beginSpooling(sizeLimit: 1 << 30)
        await fulfillment(of: [started], timeout: 3)
        let leading = Task { await source.imageData(for: pages[12]) }
        let data = await source.imageData(for: pages[5])
        await Self.waitForWaiters(1, source: source)
        XCTAssertEqual(data, probe.data)
        XCTAssertEqual(probe.state.withLock { $0.primaryReads }, [10, 11, 5])
        let prefixHelpers = await source.extractorCount
        XCTAssertEqual(prefixHelpers, 1, "末尾走査中の後退は独立した係で直ちに読む")
        release.signal()
        let next = await leading.value
        XCTAssertEqual(next, probe.data)
        XCTAssertEqual(data, probe.data)
        await source.waitForSpoolCompletion()
        XCTAssertEqual(probe.state.withLock { $0.primaryReads }, [10, 11, 5] + Array(Int32(12)..<16) + Array(Int32(0)..<11))
        XCTAssertEqual(probe.state.withLock { $0.spoolReads }, [])
        let waiters = await source.spoolWaiterCount
        XCTAssertEqual(waiters, 0)
    }

    func testSlowBackwardReadLeavesSpooledPagesResponsive() async throws {
        for raw in [true, false] {
            let scanning = expectation(description: "末尾側の2枚目で待つ")
            let backward = expectation(description: "先頭側の長い再展開を開始")
            let served = expectation(description: "別の保存済みページはすぐ返る")
            let releaseScan = DispatchSemaphore(value: 0)
            let releaseRead = DispatchSemaphore(value: 0)
            defer { releaseScan.signal(); releaseRead.signal() }
            let once = OSAllocatedUnfairLock(initialState: false)
            let blockBackward: @Sendable (Int32) -> Void = { id in
                if id == 0, once.withLock({ if $0 { return false }; $0 = true; return true }) {
                    backward.fulfill()
                    _ = releaseRead.wait(timeout: .now() + 5)
                }
            }
            let probe = SpoolEngineProbe(beforeSpoolRead: blockBackward, beforePrimaryRead: { id in
                blockBackward(id)
                if id == 3 { scanning.fulfill(); _ = releaseScan.wait(timeout: .now() + 5) }
            })
            let source = try Self.spoolSource(groups: [0, 0, 0, 0], probe: probe)
            let pages = try await source.entries()
            _ = await source.imageData(for: pages[1])
            await source.beginSpooling(sizeLimit: 1 << 30)
            await fulfillment(of: [scanning], timeout: 3)
            let read = Task {
                if raw { _ = await source.imageData(for: pages[0]) }
                else { _ = try await source.image(for: pages[0], maxPixelSize: nil) }
            }
            await fulfillment(of: [backward], timeout: 3)
            let stored = Task {
                let data = await source.imageData(for: pages[2])
                XCTAssertEqual(data, probe.data)
                served.fulfill()
            }
            await fulfillment(of: [served], timeout: 1)
            releaseRead.signal()
            releaseScan.signal()
            try await read.value
            await stored.value
            await source.waitForSpoolCompletion()
        }
    }

    func testFirstDisplayStartsSerialSpoolBeforeRouting() async throws {
        let started = expectation(description: "初表示がスプールを開始")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let probe = SpoolEngineProbe(beforeSpoolRead: { index in
            if index == 0 { started.fulfill(); _ = release.wait(timeout: .now() + 10) }
        })
        let source = try Self.spoolSource(groups: [0, 0, 0], probe: probe)
        await source.configureSpooling(sizeLimit: 1 << 30)
        await source.applyMediaProfile(MediaProfile(mediaClass: .network, spoolOverride: true))
        let pages = try await source.entries()
        let display = Task(priority: .userInitiated) {
            try await PageRequestIntent.$isDisplay.withValue(true) { try await source.image(for: pages[2], maxPixelSize: nil) }
        }
        await fulfillment(of: [started], timeout: 3)
        await Self.waitForWaiters(1, source: source)
        XCTAssertEqual(probe.state.withLock { $0.primaryReads }, [])
        release.signal()
        let image = try await display.value
        XCTAssertEqual(image.width, 4)
        await source.waitForSpoolCompletion()
        XCTAssertEqual(probe.state.withLock { $0.primaryReads }, [])
    }

    // MARK: - CV4-1: 先読みはスプールの開始が見込まれる間 solid の主展開を始めない

    func testPrefetchDeclinesBeforeSerialSpoolStartsWithoutTouchingPrimary() async throws {
        let probe = SpoolEngineProbe()
        let source = try Self.spoolSource(groups: [0, 0, 0], probe: probe)
        await source.configureSpooling(sizeLimit: 1 << 30)
        await source.applyMediaProfile(MediaProfile(mediaClass: .network, spoolOverride: true))
        let pages = try await source.entries()
        for page in [pages[0], pages[2]] {
            do {
                _ = try await PageRequestIntent.$isPrefetch.withValue(true) {
                    try await source.image(for: page, maxPixelSize: nil)
                }
                XCTFail("未開始のスプールを待つ先読みは断る")
            } catch {}
        }
        XCTAssertEqual(probe.state.withLock { $0.primaryReads }, [])
        XCTAssertEqual(probe.state.withLock { $0.reopenCalls }, 0)
        let directory = await source.spoolDirectoryForTesting
        XCTAssertNil(directory)
        let waiters = await source.spoolWaiterCount
        XCTAssertEqual(waiters, 0)
        // 表示の意図を持たない通常の要求(サムネイル等)は従来どおり主書庫で読む。
        let thumbnail = try await source.image(for: pages[1], maxPixelSize: 100)
        XCTAssertEqual(thumbnail.width, 4)
        XCTAssertEqual(probe.state.withLock { $0.primaryReads }, [1])
    }

    func testPrefetchStillUsesPrimaryUnderNeverPolicyOrZeroBudget() async throws {
        for never in [true, false] {
            let probe = SpoolEngineProbe()
            let source = try Self.spoolSource(groups: [0, 0, 0], probe: probe)
            await source.configureSpooling(sizeLimit: never ? 1 << 30 : 0)
            await source.applyMediaProfile(MediaProfile(mediaClass: .network, spoolOverride: never ? false : true))
            let pages = try await source.entries()
            let image = try await PageRequestIntent.$isPrefetch.withValue(true) {
                try await source.image(for: pages[2], maxPixelSize: nil)
            }
            XCTAssertEqual(image.width, 4)
            XCTAssertEqual(probe.state.withLock { $0.primaryReads }, [2], never ? "方針「しない」" : "予算外")
            XCTAssertEqual(probe.state.withLock { $0.reopenCalls }, 0)
        }
    }

    func testPrefetchDeclinesWhileSerialSpoolWaitsForBackgroundGate() async throws {
        let probe = SpoolEngineProbe()
        let source = try Self.spoolSource(groups: [0, 0, 0], probe: probe)
        await source.configureSpooling(sizeLimit: 1 << 30)
        await source.applyMediaProfile(MediaProfile(mediaClass: .network, spoolOverride: true))
        let pages = try await source.entries()
        let gate = ArchiveSource.backgroundSpoolGate
        var acquired = 0
        while await gate.tryAcquire() { acquired += 1 }
        let held = acquired
        addTeardownBlock {
            source.cancelSpoolingForWindow()
            for _ in 0..<held { await gate.release() }
            await source.waitForSpoolCompletion()
        }
        XCTAssertGreaterThan(held, 0)
        let started = await source.beginSpooling(sizeLimit: 1 << 30, interactive: false)
        XCTAssertTrue(started)
        let deadline = ContinuousClock.now + .seconds(10)
        while ContinuousClock.now < deadline {
            if await gate.debugCounts().queued > 0 { break }
            try? await Task.sleep(for: .milliseconds(1))
        }
        let queued = await gate.debugCounts().queued
        XCTAssertGreaterThan(queued, 0, "背景走査をゲート待ちに留める")
        XCTAssertTrue(source.hasRunningSpool)
        let stats = await source.spoolStats()
        XCTAssertEqual(stats.bytes, 0)
        XCTAssertEqual(stats.spooled, 0)
        let clock = ContinuousClock()
        let start = clock.now
        for page in [pages[0], pages[2]] {
            do {
                _ = try await PageRequestIntent.$isPrefetch.withValue(true) {
                    try await source.image(for: page, maxPixelSize: nil)
                }
                XCTFail("ゲート待ちの走査より先に主展開へ進まない")
            } catch BookSourceError.temporarilyUnavailable {
            } catch {
                XCTFail("先読みの辞退以外の失敗: \(error)")
            }
        }
        XCTAssertLessThan(clock.now - start, .seconds(1), "先読みはゲートを待たず速やかに断る")
        XCTAssertEqual(probe.state.withLock { $0.primaryReads }, [])
        XCTAssertEqual(probe.state.withLock { $0.spoolReads }, [])
        XCTAssertEqual(probe.state.withLock { $0.reopenCalls }, 0)
        let waiters = await source.spoolWaiterCount
        XCTAssertEqual(waiters, 0)
        await source.pauseSpooling()
        await source.waitForSpoolCompletion()
    }

    func testPrefetchDeclinesHeadDuringTailPassButWaitsForTail() async throws {
        let started = expectation(description: "引き渡した位置から末尾を走査中")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let probe = SpoolEngineProbe(beforePrimaryRead: { index in
            if index == 11 { started.fulfill(); _ = release.wait(timeout: .now() + 10) }
        })
        let source = try Self.spoolSource(groups: Array(repeating: 0, count: 16), probe: probe)
        let pages = try await source.entries()
        await source.applyMediaProfile(MediaProfile(mediaClass: .network, spoolOverride: false))
        _ = await source.imageData(for: pages[10])
        await source.applyMediaProfile(MediaProfile(mediaClass: .network, spoolOverride: true))
        await source.beginSpooling(sizeLimit: 1 << 30)
        await fulfillment(of: [started], timeout: 3)
        do {
            _ = try await PageRequestIntent.$isPrefetch.withValue(true) {
                try await source.image(for: pages[5], maxPixelSize: nil)
            }
            XCTFail("末尾走査中の先頭部分は先読みで主展開しない")
        } catch {}
        XCTAssertEqual(probe.state.withLock { $0.spoolReads }, [], "新しい主エンジンで先頭を展開しない")
        let tail = Task {
            try await PageRequestIntent.$isPrefetch.withValue(true) {
                try await source.image(for: pages[13], maxPixelSize: nil)
            }
        }
        await Self.waitForWaiters(1, source: source)
        release.signal()
        let image = try await tail.value
        XCTAssertEqual(image.width, 4, "走査が届く末尾の先読みは従来どおり待つ")
        await source.waitForSpoolCompletion()
        XCTAssertEqual(probe.state.withLock { $0.spoolReads }, [])
        let late = try await PageRequestIntent.$isPrefetch.withValue(true) {
            try await source.image(for: pages[5], maxPixelSize: nil)
        }
        XCTAssertEqual(late.width, 4, "スプール済みになれば先読みも読める")
        let waiters = await source.spoolWaiterCount
        XCTAssertEqual(waiters, 0)
    }

    func testAdoptedTailAndPrefixWaitersResumeExactlyOnceOnEveryExit() async throws {
        for prefix in [false, true] {
            for action in ["complete", "pause", "discard", "abandon", "deinit"] {
                let started = expectation(description: "引き渡し後の展開を停止")
                let resumed = expectation(description: "全票を一度ずつ再開")
                resumed.expectedFulfillmentCount = 8
                let release = DispatchSemaphore(value: 0)
                let once = OSAllocatedUnfairLock(initialState: false)
                defer { release.signal() }
                let blockedID: Int32 = prefix ? 0 : 2
                let probe = SpoolEngineProbe(beforePrimaryRead: { id in
                    if id == blockedID, once.withLock({ if $0 { return false }; $0 = true; return true }) {
                        started.fulfill(); _ = release.wait(timeout: .now() + 10)
                    }
                })
                var source: ArchiveSource? = try Self.spoolSource(groups: [0, 0, 0, 0], probe: probe)
                let pages = try await source!.entries()
                await source!.applyMediaProfile(MediaProfile(mediaClass: .network, spoolOverride: false))
                _ = await source!.imageData(for: pages[1])
                await source!.applyMediaProfile(MediaProfile(mediaClass: .network, spoolOverride: true))
                await source!.beginSpooling(sizeLimit: 1 << 30)
                await fulfillment(of: [started], timeout: 3)
                let waiters = source!.spoolWaitersForTesting
                let tasks = (0..<8).map { _ in
                    Task {
                        do { _ = try await waiters.wait(for: prefix ? 1 : 3) }
                        catch { XCTAssertTrue(error is CancellationError) }
                        resumed.fulfill()
                    }
                }
                while waiters.count < 8 { await Task.yield() }
                for task in tasks.prefix(4) { task.cancel() }
                var stop: Task<Void, Never>?
                if action == "deinit" {
                    weak let owner = source
                    source = nil
                    XCTAssertNil(owner)
                } else if let retained = source {
                    stop = Task {
                        switch action {
                        case "pause": await retained.pauseSpooling()
                        case "discard": await retained.discardSpool()
                        case "abandon": retained.abandonAssembly()
                        default: break
                        }
                    }
                }
                if action == "complete" { release.signal() }
                await fulfillment(of: [resumed], timeout: 3)
                release.signal()
                for task in tasks { await task.value }
                await stop?.value
                await source?.waitForSpoolCompletion()
                XCTAssertEqual(waiters.count, 0)
            }
        }
    }

    func testWaiterIsNotRegisteredBeyondRemainingBudget() async throws {
        let started = expectation(description: "先頭で停止")
        let served = expectation(description: "予算外は直ちに主側へ")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let probe = SpoolEngineProbe(beforeSpoolRead: { index in
            if index == 0 { started.fulfill(); _ = release.wait(timeout: .now() + 10) }
        })
        let source = try Self.spoolSource(groups: [0, 0, 0, 0], probe: probe)
        let pages = try await source.entries()
        await source.beginSpooling(sizeLimit: Int64(probe.data.count * 2))
        await fulfillment(of: [started], timeout: 3)
        let display = Task {
            let data = await source.imageData(for: pages[3])
            served.fulfill()
            return data
        }
        await fulfillment(of: [served], timeout: 3)
        let data = await display.value
        XCTAssertEqual(data, probe.data)
        let waiters = await source.spoolWaiterCount
        XCTAssertEqual(waiters, 0)
        XCTAssertEqual(probe.state.withLock { $0.primaryReads }, [3])
        release.signal()
        await source.waitForSpoolCompletion()
    }

    func testUnavailableInteractiveGateUsesPrimaryWithoutRegisteringWaiter() async throws {
        let gate = ArchiveSource.interactiveSpoolGate
        var held = 0
        defer {
            let remaining = held
            Task { for _ in 0..<remaining { await gate.release() } }
        }
        for _ in 0..<2 {
            guard await gate.acquire(interactive: true) else { return XCTFail("枠の確保失敗") }
            held += 1
        }
        let probe = SpoolEngineProbe()
        let source = try Self.spoolSource(groups: [0, 0, 0], probe: probe)
        await source.configureSpooling(sizeLimit: 1 << 30)
        await source.applyMediaProfile(MediaProfile(mediaClass: .network, spoolOverride: true))
        let pages = try await source.entries()
        let served = expectation(description: "対話枠が満杯なら主側を使用")
        let display = Task(priority: .userInitiated) {
            let data = await PageRequestIntent.$isDisplay.withValue(true) { await source.imageData(for: pages[1]) }
            served.fulfill()
            return data
        }
        await fulfillment(of: [served], timeout: 3)
        let waiters = await source.spoolWaiterCount
        XCTAssertEqual(waiters, 0)
        XCTAssertEqual(probe.state.withLock { $0.primaryReads }, [1])
        while held > 0 { held -= 1; await gate.release() }
        let data = await display.value
        XCTAssertEqual(data, probe.data)
        await source.waitForSpoolCompletion()
    }

    func testAdoptionBudgetsTailBeforeLargeUnspooledPrefix() async throws {
        let data = TestFixtures.pngData(width: 4, height: 6)
        let size = Int64(data.count)
        let probe = SpoolEngineProbe(data: data, declaredSizes: [10_000, size, size])
        let source = try Self.spoolSource(groups: [0, 0, 0], probe: probe)
        let pages = try await source.entries()
        await source.applyMediaProfile(MediaProfile(mediaClass: .network, spoolOverride: false))
        _ = await source.imageData(for: pages[0])
        await source.applyMediaProfile(MediaProfile(mediaClass: .network, spoolOverride: true))
        await source.beginSpooling(sizeLimit: size * 2)
        await source.waitForSpoolCompletion()
        let stats = await source.spoolStats()
        XCTAssertEqual(stats.spooled, 2)
        XCTAssertTrue(stats.paused)
        XCTAssertEqual(probe.state.withLock { $0.primaryReads }, [0, 1, 2])
    }

    func testEncryptedAndSensitiveAdoptionAndPrefixNeverWritePlaintext() async throws {
        for sensitive in [false, true] {
            let probe = SpoolEngineProbe(encrypted: !sensitive)
            let source = try Self.spoolSource(groups: [0, 0, 0, 0], probe: probe, sensitive: sensitive)
            let pages = try await source.entries()
            await source.applyMediaProfile(MediaProfile(mediaClass: .network, spoolOverride: false))
            _ = await source.imageData(for: pages[1])
            await source.applyMediaProfile(MediaProfile(mediaClass: .network, spoolOverride: true))
            await source.beginSpooling(sizeLimit: Int64(2 * (probe.data.count + 28)))
            await source.waitForSpoolCompletion()
            let prefix = await source.spoolStats()
            XCTAssertEqual(prefix.spooled, 2)
            await source.beginSpooling(sizeLimit: 1 << 30)
            await source.waitForSpoolCompletion()
            let directory = await source.spoolDirectoryForTesting
            let files = try FileManager.default.contentsOfDirectory(at: XCTUnwrap(directory), includingPropertiesForKeys: nil)
            XCTAssertEqual(files.count, 4)
            for file in files {
                let bytes = try Data(contentsOf: file)
                XCTAssertNotEqual(bytes, probe.data)
                XCTAssertNotEqual(bytes.prefix(4), probe.data.prefix(4))
                XCTAssertEqual(bytes.count, probe.data.count + 28)
            }
            for page in pages {
                let data = await source.imageData(for: page)
                XCTAssertEqual(data, probe.data)
            }
        }
    }

    func testSpooledPageIsServedWhileSpoolEntryIsInFlight() async throws {
        let started = expectation(description: "5 の展開中")
        let served = expectation(description: "2 の表示完了")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let probe = SpoolEngineProbe(beforeSpoolRead: { index in
            if index == 5 { started.fulfill(); _ = release.wait(timeout: .now() + 10) }
        })
        let source = try Self.spoolSource(groups: Array(repeating: 0, count: 8), probe: probe)
        let pages = try await source.entries()
        await source.beginSpooling(sizeLimit: 1 << 30)
        await fulfillment(of: [started], timeout: 3)
        let display = Task {
            let image = try await source.image(for: pages[2], maxPixelSize: nil)
            served.fulfill()
            return image
        }
        await fulfillment(of: [served], timeout: 3)
        let image = try await display.value
        XCTAssertEqual(image.width, 4)
        release.signal()
        await source.waitForSpoolCompletion()
        XCTAssertEqual(probe.state.withLock { $0.primaryReads }, [])
    }

    func testSpoolWaitersResumeOnPauseDiscardAbandonAndDeinit() async throws {
        for action in ["pause", "discard", "abandon", "deinit"] {
            let started = expectation(description: action + " 先頭停止")
            let resumed = expectation(description: action + " 待ち手再開")
            let release = DispatchSemaphore(value: 0)
            defer { release.signal() }
            let probe = SpoolEngineProbe(beforeSpoolRead: { index in
                if index == 0 { started.fulfill(); _ = release.wait(timeout: .now() + 10) }
            })
            var source: ArchiveSource? = try Self.spoolSource(groups: [0, 0, 0, 0], probe: probe)
            let pages = try await source!.entries()
            await source!.beginSpooling(sizeLimit: 1 << 30)
            await fulfillment(of: [started], timeout: 3)
            if action == "deinit" {
                // 通常の画像要求自体はソースを保持するため、所有者を保持しない票で deinit の排出を検証する。
                let waiters = source!.spoolWaitersForTesting
                let waiter = Task { let data = try await waiters.wait(for: 3); resumed.fulfill(); return data }
                while waiters.count != 1 { await Task.yield() }
                weak var weakSource = source
                source = nil
                await fulfillment(of: [resumed], timeout: 3)
                let data = try await waiter.value
                XCTAssertNil(data)
                XCTAssertNil(weakSource)
            } else {
                let retained = source!
                let waiter = Task { let data = await retained.imageData(for: pages[3]); resumed.fulfill(); return data }
                await Self.waitForWaiters(1, source: retained)
                let stop = Task {
                    switch action {
                    case "discard": await retained.discardSpool()
                    case "abandon": retained.abandonAssembly()
                    default: await retained.pauseSpooling()
                    }
                }
                await fulfillment(of: [resumed], timeout: 3)
                let data = await waiter.value
                XCTAssertEqual(data, probe.data)
                XCTAssertEqual(probe.state.withLock { $0.primaryReads }, [3])
                release.signal()
                await stop.value
                await retained.waitForSpoolCompletion()
            }
            release.signal()
        }
    }

    func testWaiterFallsBackWhenSpoolSkipsEntry() async throws {
        let started = expectation(description: "先頭停止")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let probe = SpoolEngineProbe(declaredSizes: [128, ArchiveSource.perPageDecodeSizeLimit + 1, 128],
                                    failedSpoolIDs: [2], beforeSpoolRead: { index in
            if index == 0 { started.fulfill(); _ = release.wait(timeout: .now() + 10) }
        })
        let source = try Self.spoolSource(groups: [0, 0, 0], probe: probe)
        let pages = try await source.entries()
        await source.beginSpooling(sizeLimit: 1 << 30)
        await fulfillment(of: [started], timeout: 3)
        let oversized = Task { await source.imageData(for: pages[1]) }
        let missing = Task { await source.imageData(for: pages[2]) }
        await Self.waitForWaiters(1, source: source)
        release.signal()
        let noData = await oversized.value
        let data = await missing.value
        XCTAssertNil(noData)
        XCTAssertEqual(data, probe.data)
        await source.waitForSpoolCompletion()
        XCTAssertEqual(probe.state.withLock { $0.primaryReads }, [2])
    }

    func testPrefixSpoolStopsAtBudgetAndKeepsPrimaryState() async throws {
        let probe = SpoolEngineProbe()
        let source = try Self.spoolSource(groups: Array(repeating: 0, count: 8), probe: probe)
        let pages = try await source.entries()
        await source.beginSpooling(sizeLimit: Int64(probe.data.count * 3))
        await source.waitForSpoolCompletion()
        let stats = await source.spoolStats()
        XCTAssertEqual(stats.spooled, 3)
        XCTAssertTrue(stats.paused)
        XCTAssertFalse(stats.active)
        XCTAssertEqual(probe.state.withLock { $0.primaryDiscards }, 0)
        let cachedPages = await source.currentlySupportsParallelPageLoads(forEntryIDs: [pages[0].id, pages[2].id])
        let mixedPages = await source.currentlySupportsParallelPageLoads(forEntryIDs: [pages[0].id, pages[7].id])
        let wholeBook = await source.currentlySupportsParallelPageLoads(forEntryIDs: [])
        XCTAssertTrue(cachedPages)
        XCTAssertFalse(mixedPages)
        XCTAssertFalse(wholeBook)
        let data = await source.imageData(for: pages[7])
        XCTAssertEqual(data, probe.data)
        XCTAssertEqual(probe.state.withLock { $0.primaryReads }, [7])
    }

    func testFirstDisplaySpoolAdoptsConfiguredLimitAndKeepsPrefix() async throws {
        let started = expectation(description: "初表示スプールの後半で停止")
        let release = DispatchSemaphore(value: 0)
        let once = OSAllocatedUnfairLock(initialState: false)
        defer { release.signal() }
        let probe = SpoolEngineProbe(beforeSpoolRead: { id in
            if id == 1, once.withLock({ if $0 { return false }; $0 = true; return true }) {
                started.fulfill(); _ = release.wait(timeout: .now() + 10)
            }
        })
        let source = try Self.spoolSource(groups: Array(repeating: 0, count: 8), probe: probe)
        await source.configureSpooling(sizeLimit: Int64(probe.data.count * 3))
        await source.applyMediaProfile(MediaProfile(mediaClass: .network, spoolOverride: true))
        let pages = try await source.entries()
        let display = Task.detached(priority: .userInitiated) {
            await PageRequestIntent.$isDisplay.withValue(true) { await source.imageData(for: pages[0]) }
        }
        await fulfillment(of: [started], timeout: 3)
        let data = await display.value
        XCTAssertEqual(data, probe.data)
        let directory = await source.spoolDirectoryForTesting
        let limit = Int64(probe.data.count * 3)
        await source.beginBackgroundPreparation(spoolSizeLimit: limit)
        release.signal()
        await source.waitForSpoolCompletion()
        let stats = await source.spoolStats()
        let finalDirectory = await source.spoolDirectoryForTesting
        XCTAssertEqual(stats.spooled, 3)
        XCTAssertEqual(stats.bytes, limit)
        XCTAssertEqual(finalDirectory, directory)
        XCTAssertEqual(probe.state.withLock { $0.spoolReads.filter { $0 == 0 } }, [0])
        XCTAssertEqual(probe.state.withLock { $0.spoolPriorities.last }, .userInitiated)
    }

    func testRunningSpoolAdoptsLargerLimitAndKeepsPrefix() async throws {
        let started = expectation(description: "小さい上限の途中で停止")
        let release = DispatchSemaphore(value: 0)
        let once = OSAllocatedUnfairLock(initialState: false)
        defer { release.signal() }
        let probe = SpoolEngineProbe(beforeSpoolRead: { id in
            if id == 1, once.withLock({ if $0 { return false }; $0 = true; return true }) {
                started.fulfill(); _ = release.wait(timeout: .now() + 10)
            }
        })
        let source = try Self.spoolSource(groups: Array(repeating: 0, count: 8), probe: probe)
        _ = try await source.entries()
        await source.beginSpooling(sizeLimit: Int64(probe.data.count * 2))
        await fulfillment(of: [started], timeout: 3)
        let directory = await source.spoolDirectoryForTesting
        let limit = Int64(probe.data.count * 4)
        await source.beginBackgroundPreparation(spoolSizeLimit: limit)
        release.signal()
        await source.waitForSpoolCompletion()
        let stats = await source.spoolStats()
        let finalDirectory = await source.spoolDirectoryForTesting
        XCTAssertEqual(stats.spooled, 4)
        XCTAssertEqual(stats.bytes, limit)
        XCTAssertEqual(finalDirectory, directory)
        XCTAssertEqual(probe.state.withLock { $0.spoolReads }, [0, 1, 2, 3])
        XCTAssertEqual(probe.state.withLock { $0.reopenCalls }, 1)
    }

    func testPausedSpoolResumesInSameDirectoryWithoutRewriting() async throws {
        let probe = SpoolEngineProbe()
        let source = try Self.spoolSource(groups: Array(repeating: 0, count: 8), probe: probe)
        await source.beginSpooling(sizeLimit: Int64(probe.data.count * 3))
        await source.waitForSpoolCompletion()
        let directory = await source.spoolDirectoryForTesting
        await source.beginSpooling(sizeLimit: Int64(probe.data.count * 8))
        await source.waitForSpoolCompletion()
        let finalDirectory = await source.spoolDirectoryForTesting
        let stats = await source.spoolStats()
        XCTAssertEqual(finalDirectory, directory)
        XCTAssertEqual(stats.spooled, 8)
        XCTAssertFalse(stats.paused)
        XCTAssertEqual(probe.state.withLock { $0.spoolReads }, Array(Int32(0)..<8))
    }

    func testDiscardSpoolRemovesFilesAndRestoresSerialMode() async throws {
        let probe = SpoolEngineProbe()
        let source = try Self.spoolSource(groups: [0, 0, 0], probe: probe)
        let pages = try await source.entries()
        await source.beginSpooling(sizeLimit: 1 << 30)
        await source.waitForSpoolCompletion()
        let value = await source.spoolDirectoryForTesting
        let directory = try XCTUnwrap(value)
        await source.discardSpool()
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
        let stats = await source.spoolStats()
        XCTAssertEqual(stats.spooled, 0)
        let parallel = await source.currentlySupportsParallelPageLoads()
        XCTAssertFalse(parallel)
        let data = await source.imageData(for: pages[2])
        XCTAssertEqual(data, probe.data)
    }

    func testInteractiveSpoolIsNotBlockedByBackgroundSpools() async throws {
        let gate = ArchiveSource.backgroundSpoolGate
        let limit = ProcessInfo.processInfo.physicalMemory < 12 << 30 ? 1 : 2
        var held = 0
        defer {
            let remaining = held
            Task { for _ in 0..<remaining { await gate.release() } }
        }
        for _ in 0..<limit {
            guard await gate.acquire(interactive: false) else { return XCTFail("枠の確保失敗") }
            held += 1
        }
        let started = expectation(description: "対話スプール開始")
        let probe = SpoolEngineProbe(beforeSpoolRead: { index in if index == 0 { started.fulfill() } })
        let source = try Self.spoolSource(groups: [0, 0], probe: probe)
        await source.beginSpooling(sizeLimit: 1 << 30, interactive: true)
        await fulfillment(of: [started], timeout: 3)
        await source.waitForSpoolCompletion()
        while held > 0 { held -= 1; await gate.release() }
        XCTAssertEqual(probe.state.withLock { $0.spoolReads }, [0, 1])
    }

    func testCancelledGateWaiterReleasesImmediately() async throws {
        let gate = ArchiveSource.backgroundSpoolGate
        let limit = ProcessInfo.processInfo.physicalMemory < 12 << 30 ? 1 : 2
        var held = 0
        defer {
            let remaining = held
            Task { for _ in 0..<remaining { await gate.release() } }
        }
        for _ in 0..<limit {
            guard await gate.acquire(interactive: false) else { return XCTFail("枠の確保失敗") }
            held += 1
        }
        let probe = SpoolEngineProbe()
        let source = try Self.spoolSource(groups: [0, 0], probe: probe)
        await source.beginSpooling(sizeLimit: 1 << 30, interactive: false)
        while await gate.debugCounts().queued == 0 { await Task.yield() }
        await source.pauseSpooling()
        // 枠が埋まったままでも取消し完了まで進めること。
        let stopped = expectation(description: "ゲート待機中の取消し完了")
        let completion = Task { await source.waitForSpoolCompletion(); stopped.fulfill() }
        await fulfillment(of: [stopped], timeout: 3)
        await source.waitForSpoolCompletion()
        let counts = await gate.debugCounts()
        XCTAssertEqual(counts.active, limit)
        XCTAssertEqual(counts.queued, 0)
        while held > 0 { held -= 1; await gate.release() }
        await completion.value
        XCTAssertEqual(probe.state.withLock { $0.spoolReads }, [])
        XCTAssertEqual(probe.state.withLock { $0.reopenCalls }, 0)
    }

    func testDisplayPromotesBackgroundGateSpoolBeforeJoining() async throws {
        let gate = ArchiveSource.backgroundSpoolGate
        let limit = ProcessInfo.processInfo.physicalMemory < 12 << 30 ? 1 : 2
        var held = 0
        defer {
            let remaining = held
            Task { for _ in 0..<remaining { await gate.release() } }
        }
        for _ in 0..<limit {
            guard await gate.acquire(interactive: false) else { return XCTFail("枠の確保失敗") }
            held += 1
        }
        let started = expectation(description: "対話枠へ切り替えて展開")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let probe = SpoolEngineProbe(beforeSpoolRead: { id in
            if id == 0 { started.fulfill(); _ = release.wait(timeout: .now() + 10) }
        })
        let source = try Self.spoolSource(groups: [0, 0], probe: probe)
        await source.configureSpooling(sizeLimit: 1 << 30)
        await source.applyMediaProfile(MediaProfile(mediaClass: .network, spoolOverride: true))
        let pages = try await source.entries()
        await source.beginSpooling(sizeLimit: 1 << 30, interactive: false)
        while await gate.debugCounts().queued == 0 { await Task.yield() }
        let display = Task(priority: .userInitiated) {
            await PageRequestIntent.$isDisplay.withValue(true) { await source.imageData(for: pages[1]) }
        }
        await fulfillment(of: [started], timeout: 3)
        let background = await gate.debugCounts()
        XCTAssertEqual(background.active, limit)
        XCTAssertEqual(background.queued, 0)
        let interactive = await ArchiveSource.interactiveSpoolGate.debugCounts()
        XCTAssertEqual(interactive.active, 1)
        await Self.waitForWaiters(1, source: source)
        XCTAssertEqual(probe.state.withLock { $0.primaryReads }, [])
        release.signal()
        let data = await display.value
        XCTAssertEqual(data, probe.data)
        await source.waitForSpoolCompletion()
        while held > 0 { held -= 1; await gate.release() }
    }

    func testPromotionMovesExistingBackgroundWaitersToInteractiveSpool() async throws {
        let started = expectation(description: "背景展開の途中を停止")
        let release = DispatchSemaphore(value: 0)
        let once = OSAllocatedUnfairLock(initialState: false)
        defer { release.signal() }
        let probe = SpoolEngineProbe(beforeSpoolRead: { id in
            if id == 1, once.withLock({ if $0 { return false }; $0 = true; return true }) {
                started.fulfill(); _ = release.wait(timeout: .now() + 10)
            }
        })
        let source = try Self.spoolSource(groups: [0, 0, 0], probe: probe)
        await source.configureSpooling(sizeLimit: 1 << 30)
        await source.applyMediaProfile(MediaProfile(mediaClass: .network, spoolOverride: true))
        let pages = try await source.entries()
        await source.beginSpooling(sizeLimit: 1 << 30, interactive: false)
        await fulfillment(of: [started], timeout: 3)
        let prefetch = Task(priority: .utility) { await source.imageData(for: pages[2]) }
        await Self.waitForWaiters(1, source: source)
        let display = Task(priority: .userInitiated) {
            await PageRequestIntent.$isDisplay.withValue(true) { await source.imageData(for: pages[2]) }
        }
        await Self.waitForWaiters(2, source: source)
        XCTAssertEqual(probe.state.withLock { $0.primaryReads }, [])
        release.signal()
        let prefetched = await prefetch.value
        let displayed = await display.value
        XCTAssertEqual(prefetched, probe.data)
        XCTAssertEqual(displayed, probe.data)
        await source.waitForSpoolCompletion()
        XCTAssertEqual(probe.state.withLock { $0.primaryReads }, [])
        XCTAssertEqual(probe.state.withLock { $0.spoolPriorities.last }, .userInitiated)
    }

    func testSpoolWriteFailureResumesWaitersAndKeepsPrimaryState() async throws {
        let started = expectation(description: "書き込み前を停止")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let probe = SpoolEngineProbe(beforeSpoolRead: { index in
            if index == 0 { started.fulfill(); _ = release.wait(timeout: .now() + 10) }
        })
        let source = try Self.spoolSource(groups: [0, 0], probe: probe)
        let pages = try await source.entries()
        await source.beginSpooling(sizeLimit: 1 << 30)
        await fulfillment(of: [started], timeout: 3)
        let value = await source.spoolDirectoryForTesting
        let directory = try XCTUnwrap(value)
        try FileManager.default.createDirectory(at: directory.appendingPathComponent("0"), withIntermediateDirectories: false)
        let waiter = Task { await source.imageData(for: pages[1]) }
        await Self.waitForWaiters(1, source: source)
        release.signal()
        let data = await waiter.value
        XCTAssertEqual(data, probe.data)
        await source.waitForSpoolCompletion()
        let stats = await source.spoolStats()
        XCTAssertTrue(stats.paused)
        XCTAssertEqual(stats.bytes, 0)
        XCTAssertEqual(probe.state.withLock { $0.primaryDiscards }, 0)
    }

    func testUnknownSizePrefixDoesNotWriteBeyondBudget() async throws {
        let probe = SpoolEngineProbe(declaredSizes: [nil, nil, nil])
        let source = try Self.spoolSource(groups: [0, 0, 0], probe: probe)
        // 未申告サイズの開始下限は 64 MiB。実サイズが上限を超えた時点で書かずに止める。
        var data = TestFixtures.pngData(width: 4, height: 6)
        data.append(Data(count: 33 << 20))
        let largeProbe = SpoolEngineProbe(data: data, declaredSizes: [nil, nil, nil])
        let large = try Self.spoolSource(groups: [0, 0, 0], probe: largeProbe)
        await large.beginSpooling(sizeLimit: 64 << 20)
        await large.waitForSpoolCompletion()
        let stats = await large.spoolStats()
        XCTAssertTrue(stats.paused)
        XCTAssertEqual(stats.spooled, 1)
        XCTAssertLessThanOrEqual(stats.bytes, 64 << 20)
        let directory = await large.spoolDirectoryForTesting
        let files = try FileManager.default.contentsOfDirectory(at: XCTUnwrap(directory), includingPropertiesForKeys: nil)
        XCTAssertEqual(files.count, 1)
        // 未開始なら申告需要は不明のまま返す。
        let demand = await source.spoolDemandBytes()
        XCTAssertNil(demand)
    }

    func testCollectionDemandIsCachedAndTracksStoredUnknownSizes() async throws {
        let known = SpoolEngineProbe(declaredSizes: [8, 16, 24])
        let knownSource = try Self.spoolSource(groups: [0, 0, 0], probe: known)
        let declared = await knownSource.totalSpoolDemand()
        XCTAssertEqual(declared, 48)
        let initialLookups = known.state.withLock { $0.sizeLookups }
        XCTAssertGreaterThanOrEqual(initialLookups, 3)
        for _ in 0..<20 { _ = await knownSource.totalSpoolDemand() }
        XCTAssertEqual(known.state.withLock { $0.sizeLookups }, initialLookups)

        let probe = SpoolEngineProbe(declaredSizes: [nil, 8, 8])
        let source = try Self.spoolSource(groups: [0, 0, 0], probe: probe)
        let unknown = await source.totalSpoolDemand()
        XCTAssertNil(unknown)
        let lookups = probe.state.withLock { $0.sizeLookups }
        for _ in 0..<20 { _ = await source.totalSpoolDemand() }
        XCTAssertEqual(probe.state.withLock { $0.sizeLookups }, lookups)
        await source.beginSpooling(sizeLimit: 64 << 20)
        await source.waitForSpoolCompletion()
        let actual = await source.totalSpoolDemand()
        XCTAssertEqual(actual, Int64(probe.data.count * 3))
        let completeLookups = probe.state.withLock { $0.sizeLookups }
        for _ in 0..<20 { _ = await source.totalSpoolDemand() }
        XCTAssertEqual(probe.state.withLock { $0.sizeLookups }, completeLookups)
        await source.discardSpool()
        let discarded = await source.totalSpoolDemand()
        XCTAssertNil(discarded)
    }

    func testTinyBudgetDoesNotStartPrefixSpool() async throws {
        for sizes: [Int64?] in [[1024, 1024], [nil, nil]] {
            let probe = SpoolEngineProbe(declaredSizes: sizes)
            let source = try Self.spoolSource(groups: [0, 0], probe: probe)
            await source.beginSpooling(sizeLimit: 512)
            let stats = await source.spoolStats()
            let directory = await source.spoolDirectoryForTesting
            XCTAssertFalse(stats.active)
            XCTAssertFalse(stats.paused)
            XCTAssertNil(directory)
            XCTAssertEqual(probe.state.withLock { $0.reopenCalls }, 0)
        }
    }

    func testSpoolWaiterCancellationRacesCompletionAndPause() async throws {
        let waiters = ArchiveSpoolWaiters()
        let resumed = expectation(description: "競争した全待ち手を一度ずつ再開")
        resumed.expectedFulfillmentCount = 128
        let tasks = (0..<128).map { _ in
            Task {
                do { _ = try await waiters.wait(for: 42) }
                catch { XCTAssertTrue(error is CancellationError) }
                resumed.fulfill()
            }
        }
        while waiters.count < 128 { await Task.yield() }
        await withTaskGroup(of: Void.self) { group in
            group.addTask { waiters.resume(42, data: Data([1])) }
            group.addTask { waiters.resume() }
            for task in tasks.prefix(64) { group.addTask { task.cancel() } }
        }
        await fulfillment(of: [resumed], timeout: 3)
        for task in tasks { await task.value }
        XCTAssertEqual(waiters.count, 0)
        let cancelled = Task { try await waiters.wait(for: 43) }
        cancelled.cancel()
        do { _ = try await cancelled.value; XCTFail("登録前の取消し") }
        catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertEqual(waiters.count, 0)
    }

    func testCancelledSpoolWaiterDoesNotReadPrimaryOrLeak() async throws {
        let started = expectation(description: "先頭停止")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let probe = SpoolEngineProbe(beforeSpoolRead: { index in
            if index == 0 { started.fulfill(); _ = release.wait(timeout: .now() + 10) }
        })
        let source = try Self.spoolSource(groups: [0, 0], probe: probe)
        let pages = try await source.entries()
        await source.beginSpooling(sizeLimit: 1 << 30)
        await fulfillment(of: [started], timeout: 3)
        let image = Task { try await source.image(for: pages[1], maxPixelSize: nil) }
        await Self.waitForWaiters(1, source: source)
        image.cancel()
        do { _ = try await image.value; XCTFail("取消し") } catch { XCTAssertTrue(error is CancellationError) }
        let count = await source.spoolWaiterCount
        XCTAssertEqual(count, 0)
        XCTAssertEqual(probe.state.withLock { $0.primaryReads }, [])
        release.signal()
        await source.waitForSpoolCompletion()
    }

    func testSerialSpoolFallsBackWhenReopeningFails() async throws {
        let probe = SpoolEngineProbe(canReopen: false)
        let source = try Self.spoolSource(groups: [0, 0, 0, 0], probe: probe)
        let pages = try await source.entries()
        await source.beginSpooling(sizeLimit: 1 << 30)
        await source.waitForSpoolCompletion()
        let state = probe.state.withLock { $0 }
        XCTAssertEqual(state.reopenCalls, 1)
        XCTAssertEqual(state.primaryReads, [0, 1, 2, 3])
        XCTAssertEqual(state.spoolReads, [])
        XCTAssertEqual(state.liveSpoolEngines, 0)
        let stats = await source.spoolStats()
        XCTAssertEqual(stats.spooled, 4)
        XCTAssertFalse(stats.active)
        let data = await source.imageData(for: pages[3])
        XCTAssertEqual(data, probe.data)
        XCTAssertEqual(probe.state.withLock { $0.primaryReads }, [0, 1, 2, 3],
                       "完了後はスプール済みのファイルを読む")
    }

    func testParallelSpoolModesDoNotReopenEngine() async throws {
        for groups: [Int32] in [[-1, -1, -1, -1], [0, 0, 1, 1]] {
            let probe = SpoolEngineProbe()
            let source = try Self.spoolSource(groups: groups, probe: probe)
            let mode = await source.parallelGranularityForTesting
            XCTAssertEqual(mode, groups[0] == -1 ? "perEntry" : "byGroup")
            await source.beginSpooling(sizeLimit: 1 << 30)
            await source.waitForSpoolCompletion()
            let state = probe.state.withLock { $0 }
            XCTAssertEqual(state.reopenCalls, 0)
            XCTAssertEqual(state.primaryReads, [0, 1, 2, 3])
            XCTAssertEqual(state.spoolReads, [])
            let count = await source.spooledEntryCount
            XCTAssertEqual(count, 4)
        }
    }

    /// 主展開のスプールは、封印と書き込みの間 actor を占有しない(設計書 §5、cooViewer-b4xr.9)。
    /// 書き込み中のページは読み終えたデータで応え、低速媒体や solid の先頭から読み直さない。
    func testPrimarySpoolWriteLeavesActorResponsiveAndServesThePageBeingWritten() async throws {
        let modes: [(String, [Int32])] = [("perEntry", [-1, -1]), ("byGroup", [0, 0, 1, 1]), ("serial", [0, 0])]
        for (mode, groups) in modes {
            let probe = SpoolEngineProbe(canReopen: false)
            let source = try Self.spoolSource(groups: groups, probe: probe)
            let granularity = await source.parallelGranularityForTesting
            XCTAssertEqual(granularity, mode)
            let pages = try await source.entries()
            let writing = expectation(description: "最初の書き込みの直前で止める: \(mode)")
            let answered = expectation(description: "書き込み中も actor が応える: \(mode)")
            let served = expectation(description: "書き込み中のページを返す: \(mode)")
            let release = DispatchSemaphore(value: 0)
            defer { release.signal() }
            let first = OSAllocatedUnfairLock(initialState: true)
            await ArchiveSpoolWorker.$testingBeforeStore.withValue({
                guard first.withLock({ isFirst in let was = isFirst; isFirst = false; return was }) else { return }
                writing.fulfill()
                _ = release.wait(timeout: .now() + 10)
            }) { _ = await source.beginSpooling(sizeLimit: 1 << 30) }
            await fulfillment(of: [writing], timeout: 3)
            let stats = Task {
                let stats = await source.spoolStats()
                answered.fulfill()
                return stats
            }
            let page = Task {
                let data = await source.imageData(for: pages[0])
                served.fulfill()
                return data
            }
            await fulfillment(of: [answered, served], timeout: 3)
            XCTAssertEqual(probe.state.withLock { $0.primaryReads }, [0], "書き込み中のページを読み直さない: \(mode)")
            release.signal()
            let during = await stats.value
            XCTAssertEqual(during.spooled, 0, mode)
            XCTAssertTrue(during.active, mode)
            let data = await page.value
            XCTAssertEqual(data, probe.data, mode)
            await source.waitForSpoolCompletion()
            let final = await source.spoolStats()
            XCTAssertEqual(final.spooled, groups.count, mode)
            XCTAssertEqual(probe.state.withLock { $0.primaryReads }, groups.indices.map { Int32($0) }, mode)
        }
    }

    /// 書き込み中に破棄した結果は台帳にもメモリにも残さない。
    func testDiscardDuringPrimarySpoolWriteDropsThePage() async throws {
        let probe = SpoolEngineProbe()
        let source = try Self.spoolSource(groups: [-1, -1], probe: probe)
        let pages = try await source.entries()
        let writing = expectation(description: "最初の書き込みの直前で止める")
        writing.assertForOverFulfill = false
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        await ArchiveSpoolWorker.$testingBeforeStore.withValue({
            writing.fulfill()
            _ = release.wait(timeout: .now() + 10)
        }) { _ = await source.beginSpooling(sizeLimit: 1 << 30) }
        await fulfillment(of: [writing], timeout: 3)
        let assigned = await source.spoolDirectoryForTesting
        let directory = try XCTUnwrap(assigned)
        let discard = Task { await source.discardSpool() }
        let deadline = ContinuousClock.now + .seconds(3)
        while await source.spoolDirectoryForTesting != nil, ContinuousClock.now < deadline { await Task.yield() }
        let detached = await source.spoolDirectoryForTesting
        XCTAssertNil(detached, "書き込みを待たずに破棄を受け付ける")
        release.signal()
        await discard.value
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
        let stats = await source.spoolStats()
        XCTAssertEqual(stats, .init(spooled: 0, total: 2, bytes: 0, active: false, paused: false))
        let data = await source.imageData(for: pages[0])
        XCTAssertEqual(data, probe.data)
        XCTAssertEqual(probe.state.withLock { $0.primaryReads }, [0, 0], "破棄した本の控えを返さない")
    }

    /// 書き終えた後の一時停止は、そのページを台帳に残してメモリの控えだけを手放す(設計書 §5、cooViewer-b4xr.9)。
    func testPauseAfterPrimarySpoolWriteKeepsTheFileAndDropsTheMemoryCopy() async throws {
        let probe = SpoolEngineProbe()
        let source = try Self.spoolSource(groups: [-1, -1], probe: probe)
        let pages = try await source.entries()
        let writing = expectation(description: "最初の書き込みの直前で止める")
        writing.assertForOverFulfill = false
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        await ArchiveSpoolWorker.$testingBeforeStore.withValue({
            writing.fulfill()
            _ = release.wait(timeout: .now() + 10)
        }) { _ = await source.beginSpooling(sizeLimit: 1 << 30) }
        await fulfillment(of: [writing], timeout: 3)
        let assigned = await source.spoolDirectoryForTesting
        let file = try XCTUnwrap(assigned).appendingPathComponent("0")
        let written = await source.pauseOnceWritten(file, resuming: release)
        XCTAssertTrue(written)
        await source.waitForSpoolCompletion()
        let stats = await source.spoolStats()
        XCTAssertEqual(stats, .init(spooled: 1, total: 2, bytes: Int64(probe.data.count), active: false, paused: true))
        XCTAssertEqual(source.reservedSpoolBytes, Int64(probe.data.count))
        // ファイルだけを差し替え、控えではなく保存済みのファイルから返ることを見る。
        let replaced = Data("保存済み".utf8)
        try replaced.write(to: file)
        let data = await source.imageData(for: pages[0])
        XCTAssertEqual(data, replaced)
        XCTAssertEqual(probe.state.withLock { $0.primaryReads }, [0])
    }

    /// 書き込みに失敗したページは、台帳・メモリの控え・共有予算のどれにも残さない。
    func testFailedPrimarySpoolWriteLeavesNoRecordAndReturnsItsBudget() async throws {
        let probe = SpoolEngineProbe()
        let pool = NestedArchiveSpoolPool()
        pool.configure(limit: 1 << 20)
        let source = try Self.spoolSource(groups: [-1, -1], probe: probe, pool: pool)
        let pages = try await source.entries()
        let writing = expectation(description: "最初の書き込みの直前で止める")
        writing.assertForOverFulfill = false
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        await ArchiveSpoolWorker.$testingBeforeStore.withValue({
            writing.fulfill()
            _ = release.wait(timeout: .now() + 10)
        }) { _ = await source.beginSpooling(sizeLimit: 1 << 30) }
        await fulfillment(of: [writing], timeout: 3)
        let assigned = await source.spoolDirectoryForTesting
        // 書き込み先を消し、atomic write を必ず失敗させる。
        try FileManager.default.removeItem(at: XCTUnwrap(assigned))
        release.signal()
        await source.waitForSpoolCompletion()
        let stats = await source.spoolStats()
        XCTAssertEqual(stats, .init(spooled: 0, total: 2, bytes: 0, active: false, paused: true))
        XCTAssertEqual(source.reservedSpoolBytes, 0)
        XCTAssertEqual(pool.available, 1 << 20)
        let data = await source.imageData(for: pages[0])
        XCTAssertEqual(data, probe.data)
        XCTAssertEqual(probe.state.withLock { $0.primaryReads }, [0, 0], "控えが残っていれば読み直さない")
    }

    func testAbandoningAssemblyCancelsSpoolAndReleasesEngine() async throws {
        let started = expectation(description: "取消し前のスプールを開始")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let probe = SpoolEngineProbe(beforeSpoolRead: { index in
            if index == 0 {
                started.fulfill()
                XCTAssertEqual(release.wait(timeout: .now() + 10), .success)
            }
        })
        let source = try Self.spoolSource(groups: [0, 0, 0, 0], probe: probe)
        await source.beginSpooling(sizeLimit: 1 << 30)
        await fulfillment(of: [started], timeout: 3)
        XCTAssertEqual(probe.state.withLock { $0.liveSpoolEngines }, 1)
        source.abandonAssembly()
        release.signal()
        await source.waitForSpoolCompletion()
        let state = probe.state.withLock { $0 }
        XCTAssertEqual(state.spoolReads, [0], "放棄後は次のエントリへ進まない")
        XCTAssertEqual(state.primaryReads, [])
        XCTAssertEqual(state.liveSpoolEngines, 0)
        let stats = await source.spoolStats()
        XCTAssertFalse(stats.active)
        await source.beginSpooling(sizeLimit: 1 << 30)
        XCTAssertEqual(probe.state.withLock { $0.reopenCalls }, 1, "放棄したソースは再開しない")
    }

    func testSourceDeinitReleasesSpoolEngine() async throws {
        let started = expectation(description: "解放前のスプールを開始")
        let released = expectation(description: "ソースとともに専用復号器を解放")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let probe = SpoolEngineProbe(onRelease: { released.fulfill() }) { index in
            if index == 1 {
                started.fulfill()
                XCTAssertEqual(release.wait(timeout: .now() + 10), .success)
            }
        }
        var source: ArchiveSource? = try Self.spoolSource(groups: [0, 0, 0, 0], probe: probe)
        await source?.beginSpooling(sizeLimit: 1 << 30)
        await fulfillment(of: [started], timeout: 3)
        let spool = await source?.spoolDirectoryForTesting
        let directory = try XCTUnwrap(spool)
        weak let weakSource = source
        source = nil
        XCTAssertNil(weakSource)
        // 一つ目は保存済み、二つ目はまだ復号器の中。deinit の非同期削除に実行機会を与える。
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertTrue(FileManager.default.fileExists(atPath: directory.appendingPathComponent("0").path))
        release.signal()
        await fulfillment(of: [released], timeout: 3)
        XCTAssertNil(weakSource)
        XCTAssertEqual(probe.state.withLock { $0.liveSpoolEngines }, 0)
        let deadline = ContinuousClock.now + .seconds(3)
        while FileManager.default.fileExists(atPath: directory.path), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
    }

    private static func spoolSource(groups: [Int32], probe: SpoolEngineProbe, sensitive: Bool = false,
                                    pool: NestedArchiveSpoolPool? = nil) throws -> ArchiveSource {
        let factory = ArchiveEngineFactory(
            openFile: { _, _ in SpoolTestArchiveEngine(groups: groups, probe: probe) },
            openData: { _, _ in SpoolTestArchiveEngine(groups: groups, probe: probe) })
        return try ArchiveSource(data: Data([0]), name: "spool.7z", nestingDepth: 0,
                                 unlocker: NestedUnlocker(), persistenceKey: .file(path: "/spool.7z"),
                                 sensitive: sensitive, engineFactory: factory, nestedSpoolPool: pool)
    }

    func testNeverPolicyFirstDisplayCreatesNoSpoolDirectories() async throws {
        let probe = SpoolEngineProbe()
        let source = try Self.spoolSource(groups: [0, 0, 0], probe: probe)
        await source.configureSpooling(sizeLimit: 1 << 30)
        await source.applyMediaProfile(MediaProfile(mediaClass: .network, spoolOverride: false))
        let pages = try await source.entries()
        let data = await PageRequestIntent.$isDisplay.withValue(true) { await source.imageData(for: pages[0]) }
        XCTAssertEqual(data, probe.data)
        let directory = await source.spoolDirectoryForTesting
        XCTAssertNil(directory)
        XCTAssertEqual(probe.state.withLock { $0.reopenCalls }, 0)
        XCTAssertEqual(probe.state.withLock { $0.primaryReads }, [0])
    }

    func testUnresolvedSettingsOrProfileCannotDemandStart() async throws {
        for profileOnly in [false, true] {
            let probe = SpoolEngineProbe()
            let source = try Self.spoolSource(groups: [0, 0], probe: probe)
            if profileOnly { await source.applyMediaProfile(.unknown) }
            else { await source.configureSpooling(sizeLimit: 1 << 30) }
            let pages = try await source.entries()
            _ = await PageRequestIntent.$isDisplay.withValue(true) { await source.imageData(for: pages[0]) }
            let directory = await source.spoolDirectoryForTesting
            XCTAssertNil(directory)
            XCTAssertEqual(probe.state.withLock { $0.reopenCalls }, 0)
        }
    }

    func testConfiguredLimitCapsFirstDisplaySpoolBelowDefault() async throws {
        let probe = SpoolEngineProbe()
        let source = try Self.spoolSource(groups: [0, 0, 0, 0], probe: probe)
        let limit = Int64(probe.data.count * 2)
        XCTAssertLessThan(limit, ArchiveSource.defaultSpoolSizeLimit)
        await source.configureSpooling(sizeLimit: limit)
        await source.applyMediaProfile(MediaProfile(mediaClass: .network, spoolOverride: true))
        let pages = try await source.entries()
        _ = await PageRequestIntent.$isDisplay.withValue(true) { await source.imageData(for: pages[0]) }
        await source.waitForSpoolCompletion()
        let stats = await source.spoolStats()
        XCTAssertEqual(stats.bytes, limit)
        XCTAssertEqual(stats.spooled, 2)
        XCTAssertEqual(probe.state.withLock { $0.spoolReads }, [0, 1])
        XCTAssertEqual(probe.state.withLock { $0.primaryReads }, [])
    }

    func testProfileChangeToNeverPausesRunningSpool() async throws {
        let started = expectation(description: "方針変更中の展開")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let probe = SpoolEngineProbe(beforeSpoolRead: { id in
            if id == 1 { started.fulfill(); _ = release.wait(timeout: .now() + 10) }
        })
        let source = try Self.spoolSource(groups: [0, 0, 0, 0], probe: probe)
        let pages = try await source.entries()
        await source.beginSpooling(sizeLimit: 1 << 30)
        await fulfillment(of: [started], timeout: 3)
        let waiter = Task { await source.imageData(for: pages[3]) }
        await Self.waitForWaiters(1, source: source)
        await source.applyMediaProfile(MediaProfile(mediaClass: .network, spoolOverride: false))
        let data = await waiter.value
        XCTAssertEqual(data, probe.data)
        let stats = await source.spoolStats()
        XCTAssertTrue(stats.paused)
        let count = await source.spoolWaiterCount
        XCTAssertEqual(count, 0)
        release.signal()
        await source.waitForSpoolCompletion()
        XCTAssertEqual(probe.state.withLock { $0.spoolReads }, [0, 1])
    }

    func testLimitRaisedBetweenBudgetStopAndFinishContinuesWithoutReopening() async throws {
        let stopped = expectation(description: "予算停止で走査を抜けた")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let probe = SpoolEngineProbe()
        let source = try Self.spoolSource(groups: [0, 0, 0, 0], probe: probe)
        let gate = SourceReadGate(limit: 1)
        let park: @Sendable () -> Void = {
            stopped.fulfill()
            _ = release.wait(timeout: .now() + 10)
        }
        let hook: @Sendable () async -> Void = { park() }
        let started = await ArchiveSource.$testingInteractiveSpoolGate.withValue(gate) {
            await ArchiveSource.$testingAfterSpoolBudgetStop.withValue(hook) {
                await source.beginSpooling(sizeLimit: Int64(probe.data.count * 2))
            }
        }
        XCTAssertTrue(started)
        await fulfillment(of: [stopped], timeout: 3)
        // 走査を抜けた後・終了処理の前に上限を上げる(その場の反映で再開はしない)
        let raised = await source.beginSpooling(sizeLimit: 1 << 30)
        XCTAssertTrue(raised)
        release.signal()
        await source.waitForSpoolCompletion()
        let stats = await source.spoolStats()
        XCTAssertEqual(stats.spooled, 4, "引き上げた上限で同じ走査が続く")
        XCTAssertFalse(stats.paused)
        XCTAssertEqual(probe.state.withLock { $0.spoolReads }, [0, 1, 2, 3])
        XCTAssertEqual(probe.state.withLock { $0.reopenCalls }, 1)
        XCTAssertEqual(probe.state.withLock { $0.primaryReads }, [])
        let counts = await gate.debugCounts()
        XCTAssertEqual(counts.active, 0)
    }

    func testRunningSpoolSmallerLimitStopsAtCurrentEntryWithoutReopening() async throws {
        let started = expectation(description: "三枚目を展開中")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let probe = SpoolEngineProbe(beforeSpoolRead: { id in
            if id == 2 { started.fulfill(); _ = release.wait(timeout: .now() + 10) }
        })
        let source = try Self.spoolSource(groups: Array(repeating: 0, count: 6), probe: probe)
        await source.beginSpooling(sizeLimit: 1 << 30)
        await fulfillment(of: [started], timeout: 3)
        let directory = await source.spoolDirectoryForTesting
        await source.configureSpooling(sizeLimit: Int64(probe.data.count))
        release.signal()
        await source.waitForSpoolCompletion()
        let stats = await source.spoolStats()
        XCTAssertTrue(stats.paused)
        XCTAssertEqual(stats.spooled, 3, "進行中の一枚を終えて境界で止める")
        XCTAssertEqual(probe.state.withLock { $0.spoolReads }, [0, 1, 2])
        XCTAssertEqual(probe.state.withLock { $0.reopenCalls }, 1)
        let finalDirectory = await source.spoolDirectoryForTesting
        XCTAssertEqual(finalDirectory, directory)
    }

    func testWaitForSpoolCompletionWaitsForGateReleaseAfterFinishedState() async throws {
        for iteration in 0..<16 {
            let reading = expectation(description: "スプール開始 \(iteration)")
            let gateHeld = expectation(description: "ゲートの解放を保留 \(iteration)")
            let waitStarted = expectation(description: "完了待ちを開始 \(iteration)")
            let returnedEarly = expectation(description: "枠の解放前に完了待ちが戻った \(iteration)")
            returnedEarly.isInverted = true
            let releaseRead = DispatchSemaphore(value: 0)
            let releaseGate = DispatchSemaphore(value: 0)
            defer { releaseRead.signal(); releaseGate.signal() }
            let mayComplete = OSAllocatedUnfairLock(initialState: false)
            let probe = SpoolEngineProbe(beforeSpoolRead: { id in
                if id == 0 {
                    reading.fulfill()
                    _ = releaseRead.wait(timeout: .now() + 10)
                }
            })
            let source = try ArchiveSourceTests.spoolSource(groups: [0, 0], probe: probe)
            let gate = SourceReadGate(limit: 1)
            let started = await ArchiveSource.$testingInteractiveSpoolGate.withValue(gate) {
                await source.beginSpooling(sizeLimit: 1 << 30)
            }
            XCTAssertTrue(started)
            await fulfillment(of: [reading], timeout: 3)
            let heldCounts = await gate.debugCounts()
            XCTAssertEqual(heldCounts.active, 1)
            let holder = Task { await gate.holdForSpoolCompletionTest(entered: gateHeld, release: releaseGate) }
            await fulfillment(of: [gateHeld], timeout: 3)
            releaseRead.signal()

            // 状態は枠を解放する前に .running を離れる。その隙間をゲート側で固定する。
            let deadline = ContinuousClock.now + .seconds(3)
            var stats = await source.spoolStats()
            while stats.active, ContinuousClock.now < deadline {
                await Task.yield()
                stats = await source.spoolStats()
            }
            XCTAssertFalse(stats.active)
            XCTAssertFalse(stats.paused)
            XCTAssertEqual(stats.spooled, 2)
            let waiter = Task {
                waitStarted.fulfill()
                await source.waitForSpoolCompletion()
                if !mayComplete.withLock({ $0 }) { returnedEarly.fulfill() }
            }
            await fulfillment(of: [waitStarted], timeout: 3)
            await fulfillment(of: [returnedEarly], timeout: 0.1)
            mayComplete.withLock { $0 = true }
            releaseGate.signal()
            await waiter.value
            let released = await holder.value
            XCTAssertTrue(released)
            let counts = await gate.debugCounts()
            XCTAssertEqual(counts.active, 0)
            XCTAssertEqual(counts.queued, 0)
        }
    }

    func testTwoBooksContendingForOneInteractiveSlotUsePrimaryForLoser() async throws {
        let gate = SourceReadGate(limit: 1)
        try await ArchiveSource.$testingInteractiveSpoolGate.withValue(gate) {
            let started = expectation(description: "一冊だけが枠を取得")
            let fallback = expectation(description: "競合した本は主側で表示")
            let release = DispatchSemaphore(value: 0)
            defer { release.signal() }
            let probes = (0..<2).map { _ in SpoolEngineProbe(beforeSpoolRead: { id in
                if id == 0 { started.fulfill(); _ = release.wait(timeout: .now() + 10) }
            }, beforePrimaryRead: { _ in fallback.fulfill() }) }
            let sources = try probes.map { try Self.spoolSource(groups: [0, 0], probe: $0) }
            var pages: [[PageEntry]] = []
            for source in sources {
                await source.configureSpooling(sizeLimit: 1 << 30)
                await source.applyMediaProfile(MediaProfile(mediaClass: .network, spoolOverride: true))
                pages.append(try await source.entries())
            }
            let tasks = sources.indices.map { index in
                let source = sources[index]
                let page = pages[index][1]
                return Task(priority: .userInitiated) {
                    let data = await PageRequestIntent.$isDisplay.withValue(true) { await source.imageData(for: page) }
                    return data
                }
            }
            await fulfillment(of: [started, fallback], timeout: 3)
            XCTAssertEqual(probes.reduce(0) { $0 + $1.state.withLock { $0.primaryReads.count } }, 1)
            let counts = await gate.debugCounts()
            XCTAssertEqual(counts.active, 1)
            XCTAssertEqual(counts.queued, 0)
            release.signal()
            for task in tasks {
                let data = await task.value
                XCTAssertNotNil(data)
            }
            for source in sources { await source.waitForSpoolCompletion() }
            let final = await gate.debugCounts()
            XCTAssertEqual(final.active, 0)
            XCTAssertEqual(final.queued, 0)
            XCTAssertEqual(probes.reduce(0) { $0 + $1.state.withLock { $0.reopenCalls } }, 1)
            for source in sources {
                let count = await source.spoolWaiterCount
                XCTAssertEqual(count, 0)
            }
        }
    }

    /// スプールを開始できない本の表示は対話枠に触れない(設計書 §5、cooViewer-b4xr.9)。一瞬でも枠を持つと、
    /// その間に枠を求めた別の本が取得に失敗して自分の背景走査を止める。枠の actor を止めておき、
    /// 触れれば戻れない状態で確かめる。
    func testDisplayThatCannotStartASpoolNeverTouchesInteractiveGate() async throws {
        let independent = try Self.spoolSource(groups: [-1, -1], probe: SpoolEngineProbe())
        await independent.applyMediaProfile(MediaProfile(mediaClass: .fastLocal))
        let empty = try Self.spoolSource(groups: [], probe: SpoolEngineProbe())
        await empty.applyMediaProfile(MediaProfile(mediaClass: .network, spoolOverride: true))
        let finished = try Self.spoolSource(groups: [0, 0], probe: SpoolEngineProbe())
        await finished.applyMediaProfile(MediaProfile(mediaClass: .network, spoolOverride: true))
        await ArchiveSource.$testingInteractiveSpoolGate.withValue(SourceReadGate(limit: 1)) {
            _ = await finished.beginSpooling(sizeLimit: 1 << 30)
        }
        await finished.waitForSpoolCompletion()
        XCTAssertTrue(finished.hasFinishedSpool)

        for (name, source) in [("高速ローカルの独立エントリ", independent), ("直下画像なし", empty), ("完了済み", finished)] {
            await source.configureSpooling(sizeLimit: 1 << 30)
            let gate = SourceReadGate(limit: 2)
            let held = expectation(description: "枠の actor を保留: \(name)")
            let returned = expectation(description: "枠を待たずに戻る: \(name)")
            let release = DispatchSemaphore(value: 0)
            defer { release.signal() }
            let holder = Task { await gate.holdForSpoolCompletionTest(entered: held, release: release) }
            await fulfillment(of: [held], timeout: 3)
            let display = Task {
                let started = await ArchiveSource.$testingInteractiveSpoolGate.withValue(gate) {
                    await source.beginSpoolingForDisplay(sizeLimit: 1 << 30)
                }
                returned.fulfill()
                return started
            }
            await fulfillment(of: [returned], timeout: 3)
            release.signal()
            let started = await display.value
            XCTAssertFalse(started, name)
            let released = await holder.value
            XCTAssertTrue(released, name)
        }
    }

    /// 開始を断った表示の上限も、方針が変わった後の最初の表示へ引き継ぐ。
    func testRejectedDisplaySpoolStillHandsOverItsLimit() async throws {
        let probe = SpoolEngineProbe()
        let source = try Self.spoolSource(groups: [0, 0, 0, 0], probe: probe)
        try await ArchiveSource.$testingInteractiveSpoolGate.withValue(SourceReadGate(limit: 1)) {
            await source.configureSpooling(sizeLimit: 1 << 30)
            await source.applyMediaProfile(MediaProfile(mediaClass: .network, spoolOverride: false))
            let pages = try await source.entries()
            let started = await source.beginSpoolingForDisplay(sizeLimit: Int64(probe.data.count * 2))
            XCTAssertFalse(started)
            await source.applyMediaProfile(MediaProfile(mediaClass: .network, spoolOverride: true))
            let data = await PageRequestIntent.$isDisplay.withValue(true) { await source.imageData(for: pages[0]) }
            XCTAssertEqual(data, probe.data)
            await source.waitForSpoolCompletion()
        }
        let stats = await source.spoolStats()
        XCTAssertTrue(stats.paused)
        XCTAssertEqual(stats.spooled, 2)
    }

    func testRunningSpoolLargerLimitRefreshesPreviousDiskCeiling() async throws {
        let started = expectation(description: "空き容量を再評価した三枚目で停止")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        var payload = TestFixtures.pngData(width: 4, height: 6)
        payload.append(Data(count: (32 << 20) - payload.count))
        let probe = SpoolEngineProbe(data: payload, beforeSpoolRead: { id in
            if id == 2 { started.fulfill(); _ = release.wait(timeout: .now() + 10) }
        })
        let source = try ArchiveSourceTests.spoolSource(groups: [0, 0, 0, 0], probe: probe)
        await source.beginSpooling(sizeLimit: 96 << 20)
        await fulfillment(of: [started], timeout: 3)
        await source.configureSpooling(sizeLimit: 128 << 20)
        release.signal()
        await source.waitForSpoolCompletion()
        let stats = await source.spoolStats()
        XCTAssertEqual(stats.spooled, 4)
        XCTAssertEqual(stats.bytes, 128 << 20)
        XCTAssertEqual(probe.state.withLock { $0.reopenCalls }, 1)
        XCTAssertEqual(probe.state.withLock { $0.spoolReads }, [0, 1, 2, 3])
    }

    func testAdoptedSpoolBudgetChangeDoesNotReopenOrRereadEarlierEntries() async throws {
        let started = expectation(description: "引き継いだ主エンジンの途中を停止")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let probe = SpoolEngineProbe(beforePrimaryRead: { id in
            if id == 3 { started.fulfill(); _ = release.wait(timeout: .now() + 10) }
        })
        let source = try Self.spoolSource(groups: Array(repeating: 0, count: 8), probe: probe)
        let pages = try await source.entries()
        _ = await source.imageData(for: pages[1])
        await source.beginSpooling(sizeLimit: 1 << 30)
        await fulfillment(of: [started], timeout: 3)
        await source.beginSpooling(sizeLimit: Int64(probe.data.count * 3))
        release.signal()
        await source.waitForSpoolCompletion()
        XCTAssertEqual(probe.state.withLock { $0.reopenCalls }, 1)
        XCTAssertEqual(probe.state.withLock { $0.primaryReads }, [1, 2, 3, 4])
        XCTAssertEqual(probe.state.withLock { $0.spoolReads }, [])
        let stats = await source.spoolStats()
        XCTAssertEqual(stats.spooled, 3)
        XCTAssertTrue(stats.paused)
    }

    func testDisplayWithoutInteractiveSlotPausesBackgroundInsteadOfJoining() async throws {
        let gate = SourceReadGate(limit: 1)
        guard await gate.tryAcquire() else { return XCTFail("枠の確保失敗") }
        var held = true
        defer { if held { Task { await gate.release() } } }
        try await ArchiveSource.$testingInteractiveSpoolGate.withValue(gate) {
            let started = expectation(description: "背景の一枚目を停止")
            let served = expectation(description: "対話枠がなくても表示は主側で進む")
            let release = DispatchSemaphore(value: 0)
            defer { release.signal() }
            let probe = SpoolEngineProbe(beforeSpoolRead: { id in
                if id == 0 { started.fulfill(); _ = release.wait(timeout: .now() + 10) }
            })
            let source = try ArchiveSourceTests.spoolSource(groups: [0, 0, 0], probe: probe)
            await source.configureSpooling(sizeLimit: 1 << 30)
            await source.applyMediaProfile(MediaProfile(mediaClass: .network, spoolOverride: true))
            let pages = try await source.entries()
            await source.beginSpooling(sizeLimit: 1 << 30, interactive: false)
            await fulfillment(of: [started], timeout: 3)
            let display = Task(priority: .userInitiated) {
                let data = await PageRequestIntent.$isDisplay.withValue(true) { await source.imageData(for: pages[2]) }
                served.fulfill()
                return data
            }
            await fulfillment(of: [served], timeout: 3)
            let data = await display.value
            XCTAssertEqual(data, probe.data)
            let stats = await source.spoolStats()
            XCTAssertTrue(stats.paused)
            let count = await source.spoolWaiterCount
            XCTAssertEqual(count, 0)
            XCTAssertEqual(probe.state.withLock { $0.primaryReads }, [2])
            release.signal()
            await source.waitForSpoolCompletion()
            XCTAssertEqual(probe.state.withLock { $0.spoolReads }, [0])
        }
        held = false
        await gate.release()
        let counts = await gate.debugCounts()
        XCTAssertEqual(counts.active, 0)
    }

    func testNestedArchiveInheritsProfileAndConfiguredLimitBeforeDisplay() async throws {
        for never in [false, true] {
            let parentProbe = SpoolEngineProbe(fileExtension: "7z", data: Data([1]))
            let childProbe = SpoolEngineProbe()
            let factory = ArchiveEngineFactory(openFile: { _, _ in nil }, openData: { data, _ in
                if data == Data([0]) { return SpoolTestArchiveEngine(groups: [0], probe: parentProbe) }
                return SpoolTestArchiveEngine(groups: [0, 0, 0], probe: childProbe)
            })
            let source = try ArchiveSource(data: Data([0]), name: "outer.7z", nestingDepth: 0,
                unlocker: NestedUnlocker(), persistenceKey: .file(path: "/nested-policy.7z"), engineFactory: factory)
            await source.configureSpooling(sizeLimit: Int64(childProbe.data.count + 28))
            await source.applyMediaProfile(MediaProfile(mediaClass: .network, spoolOverride: !never))
            let pages = try await source.entries()
            XCTAssertEqual(pages.count, 3)
            let data = await PageRequestIntent.$isDisplay.withValue(true) { await source.imageData(for: pages[0]) }
            XCTAssertEqual(data, childProbe.data)
            let nested = await source.nestedArchivesForTesting
            let child = try XCTUnwrap(nested.first)
            await child.waitForSpoolCompletion()
            let stats = await child.spoolStats()
            XCTAssertEqual(stats.spooled, never ? 0 : 1)
            // 二枚目には予算が届かず、親で確定した上限が子にも効く。
            XCTAssertEqual(childProbe.state.withLock { $0.reopenCalls }, never ? 0 : 1)
            XCTAssertEqual(childProbe.state.withLock { $0.primaryReads }, never ? [0] : [])
            XCTAssertEqual(childProbe.state.withLock { $0.spoolReads }, never ? [] : [0])
        }
    }

    func testGarbageArchiveDoesNotCrash() async throws {
        let url = tempDir.appendingPathComponent("garbage.zip")
        try Data((0..<256).map { _ in UInt8.random(in: 0...255) }).write(to: url)
        // 旧実装は壊れた書庫を「空の本」として扱う(仕様書 §4.17)。
        // 生成に失敗するか、成功してもエントリ 0 件であること。
        if let source = try? ArchiveSource(url: url) {
            let entries = try await source.entries()
            XCTAssertEqual(entries.count, 0)
        }
    }

    // MARK: - mmap 経由の open(cooViewer-01h)

    func testMemoryMapGateAllowsSingleFileFormatsOnLocalVolume() throws {
        // temp はローカル固定ボリューム: 単一ファイル形式のみ許可される
        for name in ["a.zip", "a.cbz", "a.7z", "a.cb7"] {
            let url = tempDir.appendingPathComponent(name)
            try Data([0]).write(to: url)
            XCTAssertTrue(ArchiveSource.shouldMemoryMap(url: url), name)
        }
        // rar 系は分割書庫の兄弟探索(ファイル名ベース)が data: 経路で働かないため除外
        for name in ["a.rar", "a.cbr", "a.lzh", "a.part1.rar"] {
            let url = tempDir.appendingPathComponent(name)
            try Data([0]).write(to: url)
            XCTAssertFalse(ArchiveSource.shouldMemoryMap(url: url), name)
        }
    }

    func testMemoryMapGateRejectsSpannedZip() throws {
        // .z01 兄弟がいる spanned zip はボリューム探索が要るため file 経路に残す
        let url = tempDir.appendingPathComponent("span.zip")
        try Data([0]).write(to: url)
        XCTAssertTrue(ArchiveSource.shouldMemoryMap(url: url))
        try Data([0]).write(to: tempDir.appendingPathComponent("span.z01"))
        XCTAssertFalse(ArchiveSource.shouldMemoryMap(url: url))
    }

    func testMemoryMapGateRejectsSpannedCBZ() throws {
        // ローカル判定を通る cbz でも .z01 兄弟があれば mmap しない
        let url = tempDir.appendingPathComponent("span.cbz")
        try Data([0]).write(to: url)
        XCTAssertTrue(ArchiveSource.shouldMemoryMap(url: url))
        try Data([0]).write(to: tempDir.appendingPathComponent("span.z01"))
        XCTAssertFalse(ArchiveSource.shouldMemoryMap(url: url))
    }

    func testMemoryMappedZipExtractsAndSharesPool() async throws {
        // ローカル temp の zip は mmap で開き、展開結果は従来と同一。
        // 展開プールも同じマップ済みデータから育つ(disk 再オープンなし)
        let png = TestFixtures.pngData(width: 4, height: 6)
        let zip = TestFixtures.storedZip(entries: [
            (Array("p1.png".utf8), png),
            (Array("p2.png".utf8), png),
        ])
        let source = try ArchiveSource(url: writeZip(zip, name: "mapped.cbz"))
        let mapped = await source.isMemoryMapped
        XCTAssertTrue(mapped, "ローカルボリュームの cbz は mmap 経由で開く")
        let entries = try await source.entries()
        XCTAssertEqual(entries.count, 2)
        for entry in entries {
            let image = try await source.image(for: entry, maxPixelSize: nil)
            XCTAssertEqual(image.width, 4)
        }
    }

    // MARK: - 7z の並列粒度(cooViewer-7ni)

    private func fixture(_ name: String) throws -> URL {
        try fixture7z(name, ext: "7z")
    }

    private func fixture7z(_ name: String, ext: String) throws -> URL {
        let bundle = Bundle(for: ArchiveSourceTests.self)
        return try XCTUnwrap(bundle.url(forResource: name, withExtension: ext),
                             "テストリソース \(name).\(ext) がバンドルにない")
    }

    func testComicBookSevenZipExtractsAndSpoolsLikeSevenZip() async throws {
        // cb7 へ改名しても画像を展開でき、7z と同じ構造別のスプール方針になること(設計書 §2.4)
        for (name, expectedSpooled) in [("nonsolid", 0), ("solid", 4)] {
            let url = tempDir.appendingPathComponent("\(name).cb7")
            try FileManager.default.copyItem(at: fixture(name), to: url)
            let source = try ArchiveSource(url: url)
            let pages = try await source.entries()
            XCTAssertEqual(pages.count, 4)
            for entry in pages {
                let image = try await source.image(for: entry, maxPixelSize: nil)
                XCTAssertEqual(image.width, 4)
                XCTAssertEqual(image.height, 6)
            }

            await source.applyMediaProfile(MediaProfile(mediaClass: .fastLocal))
            await source.beginBackgroundPreparation(spoolSizeLimit: 1 << 30)
            await source.waitForSpoolCompletion()
            let spooled = await source.spooledEntryCount
            XCTAssertEqual(spooled, expectedSpooled, name)
        }
    }

    func testSevenZipParallelModeFollowsStructure() async throws {
        // 非 solid → perEntry(zip 同様の自由並列)、完全 solid → serial(従来)、
        // ブロック分割 solid → byGroup(グループ内直列・グループ間並列)
        let nonsolid = try ArchiveSource(url: fixture("nonsolid"))
        let nonsolidMode = await nonsolid.parallelGranularityForTesting
        XCTAssertEqual(nonsolidMode, "perEntry")
        let solid = try ArchiveSource(url: fixture("solid"))
        let solidMode = await solid.parallelGranularityForTesting
        XCTAssertEqual(solidMode, "serial")
        let blocks = try ArchiveSource(url: fixture("blocks"))
        let blocksMode = await blocks.parallelGranularityForTesting
        XCTAssertEqual(blocksMode, "byGroup")
        let parallelOK = await blocks.currentlySupportsParallelPageLoads()
        XCTAssertTrue(parallelOK)
        let solidParallel = await solid.currentlySupportsParallelPageLoads()
        XCTAssertFalse(solidParallel, "完全 solid は未スプールの間は直列のまま")
    }

    func testBlockSolidSevenZipExtractsCorrectlyInParallel() async throws {
        // byGroup 並列で全ページが正しい内容で届くこと(IEND 後のパディングは
        // ImageIO が無視するので幅 4 の PNG がそのまま出る)
        let source = try ArchiveSource(url: fixture("blocks"))
        let pages = try await source.entries()
        XCTAssertEqual(pages.count, 4)
        try await withThrowingTaskGroup(of: Int.self) { group in
            for entry in pages {
                group.addTask {
                    let image = try await source.image(for: entry, maxPixelSize: nil)
                    return image.width
                }
            }
            for try await width in group {
                XCTAssertEqual(width, 4)
            }
        }
        let count = await source.extractorCount
        XCTAssertLessThanOrEqual(count, ArchiveSource.extractorPoolSize(conserveEnergy: false))
    }

    func testFastLocalSkipsSpoolForIndependentSevenZip() async throws {
        // 非 solid 7z は fastLocal ではスプールしない(zip 同様の扱い)、
        // 完全 solid は従来どおりスプールする(cooViewer-7ni)
        let fast = MediaProfile(mediaClass: .fastLocal)
        let nonsolid = try ArchiveSource(url: fixture("nonsolid"))
        await nonsolid.applyMediaProfile(fast)
        await nonsolid.beginBackgroundPreparation(spoolSizeLimit: 1 << 30)
        await nonsolid.waitForSpoolCompletion()
        let nonsolidSpooled = await nonsolid.spooledEntryCount
        XCTAssertEqual(nonsolidSpooled, 0)

        let solid = try ArchiveSource(url: fixture("solid"))
        await solid.applyMediaProfile(fast)
        await solid.beginBackgroundPreparation(spoolSizeLimit: 1 << 30)
        await solid.waitForSpoolCompletion()
        let solidSpooled = await solid.spooledEntryCount
        XCTAssertEqual(solidSpooled, 4)
    }

    // MARK: - LHA lh5 展開(cooViewer-7ni: FastLZSS 移植のデコード正当性)

    func testLZH5ArchiveExtractsCorrectly() async throws {
        // XADLZHStaticHandle を per-byte から FastLZSS へ移植したので、lh5 の
        // 全ページが正しい寸法・内容でデコードされることをフィクスチャで固定する。
        // fixtures/book.lzh は 4x6 PNG(+パディング)×4 を lha -o5 で固めたもの。
        let source = try ArchiveSource(url: fixture7z("book", ext: "lzh"))
        let entries = try await source.entries()
        XCTAssertEqual(entries.count, 4)
        for entry in entries {
            let image = try await source.image(for: entry, maxPixelSize: nil)
            XCTAssertEqual(image.width, 4)
            XCTAssertEqual(image.height, 6)
        }
    }

    func testRarStaysOnFilePath() async throws {
        // ゲート対象外の拡張子は従来どおり file 経路(sourceData なし)
        let png = TestFixtures.pngData(width: 4, height: 6)
        let zip = TestFixtures.storedZip(entries: [
            (Array("p1.png".utf8), png),
        ])
        // 中身は zip だが拡張子 cbr → ゲートは拡張子で判定するため file 経路
        let source = try ArchiveSource(url: writeZip(zip, name: "notzip.cbr"))
        let mapped = await source.isMemoryMapped
        XCTAssertFalse(mapped)
        let entries = try await source.entries()
        XCTAssertEqual(entries.count, 1)
    }
}

/// 書庫内書庫・書庫内 PDF のネスト展開(仕様書 §2.4)
final class NestedArchiveTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = try TestFixtures.makeTempDir()
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: tempDir)
    }

    private func writeZip(_ data: Data, name: String) throws -> URL {
        let url = tempDir.appendingPathComponent(name)
        try data.write(to: url)
        return url
    }

    func testNestedArchivePagesJoinTheBook() async throws {
        let png = TestFixtures.pngData(width: 10, height: 10)
        let inner = TestFixtures.storedZip(entries: [
            (Array("a.png".utf8), png),
            (Array("b.png".utf8), png),
        ])
        let outer = TestFixtures.storedZip(entries: [
            (Array("cover.png".utf8), png),
            (Array("inner.zip".utf8), inner),
        ])
        let source = try ArchiveSource(url: writeZip(outer, name: "outer.zip"))
        let entries = try await source.entries()

        XCTAssertEqual(entries.map(\.pathInBook),
                       ["cover.png", "inner.zip/a.png", "inner.zip/b.png"])
        XCTAssertEqual(Set(entries.map(\.id)).count, entries.count, "id は一意")
        // ネストしたページも展開・デコードできる
        let image = try await source.image(for: entries[2], maxPixelSize: nil)
        XCTAssertEqual(image.width, 10)
    }

    func testDoublyNestedArchiveIsExpanded() async throws {
        let png = TestFixtures.pngData(width: 10, height: 10)
        let innermost = TestFixtures.storedZip(entries: [(Array("deep.png".utf8), png)])
        let middle = TestFixtures.storedZip(entries: [(Array("mid.zip".utf8), innermost)])
        let outer = TestFixtures.storedZip(entries: [(Array("outer.zip".utf8), middle)])
        let source = try ArchiveSource(url: writeZip(outer, name: "nested3.zip"))
        let entries = try await source.entries()
        XCTAssertEqual(entries.map(\.pathInBook), ["outer.zip/mid.zip/deep.png"])
        let image = try await source.image(for: entries[0], maxPixelSize: nil)
        XCTAssertEqual(image.width, 10)
    }

    @MainActor
    func testNestedPDFPagesJoinTheBook() async throws {
        let png = TestFixtures.pngData(width: 40, height: 60)
        guard let nsImage = NSImage(data: png),
              let page = PDFPage(image: nsImage) else {
            return XCTFail("PDF フィクスチャを生成できない")
        }
        let document = PDFDocument()
        document.insert(page, at: 0)
        guard let pdfData = document.dataRepresentation() else {
            return XCTFail("PDF データ化に失敗")
        }
        let outer = TestFixtures.storedZip(entries: [
            (Array("cover.png".utf8), TestFixtures.pngData(width: 10, height: 10)),
            (Array("doc.pdf".utf8), pdfData),
        ])
        let source = try ArchiveSource(url: writeZip(outer, name: "withpdf.zip"))
        let entries = try await source.entries()
        XCTAssertEqual(entries.count, 2)
        XCTAssertEqual(entries[1].pathInBook, "doc.pdf/000000")
        let image = try await source.image(for: entries[1], maxPixelSize: nil)
        XCTAssertGreaterThan(image.width, 0)
    }

    /// 復号の終わったページは、本の actor が別の同期展開で塞がっていてもそのまま返す(cooViewer-b4xr.9)。
    /// 後片付け(復号状態の利用記録)のためだけに actor の空きを待たせない。
    func testDecodedPageReturnsWhileTheBookActorIsBusy() async throws {
        let reading = expectation(description: "子のページを展開中")
        let releaseRead = DispatchSemaphore(value: 0)
        let child = SpoolEngineProbe(beforePrimaryRead: { _ in
            reading.fulfill()
            _ = releaseRead.wait(timeout: .now() + 10)
        })
        let parent = SpoolEngineProbe(fileExtension: "7z", data: Data([1]))
        let factory = ArchiveEngineFactory(openFile: { _, _ in nil }, openData: { data, _ in
            data == Data([0]) ? SpoolTestArchiveEngine(groups: [0], probe: parent)
                : SpoolTestArchiveEngine(groups: [-1], probe: child)
        })
        let source = try ArchiveSource(data: Data([0]), name: "outer.7z", nestingDepth: 0,
                                       unlocker: NestedUnlocker(), persistenceKey: .file(path: "/busy-actor.7z"),
                                       engineFactory: factory)
        let pages = try await source.entries()
        XCTAssertEqual(pages.count, 1)
        let returned = expectation(description: "actor の空きを待たずにページを返す")
        let display = Task {
            let image = try await source.image(for: pages[0], maxPixelSize: nil)
            returned.fulfill()
            return image.width
        }
        await fulfillment(of: [reading], timeout: 3)
        let held = expectation(description: "本の actor を塞ぐ")
        let releaseActor = DispatchSemaphore(value: 0)
        defer { releaseActor.signal(); releaseRead.signal() }
        let holder = Task { await source.holdForPageReturnTest(entered: held, release: releaseActor) }
        await fulfillment(of: [held], timeout: 3)
        releaseRead.signal()
        await fulfillment(of: [returned], timeout: 3)
        releaseActor.signal()
        let width = try await display.value
        XCTAssertEqual(width, 4)
        let released = await holder.value
        XCTAssertTrue(released)
    }

    func testSpoolCoversOnlyOuterImages() async throws {
        let png = TestFixtures.pngData(width: 10, height: 10)
        let inner = TestFixtures.storedZip(entries: [(Array("a.png".utf8), png)])
        let outer = TestFixtures.storedZip(entries: [
            (Array("cover.png".utf8), png),
            (Array("inner.zip".utf8), inner),
        ])
        let source = try ArchiveSource(url: writeZip(outer, name: "spool.zip"))
        await source.beginBackgroundPreparation(spoolSizeLimit: 1 << 30)
        await source.waitForSpoolCompletion()
        let spooled = await source.spooledEntryCount
        XCTAssertEqual(spooled, 1, "ネスト分は展開済みなのでスプール対象は外側の画像のみ")
        // スプール後もネストページは読める
        let entries = try await source.entries()
        XCTAssertEqual(entries.count, 2)
        let image = try await source.image(for: entries[1], maxPixelSize: nil)
        XCTAssertEqual(image.width, 10)
    }
}

/// 復号器そのものを保持せずに、使用先と寿命を actor の外から観測する(設計書 §5、cooViewer-r1t2)。
final class SpoolEngineProbe: Sendable {
    struct State: Sendable {
        var reopenCalls = 0
        var sizeLookups = 0
        var primaryReads: [Int32] = []
        var primaryReadSpoolCounts: [Int] = []
        var spoolReads: [Int32] = []
        var spoolPriorities: [TaskPriority] = []
        var liveSpoolEngines = 0
        var primaryDiscards = 0
    }
    let state = OSAllocatedUnfairLock(initialState: State())
    let data: Data
    let fileExtension: String
    let declaredSizes: [Int64?]?
    let failedSpoolIDs: Set<Int32>
    let encrypted: Bool
    let canReopen: Bool
    let beforeSpoolRead: (@Sendable (Int32) -> Void)?
    let beforePrimaryRead: (@Sendable (Int32) -> Void)?
    let onRelease: (@Sendable () -> Void)?

    init(canReopen: Bool = true, fileExtension: String = "avifs", data: Data? = nil, declaredSizes: [Int64?]? = nil,
         failedSpoolIDs: Set<Int32> = [], encrypted: Bool = false, onRelease: (@Sendable () -> Void)? = nil,
         beforeSpoolRead: (@Sendable (Int32) -> Void)? = nil,
         beforePrimaryRead: (@Sendable (Int32) -> Void)? = nil) {
        self.declaredSizes = declaredSizes
        self.failedSpoolIDs = failedSpoolIDs
        self.encrypted = encrypted
        self.data = data ?? TestFixtures.pngData(width: 4, height: 6)
        self.fileExtension = fileExtension
        self.canReopen = canReopen
        self.onRelease = onRelease
        self.beforeSpoolRead = beforeSpoolRead
        self.beforePrimaryRead = beforePrimaryRead
    }
}

/// solid グループを固定し、インスタンスごとに展開要求を記録する偽エンジン。
final class SpoolTestArchiveEngine: ArchiveEngine {
    private let groups: [Int32]
    private let probe: SpoolEngineProbe
    private let isSpool: Bool

    init(groups: [Int32], probe: SpoolEngineProbe, isSpool: Bool = false) {
        self.groups = groups
        self.probe = probe
        self.isSpool = isSpool
        if isSpool { probe.state.withLock { $0.liveSpoolEngines += 1 } }
    }

    deinit {
        if isSpool {
            probe.state.withLock { $0.liveSpoolEngines -= 1 }
            probe.onRelease?()
        }
    }

    func reopened() -> sending (any ArchiveEngine)? {
        probe.state.withLock { $0.reopenCalls += 1 }
        guard probe.canReopen else { return nil }
        return SpoolTestArchiveEngine(groups: groups, probe: probe, isSpool: true)
    }
    func contents(ofEntry index: Int32) -> Data? {
        let isSpool = self.isSpool
        probe.state.withLock {
            if isSpool { $0.spoolReads.append(index); $0.spoolPriorities.append(Task.currentPriority) }
            else {
                $0.primaryReads.append(index)
                $0.primaryReadSpoolCounts.append($0.spoolReads.count)
            }
        }
        if isSpool {
            probe.beforeSpoolRead?(index)
            if probe.failedSpoolIDs.contains(index) { return nil }
        } else { probe.beforePrimaryRead?(index) }
        return probe.data
    }
    func discardDecodedState() {
        if !isSpool { probe.state.withLock { $0.primaryDiscards += 1 } }
    }
    func numberOfEntries() -> Int32 { Int32(groups.count) }
    func name(ofEntry index: Int32) -> String? { "page-\(index).\(probe.fileExtension)" }
    func uncompressedSize(ofEntry index: Int32) -> Int64 {
        probe.state.withLock { $0.sizeLookups += 1 }
        return probe.declaredSizes?[Int(index)] ?? Int64(probe.data.count)
    }
    func entryHasSize(_ index: Int32) -> Bool {
        guard let sizes = probe.declaredSizes else { return true }
        return sizes[Int(index)] != nil
    }
    func entryIsDirectory(_ index: Int32) -> Bool { false }
    func entryIsEncrypted(_ index: Int32) -> Bool { probe.encrypted }
    func isEncrypted() -> Bool { probe.encrypted }
    func setPassword(_ password: String) {}
    func solidGroup(ofEntry index: Int32) -> Int32 { groups[Int(index)] }
}

private extension ArchiveSource {
    /// 長い主展開と同じく、actor を同期処理で塞いだままにする。
    func holdForPageReturnTest(entered: XCTestExpectation, release: DispatchSemaphore) -> Bool {
        entered.fulfill()
        return release.wait(timeout: .now() + 10) == .success
    }

    /// 書き込みの完了から結果の登録までの隙間に一時停止を入れる。登録は actor を待つため、塞いだまま進めれば順序は必ずこうなる。
    func pauseOnceWritten(_ file: URL, resuming writer: DispatchSemaphore) -> Bool {
        writer.signal()
        let deadline = ContinuousClock.now + .seconds(10)
        while !FileManager.default.fileExists(atPath: file.path) {
            guard ContinuousClock.now < deadline else { return false }
            sched_yield()
        }
        pauseSpooling()
        return true
    }

    /// 開始直後の観測を同じ actor 呼出し内で行い、短い ZIP の完了競合を避ける。
    func startSpoolingAndReadStats() -> SpoolStats {
        beginSpooling(sizeLimit: 1 << 30)
        return spoolStats()
    }
}

private extension SourceReadGate {
    // actor の実行だけを止め、.finished への遷移後も枠の解放が残る状況を再現する。
    func holdForSpoolCompletionTest(entered: XCTestExpectation, release: DispatchSemaphore) -> Bool {
        entered.fulfill()
        return release.wait(timeout: .now() + 10) == .success
    }
}

/// 実エンジンの展開開始を同期し、キャンセル後の展開失敗(nil)も再現する。
private final class PoolTestArchiveEngine: ArchiveEngine {
    private let engine: any ArchiveEngine
    private var pause: (() -> Void)?
    private let pauseOnce: Bool

    init(engine: any ArchiveEngine, pauseOnce: Bool = true, pause: (() -> Void)? = nil) {
        self.engine = engine
        self.pauseOnce = pauseOnce
        self.pause = pause
    }

    func contents(ofEntry index: Int32) -> Data? {
        guard !Task.isCancelled else { return nil }
        let once = pause
        if pauseOnce { pause = nil }
        once?()
        return engine.contents(ofEntry: index)
    }

    func numberOfEntries() -> Int32 { engine.numberOfEntries() }
    func name(ofEntry index: Int32) -> String? {
        // 既存 7z の PNG も型情報サービスに依存せず列挙する。内容と solid 情報は実物を使う。
        engine.name(ofEntry: index)?.replacingOccurrences(of: ".png", with: ".avifs")
    }
    func uncompressedSize(ofEntry index: Int32) -> Int64 { engine.uncompressedSize(ofEntry: index) }
    func entryHasSize(_ index: Int32) -> Bool { engine.entryHasSize(index) }
    func entryIsDirectory(_ index: Int32) -> Bool { engine.entryIsDirectory(index) }
    func entryIsEncrypted(_ index: Int32) -> Bool { engine.entryIsEncrypted(index) }
    func isEncrypted() -> Bool { engine.isEncrypted() }
    func setPassword(_ password: String) { engine.setPassword(password) }
    func solidGroup(ofEntry index: Int32) -> Int32 { engine.solidGroup(ofEntry: index) }
}
