import Foundation

/// 分享链接解析结果
struct ShareLink: Identifiable, Equatable {
    let id = UUID()
    var platform: Platform
    var url: String
    var extractCode: String?
}

enum Platform: String, CaseIterable {
    case baidu = "百度网盘"
    case unknown = "未知"
}

/// 百度网盘文件条目（MVP-1 由 xpan/share 接口填充）
struct BaiduFile: Identifiable, Equatable {
    var id: String { fsId }
    var fsId: String
    var name: String
    var path: String
    var size: Int64
    var isDirectory: Bool
    var modifiedAt: Date?
}

/// 下载任务（MVP-3 由分片下载器填充状态）
struct DownloadTaskItem: Identifiable, Equatable {
    let id = UUID()
    var fileName: String
    var totalBytes: Int64
    var downloadedBytes: Int64
    var state: State

    enum State: String {
        case waiting = "等待中"
        case downloading = "下载中"
        case paused = "已暂停"
        case finished = "已完成"
        case failed = "失败"
    }

    var progress: Double {
        guard totalBytes > 0 else { return 0 }
        return Double(downloadedBytes) / Double(totalBytes)
    }
}
