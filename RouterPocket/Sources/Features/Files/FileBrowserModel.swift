import Foundation
import SwiftUI

enum FileSort: String, CaseIterable, Identifiable {
    case name, date, size

    var id: String { rawValue }

    var title: String {
        switch self {
        case .name: return "名称"
        case .date: return "修改时间"
        case .size: return "大小"
        }
    }
}

/// 文件管理页的状态与文件操作（浏览、新建、重命名、删除、上传）。
@MainActor
final class FileBrowserModel: ObservableObject {
    @Published var currentPath = "/"
    @Published var entries: [RemoteEntry] = []
    @Published var mounts: [RemoteMount] = []
    @Published var isLoading = false
    @Published var errorText: String?
    @Published var notice: String?
    @Published var searchText = ""
    @Published var showHidden = false
    @Published var sort: FileSort = .name
    @Published var ascending = true
    @Published var helperUnavailable = false
    /// 上传进度：非空时界面显示进度卡片
    @Published var busyText: String?
    @Published var progress: Double?

    private(set) weak var store: AppStore?
    private var transferTask: Task<Void, Never>?
    private var hasStarted = false

    // MARK: 绑定与生命周期

    func attach(_ store: AppStore) {
        self.store = store
    }

    func startIfNeeded() async {
        guard !hasStarted, let store, store.isLoggedIn else { return }
        hasStarted = true
        await loadMounts()
        await load(currentPath)
    }

    /// 切换路由器或断开连接后重置
    func reset() {
        transferTask?.cancel()
        transferTask = nil
        hasStarted = false
        currentPath = "/"
        entries = []
        mounts = []
        errorText = nil
        notice = nil
        searchText = ""
        busyText = nil
        progress = nil
        helperUnavailable = false
    }

    // MARK: 数据加载

    func loadMounts() async {
        guard let store else { return }
        do {
            mounts = try await store.fetchMounts()
            helperUnavailable = false
        } catch {
            // 助手缺失时由随后的目录加载给出具体提示，这里只记录状态
            if !store.fileHelperReady { helperUnavailable = true }
        }
    }

    func load(_ path: String) async {
        guard let store, !path.isEmpty else { return }
        isLoading = true
        errorText = nil
        notice = nil
        do {
            let list = try await store.listRemoteDirectory(path)
            entries = list
            currentPath = path
            searchText = ""
            helperUnavailable = false
            isLoading = false
            if mounts.isEmpty { await loadMounts() }
        } catch {
            isLoading = false
            helperUnavailable = (store.fileHelperReady == false)
            errorText = store.friendly(error)
        }
    }

    func reload() async {
        await load(currentPath)
    }

    func retry() async {
        errorText = nil
        await loadMounts()
        await load(currentPath)
    }

    func goUp() {
        guard currentPath != "/" else { return }
        let parent = (currentPath as NSString).deletingLastPathComponent
        Task { await load(parent.isEmpty ? "/" : parent) }
    }

    // MARK: 排序与过滤

