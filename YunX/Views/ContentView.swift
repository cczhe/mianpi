import SwiftUI

struct ContentView: View {
    @StateObject private var appState = AppState()

    var body: some View {
        TabView(selection: $appState.selectedTab) {
            HomeView()
                .tabItem { Label("解析", systemImage: "link") }
                .tag(0)
            FilesView()
                .tabItem { Label("文件", systemImage: "folder") }
                .tag(1)
            DownloadsView()
                .tabItem { Label("下载", systemImage: "arrow.down.circle") }
                .tag(2)
            AccountView()
                .tabItem { Label("账号", systemImage: "person.crop.circle") }
                .tag(3)
        }
        .environmentObject(appState)
    }
}
