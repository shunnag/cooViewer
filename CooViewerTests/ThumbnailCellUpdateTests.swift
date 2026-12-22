import AppKit
import SwiftUI
import XCTest
@testable import cooViewer

/// 一覧の更新で作り直すセルの数。セルが自分の描画に要る値だけを受け取っていれば、SwiftUI は値の変わらない
/// セルの body を省く。Snapshot 全体や body のたびに作るクロージャを渡すと、サムネイル 1 枚の完成や
/// ピンチの 1 フレームごとに全セルを作り直す(設計書 §2.4 の自動グリッドでは数百セルになる)
@MainActor
final class ThumbnailCellUpdateTests: XCTestCase {
    private var root: URL!
    private var suite = ""
    private var window: NSWindow!
    private var host: NSView!
    private var model: ThumbnailOverlayModel!
    private var source: GatedThumbnailSource!

    override func setUp() async throws {
        root = try TestFixtures.makeTempDir()
        suite = "ThumbnailCellUpdate-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        model = ThumbnailOverlayModel(defaults: defaults, thumbnailCache: ThumbnailCache(
            diskRoot: root, pressure: FixedMemoryPressure(), diskWriter: DeferredImageWriter()))
        model.setCellSize(80, commit: false)
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 900),
                          styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        host = NSHostingView(rootView: ThumbnailOverlayView(model: model))
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        source = GatedThumbnailSource(count: 400)
        var snapshot = ThumbnailOverlayModel.Snapshot()
        snapshot.entries = source.pages
        snapshot.source = source
        snapshot.bookKey = suite
        snapshot.displayedIndices = [0]
        snapshot.prefetchConcurrency = 1
        model.present(snapshot: snapshot)
        try await waitUntil("最初の描画と 1 枚目の要求") {
            let requested = await self.source.isBlocked
            return requested && self.model.viewportSize != .zero && self.model.cellBodyCount >= self.visibleCells
        }
    }

    override func tearDown() async throws {
        await source.releaseAll()
        await model.clear()?.value
        window.contentView = nil
        window.close()
        UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: root)
    }

    private var visibleCells: Int { model.layout.groups(onScreen: model.screen).count }

    /// 起きるはずの変化を、更新を流しながら待つ。混んだ実行機でも時間切れで落ちないよう上限は長く取る
    /// (成り立てばすぐ戻る)
    private func waitUntil(_ what: String, _ condition: () async throws -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(60))
        while ContinuousClock.now < deadline {
            host.layoutSubtreeIfNeeded()
            if try await condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("時間切れ: \(what)(評価 \(model.cellBodyCount) 回)")
    }

    /// 起きないはずの更新を待つ、有限の猶予。「増えない」ことには待ち合わせる合図が無いので、ここだけ固定の
    /// 時間を置く。呼ぶ時点でソースは止まっているか読み終えていて、残り得るのはメインスレッドの SwiftUI の
    /// 更新だけなので、実行ループを数回まわせば届く。実行機が遅いときの害は余計な更新の見逃しだけで、
    /// 正しいコードが落ちることはない
    private func settle() async throws {
        for _ in 0..<5 {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    /// 前の更新の残りを数えないよう、増えなくなるのを確かめてから数え始める
    private func startCounting() async throws {
        try await waitUntil("前の更新の残りが無くなる") {
            let before = self.model.cellBodyCount
            try await self.settle()
            return self.model.cellBodyCount == before
        }
        model.cellBodyCount = 0
    }

    func testAnArrivingThumbnailUpdatesOnlyItsOwnCell() async throws {
        let cells = visibleCells
        XCTAssertGreaterThan(cells, 50)
        for arrival in 1...3 {
            try await startCounting()
            await source.release()
            try await waitUntil("\(arrival) 枚目の到着と、次の 1 枚の要求") {
                let requested = await self.source.isBlocked
                return requested && self.model.measuredAspects.count == arrival && self.model.cellBodyCount >= 1
            }
            try await settle()
            XCTAssertLessThan(model.cellBodyCount, cells / 10, "\(arrival) 枚目(全 \(cells) セル)")
        }
    }

    func testPinchFramesAndPageMovesDoNotRebuildEveryCell() async throws {
        await source.releaseAll()
        await model.waitForPrefetch()
        try await startCounting()
        let cells = visibleCells
        let shape = (model.layout.rows, model.layout.columns)
        for frame in 1...5 {
            model.pinchChanged(magnification: 1 + CGFloat(frame) * 0.0004)
            host.layoutSubtreeIfNeeded()
        }
        XCTAssertTrue(shape == (model.layout.rows, model.layout.columns), "行列の変わらない範囲のピンチで測る")
        // 現在ページの強調は、外れるセルと付くセルだけを作り直す
        model.focus(currentIndex: 3, displayedIndices: [3])
        try await waitUntil("強調の付け替え") { self.model.cellBodyCount >= 2 }
        try await settle()
        XCTAssertLessThan(model.cellBodyCount, cells / 10, "全 \(cells) セル")
    }

    /// 省いてはいけない更新: 解像度バケット(256 → 512)が変われば、見えている全セルが新しい目標を受け取る
    func testChangingTheResolutionBucketUpdatesEveryCell() async throws {
        await source.releaseAll()
        await model.waitForPrefetch()
        try await startCounting()
        model.setCellSize(300, commit: false)
        let cells = visibleCells
        XCTAssertGreaterThan(cells, 1)
        try await waitUntil("全 \(cells) セルの更新") { self.model.cellBodyCount >= cells }
    }
}

/// 許可した枚数だけ画像を返すソース
private actor GatedThumbnailSource: BookSource {
    nonisolated let url = URL(fileURLWithPath: "/test/thumbnail-cells-\(UUID().uuidString)")
    nonisolated let supportsDateSort = false
    nonisolated let pages: [PageEntry]
    private var isOpen = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    init(count: Int) {
        pages = (0..<count).map {
            PageEntry(id: $0, name: "\($0).png", pathInBook: "\($0).png",
                      fileURL: nil, creationDate: nil, modificationDate: nil)
        }
    }

    func entries() async throws -> [PageEntry] { pages }
    func containsProtectedContent() async -> Bool { true }

    /// 次の 1 枚の要求が許可を待って止まっている
    var isBlocked: Bool { !waiting.isEmpty }

    /// 止まっている 1 枚だけを通す
    func release() {
        guard !waiting.isEmpty else { return }
        waiting.removeFirst().resume()
    }

    func releaseAll() {
        isOpen = true
        for continuation in waiting { continuation.resume() }
        waiting = []
    }

    func image(for entry: PageEntry, maxPixelSize: Int?) async throws -> CGImage {
        if !isOpen { await withCheckedContinuation { waiting.append($0) } }
        let context = CGContext(data: nil, width: 12, height: 18, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        return context.makeImage()!
    }
}
