import AppKit

/// キーアクション番号(仕様書 §5.5)の表示名と、キーの人間可読表記。
/// バインディング編集 UI で使う。
enum ActionNames {
    /// 番号は対応表(ReaderAction.fromLegacyKeyNumber)に 0 から隙間なく並ぶ
    static let allKeyActionNumbers = (0...).prefix { ReaderAction.fromLegacyKeyNumber($0) != nil }

    /// 対応表に無い番号(将来の版が保存した番号など)は番号のまま見せる
    static func keyActionName(_ number: Int) -> String {
        ReaderAction.fromLegacyKeyNumber(number)?.displayName ?? "#\(number)"
    }

    static let allMouseActionNumbers = (0...).prefix { ReaderAction.fromLegacyMouseNumber($0) != nil }

    /// マウスアクション番号(仕様書 §5.6)の表示名。ジェスチャ HUD と
    /// マウス割当編集 UI で使う。
    /// 28/29 は保存値を変えず実挙動名で表示する(仕様書 §13.3 の読替と同じ向き)
    static func mouseActionName(_ number: Int) -> String {
        ReaderAction.fromLegacyMouseNumber(number)?.displayName ?? "#\(number)"
    }

    /// マウス側で switchAction(左綴じ時の対称入替)を付けられるアクション番号
    /// = 入替ペア switchedLegacyMouseNumber の両側
    /// (旧 PreferenceController.m:2182-2196 の可否リスト。仕様書 §5.4)
    static let mouseSwitchActionEligible = Set(
        allMouseActionNumbers.filter { ReaderAction.switchedLegacyMouseNumber($0) != $0 })

    /// マウストリガ(button+modifier)の可読表記("shift+Left Drag Right" 等)
    static func mouseTriggerName(button: Int, modifiers: Int) -> String {
        var parts: [String] = []
        let flags = modifiers % 100  // 下 2 桁が装飾キー(仕様書 §5.2)
        if flags & LegacyModifier.shift != 0 { parts.append("shift") }
        if flags & LegacyModifier.option != 0 { parts.append("option") }
        if flags & LegacyModifier.control != 0 { parts.append("control") }
        parts.append(mouseTriggerBaseName(button: button,
                                          kindModifier: modifiers - flags))
        return parts.joined(separator: "+")
    }

    private static func mouseButtonName(_ button: Int) -> String {
        switch button {
        case 0: String(localized: "Left")
        case 1: String(localized: "Right")
        case 2: String(localized: "Middle")
        default: String(localized: "Button \(button + 1)")
        }
    }

    /// トリガの基本名(装飾キー抜き)。仮想ボタン(1000-8000)は種別名、
    /// 実ボタンは modifier の百の位でクリック/ドラッグ 5 種を区別する
    static func mouseTriggerBaseName(button: Int, kindModifier: Int) -> String {
        switch button {
        case VirtualButton.swipeRight: return String(localized: "Swipe Right")
        case VirtualButton.swipeLeft: return String(localized: "Swipe Left")
        case VirtualButton.swipeUp: return String(localized: "Swipe Up")
        case VirtualButton.swipeDown: return String(localized: "Swipe Down")
        case VirtualButton.pinchIn: return String(localized: "Pinch In")
        case VirtualButton.pinchOut: return String(localized: "Pinch Out")
        case VirtualButton.rotateRight: return String(localized: "Rotate Gesture Right")
        case VirtualButton.rotateLeft: return String(localized: "Rotate Gesture Left")
        default: break
        }
        let name = mouseButtonName(button)
        switch kindModifier {
        case LegacyModifier.drag: return String(localized: "\(name) Drag")
        case LegacyModifier.dragLeft: return String(localized: "\(name) Drag Left")
        case LegacyModifier.dragRight: return String(localized: "\(name) Drag Right")
        case LegacyModifier.dragUp: return String(localized: "\(name) Drag Up")
        case LegacyModifier.dragDown: return String(localized: "\(name) Drag Down")
        default: return String(localized: "\(name) Click")
        }
    }

    /// 数値を使うマウスアクション → (単位, 既定値の表示)。それ以外は
    /// 数値欄を出さない(「数値」列が全行に並ぶ分かりにくさの解消)
    static func mouseValueUnit(_ number: Int) -> (unit: String, defaultValue: String)? {
        switch number {
        case 5, 19, 20: (String(localized: "pages"), "10")
        case 37, 38, 39, 40: ("px", "20")
        default: nil
        }
    }

    /// 「できること別」設定画面のカテゴリ(キーアクション番号 0-55)
    static let keyActionCategories: [(title: String, numbers: [Int])] = [
        (String(localized: "Turn Pages"), [0, 1, 2, 3, 13, 14, 4, 5]),
        (String(localized: "Bookmarks"), [10, 6, 7]),
        (String(localized: "Books & Folders"), [8, 9, 35, 36, 48]),
        (String(localized: "Scrolling"), [24, 25, 26, 27, 28, 29, 30, 31, 32, 33]),
        (String(localized: "View"), [42, 51, 52, 11, 19, 40, 41, 15, 16, 53, 55]),
        (String(localized: "Tools"), [34, 37, 38, 18, 20, 12, 17, 21, 39, 54]),
        (String(localized: "File & Window"), [22, 23, 43, 44, 45, 46, 47, 49, 50]),
    ]

