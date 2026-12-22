import XCTest
@testable import PrintAppearanceKit

/// 網点処理エンジンの性質の検査(設計書 §5)。合成ページだけを使い、期待バイト列は持たない
/// (出力は OS の vDSP・libm・GPU に依存するため、性質と「CPU 経路から 1 階調以内」を確かめる)。
/// GPU を使う検査は、エンジンが GPU の経路を用意できない環境(Metal が無い・カーネルの前提を満たさない)では飛ばす
final class PrintAppearanceEngineTests: XCTestCase {

    // MARK: - 速度

    /// エンジンは Debug のアプリからでも最適化済み(-O)のフレームワークとして呼ばれる。温まった後の
    /// 1362x2046 の 1 ページは -O で 0.3 秒未満、最適化なしでは 4 秒を超えるので、1 秒未満であることで
    /// 確かめる(遅い CI の実行機でも誤って落ちず、最適化なしは確実に落ちる境目)
    func testOptimizedEngineProcessesFullPageQuickly() throws {
        try Self.requireGPUPath()
        let W = 1362, H = 2046
        let page = try PrintAppearancePage(luma: PrintAppearanceTestPages.mix(width: W, height: H), width: W, height: H)
        let engine = PrintAppearanceEngine(mode: .automatic)
        _ = try engine.process(page, level: .standard, threads: 8)   // カーネルのコンパイルと記憶域の確保
        var best = Double.infinity
        for _ in 0..<5 {
            let start = DispatchTime.now().uptimeNanoseconds
            let gray = try engine.process(page, level: .standard, threads: 8)
            best = min(best, Double(DispatchTime.now().uptimeNanoseconds - start) / 1e9)
            XCTAssertTrue(gray.changed)
        }
        print("PrintAppearanceEngineTests: 1362x2046 の温まった 1 ページの最短時間 \(best) 秒")
        XCTAssertLessThan(best, 1.0, "温まった 1 ページの最短時間 \(best) 秒")
    }

    // MARK: - 出力の性質

    /// 一様なページ(0 / 128 / 255)は変わらない
    func testFlatPagesStayUnchanged() throws {
        for mode in Self.modes() {
            let engine = PrintAppearanceEngine(mode: mode)
            for value in [UInt8(0), 128, 255] {
                let luma = PrintAppearanceTestPages.flat(width: 256, height: 256, value: value)
                for level in PrintAppearanceLevel.allCases {
                    let gray = try engine.process(try PrintAppearancePage(luma: luma, width: 256, height: 256),
                                                  level: level, threads: 4)
                    XCTAssertFalse(gray.changed, "\(mode) \(value) \(level)")
                    XCTAssertEqual(Self.bytes(gray), luma, "\(mode) \(value) \(level)")
                }
            }
        }
    }

    /// 紙の本では見分けられない細かい網点(高さ 2048 px のページで周期 4 px)は変調の大部分を失う
    func testFineScreenLosesItsModulation() throws {
        let W = 512, H = 2048
        let luma = PrintAppearanceTestPages.screen(width: W, height: H, period: 4, angle: 45)
        let rect = (x0: 64, y0: 64, x1: W - 64, y1: H - 64)
        let before = PrintAppearanceTestPages.modulation(luma, width: W, rect: rect)
        for mode in Self.modes() {
            let engine = PrintAppearanceEngine(mode: mode)
            for level in PrintAppearanceLevel.allCases {
                let gray = try engine.process(try PrintAppearancePage(luma: luma, width: W, height: H), level: level,
                                              threads: 4)
                let after = PrintAppearanceTestPages.modulation(Self.bytes(gray), width: W, rect: rect)
                XCTAssertTrue(gray.changed)
                XCTAssertLessThan(after, before * 0.5, "\(mode) \(level): \(before) -> \(after)")
            }
        }
    }

    /// 見分けられる粗い網点(周期 11 px)は基本の周期を保つ
    func testCoarseScreenKeepsItsFundamental() throws {
        let W = 512, H = 2048
        let luma = PrintAppearanceTestPages.screen(width: W, height: H, period: 11, angle: 45)
        let rect = (x0: 64, y0: 64, x1: W - 64, y1: H - 64)
        let before = PrintAppearanceTestPages.modulation(luma, width: W, rect: rect)
        for mode in Self.modes() {
            let engine = PrintAppearanceEngine(mode: mode)
            for level in PrintAppearanceLevel.allCases {
                let gray = try engine.process(try PrintAppearancePage(luma: luma, width: W, height: H), level: level,
                                              threads: 4)
                let after = PrintAppearanceTestPages.modulation(Self.bytes(gray), width: W, rect: rect)
                XCTAssertGreaterThan(after, before * 0.95, "\(mode) \(level): \(before) -> \(after)")
            }
        }
    }

    /// 線画と文字は残る: 線と紙の平均はほぼ変わらず、変わる画素はわずか
    func testLineArtKeepsItsContrast() throws {
        let W = 512, H = 2048
        let luma = PrintAppearanceTestPages.lineArt(width: W, height: H)
        for mode in Self.modes() {
            let engine = PrintAppearanceEngine(mode: mode)
            for level in PrintAppearanceLevel.allCases {
                let out = Self.bytes(try engine.process(try PrintAppearancePage(luma: luma, width: W, height: H),
                                                        level: level, threads: 4))
                var inkIn = 0.0, inkOut = 0.0, inkCount = 0, paperIn = 0.0, paperOut = 0.0, paperCount = 0, changed = 0
                for i in 0..<(W * H) {
                    if luma[i] <= 20 {
                        inkIn += Double(luma[i]); inkOut += Double(out[i]); inkCount += 1
                    } else {
                        paperIn += Double(luma[i]); paperOut += Double(out[i]); paperCount += 1
                    }
                    if out[i] != luma[i] { changed += 1 }
                }
                XCTAssertGreaterThan(inkCount, 10_000)
                XCTAssertEqual(inkOut / Double(inkCount), inkIn / Double(inkCount), accuracy: 1, "\(mode) \(level)")
                XCTAssertEqual(paperOut / Double(paperCount), paperIn / Double(paperCount), accuracy: 1, "\(mode) \(level)")
                XCTAssertLessThan(Double(changed) / Double(W * H), 0.01, "\(mode) \(level)")
            }
        }
    }

