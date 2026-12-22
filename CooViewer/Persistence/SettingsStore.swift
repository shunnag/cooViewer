import AppKit
import PrintAppearanceKit

/// 型付き設定アクセス。キー名は旧実装(仕様書 §6.1)と同一で、
/// ドメイン jp.coo.cooViewer を引き継ぐため既存ユーザーの値がそのまま生きる。
@MainActor
final class SettingsStore {
    static let shared = SettingsStore()
    private let defaults: UserDefaults
    /// 電力方針の受け手。テストは隔離した監視器を渡し、共有の状態に触れない(設計書 §5)
    private let powerMonitor: PowerStateMonitor

    init(defaults: UserDefaults = .standard, powerMonitor: PowerStateMonitor = .shared) {
        self.defaults = defaults
        self.powerMonitor = powerMonitor
    }

    /// 揮発性既定値(旧 registerDefaults 相当。仕様書 §6.1)
    func registerDefaults() {
        defaults.register(defaults: [
            "ShowPageBar": true,
            "ShowNumber": true,
            "WheelSensitivity": 1.0,
            "CanScrollMode": 0,
            "PrevPageMode": 0,
            "OpenRecentLimit": Self.defaultOpenRecentLimit,
            "OpenLastFolder": true,
            "SingleSetting": 740,
            "SwipeToTurnPage": true,
            "FlipSwipeDirection": true,
            "GestureHUDEnabled": true,
            "SmartZoomEnabled": true,
            "ForceClickLoupe": true,
            "PasswordVaultEnabled": true,
            "PlayAnimatedImages": true,
            "ArchiveEngine": ArchiveEngineKind.kaitokit.rawValue,
            "RAR5QuickOpen": true,
            "EPUBPinchFontScale": true,
            "EPUBPageMargins": 1,
            "EPUBTheme": 0,                    // 0=システム / 1=ライト / 2=ダーク
            "EPUBForceReadableColors": true,   // 既定は読みやすさ優先
            // EPUB の脚注・組版・印刷ページ設定(cooViewer-oxr.32/.33/.38、
            // 設計書 §2.4)。旧キーを変えず、新設キーは安全側の既定値にする
            "EPUBFootnotePopover": true,
            "EPUBHidesFootnoteAsides": false,
            "EPUBLineHeightScale": 0.0,
            "EPUBLetterSpacing": 0,
            "EPUBParagraphSpacing": 0,
            "EPUBForceFont": false,
            "EPUBHidesRuby": false,
            "EPUBShowsPrintPage": false,
            // 網かけの表示の強さ(設計書 §5)。新設キーで、既定は 標準
            "HalftoneDisplayStrength": PrintAppearanceLevel.standard.rawValue,
        ])
    }

    var readMode: ReadMode {
        get { ReadMode(rawValue: defaults.integer(forKey: "ReadMode")) ?? .rightToLeftSpread }
        set { defaults.set(newValue.rawValue, forKey: "ReadMode") }
    }

    /// ComicInfo.xml の読み方向を尊重するか(既定オフ。cooViewer-4fi.4)。
    /// オンでも本ごとに保存された読み方向(ユーザーの明示設定)が最優先
    var respectComicInfoReadingDirection: Bool {
        get { defaults.bool(forKey: "RespectComicInfoReadingDirection") }
        set { defaults.set(newValue, forKey: "RespectComicInfoReadingDirection") }
    }

    /// ComicInfo.xml の見開き補助(DoublePage/FrontCover を単ページ扱い)を使うか
    /// (既定オフ。cooViewer-bt1)。オンでもユーザーの marks 指定が最優先
    var useComicInfoLayoutHints: Bool {
        get { defaults.bool(forKey: "UseComicInfoLayoutHints") }
        set { defaults.set(newValue, forKey: "UseComicInfoLayoutHints") }
    }

    var sortMode: SortMode {
        get { SortMode(rawValue: defaults.integer(forKey: "SortMode")) ?? .name }
        set { defaults.set(newValue.rawValue, forKey: "SortMode") }
    }

    /// 端超え動作(仕様書 §4.3.4)。値の意味は LoopPolicy だけが持つ
    var loopPolicy: LoopPolicy { LoopPolicy(storedValue: defaults.integer(forKey: "LoopCheck")) }

    /// 最終ページ復元(仕様書 §7.3): 0=確認/1=自動/2=無効
    var goToLastPageMode: Int { defaults.integer(forKey: "GoToLastPage") }

    var readSubFolder: Bool { defaults.bool(forKey: "ReadSubFolder") }
    var rememberBookSettings: Bool { defaults.bool(forKey: "RememberBookSettings") }
    var openLastFolder: Bool { defaults.bool(forKey: "OpenLastFolder") }
    var openRecentLimit: Int { defaults.integer(forKey: "OpenRecentLimit") }
    /// OpenRecentLimit の既定。未設定を自分で補う BookHistoryStore と設定画面も同じ値を使う
    static let defaultOpenRecentLimit = 10

