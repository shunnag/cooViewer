import Foundation

/// 設定「キー割り当て」の「できること別」写像(純関数。設計書 §7.6)。
/// UI と KeyArray 配列(仕様書 §5.1)を相互写像する。マウス側
/// (MouseBindingCatalog)と違いキー空間は列挙できないため固定カタログは
/// 持たず、機能→割当行の逆引きだけを提供する。スキーマと解決順は不変。
enum KeyBindingCatalog: BindingCatalog {
    typealias Row = KeyBinding

    /// キー+修飾の完全一致行(先頭一致=resolveKey と同じ)
    static func index(ofKey key: Character, modifiers: Int,
                      in bindings: [KeyBinding]) -> Int? {
        bindings.firstIndex { $0.key == key && $0.modifiers == modifiers }
    }
}
