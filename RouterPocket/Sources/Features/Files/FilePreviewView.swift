import SwiftUI
import UIKit

/// 文件预览 / 文本编辑 / 分享 / 重命名 / 删除。
struct FilePreviewView: View {
    @EnvironmentObject var store: AppStore
    @Environment(\.dismiss) private var dismiss

    let entry: RemoteEntry
    @ObservedObject var model: FileBrowserModel

    private enum Mode: Equatable {
        case loading, text, image, binary
    }

    @State private var mode: Mode = .loading
    @State private var text = ""
    @State private var savedText = ""
    @State private var fileData: Data?
    @State private var image: UIImage?
    @State private var infoMessage = ""
    @State private var note = ""
    @State private var errorText: String?
    @State private var loadedAll = false
    @State private var isEditing = false
    @State private var saving = false
    @State private var busyText: String?
    @State private var progress: Double = 0
    @State private var showRename = false
    @State private var renameText = ""
    @State private var showDeleteConfirm = false

    private let textLimit = 400 * 1024
    private let imageLimit: Int64 = 16 * 1024 * 1024

    var body: some View {
        NavigationStack {
            Group {
                switch mode {
                case .loading:
                    loadingView
                case .text:
                    textModeView
                case .image:
                    imageModeView
                case .binary:
                    binaryModeView
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Theme.bg.ignoresSafeArea())
            .navigationTitle(entry.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                toolbarContent
            }
            .task {
                await load()
            }
            .alert("重命名", isPresented: $showRename) {
                TextField("新名称", text: $renameText)
                Button("确定") { performRename() }
                Button("取消", role: .cancel) {}
            } message: {
                Text(entry.path)
            }
            .confirmationDialog("删除“\(entry.name)”？", isPresented: $showDeleteConfirm, titleVisibility: .visible) {
                Button("删除", role: .destructive) {
                    Task { await performDelete() }
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("删除后无法恢复")
            }
        }
    }

    // MARK: 工具栏

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        ToolbarItem(placement: .navigationBarLeading) {
            if isEditing {
                Button("取消") {
                    cancelEditing()
                }
                .foregroundStyle(Theme.textSecondary)
                .disabled(saving)
            } else {
                Button("关闭") {
                    dismiss()
                }
                .foregroundStyle(Theme.accent)
            }
        }
        ToolbarItem(placement: .navigationBarTrailing) {
            if isEditing {
                Button(saving ? "保存中…" : "保存") {
                    saveEdits()
                }
                .foregroundStyle(Theme.accent)
                .disabled(saving || text == savedText)
            } else {
                Menu {
                    previewMenu
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .foregroundStyle(Theme.accent)
                }
            }
        }
    }

    @ViewBuilder
    private var previewMenu: some View {
        if mode == .text && loadedAll {
            Button {
                startEditing()
            } label: {
                Label("编辑文本", systemImage: "pencil")
            }
        }
        Button {
            prepareShare()
        } label: {
            Label(shareLabel, systemImage: "square.and.arrow.up")
        }
        Divider()
        Button {
            renameText = entry.name
            showRename = true
        } label: {
            Label("重命名", systemImage: "character.cursor.ibeam")
        }
        Button(role: .destructive) {
            showDeleteConfirm = true
        } label: {
            Label("删除", systemImage: "trash")
        }
    }

    private var shareLabel: String {
        switch mode {
        case .text: return "分享文本"
        case .image: return "分享 / 保存到本机"
        case .binary: return "下载并分享"
        case .loading: return "分享"
        }
    }

    // MARK: 加载

    private func load() async {
        errorText = nil
        let ext = FileVisual.ext(entry.name)

        if FileVisual.imageExts.contains(ext) {
            if entry.size > imageLimit {
                mode = .binary
                infoMessage = "图片大小 \(Fmt.bytes(entry.size)) 超过 16 MB，App 内不预览；可下载后分享"
                return
            }
            await loadImage()
            return
        }

        if FileVisual.isKnownBinary(entry.name) {
            mode = .binary
            infoMessage = "此类型文件不支持在 App 内直接预览，可下载后分享到其他 App 打开"
            return
        }

        // 文本或未知扩展名：读取前缀后按内容判断是否为 UTF-8 文本
        do {
            let data = try await store.readRemotePrefix(path: entry.path, length: textLimit, totalBytes: entry.size)
            if let str = String(data: data, encoding: .utf8), !data.contains(0) {
                text = str
                savedText = str
                fileData = data
                loadedAll = Int64(data.count) >= entry.size || data.count < textLimit
                if !loadedAll {
                    note = "文件较大（\(Fmt.bytes(entry.size))），仅显示前 \(Fmt.bytes(Int64(textLimit)))，无法在 App 内编辑"
                }
                mode = .text
            } else {
                mode = .binary
                infoMessage = "该文件不是 UTF-8 文本，无法在 App 内预览；可下载后分享到其他 App 打开"
            }
        } catch {
            mode = .binary
            infoMessage = "读取文件失败"
            errorText = store.friendly(error)
        }
    }

    private func loadImage() async {
        mode = .loading
        busyText = "正在加载图片"
        progress = 0
        errorText = nil
        do {
            let data = try await store.downloadRemoteFile(path: entry.path, size: entry.size) { value in
                progress = value
            }
            busyText = nil
            guard let decoded = UIImage(data: data) else {
                mode = .binary
                infoMessage = "无法解码这张图片（格式不受支持或文件已损坏）"
                return
            }
            image = decoded
            fileData = data
            mode = .image
        } catch {
            busyText = nil
            mode = .binary
            infoMessage = "图片加载失败"
            errorText = store.friendly(error)
        }
    }

    // MARK: 各模式界面

    private var loadingView: some View {
        VStack(spacing: 14) {
            ProgressView()
                .tint(Theme.accent)
            Text(busyText ?? "正在读取…")
                .font(.system(size: 13))
                .foregroundStyle(Theme.textSecondary)
            if busyText != nil {
                ProgressView(value: progress)
                    .tint(Theme.accent)
                    .frame(width: 180)
                Text("\(Int(progress * 100))%")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(Theme.textTertiary)
            }
        }
        .padding(30)
    }

    @ViewBuilder
    private var textModeView: some View {
        if isEditing {
            VStack(spacing: 10) {
                if let errorText {
                    ErrorBanner(text: errorText)
                }
                if saving {
                    HStack(spacing: 8) {
                        ProgressView(value: progress)
                            .tint(Theme.accent)
                        Text("正在保存 \(Int(progress * 100))%")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(Theme.textSecondary)
                    }
                }
                TextEditor(text: $text)
                    .font(.system(size: 13, design: .monospaced))
                    .foregroundStyle(Color(hex: 0xD6E2F0))
                    .scrollContentBackground(.hidden)
                    .padding(8)
                    .background(Color.black.opacity(0.28), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .strokeBorder(Theme.cardStroke, lineWidth: 1)
                    )
                    .disabled(saving)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    banners
                    Text(text.isEmpty ? "（空文件）" : text)
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(text.isEmpty ? Theme.textTertiary : Color(hex: 0xD6E2F0))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(14)
                        .background(Color.black.opacity(0.22), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .strokeBorder(Theme.cardStroke, lineWidth: 1)
                        )
                    bottomActions
                    infoCard
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
            }
        }
    }

    private var imageModeView: some View {
        ScrollView {
            VStack(spacing: 12) {
                banners
                if let image {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFit()
                        .frame(maxWidth: .infinity)
                        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                        .background(Color.black.opacity(0.25), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                }
                if let image, let cg = image.cgImage {
                    Text("\(cg.width) × \(cg.height) 像素 · \(Fmt.bytes(entry.size))")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(Theme.textTertiary)
                }
                bottomActions
                infoCard
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
        }
    }

    private var binaryModeView: some View {
        ScrollView {
            VStack(spacing: 12) {
                banners
                VStack(spacing: 10) {
                    ZStack {
                        Circle()
                            .fill(Theme.bg)
                            .frame(width: 64, height: 64)
                        Image(systemName: FileVisual.icon(for: entry))
                            .font(.system(size: 26, weight: .semibold))
                            .foregroundStyle(FileVisual.color(for: entry))
                    }
                    Text(entry.name)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.white)
                        .multilineTextAlignment(.center)
                    Text(infoMessage.isEmpty ? FileVisual.typeDescription(for: entry) : infoMessage)
                        .font(.system(size: 12))
                        .foregroundStyle(Theme.textSecondary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity)
                .padding(20)
                .card()

                if busyText != nil {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(busyText ?? "")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(.white)
                        ProgressView(value: progress)
                            .tint(Theme.accent)
                        Text("\(Int(progress * 100))%")
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(Theme.textTertiary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
                    .card()
                }

                bottomActions
                infoCard
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
        }
    }

    @ViewBuilder
    private var banners: some View {
        if let errorText {
            ErrorBanner(text: errorText)
        }
        if !note.isEmpty {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "info.circle.fill")
                    .font(.system(size: 12))
                    .foregroundStyle(Theme.blue)
                Text(note)
                    .font(.system(size: 12))
                    .foregroundStyle(Theme.blue)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
            .padding(10)
            .background(Theme.blue.opacity(0.10), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
    }

    @ViewBuilder
    private var bottomActions: some View {
        switch mode {
        case .text:
            HStack(spacing: 10) {
                if loadedAll {
                    actionButton(title: "编辑文本", icon: "pencil") {
                        startEditing()
                    }
                }
                actionButton(title: "分享文本", icon: "square.and.arrow.up") {
                    prepareShare()
                }
            }
        case .image:
            actionButton(title: "分享 / 保存到本机", icon: "square.and.arrow.up") {
                prepareShare()
            }
        case .binary:
            actionButton(title: busyText == nil ? "下载并分享" : "正在下载…", icon: "arrow.down.circle") {
                prepareShare()
            }
            .disabled(busyText != nil)
            .opacity(busyText == nil ? 1 : 0.6)
        case .loading:
            EmptyView()
        }
    }

    private func actionButton(title: String, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: icon)
                    .font(.system(size: 13, weight: .semibold))
                Text(title)
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1)
            }
            .foregroundStyle(Theme.accent)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 11)
            .background(Theme.accent.opacity(0.12), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    private var infoCard: some View {
        VStack(alignment: .leading, spacing: 7) {
            infoRow("类型", FileVisual.typeDescription(for: entry), mono: false)
            infoRow("大小", Fmt.bytes(entry.size), mono: true)
            if let mtime = entry.mtime {
                infoRow("修改时间", FileVisual.dateText(mtime), mono: true)
            }
            infoRow("完整路径", entry.path, mono: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .card()
    }

    private func infoRow(_ title: String, _ value: String, mono: Bool) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Text(title)
                .font(.system(size: 11))
                .foregroundStyle(Theme.textTertiary)
                .frame(width: 56, alignment: .leading)
            Text(value)
                .font(.system(size: 11, design: mono ? .monospaced : .default))
                .foregroundStyle(Theme.textSecondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: 编辑与保存

    private func startEditing() {
        guard loadedAll, mode == .text else { return }
        text = savedText
        isEditing = true
        errorText = nil
    }

    private func cancelEditing() {
        guard !saving else { return }
        text = savedText
        isEditing = false
        errorText = nil
    }

    private func saveEdits() {
        guard loadedAll, !saving else { return }
        let data = Data(text.utf8)
        if Int64(data.count) > AppStore.maxTransferBytes {
            errorText = "文本超过 \(Fmt.bytes(AppStore.maxTransferBytes))，无法在 App 内保存"
            return
        }
        saving = true
        progress = 0
        errorText = nil
        let newline = text
        Task {
            do {
                try await store.writeRemoteFile(path: entry.path, data: data) { value in
                    progress = value
                }
                savedText = newline
                text = newline
                fileData = data
                isEditing = false
                saving = false
                await model.reload()
                model.notice = "已保存“\(entry.name)”"
            } catch {
                saving = false
                errorText = store.friendly(error)
            }
        }
    }

    // MARK: 分享 / 下载

    private func prepareShare() {
        errorText = nil
        switch mode {
        case .text:
            if let data = text.data(using: .utf8) {
                presentShare(data: data, name: entry.name)
            }
        case .image:
            if let data = fileData {
                presentShare(data: data, name: entry.name)
            } else if let image, let data = image.jpegData(compressionQuality: 0.95) {
                presentShare(data: data, name: entry.name)
            }
        case .binary:
            Task { await downloadForShare() }
        case .loading:
            break
        }
    }

    private func downloadForShare() async {
        guard busyText == nil else { return }
        busyText = "正在下载"
        progress = 0
        do {
            let data = try await store.downloadRemoteFile(path: entry.path, size: entry.size) { value in
                progress = value
            }
            fileData = data
            busyText = nil
            presentShare(data: data, name: entry.name)
        } catch {
            busyText = nil
            errorText = store.friendly(error)
        }
    }

    private func presentShare(data: Data, name: String) {
        do {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("RouterPocketShare", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            // 清掉上一次分享留下的临时副本，避免旧的同名文件占用空间
            if let old = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) {
                for url in old { try? FileManager.default.removeItem(at: url) }
            }
            let safeName = name.replacingOccurrences(of: "/", with: "_")
            let url = dir.appendingPathComponent(safeName.isEmpty ? "file" : safeName)
            try data.write(to: url, options: .atomic)
            SharePresenter.present(items: [url])
        } catch {
            errorText = "准备分享文件失败：\(error.localizedDescription)"
        }
    }

    // MARK: 重命名 / 删除

    private func performRename() {
        let name = renameText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name != ".", name != "..", !name.contains("/") else {
            errorText = "名称不能为空，也不能包含 /"
            return
        }
        guard name != entry.name else { return }
        let dest = FileBrowserModel.siblingPath(of: entry.path, newName: name)
        Task {
            do {
                try await store.renameRemotePath(from: entry.path, to: dest)
                await model.reload()
                dismiss()
            } catch {
                errorText = store.friendly(error)
            }
        }
    }

    private func performDelete() async {
        do {
            try await store.deleteRemotePath(entry.path)
            await model.reload()
            dismiss()
        } catch {
            errorText = store.friendly(error)
        }
    }
}

// MARK: - 系统分享面板

/// 直接从当前最上层的 UIViewController 弹出系统分享面板。
/// 之前放在 SwiftUI 的 .sheet 里嵌套呈现，UIActivityViewController 在 iOS 16+ 上
/// 会显示成一张空白页（尤其是从预览页这个 sheet 里再弹 sheet 时）。
@MainActor
enum SharePresenter {
    static func present(items: [Any]) {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let scene = scenes.first(where: { $0.activationState == .foregroundActive }) ?? scenes.first
        guard let window = scene?.windows.first(where: { $0.isKeyWindow }) ?? scene?.windows.first else { return }
        var host = window.rootViewController
        while let presented = host?.presentedViewController, !presented.isBeingDismissed {
            host = presented
        }
        guard let top = host else { return }
        let controller = UIActivityViewController(activityItems: items, applicationActivities: nil)
        if let popover = controller.popoverPresentationController {
            popover.sourceView = top.view
            popover.sourceRect = CGRect(x: top.view.bounds.midX, y: top.view.bounds.midY, width: 0, height: 0)
            popover.permittedArrowDirections = []
        }
        Task { @MainActor in
            // 从菜单触发时菜单收起有一小段动画；若宿主正在收起旧弹层，稍等再试，避免 present 被系统忽略而没有界面
            for attempt in 0..<5 {
                try? await Task.sleep(nanoseconds: attempt == 0 ? 80_000_000 : 150_000_000)
                if top.presentedViewController == nil {
                    top.present(controller, animated: true)
                    return
                }
            }
        }
    }
}
