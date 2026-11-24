import Foundation
import CoreIndex

// 轻量自测: CLT 环境无 XCTest, 用可执行目标 + 简易断言覆盖全部用例。
// 用法: CoreSelfTest   (全部通过 → 退出码 0)

var passed = 0
var failures = 0

func check(_ cond: Bool, _ name: String) {
    if cond {
        passed += 1
        print("  PASS  \(name)")
    } else {
        failures += 1
        print("  FAIL  \(name)")
    }
}

func makeEntry(
    _ name: String,
    isDir: Bool = false,
    size: UInt64 = 100,
    mtime: Double = 1000,
    ctime: Double = 900,
    symlink: Bool = false
) -> ScannedEntry {
    ScannedEntry(name: name, isDir: isDir, isSymlink: symlink,
                 size: size, mtime: mtime, ctime: ctime)
}

// MARK: 索引树

func testStoreInsertPathAndDiff() {
    print("testStoreInsertPathAndDiff")
    let store = IndexStore()
    let rootID = store.addRoot(path: "/Test")
    let dirID = store.insertChild(parent: rootID, entry: makeEntry("Docs", isDir: true))
    store.update(dirID, entry: makeEntry("Docs", isDir: true))
    let fileID = store.insertChild(parent: dirID, entry: makeEntry("a.txt", size: 5))

    check(store.path(of: dirID) == "/Test/Docs", "目录路径物化")
    check(store.path(of: fileID) == "/Test/Docs/a.txt", "文件路径物化")

    var keep = Set<UInt64>()
    let bID = store.insertChild(parent: dirID, entry: makeEntry("b.txt"))
    keep.insert(bID)
    store.removeMissingChildren(parent: dirID, keep: keep)

    check(store.path(of: fileID) == nil, "重扫 diff 删除旧条目")
    check(store.nodeKind(of: fileID) == nil, "节点已从索引移除")
    check(store.path(of: bID) == "/Test/Docs/b.txt", "新条目保留")
}

func testSweepStale() {
    print("testSweepStale")
    let store = IndexStore()
    let rootID = store.addRoot(path: "/T")                    // 旧代
    let a = store.insertChild(parent: rootID, entry: makeEntry("a"))   // 旧代
    let b = store.insertChild(parent: rootID, entry: makeEntry("b"))   // 旧代
    store.beginScan()                                          // 新一轮扫描
    store.update(rootID, entry: makeEntry("T", isDir: true))   // 根被新扫描确认
    store.update(a, entry: makeEntry("a"))                     // a 被新扫描确认; b 消失了
    store.sweepStale()

    check(store.path(of: a) == "/T/a", "本轮确认的节点保留")
    check(store.path(of: b) == nil, "未确认节点被陈旧清理")
}

func testPathResolve() {
    print("testPathResolve")
    let store = IndexStore()
    let rootID = store.addRoot(path: "/T")
    let docs = store.insertChild(parent: rootID, entry: makeEntry("Docs", isDir: true))
    check(store.resolveDirectoryNode(path: "/T/Docs", roots: store.roots) == docs, "路径 → 节点解析")
    check(store.resolveDirectoryNode(path: "/T/Missing", roots: store.roots) == rootID,
          "缺失路径回退到最深已存在目录")
}

// MARK: 查询解析与匹配

func testQueryParseAndMatch() {
    print("testQueryParseAndMatch")
    let store = IndexStore()
    let rootID = store.addRoot(path: "/Test")
    let docs = store.insertChild(parent: rootID, entry: makeEntry("Documents", isDir: true))
    let now = Date().timeIntervalSince1970
    _ = store.insertChild(parent: docs,
        entry: makeEntry("Report 2024.pdf", size: 20_000_000, mtime: now - 60))
    _ = store.insertChild(parent: docs,
        entry: makeEntry("cat.png", size: 500, mtime: now - 86400 * 30))
    _ = rootID

    check(SearchEngine.execute("report", in: store).hits.map(\.path) == ["/Test/Documents/Report 2024.pdf"],
          "子串匹配")
    check(SearchEngine.execute("*.png", in: store).hits.map(\.path) == ["/Test/Documents/cat.png"],
          "通配符匹配")
    check(SearchEngine.execute("ext:pdf size:>1mb", in: store).total == 1, "ext + size 过滤")
    check(SearchEngine.execute("dm:today", in: store).total == 1, "dm:today")
    check(SearchEngine.execute("path:documents ext:png", in: store).total == 1, "path + ext 过滤")
    check(SearchEngine.execute("size:<1mb ext:png", in: store).total == 1, "size 上限")
    check(SearchEngine.execute("\"report 2024\"", in: store).total == 1, "短语匹配")
    check(SearchEngine.execute("nomatch_xyz", in: store).total == 0, "无匹配")
    check(SearchEngine.execute("", in: store).total == 0, "空查询")
}

func testSizeParsing() {
    print("testSizeParsing")
    let q = QueryParser.parse("size:>10mb")
    if case .size(let minS, let maxS)? = q.tokens.first {
        check(minS == 10 * 1024 * 1024 + 1 && maxS == nil, "size:>10mb 解析")
    } else {
        check(false, "size:>10mb 解析")
    }
    check(QueryParser.parse("size:>abc").error != nil, "size 语法错误上报")
}

func testWildcardCaseInsensitive() {
    print("testWildcardCaseInsensitive")
    let store = IndexStore()
    let rootID = store.addRoot(path: "/T")
    _ = store.insertChild(parent: rootID, entry: makeEntry("hello.TXT"))
    check(SearchEngine.execute("*.txt", in: store).total == 1, "通配符大小写不敏感")
}

