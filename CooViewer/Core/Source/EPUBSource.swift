import CoreGraphics
import Foundation
import os
import Washi

/// 固定レイアウト EPUB(日本の漫画配信の標準形)と、全 spine が単一画像の
/// リフロー EPUB を画像の本として読む(cooViewer-oxr.44)。
/// 電書協ガイドの FXL は「1 spine 項目 = 1 ページ = 画像 1 枚を敷く XHTML」
/// なので、Washi の単一画像ページ検出(simpleImagePath)で画像を直接取り出し、
/// 既存の画像パイプライン(先読み・ページカール・ルーペ・サムネイル)へ
/// そのまま流す。画像 1 枚に還元できない複雑なページのみ WebKit で
/// ラスタライズする(EPUBPageRasterizer)。
/// 通常のリフロー EPUB は本ソースの対象外(同じリーダーウインドウの EPUB
/// 表示モードが表示する。振り分けは ReaderWindowController.openBookFlow)。
///
/// actor なのはページ情報(viewport・画像パス)のキャッシュを守るためだけで、
/// 画像デコード自体は nonisolated で並列に走る(EPUBPublication は不変・
/// スレッド安全)
actor EPUBSource: BookSource {
    nonisolated let url: URL
    nonisolated let publication: EPUBPublication
    nonisolated var supportsDateSort: Bool { false }
    nonisolated var supportsParallelPageLoads: Bool { true }
    /// 同じ publication を別ソースと共有しても、破棄通知は自分の所有分だけを外す。
    nonisolated private let rasterizerOwnerID = UUID()

    /// spine index → 解析済みページ情報のキャッシュ(ロックで保護し imageSize / image の actor ホップを省く)
    private nonisolated let pageInfoCache: OSAllocatedUnfairLock<[Int: FixedLayoutPageInfo]>
    /// page-spread 由来の単ページ位置。初回要求時だけ全 spine を調べる。
    private var layoutSingleIndicesCache: Set<Int>?

    deinit {
        // ラスタライザプールの強参照を切る(cooViewer-o6e)。ObjectIdentifier は
        // Sendable なのでアクタ外の deinit から MainActor へ渡せる
        let key = ObjectIdentifier(publication)
        let owner = rasterizerOwnerID
        Task { @MainActor in FXLRasterizerPool.release(key, owner: owner) }
    }

    /// ファイルから開く。マップできないボリュームの本はローカルへステージングした
    /// コピーをマップする(設計書 §5 EPUB のステージング)
    init(url: URL) async throws {
        let publication = try await EPUBStagingArea.shared.openPublication(at: url)
        try self.init(publication: publication, url: url)
    }

    /// メモリ上で開いた OCF を固定レイアウト本として受け取る。
    /// url はエラー表示・書名表示用で、publication の読み出し先ではない。
    init(publication: EPUBPublication, url: URL) throws {
        let imageOnlyPageInfos = publication.isFixedLayout
            ? nil : EPUBImageOnlyHeuristic.imageOnlyPageInfos(publication)
        try self.init(
            publication: publication, url: url,
            precomputedImageOnlyPageInfos: imageOnlyPageInfos)
    }

    /// 呼び出し側で画像のみ判定を済ませた経路。判定時のページ情報を引き継ぎ、
    /// XHTML を二度解析しない(cooViewer-oxr.44、設計書 §2.4)。
    init(publication: EPUBPublication, url: URL,
         precomputedImageOnlyPageInfos: [FixedLayoutPageInfo]?) throws {
        guard !publication.isDRMProtected else {
            throw BookSourceError.unreadable(url)
        }
        // 通常のリフローは専用リーダーへ送り、全 spine が単一画像の EPUB だけを
        // FXL と同じ画像パイプラインへ載せる(cooViewer-oxr.44)。
        guard publication.isFixedLayout
                || precomputedImageOnlyPageInfos != nil else {
            throw BookSourceError.unsupportedFormat(url)
        }
        self.url = url
        self.publication = publication
        let initialCache: [Int: FixedLayoutPageInfo]
        if let precomputedImageOnlyPageInfos {
            initialCache = Dictionary(uniqueKeysWithValues:
                precomputedImageOnlyPageInfos.map { ($0.spineIndex, $0) })
        } else {
            initialCache = [:]
        }
        self.pageInfoCache = OSAllocatedUnfairLock(initialState: initialCache)
    }

    func entries() async throws -> [PageEntry] {
        publication.readingOrder.map { entry in
            PageEntry(
                id: entry.spineIndex,
                name: (entry.containerPath as NSString).lastPathComponent,
                // 0 埋め擬似パスで名前順=spine 順を保つ(PDFSource と同じ手法)
                pathInBook: String(format: "%06d", entry.spineIndex),
                fileURL: nil,
                creationDate: nil,
                modificationDate: nil
            )
        }
    }

    private nonisolated func pageInfo(at index: Int) -> FixedLayoutPageInfo? {
        if let cached = pageInfoCache.withLock({ $0[index] }) { return cached }
        guard let info = try? publication.fixedLayoutInfo(forSpineIndex: index) else {
            return nil
        }
        pageInfoCache.withLock { $0[index] = info }
        return info
    }

    /// 画像のみ EPUB の判定で先読みされたページ情報数。
    /// 同一 Publication の振り分けと初期化で解析結果を共有できることの検証にも使う。
    var cachedPageInfoCount: Int { pageInfoCache.withLock { $0.count } }

    func layoutSinglePageIndices() async -> Set<Int> {
        if let layoutSingleIndicesCache { return layoutSingleIndicesCache }
        var slots: [PageSpreadSlot?] = []
        slots.reserveCapacity(publication.readingOrder.count)
        for entry in publication.readingOrder {
            slots.append(pageInfo(at: entry.spineIndex)?.pageSpread)
        }
        // cooViewer-oxr.36: page-spread の空きを置く側も、宣言省略を
        // 解決した実効方向へそろえる（設計書 §2.4）。
        let indices = EPUBSpreadHints.singleIndices(
            slots: slots, readingDirection: publication.effectiveReadingDirection)
        // 取消し中は XHTML 読み取りが失敗し得るため、不完全な結果を次の要求へ残さない(設計書 §3.1)。
        if !Task.isCancelled {
            layoutSingleIndicesCache = indices
        }
        return indices
    }

    /// 見開き判定用の寸法。viewport メタが最速(XHTML 解析のみ)。
    /// 無ければ画像ヘッダから読む。actor を跨がずに並列実行できる。
    nonisolated func imageSize(for entry: PageEntry) async -> CGSize? {
        guard let info = pageInfo(at: entry.id) else { return nil }
        if let viewport = info.viewportSize { return viewport }
        guard let imagePath = info.simpleImagePath,
              let (data, _) = try? publication.resource(at: imagePath) else {
            return nil
        }
        return ImageDecoding.imageSize(from: data)
    }

    nonisolated func image(for entry: PageEntry, maxPixelSize: Int?) async throws -> CGImage {
        // ゲート待機中もソースの所有権を保ち、登録前に破棄通知が先行しないようにする。
        defer { withExtendedLifetime(self) {} }
        try Task.checkCancellation()
        guard let info = pageInfo(at: entry.id) else {
            throw BookSourceError.pageLoadFailed(entry.name)
        }
        if let imagePath = info.simpleImagePath {
            let (data, _) = try publication.resource(at: imagePath)
            return try await PageImageDecoding.decode(data, maxPixelSize: maxPixelSize)
        }
        // 複雑ページ(テキスト・SVG 合成)は WebKit でラスタライズ
        return try await FXLRasterizerPool.render(
            publication: publication, owner: rasterizerOwnerID, spineIndex: entry.id,
            maxPixelSize: maxPixelSize)
    }

    /// アニメーション画像(GIF/APNG が EPUB 内画像のこともある)を活かすため
    /// 元データを返す
    nonisolated func imageData(for entry: PageEntry) async -> Data? {
        guard let info = pageInfo(at: entry.id),
              let imagePath = info.simpleImagePath else { return nil }
        return try? publication.resource(at: imagePath).data
    }

    /// EPUB メタデータ → ComicInfo ヒント(適用側の規則は ComicInfo と同じ:
    /// ユーザー設定は上書きしない)
    func metadata() async -> ComicInfo? {
        let metadata = publication.metadata
        var info = ComicInfo()
        info.title = metadata.mainTitle
        if let series = metadata.collections.first(where: { $0.type == "series" })
            ?? metadata.collections.first {
            info.series = series.name
            info.number = series.groupPosition
        }
        info.writer = metadata.creators.first { $0.role == "aut" }?.value
            ?? metadata.creators.first?.value
        info.publisher = metadata.publishers.first
        info.summary = metadata.description
        info.languageISO = metadata.languages.first
        info.pageCount = publication.readingOrder.count
        // 宣言省略の縦組みも Washi の解決結果で綴じ方向ヒントへ
        // 映す(cooViewer-oxr.36、設計書 §2.4)。
        info.manga = Self.mangaHint(for: publication)
        // 目次 → 章ブックマーク(サムネイルの章ナビに使われる)
        var pages: [ComicInfo.PageInfo] = []
        for item in publication.navigation.toc {
            guard let index = publication.spineIndex(forNavItem: item),
                  !item.title.isEmpty else { continue }
            pages.append(ComicInfo.PageInfo(image: index, bookmark: item.title))
        }
        info.pages = pages
        return info.isEmpty ? nil : info
    }

    /// 綴じ方向表明 → ComicInfo ヒント。明示 ltr も対称に写す(リフローは
    /// 無条件採用するのに FXL だけ ltr を落とすと switchAction の入替が
    /// 同じ本で食い違う)。属性省略(default)はヒント無し(.unknown のまま)
    static func mangaHint(for direction: PageProgressionDirection)
        -> ComicInfo.Manga? {
        switch direction {
        case .rtl: .yesAndRightToLeft
        case .ltr: .no
        case .byDefault: nil
        @unknown default: nil
        }
    }

    /// 宣言値だけでなく Kindle メタ・CSS 縦組み・言語まで
    /// 解決した実効方向を FXL の Manga ヒントに写す
    /// (cooViewer-oxr.36、設計書 §2.4)。
    static func mangaHint(for publication: EPUBPublication) -> ComicInfo.Manga {
        switch publication.effectiveReadingDirection {
        case .rtl: .yesAndRightToLeft
        case .ltr: .no
        case .byDefault: .no  // effective は default を返さないが将来の ABI へ防御
        @unknown default: .no
        }
    }
}

