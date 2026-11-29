import Foundation

// MARK: - 扫描范围 (设置 → 扫描范围)
//
// auto:   现在的默认行为 (内置盘 + 可浏览外接卷)
// custom: 用户勾选的文件夹/卷列表, **替换**默认范围
// 设置存 UserDefaults; GUI 与引擎共用同一份键。范围变更 → reloadRoots() 原地增删。

public enum ScanScope {

    public static let modeKey = "efm.scanMode"            // "auto" | "custom"
    public static let rootsKey = "efm.customRoots"        // [String]
    public static let disabledKey = "efm.disabledRoots"   // [String]

    private static let defaults = UserDefaults.standard

    public static var mode: String {
        get { defaults.string(forKey: modeKey) ?? "auto" }
        set { defaults.set(newValue, forKey: modeKey) }
    }

    public static var customRoots: [String] {
        get { defaults.stringArray(forKey: rootsKey) ?? [] }
        set { defaults.set(newValue, forKey: rootsKey) }
    }

    public static var disabledRoots: Set<String> {
        get { Set(defaults.stringArray(forKey: disabledKey) ?? []) }
        set { defaults.set(Array(newValue), forKey: disabledKey) }
    }

    /// 当前生效的扫描根集合 (custom 模式已去重/剔除失效项)
    public static func effectiveRoots() -> [VolumeRoot] {
        guard mode == "custom" else { return VolumeDiscovery.indexRoots() }
        var out: [VolumeRoot] = []
        let fm = FileManager.default
        for path in customRoots where !disabledRoots.contains(path) {
            var p = path
            while p.count > 1 && p.hasSuffix("/") { p.removeLast() }
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: p, isDirectory: &isDir), isDir.boolValue else { continue }
            // 祖先已覆盖 → 跳过; 本项覆盖已有祖先 → 替换之
            if out.contains(where: { p == $0.path || p.hasPrefix($0.path + "/") }) { continue }
            out.removeAll { $0.path.hasPrefix(p + "/") }
            out.append(VolumeRoot(path: p, name: (p as NSString).lastPathComponent))
        }
        return out
    }

    /// 切到自定义模式时的默认种子 = 当前自动模式的全部卷
    public static func defaultVolumeRoots() -> [VolumeRoot] {
        VolumeDiscovery.indexRoots()
    }
}

// MARK: - 权限探测 (设置 → 权限引导)

public enum PermissionProbe {

    /// 完全磁盘访问是否生效: ~/Library/Mail 属 FDA 专属类目,
    /// EPERM = 未授予; 能打开 = 已授予
    public static func fdaGranted() -> Bool {
        let probes = ["Library/Mail", "Library/Messages"].map {
            NSHomeDirectory() + "/" + $0
        }
        for path in probes {
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue else { continue }
            let fd = open(path, O_RDONLY | kODirectory)
            if fd >= 0 { close(fd); return true }
            if errno == EPERM || errno == EACCES { return false }
        }
        return false
    }

    /// 常见文件夹 (桌面/文稿/下载) 当前可读性 — 未授权时这些目录会被扫描跳过
    public static func standardFoldersReadable() -> (readable: [String], blocked: [String]) {
        var readable: [String] = []
        var blocked: [String] = []
        for name in ["Desktop", "Documents", "Downloads"] {
            let path = NSHomeDirectory() + "/" + name
            let fd = open(path, O_RDONLY | kODirectory)
            if fd >= 0 {
                close(fd)
                readable.append(name)
            } else {
                blocked.append(name)
            }
        }
        return (readable, blocked)
    }
}
