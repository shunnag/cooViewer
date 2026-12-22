import CoreGraphics
import XCTest
@testable import cooViewer

/// サイズ指定だけでページを供給するテスト用ソース。
final class StubSource: BookSource, @unchecked Sendable {
    let url = URL(fileURLWithPath: "/stub/book")
    let sizes: [CGSize]

    var supportsDateSort: Bool { false }

    /// テスト用の ComicInfo(章の写像テスト等。cooViewer-4fi.6)
    var comicInfoStub: ComicInfo?
    func metadata() async -> ComicInfo? { comicInfoStub }

    var layoutSingleIndicesStub: Set<Int> = []
    func layoutSinglePageIndices() async -> Set<Int> { layoutSingleIndicesStub }

    /// ヘッダ寸法(imageSize)を供給するか。既定 false=従来どおり nil を返し、
    /// Book はデコード経由の見開き判定(slow path)を使う。true にすると
    /// サイズ索引(fast path)を通す(cooViewer-utz の検証用)
    var providesImageSize = false

    /// 合流する要求が揃うまでデコードを止め、完了時の公開順を検証する。
    var imageBlocker: (@Sendable (Int) async -> Void)?

    /// 実デコード(image(for:))が呼ばれたページ id の記録(並列経路もあるので
    /// ロックで保護)。同期の見開き決定が余分なデコードをしないか検証する用
    private let decodeLock = NSLock()
    private var decodedLog: [Int] = []
    private var intentLog: [Bool] = []
    var displayIntents: [Bool] { decodeLock.withLock { intentLog } }
    var decodedIDs: [Int] { decodeLock.withLock { decodedLog } }
    func resetDecodeLog() { decodeLock.withLock { decodedLog = [] } }

    struct ReadingNote: Equatable {
        let current: Int
        let next: Int?
        let previous: Int?
        let forward: Bool
        let sequence: UInt64
    }
    private var readingNotes: [ReadingNote] = []
    var noteBlocker: (@Sendable () async -> Void)?
    var notedPositions: [ReadingNote] { decodeLock.withLock { readingNotes } }
    func noteReadingPosition(current: PageEntry, next: PageEntry?, previous: PageEntry?, forward: Bool, sequence: UInt64) async {
        decodeLock.withLock {
            readingNotes.append(ReadingNote(current: current.id, next: next?.id, previous: previous?.id, forward: forward, sequence: sequence))
        }
        await noteBlocker?()
    }

    var parallelWindowAnswer = false
    var volumeKeys: [Int: Int] = [:]
    nonisolated func prefetchVolumeKey(for entry: PageEntry) -> Int { volumeKeys[entry.id] ?? 0 }

    private var windowQueries: [[Int]] = []
    var queriedWindows: [[Int]] { decodeLock.withLock { windowQueries } }
    func currentlySupportsParallelPageLoads(forEntryIDs ids: [Int]) async -> Bool {
        decodeLock.withLock { windowQueries.append(ids) }
        return parallelWindowAnswer
    }

    init(sizes: [CGSize]) {
        self.sizes = sizes
    }

    func entries() async throws -> [PageEntry] {
        sizes.indices.map { index in
            PageEntry(id: index, name: String(format: "p%03d.png", index),
                      pathInBook: String(format: "p%03d.png", index),
                      fileURL: nil, creationDate: nil, modificationDate: nil)
        }
    }

    func imageSize(for entry: PageEntry) async -> CGSize? {
        providesImageSize ? sizes[entry.id] : nil
    }

    func image(for entry: PageEntry, maxPixelSize: Int?) async throws -> CGImage {
        let display = PageRequestIntent.isDisplay
        decodeLock.withLock { decodedLog.append(entry.id); intentLog.append(display) }
        await imageBlocker?(entry.id)
        let size = sizes[entry.id]
        return try ImageDecoding.decode(
            TestFixtures.pngData(width: Int(size.width), height: Int(size.height)),
            maxPixelSize: maxPixelSize)
    }
}

/// 先読みを辞退・失敗させる solid 書庫の代役。最初の先読みを止めて合流を作る(CV4-1、CV5-2)。
final class DecliningPrefetchSource: BookSource, @unchecked Sendable {
    struct Request: Equatable {
        let id: Int
        let display: Bool
        let prefetch: Bool
    }
    let url = URL(fileURLWithPath: "/stub/declining")
    var supportsDateSort: Bool { false }
    private let lock = NSLock()
    private var log: [Request] = []
    private var blockedOnce = false
    private var reloadNotified = false
    let prefetchStarted: XCTestExpectation
    private let prefetchError: BookSourceError
    private let reloadStarted: XCTestExpectation?
    let release = DispatchSemaphore(value: 0)
    let reloadRelease = DispatchSemaphore(value: 0)
    var requests: [Request] { lock.withLock { log } }

    init(prefetchStarted: XCTestExpectation, prefetchError: BookSourceError? = nil,
         reloadStarted: XCTestExpectation? = nil) {
        self.prefetchStarted = prefetchStarted
        self.prefetchError = prefetchError ?? .temporarilyUnavailable(URL(fileURLWithPath: "/stub/declining"))
        self.reloadStarted = reloadStarted
    }

    /// 同期の待機は非同期文脈から直接呼べないため、同期関数に包む。
    private func waitForRelease() { _ = release.wait(timeout: .now() + 10) }
    private func waitForReloadRelease() { _ = reloadRelease.wait(timeout: .now() + 10) }

    func entries() async throws -> [PageEntry] {
        (0..<4).map { index in
            PageEntry(id: index, name: String(format: "p%03d.png", index),
                      pathInBook: String(format: "p%03d.png", index),
                      fileURL: nil, creationDate: nil, modificationDate: nil)
        }
    }

    func image(for entry: PageEntry, maxPixelSize: Int?) async throws -> CGImage {
        let request = Request(id: entry.id, display: PageRequestIntent.isDisplay, prefetch: PageRequestIntent.isPrefetch)
        let block = lock.withLock {
            log.append(request)
            defer { if request.prefetch { blockedOnce = true } }
            return request.prefetch && !blockedOnce
        }
        if request.prefetch {
            if block {
                prefetchStarted.fulfill()
                waitForRelease()
            }
            throw prefetchError
        }
        if let reloadStarted {
            let notify = lock.withLock {
                guard !reloadNotified else { return false }
                reloadNotified = true
                return true
            }
            if notify { reloadStarted.fulfill() }
            waitForReloadRelease()
        }
        return try ImageDecoding.decode(TestFixtures.pngData(width: 70, height: 100), maxPixelSize: maxPixelSize)
    }
}