    static let bookWindowSizeKey = "BookWindowSize"

    static func bookWindowSize(from value: String?) -> NSSize? {
        guard let value else { return nil }
        let size = NSSizeFromString(value)
        guard size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0
        else { return nil }
        return size
    }

    var bookWindowSize: NSSize? {
        Self.bookWindowSize(from: defaults.string(forKey: Self.bookWindowSizeKey))
    }

    /// 起動ウインドウ状態(設計書 §2.4)。0=常にウインドウ(既定)、
    /// 1=常に全画面、2=前回の状態。範囲外の保存値・入力値は 0 に戻す。
    var launchWindowMode: Int {
        get {
            let value = defaults.integer(forKey: "LaunchWindowMode")
            return (0...2).contains(value) ? value : 0
        }
        set { defaults.set((0...2).contains(newValue) ? newValue : 0, forKey: "LaunchWindowMode") }
    }

    /// 前回のネイティブ全画面状態(既定オフ。設計書 §2.4)。
    /// 旧 Fullscreen キー(1.x が読み書き、既定 YES。仕様書 §6.1)は読まない。
    /// 再利用すると 1.x の挙動を変え、旧ユーザーの初回「前回の状態」が
    /// 全て全画面になるため、新設キーだけで記録する。
    var lastWindowWasFullscreen: Bool {
        get { defaults.bool(forKey: "LastWindowWasFullscreen") }
        set { defaults.set(newValue, forKey: "LastWindowWasFullscreen") }
    }

    /// 起動設定と前回状態から全画面に入るかを決める純粋述語(設計書 §2.4)。
    static func entersFullscreenAtLaunch(mode: Int, lastWasFullscreen: Bool) -> Bool {
        switch mode {
        case 1: true
        case 2: lastWasFullscreen
        default: false
        }
    }

    /// 表示モード(仕様書 §3.2 fitScreenMode)。旧実装は永続化せず毎回 0 で
    /// 起動したが、新実装ではグローバル設定として保存する(仕様変更)。
    /// キー "FitMode" は新実装のみのキー(旧実装に同名キーは存在しない)
    var fitMode: ReaderFitMode {
        get { ReaderFitMode(rawValue: defaults.integer(forKey: "FitMode")) ?? .fitToScreen }
        set { defaults.set(newValue.rawValue, forKey: "FitMode") }
    }

    /// 見開きモードで先頭ページ(表紙)を単ページにする(新機能・既定オフ)
    var spreadCoverSingle: Bool {
        get { defaults.bool(forKey: "SpreadCoverSingle") }
        set { defaults.set(newValue, forKey: "SpreadCoverSingle") }
    }

    /// ページめくり効果(新設キー・既定なし)。0=なし/1=フェード/2=スライド/
    /// 3=ズームフェード/4=フリップ
    var pageTurnAnimation: PageTurnAnimation {
        get {
            PageTurnAnimation(rawValue: defaults.integer(forKey: "PageTurnAnimation"))
                ?? .none
        }
        set { defaults.set(newValue.rawValue, forKey: "PageTurnAnimation") }
    }

    /// 見開き判定しきい値×1000(0 は 740 に補正。仕様書 §6.1)
    var singleSetting: Int {
        let value = defaults.integer(forKey: "SingleSetting")
        return value == 0 ? PageLayout.defaultSingleSetting : value
    }

    var interpolation: ImageInterpolation {
        ImageInterpolation(rawValue: defaults.integer(forKey: "Interpolation"))
            ?? .systemDefault
    }

    /// ML 高画質化の処理段階(新設キー・既定なし。全ページ対象)。
    /// UI は renderQuality 経由で 0/3/4 のみ書くが、2.0b16 以前の
    /// 弱 1・中 2(CINoiseReduction)も従来どおり読める
    var noiseReductionLevel: NoiseReductionLevel {
        get {
            NoiseReductionLevel(rawValue: defaults.integer(forKey: "NoiseReductionLevel"))
                ?? .none
        }
        set { defaults.set(newValue.rawValue, forKey: "NoiseReductionLevel") }
    }

    /// ML 高画質化の適用範囲(新設キー・既定はメイン表示のみ)
    var noiseReductionScope: NoiseReductionScope {
        get {
            NoiseReductionScope(rawValue: defaults.integer(forKey: "NoiseReductionScope"))
                ?? .displayOnly
        }
        set { defaults.set(newValue.rawValue, forKey: "NoiseReductionScope") }
    }

