import Foundation

/// 单连接下载，照 qjfoidnh/BaiduPCS-Go（Apache-2.0）普通用户逻辑：
/// max_parallel=1、max_download_load=1。文档警告：普通用户调大并发只会
/// 短暂提速，随即触发限速，账号几小时至几天近 0 速。
/// 因此本版只用一条连接、一条直链顺序 Range 下载，断点续传保留已下字节；
/// 失败最多重试 3 次（DefaultDownloadMaxRetry=3），等待按 RetryWait
/// 2*retry 秒、上限 6 秒，403 额外长退避且重新取链最多 2 次，
/// 不再多 host 轮换、不再疯狂刷新。目标是稳定下完，不追并发速度。
/// 请求头照 PCS-Go pan 客户端：User-Agent=NetdiskUA、Cookie 全量、
/// Range=bytes=已下偏移-文件尾。iOS 后台限制：长文件需保持 App 前台。
enum ChunkDownloader {
    /// BaiduPCS-Go baidupcs.NetdiskUA（baidupcs/baidupcs.go）
    static let netdiskUA = "netdisk;P2SP;3.0.0.8;netdisk;11.12.3;ANG-AN00;android-android;10.0;JSbridge4.4.0;jointBridge;1.1.0;"
    static let maxRetry = 3
    static let maxRefresh = 2

    enum DownloadError: Error, LocalizedError {
        case http(Int)
        case message(String)
        var errorDescription: String? {
            switch self {
            case .http(let code): return "HTTP \(code)"
            case .message(let text): return text
            }
        }
    }

    typealias Refresher = @Sendable () async throws -> [URL]

    private struct State: Codable {
        var size: Int64
        var downloaded: Int64
    }

    // MARK: - 单连接会话

    final class SessionHub: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        private let lock = NSLock()
        private var streams: [Int: AsyncThrowingStream<Data, Error>.Continuation] = [:]
        private var responses: [Int: CheckedContinuation<HTTPURLResponse, Error>] = [:]
        private(set) var session: URLSession!

        override init() {
            super.init()
            let config = URLSessionConfiguration.default
            config.httpMaximumConnectionsPerHost = 1 // 单连接，照 max_parallel=1
            config.timeoutIntervalForRequest = 60
            config.timeoutIntervalForResource = 6 * 3600
            config.waitsForConnectivity = false
            config.requestCachePolicy = .reloadIgnoringLocalCacheData
            session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
        }

        func stream(request: URLRequest) async throws -> (AsyncThrowingStream<Data, Error>, HTTPURLResponse) {
            let task = session.dataTask(with: request)
            let id = task.taskIdentifier
            let stream = AsyncThrowingStream<Data, Error> { cont in
                lock.lock(); streams[id] = cont; lock.unlock()
                cont.onTermination = { [weak self] _ in
                    task.cancel()
                    guard let self else { return }
                    self.lock.lock(); self.streams[id] = nil; self.lock.unlock()
                }
            }
            let response: HTTPURLResponse = try await withCheckedThrowingContinuation { cont in
                lock.lock(); responses[id] = cont; lock.unlock()
                task.resume()
            }
            return (stream, response)
        }

