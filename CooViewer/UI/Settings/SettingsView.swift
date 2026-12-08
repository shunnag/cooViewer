import PrintAppearanceKit
import SwiftUI
import Sparkle

/// 設定ペインの定義(macOS のシステム設定風サイドバー。設計書 §2.4)。
/// rawValue は保存キー SettingsSelectedTab の値。旧 TabView 時代の 0-4 の
/// 意味(0=一般/1=表示/2=操作/3=キー割り当て/4=高度)を維持したまま、
/// 新設ペインを 5 以降に追加している。表示順は sidebarOrder が決める。
enum SettingsPane: Int, CaseIterable, Identifiable {
    case general = 0
    case display = 1
    case control = 2
    case keyBindings = 3
    case advanced = 4
    case books = 5
    case pageNumber = 6
    case pageBar = 7
    case decoders = 8
    case mouseBindings = 9
    case epub = 10

    var id: Int { rawValue }

    /// サイドバーの表示順(rawValue の並びとは独立)
    static let sidebarOrder: [SettingsPane] = [
        .general, .books, .epub, .display, .pageNumber, .pageBar,
        .control, .keyBindings, .mouseBindings, .decoders, .advanced,
    ]

    var title: String {
        switch self {
        case .general: String(localized: "General")
        case .books: String(localized: "Books")
        case .epub: "EPUB"
        case .display: String(localized: "Display")
        case .pageNumber: String(localized: "Page Number")
        case .pageBar: String(localized: "Page Bar")
        case .control: String(localized: "Control")
        case .keyBindings: String(localized: "Key Bindings")
        case .mouseBindings: String(localized: "Mouse & Gestures")
        case .decoders: String(localized: "Decoders")
        case .advanced: String(localized: "Advanced")
        }
    }

    var symbolName: String {
        switch self {
        case .general: "gearshape"
        case .books: "books.vertical"
        case .epub: "book.pages"
        case .display: "book"
        case .pageNumber: "number"
        case .pageBar: "slider.horizontal.below.rectangle"
        case .control: "computermouse"
        case .keyBindings: "keyboard"
        case .mouseBindings: "magicmouse"
        case .decoders: "cpu"
        case .advanced: "gearshape.2"
        }
    }

    var iconColor: Color {
        switch self {
        case .general: .gray
        case .books: .blue
        case .epub: .mint
        case .display: .purple
        case .pageNumber: .orange
        case .pageBar: .teal
        case .control: .green
        case .keyBindings: .indigo
        case .mouseBindings: .cyan
        case .decoders: .red
        case .advanced: .brown
        }
    }
}

/// 設定画面(旧 PreferenceController の主要項目。仕様書 §6)。
/// システム設定(macOS 26)風の「サイドバー+検索+詳細」構成。検索語は
/// 各ペインの索引(SettingsSearch)でサイドバーを絞り込む。
/// 旧実装の「Cancel で全ロールバック」方式と異なり即時反映(設計書 §2.4)。
struct SettingsView: View {
    /// 自動アップデート設定用の Sparkle updater(起動時に注入。スナップショット/
    /// XCTest では未起動のため nil を渡し、UserDefaults 直読みで UI だけ成立させる)
    var updater: SPUUpdater?

    /// システムのフォントファミリ一覧(body 再評価のたびに AppKit へ問い合わせない)
    private static let availableFontFamilies: [String] =
        NSFontManager.shared.availableFontFamilies

    /// @AppStorage は private のため合成 memberwise init も private になり別ファイルから
    /// 呼べない。updater を注入できるよう明示的 init を用意する(他は宣言時の既定値)
    private let readerWindow: NSWindow?

    init(updater: SPUUpdater? = nil, readerWindow: NSWindow? = nil) {
        self.updater = updater
        self.readerWindow = readerWindow
    }

    @AppStorage("ReadMode") private var readMode = 0
    @AppStorage("SpreadCoverSingle") private var spreadCoverSingle = false
    @AppStorage("RespectComicInfoReadingDirection")
    private var respectComicInfoReadingDirection = false
    @AppStorage("UseComicInfoLayoutHints")
    private var useComicInfoLayoutHints = false
    @AppStorage("SortMode") private var sortMode = 0
    @AppStorage("LoopCheck") private var loopCheck = 0
    @AppStorage("GoToLastPage") private var goToLastPage = 0
    @AppStorage("ReadSubFolder") private var readSubFolder = false
    @AppStorage("RememberBookSettings") private var rememberBookSettings = false
    @AppStorage("OpenLastFolder") private var openLastFolder = true
    @AppStorage("LaunchWindowMode") private var launchWindowMode = 0
    @AppStorage(SettingsStore.bookWindowSizeKey) private var savedBookWindowSize: String?
    @State private var showsWindowSizeHint = false
    @AppStorage("AlwaysRememberLastPage") private var alwaysRememberLastPage = false
    @AppStorage("OpenRecentLimit") private var openRecentLimit = 10

    @AppStorage("SingleSetting") private var singleSetting = 740
    @AppStorage("FitMode") private var fitMode = 0
    @AppStorage("PageTurnAnimation") private var pageTurnAnimation = 0
    @AppStorage("NoiseReductionLevel") private var noiseReductionLevel = 0
    @AppStorage("NoiseReductionScope") private var noiseReductionScope = 0
    /// 「強(ML モデル)」の同意済みフラグ(初回のみ確認を出す)
    @AppStorage("NoiseReductionMLAccepted") private var mlModelAccepted = false
    /// 「最高(×4 ML)」の同意済みフラグ(強とは別モデルなので別に確認する)
    @AppStorage("NoiseReductionSRAccepted") private var srModelAccepted = false
    @State private var showsMLConsentAlert = false
    @State private var showsSRConsentAlert = false
    @ObservedObject private var mlStatus = MLModelInstallStatus.noise
    @ObservedObject private var srStatus = MLModelInstallStatus.superResolution

    /// モデルの導入状態の表示文(強・最高で共通の文面)
    private var mlStatusDescription: String {
        let state = noiseReductionLevel == 4 ? srStatus.state : mlStatus.state
        switch state {
        case .notInstalled:
            return String(localized: "Model: not downloaded yet")
        case .downloading:
            return String(localized: "Model: downloading…")
        case .ready:
            return String(localized: "Model: ready")
        case .failed:
            return String(localized: "Model: unavailable (retried automatically when needed)")
        }
    }
    @AppStorage("Interpolation") private var interpolation = 0
    // 網かけの表示(新設キー。設計書 §2.4・§5)。強さの既定 1 は registerDefaults と同じ値
    @AppStorage("HalftoneDisplayMode") private var halftoneDisplayMode = 0
    @AppStorage("HalftoneDisplayStrength") private var halftoneDisplayStrength = 1
    /// 網点処理のエンジンの状態(CPU だけで動いているときの注記用。ペインを開いたときと切り替えたときに読む)
    @State private var halftoneEngineStatus: PrintAppearanceEngineStatus?
    @AppStorage("ShowNumber") private var showNumber = true
    @AppStorage("ShowPageBar") private var showPageBar = true
    @AppStorage("PlayAnimatedImages") private var playAnimatedImages = true
    @State private var thumbnailCellSize = Double(ThumbnailZoomSetting.read())