    /// 描画品質(UI の「補間」5 段階)。実体は旧互換キー Interpolation
    /// (0-3 のまま。1.x と共有する設定に未知値を書かないため)と
    /// NoiseReductionLevel(ML 段階)の組合せへ分解して保存する。
    /// 読み出しは ML 段階を優先し、旧設定の Interpolation=2(低)は
    /// 標準として扱う(選択肢からは廃止)
    var renderQuality: RenderQuality {
        get {
            Self.renderQuality(interpolation: defaults.integer(forKey: "Interpolation"),
                               noiseReduction: defaults.integer(forKey: "NoiseReductionLevel"))
        }
        set {
            defaults.set(newValue.interpolationRawValue, forKey: "Interpolation")
            defaults.set(newValue.noiseReductionRawValue, forKey: "NoiseReductionLevel")
        }
    }

    /// 2 キーの保存値から描画品質を導く。未知の値は、その軸の既定として読む
    static func renderQuality(interpolation: Int, noiseReduction: Int) -> RenderQuality {
        let level: NoiseReductionLevel = NoiseReductionLevel(rawValue: noiseReduction) ?? .none
        switch level {
        case .maximum: return .mlSuperRes
        case .strong: return .mlDenoise
        case .none, .light, .medium: break  // 弱・中(旧設定)は基礎補間で表示
        }
        let base: ImageInterpolation = ImageInterpolation(rawValue: interpolation) ?? .systemDefault
        switch base {
        case .none: return .none
        case .high: return .high
        case .systemDefault, .low: return .standard
        }
    }

    /// 補間なし ⇔ 直前の品質を切り替える(直前が未保存なら「高」へ)。
    /// 旧実装の f キー相当。ML 段階も含めた描画品質単位でトグルする
    func toggleInterpolationNone() {
        if renderQuality == RenderQuality.none {
            let stored = defaults.object(forKey: "InterpolationBeforeNone") as? Int
            let restored = stored.flatMap { RenderQuality(rawValue: $0) }
            renderQuality = (restored == nil || restored == RenderQuality.none)
                ? .high : restored!
        } else {
            defaults.set(renderQuality.rawValue, forKey: "InterpolationBeforeNone")
            renderQuality = .none
        }
    }

    /// 網かけの表示(新設キー `HalftoneDisplayMode`。設計書 §5)。0 = スキャンのまま(既定)、
    /// 1 = 本の見え方に近づける。描画品質と同じく全体の設定で、本ごとの状態には入れない。
    /// 1.x はこのキーを読まない。未知の値は既定(切)として読み、書き戻さない
    var halftoneDisplayEnabled: Bool {
        get { defaults.integer(forKey: "HalftoneDisplayMode") == 1 }
        set { defaults.set(newValue ? 1 : 0, forKey: "HalftoneDisplayMode") }
    }

    /// 網かけの表示の強さ(新設キー `HalftoneDisplayStrength`)。0 = 控えめ、1 = 標準(既定)、2 = 強め。
    /// 未設定・未知の値は 標準 として読み、書き戻さない(引数ドメインの文字列も整数として読む)
    var halftoneDisplayStrength: PrintAppearanceLevel {
        get {
            guard defaults.object(forKey: "HalftoneDisplayStrength") != nil else { return .standard }
            return PrintAppearanceLevel(rawValue: defaults.integer(forKey: "HalftoneDisplayStrength")) ?? .standard
        }
        set { defaults.set(newValue.rawValue, forKey: "HalftoneDisplayStrength") }
    }

    /// 本のページ読み込みに渡す網点処理の段階。切っているときは nil(設計書 §5)
    var printAppearanceRequest: PrintAppearanceLevel? {
        halftoneDisplayEnabled ? halftoneDisplayStrength : nil
    }

    /// キー操作 55 の切り替え(設計書 §2.4)。強さは変えない。未知の保存値は切として読むので、入に変わる
    func toggleHalftoneDisplay() {
        halftoneDisplayEnabled.toggle()
    }

    /// ホイール動作(仕様書 §4.16)
    var canScrollMode: Int { defaults.integer(forKey: "CanScrollMode") }

    /// ホイールめくり閾値。0=無効(仕様書 §6.1)
    var wheelSensitivity: Double { defaults.double(forKey: "WheelSensitivity") }

    /// 縦ホイールめくりの有効判定。水平スワイプの設定とは独立(仕様書 §6.1)。
    var wheelPageTurnsEnabled: Bool { Self.wheelPageTurnsEnabled(sensitivity: wheelSensitivity) }

    nonisolated static func wheelPageTurnsEnabled(sensitivity: Double) -> Bool {
        sensitivity > 0
    }

    /// 前ページ復帰時の初期位置: 0=ページ先頭/1=ページ末尾
    var prevPageMode: Int { defaults.integer(forKey: "PrevPageMode") }

    var slideshowDelay: Double { defaults.double(forKey: "SlideshowDelay") }

    /// 2 本指スワイプ(システムの「ページ間をスワイプ」相当)でページを前後する
    var swipeToTurnPage: Bool { defaults.bool(forKey: "SwipeToTurnPage") }

