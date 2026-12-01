# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## What this is

cooViewer is a macOS comic/image viewer. The active codebase is a **full Swift 6 rewrite**
(macOS 26+, Apple Silicon only) of the original Objective-C app. The legacy sources are
archived under `legacy/` (not built). Most comments and docs are in Japanese.

Two documents drive all work here — consult them before changing behavior:

- `Documentation/legacy-app-analysis.md` — exhaustive behavior spec of the legacy app
  (referenced from code comments as 仕様書 §n). When implementing or fixing a feature,
  match this spec unless `architecture.md` §2.2-2.4 lists it as dropped/changed.
- `Documentation/architecture.md` — rewrite design decisions, feature keep/drop/change
  triage, module layout, milestones, and cross-cutting rules (§7 設計指針).

`Documentation/development-guide.md` is the human-oriented how-to (build,
snapshot-CLI verification catalog, release steps, pitfalls) — keep it in sync
when those procedures change.

## Build & test

```
xcodebuild -project CooViewer.xcodeproj -scheme cooViewer -configuration Debug build
xcodebuild -project CooViewer.xcodeproj -scheme cooViewer -configuration Debug test
```

If `xcode-select` points at CommandLineTools, prefix with `DEVELOPER_DIR=/Applications/Xcode.app`.

- The Fetch Sparkle run-script phase calls `Scripts/fetch-sparkle.sh` to fetch the
  pinned Sparkle binary into `Frameworks/` (version and SHA-256 checked). No submodules
  are needed; KaitoKit and Washi require the sibling checkouts described below.
- **KaitoKit (since 9153ef2, 2026-09-08)**: the sole archive engine, built from a sibling
  checkout `../KaitoKit` (override with `KAITOKIT_SOURCE_DIR`) by
  `Scripts/build-kaitokit-framework.sh` into `Frameworks/KaitoKit.framework`. The checkout is
  **required** — the build fails without it (the repo is public at
  github.com/shunnag/KaitoKit, MIT). After editing KaitoKit
  sources, `rm -rf Frameworks/KaitoKit.framework` to force a rebuild. Archive loading and
  filename encoding detection use KaitoKit only; see development-guide §3.6.
