import Darwin
import Foundation
import IOKit
import os

/// 本の置き場所の速度を判定するプローブ(設計書「キャッシュ・先読み設計」)。
/// 手順: statfs でネットワーク判定 → IOKit で物理特性(SSD/回転)→
/// 判別不能なら実測ベンチ(逐次読み。時間バジェット付き)。
/// 本を開くフローと並行に走らせられるよう、全体を async にしてある。
enum MediaSpeedProbe {
    private static let logger = Logger(subsystem: "jp.coo.cooViewer",
                                       category: "MediaSpeedProbe")

    /// ベンチの読み取り上限と時間バジェット
    private static let benchmarkMaxBytes = 16 << 20
    private static let benchmarkBudget: TimeInterval = 0.25
    private static let benchmarkChunkBytes = 1 << 20

    private struct Volume: Sendable {
        let mountPoint: String
        let mountedFrom: String
        let fileSystem: String
        let isLocal: Bool
        let cacheKey: String

        init?(path: String) {
            var info = statfs()
            guard statfs(path, &info) == 0 else { return nil }
            mountPoint = withUnsafeBytes(of: info.f_mntonname) { raw in
                String(decoding: raw.prefix(while: { $0 != 0 }), as: UTF8.self)
            }
            mountedFrom = mountedFromName(info)
            fileSystem = fsTypeName(info)
            isLocal = (info.f_flags & UInt32(MNT_LOCAL)) != 0
            cacheKey = "\(mountPoint)|\(mountedFrom)|\(info.f_fsid.val.0):\(info.f_fsid.val.1)"
        }
    }

    struct Resolution: Sendable {
        var profile: MediaProfile
        var needsBenchmark = false
    }

    private struct CacheEntry {
        let hint: Task<MediaProfile?, Never>
        var measurement: Task<MediaProfile, Never>?
        var result: MediaProfile?
    }
    private static let profiles = OSAllocatedUnfairLock(initialState: [String: CacheEntry]())

    static func profile(for url: URL) async -> MediaProfile {
        await resolve(for: url, allowBenchmark: true).profile
    }

    static func resolve(for url: URL, allowBenchmark: Bool) async -> Resolution {
        let path = url.path
        guard let volume = await FileManagerProbe.queue(for: url).run({ Volume(path: path) }) else {
            return Resolution(profile: .unknown)
        }
        let queue = FileManagerProbe.queue(forPath: volume.mountPoint)
        let cached = profiles.withLock { table in
            if let existing = table[volume.cacheKey] { return existing }
            let entry = CacheEntry(hint: Task {
                guard volume.isLocal else {
                    logger.info("Network media (\(volume.fileSystem, privacy: .public))")
                    return MediaProfile(mediaClass: .network)
                }
                let medium = await queue.run { mediumType(mountedFrom: volume.mountedFrom) }
                guard medium != .unknown else { return nil }
                let result = MediaProfile.classify(isLocalVolume: true, mediumType: medium, measuredMBPerSec: nil)
                logger.info("IOKit media type: \(result.mediaClass.rawValue, privacy: .public)")
                return result
            })
            table[volume.cacheKey] = entry
            return entry
        }
        if let result = cached.result { return Resolution(profile: result) }
        if let hint = await cached.hint.value { return Resolution(profile: hint) }
        // The open path can limit parallel I/O conservatively until the first
        // page is visible. It never joins an in-flight benchmark here.
        guard allowBenchmark else {
            return Resolution(profile: MediaProfile(mediaClass: .slowLocal), needsBenchmark: true)
        }
        let task = profiles.withLock { table -> Task<MediaProfile, Never> in
            if let existing = table[volume.cacheKey]?.measurement { return existing }
            let task = Task {
                let speed = await queue.run { benchmark(path: path) }
                let result = MediaProfile.classify(isLocalVolume: true, mediumType: .unknown, measuredMBPerSec: speed)
                logger.info("Measured media type: \(result.mediaClass.rawValue, privacy: .public)")
                profiles.withLock { $0[volume.cacheKey]?.result = result }
                return result
            }
            table[volume.cacheKey]?.measurement = task
            return task
        }
        return Resolution(profile: await task.value)
    }

