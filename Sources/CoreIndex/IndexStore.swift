import Foundation

// MARK: - 内存索引
//
// Everything 用 "FileReferenceNumber → 父引用号 + 名称" 建 MFT 树;
// 这里用等价的内存树: 节点 id → 父 id + 名称, 由遍历顺序建立父子关系
// (对 APFS firmlink / 挂载点天然免疫, 不依赖卷内 inode 语义)。
// 所有访问单锁保护; 扫描按批次加锁, 搜索可在扫描间隙插入执行。

public enum NodeKind: UInt8 {
    case file = 0
    case directory = 1
    case symlink = 2
    case other = 3
}

struct Node {
    var id: UInt64 = 0
    var parentID: UInt64 = 0            // 0 = 卷根
    var name: String = ""
    var lowerName: String? = nil        // == name.lowercased(); 与 name 相同时存 nil 省内存
    var kind: NodeKind = .file
    var size: UInt64 = 0
    var mtime: Double = 0
    var ctime: Double = 0
    var epoch: UInt32 = 0               // 最后一次被扫描确认的代数, 用于陈旧清理

    var lowercasedName: String { lowerName ?? name }
}

public struct RootInfo {
    public let nodeID: UInt64
    public let path: String             // 如 "/" 或 "/Volumes/Backup"
}

/// 搜索结果行
public struct Hit: Identifiable {
    public var id: String { path }
    public let nodeID: UInt64
    public let name: String
    public let path: String
    public let isDir: Bool
    public let isSymlink: Bool
    public let size: UInt64
    public let mtime: Double
}

public final class IndexStore {

    public init() {}

    private let lock = NSLock()
    private var nodes: [UInt64: Node] = [:]
    private var children: [UInt64: [UInt64]] = [:]
    private var allIDs: ContiguousArray<UInt64> = []
    private var removedIDs: Set<UInt64> = []
    private var rootPaths: [UInt64: String] = [:]   // 根节点 id → 挂载路径
    private var nextID: UInt64 = 1

    private(set) var epoch: UInt32 = 1
    public private(set) var roots: [RootInfo] = []

    // 搜索镜像: 紧凑行数组, 脏标记惰性重建。
    // 稳态下搜索 = 对连续数组的多核并行匹配, 无锁无哈希查找。
    // 重建时生成新数组再整体替换 (COW), 已发出的旧快照对读方始终安全。
    struct SearchRow {
        let id: UInt64
        let name: String
        let kind: NodeKind
        let size: UInt64
        let mtime: Double
        let ctime: Double
    }
    private var mirror: ContiguousArray<SearchRow> = []
    private var mirrorDirty = true
    private var mutatedSinceExport = true

    /// 自上次导出快照后是否有变更 (用于跳过无意义的重复保存)
    public func hasChangesSinceLastExport() -> Bool { mutatedSinceExport }

    // MARK: - 持久化导出 / 恢复

    /// 列式快照 (名字编码进字节池; children 表不导出, 加载时按 parentID 重建)
    public struct ExportedSnapshot {
        public var roots: [RootInfo]
        public var nextID: UInt64
        public var ids: [UInt64]
        public var parentIDs: [UInt64]
        public var kinds: [UInt8]
        public var sizes: [UInt64]
        public var mtimes: [Double]
        public var ctimes: [Double]
        public var nameBytes: [UInt8]
        public var nameLengths: [UInt32]
    }

    public func exportSnapshot() -> ExportedSnapshot {
        lock.lock(); defer { lock.unlock() }
        let count = nodes.count
        var ids = [UInt64](); ids.reserveCapacity(count)
        var parentIDs = [UInt64](); parentIDs.reserveCapacity(count)
        var kinds = [UInt8](); kinds.reserveCapacity(count)
        var sizes = [UInt64](); sizes.reserveCapacity(count)
        var mtimes = [Double](); mtimes.reserveCapacity(count)
        var ctimes = [Double](); ctimes.reserveCapacity(count)
        var nameLengths = [UInt32](); nameLengths.reserveCapacity(count)
        var nameBytes = [UInt8](); nameBytes.reserveCapacity(count * 24)

        for n in nodes.values {
            ids.append(n.id)
            parentIDs.append(n.parentID)
            kinds.append(n.kind.rawValue)
            sizes.append(n.size)
            mtimes.append(n.mtime)
            ctimes.append(n.ctime)
            nameLengths.append(UInt32(n.name.utf8.count))
            // UTF8View 的 withContiguousStorageIfAvailable 可能返回 nil (stdlib 怪癖),
            // 必须回退到逐字节追加, 否则名字字节池会整体缺失
            if n.name.utf8.withContiguousStorageIfAvailable({ nameBytes.append(contentsOf: $0) }) == nil {
                nameBytes.append(contentsOf: n.name.utf8)
            }
        }
        mutatedSinceExport = false
        return ExportedSnapshot(roots: roots, nextID: nextID,
                                ids: ids, parentIDs: parentIDs, kinds: kinds,
                                sizes: sizes, mtimes: mtimes, ctimes: ctimes,
                                nameBytes: nameBytes, nameLengths: nameLengths)
    }

