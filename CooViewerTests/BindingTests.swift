import AppKit
import XCTest
@testable import cooViewer

final class BindingTests: XCTestCase {
    private let bindings = BindingConfiguration.builtInDefaults
    private let leftArrow = Character(UnicodeScalar(NSLeftArrowFunctionKey)!)

    @MainActor
    func testKanaTypingResolvesLetterKeysAfterExplicitCharacterBindings() throws {
        func event(_ characters: String, _ code: UInt16, flags: NSEvent.ModifierFlags = []) throws -> NSEvent {
            try XCTUnwrap(.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
                timestamp: 0, windowNumber: 0, context: nil, characters: characters,
                charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code))
        }
        for (kana, code, roman) in [("つ", UInt16(6), "z"), ("さ", 7, "x"), ("そ", 8, "c"), ("し", 2, "d")] {
            let key = try event(kana, code)
            let expected = bindings.resolveKey(character: Character(roman), modifiers: 0, fitMode: 0, readsFromLeft: false)
            XCTAssertEqual(bindings.resolveKey(event: key, fitMode: 0, readsFromLeft: false, kanaTyping: { true }), expected)
            XCTAssertNil(bindings.resolveKey(event: key, fitMode: 0, readsFromLeft: false, kanaTyping: { false }))
        }
        let shifted = try event("っ", 6, flags: .shift)
        XCTAssertEqual(bindings.resolveKey(event: shifted, fitMode: 0, readsFromLeft: false, kanaTyping: { true })?.action, .halfNextPage)
        var custom = bindings
        let explicit = KeyBinding(legacyActionNumber: 3, key: "つ", modifiers: 0, value: nil, switchAction: false)
        custom.keyNormal.insert(explicit, at: 0)
        XCTAssertEqual(custom.resolveKey(event: try event("つ", 6), fitMode: 0, readsFromLeft: false,
                                        kanaTyping: { XCTFail("explicit binding must win"); return false }), explicit)
    }

    /// 微動でクリックを失わない救済は中・サイドボタンだけに適用する(設計書 §2.4)。
    func testDragFallsBackToClickOnlyForMiddleAndSideButtons() {
        for button in [0, 1] {
            XCTAssertFalse(BindingConfiguration.dragFallsBackToClick(button: button))
        }
        for button in [2, 3, 4] {
            XCTAssertTrue(BindingConfiguration.dragFallsBackToClick(button: button))
        }
    }

    // MARK: - 既定バインディング(仕様書 §5.7)

    func testDefaultZIsNextPageInRTL() {
        let binding = bindings.resolveKey(character: "z", modifiers: 0,
                                          fitMode: 0, readsFromLeft: false)
        XCTAssertEqual(binding?.action, .nextPage)
    }

    func testSwitchActionSwapsInLTR() {
        // z は switchAction 付きなので左綴じでは PreviousPage になる(仕様書 §5.4)
        let binding = bindings.resolveKey(character: "z", modifiers: 0,
                                          fitMode: 0, readsFromLeft: true)
        XCTAssertEqual(binding?.action, .previousPage)
    }

    func testSpaceHasNoSwitchActionAndStaysNextPage() {
        let binding = bindings.resolveKey(character: " ", modifiers: 0,
                                          fitMode: 0, readsFromLeft: true)
        XCTAssertEqual(binding?.action, .nextPage)
    }

    func testDigitKeyIsGoToPercentWithValue() {
        let binding = bindings.resolveKey(character: "5", modifiers: 0,
                                          fitMode: 0, readsFromLeft: false)
        XCTAssertEqual(binding?.action, .goToPercent)
        XCTAssertEqual(binding?.value, 50)
    }

    /// shift+文字は charactersIgnoringModifiers が大文字を返す(shift は無視され
    /// ない)。既定は大文字で格納しないと実イベントと一致せず beep する。旧実装は
    /// 小文字格納で発火不能だった(cooViewer-esi の回帰防止。§5.7.1)
    func testShiftLetterDefaultsUseUppercaseCharacter() {
        let shift = LegacyModifier.shift
        let ctrlShift = LegacyModifier.shift + LegacyModifier.control
        // shift+z(実イベントは "Z")→ action 2 = halfNextPage(RTL、switchAction)
        XCTAssertEqual(bindings.resolveKey(character: "Z", modifiers: shift,
            fitMode: 0, readsFromLeft: false)?.action, .halfNextPage)
        // 旧来の小文字格納では発火しなかった(実イベントは "Z" を送るため)
        XCTAssertNil(bindings.resolveKey(character: "z", modifiers: shift,
            fitMode: 0, readsFromLeft: false))
        // shift+x → action 3 = halfPreviousPage
        XCTAssertEqual(bindings.resolveKey(character: "X", modifiers: shift,
            fitMode: 0, readsFromLeft: false)?.action, .halfPreviousPage)
        // shift+control+c → action 35 = nextSubFolder
        XCTAssertEqual(bindings.resolveKey(character: "C", modifiers: ctrlShift,
            fitMode: 0, readsFromLeft: false)?.action, .nextSubFolder)
        // shift+control+d → action 36 = previousSubFolder
        XCTAssertEqual(bindings.resolveKey(character: "D", modifiers: ctrlShift,
            fitMode: 0, readsFromLeft: false)?.action, .previousSubFolder)
    }

    /// shift+tab は charactersIgnoringModifiers が back-tab(0x19)で届く。plain
    /// tab 格納だと一致せず back-skip がキーで到達不能だった(cooViewer-esi)
    func testShiftTabResolvesToBackSkip() {
        let backTab = Character(UnicodeScalar(0x19)!)
        XCTAssertEqual(bindings.resolveKey(character: backTab,
            modifiers: LegacyModifier.shift, fitMode: 0, readsFromLeft: false)?.action,
            .backSkip)
        // plain tab + shift では解決しない(旧実装のバグ形)
        XCTAssertNil(bindings.resolveKey(character: "\t",
            modifiers: LegacyModifier.shift, fitMode: 0, readsFromLeft: false))
    }

    // MARK: - モード別解決順(仕様書 §5.3)

    func testFitWidthModeOverridesSpace() {
        // 幅フィット(mode2)では space=27 PageDown+NextPage
        let binding = bindings.resolveKey(character: " ", modifiers: 0,
                                          fitMode: 1, readsFromLeft: false)
        XCTAssertEqual(binding?.action, .pageDownOrNextPage)
    }

    func testFitWidthModeFallsBackToNormalArray() {
        // mode2 に z は無い → ノーマル配列へフォールバック
        let binding = bindings.resolveKey(character: "z", modifiers: 0,
                                          fitMode: 1, readsFromLeft: false)
        XCTAssertEqual(binding?.action, .nextPage)
    }

    func testNoScaleModeUsesMode3HorizontalScroll() {
        let binding = bindings.resolveKey(character: leftArrow, modifiers: 0,
                                          fitMode: 2, readsFromLeft: false)
        XCTAssertEqual(binding?.action, .scrollLeft)
        XCTAssertEqual(binding?.value, 20)
    }

    // MARK: - マウス(仕様書 §5.6, §5.7.4)

    func testLeftClickIsPositionalNextPrev() {
        let binding = bindings.resolveMouse(button: 0, modifiers: 0,
                                            fitMode: 0, readsFromLeft: false)
        XCTAssertEqual(binding?.action, .positionalNextPrevPage)
    }

    func testControlClickIsContextMenu() {
        let binding = bindings.resolveMouse(button: 0, modifiers: LegacyModifier.control,
                                            fitMode: 0, readsFromLeft: false)
        XCTAssertEqual(binding?.action, .contextualMenu)
    }

    func testPinchHasNoDefaultBinding() {
        // ピンチは常に連続ズームに固定なので既定割当を持たない(設計書 §2.4)。
        // 旧既定 pinchOut=63/pinchIn=64 は発火しないため外した
        XCTAssertNil(bindings.resolveMouse(button: VirtualButton.pinchIn, modifiers: 0,
                                           fitMode: 0, readsFromLeft: false))
        XCTAssertNil(bindings.resolveMouse(button: VirtualButton.pinchOut, modifiers: 0,
                                           fitMode: 0, readsFromLeft: false))
        // 回転・スワイプのジェスチャ既定は維持
        XCTAssertNotNil(bindings.resolveMouse(button: VirtualButton.rotateRight, modifiers: 0,
                                              fitMode: 0, readsFromLeft: false))
        XCTAssertNotNil(bindings.resolveMouse(button: VirtualButton.swipeLeft, modifiers: 0,
                                              fitMode: 0, readsFromLeft: false))
    }

    func testDragResolutionFallsBackToDirectionless() {
        // mode2 の既定は方向不問ドラッグ(100)=DragScroll のみ
        let binding = bindings.resolveDrag(button: 0, baseModifiers: 0,
                                           directionModifier: LegacyModifier.dragLeft,
                                           fitMode: 1, readsFromLeft: false)
        XCTAssertEqual(binding?.action, .dragScroll)
    }

    func testDragResolutionHonorsNonPrimaryButton() {
        // 右ボタンの方向別ドラッグ割当も解決される(仕様書 §5.9: 全ボタン共通)
        var config = BindingConfiguration.builtInDefaults
        config.mouseNormal.append(MouseBinding(
            legacyActionNumber: 6, button: 1, modifiers: LegacyModifier.dragLeft,
            value: nil, switchAction: false))
        let binding = config.resolveDrag(button: 1, baseModifiers: 0,
                                         directionModifier: LegacyModifier.dragLeft,
                                         fitMode: 0, readsFromLeft: false)
        XCTAssertEqual(binding?.action, .nextPage)
    }

    // MARK: - DragScroll の照会(仕様書 §5.7.5)

    func testDragScrollResolvesFromModeSpecificArray() {
        // Mode2/3 既定の button0+drag(100)=41
        XCTAssertNotNil(bindings.resolveDragScroll(
            button: 0, modifiers: LegacyModifier.drag, fitMode: 1))
        XCTAssertNotNil(bindings.resolveDragScroll(
            button: 0, modifiers: LegacyModifier.drag, fitMode: 2))
        // 修飾キー・ボタン不一致は不成立
        XCTAssertNil(bindings.resolveDragScroll(
            button: 0, modifiers: LegacyModifier.drag + LegacyModifier.shift, fitMode: 1))
        XCTAssertNil(bindings.resolveDragScroll(
            button: 1, modifiers: LegacyModifier.drag, fitMode: 1))
    }

    func testDragScrollNeverResolvesInFitToScreen() {
        // 旧実装は dragScrollDic を mode1-3 にしか配布しない(仕様書 §5.7.5)
        XCTAssertNil(bindings.resolveDragScroll(
            button: 0, modifiers: LegacyModifier.drag, fitMode: 0))
    }

    func testDragScrollIgnoresMode0Entries() {
        // mode0 配列の 41 はどのモードでも効かない(mode0 フォールバック無し)
        var config = BindingConfiguration.builtInDefaults
        config.mouseNormal.append(MouseBinding(
            legacyActionNumber: 41, button: 2, modifiers: LegacyModifier.drag,
            value: nil, switchAction: false))
        XCTAssertNil(config.resolveDragScroll(
            button: 2, modifiers: LegacyModifier.drag, fitMode: 1))
        XCTAssertNil(config.resolveDragScroll(
            button: 2, modifiers: LegacyModifier.drag, fitMode: 0))
    }

    func testDragScrollHonorsCustomButtonInModeArray() {
        // モード固有配列に置いた右ボタン割当は成立する(旧 dragScrollDic 互換)
        var config = BindingConfiguration.builtInDefaults
        config.mouseMode2.append(MouseBinding(
            legacyActionNumber: 41, button: 1, modifiers: LegacyModifier.drag,
            value: nil, switchAction: false))
        XCTAssertNotNil(config.resolveDragScroll(
            button: 1, modifiers: LegacyModifier.drag, fitMode: 1))
    }

    // MARK: - 旧 defaults 形式の読み込み(仕様書 §5.1)

    func testLegacyKeyArrayDecoding() {
        let legacy: [[String: Any]] = [
            ["action": 0, "key": "z", "keyname": "z", "modifier": 0, "switchAction": true],
            ["action": 13, "key": "\t", "keyname": "tab", "modifier": 0, "value": 5],
            ["action": 0, "key": "P", "keyname": "Play", "modifier": 100],  // Apple Remote 残滓
        ]
        let decoded = BindingConfiguration.keyBindings(fromLegacyArray: legacy)
        XCTAssertEqual(decoded.count, 2)  // Remote エントリは読み飛ばす(設計書 §13.1)
        XCTAssertTrue(decoded[0].switchAction)
        XCTAssertEqual(decoded[1].value, 5)
        XCTAssertFalse(decoded[1].switchAction)  // キー欠落=オフ(仕様書 §5.1)
    }

    func testLegacyMouseNumber28MapsToActualBehavior() {
        // 旧 28 はラベル left・実挙動 R。実挙動を正とする(仕様書 §13.3)
        XCTAssertEqual(ReaderAction.fromLegacyMouseNumber(28), .showInFinderRight)
        XCTAssertEqual(ReaderAction.fromLegacyMouseNumber(29), .showInFinderLeft)
    }

    func testMouseSwitchPairsSwapFolderMoves() {
        XCTAssertEqual(ReaderAction.switchedLegacyMouseNumber(14), 15)
        XCTAssertEqual(ReaderAction.switchedLegacyMouseNumber(44), 45)
        // ゴミ箱・Finder・原寸は入替対象外(仕様書 §5.4)
        XCTAssertEqual(ReaderAction.switchedLegacyMouseNumber(52), 52)
        XCTAssertEqual(ReaderAction.switchedLegacyMouseNumber(28), 28)
    }

    func testAllLegacyKeyNumbersMapped() {
        for number in 0...55 {
            XCTAssertNotNil(ReaderAction.fromLegacyKeyNumber(number), "key action \(number)")
        }
        XCTAssertNil(ReaderAction.fromLegacyKeyNumber(56))
    }

    func testEPUBGoBackBindingRoundTripsAndResolves() {
        // cooViewer-oxr.31・設計書 §2.4: 新番号 54 は旧配列形式でも欠落せず解決する。
        let original = KeyBinding(
            legacyActionNumber: 54, key: "b", modifiers: LegacyModifier.option,
            value: nil, switchAction: false)
        let decoded = BindingConfiguration.keyBindings(
            fromLegacyArray: BindingConfiguration.legacyArray(from: [original]))
        let configuration = BindingConfiguration(
            keyNormal: decoded, keyMode2: [], keyMode3: [],
            mouseNormal: [], mouseMode2: [], mouseMode3: [])

        XCTAssertEqual(decoded, [original])
        XCTAssertEqual(configuration.resolveKey(
            character: "b", modifiers: LegacyModifier.option,
            fitMode: 0, readsFromLeft: false)?.action, .epubGoBack)
    }

    func testEPUBGoBackHasNoDefaultBinding() {
        let allDefaults = bindings.keyNormal + bindings.keyMode2 + bindings.keyMode3
        XCTAssertFalse(allDefaults.contains { $0.action == .epubGoBack })
    }

    func testDefaultFKeyTogglesInterpolation() {
        let binding = bindings.resolveKey(character: "f", modifiers: 0,
                                          fitMode: 0, readsFromLeft: false)
        XCTAssertEqual(binding?.action, .toggleInterpolation)
    }

    // MARK: - 網かけの表示の切替(55)と既定 h(設計書 §2.4)

    /// 既定の keyNormal に素の h → 55 があり、綴じ方向によらず切替に解決する
    func testDefaultHKeyTogglesHalftoneDisplay() {
        XCTAssertEqual(bindings.keyNormal.filter { $0.legacyActionNumber == 55 },
                       [KeyBinding(legacyActionNumber: 55, key: "h", modifiers: 0,
                                   value: nil, switchAction: false)])
        for readsFromLeft in [false, true] {
            XCTAssertEqual(bindings.resolveKey(character: "h", modifiers: 0, fitMode: 0,
                                               readsFromLeft: readsFromLeft)?.action,
                           .toggleHalftoneDisplay)
        }
        // 既定の割当で素の h を使うのは 55 だけ
        let allDefaults = bindings.keyNormal + bindings.keyMode2 + bindings.keyMode3
        XCTAssertEqual(allDefaults.filter { $0.key == "h" && $0.modifiers == 0 }.count, 1)
        XCTAssertNotEqual(ActionNames.keyActionName(55), "#55")
    }

    private func withSavedKeyArray(_ array: [[String: Any]], edited: Bool = false,
                                   _ body: (UserDefaults) -> Void) {
        let suiteName = "test.cooViewer.halftoneKey.\(UUID().uuidString)"
        let suite = UserDefaults(suiteName: suiteName)!
        defer { suite.removePersistentDomain(forName: suiteName) }
        suite.set(array, forKey: "KeyArray")
        if edited { suite.set(true, forKey: "KeyArrayUserEdited") }
        body(suite)
    }

    /// 未編集の保存済み配列で、素の h が未使用かつ 55 が未割当なら、メモリ内だけで h → 55 を補う
    func testStoredKeyArrayGainsHalftoneToggleOnlyInMemory() {
        withSavedKeyArray([["action": 0, "key": "z", "keyname": "z", "modifier": 0]]) { suite in
            let saved = suite.dictionaryRepresentation() as NSDictionary
            let loaded = BindingConfiguration.load(from: suite)
            XCTAssertEqual(loaded.keyNormal.filter { $0.legacyActionNumber == 55 },
                           [KeyBinding(legacyActionNumber: 55, key: "h", modifiers: 0,
                                       value: nil, switchAction: false)])
            XCTAssertEqual(loaded.resolveKey(character: "h", modifiers: 0, fitMode: 0,
                                            readsFromLeft: false)?.action, .toggleHalftoneDisplay)
            XCTAssertEqual(suite.dictionaryRepresentation() as NSDictionary, saved, "書き戻さない")
            // モード別の配列へは補わない
            XCTAssertFalse(loaded.keyMode2.contains { $0.legacyActionNumber == 55 })
            XCTAssertFalse(loaded.keyMode3.contains { $0.legacyActionNumber == 55 })
        }
    }

    /// 素の h を別の操作に使っているときは補わない(利用者の割当を優先する)
    func testHalftoneToggleIsNotInjectedWhenPlainHIsUsed() {
        withSavedKeyArray([["action": 18, "key": "h", "keyname": "h", "modifier": 0]]) { suite in
            let loaded = BindingConfiguration.load(from: suite)
            XCTAssertFalse(loaded.keyNormal.contains { $0.legacyActionNumber == 55 })
            XCTAssertEqual(loaded.resolveKey(character: "h", modifiers: 0, fitMode: 0,
                                            readsFromLeft: false)?.action, .showThumbnail)
        }
        // 修飾付きの h(Shift+H)は素の h ではないので補う
        withSavedKeyArray([["action": 18, "key": "H", "keyname": "H",
                            "modifier": LegacyModifier.shift]]) { suite in
            let loaded = BindingConfiguration.load(from: suite)
            XCTAssertTrue(loaded.keyNormal.contains { $0.legacyActionNumber == 55 && $0.key == "h" })
        }
    }

    /// 55 が既に別のキーに割り当てられているときは補わない
    func testHalftoneToggleIsNotInjectedWhenActionIsAlreadyBound() {
        withSavedKeyArray([["action": 55, "key": "j", "keyname": "j", "modifier": 0]]) { suite in
            let loaded = BindingConfiguration.load(from: suite)
            XCTAssertEqual(loaded.keyNormal.filter { $0.legacyActionNumber == 55 }.map(\.key), ["j"])
            XCTAssertNil(loaded.resolveKey(character: "h", modifiers: 0, fitMode: 0,
                                          readsFromLeft: false))
        }
    }

    /// 2.0 の UI で保存した配列(KeyArrayUserEdited)には補わない(削除が定着するように)
    func testHalftoneToggleIsNotInjectedAfterUserEdit() {
        withSavedKeyArray([["action": 0, "key": "z", "keyname": "z", "modifier": 0]],
                          edited: true) { suite in
            let loaded = BindingConfiguration.load(from: suite)
            XCTAssertFalse(loaded.keyNormal.contains { $0.legacyActionNumber == 55 })
        }
    }

    func testAllLegacyMouseNumbersMapped() {
        for number in 0...64 {
            XCTAssertNotNil(ReaderAction.fromLegacyMouseNumber(number), "mouse action \(number)")
        }
        XCTAssertNil(ReaderAction.fromLegacyMouseNumber(65))
    }
}

