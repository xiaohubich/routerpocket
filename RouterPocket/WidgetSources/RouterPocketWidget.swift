import WidgetKit
import SwiftUI
import AppIntents

// MARK: - 小组件配置（编辑小组件时粘贴 App 里的配置码）

struct SpeedWidgetConfig: WidgetConfigurationIntent {
    static var title: LocalizedStringResource = "实时网速"
    static var description = IntentDescription("在 RouterPocket「设置 → 桌面小组件」复制配置码，粘贴到下面即可让小组件直连路由器读取网速。免费 Apple ID 自签无法使用 App Group 时需要这样配置；使用付费证书安装且 App Group 可用时可以不填。")

    @Parameter(title: "配置码")
    var code: String?
}

// MARK: - 时间线

struct SpeedEntry: TimelineEntry {
    let date: Date
    let snapshot: WidgetShared.Snapshot?
    /// 直连失败 / 配置码无效时的提示（有缓存快照时与旧数据一起显示）
    let errorText: String?
}

struct SpeedProvider: AppIntentTimelineProvider {
    func placeholder(in context: Context) -> SpeedEntry {
        let demo = WidgetShared.Snapshot(connected: true,
                                         hostname: "iStoreOS",
                                         routerName: "书房软路由",
                                         downRate: 12.4 * 1024 * 1024,
                                         upRate: 1.15 * 1024 * 1024,
                                         downHistory: [2.1, 3.4, 4.8, 4.2, 6.5, 8.1, 7.2, 9.6, 10.4, 11.8, 10.9, 12.4].map { $0 * 1024 * 1024 },
                                         upHistory: [0.3, 0.4, 0.6, 0.5, 0.7, 0.9, 0.8, 0.9, 1.0, 1.1, 1.0, 1.15].map { $0 * 1024 * 1024 },
                                         updatedAt: Date())
        return SpeedEntry(date: Date(), snapshot: demo, errorText: nil)
    }

    func snapshot(for configuration: SpeedWidgetConfig, in context: Context) async -> SpeedEntry {
        if context.isPreview { return placeholder(in: context) }
        if let config = parseConfig(configuration) {
            return SpeedEntry(date: Date(), snapshot: WidgetSpeedFetcher.cachedSnapshot(config), errorText: nil)
        }
        return SpeedEntry(date: Date(), snapshot: WidgetShared.load(), errorText: nil)
    }

    func timeline(for configuration: SpeedWidgetConfig, in context: Context) async -> Timeline<SpeedEntry> {
        let entry: SpeedEntry
        var nextRefresh: TimeInterval = 60
        if let raw = configuration.code?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
            if let config = WidgetRouterConfig.parse(code: raw) {
                // 直连模式：小组件进程自己登录路由器读网卡计数（不依赖 App Group）。
                // 用带硬超时的取数，保证一定能在时间预算内返回一个可显示的条目。
                let result = await fetchWithDeadline(config)
                entry = SpeedEntry(date: Date(), snapshot: result.snapshot, errorText: result.error)
                nextRefresh = result.error == nil ? 60 : 15
            } else {
                entry = SpeedEntry(date: Date(), snapshot: nil, errorText: "配置码无效，请到 App「设置 → 桌面小组件」重新复制")
                nextRefresh = 300
            }
        } else if let shared = WidgetShared.load() {
            // App Group 可用的安装方式：直接读主 App 写入的实时快照
            entry = SpeedEntry(date: Date(), snapshot: shared, errorText: nil)
        } else {
            entry = SpeedEntry(date: Date(), snapshot: nil, errorText: nil)
        }
        // App 在前台时会主动 reloadTimelines（约每 8 秒），这里的间隔是 App 不在前台时的兜底
        let next = Date().addingTimeInterval(nextRefresh)
        return Timeline(entries: [entry], policy: .after(next))
    }

    /// 给网络取数加一个硬上限（3.2 秒）。WidgetKit 对时间线生成有严格的时间预算，
    /// 超时后扩展会被系统直接终止，桌面就一直停在灰色骨架屏；到点宁可先显示错误提示。
    private func fetchWithDeadline(_ config: WidgetRouterConfig, seconds: Double = 3.2) async -> WidgetSpeedFetcher.Outcome {
        await withTaskGroup(of: WidgetSpeedFetcher.Outcome?.self) { group in
            group.addTask { await WidgetSpeedFetcher.fetch(config) }
            group.addTask {
                try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            if let first { return first }
            return WidgetSpeedFetcher.Outcome(snapshot: WidgetSpeedFetcher.cachedSnapshot(config),
                                              error: "读取超时，稍后自动重试")
        }
    }

    private func parseConfig(_ configuration: SpeedWidgetConfig) -> WidgetRouterConfig? {
        guard let raw = configuration.code else { return nil }
        return WidgetRouterConfig.parse(code: raw)
    }
}

