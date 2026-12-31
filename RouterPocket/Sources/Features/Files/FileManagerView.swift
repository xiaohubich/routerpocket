import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct FileManagerView: View {
    @EnvironmentObject var store: AppStore
    @StateObject private var model = FileBrowserModel()
    @State private var showWeb = false
    @State private var showNewFolder = false
    @State private var newFolderName = ""
    @State private var renameTarget: RemoteEntry?
    @State private var renameText = ""
    @State private var deleteTarget: RemoteEntry?
    @State private var previewEntry: RemoteEntry?
    @State private var showImporter = false

    var body: some View {
        NavigationStack {
            ZStack(alignment: .bottom) {
                ScrollView {
                    VStack(spacing: 10) {
                        locationStrip
                        pathBar
                        if !model.entries.isEmpty { searchField }
                        if let errorText = model.errorText, !model.helperUnavailable {
                            ErrorBanner(text: errorText)
                        }
                        if let notice = model.notice {
                            noticeBanner(notice)
                        }
                        mainContent
                        if !model.visibleEntries.isEmpty {
                            footer
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                }
                .refreshable {
                    await model.loadMounts()
                    await model.reload()
                }

                if let busy = model.busyText {
                    transferCard(busy)
                }
            }
            .background(Theme.bg.ignoresSafeArea())
            .navigationTitle("文件")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    if model.currentPath != "/" {
                        Button {
                            model.goUp()
                        } label: {
                            Image(systemName: "chevron.left")
                                .foregroundStyle(Theme.accent)
                        }
                        .disabled(model.isLoading)
                    }
                }
                ToolbarItemGroup(placement: .navigationBarTrailing) {
                    Button {
                        showWeb = true
                    } label: {
                        Image(systemName: "globe")
                            .foregroundStyle(Theme.accent)
                    }
                    Menu {
                        menuContent
                    } label: {
                        Image(systemName: "ellipsis.circle")
                            .foregroundStyle(Theme.accent)
                    }
                }
            }
            .task {
                model.attach(store)
                await model.startIfNeeded()
            }
            .onChange(of: store.activeProfileID) { _ in
                model.reset()
                Task {
                    model.attach(store)
                    await model.startIfNeeded()
                }
            }
            .sheet(isPresented: $showWeb) {
                LuCIWebView()
            }
            .sheet(item: $previewEntry) { entry in
                FilePreviewView(entry: entry, model: model)
                    .environmentObject(store)
            }
            .fileImporter(isPresented: $showImporter,
                          allowedContentTypes: [.item],
                          allowsMultipleSelection: true) { result in
                switch result {
                case .success(let urls):
                    model.upload(urls: urls)
                case .failure(let error):
                    model.errorText = error.localizedDescription
                }
            }
            .alert("新建文件夹", isPresented: $showNewFolder) {
                TextField("文件夹名称", text: $newFolderName)
                Button("创建") {
                    model.createFolder(named: newFolderName)
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("将在 \(model.currentPath) 下创建")
            }
            .alert("重命名", isPresented: renamePresented) {
                TextField("新名称", text: $renameText)
                Button("确定") {
                    if let target = renameTarget {
                        model.rename(target, to: renameText)
                    }
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text(renameTarget?.path ?? "")
            }
            .confirmationDialog(deleteTitle, isPresented: deletePresented, titleVisibility: .visible, presenting: deleteTarget) { target in
                Button("删除", role: .destructive) {
                    model.delete(target)
                }
                Button("取消", role: .cancel) {}
            } message: { target in
                Text(target.isDirectory
                     ? "将递归删除文件夹“\(target.name)”及其中所有内容，无法恢复。"
                     : "将删除文件“\(target.name)”，无法恢复。")
            }
        }
    }

    // MARK: 顶部：存储位置与路径

    private var locationStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                locationChip(title: "根目录",
                             subtitle: "整个文件系统",
                             icon: "internaldrive",
                             active: model.currentPath == "/") {
                    Task { await model.load("/") }
                }
                ForEach(model.mounts.filter { $0.mount != "/" }) { mount in
                    locationChip(title: mount.displayName,
                                 subtitle: "可用 \(Fmt.bytes(mount.avail))",
                                 icon: mountIcon(mount),
                                 active: isActive(mount: mount.mount)) {
                        Task { await model.load(mount.mount) }
                    }
                }
            }
            .padding(.vertical, 2)
        }
    }

    private func mountIcon(_ mount: RemoteMount) -> String {
        if mount.mount.hasPrefix("/mnt") || mount.mount.hasPrefix("/media") || mount.mount.hasPrefix("/srv") {
            return "externaldrive.fill"
        }
        return "internaldrive.fill"
    }

    private func isActive(mount: String) -> Bool {
        if mount == "/" { return model.currentPath == "/" }
        return model.currentPath == mount || model.currentPath.hasPrefix(mount + "/")
    }

    private func locationChip(title: String, subtitle: String, icon: String,
                              active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 7) {
                Image(systemName: icon)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(active ? Theme.accent : Theme.textSecondary)
                VStack(alignment: .leading, spacing: 1) {
                    Text(title)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(active ? .white : Theme.textSecondary)
                        .lineLimit(1)
                    Text(subtitle)
                        .font(.system(size: 9))
                        .foregroundStyle(Theme.textTertiary)
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(active ? Theme.accent.opacity(0.14) : Theme.card,
                        in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(active ? Theme.accent.opacity(0.45) : Theme.cardStroke, lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
    }

    private struct Crumb: Identifiable {
        let id: Int
        let title: String
        let path: String
    }

    private var crumbs: [Crumb] {
        var items: [Crumb] = [Crumb(id: 0, title: "根目录", path: "/")]
        if model.currentPath != "/" {
            var acc = ""
            for (index, comp) in model.currentPath.split(separator: "/").enumerated() {
                acc += "/" + comp
                items.append(Crumb(id: index + 1, title: String(comp), path: acc))
            }
        }
        return items
    }

    private var pathBar: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    ForEach(crumbs) { crumb in
                        if crumb.id > 0 {
                            Image(systemName: "chevron.right")
                                .font(.system(size: 9, weight: .semibold))
                                .foregroundStyle(Theme.textTertiary)
                        }
                        let isCurrent = crumb.id == crumbs.last?.id
                        Button {
                            guard !isCurrent else { return }
                            Task { await model.load(crumb.path) }
                        } label: {
                            Text(crumb.title)
                                .font(.system(size: 12, weight: isCurrent ? .semibold : .regular,
                                              design: .monospaced))
                                .foregroundStyle(isCurrent ? .white : Theme.blue)
                                .lineLimit(1)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 5)
                                .background(isCurrent ? Color.white.opacity(0.08) : Color.clear,
                                            in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        }
                        .buttonStyle(.plain)
                        .id(crumb.id)
                    }
                    if model.isLoading {
                        ProgressView()
                            .tint(Theme.accent)
                            .scaleEffect(0.7)
                            .padding(.leading, 4)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
            }
            .background(Theme.card, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(Theme.cardStroke, lineWidth: 1)
            )
            .onChange(of: model.currentPath) { _ in
                if let last = crumbs.last {
                    withAnimation(.easeOut(duration: 0.2)) {
                        proxy.scrollTo(last.id, anchor: .trailing)
                    }
                }
            }
        }
    }

    private var searchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 13))
                .foregroundStyle(Theme.textTertiary)
            TextField("在当前文件夹中筛选", text: $model.searchText)
                .font(.system(size: 14))
                .foregroundStyle(.white)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            if !model.searchText.isEmpty {
                Button {
                    model.searchText = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 13))
                        .foregroundStyle(Theme.textTertiary)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(Theme.card, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Theme.cardStroke, lineWidth: 1)
        )
    }

    private func noticeBanner(_ text: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 12))
                .foregroundStyle(Theme.accent)
            Text(text)
                .font(.system(size: 12))
                .foregroundStyle(Theme.accent)
            Spacer(minLength: 0)
        }
        .padding(10)
        .background(Theme.accent.opacity(0.10), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    // MARK: 内容区

    @ViewBuilder
    private var mainContent: some View {
        if model.helperUnavailable && model.entries.isEmpty {
            helperCard
        } else if model.isLoading && model.entries.isEmpty {
            ProgressView()
                .tint(Theme.accent)
                .padding(.vertical, 40)
        } else if model.visibleEntries.isEmpty {
            emptyState
        } else {
            ForEach(model.visibleEntries) { entry in
                FileEntryRow(entry: entry) {
                    open(entry)
                }
                .contextMenu {
                    contextMenu(for: entry)
                }
            }
        }
    }

    private func open(_ entry: RemoteEntry) {
        if entry.isDirectory {
            Task { await model.load(entry.path) }
        } else {
            previewEntry = entry
        }
    }

    @ViewBuilder
    private func contextMenu(for entry: RemoteEntry) -> some View {
        Button {
            renameText = entry.name
            renameTarget = entry
        } label: {
            Label("重命名", systemImage: "pencil")
        }
        Button {
            UIPasteboard.general.string = entry.path
            model.notice = "已复制路径"
        } label: {
            Label("复制路径", systemImage: "doc.on.doc")
        }
        Divider()
        Button(role: .destructive) {
            deleteTarget = entry
        } label: {
            Label("删除", systemImage: "trash")
        }
    }

    private var helperCard: some View {
        VStack(spacing: 10) {
            Image(systemName: "externaldrive.badge.xmark")
                .font(.system(size: 30))
                .foregroundStyle(Theme.amber)
            Text("文件管理需要新版路由助手")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.white)
            Text(model.errorText ?? "请到「设置 → 路由助手」查看安装命令，复制后在路由器的 SSH 或 LuCI 终端执行一次，再回来重试。旧版助手没有文件浏览 / 传输方法。")
                .font(.system(size: 12))
                .foregroundStyle(Theme.textSecondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            Button {
                Task { await model.retry() }
            } label: {
                Text("重新检测")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Theme.accent)
                    .padding(.horizontal, 18)
                    .padding(.vertical, 8)
                    .background(Theme.accent.opacity(0.12), in: Capsule())
            }
            .buttonStyle(.plain)
        }
        .frame(maxWidth: .infinity)
        .padding(18)
        .card()
    }

    private var emptyState: some View {
        VStack(spacing: 8) {
            Image(systemName: model.searchText.isEmpty ? "folder" : "magnifyingglass")
                .font(.system(size: 28))
                .foregroundStyle(Theme.textTertiary)
            Text(model.searchText.isEmpty ? "这个文件夹是空的" : "没有匹配的文件")
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(Theme.textSecondary)
            Text(model.searchText.isEmpty
                 ? "点右上角「⋯」可新建文件夹或上传文件；隐藏文件可在菜单里打开显示"
                 : "试试其他关键词，或清空筛选")
                .font(.system(size: 11))
                .foregroundStyle(Theme.textTertiary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 36)
        .padding(.horizontal, 12)
    }

    private var footer: some View {
        Text("\(model.folderCount) 个文件夹 · \(model.fileCount) 个文件 · 点文件可预览 / 编辑，长按可重命名或删除")
            .font(.system(size: 10))
            .foregroundStyle(Theme.textTertiary)
            .multilineTextAlignment(.center)
            .padding(.top, 4)
            .padding(.horizontal, 4)
    }

    private func transferCard(_ title: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                ProgressView()
                    .tint(Theme.accent)
                    .scaleEffect(0.75)
                Text(title)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 6)
                Button("取消") {
                    model.cancelUpload()
                }
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Theme.red)
                .buttonStyle(.plain)
            }
            ProgressView(value: model.progress ?? 0)
                .tint(Theme.accent)
            Text(model.progress.map { "\(Int($0 * 100))%" } ?? "准备中…")
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(Theme.textTertiary)
        }
        .padding(12)
        .card()
        .padding(.horizontal, 16)
        .padding(.bottom, 8)
    }

    // MARK: 菜单与弹窗绑定

    @ViewBuilder
    private var menuContent: some View {
        Button {
            newFolderName = ""
            showNewFolder = true
        } label: {
            Label("新建文件夹", systemImage: "folder.badge.plus")
        }
        Button {
            showImporter = true
        } label: {
            Label("上传文件", systemImage: "square.and.arrow.up")
        }
        Divider()
        Menu {
            ForEach(FileSort.allCases) { option in
                Button(option == model.sort ? "\(option.title) ✓" : option.title) {
                    model.sort = option
                }
            }
            Divider()
            Button(model.ascending ? "升序排列 ✓" : "升序排列") {
                model.ascending = true
            }
            Button(!model.ascending ? "降序排列 ✓" : "降序排列") {
                model.ascending = false
            }
        } label: {
            Label("排序：\(model.sort.title)", systemImage: "arrow.up.arrow.down")
        }
        Button {
            model.showHidden.toggle()
        } label: {
            Label(model.showHidden ? "不显示隐藏文件" : "显示隐藏文件",
                  systemImage: model.showHidden ? "eye.slash" : "eye")
        }
        Divider()
        Button {
            Task {
                await model.loadMounts()
                await model.reload()
            }
        } label: {
            Label("刷新", systemImage: "arrow.clockwise")
        }
    }

    private var renamePresented: Binding<Bool> {
        Binding(get: { renameTarget != nil },
                set: { if !$0 { renameTarget = nil } })
    }

    private var deletePresented: Binding<Bool> {
        Binding(get: { deleteTarget != nil },
                set: { if !$0 { deleteTarget = nil } })
    }

    private var deleteTitle: String {
        guard let target = deleteTarget else { return "删除" }
        return "删除“\(target.name)”？"
    }
}

