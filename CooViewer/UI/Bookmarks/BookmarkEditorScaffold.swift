import SwiftUI

/// しおり編集シートの行。画像本と EPUB で位置の持ち方だけが違う
protocol BookmarkEditorItem: Identifiable {
    var name: String { get set }
}

extension BookmarkEditorItem {
    /// 旧実装の自動命名に合わせた "bookmarkN"(N は 1 始まり。仕様書 §4.7.1)
    static func defaultName(number: Int) -> String { "bookmark\(number)" }

    /// 保存する名前。空のままなら並び順の自動命名で補う
    func savedName(offset: Int) -> String {
        name.isEmpty ? Self.defaultName(number: offset + 1) : name
    }
}

/// しおり編集シート(仕様書 §4.7.2)の画像本と EPUB に共通の枠。名前の変更・削除・
/// 並べ替えと、OK / Cancel を担う。渡されたコピーだけを編集し、確定は onSave に任せる(§13.3)
struct BookmarkEditorScaffold<Item: BookmarkEditorItem, PositionControl: View>: View {
    @Binding var items: [Item]
    let width: CGFloat
    /// nil なら追加ボタンを出さない
    var onAdd: (@MainActor () -> Void)?
    let onSave: @MainActor () -> Void
    let onClose: @MainActor () -> Void
    /// 名前欄の右に置く、位置の表示・編集
    @ViewBuilder let positionControl: @MainActor (Binding<Item>) -> PositionControl

    @State private var selection: Set<Item.ID> = []

    var body: some View {
        VStack(spacing: 12) {
            Text(String(localized: "Edit Bookmarks"))
                .font(.headline)
            List(selection: $selection) {
                ForEach($items) { $item in
                    HStack(spacing: 8) {
                        TextField(String(localized: "Name"), text: $item.name)
                            .textFieldStyle(.roundedBorder)
                        positionControl($item)
                    }
                    .tag(item.id)
                }
                .onMove { items.move(fromOffsets: $0, toOffset: $1) }  // 並べ替え(§4.7.2)
                .onDelete { items.remove(atOffsets: $0) }
            }
            .frame(minHeight: 200)
            if items.isEmpty {
                Text(String(localized: "No bookmarks yet."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            HStack(spacing: 8) {
                if let onAdd {
                    Button {
                        onAdd()
                    } label: {
                        Image(systemName: "plus")
                    }
                }
                Button {
                    items.removeAll { selection.contains($0.id) }
                    selection.removeAll()
                } label: {
                    Image(systemName: "minus")
                }
                .disabled(selection.isEmpty)
                Spacer()
                Button(String(localized: "Cancel"), role: .cancel) {
                    onClose()
                }
                .keyboardShortcut(.cancelAction)
                Button(String(localized: "OK")) {
                    onSave()
                    onClose()
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(16)
        .frame(width: width, height: 360)
    }
}
