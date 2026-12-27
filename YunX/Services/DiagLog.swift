import Foundation
import SwiftUI

/// 诊断日志（脱敏：不记录 Cookie 与直链签名参数），可一键复制。
final class DiagLog: ObservableObject {
    static let shared = DiagLog()
    @Published private(set) var lines: [String] = []
    private let lock = NSLock()
    private var buffer: [String] = []

    private init() {}

    static func log(_ message: String) {
        shared.append(message)
    }

    private func append(_ message: String) {
        let fmt = DateFormatter()
        fmt.dateFormat = "HH:mm:ss"
        let line = "[\(fmt.string(from: Date()))] \(message)"
        lock.lock()
        buffer.append(line)
        if buffer.count > 500 { buffer.removeFirst(buffer.count - 500) }
        let snapshot = buffer
        lock.unlock()
        DispatchQueue.main.async { self.lines = snapshot }
    }

    var text: String {
        lock.lock(); defer { lock.unlock() }
        return buffer.joined(separator: "\n")
    }

    func clear() {
        lock.lock(); buffer = []; lock.unlock()
        DispatchQueue.main.async { self.lines = [] }
    }
}

struct DiagnosticsView: View {
    @ObservedObject private var log = DiagLog.shared
    @Environment(\.dismiss) private var dismiss
    @State private var copied = false

    var body: some View {
        NavigationStack {
            ScrollView {
                Text(log.lines.isEmpty ? "暂无日志" : log.lines.joined(separator: "\n"))
                    .font(.system(.caption, design: .monospaced))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding()
                    .textSelection(.enabled)
            }
            .navigationTitle("诊断日志")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("关闭") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button(copied ? "已复制" : "复制") {
                        UIPasteboard.general.string = log.text
                        copied = true
                    }
                }
            }
        }
    }
}
