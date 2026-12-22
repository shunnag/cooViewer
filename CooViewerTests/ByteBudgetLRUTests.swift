import XCTest
@testable import cooViewer

/// PageCache・ImageResampler・ThumbnailCache が共有する LRU の規則(設計書 §5)。
final class ByteBudgetLRUTests: XCTestCase {
    private func lru(_ keys: String..., cost: Int = 10) -> ByteBudgetLRU<String, Int> {
        var lru = ByteBudgetLRU<String, Int>()
        for (value, key) in keys.enumerated() { lru.insert(value, for: key, cost: cost) }
        return lru
    }

    func testEvictsOldestUntilWithinLimit() {
        var cache = lru("a", "b", "c", "d")
        var evicted: [String] = []
        cache.evict(to: 40) { evicted.append($0) }
        XCTAssertEqual(evicted, [], "上限ちょうどでは捨てない")
        cache.evict(to: 25) { evicted.append($0) }
        XCTAssertEqual(evicted, ["a", "b"])
        XCTAssertEqual(cache.count, 2)
        XCTAssertEqual(cache.totalCost, 20)
        XCTAssertNil(cache["a"])
        XCTAssertEqual(cache["d"], 3)
    }

    func testKeepsLastEntryEvenOverLimit() {
        var cache = lru("a", "b")
        cache.evict(to: 1)
        XCTAssertEqual(cache.count, 1)
        XCTAssertTrue(cache.contains("b"))
        XCTAssertEqual(cache.totalCost, 10)
    }

    func testOnlyTouchProtectsFromEviction() {
        var cache = lru("a", "b", "c")
        XCTAssertEqual(cache.touch("a"), 0)
        XCTAssertNil(cache.touch("missing"))
        // 参照だけでは順序を変えない。
        XCTAssertEqual(cache["b"], 1)
        XCTAssertTrue(cache.contains("b"))
        var evicted: [String] = []
        cache.evict(to: 10) { evicted.append($0) }
        XCTAssertEqual(evicted, ["b", "c"])
        XCTAssertTrue(cache.contains("a"))
    }

    func testReplacingUpdatesCostAndBecomesNewest() {
        var cache = lru("a", "b")
        cache.insert(9, for: "a", cost: 3)
        XCTAssertEqual(cache.count, 2)
        XCTAssertEqual(cache.totalCost, 13)
        cache.evict(to: 3)
        XCTAssertEqual(cache["a"], 9)
        XCTAssertFalse(cache.contains("b"))
    }

    func testRemoveKeepsCostAndOrderConsistent() {
        var cache = lru("a", "b", "c")
        cache.remove("b")
        cache.remove("missing")
        XCTAssertEqual(cache.totalCost, 20)
        cache.evict(to: 10)
        XCTAssertTrue(cache.contains("c"))
        cache.removeAll()
        XCTAssertEqual(cache.count, 0)
        XCTAssertEqual(cache.totalCost, 0)
        cache.evict(to: 0)
    }
}
