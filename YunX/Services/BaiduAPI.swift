import CryptoKit
import Foundation

/// 百度网盘接口层。分享解析/转存移植自开源云析 YunX 安卓版百度模块
/// （https://github.com/CYQawa/YunX，AGPL-3.0）；取链与下载改照
/// qjfoidnh/BaiduPCS-Go（Apache-2.0）普通用户逻辑：PCS locatedownload
/// （clienttype=17）+ netdisk UA + 单连接。链路：share/verify 拿 sekey →
/// xpan/share 列文件 → 转存临时目录 → PCS locatedownload 拿直链 → 删转存。
/// 只做明文 HTTPS CDN（encrypt=0），不做 P2P/Seed。
/// 使用非官方接口可能触发百度账号风控，风险自担。

enum BaiduAPIError: Error, LocalizedError {
    case message(String)
    case notLoggedIn

    var errorDescription: String? {
        switch self {
        case .message(let text): return text
        case .notLoggedIn: return "尚未登录百度网盘账号"
        }
    }
}

final class BaiduAPI: @unchecked Sendable {
    private(set) var cookie: String
    private let session: URLSession
    private var cachedBdstoken: String?
    private var cachedUid: String?
    private var cachedSk: Data? // nil=未取；空 Data=降级空 sk

    private static let uaWeb = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0.0.0 Safari/537.36"
    private static let uaNetdisk = "netdisk;12.24.6;piano;android-android;16;JSbridge4.4.0;jointBridge;1.1.0"
    private static let uaApp = "netdisk;13.15.4;piano;android-android;16;JSbridge4.4.0;jointBridge;1.1.0;"
    private static let appVersion = "13.15.4"
    private static let uaP2sp = "netdisk;P2SP;3.0.20.242;netdisk;8.9.7.101;PC;PC-Windows;10.0.19045;WindowsBaiduYunGuanJia"
    private static let appId = "250528"
    private static let tempDirName = "YunX临时转存"
    private static let psignSk = "P7Fs7XWt0G1G0ZqmSVAXfYqt4K87xWnz"
    private static let p2pSdkVersion = "3.0.20.242"
    private static let pageSize = 100
    private static let maxPages = 100
    private static let legacyRand = "5ed606e9da222cde0474cdf70eda884b"
    private static let legacyDevuid = "0F1E9FC2E084472DA5A61C4CF4C759AF"
    private static let legacyDeviceId = "348642637967375013"

    init(cookie: String) {
        self.cookie = CookieTools.sanitize(cookie)
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.timeoutIntervalForRequest = 30
        session = URLSession(configuration: config)
    }

    var isLoggedIn: Bool { CookieTools.isValid(cookie) }
    var bduss: String? { CookieTools.value(cookie, name: "BDUSS") }

    // MARK: - 基础工具

    /// 等价 Java URLEncoder.encode(value, UTF-8)：空格->+，保留 . - * _
    static func javaURLEncode(_ value: String) -> String {
        var out = ""
        for byte in value.utf8 {
            let ch = Character(UnicodeScalar(byte))
            if byte < 128 && (ch.isLetter || ch.isNumber || ".-*_".contains(ch)) {
                out.append(ch)
            } else if byte == 0x20 {
                out += "+"
            } else {
                out += String(format: "%%%02X", byte)
            }
        }
        return out
    }

