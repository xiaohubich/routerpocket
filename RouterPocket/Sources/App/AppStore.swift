import Foundation
import SwiftUI
import LocalAuthentication
import WidgetKit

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
    /// 路由助手是否支持文件管理（fs_* 方法）；旧版助手只支持 stats / read / services
    @Published var fileHelperReady = false
    /// CPU 使用率不可用：固件禁止读 /proc/stat 且未安装路由助手
    @Published var cpuUnavailable = false

    /// 上传分块大小（原始字节）。16 进制编码后 48 KB，加上 JSON 外壳仍低于
    /// uhttpd / ubus 的 64 KB 单次请求限制。
    static let fileChunkSize = 24576
    /// 下载分块大小（原始字节）。读取请求体很小，不受 64 KB 请求限制；响应受 ubus 1 MB 消息上限约束，
    /// 256 KB → 512 KB 十六进制，安全落在 1 MB 内（助手脚本 fs_read 自身上限 384 KB）。
    static let readChunkSize = 256 * 1024
    /// 同时进行的读取请求数：rpcd 脚本调用是异步执行的，多路并行能明显缩短大文件总耗时
    static let maxReadConcurrency = 4
    /// 单个文件在 App 内上传 / 下载 / 分享的大小上限
    static let maxTransferBytes: Int64 = 64 * 1024 * 1024

    /// 路由助手 fs_read 单次最多返回的字节数（由 fs_list 的 max_read 字段告知）。
    /// 旧版助手没有该字段，按 64 KB 处理；新助手为 384 KB。
    private var fileReadChunkLimit = 65536
    /// 上次请求桌面小组件刷新时间线的时间（节流，避免透支 WidgetKit 刷新预算）
    private var lastWidgetReload = Date.distantPast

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
            fileHelperReady = false
            fileReadChunkLimit = 65536
            cpuSource = .probing
            cpuUnavailable = false
            services = []
            servicesError = nil
            isLoadingServices = false
            isLoggedIn = true
            lastError = nil
            // 连接成功立刻发布一次小组件快照并强制刷新时间线（直连模式的小组件也会借此重新取数）
            lastWidgetReload = .distantPast
            publishWidgetSnapshot()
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
        fileHelperReady = false
        fileReadChunkLimit = 65536
        cpuSource = .probing
        cpuUnavailable = false
        clearWidgetSnapshot()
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
        guard let raw = try? await client.call(RouterHelper.object, "stats", [:], reloginOnDenied: true),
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
        fileHelperReady = ((try? await fetchMounts()) != nil)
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
        publishWidgetSnapshot()
    }

    // MARK: 桌面小组件快照（App Group 共享 UserDefaults；没权限时静默跳过）

    /// 生成小组件「直连模式」配置码：`RP1.` + base64url(JSON)。
    /// 免费 Apple ID 自签会剥离 App Group 权限，主 App 与小组件无法共享数据；
    /// 在小组件「编辑小组件」里粘贴此码后，小组件进程会自己登录路由器读取网速。
    func widgetConfigCode() -> String? {
        guard let profile = activeProfile else { return nil }
        var payload: [String: Any] = [
            "v": 1,
            "name": profile.name,
            "host": profile.host,
            "tls": profile.useTLS,
            "selfSigned": profile.allowSelfSigned,
            "user": profile.username,
            "pass": password(for: profile)
        ]
        if let port = profile.port { payload["port"] = port }
        guard let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]) else { return nil }
        let b64 = data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        return "RP1." + b64
    }

    /// 把最新上下行速率与 24 点曲线写入共享存储，供「实时网速」小组件读取。
    /// App 在前台每 3 秒采样一次，但 WidgetKit 刷新按 8 秒节流。
    private func publishWidgetSnapshot() {
        let snapshot = WidgetShared.Snapshot(connected: isLoggedIn,
                                             hostname: system.hostname,
                                             routerName: activeProfile?.name ?? "",
                                             downRate: system.rxRate,
                                             upRate: system.txRate,
                                             downHistory: Array(trafficHistory.suffix(24)),
                                             upHistory: Array(historyTX.suffix(24)),
                                             updatedAt: Date())
        WidgetShared.save(snapshot)
        let now = Date()
        if now.timeIntervalSince(lastWidgetReload) >= 8 {
            lastWidgetReload = now
            WidgetCenter.shared.reloadTimelines(ofKind: WidgetShared.kind)
        }
    }

    private func clearWidgetSnapshot() {
        WidgetShared.save(WidgetShared.Snapshot(connected: false,
                                                hostname: "",
                                                routerName: "",
                                                downRate: 0,
                                                upRate: 0,
                                                downHistory: [],
                                                upHistory: [],
                                                updatedAt: Date()))
        lastWidgetReload = Date.distantPast
        WidgetCenter.shared.reloadTimelines(ofKind: WidgetShared.kind)
    }

    private func readTrafficCounters(_ client: UbusClient) async -> (rx: Int64, tx: Int64)? {
        // 优先 luci-rpc：root 会话有 ACL，不受 file.read 路径白名单限制
        if let raw = try? await client.call("luci-rpc", "getNetworkDevices", [:], reloginOnDenied: true),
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
        if let raw = try? await client.call("luci-rpc", "getTempInfo", [:], reloginOnDenied: true),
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
        if let raw = try? await client.call("luci-rpc", "getDHCPLeases", [:], reloginOnDenied: true),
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
        if let raw = try? await client.call("luci-rpc", "getHostHints", [:], reloginOnDenied: true),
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
        if let raw = try? await client.call(RouterHelper.object, "services", [:], reloginOnDenied: true),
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
            let raw = try await client.call(RouterHelper.object, "drop_caches", [:], reloginOnDenied: true)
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

    // MARK: 文件管理（路由助手 fs_*：目录列表 / 分块读写 / 新建 / 重命名 / 删除 / 挂载点）

    /// 调用路由助手并统一处理 JSON 错误字段。
    /// 助手未安装或版本过旧（没有该方法）时抛出可读提示，并把 fileHelperReady 置为 false。
    private func helperCall(_ method: String, _ params: [String: Any] = [:],
                            timeout: TimeInterval = 15) async throws -> [String: Any] {
        guard let client else { throw UbusError(code: 6, message: "尚未登录") }
        do {
            let raw = try await client.call(RouterHelper.object, method, params, reloginOnDenied: true, timeout: timeout)
            guard let dict = raw as? [String: Any] else {
                throw UbusError(code: -3, message: "路由助手返回格式异常")
            }
            if let reason = dict["error"] as? String, !reason.isEmpty {
                throw UbusError(code: -10, message: Self.helperErrorText(reason))
            }
            helperStatus = .installed
            if method.hasPrefix("fs_") { fileHelperReady = true }
            return dict
        } catch let error as UbusError where error.code == 3 || error.code == 4 {
            if method.hasPrefix("fs_") { fileHelperReady = false }
            throw UbusError(code: error.code, message: "此功能需要新版路由助手：请到「设置 → 路由助手」复制安装命令，在路由器上执行一次后重试")
        } catch {
            throw error
        }
    }

    private nonisolated static func helperErrorText(_ code: String) -> String {
        switch code {
        case "invalid path": return "路径无效"
        case "not found": return "文件或文件夹不存在"
        case "not a directory": return "这不是文件夹"
        case "is a directory": return "这是一个文件夹，不能当作文件读写"
        case "not a regular file": return "只能读取普通文件"
        case "already exists": return "同名文件或文件夹已存在"
        case "protected": return "为安全起见，不能删除或重命名系统根目录下的目录"
        case "mount point": return "不能删除或重命名挂载点"
        case "parent not found": return "目标文件夹不存在"
        case "upload not started": return "上传中断，请重试"
        case "hexdump missing": return "路由器缺少 hexdump 工具，无法传输文件内容"
        case "mkdir failed": return "新建文件夹失败：权限不足，或磁盘只读 / 已满"
        case "rename failed": return "重命名失败：目标位置不可写，或磁盘已满"
        case "delete failed": return "删除失败：没有权限，或文件正被占用"
        case "write failed": return "写入失败：权限不足，或磁盘只读 / 已满"
        default: return "操作失败（\(code)）"
        }
    }

    // MARK: 字节 / 十六进制转换

    nonisolated static func hexString(_ string: String) -> String {
        hexString(Data(string.utf8))
    }

    nonisolated static func hexString(_ data: Data) -> String {
        let digits = Array("0123456789abcdef".utf8)
        var out: [UInt8] = []
        out.reserveCapacity(data.count * 2)
        for byte in data {
            out.append(digits[Int(byte >> 4)])
            out.append(digits[Int(byte & 0x0F)])
        }
        return String(decoding: out, as: UTF8.self)
    }

    nonisolated static func data(fromHex hex: String) -> Data? {
        let bytes = Array(hex.utf8)
        guard bytes.count % 2 == 0 else { return nil }
        func value(_ c: UInt8) -> UInt8? {
            switch c {
            case 48...57: return c - 48          // 0-9
            case 65...70: return c - 55          // A-F
            case 97...102: return c - 87         // a-f
            default: return nil
            }
        }
        var out = Data()
        out.reserveCapacity(bytes.count / 2)
        var i = 0
        while i < bytes.count {
            guard let hi = value(bytes[i]), let lo = value(bytes[i + 1]) else { return nil }
            out.append((hi << 4) | lo)
            i += 2
        }
        return out
    }

    // MARK: 存储挂载点与目录浏览

    func fetchMounts() async throws -> [RemoteMount] {
        let dict = try await helperCall("fs_mounts", [:], timeout: 15)
        let arr = dict["mounts"] as? [[String: Any]] ?? []
        return arr.compactMap { m -> RemoteMount? in
            let mount = m.string("mount")
            guard mount.hasPrefix("/") else { return nil }
            return RemoteMount(fs: m.string("fs"), mount: mount,
                               total: m.int64("total"), used: m.int64("used"), avail: m.int64("avail"))
        }
        .sorted { lhs, rhs in
            if lhs.mount == "/" { return true }
            if rhs.mount == "/" { return false }
            return lhs.mount.localizedStandardCompare(rhs.mount) == .orderedAscending
        }
    }

    func listRemoteDirectory(_ path: String) async throws -> [RemoteEntry] {
        let dict = try await helperCall("fs_list", ["path_hex": Self.hexString(path)], timeout: 25)
        let limit = dict.int64("max_read")
        if limit > 0 {
            // 助手声明的单次读取上限：新助手 384 KB，旧助手没有该字段（保持 64 KB）
            fileReadChunkLimit = Int(min(limit, Int64(Self.readChunkSize)))
        }
        let arr = dict["entries"] as? [[String: Any]] ?? []
        return arr.compactMap { e -> RemoteEntry? in
            let name = e.string("name")
            guard !name.isEmpty, name != ".", name != ".." else { return nil }
            let kind = RemoteEntryKind(rawValue: e.string("type")) ?? .other
            let full = path == "/" ? "/" + name : path + "/" + name
            let ts = e.double("mtime")
            let target = e.string("target")
            return RemoteEntry(name: name,
                               path: full,
                               kind: kind,
                               size: e.int64("size"),
                               mtime: ts > 0 ? Date(timeIntervalSince1970: ts) : nil,
                               linkTarget: target.isEmpty ? nil : target)
        }
    }

    // MARK: 分块读写

    /// 按偏移读取一块文件内容（原始字节）
    func readRemoteChunk(path: String, offset: Int, length: Int) async throws -> Data {
        let dict = try await helperCall("fs_read",
                                        ["path_hex": Self.hexString(path), "offset": offset, "length": length],
                                        timeout: 30)
        guard let hex = dict["hex"] as? String else { return Data() }
        guard let data = Self.data(fromHex: hex) else {
            throw UbusError(code: -5, message: "文件数据校验失败，请重试")
        }
        return data
    }

    /// 读取文件的前 `length` 字节（用于文本预览 / 大文件截断读取）。
    /// - Parameter totalBytes: 文件实际大小（来自目录列表）。已知大小时按块并发读取；
    ///   未知或为 0 时顺序读取直到到达文件末尾。
    func readRemotePrefix(path: String, length: Int, totalBytes: Int64? = nil,
                          progress: ((Double) -> Void)? = nil) async throws -> Data {
        guard length > 0 else { return Data() }
        let chunk = min(Self.readChunkSize, max(4096, fileReadChunkLimit))
        if let totalBytes, totalBytes > 0 {
            let target = Int(min(Int64(length), totalBytes))
            return try await readKnownRange(path: path, total: target, chunk: chunk, progress: progress)
        }
        // 大小未知：顺序读取直到读满 length 或到达文件末尾（返回空块）
        var result = Data()
        result.reserveCapacity(min(length, 8 * 1024 * 1024))
        var offset = 0
        while offset < length {
            try Task.checkCancellation()
            let want = min(chunk, length - offset)
            let part = try await readRemoteChunk(path: path, offset: offset, length: want)
            if part.isEmpty { break }
            result.append(part)
            offset += part.count
            if let progress, length > 0 { progress(min(1, Double(offset) / Double(length))) }
        }
        return result
    }

    /// 已知文件大小时按固定块并发读取（最多同时 4 个请求），结束后按偏移拼回原顺序。
    /// 每块不超过助手声明的 fs_read 上限（新助手 384 KB，旧助手 64 KB），
    /// 因此旧版助手也能正确读取，只是往返次数更多。
    private func readKnownRange(path: String, total: Int, chunk: Int,
                                progress: ((Double) -> Void)?) async throws -> Data {
        guard total > 0 else { return Data() }
        let count = (total + chunk - 1) / chunk
        var pieces = [Data?](repeating: nil, count: count)
        var received = 0
        let maxInFlight = min(Self.maxReadConcurrency, count)
        try await withThrowingTaskGroup(of: (Int, Data).self) { group in
            var next = 0
            while next < maxInFlight {
                let index = next
                let offset = index * chunk
                let want = min(chunk, total - offset)
                group.addTask {
                    let data = try await self.readRemoteChunk(path: path, offset: offset, length: want)
                    return (index, data)
                }
                next += 1
            }
            while let finished = try await group.next() {
                let (index, part) = finished
                pieces[index] = part
                received += part.count
                if let progress { progress(min(1, Double(received) / Double(total))) }
                if next < count {
                    try Task.checkCancellation()
                    let index2 = next
                    let offset = index2 * chunk
                    let want = min(chunk, total - offset)
                    group.addTask {
                        let data = try await self.readRemoteChunk(path: path, offset: offset, length: want)
                        return (index2, data)
                    }
                    next += 1
                }
            }
        }
        var result = Data()
        result.reserveCapacity(received)
        for piece in pieces {
            if let piece { result.append(piece) }
        }
        return result
    }

    /// 读取完整文件（受 maxTransferBytes 限制，用于图片预览与分享到本机）
    func downloadRemoteFile(path: String, size: Int64,
                            progress: ((Double) -> Void)? = nil) async throws -> Data {
        if size > Self.maxTransferBytes {
            throw UbusError(code: -11, message: "文件大小 \(Fmt.bytes(size)) 超过 \(Fmt.bytes(Self.maxTransferBytes))，App 内暂不传输，请用 SMB / 网页下载")
        }
        if size <= 0 {
            return try await readRemotePrefix(path: path, length: Int(Self.maxTransferBytes), progress: progress)
        }
        return try await readRemotePrefix(path: path, length: Int(size), totalBytes: size, progress: progress)
    }

    /// 分块写入文件：先写入 `<path>.rp-upload`，全部完成后原子替换目标文件。
    func writeRemoteFile(path: String, data: Data, progress: ((Double) -> Void)? = nil) async throws {
        if Int64(data.count) > Self.maxTransferBytes {
            throw UbusError(code: -11, message: "单个文件不能超过 \(Fmt.bytes(Self.maxTransferBytes))")
        }
        let pathHex = Self.hexString(path)
        do {
            if data.isEmpty {
                _ = try await helperCall("fs_write", ["path_hex": pathHex, "mode": "start", "data": ""], timeout: 15)
            } else {
                var offset = 0
                while offset < data.count {
                    try Task.checkCancellation()
                    let end = min(offset + Self.fileChunkSize, data.count)
                    let part = data.subdata(in: offset..<end)
                    _ = try await helperCall("fs_write",
                                             ["path_hex": pathHex,
                                              "mode": offset == 0 ? "start" : "append",
                                              "data": Self.hexString(part)],
                                             timeout: 15)
                    offset = end
                    if let progress { progress(Double(offset) / Double(data.count)) }
                }
            }
            _ = try await helperCall("fs_write", ["path_hex": pathHex, "mode": "finish"], timeout: 20)
            if let progress { progress(1) }
        } catch {
            // 失败或取消：尽量清掉路由器上的临时文件
            _ = try? await helperCall("fs_write", ["path_hex": pathHex, "mode": "abort"], timeout: 8)
            throw error
        }
    }

    // MARK: 流量明细（路由助手 traffic_detail）

    func fetchTrafficDetail() async throws -> TrafficDetailSample {
        let dict = try await helperCall("traffic_detail", [:], timeout: 15)
        var interfaces: [TrafficInterfaceSample] = []
        for item in dict["interfaces"] as? [[String: Any]] ?? [] {
            let name = item.string("name")
            guard !name.isEmpty else { continue }
            let state = item.string("up")
            let speed = item.int64("speed")
            let wireless = (item["wireless"] as? NSNumber)?.boolValue ?? (item["wireless"] as? Bool) ?? false
            interfaces.append(TrafficInterfaceSample(name: name,
                                                     rx: item.int64("rx"),
                                                     tx: item.int64("tx"),
                                                     rxPackets: item.int64("rx_packets"),
                                                     txPackets: item.int64("tx_packets"),
                                                     up: state == "up" || state == "unknown",
                                                     wireless: wireless,
                                                     speed: Int(max(0, min(speed, 1_000_000)))))
        }
        let ct = dict.dict("conntrack")
        let available = (ct["available"] as? NSNumber)?.boolValue ?? (ct["available"] as? Bool) ?? false
        let acct = (ct["acct"] as? NSNumber)?.boolValue ?? (ct["acct"] as? Bool) ?? false
        var connections: [TrafficConnectionSample] = []
        for c in ct["entries"] as? [[String: Any]] ?? [] {
            connections.append(TrafficConnectionSample(proto: c.string("proto"),
                                                       src: c.string("src"),
                                                       dst: c.string("dst"),
                                                       sport: Int(c.int64("sport")),
                                                       dport: Int(c.int64("dport")),
                                                       state: c.string("state"),
                                                       packets: c.int64("packets"),
                                                       bytes: c.int64("bytes"),
                                                       rpackets: c.int64("rpackets"),
                                                       rbytes: c.int64("rbytes")))
        }
        var arp: [String: String] = [:]
        for a in dict["arp"] as? [[String: Any]] ?? [] {
            let ip = a.string("ip")
            let mac = a.string("mac")
            if !ip.isEmpty, !mac.isEmpty { arp[ip] = mac.lowercased() }
        }
        let ts = dict.double("time")
        return TrafficDetailSample(time: ts > 0 ? Date(timeIntervalSince1970: ts) : Date(),
                                   interfaces: interfaces,
                                   conntrackAvailable: available,
                                   acct: acct,
                                   count: Int(ct.int64("count")),
                                   max: Int(ct.int64("max")),
                                   connections: connections,
                                   arp: arp)
    }

    // MARK: 新建 / 重命名 / 删除

    func createRemoteDirectory(_ path: String) async throws {
        _ = try await helperCall("fs_mkdir", ["path_hex": Self.hexString(path)], timeout: 15)
    }

    func renameRemotePath(from: String, to: String) async throws {
        _ = try await helperCall("fs_rename",
                                 ["from_hex": Self.hexString(from), "to_hex": Self.hexString(to)],
                                 timeout: 45)
    }

    func deleteRemotePath(_ path: String) async throws {
        // 目录可能包含大量文件，递归删除放宽超时
        _ = try await helperCall("fs_delete", ["path_hex": Self.hexString(path)], timeout: 120)
    }

    // MARK: 旧通道（固件允许 file.read 时用于读取 /proc 等）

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
