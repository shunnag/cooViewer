import Foundation
import KaitoKit
import os

/// 書庫の読み込みと展開を actor 内へ閉じ込める最小境界(設計書 §2.4)。
/// 非スレッド安全な実体は `ArchiveSource` または展開係の actor が一つずつ所有する。
protocol ArchiveEngine: AnyObject {
    func numberOfEntries() -> Int32
    func name(ofEntry index: Int32) -> String?
    func contents(ofEntry index: Int32) -> Data?
    /// 失敗理由を保ったまま展開する。パスワード検証のプローブが、読み取り失敗
    /// (`KaitoError.io` 等)と誤パスワードを区別するために使う(cooViewer-3tfd)。
    /// 既定は `contents(ofEntry:)` の nil を「見つからない」として投げる
    func readContents(ofEntry index: Int32) throws -> Data
    /// 展開結果をメモリに溜めず、所有者だけが読めるファイルへ書いて書いたバイト数を返す。byteLimit を
    /// 超えると分かれば nil を返す。失敗の理由は `readContents(ofEntry:)` と同じ。fileURL に現れるのは
    /// 最後まで検証できた内容だけで、それ以外では何も残さない(設計書 §2.4、cooViewer-b4xr.9)
    func extract(entry index: Int32, to fileURL: URL, byteLimit: Int64) throws -> Int64?
    /// 展開後サイズ。サイズ不明または無効な番号では `Int64.max` を返す。
    func uncompressedSize(ofEntry index: Int32) -> Int64
    func entryHasSize(_ index: Int32) -> Bool
    func entryIsDirectory(_ index: Int32) -> Bool
    func entryIsEncrypted(_ index: Int32) -> Bool
    func isEncrypted() -> Bool
    func setPassword(_ password: String)
    func solidGroup(ofEntry index: Int32) -> Int32
    /// 入力と解析済み一覧を共有し、独立した復号位置を持つエンジンを返す(設計書 §5)。
    func reopened() -> sending (any ArchiveEngine)?
    /// 展開係の実行予算で複製する。呼出しは主書庫を所有する actor 内に限る(設計書 §5、§7.3)。
    func reopened(role: ArchiveReaderRole) throws -> sending (any ArchiveEngine)?
    func discardDecodedState()
}

extension ArchiveEngine {
    func reopened() -> sending (any ArchiveEngine)? { nil }
    func reopened(role: ArchiveReaderRole) throws -> sending (any ArchiveEngine)? { nil }
    func discardDecodedState() {}
    /// nil しか返せないエンジン(テストの偽エンジン)向けの既定。環境要因ではない
    /// エラーにして、プローブの分類では従来どおり誤パスワード側に落とす
    func readContents(ofEntry index: Int32) throws -> Data {
        guard let data = contents(ofEntry: index) else {
            throw KaitoError.notFound("entry \(index)")
        }
        return data
    }
    /// 逐次に読めないエンジン(テストの偽エンジン)向けの既定。
    func extract(entry index: Int32, to fileURL: URL, byteLimit: Int64) throws -> Int64? {
        let data = try readContents(ofEntry: index)
        guard Int64(data.count) <= byteLimit else { return nil }
        try data.write(to: fileURL, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
        return Int64(data.count)
    }
}

/// 設定・CLI・監査で共通の識別子。保存値との互換のため文字列形式を維持する。
enum ArchiveEngineKind: String, CaseIterable, Sendable {
    case kaitokit

    var displayName: String {
        switch self {
        case .kaitokit: "KaitoKit"
        }
    }
}

/// 主書庫と展開係では、同時に抱える復号処理の予算を分ける(設計書 §5)。
enum ArchiveReaderRole: Sendable, Equatable {
    case primary
    case extractor(poolSize: Int)
}

extension PowerPolicy {
    /// KaitoKit の復号並列数へ同じ方針を写す(設計書 §5)。KaitoKit は reader の open 時に
    /// 評価して固定するため、開いている書庫には次に開いたときから反映する。
    var decodePowerPolicy: DecodePowerPolicy {
        switch self {
        case .lowPowerModeOrThermal: .reduceInLowPowerModeOrThermalPressure
        case .lowPowerModeOnly: .reduceInLowPowerMode
        case .alwaysFullSpeed: .alwaysUseAllCores
        }
    }
}

/// 自動並列数・物理メモリ・メモリ圧迫段階・電力方針は open 時点の値を入力する純関数
/// (設計書 §5)。明示値を使う展開係もこの値から導き、アプリ側の省エネ判定と同じ
/// 方針(既定は低電力モードまたは温度圧迫 serious / critical)で絞る。
/// 開いた reader は KaitoKit が設定を固定するため、電力方針と同じく以後の open から反映する。
struct ArchiveDecodeBudget: Sendable, Equatable {
    let decodeThreads: Int?
    let parallelDecodeMemory: UInt64
    let powerPolicy: DecodePowerPolicy

