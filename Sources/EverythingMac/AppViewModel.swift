import SwiftUI
import AppKit
import CoreIndex

/// 界面状态: 查询防抖 → 后台搜索 → 主线程刷新; 索引状态透传
@MainActor
final class AppViewModel: ObservableObject {

    @Published var query: String = "" {
        didSet {
            if oldValue != query {
                limit = 300
                selection = []
                scheduleSearch()
            }
        }
    }
    @Published private(set) var hits: [Hit] = []
    @Published private(set) var totalMatches = 0
    @Published private(set) var truncated = false
    @Published private(set) var parseError: String?
    @Published private(set) var searchElapsed: Double = 0
    @Published private(set) var status = IndexService.Status()
    @Published var selection: Set<Hit.ID> = []
    @Published private(set) var limit = 300

    let service = IndexService()

    private var debounceTask: Task<Void, Never>?
    private var autoRefreshTask: Task<Void, Never>?
    private var searchGeneration = 0
    private var terminateObserver: NSObjectProtocol?
    private var observers: [NSObjectProtocol] = []

    init() {
        service.onStatus = { [weak self] s in
            guard let self else { return }
            let prevPending = self.status.pendingChanges
            self.status = s
            // 索引消化完一批变更 → 自动重跑当前搜索, 让结果实时跟上 (含 Finder 里的手动操作)
            if prevPending > 0 && s.pendingChanges == 0 && s.phase == .ready {
                self.scheduleAutoRefresh()
            }
        }
        service.start()

        // 退出时保存索引快照 (含 FSEvents 位点), 下次启动免重扫
        terminateObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification,
            object: nil, queue: .main
        ) { [service] _ in
            service.saveIndexNow()
        }

