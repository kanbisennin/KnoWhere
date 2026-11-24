# Everything for Mac — 架构设计

> 目标: 在 macOS 上复刻 Windows Everything 的核心体验 —— **输入即出、全盘覆盖、零 CPU 常驻开销**。
> 本文档记录 Everything 的原理与本项目对 macOS 的技术映射, 以及性能实测数据。

## 1. Everything (voidtools) 的查找逻辑

Everything 之所以能"百万文件秒回", 靠三件事:

| 环节 | Windows 实现 | 关键点 |
|---|---|---|
| ① 建索引 | **直读 NTFS MFT** (Master File Table) | 卷上每个文件/目录一条记录: File Reference Number (FRN) + 父引用号 + 名称。只索引**文件名**和少量元数据, 不碰文件内容, 百万级文件几秒建完, 全部驻留内存 |
| ② 实时更新 | **USN Change Journal** | NTFS 为每次文件变更写日志; Everything 启动后持续 tail 这本"日志簿", 按引用号增/删/改名对应索引项, CPU 开销近乎为零, 永不重扫磁盘 |
| ③ 搜索 | **纯内存字符串匹配** | 查询只在内存的名称表上做子串/通配符匹配, 不产生任何磁盘 I/O |

USN 日志被截断时 Everything 退化为全量重扫; 读 MFT/USN 需要管理员权限 (对应 macOS 的"完全磁盘访问")。