// MARK: - 小组件

@main
struct RouterPocketWidgets: WidgetBundle {
    var body: some Widget {
        SpeedWidget()
    }
}

struct SpeedWidget: Widget {
    var body: some WidgetConfiguration {
        AppIntentConfiguration(kind: WidgetShared.kind,
                               intent: SpeedWidgetConfig.self,
                               provider: SpeedProvider()) { entry in
            SpeedWidgetView(entry: entry)
        }
        .configurationDisplayName("实时网速")
        .description("在桌面与锁屏上查看软路由当前的上下行速率、迷你曲线和更新时间。")
        .supportedFamilies([.systemSmall, .systemMedium, .accessoryRectangular])
    }
}

// MARK: - 样式

private enum WTheme {
    static let bg = Color(red: 0.047, green: 0.067, blue: 0.098)
    static let accent = Color(red: 0.298, green: 0.851, blue: 0.651)
    static let blue = Color(red: 0.361, green: 0.659, blue: 1.0)
}

private func wRate(_ bytesPerSecond: Double) -> String {
    let v = max(0, bytesPerSecond)
    if v < 1024 { return String(format: "%.0f B/s", v) }
    if v < 1024 * 1024 { return String(format: "%.0f KB/s", v / 1024) }
    if v < 1024 * 1024 * 1024 { return String(format: "%.1f MB/s", v / 1024 / 1024) }
    return String(format: "%.2f GB/s", v / 1024 / 1024 / 1024)
}

private let wClockFormatter: DateFormatter = {
    let f = DateFormatter()
    f.dateFormat = "HH:mm"
    return f
}()

private func wStamp(_ snapshot: WidgetShared.Snapshot) -> String {
    let time = wClockFormatter.string(from: snapshot.updatedAt)
    let age = Date().timeIntervalSince(snapshot.updatedAt)
    if age > 900 { return "\(time) 更新 · 数据较旧" }
    return "\(time) 更新"
}

private struct WSparkline: Shape {
    let values: [Double]

    func path(in rect: CGRect) -> Path {
        var path = Path()
        guard values.count > 1, rect.width > 0, rect.height > 0 else { return path }
        let peak = max(values.max() ?? 1, 1)
        for (index, value) in values.enumerated() {
            let x = rect.minX + rect.width * CGFloat(index) / CGFloat(values.count - 1)
            let y = rect.maxY - rect.height * CGFloat(max(0, value) / peak)
            if index == 0 {
                path.move(to: CGPoint(x: x, y: y))
            } else {
                path.addLine(to: CGPoint(x: x, y: y))
            }
        }
        return path
    }
}

// MARK: - 视图

struct SpeedWidgetView: View {
    @Environment(\.widgetFamily) private var family
    let entry: SpeedEntry

    var body: some View {
        if family == .accessoryRectangular {
            accessoryView
        } else {
            mainView
                .containerBackground(for: .widget) { WTheme.bg }
        }
    }

    @ViewBuilder
    private var mainView: some View {
        if family == .systemMedium {
            mediumView
        } else {
            smallView
        }
    }

    /// 没有已连接快照时的标题
    private var emptyTitle: String {
        if entry.errorText != nil { return "连接失败" }
        if entry.snapshot != nil { return "打开 App 连接" }
        return "未配置路由器"
    }

    /// 没有已连接快照时的说明
    private var emptyHint: String {
        if let error = entry.errorText { return error }
        if entry.snapshot != nil { return "连接路由器后显示实时网速" }
        return "长按组件 → 编辑小组件，粘贴 App 设置里复制的配置码"
    }

    /// 底部状态：直连失败但有旧数据时显示错误，否则显示更新时间
    private func footerText(_ snap: WidgetShared.Snapshot) -> String {
        if let error = entry.errorText {
            let time = wClockFormatter.string(from: snap.updatedAt)
            return "\(time) 数据 · \(error)"
        }
        return wStamp(snap)
    }

    private func footerColor(_ snap: WidgetShared.Snapshot) -> Color {
        entry.errorText == nil ? .white.opacity(0.4) : WTheme.blue.opacity(0.85)
    }

