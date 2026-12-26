import SwiftUI

/// 账号页：百度登录入口占位（MVP-2 用 WKWebView 登录 + Keychain 存凭证）。
/// 进入登录前必须先过风控强制勾选，与上游三重提醒保持一致。
struct AccountView: View {
    @State private var showRiskGate = false
    @State private var riskAccepted = false

    var body: some View {
        NavigationStack {
            List {
                Section("百度网盘") {
                    LabeledContent("登录状态", value: "未登录")
                    Button("登录百度网盘") { showRiskGate = true }
                }
                Section {
                    Text("登录功能在 MVP-2 接入。凭证将存入 iOS 钥匙串，不上传任何服务器。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("账号")
            .sheet(isPresented: $showRiskGate) {
                RiskGateView(accepted: $riskAccepted)
            }
        }
    }
}

/// 风控强制勾选弹窗：不勾选不能继续。
struct RiskGateView: View {
    @Binding var accepted: Bool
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
                Button("继续") {
                    accepted = true
                    dismiss()
                }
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