    /// 用持久化快照整体恢复 (epoch 重置为 1, 视为全部已确认)
    public func loadSnapshot(_ s: ExportedSnapshot) {
        lock.lock(); defer { lock.unlock() }
        nodes.removeAll(keepingCapacity: false)
        children.removeAll(keepingCapacity: false)
        allIDs.removeAll(keepingCapacity: false)
        removedIDs.removeAll(keepingCapacity: false)
        rootPaths.removeAll(keepingCapacity: false)
        roots.removeAll(keepingCapacity: false)

        nextID = s.nextID
        epoch = 1
        var nameOffset = 0
        for i in 0..<s.ids.count {
            var n = Node()
            n.id = s.ids[i]
            n.parentID = s.parentIDs[i]
            n.kind = NodeKind(rawValue: s.kinds[i]) ?? .file
            n.size = s.sizes[i]
            n.mtime = s.mtimes[i]
            n.ctime = s.ctimes[i]
            n.epoch = 1
            let len = Int(s.nameLengths[i])
            let end = nameOffset + len
            n.name = String(decoding: s.nameBytes[nameOffset..<min(end, s.nameBytes.count)], as: UTF8.self)
            nameOffset = end
            let lower = n.name.lowercased()
            n.lowerName = lower == n.name ? nil : lower
            nodes[n.id] = n
            if n.parentID != 0 {
                children[n.parentID, default: []].append(n.id)
            }
            allIDs.append(n.id)
        }
        for r in s.roots {
            rootPaths[r.nodeID] = r.path
            roots.append(r)
        }
        mirrorDirty = true
        mutatedSinceExport = false     // 加载后与磁盘一致, 无需立即重存
    }

    /// 摘除一个卷根及其整棵子树 (卷被卸载 / 快照中的卷已不存在)
    public func removeVolumeRoot(nodeID: UInt64) {
        lock.lock(); defer { lock.unlock() }
        removeSubtreeLocked(nodeID)
        rootPaths[nodeID] = nil
        roots.removeAll { $0.nodeID == nodeID }
        markMirrorDirty()
    }

    /// 把子树全部标记为"本轮已确认" (不读取内容)。
    /// 用于重扫时打不开的目录 (TCC 无权限): 其内容可能来自缓存/更高权限进程,
    /// 读不到 ≠ 不存在, 必须原样保留, 否则会被陈旧清理误删。
    public func preserveSubtree(rootID: UInt64) {
        lock.lock(); defer { lock.unlock() }
        var queue: [UInt64] = [rootID]
        while let id = queue.popLast() {
            if nodes[id] != nil {
                nodes[id]?.epoch = epoch
                queue.append(contentsOf: children[id] ?? [])
            }
        }
    }

    // MARK: - 统计

    public func stats() -> (items: Int, dirs: Int) {
        lock.lock(); defer { lock.unlock() }
        return (nodes.count, children.count)
    }

    /// 取搜索快照 (脏时重建; 返回后在无锁状态下可安全并行读取)
    func searchRows() -> ContiguousArray<SearchRow> {
        lock.lock(); defer { lock.unlock() }
        if mirrorDirty {
            var fresh = ContiguousArray<SearchRow>()
            fresh.reserveCapacity(nodes.count)
            for n in nodes.values {
                fresh.append(SearchRow(id: n.id, name: n.name, kind: n.kind,
                                       size: n.size, mtime: n.mtime, ctime: n.ctime))
            }
            mirror = fresh
            mirrorDirty = false
        }
        return mirror
    }

    private func markMirrorDirty() {
        mirrorDirty = true
        mutatedSinceExport = true
    }

    // MARK: - 扫描期 API

    /// 开启新一轮代数: 本轮扫描确认过的节点保留, 其余视为已删除
    public func beginScan() {
        lock.lock(); epoch &+= 1; lock.unlock()
    }

    @discardableResult
    public func addRoot(path: String) -> UInt64 {
        lock.lock(); defer { lock.unlock() }
        let id = nextID; nextID &+= 1
        var n = Node()
        n.id = id
        n.parentID = 0
        let last = (path as NSString).lastPathComponent
        n.name = last.isEmpty ? "/" : last
        n.kind = .directory
        n.epoch = epoch
        nodes[id] = n
        children[id] = []
        allIDs.append(id)
        rootPaths[id] = path
        roots.append(RootInfo(nodeID: id, path: path))
        markMirrorDirty()
        return id
    }

