import CoreGraphics
import Foundation
import os
import Washi

/// ページ復号時に確認したフレーム数を Book へ伝える軽量プローブ。
/// 静止画の PNG/WebP に対して表示後のアニメ再読込(solid 書庫の巻き戻し等)を防ぐ。
final class AnimationFrameProbe: Sendable {
    private let frameCount = OSAllocatedUnfairLock<Int?>(initialState: nil)

    func record(frameCount count: Int) {
        frameCount.withLock { $0 = count }
    }

    var isStatic: Bool {
        frameCount.withLock { $0 == 1 }
    }
}

/// 表示だけが準備窓を動かす。優先度は先読みや可視サムネイルとも共有されるため使わない。
enum PageRequestIntent {
    @TaskLocal static var isDisplay = false
    /// デコード内の縮小描画にも表示先を渡し、色変換を一回にまとめる(設計書 §5)。
    @TaskLocal static var displayColorTarget: DisplayColorTarget?
    /// 本の先読みだけが立てる。開始予定のスプールより先に solid の主展開へ進まない(CV4-1、設計書 §5)。
    @TaskLocal static var isPrefetch = false
    /// 設計書 §5: detached な先読みも、表示合流と未開始時の辞退を観測できるようにする。
    @TaskLocal static var decodePromotion: DecodePromotion?
    /// 合本の子にも用途を伝え、PDF の表示文書を汚さない(設計書 §5)。
    @TaskLocal static var isThumbnail = false
    /// 網点処理の要求。本のページ読み込みとルーペだけが立てる(設計書 §5)。
    /// 原寸のデコードの直後で処理するため、子のソースへの委譲にもついて行く。
    @TaskLocal static var printAppearance: PrintAppearanceRequest?
    /// アニメ候補拡張子のページ復号で静止画を即確定するためのプローブ。
    @TaskLocal static var animationFrameProbe: AnimationFrameProbe?
}

enum BookSourceError: Error {
    case unreadable(URL)
    case unsupportedFormat(URL)
    case pageLoadFailed(String)
    case temporarilyUnavailable(URL)
}

/// 「本」の供給源(フォルダ / 書庫 / PDF)。
/// 旧実装の COImageLoader(仕様書 §2.4)に相当するが、mode 整数ではなく型で区別する。
protocol BookSource: Sendable {
    var url: URL { get }
    /// ウインドウタイトル等に使う表示名(旧実装同様、拡張子付き lastPathComponent)
    var displayName: String { get }
    /// 日付ソートが可能か(仕様書 §4.4.2: フォルダ系のみ)
    var supportsDateSort: Bool { get }

    /// 全ページをソース順(未ソート)で返す。
    func entries() async throws -> [PageEntry]

    /// ページ画像をデコードして返す。maxPixelSize を指定すると長辺をその値以下に
    /// 縮小した画像を返す(サムネイル用)。
    func image(for entry: PageEntry, maxPixelSize: Int?) async throws -> CGImage

    /// パスワード付き書庫か
    func isEncrypted() async -> Bool
    /// この本が復号済みの保護コンテンツ(パスワード付き書庫/PDF。ネスト内も含む)を
    /// 含むか。超解像ディスクキャッシュを暗号化して残すかの判定に使う(CWE-312)。
    /// 既定はこのソース自身の暗号化状態。ネスト対応ソースは子の解除状況を OR する
    func containsProtectedContent() async -> Bool
    /// パスワードを設定し、検証結果を返す(仕様書 §4.1.3)。読み取り失敗と誤パスワードを
    /// 区別し、呼び出し側が試行回数と保存パスワードの扱いを変えられるようにする
    func checkAndSetPassword(_ password: String) async -> PasswordCheck

    /// image(for:) を並列に呼んでよいか(actor 直列化が不要なソースのみ true)
    var supportsParallelPageLoads: Bool { get }

    /// いまの状態での並列可否(書庫: 全スプール済み or 非 solid 形式のみ true。
    /// solid 書庫の順不同展開によるストリーム巻き戻しを避ける)
    func currentlySupportsParallelPageLoads() async -> Bool

    /// 先読み窓に含まれるページだけの並列可否。既定はソース全体の答えを使う。
    func currentlySupportsParallelPageLoads(forEntryIDs ids: [Int]) async -> Bool

    /// 先読みの巻境界。actor を待たずに判定する(仕様書 §4.5、設計書 §3.1)。
    nonisolated func prefetchVolumeKey(for entry: PageEntry) -> Int

    /// 読書位置を準備係へ知らせる。表示側は待たずに通知する(設計書 §5)。
    func noteReadingPosition(current: PageEntry, next: PageEntry?, previous: PageEntry?, forward: Bool, sequence: UInt64) async

    /// 開いた直後のバックグラウンド準備(書庫のローカルスプール等)。
    /// パスワード解除後に一度だけ呼ばれる。すぐ戻ること。
    /// spoolSizeLimit: ローカル一時展開に使ってよい合計バイト数
    func beginBackgroundPreparation(spoolSizeLimit: Int64) async

    /// ルーペ用の高解像度画像。既定はフル解像度デコード(表示キャップで
    /// 縮小されたラスタ画像もルーペでは原寸になる)。ベクトルソースは
    /// pixelScale 連動でラスタライズし直す。
    func loupeImage(for entry: PageEntry, pixelScale: CGFloat) async throws -> CGImage

    /// ページの元データ(アニメーション再生用)。提供できないソースは nil
    func imageData(for entry: PageEntry) async -> Data?

    /// 解除できずに本から外したネスト書庫/PDF があるか(バックグラウンド準備で
    /// 組んだソースを対話的に開くときの使い回し判定。ネスト対応ソースのみ実装)
    func hasSkippedLockedContent() async -> Bool

