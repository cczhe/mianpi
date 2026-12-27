import Foundation

/// Range 分片下载：1MB 分片、4 路并发、流式计数、断点续传。
/// 下载前 1 字节 Range 探测选请求头档位；15 秒无字节看门狗换档重试；
/// 服务器忽略 Range（200）时回退单流流式。进度含在途字节。
/// 注意 iOS 后台限制：多路分片只能前台跑，长文件需保持 App 前台。
enum ChunkDownloader {
    static let chunkSize: Int64 = 1 * 1024 * 1024
    static let concurrency = 4
    private static let uaP2sp = "netdisk;P2SP;3.0.20.242;netdisk;8.9.7.101;PC;PC-Windows;10.0.19045;WindowsBaiduYunGuanJia"
    private static let uaWeb = "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1"

    /// 请求头档位：依次尝试，通了用哪档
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
        request.timeoutInterval = 15 // 15 秒无数据即超时（看门狗）
        return request
    }

    /// 1 字节探测：返回可用档位下标；200 表示忽略 Range
    private static func probe(url: URL, cookie: String) async throws -> Int {
        let host = url.host ?? "?"
        DiagLog.log("探测直链 host=\(host)")
        var lastStatus = 0
        for (idx, tier) in tiers(cookie: cookie).enumerated() {
            do {
                let request = makeRequest(url: url, tier: tier, cookie: cookie, range: "bytes=0-0")
                let (stream, http, session) = try await stream(request: request)
                defer { session.invalidateAndCancel() }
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

    static func download(url: URL, dest: URL, size: Int64, cookie: String,
                         progress: @escaping @Sendable (Int64) -> Void) async throws {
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

        let tierIndex: Int
        do {
            tierIndex = try await probe(url: url, cookie: cookie)
        } catch DownloadError.rangeIgnored {
            DiagLog.log("服务器忽略 Range，回退单流")
            try await downloadSingle(url: url, dest: dest, part: part, stateFile: stateFile,
                                     cookie: cookie, size: size, progress: progress)
            return
        }
        guard size > 0 else {
            try await downloadSingle(url: url, dest: dest, part: part, stateFile: stateFile,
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
        do {
            try await withThrowingTaskGroup(of: Void.self) { group in
                var iterator = todo.makeIterator()
                var running = 0
                while running < concurrency, let idx = iterator.next() {
                    group.addTask {
                        try await fetchChunk(idx, url: url, size: size, cookie: cookie,
                                             startTier: tierIndex, store: store, progress: progress)
                    }
                    running += 1
                }
                while try await group.next() != nil {
                    if let idx = iterator.next() {
                        group.addTask {
                            try await fetchChunk(idx, url: url, size: size, cookie: cookie,
                                                 startTier: tierIndex, store: store, progress: progress)
                        }
                    }
                }
            }
        } catch DownloadError.rangeIgnored {
            try await downloadSingle(url: url, dest: dest, part: part, stateFile: stateFile,
                                     cookie: cookie, size: size, progress: progress)
            return
        }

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

    private static func fetchChunk(_ idx: Int, url: URL, size: Int64, cookie: String,
                                   startTier: Int, store: ChunkStore,
                                   progress: @escaping @Sendable (Int64) -> Void) async throws {
        let start = Int64(idx) * chunkSize
        let end = min(start + chunkSize, size) - 1
        let expected = end - start + 1
        let allTiers = tiers(cookie: cookie)
        var lastError: Error?
        // 尝试顺序：探测通的档位优先，失败换档
        let order = [startTier] + (0..<allTiers.count).filter { $0 != startTier }
        for attempt in 0..<6 {
            try Task.checkCancellation()
            let tier = allTiers[order[attempt % order.count]]
            do {
                let request = makeRequest(url: url, tier: tier, cookie: cookie,
                                          range: "bytes=\(start)-\(end)")
                let (stream, http, session) = try await stream(request: request)
                defer { session.finishTasksAndInvalidate() }
                let status = http.statusCode
                if status == 200 { throw DownloadError.rangeIgnored }
                guard status == 206 else {
                    throw DownloadError.message("分片 HTTP \(status)")
                }
                var data = Data()
                data.reserveCapacity(Int(expected))
                var lastReport = Date()
                for try await chunk in stream {
                    data.append(chunk)
                    if Date().timeIntervalSince(lastReport) > 0.5 {
                        lastReport = Date()
                        progress(await store.reportInFlight(chunk: idx, bytes: Int64(data.count)))
                    }
                }
                guard Int64(data.count) == expected else {
                    throw DownloadError.message("分片长度不符 \(data.count)/\(expected)")
                }
                progress(try await store.write(data, at: start, chunk: idx))
                return
            } catch is CancellationError {
                await store.clearInFlight(chunk: idx)
                throw CancellationError()
            } catch DownloadError.rangeIgnored {
                await store.clearInFlight(chunk: idx)
                throw DownloadError.rangeIgnored
            } catch {
                await store.clearInFlight(chunk: idx)
                lastError = error
                DiagLog.log("分片\(idx) 第\(attempt + 1)次失败[\(tier.name)]：\(error.localizedDescription)")
                if attempt < 5 {
                    try await Task.sleep(nanoseconds: UInt64(min(1 << attempt, 8)) * 1_000_000_000)
                }
            }
        }
        throw DownloadError.message("分片 \(idx) 下载失败：\(lastError?.localizedDescription ?? "未知错误")")
    }

    private static func downloadSingle(url: URL, dest: URL, part: URL, stateFile: URL,
                                       cookie: String, size: Int64,
                                       progress: @escaping @Sendable (Int64) -> Void) async throws {
        let fm = FileManager.default
        var lastError: Error?
        for (idx, tier) in tiers(cookie: cookie).enumerated() {
            do {
                let request = makeRequest(url: url, tier: tier, cookie: cookie, range: nil)
                let (stream, http, session) = try await stream(request: request)
                defer { session.finishTasksAndInvalidate() }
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


    /// URLSession 流式 Data 块（避免逐字节迭代）
    final class StreamDelegate: NSObject, URLSessionDataDelegate {
        var continuation: AsyncThrowingStream<Data, Error>.Continuation?
        var responseContinuation: CheckedContinuation<HTTPURLResponse, Error>?
        var statusCode = 0
        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                        didReceive response: URLResponse,
                        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
            let http = response as? HTTPURLResponse
            statusCode = http?.statusCode ?? 0
            if let http { responseContinuation?.resume(returning: http) }
            responseContinuation = nil
            completionHandler(.allow)
        }
        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            continuation?.yield(data)
        }
        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            if let error {
                if responseContinuation != nil {
                    responseContinuation?.resume(throwing: error); responseContinuation = nil
                }
                continuation?.finish(throwing: error)
            } else {
                continuation?.finish()
            }
        }
    }

    static func stream(request: URLRequest) async throws -> (AsyncThrowingStream<Data, Error>, HTTPURLResponse, URLSession) {
        let delegate = StreamDelegate()
        let session = URLSession(configuration: .default, delegate: delegate, delegateQueue: nil)
        let stream = AsyncThrowingStream<Data, Error> { cont in
            delegate.continuation = cont
            cont.onTermination = { _ in session.invalidateAndCancel() }
        }
        let task = session.dataTask(with: request)
        let response: HTTPURLResponse = try await withCheckedThrowingContinuation { cont in
            delegate.responseContinuation = cont
            task.resume()
        }
        return (stream, response, session)
    }

    /// 分片落盘串行化：随机写 + 状态文件 + 在途字节
    actor ChunkStore {
        private let part: URL
        private let stateFile: URL
        private let size: Int64
        private let chunkSize: Int64
        private var done: Set<Int>
        private var inFlight: [Int: Int64] = [:]

        init(part: URL, stateFile: URL, size: Int64, chunkSize: Int64, done: Set<Int>) {
            self.part = part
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

        func write(_ data: Data, at offset: Int64, chunk idx: Int) throws -> Int64 {
            let handle = try FileHandle(forWritingTo: part)
            defer { try? handle.close() }
            try handle.seek(toOffset: UInt64(offset))
            try handle.write(contentsOf: data)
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