    /// 主書庫の先行復号予算の下限・上限(展開係はその半分)。
    static let minimumPrimaryDecodeMemory: UInt64 = 64 << 20
    static let maximumPrimaryDecodeMemory: UInt64 = 256 << 20

    init(role: ArchiveReaderRole, automaticThreads: Int,
         physicalMemory: UInt64, memoryPressure: MemoryPressureLevel,
         powerPolicy: PowerPolicy) {
        self.powerPolicy = powerPolicy.decodePowerPolicy
        switch role {
        case .primary:
            decodeThreads = nil
        case .extractor(let poolSize):
            let auto = max(1, automaticThreads)
            // 2 を下限にして RAR5 先行復号・7z LZMA2 分割並列を維持する。
            // 自動値が 1 の機械では 1 とし、主書庫と同じ電力制約を守る。
            decodeThreads = min(auto, max(2, auto / max(1, poolSize)))
        }
        parallelDecodeMemory = Self.parallelDecodeMemory(
            role: role, physicalMemory: physicalMemory, memoryPressure: memoryPressure)
    }

    /// 先行復号の保持予算(開いた書庫ごと。設計書 §5)。
    /// 主書庫 = clamp(物理メモリ / 64, 64 MiB, 256 MiB)、展開係はその半分。
    /// - 上限 256 MiB は 16 GB でちょうど到達するので、16 GB 以上の Mac は従来の
    ///   256 / 128 MiB のまま(主 256 + 展開係最大 6×128 ≒ 1 GiB / 書庫)。
    /// - 1/64 にすると書庫 1 つの合計(主 + 6 展開係 = 主の 4 倍)が物理メモリの 1/16 に
    ///   収まる: 8 GB では 128 + 6×64 = 512 MiB で、ページキャッシュ 15%・リサンプル 1/5
    ///   と合わせても OS とほかのアプリに半分以上を残せる。
    /// - 下限 64 MiB は RAR5 / 7z solid ストリームの先行復号が数ページぶん働く最小量
    ///   (これ未満では展開係の並列が待ちばかりになる)。
    /// - 圧迫中に開く reader はキャッシュと同じ 1/2・1/4 の係数で更に絞る。
    ///   予算は復号処理ごとに適用されるため厳密な上限ではない(KaitoKit の仕様)。
    static func parallelDecodeMemory(role: ArchiveReaderRole, physicalMemory: UInt64,
                                     memoryPressure: MemoryPressureLevel) -> UInt64 {
        let primary = min(maximumPrimaryDecodeMemory,
                          max(minimumPrimaryDecodeMemory, physicalMemory / 64))
        let configured = switch role {
        case .primary: primary
        case .extractor: primary / 2
        }
        return UInt64(MemoryBudgetPolicy.effectiveLimit(
            configured: Int(clamping: configured), level: memoryPressure))
    }

    func readerOptions(lazyLocalHeaders: Bool) -> ReaderOptions {
        // メタデータは名前で除外するため、開くたびの副ファイル検査を省く(設計書 §2.4、§5)。
        ReaderOptions(limits: ReadLimits(parallelDecodeMemory: parallelDecodeMemory),
                      lazyLocalHeaders: lazyLocalHeaders,
                      appleDoublePolicy: .expose,
                      decodeThreads: decodeThreads, decodePowerPolicy: powerPolicy)
    }
}

/// ネイティブ API を既存の nil/false 契約へ収める(設計書 §2.4、§5)。
final class KaitoKitEngine: ArchiveEngine {
    private var reader: ArchiveReader
    private let limits: ReadLimits
    private let input: Input
    private var options: ReaderOptions
    private var quickOpenRecoveryAttempted = false
    private static let lazyLocalHeaders = OSAllocatedUnfairLock(initialState: true)

    private enum Input: Sendable {
        case file(String, ArchiveQuickOpenPolicy.Identity?)
        case data(Data)

