import Foundation
import SwiftUI
import LocalAuthentication

/// 路由器侧 rpcd 助手（routerpocket 对象）的检测状态
enum HelperStatus {
    case unknown      // 尚未探测
    case installed    // 已安装，CPU / 温度 / 释放缓存 / 文件读取均可用
    case missing      // 未安装，退回旧版 file.* 通道（多数 22.03 固件会被 ACL 拒绝）
}

@MainActor
final class AppStore: ObservableObject {

    // MARK: 持久化配置
    @Published var profiles: [RouterProfile] = [] {
        didSet { saveProfiles() }
    }
    /// 用户自定义的设备备注名，键为小写 MAC 地址
    @Published var deviceAliases: [String: String] = [:] {
        didSet { UserDefaults.standard.set(deviceAliases, forKey: Keys.aliases) }
    }
    @Published var activeProfileID: UUID? {
        didSet { UserDefaults.standard.set(activeProfileID?.uuidString, forKey: Keys.active) }
    }
    @Published var useBiometricLock: Bool = false {
        didSet {
            UserDefaults.standard.set(useBiometricLock, forKey: Keys.biometric)
            if !useBiometricLock { locked = false }
        }
    }
    @Published var locked: Bool = false

    // MARK: 连接状态
    @Published var isConnecting = false
    @Published var isLoggedIn = false
    @Published var lastError: String?

    // MARK: 业务数据
    @Published var system = SystemSnapshot()
    @Published var devices: [ClientDevice] = []
    @Published var services: [RouterService] = []
    @Published var trafficHistory: [Double] = []   // 下载速率历史
    @Published var historyTX: [Double] = []        // 上传速率历史
    @Published var lastUpdated: Date?
    @Published var busyService: String?
    /// 正在读取服务列表（首次加载或手动刷新）
    @Published var isLoadingServices = false
    /// 服务列表读取失败的原因；为空表示没有错误
    @Published var servicesError: String?
    @Published var helperStatus: HelperStatus = .unknown
    /// CPU 使用率不可用：固件禁止读 /proc/stat 且未安装路由助手
    @Published var cpuUnavailable = false

    private var client: UbusClient?
    private var lastTrafficSample: (rx: Int64, tx: Int64, at: Date)?
    private var lastCPUSample: (idle: Double, total: Double)?

    /// CPU 采样当前走的通道：助手 → 旧版 file.read → 不可用
    private enum CPUSource {
        case probing, helper, file, unavailable
    }
    private var cpuSource: CPUSource = .probing

    private struct HelperStats {
        var cpu: [Double]
        var temps: [Double]
    }

    private enum Keys {
        static let profiles = "rp.profiles"
        static let active = "rp.activeProfile"
        static let biometric = "rp.biometric"
        static let aliases = "rp.deviceAliases"
    }

    init() {
        let defaults = UserDefaults.standard
        if let data = defaults.data(forKey: Keys.profiles),
           let list = try? JSONDecoder().decode([RouterProfile].self, from: data) {
            profiles = list
        }
        if let s = defaults.string(forKey: Keys.active), let uuid = UUID(uuidString: s) {
            activeProfileID = uuid
        }
        if let saved = defaults.dictionary(forKey: Keys.aliases) as? [String: String] {
            deviceAliases = saved
        }
        useBiometricLock = defaults.bool(forKey: Keys.biometric)
        locked = useBiometricLock && !profiles.isEmpty
    }

    // MARK: - 设备备注

    func alias(for device: ClientDevice) -> String? {
        let key = device.mac.lowercased()
        guard !key.isEmpty, let value = deviceAliases[key], !value.isEmpty else { return nil }
        return value
    }

