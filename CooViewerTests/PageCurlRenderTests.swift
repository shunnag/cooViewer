import Metal
import QuartzCore
import XCTest
@testable import cooViewer

/// ページカールの実描画検証。3D 変換は layer.render(in:) に写らないため、
/// CARenderer(Metal のオフスクリーン合成)で実際に描画して確かめる。
///
/// 座標系の仮定を排するため、**実物の ReaderView**(flipped な layer-backed
/// ビュー)に実経路(snapshotContent)で作った画像を流し込み、
/// 「オーバーレイの描画結果 = ライブ表示の描画結果」をピクセル比較する
/// 自己校正方式にしている。
/// - 終端(progress=1)で全画面がライブ表示と一致 =「裏のページの向き」と
///   位置の整合の回帰テスト
/// - めくり途中は下の帯が上の帯より先に空く =「下の角からめくる」感じ
@MainActor
final class PageCurlRenderTests: XCTestCase {
    private let size = CGSize(width: 200, height: 120)

    /// 4 象限の色分け画像(視覚上: 左上=赤/右上=緑/左下=青/右下=黄)
    private func quadrantImage() -> CGImage {
        let width = Int(size.width)
        let height = Int(size.height)
        let context = CGContext(
            data: nil, width: width, height: height,
            bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        func fill(_ rect: CGRect, _ color: CGColor) {
            context.setFillColor(color)
            context.fill(rect)
        }
        let halfW = CGFloat(width) / 2
        let halfH = CGFloat(height) / 2
        // CG の描画座標は下原点: y 上半分の矩形が画像の上側になる
        fill(CGRect(x: 0, y: halfH, width: halfW, height: halfH),
             CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1))      // 左上=赤
        fill(CGRect(x: halfW, y: halfH, width: halfW, height: halfH),
             CGColor(srgbRed: 0, green: 1, blue: 0, alpha: 1))      // 右上=緑
        fill(CGRect(x: 0, y: 0, width: halfW, height: halfH),
             CGColor(srgbRed: 0, green: 0, blue: 1, alpha: 1))      // 左下=青
        fill(CGRect(x: halfW, y: 0, width: halfW, height: halfH),
             CGColor(srgbRed: 1, green: 1, blue: 0, alpha: 1))      // 右下=黄
        return context.makeImage()!
    }

