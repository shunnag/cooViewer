import Foundation

/// 次スプレッドの事前リサンプル(先読み)の量を決めるポリシー(設計書 §5)。
/// ページ数の固定上限と、表示サイズ×枚数のメモリ予算の小さい方を採る。
/// 結果は ImageResampler の LRU に載るため、予算は LRU の上限
/// (物理メモリの 1/5・最大 12GB)より一回り小さくして、表示中スプレッド
/// やルーペ超解像を追い出さないようにする
enum PreresamplePolicy {
    /// 設計書 §5: 起動・ジャンプ時の不要な GPU 計算を抑え、最大 4 見開きを先行する。
    static let maxPages = 8
    /// 遅い媒体の I/O 待ちを吸収するデコードの深さは、リサンプルの枚数と分ける。
    static let maxDecodePages = 64

    /// 先行リサンプルの枚数上限(設計書 §5)。
    /// ML 品質(強/最高)は 1 ページ数秒の GPU / Neural Engine 計算のため、通常でも
    /// 次の 2 見開き(最大 4 ページ)に留める。省エネ時は次の見開きだけで、
    /// 非 ML は左右ペアの予測揺れを含め最大 4 ページ、ML は見開き 1 組ぶんの 2 ページ。
    static func pageLimit(usesML: Bool, conserveEnergy: Bool) -> Int {
        switch (usesML, conserveEnergy) {
        case (false, false): maxPages
        case (false, true), (true, false): 4
        case (true, true): 2
        }
    }

    /// 単ページの連続でも先行時間を制限するため、枚数に加えて見開き数も絞る(設計書 §5)。
    static func spreadLimit(usesML: Bool, conserveEnergy: Bool) -> Int {
        if conserveEnergy { return 1 }
        return usesML ? 2 : 4
    }

    /// 実行計画。見開き数と枚数の両方の上限を守る(設計書 §5)。
    /// 見開きは分割しない: 枚数予算に収まらない見開きは片側だけ先読みせず丸ごと落として
    /// 打ち切る(Book.predictedAdjacentSpreads と同じ規則。片側だけ鮮明になるめくりを避ける)
    static func spreadsToProcess(_ predicted: [[Int]], usesML: Bool, conserveEnergy: Bool) -> [[Int]] {
        var remaining = pageLimit(usesML: usesML, conserveEnergy: conserveEnergy)
        return Array(predicted.prefix(spreadLimit(usesML: usesML, conserveEnergy: conserveEnergy))
            .prefix { spread in
                guard spread.count <= remaining else { return false }
                remaining -= spread.count
                return true
            })
    }

    /// メモリ予算(バイト)。物理メモリの 1/8、上限 4GB。
    /// 設計書 §5: 通常の非 ML は枚数だけを絞り、バイト予算と LRU は従来どおり保つ。
    /// ML・省エネの予算も従来の 4/64・2/64 のままにする。
    /// メモリ圧迫中はリサンプル LRU の実効上限と同じ係数(1/2・1/4)で縮め、先読み結果が
    /// 下がった LRU に収まらず互いに追い出し合うのを防ぐ
    /// 既定値は持たない: 省略すると実際の先読み(ML・省エネで 4/2 ページ)と食い違う
    /// 計画を黙って作れてしまうため、呼び出し側に毎回明示させる
    static func byteBudget(physicalMemory: UInt64, usesML: Bool, conserveEnergy: Bool,
                           memoryPressure: MemoryPressureLevel) -> Int {
        let normal = min(4 << 30, Int(clamping: physicalMemory / 8))
        let divisor = usesML ? (conserveEnergy ? 32 : 16) : (conserveEnergy ? 16 : 1)
        let scaled = normal / divisor
        return MemoryBudgetPolicy.effectiveLimit(configured: scaled, level: memoryPressure)
    }

    /// bytesPerPage(表示ピクセルサイズの RGBA バイト数)から、予算内で
    /// 先行リサンプルしてよいページ数を返す(1...maxPages)
    static func pageBudget(bytesPerPage: Int, physicalMemory: UInt64,
                           usesML: Bool, conserveEnergy: Bool,
                           memoryPressure: MemoryPressureLevel) -> Int {
        guard bytesPerPage > 0 else { return 1 }
        let budget = byteBudget(physicalMemory: physicalMemory, usesML: usesML,
                                conserveEnergy: conserveEnergy, memoryPressure: memoryPressure)
        return min(pageLimit(usesML: usesML, conserveEnergy: conserveEnergy),
                   max(1, budget / bytesPerPage))
    }

    // MARK: - 実行可否(ウインドウの可視性・アプリの前面性)

