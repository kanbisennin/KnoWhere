import Foundation

// MARK: - 索引服务 (编排器)
//
// 完整复刻 Everything 的三段式工作流:
//   1. 全量扫描 / 快照加载 → 建立内存索引  (Everything: 直读 MFT / 加载 DB)
//   2. 持续监控 + 位点续传  → FSEvents 事件 (Everything: USN Journal)
//   3. 内存搜索             → 并行匹配, 不碰磁盘
//
// 所有索引变更都串行在 queue 上; 状态经 onStatus 在主线程回调。

public final class IndexService {

    public init() {}

    public enum Phase: String {
        case idle         = "未开始"
        case discovering  = "发现卷"
        case scanning     = "建立索引"
        case reconciling  = "同步变更"
        case ready        = "就绪"
    }

    public struct Status {
        public init() {}
        public var phase: Phase = .idle
        public var items: Int = 0
        public var dirs: Int = 0
        public var restrictedDirs: Int = 0        // 打不开的目录总数
        public var restrictedTCC: Int = 0         // EPERM: TCC 隐私保护类
        public var restrictedUnixPerms: Int = 0   // EACCES: Unix 属主/权限位 (root 目录等)
        public var currentPath: String = ""
        public var volumeLabel: String = ""
        public var startedAt: Date?
        public var elapsed: Double = 0
        public var pendingChanges: Int = 0
        public var fromCache: Bool = false
    }

    /// 打不开目录的采样: (路径, errno) — 用于诊断
    public private(set) var restrictedSamples: [(String, Int32)] = []

    /// 状态回调 (主线程)
    public var onStatus: ((Status) -> Void)?

    public let store = IndexStore()

    private let queue = DispatchQueue(label: "everything.mac.index", qos: .userInitiated)
    private let persistQueue = DispatchQueue(label: "everything.mac.persist", qos: .utility)
    private var scanner: DirectoryScanner?
    private var monitor: FSEventsMonitor?
    public private(set) var roots: [VolumeRoot] = []
    private var pending: [String: Bool] = [:]      // 目录路径 → 是否需要深扫
    private var pendingTimer: DispatchSourceTimer?
    private var periodicSaveTimer: DispatchSourceTimer?
    private var fullScanRunning = false
    private var restrictedIDs: Set<UInt64> = []   // 已确认无法读取的目录 (增量重扫直接跳过)
    private var lastPublish = 0.0
    private var lastSaveAt = 0.0
    private var lastStructuralRescanAt = 0.0
    private var deferredStructuralTimer: DispatchSourceTimer?
    private var persistDirPath = ""
    private var lastPublishedStatus: Status?
    private var statusValue = Status()

    private var dirStartTime = 0.0
    public private(set) var slowDirs: [(String, Double)] = []

    // MARK: - 公共入口

    /// 启动: 优先加载本地快照 (FSEvents 位点续传追平增量), 无快照则全量扫描
    public func start() {
        queue.async { [self] in
            ensureScanner()
            statusValue = Status()
            statusValue.phase = .discovering
            persistDirPath = IndexPersistence.defaultURL().deletingLastPathComponent().path
            publish(force: true)

            roots = ScanScope.effectiveRoots()
            Exclusions.chosenPrefixBypass = roots.map { $0.path.lowercased() }
            let cacheURL = IndexPersistence.defaultURL()

            if let saved = IndexPersistence.load(from: cacheURL) {
                let t0 = CFAbsoluteTimeGetCurrent()
                store.loadSnapshot(saved.snapshot)
                reconcileVolumeChanges(persisted: saved.snapshot.roots)

                statusValue.fromCache = true
                statusValue.phase = .ready
                refreshTotals()
                statusValue.elapsed = CFAbsoluteTimeGetCurrent() - t0
                startMonitor(paths: roots.map(\.path), sinceWhen: saved.lastEventID)
                schedulePeriodicSave()
                publish(force: true)
                // 离线期间的变更会经事件流进入 pending, 由去抖后重扫收敛
            } else {
                startMonitor(paths: roots.map(\.path), sinceWhen: nil)
                fullScanInitial()
                drainPending()          // 消化扫描期间积压的变更
                statusValue.phase = .ready
                refreshTotals()
                publish(force: true)
                saveIndexOnQueue()      // 落盘首份快照
                schedulePeriodicSave()
            }
        }
    }

