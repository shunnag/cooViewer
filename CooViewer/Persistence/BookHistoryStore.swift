import AppKit
import CryptoKit

/// 本ごとの設定・履歴・最終ページの永続化(仕様書 §7 の v2 実装)。
///
/// v2: Application Support/jp.coo.cooViewer/BookStates/ に **1 冊 = 1 JSON**
/// (ファイル名はパスの SHA-256)+ recents.json。パスから O(1) で参照でき、
/// 旧形式のような「表示名キーの衝突解決+セキュリティスコープ付きブックマーク
/// blob の逐次解決」「配列全体の UserDefaults 書き直し」を行わない。
/// 初回起動時に旧形式(BookSettings/RecentItems/LastPages)を一括インポート
/// 変換し、旧キーは 1.x 用に**凍結保持**する(以後は読み書きしない)。
@MainActor
final class BookHistoryStore {
    static let shared = BookHistoryStore()
    private let defaults: UserDefaults
    private let directory: URL

    /// 読み込んだ状態のメモリキャッシュ(正規化パス → 状態)
    private var stateCache: [String: BookStateRecord] = [:]
    /// 参照ミス(ファイルが本当に無い本)の記録。状態のない本を開くたびに
    /// 再配置スキャンしないため。**「在るのに読めなかった」本はここに入れない**
    /// (一過性の失敗で恒久 nil 化しないため。回復すれば読み直せる)
    private var missCache: Set<String> = []
    /// 再配置候補の索引(本のファイル名 → bookmark 付き状態の JSON のファイル名)。nil=未構築。
    /// 状態の無い本の初回オープン毎に relocateState が全状態ファイルをデコード走査
    /// していた(N=2000 で 1 オープン 52ms を実測。cooViewer-3ri)。索引に無い
    /// ファイル名(=新規の本)は走査せず即 nil を返し(O(1))、在る名前(01.zip のような
    /// ありふれた名前を含む)は候補の JSON だけを読む。writeState が増分維持し、削除では
    /// 消さない(消えた・書き換わった JSON は候補を読み直す時点で外れるので、false positive は
    /// 無害。false negative=移動本の取りこぼしだけ避ければよい)
    private var relocationCandidates: [String: [String]]?
    /// 検証用: relocateState が同名の候補の確認に入った回数(cooViewer-3ri)
    private(set) var relocateFullScanCount = 0
    /// 検証用: 再配置のために状態ファイルを読んだ数(索引の構築と候補の確認の合計)
    private(set) var relocationReadCount = 0
    /// 実際に JSON を書き込んだ回数。一冊の保存が複数更新へ分裂していないかを検証する。
    private(set) var stateFileWriteCount = 0
    /// 当セッションで一度でも「在るのに読めなかった」本。以後その本への書き込みを
    /// 抑止し、一過性の失敗で空状態を読んだ後に回復した中身を空で上書きするのを
    /// 防ぐ(open 時失敗→session 空状態→close 時回復→save が空で上書き、の遮断)
    private var unreadableObserved: Set<String> = []
    private var recentsCache: [RecentEntry]?
    /// 存在判定の注入点。最近の一覧の実在確認は NAS/死んだマウントで止まり得る
    /// ため、メインアクター外のタスクから使う
    private let fileSystem: any FileSystemProbing
    /// 最近の一覧の、前回確認できた実在状態(正規化パス → 実在)。未確認は
    /// 「一覧に載っている=最後に見たときは在った」とみなす
    private var recentExistence: [String: Bool] = [:]
    /// 進行中の実在確認(単一飛行。メニューと起動オープンが同時に要求しても
    /// 一度しか走らせない)
    private var recentExistenceRefresh: Task<[String: Bool], Never>?
    /// URL ブックマークを作ったファイルの同一性(デバイス+inode)と最後に確かめた時刻。
    /// メモリ内だけに持ち、v2 の JSON には書かない(スキーマ互換)
    private struct BookmarkedFile {
        let fileID: FileID?
        var checkedAt: TimeInterval
        /// 前回は作れなかった(届かないファイル)。作り直しを間隔ごとに 1 回までにする
        var creationFailed = false
    }
    private struct FileID: Equatable {
        let device: Int64
        let inode: UInt64
    }
    private var bookmarkedFiles: [String: BookmarkedFile] = [:]
    /// 同じパスの同一性の再確認は最大 5 秒に 1 回(EPUB の 2 秒デバウンス保存で stat を
    /// 毎回重ねない。EPUBAtlasStore の差替え検査と同じ間隔。cooViewer-oxr.66)
    static let bookmarkRecheckInterval: TimeInterval = 5
    private let now: @MainActor () -> TimeInterval
    /// 検証用: URL ブックマークを作った回数(保存のたびに作り直していないかの確認)
    private(set) var urlBookmarkCreationCount = 0
    /// 検証用: URL ブックマークの作成を試みた回数(失敗を含む)
    private(set) var urlBookmarkAttemptCount = 0

    init(defaults: UserDefaults = .standard, directory: URL? = nil,
         fileSystem: any FileSystemProbing = FileManagerProbe(),
         now: @escaping @MainActor () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.defaults = defaults
        self.fileSystem = fileSystem
        self.now = now
        self.directory = directory ?? FileManager.default
            .userDomainDirectory(.applicationSupportDirectory)
            .appendingPathComponent("jp.coo.cooViewer/BookStates")
    }

    /// 保存済みインデックスを、保存時のページパスで照合し直す。
    /// パスが一致すればそのまま、ずれていれば同じパスのページを探す。
    /// 見つからなければ(パス未記録の旧データ含め)保存値をそのまま使う
    static func reconciledIndex(saved index: Int, pagePath: String?,
                                entries: [PageEntry]) -> Int {
        guard let pagePath else { return index }
        if entries.indices.contains(index), entries[index].pathInBook == pagePath {
            return index
        }
        return entries.firstIndex { $0.pathInBook == pagePath } ?? index
    }

    // MARK: - v2 ストレージ

    private struct RecentEntry: Codable {
        var path: String
        var lastOpened: Double
    }

