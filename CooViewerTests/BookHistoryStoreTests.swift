import CryptoKit
import XCTest

@testable import cooViewer

/// 本ごとの状態ストア v2(1 冊 = 1 JSON + recents.json)のテスト。
/// 旧仕様(§7)の挙動互換と、旧形式からの一括インポート変換を確認する。
@MainActor
final class BookHistoryStoreTests: XCTestCase {
    private var defaults: UserDefaults!
    private var store: BookHistoryStore!
    private var tempDir: URL!
    private var stateDir: URL!

    override func setUp() async throws {
        try await MainActor.run {
            defaults = UserDefaults(suiteName: "test.cooViewer.history")
            defaults.removePersistentDomain(forName: "test.cooViewer.history")
            defaults.set(10, forKey: "OpenRecentLimit")
            tempDir = try TestFixtures.makeTempDir()
            stateDir = tempDir.appendingPathComponent("BookStates")
            store = BookHistoryStore(defaults: defaults, directory: stateDir)
        }
    }

    override func tearDown() async throws {
        try await MainActor.run {
            defaults.removePersistentDomain(forName: "test.cooViewer.history")
            try FileManager.default.removeItem(at: tempDir)
        }
    }

    private func makeBookFile(_ name: String) throws -> String {
        let url = tempDir.appendingPathComponent(name)
        try Data("x".utf8).write(to: url)
        return url.resolvingSymlinksInPath().path
    }

    /// 上限が未設定でも 0(機能無効)とみなさず、登録済みの既定と同じ件数で動く(仕様書 §7.2)
    func testRecentLimitFallsBackToTheSharedDefaultWhenUnset() throws {
        defaults.removeObject(forKey: "OpenRecentLimit")
        XCTAssertEqual(store.openRecentLimit, 10)
        let path = try makeBookFile("unset-limit.cbz")
        store.noteClosed(path: path, pageIndex: 1)
        XCTAssertEqual(store.recentPaths(), [path])

        defaults.set(0, forKey: "OpenRecentLimit")
        XCTAssertEqual(store.openRecentLimit, 0)
        store.noteClosed(path: path, pageIndex: 1)
        XCTAssertEqual(store.recentPaths(), [])
    }

    // MARK: - 一冊分の一括保存

    func testImageSnapshotWritesPositionAndSettingsTogether() throws {
        let path = try makeBookFile("snapshot.zip")
        defaults.set(true, forKey: "RememberBookSettings")
        let settings = SavedBookSettings(
            readMode: .leftToRightSpread, sortMode: .literalName,
            marks: PageMarks(), bookmarks: [.init(name: "mark", pageIndex: 4, pagePath: "p5.png")])

        XCTAssertEqual(store.saveImageBook(path: path, snapshot: .init(
            displayName: "snapshot.zip", pageIndex: 7, pagePath: "p8.png", settings: settings)), .saved)
        XCTAssertEqual(store.stateFileWriteCount, 1)

        let fresh = BookHistoryStore(defaults: defaults, directory: stateDir)
        XCTAssertEqual(fresh.savedPage(forPath: path)?.page, 7)
        XCTAssertEqual(fresh.savedPage(forPath: path)?.pagePath, "p8.png")
        let saved = try XCTUnwrap(fresh.settings(displayName: "snapshot.zip", path: path))
        XCTAssertEqual(saved.readMode, .leftToRightSpread)
        XCTAssertEqual(saved.sortMode, .literalName)
        XCTAssertEqual(saved.bookmarks, settings.bookmarks)
        XCTAssertEqual(fresh.recentBookPaths(), [path])
    }

    func testReflowSnapshotWritesAllContentWithoutReorderingRecents() throws {
        let path = try makeBookFile("snapshot.epub")
        let other = try makeBookFile("other.zip")
        defaults.set(true, forKey: "RememberBookSettings")
        store.noteOpened(path: path)
        store.noteOpened(path: other)
        let writesBefore = store.stateFileWriteCount
        XCTAssertEqual(store.saveReflowBook(path: path, snapshot: .init(
            position: .init(spineIndex: 2, progression: 0.4, idref: "chapter3"),
            columnMode: 2,
            bookmarks: [.init(name: "mark", position: .init(spineIndex: 1, progression: 0.2))],
            census: .init(metricsKey: "wide", counts: [5, 8, 3], releaseIdentifier: "v1"))), .saved)
        XCTAssertEqual(store.stateFileWriteCount - writesBefore, 1)

        let fresh = BookHistoryStore(defaults: defaults, directory: stateDir)
        XCTAssertEqual(fresh.savedReflowPosition(forPath: path)?.idref, "chapter3")
        XCTAssertEqual(fresh.savedReflowPosition(forPath: path)?.progression, 0.4)
        XCTAssertEqual(fresh.savedReflowColumnMode(forPath: path), 2)
        XCTAssertEqual(fresh.savedReflowBookmarks(forPath: path).first?.name, "mark")
        XCTAssertEqual(fresh.savedReflowCensus(forPath: path)?.counts, [5, 8, 3])
        XCTAssertEqual(fresh.recentBookPaths(), [other, path])
    }

    func testReflowSnapshotKeepsCensusWithNewBookmarksAtStart() throws {
        let path = try makeBookFile("bookmark-only.epub")
        store.saveReflowBook(path: path, snapshot: .init(
            position: .init(spineIndex: 0, progression: 0), columnMode: 0,
            bookmarks: [.init(name: "mark", position: .init(spineIndex: 1, progression: 0.5))],
            census: .init(metricsKey: "m", counts: [2, 3], releaseIdentifier: nil)))

        let fresh = BookHistoryStore(defaults: defaults, directory: stateDir)
        XCTAssertEqual(fresh.savedReflowCensus(forPath: path)?.counts, [2, 3])
        XCTAssertNil(fresh.savedReflowPosition(forPath: path))
        XCTAssertTrue(fresh.recentBookPaths().isEmpty)
    }

