# cooViewer 近代化アーキテクチャ設計書

| メタ情報 | 内容 |
|---|---|
| 作成日 | 2026-08-07 |
| 前提文書 | [legacy-app-analysis.md](legacy-app-analysis.md)(以下「仕様書」。§n は仕様書の章番号) |
| ブランチ | `master` |
| 対象環境 | macOS 26 (Tahoe) 以降 / Apple Silicon (arm64) のみ |
| 実装優先度 | 1. 正しく動作 2. コードが読みやすい 3. コードが効率的 4. 実際の動作の快適さ(実装の速さは優先しない) |

---

## 1. 基本方針

**完全リライト**とする。理由:

- 旧実装は MRC(手動 retain/release)+ 廃止 API(AliasHandle、NSArchiver、detachNewThread+ビジーウェイト、Carbon OSType)の上に成立しており、部分改修では「単一 Controller 集中型」(§1.1)と手作りスレッド同期(§4.6)を温存することになる。仕様書 §12 の確定バグ 37 件・メモリ/スレッド危険 18 件の大半がこの構造に起因する。
- 挙動仕様は仕様書として完全に記録済みであり、「旧コードを開かずに同等機能を実装できる」状態を作った。リライトのリスク(挙動の取りこぼし)は仕様書と §13.2 互換性チェックリストで管理する。

### 1.1 言語・フレームワーク

| 項目 | 決定 | 根拠と代替案 |
|---|---|---|
| 言語 | **Swift 6**(言語モード 6、strict concurrency) | データ競合をコンパイル時に排除でき、旧実装のスレッド危険(§12.2)を構造的に消せる。ObjC 継続案は近代化にならず、却下 |
| アプリライフサイクル | **AppKit**(NSApplicationDelegate + プログラム構築メニュー) | 本アプリの核心は「完全カスタム入力バインディング+動的メニュー+全画面管理」(§5, §8)であり AppKit の領分。SwiftUI ライフサイクル案は Reader が結局 NSViewRepresentable になり、メニュー/イベントの制御点が増えるだけなので却下 |
| 読書ビュー | **AppKit カスタム NSView(layer-backed、CALayer 合成)** | ページ配置計算・スクロール端判定・カーソル管理・ルーペ等(§3-5)はピクセル単位の制御が必要。旧 BufferingMode=New の「ビュー側 2 枚並置描画」(§13.1)を踏襲 |
| 補助 UI | **SwiftUI**(設定・サムネイル・しおり編集) | フォーム/グリッド UI は SwiftUI が最も読みやすく、Tahoe の Liquid Glass 外観が自動で得られる |
| PDF | **PDFKit**(ページ毎独立レンダリング) | 旧 COPDFImageRep の共有 rep+setCurrentPage はスレッド不安全(§4.14)。白背景・ポイント原寸の描画特性は維持 |
| 書庫 | **KaitoKit 単独**。XADMaster + UniversalDetector の利用と自動フォールバックは撤去済み。ファイル名判定は `EncodingPolicy.automatic` | rar/rar5/7z 対応とファイル名エンコーディング自動判定(§4.17)を維持する。libarchive 案(ヘッダ非公開・エンコーディング検出なし)、ZIPFoundation 案(zip のみ)は機能後退のため却下 |
| ローカライズ | **String Catalog(.xcstrings)**、ja/en | 旧 Localizable.strings 6 世代連結(§10.1)はユニーク 136 キーへ正規化 |
| テスト | **XCTest ユニットテストターゲットを新設** | 旧アプリにはテストが皆無。ロジック層(ソート・合成判定・バインディング解決・移行)を重点的にテストする。「正しく動作」最優先の担保 |

### 1.2 配布・実行形態

- **arm64 のみ**(ARCHS=arm64、x86_64 打ち切り)。MACOSX_DEPLOYMENT_TARGET=26.0。
- **非サンドボックス継続**: 同フォルダ移動・任意パス履歴復元・ゴミ箱(§4)のUXはサンドボックスと相性が悪い。旧アプリ同様 Developer ID 直配布想定。署名はローカルでは ad-hoc。
  信頼できないバイトは ImageIO/AppKit・自前 retro parser・WebKit の 3 系統へ in-process で届くため、decoder のメモリ安全性欠陥は home 全体に及び得る。
- バンドル ID は **jp.coo.cooViewer を継続**し、既存ユーザーの defaults を初回起動時にスキーマ移行する(§13.5)。CFBundleShortVersionString を新設し **2.0.0** とする。

### 1.3 リポジトリ再編成

```
(root)
├── CooViewer.xcodeproj      ← 新規(手書き pbxproj、objectVersion 77 の
│                               fileSystemSynchronizedGroups 方式)
├── CooViewer/               ← 新 Swift ソース(§3 のモジュール構成)
├── CooViewerTests/          ← ユニットテスト
├── PrintAppearanceKit/      ← 網点処理エンジンのフレームワーク(ネイティブターゲット。§1.4・§5)
├── Documentation/           ← 仕様書・本設計書
├── Design/                  ← アイコン元画像(AppIcon.icon は Icon Composer 管理)
├── Frameworks/              ← KaitoKit / Washi / Sparkle(ビルド時生成・取得)
├── legacy/                  ← 旧ソース一式を git mv(*.m/*.h/xib/旧 xcodeproj/
│                               旧リソース)。参照用アーカイブでありビルド対象外
└── docs/                    ← GitHub Pages(原作者マニュアル)。当面そのまま
```

- 旧 cooViewer.xcodeproj と新 CooViewer.xcodeproj は大文字小文字非区別 FS で衝突するため、**旧一式を legacy/ へ移してから**新プロジェクトを root に置く。
- 孤児ファイル(COImageLoader_temp.m、info copy.plist、MainMenu~.nib、Controller.m_1.xcclassmodel、up.tiff 等 §11.4)は legacy/ にも持ち込まず削除。
- アイコン(icon.icns、coo_*.icns)・Credits.rtf・ライセンス文書は新アプリへ引き継ぐ。

### 1.4 KaitoKit / Washi / Sparkle の Run Script による Frameworks 生成

書庫エンジンは KaitoKit 単独。旧 XADMaster / UniversalDetector の framework・submodule・
LGPL 表記も PR 2 で撤去し、通常の clone に旧エンジンを含めない。

- `Scripts/build-kaitokit-framework.sh`: 兄弟チェックアウト `../KaitoKit` を使い `Frameworks/KaitoKit.framework` を生成する(`KAITOKIT_SOURCE_DIR` で変更可)。
- `Scripts/build-washi-framework.sh`: 兄弟チェックアウト `../Washi` を使い `Frameworks/Washi.framework` を生成する(`WASHI_SOURCE_DIR` で変更可)。
- `Scripts/fetch-sparkle.sh`: **Fetch Sparkle** フェーズから単独で呼び、バージョンと SHA-256 を固定した公式配布を取得する。出力は `Frameworks/Sparkle.framework/Versions/B/Sparkle`。
- 3 framework をリンクし、**Embed & Sign** で同梱する。KaitoKit / Washi の Run Script は各スクリプトがソース・ツールチェーンの更新を判定する。Xcode の legacy build location と SwiftPM 参照が併用できないため、この方式を使う。
- ソースのファイル名と内容の SHA-256 をスタンプへ含める。更新日時だけでは
  見えない削除・復元も検出し、署名・配置の成功後にスタンプを確定する。

網点処理エンジン **PrintAppearanceKit**(網かけの表示。§5)だけは Run Script ではなく、このリポジトリ内の
ネイティブのフレームワークターゲットとする。上の方式は legacy build location と SwiftPM 参照を併用できない
ために要るもので、同じプロジェクトのネイティブターゲットにはその制約がなく、テストも `@testable import` できる。

- ルートの `PrintAppearanceKit/` を filesystem-synchronized group とし、置いたファイルは自動でターゲットに入る
  (ファイル単位のエントリは足さない)。兄弟チェックアウトもスクリプトも要らない。
- Debug・Release とも `SWIFT_OPTIMIZATION_LEVEL = -O`・`SWIFT_COMPILATION_MODE = wholemodule`・`ARCHS = arm64`・
  `ENABLE_CODE_COVERAGE = NO`。アプリの Debug は `-Onone` で、最適化なしではエンジンが極端に遅くなる
  (`PrintAppearanceEngineTests` の速度の検査で -O であることを確かめる)。Debug はプロジェクトの
  `ENABLE_TESTABILITY = YES` を継ぐ。
- アプリが Embed & Sign(CodeSignOnCopy)で同梱し、テストターゲットもリンクする。依存は Foundation・
  Darwin・CoreGraphics・ImageIO・Accelerate・Metal だけで、AppKit とアプリの型には依存しない。
- Metal のカーネルは `.metal` ファイルにせず、実行時にコンパイルする(§7.7)。

---

## 2. 機能の取捨選択

### 2.1 維持(同等実装)

§13.2 のチェックリスト全項目。骨子:

- 本 = フォルダ / 書庫エンジン(KaitoKit 既定)対応書庫(zip/rar/rar5/7z/lha/sit/sitx 等) / PDF。単一画像を開くと親フォルダを本として開く(§2.4)。
- 書庫内の書庫/PDF のネスト取り込み(§2.4): 一時領域へ展開して**子 BookSource**(ArchiveSource/PDFSource)を生成し、そのページを「書庫内パス/子の相対パス」で同じ本に取り込む(旧ネスト COImageLoader 相当)。zip 爆弾対策で 3 段まで。ネスト子の実体は展開時にローカル化される。子書庫内のページの表示用スプールは §5 を参照。**暗号化親の子は平文を disk に置かずメモリから開く**(cooViewer-6ax。上限超は 0700/0600 の平文 temp にフォールバック。§2.4 パスワードマネージャー行)。
- **フォルダ内**の書庫/PDF も同様に統合する(`NestedFolderSource`。旧フォルダモードのネストローダー相当)。書庫/PDF を含む本は旧 canSortByDate 規則どおり日付ソート不可。画像だけのフォルダは従来どおり `FolderSource`(並列ロード・日付ソート可)。
- 暗号化されたネスト書庫/PDF は `NestedUnlocker`(本の全階層で共有)がロック解除する: 既知パスワード(外側書庫・入力済み)を先に試し、駄目ならダイアログで最大 3 回尋ねる(旧 askInArchivePassword 相当)。キャンセルでその子を本から外し、以降この本では尋ねない。
- readMode 4 値(既定 0=右→左見開き)、見開き合成の marks("N"/"N-M"、1 始まり)+ 縦横比 740 判定(§4.2)、switchSingle/Bind。
- フィットモード 4 値、最大拡大率、回転、補間設定、背景色。
- ソート: 名前自然順(localizedStandardCompare 相当 §4.4.3)/日付/シャッフル(Fisher-Yates へ置換)。
- ページキャッシュ+先読み(方向連動)、しおり、サムネイル一覧(右→左読みは右端列から充填)、スライドショー、ルーペ、ページバー+ページ番号(4 隅+色+フォント+自動隠し+クリックジャンプ+バブル)、Go to Page(簡易ダイアログ。旧 pageMover の画面中央数字表示は §2.2 で見送り)。
- カスタムキー/マウス/ホイール/ジェスチャバインディング: **旧 6 配列スキーマとの互換移行**(§5.1-5.2)、モード別解決順(§5.3。マウスクリックの非対称は「キーと同型」に統一し仕様変更として明記)、switchAction 入替ペア(§5.4)。
- 同フォルダ次/前の本(名前順・端ラップ)、サブフォルダ移動、loopCheck 4 値(1/2 の後方差含む §4.3.4)。
- GoToLastPage 復元(0=確認/1=自動/2=無効、page==0 は復帰なし §7.3)、RecentItems/LastPages/BookSettings の互換移行(キー基数 0/1 始まりを厳守 §13.2)。
- パスワード書庫(NSSecureTextField 化)、ゴミ箱(`trashItemAtURL` + 削除後のローダ再構築)、原寸表示、Finder 表示、ドラッグ&ドロップ。
- フルスクリーン: ネイティブ全画面へ移行しつつ「上端ホバーでメニューバー」「カーソル 3 秒自動隠し」を再現(§3.3)。
- 日英ローカライズ、About パネルの KaitoKit / Washi / Sparkle / ML モデルの第三者表記。

### 2.2 削除(§13.1 準拠)

Apple Remote スタック全体 / GlobalKeyboardDevice / KeyspanFrontRowControl / BufferingMode=Old + ScreenCache / ChangeCreator・ChangeOpenWith / PrevPagePageBarPositionMode / AppleScript ゴミ箱 / AliasHandle 一式(→NSURL ブックマーク) / randomCompare シャッフル / NSNumberFormatter 全域上書き / IKImageEditPanel / SkipPage(移行時に読替のみ) / 孤児ファイル群。

**v2.0 では見送り(将来課題として README に明記)**:

- Spotlight 保存検索(.savedSearch、mode 3 §2.4)。NSMetadataQuery による再実装は可能だが利用頻度に対し複雑度が高い。
- カラーフィルタ(CIFilter)。§13.4 の「適用対象をページ画像のみに変更」案ごと保留。
- pageMover の画面中央数字入力(§5.8)。Go to Page は簡易ダイアログで提供する。
- 全しおり編集ウインドウ(本を開いていない時の一括編集 §4.7.3)。現在の本のしおり編集シート(§4.7.2)は実装済みで、コピー編集のため Cancel が有効(§13.3 の修正方針)。
- ~~マウス/ホイール割り当ての編集 UI~~ → **実装済み**(設定「マウスとジェスチャ」ペイン、SettingsSelectedTab 9)。**「できること別」方式**: 機能(マウスアクション 0-64、41 を除く)をカテゴリ(ページをめくる/しおり/本・フォルダ/スクロール/表示/ツール/ファイル・ウインドウ)ごとに列挙し、各行で入力(クリック/ドラッグ/ジェスチャ、修飾キー可)をチップとして追加・削除する — macOS のキーボードショートカット設定と同じ向き。1 機能に複数入力可、使用中の入力を選ぶと付け替え(シートで予告)。数値は機能単位で全割当行へ適用、switchAction(可否は旧設定シートのリスト準拠)はチップのメニュー内。表示モード別の上書きは折りたたみ(トリガ中心+継承行を「基本設定のとおり」で可視化)。UI⇄配列の写像は MouseBindingCatalog(純関数)で、旧互換形式 §5.1 で書き戻す。ホイールは従来どおり「操作」ペインの CanScrollMode/感度で設定。

### 2.3 バグの扱い(§13.3 準拠)

修正: getMouseAction case 5 フォールスルー / マウス 28・29 ラベル左右逆(移行時読替) / マウス版スライドショー停止不能 / しおり編集 Cancel 無効。
修正: 環境要因で合本が組めないときにページを黙って欠落させず、窓内に名前・原因と再読込操作を示す(§7.4)。
維持: ソート変更で先頭ページへ / goToPar 上限なし / loopCheck 1・2 の前方同一 / pageMover 中の修飾キー無視。

### 2.4 仕様変更として明記する点