        // 设置页动作: 范围变更 → 原地增删; 立即重建索引
        observers.append(contentsOf: [
            NotificationCenter.default.addObserver(
                forName: .efmRootsChanged, object: nil, queue: .main
            ) { [service] _ in
                service.reloadRoots()
            },
            NotificationCenter.default.addObserver(
                forName: .efmRescanAll, object: nil, queue: .main
            ) { [service] _ in
                service.rescanAll()
            },
        ])
    }

    deinit {
        if let terminateObserver {
            NotificationCenter.default.removeObserver(terminateObserver)
        }
        observers.forEach { NotificationCenter.default.removeObserver($0) }
    }

    // MARK: 搜索

    func scheduleSearch() {
        debounceTask?.cancel()
        debounceTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 120_000_000)
            guard !Task.isCancelled else { return }
            self?.runSearch()
        }
    }

    func runSearch() {
        searchGeneration += 1
        let gen = searchGeneration
        let q = query
        let lim = limit
        let store = service.store
        Task { [weak self] in
            let result = await Task.detached(priority: .userInitiated) {
                SearchEngine.execute(q, in: store, limit: lim)
            }.value
            guard let self, !Task.isCancelled, gen == self.searchGeneration else { return }
            self.hits = result.hits
            self.totalMatches = result.total
            self.truncated = result.truncated
            self.parseError = result.parseError
            self.searchElapsed = result.elapsed
        }
    }

    func loadMore() {
        limit += 500
        runSearch()
    }

    /// 索引变更后自动重跑当前搜索 (去抖; 空查询不刷)
    func scheduleAutoRefresh(delay: UInt64 = 800_000_000) {
        guard !query.isEmpty else { return }
        autoRefreshTask?.cancel()
        autoRefreshTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: delay)
            guard !Task.isCancelled else { return }
            self?.runSearch()
        }
    }

    // MARK: 结果操作

    func hit(for id: Hit.ID) -> Hit? {
        hits.first { $0.id == id }
    }

    /// 按显示顺序取选中行 (支持多选批量操作)
    func hits(for ids: Set<Hit.ID>) -> [Hit] {
        hits.filter { ids.contains($0.id) }
    }

    func open(_ hit: Hit) {
        _ = NSWorkspace.shared.open(URL(fileURLWithPath: hit.path))
    }

    func openSelected() {
        for id in selection {
            if let hit = hit(for: id) { open(hit) }
        }
    }

    // MARK: 右键文件操作

    /// 复制文件 (写入文件 URL, 在 Finder ⌘V 即可粘贴拷贝)
    func copyFiles(_ selected: [Hit]) {
        let urls = selected.map { URL(fileURLWithPath: $0.path) }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.writeObjects(urls as [NSURL])
    }

    /// 拷贝路径 (多选每行一条)
    func copyPaths(_ selected: [Hit]) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(selected.map(\.path).joined(separator: "\n"), forType: .string)
    }

    func revealFiles(_ selected: [Hit]) {
        NSWorkspace.shared.activateFileViewerSelecting(selected.map { URL(fileURLWithPath: $0.path) })
    }

    /// 移动到… (「剪切」的可靠实现: Finder 没有公开的剪切剪贴板协议)
    func moveFiles(_ selected: [Hit]) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        panel.message = "选择将 \(selected.count) 个项目移动到的目标文件夹"
        panel.prompt = "移动"

        let handler: (NSApplication.ModalResponse) -> Void = { response in
            guard response == .OK, let dest = panel.url else { return }
            Task.detached(priority: .userInitiated) {
                var firstError: String?
                for hit in selected {
                    let src = URL(fileURLWithPath: hit.path)
                    let target = Self.availableURL(for: dest.appendingPathComponent(src.lastPathComponent))
                    do {
                        try FileManager.default.moveItem(at: src, to: target)
                    } catch {
                        firstError = firstError ?? "\(src.lastPathComponent): \(error.localizedDescription)"
                    }
                }
                await MainActor.run {
                    if let e = firstError { Self.showAlert("移动失败", e) }
                    self.scheduleAutoRefresh()   // 移动后文件仍可能匹配查询, 刷新后以新路径出现
                }
            }
        }
        if let window = NSApp.keyWindow {
            panel.beginSheetModal(for: window, completionHandler: handler)
        } else {
            handler(panel.runModal())
        }
    }

    /// 压缩为 ZIP — 与 Finder「压缩」相同的 ditto 参数, 完成后在 Finder 中选中
    func compress(_ selected: [Hit]) {
        Task.detached(priority: .userInitiated) {
            var firstError: String?
            var zipped: [URL] = []
            for hit in selected {
                let src = URL(fileURLWithPath: hit.path)
                let dst = Self.availableURL(for: src.deletingLastPathComponent()
                    .appendingPathComponent(src.lastPathComponent + ".zip"))
                let p = Process()
                p.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
                p.arguments = ["-c", "-k", "--sequesterRsrc", "--keepParent", src.path, dst.path]
                do {
                    try p.run()
                    p.waitUntilExit()
                    if p.terminationStatus != 0 {
                        firstError = firstError ?? "\(src.lastPathComponent): ditto 退出码 \(p.terminationStatus)"
                    } else {
                        zipped.append(dst)
                    }
                } catch {
                    firstError = firstError ?? "\(src.lastPathComponent): \(error.localizedDescription)"
                }
            }
            await MainActor.run {
                if let e = firstError { Self.showAlert("压缩失败", e) }
                if !zipped.isEmpty {
                    NSWorkspace.shared.activateFileViewerSelecting(zipped)
                }
                self.scheduleAutoRefresh()   // 新 zip 可能匹配当前查询
            }
        }
    }

    /// 移到废纸篓 (可恢复; 索引随后由 FSEvents 自动更新)
    func trashFiles(_ selected: [Hit]) {
        NSWorkspace.shared.recycle(selected.map { URL(fileURLWithPath: $0.path) }) { moved, err in
            Task { @MainActor in
                if let err {
                    Self.showAlert("移到废纸篓失败", err.localizedDescription)
                } else {
                    // 乐观更新: 立即从当前结果中移除
                    let gone = Set(selected.map(\.id))
                    self.hits.removeAll { gone.contains($0.id) }
                    self.totalMatches = max(0, self.totalMatches - selected.count)
                    self.selection.subtract(gone)
                }
                self.scheduleAutoRefresh(delay: 300_000_000)
            }
        }
    }

    /// 目标重名时追加序号 (Archive.zip → Archive 2.zip), 与 Finder 行为一致
    nonisolated static func availableURL(for url: URL) -> URL {
        guard FileManager.default.fileExists(atPath: url.path) else { return url }
        let base = url.deletingPathExtension().path
        let ext = url.pathExtension
        var n = 2
        while true {
            let candidate = URL(fileURLWithPath: base + " \(n)" + (ext.isEmpty ? "" : "." + ext))
            if !FileManager.default.fileExists(atPath: candidate.path) { return candidate }
            n += 1
        }
    }

    nonisolated static func showAlert(_ title: String, _ message: String) {
        let a = NSAlert()
        a.messageText = title
        a.informativeText = message
        a.runModal()
    }

    func rescanAll() {
        service.rescanAll()
    }
}
