import SwiftUI
import AppKit
import CoreIndex

/// 设置窗口根 (Settings 场景入口)
struct SettingsRootView: View {
    let model: AppViewModel

    var body: some View {
        SettingsView(model: model)
            .environmentObject(AppSettings.shared)
            .preferredColorScheme(AppSettings.shared.colorScheme)
    }
}

/// SettingsView 的局部状态。
/// ⚠️ 用 ObservableObject 而非 @State: CLT 工具链缺 SwiftUIMacros 插件,
/// @State 是宏无法在本地编译; @Published/@StateObject 是普通属性包装器, 可编译。
final class SettingsUIState: ObservableObject {
    struct CacheInfo { var path: String; var size: String; var savedAt: String }

    @Published var fda: Bool?
    @Published var blockedFolders: [String] = []
    @Published var copied = false
    @Published var addError: String?
    @Published var cacheInfo: CacheInfo?
    @Published var confirmClear = false
}

struct SettingsView: View {
    @ObservedObject var model: AppViewModel
    @EnvironmentObject var settings: AppSettings
    @StateObject private var ui = SettingsUIState()

    var body: some View {
        TabView {
            permissionTab
                .tabItem { Label("权限", systemImage: "lock.shield") }
            scopeTab
                .tabItem { Label("扫描范围", systemImage: "folder") }
            advancedTab
                .tabItem { Label("高级", systemImage: "gearshape.2") }
            aboutTab
                .tabItem { Label("关于", systemImage: "info.circle") }
        }
        .frame(width: 580, height: 440)
        .onAppear {
            refreshPermission()
            refreshCacheInfo()
        }
    }

    // MARK: 权限

    private var permissionTab: some View {
        VStack(alignment: .leading, spacing: 14) {
            GroupBox {
                VStack(alignment: .leading, spacing: 8) {
                    statusLine(title: "完全磁盘访问 (FDA)",
                               state: ui.fda.map { $0 ? .ok("已授予") : .bad("未授予") } ?? .unknown("检测中…"))
                    statusLine(title: "桌面 / 文稿 / 下载",
                               state: ui.blockedFolders.isEmpty
                                   ? .ok("可正常索引")
                                   : .warn("被系统拦截: \(ui.blockedFolders.joined(separator: "、"))"))
                }
                .padding(6)
            }

            GroupBox("如何开启") {
                VStack(alignment: .leading, spacing: 5) {
                    Text("1. 点「打开系统设置」，进入 隐私与安全性 → 完全磁盘访问")
                    Text("2. 点 ➕，把本 App 添加进列表并勾选（App 路径可点下方按钮复制）")
                    Text("3. 回到本窗口点「重新检测」，变绿后点「重建索引并验证」")
                }
                .font(.callout)
                .padding(6)
            }

            HStack {
                Button("打开系统设置") {
                    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") {
                        NSWorkspace.shared.open(url)
                    }
                }
                Button(ui.copied ? "已复制 ✓" : "复制 App 路径") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(Bundle.main.bundlePath, forType: .string)
                    ui.copied = true
                    Task { try? await Task.sleep(nanoseconds: 1_500_000_000); ui.copied = false }
                }
                Button("重新检测") { refreshPermission() }
                Spacer()
                Button("重建索引并验证") {
                    NotificationCenter.default.post(name: .efmRescanAll, object: nil)
                }
                .buttonStyle(.borderedProminent)
                .disabled(ui.fda != true)
            }