| 変更 | 内容 |
|---|---|
| 合本の最初の表示 | 合本の組み立て中に着地巻の画像を表示し、巻内の前後へ移動できる。保存パスは対象の巻を直接選ぶ。名前順・単純名順で番号しかない場合は先行巻のページ数が揃うまで待ち、末尾指定は最後の巻から調べる。日付順では子ページは日付なしの名前順グループに入る。直下画像は既知のパス・日付で巻候補へ差し込む。vol2 と vol02 などの巻が Finder 順で交錯する範囲、全体シャッフルの番号、復元確認、リフロー EPUB は完全な一覧で着地する。シャッフルでも保存パスがあればその画像を先に表示し、並びの確定後にページ送りを有効にする。先行表示には巻内の枚数を示し、全体ページバー・しおり・履歴は完全な本の採用後に扱う。巻内で移動したときは表示済みの最終パスを完全な本へ引き継ぐ。先に開いていた本の位置を保存し、画像と本体を採用まで保持する。キャンセルでその本へ戻り、列挙に失敗すれば通常の失敗画面へ進む。別の本を開くか閉窓すると先行表示を畳み、他の待ち手がいなければ組み立ても中止する。 |
| 合本の読込失敗 | 環境要因の子を含む合本・ネスト本は無断で部分表示せず、窓内に巻名・原因と「もう一度読み込む」を示す(§7.4)。自動再試行の待機は 0.25 / 0.75 / 1.5 秒、ネットワーク要因はさらに 3 秒で 1 回、組み立てごとの合計待機上限は 10 秒。複数巻が同じネットワーク断で同時に待つ時間は重複して数えない。最初の失敗試行から 10 秒で未完了の確認を打ち切り、保存先の到達確認は 2 秒で打ち切る(切断判明時は即時終了)。対話的な解錠待ちは期限に算入しない。フォルダ合本の並列幅は 4、資源不足を観測した後は 1。書庫内のネスト書庫は常に 1。恒久的失敗・構造破損は再試行しない。フォルダ合本の恒久的な子の失敗は親への到達確認後に同意なく除外する(対象は §7.4)。失敗画面のままマウント・復帰通知を受け、保存先への到達を確認できたら一度だけ読み直す(ポーリングなし)。フォルダ合本のみ、その都度「読めない巻を除いて開く」に同意すればカード入りの部分本を開ける。同意は記憶しない。欠落冊数をページ表示・窓タイトルに明記し、番号を使う保存・復元を制限する(詳細 §7.4) |
| 書庫エンジン | XADMaster + UniversalDetector → KaitoKit 単独。自動フォールバック撤去、文字コード判定は KaitoKit の `EncodingPolicy.automatic`(bd cooViewer-6lrc)。mmap の open が失敗したら file 入口で一度再試行し診断へ記録する。列挙失敗は unreadable、名前 nil のエントリはログ付きで除外して残りを表示する。旧設定値は書き戻さず KaitoKit へ写像し、旧 `--engine` 引数は警告して無視する。framework・submodule・LGPL 表記も撤去(PR 2) |
| 書庫監査 CLI | 旧実装には無い新規。`--audit-archives` で GUI・フォールバック・パスワード保管庫を介さず KaitoKit の open・名前・任意の内容 SHA-256 を直列に記録する。入口は `ArchiveSource.shouldMemoryMap` に従う。結果を相対パスの TSV として保存し、ディレクトリ名末尾の区切りだけ比較時に正規化する。TSV は単一エンジン行のみで `match` 列は持たず、過去の TSV との比較は `Scripts/audit-compare.py` を使う。実行手順・失敗分類は development-guide §2.1。監査コアは同期処理内にエンジンを閉じ込め、書庫単位で記録を出力する |
| RAR5 の Quick Open | 高遅延入力では KaitoKit の `.highLatencyInput` を使い、入力遅延の判定は `.automatic` のまま任せる(CV2-5、cooViewer-y5de)。隠し Bool キー `RAR5QuickOpen` は既定 true、設定画面には追加しない。複製ヘッダの不一致を検出した実体(リンク解決済みパス・サイズ・更新時刻)はプロセス内で不信任とし、以後は `.never` で開く。失敗した reader も元の入力から `.never` で開き直し、件数・順序・名前・展開後サイズが一致した場合だけ差し替えて一度再試行する。一覧が異なる場合は既存のページ番号を保ち、そのページを読み取り失敗にする |
| 設定ウインドウ | Cancel 全ロールバック(§6.3)→ **即時反映**(SwiftUI Settings 標準)。「デフォルトに戻す」は「高度」タブの高度な設定に対して提供 |
| フルスクリーン | 疑似(hidesOnDeactivate)→ ネイティブ。esc で解除、3 勘所(§13.2)は再現。起動ウインドウ状態は 3 択(常にウインドウ/常に全画面/前回の状態)。新 Int キー `LaunchWindowMode`(0/1/2、既定 0)、前回状態は新 Bool キー `LastWindowWasFullscreen`(既定オフ)に全画面の出入りで記録し、終了時の実ウインドウ状態を最終値とする。旧 `Fullscreen` キーは読まない(1.x が読み書きし既定 YES。仕様書 §6.1。再利用すると 1.x の挙動を変え、旧ユーザーの初回「前回の状態」が全て全画面になるため) |
| マウスクリックのモード解決 | fitScreenMode 3 のとき Mode2 参照(§5.3)→ キーと同じ Mode3 参照に統一 |
| マウス操作の左右半面判定 | 旧: クリック=window contentView frame / ジェスチャ・マルチタッチ=imageView frame の不統一(§5.9。スクロール中にズレる)→ **ReaderView bounds の中央線に統一**。ドラッグジェスチャ・マルチタッチにも位置(leftHalf)を渡し positional 系アクションの割当が旧同様に位置依存で効く |
| 中・サイドボタンの微動クリック | 30pt 超でドラッグ判定されても、中・サイド等(button >= 2)でドラッグ割当が無ければ、ディスパッチ層で元の修飾キー・左右半面を保ったクリックへ戻す。HUD もクリック割当名を予告する。左右ボタン(0/1)のドラッグジェスチャ/ドラッグスクロール意味論、割当済みドラッグの優先、カール確定後の二重発火防止、1 秒超の長押しキャンセルは維持。状態機械 `MouseGestureRecognizer` は変更しない(仕様書 §5.9、bd cooViewer-dgev)。EPUB モードでも otherMouse* をローカルモニタで拾い同一規則で発火(bd cooViewer-pex7) |
| ピンチ/回転の発火 | 旧: 累積 ±0.2 / ±15° に到達した瞬間に 1 ジェスチャ 1 回発火(§5.9)→ **ジェスチャ終了時に累積 ±0.05 / ±5° で判定**(2.0b 系でチューニングした現行値と発火タイミングを維持。逐次発火しない点は同等) |
| ドラッグジェスチャの方向 HUD | 旧実装には無い**新規**(既定オン、defaults `GestureHUDEnabled`)。ドラッグ 10pt 超で画面中央に方向矢印+割当アクション名(resolveDrag の switchAction 反転込み)を薄表示、30pt 超(本判定)で強調、未割当は灰色、1 秒超過はさらに薄く=長押しキャンセルの予告。ドラッグスクロール中とカール追従中は出さない。検証フラグ `--show-gesture-hud <left\|right\|up\|down>` |
| マウスドラッグのカール追従 | 旧実装には無い**新規**: 水平ドラッグ方向の割当が次/前ページ(修飾キーなし)かつページカール有効時、30pt 超(本判定)からカールがカーソルに 1:1 追従(スワイプと同じ 350pt でめくり切り、離すと 60pt 超または進行度 0.35 超で確定・以下で巻き戻し)。追従開始後は 1 秒長押しキャンセルを適用しない(スワイプ同様の直接操作として扱う)。垂直ドラッグはカールの向きと合わないため従来動作 |
| サイドボタンの既定割当 | 旧既定(§5.7.4)に無い**新規**: button 3=前の本(15)/button 4=次の本(14)。当初 2.0b の既定は前/次ページだったが、2026-09 のユーザー要望(同一フォルダ内の書庫移動。ページ送りはクリック・キー・スワイプで可能)により変更。switchAction なし=ブラウザの戻る/進むと同じ論理ナビゲーションとして綴じ方向非依存。保存済み MouseArray へは起動時のメモリ内注入(該当ボタンが未使用のときだけ)。**設定「マウスとジェスチャ」で MouseArray を編集・保存すると 2.0 専用フラグ `MouseArrayUserEdited`(legacy スキーマ外の新キー)が立ち、以後は注入せず保存内容だけを使う** — UI で削除したサイドボタン行は復活しない。保存時は表示中の配列(注入行を含む)をそのまま旧互換形式で書き戻す(編集後はそれがユーザーの明示した内容になるため) |
| 本/サブフォルダ移動の既定キー | 旧既定(仕様書 §5.7.1): 次の本=Control+C / Control+↓、前の本=Control+D / Control+↑ → **2.0 既定: 次の本=Shift+C / Shift+↓、前の本=Shift+D / Shift+↑**。現在の macOS では Control+↑/↓ が Mission Control/アプリケーションウインドウに取られるため変更(2026-11 ユーザー報告)。サブフォルダ移動(35/36)の Control+Shift+↓/↑ も隠し低速版の同機能(symbolic hotkey 34/35)に取られるため、**次のサブフォルダ=Option+Shift+↓、前のサブフォルダ=Option+Shift+↑**へ変更する。文字キーの Control+Shift+C / Control+Shift+D は維持する。保存済み `KeyArray` には `KeyArrayUserEdited` が未設定または false の場合だけ、8/9/35/36 の新既定をキー+修飾の組が未使用の行ごとにメモリ内注入する。既存の Control 行(Control+Shift+矢印を含む)は残し、1.x と共有する UserDefaults には書き戻さない |
| パスワードマネージャー | 旧実装には無い**新規**(既定オン、defaults `PasswordVaultEnabled`)。暗号化書庫/PDF のパスワードを保存し次回から自動解錠する。**保存方式**: Keychain にはランダムなマスターキー 1 つ(service `jp.coo.cooViewer.password-vault`、ThisDeviceOnly・iCloud 非同期)だけを置き、本体は Application Support/jp.coo.cooViewer/Passwords/vault.enc へ AES-GCM で暗号化保存(JSON→seal→tmp→rename、0600。per-item Keychain は ad-hoc 署名 Debug でプロンプト頻発のため不採用)。マスターキーは初回保存時に作る。既存の vault.enc に対応する鍵が無い場合は保管庫を利用不可とし、鍵を新規作成しない。**キー**: CanonicalPath.normalize(BookStates と同一規則)した実ファイルパス — コレクションフォルダ内の zip は実パスのまま子ソース化されるため、単体で開いた同じ zip と同一キーになり保存が共有される。zip 内 zip は親キー+書庫内パスの JSON 配列(連結は非単射のため不使用)。ArchiveSource の persistenceKey は必須引数(一時展開パス由来のキー混入をコンパイル時に防ぐ)。**フロー**: ヘッダ暗号化書庫はロック状態で開き、`isEncrypted()` は真、`entries()` は空の一覧を返す。`checkAndSetPassword` がパスワード付きで再オープンし、検証成功後に一覧を確定する。再オープン時の `KaitoError.limitExceeded` は読み取り失敗(`unreadable`)として扱う(仕様書 §4.1.3、cooViewer-p2r1)。保存済みを無言で自動試行→失敗時のみ従来の 3 回ダイアログ(「このパスワードを保存」チェックボックス付き、既定オフ・前回状態を記憶)→成功+同意で保存(上書き=パスワード変更対応)。**読めないとき**(cooViewer-3tfd): 検証プローブが環境要因で読めない(`KaitoError.io`・取消し。`truncated` は AES / StuffIt X の検証値衝突で誤パスワードからも出るので含めない)ときは `PasswordCheck.unreadable` とし、保存パスワードは一度だけやり直してなお読めなければダイアログを出さず「書庫を読み込めませんでした」の空の状態で終える(保存は消さない)。ダイアログでは回数を消費せず理由を出し、ネストの子はその子だけ打ち切る(他の子への問い合わせは止めない)。同意済みパスワードはネスト子の解錠時に子キーへ展延。§4.17 の黙殺・キャンセル動作は不変。**プローブ強化**: checkAndSetPassword の検証対象を暗号化エントリ優先に(先頭が非暗号化の混在書庫で誤パスワードが無音確定するのを防ぐ)。**スプール暗号化**: 暗号化書庫の復号済みページのスプールはプロセス限定の使い捨て鍵で AES-GCM 暗号化(CWE-312。AES-GCM 実測 約 6GB/s で展開性能への影響なし)。**ネスト平文回避**(cooViewer-6ax): 暗号化祖先由来の zip 内 zip/PDF は復号済みバイトを disk に置かず**メモリから開く**(`KaitoKitEngine(data:)`/`PDFDocument(data:)`。展開/レンダラープールも共有 NSData/Data から再オープンして並列性を保つ。機微性は子孫へ伝播)。ただし RAM 常駐が重い 256MiB 超の子は従来の平文 temp にフォールバック(所有者限定 0700/0600・source 解放時に削除+起動時掃除(アプリ終了では残り、次回起動の掃除で回収))。**残余リスク**(受容・文書化): 上記フォールバック分と、同一ユーザー権限の悪意プロセスはマスターキー経由で復号可能(非サンドボックス設計の受容範囲)。移動・改名した書庫は再入力(新パスで保存し直し)。テスト・スナップショット実行では Keychain に触れず、検証は `COOVIEWER_TEST_VAULT_KEY`(hex64)+`COOVIEWER_TEST_VAULT_DIR` の注入で行う。管理 UI は設定「本」ペイン(トグル・件数・すべて削除) |
| ComicInfo.xml 対応(Phase 1–3) | 旧実装には無い**新規**(cooViewer-4fi / bt1 / oo6)。cbz ルート/フォルダ直下の `ComicInfo.xml`(ComicRack/Komga/Kavita 系標準)を **read-only** で消費。Foundation `XMLParser` で fail-soft(壊れ/非 ComicInfo/空 → nil、ObjC 例外を投げない=b19 の教訓)、16MiB 上限、暗号化書庫は解錠後に読む。`BookSource.metadata()`(extension 既定 nil)→ `Book.comicInfo()`(成功時キャッシュ・解錠前 nil を焼き付けない)。用途: ① **ウインドウタイトル**を `Series Vol.N – Title` 等に(無ければファイル名)、② **読み方向**を Manga=YesAndRightToLeft/No から推定(設定「ComicInfo.xml の読み方向に従う」既定オフ。適用は **saved(ユーザー)> ComicInfo > 全体既定**、`ReadMode.withDirection` で方向のみ差替)、③ **ファイル情報窓**に「コミック」セクション(存在フィールドのみ)、④ **章/目次**(Pages[Bookmark])を「移動 → 章へ移動」サブメニューに(メニューのみ・`ChapterListMenuDelegate`。image は 0 始まりページとして実ページへ写像・範囲外は捨てる)、⑤ **見開き補助**(Phase 2。`Pages[DoublePage]`/`[Type=FrontCover]` を「そのページは見開きにしない」ヒントとして `PageLayout.isSmall` へ渡す。設定「ComicInfo.xml の見開き指定に従う」既定オフ。優先度 = **marks(ユーザー)> ComicInfo > coverSingle 設定 > 縦横比**)。⑥ **PDF 属性マップ**(Phase 3・cooViewer-oo6)。PDF 自身のメタデータを ComicInfo へ合成: 文書 Title→`documentTitle`(**窓には出さずファイル情報窓のみ**=ユーザー決定。displayTitle は無視)、Author→writer、Subject→summary、アウトライン(PDFOutline)を平坦化→`pages[bookmark]`(章メニュー。上限 5000・空ラベル/宛先なし除外・`index(for:)` でページ写像)。Producer/Creator は生成ソフト名(≠出版社)・Keywords は NSArray の自由記述タグ(≠ジャンル)のため**写さない**(誤ラベル回避)。`NestedFolderSource` はフォルダ ComicInfo.xml を `FolderSource` へ委譲。常にヒントで永続スキーマ・ユーザー設定を上書きしない。編集/蔵書DBは持たない |
| アクティビティ窓 | 旧実装には無い**新規**。ウインドウメニュー「アクティビティ」(⌥⌘A)で開く。読み込み(デコード・先読み)/リサンプル(補間)/リサンプルキャッシュ/先読み予算/書庫の一時展開/ML モデル/メモリ(実効上限)に加え、本を開いていなくても**資源上限**(メモリ圧迫の段階と、以後開く書庫ごとの復号予算。§5)の**計画(📐 予算・予定)と実態(● 進行中・完了・使用量)**を live 表示。開いている間だけ ~0.7s 間隔で更新し(超解像ディスクキャッシュの件数とサイズはフォルダの列挙なので、数え直しは最短 5 秒間隔とし、その間は直近の結果を示す)、閉じたら停止(NSWindowDelegate.windowWillClose で ActivityMonitor.stop → actor への query を止める)。値はすべて実在の内部状態から取得(ImageResampler.stats/Book のアクセサ/spoolStats/MLModelInstallStatus/MemoryFootprint の task_info など)で、取れないもの(ヒット率・ML タイル進捗・トリム回数)は載せない(捏造しない)。ActivityMonitor(ObservableObject)+ ActivitySnapshot(Sendable/Equatable 値型・差分時のみ再描画)+ ActivityView(SwiftUI)。検証フラグ `--show-activity`(ImageRenderer で撮る) |
| 連続ピンチズーム | 旧実装(ピンチ=表示モードの段階切替 enlarge/reduceViewMode)から**変更**: ピンチジェスチャは常に連続ズーム。ReaderView に `zoomScale`(下限 1.0=現在の表示モードの見え方、上限 8x)を導入し、fitMode は昇格させず relayout の scaled にだけ乗じる純乗数(predictedResampleSizes/先読み予算は 1.0 基準を保つ)。magnify を .ended 単発の仮想ボタン送出からライブ処理へ: .changed で毎イベント追従(カーソル位置アンカー固定)、.ended で慣性・下限吸着(1.08 未満→1.0)を 120Hz Timer でスクラブ、確定時に表示ピクセルキャップを 1x/2x/4x バケットで段階引き上げ(ZoomMath.capBucket)して高解像度再描画。ページめくり・表示モード変更・回転で 1.0 リセット。ズーム中は 2 本指スクロールをパンへ振り替え(ページ送り抑止)、カールは zoomScale==1 のみ。段階切替アクション(enlarge/reduce/cycleViewMode)はキー・他ボタン割当に温存。**ピンチはバインディング経路(仮想ボタン 5000/6000)を通さないため、既定割当 pinchOut=63/pinchIn=64 は外し、マウス割当編集 UI(MouseBindingsPane)のトリガ選択肢からもピンチを除外した**(§7.5: 設定 UI と実挙動を一致させる。表示モード拡大/縮小はキー 51/52 か他ボタン割当で)。状態遷移は ZoomMath(純関数)で XCTest。検証フラグ `--zoom <倍率>` |
| 拡大中のページ送り演出 | ピンチ拡大中に次/前ページへ送ると、**まずズームを 1.0 へ滑らかに戻し(既存の 120Hz 慣性機構 animateZoomOut)、フィット表示になってから設定のめくり演出(カール/スライド/フェード)を実行**する「引いてからめくる」2 段階(ReaderWindowController.turningPage が nextPage/previousPage/halfNext/halfPrevious を包む)。ズーム中はカールが抑止されるため、この順序でカール演出も正しく効く。等倍時・視差効果オフ時は即実行(従来と同一)。**めくり効果が「なし」のときはこのズームアウト演出も付けず即座に送る**(「効果なし」を一貫させる。turningPage が pageTurnAnimation==.none を判定)。実装は zoomSettleCompletion で settle 完了後に送り本体へ継続 |
| 水平スワイプのバインディング解決 | 「スワイプでページめくり」トグル(SwipeToTurnPage)と向き反転(FlipSwipeDirection)は、**水平スワイプの割当が次/前ページのときだけ**適用する(handleGesture が resolveMouse で判定)。水平スワイプを別アクション(次の本など)へ割り当てたユーザーの設定はトグル/反転の影響を受けず常に発火 |
| スマートズーム/Force click | 旧実装には無い**新規**(バインディング体系の外の固定動作、それぞれ defaults `SmartZoomEnabled`/`ForceClickLoupe` で無効化可・既定オン)。スマートズーム=2 本指ダブルタップで、全体フィットならタップ位置を中心に幅フィットへ、拡大系表示中なら全体フィットへ戻るトグル(Preview.app と同じ心理モデル。受信時にピンチの累積値をリセットして誤発火を防ぐ)。Force click=**クイックルーペ**: 深押し(stage 2 遷移)している間だけルーペを表示し、離すと消える(触覚フィードバック付き。消す操作を覚える必要がない quasimode)。⌘L / l キー / 中クリックの常時表示トグルは従来どおりで、常時表示中に深押しした場合はそれを消す。発火した押下の解放ではクリック/ジェスチャを起こさない(二重発火防止) |
| シャッフル | 非決定的比較器 → Fisher-Yates(シャッフル順の再現性はもともと保証されていない) |
| 保存タイミング | ⌘Q 時にも本の状態を保存(§7.7 の穴を塞ぐ) |
| ページバーバブル | サムネイル表示の既定 OFF(§6.1 PageBarShowThumbnail)→ **ON**(旧ドメインに明示保存された値は尊重) |
| 暗号化ネスト書庫のキャンセル | 旧: ページは残り表示のたび失敗 → **解除できない子は本から外す**(§4.17 の黙殺方針に統一)。キャンセル後は同じ本で再度尋ねない |
| 保存ページ・しおりの照合キー | RecentItems/LastPages エントリに `pagepath`、しおりに `path`(いずれも**新規キー**。旧アプリは無視)としてページの書庫内パスを併記。ネスト展開の失敗や並び替えでエントリ列が変わっても同じファイルへ復元する。保存形式の既存キーは §13.2 のまま不変 |
| サムネイル見開きモード | ページ組はサムネイル生成で得た縦横比により旧 isSmallImage 規則へ**漸進的に収束**(未生成ページは縦長とみなして先に組む) |
| サムネイル一覧のグリッド | 旧: 設定の行×列固定(§6.1 Thumbnail{row,column}・§4.8)→ **セルサイズ基準の自動グリッド(Photos 風)**: ウインドウサイズとセルサイズ(defaults `ThumbnailCellSize`、80–400pt・既定 160)から行列を自動算出(`ThumbnailGridLayout.dimensions`)し、オーバーレイ上のピンチで連続拡縮(指を離した値を保存し次回以降も維持。ジェスチャ中はセル固定サイズで指に追従、静止時は余白を均等吸収)。画面送り・§4.8 のページ単位閲覧・見開きセル・EPUB の画面単位一覧はそのまま(スクロール化はしない — 「行×列が決まる」ページめくり閲覧が旧仕様の芯のため)。ズーム/リサイズをまたぐ表示位置は先頭セル組アンカーで維持(逐次換算だと床関数の丸めがピンチ中に累積し先頭へドリフトする)。旧キー Thumbnail{row,column} は 1.x 用に凍結(以後読み書きしない。新キーは追加のみで §13.5 の移行不要)。設定「表示 > サムネイル」は行/列ステッパー → サイズスライダー(applySettings 経由で開いている一覧へ即時反映)。検証: `-ThumbnailCellSize n --show-thumbnails` |
| コレクションフォルダの自動オープン | 旧: 画像ゼロのフォルダは開くのを拒否(§4.1.2 手順 3)→ **明示オープン(Finder/ダイアログ/最近使った本)のみ**中の最初の本を自動で開く。次/前の本ナビゲーションではドリルしない: フォルダ自身に着地し(統合または「画像がありません」表示)、兄弟走査の階層を保つ。ドリル候補のサブフォルダは中のどこかに画像/本があるものだけ(パッケージと行き止まりディレクトリは飛ばす)。統合ソース(書庫/PDF 入りフォルダ)が 0 ページの場合は組み立て失敗なのでドリルしない |
| Finder で表示・ファイル情報 | Finder 表示(§4.13)はメニュー(File > Finder で表示 ⇧⌘R)にも追加し、**ページの実体ファイル**(単体画像はその画像、書庫/PDF 内のページは書庫/PDF 本体。BookSource.containerFileURL)を選択表示。**ファイル情報パネル(File > ファイル情報を表示 ⌘I)は新規**: PageFileInfo が ImageIO/FileManager からセクション(概要/画像/EXIF/位置情報/ファイル)を組む。パネルの高さは内容に自動追従(画面の 85% まで、超過時のみスクロール)。EXIF の GPS 座標があるときは MapKit の地図(ピン付き)を末尾に表示 |
| レトロ日本形式 (MAG/MAKI/Pi/PIC) | 旧実装には無い**新規**。RetroImageDecoding(Core)が MAG(MAKI02。16/256 色、パディング/切出し、機種別パレットビット: X68K は機種名文字列でも 5bit 判定、1:2 アスペクト伸長、**MSX2+ YJK スクリーン 10-12** の色変換込み)、MAKI01A/B(640x400 固定、4x4 マスク+XOR フィルタ、パレットは「非 0 上位ニブル \| 0x0F」規則)、**Pi**(デルタ符号 MTF 表+繰り返し列。16/256 色、パレットは RGB 順)、**PIC**(X68000 系: 変化点+チェーン+128 スロット LRU 色キャッシュ。15/16bit と 16/256 色パレット、FM-Towns/汎用 0x1F ヘッダ対応。PC-88VA は対象外)をデコード。**判定は拡張子でなく先頭マジック**— .max(3ds Max)や .pic(Softimage 等)の同拡張子別形式は誤描画しない。ImageIO 失敗時のフォールバックとして ImageDecoding から呼ぶ。**PBM P4**(pbmplus のバイナリ 1bit。ImageIO が P4 のみ非対応)も同経路でデコードし、.pnm 拡張子も登録。**各形式は高度設定タブのトグル(RetroFormatToggle、既定 ON)で個別に無効化可能**(一覧判定 SupportedTypes とデコード両方が参照。反映は次の本から)。検証: 一次仕様(Maki-chan 文書・柳沢氏の PIC 公式仕様)+実サンプル 16 点を公式レンダリング/RECOIL とピクセル照合(テストは RETRO_SAMPLE_DIR 指定時のみゴールデン比較)。PIC2 (.p2) は公式資料(実験版仕様・作者 C ソース・ヘッダ草案 5)を発掘済みだが、最終形式 pic2.x の検証手段が無いため未対応 |
| ウインドウ位置の復元 | サイズも位置も AppKit の frame autosave("ReaderWindow")で復元する。AppKit は復元時に constrainFrameRect でウインドウを必ず画面内へ収める(解像度変更・ディスプレイ取り外し後も画面外に出ない。隔離クローンで実測)ため、**初回起動(保存フレームがまだ無い)のときだけ中央**へ置き、以降は autosave の復元に委ねる。以前は終了時に記録した画面解像度(defaults `ReaderWindowScreenSize`)が現在の画面と一致するときだけ位置を復元していたが、不一致時に呼ぶ window.center() が autosave の保存位置を上書きしてしまい、クラッシュ/強制終了で解像度記録が残らないと毎回中央へリセットされる不具合があったため撤去した(b19 の「位置が保存されない・リセットされる」報告)。**macOS 26 のタイル状態はフレームだけ復元し、タイルとしては復活させない**: タイル(フィル等)のまま終了すると autosave 文字列に tilingState JSON が付く。そのまま復元すると WindowManager がタイルを再確立して保存し直すため、以後ウインドウを動かしても古いフィルが毎回蘇る(自己永続化)。起動時に文字列を検査し、tilingState があれば JSON だけ除去してから setFrameAutosaveName を呼ぶ(ReaderWindowController.untileSavedWindowFrame)。フレーム欄は保存値のままなので、フィルで終了すれば次回も同じ見た目で起動し、外して終了すればその位置で起動する |
| 本を開くときのウインドウサイズ | 「設定 → 一般」で現在の読書ウインドウのサイズを保存すると、初めて開く本も再読する本もそのサイズで表示する。「保存したサイズを解除」で現在のサイズを維持する既定動作に戻る。登録するのは通常ウインドウの外寸（ポイント）で、適用時は現在の画面の利用可能領域に収める。フルスクリーン中と同じ合本内のページ移動ではサイズを適用しない。 |
| 表示モードの永続化と設定 UI | 旧: fitScreenMode は永続化されず毎回 0(全体フィット)で起動(§3.2)→ **defaults `FitMode`(新キー)にグローバル保存**し、次回起動時も復元。設定「表示」ペインのピッカーとメニュー ⌘1-4/キー巡回(action 42/51/52)は同じ値を共有(変更経路は ReaderWindowController.setFitMode に一本化)。方針: メニューにある設定的項目は必ず設定ウインドウにもあり、メニューは頻繁に切り替えるものの抜粋 |
| 表紙の単ページ表示 | 旧実装には無い**新規**(既定オフ)。defaults `SpreadCoverSingle`。ON のとき見開きモードで先頭ページ(表紙)を常に単ページにし、以降を (1,2)(3,4)… で組む(PageLayout.isSmall の coverSingle 判定。marks の強制ペア「1-2」が最優先)。サムネイル一覧の見開きセルも同じ規則で追従。設定「表示」の読み方向直下のトグルと、表示メニュー > 読み方向 > 「表紙を単ページで表示」の両方から切替(即時反映)。ペア判定は §4.2 どおり現在位置から局所的に決まるため、切替の瞬間だけ Book.reanchorToLeadingPartition が先頭起点の区分を歩き直して現在位置を整列させる(途中ページで切り替えても 3-4 → 2-3 のように即座に組み替わる。サイズ未取得ページは縦長とみなし、marks の強制指定は常に優先。検証フラグ `--then-toggle-cover-single`) |
| 設定ウインドウの構成 | 旧: 5 タブの TabView → **macOS のシステム設定風**(サイドバー+検索+詳細、NavigationSplitView。リサイズ可)。ペインは意味で再編: 一般(起動・履歴・記憶・アップデート確認)/本(並び順・サブフォルダ・本の端)/表示(読み方向・表紙単ページ・見開きしきい値・表示モード・補間・サムネイル)/ページ番号/ページバー/操作/キー割り当て/マウスとジェスチャ/デコーダ(高度から独立)/高度(チューニングのみ)。**キー割り当てとマウスとジェスチャは「できること別」**: 機能をカテゴリ列挙し、各行に入力(キーは実押下の捕捉、マウスは種類選択)をチップとして割り当てる。使用中の入力を選ぶと付け替え(シートで予告)。1 度でも UI から保存すると自動注入(f キー=53・h キー=55・サイドボタン)を止めるフラグ `KeyArrayUserEdited`/`MouseArrayUserEdited` が立ち、削除が定着する。h(55=網かけの表示の切替)の注入は f(53=補間の切替)と同じ条件で、未編集の保存済み `KeyArray` に素の h の行も 55 の行も無いときだけメモリ内で補い、1.x と共有する defaults へは書き戻さない。**検索**はペインごとの索引(タイトル+項目ラベル、SettingsSearch)でサイドバーを絞り込み、一致した項目名を行の下に注釈表示。選択ペインは defaults `SettingsSelectedTab`(旧 0-4 の意味を保持し新ペインは 5 以降。検証は `-SettingsSelectedTab n --snapshot-settings`、検索は `-SettingsSearchText 語` で注入)。ペインへ項目を足すときは SettingsView.searchTerms への追加も必須 |
| 書庫の並列展開プール | エントリ独立圧縮の形式(zip/cbz)のみ、ArchiveEntryExtractor(独立した KaitoKit エンジンの actor)を最大 3 つプールし、未スプールのページ展開をエントリ間で並列化(PDFSource のレンダラープールと同型)。空き再利用が最優先で全員使用中のときだけ成長(直列読みでは 1 つのまま)。エントリ数不一致(差し替え)は成長を止めてメイン書庫の直列展開へ。solid 形式(rar/7z 等)は従来どおり直列 |
| 縮小リサンプルの GPU 化 | 表示ピクセルへの縮小を CoreImage(Metal)の Lanczos で行う(LanczosDownscaler)。従来の CGContext 高品質補間(CPU)はフォールバック。SDR の RGB 出力は対象ウインドウの表示色空間へ GPU で変換する(未取得時は主画面、最後に sRGB)。単一チャンネル・8bit 以下・不透明な灰色は Generic Gray Gamma 2.2 の L8 を使う。画面外スナップショットは sRGB。初回表示も同じ色空間へ主スレッド外で変換し、合成時の色変換と追加コピーを避ける。CIImage(cgImage:) は CG と同じ向きのため反転補正は不要(色・向きの回帰テストあり) |
| 次スプレッドの事前リサンプル | refreshDisplay 後、進行方向の隣接スプレッド列(Book.predictedAdjacentSpreads が moveNext/movePrevious と同じ規則で予測)を表示ピクセルサイズ(ReaderView.predictedResampleSizes)へ先行リサンプルし、ImageResampler のキャッシュに載せる。めくった直後の最初の描画から等倍のシャープな画像になる。先へ進む量は**メモリ予算内**(PreresamplePolicy: 1 ページの表示サイズ×枚数 ≤ 物理メモリの 1/8・最大 4GB。通常の非 ML は最大 8 ページ・4 見開き。ペアは分割しない)。**ML 品質(超高/最高)は 1 ページ数秒かかるため通常でも次の 2 見開き(最大 4 ページ)まで**、省エネ時(低電力モードまたは温度圧迫)と**アプリ非前面時は次の見開きだけ**(ML は 2 ページ、非 ML は 4 ページ)。バイト予算は従来値を維持(ML・省エネは 4/64・2/64。§5)。**ウインドウが見えていない間**(`NSWindow.occlusionState`: 隠蔽・最小化・アプリ非表示)は始めず、進行中の SR は次のタイル境界で止め、可視に戻ったら一度だけ組み直す(モードが変わらない隠蔽通知では組み直さない)。ImageResampler のキャッシュは件数制(8)から**バイト基準 LRU**(物理メモリの 1/5・最大 12GB=先読み予算+表示中・ルーペ分の余裕、メモリ圧迫の段階で実効上限を 1/2・1/4 に下げて normal まで保つ。§5)に変更。リサンプル済み(高品質化・ML 超解像)画像は再計算が高価なため広めに確保する(旧 1/6・最大 4.5GB はデコードキャッシュ 16GB に比べ使用率が高く大容量機でキャップが早く効いていたため引き上げ)。現スプレッドのリサンプルと競合しないよう 250ms 遅延+**表示中スプレッドの補間完了を待ってから**積む。SR は表示優先のジョブキューを使い、先読みは次のタイル境界で表示へ実行権を渡す。表示の全タイル完了後、保持した入力・出力バッファと次のタイル位置から再開し、完了済みタイルを再計算しない。同一キーへ合流した表示は共有計算を昇格させる。ページ送りで止めるのは旧計画だけとし、ページ処理は `PreresampleJobs` が計画とは別に所有する。新予測を 250ms の待機より前に確定して計画外を停止し、計画内と表示対象のキーは同じ処理へ合流する。保持は計画のページ数内(ML は最大 4 ページ、表示へ移った既存処理は表示用)で、隠蔽・閉窓・本の切替では全先読み処理を取り消す。不要なページは最後の待ち手の取消しを内側の共有タスクへ伝え、次のタイル境界で停止する。取消し後の代替結果は ML 完成キーへ保存しない。表示世代が進んでいたら残りを捨てる |
| ページめくり効果 | 旧実装には無い**新規**(既定オフ)。defaults `PageTurnAnimation`(0=なし/1=フェード/2=スライド/3=ズームフェード/4=ページカール)。フェード/スライドは CATransition(スライドは読み方向連動: 右→左読みで進むと新ページが左から入る。PageTurnAnimation.entersFromLeft)、ズームフェードは container への軽い拡大+フェード。**ページカール**は本式のめくり: 画面をノド(中央)で左右に分割し、空く側の半面をストリップ列(12 本)として 0→π 回転+外側ほど大きい曲げ角(sin θ 比例)で紙のしなりを表現(piecewise 円筒近似。幾何は PageCurlGeometry の純関数)。リーフの表=旧内容の空く側半面、裏=新内容の着地側半面(実際の紙の裏=次のページ)で、α が π/2 を跨いだストリップから discrete キーフレームで裏面に切替。裏面用の複製は **180° 回転**(水平だけでなく垂直も反転): 裏面描画の向きは机上の行列計算では決められず、**CARenderer による実描画テスト**(PageCurlRenderTests: 実物の ReaderView に実経路のスナップショットを流し、終端の絵=ライブ表示の絵をピクセル比較する自己校正方式)で確定した。リーフは**帯(横割り 24)×ストリップ(縦割り 12)のパッチ格子**で、ストリップ角は α = min(π, θ×(1+curl×外側度)×(1+lead×下端度)) の巻き込み+ねじれモデル(自由端が先に裏返って丸まる Apple Books 風の剥がれ方で、**下の帯ほど先行**して下の角から持ち上がる)。ノイズ対策: ねじれは序盤に集中させ二乗フェードで中盤に 0 へ(帯間の食い違い=階段状の横線を消す)、パッチは 1.2pt 重ねる(丸め由来のヘアラインを消す)。**影はパッチに載せない**(パッチ毎の陰は重なり部分で二重に暗くなり格子が見える。過去実装の反省点): 幾何(ロール頂点の投影 x)に追従する単一レイヤー群 — 投影影(広く柔らかい)+接触影(芯)+綴じ目の陰影+着地側の影。紙の縁ハイライトは不採用: リーフは「画面の半分」でありページ実体より広いため、ページが画面より小さいとき明線が黒背景まで届いて白線ノイズになる(実装後に撤去)。ページ束の表現もユーザー判断で不採用。濃さはいずれも sin θ 比例で始端・終端は消える。キーフレームは 48 分割(120Hz 表示でも補間段差なし)。メモリ圧迫時はオーバーレイ(スナップショット 2 枚)を即時解放。白ページの行輝度走査でシームを検出する実描画テストあり。どの帯も連結はノドから始まるため**綴じは離れない**(リーフ全体の面内回転で角先行を作ると上端がノドから浮く。過去実装の反省点。ノド起点は幾何の単体テストで固定)。角に応じた陰(パッチ毎)と着地側の影も付く。非公開の CATransition "pageCurl" は macOS 26 ではフェードにフォールバックすることをプローブで確認済み(採用不可)。着地側には旧内容を静止表示する。**スナップショットの向きに注意**: flipped ビューの layer を直接 render すると上下逆の像になるため snapshotContent が補正する(この取り違えが「着地側が上下反転」の原因だった。裏面は水平の鏡像を貼って正像に戻す。自動のめくりは新内容のスナップショットをはじめから反転して描き、スワイプ追従と EPUB は正像の複製を反転する)。**スワイプ追従**: 設定がページカールのとき、2 本指スワイプはオーバーレイを speed=0 で組んで timeOffset を指の移動量(350pt でめくり切り)でスクラブする。モデルは追従開始時に先へ進めておき、確定=残り再生、取消=巻き戻してからモデルを戻す(スワイプの向きが次/前ページに割り当てられている場合のみ追従。修飾キー付き・別割当・端到達は従来動作)。オーバーレイ構築は PageCurlOverlay(静止フレーム版 makeStatic がテスト用)。完了時にオーバーレイごと除去。回転表示・ルーペ表示中とリサイズ時は省略/打ち切り。適用はページ送り(次/前/半ページ・スライドショー)のみで、ジャンプ・設定変更の再表示には付けない(ReaderWindowController.pendingTurnForward の消費方式)。「視差効果を減らす」で自動無効。設定「表示」ペインと表示メニューの両方から切替(§7.5 の不変条件)。**めくりに使う絵はフィルタ済みを優先**: 表示前にリサンプル済みキャッシュを照会のみで引き当て(ImageResampler.cached → setPages の preResampled)、命中すれば最初のレイアウト=めくりのスナップショットから完成画像(ML 高画質化込み)が入る(次スプレッドの事前リサンプルが温めているため通常のページ送りはほぼ命中。未命中は従来どおり原画で開始し完成後に差し替え)。検証フラグ `--then-next-page` |
| メニューのキー割当の互換 | 旧 §8.1 のメニューショートカットを踏襲: ⌘, / ⌘O / **⇧⌘O(最後の本)** / ⌘W / ⌘1-4(表示モード)/ **⌘5・⌘6(回転)** / ⌘M。**編集メニュー**(⌘Z/⇧⌘Z/⌘X/⌘C/⌘V/⌘A、FirstResponder 接続)も旧同様に用意 — 無いとテキスト欄(パスワード・しおり名・ページ番号)でコピペのキーが効かない。旧の ⇧⌘F(フィルタ)は機能ごと見送り(§2.2)。リフロー EPUB の本文検索追加に伴い、**⌘F は検索へ再割当し、フルスクリーンは macOS 標準の ⌃⌘F へ移す**。検索の次/前は ⌘G / ⇧⌘G。新規追加: ⇧⌘R(Finder 表示)/ ⌘I(ファイル情報)/ ⌘T(サムネイル)/ **⌘L(ルーペ。旧実装はキー l のみでメニューなし。メニューからも切替可、チェックマーク付き)** |
| 補間=描画品質 5 段階(ML 高画質化統合) | 旧「補間」(4 種)と 2.0b16 の「圧縮ノイズ低減」を **UI 上 1 本の「補間」5 段階に統合**: なし(ニアレスト)/標準(高品質縮小)/高(+MetalFX 拡大)/**超高(+waifu2x の ML ノイズ除去)**/**最高(+Real-ESRGAN の ×4 ML 超解像)**(RenderQuality enum。設定「表示」ペインと表示メニュー「補間」の両方から選択・§7.5 の同値性維持。メニュー経由の ML 選択も NSAlert で同意を取る)。**保存は旧互換の 2 キーの組合せ**(SettingsStore.renderQuality): `Interpolation` は旧 0-3 のまま(1.x と共有するドメインに未知値を書かないため。なし→1/標準→0/高以上→3)、ML 段階は `NoiseReductionLevel`(超高→3/最高→4)。読み出しは ML 段階優先、旧「低」(2)は標準扱い(選択肢からは廃止)、旧 CI 弱・中(NR 1-2)は表示上は基礎補間だがパイプラインでは従来どおり効く。f キーのトグル(toggleInterpolationNone)は ML 段階も含めた品質単位で往復。**全ページ対象**(2.0b16 の JPEG 限定は撤廃 — waifu2x/Real-ESRGAN はアニメ・漫画絵全般の高画質化に有効なため)。適用範囲(メイン表示のみ/+ルーペ/原寸も。`NoiseReductionScope`)は ML 段階に対して従来どおり。モデルは 2 つとも**本リポジトリのリリース資産(models-1 タグ)から自前配信**(外部リポジトリの構成変更・消失に影響されない): **超高 = waifu2x anime_noise2(MIT、約 1.2MB。imxieyi/waifu2x-mac から無改変で再配布、元重みは nagadomi/waifu2x。帰属表示とライセンス全文はリリース資産 LICENSES-models.txt)**、**最高 = Real-ESRGAN x4plus anime 6B(BSD-3-Clause、© 2021 Xintao Wang)**の自前 CoreML 変換(`Scripts/convert-realesrgan.py`、fp16 約 9MB、PyTorch パリティ最大誤差 0.003)。いずれも**初回選択時の同意後・必要時にのみ** DL し SHA-256 ピン照合→コンパイル→Application Support/Models にキャッシュ(同意フラグ `NoiseReductionMLAccepted` / `NoiseReductionSRAccepted`、取得共通処理は MLModelInstaller、状態表示は MLModelInstallStatus.noise / .superResolution)。waifu2x は 128px タイル+7px 文脈で 1 タイル約 2ms(MLNoiseReducer)。Real-ESRGAN は入力 [1,3,256,256] の 0-1 → 出力 [1,3,1024,1024]、内容 240px タイル+8px 文脈で 1 タイル約 46ms(MLSuperResolver)。×4 はリサンプル前段で行い後段の表示縮小で画質向上を得る設計のため、**等倍系(ルーペ・原寸)は超高へ格下げ**(cappedForOriginalSize)し、**長辺 2048px 超の元画像も超高へフォールバック**。タイル継ぎ目は「マージン捨て」だけでは不十分(GAN は平坦部のトーンがタイル毎に Δ1-2 階調揺れ、帯として見える。実測): 右・下へ margin 分を余計に書き、次のタイルが**線形フェザーで合成**+8bit 量子化の残段差は **Bayer 8×8 の秩序ディザ**で分散(いずれも決定的処理)。×4 結果は HEIC でディスクキャッシュ(Caches/jp.coo.cooViewer/SuperRes/、キー=リサンプルキー+元サイズの SHA-256、サムネイルと同じ保持日数で起動時トリム)。未導入・失敗・XCTest 時は 1 段ずつフォールバック(最高→超高→中相当の CI)。メイン表示は ImageResampler のリサンプル前段で適用しレベル込みのキーでキャッシュ(事前リサンプルも同一条件)、ルーペは超解像前、原寸はフル解像度デコード後に適用 |
| 網かけの表示 | 旧実装には無い**新規**(既定は「スキャンのまま」)。「本の見え方に近づける」にすると、紙の本では見分けられない細かい網点をなめらかな階調にまとめる(粗い網点・線・文字は残す)。**変えるのは明るさだけ**で、ファイルの色は保つ(1 チャンネルのグレーのソースはグレー、色なしと判定した RGB のソースは輝度の差を各チャンネルに足した RGB、カラーページは素通し)。新設 Int キー `HalftoneDisplayMode`(0=スキャンのまま/1=本の見え方に近づける。既定 0)と `HalftoneDisplayStrength`(0=控えめ/1=標準/2=強め。registerDefaults で既定 1)。描画品質と同じく**全体の設定**で、本ごとの状態(v2 ストア)には入れない。1.x はこれらのキーを読まない。未知の値は既定として読み、書き戻さない。強め は高さ 800 px 未満のページでは 標準 に留める。UI: 表示メニュー「網かけの表示」(「補間」の後。2 つの選択・区切り・強さ 3 段階。キーイクイバレントなし。リフロー EPUB では全項目を、切っている間は強さを無効にする)、設定「表示」ペインの「網かけの表示:」「強さ:」と説明文(エンジンが GPU を使えず CPU だけで動いているときは注記を足す)、設定検索の語(網点・スクリーントーン・モアレ ほか)、キー操作 55「網かけの表示を切り替え」(既定 h。注入の条件は「設定ウインドウの構成」の行)。入れている間は最初の表示も処理済みのページを待ち、未処理の画素を一度も出さない(キーを押し続けると途中のページを飛ばす)。**処理するのは本のページの画像だけ**: PDF・サムネイル(一覧とページバーのバブル)・原寸表示パネル(View Original)・WebKit でラスタライズする FXL のページ・リフロー EPUB は処理しない。素通しの条件・段の順・キャッシュの印・失敗時の扱い・省エネとメモリは §5。アクティビティ窓に「網かけの表示」の節(入れているか、このプロセスでエンジンが動いたときだけ出す)。検証フラグ `--dump-print-appearance-stats` / `--then-toggle-halftone`(development-guide §2) |
| オープン進捗表示 | 旧実装には無い**新規**。開くのに 0.35 秒を超えたら中央に HUD(スピナー+「“名前” を開いています…」)。統合ソースの組み立て中は「書庫 n/m」の進捗を併記(NestedFolderSource の進捗コールバック)。ドリルダウン中は畳まず引き継ぐ |
| EPUB 対応(Washi 統合) | 旧実装には無い**新規**(cooViewer-c6s)。EPUB 3 の解析・描画は**独立 SwiftPM リポジトリ(兄弟チェックアウト `../Washi`)**(MIT・依存ゼロ・macOS 14+。詳細は `../Washi/README.md`)が担い、cooViewer はそれを利用する。**ビルド統合**: Xcode は legacy build location(build/ 直下)とパッケージ参照を併用できないため、SwiftPM 参照ではなく `Scripts/build-washi-framework.sh` が `Frameworks/Washi.framework` を組み立てて埋め込む(KaitoKit と同じ方式。Washi のソース更新後は `rm -rf Frameworks/Washi.framework` で再ビルド)。**形式の振り分け**は `openBookFlow` の 1 点(全オープン入口が `openBook(at:)` に合流するため): ①**固定レイアウト**(日本の漫画配信の標準形)→ `EPUBSource` が「1 XHTML = 画像 1 枚」構造(電書協 FXL テンプレートの SVG ラッパー含む)から画像を直接取り出し**既存の画像パイプラインへ**(先読み・見開き・ページカール・ルーペ・サムネイルすべて有効。複雑ページのみ WKWebView ラスタライズ)。spine の `page-spread-left/right/center` と `page-progression-direction` は ComicInfo ヒント(章=nav 目次、シリーズ=belongs-to-collection、右綴じ=Manga 相当)へ写像。②**リフロー**(縦組み小説等)→ **同じリーダーウインドウの EPUB 表示モード**(`ReaderWindowController+EPUB.swift` が readerView と Washi の `EPUBReaderView` を入替表示。独立ウインドウにしないのは PDF 等と操作感を揃えるため — 同一の開閉・次/前の本・メニュー・履歴・章メニュー(nav 目次)・D&D が働く)。版面は **Apple Books に倣う**: ウインドウ幅で単ページ⇔**見開き 2 ページ**を自動切替(横書き=標準 multicol 2 カラム、縦書き=`-webkit-column-axis: horizontal` の半幅ページボックス〈WKWebView 専用・実測検証済み。アンカー位置はプローブで自己校正〉)、中央にノド(内容幅の約 7%)、**ノンブルは各ページの下部中央に素の番号**(書名はウインドウタイトルが担い、ページ面に柱は置かない。ただしページ番号ラベル「N-M/総数 (章題)」の下配置(PageNumPosition 2/3)ではホストの不透明帯ラベルとノンブルが重なるため、その配置に限りノンブルを抑止しラベル一本にする=`epubShowsFolio`。上配置 0/1 は上隅ラベル+下中央ノンブルで両立)。表紙等の画像単独ページは見開き時も単独の中央フィット。**配色はシステム外観に追従**(ライト=紙白/ダーク=Apple Books 系のほぼ黒 + 明灰文字、`color-scheme` 注入。EPUBReaderTheme で固定も可)。縦組みは「標準 multicol の縦積みカラム+無アニメーションジャンプ」方式(Bibi/Readium CSS と同じ実証済みモデル。行が途中で割れない)、ルビ・縦中横・圏点・右綴じは WebKit ネイティブ+電書協互換 CSS(`-epub-`/`-webkit-` 別名は WebKit が解釈)。**キーバインドは resolveKey まで共有**し(fitMode 0、readsFromLeft=綴じ方向。switchAction の対称入替も効く)、実行だけ EPUB 用の縮小ディスパッチャ(WKWebView がキーを食うためローカル NSEvent モニタで捕捉)。メニューは同名セレクタ実装で MainMenuBuilder 無改修。**水平スワイプ/ホイールめくり**は Washi が内部でめくるため、`EPUBReaderSettings.horizontalWheelTurnsPages`(= SwipeToTurnPage でゲート)と `reversesHorizontalWheelTurn`(向きを画像本のスワイプめくりへそろえる。反転条件 = `bookRTL != (実効綴じ方向 != FlipSwipeDirection)` を `currentEPUBReaderSettings` が算出。混在方向コレクションでは Washi が本の宣言方向でめくる差もここで吸収)で画像本と対称にする(監査 #2。既定=画像本と一致するため通常は無反転)。**ハードウェアのスワイプ/回転**は EPUB モードでも `.swipe`/`.rotate` のローカル NSEvent モニタ(`installEPUBGestureMonitorIfNeeded`)で拾い、画像本と同じスワイプ仮想ボタン(swipeDown=次の本/swipeUp=前の本/水平=前後ページ・回転)へ写像して `performEPUB` へ流す(写像は `ReaderView.swipe(with:)`/`rotate(with:)` と同一。カスタム割当も尊重。監査 #10)。**残差**(bd cooViewer-252): 2 本指スクロール由来の水平スワイプは Washi の scrollWheel がめくりに使うため、そこへの**カスタム(非ページめくり)割当だけ**は EPUB で効かない(常に前後ページめくり=#2 の向き整合済み)。core の縦スクロール読みを壊す risk があるため scrollWheel の横取りはしない — 同じカスタム割当は 3 本指スワイプで発火する。**読書位置**は v2 ストアに `lastReflowPosition`(spine index+進行率 0..1。オプショナル追加なのでスキーマ互換)として保存し、復元ゲート(§7.3 write-time 意味論)・**GoToLastPage(0=確認/1=自動/2=無効。確認は全体進行率%で表示)**・移動追跡の urlBookmark・ループ設定 2 の「前の本を末尾から」(atLastPage)は固定ページと共有。**DRM**(ADEPT/LCP/FairPlay)は指紋検出して明示アラート(§4.17 黙殺の例外: ファイルは正常で原因がストア保護だと分かるため)。フォント難読化(IDPF/Adobe)は Washi が透過解除。**全文ページ数は census**(`EPUBPaginationCensus`: 画面外 WKWebView で全 spine 項目を本番と同一メトリクス・同一 `__washi.setup()` で実測。フォント倍率・寸法・見開き切替で再実測、メトリクスキーでキャッシュ)が供給し、ページ番号表示「N-M/総数 (章題)」・ページバーのページ単位進捗/ジャンプ・0-9 の%ジャンプを画像本と同じ意味論にする(census 完了までは spine 近似でバーのみ)。**EPUB 専用の設定ペイン**(SettingsPane.epub=rawValue 10): 文字サイズ(EPUBFontScale。倍率≠1 のときは body をルート相対 1rem に正規化し、`font-size: medium` 等の絶対指定の本にも効かせる)・版面余白(EPUBPageMargins: 狭い/標準/広い→insets 写像)・本が指定しない場合の既定フォント(EPUBDefaultFont。html レベルへ !important なし注入=本の指定が最優先)・ピンチトグル。**コレクション統合**: フォルダ内の FXL EPUB は統合ソースの子になれる。リフロー EPUB は**表紙 1 ページの代理エントリ**(`ReflowEPUBPlaceholderSource`・`PageEntry.reflowEPUBURL`。表紙が無い本はタイトルカード合成。見開きには決して混ぜない)として合本に入り、表示到達で自動的に EPUB モードへ(前進=先頭/復元、後退=末尾)、巻端で合本の隣接エントリへ復帰(合本自体の巻端は §4.3.4 のループ規則)。コレクション文脈では次/前の本=コレクションの隣の本、**キー/マウスの綴じ方向解決はコレクションの readMode に従う**(`EPUBCollectionContext`。表示は本の宣言どおり — 混在方向のコレクションで操作系が本ごとに反転しない)。子 EPUB は履歴(最近使った本)に入れない。**サムネイル一覧(t / §4.8)**も EPUB 対応: セルは表示と同じ「画面」単位(単ページ/見開き 1 面)で census のページ割り・全文ページ番号に一致し、Washi の画面外レンダラ(EPUBScreenThumbnailRenderer。本番と同一メトリクス+現テーマ配色、FXL 項目はラスタライザ委譲、FIFO 直列)が生成、既存オーバーレイへは BookSource アダプタ(EPUBScreenThumbnailSource)で供給。出力の長辺は `maxPixelSize: Int` でピクセル数を指定し(省略時 320 px)、表示倍率の補正は Washi に任せる。単体・合本の EPUB 画面キャッシュは描画条件キーの `pixels:2` で旧ポイント指定の過大画像と分離し、旧フォルダは既存の期限切れ削除で回収する(画像本のキーは変更しない)。census 未完了時は章単位にフォールバック。クリックで該当位置へジャンプ、表示中のページ送りキーは一覧の画面送りに転用。**コレクション(合本)の一覧では代理ページを census の画面セル列へ「全ページ展開」**(EPUBScreenMetrics=画面計画の単一の正、EPUBScreenAtlas=リーダー外の census/サムネイル、EPUBAtlasStore で LRU 共有、CollectionThumbnailPlan が展開とジャンプ先を対応付け)。クリックでその位置へ直接入場(atLocator が復元より優先)。EPUB 内(コレクション文脈)から開いた一覧も合本全体を表示し、実ページへの復帰・同一/別 EPUB の位置への横断ジャンプができる(census 失敗の本は表紙 1 セルのまま)。**画面外 WebKit の教訓**: 最初の JS 実行を低 QoS(.utility の先読み等)の継承優先度で発行すると応答が永久に返らない(実測)— ラスタライザ/census/サムネイルのジョブは明示的に .userInitiated で回す。**ページバー/ページ番号も合本全体基準**(CollectionPageMap: 画像=1・リフロー EPUB=census ページ数の通し。書庫内 zip・サブフォルダと同じ §3.4 意味論): EPUB 内でも「全体 N/総数」を表示し、バードラッグ・0-9 の %ジャンプは全体基準で 画像ページ復帰/EPUB 内移動/別 EPUB への横断を振り分ける。開いている本の census はリーダー実測を流用し、未計測の巻は暫定 1 ページで表示→計測でき次第差し替え、欠落があれば未完マップとして**欠落巻だけ再計測**(毎ナビゲーション再解析しない上限つき。読了した巻のリーダー census が出れば上限後でもゼロコストで取り込む)。census が恒久的に取れない巻(DRM 等)は表紙 1 セルのまま。書庫内の固定レイアウト・画像のみの EPUB は画像ページへ、リフロー EPUB は代理ページへ展開する。リフローの本文は表示・census・サムネイルの要求時に親書庫からメモリで読み、暗号化祖先下では既存の容量制限を適用する。入れ子の上限は書庫・フォルダ共通の2段。子 EPUB の保存キーは外側の実書庫と各階層のエントリ名・同名出現順から作り、移動は実書庫のファイルブックマークで追跡する。本文の版は内容の SHA-256 で識別し、しおりと読書位置は同じ巻に引き継ぐ。検証: `--open x.epub --snapshot`(EPUB 窓は takeSnapshot 合成)+ `--then-next-page`(--then-* 系はコマンドライン順に逐次実行)+ `--show-thumbnails` |
| 自動更新 | 旧実装には無い **Sparkle 2** による自動更新を追加(2.0b3〜)。フィードは master の `appcast.xml`(raw URL)、更新 zip は EdDSA 署名。フレームワークは公式バイナリ配布をバージョン+SHA-256 固定で取得(`Scripts/fetch-sparkle.sh`)。検証スナップショット実行(`--snapshot`)ではアップデーターを起動しない。**自動チェックの有無・周期(毎日/毎週/毎月)・自動ダウンロード**は設定「一般」ペインの「ソフトウェアアップデート」セクションで変更でき、起動済み `SPUUpdater` へ即時反映される(`UpdateSettingsSection` / `UpdaterViewModel`。永続化は Sparkle の UserDefaults キー `SUEnableAutomaticChecks`/`SUScheduledCheckInterval`/`SUAutomaticallyUpdate`)。updater 未起動のスナップショット/XCTest では nil を注入し UserDefaults 直読みで UI のみ成立させる |

---

## 3. 新実装のモジュール構成

```
CooViewer/
├── App/
│   ├── main.swift                  — NSApplication 起動
│   ├── AppDelegate.swift           — ライフサイクル・文書オープン・起動時キャッシュ掃除・
│   │                                 Sparkle 自動更新
│   ├── VerificationCommandLine.swift — 検証用スナップショット引数の読み取りと実行
│   │                                 (development-guide.md 参照)
│   └── MainMenuBuilder.swift       — メニューバー構築(しおり/最近使った本の
│                                     サブメニューは NSMenuDelegate で動的再構築)
├── Core/
│   ├── Source/
│   │   ├── BookSource.swift        — プロトコルと既定実装
│   │   ├── BookSourceFactory.swift — URL からソースを生成・EPUB 解析結果を再利用
│   │   ├── PageEntry.swift         — ページの同一性・パス・日付(ソートと表示で共有)
│   │   ├── FolderSource.swift      — 不変・並列。フォルダ走査(readSubFolder §4.1)
│   │   ├── ArchiveSource.swift     — actor。KaitoKit ラッパ+ローカルスプール+
│   │   │                             書庫内書庫/PDF のネスト統合(§5)
│   │   ├── PDFSource.swift         — actor。PDFKit(ページ毎独立レンダリング+
│   │   │                             レンダラープールで並列化)
│   │   ├── NestedFolderSource.swift — actor。フォルダ内書庫/PDF の合本(組み立ては
│   │   │                              幅 4 並列、登録は候補順に直列)
│   │   ├── EPUBSource.swift        — actor。固定レイアウト EPUB(Washi。単一画像
│   │   │                             ページの直接デコード+複雑ページの WebKit
│   │   │                             ラスタライズ。§2.4 EPUB 対応)
│   │   ├── EPUBStagingArea.swift   — actor。ファイルからの EPUB オープン入口。マップ不可
│   │   │                             ボリュームの本をローカルへ 1 回コピーしてマップ(§5)
│   │   └── NestedUnlocker.swift    — actor。ネスト書庫のパスワード解除係(1 冊で共有)
│   ├── Book/
│   │   ├── Book.swift              — @MainActor。ページ列・現在位置・見開き(§4.2)・
│   │   │                             ナビゲーション・先読み・サイズ索引
│   │   ├── PageLayout.swift        — 見開き合成判定(marks + 740 比率+表紙単ページ)
│   │   ├── LoopPolicy.swift        — 本の端を超えたときの動作(LoopCheck の保存値の解釈。§4.3.4)
│   │   ├── ReadMode.swift
│   │   ├── PageBookmark.swift      — 固定ページのしおりと保存済み設定の値型
│   │   └── CollectionPageMap.swift — 合本の全文ページから実ページ/EPUB 位置への対応表
│   ├── Cache/
│   │   ├── PageCache.swift         — @MainActor。Book 専用の同期 LRU+圧迫トリム(§5)
│   │   ├── ByteBudgetLRU.swift     — バイト予算で追い出す LRU の索引(PageCache・
│   │   │                             ImageResampler・ThumbnailCache が一つずつ持つ)
│   │   ├── ReadingResourceDefaults.swift — 読み込み・キャッシュの標準予算
│   │   └── ThumbnailCache.swift    — actor。メモリ+ディスク(HEIC)、
│   │                                 世代一致の待ち手管理・失敗記録
│   ├── Rendering/
│   │   ├── ImageResampler.swift    — 表示ピクセルへの事前リサンプル(§5 描画品質)+
│   │   │                             ノイズ低減の振り分け(最高→強→CI)
│   │   ├── MetalFXUpscaler.swift   — MetalFX Spatial 拡大(RGBA 正規化+段階適用)
│   │   ├── NoiseReduction.swift    — レベル/適用範囲 enum+CINoiseReduction(弱・中)
│   │   ├── MLModelInstaller.swift  — ML モデルの DL・SHA 照合・コンパイル・ロード共通処理
│   │   ├── MLNoiseReducer.swift    — 強: waifu2x ノイズ除去(CoreML、128px タイル)
│   │   ├── MLSuperResolver.swift   — 最高: Real-ESRGAN ×4 超解像(CoreML、240px タイル
│   │   │                             +フェザー合成+ディザ、HEIC ディスクキャッシュ)
│   │   ├── DisplayCapPolicy.swift  — ウインドウ実寸に応じたデコード上限(1024 刻み)
│   │   ├── ReaderDisplaySettings.swift — 表示モード・補間の値型(UI 非依存)
│   │   ├── PageImageDecoding.swift — 本のページのデコードの入口(フォルダ・書庫・EPUB の単一画像
│   │   │                             ページ。網点処理の要求があれば prepare→エンジン→色の復元→縮小。§5)
│   │   ├── PrintAppearanceService.swift — 網点処理の実行役(エンジン 1 つを専用の直列キューで。
│   │   │                             表示優先の順・間引き・追い越し・準備・作業域の解放。§5)
│   │   ├── PrintAppearanceLifecycle.swift — 網かけの表示の切 ↔ 入でエンジンを準備・解放
│   │   └── ResampledPage.swift     — 完成画像と取得時の補間・ノイズ低減条件・網点処理の印
│   ├── Sort/PageSorter.swift       — 自然順ほか SortMode 全種(§4.4.3)
│   ├── ImageDecoding.swift         — ImageIO デコード(HDR ゲインマップ・SVG・
│   │                                 レトロ形式へのフォールバック)
│   ├── RetroImageDecoding.swift    — MAG/MAKI/Pi/PIC/PBM P4 の独自デコーダ
│   │                                 (先頭マジック判定・形式別トグル)
│   ├── AnimatedImage.swift         — アニメ画像の全フレーム読込
│   ├── SupportedTypes.swift        — 対応拡張子の判定(書庫・分割書庫・画像)
│   ├── MediaProfile.swift          — 置き場所の速度別ポリシー表+SourceReadGate
│   ├── MediaSpeedProbe.swift       — ボリューム速度判定(statfs/IOKit/実測)
│   ├── ByteSequence+LowercaseHex.swift — バイト列の小文字 16 進表記(SHA-256 から作る
│   │                                 保存ファイル名・履歴キー)
│   └── PageFileInfo.swift          — ファイル情報パネルの内容組み立て(EXIF/GPS)
├── Input/
│   ├── ReaderAction.swift          — 全アクション enum(旧番号 §5.5-5.6 は移行用対応表)
│   ├── Bindings.swift              — 旧 6 配列互換の読み書き・解決順(§5.3)・
│   │                                 switchAction(§5.4)・既定バインディング
│   ├── BindingCatalog.swift        — 設定の「できること別」表示の写像(キーとマウスの共通部分。
│   │                                 固有の部分は KeyBindingCatalog / MouseBindingCatalog)
│   ├── GestureActionPolicy.swift   — 画像/EPUB 共通の水平ページ送りトグルと方向反転
│   └── ActionNames.swift           — 表示名(設定のバインディング編集用)
├── UI/
│   ├── Reader/
│   │   ├── ReaderWindowController.swift(+Input/+Library/+Thumbnails/+EPUB 拡張。
│   │   │                             +EPUB はリフロー EPUB の同ウインドウ表示モード)
│   │   │                           — 開くフロー・表示更新・入力ディスパッチ・
│   │   │                             付随機能・ページ番号/バーの配置と自動隠し・
│   │   │                             オープン進捗 HUD・ウインドウ位置復元
│   │   ├── EPUBReadingSession.swift — 一冊のリフロー状態と明示的な終了。
│   │   │                             検索状態は EPUBSearchSession が所有
│   │   ├── ReaderWindowController+Collection.swift / CollectionPageMapState.swift
│   │   │                           — 合本の往来・対応表の構築要求と再試行予算
│   │   ├── ReaderWindowController+EPUBSearch/EPUBBookmarks/EPUBFootnotes.swift
│   │   │                           — 機能ごとの UI 配線とセッション同一性の照合
│   │   ├── ReaderView.swift        — layer-backed。1/2 ページ配置・フィット・回転・
│   │   │                             内部スクロール端判定・リサンプル差し替え・
│   │   │                             アニメ再生
│   │   ├── PageBarView.swift       — ページバー(色・進捗・クリック/ホバー)
│   │   ├── LoupeController.swift   — ルーペ(オーバーレイ CALayer 方式+超解像)
│   │   ├── FileInfoView.swift      — ファイル情報パネルの描画(地図含む)
│   │   └── PlaceholderImage.swift  — 壊れページ等の実行時生成プレースホルダ
│   ├── Thumbnails/ (SwiftUI)       — ThumbnailOverlayModel / ThumbnailOverlayView /
│   │                                 ThumbnailGridLayout(ウインドウ内オーバーレイ §4.8)
│   ├── Bookmarks/ (SwiftUI)        — BookmarkEditorView(しおり編集シート §4.7.2) /
│   │                                 BookmarkEditorScaffold(画像本と EPUB に共通の枠) /
│   │                                 EPUBBookmarkLogic(リフロー位置の一致・編集解決)
│   ├── Activity/                   — ActivityMonitor / ActivityView(SwiftUI)/ HalftoneActivity
│   │                                 (アクティビティ窓の網かけの表示の節と
│   │                                 --dump-print-appearance-stats の JSON)
│   └── Settings/ (SwiftUI)         — SettingsView(システム設定風サイドバー+検索。
│                                     9 ペイン)+ SettingsSearch + KeyBindingsPane +
│                                     ReaderSettingsSnapshot(applySettings が比べる
│                                     設定の控え。§7.5)
├── Persistence/
│   ├── SettingsStore.swift         — 型付きアクセサ。旧キーを直接読み書きし、色/
│   │                                 フォント等の旧 NSArchiver データは読み替え(§13.5)
│   ├── BookHistoryStore.swift      — 本ごとの状態の v2 ストア(1 冊 1 JSON+
│   │                                 recents.json。旧キーは初回に一括インポート)
│   ├── BookHistoryKey.swift        — v2 ストアの鍵(リンクを解決したパス)と、メインアクター外での
│   │                                 解決(§7.2・§7.3)
│   ├── BookStateRecord.swift       — JSON の互換読み取りと純粋な状態更新規則
│   └── ReadingStateSnapshot.swift — 一冊の位置・設定・しおりを同じ保存要求へ束ねる
└── Resources/
    ├── Localizable.xcstrings       — ja/en
    ├── Credits.rtf                 — KaitoKit・Washi・Sparkle・ML モデルの表記
    ├── *-LICENSE.txt / KaitoKit-NOTICE.txt — 第三者のライセンス全文(KaitoKit・Washi・
    │                                 Sparkle、KaitoKit の Unicode CLDR 由来データ)
    └── AppIcon.icon ほか
CooViewerTests/                     — ソート・ソース(スプール/暗号化 zip/ネスト含む)・
                                      Book・バインディング移行・履歴・キャッシュ・
                                      リサンプル/MetalFX 色回帰・レトロデコーダ・
                                      メディアプロファイル・設定・設定検索・
                                      EPUB リフロー位置・網点処理(合成ページのみ)のユニットテスト
PrintAppearanceKit/                 — 網点処理エンジン(ネイティブのフレームワーク。§1.4・§5)。公開 API
                                      (PrintAppearance / PrintAppearanceEngine)、ページの受け付けと仕上げ
                                      (PageInput / PageOutput)、段の本体(Descreener・Detector・A2Gate・
                                      CoherentFill・EdgeQ3・CPUEngine・Common)、実行時にコンパイルする
                                      Metal カーネル(Kernels・GPUContext)、仮想記憶の作業域(PageMemory・
                                      EngineScratch)、調整値の定数(Parameters)
../Washi/                           — EPUB 3 ツールキット(リポジトリ外の独立 SwiftPM リポジトリ・MIT。
                                      OCF/OPF/nav/難読化解除/リフローレンダラー/FXL。
                                      単体テストは `cd ../Washi && swift test`。../Washi/README.md 参照)
```

計画時との主な差分: LegacyMigration の一括移行方式は「各ストアが旧キーを
そのまま読み書き+新形式へ読み替え」方式を経て、2.0b5 で本の状態のみ
v2 ストア(BookHistoryStore)へ一括インポート方式に変更(§13.2 のキー互換は
UserDefaults 側でそのまま成立)。アイコンは Assets.xcassets ではなく
Icon Composer の AppIcon.icon。

### 3.1 並行性設計(旧 §4.6 の置換)

- UI・Navigator・表示状態は `@MainActor`。
- Book 専用の PageCache は MainActor 上で同期操作する。ThumbnailCache と
  ImageResampler は独立 actor。先読みは `Task` ベースで、ページ移動のたびに前回の
  先読みタスクをキャンセルして作り直す。**完了待ちはしない**(キャッシュ挿入は
  冪等で、表示経路は先読み結果に依存しない)。表示の一貫性は
  ReaderWindowController の世代番号(displayGeneration)で守る。
  NSLock+ビジーウェイト+threadStop は持ち込まない。
- ImageResampler はキャッシュと進行中の要求を管理し、拡縮処理は actor 外の並列キューへ渡す。
  表示・ルーペには `.userInitiated`、先読みには `.utility` を使う。処理開始前に表示要求が合流した場合は表示用キューを使う。
- 書庫展開(KaitoKit)は非スレッド安全な同期 API のため、専用 actor(`ArchiveSource` 内)で直列化。solid rar の逐次展開特性を前提にシーケンシャルな先読みを優先する(§13.4)。

リフロー EPUB の状態は、再利用する表示ビューと一冊の読書セッションで寿命を分ける。

| 所有者 | 状態 | 失効・終了 |
|---|---|---|
| ReaderWindowController | EPUBReaderView、入力モニタ、提示要求の epoch、解析コアレサ | ウインドウに属する。提示の epoch は画像本を開く入口でも進める |
| EPUBReadingSession | publication/URL/状態ストアの鍵/合本文脈、しおり/目次/表示番号、保存予約と周期、脚注、選択本文、カールのホスト | 提示ごとに生成。旧ビューを保存してから `end()` し、次のセッションを設置する |
| EPUBSearchSession | 検索モデル/パネル、検索・厳密着地のタスクと世代、移動回数、本文ハイライト | パネル閉鎖・読書終了では検索全体を終了。設定/版面変更では厳密着地と矩形を失効させる |
| CollectionNavigationState | 合本への復帰中フラグ、次の着地方向、確定降格と一過性失敗のマーカー | EPUB 提示をまたいで保持。一過性失敗は着地で一度消費する以外に消さない |
| CollectionPageMapState | 公開済み対応表、構築要求、未完マップの再試行予算 | 対象/版面/エントリ列が変われば旧構築を取消。閉窓では対応表を残して pending と予算を解除 |

ホストが作るタスクと UI クロージャは、開始時の読書セッションを捕まえ、結果反映前に
参照同一性と active を照合する。同じ publication や同じビューの再利用でも旧処理を
採用しない。検索の世代番号は、そのセッション内の連打を区別するために使う。
設定同期から load/importCensus までの提示中は読書状態の callback を抑止し、
同一 publication の再提示で旧版面の通知を新セッションへ保存しない。
Washi 内部の document/spine 世代による通知の失効も引き続き必要である。

ウインドウを閉じる場合は保存と `cancelTransientWork()` に留め、本とビューを保持する。
Dock から `showWindow` で再表示する経路では同じ読書内容へ戻る。
しおり編集シートの確定は例外的に旧対象 URL へも保存する。ページ番号の再解決は
同じ読書セッションに限り、同じ URL を開き直した場合は確定した名前・並び・削除を
現在のしおり配列にも反映して、後続の状態保存による上書きを防ぐ。

合本の対応表はサムネイルの表示に依存しない。構築要求は版面キーとエントリ列を
持ち、完了・取消の後片付けは要求の参照同一性で照合する。ソート中でも新しい列の
構築を始められ、A→B→A の旧完了で pending や新しい対応表を上書きしない。
再試行は公開できた未完マップだけを数え、異なるエントリ列へ予算を引き継がない。
個別 EPUB の解析失敗による表紙降格も提示 epoch を照合し、古い失敗が後発の着地を
巻き戻さないようにする。

### 3.2 描画設計(旧 §4.9-4.11 の置換)

- ReaderView は layer-backed。ページ毎に CALayer(contents=CGImage)、位置・スケールは CGAffineTransform。補間は `magnificationFilter`(+§5 の事前リサンプル)。フィルタ(CIFilter)は §2.2 で見送り。
- スクロールは view 内オフセット管理(NSScrollView は使わない)。scrollTo の端到達判定(純垂直移動のみ YES §13.2)、PageUp+PrevPage 系の意味論を Navigator 側で再現。
- 画像デコードは ImageIO(CGImageSource)で Data→CGImage。壊れ画像は broken 相当のプレースホルダでページ数を保つ(§4.17 のエラー黙殺方針を維持)。

---

## 4. 実装マイルストーン(タスク #3-#9 対応)

| # | 内容 | 完了条件 |
|---|---|---|
| 3 | 骨組み: legacy/ 再編成、新 pbxproj、空アプリ+メニュー+ウインドウ、当時の XADMaster 統合ビルド(PR 2 で撤去)、テストターゲット | `xcodebuild` 一発でビルド・起動 |
| 4 | Core: BookSource 3 実装+ソート+キャッシュ/先読み+ユニットテスト | フォルダ/zip/rar/PDF を開いて全ページ列挙・画像取得がテストで通る |
| 5 | Reader UI: 表示・見開き合成・フィット/回転・ページ送り・全画面・ページバー | 実書庫を開いて読める |
| 6 | 入力+設定: バインディング解決・既定バインディング(§5.7)・Settings・移行 | 旧既定操作が全て効く。旧 defaults からの移行テストが通る |
| 7 | 付随機能: サムネイル・しおり・スライドショー・ルーペ・履歴・同フォルダ移動・ゴミ箱・フィルタ | §13.2 挙動互換チェックリストを満たす |
| 8 | 文書・整理: README 全面改訂、CLAUDE.md 更新、ライセンス表記、docs 注記 | — |
| 9 | 検証: 全ビルド構成、実データでの動作確認、多視点レビュー、§12 バグ非再現確認 | — |

## 5. キャッシュ・先読み設計(2026-08 改訂)

書庫の `ReaderOptions.appleDoublePolicy` は主書庫・展開係・監査とも `.expose` とし、
AppleDouble の副ファイル検査を open 時に行わない。`._*` と `__MACOSX` は従来どおり
名前で表示対象から除外し、resource fork・Finder 情報はページ表示に利用しない。
`.merge` からの切替で書庫のエントリ番号は変わり得るため、サムネイル・超解像に共通の
`Book.cacheKey` は `pages-v2` の名前空間と ID・パスの対応を含める。旧キャッシュは無視し、
表示ページの位置・パスを保存する BookStates の形式と復元規則は維持する。

想定ユースケース「ネットワークドライブ上の圧縮ファイル」で、ボトルネックは
デコードではなく **I/O(ネットワーク遅延と solid 書庫のランダムアクセス)** である。
近年の Mac(Apple Silicon・メモリ 16GB+)では「I/O を 1 回で済ませ、メモリを
潤沢に使う」方針が最も効くため、次の 5 層で構成する。

| 層 | 実装 | 既定値 |
|---|---|---|
| 書庫スプール | `ArchiveSource.beginSpooling`: 開いた直後にバックグラウンドで全ページ画像をローカル一時領域(`tmp/cooViewer-spool/<pid>-<uuid>/`)へ**書庫順に逐次展開**。以降のページ取得・サムネイル生成はローカル読み。展開中の要求はオンデマンド経路で応え、1 エントリ毎に譲る。単一 solid ブロックの `.serial` はスプール専用の復号器を使い、表示と復号位置を共有しない(cooViewer-r1t2。下記)。`.perEntry` / `.byGroup` は従来どおり主書庫でスプールし(封印と書き込みは actor の外)、表示は展開係へ渡す。書庫内の子は展開済みなので、親が `.network` なら子には `.fastLocal` を渡す(スプールの明示設定と省エネ設定は継承)。子書庫が `.serial` の場合、媒体・設定・容量の条件を満たせば、表示要求時に子自身のページをスプールする。親書庫と子孫が、暗号化後の実書き込みバイト数を一つの上限に計上する。対話スプールはこの書庫ツリーで同時に 1 冊まで。容量不足時は表示経路の外で停止済みの旧巻を回収して再開する | 書庫ツリーのスプール上限は既定 4 GiB |
| サイズ索引と動的キャップ | ページ寸法索引(`BookSource.imageSize`: ヘッダのみ・EXIF 回転適用。フォルダ/スプール済み書庫/PDF/ネスト委譲)で**見開き判定をデコードなし**に。後方めくり・巻末ジャンプはデコードゼロ、確定した見開きは両ページ**並列取得**。寸法不明時は通常先読みと同じ窓の並列可否を確認し、許可時だけ二枚目を先読みとして同時取得する。未スプールの solid 等で並列不可なら一枚目の取得後に二枚目へ進み、一枚目の復号後に既存規則でペアを確定する。ペア成立時は同じ単一飛行を表示へ昇格し、不成立なら二枚目は先読み結果として扱う。表示デコード上限は fitToScreen のみウインドウ実寸の 1024 バケット(最低 2048)、noScale/fitWidth 系はユーザー上限。上げ方向はキャッシュ破棄+再デコード(飛行中の旧キャップ結果はキャッシュ照合で棄却)。書庫の並列先読みは「全スプール済み or 非 solid 形式」のみ動的に許可(solid ストリームの巻き戻し防止)。フォルダ内書庫は幅 4 で並列オープン(解錠は直列チェーンで多重ダイアログなし) | |
| デコード並列化 | Apple Silicon 前提の最適化(2.0b6): 書庫の**デコードは actor 外**(展開・スプールと並行)、フォルダの読み取りゲートは I/O のみ(デコードはゲート外で多コア並列)、Book はページデコードの**単一飛行**(表示要求が先読みの進行中デコードに合流し二重デコードなし)、スプール読みはメモリマップ、アニメ判定は静止画を記録して再判定せず+デコードはメイン外、リサンプルのデバウンスはライブリサイズ中のみ、同フォルダ一覧は 5 秒キャッシュ(ミス時の走査は一括列挙でメインアクター外・単一飛行)、applySettings は runloop 単位で一括。当時の XADMaster は -O2+ThinLTO+現行ターゲットでビルドしていた(フラグ版スタンプで再ビルド制御。PR 2 で撤去) | |
| アニメ画像のメモリ上限 | 1 画像につき最大 120 コマ、長辺 2048 px、保持する復号画像の合計 192 MiB。1 コマ当たりの予算を超えた場合は、行末のパディングを含む実バイト数から解像度を下げ、全コマと各コマの表示時間を保持する。コマ数上限を超える場合や、全コマを読み込めない場合は先頭の静止画を表示する。 |
| 表示サイズ連動デコード | Apple Silicon 前提の最適化(2.0b6 続)。**PDF レンダラープール**: `PDFPageRenderer` actor(各自が独立の `PDFDocument` を保持、パスワードは解除時に引き継ぎ、ページ数一致を検証)で並列レンダリング。同じページを直前に受け持ったレンダラーを優先し、空きが無いときだけ最大 3 まで成長(直列読みなら 1 つのまま)。追加の文書は PDFSource の actor 外で開き、表示レンダラーは本の寿命まで保持する(cooViewer-9pf4)。各文書は異なる 8 ページを描いた後、別ページへ切り替わる直前に再生成し、直前ページの再描画・ルーペは復号状態を温存する。再生成も解錠・ページ数を検証し、失敗時は旧文書で描画を続けて次の切替時に再試行する(プールの成長停止とは独立)。サムネイルは用途フラグを合本の子まで伝えて専用レンダラーへ送り、進行中の要求群がすべて完了した時点で文書を解放する。ロック中は作らず、表示プールの作成失敗/ページ数不一致は成長を恒久停止する。既存のレンダラーを使い、1 つも無い場合はメイン文書で直列描画する。アニメーションはウインドウ拡大が読み込みキャップを 1.25 倍超えたら再デコード(バケット内リサイズ対応)。**アニメーション**は表示枠ピクセル(`pageFramePixelSize`)を上限にデコード(GIF/APNG の原寸フレーム常駐をやめる。上限 2048 は維持)。**HDR** はゲインマップ検出時にまず表示キャップ付き HDR デコード(`kCGImageSourceDecodeToHDR` + ThumbnailMaxPixelSize)を試し、>8bit で得られたときのみ採用(8K 半精度フル解像度のキャッシュ占有を防止)。**MetalFX** は入力が既知の RGBA8 なら正規化再描画を省略し、出力は malloc バッファへ直接レンダリングして CGImage に所有権ごと渡す(全画素コピー 2 回削減) | |
| メディア速度適応 | `MediaSpeedProbe` が本を開くとき置き場所を判定(statfs でネットワーク → IOKit の Medium Type で SSD/回転 → 不明なら 16MB/250ms 上限の実測ベンチ。結果はマウントポイント単位でセッションキャッシュ)。`MediaProfile` の方針表: **fastLocal**=zip 系スプール省略(solid 系と分割書庫はスプール)・フォルダ読み 6 並列・サムネイル 6 並列 / **slowLocal(HDD)**=全スプール・読み 2 並列・先読み 16/4 / **network**=全スプール・読み 3 並列・先読み 20/4 / **unknown**=従来動作と同一。フォルダの本は `SourceReadGate` で全読者(サムネイルのセル読み含む)の同時読み取りを制御。整合規則は「**明示は自動に勝つ**」: 先読み深さの適応は高度設定 OFF のときのみ(ON では明示値)、書庫スプールは「高度」タブの三択(自動=メディア速度で判断/常に行う/行わない)が最優先(自動調整 OFF でも明示は有効)。「メディア速度に応じた自動調整」(既定 ON)で判定自体を無効化可 | プローブは開くフローと並行実行・時間バジェット付き |
| ページキャッシュ | `PageCache`: デコード済み CGImage の**バイト基準** LRU。メモリ圧迫は共通の `MemoryPressureMonitor`(下記)で段階管理し、warning で実効上限 1/2・critical で 1/4 まで追い出して **normal まで下げたまま保つ**(旧: 通知ごとに半減トリムするだけで上限は変わらず、先読みが即座に埋め直していた)。先読み深さの計画(`decodeAhead`)とアクティビティ窓も実効上限を読む | 物理メモリの 15%(上限 16GB)。高度な設定 ON のときのみ `PageCacheMegabytes`(MB 直指定)>メモリ%指定で上書き可(OFF では明示指定も無視して標準へ戻る)。旧 `ImageCache`(枚数)は廃止 |
| 先読み | `Book.schedulePrefetch`: 深さは**メモリ条件に自動追従**(PreresamplePolicy.decodeDepth、refreshDisplay で実ページサイズから更新): 通常時の進行方向は SSD なら max(12, リサンプル先読み実効数+4)。HDD・ネットワーク・不明の媒体では PageCache 予算の 1/3 ÷ デコード済みページバイト数も比較に加え、媒体別下限(HDD 16/ネットワーク 20/不明 12)〜64 に丸める。網点処理を要求したときは全媒体で予算の項を外す。省エネ時は算出した深さを半分にする(最低 2)。逆方向は SSD でも従来の計算(SSD 固有の予算項除外を適用する前の深さの 1/4、3〜16)を使う(cooViewer-dku0)。「+4」は事前リサンプルが常にデコード済みへ命中し I/O と ML 計算が直列化しないため。高度設定 ON は明示値(2-64/0-16)を尊重。ジャンプでキャンセル。`supportsParallelPageLoads` なソースは媒体別の幅で I/O を並列化するが、ImageIO の先読みデコード区間は本をまたいで最大 2 件(`PrefetchDecodeGate`)。表示要求はこの待機列を通さない。同じページの先読みに合流した表示は昇格ハンドルで待機だけを解除し、実行中ならそのデコードを共有する。ジャンプ・先読み再計画では未昇格の待機を辞退させ、既に表示へ昇格した処理は残す | — |
| 表示解像度キャップ | 表示用デコードは長辺 `displayPixelCap` に制限(縦横比不変のため見開き判定に影響なし)。原寸表示は `source.image(for:maxPixelSize: nil)`、ルーペは `source.loupeImage(for:pixelScale:)` で、この上限とページキャッシュを介さず読む | 4096px |
| サムネイル | `ThumbnailCache`: メモリ LRU(バイト予算 96 MiB、圧迫段階で 1/2・1/4)+ディスク(`Caches/jp.coo.cooViewer/Thumbnails-v2/<dir>/<id>@<px>.heic`、px は解像度バケットの 256 または 512)。dir は通常 bookKey を使い、空文字・`.`・`..`・`/` または NUL を含むキー・UTF-8 で 200 バイトを超えるキーには `k-<キーの SHA-256>` を使う。v2: PNG → **HEIC**(ハードウェアエンコード、約 1/5 サイズ)。旧 Thumbnails/ は起動時に削除して作り直し。bookKey は本のパス+更新日時+サイズ由来で、本の更新でキーごと無効化 | ディスクは 30 日でトリム |
| 本の状態ストア v2 | `BookHistoryStore`: **1 冊 = 1 JSON**(パスの SHA-256 名)+ recents.json を Application Support に保存。パスから O(1) 参照・移動した本はミス時のみ URL ブックマークで再配置。旧形式(BookSettings/RecentItems/LastPages)は初回起動時に一括インポート変換(しおり 1 始まり文字列 → 0 始まり Int、保存ページは旧探索順を Recents 優先で再現)し、旧キーは 1.x 用に凍結保持。一覧外の本の復元可否は「閉じた時点」の AlwaysRememberLastPage を状態に固定保存(旧 LastPages の write-time 意味論)。消えた本は一覧から飛ばし(削除はしない)、移動した本はミス時のみ URL ブックマーク(マウント・UI 抑止)で再配置して一覧も付け替える。再配置の候補は「本のファイル名 → 状態 JSON」の索引で同名の状態に絞り、候補の JSON だけを読み直して照合する(索引は最初のミスで一度だけ作り、以後は保存時に足す) | 旧形式の「表示名キー衝突解決+ブックマーク blob 逐次解決+配列全体の defaults 書き直し」を廃止 |

先読みの親タスクと独立デコードは `.utility` で起動する。表示が同じ単一飛行へ
合流するときは `Task.escalatePriority(to: .userInitiated)` を先に実行し、昇格ハンドルで
デコード待機を解除する。実行中の復号も同じタスクの優先度を引き上げる。
読み取り I/O と FXL ラスタライザの `SourceReadGate` は枠数制限を維持し、待機票に同じ
昇格ハンドルを保持する。許可を出す直前に昇格を再確認し、元の要求到着順で対話列へ移すため、
昇格後に来た対話要求はそのページを追い越さない。未昇格の Book 先読みは背面列、可視サムネイルは
明示的な `.userInitiated` の対話列となる。表示結果の枚数確定と先読み再計画は、世代一致と取消しなしを
照合した後だけ行う。本の置換ではサムネイル一覧を明示的に非表示にしてから旧スナップショットを解放する。
独立デコードの完了通知と先読みの登録、次巻候補の走査・解析は Book を弱く参照し、待機中に現在の本を保持しない。
画像本のアンロードでは Book を閉じ、取消し済みの親・独立デコード・位置通知、
アニメ読み込み・事前リサンプル・サムネイル一覧・ホバープレビューを取消し、
終了待ちのハンドルを残す。事前リサンプルの `PreresampleJobs` は差し替え済みの計画と、
計画から外して取消し済みのページ処理も完了まで追跡し、unload の待機対象へ含める。
計画とページ処理はともに `.utility` で始め、SR キューで待機中の取消しは表示ジョブの
完了を待たずに待機票を外す。同期復号の実行中はその葉の完了まで待つが、ゲートで
未開始の処理は他冊の枠が空くのを待たずに辞退する(§7.3)。

電力方針は KaitoKit とアプリで「低電力モードまたは温度圧迫(`ProcessInfo.thermalState` が
serious / critical)」に揃え、`ArchiveReader` は `.reduceInLowPowerModeOrThermalPressure` とする
(2.0b45 までは低電力モードだけに連動し温度は無視していた。省エネ判定は
`PowerStateProviding.shouldConserveEnergy` の一つに集約し、消費者が別々の条件を組まない)。
方針はユーザーが設定「高度」の「省電力」で選べる(`PowerPolicy`、新設キー `PowerPolicy` に
rawValue 文字列で保存。未設定・未知値は既定): 既定の「低電力モードと高温時に控える」/
「低電力モードのときだけ控える」(`.lowPowerModeOnly`)/「常に全速」(`.alwaysFullSpeed`。
メモリ圧迫の上限は引き続き効く)。判定は `PowerPolicy.conserves(条件)` の一点で、
`PowerStateMonitor` が設定値を保持して先読み・事前リサンプル・展開係に同じ答えを返し、
KaitoKit へは `DecodePowerPolicy`(`.reduceInLowPowerModeOrThermalPressure` /
`.reduceInLowPowerMode` / `.alwaysUseAllCores`)、Washi へは `EPUBOffscreenEnergyPolicy`
(全速のみ `.unrestricted`、ほかは `.followSystem`。Washi に低電力モードだけの方針は無く、
その間隔空けは結果を変えない)として写す。設定の変更は判定が同じでも
`PowerStateMonitor.didChangeNotification` を送り、先読みの再計画と生きている EPUB
ビュー・アトラスの方針差し替えを即時に行う。KaitoKit は reader の open 時に方針を固定
するため、開いている書庫には次に開いたときから反映する。
先行復号の保持予算(`ReadLimits.parallelDecodeMemory`)は
開いた書庫(`ArchiveSource`)ごとに **物理メモリに比例**させる(`ArchiveDecodeBudget`、
cooViewer-9vha で解決): 主書庫 = clamp(物理メモリ / 64, 64 MiB, 256 MiB)、展開係はその半分
(展開係の並列数は `min(auto, max(2, auto / poolSize))`)。16 GB 以上は従来どおり
256 / 128 MiB で書庫 1 つあたり最大約 1 GiB、8 GB では 128 / 64 MiB(合計 512 MiB = 物理の 1/16)。
下限 64 MiB は RAR5 / 7z solid の先行復号が数ページぶん働く最小量。
これは本 1 冊やアプリ全体の上限ではない。書庫内の書庫・合本の各子書庫・次の本の
事前準備はそれぞれ別に数え、KaitoKit は予算を復号処理ごとに適用するため厳密な上限でもない。
メモリ圧迫中に開く reader はキャッシュと同じ係数(warning 1/2・critical 1/4)で更に絞り、
開いている reader は open 時の値を保つ(電力方針と同じ)。アクティビティ窓は「いま開くと
この値」を資源上限(開いた書庫ごとの復号予算)として、メモリ圧迫の段階とともに本を開いて
いなくても表示する。

**鍵導出・ネスト入力の予算**(KaitoKit 0.17.0 候補): 鍵導出予算は reader と password の
組ごとで、別の password を設定すると戻り、`reopen()` / `open()` は満額で始まる。
1 password あたり 16 導出(cyclesPower 24) / 512 導出(19)で有限だが、1 冊には primary 1 +
展開係最大 6 + spool 再開 + decoded-state 解放ごとの reopen + nested child ごとの reader がある。
`ArchiveDecodedStateCache` の追い出しとページ送りで何度でも満額に戻るため、KaitoKit 側では
1 冊あたりの総鍵導出量は縛れない。cooViewer の `NestedUnlocker` は自動試行が 8 子連続で全敗したら
以後の自動試行を止める(成功でリセット)。ネスト候補は source ごとに 1,024 件までとし、超過分は
欠落冊数へ加算する。閉窓ではオープンと専有する書庫の構築も取り消す。

サイズを宣言しない entry は 2 GiB の事前 guard を迂回し、最終的な上限は KaitoKit の
`maxInMemorySize`(既定 1 GiB)になる。ネストの平文 temp は世代ごとに累計 4 GiB まで、
空きの 1/10 以下かつ書込後も 256 MiB を残す。不足時は子を黙ってスキップし、open 失敗時は
ファイルを削除する。機微でない書庫/PDF の子は `ArchiveEngine.extract(entry:to:byteLimit:)` で
256 KiB ずつ temp へ直接書き、全バイトをメモリに載せない。一時の別名(`<UUID>.partial`)で書き、
最後まで読めたときだけ正式な名前にする。`maxInMemorySize` の上限はこの経路にも掛かる。
EPUB と機微な親の下の子は先にメモリへ展開する。
機微な親の下ではメモリ経路の全ネスト子の展開済みバイトが本の寿命まで常駐し、その常駐総量には
上限が無い(temp 予算が抑えるのはディスク経路だけ)。

**serial スプールの復号器分離**(cooViewer-r1t2): 表示とスプールが同じ復号器を使うと、
表示が先に進むたびにスプールが後退し、solid ブロックを毎回先頭から展開し直す。
`.serial` だけはスプールゲートを取得した後に
`ArchiveEngine.reopened()` で専用エンジンを作る。ゲートは全書庫共通で、対話用が同時 2 書庫、
背景用が同時 2 書庫(物理メモリ 12 GiB 未満では 1 書庫)。KaitoKit の `ArchiveReader.reopen()` は
入力・解析済み一覧・パスワード・復号予算を引き継ぎ、FD の追加や再解析なしで独立した
復号位置を持つ。生成失敗は主書庫を使う従来動作へ戻し、スプール自体は続ける。
専用エンジンは `ArchiveSpoolWorker` actor が所有し、読み取り・復号・封印・書き込みをその上で
行うので、その間も `ArchiveSource` は表示の要求に応えられる。主書庫がすでに先まで読んでいる場合は、
復号位置の付いた主エンジンを `ArchiveSpoolWorker` へ移し、新しいエンジンを主側に残す。
`.perEntry` / `.byGroup` と、専用エンジンを作れなかった `.serial` は、読み取りと復号を
`ArchiveSource` の actor 上で行い、封印と書き込みは actor の外で行う。書き込み中のページへの要求には
メモリ上のデータで応える。どの経路も項目間に `Task.yield()` を挟む。
専用エンジンで走査中の `.serial` では、走査が届く見込みのページの要求はそのページの書き込みを待って
同じデータを受け取り、末尾側の走査中に表示が求めた先頭側のページは専用の展開係 1 つが読む。
**メモリとの交換条件**として、スプール中に読まれる子書庫は終了まで主・専用の二つの
復号器を持つ。追加の復号器はゲートで最大 4 書庫(物理メモリ 12 GiB 未満では 3 書庫)に制限され、
待機中の子は持たない。
完了・取消し・構築放棄・ソース解放で専用エンジンを破棄し、完了時の主書庫の
`discardDecodedState()` と、実行中のスプールを idle 解放から守る条件は維持する。
予算停止では、上限が上がったときに solid を巻き戻さず続きから再開できるよう専用エンジンと
次エントリの位置を保持する(cooViewer-puk8)。保持中の専用エンジンは `ArchiveDecodedStateCache`
のアイドル冊数に数え(表示されない合本の隣巻も停止時に登録する)、追い出し・明示停止・破棄で解放する。

**メモリ圧迫(2026-10 改訂)**: 圧迫源はアプリに一つ(`MemoryPressureMonitor`:
`DispatchSource.makeMemoryPressureSource` を `.normal / .warning / .critical` で一本だけ張り、
システム全体の段階も下記の方法で読み、段階が変わったときだけ `didChangeNotification` を送る。
段階は OS が normal を報告するまで持続)。
純関数 `MemoryBudgetPolicy.effectiveLimit(configured:level:)` が設定上の上限を実効上限へ写し
(normal = そのまま / warning = 1/2 / critical = 1/4、下限 1 バイト)、`PageCache`・
`ImageResampler` の LRU・`ThumbnailCache` のメモリ層が段階変化で実効上限まで追い出し、
normal 復帰では上限を戻すだけで埋め直さない(先読みが順次埋める)。事前リサンプルの
バイト予算(`PreresamplePolicy.byteBudget`)も同じ係数で縮め、先読み結果が下がった LRU で
互いに追い出し合わないようにする。高度設定の明示値
(`AdvancedMemoryPercent` / `PageCacheMegabytes`)は**設定上の**上限を定めるだけで、圧迫は
その上でも実効上限を下げる。ReaderView のカールオーバーレイ解放も同じ通知で駆動し、
ReaderWindowController は段階変化で先読み深さを一度組み直す(電力変更の観測と同型)。
テストは `FixedMemoryPressure` と注入した NotificationCenter で実圧迫なしに駆動する。

**段階の観測源は二つ**(2026-10 追補): DispatchSource の通知に加えて、システム全体の段階
`sysctl kern.memorystatus_vm_pressure_level`(1 normal / 2 warning / 4 critical。xnu のソースでは
3 = urgent — 公開 SDK には定義が無く実際に報告される値でもないが、warning と critical の間の
値で上限を緩めないよう warning 扱い。他は normal)を init で種として読み、以後 utility
キューの低頻度タイマー(5 秒間隔・許容遅延 5 秒。読み取りはスタック上の Int32 一つへの sysctl で確保も主スレッドも
使わず、停止条件は設けない — 本を開いていなくてもサムネイル・リサンプルのキャッシュと
アクティビティ窓が段階に反応する)で読み直す。カーネルは memorystatus の圧迫通知を
**遷移時にだけ、しかもプロセスを選んで**(大口消費者から)配るため、(a) 既に圧迫中に
起動したアプリは次の遷移まで段階を知れず、(b) 別アプリ(ブラウザ・VM・Xcode)が大口
消費者のときは本アプリに通知が来ないことがある。実測(16 GB M2 Pro、macOS 27.2):
別プロセスが 8 GiB の非圧縮メモリを保持し sysctl が 40 ステップの実行中ずっと 2(warning)
を報告していたのに、アクティビティ窓は「メモリ圧迫: 通常」のまま、デコードキャッシュの
上限も 2.4 GB から半減しなかった(起動前から圧迫していた場合も、途中から始めた場合も)。
組み合わせ規則は「どちらの源でも最新の観測が現在値」: sysctl の normal は先行する通知由来
の warning を打ち消し(システム全体の状態が真)、sysctl の warning の後の critical 通知は
そのまま critical。同じ値の繰り返しと読めなかった回は無通知で、`didChangeNotification` は
従来どおり変化時だけ送る。読み取り(`readSystemLevel`)とタイマー(`PeriodicScheduler`)は
注入点で、テストは実機の状態に触れずに種・読み直し・合流を検証する。

省エネ時(低電力モードまたは温度圧迫)は自動の先読み並列度・深さと展開係数を半減し、
事前リサンプルは次の見開き(非 ML は最大 4 ページ、ML は 2 ページ)に絞るが、高度設定の
明示値を優先する。ML 品質(強/最高)は 1 ページ数秒の GPU / Neural Engine 計算のため、通常時も
次の 2 見開き(最大 4 ページ)まで。非 ML の通常時は最大 **8 ページ・4 見開き**とする。
1600×2400 の JPEG を表示サイズへ縮小する実測は約 6 ms/ページであり、64 ページの
先行計算は起動・ジャンプごとに未表示分の GPU 時間と約 600 MiB を費やすためである。
非 ML 通常時のバイト予算(物理の 1/8・上限 4 GiB)と各 LRU の上限は変えず、
ML・省エネのバイト予算も従来の 4/64・2/64 を維持する。デコード先読みは表示側の
実効リサンプル枚数から導く。SSD は進行方向だけ予算の項を外し、NAS/HDD と媒体不明時は
上表のとおり予算に応じて最大 64 ページまで先読みする(`PreresamplePolicy`、cooViewer-dku0)。
強ノイズ低減の原寸中間画像(`nrKey`)は、現在見開きと前後各 1 見開きだけに残す。
Book の既知の寸法・配置情報で範囲を決め、不明な隣接ペアは安全側に 2 ページ保護する。
保持要求の連番で遅着した旧位置を除外し、推論の完了時も最新範囲を照合して遠方の中間画像を
復活させない。表示サイズの完成画像は従来の LRU に残る。
デコード済み PageCache は、現在位置より `decodeBehind` を超えて後方にあるページについて、
現在の表示寸法・出力色・補間品質・ノイズ低減条件に一致する完成画像が残っていれば解放する。
現在と前後各 1 見開き(不明なペアは 2 ページ)、実際に表示中のページ、復号中・復号先読み予定・
事前リサンプル予定の入力は保護する。距離削除は表示確定後の非同期照会で行い、位置・並び・
復号条件が変わった古い照会結果は採用しない。LRU のバイト上限と前方の先読み深さは維持する。
復号時の寸法・入力色空間・バイト数だけを軽い索引として残し、戻り読みでは `currentSpread()`
による元画像の取得より先に、同じ入力条件の完成画像を照会する。全ページが一致する見開きは、
元寸法で従来どおり配置し、完成画像をそのまま描く。復号先読みも一致済みページを埋め直さず、
戻り方向の事前リサンプルもまず完成画像を照会する。未訪問ページや元画像があるページは従来経路で、
初回表示・前進表示に照会待ちを追加しない。
完成画像と元画像は別に管理し、リサイズ・出力色変更・品質変更・回転・拡大・原寸表示・ルーペで
入力が必要になった時点で Book の単一飛行へ合流して元画像を取得する。完成画像を ML の入力や
ルーペの元画像として再利用しない。カールのスナップショットは従来どおり現在のレイヤー内容を描き、
通常表示の完成画像だけで作成できる。完成画像の LRU ミス、HDR、配置を確定できない場合も従来の
復号経路へ戻る。索引・先読み省略情報はメモリ内だけで、保存形式は変えない。

waifu2x は入力・出力順と画素演算を保った 32 タイル単位の `MLArrayBatchProvider` 推論を使い、
各バッチ境界(入力準備中も含む)で取消しを確認する。入力・出力の同時保持を約 14 MiB に抑える。
Real-ESRGAN はタイル境界で表示要求へ実行権を譲るため、逐次推論を維持する。

さらに reader ウインドウが見えていない(`NSWindow.occlusionState`: 隠蔽・最小化・アプリ非表示)
間は事前リサンプルを始めず、進行中の SR は次のタイル境界で止め、可視に戻ったとき一度再計画する。
見えてはいるがアプリが非前面のときは省エネ扱い(次の見開きだけ)で止めない。
電力・温度通知では先読みを再計画し、表示中ページ・EPUB の WebKit QoS・開いている reader の並列数は変えず、新しい reader の open から電力状態を反映する。
温度圧迫にはヒステリシスを持たせる(`PowerStateMonitor.thermalReleaseHold` = 45 秒): serious 以上になれば即座に省エネへ入るが、抜けるのは fair 以下が 45 秒続いた後にする。ファンレス機で fair と serious を数十秒周期で往復しても、先読みの再計画と ML 事前リサンプルの破棄を繰り返さないためである。低電力モードは両方向とも即時で、OS 条件によるアプリ通知は派生判定が実際に変わるときだけ送る(ユーザーが方針を変えたときは常に送る)。方針が温度を見ない間も保持の追跡は続け、既定へ戻した瞬間から効く。これはアプリ側の絞りにだけ効き、KaitoKit が reader open 時に評価する自身の `DecodePowerPolicy` と、Washi が自前で OS 状態を見る `EPUBOffscreenEnergyPolicy.followSystem` には関与しない。
EPUB の画面外 WebKit 処理(census・画面サムネイル・FXL 委譲)は、方針が常に全速なら Washi の
`EPUBOffscreenEnergyPolicy.unrestricted`、ほかの二つなら `.followSystem` を選び(`EPUBOffscreenSettings`、
写像と生成ファクトリは `CooViewer/Core/EPUBOffscreenSettings.swift` に集約し、リーダーの `EPUBReaderView` と
`EPUBAtlasStore` の全アトラスに適用)、同じ省エネ条件の間は項目/ジョブごとに 50 ms 休み、未開始の census は
critical の間だけ延期する(QoS は下げず、ページ数と画像は同一)。Washi に低電力限定の方針はないため
`.lowPowerModeOnly` でも温度による間隔調整は残るが、結果は変わらない。方針の変更は生きているビューと
アトラスへ `replanForPowerState` が渡し直す。
先読みが表示中スプレッドのリサンプル完了を待つのはポーリングではなく `IdleSignal`
(継続ベースの合図。キャンセルは即座に待ちを解く)で行う。
計画の待機タスクとページ処理の所有は分ける。ページ送りでは新予測を先に確定し、
計画に残るキーの共有計算を保持する。新規処理の 250ms 遅延中も、表示は SR の
タイル境界で先読みより先に進む。計画外・隠蔽・閉窓・本の切替ではページ処理を取り消す。

後始末: スプールは ArchiveSource 解放時に削除し、起動時に**生存していない PID の
残骸を掃除**する(旧実装の temp 残り問題 §4.17 の対策。`ArchiveSource.removeStaleSpoolDirectories`)。
サムネイルの旧キーフォルダも起動時トリムで回収する。

**EPUB のステージング**: `VolumeMappingPolicy` が安全でないと判定した
ボリューム(NAS/SMB・外付け・ディスクイメージ)上の EPUB は、Washi の `.alwaysCopy`
(本全体を dirty な Data で保持)に頼らず、`EPUBStagingArea` が
`tmp/cooViewer-spool/<pid>-<uuid>-epub/<uuid>.epub`(0700/0600)へ**一度だけストリーミング
コピー**し、そのコピーをメモリマップして `EPUBPublication(data:displayURL:)` で開く。
表示 URL は元ファイルのままなので本の状態・最近の本・census・パスワードのキーは変わらない。
ファイルからの EPUB オープン入口(EPUBSource・合本の子・代理ページ・次巻先読み・解析合流・
ネスト EPUB の temp・サムネイルアトラス)がここを通り、同じ実体(正規化パス+サイズ+更新日時)は
1 コピーを共有する(書庫内 EPUB のメモリ経路 `EPUBPublication(data:)` は対象外)。
シンボリックリンクは開く前に実体へ解決し、安全性判定・同一性・コピーは実体に対して行う
(リンク自体をコピーすると切断される媒体を参照し続け、権限変更が元ファイルに届くため。
コピー後も通常ファイルであることを確認する)。コピーは stat 用のプローブキューとは別の、
元ファイルのボリュームごとの幅 2 のキューで走らせる(応答しない NAS のコピーが別ボリュームの
ステージングを止めない。§7.3)。コピーの寿命はマップした Data の deallocator が
握る(その本を開いた publication が全て解放された時点で、ArchiveSource と同じく detached の
utility タスクでファイルを消す)。**ディスク使用は二重に抑える**(`EPUBStagingArea.SpacePolicy`、
純粋関数): コピー 1 つごとにコピー後も 256 MiB の空き
(`volumeAvailableCapacityForImportantUsage`)を残し、かつ**生存中コピーの合計**(進行中の
予約を含む)を min(8 GiB, コピー直前の空きの 1/10) に収める。合本は子の冊数ぶん、次巻の
先読みがさらに 1 冊のコピーを同時に生かすため、1 冊ごとの判定だけでは小さな内蔵ディスクの
空きを数十 GB 削り得る。8 GiB は典型的な NAS 上の漫画(FXL 50-500 MB × 10-50 巻)を
200 MB × 40 巻まで丸ごと収め、超えた巻だけが `.alwaysCopy`(RAM)に戻る(導入前と同じ
振る舞い。8 GiB を超えて同時に抱える合本は 16 GB 機の RAM でも元々扱えないので、上限を広げても
節約は増えない)。1/10 は残り 20 GB のディスクで予算 2 GB と縮み、低ディスク警告へ押し込む側に
回らないための歯止め。合計は `EPUBStagingArea.Ledger`(ロック 1 つの台帳)で数え、判定と予約を
同じロックの中で行うので同時に始まった 2 コピーが揃って超えることはない。予約はコピー開始前に
取り、成功したコピー(`StagedCopy`)が引き継いで unlink 後に返す。失敗・破棄は票が消えた時点で
返る。使用中のコピーは追い出さない(マップ中)。空き容量不足・予算超過・コピー失敗・コピー中の
差し替え・サイズ不一致・展開済みディレクトリ・コピーの解析失敗は従来の `.alwaysCopy` に戻る
(壊れた本は 2 回読むことになるが受容)。安全なローカル
ボリュームは従来どおり直接 `.mappedIfSafe`。実測(Debug、75 MB の FXL 4 冊を合本で開き 3 回
めくり+次巻+1 回めくり、ディスクイメージから)のピーク footprint は master 1,065/1,081 MB →
約 500 MB(ローカルのマップ時 625 MB)。

**高度な設定(2026-08 追加)**: 上表の既定値は設定タブ「高度」で調整できる。
マスタースイッチ `AdvancedSettingsEnabled` が OFF の間は保存値を無視して既定値で
動作する(`ReadingResourceDefaults` が唯一の既定値定義)。新設キー:
`AdvancedMemoryPercent`(物理メモリ %、5-50。ON 時は標準の 16GB 上限を適用しない)/
`AdvancedPrefetchAhead`(2-64)/`AdvancedPrefetchBehind`(0-16、0 で無効)/
`AdvancedDisplayPixelCap`(2048-8192)/`AdvancedSpoolLimitGB`(1-64)/
`AdvancedPrepareNextBookPages`(0-20、0 で無効)/`AdvancedThumbnailCacheDays`
(1-365)。いずれも新設キーのため旧ドメインと衝突しない。範囲外の保存値は
読み出し時に丸める。「デフォルトに戻す」は保存値を既定値で上書きする。

**表示色空間と縮小復号(2026-10、cooViewer-vvry.1/.2/.8)**:
`DisplayColorTarget` がウインドウの色空間を固定し、初回表示用 CG 描画と
Lanczos の `CIRenderDestination`、CG フォールバックへ同じ出力先を渡す。
表示・リサンプルの LRU と進行中要求には、入力と出力双方の ICC データの SHA-256 と灰色出力方針を含める。
`didChangeScreen` / `didChangeBackingProperties` では表示画像・旧リサンプル世代と
先読みを失効させ、現在の表示先で再デコード・再描画する。置換が届くまでは旧画面の画像を
レイヤーへ保持し、CA の色管理に任せて空白を出さない。旧リサンプルの遅延書込は世代で棄却する。
8bit を超える画像、および PQ・HLG など HDR 色空間の画像は SDR へ変換せず、
ゲインマップ HDR 分岐、`preferredDynamicRange = .high`、レトロ形式のデコーダーは変更しない。
新しいデコード選択は 8bit 以下に限り、高ビット深度は従来経路を維持する。
キャップ付き ImageIO は長辺 / cap ≤ 1.1 なら全体デコード、JPEG かつ比率 ≥ 2 なら
2/4/8 の最大適用可能な縮小復号、それ以外は従来のサムネイルを使う。
全体復号と縮小復号の後も cap を厳守し、長辺を整数 cap に固定、短辺は四捨五入して最小 1px とする。
必要な縮小と EXIF 1–8 の変換は一回の CG 描画にまとめる。表示先のないサムネイルでも
灰色＋透明度は RGBA で保持する。誤保存は未公開分岐のみのため、既存サムネイル v2 の世代は上げない。
一時確保は `BitmapDimensions` の上限を通す。`Book` からタスク局所値で表示先を渡し、
デコード内の CG 描画で縮小・回転と色変換をまとめる。キャップ内に収まる画像の表示色変換も
主スレッド外で行い、ソースが表示先を持たない経路は `ImageResampler` が補う。
PDF も表示先の RGB へ直接描き、白背景を保つ。PDF に Gray8・HDR は適用せず、
サムネイルは表示先を持たない sRGB のままとする。PDF 専用の完成画像キャッシュは持たず、
`Book` のプロファイル別キャッシュと画面変更時の失効を共用する。
単一チャンネル・8bit 以下・アルファなしの灰色は、既定で Generic Gray Gamma 2.2 を選ぶ
(`DisplayColorTarget` の `verifiedGray:`)。実画面の Color LCD / backing 2.0 で、
1600×2400 の Gray8 を CA commit しても追加の CPU 色変換がないことを確認済み
(9 回の中央値 0.06ms、表示 RGB と同等。sRGB は 10.45ms)。Lanczos は L8、
CG のデコード内描画・縮小フォールバックも同じプロファイルの 8bit 一成分を返す。
L8 バッファはそのプロファイルを明示した CGImage にして渡し、CI が失敗した場合は
同じプロファイルの CG 描画へ落とす。ノイズ低減・MetalFX の中間画像が RGB でも、
元ページの灰色判定を保持し、最終出力は一成分に戻す。透明度つき・RGB・高ビット深度には
この最適化を適用しない。キャッシュの同一性は灰色出力の有効・無効とプロファイルを区別する。

**SR ディスク層の表示プロファイル分離**: SR へ渡すデコード画像は既に表示先へ変換済みのため、
入力プロファイル込みのキーを維持する。原画の別保持は復号・メモリ予算・保護コンテンツの暗号化まで
責務を広げるため、この変更では導入しない。従来は起動時の保持日数だけで容量上限がなかった。
キーがハッシュ名なので旧形式だけを識別できず、初回は既存 `.heic` を回収して移行印を残す。
移行印は期限削除から除外する。現行の表示別複製は合計 2GiB に制限し、書き込み後と起動時に
更新日時が古い順で回収する(読み取り成功時に更新日時を進める LRU)。保持日数の期限削除も維持する。
サムネイルと SR の HEIC 保存は完成画像を返した後の独立した utility タスクへ分離し、
同一保存先は合流させる。保存中は完成画像を保持し、一時ファイルを原子的に公開する。
本の切替・閉窓・終了では保存世代を失効させ、保護サムネイルの保存禁止と SR のメモリ上暗号化を保つ。
SR のディスク命中は保存キーを変えず、ImageIO のサムネイル API で表示長辺の二倍まで縮小復号する。
保存済み画像の読み出しと復号は `MLSuperResolver` の actor の外で行い(暗号化する本の鍵だけは actor から
受け取る)、保存が無いときだけ actor で推論する。1 ページの復号や遅いディスクが、別のページの推論と
読み出しを止めないようにする。

**描画品質(2026-08 追加)**: CALayer の trilinear 拡縮(スクリーントーンの
モアレ・甘さが出る)の代わりに、レイアウト確定後 150ms のデバウンスを挟んで
表示ピクセルサイズへ事前リサンプルし、等倍(1:1)画像に差し替える(`ImageResampler` + ReaderView)。
CI の RGBA8/L8 出力と waifu2x 出力は幅・高さを変えず、行幅だけを 16 バイト境界へ切り上げる。
Core Animation による表示時の全画素コピーを避けるためで、確保上限とキャッシュ費用には
パディングも含める。サムネイルの未整列行も、生成・HEIC 読取時に同じプロファイルの
CGContext へ描き直す(表示先プロファイルへの変更は行わない)。縮小は Core Image の Lanczos を使い、失敗時は CG の高品質補間へ戻る。
補間設定「高」以上では拡大に **MetalFX Spatial**(`MetalFXUpscaler`。2 倍超は
複数の拡大段を 1 本のコマンドバッファにまとめる。非対応環境は CG フォールバック)。補間(描画品質)
5 段階の意味: なし=nearest / 標準=高品質縮小 / 高=+MetalFX 拡大 /
超高=+waifu2x の ML ノイズ除去 / 最高=+Real-ESRGAN の ×4 ML 超解像
(ML の詳細は §2.4 の統合行を参照。保存は旧互換 2 キーの組合せ)。
注意: MTKTextureLoader は premultipliedFirst 系 CGImage のバイト順を誤読する
ため、入力は必ず RGBA 正規化してから渡す(色化けの回帰テストあり)。入力をこの経路から
Core Image の描き込みへ替えると、拡大の鮮鋭化が入力の 1 階調の差を増幅して画素が変わる
(2.0b58 の検証で最大 37 階調。cooViewer-rto5)。
`SharedMetalCI` は Metal デバイス・コマンドキュー・CIContext を必要時に生成して再利用する。
Lanczos と CI のノイズ低減も同じ CIContext を使う。
読み込み〜リサンプル完成待ちの間は、ページバーの横に同じ高さの控えめな
スピナーを出す(ReaderView.onResampleActivityChanged →
ReaderWindowController.setResampleIndicator / 先読みタスク →
setPrefetchIndicator)。白いページ上でも見えるよう半透過の角丸黒背景
(35% 黒)に載せ、濃さは 2 段階: **表示中スプレッドの処理中は濃く
(alpha 0.85)、先読みのみ進行中はごく薄く(0.4)**。チラつき防止に表示は
250ms 遅延、完了・キャッシュ命中時は出ない。ML 高画質化の初回
ダウンロード中もこれが進行表示を兼ねる。

**網かけの表示(網点処理、2026-11 追加)**: 紙の本では見分けられない細かい網点をなめらかな階調に
まとめる(§2.4 の行)。エンジンは PrintAppearanceKit(§1.4)、実行役は `PrintAppearanceService`、入口は
`PageImageDecoding.decode` の 1 か所(フォルダ・書庫の 2 か所・EPUB の単一画像ページが通る)。要求は
タスク局所値 `PageRequestIntent.printAppearance` で渡り、設定するのは `Book` のページ読み込み(表示・
先読み)とルーペだけ。要求がなければ従来どおり先読みゲートの中で `ImageDecoding.decode` を呼ぶだけで、
結果も従来と同じ(サービスにも触れない)。

段の順。網点の周期はスキャンの原寸の画素で見るので、上限への縮小・リサンプル・ML より前に原寸で処理する:

```
ファイルのバイト列 → [PrefetchDecodeGate の中] PrintAppearance.prepare(原寸の全面デコード・判定・輝度 L)
  → [ゲートの外] PrintAppearanceService → PrintAppearanceEngine.process(L → L')
  → PrintAppearance.recolour(ファイルの色へ戻す)→ 上限を超えれば PrintAppearance.reduce → 表示先の色変換
  → PageCache → ImageResampler(ノイズ低減・ML → 縮小/拡大)→ レイヤー
```

- ゲートの枠はデコードと prepare の同期の葉だけを覆い、エンジンを待つ間は持たない(持つと別の本や
  カラーページの先読みまでエンジンの速さに縛られる)。
- 上限(`displayPixelCap`)を超えるページは原寸で処理・仕上げしてから `ImageDecoding.cappedDimensions` の
  寸法へ縮める(vImage の高品質な再標本化。処理後も粗い網点が残るページを 1.5〜2 倍以上縮めても
  折り返しが出ないよう、前置フィルタを持つ方式を使う。RGB は各チャンネルに同じ核)。
- 完成画像: 1 チャンネルのグレーのソース(ヘッダの色モデルがグレー、または不透明な 1 チャンネルの
  デコード)は 8 bit の Generic Gray Gamma 2.2(アプリのグレーの表示先と同じ空間で、表示の色変換で
  符号値が変わらない)。それ以外で色なしと判定したページ(RGB・索引色)は、prepare の sRGB の描き直し
  (R, G, B) に d = L' − L を足して 0〜255 に収めた sRGB の RGB(1 画素 4 バイト。切ったときの RGB のファイルと
  同じ大きさ)。輝度は Y = (299 R + 587 G + 114 B + 500) / 1000 で重みの和が 1000 なので、どのチャンネルも
  収める必要のない画素では出力の輝度がちょうど L' になり、R = G = B のページは R = G = B = L' になる。
  薄い色のインクで刷ったページや黄ばんだ紙の色を灰色にしないため。エンジンが 1 画素も変えなかった
  ページも同じ形で返す。

