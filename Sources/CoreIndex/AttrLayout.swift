import Foundation

// MARK: - getattrlistbulk FFI
//
// macOS 上最快的用户态目录枚举方式: 一次 syscall 可返回上千条记录,
// 每条包含名称、类型、时间、大小 —— 相当于 Everything 直接读 NTFS MFT
// 的 "批量读" 角色。
//
// 常量与缓冲区二进制布局均经 Scripts/probe/probe.c 在 macOS 27.3 / arm64 实测验证。

/// <sys/getattrlistbulk.h>, libsystem_kernel 导出符号
@_silgen_name("getattrlistbulk")
func sys_getattrlistbulk(
    _ fd: Int32,
    _ attrList: UnsafeMutableRawPointer,
    _ attrBuf: UnsafeMutableRawPointer,
    _ attrBufSize: Int,
    _ options: UInt64
) -> Int32

/// O_DIRECTORY — sys/fcntl.h:141
let kODirectory: Int32 = 0x0010_0000

/// struct attrlist (sys/attr.h), 24 字节
struct CAttrList {
    var bitmapCount: UInt16 = 5   // ATTR_BIT_MAP_COUNT
    var reserved: UInt16 = 0
    var commonAttr: UInt32 = 0
    var volAttr: UInt32 = 0
    var dirAttr: UInt32 = 0
    var fileAttr: UInt32 = 0
    var forkAttr: UInt32 = 0
}

/// struct attrreference (sys/attr.h): { attr_dataoffset; attr_length; }
/// 值的位置 = attrreference 起始地址 + dataOffset
struct CAttrReference {
    var dataOffset: Int32
    var length: UInt32
}

/// 实测验证的属性位 (sys/attr.h)
enum BulkAttrs {
    static let returnedAttrs:   UInt32 = 0x8000_0000  // ATTR_CMN_RETURNED_ATTRS
    static let name:            UInt32 = 0x0000_0001  // ATTR_CMN_NAME
    static let objType:         UInt32 = 0x0000_0008  // ATTR_CMN_OBJTYPE
    static let crtime:          UInt32 = 0x0000_0200  // ATTR_CMN_CRTIME
    static let modtime:         UInt32 = 0x0000_0400  // ATTR_CMN_MODTIME
    static let fileDataLength:  UInt32 = 0x0000_0200  // ATTR_FILE_DATALENGTH
    static let dirDataLength:   UInt32 = 0x0000_0020  // ATTR_DIR_DATALENGTH

    // <sys/vnode.h> vtype
    static let vreg: UInt32 = 1
    static let vdir: UInt32 = 2
    static let vlnk: UInt32 = 5

    /// 本项目请求的属性集
    static func attrList() -> CAttrList {
        var l = CAttrList()
        l.commonAttr = returnedAttrs | name | objType | crtime | modtime
        l.fileAttr = fileDataLength
        l.dirAttr = dirDataLength
        return l
    }
}

/// 一次批量扫描得到的条目
public struct ScannedEntry {
    public let name: String
    public let isDir: Bool
    public let isSymlink: Bool
    public let size: UInt64
    public let mtime: Double   // epoch 秒
    public let ctime: Double

    public init(name: String, isDir: Bool, isSymlink: Bool, size: UInt64, mtime: Double, ctime: Double) {
        self.name = name
        self.isDir = isDir
        self.isSymlink = isSymlink
        self.size = size
        self.mtime = mtime
        self.ctime = ctime
    }
}

enum BulkScan {

    public enum ScanError: Swift.Error { case syscallFailed(Int32) }

