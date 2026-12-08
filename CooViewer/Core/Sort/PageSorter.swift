import Foundation

enum PageSorter {
    /// 日付が同じページ・日付のないページは Finder 互換の自然な名前順に並べる。
    /// シャッフルは旧実装の「非決定的比較器によるソート」を廃し
    /// Fisher-Yates で行う(設計書 §2.4)。
    static func sorted(
        _ entries: [PageEntry],
        mode: SortMode,
        using generator: inout some RandomNumberGenerator
    ) -> [PageEntry] {
        func byName(_ lhs: PageEntry, _ rhs: PageEntry) -> Bool {
            lhs.pathInBook.localizedStandardCompare(rhs.pathInBook) == .orderedAscending
        }
        func byDate(_ key: (PageEntry) -> Date?) -> [PageEntry] {
            entries.sorted { lhs, rhs in
                switch (key(lhs), key(rhs)) {
                case let (a?, b?) where a != b: return a < b
                case (_?, nil): return true
                case (nil, _?): return false
                default: return byName(lhs, rhs)
                }
            }
        }
        switch mode {
        case .literalName: return entries.sorted { $0.pathInBook < $1.pathInBook }
        case .name: return entries.sorted(by: byName)
        case .creationDate: return byDate { $0.creationDate }
        case .modificationDate: return byDate { $0.modificationDate }
        case .shuffle:
            var sorted = entries.sorted(by: byName)
            sorted.shuffle(using: &generator)
            return sorted
        }
    }

    static func sorted(_ entries: [PageEntry], mode: SortMode) -> [PageEntry] {
        var generator = SystemRandomNumberGenerator()
        return sorted(entries, mode: mode, using: &generator)
    }
}

/// 並べ替えの実行者。Book はメインアクター外でこれを呼ぶ。テストは遅延する
/// 偽物へ差し替え、古い完了結果が捨てられることを検証する(設計書 §7.3)
protocol PageSorting: Sendable {
    func sorted(_ entries: [PageEntry], mode: SortMode) -> [PageEntry]
}

struct StandardPageSorter: PageSorting {
    func sorted(_ entries: [PageEntry], mode: SortMode) -> [PageEntry] {
        PageSorter.sorted(entries, mode: mode)
    }
}