@MainActor
final class BookTests: XCTestCase {
    private let portrait = CGSize(width: 70, height: 100)   // 0.7 <= 0.74 → 見開き候補

    private func makePlaceholderBook() -> Book {
        let entries = ["a", "b", "c"].enumerated().map { index, name in
            PageEntry(id: index, name: name, pathInBook: name, fileURL: nil,
                      creationDate: Date(timeIntervalSince1970: Double(3 - index)), modificationDate: nil,
                      reflowEPUBURL: index == 2 ? nil : URL(fileURLWithPath: "/stub/" + name + ".epub"))
        }
        return Book(source: StubSource(sizes: Array(repeating: portrait, count: 3)),
                    prepared: Book.prepare(url: URL(fileURLWithPath: "/stub/book"), entries: entries,
                                           sortMode: .name, identity: .init()))
    }

    func testOnlyCurrentSpreadSetsDisplayIntentOnDetachedImageLoads() async throws {
        let source = StubSource(sizes: Array(repeating: portrait, count: 3))
        let book = try await Book.open(source: source)
        book.readMode = .rightToLeftSingle
        book.prefetchAhead = 0
        book.prefetchBehind = 0
        _ = await book.image(at: 2)
        _ = await book.currentSpread()
        XCTAssertEqual(source.decodedIDs, [2, 0])
        XCTAssertEqual(source.displayIntents, [false, true])
    }

    func testDisplayJoiningDeclinedPrefetchReloadsWithDisplayIntentAndNothingIsCached() async throws {
        let started = expectation(description: "先読みを停止")
        let source = DecliningPrefetchSource(prefetchStarted: started)
        defer { source.release.signal() }
        let book = try await Book.open(source: source)
        book.readMode = .rightToLeftSingle
        book.prefetchAhead = 1
        book.prefetchBehind = 0
        book.reschedulePrefetch()
        await fulfillment(of: [started], timeout: 3)
        let display = Task { @MainActor in
            await PageRequestIntent.$isDisplay.withValue(true) { await book.image(at: 1) }
        }
        // 表示要求が進行中の先読みへ合流してから、先読みを辞退させる。
        try await Task.sleep(for: .milliseconds(100))
        source.release.signal()
        let image = await display.value
        XCTAssertNotNil(image, "表示は先読みの辞退を失敗として引き継がない")
        await book.waitForPrefetch()
        XCTAssertEqual(source.requests, [.init(id: 1, display: false, prefetch: true),
                                         .init(id: 1, display: true, prefetch: false)])
        // 辞退した先読みは画像もサイズも失敗印も残さず、次の要求は改めてソースへ届く。
        book.goTo(index: 1)
        book.reschedulePrefetch()
        await book.waitForPrefetch()
        let declined = await PageRequestIntent.$isPrefetch.withValue(true) { await book.image(at: 2) }
        XCTAssertNil(declined)
        let plain = await book.image(at: 2)
        XCTAssertNotNil(plain)
        XCTAssertEqual(source.requests.filter { $0.id == 2 },
                       [.init(id: 2, display: false, prefetch: true), .init(id: 2, display: false, prefetch: true),
                        .init(id: 2, display: false, prefetch: false)])
        XCTAssertEqual(book.pageCacheStats().count, 2)
    }

    func testGoToLastJoiningDeclinedPrefetchReloadsWithoutDisplayIntent() async throws {
        let started = expectation(description: "先読みを停止")
        let joined = expectation(description: "巻末ジャンプが先読みに合流")
        let source = DecliningPrefetchSource(prefetchStarted: started)
        defer { source.release.signal() }
        let book = try await Book.open(source: source)
        book.prefetchAhead = 0
        book.prefetchBehind = 0
        let prefetch = Task { @MainActor in
            await PageRequestIntent.$isPrefetch.withValue(true) { await book.image(at: 2) }
        }
        await fulfillment(of: [started], timeout: 3)
        let navigation = Task { @MainActor in
            joined.fulfill()
            return await book.goToLast()
        }
        await fulfillment(of: [joined], timeout: 3)
        XCTAssertEqual(book.pageCacheStats().count, 0)
        source.release.signal()
        let declined = await prefetch.value
        let moved = await navigation.value
        XCTAssertNil(declined)
        XCTAssertTrue(moved)
        XCTAssertEqual(book.currentIndex, 2, "辞退した先読みを寸法不明とせず、末尾の二枚を組にする")
        XCTAssertEqual(source.requests, [.init(id: 2, display: false, prefetch: true),
                                         .init(id: 2, display: false, prefetch: false),
                                         .init(id: 3, display: false, prefetch: false)])
        XCTAssertEqual(book.pageCacheStats().count, 2)
    }

    func testDisplayJoiningFailedPrefetchDoesNotReload() async throws {
        let started = expectation(description: "失敗予定の先読みを停止")
        let joined = expectation(description: "表示が先読みに合流")
        let source = DecliningPrefetchSource(prefetchStarted: started,
                                            prefetchError: .pageLoadFailed("復号失敗"))
        defer { source.release.signal() }
        let book = try await Book.open(source: source)
        let prefetch = Task { @MainActor in
            await PageRequestIntent.$isPrefetch.withValue(true) { await book.image(at: 1) }
        }
        await fulfillment(of: [started], timeout: 3)
        let display = Task { @MainActor in
            joined.fulfill()
            return await PageRequestIntent.$isDisplay.withValue(true) { await book.image(at: 1) }
        }
        await fulfillment(of: [joined], timeout: 3)
        source.release.signal()
        let failed = await prefetch.value
        let image = await display.value
        XCTAssertNil(failed)
        XCTAssertNil(image, "通常の復号失敗は表示の合流でも再試行しない")
        XCTAssertEqual(source.requests, [.init(id: 1, display: false, prefetch: true)])
        XCTAssertEqual(book.pageCacheStats().count, 0)
    }

