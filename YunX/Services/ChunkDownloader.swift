import Foundation

/// Range 分片下载：8MB 分片、最高 32 路并发（起始 8、自适应升降）、多 host 直链池轮换、分片内断点续下、流式计数、断点续传。
/// 全部请求共用一个 URLSession：连接复用（keep-alive），服务器支持时自动 HTTP/2 多路复用；
/// httpMaximumConnectionsPerHost=32，避免默认连接数上限把并发卡住。
/// 下载前 1 字节 Range 探测选请求头档位；15 秒无字节看门狗换档重试；
/// 服务器忽略 Range（200）时回退单流流式。进度含在途字节。
/// 注意 iOS 后台限制：多路分片只能前台跑，长文件需保持 App 前台。
enum ChunkDownloader {
    static let chunkSize: Int64 = 8 * 1024 * 1024
    static let maxConcurrency = 32
    static let startConcurrency = 8
    private static let uaP2sp = "netdisk;P2SP;3.0.20.242;netdisk;8.9.7.101;PC;PC-Windows;10.0.19045;WindowsBaiduYunGuanJia"
    private static let uaWeb = "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1"

    struct HeaderTier {
        var name: String
        var ua: String
        var useCookie: Bool
        var referer: String?
    }

    static func tiers(cookie: String) -> [HeaderTier] {
        [
            HeaderTier(name: "P2SP无Cookie", ua: uaP2sp, useCookie: false, referer: nil),
            HeaderTier(name: "P2SP+Cookie", ua: uaP2sp, useCookie: true, referer: nil),
            HeaderTier(name: "P2SP+Cookie+Referer", ua: uaP2sp, useCookie: true, referer: "https://pan.baidu.com/"),
            HeaderTier(name: "网页UA+Cookie+Referer", ua: uaWeb, useCookie: true, referer: "https://pan.baidu.com/"),
        ]
    }

    enum DownloadError: Error, LocalizedError {
        case rangeIgnored
        case message(String)
        var errorDescription: String? {
            switch self {
            case .rangeIgnored: return "服务器忽略 Range"
            case .message(let text): return text
            }
        }
    }

    private struct State: Codable {
        var size: Int64
        var chunkSize: Int64
        var done: [Int]
    }

    // MARK: - 共享会话（连接复用 / HTTP2）

    final class SessionHub: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        private let lock = NSLock()
        private var streams: [Int: AsyncThrowingStream<Data, Error>.Continuation] = [:]
        private var responses: [Int: CheckedContinuation<HTTPURLResponse, Error>] = [:]
        private(set) var session: URLSession!

