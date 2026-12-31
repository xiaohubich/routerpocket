import SwiftUI

struct DevicesView: View {
    @EnvironmentObject var store: AppStore
    @State private var query = ""
    @State private var editingDevice: ClientDevice?

    private var filtered: [ClientDevice] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return store.devices }
        return store.devices.filter { device in
            let alias = store.alias(for: device)?.lowercased() ?? ""
            return alias.contains(q)
                || device.hostname.lowercased().contains(q)
                || device.ip.contains(q)
                || device.mac.contains(q)
        }
    }

    private var onlineCount: Int {
        store.devices.filter { $0.isOnline }.count
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 10) {
                    summaryRow
                    searchField

                    if filtered.isEmpty {
                        emptyState
                    } else {
                        ForEach(filtered) { device in
                            DeviceRow(device: device, alias: store.alias(for: device)) {
                                editingDevice = device
                            }
                        }
                    }

                    Text("点任意设备可设置 / 修改备注名 · 数据来自 DHCP 租约与主机表，静态 IP 设备可能不显示")
                        .font(.system(size: 10))
                        .foregroundStyle(Theme.textTertiary)
                        .multilineTextAlignment(.center)
                        .padding(.top, 4)
                        .padding(.horizontal, 6)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
            }
            .background(Theme.bg.ignoresSafeArea())
            .navigationTitle("设备")
            .navigationBarTitleDisplayMode(.inline)
            .refreshable { await store.refreshDevices() }
            .task {
                if store.devices.isEmpty { await store.refreshDevices() }
            }
            .sheet(item: $editingDevice) { device in
                DeviceAliasSheet(device: device)
                    .environmentObject(store)
            }
        }
    }

    private var summaryRow: some View {
        HStack(spacing: 12) {
            summaryItem("总数", "\(store.devices.count)", Theme.blue)
            summaryItem("在线", "\(onlineCount)", Theme.accent)
            summaryItem("离线", "\(max(0, store.devices.count - onlineCount))", Theme.textSecondary)
        }
    }

    private func summaryItem(_ title: String, _ value: String, _ tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
                .font(.system(size: 10))
                .foregroundStyle(Theme.textTertiary)
            Text(value)
                .font(.system(size: 20, weight: .bold, design: .rounded))
                .foregroundStyle(tint)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .card()
    }

    private var searchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 13))
                .foregroundStyle(Theme.textTertiary)
            TextField("搜索备注名 / 主机名 / IP / MAC", text: $query)
                .font(.system(size: 14))
                .foregroundStyle(.white)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            if !query.isEmpty {
                Button {
                    query = ""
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

    private var emptyState: some View {
        VStack(spacing: 8) {
            Image(systemName: "wifi.slash")
                .font(.system(size: 28))
                .foregroundStyle(Theme.textTertiary)
            Text(query.isEmpty ? "暂无设备数据" : "没有匹配的设备")
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(Theme.textSecondary)
            Text("下拉可重新读取 /tmp/dhcp.leases")
                .font(.system(size: 11))
                .foregroundStyle(Theme.textTertiary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 40)
    }
}

struct DeviceRow: View {
    let device: ClientDevice
    var alias: String?
    var onTap: (() -> Void)? = nil

    var body: some View {
        Button {
            onTap?()
        } label: {
            content
        }
        .buttonStyle(.plain)
        .disabled(onTap == nil)
        .contextMenu {
            if let onTap {
                Button {
                    onTap()
                } label: {
                    Label(alias == nil ? "设置备注名" : "修改备注名", systemImage: "pencil")
                }
            }
        }
    }

    private var content: some View {
        HStack(spacing: 12) {
            ZStack {
                Circle()
                    .fill(Theme.bg)
                    .frame(width: 38, height: 38)
                Image(systemName: icon)
                    .font(.system(size: 15))
                    .foregroundStyle(device.isOnline ? Theme.accent : Theme.textTertiary)
            }
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 5) {
                    Text(title)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    if alias != nil {
                        Image(systemName: "pencil.circle.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(Theme.textTertiary)
                    }
                }
                Text(subtitle)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(Theme.textTertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: 6)
            VStack(alignment: .trailing, spacing: 3) {
                Text(device.ip)
                    .font(.system(size: 13, weight: .medium, design: .monospaced))
                    .foregroundStyle(.white)
                Text(device.isOnline ? "在线" : "离线")
                    .font(.system(size: 10))
                    .foregroundStyle(device.isOnline ? Theme.accent : Theme.textTertiary)
            }
        }
        .padding(12)
        .card()
    }

    /// 优先显示自定义备注，其次主机名，最后“未知设备”
    private var title: String {
        if let alias, !alias.isEmpty { return alias }
        return device.displayName
    }

    /// 有备注时补充显示原始主机名，便于对照
    private var subtitle: String {
        if alias != nil, !device.hostname.isEmpty {
            return "\(device.hostname) · \(device.mac)"
        }
        return device.mac
    }

    private var icon: String {
        let n = (alias ?? "").lowercased() + " " + device.hostname.lowercased()
        if n.contains("iphone") || n.contains("ipad") || n.contains("android") || n.contains("手机") { return "iphone" }
        if n.contains("macbook") || n.contains("mac-") || n.contains("mac ") || n.contains("笔记本") { return "laptopcomputer" }
        if n.contains("tv") || n.contains("电视") { return "tv" }
        if n.contains("esp") || n.contains("pi") || n.contains("home") || n.contains("nas") || n.contains("路由") { return "house" }
        return "desktopcomputer"
    }
}
