import SwiftUI
import CoreIndex

struct ContentView: View {
    @EnvironmentObject var model: AppViewModel
    @FocusState private var searchFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            searchBar
            Divider()
            if let error = model.parseError {
                parseBanner(error)
            }
            resultsArea
            Divider()
            statusBar
        }
        .onAppear { searchFocused = true }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    openSettingsWindow()
                } label: {
                    Image(systemName: "gearshape")
                }
                .help("设置 (⌘,)")
            }
        }
    }

    // MARK: 搜索栏

    private var searchBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
            TextField("输入即搜 — 支持 * ? 通配符、\"短语\"、ext:pdf size:>10mb dm:today path:/Users regex:…",
                      text: $model.query)
                .textFieldStyle(.plain)
                .font(.system(size: 15))
                .focused($searchFocused)
                .onSubmit { model.runSearch() }
            if !model.query.isEmpty {
                Button {
                    model.query = ""
                    searchFocused = true
                } label: {
                    Image(systemName: "xmark.circle.fill")
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .help("清空")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }

    private func parseBanner(_ text: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill")
            Text("查询语法: \(text)")
            Spacer()
        }
        .font(.caption)
        .foregroundStyle(.orange)
        .padding(.horizontal, 12)
        .padding(.vertical, 4)
    }

    // MARK: 结果区

    @ViewBuilder
    private var resultsArea: some View {
        if model.hits.isEmpty {
            placeholder
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color(nsColor: .textBackgroundColor))
        } else {
            resultsTable
        }
    }

    private var resultsTable: some View {
        Table(model.hits, selection: $model.selection) {
            TableColumn("名称") { hit in
                HStack(spacing: 6) {
                    Image(systemName: icon(for: hit))
                        .foregroundStyle(hit.isDir ? Color.accentColor : Color.secondary)
                    Text(hit.name)
                        .lineLimit(1)
                }
            }
            TableColumn("路径") { hit in
                Text(hit.path)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.head)
            }
            TableColumn("大小") { hit in
                Text(hit.isDir ? "—" : Fmt.size(hit.size))
                    .foregroundStyle(.secondary)
            }
            .width(min: 70, ideal: 90)
            TableColumn("修改时间") { hit in
                Text(Fmt.date(hit.mtime))
                    .foregroundStyle(.secondary)
            }
            .width(min: 120, ideal: 150)
        }
        .contextMenu(forSelectionType: Hit.ID.self) { ids in
            let selected = model.hits(for: ids)
            if !selected.isEmpty {
                Button("打开") { selected.forEach { model.open($0) } }
                Button("在 Finder 中显示") { model.revealFiles(selected) }
                Divider()
                Button("复制") { model.copyFiles(selected) }
                Button("移动到…") { model.moveFiles(selected) }
                Button("压缩为 ZIP") { model.compress(selected) }
                Divider()
                Button("移到废纸篓") { model.trashFiles(selected) }
                Divider()
                Button("拷贝路径") { model.copyPaths(selected) }
            }
        } primaryAction: { ids in
            // 双击 = 打开
            if let hit = model.hit(for: ids.first ?? "") { model.open(hit) }
        }
        .overlay(alignment: .bottom) { loadMoreBar }
        .background {
            // 回车打开选中项
            Button("打开") { model.openSelected() }
                .keyboardShortcut(.defaultAction)
                .frame(width: 0, height: 0)
                .opacity(0)
        }
    }

    private var loadMoreBar: some View {
        Group {
            if model.truncated {
                Button("还有 \(Fmt.count(model.totalMatches - model.hits.count)) 条匹配 — 显示更多") {
                    model.loadMore()
                }
                .buttonStyle(.bordered)
                .padding(8)
            }
        }
    }

    private var placeholder: some View {
        VStack(spacing: 12) {
            switch model.status.phase {
            case .scanning, .discovering:
                ProgressView()
                    .controlSize(.large)
                Text(model.status.fromCache
                     ? "正在从缓存追平离线期间的变更…"
                     : "正在建立索引… 已扫到 \(Fmt.count(model.status.items)) 项")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Text(model.status.currentPath)
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            default:
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 40, weight: .light))
                    .foregroundStyle(.quaternary)
                if model.query.isEmpty {
                    Text(model.status.fromCache
                         ? "索引已从本地缓存恢复（\(Fmt.count(itemCount)) 个项目）\n输入文件名即可开始搜索"
                         : "索引中已有 \(Fmt.count(itemCount)) 个项目\n输入文件名即可开始搜索")
                        .multilineTextAlignment(.center)
                        .foregroundStyle(.secondary)
                } else {
                    Text("没有找到匹配 “\(model.query)” 的文件")
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(24)
    }

    // MARK: 状态栏

    private var statusBar: some View {
        HStack(spacing: 10) {
            Label(model.status.phase.rawValue, systemImage: phaseIcon)
                .foregroundStyle(model.status.phase == .ready ? .secondary : Color.accentColor)
            if model.status.fromCache {
                Text("缓存恢复 \(String(format: "%.1fs", model.status.elapsed))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if model.status.phase == .scanning {
                Text("· \(model.status.currentPath)")
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .foregroundStyle(.tertiary)
            }
            Spacer()
            if model.status.pendingChanges > 0 {
                Text("待同步 \(model.status.pendingChanges)")
                    .foregroundStyle(.secondary)
            }
            Text("共 \(Fmt.count(itemCount)) 项 / \(Fmt.count(model.status.dirs)) 个目录")
                .foregroundStyle(.secondary)
            if model.status.phase == .ready, model.status.elapsed > 0.1, !model.status.fromCache {
                Text(String(format: "建索引用时 %.1fs", model.status.elapsed))
                    .foregroundStyle(.tertiary)
            }
            Button("重建索引") { model.rescanAll() }
                .buttonStyle(.borderless)
        }
        .font(.callout)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    // MARK: 辅助

    private var itemCount: Int { model.status.items }

    private var phaseIcon: String {
        switch model.status.phase {
        case .scanning, .discovering, .reconciling: return "arrow.triangle.2.circlepath"
        case .ready: return "checkmark.circle"
        case .idle: return "circle"
        }
    }

    private func icon(for hit: Hit) -> String {
        hit.isDir ? "folder.fill" : (hit.isSymlink ? "link" : "doc")
    }
}