        func invalidate() { session.invalidateAndCancel() }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                        didReceive response: URLResponse,
                        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
            let id = dataTask.taskIdentifier
            lock.lock(); let cont = responses.removeValue(forKey: id); lock.unlock()
            if let http = response as? HTTPURLResponse {
                cont?.resume(returning: http)
            } else {
                cont?.resume(throwing: DownloadError.message("非 HTTP 响应"))
            }
            completionHandler(.allow)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            lock.lock(); let cont = streams[dataTask.taskIdentifier]; lock.unlock()
            cont?.yield(data)
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            let id = task.taskIdentifier
            lock.lock()
            let cont = streams.removeValue(forKey: id)
            let resp = responses.removeValue(forKey: id)
            lock.unlock()
            if let error {
                resp?.resume(throwing: error)
                cont?.finish(throwing: error)
            } else {
                cont?.finish()
            }
        }
    }

    private static func makeRequest(url: URL, cookie: String, offset: Int64, size: Int64) -> URLRequest {
        var request = URLRequest(url: url)
        request.setValue(netdiskUA, forHTTPHeaderField: "User-Agent")
        if !cookie.isEmpty {
            request.setValue(cookie, forHTTPHeaderField: "Cookie")
        }
        if size > 0 {
            request.setValue("bytes=\(offset)-\(size - 1)", forHTTPHeaderField: "Range")
        } else if offset > 0 {
            request.setValue("bytes=\(offset)-", forHTTPHeaderField: "Range")
        }
        request.timeoutInterval = 60
        return request
    }

    /// PCS-Go RetryWait：retry<3 时 2*retry 秒，否则 6 秒
    private static func retryWait(_ retry: Int) -> TimeInterval {
        retry < 3 ? TimeInterval(2 * retry) : 6
    }

    private static func headerSummary(_ http: HTTPURLResponse) -> String {
        let names = ["Content-Type", "Content-Range", "x-bs-file-size", "Retry-After", "Server"]
        return names.map { "\($0)=\(http.value(forHTTPHeaderField: $0) ?? "-")" }.joined(separator: " ")
    }

    static func download(urls: [URL], dest: URL, size: Int64, cookie: String,
                         refresher: Refresher? = nil,
                         progress: @escaping @Sendable (Int64) -> Void) async throws {
        guard var url = urls.first else { throw DownloadError.message("直链为空") }
        let fm = FileManager.default
        try fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
        if size > 0,
           let attrs = try? fm.attributesOfItem(atPath: dest.path),
           (attrs[.size] as? NSNumber)?.int64Value == size {
            progress(size)
            return
        }
        let part = dest.appendingPathExtension("part")
        let stateFile = dest.appendingPathExtension("part.json")

        // 断点续传：状态与 .part 实际大小一致才续，否则从头（旧版分片状态不兼容）
        var offset: Int64 = 0
        let partSize = ((try? fm.attributesOfItem(atPath: part.path))?[.size] as? NSNumber)?.int64Value ?? 0
        if size > 0, partSize > 0, partSize < size,
           let data = try? Data(contentsOf: stateFile),
           let state = try? JSONDecoder().decode(State.self, from: data),
           state.size == size, state.downloaded == partSize {
            offset = partSize
            DiagLog.log("续传：已下 \(offset)/\(size) 字节，单连接继续")
        } else {
            fm.createFile(atPath: part.path, contents: nil)
            offset = 0
        }
        progress(offset)
        DiagLog.log("单连接下载 host=\(url.host ?? "?") UA=netdisk-P2SP 并发=1 起始偏移=\(offset)")

        let hub = SessionHub()
        defer { hub.invalidate() }

        var refreshes = 0
        var lastError: Error?
        // 首次 + 最多 3 次重试，照 DefaultDownloadMaxRetry=3
        for attempt in 0...maxRetry {
            try Task.checkCancellation()
            do {
                offset = try await fetchOnce(hub: hub, url: url, cookie: cookie, size: size,
                                             part: part, stateFile: stateFile, offset: offset,
                                             progress: progress)
                break
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                lastError = error
                // 同步已落盘偏移，续传不丢字节
                offset = ((try? fm.attributesOfItem(atPath: part.path))?[.size] as? NSNumber)?.int64Value ?? offset
                if size > 0, offset >= size { break }
                guard attempt < maxRetry else { break }
                let is403: Bool
                if case DownloadError.http(403) = error { is403 = true } else { is403 = false }
                // 403：长退避 + 重新取链（上限 2 次），不连环刷新触发风控
                let wait = is403 ? TimeInterval(15 * (attempt + 1)) : retryWait(attempt + 1)
                DiagLog.log("第\(attempt + 1)次失败：\(error.localizedDescription)，已下\(offset)，\(Int(wait))秒后重试 \(attempt + 1)/\(maxRetry)")
                try await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
                if is403, let refresher, refreshes < maxRefresh {
                    refreshes += 1
                    do {
                        let fresh = try await refresher()
                        if let first = fresh.first {
                            url = first
                            DiagLog.log("403 后重新取链第\(refreshes)次 host=\(url.host ?? "?")")
                        }
                    } catch {
                        DiagLog.log("重新取链失败：\(error.localizedDescription)，保留原直链重试")
                    }
                }
            }
        }

        let finalSize = ((try? fm.attributesOfItem(atPath: part.path))?[.size] as? NSNumber)?.int64Value ?? 0
        guard size == 0 || finalSize == size else {
            throw DownloadError.message("下载失败（已下 \(finalSize)/\(size)）：\(lastError?.localizedDescription ?? "未知错误")。可稍后点继续断点续传，不要连环重试以免触发限速")
        }
        if fm.fileExists(atPath: dest.path) { try fm.removeItem(at: dest) }
        try fm.moveItem(at: part, to: dest)
        try? fm.removeItem(at: stateFile)
        DiagLog.log("下载完成 \(finalSize) 字节")
        progress(finalSize)
    }

    /// 一条连接顺序下到尾，返回最终偏移
    private static func fetchOnce(hub: SessionHub, url: URL, cookie: String, size: Int64,
                                  part: URL, stateFile: URL, offset startOffset: Int64,
                                  progress: @escaping @Sendable (Int64) -> Void) async throws -> Int64 {
        var offset = startOffset
        let request = makeRequest(url: url, cookie: cookie, offset: offset, size: size)
        let (stream, http) = try await hub.stream(request: request)
        let status = http.statusCode
        DiagLog.log("下载响应 HTTP \(status) \(headerSummary(http))")
        if status == 403 {
            for try await _ in stream { break }
            throw DownloadError.http(403)
        }
        if offset > 0, status == 200 {
            // 服务器忽略 Range 从头给：截断重写，避免拼坏文件
            DiagLog.log("服务器忽略 Range，从头重写")
            offset = 0
        } else {
            guard status == 200 || status == 206 else {
                for try await _ in stream { break }
                throw DownloadError.http(status)
            }
            if offset > 0, status != 206 {
                throw DownloadError.message("续传响应非 206（HTTP \(status)）")
            }
            if let cr = http.value(forHTTPHeaderField: "Content-Range"),
               let rangePart = cr.split(separator: " ").last,
               let startPart = rangePart.split(separator: "-").first,
               let crStart = Int64(startPart), crStart != offset {
                throw DownloadError.message("Content-Range 起始 \(crStart) ≠ 请求 \(offset)")
            }
        }

        let handle = try FileHandle(forWritingTo: part)
        defer { try? handle.close() }
        try handle.truncate(atOffset: UInt64(offset))
        try handle.seek(toOffset: UInt64(offset))

        var buffer = Data()
        var lastReport = Date()
        var lastLogBytes = offset
        var lastLogTime = Date()
        func saveState() {
            if size > 0, let encoded = try? JSONEncoder().encode(State(size: size, downloaded: offset)) {
                try? encoded.write(to: stateFile, options: .atomic)
            }
        }
        do {
            for try await chunk in stream {
                try Task.checkCancellation()
                var piece = chunk
                if size > 0 {
                    let remaining = size - offset
                    if remaining <= 0 { break }
                    if Int64(piece.count) > remaining { piece = piece.prefix(Int(remaining)) }
                }
                buffer.append(piece)
                offset += Int64(piece.count)
                if buffer.count >= 256 * 1024 {
                    try handle.write(contentsOf: buffer)
                    buffer.removeAll(keepingCapacity: true)
                    saveState()
                }
                let now = Date()
                if now.timeIntervalSince(lastReport) > 0.5 {
                    lastReport = now
                    progress(offset)
                }
                if now.timeIntervalSince(lastLogTime) >= 3 {
                    let dt = now.timeIntervalSince(lastLogTime)
                    let speed = Double(max(0, offset - lastLogBytes)) / dt
                    DiagLog.log(String(format: "单连接速度 %.0f KB/s 已下 %lld/%lld", speed / 1024, offset, size))
                    lastLogBytes = offset
                    lastLogTime = now
                }
                if size > 0, offset >= size { break }
            }
        } catch {
            if !buffer.isEmpty {
                try? handle.write(contentsOf: buffer)
                buffer.removeAll()
            }
            saveState()
            progress(offset)
            throw error
        }
        if !buffer.isEmpty { try handle.write(contentsOf: buffer) }
        saveState()
        progress(offset)
        if size > 0, offset < size {
            throw DownloadError.message("连接提前结束 \(offset)/\(size)")
        }
        return offset
    }
}