    /// スワイプページめくりの向きを反転する(既定オン。オフで導入時の向き)
    var flipSwipeDirection: Bool { defaults.bool(forKey: "FlipSwipeDirection") }

    /// ドラッグジェスチャの方向 HUD(既定オン。新実装のみのキー、設計書 §2.4)。
    /// メニューと設定「操作」ペインの両方から切り替える(§7.5)
    var gestureHUDEnabled: Bool {
        get { defaults.bool(forKey: "GestureHUDEnabled") }
        set { defaults.set(newValue, forKey: "GestureHUDEnabled") }
    }

    /// 2 本指ダブルタップのスマートズーム(既定オン。設計書 §2.4)
    var smartZoomEnabled: Bool { defaults.bool(forKey: "SmartZoomEnabled") }

    /// トラックパッド深押しでルーペをトグル(既定オン。設計書 §2.4)
    var forceClickLoupe: Bool { defaults.bool(forKey: "ForceClickLoupe") }

    /// 保存したパスワードで自動解錠(既定オン。オフは照会停止のみで
    /// 保存データは消さない。設計書 §2.4 パスワードマネージャー)
    var passwordVaultEnabled: Bool {
        get { defaults.bool(forKey: "PasswordVaultEnabled") }
        set { defaults.set(newValue, forKey: "PasswordVaultEnabled") }
    }

    /// パスワードダイアログの「保存」チェックボックスの記憶(既定オフ=
    /// 保存はユーザーの明示チェックから。変更したら次回に引き継ぐ)
    var passwordVaultSaveByDefault: Bool {
        get { defaults.bool(forKey: "PasswordVaultSaveByDefault") }
        set { defaults.set(newValue, forKey: "PasswordVaultSaveByDefault") }
    }

    /// アニメーション画像(GIF/WebP 等)を再生する(既定オン)
    var playAnimatedImages: Bool { defaults.bool(forKey: "PlayAnimatedImages") }

    /// ルーペの一辺 pt(仕様書 §4.10 LoupeSize。0/未設定は 150 に補正)
    var loupeSize: Double {
        let value = defaults.double(forKey: "LoupeSize")
        return value <= 0 ? 150 : value
    }

    /// ルーペ倍率(仕様書 §4.10 LoupeRate)。新実装の意味論は「表示中コンテンツの
    /// 何倍か」で、旧既定 1.0(ピクセル等倍相当)は新意味論では等倍=無意味になるため、
    /// 未設定(0)時の既定を 2.0 に変更する(仕様変更)。
    var loupeRate: Double {
        get {
            let value = defaults.double(forKey: "LoupeRate")
            return value <= 0 ? 2.0 : value
        }
        set { defaults.set(newValue, forKey: "LoupeRate") }
    }

    var showPageBar: Bool {
        get { defaults.bool(forKey: "ShowPageBar") }
        set { defaults.set(newValue, forKey: "ShowPageBar") }
    }

    var showNumber: Bool {
        get { defaults.bool(forKey: "ShowNumber") }
        set { defaults.set(newValue, forKey: "ShowNumber") }
    }

    /// ページキャッシュ上限(バイト)。既定は物理メモリの 15%(上限 16GB)。
    /// 高度な設定 ON のときのみ、"PageCacheMegabytes"(隠しキー・MB 直指定)
    /// > メモリ%指定 の順で上書きできる。OFF では他の高度設定と同様、
    /// 明示指定は無視して常に標準の動きへ戻る。
    /// 旧 ImageCache(枚数)は廃止(設計書「キャッシュ・先読み設計」)。
    var pageCacheByteLimit: Int {
        let physical = Int(clamping: ProcessInfo.processInfo.physicalMemory)
        if advancedSettingsEnabled {
            let megabytes = defaults.integer(forKey: "PageCacheMegabytes")
            if megabytes > 0 { return megabytes * 1024 * 1024 }
            // 指定パーセントをそのまま使う(16GB 上限は適用しない)
            return physical / 100 * advancedMemoryPercent
        }
        // 標準時の上限。15% がこれに達するのは 107GB 超の構成のみで、
        // 実質はメモリ圧迫トリムに任せる安全弁
        return min(16 * 1024 * 1024 * 1024,
                   physical / 100 * ReadingResourceDefaults.memoryPercent)
    }

    // MARK: - 高度な設定(新設。設定タブ「高度」)

    /// マスタースイッチ。OFF の間は下記アクセサすべてが既定値を返す
    var advancedSettingsEnabled: Bool {
        defaults.bool(forKey: "AdvancedSettingsEnabled")
    }

    /// ページキャッシュに使う物理メモリの割合(%)
    var advancedMemoryPercent: Int {
        advancedInt("AdvancedMemoryPercent",
                    default: ReadingResourceDefaults.memoryPercent, in: 5...50)
    }

