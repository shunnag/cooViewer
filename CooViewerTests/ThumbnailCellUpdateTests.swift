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
        try await waitForCells { $0 >= self.visibleCells }
        try await settle()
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

    private func settle() async throws {
        for _ in 0..<5 {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    private func waitForCells(_ reached: (Int) -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !reached(model.cellBodyCount), ContinuousClock.now < deadline {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(reached(model.cellBodyCount), "一覧が更新されない(評価 \(model.cellBodyCount) 回)")
    }

    func testAnArrivingThumbnailUpdatesOnlyItsOwnCell() async throws {
        let cells = visibleCells
        XCTAssertGreaterThan(cells, 50)
        for arrival in 1...3 {
            model.cellBodyCount = 0
            await source.release()
            try await waitForCells { $0 >= 1 }
            try await settle()
            XCTAssertEqual(model.measuredAspects.count, arrival)
            XCTAssertLessThan(model.cellBodyCount, cells / 10, "\(arrival) 枚目(全 \(cells) セル)")
        }
    }

    func testPinchFramesAndPageMovesDoNotRebuildEveryCell() async throws {
        await source.releaseAll()
        await model.waitForPrefetch()
        try await settle()
        let cells = visibleCells
        let shape = (model.layout.rows, model.layout.columns)
        model.cellBodyCount = 0
        for frame in 1...5 {
            model.pinchChanged(magnification: 1 + CGFloat(frame) * 0.0004)
            host.layoutSubtreeIfNeeded()
        }
        XCTAssertTrue(shape == (model.layout.rows, model.layout.columns), "行列の変わらない範囲のピンチで測る")
        // 現在ページの強調は、外れるセルと付くセルだけを作り直す
        model.focus(currentIndex: 3, displayedIndices: [3])
        try await waitForCells { $0 >= 2 }
        try await settle()
        XCTAssertLessThan(model.cellBodyCount, cells / 10, "全 \(cells) セル")
    }

    /// 省いてはいけない更新: 解像度バケット(256 → 512)が変われば、見えている全セルが新しい目標を受け取る
    func testChangingTheResolutionBucketUpdatesEveryCell() async throws {
        await source.releaseAll()
        await model.waitForPrefetch()
        try await settle()
        model.cellBodyCount = 0
        model.setCellSize(300, commit: false)
        let cells = visibleCells
        XCTAssertGreaterThan(cells, 1)
        try await waitForCells { $0 >= cells }
    }
}

/// 許可した枚数だけ画像を返すソース
private actor GatedThumbnailSource: BookSource {
    nonisolated let url = URL(fileURLWithPath: "/test/thumbnail-cells-\(UUID().uuidString)")
    nonisolated let supportsDateSort = false
    nonisolated let pages: [PageEntry]
    private var permits = 0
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

    func release() {
        if waiting.isEmpty { permits += 1 } else { waiting.removeFirst().resume() }
    }

    func releaseAll() {
        isOpen = true
        for continuation in waiting { continuation.resume() }
        waiting = []
    }

    func image(for entry: PageEntry, maxPixelSize: Int?) async throws -> CGImage {
        if !isOpen {
            if permits > 0 { permits -= 1 } else { await withCheckedContinuation { waiting.append($0) } }
        }
        let context = CGContext(data: nil, width: 12, height: 18, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        return context.makeImage()!
    }
}
