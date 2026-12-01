import CryptoKit
import XCTest
@testable import cooViewer

/// PasswordVault の検証(鍵注入で Keychain 非依存。SuperResCacheCryptoTests と
/// 同じ分離方針)
final class PasswordVaultTests: XCTestCase {
    private var directory: URL!
    private let key = SymmetricKey(size: .bits256)

    override func setUp() {
        super.setUp()
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("vault-tests-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: directory)
        super.tearDown()
    }

    private func makeVault(key: SymmetricKey? = nil) -> PasswordVault {
        PasswordVault(key: key ?? self.key, directory: directory)
    }

    func testRoundTripAcrossInstances() async {
        let vault = makeVault()
        let bookKey = PasswordVault.Key.file(path: "/tmp/books/secret.zip")
        await vault.save("hunter2", for: bookKey)
        // 別インスタンス(=別プロセス相当)でも同じ鍵なら読める
        let reloaded = makeVault()
        let password = await reloaded.password(for: bookKey)
        XCTAssertEqual(password, "hunter2")
        let count = await reloaded.count()
        XCTAssertEqual(count, 1)
    }

    func testOverwriteUpdatesPassword() async {
        let vault = makeVault()
        let bookKey = PasswordVault.Key.file(path: "/tmp/a.zip")
        await vault.save("old", for: bookKey)
        await vault.save("new", for: bookKey)
        let password = await vault.password(for: bookKey)
        XCTAssertEqual(password, "new")
        let count = await vault.count()
        XCTAssertEqual(count, 1)
    }

    func testDeleteAllRemovesFileAndEntries() async {
        let vault = makeVault()
        await vault.save("x", for: .file(path: "/tmp/a.zip"))
        await vault.deleteAll()
        let count = await vault.count()
        XCTAssertEqual(count, 0)
        let reloaded = makeVault()
        let password = await reloaded.password(for: .file(path: "/tmp/a.zip"))
        XCTAssertNil(password)
    }

    func testWrongKeyDoesNotClobberAndReportsUnavailable() async {
        let vault = makeVault()
        let bookKey = PasswordVault.Key.file(path: "/tmp/a.zip")
        await vault.save("orig", for: bookKey)
        // 鍵違い(キーチェーンリセット相当)は unavailable = 照会も保存もしない。
        // 平文には決して見えず、かつ既存ファイルを潰さない
        let other = makeVault(key: SymmetricKey(size: .bits256))
        let available = await other.isAvailable()
        XCTAssertFalse(available)
        let otherCount = await other.count()
        XCTAssertEqual(otherCount, 0)
        await other.save("new", for: bookKey)  // 上書きしないこと
        // 正しい鍵で再オープンすると元データが生存している
        let reloaded = makeVault()
        let password = await reloaded.password(for: bookKey)
        XCTAssertEqual(password, "orig")
        let count = await reloaded.count()
        XCTAssertEqual(count, 1)
    }

    func testCorruptVaultDoesNotClobberAndReportsUnavailable() async throws {
        let vault = makeVault()
        let bookKey = PasswordVault.Key.file(path: "/tmp/a.zip")
        await vault.save("orig", for: bookKey)
        let url = directory.appendingPathComponent("vault.enc")
        try Data("garbage".utf8).write(to: url)
        let reloaded = makeVault()
        let available = await reloaded.isAvailable()
        XCTAssertFalse(available)
        let count = await reloaded.count()
        XCTAssertEqual(count, 0)
        await reloaded.save("x", for: bookKey)
        // save が上書きしない = vault.enc は garbage のまま(バイト等価で証明)
        let after = try Data(contentsOf: url)
        XCTAssertEqual(after, Data("garbage".utf8))
    }

    func testAbsentVaultIsWritable() async {
        // 空ディレクトリ(ファイル無し)は正常な初回として書ける
        let vault = makeVault()
        let bookKey = PasswordVault.Key.file(path: "/tmp/a.zip")
        let available = await vault.isAvailable()
        XCTAssertTrue(available)
        await vault.save("p", for: bookKey)
        let count = await vault.count()
        XCTAssertEqual(count, 1)
        let reloaded = makeVault()
        let password = await reloaded.password(for: bookKey)
        XCTAssertEqual(password, "p")
    }

    func testEmptyFileTreatedAsAbsent() async throws {
        // 0 バイト vault.enc(中断作成の残骸)は absent 扱いで書ける
        let url = directory.appendingPathComponent("vault.enc")
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true)
        try Data().write(to: url)
        let vault = makeVault()
        let available = await vault.isAvailable()
        XCTAssertTrue(available)
        await vault.save("p", for: .file(path: "/tmp/a.zip"))
        let count = await vault.count()
        XCTAssertEqual(count, 1)
    }