extension BindingTests {
    private var shiftBookBindings: [KeyBinding] {
        [
            KeyBinding(legacyActionNumber: 8, key: "C", modifiers: LegacyModifier.shift,
                       value: nil, switchAction: false),
            KeyBinding(legacyActionNumber: 8, key: Character(UnicodeScalar(NSDownArrowFunctionKey)!),
                       modifiers: LegacyModifier.shift, value: nil, switchAction: false),
            KeyBinding(legacyActionNumber: 9, key: "D", modifiers: LegacyModifier.shift,
                       value: nil, switchAction: false),
            KeyBinding(legacyActionNumber: 9, key: Character(UnicodeScalar(NSUpArrowFunctionKey)!),
                       modifiers: LegacyModifier.shift, value: nil, switchAction: false),
        ]
    }

    private var subFolderBindings: [KeyBinding] {
        [
            KeyBinding(legacyActionNumber: 35, key: "C",
                       modifiers: LegacyModifier.shift + LegacyModifier.control,
                       value: nil, switchAction: false),
            KeyBinding(legacyActionNumber: 35, key: Character(UnicodeScalar(NSDownArrowFunctionKey)!),
                       modifiers: LegacyModifier.option + LegacyModifier.shift,
                       value: nil, switchAction: false),
            KeyBinding(legacyActionNumber: 36, key: "D",
                       modifiers: LegacyModifier.shift + LegacyModifier.control,
                       value: nil, switchAction: false),
            KeyBinding(legacyActionNumber: 36, key: Character(UnicodeScalar(NSUpArrowFunctionKey)!),
                       modifiers: LegacyModifier.option + LegacyModifier.shift,
                       value: nil, switchAction: false),
        ]
    }