素通し(`PrintAppearancePassReason`)。判定は同じファイルに対して常に同じで、素通しの画素は網点処理を
切ったときと同じにする。ヘッダだけで決まる素通し(`small`・`orientation`・`tooLarge`・`aspect` とヘッダで分かる
`format`)はデコードせずに従来の `ImageDecoding.decode` へ渡す。デコードの後に決まる素通し(`colour`・
`transparency`・デコード後の `format`)は、上限なしの要求なら prepare がデコードした画像を使い、上限ありの
要求なら `ImageDecoding.decode` をもう一度呼ぶ(そのページはデコードが 2 回になる):

| 理由 | 条件 |
|---|---|
| `format` | ImageIO で開けない(SVG・レトロ形式は従来のフォールバックへ)、フレームが 1 つでない、8 bit 以外、HDR のゲインマップや HDR の色空間、色モデルがグレー・RGB・索引色以外(CMYK など) |
| `small` | 辺が 128 px 未満(エンジンのタイル 1 枚に満たない) |
| `orientation` | EXIF の向きが 1 以外(エンジンは保存されたラスタをそのまま扱い、向きを変えた見え方では確かめていない) |
| `tooLarge` | 画素数が上限を超える: 物理メモリ 16 GB 未満の Mac は 900 万画素、それ以外は 1600 万画素(`PrintAppearance.defaultMaxPixels`。マシンごとに固定で、メモリ圧迫では変えない) |
| `aspect` | 幅 / 高さが 0.5〜1.6 の外。画素から距離への換算はページの高さを 173 mm とみなすので、単ページ(約 0.7)と 1 枚に収めた見開き(約 1.4)では成り立つが、縦長の帯や横長のパノラマでは強くまとめすぎる |
| `transparency` | 不透明でない画素がある |
| `colour` | sRGB へ描き直して max − min ≥ 32 の画素が 0.5% を超える(ヘッダがグレー、または不透明な 1 チャンネルのデコードは色なし) |

