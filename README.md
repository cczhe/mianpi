# 云析 YunX iOS 版

粘贴网盘分享链接，直接下载。MVP 先支持百度网盘。

## 出处与许可

本项目是开源项目「云析 YunX」的 iOS 移植版，协议逻辑源自上游：

- 安卓版：https://github.com/CYQawa/YunX
- Windows 桌面版：https://github.com/tidain/YunX-Desktop

本项目使用 **AGPL-3.0** 开源协议（见 LICENSE）。云析永远免费开源，任何收费版本均为诈骗。

> ⚠️ 不建议使用百度网盘，可能导致账号被风控。使用即表示自行承担账号风险。

## 当前状态（MVP-1 百度解析）

- [x] SwiftUI 工程骨架：链接输入/识别、文件列表、下载任务、账号页
- [x] 风控强制勾选弹窗
- [x] GitHub Actions 出未签名 IPA
- [x] 百度登录：WKWebView 检测 BDUSS + pan 域 STOKEN，存 Keychain；手动粘贴 Cookie 备选
- [x] 百度解析：share/verify、xpan/share 列表、文件夹下钻
- [x] 取链下载：转存临时目录、locatedownload 签名取直链、删转存
- [x] Range 分片下载（4MB 分片 4 路并发、进度/暂停/续传）到 App 文件目录
- [ ] 其他网盘（123/蓝奏/夸克等）后续扩展

百度链路未做 P2P/Seed，只走明文 HTTPS CDN。

## 构建

需要 macOS + Xcode。本仓库用 [XcodeGen](https://github.com/yonaskolb/XcodeGen) 生成工程：

```bash
brew install xcodegen
xcodegen generate
open YunX.xcodeproj
```

无 Mac 时走 GitHub Actions：推送到 main 或手动触发 workflow，
在 Actions 的 artifact 里下载 `YunX-unsigned.ipa`（未签名）。

## 签名安装

CI 产出的是**未签名 IPA**，不能直接安装。用你自己的签名软件
（证书/侧载工具）签名后安装到 iPhone。最低系统 iOS 17。

## 已知限制

- iOS 后台跑不了多路分片并发，长文件下载需保持 App 在前台。
- 百度接口基于抓包字段，百度改版可能失效，需跟随上游更新。