    private var legacyBookKeyArray: [[String: Any]] {
        [
            ["action": 8, "key": "c", "modifier": LegacyModifier.control],
            ["action": 8, "key": String(UnicodeScalar(NSDownArrowFunctionKey)!),
             "modifier": LegacyModifier.control],
            ["action": 9, "key": "d", "modifier": LegacyModifier.control],
            ["action": 9, "key": String(UnicodeScalar(NSUpArrowFunctionKey)!),
             "modifier": LegacyModifier.control],
            ["action": 35, "key": "C", "modifier": LegacyModifier.shift + LegacyModifier.control],
            ["action": 35, "key": String(UnicodeScalar(NSDownArrowFunctionKey)!),
             "modifier": LegacyModifier.shift + LegacyModifier.control],
            ["action": 36, "key": "D", "modifier": LegacyModifier.shift + LegacyModifier.control],
            ["action": 36, "key": String(UnicodeScalar(NSUpArrowFunctionKey)!),
             "modifier": LegacyModifier.shift + LegacyModifier.control],
        ]
    }

    private func withLegacyBookDefaults(_ body: (UserDefaults) -> Void) {
        let suiteName = "test.cooViewer.bookKeys.\(UUID().uuidString)"
        let suite = UserDefaults(suiteName: suiteName)!
        defer { suite.removePersistentDomain(forName: suiteName) }
        suite.set(legacyBookKeyArray, forKey: "KeyArray")
        body(suite)
    }

