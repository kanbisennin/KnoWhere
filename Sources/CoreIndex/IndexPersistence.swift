import Foundation

// MARK: - 索引持久化
//
// 对位 Everything 的做法: Everything 把 MFT 索引存成 DB 文件, 并记录 USN Journal
// 位点; 重启时先加载 DB, 再从 USN 位点续传增量, 几秒收敛, 无需重扫。
//
// 本实现:
//   1. 列式二进制快照 (定长列 + 名字字节池), 原子写入 ~/Library/Application Support/
//   2. 同时保存 FSEvents 事件位点 (lastEventID); 重启后以 sinceWhen=位点
//      创建事件流, 内核回放位点之后的全部历史 (~一周内有效)
//
// 列式布局 (小端, 本机架构):
//   [u32 magic][u32 version][u64 lastEventID][u64 nextID][u32 rootCount]
//   root × [u32 pathLen][utf8 path][u64 nodeID]
//   [u32 nodeCount]
//   [u64 × ids][u64 × parentIDs][u8 × kinds][u64 × sizes][f64 × mtimes][f64 × ctimes]
//   [u32 nameTotal][u32 × nameLengths][nameTotal × utf8 名字字节]

public enum IndexPersistence {

    private static let magic: UInt32 = 0x314D_4645   // "EFM1" (LE)
    private static let version: UInt32 = 1

