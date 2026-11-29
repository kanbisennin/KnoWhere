# KnoWhere

macOS 版的 Everything 式即时文件搜索。轻量原生应用: SwiftUI + 系统级 API, **零第三方依赖, 应用本体 572 KB**。

## 原理

复刻 Everything 的三段式工作流 (原理与实测数据见 [docs/DESIGN.md](docs/DESIGN.md)):

1. **初始索引** — `getattrlistbulk` 批量目录枚举 (macOS 最快的用户态遍历), 只索引文件名和少量元数据, 全盘 147 万项约 30 秒建完, 常驻内存
2. **实时更新** — FSEvents 逐条目事件流 (对位 Windows 的 USN Journal), 去抖后重扫受影响目录, 永不全盘重扫
3. **搜索** — 多核并行内存匹配, 输入即出结果, 不碰磁盘
4. **持久化** — 索引快照 + FSEvents 事件位点落盘, **重启 0.4 秒恢复** (替代 30 秒重扫), 离线期间的变更自动追平

## 构建与运行

需要 macOS 13+ 和 Command Line Tools (`xcode-select --install`)。

```bash
./Scripts/build_app.sh release      # 产出 build/Everything for Mac.app
open "build/Everything for Mac.app" # 启动, 自动开始建索引

swift build && swift run CoreSelfTest       # 自测 (39 项断言)
swift run IndexTool scan                    # CLI 全盘扫描基准
swift run IndexTool scan --cache            # 缓存模式: 有快照则加载, 否则全扫并保存
swift run IndexTool search "*.pdf size:>10mb" -n 20   # CLI 搜索
swift run IndexTool search "homebrew" --cache         # 缓存模式搜索 (秒级启动)
swift run IndexTool watch --path /tmp       # 观察 FSEvents 事件流
swift run IndexTool cache [--clear]         # 查看/清除索引缓存
```

## 索引持久化

- 缓存位置: `~/Library/Application Support/EverythingForMac/index.efmi` (~90MB)
- 保存时机: 全扫完成后 / 每 5 分钟 (有变更时) / 应用退出时
- 启动时: 加载快照 (0.4s) → FSEvents 从上次位点回放离线期间的变更, 自动收敛
- 异常容错: 缓存损坏或 FSEvents 历史过期 (>1 周) 时自动退化为全量重扫

## 完全磁盘访问

没有授权时, TCC 保护目录 (桌面/文稿/下载/Mail 等) 会被跳过; 授权后点一次「重建索引」即可收进索引。
无法读取的目录 (沙盒内部、root 系统目录等) 一律**静默忽略**, 状态栏不再提示。

⚠️ 本应用默认是 ad-hoc 临时签名, 每次重新构建身份都会变, 导致 FDA 等系统授权失效、
反复弹窗。**强烈建议创建自签名代码签名证书固定身份**, 一次配置永久解决:
**[docs/CODE_SIGNING_TCC.md](docs/CODE_SIGNING_TCC.md)** (原因详解、证书创建步骤、TCC 清理命令、验证方法)。

## 查询语法

```
report pdf              多词 AND
"my file"               短语
*.pdf  report?.docx     通配符 (*.ext 自动走 ext 快路径)
ext:pdf                 扩展名
size:>10mb / <1.5g      大小 (支持 = / > / < / >= / <=)
dm:today | thisweek | >2024-01-01    修改时间 (dc: 为创建时间)
path:/Users             只匹配路径
regex:^foo.*\.pdf$      正则
```

## 性能 (Apple Silicon / 温缓存实测)

| 操作 | 数据 |
|---|---|
| 全盘初始索引 | ~150 万项 (无 FDA) / ~203 万项 (有 FDA) · 30s 量级 · 峰值 ~370 MB |
| **缓存启动** | **0.4–0.7s** (百万级项, 实测含 203 万项) |
| 子串搜索 | 56–75ms (含首次快照构建) |
| 通配+过滤 | 57ms |
| 空闲常驻 | CPU 0% |
| .app 体积 | 572 KB |

## 路线图

字符串驻留池降内存 → 结果排序 UI → 菜单栏常驻 + 全局快捷键 → QuickLook 预览 → 内容搜索 → 快照增量重写。详见 [docs/DESIGN.md](docs/DESIGN.md) 第 7 节。
