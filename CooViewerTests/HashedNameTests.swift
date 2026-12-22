import CryptoKit
import XCTest

@testable import cooViewer

/// SHA-256 の 16 進表記はディスク上のファイル名・履歴キーになる(設計書 §5、仕様書 §7)。
/// 表記が一文字でも変わると本の状態やキャッシュを見失うため、期待値は実装から作らず
/// `shasum -a 256` で求めた文字列で固定する(cooViewer-b4xr.2)。
final class HashedNameTests: XCTestCase {
    private static let abcDigest = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
    private static let memberDigest = "6875f98a08280e4e778219676fb4edd26fda2fe6e728682259299995c591d803"
    private static let archiveHistoryKey =
        "cooviewer-archive-epub:/cooviewer-pin/outer.zip/\(memberDigest)/book.epub"

    private func archiveURL() throws -> URL {
        try ArchiveEPUBReference.url(
            key: PasswordVault.Key.file(path: "/cooviewer-pin/outer.zip").nested(entryPath: "book.epub"),
            occurrences: [0], data: Data("abc".utf8))
    }

    func testLowercaseHexMatchesKnownVectorsAndFormattedBytes() {
        XCTAssertEqual(SHA256.hash(data: Data()).lowercaseHex,
                       "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
        XCTAssertEqual(SHA256.hash(data: Data("abc".utf8)).lowercaseHex, Self.abcDigest)
        XCTAssertEqual([UInt8]().lowercaseHex, "")
        // 0x10 未満の桁落ちと大文字化を全バイト値で確かめる
        let allBytes = (0...UInt8.max).map { $0 }
        XCTAssertEqual(allBytes.lowercaseHex, allBytes.map { String(format: "%02x", $0) }.joined())
    }

    func testArchiveEPUBRevisionMatchesKnownVectors() {
        XCTAssertEqual(ArchiveEPUBReference.revision(of: Data()),
                       "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
        XCTAssertEqual(ArchiveEPUBReference.revision(of: Data("abc".utf8)), Self.abcDigest)
    }

    func testArchiveEPUBHistoryKeyIsPinned() throws {
        let url = try archiveURL()
        XCTAssertEqual(url.epubHistoryKey, Self.archiveHistoryKey)
        XCTAssertEqual(url.absoluteString, Self.archiveHistoryKey + "#" + Self.abcDigest)
    }

    func testArchiveEPUBThumbnailVersionIsPinned() throws {
        XCTAssertEqual(ArchiveEPUBReference.thumbnailVersion([(index: 0, url: try archiveURL())]),
                       "#epub:1e36a659842f9c4bde2f9a989422e9df6d336f7a4a2c67ee7591053ab3f93e72")
        XCTAssertEqual(ArchiveEPUBReference.thumbnailVersion([]), "")
    }

    /// 実ファイルと書庫内 EPUB の両方の状態ファイル名。どちらも存在しないパスで、
    /// 一時フォルダの名前に左右されない
    @MainActor
    func testBookStateFileNamesArePinned() throws {
        let suiteName = "test.cooViewer.hashed-name-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let root = try TestFixtures.makeTempDir()
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: root)
        }
        let expected = [
            "/cooviewer-pin/book.zip":
                "ea7f089336551b0f20ca79bd33b47cae3ff6285e8d071e6a592db0f500b4e109.json",
            Self.archiveHistoryKey:
                "4c282cfc424f77b15803e45dc5bc8a388b1d734d38efab4c47969ba402789c06.json",
        ]
        for (index, (path, fileName)) in expected.enumerated() {
            let directory = root.appendingPathComponent("BookStates-\(index)")
            let store = BookHistoryStore(defaults: defaults, directory: directory)
            store.noteClosed(path: path, pageIndex: 5)
            let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
            XCTAssertEqual(names.filter { $0 != "recents.json" }, [fileName], path)
        }
    }

    func testThumbnailDirectoryNameIsPinned() {
        let root = URL(fileURLWithPath: "/cooviewer-pin/Thumbnails")
        XCTAssertEqual(
            ThumbnailCache.diskDirectory(for: "epub:/cooviewer-pin/book.epub#12x2#1.0#1#", under: root).lastPathComponent,
            "k-885c32a12dfb113a249da356d0c03c50c23c022a8944d2440a51990ac70a5a54")
    }

    func testSuperResolutionCacheFileNameIsPinned() {
        let root = URL(fileURLWithPath: "/cooviewer-pin/SuperRes")
        XCTAssertEqual(
            MLSuperResolver.cacheFileURL(for: "book|80x120|sr4|cs:test", at: root).lastPathComponent,
            "2d5c714e82cfccaddcb2a75292e0b35da23fe6dc96655e33b0eba9cb07025dde.heic")
    }

    /// ICC の中身は OS が持つため、文字列ではなく別の書式化で求めた値と比べる
    func testDisplayColorIdentityMatchesFormattedDigest() throws {
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.displayP3))
        let data = try XCTUnwrap(space.copyICCData() as Data?)
        XCTAssertEqual(DisplayColorTarget.identity(space),
                       SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined())
    }
}