    /// 保存设备备注；传空字符串表示清除备注
    func setAlias(_ alias: String, for device: ClientDevice) {
        let key = device.mac.lowercased()
        guard !key.isEmpty else { return }
        let trimmed = alias.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            if deviceAliases[key] != nil {
                deviceAliases.removeValue(forKey: key)
            }
        } else {
            let limited = String(trimmed.prefix(40))
            if deviceAliases[key] != limited {
                deviceAliases[key] = limited
            }
        }
    }

    // MARK: - 配置与凭据

    var activeProfile: RouterProfile? {
        profiles.first { $0.id == activeProfileID }
    }

    func password(for profile: RouterProfile) -> String {
        KeychainStore.load(account: profile.id.uuidString) ?? ""
    }

    func savePassword(_ password: String, for profile: RouterProfile) {
        if password.isEmpty {
            KeychainStore.delete(account: profile.id.uuidString)
        } else {
            KeychainStore.save(password, account: profile.id.uuidString)
        }
    }

    func upsert(_ profile: RouterProfile, password: String) {
        if let idx = profiles.firstIndex(where: { $0.id == profile.id }) {
            profiles[idx] = profile
        } else {
            profiles.append(profile)
        }
        savePassword(password, for: profile)
        if activeProfileID == nil { activeProfileID = profile.id }
    }

    func deleteProfile(_ profile: RouterProfile) {
        profiles.removeAll { $0.id == profile.id }
        KeychainStore.delete(account: profile.id.uuidString)
        if activeProfileID == profile.id { activeProfileID = profiles.first?.id }
    }

    func switchProfile(_ profile: RouterProfile) {
        guard profile.id != activeProfileID || !isLoggedIn else { return }
        activeProfileID = profile.id
        resetConnectionState()
        Task { await connectActive() }
    }

    private func saveProfiles() {
        if let data = try? JSONEncoder().encode(profiles) {
            UserDefaults.standard.set(data, forKey: Keys.profiles)
        }
    }

    // MARK: - 连接管理

    func autoConnect() async {
        if isLoggedIn { return }
        await connectActive()
    }

    func connectActive() async {
        guard let profile = activeProfile else {
            lastError = "请先添加一个路由器配置"
            return
        }
        guard let base = profile.baseURL else {
            lastError = "路由器地址格式不正确"
            return
        }
        isConnecting = true
        defer { isConnecting = false }
        do {
            let c = UbusClient(baseURL: base, allowSelfSigned: profile.allowSelfSigned)
            try await c.login(username: profile.username, password: password(for: profile))
            client = c
            lastTrafficSample = nil
            lastCPUSample = nil
            trafficHistory = []
            historyTX = []
            helperStatus = .unknown
            cpuSource = .probing
            cpuUnavailable = false
            services = []
            servicesError = nil
            isLoadingServices = false
            isLoggedIn = true
            lastError = nil
            await refreshAll()
        } catch {
            client = nil
            isLoggedIn = false
            lastError = friendly(error)
        }
    }

    func disconnect() {
        let old = client
        Task { await old?.logout() }
        resetConnectionState()
    }

    private func resetConnectionState() {
        client = nil
        isLoggedIn = false
        system = SystemSnapshot()
        devices = []
        services = []
        servicesError = nil
        isLoadingServices = false
        trafficHistory = []
        historyTX = []
        lastTrafficSample = nil
        lastCPUSample = nil
        lastUpdated = nil
        lastError = nil
        helperStatus = .unknown
        cpuSource = .probing
        cpuUnavailable = false
    }

    func friendly(_ error: Error) -> String {
        if let e = error as? UbusError { return e.message }
        if let e = error as? URLError {
            switch e.code {
            case .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed:
                return "无法连接到路由器，确认 VPN 已连接、地址与端口正确"
            case .timedOut:
                return "连接超时，检查网络或 VPN 状态"
            case .notConnectedToInternet, .networkConnectionLost:
                return "网络不可用"
            case .secureConnectionFailed, .serverCertificateUntrusted, .serverCertificateHasBadDate:
                return "TLS 证书校验失败：关闭“使用 HTTPS”，或在高级选项里允许自签名证书"
            default:
                break
            }
        }
        return error.localizedDescription
    }

    // MARK: - 刷新

    /// 概览页 3 秒循环用的轻量刷新
    func refreshQuick() async {
        await refreshSystem()
        await refreshCPU()
        await refreshTraffic()
        lastUpdated = Date()
    }

    func refreshAll() async {
        await refreshSystem()
        await refreshCPU()
        await refreshTraffic()
        await refreshTemperature()
        await refreshDevices()
        await refreshServices()
        lastUpdated = Date()
    }

    // MARK: 系统信息（system info / system board）

    func refreshSystem() async {
        guard let client else { return }
        do {
            let infoRaw = try await client.call("system", "info")
            let boardRaw = try? await client.call("system", "board")
            let info = (infoRaw as? [String: Any]) ?? [:]
            let board = (boardRaw as? [String: Any]) ?? [:]

            var snap = system
            snap.uptime = info.double("uptime")
            if let load = info["load"] as? [NSNumber] {
                snap.load = load.map { $0.doubleValue }
            }
            let mem = info.dict("memory")
            snap.memTotal = mem.int64("total")
            snap.memFree = mem.int64("free")
            snap.memBuffered = mem.int64("buffered")
            snap.memCached = mem.int64("cached")
            snap.memAvailable = mem["available"] != nil ? mem.int64("available") : nil
            let swap = info.dict("swap")
            snap.swapTotal = swap.int64("total")
            snap.swapFree = swap.int64("free")

            let model = board.string("model")
            if !model.isEmpty { snap.model = model }
            let release = board.dict("release")
            let desc = release.string("description")
            if !desc.isEmpty {
                snap.release = desc
            } else if !release.string("version").isEmpty {
                snap.release = release.string("version")
            }
            let host = board.string("hostname")
            if !host.isEmpty {
                snap.hostname = host
            } else if !info.string("hostname").isEmpty {
                snap.hostname = info.string("hostname")
            }
            system = snap
            if lastError != nil { lastError = nil }
        } catch {
            lastError = friendly(error)
        }
    }

    // MARK: CPU 使用率（路由助手 stats 读取 /proc/stat 计数，回退 file.read）

    func refreshCPU() async {
        guard let client else { return }

        switch cpuSource {
        case .helper:
            if let stats = await fetchHelperStats(client) {
                applyCPUSample(stats.cpu)
            } else {
                // 助手被卸载或 rpcd 重启：回到探测流程
                helperStatus = .missing
                cpuSource = .probing
            }

        case .file:
            if let text = await readSmallFile("/proc/stat", using: client),
               let nums = Self.parseCPUStatLine(text) {
                applyCPUSample(nums)
            } else {
                cpuSource = .probing
            }

        case .probing:
            // 优先路由助手；没有则退回旧固件允许的 file.read（OpenWrt 22.03 默认会被 ACL 拒绝）
            if let stats = await fetchHelperStats(client) {
                helperStatus = .installed
                cpuSource = .helper
                applyCPUSample(stats.cpu)
            } else {
                helperStatus = .missing
                if let text = await readSmallFile("/proc/stat", using: client),
                   let nums = Self.parseCPUStatLine(text) {
                    cpuSource = .file
                    applyCPUSample(nums)
                } else {
                    cpuSource = .unavailable
                    markCPUUnavailable()
                }
            }

        case .unavailable:
            break
        }
    }

    private func markCPUUnavailable() {
        lastCPUSample = nil
        if !cpuUnavailable { cpuUnavailable = true }
        if system.cpuPercent != nil {
            var snap = system
            snap.cpuPercent = nil
            system = snap
        }
    }

    private func applyCPUSample(_ nums: [Double]) {
        guard nums.count >= 4 else { return }
        // user nice system idle iowait irq softirq steal [guest guest_nice]
        let firstEight = Array(nums.prefix(8))
        let total = firstEight.reduce(0, +)
        let idle = nums[3] + (nums.count > 4 ? nums[4] : 0)

        if let last = lastCPUSample {
            let dTotal = total - last.total
            let dIdle = idle - last.idle
            if dTotal > 0 {
                var snap = system
                snap.cpuPercent = max(0, min(1, (dTotal - dIdle) / dTotal))
                system = snap
            }
        }
        if cpuUnavailable { cpuUnavailable = false }
        lastCPUSample = (idle: idle, total: total)
    }

    private nonisolated static func parseCPUStatLine(_ text: String) -> [Double]? {
        guard let line = text.split(separator: "\n").first(where: {
            $0.hasPrefix("cpu ") || $0.hasPrefix("cpu\t")
        }) else { return nil }
        let nums = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
            .dropFirst()
            .compactMap { Double($0) }
        return nums.count >= 4 ? nums : nil
    }

    // MARK: 路由助手（routerpocket）

    private func fetchHelperStats(_ client: UbusClient) async -> HelperStats? {
        guard let raw = try? await client.call(RouterHelper.object, "stats", [:], reloginOnDenied: false),
              let dict = raw as? [String: Any] else { return nil }
        let cpuNums = dict.string("cpu").split(separator: " ").compactMap { Double($0) }
        let temps = (dict["temps"] as? [NSNumber])?.map { $0.doubleValue } ?? []
        guard cpuNums.count >= 4 || !temps.isEmpty else { return nil }
        return HelperStats(cpu: cpuNums, temps: temps)
    }

    /// 重新检测路由助手（安装/卸载后调用）。检测通过会顺带刷新 CPU 与温度。
    @discardableResult
    func detectHelper() async -> Bool {
        guard let client else { return false }
        guard let stats = await fetchHelperStats(client) else {
            helperStatus = .missing
            return false
        }
        helperStatus = .installed
        if stats.cpu.count >= 4 {
            cpuSource = .helper
            cpuUnavailable = false
            await refreshCPU()
        }
        await refreshTemperature()
        await refreshServices()
        return true
    }

    // MARK: 实时流量（/proc/net/dev 采样，失败时回退 luci-rpc）

    func refreshTraffic() async {
        guard let client else { return }
        guard let sample = await readTrafficCounters(client) else { return }
        let now = Date()
        if let last = lastTrafficSample {
            let dt = now.timeIntervalSince(last.at)
            if dt > 0.2 {
                var snap = system
                snap.rxBytes = sample.rx
                snap.txBytes = sample.tx
                snap.rxRate = Double(max(0, sample.rx - last.rx)) / dt
                snap.txRate = Double(max(0, sample.tx - last.tx)) / dt
                system = snap

                trafficHistory.append(snap.rxRate)
                historyTX.append(snap.txRate)
                if trafficHistory.count > 40 { trafficHistory.removeFirst(trafficHistory.count - 40) }
                if historyTX.count > 40 { historyTX.removeFirst(historyTX.count - 40) }
            }
        }
        lastTrafficSample = (sample.rx, sample.tx, now)
    }

    private func readTrafficCounters(_ client: UbusClient) async -> (rx: Int64, tx: Int64)? {
        // 优先 luci-rpc：root 会话有 ACL，不受 file.read 路径白名单限制
        if let raw = try? await client.call("luci-rpc", "getNetworkDevices", [:], reloginOnDenied: false),
           let map = raw as? [String: Any] {
            var rx: Int64 = 0
            var tx: Int64 = 0
            for (name, value) in map {
                guard Self.isPhysicalInterface(name), let info = value as? [String: Any] else { continue }
                let stats = info.dict("stats")
                rx += stats.int64("rx_bytes")
                tx += stats.int64("tx_bytes")
            }
            if rx > 0 || tx > 0 { return (rx, tx) }
        }
        // 回退：旧固件 / 宽松 ACL 环境直接读 /proc/net/dev
        if let text = await readSmallFile("/proc/net/dev", using: client) {
            if let counters = Self.parseNetDev(text) { return counters }
        }
        return nil
    }

    private nonisolated static func isPhysicalInterface(_ name: String) -> Bool {
        let skip = ["lo", "br-", "docker", "veth", "tun", "tap", "wg", "sit", "gre", "ifb", "teql", "bond", "rmnet"]
        if skip.contains(where: { name.hasPrefix($0) }) { return false }
        return name.hasPrefix("eth") || name.hasPrefix("en") || name.hasPrefix("wan") || name.hasPrefix("pppoe") || name.hasPrefix("wlan")
    }

    /// 解析 /proc/net/dev：优先取 WAN 口，避免网桥和成员口重复累加
    private nonisolated static func parseNetDev(_ text: String) -> (rx: Int64, tx: Int64)? {
        var candidates: [(name: String, rx: Int64, tx: Int64)] = []
        for line in text.split(separator: "\n") {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[line.startIndex..<colon].trimmingCharacters(in: .whitespaces)
            let fields = line[line.index(after: colon)...].split(separator: " ").map(String.init)
            guard fields.count >= 16, let rx = Int64(fields[0]), let tx = Int64(fields[8]) else { continue }
            candidates.append((name, rx, tx))
        }
        let preferred = ["pppoe-wan", "wan", "eth0", "eth1", "en0"]
        for p in preferred {
            if let hit = candidates.first(where: { $0.name == p }) {
                return (hit.rx, hit.tx)
            }
        }
        let skip = ["lo", "br-", "docker", "veth", "tun", "tap", "wg", "sit", "gre", "ifb", "teql", "bond", "rmnet"]
        var rxTotal: Int64 = 0
        var txTotal: Int64 = 0
        for c in candidates where !skip.contains(where: { c.name.hasPrefix($0) }) {
            rxTotal += c.rx
            txTotal += c.tx
        }
        return (rxTotal > 0 || txTotal > 0) ? (rxTotal, txTotal) : nil
    }

    // MARK: 温度（路由助手 stats 优先；旧固件回退 file.read sysfs / luci-rpc）

    func refreshTemperature() async {
        guard let client else { return }

        // 1. 路由助手返回的 thermal_zone / hwmon 读数
        if let stats = await fetchHelperStats(client) {
            if helperStatus != .installed {
                helperStatus = .installed
            }
            if cpuSource == .unavailable || cpuSource == .probing { cpuSource = .helper }
            if let celsius = Self.pickTemperature(stats.temps) {
                applyTemperature(celsius)
                return
            }
        }

        // 2. 旧固件：直接 file.read sysfs（22.03 默认会被 ACL 拒绝，逐路径失败后跳过）
        let paths = [
            "/sys/class/thermal/thermal_zone0/temp",
            "/sys/class/thermal/thermal_zone1/temp",
            "/sys/class/hwmon/hwmon0/temp1_input",
            "/sys/class/hwmon/hwmon1/temp1_input",
            "/sys/class/hwmon/hwmon2/temp1_input"
        ]
        for path in paths {
            guard let text = await readSmallFile(path, using: client),
                  let raw = Double(text.trimmingCharacters(in: .whitespacesAndNewlines)) else { continue }
            let celsius = raw > 200 ? raw / 1000.0 : raw
            guard celsius > 0, celsius < 150 else { continue }
            applyTemperature(celsius)
            return
        }

        // 3. 兜底：部分固件的 luci-rpc 扩展接口
        if let raw = try? await client.call("luci-rpc", "getTempInfo", [:], reloginOnDenied: false),
           let map = raw as? [String: Any] {
            for (_, value) in map {
                if let v = value as? NSNumber, v.doubleValue > 0, v.doubleValue < 150 {
                    applyTemperature(v.doubleValue)
                    return
                }
            }
        }

        // 都没读到：清掉旧值，界面显示“暂未读到温度传感器”
        if system.temperature != nil {
            applyTemperature(nil)
        }
    }

    private nonisolated static func pickTemperature(_ values: [Double]) -> Double? {
        for raw in values {
            let celsius = raw > 200 ? raw / 1000.0 : raw
            if celsius > 0, celsius < 150 { return celsius }
        }
        return nil
    }

    private func applyTemperature(_ celsius: Double?) {
        var snap = system
        snap.temperature = celsius
        system = snap
    }

    // MARK: 在线设备（luci-rpc 租约为主，旧固件回退 /tmp/dhcp.leases，getHostHints 补全）

    func refreshDevices() async {
        guard let client else { return }
        var result: [String: ClientDevice] = [:]

        // 1. 新版 luci-rpc 租约接口（22.03 已提供 getDHCPLeases，且 root 会话有 ACL）
        if let raw = try? await client.call("luci-rpc", "getDHCPLeases", [:], reloginOnDenied: false),
           let leases = raw as? [[String: Any]] {
            for lease in leases {
                let mac = lease.string("macaddr").lowercased()
                let ip = lease.string("ipaddr")
                guard !mac.isEmpty, !ip.isEmpty, mac != "00:00:00:00:00:00" else { continue }
                let host = lease.string("hostname")
                var device = ClientDevice(mac: mac, ip: ip, hostname: host == "*" ? "" : host, expires: nil)
                if let exp = lease["expires"] as? NSNumber, exp.doubleValue > 0 {
                    device.expires = Date(timeIntervalSince1970: exp.doubleValue)
                }
                result[mac] = device
            }
        }

        // 2. 旧固件 / 宽松 ACL 环境：直接读 /tmp/dhcp.leases
        if result.isEmpty, let text = await readSmallFile("/tmp/dhcp.leases", using: client) {
            for line in text.split(separator: "\n") {
                let parts = line.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
                guard parts.count >= 4, let expiry = Double(parts[0]) else { continue }
                let mac = parts[1].lowercased()
                guard mac != "00:00:00:00:00:00" else { continue }
                let host = parts[3] == "*" ? "" : parts[3]
                result[mac] = ClientDevice(mac: mac,
                                           ip: parts[2],
                                           hostname: host,
                                           expires: Date(timeIntervalSince1970: expiry))
            }
        }

        // 3. getHostHints 补全主机名 / 静态 IP
        if let raw = try? await client.call("luci-rpc", "getHostHints", [:], reloginOnDenied: false),
           let hints = raw as? [String: Any] {
            for (mac, value) in hints {
                guard let info = value as? [String: Any] else { continue }
                let key = mac.lowercased()
                let name = info.string("name")
                var ip = info.string("ip")
                if ip.isEmpty, let arr = info["ipaddrs"] as? [String], let first = arr.first {
                    ip = first
                }
                if var existing = result[key] {
                    if existing.hostname.isEmpty, !name.isEmpty { existing.hostname = name }
                    if existing.ip.isEmpty, !ip.isEmpty { existing.ip = ip }
                    result[key] = existing
                } else if !ip.isEmpty, key != "00:00:00:00:00:00" {
                    result[key] = ClientDevice(mac: key, ip: ip, hostname: name, expires: nil)
                }
            }
        }

        devices = result.values.sorted { lhs, rhs in
            let a = lhs.ip.split(separator: ".").compactMap { Int($0) }
            let b = rhs.ip.split(separator: ".").compactMap { Int($0) }
            if a.count == 4, b.count == 4, a != b {
                return a.lexicographicallyPrecedes(b)
            }
            return lhs.displayName.localizedCaseInsensitiveCompare(rhs.displayName) == .orderedAscending
        }
    }

    // MARK: 服务（路由助手 services 优先 / rc list 回退 / rc init 控制）

    /// 读取服务列表。
    /// 原生 `rc.list` 在 OpenWrt 里会为 /etc/init.d 下每个脚本依次 fork 一次 `running`
    /// （rpcd rc.c），iStoreOS 动辄上百个服务，常超过 8 秒导致客户端超时，页面于是空白。
    /// 因此优先走路由助手 `services`（一次扫描 /etc/init.d、/etc/rc.d 与 procd 服务表，几十毫秒），
    /// 助手未安装或版本较旧时再回退 `rc.list`（放宽到 25 秒），并把失败原因显示在页面上。
    func refreshServices() async {
        guard let client else { return }
        if isLoadingServices { return }
        isLoadingServices = true
        defer { isLoadingServices = false }

        // 1) 路由助手：一次完成，不逐个启动脚本
        if let raw = try? await client.call(RouterHelper.object, "services", [:], reloginOnDenied: false),
           let list = Self.parseServices(raw), !list.isEmpty {
            services = list
            servicesError = nil
            helperStatus = .installed
            return
        }

        // 2) 回退 rpcd 原生 rc.list
        do {
            let raw = try await client.call("rc", "list", [:], timeout: 25)
            guard let list = Self.parseServices(raw), !list.isEmpty else {
                servicesError = "路由器返回了无法识别的服务数据（rc.list 结果为空）"
                return
            }
            services = list
            servicesError = nil
        } catch let error as UbusError where error.code == 3 || error.code == 4 {
            servicesError = "当前固件没有 rc.list 接口，请在「设置 → 路由助手」安装助手后重试"
        } catch {
            let reason = friendly(error)
            if helperStatus == .installed {
                servicesError = "\(reason)。助手可能是旧版本，请到「设置 → 路由助手」重新复制并执行安装命令"
            } else {
                servicesError = "\(reason)。安装路由助手后可立即读取服务列表（设置 → 路由助手）"
            }
        }
    }

    private nonisolated static func parseServices(_ raw: Any) -> [RouterService]? {
        guard let dict = raw as? [String: Any] else { return nil }
        let map: [String: Any]
        if let inner = dict["services"] as? [String: Any] {
            map = inner
        } else {
            map = dict
        }
        return map.compactMap { name, value -> RouterService? in
            guard let info = value as? [String: Any] else { return nil }
            let running = (info["running"] as? Bool) ?? ((info["running"] as? NSNumber)?.boolValue ?? false)
            let enabled = (info["enabled"] as? Bool) ?? ((info["enabled"] as? NSNumber)?.boolValue ?? false)
            return RouterService(name: name, running: running, enabled: enabled)
        }
        .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    func performServiceAction(_ action: String, on service: RouterService) async {
        guard let client else { return }
        busyService = service.name
        defer { busyService = nil }
        do {
            // 重启防火墙 / 代理这类服务可能要几秒，放宽超时避免误报失败
            _ = try await client.call("rc", "init", ["name": service.name, "action": action], timeout: 30)
            await refreshServices()
        } catch {
            lastError = friendly(error)
        }
    }

    // MARK: 快捷操作

    func rebootRouter() async -> Bool {
        guard let client else { return false }
        do {
            _ = try await client.call("system", "reboot")
            return true
        } catch {
            do {
                // `/sbin/reboot` 在 22.03 的 ACL 白名单里，即使没装路由助手也能执行
                _ = try await client.call("file", "exec", ["command": "/sbin/reboot", "params": []],
                                          reloginOnDenied: false)
                return true
            } catch {
                lastError = friendly(error)
                return false
            }
        }
    }

    /// 释放页缓存 / dentries / inodes，返回给界面显示的提示文案。
    @discardableResult
    func dropCaches() async -> String {
        guard let client else { return "尚未连接路由器" }

        // 1. 优先路由助手（routerpocket.drop_caches）：不依赖 file.exec 白名单
        do {
            let raw = try await client.call(RouterHelper.object, "drop_caches", [:], reloginOnDenied: false)
            if let dict = raw as? [String: Any], let reason = dict["error"] as? String, !reason.isEmpty {
                return "释放缓存失败：\(reason)"
            }
            helperStatus = .installed
            await refreshSystem()
            return "已释放缓存并刷新内存数据"
        } catch let error as UbusError where error.code == 3 || error.code == 4 {
            // 助手未安装：继续尝试旧通道
            helperStatus = .missing
        } catch {
            return "释放缓存失败：\(friendly(error))"
        }

        // 2. 旧通道 file.exec：仅部分固件（旧版 rpcd / 放宽过 ACL）允许
        do {
            _ = try await client.call("file", "exec",
                                      ["command": "/bin/sh",
                                       "params": ["-c", "sync; echo 3 > /proc/sys/vm/drop_caches"]],
                                      reloginOnDenied: false)
            await refreshSystem()
            return "已释放缓存并刷新内存数据"
        } catch let error as UbusError where error.code == 6 {
            return "当前固件禁止直接执行命令（rpcd 白名单）。请到「设置 → 路由助手」复制命令安装一次"
        } catch {
            return "释放缓存失败：\(friendly(error))"
        }
    }

    // MARK: 文件读写（file 对象 + 路由助手 read 回退）

    func listDirectory(_ path: String) async throws -> [RouterFile] {
        guard let client else { throw UbusError(code: 6, message: "尚未登录") }
        let raw = try await client.call("file", "list", ["path": path])
        let entries: [[String: Any]]
        if let arr = raw as? [[String: Any]] {
            entries = arr
        } else if let dict = raw as? [String: Any], let arr = dict["entries"] as? [[String: Any]] {
            entries = arr
        } else {
            entries = []
        }
        return entries.compactMap { e in
            let name = e.string("name")
            guard !name.isEmpty, name != ".", name != ".." else { return nil }
            let isDir = e.string("type") == "directory"
            let full = path == "/" ? "/\(name)" : "\(path)/\(name)"
            return RouterFile(name: name, path: full, isDirectory: isDir, size: e.int64("size"))
        }
        .sorted { lhs, rhs in
            if lhs.isDirectory != rhs.isDirectory { return lhs.isDirectory }
            return lhs.name.lowercased() < rhs.name.lowercased()
        }
    }

    func readFile(_ path: String) async throws -> String {
        guard let client else { throw UbusError(code: 6, message: "尚未登录") }

        // 1. 旧通道 file.read（旧固件或放宽过 ACL 时可用）
        do {
            let raw = try await client.call("file", "read", ["path": path], reloginOnDenied: false)
            if let dict = raw as? [String: Any], let data = dict["data"] as? String {
                return data
            }
        } catch let error as UbusError where error.code == 4 || error.code == 5 {
            throw UbusError(code: error.code, message: "文件不存在或无法读取")
        } catch {
            // 错误 6：被路径 ACL 拒绝，交给路由助手再试
        }

        // 2. 路由助手 read
        do {
            return try await helperRead(path, using: client)
        } catch let error as UbusError where error.code == 3 || error.code == 4 {
            throw UbusError(code: 6, message: "当前固件限制通过 ubus 直接读取文件。请到「设置 → 路由助手」复制命令安装一次")
        }
    }

    private func helperRead(_ path: String, using client: UbusClient) async throws -> String {
        let raw = try await client.call(RouterHelper.object, "read", ["path": path], reloginOnDenied: false)
        guard let dict = raw as? [String: Any] else {
            throw UbusError(code: -3, message: "助手返回格式异常")
        }
        if let data = dict["data"] as? String { return data }
        let reason = dict.string("error")
        switch reason {
        case "not a regular file":
            throw UbusError(code: 5, message: "只能读取普通文本文件")
        case "invalid path":
            throw UbusError(code: 2, message: "路径无效")
        default:
            throw UbusError(code: 5, message: reason.isEmpty ? "无法读取该文件（可能是二进制文件）" : "无法读取该文件（\(reason)）")
        }
    }

    private func readSmallFile(_ path: String, using client: UbusClient) async -> String? {
        guard let raw = try? await client.call("file", "read", ["path": path], reloginOnDenied: false),
              let dict = raw as? [String: Any] else { return nil }
        return dict["data"] as? String
    }

    // MARK: 生物识别

    func unlockWithBiometrics() async {
        guard useBiometricLock, locked else { return }
        let ctx = LAContext()
        var nsError: NSError?
        guard ctx.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &nsError) else {
            locked = false
            return
        }
        do {
            let ok = try await ctx.evaluatePolicy(.deviceOwnerAuthenticationWithBiometrics,
                                                  localizedReason: "解锁路由器控制台")
            if ok { locked = false }
        } catch {
            // 用户取消或失败：保持锁定
        }
    }
}
