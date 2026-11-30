import CryptoKit
import Foundation
import KaitoKit
import os
import XCTest
@testable import cooViewer

/// ヘッダ暗号化書庫(RAR5 -hp / 7z -mhe / StuffIt X の暗号化カタログ)を本番の ArchiveSource と
/// KaitoKit で開き、パスワード要求・拒否・解錠後のページ取得までを確かめる(cooViewer-p2r1)。
///
/// 書庫の出所(CooViewerTests/Fixtures、SHA-256):
/// - header-encrypted-hp.rar(30dbadbf…3843): このプロジェクトが RAR 7.23 を書き込み専用の
///   道具として使い `rar a -ma5 -hpsecret -ep` で作成。中身は自作の単色 PNG 2 枚
///   (p0.png 6×8 赤、p1.png 7×9 青)。第三者の内容は含まない。
/// - header-encrypted-mhe.7z(471047c2…57da): 同じ PNG 2 枚を 7-Zip 26.06 の
///   `7zz a -t7z -mhe=on -psecret` で作成。
/// - kaitokit-header-encrypted-method3.rar(ba3fe9c2…f943): KaitoKit v0.23.0 の
///   Tests/Fixtures/rar5/header_encrypted_method3.rar.b64 を復号したもの(KaitoKit が生成、MIT)。
///   中身は自作テキスト a.txt / b.txt だけで、パスワード "secret" は KaitoKit の
///   RAR5CheckedInFixtureTests で確認した。
/// - kaitokit-stuffitx-catalog65536.sitx(44a414db…1d6c): KaitoKit v0.23.0 の
///   Tests/Fixtures/stuffitx-kdf/catalog65536.sitx.b64 を復号したもの(自作 p2 writer の生成物、
///   MIT。KaitoKit の Tests/Fixtures/NOTICE 参照)。カタログは暗号化され、どのパスワードでも
///   鍵導出の仕事量上限(limitExceeded)で止まる。正しいパスワードで開ける StuffIt X の
///   暗号化カタログは KaitoKit も同梱していないため、解錠後の経路は RAR5 / 7z で確かめる。
final class HeaderEncryptedArchiveTests: XCTestCase {
    /// 書庫内 PNG の SHA-256(p0.png、p1.png)と画素寸法
    private static let pageDigests = [
        "8a0f4980ec9e983c164d04481515adf483a547714ed7b98696823db2bf541656",
        "4a61f6e2d423224ac64050924e250e7ef0bb2ae241c664be2ca0152f607e61a3",
    ]
    private static let pageSizes = [(6, 8), (7, 9)]

    private func fixture(_ name: String) throws -> URL {
        let url = URL(fileURLWithPath: name)
        return try XCTUnwrap(Bundle(for: Self.self).url(
            forResource: url.deletingPathExtension().lastPathComponent, withExtension: url.pathExtension))
    }

    func testRAR5HeaderEncryptedArchiveUnlocksAndDecodesPages() async throws {
        try await assertHeaderLockedArchiveUnlocks(fixture("header-encrypted-hp.rar"))
    }

    func testSevenZipHeaderEncryptedArchiveUnlocksAndDecodesPages() async throws {
        try await assertHeaderLockedArchiveUnlocks(fixture("header-encrypted-mhe.7z"))
    }

    /// KaitoKit 同梱の RAR5 -hp(テキストのみ)。解錠の可否までを確かめ、画像がないため本は空になる。
    func testKaitoKitRAR5HeaderEncryptedFixtureUnlocks() async throws {
        let url = try fixture("kaitokit-header-encrypted-method3.rar")
        let source = try ArchiveSource(url: url, persistenceKey: .file(path: url.path))
        let encrypted = await source.isEncrypted()
        XCTAssertTrue(encrypted)
        let wrong = await source.checkAndSetPassword("wrong")
        XCTAssertEqual(wrong, .rejected)
        let accepted = await source.checkAndSetPassword("secret")
        XCTAssertEqual(accepted, .accepted)
        let pages = try await source.entries()
        XCTAssertTrue(pages.isEmpty, "テキストだけの書庫は解錠後も画像ページを持たない")
        let protected = await source.containsProtectedContent()
        XCTAssertTrue(protected)
    }