    /// 進行方向の先読みページ数
    var prefetchAheadCount: Int {
        advancedInt("AdvancedPrefetchAhead",
                    default: ReadingResourceDefaults.prefetchAhead, in: 2...64)
    }

    /// 逆方向の先読みページ数(0 で無効)
    var prefetchBehindCount: Int {
        advancedInt("AdvancedPrefetchBehind",
                    default: ReadingResourceDefaults.prefetchBehind, in: 0...16)
    }

    /// 表示用デコードの長辺上限(px)。原寸表示・ルーペには影響しない
    var displayPixelCap: Int {
        advancedInt("AdvancedDisplayPixelCap",
                    default: ReadingResourceDefaults.displayPixelCap, in: 2048...8192)
    }

    /// 書庫のローカル一時展開(スプール)の合計サイズ上限
    var archiveSpoolSizeLimit: Int64 {
        Int64(advancedInt("AdvancedSpoolLimitGB",
                          default: ReadingResourceDefaults.spoolLimitGB, in: 1...64)) << 30
    }

    /// 巻末の残りページ数がこの値以内になったら次の本を事前準備(0 で無効)
    var prepareNextBookPages: Int {
        advancedInt("AdvancedPrepareNextBookPages",
                    default: ReadingResourceDefaults.prepareNextBookPages, in: 0...20)
    }

    /// サムネイルのディスクキャッシュ保持日数
    var thumbnailCacheDays: Int {
        advancedInt("AdvancedThumbnailCacheDays",
                    default: ReadingResourceDefaults.thumbnailCacheDays, in: 1...365)
    }

    /// 本の置き場所の速度(内蔵 SSD/USB-HDD/ネットワーク)に応じて
    /// 読み込み・キャッシュ構築を自動調整する(既定 ON。設計書 キャッシュ節)。
    /// OFF では従来の固定動作(unknown プロファイル)になる。
    /// 高度設定で明示した値(先読み枚数・スプール方針)は常に自動より優先
    var adaptiveMediaTuning: Bool {
        get {
            defaults.object(forKey: "AdaptiveMediaTuning") == nil
                ? true : defaults.bool(forKey: "AdaptiveMediaTuning")
        }
        set { defaults.set(newValue, forKey: "AdaptiveMediaTuning") }
    }

    /// 保存されている書庫エンジンの選択。実装は KaitoKit のみなので、旧 `"xadmaster"` 等の
    /// 未知値も KaitoKit へ写像する。旧版との往復で選択が残るよう、保存値は書き戻さない
    /// (読み取り専用。設計書 §2.4)。
    var archiveEngine: ArchiveEngineKind {
        defaults.string(forKey: "ArchiveEngine")
            .flatMap(ArchiveEngineKind.init(rawValue:)) ?? .kaitokit
    }

    /// ZIP のローカルヘッダをデータ取得時まで遅延する(既定 ON)。
    /// KaitoKit は初期化中に解析方針を固定するため、保存と同時にクラス
    /// 既定値へ反映し、次に生成されるパーサから切り替える。
    var zipLazyLocalHeaders: Bool {
        get {
            defaults.object(forKey: "ZipLazyLocalHeaders") == nil
                ? true : defaults.bool(forKey: "ZipLazyLocalHeaders")
        }
        set {
            defaults.set(newValue, forKey: "ZipLazyLocalHeaders")
            KaitoKitEngine.setDefaultZipLazyLocalHeaders(newValue)
        }
    }

    /// 起動時、書庫生成より先に保存値(未設定なら ON)を KaitoKit へ渡す。
    func applyArchiveParserSettings() {
        KaitoKitEngine.setDefaultZipLazyLocalHeaders(zipLazyLocalHeaders)
    }

    /// 省エネに入る条件の方針(新設キー `PowerPolicy`、rawValue 文字列。設計書 §5)。
    /// 未設定・未知の値は従来どおりの既定。保存と同時に監視器(既定は PowerStateMonitor.shared)へ流し込み、
    /// 先読み・事前リサンプル・展開係・EPUB の画面外処理は即時に、KaitoKit の復号並列数は
    /// 次に開く書庫から従う。旧版との往復で選択が残るよう、未知値は書き戻さない
    var powerPolicy: PowerPolicy {
        get {
            defaults.string(forKey: "PowerPolicy")
                .flatMap(PowerPolicy.init(rawValue:)) ?? .default
        }
        set {
            defaults.set(newValue.rawValue, forKey: "PowerPolicy")
            powerMonitor.powerPolicy = newValue
        }
    }

    /// 起動時、本や書庫を開くより先に保存値を監視器へ渡す。
    func applyPowerPolicy() {
        powerMonitor.powerPolicy = powerPolicy
    }

