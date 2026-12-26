import Foundation

/// 百度网盘接口层（MVP-1/2/3 实现）。
/// 链路对应上游 BaiduApi.kt / BaiduResolveRepository.kt：
/// share/verify 拿 sekey → xpan/share 列文件 → 转存临时目录 →
/// locatedownload 动态签名拿 CDN 直链 → 删除转存 → Range 分片下载。
/// MVP-0 仅定义接口，未实现的方法抛 notImplemented，不返回假数据。
protocol BaiduAPIProtocol {
    /// 校验提取码，返回 sekey（公共分享可返回 nil）
    func verifyShare(url: String, extractCode: String?) async throws -> String?
    /// 列出分享文件，path 为 "/" 表示根目录
    func listShareFiles(url: String, sekey: String?, path: String) async throws -> [BaiduFile]
    /// 转存并取 CDN 直链，返回后清理临时转存
    func resolveDownloadURL(file: BaiduFile) async throws -> URL
}

enum BaiduAPIError: Error, LocalizedError {
    case notImplemented(String)
    case notLoggedIn

    var errorDescription: String? {
        switch self {
        case .notImplemented(let name):
            return "\(name) 尚未实现（MVP-0 骨架）"
        case .notLoggedIn:
            return "尚未登录百度网盘账号"
        }
    }
}

struct BaiduAPIStub: BaiduAPIProtocol {
    func verifyShare(url: String, extractCode: String?) async throws -> String? {
        throw BaiduAPIError.notImplemented("提取码校验")
    }

    func listShareFiles(url: String, sekey: String?, path: String) async throws -> [BaiduFile] {
        throw BaiduAPIError.notImplemented("文件列表")
    }

    func resolveDownloadURL(file: BaiduFile) async throws -> URL {
        throw BaiduAPIError.notImplemented("取下载直链")
    }
}