        override init() {
            super.init()
            let config = URLSessionConfiguration.default
            config.httpMaximumConnectionsPerHost = 32
            config.timeoutIntervalForRequest = 15
            config.timeoutIntervalForResource = 3600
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

    // MARK: - 自适应并发闸门

    actor ConcurrencyGate {
        private(set) var limit: Int
        private var active = 0
        init(limit: Int) { self.limit = limit }
        var activeCount: Int { active }
        func tryAcquire() -> Bool {
            if active < limit { active += 1; return true }
            return false
        }
        func release() { active = max(0, active - 1) }
        func setLimit(_ newLimit: Int) { limit = newLimit }
    }

    private static func makeRequest(url: URL, tier: HeaderTier, cookie: String,
                                    range: String?) -> URLRequest {
        var request = URLRequest(url: url)
        request.setValue(tier.ua, forHTTPHeaderField: "User-Agent")
        if tier.useCookie, !cookie.isEmpty {
            request.setValue(cookie, forHTTPHeaderField: "Cookie")
        }
        if let referer = tier.referer {
            request.setValue(referer, forHTTPHeaderField: "Referer")
        }
        if let range { request.setValue(range, forHTTPHeaderField: "Range") }
        request.timeoutInterval = 15
        return request
    }

    private static func probe(hub: SessionHub, url: URL, cookie: String) async throws -> Int {
        let host = url.host ?? "?"
        DiagLog.log("探测直链 host=\(host) 分片=\(chunkSize / 1024 / 1024)MB 并发上限=\(maxConcurrency)")
        var lastStatus = 0
        for (idx, tier) in tiers(cookie: cookie).enumerated() {
            do {
                let request = makeRequest(url: url, tier: tier, cookie: cookie, range: "bytes=0-0")
                let (stream, http) = try await hub.stream(request: request)
                let status = http.statusCode
                lastStatus = status
                let contentRange = http.value(forHTTPHeaderField: "Content-Range") ?? "-"
                DiagLog.log("探测档位\(idx)[\(tier.name)] HTTP \(status) Content-Range=\(contentRange)")
                if status == 200 { throw DownloadError.rangeIgnored }
                if status == 206 {
                    for try await _ in stream { break }
                    return idx
                }
            } catch DownloadError.rangeIgnored {
                throw DownloadError.rangeIgnored
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                DiagLog.log("探测档位\(idx)[\(tier.name)] 失败：\(error.localizedDescription)")
            }
        }
        throw DownloadError.message("直链探测失败（最后 HTTP \(lastStatus)），请看诊断日志")
    }

    static func download(urls: [URL], dest: URL, size: Int64, cookie: String,
                         progress: @escaping @Sendable (Int64) -> Void) async throws {
        guard !urls.isEmpty else { throw DownloadError.message("直链池为空") }
        DiagLog.log("直链池\(urls.count)条 host=\(urls.compactMap { $0.host }.joined(separator: ","))")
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
        let hub = SessionHub()
        defer { hub.invalidate() }

        let tierIndex: Int
        do {
            tierIndex = try await probe(hub: hub, url: urls[0], cookie: cookie)
        } catch DownloadError.rangeIgnored {
            DiagLog.log("服务器忽略 Range，回退单流")
            try await downloadSingle(hub: hub, url: urls[0], dest: dest, part: part, stateFile: stateFile,
                                     cookie: cookie, size: size, progress: progress)
            return
        }
        guard size > 0 else {
            try await downloadSingle(hub: hub, url: urls[0], dest: dest, part: part, stateFile: stateFile,
                                     cookie: cookie, size: 0, progress: progress)
            return
        }

        let chunkCount = Int((size + chunkSize - 1) / chunkSize)
        var done = Set<Int>()
        let partSize = (try? fm.attributesOfItem(atPath: part.path))?[.size] as? NSNumber
        if partSize?.int64Value == size,
           let data = try? Data(contentsOf: stateFile),
           let state = try? JSONDecoder().decode(State.self, from: data),
           state.size == size, state.chunkSize == chunkSize {
            done = Set(state.done.filter { $0 >= 0 && $0 < chunkCount })
            DiagLog.log("续传：已完成 \(done.count)/\(chunkCount) 分片")
        } else {
            fm.createFile(atPath: part.path, contents: nil)
            let handle = try FileHandle(forWritingTo: part)
            try handle.truncate(atOffset: UInt64(size))
            try handle.close()
            done = []
        }

        let store = ChunkStore(part: part, stateFile: stateFile, size: size,
                               chunkSize: chunkSize, done: done)
        progress(await store.totalBytes)

        let todo = (0..<chunkCount).filter { !done.contains($0) }
        let gate = ConcurrencyGate(limit: min(startConcurrency, max(1, todo.count)))
        DiagLog.log("开始分片下载：共 \(todo.count) 片待下，初始并发 \(await gate.limit)")

        // 速度监控：每 3 秒算总速与单连接速度，自适应升降并发
        let monitor = Task {
            var lastBytes = await store.totalBytes
            var lastTime = Date()
            var lastTotalSpeed: Double = 0
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                if Task.isCancelled { break }
                let now = Date()
                let bytes = await store.totalBytes
                let dt = now.timeIntervalSince(lastTime)
                guard dt > 0 else { continue }
                let speed = Double(max(0, bytes - lastBytes)) / dt
                let active = await gate.activeCount
                let limit = await gate.limit
                let perConn = active > 0 ? speed / Double(active) : 0
                DiagLog.log(String(format: "速度 %.0f KB/s 并发 %d/%d 单连接 %.0f KB/s",
                                   speed / 1024, active, limit, perConn / 1024))
                // 单连接仍有余量（>60KB/s）且加并发后总速没掉，继续加
                if limit < maxConcurrency, perConn > 60 * 1024, speed >= lastTotalSpeed * 0.95 {
                    let newLimit = min(maxConcurrency, limit + 4)
                    await gate.setLimit(newLimit)
                    DiagLog.log("并发提升 \(limit) → \(newLimit)")
                } else if limit > 4, perConn > 0, perConn < 20 * 1024 {
                    let newLimit = max(4, limit / 2)
                    await gate.setLimit(newLimit)
                    DiagLog.log("并发下调 \(limit) → \(newLimit)（疑似限流）")
                }
                lastBytes = bytes
                lastTime = now
                lastTotalSpeed = speed
            }
        }
        defer { monitor.cancel() }

        do {
            try await withThrowingTaskGroup(of: Void.self) { group in
                var iterator = todo.makeIterator()
                var running = 0
                while running < maxConcurrency, let idx = iterator.next() {
                    group.addTask {
                        // 等闸门放行（自适应并发）
                        while true {
                            try Task.checkCancellation()
                            if await gate.tryAcquire() { break }
                            try await Task.sleep(nanoseconds: 200_000_000)
                        }
                        do {
                            try await fetchChunk(idx, hub: hub, urls: urls, size: size, cookie: cookie,
                                                 startTier: tierIndex, store: store, progress: progress)
                        } catch {
                            await gate.release()
                            throw error
                        }
                        await gate.release()
                    }
                    running += 1
                }
                while try await group.next() != nil {
                    if let idx = iterator.next() {
                        group.addTask {
                            while true {
                                try Task.checkCancellation()
                                if await gate.tryAcquire() { break }
                                try await Task.sleep(nanoseconds: 200_000_000)
                            }
                            do {
                                try await fetchChunk(idx, hub: hub, urls: urls, size: size, cookie: cookie,
                                                     startTier: tierIndex, store: store, progress: progress)
                            } catch {
                                await gate.release()
                                throw error
                            }
                            await gate.release()
                        }
                    }
                }
            }
        } catch DownloadError.rangeIgnored {
            monitor.cancel()
            try await downloadSingle(hub: hub, url: urls[0], dest: dest, part: part, stateFile: stateFile,
                                     cookie: cookie, size: size, progress: progress)
            return
        }
        monitor.cancel()

        let finalSize = (try? fm.attributesOfItem(atPath: part.path))?[.size] as? NSNumber
        guard finalSize?.int64Value == size else {
            throw DownloadError.message("下载后大小校验失败")
        }
        if fm.fileExists(atPath: dest.path) { try fm.removeItem(at: dest) }
        try fm.moveItem(at: part, to: dest)
        try? fm.removeItem(at: stateFile)
        DiagLog.log("下载完成 \(size) 字节")
        progress(size)
    }

