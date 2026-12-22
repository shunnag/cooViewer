import CryptoKit
import Foundation
import KaitoKit
import os
import XCTest
@testable import cooViewer

/// 旧実装の観測値をゴールデンに固定し、KaitoKit の
/// 書庫エンジン契約を同じ基準で検証する(設計書 §2.4)。
final class ArchiveEngineTests: XCTestCase {
    func testSolidHistoryBudgetStopsAtEncryptedAncestorsAndSharesWithinTheBook() throws {
        let book = ArchiveEngineFactory.forBook()
        let resources = try XCTUnwrap(book.bookResources)
        let budget = try XCTUnwrap(resources.solidHistory)
        let ordinary = book.forContents(sensitive: false)
        XCTAssertTrue(ordinary.bookResources?.solidHistory === budget)
        let protected = ordinary.forContents(sensitive: true)
        XCTAssertNil(protected.bookResources?.solidHistory)
        XCTAssertTrue(protected.bookResources?.keys === resources.keys)
        XCTAssertNil(protected.forContents(sensitive: false).bookResources?.solidHistory)
        XCTAssertFalse(ArchiveEngineFactory.forBook().bookResources?.solidHistory === budget)
        XCTAssertNil(ArchiveEngineFactory.live.bookResources)

        let file = try bundledFixture("solid", "7z")
        let data = try Data(contentsOf: file)
        let first = try XCTUnwrap(ordinary.openFile(file.path, .primary))
        let inner = try XCTUnwrap(protected.openData(data, .primary))
        let worker = try XCTUnwrap(inner.reopened(role: .extractor(poolSize: 2)))
        let last = first.numberOfEntries() - 1
        XCTAssertGreaterThan(last, 0)
        for index in [last, 0, last] {
            let bytes = try XCTUnwrap(first.contents(ofEntry: index))
            XCTAssertEqual(inner.contents(ofEntry: index), bytes)
            XCTAssertEqual(worker.contents(ofEntry: index), bytes)
        }
    }

    private enum StubOpenError: Error {
        case rejected
    }

    private struct Fixture {
        let name: String
        let url: URL
    }

    /// 列挙開始時に不正な件数を返し、KaitoKit 側の列挙失敗を再現する。
    private final class EnumerationFailureEngine: ArchiveEngine {
        func numberOfEntries() -> Int32 { -1 }
        func name(ofEntry index: Int32) -> String? { nil }
        func contents(ofEntry index: Int32) -> Data? { nil }
        func uncompressedSize(ofEntry index: Int32) -> Int64 { Int64.max }
        func entryHasSize(_ index: Int32) -> Bool { false }
        func entryIsDirectory(_ index: Int32) -> Bool { false }
        func entryIsEncrypted(_ index: Int32) -> Bool { false }
        func isEncrypted() -> Bool { false }
        func setPassword(_ password: String) {}
        func solidGroup(ofEntry index: Int32) -> Int32 { -1 }
    }