    private var smallView: some View {
        VStack(alignment: .leading, spacing: 5) {
            header
            if let snap = entry.snapshot, snap.connected {
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    Image(systemName: "arrow.down")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(WTheme.accent)
                    Text(wRate(snap.downRate))
                        .font(.system(size: 21, weight: .bold, design: .rounded))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .minimumScaleFactor(0.55)
                }
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    Image(systemName: "arrow.up")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(WTheme.blue)
                    Text(wRate(snap.upRate))
                        .font(.system(size: 15, weight: .semibold, design: .rounded))
                        .foregroundStyle(.white.opacity(0.9))
                        .lineLimit(1)
                        .minimumScaleFactor(0.65)
                }
                WSparkline(values: snap.downHistory)
                    .stroke(WTheme.accent, style: StrokeStyle(lineWidth: 1.4, lineCap: .round, lineJoin: .round))
                    .frame(height: 16)
                    .padding(.top, 1)
                Text(footerText(snap))
                    .font(.system(size: 8.5))
                    .foregroundStyle(footerColor(snap))
                    .lineLimit(2)
            } else {
                Spacer(minLength: 0)
                Text(emptyTitle)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.8))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                Text(emptyHint)
                    .font(.system(size: 9.5))
                    .foregroundStyle(.white.opacity(0.45))
                    .lineLimit(4)
                    .minimumScaleFactor(0.85)
                Spacer(minLength: 0)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var mediumView: some View {
        VStack(alignment: .leading, spacing: 8) {
            header
            if let snap = entry.snapshot, snap.connected {
                HStack(alignment: .center, spacing: 14) {
                    VStack(alignment: .leading, spacing: 7) {
                        rateLine(icon: "arrow.down", color: WTheme.accent, title: "下载", value: wRate(snap.downRate), size: 22)
                        rateLine(icon: "arrow.up", color: WTheme.blue, title: "上传", value: wRate(snap.upRate), size: 17)
                        Text(footerText(snap))
                            .font(.system(size: 9))
                            .foregroundStyle(footerColor(snap))
                            .lineLimit(2)
                    }
                    VStack(alignment: .trailing, spacing: 2) {
                        WSparkline(values: snap.downHistory)
                            .stroke(WTheme.accent, style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
                            .frame(height: 38)
                        Text("最近 \(max(snap.downHistory.count, 1)) 次采样")
                            .font(.system(size: 8))
                            .foregroundStyle(.white.opacity(0.35))
                            .lineLimit(1)
                    }
                    .frame(maxWidth: .infinity)
                }
            } else {
                Spacer(minLength: 0)
                Text(emptyTitle)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.8))
                    .lineLimit(1)
                Text(emptyHint)
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.45))
                    .lineLimit(3)
                    .minimumScaleFactor(0.85)
                Spacer(minLength: 0)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var header: some View {
        HStack(spacing: 4) {
            Image(systemName: "dot.radiowaves.left.and.right")
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(WTheme.accent)
            Text(headerTitle)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.white.opacity(0.75))
                .lineLimit(1)
            Spacer(minLength: 0)
        }
    }

    private var headerTitle: String {
        guard let snap = entry.snapshot, snap.connected else { return "实时网速" }
        if !snap.routerName.isEmpty { return snap.routerName }
        if !snap.hostname.isEmpty { return snap.hostname }
        return "实时网速"
    }

    private func rateLine(icon: String, color: Color, title: String, value: String, size: CGFloat) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            Image(systemName: icon)
                .font(.system(size: size * 0.5, weight: .bold))
                .foregroundStyle(color)
            VStack(alignment: .leading, spacing: 0) {
                Text(title)
                    .font(.system(size: 9))
                    .foregroundStyle(.white.opacity(0.4))
                Text(value)
                    .font(.system(size: size, weight: .bold, design: .rounded))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
            }
        }
    }

    @ViewBuilder
    private var accessoryView: some View {
        if let snap = entry.snapshot, snap.connected {
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 3) {
                    Image(systemName: "arrow.down")
                    Text(wRate(snap.downRate))
                }
                .font(.system(size: 15, weight: .semibold, design: .rounded))
                HStack(spacing: 3) {
                    Image(systemName: "arrow.up")
                    Text(wRate(snap.upRate))
                }
                .font(.system(size: 13, weight: .medium, design: .rounded))
                Text("\(snap.hostname.isEmpty ? (snap.routerName.isEmpty ? "实时网速" : snap.routerName) : snap.hostname) · \(wClockFormatter.string(from: snap.updatedAt))")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            VStack(alignment: .leading, spacing: 1) {
                Text("实时网速")
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1)
                Text(entry.errorText ?? (entry.snapshot != nil ? "打开 App 连接路由器" : "编辑小组件粘贴配置码"))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}