    /// Mission Control と衝突しない新既定を固定する(仕様書 §5.7.1 → 設計書 §2.4)。
    func testBookNavigationDefaultsUseShift() {
        XCTAssertEqual(bindings.keyNormal.filter {
            $0.legacyActionNumber == 8 || $0.legacyActionNumber == 9
        }, shiftBookBindings)
        for readsFromLeft in [false, true] {
            for expected in shiftBookBindings {
                XCTAssertEqual(bindings.resolveKey(
                    character: expected.key, modifiers: expected.modifiers,
                    fitMode: 0, readsFromLeft: readsFromLeft), expected)
            }
        }
    }

    /// 低速の Mission Control を避け、文字キーの既定を維持する(設計書 §2.4)。
    func testSubFolderDefaultsUseOptionShiftArrowsAndKeepControlShiftLetters() {
        XCTAssertEqual(bindings.keyNormal.filter {
            $0.legacyActionNumber == 35 || $0.legacyActionNumber == 36
        }, subFolderBindings)
        for readsFromLeft in [false, true] {
            for expected in subFolderBindings {
                XCTAssertEqual(bindings.resolveKey(
                    character: expected.key, modifiers: expected.modifiers,
                    fitMode: 0, readsFromLeft: readsFromLeft), expected)
            }
        }
    }