    func testTwoDisplayJoinersShareOneReloadAfterDeclinedPrefetch() async throws {
        let started = expectation(description: "先読みを停止")
        let joined = expectation(description: "二件の表示が先読みに合流")
        joined.expectedFulfillmentCount = 2
        let reloadStarted = expectation(description: "辞退後の再読込は一件")
        let source = DecliningPrefetchSource(prefetchStarted: started, reloadStarted: reloadStarted)
        defer {
            source.release.signal()
            source.reloadRelease.signal()
            source.reloadRelease.signal()
        }
        let book = try await Book.open(source: source)
        let prefetch = Task { @MainActor in
            await PageRequestIntent.$isPrefetch.withValue(true) { await book.image(at: 1) }
        }
        await fulfillment(of: [started], timeout: 3)
        let displays = (0..<2).map { _ in
            Task { @MainActor in
                joined.fulfill()
                return await PageRequestIntent.$isDisplay.withValue(true) { await book.image(at: 1) }
            }
        }
        await fulfillment(of: [joined], timeout: 3)
        source.release.signal()
        await fulfillment(of: [reloadStarted], timeout: 3)
        // 再読込を止め、もう一件もキャッシュ命中ではなく進行中の要求へ合流させる。
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(source.requests.count, 2)
        source.reloadRelease.signal()
        source.reloadRelease.signal()
        let declined = await prefetch.value
        XCTAssertNil(declined)
        for display in displays {
            let image = await display.value
            XCTAssertNotNil(image)
        }
        XCTAssertEqual(source.requests, [.init(id: 1, display: false, prefetch: true),
                                         .init(id: 1, display: true, prefetch: false)])
        XCTAssertEqual(book.pageCacheStats().count, 1)
        XCTAssertEqual(book.inFlightLoadCount, 0)
    }

    func testReflowPlaceholdersScannedOncePerEntriesGeneration() async {
        let book = makePlaceholderBook()
        XCTAssertEqual(book.reflowPlaceholderScanCount, 0)
        XCTAssertEqual(book.reflowPlaceholders.map(\.index), [0, 1])
        _ = book.reflowPlaceholders
        XCTAssertEqual(book.reflowPlaceholderScanCount, 1)
        await book.setSortMode(.creationDate).value
        _ = book.reflowPlaceholders
        _ = book.reflowPlaceholders
        XCTAssertEqual(book.reflowPlaceholderScanCount, 2)
        let empty = Book(source: StubSource(sizes: []), prepared: .empty(for: URL(fileURLWithPath: "/stub/empty")))
        XCTAssertTrue(empty.reflowPlaceholders.isEmpty)
        XCTAssertTrue(empty.reflowPlaceholders.isEmpty)
        XCTAssertEqual(empty.reflowPlaceholderScanCount, 1)
    }

    func testReflowPlaceholdersFollowSortOrder() async {
        let book = makePlaceholderBook()
        let before = book.reflowPlaceholders.map(\.url)
        let generation = book.entriesGeneration
        await book.setSortMode(.creationDate).value
        XCTAssertEqual(book.entriesGeneration, generation + 1)
        let expected = book.entries.enumerated().compactMap { index, entry in
            entry.reflowEPUBURL.map { (index: index, url: $0) }
        }
        XCTAssertEqual(book.reflowPlaceholders.map(\.index), expected.map(\.index))
        XCTAssertEqual(book.reflowPlaceholders.map(\.url), expected.map(\.url))
        XCTAssertEqual(book.reflowPlaceholders.map(\.url), Array(before.reversed()))
    }

    func testEntriesGenerationAdvancesOnlyWhenEntriesChange() async {
        let book = makePlaceholderBook()
        let generation = book.entriesGeneration
        _ = book.reflowPlaceholders
        book.goTo(index: 2)
        book.readMode = .rightToLeftSingle
        book.coverSingleFirst = true
        book.bookmarks = []
        _ = book.reflowPlaceholders
        XCTAssertEqual(book.entriesGeneration, generation)
        await book.setSortMode(.creationDate).value
        XCTAssertEqual(book.entriesGeneration, generation + 1)
        _ = book.reflowPlaceholders
        XCTAssertEqual(book.entriesGeneration, generation + 1)
    }

    func testPrefetchAsksSourceWithWindowEntryIDs() async {
        let stub = StubSource(sizes: Array(repeating: portrait, count: 10))
        let entries = [9, 4, 7, 1].map { id in
            PageEntry(id: id, name: "p\(id)", pathInBook: "p\(id)", fileURL: nil,
                      creationDate: nil, modificationDate: nil)
        }
        let book = Book(source: stub, prepared: .init(sortedEntries: entries, cacheKey: "window-query"))
        book.prefetchAhead = 2
        book.prefetchBehind = 1
        book.goTo(index: 1)
        book.reschedulePrefetch()
        await book.waitForPrefetch()
        XCTAssertEqual(stub.queriedWindows, [[7, 1, 9]])
    }

    func testReadingPositionNotificationDoesNotDelayDisplay() async throws {
        let notified = expectation(description: "通知係を停止")
        let displayed = expectation(description: "表示は通知を待たない")
        let gate = AssemblyTestGate()
        let stub = StubSource(sizes: [portrait])
        stub.noteBlocker = { notified.fulfill(); await gate.wait() }
        let book = try await Book.open(source: stub)
        book.prefetchAhead = 0
        book.prefetchBehind = 0
        let display = Task { _ = await book.currentSpread(); displayed.fulfill() }
        await fulfillment(of: [notified, displayed], timeout: 3)
        await gate.open()
        await display.value
    }

    func testReadingPositionNotedOncePerVolumeAndDirection() async throws {
        let stub = StubSource(sizes: Array(repeating: portrait, count: 6))
        stub.volumeKeys = [0: 0, 1: 0, 2: 1, 3: 1, 4: 2, 5: 2]
        let book = try await Book.open(source: stub)
        book.prefetchAhead = 0
        book.prefetchBehind = 0
        book.readMode = .rightToLeftSingle
        _ = await book.currentSpread()
        _ = await book.currentSpread()
        book.goTo(index: 1)
        _ = await book.currentSpread()
        book.goTo(index: 2)
        _ = await book.currentSpread()
        _ = book.moveHalfNext()
        _ = await book.currentSpread()
        _ = book.moveHalfPrevious()
        _ = await book.currentSpread()
        let deadline = ContinuousClock.now + .seconds(10)
        while ContinuousClock.now < deadline {
            if stub.notedPositions.count == 3 { break }
            try? await Task.sleep(for: .milliseconds(1))
        }
        let notes = stub.notedPositions.sorted { $0.sequence < $1.sequence }
        let start = try XCTUnwrap(notes.first?.sequence)
        XCTAssertEqual(notes, [
            .init(current: 0, next: 2, previous: nil, forward: true, sequence: start),
            .init(current: 2, next: 4, previous: 1, forward: true, sequence: start + 1),
            .init(current: 2, next: 4, previous: 1, forward: false, sequence: start + 2),
        ])
    }