    /// シンボリックリンク(/var → /private/var 等)を解決した正規形で比較する
    /// (PasswordVault と共通の CanonicalPath.normalize)
    private func key(for path: String) -> BookHistoryKey { BookHistoryKey(resolving: path) }

    private func stateURL(forNormalizedPath path: String) -> URL {
        directory.appendingPathComponent("\(SHA256.hash(data: Data(path.utf8)).lowercaseHex).json")
    }

    private var recentsURL: URL { directory.appendingPathComponent("recents.json") }

    /// 状態読み取りの三態。found = 復元してよい / absent = 本当に無い(新規化可) /
    /// unreadable = 在るのに読めない(中身を潰さないこと)
    private enum StateLoad { case found(BookStateRecord); case absent; case unreadable }

    /// 三態読み取り。**unreadable は missCache に入れない**(回復時に読み直せる)。
    /// allowRelocation は「一括取込モードでない=通常運用」の意味も兼ねる:
    /// 移行中は全パスが必然的にミスなので再配置も unreadableObserved の記録も
    /// しない(allowRelocation:false)
    private func loadStateResult(forNormalizedPath path: String,
                                 allowRelocation: Bool = true) -> StateLoad {
        if let cached = stateCache[path] { return .found(cached) }
        if missCache.contains(path) { return .absent }
        let url = stateURL(forNormalizedPath: path)
        switch PersistedFile.readBytes(at: url) {
        case .data(let data):
            if let state = try? JSONDecoder().decode(BookStateRecord.self, from: data),
               state.version <= 2 {  // 版検証: 未知の新版を旧ビルドが潰さない
                stateCache[path] = state
                return .found(state)
            }
            // 在るのにデコード不能/未知の版 → 潰さない(missCache に入れない)
            if allowRelocation { unreadableObserved.insert(path) }
            return .unreadable
        case .unreadable:
            if allowRelocation { unreadableObserved.insert(path) }
            return .unreadable
        case .absent:
            // 本当に無いときだけ: 移動した本を URL ブックマークで探して付け替える
            if allowRelocation,
               let relocated = relocateState(toNormalizedPath: path) {
                return .found(relocated)
            }
            missCache.insert(path)
            return .absent
        }
    }

    /// 読み取り専用の薄いラッパ: absent も unreadable も nil(=復元しない=安全側)
    private func loadState(forNormalizedPath path: String,
                           allowRelocation: Bool = true) -> BookStateRecord? {
        if case .found(let state) = loadStateResult(
            forNormalizedPath: path, allowRelocation: allowRelocation) {
            return state
        }
        return nil
    }

    /// 書き込み用に既存状態を返す(無ければ新規)。ただし当セッションで一度でも
    /// 読めなかった本は nil を返し、呼び出し側に書込中止を促す(回復後の空上書き防止)
    private func mutableState(forNormalizedPath path: String) -> BookStateRecord? {
        if unreadableObserved.contains(path) { return nil }
        switch loadStateResult(forNormalizedPath: path) {
        case .found(let state): return state
        case .absent: return BookStateRecord(path: path)  // 初回オープン/クローズ(正常)
        case .unreadable: return nil  // loadStateResult 側で unreadableObserved 記録済み
        }
    }

    /// 一冊の状態 JSON の保存結果。別ファイルの最近の一覧の成否は含まない。
    enum SaveResult: Equatable {
        case saved
        case blocked  // 読取不能・未知の版を上書きしない
        case failed   // 永続化できなかった
    }

    /// 既存状態の保護と read-modify-write の境界を全ての更新で共有する。
    /// census だけの要求は creatingIfAbsent=false とし、状態を新規作成しない。
    @discardableResult
    private func updateState(
        forNormalizedPath path: String,
        creatingIfAbsent: Bool = true,
        _ update: (inout BookStateRecord) -> Void
    ) -> SaveResult {
        guard !unreadableObserved.contains(path),
              var state = creatingIfAbsent
                ? mutableState(forNormalizedPath: path)
                : loadState(forNormalizedPath: path) else { return .blocked }
        update(&state)
        return writeState(state, forNormalizedPath: path) ? .saved : .failed
    }