    /// Option+Shift でも矢印文字は変わらず、numericPad は符号から除く(仕様書 §5.2)。
    /// OS へ送信しない CGEvent から、実入力と同じ NSEvent 表現を確認する(設計書 §2.4)。
    func testOptionShiftArrowEventEncodingMatchesSubFolderDefaults() throws {
        for (keyCode, functionKey, action) in [
            (CGKeyCode(125), NSDownArrowFunctionKey, ReaderAction.nextSubFolder),
            (CGKeyCode(126), NSUpArrowFunctionKey, ReaderAction.previousSubFolder),
        ] {
            for extraFlags in [CGEventFlags(), [.maskNumericPad, .maskSecondaryFn]] {
                let cgEvent = try XCTUnwrap(CGEvent(
                    keyboardEventSource: nil, virtualKey: keyCode, keyDown: true))
                cgEvent.flags = CGEventFlags([.maskAlternate, .maskShift]).union(extraFlags)
                let event = try XCTUnwrap(NSEvent(cgEvent: cgEvent))
                let arrow = Character(UnicodeScalar(functionKey)!)
                XCTAssertEqual(event.charactersIgnoringModifiers, String(arrow))
                let modifiers = LegacyModifier.encode(keyEvent: event)
                XCTAssertEqual(modifiers, LegacyModifier.option + LegacyModifier.shift)
                let character = try XCTUnwrap(event.charactersIgnoringModifiers?.first)
                for fitMode in [0, 1, 2, 3] {
                    for readsFromLeft in [false, true] {
                        XCTAssertEqual(bindings.resolveKey(
                            character: character, modifiers: modifiers,
                            fitMode: fitMode, readsFromLeft: readsFromLeft)?.action, action)
                    }
                }
            }
        }
    }

    /// 1.x との共有領域を変えずに旧 Control 行と新既定を両立する(設計書 §2.4)。
    func testStoredLegacyBookKeysGainShiftBindingsOnlyInMemory() {
        withLegacyBookDefaults { suite in
            XCTAssertNil(suite.object(forKey: "KeyArrayUserEdited"))
            let saved = suite.dictionaryRepresentation() as NSDictionary
            let oldBindings = BindingConfiguration.keyBindings(fromLegacyArray: legacyBookKeyArray)
            let loaded = BindingConfiguration.load(from: suite)

            XCTAssertEqual(Array(loaded.keyNormal.prefix(oldBindings.count)), oldBindings)
            for expected in shiftBookBindings + subFolderBindings {
                XCTAssertEqual(loaded.keyNormal.filter { $0 == expected }.count, 1)
            }
            XCTAssertEqual(BindingConfiguration.load(from: suite).keyNormal, loaded.keyNormal)
            XCTAssertEqual(suite.dictionaryRepresentation() as NSDictionary, saved)
        }
    }

    func testEditedLegacyBookKeysDoNotGainShiftBindings() {
        withLegacyBookDefaults { suite in
            suite.set(true, forKey: "KeyArrayUserEdited")
            XCTAssertEqual(BindingConfiguration.load(from: suite).keyNormal,
                           BindingConfiguration.keyBindings(fromLegacyArray: legacyBookKeyArray))
        }
    }

    func testBookKeyMigrationPreservesOccupiedShiftDownAndAddsOtherCombinations() {
        withLegacyBookDefaults { suite in
            let down = Character(UnicodeScalar(NSDownArrowFunctionKey)!)
            let custom = KeyBinding(legacyActionNumber: 0, key: down,
                                    modifiers: LegacyModifier.shift, value: nil, switchAction: false)
            suite.set(legacyBookKeyArray + BindingConfiguration.legacyArray(from: [custom]),
                      forKey: "KeyArray")
            let loaded = BindingConfiguration.load(from: suite)

            XCTAssertEqual(loaded.keyNormal.filter {
                $0.key == down && $0.modifiers == LegacyModifier.shift
            }, [custom])
            for expected in shiftBookBindings {
                XCTAssertEqual(loaded.keyNormal.contains(expected), expected.key != down)
            }
            XCTAssertEqual(loaded.resolveKey(character: down, modifiers: LegacyModifier.shift,
                                            fitMode: 0, readsFromLeft: false)?.action, .nextPage)
        }
    }