    // ページ番号/ページバー(仕様書 §3.4, §6.1。色と寸法は SettingsStore 経由)
    @AppStorage("ShowRelativePaths") private var showRelativePaths = false
    @AppStorage("PageNumPosition") private var pageNumPosition = 0
    @AppStorage("PageNumAutoHide") private var pageNumAutoHide = false
    @AppStorage("PageNumFontFamily") private var pageNumFontFamily = ""
    @AppStorage("PageNumFontSize") private var pageNumFontSize = 11.0
    @AppStorage("PageBarPosition") private var pageBarPosition = 0
    @AppStorage("PageBarAutoHide") private var pageBarAutoHide = false
    // PageBarSize は辞書のため @AppStorage が使えない。@State を鏡にして
    // onAppear で読み込み、変更時に SettingsStore へ書き戻す
    @State private var pageBarWidth = 200.0
    @State private var pageBarHeight = 15.0
    @State private var pageBarShowsThumbnail = true

    @AppStorage("CanScrollMode") private var canScrollMode = 0
    @AppStorage("SwipeToTurnPage") private var swipeToTurnPage = true
    @AppStorage("FlipSwipeDirection") private var flipSwipeDirection = true
    @AppStorage("GestureHUDEnabled") private var gestureHUDEnabled = true
    @AppStorage("SmartZoomEnabled") private var smartZoomEnabled = true
    @AppStorage("ForceClickLoupe") private var forceClickLoupe = true
    @AppStorage("EPUBPinchFontScale") private var epubPinchFontScale = true
    @AppStorage("EPUBFontScale") private var epubFontScale = 1.0
    @AppStorage("EPUBPageMargins") private var epubPageMargins = 1
    @AppStorage("EPUBDefaultFont") private var epubDefaultFont = ""
    @AppStorage("EPUBTheme") private var epubTheme = 0
    @AppStorage("EPUBForceReadableColors") private var epubForceReadableColors = true
    // EPUB の脚注・組版・印刷ページ(cooViewer-oxr.32/.33/.38、設計書 §2.4)
    @AppStorage("EPUBFootnotePopover") private var epubFootnotePopover = true
    @AppStorage("EPUBHidesFootnoteAsides") private var epubHidesFootnoteAsides = false
    @AppStorage("EPUBLineHeightScale") private var epubLineHeightScale = 0.0
    @AppStorage("EPUBLetterSpacing") private var epubLetterSpacing = 0
    @AppStorage("EPUBParagraphSpacing") private var epubParagraphSpacing = 0
    @AppStorage("EPUBForceFont") private var epubForceFont = false
    @AppStorage("EPUBHidesRuby") private var epubHidesRuby = false
    @AppStorage("EPUBShowsPrintPage") private var epubShowsPrintPage = false
    @AppStorage("WheelSensitivity") private var wheelSensitivity = 1.0
    @AppStorage("PrevPageMode") private var prevPageMode = 0
    @AppStorage("SlideshowDelay") private var slideshowDelay = 0.0

    // 高度な設定(ReadingResourceDefaults と同値の既定)
    @AppStorage("AdaptiveMediaTuning") private var adaptiveMediaTuning = true
    @AppStorage("PowerPolicy") private var powerPolicy = PowerPolicy.default
    @AppStorage("ZipLazyLocalHeaders") private var zipLazyLocalHeaders = true
    @AppStorage("AdvancedSpoolPolicy") private var advSpoolPolicy = 0
    @AppStorage("AdvancedSettingsEnabled") private var advancedEnabled = false
    @AppStorage("AdvancedMemoryPercent") private var advMemoryPercent =
        ReadingResourceDefaults.memoryPercent
    @AppStorage("AdvancedPrefetchAhead") private var advPrefetchAhead =
        ReadingResourceDefaults.prefetchAhead
    @AppStorage("AdvancedPrefetchBehind") private var advPrefetchBehind =
        ReadingResourceDefaults.prefetchBehind
    @AppStorage("AdvancedDisplayPixelCap") private var advDisplayPixelCap =
        ReadingResourceDefaults.displayPixelCap
    @AppStorage("AdvancedSpoolLimitGB") private var advSpoolLimitGB =
        ReadingResourceDefaults.spoolLimitGB
    @AppStorage("AdvancedPrepareNextBookPages") private var advPrepareNextBook =
        ReadingResourceDefaults.prepareNextBookPages
    @AppStorage("AdvancedThumbnailCacheDays") private var advThumbnailDays =
        ReadingResourceDefaults.thumbnailCacheDays

    // 独自デコーダの形式トグル(RetroFormatToggle と同じキー。既定は有効)
    @AppStorage("RetroDecodeMAG") private var retroDecodeMAG = true
    @AppStorage("RetroDecodeMAKI") private var retroDecodeMAKI = true
    @AppStorage("RetroDecodePi") private var retroDecodePi = true
    @AppStorage("RetroDecodePIC") private var retroDecodePIC = true
    @AppStorage("RetroDecodePNM") private var retroDecodePNM = true

    /// 前回選択していたペイン(検証用に引数 -SettingsSelectedTab n でも指定可。
    /// 値は SettingsPane.rawValue)
    @AppStorage("SettingsSelectedTab") private var selectedTab = 0

    /// 検索語(検証用に引数 -SettingsSearchText <語> で初期値を注入できる。
    /// アプリ自身はこのキーへ保存しないため通常起動では常に空)
    @State private var searchText =
        UserDefaults.standard.string(forKey: "SettingsSearchText") ?? ""

    var body: some View {
        NavigationSplitView {
            sidebar
        } detail: {
            detailPane
                .navigationTitle(selectedPane.title)
        }
        .frame(minWidth: 720, minHeight: 520)
    }

    private var selectedPane: SettingsPane {
        SettingsPane(rawValue: selectedTab) ?? .general
    }

    // MARK: - サイドバー