    /// キー側で switchAction(左綴じ時の対称入替)を付けられるアクション
    /// (入替ペア switchedLegacyKeyNumber の両側。仕様書 §5.4)
    static let keySwitchActionEligible = Set(
        allKeyActionNumbers.filter { ReaderAction.switchedLegacyKeyNumber($0) != $0 })

    /// 数値を使うキーアクション → (単位, 既定値)。39(%ジャンプ)は
    /// キーごとに値が異なるため機能単位の一括編集はせずチップ側で扱う
    static func keyValueUnit(_ number: Int) -> (unit: String, defaultValue: String)? {
        switch number {
        case 13, 14: (String(localized: "pages"), "10")
        case 30, 31, 32, 33: ("px", "20")
        case 39: ("%", "0")
        default: nil
        }
    }

    /// 「できること別」設定画面のカテゴリ(タイトル, マウスアクション番号列)。
    /// ドラッグスクロール(41)は基本セットでは効かない(仕様書 §5.7.5)ため
    /// ここには載せず、表示モード上書きの編集でのみ扱う
    static let mouseActionCategories: [(title: String, numbers: [Int])] = [
        (String(localized: "Turn Pages"), [6, 7, 0, 8, 9, 1, 19, 20, 5, 10, 11, 2]),
        (String(localized: "Bookmarks"), [16, 12, 13, 3]),
        (String(localized: "Books & Folders"), [14, 15, 4, 44, 45, 46, 60]),
        (String(localized: "Scrolling"), [31, 32, 33, 34, 42, 35, 36, 37, 38, 39, 40]),
        (String(localized: "View"), [51, 63, 64, 17, 25, 49, 50, 55, 21, 22, 27]),
        (String(localized: "Tools"), [43, 47, 48, 24, 26, 18, 23, 59]),
        (String(localized: "File & Window"), [28, 29, 30, 52, 53, 54, 56, 57, 58, 61, 62]),
    ]

    /// ボタン単体の表示名(追加シートのボタン選択用。サイドボタンは役割を併記)
    static func mouseButtonDisplayName(_ button: Int) -> String {
        switch button {
        case 3: String(localized: "Button 4 (back side)")
        case 4: String(localized: "Button 5 (forward side)")
        default: mouseButtonName(button)
        }
    }

    /// カタログの人間向けトリガ名。機械的な「ボタン N」表記より先に
    /// サイドボタン等の役割名を使う(設定 UI 用)
    static func catalogTriggerName(button: Int) -> String {
        switch button {
        case 0: String(localized: "Left Click")
        case 1: String(localized: "Right Click")
        case 2: String(localized: "Middle Click")
        case 3: String(localized: "Side Button (Back)")
        case 4: String(localized: "Side Button (Forward)")
        default: mouseTriggerBaseName(button: button, kindModifier: 0)
        }
    }

    /// キー 1 文字の可読表記(矢印・機能キー等)
    static func keyName(for character: Character) -> String {
        guard let scalar = character.unicodeScalars.first else { return String(character) }
        switch Int(scalar.value) {
        case NSLeftArrowFunctionKey: return "←"
        case NSRightArrowFunctionKey: return "→"
        case NSUpArrowFunctionKey: return "↑"
        case NSDownArrowFunctionKey: return "↓"
        case NSPageUpFunctionKey: return "page up"
        case NSPageDownFunctionKey: return "page down"
        case NSHomeFunctionKey: return "home"
        case NSEndFunctionKey: return "end"
        case NSDeleteFunctionKey: return "del"
        case 0x09, 0x19: return "tab"  // 0x19=NSBackTabCharacter(Shift+Tab)。修飾 shift と併せ "shift+tab" 表示
        case 0x0D: return "return"
        case 0x03: return "enter"
        case 0x20: return "space"
        case 0x1B: return "esc"
        case 0x7F: return "delete"
        default:
            if NSF1FunctionKey <= Int(scalar.value), Int(scalar.value) <= NSF35FunctionKey {
                return "F\(Int(scalar.value) - NSF1FunctionKey + 1)"
            }
            return String(character)
        }
    }

    /// 修飾込みの表記("shift+option+←" 等。仕様書 §5.2 の符号化に対応)
    static func displayName(for binding: KeyBinding) -> String {
        var parts: [String] = []
        if binding.modifiers & LegacyModifier.shift != 0 { parts.append("shift") }
        if binding.modifiers & LegacyModifier.option != 0 { parts.append("option") }
        if binding.modifiers & LegacyModifier.control != 0 { parts.append("control") }
        if binding.modifiers & LegacyModifier.numericPad != 0 { parts.append("num") }
        parts.append(keyName(for: binding.key))
        return parts.joined(separator: "+")
    }
}

