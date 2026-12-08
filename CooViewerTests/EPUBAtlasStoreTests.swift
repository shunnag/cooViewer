import CoreGraphics
import Foundation
import Washi
import XCTest

@testable import cooViewer

/// 解析済み publication の再利用と、同名 EPUB 差替え時のアトラス更新を検証する。
@MainActor
final class EPUBAtlasStoreTests: XCTestCase {
    func testStoreAtlasFactoryFollowsSystemEnergyPolicy() throws {
        let publication = try EPUBPublication(
            data: Self.epubData(identifier: "energy-policy", body: "本文"),
            displayURL: URL(fileURLWithPath: "/test/energy-policy.epub"))
        let atlas = EPUBOffscreenSettings.makeAtlas(publication: publication)
        defer { atlas.invalidate() }

        XCTAssertEqual(atlas.offscreenEnergyPolicy, .followSystem)
        XCTAssertTrue(atlas.publication === publication)
    }

    @MainActor
    private final class TestClock {
        var value: TimeInterval = 100
    }
    @MainActor
    private final class AtlasStub: EPUBScreenAtlasing {
        let publication: EPUBPublication
        private(set) var invalidateCount = 0
        private(set) var requestedPixelSizes: [Int] = []
        var offscreenEnergyPolicy: EPUBOffscreenEnergyPolicy = .followSystem

        init(publication: EPUBPublication) {
            self.publication = publication
        }

        func screenPlan(
            metrics: EPUBScreenMetrics
        ) async -> (counts: [Int], pagesPerScreen: Int)? {
            ([1], metrics.pagesPerScreen)
        }

        func thumbnail(spineIndex: Int, pageInItem: Int,
                       metrics: EPUBScreenMetrics, isDark: Bool,
                       maxPixelSize: Int) async -> CGImage? {
            requestedPixelSizes.append(maxPixelSize)
            return nil
        }

        func invalidate() {
            invalidateCount += 1
        }
    }

    private var metrics: EPUBScreenMetrics {
        EPUBScreenMetrics(
            viewportSize: CGSize(width: 640, height: 900),
            settings: EPUBReaderSettings())
    }

    /// 電力方針の変更は保持中の全アトラスへ届き、作り直さない(設計書 §5)
    func testApplyEnergyPolicyReachesEveryCachedAtlas() async throws {
        let directory = try TestFixtures.makeTempDir()
        defer { try? FileManager.default.removeItem(at: directory) }
        var stubs: [AtlasStub] = []
        let store = EPUBAtlasStore(makeAtlas: {
            let stub = AtlasStub(publication: $0)
            stubs.append(stub)
            return stub
        })
        for name in ["first", "second"] {
            let url = directory.appendingPathComponent("\(name).epub")
            try Self.epubData(identifier: name, body: "本文").write(to: url)
            _ = await store.screenPlan(for: url, metrics: metrics)
        }
        XCTAssertEqual(stubs.count, 2)

        store.applyEnergyPolicy(.unrestricted)
        XCTAssertEqual(stubs.map(\.offscreenEnergyPolicy), [.unrestricted, .unrestricted])
        store.applyEnergyPolicy(.followSystem)
        XCTAssertEqual(stubs.map(\.offscreenEnergyPolicy), [.followSystem, .followSystem])
        XCTAssertEqual(stubs.map(\.invalidateCount), [0, 0], "方針の変更でアトラスを捨てない")
    }

    func testArchiveContentRevisionSeparatesAtlasesAndKeepsTheReadingKey() async throws {
        let key = PasswordVault.Key.file(path: "/tmp/outer.zip").nested(entryPath: "book.epub")
        var created: [EPUBPublication] = []
        let store = EPUBAtlasStore(makeAtlas: { created.append($0); return AtlasStub(publication: $0) })
        let metrics = EPUBScreenMetrics(viewportSize: CGSize(width: 600, height: 800), settings: .init())
        var urls: [URL] = []
        for text in ["first edition", "second edition"] {
            let data = Self.epubData(identifier: "unchanged-publisher-id", body: text)
            let url = try ArchiveEPUBReference.url(key: key, occurrences: [0], data: data)
            let publication = try EPUBPublication(data: data, displayURL: url)
            _ = await store.screenPlan(for: url, metrics: metrics, preparsed: publication)
            urls.append(url)
            XCTAssertTrue(created.last === publication)
        }
        XCTAssertNotEqual(urls[0], urls[1])
        XCTAssertEqual(urls[0].epubHistoryKey, urls[1].epubHistoryKey)
        XCTAssertNotEqual(urls[0].epubCensusIdentifier("same"), urls[1].epubCensusIdentifier("same"))
        XCTAssertNotEqual(ArchiveEPUBReference.thumbnailVersion([(0, urls[0])]),
                          ArchiveEPUBReference.thumbnailVersion([(0, urls[1])]))
        let wrong = await store.screenPlan(for: urls[0], metrics: metrics, preparsed: created[1])
        XCTAssertNil(wrong)
        XCTAssertEqual(created.count, 2)
    }