// MARK: - 文件行

struct FileEntryRow: View {
    let entry: RemoteEntry
    var onTap: () -> Void

    var body: some View {
        Button(action: onTap) {
            HStack(spacing: 12) {
                ZStack {
                    Circle()
                        .fill(Theme.bg)
                        .frame(width: 38, height: 38)
                    Image(systemName: FileVisual.icon(for: entry))
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(FileVisual.color(for: entry))
                }
                VStack(alignment: .leading, spacing: 3) {
                    Text(entry.name)
                        .font(.system(size: 14, weight: entry.isDirectory ? .semibold : .regular))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(subtitle)
                        .font(.system(size: 11))
                        .foregroundStyle(Theme.textTertiary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer(minLength: 6)
                if entry.isDirectory {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Theme.textTertiary)
                }
            }
            .padding(12)
            .card()
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var subtitle: String {
        switch entry.kind {
        case .directory:
            if let mtime = entry.mtime { return "文件夹 · \(FileVisual.dateText(mtime))" }
            return "文件夹"
        case .link:
            if let target = entry.linkTarget { return "符号链接 → \(target)" }
            return "符号链接"
        case .file:
            if let mtime = entry.mtime {
                return "\(Fmt.bytes(entry.size)) · \(FileVisual.dateText(mtime))"
            }
            return Fmt.bytes(entry.size)
        case .other:
            return "特殊文件"
        }
    }
}

// MARK: - 图标、颜色与文件类型

enum FileVisual {
    static let imageExts: Set<String> = ["jpg", "jpeg", "png", "gif", "webp", "heic", "heif", "bmp", "tif", "tiff", "ico"]
    static let textExts: Set<String> = [
        "txt", "md", "markdown", "log", "conf", "cfg", "ini", "json", "xml", "yaml", "yml",
        "sh", "py", "js", "ts", "css", "html", "htm", "lua", "uci", "list", "hosts", "csv",
        "tsv", "toml", "properties", "sql", "swift", "c", "h", "cpp", "go", "rs", "java",
        "patch", "diff", "service", "disabled", "seed", "rules", "cnf", "pem", "crt", "key", "svg"
    ]
    static let videoExts: Set<String> = ["mp4", "mov", "mkv", "avi", "webm", "m4v", "ts", "rmvb", "flv", "wmv", "mpg", "mpeg"]
    static let audioExts: Set<String> = ["mp3", "flac", "wav", "aac", "m4a", "ogg", "opus", "ape", "wma"]
    static let archiveExts: Set<String> = ["zip", "rar", "7z", "tar", "gz", "bz2", "xz", "tgz", "iso", "img", "dmg", "ipk", "apk", "deb"]
    static let pdfExts: Set<String> = ["pdf"]
    static let binaryExts: Set<String> = videoExts
        .union(audioExts)
        .union(archiveExts)
        .union(pdfExts)
        .union(["pptx", "ppt", "xlsx", "xls", "docx", "doc", "rtf", "epub", "mobi"])
        .union(["bin", "exe", "dll", "so", "o", "a", "db", "sqlite", "sqlite3", "class", "jar", "woff", "woff2", "ttf", "otf", "psd", "ai"])

    private static let sameYearFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = "MM-dd HH:mm"
        return f
    }()

    private static let fullFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = "yyyy-MM-dd HH:mm"
        return f
    }()

    static func ext(_ name: String) -> String {
        (name as NSString).pathExtension.lowercased()
    }

    static func dateText(_ date: Date?) -> String {
        guard let date else { return "时间未知" }
        if Calendar.current.isDate(date, equalTo: Date(), toGranularity: .year) {
            return sameYearFormatter.string(from: date)
        }
        return fullFormatter.string(from: date)
    }

    static func isKnownBinary(_ name: String) -> Bool {
        binaryExts.contains(ext(name))
    }

    static func icon(for entry: RemoteEntry) -> String {
        switch entry.kind {
        case .directory: return "folder.fill"
        case .link: return "link"
        case .other: return "gearshape.fill"
        case .file: break
        }
        let e = ext(entry.name)
        if imageExts.contains(e) { return "photo.fill" }
        if videoExts.contains(e) { return "film.fill" }
        if audioExts.contains(e) { return "music.note" }
        if pdfExts.contains(e) { return "doc.richtext.fill" }
        if archiveExts.contains(e) { return "archivebox.fill" }
        if textExts.contains(e) { return "doc.text.fill" }
        return "doc.fill"
    }

    static func color(for entry: RemoteEntry) -> Color {
        switch entry.kind {
        case .directory: return Theme.amber
        case .link: return Theme.blue
        case .other: return Theme.textSecondary
        case .file: break
        }
        let e = ext(entry.name)
        if imageExts.contains(e) { return Theme.blue }
        if videoExts.contains(e) { return Color(hex: 0xB58CFF) }
        if audioExts.contains(e) { return Color(hex: 0xFF8FB3) }
        if pdfExts.contains(e) { return Theme.red }
        if archiveExts.contains(e) { return Color(hex: 0xD9A15B) }
        if textExts.contains(e) { return Theme.accent }
        return Theme.textSecondary
    }

    static func typeDescription(for entry: RemoteEntry) -> String {
        switch entry.kind {
        case .directory: return "文件夹"
        case .link: return "符号链接"
        case .other: return "特殊文件"
        case .file: break
        }
        let e = ext(entry.name)
        guard !e.isEmpty else { return "文件" }
        if imageExts.contains(e) { return "图片 · \(e.uppercased())" }
        if videoExts.contains(e) { return "视频 · \(e.uppercased())" }
        if audioExts.contains(e) { return "音频 · \(e.uppercased())" }
        if pdfExts.contains(e) { return "PDF 文档" }
        if archiveExts.contains(e) { return "压缩包 / 镜像 · \(e.uppercased())" }
        if textExts.contains(e) { return "文本 · \(e.uppercased())" }
        return "文件 · \(e.uppercased())"
    }
}