    func testSubFolderKeyMigrationPreservesEachOccupiedOptionShiftArrow() {
        let optionShift = LegacyModifier.option + LegacyModifier.shift
        let arrows = subFolderBindings.filter { $0.modifiers == optionShift }
        for occupied in arrows {
            withLegacyBookDefaults { suite in
                let custom = KeyBinding(legacyActionNumber: 0, key: occupied.key,
                                        modifiers: optionShift, value: nil, switchAction: false)
                suite.set(legacyBookKeyArray + BindingConfiguration.legacyArray(from: [custom]),
                          forKey: "KeyArray")
                let loaded = BindingConfiguration.load(from: suite)

                XCTAssertEqual(loaded.keyNormal.filter {
                    $0.key == occupied.key && $0.modifiers == optionShift
                }, [custom])
                for expected in arrows {
                    XCTAssertEqual(loaded.keyNormal.contains(expected), expected.key != occupied.key)
                }
                for fitMode in [0, 1, 2, 3] {
                    XCTAssertEqual(loaded.resolveKey(
                        character: occupied.key, modifiers: optionShift,
                        fitMode: fitMode, readsFromLeft: false)?.action, .nextPage)
                }
            }
        }
    }

    func testBookKeyMigrationDoesNotInjectIntoModeArrays() {
        withLegacyBookDefaults { suite in
            suite.set(legacyBookKeyArray, forKey: "KeyArrayMode2")
            suite.set(legacyBookKeyArray, forKey: "KeyArrayMode3")
            let loaded = BindingConfiguration.load(from: suite)
            let oldBindings = BindingConfiguration.keyBindings(fromLegacyArray: legacyBookKeyArray)
            XCTAssertEqual(loaded.keyMode2, oldBindings)
            XCTAssertEqual(loaded.keyMode3, oldBindings)
        }
    }

    /// 素の矢印のスクロールと Shift の本移動は修飾の完全一致で両立する(設計書 §2.4)。
    func testShiftBookArrowsFallBackPastScrollingInMode2AndMode3() {
        withLegacyBookDefaults { suite in
            for configuration in [bindings, BindingConfiguration.load(from: suite)] {
                for fitMode in [1, 2, 3] {
                    for readsFromLeft in [false, true] {
                        for (code, bookAction, scrollAction, subFolderAction) in [
                            (NSUpArrowFunctionKey, ReaderAction.previousBook,
                             ReaderAction.scrollUp, ReaderAction.previousSubFolder),
                            (NSDownArrowFunctionKey, ReaderAction.nextBook,
                             ReaderAction.scrollDown, ReaderAction.nextSubFolder),
                        ] {
                            let arrow = Character(UnicodeScalar(code)!)
                            XCTAssertEqual(configuration.resolveKey(
                                character: arrow, modifiers: LegacyModifier.shift,
                                fitMode: fitMode, readsFromLeft: readsFromLeft)?.action, bookAction)
                            let scroll = configuration.resolveKey(
                                character: arrow, modifiers: 0,
                                fitMode: fitMode, readsFromLeft: readsFromLeft)
                            XCTAssertEqual(scroll?.action, scrollAction)
                            XCTAssertEqual(scroll?.value, 20)
                            XCTAssertEqual(configuration.resolveKey(
                                character: arrow,
                                modifiers: LegacyModifier.option + LegacyModifier.shift,
                                fitMode: fitMode, readsFromLeft: readsFromLeft)?.action, subFolderAction)
                        }
                    }
                }
            }
        }
    }

    func testStoredKeyArrayGainsInterpolationToggleMigration() {
        let suite = UserDefaults(suiteName: "test.cooViewer.bindings")!
        suite.removePersistentDomain(forName: "test.cooViewer.bindings")
        suite.set([["action": 0, "key": "z", "keyname": "z", "modifier": 0]],
                  forKey: "KeyArray")
        let loaded = BindingConfiguration.load(from: suite)
        XCTAssertTrue(loaded.keyNormal.contains {
            $0.key == "f" && $0.legacyActionNumber == 53
        })
        // f を別用途に使っている場合は追記しない
        suite.set([["action": 0, "key": "f", "keyname": "f", "modifier": 0]],
                  forKey: "KeyArray")
        let custom = BindingConfiguration.load(from: suite)
        XCTAssertFalse(custom.keyNormal.contains { $0.legacyActionNumber == 53 })
        suite.removePersistentDomain(forName: "test.cooViewer.bindings")
    }

    func testSideButtonDefaultsAreLogicalBackForward() {
        // button 3=戻る(前の本)/4=進む(次の本)。switchAction なしなので
        // 左綴じでも反転しない(ブラウザ同様の論理ナビゲーション。設計書 §2.4)
        for readsFromLeft in [false, true] {
            XCTAssertEqual(bindings.resolveMouse(button: 3, modifiers: 0, fitMode: 0,
                                                 readsFromLeft: readsFromLeft)?.action,
                           .previousBook)
            XCTAssertEqual(bindings.resolveMouse(button: 4, modifiers: 0, fitMode: 0,
                                                 readsFromLeft: readsFromLeft)?.action,
                           .nextBook)
        }
    }

    func testStoredMouseArrayGainsSideButtonInjection() {
        let suite = UserDefaults(suiteName: "test.cooViewer.mouse")!
        suite.removePersistentDomain(forName: "test.cooViewer.mouse")
        suite.set([["action": 0, "button": 0, "modifier": 0]], forKey: "MouseArray")
        let loaded = BindingConfiguration.load(from: suite)
        XCTAssertTrue(loaded.mouseNormal.contains {
            $0.button == 3 && $0.legacyActionNumber == 15
        })
        XCTAssertTrue(loaded.mouseNormal.contains {
            $0.button == 4 && $0.legacyActionNumber == 14
        })
        // button 3 を別用途に使っている場合はそのボタンへは注入しない
        suite.set([["action": 43, "button": 3, "modifier": 0]], forKey: "MouseArray")
        let custom = BindingConfiguration.load(from: suite)
        XCTAssertFalse(custom.mouseNormal.contains {
            $0.button == 3 && $0.legacyActionNumber == 15
        })
        XCTAssertTrue(custom.mouseNormal.contains {
            $0.button == 4 && $0.legacyActionNumber == 14
        })
        suite.removePersistentDomain(forName: "test.cooViewer.mouse")
    }

