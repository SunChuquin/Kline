//
//  DebugLogger.swift
//  Kline
//
//  Created by 孙楚昆 on 2026/8/31.
//

import Foundation
import OSLog
import Combine

/// 轻量调试日志器：把关键运行状态写入日志文件，供外部工具读取后做文本分析。
/// 同时也 os_log 输出，Xcode Console / Console.app 能直接看到。
///
/// 写入开关：个人中心 →「调试工具」→「写入调试日志」，持久化在 UserDefaults，
/// **默认关闭**。关闭时 `log` / `clear` / `rollOnLaunch` 直接返回，不做任何文件或 os_log
/// 写操作（零启动/预取热路径开销）；开启后保持原有同步落盘语义（闪退取证用）。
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

    /// 日志写入开关的 UserDefaults 键（默认关闭）
    static let fileLoggingEnabledKey = "kline.debug.fileLoggingEnabled"

    /// 是否开启调试日志写入（默认关闭；任意线程可安全读取）
    /// 热路径缓存：关闭时不读 UserDefaults，仅一次静态 Bool 读取（开关变化统一走 setFileLoggingEnabled）
    nonisolated(unsafe) private static var cachedFileLoggingEnabled: Bool =
        UserDefaults.standard.bool(forKey: fileLoggingEnabledKey)
    static var isFileLoggingEnabled: Bool {
        cachedFileLoggingEnabled
    }

    /// 持久化写入开关（供配置界面调用）；由关→开时补一条开启记录，便于确认已生效
    static func setFileLoggingEnabled(_ enabled: Bool) {
        let wasEnabled = cachedFileLoggingEnabled
        cachedFileLoggingEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: fileLoggingEnabledKey)
        if enabled && !wasEnabled {
            shared.log("== 调试日志写入已开启 ==")
        } else if !enabled && wasEnabled {
            // 关闭文件日志时释放常驻句柄（不阻塞调用线程）
            shared.queue.async { shared.closeHandle() }
        }
    }

    /// 日志最大字节数，超过则截断重写，避免无限膨胀
    private let maxBytes = 1 << 20 // 1 MB

    private let queue = DispatchQueue(label: "com.sunck.Kline.debuglog")
    private let logURL: URL
    /// 常驻追加句柄（仅 queue 上访问）：避免每行 open/seek/write/close
    private var fileHandle: FileHandle?
    /// 当前文件估算字节数（仅 queue 上访问）：替代每行 attributesOfItem stat
    private var currentSize: Int?

    private init() {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        logURL = docs.appendingPathComponent(Self.fileName)
    }

    /// 追加写一行日志（串行写盘 + **同步**执行：闪退前的最后几行也必须落盘，排障取证用）
    /// 开关关闭时不进行任何写操作。
    func log(_ message: String) {
        guard Self.isFileLoggingEnabled else { return }
        queue.sync { [self] in
            let line = Self.timestamp() + " " + message + "\n"
            let data = Data(line.utf8)
            if let h = ensureHandle() {
                h.write(data)
                currentSize = (currentSize ?? 0) + data.count
                trimIfNeeded()
            } else {
                try? data.write(to: logURL, options: .atomic)
                currentSize = data.count
            }
        }
        // 同时 os_log 输出（Xcode Console / Console.app 可见，不受 devicectl 限制）
        Self.oslogger.debug("\(message, privacy: .public)")
    }

    /// 获取/打开常驻追加句柄（仅 queue 上调用）
    private func ensureHandle() -> FileHandle? {
        if let h = fileHandle { return h }
        let fm = FileManager.default
        if !fm.fileExists(atPath: logURL.path) {
            fm.createFile(atPath: logURL.path, contents: nil)
        }
        guard let h = try? FileHandle(forWritingTo: logURL) else { return nil }
        h.seekToEndOfFile()
        currentSize = Int(h.offsetInFile)
        fileHandle = h
        return h
    }

    private func closeHandle() {
        try? fileHandle?.close()
        fileHandle = nil
    }

    /// os_log Logger：Xcode Console / Console.app 可见，过滤 subsystem="com.sunck.Kline"
    private static let oslogger = Logger(subsystem: "com.sunck.Kline", category: "DebugLogger")

    /// 清空日志文件（只保留本次会话）；开关关闭时跳过写操作
    func clear() {
        guard Self.isFileLoggingEnabled else { return }
        queue.async { [self] in
            closeHandle()
            try? Data().write(to: logURL, options: .atomic)
            currentSize = 0
        }
    }

    /// 启动滚动：本次 debug_log.txt → debug_log.prev.txt（覆盖上一份「上次」），
    /// 当前日志清空重新开始——即「保上次、清上上次」，便于取证最近两次会话
    /// 开关关闭时跳过文件操作（保留上次日志不动）
    func rollOnLaunch() {
        guard Self.isFileLoggingEnabled else { return }
        queue.sync { [self] in
            closeHandle()
            currentSize = nil
            guard FileManager.default.fileExists(atPath: logURL.path) else { return }
            let prev = logURL.deletingLastPathComponent().appendingPathComponent("debug_log.prev.txt")
            if FileManager.default.fileExists(atPath: prev.path) {
                try? FileManager.default.removeItem(at: prev)
            }
            try? FileManager.default.moveItem(at: logURL, to: prev)
        }
    }

    /// 超过上限时截断，避免日志无限增长（按累计字节数判断，不再每行 stat）
    private func trimIfNeeded() {
        guard (currentSize ?? 0) > maxBytes else { return }
        closeHandle()
        let reset = Data(("=== 日志超限已截断 ===\n").utf8)
        try? reset.write(to: logURL, options: .atomic)
        currentSize = reset.count
    }

    /// 复用的时间格式化器（仅 queue 串行访问）
    private static let timestampFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        f.locale = Locale(identifier: "en_US_POSIX")
        return f
    }()

    private static func timestamp() -> String {
        timestampFormatter.string(from: Date())
    }
}

