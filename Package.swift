// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "EverythingMac",
    platforms: [.macOS(.v13)],
    targets: [
        // 核心引擎: 批量扫描 / 内存索引 / FSEvents 实时监控 / 搜索 / 持久化
        .target(name: "CoreIndex"),
        // 桌面 GUI (SwiftUI)
        .executableTarget(
            name: "EverythingMac",
            dependencies: ["CoreIndex"]
        ),
        // CLI 调试与性能基准工具
        .executableTarget(
            name: "IndexTool",
            dependencies: ["CoreIndex"]
        ),
        // 轻量自测 (CLT 环境无 XCTest, 用可执行目标代替 swift test)
        .executableTarget(
            name: "CoreSelfTest",
            dependencies: ["CoreIndex"]
        ),
    ]
)