- **Washi(EPUB 3 ツールキット)**: 兄弟チェックアウト `../Washi`
  (`WASHI_SOURCE_DIR` で上書き可)から `Scripts/build-washi-framework.sh` が
  `Frameworks/Washi.framework` を組み立てる。チェックアウトは**必須**で、
  無いとビルドは失敗する(公開リポジトリ github.com/shunnag/Washi、MIT、
  依存パッケージなし。`../Washi/README.md` と development-guide §3.5 参照)。
  Run Script フェーズを使うのは、Xcode がこのプロジェクトの legacy build location と
  SwiftPM パッケージ参照を併用できないため。Washi のソース更新後は
  `rm -rf Frameworks/Washi.framework` で再ビルドを強制する。
  Washi 単体のテストは `cd ../Washi && swift test`。
  - Washi is **two SwiftPM targets** (since 1.2.0): `WashiCore` (parse layer,
    Foundation-family only, headless) and `Washi` (rendering layer, adds
    AppKit/WebKit) which `@_exported import`s WashiCore. The `WashiDynamic`
    product bundles **both** targets into one dylib; the framework script
    installs **both** swiftmodules under `Washi.framework/Modules/`. cooViewer
    keeps `import Washi` (sees everything via the re-export) but the project
    needs `SWIFT_INCLUDE_PATHS = …/Washi.framework/Modules` (so the compiler
    resolves the re-exported WashiCore module) and the **test target must link
    Washi.framework explicitly** (its autolink for the now-separate WashiCore
    module can't otherwise resolve). All three are already set in the pbxproj.
- The pbxproj is hand-written (objectVersion 77, filesystem-synchronized groups): files
  added under `CooViewer/`, `CooViewerTests/` or `PrintAppearanceKit/` are picked up automatically — do not add
  per-file entries to the pbxproj.
- The app is **arm64-only by design** (`ARCHS = arm64` at project level; the frameworks in
  `Frameworks/` are built arm64-only). Never set `ARCHS = $(ARCHS_STANDARD)` on the target —
  the x86_64 slice can fail to link the KaitoKit/Washi frameworks built for arm64.
  Xcode's Signing & Capabilities pane may inject this silently; remove it if it reappears.
- Signing: Debug is ad-hoc (`CODE_SIGN_IDENTITY = "-"`), Release is manual Developer ID
  (team FQTM2788K5) with hardened runtime for notarized distribution.
- Release & notarization (procedure verified for 2.0b1): bump `MARKETING_VERSION` /
  `CURRENT_PROJECT_VERSION` in the pbxproj, run `rm -rf build/Release`, then build with
  `xcodebuild -configuration Release build CODE_SIGN_INJECT_BASE_ENTITLEMENTS=NO
  OTHER_CODE_SIGN_FLAGS="--timestamp"` — a plain Release build FAILS notarization
  (no secure timestamp + leftover `get-task-allow` entitlement). Then:
  `ditto -c -k --keepParent cooViewer.app out.zip` →
  `xcrun notarytool submit out.zip --keychain-profile KaitoFinder --wait` →
  `xcrun stapler staple cooViewer.app` → re-zip the STAPLED app for distribution →
  verify `spctl -a -vv cooViewer.app` says "Notarized Developer ID". Tag `vX.YbN`
  on master and publish via `gh release create` (beta = `--prerelease`).
- Auto-update (Sparkle 2、2.0b3 以降): Release ビルドの前に
  `Scripts/sign-sparkle-nested.sh` を実行する。Sparkle 内部の実行体
  (Updater.app/Autoupdate/XPC services)を Developer ID + timestamp + hardened
  runtime で再署名する。省略すると公証が Invalid になる(Xcode の CodeSignOnCopy は
  framework 自体だけを再署名する)。`Frameworks/` を再生成したら再実行する。
  **GitHub リリースを公開してから**
  `Scripts/make-appcast.sh <stapled-zip> <version> <build>` を実行する。
  GitHub のリリース本文を GFM から HTML に変換し、`appcast.xml` の `<item>` に
  インラインの `<description>` として埋め込むため、本文も feed 全体の署名で保護される。
  ブラウザで開くリンクは `fullReleaseNotesLink` と `<link>` に残す。
  `SURequireSignedFeed` が有効な 2.0b50 以降は未署名のリンク先ノートを拒否するため、
  `releaseNotesLink` は使わない。macOS 26 で表が欠落する Markdown 表示も使わない。
  本文だけを確認する場合は `Scripts/make-appcast.sh --notes-html <version> [notes.md]`、
  本文をファイルで差し替える場合は通常実行の第 4 引数に `notes.md` を渡す。
  zip の署名後に item 挿入、XML 検査、feed 署名・検証を行う。署名には login keychain の EdDSA 鍵を使う。
  完成した `appcast.xml` はブランチと PR を経由して master へ反映する(feed URL は raw master)。
  Sparkle 本体と `sign_update` は `Scripts/fetch-sparkle.sh` が版と SHA-256 を固定して取得する。
  `SUFeedURL`/`SUPublicEDKey` は `CooViewer/Info.plist` に置く。配布 URL は資産名から決まるため、
  zip 名は `cooViewer-<version>.zip` に固定する。
- Visual verification without screen-recording permission: build Debug, then run
  `cooViewer.app/Contents/MacOS/cooViewer --open <book> --snapshot <out.png>` and Read
  the PNG. The full flag catalog (thumbnails, bookmark editor, settings window with
  `-SettingsSelectedTab n` / `-SettingsSearchText`, file info, navigation steps) is in
  `Documentation/development-guide.md` §2. Sample book generator: create portrait
  PNGs in a folder (see git history for `makepages.swift`).

## Code conventions

- Swift 6 language mode with strict concurrency; UI is `@MainActor`, sources that wrap
  non-thread-safe libraries (ArchiveReader, PDFDocument) are actors.
- Comments in Japanese **only** (no English duplicates), citing the spec (`仕様書 §n`)
  or design doc (`設計書 §n`) for any behavior that mirrors or deliberately deviates
  from the legacy app. Prefer explaining *why* (spec, avoided bug, performance)
  over *what*.
- Persisted-data compatibility (updated for 2.0b5): the UserDefaults domain
  `jp.coo.cooViewer` and the binding array schema (`KeyArray*`/`MouseArray*`) remain
  legacy-compatible (§13.2) — never change those without a migration mapping (§13.5).
  Book state (bookmarks, per-book settings, last pages, recents) now lives in the
  **v2 store**: one JSON per book (SHA-256 of the canonical path) plus recents.json
  under `Application Support/jp.coo.cooViewer/BookStates/`. The legacy keys
  (BookSettings/RecentItems/LastPages) are imported ONCE at launch
  (`BookHistoryStore.migrateLegacyDataIfNeeded`, flag `BookStateStoreVersion`) and
  then left frozen for the 1.x app; the new app no longer reads or writes them.
  Bookmark pages are 0-based Ints in v2 (legacy 1-based strings are converted).
- Every logic-level module (sources, sorting, layout, bindings, persistence) has XCTest
  coverage in `CooViewerTests/`; keep it that way for new logic.

Washi リポジトリを変更するときの申し送り: **公開 API の `///` doc コメント、
DocC カタログ記事、README は日本語を主、英語を併記**する。
これは Washi 側の規約であり、cooViewer 側の規約の例外ではない。
段落単位で「日本語→空行→英語」の順に並べ、日本語を先頭段落に置く
(DocC / Quick Help は最初の段落を要約として扱うため、要約が日本語になる)。
`private`/`internal` のコメントと全ての `// …` インラインコメントは従来どおり日本語のみ。
2026-08-25 に英語のみと決定 (cooViewer-gse.11)、
2026-09-10 に日英併記へ変更 (cooViewer-mdsx)。

## Architecture (new app)

- `CooViewer/Core/Source/` — `BookSource` protocol + `FolderSource` (immutable, parallel),
  `ArchiveSource` (actor over `ArchiveEngine`: native KaitoKit `ArchiveReader` only, no engine fallback;
  per-opened-archive decode-ahead budgets proportional to RAM (primary = clamp(RAM/64, 64 MiB,
  256 MiB), extractors half of that each — 256/128 MiB on ≥ 16 GB Macs, 128/64 MiB on 8 GB;
  readers opened under memory pressure get 1/2 or 1/4; not a per-book or app-wide cap,
  nested/collection children count separately; shown in the Activity window) and energy-conserving
  prefetch adaptation per design §5: one `shouldConserveEnergy` decision = Low Power Mode OR
  thermal pressure (`thermalState` serious/critical; thermal pressure enters immediately but is
  released only after 45 s below serious — `PowerStateMonitor.thermalReleaseHold`, cooViewer's own
  throttling only), passed to KaitoKit by default as
  `.reduceInLowPowerModeOrThermalPressure`; the user can pick the policy in Settings › Advanced
  (`PowerPolicy` key: default LPM-or-thermal, LPM-only, or always full speed —
  `PowerPolicy.conserves` is the single decision point, mapped to KaitoKit's `DecodePowerPolicy`
  at reader open and to Washi's `EPUBOffscreenEnergyPolicy`; memory-pressure limits still
  apply); non-ML pre-resampling is capped at 8 pages / 4 spreads with existing byte budgets
  and LRU limits preserved; strong NR intermediates
  are retained only for the current and adjacent spreads (unknown pairs protect 2 pages), while
  decoded originals beyond decodeBehind are released when an exact current-size/color/quality
  resample is cached, protecting current/adjacent spreads, displayed pages and forward/in-flight
  prefetch inputs. Normal backward display can use cached resamples with original layout dimensions
  before fetching originals; resize, color/quality changes, rotation, zoom, original-size and loupe
  load originals lazily through Book's single-flight. Decode/resample prefetch also avoids rebuilding
  originals for these display-ready pages; first/forward display and byte limits are unchanged;
  ML render qualities pre-resample at most the next two
  spreads (≤ 4 pages, next spread only when conserving or the app is inactive), and pre-resampling
  pauses while the reader window is occluded/minimized/hidden;
  filename encoding auto-detection uses KaitoKit's `EncodingPolicy.automatic`
  (39 languages / 54 legacy code pages, no delegate override); failed memory-map opens
  retry the file entrypoint once, while enumeration failures remain unreadable),
  `PDFSource` (actor over PDFKit, point-size rendering),
  `EPUBSource` (actor over Washi; fixed-layout EPUB → image pipeline, direct image
  extraction for single-image pages, WebKit rasterization fallback). Every file-based
  EPUB open goes through `EPUBStagingArea.openPublication`: safe local volumes map the file
  directly, while EPUBs on non-mappable volumes (NAS/removable/disk images) are copied once
  per file identity (symlink-resolved path + size + mtime) into the archive spool and mapped
  read-only. The publication URL stays the original path (book state/recents/census keys
  unchanged), and any staging or parse failure falls back to Washi's `.alwaysCopy`, as does a
  copy that would break the disk policy (each copy leaves 256 MiB free, and live plus in-flight
  copies stay within min(8 GiB, 10% of the staging volume's free space measured before each
  copy); mapped copies are never evicted). Copies are deleted when their last publication goes
  away, at quit, and by the next launch's cleanup.
  Automatic decode-ahead on SSD is max(12, effective pre-resample count + 4) without the byte-budget term,
  while decode-behind keeps the 2.0b57 depth (設計書 §5, cooViewer-dku0). Header-encrypted archives open in a
  locked state (`isEncrypted()` true, empty entry list); the saved or typed password reopens them through
  `checkAndSetPassword`, and a `KaitoError.limitExceeded` during that reopen counts as unreadable, not as a wrong
  password (設計書 §2.4, cooViewer-p2r1).
- Washi(`../Washi`、別リポジトリ) — standalone EPUB 3 toolkit package (OCF/OPF/nav parsing, font deobfuscation,
  DRM detection, reflowable WKWebView renderer with vertical-writing pagination,
  paper-book page furniture (folio / page number in the bottom margin), light/dark theming,
  fixed-layout support). Reflowable EPUBs display **in the same reader window** as an
  alternate mode (`ReaderWindowController+EPUB.swift` swaps `readerView` ↔ `epubView`;
  same key/mouse bindings, menus, recents, and next/prev-book navigation); format
  routing happens at one point in `ReaderWindowController.openBookFlow`. Reading
  position is stored as `lastReflowPosition` (spine index + progression) in the v2
  book-state store. Whole-book page counts come from `EPUBPaginationCensus`
  (offscreen re-measure of every spine item with identical metrics; recomputed on
  font-size/viewport changes) and drive the N/M page label, page bar, and percent
  jumps. Reflowable EPUBs inside a collection folder join the merged book as a
  one-page cover placeholder (`ReflowEPUBPlaceholderSource`, `PageEntry.reflowEPUBURL`,
  never paired into spreads); landing on it auto-enters EPUB mode, book edges return
  to the adjacent collection entry, and key/mouse direction resolution follows the
  **collection's readMode** (`EPUBCollectionContext`) while rendering keeps the
  book's declared direction. EPUB display settings (font scale / margins / default
  font when unspecified) live in a dedicated Settings pane (`SettingsPane.epub`).
  The thumbnail overlay (t) works in EPUB mode too: census-aligned per-screen
  offscreen renders (`EPUBScreenThumbnailRenderer` in Washi, fed to the existing
  overlay via the `EPUBScreenThumbnailSource` adapter). Offscreen WebKit work
  (rasterizer/census/thumbnails) must run its jobs at explicit `.userInitiated`
  priority — issuing the first JS call at a low inherited QoS (e.g. `.utility`
  prefetch) hangs the reply forever (measured). Its energy policy, lifetime,
  and factories are set in one place (`CooViewer/Core/EPUBOffscreenSettings.swift`):
  the reader view and every `EPUBAtlasStore` atlas use the PowerPolicy-derived Washi
  pacing (`.unrestricted` for "always full speed", otherwise `.followSystem`), and the
  FXL rasterizer pool gives each rasterizer a 20 s `idleReleaseInterval`
  (matching Washi's census/thumbnail idle release; `invalidate()` on close is unchanged).
- `PrintAppearanceKit/` — engine behind 網かけの表示 ("Halftone Display": as scanned / like the printed book;
  subtle / standard / strong). A **native framework target in this repo** (filesystem-synchronized group; built
  `-O` + whole-module in Debug too, because the app's Debug is `-Onone`; embedded and signed; linked by the tests).
  No `.metal` files: the 10 kernels are a Swift string compiled at run time with `makeLibrary(source:options:)`.
  Engine stages: linearise → pass 1 (128 px tiles at a 32 px hop, vDSP spectra + peak detection, GPU candidate
  prefilter) → GPU front work → neighbour gate → A2 → pass 2 (notch, inverse FFT, overlap-add) → post (normalise,
  energy gate, q3 edge clamp, re-encode). Pass 1 bounds peaks at 512 per tile (an over-cap tile gets none) and a
  page mean of 128 per tile (an over-budget page passes through as `unsupportedPage`). The GPU path stays within
  1 level of the exact CPU path; output bytes
  depend on the OS's vDSP/libm and the GPU, so tests assert properties, never golden bytes. App side:
  `PageImageDecoding.decode` runs `PrintAppearance.prepare`, then the engine through `PrintAppearanceService`
  (one engine on one serial queue, display jobs before prefetch), then `recolour` (luminance only: gray sources
  stay one-channel, non-colour RGB keeps its colour) before `PageCache`. Keys `HalftoneDisplayMode` (0/1,
  default 0) and `HalftoneDisplayStrength` (0/1/2, default 1) are global, not per book; key action 55 (default
  `h`). Cache tag `~pa<engineVersion><l|s|h>` (`PrintAppearance.engineVersion` = 1; bump it for any change of
  the output bytes). A GPU failure reruns the page on the CPU path; two in a row make the engine CPU-only; a failure
  (GPU failure, allocation failure, cancel, shed, decline) throws and caches nothing, so only processed pages
  and deterministic pass-throughs sit under an "on" tag. Not applied to PDF, thumbnails or View Original; pass-through for
  colour pages, edges < 128 px, > 16 MP (9 MP under 16 GB RAM), aspect outside 0.5–1.6, EXIF orientation,
  transparency and unsupported formats. Page-size scratch is VM-backed (`PageMemory`) and returned to the OS
  after use — never malloc it. Details: architecture §5, development-guide §2/§5.
- `CooViewer/Core/Book/` — `Book` (@MainActor: sorted entries, current index, spread
  pairing per §4.2, prefetch), `PageLayout`/`PageMarks` (spread decision, legacy "N"/"N-M"
  mark strings), `ReadMode`.
- `CooViewer/Input/` — `ReaderAction` (typed action catalog + legacy number maps),
  `BindingConfiguration` (legacy-compatible 6 arrays, resolution order §5.3, switchAction
  §5.4), `MouseGestureRecognizer` (pure value-type state machine for click/drag-gesture/
  drag-scroll classification §5.9), `ActionNames` (display names for key/mouse actions and
  triggers). Dispatch lives in `ReaderWindowController+Input.swift`.
- `CooViewer/UI/Reader/` — `ReaderWindowController` (+Input/+Library/+Thumbnails
  extensions: open flow, actions, persistence hooks, page indicator layout/auto-hide),
  `ReaderView` (CALayer-based 1-2 page rendering, fit modes, rotation, internal scroll
  with edge detection, all-button mouse handling + smart zoom / force click),
  `GestureHUDView` (drag-gesture direction HUD), `PageBarView`. Mouse/gesture binding
  editing lives in `CooViewer/UI/Settings/MouseBindingsPane.swift`.
- `CooViewer/UI/Bookmarks/` — `BookmarkEditorView` (copy-edit sheet, Cancel-safe).
- `CooViewer/Persistence/` — `SettingsStore` (typed accessors over legacy keys),
  `BookHistoryStore` (BookSettings/RecentItems/LastPages, URL bookmarks instead of alias),
  `PasswordVault` (archive/PDF password manager: one Keychain master key + AES-GCM
  encrypted vault file; keys are canonical file paths via `Core/CanonicalPath`).

## Third-party notices

Keep KaitoKit's MIT notice and bundled `KaitoKit-LICENSE.txt`, KaitoKit's Unicode CLDR notice
(`KaitoKit-NOTICE.txt`, a copy of `../KaitoKit/NOTICE`; Unicode License v3), and the MIT notices for
Washi and Sparkle (`Sparkle-LICENSE.txt`, a copy of the pinned distribution's `LICENSE`). Refresh both
copies when KaitoKit's NOTICE or the Sparkle version changes.
Preserve the KaitoKit, Sparkle, and ML model credits in `Credits.rtf`.
ML model distributions must include their MIT/BSD notices in `LICENSES-models.txt` (development-guide §4).

<!-- BEGIN BEADS INTEGRATION v:1 profile:minimal hash:970c3bf2 -->
## Beads Issue Tracker

This project uses **bd (beads)** for issue tracking. Run `bd prime` to see full workflow context and commands.

### Quick Reference

```bash
bd ready              # Find available work
bd show <id>          # View issue details
bd update <id> --claim  # Claim work
bd close <id>         # Complete work
```

### Rules

- Use `bd` for ALL task tracking — do NOT use TodoWrite, TaskCreate, or markdown TODO lists
- Run `bd prime` for detailed command reference and session close protocol
- Use `bd remember` for persistent knowledge — do NOT use MEMORY.md files

**Architecture in one line:** issues live in a local Dolt DB; sync uses `refs/dolt/data` on your git remote; `.beads/issues.jsonl` is a passive export. See https://github.com/gastownhall/beads/blob/main/docs/SYNC_CONCEPTS.md for details and anti-patterns.

## Agent Context Profiles

The managed Beads block is task-tracking guidance, not permission to override repository, user, or orchestrator instructions.

- **Conservative (default)**: Use `bd` for task tracking. Do not run git commits, git pushes, or Dolt remote sync unless explicitly asked. At handoff, report changed files, validation, and suggested next commands.
- **Minimal**: Keep tool instruction files as pointers to `bd prime`; use the same conservative git policy unless active instructions say otherwise.
- **Team-maintainer**: Only when the repository explicitly opts in, agents may close beads, run quality gates, commit, and push as part of session close. A current "do not commit" or "do not push" instruction still wins.

## Session Completion

This protocol applies when ending a Beads implementation workflow. It is subordinate to explicit user, repository, and orchestrator instructions.

1. **File issues for remaining work** - Create beads for anything that needs follow-up
2. **Run quality gates** (if code changed) - Tests, linters, builds
3. **Update issue status** - Close finished work, update in-progress items
4. **Handle git/sync by active profile**:
   ```bash
   # Conservative/minimal/default: report status and proposed commands; wait for approval.
   git status

   # Team-maintainer opt-in only, unless current instructions forbid it:
   git pull --rebase
   bd dolt push
   git push
   git status
   ```
5. **Hand off** - Summarize changes, validation, issue status, and any blocked sync/commit/push step

**Critical rules:**
- Explicit user or orchestrator instructions override this Beads block.
- Do not commit or push without clear authority from the active profile or the current user request.
- If a required sync or push is blocked, stop and report the exact command and error.
<!-- END BEADS INTEGRATION -->