// MARK: - 调试日志写入配置（个人中心 → 调试工具）

/// 调试日志写入开关的 UI 配置仓：`@Published` 供 SwiftUI 绑定，写入值经
/// `DebugLogger.setFileLoggingEnabled` 落 UserDefaults 并即时生效（`DebugLogger` 每次调用实时读开关）。
@MainActor
final class DebugLogConfigStore: ObservableObject {
    static let shared = DebugLogConfigStore()

    /// 是否开启调试日志写入（持久化，默认关闭）
    @Published var fileLoggingEnabled: Bool {
        didSet {
            guard fileLoggingEnabled != oldValue else { return }
            DebugLogger.setFileLoggingEnabled(fileLoggingEnabled)
        }
    }

    private init() {
        fileLoggingEnabled = DebugLogger.isFileLoggingEnabled
    }
}

// MARK: - 启动性能对比开关（个人中心 → 调试工具）

/// 启动卡顿排查用的链路开关（持久化，**默认全部开启** = 保持现行行为）。
/// 关闭某项即绕过对应链路，用于逐项对比定位瓶颈；涉及启动时序的开关**重启 App 后生效**。
nonisolated enum DebugPerfSwitches {
    static let chain1Key = "kline.debug.perf.chain1Prefetch"
    static let chain2Key = "kline.debug.perf.chain2RowNotify"
    static let chain3Key = "kline.debug.perf.chain3Snapshot"
    static let chain4Key = "kline.debug.perf.chain4EngineWarmup"

    /// 读取布尔开关；未设置过默认 true（全部开启）
    private static func flag(_ key: String) -> Bool {
        (UserDefaults.standard.object(forKey: key) as? Bool) ?? true
    }

    /// 链路 1：启动首屏预取（自选全分组主动预取 + 全市场预热 + 行缓存预取入口）
    static var chain1PrefetchEnabled: Bool { flag(chain1Key) }
    /// 链路 2：逐行 UI 刷新（每回写一只标的一次 objectWillChange；关闭后按批合并通知）
    static var chain2RowNotifyEnabled: Bool { flag(chain2Key) }
    /// 链路 3：Python 行情快照批次（含主线程 JSON 编解码；关闭后跳过快照计算）
    static var chain3SnapshotEnabled: Bool { flag(chain3Key) }
    /// 链路 4：启动引擎预热与未就绪首轮预取（关闭后跳过 tdx_eval 预热，且引擎就绪前不发起预取）
    static var chain4EngineWarmupEnabled: Bool { flag(chain4Key) }

    fileprivate static func set(_ key: String, _ value: Bool) {
        UserDefaults.standard.set(value, forKey: key)
    }
}

/// 性能对比开关的 UI 配置仓（与 `DebugPerfSwitches` 一一对应，@Published 驱动开关行）
@MainActor
final class DebugPerfConfigStore: ObservableObject {
    static let shared = DebugPerfConfigStore()

    @Published var chain1PrefetchEnabled: Bool {
        didSet { guard chain1PrefetchEnabled != oldValue else { return }
            DebugPerfSwitches.set(DebugPerfSwitches.chain1Key, chain1PrefetchEnabled) }
    }
    @Published var chain2RowNotifyEnabled: Bool {
        didSet { guard chain2RowNotifyEnabled != oldValue else { return }
            DebugPerfSwitches.set(DebugPerfSwitches.chain2Key, chain2RowNotifyEnabled) }
    }
    @Published var chain3SnapshotEnabled: Bool {
        didSet { guard chain3SnapshotEnabled != oldValue else { return }
            DebugPerfSwitches.set(DebugPerfSwitches.chain3Key, chain3SnapshotEnabled) }
    }
    @Published var chain4EngineWarmupEnabled: Bool {
        didSet { guard chain4EngineWarmupEnabled != oldValue else { return }
            DebugPerfSwitches.set(DebugPerfSwitches.chain4Key, chain4EngineWarmupEnabled) }
    }

    private init() {
        chain1PrefetchEnabled = DebugPerfSwitches.chain1PrefetchEnabled
        chain2RowNotifyEnabled = DebugPerfSwitches.chain2RowNotifyEnabled
        chain3SnapshotEnabled = DebugPerfSwitches.chain3SnapshotEnabled
        chain4EngineWarmupEnabled = DebugPerfSwitches.chain4EngineWarmupEnabled
    }
}
