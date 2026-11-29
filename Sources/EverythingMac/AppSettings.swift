import SwiftUI
import CoreIndex

extension Notification.Name {
    /// 扫描范围变更 (去抖后发出) → IndexService.reloadRoots()
    static let efmRootsChanged = Notification.Name("efmRootsChanged")
    /// 请求立即重建索引 (设置页 / 权限引导)
    static let efmRescanAll = Notification.Name("efmRescanAll")
}

/// 设置持久化 (UserDefaults, 与 CoreIndex 的 ScanScope 共用键)
@MainActor
final class AppSettings: ObservableObject {

    static let shared = AppSettings()

    private let d = UserDefaults.standard
    private var rootsDebounce: Task<Void, Never>?

    @Published var mode: String {
        didSet {
            d.set(mode, forKey: ScanScope.modeKey)
            if mode == "custom", customRoots.isEmpty { seedFromVolumes() }
            postRootsChanged()
        }
    }
    @Published var customRoots: [String] {
        didSet { d.set(customRoots, forKey: ScanScope.rootsKey); postRootsChanged() }
    }
    @Published var disabledRoots: [String] {
        didSet { d.set(disabledRoots, forKey: ScanScope.disabledKey); postRootsChanged() }
    }
    /// "system" | "light" | "dark"
    @Published var appearance: String {
        didSet { d.set(appearance, forKey: "efm.appearance") }
    }

    private init() {
        d.register(defaults: [ScanScope.modeKey: "auto", "efm.appearance": "system"])
        mode = d.string(forKey: ScanScope.modeKey) ?? "auto"
        customRoots = d.stringArray(forKey: ScanScope.rootsKey) ?? []
        disabledRoots = d.stringArray(forKey: ScanScope.disabledKey) ?? []
        appearance = d.string(forKey: "efm.appearance") ?? "system"
    }

    var colorScheme: ColorScheme? {
        switch appearance {
        case "light": return .light
        case "dark":  return .dark
        default:      return nil
        }
    }

    func isEnabled(_ path: String) -> Bool { !disabledRoots.contains(path) }

    func setEnabled(_ path: String, _ on: Bool) {
        var set = Set(disabledRoots)
        if on { set.remove(path) } else { set.insert(path) }
        disabledRoots = Array(set)
    }

    func addFolders(_ paths: [String]) {
        var next = customRoots
        var set = Set(disabledRoots)
        for p in paths where !next.contains(p) {
            next.append(p)
            set.remove(p)   // 新加的默认启用
        }
        customRoots = next
    }

    func remove(_ path: String) {
        customRoots.removeAll { $0 == path }
        disabledRoots.removeAll { $0 == path }
    }

    /// 用当前自动模式的卷作为自定义列表起点
    func seedFromVolumes() {
        customRoots = ScanScope.defaultVolumeRoots().map(\.path)
    }

    func restoreAuto() { mode = "auto" }

    private func postRootsChanged() {
        rootsDebounce?.cancel()
        rootsDebounce = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 500_000_000)   // 编辑去抖, 避免连环重扫
            guard !Task.isCancelled else { return }
            NotificationCenter.default.post(name: .efmRootsChanged, object: nil)
        }
    }
}