        var identity: ArchiveQuickOpenPolicy.Identity? {
            if case .file(_, let identity) = self { return identity }
            return nil
        }

        var identityForLookup: ArchiveQuickOpenPolicy.Identity? {
            guard case .file(let path, let identity) = self else { return nil }
            return identity ?? ArchiveQuickOpenPolicy.identityForOpen(path: path)
        }

        var identityForMismatch: ArchiveQuickOpenPolicy.Identity? {
            guard case .file(let path, let identity) = self else { return nil }
            return identity ?? ArchiveQuickOpenPolicy.Identity(path: path)
        }

        func open(options: ReaderOptions) throws -> sending ArchiveReader {
            switch self {
            case .file(let path, _):
                try ArchiveReader.open(url: URL(fileURLWithPath: path), options: options)
            case .data(let data):
                try ArchiveReader.open(data: data, options: options)
            }
        }
    }

    /// 電力状態・電力方針と同じく、物理メモリと圧迫段階も open 時点の値を固定する(設計書 §5)。
    static func options(role: ArchiveReaderRole, defaults: UserDefaults = .standard) -> ReaderOptions {
        let powerPolicy = PowerStateMonitor.shared.powerPolicy
        var options = ArchiveDecodeBudget(
            role: role,
            automaticThreads: ReaderOptions.automaticDecodeThreads(
                powerPolicy: powerPolicy.decodePowerPolicy),
            physicalMemory: ProcessInfo.processInfo.physicalMemory,
            memoryPressure: MemoryPressureMonitor.shared.memoryPressureLevel,
            powerPolicy: powerPolicy)
            .readerOptions(lazyLocalHeaders: defaultZipLazyLocalHeaders)
        // 解析結果と solid 状態を維持し、未使用 FD だけをプロセス共通の LRU で制限する。
        options.fileAccessPolicy = .bounded
        options.rar5QuickOpenPolicy = ArchiveQuickOpenPolicy.isEnabled(defaults: defaults)
            ? .highLatencyInput : .never
        return options
    }

    private init(reader: ArchiveReader, input: Input, options: ReaderOptions) {
        self.reader = reader
        self.input = input
        self.options = options
        self.limits = options.limits
    }

    private convenience init(input: Input, options: ReaderOptions) throws {
        var options = options
        if let identity = input.identity, ArchiveQuickOpenPolicy.isDistrusted(identity) {
            options.rar5QuickOpenPolicy = .never
        }
        try self.init(reader: input.open(options: options), input: input, options: options)
    }

    convenience init(file path: String, options: ReaderOptions) throws {
        try self.init(input: .file(path, ArchiveQuickOpenPolicy.identityForOpen(path: path)), options: options)
    }

    convenience init(data: Data, options: ReaderOptions) throws {
        try self.init(input: .data(data), options: options)
    }

    /// 生成窓口は errno を保持する。理由を捨てて nil にする下の init? は、成否だけを見るテスト向けに残す。
    static func open(file path: String, role: ArchiveReaderRole, password: String? = nil,
                     bookResources: ArchiveBookResources? = nil) throws -> KaitoKitEngine {
        var opts = Self.options(role: role)
        opts.password = password
        opts.keyDerivationScope = bookResources?.keys
        opts.solidHistoryBudget = bookResources?.solidHistory
        return try KaitoKitEngine(file: path, options: opts)
    }

    static func open(data: Data, role: ArchiveReaderRole, password: String? = nil,
                     bookResources: ArchiveBookResources? = nil) throws -> KaitoKitEngine {
        var opts = Self.options(role: role)
        opts.password = password
        opts.keyDerivationScope = bookResources?.keys
        opts.solidHistoryBudget = bookResources?.solidHistory
        return try KaitoKitEngine(data: data, options: opts)
    }

    convenience init?(file path: String, role: ArchiveReaderRole) {
        do { try self.init(file: path, options: Self.options(role: role)) }
        catch { return nil }
    }

    convenience init?(data: Data, role: ArchiveReaderRole) {
        do { try self.init(data: data, options: Self.options(role: role)) }
        catch { return nil }
    }

    private func entry(at index: Int32) -> ArchiveEntry? {
        guard index >= 0, reader.entries.indices.contains(Int(index)) else { return nil }
        return reader.entries[Int(index)]
    }

    func numberOfEntries() -> Int32 { Int32(exactly: reader.entries.count) ?? .max }

