import Foundation

// MARK: - 搜索引擎
//
// Everything 的思路: 全内存线性匹配文件名, 输入即出结果。
// 支持的查询语法 (Everything 子集):
//   多个词 = AND           "my file"   短语
//   *.png  ?通配符          path:/Users 只匹配路径
//   ext:pdf                size:>10mb / size:<1.5g / size:=100kb
//   dm:today|yesterday|thisweek|thismonth|thisyear|>2024-01-01 ...
//   dc: 同 dm (创建时间)     regex:^foo.*\.pdf$

public enum SortOrder {
    case nameAsc
    case sizeDesc
    case mtimeDesc
}

public struct ParsedQuery {
    public enum Token {
        case substring(String)              // 已小写
        case wildcard(NSRegularExpression)  // 对名全串匹配 (编译期 caseInsensitive)
        case regex(NSRegularExpression)     // 对原始名匹配
        case pathSubstring(String)          // 已小写, 对整条路径
        case ext(String)                    // 已小写
        case size(min: UInt64?, max: UInt64?)
        case mtime(min: Double?, max: Double?)
        case ctime(min: Double?, max: Double?)
    }
    public var tokens: [Token] = []
    public var error: String?
}

public struct SearchResult {
    public var hits: [Hit] = []
    public var total = 0
    public var truncated = false
    public var parseError: String?
    public var elapsed: Double = 0
}

public enum QueryParser {

    public static func parse(_ raw: String) -> ParsedQuery {
        var q = ParsedQuery()
        for rawToken in tokenize(raw) {
            let token = rawToken
            if token.isEmpty { continue }
            let lower = token.lowercased()

            if lower.hasPrefix("path:") {
                let v = String(token.dropFirst(5))
                if v.isEmpty { q.error = "path: 后缺少内容"; continue }
                q.tokens.append(.pathSubstring(v.lowercased()))
            } else if lower.hasPrefix("ext:") {
                let v = String(token.dropFirst(4)).lowercased()
                if v.isEmpty { q.error = "ext: 后缺少扩展名"; continue }
                q.tokens.append(.ext(v.hasPrefix(".") ? String(v.dropFirst()) : v))
            } else if lower.hasPrefix("size:") {
                let (range, err) = parseSize(String(token.dropFirst(5)))
                if let range { q.tokens.append(.size(min: range.min, max: range.max)) }
                else { q.error = "size: \(err ?? "无效")" }
            } else if lower.hasPrefix("dm:") {
                let (range, err) = parseDate(String(token.dropFirst(3)))
                if let range { q.tokens.append(.mtime(min: range.min, max: range.max)) }
                else { q.error = "dm: \(err ?? "无效")" }
            } else if lower.hasPrefix("dc:") {
                let (range, err) = parseDate(String(token.dropFirst(3)))
                if let range { q.tokens.append(.ctime(min: range.min, max: range.max)) }
                else { q.error = "dc: \(err ?? "无效")" }
            } else if lower.hasPrefix("regex:") {
                let pattern = String(token.dropFirst(6))
                if let re = try? NSRegularExpression(pattern: pattern, options: []) {
                    q.tokens.append(.regex(re))
                } else {
                    q.error = "regex: 无效表达式"
                }
            } else if token.contains("*") || token.contains("?") {
                // 快路径: "*.ext" 形式等价于 ext 过滤, 免去逐行正则
                let rest = token.dropFirst(2)
                if token.hasPrefix("*.") && !rest.contains("*") && !rest.contains("?") {
                    q.tokens.append(.ext(String(rest).lowercased()))
                } else if let re = wildcardRegex(lower) {
                    q.tokens.append(.wildcard(re))
                } else {
                    q.error = "通配符无效"
                }
            } else {
                q.tokens.append(.substring(lower))
            }
        }
        return q
    }

    // MARK: 词法

    private static func tokenize(_ s: String) -> [String] {
        var out: [String] = []
        var cur = ""
        var inQuote = false
        for ch in s {
            if ch == "\"" { inQuote.toggle(); continue }
            if ch == " " && !inQuote {
                if !cur.isEmpty { out.append(cur); cur = "" }
            } else {
                cur.append(ch)
            }
        }
        if !cur.isEmpty { out.append(cur) }
        return out
    }