prepare は輝度と判定のために、ヘッダを読んだソースとは別の、何も問い合わせていない `CGImageSource` で
デコードする(同じソースで先にヘッダやゲインマップを問い合わせると、JPEG によってはデコード結果が ±1 変わる)。

エンジンの段の順(`Descreener`):

1. 線形化(8 bit の符号値 → 線形光。CPU)
2. パス 1: 128 px のタイルを 32 px 間隔で並べ、各タイルのスペクトルを CPU(vDSP)で求めて網点のピークを
   検出する(GPU のパス 2 が使うタイル平均もこの解析で記録する)。既定の経路は 256 タイルずつ GPU で候補を
   絞ってから CPU で検出する。ピークの数には 2 つの上限がある(cooViewer-nvib.6・cooViewer-yu91。細工した
   周期画像で作業域が 1〜2 GB、処理が数秒に膨らむのを防ぐ): 1 タイルで 512 個を超えたタイルは検出しない
   (列を空にする)。ページ全体のピーク総数の上限はタイル数 × 128 個と 1,048,576 個の小さい方。
   隣接タイル間の照合回数を抑えるため、各タイルのピーク数の二乗和の上限をタイル数 × 64²
   (下限 8,388,608、上限 33,554,432)とする。通常の最大 1,600 万画素で 4 px・45° の網点を全面に
   描いた合成ページは総数 643,634、二乗和 25,341,010 で処理できる。
   いずれかの予算を超えたらそのページを断る(`unsupportedPage`。
   両方の経路が 256 タイルのチャンクの検出ごとに確かめるので、表に書くのは予算 + 1 チャンク分まで)。
   実際のスキャン 1,078 ページでは、1 タイルの最大が 137 個(32 個を超えるタイルが 885 枚)、ページごとの
   タイルあたりの平均が中央値 0.54 個・p99 5.5 個・最大 7.7 個で、どちらの上限にも当たらない
   (1 タイルの上限が 128 個だったときは 1 ページの出力が変わった)。ページの予算をタイルあたり 128 個にするのは、
   検査の合成したきれいな網点のページ(タイルあたり平均で最大 46.2 個。4 px・45°)を断らず、細工したページ
   (タイルあたり約 300 個)を断るため(32 個では合成した網点のページを断った)
