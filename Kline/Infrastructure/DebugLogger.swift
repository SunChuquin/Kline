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
    static var isFileLoggingEnabled: Bool {
        UserDefaults.standard.bool(forKey: fileLoggingEnabledKey)
    }

    /// 持久化写入开关（供配置界面调用）；由关→开时补一条开启记录，便于确认已生效
    static func setFileLoggingEnabled(_ enabled: Bool) {
        let wasEnabled = isFileLoggingEnabled
        UserDefaults.standard.set(enabled, forKey: fileLoggingEnabledKey)
        if enabled && !wasEnabled {
            shared.log("== 调试日志写入已开启 ==")
        }
    }

    /// 日志最大字节数，超过则截断重写，避免无限膨胀
    private let maxBytes = 1 << 20 // 1 MB

    private let queue = DispatchQueue(label: "com.sunck.Kline.debuglog")
    private let logURL: URL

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

    /// 清空日志文件（只保留本次会话）；开关关闭时跳过写操作
    func clear() {
        guard Self.isFileLoggingEnabled else { return }
        queue.async { [self] in
            try? Data().write(to: logURL, options: .atomic)
        }
    }

    /// 启动滚动：本次 debug_log.txt → debug_log.prev.txt（覆盖上一份「上次」），
    /// 当前日志清空重新开始——即「保上次、清上上次」，便于取证最近两次会话
    /// 开关关闭时跳过文件操作（保留上次日志不动）
    func rollOnLaunch() {
        guard Self.isFileLoggingEnabled else { return }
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
    static let chain6Key = "kline.debug.perf.chain6LiveScan"
    /// 持久化全量指标缓存总开关（默认关闭）：开启后才会执行全市场预热/磁盘缓存读写/智能更新
    static let fullMarketCacheKey = "kline.debug.perf.fullMarketCache"
    /// 图表指标两段式预热开关（默认开启）：
    /// 开启 = 先算可见窗口+50根快速上屏，再后台全历史替换；
    /// 关闭 = 不做预热，打开图表直接一次计算完整历史（首屏更慢但一开始就最准）。
    static let chartWarmupKey = "kline.debug.perf.chartWarmup"

    /// 读取布尔开关；未设置过默认 true（全部开启）
    private static func flag(_ key: String) -> Bool {
        (UserDefaults.standard.object(forKey: key) as? Bool) ?? true
    }

    /// 读取默认关闭的布尔开关
    private static func flagDefaultFalse(_ key: String) -> Bool {
        (UserDefaults.standard.object(forKey: key) as? Bool) ?? false
    }

    /// 链路 1：启动首屏预取（自选全分组主动预取 + 全市场预热 + 行缓存预取入口）
    static var chain1PrefetchEnabled: Bool { flag(chain1Key) }
    /// 链路 2：逐行 UI 刷新（每回写一只标的一次 objectWillChange；关闭后按批合并通知）
    static var chain2RowNotifyEnabled: Bool { flag(chain2Key) }
    /// 链路 3：Python 行情快照批次（含主线程 JSON 编解码；关闭后跳过快照计算）
    static var chain3SnapshotEnabled: Bool { flag(chain3Key) }
    /// 链路 4：启动引擎预热与未就绪首轮预取（关闭后跳过 tdx_eval 预热，且引擎就绪前不发起预取）
    static var chain4EngineWarmupEnabled: Bool { flag(chain4Key) }
    /// 链路 6：增量库启动全量指纹与统计扫描（关闭后仅用 size/mtime 快速指纹并跳过统计查询）
    static var chain6LiveScanEnabled: Bool { flag(chain6Key) }
    /// 持久化全量指标缓存总开关（默认关闭）：
    /// - 关闭：不启动全市场预热、不读写磁盘全量缓存、不做全市场智能更新；仅打开 K 线图时按需计算屏幕内标的；
    /// - 开启：启用原有全市场预热 + 沙盒磁盘全量缓存 + 配置变更智能更新。
    static var fullMarketCacheEnabled: Bool { flagDefaultFalse(fullMarketCacheKey) }
    /// 图表指标两段式预热开关（默认开启）；关闭后图表直接一次全历史计算
    static var chartWarmupEnabled: Bool { flag(chartWarmupKey) }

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
    @Published var chain6LiveScanEnabled: Bool {
        didSet { guard chain6LiveScanEnabled != oldValue else { return }
            DebugPerfSwitches.set(DebugPerfSwitches.chain6Key, chain6LiveScanEnabled) }
    }
    @Published var fullMarketCacheEnabled: Bool {
        didSet {
            guard fullMarketCacheEnabled != oldValue else { return }
            DebugPerfSwitches.set(DebugPerfSwitches.fullMarketCacheKey, fullMarketCacheEnabled)
            // 运行中开启：若启动时被跳过（hasStarted 仍为 false）则立即补起全市场预热
            if fullMarketCacheEnabled {
                FullMarketIndicatorWarmup.shared.startIfNeeded()
            }
        }
    }
    @Published var chartWarmupEnabled: Bool {
        didSet { guard chartWarmupEnabled != oldValue else { return }
            DebugPerfSwitches.set(DebugPerfSwitches.chartWarmupKey, chartWarmupEnabled) }
    }

    private init() {
        chain1PrefetchEnabled = DebugPerfSwitches.chain1PrefetchEnabled
        chain2RowNotifyEnabled = DebugPerfSwitches.chain2RowNotifyEnabled
        chain3SnapshotEnabled = DebugPerfSwitches.chain3SnapshotEnabled
        chain4EngineWarmupEnabled = DebugPerfSwitches.chain4EngineWarmupEnabled
        chain6LiveScanEnabled = DebugPerfSwitches.chain6LiveScanEnabled
        fullMarketCacheEnabled = DebugPerfSwitches.fullMarketCacheEnabled
        chartWarmupEnabled = DebugPerfSwitches.chartWarmupEnabled
    }
}