    func testScreenPlanUsesMatchingPreparsedPublication() async throws {
        let directory = try TestFixtures.makeTempDir()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("book.epub")
        let alias = directory.appendingPathComponent("book-link.epub")
        try Self.epubData(identifier: "preparsed", body: "本文").write(to: url)
        try FileManager.default.createSymbolicLink(
            at: alias, withDestinationURL: url)
        let publication = try EPUBPublication(url: url, readStrategy: .alwaysCopy)
        var received: EPUBPublication?
        let store = EPUBAtlasStore(makeAtlas: {
            received = $0
            return AtlasStub(publication: $0)
        })

        let plan = await store.screenPlan(
            for: alias, metrics: metrics, preparsed: publication)

        XCTAssertEqual(plan?.counts, [1])
        XCTAssertTrue(received === publication,
                      "cooViewer-oxr.42: 正規化パスが同じ解析済みインスタンスを使う")
    }

    func testThumbnailUsesMatchingPreparsedPublication() async throws {
        let directory = try TestFixtures.makeTempDir()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("book.epub")
        try Self.epubData(identifier: "thumbnail", body: "本文").write(to: url)
        let publication = try EPUBPublication(url: url, readStrategy: .alwaysCopy)
        var received: EPUBPublication?
        let store = EPUBAtlasStore(makeAtlas: {
            received = $0
            return AtlasStub(publication: $0)
        })

        _ = await store.thumbnail(
            for: url, spineIndex: 0, pageInItem: 0,
            metrics: metrics, isDark: false, maxPixelSize: 120,
            preparsed: publication)

        XCTAssertTrue(received === publication,
                      "設計書 §2.4: サムネイル経路でも再解析しない")
    }

    /// ピクセル予算は表示倍率で補正せず、そのまま Washi へ渡す。
    func testThumbnailForwardsPixelSizeWithoutScaling() async throws {
        let url = URL(fileURLWithPath: "/test/pixel-size.epub")
        let publication = try EPUBPublication(
            data: Self.epubData(identifier: "pixel-size", body: "本文"),
            displayURL: url)
        let atlas = AtlasStub(publication: publication)
        let store = EPUBAtlasStore(makeAtlas: { _ in atlas })

        for pixels in [256, 320, 512] {
            _ = await store.thumbnail(
                for: url, spineIndex: 0, pageInItem: 0,
                metrics: metrics, isDark: false, maxPixelSize: pixels,
                preparsed: publication)
        }

        XCTAssertEqual(atlas.requestedPixelSizes, [256, 320, 512])
    }

    func testMismatchedPreparsedPublicationIsNotReused() async throws {
        let directory = try TestFixtures.makeTempDir()
        defer { try? FileManager.default.removeItem(at: directory) }
        let suppliedURL = directory.appendingPathComponent("supplied.epub")
        let requestedURL = directory.appendingPathComponent("requested.epub")
        try Self.epubData(identifier: "supplied", body: "供給元").write(to: suppliedURL)
        try Self.epubData(identifier: "requested", body: "要求先").write(to: requestedURL)
        let supplied = try EPUBPublication(
            url: suppliedURL, readStrategy: .alwaysCopy)
        var received: EPUBPublication?
        let store = EPUBAtlasStore(makeAtlas: {
            received = $0
            return AtlasStub(publication: $0)
        })

        _ = await store.screenPlan(
            for: requestedURL, metrics: metrics, preparsed: supplied)

        XCTAssertNotNil(received)
        XCTAssertFalse(received === supplied)
        XCTAssertEqual(received.map { CanonicalPath.normalize($0.url.path) },
                       CanonicalPath.normalize(requestedURL.path),
                       "正規化パスが違う publication は要求先の代用にしない")
    }