    var visibleEntries: [RemoteEntry] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var list = entries.filter { entry in
            if !showHidden && entry.name.hasPrefix(".") { return false }
            if !q.isEmpty && !entry.name.lowercased().contains(q) { return false }
            return true
        }
        list.sort { lhs, rhs in
            if lhs.isDirectory != rhs.isDirectory { return lhs.isDirectory }
            return isOrderedBefore(lhs, rhs)
        }
        return list
    }

    private func isOrderedBefore(_ a: RemoteEntry, _ b: RemoteEntry) -> Bool {
        let primary: ComparisonResult
        switch sort {
        case .name:
            primary = a.name.localizedStandardCompare(b.name)
        case .size:
            if a.size == b.size { primary = .orderedSame }
            else { primary = a.size < b.size ? .orderedAscending : .orderedDescending }
        case .date:
            let da = a.mtime ?? .distantPast
            let db = b.mtime ?? .distantPast
            if da == db { primary = .orderedSame }
            else { primary = da < db ? .orderedAscending : .orderedDescending }
        }
        if primary == .orderedSame {
            return a.name.localizedStandardCompare(b.name) == .orderedAscending
        }
        return ascending ? (primary == .orderedAscending) : (primary == .orderedDescending)
    }

    var folderCount: Int {
        visibleEntries.filter { $0.isDirectory }.count
    }

    var fileCount: Int {
        visibleEntries.count - folderCount
    }

    // MARK: 路径

    func childPath(_ name: String) -> String {
        currentPath == "/" ? "/" + name : currentPath + "/" + name
    }

    static func siblingPath(of path: String, newName: String) -> String {
        let parent = (path as NSString).deletingLastPathComponent
        return parent == "/" ? "/" + newName : parent + "/" + newName
    }

    // MARK: 新建 / 重命名 / 删除

    func createFolder(named rawName: String) {
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let store else { return }
        guard !name.isEmpty, name != ".", name != "..", !name.contains("/") else {
            errorText = "文件夹名称不能为空，也不能包含 /"
            return
        }
        let path = childPath(name)
        Task {
            do {
                try await store.createRemoteDirectory(path)
                await load(currentPath)
                if errorText == nil { notice = "已新建文件夹“\(name)”" }
            } catch {
                errorText = store.friendly(error)
            }
        }
    }

    func rename(_ entry: RemoteEntry, to rawName: String) {
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let store else { return }
        guard !name.isEmpty, name != ".", name != "..", !name.contains("/") else {
            errorText = "名称不能为空，也不能包含 /"
            return
        }
        guard name != entry.name else { return }
        let dest = Self.siblingPath(of: entry.path, newName: name)
        Task {
            do {
                try await store.renameRemotePath(from: entry.path, to: dest)
                await load(currentPath)
                if errorText == nil { notice = "已重命名为“\(name)”" }
            } catch {
                errorText = store.friendly(error)
            }
        }
    }

    func delete(_ entry: RemoteEntry) {
        guard let store else { return }
        Task {
            errorText = nil
            do {
                try await store.deleteRemotePath(entry.path)
                await load(currentPath)
                if errorText == nil { notice = "已删除“\(entry.name)”" }
            } catch {
                errorText = store.friendly(error)
            }
        }
    }

    // MARK: 上传

    func upload(urls: [URL]) {
        guard let store, !urls.isEmpty else { return }
        transferTask?.cancel()
        transferTask = Task { [weak self] in
            guard let self else { return }
            await self.performUpload(urls: urls, store: store)
        }
    }

    func cancelUpload() {
        transferTask?.cancel()
    }

    private func performUpload(urls: [URL], store: AppStore) async {
        errorText = nil
        var uploaded = 0
        var failure: String?
        for (index, url) in urls.enumerated() {
            if Task.isCancelled { break }
            let name = url.lastPathComponent
            busyText = "正在上传 \(name)（\(index + 1)/\(urls.count)）"
            progress = 0
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            do {
                if let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
                   Int64(size) > AppStore.maxTransferBytes {
                    throw UbusError(code: -11, message: "“\(name)” 超过 \(Fmt.bytes(AppStore.maxTransferBytes))，单个文件最大支持 \(Fmt.bytes(AppStore.maxTransferBytes))")
                }
                let data = try Data(contentsOf: url)
                let dest = childPath(name)
                try await store.writeRemoteFile(path: dest, data: data) { [weak self] value in
                    self?.progress = value
                }
                uploaded += 1
            } catch is CancellationError {
                break
            } catch {
                failure = store.friendly(error)
                break
            }
        }
        let cancelled = Task.isCancelled
        busyText = nil
        progress = nil
        transferTask = nil
        await load(currentPath)
        if let failure {
            errorText = failure
        } else if cancelled {
            notice = uploaded > 0 ? "已取消上传（已上传 \(uploaded) 个文件）" : "已取消上传"
        } else if uploaded > 0 {
            notice = "已上传 \(uploaded) 个文件"
        }
    }
}