    private static func fsTypeName(_ fsInfo: statfs) -> String {
        withUnsafeBytes(of: fsInfo.f_fstypename) { raw in
            String(decoding: raw.prefix(while: { $0 != 0 }), as: UTF8.self)
        }
    }

    private static func mountedFromName(_ fsInfo: statfs) -> String {
        withUnsafeBytes(of: fsInfo.f_mntfromname) { raw in
            String(decoding: raw.prefix(while: { $0 != 0 }), as: UTF8.self)
        }
    }

    // MARK: - IOKit(物理特性)

    /// マウント元("/dev/disk3s1" 等)から IOKit の Medium Type を引く。
    /// パーティションから親へ遡り、Device Characteristics を探す
    private static func mediumType(mountedFrom: String) -> MediaProfile.MediumType {
        guard mountedFrom.hasPrefix("/dev/") else { return .unknown }
        let bsdName = String(mountedFrom.dropFirst("/dev/".count))
        guard let matching = IOBSDNameMatching(kIOMainPortDefault, 0, bsdName) else {
            return .unknown
        }
        let service = IOServiceGetMatchingService(kIOMainPortDefault, matching)
        guard service != IO_OBJECT_NULL else { return .unknown }
        defer { IOObjectRelease(service) }

        guard let characteristics = IORegistryEntrySearchCFProperty(
            service, kIOServicePlane,
            "Device Characteristics" as CFString, kCFAllocatorDefault,
            IOOptionBits(kIORegistryIterateRecursively | kIORegistryIterateParents)
        ) as? [String: Any],
            let medium = characteristics["Medium Type"] as? String else {
            return .unknown
        }
        switch medium {
        case "Solid State": return .solidState
        case "Rotational": return .rotational
        default: return .unknown
        }
    }

    // MARK: - 実測ベンチ

    /// path(フォルダなら中の最初の大きめファイル)を逐次読みして MB/s を測る。
    /// 上限 16MB / 250ms。サンプルが小さすぎる(< 2MB かつ一瞬)場合は
    /// 判定材料にしない(nil)
    private static func benchmark(path: String) -> Double? {
        guard let target = benchmarkTarget(path: path) else { return nil }
        guard let file = FileHandle(forReadingAtPath: target) else { return nil }
        defer { try? file.close() }
        // OS のファイルキャッシュに載っていると実測にならないため無効化する
        _ = fcntl(file.fileDescriptor, F_NOCACHE, 1)

        let start = DispatchTime.now()
        var totalBytes = 0
        while totalBytes < benchmarkMaxBytes {
            let elapsed = seconds(since: start)
            if elapsed > benchmarkBudget, totalBytes > 0 { break }
            guard let chunk = try? file.read(upToCount: benchmarkChunkBytes),
                  !chunk.isEmpty else { break }
            totalBytes += chunk.count
        }
        let elapsed = seconds(since: start)
        guard elapsed > 0.005, totalBytes >= 2 << 20 else { return nil }
        return Double(totalBytes) / Double(1 << 20) / elapsed
    }

    private static func seconds(since start: DispatchTime) -> TimeInterval {
        TimeInterval(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1e9
    }

    /// ベンチ対象: ファイルならそのまま、フォルダなら直下で最大のファイル
    /// (浅い走査のみ。見つからなければ nil)
    private static func benchmarkTarget(path: String) -> String? {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) else {
            return nil
        }
        guard isDirectory.boolValue else { return path }
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: path) else {
            return nil
        }
        var best: (path: String, size: Int)?
        for name in names.prefix(64) where !name.hasPrefix(".") {
            let candidate = (path as NSString).appendingPathComponent(name)
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: candidate, isDirectory: &isDir),
                  !isDir.boolValue else { continue }
            let size = (try? FileManager.default.attributesOfItem(atPath: candidate))?[.size]
                as? Int ?? 0
            if size > (best?.size ?? 0) {
                best = (candidate, size)
            }
        }
        return best?.path
    }
}