            Text("ℹ️ 照片图库受系统单独保护，完全磁盘访问也无法读取，已主动从索引排除——不影响其余内容的完整性。")
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer()
        }
        .padding(16)
    }

    private enum LineState { case ok(String), bad(String), warn(String), unknown(String) }

    private func statusLine(title: String, state: LineState) -> some View {
        HStack(spacing: 8) {
            switch state {
            case .ok:      Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
            case .bad:     Image(systemName: "xmark.circle.fill").foregroundStyle(.red)
            case .warn:    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            case .unknown: Image(systemName: "questionmark.circle").foregroundStyle(.secondary)
            }
            Text(title)
            Spacer()
            Text(stateText(state)).foregroundStyle(.secondary)
        }
    }
    private func stateText(_ s: LineState) -> String {
        switch s { case .ok(let t), .bad(let t), .warn(let t), .unknown(let t): return t }
    }

    private func refreshPermission() {
        DispatchQueue.global(qos: .userInitiated).async {
            let granted = PermissionProbe.fdaGranted()
            let blocked = PermissionProbe.standardFoldersReadable().blocked
            DispatchQueue.main.async {
                ui.fda = granted
                ui.blockedFolders = blocked
            }
        }
    }

    // MARK: 扫描范围

    private var scopeTab: some View {
        VStack(alignment: .leading, spacing: 12) {
            Picker("扫描范围", selection: $settings.mode) {
                Text("自动 — 内置磁盘与外接卷").tag("auto")
                Text("自定义 — 只索引下列文件夹").tag("custom")
            }
            .pickerStyle(.radioGroup)

            if settings.mode == "custom" {
                if settings.customRoots.isEmpty {
                    ContentUnavailableCompat(title: "尚未添加文件夹",
                                             subtitle: "点「添加文件夹」选择一个或多个需要索引的目录")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    List {
                        ForEach(settings.customRoots, id: \.self) { path in
                            HStack(spacing: 8) {
                                Image(systemName: "folder.fill").foregroundStyle(.tint)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text((path as NSString).lastPathComponent)
                                    Text(path)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                }
                                Spacer()
                                Toggle("", isOn: Binding(
                                    get: { settings.isEnabled(path) },
                                    set: { settings.setEnabled(path, $0) }))
                                    .labelsHidden()
                                Button {
                                    settings.remove(path)
                                } label: { Image(systemName: "minus.circle") }
                                .buttonStyle(.plain)
                                .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .frame(maxHeight: .infinity)
                }

                HStack {
                    Button("添加文件夹…") { addFolders() }
                    Button("用当前磁盘卷填充") { settings.seedFromVolumes() }
                    Spacer()
                }
                if let addError = ui.addError {
                    Text(addError).font(.caption).foregroundStyle(.orange)
                }
                Text("提示：范围为「替换」语义——只有列表中的文件夹会被索引；勾选、添加、删除后约 1 秒自动生效。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    Text("自动模式当前包含：")
                    ForEach(ScanScope.defaultVolumeRoots(), id: \.path) { r in
                        HStack(spacing: 6) {
                            Image(systemName: "internaldrive")
                            Text("\(r.name)  —  \(r.path)")
                                .font(.callout)
                        }
                    }
                    Text("切换到「自定义」可只索引指定文件夹（例如仅项目目录），索引更快、内存更省。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                }
            }
        }
        .padding(16)
    }

    private func addFolders() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.canCreateDirectories = false
        panel.prompt = "添加"
        panel.message = "选择需要建立索引的文件夹（可多选）"
        guard panel.runModal() == .OK else { return }
        let paths = panel.urls.map(\.path)
        guard !paths.isEmpty else { return }
        // 嵌套检查: 互为父子的根会互相覆盖 (子目录被跳过)
        let existing = settings.customRoots + paths
        var notes: Set<String> = []
        for a in existing {
            for b in existing where a != b && b.hasPrefix(a + "/") {
                notes.insert("\((b as NSString).lastPathComponent) 位于 \((a as NSString).lastPathComponent) 内，将自动跳过")
            }
        }
        ui.addError = notes.isEmpty ? nil : notes.joined(separator: "；")
        settings.addFolders(paths)
    }

    // MARK: 高级

    private var advancedTab: some View {
        VStack(alignment: .leading, spacing: 14) {
            GroupBox("外观") {
                Picker("界面模式", selection: $settings.appearance) {
                    Text("跟随系统").tag("system")
                    Text("浅色").tag("light")
                    Text("深色").tag("dark")
                }
                .pickerStyle(.segmented)
                .padding(6)
            }

            GroupBox("索引") {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Button("立即重建索引") {
                            NotificationCenter.default.post(name: .efmRescanAll, object: nil)
                        }
                        Text("重新试探所有目录（含之前跳过的无权限目录），权限变化后用它补全")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Divider()
                    if let cacheInfo = ui.cacheInfo {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("索引缓存: \(cacheInfo.size) · 保存于 \(cacheInfo.savedAt)")
                            Text(cacheInfo.path)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                        }
                        HStack {
                            Button("在 Finder 中显示") {
                                NSWorkspace.shared.activateFileViewerSelecting(
                                    [URL(fileURLWithPath: cacheInfo.path)])
                            }
                            Button("清除缓存", role: .destructive) { ui.confirmClear = true }
                            Button("刷新大小") { refreshCacheInfo() }
                        }
                    } else {
                        Text("尚无索引缓存（首次全量扫描后生成）")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Button("刷新") { refreshCacheInfo() }
                    }
                }
                .padding(6)
            }

            GroupBox("支持") {
                VStack(alignment: .leading, spacing: 6) {
                    Button("导出诊断信息…") { exportDiagnostics() }
                    Text("包含版本、权限状态、扫描范围、索引统计等纯文本信息，便于排查问题时提供。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(6)
            }
            Spacer()
        }
        .padding(16)
        .alert("清除索引缓存？", isPresented: $ui.confirmClear) {
            Button("取消", role: .cancel) { }
            Button("清除", role: .destructive) {
                IndexPersistence.clear()
                refreshCacheInfo()
            }
        } message: {
            Text("下次启动应用时将全量重新扫描（约 30 秒）。当前已加载的索引不受影响。")
        }
    }

    // MARK: 关于

    private var aboutTab: some View {
        VStack(spacing: 12) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 48, weight: .light))
                .foregroundStyle(.tint)
            Text("Everything for Mac")
                .font(.title2.bold())
            Text("版本 \(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "—")")
                .foregroundStyle(.secondary)
            Divider().frame(width: 240)
            VStack(alignment: .leading, spacing: 6) {
                LabeledContent("数据目录") {
                    HStack(spacing: 6) {
                        Text(dataDir.path)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                        Button("打开") { NSWorkspace.shared.open(dataDir) }
                    }
                }
                LabeledContent("当前索引") {
                    Text("\(Fmt.count(model.status.items)) 项 / \(Fmt.count(model.status.dirs)) 个目录")
                        .foregroundStyle(.secondary)
                }
            }
            .frame(width: 480, alignment: .leading)
            Text("索引磁盘上文件名的内存数据库：批量扫描 + FSEvents 实时追踪 + 快照秒开。\n引擎与界面零第三方依赖。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Spacer()
        }
        .padding(20)
    }

    private var dataDir: URL {
        IndexPersistence.defaultURL().deletingLastPathComponent()
    }

    // MARK: 动作

    private func refreshCacheInfo() {
        let url = IndexPersistence.defaultURL()
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attrs[.size] as? Int64,
              let mtime = attrs[.modificationDate] as? Date else {
            ui.cacheInfo = nil
            return
        }
        ui.cacheInfo = SettingsUIState.CacheInfo(path: url.path, size: Fmt.size(UInt64(size)),
                                                 savedAt: Fmt.date(mtime.timeIntervalSince1970))
    }

    private func exportDiagnostics() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "everything-diagnostic.txt"
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }

        var lines: [String] = []
        let v = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        lines.append("Everything for Mac \(v) — 诊断信息 \(Fmt.date(Date().timeIntervalSince1970))")
        lines.append("系统: \(ProcessInfo.processInfo.operatingSystemVersionString)")
        lines.append("完全磁盘访问: \(PermissionProbe.fdaGranted() ? "已授予" : "未授予")")
        let folders = PermissionProbe.standardFoldersReadable()
        lines.append("常见文件夹可读: \(folders.readable.joined(separator: ", "))"
            + (folders.blocked.isEmpty ? "" : " | 被拦截: \(folders.blocked.joined(separator: ", "))"))
        lines.append("扫描模式: \(settings.mode)")
        if settings.mode == "custom" {
            lines.append("自定义根: " + settings.customRoots
                .map { settings.isEnabled($0) ? $0 : "[停用] \($0)" }
                .joined(separator: ", "))
        }
        let st = model.service.store.stats()
        lines.append("索引: \(st.items) 项 / \(st.dirs) 个目录")
        lines.append("扫描根: \(model.service.roots.map(\.path).joined(separator: ", "))")
        lines.append("阶段: \(model.status.phase.rawValue) · 待同步 \(model.status.pendingChanges)")
        lines.append("缓存: \(ui.cacheInfo?.path ?? "无")")
        lines.append("App 路径: \(Bundle.main.bundlePath)")

        try? lines.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
    }
}

/// macOS 13 兼容的占位视图 (ContentUnavailableView 是 14+)
struct ContentUnavailableCompat: View {
    let title: String
    let subtitle: String

    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: "folder.badge.plus")
                .font(.system(size: 32, weight: .light))
                .foregroundStyle(.quaternary)
            Text(title).foregroundStyle(.secondary)
            Text(subtitle).font(.caption).foregroundStyle(.tertiary)
        }
    }
}