    /// 某目录现有子节点的 "小写名 → id" 映射 (扫描器每个目录取一次, 均摊 O(1) 查找)
    func childIDMap(parent: UInt64) -> [String: UInt64] {
        lock.lock(); defer { lock.unlock() }
        var m: [String: UInt64] = [:]
        for cid in children[parent] ?? [] {
            if let n = nodes[cid], n.parentID == parent {
                m[n.lowercasedName] = cid
            }
        }
        return m
    }

    public func insertChild(parent: UInt64, entry: ScannedEntry) -> UInt64 {
        lock.lock(); defer { lock.unlock() }
        let id = nextID; nextID &+= 1
        var n = Node()
        n.id = id
        n.parentID = parent
        n.name = entry.name
        let lower = entry.name.lowercased()
        n.lowerName = lower == entry.name ? nil : lower
        n.kind = entry.isDir ? .directory : (entry.isSymlink ? .symlink : .file)
        n.size = entry.size
        n.mtime = entry.mtime
        n.ctime = entry.ctime
        n.epoch = epoch
        nodes[id] = n
        children[parent, default: []].append(id)
        children[id] = entry.isDir ? [] : nil
        allIDs.append(id)
        markMirrorDirty()
        return id
    }

    /// 更新节点; 仅在字段变化时写回, epoch 始终刷新 (陈旧清理依据)
    public func update(_ id: UInt64, entry: ScannedEntry) {
        lock.lock(); defer { lock.unlock() }
        guard var n = nodes[id] else { return }
        let newKind: NodeKind = entry.isDir ? .directory : (entry.isSymlink ? .symlink : .file)
        if n.kind == .directory && newKind != .directory {
            // 目录变文件: 子树已随 rescan diff 清理, 这里释放空 children 槽位
            if children[id]?.isEmpty == true { children[id] = nil }
        }
        if newKind == .directory && n.kind != .directory {
            children[id] = []
        }
        if n.size != entry.size || n.mtime != entry.mtime || n.kind != newKind {
            n.size = entry.size
            n.mtime = entry.mtime
            n.kind = newKind
        }
        n.epoch = epoch
        nodes[id] = n
        markMirrorDirty()
    }

    /// 目录重扫后: 删除本次列表中不存在的子节点 (含整棵子树)
    public func removeMissingChildren(parent: UInt64, keep: Set<UInt64>) {
        lock.lock(); defer { lock.unlock() }
        markMirrorDirty()
        guard let kids = children[parent] else { return }
        for cid in kids where !keep.contains(cid) {
            removeSubtreeLocked(cid)
        }
        compactIfNeededLocked()
    }

    /// 全量扫描收尾: 平铺清理本轮未被确认的节点。
    /// (被删目录的成员本身也必然是陈旧的, 因此无需级联; 平铺方式可避免
    ///  误伤 "父节点陈旧但子节点已被 FSEvents 刷新" 的交错情形)
    public func sweepStale() {
        lock.lock(); defer { lock.unlock() }
        markMirrorDirty()
        let stale = allIDs.filter { id in
            !removedIDs.contains(id) && nodes[id].map { $0.epoch != epoch } == true
        }
        for id in stale { removeNodeLocked(id) }
        compactIfNeededLocked()
    }

    /// 单卷重扫收尾: 只清理该卷根之下未被本轮确认的节点
    public func sweepStale(under rootID: UInt64) {
        lock.lock(); defer { lock.unlock() }
        markMirrorDirty()
        var queue: [UInt64] = [rootID]
        var stale: [UInt64] = []
        while let id = queue.popLast() {
            if let n = nodes[id], n.epoch != epoch { stale.append(id) }
            queue.append(contentsOf: children[id] ?? [])
        }
        for id in stale { removeNodeLocked(id) }
        compactIfNeededLocked()
    }

    // MARK: - 路径

    public func path(of id: UInt64) -> String? {
        lock.lock(); defer { lock.unlock() }
        return pathLocked(id)
    }