    /// 手动重建索引 (重新试探全部目录, 权限变化后可恢复索引)
    public func rescanAll() {
        queue.async { [self] in
            guard !fullScanRunning else { return }
            restrictedIDs.removeAll()
            statusValue.restrictedDirs = 0
            statusValue.restrictedTCC = 0
            statusValue.restrictedUnixPerms = 0
            for info in store.roots {
                if let root = roots.first(where: { $0.path == info.path }) {
                    rescanVolume(root, retryRestricted: true)
                }
            }
            statusValue.phase = .ready
            refreshTotals()
            publish(force: true)
            saveIndexOnQueue()
        }
    }

    /// 应用扫描范围变更 (设置 → 扫描范围): 摘除已移除的根, 补扫新增的根,
    /// 并按新路径重启事件监控。无需重启应用。
    public func reloadRoots() {
        queue.async { [self] in
            guard !fullScanRunning else { return }
            let newRoots = ScanScope.effectiveRoots()
            let newPaths = Set(newRoots.map(\.path))
            for info in store.roots where !newPaths.contains(info.path) {
                store.removeVolumeRoot(nodeID: info.nodeID)
            }
            ensureScanner()
            roots = newRoots
            Exclusions.chosenPrefixBypass = newRoots.map { $0.path.lowercased() }
            for r in newRoots where store.roots.first(where: { $0.path == r.path }) == nil {
                store.beginScan()
                let rootID = store.addRoot(path: r.path)
                scanSubtree(rootID: rootID, rootPath: r.path, recursive: true, removeMissing: true)
                store.sweepStale(under: rootID)
            }
            monitor?.stop()
            monitor = nil
            if !newRoots.isEmpty {
                startMonitor(paths: newRoots.map(\.path))
            }
            statusValue.phase = .ready
            refreshTotals()
            publish(force: true)
            saveIndexOnQueue()
        }
    }

    /// 供 CLI: 同步执行全量扫描 (不启动监控); useCache 则优先加载快照
    @discardableResult
    public func scanSynchronously(paths: [String]? = nil, useCache: Bool = false, saveCache: Bool = false) -> Status {
        queue.sync { [self] in
            ensureScanner()
            statusValue = Status()
            statusValue.startedAt = Date()

            roots = paths.map { list in
                list.map { VolumeRoot(path: $0, name: ($0 as NSString).lastPathComponent) }
            } ?? ScanScope.effectiveRoots()
            Exclusions.chosenPrefixBypass = roots.map { $0.path.lowercased() }

            if useCache, let saved = IndexPersistence.load(from: IndexPersistence.defaultURL()) {
                let t0 = CFAbsoluteTimeGetCurrent()
                store.loadSnapshot(saved.snapshot)
                reconcileVolumeChanges(persisted: saved.snapshot.roots)
                statusValue.phase = .ready
                refreshTotals()
                statusValue.fromCache = true
                statusValue.elapsed = CFAbsoluteTimeGetCurrent() - t0
                return statusValue
            }

            statusValue.phase = .scanning
            fullScanInitial()
            statusValue.phase = .ready
            refreshTotals()
            statusValue.elapsed = Date().timeIntervalSince(statusValue.startedAt ?? Date())
            if saveCache {
                saveIndexOnQueue()
            }
            return statusValue
        }
    }

    /// 供 CLI: 只开监控不扫描
    public func startMonitorOnly(paths: [String], onEvent: @escaping (FSChange) -> Void) {
        queue.async { [self] in
            let m = FSEventsMonitor()
            m.onChange = { changes in
                for c in changes { onEvent(c) }
            }
            m.start(watching: paths)
            monitor = m
        }
    }

    /// 立即保存索引快照 (退出时调用; 在索引队列串行执行)
    public func saveIndexNow() {
        queue.async { [self] in
            saveIndexOnQueue()
        }
    }