    func testKeyInjectionStopsAfterUserEdit() {
        // 設定 UI で KeyArray を保存したら以後 f 注入をしない = 削除が定着する
        let suite = UserDefaults(suiteName: "test.cooViewer.keys.edited")!
        suite.removePersistentDomain(forName: "test.cooViewer.keys.edited")
        BindingConfiguration.saveKeyBindings(
            [KeyBinding(legacyActionNumber: 0, key: "z", modifiers: 0,
                        value: nil, switchAction: false)],
            arrayName: "KeyArray", to: suite)
        XCTAssertTrue(suite.bool(forKey: "KeyArrayUserEdited"))
        let loaded = BindingConfiguration.load(from: suite)
        XCTAssertFalse(loaded.keyNormal.contains { $0.legacyActionNumber == 53 })
        // Mode2/3 の保存ではフラグを立てない
        suite.removeObject(forKey: "KeyArrayUserEdited")
        BindingConfiguration.saveKeyBindings([], arrayName: "KeyArrayMode2", to: suite)
        XCTAssertFalse(suite.bool(forKey: "KeyArrayUserEdited"))
        suite.removePersistentDomain(forName: "test.cooViewer.keys.edited")
    }

    func testSideButtonInjectionStopsAfterUserEdit() {
        // 設定 UI で MouseArray を保存したら以後注入しない = 削除が定着する
        let suite = UserDefaults(suiteName: "test.cooViewer.mouse.edited")!
        suite.removePersistentDomain(forName: "test.cooViewer.mouse.edited")
        BindingConfiguration.saveMouseBindings(
            [MouseBinding(legacyActionNumber: 0, button: 0, modifiers: 0,
                          value: nil, switchAction: false)],
            arrayName: "MouseArray", to: suite)
        XCTAssertTrue(suite.bool(forKey: "MouseArrayUserEdited"))
        let loaded = BindingConfiguration.load(from: suite)
        XCTAssertFalse(loaded.mouseNormal.contains { $0.button == 3 || $0.button == 4 })
        // Mode2/3 の保存ではフラグを立てない(mode0 の注入と無関係)
        suite.removeObject(forKey: "MouseArrayUserEdited")
        BindingConfiguration.saveMouseBindings([], arrayName: "MouseArrayMode2", to: suite)
        XCTAssertFalse(suite.bool(forKey: "MouseArrayUserEdited"))
        suite.removePersistentDomain(forName: "test.cooViewer.mouse.edited")
    }

    // MARK: - 全割当削除の定着(監査 #8: 明示的な空配列は既定を復活させない)

    func testEmptyMouseArrayHonoredAfterUserEdit() {
        // UI でマウス割当を全削除(空を保存)したら、再起動でも既定が復活しない
        let suite = UserDefaults(suiteName: "test.cooViewer.mouse.empty")!
        suite.removePersistentDomain(forName: "test.cooViewer.mouse.empty")
        BindingConfiguration.saveMouseBindings([], arrayName: "MouseArray", to: suite)
        XCTAssertTrue(suite.bool(forKey: "MouseArrayUserEdited"))
        let loaded = BindingConfiguration.load(from: suite)
        XCTAssertTrue(loaded.mouseNormal.isEmpty,
                      "明示的に空保存した配列は既定へ戻してはならない")
        suite.removePersistentDomain(forName: "test.cooViewer.mouse.empty")
    }

    func testAbsentMouseArrayFallsBackToDefaults() {
        // 未設定(キー自体が無い)は従来どおり既定へ
        let suite = UserDefaults(suiteName: "test.cooViewer.mouse.absent")!
        suite.removePersistentDomain(forName: "test.cooViewer.mouse.absent")
        let loaded = BindingConfiguration.load(from: suite)
        XCTAssertFalse(loaded.mouseNormal.isEmpty)
        suite.removePersistentDomain(forName: "test.cooViewer.mouse.absent")
    }

    func testCorruptMouseArrayFallsBackToDefaults() {
        // 非空だが全行が不正(action/button 欠落)= 壊れたデータは既定へ戻す
        let suite = UserDefaults(suiteName: "test.cooViewer.mouse.corrupt")!
        suite.removePersistentDomain(forName: "test.cooViewer.mouse.corrupt")
        suite.set([["nonsense": 1]], forKey: "MouseArray")
        let loaded = BindingConfiguration.load(from: suite)
        XCTAssertFalse(loaded.mouseNormal.isEmpty)
        suite.removePersistentDomain(forName: "test.cooViewer.mouse.corrupt")
    }

    func testEmptyKeyArrayHonoredAfterUserEdit() {
        let suite = UserDefaults(suiteName: "test.cooViewer.keys.empty")!
        suite.removePersistentDomain(forName: "test.cooViewer.keys.empty")
        BindingConfiguration.saveKeyBindings([], arrayName: "KeyArray", to: suite)
        XCTAssertTrue(suite.bool(forKey: "KeyArrayUserEdited"))
        let loaded = BindingConfiguration.load(from: suite)
        XCTAssertTrue(loaded.keyNormal.isEmpty,
                      "明示的に空保存したキー配列は既定へ戻してはならない")
        suite.removePersistentDomain(forName: "test.cooViewer.keys.empty")
    }