    func name(ofEntry index: Int32) -> String? {
        guard let entry = entry(at: index) else { return nil }
        guard entry.kind == .directory else { return entry.name }
        var name = entry.name
        while name.last == "/" || name.last == "\\" { name.removeLast() }
        return name
    }

    func contents(ofEntry index: Int32) -> Data? {
        try? readContents(ofEntry: index)
    }

    /// 従来の nil 条件(無効な番号・未設定パスワード)も KaitoError で表す
    func readContents(ofEntry index: Int32) throws -> Data {
        try retryingWithoutQuickOpen { try readAll(readableEntry(at: index)) }
    }

    func extract(entry index: Int32, to fileURL: URL, byteLimit: Int64) throws -> Int64? {
        try retryingWithoutQuickOpen { try writeAll(readableEntry(at: index), to: fileURL, byteLimit: byteLimit) }
    }

    private func retryingWithoutQuickOpen<Value>(_ read: () throws -> Value) throws -> Value {
        do { return try read() }
        catch {
            guard options.rar5QuickOpenPolicy != .never, !quickOpenRecoveryAttempted,
                  ArchiveQuickOpenPolicy.isVerificationMismatch(error) else { throw error }
            quickOpenRecoveryAttempted = true
            if let identity = input.identityForMismatch { ArchiveQuickOpenPolicy.distrust(identity) }
            let (replacement, safeOptions) = try readerWithoutQuickOpen()
            reader = replacement
            options = safeOptions
            // 再試行は一度だけ。同じ一覧と確認できた通常索引の reader に限る。
            return try read()
        }
    }

    private func readableEntry(at index: Int32) throws -> ArchiveEntry {
        guard let entry = entry(at: index) else { throw KaitoError.notFound("entry \(index)") }
        guard !entry.isEncrypted || reader.password != nil else { throw KaitoError.passwordRequired }
        return entry
    }

    /// reopen は未検証の一覧と不一致の状態も共有するため、元の入力から解析し直す。
    /// 一覧が違うと既存のページ番号が別の本文を指すので、差し替えず壊れページに留める。
    private func readerWithoutQuickOpen() throws -> sending (ArchiveReader, ReaderOptions) {
        var safeOptions = options
        safeOptions.rar5QuickOpenPolicy = .never
        safeOptions.password = reader.password
        let replacement = try input.open(options: safeOptions)
        guard replacement.entries.count == reader.entries.count,
              zip(replacement.entries, reader.entries).allSatisfy({
                  $0.name == $1.name && $0.uncompressedSize == $1.uncompressedSize
              }) else {
            throw KaitoError.malformed("RAR5 quick-open listing does not match the archive listing")
        }
        return (replacement, safeOptions)
    }

    /// 互換層と同じ確保上限・256 KiB 単位・宣言サイズ不足時の失敗を保つ。
    /// サイズ不明の場合も、上限を確かめてから結果バッファを増やす(設計書 §2.4)。
    private func readAll(_ entry: ArchiveEntry) throws -> Data {
        let stream = try reader.streamForRandomAccess(entry)
        if let declaredSize = entry.uncompressedSize {
            guard declaredSize <= limits.maxInMemorySize,
                  let size = Int(exactly: declaredSize) else {
                throw KaitoError.limitExceeded("in-memory entry size")
            }
            var result = Data(count: size)
            try result.withUnsafeMutableBytes { storage in
                var written = 0
                while written < size {
                    let upperBound = min(size, written + 256 * 1_024)
                    let count = try stream.read(into: UnsafeMutableRawBufferPointer(
                        rebasing: storage[written..<upperBound]))
                    guard count > 0 else { throw KaitoError.truncated }
                    written += count
                }
            }
            return result
        }
        var result = Data()
        result.reserveCapacity(Int(min(limits.maxInMemorySize, 256 * 1_024)))
        var buffer = [UInt8](repeating: 0, count: 256 * 1_024)
        while true {
            let count = try buffer.withUnsafeMutableBytes { try stream.read(into: $0) }
            guard count > 0 else { break }
            let (nextSize, overflow) = UInt64(result.count).addingReportingOverflow(UInt64(count))
            guard !overflow, nextSize <= limits.maxInMemorySize else {
                throw KaitoError.limitExceeded("in-memory entry size")
            }
            result.append(contentsOf: buffer[..<count])
        }
        return result
    }

