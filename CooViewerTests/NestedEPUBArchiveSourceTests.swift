import AppKit
import Foundation
import Washi
import XCTest

@testable import cooViewer

/// 書庫内固定レイアウト EPUB の合本取り込み(cooViewer-c6s.14)を検証する。
/// 既存の書庫/PDF 回帰は NestedArchiveSourceTests が担当し、ここでは EPUB の
/// 画像ページとリフローの代理ページ、暗号化祖先下のメモリ経路を検証する。
final class NestedEPUBArchiveSourceTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = try TestFixtures.makeTempDir()
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: tempDir)
    }

    /// 幅をページ内容のマーカーとして使う。
    private func png(width: Int) -> Data {
        TestFixtures.pngData(width: width, height: 60)
    }

    private func zipData(_ entries: [(String, Data)]) -> Data {
        TestFixtures.storedZip(entries: entries.map { (Array($0.0.utf8), $0.1) })
    }

    private func writeZip(named name: String, _ entries: [(String, Data)]) throws -> URL {
        let url = tempDir.appendingPathComponent(name)
        try zipData(entries).write(to: url)
        return url
    }

    private let containerXML = """
        <?xml version="1.0" encoding="UTF-8"?>
        <container version="1.0"
                   xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
          <rootfiles>
            <rootfile full-path="OEBPS/package.opf"
                      media-type="application/oebps-package+xml"/>
          </rootfiles>
        </container>
        """

    private func pageXHTML(image: String) -> String {
        """
        <?xml version="1.0" encoding="UTF-8"?>
        <html xmlns="http://www.w3.org/1999/xhtml">
        <head><title>page</title>
        <meta name="viewport" content="width=1200, height=1920"/></head>
        <body><div><img src="images/\(image)" alt=""/></div></body>
        </html>
        """
    }

    /// Scripts/make-sample-epub.py の FXL 漫画部分と同じ構造を、テスト用の
    /// 幅マーカー画像 2 枚で最小化した EPUB フィクスチャ。
    private func fixedLayoutEPUBData(widths: [Int]) -> Data {
        let manifest = widths.indices.map { index in
            let page = index + 1
            return """
                <item id="p\(page)" href="p\(String(format: "%03d", page)).xhtml"
                      media-type="application/xhtml+xml"/>
                <item id="i\(page)" href="images/p\(String(format: "%03d", page)).png"
                      media-type="image/png"/>
                """
        }.joined(separator: "\n")
        let spine = widths.indices.map { index in
            "<itemref idref=\"p\(index + 1)\"/>"
        }.joined(separator: "\n")
        let package = """
            <?xml version="1.0" encoding="UTF-8"?>
            <package xmlns="http://www.idpf.org/2007/opf" version="3.0"
                     unique-identifier="uid">
              <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
                <dc:identifier id="uid">urn:uuid:nested-fxl-test</dc:identifier>
                <dc:title>書庫内 FXL テスト</dc:title>
                <dc:language>ja</dc:language>
                <meta property="dcterms:modified">2026-09-02T00:00:00Z</meta>
                <meta property="rendition:layout">pre-paginated</meta>
              </metadata>
              <manifest>
            \(manifest)
              </manifest>
              <spine page-progression-direction="rtl">
            \(spine)
              </spine>
            </package>
            """
        var entries: [(String, Data)] = [
            ("mimetype", Data("application/epub+zip".utf8)),
            ("META-INF/container.xml", Data(containerXML.utf8)),
            ("OEBPS/package.opf", Data(package.utf8)),
        ]
        for (index, width) in widths.enumerated() {
            let name = String(format: "p%03d", index + 1)
            entries.append(("OEBPS/\(name).xhtml",
                            Data(pageXHTML(image: "\(name).png").utf8)))
            entries.append(("OEBPS/images/\(name).png", png(width: width)))
        }
        return zipData(entries)
    }

    private func reflowEPUBData() -> Data {
        let package = """
            <?xml version="1.0" encoding="UTF-8"?>
            <package xmlns="http://www.idpf.org/2007/opf" version="3.0"
                     unique-identifier="uid">
              <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
                <dc:identifier id="uid">urn:uuid:nested-reflow-test</dc:identifier>
                <dc:title>書庫内リフローテスト</dc:title>
                <dc:language>ja</dc:language>
                <meta property="dcterms:modified">2026-09-02T00:00:00Z</meta>
              </metadata>
              <manifest>
                <item id="chapter" href="chapter.xhtml"
                      media-type="application/xhtml+xml"/>
                <item id="ending" href="ending.xhtml" media-type="application/xhtml+xml"/>
              </manifest>
              <spine><itemref idref="chapter"/><itemref idref="ending"/></spine>
            </package>
            """
        let chapter = """
            <?xml version="1.0" encoding="UTF-8"?>
            <html xmlns="http://www.w3.org/1999/xhtml">
            <head><title>本文</title></head><body><p>リフロー本文</p></body>
            </html>
            """
        return zipData([
            ("mimetype", Data("application/epub+zip".utf8)),
            ("META-INF/container.xml", Data(containerXML.utf8)),
            ("OEBPS/package.opf", Data(package.utf8)),
            ("OEBPS/chapter.xhtml", Data(chapter.utf8)),
            ("OEBPS/ending.xhtml", Data(chapter.utf8)),
        ])
    }

    /// 画像 + FXL EPUB + 画像が列挙順のまま 1 冊になり、EPUB の spine 枚数と
    /// 画像内容が保たれること。id 規則も既存のネスト書庫/PDF と同じであること。
    func testFixedLayoutEPUBPagesInterleaveInArchiveOrder() async throws {
        let url = try writeZip(named: "nested-fxl.zip", [
            ("00.avifs", png(width: 40)),
            ("comic.epub", fixedLayoutEPUBData(widths: [41, 42])),
            ("10.avifs", png(width: 43)),
        ])
        let source = try ArchiveSource(url: url)
        let entries = try await source.entries()

        XCTAssertEqual(entries.map(\.pathInBook), [
            "00.avifs", "comic.epub/000000", "comic.epub/000001", "10.avifs",
        ])
        XCTAssertEqual(entries.map(\.id), [0, 1_000_000, 1_000_001, 2])
        for (entry, width) in zip(entries, [40, 41, 42, 43]) {
            let image = try await source.image(for: entry, maxPixelSize: nil)
            XCTAssertEqual(image.width, width, "\(entry.pathInBook) の画像内容")
        }
    }

    @MainActor
    func testReaderEntersNestedNovelReturnsAndRelocatesItsOwnBookmarks() async throws {
        let novel = reflowEPUBData()
        let nested = zipData([("nested/novel.epub", novel), ("nested/novel.epub", novel)])
        let outer = try writeZip(named: "outer.zip", [("00.png", png(width: 30)), ("01.zip", nested), ("02.png", png(width: 40))])
        let source = try ArchiveSource(url: outer)
        let entries = try await source.entries()
        // フォルダ合本ではフォルダ自体も1段として数える。上限内の ZIP→EPUB は開ける。
        _ = try writeZip(named: "shallow.zip", [("single.epub", novel)])
        let grouped = NestedFolderSource(folder: try FolderSource(url: tempDir, readSubFolders: false))
        let groupedEntries = try await grouped.entries()
        let groupedRef = try XCTUnwrap(groupedEntries.compactMap(\.reflowEPUBURL).first)
        let groupedBook = await grouped.preparsedReflowPublication(for: groupedRef)
        XCTAssertEqual(groupedBook?.url, groupedRef)
        XCTAssertEqual(groupedEntries.compactMap(\.reflowEPUBURL).count, 1)
        let refs = entries.compactMap(\.reflowEPUBURL)
        XCTAssertEqual(Set(refs.map(\.epubHistoryKey)).count, 2)
        XCTAssertEqual(Set(entries.map(\.pathInBook)).count, entries.count)
        let target = try XCTUnwrap(refs.first)
        let parsed = await source.preparsedReflowPublication(for: target)
        XCTAssertEqual(parsed?.url, target)
        let suite = "archive-epub-test-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsStore(defaults: defaults)
        settings.registerDefaults()
        defaults.set(1, forKey: "GoToLastPage")
        defaults.set(ReadMode.leftToRightSingle.rawValue, forKey: "ReadMode")
        let stateDir = tempDir.appendingPathComponent("history")
        let history = BookHistoryStore(defaults: defaults, directory: stateDir)
        let win = NSWindow(contentRect: NSRect(x: -20000, y: -20000, width: 700, height: 700),
                           styleMask: [.borderless], backing: .buffered, defer: false)
        let controller = ReaderWindowController(window: win, history: history, settings: settings)
        controller.workspaceNotificationCenter = NotificationCenter()
        controller.setUpContentViews(in: win)
        defer { controller.dismissEPUBMode(); controller.replaceBook(nil); win.orderOut(nil) }
        await controller.openBook(at: outer, atPage: 1, allowCollectionDrill: false).value
        let limit = ContinuousClock.now + .seconds(6)
        while controller.epubSession == nil && ContinuousClock.now < limit { try await Task.sleep(for: .milliseconds(5)) }
        let session = try XCTUnwrap(controller.epubSession)
        XCTAssertTrue(refs.contains(session.url))
        XCTAssertEqual(controller.currentBookFileURL?.path, CanonicalPath.normalize(outer.path))
        let context = try XCTUnwrap(controller.epubCollectionContext)
        XCTAssertEqual(context.entryIndex, 1)
        controller.toggleEPUBBookmark()
        XCTAssertEqual(history.savedReflowBookmarks(forPath: session.url.epubHistoryKey).count, 1)
        for other in refs where other != session.url {
            XCTAssertTrue(history.savedReflowBookmarks(forPath: other.epubHistoryKey).isEmpty)
        }
        controller.openCollectionEntry(context: context, at: 3, forward: true)
        let returning = ContinuousClock.now + .seconds(6)
        while (controller.book?.currentIndex != 3 || controller.isEPUBMode) && ContinuousClock.now < returning {
            try await Task.sleep(for: .milliseconds(5))
        }
        let book = try XCTUnwrap(controller.book)
        XCTAssertEqual(book.entries[book.currentIndex].pathInBook, "02.png")
        XCTAssertEqual(history.recentPaths(), [CanonicalPath.normalize(outer.path)])
        history.noteClosedReflow(path: session.url.epubHistoryKey, spineIndex: 1, progression: 0.65,
                                 idref: "ending", forceRememberBeyondRecents: true)
        let moved = tempDir.appendingPathComponent("renamed.zip")
        try FileManager.default.moveItem(at: outer, to: moved)
        let reopened = try ArchiveSource(url: moved)
        let movedEntries = try await reopened.entries()
        let movedRef = try XCTUnwrap(movedEntries.compactMap(\.reflowEPUBURL).first {
            $0.deletingLastPathComponent().lastPathComponent == session.url.deletingLastPathComponent().lastPathComponent
        })
        let fresh = BookHistoryStore(defaults: defaults, directory: stateDir)
        XCTAssertEqual(fresh.savedReflowBookmarks(forPath: movedRef.epubHistoryKey).count, 1)
        XCTAssertEqual(fresh.savedReflowPosition(forPath: movedRef.epubHistoryKey, inRecents: false)?.progression, 0.65)
        let reopenedWindow = NSWindow(contentRect: win.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        let reader = ReaderWindowController(window: reopenedWindow, history: fresh, settings: settings)
        reader.setUpContentViews(in: reopenedWindow)
        defer { reader.dismissEPUBMode(); reader.replaceBook(nil); reopenedWindow.orderOut(nil) }
        await reader.openBook(at: moved, atPage: 1, allowCollectionDrill: false).value
        let restoreLimit = ContinuousClock.now + .seconds(6)
        while reader.epubView?.currentLocator.spineIndex != 1 && ContinuousClock.now < restoreLimit {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(reader.epubSession?.url, movedRef)
        XCTAssertEqual(reader.epubSession?.bookmarks.count, 1)
        XCTAssertEqual(reader.epubView?.currentLocator.spineIndex, 1)
    }

    /// リフロー EPUB も、開いてから保存するまで保存先の鍵のためにメインアクターでリンクを解決しない(設計書 §7.3)。
    /// 単体のファイルと、最近の一覧だけ外側の書庫の鍵を使う書庫内の EPUB の両方で確かめる
    @MainActor
    func testOpeningAndSavingAReflowEPUBDoesNotResolveItsPathOnTheMainActor() async throws {
        let novel = tempDir.appendingPathComponent("novel.epub")
        try reflowEPUBData().write(to: novel)
        let outer = try writeZip(named: "outer.zip", [("00.png", png(width: 30)), ("n.epub", reflowEPUBData())])
        let suite = "epub-history-key-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsStore(defaults: defaults)
        settings.registerDefaults()
        defaults.set(1, forKey: "GoToLastPage")
        defaults.set(true, forKey: "RememberBookSettings")
        let states = tempDir.appendingPathComponent("states")
        for (url, page) in [(novel, nil), (outer, 1)] as [(URL, Int?)] {
            let history = BookHistoryStore(defaults: defaults, directory: states)
            let win = NSWindow(contentRect: NSRect(x: -20000, y: -20000, width: 700, height: 700),
                               styleMask: [.borderless], backing: .buffered, defer: false)
            let controller = ReaderWindowController(window: win, history: history, settings: settings)
            controller.workspaceNotificationCenter = NotificationCenter()
            controller.setUpContentViews(in: win)
            defer { controller.dismissEPUBMode(); controller.replaceBook(nil); win.orderOut(nil) }
            let resolutions = BookHistoryKey.mainThreadResolutionCount
            await controller.openBook(at: url, atPage: page, allowCollectionDrill: false).value
            let limit = ContinuousClock.now + .seconds(6)
            while controller.epubSession == nil && ContinuousClock.now < limit { try await Task.sleep(for: .milliseconds(5)) }
            let key = try XCTUnwrap(controller.epubSession).url.epubHistoryKey
            controller.toggleEPUBBookmark()
            controller.saveEPUBState()
            controller.dismissEPUBMode()
            XCTAssertEqual(BookHistoryKey.mainThreadResolutionCount - resolutions, 0, url.lastPathComponent)

            let reopened = BookHistoryStore(defaults: defaults, directory: states)
            XCTAssertEqual(reopened.savedReflowBookmarks(forPath: key).count, 1)
            XCTAssertEqual(reopened.recentPaths().first, CanonicalPath.normalize(url.path))
        }
    }

    /// 本文は書庫から必要時に読み、列挙時の平文コピーを作らない。
    func testReflowEPUBBecomesAReadableMemoryBackedPlaceholder() async throws {
        let uniqueName = "novel-\(UUID().uuidString).epub"
        let url = try writeZip(named: "nested-reflow.zip", [
            ("00.avifs", png(width: 40)),
            (uniqueName, reflowEPUBData()),
            ("10.avifs", png(width: 43)),
        ])
        let source = try ArchiveSource(url: url)
        let entries = try await source.entries()

        XCTAssertEqual(entries.map(\.name), ["00.avifs", uniqueName, "10.avifs"])
        let ref = try XCTUnwrap(entries[1].reflowEPUBURL)
        XCTAssertFalse(ref.isFileURL)
        XCTAssertEqual(ref.epubContainingFile.path, CanonicalPath.normalize(url.path))
        let book = await source.preparsedReflowPublication(for: ref)
        XCTAssertEqual(book?.url, ref)
        XCTAssertEqual(book?.readingOrder.count, 2)
        let excluded = await source.excludedChildCount()
        XCTAssertEqual(excluded, 0)

        let root = ArchiveSource.spoolRoot()
        let pidPrefix = "\(ProcessInfo.processInfo.processIdentifier)-"
        let directories = (try? FileManager.default.contentsOfDirectory(
            at: root, includingPropertiesForKeys: nil)) ?? []
        var leakedFiles: [URL] = []
        for directory in directories
            where directory.lastPathComponent.hasPrefix(pidPrefix) {
            let files = (try? FileManager.default.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: nil)) ?? []
            leakedFiles.append(contentsOf: files.filter {
                $0.lastPathComponent.hasSuffix("-\(uniqueName)")
            })
        }
        XCTAssertTrue(leakedFiles.isEmpty,
                      "リフロー EPUB が nested temp に書かれている")
    }

    /// cooViewer-id8: 棄却 EPUB は id 序数を消費せず、後続の従来型
    /// ネスト書庫は EPUB 非対応時代と同じ 1_000_000 から始まる。
    func testRejectedEPUBDoesNotConsumeNestedIDOrdinal() async throws {
        let inner = zipData([("inside.avifs", png(width: 41))])
        let url = try writeZip(named: "rejected-epub-before-archive.zip", [
            ("00.avifs", png(width: 40)),
            ("broken.epub", Data("invalid OCF".utf8)),
            ("inner.zip", inner),
        ])
        let source = try ArchiveSource(url: url)
        let entries = try await source.entries()

        XCTAssertEqual(entries.map(\.pathInBook), [
            "00.avifs", "inner.zip/inside.avifs",
        ])
        XCTAssertEqual(entries.map(\.id), [0, 1_000_000])
    }

    /// 暗号化祖先下の FXL EPUB をメモリから開き、平文 temp は作らない
    /// (cooViewer-6ax/c6s.23)。バグ探索由来の旧テストは EPUB の欠落を期待して
    /// いたが、メモリ経路の実装に伴い「取り込まれる」期待へ正当に変更した。
    func testEncryptedParentFixedLayoutEPUBOpensFromMemory() async throws {
        let epubData = fixedLayoutEPUBData(widths: [41, 42])
        let uniqueName = "secret-\(UUID().uuidString).epub"
        let stage = tempDir.appendingPathComponent("encrypted")
        try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: true)
        let imageURL = stage.appendingPathComponent("visible.avifs")
        let epubURL = stage.appendingPathComponent(uniqueName)
        let archiveURL = stage.appendingPathComponent("outer.zip")
        try png(width: 40).write(to: imageURL)
        try epubData.write(to: epubURL)

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        process.arguments = ["-j", "-P", "sesame", archiveURL.path,
                             imageURL.path, epubURL.path]
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)

        let source = try ArchiveSource(url: archiveURL)
        let encrypted = await source.isEncrypted()
        XCTAssertTrue(encrypted)
        let unlocked = await source.checkAndSetPassword("sesame")
        XCTAssertEqual(unlocked, .accepted)
        let entries = try await source.entries()
        XCTAssertEqual(entries.map(\.pathInBook), [
            "visible.avifs", "\(uniqueName)/000000", "\(uniqueName)/000001",
        ])
        XCTAssertEqual(entries.map(\.id), [0, 1_000_000, 1_000_001])
        for (entry, width) in zip(entries, [40, 41, 42]) {
            let image = try await source.image(for: entry, maxPixelSize: nil)
            XCTAssertEqual(image.width, width, "\(entry.pathInBook) の画像内容")
        }

        // source を生存させたまま spool を調べ、候補名を持つ平文 temp が無いことを
        // assert する。UUID 名なので同時実行中の別テストとは衝突しない。
        let root = ArchiveSource.spoolRoot()
        let pidPrefix = "\(ProcessInfo.processInfo.processIdentifier)-"
        let directories = (try? FileManager.default.contentsOfDirectory(
            at: root, includingPropertiesForKeys: nil)) ?? []
        var leakedFiles: [URL] = []
        for directory in directories
            where directory.lastPathComponent.hasPrefix(pidPrefix) {
            let files = (try? FileManager.default.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: nil)) ?? []
            leakedFiles.append(contentsOf: files.filter {
                $0.lastPathComponent.hasSuffix("-\(uniqueName)")
            })
        }
        XCTAssertTrue(leakedFiles.isEmpty,
                      "暗号化祖先下の EPUB が平文 temp に書かれている")
    }

    // c6s.23 の 256MiB 上限は注入できず、同サイズのテスト fixture は過大なので
    // 上限超テストは置かない。展開前の宣言サイズと展開後の実サイズを実装で守る。

    /// 暗号化した書庫内の本文は解錠後もメモリで開く。
    func testEncryptedParentReflowEPUBOpensWithoutTemp() async throws {
        let uniqueName = "novel-\(UUID().uuidString).epub"
        let stage = tempDir.appendingPathComponent("encrypted-reflow")
        try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: true)
        let imageURL = stage.appendingPathComponent("visible.avifs")
        let epubURL = stage.appendingPathComponent(uniqueName)
        let archiveURL = stage.appendingPathComponent("outer.zip")
        try png(width: 40).write(to: imageURL)
        try reflowEPUBData().write(to: epubURL)

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        process.arguments = ["-j", "-P", "sesame", archiveURL.path,
                             imageURL.path, epubURL.path]
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)

        let source = try ArchiveSource(url: archiveURL)
        let encrypted = await source.isEncrypted()
        XCTAssertTrue(encrypted)
        let unlocked = await source.checkAndSetPassword("sesame")
        XCTAssertEqual(unlocked, .accepted)
        let entries = try await source.entries()
        XCTAssertEqual(entries.map(\.name), ["visible.avifs", uniqueName])
        let ref = try XCTUnwrap(entries[1].reflowEPUBURL)
        let publication = await source.preparsedReflowPublication(for: ref)
        XCTAssertEqual(publication?.url, ref)
        let protected = await source.containsProtectedContent()
        XCTAssertTrue(protected)

        // source を生存させたまま spool を調べ、リフロー EPUB の候補名を持つ
        // 平文 temp が無いことを固定する。UUID 名なので別テストとは衝突しない。
        let root = ArchiveSource.spoolRoot()
        let pidPrefix = "\(ProcessInfo.processInfo.processIdentifier)-"
        let directories = (try? FileManager.default.contentsOfDirectory(
            at: root, includingPropertiesForKeys: nil)) ?? []
        var leakedFiles: [URL] = []
        for directory in directories
            where directory.lastPathComponent.hasPrefix(pidPrefix) {
            let files = (try? FileManager.default.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: nil)) ?? []
            leakedFiles.append(contentsOf: files.filter {
                $0.lastPathComponent.hasSuffix("-\(uniqueName)")
            })
        }
        XCTAssertTrue(leakedFiles.isEmpty,
                      "暗号化祖先下のリフロー EPUB が平文 temp に書かれている")
    }
}