    func testDragFallbackDiscardsModifiers() {
        // フォールバック段は修飾キーを捨てた素の 100 固定(仕様書 §5.3、
        // Controller_input.m:1012-1026)。shift 付きドラッグでも (button,100)
        // の割当が効き、(button,101) の割当はジェスチャとして発火しない
        var config = BindingConfiguration.builtInDefaults
        config.mouseNormal.append(MouseBinding(
            legacyActionNumber: 6, button: 2, modifiers: LegacyModifier.drag,
            value: nil, switchAction: false))
        config.mouseNormal.append(MouseBinding(
            legacyActionNumber: 14, button: 5,
            modifiers: LegacyModifier.drag + LegacyModifier.shift,
            value: nil, switchAction: false))
        XCTAssertEqual(config.resolveDrag(
            button: 2, baseModifiers: LegacyModifier.shift,
            directionModifier: LegacyModifier.dragUp,
            fitMode: 0, readsFromLeft: false)?.action, .nextPage)
        XCTAssertNil(config.resolveDrag(
            button: 5, baseModifiers: LegacyModifier.shift,
            directionModifier: LegacyModifier.dragUp,
            fitMode: 0, readsFromLeft: false))
    }

    func testLegacyArrayRoundTrip() {
        // 編集 UI の保存形式(旧互換)を読み戻して同一になること
        let original = [
            KeyBinding(legacyActionNumber: 13, key: "\t",
                       modifiers: LegacyModifier.shift, value: 5, switchAction: true),
            KeyBinding(legacyActionNumber: 39, key: "7", modifiers: 0,
                       value: 70, switchAction: false),
        ]
        let encoded = BindingConfiguration.legacyArray(from: original)
        let decoded = BindingConfiguration.keyBindings(fromLegacyArray: encoded)
        XCTAssertEqual(decoded, original)
        XCTAssertEqual(encoded[0]["keyname"] as? String, "shift+tab")
    }

    func testBackTabDisplayName() {
        // 実 1.x データの Shift+Tab は key=0x19(NSBackTabCharacter)で保存される。
        // 表示名 case が無いと生の制御文字が出るため "shift+tab" と表示する(cooViewer-5gv)
        let backTab = Character(UnicodeScalar(0x19)!)
        XCTAssertEqual(ActionNames.keyName(for: backTab), "tab")
        let binding = KeyBinding(legacyActionNumber: 14, key: backTab,
                                 modifiers: LegacyModifier.shift, value: 10, switchAction: false)
        let name = ActionNames.displayName(for: binding)
        XCTAssertEqual(name, "shift+tab")
        // 表示名に不可視制御文字が漏れないこと
        XCTAssertFalse(name.unicodeScalars.contains { $0.value < 0x20 })
    }

    func testMouseLegacyArrayRoundTripKeepsSchema() {
        // マウス編集 UI の保存形式が仕様書 §5.1 のスキーマを厳守すること
        let original = [
            MouseBinding(legacyActionNumber: 6, button: 1,
                         modifiers: LegacyModifier.dragLeft + LegacyModifier.shift,
                         value: nil, switchAction: true),
            MouseBinding(legacyActionNumber: 41, button: 0,
                         modifiers: LegacyModifier.drag, value: nil, switchAction: false),
            MouseBinding(legacyActionNumber: 39, button: VirtualButton.pinchOut,
                         modifiers: 0, value: 50, switchAction: false),
        ]
        let encoded = BindingConfiguration.legacyArray(from: original)
        let decoded = BindingConfiguration.mouseBindings(fromLegacyArray: encoded)
        XCTAssertEqual(decoded, original)
        // switchAction は「オンのときだけキーが存在」(仕様書 §13.2)
        XCTAssertNotNil(encoded[0]["switchAction"])
        XCTAssertNil(encoded[1]["switchAction"])
        // キー配列と違い keyname は書かない・スキーマ外のキーを増やさない(§5.1)
        let allowed: Set<String> = ["action", "button", "modifier", "value", "switchAction"]
        for dict in encoded {
            XCTAssertTrue(Set(dict.keys).isSubset(of: allowed), "\(dict.keys)")
        }
    }

    func testMouseTriggerNames() {
        // 表示名はローカライズされるため、実行言語に依存しない構造を検証する:
        // 修飾キー接頭辞(raw 文字列)の合成と、種別ごとの基本名の区別
        XCTAssertEqual(ActionNames.mouseTriggerName(button: 0, modifiers: 0),
                       ActionNames.mouseTriggerBaseName(button: 0, kindModifier: 0))
        let shifted = ActionNames.mouseTriggerName(
            button: 1, modifiers: LegacyModifier.dragLeft + LegacyModifier.shift)
        XCTAssertEqual(shifted, "shift+" + ActionNames.mouseTriggerBaseName(
            button: 1, kindModifier: LegacyModifier.dragLeft))
        // クリック/方向不問ドラッグ/方向別ドラッグ/仮想ボタンは互いに別表記
        let names = [
            ActionNames.mouseTriggerBaseName(button: 0, kindModifier: 0),
            ActionNames.mouseTriggerBaseName(button: 0, kindModifier: LegacyModifier.drag),
            ActionNames.mouseTriggerBaseName(button: 0,
                                             kindModifier: LegacyModifier.dragLeft),
            ActionNames.mouseTriggerBaseName(button: VirtualButton.swipeUp,
                                             kindModifier: 0),
        ]
        XCTAssertEqual(Set(names).count, names.count, "\(names)")
    }

    func testMouseSwitchActionEligibility() {
        // 旧設定シートの可否リスト(仕様書 §5.4 / PreferenceController.m:2182-2196)
        for number in [6, 15, 19, 20, 33, 34, 44, 45] {
            XCTAssertTrue(ActionNames.mouseSwitchActionEligible.contains(number))
        }
        for number in [0, 5, 16, 41, 59] {
            XCTAssertFalse(ActionNames.mouseSwitchActionEligible.contains(number))
        }
    }
}

/// レビュー修正の回帰: 旧データの switchAction=0 は偽として読む
final class LegacyFlagParsingTests: XCTestCase {
    func testExplicitZeroSwitchActionIsFalse() {
        let bindings = BindingConfiguration.keyBindings(fromLegacyArray: [
            ["action": 0, "key": "j", "switchAction": 1],
            ["action": 1, "key": "k", "switchAction": 0],
            ["action": 2, "key": "l"],
        ])
        XCTAssertEqual(bindings.map(\.switchAction), [true, false, false])
    }
}