    @discardableResult
    private func writeState(_ state: BookStateRecord, forNormalizedPath path: String) -> Bool {
        if state.isEmpty {
            // 実内容が何もなければファイルごと消す(旧 §7.1 のエントリ削除相当)。
            // ディスクに未作成と判明済みの新規本では不要な removeItem(ENOENT) を省く
            let wasKnownAbsent = stateCache[path] == nil && missCache.contains(path)
            stateCache[path] = nil
            missCache.insert(path)
            if wasKnownAbsent { return true }
            do {
                try FileManager.default.removeItem(at: stateURL(forNormalizedPath: path))
                return true
            } catch {
                let error = error as NSError
                return error.domain == NSCocoaErrorDomain && error.code == NSFileNoSuchFileError
            }
        }
        stateCache[path] = state
        missCache.remove(path)
        let file = stateURL(forNormalizedPath: path)
        // 再配置索引を増分維持: bookmark 付き(移動追跡可能)状態を
        // 加える。索引未構築なら次回 ensureRelocationIndex が全体を拾う(3ri)
        if state.urlBookmark != nil {
            relocationCandidates?.addCandidate(file.lastPathComponent, forBookAt: state.path)
        }
        try? FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true)
        guard let data = try? JSONEncoder().encode(state) else { return false }
        do {
            try data.write(to: file, options: .atomic)
            stateFileWriteCount += 1
            return true
        } catch {
            return false
        }
    }

    /// 移動した本の再配置: 同じファイル名の状態だけを対象に URL ブックマークを
    /// 解決し、要求パスを指していれば新しいキーへ移し替える(参照ミス時のみ)
    private static func bookmarkMatches(resolved: URL, oldKey: String, newKey: String) -> Bool {
        let old = ArchiveEPUBReference.fromHistoryKey(oldKey), new = ArchiveEPUBReference.fromHistoryKey(newKey)
        if let old, let new {
            return old.deletingLastPathComponent().lastPathComponent == new.deletingLastPathComponent().lastPathComponent
                && CanonicalPath.normalize(resolved.path) == new.epubContainingFile.path
        }
        return old == nil && new == nil && CanonicalPath.normalize(resolved.path) == newKey
    }

    private func relocateState(toNormalizedPath path: String) -> BookStateRecord? {
        let requestedName = (path as NSString).lastPathComponent
        // 再配置候補の索引を一度だけ構築し、索引に無いファイル名
        // (=どの保存状態とも同名でない新規の本)は何も読まず即 nil を返す
        // (cooViewer-3ri。以後は writeState が増分維持)
        ensureRelocationIndex()
        guard let candidates = relocationCandidates?[requestedName] else { return nil }
        relocateFullScanCount += 1  // 検証用: 同名の候補の確認に入った回数(3ri)
        for name in candidates {
            let file = directory.appendingPathComponent(name)
            // 索引を作った後に変わった・消えた JSON もあるので、候補は必ず読み直して条件を確かめる
            guard var state = relocatableState(at: file),
                  (state.path as NSString).lastPathComponent == requestedName,
                  state.path != path,
                  let bookmarkData = state.urlBookmark else { continue }
            var stale = false
            // マウント誘発と UI 表示を抑止して解決する(メインアクター上で
            // ネットワークボリュームのマウント待ちにならないように)
            guard let resolved = try? URL(
                resolvingBookmarkData: bookmarkData,
                options: [.withoutUI, .withoutMounting],
                relativeTo: nil, bookmarkDataIsStale: &stale),
                Self.bookmarkMatches(resolved: resolved, oldKey: state.path, newKey: path) else { continue }
            let oldPath = state.path
            state.path = path
            if stale, let refreshed = try? resolved.bookmarkData() {
                state.urlBookmark = refreshed
            }
            // 新しい状態を永続化できてから旧ファイルを外す。先に削除すると、
            // 書込不能・容量不足等で唯一のしおり/最終ページを失ってしまう。
            if writeState(state, forNormalizedPath: path) {
                try? FileManager.default.removeItem(at: file)
                stateCache[oldPath] = nil
                missCache.insert(oldPath)
            } else {
                // writeState は表示用キャッシュも更新する。失敗した再配置を
                // キャッシュ命中にすると、復旧後も永続化を再試行できない。
                stateCache[path] = nil
            }
            // 最近の一覧も新しいパスへ付け替える(最終ページ復元の一覧内判定と
            // 「最近使った本」メニューが移動後も機能するように)
            let recents = loadRecents().map { entry in
                entry.path == oldPath
                    ? RecentEntry(path: path, lastOpened: entry.lastOpened) : entry
            }
            writeRecents(recents)
            return state
        }
        return nil
    }

    /// 移動を追える状態(bookmark 付き・既知の版)だけを読む。索引の構築と候補の確認で同じ条件を使う
    private func relocatableState(at file: URL) -> BookStateRecord? {
        relocationReadCount += 1
        guard let data = try? Data(contentsOf: file),
              let state = try? JSONDecoder().decode(BookStateRecord.self, from: data),
              // 未知の新版(version>2)は loadStateResult 同様に触らない。
              // v2 構造で再エンコードすると v3 専用フィールドを落として書き戻し、
              // 旧ビルドが将来版の状態を破壊してしまう(cooViewer-358)
              state.version <= 2, state.urlBookmark != nil else { return nil }
        return state
    }

    /// 再配置候補の索引を一度だけ構築する(cooViewer-3ri)。既存の全状態
    /// ファイルを 1 回だけ走査し、移動を追える状態を本のファイル名ごとに
    /// 集める。以後は writeState が増分維持するので、走査はセッション毎 1 回で済む
    private func ensureRelocationIndex() {
        guard relocationCandidates == nil else { return }
        var candidates: [String: [String]] = [:]
        if let files = try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: nil) {
            for file in files where file.pathExtension == "json"
                && file.lastPathComponent != "recents.json" {
                guard let state = relocatableState(at: file) else { continue }
                candidates.addCandidate(file.lastPathComponent, forBookAt: state.path)
            }
        }
        relocationCandidates = candidates
    }

    // MARK: - 最近使った本

    /// 三態読み取り。在るのに読めない(I/O 失敗・デコード不能)は nil を返し、
    /// **キャッシュしない**(次回再試行)= 上書き禁止シグナル。absent は空でキャッシュ
    private func loadRecentsOrNil() -> [RecentEntry]? {
        if let cached = recentsCache { return cached }
        switch PersistedFile.readBytes(at: recentsURL) {
        case .absent:
            recentsCache = []  // 初回=空(以後キャッシュ可)
            return []
        case .unreadable:
            return nil  // 一過性失敗はキャッシュせず、次回読み直す
        case .data(let data):
            guard let recents = try? JSONDecoder().decode(
                [RecentEntry].self, from: data) else {
                return nil  // デコード不能も上書き禁止(空で潰さない)
            }
            recentsCache = recents
            return recents
        }
    }

    /// 読取側は空でフォールバック(復元しない=安全側)
    private func loadRecents() -> [RecentEntry] { loadRecentsOrNil() ?? [] }

    private func writeRecents(_ recents: [RecentEntry]) {
        // 在るのに読めない間は全消去を避ける(一過性失敗で 1 件だけの recents.json に
        // 全履歴を上書きしない)。absent/正常時のみ書く
        guard loadRecentsOrNil() != nil else { return }
        recentsCache = recents
        try? FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(recents) {
            try? data.write(to: recentsURL, options: .atomic)
        }
    }

    /// 先頭挿入+重複除去。保持は 50 件まで(表示は OpenRecentLimit で切る)
    private func touchRecents(path: String) {
        guard openRecentLimit > 0 else {
            writeRecents([])  // 0 で機能無効(§7.2)
            return
        }
        var recents = loadRecents().filter { $0.path != path }
        recents.insert(RecentEntry(
            path: path, lastOpened: Date().timeIntervalSince1970), at: 0)
        writeRecents(Array(recents.prefix(50)))
        recentExistence[path] = true  // 今開いた本は在る(再確認を待たず表示へ戻す)
    }

    /// 設定画面が書き、ここでは読むだけのキー(仕様書 §6.1)
    private enum SettingKey {
        static let openRecentLimit = "OpenRecentLimit"
        static let rememberBookSettings = "RememberBookSettings"
        static let alwaysRememberLastPage = "AlwaysRememberLastPage"
    }

    /// 表示上限(OpenRecentLimit。保持自体は 50 件)。既定値を登録していない defaults でも、
    /// 未設定を 0(機能無効)と取り違えない
    var openRecentLimit: Int {
        defaults.object(forKey: SettingKey.openRecentLimit) as? Int ?? SettingsStore.defaultOpenRecentLimit
    }

    /// 本ごとの表示設定を残すか(§7.1)
    private var remembersBookSettings: Bool { defaults.bool(forKey: SettingKey.rememberBookSettings) }

    /// 最近の一覧から外れた本の最終ページも残すか(§7.3)
    private var alwaysRemembersLastPage: Bool { defaults.bool(forKey: SettingKey.alwaysRememberLastPage) }

    /// 保持中の最近の一覧(正規化パス、新しい順)。実在確認はしない
    func recentPaths() -> [String] { loadRecents().map(\.path) }

    /// 最近の一覧(旧 §7.2 の「解決できないエントリは飛ばす」を、前回確認できた
    /// 実在状態で適用。同期・ファイルシステムに触れない)。未確認の本は
    /// 「一覧に載っている=最後に見たときは在った」として表示する。実在の
    /// 再確認は existingRecentBookPaths がメインアクター外で行う。
    /// 一覧自体は書き換えない: 外付け/ネットワークの本はマウントし直せば戻る
    func recentBookPaths() -> [String] {
        let limit = openRecentLimit
        guard limit > 0 else { return [] }
        return loadRecents().lazy
            .filter { self.recentExistence[$0.path] ?? true }
            .prefix(limit).map(\.path)
    }

    /// 開こうとして実在確認に失敗した本を「不在」として覚える(openBookFlow から)。
    /// recentBookPaths() は未確認の本を在るものとして表示するため、消えた本を選んで
    /// 何も起きないまま一覧に残り続けないようにする。
    /// パスは正規化せずそのまま鍵にする: normalize(resolvingSymlinksInPath)は
    /// メインアクターで死んだマウントに触り得るため、呼び出し側が渡した文字列に
    /// 一切 I/O を掛けない。Open Recent は保存済み(正規化済み)のパスをそのまま
    /// 渡すので一致し、それ以外の鍵は recentExistence に無害に残るだけ。
    /// 旧 §7.2 は解決できないエントリを一覧から削除したが、ここでは意図的に残す
    /// (外付け/ネットワークの本はマウントし直せば戻る。次の実在確認で再評価)
    func noteMissing(normalizedPath path: String) {
        recentExistence[path] = false
    }

    /// 実在する本だけの一覧。全エントリ(≤50)の実在確認をメインアクター外で
    /// 行い、結果を recentExistence に残して recentBookPaths() が次回から使う。
    /// 確認中に一覧へ加わった本(=今開いた本)は未確認なので在るものとして扱う
    func existingRecentBookPaths() async -> [String] {
        let limit = openRecentLimit
        guard limit > 0 else { return [] }
        let existence = await refreshRecentExistence()
        return loadRecents().lazy
            .filter { existence[$0.path] ?? true }
            .prefix(limit).map(\.path)
    }

    /// 最後に開いた本(消えた本は飛ばして最初に実在する本。旧挙動)。実在確認は
    /// 新しい順に 1 件ずつメインアクター外で行い、見つかり次第やめる
    /// (起動時に 50 件を stat し尽くさない)
    func mostRecentExistingBook() async -> (path: String, page: Int)? {
        let paths = loadRecents().map(\.path)
        let probe = fileSystem
        let checked = await Task.detached(priority: .userInitiated) {
            var checked: [String: Bool] = [:]
            for path in paths {
                let exists = await probe.fileExists(atPath: path)
                checked[path] = exists
                if exists { break }
            }
            return checked
        }.value
        recentExistence.merge(checked) { _, latest in latest }
        guard let first = paths.first(where: { checked[$0] == true }) else { return nil }
        let page = loadState(forNormalizedPath: first)?.lastPageIndex ?? 0
        return (first, page)
    }

    /// savedPage / savedReflowPosition の復元ゲート「表示上限内の最近の一覧に
    /// 在るか」(旧 recentBookPaths().contains(path) と同値)。開こうとしている本
    /// 自身は在るものとして扱う。一覧内の素の位置が上限未満なら、先行する実在
    /// エントリも上限未満なので I/O なしで true。上限以上のときだけ先行エントリの
    /// 実在をメインアクター外で数える(消えた本が前にあれば繰り上がる)
    func isWithinRecentLimit(key: BookHistoryKey) async -> Bool {
        let limit = openRecentLimit
        guard limit > 0 else { return false }
        let path = key.path
        let paths = loadRecents().map(\.path)
        guard let index = paths.firstIndex(of: path) else { return false }
        if index < limit { return true }
        let preceding = Array(paths[..<index])
        let probe = fileSystem
        let existingBefore = await Task.detached(priority: .userInitiated) {
            var count = 0
            for path in preceding {
                if await probe.fileExists(atPath: path) { count += 1 }
            }
            return count
        }.value
        return existingBefore < limit
    }

    /// 保持中の全エントリ(最大 50)の実在をメインアクター外で確認し、結果で
    /// recentExistence を置き換える。同時要求は進行中の確認へ合流する
    private func refreshRecentExistence() async -> [String: Bool] {
        if let inFlight = recentExistenceRefresh { return await inFlight.value }
        let paths = loadRecents().map(\.path)
        let probe = fileSystem
        let task = Task.detached(priority: .userInitiated) {
            var existence: [String: Bool] = [:]
            for path in paths where existence[path] == nil {
                existence[path] = await probe.fileExists(atPath: path)
            }
            return existence
        }
        recentExistenceRefresh = task
        let existence = await task.value
        if recentExistenceRefresh == task { recentExistenceRefresh = nil }
        // 丸ごと置き換える(一覧から外れたパスを残さない)。確認中に touchRecents が
        // 書いた true は消えるが、未確認は在るものとして扱うので表示は変わらない
        recentExistence = existence
        return existence
    }

    func noteOpened(key: BookHistoryKey) {
        let path = key.path
        // 開き直した本は次の保存で必ず同一性を確かめる(閉じている間の差替えを拾う)
        bookmarkedFiles[path]?.checkedAt = -.infinity
        updateState(forNormalizedPath: path) { state in
            state.lastOpened = Date().timeIntervalSince1970
        }
        // 最近の一覧は別ファイルで保護するため、本の状態を保存できなくても更新する。
        touchRecents(path: path)
    }

    /// 閉じる/切替時に表示中ページを記録(§7.2, §7.3)。
    /// pagePath はそのページの本の中の相対パス(照合用)。
    /// アプリは saveImageBook で保存し、これは位置と最近の一覧だけを書くテスト用の入口
    /// (位置の反映は同じ applyImagePosition。表示名・設定・URL ブックマークは書かない)
    func noteClosed(path rawPath: String, pageIndex: Int, pagePath: String? = nil) {
        let path = key(for: rawPath).path
        updateState(forNormalizedPath: path) { state in
            state.applyImagePosition(
                pageIndex: pageIndex, pagePath: pagePath,
                rememberBeyondRecents: alwaysRemembersLastPage,
                closedAt: Date().timeIntervalSince1970)
        }
        touchRecents(path: path)
    }

    /// リフロー EPUB の位置を記録(noteClosed のリフロー版。§7.3 と同じ
    /// write-time 意味論)。**recents は並べ替えない**: 位置はページ送りの
    /// たびにデバウンス保存され、⌘Q でも両ウインドウ分が保存されるため、
    /// ここで touch すると「昔開いた EPUB」が終了のたびに最前列へ来てしまう
    /// (最近の一覧の順序は noteOpened =「開いた時」だけが動かす)
    /// forceRememberBeyondRecents: コレクション(合本)経由の子 EPUB 用。
    /// 子は意図的に recents へ入れないため、復元ゲート(inRecents ||
    /// rememberBeyondRecents)を書込時に通しておかないと保存が永遠に
    /// 復元されない(§7.3 write-time 意味論の継承)。
    /// アプリは saveReflowBook で保存し、これはテストとベンチ
    /// (Scripts/bench/book-state.swift)用の入口(位置の反映は同じ applyReflowPosition。
    /// 段組み・しおり・実測ページ数は書かない)
    func noteClosedReflow(path rawPath: String, spineIndex: Int,
                          progression: Double, idref: String? = nil,
                          forceRememberBeyondRecents: Bool = false) {
        let path = key(for: rawPath).path
        updateState(forNormalizedPath: path) { state in
            state.applyReflowPosition(
                .init(spineIndex: spineIndex, progression: progression, idref: idref),
                rememberBeyondRecents: alwaysRemembersLastPage || forceRememberBeyondRecents)
            state.discardOrphanedCensus()
            updateURLBookmark(&state, path: path)
        }
    }

    /// リフロー EPUB の保存位置(savedPage と同じ復元可否ゲート)。
    /// inRecents は isWithinRecentLimit(key:) の結果
    func savedReflowPosition(forKey key: BookHistoryKey, inRecents: Bool)
        -> (spineIndex: Int, progression: Double, idref: String?)? {
        guard let state = loadState(forNormalizedPath: key.path),
              let position = state.lastReflowPosition else { return nil }
        guard inRecents || state.rememberBeyondRecents == true else { return nil }
        return (position.spineIndex, position.progression, position.idref)
    }

    /// リフロー EPUB のしおりを読む。画像本の settings() と同じく
    /// recents の復元ゲートは掛けない(仕様書 §4.7、§7.1)
    func savedReflowBookmarks(forKey key: BookHistoryKey)
        -> [(name: String, spineIndex: Int, progression: Double, idref: String?)] {
        guard let state = loadState(forNormalizedPath: key.path) else { return [] }
        return state.reflowBookmarks.map {
            ($0.name, $0.spineIndex, $0.progression, $0.idref)
        }
    }

    /// リフロー EPUB のしおりを保存する。Washi の型を永続層へ持ち込まず、
    /// BookStateRecord.ReflowPosition と同じタプル境界を維持する(設計書 §2.4)
    func noteReflowBookmarks(
        key: BookHistoryKey,
        bookmarks: [(name: String, spineIndex: Int,
                     progression: Double, idref: String?)]
    ) {
        let path = key.path
        updateState(forNormalizedPath: path) { state in
            state.applyReflowBookmarks(bookmarks.map {
                .init(name: $0.name, position: .init(
                    spineIndex: $0.spineIndex, progression: $0.progression, idref: $0.idref))
            })
            state.discardOrphanedCensus()
            if !bookmarks.isEmpty { updateURLBookmark(&state, path: path) }
        }
    }

    /// リフロー EPUB の census(全文ページ実測)を保存する。位置と同居させ、
    /// 存在する状態にだけ追記する(census だけのために新規状態は作らない)
    func noteReflowCensus(key: BookHistoryKey, metricsKey: String,
                          counts: [Int], releaseIdentifier: String?) {
        updateState(forNormalizedPath: key.path, creatingIfAbsent: false) { state in
            state.applyCensus(.init(metricsKey: metricsKey, counts: counts,
                                    releaseIdentifier: releaseIdentifier))
        }
    }

    /// 保存済みの census(再オープン時の注入用。整合検証は注入側=Washi が行う)
    func savedReflowCensus(forKey key: BookHistoryKey)
        -> (metricsKey: String, counts: [Int], releaseIdentifier: String?)? {
        guard let state = loadState(forNormalizedPath: key.path),
              let census = state.censusRecords.first ?? state.lastCensus else { return nil }
        return (census.metricsKey, census.counts, census.releaseIdentifier)
    }

    /// 指定した表示メトリクスの census を返す(cooViewer-oxr.45、設計書 §2.4)
    func savedReflowCensus(forKey key: BookHistoryKey, metricsKey: String)
        -> (metricsKey: String, counts: [Int], releaseIdentifier: String?)? {
        guard let state = loadState(forNormalizedPath: key.path) else { return nil }
        let census = state.censusRecords.first { $0.metricsKey == metricsKey }
            ?? (state.lastCensus?.metricsKey == metricsKey ? state.lastCensus : nil)
        guard let census else { return nil }
        return (census.metricsKey, census.counts, census.releaseIdentifier)
    }

    /// リフロー EPUB の見開き/単ページ固定(s キー = columnMode)を記録する。
    /// s キーの明示操作なので画像本の switchSingleSpread(marks を即
    /// saveCurrentBookState)と同型で即時保存する。表示設定なので
    /// RememberBookSettings が OFF のときは保存しない(既存値も消す=save() と
    /// 同じ規則)。auto(0)は「固定なし」= 既定のため保存しない(空状態の
    /// 肥大を防ぐ)。復元側(savedReflowColumnMode)は marks と同じく recents
    /// ゲートを持たない(cooViewer-0dh)
    func noteReflowColumnMode(key: BookHistoryKey, columnMode: Int) {
        let path = key.path
        updateState(forNormalizedPath: path) { state in
            state.applyColumnMode(columnMode, remember: remembersBookSettings)
            state.discardOrphanedCensus()
            if state.columnMode != nil { updateURLBookmark(&state, path: path) }
        }
    }

    /// 保存済みの columnMode(s キーの単/見開き固定)。marks と同様に
    /// 表示設定なので recents ゲートは掛けない(§7.1 の settings() と同型)
    func savedReflowColumnMode(forKey key: BookHistoryKey) -> Int? {
        loadState(forNormalizedPath: key.path)?.columnMode
    }

    /// 保存ページの探索(仕様書 §4.1.2 手順 7)。
    /// 旧仕様どおり、最近の一覧に残っている本はいつでも、外れた本は
    /// AlwaysRememberLastPage が ON のときだけ復元できる(§7.3)。
    /// page==0 は「復帰なし」と不可分のため返さない。
    /// inRecents は isWithinRecentLimit(key:) の結果(「最近の一覧に残っている」
    /// は表示上限 OpenRecentLimit 内で判定する。保持自体は 50 件。旧仕様の
    /// 「一覧から外れたら要 AlwaysRemember」と一致。実在確認を伴うため呼び出し側が
    /// メインアクター外で済ませて渡す)
    func savedPage(forKey key: BookHistoryKey, inRecents: Bool,
                   pathOnly: Bool = false, includingIndexOnly: Bool = false) -> (page: Int, pagePath: String?)? {
        guard let state = loadState(forNormalizedPath: key.path),
              let page = state.lastPageIndex else { return nil }
        // 部分本の先頭にも有効なパスがあるため、旧番号の「復帰なし」と区別する(設計書 §7.4、§2.4)。
        if pathOnly {
            guard page >= 0, includingIndexOnly || state.lastPagePath != nil else { return nil }
        } else {
            guard page > 0 else { return nil }
        }
        // 一覧内ならいつでも、外れた本は「閉じた時点で」AlwaysRememberLastPage が
        // ON だった場合のみ(旧 LastPages の write-time 意味論 §7.3)
        guard inRecents || state.rememberBeyondRecents == true else { return nil }
        return (page, state.lastPagePath)
    }

    // MARK: - 本ごとの設定としおり

    func settings(forKey key: BookHistoryKey) -> SavedBookSettings? {
        guard let state = loadState(forNormalizedPath: key.path) else { return nil }
        return SavedBookSettings(
            readMode: state.readMode.flatMap(ReadMode.init(rawValue:)),
            sortMode: state.sortMode.flatMap(SortMode.init(rawValue:)),
            marks: PageMarks(legacyArray: state.marks),
            bookmarks: state.bookmarks.map {
                PageBookmark(name: $0.name, pageIndex: $0.pageIndex, pagePath: $0.pagePath)
            }
        )
    }

    /// 保存。bookmarks は RememberBookSettings 無関係に保存される(§7.1)。
    /// readMode/sortMode/marks は RememberBookSettings が ON のときだけ残る
    /// (OFF での保存は旧仕様どおり既存値も消す)
    func save(displayName: String, key: BookHistoryKey, settings: SavedBookSettings) {
        let path = key.path
        updateState(forNormalizedPath: path) { state in
            state.displayName = displayName
            state.applySettings(settings, remember: remembersBookSettings)
            updateURLBookmark(&state, path: path)
        }
    }

    // MARK: - 一冊の状態をまとめて保存

    /// 位置と設定を同じ状態へ反映し、JSON の更新は一回にする(仕様書 §7)。
    /// 最近の一覧の write-time 意味論は noteClosed と同じ。
    @discardableResult
    func saveImageBook(key: BookHistoryKey, snapshot: ImageBookStateSnapshot) -> SaveResult {
        let path = key.path
        let result = updateState(forNormalizedPath: path) { state in
            state.displayName = snapshot.displayName
            if !snapshot.isUnreadableVolume {
                state.applyImagePosition(
                    pageIndex: snapshot.pageIndex, pagePath: snapshot.pagePath,
                    rememberBeyondRecents: alwaysRemembersLastPage,
                    closedAt: Date().timeIntervalSince1970)
            }
            let storedMarks = state.marks
            let storedBookmarks = state.bookmarks
            state.applySettings(snapshot.settings, remember: remembersBookSettings)
            // 再解釈・正規化せず読込時の配列を保ち、番号のずれを永続化しない(設計書 §7.4、§2.4)。
            if snapshot.isPartial {
                state.marks = storedMarks
                state.bookmarks = storedBookmarks
            }
            updateURLBookmark(&state, path: path)
        }
        touchRecents(path: path)
        return result
    }

    /// 位置・しおり・表示設定を反映した最終状態にだけ実測を相乗りさせる。
    /// EPUB のデバウンス保存は最近の一覧を並べ替えない(設計書 §2.4)。
    @discardableResult
    func saveReflowBook(key: BookHistoryKey, snapshot: ReflowBookStateSnapshot) -> SaveResult {
        let path = key.path
        return updateState(forNormalizedPath: path) { state in
            state.applyReflowPosition(
                snapshot.position,
                rememberBeyondRecents: alwaysRemembersLastPage || snapshot.forceRememberBeyondRecents)
            state.applyColumnMode(snapshot.columnMode, remember: remembersBookSettings)
            state.applyReflowBookmarks(snapshot.bookmarks)
            if !state.isEmptyIgnoringCensus, let census = snapshot.census {
                state.applyCensus(census)
            }
            state.discardOrphanedCensus()
            updateURLBookmark(&state, path: path)
        }
    }

    /// 位置・しおり・設定のどの経路で作った状態でも、移動した本を再配置できるようにする。
    /// ブックマークは常に「いまそのパスにあるファイル」を指さなければならない: 同じパスへ
    /// 再ダウンロード・再圧縮・原子的保存で別ファイルが置かれた後に古いブックマークを
    /// 保ち続けると、その本を移動したとき解決できず状態を再配置できない(仕様書 §7)。
    /// ただし 2 秒ごとのデバウンス保存で URL.bookmarkData() の同期 I/O をメインアクターで
    /// 繰り返さないよう、作り直すのはこのセッションで最初の保存と、ファイルの同一性
    /// (デバイス+inode)が作成時と変わったときだけにする。同一性の確認(stat 1 回)も
    /// パスごとに bookmarkRecheckInterval に 1 回まで。作れなかったとき(外れたボリューム・
    /// 消えたファイル)も確認時刻を残し、届かないファイルへの I/O を保存ごとに繰り返さない
    private func updateURLBookmark(_ state: inout BookStateRecord, path: String) {
        let file = ArchiveEPUBReference.fromHistoryKey(path)?.epubContainingFile ?? URL(fileURLWithPath: path)
        let checkTime = now()
        // ブックマークの無い状態(新規・空になって消えた後の作り直し)はすぐ作る。
        // 前回作れなかったときだけ間隔を待つ
        if state.path == path, var known = bookmarkedFiles[path],
           state.urlBookmark != nil || known.creationFailed {
            guard checkTime - known.checkedAt >= Self.bookmarkRecheckInterval else { return }
            known.checkedAt = checkTime
            bookmarkedFiles[path] = known
            if state.urlBookmark != nil {
                // 消えている(nil)ときは作り直せないので今のブックマークを保つ
                guard let current = Self.fileID(atPath: file.path), current != known.fileID else { return }
            }
        }
        // 同一性はブックマークより先に読む: 間で差し替わっても次の確認で食い違いとして拾える
        let fileID = Self.fileID(atPath: file.path)
        urlBookmarkAttemptCount += 1
        guard let data = try? file.bookmarkData() else {
            // 同一性を記録しないので、次の確認でファイルが読めれば作り直す
            bookmarkedFiles[path] = BookmarkedFile(fileID: nil, checkedAt: checkTime, creationFailed: true)
            return
        }
        state.urlBookmark = data
        urlBookmarkCreationCount += 1
        bookmarkedFiles[path] = BookmarkedFile(fileID: fileID, checkedAt: checkTime)
    }

    private static func fileID(atPath path: String) -> FileID? {
        var info = stat()
        guard stat(path, &info) == 0 else { return nil }
        return FileID(device: Int64(info.st_dev), inode: UInt64(info.st_ino))
    }

    // MARK: - 旧形式からの一括インポート(§13.5 の移行マッピング v2)

    /// 旧形式(BookSettings/RecentItems/LastPages)を v2 へ変換する。
    /// 一度だけ実行し、旧キーは 1.x 用にそのまま残す(以後読み書きしない)。
    /// 変換: しおり page(1 始まり文字列)→ 0 始まり Int、
    /// LastPages/RecentItems の page(0 始まり)→ lastPageIndex
    /// (旧探索順 RecentItems → LastPages を「Recents 優先」で再現)
    func migrateLegacyDataIfNeeded() {
        guard defaults.integer(forKey: "BookStateStoreVersion") < 2 else { return }
        var allWritesSucceeded = true

        // BookSettings: 表示名キー(#N 衝突込み)→ パスへ解決して変換。
        // キーをソートして決定的に処理し、同じパスへ複数キーが解決した場合は
        // フィールド単位でマージする(空の後勝ちでしおりを消さない)
        let legacySettings = defaults.dictionary(forKey: "BookSettings")
            as? [String: [String: Any]] ?? [:]
        for key in legacySettings.keys.sorted() {
            guard let entry = legacySettings[key],
                  let path = legacyEntryPath(entry) else { continue }
            var state = loadState(forNormalizedPath: path, allowRelocation: false)
                ?? BookStateRecord(path: path)
            var displayName = key
            if let hashIndex = displayName.range(of: "#", options: .backwards),
               Int(displayName[hashIndex.upperBound...]) != nil {
                displayName = String(displayName[..<hashIndex.lowerBound])
            }
            state.displayName = displayName
            state.urlBookmark = entry["bookmark"] as? Data ?? state.urlBookmark
            state.readMode = entry["readMode"] as? Int ?? state.readMode
            state.sortMode = entry["sortMode"] as? Int ?? state.sortMode
            let marks = entry["marks"] as? [String] ?? []
            if !marks.isEmpty { state.marks = marks }
            let bookmarks = (entry["bookmarks"] as? [[String: Any]] ?? [])
                .compactMap { dict -> BookStateRecord.StoredBookmark? in
                    guard let name = dict["name"] as? String,
                          let pageString = dict["page"] as? String,
                          let page = Int(pageString), page >= 1 else { return nil }
                    return BookStateRecord.StoredBookmark(name: name, pageIndex: page - 1,
                                          pagePath: dict["path"] as? String)
                }
            if !bookmarks.isEmpty { state.bookmarks = bookmarks }
            allWritesSucceeded = writeState(state, forNormalizedPath: path)
                && allWritesSucceeded
        }

        // LastPages → lastPageIndex(RecentItems が後で上書き=旧探索順の再現)。
        // LastPages に載っている=閉じた時点で AlwaysRememberLastPage が ON
        let lastPages = defaults.array(forKey: "LastPages") as? [[String: Any]] ?? []
        for entry in lastPages {
            guard let path = legacyEntryPath(entry),
                  let page = entry["page"] as? Int, page > 0 else { continue }
            var state = loadState(forNormalizedPath: path, allowRelocation: false)
                ?? BookStateRecord(path: path)
            state.lastPageIndex = page
            state.lastPagePath = entry["pagepath"] as? String
            state.rememberBeyondRecents = true
            allWritesSucceeded = writeState(state, forNormalizedPath: path)
                && allWritesSucceeded
        }

        // RecentItems: 並び順+保存ページ(先頭が最新)
        let recentItems = defaults.array(forKey: "RecentItems") as? [[String: Any]] ?? []
        var recents: [RecentEntry] = []
        var seenPaths = Set<String>()
        let now = Date().timeIntervalSince1970
        for (offset, entry) in recentItems.enumerated() {
            guard let path = legacyEntryPath(entry) else { continue }
            // 同一パスは最初の出現(=最新)のみ採用。壊れた RecentItems(例: 全件が
            // temppath='null.rar' で単一パスへ collapse)でも recents.json とページ
            // 状態に重複を残さない。touchRecents の dedup 不変条件に揃える(cooViewer-0pk)
            guard seenPaths.insert(path).inserted else { continue }
            recents.append(RecentEntry(path: path,
                                       lastOpened: now - Double(offset)))
            if let page = entry["page"] as? Int, page > 0 {
                var state = loadState(forNormalizedPath: path, allowRelocation: false)
                    ?? BookStateRecord(path: path)
                state.lastPageIndex = page
                if let pagePath = entry["pagepath"] as? String {
                    state.lastPagePath = pagePath
                }
                allWritesSucceeded = writeState(state, forNormalizedPath: path)
                    && allWritesSucceeded
            }
        }
        if !recents.isEmpty {
            writeRecents(Array(recents.prefix(50)))  // 保持上限は touchRecents と同じ 50 件
        }
        // 書き込みが失敗した場合はフラグを立てず、次回起動で再試行する
        // (旧キーは凍結保持なので再実行しても失われない)
        if allWritesSucceeded {
            defaults.set(2, forKey: "BookStateStoreVersion")
        }
    }

    /// 旧エントリのパス解決(移行時のみ使用): bookmark → temppath 実在 →
    /// temppath 文字列(不在でも保持: ドライブ再接続後に有効になる)
    private func legacyEntryPath(_ entry: [String: Any]) -> String? {
        if let data = entry["bookmark"] as? Data {
            var stale = false
            if let url = try? URL(resolvingBookmarkData: data,
                                  options: [.withoutUI, .withoutMounting],
                                  relativeTo: nil, bookmarkDataIsStale: &stale) {
                return key(for: url.path).path
            }
        }
        if let path = entry["temppath"] as? String {
            return key(for: path).path
        }
        return nil
    }
}

