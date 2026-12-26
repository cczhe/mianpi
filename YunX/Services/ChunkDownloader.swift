import Foundation

/// Range 分片下载：4MB 分片、4 路并发、断点续传。
/// 状态存 dest.part + dest.part.json，暂停/杀 App 后可续。
/// 服务器忽略 Range（200）时回退单流整文件。
/// 注意 iOS 后台限制：多路分片只能前台跑，长文件需保持 App 前台。
enum ChunkDownloader {
    static let chunkSize: Int64 = 4 * 1024 * 1024
    static let concurrency = 4
    private static let uaP2sp = "netdisk;P2SP;3.0.20.242;netdisk;8.9.7.101;PC;PC-Windows;10.0.19045;WindowsBaiduYunGuanJia"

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
        } else {
            fm.createFile(atPath: part.path, contents: nil)
            let handle = try FileHandle(forWritingTo: part)
            try handle.truncate(atOffset: UInt64(size))
            try handle.close()
            done = []
        }

        let store = ChunkStore(part: part, stateFile: stateFile, size: size,
                               chunkSize: chunkSize, done: done)
        progress(await store.downloadedBytes)

        let todo = (0..<chunkCount).filter { !done.contains($0) }
        do {
            try await withThrowingTaskGroup(of: Void.self) { group in
                var iterator = todo.makeIterator()
                var running = 0
                while running < concurrency, let idx = iterator.next() {
                    group.addTask {
                        try await fetchChunk(idx, url: url, size: size, cookie: cookie,
                                             store: store, progress: progress)
                    }
                    running += 1
                }
                while try await group.next() != nil {
                    if let idx = iterator.next() {
                        group.addTask {
                            try await fetchChunk(idx, url: url, size: size, cookie: cookie,
                                                 store: store, progress: progress)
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
        progress(size)
    }

    private static func fetchChunk(_ idx: Int, url: URL, size: Int64, cookie: String,
                                   store: ChunkStore,
                                   progress: @escaping @Sendable (Int64) -> Void) async throws {
        let start = Int64(idx) * chunkSize
        let end = min(start + chunkSize, size) - 1
        var lastError: Error?
        for attempt in 0..<4 {
            try Task.checkCancellation()
            do {
                var request = URLRequest(url: url)
                request.setValue(uaP2sp, forHTTPHeaderField: "User-Agent")
                request.setValue("bytes=\(start)-\(end)", forHTTPHeaderField: "Range")
                if !cookie.isEmpty { request.setValue(cookie, forHTTPHeaderField: "Cookie") }
                request.timeoutInterval = 60
                let (data, response) = try await URLSession.shared.data(for: request)
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                if status == 200 { throw DownloadError.rangeIgnored }
                guard status == 206 else {
                    throw DownloadError.message("分片 HTTP \(status)")
                }
                guard Int64(data.count) == end - start + 1 else {
                    throw DownloadError.message("分片长度不符")
                }
                let downloaded = try await store.write(data, at: start, chunk: idx)
                progress(downloaded)
                return
            } catch is CancellationError {
                throw CancellationError()
            } catch DownloadError.rangeIgnored {
                throw DownloadError.rangeIgnored
            } catch {
                lastError = error
                if attempt < 3 {
                    try await Task.sleep(nanoseconds: UInt64(min(1 << attempt, 8)) * 1_000_000_000)
                }
            }
        }
        throw DownloadError.message("分片 \(idx) 下载失败：\(lastError?.localizedDescription ?? "未知错误")")
    }

    private static func downloadSingle(url: URL, dest: URL, part: URL, stateFile: URL,
                                       cookie: String, size: Int64,
                                       progress: @escaping @Sendable (Int64) -> Void) async throws {
        var request = URLRequest(url: url)
        request.setValue(uaP2sp, forHTTPHeaderField: "User-Agent")
        if !cookie.isEmpty { request.setValue(cookie, forHTTPHeaderField: "Cookie") }
        request.timeoutInterval = 120
        let (tempURL, _) = try await URLSession.shared.download(for: request)
        let fm = FileManager.default
        let got = ((try? fm.attributesOfItem(atPath: tempURL.path))?[.size] as? NSNumber)?.int64Value ?? 0
        if size > 0 && got != size {
            throw DownloadError.message("单流下载大小不符：\(got) != \(size)")
        }
        if fm.fileExists(atPath: dest.path) { try fm.removeItem(at: dest) }
        try fm.moveItem(at: tempURL, to: dest)
        try? fm.removeItem(at: part)
        try? fm.removeItem(at: stateFile)
        progress(got)
    }

    /// 分片落盘串行化：随机写 + 状态文件
    actor ChunkStore {
        private let part: URL
        private let stateFile: URL
        private let size: Int64
        private let chunkSize: Int64
        private var done: Set<Int>

        init(part: URL, stateFile: URL, size: Int64, chunkSize: Int64, done: Set<Int>) {
            self.part = part
            self.stateFile = stateFile
            self.size = size
            self.chunkSize = chunkSize
            self.done = done
        }

        var downloadedBytes: Int64 {
            done.reduce(0) { sum, idx in
                let start = Int64(idx) * chunkSize
                return sum + (min(start + chunkSize, size) - start)
            }
        }

        func write(_ data: Data, at offset: Int64, chunk idx: Int) throws -> Int64 {
            let handle = try FileHandle(forWritingTo: part)
            defer { try? handle.close() }
            try handle.seek(toOffset: UInt64(offset))
            try handle.write(contentsOf: data)
            done.insert(idx)
            let state = State(size: size, chunkSize: chunkSize, done: done.sorted())
            if let encoded = try? JSONEncoder().encode(state) {
                try? encoded.write(to: stateFile, options: .atomic)
            }
            return downloadedBytes
        }
    }
}