    /// 把文件系统路径解析为索引节点 id (逐段沿子表匹配); 找不到时返回最深已存在的目录节点。
    /// 用于把 FSEvents 事件路径映射回内存索引。
    public func resolveDirectoryNode(path: String, roots: [RootInfo]) -> UInt64? {
        lock.lock(); defer { lock.unlock() }
        guard let root = roots.first(where: {
            path == $0.path || path.hasPrefix($0.path == "/" ? "/" : $0.path + "/")
        }) else { return nil }

        var currentNode = root.nodeID
        if path == root.path {
            return nodes[currentNode]?.kind == .directory ? currentNode : nil
        }
        let rel = String(path.dropFirst(root.path == "/" ? 1 : root.path.count + 1))
        for component in rel.split(separator: "/") {
            let lower = component.lowercased()
            var found: UInt64? = nil
            for cid in children[currentNode] ?? [] {
                if let n = nodes[cid], n.parentID == currentNode, n.lowercasedName == lower {
                    found = cid
                    break
                }
            }
            guard let childID = found else { break }
            currentNode = childID
        }
        return nodes[currentNode]?.kind == .directory ? currentNode : nil
    }

    public func nodeKind(of id: UInt64) -> NodeKind? {
        lock.lock(); defer { lock.unlock() }
        return nodes[id]?.kind
    }

    private func pathLocked(_ id: UInt64) -> String? {
        guard var n = nodes[id] else { return nil }
        if let rootPath = rootPaths[id] { return rootPath }
        var parts: [String] = []
        var cur = id
        var guardCounter = 0
        while n.parentID != 0 {
            parts.append(n.name)
            cur = n.parentID
            if let rootPath = rootPaths[cur] {
                let rel = parts.reversed().joined(separator: "/")
                return rootPath == "/" ? "/" + rel : rootPath + "/" + rel
            }
            guard let next = nodes[cur] else { return nil }
            n = next
            guardCounter += 1
            if guardCounter > 512 { return nil }   // 防御环
        }
        // 父链顶层应是卷根
        guard let rootPath = rootPaths[cur] else { return nil }
        let rel = parts.reversed().joined(separator: "/")
        return rootPath == "/" ? "/" + rel : rootPath + "/" + rel
    }

    // MARK: - 搜索上下文 (搜索期间持锁一次, 内部免锁访问)

    func withSearch<T>(_ body: (SearchContext) -> T) -> T {
        lock.lock(); defer { lock.unlock() }
        return body(SearchContext(store: self))
    }

    struct SearchContext {
        fileprivate let store: IndexStore

        /// 遍历全部存活节点; body 返回 false 提前结束
        /// (直接迭代字典 values, 免去逐 id 哈希查找; 已删除节点不在字典中)
        func forEach(_ body: (Node) -> Bool) {
            for n in store.nodes.values {
                if !body(n) { return }
            }
        }

        func path(of id: UInt64) -> String? { store.pathLocked(id) }

        /// 路径中是否包含子串 (大小写不敏感; 逐段比对, 避免整串构造)
        func pathContains(_ id: UInt64, needleLower: String) -> Bool {
            guard var n = store.nodes[id] else { return false }
            var cur = id
            var guardCounter = 0
            while true {
                if n.lowercasedName.contains(needleLower) { return true }
                if n.parentID == 0 { break }
                cur = n.parentID
                guard let next = store.nodes[cur] else { return false }
                n = next
                guardCounter += 1
                if guardCounter > 512 { return false }
            }
            if let rootPath = store.rootPaths[cur], rootPath.lowercased().contains(needleLower) {
                return true
            }
            return false
        }

        func totalCount() -> Int { store.nodes.count }
    }

    // MARK: - 内部

    /// 须持锁调用 — 级联删除子树 (用于重扫 diff: 列表里没有 = 文件系统里也没有)
    private func removeSubtreeLocked(_ id: UInt64) {
        var stack: [UInt64] = [id]
        while let cur = stack.popLast() {
            guard let n = nodes[cur] else { continue }
            stack.append(contentsOf: children[cur] ?? [])
            nodes[cur] = nil
            children[cur] = nil
            removedIDs.insert(cur)
            if n.parentID != 0, let siblings = children[n.parentID] {
                children[n.parentID] = siblings.filter { $0 != cur }
            }
        }
    }

    /// 须持锁调用 — 平铺删除单个节点 (用于陈旧清理, 不级联)
    private func removeNodeLocked(_ id: UInt64) {
        guard let n = nodes[id] else { return }
        nodes[id] = nil
        children[id] = nil
        removedIDs.insert(id)
        if n.parentID != 0, let siblings = children[n.parentID] {
            children[n.parentID] = siblings.filter { $0 != id }
        }
    }

    /// 须持锁调用
    private func compactIfNeededLocked() {
        guard removedIDs.count > max(10_000, allIDs.count / 3) else { return }
        allIDs.removeAll(keepingCapacity: true)
        for id in nodes.keys { allIDs.append(id) }
        removedIDs.removeAll(keepingCapacity: false)
    }
}