    /// readAll と同じ読み取り単位・宣言サイズ不足時の失敗で、読んだ分から順にファイルへ書く。メモリには
    /// 載せないが、開ける子の範囲を変えないよう maxInMemorySize の上限も同じに保つ。CRC や認証の判定は
    /// 最後の読み取りで出るため別名で書き、読み切ったときだけ正式な名前にする。別名は長いエントリ名から
    /// 作らない(設計書 §2.4、cooViewer-b4xr.9)。
    private func writeAll(_ entry: ArchiveEntry, to fileURL: URL, byteLimit: Int64) throws -> Int64? {
        let declaredSize = entry.uncompressedSize
        let limit = UInt64(max(0, byteLimit))
        // solid の stream は開くだけで手前のエントリを復号しうるため、収まらないと分かる子は開く前に断る。
        if let declaredSize, declaredSize <= limits.maxInMemorySize, declaredSize > limit { return nil }
        let stream = try reader.streamForRandomAccess(entry)
        if let declaredSize, declaredSize > limits.maxInMemorySize {
            throw KaitoError.limitExceeded("in-memory entry size")
        }
        let partialPath = fileURL.deletingLastPathComponent()
            .appendingPathComponent("\(UUID().uuidString).partial", isDirectory: false).path
        let descriptor = Darwin.open(partialPath, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        let output = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var isComplete = false
        defer { if !isComplete { unlink(partialPath) } }
        let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: 256 * 1_024, alignment: 16)
        defer { buffer.deallocate() }
        var written: UInt64 = 0
        while written < declaredSize ?? .max {
            try Task.checkCancellation()
            let wanted = Int(min(UInt64(buffer.count), (declaredSize ?? .max) - written))
            let count = try stream.read(into: UnsafeMutableRawBufferPointer(rebasing: buffer[..<wanted]))
            guard count > 0 else {
                if declaredSize != nil { throw KaitoError.truncated }
                break
            }
            // 1 回は 256 KiB 以下で、上限の判定を毎回通るため加算は溢れない。
            written += UInt64(count)
            guard written <= limits.maxInMemorySize else { throw KaitoError.limitExceeded("in-memory entry size") }
            guard written <= limit else { return nil }
            try output.write(contentsOf: Data(bytesNoCopy: buffer.baseAddress!, count: count, deallocator: .none))
        }
        try output.close()
        // 再試行では、前の試行の子がまだ同じ名前のファイルを読んでいることがある。中身を書き換えず名前だけ差し替える。
        guard rename(partialPath, fileURL.path) == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        isComplete = true
        return Int64(written)
    }

    func uncompressedSize(ofEntry index: Int32) -> Int64 {
        guard let size = entry(at: index)?.uncompressedSize else { return .max }
        return Int64(exactly: size) ?? .max
    }
    func entryHasSize(_ index: Int32) -> Bool { entry(at: index)?.uncompressedSize != nil }
    func entryIsDirectory(_ index: Int32) -> Bool { entry(at: index)?.kind == .directory }
    func entryIsEncrypted(_ index: Int32) -> Bool { entry(at: index)?.isEncrypted ?? false }
    func isEncrypted() -> Bool { reader.entries.contains { $0.isEncrypted } }
    func setPassword(_ password: String) { reader.password = password }
    func solidGroup(ofEntry index: Int32) -> Int32 {
        guard let group = entry(at: index)?.solidGroup else { return -1 }
        return Int32(exactly: group) ?? -1
    }

    func reopened() -> sending (any ArchiveEngine)? {
        // 別の展開係が不一致を検出した後の複製も、不信任の索引を引き継がない。
        if let identity = input.identityForLookup, ArchiveQuickOpenPolicy.isDistrusted(identity),
           options.rar5QuickOpenPolicy != .never {
            guard let (replacement, safeOptions) = try? readerWithoutQuickOpen() else { return nil }
            return KaitoKitEngine(reader: replacement, input: input, options: safeOptions)
        }
        guard !quickOpenRecoveryAttempted || options.rar5QuickOpenPolicy == .never else { return nil }
        guard let reopened = try? reader.reopen() else { return nil }
        return KaitoKitEngine(reader: reopened, input: input, options: options)
    }