// MARK: - 生のパスを受ける入口

/// 鍵を持たない呼び出し側(合本の巻ごとの照合とテスト)のための入口。呼ぶたびにその場でリンクを解決するので、
/// 開いている本の読み書きには使わず、本や EPUB のセッションが持つ鍵を渡す(設計書 §7.3)
extension BookHistoryStore {
    func isWithinRecentLimit(path: String) async -> Bool { await isWithinRecentLimit(key: key(for: path)) }

    func noteOpened(path: String) { noteOpened(key: key(for: path)) }

    func savedReflowPosition(forPath path: String, inRecents: Bool)
        -> (spineIndex: Int, progression: Double, idref: String?)? {
        savedReflowPosition(forKey: key(for: path), inRecents: inRecents)
    }

    func savedReflowBookmarks(forPath path: String)
        -> [(name: String, spineIndex: Int, progression: Double, idref: String?)] {
        savedReflowBookmarks(forKey: key(for: path))
    }

    func noteReflowBookmarks(
        path: String,
        bookmarks: [(name: String, spineIndex: Int, progression: Double, idref: String?)]
    ) {
        noteReflowBookmarks(key: key(for: path), bookmarks: bookmarks)
    }

    func noteReflowCensus(path: String, metricsKey: String, counts: [Int], releaseIdentifier: String?) {
        noteReflowCensus(key: key(for: path), metricsKey: metricsKey, counts: counts,
                         releaseIdentifier: releaseIdentifier)
    }