    func testReadingPositionSequencesIncreaseAcrossBooksSharingSource() async throws {
        let stub = StubSource(sizes: [portrait])
        for expectedCount in 1...2 {
            let book = try await Book.open(source: stub)
            book.prefetchAhead = 0
            book.prefetchBehind = 0
            _ = await book.currentSpread()
            let deadline = ContinuousClock.now + .seconds(10)
            while ContinuousClock.now < deadline {
                if stub.notedPositions.count == expectedCount { break }
                try? await Task.sleep(for: .milliseconds(1))
            }
            XCTAssertEqual(stub.notedPositions.count, expectedCount)
        }
        let notes = stub.notedPositions
        XCTAssertEqual(notes.count, 2)
        if notes.count == 2 { XCTAssertGreaterThan(notes[1].sequence, notes[0].sequence) }
    }

    func testPrefetchTargetsDropBehindInOtherVolumeWhenMovingForward() {
        let result = Book.prefetchTargets(currentIndex: 4, displayCount: 1, ahead: 3, behind: 4,
                                          forward: true, count: 10, volumeKey: { $0 / 3 })
        XCTAssertEqual(result, [5, 6, 7, 3])
    }

    func testPrefetchTargetsKeepBehindAcrossVolumesWhenMovingBackward() {
        let result = Book.prefetchTargets(currentIndex: 4, displayCount: 1, ahead: 2, behind: 4,
                                          forward: false, count: 10, volumeKey: { $0 / 3 })
        XCTAssertEqual(result, [3, 2, 1, 0, 5, 6])
    }

    func testSerialPrefetchTargetsAscendByIDWithinVolume() {
        let targets = [(index: 0, id: 9, volume: 0), (index: 1, id: 2, volume: 0),
                       (index: 2, id: 12, volume: 1), (index: 3, id: 10, volume: 1),
                       (index: 4, id: 3, volume: 0), (index: 5, id: 1, volume: 0)]
        XCTAssertEqual(Book.serialOrder(targets, aheadCount: 4), [1, 0, 3, 2, 5, 4])
        XCTAssertEqual(Book.serialOrder([], aheadCount: 0), [])
    }

    func testParallelPrefetchTargetsKeepDisplayOrder() async {
        let stub = StubSource(sizes: Array(repeating: portrait, count: 10))
        stub.parallelWindowAnswer = true
        let entries = [0, 9, 2, 7].map { id in
            PageEntry(id: id, name: "p\(id)", pathInBook: "p\(id)", fileURL: nil,
                      creationDate: nil, modificationDate: nil)
        }
        let book = Book(source: stub, prepared: .init(sortedEntries: entries, cacheKey: "parallel-order"))
        book.prefetchAhead = 3
        book.prefetchBehind = 0
        book.mediaProfile = MediaProfile(mediaClass: .slowLocal)
        book.reschedulePrefetch()
        await book.waitForPrefetch()
        XCTAssertEqual(stub.decodedIDs, [9, 2, 7])
    }

    /// 窓の大半がキャッシュ済みでも、残りだけを計画の順に最後まで読む。
    func testParallelPrefetchSkipsCachedTargets() async throws {
        let stub = StubSource(sizes: Array(repeating: portrait, count: 8))
        stub.parallelWindowAnswer = true
        let book = try await Book.open(source: stub)
        book.prefetchAhead = 3
        book.prefetchBehind = 0
        book.mediaProfile = MediaProfile(mediaClass: .slowLocal)
        book.reschedulePrefetch()
        await book.waitForPrefetch()
        XCTAssertEqual(stub.decodedIDs, [1, 2, 3])
        stub.resetDecodeLog()
        book.prefetchAhead = 6
        book.reschedulePrefetch()
        await book.waitForPrefetch()
        XCTAssertEqual(stub.decodedIDs, [4, 5, 6])
        stub.resetDecodeLog()
        book.reschedulePrefetch()
        await book.waitForPrefetch()
        XCTAssertEqual(stub.decodedIDs, [])
    }

    func testDefaultVolumeKeyKeepsSingleVolumeBehaviour() {
        for forward in [true, false] {
            let result = Book.prefetchTargets(currentIndex: 3, displayCount: 2, ahead: 3, behind: 2,
                                              forward: forward, count: 8, volumeKey: { _ in 0 })
            XCTAssertEqual(result, forward ? [5, 6, 7, 2, 1] : [2, 1, 5, 6, 7])
        }
    }

    func testWindowQueryReceivesFilteredTargetIDs() async {
        let stub = StubSource(sizes: Array(repeating: portrait, count: 10))
        stub.volumeKeys = [0: 0, 1: 0, 2: 1, 3: 1, 4: 2]
        let book = try! await Book.open(source: stub)
        book.prefetchAhead = 2
        book.prefetchBehind = 2
        book.goTo(index: 2)
        book.reschedulePrefetch()
        await book.waitForPrefetch()
        XCTAssertEqual(stub.queriedWindows, [[3, 4]])
    }

    func testDefaultWindowQueryFallsBackToWholeSourceAnswer() async {
        struct WholeSourceStub: BookSource {
            let url = URL(fileURLWithPath: "/stub/whole")
            let supportsDateSort = false
            let supportsParallelPageLoads = true
            let answer: Bool
            func entries() async throws -> [PageEntry] { [] }
            func image(for entry: PageEntry, maxPixelSize: Int?) async throws -> CGImage {
                throw BookSourceError.pageLoadFailed(entry.name)
            }
            func currentlySupportsParallelPageLoads() async -> Bool { answer }
        }
        for answer in [false, true] {
            let source: any BookSource = WholeSourceStub(answer: answer)
            let result = await source.currentlySupportsParallelPageLoads(forEntryIDs: [42])
            XCTAssertEqual(result, answer)
        }
    }