    func testReflowSnapshotDiscardsCensusWhenAllReadingStateIsRemoved() throws {
        let path = try makeBookFile("cleared.epub")
        defaults.set(true, forKey: "RememberBookSettings")
        store.saveReflowBook(path: path, snapshot: .init(
            position: .init(spineIndex: 1, progression: 0.5), columnMode: 2,
            bookmarks: [], census: .init(metricsKey: "old", counts: [3, 4], releaseIdentifier: nil)))
        XCTAssertNotNil(store.savedReflowCensus(forPath: path))
        defaults.set(false, forKey: "RememberBookSettings")
        XCTAssertEqual(store.saveReflowBook(path: path, snapshot: .init(
            position: .init(spineIndex: 0, progression: 0), columnMode: 2,
            bookmarks: [], census: .init(metricsKey: "new", counts: [1, 2], releaseIdentifier: nil))), .saved)

        let fresh = BookHistoryStore(defaults: defaults, directory: stateDir)
        XCTAssertNil(fresh.savedReflowColumnMode(forPath: path))
        XCTAssertNil(fresh.savedReflowCensus(forPath: path))
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: stateDir.path).isEmpty)
    }

    func testReflowSnapshotRestoresCollectionChildWithoutAddingItToRecents() throws {
        let path = try makeBookFile("child.epub")
        store.saveReflowBook(path: path, snapshot: .init(
            position: .init(spineIndex: 1, progression: 0.5), columnMode: 0,
            bookmarks: [], census: nil, forceRememberBeyondRecents: true))
        defaults.set(false, forKey: "AlwaysRememberLastPage")

        let fresh = BookHistoryStore(defaults: defaults, directory: stateDir)
        XCTAssertEqual(fresh.savedReflowPosition(forPath: path)?.spineIndex, 1)
        XCTAssertTrue(fresh.recentBookPaths().isEmpty)
    }

    func testSnapshotReportsWriteFailure() throws {
        let path = try makeBookFile("failed.epub")
        let directoryFile = tempDir.appendingPathComponent("not-a-directory")
        let original = Data("keep".utf8)
        try original.write(to: directoryFile)
        let failing = BookHistoryStore(defaults: defaults, directory: directoryFile)
        XCTAssertEqual(failing.saveReflowBook(path: path, snapshot: .init(
            position: .init(spineIndex: 1, progression: 0.5), columnMode: 0,
            bookmarks: [], census: nil)), .failed)
        XCTAssertEqual(failing.stateFileWriteCount, 0)
        XCTAssertEqual(try Data(contentsOf: directoryFile), original)
    }

    func testSnapshotAndCensusStayBlockedAfterUnreadableStateRecovers() throws {
        let path = try makeBookFile("protected.epub")
        store.noteClosedReflow(path: path, spineIndex: 1, progression: 0.5)
        let url = try stateFileURL()
        let original = try Data(contentsOf: url)
        let fresh = BookHistoryStore(defaults: defaults, directory: stateDir)
        try Data("garbage".utf8).write(to: url)
        _ = fresh.savedReflowPosition(forPath: path)
        try original.write(to: url)
        // 読み取りは回復しても、このセッションが持つ空状態で書き戻してはならない。
        _ = fresh.savedReflowCensus(forPath: path)
        XCTAssertEqual(fresh.saveReflowBook(path: path, snapshot: .init(
            position: .init(spineIndex: 0, progression: 0), columnMode: 0,
            bookmarks: [], census: nil)), .blocked)
        fresh.noteReflowCensus(path: path, metricsKey: "m", counts: [99], releaseIdentifier: nil)
        XCTAssertEqual(try Data(contentsOf: url), original)
    }

    // MARK: - 挙動互換(§7)

    func testRecentItemsNewestFirstAndDeduplicated() throws {
        let a = try makeBookFile("a.zip")
        let b = try makeBookFile("b.zip")
        store.noteOpened(path: a)
        store.noteOpened(path: b)
        store.noteOpened(path: a)
        XCTAssertEqual(store.recentBookPaths(), [a, b])
    }

    func testSavedPageFromRecentAndLastPages() async throws {
        let a = try makeBookFile("a.zip")
        defaults.set(true, forKey: "AlwaysRememberLastPage")
        store.noteOpened(path: a)
        store.noteClosed(path: a, pageIndex: 42)
        XCTAssertEqual(store.savedPage(forPath: a)?.page, 42)
        let recent = await store.mostRecentExistingBook()
        XCTAssertEqual(recent?.page, 42)
    }

    func testNoteOpenedPreservesSavedPageForRestore() throws {
        // 開き直しで履歴を作り直しても保存ページを失わない(仕様書 §4.1.2 手順 7-8)
        let a = try makeBookFile("a.zip")
        store.noteClosed(path: a, pageIndex: 42)
        store.noteOpened(path: a)
        XCTAssertEqual(store.savedPage(forPath: a)?.page, 42)
        XCTAssertEqual(store.recentBookPaths(), [a])
    }

    func testPagePathRoundTripsWithSavedPage() throws {
        let a = try makeBookFile("a.zip")
        defaults.set(true, forKey: "AlwaysRememberLastPage")
        store.noteClosed(path: a, pageIndex: 42, pagePath: "inner.zip/p043.png")
        let saved = store.savedPage(forPath: a)
        XCTAssertEqual(saved?.page, 42)
        XCTAssertEqual(saved?.pagePath, "inner.zip/p043.png")
        store.noteOpened(path: a)
        XCTAssertEqual(store.savedPage(forPath: a)?.pagePath, "inner.zip/p043.png")
    }

    func testPageZeroIsNotRemembered() throws {
        // page==0 は「復帰なし」と不可分(仕様書 §7.3)
        let a = try makeBookFile("a.zip")
        defaults.set(true, forKey: "AlwaysRememberLastPage")
        store.noteClosed(path: a, pageIndex: 0)
        XCTAssertNil(store.savedPage(forPath: a)?.page)
    }

    func testEvictedBookRestoreFollowsFlagAtCloseTime() throws {
        // 一覧から外れた本の復元可否は「閉じた時点」の AlwaysRememberLastPage で
        // 決まる(旧 LastPages の write-time 意味論 §7.3)。後から切り替えても
        // 過去の記録の扱いは変わらない
        defaults.set(1, forKey: "OpenRecentLimit")
        let a = try makeBookFile("a.zip")
        let b = try makeBookFile("b.zip")
        let c = try makeBookFile("c.zip")

        // OFF のまま閉じた a: 後から ON にしても復元されない
        store.noteClosed(path: a, pageIndex: 42)
        store.noteOpened(path: c)  // a が一覧から外れる(limit 1)
        defaults.set(true, forKey: "AlwaysRememberLastPage")
        XCTAssertNil(store.savedPage(forPath: a))

        // ON で閉じた b: 後から OFF にしても復元される
        store.noteClosed(path: b, pageIndex: 7)
        store.noteOpened(path: c)  // b が一覧から外れる
        defaults.set(false, forKey: "AlwaysRememberLastPage")
        XCTAssertEqual(store.savedPage(forPath: b)?.page, 7)
    }

    func testRecentsSkipDeletedBooks() async throws {
        // 消えた本は一覧・最後の本から飛ばす(旧 §7.2)。一覧自体は保持し、
        // ドライブ再接続などで実体が戻れば再び現れる。実在確認はメインアクター外
        // (existingRecentBookPaths)で行い、同期の recentBookPaths はその結果を映す
        let a = try makeBookFile("a.zip")
        let b = try makeBookFile("b.zip")
        store.noteOpened(path: b)
        store.noteOpened(path: a)  // a が最新
        try FileManager.default.removeItem(atPath: a)
        let afterDelete = await store.existingRecentBookPaths()
        XCTAssertEqual(afterDelete, [b])
        XCTAssertEqual(store.recentBookPaths(), [b], "同期一覧は前回の確認結果を映す")
        let recent = await store.mostRecentExistingBook()
        XCTAssertEqual(recent?.path, b, "消えた本を飛ばして次の実在する本へ")
        try Data("x".utf8).write(to: URL(fileURLWithPath: a))  // 復活
        let afterRestore = await store.existingRecentBookPaths()
        XCTAssertEqual(afterRestore, [a, b])
    }

    func testRelocationFollowsMovedBook() throws {
        // 本を移動しても URL ブックマークで状態を追跡し、一覧も付け替える
        let a = try makeBookFile("moved.zip")
        store.noteClosed(path: a, pageIndex: 5)
        store.save(displayName: "moved.zip", path: a,
                   settings: .init(readMode: nil, sortMode: nil, marks: PageMarks(),
                                   bookmarks: [.init(name: "x", pageIndex: 2)]))
        let newDir = tempDir.appendingPathComponent("elsewhere")
        try FileManager.default.createDirectory(at: newDir, withIntermediateDirectories: true)
        let newPath = newDir.appendingPathComponent("moved.zip")
            .resolvingSymlinksInPath().path
        try FileManager.default.moveItem(atPath: a, toPath: newPath)

        // 新しいストアインスタンス(メモリキャッシュなし)で新パスを参照
        let fresh = BookHistoryStore(defaults: defaults, directory: stateDir)
        let settings = fresh.settings(displayName: "moved.zip", path: newPath)
        XCTAssertEqual(settings?.bookmarks.first?.pageIndex, 2, "状態が追跡されること")
        XCTAssertEqual(fresh.recentBookPaths(), [newPath], "一覧も付け替わること")
        XCTAssertEqual(fresh.savedPage(forPath: newPath)?.page, 5)
    }

    func testFailedRelocationPreservesOriginalAndRetriesWhenWritable() throws {
        let oldPath = try makeBookFile("relocation.zip")
        store.noteClosed(path: oldPath, pageIndex: 5)
        store.save(displayName: "relocation.zip", path: oldPath,
                   settings: .init(readMode: nil, sortMode: nil, marks: PageMarks(),
                                   bookmarks: [.init(name: "keep", pageIndex: 2)]))
        let oldStateURL = try stateFileURL()
        let original = try Data(contentsOf: oldStateURL)
        let newDir = tempDir.appendingPathComponent("destination")
        try FileManager.default.createDirectory(at: newDir, withIntermediateDirectories: true)
        let newPath = newDir.appendingPathComponent("relocation.zip").resolvingSymlinksInPath().path
        try FileManager.default.moveItem(atPath: oldPath, toPath: newPath)

        // 0バイトは PersistedFile が absent と扱う。所有者の immutable flag で
        // 新規書込だけを失敗させ、旧ファイルの削除は可能な状態を作る。
        let digest = SHA256.hash(data: Data(newPath.utf8)).map { String(format: "%02x", $0) }.joined()
        let destination = stateDir.appendingPathComponent("\(digest).json")
        try Data().write(to: destination)
        try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: destination.path)
        defer { try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: destination.path) }

        let fresh = BookHistoryStore(defaults: defaults, directory: stateDir)
        let restored = fresh.settings(displayName: "relocation.zip", path: newPath)
        XCTAssertEqual(restored?.bookmarks.first?.name, "keep")
        XCTAssertEqual(fresh.savedPage(forPath: newPath)?.page, 5)
        XCTAssertEqual(try? Data(contentsOf: oldStateURL), original,
                       "新しい状態を書けなかったら旧バイトを削除しない")
        XCTAssertEqual(try Data(contentsOf: destination).count, 0)

        try FileManager.default.setAttributes([.immutable: false], ofItemAtPath: destination.path)
        _ = fresh.settings(displayName: "relocation.zip", path: newPath)
        let reopened = BookHistoryStore(defaults: defaults, directory: stateDir)
        XCTAssertEqual(reopened.settings(displayName: "relocation.zip", path: newPath)?
            .bookmarks.first?.name, "keep", "同じセッションで再試行し、再起動後も残る")
        XCTAssertEqual(reopened.savedPage(forPath: newPath)?.page, 5)
        XCTAssertFalse(FileManager.default.fileExists(atPath: oldStateURL.path),
                       "新しい状態を保存できてから旧ファイルを削除する")
    }

    /// 同じパスへ別ファイルが置かれた(再ダウンロード・原子的保存)後の保存では、
    /// ブックマークを今のファイルへ作り直す。古いままだと移動後に再配置できない(仕様書 §7)
    func testBookmarkFollowsFileReplacedAtSamePathInLaterSession() throws {
        let oldPath = try makeBookFile("replaced.zip")
        store.save(displayName: "replaced.zip", path: oldPath,
                   settings: .init(readMode: nil, sortMode: nil, marks: PageMarks(),
                                   bookmarks: [.init(name: "keep", pageIndex: 3)]))
        try Data("replacement".utf8).write(to: URL(fileURLWithPath: oldPath), options: .atomic)

        // 次のセッションで読み続けて保存する
        let nextSession = BookHistoryStore(defaults: defaults, directory: stateDir)
        nextSession.noteClosed(path: oldPath, pageIndex: 4)
        nextSession.save(displayName: "replaced.zip", path: oldPath,
                         settings: .init(readMode: nil, sortMode: nil, marks: PageMarks(),
                                         bookmarks: [.init(name: "keep", pageIndex: 3)]))

        let newDir = tempDir.appendingPathComponent("moved-after-replace")
        try FileManager.default.createDirectory(at: newDir, withIntermediateDirectories: true)
        let newPath = newDir.appendingPathComponent("replaced.zip").resolvingSymlinksInPath().path
        try FileManager.default.moveItem(atPath: oldPath, toPath: newPath)

        let fresh = BookHistoryStore(defaults: defaults, directory: stateDir)
        XCTAssertEqual(fresh.settings(displayName: "replaced.zip", path: newPath)?
            .bookmarks.first?.name, "keep", "差替え後のファイルを指すブックマークで再配置する")
        XCTAssertEqual(fresh.savedPage(forPath: newPath)?.page, 4)
    }

    @MainActor
    private final class TestClock {
        var value: TimeInterval = 100
    }

    /// 開いたまま同じパスのファイルが差し替わっても、以後の保存がブックマークを作り直す(仕様書 §7)
    func testBookmarkFollowsFileReplacedDuringSession() throws {
        let clock = TestClock()
        let session = BookHistoryStore(defaults: defaults, directory: stateDir, now: { clock.value })
        let oldPath = try makeBookFile("live.zip")
        let settings = SavedBookSettings(readMode: nil, sortMode: nil, marks: PageMarks(),
                                         bookmarks: [.init(name: "live", pageIndex: 2)])
        session.save(displayName: "live.zip", path: oldPath, settings: settings)
        XCTAssertEqual(session.urlBookmarkCreationCount, 1)

        try Data("replacement".utf8).write(to: URL(fileURLWithPath: oldPath), options: .atomic)
        clock.value += BookHistoryStore.bookmarkRecheckInterval
        session.noteClosed(path: oldPath, pageIndex: 6)
        session.save(displayName: "live.zip", path: oldPath, settings: settings)
        XCTAssertEqual(session.urlBookmarkCreationCount, 2, "同一性が変わったら作り直す")

        let newDir = tempDir.appendingPathComponent("moved-live")
        try FileManager.default.createDirectory(at: newDir, withIntermediateDirectories: true)
        let newPath = newDir.appendingPathComponent("live.zip").resolvingSymlinksInPath().path
        try FileManager.default.moveItem(atPath: oldPath, toPath: newPath)

        let fresh = BookHistoryStore(defaults: defaults, directory: stateDir)
        XCTAssertEqual(fresh.settings(displayName: "live.zip", path: newPath)?
            .bookmarks.first?.name, "live")
        XCTAssertEqual(fresh.savedPage(forPath: newPath)?.page, 6)
    }

    /// 同じファイルのままなら、保存のたびに URL ブックマークを作り直さない。
    /// 同一性の確認も間隔内は省き、開き直しでは間隔を待たずに確かめる
    func testRepeatedSavesDoNotRecreateBookmarkForSameFile() throws {
        let clock = TestClock()
        let session = BookHistoryStore(defaults: defaults, directory: stateDir, now: { clock.value })
        let path = try makeBookFile("steady.zip")
        for page in 1...5 {
            session.noteClosedReflow(path: path, spineIndex: 0, progression: Double(page) / 10)
            clock.value += 2
        }
        XCTAssertEqual(session.urlBookmarkCreationCount, 1, "同じファイルなら最初の 1 回だけ作る")

        clock.value += BookHistoryStore.bookmarkRecheckInterval
        session.noteClosedReflow(path: path, spineIndex: 0, progression: 0.9)
        XCTAssertEqual(session.urlBookmarkCreationCount, 1, "確認しても同じファイルなら作り直さない")

        try Data("replacement".utf8).write(to: URL(fileURLWithPath: path), options: .atomic)
        session.noteOpened(path: path)
        session.noteClosedReflow(path: path, spineIndex: 1, progression: 0.1)
        XCTAssertEqual(session.urlBookmarkCreationCount, 2, "開き直した本は次の保存で確かめる")
    }

    /// 届かないファイル(外れたボリューム・消えたファイル)では、ブックマークの作成も同一性の
    /// 確認も保存のたびに繰り返さず、間隔ごとに 1 回までにする
    func testUnreachableFileDoesNotRetryBookmarkOnEverySave() throws {
        let path = try makeBookFile("gone.zip")
        store.save(displayName: "gone.zip", path: path,
                   settings: .init(readMode: nil, sortMode: nil, marks: PageMarks(),
                                   bookmarks: [.init(name: "kept", pageIndex: 1)]))
        try FileManager.default.removeItem(atPath: path)

        let clock = TestClock()
        let session = BookHistoryStore(defaults: defaults, directory: stateDir, now: { clock.value })
        for page in 1...5 {
            session.noteClosedReflow(path: path, spineIndex: 0, progression: Double(page) / 10)
        }
        XCTAssertEqual(session.urlBookmarkAttemptCount, 1, "作れなかった後は間隔内に試み直さない")

        clock.value += BookHistoryStore.bookmarkRecheckInterval
        session.noteClosedReflow(path: path, spineIndex: 0, progression: 0.9)
        XCTAssertEqual(session.urlBookmarkAttemptCount, 1, "ファイルが無いうちは確認だけで作成を試みない")

        try Data("back".utf8).write(to: URL(fileURLWithPath: path))
        clock.value += BookHistoryStore.bookmarkRecheckInterval
        session.noteClosedReflow(path: path, spineIndex: 1, progression: 0.1)
        XCTAssertEqual(session.urlBookmarkAttemptCount, 2, "読めるようになったら作り直す")
        XCTAssertEqual(session.urlBookmarkCreationCount, 1)
    }

    /// 空になって消えた状態を作り直すときは、間隔内でもブックマークをすぐ付ける
    /// (付け損ねると、その後に保存が無いまま移動した本を再配置できない)
    func testRecreatedStateGetsBookmarkImmediately() throws {
        let clock = TestClock()
        let session = BookHistoryStore(defaults: defaults, directory: stateDir, now: { clock.value })
        let path = try makeBookFile("recreated.zip")
        func save(_ bookmarks: [PageBookmark]) {
            session.save(displayName: "recreated.zip", path: path,
                         settings: .init(readMode: nil, sortMode: nil, marks: PageMarks(),
                                         bookmarks: bookmarks))
        }
        save([.init(name: "first", pageIndex: 1)])
        save([])  // 中身が空になり状態ファイルごと消える
        save([.init(name: "again", pageIndex: 2)])
        XCTAssertEqual(session.urlBookmarkCreationCount, 2)

        let newDir = tempDir.appendingPathComponent("moved-recreated")
        try FileManager.default.createDirectory(at: newDir, withIntermediateDirectories: true)
        let newPath = newDir.appendingPathComponent("recreated.zip").resolvingSymlinksInPath().path
        try FileManager.default.moveItem(atPath: path, toPath: newPath)
        let fresh = BookHistoryStore(defaults: defaults, directory: stateDir)
        XCTAssertEqual(fresh.settings(displayName: "recreated.zip", path: newPath)?
            .bookmarks.first?.name, "again")
    }

    /// 新規の本(既存状態と同名でない)の初回オープンは、再配置の高コスト全走査を
    /// 回避する(ファイル名索引で O(1) 判定。cooViewer-3ri)
    func testNewBookOpenSkipsRelocationScan() throws {
        for name in ["alpha.zip", "beta.zip", "gamma.zip"] {
            let p = try makeBookFile(name)
            store.save(displayName: name, path: p,
                       settings: .init(readMode: nil, sortMode: nil, marks: PageMarks(),
                                       bookmarks: [.init(name: "b", pageIndex: 1)]))
        }
        let baseline = store.relocateFullScanCount
        _ = store.settings(displayName: "brandnew.zip",
                           path: "\(tempDir.path)/brandnew.zip")
        _ = store.settings(displayName: "another.zip",
                           path: "\(tempDir.path)/another.zip")
        XCTAssertEqual(store.relocateFullScanCount, baseline,
                       "新規ファイル名の本は再配置全走査をしない")
    }

    /// 既存状態と同名の本(移動の可能性)は再配置の走査を通る(取りこぼさない)
    func testSameNameBookTriggersRelocationScan() throws {
        let p = try makeBookFile("dup.zip")
        store.save(displayName: "dup.zip", path: p,
                   settings: .init(readMode: nil, sortMode: nil, marks: PageMarks(),
                                   bookmarks: [.init(name: "b", pageIndex: 1)]))
        let baseline = store.relocateFullScanCount
        _ = store.settings(displayName: "dup.zip",
                           path: "\(tempDir.path)/other/dup.zip")
        XCTAssertEqual(store.relocateFullScanCount, baseline + 1,
                       "同名の本は移動候補として走査する(false negative を出さない)")
    }

    /// 同名の状態があっても、読み直すのはその名前の状態だけにする(索引を作る最初の 1 巡は全件)
    func testSameNameMissReadsOnlyTheStatesOfThatName() throws {
        func save(_ name: String, in folder: String) throws {
            try FileManager.default.createDirectory(at: tempDir.appendingPathComponent(folder),
                                                    withIntermediateDirectories: true)
            let path = try makeBookFile("\(folder)/\(name)")
            store.save(displayName: name, path: path,
                       settings: .init(readMode: nil, sortMode: nil, marks: PageMarks(),
                                       bookmarks: [.init(name: folder, pageIndex: 1)]))
        }
        for index in 0..<6 { try save("volume\(index).zip", in: "series") }
        try save("01.zip", in: "a")
        try save("01.zip", in: "b")

        let session = BookHistoryStore(defaults: defaults, directory: stateDir)
        XCTAssertNil(session.settings(displayName: "new.zip", path: "\(tempDir.path)/new.zip"))
        XCTAssertEqual(session.relocationReadCount, 8, "索引は最初の参照ミスで一度だけ全件から作る")
        XCTAssertNil(session.settings(displayName: "01.zip", path: "\(tempDir.path)/c/01.zip"))
        XCTAssertEqual(session.relocationReadCount, 8 + 2, "同名の 2 件だけを確かめる")
        XCTAssertNil(session.settings(displayName: "other.zip", path: "\(tempDir.path)/other.zip"))
        XCTAssertEqual(session.relocationReadCount, 8 + 2)
    }

    /// 索引を作った後に保存した本も、パスのハッシュと違う名前の状態ファイルも、移動先から見つかる
    func testRelocationFindsStatesSavedAfterTheIndexAndFilesWithOtherNames() throws {
        func bookmarks(_ name: String) -> SavedBookSettings {
            .init(readMode: nil, sortMode: nil, marks: PageMarks(), bookmarks: [.init(name: name, pageIndex: 1)])
        }
        let renamed = try makeBookFile("renamed-state.zip")
        store.save(displayName: "renamed-state.zip", path: renamed, settings: bookmarks("renamed"))
        let stateFile = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: stateDir, includingPropertiesForKeys: nil)
            .first { $0.pathExtension == "json" && $0.lastPathComponent != "recents.json" })
        try FileManager.default.moveItem(at: stateFile, to: stateDir.appendingPathComponent("copied.json"))

        let session = BookHistoryStore(defaults: defaults, directory: stateDir)
        XCTAssertNil(session.settings(displayName: "new.zip", path: "\(tempDir.path)/new.zip"))  // 索引を作る
        let late = try makeBookFile("late.zip")
        session.save(displayName: "late.zip", path: late, settings: bookmarks("late"))

        let moved = tempDir.appendingPathComponent("moved")
        try FileManager.default.createDirectory(at: moved, withIntermediateDirectories: true)
        for (path, name) in [(renamed, "renamed"), (late, "late")] {
            let target = moved.appendingPathComponent((path as NSString).lastPathComponent)
            try FileManager.default.moveItem(atPath: path, toPath: target.path)
            XCTAssertEqual(session.settings(displayName: name, path: target.path)?.bookmarks.first?.name, name)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: stateDir.appendingPathComponent("copied.json").path))
    }

    /// 状態ファイルの名前になる鍵の文字列。1 バイトでも変わると SHA-256 の名前が変わり、保存済みの
    /// しおりと位置が見つからなくなる。期待値は正規化の関数を使わず、C の realpath と綴りから組み立てる
    private func historyKeyCases() throws -> [(raw: String, expected: String)] {
        let manager = FileManager.default
        try manager.createDirectory(at: tempDir.appendingPathComponent("real/sub"), withIntermediateDirectories: true)
        let real = String(cString: try XCTUnwrap(realpath(tempDir.path, nil)))
        try manager.createSymbolicLink(atPath: tempDir.path + "/link", withDestinationPath: real + "/real")
        for name in ["本 1.zip", "outer.zip"] {
            try Data("x".utf8).write(to: tempDir.appendingPathComponent("real/\(name)"))
        }
        // 一時フォルダは /var/… で、実体は /private/var/…。在るファイルは /private を除いた形が鍵になる
        let short = real.hasPrefix("/private/") ? String(real.dropFirst("/private".count)) : real
        let member = "\(ArchiveEPUBReference.scheme):\(short)/link/outer.zip/0123abcd/%E5%B0%8F%E8%AA%AC%201.epub"
        let privateMember = "\(ArchiveEPUBReference.scheme):\(real)/real/outer.zip/0123abcd/n.epub"
        return [
            (short + "/real/本 1.zip", short + "/real/本 1.zip"),
            (real + "/real/本 1.zip", short + "/real/本 1.zip"),
            (short + "/link/本 1.zip", short + "/real/本 1.zip"),
            (real + "/link/本 1.zip", short + "/real/本 1.zip"),
            (short + "/real/sub/../本 1.zip", short + "/real/本 1.zip"),
            (short + "/link/", short + "/real"),
            // 無いファイルは渡された綴りのまま(リンクも /private も解決しない)
            (short + "/link/none.zip", short + "/link/none.zip"),
            (real + "/real/none.zip", real + "/real/none.zip"),
            // 書庫内の EPUB は版(#以降)だけを落とし、外側の書庫のパスも名前の符号化も触らない
            (member, member),
            (member + "#deadbeef", member),
            (privateMember + "#deadbeef", privateMember),
        ]
    }

    func testStateFileIsNamedAfterTheResolvedPath() throws {
        for (index, (raw, expected)) in try historyKeyCases().enumerated() {
            let directory = stateDir.appendingPathComponent("case\(index)")
            let session = BookHistoryStore(defaults: defaults, directory: directory)
            session.noteClosed(path: raw, pageIndex: 3)
            let digest = SHA256.hash(data: Data(expected.utf8)).map { String(format: "%02x", $0) }.joined()
            let files = try FileManager.default.contentsOfDirectory(atPath: directory.path)
            XCTAssertEqual(Set(files), [digest + ".json", "recents.json"], raw)
            XCTAssertEqual(session.recentPaths(), [expected], raw)
            XCTAssertEqual(BookHistoryStore(defaults: defaults, directory: directory)
                .savedPage(forPath: expected, inRecents: true)?.page, 3, raw)
        }
    }

    /// 先に作って持ち回る鍵も、作る場所に依らず同じ文字列になる
    func testHistoryKeyEqualsTheNameOfTheStateFile() async throws {
        let cases = try historyKeyCases()
        for (raw, expected) in cases {
            XCTAssertEqual(BookHistoryKey(resolving: raw).path, expected)
            let resolved = await BookHistoryKey.resolve(for: raw)
            XCTAssertEqual(resolved.path, expected)
        }
        let file = EPUBHistoryKeys(resolving: URL(fileURLWithPath: cases[1].raw))
        XCTAssertEqual([file.state.path, file.file.path], [cases[1].expected, cases[1].expected])
        // 書庫内の EPUB: 状態は 1 冊ずつの鍵、最近の一覧はリンクを解決した外側の書庫
        let member = try XCTUnwrap(cases.first { $0.raw.contains("/link/outer.zip/") && $0.raw.hasSuffix("#deadbeef") })
        let keys = await EPUBHistoryKeys.resolve(for: try XCTUnwrap(URL(string: member.raw)))
        XCTAssertEqual(keys.state.path, member.expected)
        XCTAssertEqual(keys.file.path, cases[1].expected.replacingOccurrences(of: "本 1.zip", with: "outer.zip"))
    }

    /// 開いている間に本のファイルが消えると、その場で解決した綴りは変わり得る(/private が残る)。
    /// 開いたときの鍵で保存すれば、同じ状態ファイルに書く
    func testKeyMadeAtOpeningKeepsTheStateFileAfterTheBookDisappears() throws {
        let path = String(cString: try XCTUnwrap(realpath(makeBookFile("gone.zip"), nil)))
        let key = BookHistoryKey(resolving: path)
        store.saveImageBook(key: key, snapshot: .init(displayName: "gone.zip", pageIndex: 1, pagePath: nil,
            settings: .init(readMode: nil, sortMode: nil, marks: PageMarks(), bookmarks: [])))
        try FileManager.default.removeItem(atPath: path)
        store.saveImageBook(key: key, snapshot: .init(displayName: "gone.zip", pageIndex: 4, pagePath: nil,
            settings: .init(readMode: nil, sortMode: nil, marks: PageMarks(), bookmarks: [])))
        XCTAssertEqual(store.savedPage(forKey: key, inRecents: true)?.page, 4)
        XCTAssertEqual(store.recentPaths(), [key.path])
    }

    func testReconciledIndexFollowsPagePath() {
        func entry(_ path: String) -> PageEntry {
            PageEntry(id: 0, name: (path as NSString).lastPathComponent,
                      pathInBook: path, fileURL: nil,
                      creationDate: nil, modificationDate: nil)
        }
        let entries = [entry("a.png"), entry("b.png"), entry("c.png")]
        XCTAssertEqual(BookHistoryStore.reconciledIndex(
            saved: 1, pagePath: "b.png", entries: entries), 1)
        XCTAssertEqual(BookHistoryStore.reconciledIndex(
            saved: 2, pagePath: "b.png", entries: entries), 1)
        XCTAssertEqual(BookHistoryStore.reconciledIndex(
            saved: 2, pagePath: "gone.png", entries: entries), 2)
        XCTAssertEqual(BookHistoryStore.reconciledIndex(
            saved: 2, pagePath: nil, entries: entries), 2)
    }

    func testBookmarksRoundTrip() throws {
        let a = try makeBookFile("book.zip")
        let settings = SavedBookSettings(
            readMode: nil, sortMode: nil, marks: PageMarks(),
            bookmarks: [.init(name: "p5", pageIndex: 4, pagePath: "ch1/p005.png")])
        store.save(displayName: "book.zip", path: a, settings: settings)
        let loaded = store.settings(displayName: "book.zip", path: a)
        XCTAssertEqual(loaded?.bookmarks,
                       [.init(name: "p5", pageIndex: 4, pagePath: "ch1/p005.png")])
    }

    func testBookmarksSavedEvenWithoutRememberBookSettings() throws {
        // RememberBookSettings=NO でも bookmarks は保存(仕様書 §7.1)
        let a = try makeBookFile("book.zip")
        defaults.set(false, forKey: "RememberBookSettings")
        store.save(displayName: "book.zip", path: a,
                   settings: .init(readMode: .leftToRightSpread, sortMode: nil,
                                   marks: PageMarks(),
                                   bookmarks: [.init(name: "x", pageIndex: 1)]))
        let loaded = store.settings(displayName: "book.zip", path: a)
        XCTAssertEqual(loaded?.bookmarks.count, 1)
        XCTAssertNil(loaded?.readMode)  // remember=NO なので保存されない
    }

    func testRememberBookSettingsPersistsModes() throws {
        let a = try makeBookFile("book.zip")
        defaults.set(true, forKey: "RememberBookSettings")
        var marks = PageMarks()
        marks.setForcedSingle(2)
        store.save(displayName: "book.zip", path: a,
                   settings: .init(readMode: .leftToRightSpread, sortMode: .shuffle,
                                   marks: marks, bookmarks: []))
        let loaded = store.settings(displayName: "book.zip", path: a)
        XCTAssertEqual(loaded?.readMode, .leftToRightSpread)
        XCTAssertEqual(loaded?.sortMode, .shuffle)
        XCTAssertEqual(loaded?.marks.legacyArray, ["3"])
    }

    func testEmptySettingsRemovesStateFile() throws {
        let a = try makeBookFile("book.zip")
        store.save(displayName: "book.zip", path: a,
                   settings: .init(readMode: nil, sortMode: nil, marks: PageMarks(),
                                   bookmarks: [.init(name: "x", pageIndex: 1)]))
        store.save(displayName: "book.zip", path: a,
                   settings: .init(readMode: nil, sortMode: nil, marks: PageMarks(),
                                   bookmarks: []))
        XCTAssertNil(store.settings(displayName: "book.zip", path: a))
        let files = (try? FileManager.default.contentsOfDirectory(
            at: stateDir, includingPropertiesForKeys: nil)) ?? []
        XCTAssertTrue(files.filter { $0.lastPathComponent != "recents.json" }.isEmpty,
                      "実内容が空になった状態ファイルは消えること")
    }

    func testStatePersistsAcrossStoreInstances() throws {
        // メモリキャッシュではなくファイルに永続化されていること
        let a = try makeBookFile("book.zip")
        store.noteClosed(path: a, pageIndex: 7)
        store.save(displayName: "book.zip", path: a,
                   settings: .init(readMode: nil, sortMode: nil, marks: PageMarks(),
                                   bookmarks: [.init(name: "b", pageIndex: 3)]))
        let fresh = BookHistoryStore(defaults: defaults, directory: stateDir)
        XCTAssertEqual(fresh.savedPage(forPath: a)?.page, 7)
        XCTAssertEqual(fresh.settings(displayName: "book.zip", path: a)?
            .bookmarks.first?.pageIndex, 3)
    }

    // MARK: - 旧形式からの一括インポート(§13.5 v2)

    func testMigrationConvertsLegacyData() throws {
        let a = try makeBookFile("a.zip")
        let b = try makeBookFile("b.zip")
        // 旧 BookSettings: しおりは 1 始まり文字列、readMode/marks 付き
        defaults.set([
            "a.zip": [
                "temppath": a,
                "readMode": 2,
                "sortMode": 0,
                "marks": ["3", "5-6"],
                "bookmarks": [
                    ["name": "章 1", "page": "5", "path": "ch1/p005.png"],
                    ["name": "章 2", "page": "12"],
                ],
            ],
        ], forKey: "BookSettings")
        // 旧 LastPages(0 始まり)と RecentItems(先頭最新。page は Recents 優先)
        defaults.set([["temppath": a, "page": 10, "pagepath": "ch1/p011.png"]],
                     forKey: "LastPages")
        defaults.set([
            ["temppath": b, "page": 3],
            ["temppath": a, "page": 20],
        ], forKey: "RecentItems")

        store.migrateLegacyDataIfNeeded()

        // しおり: 1 始まり文字列 → 0 始まり Int
        let settings = store.settings(displayName: "a.zip", path: a)
        XCTAssertEqual(settings?.bookmarks, [
            .init(name: "章 1", pageIndex: 4, pagePath: "ch1/p005.png"),
            .init(name: "章 2", pageIndex: 11),
        ])
        XCTAssertEqual(settings?.readMode, ReadMode(rawValue: 2))
        XCTAssertEqual(settings?.marks.legacyArray, ["3", "5-6"])
        // 保存ページ: RecentItems の値が LastPages を上書き(旧探索順の再現)
        XCTAssertEqual(store.savedPage(forPath: a)?.page, 20)
        XCTAssertEqual(store.savedPage(forPath: b)?.page, 3)
        // 最近の一覧の並びを維持
        XCTAssertEqual(store.recentBookPaths(), [b, a])
        // 旧キーは凍結保持(1.x 用に消さない)
        XCTAssertNotNil(defaults.dictionary(forKey: "BookSettings"))
        XCTAssertNotNil(defaults.array(forKey: "RecentItems"))
    }

    func testMigrationRunsOnlyOnce() throws {
        let a = try makeBookFile("a.zip")
        defaults.set([["temppath": a, "page": 5]], forKey: "RecentItems")
        store.migrateLegacyDataIfNeeded()
        XCTAssertEqual(store.savedPage(forPath: a)?.page, 5)

        // 2 回目は旧データを読み直さない(新ストアの値が上書きされない)
        store.noteClosed(path: a, pageIndex: 9)
        store.migrateLegacyDataIfNeeded()
        XCTAssertEqual(store.savedPage(forPath: a)?.page, 9)
    }

    func testMigrationMergesDuplicatePathEntriesDeterministically() throws {
        // 同じパスへ解決する複数キーはフィールド単位でマージし、
        // しおりのない後発エントリがしおりを消さないこと
        let a = try makeBookFile("dup.zip")
        defaults.set([
            "dup.zip": [
                "temppath": a,
                "bookmarks": [["name": "keep", "page": "3"]],
            ],
            "dup.zip#2": [
                "temppath": a,
                "readMode": 1,
            ],
        ], forKey: "BookSettings")
        store.migrateLegacyDataIfNeeded()
        let settings = store.settings(displayName: "dup.zip", path: a)
        XCTAssertEqual(settings?.bookmarks, [.init(name: "keep", pageIndex: 2)],
                       "しおりが空エントリに上書きされないこと")
        XCTAssertEqual(settings?.readMode, ReadMode(rawValue: 1))
    }

    func testMigrationDeduplicatesDuplicateRecentPaths() throws {
        // 壊れた RecentItems が同一パスへ collapse しても(例: 全件 temppath='null.rar')
        // recents とページ状態に重複を残さず、最初=最新のエントリを採用する(cooViewer-0pk)
        let a = try makeBookFile("dup-recent.zip")
        defaults.set([
            ["temppath": a, "page": 20],   // offset 0 = 最新
            ["temppath": a, "page": 5],
            ["temppath": a, "page": 8],
        ], forKey: "RecentItems")
        store.migrateLegacyDataIfNeeded()
        // 一覧は 1 件へ集約(重複しない)
        XCTAssertEqual(store.recentBookPaths(), [a])
        // ページは最初=最新の 20(以前は最後=最古が上書きしていた)
        XCTAssertEqual(store.savedPage(forPath: a)?.page, 20)
    }

    func testMigrationImportsLastPagesAsRememberedBeyondRecents() throws {
        // LastPages にある=閉じた時点で AlwaysRememberLastPage が ON だった本。
        // 一覧に載っていなくてもグローバル設定に関係なく復元できること
        let a = try makeBookFile("old.zip")
        defaults.set([["temppath": a, "page": 15]], forKey: "LastPages")
        store.migrateLegacyDataIfNeeded()
        defaults.set(false, forKey: "AlwaysRememberLastPage")
        XCTAssertEqual(store.savedPage(forPath: a)?.page, 15)
    }

    func testMigrationHandlesDisplayNameCollisionSuffix() throws {
        let a = try makeBookFile("same.zip")
        defaults.set([
            "same.zip#2": [
                "temppath": a,
                "bookmarks": [["name": "x", "page": "2"]],
            ],
        ], forKey: "BookSettings")
        store.migrateLegacyDataIfNeeded()
        XCTAssertEqual(store.settings(displayName: "same.zip", path: a)?
            .bookmarks, [.init(name: "x", pageIndex: 1)])
    }

    // MARK: - リフロー EPUB しおり(仕様書 §4.7、設計書 §2.4)

    func testReflowBookmarksRoundTripWithoutRecentsGate() throws {
        let path = try makeBookFile("novel.epub")
        store.noteReflowBookmarks(path: path, bookmarks: [
            ("第一章", 0, 0.25, "ch1"),
            ("第二章", 2, 0.75, nil),
        ])
        XCTAssertTrue(store.recentBookPaths().isEmpty,
                      "しおり保存だけで recents を更新しない")

        let fresh = BookHistoryStore(defaults: defaults, directory: stateDir)
        let restored = fresh.savedReflowBookmarks(forPath: path)
        XCTAssertEqual(restored.count, 2)
        XCTAssertEqual(restored[0].name, "第一章")
        XCTAssertEqual(restored[0].spineIndex, 0)
        XCTAssertEqual(restored[0].progression, 0.25, accuracy: 0.0001)
        XCTAssertEqual(restored[0].idref, "ch1")
        XCTAssertEqual(restored[1].name, "第二章")
        XCTAssertEqual(restored[1].spineIndex, 2)
        XCTAssertEqual(restored[1].progression, 0.75, accuracy: 0.0001)
        XCTAssertNil(restored[1].idref)
    }

    func testClearingOnlyReflowBookmarksDropsOrphanedCensus() throws {
        let path = try makeBookFile("novel.epub")
        store.noteReflowBookmarks(
            path: path, bookmarks: [("第一章", 0, 0.25, "ch1")])
        store.noteReflowCensus(path: path, metricsKey: "m", counts: [2, 3],
                               releaseIdentifier: nil)
        store.noteReflowCensus(path: path, metricsKey: "wide", counts: [1, 2],
                               releaseIdentifier: nil)
        XCTAssertNotNil(store.savedReflowCensus(forPath: path))

        store.noteReflowBookmarks(path: path, bookmarks: [])
        XCTAssertTrue(store.savedReflowBookmarks(forPath: path).isEmpty)
        XCTAssertNil(store.savedReflowCensus(forPath: path))
        XCTAssertNil(store.savedReflowCensus(forPath: path, metricsKey: "m"))
        XCTAssertNil(store.savedReflowCensus(forPath: path, metricsKey: "wide"))
        let fresh = BookHistoryStore(defaults: defaults, directory: stateDir)
        XCTAssertTrue(fresh.savedReflowBookmarks(forPath: path).isEmpty)
        XCTAssertNil(fresh.savedReflowCensus(forPath: path))
    }

    /// 表示メトリクス別 census は 3 件の MRU とし、同じキーの再計測を
    /// 更新・先頭移動して再起動後も保つ(cooViewer-oxr.45、設計書 §2.4)
    func testReflowCensusRecordsCapDeduplicateAndRoundTrip() throws {
        let path = try makeBookFile("novel.epub")
        store.noteClosedReflow(path: path, spineIndex: 1, progression: 0.5,
                               forceRememberBeyondRecents: true)
        store.noteReflowCensus(path: path, metricsKey: "m1", counts: [1],
                               releaseIdentifier: "r1")
        store.noteReflowCensus(path: path, metricsKey: "m2", counts: [2],
                               releaseIdentifier: "r2")
        store.noteReflowCensus(path: path, metricsKey: "m3", counts: [3],
                               releaseIdentifier: "r3")
        store.noteReflowCensus(path: path, metricsKey: "m4", counts: [4],
                               releaseIdentifier: "r4")
        store.noteReflowCensus(path: path, metricsKey: "m2", counts: [20, 21],
                               releaseIdentifier: "r2-new")

        let fresh = BookHistoryStore(defaults: defaults, directory: stateDir)
        let newest = try XCTUnwrap(fresh.savedReflowCensus(forPath: path))
        XCTAssertEqual(newest.metricsKey, "m2")
        XCTAssertEqual(newest.counts, [20, 21])
        XCTAssertEqual(newest.releaseIdentifier, "r2-new")
        XCTAssertNotNil(fresh.savedReflowCensus(forPath: path, metricsKey: "m4"))
        XCTAssertNotNil(fresh.savedReflowCensus(forPath: path, metricsKey: "m3"))
        XCTAssertNil(fresh.savedReflowCensus(forPath: path, metricsKey: "m1"))

        let object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(contentsOf: stateFileURL()))
                as? [String: Any])
        let records = try XCTUnwrap(object["censusRecords"] as? [[String: Any]])
        XCTAssertEqual(records.compactMap { $0["metricsKey"] as? String },
                       ["m2", "m4", "m3"])
        let mirror = try XCTUnwrap(object["lastCensus"] as? [String: Any])
        XCTAssertEqual(mirror["metricsKey"] as? String, "m2")
    }

    /// censusRecords 導入前の lastCensus だけの JSON を 1 件の MRU として読み、
    /// 次の保存でも失わない(cooViewer-oxr.45、設計書 §2.4)
    func testLegacyLastCensusDecodesIntoRecords() throws {
        let path = try makeBookFile("legacy.epub")
        store.noteClosedReflow(path: path, spineIndex: 1, progression: 0.5,
                               forceRememberBeyondRecents: true)
        store.noteReflowCensus(path: path, metricsKey: "legacy", counts: [5, 6],
                               releaseIdentifier: "old")
        let url = try stateFileURL()
        var object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(contentsOf: url))
                as? [String: Any])
        object.removeValue(forKey: "censusRecords")
        try JSONSerialization.data(withJSONObject: object).write(to: url, options: .atomic)

        let fresh = BookHistoryStore(defaults: defaults, directory: stateDir)
        let legacy = try XCTUnwrap(
            fresh.savedReflowCensus(forPath: path, metricsKey: "legacy"))
        XCTAssertEqual(legacy.counts, [5, 6])
        fresh.noteReflowCensus(path: path, metricsKey: "new", counts: [7],
                               releaseIdentifier: "new")

        let reopened = BookHistoryStore(defaults: defaults, directory: stateDir)
        XCTAssertEqual(reopened.savedReflowCensus(forPath: path)?.metricsKey, "new")
        XCTAssertNotNil(
            reopened.savedReflowCensus(forPath: path, metricsKey: "legacy"))
        let migrated = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(contentsOf: url))
                as? [String: Any])
        let records = try XCTUnwrap(migrated["censusRecords"] as? [[String: Any]])
        XCTAssertEqual(records.compactMap { $0["metricsKey"] as? String },
                       ["new", "legacy"])
    }

    func testReflowBookmarksMissingFromOldJSONDecodesAsEmpty() throws {
        let path = try makeBookFile("novel.epub")
        defaults.set(true, forKey: "RememberBookSettings")
        store.noteReflowColumnMode(path: path, columnMode: 2)
        store.noteReflowBookmarks(
            path: path, bookmarks: [("第一章", 0, 0.25, "ch1")])
        let url = try stateFileURL()
        var object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(contentsOf: url))
                as? [String: Any])
        object.removeValue(forKey: "reflowBookmarks")
        try JSONSerialization.data(withJSONObject: object).write(
            to: url, options: .atomic)

        let fresh = BookHistoryStore(defaults: defaults, directory: stateDir)
        XCTAssertTrue(fresh.savedReflowBookmarks(forPath: path).isEmpty)
        XCTAssertEqual(fresh.savedReflowColumnMode(forPath: path), 2,
                       "旧 JSON 全体の decode が成功すること")
    }

    // MARK: - 一過性の読み取り失敗で状態を潰さない(cooViewer-iuj)

    /// stateDir 内の非 recents 状態ファイル URL(private stateURL を避ける)
    private func stateFileURL() throws -> URL {
        let files = try FileManager.default.contentsOfDirectory(
            at: stateDir, includingPropertiesForKeys: nil)
        return try XCTUnwrap(files.first { $0.pathExtension == "json"
            && $0.lastPathComponent != "recents.json" })
    }

    func testUnreadableStateFileIsNotOverwrittenOnClose() throws {
        let a = try makeBookFile("a.zip")
        store.save(displayName: "a.zip", path: a,
                   settings: .init(readMode: nil, sortMode: nil, marks: PageMarks(),
                                   bookmarks: [.init(name: "mark", pageIndex: 5)]))
        let url = try stateFileURL()
        let garbage = Data("garbage".utf8)
        try garbage.write(to: url)
        // 別ストア(=別プロセス相当。読みキャッシュ前)で在るのに読めない状態を再現
        let fresh = BookHistoryStore(defaults: defaults, directory: stateDir)
        fresh.noteClosed(path: a, pageIndex: 0)  // 旧なら isEmpty で削除
        fresh.save(displayName: "a.zip", path: a,
                   settings: .init(readMode: nil, sortMode: nil, marks: PageMarks(),
                                   bookmarks: []))  // 旧なら空で上書き
        // ファイルは存在し、中身は garbage のまま(削除も上書きもされない)
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        XCTAssertEqual(try Data(contentsOf: url), garbage)
    }

    func testUnreadableStateFileSelfHealsForReads() throws {
        let a = try makeBookFile("a.zip")
        defaults.set(true, forKey: "AlwaysRememberLastPage")
        store.noteClosed(path: a, pageIndex: 42)
        let url = try stateFileURL()
        let good = try Data(contentsOf: url)
        // 破損 → 読めないので settings/savedPage は nil(復元しない=安全側)
        let fresh = BookHistoryStore(defaults: defaults, directory: stateDir)
        try Data("garbage".utf8).write(to: url)
        XCTAssertNil(fresh.savedPage(forPath: a))
        // 正バイト復旧 → 別ストアで読み直せる(unreadable を負キャッシュしない)
        try good.write(to: url)
        let healed = BookHistoryStore(defaults: defaults, directory: stateDir)
        XCTAssertEqual(healed.savedPage(forPath: a)?.page, 42)
    }

    func testUnreadableThenRecoveredStillSuppressesWrite() throws {
        let a = try makeBookFile("a.zip")
        defaults.set(true, forKey: "AlwaysRememberLastPage")
        store.noteClosed(path: a, pageIndex: 42)
        let url = try stateFileURL()
        let good = try Data(contentsOf: url)
        let fresh = BookHistoryStore(defaults: defaults, directory: stateDir)
        try Data("garbage".utf8).write(to: url)
        _ = fresh.savedPage(forPath: a)   // 読み → unreadableObserved に記録
        try good.write(to: url)           // 回復
        fresh.noteClosed(path: a, pageIndex: 3)  // 同セッションは書込抑止継続
        // 別ストアで読むと元の 42 のまま(回復後もその session は書かない)
        let other = BookHistoryStore(defaults: defaults, directory: stateDir)
        XCTAssertEqual(other.savedPage(forPath: a)?.page, 42)
    }

    func testStateVersionMismatchIsNotOverwritten() throws {
        let a = try makeBookFile("a.zip")
        defaults.set(true, forKey: "AlwaysRememberLastPage")
        store.noteClosed(path: a, pageIndex: 42)
        let url = try stateFileURL()
        // BookState としてデコード可・version のみ未来
        let future = Data(#"{"version":3,"path":"\#(a)","marks":[],"bookmarks":[]}"#.utf8)
        try future.write(to: url)
        let fresh = BookHistoryStore(defaults: defaults, directory: stateDir)
        XCTAssertNil(fresh.savedPage(forPath: a))  // 未知版は復元しない
        fresh.noteClosed(path: a, pageIndex: 0)
        fresh.save(displayName: "a.zip", path: a,
                   settings: .init(readMode: nil, sortMode: nil, marks: PageMarks(),
                                   bookmarks: []))
        XCTAssertEqual(try Data(contentsOf: url), future)  // 上書きしていない
    }

    func testUnreadableRecentsIsNotClobbered() throws {
        let a = try makeBookFile("a.zip")
        let b = try makeBookFile("b.zip")
        store.noteOpened(path: a)
        store.noteOpened(path: b)
        let recentsURL = stateDir.appendingPathComponent("recents.json")
        let garbage = Data("garbage".utf8)
        try garbage.write(to: recentsURL)
        let fresh = BookHistoryStore(defaults: defaults, directory: stateDir)
        XCTAssertEqual(fresh.recentBookPaths(), [])  // 読めない → 空(復元しない)
        let c = try makeBookFile("c.zip")
        fresh.noteOpened(path: c)  // touchRecents → writeRecents は拒否
        XCTAssertEqual(try Data(contentsOf: recentsURL), garbage)  // 潰していない
    }
}
