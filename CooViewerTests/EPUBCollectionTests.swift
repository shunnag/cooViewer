import CoreGraphics
import Washi
import XCTest

@testable import cooViewer

/// コレクション(合本)内リフロー EPUB の代理ページまわり(cooViewer-4gc)。
/// - 代理ページは見開きに混ぜない(素通り・再入場防止の要)
/// - 代理ソースは表紙(なければタイトルカード)1 ページを供給する
/// - 版面余白プリセットの写像
@MainActor
final class EPUBCollectionTests: XCTestCase {
    /// reflowEPUBURL を任意のページに立てられるスタブ
    private final class PlaceholderStubSource: BookSource, @unchecked Sendable {
        let url = URL(fileURLWithPath: "/stub/collection")
        let count: Int
        let placeholderIndices: Set<Int>
        var supportsDateSort: Bool { false }

        init(count: Int, placeholderIndices: Set<Int>) {
            self.count = count
            self.placeholderIndices = placeholderIndices
        }

        func entries() async throws -> [PageEntry] {
            (0..<count).map { index in
                PageEntry(
                    id: index, name: "p\(index)", pathInBook: "p\(index)",
                    fileURL: nil, creationDate: nil, modificationDate: nil,
                    reflowEPUBURL: placeholderIndices.contains(index)
                        ? URL(fileURLWithPath: "/stub/book\(index).epub") : nil)
            }
        }

        func image(for entry: PageEntry, maxPixelSize: Int?) async throws -> CGImage {
            // 縦長(見開き候補になる寸法)
            try ImageDecoding.decode(
                TestFixtures.pngData(width: 70, height: 100),
                maxPixelSize: maxPixelSize)
        }
    }

    /// 設計書 §2.4: (ObjectIdentifier, 世代) の照合は、解放済みの別の Book と同じアドレスに
    /// 載った Book を同一視しない。世代が Book ごとに重ならないので、古い Book の世代を
    /// 持つマップ・一覧は新しい Book に一致しない
    func testEntriesGenerationNeverRepeatsAcrossBooks() {
        func makeBook(_ names: [String]) -> Book {
            let entries = names.enumerated().map { index, name in
                PageEntry(id: index, name: name, pathInBook: name, fileURL: nil,
                          creationDate: nil, modificationDate: nil)
            }
            return Book(source: StubSource(sizes: Array(repeating: CGSize(width: 70, height: 100),
                                                         count: names.count)),
                        prepared: Book.prepare(url: URL(fileURLWithPath: "/stub/book"), entries: entries,
                                               sortMode: .name, identity: .init()))
        }
        let first = makeBook(["a", "b", "c"])
        let firstGeneration = first.entriesGeneration
        let firstEntries = first.entries
        let second = makeBook(["a", "b"])
        XCTAssertNotEqual(second.entriesGeneration, firstGeneration)

        // 古い Book のアドレスへ新しい Book が載った状況: ObjectIdentifier は新しい Book と
        // 一致し、世代だけが古い Book のもの
        let staleMap = CollectionPageMap.make(
            folderPath: "/stub/book", metricsKey: "m", entries: firstEntries, counts: [:],
            bookID: ObjectIdentifier(second), entriesGeneration: firstGeneration)
        XCTAssertFalse(staleMap.matches(book: second), "別の並びで作った全体ページマップを使わない")
        let currentMap = CollectionPageMap.make(
            folderPath: "/stub/book", metricsKey: "m", entries: second.entries, counts: [:],
            bookID: ObjectIdentifier(second), entriesGeneration: second.entriesGeneration)
        XCTAssertTrue(currentMap.matches(book: second))

        let plan = CollectionThumbnailPlan.make(
            bookEntries: [], counts: [:], perBookPagesPerScreen: [:],
            metrics: EPUBScreenMetrics(viewportSize: CGSize(width: 640, height: 900),
                                       settings: EPUBReaderSettings()),
            isDark: false)
        let staleOverlay = ActiveCollectionOverlay(
            plan: plan, baseEntries: firstEntries,
            baseBookID: ObjectIdentifier(second), baseEntriesGeneration: firstGeneration)
        XCTAssertFalse(staleOverlay.matches(book: second), "別の並びで作った展開一覧を使わない")
    }