3. GPU の前段(delta の 0 埋め・エネルギーゲートの高域・q3 の窓の選択)。パス 1 の後に積み、
   続く CPU の段の間に GPU で走らせる
4. 近傍の一致(タイルをまたぐ唯一の同期点)
5. A2 判定(連結成分の一貫性。CPU・Double)
6. パス 2: ノッチ・逆 FFT・重ね合わせ
7. 後段: 正規化・エネルギーゲート・q3 エッジクランプ・再符号化

既定の経路(`PrintAppearanceEngine.Mode.automatic`)は候補の絞り込み・パス 2・後段を GPU で行い、CPU だけの
厳密な経路(`.cpuOnly`)との差は最大 1 階調(パス 2 の GPU FFT の丸めが vDSP と違うため)。調整値は定数で
(`Parameters.swift`、全項目を `PrintAppearanceKernelTests` で固定)、CPU 段の並列数は出力に影響しない。
1 ページの処理は段の境目の 6 か所(`PrintAppearanceStopPoint`: 開始前・パス 1 のチャンクの間・パス 1 の後・
近傍の一致の後・A2 の回の間・出力の段の前)で止められ、止めるときも失敗するときも、積んだコマンドバッファの
完了を待ってから戻る(先に積んだバッファが共有の記憶域へ書くため)。