    func testUnknownVersionIsUnavailable() async throws {
        // 未知の新版(version 2)は unavailable = 旧ビルドが上書き消去しない
        let vault = makeVault()
        await vault.save("orig", for: .file(path: "/tmp/a.zip"))
        let url = directory.appendingPathComponent("vault.enc")
        let futureJSON = Data(#"{"version":2,"entries":{}}"#.utf8)
        let sealed = try XCTUnwrap(SuperResCacheCrypto.seal(futureJSON, using: key))
        try sealed.write(to: url)
        let reloaded = makeVault()
        let available = await reloaded.isAvailable()
        XCTAssertFalse(available)
        await reloaded.save("x", for: .file(path: "/tmp/a.zip"))
        let after = try Data(contentsOf: url)
        XCTAssertEqual(after, sealed)  // 上書きしていない
    }

    func testDeleteAllRecoversUnavailableVault() async throws {
        // 破損で unavailable になった庫も deleteAll でリセットして再び書ける
        let vault = makeVault()
        await vault.save("orig", for: .file(path: "/tmp/a.zip"))
        let url = directory.appendingPathComponent("vault.enc")
        try Data("garbage".utf8).write(to: url)
        let reloaded = makeVault()
        let brokenCount = await reloaded.count()
        XCTAssertEqual(brokenCount, 0)  // load を強制し unavailable 化
        await reloaded.deleteAll()
        await reloaded.save("p", for: .file(path: "/tmp/b.zip"))
        let count = await reloaded.count()
        XCTAssertEqual(count, 1)
    }

    func testVaultFileIsNotPlaintext() async throws {
        let vault = makeVault()
        await vault.save("SuperSecretPassword", for: .file(path: "/tmp/a.zip"))
        let data = try Data(contentsOf: directory.appendingPathComponent("vault.enc"))
        XCTAssertFalse(String(decoding: data, as: UTF8.self)
            .contains("SuperSecretPassword"))
    }

    // MARK: - キー設計

    func testFileKeySharesAcrossPathVariants() {
        // コレクション内(生 URL 由来)と単体オープン(標準化済み)が同一キーに
        // なる — 正規化はキー生成側の責務(FolderSource の URL は生のまま)
        let plain = PasswordVault.Key.file(path: "/tmp/books/a.zip")
        let dotted = PasswordVault.Key.file(path: "/tmp/./books//a.zip")
        XCTAssertEqual(plain, dotted)
        XCTAssertEqual(plain.storageString, dotted.storageString)
    }

    func testNestedKeyIsInjective() {
        // JSON 配列の構造化により、区切り文字を含むパスでも衝突しない
        let a = PasswordVault.Key.file(path: "/tmp/a.zip").nested(entryPath: "b#c.zip")
        let b = PasswordVault.Key.file(path: "/tmp/a.zip#b").nested(entryPath: "c.zip")
        XCTAssertNotEqual(a.storageString, b.storageString)
        // 深さ 2 も安定
        let deep = a.nested(entryPath: "inner.zip")
        XCTAssertEqual(deep.components.count, 3)
    }

    func testNestedKeyRoundTrip() async {
        let vault = makeVault()
        let nested = PasswordVault.Key.file(path: "/tmp/outer.zip")
            .nested(entryPath: "書庫/内側.zip")
        await vault.save("ネストパスワード", for: nested)
        let reloaded = makeVault()
        let password = await reloaded.password(for: nested)
        XCTAssertEqual(password, "ネストパスワード")
    }

    // MARK: - マスターキーの遅延作成(実 Keychain の代わりに FakeKeyStore を使う)

    /// 実 Keychain に触れない鍵保管先。作成・読み取りの回数を数える
    private final class FakeKeyStore: VaultKeyStoring, @unchecked Sendable {
        private let lock = NSLock()
        private var stored: SymmetricKey?
        private var creations = 0

        init(key: SymmetricKey? = nil) { stored = key }

        var usesSystemKeychain: Bool { false }
        var key: SymmetricKey? { lock.withLock { stored } }
        var createCount: Int { lock.withLock { creations } }

        func loadKey() -> SymmetricKey? { lock.withLock { stored } }

        func loadOrCreateKey() -> SymmetricKey? {
            lock.withLock {
                if let stored { return stored }
                let created = SymmetricKey(size: .bits256)
                stored = created
                creations += 1
                return created
            }
        }
    }

    private var vaultFileURL: URL { directory.appendingPathComponent("vault.enc") }

    /// vault.enc が未作成のうちは、照会・件数・設定確認で鍵を作らない
    func testReadsWithoutVaultFileDoNotCreateKey() async {
        let store = FakeKeyStore()
        let vault = PasswordVault(keyStore: store, directory: directory)

        let password = await vault.password(for: .file(path: "/tmp/a.zip"))
        let count = await vault.count()
        let available = await vault.isAvailable()

        XCTAssertNil(password)
        XCTAssertEqual(count, 0)
        XCTAssertTrue(available, "未作成の保管庫は使える状態として示す")
        XCTAssertEqual(store.createCount, 0, "照会や設定画面を開いただけで鍵を作らない")
        XCTAssertNil(store.key)
        XCTAssertFalse(FileManager.default.fileExists(atPath: vaultFileURL.path))
    }

    /// 最初の保存で鍵を 1 回だけ作り、以後は同じ鍵で読み書きする
    func testFirstSaveCreatesKeyOnce() async {
        let store = FakeKeyStore()
        let vault = PasswordVault(keyStore: store, directory: directory)
        let bookKey = PasswordVault.Key.file(path: "/tmp/first.zip")

        await vault.save("first", for: bookKey)
        await vault.save("second", for: .file(path: "/tmp/second.zip"))

        XCTAssertEqual(store.createCount, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: vaultFileURL.path))
        let reloaded = PasswordVault(keyStore: store, directory: directory)
        let password = await reloaded.password(for: bookKey)
        let count = await reloaded.count()
        XCTAssertEqual(password, "first")
        XCTAssertEqual(count, 2)
        XCTAssertEqual(store.createCount, 1, "既存の鍵を読み直すだけで作り直さない")
    }