    func testSkipClampsExtremeOffsetsBeforeAdding() async throws {
        let book = try await Book.open(source: StubSource(sizes: Array(repeating: portrait, count: 5)))
        book.goTo(index: 2)
        book.skip(by: Int.max)
        XCTAssertEqual(book.currentIndex, 4)
        book.skip(by: Int.min)
        XCTAssertEqual(book.currentIndex, 0)
        book.skip(by: 3)
        XCTAssertEqual(book.currentIndex, 3)
        book.skip(by: -1)
        XCTAssertEqual(book.currentIndex, 2)
    }

    func testSkippingEmptyBookKeepsZeroIndex() async throws {
        let book = try await Book.open(source: StubSource(sizes: []))
        book.skip(by: Int.max)
        book.skip(by: Int.min)
        XCTAssertEqual(book.currentIndex, 0)
    }
    private let landscape = CGSize(width: 150, height: 100) // 1.5 > 0.74 → 単ページ

    private func makeBook(_ sizes: [CGSize], readMode: ReadMode = .rightToLeftSpread) async throws -> Book {
        let book = try await Book.open(source: StubSource(sizes: sizes))
        book.readMode = readMode
        return book
    }

    func testChapterMarksLimitKeepsAllLayoutHints() async throws {
        let stub = StubSource(sizes: Array(repeating: portrait, count: 10_000))
        var info = ComicInfo()
        info.pages = (0..<10_000).map { .init(image: $0, doublePage: true, bookmark: "章\($0)") }
        stub.comicInfoStub = info
        let book = try await Book.open(source: stub)
        await book.loadComicInfoState(useLayoutHints: true)
        XCTAssertEqual(book.chapterMarks.count, 5_000)
        XCTAssertEqual(book.chapterMarks.last?.page, 4_999)
        XCTAssertEqual(book.comicSingleIndices.count, 10_000)
    }

    func testChapterMarksMapClampAndSkip() async throws {
        // ComicInfo の章を実ページへ写像。空名は除外、範囲外(image>=pageCount)は捨てる(4fi.6)
        let stub = StubSource(sizes: Array(repeating: portrait, count: 4))
        var info = ComicInfo()
        info.pages = [
            .init(image: 0, bookmark: "序"),
            .init(image: 1, bookmark: ""),        // 空名 → 除外
            .init(image: 2, bookmark: "中"),
            .init(image: 4, bookmark: "範囲外"),   // pageCount=4(0..3)→ 捨てる
        ]
        stub.comicInfoStub = info
        let book = try await Book.open(source: stub)
        await book.loadComicInfoState(useLayoutHints: false)
        XCTAssertEqual(book.chapterMarks.map(\.page), [0, 2])
        XCTAssertEqual(book.chapterMarks.map(\.name), ["序", "中"])
    }

    func testComicSingleIndicesBuiltOnlyWithLayoutHints() async throws {
        // DoublePage / FrontCover を単ページ集合に。範囲外は捨てる。オプトイン時のみ(bt1)
        let stub = StubSource(sizes: Array(repeating: portrait, count: 4))
        var info = ComicInfo()
        info.pages = [
            .init(image: 0, type: .frontCover),
            .init(image: 2, doublePage: true),
            .init(image: 5, doublePage: true),   // pageCount=4(0..3)→ 捨てる
        ]
        stub.comicInfoStub = info
        let book = try await Book.open(source: stub)
        await book.loadComicInfoState(useLayoutHints: true)
        XCTAssertEqual(book.comicSingleIndices, [0, 2])
        // オプトインオフなら空
        await book.loadComicInfoState(useLayoutHints: false)
        XCTAssertTrue(book.comicSingleIndices.isEmpty)
    }

    func testSourceLayoutSinglesApplyWithoutComicInfoOptIn() async throws {
        let stub = StubSource(sizes: Array(repeating: portrait, count: 4))
        stub.layoutSingleIndicesStub = [1]
        var info = ComicInfo()
        info.pages = [.init(image: 2, doublePage: true)]
        stub.comicInfoStub = info
        let book = try await Book.open(source: stub)

        await book.loadComicInfoState(useLayoutHints: false)
        XCTAssertEqual(book.comicSingleIndices, [1],
                       "EPUB page-spread は設定に関係なく適用する")
        await book.loadComicInfoState(useLayoutHints: true)
        XCTAssertEqual(book.comicSingleIndices, [1, 2],
                       "ComicInfo の任意ヒントとは和集合にする")
    }

    func testChapterMarksEmptyWithoutComicInfo() async throws {
        let book = try await makeBook([portrait, portrait])
        await book.loadComicInfoState(useLayoutHints: false)
        XCTAssertTrue(book.chapterMarks.isEmpty)
    }

    /// 再アンカーが ComicInfo の見開き補助(comicSingleIndices)を尊重する(2za-7)。
    /// 補助を無視すると設定切替で現在ページを含まないスプレッド先頭に着地する
    func testReanchorRespectsComicSingleIndices() async throws {
        let stub = StubSource(sizes: Array(repeating: portrait, count: 6))
        var info = ComicInfo()
        info.pages = [.init(image: 2, doublePage: true)]  // index 2 を単ページに
        stub.comicInfoStub = info
        let book = try await Book.open(source: stub)
        book.readMode = .rightToLeftSpread
        await book.loadComicInfoState(useLayoutHints: true)
        XCTAssertEqual(book.comicSingleIndices, [2])
        book.goTo(index: 3)
        await book.reanchorToLeadingPartition()
        let spread = await book.currentSpread()
        // comicSingle=2 を尊重: 区分 (0,1)(2)(3,4)(5) → 3 が先頭に整列 → [3,4]。
        // 無視すると (0,1)(2,3)(4,5) で 2 起点に落ち currentSpread=[2] になる
        XCTAssertEqual(spread.indices, [3, 4])
    }

    func testSpreadPairsTwoPortraitPages() async throws {
        let book = try await makeBook([portrait, portrait, portrait])
        let spread = await book.currentSpread()
        XCTAssertEqual(spread.indices, [0, 1])
    }

    func testLandscapePageStaysSingle() async throws {
        let book = try await makeBook([landscape, portrait, portrait])
        var spread = await book.currentSpread()
        XCTAssertEqual(spread.indices, [0])
        XCTAssertEqual(book.moveNext(), .moved)
        spread = await book.currentSpread()
        XCTAssertEqual(spread.indices, [1, 2])
    }

