import Foundation
import SwiftUI

/// 「流量明细」页的数据模型：每 2 秒采样一次路由助手的 traffic_detail，
/// 用前后两次快照的差值计算接口 / 设备的实时速率，并按设备聚合活跃连接。
@MainActor
final class TrafficDetailModel: ObservableObject {
    struct InterfaceRow: Identifiable, Equatable {
        let name: String
        var rxRate: Double = 0      // 接口接收速率（进入路由器，通常对应下载）
        var txRate: Double = 0      // 接口发送速率
        var rxBytes: Int64 = 0
        var txBytes: Int64 = 0
        var up: Bool = true
        var wireless: Bool = false
        var speed: Int = 0

        var id: String { name }

        var tag: String {
            let n = name.lowercased()
            if n.contains("wan") || n.contains("pppoe") { return "WAN" }
            if n.hasPrefix("br-lan") || n == "br0" { return "网桥" }
            if n.hasPrefix("wg") || n.hasPrefix("tun") || n.contains("tailscale") { return "VPN" }
            if wireless { return "无线" }
            if n.hasPrefix("docker") || n.hasPrefix("br-") { return "虚拟网卡" }
            return "以太网"
        }

        var icon: String {
            let n = name.lowercased()
            if n.hasPrefix("wg") || n.hasPrefix("tun") || n.contains("tailscale") { return "lock.shield" }
            if wireless { return "wifi" }
            if n.contains("wan") || n.contains("pppoe") { return "globe" }
            if n.hasPrefix("br-") || n == "br0" { return "arrow.triangle.merge" }
            return "cable.connector"
        }
    }

    struct DeviceRow: Identifiable, Equatable {
        let id: String              // IP
        let name: String
        let detail: String          // 主机名 / MAC
        let icon: String
        var downRate: Double = 0
        var upRate: Double = 0
        var downBytes: Int64 = 0
        var upBytes: Int64 = 0
        var connections: Int = 0
    }

    struct ConnectionRow: Identifiable, Equatable {
        let id: String
        let proto: String
        let state: String
        let clientName: String
        let clientIP: String
        let remote: String
        let downBytes: Int64
        let upBytes: Int64

        var totalBytes: Int64 { downBytes + upBytes }
    }

    @Published var interfaceRows: [InterfaceRow] = []
    @Published var deviceRows: [DeviceRow] = []
    @Published var connectionRows: [ConnectionRow] = []
    @Published var downHistory: [Double] = []
    @Published var upHistory: [Double] = []
    @Published var totalDown: Double = 0
    @Published var totalUp: Double = 0
    @Published var connCount: Int = 0
    @Published var connMax: Int = 0
    @Published var acctAvailable = true
    @Published var conntrackAvailable = true
    @Published var helperUnavailable = false
    @Published var errorText: String?
    @Published var updatedAt: Date?
    @Published var isRefreshing = false
    @Published var hasLoaded = false

    private var prevInterfaces: [String: (rx: Int64, tx: Int64)] = [:]
    private var prevConnBytes: [String: (up: Int64, down: Int64)] = [:]
    private var prevSampleAt: Date?

    /// 离开页面或切换路由器时清空，避免用旧接口计数算错速率
    func reset() {
        prevInterfaces = [:]
        prevConnBytes = [:]
        prevSampleAt = nil
        interfaceRows = []
        deviceRows = []
        connectionRows = []
        downHistory = []
        upHistory = []
        totalDown = 0
        totalUp = 0
        connCount = 0
        connMax = 0
        errorText = nil
        updatedAt = nil
        hasLoaded = false
    }

    func poll(store: AppStore) async {
        if isRefreshing { return }
        isRefreshing = true
        defer { isRefreshing = false }

        do {
            let sample = try await store.fetchTrafficDetail()
            helperUnavailable = false
            errorText = nil
            apply(sample, store: store)
            hasLoaded = true
        } catch {
            if let e = error as? UbusError, e.code == 3 || e.code == 4 {
                helperUnavailable = true
            }
            errorText = store.friendly(error)
        }
    }

    // MARK: 采样处理

