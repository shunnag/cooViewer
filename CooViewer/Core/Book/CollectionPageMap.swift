import Foundation

/// コレクション(合本)の「全体ページ」対応表(設計書 §2.4 EPUB 対応)。
/// 画像・FXL 統合ページは 1 ページ、リフロー EPUB は census の全ページ数
/// として通しで数え、ページバー・ページ番号・%ジャンプを書庫内 zip や
/// サブフォルダと同じ「合本全体からの位置」にする(仕様書 §3.4 の読み替え)。
/// census が取れない本(DRM 等)は従来どおり 1 ページ(代理表紙)扱い
struct CollectionPageMap: Sendable {
    struct Segment: Sendable {
        let entryIndex: Int
        /// リフロー EPUB のときその URL(画像・FXL 統合ページは nil)
        let epubURL: URL?
        /// EPUB の項目別ページ数(全体ページ → spine 位置の逆引きに使う)
        let itemCounts: [Int]?
        let pageCount: Int
        /// 全体ページでの開始位置(0 始まり)
        let globalStart: Int
    }

    enum Target: Sendable, Equatable {
        case bookPage(index: Int)
        case epubPage(url: URL, entryIndex: Int,
                      spineIndex: Int, pageInItem: Int, countInItem: Int)
    }

    let segments: [Segment]
    let total: Int
    let metricsKey: String
    let folderPath: String
    /// 構築時のエントリ列(ソート・シャッフル・削除で並びが変わったら
    /// マップは無効 — 消費側が同一性を比較する)
    let entries: [PageEntry]
    /// 画像本と O(1) でエントリ一致を判定するための Book 同一性・世代印
    let bookID: ObjectIdentifier?
    let entriesGeneration: Int?
    /// census が全代理 EPUB 分そろっているか。false = 未計測の巻を暫定 1 ページで
    /// 表示中で、ensureCollectionPageMap が欠落巻だけ測り直して差し替える
    /// (部分マップの焼き付き防止)
    let isComplete: Bool
    /// 計測できず暫定 1 ページ扱いの代理エントリ index(再計測対象)
    let missingEntries: Set<Int>

    @MainActor
    func matches(book: Book) -> Bool {
        if let bookID, let entriesGeneration {
            return bookID == ObjectIdentifier(book) && entriesGeneration == book.entriesGeneration
        }
        return entries == book.entries
    }

    static func make(folderPath: String, metricsKey: String,
                     entries: [PageEntry],
                     counts: [Int: [Int]],
                     bookID: ObjectIdentifier? = nil,
                     entriesGeneration: Int? = nil) -> CollectionPageMap {
        var segments: [Segment] = []
        var missing: Set<Int> = []
        var offset = 0
        for (index, entry) in entries.enumerated() {
            if let url = entry.reflowEPUBURL {
                if let itemCounts = counts[index], !itemCounts.isEmpty {
                    let pages = itemCounts.reduce(0) { $0 + max(1, $1) }
                    segments.append(Segment(
                        entryIndex: index, epubURL: url, itemCounts: itemCounts,
                        pageCount: max(1, pages), globalStart: offset))
                    offset += max(1, pages)
                } else {
                    // 代理 EPUB だが census 欠落 → 暫定 1 ページ・再計測対象
                    missing.insert(index)
                    segments.append(Segment(
                        entryIndex: index, epubURL: nil, itemCounts: nil,
                        pageCount: 1, globalStart: offset))
                    offset += 1
                }
            } else {
                // 画像・FXL 統合ページは正当な 1 ページ(欠落ではない)
                segments.append(Segment(
                    entryIndex: index, epubURL: nil, itemCounts: nil,
                    pageCount: 1, globalStart: offset))
                offset += 1
            }
        }
        return CollectionPageMap(segments: segments, total: max(1, offset),
                                 metricsKey: metricsKey, folderPath: folderPath,
                                 entries: entries,
                                 bookID: bookID, entriesGeneration: entriesGeneration,
                                 isComplete: missing.isEmpty, missingEntries: missing)
    }

    /// 合本の実ページ index → 全体ページの開始位置(0 始まり)
    func globalStart(forEntry index: Int) -> Int {
        segments.indices.contains(index) ? segments[index].globalStart : 0
    }

    /// 合本の実ページ index のページ数(EPUB は census 合計)
    func pageCount(forEntry index: Int) -> Int {
        segments.indices.contains(index) ? segments[index].pageCount : 1
    }

    /// 全体ページ(0 始まり)→ ジャンプ先(segments は globalStart 昇順なので二分探索)
    func target(forGlobalPage page: Int) -> Target {
        guard !segments.isEmpty else { return .bookPage(index: 0) }
        let clamped = min(max(0, page), total - 1)
        var low = 0
        var high = segments.count - 1
        var best = 0
        while low <= high {
            let mid = low + (high - low) / 2
            if segments[mid].globalStart <= clamped {
                best = mid
                low = mid + 1
            } else {
                high = mid - 1
            }
        }
        let segment = segments[best]
        guard let url = segment.epubURL, let itemCounts = segment.itemCounts
        else {
            return .bookPage(index: segment.entryIndex)
        }
        var remaining = clamped - segment.globalStart
        for (item, count) in itemCounts.enumerated() {
            let pages = max(1, count)
            if remaining < pages {
                return .epubPage(url: url, entryIndex: segment.entryIndex,
                                 spineIndex: item, pageInItem: remaining,
                                 countInItem: pages)
            }
            remaining -= pages
        }
        let lastCount = max(1, itemCounts.last ?? 1)
        return .epubPage(url: url, entryIndex: segment.entryIndex,
                         spineIndex: max(0, itemCounts.count - 1),
                         pageInItem: lastCount - 1, countInItem: lastCount)
    }
}
