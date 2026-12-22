import XCTest
@testable import cooViewer

/// 割り当てに使う番号と表示名の対応表(仕様書 §5.5、§5.6)。番号は 1.x と共有する defaults に保存される
/// ので、並びと名前を実装とは別に固定する。名前は英語の原文キーで書き、実行機の言語で照合する。
final class ActionNamesTests: XCTestCase {
    /// 添字 = キーアクション番号
    private let keyActionKeys = [
        "Next Page",
        "Previous Page",
        "Half Page Forward",
        "Half Page Backward",
        "Last Page",
        "First Page",
        "Next Bookmark",
        "Previous Bookmark",
        "Next Book",
        "Previous Book",
        "Add/Remove Bookmark",
        "Toggle Single/Spread",
        "Show page number",
        "Skip Forward",
        "Skip Backward",
        "View Original (right)",
        "View Original (left)",
        "Slideshow",
        "Show Thumbnails",
        "Cycle Reading Direction",
        "Show page bar",
        "Go to Page",
        "Show in Finder (right)",
        "Show in Finder (left)",
        "Screen Up",
        "Screen Down",
        "Screen Up / Previous Page",
        "Screen Down / Next Page",
        "Scroll to Top",
        "Scroll to End",
        "Scroll Up",
        "Scroll Down",
        "Scroll Left",
        "Scroll Right",
        "Toggle Loupe",
        "Next Subfolder",
        "Previous Subfolder",
        "Loupe Zoom In",
        "Loupe Zoom Out",
        "Go to Percent",
        "Rotate Right",
        "Rotate Left",
        "Cycle View Mode",
        "Move to Trash (right)",
        "Move to Trash (left)",
        "Cycle Sort Mode",
        "Close",
        "Shuffle",
        "Open the Last Book",
        "Toggle Full Screen",
        "Minimize",
        "Enlarge View Mode",
        "Reduce View Mode",
        "Toggle Interpolation",
        "EPUB: Go Back to Link Source",
        "Toggle Halftone Display",
    ]

    /// 添字 = マウスアクション番号。28/29 は旧ラベルではなく実挙動の名前(仕様書 §13.3)
    private let mouseActionKeys = [
        "Next/Previous Page (by side)",
        "Half Page Forward/Backward (by side)",
        "Last/First Page (by side)",
        "Next/Previous Bookmark (by side)",
        "Next/Previous Book (by side)",
        "Skip Forward/Backward (by side)",
        "Next Page",
        "Previous Page",
        "Half Page Forward",
        "Half Page Backward",
        "Last Page",
        "First Page",
        "Next Bookmark",
        "Previous Bookmark",
        "Next Book",
        "Previous Book",
        "Add/Remove Bookmark",
        "Toggle Single/Spread",
        "Show page number",
        "Skip Forward",
        "Skip Backward",
        "View Original (right)",
        "View Original (left)",
        "Slideshow",
        "Show Thumbnails",
        "Cycle Reading Direction",
        "Show page bar",
        "View Original (by side)",
        "Show in Finder (right)",
        "Show in Finder (left)",
        "Show in Finder (by side)",
        "Screen Up",
        "Screen Down",
        "Screen Up / Previous Page",
        "Screen Down / Next Page",
        "Scroll to Top",
        "Scroll to End",
        "Scroll Up",
        "Scroll Down",
        "Scroll Left",
        "Scroll Right",
        "Drag Scroll",
        "Screen Up/Down + Turn Page (by side)",
        "Toggle Loupe",
        "Next Subfolder",
        "Previous Subfolder",
        "Next/Previous Subfolder (by side)",
        "Loupe Zoom In",
        "Loupe Zoom Out",
        "Rotate Right",
        "Rotate Left",
        "Cycle View Mode",
        "Move to Trash (right)",
        "Move to Trash (left)",
        "Move to Trash (by side)",
        "Rotate (by side)",
        "Cycle Sort Mode",
        "Close",
        "Shuffle",
        "Contextual Menu",
        "Open the Last Book",
        "Toggle Full Screen",
        "Minimize",
        "Enlarge View Mode",
        "Reduce View Mode",
    ]

    private func localized(_ key: String) -> String {
        String(localized: String.LocalizationValue(key))
    }

    func testEveryKeyActionNumberKeepsItsName() {
        XCTAssertEqual(ActionNames.allKeyActionNumbers, Array(keyActionKeys.indices))
        for (number, key) in keyActionKeys.enumerated() {
            XCTAssertEqual(ActionNames.keyActionName(number), localized(key), "キー \(number)")
        }
    }

    func testEveryMouseActionNumberKeepsItsName() {
        XCTAssertEqual(ActionNames.allMouseActionNumbers, Array(mouseActionKeys.indices))
        for (number, key) in mouseActionKeys.enumerated() {
            XCTAssertEqual(ActionNames.mouseActionName(number), localized(key), "マウス \(number)")
        }
    }

    /// 1.x や将来の版が保存した未知の番号は、消さずに番号のまま見せる
    func testUnknownNumbersAreShownAsNumbers() {
        for number in [-1, 56, 999] {
            XCTAssertEqual(ActionNames.keyActionName(number), "#\(number)")
        }
        for number in [-1, 65, 999] {
            XCTAssertEqual(ActionNames.mouseActionName(number), "#\(number)")
        }
    }

    /// 左綴じでの入替を付けられる番号(仕様書 §5.4)
    func testSwitchActionEligibleNumbers() {
        XCTAssertEqual(ActionNames.keySwitchActionEligible,
                       [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 13, 14, 26, 27, 35, 36])
        XCTAssertEqual(ActionNames.mouseSwitchActionEligible,
                       [6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 19, 20, 33, 34, 44, 45])
    }
}
