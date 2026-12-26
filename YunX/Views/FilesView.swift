import SwiftUI
import UIKit

/// 本地已下载文件（Documents/YunXDownloads），可分享导出、删除。
struct FilesView: View {
    struct LocalFile: Identifiable {
        var url: URL
        var size: Int64
        var id: String { url.path }
    }

    @State private var files: [LocalFile] = []
    @State private var shareItem: LocalFile?

    var body: some View {
        NavigationStack {
            Group {
                if files.isEmpty {
                    ContentUnavailableView(
                        "暂无文件",
                        systemImage: "folder",
                        description: Text("下载完成的文件会保存在这里，也可在系统「文件」App 里查看。")
                    )
                } else {
                    List(files) { item in
                        HStack {
                            Image(systemName: "doc")
                            VStack(alignment: .leading, spacing: 2) {
                                Text(item.url.lastPathComponent).lineLimit(2)
                                Text(ByteCountFormatter.string(fromByteCount: item.size, countStyle: .file))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button {
                                shareItem = item
                            } label: {
                                Image(systemName: "square.and.arrow.up")
                            }
                            .buttonStyle(.plain)
                        }
                        .swipeActions {
                            Button("删除", role: .destructive) {
                                try? FileManager.default.removeItem(at: item.url)
                                reload()
                            }
                        }
                    }
                }
            }
            .navigationTitle("文件")
            .onAppear { reload() }
            .sheet(item: $shareItem) { item in
                ActivityView(items: [item.url])
            }
        }
    }

    private func reload() {
        let dir = AppState.downloadsDirectory
        let urls = (try? FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey])) ?? []
        files = urls
            .filter { !$0.lastPathComponent.hasSuffix(".part") && !$0.lastPathComponent.hasSuffix(".part.json") }
            .map { url in
                let size = ((try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize).map(Int64.init) ?? 0
                return LocalFile(url: url, size: size)
            }
            .sorted { $0.url.lastPathComponent < $1.url.lastPathComponent }
    }
}

struct ActivityView: UIViewControllerRepresentable {
    var items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}