    func testPortraitBeforeLandscapeStaysSingle() async throws {
        let book = try await makeBook([portrait, landscape, portrait])
        let spread = await book.currentSpread()
        XCTAssertEqual(spread.indices, [0])
    }

    /// サイズ索引(fast path)で 2 枚目がワイドと確定するとき、単ページに落としつつ
    /// ワイドな 2 枚目を同期経路でデコードしない(cooViewer-utz)。prefetch は
    /// MainActor Task なので currentSpread 直後の同期チェックには載らない
    func testFastPathSkipsWideSecondPageDecode() async throws {
        let stub = StubSource(sizes: [portrait, landscape, portrait])
        stub.providesImageSize = true  // ヘッダ索引を供給して fast path を通す
        let book = try await Book.open(source: stub)
        book.readMode = .rightToLeftSpread
        stub.resetDecodeLog()  // open 時のデコードを除外
        let spread = await book.currentSpread()
        XCTAssertEqual(spread.indices, [0])
        // 表示用に 1 枚目はデコードするが、ワイドな 2 枚目は同期経路でデコードしない
        XCTAssertEqual(stub.decodedIDs, [0])
    }

    /// 両ページが小(ポートレート)なら fast path は並列に両方デコードして見開き
    func testFastPathPairsTwoPortraitPages() async throws {
        let stub = StubSource(sizes: [portrait, portrait, portrait])
        stub.providesImageSize = true
        let book = try await Book.open(source: stub)
        book.readMode = .rightToLeftSpread
        stub.resetDecodeLog()
        let spread = await book.currentSpread()
        XCTAssertEqual(spread.indices, [0, 1])
        XCTAssertEqual(Set(stub.decodedIDs), [0, 1])
    }

    func testSingleReadModeNeverPairs() async throws {
        let book = try await makeBook([portrait, portrait], readMode: .rightToLeftSingle)
        let spread = await book.currentSpread()
        XCTAssertEqual(spread.indices, [0])
    }

    func testMarksForceSingle() async throws {
        let book = try await makeBook([portrait, portrait])
        book.marks = PageMarks(legacyArray: ["1"])  // 1 始まり(仕様書 §7.1)
        let spread = await book.currentSpread()
        XCTAssertEqual(spread.indices, [0])
    }

    func testMarksForcePairOfLandscapePages() async throws {
        let book = try await makeBook([landscape, landscape])
        book.marks = PageMarks(legacyArray: ["1-2"])
        let spread = await book.currentSpread()
        XCTAssertEqual(spread.indices, [0, 1])
    }

    /// 表紙単ページ設定: 先頭は単ページ、以降は (1,2)(3,4)… で見開き
    func testCoverSingleKeepsFirstPageAlone() async throws {
        let book = try await makeBook([portrait, portrait, portrait])
        book.coverSingleFirst = true
        var spread = await book.currentSpread()
        XCTAssertEqual(spread.indices, [0])
        XCTAssertEqual(book.moveNext(), .moved)
        spread = await book.currentSpread()
        XCTAssertEqual(spread.indices, [1, 2])
    }

    /// 表紙単ページ設定でも marks の強制ペア(1-2)が優先されること
    func testCoverSingleYieldsToForcedPairMark() async throws {
        let book = try await makeBook([portrait, portrait])
        book.coverSingleFirst = true
        book.marks = PageMarks(legacyArray: ["1-2"])
        let spread = await book.currentSpread()
        XCTAssertEqual(spread.indices, [0, 1])
    }

    /// 表紙単ページ設定の後方めくり: (3,4)→(1,2)→(0) と揃って戻ること
    func testCoverSingleBackwardNavigation() async throws {
        let book = try await makeBook(
            [portrait, portrait, portrait, portrait, portrait])
        book.coverSingleFirst = true
        book.goTo(index: 3)
        var result = await book.movePrevious()
        XCTAssertEqual(result, .moved)
        XCTAssertEqual(book.currentIndex, 1)     // (1,2) ペアへ
        result = await book.movePrevious()
        XCTAssertEqual(result, .moved)
        XCTAssertEqual(book.currentIndex, 0)     // 表紙は単ページ
        let spread = await book.currentSpread()
        XCTAssertEqual(spread.indices, [0])
    }

    /// 表紙単ページの途中切替: 先頭起点の区分へ整列してから再表示する
    /// (OFF で (2,3) 表示中 → ON → (1,2) になる)
    func testReanchorAfterCoverSingleToggleOn() async throws {
        let book = try await makeBook(
            [portrait, portrait, portrait, portrait, portrait, portrait])
        book.goTo(index: 2)
        var spread = await book.currentSpread()
        XCTAssertEqual(spread.indices, [2, 3])       // OFF: (2,3) を表示中
        book.coverSingleFirst = true
        await book.reanchorToLeadingPartition()
        spread = await book.currentSpread()
        XCTAssertEqual(spread.indices, [1, 2])       // ON: (0)(1,2)(3,4)… に整列
    }

    /// 表紙単ページの途中切替(逆方向): ON で (1,2) → OFF → (0,1)
    func testReanchorAfterCoverSingleToggleOff() async throws {
        let book = try await makeBook(
            [portrait, portrait, portrait, portrait, portrait, portrait])
        book.coverSingleFirst = true
        book.goTo(index: 1)
        var spread = await book.currentSpread()
        XCTAssertEqual(spread.indices, [1, 2])
        book.coverSingleFirst = false
        await book.reanchorToLeadingPartition()
        spread = await book.currentSpread()
        XCTAssertEqual(spread.indices, [0, 1])
    }

    /// 整列は強制ペア(1-2)を保つ: 表紙単ページを ON にしても区分が動かない
    func testReanchorKeepsForcedPairPartition() async throws {
        let book = try await makeBook(
            [portrait, portrait, portrait, portrait])
        book.marks = PageMarks(legacyArray: ["1-2"])
        book.goTo(index: 2)
        var spread = await book.currentSpread()
        XCTAssertEqual(spread.indices, [2, 3])
        book.coverSingleFirst = true
        await book.reanchorToLeadingPartition()
        spread = await book.currentSpread()
        XCTAssertEqual(spread.indices, [2, 3])       // (0,1) 強制ペアのまま
    }

