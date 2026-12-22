import AppKit
import XCTest
@testable import cooViewer

/// 画像本と EPUB が共用するスワイプ・回転・修飾キーの写像(仕様書 §5.1、§5.2、設計書 §2.4)。
final class MultiTouchGestureMappingTests: XCTestCase {
    func testSwipeUsesTheDominantAxisAndTreatsTiesAsHorizontal() {
        XCTAssertEqual(VirtualButton.swipe(deltaX: 1, deltaY: 0), VirtualButton.swipeLeft)
        XCTAssertEqual(VirtualButton.swipe(deltaX: -1, deltaY: 0), VirtualButton.swipeRight)
        XCTAssertEqual(VirtualButton.swipe(deltaX: 0, deltaY: 1), VirtualButton.swipeUp)
        XCTAssertEqual(VirtualButton.swipe(deltaX: 0, deltaY: -1), VirtualButton.swipeDown)
        XCTAssertEqual(VirtualButton.swipe(deltaX: -0.4, deltaY: 0.5), VirtualButton.swipeUp)
        XCTAssertEqual(VirtualButton.swipe(deltaX: 1, deltaY: -1), VirtualButton.swipeLeft)
    }

    func testRotationReportsTheSumOnlyWhenTheGestureEnds() {
        var gesture = RotationGestureAccumulator()
        XCTAssertEqual(gesture.feed(phase: .began, rotation: 2), .inProgress)
        XCTAssertEqual(gesture.feed(phase: .changed, rotation: 2), .inProgress)
        XCTAssertEqual(gesture.feed(phase: .ended, rotation: 2), .button(VirtualButton.rotateLeft))
        XCTAssertEqual(gesture.feed(phase: .ended, rotation: -6), .button(VirtualButton.rotateRight),
                       "前の回転を持ち越さない")
    }

    func testRotationThresholdIsExclusiveAndStartsOver() {
        var gesture = RotationGestureAccumulator()
        XCTAssertEqual(gesture.feed(phase: .began, rotation: 3), .inProgress)
        XCTAssertEqual(gesture.feed(phase: .ended, rotation: 2), .belowThreshold)
        XCTAssertEqual(gesture.feed(phase: .ended, rotation: 5), .belowThreshold)
        // 終了が届かなかった回転は、次の開始で捨てる。
        XCTAssertEqual(gesture.feed(phase: .changed, rotation: 90), .inProgress)
        XCTAssertEqual(gesture.feed(phase: .began, rotation: 0), .inProgress)
        XCTAssertEqual(gesture.feed(phase: .ended, rotation: 1), .belowThreshold)
    }

    func testModifierEncodingIsTheSameForEventsAndWebClicks() {
        for bits in 0..<8 {
            let (shift, option, control) = (bits & 1 != 0, bits & 2 != 0, bits & 4 != 0)
            var flags: NSEvent.ModifierFlags = [.command, .capsLock]
            if shift { flags.insert(.shift) }
            if option { flags.insert(.option) }
            if control { flags.insert(.control) }
            // 旧符号は Shift=1、Option=2、Control=4 の和で、保存済みの割当と照合される(仕様書 §5.2)。
            XCTAssertEqual(LegacyModifier.encode(shift: shift, option: option, control: control), bits)
            XCTAssertEqual(LegacyModifier.encode(flags: flags), bits)
        }
    }
}