    /// 事前リサンプルの実行モード(設計書 §5)。
    enum Mode: Equatable {
        /// ウインドウが見えていなければ始めず、進行中の SR は次のタイル境界で止める(設計書 §5)。
        case paused
        /// 省エネ扱い(次の見開きだけ)。見えてはいるがアプリが非前面、または省エネ条件
        case conserving
        case normal
    }

    /// 可視でなければ常に停止。前面でない間は見えていても省エネ扱いにし、他アプリで
    /// 作業中の GPU / Neural Engine の長時間占有を避ける。
    static func mode(windowVisible: Bool, appActive: Bool, conserveEnergy: Bool) -> Mode {
        guard windowVisible else { return .paused }
        return conserveEnergy || !appActive ? .conserving : .normal
    }

    // MARK: - デコード先読み(PageCache 側)の深さ

    /// デコード先読み(進行方向)のページ数。
    /// 「リサンプル先読み+4」(事前リサンプルが常にデコード済みへ命中し、
    /// I/O と ML 計算が直列化しない深さ)と「PageCache 予算の 1/3 に収まる
    /// 深さ」(現スプレッド・戻り分・ルーペの余裕を残す)の大きい方を採り、
    /// 媒体別下限(SSD 12/HDD 16/ネットワーク 20)〜maxDecodePages に丸める。
    /// 網点処理の要求があるとき、または高速ローカル(SSD)では予算の項を使わない:
    /// 高速ローカルはランダムアクセスが十分速く、小さなページで上限 64 まで押し上げても
    /// ジャンプ時の不要な先読みデコードとメモリ消費を増やすだけのため(cooViewer-dku0、設計書 §5)。
    /// 低速ディスク・ネットワーク媒体は I/O 待ち吸収のため従来どおり予算の項を活かす。
    static func decodeAhead(resamplePages: Int, decodedPageBytes: Int,
                            pageCacheByteLimit: Int, mediaFloor: Int,
                            conserveEnergy: Bool = false, printAppearance: Bool = false,
                            isFastLocal: Bool = false) -> Int {
        let byBudget = decodedPageBytes > 0 && !printAppearance && !isFastLocal
            ? pageCacheByteLimit / 3 / decodedPageBytes : 0
        let wanted = max(resamplePages + 4, byBudget)
        let normal = min(maxDecodePages, max(mediaFloor, wanted))
        return conserveEnergy ? max(2, normal / 2) : normal
    }

    /// 網点処理の要求があるときのデコード先読みの並列幅の上限(設計書 §5)
    static let printAppearanceDecodeWidth = 4

    /// デコード先読みの並列幅。置き場所の速度の値(1 以上)をそのまま使い、網点処理の要求があるときは
    /// 4 までに絞る: エンジンは 1 ページずつ処理するので、それより多く並べてもデコード済みのページが
    /// エンジンを待って溜まるだけになるため(設計書 §5)
    static func decodeWidth(mediaConcurrency: Int, printAppearance: Bool) -> Int {
        let width = max(1, mediaConcurrency)
        return printAppearance ? min(width, printAppearanceDecodeWidth) : width
    }

    /// デコード先読み(逆方向)。戻り読みの体感用に進行方向の 1/4(3...16)
    static func decodeBehind(ahead: Int) -> Int {
        min(16, max(3, ahead / 4))
    }

    /// デコード先読みの前後の深さ(設計書 §5)。
    /// 進行方向は decodeAhead で、高速ローカル(SSD)と判定した媒体だけ予算の項を使わない
    /// (cooViewer-dku0)。逆方向は SSD でも予算の項を含めた進行方向から 1/4(3...16)を
    /// 求める(2.0b57 と同じ値): リサイズ・ズーム・回転・ルーペ・画質変更の後に戻り読み
    /// すると原画が要るため、SSD で後方の保持を 3 ページまで減らすと 4 ページ目以降を
    /// 毎回デコードし直し、solid 書庫では逐次展開をやり直すことになる。
    /// 判定できなかった媒体(.unknown。適応チューニング OFF を含む)は 2.0b57 どおり
    /// 進行方向にも予算の項を使う
    static func decodeDepth(resamplePages: Int, decodedPageBytes: Int,
                            pageCacheByteLimit: Int, mediaFloor: Int,
                            conserveEnergy: Bool, printAppearance: Bool,
                            mediaClass: MediaProfile.MediaClass) -> (ahead: Int, behind: Int) {
        func ahead(isFastLocal: Bool) -> Int {
            decodeAhead(resamplePages: resamplePages, decodedPageBytes: decodedPageBytes,
                        pageCacheByteLimit: pageCacheByteLimit, mediaFloor: mediaFloor,
                        conserveEnergy: conserveEnergy, printAppearance: printAppearance,
                        isFastLocal: isFastLocal)
        }
        return (ahead(isFastLocal: mediaClass == .fastLocal),
                decodeBehind(ahead: ahead(isFastLocal: false)))
    }
}
