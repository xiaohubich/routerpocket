import WidgetKit
import SwiftUI

// MARK: - 时间线

struct SpeedEntry: TimelineEntry {
    let date: Date
    let snapshot: WidgetShared.Snapshot?
}

struct SpeedProvider: TimelineProvider {
    func placeholder(in context: Context) -> SpeedEntry {
        let demo = WidgetShared.Snapshot(connected: true,
                                         hostname: "iStoreOS",
                                         routerName: "书房软路由",
                                         downRate: 12.4 * 1024 * 1024,
                                         upRate: 1.15 * 1024 * 1024,
                                         downHistory: [2.1, 3.4, 4.8, 4.2, 6.5, 8.1, 7.2, 9.6, 10.4, 11.8, 10.9, 12.4].map { $0 * 1024 * 1024 },
                                         upHistory: [0.3, 0.4, 0.6, 0.5, 0.7, 0.9, 0.8, 0.9, 1.0, 1.1, 1.0, 1.15].map { $0 * 1024 * 1024 },
                                         updatedAt: Date())
        return SpeedEntry(date: Date(), snapshot: demo)
    }

    func getSnapshot(in context: Context, completion: @escaping (SpeedEntry) -> Void) {
        if context.isPreview {
            completion(placeholder(in: context))
        } else {
            completion(SpeedEntry(date: Date(), snapshot: WidgetShared.load()))
        }
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<SpeedEntry>) -> Void) {
        let entry = SpeedEntry(date: Date(), snapshot: WidgetShared.load())
        // WidgetKit 会按系统预算节流；App 在前台且已连接时会主动 reload（约每 8 秒一次），
        // 这里的 60 秒只是 App 不在前台时的兜底刷新。
        let next = Date().addingTimeInterval(60)
        completion(Timeline(entries: [entry], policy: .after(next)))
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
        StaticConfiguration(kind: WidgetShared.kind, provider: SpeedProvider()) { entry in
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
        } else if #available(iOS 17.0, *) {
            mainView
                .containerBackground(for: .widget) { WTheme.bg }
        } else {
            mainView
                .padding(12)
                .background(WTheme.bg)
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
                Text(wStamp(snap))
                    .font(.system(size: 9))
                    .foregroundStyle(.white.opacity(0.4))
                    .lineLimit(1)
            } else {
                Spacer(minLength: 0)
                Text("打开 App 连接")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.8))
                Text("连接路由器后显示实时网速")
                    .font(.system(size: 10))
                    .foregroundStyle(.white.opacity(0.45))
                    .lineLimit(2)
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
                        Text(wStamp(snap))
                            .font(.system(size: 9))
                            .foregroundStyle(.white.opacity(0.4))
                            .lineLimit(1)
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
                Text("未连接路由器")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.8))
                Text("打开 RouterPocket 连接后，小组件会显示实时网速")
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.45))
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
                Text("\(snap.hostname.isEmpty ? "实时网速" : snap.hostname) · \(wClockFormatter.string(from: snap.updatedAt))")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            VStack(alignment: .leading, spacing: 1) {
                Text("实时网速")
                    .font(.system(size: 13, weight: .semibold))
                Text("打开 App 连接路由器")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}
