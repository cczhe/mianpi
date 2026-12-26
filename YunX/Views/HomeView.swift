import SwiftUI

/// 链接输入页：粘贴分享链接，自动识别提取码，verify 后列文件。
struct HomeView: View {
    @EnvironmentObject private var appState: AppState
    @State private var inputText = ""
    @State private var manualCode = ""
    @State private var busy = false
    @State private var message: String?
    @State private var rootResult: ShareListResult?
    @State private var showFiles = false

    var body: some View {
        NavigationStack {
            Form {
                Section("分享链接") {
                    TextEditor(text: $inputText)
                        .frame(minHeight: 90)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                    Button("粘贴剪贴板") {
                        if let text = UIPasteboard.general.string {
                            inputText = text
                        }
                    }
                    TextField("提取码（链接里有可不填）", text: $manualCode)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                }
                Section {
                    Button {
                        Task { await parse() }
                    } label: {
                        if busy {
                            HStack { ProgressView(); Text("解析中…") }
                        } else {
                            Text("解析")
                        }
                    }
                    .disabled(busy || inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                if !appState.isLoggedIn {
                    Section {
                        Text("尚未登录百度账号：可先解析列表，下载前请到「账号」页登录。")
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
            .navigationTitle("面皮解析")
            .navigationDestination(isPresented: $showFiles) {
                if let rootResult {
                    ShareFilesView(context: rootResult.context,
                                   dirPath: "/",
                                   title: rootResult.context.title.isEmpty ? "分享文件" : rootResult.context.title,
                                   initialFiles: rootResult.files)
                }
            }
        }
    }

    private func parse() async {
        guard let link = ShareLinkParser.parse(inputText) else {
            message = "未识别出百度分享链接"
            return
        }
        busy = true
        message = nil
        defer { busy = false }
        do {
            let code = manualCode.trimmingCharacters(in: .whitespaces)
            let pwd = code.isEmpty ? link.extractCode : code
            var sekey = ""
            if let pwd, !pwd.isEmpty {
                sekey = try await appState.api.verifyShare(surl: link.surl, pwd: pwd)
            }
            let result = try await appState.api.listShare(surl: link.surl, sekey: sekey, dirPath: "/")
            rootResult = result
            showFiles = true
        } catch {
            message = error.localizedDescription
        }
    }
}

/// 分享文件列表：文件夹下钻，文件点下载。
struct ShareFilesView: View {
    @EnvironmentObject private var appState: AppState
    let context: ShareContext
    let dirPath: String
    let title: String
    var initialFiles: [BaiduFile]?

    @State private var files: [BaiduFile] = []
    @State private var loading = true
    @State private var message: String?

    var body: some View {
        Group {
            if loading {
                ProgressView("加载中…")
            } else if let message {
                ContentUnavailableView("加载失败", systemImage: "exclamationmark.triangle",
                                       description: Text(message))
            } else if files.isEmpty {
                ContentUnavailableView("空目录", systemImage: "folder")
            } else {
                List(files) { file in
                    if file.isDirectory {
                        NavigationLink {
                            ShareFilesView(context: context, dirPath: file.path,
                                           title: file.name, initialFiles: nil)
                        } label: {
                            row(file)
                        }
                    } else {
                        HStack {
                            row(file)
                            Spacer()
                            Button {
                                appState.enqueue(context: context, file: file)
                            } label: {
                                Image(systemName: "arrow.down.circle.fill")
                                    .font(.title3)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .task { await load() }
    }

    private func row(_ file: BaiduFile) -> some View {
        HStack {
            Image(systemName: file.isDirectory ? "folder.fill" : "doc")
                .foregroundStyle(file.isDirectory ? .yellow : .secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(file.name).lineLimit(2)
                if !file.isDirectory {
                    Text(ByteCountFormatter.string(fromByteCount: file.size, countStyle: .file))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private func load() async {
        if let initialFiles {
            files = initialFiles
            loading = false
            return
        }
        loading = true
        do {
            let result = try await appState.api.listShare(surl: context.surl,
                                                          sekey: context.sekey,
                                                          dirPath: dirPath)
            files = result.files
        } catch {
            message = error.localizedDescription
        }
        loading = false
    }
}
