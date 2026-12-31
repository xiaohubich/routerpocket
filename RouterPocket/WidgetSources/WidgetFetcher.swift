import Foundation

/// 小组件「直连路由器」配置：由主 App 的「设置 → 桌面小组件」生成配置码（`RP1.` + base64url(JSON)）。
/// 免费 Apple ID 自签会剥离 App Group 权限，主 App 与小组件无法共享数据；此时小组件用配置码里的
/// 地址与账号自行登录路由器读取网速。配置码由 WidgetKit 保存在小组件自己的容器里，不离开本机。
struct WidgetRouterConfig: Codable, Equatable {
    var v: Int = 1
    var name: String
    var host: String
    var port: Int?
    var tls: Bool
    var selfSigned: Bool
    var user: String
    var pass: String

    /// 规范化后的基础地址，例如 http://192.168.100.1
    var baseURL: URL? {
        var s = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return nil }
        if !s.lowercased().hasPrefix("http://"), !s.lowercased().hasPrefix("https://") {
            s = (tls ? "https://" : "http://") + s
        }
        guard var comps = URLComponents(string: s) else { return nil }
        if let port { comps.port = port }
        return comps.url
    }

    static func parse(code: String) -> WidgetRouterConfig? {
        var body = code
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\n", with: "")
            .replacingOccurrences(of: "\r", with: "")
            .replacingOccurrences(of: " ", with: "")
        guard !body.isEmpty else { return nil }
        if body.hasPrefix("RP1.") { body.removeFirst(4) }
        body = body.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while body.count % 4 != 0 { body += "=" }
        guard let data = Data(base64Encoded: body) else { return nil }
        return try? JSONDecoder().decode(WidgetRouterConfig.self, from: data)
    }
}

/// 直连模式：小组件进程里直接登录路由器 /ubus，读取 luci-rpc 的网卡计数并差分出速率。
/// 采样缓存（上次计数、速率曲线）保存在小组件自己的 UserDefaults 里。
enum WidgetSpeedFetcher {
    struct Cache: Codable {
        var rx: Int64
        var tx: Int64
        var at: Date
        var downRate: Double
        var upRate: Double
        var downHistory: [Double]
        var upHistory: [Double]
        var updatedAt: Date
    }

    private static let cacheKey = "widget.speed.direct.cache"

    private static func loadCache() -> Cache? {
        guard let data = UserDefaults.standard.data(forKey: cacheKey) else { return nil }
        return try? JSONDecoder().decode(Cache.self, from: data)
    }

    private static func saveCache(_ cache: Cache) {
        if let data = try? JSONEncoder().encode(cache) {
            UserDefaults.standard.set(data, forKey: cacheKey)
        }
    }

    static func cachedSnapshot(_ config: WidgetRouterConfig) -> WidgetShared.Snapshot? {
        guard let cache = loadCache() else { return nil }
        return WidgetShared.Snapshot(connected: true,
                                     hostname: "",
                                     routerName: config.name,
                                     downRate: cache.downRate,
                                     upRate: cache.upRate,
                                     downHistory: cache.downHistory,
                                     upHistory: cache.upHistory,
                                     updatedAt: cache.updatedAt)
    }

