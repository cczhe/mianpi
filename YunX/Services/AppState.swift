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
    private var speedSamples: [UUID: (time: Date, bytes: Int64, speed: Double)] = [:]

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
                DiagLog.log("取链：\(item.fileName)")
                let urls = try await api.resolveDownloadURLs(context: item.context, file: item.file)
                DiagLog.log("取链成功 直链池\(urls.count)条 host=\(urls.compactMap { $0.host }.joined(separator: ","))")
                await MainActor.run {
                    self?.update(taskId) { $0.state = .downloading }
                }
                try await ChunkDownloader.download(
                    urls: urls,
                    dest: URL(fileURLWithPath: item.localPath),
                    size: item.totalBytes,
                    cookie: cookie,
                    refresher: {
                        // 403/直链过期时重新转存取链（单飞由下载器保证）
                        try await api.resolveDownloadURLs(context: item.context, file: item.file)
                    }
                ) { downloaded in
                    Task { @MainActor in
                        guard let self else { return }
                        let now = Date()
                        let prev = self.speedSamples[taskId]
                        var speed = prev?.speed ?? 0
                        if let prev, now.timeIntervalSince(prev.time) > 0.3 {
                            let inst = Double(max(0, downloaded - prev.bytes)) / now.timeIntervalSince(prev.time)
                            speed = speed == 0 ? inst : speed * 0.6 + inst * 0.4
                            self.speedSamples[taskId] = (now, downloaded, speed)
                        } else if prev == nil {
                            self.speedSamples[taskId] = (now, downloaded, 0)
                        }
                        self.update(taskId) {
                            $0.downloadedBytes = downloaded
                            $0.speedBytesPerSecond = speed
                        }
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