extension ComicInfo {
    /// 何のヒントも持たないか(EPUBSource が nil を返す判定用)
    var isEmpty: Bool {
        self == ComicInfo()
    }
}

/// 複雑 FXL ページ用ラスタライザの MainActor プール。
/// WKWebView を抱えるため、保持・同時描画は2個まで。使用中は追い出さず、
/// 新しい本は空きを待ってからアイドルの最も古いものを入れ替える。
/// 参照を捨てるだけでは Washi の破棄契約を満たさないため、削除前に必ず
/// invalidate() を呼び、不可視の NSWindow と WebContent プロセスを畳む(cooViewer-oxr.43)。
@MainActor
private enum FXLRasterizerPool {
    private final class Entry {
        let rasterizer: EPUBPageRasterizer
        var owners: Set<UUID> = []
        /// Washi 内で順番待ちしている要求も含む。この間は追い出せない。
        var active = 0

        init(rasterizer: EPUBPageRasterizer) { self.rasterizer = rasterizer }
    }
    private static let capacity = 2
    private static let gate = SourceReadGate(limit: capacity)
    private static var rasterizers: [ObjectIdentifier: Entry] = [:]
    private static var order: [ObjectIdentifier] = []  // 末尾が最後に利用された本

    /// ソース破棄時にラスタライザ(publication を強参照)を捨てる。in-memory で
    /// 開いた復号済み EPUB(暗号化祖先下、最大 256MiB)が書庫の寿命を越えて
    /// 常駐しないようにする(cooViewer-o6e)
    static func release(_ key: ObjectIdentifier, owner: UUID) {
        guard let entry = rasterizers[key], entry.owners.remove(owner) != nil else { return }
        if entry.owners.isEmpty, entry.active == 0 { remove(key) }
    }