func testRegex() {
    print("testRegex")
    let store = IndexStore()
    let rootID = store.addRoot(path: "/T")
    _ = store.insertChild(parent: rootID, entry: makeEntry("foo_bar.txt"))
    _ = store.insertChild(parent: rootID, entry: makeEntry("bar.txt"))
    let r = SearchEngine.execute("regex:^foo_.*$", in: store)
    check(r.total == 1 && r.hits.first?.name == "foo_bar.txt", "regex 匹配")
}

// MARK: getattrlistbulk 实测 (集成)

func testBulkScanRealDirectory() throws {
    print("testBulkScanRealDirectory")
    let dir = NSTemporaryDirectory() + "emac_test_\(UUID().uuidString)"
    try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(atPath: dir) }
    try "hello".write(toFile: dir + "/a.txt", atomically: true, encoding: .utf8)
    try FileManager.default.createDirectory(atPath: dir + "/sub", withIntermediateDirectories: true)

    let fd = DirOpen.open(dir)
    check(fd >= 0, "打开目录")
    if fd >= 0 {
        let scanner = DirectoryScanner()
        var byName: [String: ScannedEntry] = [:]
        let count = try scanner.scan(fd: fd) { e in byName[e.name.lowercased()] = e }
        close(fd)
        check(count == 2, "批量扫描条目数 = 2")
        check(byName["a.txt"]?.size == 5, "文件大小正确 (ATTR_FILE_DATALENGTH)")
        check(byName["sub"]?.isDir == true, "目录类型正确 (ATTR_CMN_OBJTYPE)")
        check(byName["a.txt"]?.isDir == false, "文件类型正确")
        check((byName["a.txt"]?.mtime ?? 0) > 1_700_000_000, "修改时间正确 (ATTR_CMN_MODTIME)")
    }
}

func testPreserveSubtree() {
    print("testPreserveSubtree")
    let store = IndexStore()
    let rootID = store.addRoot(path: "/T")
    let dirID = store.insertChild(parent: rootID, entry: makeEntry("Protected", isDir: true))
    let f = store.insertChild(parent: dirID, entry: makeEntry("inside.txt"))
    // 新一轮扫描: 根被确认; "Protected" 打不开 (无权限) → preserveSubtree 原样保留
    store.beginScan()
    store.update(rootID, entry: makeEntry("T", isDir: true))
    store.preserveSubtree(rootID: dirID)
    store.sweepStale()
    check(store.path(of: f) == "/T/Protected/inside.txt", "无权限子树被保留 (重扫不再误删)")
    check(store.nodeKind(of: dirID) == .directory, "无权限目录节点保留")
}

// MARK: 持久化往返

func testPersistenceRoundTrip() {
    print("testPersistenceRoundTrip")
    let store = IndexStore()
    let rootID = store.addRoot(path: "/T")
    let docs = store.insertChild(parent: rootID, entry: makeEntry("Docs", isDir: true))
    _ = store.insertChild(parent: docs,
        entry: makeEntry("你好 世界.txt", size: 7, mtime: 123.5, ctime: 99.25))

    let snap = store.exportSnapshot()
    check(snap.ids.count == 3, "导出节点数")

    let url = URL(fileURLWithPath: NSTemporaryDirectory() + "efmi_\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(atPath: url.path) }
    check(IndexPersistence.save(snapshot: snap, lastEventID: 12345, to: url), "快照写出")

    guard let loaded = IndexPersistence.load(from: url) else {
        check(false, "快照读回")
        return
    }
    check(loaded.lastEventID == 12345, "FSEvents 位点保留")

    let store2 = IndexStore()
    store2.loadSnapshot(loaded.snapshot)
    let st = store2.stats()
    check(st.items == 3 && st.dirs == 2, "节点/目录数还原")
    check(store2.path(of: docs) == "/T/Docs", "路径还原")

    let r = SearchEngine.execute("你好", in: store2)
    check(r.total == 1 && r.hits.first?.path == "/T/Docs/你好 世界.txt", "中文路径与查询还原")
    check(abs((r.hits.first?.mtime ?? 0) - 123.5) < 0.001, "mtime 精度还原")

    // 加载后仍可继续写入 (id 续接)
    let newID = store2.insertChild(parent: docs, entry: makeEntry("after-load.md"))
    check(store2.path(of: newID) == "/T/Docs/after-load.md", "加载后 id 续接写入")
    check(store2.hasChangesSinceLastExport() == true, "写入后脏标记")
}

func testPersistenceCorrupt() {
    print("testPersistenceCorrupt")
    let url = URL(fileURLWithPath: NSTemporaryDirectory() + "efmi_bad_\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(atPath: url.path) }
    try? Data("garbage".utf8).write(to: url)
    check(IndexPersistence.load(from: url) == nil, "损坏文件 → 返回 nil (走全扫)")
    check(IndexPersistence.load(from: URL(fileURLWithPath: "/nonexistent-\(UUID().uuidString)")) == nil,
          "缺失文件 → 返回 nil")
}

// MARK: 运行

testStoreInsertPathAndDiff()
testSweepStale()
testPreserveSubtree()
testPathResolve()
testQueryParseAndMatch()
testSizeParsing()
testWildcardCaseInsensitive()
testRegex()
try testBulkScanRealDirectory()
testPersistenceRoundTrip()
testPersistenceCorrupt()

print("──────────────────────")
print("通过 \(passed) · 失败 \(failures)")
exit(failures == 0 ? 0 : 1)