**キャッシュの印**: `PrintAppearanceTag` は切なら空文字(既存のキーはすべて従来のまま)、入なら
`~pa<engineVersion><段階>`(段階は l / s / h。例 `~pa1s`)を返す。`PrintAppearance.engineVersion` は
現在 1 で、出力のバイトが変わり得る変更のたびに上げる。印は PageCache の名前空間(`"<色の同一性>|<印>"`)、
`Book.renderKey`(= `cacheKey` + 印)と `Book.pageKey(forEntryID:)`(`"<renderKey>#<ID>"`。印は `#` を
含まない)、そこから作るリサンプル・強ノイズ低減の中間画像・超解像(ディスク層を含む)・ルーペのキー、
`ImageProcessingSettings.printAppearanceTag` に入る。サムネイルは処理しないので `Book.cacheKey` のまま。
印はページごとでなく設定ごと(強め が 標準 に留まるページ・色のページ・素通しのページも、ファイルの
バイト列と印で結果が決まる)。印の下に入る画素は処理済みの画素と決定的な素通しだけで、GPU の失敗・
作業域の不足・取り消し・間引き・辞退は例外のまま返し、何もキャッシュしない(未処理の画素が「入」の印の
下に入ると、超解像のディスクキャッシュまで残るため)。

**切り替え**: `applySettings` が設定の変化を見て `Book.updatePrintAppearance` を呼ぶ。表示先の色の変更と
同じく PageCache・復号時の寸法の索引(`decodedPageInfo`)・省略情報(`evictedResampleKeys`)を捨て
(ページの寸法の索引 `pageSizeCache` は捨てない)、先読みの計画を止め、進行中の読み込みには以後合流させず、
`renderEpoch` と `stateRevision` を進め、旧い印の強ノイズ低減の中間画像の保持を外す。続けて表示の更新と
事前リサンプルの要求を失効させ、先読みの深さを組み直してから表示し直す(EPUB 表示モード中は戻るときの
`refreshDisplay` が新しい印で読む)。表示中の見開きは新しい見開きが揃うまで残り、一度に差し替わる
(空白も旧い印の画素も挟まない)。画像とキーは同じ `Book` の状態から組にする: `Book.Spread` は読み込んだ
ときの `renderKey` を持ち、`refreshDisplay`・元画像の再読込・事前リサンプル・ルーペはそれが現在の
`renderKey` と一致するときだけ採用する。`Book.image(at:)` は待つ前後で `renderEpoch` を比べ、旧い印の
画素を返さずに読み直す。本は作るときに現在の要求を受け取り、`refreshDisplay` も要求を合わせ直す。