    // MARK: - 持久化

    /// 须在 queue 上调用: 先落盘位点再消化变更 (宁可下次多回放, 不可漏事件)
    private func saveIndexOnQueue() {
        guard !fullScanRunning else { return }
        let lastEventID = sys_FSEventsGetCurrentEventId()
        drainPending()
        guard store.hasChangesSinceLastExport() else { return }
        let snap = store.exportSnapshot()
        let url = IndexPersistence.defaultURL()
        lastSaveAt = CFAbsoluteTimeGetCurrent()
        persistQueue.async { [self] in
            if !IndexPersistence.save(snapshot: snap, lastEventID: lastEventID, to: url) {
                try? FileManager.default.removeItem(at: url)   // 写坏删掉, 下次启动全扫
            }
        }
    }

    private func schedulePeriodicSave() {
        guard periodicSaveTimer == nil else { return }
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 300, repeating: 300)
        t.setEventHandler { [weak self] in
            guard let self else { return }
            if CFAbsoluteTimeGetCurrent() - lastSaveAt > 290 {
                saveIndexOnQueue()
            }
        }
        t.resume()
        periodicSaveTimer = t
    }

    /// 快照卷 vs 实际挂载卷对账: 卸载的卷摘除子树, 新挂的卷补扫
    private func reconcileVolumeChanges(persisted: [RootInfo]) {
        let persistedPaths = Set(persisted.map(\.path))
        let currentPaths = Set(roots.map(\.path))
        for info in store.roots where !currentPaths.contains(info.path) {
            store.removeVolumeRoot(nodeID: info.nodeID)
        }
        for root in roots where !persistedPaths.contains(root.path) {
            let rootID = store.addRoot(path: root.path)
            scanSubtree(rootID: rootID, rootPath: root.path, recursive: true, removeMissing: false)
        }
    }

    // MARK: - 全量扫描

    private func fullScanInitial() {
        store.beginScan()
        fullScanRunning = true
        statusValue.phase = .scanning
        statusValue.items = 0
        statusValue.restrictedDirs = 0
        for root in roots {
            statusValue.volumeLabel = root.path
            let rootID = store.addRoot(path: root.path)
            scanSubtree(rootID: rootID, rootPath: root.path, recursive: true, removeMissing: false)
        }
        store.sweepStale()
        fullScanRunning = false
    }

    /// 迭代式深度扫描 (栈代替递归, 防深目录爆栈)。
    /// retryRestricted=true 时重新试探已标记为不可读的目录 (用户点"重建索引" = 权限可能已变化)。
    private func scanSubtree(rootID: UInt64, rootPath: String, recursive: Bool, removeMissing: Bool, retryRestricted: Bool = false) {
        guard let scanner else { return }
        var stack: [(UInt64, String)] = [(rootID, rootPath)]
        while let (dirID, dirPath) = stack.popLast() {
            statusValue.currentPath = dirPath
            dirStartTime = CFAbsoluteTimeGetCurrent()
            if !retryRestricted, restrictedIDs.contains(dirID) {
                // 明确无法索引的目录: 静默跳过 (子树原样保留), 不计数不提示
                store.preserveSubtree(rootID: dirID)
                continue
            }
            let (fd, openErr) = DirOpen.openEx(dirPath)
            if fd < 0 {
                // 无权限: 记入忽略名单, 子树原样保留 —
                // 内容可能来自缓存或更高权限进程, 读不到 ≠ 不存在
                restrictedIDs.insert(dirID)
                store.preserveSubtree(rootID: dirID)
                statusValue.restrictedDirs += 1
                if openErr == EPERM {
                    statusValue.restrictedTCC += 1
                } else if openErr == EACCES {
                    statusValue.restrictedUnixPerms += 1
                }
                recordRestrictedSample(dirPath, openErr)
                publish()
                continue
            }
            var map = store.childIDMap(parent: dirID)
            var keep: Set<UInt64> = []
            keep.reserveCapacity(map.count)
            do {
                _ = try scanner.scan(fd: fd) { [self] entry in
                    guard !entry.name.isEmpty else { return }
                    let lower = entry.name.lowercased()
                    if entry.isDir && Exclusions.isExcludedDirName(lower) { return }

                    let id = map[lower] ?? store.insertChild(parent: dirID, entry: entry)
                    store.update(id, entry: entry)
                    map[lower] = id
                    if removeMissing { keep.insert(id) }

                    if entry.isDir && !entry.isSymlink && recursive {
                        let childPath = joinPath(dirPath, entry.name)
                        if !Exclusions.isExcludedDirPath(childPath) {
                            stack.append((id, childPath))
                        }
                    }
                }
                close(fd)
            } catch {
                close(fd)
                statusValue.restrictedDirs += 1
                publish()
                continue
            }
            if removeMissing {
                store.removeMissingChildren(parent: dirID, keep: keep)
            }
            let dirElapsed = CFAbsoluteTimeGetCurrent() - dirStartTime
            if dirElapsed > 0.05 {
                slowDirs.append((dirPath, dirElapsed))
                slowDirs.sort { $0.1 > $1.1 }
                if slowDirs.count > 20 { slowDirs.removeLast() }
            }
            publish()
        }
    }

    // MARK: - 实时变更 (USN 对位实现)

    private func startMonitor(paths: [String], sinceWhen: UInt64? = nil) {
        let m = FSEventsMonitor()
        m.onChange = { [weak self] changes in
            guard let self else { return }
            self.queue.async { self.handleChanges(changes) }
        }
        m.start(watching: paths, sinceWhen: sinceWhen)
        monitor = m
    }

    private func handleChanges(_ changes: [FSChange]) {
        var structural = false
        for change in changes {
            let f = change.flags
            if f & FSEventsFlags.historyDone != 0 { continue }
            // 自家缓存文件的写入不再回馈成重扫 (打断 保存→事件→重扫→保存 的循环)
            if change.path.hasPrefix(persistDirPath) { continue }
            if f & (FSEventsFlags.mustScanSubDirs | FSEventsFlags.userDropped |
                    FSEventsFlags.kernelDropped | FSEventsFlags.mount |
                    FSEventsFlags.unmount | FSEventsFlags.rootChanged) != 0 {
                structural = true
                continue
            }
            if Exclusions.isExcludedEventPath(change.path) { continue }
            applyItemEvent(change)
        }
        if structural && !fullScanRunning {
            // 节流: 60s 内最多一次整卷重扫; 追放历史事件时可能连续出现
            // MustScanSubDirs, 不节流会变成 30s 重扫连发 (状态栏持续跳动)
            let now = CFAbsoluteTimeGetCurrent()
            if now - lastStructuralRescanAt < 60 {
                scheduleDeferredStructuralRescan()
            } else {
                lastStructuralRescanAt = now
                runStructuralRescan()
            }
        }
        scheduleDrain()
    }

    private func runStructuralRescan() {
        for info in store.roots {
            if let root = roots.first(where: { $0.path == info.path }) {
                rescanVolume(root)
            }
        }
        statusValue.phase = .ready
        refreshTotals()
        publish(force: true)
        saveIndexOnQueue()
    }

    private func scheduleDeferredStructuralRescan() {
        guard deferredStructuralTimer == nil else { return }
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 60)
        t.setEventHandler { [weak self] in
            guard let self else { return }
            deferredStructuralTimer = nil
            let now = CFAbsoluteTimeGetCurrent()
            if now - lastStructuralRescanAt >= 60 && !fullScanRunning {
                lastStructuralRescanAt = now
                runStructuralRescan()
            }
        }
        t.resume()
        deferredStructuralTimer = t
    }

    private func applyItemEvent(_ change: FSChange) {
        let f = change.flags
        let parentPath = (change.path as NSString).deletingLastPathComponent
        if f & FSEventsFlags.itemRemoved != 0 {
            scheduleRescan(parentPath, deep: false)
        } else if f & (FSEventsFlags.itemCreated | FSEventsFlags.itemRenamed) != 0 {
            scheduleRescan(parentPath, deep: false)
            if f & FSEventsFlags.itemIsDir != 0 {
                scheduleRescan(change.path, deep: true)   // 新目录 → 深扫其子树
            }
        } else if f & (FSEventsFlags.itemModified | FSEventsFlags.itemInodeMetaMod |
                       FSEventsFlags.itemXattrMod | FSEventsFlags.itemChangeOwner) != 0 {
            if f & FSEventsFlags.itemIsDir != 0 {
                scheduleRescan(change.path, deep: false)
            } else {
                scheduleRescan(parentPath, deep: false)
            }
        }
        // 其余事件 (符号链接等) 由父目录重扫覆盖
    }

    private func scheduleRescan(_ path: String, deep: Bool) {
        pending[path] = (pending[path] ?? false) || deep
        statusValue.pendingChanges = pending.count
    }

    private func scheduleDrain() {
        guard pendingTimer == nil else { return }
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 0.4)
        t.setEventHandler { [weak self] in self?.drainPending() }
        t.resume()
        pendingTimer = t
    }

    private func drainPending() {
        pendingTimer?.cancel()
        pendingTimer = nil
        guard !pending.isEmpty else { return }
        let batch = pending
        pending = [:]
        statusValue.pendingChanges = 0
        // 小批量静默消化, 避免阶段标签高频闪烁; 只有大批量才显示"同步变更"
        let showReconciling = batch.count > 12
        if showReconciling {
            statusValue.phase = .reconciling
            publish(force: true)
        }

        for (path, deep) in batch {
            rescanPath(path, deep: deep)
        }
        statusValue.phase = .ready
        refreshTotals()
        statusValue.currentPath = ""
        publish(force: showReconciling)
    }

    /// 重扫一个目录 (single-level 或整棵子树)
    private func rescanPath(_ path: String, deep: Bool) {
        if let root = roots.first(where: { $0.path == path }) {
            rescanVolume(root)
            return
        }
        guard let nodeID = store.resolveDirectoryNode(path: path, roots: store.roots) else { return }
        scanSubtree(rootID: nodeID, rootPath: path, recursive: deep, removeMissing: true)
    }

    /// 整卷重扫: 代数推进 + 重扫 + 单卷陈旧清理
    private func rescanVolume(_ root: VolumeRoot, retryRestricted: Bool = false) {
        guard let info = store.roots.first(where: { $0.path == root.path }) else { return }
        store.beginScan()
        statusValue.phase = .scanning
        statusValue.volumeLabel = root.path
        scanSubtree(rootID: info.nodeID, rootPath: root.path, recursive: true, removeMissing: false,
                    retryRestricted: retryRestricted)
        store.sweepStale(under: info.nodeID)
    }

    // MARK: - 杂项

    private func ensureScanner() {
        if scanner == nil { scanner = DirectoryScanner() }
    }

    private func recordRestrictedSample(_ path: String, _ err: Int32) {
        guard restrictedSamples.count < 40 else { return }
        restrictedSamples.append((path, err))
    }

    private func refreshTotals() {
        let st = store.stats()
        statusValue.items = st.items
        statusValue.dirs = st.dirs
    }

    private func joinPath(_ dir: String, _ name: String) -> String {
        if dir == "/" { return "/" + name }
        return dir + "/" + name
    }

    private func publish(force: Bool = false) {
        let now = CFAbsoluteTimeGetCurrent()
        guard force || now - lastPublish > 0.15 else { return }
        lastPublish = now
        let snapshot = statusValue
        // 内容没变化就不打扰 UI (防止状态栏高频跳动)
        if let last = lastPublishedStatus, !force,
           last.phase == snapshot.phase, last.items == snapshot.items,
           last.dirs == snapshot.dirs, last.restrictedDirs == snapshot.restrictedDirs,
           last.pendingChanges == snapshot.pendingChanges,
           last.currentPath == snapshot.currentPath {
            return
        }
        lastPublishedStatus = snapshot
        DispatchQueue.main.async { [weak self] in
            self?.onStatus?(snapshot)
        }
    }
}