    private func apply(_ sample: TrafficDetailSample, store: AppStore) {
        let now = Date()
        let dt = prevSampleAt.map { now.timeIntervalSince($0) } ?? 0
        let valid = dt > 0.2 && dt < 60

        // 1) 接口速率
        var rows: [InterfaceRow] = []
        var nextPrevInterfaces: [String: (rx: Int64, tx: Int64)] = [:]
        for item in sample.interfaces where Self.isDisplayInterface(item.name) {
            var row = InterfaceRow(name: item.name)
            row.rxBytes = item.rx
            row.txBytes = item.tx
            row.up = item.up
            row.wireless = item.wireless
            row.speed = item.speed
            if valid, let prev = prevInterfaces[item.name] {
                row.rxRate = Double(max(0, item.rx - prev.rx)) / dt
                row.txRate = Double(max(0, item.tx - prev.tx)) / dt
            }
            nextPrevInterfaces[item.name] = (item.rx, item.tx)
            rows.append(row)
        }
        rows.sort { lhs, rhs in
            let lp = Self.interfacePriority(lhs.name)
            let rp = Self.interfacePriority(rhs.name)
            if lp != rp { return lp < rp }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }
        prevInterfaces = nextPrevInterfaces

        // 2) 设备名称表（DHCP 租约 / 主机表 + 用户备注 + ARP）
        let routerIP = Self.hostOnly(store.activeProfile?.host ?? "")
        struct Endpoint {
            let name: String
            let detail: String
            let icon: String
            let isRouter: Bool
        }
        var known: [String: Endpoint] = [:]
        for device in store.devices where !device.ip.isEmpty && device.ip != routerIP {
            let alias = store.alias(for: device)
            let baseName = device.hostname.isEmpty ? "未知设备" : device.hostname
            let name = alias ?? baseName
            var parts: [String] = []
            if !device.hostname.isEmpty, device.hostname != name { parts.append(device.hostname) }
            if !device.mac.isEmpty { parts.append(device.mac) }
            let detail = parts.isEmpty ? device.ip : parts.joined(separator: " · ")
            known[device.ip] = Endpoint(name: name, detail: detail, icon: Self.icon(forName: "\(name) \(device.hostname)"), isRouter: false)
        }
        for (ip, mac) in sample.arp where known[ip] == nil && ip != routerIP {
            known[ip] = Endpoint(name: "未知设备", detail: mac, icon: "questionmark.circle", isRouter: false)
        }

        func endpoint(for ip: String) -> Endpoint? {
            if !routerIP.isEmpty && ip == routerIP {
                return Endpoint(name: "路由器自身", detail: ip, icon: "wifi.router", isRouter: true)
            }
            return known[ip]
        }

        // 3) 连接 → 设备聚合（按连接增量算实时速率，连接关闭不会把速率拉成负数）
        var nextPrevConn: [String: (up: Int64, down: Int64)] = [:]
        var agg: [String: DeviceRow] = [:]
        var connRows: [ConnectionRow] = []

        for (index, conn) in sample.connections.enumerated() {
            let srcEP = endpoint(for: conn.src)
            let dstEP = endpoint(for: conn.dst)

            let clientIsSrc: Bool
            let clientIP: String
            let clientEP: Endpoint
            if let s = srcEP, !s.isRouter {
                clientIsSrc = true
                clientIP = conn.src
                clientEP = s
            } else if let d = dstEP, !d.isRouter {
                clientIsSrc = false
                clientIP = conn.dst
                clientEP = d
            } else if let s = srcEP, s.isRouter, dstEP == nil, Self.isPrivateIP(conn.dst) {
                // 路由器发往局域网内未登记设备的连接，归到目标 IP
                clientIsSrc = false
                clientIP = conn.dst
                clientEP = Endpoint(name: "未知设备", detail: conn.dst, icon: "questionmark.circle", isRouter: false)
            } else if let s = srcEP, s.isRouter {
                clientIsSrc = true
                clientIP = conn.src
                clientEP = s
            } else if let d = dstEP, d.isRouter, Self.isPrivateIP(conn.src) {
                clientIsSrc = true
                clientIP = conn.src
                clientEP = Endpoint(name: "未知设备", detail: conn.src, icon: "questionmark.circle", isRouter: false)
            } else if dstEP != nil {
                clientIsSrc = true
                clientIP = conn.src
                clientEP = Endpoint(name: "未知设备", detail: conn.src, icon: "questionmark.circle", isRouter: false)
            } else {
                // 与局域网无关的外部连接
                continue
            }

            let upBytes = clientIsSrc ? conn.bytes : conn.rbytes
            let downBytes = clientIsSrc ? conn.rbytes : conn.bytes
            let remoteIP = clientIsSrc ? conn.dst : conn.src
            let remotePort = clientIsSrc ? conn.dport : conn.sport
            let key = conn.identity
            let prev = prevConnBytes[key]
            let deltaUp = valid ? Double(max(0, upBytes - (prev?.up ?? upBytes))) : 0
            let deltaDown = valid ? Double(max(0, downBytes - (prev?.down ?? downBytes))) : 0
            nextPrevConn[key] = (upBytes, downBytes)

            var row = agg[clientIP] ?? DeviceRow(id: clientIP,
                                                 name: clientEP.name,
                                                 detail: clientEP.detail.isEmpty ? clientIP : clientEP.detail,
                                                 icon: clientEP.icon)
            row.connections += 1
            row.upBytes += upBytes
            row.downBytes += downBytes
            if valid {
                row.upRate += deltaUp / dt
                row.downRate += deltaDown / dt
            }
            agg[clientIP] = row

            let remoteHost = remoteIP.contains(":") ? "[\(remoteIP)]" : remoteIP
            connRows.append(ConnectionRow(id: "\(key)#\(index)",
                                          proto: conn.proto,
                                          state: conn.state,
                                          clientName: clientEP.name,
                                          clientIP: clientIP,
                                          remote: "\(remoteHost):\(remotePort)",
                                          downBytes: downBytes,
                                          upBytes: upBytes))
        }

        var devices = Array(agg.values)
        devices.sort { lhs, rhs in
            let lr = lhs.downRate + lhs.upRate
            let rr = rhs.downRate + rhs.upRate
            if lr != rr { return lr > rr }
            let lb = lhs.downBytes + lhs.upBytes
            let rb = rhs.downBytes + rhs.upBytes
            if lb != rb { return lb > rb }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }
        connRows.sort { lhs, rhs in
            if lhs.totalBytes != rhs.totalBytes { return lhs.totalBytes > rhs.totalBytes }
            return lhs.remote < rhs.remote
        }

        prevConnBytes = nextPrevConn
        prevSampleAt = now

        // 4) 汇总（口径与概览页「实时流量」一致）+ 曲线
        totalDown = store.system.rxRate
        totalUp = store.system.txRate
        downHistory.append(totalDown)
        upHistory.append(totalUp)
        if downHistory.count > 40 { downHistory.removeFirst(downHistory.count - 40) }
        if upHistory.count > 40 { upHistory.removeFirst(upHistory.count - 40) }

        interfaceRows = rows
        deviceRows = devices
        connectionRows = Array(connRows.prefix(80))
        connCount = sample.count
        connMax = sample.max
        acctAvailable = sample.acct
        conntrackAvailable = sample.conntrackAvailable
        updatedAt = now
    }