    func savedReflowCensus(forPath path: String)
        -> (metricsKey: String, counts: [Int], releaseIdentifier: String?)? {
        savedReflowCensus(forKey: key(for: path))
    }

    func savedReflowCensus(forPath path: String, metricsKey: String)
        -> (metricsKey: String, counts: [Int], releaseIdentifier: String?)? {
        savedReflowCensus(forKey: key(for: path), metricsKey: metricsKey)
    }

    func noteReflowColumnMode(path: String, columnMode: Int) {
        noteReflowColumnMode(key: key(for: path), columnMode: columnMode)
    }

    func savedReflowColumnMode(forPath path: String) -> Int? { savedReflowColumnMode(forKey: key(for: path)) }

    func savedPage(forPath path: String, inRecents: Bool, pathOnly: Bool = false,
                   includingIndexOnly: Bool = false) -> (page: Int, pagePath: String?)? {
        savedPage(forKey: key(for: path), inRecents: inRecents, pathOnly: pathOnly,
                  includingIndexOnly: includingIndexOnly)
    }

    func settings(displayName: String, path: String) -> SavedBookSettings? { settings(forKey: key(for: path)) }

    func save(displayName: String, path: String, settings: SavedBookSettings) {
        save(displayName: displayName, key: key(for: path), settings: settings)
    }

    @discardableResult
    func saveImageBook(path: String, snapshot: ImageBookStateSnapshot) -> SaveResult {
        saveImageBook(key: key(for: path), snapshot: snapshot)
    }

    @discardableResult
    func saveReflowBook(path: String, snapshot: ReflowBookStateSnapshot) -> SaveResult {
        saveReflowBook(key: key(for: path), snapshot: snapshot)
    }
}

private extension [String: [String]] {
    /// 本のパスのファイル名へ、その状態の JSON を加える。保存のたびに呼ばれるので同じ JSON は重ねず、見つけた順を保つ
    mutating func addCandidate(_ stateFileName: String, forBookAt path: String) {
        let name = (path as NSString).lastPathComponent
        if self[name]?.contains(stateFileName) != true { self[name, default: []].append(stateFileName) }
    }
}