    /// 書庫スプールの方針(高度設定の三択)。
    /// automatic=メディア速度で判断 / always=常に展開 / never=展開しない。
    /// マスタースイッチ OFF の間は automatic
    enum SpoolPolicy: Int {
        case automatic = 0
        case always = 1
        case never = 2

        var override: Bool? {
            switch self {
            case .automatic: nil
            case .always: true
            case .never: false
            }
        }
    }

    var archiveSpoolPolicy: SpoolPolicy {
        SpoolPolicy(rawValue: advancedInt(
            "AdvancedSpoolPolicy", default: 0, in: 0...2)) ?? .automatic
    }

    /// マスタースイッチ ON かつ保存済みのときだけ保存値(範囲内に丸める)を返す
    private func advancedInt(_ key: String, default defaultValue: Int,
                             in range: ClosedRange<Int>) -> Int {
        guard advancedSettingsEnabled, defaults.object(forKey: key) != nil else {
            return defaultValue
        }
        return min(range.upperBound, max(range.lowerBound, defaults.integer(forKey: key)))
    }

    /// 背景色。新形式(sRGB 成分)のみを読む。読めなければ黒。
    /// 旧 NSArchiver 形式(§13.5 の一度きり読み替え)は廃止した: 復元に必要な
    /// NSUnarchiver は壊れた/古い blob で ObjC 例外を raise し、Swift では捕捉できず
    /// 初回起動でクラッシュする(1.x で色/フォントをカスタムしたユーザーが、blob を
    /// 1 つでも壊れた状態で持っていると毎起動で落ちる)。純 Swift 方針を保つため
    /// レガシー色/フォントの読み替えは行わず、未設定時は既定へフォールバックする。
    var viewBackgroundColor: NSColor {
        get {
            if let components = defaults.array(forKey: "ViewBackgroundColorSRGB") as? [Double],
               components.count == 3 {
                return NSColor(srgbRed: components[0], green: components[1],
                               blue: components[2], alpha: 1)
            }
            return .black
        }
        set {
            let srgb = newValue.usingColorSpace(.sRGB) ?? .black
            defaults.set([srgb.redComponent, srgb.greenComponent, srgb.blueComponent],
                         forKey: "ViewBackgroundColorSRGB")
        }
    }

    /// サムネイル一覧のセル幅(pt)。書くのは一覧のピンチと設定スライダ
    var thumbnailCellSize: CGFloat { ThumbnailZoomSetting.read(from: defaults) }

    /// ページ名の表示: false=ファイル名のみ / true=本の中の相対パス(新設キー)
    var showRelativePaths: Bool {
        get { defaults.bool(forKey: "ShowRelativePaths") }
        set { defaults.set(newValue, forKey: "ShowRelativePaths") }
    }

    // MARK: - ページ番号/ページバーのカスタマイズ(仕様書 §3.4, §6.1)

    /// 位置: 0=左上/1=右上/2=左下/3=右下(旧キーをそのまま読み書き)
    var pageNumPosition: Int {
        get { min(3, max(0, defaults.integer(forKey: "PageNumPosition"))) }
        set { defaults.set(newValue, forKey: "PageNumPosition") }
    }

    var pageBarPosition: Int {
        get { min(3, max(0, defaults.integer(forKey: "PageBarPosition"))) }
        set { defaults.set(newValue, forKey: "PageBarPosition") }
    }

    /// 2 秒自動隠し(マウス移動で再表示。仕様書 §3.4)
    var pageNumAutoHide: Bool {
        get { defaults.bool(forKey: "PageNumAutoHide") }
        set { defaults.set(newValue, forKey: "PageNumAutoHide") }
    }

    var pageBarAutoHide: Bool {
        get { defaults.bool(forKey: "PageBarAutoHide") }
        set { defaults.set(newValue, forKey: "PageBarAutoHide") }
    }

    /// EPUB のピンチで文字サイズを変更するか(新設キー・既定 ON は
    /// registerDefaults 登録。OFF でもキー 51/52 の段階調整は有効。
    /// 設計書 §2.4 EPUB 対応)
    var epubPinchFontScale: Bool {
        get { defaults.bool(forKey: "EPUBPinchFontScale") }
        set { defaults.set(newValue, forKey: "EPUBPinchFontScale") }
    }

    /// EPUB リフローの本文フォント倍率(新設キー・既定 1.0、0.5...3.0 に丸め。
    /// ピンチ/キー 51・52 で変更され Washi の再ページ割りに反映。設計書 §2.4 EPUB 対応)
    var epubFontScale: Double {
        get {
            let value = defaults.double(forKey: "EPUBFontScale")
            return value > 0 ? min(3.0, max(0.5, value)) : 1.0
        }
        set { defaults.set(min(3.0, max(0.5, newValue)), forKey: "EPUBFontScale") }
    }