extension ReaderAction {
    /// 設定画面とジェスチャ HUD の表示名(キーとマウスで共用)。「(by side)」= 画面のどちら半分で
    /// 操作したかで動作が変わる positional 系(仕様書 §5.6 の ** 付き)。
    var displayName: String {
        switch self {
        case .nextPage: String(localized: "Next Page")
        case .previousPage: String(localized: "Previous Page")
        case .halfNextPage: String(localized: "Half Page Forward")
        case .halfPreviousPage: String(localized: "Half Page Backward")
        case .goToLastPage: String(localized: "Last Page")
        case .goToFirstPage: String(localized: "First Page")
        case .nextBookmark: String(localized: "Next Bookmark")
        case .previousBookmark: String(localized: "Previous Bookmark")
        case .nextBook: String(localized: "Next Book")
        case .previousBook: String(localized: "Previous Book")
        case .addRemoveBookmark: String(localized: "Add/Remove Bookmark")
        case .switchSingleSpread: String(localized: "Toggle Single/Spread")
        case .toggleShowNumber: String(localized: "Show page number")
        case .toggleShowPageBar: String(localized: "Show page bar")
        case .skip: String(localized: "Skip Forward")
        case .backSkip: String(localized: "Skip Backward")
        case .viewOriginalRight: String(localized: "View Original (right)")
        case .viewOriginalLeft: String(localized: "View Original (left)")
        case .toggleSlideshow: String(localized: "Slideshow")
        case .showThumbnail: String(localized: "Show Thumbnails")
        case .cycleReadMode: String(localized: "Cycle Reading Direction")
        case .goToPage: String(localized: "Go to Page")
        case .showInFinderRight: String(localized: "Show in Finder (right)")
        case .showInFinderLeft: String(localized: "Show in Finder (left)")
        case .pageUp: String(localized: "Screen Up")
        case .pageDown: String(localized: "Screen Down")
        case .pageUpOrPreviousPage: String(localized: "Screen Up / Previous Page")
        case .pageDownOrNextPage: String(localized: "Screen Down / Next Page")
        case .scrollToTop: String(localized: "Scroll to Top")
        case .scrollToEnd: String(localized: "Scroll to End")
        case .scrollUp: String(localized: "Scroll Up")
        case .scrollDown: String(localized: "Scroll Down")
        case .scrollLeft: String(localized: "Scroll Left")
        case .scrollRight: String(localized: "Scroll Right")
        case .toggleLoupe: String(localized: "Toggle Loupe")
        case .nextSubFolder: String(localized: "Next Subfolder")
        case .previousSubFolder: String(localized: "Previous Subfolder")
        case .loupePowerUp: String(localized: "Loupe Zoom In")
        case .loupePowerDown: String(localized: "Loupe Zoom Out")
        case .goToPercent: String(localized: "Go to Percent")
        case .rotateRight: String(localized: "Rotate Right")
        case .rotateLeft: String(localized: "Rotate Left")
        case .cycleViewMode: String(localized: "Cycle View Mode")
        case .trashRight: String(localized: "Move to Trash (right)")
        case .trashLeft: String(localized: "Move to Trash (left)")
        case .cycleSortMode: String(localized: "Cycle Sort Mode")
        case .shuffle: String(localized: "Shuffle")
        case .closeWindow: String(localized: "Close")
        case .openLastPage: String(localized: "Open the Last Book")
        case .toggleFullscreen: String(localized: "Toggle Full Screen")
        case .minimizeWindow: String(localized: "Minimize")
        case .enlargeViewMode: String(localized: "Enlarge View Mode")
        case .reduceViewMode: String(localized: "Reduce View Mode")
        case .dragScroll: String(localized: "Drag Scroll")
        case .contextualMenu: String(localized: "Contextual Menu")
        case .toggleInterpolation: String(localized: "Toggle Interpolation")
        case .epubGoBack: String(localized: "EPUB: Go Back to Link Source")
        case .toggleHalftoneDisplay: String(localized: "Toggle Halftone Display")

        case .positionalNextPrevPage: String(localized: "Next/Previous Page (by side)")
        case .positionalHalfNextPrev: String(localized: "Half Page Forward/Backward (by side)")
        case .positionalLastTop: String(localized: "Last/First Page (by side)")
        case .positionalNextPrevBookmark: String(localized: "Next/Previous Bookmark (by side)")
        case .positionalNextPrevBook: String(localized: "Next/Previous Book (by side)")
        case .positionalSkipBack: String(localized: "Skip Forward/Backward (by side)")
        case .positionalViewOriginal: String(localized: "View Original (by side)")
        case .positionalShowInFinder: String(localized: "Show in Finder (by side)")
        case .positionalPageUpDownTurn: String(localized: "Screen Up/Down + Turn Page (by side)")
        case .positionalTrash: String(localized: "Move to Trash (by side)")
        case .positionalRotate: String(localized: "Rotate (by side)")
        case .positionalNextPrevSubFolder: String(localized: "Next/Previous Subfolder (by side)")
        }
    }
}