    func reopened(role: ArchiveReaderRole) throws -> sending (any ArchiveEngine)? {
        // 不信任となった Quick Open の一覧を別の係へ広めず、通常の生成窓口で解析し直す(設計書 §2.4)。
        if let identity = input.identityForLookup, ArchiveQuickOpenPolicy.isDistrusted(identity),
           options.rar5QuickOpenPolicy != .never { return nil }
        guard !quickOpenRecoveryAttempted || options.rar5QuickOpenPolicy == .never else { return nil }
        var executionOptions = Self.options(role: role)
        // KaitoKit の reopen(options:) は開いた時点と異なるパスワード指定を拒否し、
        // 元のパスワードを自動継承する。ヘッダ暗号化書庫で開いた時点の password だけ引き継ぐ。
        executionOptions.keyDerivationScope = options.keyDerivationScope
        executionOptions.solidHistoryBudget = options.solidHistoryBudget
        executionOptions.password = options.password
        // 設計書 §5 の展開係予算と open 時点の電力・入力遅延方針を適用する。
        // lazyLocalHeaders や rar5QuickOpenPolicy も設定変更で異なり得るが、reopen は変更を許さない。
        // その場合は例外を呼出し側で受け、ArchiveEngineFactory の生成窓口へ戻す(設計書 §7.5)。
        let reopened = try reader.reopen(options: executionOptions)
        return KaitoKitEngine(reader: reopened, input: input, options: executionOptions)
    }

    /// 全画像のスプール後は、末尾の非画像 entry のため残った solid 状態も解放する。
    /// 不変の一覧・索引・入力は共有し、再解析やファイルの全読み直しは行わない。
    func discardDecodedState() {
        switch reader.format {
        case .sevenZip, .rar:
            if let reopened = try? reader.reopen() { reader = reopened }
        default: break
        }
    }

    // 開いた reader の設定は固定し、変更は以後の open へ反映する(設計書 §7.5)。
    static var defaultZipLazyLocalHeaders: Bool { lazyLocalHeaders.withLock { $0 } }
    static func setDefaultZipLazyLocalHeaders(_ enabled: Bool) {
        lazyLocalHeaders.withLock { $0 = enabled }
    }
}

/// Display and extraction workers from the same book share both budgets.
struct ArchiveBookResources: Sendable {
    let keys = ArchiveKeyDerivationScope()
    var solidHistory: ParallelDecodeMemoryBudget?
}

/// KaitoKit の生成窓口。テストでは open 失敗や列挙失敗を注入できる。
/// クロージャは不変で、生成した非スレッド安全な実体を呼び出し側 actor が所有する。
struct ArchiveEngineFactory: Sendable {
    typealias PasswordFileOpener = @Sendable (String, ArchiveReaderRole, String?) throws
        -> (any ArchiveEngine)?
    typealias PasswordDataOpener = @Sendable (Data, ArchiveReaderRole, String?) throws
        -> (any ArchiveEngine)?

    private(set) var bookResources: ArchiveBookResources?
    let openFileWithPassword: PasswordFileOpener
    let openDataWithPassword: PasswordDataOpener

    init(openFileWithPassword: @escaping PasswordFileOpener,
         openDataWithPassword: @escaping PasswordDataOpener) {
        self.openFileWithPassword = openFileWithPassword
        self.openDataWithPassword = openDataWithPassword
    }

    static let live = ArchiveEngineFactory(bookResources: nil)

    /// A book's display, spool, nested and fallback readers share one memory-only budget.
    static func forBook() -> ArchiveEngineFactory {
        let bytes = MemoryBudgetPolicy.effectiveLimit(configured: 8 << 20,
            level: MemoryPressureMonitor.shared.memoryPressureLevel)
        let budget = ParallelDecodeMemoryBudget(capacity: UInt64(bytes))
        return ArchiveEngineFactory(bookResources: ArchiveBookResources(solidHistory: budget))
    }

    /// A plain inner archive extracted from an encrypted ancestor inherits its parent's privacy.
    func forContents(sensitive: Bool) -> Self {
        guard sensitive, var resources = bookResources, resources.solidHistory != nil else { return self }
        resources.solidHistory = nil
        return Self(bookResources: resources)
    }

    private init(bookResources: ArchiveBookResources?) {
        self.init(
            openFileWithPassword: { path, role, password in
                try KaitoKitEngine.open(file: path, role: role, password: password, bookResources: bookResources)
            },
            openDataWithPassword: { data, role, password in
                try KaitoKitEngine.open(data: data, role: role, password: password, bookResources: bookResources)
            }
        )
        self.bookResources = bookResources
    }
}

/// mmap→file 再試行の回数と最後のエラーをプロセス内で保持する。
/// デバッグ表示では複数の本を開いた実行全体の累積値を使う(設計書 §2.4)。
enum ArchiveEngineDiagnostics {
    struct Snapshot: Sendable, Equatable {
        let mmapRetryCount: Int
        let lastError: String?
    }