    /// 契約上の名前欠落を再現し、後続の正規ページまで列挙する。
    private final class MissingNameEngine: ArchiveEngine {
        init() {}
        func numberOfEntries() -> Int32 { 3 }
        func name(ofEntry index: Int32) -> String? { index == 1 ? nil : "page-\(index).avifs" }
        func contents(ofEntry index: Int32) -> Data? { TestFixtures.pngData(width: 2, height: 3) }
        func uncompressedSize(ofEntry index: Int32) -> Int64 { 1 }
        func entryHasSize(_ index: Int32) -> Bool { true }
        func entryIsDirectory(_ index: Int32) -> Bool { false }
        func entryIsEncrypted(_ index: Int32) -> Bool { false }
        func isEncrypted() -> Bool { false }
        func setPassword(_ password: String) {}
        func solidGroup(ofEntry index: Int32) -> Int32 { -1 }
    }

    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = try TestFixtures.makeTempDir()
        ArchiveEngineDiagnostics.resetForTesting()
    }

    override func tearDownWithError() throws {
        ArchiveEngineDiagnostics.resetForTesting()
        try FileManager.default.removeItem(at: tempDir)
    }

    /// 7 形式・構造の file/data 両入口を保存済みの観測値と比較し、
    /// 並列判定を含めた契約を旧エンジン撤去後も維持する(設計書 §2.4)。
    func testKaitoKitMatchesEngineGoldenAcrossArchiveFixtures() throws {
        try assertEngineMatchesGolden(.kaitokit)
    }

    /// 暗号化フラグ・誤パスワード・復号 SHA をゴールデンに照合する
    /// (仕様書 §4.1.3、設計書 §2.4)。
    func testKaitoKitZipCryptoPasswordBehavior() throws {
        let expected = try EngineGolden.load().zipCrypto
        let archiveURL = try makeEncryptedZIP(payload: encryptedZIPPayload())
        let data = try Data(contentsOf: archiveURL)
        let kind = ArchiveEngineKind.kaitokit
        let engines = [
            ("file", try open(kind, file: archiveURL, context: "zipcrypto")),
            ("data", try open(kind, data: data, context: "zipcrypto")),
        ]
        for (entrypoint, engine) in engines {
            let context = "zipcrypto:\(kind.rawValue):\(entrypoint)"
            let index = try XCTUnwrap(firstFileIndex(in: engine), context)
            XCTAssertEqual(engine.isEncrypted(), expected.archive.isEncrypted,
                           "\(context):archive encryption before password")
            let expectedEntry = try XCTUnwrap(
                expected.archive.entries.first { !$0.isDirectory }, context)
            XCTAssertEqual(engine.entryIsEncrypted(index), expectedEntry.isEncrypted,
                           "\(context):entry encryption before password")
            engine.setPassword("wrong")
            XCTAssertEqual(
                engine.contents(ofEntry: index)?.isEmpty ?? true,
                expected.wrongPasswordReturnsEmptyOrNil,
                "\(context): 誤パスワードで空または nil")
            engine.setPassword("archive-engine-test")
            let contents = try XCTUnwrap(engine.contents(ofEntry: index), context)
            let digest = Self.sha256(contents)
            XCTAssertEqual(digest, expected.payloadSHA256, "\(context):payload SHA-256")
            XCTAssertEqual(digest == expected.payloadSHA256,
                           expected.correctPasswordMatchesPayload,
                           "\(context): 正パスワードで本文一致")
            try assertMatchesGolden(
                engine, expected: expected.archive,
                allowsDirectorySeparatorDifference: kind == .kaitokit,
                context: context)
        }
    }

    func testNativeNamesStripAllDirectorySeparatorsAndPreserveFileNames() throws {
        var data = TestFixtures.storedZip(entries: [
            (Array("folder///".utf8), Data()),
            (Array("windows\\\\".utf8), Data()),
            (Array("folder/page.bin".utf8), Data([1, 2, 3]))
        ])
        let signature = Data([0x50, 0x4b, 0x01, 0x02])
        let first = try XCTUnwrap(data.range(of: signature))
        let second = try XCTUnwrap(data.range(of: signature, in: first.upperBound..<data.endIndex))
        // ZIP は末尾バックスラッシュだけではディレクトリと見なさないため、DOS 属性を付ける。
        data[second.lowerBound + 38] = 0x10
        let engine = try XCTUnwrap(KaitoKitEngine(data: data, role: .primary))
        XCTAssertEqual(engine.numberOfEntries(), 3)
        XCTAssertTrue(engine.entryIsDirectory(0))
        XCTAssertTrue(engine.entryIsDirectory(1))
        XCTAssertEqual(engine.name(ofEntry: 0), "folder")
        XCTAssertEqual(engine.name(ofEntry: 1), "windows")
        XCTAssertEqual(engine.name(ofEntry: 2), "folder/page.bin")
        XCTAssertEqual(engine.contents(ofEntry: 2), Data([1, 2, 3]))
    }

    func testNativeOutOfRangeEntriesKeepFailureSentinels() throws {
        let data = TestFixtures.storedZip(entries: [(Array("page.bin".utf8), Data([1]))])
        let engine = try XCTUnwrap(KaitoKitEngine(data: data, role: .primary))
        for index: Int32 in [-1, 1, .max] {
            XCTAssertNil(engine.name(ofEntry: index))
            XCTAssertNil(engine.contents(ofEntry: index))
            XCTAssertThrowsError(try engine.readContents(ofEntry: index)) {
                XCTAssertEqual($0 as? KaitoError, .notFound("entry \(index)"))
            }
            XCTAssertEqual(engine.uncompressedSize(ofEntry: index), .max)
            XCTAssertFalse(engine.entryHasSize(index))
            XCTAssertFalse(engine.entryIsDirectory(index))
            XCTAssertFalse(engine.entryIsEncrypted(index))
            XCTAssertEqual(engine.solidGroup(ofEntry: index), -1)
        }
        XCTAssertEqual(engine.solidGroup(ofEntry: 0), -1)
    }

    func testNativeUnknownSizeUsesSentinelAndReadsUntilEnd() throws {
        let payload = Data(repeating: 65, count: 300_000)
        let data = unknownSizeRAR5(payload: payload)
        let url = tempDir.appendingPathComponent("unknown.rar")
        try data.write(to: url)
        for engine in [try XCTUnwrap(KaitoKitEngine(data: data, role: .primary)),
                       try XCTUnwrap(KaitoKitEngine(file: url.path, role: .extractor(poolSize: 3)))] {
            XCTAssertEqual(engine.numberOfEntries(), 1)
            XCTAssertFalse(engine.entryHasSize(0))
            XCTAssertEqual(engine.uncompressedSize(ofEntry: 0), .max)
            XCTAssertEqual(engine.contents(ofEntry: 0), payload)
        }
    }

    func testNativeEncryptedEntryWithoutPasswordReturnsNil() throws {
        let payload = Data("暗号化エントリ".utf8)
        let url = try makeEncryptedZIP(payload: payload)
        let engine = try XCTUnwrap(KaitoKitEngine(file: url.path, role: .primary))
        let index = try XCTUnwrap(firstFileIndex(in: engine))
        XCTAssertTrue(engine.isEncrypted())
        XCTAssertTrue(engine.entryIsEncrypted(index))
        XCTAssertNil(engine.contents(ofEntry: index))
        // 投げる経路は nil の理由を保つ(パスワード検証の分類に使う。cooViewer-3tfd)
        XCTAssertThrowsError(try engine.readContents(ofEntry: index)) {
            XCTAssertEqual($0 as? KaitoError, .passwordRequired)
        }
        engine.setPassword("wrong")
        XCTAssertThrowsError(try engine.readContents(ofEntry: index)) {
            XCTAssertEqual($0 as? KaitoError, .wrongPassword)
        }
        engine.setPassword("archive-engine-test")
        XCTAssertEqual(engine.contents(ofEntry: index), payload)
        XCTAssertEqual(try engine.readContents(ofEntry: index), payload)
    }

    func testNativeLazyHeaderDefaultAppliesOnlyToFutureOpens() throws {
        let original = KaitoKitEngine.defaultZipLazyLocalHeaders
        defer { KaitoKitEngine.setDefaultZipLazyLocalHeaders(original) }
        let data = TestFixtures.storedZip(entries: [(Array("page.bin".utf8), Data([1]))])
        KaitoKitEngine.setDefaultZipLazyLocalHeaders(true)
        let engine = try XCTUnwrap(KaitoKitEngine(data: data, role: .primary))
        KaitoKitEngine.setDefaultZipLazyLocalHeaders(false)
        XCTAssertEqual(engine.contents(ofEntry: 0), Data([1]))
        var damaged = data
        damaged[0] = 0
        XCTAssertNil(KaitoKitEngine(data: damaged, role: .primary))
        KaitoKitEngine.setDefaultZipLazyLocalHeaders(true)
        XCTAssertNotNil(KaitoKitEngine(data: damaged, role: .primary))
    }

    func testNativeDeclaredSizeAboveMemoryLimitReturnsNil() throws {
        var data = TestFixtures.storedZip(entries: [(Array("page.bin".utf8), Data([1]))])
        let directory = try XCTUnwrap(data.range(of: Data([0x50, 0x4b, 0x01, 0x02])))
        let declared: UInt32 = (1 << 30) + 1
        for offset in 0..<4 {
            data[22 + offset] = UInt8(truncatingIfNeeded: declared >> (8 * offset))
            data[directory.lowerBound + 24 + offset] = UInt8(truncatingIfNeeded: declared >> (8 * offset))
        }
        let engine = try XCTUnwrap(KaitoKitEngine(data: data, role: .primary))
        XCTAssertEqual(engine.uncompressedSize(ofEntry: 0), Int64(declared))
        XCTAssertNil(engine.contents(ofEntry: 0))
    }

    func testNativeTruncatedDeclaredSizeReturnsNil() throws {
        let data = unknownSizeRAR5(payload: Data([1, 2, 3]), declaredSize: 4)
        let engine = try XCTUnwrap(KaitoKitEngine(data: data, role: .primary))
        XCTAssertTrue(engine.entryHasSize(0))
        XCTAssertEqual(engine.uncompressedSize(ofEntry: 0), 4)
        XCTAssertNil(engine.contents(ofEntry: 0))
    }

    /// ファイルへの展開は、全形式でメモリへの展開と同じバイト列を書き、途中の名前を残さない(cooViewer-b4xr.9)。
    func testExtractWritesTheBytesOfReadContentsForEveryFixture() throws {
        let output = tempDir.appendingPathComponent("out", isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let unknown = tempDir.appendingPathComponent("unknown.rar")
        try unknownSizeRAR5(payload: Data((0..<700_000).map { UInt8(truncatingIfNeeded: $0 &* 31) })).write(to: unknown)
        for fixture in try fixtures() + [Fixture(name: "unknown-size", url: unknown)] {
            let reading = try XCTUnwrap(KaitoKitEngine(file: fixture.url.path, role: .primary))
            let writing = try XCTUnwrap(KaitoKitEngine(file: fixture.url.path, role: .primary))
            for index in 0..<reading.numberOfEntries() where !reading.entryIsDirectory(index) {
                let context = "\(fixture.name):\(index)"
                let expected = try reading.readContents(ofEntry: index)
                let url = output.appendingPathComponent("entry")
                try Data("前の試行".utf8).write(to: url)
                XCTAssertEqual(try writing.extract(entry: index, to: url, byteLimit: Int64(expected.count)),
                               Int64(expected.count), context)
                XCTAssertEqual(try Data(contentsOf: url), expected, context)
                let mode = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
                XCTAssertEqual(mode, 0o600, context)
                XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: output.path), ["entry"], context)
                try FileManager.default.removeItem(at: url)
                // 上限を 1 バイトでも超える内容は、失敗ではなく nil で断る。
                XCTAssertNil(try writing.extract(entry: index, to: url, byteLimit: Int64(expected.count) - 1), context)
                XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: output.path), [], context)
            }
        }
    }

    /// 宣言サイズで収まらないと分かる子は、solid の手前のエントリを復号する前に断る(cooViewer-b4xr.9)。
    func testExtractDeclinesAnOversizedSolidEntryWithoutDecodingItsPrefix() throws {
        var data = try Data(contentsOf: bundledFixture("solid", "7z"))
        // 本体の先頭を LZMA2 の不正な制御バイトにすると、復号を始めた時点で必ず失敗する。
        data[32] = 0x03
        let engine = try KaitoKitEngine(data: data, options: KaitoKitEngine.options(role: .primary))
        let last = engine.numberOfEntries() - 1
        XCTAssertGreaterThan(last, 0)
        XCTAssertGreaterThanOrEqual(engine.solidGroup(ofEntry: last), 0)
        let size = engine.uncompressedSize(ofEntry: last)
        let url = tempDir.appendingPathComponent("entry")
        XCTAssertNil(try engine.extract(entry: last, to: url, byteLimit: size - 1))
        XCTAssertThrowsError(try engine.extract(entry: last, to: url, byteLimit: size), "収まる子は読んで失敗を伝える")
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    /// 失敗の理由は readContents と同じで、読めた分までのファイルも残さない。
    func testExtractFailsLikeReadContentsAndLeavesNothingBehind() throws {
        let output = tempDir.appendingPathComponent("out", isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        // 検査値の不一致は最後の読み取りで分かるため、それまでの分は既に書いている。
        var damaged = TestFixtures.storedZip(entries: [(Array("page.bin".utf8), Data(count: 600_000))])
        damaged[300_000] = 1
        let encrypted = try makeEncryptedZIP(payload: Data("暗号化エントリ".utf8))
        let payload = Data(repeating: 65, count: 300_000)
        var small = KaitoKitEngine.options(role: .primary)
        small.limits.maxInMemorySize = 299_999
        let cases: [(String, KaitoKitEngine, Int32, KaitoError?)] = [
            ("番号外", try KaitoKitEngine(data: damaged, options: KaitoKitEngine.options(role: .primary)), 1, .notFound("entry 1")),
            ("検査値", try KaitoKitEngine(data: damaged, options: KaitoKitEngine.options(role: .primary)), 0, .checksumMismatch(entry: 0)),
            ("宣言より短い", try KaitoKitEngine(data: unknownSizeRAR5(payload: payload, declaredSize: 300_001),
                                       options: KaitoKitEngine.options(role: .primary)), 0, nil),
            ("パスワードなし", try KaitoKitEngine(file: encrypted.path, options: KaitoKitEngine.options(role: .primary)), 0, .passwordRequired),
            ("宣言サイズの上限", try KaitoKitEngine(data: TestFixtures.storedZip(entries: [(Array("page.bin".utf8), payload)]),
                                          options: small), 0, .limitExceeded("in-memory entry size")),
            ("不明サイズの上限", try KaitoKitEngine(data: unknownSizeRAR5(payload: payload), options: small), 0,
             .limitExceeded("in-memory entry size")),
        ]
        for (name, engine, index, expected) in cases {
            var reading: KaitoError?
            XCTAssertThrowsError(try engine.readContents(ofEntry: index), name) { reading = $0 as? KaitoError }
            let error = try XCTUnwrap(reading, name)
            if let expected { XCTAssertEqual(error, expected, name) }
            XCTAssertThrowsError(try engine.extract(entry: index, to: output.appendingPathComponent("entry"),
                                                    byteLimit: .max), name) {
                XCTAssertEqual($0 as? KaitoError, error, name)
            }
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: output.path), [], name)
        }
    }

    func testCancelledExtractThrowsAndLeavesNothingBehind() async throws {
        let output = tempDir.appendingPathComponent("out", isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let data = TestFixtures.storedZip(entries: [(Array("page.bin".utf8), Data(count: 600_000))])
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            let engine = try KaitoKitEngine(data: data, options: KaitoKitEngine.options(role: .primary))
            return try engine.extract(entry: 0, to: output.appendingPathComponent("entry"), byteLimit: .max)
        }
        do {
            _ = try await task.value
            XCTFail("取消し後は書き終えない")
        } catch { XCTAssertTrue(error is CancellationError, "\(error)") }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: output.path), [])
    }

    /// サイズ不明フラグを持つ格納 RAR5 を手組みし、外部ツールなしで検証する。
    private func unknownSizeRAR5(payload: Data, declaredSize: UInt64? = nil) -> Data {
        func vint(_ value: UInt64) -> Data {
            var remaining = value
            var bytes = Data()
            repeat {
                let byte = UInt8(remaining & 0x7f)
                remaining >>= 7
                bytes.append(byte | (remaining > 0 ? 0x80 : 0))
            } while remaining > 0
            return bytes
        }
        func block(type: UInt64, fields: Data, payload: Data = Data()) -> Data {
            var body = vint(type)
            body.append(vint(payload.isEmpty ? 0 : 2))
            if !payload.isEmpty { body.append(vint(UInt64(payload.count))) }
            body.append(fields)
            var covered = vint(UInt64(body.count))
            covered.append(body)
            var result = Data()
            result.appendLE32(TestFixtures.crc32(covered))
            result.append(covered)
            result.append(payload)
            return result
        }
        let name = Data("unknown.bin".utf8)
        var fields = vint(declaredSize == nil ? 8 : 0) // サイズ不明フラグ、CRC なし。
        fields.append(vint(declaredSize ?? 0))
        fields.append(vint(0)) // 属性。
        fields.append(vint(0)) // 格納方式。
        fields.append(vint(1)) // Unix。
        fields.append(vint(UInt64(name.count)))
        fields.append(name)
        var result = Data([0x52, 0x61, 0x72, 0x21, 0x1a, 0x07, 0x01, 0x00])
        result.append(block(type: 1, fields: vint(0)))
        result.append(block(type: 2, fields: fields, payload: payload))
        result.append(block(type: 5, fields: vint(0)))
        return result
    }

    /// 本体の既定引数で KaitoKit が選ばれる(設計書 §2.4)。
    func testArchiveSourceDefaultsToKaitoKit() throws {
        let url = try makeCBZFixture()
        let source = try ArchiveSource(url: url, persistenceKey: .file(path: url.path))
        XCTAssertEqual(source.archiveEngineKind, .kaitokit)
        XCTAssertEqual(ArchiveEngineKind.allCases, [.kaitokit])
        XCTAssertEqual(ArchiveEngineKind(rawValue: "kaitokit"), .kaitokit)
        XCTAssertEqual(ArchiveEngineDiagnostics.snapshot().mmapRetryCount, 0)
    }

    func testNilOpenIsUnreadableWithoutRetry() throws {
        try assertOpenFailureIsUnreadable(throwsOnOpen: false)
    }

    func testThrownOpenIsUnreadableWithoutRetry() throws {
        try assertOpenFailureIsUnreadable(throwsOnOpen: true)
    }

    /// data の生成に成功した後の列挙失敗では file を試さない(設計書 §2.4)。
    func testEnumerationFailureIsUnreadableWithoutRetry() throws {
        let fixture = try makeCBZFixture()
        try XCTSkipUnless(ArchiveSource.shouldMemoryMap(url: fixture), "mmap 対象のローカルボリュームが必要")
        let routes = OSAllocatedUnfairLock(initialState: [String]())
        let factory = ArchiveEngineFactory(
            openFile: { _, _ in
                routes.withLock { $0.append("file") }
                return EnumerationFailureEngine()
            },
            openData: { _, _ in
                routes.withLock { $0.append("data") }
                return EnumerationFailureEngine()
            })
        XCTAssertThrowsError(try ArchiveSource(url: fixture, engineFactory: factory)) { error in
            self.assertUnreadable(error, url: fixture)
        }
        XCTAssertEqual(routes.withLock { $0 }, ["data"])
        let fileURL = tempDir.appendingPathComponent("unmapped.rar")
        XCTAssertThrowsError(try ArchiveSource(url: fileURL, engineFactory: factory)) { error in
            self.assertUnreadable(error, url: fileURL)
        }
        XCTAssertThrowsError(try ArchiveSource(
            data: Data(), name: fixture.path, nestingDepth: 0, unlocker: NestedUnlocker(),
            persistenceKey: .file(path: fixture.path), engineFactory: factory)) { error in
            self.assertUnreadable(error, url: fixture)
        }
        XCTAssertEqual(routes.withLock { $0 }, ["data", "file", "data"])
        XCTAssertEqual(ArchiveEngineDiagnostics.snapshot().mmapRetryCount, 0)
        XCTAssertNotNil(ArchiveEngineDiagnostics.snapshot().lastError)
    }

    /// 名前 nil は書庫全体の失敗にせず、そのエントリだけを除く(設計書 §2.4)。
    func testMissingEntryNameKeepsRemainingPages() async throws {
        let fixture = try makeCBZFixture()
        let factory = ArchiveEngineFactory(
            openFile: { _, role in MissingNameEngine() },
            openData: { _, role in MissingNameEngine() })
        let sources = [
            try ArchiveSource(url: fixture, engineFactory: factory),
            try ArchiveSource(
                data: Data(), name: fixture.path, nestingDepth: 0, unlocker: NestedUnlocker(),
                persistenceKey: .file(path: fixture.path), engineFactory: factory),
        ]
        for source in sources {
            let entries = try await source.entries()
            XCTAssertEqual(entries.map(\.id), [0, 2])
            XCTAssertEqual(entries.map(\.name), ["page-0.avifs", "page-2.avifs"])
            let image = try await source.image(for: XCTUnwrap(entries.last), maxPixelSize: nil)
            XCTAssertEqual(image.width, 2)
            XCTAssertEqual(source.archiveEngineKind, .kaitokit)
        }
        XCTAssertEqual(ArchiveEngineDiagnostics.snapshot().mmapRetryCount, 0)
        XCTAssertNil(ArchiveEngineDiagnostics.snapshot().lastError)
    }

    private func assertOpenFailureIsUnreadable(throwsOnOpen: Bool) throws {
        // 非 mmap の URL とメモリ専用の入口では、それぞれ一回だけ open する。
        let fixture = tempDir.appendingPathComponent("failed.rar")
        let routes = OSAllocatedUnfairLock(initialState: [String]())
        let factory = ArchiveEngineFactory(
            openFile: { _, role in
                routes.withLock { $0.append("file") }
                if throwsOnOpen { throw StubOpenError.rejected }
                return nil
            },
            openData: { _, role in
                routes.withLock { $0.append("data") }
                if throwsOnOpen { throw StubOpenError.rejected }
                return nil
            })
        XCTAssertThrowsError(try ArchiveSource(url: fixture, engineFactory: factory)) { error in
            self.assertUnreadable(error, url: fixture)
        }
        XCTAssertThrowsError(try ArchiveSource(
            data: Data(), name: fixture.path, nestingDepth: 0, unlocker: NestedUnlocker(),
            persistenceKey: .file(path: fixture.path), engineFactory: factory)) { error in
            self.assertUnreadable(error, url: fixture)
        }
        XCTAssertEqual(routes.withLock { $0 }, ["file", "data"])
        XCTAssertEqual(ArchiveEngineDiagnostics.snapshot().mmapRetryCount, 0)
        XCTAssertNotNil(ArchiveEngineDiagnostics.snapshot().lastError)
    }

    private func assertUnreadable(_ error: Error, url: URL,
                                  file: StaticString = #filePath, line: UInt = #line) {
        guard case BookSourceError.unreadable(let actualURL) = error else {
            return XCTFail("unreadable が必要: \(error)", file: file, line: line)
        }
        XCTAssertEqual(actualURL, url, file: file, line: line)
    }

    /// mmap 解析不能なら、同じエンジンの file 入口で一度だけ救済する(設計書 §2.4)。
    func testMappedDataNilOpenRetriesFileOnce() async throws {
        try await assertMappedOpenRetriesFile(throwsOnData: false)
    }

    func testMappedDataThrownOpenRetriesFileOnce() async throws {
        try await assertMappedOpenRetriesFile(throwsOnData: true)
    }

    /// 両入口が失敗した書庫は、既存の黒画面経路へ渡す。
    func testMappedDataAndFileOpenFailuresAreUnreadable() throws {
        let fixture = try makeCBZFixture()
        try XCTSkipUnless(ArchiveSource.shouldMemoryMap(url: fixture), "mmap 対象のローカルボリュームが必要")
        for throwsOnOpen in [false, true] {
            ArchiveEngineDiagnostics.resetForTesting()
            let routes = OSAllocatedUnfairLock(initialState: [String]())
            let factory = ArchiveEngineFactory(
                openFile: { _, role in
                    routes.withLock { $0.append("file") }
                    if throwsOnOpen { throw StubOpenError.rejected }
                    return nil
                },
                openData: { _, role in
                    routes.withLock { $0.append("data") }
                    if throwsOnOpen { throw StubOpenError.rejected }
                    return nil
                })
            XCTAssertThrowsError(try ArchiveSource(
                url: fixture, engineFactory: factory)) { error in
                guard case BookSourceError.unreadable(let url) = error else {
                    return XCTFail("unreadable が必要: \(error)")
                }
                XCTAssertEqual(url, fixture)
            }
            XCTAssertEqual(routes.withLock { $0 }, ["data", "file"])
            XCTAssertEqual(ArchiveEngineDiagnostics.snapshot().mmapRetryCount, 1)
        }
    }

    private func assertMappedOpenRetriesFile(throwsOnData: Bool) async throws {
        // 入口の再試行を単独で検証するため、型データベース不要の画像拡張子を使う。
        // 内容は PNG のままで、デコーダはマジックから形式を判別する。
        let fixture = try makeCBZFixture(imageExtension: "avifs")
        try XCTSkipUnless(ArchiveSource.shouldMemoryMap(url: fixture), "mmap 対象のローカルボリュームが必要")
        ArchiveEngineDiagnostics.resetForTesting()
        let reopenProbe = ReopenProbe()
        let routes = OSAllocatedUnfairLock(initialState: [String]())
        let factory = ArchiveEngineFactory(
            openFile: { path, role in
                routes.withLock { $0.append("file") }
                guard let engine = try ArchiveEngineFactory.live.openFile(path, role) else { return nil }
                return ReopenRecordingEngine(engine: engine, probe: reopenProbe, role: role)
            },
            openData: { _, _ in
                routes.withLock { $0.append("data") }
                if throwsOnData { throw StubOpenError.rejected }
                return nil
            })
        let source = try ArchiveSource(url: fixture, engineFactory: factory)
        XCTAssertEqual(source.archiveEngineKind, .kaitokit)
        let entries = try await source.entries()
        XCTAssertEqual(entries.count, 2)
        let isMemoryMapped = await source.isMemoryMapped
        XCTAssertFalse(isMemoryMapped, "file 再試行後は sourceData を保持しない")
        XCTAssertEqual(routes.withLock { $0 }, ["data", "file"])
        let diagnostics = ArchiveEngineDiagnostics.snapshot()
        XCTAssertEqual(diagnostics.mmapRetryCount, 1)
        XCTAssertTrue(diagnostics.lastError?.contains("KaitoKit") == true)

        // 再試行後は file 背景の主書庫から複製し、失敗した data 入口へ戻らない(設計書 §2.4、§5)。
        let image = try await source.image(for: XCTUnwrap(entries.first), maxPixelSize: nil)
        XCTAssertEqual(image.width, 3)
        XCTAssertEqual(routes.withLock { $0 }, ["data", "file"])
        let extractorCount = await source.extractorCount
        XCTAssertEqual(extractorCount, 1)
        XCTAssertEqual(reopenProbe.state.withLock { $0.reopenedRoles },
                       [.extractor(poolSize: ArchiveSource.extractorPoolSize(conserveEnergy: false))])
    }

    /// KaitoKit が報告する 7z folder の solidGroup を ArchiveSource の純粋な
    /// 並列粒度判定へ通し、独立・単一 solid・分割 solid を識別する(cooViewer-7ni)。
    func testKaitoKitSolidGroupsDriveParallelMode() async throws {
        let cases = [
            (name: "nonsolid", expected: "perEntry"),
            (name: "solid", expected: "serial"),
            (name: "blocks", expected: "byGroup"),
        ]

        for item in cases {
            let url = try bundledFixture(item.name, "7z")
            let source = try ArchiveSource(url: url)
            XCTAssertEqual(source.archiveEngineKind, .kaitokit, item.name)
            let granularity = await source.parallelGranularityForTesting
            XCTAssertEqual(granularity, item.expected, item.name)
        }
    }

    private func fixtures() throws -> [Fixture] {
        let zipURL = tempDir.appendingPathComponent("contract.zip")
        let zipData = TestFixtures.storedZip(entries: [
            (Array("folder/".utf8), Data()),
            (Array("folder/page.bin".utf8), Data("zip payload".utf8)),
            (Array("root.bin".utf8), Data([0, 1, 2, 3, 4])),
        ])
        try zipData.write(to: zipURL)

        let cbzURL = try makeCBZFixture()
        let rarURL = tempDir.appendingPathComponent("solid-rar4.rar")
        let rarData = try XCTUnwrap(
            Data(base64Encoded: Self.rar4FixtureBase64,
                 options: .ignoreUnknownCharacters),
            "RAR4 フィクスチャを復号できない"
        )
        XCTAssertEqual(
            Self.sha256(rarData),
            "a2771b950416d3df441de579b76646d203fe75eb176536c2b8fb8e67a235a0ed",
            "RAR4 フィクスチャの固定値"
        )
        try rarData.write(to: rarURL)

        return [
            Fixture(name: "zip", url: zipURL),
            Fixture(name: "cbz", url: cbzURL),
            Fixture(name: "7z-nonsolid", url: try bundledFixture("nonsolid", "7z")),
            Fixture(name: "7z-solid", url: try bundledFixture("solid", "7z")),
            Fixture(name: "7z-blocks", url: try bundledFixture("blocks", "7z")),
            Fixture(name: "rar4-solid", url: rarURL),
            Fixture(name: "lzh", url: try bundledFixture("book", "lzh")),
        ]
    }

    private func makeCBZFixture(imageExtension: String = "png") throws -> URL {
        let url = tempDir.appendingPathComponent("contract.cbz")
        let data = TestFixtures.storedZip(entries: [
            (Array("cover.\(imageExtension)".utf8), TestFixtures.pngData(width: 3, height: 5)),
            (Array("pages/002.\(imageExtension)".utf8), TestFixtures.pngData(
                width: 4, height: 6, red: 0.2, green: 0.4, blue: 0.8)),
        ])
        try data.write(to: url)
        return url
    }

    private func encryptedZIPPayload() -> Data {
        // 旧実装のゴールデンと同じ本文を維持する。決定的な疑似乱数を
        // 64 文字へ写像し、deflate 後も約 24 KiB にする。
        let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/".utf8)
        var state: UInt32 = 0x1234_5678
        return Data((0..<32_768).map { _ -> UInt8 in
            state = state &* 1_664_525 &+ 1_013_904_223
            return alphabet[Int(state >> 26)]
        })
    }

    private func makeEncryptedZIP(payload: Data) throws -> URL {
        let zipPath = "/usr/bin/zip"
        try XCTSkipUnless(
            FileManager.default.isExecutableFile(atPath: zipPath),
            "/usr/bin/zip が無いため ZipCrypto 互換テストをスキップします")
        // 旧実装で採取したゴールデンと同じファイル名を維持する。
        let inputURL = tempDir.appendingPathComponent("secret.txt")
        try payload.write(to: inputURL)
        let archiveURL = tempDir.appendingPathComponent("encrypted.zip")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: zipPath)
        process.currentDirectoryURL = tempDir
        process.arguments = [
            "-P", "archive-engine-test", "-q",
            archiveURL.lastPathComponent, inputURL.lastPathComponent,
        ]
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0, "暗号化 ZIP の生成に失敗")
        return archiveURL
    }

    private func bundledFixture(_ name: String, _ ext: String) throws -> URL {
        try XCTUnwrap(
            Bundle(for: ArchiveEngineTests.self).url(
                forResource: name, withExtension: ext),
            "テストリソース \(name).\(ext) がバンドルにない"
        )
    }

    private func open(_ kind: ArchiveEngineKind, file url: URL,
                      context: String) throws -> any ArchiveEngine {
        let engine: (any ArchiveEngine)? = switch kind {
        case .kaitokit: KaitoKitEngine(file: url.path, role: .primary)
        }
        return try XCTUnwrap(engine, "\(context):\(kind.rawValue) file open")
    }

    private func open(_ kind: ArchiveEngineKind, data: Data,
                      context: String) throws -> any ArchiveEngine {
        let engine: (any ArchiveEngine)? = switch kind {
        case .kaitokit: KaitoKitEngine(data: data, role: .primary)
        }
        return try XCTUnwrap(engine, "\(context):\(kind.rawValue) data open")
    }

    private func assertEngineMatchesGolden(_ kind: ArchiveEngineKind) throws {
        let golden = try EngineGolden.load()
        let fixtures = try fixtures()
        XCTAssertEqual(fixtures.map(\.name), golden.fixtures.map(\.name), "fixture 一覧と順序")
        for fixture in fixtures {
            let expected = try XCTUnwrap(
                golden.fixtures.first { $0.name == fixture.name }, fixture.name)
            let fileEngine = try open(kind, file: fixture.url, context: fixture.name)
            try assertMatchesGolden(
                fileEngine, expected: expected,
                allowsDirectorySeparatorDifference: kind == .kaitokit,
                context: "\(fixture.name):\(kind.rawValue):file")
            let dataEngine = try open(
                kind, data: Data(contentsOf: fixture.url), context: fixture.name)
            try assertMatchesGolden(
                dataEngine, expected: expected,
                allowsDirectorySeparatorDifference: kind == .kaitokit,
                context: "\(fixture.name):\(kind.rawValue):data")
        }
    }

    private func assertMatchesGolden(_ engine: any ArchiveEngine,
                                     expected: EngineGolden.Fixture,
                                     allowsDirectorySeparatorDifference: Bool,
                                     context: String,
                                     file: StaticString = #filePath,
                                     line: UInt = #line) throws {
        let actual = try observation(of: engine, name: expected.name, file: file, line: line)
        XCTAssertEqual(actual.entries.count, expected.entries.count,
                       "\(context):entry count", file: file, line: line)
        XCTAssertEqual(actual.isEncrypted, expected.isEncrypted,
                       "\(context):archive encryption", file: file, line: line)
        for (index, pair) in zip(expected.entries, actual.entries).enumerated() {
            let (expectedEntry, actualEntry) = pair
            // cooViewer-vwey.8 の互換層修正待ちにつき、KaitoKit だけ
            // ディレクトリ名の末尾区切り差を許す。それ以外は保存値と完全一致。
            if allowsDirectorySeparatorDifference {
                if actualEntry.name != expectedEntry.name {
                    print("\(context):\(index):名前の保存形の差 "
                          + "golden=\(String(reflecting: expectedEntry.name)) "
                          + "KaitoKit=\(String(reflecting: actualEntry.name))")
                }
                XCTAssertEqual(
                    comparableName(actualEntry.name, isDirectory: actualEntry.isDirectory),
                    comparableName(expectedEntry.name, isDirectory: expectedEntry.isDirectory),
                    "\(context):\(index):name", file: file, line: line)
            } else {
                XCTAssertEqual(actualEntry.name, expectedEntry.name,
                               "\(context):\(index):name", file: file, line: line)
            }
            XCTAssertEqual(actualEntry.hasSize, expectedEntry.hasSize,
                           "\(context):\(index):hasSize", file: file, line: line)
            XCTAssertEqual(actualEntry.size, expectedEntry.size,
                           "\(context):\(index):size", file: file, line: line)
            XCTAssertEqual(actualEntry.isDirectory, expectedEntry.isDirectory,
                           "\(context):\(index):directory", file: file, line: line)
            XCTAssertEqual(actualEntry.isEncrypted, expectedEntry.isEncrypted,
                           "\(context):\(index):encryption", file: file, line: line)
            XCTAssertEqual(actualEntry.sha256, expectedEntry.sha256,
                           "\(context):\(index):SHA-256", file: file, line: line)
            XCTAssertEqual(actualEntry.solidGroup, expectedEntry.solidGroup,
                           "\(context):\(index):solidGroup", file: file, line: line)
        }
    }

    private func observation(of engine: any ArchiveEngine,
                             name: String,
                             file: StaticString = #filePath,
                             line: UInt = #line) throws -> EngineGolden.Fixture {
        let count = engine.numberOfEntries()
        _ = try XCTUnwrap(count > 0 ? count : nil,
                          "\(name):empty archive", file: file, line: line)
        let isEncrypted = engine.isEncrypted()
        let solidGroups = normalizedSolidGroups(in: engine)
        let entries = try (0..<count).map { index in
            let isDirectory = engine.entryIsDirectory(index)
            let contents: Data?
            if isDirectory {
                contents = nil
            } else {
                contents = try XCTUnwrap(engine.contents(ofEntry: index),
                                         "\(name):\(index):contents", file: file, line: line)
            }
            return EngineGolden.Entry(
                name: engine.name(ofEntry: index),
                hasSize: engine.entryHasSize(index),
                size: engine.uncompressedSize(ofEntry: index),
                isDirectory: isDirectory,
                isEncrypted: engine.entryIsEncrypted(index),
                sha256: contents.map(Self.sha256),
                solidGroup: solidGroups[Int(index)])
        }
        return EngineGolden.Fixture(name: name, isEncrypted: isEncrypted, entries: entries)
    }

    private func firstFileIndex(in engine: any ArchiveEngine) -> Int32? {
        let count = engine.numberOfEntries()
        guard count > 0 else { return nil }
        return (0..<count).first { !engine.entryIsDirectory($0) }
    }

    /// 互換層の修正前後を許容する比較形。通常ファイル名は一切変更せず、
    /// ディレクトリと判定されたエントリの末尾区切りだけを除く。
    private func comparableName(_ name: String?, isDirectory: Bool) -> String? {
        guard isDirectory, var comparable = name else { return name }
        while comparable.last == "/" || comparable.last == "\\" {
            comparable.removeLast()
        }
        return comparable
    }

    private func normalizedSolidGroups(in engine: any ArchiveEngine) -> [Int32] {
        let count = engine.numberOfEntries()
        guard count > 0 else { return [] }
        // グループ番号自体は旧実装が先頭エントリ番号、KaitoKit が 7z folder
        // 番号を使い得る。単独グループは独立(-1)へ、複数グループは最初に現れた
        // 順へ正規化し、ArchiveSource が使う依存関係だけを比較する。
        let rawGroups = (0..<count).map { engine.solidGroup(ofEntry: $0) }
        let memberCounts = rawGroups.reduce(into: [Int32: Int]()) { counts, group in
            if group >= 0 { counts[group, default: 0] += 1 }
        }
        var ordinals: [Int32: Int32] = [:]
        var nextOrdinal: Int32 = 0
        return rawGroups.map { rawGroup in
            guard rawGroup >= 0, memberCounts[rawGroup, default: 0] > 1 else {
                return -1
            }
            if let existing = ordinals[rawGroup] { return existing }
            defer { nextOrdinal += 1 }
            ordinals[rawGroup] = nextOrdinal
            return nextOrdinal
        }
    }

    private static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// RAR 3.00 の solid LZ で生成した 2 エントリの最小フィクスチャ。
    /// KaitoKit 側の同一コーパスを文字列で保持し、外部コマンドへの依存を避ける。
    private static let rar4FixtureBase64 = """
        UmFyIRoHADvQcwgADQAAAAAAAABuGXSAgCkALQAAAB4AAAACXlM4pdM2m1wdMwkAIAAAAGhlbGxv
        LnR4dAlBSL6Q+9hX8Ah42BPO7ODTBAgglE75YPYZ72uXVmeoQ0FikZ1O+Qo68NgqeD9ldJCAKAAD
        AAAACQAAAAKRWHvS0zabXB0zCAAgAAAAdGlueS50eHQ/qeTEPXsAQAcA
        """
}