    private static func fetchChunk(_ idx: Int, hub: SessionHub, urls: [URL], size: Int64, cookie: String,
                                   startTier: Int, store: ChunkStore,
                                   progress: @escaping @Sendable (Int64) -> Void) async throws {
        let start = Int64(idx) * chunkSize
        let end = min(start + chunkSize, size) - 1
        let expected = end - start + 1
        let allTiers = tiers(cookie: cookie)
        var lastError: Error?
        var got: Int64 = 0 // 分片内已下字节，断连后从 start+got 续下，不整片重来
        let order = [startTier] + (0..<allTiers.count).filter { $0 != startTier }
        for attempt in 0..<12 {
            try Task.checkCancellation()
            if got >= expected { break }
            let tier = allTiers[order[attempt % order.count]]
            // 分片按序号轮询 host，失败换下一条直链（换 host）
            let url = urls[(idx + attempt) % urls.count]
            let host = url.host ?? "?"
            do {
                let request = makeRequest(url: url, tier: tier, cookie: cookie,
                                          range: "bytes=\(start + got)-\(end)")
                let (stream, http) = try await hub.stream(request: request)
                let status = http.statusCode
                if status == 200 { throw DownloadError.rangeIgnored }
                guard status == 206 else {
                    throw DownloadError.message("分片 HTTP \(status)")
                }
                // 校验 Content-Range 起始与请求一致，不一致才整片重来
                if let cr = http.value(forHTTPHeaderField: "Content-Range"),
                   let rangePart = cr.split(separator: " ").last,
                   let startPart = rangePart.split(separator: "-").first,
                   let crStart = Int64(startPart), crStart != start + got {
                    DiagLog.log("分片\(idx) Content-Range起始\(crStart)≠请求\(start + got)，整片重来")
                    got = 0
                    continue
                }
                let handle = try FileHandle(forWritingTo: store.partURL)
                defer { try? handle.close() }
                try handle.seek(toOffset: UInt64(start + got))
                var lastReport = Date()
                for try await chunk in stream {
                    let remaining = expected - got
                    let piece = chunk.count > remaining ? chunk.prefix(Int(remaining)) : chunk
                    try handle.write(contentsOf: piece)
                    got += Int64(piece.count)
                    if Date().timeIntervalSince(lastReport) > 0.5 {
                        lastReport = Date()
                        progress(await store.reportInFlight(chunk: idx, bytes: got))
                    }
                    if got >= expected { break }
                }
                if got >= expected {
                    progress(await store.markDone(chunk: idx))
                    return
                }
                throw DownloadError.message("分片提前结束 \(got)/\(expected)")
            } catch is CancellationError {
                throw CancellationError()
            } catch DownloadError.rangeIgnored {
                await store.clearInFlight(chunk: idx)
                throw DownloadError.rangeIgnored
            } catch {
                lastError = error
                DiagLog.log("分片\(idx) 第\(attempt + 1)次失败[\(tier.name)] host=\(host) 已下\(got)/\(expected)：\(error.localizedDescription)")
                progress(await store.reportInFlight(chunk: idx, bytes: got))
                if attempt < 11 {
                    try await Task.sleep(nanoseconds: UInt64(min(1 << min(attempt, 3), 8)) * 500_000_000)
                }
            }
        }
        if got >= expected {
            progress(await store.markDone(chunk: idx))
            return
        }
        throw DownloadError.message("分片 \(idx) 下载失败（已下 \(got)/\(expected)）：\(lastError?.localizedDescription ?? "未知错误")")
    }

