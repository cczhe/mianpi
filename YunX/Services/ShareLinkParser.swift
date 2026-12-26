import Foundation

/// 分享链接解析：识别平台并自动匹配提取码。
/// 逻辑对应上游 ShareLinkParser.kt 百度部分，MVP 先支持百度。
enum ShareLinkParser {
    static func parse(_ text: String) -> ShareLink? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard let full = firstMatch(pattern: #"pan\.baidu\.com/s/(1[A-Za-z0-9_\-]+)"#, in: trimmed, group: 1) else {
            return nil
        }
        let surl = String(full.dropFirst()) // 去掉开头 "1"，接口用
        return ShareLink(
            platform: .baidu,
            url: "https://pan.baidu.com/s/\(full)",
            surl: surl,
            extractCode: extractCode(in: trimmed)
        )
    }

    /// 匹配 pwd=xxxx 或「提取码/访问码/密码: xxxx」文案
    static func extractCode(in text: String) -> String? {
        if let code = firstMatch(pattern: #"[?&]pwd=([A-Za-z0-9]+)"#, in: text, group: 1) {
            return code
        }
        return firstMatch(pattern: #"(?:提取码|访问码|密码)[：:]\s*([A-Za-z0-9]{4,8})"#, in: text, group: 1)
    }

    private static func firstMatch(pattern: String, in text: String, group: Int = 0) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return nil }
        let range = NSRange(text.startIndex..., in: text)
        guard let match = regex.firstMatch(in: text, range: range),
              match.numberOfRanges > group,
              let matchRange = Range(match.range(at: group), in: text) else { return nil }
        return String(text[matchRange])
    }
}
