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

    /// 一次取数的结果。失败时若已有旧缓存仍返回旧快照，并把错误放在 error 里。
    /// 所有字段都是值类型，可安全跨任务组返回。
    struct Outcome: Sendable {
        var snapshot: WidgetShared.Snapshot?
        var error: String?
    }

    private static let cacheKey = "widget.speed.direct.cache"
    /// 小组件扩展的时间预算很紧：时间线生成太慢会被系统直接终止，桌面就一直停在灰色骨架屏。
    /// 所以扩展里的网络请求全部用 2 秒超时，宁可尽快显示错误提示，也不要长时间挂起。
    private static let loginTimeout: TimeInterval = 2.0
    private static let readTimeout: TimeInterval = 2.0
    /// 需要瞬时速率（没有缓存或缓存超过 8 秒）时，隔 0.8 秒连采两次
    private static let sampleGap: UInt64 = 800_000_000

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

    /// 取一次当前网速。只做一次登录 + 一到两次网卡计数读取，不在这里长时间等待。
    static func fetch(_ config: WidgetRouterConfig) async -> Outcome {
        guard let base = config.baseURL else {
            return Outcome(snapshot: cachedSnapshot(config), error: "路由器地址无效，请重新复制配置码")
        }
        let client = UbusClient(baseURL: base, allowSelfSigned: config.selfSigned)
        do {
            try await client.login(username: config.user, password: config.pass, timeout: loginTimeout)
            defer { Task { await client.logout() } }

            let now0 = Date()
            var prev = loadCache()
            // 缓存为空或已过期（超过 8 秒）：现场隔 0.8 秒连采两次，直接得到瞬时速率；
            // 缓存较新（App 在前台每隔几秒触发了刷新）：本次读数与缓存差分即可，少等一次。
            let needPair = prev == nil || now0.timeIntervalSince(prev!.at) > 8
            var current = try await readCounters(client)
            if needPair {
                try Task.checkCancellation()
                try await Task.sleep(nanoseconds: sampleGap)
                try Task.checkCancellation()
                let second = try await readCounters(client)
                prev = Cache(rx: current.rx, tx: current.tx, at: now0,
                             downRate: prev?.downRate ?? 0,
                             upRate: prev?.upRate ?? 0,
                             downHistory: prev?.downHistory ?? [],
                             upHistory: prev?.upHistory ?? [],
                             updatedAt: prev?.updatedAt ?? now0)
                current = second
            }
            let now = Date()
            var down = 0.0
            var up = 0.0
            var downHistory = prev?.downHistory ?? []
            var upHistory = prev?.upHistory ?? []
            if let prev {
                let dt = now.timeIntervalSince(prev.at)
                if dt > 0.2 && dt < 900 {
                    down = Double(max(0, current.rx - prev.rx)) / dt
                    up = Double(max(0, current.tx - prev.tx)) / dt
                }
                downHistory.append(down)
                upHistory.append(up)
                if downHistory.count > 24 { downHistory.removeFirst(downHistory.count - 24) }
                if upHistory.count > 24 { upHistory.removeFirst(upHistory.count - 24) }
            }
            let cache = Cache(rx: current.rx, tx: current.tx, at: now,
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
            return Outcome(snapshot: snapshot, error: nil)
        } catch {
            return Outcome(snapshot: cachedSnapshot(config), error: friendly(error))
        }
    }

    private static func readCounters(_ client: UbusClient) async throws -> (rx: Int64, tx: Int64) {
        let raw = try await client.call("luci-rpc", "getNetworkDevices", [:], reloginOnDenied: true, timeout: readTimeout)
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
        if let e = error as? UbusError {
            if e.code == 7 { return "连接路由器超时（检查 Wi-Fi / VPN 与地址）" }
            return e.message
        }
        if error is CancellationError { return "读取被中断，稍后自动重试" }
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