    static func md5Hex(_ text: String) -> String {
        Insecure.MD5.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    static func sha1Hex(_ text: String) -> String {
        Insecure.SHA1.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private func jsonRequest(method: String, urlString: String, headers: [String: String], body: Data? = nil) async throws -> [String: Any] {
        guard let url = URL(string: urlString) else {
            throw BaiduAPIError.message("接口地址无效")
        }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.httpBody = body
        for (key, value) in headers { request.setValue(value, forHTTPHeaderField: key) }
        let (data, response) = try await session.data(for: request)
        guard let obj = try? JSONSerialization.jsonObject(with: data),
              let dict = obj as? [String: Any] else {
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            throw BaiduAPIError.message("响应解析失败（HTTP \(code)）")
        }
        return dict
    }

    private func headers(ua: String, referer: String? = nil, cookie override: String? = nil, extra: [String: String] = [:]) -> [String: String] {
        var h = ["User-Agent": ua]
        let c = override ?? cookie
        if !c.isEmpty { h["Cookie"] = c }
        if let referer { h["Referer"] = referer }
        for (k, v) in extra { h[k] = v }
        return h
    }

    private func check(_ json: [String: Any], fallback: String) throws {
        let errno = Self.intValue(json["errno"])
        if errno != 0 {
            let msg = Self.stringValue(json["err_msg"]) ?? Self.stringValue(json["show_msg"])
                ?? Self.stringValue(json["errmsg"]) ?? fallback
            let hint = errno == -6 ? "（登录态失效，请重新登录）"
                : errno == 2 ? "（网盘里已有同名文件，正在自动换目录重试；若仍失败请到百度网盘删掉「YunX临时转存」文件夹再试）" : ""
            throw BaiduAPIError.message("\(msg) (errno=\(errno))\(hint)")
        }
    }

    static func intValue(_ value: Any?) -> Int64 {
        if let n = value as? NSNumber { return n.int64Value }
        if let s = value as? String { return Int64(s) ?? 0 }
        return 0
    }

    static func stringValue(_ value: Any?) -> String? {
        if let s = value as? String { return s.isEmpty ? nil : s }
        if let n = value as? NSNumber { return n.stringValue }
        return nil
    }

    // MARK: - 账号

    private func templateVariable(fields: String) async -> [String: Any]? {
        let url = "https://pan.baidu.com/api/gettemplatevariable?clienttype=0&app_id=\(Self.appId)&web=1&fields=\(Self.javaURLEncode(fields))"
        guard let json = try? await jsonRequest(method: "GET", urlString: url, headers: headers(ua: Self.uaWeb)),
              Self.intValue(json["errno"]) == 0 else { return nil }
        return json["result"] as? [String: Any]
    }

    func fetchBdstoken() async -> String? {
        if let cachedBdstoken { return cachedBdstoken }
        let token = Self.stringValue(await templateVariable(fields: "[\"bdstoken\"]")?["bdstoken"])
        cachedBdstoken = token
        return token
    }

    func fetchUid() async -> String? {
        if let cachedUid { return cachedUid }
        let uid = Self.stringValue(await templateVariable(fields: "[\"uk\"]")?["uk"])?
            .trimmingCharacters(in: .whitespaces)
        if let uid, !uid.isEmpty, uid != "null" {
            cachedUid = uid
            return uid
        }
        return nil
    }

    /// 校验登录态是否有效，返回 uk
    func validateLogin() async throws -> String {
        guard isLoggedIn else { throw BaiduAPIError.notLoggedIn }
        guard let uid = await fetchUid() else {
            throw BaiduAPIError.message("登录态校验失败，请重新登录")
        }
        return uid
    }

    private func fetchUinfo() async -> String? {
        let body = Data("action=pc_uniyunguanjia_login&timestamp=\(Int(Date().timeIntervalSince1970))".utf8)
        let h = headers(ua: Self.uaWeb, extra: [
            "Content-Type": "application/x-www-form-urlencoded; charset=UTF-8",
            "X-Requested-With": "XMLHttpRequest"
        ])
        guard let json = try? await jsonRequest(method: "POST", urlString: "https://pan.baidu.com/api/report/user", headers: h, body: body),
              Self.intValue(json["errno"]) == 0 else { return nil }
        return Self.stringValue(json["uinfo"])
    }

    // MARK: - 签名纯计算（对齐上游 BaiduDownloadCrypto）

    static func rc4(_ data: Data, key: Data) -> Data {
        guard !key.isEmpty else { return Data() }
        var state = [UInt8](0...255)
        var j = 0
        let keyBytes = [UInt8](key)
        for i in 0..<256 {
            j = (j + Int(state[i]) + Int(keyBytes[i % keyBytes.count])) & 0xFF
            state.swapAt(i, j)
        }
        var out = Data(count: data.count)
        var i = 0
        j = 0
        for (idx, byte) in data.enumerated() {
            i = (i + 1) & 0xFF
            j = (j + Int(state[i])) & 0xFF
            state.swapAt(i, j)
            out[idx] = byte ^ state[(Int(state[i]) + Int(state[j])) & 0xFF]
        }
        return out
    }

    static func decodeUinfo(_ uinfo: String, uid: String) -> Data? {
        var clean = uinfo.components(separatedBy: .whitespacesAndNewlines).joined()
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let pad = (4 - clean.count % 4) % 4
        clean += String(repeating: "=", count: pad)
        guard let cipher = Data(base64Encoded: clean) else { return nil }
        return rc4(cipher, key: Data(uid.utf8))
    }

    static func makeRand(bduss: String, uid: String, sk: Data, timeS: Int, devuid: String) -> String {
        var material = Data(sha1Hex(bduss).utf8)
        material.append(Data(uid.utf8))
        material.append(sk)
        material.append(Data(String(timeS).utf8))
        material.append(Data(devuid.utf8))
        return Insecure.SHA1.hash(data: material).map { String(format: "%02x", $0) }.joined()
    }

    static func makePsign(params: [String: String]) -> String {
        let data = params.keys.sorted().filter { $0 != "psign" }.map { params[$0]! }.joined()
        return md5Hex(md5Hex(data) + psignSk)
    }

    func deviceIdentity() -> (devuid: String, deviceId: String) {
        let digest = SHA256.hash(data: Data("yunx|download|\(bduss ?? "")".utf8))
        let bytes = [UInt8](digest)
        let devuid = bytes.map { String(format: "%02X", $0) }.joined().prefix(32)
        var numeric: UInt64 = 0
        for b in bytes.prefix(8) { numeric = (numeric << 8) | UInt64(b) }
        numeric &= UInt64(Int64.max)
        return (String(devuid), String(max(numeric, 1)))
    }

    private func signingMaterial() async -> (uid: String, sk: Data)? {
        guard let uid = await fetchUid() else { return nil }
        if cachedSk == nil {
            if let uinfo = await fetchUinfo(), let sk = Self.decodeUinfo(uinfo, uid: uid) {
                cachedSk = sk
            } else {
                cachedSk = Data()
            }
        }
        return (uid, cachedSk ?? Data())
    }

    // MARK: - 分享解析

    /// POST /share/verify，返回 sekey(randsk，URL 编码形态)
    func verifyShare(surl: String, pwd: String) async throws -> String {
        let body = Data("pwd=\(Self.javaURLEncode(pwd))&vcode_str=&vcode=".utf8)
        let h = headers(ua: Self.uaWeb, referer: "https://pan.baidu.com/s/\(surl)",
                        extra: ["Content-Type": "application/x-www-form-urlencoded"])
        let json = try await jsonRequest(method: "POST",
                                         urlString: "https://pan.baidu.com/share/verify?surl=\(surl)",
                                         headers: h, body: body)
        try check(json, fallback: "提取码验证失败")
        guard let randsk = Self.stringValue(json["randsk"]) else {
            throw BaiduAPIError.message("未拿到分享密钥（randsk 为空）")
        }
        return randsk
    }

    private func listSharePage(surl: String, sekey: String, dirPath: String, page: Int) async throws -> ShareListResult {
        let isRoot = dirPath.isEmpty || dirPath == "/"
        var url = "https://pan.baidu.com/rest/2.0/xpan/share?method=list&shorturl=\(surl)&page=\(page)&num=\(Self.pageSize)&root=\(isRoot ? 1 : 0)&dir=\(Self.javaURLEncode(dirPath.isEmpty ? "/" : dirPath))"
        if !sekey.isEmpty { url += "&sekey=\(sekey)" }
        var cookieHeader = cookie
        if !sekey.isEmpty && !cookieHeader.contains("BDCLND=") {
            cookieHeader = cookieHeader.isEmpty ? "BDCLND=\(sekey)" : "\(cookieHeader); BDCLND=\(sekey)"
        }
        let h = headers(ua: Self.uaWeb, referer: "https://pan.baidu.com/s/\(surl)", cookie: cookieHeader)
        let json = try await jsonRequest(method: "GET", urlString: url, headers: h)
        let errno = Self.intValue(json["errno"])
        if errno != 0 {
            if sekey.isEmpty {
                if errno == -6 {
                    throw BaiduAPIError.message("该分享需要提取码，或需要登录后访问 (errno=-6)")
                }
                throw BaiduAPIError.message("该分享需要提取码 (errno=\(errno))")
            }
            try check(json, fallback: "获取分享列表失败")
        }
        var files: [BaiduFile] = []
        for item in (json["list"] as? [[String: Any]]) ?? [] {
            let isDir = Self.intValue(item["isdir"]) == 1 || Self.stringValue(item["isdir"]) == "1"
            let path = Self.stringValue(item["path"]) ?? ""
            let mtime = Self.intValue(item["server_mtime"])
            files.append(BaiduFile(
                fsId: isDir ? path : (Self.stringValue(item["fs_id"]) ?? ""),
                name: Self.stringValue(item["server_filename"]) ?? "",
                path: path,
                size: Self.intValue(item["size"]),
                isDirectory: isDir,
                modifiedAt: mtime > 0 ? Date(timeIntervalSince1970: TimeInterval(mtime)) : nil
            ))
        }
        let context = ShareContext(
            surl: surl,
            sekey: sekey,
            shareId: Self.stringValue(json["share_id"]) ?? "",
            uk: Self.stringValue(json["uk"]) ?? "",
            title: Self.stringValue(json["title"]) ?? ""
        )
        return ShareListResult(context: context, files: files)
    }

    /// 分页列全一个目录（每页 100，上限 100 页）
    func listShare(surl: String, sekey: String, dirPath: String = "/") async throws -> ShareListResult {
        var all: [BaiduFile] = []
        var result: ShareListResult?
        var page = 1
        while page <= Self.maxPages {
            let current = try await listSharePage(surl: surl, sekey: sekey, dirPath: dirPath, page: page)
            result = current
            all += current.files
            if current.files.count < Self.pageSize { break }
            page += 1
        }
        guard var final = result else { throw BaiduAPIError.message("获取分享列表失败") }
        final.files = all
        return final
    }

    // MARK: - 个人盘 / 转存

    private func listCloudPaths(dirPath: String) async throws -> [String] {
        var errors: [String] = []
        for app in [true, false] {
            do {
                return try await listCloud(dirPath: dirPath, app: app)
            } catch {
                errors.append(error.localizedDescription)
            }
        }
        throw BaiduAPIError.message(errors.joined(separator: "；"))
    }

    private func listCloud(dirPath: String, app: Bool) async throws -> [String] {
        var paths: [String] = []
        var seen = Set<String>()
        for page in 0..<Self.maxPages {
            let url: String
            let h: [String: String]
            if app {
                let uid = Self.md5Hex("yunx|" + (bduss ?? "")).uppercased() + "|0"
                url = "https://pan.baidu.com/api/list?clienttype=1&app_id=\(Self.appId)&version=\(Self.appVersion)&channel=&bdstoken=\(Self.md5Hex(bduss ?? ""))&devuid=\(uid)&cuid=\(uid)&apn_id=0_0&freeisp=0&queryfree=2&start=\(page * Self.pageSize)&limit=\(Self.pageSize)&preset=0&order=time&desc=1&dir=\(Self.javaURLEncode(dirPath))"
                h = headers(ua: Self.uaApp)
            } else {
                url = "https://pan.baidu.com/api/list?channel=chunlei&clienttype=0&app_id=\(Self.appId)&web=1&page=\(page + 1)&num=\(Self.pageSize)&order=time&desc=1&dir=\(Self.javaURLEncode(dirPath))"
                h = headers(ua: Self.uaWeb, referer: "https://pan.baidu.com/disk/main")
            }
            let json = try await jsonRequest(method: "GET", urlString: url, headers: h)
            try check(json, fallback: "列个人盘目录失败")
            guard let arr = json["list"] as? [[String: Any]] else {
                throw BaiduAPIError.message("个人盘列表响应不完整")
            }
            var fresh = 0
            for item in arr {
                let path = Self.stringValue(item["path"]) ?? ""
                let fid = Self.stringValue(item["fs_id"]) ?? path
                if fid.isEmpty || seen.contains(fid) { continue }
                seen.insert(fid)
                fresh += 1
                paths.append(path)
            }
            if arr.count < Self.pageSize || fresh == 0 { break }
        }
        return paths
    }

    private func createDir(path: String) async -> Bool {
        guard let bdstoken = await fetchBdstoken() else { return false }
        let body = Data("path=\(Self.javaURLEncode(path))&isdir=1&size&block_list=%5B%5D&method=post&dataType=json".utf8)
        let url = "https://pan.baidu.com/api/create?a=commit&channel=chunlei&web=1&app_id=\(Self.appId)&clienttype=0&bdstoken=\(bdstoken)"
        let h = headers(ua: Self.uaNetdisk, referer: "https://yun.baidu.com/disk/main",
                        extra: ["Content-Type": "application/x-www-form-urlencoded"])
        guard let json = try? await jsonRequest(method: "POST", urlString: url, headers: h, body: body) else { return false }
        return Self.intValue(json["errno"]) == 0
    }

    /// 每次取链用唯一临时目录，避免上次残留同名文件触发 errno=2
    private func ensureTempDir() async -> String {
        let stamp = Int(Date().timeIntervalSince1970)
        let rand = Int.random(in: 1000...9999)
        let dirPath = "/\(Self.tempDirName)-\(stamp)-\(rand)"
        if await createDir(path: dirPath) { return dirPath }
        // 建目录失败回退旧目录，并先清掉同名残留由调用方处理
        let legacy = "/\(Self.tempDirName)"
        let exists = (try? await listCloudPaths(dirPath: "/"))?.contains(legacy) ?? false
        if exists { return legacy }
        if await createDir(path: legacy) { return legacy }
        return "/"
    }

    /// 转存分享文件，返回 (新 fs_id, 新路径)
    private func transfer(context: ShareContext, fsId: String, toDir: String) async throws -> (String, String) {
        guard let bdstoken = await fetchBdstoken() else {
            throw BaiduAPIError.message("获取 bdstoken 失败（登录态可能失效）")
        }
        let url = "https://pan.baidu.com/share/transfer?shareid=\(context.shareId)&from=\(context.uk)&channel=chunlei&sekey=\(context.sekey)&ondup=newcopy&web=1&app_id=\(Self.appId)&bdstoken=\(bdstoken)&clienttype=0"
        let body = Data("fsidlist=%5B%22\(fsId)%22%5D&path=\(Self.javaURLEncode(toDir))".utf8)
        var cookieHeader = cookie
        if !cookieHeader.contains("BDCLND=") {
            cookieHeader += "; BDCLND=\(context.sekey)"
        }
        let h = headers(ua: Self.uaWeb, referer: "https://pan.baidu.com/s/", cookie: cookieHeader, extra: [
            "Origin": "https://pan.baidu.com",
            "Content-Type": "application/x-www-form-urlencoded; charset=UTF-8"
        ])
        let json = try await jsonRequest(method: "POST", urlString: url, headers: h, body: body)
        try check(json, fallback: "转存失败")
        let list = ((json["extra"] as? [String: Any])?["list"] as? [[String: Any]]) ?? []
        let first = list.first ?? [:]
        guard let newId = Self.stringValue(first["to_fs_id"]), !newId.isEmpty else {
            throw BaiduAPIError.message("转存未返回文件")
        }
        return (newId, Self.stringValue(first["to"]) ?? "\(toDir)/")
    }

    @discardableResult
    private func deleteFile(path: String) async -> Bool {
        guard let bdstoken = await fetchBdstoken() else { return false }
        let listJSON = (try? JSONSerialization.data(withJSONObject: [path]))
            .flatMap { String(data: $0, encoding: .utf8) } ?? "[]"
        let body = Data("filelist=\(Self.javaURLEncode(listJSON))".utf8)
        let url = "https://pan.baidu.com/api/filemanager?async=2&onnest=fail&opera=delete&bdstoken=\(bdstoken)&newVerify=1&clienttype=0&app_id=\(Self.appId)&web=1"
        let h = headers(ua: Self.uaNetdisk, referer: "https://yun.baidu.com/disk/main",
                        extra: ["Content-Type": "application/x-www-form-urlencoded; charset=UTF-8"])
        guard let json = try? await jsonRequest(method: "POST", urlString: url, headers: h, body: body) else { return false }
        return Self.intValue(json["errno"]) == 0
    }

    // MARK: - locatedownload（照 BaiduPCS-Go）

    /// BaiduPCS-Go netdisksign.DevUID：大写 MD5(BDUSS) + "|0"
    static func pcsDevUID(bduss: String) -> String {
        md5Hex(bduss).uppercased() + "|0"
    }

    /// BaiduPCS-Go netdisksign.LocateDownloadSign.Sign：
    /// rand = SHA1( SHA1hex(BDUSS) + uid + 固定串 + time + devuid )
    static func pcsRand(bduss: String, uid: String, timeS: Int, devuid: String) -> String {
        sha1Hex(sha1Hex(bduss) + uid + "ebrcUYiuxaZv2XGu7KIYKxUrqfnOfpDF" + String(timeS) + devuid)
    }

    /// PCS locatedownload，照 BaiduPCS-Go PrepareLocateDownload
    /// （baidupcs/prepare.go）：POST pcs.baidu.com/rest/2.0/pcs/file，
    /// clienttype=17、channel=0、apn_id=1_0，UA=NetdiskUA，Cookie 全量。
    /// 只取第一条明文直链（encrypt=0），跳过 nb.cache 无证书 host，
    /// 照 download_task_unit.go 的 DlinkPrefer=0 逻辑。不凑多 host 池。
    private func locateDownload(path: String) async throws -> [URL] {
        guard let bduss else {
            throw BaiduAPIError.message("缺少 BDUSS，无法签名下载")
        }
        guard let uid = await fetchUid() else {
            throw BaiduAPIError.message("获取 uid 失败（登录态可能失效），无法签名下载")
        }
        let timeS = Int(Date().timeIntervalSince1970)
        let devuid = Self.pcsDevUID(bduss: bduss)
        let rand = Self.pcsRand(bduss: bduss, uid: uid, timeS: timeS, devuid: devuid)
        let query = "ant=1&check_blue=1&es=1&esl=1&app_id=\(Self.appId)"
            + "&method=locatedownload&path=\(Self.javaURLEncode(path))"
            + "&ver=4.0&clienttype=17&channel=0&apn_id=1_0&freeisp=0&queryfree=0&use=0"
            + "&time=\(timeS)&rand=\(rand)&devuid=\(Self.javaURLEncode(devuid))&cuid=\(Self.javaURLEncode(devuid))"
        let h = headers(ua: ChunkDownloader.netdiskUA)
        DiagLog.log("取链方式=PCS locatedownload clienttype=17 UA=netdisk-P2SP")
        let json = try await jsonRequest(method: "POST",
                                         urlString: "https://pcs.baidu.com/rest/2.0/pcs/file?\(query)",
                                         headers: h)
        try check(json, fallback: "获取下载直链失败")
        let candidates = ((json["urls"] as? [[String: Any]]) ?? []).compactMap { item -> URL? in
            guard Self.intValue(item["encrypt"]) == 0,
                  let urlString = Self.stringValue(item["url"]) else { return nil }
            var url = URL(string: urlString)
            if url?.scheme == "http" {
                var comps = URLComponents(url: url!, resolvingAgainstBaseURL: false)
                comps?.scheme = "https"
                url = comps?.url
            }
            return url
        }
        guard let first = candidates.first(where: { !($0.host ?? "").hasPrefix("nb.cache") })
                ?? candidates.first else {
            throw BaiduAPIError.message("未拿到明文 CDN 直链")
        }
        DiagLog.log("取链成功 host=\(first.host ?? "?") 候选\(candidates.count)条，只用第一条单连接")
        return [first]
    }

    /// 转存临时目录 → PCS 取链一次 → 无论成败都删转存（直链自带签名，删后仍有效）。
    /// 照 BaiduPCS-Go 普通用户逻辑：一条直链、单连接，不多轮取链凑池。
    func resolveDownloadURLs(context: ShareContext, file: BaiduFile) async throws -> [URL] {
        guard isLoggedIn else { throw BaiduAPIError.notLoggedIn }
        var dirPath = await ensureTempDir()
        let newPath: String
        do {
            (_, newPath) = try await transfer(context: context, fsId: file.fsId, toDir: dirPath)
        } catch {
            // errno=2 同名冲突：删掉目标目录里同名残留，换唯一目录重试一次
            guard "\(error)".contains("errno=2") else { throw error }
            await deleteFile(path: "\(dirPath)/\(file.name)")
            dirPath = await ensureTempDir()
            (_, newPath) = try await transfer(context: context, fsId: file.fsId, toDir: dirPath)
        }
        do {
            let urls = try await locateDownload(path: newPath)
            await deleteFile(path: newPath)
            if dirPath != "/" {
                await deleteFile(path: dirPath) // 非空时服务端拒绝，不会误删
            }
            return urls
        } catch {
            await deleteFile(path: newPath)
            if dirPath != "/" { await deleteFile(path: dirPath) }
            throw error
        }
    }
}
