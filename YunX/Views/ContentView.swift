import SwiftUI

struct ContentView: View {
    var body: some View {
        TabView {
            HomeView()
                .tabItem { Label("解析", systemImage: "link") }
            FilesView()
                .tabItem { Label("文件", systemImage: "folder") }
            DownloadsView()
                .tabItem { Label("下载", systemImage: "arrow.down.circle") }
            AccountView()
                .tabItem { Label("账号", systemImage: "person.crop.circle") }
        }
    }
}
