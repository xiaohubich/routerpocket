import SwiftUI

struct ConsoleView: View {
    @EnvironmentObject var store: AppStore
    @State private var path = "/etc/config"
    @State private var entries: [RouterFile] = []
    @State private var isLoading = false
    @State private var errorText: String?
    @State private var openedFile: RouterFile?
    @State private var showWeb = false

    private var parentPath: String? {
        guard path != "/" else { return nil }
        let parent = (path as NSString).deletingLastPathComponent
        return parent.isEmpty ? "/" : parent
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 10) {
                    pathBar

                    if let errorText {
                        ErrorBanner(text: errorText)
                    }

                    if isLoading && entries.isEmpty {
                        ProgressView()
                            .tint(Theme.accent)
                            .padding(.vertical, 40)
                    } else {
                        ForEach(entries) { item in
                            Button {
                                if item.isDirectory {
                                    Task { await load(item.path) }
                                } else {
                                    openedFile = item
                                }
                            } label: {
                                FileRow(item: item)
                            }
                            .buttonStyle(.plain)
                        }
                    }

                    webHint
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
            }
            .background(Theme.bg.ignoresSafeArea())
            .navigationTitle("终端")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    if let parent = parentPath {
                        Button {
                            Task { await load(parent) }
                        } label: {
                            Image(systemName: "chevron.left")
                                .foregroundStyle(Theme.accent)
                        }
                    }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button {
                        showWeb = true
                    } label: {
                        Image(systemName: "globe")
                            .foregroundStyle(Theme.accent)
                    }
                }
            }
            .sheet(item: $openedFile) { file in
                FileViewer(path: file.path)
            }
            .sheet(isPresented: $showWeb) {
                LuCIWebView()
            }
            .task {
                if entries.isEmpty { await load(path) }
            }
            .refreshable { await load(path) }
        }
    }

    private var pathBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "folder.fill")
                .font(.system(size: 12))
                .foregroundStyle(Theme.amber)
            Text(path)
                .font(.system(size: 13, design: .monospaced))
                .foregroundStyle(.white)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 0)
            if isLoading {
                ProgressView().tint(Theme.accent)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .card()
    }

    private var webHint: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "terminal.fill")
                    .font(.system(size: 12))
                    .foregroundStyle(Theme.accent)
                Text("需要交互式终端？")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white)
            }
            Text("点右上角地球图标打开 LuCI 网页版，可访问 ttyd 终端（若已安装 luci-app-ttyd）以及完整的系统设置。App 会尝试用已保存的密码自动登录。")
                .font(.system(size: 11))
                .foregroundStyle(Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .card()
    }

    private func load(_ newPath: String) async {
        isLoading = true
        defer { isLoading = false }
        do {
            let list = try await store.listDirectory(newPath)
            entries = list
            path = newPath
            errorText = nil
        } catch {
            errorText = store.friendly(error)
        }
    }
}

struct FileRow: View {
    let item: RouterFile

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: item.isDirectory ? "folder.fill" : "doc.text.fill")
                .font(.system(size: 15))
                .foregroundStyle(item.isDirectory ? Theme.amber : Theme.textSecondary)
                .frame(width: 24)
            Text(item.name)
                .font(.system(size: 14, weight: item.isDirectory ? .semibold : .regular, design: .monospaced))
                .foregroundStyle(.white)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 6)
            if item.isDirectory {
                Image(systemName: "chevron.right")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Theme.textTertiary)
            } else {
                Text(Fmt.bytes(item.size))
                    .font(.system(size: 10))
                    .foregroundStyle(Theme.textTertiary)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 11)
        .card()
    }
}

struct FileViewer: View {
    @EnvironmentObject var store: AppStore
    @Environment(\.dismiss) private var dismiss
    let path: String
    @State private var content: String?
    @State private var errorText: String?

    var body: some View {
        NavigationStack {
            ScrollView([.horizontal, .vertical]) {
                if let content {
                    Text(content)
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(Color(hex: 0xD6E2F0))
                        .textSelection(.enabled)
                        .padding(14)
                } else if let errorText {
                    Text(errorText)
                        .font(.system(size: 13))
                        .foregroundStyle(Theme.red)
                        .padding(20)
                } else {
                    ProgressView()
                        .tint(Theme.accent)
                        .padding(40)
                }
            }
            .background(Theme.bg.ignoresSafeArea())
            .navigationTitle((path as NSString).lastPathComponent)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("关闭") { dismiss() }
                        .foregroundStyle(Theme.accent)
                }
            }
            .task {
                do {
                    content = try await store.readFile(path)
                } catch {
                    errorText = store.friendly(error)
                }
            }
        }
    }
}
