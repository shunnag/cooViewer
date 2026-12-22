import SwiftUI
import Washi

/// リフロー EPUB のしおり編集シート(仕様書 §4.7.2、設計書 §2.4)。
/// census 完了時はページ番号もコピー編集し、未完時は従来どおり
/// 位置を読み取り専用で表示する。OK でのみ確定する(§13.3)
struct EPUBBookmarkEditorView: View {
    struct Item: BookmarkEditorItem {
        let id = UUID()
        var name: String
        let locator: EPUBLocator
        let position: String
        var pageNumber: Int?
        let originalPageNumber: Int?
    }

    let pageRange: ClosedRange<Int>?
    let onSave: @MainActor ([
        (name: String, locator: EPUBLocator, pageNumber: Int?)
    ]) -> Void
    let onClose: @MainActor () -> Void

    @State private var items: [Item]

    init(bookmarks: [(name: String, locator: EPUBLocator)], positions: [String],
         pageNumbers: [Int?], pageRange: ClosedRange<Int>?,
         onSave: @escaping @MainActor (
             [(name: String, locator: EPUBLocator, pageNumber: Int?)]) -> Void,
         onClose: @escaping @MainActor () -> Void) {
        self.pageRange = pageRange
        self.onSave = onSave
        self.onClose = onClose
        _items = State(initialValue: bookmarks.enumerated().map { index, bookmark in
            let pageNumber = pageNumbers.indices.contains(index)
                ? pageNumbers[index] : nil
            return Item(
                name: bookmark.name, locator: bookmark.locator,
                position: positions.indices.contains(index) ? positions[index] : "—",
                pageNumber: pageNumber, originalPageNumber: pageNumber)
        })
    }

    /// 空名を従来同様に補正し、仕様書 §4.7.2 の「ページ番号を
    /// 触っていないしおりは元 locator を保持」するため、変更値だけを返す。
    static func saveItems(_ items: [Item]) -> [
        (name: String, locator: EPUBLocator, pageNumber: Int?)
    ] {
        items.enumerated().map { offset, item in
            (item.savedName(offset: offset),
             item.locator,
             item.pageNumber != item.originalPageNumber ? item.pageNumber : nil)
        }
    }

    var body: some View {
        BookmarkEditorScaffold(
            items: $items, width: 500,
            onSave: { onSave(Self.saveItems(items)) },
            onClose: onClose
        ) { $item in
            if let pageRange, item.pageNumber != nil {
                Stepper(value: Binding(
                    get: { item.pageNumber ?? pageRange.lowerBound },
                    set: { item.pageNumber = $0 }
                ), in: pageRange) {
                    Text(verbatim: "p.\(item.pageNumber ?? pageRange.lowerBound)")
                        .monospacedDigit()
                        .frame(minWidth: 48, alignment: .trailing)
                }
            } else {
                Text(verbatim: item.position)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .frame(minWidth: 150, alignment: .trailing)
            }
        }
    }
}