    private struct State {
        var mmapRetryCount = 0
        var lastError: String?
    }

    private static let state = OSAllocatedUnfairLock(initialState: State())

    /// mmap の解析失敗から file 入口を再試行した回数と理由を記録する。
    static func recordRetry(message: String) {
        state.withLock {
            $0.mmapRetryCount += 1
            $0.lastError = message
        }
    }

    /// 終端の open・列挙失敗は再試行回数を増やさずに記録する。
    static func recordError(message: String) {
        state.withLock { $0.lastError = message }
    }

    static func snapshot() -> Snapshot {
        state.withLock {
            Snapshot(mmapRetryCount: $0.mmapRetryCount,
                     lastError: $0.lastError)
        }
    }

    /// XCTest ごとにプロセス累積値を分離するためのテスト専用リセット。
    static func resetForTesting() {
        state.withLock { $0 = State() }
    }
}

extension PasswordCheck {
    /// プローブ展開の失敗を分類する(cooViewer-3tfd)。正否を判定できない環境要因・読取上限だけを
    /// unreadable にし、残りは従来どおり誤パスワード(rejected)として扱う。
    /// - `KaitoError.io`: FileByteSource の open/pread の errno(NAS/SMB の切断・
    ///   スリープ)。暗号化形式の復号経路から io は投げられない。
    /// - `CancellationError`: オープン取消。正否は判定できていない。
    /// - `KaitoError.limitExceeded`: 読取上限。パスワードの正否は判定できていない。
    ///
    /// KaitoKit の誤パスワード報告(各形式。rejected に落ちる根拠):
    /// - zip ZipCrypto: 検査値 1 byte の不一致は wrongPassword(ZipCrypto.swift)。誤通過時の
    ///   展開中の malformed / truncated / checksumMismatch も ZipPasswordAmbiguousDecompressor
    ///   が wrongPassword へ正規化する(ZipReader.swift 冒頭。不完全エントリは除く)。
    /// - zip WinZip AES: 検証値 2 byte の不一致と HMAC 不一致が wrongPassword(WinZipAES.swift)。
    ///   AE-1 の CRC 不一致だけは checksumMismatch。
    /// - RAR5: 検査値一致なら wrongPassword 確定(RAR5Crypto.swift)。検査値なし・不一致の
    ///   復号では RARPasswordAmbiguousDecompressor が malformed / truncated を、CRC・BLAKE2sp
    ///   不一致は mismatchIsWrongPassword が wrongPassword へ(RAR5Reader.swift、RAR5Integrity.swift)。
    /// - RAR4: 独立した検査値がなく、ヘッダ CRC 不一致・構造エラー・CRC 不一致を wrongPassword
    ///   へ正規化する(RAR4VolumeParser.swift、RAR4Reader.swift の checksumMismatchIsWrongPassword)。
    /// - 7z AES: 認証タグがないため、暗号化 folder の malformed / truncated / checksumMismatch を
    ///   wrongPasswordIfStructural が wrongPassword へ(SevenZipFolderPipeline.swift)。
    /// - StuffIt X / StuffIt 5: 検証値(2 byte / MD5 先頭 5 byte)の不一致が wrongPassword
    ///   (StuffItXCrypto.swift、StuffItCrypto.swift)。StuffIt X は検証値衝突時の展開失敗を
    ///   正規化しないため、誤パスワードが truncated / checksumMismatch のまま届き得る。
    ///
    /// truncated を unreadable にしない理由: 上記のとおり誤パスワード由来の truncated が
    /// StuffIt X(衝突)と WinZip AES(検証値衝突後の展開)で残り、KaitoKitEngine.readAll も
    /// 宣言サイズ不足を truncated で報告する。「誤パスワードからは生じない」と示せないため、
    /// 書き込み途中のファイル等で試行回数を消費する残余は受け入れて rejected に留める。
    static func classifyProbeFailure(_ error: Error) -> PasswordCheck {
        if error is CancellationError { return .unreadable }
        if case .io? = error as? KaitoError { return .unreadable }
        // 読取上限はパスワードの正否を示さないため、誤入力として再試行させない。
        if case .limitExceeded? = error as? KaitoError { return .limitExceeded }
        return .rejected
    }
}
