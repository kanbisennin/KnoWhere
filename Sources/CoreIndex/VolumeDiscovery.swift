import Foundation

// MARK: - 卷发现
//
// Everything 索引整卷 (MFT 一把梭); macOS 的 "/" 通过 APFS firmlink
// 已覆盖全部用户数据, /System/Volumes/* 是同一份数据的影子挂载点,
// 必须排除以免重复索引。

public struct VolumeRoot {
    public let path: String
    public let name: String
}

enum VolumeDiscovery {

    /// MNT_LOCAL — sys/mount.h
    private static let mntLocal: UInt32 = 0x0000_1000
    /// MNT_DONTBROWSE — sys/mount.h
    private static let mntDontBrowse: UInt32 = 0x0010_0000

    /// 系统内部卷, 即使可浏览也不索引
    private static let skippedVolumeNames: Set<String> = [
        "Preboot", "Recovery", "VM", "Update", "xarts", "iSCPreboot", "Hardware",
    ]

    static func indexRoots() -> [VolumeRoot] {
        var out: [VolumeRoot] = []
        let fm = FileManager.default
        let urls = fm.mountedVolumeURLs(
            includingResourceValuesForKeys: [.volumeNameKey, .volumeIsLocalKey, .volumeIsBrowsableKey],
            options: []
        ) ?? []
        for url in urls {
            let path = url.path
            if path == "/" {
                out.insert(VolumeRoot(path: "/", name: "Macintosh HD"), at: 0)
                continue
            }
            if path.hasPrefix("/System/Volumes") { continue }   // firmlink 影子挂载点
            if !path.hasPrefix("/Volumes/") { continue }
            guard isBrowsableLocalVolume(path) else { continue }
            let name = (try? url.resourceValues(forKeys: [.volumeNameKey]))?.volumeName
                ?? (path as NSString).lastPathComponent
            if skippedVolumeNames.contains(name) { continue }
            out.append(VolumeRoot(path: path, name: name))
        }
        return out
    }

    static func isBrowsableLocalVolume(_ path: String) -> Bool {
        var st = statfs()
        guard statfs(path, &st) == 0 else { return false }
        let flags = UInt32(st.f_flags)
        return (flags & mntLocal) != 0 && (flags & mntDontBrowse) == 0
    }
}

// MARK: - 排除规则
//
// ⚠️ 路径比较统一走小写; 前缀常量必须保持小写, 否则规则会静默失效
// (曾因此导致 /System/Volumes firmlink 阴影被重复索引: 245万→147万项)。

enum Exclusions {

    /// 任意层级都跳过的目录名 (卷元数据 / 系统快照垃圾)
    static let dirNames: Set<String> = [
        ".trashes", ".spotlight-v100", ".documentrevisions-v100", ".fseventsd",
        ".temporaryitems", ".mobilebackups", ".pkinstallsandboxmanager",
        ".pkinstallsandboxmanagersystemsoftware", ".volumeicon.icns",
    ]

    /// 仅 "/" 卷适用的路径前缀 (firmlink 影子、伪文件系统、高频系统临时区)
    static let rootPrefixes: [String] = [
        "/system/volumes", "/volumes", "/dev", "/home", "/net", "/cores",
        "/private/var/vm", "/private/var/folders", "/private/var/db",
        "/private/tmp",
    ]

    /// 特殊保护存储: 即使有「完全磁盘访问」, TCC 也按类目单独保护, 打开必弹授权窗
    /// 且无索引价值 (照片图库由照片 App 管理) → 直接排除, 消除启动时的授权弹窗
    static let userProtectedPaths: [String] = {
        let home = NSHomeDirectory().lowercased()
        return [
            home + "/pictures/photos library.photoslibrary",
        ]
    }()

    /// 用户显式选择的扫描根 (小写)。若根本身位于排除前缀之下
    /// (如自定义选择的 /Volumes/Backup), 则不对其内部套用该前缀规则,
    /// 否则自定义根会被系统排除规则误清空。由 IndexService 在扫描/监控前注入。
    static var chosenPrefixBypass: [String] = []

    static func isExcludedDirPath(_ path: String) -> Bool {
        var p = path
        while p.count > 1 && p.hasSuffix("/") { p.removeLast() }
        let lower = p.lowercased()
        for prefix in rootPrefixes {
            guard lower == prefix || lower.hasPrefix(prefix + "/") else { continue }
            let covered = chosenPrefixBypass.contains { $0 == prefix || $0.hasPrefix(prefix + "/") }
            if !covered { return true }
        }
        for pp in userProtectedPaths {
            if lower == pp || lower.hasPrefix(pp + "/") { return true }
        }
        if lower.hasSuffix("/.") || lower.hasSuffix("/..") { return true }
        return isExcludedDirName(lower)
    }

    static func isExcludedDirName(_ lowerName: String) -> Bool {
        dirNames.contains(lowerName)
    }

    /// FSEvents 事件路径过滤 (同样套用排除前缀豁免)
    static func isExcludedEventPath(_ path: String) -> Bool {
        let lower = path.lowercased()
        for prefix in rootPrefixes {
            guard lower == prefix || lower.hasPrefix(prefix + "/") else { continue }
            let covered = chosenPrefixBypass.contains { $0 == prefix || $0.hasPrefix(prefix + "/") }
            if !covered { return true }
        }
        for pp in userProtectedPaths {
            if lower == pp || lower.hasPrefix(pp + "/") { return true }
        }
        return false
    }
}
