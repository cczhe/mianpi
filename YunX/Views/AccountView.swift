import SwiftUI
import WebKit

/// 账号页：WKWebView 登录检测 BDUSS+STOKEN 存钥匙串，手动粘贴 Cookie 备选。
/// 进入登录前必须先过风控强制勾选，与上游三重提醒保持一致。
struct AccountView: View {
    @EnvironmentObject private var appState: AppState
    @State private var pendingAction: PendingAction?
    @State private var showRiskGate = false
    @State private var showLogin = false
    @State private var showPaste = false
    @State private var pasteText = ""
    @State private var message: String?
    @State private var checking = false

    enum PendingAction { case webLogin, pasteCookie }

    var body: some View {
        NavigationStack {
            List {
                Section("百度网盘") {
                    LabeledContent("登录状态", value: statusText)
                    if appState.isLoggedIn {
                        Button("校验登录态") { Task { await validate() } }
                            .disabled(checking)
                        Button("退出登录", role: .destructive) {
                            appState.logout()
                            message = nil
                        }
                    }
                    Button("网页登录百度网盘") {
                        pendingAction = .webLogin
                        showRiskGate = true
                    }
                    Button("手动粘贴 Cookie") {
                        pendingAction = .pasteCookie
                        showRiskGate = true
                    }
                }
                if let message {
                    Section { Text(message).font(.footnote) }
                }
                Section {
                    Text("凭证只存 iOS 钥匙串，不上传任何服务器。使用非官方接口可能触发百度账号风控，风险自担。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("账号")
            .sheet(isPresented: $showRiskGate) {
                RiskGateView {
                    showRiskGate = false
                    switch pendingAction {
                    case .webLogin: showLogin = true
                    case .pasteCookie: showPaste = true
                    case nil: break
                    }
                    pendingAction = nil
                }
            }
            .sheet(isPresented: $showLogin) {
                BaiduLoginView { cookie in
                    showLogin = false
                    appState.setCookie(cookie)
                    Task { await validate() }
                }
            }
            .alert("粘贴 Cookie", isPresented: $showPaste) {
                TextField("BDUSS=…; STOKEN=…", text: $pasteText)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                Button("保存") {
                    if CookieTools.isValid(pasteText) {
                        appState.setCookie(pasteText)
                        pasteText = ""
                        Task { await validate() }
                    } else {
                        message = "Cookie 里缺 BDUSS 或 STOKEN，未保存"
                    }
                }
                Button("取消", role: .cancel) { pasteText = "" }
            } message: {
                Text("需要 BDUSS + pan.baidu.com 域的 STOKEN")
            }
        }
    }

    private var statusText: String {
        if !appState.isLoggedIn { return "未登录" }
        if let uk = appState.accountUk { return "已登录（uk \(uk)）" }
        return "已保存凭证"
    }

    private func validate() async {
        checking = true
        defer { checking = false }
        do {
            let uk = try await appState.api.validateLogin()
            appState.accountUk = uk
            message = "登录态有效"
        } catch {
            message = error.localizedDescription
        }
    }
}

/// 风控强制勾选弹窗：不勾选不能继续，不可下滑关闭。
struct RiskGateView: View {
    var onAccept: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var checked = false

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 16) {
                Label("账号风控提醒", systemImage: "exclamationmark.triangle.fill")
                    .font(.headline)
                    .foregroundStyle(.orange)
                Text("使用本应用解析、转存、下载百度网盘文件属于非常规客户端行为，可能导致百度账号被风控、限制甚至封禁。")
                Text("上游项目同样不建议使用百度网盘。继续使用即表示你已知晓并自行承担账号风险。")
                Toggle("我已阅读并接受账号风控风险", isOn: $checked)
                Spacer()
                Button("继续") { onAccept() }
                    .buttonStyle(.borderedProminent)
                    .disabled(!checked)
                Button("取消", role: .cancel) { dismiss() }
            }
            .padding()
            .navigationTitle("风险确认")
            .navigationBarTitleDisplayMode(.inline)
        }
        .interactiveDismissDisabled()
    }
}

/// WKWebView 百度登录：检测 BDUSS + pan.baidu.com 域 STOKEN。
struct BaiduLoginView: View {
    var onCookie: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var hint = "请在网页里登录百度网盘，登录成功会自动保存凭证"

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Text(hint)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .padding(8)
                BaiduWebView(onCookie: onCookie, onHint: { hint = $0 })
            }
            .navigationTitle("登录百度网盘")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
            }
        }
    }
}

struct BaiduWebView: UIViewRepresentable {
    var onCookie: (String) -> Void
    var onHint: (String) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onCookie: onCookie, onHint: onHint)
    }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        let webView = WKWebView(frame: .zero, configuration: config)
        webView.customUserAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1"
        webView.navigationDelegate = context.coordinator
        context.coordinator.webView = webView
        context.coordinator.startPolling()
        webView.load(URLRequest(url: URL(string: "https://pan.baidu.com")!))
        return webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}

    static func dismantleUIView(_ uiView: WKWebView, coordinator: Coordinator) {
        coordinator.stopPolling()
    }

    final class Coordinator: NSObject, WKNavigationDelegate {
        var onCookie: (String) -> Void
        var onHint: (String) -> Void
        weak var webView: WKWebView?
        private var timer: Timer?
        private var delivered = false

        init(onCookie: @escaping (String) -> Void, onHint: @escaping (String) -> Void) {
            self.onCookie = onCookie
            self.onHint = onHint
        }

        func startPolling() {
            timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
                self?.checkCookies()
            }
        }

        func stopPolling() {
            timer?.invalidate()
            timer = nil
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            checkCookies()
        }

        private func checkCookies() {
            guard !delivered else { return }
            WKWebsiteDataStore.default().httpCookieStore.getAllCookies { [weak self] cookies in
                guard let self, !self.delivered else { return }
                var bduss: String?
                var stoken: String?
                var all: [String: String] = [:]
                for cookie in cookies where cookie.domain.contains("baidu.com") {
                    if all[cookie.name] == nil { all[cookie.name] = cookie.value }
                    if cookie.name == "BDUSS" { bduss = cookie.value }
                    if cookie.name == "STOKEN" && cookie.domain.contains("pan.baidu.com") {
                        stoken = cookie.value
                    }
                }
                if let bduss, let stoken {
                    self.delivered = true
                    self.stopPolling()
                    all["BDUSS"] = bduss
                    all["STOKEN"] = stoken
                    let header = all.keys.sorted().map { "\($0)=\(all[$0]!)" }.joined(separator: "; ")
                    DispatchQueue.main.async { self.onCookie(header) }
                } else if bduss != nil {
                    DispatchQueue.main.async {
                        self.onHint("已检测到登录，等待网盘凭证（STOKEN）…")
                    }
                }
            }
        }
    }
}
