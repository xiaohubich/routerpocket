import SwiftUI

/// 流量明细：接口实时速率、按设备聚合的上下行与活跃连接。
/// 数据来自路由助手 `traffic_detail`（/proc/net/dev、/proc/net/nf_conntrack、/proc/net/arp），每 2 秒采样。
struct TrafficDetailView: View {
    @EnvironmentObject var store: AppStore
    @StateObject private var model = TrafficDetailModel()
    @State private var checking = false

    var body: some View {
        ScrollView {
            VStack(spacing: 14) {
                if model.helperUnavailable && !model.hasLoaded {
                    helperCard
                } else {
                    if let err = model.errorText {
                        ErrorBanner(text: err)
                    }
                    summaryCard
                    interfaceSection
                    deviceSection
                    connectionSection
                    footerNote
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
        }
        .background(Theme.bg.ignoresSafeArea())
        .navigationTitle("流量明细")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Button {
                    Task { await model.poll(store: store) }
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .foregroundStyle(Theme.accent)
                }
            }
        }
        .refreshable {
            await store.refreshQuick()
            await model.poll(store: store)
        }
        .task { await loop() }
        .onChange(of: store.activeProfileID) { _ in
            model.reset()
            Task { await model.poll(store: store) }
        }
    }

    @MainActor
    private func loop() async {
        if !model.hasLoaded { await model.poll(store: store) }
        while !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            if Task.isCancelled { break }
            await model.poll(store: store)
        }
    }

    // MARK: 助手引导

    private var helperCard: some View {
        VStack(spacing: 12) {
            ZStack {
                Circle()
                    .fill(Theme.amber.opacity(0.15))
                    .frame(width: 56, height: 56)
                Image(systemName: "waveform.path.ecg")
                    .font(.system(size: 24, weight: .semibold))
                    .foregroundStyle(Theme.amber)
            }
            Text("流量明细需要新版路由助手")
                .font(.system(size: 16, weight: .bold))
                .foregroundStyle(.white)
            Text("接口流量与活跃连接由路由助手读取 /proc/net/dev 与 conntrack。请到「设置 → 路由助手」重新复制安装命令，在路由器上执行一次后点下方按钮。")
                .font(.system(size: 12))
                .foregroundStyle(Theme.textSecondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            AccentButton(title: checking ? "正在检测…" : "重新检测", busy: checking) {
                checking = true
                Task {
                    await store.detectHelper()
                    await model.poll(store: store)
                    checking = false
                }
            }
        }
        .padding(20)
        .frame(maxWidth: .infinity)
        .card()
    }

    // MARK: 顶部实时网速

    private var summaryCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("实时网速", systemImage: "arrow.up.arrow.down")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Theme.amber)
                Spacer()
                Text(model.updatedAt.map { "更新 \(Fmt.clock($0))" } ?? "采样中…")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(Theme.textTertiary)
            }
            HStack(alignment: .top, spacing: 16) {
                rateBlock(icon: "arrow.down", color: Theme.accent, label: "下载", value: model.totalDown)
                rateBlock(icon: "arrow.up", color: Theme.blue, label: "上传", value: model.totalUp)
            }
            DualSparkline(down: model.downHistory, up: model.upHistory)
                .frame(height: 56)
                .frame(maxWidth: .infinity)
            HStack(spacing: 12) {
                legend(color: Theme.accent, text: "下载")
                legend(color: Theme.blue, text: "上传")
                Spacer(minLength: 0)
                Text("每 2 秒采样 · 与概览页同一口径")
                    .font(.system(size: 10))
                    .foregroundStyle(Theme.textTertiary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
        }
        .padding(14)
        .card()
    }

    private func rateBlock(icon: String, color: Color, label: String, value: Double) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(color)
                Text(label)
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.textSecondary)
            }
            Text(Fmt.rate(value))
                .font(.system(size: 22, weight: .bold, design: .rounded))
                .foregroundStyle(.white)
                .lineLimit(1)
                .minimumScaleFactor(0.6)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func legend(color: Color, text: String) -> some View {
        HStack(spacing: 4) {
            RoundedRectangle(cornerRadius: 1)
                .fill(color)
                .frame(width: 10, height: 3)
            Text(text)
                .font(.system(size: 10))
                .foregroundStyle(Theme.textTertiary)
        }
    }

    // MARK: 接口流量

    private var interfaceSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionHeader("接口流量", subtitle: "来自 /proc/net/dev 的实时增量")
            VStack(spacing: 0) {
                if model.interfaceRows.isEmpty {
                    emptyRow("尚未读到接口数据")
                } else {
                    ForEach(model.interfaceRows.indices, id: \.self) { index in
                        interfaceRow(model.interfaceRows[index])
                        if index < model.interfaceRows.count - 1 {
                            Divider().overlay(Color.white.opacity(0.06)).padding(.leading, 56)
                        }
                    }
                }
            }
            .card()
        }
    }

    private func interfaceRow(_ row: TrafficDetailModel.InterfaceRow) -> some View {
        HStack(alignment: .center, spacing: 10) {
            ZStack {
                Circle()
                    .fill(Theme.accent.opacity(row.up ? 0.12 : 0.05))
                    .frame(width: 34, height: 34)
                Image(systemName: row.icon)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(row.up ? Theme.accent : Theme.textTertiary)
            }
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(row.name)
                        .font(.system(size: 13, weight: .semibold, design: .monospaced))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    Text(row.tag)
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(row.up ? Theme.accent : Theme.textTertiary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background((row.up ? Theme.accent : Theme.textTertiary).opacity(0.12), in: Capsule())
                    if !row.up {
                        Text("未连接")
                            .font(.system(size: 9))
                            .foregroundStyle(Theme.textTertiary)
                    } else if row.speed > 0 {
                        Text("\(row.speed) Mbps")
                            .font(.system(size: 9, design: .monospaced))
                            .foregroundStyle(Theme.textTertiary)
                    }
                }
                Text("累计 ↓ \(Fmt.bytes(row.rxBytes)) · ↑ \(Fmt.bytes(row.txBytes))")
                    .font(.system(size: 10))
                    .foregroundStyle(Theme.textTertiary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            Spacer(minLength: 6)
            VStack(alignment: .trailing, spacing: 3) {
                Text("↓ \(Fmt.rate(row.rxRate))")
                    .font(.system(size: 12, weight: .semibold, design: .rounded))
                    .foregroundStyle(row.rxRate > 0 ? Theme.accent : Theme.textSecondary)
                    .lineLimit(1)
                Text("↑ \(Fmt.rate(row.txRate))")
                    .font(.system(size: 11, weight: .medium, design: .rounded))
                    .foregroundStyle(row.txRate > 0 ? Theme.blue : Theme.textSecondary)
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }

    // MARK: 设备流量排行

    private var deviceSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionHeader("设备流量", subtitle: "按当前速率排序 · 含活跃连接累计")
            VStack(spacing: 0) {
                if model.deviceRows.isEmpty {
                    emptyRow("当前没有活跃的局域网连接")
                } else {
                    ForEach(Array(model.deviceRows.prefix(15).indices), id: \.self) { index in
                        deviceRow(model.deviceRows[index], rank: index + 1)
                        if index < min(model.deviceRows.count, 15) - 1 {
                            Divider().overlay(Color.white.opacity(0.06)).padding(.leading, 56)
                        }
                    }
                }
            }
            .card()
        }
    }

    private func deviceRow(_ row: TrafficDetailModel.DeviceRow, rank: Int) -> some View {
        HStack(alignment: .center, spacing: 10) {
            ZStack(alignment: .topLeading) {
                Circle()
                    .fill(Theme.blue.opacity(0.12))
                    .frame(width: 34, height: 34)
                Image(systemName: row.icon)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(Theme.blue)
                    .frame(width: 34, height: 34)
                Text("\(rank)")
                    .font(.system(size: 8, weight: .bold, design: .rounded))
                    .foregroundStyle(.black)
                    .frame(width: 14, height: 14)
                    .background(Theme.amber, in: Circle())
                    .offset(x: -4, y: -4)
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(row.name)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                Text(row.detail.isEmpty ? row.id : "\(row.id) · \(row.detail)")
                    .font(.system(size: 10))
                    .foregroundStyle(Theme.textTertiary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                Text("\(row.connections) 个连接 · 累计 ↓ \(Fmt.bytes(row.downBytes)) ↑ \(Fmt.bytes(row.upBytes))")
                    .font(.system(size: 10))
                    .foregroundStyle(Theme.textTertiary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            Spacer(minLength: 6)
            VStack(alignment: .trailing, spacing: 3) {
                Text("↓ \(Fmt.rate(row.downRate))")
                    .font(.system(size: 12, weight: .semibold, design: .rounded))
                    .foregroundStyle(row.downRate > 0 ? Theme.accent : Theme.textSecondary)
                    .lineLimit(1)
                Text("↑ \(Fmt.rate(row.upRate))")
                    .font(.system(size: 11, weight: .medium, design: .rounded))
                    .foregroundStyle(row.upRate > 0 ? Theme.blue : Theme.textSecondary)
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }

    // MARK: 活跃连接

    private var connectionSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionHeader("活跃连接", subtitle: "共 \(model.connCount) 条 · 上限 \(model.connMax)")
            if !model.acctAvailable && model.conntrackAvailable {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "info.circle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(Theme.blue)
                    Text("路由器内核未开启连接字节统计，当前只显示连接列表，无法按连接统计流量。")
                        .font(.system(size: 11))
                        .foregroundStyle(Theme.blue)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                }
                .padding(10)
                .background(Theme.blue.opacity(0.10), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
            VStack(spacing: 0) {
                if !model.conntrackAvailable {
                    emptyRow("路由器未提供 conntrack 连接表")
                } else if model.connectionRows.isEmpty {
                    emptyRow("当前没有可显示的连接")
                } else {
                    ForEach(Array(model.connectionRows.prefix(50).indices), id: \.self) { index in
                        connectionRow(model.connectionRows[index])
                        if index < min(model.connectionRows.count, 50) - 1 {
                            Divider().overlay(Color.white.opacity(0.06)).padding(.leading, 12)
                        }
                    }
                }
            }
            .card()
        }
    }

    private func connectionRow(_ row: TrafficDetailModel.ConnectionRow) -> some View {
        HStack(alignment: .center, spacing: 10) {
            Text(row.proto.uppercased())
                .font(.system(size: 9, weight: .bold, design: .monospaced))
                .foregroundStyle(protoColor(row.proto))
                .frame(width: 34)
                .padding(.vertical, 3)
                .background(protoColor(row.proto).opacity(0.12), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            VStack(alignment: .leading, spacing: 3) {
                Text("\(row.clientName) → \(row.remote)")
                    .font(.system(size: 12, weight: .medium, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.92))
                    .lineLimit(1)
                Text("\(row.clientIP)\(row.state.isEmpty ? "" : " · \(row.state)") · ↓ \(Fmt.bytes(row.downBytes)) ↑ \(Fmt.bytes(row.upBytes))")
                    .font(.system(size: 10))
                    .foregroundStyle(Theme.textTertiary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            Spacer(minLength: 4)
            Text(Fmt.bytes(row.totalBytes))
                .font(.system(size: 11, weight: .semibold, design: .rounded))
                .foregroundStyle(Theme.textSecondary)
                .lineLimit(1)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private func protoColor(_ proto: String) -> Color {
        switch proto.lowercased() {
        case "tcp": return Theme.accent
        case "udp": return Theme.blue
        case "icmp", "icmpv6": return Theme.amber
        default: return Theme.textSecondary
        }
    }

    // MARK: 小工具

    private func sectionHeader(_ title: String, subtitle: String) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title)
                .font(.system(size: 14, weight: .bold))
                .foregroundStyle(.white)
            Spacer(minLength: 8)
            Text(subtitle)
                .font(.system(size: 10))
                .foregroundStyle(Theme.textTertiary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .padding(.horizontal, 4)
        .padding(.top, 4)
    }

    private func emptyRow(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 12))
            .foregroundStyle(Theme.textTertiary)
            .frame(maxWidth: .infinity, alignment: .center)
            .padding(.vertical, 18)
    }

    private var footerNote: some View {
        Text("接口计数来自 /proc/net/dev，连接与字节来自 conntrack。开启软件 / 硬件流量卸载后，已卸载连接的字节数可能不再增长，设备排行会偏低；连接关闭后其累计值也会从排行中消失。")
            .font(.system(size: 10))
            .foregroundStyle(Theme.textTertiary)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 4)
            .padding(.bottom, 8)
    }
}

// MARK: - 双线迷你图

private struct TrafficLine: Shape {
    let values: [Double]
    let peak: Double

    func path(in rect: CGRect) -> Path {
        var path = Path()
        guard values.count > 1, rect.width > 0, rect.height > 0 else { return path }
        let stepX = rect.width / CGFloat(values.count - 1)
        for (index, value) in values.enumerated() {
            let x = rect.minX + CGFloat(index) * stepX
            let ratio = min(1, max(0, value / max(peak, 1)))
            let y = rect.maxY - CGFloat(ratio) * max(1, rect.height - 2)
            if index == 0 {
                path.move(to: CGPoint(x: x, y: y))
            } else {
                path.addLine(to: CGPoint(x: x, y: y))
            }
        }
        return path
    }
}

private struct DualSparkline: View {
    let down: [Double]
    let up: [Double]

    private var peak: Double {
        max(max(down.max() ?? 1, up.max() ?? 1), 1)
    }

    var body: some View {
        ZStack {
            TrafficLine(values: down, peak: peak)
                .stroke(Theme.accent, style: StrokeStyle(lineWidth: 1.8, lineCap: .round, lineJoin: .round))
            TrafficLine(values: up, peak: peak)
                .stroke(Theme.blue.opacity(0.9), style: StrokeStyle(lineWidth: 1.4, lineCap: .round, lineJoin: .round))
        }
    }
}
