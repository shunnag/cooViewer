import Foundation

/// 親フォルダ内の「本」一覧(仕様書 §4.1.4, §4.3.4 の次/前の本の母集団)。
/// 名前順(Finder 互換自然順)、ドット始まりは除外、ディレクトリまたは
/// 対応する本ファイルのみ。列挙は probe に await し、絞り込みと並べ替えは
/// 呼び出し側のタスク(メインアクター外)で行う。
enum SiblingBooks {
    static func scan(parent: URL, probe: any FileSystemProbing) async -> [String] {
        guard let items = try? await probe.directoryItems(at: parent) else { return [] }
        return items
            .filter { !$0.name.hasPrefix(".") }
            .filter { item in
                item.isDirectory || SupportedTypes.isBookFileName(item.name)
            }
            .map(\.name)
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
            .map { parent.appendingPathComponent($0).path }
    }

    /// 現在の本の URL と兄弟一覧から次/前の本のパスを解決する。
    /// 現在の本が削除・改名等で一覧に見つからない場合(失敗画面を含む)も、
    /// 名前順(localizedStandardCompare)の挿入位置から前後の本へ抜けられる(cooViewer-jl8a)。
    static func adjacentTarget(from currentURL: URL, in siblings: [String],
                               forward: Bool) -> String? {
        guard !siblings.isEmpty else { return nil }
        let target: Int
        if let current = siblings.firstIndex(of: currentURL.path) {
            target = (current + (forward ? 1 : -1) + siblings.count) % siblings.count
        } else {
            let currentName = currentURL.lastPathComponent
            let insertion = siblings.firstIndex {
                URL(fileURLWithPath: $0).lastPathComponent
                    .localizedStandardCompare(currentName) == .orderedDescending
            } ?? siblings.count
            target = forward
                ? (insertion % siblings.count)
                : ((insertion - 1 + siblings.count) % siblings.count)
        }
        return siblings[target]
    }
}
