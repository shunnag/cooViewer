import AppKit

/// 合本の組み立て中は子のページだけを表示する。合本のページ番号・履歴・
/// サムネイルキャッシュは、完成した Book を採用してから通常どおり扱う。
@MainActor
final class OpeningVolumeView: NSView {
    let readsFromLeft: Bool
    let volume: NestedFolderSource.OpeningVolume
    let progress = NSTextField(labelWithString: "")
    private let page = NSImageView()
    private let caption = NSTextField(labelWithString: "")
    private let previous = NSButton(title: String(localized: "Previous Page"), target: nil, action: nil)
    private let next = NSButton(title: String(localized: "Next Page"), target: nil, action: nil)
    private var load: Task<Void, Never>?
    private var frozen = false
    var ownsPageInput: Bool { !isHidden && !frozen }
    private var requested: Int
    private(set) var displayedIndex: Int?
    private(set) var navigatedPath: String?

    init(volume: NestedFolderSource.OpeningVolume, readsFromLeft: Bool) {
        self.readsFromLeft = readsFromLeft
        self.volume = volume
        requested = volume.initialIndex
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
        isHidden = true
        page.imageScaling = .scaleProportionallyUpOrDown
        caption.lineBreakMode = .byTruncatingMiddle
        caption.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        progress.lineBreakMode = .byTruncatingMiddle
        for (button, action) in [(previous, #selector(previousPage)), (next, #selector(nextPage))] {
            button.target = self
            button.action = action
        }
        previous.isHidden = !volume.allowsTurns
        next.isHidden = !volume.allowsTurns
        let controls = NSStackView(views: [previous, caption, next])
        for view in [page, controls, progress] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        NSLayoutConstraint.activate([
            page.topAnchor.constraint(equalTo: topAnchor),
            page.leadingAnchor.constraint(equalTo: leadingAnchor),
            page.trailingAnchor.constraint(equalTo: trailingAnchor),
            page.bottomAnchor.constraint(equalTo: controls.topAnchor, constant: -6),
            controls.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 8),
            controls.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -8),
            controls.centerXAnchor.constraint(equalTo: centerXAnchor),
            controls.bottomAnchor.constraint(equalTo: progress.topAnchor, constant: -4),
            progress.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 8),
            progress.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -8),
            progress.centerXAnchor.constraint(equalTo: centerXAnchor),
            progress.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -8)
        ])
    }

    required init?(coder: NSCoder) { nil }

    func start() { display(requested, navigated: false) }

    /// 完成本の最初の画像が描画されるまでは、直前の画像を残す。
    func freeze() {
        frozen = true
        previous.isEnabled = false
        next.isEnabled = false
        load?.cancel()
    }

    func discard() {
        load?.cancel()
        load = nil
        removeFromSuperview()
    }

    @objc private func previousPage() { turn(forward: false) }
    @objc private func nextPage() { turn(forward: true) }

    func turn(forward: Bool) {
        guard volume.allowsTurns, (forward ? next : previous).isEnabled, let displayedIndex, requested == displayedIndex else { return }
        let index = displayedIndex + (forward ? 1 : -1)
        guard volume.entries.indices.contains(index) else { return }
        display(index, navigated: true)
    }

    private func display(_ index: Int, navigated: Bool) {
        load?.cancel()
        requested = index
        let entry = volume.entries[index]
        let source = volume.source
        let scale = window?.backingScaleFactor ?? 1
        let cap = max(1, Int(ceil(max(bounds.width, bounds.height) * scale)))
        load = Task { [weak self] in
            guard !Task.isCancelled else { return }
            let image = try? await source.image(for: entry, maxPixelSize: cap)
            guard !Task.isCancelled, let self, self.requested == index, self.superview != nil else { return }
            guard let image else {
                self.requested = self.displayedIndex ?? index
                return
            }
            self.page.image = NSImage(cgImage: image, size: .zero)
            self.displayedIndex = index
            let path = self.volume.path.isEmpty ? entry.pathInBook : self.volume.path + "/" + entry.pathInBook
            if navigated { self.navigatedPath = path }
            self.caption.stringValue = "\(EntryNameFormatter.forDisplay(self.volume.path, limit: 80))  \(index + 1)/\(self.volume.entries.count)"
            let displayPath = EntryNameFormatter.forDisplay(path, limit: 240)
            if !self.volume.allowsTurns { self.caption.stringValue = displayPath }
            self.caption.toolTip = displayPath
            self.previous.isEnabled = index > 0
            self.next.isEnabled = index + 1 < self.volume.entries.count
            self.isHidden = false
        }
    }
}
