import XCTest
@testable import cooViewer

/// 動作検証用の隠し引数の読み取り(開発ガイド §2)。実行(VerificationRunner)はアプリの窓を撮るので
/// ここでは扱わず、順序と値の消費、撮影の遅延だけを固定する
final class VerificationCommandLineTests: XCTestCase {
    private func parse(_ arguments: String...) -> VerificationCommandLine {
        VerificationCommandLine(["cooViewer"] + arguments)
    }

    func testValueIsTheArgumentAfterTheFirstOccurrence() {
        let line = parse("--open", "a.cbz", "--snapshot", "out.png", "--open", "b.cbz")
        XCTAssertEqual(line.value(after: "--open"), "a.cbz")
        XCTAssertEqual(line.value(after: "--snapshot"), "out.png")
        XCTAssertNil(line.value(after: "--zoom"))
    }

    /// 値が無くてもフラグとしては効く(更新確認の抑止などは有無だけで決まる)
    func testTrailingFlagIsPresentWithoutValue() {
        let line = parse("--snapshot")
        XCTAssertTrue(line.contains("--snapshot"))
        XCTAssertNil(line.value(after: "--snapshot"))
        XCTAssertTrue(line.isSnapshotRun)
    }

    func testSnapshotRunIncludesStatisticsOnly() {
        XCTAssertTrue(parse("--dump-print-appearance-stats", "stats.json").isSnapshotRun)
        XCTAssertFalse(parse("--open", "a.cbz", "--snapshot-settings", "out.png").isSnapshotRun)
        XCTAssertFalse(parse().isSnapshotRun)
    }

    /// 前回の本を開かないのは、固定の画面が隠れてしまう 4 つだけ
    func testFixedOpenStates() {
        for flag in ["--show-open-failure", "--show-partial-open",
                     "--show-open-failure-volume", "--show-opening-retry"] {
            XCTAssertTrue(parse(flag).showsFixedOpenState, flag)
        }
        for flag in ["--show-opening-progress", "--show-activity", "--show-file-info"] {
            XCTAssertFalse(parse(flag).showsFixedOpenState, flag)
        }
    }

    func testNavigationStepsKeepCommandLineOrderAndRepeats() {
        let line = parse("--then-goto-percent", "100", "--then-next-page", "--open", "a.epub",
                         "--then-next-page", "--then-previous-book", "--then-next-book",
                         "--then-search", "猫", "--then-next-hit", "--then-previous-hit")
        XCTAssertEqual(line.navigationSteps, [
            .goToPercent(100), .nextPage, .nextPage,
            .openAdjacentBook(forward: false), .openAdjacentBook(forward: true),
            .search("猫"), .nextHit, .previousHit,
        ])
        XCTAssertTrue(line.dumpsSearchLanding)
    }

    func testEveryNavigationFlagMapsToItsStep() {
        let cases: [([String], VerificationCommandLine.NavigationStep)] = [
            (["--then-toggle-slideshow"], .toggleSlideshow),
            (["--then-show-thumbnails"], .toggleThumbnails),
            (["--then-rapid-thumbnails", "5"], .rapidThumbnails(count: 5)),
            (["--then-side-click", "3"], .sideClick(button: 3, dx: 0)),
            (["--then-side-click", "4", "12.5"], .sideClick(button: 4, dx: 12.5)),
            (["--then-play-narration"], .toggleNarration),
            (["--then-show-bubble", "0.5"], .showPageBarBubble(fraction: 0.5)),
            (["--then-goto-page", "7"], .goToPage(7)),
            (["--then-toggle-loupe"], .toggleLoupe),
            (["--then-toggle-halftone"], .toggleHalftone),
            (["--then-toggle-bookmark"], .toggleBookmark),
            (["--then-next-bookmark"], .goToBookmark(next: true)),
            (["--then-previous-bookmark"], .goToBookmark(next: false)),
        ]
        for (arguments, step) in cases {
            XCTAssertEqual(VerificationCommandLine(arguments).navigationSteps, [step], "\(arguments)")
        }
    }

    /// 値として読めない引数は消費しない。後ろに続くフラグはそのまま効く
    func testUnreadableValueDropsOnlyItsStep() {
        XCTAssertEqual(parse("--then-goto-page", "--then-next-page").navigationSteps, [.nextPage])
        XCTAssertEqual(parse("--then-side-click", "3", "--then-next-page").navigationSteps,
                       [.sideClick(button: 3, dx: 0), .nextPage])
        XCTAssertEqual(parse("--then-goto-percent").navigationSteps, [])
    }

    /// 検索語は何でも受け取るので、フラグの形の語も検索語になる
    func testSearchTakesAnyFollowingArgument() {
        let line = parse("--then-search", "--then-next-page")
        XCTAssertEqual(line.navigationSteps, [.search("--then-next-page")])
        XCTAssertFalse(line.dumpsSearchLanding)
    }

    /// 連打は 1 回 70ms と整定の 2 秒ぶん撮影を遅らせる。0 回でも 2 秒延びる(開発ガイド §2)
    func testRapidThumbnailsDelayTheSnapshot() {
        XCTAssertEqual(parse("--then-next-page").rapidThumbnailWait, 0)
        XCTAssertEqual(parse("--then-rapid-thumbnails", "0").rapidThumbnailWait, 2)
        XCTAssertEqual(parse("--then-rapid-thumbnails", "10", "--then-rapid-thumbnails", "5")
            .rapidThumbnailWait, 5.05, accuracy: 1e-9)
        XCTAssertEqual(parse("--then-rapid-thumbnails", "x").rapidThumbnailWait, 0)
    }
}