    /// EPUB リフローの版面余白(新設キー。0=狭い / 1=標準 / 2=広い。
    /// Washi の EPUBReaderInsets への写像は ReaderWindowController が行う)
    var epubPageMargins: Int {
        get { min(2, max(0, defaults.integer(forKey: "EPUBPageMargins"))) }
        set { defaults.set(min(2, max(0, newValue)), forKey: "EPUBPageMargins") }
    }

    /// EPUB リフローで本が font-family を指定しないときの既定フォント
    /// (CSS ファミリー名。空 = WebKit 既定に任せる。新設キー)
    var epubDefaultFont: String {
        get { defaults.string(forKey: "EPUBDefaultFont") ?? "" }
        set { defaults.set(newValue, forKey: "EPUBDefaultFont") }
    }

    /// EPUB リフローの背景(配色テーマ)。0=システムに従う / 1=ライト / 2=ダーク。
    /// Washi の EPUBReaderTheme への写像は ReaderWindowController が行う(新設キー)
    var epubTheme: Int {
        get { min(2, max(0, defaults.integer(forKey: "EPUBTheme"))) }
        set { defaults.set(min(2, max(0, newValue)), forKey: "EPUBTheme") }
    }

    /// EPUB リフローで「読みやすさ優先」にするか(既定 ON)。ON のとき、本が
    /// 色を指定していてもテーマの文字色を強制してコントラストを確保する。
    /// OFF は本の配色を尊重する(Washi の forcesReadableColors へ写像。新設キー)
    var epubForceReadableColors: Bool {
        get { defaults.bool(forKey: "EPUBForceReadableColors") }
        set { defaults.set(newValue, forKey: "EPUBForceReadableColors") }
    }

    /// EPUB の脚注参照を本文へ移動せずポップオーバーで開く。
    /// 新設キー・既定 ON(cooViewer-oxr.32、設計書 §2.4 EPUB 対応)
    var epubFootnotePopover: Bool {
        get {
            guard defaults.object(forKey: "EPUBFootnotePopover") != nil else {
                return true
            }
            return defaults.bool(forKey: "EPUBFootnotePopover")
        }
        set { defaults.set(newValue, forKey: "EPUBFootnotePopover") }
    }

    /// EPUB 本文末尾の脚注 aside を非表示にする(新設キー・既定 OFF)。
    /// Washi の hidesFootnoteAsides へ写像する(cooViewer-oxr.32、設計書 §2.4)
    var epubHidesFootnoteAsides: Bool {
        get { defaults.bool(forKey: "EPUBHidesFootnoteAsides") }
        set { defaults.set(newValue, forKey: "EPUBHidesFootnoteAsides") }
    }

    /// EPUB の行高倍率。0=本のまま、ほかは UI が提示する倍率だけを保存する。
    /// Washi の lineHeightScale へ写像する(cooViewer-oxr.33、設計書 §2.4)
    var epubLineHeightScale: Double {
        get {
            let value = defaults.double(forKey: "EPUBLineHeightScale")
            return [1.2, 1.5, 1.8, 2.0].contains(value) ? value : 0
        }
        set {
            defaults.set([1.2, 1.5, 1.8, 2.0].contains(newValue) ? newValue : 0,
                         forKey: "EPUBLineHeightScale")
        }
    }

    /// EPUB の字間プリセット。0=本のまま / 1=0.05 em / 2=0.1 em。
    /// Washi の letterSpacingEm へ写像する(cooViewer-oxr.33、設計書 §2.4)
    var epubLetterSpacing: Int {
        get { min(2, max(0, defaults.integer(forKey: "EPUBLetterSpacing"))) }
        set { defaults.set(min(2, max(0, newValue)), forKey: "EPUBLetterSpacing") }
    }

    /// EPUB の段落間隔プリセット。0=本のまま / 1=0.5 em / 2=1.0 em。
    /// Washi の paragraphSpacingEm へ写像する(cooViewer-oxr.33、設計書 §2.4)
    var epubParagraphSpacing: Int {
        get { min(2, max(0, defaults.integer(forKey: "EPUBParagraphSpacing"))) }
        set { defaults.set(min(2, max(0, newValue)), forKey: "EPUBParagraphSpacing") }
    }

    /// 既定フォントを本の font-family より優先する(新設キー・既定 OFF)。
    /// Washi の fontFamilyOverride へ写像する(cooViewer-oxr.33、設計書 §2.4)
    var epubForceFont: Bool {
        get { defaults.bool(forKey: "EPUBForceFont") }
        set { defaults.set(newValue, forKey: "EPUBForceFont") }
    }

    /// EPUB のルビを非表示にする(新設キー・既定 OFF)。
    /// Washi の hidesRuby へ写像する(cooViewer-oxr.33、設計書 §2.4)
    var epubHidesRuby: Bool {
        get { defaults.bool(forKey: "EPUBHidesRuby") }
        set { defaults.set(newValue, forKey: "EPUBHidesRuby") }
    }

