import XCTest

@testable import cooViewer

/// 自動隠しタイマー(仕様書 §3.3 カーソル・§3.4 ページ番号/ページバー)の発火の扱い。
/// 実時間を待たず、Timer.fire() と古い発火の再送で順序を決定的に作る
@MainActor
final class AutoHideTimerTests: XCTestCase {
    /// 発火はその場で処理し、MainActor へのホップ待ちの間にマウス移動が割り込む窓を作らない
    func testFireRunsActionImmediately() throws {
        var fired = 0
        let hide = AutoHideTimer(interval: 60) { fired += 1 }
        defer { hide.cancel() }
        hide.restart()
        let timer = try XCTUnwrap(hide.timer)

        timer.fire()

        XCTAssertEqual(fired, 1, "発火の処理を後のタスクへ回さない")
        XCTAssertNil(hide.timer)
    }

    /// 発火直後のマウス移動で作った新しいタイマーを、古い発火が外さない
    /// (外すと新しいタイマーが孤児になり、移動中にも隠れる)
    func testStaleFireKeepsTimerCreatedByLaterMove() async throws {
        var fired = 0
        let hide = AutoHideTimer(interval: 60) { fired += 1 }
        defer { hide.cancel() }
        hide.restart()
        let first = try XCTUnwrap(hide.timer)
        first.fire()
        hide.restart()  // 発火と同じ run loop の周回で届いたマウス移動
        let second = try XCTUnwrap(hide.timer)
        XCTAssertFalse(second === first)

        hide.handleFire(of: ObjectIdentifier(first))  // 古い発火が遅れて届く
        for _ in 0..<5 { await Task.yield() }

        XCTAssertEqual(fired, 1, "移動の後で隠さない")
        XCTAssertTrue(hide.timer === second, "新しいタイマーを保持し続ける")
        XCTAssertTrue(second.isValid)
    }

    /// 生きているタイマーは作り直さず発火時刻だけを延ばす
    func testRestartExtendsLiveTimer() throws {
        let hide = AutoHideTimer(interval: 60) {}
        defer { hide.cancel() }
        hide.restart()
        let timer = try XCTUnwrap(hide.timer)
        let firstFireDate = timer.fireDate
        Thread.sleep(forTimeInterval: 0.01)

        hide.restart()

        XCTAssertTrue(hide.timer === timer)
        XCTAssertGreaterThan(timer.fireDate, firstFireDate)
    }

    func testCancelStopsTheTimer() throws {
        var fired = 0
        let hide = AutoHideTimer(interval: 60) { fired += 1 }
        hide.restart()
        let timer = try XCTUnwrap(hide.timer)

        hide.cancel()
        timer.fire()

        XCTAssertNil(hide.timer)
        XCTAssertFalse(timer.isValid)
        XCTAssertEqual(fired, 0)
    }
}
