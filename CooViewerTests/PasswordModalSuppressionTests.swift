import Foundation
import XCTest
@testable import cooViewer

/// 無人実行ではパスワードのモーダルを出さない(cooViewer-p2r1)。
final class PasswordModalSuppressionTests: XCTestCase {
    /// --snapshot 実行は XCTest と同じくキャンセル扱いにし、ヘッダ暗号化書庫で入力待ちのまま止まらない。
    func testSnapshotRunSuppressesPasswordModal() {
        XCTAssertTrue(ReaderWindowController.suppressesPasswordModal(
            environment: [:], isXCTest: false, isSnapshot: true))
    }

    func testHookAndXCTestSuppressAndInteractiveRunPrompts() {
        XCTAssertTrue(ReaderWindowController.suppressesPasswordModal(
            environment: ["COOVIEWER_UI_TEST_CANCEL_PASSWORD": "1"], isXCTest: false, isSnapshot: false))
        XCTAssertTrue(ReaderWindowController.suppressesPasswordModal(
            environment: [:], isXCTest: true, isSnapshot: false))
        XCTAssertFalse(ReaderWindowController.suppressesPasswordModal(
            environment: [:], isXCTest: false, isSnapshot: false))
    }
}
