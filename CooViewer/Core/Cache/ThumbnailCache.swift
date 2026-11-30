import CoreGraphics
import CryptoKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// サムネイルのメモリ+ディスクキャッシュ(設計書「キャッシュ・先読み設計」)。
/// ディスク側は Caches/jp.coo.cooViewer/Thumbnails-v2/<bookKey>/<entryID>.heic。
/// v2: PNG → HEIC(Apple Silicon のハードウェアエンコード)で 1 枚あたり
/// 約 1/5 のサイズになり、ディスク I/O と使用量を抑える。旧 Thumbnails/ は
/// 起動時に丸ごと削除して作り直す(キャッシュは使い捨て可能なため)。
/// 通常本の bookKey は本のパス・更新日時・サイズと版付きの ID・ページパス対応から導くため、
/// 本の更新や書庫の番号体系変更でキーごと変わる(設計書 §5)。
/// (旧キーのフォルダは起動時の trimDiskCache で回収する)。
actor ThumbnailCache {
    static let shared = ThumbnailCache()
    /// 既定の目標解像度(ホバープレビュー等、サイズ非指定の要求)。256 バケットへ
    static let defaultTargetPixelSize = 200
    /// 目標解像度をバケットへ量子化する(cooViewer-vbv)。セルサイズ×縦横比×
    /// backingScale から必要 px を出し、それを覆う最小バケットへ丸める。512 で
    /// 頭打ち: それ以上の鮮明さは最大ズームでほぼ不可視で、メモリ/ディスクが 4 倍に
    /// なるだけ。2 バケットに絞ることで、ピンチ拡縮が境界を跨ぐ全再生成を最小化し、
    /// ディスクの版数も 1 ページ最大 2 に抑える
    static func resolutionBucket(forTarget target: Int) -> Int {
        target <= 256 ? 256 : 512
    }

    private var memory: [String: CGImage] = [:]
    private var order: [String] = []  // 末尾が最新(MRU)
    private var costs: [String: Int] = [:]
    private var totalCost = 0
    /// 設定上のメモリ上限(バイト予算)。256px≈171KB で ~560 枚、512px≈682KB で ~140 枚
    /// (どのセルサイズでも 2 画面超)。旧: 固定 400 枚は 200px 前提でしか合わず、
    /// セル追従で大きいサムネを載せるとメモリが膨れた(cooViewer-vbv。
    /// ImageResampler と同じバイト予算方式)。テストは init で小さく差し替える
    private let configuredByteLimit: Int
    /// 実効上限 = MemoryBudgetPolicy(configured, 圧迫段階)。ディスク層は対象外(設計書 §5)
    private var byteLimit: Int
    private let pressureObservation: MemoryPressureObservation

    /// 生成に失敗したページ(壊れ画像・パスワード付きネスト書庫等)の記録。
    /// これがないと画面に入るたびに毎回展開し直してしまい、solid 書庫や
    /// ネットワークボリュームでは失敗ページ 1 つが延々と CPU/IO を食い続ける。
    /// メモリのみ(セッション内)。本が更新されれば bookKey ごと変わるので解ける。
    /// 恒久記録は **2 回完走失敗**から: 多数の PDF を並列で開いた直後などは
    /// PDFKit が一時的に失敗することがあり、1 回で打ち止めると縮小が
    /// 出ないまま恒久プレースホルダになる。壊れページは決定的に失敗するので
    /// 2 回で従来どおり止まる(CPU/IO 護持の趣旨は維持)。
    /// カウントは生成タスク側で行う = 1 生成 1 カウント(複数の待ち手が同じ
    /// 失敗生成を待っていても二重に数えない)。
    /// 恒久記録にも有効期限(failureTTL)を設ける: 稀な一時要因(メモリ逼迫等)で
    /// 2 回失敗したページがセッション中ずっと欠けたままにならないよう、期限が
    /// 切れたら勘定ごと赦して再挑戦させる。壊れページは再び 2 回失敗して
    /// 戻るだけで、期限内の失敗ループ護持は保たれる
    private struct FailureRecord {
        var count = 0
        /// 恒久記録(2 回完走失敗)へ昇格した時刻。failureTTL 経過で赦す
        var permanentAt: ContinuousClock.Instant?
    }
    private var failures: [String: FailureRecord] = [:]
    /// 恒久記録の追い出し順(failures のうち permanentAt 非 nil のもの)
    private var failedOrder: [String] = []
    private let failedCountLimit = 4096
    private let failureTTL: Duration

    /// 生成(ソース展開・PDF レンダリング)の同時実行ゲート。セルの .task は
    /// 可視セル数ぶん一斉に生成要求するため(自動グリッドで最大 60 超)、
    /// 絞らないと多数の PDF 文書の並列レンダリングが暴走して一時失敗や
    /// チラつきの churn を招く。ディスクキャッシュ命中は生成ではないので
    /// ゲートを通らない。表示中ページの読み込みは本ゲートと無関係(不飢餓)
    private let generationGate = SourceReadGate(limit: 4)

    private let diskWriter: DeferredImageWriter
    private let diskWrite: DeferredImageWriter.Write
    private let diskRoot: URL

    init(diskRoot: URL? = nil, failureTTL: Duration = .seconds(300),
         byteLimit: Int = 96 << 20,
         pressure: any MemoryPressureProviding = MemoryPressureMonitor.shared,
         center: NotificationCenter = .default,
         diskWriter: DeferredImageWriter = .shared,
         diskWrite: @escaping DeferredImageWriter.Write = ThumbnailCache.writeToDisk) {
        self.diskWriter = diskWriter
        self.diskWrite = diskWrite
        self.diskRoot = diskRoot ?? FileManager.default
            .userDomainDirectory(.cachesDirectory)
            .appendingPathComponent("jp.coo.cooViewer/Thumbnails-v2")
        self.failureTTL = failureTTL
        configuredByteLimit = max(1, byteLimit)
        self.byteLimit = MemoryBudgetPolicy.effectiveLimit(
            configured: configuredByteLimit, level: pressure.memoryPressureLevel)
        let observation = MemoryPressureObservation(center: center)
        pressureObservation = observation
        // 通知は圧迫源の utility キューで届くので actor へ跳び、跳んだ後に現在値を読む
        observation.setHandler({ [weak self] provider in
            Task { await self?.applyMemoryPressure(from: provider) }
        }, provider: pressure)
    }

    /// actor へ跳んだ後に現在値を読み、遅れて届いた処理も最新の段階を適用する。
    func applyMemoryPressure(from provider: any MemoryPressureProviding) {
        applyMemoryPressure(provider.memoryPressureLevel)
    }

    /// 圧迫段階の変化: メモリ層の実効上限を置き直し、下げたときはそこまで追い出す。
    /// normal への復帰は上限を戻すだけで埋め直さない(設計書 §5)
    func applyMemoryPressure(_ level: MemoryPressureLevel) {
        byteLimit = MemoryBudgetPolicy.effectiveLimit(configured: configuredByteLimit, level: level)
        if level != .normal { evictIfNeeded() }
    }

    /// 生成中の共有タスクと待ち手数(重複要求は同じ生成を待つ)。
    ///
    /// 正しさの要は**生成タスクの完了時自己退去**(generationFinished、
    /// generationID 照合)。task.value は生成クロージャ(markFailed →
    /// generationFinished を含む)の完了後にしか再開しないため、
    /// 「エントリが inFlight に現存する ⇒ タスクは未完了」が不変条件になり、
    /// 完了済みタスク(特に失敗の nil)へ後続要求が合流し続ける残留は
    /// 構造的に起きない。旧実装はこの保証がなく、withTaskCancellationHandler が
    /// ハンドラを外した直後にキャンセルが着地すると解放が双方スキップされ、
    /// 完了済みタスクが waiters>0 のまま残留するレースがあった(「開き直しても
    /// 欠けたまま」として実地で顕在化。cooViewer-dq9/yhl)。
    ///
    /// waiters の減算は onCancel(非構造化 Task)による退場だけが実質担い、
    /// 完了後の waiterDeparted 呼び出しは上記不変条件により常に no-op
    /// (エントリは既に自己退去済み)。departed トークンは通知の交錯・重複に
    /// 対する多重防御で、waiters が負に振れないことを保証する。旧世代の
    /// 遅延通知は task 同一性 / generationID 照合で無害化される(キー再利用後の
    /// 新世代を壊さない)。generationFinished を「冗長」とみなして外すと
    /// 旧バグが再発するので注意。変更時はこの説明を更新すること
    private struct InFlight {
        let task: Task<CGImage?, Never>
        /// 完了時の自己退去の照合用(タスク自身はクロージャ内から参照できない)
        let generationID: UUID
        var waiters: Int
        /// 退場済み待ち手のトークン(重複退場の防止。エントリと共に消える)
        var departed: Set<UUID> = []
    }

    private var inFlight: [String: InFlight] = [:]

    /// 今セッションでディスクフォルダの更新日時を押し上げ済みの本(bookKey)。
    /// trimDiskCache は本フォルダの mtime で期限判定するが、読み取り(ディスク
    /// ヒット)は mtime を更新しないため、全ページがキャッシュ済みの愛読書が
    /// 保持日数(既定30日)経過で丸ごと削除され全再生成になっていた
    /// (cooViewer-1f0)。読み始めた本を1回だけ触って保持する。キャッシュ
    /// フォルダは常にローカル Caches 配下なので setAttributes は安価
    private var diskFreshenedBooks: Set<String> = []

    /// メモリ → ディスク → 生成の順で取得する。
    /// urgent: 可視セル・ホバープレビューなど「いま画面に見えている」要求。
    /// 生成タスク自体を userInitiated で起動し、1 段目 generationGate の優先
    /// レーンと 2 段目 FolderSource.readGate(currentPriority 推論)の双方で
    /// 対話レーンに入る。先読み(±3 画面)の行列を追い越す — 自動グリッドでは
    /// 1 画面のセル数が大きく、FIFO だけだと可視セルが見えない画面の先読みの
    /// 後ろに並ばされ、収束まで欠けて見えるため。既存生成への合流はレーンを
    /// 変えない(作成時のみ有効)
    func thumbnail(for entry: PageEntry, in source: any BookSource,
                   bookKey: String, targetPixelSize: Int = defaultTargetPixelSize,
                   urgent: Bool = false) async -> CGImage? {
        // この本を今セッションで初めて触ったら、ディスクの本フォルダの更新日時を
        // now に押し上げる(読み取りは mtime を更新しないため、trimDiskCache の
        // 期限判定で愛読書が削除されるのを防ぐ。cooViewer-1f0)。フォルダが無い本
        // (未生成・保護コンテンツ)は setAttributes が失敗して無害(生成時に
        // フォルダ mtime が付く)
        if diskFreshenedBooks.insert(bookKey).inserted {
            let bookDirectory = Self.diskDirectory(for: bookKey, under: diskRoot)
            try? FileManager.default.setAttributes(
                [.modificationDate: Date()],
                ofItemAtPath: bookDirectory.path)
        }
        // 目標解像度をバケットへ。キャッシュ(メモリ/ディスク/inFlight)は解像度別、
        // 失敗台帳は解像度非依存(failKey)にする — でないとズームで px が変わると
        // 2-strike 昇格がリセットされ、壊れページを別解像度で再挑戦し続ける(vbv)
        let px = Self.resolutionBucket(forTarget: targetPixelSize)
        let key = "\(bookKey)/\(entry.id)@\(px)"
        let failKey = "\(bookKey)/\(entry.id)"
        if let hit = memory[key] {
            touch(key)
            return hit
        }
        // 恒久記録済みのページは期限内なら再挑戦しない(プレースホルダのまま)。
        // 期限切れは勘定ごと赦して再挑戦させる
        if let record = failures[failKey], let at = record.permanentAt {
            guard ContinuousClock.now - at >= failureTTL else { return nil }
            failures.removeValue(forKey: failKey)
            if let index = failedOrder.firstIndex(of: failKey) {
                failedOrder.remove(at: index)
            }
        }

        let waiterID = UUID()
        let task: Task<CGImage?, Never>
        if let running = inFlight[key], !running.task.isCancelled {
            // 進行中の生成に合流(キャンセル済みには合流せず作り直す)
            task = running.task
            inFlight[key]?.waiters += 1
        } else {
            let fileURL = Self.diskDirectory(for: bookKey, under: diskRoot)
                .appendingPathComponent("\(entry.id)@\(px).heic")
            // detached: セル側(SwiftUI .task)のキャンセルにもこの actor の
            // 文脈にも縛られない独立タスクとして生成する。先読み(非 urgent)は
            // utility に落とし、ソースの読み取りゲートで表示中ページの読み込み
            // (userInitiated)に道を譲る(低速媒体でのページ表示停滞の防止)。
            // 可視セル(urgent)は生成タスク自体を userInitiated で起動する:
            // 内側の読み取りゲートでも可視セルを対話列へ入れる。Book の未昇格の先読みは
            // utility の背面列に入り、表示が合流したものだけが昇格ハンドルで対話列へ移る。
            // 可視セルの基底優先度は床なので、優先度継承によって背面列へ落ちない(設計書 §5、§7.3)。
            let gate = generationGate
            let writer = diskWriter
            let write = diskWrite
            let writeGeneration = writer.generation
            let generationID = UUID()
            let generation = Task.detached(
                priority: urgent ? .userInitiated : .utility) {
                let image = await Self.loadOrGenerate(
                    entry: entry, source: source, fileURL: fileURL, gate: gate,
                    urgent: urgent, maxPixelSize: px, writer: writer,
                    write: write, writeGeneration: writeGeneration)
                // 失敗の記録は生成タスク自身が行う = 1 生成 1 カウント。
                // 待ち手側で数えると、同じ失敗生成を待つ待ち手の数だけ
                // 二重カウントされ、1 回の失敗で恒久記録へ昇格してしまう。
                // キャンセルされた生成は数えない(次の要求で作り直される)。
                // 台帳は解像度非依存キー(failKey)で(vbv)
                if image == nil, !Task.isCancelled {
                    await self.markFailed(failKey)
                }
                // 完了したタスクは合流先から必ず外す(InFlight のコメント参照)
                await self.generationFinished(key: key, generationID: generationID)
                return image
            }
            task = generation
            inFlight[key] = InFlight(task: generation, generationID: generationID,
                                     waiters: 1)
        }

        let image = await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            Task {
                await self.waiterDeparted(key: key, task: task, id: waiterID,
                                          cancelGeneration: true)
            }
        }
        // キャンセルの有無に関わらず必ず一度呼ぶ(トークンで冪等)
        waiterDeparted(key: key, task: task, id: waiterID, cancelGeneration: false)
        if let image {
            // 成功したページの失敗勘定は消す(一時失敗→成功の積み上がりで恒久
            // 記録に達しないように)。台帳は解像度非依存キー(vbv)
            failures.removeValue(forKey: failKey)
            store(image, for: key)
        }
        return image
    }

    /// 待ち手の退場(キャンセル通知 or 完了後)。トークンで一度だけ数え、
    /// 生成中(キャンセル通知経路)に全員去っていたら生成をキャンセルする
    /// (実行前ならソース側の checkCancellation で脱落し、実行中なら完走して
    /// キャッシュに残る)。完了後経路では生成は既に終わっているので
    /// キャンセルせず登録だけ整理する
    private func waiterDeparted(key: String, task: Task<CGImage?, Never>,
                                id: UUID, cancelGeneration: Bool) {
        guard var entry = inFlight[key], entry.task == task,
              !entry.departed.contains(id) else { return }
        entry.departed.insert(id)
        entry.waiters -= 1
        if entry.waiters <= 0 {
            if cancelGeneration { task.cancel() }
            inFlight[key] = nil
        } else {
            inFlight[key] = entry
        }
    }

    /// 生成完了時の自己退去。完了済みタスクが inFlight に残って、以後の要求が
    /// 古い結果(特に失敗の nil)へ合流し続けるのを構造的に防ぐ
    private func generationFinished(key: String, generationID: UUID) {
        guard inFlight[key]?.generationID == generationID else { return }
        inFlight[key] = nil
    }

    /// 旧形式(PNG)のキャッシュディレクトリを丸ごと削除する(起動時に一度)。
    /// キャッシュは使い捨て可能なので変換はせず作り直す
    nonisolated static func removeLegacyCacheDirectory() {
        let legacy = FileManager.default
            .userDomainDirectory(.cachesDirectory)
            .appendingPathComponent("jp.coo.cooViewer/Thumbnails")
        try? FileManager.default.removeItem(at: legacy)
    }

    /// bookKey を diskRoot 直下の単一ディレクトリ URL へ写像する。
    /// 既に安全な単一パス要素(Book.cacheKey の SHA-256 や短いキー)は互換のまま使い、
    /// '/' を含む EPUB/合本パスや 200 バイト超の長いキーは SHA-256 の平坦名に畳む
    /// (ENAMETOOLONG 回避・trimDiskCache のネスト漏れ修正・Caches 配下の生パス露出防止)。
    nonisolated static func diskDirectory(for bookKey: String, under root: URL) -> URL {
        if !bookKey.isEmpty, bookKey != ".", bookKey != "..",
           !bookKey.contains("/"), !bookKey.contains("\0"),
           bookKey.utf8.count <= 200 {
            return root.appendingPathComponent(bookKey, isDirectory: true)
        }
        return root.appendingPathComponent("k-" + sha256Hex(bookKey), isDirectory: true)
    }

    private nonisolated static func sha256Hex(_ text: String) -> String {
        let digest = SHA256.hash(data: Data(text.utf8))
        let hexDigits: [UInt8] = Array("0123456789abcdef".utf8)
        var bytes = [UInt8](repeating: 0, count: 64)
        var index = 0
        for byte in digest {
            bytes[index] = hexDigits[Int(byte >> 4)]
            bytes[index + 1] = hexDigits[Int(byte & 0x0F)]
            index += 2
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    /// 古い本のディスクキャッシュを回収する(起動時に呼ぶ)。
    /// actor の直列実行を塞がないよう detached の utility タスクで走査する。
    nonisolated func trimDiskCache(olderThanDays days: Int) async {
        let root = diskRoot
        await Task.detached(priority: .utility) {
            let cutoff = Date().addingTimeInterval(-Double(days) * 86400)
            guard let children = try? FileManager.default.contentsOfDirectory(
                at: root, includingPropertiesForKeys: [.contentModificationDateKey]
            ) else { return }
            for child in children {
                let values = try? child.resourceValues(forKeys: [.contentModificationDateKey])
                if let date = values?.contentModificationDate, date < cutoff {
                    try? FileManager.default.removeItem(at: child)
                }
            }
        }.value
    }

    /// 検証用: メモリキャッシュの枚数(バイト予算 LRU の追い出し確認。vbv)
    func debugMemoryCount() -> Int { memory.count }
    /// 検証用: メモリ層の使用量と実効上限(圧迫段階の適用確認)
    func debugMemoryUsage() -> (bytes: Int, limit: Int) { (totalCost, byteLimit) }

    /// 検証用: 内部状態の要約(--dump-thumbnail-stats。欠けセルの原因判別)
    func debugStats() async -> String {
        let gate = await generationGate.debugCounts()
        let promoted = failures.filter { $0.value.permanentAt != nil }
        let counting = failures.filter { $0.value.permanentAt == nil }
        var lines = [
            "memory=\(memory.count) inFlight=\(inFlight.count)",
            "failures: counting=\(counting.count) promoted=\(promoted.count)",
            "gate: active=\(gate.active) queued=\(gate.queued)",
        ]
        for (key, record) in promoted.sorted(by: { $0.key < $1.key }).prefix(40) {
            lines.append("  promoted \(key) count=\(record.count)")
        }
        for (key, record) in counting.sorted(by: { $0.key < $1.key }).prefix(40) {
            lines.append("  counting \(key) count=\(record.count)")
        }
        return lines.joined(separator: "\n")
    }

    // MARK: - 内部

    private func touch(_ key: String) {
        if let index = order.firstIndex(of: key) {
            order.remove(at: index)
            order.append(key)
        }
    }

    private func markFailed(_ key: String) {
        var record = failures[key] ?? FailureRecord()
        record.count += 1
        // 失敗記録そのものの肥大も防ぐ(精度より安全側: あふれたら未昇格の
        // 勘定がリセットされるだけで、恒久記録側は保たれる)
        if failures.count > failedCountLimit * 2 {
            failures = failures.filter { $0.value.permanentAt != nil }
        }
        if record.count >= 2, record.permanentAt == nil {
            record.permanentAt = ContinuousClock.now
            failedOrder.append(key)
            while failedOrder.count > failedCountLimit {
                failures.removeValue(forKey: failedOrder.removeFirst())
            }
        }
        failures[key] = record
    }

    /// バイト予算 LRU への格納(cooViewer-vbv。ImageResampler と同方針)。
    /// コストは bytesPerRow×height。予算超過分は古い順に破棄し、1 枚で超過しても
    /// 最後の 1 枚は残す(再生成の繰り返し防止)。失敗勘定の消去は呼び出し側で
    /// 解像度非依存キーに対して行う(ここでは触らない)
    private func store(_ image: CGImage, for key: String) {
        removeEntry(key)  // 置換時は旧コストを引いて順序も整える
        let cost = max(1, image.bytesPerRow * image.height)
        memory[key] = image
        costs[key] = cost
        totalCost += cost
        order.append(key)
        evictIfNeeded()
    }

    private func evictIfNeeded() {
        while totalCost > byteLimit, order.count > 1 {
            removeEntry(order[0])
        }
    }

    private func removeEntry(_ key: String) {
        guard memory[key] != nil else { return }
        memory.removeValue(forKey: key)
        totalCost -= costs.removeValue(forKey: key) ?? 0
        if let index = order.firstIndex(of: key) { order.remove(at: index) }
    }

    /// ディスク読取 → ソース生成 → 保存の予約(actor 状態に触れない。設計書 §5)。
    /// パスワード付き書庫はディスク層を素通りしメモリのみで扱う(下記)。
    private static func loadOrGenerate(entry: PageEntry, source: any BookSource,
                                       fileURL: URL, gate: SourceReadGate,
                                       urgent: Bool, maxPixelSize: Int, writer: DeferredImageWriter,
                                       write: @escaping DeferredImageWriter.Write,
                                       writeGeneration: UUID) async -> CGImage? {
        // 実行に入る前にキャンセル済みなら何もしない(遠いページの早期破棄)。
        // ソース呼び出しが始まった後は完走させてキャッシュに残す
        guard !Task.isCancelled else { return nil }
        // パスワード付き書庫の復号済みページを平文でディスクに残さない(CWE-312)。
        // 保護コンテンツを含むソースはディスク層(読み取りも書き込みも)を素通り
        // させ、生成物は呼び出し元のメモリキャッシュにだけ載せる。判定は
        // isEncrypted ではなく containsProtectedContent — コレクション内の
        // 暗号化 zip・非暗号化書庫内の暗号化ネスト・解錠後の PDF は最上位の
        // isEncrypted が false になるため(SuperRes キャッシュと同じ判定に揃える)。
        // キャンセル判定の後に一度だけ await するので、キャンセル意味論も
        // ホットパスの await 回数も変えない。
        let protected = await source.containsProtectedContent()
        if !protected, let pending = writer.image(at: fileURL) { return alignedForDisplay(pending) }
        if !protected,
           let data = try? Data(contentsOf: fileURL),
           let image = try? ImageDecoding.decode(data) {
            return alignedForDisplay(image)
        }
        // 実生成(ソース展開・レンダリング)だけを全体ゲートで絞る。
        // 行列へ入る前と待機中の両方で取消しを受け付ける。
        guard !Task.isCancelled else { return nil }
        // 可視セル要求は優先レーン。1 段目(このゲート)は明示レーンで指定し、
        // 2 段目(source 内の FolderSource.readGate、currentPriority 推論)は
        // 生成タスクを urgent 時 userInitiated で起動することで対話レーンへ寄せる
        // (:131 参照。ここで明示レーンにするだけでは 2 段目で背面に落ちる)
        guard await gate.acquire(interactive: urgent) else { return nil }
        let image: CGImage?
        if Task.isCancelled {
            image = nil
        } else {
            image = try? await PageRequestIntent.$isThumbnail.withValue(true) {
                try await source.image(for: entry, maxPixelSize: maxPixelSize)
            }
        }
        await gate.release()
        guard let image else { return nil }
        let aligned = alignedForDisplay(image)
        if !protected {
            writer.enqueue(aligned, at: fileURL, generation: writeGeneration, write: write)
        }
        return aligned
    }

    /// HEIC の復号行が 16 バイト境界でなければ、同じプロファイルで行だけを揃える。
    /// 設計書 §5: ディスク命中時も主スレッドでの Core Animation コピーを避ける。
    nonisolated static func alignedForDisplay(_ image: CGImage) -> CGImage {
        guard image.bytesPerRow % 16 != 0, !DisplayColorTarget.preservesHDR(image) else { return image }
        return DisplayColorTarget.draw(image, width: image.width, height: image.height,
                                       space: image.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB)!) ?? image
    }

    /// 一時パスだけに符号化し、公開と取消は保存係が管理する(設計書 §5、§7.3)。
    nonisolated static func writeToDisk(_ image: CGImage, at fileURL: URL) throws {
        guard let destination = CGImageDestinationCreateWithURL(
            fileURL as CFURL, UTType.heic.identifier as CFString, 1, nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        let options = [kCGImageDestinationLossyCompressionQuality: 0.75] as CFDictionary
        CGImageDestinationAddImage(destination, image, options)
        guard CGImageDestinationFinalize(destination) else { throw CocoaError(.fileWriteUnknown) }
    }
}