    func testReplacedFileInvalidatesAndRebuildsAfterFiveSeconds() async throws {
        let directory = try TestFixtures.makeTempDir()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("replace.epub")
        try Self.epubData(identifier: "first", body: "短い本文").write(to: url)
        let stalePublication = try EPUBPublication(
            url: url, readStrategy: .alwaysCopy)
        let clock = TestClock()
        var atlases: [AtlasStub] = []
        let store = EPUBAtlasStore(
            makeAtlas: {
                let atlas = AtlasStub(publication: $0)
                atlases.append(atlas)
                return atlas
            },
            now: { clock.value })

        _ = await store.screenPlan(
            for: url, metrics: metrics, preparsed: stalePublication)
        XCTAssertEqual(atlases.count, 1)
        XCTAssertTrue(atlases[0].publication === stalePublication)

        try Self.epubData(
            identifier: "second",
            body: String(repeating: "差替え後の長い本文。", count: 50)
        ).write(to: url, options: .atomic)
        clock.value = 104.9
        _ = await store.screenPlan(
            for: url, metrics: metrics, preparsed: stalePublication)
        XCTAssertEqual(atlases.count, 1, "5 秒未満では NAS の file identity を再検査しない")
        XCTAssertEqual(atlases[0].invalidateCount, 0)

        clock.value = 105
        _ = await store.screenPlan(
            for: url, metrics: metrics, preparsed: stalePublication)
        XCTAssertEqual(atlases.count, 2,
                       "cooViewer-oxr.66: 同名ファイルの差替え後は再構築する")
        XCTAssertEqual(atlases[0].invalidateCount, 1,
                       "差替え前のオフスクリーン資源を停止する")
        XCTAssertFalse(atlases[1].publication === stalePublication,
                       "差替え検出後は古い preparsed publication を再利用しない")

        clock.value = 110
        _ = await store.screenPlan(
            for: url, metrics: metrics, preparsed: stalePublication)
        XCTAssertEqual(atlases.count, 2, "file identity が同じなら再検査後も再利用する")
    }

