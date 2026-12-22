import CoreGraphics
import Darwin
import Foundation

/// フォルダを本として読む(仕様書 §4.1)。
/// 内容は初期化時に列挙して確定する。不変データのみ保持するため並列アクセス可能で、
/// 画像デコードもページごとに並行実行できる。
final class FolderSource: BookSource {
    let url: URL
    private let pageEntries: [PageEntry]
    /// フォルダ内の書庫/PDF(旧実装はネスト COImageLoader として本に統合した。
    /// 統合は NestedFolderSource が担い、本クラスは列挙のみ行う)
    let nestedBookCandidates: [(fileURL: URL, relativePath: String)]
    let splitContinuationCandidateIndices: Set<Int>
    /// 列挙時に見つけたフォルダ直下の ComicInfo.xml(無い場合に metadata() で余計な stat を出さない)。
    private let comicInfoURL: URL?

    /// 撮影用の不変スナップショットは実フォルダや利用者の履歴に触れない(設計書 §7.4)。
    init(snapshotURL: URL, images: [PageEntry], nestedPaths: [String]) {
        url = snapshotURL
        pageEntries = images
        nestedBookCandidates = nestedPaths.map { (snapshotURL.appendingPathComponent($0), $0) }
        splitContinuationCandidateIndices = []
        comicInfoURL = nil
    }

    var supportsDateSort: Bool { true }
    var supportsParallelPageLoads: Bool { true }

    /// 同時読み取りゲート(サムネイルのセル読みも含む全読者に適用)。
    /// HDD のシーク嵐防止と SSD の並列デコードの両立(設計書 キャッシュ節)
    private let readGate = SourceReadGate(limit: MediaProfile.unknown.sourceReadConcurrency)

    func applyMediaProfile(_ profile: MediaProfile) async {
        await readGate.setLimit(profile.sourceReadConcurrency)
    }

    /// フォルダ直下の ComicInfo.xml を read-only で読む(cooViewer-4fi.2)。
    /// 巨大ファイル対策で 16MiB を上限にする(標準のメタデータは数 KB)。
    /// 列挙済みの URL を使い、存在しないフォルダでの余計な stat(NAS 往復)を避ける。
    func metadata() async -> ComicInfo? {
        guard let candidate = comicInfoURL else { return nil }
        let size = (try? candidate.resourceValues(
            forKeys: [.fileSizeKey]).fileSize) ?? 0
        guard size > 0, size <= 16 << 20,
              let data = try? Data(contentsOf: candidate) else { return nil }
        return ComicInfo.parse(data)
    }

