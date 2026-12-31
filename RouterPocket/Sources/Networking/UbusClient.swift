import Foundation

struct UbusError: LocalizedError {
    let code: Int
    let message: String
    var errorDescription: String? { message }
}

/// HTTPS 自签证书放行（仅当用户显式打开 allowSelfSigned 时生效）
final class TLSDelegate: NSObject, URLSessionDelegate {
    private let allowSelfSigned: Bool

    init(allowSelfSigned: Bool) {
        self.allowSelfSigned = allowSelfSigned
    }

    func urlSession(_ session: URLSession,
                    didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        guard allowSelfSigned,
              challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = challenge.protectionSpace.serverTrust else {
            completionHandler(.performDefaultHandling, nil)
            return
        }
        completionHandler(.useCredential, URLCredential(trust: trust))
    }
}

/// OpenWrt rpcd 的 /ubus JSON-RPC 客户端。
/// 所有调用都形如：POST /ubus  {"jsonrpc":"2.0","id":1,"method":"call","params":[sid, object, method, args]}
actor UbusClient {
    private let baseURL: URL
    private let session: URLSession
    private let tlsDelegate: TLSDelegate
    private var sid: String?
    private var username: String?
    private var password: String?
    private var nextID = 1
    private var loginTimeout: TimeInterval = 8

    init(baseURL: URL, allowSelfSigned: Bool = false) {
        self.baseURL = baseURL
        let delegate = TLSDelegate(allowSelfSigned: allowSelfSigned)
        self.tlsDelegate = delegate

        let cfg = URLSessionConfiguration.ephemeral
        // 会话层超时放宽到 30 秒，具体请求的超时由 rpc(..., timeout:) 精确控制（默认 8 秒）
        cfg.timeoutIntervalForRequest = 30
        cfg.timeoutIntervalForResource = 45
        cfg.waitsForConnectivity = false
        cfg.httpAdditionalHeaders = ["Accept": "application/json"]
        self.session = URLSession(configuration: cfg, delegate: delegate, delegateQueue: nil)
    }

    /// 供任务组跨并发域传递任意 JSON 结果
    private struct UncheckedBox: @unchecked Sendable {
        let value: Any
    }

    private var ubusURL: URL {
        baseURL.appendingPathComponent("ubus")
    }

    // MARK: 登录 / 登出

    /// - Parameter timeout: 登录请求的超时秒数。小组件扩展时间预算有限，可传更短的值。
    func login(username: String, password: String, timeout: TimeInterval = 8) async throws {
        self.username = username
        self.password = password
        self.loginTimeout = max(0.5, timeout)
        do {
            try await performLogin()
        } catch {
            self.username = nil
            self.password = nil
            throw error
        }
    }

    /// 用内存中保留的凭据重新建立会话（App 退到后台超过 5 分钟或 rpcd 重启后，
    /// 旧会话会失效，表现为所有需要 ACL 的调用返回 ubus 错误 6）。
    private func performLogin() async throws {
        guard let username, let password else {
            throw UbusError(code: 6, message: "尚未登录")
        }
        do {
            let data = try await rpc(sid: "00000000000000000000000000000000",
                                     object: "session",
                                     method: "login",
                                     params: ["username": username, "password": password],
                                     timeout: loginTimeout)
            guard let dict = data as? [String: Any],
                  let session = dict["ubus_rpc_session"] as? String,
                  !session.isEmpty else {
                throw UbusError(code: 6, message: "登录失败：用户名或密码错误")
            }
            sid = session
        } catch let error as UbusError where error.code == 6 {
            throw UbusError(code: 6, message: "登录失败：用户名或密码错误")
        }
    }

    func logout() async {
        guard let sid else { return }
        _ = try? await rpc(sid: sid, object: "session", method: "destroy", params: ["ubus_rpc_session": sid])
        self.sid = nil
        self.username = nil
        self.password = nil
    }

    // MARK: 业务调用

    /// 调用 ubus 对象方法。
    /// - Parameter reloginOnDenied: 遇到“会话失效 / 权限不足”时，是否先静默重登再重试一次。
    ///   会话 5 分钟空闲后会过期：rpcd 返回 ubus 错误 6，而 uhttpd 在调用对象之前先校验会话，
    ///   过期后直接返回 JSON-RPC 错误 -32002 “Access denied”。两种情况都可靠重登恢复。
    ///   已知可能被固件 ACL 合法拒绝的调用（`file` 插件）应传 false，避免无谓重登。
    /// - Parameter timeout: 本次调用的超时秒数。默认 8 秒；`rc.list` 这类逐个 fork 脚本的慢接口可单独放宽。
    func call(_ object: String, _ method: String, _ params: [String: Any] = [:],
              reloginOnDenied: Bool = true, timeout: TimeInterval = 8) async throws -> Any {
        guard let current = sid else {
            throw UbusError(code: 6, message: "尚未登录")
        }
        do {
            return try await rpc(sid: current, object: object, method: method, params: params, timeout: timeout)
        } catch let error as UbusError where Self.isSessionOrAuthDenied(error) && reloginOnDenied && password != nil {
            try await performLogin()
            guard let renewed = sid else { throw error }
            return try await rpc(sid: renewed, object: object, method: method, params: params, timeout: timeout)
        }
    }

    /// 会话失效或权限不足：ubus 错误 6（rpcd 层）与 JSON-RPC -32002（uhttpd 层 Access denied）
    private static func isSessionOrAuthDenied(_ error: UbusError) -> Bool {
        error.code == 6 || error.code == -32002
    }

    // MARK: 底层 JSON-RPC

    /// 带超时的 RPC：请求本身放到子任务里，超时任务先返回则取消请求并抛出错误 7。
    private func rpc(sid: String, object: String, method: String, params: [String: Any],
                     timeout: TimeInterval = 8) async throws -> Any {
        try await withThrowingTaskGroup(of: UncheckedBox.self) { group in
            group.addTask {
                let value = try await self.performRPC(sid: sid, object: object, method: method, params: params)
                return UncheckedBox(value: value)
            }
            let seconds = max(0.5, timeout)
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                throw UbusError(code: 7, message: "请求超时（\(Int(seconds)) 秒）")
            }
            defer { group.cancelAll() }
            guard let first = try await group.next() else {
                throw UbusError(code: 7, message: "请求超时")
            }
            return first.value
        }
    }

    private func performRPC(sid: String, object: String, method: String, params: [String: Any]) async throws -> Any {
        let id = nextID
        nextID += 1
        let body: [String: Any] = [
            "jsonrpc": "2.0",
            "id": id,
            "method": "call",
            "params": [sid, object, method, params]
        ]

        var request = URLRequest(url: ubusURL)
        request.httpMethod = "POST"
        request.timeoutInterval = 30
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (respData, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw UbusError(code: -1, message: "无效的服务器响应")
        }
        guard (200..<300).contains(http.statusCode) else {
            throw UbusError(code: http.statusCode, message: "HTTP \(http.statusCode)：请确认设备已启用 rpcd 的 /ubus 接口")
        }
        guard let json = try JSONSerialization.jsonObject(with: respData) as? [String: Any] else {
            throw UbusError(code: -2, message: "响应不是合法 JSON（是否连到了 LuCI 网页而非 /ubus？）")
        }
        if let err = json["error"] as? [String: Any] {
            let msg = err["message"] as? String ?? "JSON-RPC 错误"
            let code = (err["code"] as? NSNumber)?.intValue ?? -3
            throw UbusError(code: code, message: msg)
        }
        guard let result = json["result"] as? [Any], let first = result.first else {
            throw UbusError(code: -4, message: "响应缺少 result 字段")
        }
        let code = (first as? NSNumber)?.intValue ?? -5
        if code != 0 {
            let detail = result.count > 1 ? Self.describeDetail(result[1]) : ""
            throw UbusError(code: code, message: Self.describe(code: code) + detail)
        }
        return result.count > 1 ? result[1] : [:]
    }

    private static func describeDetail(_ value: Any) -> String {
        if let s = value as? String, !s.isEmpty { return "（\(s)）" }
        return ""
    }

    private static func describe(code: Int) -> String {
        switch code {
        case 1: return "无效命令"
        case 2: return "参数无效"
        case 3: return "方法不存在"
        case 4: return "对象不存在"
        case 5: return "无数据"
        case 6: return "权限不足或认证失败"
        case 7: return "请求超时"
        case 8: return "设备不支持"
        case 9: return "未知错误"
        case 10: return "连接失败"
        default: return "ubus 错误 \(code)"
        }
    }
}
