/// 設定画面の「できること別」表示のうち、キーとマウスに共通する写像(純関数。設計書 §7.6)。
/// 1 つの機能に複数の行を割り当てられるので、行は配列の添字で指す。配列のスキーマと解決順は不変
protocol BindingCatalog {
    associatedtype Row: LegacyBinding
}

extension BindingCatalog {
    /// 指定アクションに割り当てられている行の添字(配列順)
    static func assignmentIndices(for action: Int, in bindings: [Row]) -> [Int] {
        bindings.indices.filter { bindings[$0].legacyActionNumber == action }
    }

    /// 数値をアクション単位で全割当行へ適用する(スキーマは行ごとだが、同じ機能の入力ごとに
    /// 別の量を持たせる意味はないため UI は機能単位)。%ジャンプ 39 だけはキーごとに値が
    /// 異なるので、呼び出し側で除外する
    static func setValue(_ value: Double?, forAction action: Int, in bindings: inout [Row]) {
        for index in bindings.indices
        where bindings[index].legacyActionNumber == action {
            bindings[index].value = value
        }
    }

    /// 機能単位の数値欄の表示。先頭の割当行の値で代表させる
    static func valueText(forAction action: Int, in bindings: [Row]) -> String {
        bindings.first { $0.legacyActionNumber == action }?.valueText ?? ""
    }
}
