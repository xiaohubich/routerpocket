import Foundation

/// 主 App 与「实时网速」桌面小组件共享的常量与快照结构。
/// 本文件同时加入 App 与 Widget 两个 target，只依赖 Foundation。
///
/// 数据通过 App Group 的共享 UserDefaults 传递：App 在前台每 3 秒采样一次网速并写入快照，
/// 小组件读取最近一次快照展示。密码、会话等敏感信息不会写入这里。
enum WidgetShared {
    static let appGroup = "group.com.routerpocket.app"
    static let kind = "RouterPocketSpeedWidget"
    static let snapshotKey = "widget.speed.snapshot"

    struct Snapshot: Codable, Equatable {
        var connected: Bool
        var hostname: String
        var routerName: String
        var downRate: Double
        var upRate: Double
        var downHistory: [Double]
        var upHistory: [Double]
        var updatedAt: Date
    }

    private static func defaults() -> UserDefaults? {
        UserDefaults(suiteName: appGroup)
    }

    /// App Group 共享容器是否真的可用。免费 Apple ID 自签（Sideloadly 等）会剥离该权限，
    /// 此时 `containerURL` 返回 nil，主 App 与小组件只能走「直连路由器」模式。
    static var isAvailable: Bool {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroup) != nil
    }

    static func save(_ snapshot: Snapshot?) {
        guard let defaults = defaults() else { return }
        if let snapshot, let data = try? JSONEncoder().encode(snapshot) {
            defaults.set(data, forKey: snapshotKey)
        } else {
            defaults.removeObject(forKey: snapshotKey)
        }
    }

    static func load() -> Snapshot? {
        guard let defaults = defaults(),
              let data = defaults.data(forKey: snapshotKey),
              let snapshot = try? JSONDecoder().decode(Snapshot.self, from: data) else { return nil }
        return snapshot
    }
}
