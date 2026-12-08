import CoreGraphics
import CryptoKit
import Foundation
import Washi

/// 書庫内の出版物を指す論理 URL。外側の実書庫・各階層の名前と同名出現順を
/// 保存キーにし、内容の版はアトラス等の実行時キャッシュだけに含める。
enum ArchiveEPUBReference {
    static let scheme = "cooviewer-archive-epub"

    static func url(key: PasswordVault.Key, occurrences: [Int], data: Data) throws -> URL {
        guard let outerPath = key.components.first, let leaf = key.components.last,
              key.components.count == occurrences.count + 1 else { throw CocoaError(.fileReadInvalidFileName) }
        var digest = SHA256()
        for (name, occurrence) in zip(key.components.dropFirst(), occurrences) {
            digest.update(data: Data("\(name.utf8.count):\(occurrence):".utf8))
            digest.update(data: Data(name.utf8))
        }
        let member = digest.finalize().map { String(format: "%02x", $0) }.joined()
        let name = (leaf as NSString).lastPathComponent
        var parts = URLComponents()
        parts.scheme = scheme
        parts.path = outerPath + "/" + member + "/" + name
        parts.fragment = revision(of: data)
        guard let url = parts.url else { throw CocoaError(.fileReadInvalidFileName) }
        return url
    }

    static func revision(of data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func thumbnailVersion(_ placeholders: [(index: Int, url: URL)]) -> String {
        var digest = SHA256()
        var hasMember = false
        for (index, url) in placeholders where url.scheme == scheme {
            digest.update(data: Data("\(index):\(url.fragment ?? "")".utf8))
            hasMember = true
        }
        return hasMember ? "#epub:" + digest.finalize().map { String(format: "%02x", $0) }.joined() : ""
    }

    static func fromHistoryKey(_ key: String) -> URL? {
        guard key.hasPrefix(scheme + ":/"), let url = URL(string: key), url.scheme == scheme else { return nil }
        return url
    }
}

extension URL {
    func epubCensusIdentifier(_ publisherIdentifier: String?) -> String? {
        scheme == ArchiveEPUBReference.scheme ? fragment : publisherIdentifier
    }

    var epubHistoryKey: String {
        guard scheme == ArchiveEPUBReference.scheme else { return path }
        return String(absoluteString.prefix { $0 != "#" })
    }

    var epubContainingFile: URL {
        guard scheme == ArchiveEPUBReference.scheme else { return self }
        return URL(fileURLWithPath: deletingLastPathComponent().deletingLastPathComponent().path)
    }
}

/// 列挙時には出版物のバイトを保持しない。表示・census・サムネイルが必要に
/// なったときだけ親の開いた書庫から読み、同時要求は一度の抽出に合流する。
actor ArchiveReflowEPUBSource: BookSource {
    nonisolated var supportsDateSort: Bool { false }
    nonisolated let url: URL
    private let sensitive: Bool
    private let entryPath: String
    private let read: @Sendable () async throws -> EPUBPublication?
    private weak var publication: EPUBPublication?
    private var reading: Task<EPUBPublication?, Never>?

    init(url: URL, sensitive: Bool, hasDuplicateName: Bool, read: @escaping @Sendable () async throws -> EPUBPublication?) {
        self.url = url
        self.sensitive = sensitive
        self.entryPath = hasDuplicateName
            ? url.deletingLastPathComponent().lastPathComponent + "/" + url.lastPathComponent
            : url.lastPathComponent
        self.read = read
    }

    func containsProtectedContent() async -> Bool { sensitive }

    func entries() async throws -> [PageEntry] {
        [PageEntry(id: 0, name: url.lastPathComponent, pathInBook: entryPath,
                   fileURL: nil, creationDate: nil, modificationDate: nil, reflowEPUBURL: url)]
    }

    func preparsedReflowPublication(for candidate: URL) async -> EPUBPublication? {
        guard candidate == url, !Task.isCancelled else { return nil }
        if let publication { return publication }
        if let reading { return await reading.value }
        let task = Task { [read] in try? await read() }
        reading = task
        let loaded = await task.value
        publication = loaded
        reading = nil
        return loaded
    }

    func image(for entry: PageEntry, maxPixelSize: Int?) async throws -> CGImage {
        guard let book = await preparsedReflowPublication(for: url) else { throw BookSourceError.unreadable(url) }
        return try ReflowEPUBPlaceholderSource.cover(of: book, name: url.lastPathComponent, maxPixelSize: maxPixelSize)
    }
}