    private func solidImage(gray: CGFloat) -> CGImage {
        let context = CGContext(
            data: nil, width: Int(size.width), height: Int(size.height),
            bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(CGColor(gray: gray, alpha: 1))
        context.fill(CGRect(origin: .zero, size: size))
        return context.makeImage()!
    }

    /// ページを表示した実物の ReaderView(ウインドウなしでレイアウト済み)
    private func makeReaderView(image: CGImage? = nil) -> ReaderView {
        let view = ReaderView(frame: CGRect(origin: .zero, size: size))
        view.setPages([image ?? quadrantImage()], readsFromLeft: false, keyPrefix: "", printAppearanceTag: "")
        view.layoutSubtreeIfNeeded()
        return view
    }

    /// CARenderer で 1 フレーム描画し、RGBA8 のピクセル列を返す。
    /// GPU 完了を待つ API が無いため、非透明ピクセルが現れるまで
    /// 短い待ちを挟んで読み直す(全面透明が正解のテストはないため安全)
    private func render(_ root: CALayer) throws -> [UInt8] {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("Metal が使えない環境")
        }
        let width = Int(size.width)
        let height = Int(size.height)
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba8Unorm, width: width, height: height,
            mipmapped: false)
        descriptor.usage = [.renderTarget, .shaderRead]
        descriptor.storageMode = .shared
        let texture = device.makeTexture(descriptor: descriptor)!
        let renderer = CARenderer(mtlTexture: texture, options: nil)
        renderer.layer = root
        renderer.bounds = CGRect(origin: .zero, size: size)
        CATransaction.flush()
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        for _ in 0..<20 {
            renderer.beginFrame(atTime: CACurrentMediaTime(), timeStamp: nil)
            renderer.addUpdate(renderer.bounds)
            renderer.render()
            renderer.endFrame()
            usleep(30_000)
            texture.getBytes(&bytes, bytesPerRow: width * 4,
                             from: MTLRegionMake2D(0, 0, width, height),
                             mipmapLevel: 0)
            if bytes.contains(where: { $0 != 0 }) {
                return bytes
            }
        }
        return bytes
    }

    private func pixel(_ bytes: [UInt8], x: Int, row: Int)
        -> (r: Int, g: Int, b: Int, a: Int) {
        let offset = (row * Int(size.width) + x) * 4
        return (Int(bytes[offset]), Int(bytes[offset + 1]),
                Int(bytes[offset + 2]), Int(bytes[offset + 3]))
    }

    private func roughlyEqual(_ lhs: (r: Int, g: Int, b: Int, a: Int),
                              _ rhs: (r: Int, g: Int, b: Int, a: Int),
                              tolerance: Int = 40) -> Bool {
        abs(lhs.r - rhs.r) <= tolerance && abs(lhs.g - rhs.g) <= tolerance
            && abs(lhs.b - rhs.b) <= tolerance
    }

    // MARK: - テスト本体

    /// 終端(progress=1)でオーバーレイの絵がライブ表示と一致すること
    /// (裏面の向き・位置の整合の回帰テスト)。両リーフ方向で確認する
    func testCurlEndStateMatchesLiveContent() throws {
        for leafOnLeft in [false, true] {
            try checkCurlEndState(leafOnLeft: leafOnLeft, premirrored: false)
        }
    }

    /// 自動再生のカールが使う、はじめから反転して描いた裏面でも、終端の絵は同じ
    func testCurlEndStateMatchesLiveContentWithPremirroredBack() throws {
        for leafOnLeft in [false, true] {
            try checkCurlEndState(leafOnLeft: leafOnLeft, premirrored: true)
        }
    }

    private func checkCurlEndState(leafOnLeft: Bool, premirrored: Bool) throws {
        let view = makeReaderView()
        // 基準: オーバーレイなしのライブ表示
        let reference = try render(view.layer!)
        // 実経路のスナップショットを新内容としてオーバーレイを組む
        let newContent = try XCTUnwrap(view.snapshotContent(mirrored: premirrored))
        let overlay = try XCTUnwrap(PageCurlOverlay.makeStatic(
            .init(bounds: view.bounds, leafOnLeft: leafOnLeft,
                  oldContent: solidImage(gray: 0.5),
                  newContent: premirrored ? nil : newContent,
                  mirroredNewContent: premirrored ? newContent : nil),
            progress: 1))
        view.layer!.addSublayer(overlay)
        defer { overlay.removeFromSuperlayer() }
        let rendered = try render(view.layer!)

        // 全域の格子サンプルがライブ表示と一致する(ストリップ境界は避ける)
        for x in stride(from: 12, to: Int(size.width), by: 23) {
            for row in stride(from: 8, to: Int(size.height), by: 13) {
                let got = pixel(rendered, x: x, row: row)
                let want = pixel(reference, x: x, row: row)
                XCTAssertTrue(
                    roughlyEqual(got, want),
                    "leafOnLeft=\(leafOnLeft) (\(x),\(row)): " +
                    "got \(got) want \(want)")
            }
        }
    }

    /// はじめから反転して描いた像は、正像の左右を入れ替えたものと 1 画素も違わない
    /// (縮小のかかる 1 ページと見開き、幅×倍率が整数でない画面で確認する)
    func testMirroredSnapshotIsTheExactMirrorImage() throws {
        let page = quadrantImage()
        for (viewSize, pages) in [(size, [page]), (CGSize(width: 150.25, height: 77.5), [page]),
                                  (CGSize(width: 333, height: 217), [page, page])] {
            let view = ReaderView(frame: CGRect(origin: .zero, size: viewSize))
            view.setPages(pages, readsFromLeft: false, keyPrefix: "", printAppearanceTag: "")
            view.layoutSubtreeIfNeeded()
            let upright = try XCTUnwrap(view.snapshotContent())
            let mirrored = try XCTUnwrap(view.snapshotContent(mirrored: true))
            XCTAssertEqual(mirrored.width, upright.width)
            XCTAssertEqual(mirrored.height, upright.height)
            let expected = try pixelRows(upright).map { Array($0.reversed()) }
            XCTAssertGreaterThan(Set(expected.joined()).count, 4, "4 色の絵が写っている")
            XCTAssertTrue(try pixelRows(mirrored) == expected, "\(viewSize) ページ数 \(pages.count)")
        }
    }

    private func pixelRows(_ image: CGImage) throws -> [[UInt32]] {
        let data = try XCTUnwrap(image.dataProvider?.data) as Data
        return data.withUnsafeBytes { raw in
            (0..<image.height).map { row in
                (0..<image.width).map { raw.loadUnaligned(fromByteOffset: row * image.bytesPerRow + $0 * 4, as: UInt32.self) }
            }
        }
    }

    /// 自動再生のカールは裏面をはじめから反転して描き、画面全体の画像を作ってから反転し直さない
    func testCurlTurnDoesNotMirrorAFinishedSnapshot() throws {
        let view = makeReaderView()
        let passes = PageCurlOverlay.mirrorPassCount
        for forward in [true, false] {
            view.setPages([solidImage(gray: 0.5)], readsFromLeft: false, keyPrefix: "", printAppearanceTag: "",
                          turn: .init(animation: .curl, forward: forward))
            XCTAssertNotNil(curlBackContent(in: view), "カールが始まっていない")
        }
        XCTAssertEqual(PageCurlOverlay.mirrorPassCount - passes, 0)
    }

    /// 横にあふれる本を右綴じでめくると、新しいページは右端(読み始め)から始まる。裏面にも、めくり終わりに
    /// 現れる表示と同じ右端が写っていること(自動再生とスワイプ追従の両方。cooViewer-b4xr.11)
    func testCurlBackShowsTheHomePositionOfAnOverflowingPage() throws {
        // 左半分=赤/右半分=緑の横長ページ。横幅いっぱい(見開き分割)では表示幅が画面の 2 倍になる
        let page = try halvesImage()
        for interactive in [false, true] {
            let view = ReaderView(frame: CGRect(origin: .zero, size: size))
            view.fitMode = .fitWidthDivide
            view.interpolation = .none  // 後から届くリサンプルで表示の画素が変わらないようにする
            view.setPages([solidImage(gray: 0.5)], readsFromLeft: false, keyPrefix: "", printAppearanceTag: "")
            view.layoutSubtreeIfNeeded()
            if interactive {
                view.pendingInteractiveCurl = (try XCTUnwrap(view.snapshotContent()), true)
            }
            view.setPages([page], readsFromLeft: false, keyPrefix: "", printAppearanceTag: "",
                          turn: .init(animation: .curl, forward: true))
            let back = try XCTUnwrap(curlBackContent(in: view), "カールが始まっていない")
            XCTAssertEqual(view.debugScrollOffset, CGPoint(x: size.width, y: 0))

            view.removeCurlOverlay()
            view.layoutSubtreeIfNeeded()
            let live = try pixelRows(try XCTUnwrap(view.snapshotContent(mirrored: true)))
            // 前提: 表示は右半分の緑(RGBA の並びを UInt32 で読んだ値)。色の境目の 2 画素は補間で混ざるので除く
            XCTAssertEqual(Set(live[live.count / 2].dropLast(2)), [0xFF00_FF00])
            XCTAssertTrue(try pixelRows(back) == live, "interactive=\(interactive): 裏面が表示と違う位置を写している")
        }
    }

    /// ページの差し替え 1 回のレイアウトは 1 回。横にあふれて読み始めの位置が右端になるときだけ、
    /// 位置を決めるための 1 回が加わる
    func testSetPagesLaysOutOncePerTurn() throws {
        for (fitMode, expected) in [(ReaderFitMode.fitToScreen, 1), (.fitWidthDivide, 2)] {
            let view = ReaderView(frame: CGRect(origin: .zero, size: size))
            view.fitMode = fitMode
            view.interpolation = .none  // リサンプルが無ければ、レイアウトのたびに 1 回ずつ「進行なし」が通知される
            view.layoutSubtreeIfNeeded()
            var layouts = 0
            view.onResampleActivityChanged = { _ in layouts += 1 }
            view.setPages([try halvesImage()], readsFromLeft: false, keyPrefix: "", printAppearanceTag: "")
            view.layoutSubtreeIfNeeded()
            XCTAssertEqual(layouts, expected, "\(fitMode)")
        }
    }

    /// ページ内スクロールで先頭を越えて前ページへ戻るカールは、裏面にも着地する位置を写す。PrevPageMode=1 は
    /// ページの末尾、0 は先頭へ着地する(仕様書 §6.1、cooViewer-b4xr.11)
    func testBackwardCurlShowsTheLandingPositionOnItsBack() async throws {
        try XCTSkipIf(NSWorkspace.shared.accessibilityDisplayShouldReduceMotion, "「視差効果を減らす」ではめくり効果を使わない")
        // 横だけあふれるページと、縦横ともあふれるページ(どちらも表示幅は画面の 2 倍)
        for (page, overflow) in [(try halvesImage(), CGPoint(x: size.width, y: 0)),
                                 (quadrantImage(), CGPoint(x: size.width, y: size.height))] {
            for readMode in [ReadMode.rightToLeftSingle, .leftToRightSingle] {
                for prevPageMode in [1, 0] {
                    let name = "\(readMode) overflow=\(overflow) PrevPageMode=\(prevPageMode)"
                    let controller = try await makeController(
                        LandingSource(pages: [page, solidImage(gray: 0.5)]), at: 1, readMode: readMode,
                        prevPageMode: prevPageMode, animation: .curl)
                    let view = controller.readerViewForInput
                    // ウインドウなしではオーバーレイが次の画面更新で片付くので、Task を挟まずに待ってすぐ調べる
                    await controller.showPrevious(in: try XCTUnwrap(controller.book), landAtEnd: true)
                    XCTAssertEqual(view.pageIDs, [0], name)
                    let back = try XCTUnwrap(curlBackContent(in: view), "カールが始まっていない: \(name)")
                    let landsAtEnd = prevPageMode == 1
                    XCTAssertEqual(view.debugScrollOffset,
                                   CGPoint(x: landsAtEnd == readMode.readsFromLeft ? overflow.x : 0,
                                           y: landsAtEnd ? overflow.y : 0), name)

                    view.removeCurlOverlay()
                    view.layoutSubtreeIfNeeded()
                    let live = try pixelRows(try XCTUnwrap(view.snapshotContent(mirrored: true)))
                    XCTAssertTrue(try pixelRows(back) == live, "裏面が表示と違う位置を写している: \(name)")
                }
            }
        }
    }

    /// 前ページの末尾への着地は、めくり効果の種類によらない(仕様書 §6.1)
    func testBackwardTurnLandsAtTheEndWithEveryAnimation() async throws {
        for animation in PageTurnAnimation.allCases {
            let source = LandingSource(pages: [quadrantImage(), solidImage(gray: 0.5)])
            let controller = try await makeController(source, at: 1, prevPageMode: 1, animation: animation)
            await controller.showPrevious(in: try XCTUnwrap(controller.book), landAtEnd: true)
            XCTAssertEqual(controller.readerViewForInput.pageIDs, [0])
            // 縦横とも表示領域の 2 倍。右綴じの末尾は左下
            XCTAssertEqual(controller.readerViewForInput.debugScrollOffset, CGPoint(x: 0, y: size.height), "\(animation)")
        }
    }

    /// 前ページの読み込み中に別のページへ移ったら、末尾への着地はその移動とともに取り下げる
    func testSupersededBackwardTurnDoesNotMoveTheNewerPageToItsEnd() async throws {
        let source = LandingSource(pages: [quadrantImage(), quadrantImage(), solidImage(gray: 0.5)], pausing: 1)
        let controller = try await makeController(source, at: 2, prevPageMode: 1, animation: .none)
        let view = controller.readerViewForInput
        let book = try XCTUnwrap(controller.book)
        let turn = Task { await controller.showPrevious(in: book, landAtEnd: true) }
        await fulfillment(of: [source.paused], timeout: 5)
        for _ in 0..<1000 where book.currentIndex != 1 { await Task.yield() }
        XCTAssertEqual(book.currentIndex, 1)

        book.goToFirst()
        await controller.refreshDisplay()
        XCTAssertEqual(view.pageIDs, [0])
        let home = CGPoint(x: size.width, y: 0)
        XCTAssertEqual(view.debugScrollOffset, home)
        await source.resume()
        await turn.value
        XCTAssertEqual(view.pageIDs, [0])
        XCTAssertEqual(view.debugScrollOffset, home, "追い越されたページ送りが、後から開いたページを末尾へ動かした")
    }

    /// 単ページ・見開き分割の幅フィットで、index のページを表示し終えたコントローラ
    private func makeController(_ source: LandingSource, at index: Int, readMode: ReadMode = .rightToLeftSingle,
                                prevPageMode: Int, animation: PageTurnAnimation) async throws -> ReaderWindowController {
        let suite = "test.cooViewer.landing." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.set(prevPageMode, forKey: "PrevPageMode")
        let settings = SettingsStore(defaults: defaults)
        settings.pageTurnAnimation = animation
        let book = try await Book.open(source: source)
        book.readMode = readMode
        book.goTo(index: index)
        let controller = ReaderWindowController(window: nil, settings: settings)
        // ウインドウなしのコントローラは設定をビューへ写さないので、表示の条件は直接与える
        let view = controller.readerViewForInput
        view.frame = CGRect(origin: .zero, size: size)
        view.fitMode = .fitWidthDivide
        view.interpolation = .none  // 後から届くリサンプルで表示の画素が変わらないようにする
        controller.replaceBook(book)
        addTeardownBlock { @MainActor in
            controller.replaceBook(nil)
            defaults.removePersistentDomain(forName: suite)
        }
        await controller.refreshDisplay()
        XCTAssertEqual(view.pageIDs, [index])
        return controller
    }

    /// 左半分=赤/右半分=緑の横長画像
    private func halvesImage() throws -> CGImage {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: 400, height: 100, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 200, height: 100))
        context.setFillColor(CGColor(srgbRed: 0, green: 1, blue: 0, alpha: 1))
        context.fill(CGRect(x: 200, y: 0, width: 200, height: 100))
        return try XCTUnwrap(context.makeImage())
    }

    /// 再生中のカールの裏面に使う画像(パッチの表→裏の差し替えの 2 つ目)
    private func curlBackContent(in view: ReaderView) -> CGImage? {
        for overlay in view.layer?.sublayers ?? [] {
            for patch in overlay.sublayers ?? [] {
                guard let swap = patch.animation(forKey: "curlContents") as? CAKeyframeAnimation,
                      let back = swap.values?.last else { continue }
                return (back as! CGImage)
            }
        }
        return nil
    }

    /// めくり途中、着地側(かぶさられて暗くなる側)と表面(リーフ)が
    /// ライブ表示と同じ向き(正立)で見えること。
    /// 「かぶさってくる側のページが上下反転する」の回帰テスト
    func testCurlMidTurnShowsLandingAndFrontUpright() throws {
        for leafOnLeft in [false, true] {
            let view = makeReaderView()
            let reference = try render(view.layer!)
            // 旧内容=実経路のスナップショット(ライブと同じ絵)、新内容=灰色。
            // めくり始めの画面はライブ表示とほぼ同じに見えるはず
            let oldContent = try XCTUnwrap(view.snapshotContent())
            let overlay = try XCTUnwrap(PageCurlOverlay.makeStatic(
                .init(bounds: view.bounds, leafOnLeft: leafOnLeft,
                      oldContent: oldContent,
                      newContent: solidImage(gray: 0.5)),
                progress: 0.1))
            view.layer!.addSublayer(overlay)
            defer { overlay.removeFromSuperlayer() }
            let rendered = try render(view.layer!)

            // 着地側(リーフの反対側)はほぼ全面が旧内容の静止表示
            let landingXs = leafOnLeft ? [150, 170] : [30, 50]
            // リーフ側もめくり始めは表面(旧内容)がほぼ元の位置にある
            // (わずかな傾き・陰があるため許容差を広めにとる)
            let leafXs = leafOnLeft ? [30, 50] : [150, 170]
            for x in landingXs + leafXs {
                for row in [15, Int(size.height) - 15] {
                    let got = pixel(rendered, x: x, row: row)
                    let want = pixel(reference, x: x, row: row)
                    XCTAssertTrue(
                        roughlyEqual(got, want, tolerance: 70),
                        "leafOnLeft=\(leafOnLeft) (\(x),\(row)): " +
                        "got \(got) want \(want)(上下反転すると赤と青が入れ替わる)")
                }
            }
        }
    }

    /// めくり途中に帯の継ぎ目が横線(暗い筋)として見えないこと。
    /// 白一色ページなら、どの行の平均輝度も近傍の行と大きく違わないはず
    /// (帯間の隙間・陰の段差があると特定の行だけ暗く沈む)
    func testCurlMidTurnHasNoHorizontalSeamLines() throws {
        let white = solidImage(gray: 1)
        let view = makeReaderView(image: white)
        let content = try XCTUnwrap(view.snapshotContent())
        for progress in [CGFloat(0.25), 0.45, 0.65] {
            let overlay = try XCTUnwrap(PageCurlOverlay.makeStatic(
                .init(bounds: view.bounds, leafOnLeft: false,
                      oldContent: content, newContent: content),
                progress: progress))
            view.layer!.addSublayer(overlay)
            defer { overlay.removeFromSuperlayer() }
            let bytes = try render(view.layer!)

            // 行ごとの平均輝度(R チャンネルで十分)
            let height = Int(size.height)
            let width = Int(size.width)
            let rowMeans = (0..<height).map { row -> Int in
                var sum = 0
                for x in 0..<width {
                    sum += Int(bytes[(row * width + x) * 4])
                }
                return sum / width
            }
            var seamRows: [Int] = []
            for row in 6..<(height - 6) {
                let neighbors = min(rowMeans[row - 3], rowMeans[row + 3])
                if rowMeans[row] < neighbors - 12 {
                    seamRows.append(row)
                }
            }
            XCTAssertTrue(seamRows.isEmpty,
                "progress=\(progress) で横線ノイズ検出: 行 \(seamRows)")
        }
    }

    /// めくり始め(progress=0.2)は「下の角が先行して」空くこと。
    /// リーフ元位置で、ライブ内容(新しいページ)が見えている割合が
    /// 下の帯のほうが上の帯より多い。両リーフ方向で確認する
    /// (ねじれは序盤に集中させ中盤でフェードアウトするため、序盤で見る)
    func testCurlMidTurnLiftsBottomCornerFirst() throws {
        for leafOnLeft in [false, true] {
            let view = makeReaderView()
            let reference = try render(view.layer!)
            let newContent = try XCTUnwrap(view.snapshotContent())
            // 旧内容は灰色 1 色: 「ライブと一致=空いた」「灰色=まだ覆われている」
            let overlay = try XCTUnwrap(PageCurlOverlay.makeStatic(
                .init(bounds: view.bounds, leafOnLeft: leafOnLeft,
                      oldContent: solidImage(gray: 0.5),
                      newContent: newContent),
                progress: 0.2))
            view.layer!.addSublayer(overlay)
            defer { overlay.removeFromSuperlayer() }
            let rendered = try render(view.layer!)

            // 基準画像の視覚上の上下を色で判定する(左上=赤/左下=青)
            let topRowCandidates = [8, Int(size.height) - 8]
            let topRow = topRowCandidates.first {
                pixel(reference, x: 50, row: $0).r > 150
            } ?? 8
            let bottomRow = topRow == 8 ? Int(size.height) - 8 : 8

            // リーフ元位置の帯(ノド寄りと画面端は避ける)
            let xRange = leafOnLeft
                ? 2..<(Int(size.width) / 2 - 10)
                : (Int(size.width) / 2 + 10)..<(Int(size.width) - 2)
            func revealedCount(row: Int) -> Int {
                xRange.count { x in
                    roughlyEqual(pixel(rendered, x: x, row: row),
                                 pixel(reference, x: x, row: row))
                }
            }
            let topRevealed = revealedCount(row: topRow)
            let bottomRevealed = revealedCount(row: bottomRow)
            XCTAssertGreaterThan(bottomRevealed, topRevealed,
                "leafOnLeft=\(leafOnLeft): 下の角が先に空くはず" +
                "(上=\(topRevealed) 下=\(bottomRevealed))")
        }
    }

    /// setPages の事前引き当て(preResampled)が最初のフレームから使われる
    /// =めくり効果のスナップショットにフィルタ済みの絵が入ることの検証
    func testPreResampledSeedsFirstFrame() throws {
        let view = ReaderView(frame: CGRect(origin: .zero, size: size))
        let dark = solidImage(gray: 0.1)
        // 実レイアウトと同じ目標ピクセルサイズを予測し、その寸法の
        // 「完成画像」(明るい灰色)を用意して引き当てとして渡す
        let targets = try XCTUnwrap(view.predictedResampleSizes(
            for: [CGSize(width: dark.width, height: dark.height)]))
        let context = CGContext(
            data: nil, width: Int(targets[0].width), height: Int(targets[0].height),
            bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(CGColor(gray: 0.9, alpha: 1))
        context.fill(CGRect(origin: .zero, size: targets[0]))
        let bright = context.makeImage()!

        view.setPages([dark], readsFromLeft: false, keyPrefix: "", printAppearanceTag: "",
                      preResampled: [ResampledPage(size: targets[0], image: bright,
                          processing: view.imageProcessingSettings)])
        view.layoutSubtreeIfNeeded()
        let snapshot = try XCTUnwrap(view.snapshotContent())
        let data = try XCTUnwrap(snapshot.dataProvider?.data) as Data
        let center = (snapshot.height / 2 * snapshot.bytesPerRow)
            + (snapshot.width / 2 * 4)
        XCTAssertGreaterThan(Int(data[center]), 180,
            "中央画素が明るい=事前引き当てが最初のレイアウトで使われている")

        // 引き当てなしの対照: 原画(暗)がそのまま出る
        view.setPages([dark], readsFromLeft: false, keyPrefix: "", printAppearanceTag: "")
        view.layoutSubtreeIfNeeded()
        let plain = try XCTUnwrap(view.snapshotContent())
        let plainData = try XCTUnwrap(plain.dataProvider?.data) as Data
        let plainCenter = (plain.height / 2 * plain.bytesPerRow)
            + (plain.width / 2 * 4)
        XCTAssertLessThan(Int(plainData[plainCenter]), 100)
    }

    func testPreResampledRejectsSettingsChangedDuringCacheLookup() throws {
        let staleSettings: [ImageProcessingSettings] = [
            .init(interpolation: .high, noiseReduction: .none),
            .init(interpolation: .systemDefault, noiseReduction: .light),
        ]
        for processing in staleSettings {
            let view = ReaderView(frame: CGRect(origin: .zero, size: size))
            let dark = solidImage(gray: 0.1)
            let targets = try XCTUnwrap(view.predictedResampleSizes(
                for: [CGSize(width: dark.width, height: dark.height)]))
            let context = try XCTUnwrap(CGContext(
                data: nil, width: Int(targets[0].width), height: Int(targets[0].height),
                bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.setFillColor(CGColor(gray: 0.9, alpha: 1))
            context.fill(CGRect(origin: .zero, size: targets[0]))
            let bright = try XCTUnwrap(context.makeImage())
            // 旧設定で取得した完成画像が、設定変更後に届く状況を実表示へ渡す。
            view.setPages([dark], readsFromLeft: false, keyPrefix: "", printAppearanceTag: "",
                          preResampled: [.init(size: targets[0], image: bright, processing: processing)])
            view.layoutSubtreeIfNeeded()
            let snapshot = try XCTUnwrap(view.snapshotContent())
            let data = try XCTUnwrap(snapshot.dataProvider?.data) as Data
            let center = snapshot.height / 2 * snapshot.bytesPerRow + snapshot.width / 2 * 4
            XCTAssertLessThan(Int(data[center]), 100,
                              "旧処理条件の完成画像を最初のフレームへ採用しない: \(processing)")
        }
    }
}

/// 渡した画像をそのままページにする本。pausing のページは resume まで読み込みを止める
private actor LandingSource: BookSource {
    nonisolated let url = URL(fileURLWithPath: "/stub/landing-book")
    nonisolated var supportsDateSort: Bool { false }
    nonisolated let paused = XCTestExpectation(description: "前ページの読み込み待機")
    private let pages: [CGImage]
    private let pausing: Int?
    private var isPaused = false
    private var continuation: CheckedContinuation<Void, Never>?

    init(pages: [CGImage], pausing: Int? = nil) {
        self.pages = pages
        self.pausing = pausing
    }

    func entries() async throws -> [PageEntry] {
        pages.indices.map {
            PageEntry(id: $0, name: "p\($0).png", pathInBook: "p\($0).png",
                      fileURL: nil, creationDate: nil, modificationDate: nil)
        }
    }

    func image(for entry: PageEntry, maxPixelSize: Int?) async throws -> CGImage {
        if entry.id == pausing, !isPaused {
            isPaused = true
            await withCheckedContinuation {
                continuation = $0
                paused.fulfill()
            }
        }
        return pages[entry.id]
    }

    func resume() {
        continuation?.resume()
        continuation = nil
    }
}
