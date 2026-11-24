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
    private var searchGeneration = 0
    private var terminateObserver: NSObjectProtocol?

    init() {
        service.onStatus = { [weak self] s in self?.status = s }
        service.start()

        // 退出时保存索引快照 (含 FSEvents 位点), 下次启动免重扫
        terminateObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification,
            object: nil, queue: .main
        ) { [service] _ in
            service.saveIndexNow()
        }
    }

    deinit {
        if let terminateObserver {
            NotificationCenter.default.removeObserver(terminateObserver)
        }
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

    // MARK: 结果操作

    func hit(for id: Hit.ID) -> Hit? {
        hits.first { $0.id == id }
    }

    func open(_ hit: Hit) {
        _ = NSWorkspace.shared.open(URL(fileURLWithPath: hit.path))
    }

    func reveal(_ hit: Hit) {
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: hit.path)])
    }

    func copyPath(_ hit: Hit) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(hit.path, forType: .string)
    }

    func openSelected() {
        for id in selection {
            if let hit = hit(for: id) { open(hit) }
        }
    }

    func rescanAll() {
        service.rescanAll()
    }
}
