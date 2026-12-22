import AppKit
import os
import PDFKit
import XCTest

@testable import cooViewer

/// 書庫内書庫(ネスト書庫。仕様書 §2.4)のテスト。
/// ページ列の組み立て順・id 空間・開き直しでの安定性・深さ上限・壊れ書庫の
/// スキップと、サムネイルキャッシュのキー衝突がないことを確認する。
final class NestedArchiveSourceTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = try TestFixtures.makeTempDir()
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: tempDir)
    }

    func testNestedCandidateLimitCountsExcludedVolumes() async throws {
        try await ArchiveSource.$testingNestedAvailableCapacity.withValue({ _ in 100 << 30 }) {
            let child = zipData([("page.avifs", png(width: 2))])
            let url = try writeZip(named: "many.zip", (0..<2_000).map { ("\($0).zip", child) })
            let source = try ArchiveSource(url: url)
            let entries = try await source.entries()
            let excluded = await source.excludedChildCount()
            XCTAssertEqual(entries.count, 1_024)
            XCTAssertEqual(excluded, 976)
        }
    }

    func testNestedTempSpacePolicyRejectsLowUnknownAndCumulativeCapacity() {
        XCTAssertFalse(ArchiveSource.nestedTempHasRoom(size: 1, usedBytes: 0, availableCapacity: 256 << 20))
        XCTAssertFalse(ArchiveSource.nestedTempHasRoom(size: 1, usedBytes: 0, availableCapacity: nil))
        XCTAssertFalse(ArchiveSource.nestedTempHasRoom(size: 1, usedBytes: 4 << 30, availableCapacity: 100 << 30))
        XCTAssertFalse(ArchiveSource.nestedTempHasRoom(size: 100, usedBytes: 0, availableCapacity: 999))
        XCTAssertTrue(ArchiveSource.nestedTempHasRoom(size: 1 << 20, usedBytes: 0, availableCapacity: 10 << 30))
    }

    /// 非機微な書庫/PDF の子は、全体をヒープへ溜めずに一時ファイルへ書く。中身の解析が先に要る EPUB と、
    /// 暗号化された祖先の子は従来どおりメモリへ読む(設計書 §2.4、cooViewer-b4xr.9)。
    func testOnlyPlainArchiveAndPDFChildrenAreWrittenWithoutReadingThemIntoMemory() async throws {
        let document = PDFDocument()
        document.insert(try XCTUnwrap(PDFPage(image: try XCTUnwrap(NSImage(data: png(width: 40))))), at: 0)
        let pdf = try XCTUnwrap(document.dataRepresentation())
        let inner = zipData([("page.avifs", png(width: 2))])
        let url = try writeZip(named: "routing.zip", [
            ("cover.avifs", png(width: 3)), ("inner.zip", inner), ("inner.pdf", pdf), ("broken.epub", Data([1, 2, 3])),
        ])
        for sensitive in [false, true] {
            let reads = OSAllocatedUnfairLock(initialState: NestedReadRecordingEngine.Reads())
            let factory = ArchiveEngineFactory(
                openFile: ArchiveEngineFactory.live.openFile,
                openData: { data, role in
                    guard let engine = try ArchiveEngineFactory.live.openData(data, role) else { return nil }
                    return data == inner ? engine : NestedReadRecordingEngine(engine: engine, reads: reads)
                })
            let source = try ArchiveSource(url: url, persistenceKey: .file(path: url.path), sensitive: sensitive,
                                           engineFactory: factory, retryPolicy: .immediate)
            let entries = try await source.entries()
            XCTAssertEqual(entries.map(\.pathInBook), ["cover.avifs", "inner.zip/page.avifs", "inner.pdf/000000"])
            let observed = reads.withLock { $0 }
            XCTAssertEqual(observed.memory, sensitive ? [1, 2, 3] : [3], "機微: \(sensitive)")
            XCTAssertEqual(observed.files, sensitive ? [] : [1, 2], "機微: \(sensitive)")
            for (entry, width) in zip(entries, [3, 2]) {
                let image = try await source.image(for: entry, maxPixelSize: nil)
                XCTAssertEqual(image.width, width)
            }
        }
    }

    /// 展開し終えて初めて壊れていると分かる子も、除外として数え、書きかけのファイルを残さない。
    func testDamagedNestedDataIsExcludedAndLeavesNoTemporaryFile() async throws {
        let marker = "damaged-\(UUID().uuidString).zip"
        let child = zipData([("page.avifs", png(width: 2)), ("padding.bin", Data(count: 600_000))])
        var outer = zipData([("cover.avifs", png(width: 3)), (marker, child)])
        let start = try XCTUnwrap(outer.range(of: child)).lowerBound
        outer[start + 400_000] = 1
        let url = tempDir.appendingPathComponent("damaged.zip")
        try outer.write(to: url)
        let source = try ArchiveSource(url: url)
        let entries = try await source.entries()
        XCTAssertEqual(entries.map(\.pathInBook), ["cover.avifs"])
        let excluded = await source.excludedChildCount()
        XCTAssertEqual(excluded, 1)
        let roots = await source.nestedRootsForTesting
        XCTAssertEqual(roots.count, 1)
        for root in roots {
            XCTAssertEqual((try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? [], [])
        }
    }

    /// サイズの分からない子も、残り容量を超えた時点で書くのをやめて省く。
    func testUnknownSizeChildStopsAtTheRemainingSpace() async throws {
        let child = zipData([("page.avifs", png(width: 2))])
        let factory = ArchiveEngineFactory(openFile: ArchiveEngineFactory.live.openFile, openData: { data, role in
            guard data == Data([0]) else { return try ArchiveEngineFactory.live.openData(data, role) }
            return SpoolTestArchiveEngine(groups: [-1], probe: SpoolEngineProbe(
                fileExtension: "zip", data: child, declaredSizes: [nil]))
        })
        for (room, expected) in [(child.count - 1, 0), (child.count, 1)] {
            let capacity = 256 << 20 + Int64(room)
            let pages = try await ArchiveSource.$testingNestedAvailableCapacity.withValue({ _ in capacity }) {
                let source = try ArchiveSource(data: Data([0]), name: "outer.7z", nestingDepth: 0,
                                               unlocker: NestedUnlocker(), persistenceKey: .file(path: "/unknown-size.7z"),
                                               sensitive: false, engineFactory: factory)
                return try await source.entries()
            }
            XCTAssertEqual(pages.count, expected, "残り \(room) バイト")
        }
    }

    /// 読まずに飛ばした子の位置を控えると、スプールが位置付きでない主書庫を引き取って主側を開き直す。
    func testChildDeclinedByItsDeclaredSizeDoesNotMoveThePrimaryCursor() async throws {
        let child = zipData([("page.avifs", png(width: 2))])
        let url = try writeZip(named: "declined.zip", [("cover.avifs", png(width: 3)), ("child.zip", child)])
        for (room, pages, cursor) in [(child.count - 1, 1, nil), (child.count, 2, 2)] as [(Int, Int, Int?)] {
            let capacity = 256 << 20 + Int64(room)
            let source = try ArchiveSource(url: url)
            let entries = try await ArchiveSource.$testingNestedAvailableCapacity.withValue({ _ in capacity }) {
                try await source.entries()
            }
            XCTAssertEqual(entries.count, pages, "残り \(room) バイト")
            let observed = await source.primaryCursorForTesting
            XCTAssertEqual(observed, cursor, "残り \(room) バイト")
        }
    }

    func testInsufficientSpaceSkipsNestedTempWrite() async throws {
        let child = zipData([("page.avifs", png(width: 2))])
        let url = try writeZip(named: "low-space.zip", [("child.zip", child)])
        let entries = try await ArchiveSource.$testingNestedAvailableCapacity.withValue({ _ in 0 }) {
            let source = try ArchiveSource(url: url)
            return try await source.entries()
        }
        XCTAssertTrue(entries.isEmpty)
    }

    func testLongNestedTempNamePreservesExtensionAndPages() async throws {
        try await ArchiveSource.$testingNestedAvailableCapacity.withValue({ _ in 100 << 30 }) {
            let name = String(repeating: "a", count: 252) + ".zip"
            let child = zipData([("page.avifs", png(width: 2))])
            let source = try ArchiveSource(url: writeZip(named: "long-name.zip", [(name, child)]))
            let entries = try await source.entries()
            XCTAssertEqual(entries.map(\.pathInBook), [name + "/page.avifs"])
        }
    }

    /// 幅をページの「内容マーカー」に使う(width が一致すれば正しい画像)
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

    /// 外側画像とネスト書庫のページが書庫の列挙順で 1 冊に組まれ、
    /// id が「外側=エントリ番号 / ネスト=序数×1M+連番」で衝突しないこと
    func testNestedPagesInterleaveInArchiveOrder() async throws {
        let url = try writeZip(named: "nested.zip", [
            ("00.png", png(width: 40)),
            ("innerA.zip", zipData([("a1.png", png(width: 41)), ("a2.png", png(width: 42))])),
            ("10.png", png(width: 43)),
            ("innerB.zip", zipData([("b1.png", png(width: 51)), ("b2.png", png(width: 52))])),
        ])
        let source = try ArchiveSource(url: url)
        let entries = try await source.entries()

        XCTAssertEqual(entries.map(\.pathInBook), [
            "00.png",
            "innerA.zip/a1.png", "innerA.zip/a2.png",
            "10.png",
            "innerB.zip/b1.png", "innerB.zip/b2.png",
        ])
        XCTAssertEqual(entries.map(\.id), [0, 1_000_000, 1_000_001, 2, 2_000_000, 2_000_001])
        XCTAssertEqual(Set(entries.map(\.id)).count, entries.count, "id が一意であること")

        // 各エントリが正しい画像に対応している(幅マーカーで検証)
        for (entry, width) in zip(entries, [40, 41, 42, 43, 51, 52]) {
            let image = try await source.image(for: entry, maxPixelSize: nil)
            XCTAssertEqual(image.width, width, "\(entry.pathInBook) の画像内容")
        }
    }

    /// 直接画像を持たず子書庫だけのソリッド 7z は、外側が .serial でも子が
    /// 並列可なら prefetch を並列化してよい(cooViewer-k7b)。従来は
    /// images.isEmpty→.serial 固定で常に非並列だった。ソリッド 7z の生成に
    /// 7zz を使うため、無い環境ではスキップ
    func testNestedOnlySolidArchiveSupportsParallelViaChildren() async throws {
        let sevenZip = "/opt/homebrew/bin/7zz"
        try XCTSkipUnless(
            FileManager.default.isExecutableFile(atPath: sevenZip), "7zz 不在")
        // 子 zip 2つ(各画像入り)だけを含む=外側 7z に直接画像なし(nested-only)
        let a = try writeZip(named: "childA.zip",
            [("a1.png", png(width: 41)), ("a2.png", png(width: 42))])
        let b = try writeZip(named: "childB.zip", [("b1.png", png(width: 51))])
        let out = tempDir.appendingPathComponent("nestedonly.7z")
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: sevenZip)
        proc.arguments = ["a", "-t7z", "-ms=on", "-bso0", "-bsp0",
                          out.path, a.path, b.path]
        try proc.run()
        proc.waitUntilExit()
        try XCTSkipUnless(proc.terminationStatus == 0, "7zz 生成失敗")

        let source = try ArchiveSource(url: out)
        let entries = try await source.entries()  // 子の自動展開を確定
        // 直接画像は無く、子書庫のページだけで構成される
        XCTAssertEqual(entries.map(\.pathInBook),
                       ["childA.zip/a1.png", "childA.zip/a2.png", "childB.zip/b1.png"])
        let parallel = await source.currentlySupportsParallelPageLoads()
        XCTAssertTrue(parallel, "子書庫だけのソリッド 7z は子が並列可なので並列可")
    }

    /// 同じ書庫を開き直しても id と並びが変わらない(ディスクの
    /// サムネイルキャッシュ <bookKey>/<id>.png の同一性の前提)こと
    func testEntriesAndCacheKeyStableAcrossReopen() async throws {
        let url = try writeZip(named: "stable.zip", [
            ("cover.png", png(width: 30)),
            ("inner.zip", zipData([("p1.png", png(width: 31)), ("p2.png", png(width: 32))])),
        ])
        let first = try ArchiveSource(url: url)
        let second = try ArchiveSource(url: url)
        let firstEntries = try await first.entries()
        let secondEntries = try await second.entries()
        XCTAssertEqual(firstEntries.map(\.id), secondEntries.map(\.id))
        XCTAssertEqual(firstEntries.map(\.pathInBook), secondEntries.map(\.pathInBook))

        let firstBook = await MainActor.run { Book(source: first, entries: firstEntries) }
        let secondBook = await MainActor.run { Book(source: second, entries: secondEntries) }
        await MainActor.run {
            XCTAssertEqual(firstBook.cacheKey, secondBook.cacheKey,
                           "開き直しで bookKey が変わらないこと")
        }
    }

    /// ネスト展開は 3 段まで(zip 爆弾対策)。4 段目は取り込まれないこと
    func testDepthCapStopsAtThirdLevel() async throws {
        let level4 = zipData([("L4.png", png(width: 24))])
        let level3 = zipData([("L3.png", png(width: 23)), ("level4.zip", level4)])
        let level2 = zipData([("L2.png", png(width: 22)), ("level3.zip", level3)])
        let url = try writeZip(named: "deep.zip", [
            ("L1.png", png(width: 21)),
            ("level2.zip", level2),
        ])
        let source = try ArchiveSource(url: url)
        let paths = try await source.entries().map(\.pathInBook)
        XCTAssertEqual(paths, [
            "L1.png",
            "level2.zip/L2.png",
            "level2.zip/level3.zip/L3.png",
        ])
        XCTAssertFalse(paths.contains { $0.contains("L4") }, "4 段目は展開しない")
    }

    /// 壊れたネスト書庫は黙って飛ばし、他のページは無傷なこと(仕様書 §4.17)
    func testCorruptNestedArchiveIsSkippedSilently() async throws {
        let url = try writeZip(named: "corrupt.zip", [
            ("00.png", png(width: 40)),
            ("broken.zip", Data([0x50, 0x4B, 0x03, 0x04, 0xFF, 0xFF, 0x00])),
            ("10.png", png(width: 43)),
        ])
        let source = try ArchiveSource(url: url)
        let entries = try await source.entries()
        XCTAssertEqual(entries.map(\.pathInBook), ["00.png", "10.png"])
        for (entry, width) in zip(entries, [40, 43]) {
            let image = try await source.image(for: entry, maxPixelSize: nil)
            XCTAssertEqual(image.width, width)
        }
    }

    /// ネストした PDF のページも同じ本に取り込まれ、描画できること
    func testNestedPDFPagesJoinBook() async throws {
        let pdfDocument = PDFDocument()
        for index in 0..<2 {
            let image = NSImage(size: NSSize(width: 40, height: 60))
            image.lockFocus()
            NSColor.white.setFill()
            NSRect(x: 0, y: 0, width: 40, height: 60).fill()
            image.unlockFocus()
            let page = try XCTUnwrap(PDFPage(image: image))
            pdfDocument.insert(page, at: index)
        }
        let pdfData = try XCTUnwrap(pdfDocument.dataRepresentation())
        let url = try writeZip(named: "withpdf.zip", [
            ("cover.png", png(width: 30)),
            ("inner.pdf", pdfData),
        ])
        let source = try ArchiveSource(url: url)
        let entries = try await source.entries()
        XCTAssertEqual(entries.count, 3)
        XCTAssertEqual(entries[0].pathInBook, "cover.png")
        XCTAssertTrue(entries[1].pathInBook.hasPrefix("inner.pdf/"))
        XCTAssertEqual(entries[1].id, 1_000_000)
        let pdfPage = try await source.image(for: entries[1], maxPixelSize: nil)
        XCTAssertGreaterThan(pdfPage.width, 0)
    }

    // MARK: - 暗号化されたネスト書庫/PDF(パスワード問い合わせ)

    /// 入力回数を数えるパスワード提供者
    private actor PromptCounter {
        private(set) var count = 0
        private let answer: String?
        init(answer: String?) { self.answer = answer }
        func provide() -> NestedPasswordAnswer? {
            count += 1
            return answer.map { NestedPasswordAnswer(password: $0, saveRequested: false) }
        }
    }

    /// zip CLI で暗号化 ZIP を作る(幅マーカー付き画像入り)
    private func encryptedZipData(widths: [Int], password: String,
                                  label: String) throws -> Data {
        let stage = tempDir.appendingPathComponent("enc-\(label)")
        try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: true)
        var arguments = ["-j", "-P", password,
                         stage.appendingPathComponent("out.zip").path]
        for (index, width) in widths.enumerated() {
            let file = stage.appendingPathComponent("p\(index + 1).png")
            try png(width: width).write(to: file)
            arguments.append(file.path)
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        process.arguments = arguments
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        return try Data(contentsOf: stage.appendingPathComponent("out.zip"))
    }

    /// zip CLI で「任意ファイルを内包する暗号化 ZIP」を作る(ネスト子を包む用)
    private func encryptedZipContaining(_ files: [(name: String, data: Data)],
                                        password: String, label: String) throws -> URL {
        let stage = tempDir.appendingPathComponent("encc-\(label)")
        try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: true)
        let out = stage.appendingPathComponent("out.zip")
        var arguments = ["-j", "-P", password, out.path]
        for file in files {
            let path = stage.appendingPathComponent(file.name)
            try file.data.write(to: path)
            arguments.append(path.path)
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        process.arguments = arguments
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        return out
    }

    /// 混在書庫(先頭エントリが非暗号化)では誤パスワードを受理しないこと。
    /// プローブが暗号化エントリを優先しないと、自動試行の誤値が無音で確定する
    /// (設計書 §2.4 パスワードマネージャーの強化点)
    func testMixedArchiveRejectsWrongPassword() async throws {
        // 先頭=非暗号化、後続=暗号化 の混在 zip を CLI で組む
        let stage = tempDir.appendingPathComponent("mixed")
        try FileManager.default.createDirectory(at: stage,
                                                withIntermediateDirectories: true)
        let plain = stage.appendingPathComponent("a-plain.png")
        let locked = stage.appendingPathComponent("b-locked.png")
        try png(width: 40).write(to: plain)
        try png(width: 41).write(to: locked)
        let zipURL = stage.appendingPathComponent("mixed.zip")
        for arguments in [["-j", zipURL.path, plain.path],
                          ["-j", "-P", "sesame", zipURL.path, locked.path]] {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
            process.arguments = arguments
            try process.run()
            process.waitUntilExit()
            XCTAssertEqual(process.terminationStatus, 0)
        }
        let source = try ArchiveSource(url: zipURL)
        let wrongAccepted = await source.checkAndSetPassword("wrong")
        XCTAssertEqual(wrongAccepted, .rejected, "誤パスワードが混在書庫で受理された")
        let correctAccepted = await source.checkAndSetPassword("sesame")
        XCTAssertEqual(correctAccepted, .accepted)
    }

    /// 暗号化書庫のスプールは平文で書かれず、読み出しは正しく復号されること
    /// (CWE-312: 自動解錠で無人スプールが走るため。設計書 §2.4)
    func testEncryptedArchiveSpoolIsNotPlaintext() async throws {
        let data = try encryptedZipData(widths: [40, 41], password: "sesame",
                                        label: "spool")
        let zipURL = tempDir.appendingPathComponent("enc-spool.zip")
        try data.write(to: zipURL)
        let source = try ArchiveSource(url: zipURL)
        let unlocked = await source.checkAndSetPassword("sesame")
        XCTAssertEqual(unlocked, .accepted)
        // ネットワーク相当のプロファイルでスプールを強制
        await source.applyMediaProfile(MediaProfile(mediaClass: .network))
        await source.beginBackgroundPreparation(spoolSizeLimit: .max)
        await source.waitForSpoolCompletion()
        let spooled = await source.spooledEntryCount
        XCTAssertEqual(spooled, 2)
        // スプールディレクトリの実ファイルに PNG マジックが現れないこと
        let root = ArchiveSource.spoolRoot()
        let pid = "\(ProcessInfo.processInfo.processIdentifier)-"
        let dirs = (try? FileManager.default.contentsOfDirectory(
            at: root, includingPropertiesForKeys: nil)) ?? []
        var checked = 0
        for dir in dirs where dir.lastPathComponent.hasPrefix(pid) {
            let files = (try? FileManager.default.contentsOfDirectory(
                at: dir, includingPropertiesForKeys: nil)) ?? []
            for file in files {
                guard let raw = try? Data(contentsOf: file), raw.count >= 4 else {
                    continue
                }
                XCTAssertNotEqual(raw.prefix(4), Data([0x89, 0x50, 0x4E, 0x47]),
                                  "暗号化書庫のスプールが平文 PNG のまま")
                checked += 1
            }
        }
        XCTAssertGreaterThan(checked, 0, "スプールファイルが見つからない")
        // 読み出しは復号を通って正しい画像になる
        let entries = try await source.entries()
        let image = try await source.image(for: entries[0], maxPixelSize: nil)
        XCTAssertEqual(image.width, 40)
    }

    func testEncryptedArchivePrefixAndResumedSpoolIsNotPlaintext() async throws {
        let files = (0..<4).map { (name: "p\($0).avifs", data: png(width: 40 + $0)) }
        let url = try encryptedZipContaining(files, password: "sesame", label: "prefix")
        let source = try ArchiveSource(url: url)
        let check = await source.checkAndSetPassword("sesame")
        XCTAssertEqual(check, .accepted)
        await source.applyMediaProfile(MediaProfile(mediaClass: .network))
        let limit = Int64(files.prefix(2).reduce(0) { $0 + $1.data.count + 28 })
        await source.beginSpooling(sizeLimit: limit)
        await source.waitForSpoolCompletion()
        let prefix = await source.spoolStats()
        XCTAssertTrue(prefix.paused)
        XCTAssertEqual(prefix.spooled, 2)
        let directory = await source.spoolDirectoryForTesting
        try assertSealedSpool(directory, expectedCount: 2)
        await source.beginSpooling(sizeLimit: 1 << 30)
        await source.waitForSpoolCompletion()
        let resumed = await source.spoolDirectoryForTesting
        XCTAssertEqual(directory, resumed)
        try assertSealedSpool(resumed, expectedCount: 4)
        let pages = try await source.entries()
        for (page, file) in zip(pages, files) {
            let data = await source.imageData(for: page)
            XCTAssertEqual(data, file.data)
        }
    }

    func testSpoolOfEncryptedArchiveIsSealedRegardlessOfPasswordPath() async throws {
        // 書庫の暗号化フラグだけでも封印する。保存済み・先行設定済みパスワードでも平文にしない(設計書 §5)。
        for setPassword in [false, true] {
            let probe = SpoolEngineProbe(encrypted: true)
            let factory = ArchiveEngineFactory(openFile: { _, _ in nil }, openData: { _, _ in
                SpoolTestArchiveEngine(groups: [0, 0], probe: probe)
            })
            let source = try ArchiveSource(data: Data([0]), name: "sealed.7z", nestingDepth: 0,
                unlocker: NestedUnlocker(), persistenceKey: .file(path: "/synthetic/sealed.7z"),
                sensitive: false, engineFactory: factory)
            if setPassword {
                let check = await source.checkAndSetPassword("sesame")
                XCTAssertEqual(check, .accepted)
            }
            await source.beginSpooling(sizeLimit: 1 << 30)
            await source.waitForSpoolCompletion()
            let directory = await source.spoolDirectoryForTesting
            try assertSealedSpool(directory, expectedCount: 2)
            let page = try await source.entries()[0]
            let data = await source.imageData(for: page)
            XCTAssertEqual(data, probe.data)
        }
    }

    private func assertSealedSpool(_ directory: URL?, expectedCount: Int) throws {
        let directory = try XCTUnwrap(directory)
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        XCTAssertEqual(files.count, expectedCount)
        let permissions = try FileManager.default.attributesOfItem(atPath: directory.path)[.posixPermissions] as? NSNumber
        XCTAssertEqual(permissions?.intValue, 0o700)
        for file in files {
            let raw = try Data(contentsOf: file)
            XCTAssertNotEqual(raw.prefix(4), Data([0x89, 0x50, 0x4e, 0x47]))
            XCTAssertNotEqual(raw.prefix(2), Data([0xff, 0xd8]))
            let permissions = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? NSNumber
            XCTAssertEqual(permissions?.intValue, 0o600)
        }
    }

    /// 暗号化されたネスト書庫は provider に問い合わせて解除し、本に取り込むこと
    func testEncryptedNestedChildUnlockedViaProvider() async throws {
        let inner = try encryptedZipData(widths: [41, 42], password: "sesame", label: "a")
        let url = try writeZip(named: "outer.zip", [
            ("00.png", png(width: 40)),
            ("locked.zip", inner),
        ])
        let prompts = PromptCounter(answer: "sesame")
        let unlocker = NestedUnlocker(provider: { _, _ in await prompts.provide() })
        let source = try ArchiveSource(url: url, unlocker: unlocker)
        let entries = try await source.entries()
        XCTAssertEqual(entries.map(\.pathInBook),
                       ["00.png", "locked.zip/p1.png", "locked.zip/p2.png"])
        let image = try await source.image(for: entries[1], maxPixelSize: nil)
        XCTAssertEqual(image.width, 41)
        let count = await prompts.count
        XCTAssertEqual(count, 1)
    }

    /// 暗号化親のネスト子は復号済み平文を temp に書かずメモリから開くこと
    /// (cooViewer-6ax。旧実装では書庫のパス直読みのため平文 temp が残った)
    func testEncryptedParentNestedChildOpensFromMemory() async throws {
        // 平文の inner 書庫(この幅の PNG は本テスト固有の内容マーカー)を、
        // "sesame" で暗号化した outer に内包する
        let innerData = zipData([("p1.png", png(width: 37)), ("p2.png", png(width: 38))])
        let outerURL = try encryptedZipContaining([("inner.zip", innerData)],
                                                  password: "sesame", label: "6ax")
        let source = try ArchiveSource(url: outerURL)
        let encrypted = await source.isEncrypted()
        XCTAssertTrue(encrypted, "outer が暗号化として認識されること")
        let unlocked = await source.checkAndSetPassword("sesame")
        XCTAssertEqual(unlocked, .accepted)

        // ネスト子のページがメモリ経由で正しく展開できること
        let entries = try await source.entries()
        XCTAssertEqual(entries.map(\.pathInBook),
                       ["inner.zip/p1.png", "inner.zip/p2.png"])
        let image0 = try await source.image(for: entries[0], maxPixelSize: nil)
        let image1 = try await source.image(for: entries[1], maxPixelSize: nil)
        XCTAssertEqual(image0.width, 37)
        XCTAssertEqual(image1.width, 38)

        // 復号済み inner 書庫の平文が temp spool のどこにも書かれていないこと
        let root = ArchiveSource.spoolRoot()
        let pid = "\(ProcessInfo.processInfo.processIdentifier)-"
        let dirs = (try? FileManager.default.contentsOfDirectory(
            at: root, includingPropertiesForKeys: nil)) ?? []
        for dir in dirs where dir.lastPathComponent.hasPrefix(pid) {
            let files = (try? FileManager.default.contentsOfDirectory(
                at: dir, includingPropertiesForKeys: nil)) ?? []
            for file in files {
                let raw = try? Data(contentsOf: file)
                XCTAssertNotEqual(raw, innerData,
                                  "暗号化親のネスト子が平文 temp に書かれている")
            }
        }
    }

    /// キャンセル(nil)なら子を本から外し、以降は尋ねないこと
    func testEncryptedNestedChildSkippedOnCancel() async throws {
        let innerA = try encryptedZipData(widths: [41], password: "one", label: "a")
        let innerB = try encryptedZipData(widths: [51], password: "two", label: "b")
        let url = try writeZip(named: "outer.zip", [
            ("00.png", png(width: 40)),
            ("lockedA.zip", innerA),
            ("lockedB.zip", innerB),
        ])
        let prompts = PromptCounter(answer: nil)
        let unlocker = NestedUnlocker(provider: { _, _ in await prompts.provide() })
        let source = try ArchiveSource(url: url, unlocker: unlocker)
        let entries = try await source.entries()
        XCTAssertEqual(entries.map(\.pathInBook), ["00.png"])
        let count = await prompts.count
        XCTAssertEqual(count, 1, "キャンセル後は 2 つ目の子で尋ねないこと")
    }

    /// 一度入力されたパスワードは兄弟のネスト書庫へ再利用して尋ね直さないこと
    func testEnteredPasswordReusedForSiblingChildren() async throws {
        let innerA = try encryptedZipData(widths: [41], password: "sesame", label: "a")
        let innerB = try encryptedZipData(widths: [51], password: "sesame", label: "b")
        let url = try writeZip(named: "outer.zip", [
            ("lockedA.zip", innerA),
            ("lockedB.zip", innerB),
        ])
        let prompts = PromptCounter(answer: "sesame")
        let unlocker = NestedUnlocker(provider: { _, _ in await prompts.provide() })
        let source = try ArchiveSource(url: url, unlocker: unlocker)
        let entries = try await source.entries()
        XCTAssertEqual(entries.map(\.pathInBook),
                       ["lockedA.zip/p1.png", "lockedB.zip/p1.png"])
        let count = await prompts.count
        XCTAssertEqual(count, 1, "同じパスワードの 2 冊目は既知パスワードで解けること")
    }

    /// 暗号化されたネスト PDF も provider 経由で解除されること
    func testEncryptedNestedPDFUnlockedViaProvider() async throws {
        let pdfDocument = PDFDocument()
        let image = NSImage(size: NSSize(width: 40, height: 60))
        image.lockFocus()
        NSColor.white.setFill()
        NSRect(x: 0, y: 0, width: 40, height: 60).fill()
        image.unlockFocus()
        let page = try XCTUnwrap(PDFPage(image: image))
        pdfDocument.insert(page, at: 0)
        let pdfData = try XCTUnwrap(pdfDocument.dataRepresentation(options: [
            PDFDocumentWriteOption.userPasswordOption: "sesame",
            PDFDocumentWriteOption.ownerPasswordOption: "sesame",
        ]))
        let url = try writeZip(named: "withlockedpdf.zip", [
            ("cover.png", png(width: 30)),
            ("locked.pdf", pdfData),
        ])
        let prompts = PromptCounter(answer: "sesame")
        let unlocker = NestedUnlocker(provider: { _, _ in await prompts.provide() })
        let source = try ArchiveSource(url: url, unlocker: unlocker)
        let entries = try await source.entries()
        XCTAssertEqual(entries.count, 2)
        XCTAssertTrue(entries[1].pathInBook.hasPrefix("locked.pdf/"))
        let rendered = try await source.image(for: entries[1], maxPixelSize: nil)
        XCTAssertGreaterThan(rendered.width, 0)
    }

    /// provider なし(既知パスワードもなし)なら従来どおり黙って外すこと
    func testEncryptedNestedChildSkippedWithoutProvider() async throws {
        let inner = try encryptedZipData(widths: [41], password: "sesame", label: "a")
        let url = try writeZip(named: "outer.zip", [
            ("00.png", png(width: 40)),
            ("locked.zip", inner),
        ])
        let source = try ArchiveSource(url: url)
        let entries = try await source.entries()
        XCTAssertEqual(entries.map(\.pathInBook), ["00.png"])
        // スキップの記録(準備済みソースの使い回し判定に使う)
        let skipped = await source.hasSkippedLockedContent()
        XCTAssertTrue(skipped)
    }

    /// 解除に成功した本はスキップ記録なし(準備済みソースを使い回してよい)
    func testUnlockedBookReportsNoSkippedContent() async throws {
        let inner = try encryptedZipData(widths: [41], password: "sesame", label: "a")
        let url = try writeZip(named: "outer.zip", [("locked.zip", inner)])
        let prompts = PromptCounter(answer: "sesame")
        let unlocker = NestedUnlocker(provider: { _, _ in await prompts.provide() })
        let source = try ArchiveSource(url: url, unlocker: unlocker)
        _ = try await source.entries()
        let skipped = await source.hasSkippedLockedContent()
        XCTAssertFalse(skipped)
    }

    /// サムネイルキャッシュがネスト id でも衝突せず、正しい画像を保存すること
    func testThumbnailCacheKeysNestedIDsSeparately() async throws {
        let url = try writeZip(named: "cache.zip", [
            ("outer.png", png(width: 40)),
            ("inner.zip", zipData([("in.png", png(width: 41))])),
        ])
        let source = try ArchiveSource(url: url)
        let entries = try await source.entries()
        let cacheRoot = tempDir.appendingPathComponent("thumbs")
        let cache = ThumbnailCache(diskRoot: cacheRoot, pressure: FixedMemoryPressure())

        let outerResult = await cache.thumbnail(for: entries[0], in: source, bookKey: "K")
        let nestedResult = await cache.thumbnail(for: entries[1], in: source, bookKey: "K")
        // 保存は表示の返却と独立するため、ディスク検証前に完了を待つ(設計書 §5、§7.6)。
        await DeferredImageWriter.shared.waitForPendingWrites()
        let outer = try XCTUnwrap(outerResult)
        let nested = try XCTUnwrap(nestedResult)
        XCTAssertEqual(outer.width, 40)
        XCTAssertEqual(nested.width, 41)

        // 解像度別キー(既定 200→256 バケット。cooViewer-vbv)。外側/ネストの
        // id が別ファイルになることの確認が趣旨(衝突しない)
        let fm = FileManager.default
        XCTAssertTrue(fm.fileExists(
            atPath: cacheRoot.appendingPathComponent("K/0@256.heic").path))
        XCTAssertTrue(fm.fileExists(
            atPath: cacheRoot.appendingPathComponent("K/1000000@256.heic").path))
    }
}

