import SwiftUI

/// 链接输入页：粘贴分享链接，自动识别平台与提取码。
struct HomeView: View {
    @State private var inputText = ""
    @State private var parsed: ShareLink?
    @State private var message: String?

    var body: some View {
        NavigationStack {
            Form {
                Section("分享链接") {
                    TextEditor(text: $inputText)
                        .frame(minHeight: 90)
                    Button("粘贴剪贴板") {
                        if let text = UIPasteboard.general.string {
                            inputText = text
                        }
                    }
                }
                Section {
                    Button("解析") { parse() }
                        .disabled(inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                if let parsed {
                    Section("识别结果") {
                        LabeledContent("平台", value: parsed.platform.rawValue)
                        LabeledContent("链接", value: parsed.url)
                        LabeledContent("提取码", value: parsed.extractCode ?? "无")
                        Text("文件列表接口在 MVP-1 接入，当前为骨架版。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
                if let message {
                    Section {
                        Text(message).foregroundStyle(.red)
                    }
                }
            }
            .navigationTitle("云析")
        }
    }

    private func parse() {
        if let link = ShareLinkParser.parse(inputText) {
            parsed = link
            message = nil
        } else {
            parsed = nil
            message = "未识别出支持的分享链接（MVP 先支持百度网盘）"
        }
    }
}
