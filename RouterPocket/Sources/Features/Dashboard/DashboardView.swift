import Foundation
import SwiftUI

struct DashboardView: View {
    @EnvironmentObject var store: AppStore
    @State private var showRebootConfirm = false
    @State private var actionMessage: String?
    @State private var actionIsError = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 14) {
                    headerCard

                    if let err = store.lastError {
                        ErrorBanner(text: err)
                    }

                    LazyVGrid(columns: [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)], spacing: 12) {
                        cpuTile
                        memoryTile
                        NavigationLink {
                            TrafficDetailView()
                        } label: {
                            trafficTile
                        }
                        .buttonStyle(.plain)
                        temperatureTile
                    }

                    quickActions

                    if let msg = actionMessage {
                        Text(msg)
                            .font(.system(size: 11))
                            .foregroundStyle(actionIsError ? Theme.amber : Theme.textSecondary)
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    Text("每 3 秒自动刷新 · 最后更新 \(store.lastUpdated.map { Fmt.clock($0) } ?? "—")")
                        .font(.system(size: 11))
                        .foregroundStyle(Theme.textTertiary)
                        .padding(.top, 2)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
            }
            .background(Theme.bg.ignoresSafeArea())
            .navigationTitle("概览")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button {
                        Task { await store.refreshAll() }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                            .foregroundStyle(Theme.accent)
                    }
                }
            }
            .refreshable { await store.refreshAll() }
            .task { await loop() }
            .confirmationDialog("确定重启软路由？", isPresented: $showRebootConfirm, titleVisibility: .visible) {
                Button("重启", role: .destructive) {
                    Task {
                        let ok = await store.rebootRouter()
                        actionMessage = ok ? "重启指令已发送，预计 30~60 秒后恢复" : "重启失败"
                        actionIsError = !ok
                    }
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("所有有线与无线设备都会短暂断网，通过 VPN 的连接也会中断。")
            }
        }
    }

    // MARK: 3 秒轮询

    @MainActor
    private func loop() async {
        await store.refreshQuick()
        while !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            if Task.isCancelled { break }
            await store.refreshQuick()
        }
    }

    // MARK: 顶部卡片

    private var headerCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                ZStack {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(Theme.accent.opacity(0.15))
                        .frame(width: 40, height: 40)
                    Image(systemName: "dot.radiowaves.left.and.right")
                        .foregroundStyle(Theme.accent)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(store.system.hostname)
                        .font(.system(size: 17, weight: .bold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    Text(store.system.model)
                        .font(.system(size: 12))
                        .foregroundStyle(Theme.textSecondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
                LiveBadge(active: store.isLoggedIn)
            }

            Divider().overlay(Color.white.opacity(0.08))

            HStack(alignment: .top) {
                infoColumn("运行时长", Fmt.uptime(store.system.uptime))
                Spacer(minLength: 8)
                infoColumn("固件", shortRelease)
                Spacer(minLength: 8)
                infoColumn("地址", store.activeProfile?.host ?? "—")
            }
        }
        .padding(16)
        .card()
    }

    private var shortRelease: String {
        let parts = store.system.release.components(separatedBy: " ").filter { !$0.isEmpty }
        if parts.count >= 2 { return "\(parts[0]) \(parts[1])" }
        return store.system.release
    }

    private func infoColumn(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.system(size: 10))
                .foregroundStyle(Theme.textTertiary)
            Text(value)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(Theme.textPrimary)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
        }
    }

    // MARK: 指标卡

    private var cpuTile: some View {
        StatTile(title: "CPU 使用率", icon: "cpu", tint: cpuTint) {
            if let usage = store.system.cpuPercent {
                Text(Fmt.percent(usage))
                    .font(.system(size: 26, weight: .bold, design: .rounded))
                    .foregroundStyle(.white)
                ProgressBar(value: usage, tint: cpuTint)
                Text(loadText)
                    .font(.system(size: 10))
                    .foregroundStyle(Theme.textTertiary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            } else {
                Text("—")
                    .font(.system(size: 26, weight: .bold, design: .rounded))
                    .foregroundStyle(Theme.textTertiary)
                if store.cpuUnavailable {
                    Text("需安装路由助手")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(Theme.amber)
                        .lineLimit(1)
                } else {
                    Text("采样中…")
                        .font(.system(size: 11))
                        .foregroundStyle(Theme.textTertiary)
                        .lineLimit(1)
                }
                Text(loadText)
                    .font(.system(size: 10))
                    .foregroundStyle(Theme.textTertiary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
        }
    }

    private var cpuTint: Color {
        let usage = store.system.cpuPercent ?? 0
        if usage >= 0.85 { return Theme.red }
        if usage >= 0.6 { return Theme.amber }
        return Theme.blue
    }

    private var loadText: String {
        let l = store.system.load
        let a = l.count > 0 ? l[0] : 0
        let b = l.count > 1 ? l[1] : 0
        let c = l.count > 2 ? l[2] : 0
        return String(format: "负载 %.2f · %.2f · %.2f", a, b, c)
    }

    private var memoryTile: some View {
        StatTile(title: "内存使用率", icon: "memorychip", tint: Theme.accent) {
            Text(Fmt.percent(store.system.memUsedPercent))
                .font(.system(size: 26, weight: .bold, design: .rounded))
                .foregroundStyle(.white)
            ProgressBar(value: store.system.memUsedPercent, tint: memTint)
            Text("\(Fmt.bytes(store.system.memUsed)) / \(Fmt.bytes(store.system.memTotal))")
                .font(.system(size: 10))
                .foregroundStyle(Theme.textTertiary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
    }

    private var memTint: Color {
        if store.system.memUsedPercent >= 0.9 { return Theme.red }
        if store.system.memUsedPercent >= 0.75 { return Theme.amber }
        return Theme.accent
    }

    private var trafficTile: some View {
        StatTile(title: "实时流量", icon: "arrow.up.arrow.down", tint: Theme.amber) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 4) {
                    Image(systemName: "arrow.down")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(Theme.accent)
                    Text(Fmt.rate(store.system.rxRate))
                        .font(.system(size: 14, weight: .semibold, design: .rounded))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                }
                HStack(spacing: 4) {
                    Image(systemName: "arrow.up")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(Theme.blue)
                    Text(Fmt.rate(store.system.txRate))
                        .font(.system(size: 14, weight: .semibold, design: .rounded))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                }
                MiniSparkline(values: store.trafficHistory)
                    .stroke(Theme.amber, style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
                    .frame(height: 20)
                    .padding(.top, 2)
                HStack(spacing: 2) {
                    Text("流量明细")
                    Image(systemName: "chevron.right")
                }
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(Theme.amber)
            }
        }
    }

    private var temperatureTile: some View {
        StatTile(title: "CPU 温度", icon: "thermometer.medium", tint: tempTint) {
            if let t = store.system.temperature {
                HStack(alignment: .firstTextBaseline, spacing: 2) {
                    Text(String(format: "%.0f", t))
                        .font(.system(size: 26, weight: .bold, design: .rounded))
                        .foregroundStyle(.white)
                    Text("°C")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Theme.textTertiary)
                }
                ProgressBar(value: min(1, t / 100), tint: tempTint)
                Text(tempText(t))
                    .font(.system(size: 10))
                    .foregroundStyle(tempTint)
            } else {
                Text("—")
                    .font(.system(size: 26, weight: .bold, design: .rounded))
                    .foregroundStyle(Theme.textTertiary)
                Text("暂未读到温度传感器")
                    .font(.system(size: 10))
                    .foregroundStyle(Theme.textTertiary)
            }
        }
    }

    private var tempTint: Color {
        guard let t = store.system.temperature else { return Theme.textTertiary }
        if t >= 75 { return Theme.red }
        if t >= 60 { return Theme.amber }
        return Theme.accent
    }

    private func tempText(_ t: Double) -> String {
        if t >= 75 { return "偏高，注意散热" }
        if t >= 60 { return "温热" }
        return "温度正常"
    }

    // MARK: 快捷操作

    private var quickActions: some View {
        HStack(spacing: 12) {
            QuickAction(icon: "arrow.clockwise", title: "立即刷新") {
                Task { await store.refreshAll() }
            }
            QuickAction(icon: "wand.and.stars", title: "释放缓存", tint: Theme.blue) {
                Task {
                    actionMessage = "正在释放缓存…"
                    actionIsError = false
                    let msg = await store.dropCaches()
                    actionMessage = msg
                    actionIsError = !msg.hasPrefix("已")
                }
            }
            QuickAction(icon: "power", title: "重启路由", tint: Theme.red) {
                showRebootConfirm = true
            }
        }
    }
}
