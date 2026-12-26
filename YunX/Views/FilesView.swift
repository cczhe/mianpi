import SwiftUI

/// 文件列表占位：MVP-1 接入 xpan/share 后按目录下钻。
struct FilesView: View {
    @State private var files: [BaiduFile] = []

    var body: some View {
        NavigationStack {
            Group {
                if files.isEmpty {
                    ContentUnavailableView(
                        "暂无文件",
                        systemImage: "folder",
                        description: Text("解析分享链接后，文件会显示在这里。")
                    )
                } else {
                    List(files) { file in
                        HStack {
                            Image(systemName: file.isDirectory ? "folder.fill" : "doc")
                            VStack(alignment: .leading) {
                                Text(file.name)
                                if !file.isDirectory {
                                    Text(ByteCountFormatter.string(fromByteCount: file.size, countStyle: .file))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle("文件")
        }
    }
}
