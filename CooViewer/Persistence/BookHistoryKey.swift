import Foundation
import os

/// 本の状態ストアの鍵(リンクを解決したパス。書庫内の EPUB は論理 URL から版を除いたもの)。
/// 状態ファイルの名前はこの文字列の SHA-256 なので、作り方はここ 1 か所に置く。
///
/// リンクの解決はパスの要素ごとにファイルシステムへ照会する。応答しないマウントでは時間切れまで戻らないため、
/// 本を開く流れでは `resolve` で一度だけメインアクターの外で作り、本や EPUB のセッションに持たせる
/// (設計書 §7.3)。開いている間にリンクの向きが変わったりファイルが消えたりしても、開いたときの鍵を使い続ける
struct BookHistoryKey: Sendable, Hashable {
    let path: String

    /// 検証用: メインスレッドで解決した回数
    static var mainThreadResolutionCount: Int { mainThreadResolutions.withLock { $0 } }
    private static let mainThreadResolutions = OSAllocatedUnfairLock(initialState: 0)

    /// 呼んだスレッドでそのまま解決する
    init(resolving rawPath: String) {
        if Thread.isMainThread { Self.mainThreadResolutions.withLock { $0 += 1 } }
        path = ArchiveEPUBReference.fromHistoryKey(rawPath)?.epubHistoryKey ?? CanonicalPath.normalize(rawPath)
    }

    /// 触るパスのボリュームのキューで解決する
    static func resolve(for rawPath: String) async -> BookHistoryKey {
        await FileManagerProbe.queue(forPath: rawPath).run { BookHistoryKey(resolving: rawPath) }
    }
}

/// EPUB の読書で使う鍵。書庫内の EPUB だけ、状態と最近の一覧で別の鍵になる
struct EPUBHistoryKeys: Sendable {
    /// 位置・しおり・実測したページ数の鍵
    let state: BookHistoryKey
    /// 最近の一覧に載るファイルの鍵(書庫内の EPUB では外側の書庫)
    let file: BookHistoryKey

    init(resolving url: URL) {
        state = BookHistoryKey(resolving: url.epubHistoryKey)
        file = url.isFileURL ? state : BookHistoryKey(resolving: url.epubContainingFile.path)
    }

    static func resolve(for url: URL) async -> EPUBHistoryKeys {
        await FileManagerProbe.queue(for: url.epubContainingFile).run { EPUBHistoryKeys(resolving: url) }
    }
}