/// 実物の書庫を読みながら、どのエントリをメモリへ・どのエントリをファイルへ展開したかを記録する。
private final class NestedReadRecordingEngine: ArchiveEngine {
    struct Reads {
        var memory: [Int32] = []
        var files: [Int32] = []
    }
    private let engine: any ArchiveEngine
    private let reads: OSAllocatedUnfairLock<Reads>

    init(engine: any ArchiveEngine, reads: OSAllocatedUnfairLock<Reads>) {
        self.engine = engine
        self.reads = reads
    }

    func contents(ofEntry index: Int32) -> Data? { engine.contents(ofEntry: index) }
    func readContents(ofEntry index: Int32) throws -> Data {
        reads.withLock { $0.memory.append(index) }
        return try engine.readContents(ofEntry: index)
    }
    func extract(entry index: Int32, to fileURL: URL, byteLimit: Int64) throws -> Int64? {
        reads.withLock { $0.files.append(index) }
        return try engine.extract(entry: index, to: fileURL, byteLimit: byteLimit)
    }
    func numberOfEntries() -> Int32 { engine.numberOfEntries() }
    func name(ofEntry index: Int32) -> String? { engine.name(ofEntry: index) }
    func uncompressedSize(ofEntry index: Int32) -> Int64 { engine.uncompressedSize(ofEntry: index) }
    func entryHasSize(_ index: Int32) -> Bool { engine.entryHasSize(index) }
    func entryIsDirectory(_ index: Int32) -> Bool { engine.entryIsDirectory(index) }
    func entryIsEncrypted(_ index: Int32) -> Bool { engine.entryIsEncrypted(index) }
    func isEncrypted() -> Bool { engine.isEncrypted() }
    func setPassword(_ password: String) { engine.setPassword(password) }
    func solidGroup(ofEntry index: Int32) -> Int32 { engine.solidGroup(ofEntry: index) }
}
