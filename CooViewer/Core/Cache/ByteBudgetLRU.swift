/// バイト予算で追い出す LRU の索引(設計書 §5)。PageCache・ImageResampler・ThumbnailCache が、
/// それぞれの隔離の中に一つずつ持つ。コストの数え方、実効上限とメモリ圧迫への追従は持ち主が決める。
struct ByteBudgetLRU<Key: Hashable, Value> {
    private var storage: [Key: (value: Value, cost: Int)] = [:]
    private var order: [Key] = []  // 末尾が最新(MRU)
    private(set) var totalCost = 0

    var count: Int { storage.count }

    func contains(_ key: Key) -> Bool { storage[key] != nil }

    /// 順序を変えずに見る。距離判定や再確認の走査で古いエントリを温めない。
    subscript(key: Key) -> Value? { storage[key]?.value }

    /// 命中したエントリを最新へ移して返す。
    mutating func touch(_ key: Key) -> Value? {
        guard let hit = storage[key] else { return nil }
        if let index = order.firstIndex(of: key) {
            order.remove(at: index)
            order.append(key)
        }
        return hit.value
    }

    /// 最新として入れる(同じキーは置き換える)。上限はここでは守らず、持ち主が続けて evict を呼ぶ。
    mutating func insert(_ value: Value, for key: Key, cost: Int) {
        remove(key)
        storage[key] = (value, cost)
        totalCost += cost
        order.append(key)
    }

    mutating func remove(_ key: Key) {
        guard let removed = storage.removeValue(forKey: key) else { return }
        totalCost -= removed.cost
        if let index = order.firstIndex(of: key) { order.remove(at: index) }
    }

    mutating func removeAll() {
        storage.removeAll()
        order.removeAll()
        totalCost = 0
    }

    /// 上限超過分を古い順に破棄する。1 件だけで超過する場合はその 1 件を残す(作り直しの繰り返しを防ぐ)。
    /// willEvict は実体を捨てる前に呼ぶ。外の索引が、もうないエントリを指す瞬間を作らないため。
    mutating func evict(to byteLimit: Int, willEvict: (Key) -> Void = { _ in }) {
        while totalCost > byteLimit, order.count > 1 {
            let oldest = order[0]
            willEvict(oldest)
            remove(oldest)
        }
    }
}