    /// 返回（快照, 错误提示）。失败时若已有缓存仍返回上次快照，并把错误放在 error 里。
    static func fetch(_ config: WidgetRouterConfig) async -> (snapshot: WidgetShared.Snapshot?, error: String?) {
        guard let base = config.baseURL else {
            return (cachedSnapshot(config), "路由器地址无效，请重新复制配置码")
        }
        let client = UbusClient(baseURL: base, allowSelfSigned: config.selfSigned)
        do {
            try await client.login(username: config.user, password: config.pass)
            defer { Task { await client.logout() } }

            let now0 = Date()
            var first = try await readCounters(client)
            var prev = loadCache()
            // 没有近期缓存（或距上次采样太久）时，隔 1.2 秒连采两次，第一次刷新就能显示真实速率
            if prev == nil || now0.timeIntervalSince(prev?.at ?? .distantPast) > 300 {
                try? await Task.sleep(nanoseconds: 1_200_000_000)
                let second = try await readCounters(client)
                prev = Cache(rx: first.rx, tx: first.tx, at: now0,
                             downRate: 0, upRate: 0, downHistory: [], upHistory: [],
                             updatedAt: now0)
                first = second
            }
            let now = Date()
            var down = 0.0
            var up = 0.0
            var downHistory = prev?.downHistory ?? []
            var upHistory = prev?.upHistory ?? []
            if let prev {
                let dt = now.timeIntervalSince(prev.at)
                if dt > 0.2 && dt < 900 {
                    down = Double(max(0, first.rx - prev.rx)) / dt
                    up = Double(max(0, first.tx - prev.tx)) / dt
                }
                downHistory.append(down)
                upHistory.append(up)
                if downHistory.count > 24 { downHistory.removeFirst(downHistory.count - 24) }
                if upHistory.count > 24 { upHistory.removeFirst(upHistory.count - 24) }
            }
            let cache = Cache(rx: first.rx, tx: first.tx, at: now,
                              downRate: down, upRate: up,
                              downHistory: downHistory, upHistory: upHistory,
                              updatedAt: now)
            saveCache(cache)
            let snapshot = WidgetShared.Snapshot(connected: true,
                                                 hostname: "",
                                                 routerName: config.name,
                                                 downRate: down,
                                                 upRate: up,
                                                 downHistory: downHistory,
                                                 upHistory: upHistory,
                                                 updatedAt: now)
            return (snapshot, nil)
        } catch {
            return (cachedSnapshot(config), friendly(error))
        }
    }

    private static func readCounters(_ client: UbusClient) async throws -> (rx: Int64, tx: Int64) {
        let raw = try await client.call("luci-rpc", "getNetworkDevices", [:], reloginOnDenied: true, timeout: 6)
        guard let map = raw as? [String: Any] else {
            throw UbusError(code: -5, message: "路由器未返回网卡计数")
        }
        var rx: Int64 = 0
        var tx: Int64 = 0
        for (name, value) in map {
            guard isPhysicalInterface(name), let info = value as? [String: Any] else { continue }
            let stats = info["stats"] as? [String: Any]
            rx += (stats?["rx_bytes"] as? NSNumber)?.int64Value ?? 0
            tx += (stats?["tx_bytes"] as? NSNumber)?.int64Value ?? 0
        }
        guard rx > 0 || tx > 0 else {
            throw UbusError(code: -5, message: "未读到网卡流量计数")
        }
        return (rx, tx)
    }

    /// 与 App 内保持一致：只统计物理口 / WAN / 无线，避免网桥与成员口重复累加
    private static func isPhysicalInterface(_ name: String) -> Bool {
        let skip = ["lo", "br-", "docker", "veth", "tun", "tap", "wg", "sit", "gre", "ifb", "teql", "bond", "rmnet"]
        if skip.contains(where: { name.hasPrefix($0) }) { return false }
        return name.hasPrefix("eth") || name.hasPrefix("en") || name.hasPrefix("wan") || name.hasPrefix("pppoe") || name.hasPrefix("wlan")
    }

    private static func friendly(_ error: Error) -> String {
        if let e = error as? UbusError { return e.message }
        if let e = error as? URLError {
            switch e.code {
            case .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed:
                return "无法连接到路由器（检查 Wi-Fi / VPN 与地址）"
            case .timedOut:
                return "连接路由器超时"
            case .notConnectedToInternet, .networkConnectionLost:
                return "网络不可用"
            case .secureConnectionFailed, .serverCertificateUntrusted, .serverCertificateHasBadDate:
                return "HTTPS 证书校验失败，请编辑配置码开启自签名"
            default:
                break
            }
        }
        return error.localizedDescription
    }
}