    /// 解析一次 getattrlistbulk 调用填充的缓冲区。
    ///
    /// 实测记录布局 (各属性依请求集顺序紧密排列, 记录按 8 字节对齐):
    /// ```
    /// [u32 记录长度][u32×5 返回位图][attrreference 名称][u32 对象类型]
    /// [16B 创建时间][16B 修改时间][u64 逻辑大小][名字符串(记录尾部)]
    /// ```
    /// 名串位置由 attrreference.dataOffset (相对 attrreference 起) 给出。
    /// 解析始终依据"返回位图"逐位展开, 对属性增删保持健壮。
    static func parseBatch(_ buf: UnsafeRawPointer, count: Int, into sink: (ScannedEntry) -> Void) {
        var p = buf
        for _ in 0..<count {
            let reclen = Int(p.loadUnaligned(fromByteOffset: 0, as: UInt32.self))
            let common  = p.loadUnaligned(fromByteOffset: 4,  as: UInt32.self)
            let dirBits = p.loadUnaligned(fromByteOffset: 12, as: UInt32.self)
            let fileBits = p.loadUnaligned(fromByteOffset: 16, as: UInt32.self)
            var cursor = 24

            var nameRefOffset = 0
            var nameLength = 0
            if common & BulkAttrs.name != 0 {
                let ref = p.loadUnaligned(fromByteOffset: cursor, as: CAttrReference.self)
                nameRefOffset = cursor + Int(ref.dataOffset)
                nameLength = Int(ref.length)
                cursor += 8
            }

            var isDir = false
            var isLink = false
            if common & BulkAttrs.objType != 0 {
                let t = p.loadUnaligned(fromByteOffset: cursor, as: UInt32.self)
                isDir = t == BulkAttrs.vdir
                isLink = t == BulkAttrs.vlnk
                cursor += 4
            }

            var ctime = 0.0
            if common & BulkAttrs.crtime != 0 {
                ctime = timespecAt(p, cursor); cursor += 16
            }
            var mtime = 0.0
            if common & BulkAttrs.modtime != 0 {
                mtime = timespecAt(p, cursor); cursor += 16
            }

            var size: UInt64 = 0
            if isDir {
                if dirBits & BulkAttrs.dirDataLength != 0 {
                    size = p.loadUnaligned(fromByteOffset: cursor, as: UInt64.self)
                }
            } else if fileBits & BulkAttrs.fileDataLength != 0 {
                size = p.loadUnaligned(fromByteOffset: cursor, as: UInt64.self)
            }

            var name = ""
            if nameLength > 0 {
                // 名串以 NUL 结尾, attrreference.length 含 NUL
                let n = max(0, nameLength - 1)
                name = String(
                    decoding: UnsafeRawBufferPointer(start: p + nameRefOffset, count: n),
                    as: UTF8.self
                )
            }

            sink(ScannedEntry(name: name, isDir: isDir, isSymlink: isLink,
                              size: size, mtime: mtime, ctime: ctime))
            p = p + reclen
        }
    }

    private static func timespecAt(_ p: UnsafeRawPointer, _ off: Int) -> Double {
        let sec = p.loadUnaligned(fromByteOffset: off, as: Int64.self)
        let nsec = p.loadUnaligned(fromByteOffset: off + 8, as: Int64.self)
        return Double(sec) + Double(nsec) / 1_000_000_000.0
    }
}

/// fd 级目录扫描器: 打开目录 + 循环 getattrlistbulk + 解析回调
public final class DirectoryScanner {

    let bufferSize: Int
    private let buffer: UnsafeMutableRawPointer
    private let attrList: CAttrList

    public init(bufferSize: Int = 1 << 20) {
        self.bufferSize = bufferSize
        self.buffer = UnsafeMutableRawPointer.allocate(byteCount: bufferSize, alignment: 64)
        self.attrList = BulkAttrs.attrList()
    }

    deinit { buffer.deallocate() }

    /// 扫描一个已打开的目录 fd, 逐条回调; 返回本轮条目总数。返回 0 即目录读完。
    /// EINTR 自动重试; 其他 syscall 错误抛出。
    public func scan(fd: Int32, sink: (ScannedEntry) -> Void) throws -> Int {
        var total = 0
        while true {
            let n = withUnsafePointer(to: attrList) { alp in
                sys_getattrlistbulk(fd, UnsafeMutableRawPointer(mutating: alp),
                                    buffer, bufferSize, 0)
            }
            if n == 0 { break }                       // 目录结束
            if n < 0 {
                let err = errno
                if err == EINTR { continue }
                throw BulkScan.ScanError.syscallFailed(err)
            }
            BulkScan.parseBatch(UnsafeRawPointer(buffer), count: Int(n), into: sink)
            total += Int(n)
        }
        return total
    }
}

public enum DirOpen {
    public static func open(_ path: String) -> Int32 {
        path.withCString { p in
            Darwin.open(p, O_RDONLY | kODirectory)
        }
    }

    /// 打开目录并返回失败时的 errno (0 = 成功)。
    /// EPERM → TCC 隐私保护 (需「完全磁盘访问」或该类目不在 FDA 覆盖范围);
    /// EACCES → Unix 属主/模式位拒绝 (如 root 所有的 700 目录, FDA 也越不过)。
    public static func openEx(_ path: String) -> (fd: Int32, err: Int32) {
        let fd = path.withCString { p in
            Darwin.open(p, O_RDONLY | kODirectory)
        }
        return (fd, fd >= 0 ? 0 : errno)
    }
}
