import Foundation

/// 大小 / 时间 / 数量格式化 (GUI 与 CLI 共用)
public enum Fmt {

    private static let byteFormatter: ByteCountFormatter = {
        let f = ByteCountFormatter()
        f.countStyle = .file
        return f
    }()

    public static func size(_ s: UInt64) -> String {
        byteFormatter.string(fromByteCount: Int64(s))
    }

    private static let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm"
        return f
    }()

    public static func date(_ epochSeconds: Double) -> String {
        guard epochSeconds > 0 else { return "—" }
        return dateFormatter.string(from: Date(timeIntervalSince1970: epochSeconds))
    }

    public static func count(_ n: Int) -> String {
        n.formatted()
    }
}
