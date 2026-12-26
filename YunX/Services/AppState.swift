import Foundation
import SwiftUI

/// 全局状态：登录凭证、百度接口、下载任务调度。
@MainActor
final class AppState: ObservableObject {
    @Published var cookie: String = ""
    @Published var accountUk: String?
    @Published var tasks: [DownloadTaskItem] = []
    @Published var selectedTab: Int = 0

    private(set) var api: BaiduAPI
    private var running: [UUID: Task<Void, Never>] = [:]

    init() {
        let saved = KeychainStore.loadCookie() ?? ""
        cookie = saved
        api = BaiduAPI(cookie: saved)
    }

    var isLoggedIn: Bool { CookieTools.isValid(cookie) }

    func setCookie(_ raw: String) {
        let cleaned = CookieTools.sanitize(raw)
        cookie = cleaned
        accountUk = nil
        api = BaiduAPI(cookie: cleaned)
        if cleaned.isEmpty {
            KeychainStore.deleteCookie()
        } else {
            KeychainStore.saveCookie(cleaned)
        }
    }

    func logout() {
        setCookie("")
    }

    /// 下载目录：Documents/YunXDownloads（文件 App 可见，可分享导出）
    static var downloadsDirectory: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return docs.appendingPathComponent("YunXDownloads", isDirectory: true)
    }

    func enqueue(context: ShareContext, file: BaiduFile) {
        let dest = Self.downloadsDirectory.appendingPathComponent(file.name)
        if let existing = tasks.firstIndex(where: { $0.localPath == dest.path && $0.state != .finished }) {
            resume(taskId: tasks[existing].id)
            selectedTab = 2
            return
        }
        let item = DownloadTaskItem(
            id: UUID(),
            fileName: file.name,
            totalBytes: file.size,
            downloadedBytes: 0,
            state: .waiting,
            errorMessage: nil,
            localPath: dest.path,
            file: file,
            context: context
        )
        tasks.insert(item, at: 0)
        selectedTab = 2
        start(taskId: item.id)
    }

    func pause(taskId: UUID) {
        running[taskId]?.cancel()
        running[taskId] = nil
        update(taskId) { $0.state = .paused }
    }

    func resume(taskId: UUID) {
        guard running[taskId] == nil else { return }
        start(taskId: taskId)
    }

    func remove(taskId: UUID) {
        running[taskId]?.cancel()
        running[taskId] = nil
        tasks.removeAll { $0.id == taskId }
    }

    private func update(_ taskId: UUID, _ mutate: (inout DownloadTaskItem) -> Void) {
        guard let idx = tasks.firstIndex(where: { $0.id == taskId }) else { return }
        mutate(&tasks[idx])
    }

    private func start(taskId: UUID) {
        guard let item = tasks.first(where: { $0.id == taskId }) else { return }
        update(taskId) {
            $0.state = .resolving
            $0.errorMessage = nil
        }
        let api = self.api
        let cookie = self.cookie
        running[taskId] = Task { [weak self] in
            do {
                // 每次开始/续传都重新取直链（直链有签名有效期）
                let url = try await api.resolveDownloadURL(context: item.context, file: item.file)
                await MainActor.run {
                    self?.update(taskId) { $0.state = .downloading }
                }
                try await ChunkDownloader.download(
                    url: url,
                    dest: URL(fileURLWithPath: item.localPath),
                    size: item.totalBytes,
                    cookie: cookie
                ) { downloaded in
                    Task { @MainActor in
                        self?.update(taskId) { $0.downloadedBytes = downloaded }
                    }
                }
                await MainActor.run {
                    self?.update(taskId) {
                        $0.state = .finished
                        $0.downloadedBytes = $0.totalBytes
                    }
                    self?.running[taskId] = nil
                }
            } catch is CancellationError {
                await MainActor.run {
                    self?.update(taskId) { $0.state = .paused }
                    self?.running[taskId] = nil
                }
            } catch {
                await MainActor.run {
                    self?.update(taskId) {
                        $0.state = .failed
                        $0.errorMessage = error.localizedDescription
                    }
                    self?.running[taskId] = nil
                }
            }
        }
    }
}
