import SwiftUI

/// 下载任务：进度、暂停、续传、删除。
/// 注意 iOS 后台限制：多路分片只能前台跑，长文件需保持 App 前台。
struct DownloadsView: View {
    @EnvironmentObject private var appState: AppState
    @State private var showDiagnostics = false

    var body: some View {
        NavigationStack {
            Group {
                if appState.tasks.isEmpty {
                    ContentUnavailableView(
                        "暂无下载任务",
                        systemImage: "arrow.down.circle",
                        description: Text("下载任务会显示在这里。长文件下载请保持 App 在前台。")
                    )
                } else {
                    List(appState.tasks) { task in
                        VStack(alignment: .leading, spacing: 6) {
                            Text(task.fileName).lineLimit(2)
                            ProgressView(value: task.progress)
                            HStack {
                                Text(statusText(task))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                Spacer()
                                controls(task)
                            }
                            if let error = task.errorMessage {
                                Text(error).font(.caption).foregroundStyle(.red)
                            }
                        }
                        .swipeActions {
                            Button("删除", role: .destructive) {
                                appState.remove(taskId: task.id)
                            }
                        }
                    }
                }
            }
            .navigationTitle("下载")
            .toolbar {
                Button("诊断") { showDiagnostics = true }
            }
            .sheet(isPresented: $showDiagnostics) { DiagnosticsView() }
        }
    }

    private func statusText(_ task: DownloadTaskItem) -> String {
        let done = ByteCountFormatter.string(fromByteCount: task.downloadedBytes, countStyle: .file)
        let total = ByteCountFormatter.string(fromByteCount: task.totalBytes, countStyle: .file)
        var text = "\(task.state.rawValue) · \(done) / \(total) · \(Int(task.progress * 100))%"
        if task.state == .downloading, task.speedBytesPerSecond > 0 {
            text += " · " + ByteCountFormatter.string(fromByteCount: Int64(task.speedBytesPerSecond), countStyle: .file) + "/s"
        }
        return text
    }

    @ViewBuilder
    private func controls(_ task: DownloadTaskItem) -> some View {
        switch task.state {
        case .downloading, .resolving, .waiting:
            Button("暂停") { appState.pause(taskId: task.id) }
                .font(.caption)
        case .paused, .failed:
            Button("继续") { appState.resume(taskId: task.id) }
                .font(.caption)
        case .finished:
            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
        }
    }
}
