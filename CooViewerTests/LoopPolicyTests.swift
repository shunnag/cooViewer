import XCTest

@testable import cooViewer

/// LoopCheck の保存値と端超え動作の対応(仕様書 §4.3.4、§4.9)
final class LoopPolicyTests: XCTestCase {
    private let table: [(stored: Int, atEnd: LoopPolicy.EdgeAction, atStart: LoopPolicy.EdgeAction)] = [
        (0, .wrap, .wrap),
        (1, .openAdjacent(openLast: false), .openAdjacent(openLast: false)),
        // 1 と 2 の差は巻頭超えだけ
        (2, .openAdjacent(openLast: false), .openAdjacent(openLast: true)),
        (3, .stop, .stop),
        // 範囲外の保存値は旧実装の else と同じ「何もしない」
        (-1, .stop, .stop),
        (4, .stop, .stop),
        (Int.max, .stop, .stop),
    ]

    func testStoredValuesMapToSpecifiedEdgeActions() {
        for row in table {
            let policy = LoopPolicy(storedValue: row.stored)
            XCTAssertEqual(policy.atEnd, row.atEnd, "巻末 \(row.stored)")
            XCTAssertEqual(policy.atStart, row.atStart, "巻頭 \(row.stored)")
        }
        XCTAssertEqual(LoopPolicy.allCases.map(\.rawValue), [0, 1, 2, 3], "保存値の割当を変えない")
    }

    /// 未設定は既定の 0(ループ)。読むだけでキーは書き換えない
    @MainActor
    func testSettingsStoreReadsTheLegacyKey() throws {
        let suiteName = "test.cooViewer.loop-policy-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = SettingsStore(defaults: defaults)
        XCTAssertEqual(store.loopPolicy, .loopInBook)
        for (stored, policy) in [(0, LoopPolicy.loopInBook), (1, .nextBook),
                                 (2, .nextBookPreviousFromEnd), (3, .stop), (99, .stop)] {
            defaults.set(stored, forKey: "LoopCheck")
            XCTAssertEqual(store.loopPolicy, policy)
            XCTAssertEqual(defaults.object(forKey: "LoopCheck") as? Int, stored)
        }
    }
}
