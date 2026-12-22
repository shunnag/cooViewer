import XCTest
@testable import cooViewer

/// 設定「キー割り当て」の「できること別」写像の検証(設計書 §7.6)
final class KeyBindingCatalogTests: XCTestCase {
    private func row(_ action: Int, _ key: Character, _ modifiers: Int = 0,
                     value: Double? = nil) -> KeyBinding {
        KeyBinding(legacyActionNumber: action, key: key, modifiers: modifiers,
                   value: value, switchAction: false)
    }

    func testCategoriesCoverAllKeyActions() {
        // カテゴリ表はキーアクション 0-55 を重複なく網羅する
        let all = ActionNames.keyActionCategories.flatMap(\.numbers)
        XCTAssertEqual(all.count, Set(all).count, "重複あり")
        XCTAssertEqual(Set(all), Set(0...55))
    }

    func testEPUBGoBackHasCatalogName() {
        // cooViewer-oxr.31・設計書 §2.4: フォールバックの番号表示にしない。
        XCTAssertNotEqual(ActionNames.keyActionName(54), "#54")
        XCTAssertFalse(ActionNames.keyActionName(54).isEmpty)
    }

    func testAssignmentIndicesListAllRowsOfAction() {
        let bindings = [row(0, "z"), row(1, "x"), row(0, " "),
                        row(0, "z", LegacyModifier.shift)]
        XCTAssertEqual(KeyBindingCatalog.assignmentIndices(for: 0, in: bindings),
                       [0, 2, 3])
    }

    func testIndexMatchesKeyAndModifiers() {
        let bindings = [row(0, "z"), row(2, "z", LegacyModifier.shift)]
        XCTAssertEqual(KeyBindingCatalog.index(ofKey: "z", modifiers: 0, in: bindings), 0)
        XCTAssertEqual(KeyBindingCatalog.index(ofKey: "z",
                                               modifiers: LegacyModifier.shift,
                                               in: bindings), 1)
        XCTAssertNil(KeyBindingCatalog.index(ofKey: "q", modifiers: 0, in: bindings))
    }

    func testSetValueAppliesToAllAssignmentsOfAction() {
        var bindings = [row(13, "\t", value: 10), row(13, "n"), row(0, "z")]
        KeyBindingCatalog.setValue(5, forAction: 13, in: &bindings)
        XCTAssertEqual(bindings[0].value, 5)
        XCTAssertEqual(bindings[1].value, 5)
        XCTAssertNil(bindings[2].value)
    }

    /// 数値欄の表示: 未設定は空欄、整数値は小数点なし、Int に収まらない値もそのまま見せる
    func testValueTextFormatsStoredNumbers() {
        let cases: [(Double?, String)] = [
            (nil, ""), (10, "10"), (0, "0"), (-3, "-3"), (2.5, "2.5"), (1e300, "1e+300"),
        ]
        for (value, text) in cases {
            XCTAssertEqual(row(13, "n", value: value).valueText, text)
        }
    }

    /// 機能単位の数値欄は先頭の割当行で代表させる。先頭が未設定なら後ろに値があっても空欄
    func testValueTextOfActionUsesFirstAssignment() {
        let bindings = [row(0, "z", value: 1), row(13, "\t", value: 10), row(13, "n", value: 5),
                        row(14, "m"), row(14, "k", value: 3)]
        XCTAssertEqual(KeyBindingCatalog.valueText(forAction: 13, in: bindings), "10")
        XCTAssertEqual(KeyBindingCatalog.valueText(forAction: 14, in: bindings), "")
        XCTAssertEqual(KeyBindingCatalog.valueText(forAction: 30, in: bindings), "")
    }

    /// 動作の付け替えで switchAction が残るのは、入替の対象どうしのときだけ(仕様書 §5.4)
    func testReassignKeepsSwitchActionOnlyForSwappableActions() {
        for number in ActionNames.allKeyActionNumbers {
            var binding = row(0, "z")
            binding.switchAction = true
            binding.reassign(to: number)
            XCTAssertEqual(binding.legacyActionNumber, number)
            XCTAssertEqual(binding.switchAction, ActionNames.keySwitchActionEligible.contains(number),
                           "action \(number)")
        }
    }

    func testKeySwitchEligibilityMatchesSwapPairs() {
        // 入替ペア(switchedLegacyKeyNumber)の両側だけが対象
        for number in 0...55 {
            let swaps = ReaderAction.switchedLegacyKeyNumber(number) != number
            XCTAssertEqual(ActionNames.keySwitchActionEligible.contains(number), swaps,
                           "action \(number)")
        }
    }
}