    private static func downloadSingle(hub: SessionHub, url: URL, dest: URL, part: URL, stateFile: URL,
                                       cookie: String, size: Int64,
                                       progress: @escaping @Sendable (Int64) -> Void) async throws {
        let fm = FileManager.default
        var lastError: Error?
        for (idx, tier) in tiers(cookie: cookie).enumerated() {
            do {
                let request = makeRequest(url: url, tier: tier, cookie: cookie, range: nil)
                let (stream, http) = try await hub.stream(request: request)
                let status = http.statusCode
                DiagLog.log("单流档位\(idx)[\(tier.name)] HTTP \(status)")
                guard status == 200 || status == 206 else {
                    throw DownloadError.message("单流 HTTP \(status)")
                }
                fm.createFile(atPath: part.path, contents: nil)
                let handle = try FileHandle(forWritingTo: part)
                var got: Int64 = 0
                var buffer = Data()
                var lastReport = Date()
                for try await chunk in stream {
                    buffer.append(chunk)
                    got += Int64(chunk.count)
                    if buffer.count >= 256 * 1024 {
                        try handle.write(contentsOf: buffer)
                        buffer.removeAll(keepingCapacity: true)
                    }
                    if Date().timeIntervalSince(lastReport) > 0.5 {
                        lastReport = Date()
                        progress(got)
                    }
                }
                if !buffer.isEmpty { try handle.write(contentsOf: buffer) }
                try handle.close()
                if size > 0 && got != size {
                    throw DownloadError.message("单流下载大小不符：\(got) != \(size)")
                }
                if fm.fileExists(atPath: dest.path) { try fm.removeItem(at: dest) }
                try fm.moveItem(at: part, to: dest)
                try? fm.removeItem(at: stateFile)
                progress(got)
                return
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                lastError = error
                DiagLog.log("单流档位\(idx)失败：\(error.localizedDescription)")
            }
        }
        throw DownloadError.message("单流下载失败：\(lastError?.localizedDescription ?? "未知错误")")
    }

    actor ChunkStore {
        nonisolated let partURL: URL
        private let part: URL
        private let stateFile: URL
        private let size: Int64
        private let chunkSize: Int64
        private var done: Set<Int>
        private var inFlight: [Int: Int64] = [:]

        init(part: URL, stateFile: URL, size: Int64, chunkSize: Int64, done: Set<Int>) {
            self.part = part
            self.partURL = part
            self.stateFile = stateFile
            self.size = size
            self.chunkSize = chunkSize
            self.done = done
        }

        var totalBytes: Int64 {
            let doneBytes = done.reduce(Int64(0)) { sum, idx in
                let start = Int64(idx) * chunkSize
                return sum + (min(start + chunkSize, size) - start)
            }
            return doneBytes + inFlight.values.reduce(0, +)
        }

        func reportInFlight(chunk idx: Int, bytes: Int64) -> Int64 {
            inFlight[idx] = bytes
            return totalBytes
        }

        func clearInFlight(chunk idx: Int) {
            inFlight[idx] = nil
        }

        func markDone(chunk idx: Int) -> Int64 {
            done.insert(idx)
            inFlight[idx] = nil
            let state = State(size: size, chunkSize: chunkSize, done: done.sorted())
            if let encoded = try? JSONEncoder().encode(state) {
                try? encoded.write(to: stateFile, options: .atomic)
            }
            return totalBytes
        }
    }
}