    // MARK: 工具

    private static func isDisplayInterface(_ name: String) -> Bool {
        let n = name.lowercased()
        let skip = ["veth", "docker", "ifb", "sit", "erspan", "ip6tnl", "ip6gre", "teql", "dummy", "bonding_masters"]
        if skip.contains(where: { n.hasPrefix($0) }) { return false }
        if n.hasPrefix("br-") && n != "br-lan" && n != "br0" && !n.hasPrefix("br-wan") && !n.hasPrefix("br-guest") { return false }
        return true
    }

    private static func interfacePriority(_ name: String) -> Int {
        let n = name.lowercased()
        if n.contains("wan") || n.contains("pppoe") { return 0 }
        if n.hasPrefix("eth") || n.hasPrefix("en") { return 1 }
        if n.hasPrefix("br-") || n == "br0" { return 2 }
        if n.hasPrefix("wlan") || n.hasPrefix("rax") || n.hasPrefix("phy") { return 3 }
        if n.hasPrefix("wg") || n.hasPrefix("tun") || n.contains("tailscale") { return 4 }
        return 5
    }

    private static func hostOnly(_ host: String) -> String {
        var s = host.trimmingCharacters(in: .whitespacesAndNewlines)
        if let range = s.range(of: "://") { s = String(s[range.upperBound...]) }
        if let slash = s.firstIndex(of: "/") { s = String(s[..<slash]) }
        if let colon = s.lastIndex(of: ":"), !s.contains("]") { s = String(s[..<colon]) }
        return s
    }

    static func isPrivateIP(_ ip: String) -> Bool {
        if ip.hasPrefix("10.") || ip.hasPrefix("192.168.") || ip.hasPrefix("169.254.") { return true }
        if ip.hasPrefix("172.") {
            let parts = ip.split(separator: ".")
            if parts.count >= 2, let second = Int(parts[1]), (16...31).contains(second) { return true }
        }
        if ip.lowercased().hasPrefix("fe80:") || ip.lowercased().hasPrefix("fc") || ip.lowercased().hasPrefix("fd") { return true }
        return false
    }

    private static func icon(forName name: String) -> String {
        let n = name.lowercased()
        if n.contains("iphone") || n.contains("phone") || n.contains("手机") { return "iphone" }
        if n.contains("ipad") || n.contains("tablet") || n.contains("平板") { return "ipad" }
        if n.contains("macbook") || n.contains("imac") || n.contains("mac") { return "laptopcomputer" }
        if n.contains("tv") || n.contains("电视") || n.contains("appletv") { return "tv" }
        if n.contains("playstation") || n.contains("xbox") || n.contains("switch") || n.contains("游戏") { return "gamecontroller" }
        if n.contains("nas") || n.contains("server") || n.contains("群晖") || n.contains("威联通") { return "externaldrive.connected.to.line.below" }
        if n.contains("camera") || n.contains("cam") || n.contains("摄像") { return "video" }
        if n.contains("printer") || n.contains("打印") { return "printer" }
        if n.contains("watch") || n.contains("手表") { return "applewatch" }
        if n.contains("pc") || n.contains("desktop") || n.contains("电脑") || n.contains("win") { return "desktopcomputer" }
        return "wifi"
    }
}
