import SwiftUI

/// 下载任务占位：MVP-3 接入 Range 分片下载器。
/// 注意 iOS 后台限制：多路分片只能前台跑，长文件需保持 App 前台。
struct DownloadsView: View {
    @State private var tasks: [DownloadTaskItem] = []

    var body: some View {
        NavigationStack {
            Group {
                if tasks.isEmpty {
                    ContentUnavailableView(
                        "暂无下载任务",
                        systemImage: "arrow.down.circle",
                        description: Text("下载任务会显示在这里。长文件下载请保持 App 在前台。")
                    )
                } else {
                    List(tasks) { task in
                        VStack(alignment: .leading, spacing: 6) {
                            Text(task.fileName)
                            ProgressView(value: task.progress)
                            Text(task.state.rawValue)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .navigationTitle("下载")
        }
    }
}