    /// 既定の経路(GPU)は CPU だけの厳密な経路から 1 階調より離れない
    func testDefaultPathStaysWithinOneLevelOfCPUPath() throws {
        try Self.requireGPUPath()
        let W = 512, H = 2048
        let page = try PrintAppearancePage(luma: PrintAppearanceTestPages.mix(width: W, height: H), width: W, height: H)
        let gpu = PrintAppearanceEngine(mode: .automatic), cpu = PrintAppearanceEngine(mode: .cpuOnly)
        let input = page.luma
        for level in PrintAppearanceLevel.allCases {
            let a = Self.bytes(try gpu.process(page, level: level, threads: 4))
            let b = Self.bytes(try cpu.process(page, level: level, threads: 4))
            var maxDifference = 0, changed = 0
            for i in 0..<(W * H) {
                maxDifference = max(maxDifference, abs(Int(a[i]) - Int(b[i])))
                if b[i] != input[i] { changed += 1 }
            }
            XCTAssertGreaterThan(changed, 0, "\(level)")
            XCTAssertLessThanOrEqual(maxDifference, 1, "\(level)")
        }
    }

    /// 出力は並列数によらない
    func testOutputDoesNotDependOnThreadCount() throws {
        let W = 512, H = 2048
        let page = try PrintAppearancePage(luma: PrintAppearanceTestPages.mix(width: W, height: H), width: W, height: H)
        let many = max(2, ProcessInfo.processInfo.activeProcessorCount)
        for mode in Self.modes() {
            let engine = PrintAppearanceEngine(mode: mode)
            let two = Self.bytes(try engine.process(page, level: .standard, threads: 2))
            let all = Self.bytes(try engine.process(page, level: .standard, threads: many))
            let one = Self.bytes(try engine.process(page, level: .standard, threads: 1))
            XCTAssertEqual(two, all, "\(mode)")
            XCTAssertEqual(two, one, "\(mode)")
        }
    }

    /// 記憶域は伸びるだけなので、大きいページの後に小さいページを処理しても結果は同じ
    func testSameBytesAfterALargerPage() throws {
        let small = try PrintAppearancePage(luma: PrintAppearanceTestPages.mix(width: 384, height: 1024, seed: 11),
                                            width: 384, height: 1024)
        let large = try PrintAppearancePage(luma: PrintAppearanceTestPages.mix(width: 768, height: 2048, seed: 12),
                                            width: 768, height: 2048)
        for mode in Self.modes() {
            let engine = PrintAppearanceEngine(mode: mode)
            let first = Self.bytes(try engine.process(small, level: .strong, threads: 4))
            _ = try engine.process(large, level: .strong, threads: 4)
            let again = Self.bytes(try engine.process(small, level: .strong, threads: 4))
            XCTAssertEqual(first, again, "\(mode)")
            // 別のエンジンで初めて処理した結果とも一致する
            let fresh = Self.bytes(try PrintAppearanceEngine(mode: mode).process(small, level: .strong, threads: 4))
            XCTAssertEqual(first, fresh, "\(mode)")
        }
    }