    /// 缓存文件位置
    public static func defaultURL() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)
            .first!
            .appendingPathComponent("EverythingForMac", isDirectory: true)
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base.appendingPathComponent("index.efmi")
    }

    public static func clear() {
        try? FileManager.default.removeItem(at: defaultURL())
    }

    // MARK: - 写出

    /// 原子写盘; 失败返回 false (调用方删除文件即可, 下次启动走全量扫描)
    public static func save(
        snapshot: IndexStore.ExportedSnapshot,
        lastEventID: UInt64,
        to url: URL
    ) -> Bool {
        let count = snapshot.ids.count
        let nameTotal = snapshot.nameLengths.reduce(0, +)
        let rootBytes = snapshot.roots.reduce(0) { $0 + 4 + $1.path.utf8.count + 8 }
        let total = 4 + 4 + 8 + 8 + 4
            + rootBytes
            + 4
            + count * (8 + 8 + 1 + 8 + 8 + 8 + 4)
            + 4 + Int(nameTotal)

        let buf = UnsafeMutableRawPointer.allocate(byteCount: total, alignment: 64)

        // 头部 + 卷根 (逐字段)
        var w = Writer(base: buf)
        w.u32(magic)
        w.u32(version)
        w.u64(lastEventID)
        w.u64(snapshot.nextID)
        w.u32(UInt32(snapshot.roots.count))
        for r in snapshot.roots {
            let bytes = Array(r.path.utf8)
            w.u32(UInt32(bytes.count))
            w.bytes(bytes)
            w.u64(r.nodeID)
        }
        w.u32(UInt32(count))
        precondition(w.offset == total - count * 45 - 4 - Int(nameTotal),
                     "头部实际大小与预估不一致")

        // 定长列 (整列 memcpy)
        func copyColumn<T>(_ array: [T], _ size: Int) {
            precondition(MemoryLayout<T>.size == size)
            array.withUnsafeBufferPointer { p in
                guard let base = p.baseAddress else { return }
                memcpy(buf.advanced(by: w.offset), UnsafeRawPointer(base), count * size)
            }
            w.advance(count * size)
        }
        copyColumn(snapshot.ids, 8)
        copyColumn(snapshot.parentIDs, 8)
        copyColumn(snapshot.kinds, 1)
        copyColumn(snapshot.sizes, 8)
        copyColumn(snapshot.mtimes, 8)
        copyColumn(snapshot.ctimes, 8)
        w.u32(UInt32(nameTotal))
        copyColumn(snapshot.nameLengths, 4)
        // 名字字节池: 长度是 nameTotal 而非 count, 单独拷贝
        snapshot.nameBytes.withUnsafeBufferPointer { p in
            guard let base = p.baseAddress else { return }
            memcpy(buf.advanced(by: w.offset), UnsafeRawPointer(base), Int(nameTotal))
        }
        w.advance(Int(nameTotal))
        precondition(w.offset == total)

        let data = Data(bytesNoCopy: buf, count: total, deallocator: .free)
        do {
            try data.write(to: url, options: .atomic)
            return true
        } catch {
            return false
        }
    }

    // MARK: - 读回

    /// 返回 nil 表示无缓存 / 版本不符 / 文件损坏 (调用方走全量扫描并删除旧文件)
    public static func load(from url: URL) -> (snapshot: IndexStore.ExportedSnapshot, lastEventID: UInt64)? {
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe),
              data.count > 24 else { return nil }

        return data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            var r = Reader(raw: raw)
            guard r.u32() == magic, r.u32() == version else { return nil }
            let lastEventID = r.u64()
            let nextID = r.u64()
            let rootCount = Int(r.u32())

            var roots: [RootInfo] = []
            roots.reserveCapacity(rootCount)
            for _ in 0..<rootCount {
                let len = Int(r.u32())
                let path = String(decoding: r.bytes(len), as: UTF8.self)
                let nodeID = r.u64()
                roots.append(RootInfo(nodeID: nodeID, path: path))
            }
            let count = Int(r.u32())
            guard count >= 0, count < 1 << 30 else { return nil }

            func readColumn<T>(as: T.Type, reserve: Int) -> [T]? {
                var out = [T]()
                out.reserveCapacity(reserve)
                for _ in 0..<count {
                    guard let v: T = r.value() else { return nil }
                    out.append(v)
                }
                return out
            }

            guard let ids = readColumn(as: UInt64.self, reserve: count),
                  let parentIDs = readColumn(as: UInt64.self, reserve: count),
                  let kinds = readColumn(as: UInt8.self, reserve: count),
                  let sizes = readColumn(as: UInt64.self, reserve: count),
                  let mtimes = readColumn(as: Double.self, reserve: count),
                  let ctimes = readColumn(as: Double.self, reserve: count)
            else { return nil }

            let nameTotal = Int(r.u32())
            var nameLengths = [UInt32]()
            nameLengths.reserveCapacity(count)
            for _ in 0..<count {
                guard let v: UInt32 = r.value() else { return nil }
                nameLengths.append(v)
            }
            guard r.offset + nameTotal == data.count else { return nil }
            let nameBytes = r.bytes(nameTotal)

            return (
                IndexStore.ExportedSnapshot(
                    roots: roots,
                    nextID: nextID,
                    ids: ids,
                    parentIDs: parentIDs,
                    kinds: kinds,
                    sizes: sizes,
                    mtimes: mtimes,
                    ctimes: ctimes,
                    nameBytes: nameBytes,
                    nameLengths: nameLengths
                ),
                lastEventID
            )
        }
    }

    // MARK: - 字节读写辅助

    struct Writer {
        let base: UnsafeMutableRawPointer
        var offset = 0

        mutating func u32(_ v: UInt32) { base.storeBytes(of: v, toByteOffset: offset, as: UInt32.self); offset += 4 }
        mutating func u64(_ v: UInt64) { base.storeBytes(of: v, toByteOffset: offset, as: UInt64.self); offset += 8 }
        mutating func bytes(_ b: [UInt8]) {
            b.withUnsafeBufferPointer { p in
                guard let src = p.baseAddress else { return }
                memcpy(base.advanced(by: offset), UnsafeRawPointer(src), b.count)
            }
            offset += b.count
        }
        mutating func advance(_ n: Int) { offset += n }
    }

    struct Reader {
        let raw: UnsafeRawBufferPointer
        var offset = 0

        mutating func u32() -> UInt32 { let v = raw.loadUnaligned(fromByteOffset: offset, as: UInt32.self); offset += 4; return v }
        mutating func u64() -> UInt64 { let v = raw.loadUnaligned(fromByteOffset: offset, as: UInt64.self); offset += 8; return v }
        mutating func value<T>() -> T? {
            guard offset + MemoryLayout<T>.size <= raw.count else { return nil }
            let v = raw.loadUnaligned(fromByteOffset: offset, as: T.self)
            offset += MemoryLayout<T>.size
            return v
        }
        mutating func bytes(_ n: Int) -> [UInt8] {
            guard n >= 0, offset + n <= raw.count, let base = raw.baseAddress else { return [] }
            var out = [UInt8](repeating: 0, count: n)
            out.withUnsafeMutableBytes { dst in
                memcpy(dst.baseAddress, base.advanced(by: offset), n)
            }
            offset += n
            return out
        }
    }
}