    /// サブフォルダのどこかに画像があるか(空フォルダ表示のヒント用)。
    /// 最初の 1 件で打ち切り、巨大ツリーでも走査を 2000 項目で止める
    static func subfoldersContainImages(at url: URL) -> Bool {
        guard let enumerator = FileManager.default.enumerator(
            at: url, includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles, .skipsPackageDescendants]
        ) else { return false }
        var visited = 0
        for case let fileURL as URL in enumerator {
            visited += 1
            if visited > 2000 { return false }
            let isDirectory = (try? fileURL.resourceValues(
                forKeys: [.isDirectoryKey]))?.isDirectory ?? false
            if !isDirectory, SupportedTypes.isImageFile(fileURL.lastPathComponent) {
                return true
            }
        }
        return false
    }

    init(url: URL, readSubFolders: Bool) throws {
        self.url = url
        let fileManager = FileManager.default
        // NAS への照会を子ごとに繰り返さず、親で一度だけ調べる。不明なら macOS の既定に合わせる。
        let caseSensitive = (try? url.resourceValues(
            forKeys: [.volumeSupportsCaseSensitiveNamesKey]))?.volumeSupportsCaseSensitiveNames ?? false
        let keys: [URLResourceKey] = [
            .isDirectoryKey, .creationDateKey, .contentModificationDateKey,
        ]

        var fileURLs: [URL] = []
        if readSubFolders {
            guard let enumerator = fileManager.enumerator(
                at: url, includingPropertiesForKeys: keys,
                options: [.skipsHiddenFiles, .skipsPackageDescendants]
            ) else {
                throw BookSourceError.unreadable(url)
            }
            for case let fileURL as URL in enumerator {
                fileURLs.append(fileURL)
            }
        } else {
            fileURLs = try fileManager.contentsOfDirectory(
                at: url, includingPropertiesForKeys: keys,
                options: [.skipsHiddenFiles]
            )
        }

        let basePath = url.standardizedFileURL.path
        let fastPrefixes = Self.fastPrefixes(for: url, standardizedBasePath: basePath)

        // 対象外のファイルやディレクトリをソート前に弾き、大量項目時の URL.path 変換とソート負荷を抑える。
        // 相対順は部分列に対する同一比較器なので従来と変わらない。
        // 画像と本は別々に番号を振るため、判定した側の列へ入れて同じ名前を後で判定し直さない。
        var imageURLs: [URL] = []
        var bookURLs: [URL] = []
        var foundComicInfo: URL?
        for fileURL in fileURLs {
            let name = fileURL.lastPathComponent
            if name.caseInsensitiveCompare("ComicInfo.xml") == .orderedSame {
                let isDir = (try? fileURL.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory ?? false
                if !isDir {
                    let isTopLevel = !readSubFolders
                        || !Self.relativePath(of: fileURL, fastPrefixes: fastPrefixes,
                                              standardizedBasePath: basePath).path.contains("/")
                    if isTopLevel, foundComicInfo == nil || name == "ComicInfo.xml" {
                        foundComicInfo = fileURL
                    }
                }
                continue
            }
            if SupportedTypes.isImageFile(name) {
                imageURLs.append(fileURL)
            } else if SupportedTypes.isBookFileName(name),
                      // 分割書庫の続き巻(.002/.r00 等)は候補にしない(先頭巻から
                      // KaitoKit が .z01…zip、.r00/.partN、.001 系の分割巻を処理する。設計書 §2.4)
                      !SupportedTypes.isSplitVolumeContinuation(
                        (name as NSString).pathExtension.lowercased()) {
                bookURLs.append(fileURL)
            }
        }

        var entries: [PageEntry] = []
        for fileURL in Self.sortedByPath(imageURLs) {
            let values = try? fileURL.resourceValues(forKeys: Set(keys))
            if values?.isDirectory == true { continue }
            entries.append(PageEntry(
                id: entries.count,
                name: fileURL.lastPathComponent,
                pathInBook: Self.relativePath(of: fileURL, fastPrefixes: fastPrefixes,
                                              standardizedBasePath: basePath).path,
                fileURL: fileURL,
                creationDate: values?.creationDate,
                modificationDate: values?.contentModificationDate
            ))
        }
        var candidates: [(fileURL: URL, relativePath: String)] = []
        for fileURL in Self.sortedByPath(bookURLs) {
            if (try? fileURL.resourceValues(forKeys: Set(keys)))?.isDirectory == true { continue }
            candidates.append((fileURL: fileURL,
                               relativePath: Self.relativePath(of: fileURL, fastPrefixes: fastPrefixes,
                                                               standardizedBasePath: basePath).path))
        }
        self.comicInfoURL = foundComicInfo
        self.pageEntries = entries
        self.nestedBookCandidates = candidates
        // KaitoKit は先頭巻の綴りと桁幅で続きを開くため、ボリュームの名前比較規則に従って照合する。
        // 偶然この命名の別々の単独書庫も続き巻とみなす残余リスクがある。
        // 候補は残し、後続ページの id を保つ(設計書 §2.4)。
        self.splitContinuationCandidateIndices = SupportedTypes.rarPartContinuationIndices(
            in: candidates.map(\.relativePath), caseSensitive: caseSensitive)
    }

    nonisolated static func fastPrefixes(for url: URL, standardizedBasePath: String) -> [String] {
        // NFC 綴りの入力を Foundation が NFD に変える場合、実パス候補だけが検査を通る。
        // この場合も従来経路に戻し、正規化形が異なる入力の永続キーを保つ(設計書 §7.4)。
        guard url.path.utf8.elementsEqual(url.path.decomposedStringWithCanonicalMapping.utf8) else { return [] }
        var paths = [url.path]
        if let resolved = realpath(url.path, nil) {
            paths.append(String(cString: resolved))
            free(resolved)
        }
        // 列挙 URL の実パス表記も受けるが、大小文字・正規化形の違いは従来経路へ戻す(設計書 §7.4)。
        return paths.filter {
            URL(fileURLWithPath: $0).standardizedFileURL.path.utf8.elementsEqual(standardizedBasePath.utf8)
        }
    }

    nonisolated static func relativePath(of fileURL: URL, fastPrefixes: [String],
                                         standardizedBasePath basePath: String)
        -> (path: String, usedFastPath: Bool) {
        let rawPath = fileURL.path
        for prefix in fastPrefixes {
            let directoryPrefix = prefix + "/"
            guard rawPath.utf8.starts(with: directoryPrefix.utf8) else { continue }
            let rest = String(decoding: rawPath.utf8.dropFirst(directoryPrefix.utf8.count), as: UTF8.self)
            guard rest.split(separator: "/", omittingEmptySubsequences: false)
                .allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else { continue }
            return (rest, true)
        }
        // しおり・サムネイルの永続キーは、前提外の URL の従来の癖まで保つ(設計書 §7.4)。
        let fullPath = fileURL.standardizedFileURL.path
        var relativePath = fullPath.hasPrefix(basePath)
            ? String(fullPath.dropFirst(basePath.count)) : fileURL.lastPathComponent
        if relativePath.hasPrefix("/") { relativePath.removeFirst() }
        return (relativePath, false)
    }

    /// 設計書 §5: サムネイルの ID を安定させるパス順は変えず、比較のたびに
    /// NSURL のパス取得・文字列ブリッジを繰り返さない。正規等価な名前の
    /// 相対順も従来の安定ソートに任せ、バイト順への置換はしない。
    static func sortedByPath(_ urls: [URL]) -> [URL] {
        var keyed = urls.map { url in
            var path = url.path
            path.makeContiguousUTF8()
            return (path: path, url: url)
        }
        keyed.sort { $0.path < $1.path }
        return keyed.map(\.url)
    }

    func entries() async throws -> [PageEntry] {
        pageEntries
    }

    func imageSize(for entry: PageEntry) async -> CGSize? {
        // ヘッダ読みは数十 KB の小さな I/O なのでゲートを通さない
        // (フルデコードの代替としては常に軽い)
        guard let fileURL = entry.fileURL else { return nil }
        return ImageDecoding.imageSize(at: fileURL)
    }

    func imageData(for entry: PageEntry) async -> Data? {
        guard let fileURL = entry.fileURL else { return nil }
        // アニメーション用の生データ読みも同じゲートを通す(全読者を制御)
        guard await readGate.acquire(promotion: PageRequestIntent.decodePromotion) else { return nil }
        let data = try? Data(contentsOf: fileURL)
        await readGate.release()
        return data
    }

    func image(for entry: PageEntry, maxPixelSize: Int?) async throws -> CGImage {
        try Task.checkCancellation()  // 待ち手が消えた要求はここで脱落
        guard let fileURL = entry.fileURL else {
            throw BookSourceError.pageLoadFailed(entry.name)
        }
        // ゲートはディスク I/O のみを絞る。デコード(CPU)はゲート外で行い、
        // 多コアの並列デコードを活かす(HDD でもゲート保持時間が短くなる)
        guard await readGate.acquire(promotion: PageRequestIntent.decodePromotion) else { throw CancellationError() }
        let data: Data
        do {
            try Task.checkCancellation()
            data = try Data(contentsOf: fileURL)
        } catch {
            await readGate.release()
            throw error
        }
        await readGate.release()
        return try await PageImageDecoding.decode(data, maxPixelSize: maxPixelSize)
    }
}