    func testCollectionContextCarriesPlaceholderIndices() async throws {
        let source = PlaceholderStubSource(count: 5, placeholderIndices: [1, 4])
        let book = try await Book.open(source: source)
        let cached = book.reflowPlaceholders
        let context = EPUBCollectionContext(folderURL: source.url, entryIndex: 1, entryCount: 5,
            readsFromLeft: false, entries: book.entries, reflowPlaceholders: cached, source: source,
            singleSetting: 0, coverSingle: false, bookmarkedPages: [])
        XCTAssertEqual(context.reflowPlaceholders.map(\.index), [1, 4])
        XCTAssertEqual(context.reflowPlaceholders.map(\.url), cached.map(\.url))
        let fallback = EPUBCollectionContext(folderURL: source.url, entryIndex: 4, entryCount: 5,
            readsFromLeft: false, entries: book.entries, source: source,
            singleSetting: 0, coverSingle: false, bookmarkedPages: [])
        XCTAssertEqual(fallback.reflowPlaceholders.map(\.index), cached.map(\.index))
        XCTAssertEqual(fallback.reflowPlaceholders.map(\.url), cached.map(\.url))
        XCTAssertEqual(book.reflowPlaceholderScanCount, 1)
    }

    func testPlaceholderNeverPairsIntoSpread() async throws {
        // 縦長 3 ページ(通常なら 0+1 が見開き)。1 が代理ページなら常に単独
        let source = PlaceholderStubSource(count: 3, placeholderIndices: [1])
        let book = try await Book.open(source: source)
        book.readMode = .rightToLeftSpread
        let first = await book.currentSpread()
        XCTAssertEqual(first.indices, [0], "代理ページは隣とペアにしない")
        book.goTo(index: 1)
        let second = await book.currentSpread()
        XCTAssertEqual(second.indices, [1], "代理ページ自体も単独表示")

        // 対照: 代理ページがなければ 0+1 が見開きになる
        let paired = try await Book.open(
            source: PlaceholderStubSource(count: 3, placeholderIndices: []))
        paired.readMode = .rightToLeftSpread
        let spread = await paired.currentSpread()
        XCTAssertEqual(spread.indices, [0, 1])
    }