    static func render(publication: EPUBPublication, owner: UUID, spineIndex: Int,
                       maxPixelSize: Int?) async throws -> CGImage {
        try Task.checkCancellation()
        let key = ObjectIdentifier(publication)
        let entry = try await acquire(publication: publication, owner: owner)
        do {
            try Task.checkCancellation()
            let image = try await entry.rasterizer.renderPage(atSpineIndex: spineIndex,
                                                              maxPixelSize: maxPixelSize)
            await finishRender(key, entry: entry)
            return image
        } catch {
            await finishRender(key, entry: entry)
            throw error
        }
    }

    private static func acquire(publication: EPUBPublication, owner: UUID) async throws -> Entry {
        let key = ObjectIdentifier(publication)
        // 同じ本の FIFO は Washi が担う。要求ごとに枠を取ると、1冊の待機
        // ページが2枠とも塞ぎ、別冊用のアイドル WebView を活かせなくなる。
        if let entry = rasterizers[key], entry.active > 0 {
            pin(key, entry: entry, owner: owner)
            return entry
        }
        // レンダラをアイドルから使用中にする間だけ1枠。表示要求は先読みより
        // 先に許可し、待機中の表示合流も同じ昇格ハンドルで追跡する(設計書 §5、§7.3)。
        guard await gate.acquire(promotion: PageRequestIntent.decodePromotion) else { throw CancellationError() }
        if Task.isCancelled {
            await gate.release()
            throw CancellationError()
        }
        if let entry = rasterizers[key] {
            // ゲート待機中に同じ本が稼働を始めたなら、その枠へ合流する。
            let alreadyActive = entry.active > 0
            pin(key, entry: entry, owner: owner)
            if alreadyActive { await gate.release() }
            return entry
        }
        if rasterizers.count >= capacity,
           let idle = order.first(where: { rasterizers[$0]?.active == 0 }) {
            remove(idle)
        }
        // 許可は2枠。自分はまだ未登録なので、他の使用中レンダラは高々1個。
        // 保持上限に達していれば必ずアイドルを1個以上選べる。
        assert(rasterizers.count < capacity)
        let entry = Entry(rasterizer: EPUBOffscreenSettings.makeRasterizer(publication: publication))
        rasterizers[key] = entry
        pin(key, entry: entry, owner: owner)
        return entry
    }

    private static func pin(_ key: ObjectIdentifier, entry: Entry, owner: UUID) {
        entry.owners.insert(owner)
        entry.active += 1
        order.removeAll { $0 == key }
        order.append(key)
    }

    private static func finishRender(_ key: ObjectIdentifier, entry: Entry) async {
        entry.active -= 1
        guard entry.active == 0 else { return }
        if entry.owners.isEmpty { remove(key) }
        // 成功・失敗・取消のどれでも、最後の利用が終わってから枠を解放する。
        await gate.release()
    }

    private static func remove(_ key: ObjectIdentifier) {
        guard let entry = rasterizers.removeValue(forKey: key) else { return }
        assert(entry.active == 0)
        entry.rasterizer.invalidate()
        order.removeAll { $0 == key }
    }
}
