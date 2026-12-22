/// 本の端を超えたときの動作(仕様書 §4.3.4)。rawValue は LoopCheck の保存値で、旧実装の整数値をそのまま使う。
enum LoopPolicy: Int, Sendable, CaseIterable {
    case loopInBook = 0                 // 同じ本の反対の端へ
    case nextBook = 1                   // 隣の本の先頭へ
    case nextBookPreviousFromEnd = 2    // 次は先頭へ、前は末尾から
    case stop = 3                       // 何もしない

    /// 設定画面が書くのは 0〜3 だけ。範囲外の値は旧実装の else と同じく「何もしない」と読む
    init(storedValue: Int) {
        self = LoopPolicy(rawValue: storedValue) ?? .stop
    }

    /// 端を超えたときに呼び出し側がすること。到達方向の記録・合本への復帰・スライドショーの
    /// 停止は表示の状態に依るので、呼び出し側に残す
    enum EdgeAction: Equatable, Sendable {
        case wrap
        case openAdjacent(openLast: Bool)
        case stop
    }

    /// 巻末超え。1 と 2 は同じで、どちらも次の本の先頭へ進む
    var atEnd: EdgeAction {
        switch self {
        case .loopInBook: .wrap
        case .nextBook, .nextBookPreviousFromEnd: .openAdjacent(openLast: false)
        case .stop: .stop
        }
    }

    /// 巻頭超え。1 は前の本の先頭(GoToLastPage の復元が働き得る)、2 は復元を通さず必ず末尾から
    var atStart: EdgeAction {
        switch self {
        case .loopInBook: .wrap
        case .nextBook: .openAdjacent(openLast: false)
        case .nextBookPreviousFromEnd: .openAdjacent(openLast: true)
        case .stop: .stop
        }
    }
}