    func testReflowPlaceholderSourceSuppliesCoverEntry() async throws {
        // 展開済みフォルダ形式の最小リフロー EPUB(Washi は両形式を開ける)
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("placeholder-\(UUID().uuidString).epub")
        let fm = FileManager.default
        try fm.createDirectory(
            at: root.appendingPathComponent("META-INF"),
            withIntermediateDirectories: true)
        try fm.createDirectory(
            at: root.appendingPathComponent("OEBPS"),
            withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        try "application/epub+zip".write(
            to: root.appendingPathComponent("mimetype"),
            atomically: true, encoding: .utf8)
        try """
        <?xml version="1.0"?>
        <container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
          <rootfiles>
            <rootfile full-path="OEBPS/package.opf" media-type="application/oebps-package+xml"/>
          </rootfiles>
        </container>
        """.write(to: root.appendingPathComponent("META-INF/container.xml"),
                  atomically: true, encoding: .utf8)
        try """
        <?xml version="1.0"?>
        <package xmlns="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="uid">
          <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
            <dc:identifier id="uid">test-placeholder</dc:identifier>
            <dc:title>代理ページの本</dc:title>
            <dc:language>ja</dc:language>
            <meta property="dcterms:modified">2026-08-20T00:00:00Z</meta>
          </metadata>
          <manifest>
            <item id="ch1" href="ch1.xhtml" media-type="application/xhtml+xml"/>
          </manifest>
          <spine>
            <itemref idref="ch1"/>
          </spine>
        </package>
        """.write(to: root.appendingPathComponent("OEBPS/package.opf"),
                  atomically: true, encoding: .utf8)
        try """
        <?xml version="1.0"?>
        <html xmlns="http://www.w3.org/1999/xhtml"><head><title>1</title></head>
        <body><p>本文</p></body></html>
        """.write(to: root.appendingPathComponent("OEBPS/ch1.xhtml"),
                  atomically: true, encoding: .utf8)

        let source = try await ReflowEPUBPlaceholderSource(url: root)
        let entries = try await source.entries()
        XCTAssertEqual(entries.count, 1, "代理ページは 1 ページだけ")
        XCTAssertEqual(entries[0].reflowEPUBURL, root)
        // 表紙が無い本 → タイトルカードが合成される
        let image = try await source.image(for: entries[0], maxPixelSize: nil)
        XCTAssertGreaterThan(image.width, 0)
    }

    func testThumbnailScreensMatchCensusPagination() {
        // 見開き(2 ページ/画面): 表紙 1 ページ + 5 ページ章 + 3 ページ章。
        // ラベルは全文ページ番号、奇数章は端数画面で終わる
        let screens = EPUBScreenThumbnailSource.makeScreens(
            counts: [1, 5, 3], pagesPerScreen: 2)
        XCTAssertEqual(screens.map(\.label),
                       ["1", "2-3", "4-5", "6", "7-8", "9"])
        XCTAssertEqual(screens.map(\.spineIndex), [0, 1, 1, 1, 2, 2])
        XCTAssertEqual(screens.map(\.pageInItem), [0, 0, 2, 4, 0, 2])
        // 単ページ: 1 画面 = 1 ページ
        let single = EPUBScreenThumbnailSource.makeScreens(
            counts: [1, 3], pagesPerScreen: 1)
        XCTAssertEqual(single.map(\.label), ["1", "2", "3", "4"])
    }

    func testCollectionPlanExpandsPlaceholders() {
        func entry(_ id: Int, _ name: String, epub: String? = nil) -> PageEntry {
            PageEntry(id: id, name: name, pathInBook: name, fileURL: nil,
                      creationDate: nil, modificationDate: nil,
                      reflowEPUBURL: epub.map { URL(fileURLWithPath: $0) })
        }
        let url = URL(fileURLWithPath: "/x/b.epub")
        let entries = [entry(0, "01.png"),
                       entry(1, "b.epub", epub: "/x/b.epub"),
                       entry(2, "z.png")]
        // 幅 1400 - 余白 112 = 1288 ≥ 700 → 見開き(2 ページ/画面)
        let metrics = EPUBScreenMetrics(
            viewportSize: CGSize(width: 1400, height: 900),
            settings: EPUBReaderSettings())
        XCTAssertEqual(metrics.pagesPerScreen, 2)
        let plan = CollectionThumbnailPlan.make(
            bookEntries: entries, counts: [1: [1, 3]],
            perBookPagesPerScreen: [1: 2],
            metrics: metrics, isDark: false)
        // 01.png / (表紙 1 + 2-3 + 4) / z.png = 5 セル
        XCTAssertEqual(plan.entries.map { $0.name },
                       ["01.png", "1", "2-3", "4", "z.png"])
        XCTAssertEqual(plan.targets[0],
                       CollectionThumbnailPlan.Target.bookPage(index: 0))
        XCTAssertEqual(plan.targets[1], CollectionThumbnailPlan.Target.epubScreen(
            url: url, entryIndex: 1, spineIndex: 0,
            pageInItem: 0, countInItem: 1))
        XCTAssertEqual(plan.targets[4],
                       CollectionThumbnailPlan.Target.bookPage(index: 2))
        // 実ページ→セル(展開 EPUB は先頭セル)、EPUB 内位置→セル
        XCTAssertEqual(plan.overlayIndex(forBookPage: 2), 4)
        XCTAssertEqual(plan.overlayIndex(forBookPage: 1), 1)
        XCTAssertEqual(plan.overlayIndex(forEPUB: url,
                                         spineIndex: 1, pageInItem: 2), 3)
        XCTAssertEqual(plan.overlayIndex(forEPUB: url,
                                         spineIndex: 1, pageInItem: 0), 2)
        // census が無い代理ページ(失敗・DRM)は従来どおり 1 セルのまま
        let fallback = CollectionThumbnailPlan.make(
            bookEntries: entries, counts: [:], perBookPagesPerScreen: [:],
            metrics: metrics, isDark: false)
        XCTAssertEqual(fallback.entries.count, 3)
        XCTAssertEqual(fallback.targets[1],
                       CollectionThumbnailPlan.Target.bookPage(index: 1))
    }

    func testCollectionPlanUsesPerBookPagesPerScreen() {
        func entry(_ id: Int, _ path: String) -> PageEntry {
            PageEntry(
                id: id, name: path, pathInBook: path, fileURL: nil,
                creationDate: nil, modificationDate: nil,
                reflowEPUBURL: URL(fileURLWithPath: path))
        }
        let a = URL(fileURLWithPath: "/x/a.epub")
        let b = URL(fileURLWithPath: "/x/b.epub")
        let metrics = EPUBScreenMetrics(
            viewportSize: CGSize(width: 640, height: 900),
            settings: EPUBReaderSettings())

        let plan = CollectionThumbnailPlan.make(
            bookEntries: [entry(0, a.path), entry(1, b.path)],
            counts: [0: [3], 1: [8]],
            perBookPagesPerScreen: [0: 1, 1: 2],
            metrics: metrics, isDark: false)

        XCTAssertEqual(plan.entries.count, 7)
        XCTAssertEqual(plan.perBookPagesPerScreen, [0: 1, 1: 2])
        XCTAssertEqual(Array(plan.targets.prefix(3)), [
            .epubScreen(url: a, entryIndex: 0, spineIndex: 0,
                        pageInItem: 0, countInItem: 3),
            .epubScreen(url: a, entryIndex: 0, spineIndex: 0,
                        pageInItem: 1, countInItem: 3),
            .epubScreen(url: a, entryIndex: 0, spineIndex: 0,
                        pageInItem: 2, countInItem: 3),
        ])
        XCTAssertEqual(Array(plan.targets.suffix(4)), [
            .epubScreen(url: b, entryIndex: 1, spineIndex: 0,
                        pageInItem: 0, countInItem: 8),
            .epubScreen(url: b, entryIndex: 1, spineIndex: 0,
                        pageInItem: 2, countInItem: 8),
            .epubScreen(url: b, entryIndex: 1, spineIndex: 0,
                        pageInItem: 4, countInItem: 8),
            .epubScreen(url: b, entryIndex: 1, spineIndex: 0,
                        pageInItem: 6, countInItem: 8),
        ])
    }

    func testCollectionPageMapGlobalNumbering() {
        func entry(_ id: Int, _ name: String, epub: String? = nil) -> PageEntry {
            PageEntry(id: id, name: name, pathInBook: name, fileURL: nil,
                      creationDate: nil, modificationDate: nil,
                      reflowEPUBURL: epub.map { URL(fileURLWithPath: $0) })
        }
        let url = URL(fileURLWithPath: "/x/b.epub")
        let entries = [entry(0, "01.png"),
                       entry(1, "b.epub", epub: "/x/b.epub"),
                       entry(2, "z.png"),
                       entry(3, "drm.epub", epub: "/x/drm.epub")]
        // b.epub = 表紙 1 + 本文 4 ページ。drm.epub は census 無し → 1 ページ
        let map = CollectionPageMap.make(
            folderPath: "/f", metricsKey: "k",
            entries: entries, counts: [1: [1, 4]])
        // 01.png=1 / b.epub=2..6 / z.png=7 / drm=8 → 全 8 ページ
        XCTAssertEqual(map.total, 8)
        XCTAssertEqual(map.globalStart(forEntry: 0), 0)
        XCTAssertEqual(map.globalStart(forEntry: 1), 1)
        XCTAssertEqual(map.globalStart(forEntry: 2), 6)
        XCTAssertEqual(map.globalStart(forEntry: 3), 7)
        XCTAssertEqual(map.pageCount(forEntry: 1), 5)
        // 全体ページ → ジャンプ先
        XCTAssertEqual(map.target(forGlobalPage: 0),
                       CollectionPageMap.Target.bookPage(index: 0))
        XCTAssertEqual(map.target(forGlobalPage: 1),
                       CollectionPageMap.Target.epubPage(
                           url: url, entryIndex: 1, spineIndex: 0,
                           pageInItem: 0, countInItem: 1))
        XCTAssertEqual(map.target(forGlobalPage: 3),
                       CollectionPageMap.Target.epubPage(
                           url: url, entryIndex: 1, spineIndex: 1,
                           pageInItem: 1, countInItem: 4))
        XCTAssertEqual(map.target(forGlobalPage: 6),
                       CollectionPageMap.Target.bookPage(index: 2))
        XCTAssertEqual(map.target(forGlobalPage: 7),
                       CollectionPageMap.Target.bookPage(index: 3))
        // 範囲外はクランプ
        XCTAssertEqual(map.target(forGlobalPage: 99),
                       CollectionPageMap.Target.bookPage(index: 3))
        // drm.epub は census 欠落 → 未完・欠落 index に記録(部分焼き付き防止)
        XCTAssertFalse(map.isComplete)
        XCTAssertEqual(map.missingEntries, [3])
    }

    func testCollectionPageMapAllPresentIsComplete() {
        func entry(_ id: Int, _ name: String, epub: String? = nil) -> PageEntry {
            PageEntry(id: id, name: name, pathInBook: name, fileURL: nil,
                      creationDate: nil, modificationDate: nil,
                      reflowEPUBURL: epub.map { URL(fileURLWithPath: $0) })
        }
        let entries = [entry(0, "a.epub", epub: "/x/a.epub"),
                       entry(1, "b.epub", epub: "/x/b.epub")]
        let map = CollectionPageMap.make(
            folderPath: "/f", metricsKey: "k", entries: entries,
            counts: [0: [2], 1: [3]])
        XCTAssertTrue(map.isComplete)
        XCTAssertTrue(map.missingEntries.isEmpty)
    }

    func testCollectionPageMapUsesPerBookMeasuredCounts() {
        func entry(_ id: Int, _ path: String) -> PageEntry {
            PageEntry(
                id: id, name: path, pathInBook: path, fileURL: nil,
                creationDate: nil, modificationDate: nil,
                reflowEPUBURL: URL(fileURLWithPath: path))
        }
        let a = URL(fileURLWithPath: "/x/a.epub")
        let b = URL(fileURLWithPath: "/x/b.epub")
        let map = CollectionPageMap.make(
            folderPath: "/f", metricsKey: "base",
            entries: [entry(0, a.path), entry(1, b.path)],
            counts: [0: [3], 1: [8]])

        XCTAssertEqual(map.total, 11)
        XCTAssertEqual(map.globalStart(forEntry: 0), 0)
        XCTAssertEqual(map.globalStart(forEntry: 1), 3)
        XCTAssertEqual(map.pageCount(forEntry: 0), 3)
        XCTAssertEqual(map.pageCount(forEntry: 1), 8)
        XCTAssertEqual(map.target(forGlobalPage: 2), .epubPage(
            url: a, entryIndex: 0, spineIndex: 0,
            pageInItem: 2, countInItem: 3))
        XCTAssertEqual(map.target(forGlobalPage: 3), .epubPage(
            url: b, entryIndex: 1, spineIndex: 0,
            pageInItem: 0, countInItem: 8))
        XCTAssertEqual(map.target(forGlobalPage: 10), .epubPage(
            url: b, entryIndex: 1, spineIndex: 0,
            pageInItem: 7, countInItem: 8))
        XCTAssertTrue(map.isComplete)
    }

    func testEPUBAtlasStoreScreenPlanReturnsPublicationPagesPerScreen() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("atlas-store-\(UUID().uuidString).epub")
        defer { try? FileManager.default.removeItem(at: url) }
        let container = """
        <?xml version="1.0"?>
        <container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
          <rootfiles>
            <rootfile full-path="OEBPS/package.opf" media-type="application/oebps-package+xml"/>
          </rootfiles>
        </container>
        """
        let package = """
        <?xml version="1.0"?>
        <package xmlns="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="uid">
          <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
            <dc:identifier id="uid">atlas-store-test</dc:identifier>
            <dc:title>画面計画</dc:title>
            <dc:language>ja</dc:language>
            <meta property="dcterms:modified">2026-09-03T00:00:00Z</meta>
            <meta property="rendition:spread">both</meta>
          </metadata>
          <manifest>
            <item id="ch1" href="ch1.xhtml" media-type="application/xhtml+xml"/>
          </manifest>
          <spine><itemref idref="ch1"/></spine>
        </package>
        """
        let chapter = """
        <?xml version="1.0"?>
        <html xmlns="http://www.w3.org/1999/xhtml"><head><title>1</title></head>
        <body><p>\(String(repeating: "本文。", count: 1_000))</p></body></html>
        """
        let data = TestFixtures.storedZip(entries: [
            (Array("mimetype".utf8), Data("application/epub+zip".utf8)),
            (Array("META-INF/container.xml".utf8), Data(container.utf8)),
            (Array("OEBPS/package.opf".utf8), Data(package.utf8)),
            (Array("OEBPS/ch1.xhtml".utf8), Data(chapter.utf8)),
        ])
        try data.write(to: url)
        let metrics = EPUBScreenMetrics(
            viewportSize: CGSize(width: 640, height: 900),
            settings: EPUBReaderSettings())

        let plan = await EPUBAtlasStore.shared.screenPlan(
            for: url, metrics: metrics)

        XCTAssertEqual(plan?.pagesPerScreen, 2)
        XCTAssertEqual(plan?.counts.count, 1)
        XCTAssertGreaterThan(plan?.counts.first ?? 0, 0)
    }

    func testCollectionPageMapImageEntriesNeverMissing() {
        func entry(_ id: Int, _ name: String) -> PageEntry {
            PageEntry(id: id, name: name, pathInBook: name, fileURL: nil,
                      creationDate: nil, modificationDate: nil)
        }
        // 画像のみ(reflowEPUBURL == nil): census 不在でも欠落ではない
        let entries = [entry(0, "01.png"), entry(1, "02.png")]
        let map = CollectionPageMap.make(
            folderPath: "/f", metricsKey: "k", entries: entries, counts: [:])
        XCTAssertTrue(map.isComplete)
        XCTAssertTrue(map.missingEntries.isEmpty)
    }

    func testEPUBMarginPresetsAreOrdered() {
        let narrow = ReaderWindowController.epubInsets(forMargins: 0)
        let standard = ReaderWindowController.epubInsets(forMargins: 1)
        let wide = ReaderWindowController.epubInsets(forMargins: 2)
        XCTAssertLessThan(narrow.left, standard.left)
        XCTAssertLessThan(standard.left, wide.left)
        // ノンブルの居場所(下辺)は最小でも確保する
        XCTAssertGreaterThanOrEqual(narrow.bottom, 24)
    }
}
