import Foundation

/// 実行中の読み取りを止めず、アイドルの復号状態だけを解放する所有者。
protocol ArchiveDecodedStateOwner: AnyObject, Sendable {
    func releaseIdleDecodedState() async -> Bool
}

/// FD と別に、solid 辞書・展開係の保持を冊数から独立させる。
/// 最近の本は維持してページめくりを速くし、実行中のスプール・貸出中の係は触らない。
actor ArchiveDecodedStateCache {
    static let maximumIdleBooks = idleBookLimit()
    static let shared = ArchiveDecodedStateCache(limit: maximumIdleBooks)

    static func idleBookLimit(defaults: UserDefaults = .standard,
                              physicalMemory: UInt64 = ProcessInfo.processInfo.physicalMemory) -> Int {
        // 再現用の上限は起動引数だけから読み、保存済みの設定には影響させない。
        let arguments = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
        if let value = arguments["DecodedStateIdleBooks"],
           let limit = Int(String(describing: value)), limit >= 1 { return limit }
        return max(1, min(16, Int(physicalMemory / (8 << 30))))
    }

    private final class Reference: @unchecked Sendable {
        weak var owner: (any ArchiveDecodedStateOwner)?
        init(_ owner: any ArchiveDecodedStateOwner) { self.owner = owner }
    }
    private let limit: Int
    private var owners: [ObjectIdentifier: Reference] = [:]
    private var order: [ObjectIdentifier] = []

    init(limit: Int) { self.limit = max(1, limit) }

    /// 呼び出し側の所有寿命を延ばさずに利用を記録する。
    /// utility タスクが actor 待機中に強参照を握って deinit を遅延させるレースを防ぐ。
    nonisolated func scheduleRecordUse(_ owner: any ArchiveDecodedStateOwner, background: Bool = false) {
        let reference = Reference(owner)
        let key = ObjectIdentifier(owner)
        Task.detached(priority: .utility) {
            await self.recordUse(reference: reference, key: key, background: background)
        }
    }

    func recordUse(_ owner: any ArchiveDecodedStateOwner, background: Bool = false) async {
        await recordUse(reference: Reference(owner), key: ObjectIdentifier(owner), background: background)
    }

    private func recordUse(reference: Reference, key: ObjectIdentifier, background: Bool) async {
        guard reference.owner != nil else { return }
        order.removeAll { key in
            guard owners[key]?.owner == nil else { return false }
            owners[key] = nil
            return true
        }
        // 隣巻の準備は既存の読書順を変えない。空きがなければ、読書中の巻より先に隣の復号器を手放す。
        if background, owners[key] != nil { return }
        order.removeAll { $0 == key }
        owners[key] = reference
        if background { order.insert(key, at: 0) }
        else { order.append(key) }
        // 忙しい本しかないときも一巡で戻る。次の利用完了で再び解放を試す。
        var attempts = order.count
        while order.count > limit, attempts > 0 {
            attempts -= 1
            let candidate = order.removeFirst()
            // 古い本が全て使用中でも、今読んだ本の solid 状態を捨てない。
            if candidate == key, !background {
                order.append(candidate)
                continue
            }
            guard let reference = owners.removeValue(forKey: candidate),
                  let old = reference.owner else { continue }
            if !(await old.releaseIdleDecodedState()), owners[candidate] == nil {
                // await 中の新しい利用を古い順序で上書きしない。
                owners[candidate] = reference
                order.append(candidate)
            }
            // いま再び使われ始めた隣巻は次の完了時に見直す。代わりに表示巻を追い出さない。
            if background { break }
        }
    }
}