    /// 整列は先頭・単ページモードでは何もしない
    func testReanchorNoOpAtCoverAndInSingleMode() async throws {
        let book = try await makeBook([portrait, portrait, portrait])
        book.coverSingleFirst = true
        await book.reanchorToLeadingPartition()
        XCTAssertEqual(book.currentIndex, 0)

        let single = try await makeBook(
            [portrait, portrait, portrait], readMode: .rightToLeftSingle)
        single.goTo(index: 2)
        single.coverSingleFirst = true
        await single.reanchorToLeadingPartition()
        XCTAssertEqual(single.currentIndex, 2)
    }

    /// 次方向のスプレッド列予測: サイズ判明済みならペア、端では空
    func testPredictedAdjacentSpreadsForward() async throws {
        let book = try await makeBook(
            [portrait, portrait, portrait, portrait, portrait, portrait])
        // 未取得の予測は自動先読みと競合させず、下の明示デコードだけで索引を埋める。
        book.prefetchAhead = 0
        book.prefetchBehind = 0
        _ = await book.currentSpread()               // (0,1) 表示
        // サイズ未取得のうちは単ページと保守的に予測する
        var predicted = await book.predictedAdjacentSpreads(forward: true, maxPages: 5)
        XCTAssertEqual(predicted, [[2], [3], [4], [5]])
        // デコードでサイズ索引が埋まればペアと予測する
        for index in 2...5 {
            let image = await book.image(at: index)
            XCTAssertNotNil(image)
        }
        predicted = await book.predictedAdjacentSpreads(forward: true, maxPages: 5)
        XCTAssertEqual(predicted, [[2, 3], [4, 5]])
        // ペアを分割してまで maxPages に詰めない
        predicted = await book.predictedAdjacentSpreads(forward: true, maxPages: 3)
        XCTAssertEqual(predicted, [[2, 3]])
        // 末尾のスプレッド表示中は次が無い
        book.goTo(index: 4)
        _ = await book.currentSpread()
        predicted = await book.predictedAdjacentSpreads(forward: true, maxPages: 5)
        XCTAssertEqual(predicted, [])
    }

    /// 先読みへ合流した側も、画像取得が戻った時点でキャッシュと寸法索引を参照できる。
    func testJoinedImageLoadsPublishSizeBeforeReturning() async throws {
        // 待機者の再開順は未規定なので、複数の合流要求を有限回繰り返す(設計書 §7.3)。
        for iteration in 0..<32 {
            let started = expectation(description: "復号開始 \(iteration)")
            let joined = expectation(description: "表示要求の合流 \(iteration)")
            joined.expectedFulfillmentCount = 8
            let gate = AssemblyTestGate()
            let source = StubSource(sizes: Array(repeating: portrait, count: 6))
            source.imageBlocker = {
                if $0 == 5 { started.fulfill(); await gate.wait() }
            }
            let book = try await Book.open(source: source)
            book.prefetchAhead = 0
            book.prefetchBehind = 0
            _ = await book.currentSpread()
            for index in 2...4 { _ = await book.image(at: index) }

            let prefetch = Task {
                await PageRequestIntent.$isPrefetch.withValue(true) { await book.image(at: 5) }
            }
            await fulfillment(of: [started], timeout: 3)
            let displays = (0..<8).map { _ in
                Task { @MainActor in
                    // 同じ MainActor 上で直ちに image(at:) へ入り、復号の完了待ちへ合流する。
                    joined.fulfill()
                    let image = await PageRequestIntent.$isDisplay.withValue(true) { await book.image(at: 5) }
                    XCTAssertNotNil(image)
                    // 次の await で最初の呼び出しへ実行権を渡す前に公開済みか確認する。
                    XCTAssertEqual(book.pageCacheStats().count, 6, "画像取得の完了前にキャッシュへ公開する")
                    XCTAssertEqual(book.inFlightLoadCount, 0)
                    let predicted = await book.predictedAdjacentSpreads(forward: true, maxPages: 5)
                    XCTAssertEqual(predicted, [[2, 3], [4, 5]])
                }
            }
            await fulfillment(of: [joined], timeout: 3)
            await gate.open()
            for display in displays { await display.value }
            let image = await prefetch.value
            XCTAssertNotNil(image)
            XCTAssertEqual(source.decodedIDs.sorted(), Array(0...5), "合流要求は重複デコードしない")
        }
    }

    /// 前方向のスプレッド列予測: ペア判定は movePrevious と同じ規則、先頭では空
    func testPredictedAdjacentSpreadsBackward() async throws {
        let book = try await makeBook(
            [portrait, portrait, portrait, portrait, portrait, portrait])
        for index in 0...3 {
            _ = await book.image(at: index)
        }
        book.goTo(index: 4)
        _ = await book.currentSpread()
        let predicted = await book.predictedAdjacentSpreads(forward: false, maxPages: 5)
        XCTAssertEqual(predicted, [[2, 3], [0, 1]])
        book.goTo(index: 0)
        let atStart = await book.predictedAdjacentSpreads(forward: false, maxPages: 5)
        XCTAssertEqual(atStart, [])
    }

    /// 単ページモードの予測は常に 1 ページずつ
    func testPredictedAdjacentSpreadsInSingleMode() async throws {
        let book = try await makeBook(
            [portrait, portrait, portrait], readMode: .rightToLeftSingle)
        _ = await book.currentSpread()
        _ = await book.image(at: 1)
        _ = await book.image(at: 2)
        let predicted = await book.predictedAdjacentSpreads(forward: true, maxPages: 5)
        XCTAssertEqual(predicted, [[1], [2]])
    }

    func testMoveNextAdvancesBySpreadWidthAndDetectsEnd() async throws {
        let book = try await makeBook([portrait, portrait, portrait])
        _ = await book.currentSpread()               // [0,1]
        XCTAssertEqual(book.moveNext(), .moved)      // → 2
        _ = await book.currentSpread()               // [2]
        XCTAssertEqual(book.moveNext(), .hitEnd)
        XCTAssertEqual(book.currentIndex, 2)         // 位置は維持
    }

    func testMovePreviousPairsWhenPossible() async throws {
        let book = try await makeBook([portrait, portrait, portrait, portrait, portrait])
        book.goTo(index: 4)
        let result = await book.movePrevious()
        XCTAssertEqual(result, .moved)
        XCTAssertEqual(book.currentIndex, 2)         // 2 枚ペアで戻る
    }