    private var sidebar: some View {
        List(selection: selectedPaneBinding) {
            ForEach(sidebarMatches, id: \.id) { match in
                if let pane = SettingsPane(rawValue: match.id) {
                    paneRow(pane, matchedTerms: match.matchedTerms)
                        .tag(pane)
                }
            }
            if sidebarMatches.isEmpty {
                Text(String(localized: "No Results"))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.top, 12)
            }
        }
        .listStyle(.sidebar)
        .safeAreaInset(edge: .top, spacing: 0) { searchField }
        .navigationSplitViewColumnWidth(min: 195, ideal: 215, max: 260)
    }

    private var selectedPaneBinding: Binding<SettingsPane?> {
        Binding(
            get: { SettingsPane(rawValue: selectedTab) ?? .general },
            set: { if let pane = $0 { selectedTab = pane.rawValue } })
    }

    /// 検索語でサイドバーを絞り込んだ結果(空なら全ペイン)
    private var sidebarMatches: [SettingsSearch.Match] {
        SettingsSearch.filter(
            query: searchText,
            entries: SettingsPane.sidebarOrder.map {
                SettingsSearch.Entry(id: $0.rawValue, title: $0.title,
                                     terms: Self.searchTerms(for: $0))
            })
    }

    /// システム設定風の行(角丸カラーアイコン+タイトル。検索中は一致した
    /// 設定名を下に添える)
    private func paneRow(_ pane: SettingsPane, matchedTerms: [String]) -> some View {
        HStack(spacing: 7) {
            Image(systemName: pane.symbolName)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.white)
                .frame(width: 23, height: 23)
                .background(RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(pane.iconColor.gradient))
            VStack(alignment: .leading, spacing: 1) {
                Text(pane.title)
                if !matchedTerms.isEmpty {
                    Text(matchedTerms.prefix(2).joined(separator: ", "))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
        }
        .padding(.vertical, 1)
    }

    private var searchField: some View {
        HStack(spacing: 5) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
            TextField(String(localized: "Search"), text: $searchText)
                .textFieldStyle(.plain)
                .font(.system(size: 13))
            if !searchText.isEmpty {
                Button {
                    searchText = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.borderless)
            }
        }
        .padding(.vertical, 5)
        .padding(.horizontal, 7)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous)
            .fill(.quaternary.opacity(0.6)))
        .padding(.horizontal, 10)
        .padding(.top, 10)
        .padding(.bottom, 6)
    }

    /// ペイン内の設定項目ラベル(検索索引。項目を増やしたらここにも追加)
    static func searchTerms(for pane: SettingsPane) -> [String] {
        switch pane {
        case .general: [
            String(localized: "Open the last book at launch"),
            String(localized: "Window at launch:"),
            String(localized: "Always windowed"),
            String(localized: "Always full screen"),
            String(localized: "Restore last state"),
            String(localized: "Window size when opening books"),
            String(localized: "Save Current Reader Size"),
            String(localized: "Clear Saved Size"),
            String(localized: "Recent books to keep: \(10)"),
            String(localized: "Restore last page:"),
            String(localized: "Always remember the last page"),
            String(localized: "Remember settings per book"),
            String(localized: "Software Update"),
            String(localized: "Automatically check for updates"),
            String(localized: "Download and install updates automatically"),
        ]
        case .books: [
            String(localized: "Sort by:"),
            String(localized: "Read subfolders"),
            String(localized: "At the end of a book:"),
            String(localized: "Passwords"),
            String(localized: "Unlock with saved passwords"),
            String(localized: "Delete All…"),
        ]
        case .epub: [
            String(localized: "Background:"),
            String(localized: "Colors:"),
            String(localized: "Text size:"),
            String(localized: "Pinch to change EPUB text size"),
            String(localized: "Page margins:"),
            String(localized: "Show footnotes in a popover"),
            String(localized: "Hide end-of-body footnote blocks"),
            String(localized: "Line spacing:"),
            String(localized: "Letter spacing:"),
            String(localized: "Paragraph spacing:"),
            String(localized: "Default font (when the book doesn't specify):"),
            String(localized: "Prioritize the default font over the book's font"),
            String(localized: "Hide ruby annotations"),
            String(localized: "Show print page labels alongside page numbers"),
        ]
        case .display: [
            String(localized: "Reading direction:"),
            String(localized: "Show the Cover Page Alone"),
            String(localized: "Spread threshold (width/height):"),
            String(localized: "View mode:"),
            String(localized: "Page turn effect:"),
            String(localized: "Interpolation:"),
            String(localized: "Apply ML processing to:"),
            String(localized: "Halftone display:"),
            String(localized: "Strength:"),
            // 行のラベルに現れない検索語(網点・スクリーントーン・モアレ)を拾う
            String(localized: "Halftone, screentone, descreen, moire"),
            String(localized: "Play animated images (GIF, WebP, etc.)"),
            String(localized: "Background color:"),
            String(localized: "Thumbnails"),
            String(localized: "Thumbnail size:"),
        ]
        case .pageNumber: [
            String(localized: "Show page number"),
            String(localized: "File name display:"),
            String(localized: "Position:"),
            String(localized: "Text color:"),
            String(localized: "Font:"),
            String(localized: "Hide automatically (show on mouse move)"),
        ]
        case .pageBar: [
            String(localized: "Show page bar"),
            String(localized: "Position:"),
            String(localized: "Show a thumbnail while hovering"),
            String(localized: "Background color:"),
            String(localized: "Hide automatically (show on mouse move)"),
        ]
        case .control: [
            String(localized: "Turn pages with a trackpad swipe"),
            String(localized: "Reverse swipe direction"),
            String(localized: "Show gesture direction while dragging"),
            String(localized: "Smart zoom with two-finger double tap"),
            String(localized: "Force click for a quick loupe"),
            String(localized: "Scroll wheel:"),
            String(localized: "Wheel page-turn threshold:"),
            String(localized: "When returning to previous page:"),
            String(localized: "Slideshow interval (seconds):"),
        ]
        case .keyBindings: [
            String(localized: "Turn Pages"),
            String(localized: "Bookmarks"),
            String(localized: "Scrolling"),
            String(localized: "Tools"),
            String(localized: "Add a key…"),
            String(localized: "Per-view-mode overrides (advanced)"),
            String(localized: "Reset base settings…"),
        ]
        case .mouseBindings: [
            String(localized: "Turn Pages"),
            String(localized: "Bookmarks"),
            String(localized: "Scrolling"),
            String(localized: "Tools"),
            String(localized: "Side Button (Back)"),
            String(localized: "Swipe Left"),
            MouseBindingsPane.bookSwipeHelp,
            String(localized: "Per-view-mode overrides (advanced)"),
            String(localized: "Reset base settings…"),
        ]
        case .decoders: [
            String(localized: "Built-in image decoders"),
            "MAG", "MAKI", "Pi", "PIC", "PBM",
        ]
        case .advanced: [
            String(localized: "Adapt to media speed (SSD / HDD / network)"),
            String(localized: "Power saving:"),
            String(localized: "Reduce in Low Power Mode or under thermal pressure (default)"),
            String(localized: "Reduce only in Low Power Mode"),
            String(localized: "Always full speed"),
            // 行のラベルに現れない検索語(バッテリー・温度・CPU)を拾う
            String(localized: "Battery, thermal, CPU"),
            String(localized: "Open ZIP archives faster"),
            String(localized: "Use advanced settings"),
            String(localized: "Memory & Cache"),
            String(localized: "Page cache memory:"),
            String(localized: "Archive spooling:"),
            String(localized: "Prefetch"),
            String(localized: "Max decode size (long edge):"),
            String(localized: "Restore Defaults"),
        ]
        }
    }

    // MARK: - 詳細ペイン

    @ViewBuilder
    private var detailPane: some View {
        switch selectedPane {
        case .general: generalPane
        case .books: booksPane
        case .epub: epubPane
        case .display: displayPane
        case .pageNumber: pageNumberPane
        case .pageBar: pageBarPane
        case .control: controlPane
        case .keyBindings: KeyBindingsPane()
        case .mouseBindings: MouseBindingsPane()
        case .decoders: decodersPane
        case .advanced: advancedPane
        }
    }

    // MARK: - 一般(起動・履歴・記憶)

    private var generalPane: some View {
        Form {
            Section {
                Toggle(String(localized: "Open the last book at launch"), isOn: $openLastFolder)
                Picker(String(localized: "Window at launch:"), selection: $launchWindowMode) {
                    Text(String(localized: "Always windowed")).tag(0)
                    Text(String(localized: "Always full screen")).tag(1)
                    Text(String(localized: "Restore last state")).tag(2)
                }
                Stepper(String(localized: "Recent books to keep: \(openRecentLimit)"),
                        value: $openRecentLimit, in: 0...50)
            }
            Section {
                LabeledContent(String(localized: "Window size when opening books")) {
                    if let size = SettingsStore.bookWindowSize(from: savedBookWindowSize) {
                        Text("\(size.width, specifier: "%.0f") × \(size.height, specifier: "%.0f") pt")
                    } else {
                        Text(String(localized: "Keep current size"))
                    }
                }
                HStack {
                    Button(String(localized: "Save Current Reader Size")) {
                        guard let readerWindow else { return }
                        guard !readerWindow.styleMask.contains(.fullScreen) else {
                            showsWindowSizeHint = true
                            return
                        }
                        savedBookWindowSize = NSStringFromSize(readerWindow.frame.size)
                    }
                    .disabled(readerWindow == nil)
                    Button(String(localized: "Clear Saved Size")) { savedBookWindowSize = nil }
                        .disabled(savedBookWindowSize == nil)
                }
                .buttonStyle(.bordered)
                .alert(String(localized: "Leave full screen to save the reader window size."),
                       isPresented: $showsWindowSizeHint) {}
            }
            Section {
                Picker(String(localized: "Restore last page:"), selection: $goToLastPage) {
                    Text(String(localized: "Ask")).tag(0)
                    Text(String(localized: "Always")).tag(1)
                    Text(String(localized: "Never")).tag(2)
                }
                // 履歴から溢れた本のページも LastPages に残す(仕様書 §7.3)
                Toggle(String(localized: "Always remember the last page"),
                       isOn: $alwaysRememberLastPage)
                Toggle(String(localized: "Remember settings per book"),
                       isOn: $rememberBookSettings)
            }
            UpdateSettingsSection(updater: updater)
        }
        .formStyle(.grouped)
    }

    // MARK: - 本(読み込みと巡回)

    private var booksPane: some View {
        Form {
            Section {
                Picker(String(localized: "Sort by:"), selection: $sortMode) {
                    Text(String(localized: "Name (numeric aware)")).tag(0)
                    Text(String(localized: "Name (simple)")).tag(4)
                    Text(String(localized: "Creation date")).tag(2)
                    Text(String(localized: "Modification date")).tag(3)
                    Text(String(localized: "Shuffle")).tag(1)
                }
                Toggle(String(localized: "Read subfolders"), isOn: $readSubFolder)
            }
            Section {
                Picker(String(localized: "At the end of a book:"), selection: $loopCheck) {
                    Text(String(localized: "Loop")).tag(0)
                    Text(String(localized: "Open the next book (first page)")).tag(1)
                    Text(String(localized: "Open the next book (backward: last page)")).tag(2)
                    Text(String(localized: "Do nothing")).tag(3)
                }
            }
            PasswordVaultSection()
        }
        .formStyle(.grouped)
    }

    // MARK: - 表示

    private var displayPane: some View {
        Form {
            Section {
                Picker(String(localized: "Reading direction:"), selection: $readMode) {
                    Text(String(localized: "Right to Left")).tag(0)
                    Text(String(localized: "Left to Right")).tag(1)
                    Text(String(localized: "Right to Left (single page)")).tag(2)
                    Text(String(localized: "Left to Right (single page)")).tag(3)
                }
                // ComicInfo.xml の読み方向を尊重(既定オフ。本ごとの設定が最優先)
                VStack(alignment: .leading, spacing: 4) {
                    Toggle(String(localized: "Follow the comic’s reading direction (ComicInfo.xml)"),
                           isOn: $respectComicInfoReadingDirection)
                    Text(String(localized:
                        "When a book includes ComicInfo.xml, use its direction unless you’ve set one for that book."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                // ComicInfo.xml の見開き補助(DoublePage/表紙を単ページ扱い。既定オフ)
                VStack(alignment: .leading, spacing: 4) {
                    Toggle(String(localized: "Use the comic’s page layout hints (ComicInfo.xml)"),
                           isOn: $useComicInfoLayoutHints)
                    Text(String(localized:
                        "Keep double-page spreads and cover pages from being paired, when ComicInfo.xml marks them."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                // 表紙(先頭ページ)を単ページで表示(見開きモード時のみ効果)
                VStack(alignment: .leading, spacing: 4) {
                    Toggle(String(localized: "Show the Cover Page Alone"),
                           isOn: $spreadCoverSingle)
                    Text(String(localized:
                        "Takes effect in two-page (spread) modes."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                sliderRow(
                    label: String(localized: "Spread threshold (width/height):"),
                    value: singleSettingBinding, range: 0.4...1.0,
                    display: String(format: "%.2f", Double(singleSetting) / 1000)
                )
                // 表示モード(メニュー ⌘1-4 と同じ設定を共有。仕様書 §3.2)
                Picker(String(localized: "View mode:"), selection: $fitMode) {
                    Text(String(localized: "Fit to Screen")).tag(0)
                    Text(String(localized: "Fit to Screen Width")).tag(1)
                    Text(String(localized: "No Scale")).tag(2)
                    Text(String(localized: "Fit to Screen Width (divide)")).tag(3)
                }
                // ページめくり効果(表示メニューと同じ設定を共有。既定なし)
                Picker(String(localized: "Page turn effect:"),
                       selection: $pageTurnAnimation) {
                    Text(String(localized: "None")).tag(0)
                    Text(String(localized: "Fade")).tag(1)
                    Text(String(localized: "Slide")).tag(2)
                    Text(String(localized: "Zoom Fade")).tag(3)
                    Text(String(localized: "Page Curl")).tag(4)
                }
            }
            Section {
                // 補間=描画品質 5 段階(基礎補間+ML 高画質化の統合。
                // 保存は旧互換の Interpolation と NoiseReductionLevel の組合せ)。
                // ML 段階は初回選択時に「ダウンロードが必要・処理が重い」ことへの
                // 同意をモデル毎に取ってから設定する
                VStack(alignment: .leading, spacing: 4) {
                    Picker(String(localized: "Interpolation:"),
                           selection: renderQualityBinding) {
                        Text(String(localized: "None")).tag(RenderQuality.none.rawValue)
                        Text(String(localized: "Standard"))
                            .tag(RenderQuality.standard.rawValue)
                        Text(String(localized: "High")).tag(RenderQuality.high.rawValue)
                        Text(String(localized: "Very High (ML denoise)"))
                            .tag(RenderQuality.mlDenoise.rawValue)
                        Text(String(localized: "Maximum (×4 ML upscale)"))
                            .tag(RenderQuality.mlSuperRes.rawValue)
                    }
                    .help(interpolationDescription)
                    // 選択中モードの処理内容(ツールチップと同文)
                    Text(interpolationDescription)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if renderQualityValue == RenderQuality.mlSuperRes.rawValue {
                        Text(String(localized:
                            "Very large pages (over 2048 px) and the loupe / View Original fall back to Very High."))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    if renderQualityValue >= RenderQuality.mlDenoise.rawValue {
                        Text(mlStatusDescription)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .onAppear {
                    if noiseReductionLevel == 3, mlModelAccepted {
                        Task { await MLNoiseReducer.shared.ensureModel() }
                    }
                    if noiseReductionLevel == 4, srModelAccepted {
                        Task { await MLSuperResolver.shared.ensureModel() }
                    }
                }
                .alert(String(localized: "Use the “Very High (ML denoise)” level?"),
                       isPresented: $showsMLConsentAlert) {
                    Button(String(localized: "Download and Use")) {
                        mlModelAccepted = true
                        applyRenderQuality(.mlDenoise)
                    }
                    Button(String(localized: "Cancel"), role: .cancel) {}
                } message: {
                    Text(String(localized:
                        "A small model (about 1.2 MB) will be downloaded on first use. This method is much heavier: displaying a page can take a few seconds."))
                }
                .alert(String(localized: "Use the “Maximum (×4 ML upscale)” level?"),
                       isPresented: $showsSRConsentAlert) {
                    Button(String(localized: "Download and Use")) {
                        srModelAccepted = true
                        applyRenderQuality(.mlSuperRes)
                    }
                    Button(String(localized: "Cancel"), role: .cancel) {}
                } message: {
                    Text(String(localized:
                        "A model (about 9 MB) will be downloaded on first use. Each page is upscaled 4× by a neural network — this is the heaviest level: a page can take several seconds, and results are cached on disk."))
                }
                // ML 高画質化(超高・最高)をルーペ・原寸表示にも掛けるか
                Picker(String(localized: "Apply ML processing to:"),
                       selection: $noiseReductionScope) {
                    Text(String(localized: "Main view only")).tag(0)
                    Text(String(localized: "Main view and loupe")).tag(1)
                    Text(String(localized: "Everywhere (incl. View Original)")).tag(2)
                }
                .disabled(Self.isNoiseReductionScopeDisabled(noiseReductionLevel: noiseReductionLevel))
                Toggle(String(localized: "Play animated images (GIF, WebP, etc.)"),
                       isOn: $playAnimatedImages)
                ColorPicker(String(localized: "Background color:"),
                            selection: backgroundColorBinding, supportsOpacity: false)
            }
            halftoneSection
            Section(String(localized: "Thumbnails")) {
                // 行×列の固定指定は廃止(設計書 §2.4): セルサイズだけを持ち、
                // 行列はウインドウサイズから自動算出。開いている一覧へは
                // applySettings 経由で即時反映される
                let sizeRange = Double(ThumbnailZoomSetting.range.lowerBound)
                    ... Double(ThumbnailZoomSetting.range.upperBound)
                LabeledContent(String(localized: "Thumbnail size:")) {
                    Slider(value: $thumbnailCellSize, in: sizeRange) {
                        EmptyView()
                    } minimumValueLabel: {
                        Image(systemName: "square.grid.3x3")
                    } maximumValueLabel: {
                        Image(systemName: "square.grid.2x2")
                    }
                    .frame(minWidth: 220)
                    // 一覧のピンチも同じ値を書くため、表示のたびに読み直す
                    // (設定ウインドウはキャッシュされ、@State は生成時のまま残る)
                    .onAppear {
                        thumbnailCellSize = Double(ThumbnailZoomSetting.read())
                    }
                    .onChange(of: thumbnailCellSize) {
                        ThumbnailZoomSetting.write(CGFloat(thumbnailCellSize))
                    }
                }
                Text(String(localized:
                    "Rows and columns adjust to the window size. Pinch on the thumbnail view to zoom."))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }

    /// 網かけの表示(設計書 §2.4・§5)。表示メニュー「網かけの表示」と同じ defaults を共有し、表示の切り替えは
    /// applySettings が受け持つ(§7.5)。未知の保存値は既定として示し、選び直すまで書き戻さない
    private var halftoneSection: some View {
        Section {
            Picker(String(localized: "Halftone display:"), selection: halftoneModeBinding) {
                Text(String(localized: "As scanned")).tag(0)
                Text(String(localized: "Like the printed book")).tag(1)
            }
            VStack(alignment: .leading, spacing: 4) {
                // 強さは切っている間は無効(選んだ値は残す)
                Picker(String(localized: "Strength:"), selection: halftoneStrengthBinding) {
                    Text(String(localized: "Subtle")).tag(PrintAppearanceLevel.low.rawValue)
                    Text(String(localized: "Standard")).tag(PrintAppearanceLevel.standard.rawValue)
                    Text(String(localized: "Strong")).tag(PrintAppearanceLevel.strong.rawValue)
                }
                .disabled(halftoneModeBinding.wrappedValue != 1)
                Text(String(localized:
                    "Fine screen dots that paper would not show are blended into smooth tone. Coarse screens, lines and text are kept. Color pages are not changed."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if let caption = Self.halftoneCPUOnlyCaption(engine: halftoneEngineStatus) {
                    Text(caption)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .onAppear { halftoneEngineStatus = PrintAppearanceService.shared.stats().engine }
        .onChange(of: halftoneDisplayMode) {
            halftoneEngineStatus = PrintAppearanceService.shared.stats().engine
        }
    }

    /// 1 のときだけ「本の見え方に近づける」(SettingsStore.halftoneDisplayEnabled と同じ読み方)
    private var halftoneModeBinding: Binding<Int> {
        Binding(get: { halftoneDisplayMode == 1 ? 1 : 0 },
                set: { halftoneDisplayMode = $0 })
    }

    /// 未知の値は 標準 として示す(SettingsStore.halftoneDisplayStrength と同じ読み方)
    private var halftoneStrengthBinding: Binding<Int> {
        Binding(get: { PrintAppearanceLevel(rawValue: halftoneDisplayStrength)?.rawValue
                           ?? PrintAppearanceLevel.standard.rawValue },
                set: { halftoneDisplayStrength = $0 })
    }

    /// エンジンが CPU だけで動いているときの注記(GPU を用意できない・GPU の失敗が続いた)。
    /// エンジンの状態を読むだけで作らない。まだ作っていなければ注記しない
    static func halftoneCPUOnlyCaption(engine: PrintAppearanceEngineStatus?) -> String? {
        guard case .cpuOnly(let reason)? = engine?.path, reason != .requested else { return nil }
        return String(localized:
            "This Mac processes halftones on the CPU only because the GPU can’t be used. Pages may take longer to appear.")
    }

    // MARK: - ページ番号

    private var pageNumberPane: some View {
        Form {
            Section {
                Toggle(String(localized: "Show page number"), isOn: $showNumber)
                // サムネイル一覧のフッターと原寸表示のタイトルにも効く
                Picker(String(localized: "File name display:"),
                       selection: $showRelativePaths) {
                    Text(String(localized: "File name only")).tag(false)
                    Text(String(localized: "Relative path in book")).tag(true)
                }
                positionPicker(selection: $pageNumPosition)
                Toggle(String(localized: "Hide automatically (show on mouse move)"),
                       isOn: $pageNumAutoHide)
            }
            Section {
                ColorPicker(String(localized: "Text color:"),
                            selection: colorBinding(\.pageNumTextColor),
                            supportsOpacity: true)
                ColorPicker(String(localized: "Background color:"),
                            selection: colorBinding(\.pageNumBackgroundColor),
                            supportsOpacity: true)
                ColorPicker(String(localized: "Border color:"),
                            selection: colorBinding(\.pageNumBorderColor),
                            supportsOpacity: true)
                Picker(String(localized: "Font:"), selection: $pageNumFontFamily) {
                    Text(String(localized: "System font")).tag("")
                    ForEach(Self.availableFontFamilies, id: \.self) {
                        Text(verbatim: $0).tag($0)
                    }
                }
                Stepper(String(localized: "Font size: \(Int(pageNumFontSize))"),
                        value: $pageNumFontSize, in: 8...32)
            }
        }
        .formStyle(.grouped)
    }

    // MARK: - ページバー

    private var pageBarPane: some View {
        Form {
            Section {
                Toggle(String(localized: "Show page bar"), isOn: $showPageBar)
                positionPicker(selection: $pageBarPosition)
                pageBarSizeSteppers
                Toggle(String(localized: "Show a thumbnail while hovering"),
                       isOn: $pageBarShowsThumbnail)
                    .onAppear {
                        pageBarShowsThumbnail = SettingsStore.shared.pageBarShowThumbnail
                    }
                    .onChange(of: pageBarShowsThumbnail) {
                        SettingsStore.shared.pageBarShowThumbnail = pageBarShowsThumbnail
                    }
                Toggle(String(localized: "Hide automatically (show on mouse move)"),
                       isOn: $pageBarAutoHide)
            }
            Section {
                ColorPicker(String(localized: "Background color:"),
                            selection: colorBinding(\.pageBarBackgroundColor),
                            supportsOpacity: true)
                ColorPicker(String(localized: "Border color:"),
                            selection: colorBinding(\.pageBarBorderColor),
                            supportsOpacity: true)
                ColorPicker(String(localized: "Read color:"),
                            selection: colorBinding(\.pageBarReadColor),
                            supportsOpacity: true)
            }
        }
        .formStyle(.grouped)
    }

    // MARK: - 操作

    private var controlPane: some View {
        Form {
            Section {
                Toggle(String(localized: "Turn pages with a trackpad swipe"),
                       isOn: $swipeToTurnPage)
                Toggle(String(localized: "Reverse swipe direction"),
                       isOn: $flipSwipeDirection)
                    .disabled(!swipeToTurnPage)
                Toggle(String(localized: "Show gesture direction while dragging"),
                       isOn: $gestureHUDEnabled)
                Toggle(String(localized: "Smart zoom with two-finger double tap"),
                       isOn: $smartZoomEnabled)
                Toggle(String(localized: "Force click for a quick loupe"),
                       isOn: $forceClickLoupe)
                Picker(String(localized: "Scroll wheel:"), selection: $canScrollMode) {
                    Text(String(localized: "Scroll only")).tag(0)
                    Text(String(localized: "Scroll, then move within page")).tag(1)
                    Text(String(localized: "Scroll, then turn page")).tag(2)
                    Text(String(localized: "Always turn page")).tag(3)
                }
                sliderRow(
                    label: String(localized: "Wheel page-turn threshold:"),
                    value: $wheelSensitivity, range: 0...2.0,
                    display: wheelSensitivity == 0
                        ? String(localized: "Disabled")
                        : String(format: "%.1f", wheelSensitivity)
                )
            }
            Section {
                Picker(String(localized: "When returning to previous page:"),
                       selection: $prevPageMode) {
                    Text(String(localized: "Show from top")).tag(0)
                    Text(String(localized: "Show from bottom")).tag(1)
                }
                sliderRow(
                    label: String(localized: "Slideshow interval (seconds):"),
                    value: $slideshowDelay, range: 0...30,
                    display: String(format: "%.1f", slideshowDelay)
                )
            }
        }
        .formStyle(.grouped)
    }

    // MARK: - EPUB

    /// リフロー EPUB の版面設定(設計書 §2.4 EPUB 対応)。変更は即時反映され、
    /// 読書位置(進行率)を保ったまま再ページ割りされる。既定フォントは
    /// 通常は本が font-family を指定しないときだけ効き、優先トグル ON では
    /// 本の指定を上書きする(cooViewer-oxr.33)
    private var epubPane: some View {
        Form {
            Section {
                Picker(String(localized: "Background:"), selection: $epubTheme) {
                    Text(String(localized: "Follow system")).tag(0)
                    Text(String(localized: "Light")).tag(1)
                    Text(String(localized: "Dark")).tag(2)
                }
                Picker(String(localized: "Colors:"),
                       selection: $epubForceReadableColors) {
                    Text(String(localized: "Prioritize readability")).tag(true)
                    Text(String(localized: "Respect the book")).tag(false)
                }
                Text(String(localized:
                    "\"Prioritize readability\" overrides the book's own text colors so pages stay legible against the background (e.g. books that hard-code black text in dark mode). \"Respect the book\" keeps the book's colors."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Section {
                sliderRow(
                    label: String(localized: "Text size:"),
                    value: $epubFontScale, range: 0.5...3.0,
                    display: String(format: "%d%%",
                                    Int((epubFontScale * 100).rounded()))
                )
                Toggle(String(localized: "Pinch to change EPUB text size"),
                       isOn: $epubPinchFontScale)
                Picker(String(localized: "Page margins:"),
                       selection: $epubPageMargins) {
                    Text(String(localized: "Narrow")).tag(0)
                    Text(String(localized: "Standard")).tag(1)
                    Text(String(localized: "Wide")).tag(2)
                }
            }
            Section {
                // 脚注表示はページ割りを変えるため明示する(cooViewer-oxr.32、
                // 設計書 §2.4)
                Toggle(String(localized: "Show footnotes in a popover"),
                       isOn: $epubFootnotePopover)
                Toggle(String(localized: "Hide end-of-body footnote blocks"),
                       isOn: $epubHidesFootnoteAsides)
                Text(String(localized:
                    "Hiding end-of-body footnote blocks reflows the pages and remeasures page numbers."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Section {
                // 組版設定はすべて再ページ割り対象(cooViewer-oxr.33、設計書 §2.4)
                Picker(String(localized: "Line spacing:"),
                       selection: $epubLineHeightScale) {
                    Text(String(localized: "Keep book setting")).tag(0.0)
                    Text(verbatim: "1.2").tag(1.2)
                    Text(verbatim: "1.5").tag(1.5)
                    Text(verbatim: "1.8").tag(1.8)
                    Text(verbatim: "2.0").tag(2.0)
                }
                Picker(String(localized: "Letter spacing:"),
                       selection: $epubLetterSpacing) {
                    Text(String(localized: "Keep book setting")).tag(0)
                    Text(String(localized: "Slight")).tag(1)
                    Text(String(localized: "Wider")).tag(2)
                }
                Picker(String(localized: "Paragraph spacing:"),
                       selection: $epubParagraphSpacing) {
                    Text(String(localized: "Keep book setting")).tag(0)
                    Text(String(localized: "Slight")).tag(1)
                    Text(String(localized: "Wider")).tag(2)
                }
                Picker(String(localized: "Default font (when the book doesn't specify):"),
                       selection: $epubDefaultFont) {
                    Text(String(localized: "System default")).tag("")
                    Text(verbatim: "ヒラギノ明朝 ProN").tag("Hiragino Mincho ProN")
                    Text(verbatim: "ヒラギノ角ゴシック").tag("Hiragino Sans")
                    Text(verbatim: "游明朝").tag("YuMincho")
                    Text(verbatim: "游ゴシック体").tag("YuGothic")
                }
                Toggle(String(localized: "Prioritize the default font over the book's font"),
                       isOn: $epubForceFont)
                Toggle(String(localized: "Hide ruby annotations"),
                       isOn: $epubHidesRuby)
                Text(String(localized:
                    "By default, the chosen font applies only when the book doesn't specify one. The override prioritizes it over the book. Typography changes reflow pages and remeasure page numbers while keeping your reading position."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Section {
                // 印刷版ページのノンブル併記(cooViewer-oxr.38、設計書 §2.4)
                Toggle(String(localized: "Show print page labels alongside page numbers"),
                       isOn: $epubShowsPrintPage)
            }
        }
        .formStyle(.grouped)
    }

    // MARK: - デコーダ

    /// 独自デコーダの形式トグル(高度な設定のマスタースイッチとは独立。
    /// 判定は先頭マジックなので OFF にした形式は壊れページ表示になるだけ)
    private var decodersPane: some View {
        Form {
            Section(String(localized: "Built-in image decoders")) {
                Toggle(isOn: $retroDecodeMAG) { Text(verbatim: "MAG (.mag / .max)") }
                Toggle(isOn: $retroDecodeMAKI) { Text(verbatim: "MAKI (.mki)") }
                Toggle(isOn: $retroDecodePi) { Text(verbatim: "Pi (.pi)") }
                Toggle(isOn: $retroDecodePIC) { Text(verbatim: "PIC (.pic)") }
                Toggle(isOn: $retroDecodePNM) { Text(verbatim: "PBM P4 (.pbm / .pnm)") }
                Text(String(localized:
                    "Formats decoded by cooViewer itself rather than macOS. Changes apply when the next book is opened."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }

    // MARK: - 高度

    /// 挙動チューニング(設計書 キャッシュ・先読み節)。マスタースイッチが
    /// OFF の間、SettingsStore 側は保存値を無視して既定値で動作する
    private var advancedPane: some View {
        Form {
            Section {
                Toggle(String(localized: "Adapt to media speed (SSD / HDD / network)"),
                       isOn: $adaptiveMediaTuning)
                Text(String(localized:
                    "Detects where the book is stored and tunes reading, prefetch, and archive spooling. Explicit values below always take precedence. Takes effect when the next book is opened."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            // 省エネの方針(設計書 §5)。マスタースイッチの外に置く: 既定は従来どおりで、
            // 自動調整と同じく常に有効な単独の設定
            Section {
                Picker(String(localized: "Power saving:"), selection: $powerPolicy) {
                    Text(String(localized: "Reduce in Low Power Mode or under thermal pressure (default)"))
                        .tag(PowerPolicy.lowPowerModeOrThermal)
                    Text(String(localized: "Reduce only in Low Power Mode"))
                        .tag(PowerPolicy.lowPowerModeOnly)
                    Text(String(localized: "Always full speed"))
                        .tag(PowerPolicy.alwaysFullSpeed)
                }
                .onChange(of: powerPolicy) { _, newValue in
                    SettingsStore.shared.powerPolicy = newValue
                }
                Text(String(localized:
                    "Halves prefetch depth, parallel decoding, and ML pre-resampling to save battery and reduce heat. Memory pressure limits always apply. Prefetch changes immediately; archives that are already open follow from the next time they are opened."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Section {
                Toggle(String(localized: "Open ZIP archives faster"),
                       isOn: $zipLazyLocalHeaders)
                    .onChange(of: zipLazyLocalHeaders) { _, newValue in
                        SettingsStore.shared.zipLazyLocalHeaders = newValue
                    }
                Text(String(localized:
                    "Opens ZIP archives faster, especially over a network. In some non-conforming archives, displayed names may differ. Takes effect when the next archive is opened."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Section {
                Toggle(String(localized: "Use advanced settings"), isOn: $advancedEnabled)
                Text(String(localized: "When off, the recommended defaults are used."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Section(String(localized: "Memory & Cache")) {
                VStack(alignment: .leading, spacing: 4) {
                    let displayedMemoryPercent = advancedEnabled
                        ? advMemoryPercent : ReadingResourceDefaults.memoryPercent
                    Stepper(value: $advMemoryPercent, in: 5...50, step: 5) {
                        Text(String(localized: "Page cache memory:")
                             + " \(displayedMemoryPercent)% (\(advancedMemoryDisplay))")
                    }
                    Text(String(localized:
                        "While advanced settings are off: 15% of physical memory (up to 16 GB)."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Picker(String(localized: "Archive spooling:"), selection: $advSpoolPolicy) {
                    Text(String(localized: "Automatic (by media speed)")).tag(0)
                    // "Always"/"Never" は別文脈の既存訳と衝突するため独立キー
                    Text(String(localized: "spool.policy.always",
                                defaultValue: "Always")).tag(1)
                    Text(String(localized: "spool.policy.never",
                                defaultValue: "Never")).tag(2)
                }
                Stepper(String(localized: "Archive spool limit: \(advSpoolLimitGB) GB"),
                        value: $advSpoolLimitGB, in: 1...64)
                    .disabled(advSpoolPolicy == 2)
                Stepper(String(localized: "Keep thumbnails for: \(advThumbnailDays) days"),
                        value: $advThumbnailDays, in: 1...365)
            }
            .disabled(!advancedEnabled)
            Section(String(localized: "Prefetch")) {
                Stepper(String(localized: "Prefetch ahead: \(advPrefetchAhead) pages"),
                        value: $advPrefetchAhead, in: 2...64)
                Stepper(String(localized: "Prefetch behind: \(advPrefetchBehind) pages"),
                        value: $advPrefetchBehind, in: 0...16)
                Stepper(String(localized:
                    "Prepare the next book in the last \(advPrepareNextBook) pages (0: off)"),
                        value: $advPrepareNextBook, in: 0...20)
                if !advancedEnabled {
                    Text(String(localized:
                        "While advanced settings are off, prefetch depth is set automatically from memory size, window size, and media speed (minimums: SSD 12, HDD 16, network 20 pages)."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .disabled(!advancedEnabled)
            Section {
                Picker(String(localized: "Max decode size (long edge):"),
                       selection: $advDisplayPixelCap) {
                    ForEach([2048, 4096, 6144, 8192], id: \.self) { size in
                        Text(verbatim: "\(size) px").tag(size)
                    }
                }
            }
            .disabled(!advancedEnabled)
            Section {
                LabeledContent {
                    Button(String(localized: "Restore Defaults")) {
                        restoreAdvancedDefaults()
                    }
                    .disabled(!advancedEnabled)
                } label: {
                    Text(String(localized:
                        "Cache and spool sizes apply when the next book is opened."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
    }

    /// 現在のパーセント指定が実メモリで何バイトになるかの表示。
    /// 高度設定オフのときは実際の上限(16GB)を反映する — 説明文の
    /// 「上限 16 GB」および pageCacheByteLimit のオフ分岐と一致させる
    /// (高度設定オンでは上限を掛けないので生の値。SettingsStore.pageCacheByteLimit)
    private var advancedMemoryDisplay: String {
        let percent = advancedEnabled ? advMemoryPercent : ReadingResourceDefaults.memoryPercent
        var bytes = Int64(clamping: ProcessInfo.processInfo.physicalMemory)
            / 100 * Int64(percent)
        if !advancedEnabled {
            bytes = min(16 * 1024 * 1024 * 1024, bytes)
        }
        return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .memory)
    }

    private func restoreAdvancedDefaults() {
        advMemoryPercent = ReadingResourceDefaults.memoryPercent
        advPrefetchAhead = ReadingResourceDefaults.prefetchAhead
        advPrefetchBehind = ReadingResourceDefaults.prefetchBehind
        advDisplayPixelCap = ReadingResourceDefaults.displayPixelCap
        advSpoolLimitGB = ReadingResourceDefaults.spoolLimitGB
        advSpoolPolicy = 0
        advPrepareNextBook = ReadingResourceDefaults.prepareNextBookPages
        advThumbnailDays = ReadingResourceDefaults.thumbnailCacheDays
    }

    // MARK: - 部品

    /// ラベル+スライダー+現在値の 1 行(値は幅固定でガタつかないように)
    private func sliderRow(
        label: String, value: Binding<Double>,
        range: ClosedRange<Double>, display: String
    ) -> some View {
        LabeledContent(label) {
            HStack(spacing: 10) {
                Slider(value: value, in: range)
                    .frame(width: 180)
                Text(display)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .frame(minWidth: 44, alignment: .trailing)
            }
        }
    }

    /// 「ML 処理の適用範囲」(NoiseReductionScope)を選べないのは ML 段階が無い(0)ときだけ。
    /// 2.0b16 以前の CI 弱・中(1・2)は補間ピッカー上は基礎補間に見えるが、パイプラインでは
    /// 従来どおり効き、適用範囲もルーペ・原寸表示で効くため選べるままにする
    /// (設計書 §2.4 補間=描画品質 5 段階)
    static func isNoiseReductionScopeDisabled(noiseReductionLevel: Int) -> Bool {
        noiseReductionLevel == 0
    }

    /// 現在の描画品質(2 キーの組合せから導出。SettingsStore.renderQuality と同じ規則)
    private var renderQualityValue: Int {
        if noiseReductionLevel == 4 { return RenderQuality.mlSuperRes.rawValue }
        if noiseReductionLevel == 3 { return RenderQuality.mlDenoise.rawValue }
        switch interpolation {
        case 1: return RenderQuality.none.rawValue
        case 3: return RenderQuality.high.rawValue
        default: return RenderQuality.standard.rawValue  // 既定・旧「低」
        }
    }

    /// 描画品質を 2 キーへ分解して保存し、必要なら ML モデルの導入を始める
    private func applyRenderQuality(_ quality: RenderQuality) {
        interpolation = quality.interpolationRawValue
        noiseReductionLevel = quality.noiseReductionRawValue
        if quality == .mlDenoise {
            Task { await MLNoiseReducer.shared.ensureModel() }
        } else if quality == .mlSuperRes {
            Task { await MLSuperResolver.shared.ensureModel() }
        }
    }

    /// 補間ピッカーのバインディング。ML 段階は未同意なら値を変えずに
    /// 確認を出す(OK のときだけ applyRenderQuality)
    private var renderQualityBinding: Binding<Int> {
        Binding(
            get: { renderQualityValue },
            set: { newValue in
                guard let quality = RenderQuality(rawValue: newValue) else { return }
                if quality == .mlDenoise, !mlModelAccepted {
                    showsMLConsentAlert = true
                    return
                }
                if quality == .mlSuperRes, !srModelAccepted {
                    showsSRConsentAlert = true
                    return
                }
                applyRenderQuality(quality)
            })
    }

    /// 補間(描画品質)モードごとの処理内容(設計書 §5 描画品質)
    private var interpolationDescription: String {
        switch RenderQuality(rawValue: renderQualityValue) ?? .standard {
        case .none: String(localized: "None: pixels are scaled as-is (for pixel art).")
        case .standard: String(localized:
            "Standard: high-quality downscaling that reduces moiré on screentones.")
        case .high: String(localized:
            "High: high-quality downscaling plus MetalFX upscaling for enlargement.")
        case .mlDenoise: String(localized:
            "Very High: High plus ML denoising (waifu2x) applied to every page.")
        case .mlSuperRes: String(localized:
            "Maximum: High plus ×4 ML upscaling (Real-ESRGAN) applied to every page.")
        }
    }

    /// 4 隅の位置選択(仕様書 §6.1: 0=左上/1=右上/2=左下/3=右下)
    private func positionPicker(selection: Binding<Int>) -> some View {
        Picker(String(localized: "Position:"), selection: selection) {
            Text(String(localized: "Top left")).tag(0)
            Text(String(localized: "Top right")).tag(1)
            Text(String(localized: "Bottom left")).tag(2)
            Text(String(localized: "Bottom right")).tag(3)
        }
    }

    private var pageBarSizeSteppers: some View {
        Group {
            Stepper(String(localized: "Width: \(Int(pageBarWidth))"),
                    value: $pageBarWidth, in: 50...1000, step: 25)
                .onChange(of: pageBarWidth) { savePageBarSize() }
            Stepper(String(localized: "Height: \(Int(pageBarHeight))"),
                    value: $pageBarHeight, in: 6...40)
                .onChange(of: pageBarHeight) { savePageBarSize() }
        }
        .onAppear {
            let size = SettingsStore.shared.pageBarSize
            pageBarWidth = Double(size.width)
            pageBarHeight = Double(size.height)
        }
    }

    private func savePageBarSize() {
        SettingsStore.shared.pageBarSize = CGSize(
            width: pageBarWidth, height: pageBarHeight)
    }

    private func colorBinding(
        _ keyPath: ReferenceWritableKeyPath<SettingsStore, NSColor>) -> Binding<Color> {
        Binding(
            get: { Color(nsColor: SettingsStore.shared[keyPath: keyPath]) },
            set: { SettingsStore.shared[keyPath: keyPath] = NSColor($0) }
        )
    }

    private var backgroundColorBinding: Binding<Color> {
        Binding(
            get: { Color(nsColor: SettingsStore.shared.viewBackgroundColor) },
            set: { SettingsStore.shared.viewBackgroundColor = NSColor($0) }
        )
    }

    private var singleSettingBinding: Binding<Double> {
        Binding(
            get: { Double(singleSetting) / 1000 },
            set: { singleSetting = Int($0 * 1000) }
        )
    }
}