    /// EPUB のノンブルに印刷版ページを併記する(新設キー・既定 OFF)。
    /// Washi の showsPrintPageInFurniture へ写像する(cooViewer-oxr.38、設計書 §2.4)
    var epubShowsPrintPage: Bool {
        get { defaults.bool(forKey: "EPUBShowsPrintPage") }
        set { defaults.set(newValue, forKey: "EPUBShowsPrintPage") }
    }

    /// バブルのサムネイル表示。旧既定は OFF だったが新実装では ON を既定にする
    /// (明示保存された旧値は尊重。設計書 §2.4)
    var pageBarShowThumbnail: Bool {
        get {
            guard defaults.object(forKey: "PageBarShowThumbnail") != nil else { return true }
            return defaults.integer(forKey: "PageBarShowThumbnail") != 0
        }
        set { defaults.set(newValue ? 1 : 0, forKey: "PageBarShowThumbnail") }
    }

    /// ページバー寸法(旧 {width,height} 辞書。0 値は旧実装同様補正 §6.2)
    var pageBarSize: CGSize {
        get {
            let dict = defaults.dictionary(forKey: "PageBarSize")
            let width = (dict?["width"] as? Double) ?? 0
            let height = (dict?["height"] as? Double) ?? 0
            return CGSize(width: width > 0 ? min(1000, max(50, width)) : 200,
                          height: height > 0 ? min(40, max(6, height)) : 15)
        }
        set {
            defaults.set(["width": Double(newValue.width),
                          "height": Double(newValue.height)], forKey: "PageBarSize")
        }
    }

    /// ページ番号フォント。新キー(ファミリー+サイズ)優先、旧 TextFont
    /// (NSArchiver)を読み替え、無ければ等幅数字のシステムフォント 11pt
    var pageNumFont: NSFont {
        let size = pageNumFontSize
        let family = defaults.string(forKey: "PageNumFontFamily") ?? ""
        if !family.isEmpty, let font = NSFont(name: family, size: size) {
            return font
        }
        // 旧 NSArchiver 形式(TextFont)は読まない(viewBackgroundColor のコメント参照:
        // NSUnarchiver が壊れた blob で ObjC 例外→起動クラッシュ)。未設定時は等幅数字へ
        return .monospacedDigitSystemFont(ofSize: size, weight: .regular)
    }

    var pageNumFontSize: Double {
        let stored = defaults.double(forKey: "PageNumFontSize")
        return stored > 0 ? min(32, max(8, stored)) : 11
    }

    var pageNumTextColor: NSColor {
        get { color(newKey: "TextColorSRGBA", default: .white) }
        set { setColor(newValue, newKey: "TextColorSRGBA") }
    }

    var pageNumBackgroundColor: NSColor {
        get {
            color(newKey: "TextBGColorSRGBA",
                  default: .black.withAlphaComponent(0.8))
        }
        set { setColor(newValue, newKey: "TextBGColorSRGBA") }
    }

    var pageNumBorderColor: NSColor {
        get {
            color(newKey: "TextBorderColorSRGBA",
                  default: .white)
        }
        set { setColor(newValue, newKey: "TextBorderColorSRGBA") }
    }

    var pageBarBackgroundColor: NSColor {
        get {
            color(newKey: "PageBarBGColorSRGBA",
                  default: .black.withAlphaComponent(0.8))
        }
        set { setColor(newValue, newKey: "PageBarBGColorSRGBA") }
    }

    var pageBarBorderColor: NSColor {
        get {
            color(newKey: "PageBarBorderColorSRGBA",
                  default: .white)
        }
        set { setColor(newValue, newKey: "PageBarBorderColorSRGBA") }
    }

    var pageBarReadColor: NSColor {
        get {
            color(newKey: "PageBarReadedColorSRGBA",
                  default: .white.withAlphaComponent(0.5))
        }
        set { setColor(newValue, newKey: "PageBarReadedColorSRGBA") }
    }

    /// 色設定の共通経路: 新キー(sRGB 4 成分)→ 既定値。旧 NSArchiver 形式は
    /// 読まない(viewBackgroundColor のコメント参照: NSUnarchiver が壊れた blob で
    /// ObjC 例外を raise し起動クラッシュになるため)
    private func color(newKey: String,
                       default defaultColor: NSColor) -> NSColor {
        if let components = defaults.array(forKey: newKey) as? [Double],
           components.count == 4 {
            return NSColor(srgbRed: components[0], green: components[1],
                           blue: components[2], alpha: components[3])
        }
        return defaultColor
    }

    private func setColor(_ color: NSColor, newKey: String) {
        let srgb = color.usingColorSpace(.sRGB) ?? .black
        defaults.set([srgb.redComponent, srgb.greenComponent, srgb.blueComponent,
                      srgb.alphaComponent], forKey: newKey)
    }
}
