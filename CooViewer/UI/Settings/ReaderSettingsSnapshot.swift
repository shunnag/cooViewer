import AppKit
import PrintAppearanceKit

/// `ReaderWindowController.applySettings` が最初に一度だけ読む設定の控え(設計書 §7.5)。
///
/// UserDefaults の変更通知は変わったキーを持たず、ウインドウ枠の自動保存のような無関係な書込でも届く。
/// 前回適用した控えと等しければ何もせず、違えば変わった種類だけを適用する(cooViewer-oxr.83、cooViewer-b4xr)。
///
/// 適用の処理は設定をこの型(またはその一部)からだけ受け取る。引数を `settings` と名付けて同名の
/// SettingsStore を隠すので、控えに無い設定を使うとコンパイルできない。比較から漏れて、変えても
/// 反映されない設定が黙って生まれるのを防ぐ。項目の名前は SettingsStore に揃える
struct ReaderSettingsSnapshot: Equatable {
    let bindings: BindingConfiguration.StoredArrays
    let epub: EPUBSettingsFingerprint
    let loupeRate: Double
    let viewBackgroundColor: NSColor
    let thumbnailCellSize: CGFloat
    let indicatorStyle: IndicatorStyle
    let indicatorLayout: IndicatorLayout
    let indicatorVisibility: IndicatorVisibility
    let display: Display
    let spool: Spool

    /// ページ番号とページバーの書体と色(仕様書 §3.4, §6.1)
    struct IndicatorStyle: Equatable {
        let pageNumFont: NSFont
        let pageNumTextColor: NSColor
        let pageNumBackgroundColor: NSColor
        let pageNumBorderColor: NSColor
        let pageBarBackgroundColor: NSColor
        let pageBarBorderColor: NSColor
        let pageBarReadColor: NSColor
    }

    /// ページ番号とページバーの位置と寸法。showPageBar は「バーとの間隔制約を張るか」を変えるため含める
    struct IndicatorLayout: Equatable {
        let pageNumPosition: Int
        let pageBarPosition: Int
        let pageBarSize: CGSize
        let showPageBar: Bool
    }

    struct IndicatorVisibility: Equatable {
        let showNumber: Bool
        let showPageBar: Bool
        let pageNumAutoHide: Bool
        let pageBarAutoHide: Bool
    }

    /// 見開きの表示と先読み。先読みの深さと表示キャップは、高度設定のほかに描画品質・表示モード・組み方・
    /// 網点処理からも決まるので、一つの種類にまとめる(設計書 §5)
    struct Display: Equatable {
        let interpolation: ImageInterpolation
        let noiseReductionLevel: NoiseReductionLevel
        let printAppearanceRequest: PrintAppearanceLevel?
        let fitMode: ReaderFitMode
        let singleSetting: Int
        let spreadCoverSingle: Bool
        let playAnimatedImages: Bool
        let advancedSettingsEnabled: Bool
        let prefetchAheadCount: Int
        let prefetchBehindCount: Int
        let displayPixelCap: Int
    }

    /// 書庫の一時展開と、置き場所の速度による自動調整
    struct Spool: Equatable {
        let archiveSpoolSizeLimit: Int64
        let spoolOverride: Bool?
        let adaptiveMediaTuning: Bool
    }
}

@MainActor
extension ReaderSettingsSnapshot {
    /// 割当だけは SettingsStore が持たないので、BindingConfiguration.load と同じ標準の defaults から読む
    init(_ settings: SettingsStore) {
        self.init(
            bindings: BindingConfiguration.StoredArrays(from: .standard),
            epub: EPUBSettingsFingerprint(settings),
            loupeRate: settings.loupeRate,
            viewBackgroundColor: settings.viewBackgroundColor,
            thumbnailCellSize: settings.thumbnailCellSize,
            indicatorStyle: IndicatorStyle(settings),
            indicatorLayout: IndicatorLayout(settings),
            indicatorVisibility: IndicatorVisibility(settings),
            display: Display(settings),
            spool: Spool(settings))
    }
}

@MainActor
extension ReaderSettingsSnapshot.IndicatorStyle {
    init(_ settings: SettingsStore) {
        self.init(
            pageNumFont: settings.pageNumFont,
            pageNumTextColor: settings.pageNumTextColor,
            pageNumBackgroundColor: settings.pageNumBackgroundColor,
            pageNumBorderColor: settings.pageNumBorderColor,
            pageBarBackgroundColor: settings.pageBarBackgroundColor,
            pageBarBorderColor: settings.pageBarBorderColor,
            pageBarReadColor: settings.pageBarReadColor)
    }
}

@MainActor
extension ReaderSettingsSnapshot.IndicatorLayout {
    init(_ settings: SettingsStore) {
        self.init(
            pageNumPosition: settings.pageNumPosition,
            pageBarPosition: settings.pageBarPosition,
            pageBarSize: settings.pageBarSize,
            showPageBar: settings.showPageBar)
    }
}

@MainActor
extension ReaderSettingsSnapshot.IndicatorVisibility {
    init(_ settings: SettingsStore) {
        self.init(
            showNumber: settings.showNumber,
            showPageBar: settings.showPageBar,
            pageNumAutoHide: settings.pageNumAutoHide,
            pageBarAutoHide: settings.pageBarAutoHide)
    }
}

@MainActor
extension ReaderSettingsSnapshot.Display {
    init(_ settings: SettingsStore) {
        self.init(
            interpolation: settings.interpolation,
            noiseReductionLevel: settings.noiseReductionLevel,
            printAppearanceRequest: settings.printAppearanceRequest,
            fitMode: settings.fitMode,
            singleSetting: settings.singleSetting,
            spreadCoverSingle: settings.spreadCoverSingle,
            playAnimatedImages: settings.playAnimatedImages,
            advancedSettingsEnabled: settings.advancedSettingsEnabled,
            prefetchAheadCount: settings.prefetchAheadCount,
            prefetchBehindCount: settings.prefetchBehindCount,
            displayPixelCap: settings.displayPixelCap)
    }
}

@MainActor
extension ReaderSettingsSnapshot.Spool {
    init(_ settings: SettingsStore) {
        self.init(
            archiveSpoolSizeLimit: settings.archiveSpoolSizeLimit,
            spoolOverride: settings.archiveSpoolPolicy.override,
            adaptiveMediaTuning: settings.adaptiveMediaTuning)
    }
}