    private static func wildcardRegex(_ patternLower: String) -> NSRegularExpression? {
        var re = "^"
        for ch in patternLower {
            switch ch {
            case "*": re += ".*"
            case "?": re += "."
            default:
                let scalars = String(ch)
                if regexMeta.contains(ch) { re += "\\" + scalars }
                else { re += scalars }
            }
        }
        re += "$"
        return try? NSRegularExpression(pattern: re, options: [.caseInsensitive])
    }
    private static let regexMeta: Set<Character> = [".", "+", "(", ")", "[", "]", "{", "}", "^", "$", "|", "\\"]

    // MARK: size / date

    struct Range0 { var min: UInt64?; var max: UInt64? }
    struct DateRange { var min: Double?; var max: Double? }

    private static func parseSize(_ s: String) -> (Range0?, String?) {
        // 形如 >10mb, <1.5g, =100kb, 1024
        let pattern = "^(>=|<=|>|<|=)?\\s*([0-9.]+)\\s*(b|kb|k|mb|m|gb|g|tb|t)?$"
        guard let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
              let m = re.firstMatch(in: s, options: [], range: NSRange(s.startIndex..., in: s)),
              m.numberOfRanges >= 3,
              let numRange = Range(m.range(at: 2), in: s),
              let value = Double(s[numRange]) else {
            return (nil, "应为 >10mb / <1.5g / =100kb 形式")
        }
        var unit: Double = 1
        if m.numberOfRanges >= 4, let unitRange = Range(m.range(at: 3), in: s) {
            switch s[unitRange].lowercased() {
            case "kb", "k": unit = 1024
            case "mb", "m": unit = 1024 * 1024
            case "gb", "g": unit = 1024 * 1024 * 1024
            case "tb", "t": unit = 1024 * 1024 * 1024 * 1024
            default: unit = 1
            }
        }
        let bytes = UInt64(max(0, value * unit))
        var op = "="
        if m.numberOfRanges >= 2, let opRange = Range(m.range(at: 1), in: s) {
            op = String(s[opRange])
        }
        switch op {
        case ">":  return (Range0(min: bytes &+ 1, max: nil), nil)
        case ">=": return (Range0(min: bytes, max: nil), nil)
        case "<":  return (Range0(min: nil, max: bytes &- 1), nil)
        case "<=": return (Range0(min: nil, max: bytes), nil)
        default:   return (Range0(min: bytes, max: bytes), nil)
        }
    }

    private static func parseDate(_ s: String) -> (DateRange?, String?) {
        let lower = s.lowercased()
        let cal = Calendar.current
        let now = Date()
        switch lower {
        case "today":     let start = cal.startOfDay(for: now); return (DateRange(min: start.timeIntervalSince1970, max: nil), nil)
        case "yesterday":
            let start = cal.startOfDay(for: now)
            return (DateRange(min: start.addingTimeInterval(-86400).timeIntervalSince1970,
                              max: start.timeIntervalSince1970), nil)
        case "thisweek":
            let start = cal.startOfDay(for: now)
            let weekday = cal.component(.weekday, from: start)
            let weekStart = start.addingTimeInterval(Double(-(weekday == 1 ? 6 : weekday - 2)) * 86400)
            return (DateRange(min: weekStart.timeIntervalSince1970, max: nil), nil)
        case "thismonth":
            let comps = cal.dateComponents([.year, .month], from: now)
            let start = cal.date(from: comps) ?? startOfDay(now)
            return (DateRange(min: start.timeIntervalSince1970, max: nil), nil)
        case "thisyear":
            let comps = cal.dateComponents([.year], from: now)
            let start = cal.date(from: comps) ?? startOfDay(now)
            return (DateRange(min: start.timeIntervalSince1970, max: nil), nil)
        default:
            // >2024-01-01 / <2024-12-31 / =2024-06-01 / 2024-06-01
            let pattern = "^(>=|<=|>|<|=)?\\s*(\\d{4}-\\d{2}-\\d{2})$"
            guard let re = try? NSRegularExpression(pattern: pattern),
                  let m = re.firstMatch(in: s, options: [], range: NSRange(s.startIndex..., in: s)),
                  m.numberOfRanges >= 3,
                  let dateRange = Range(m.range(at: 2), in: s) else {
                return (nil, "应为 today / thisweek / >2024-01-01 形式")
            }
            let str = String(s[dateRange])
            let parts = str.split(separator: "-").compactMap { Double($0) }
            guard parts.count == 3 else { return (nil, "日期格式应为 yyyy-MM-dd") }
            var comps = DateComponents()
            comps.year = Int(parts[0]); comps.month = Int(parts[1]); comps.day = Int(parts[2])
            guard let d = cal.date(from: comps) else { return (nil, "无效日期") }
            let start = d.timeIntervalSince1970
            let end = d.addingTimeInterval(86_400).timeIntervalSince1970
            var op = "="
            if m.numberOfRanges >= 2, let opRange = Range(m.range(at: 1), in: s) {
                op = String(s[opRange])
            }
            switch op {
            case ">":  return (DateRange(min: end, max: nil), nil)
            case ">=": return (DateRange(min: start, max: nil), nil)
            case "<":  return (DateRange(min: nil, max: start), nil)
            case "<=": return (DateRange(min: nil, max: end), nil)
            default:   return (DateRange(min: start, max: end), nil)
            }
        }
    }

