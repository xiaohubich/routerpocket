import Foundation

// MARK: - 路由器配置

struct RouterProfile: Identifiable, Codable, Equatable, Hashable {
    var id: UUID = UUID()
    var name: String
    var host: String                 // 192.168.100.1 / router.lan / https://router.example.com
    var username: String = "root"
    var useTLS: Bool = false
    var allowSelfSigned: Bool = false
    var port: Int? = nil

    /// 规范化后的基础地址，例如 http://192.168.100.1
    var baseURL: URL? {
        var s = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return nil }
        if !s.lowercased().hasPrefix("http://"), !s.lowercased().hasPrefix("https://") {
            s = (useTLS ? "https://" : "http://") + s
        }
        guard var comps = URLComponents(string: s) else { return nil }
        if let port { comps.port = port }
        return comps.url
    }
}

// MARK: - 系统概览

struct SystemSnapshot: Equatable {
    var hostname: String = "OpenWrt"
    var model: String = "—"
    var release: String = "—"
    var uptime: TimeInterval = 0
    var load: [Double] = [0, 0, 0]
    var memTotal: Int64 = 0
    var memFree: Int64 = 0
    var memAvailable: Int64?
    var memBuffered: Int64 = 0
    var memCached: Int64 = 0
    var swapTotal: Int64 = 0
    var swapFree: Int64 = 0
    var temperature: Double?
    var cpuPercent: Double?         // 0...1；nil 表示尚未采样或固件禁止读取
    var rxBytes: Int64 = 0
    var txBytes: Int64 = 0
    var rxRate: Double = 0          // bytes/s
    var txRate: Double = 0          // bytes/s

    var memUsedPercent: Double {
        guard memTotal > 0 else { return 0 }
        let avail = memAvailable ?? (memFree + memBuffered + memCached)
        return max(0, min(1, Double(memTotal - avail) / Double(memTotal)))
    }

    var memUsed: Int64 {
        Int64(Double(memTotal) * memUsedPercent)
    }
}

// MARK: - 终端设备

struct ClientDevice: Identifiable, Equatable {
    var mac: String
    var ip: String
    var hostname: String
    var expires: Date?

    var id: String { mac.isEmpty ? ip : mac }

    var displayName: String {
        hostname.isEmpty ? "未知设备" : hostname
    }

    var isOnline: Bool {
        guard let expires else { return true }
        return expires > Date()
    }
}

// MARK: - 服务

struct RouterService: Identifiable, Equatable {
    var name: String
    var running: Bool
    var enabled: Bool

    var id: String { name }
}

// MARK: - 文件管理（路由助手 fs_*）

struct RemoteMount: Identifiable, Equatable {
    let fs: String
    let mount: String
    let total: Int64
    let used: Int64
    let avail: Int64

    var id: String { mount }

    var displayName: String {
        if mount == "/" { return "根目录" }
        let name = (mount as NSString).lastPathComponent
        return name.isEmpty ? mount : name
    }

    var usedFraction: Double {
        guard total > 0 else { return 0 }
        return max(0, min(1, Double(used) / Double(total)))
    }
}

enum RemoteEntryKind: String {
    case directory = "dir"
    case file = "file"
    case link = "link"
    case other = "other"
}

struct RemoteEntry: Identifiable, Equatable {
    let name: String
    let path: String
    let kind: RemoteEntryKind
    let size: Int64
    let mtime: Date?
    let linkTarget: String?

    var id: String { path }
    var isDirectory: Bool { kind == .directory }
}

// MARK: - 流量明细（路由助手 traffic_detail）

struct TrafficInterfaceSample: Equatable {
    let name: String
    let rx: Int64
    let tx: Int64
    let rxPackets: Int64
    let txPackets: Int64
    let up: Bool
    let wireless: Bool
    let speed: Int
}

struct TrafficConnectionSample: Equatable {
    let proto: String
    let src: String
    let dst: String
    let sport: Int
    let dport: Int
    let state: String
    let packets: Int64
    let bytes: Int64          // 原始方向：src → dst
    let rpackets: Int64
    let rbytes: Int64         // 应答方向：dst → src

    /// 同一条连接的稳定标识（跨采样对比增量用）
    var identity: String { "\(proto)|\(src):\(sport)|\(dst):\(dport)" }
}

struct TrafficDetailSample: Equatable {
    let time: Date
    let interfaces: [TrafficInterfaceSample]
    let conntrackAvailable: Bool
    let acct: Bool            // 是否启用了连接字节计数
    let count: Int
    let max: Int
    let connections: [TrafficConnectionSample]
    let arp: [String: String] // ip -> mac
}

// MARK: - 字典取值辅助（ubus 返回的 JSON 是 [String: Any]）

extension Dictionary where Key == String, Value == Any {
    func int64(_ key: String) -> Int64 {
        if let n = self[key] as? NSNumber { return n.int64Value }
        if let s = self[key] as? String, let v = Int64(s) { return v }
        return 0
    }

    func double(_ key: String) -> Double {
        if let n = self[key] as? NSNumber { return n.doubleValue }
        if let s = self[key] as? String, let v = Double(s) { return v }
        return 0
    }

    func string(_ key: String) -> String {
        if let s = self[key] as? String { return s }
        if let n = self[key] as? NSNumber { return n.stringValue }
        return ""
    }

    func dict(_ key: String) -> [String: Any] {
        self[key] as? [String: Any] ?? [:]
    }
}
