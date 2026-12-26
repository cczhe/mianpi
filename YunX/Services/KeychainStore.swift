import Foundation
import Security

/// 百度登录凭证存 iOS 钥匙串，不落明文文件、不上传任何服务器。
enum KeychainStore {
    private static let service = "com.yunx.ios.baidu"
    private static let account = "cookie"

    static func saveCookie(_ cookie: String) {
        let data = Data(cookie.utf8)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(query as CFDictionary)
        var add = query
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(add as CFDictionary, nil)
    }

    static func loadCookie() -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func deleteCookie() {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(query as CFDictionary)
    }
}

/// Cookie 清洗与校验（对齐上游 sanitizeCookie）。
enum CookieTools {
    static func sanitize(_ raw: String) -> String {
        var body = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if body.lowercased().hasPrefix("cookie:") {
            body = String(body.dropFirst("cookie:".count)).trimmingCharacters(in: .whitespaces)
        }
        var entries: [String: String] = [:]
        for part in body.components(separatedBy: CharacterSet(charactersIn: ";\r\n")) {
            let item = part.trimmingCharacters(in: .whitespaces)
            guard let eq = item.firstIndex(of: "="), eq != item.startIndex else { continue }
            let name = String(item[..<eq]).trimmingCharacters(in: .whitespaces)
            let value = String(item[item.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty, !value.isEmpty,
                  value.lowercased() != "undefined", value.lowercased() != "null",
                  name.range(of: #"^[A-Za-z0-9!#$%&'*+\-.^_`|~]+$"#, options: .regularExpression) != nil,
                  value.unicodeScalars.allSatisfy({ $0.value >= 0x20 && $0.value != 0x7F })
            else { continue }
            if entries[name] == nil { entries[name] = value }
        }
        return entries.keys.sorted().map { "\($0)=\(entries[$0]!)" }.joined(separator: "; ")
    }

    static func value(_ cookie: String, name: String) -> String? {
        for part in cookie.components(separatedBy: ";") {
            let item = part.trimmingCharacters(in: .whitespaces)
            if item.hasPrefix(name + "=") {
                return String(item.dropFirst(name.count + 1))
            }
        }
        return nil
    }

    /// 登录态最小形态：BDUSS + STOKEN
    static func isValid(_ cookie: String) -> Bool {
        let cleaned = sanitize(cookie)
        return value(cleaned, name: "BDUSS") != nil && value(cleaned, name: "STOKEN") != nil
    }
}