    private static func startOfDay(_ d: Date) -> Date { Calendar.current.startOfDay(for: d) }
}

// MARK: - 匹配执行

public enum SearchEngine {

    /// 线性扫描内存索引; 所有 token 命中才算匹配 (Everything 语义)。
    /// 快路径: 紧凑快照 + 多核并行匹配 (无 path: token 时);
    /// 慢路径: path: 查询需逐节点走父链, 在持锁的单线程循环里完成。
    public static func execute(
        _ raw: String,
        in store: IndexStore,
        limit: Int = 300,
        maxCollect: Int = 50_000,
        sort: SortOrder = .nameAsc
    ) -> SearchResult {
        let t0 = CFAbsoluteTimeGetCurrent()
        let q = QueryParser.parse(raw)
        guard q.error == nil, !q.tokens.isEmpty else {
            return SearchResult(parseError: q.error)
        }
        let needsPath = q.tokens.contains { token in
            if case .pathSubstring = token { return true }
            return false
        }

        var total = 0
        var matchedNodes: [Node] = []
        var matchedRows: [IndexStore.SearchRow] = []

        if needsPath {
            store.withSearch { ctx in
                ctx.forEach { node in
                    guard matches(node, q.tokens, ctx: ctx) else { return true }
                    total += 1
                    if matchedNodes.count < maxCollect { matchedNodes.append(node) }
                    return true
                }
            }
            switch sort {
            case .nameAsc:
                matchedNodes.sort { a, b in
                    let ka = a.lowercasedName, kb = b.lowercasedName
                    return ka == kb ? a.name < b.name : ka < kb
                }
            case .sizeDesc: matchedNodes.sort { $0.size > $1.size }
            case .mtimeDesc: matchedNodes.sort { $0.mtime > $1.mtime }
            }
        } else {
            let snapshot = store.searchRows()
            let chunks = max(1, min(16, snapshot.count / 100_000))
            var buckets = [[IndexStore.SearchRow]](repeating: [], count: chunks)
            var totals = [Int](repeating: 0, count: chunks)
            let perChunkCap = max(256, maxCollect / chunks)

            DispatchQueue.concurrentPerform(iterations: chunks) { ci in
                let start = snapshot.startIndex + ci * snapshot.count / chunks
                let end = snapshot.startIndex + (ci + 1) * snapshot.count / chunks
                var local: [IndexStore.SearchRow] = []
                var t = 0
                for i in start..<end {
                    let row = snapshot[i]
                    if matchRow(row, q.tokens) {
                        t += 1
                        if local.count < perChunkCap { local.append(row) }
                    }
                }
                buckets[ci] = local
                totals[ci] = t
            }
            total = totals.reduce(0, +)
            matchedRows = buckets.flatMap { $0 }
            switch sort {
            case .nameAsc:
                // 修饰排序: 先展开小写键再比, 避免每次比较重复小写化
                if matchedRows.count > 1 {
                    var decorated = matchedRows.map { (key: $0.name.lowercased(), row: $0) }
                    decorated.sort { a, b in
                        a.key == b.key ? a.row.name < b.row.name : a.key < b.key
                    }
                    matchedRows = decorated.map(\.row)
                }
            case .sizeDesc: matchedRows.sort { $0.size > $1.size }
            case .mtimeDesc: matchedRows.sort { $0.mtime > $1.mtime }
            }
        }

        var hits: [Hit] = []
        if needsPath {
            hits.reserveCapacity(min(limit, matchedNodes.count))
            for node in matchedNodes.prefix(limit) {
                hits.append(Hit(nodeID: node.id, name: node.name,
                                path: store.path(of: node.id) ?? node.name,
                                isDir: node.kind == .directory,
                                isSymlink: node.kind == .symlink,
                                size: node.size, mtime: node.mtime))
            }
        } else {
            hits.reserveCapacity(min(limit, matchedRows.count))
            for row in matchedRows.prefix(limit) {
                hits.append(Hit(nodeID: row.id, name: row.name,
                                path: store.path(of: row.id) ?? row.name,
                                isDir: row.kind == .directory,
                                isSymlink: row.kind == .symlink,
                                size: row.size, mtime: row.mtime))
            }
        }

        return SearchResult(
            hits: hits,
            total: total,
            truncated: total > limit,
            parseError: nil,
            elapsed: CFAbsoluteTimeGetCurrent() - t0
        )
    }

