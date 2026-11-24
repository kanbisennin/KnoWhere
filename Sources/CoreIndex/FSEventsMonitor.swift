import Foundation
import CoreServices

// MARK: - FSEvents 实时监控
//
// 对应 Everything 的 USN Change Journal: 内核把文件系统变更记录成事件流,
// 这里订阅"逐条目"事件 (FileEvents), 由 IndexService 合并、去重后重扫受影响目录。
// sinceWhen 支持事件位点续传: 重启后从上次保存的位点回放历史, 追平离线期间的变更。

public struct FSChange {
    public let path: String
    public let flags: UInt64
}

// FSEvents.h: 全局最新事件 ID (Swift 未导出, 手动声明)
@_silgen_name("FSEventsGetCurrentEventId")
func sys_FSEventsGetCurrentEventId() -> UInt64

// FSEvents 常量是 C 宏, Swift 不导入; 按 FSEvents.h 实际值定义
enum FSEventsFlags {
    // create flags
    static let useCFTypes: FSEventStreamCreateFlags = 0x0000_0001
    static let noDefer:    FSEventStreamCreateFlags = 0x0000_0002
    static let watchRoot:  FSEventStreamCreateFlags = 0x0000_0004
    static let fileEvents: FSEventStreamCreateFlags = 0x0000_0010

    // event flags
    static let mustScanSubDirs: UInt64 = 0x0000_0001
    static let userDropped:     UInt64 = 0x0000_0002
    static let kernelDropped:   UInt64 = 0x0000_0004
    static let historyDone:     UInt64 = 0x0000_0010
    static let rootChanged:     UInt64 = 0x0000_0020
    static let mount:           UInt64 = 0x0000_0040
    static let unmount:         UInt64 = 0x0000_0080
    static let itemCreated:     UInt64 = 0x0000_0100
    static let itemRemoved:     UInt64 = 0x0000_0200
    static let itemInodeMetaMod:UInt64 = 0x0000_0400
    static let itemRenamed:     UInt64 = 0x0000_0800
    static let itemModified:    UInt64 = 0x0000_1000
    static let itemChangeOwner: UInt64 = 0x0000_4000
    static let itemXattrMod:    UInt64 = 0x0000_8000
    static let itemIsFile:      UInt64 = 0x0001_0000
    static let itemIsDir:       UInt64 = 0x0002_0000
    static let itemIsSymlink:   UInt64 = 0x0004_0000
}

final class FSEventsMonitor {

    /// 事件回调; 在内部队列调用, 需由接收方自行串行化
    var onChange: ([FSChange]) -> Void = { _ in }

    private var stream: FSEventStreamRef?
    private let queue = DispatchQueue(label: "everything.mac.fsevents", qos: .utility)

    /// - Parameter sinceWhen: 事件位点; nil = 从现在开始 (kFSEventStreamEventIdSinceNow)
    func start(watching paths: [String], sinceWhen: UInt64? = nil) {
        guard stream == nil, !paths.isEmpty else { return }
        var context = FSEventStreamContext(
            version: 0,
            info: Unmanaged.passUnretained(self).toOpaque(),
            retain: nil, release: nil, copyDescription: nil
        )
        let callback: FSEventStreamCallback = { _, info, numEvents, eventPaths, eventFlags, _ in
            guard let info else { return }
            let me = Unmanaged<FSEventsMonitor>.fromOpaque(info).takeUnretainedValue()
            let count = numEvents
            guard count > 0 else { return }
            let nsArray = unsafeBitCast(eventPaths, to: NSArray.self)
            var out: [FSChange] = []
            out.reserveCapacity(count)
            for i in 0..<count {
                guard let p = nsArray[i] as? String else { continue }
                out.append(FSChange(path: p, flags: UInt64(eventFlags[i])))
            }
            me.onChange(out)
        }
        let since = sinceWhen ?? FSEventStreamEventId.max   // kFSEventStreamEventIdSinceNow
        let createFlags: FSEventStreamCreateFlags =
            FSEventsFlags.useCFTypes | FSEventsFlags.noDefer |
            FSEventsFlags.watchRoot | FSEventsFlags.fileEvents

        stream = FSEventStreamCreate(
            kCFAllocatorDefault, callback, &context,
            paths as CFArray, since, 0.3, createFlags
        )
        guard let stream else { return }
        FSEventStreamSetDispatchQueue(stream, queue)
        FSEventStreamStart(stream)
    }

    func stop() {
        guard let s = stream else { return }
        FSEventStreamStop(s)
        FSEventStreamInvalidate(s)
        FSEventStreamRelease(s)
        stream = nil
    }
}