    func testMemoryPressureEvictsIdleAtlases() async throws {
        let directory = try TestFixtures.makeTempDir()
        defer { try? FileManager.default.removeItem(at: directory) }
        let center = NotificationCenter()
        let pressure = MutableMemoryPressure(.normal)
        var stubs: [AtlasStub] = []
        let store = EPUBAtlasStore(
            makeAtlas: {
                let stub = AtlasStub(publication: $0)
                stubs.append(stub)
                return stub
            },
            pressure: pressure,
            center: center)
        for index in 0..<6 {
            let url = directory.appendingPathComponent("book-\(index).epub")
            try Self.epubData(identifier: "p-\(index)", body: "本文").write(to: url)
            _ = await store.screenPlan(for: url, metrics: metrics)
        }
        XCTAssertEqual(stubs.count, 6)
        XCTAssertTrue(stubs.allSatisfy { $0.invalidateCount == 0 })

        // warning で上限 4 へ縮小し、古い未使用 2 件を退避
        store.applyMemoryPressure(.warning)
        XCTAssertEqual(stubs.filter { $0.invalidateCount == 1 }.count, 2)

        // critical 通知で残り全件を退避
        pressure.memoryPressureLevel = .critical
        center.post(name: MemoryPressureMonitor.didChangeNotification, object: pressure)
        for _ in 0..<100 where stubs.filter({ $0.invalidateCount == 1 }).count < 6 {
            try? await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(stubs.filter { $0.invalidateCount == 1 }.count, 6)
    }

    /// 設計書 §5: critical(保持上限 1)で別の本の生成が同時に公開されても、受け取り前の
    /// 新しいアトラスを退避して画面計画が nil にならない。使い終えた後は残さず退避する
    func testCriticalPressureKeepsConcurrentlyPublishedAtlasesUntilCallersReceiveThem() async throws {
        let center = NotificationCenter()
        let pressure = MutableMemoryPressure(.critical)
        for _ in 0..<5 {
            var stubs: [AtlasStub] = []
            let store = EPUBAtlasStore(
                makeAtlas: {
                    let stub = AtlasStub(publication: $0)
                    stubs.append(stub)
                    return stub
                },
                pressure: pressure,
                center: center)
            let urls = (0..<2).map { URL(fileURLWithPath: "/test/critical-\($0).epub") }
            let publications = try urls.enumerated().map { index, url in
                try EPUBPublication(
                    data: Self.epubData(identifier: "critical-\(index)", body: "本文"),
                    displayURL: url)
            }
            let screenMetrics = self.metrics
            // 解析済み publication を渡して生成タスクを中断なしにし、両方の公開を
            // 各呼び出し元の再開より先に起こす
            let first = Task { await store.screenPlan(for: urls[0], metrics: screenMetrics,
                                                      preparsed: publications[0]) }
            let second = Task { await store.screenPlan(for: urls[1], metrics: screenMetrics,
                                                       preparsed: publications[1]) }
            let plans = await [first.value, second.value]

            XCTAssertNotNil(plans[0])
            XCTAssertNotNil(plans[1], "公開済みで受け取り前のアトラスを他の要求が退避しない")
            XCTAssertEqual(stubs.count, 2)
            XCTAssertEqual(stubs.map(\.invalidateCount).sorted(), [0, 1],
                           "使用後は直近の 1 冊だけを残す")
        }
    }

    /// 同じ本へ合流した要求も、先に終えた生成者の解放で退避されない(設計書 §5)
    func testCriticalPressureKeepsAtlasForJoinedCaller() async throws {
        let center = NotificationCenter()
        let pressure = MutableMemoryPressure(.critical)
        for _ in 0..<5 {
            var stubs: [AtlasStub] = []
            let store = EPUBAtlasStore(
                makeAtlas: {
                    let stub = AtlasStub(publication: $0)
                    stubs.append(stub)
                    return stub
                },
                pressure: pressure,
                center: center)
            let url = URL(fileURLWithPath: "/test/joined.epub")
            let publication = try EPUBPublication(
                data: Self.epubData(identifier: "joined", body: "本文"), displayURL: url)
            let screenMetrics = self.metrics
            let creator = Task { await store.screenPlan(for: url, metrics: screenMetrics,
                                                        preparsed: publication) }
            let joiner = Task { await store.screenPlan(for: url, metrics: screenMetrics,
                                                       preparsed: publication) }
            let plans = await [creator.value, joiner.value]

            XCTAssertNotNil(plans[0])
            XCTAssertNotNil(plans[1], "合流した要求も生成直後のアトラスを受け取る")
            XCTAssertEqual(stubs.count, 1, "同じ本の生成は 1 回に合流する")
            _ = await store.screenPlan(for: url, metrics: screenMetrics, preparsed: publication)
            XCTAssertEqual(stubs.count, 1, "連続する同じ本の要求は同じアトラスを再利用する")
            XCTAssertEqual(stubs.first?.invalidateCount, 0)
        }
    }

    /// 生成・合流で積んだ参照は使い終えると外れ、圧迫時に退避できる(設計書 §5)
    func testLoadedAtlasesBecomeEvictableAfterUse() async throws {
        let center = NotificationCenter()
        let pressure = MutableMemoryPressure(.normal)
        var stubs: [AtlasStub] = []
        let store = EPUBAtlasStore(
            makeAtlas: {
                let stub = AtlasStub(publication: $0)
                stubs.append(stub)
                return stub
            },
            pressure: pressure,
            center: center)
        let url = URL(fileURLWithPath: "/test/evictable.epub")
        let publication = try EPUBPublication(
            data: Self.epubData(identifier: "evictable", body: "本文"), displayURL: url)
        let screenMetrics = self.metrics
        let tasks = (0..<3).map { _ in
            Task { await store.screenPlan(for: url, metrics: screenMetrics, preparsed: publication) }
        }
        for task in tasks { _ = await task.value }
        XCTAssertEqual(stubs.count, 1)
        XCTAssertEqual(stubs.first?.invalidateCount, 0, "通常時は保持する")

        store.applyMemoryPressure(.critical)
        XCTAssertEqual(stubs.first?.invalidateCount, 1, "使用中の参照が残っていれば退避できない")
    }

    /// 他の EPUB テスト(EPUBOffscreenSettingsTests)も同じ最小 EPUB を使う
    nonisolated static func epubData(
        identifier: String, body: String
    ) -> Data {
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
            <dc:identifier id="uid">\(identifier)</dc:identifier>
            <dc:title>アトラス検証</dc:title>
            <dc:language>ja</dc:language>
            <meta property="dcterms:modified">2026-09-05T00:00:00Z</meta>
          </metadata>
          <manifest>
            <item id="ch1" href="ch1.xhtml" media-type="application/xhtml+xml"/>
          </manifest>
          <spine><itemref idref="ch1"/></spine>
        </package>
        """
        let chapter = """
        <?xml version="1.0"?>
        <html xmlns="http://www.w3.org/1999/xhtml">
          <head><title>1</title></head><body><p>\(body)</p></body>
        </html>
        """
        return TestFixtures.storedZip(entries: [
            (Array("mimetype".utf8), Data("application/epub+zip".utf8)),
            (Array("META-INF/container.xml".utf8), Data(container.utf8)),
            (Array("OEBPS/package.opf".utf8), Data(package.utf8)),
            (Array("OEBPS/ch1.xhtml".utf8), Data(chapter.utf8)),
        ])
    }
}