    /// 紧凑行匹配 (并行快路径; 不含 path: token)
    private static func matchRow(_ row: IndexStore.SearchRow, _ tokens: [ParsedQuery.Token]) -> Bool {
        let nameNS = row.name as NSString
        for token in tokens {
            let ok: Bool
            switch token {
            case .substring(let s):
                ok = nameNS.range(of: s, options: [.caseInsensitive]).location != NSNotFound
            case .wildcard(let re):
                ok = re.firstMatch(in: row.name, options: [],
                                   range: NSRange(location: 0, length: nameNS.length)) != nil
            case .regex(let re):
                ok = re.firstMatch(in: row.name, options: [],
                                   range: NSRange(location: 0, length: nameNS.length)) != nil
            case .pathSubstring:
                ok = true   // 由慢路径处理, 理论上不会到达
            case .ext(let e):
                if let idx = row.name.lastIndex(of: ".") {
                    ok = row.name[row.name.index(after: idx)...].lowercased() == e
                } else {
                    ok = false
                }
            case .size(let minS, let maxS):
                var pass = true
                if let minS { pass = pass && row.size >= minS }
                if let maxS { pass = pass && row.size <= maxS }
                ok = pass
            case .mtime(let minD, let maxD):
                var pass = true
                if let minD { pass = pass && row.mtime >= minD }
                if let maxD { pass = pass && row.mtime <= maxD }
                ok = pass
            case .ctime(let minD, let maxD):
                var pass = true
                if let minD { pass = pass && row.ctime >= minD }
                if let maxD { pass = pass && row.ctime <= maxD }
                ok = pass
            }
            if !ok { return false }
        }
        return true
    }

    private static func matches(_ node: Node, _ tokens: [ParsedQuery.Token], ctx: IndexStore.SearchContext) -> Bool {
        let lowerName = node.lowercasedName
        // 子串匹配走 NSString/ICU (大小写不敏感), 比 Swift String.contains 的
        // 字素簇比较快一个数量级
        let nameNS = node.name as NSString

        for token in tokens {
            let ok: Bool
            switch token {
            case .substring(let s):
                ok = nameNS.range(of: s, options: [.caseInsensitive]).location != NSNotFound
            case .wildcard(let re):
                ok = re.firstMatch(in: lowerName, options: [],
                                   range: NSRange(lowerName.startIndex..., in: lowerName)) != nil
            case .regex(let re):
                ok = re.firstMatch(in: node.name, options: [],
                                   range: NSRange(node.name.startIndex..., in: node.name)) != nil
            case .pathSubstring(let s):
                ok = ctx.pathContains(node.id, needleLower: s)
            case .ext(let e):
                if let idx = node.name.lastIndex(of: ".") {
                    ok = node.name[node.name.index(after: idx)...].lowercased() == e
                } else {
                    ok = false
                }
            case .size(let minS, let maxS):
                var pass = true
                if let minS { pass = pass && node.size >= minS }
                if let maxS { pass = pass && node.size <= maxS }
                ok = pass
            case .mtime(let minD, let maxD):
                var pass = true
                if let minD { pass = pass && node.mtime >= minD }
                if let maxD { pass = pass && node.mtime <= maxD }
                ok = pass
            case .ctime(let minD, let maxD):
                var pass = true
                if let minD { pass = pass && node.ctime >= minD }
                if let maxD { pass = pass && node.ctime <= maxD }
                ok = pass
            }
            if !ok { return false }
        }
        return true
    }
}
