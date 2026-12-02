//
//  DebugLogger.swift
//  Kline
//
//  Created by 孙楚昆 on 2026/8/31.
//

import Foundation
import OSLog

/// 轻量调试日志器：把关键运行状态写入日志文件，供外部工具读取后做文本分析。
/// 同时也 os_log 输出，Xcode Console / Console.app 能直接看到。
/// Release 构建同样写入，方便装到真机后离线读取；写入开销极小。
///
/// 日志落点（2026-09-07 起统一写沙盒）：TrollStore 版（AppDataContainers 修复后）
/// 与 Xcode 沙盒版都写 `Documents/debug_log.txt`。TRAE 读取通道：
/// - TrollStore 版：`sandbox_cli.py get debug_log.txt <local>`（沙盒直连，需 Kline 前台）
///   ⚠️ 沙盒根**就是** Documents：带 `Documents/` 前缀会被拼成 Documents/Documents 而 404
/// - Xcode 签名版：`apps pull <bundle_id> Documents/debug_log.txt <local>`（house_arrest）
/// `nonisolated` + `@unchecked Sendable`：写入全部经内部串行队列串行化，
/// 需要在任意线程（HTTP 会话队列 / 同步队列）调用，故显式放开隔离。
nonisolated final class DebugLogger: @unchecked Sendable {
    static let shared = DebugLogger()

    /// 日志文件名（Documents 下）
    static let fileName = "debug_log.txt"

    /// 日志最大字节数，超过则截断重写，避免无限膨胀
    private let maxBytes = 1 << 20 // 1 MB

    private let queue = DispatchQueue(label: "com.sunck.Kline.debuglog")
    private let logURL: URL

    private init() {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        logURL = docs.appendingPathComponent(Self.fileName)
    }

    /// 追加写一行日志（串行写盘 + **同步**执行：闪退前的最后几行也必须落盘，排障取证用）
    func log(_ message: String) {
        queue.sync { [self] in
            let line = Self.timestamp() + " " + message + "\n"
            do {
                let data = Data(line.utf8)
                let handle = try FileHandle(forWritingTo: logURL)
                defer { try? handle.close() }
                handle.seekToEndOfFile()
                handle.write(data)
            } catch {
                // 文件不存在等：直接创建/覆盖
                try? Data(line.utf8).write(to: logURL, options: .atomic)
            }
            trimIfNeeded()
        }
        // 同时 os_log 输出（Xcode Console / Console.app 可见，不受 devicectl 限制）
        Self.oslogger.debug("\(message, privacy: .public)")
    }

    /// os_log Logger：Xcode Console / Console.app 可见，过滤 subsystem="com.sunck.Kline"
    private static let oslogger = Logger(subsystem: "com.sunck.Kline", category: "DebugLogger")

    /// 清空日志文件（只保留本次会话）
    func clear() {
        queue.async { [self] in
            try? Data().write(to: logURL, options: .atomic)
        }
    }

    /// 启动滚动：本次 debug_log.txt → debug_log.prev.txt（覆盖上一份「上次」），
    /// 当前日志清空重新开始——即「保上次、清上上次」，便于取证最近两次会话
    func rollOnLaunch() {
        queue.sync { [self] in
            guard FileManager.default.fileExists(atPath: logURL.path) else { return }
            let prev = logURL.deletingLastPathComponent().appendingPathComponent("debug_log.prev.txt")
            if FileManager.default.fileExists(atPath: prev.path) {
                try? FileManager.default.removeItem(at: prev)
            }
            try? FileManager.default.moveItem(at: logURL, to: prev)
        }
    }

    /// 超过上限时截断，避免日志无限增长
    private func trimIfNeeded() {
        let attrs = try? FileManager.default.attributesOfItem(atPath: logURL.path)
        let size = (attrs?[.size] as? NSNumber)?.intValue ?? 0
        guard size > maxBytes else { return }
        try? Data(("=== 日志超限已截断 ===\n").utf8).write(to: logURL, options: .atomic)
    }

    private static func timestamp() -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return f.string(from: Date())
    }
}