    /// 不完全な一覧のページ番号で保存パスを補完しないための除外数(設計書 §7.4)。
    func excludedChildCount() async -> Int

    /// ページのピクセル寸法をヘッダ情報だけから返す(EXIF 回転適用後)。
    /// デコードなしで見開き判定(縦横比)を行うため。取れないソースは nil を
    /// 返し、呼び出し側は従来のデコード判定へフォールバックする
    func imageSize(for entry: PageEntry) async -> CGSize?

    /// ネストのパスワード入力コールバックを後付けする(準備済みソースの再利用時)
    func attachNestedPasswordProvider(_ provider: NestedPasswordProvider?) async

    /// 統合ソースの組み立て進捗(完了した子の数, 子の総数)の通知先を設定する。
    /// 子の本を持たないソースは何もしない
    func setAssemblyProgressHandler(_ handler: (@Sendable (Int, Int) -> Void)?) async

    /// 再試行中の子の相対パスを表示側へ渡す(設計書 §7.4)。
    func setAssemblyRetryHandler(_ handler: (@Sendable (String) -> Void)?) async

    /// このページをディスク上で代表する実体ファイル(仕様書 §4.13 Finder 表示、
    /// ファイル情報)。フォルダの単体画像はその画像ファイル、書庫/PDF 内の
    /// ページは書庫/PDF 本体
    func containerFileURL(for entry: PageEntry) async -> URL

    /// 本の置き場所の速度プロファイルを適用する(読み取り並列度・スプール方針)。
    /// beginBackgroundPreparation より前に呼ぶこと
    func applyMediaProfile(_ profile: MediaProfile) async

    /// 初表示より前に上限を確定する。準備の開始とは分けて子孫へ伝える(設計書 §5)。
    func configureSpooling(sizeLimit: Int64) async

    /// 最上位ダイアログでの「パスワードを保存」同意をネスト子へ引き継ぐ
    /// (同意済みパスワードで解錠された子は子のキーでも保存される。設計書 §2.4)
    func notePasswordSaveConsent(_ password: String) async

    /// cbz ルートの ComicInfo.xml メタデータを read-only で返す(無ければ nil)。
    /// 常にヒントであり、ユーザー設定を上書きしない(適用側の責務。cooViewer-4fi)
    func metadata() async -> ComicInfo?

    /// コレクション内リフロー EPUB の解析済み Publication を返す。
    /// 既定は非対応で、保持しているソースだけが同一性を検証して返す
    /// (cooViewer-oxr.42、設計書 §2.4)。
    func preparsedReflowPublication(for url: URL) async -> EPUBPublication?

    /// ソース固有の、見開きへ組み込んではならないページ位置。
    /// EPUB の page-spread は規範的メタデータなので ComicInfo の任意ヒントとは
    /// 別経路で無条件適用する(cooViewer-oxr.40、仕様書 §4.2.1)。
    func layoutSinglePageIndices() async -> Set<Int>

    /// ページを供給した書庫エンジン。フォルダ合本やネスト書庫では現在ページの
    /// 子まで辿り、書庫と無関係なページなら nil を返す(設計書 §2.4)。
    func archiveEngineKind(for entry: PageEntry) async -> ArchiveEngineKind?
}

extension BookSource {
    var displayName: String { url.lastPathComponent }
    func isEncrypted() async -> Bool { false }
    func containsProtectedContent() async -> Bool { await isEncrypted() }
    func checkAndSetPassword(_ password: String) async -> PasswordCheck { .accepted }
    var supportsParallelPageLoads: Bool { false }
    func currentlySupportsParallelPageLoads() async -> Bool { supportsParallelPageLoads }
    func currentlySupportsParallelPageLoads(forEntryIDs ids: [Int]) async -> Bool {
        await currentlySupportsParallelPageLoads()
    }
    nonisolated func prefetchVolumeKey(for entry: PageEntry) -> Int { 0 }
    func noteReadingPosition(current: PageEntry, next: PageEntry?, previous: PageEntry?, forward: Bool, sequence: UInt64) async {}
    func beginBackgroundPreparation(spoolSizeLimit: Int64) async {}
    func loupeImage(for entry: PageEntry, pixelScale: CGFloat) async throws -> CGImage {
        try await image(for: entry, maxPixelSize: nil)
    }
    func imageData(for entry: PageEntry) async -> Data? { nil }
    func imageSize(for entry: PageEntry) async -> CGSize? { nil }
    func hasSkippedLockedContent() async -> Bool { false }
    func excludedChildCount() async -> Int { 0 }
    func attachNestedPasswordProvider(_ provider: NestedPasswordProvider?) async {}
    func notePasswordSaveConsent(_ password: String) async {}
    func setAssemblyProgressHandler(
        _ handler: (@Sendable (Int, Int) -> Void)?) async {}
    func setAssemblyRetryHandler(_ handler: (@Sendable (String) -> Void)?) async {}
    func containerFileURL(for entry: PageEntry) async -> URL {
        entry.fileURL ?? url
    }
    func applyMediaProfile(_ profile: MediaProfile) async {}
    func configureSpooling(sizeLimit: Int64) async {}
    func metadata() async -> ComicInfo? { nil }
    func preparsedReflowPublication(for url: URL) async -> EPUBPublication? { nil }
    func layoutSinglePageIndices() async -> Set<Int> { [] }
    func archiveEngineKind(for entry: PageEntry) async -> ArchiveEngineKind? { nil }
}

/// solid 書庫のサムネイルを同じストリームの物理順に生成できるソース。並列読みが可能な窓は nil。
protocol ArchiveThumbnailOrdering: BookSource {
    func serialThumbnailOrder(for ids: [Int]) async -> [Int]?
}