**実行役**: `PrintAppearanceService.shared` はプロセスに 1 つで、エンジンも 1 つ(2 つ目は作業域を倍にする)。
エンジンは専用の直列 `DispatchQueue` の上だけで動き(§7.3)、待ち行列の状態はロック 1 つに置く。

| 規則 | 内容 |
|---|---|
| 順序 | 表示の仕事を最後に触れた順(新しいものから)、次に先読みの仕事を到着順 |
| 券 | `Book` は読み込みごとに `PrintAppearanceTicket` を作る。表示の要求が合流したら `touch`(表示の最新へ動かし、先読みなら表示に上げる)、未開始の先読みを辞退させるときは `decline`、計画が変わっても残るページは `replan`(辞退させずに新しい計画の順へ並べ直す) |
| 間引き | 本ごとに待っている表示の仕事は 4 つまで。5 つ目が来たら最も古く触れたものを `PrintAppearanceService.Superseded` で終える(表示の読み込みは取り消されないので、押しっぱなしのキーでは処理より速く溜まり、キーを離した後もエンジンが古いページで塞がるため)。`Book` は何もキャッシュせず、位置・並び・条件が変わっていなければ `image(at:)` が 3 回まで読み直す。ルーペの仕事(券なし)は数えず、間引かない |
| 追い越し | 表示の仕事が待っていれば、実行中の先読みのページを開始前かパス 1 のチャンクの境目で止め、先読みの先頭へ戻す。パス 1 を過ぎたページは最後まで処理する |
| 取り消し | 待っている仕事は外し、実行中の仕事は次の停止位置で止めて `CancellationError` で終える |
| QoS と並列数 | 表示・ルーペ・準備は `.userInitiated`(`.enforceQoS`)で全コア(16 まで)、先読みは `.utility` で min(8, 高性能コアの数)、省エネ中の先読みは 2。先に積んだ utility の枠が表示の仕事を拾ったときは、その仕事を userInitiated に引き上げて処理する |
| 作業域の予約 | 表示のページはデコードの間にヘッダだけを読み(`PrintAppearance.reservationSize`)、そのページの大きさの作業域をエンジンのキューで先に用意する。色のページになりうる(ヘッダがグレーでない)ページは直前の RGB のソースのページを処理したときだけ予約し、メモリ圧迫が critical の間は予約しない |
| 先読み | 要求があるとき `PreresamplePolicy.decodeAhead` はバイト予算の項を使わず、max(媒体別下限, リサンプル先読み+4)(12〜20 ページ。省エネ中は従来の規則で半分)。並列幅は `PreresamplePolicy.printAppearanceDecodeWidth`(4)まで(エンジンは 1 ページずつ処理するので、それ以上並べてもデコード済みのページが溜まるだけ) |

**準備**: カーネルは起動のたびにコンパイルする(§7.7)ので、最初のページを待たせないよう
`PrintAppearanceService.prepareIfNeeded()` が 1 度だけ、エンジンを作り、定数表に触れ、パイプラインを
コンパイルし、省エネ中でなければ 256×256 の合成ページを 1 枚処理する。網かけの表示を入れて起動したら
`AppDelegate.scheduleLaunchPrewarming` が `Task.detached(priority: .utility)` で呼ぶ(描画の予熱と違い省エネ中も、
`--snapshot` の実行でも行う。XCTest と書庫監査では行わない)。コンパイルの枠自体は `.userInitiated` で積む
(実行中の枠には後から優先度の引き上げが届かず、utility のコンパイルの後ろで最初のページが待つのが最悪の
場合のため)。起動後の切 ↔ 入は `applySettings` から `PrintAppearanceLifecycle` が受け、入れたら準備を積み、
切ったら `releaseAll` で作業域と GPU のパイプラインを手放す(設定は全体で 1 つなので、切った時点で全ての窓で
切られている。最初の観測は記録だけで、XCTest と書庫監査では何もしない)。準備の間に来たページは同じ
直列キューでその後ろに並ぶので二重にコンパイルせず、何も準備していなければ最初のページがその場で用意する。

**失敗時の扱い**(GPU が使えないことで未処理の画素を返すことはない):

| 事象 | 扱い |
|---|---|
| Metal のデバイスが無い、ライブラリ・パイプラインを作れない、カーネルの前提(実行幅 32 と各カーネルのスレッドグループの大きさ)を満たさない | 以後このエンジンは CPU だけで動く(`PrintAppearanceCPUOnlyReason.gpuUnavailable`) |
| GPU をまだ作っていないときにファイル記述子の余裕が無い(`FileDescriptorHeadroom.isAvailable()` が偽) | そのページは CPU の経路で処理し、次のページで GPU の作成を試みる |
| GPU の失敗(コマンドバッファの失敗、GPU の候補の絞り込みと CPU の判定の食い違い、作業域を確保できない) | 積んだ仕事の完了を待ち、同じページを CPU の厳密な経路で処理し直して返す |
| GPU の失敗が 2 ページ続く | 以後 CPU だけ(`repeatedGPUFailures`)。網かけの表示を切っても戻さない |
| GPU の集約に収まらないページ(ノッチの範囲が大きい) | CPU の経路で処理し直す(ページで決まることなので GPU の失敗には数えない) |
| 網点のピークが多すぎるページ(パス 1 の総数がタイル数 × 128 個を超える) | `unsupportedPage` で断る。検出は両方の経路で同じなので CPU で処理し直さず、GPU の失敗にも数えない(続いた数も変えない) |
| CPU の経路でも断るページ(`unsupportedPage`) | 決定的な素通し(切ったときと同じ画素)。アクティビティ窓の「失敗 / 断り」の「断り」に数える |

CPU だけで動いている状態は、アクティビティ窓(理由つき)と設定「表示」ペインの注記に出る。

**省エネ・アイドル・メモリ**: 省エネの判定は `PowerStateProviding.shouldConserveEnergy` の一つで、省エネ中は
先読みの並列数を 2、作業域を手放すまでのアイドルを 5 秒(通常 20 秒)にし、準備で合成ページを処理しない
(先読みの深さは従来の規則で半分)。網かけの表示そのものは省エネ中も入ったまま(ページの見た目を
決める設定のため)。作業域(記憶域と作業者)は次のときに手放し、コンパイル済みのパイプラインは残す:

| 契機 | 扱い |
|---|---|
| 待ちも実行中の仕事も予約もないまま 20 秒(省エネ中 5 秒) | 作業域を手放す |
| 400 万画素を超えるページの後に待ちも予約もない | 作業域を手放す |
| メモリ圧迫が warning 以上になり、仕事がない | すぐ作業域を手放す |
| メモリ圧迫が critical の間 | 毎ページの後に手放す |
| 網かけの表示を切る(`releaseAll`) | 作業域と GPU のパイプラインを手放す |

ページ大の一時領域(輝度、RGB のソースの sRGB の描き直し、エンジンの出力、色を戻した出力、縮小の出力と
vImage の一時領域、CPU の経路の記憶域と作業面、1 ページの間だけ使う表 `EngineScratch`)は malloc でなく
仮想記憶(`PageMemory`、`vm_allocate`)から確保し、手放したらすぐ OS へ返す。malloc の大きな確保は手放した
後も large-entry キャッシュに汚れたまま残り、ページ送りを止めた後もプロセスの使用量に数えられ続けるため
(`MallocLargeCache=0` で消えることで確かめた)。GPU の記憶域は共有ストレージの `MTLBuffer`。ヘッダがグレーの
ページは遅延デコードの画像を作業域へ描く中でデコードし、ImageIO に全面のデコード結果を作らせない。RGB の
ソースのページは描き直し(1 画素 4 バイト)を持ってエンジンを待ち、`recolour` の後に手放す。PageCache に
入る完成画像はグレーが 1 画素 1 バイト、RGB が 1 画素 4 バイト。

**制限**: 処理するのは、`PageImageDecoding.decode` を通り、しかも網点処理の要求
(`PageRequestIntent.printAppearance`)を渡した本のページの画像だけ。要求を渡すのは `Book` のページ読み込みと
ルーペだけ。PDF は `PDFSource` が描くページで入口を通らないため処理しない(PDF に入ったスキャンの漫画も
この版では処理しない)。サムネイル(一覧とページバーのバブル)は `ThumbnailCache` が同じ
`source.image(for:maxPixelSize:)`(同じ入口)で作るが、要求を渡さないので処理しない(ディスクキャッシュの
キーも `Book.cacheKey` のまま)。原寸表示パネル(View Original)もファイルそのものを見せるため要求を渡さない。
WebKit でラスタライズする FXL のページとリフロー EPUB も対象外。素通しの条件(上の表。縦横比・画素数の上限・辺 128 px を含む)はファイルだけで決まる。
**既知の制限**: 細い線が点線状(破線状)に途切れて見えることがある。

**検証と性能**: 出力のバイトは OS の vDSP・libm と GPU に依存する。テストは合成ページだけを使い、性質と
「CPU の経路から 1 階調以内」を確かめ、期待バイト列(ゴールデン)は持たない。Metal・GPU の経路を用意
できない環境では GPU の検査を `XCTSkip` で飛ばす。余弦・正弦の表に使う `__sincos_stret` は libm の非公開の
入口で、無くなったら `engineVersion` を上げて照合し直す。要求のあるページごとに `Logger` の debug 行 1 つと
signpost の区間 1 つを出す(subsystem `jp.coo.cooViewer`、カテゴリ `PrintAppearance`。段階の名前・寸法・経路・所要時間だけで、
ファイル名は載せない)。稼働状況は `PrintAppearanceService.stats()` と、設定(入切・強さ)・本の先読みの
実効値(深さ・幅)・サービスの構成(並列数・画素数の上限)から組み、アクティビティ窓の節と
`--dump-print-appearance-stats` の JSON が同じ値を出す(サービスが持たない値は出さない)。
合成ページでの実測(M2 Pro、2026-11-18、98d4f59): 13.4 MP の単ページが cold で約 0.42 秒、11.1 MP が約 0.36 秒、
13.4 MP の見開きが約 0.75 秒。

## 6. リスクと対策

| リスク | 対策 |
|---|---|
| 入力バインディング移行の取りこぼし(6 配列×modifier 符号化) | 旧スキーマの実データ(§5.7 既定+§7.6 の各版追記)をフィクスチャにした移行ユニットテストを先に書く |
| 書庫エンジンの失敗・スレッド安全性 | ArchiveSource actor で KaitoKit を直列化し、open・列挙の失敗は unreadable へ変換する。監査は例外境界と段階別の失敗分類を維持 |
| 見開き合成・ナビゲーションのエッジケース(§4.2-4.3 の複雑な相互作用) | PageLayout/Navigator を純粋ロジックとして切り出しテーブル駆動テスト |
| 「Tahoe らしさ」と挙動互換の衝突(全画面・設定即時反映) | §2.4 の仕様変更表で明示管理。迷ったら挙動互換を優先 |
| 旧 NSArchiver データ(色/フォント)の読替 | 読めなければ既定値へフォールバック(§13.5 が許容) |