参考: [voidtools 论坛 — Understanding Indexing and USN Journal](https://www.voidtools.com/forum/viewtopic.php?t=12779)、[voidtools 论坛 — why is Everything so quick](https://www.voidtools.com/forum/viewtopic.php?t=520)、[Wikipedia — Everything (software)](https://en.wikipedia.org/wiki/Everything_(software))。

## 2. macOS 技术映射

| Everything | macOS 对应 | 说明 |
|---|---|---|
| 直读 MFT | **`getattrlistbulk` 批量目录枚举** | macOS 没有可直接读取的"MFT 表", 但 `getattrlistbulk` 一次 syscall 可返回上千条含 名称/类型/大小/时间 的记录, 是用户态最快枚举方式 (~5 万项/秒含建库)。实测确认了返回缓冲区的二进制布局 (`Scripts/probe/probe.c`) |
| USN Journal | **FSEvents (FileEvents 模式)** | 内核级文件变更事件流, 逐条目事件, 0.3s 延迟合并。变更不直接改索引, 而是记入 pending 集合、0.4s 去抖后**重扫受影响目录**并按名字 diff |
| 内存索引表 | **Swift 内存树** | 节点 id → 父 id + 名称 + 类型 + 大小 + 时间; 由遍历顺序建立父子关系, 不依赖卷内 inode 语义 → 对 APFS firmlink / 多卷天然免疫 |
| 管理员权限 | **完全磁盘访问 (FDA)** | 没有 FDA 时 TCC 保护目录 (桌面/文稿/下载/Mail 等) 无法枚举, 扫描器跳过并计数, UI 提示授权 |
| DB 文件 + USN 位点 | **列式快照 + FSEvents 位点续传** | 见第 5 节 |

### 与 MFT 方案的一个关键差异

NTFS 里 PAROBJID (父引用号) 可以直接建树; 但 APFS 的 firmlink (`/Users` 等) 会让子目录返回**另一卷**的 inode 号, 父链会断。因此本项目**不用**卷内 inode 建树, 而是用"遍历时已知父节点"建树 —— 牺牲一点 update 精度, 换取跨 firmlink 的绝对正确性。

### firmlink 阴影问题 (踩过的坑)

`/System/Volumes/Data/...` 与 `/Users/...`、`/opt/...` 等是**同一份数据的两条路径**。排除规则必须把 `/System/Volumes` 整棵剪掉, 否则全盘数据会被索引两遍 (实测: 245 万 → 147 万项)。⚠️ 注意大小写: 路径先小写化再比较, 前缀常量也必须是小写 (本项目曾因此让排除规则静默失效)。

## 3. 模块结构

```
Sources/
  CoreIndex/                 ← 核心引擎 (纯 Swift 库, 无 UI 依赖)
    AttrLayout.swift           getattrlistbulk FFI + 已验证的二进制解析
    IndexStore.swift           内存索引树 + 搜索镜像快照 + 陈旧清理 (epoch 代数)
                               + 持久化导出/恢复 + 卷增减对账
    VolumeDiscovery.swift      卷发现 + 排除规则 (firmlink 影子 / 伪文件系统)
    DirectoryScanner           fd 级批量扫描器 (1MB 缓冲, EINTR 重试)
    IndexService.swift         编排器: 快照加载或全扫 → 挂监控 → 变更消化 (串行队列)
                               + 保存机制 (全扫后 / 每5分钟 / 退出时)
    IndexPersistence.swift     列式二进制快照读写 + FSEvents 位点
    FSEventsMonitor.swift      FSEvents 封装 (FileEvents + NoDefer + WatchRoot + sinceWhen)
    SearchEngine.swift         查询解析 (Everything 语法子集) + 并行匹配
    Formatters.swift           大小/时间/数量格式化
  EverythingMac/             ← SwiftUI 桌面应用
    EverythingMacApp.swift     @main 入口
    AppViewModel.swift         查询防抖 (120ms) → 后台并行搜索 → 主线程刷新
                               + 退出时保存索引
    ContentView.swift          搜索框 + 结果表 (Table) + 状态栏 (缓存恢复指示) + 右键菜单
  IndexTool/                 ← CLI: scan / search / watch / cache 基准与调试 (--cache)
  CoreSelfTest/              ← 自测 (CLT 环境无 XCTest), 39 项断言
Scripts/
  probe/probe.c              getattrlistbulk 缓冲区布局探针 (实测工具)
  probe/probe2.c             纯 C 全盘遍历基准 (分离"文件系统层"与"索引层"耗时)
  build_app.sh               .app 打包脚本
```

### 线程模型

- 所有索引变更串行在 `IndexService.queue` (扫描批次间释放锁, 搜索可在扫描中途插入执行);
- 搜索: 快照 (`searchRows()`, COW 替换保证读方安全) → `concurrentPerform` 多核并行匹配 → 主线程刷新;
- FSEvents 回调 → 汇入索引队列 → pending 去重 → 0.4s 去抖后重扫受影响目录 (单层) / 新目录深扫;
- 持久化: 导出在索引队列 (快照), 写盘在独立 persistQueue (原子替换)。

### 删除检测

- 目录重扫: 按名字 diff, 列表里消失的子树整体级联删除;
- 全量/整卷扫描: epoch 代数标记, 扫完后平铺清理未被本轮确认的节点 (不级联, 避免"父陈旧但子已被 FSEvents 刷新"的交错误伤)。

## 4. 查询语法 (Everything 子集)

```
多词 AND          report pdf
短语              "my file"
通配符            *.pdf  report?.docx    (*.ext 自动转为 ext 快路径)
大小写不敏感       默认
ext:pdf           扩展名
size:>10mb / <1.5g / =100kb
dm:today | yesterday | thisweek | thismonth | thisyear | >2024-01-01
dc:  同 dm (创建时间)
path:/Users       只匹配路径
regex:^foo.*\.pdf$
```

## 5. 索引持久化 (v0.2.0 新增)

对位 Everything 的 "DB 文件 + USN 位点续传":

```
保存:  捕获 FSEventsGetCurrentEventId() → 强制消化 pending → 列式快照 → 原子写盘
       (~/Library/Application Support/EverythingForMac/index.efmi, 全盘 147万项 ≈ 90MB)
触发:  全扫完成后 / 每 5 分钟 (有变更时) / 应用退出 (willTerminateNotification)
加载:  读快照 (mmap) → 重建 children 表 → 卷增减对账 (新卷补扫 / 旧卷摘除)
       → FSEventStreamCreate(sinceWhen=保存的位点) 回放离线期间全部变更 → 去抖重扫收敛
容错:  位点过期 (FSEvents 历史约保留一周) → 内核回报 MustScanSubDirs → 自动整卷重扫;
       快照损坏 / 版本不符 → 删除文件走全量扫描
```

实测 (147 万项): 全扫 29.65s vs **缓存加载 0.40s** (约 75 倍), 搜索结果与全扫完全一致。
列式格式: 定长列 (id/parent/kind/size/时间) 整列 memcpy + 名字字节池, 读写均秒级。

⚠️ 踩坑记录: `String.utf8.withContiguousStorageIfAvailable` 可能返回 nil (stdlib 怪癖),
必须回退到逐字节追加, 否则名字字节池整体缺失; CLI 布尔参数 (`--cache`) 若不在
参数 switch 里显式处理, 会掉进 default 被拼进查询串。

## 6. 性能实测 (本机: Apple Silicon, macOS 27.3, 温缓存)

| 操作 | 数据 |
|---|---|
| 全盘初始索引 | 1,477,555 项 / **29.65s** / 峰值内存 **368 MB** |
| **缓存启动** | **0.40s** (147 万项, 含卷对账) |
| 扫描吞吐 | ~49,500 项/秒 (C 探针基线: bulk 34.5µs/次调用, open 15.7µs/次) |
| 子串搜索 (147 万项) | **56–75ms** (并行快路径, 含首次快照构建) |
| 通配+过滤搜索 | 57ms (`*.pdf size:>10mb` → ext 快路径) |
| FSEvents 事件延迟 | <1s (0.3s stream latency + 0.4s 去抖) |
| .app 体积 | **572 KB** (单二进制, 无任何第三方依赖) |

优化记录: NSString/ICU 匹配替代 Swift String.contains (字素簇比较慢一个量级);
`*.ext` 通配符转为 ext 过滤; 搜索镜像快照 + `concurrentPerform` 并行;
排除规则修复 (大小写 bug + firmlink 阴影) 后项目数从 245 万降到 147 万, 内存 722MB → 368MB。

## 7. 已知限制 / 路线图

- [ ] **完全磁盘访问引导**: 未授权时 779 个 TCC 目录被跳过 (状态栏已提示, 但缺引导页)
- [ ] 字符串驻留池 (arena) 把内存从 250B/项 压到 ~100B/项 (Everything 级)
- [ ] 结果列排序 (点击表头)、按大小/时间排序的 UI 入口 (引擎已支持 SortOrder)
- [ ] 菜单栏常驻 + 全局快捷键 (Everything 的服务化体验)
- [ ] 文件预览 (QuickLook)、内容搜索 (`content:`)
- [ ] path: 查询并行化 (现走持锁单线程慢路径)
- [ ] 快照增量重写 (当前全量重写 90MB; 可改 varint 压缩 + 分段)
