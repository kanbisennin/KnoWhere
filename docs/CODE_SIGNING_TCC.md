# 代码签名与系统权限（TCC）指南

> 适用范围：本机自行构建的 "Everything for Mac.app"。
> 解决的现象：已授予「完全磁盘访问」，但每次重新构建/重启后仍反复弹窗要求允许访问
> 音乐、照片、桌面等文件夹；索引数量莫名回落。

---

## 1. 问题是怎么产生的

### macOS 怎么记住"授权给了谁"

TCC（透明性、同意与控制）把每条授权存成一行，键是 **（服务类目, 客户端身份）**，分两个数据库：

| 数据库 | 位置 | 存什么 |
|---|---|---|
| 用户级 | `~/Library/Application Support/com.apple.TCC/TCC.db` | 桌面/文稿/下载/音乐/照片等文件夹授权 |
| 系统级 | `/Library/Application Support/com.apple.TCC/TCC.db` | 完全磁盘访问（FDA）等系统类目 |

**客户端身份来自代码签名。** 正式签名的 App 有固定的「指定要求」（Designated Requirement，
本质是证书指纹 + bundle ID 的约束），无论怎么重建都不变；**ad-hoc 临时签名（`codesign -s -`）
没有这个固定身份**，每次重新构建二进制，CDHash 就变一次。

### 三个叠加的原因

| # | 原因 | 表现 |
|---|---|---|
| ① | **ad-hoc 签名 + 频繁重建**：每次重建身份都变，TCC 里旧授权行还在（系统设置显示"已授权"），但运行时校验对不上 → 授权实际失效 | 每次重建后弹窗全部重来；FDA 看似生效实际失效 → 索引掉回无权限的 ~150 万项 |
| ② | **FDA 按设计不覆盖某些类目**：最典型是照片图库 `~/Pictures/Photos Library.photoslibrary`（独立保护），访问必弹窗 | 即使授权齐全，每次首次触碰照片图库仍会弹 |
| ③ | **换路径遗留孤儿行**：macOS 从不自动清理已删除/已移动 App 的 TCC 条目 | 本项目 2026-11-23 从 `~/Desktop/` 搬到 `~/Desktop/SWE/`，旧路径条目永久残留；反复授权也在历史表里追加记录 |

冗余条目本身有限（同身份会复用同一行，不会无限膨胀），真正的痛点是 **①** 造成的"授权与身份错位"。

---

## 2. 修复：给 App 一个固定身份（推荐，约 2 分钟）

### 第 1 步：创建自签名代码签名证书

1. 打开 **钥匙串访问**（Keychain Access）
2. 菜单栏 → **证书助理 → 创建证书…**
3. 填写：
   - 名称：`EverythingMac Local`（**必须包含 `EverythingMac`**，构建脚本按此名自动检测）
   - 身份类型：**自签名**
   - 证书类型：**代码签名**
4. 点"创建"。钥匙串可能要求输入登录密码确认，属正常。

> 自签名证书仅本机有效，不会让任何外部机器信任这个 App——本地自用足够。
> 要分发给别人需要 Apple Developer ID 证书（付费开发者账号），不在本文范围。

### 第 2 步：重新构建（脚本自动检测证书）

```bash
cd ~/Desktop/SWE/"Everything for Mac"
./Scripts/build_app.sh release
```

构建脚本的签名策略（`Scripts/build_app.sh`）：

1. 优先使用环境变量 `CODESIGN_IDENTITY` 指定的身份；
2. 否则在钥匙串里查找名字含 `EverythingMac` 的代码签名证书；
3. 都没有则退回 ad-hoc 签名（并打印提示）。

看到 `✓ 已用证书 "EverythingMac Local" 签名` 即成功。此后**所有重建都不再改变身份**，
授权跨重建、跨重启永久保留。

### 第 3 步：一次性换身份手续

换成固定身份相当于"第一次安装"，需要做一次（**这是最后一次**）：

```bash
# 清空此 App 的全部历史授权条目（含旧路径孤儿行；按 bundle ID 全量命中）
tccutil reset All local.everythingformac.EverythingMac
sudo tccutil reset SystemPolicyAllFiles local.everythingformac.EverythingMac
```

然后：

1. 启动新版 App（`open "build/Everything for Mac.app"`）
2. 系统设置 → 隐私与安全性 → **完全磁盘访问** → 勾选 Everything for Mac
   （列表里如有多条旧条目，用 ➖ 全部删掉再勾新的）
3. 回到 App 点一次 **「重建索引」** → 索引应回到 200 万+ 并自动保存完整快照

---

## 3. 验证身份是否固定成功

```bash
# 看 App 的签名身份
codesign -dv "build/Everything for Mac.app" 2>&1 | grep -E "Signature|Identifier"
# 期望: Signature size=... + Identifier=local.everythingformac.EverythingMac +
#       Authority=EverythingMac Local   (ad-hoc 时显示 Signature=adhoc)

# 反复重建几次后, TCC 条目数不应变化
security find-identity -v -p codesigning | grep -i everythingmac   # 证书应一直存在
```

行为验证：重新构建并重启 App 后**不再弹任何文件夹授权窗**、FDA 持续生效（重建索引后
项目数保持 200 万+）。

---

## 4. 其他有用的备注

- **bundle ID 请勿修改**（`local.everythingformac.EverythingMac`，定义在 `Scripts/build_app.sh`
  生成的 Info.plist 里）。改了 = TCC 眼里是全新 App，所有授权重来。
- **尽量不移动 .app 位置**。固定签名后移动影响变小，但仍可能触发一次重新授权。
- **照片图库已在代码层排除**（`Sources/CoreIndex/VolumeDiscovery.swift` 的 `userProtectedPaths`），
  扫描器永不打开它，从源头消除了这个弹窗大户——图库内容本来也不适合文件名搜索。
- 音乐类若仍偶发弹窗：那属于「媒体与 Apple Music」类目，点一次"允许"后由固定身份保持，不会再反复。
- **诊断 CLI 随时可查权限实况**：

  ```bash
  swift run -c release IndexTool scan            # 打印 EPERM(TCC)/EACCES(root) 分类与样例目录
  swift run -c release IndexTool cache           # 查看缓存大小与时间
  ```

- **重建索引 = 权限变化的补救按钮**：App 会重新试探所有之前被跳过的目录。
  新授了什么权限，点它就收进来。
- 系统对 **root 所有的 700 目录**（如 `/private/var/root`）的拒绝与签名无关——
  FDA 也越不过 Unix 权限位，这类目录已被静默忽略，不影响日常搜索。

---

## 5. 快速决策表

| 场景 | 操作 |
|---|---|
| 弹窗反复出现（当前状态） | 照第 2 节做证书迁移，一次搞定 |
| 换了新 Mac / 重装系统 | 重建证书 + 重新构建 + 重勾 FDA |
| 怀疑授权错乱 | `tccutil reset All local.everythingformac.EverythingMac` 后重来 |
| 索引数量突然变少 | 点「重建索引」；若权限弹窗被误点"不允许"，去系统设置改回后同样点重建 |
| 要分发给别人 | 自签名不够，需 Apple Developer ID + 公证（notarytool），另行处理 |
