import SwiftUI

struct PendingServiceAction: Identifiable {
    let service: RouterService
    let action: String
    var id: String { service.name + ":" + action }
}

struct ServicesView: View {
    @EnvironmentObject var store: AppStore
    @State private var query = ""
    @State private var runningOnly = false
    @State private var pending: PendingServiceAction?

    private var filtered: [RouterService] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return store.services.filter { s in
            if runningOnly && !s.running { return false }
            if q.isEmpty { return true }
            return s.name.lowercased().contains(q)
        }
    }

    private var runningCount: Int {
        store.services.filter { $0.running }.count
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 10) {
                    summaryRow
                    searchField

                    if store.services.isEmpty {
                        emptyState
                    } else if filtered.isEmpty {
                        Text("没有匹配的服务")
                            .font(.system(size: 13))
                            .foregroundStyle(Theme.textTertiary)
                            .padding(.vertical, 30)
                    } else {
                        ForEach(filtered) { service in
                            ServiceRow(service: service, busy: store.busyService == service.name) { action in
                                pending = PendingServiceAction(service: service, action: action)
                            }
                        }
                    }

                    Text("点右侧 ⋯ 可启动 / 停止 / 重启，或设置开机自启；重启 openclash、firewall 等服务会短暂断网")
                        .font(.system(size: 10))
                        .foregroundStyle(Theme.textTertiary)
                        .multilineTextAlignment(.center)
                        .padding(.top, 4)
                        .padding(.horizontal, 10)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
            }
            .background(Theme.bg.ignoresSafeArea())
            .navigationTitle("服务")
            .navigationBarTitleDisplayMode(.inline)
            .refreshable { await store.refreshServices() }
            .task {
                if store.services.isEmpty && !store.isLoadingServices {
                    await store.refreshServices()
                }
            }
            .confirmationDialog(
                pending.map { "\($0.service.name) · \(actionTitle($0.action))" } ?? "",
                isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } }),
                titleVisibility: .visible,
                presenting: pending
            ) { item in
                Button(actionTitle(item.action), role: isSafe(item.action) ? nil : .destructive) {
                    let svc = item.service
                    let act = item.action
                    Task { await store.performServiceAction(act, on: svc) }
                }
                Button("取消", role: .cancel) {}
            } message: { item in
                Text(actionMessage(item.action, name: item.service.name))
            }
        }
    }

    private var summaryRow: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text("服务总数")
                    .font(.system(size: 10))
                    .foregroundStyle(Theme.textTertiary)
                Text("\(store.services.count)")
                    .font(.system(size: 20, weight: .bold, design: .rounded))
                    .foregroundStyle(Theme.blue)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
            .card()

            VStack(alignment: .leading, spacing: 3) {
                Text("正在运行")
                    .font(.system(size: 10))
                    .foregroundStyle(Theme.textTertiary)
                Text("\(runningCount)")
                    .font(.system(size: 20, weight: .bold, design: .rounded))
                    .foregroundStyle(Theme.accent)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
            .card()

            Button {
                runningOnly.toggle()
            } label: {
                VStack(alignment: .leading, spacing: 3) {
                    Text("筛选")
                        .font(.system(size: 10))
                        .foregroundStyle(Theme.textTertiary)
                    Text(runningOnly ? "运行中" : "全部")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(runningOnly ? Theme.accent : Theme.textSecondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
                .card()
            }
            .buttonStyle(.plain)
        }
    }

    private var searchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 13))
                .foregroundStyle(Theme.textTertiary)
            TextField("搜索服务名，如 openclash / adguard", text: $query)
                .font(.system(size: 14))
                .foregroundStyle(.white)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(Theme.card, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Theme.cardStroke, lineWidth: 1)
        )
    }

    private var emptyState: some View {
        VStack(spacing: 10) {
            if store.isLoadingServices {
                ProgressView()
                    .tint(Theme.accent)
                Text("正在读取服务列表…")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(Theme.textSecondary)
                Text("OpenWrt 原生接口较慢时最多等待 25 秒")
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.textTertiary)
            } else {
                Image(systemName: store.servicesError == nil ? "bolt.slash" : "exclamationmark.triangle")
                    .font(.system(size: 28))
                    .foregroundStyle(store.servicesError == nil ? Theme.textTertiary : Theme.amber)
                Text("未能读取服务列表")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(Theme.textSecondary)
                if let error = store.servicesError {
                    Text(error)
                        .font(.system(size: 11))
                        .foregroundStyle(Theme.textTertiary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    Text("当前固件可能未开放 rc.list，可用终端页查看 /etc/init.d")
                        .font(.system(size: 11))
                        .foregroundStyle(Theme.textTertiary)
                        .multilineTextAlignment(.center)
                }
                Button {
                    Task { await store.refreshServices() }
                } label: {
                    Text("重新读取")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Theme.accent)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 7)
                        .background(Theme.accent.opacity(0.12), in: Capsule())
                }
                .buttonStyle(.plain)
                .padding(.top, 4)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 36)
        .padding(.horizontal, 8)
    }

    private func actionTitle(_ action: String) -> String {
        switch action {
        case "start": return "启动"
        case "stop": return "停止"
        case "restart": return "重启"
        case "enable": return "设为开机自启"
        case "disable": return "取消开机自启"
        default: return action
        }
    }

    private func isSafe(_ action: String) -> Bool {
        action == "start" || action == "enable"
    }

    private func actionMessage(_ action: String, name: String) -> String {
        switch action {
        case "stop", "restart":
            return "\(name) 会中断运行，正在使用它的设备可能短暂断网"
        case "disable":
            return "重启后 \(name) 将不再自动运行"
        default:
            return "确认对 \(name) 执行该操作？"
        }
    }
}

struct ServiceRow: View {
    let service: RouterService
    let busy: Bool
    var onAction: (String) -> Void

    var body: some View {
        HStack(spacing: 12) {
            ZStack {
                Circle()
                    .fill((service.running ? Theme.accent : Theme.textTertiary).opacity(0.14))
                    .frame(width: 34, height: 34)
                Image(systemName: service.running ? "play.fill" : "pause.fill")
                    .font(.system(size: 12))
                    .foregroundStyle(service.running ? Theme.accent : Theme.textTertiary)
            }

            VStack(alignment: .leading, spacing: 3) {
                Text(service.name)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                HStack(spacing: 6) {
                    Text(service.running ? "运行中" : "已停止")
                        .font(.system(size: 10))
                        .foregroundStyle(service.running ? Theme.accent : Theme.textTertiary)
                    if service.enabled {
                        Text("· 开机自启")
                            .font(.system(size: 10))
                            .foregroundStyle(Theme.textTertiary)
                    }
                }
            }

            Spacer(minLength: 4)

            if busy {
                ProgressView()
                    .tint(Theme.accent)
            } else {
                Menu {
                    Button("启动") { onAction("start") }
                        .disabled(service.running)
                    Button("停止") { onAction("stop") }
                        .disabled(!service.running)
                    Button("重启") { onAction("restart") }
                        .disabled(!service.running)
                    Divider()
                    Button(service.enabled ? "取消开机自启" : "设为开机自启") {
                        onAction(service.enabled ? "disable" : "enable")
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .font(.system(size: 20))
                        .foregroundStyle(Theme.textSecondary)
                        .frame(width: 32, height: 32)
                }
            }
        }
        .padding(12)
        .card()
    }
}
