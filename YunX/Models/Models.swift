import Foundation

/// 分享链接解析结果
struct ShareLink: Identifiable, Equatable {
    let id = UUID()
    var platform: Platform
    var url: String
    /// 百度 surl（不含开头 "1"，接口用）
    var surl: String
    var extractCode: String?
}

enum Platform: String, CaseIterable {
    case baidu = "百度网盘"
    case unknown = "未知"
}

/// 百度网盘文件条目（xpan/share 接口填充）
struct BaiduFile: Identifiable, Equatable, Hashable {
    var id: String { isDirectory ? path : fsId }
    var fsId: String
    var name: String
    var path: String
    var size: Int64
    var isDirectory: Bool
    var modifiedAt: Date?
}

/// 一次分享解析的上下文（列表下钻与取链共用）
struct ShareContext: Equatable, Hashable {
    var surl: String
    var sekey: String
    var shareId: String
    var uk: String
    var title: String
}

/// 分享目录列表结果
struct ShareListResult {
    var context: ShareContext
    var files: [BaiduFile]
}

/// 下载任务
struct DownloadTaskItem: Identifiable, Equatable {
    let id: UUID
    var fileName: String
    var totalBytes: Int64
    var downloadedBytes: Int64
    var speedBytesPerSecond: Double = 0
    var state: State
    var errorMessage: String?
    /// 本地落盘路径（Documents/YunXDownloads/…）
    var localPath: String
    /// 续传/重新取链所需上下文
    var file: BaiduFile
    var context: ShareContext

    enum State: String {
        case waiting = "等待中"
        case resolving = "解析直链中"
        case downloading = "下载中"
        case paused = "已暂停"
        case finished = "已完成"
        case failed = "失败"
    }

    var progress: Double {
        guard totalBytes > 0 else { return state == .finished ? 1 : 0 }
        return min(1, Double(downloadedBytes) / Double(totalBytes))
    }
}