    func testMovePreviousSinglesOverLandscape() async throws {
        let book = try await makeBook([portrait, landscape, portrait])
        book.goTo(index: 2)
        _ = await book.movePrevious()
        XCTAssertEqual(book.currentIndex, 1)         // 横長は単独
        let second = await book.movePrevious()
        XCTAssertEqual(second, .moved)
        XCTAssertEqual(book.currentIndex, 0)
        let atStart = await book.movePrevious()
        XCTAssertEqual(atStart, .hitStart)
    }

    func testGoToLastLandsOnFinalSpread() async throws {
        let book = try await makeBook([portrait, portrait, portrait, portrait])
        await book.goToLast()
        XCTAssertEqual(book.currentIndex, 2)
        let spread = await book.currentSpread()
        XCTAssertEqual(spread.indices, [2, 3])
    }

    func testGoToLastLandsOnFinalSingleWhenLandscape() async throws {
        let book = try await makeBook([portrait, portrait, landscape])
        await book.goToLast()
        XCTAssertEqual(book.currentIndex, 2)
    }

    func testHalfMoves() async throws {
        let book = try await makeBook([portrait, portrait, portrait])
        _ = await book.currentSpread()
        XCTAssertEqual(book.moveHalfNext(), .moved)
        XCTAssertEqual(book.currentIndex, 1)
        XCTAssertEqual(book.moveHalfPrevious(), .moved)
        XCTAssertEqual(book.currentIndex, 0)
        XCTAssertEqual(book.moveHalfPrevious(), .hitStart)
    }

    func testGoToPercentWithoutUpperClamp() async throws {
        let book = try await makeBook(Array(repeating: portrait, count: 10))
        XCTAssertEqual(book.goToPercent(0.5), .moved)
        XCTAssertEqual(book.currentIndex, 5)
        XCTAssertEqual(book.goToPercent(1.0), .hitEnd)   // 旧 goToPar の巻末挙動(§13.3)
        XCTAssertEqual(book.currentIndex, 5)
    }

    func testSortChangeResetsToFirstPage() async throws {
        let book = try await makeBook(Array(repeating: portrait, count: 5))
        book.goTo(index: 3)
        await book.setSortMode(.shuffle).value  // 並べ替えはメインアクター外
        XCTAssertEqual(book.currentIndex, 0)             // 旧仕様維持(§13.3)
        XCTAssertEqual(book.pageCount, 5)
    }

    func testDisplayPixelCapDownsamplesButFullResolutionBypasses() async throws {
        let book = try await makeBook([CGSize(width: 70, height: 100)])
        _ = book.updateDisplayPixelCap(50)
        let display = await book.image(at: 0)
        XCTAssertEqual(display?.height, 50)   // 長辺 100 → 50
        XCTAssertEqual(display?.width, 35)
        // 原寸表示(viewOriginal)と同じ読み方。原寸はキャップを介さない
        let full = try await book.source.image(for: book.entries[0], maxPixelSize: nil)
        XCTAssertEqual(full.width, 70)
        XCTAssertEqual(full.height, 100)
    }

    func testBrokenPageReportsNilImageAndStaysSingle() async throws {
        // 2 ページ目が壊れているソース
        final class BrokenStub: BookSource, @unchecked Sendable {
            let url = URL(fileURLWithPath: "/stub/broken")
            var supportsDateSort: Bool { false }
            func entries() async throws -> [PageEntry] {
                (0..<2).map {
                    PageEntry(id: $0, name: "p\($0).png", pathInBook: "p\($0).png",
                              fileURL: nil, creationDate: nil, modificationDate: nil)
                }
            }
            func image(for entry: PageEntry, maxPixelSize: Int?) async throws -> CGImage {
                if entry.id == 1 { throw BookSourceError.pageLoadFailed(entry.name) }
                return try ImageDecoding.decode(TestFixtures.pngData(width: 70, height: 100))
            }
        }
        let book = try await Book.open(source: BrokenStub())
        book.readMode = .rightToLeftSpread
        let spread = await book.currentSpread()
        XCTAssertEqual(spread.indices, [0])              // 壊れページとはペアにしない
        book.goTo(index: 1)
        let broken = await book.currentSpread()
        XCTAssertEqual(broken.indices, [1])
        XCTAssertNil(broken.images[0])                   // UI 側でプレースホルダ表示
    }
}

/// cacheKey: エントリ一覧ダイジェスト(フォルダの本の古いサムネイル防止)
@MainActor
final class BookCacheKeyTests: XCTestCase {
    private func makeFolderBook(at root: URL, sortMode: SortMode = .name)
        async throws -> Book {
        let source = try FolderSource(url: root, readSubFolders: true)
        return try await Book.open(source: source, sortMode: sortMode)
    }

    func testCacheKeyIgnoresSortOrder() async throws {
        let root = try TestFixtures.makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        for name in ["a.png", "b.png", "c.png"] {
            try TestFixtures.pngData(width: 10, height: 10)
                .write(to: root.appendingPathComponent(name))
        }
        let byName = try await makeFolderBook(at: root, sortMode: .name)
        let shuffled = try await makeFolderBook(at: root, sortMode: .shuffle)
        XCTAssertEqual(byName.cacheKey, shuffled.cacheKey,
                       "並び順が違っても同じ本なら同じキー")
    }

    func testCacheKeyChangesWhenSubfolderFileChanges() async throws {
        // 親フォルダの更新日時が動かない「サブフォルダ内だけの変更」でも
        // キーが変わること(旧実装の弱点の回帰テスト)
        let root = try TestFixtures.makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let sub = root.appendingPathComponent("sub")
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        let file = sub.appendingPathComponent("page.png")
        try TestFixtures.pngData(width: 10, height: 10).write(to: file)

        let before = try await makeFolderBook(at: root).cacheKey
        // 親フォルダの mtime を固定したままサブフォルダ内のファイルだけ更新する
        let parentAttributes = try FileManager.default.attributesOfItem(atPath: root.path)
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSinceNow: 100)], ofItemAtPath: file.path)
        try FileManager.default.setAttributes(
            [.modificationDate: parentAttributes[.modificationDate]!],
            ofItemAtPath: root.path)
        let after = try await makeFolderBook(at: root).cacheKey
        XCTAssertNotEqual(before, after, "サブフォルダ内の変更でキーが変わること")
    }
}