    /// StuffIt X の暗号化カタログで鍵導出が上限を超える書庫は、パスワードの正否を判定できないため
    /// 「誤パスワード」にせず unreadable を返す(設計書 §2.4、cooViewer-3tfd)。
    func testStuffItXEncryptedCatalogOverKDFLimitIsUnreadableNotRejected() async throws {
        let url = try fixture("kaitokit-stuffitx-catalog65536.sitx")
        ArchiveEngineDiagnostics.resetForTesting()
        let source = try ArchiveSource(url: url, persistenceKey: .file(path: url.path))
        let encrypted = await source.isEncrypted()
        XCTAssertTrue(encrypted)
        let locked = try await source.entries()
        XCTAssertTrue(locked.isEmpty)
        for password in ["x", "password"] {
            let check = await source.checkAndSetPassword(password)
            XCTAssertEqual(check, .unreadable, password)
        }
        let after = try await source.entries()
        XCTAssertTrue(after.isEmpty)
        let stillLocked = await source.isEncrypted()
        XCTAssertTrue(stillLocked)
        XCTAssertEqual(ArchiveEngineDiagnostics.snapshot().mmapRetryCount, 0, "読取上限は mmap の失敗として再試行しない")
    }

    /// 解錠の再オープンが読取上限で失敗した場合、ファイル入力(mmap)とメモリ入力のどちらでも
    /// unreadable を返し、試行ごとのオープンは一回で終える(cooViewer-3tfd、cooViewer-p2r1)。
    func testHeaderUnlockLimitExceededIsUnreadableForFileAndMemoryInput() async throws {
        let dir = try TestFixtures.makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("limit.7z")
        try Data("stub".utf8).write(to: url)
        let calls = OSAllocatedUnfairLock(initialState: [String?]())
        let open: @Sendable (String?) throws -> (any ArchiveEngine)? = { password in
            calls.withLock { $0.append(password) }
            guard password != nil else { throw KaitoError.passwordRequired }
            throw KaitoError.limitExceeded("KDF work")
        }
        let factory = ArchiveEngineFactory(
            openFileWithPassword: { _, _, _, password in try open(password) },
            openDataWithPassword: { _, _, _, password in try open(password) })
        ArchiveEngineDiagnostics.resetForTesting()
        let fileSource = try ArchiveSource(url: url, persistenceKey: .file(path: url.path), engineFactory: factory)
        let memorySource = try ArchiveSource(data: Data([0]), name: "limit.7z", nestingDepth: 0,
                                             unlocker: NestedUnlocker(),
                                             persistenceKey: .file(path: "/synthetic/limit.7z"),
                                             engineFactory: factory)
        for source in [fileSource, memorySource] {
            calls.withLock { $0.removeAll() }
            let encrypted = await source.isEncrypted()
            XCTAssertTrue(encrypted)
            let check = await source.checkAndSetPassword("secret")
            XCTAssertEqual(check, .unreadable)
            XCTAssertEqual(calls.withLock { $0 }, ["secret"])
            let pages = try await source.entries()
            XCTAssertTrue(pages.isEmpty)
        }
        XCTAssertEqual(ArchiveEngineDiagnostics.snapshot().mmapRetryCount, 0)
    }

    private func assertHeaderLockedArchiveUnlocks(_ url: URL, file: StaticString = #filePath,
                                                  line: UInt = #line) async throws {
        let source = try ArchiveSource(url: url, persistenceKey: .file(path: url.path))
        let encrypted = await source.isEncrypted()
        XCTAssertTrue(encrypted, "ヘッダ暗号化書庫は解錠前から暗号化として扱う", file: file, line: line)
        let locked = try await source.entries()
        XCTAssertTrue(locked.isEmpty, "解錠前は一覧を持たない", file: file, line: line)
        let wrong = await source.checkAndSetPassword("wrong")
        XCTAssertEqual(wrong, .rejected, file: file, line: line)
        let stillLocked = try await source.entries()
        XCTAssertTrue(stillLocked.isEmpty, file: file, line: line)
        let accepted = await source.checkAndSetPassword("secret")
        XCTAssertEqual(accepted, .accepted, file: file, line: line)
        let pages = try await source.entries()
        XCTAssertEqual(pages.map(\.name), ["p0.png", "p1.png"], file: file, line: line)
        for (index, page) in pages.enumerated() {
            let loaded = await source.imageData(for: page)
            let data = try XCTUnwrap(loaded, file: file, line: line)
            let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            XCTAssertEqual(digest, Self.pageDigests[index], file: file, line: line)
            let image = try await source.image(for: page, maxPixelSize: nil)
            XCTAssertEqual(image.width, Self.pageSizes[index].0, file: file, line: line)
            XCTAssertEqual(image.height, Self.pageSizes[index].1, file: file, line: line)
        }
        let protected = await source.containsProtectedContent()
        XCTAssertTrue(protected, file: file, line: line)
    }
}