    /// 出力の行は 16 バイト境界に揃い、行末の詰め物は 0
    func testOutputRowsAreAlignedAndPadded() throws {
        let W = 333, H = 257
        let luma = PrintAppearanceTestPages.flat(width: W, height: H, value: 77)
        let gray = try PrintAppearanceEngine(mode: .cpuOnly).process(try PrintAppearancePage(luma: luma, width: W, height: H),
                                                                     level: .standard, threads: 2)
        XCTAssertEqual(gray.width, W)
        XCTAssertEqual(gray.height, H)
        XCTAssertEqual(gray.bytesPerRow % 16, 0)
        XCTAssertGreaterThanOrEqual(gray.bytesPerRow, W)
        XCTAssertEqual(gray.pixels.count, gray.bytesPerRow * H)
        gray.pixels.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            for y in 0..<H {
                for x in W..<gray.bytesPerRow { XCTAssertEqual(raw[y * gray.bytesPerRow + x], 0) }
            }
        }
        XCTAssertEqual(Self.bytes(gray), luma)
    }

    // MARK: - 入力の扱い

    /// 辺が 128 px 未満のページはエンジンが断る(素通しの判断は呼び出し側が先に行う)
    func testRejectsPagesSmallerThanOneTile() throws {
        let engine = PrintAppearanceEngine(mode: .cpuOnly)
        for (w, h) in [(127, 512), (512, 127)] {
            let page = try PrintAppearancePage(luma: PrintAppearanceTestPages.flat(width: w, height: h, value: 200),
                                               width: w, height: h)
            XCTAssertThrowsError(try engine.process(page, level: .standard, threads: 2)) { error in
                guard case PrintAppearanceError.unsupportedPage = error else {
                    return XCTFail("想定外のエラー \(error)")
                }
            }
        }
        let edge = try PrintAppearancePage(luma: PrintAppearanceTestPages.flat(width: 128, height: 128, value: 200),
                                           width: 128, height: 128)
        XCTAssertNoThrow(try engine.process(edge, level: .standard, threads: 2))
    }

    func testPageRejectsMismatchedLumaSize() {
        XCTAssertThrowsError(try PrintAppearancePage(luma: [UInt8](repeating: 0, count: 10), width: 4, height: 4))
        XCTAssertThrowsError(try PrintAppearancePage(luma: [], width: 0, height: 0))
    }

    /// 強め は高さ 800 px 未満のページでは 標準 に留める。他の段階は高さによらない
    func testEffectiveLevelCapsStrongBelow800px() {
        XCTAssertEqual(PrintAppearance.effectiveLevel(.strong, heightPx: 799), .standard)
        XCTAssertEqual(PrintAppearance.effectiveLevel(.strong, heightPx: 800), .strong)
        XCTAssertEqual(PrintAppearance.effectiveLevel(.standard, heightPx: 799), .standard)
        XCTAssertEqual(PrintAppearance.effectiveLevel(.low, heightPx: 100), .low)
        XCTAssertEqual(PrintAppearanceLevel.low.distanceMM, 250)
        XCTAssertEqual(PrintAppearanceLevel.standard.distanceMM, 300)
        XCTAssertEqual(PrintAppearanceLevel.strong.distanceMM, 400)
    }

    /// process は高さ 799 px のページの 強め を 標準 として処理し、800 px では 強め のまま処理する
    func testProcessAppliesTheLevelCapAt800px() throws {
        let engine = PrintAppearanceEngine(mode: .cpuOnly)
        for height in [799, 800] {
            let page = try PrintAppearancePage(
                luma: PrintAppearanceTestPages.screen(width: 512, height: height, period: 3, angle: 45),
                width: 512, height: height)
            let standard = Self.bytes(try engine.process(page, level: .standard, threads: 4))
            let strong = Self.bytes(try engine.process(page, level: .strong, threads: 4))
            if height < 800 {
                XCTAssertEqual(strong, standard)
            } else {
                XCTAssertNotEqual(strong, standard)
            }
        }
    }

    // MARK: - 止める位置

    /// 合成ページの通常の処理は 6 つの停止位置をすべて通る(パス 1 は 3 チャンク、位相揃いは複数の回)。
    /// どの位置で止めても stopped を投げ、同じエンジンで処理し直すと止めなかったときと同じバイトになる
    func testStopsAtEveryPointAndRecovers() throws {
        let page = try PrintAppearancePage(luma: PrintAppearanceTestPages.mix(width: 384, height: 1024, seed: 11),
                                           width: 384, height: 1024)
        for mode in Self.modes() {
            let engine = PrintAppearanceEngine(mode: mode)
            var seen: [PrintAppearanceStopPoint] = []
            let reference = Self.bytes(try engine.process(page, level: .standard, threads: 4) { point in
                seen.append(point)
                return false
            })
            XCTAssertEqual(Set(seen), Set(PrintAppearanceStopPoint.allCases), "\(mode)")
            XCTAssertEqual(seen.first, .beforeRun, "\(mode)")
            XCTAssertEqual(seen.last, .beforeOutput, "\(mode)")
            XCTAssertGreaterThanOrEqual(seen.filter { $0 == .betweenPass1Chunks }.count, 2, "\(mode)")
            XCTAssertGreaterThanOrEqual(seen.filter { $0 == .betweenFillRounds }.count, 2, "\(mode)")
            for point in PrintAppearanceStopPoint.allCases {
                // 同じ位置を何度も通るものは、最初と最後の両方で止めてみる
                let visits = seen.filter { $0 == point }.count
                for stopAt in Set([1, visits]) {
                    var reached = 0
                    XCTAssertThrowsError(try engine.process(page, level: .standard, threads: 4) { p in
                        if p == point { reached += 1 }
                        return p == point && reached == stopAt
                    }) { error in
                        XCTAssertEqual(error as? PrintAppearanceError, .stopped(point), "\(mode) \(point)")
                    }
                    let again = Self.bytes(try engine.process(page, level: .standard, threads: 4))
                    XCTAssertEqual(again, reference, "\(mode) \(point) #\(stopAt)")
                }
            }
            XCTAssertEqual(engine.status.gpuFallbackPages, 0, "止めたページは GPU の失敗に数えない")
        }
    }

    /// パス 1 の途中で止めた直後に別のページを処理しても、どちらのページも新しいエンジンと同じバイトになる
    /// (止める前に積んだ GPU の仕事を待ってから戻るので、共有の記憶域へ遅れて書かれない)
    func testStopInPass1ThenOtherPageGivesFreshBytes() throws {
        let first = try PrintAppearancePage(luma: PrintAppearanceTestPages.mix(width: 512, height: 2048, seed: 21),
                                            width: 512, height: 2048)
        let second = try PrintAppearancePage(luma: PrintAppearanceTestPages.mix(width: 384, height: 1024, seed: 22),
                                             width: 384, height: 1024)
        for mode in Self.modes() {
            let expectedFirst = Self.bytes(try PrintAppearanceEngine(mode: mode).process(first, level: .low, threads: 4))
            let expectedSecond = Self.bytes(try PrintAppearanceEngine(mode: mode).process(second, level: .low, threads: 4))
            let engine = PrintAppearanceEngine(mode: mode)
            XCTAssertThrowsError(try engine.process(first, level: .low, threads: 4) { $0 == .betweenPass1Chunks })
            XCTAssertEqual(Self.bytes(try engine.process(second, level: .low, threads: 4)), expectedSecond, "\(mode)")
            XCTAssertEqual(Self.bytes(try engine.process(first, level: .low, threads: 4)), expectedFirst, "\(mode)")
        }
    }

    // MARK: - 作業域の予約と記憶域

    /// 予約(reserve)は出力を変えない。予約した大きさに収まるページは記憶域を確保し直さず、
    /// 128 px 単位の切り上げに収まる少し大きなページも確保し直さない(設計書 §5)
    func testReserveKeepsBytesAndAvoidsRegrowth() throws {
        let page = try PrintAppearancePage(luma: PrintAppearanceTestPages.mix(width: 384, height: 1000, seed: 31),
                                           width: 384, height: 1000)
        let slightlyLarger = try PrintAppearancePage(
            luma: PrintAppearanceTestPages.mix(width: 380, height: 1020, seed: 32), width: 380, height: 1020)
        for mode in Self.modes() {
            let expected = Self.bytes(try PrintAppearanceEngine(mode: mode).process(page, level: .standard, threads: 4))
            let expectedLarger = Self.bytes(try PrintAppearanceEngine(mode: mode).process(slightlyLarger,
                                                                                         level: .standard, threads: 4))
            let engine = PrintAppearanceEngine(mode: mode)
            try engine.reserve(width: 384, height: 1000, threads: 4)
            let reserved = engine.linearStoreBytesForTesting
            XCTAssertGreaterThanOrEqual(reserved, 384 * 1024 * 4, "128 px 単位に切り上げて確保する \(mode)")
            XCTAssertGreaterThan(engine.status.workingBytes, 0, "\(mode)")
            XCTAssertEqual(Self.bytes(try engine.process(page, level: .standard, threads: 4)), expected, "\(mode)")
            XCTAssertEqual(engine.linearStoreBytesForTesting, reserved, "予約した大きさのページで確保し直さない \(mode)")
            XCTAssertEqual(Self.bytes(try engine.process(slightlyLarger, level: .standard, threads: 4)), expectedLarger,
                           "\(mode)")
            XCTAssertEqual(engine.linearStoreBytesForTesting, reserved, "切り上げに収まるページで確保し直さない \(mode)")
            // 辺が 128 px 未満の予約は何もしない
            let fresh = PrintAppearanceEngine(mode: mode)
            try fresh.reserve(width: 100, height: 1000, threads: 4)
            XCTAssertEqual(fresh.linearStoreBytesForTesting, 0, "\(mode)")
        }
        XCTAssertEqual(PrintAppearanceEngine.storeExtent(3000), 3072)
        XCTAssertEqual(PrintAppearanceEngine.storeExtent(4451), 4480)
        XCTAssertEqual(PrintAppearanceEngine.storeExtent(256), 256)
    }

    /// ページ大の輝度・出力・描き直し・縮小の出力は malloc ではなく仮想記憶に置く(手放したらすぐ OS へ返す。
    /// 設計書 §5)。仮想記憶の領域は頁の境目から始まり、malloc の管理外(malloc_size が 0)
    func testPageSizedBuffersLiveOutsideMalloc() throws {
        func assertVirtualMemory(_ pointer: UnsafeRawPointer, _ name: String) {
            XCTAssertEqual(Int(bitPattern: pointer) % Int(getpagesize()), 0, "\(name) は頁の境目から")
            XCTAssertEqual(malloc_size(pointer), 0, "\(name) は malloc の外")
        }
        let page = try PrintAppearancePage(luma: PrintAppearanceTestPages.mix(width: 512, height: 1024), width: 512,
                                           height: 1024)
        page.withLuma { assertVirtualMemory(UnsafeRawPointer($0.baseAddress!), "輝度") }
        for mode in Self.modes() {
            let gray = try PrintAppearanceEngine(mode: mode).process(page, level: .standard, threads: 4)
            gray.pixels.withUnsafeBytes { assertVirtualMemory($0.baseAddress!, "エンジンの出力 \(mode)") }
            let reduced = try PrintAppearance.reduce(gray, width: 256, height: 512)
            reduced.pixels.withUnsafeBytes { assertVirtualMemory($0.baseAddress!, "縮小の出力 \(mode)") }
            // CGImage へ包んでも複製しない
            let image = try XCTUnwrap(gray.makeImage())
            let provided = try XCTUnwrap(image.dataProvider?.data)
            gray.pixels.withUnsafeBytes {
                XCTAssertEqual(UnsafeRawPointer(CFDataGetBytePtr(provided)), $0.baseAddress, "\(mode)")
            }
        }
        let plane = try FloatPlane(count: 300_000)
        assertVirtualMemory(UnsafeRawPointer(plane.ptr), "CPU の経路の作業面")
        XCTAssertTrue((0..<plane.count).allSatisfy { plane.ptr[$0] == 0 }, "作業面は 0 で埋まっている")
        let store = Store(nil)
        let raw = try store.ensure(1 << 20)
        assertVirtualMemory(UnsafeRawPointer(raw), "CPU の経路の記憶域")
        let grown = try store.ensure(3 << 20)
        assertVirtualMemory(UnsafeRawPointer(grown), "伸ばした記憶域")
        XCTAssertEqual(store.length, 3 << 20)
    }

    /// 段ごとに GPU と CPU を選ぶ混在の経路(EngineOptions)。前段を積む位置を変えても、絞り込みつきの CPU の段は
    /// CPU だけの経路と、CPU のパス 1 と GPU の段は既定の経路とバイト単位で一致する。どの組み合わせも CPU だけの
    /// 経路から 1 階調以内で、別のページの後に処理しても新しい作業域と同じバイトになる(delta の 0 埋めや前段の
    /// 結果が前のページから残らない)
    func testMixedStageOptionsKeepTheirReferences() throws {
        try Self.requireGPUPath()
        let g = try GPUContext()
        let W = 512, H = 1024
        let pageA = PrintAppearanceTestPages.mix(width: W, height: H, seed: 21)
        let pageB = PrintAppearanceTestPages.mix(width: W, height: H, seed: 22)
        let geo = Geometry(pageHeightMM: PrintAppearance.pageHeightMM,
                           distanceMM: PrintAppearance.effectiveLevel(.standard, heightPx: H).distanceMM, pageHeightPx: H)
        /// pages を順に同じ作業域で処理し、最後のページの出力を返す
        func run(_ options: EngineOptions, _ pages: [[UInt8]]) throws -> [UInt8] {
            let engine = try Descreener(params: .printAppearance, a2: .printAppearance, options: options,
                                        gpu: options.needsGPU ? g : nil, threads: 4)
            var out: [UInt8] = []
            for luma in pages {
                _ = try luma.withUnsafeBufferPointer {
                    try engine.run(src: $0.baseAddress!, W: W, H: H, geo: geo, threads: 4)
                }
                out = Array(UnsafeBufferPointer(start: engine.output, count: W * H))
            }
            return out
        }
        let cpu = try run(.cpuOnly, [pageB]), automatic = try run(.automatic, [pageB])
        XCTAssertNotEqual(cpu, pageB, "網点のあるページなのに変わらない")
        let mixed: [EngineOptions] = [
            EngineOptions(prefilter: true, pass2: .cpu, post: .cpu),
            EngineOptions(prefilter: false, pass2: .gpu, post: .gpu),
            EngineOptions(prefilter: true, pass2: .gpu, post: .cpu),
            EngineOptions(prefilter: true, pass2: .cpu, post: .gpu),
            .automatic,
        ]
        for options in mixed {
            let fresh = try run(options, [pageB])
            XCTAssertEqual(try run(options, [pageA, pageB]), fresh, "\(options)")
            var maxDifference = 0
            for i in 0..<(W * H) { maxDifference = max(maxDifference, abs(Int(fresh[i]) - Int(cpu[i]))) }
            XCTAssertLessThanOrEqual(maxDifference, 1, "\(options)")
        }
        XCTAssertEqual(try run(mixed[0], [pageB]), cpu)
        XCTAssertEqual(try run(mixed[1], [pageB]), automatic)
    }

    /// changed は、出力が入力と 1 画素でも違うかと一致する。周期 128 px のページは、消すべきタイルがあっても
    /// 弱い段階では符号値が変わらないことがある(後段まで進んでから「変わらない」と答える場合)
    func testChangedAgreesWithTheOutputBytes() throws {
        let W = 512, H = 512
        let pages = [PrintAppearanceTestPages.mix(width: W, height: H),
                     PrintAppearanceTestPages.periodicPeaks(width: W, height: H, components: 100),
                     PrintAppearanceTestPages.lineArt(width: W, height: H)]
        for mode in Self.modes() {
            let engine = PrintAppearanceEngine(mode: mode)
            for (index, luma) in pages.enumerated() {
                let page = try PrintAppearancePage(luma: luma, width: W, height: H)
                for level in PrintAppearanceLevel.allCases {
                    let gray = try engine.process(page, level: level, threads: 4)
                    XCTAssertEqual(gray.changed, Self.bytes(gray) != luma, "\(mode) \(index) \(level)")
                }
            }
        }
    }

    /// 除去すべきピークがないページは、パス 2 と後段を省いても元の画素と停止位置を保つ
    func testNoActiveTilesFastPathPreservesBytesAndStopPoint() throws {
        let W = 384, H = 512
        let flat = PrintAppearanceTestPages.flat(width: W, height: H, value: 180)
        let page = try PrintAppearancePage(luma: flat, width: W, height: H)
        for mode in Self.modes() {
            let engine = PrintAppearanceEngine(mode: mode)
            var seen: [PrintAppearanceStopPoint] = []
            let out = try engine.process(page, level: .standard, threads: 4) { point in
                seen.append(point)
                return false
            }
            XCTAssertFalse(out.changed, "\(mode)")
            XCTAssertEqual(Self.bytes(out), flat, "\(mode)")
            XCTAssertTrue(seen.contains(.beforeOutput), "\(mode)")
            // beforeOutput で止める要求も有効
            XCTAssertThrowsError(try engine.process(page, level: .standard, threads: 4) { $0 == .beforeOutput }) { error in
                XCTAssertEqual(error as? PrintAppearanceError, .stopped(.beforeOutput), "\(mode)")
            }
        }
    }

    /// ストリーミング化した CPU パス 2 は非タイル境界の様々なサイズでも GPU 経路と 1 階調以内に一致する
    func testStreamingCPUPass2MatchesGPUAcrossNonAlignedSizes() throws {
        try Self.requireGPUPath()
        let sizes = [(333, 517), (509, 1013), (641, 1301)]
        let cpu = PrintAppearanceEngine(mode: .cpuOnly)
        let gpu = PrintAppearanceEngine(mode: .automatic)
        for (idx, (w, h)) in sizes.enumerated() {
            let luma = PrintAppearanceTestPages.mix(width: w, height: h, seed: UInt64(100 + idx))
            let page = try PrintAppearancePage(luma: luma, width: w, height: h)
            let cpuOut = Self.bytes(try cpu.process(page, level: .standard, threads: 4))
            let gpuOut = Self.bytes(try gpu.process(page, level: .standard, threads: 4))
            var maxDiff = 0, changed = 0
            for i in 0..<(w * h) {
                maxDiff = max(maxDiff, abs(Int(cpuOut[i]) - Int(gpuOut[i])))
                if cpuOut[i] != luma[i] { changed += 1 }
            }
            XCTAssertGreaterThan(changed, 0, "\(w)x\(h)")
            XCTAssertLessThanOrEqual(maxDiff, 1, "\(w)x\(h)")
        }
    }

    // MARK: - GPU の失敗からの回復

    /// GPU の経路が失敗したページは CPU の厳密な経路で処理し直し、その結果を返す(生の画素は返さない)。
    /// 1 回だけなら GPU の経路に戻り、2 ページ続けて失敗すると以後は CPU だけで動く
    func testGPUFailureFallsBackToCPUThenCPUOnlyAfterTwo() throws {
        try Self.requireGPUPath()
        let page = try PrintAppearancePage(luma: PrintAppearanceTestPages.mix(width: 512, height: 2048),
                                           width: 512, height: 2048)
        let cpuBytes = Self.bytes(try PrintAppearanceEngine(mode: .cpuOnly).process(page, level: .standard, threads: 4))
        let gpuBytes = Self.bytes(try PrintAppearanceEngine(mode: .automatic).process(page, level: .standard,
                                                                                     threads: 4))
        let engine = PrintAppearanceEngine(mode: .automatic)
        let fail: (PrintAppearanceStopPoint) -> PrintAppearanceError? = {
            $0 == .betweenPass1Chunks ? .gpuFailed("試験用の失敗") : nil
        }
        // 1 回目の失敗: CPU の結果を返し、GPU の経路は保つ
        engine.gpuFaultForTesting = fail
        XCTAssertEqual(Self.bytes(try engine.process(page, level: .standard, threads: 4)), cpuBytes)
        XCTAssertEqual(engine.status.path, .gpu)
        XCTAssertEqual(engine.status.gpuFallbackPages, 1)
        // 成功すれば連続の数え直し
        engine.gpuFaultForTesting = nil
        XCTAssertEqual(Self.bytes(try engine.process(page, level: .standard, threads: 4)), gpuBytes)
        engine.gpuFaultForTesting = fail
        XCTAssertEqual(Self.bytes(try engine.process(page, level: .standard, threads: 4)), cpuBytes)
        XCTAssertEqual(engine.status.path, .gpu, "成功を挟んだ失敗は 1 回目として数える")
        // 2 ページ続けて失敗すると CPU だけになる
        XCTAssertEqual(Self.bytes(try engine.process(page, level: .standard, threads: 4)), cpuBytes)
        XCTAssertEqual(engine.status.path, .cpuOnly(.repeatedGPUFailures))
        XCTAssertEqual(engine.status.gpuFallbackPages, 3)
        engine.gpuFaultForTesting = nil
        XCTAssertEqual(Self.bytes(try engine.process(page, level: .standard, threads: 4)), cpuBytes)
        XCTAssertEqual(engine.status.path, .cpuOnly(.repeatedGPUFailures))
    }

    /// GPU の集約に収まらないページ(GPU だけの制約)は CPU の経路で処理し直す。GPU の失敗には数えない
    func testGPUOnlyRefusalIsRerunOnCPUWithoutCountingAsFailure() throws {
        try Self.requireGPUPath()
        let page = try PrintAppearancePage(luma: PrintAppearanceTestPages.mix(width: 384, height: 1024, seed: 11),
                                           width: 384, height: 1024)
        let cpuBytes = Self.bytes(try PrintAppearanceEngine(mode: .cpuOnly).process(page, level: .strong, threads: 4))
        let engine = PrintAppearanceEngine(mode: .automatic)
        engine.gpuFaultForTesting = { $0 == .beforeOutput ? .unsupportedPage("試験用の制約") : nil }
        for _ in 0..<3 {
            XCTAssertEqual(Self.bytes(try engine.process(page, level: .strong, threads: 4)), cpuBytes)
        }
        XCTAssertEqual(engine.status.path, .gpu)
        XCTAssertEqual(engine.status.gpuFallbackPages, 0)
    }

    /// 止める求めは GPU の失敗の回復より優先し、CPU でやり直さずに投げる
    func testStopIsNotTreatedAsGPUFailure() throws {
        try Self.requireGPUPath()
        let page = try PrintAppearancePage(luma: PrintAppearanceTestPages.mix(width: 384, height: 1024, seed: 11),
                                           width: 384, height: 1024)
        let engine = PrintAppearanceEngine(mode: .automatic)
        var points: [PrintAppearanceStopPoint] = []
        XCTAssertThrowsError(try engine.process(page, level: .standard, threads: 4) { point in
            points.append(point)
            return point == .afterPass1
        }) { error in
            XCTAssertEqual(error as? PrintAppearanceError, .stopped(.afterPass1))
        }
        XCTAssertEqual(points.filter { $0 == .beforeRun }.count, 1, "CPU の経路で処理し直していない")
        XCTAssertEqual(engine.status.gpuFallbackPages, 0)
    }

    /// GPU を今は作れない(ファイル記述子の余裕が無いなど)ときはそのページを CPU で処理し、後のページで作る
    func testGPUCreationDeferredWhileNotAllowed() throws {
        try Self.requireGPUPath()
        let page = try PrintAppearancePage(luma: PrintAppearanceTestPages.mix(width: 512, height: 2048),
                                           width: 512, height: 2048)
        let cpuBytes = Self.bytes(try PrintAppearanceEngine(mode: .cpuOnly).process(page, level: .low, threads: 4))
        let gpuBytes = Self.bytes(try PrintAppearanceEngine(mode: .automatic).process(page, level: .low, threads: 4))
        let allowed = Flag()
        let engine = PrintAppearanceEngine(mode: .automatic, canCreateGPU: { allowed.value })
        XCTAssertEqual(Self.bytes(try engine.process(page, level: .low, threads: 4)), cpuBytes)
        XCTAssertEqual(engine.status.path, .idle)
        allowed.value = true
        XCTAssertEqual(Self.bytes(try engine.process(page, level: .low, threads: 4)), gpuBytes)
        XCTAssertEqual(engine.status.path, .gpu)
    }

    // MARK: - ピークの予算(cooViewer-yu91)

    /// パス 1 のピークの総数がタイル数 × 128(DetectorA.maxMeanPeaksPerTile)を超えるページは、CPU と GPU の
    /// どちらの経路でも unsupportedPage(決定的な素通し)で断る。CPU で処理し直さず、GPU の失敗にも数えないので、
    /// 2 ページ続けて断っても GPU の経路のまま。予算をわずかに下回るページはそのまま処理する
    func testCPUPageOverPeakBudgetAndNextPage() throws { try checkPeakDecline(mode: .cpuOnly) }

    func testGPUPageOverPeakBudgetAndNextPage() throws {
        guard Self.gpuPathAvailable else { throw XCTSkip("印刷外観の Metal カーネルを実行できない") }
        try checkPeakDecline(mode: .automatic)
    }

    private func checkPeakDecline(mode: PrintAppearanceEngine.Mode) throws {
        let W = 512, H = 512
        let budget = Self.tileCount(width: W, height: H) * 128
        let overLuma = PrintAppearanceTestPages.periodicPeaks(width: W, height: H, components: 140)
        let underLuma = PrintAppearanceTestPages.periodicPeaks(width: W, height: H, components: 124)
        // 前提: 予算をわずかに超えるページと、わずかに下回るページ(数は実際の検出で数える。測ると 1.048 倍と 0.949 倍)
        let overPeaks = try Self.pass1PeakCounts(overLuma, width: W, height: H).reduce(0, +)
        let underPeaks = try Self.pass1PeakCounts(underLuma, width: W, height: H).reduce(0, +)
        XCTAssertGreaterThan(overPeaks, budget)
        XCTAssertLessThan(overPeaks, budget * 11 / 10)
        XCTAssertLessThanOrEqual(underPeaks, budget)
        XCTAssertGreaterThan(underPeaks, budget * 9 / 10)
        let over = try PrintAppearancePage(luma: overLuma, width: W, height: H)
        let under = try PrintAppearancePage(luma: underLuma, width: W, height: H)
        let engine = PrintAppearanceEngine(mode: mode)
        for page in 1...2 {
            var runs = 0
            XCTAssertThrowsError(try engine.process(over, level: .standard, threads: 4) { point in
                if point == .beforeRun { runs += 1 }
                return false
            }) { error in
                guard case .unsupportedPage? = error as? PrintAppearanceError else {
                    return XCTFail("\(mode) \(page): 断りでない \(error)")
                }
            }
            XCTAssertEqual(runs, 1, "\(mode) \(page): CPU の経路で処理し直した")
        }
        XCTAssertEqual(engine.status.path, mode == .automatic ? .gpu : .cpuOnly(.requested), "\(mode)")
        XCTAssertEqual(engine.status.gpuFallbackPages, 0, "\(mode)")
        var runs = 0
        let gray = try engine.process(under, level: .standard, threads: 4) { point in
            if point == .beforeRun { runs += 1 }
            return false
        }
        XCTAssertEqual(runs, 1, "\(mode)")
        XCTAssertEqual(gray.width, W)
        XCTAssertEqual(gray.height, H)
        XCTAssertEqual(engine.status.path, mode == .automatic ? .gpu : .cpuOnly(.requested), "\(mode)")
        XCTAssertEqual(engine.status.gpuFallbackPages, 0, "\(mode)")
        let fresh = try PrintAppearanceEngine(mode: mode).process(under, level: .standard, threads: 4)
        XCTAssertEqual(Self.bytes(gray), Self.bytes(fresh))
    }

    /// CPU は各チャンクを検出した直後、GPU は次のスペクトルを積んで直前のチャンクを
    /// 取り出した時点で予算を確かめる。境界は各タイルの実測ピーク数から独立に求める。
    func testPeakBudgetIsCheckedAfterEachPass1Chunk() throws {
        let W = 1280, H = 1280, chunk = 256
        let tiles = Self.tileCount(width: W, height: H)
        let chunks = (tiles + chunk - 1) / chunk
        XCTAssertEqual(chunks, 8)
        let budget = tiles * 128
        let luma = PrintAppearanceTestPages.periodicPeaks(width: W, height: H, components: 180)
        let perTile = try Self.pass1PeakCounts(luma, width: W, height: H)
        // 検出結果から、総数か二乗和が初めて予算を超えるチャンクを独立に求める。
        let matchingLimit = min(33_554_432, max(8_388_608, tiles * 64 * 64))
        var crossing = 0, total = 0, squared = 0
        for c in 0..<chunks where crossing == 0 {
            for count in perTile[(c * chunk)..<min((c + 1) * chunk, tiles)] {
                total += count
                squared += count * count
            }
            if total > min(budget, PagePeakBudget.maximumPeaks) || squared > matchingLimit { crossing = c + 1 }
        }
        XCTAssertGreaterThan(crossing, 0)
        XCTAssertLessThan(crossing, chunks - 1)
        let page = try PrintAppearancePage(luma: luma, width: W, height: H)
        for mode in Self.modes() {
            let engine = PrintAppearanceEngine(mode: mode)
            var between = 0
            XCTAssertThrowsError(try engine.process(page, level: .standard, threads: 4) { point in
                if point == .betweenPass1Chunks { between += 1 }
                return false
            }) { error in
                guard case .unsupportedPage? = error as? PrintAppearanceError else {
                    return XCTFail("\(mode): 断りでない \(error)")
                }
            }
            XCTAssertEqual(between, mode == .automatic ? crossing : crossing - 1, "\(mode)")
        }
    }

    /// 通常設定の 1600 万画素でもきれいな全面網点を処理する。総数・二乗和が小さい固定上限だと
    /// 約 64 万個のピークを持つこのページを細かい網点ごと素通ししてしまう。
    func testCleanScreenAtSixteenMegapixelsIsProcessed() throws {
        guard Self.gpuPathAvailable else { throw XCTSkip("印刷外観の Metal カーネルを実行できない") }
        let width = 3200, height = 5000
        let luma = PrintAppearanceTestPages.screen(width: width, height: height, period: 4, angle: 45)
        let page = try PrintAppearancePage(luma: luma, width: width, height: height)
        let engine = PrintAppearanceEngine(mode: .automatic)
        let output = try engine.process(page, level: .standard, threads: 8)
        XCTAssertTrue(output.changed)
        XCTAssertEqual(engine.status.path, .gpu)
    }

    func testIndependentPeakTableAndMatchingLimits() throws {
        let manyTiles = PagePeakBudget(tiles: 20_000)
        XCTAssertNoThrow(try manyTiles.check(total: PagePeakBudget.maximumPeaks))
        XCTAssertThrowsError(try manyTiles.check(total: PagePeakBudget.maximumPeaks + 1))
        var budget = manyTiles
        var total = 0
        while budget.squaredPeaks < PagePeakBudget.maximumSquaredPeaks {
            budget.record(count: 256)
            total += 256
        }
        XCTAssertNoThrow(try budget.check(total: total))
        budget.record(count: 1)
        XCTAssertLessThan(total + 1, budget.peakLimit)
        XCTAssertThrowsError(try budget.check(total: total + 1))
    }

    // MARK: - 準備・解放・状態

    func testCPUOnlyModeReportsRequestedReason() throws {
        let engine = PrintAppearanceEngine(mode: .cpuOnly)
        try engine.warmUp(runDummyPage: false)
        XCTAssertEqual(engine.status.path, .cpuOnly(.requested))
        XCTAssertEqual(engine.status.workingBytes, 0)
        XCTAssertNil(engine.status.compileMilliseconds)
    }

    /// warmUp はパイプラインを作り、合成ページで作業域を用意する。解放すると作業域は 0 に戻り、
    /// パイプラインを残すかどうかで状態が変わる。どの段階の後でも出力は同じ
    func testWarmUpReleaseAndStatus() throws {
        let page = try PrintAppearancePage(luma: PrintAppearanceTestPages.mix(width: 384, height: 1024, seed: 11),
                                           width: 384, height: 1024)
        for mode in Self.modes() {
            let expected = Self.bytes(try PrintAppearanceEngine(mode: mode).process(page, level: .low, threads: 4))
            let engine = PrintAppearanceEngine(mode: mode)
            let gpuPath: PrintAppearanceEngineStatus.Path = mode == .automatic ? .gpu : .cpuOnly(.requested)
            XCTAssertEqual(engine.status.path, mode == .automatic ? .idle : .cpuOnly(.requested))
            try engine.warmUp(runDummyPage: false)
            XCTAssertEqual(engine.status.path, gpuPath)
            XCTAssertEqual(engine.status.workingBytes, 0)
            if mode == .automatic { XCTAssertNotNil(engine.status.compileMilliseconds) }
            try engine.warmUp(runDummyPage: true)
            XCTAssertGreaterThan(engine.status.workingBytes, 0)
            XCTAssertEqual(Self.bytes(try engine.process(page, level: .low, threads: 4)), expected, "\(mode)")
            let working = engine.status.workingBytes
            XCTAssertGreaterThan(working, 0)
            engine.releaseWorkingMemory(keepPipelines: true)
            XCTAssertEqual(engine.status.workingBytes, 0)
            XCTAssertEqual(engine.status.path, gpuPath)
            XCTAssertEqual(Self.bytes(try engine.process(page, level: .low, threads: 4)), expected, "\(mode)")
            XCTAssertGreaterThan(engine.status.workingBytes, 0)
            engine.releaseWorkingMemory(keepPipelines: false)
            XCTAssertEqual(engine.status.workingBytes, 0)
            XCTAssertEqual(engine.status.path, mode == .automatic ? .idle : .cpuOnly(.requested))
            XCTAssertEqual(Self.bytes(try engine.process(page, level: .low, threads: 4)), expected, "\(mode)")
            XCTAssertEqual(engine.status.path, gpuPath)
        }
    }

    // MARK: - 補助

    /// エンジンが GPU の経路を用意できるか(Metal があり、パイプラインがカーネルの前提を満たす)
    private static let gpuPathAvailable: Bool = {
        let engine = PrintAppearanceEngine(mode: .automatic)
        guard (try? engine.warmUp(runDummyPage: false)) != nil else { return false }
        return engine.status.path == .gpu
    }()

    private static func requireGPUPath() throws {
        guard gpuPathAvailable else { throw XCTSkip("GPU の経路を用意できない環境") }
    }

    /// CPU の経路は常に、GPU の経路は用意できるときだけ調べる
    private static func modes() -> [PrintAppearanceEngine.Mode] {
        gpuPathAvailable ? [.cpuOnly, .automatic] : [.cpuOnly]
    }

    /// width x height のページのタイル数(エンジンの格子と同じ)
    private static func tileCount(width: Int, height: Int) -> Int {
        tileOrigins(width, maxExtent: max(width, height)).count * tileOrigins(height, maxExtent: max(width, height)).count
    }

    /// エンジンのパス 1 と同じ解析と検出(標準の段階の幾何)で数えた、タイルごとのピークの数(1 タイルの上限で
    /// 空にした列は 0)。GPU の候補の絞り込みは全ビンの走査と同じ列になる(PrintAppearanceKernelTests)ので、
    /// どちらの経路の数でもある
    private static func pass1PeakCounts(_ luma: [UInt8], width W: Int, height H: Int) throws -> [Int] {
        let lin = luma.map { eotf[Int($0)] }
        let detector = DetectorA(params: .printAppearance,
                                 geometry: Geometry(pageHeightMM: PrintAppearance.pageHeightMM,
                                                    distanceMM: PrintAppearanceLevel.standard.distanceMM,
                                                    pageHeightPx: H))
        let nx = tileOrigins(W, maxExtent: max(W, H)).count
        let worker = try CPUTileWorker()
        var counts = [Int](repeating: 0, count: tileCount(width: W, height: H))
        lin.withUnsafeBufferPointer { lp in
            for ti in counts.indices {
                worker.analyse(lp.baseAddress!, w: W, h: H, x0: -96 + 32 * (ti % nx), y0: -96 + 32 * (ti / nx))
                worker.powerSpectrum(into: worker.power)
                counts[ti] = detector.detect(power: worker.power, candidates: nil)?.count ?? 0
            }
        }
        return counts
    }

    /// canCreateGPU に渡す切り替え(テストの中で同じスレッドからだけ触る)
    private final class Flag {
        var value = false
    }

    /// 行の詰め物を除いた W * H バイト
    private static func bytes(_ gray: PrintAppearanceGray) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: gray.width * gray.height)
        gray.pixels.withUnsafeBytes { raw in
            out.withUnsafeMutableBytes { o in
                for y in 0..<gray.height {
                    memcpy(o.baseAddress! + y * gray.width, raw.baseAddress! + y * gray.bytesPerRow, gray.width)
                }
            }
        }
        return out
    }
}
