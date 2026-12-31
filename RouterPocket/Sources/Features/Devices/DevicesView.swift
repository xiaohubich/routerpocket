import SwiftUI

struct DevicesView: View {
    @EnvironmentObject var store: AppStore
    @State private var query = ""

    private var filtered: [ClientDevice] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return store.devices }
        return store.devices.filter {
            $0.hostname.lowercased().contains(q) || $0.ip.contains(q) || $0.mac.contains(q)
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
                            DeviceRow(device: device)
                        }
                    }

                    Text("数据来自 DHCP 租约与主机表，静态 IP 设备可能不显示")
                        .font(.system(size: 10))
                        .foregroundStyle(Theme.textTertiary)
                        .padding(.top, 4)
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
            TextField("搜索主机名 / IP / MAC", text: $query)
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

    var body: some View {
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
                Text(device.displayName)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                Text(device.mac)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(Theme.textTertiary)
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

    private var icon: String {
        let n = device.hostname.lowercased()
        if n.contains("iphone") || n.contains("ipad") || n.contains("android") { return "iphone" }
        if n.contains("macbook") || n.contains("mac-") || n.contains("mac ") { return "laptopcomputer" }
        if n.contains("tv") { return "tv" }
        if n.contains("esp") || n.contains("pi") || n.contains("home") || n.contains("nas") { return "house" }
        return "desktopcomputer"
    }
}
