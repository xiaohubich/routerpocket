import SwiftUI
import WebKit

/// 内嵌 LuCI 网页版：用已保存的密码尝试换取 sysauth Cookie 后注入 WKWebView，
/// 失败时自动退化为网页自带登录页（用户手动输入一次即可）。
struct LuCIWebView: View {
    @EnvironmentObject var store: AppStore
    @Environment(\.dismiss) private var dismiss
    @State private var loadError: String?

    var body: some View {
        NavigationStack {
            ZStack {
                Theme.bg.ignoresSafeArea()
                if let profile = store.activeProfile, let url = profile.baseURL {
                    WebView(url: url,
                            username: profile.username,
                            password: store.password(for: profile),
                            loadError: $loadError)
                } else {
                    Text("未配置路由器")
                        .foregroundStyle(Theme.textSecondary)
                }
            }
            .navigationTitle("LuCI 控制台")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("关闭") { dismiss() }
                        .foregroundStyle(Theme.accent)
                }
            }
            .ignoresSafeArea(edges: .bottom)
        }
    }
}

struct WebView: UIViewRepresentable {
    let url: URL
    let username: String
    let password: String
    @Binding var loadError: String?

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = context.coordinator
        webView.allowsBackForwardNavigationGestures = true
        webView.isOpaque = false
        webView.backgroundColor = UIColor(red: 0.047, green: 0.067, blue: 0.098, alpha: 1)
        context.coordinator.webView = webView

        let luciURL = url.appendingPathComponent("cgi-bin/luci/")
        Task { @MainActor in
            await context.coordinator.autoLogin(baseURL: url,
                                                username: username,
                                                password: password)
            webView.load(URLRequest(url: luciURL))
        }
        return webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}

    final class Coordinator: NSObject, WKNavigationDelegate {
        private let parent: WebView
        weak var webView: WKWebView?

        init(_ parent: WebView) {
            self.parent = parent
        }

        @MainActor
        func autoLogin(baseURL: URL, username: String, password: String) async {
            guard !password.isEmpty, let webView else { return }
            var request = URLRequest(url: baseURL.appendingPathComponent("cgi-bin/luci/"))
            request.httpMethod = "POST"
            request.timeoutInterval = 6
            request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            let body = "luci_username=\(Self.encode(username))&luci_password=\(Self.encode(password))"
            request.httpBody = Data(body.utf8)

            let cfg = URLSessionConfiguration.ephemeral
            cfg.httpShouldSetCookies = false
            cfg.timeoutIntervalForRequest = 6
            let session = URLSession(configuration: cfg)
            guard let (_, response) = try? await session.data(for: request),
                  let http = response as? HTTPURLResponse,
                  let headers = http.allHeaderFields as? [String: String] else { return }
            let cookies = HTTPCookie.cookies(withResponseHeaderFields: headers,
                                             for: baseURL.appendingPathComponent("cgi-bin/luci/"))
            for cookie in cookies {
                await webView.configuration.websiteDataStore.httpCookieStore.setCookie(cookie)
            }
            // 给 cookie store 一点写入时间，再加载页面
            try? await Task.sleep(nanoseconds: 200_000_000)
        }

        private static func encode(_ value: String) -> String {
            let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
            return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            parent.loadError = error.localizedDescription
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            parent.loadError = error.localizedDescription
        }
    }
}