    /// vault.enc があるのに鍵が無いときは使えない状態にし、新しい鍵を作らない
    /// (作ると既存のパスワードを二度と開けない別の鍵で上書きしてしまう)
    func testExistingVaultWithMissingKeyIsUnavailableAndCreatesNoKey() async throws {
        let original = SymmetricKey(size: .bits256)
        await makeVault(key: original).save("kept", for: .file(path: "/tmp/kept.zip"))
        let before = try Data(contentsOf: vaultFileURL)
        let store = FakeKeyStore()
        let vault = PasswordVault(keyStore: store, directory: directory)

        let available = await vault.isAvailable()
        let password = await vault.password(for: .file(path: "/tmp/kept.zip"))
        let count = await vault.count()
        await vault.save("new", for: .file(path: "/tmp/new.zip"))

        XCTAssertFalse(available)
        XCTAssertNil(password)
        XCTAssertEqual(count, 0)
        XCTAssertEqual(store.createCount, 0, "鍵を失った保管庫に新しい鍵を作らない")
        XCTAssertNil(store.key)
        XCTAssertEqual(try Data(contentsOf: vaultFileURL), before, "既存の保管庫を書き換えない")
        let recovered = await makeVault(key: original).password(for: .file(path: "/tmp/kept.zip"))
        XCTAssertEqual(recovered, "kept")
    }

    /// このセッションで何も読み込んでいなくても、全削除は保存済みのパスワードを消す
    /// (2.0b57 と同じく vault.enc を削除する)
    func testDeleteAllWithoutLoadingRemovesSavedPasswords() async {
        let bookKey = PasswordVault.Key.file(path: "/tmp/delete.zip")
        await makeVault().save("secret", for: bookKey)
        XCTAssertTrue(FileManager.default.fileExists(atPath: vaultFileURL.path))

        await makeVault().deleteAll()  // 新しいインスタンス=未読み込み

        XCTAssertFalse(FileManager.default.fileExists(atPath: vaultFileURL.path))
        let reloaded = makeVault()
        let password = await reloaded.password(for: bookKey)
        let count = await reloaded.count()
        XCTAssertNil(password)
        XCTAssertEqual(count, 0)
    }

    /// 遅延作成の経路でも、未読み込みの全削除で保存済みのパスワードが消え、鍵は残す
    func testDeleteAllWithoutLoadingRemovesVaultAndKeepsKey() async {
        let store = FakeKeyStore()
        let bookKey = PasswordVault.Key.file(path: "/tmp/delete-lazy.zip")
        await PasswordVault(keyStore: store, directory: directory).save("secret", for: bookKey)

        await PasswordVault(keyStore: store, directory: directory).deleteAll()

        XCTAssertFalse(FileManager.default.fileExists(atPath: vaultFileURL.path))
        let reloaded = PasswordVault(keyStore: store, directory: directory)
        let password = await reloaded.password(for: bookKey)
        XCTAssertNil(password)
        XCTAssertNotNil(store.key, "マスターキーは残す(再保存時の Keychain プロンプト再発を防ぐ)")
        XCTAssertEqual(store.createCount, 1)
    }
}