---

## 7. 設計指針と横断ルール(コードを読む・書く人向け)

個々の機能表(§2.4)とは別に、コードベース全体を貫く約束事をここにまとめる。
新しい変更はこの指針に沿わせ、外れる場合は本書に理由を書き足すこと。

### 7.1 仕様書駆動

- 挙動はすべて仕様書(legacy-app-analysis.md)を根拠にする。コード中の
  コメントは `仕様書 §n` / `設計書 §n` の形で該当章を引用する。
- 旧実装と意図的に変える挙動は必ず §2.4 の表へ 1 行追加する。
  「なんとなく改善」で挙動を変えない(利用者は旧挙動に最適化されている)。

### 7.2 永続データの互換性

- UserDefaults ドメイン `jp.coo.cooViewer` と旧キー(特にバインディング
  6 配列 `KeyArray*`/`MouseArray*`)は 1.x と互換のまま維持する。
  スキーマを変えるときは §13.5 に対応する移行マッピングが必須。
- 本ごとの状態(しおり・最終ページ・per-book 設定)は v2 ストア
  (`Application Support/jp.coo.cooViewer/BookStates/`、1 冊 1 JSON)。
  旧キー(BookSettings/RecentItems/LastPages)は初回に一括インポートした後
  **1.x 用に凍結保持**し、新実装からは読みも書きもしない。
- 状態 JSON のファイル名は鍵(`BookHistoryKey`)の SHA-256。鍵はリンクを解決したパスで、書庫内の
  EPUB では論理 URL から版を除いたもの。鍵の作り方は `BookHistoryKey` の 1 か所に置く。
  書庫内の EPUB は位置・しおり・census を自身の鍵で保存し、最近の一覧に入っているかの判定には
  外側の書庫の鍵を使う(`EPUBHistoryKeys`)。
- 新規の設定キーは既存キーと衝突しない名前にし、未設定時の既定値を
  コード側で保証する(registerDefaults か アクセサの補正)。
- 一冊の位置・設定・しおりは保存スナップショットで一度に反映し、状態 JSON は
  一回だけ更新する。リフローの census は最終状態に残す内容がある場合だけ保持する。
  保存結果は状態 JSON の成否を表し、別ファイルの最近の一覧の成否は含まない。
  EPUB の成功時刻は保存できた時だけ進め、失敗後も最終試行から30秒の間隔を空ける。

### 7.3 並行性

- UI と Book は `@MainActor`。スレッド安全でないライブラリを包むソース
  (KaitoKit、PDFDocument)は actor で直列化する。
- 非同期の競合は**世代番号**で守るのが本アプリの定石:
  `openGeneration`(開くフローの連打)、`displayGeneration`(表示更新)、
  `resampleGeneration`(リサンプルの遅延書込)、`ThumbnailOverlayModel.presentationEpoch`
  (一覧の開閉連打)、`epubPresentEpoch`(EPUB 提示の連打 — 合本内の EPUB↔EPUB 移動は
  `openGeneration` を動かさないため別建て)、ThumbnailCache の世代付き in-flight。
  await をまたいだら世代を照合してから状態に触れる(commit 点の直前と各 await 後)。
- 開く準備中の Book はローカルな候補として保持する。保護コンテンツの判定・保存状態の
  復元・初期位置・タイトルが揃い、最後の openGeneration 照合を通った後に同期で採用する。
  採用時に最近の一覧へ登録する。閉窓や後発要求で未確定の本を保存対象にしない。
- 事前リサンプルのキャッシュ照会は取得時の ImageProcessingSettings を固定し、完成画像へ添える。
  ReaderView は表示直前に現在の処理条件と照合する。照会中に設定が変わった場合は完成画像を
  採用せず、通常の描画経路で現在の条件を使う。
- 同じ結果を二重に計算しない: Book.inFlightLoads・ThumbnailCache.inFlight・
  EPUBScreenAtlas.measuring・`EPUBParseCoalescer`(同一 URL の EPUB 解析)の
  「単一飛行+合流」パターンを踏襲する(合流エントリの自己退去はタスク同一性/
  世代 ID で照合し、完了済みタスクへ後続要求が居座らないようにする)。
- Book 専用の PageCache は MainActor 上で同期操作する。メモリ索引の照会・
  読み込み登録・表示上限変更による失効を await で分断しないため。
  デコードは従来どおり独立タスクで行い、完了時は登録世代を照合してから格納する。
- Book の見開き取得は位置・並び・見開き条件の変更を検出したら再計算する。
  後退・巻末移動・見開き再調整の待機中にジャンプや設定変更が入った場合は
  旧操作を失効させる。同方向の後退どうしは新しい位置から再判定して両方を反映する。
- 指追従のページカールは操作ごとのセッションが開始位置・着地点・準備 Task を持つ。
  取消は後発操作がない場合だけ開始位置と表示枚数へ同期復元する。確定済みの
  連続操作は前の着地点の表示枚数まで待ち、未確定の操作は次のジェスチャーで失効する。
  旧本/旧操作の準備完了は新しいカール状態に触れない。オーバーレイの予約と
  表示用の一回消費フラグは、リサンプルキャッシュ照会後の世代照合を通ってから渡す。
- ルーペの画像取得も要求世代・Book 同一性・位置と表示世代を await 後に照合する。
  ソース内でしか一意でないページ ID だけで別の本へ結果を差し込まない。
  倍率・ノイズ低減・保護コンテンツの設定と PageEntry は要求中に固定する。
- 読み取り I/O は SourceReadGate(メディア速度別の同時数)で絞る。
  ゲートは I/O だけを覆い、CPU デコードはゲート外で並列に行う。
- ユーザーの本に触れるファイルシステム呼び出し(ディレクトリ列挙・stat・存在判定)は
  メインアクターに置かない: NAS では 1 回が数 ms、死んだマウントでは SMB タイムアウトまで
  止まる。同フォルダの兄弟一覧(`SiblingBooks.scan`)、最近の一覧の実在確認
  (`BookHistoryStore.existingRecentBookPaths` / `mostRecentExistingBook`)と復元ゲート
  (`isWithinRecentLimit`: 一覧内の位置が表示上限内なら I/O なし)、開く対象の存在確認、
  本を開くときの初期ソートと同一性キー(`Book.prepare`)、ソート変更の並べ替えは detached task
  で計算し、結果は世代・親フォルダ・本の同一性を照合してから適用する。Open Recent メニューは
  前回確認した実在状態(未確認は表示)で即時に埋め、背面の再確認後に差し替える。入口は
  `FileSystemProbing` / `PageSorting` で差し替え可能にし、テストは遅延する偽物で
  メインアクターが止まらないことと古い結果が捨てられることを確認する。
  既定の `FileManagerProbe` は塞がる FileManager 呼び出し(列挙・存在判定・開く対象の
  種別 stat・同一性の stat)を協調プールの外、**パスのボリュームごとに分かれた**幅 4 の専用
  キュー(`BlockingProbeQueue`: OperationQueue、超過分はスレッドを持たずに待つ)で走らせ、
  continuation で橋渡しするため、死んだマウントにぶら下がった呼び出しが協調スレッドを
  奪って書庫 actor やデコードを止めることはなく、ぶら下がった幅ぶんの呼び出しが別ボリューム
  (ローカルの本を開く stat・兄弟走査・最近の一覧の実在確認)を待たせることもない。
  ボリュームの選択(`VolumeProbeQueues` / `MountTable`)は対象パスに触れない: 対象を
  statfs / `volumeURLKey` すると選択自体が死んだマウントで止まるため、
  `getmntinfo_r_np(MNT_NOWAIT)`(カーネルの写しを返すだけで各 FS へ問い合わせない)で読んだ
  マウントポイント一覧とコンポーネント境界での最長一致(字句だけ。`/Users` は firmlink 先の
  Data ボリュームではなく `/` に落ちるが、ローカルの仕事を 1 本の健全なキューへ集める望む結果)。
  一致しないパスはルートのキュー。テーブルの写しは `MountTableCache.live`(1 秒で読み直し。
  NSWorkspace のマウント通知は AppKit を Core へ持ち込み登録前に穴ができるので使わない)を
  probe と EPUB ステージングのコピーキュー(幅 2、元ファイルのボリューム単位)が共有する。
  キューはそのボリュームへの最初の要求で作り、消えたボリュームのキューは暇になった時点で
  捨て、ルート以外は 16 本まで(上限で新顔が来たら暇なキューを 1 本捨てて譲り、全部塞がって
  いるときだけルートを共有。最悪 (16 + 1) × 4 スレッド)。EPUB ステージングのリンク解決は
  2 段(解決は入力パスのボリュームのキュー、実体の安全性判定は解決後の実体のボリュームの
  キュー)で、死んだ NAS を指すローカルのリンクがルートのキューの枠を塞がない。
  コレクションのドリル先選定(`innerBook` / `folderLeadsToBookContent`)と空フォルダの
  サブフォルダ画像ヒント(`subfoldersContainImages`)の再帰走査も detached task ではなく
  走査対象のボリュームのキューで丸ごと 1 回の `run` として走らせる(2000 項目の打ち切りと
  その真偽・パッケージと隠しファイルの扱い・名前順は変えない。キューの上から同じキューを
  待たないよう、内側の塞がる呼び出しは直接呼ぶ)。
- 状態ストアの鍵(§7.2)はリンクの解決でファイルシステムへ照会するため、本を開く流れでは
  メインアクターの外で、対象のボリュームのキューを使って作る。画像本は `Book.open` の準備(`Book.prepareOffMain`)で作って
  `Book` が、リフロー EPUB は開く流れと合本からの往来で提示の前に作って(`EPUBHistoryKeys.resolve`)
  `EPUBReadingSession` が持ち、開いている間にリンクの向きが変わったりファイルが消えたりしても
  同じ鍵で読み書きする。生のパスを受ける `BookHistoryStore` の入口は呼ぶたびにその場で解決するので、
  合本の巻ごとの census の照会とテストにだけ使う。
- 複雑な FXL EPUB の WebKit ラスタライズは専用の2枠を使い、レンダラの
  保持も2個までに制限する。同じ出版物の要求は同じ枠へ合流し、別冊の枠を
  待機ページで埋めない。使用中/待機中の要求があるレンダラは追い出さず、
  空きができてからアイドルの LRU を入れ替える。破棄時はソースごとの所有者 ID を
  外し、他ソースや進行中の描画が使わなくなってから `invalidate()` する。
  保持中のレンダラも最後の描画から 20 秒アイドルなら Washi が不可視ウインドウと
  WebContent プロセスだけを畳み、次の描画で作り直す(`idleReleaseInterval`、
  Washi の census / サムネイルの解放間隔と同じ。本を閉じたときの `invalidate()` は従来どおり)。
- 網点処理のエンジン(`PrintAppearanceEngine`)は `concurrentPerform` と GPU の完了待ちでブロックするので、
  `PrintAppearanceService` の専用の直列 `DispatchQueue` の上だけで動かし、メインアクタ・Swift Concurrency の
  協調スレッド・`ImageResampler` の actor には載せない。呼び出し側は取り消しハンドラ付きの継続で待つ。
  エンジンは Sendable でないクラスで、キューの上からだけ作り触る箱に入れる。待ち行列の状態は
  `OSAllocatedUnfairLock` 1 つに置く(actor にしないのは、表示の要求がメインアクタから先読みの仕事を
  追い越すとき、並べ替えと停止の判定を同期的に済ませるため。実行中のページの停止位置から actor へは
  問い合わせられない)。ロックは 1 ページの処理の間は持たず、`PrefetchDecodeGate` の枠もエンジンを待つ間は
  持たない(§5)。

### 7.4 エラーの扱い

- 仕様書 §4.17 の構造破損・非対応の子は従来どおり黙って除外し、壊れページは
  理由入りプレースホルダでページ数を保つ。
- フォルダ合本の子に限り、親フォルダへの到達を確認できた場合の `ENOENT`(リンク切れ・列挙後の消失を含む)、
  `ENOTDIR`、`ELOOP`、`EACCES`、`EPERM` は待機・再試行・同意なしで除外する。
  Cocoa の不在(4/260)・権限拒否(257)も同じ扱いとする。恒久的な失敗は再試行しても直らず、毎回の同意を求めない。
  親フォルダの到達不能・到達確認の期限切れはこの除外より優先し、NAS 切断による子の `ENOENT` は保存先の失敗として示す。
  `EIO`、`ETIMEDOUT`、`ENOTCONN`、`ENETDOWN`、`ENETUNREACH`、`EHOSTDOWN`、`EHOSTUNREACH`、`ENXIO`、
  `ECONNRESET`、`EMFILE`、`ENFILE`、`EAGAIN`、`ENOMEM`、`ESTALE`、`ENOSPC` は従来どおり環境要因として扱う。
  利用者が開いた本自体の不在表示と、書庫内のネスト書庫の扱いは変更しない。
- 環境要因で合本・ネスト本を組み立てられないときは、窓内に読めない巻名・原因(最大 3 巻を巻ごとの行で表示)・
  未確認冊数と「もう一度読み込む」を表示する。ビープやモーダルを出さず、ページが
  無断で欠けた本として表示・保存しない。短い自動再試行と打切り予算は §2.4 の範囲に限定し、
  失敗画面を表示中のマウント・復帰通知では、保存先への到達を確認できたときだけ一度読み直す。手動再読込は元の
  ページ指定と解錠状態、成功済みの子を引き継ぐ。全失敗が不在ならフォルダ候補を更新する。
- フォルダ合本(`NestedFolderSource`)だけは、保存先へ到達でき、成功した子か画像があるとき、
  「読めない巻を除いて開く」を第二ボタンとファイルメニューに示す。既定ボタン・ショートカットは持たず、
  読書のキーフォーカスを奪わない。同意は毎回必要で、本ごとにも記憶しない。
  `ArchiveSource` のネスト組立は成功子を保持しないため対象外。
- 部分本は成功子・画像を再読込せず束ね、失敗・未確認の各巻を元の並び位置に一枚のカードとして残す。
  カードは巻名の末尾成分・平易な原因・再読込案内を示し、常に単独表示する。ID は候補序数の
  1M 域の末尾を予約し、実ページをその手前に制限する。サムネイル・ページバー・スライドショーも
  通常のページとして扱い、EPUB の代理ページや census には分類しない。ページ表示と窓タイトルに
  欠落冊数を添え、開いたとき VoiceOver でも伝える。構造破損の黙殺は仕様書 §4.17 のまま。
- 部分本の保存規則は `Book.isPartial` から保存スナップショットへ渡す。最終位置は画像上なら番号とパスを
  保存し、カード上なら元の記録を保持する。保存パスがカードの巻内を指す場合はそのカードへ復元し、
  欠落パス・旧番号だけの記録も明示移動までは変更しない。復元は実ページまたは巻パスで照合し、
  旧番号へは代替しない。GoToLastPage の確認設定は照合後のページに対して適用する。
  しおりと旧見開きマークは保存済み配列をそのまま残し、編集は HUD で拒否する。しおりへの移動は
  パス一致だけを使い、旧番号マークと ComicInfo の番号ヒントは適用しない。履歴のパス記録は許可し、
  v2 スキーマ・UserDefaults キーは変更しない。
- 部分本でも ⌘R と一度だけのマウント・復帰時再読込を有効にする。同じソースで失敗子だけを読み直し、
  完全版が組めたら現在のパスへ移る。カード上ならその巻の先頭ページへ移るが、保存位置の復元で実際に
  そのカードへ着地し、その後に明示移動していなければ巻内の元の画像へ戻る。復元の無効・辞退時は
  表示中のページを保つ。EPUB 中はエントリ列・設定・復旧フラグだけを持ち、画像本の
  PageCache は保持しない。再読込世代は表示切替で消さず、重複実行を防ぐ。再失敗時は部分本を保ち、
  手動だけ残りの欠落冊数を短い HUD で知らせる。自動再読込の失敗は無言とする。
  スプール予算は登録済みの書庫と書庫カードの数で等分し、除外・省略した巻は数えない。
  完全版への移行後も既存分との合計を上限内に保つ。
- 本自体が見つからない場合も同じ窓内表示に統一する。保存先へ到達できて本が不在の
  ときだけ履歴へ不在を記録し、切断中は記録しない。確認は既存の祖先まで遡り、
  `/Volumes/<name>` のマウントポイントが消えていればそこで切断と判断する。
  失敗画面から別の本を開く場合も、採用に至らなければ元の再読込操作を復元する。
  スライドショーでは欠けた本を飛ばす。
  その他の開けない本の扱いと、パスワード入力等の必須対話は従来どおり。

### 7.5 設定の反映

- 設定は即時反映(旧 Cancel ロールバックは廃止)。反映経路は
  「defaults 書込 → UserDefaults.didChangeNotification →
  ReaderWindowController.applySettings(連続書込は 1 回にまとめる)」に
  一本化する。メニューからの変更も同じ defaults を書く。
- 変更通知は変わったキーを持たず、ウインドウ枠の自動保存でも届く。applySettings は最初に設定を一度だけ
  `ReaderSettingsSnapshot` へ読み、前回適用した控えと等しく、表示対象(本・ページの有無・EPUB モード)も
  同じなら適用しない(サムネイル一覧のセルサイズの照合だけは毎回行う)。違えば、変わった種類と、
  表示対象が変わったときはそれに依る種類だけを適用する。EPUB の表示設定は設定どうしだけを比べ、
  表示対象の変化では適用し直さない。適用の処理は設定を控えからだけ受け取るので、反映する設定を
  足すときは控えにも項目を足す。
- 設定でない入力(リサイズ・backing scale・全画面の出入り)への追従は、設定の再適用に頼らない。
  それぞれの通知のハンドラが `refreshDisplayIfCapRaised()`(表示キャップ・先読みの深さ・アニメの表示枠)と
  `refreshEPUBLoupeSnapshot()` を呼ぶ。
- **メニューにある設定的項目は必ず設定ウインドウにもある**。メニューは
  頻繁に切り替えるものの抜粋という位置付けを維持する。
- 設定ペインに項目を足したら SettingsView.searchTerms(検索索引)にも足す。

### 7.6 検証とテスト

- ロジック(ソート・見開き判定・バインディング解決・レイアウト・永続化・
  検索など)は必ず CooViewerTests にユニットテストを持つ。
- 見た目の変更はスナップショット CLI(development-guide.md 参照)で
  実画面を確認する。スクリーンショット権限が無くても検証できる。

### 7.7 Apple Silicon 前提の実装選択

- arm64 のみ・macOS 26 以降が前提。ハードウェア HEIC エンコード
  (サムネイルキャッシュ)、MetalFX Spatial(拡大)、EDR(HDR ゲイン
  マップ表示)、多コア並列デコード(読み取りゲートと分離)を積極的に使う。
- 大きなピクセルバッファは所有権移譲(malloc + CGDataProvider の
  releaseData)でコピーを避ける(MetalFXUpscaler・RetroImageDecoding 参照)。
- 網点処理の Metal カーネル(10 種)は `.metal` ファイルも metallib も置かず、`PrintAppearanceKit/Kernels.swift`
  の文字列を実行時に `makeLibrary(source:options:)` でコンパイルする(Metal Toolchain を要しない)。
  `mathMode = .safe`・`mathFloatingPointFunctions = .precise` とソース側の `#pragma METAL fp contract(off)` で
  Swift 側と同じ丸めにする。カーネルは 32 レーンの SIMD グループ(`simd_shuffle_xor`・`simd_ballot`)を
  前提にするので、パイプラインごとに実行幅 32 とスレッドグループの大きさを確かめ、満たさない GPU では
  エンジンが CPU だけで動く。起動のたびにコンパイルするため、網かけの表示を入れて起動したときは裏で
  準備する(§5)。
- 網点処理のページ大の一時領域は malloc でなく仮想記憶(`PageMemory`、`vm_allocate`)から確保し、
  手放したらすぐ OS へ返す。`Data` に包むときも `bytesNoCopy` と `.virtualMemory` の解放で複製しない(§5)。

### 7.8 コメント規約

- コメントは**日本語のみ**(英語併記はしない)。挙動が仕様書・設計書に
  由来する箇所は必ず章番号を引用する。
- 「何をしているか」より「なぜそうなのか(仕様・回避したバグ・性能理由)」を
  書く。周辺コードとの関係(誰が呼ぶか・何と競合するか)が自明でない場合は
  それも書く。

### 入力表示と外部参照の残余

書庫由来の案内用の名前は `EntryNameFormatter` で bidi 制御文字(U+202A–202E / U+2066–2069)を
除去し、改行・行区切り(U+2028/U+2029)と長さを制限する。その後 `EPUBTitleFormatter` の
自動方向と同じく、強い RTL 文字を含む名前を FSI/PDI で囲み、周囲の文字方向へ漏らさない。
ASCII・日本語だけの名前は隔離記号を足さない。加工は表示文に限り、パス・永続キー・比較には使わない。
ComicInfo の情報欄は値ごとに 2,000 文字・40 行、章メニューは 5,000 件までとし、
見開きヒントには全 Pages を使う。

Washi 側の画面外 webview(census / サムネイル / FXL rasterizer)には外部ネットワークを遮断する
`WKContentRuleList` が無く、画面上のリーダーにも rule list の追加が初回 load より後になる競合窓が
ある。cooViewer 側では変更せず、Washi の `EPUBOffscreenWebViewConfiguration.make` に同じ rule list を
追加し、rule list を待ってから load するのが修正案となる。

Sparkle の feed 署名(`SURequireSignedFeed`)はインラインの `<description>` に埋め込む
release notes の HTML 本文と metadata の改変を防ぐ。2.0b50 以降では未署名のリンク先ノートも
拒否されるため、動的な GitHub ページの `releaseNotesLink` は使わず、ブラウザ用の
`fullReleaseNotesLink` に置き換える。`SUVerifyUpdateBeforeExtraction` は展開前の更新検証を要求する。
2.0b60 以降は Sparkle 2.11 の `SURequireFeedBundleIdentifier` で署名済み feed を
`jp.coo.cooViewer` に限定し、使用しないパッケージ形式の更新は `SUAllowsPackageUpdates` で無効にする。
任意コードの配布と downgrade は既に enclosure 署名と installer の
降版検査で防いでいる。feed 署名は鍵の漏洩とリポジトリへの書き込み権限そのものを守らない。
