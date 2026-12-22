extension Sequence where Element == UInt8 {
    /// バイト列の小文字 16 進表記。SHA-256 の表記は本の状態・サムネイル・超解像のファイル名や
    /// 履歴キーになるため、桁数と小文字を変えると保存済みのデータを見失う(仕様書 §7、設計書 §5)。
    /// 1 バイトずつ書式化せず表を引き、要約ごとの一時文字列を作らない
    var lowercaseHex: String {
        let digits: [UInt8] = Array("0123456789abcdef".utf8)
        var characters: [UInt8] = []
        characters.reserveCapacity(underestimatedCount * 2)
        for byte in self {
            characters.append(digits[Int(byte >> 4)])
            characters.append(digits[Int(byte & 0x0F)])
        }
        return String(decoding: characters, as: UTF8.self)
    }
}
