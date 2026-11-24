import Foundation
import CoreIndex

// MARK: - IndexTool: CLI 调试与性能基准
//
//   IndexTool scan  [--path /Users/you] [--cache]    全量扫描基准 (可选缓存模式)
//   IndexTool search <query> [--path P] [-n 20] [--cache]
//   IndexTool watch [--path /] [--seconds 30]        观察 FSEvents 事件流
//   IndexTool cache [--clear]                        查看/清除索引缓存

@main
struct IndexToolMain {

    static func main() {
        let args = Array(CommandLine.arguments.dropFirst())
        let cmd = args.first ?? "help"
        let rest = Array(args.dropFirst())
        switch cmd {
        case "scan":   cmdScan(rest)
        case "search": cmdSearch(rest)
        case "watch":  cmdWatch(rest)
        case "cache":  cmdCache(rest)
        default:       printUsage()
        }
    }

    // MARK: scan

    static func cmdScan(_ args: [String]) {
        let opts = parseOptions(args, flags: ["--path", "-p"])
        let path = opts["--path"]
        let useCache = args.contains("--cache")
        if useCache {
            print("缓存模式: 有快照则加载 (~秒级), 否则全扫并保存…")
        } else {
            print("正在扫描 \(path ?? "/") — 无权限目录 (TCC) 会被跳过并计数…")
        }
        let service = IndexService()
        let status = service.scanSynchronously(paths: path.map { [$0] }, useCache: useCache, saveCache: useCache)
        let st = service.store.stats()
        print("""
        ──────────────────────────────
        索引项目   \(Fmt.count(st.items))
        目录       \(Fmt.count(st.dirs))
        无权限目录 \(Fmt.count(status.restrictedDirs)) (TCC/EPERM \(Fmt.count(status.restrictedTCC)) · 系统保护/EACCES \(Fmt.count(status.restrictedUnixPerms)))
        耗时       \(String(format: "%.2fs", status.elapsed))
        \(status.fromCache ? "缓存恢复耗时 (上方)" : "吞吐       \(String(format: "%.0f 项/秒", Double(st.items) / max(0.001, status.elapsed)))")
        峰值内存   \(String(format: "%.0f MB", peakMemoryMB()))
        ──────────────────────────────
        """)
        if !service.restrictedSamples.isEmpty {
            print("无法读取目录样例 (errno 1=EPERM/TCC, 13=EACCES/Unix权限):")
            for (p, err) in service.restrictedSamples.prefix(12) {
                print("  [errno \(err)] \(p)")
            }
        }
        let slow = service.slowDirs
        if !slow.isEmpty {
            print("最慢目录 Top-\(slow.count):")
            for (p, t) in slow {
                print(String(format: "  %.3fs  %@", t, p))
            }
        }
    }

    // MARK: search

    static func cmdSearch(_ args: [String]) {
        var queryParts: [String] = []
        var path: String? = nil
        var limit = 30
        var i = 0
        while i < args.count {
            switch args[i] {
            case "--path", "-p":
                i += 1; if i < args.count { path = args[i] }
            case "--limit", "-n":
                i += 1; if i < args.count { limit = Int(args[i]) ?? 30 }
            case "--cache":
                break   // 布尔开关, 不进查询串
            default:
                queryParts.append(args[i])
            }
            i += 1
        }
        let query = queryParts.joined(separator: " ")
        guard !query.isEmpty else { printUsage(); return }

        let useCache = args.contains("--cache")
        print(useCache ? "加载索引缓存中… (无缓存则全扫并保存)" : "建立索引中…")
        let service = IndexService()
        let bootStatus = service.scanSynchronously(paths: path.map { [$0] }, useCache: useCache, saveCache: useCache)
        let st = service.store.stats()
        if bootStatus.fromCache {
            print(String(format: "已从缓存恢复 %d 项 (耗时 %.2fs)\n", st.items, bootStatus.elapsed))
        } else {
            print("索引完成: \(Fmt.count(st.items)) 项\n")
        }

        let result = SearchEngine.execute(query, in: service.store, limit: limit)
        if let err = result.parseError {
            print("查询错误: \(err)")
            return
        }
        print(String(format: "匹配 %d 项 · 搜索耗时 %.1f ms (显示前 %d 条):",
                     result.total, result.elapsed * 1000, result.hits.count))
        for hit in result.hits {
            let suffix = hit.isDir ? "/" : ""
            print("  \(hit.path)\(suffix)  [\(hit.isDir ? "D" : "F")] \(hit.isDir ? "" : Fmt.size(hit.size)) · \(Fmt.date(hit.mtime))")
        }
    }

    // MARK: watch

    static func cmdWatch(_ args: [String]) {
        let opts = parseOptions(args, flags: ["--path", "-p", "--seconds", "-s"])
        let path = opts["--path"] ?? "/"
        let seconds = Double(opts["--seconds"] ?? "30") ?? 30
        print("监控 \(path) 的 FSEvents 事件流 (\(seconds)s)…")
        let service = IndexService()
        service.startMonitorOnly(paths: [path]) { change in
            print("  0x\(String(change.flags, radix: 16))  \(change.path)")
        }
        Thread.sleep(forTimeInterval: seconds)
        print("结束")
    }

    // MARK: cache

    static func cmdCache(_ args: [String]) {
        if args.contains("--clear") {
            IndexPersistence.clear()
            print("已清除索引缓存 (下次启动将全量重建)")
            return
        }
        let url = IndexPersistence.defaultURL()
        let fm = FileManager.default
        guard let attrs = try? fm.attributesOfItem(atPath: url.path),
              let size = attrs[.size] as? Int64,
              let mtime = attrs[.modificationDate] as? Date else {
            print("尚无索引缓存: \(url.path)")
            return
        }
        print("缓存文件  \(url.path)")
        print("大小      \(Fmt.size(UInt64(size)))")
        print("保存于    \(Fmt.date(mtime.timeIntervalSince1970))")
    }

    // MARK: 杂项

    static func parseOptions(_ args: [String], flags: [String]) -> [String: String] {
        var out: [String: String] = [:]
        var i = 0
        while i < args.count {
            if flags.contains(args[i]) {
                if i + 1 < args.count {
                    out[args[i]] = args[i + 1]
                    i += 1
                }
            }
            i += 1
        }
        return out
    }

    static func peakMemoryMB() -> Double {
        let RUSAGE_SELF: Int32 = 0
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        return Double(usage.ru_maxrss) / (1024 * 1024)
    }

    static func printUsage() {
        print("""
        Everything for Mac — 索引引擎 CLI
        用法:
          IndexTool scan  [--path /Users/you] [--cache]
          IndexTool search <查询> [--path /] [-n 20] [--cache]
          IndexTool watch [--path /] [-s 30]
          IndexTool cache [--clear]

        --cache: 优先加载本地索引快照 (无则全扫并保存)
        查询语法: 多词=AND | *.png 通配 | "短语" | ext:pdf | size:>10mb
                  dm:today | path:/Users | regex:^foo.*$
        """)
    }
}
