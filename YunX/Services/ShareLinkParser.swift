import Foundation

/// 分享链接解析：识别平台并自动匹配提取码。
/// 逻辑对应上游 ShareLinkParser.kt，MVP 先支持百度。
enum ShareLinkParser {
    static func parse(_ text: String) -> ShareLink? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        if let url = firstMatch(pattern: #"https?://pan\.baidu\.com/s/[A-Za-z0-9_\-]+"#, in: trimmed) {
            return ShareLink(platform: .baidu, url: url, extractCode: extractCode(in: trimmed))
        }
        return nil
    }

    /// 匹配 pwd=xxxx 或「提取码: xxxx」文案
    static func extractCode(in text: String) -> String? {
        if let code = firstMatch(pattern: #"(?:pwd=|提取码[:：\s]*)([A-Za-z0-9]{4})"#, in: text, group: 1) {
            return code
        }
        return nil
    }

    private static func firstMatch(pattern: String, in text: String, group: Int = 0) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let range = NSRange(text.startIndex..., in: text)
        guard let match = regex.firstMatch(in: text, range: range),
              let matchRange = Range(match.range(at: group), in: text) else { return nil }
        return String(text[matchRange])
    }
}
