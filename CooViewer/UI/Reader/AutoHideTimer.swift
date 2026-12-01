import Foundation

/// マウスが止まってから一定時間後に一度だけ動く自動隠しのタイマー
/// (仕様書 §3.3 フルスクリーンのカーソル・§3.4 ページ番号/ページバー)。
/// マウス移動のたびに作り直さず、生きているタイマーは発火時刻だけを延ばして使い回す。
/// 発火の処理は、いま保持しているタイマー自身の発火に限る: 古い発火が後から作った
/// タイマーの参照を外すと、そのタイマーが孤児のまま残り、移動中にも隠れる連鎖になるため。
/// 発火はメインの run loop 上でそのまま処理し、MainActor へのホップ待ちの間にマウス移動が
/// 割り込む窓を作らない
@MainActor
final class AutoHideTimer {
    private(set) var timer: Timer?
    private let interval: TimeInterval
    private let action: @MainActor () -> Void

    init(interval: TimeInterval, action: @escaping @MainActor () -> Void) {
        self.interval = interval
        self.action = action
    }

    /// マウス移動: 生きているタイマーは発火時刻を延ばし、無ければ作る
    func restart() {
        if let timer, timer.isValid {
            timer.fireDate = Date(timeIntervalSinceNow: interval)
            return
        }
        timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: false) { [weak self] fired in
            // 発火中のタイマーは run loop が保持しているので、保持中のタイマーとの同一性は
            // ObjectIdentifier で比べられる(Timer は Sendable でなく MainActor へ渡せない)
            let firedID = ObjectIdentifier(fired)
            // メインの run loop へ登録したタイマーなので、発火は常にメインスレッド
            MainActor.assumeIsolated { self?.handleFire(of: firedID) }
        }
    }

    func cancel() {
        timer?.invalidate()
        timer = nil
    }

    /// 保持中のタイマーの発火だけを処理する(古い発火は無視する)
    func handleFire(of fired: ObjectIdentifier) {
        guard let timer, ObjectIdentifier(timer) == fired else { return }
        self.timer = nil
        action()
    }
}
