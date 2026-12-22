//
//  TdxParserBenchView.swift
//  Kline
//
//  调试工具 →「通达信数据生成耗时测试」：
//  在设备端以隔离 root 子进程（opener --py + Python 引擎）运行 PyScripts/tdx_parser_bench.py，
//  测量 src/tdx_parser.py（设备端副本 PyScripts/tdx_parser_impl/tdx_parser.py）的
//  「首次生成（全量重建）」与「增量更新（原地事务）」执行时间。
//
//  - 数据源（hsjday.zip / gbbq.zip）由 Swift URLSession 下载到 Library/Caches/TdxParserBench/，
//    解压 / 过滤 / 建库 / 增量全部走 Python 解析器（与 PC 脚本同口径，仅去掉 pytdx 依赖等三处适配）
//  - Python 在独立子进程运行：不阻塞进程内引擎队列，崩溃/内存压力只影响子进程
//  - 进度由 Python 原子写 progress.json，本页每 0.5s 轮询；日志尾部同步展示
//  - 结果分别落盘 result_first.json / result_incremental.json，重进页面仍可对比
//

import SwiftUI
import Foundation
import Combine
import Darwin
import UIKit

// MARK: - 结果模型

struct TdxBenchResult {
    let mode: String
    let elapsedSec: Double
    let totalSec: Double
    let summary: [String: Double]
    let lines: [String]

    func num(_ key: String) -> Double? { summary[key] }
}

// MARK: - 模型（单例：关闭页面不丢运行状态）

final class TdxParserBenchModel: NSObject, ObservableObject {

    static let shared = TdxParserBenchModel()

    private let fm = FileManager.default
    private let ua = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0 Safari/537.36"

    // 工作目录：Library/Caches/TdxParserBench（下载/解压/建库产物较大，放缓存目录避免备份与 Files 暴露）
    let rootDir: URL = {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        return caches.appendingPathComponent("TdxParserBench", isDirectory: true)
    }()
    var hsjdayZipURL: URL { rootDir.appendingPathComponent("hsjday.zip") }
    var gbbqZipURL: URL { rootDir.appendingPathComponent("gbbq.zip") }
    var hsjdayDirURL: URL { rootDir.appendingPathComponent("hsjday", isDirectory: true) }
    var gbbqFileURL: URL { rootDir.appendingPathComponent("gbbq") }
    var dbURL: URL { rootDir.appendingPathComponent("tdx.db") }
    var dailyDbURL: URL { rootDir.appendingPathComponent("tdx_daily.db") }
    private var progressURL: URL { rootDir.appendingPathComponent("progress.json") }
    private var logURL: URL { rootDir.appendingPathComponent("bench.log") }
    private var stderrURL: URL { rootDir.appendingPathComponent("bench_stderr.log") }
    private var cancelFileURL: URL { rootDir.appendingPathComponent("cancel.flag") }
    private func resultURL(mode: String) -> URL { rootDir.appendingPathComponent("result_\(mode).json") }

    // MARK: 发布状态

    @Published var engineReady = false
    @Published var engineStatusText = "—"
    @Published var diskFreeBytes: Int64 = 0
    @Published var hsjdayZipSize: Int64 = 0
    @Published var gbbqZipSize: Int64 = 0
    @Published var hsjdayExtracted = false
    @Published var baselineText = "无"
    @Published var isBusy = false
    @Published var isDownloading = false
    @Published private(set) var runningMode = ""
    @Published var stageText = "空闲"
    @Published var cancelRequested = false
    @Published var progressValue: Double? = nil
    @Published var elapsedText = ""
    @Published var logLines: [String] = []
    @Published var firstResult: TdxBenchResult?
    @Published var incrementalResult: TdxBenchResult?
    @Published var errorText: String?

    // MARK: 运行态

    private var pollTimer: Timer?
    private var downloadTimer: Timer?
    private var downloadSession: URLSession?
    private var childPid: pid_t = 0
    private var childGoneAt: Date?
    private var runStartAt: Date?
    private var downloadedHsjdayThisSession = false
    /// 本次运行是否强制重新解压 hsjday.zip（App 侧刚重新下载 zip 时置 true）
    private var forceExtractNextRun = false
    private var lastProgressAt: Date?

    private override init() {
        super.init()
        refreshStatus()
    }

    // MARK: 状态刷新

    /// 运行期间禁止自动锁屏（长任务需保持前台且解锁，否则容器文件不可访问）
    private func setIdleTimerDisabled(_ disabled: Bool) {
        DispatchQueue.main.async {
            UIApplication.shared.isIdleTimerDisabled = disabled
        }
    }

    func refreshStatus() {
        let st = PythonEngineHost.shared.status()
        switch st {
        case .installed:
            engineReady = true
            let m = PythonEngineHost.shared.engineManifest()
            engineStatusText = m.map { "已安装（v\($0.engineVersion)）" } ?? "已安装"
        case .notInstalled:
            engineReady = false
            engineStatusText = "未安装（请用 TrollStore 安装 Engine.app）"
        case .versionMismatch(let v):
            engineReady = false
            engineStatusText = "版本不兼容（api=\(v)）"
        case .corrupted(let r):
            engineReady = false
            engineStatusText = "损坏（\(r)）"
        }
        diskFreeBytes = Self.freeDiskBytes()
        hsjdayZipSize = Self.fileSize(hsjdayZipURL)
        gbbqZipSize = Self.fileSize(gbbqZipURL)
        hsjdayExtracted = fm.fileExists(atPath: hsjdayDirURL.appendingPathComponent("sh/lday").path)
            || fm.fileExists(atPath: hsjdayDirURL.appendingPathComponent("sz/lday").path)
        if fm.fileExists(atPath: dbURL.path) && fm.fileExists(atPath: dailyDbURL.path) {
            baselineText = "已有（主库 \(Self.formatBytes(Double(Self.fileSize(dbURL)))) / 日线库 \(Self.formatBytes(Double(Self.fileSize(dailyDbURL))))）"
        } else {
            baselineText = "无（首次生成后建立）"
        }
        if !isBusy {
            loadCachedResults()
        }
    }

    private func loadCachedResults() {
        if firstResult == nil { firstResult = Self.parseResultFile(resultURL(mode: "first")) }
        if incrementalResult == nil { incrementalResult = Self.parseResultFile(resultURL(mode: "incremental")) }
    }

    var hasDataSources: Bool { hsjdayZipSize > 0 && gbbqZipSize > 0 }
    var hasBaseline: Bool { fm.fileExists(atPath: dbURL.path) && fm.fileExists(atPath: dailyDbURL.path) }

    // MARK: - 下载数据源

    func downloadDataSources(force: Bool = false) {
        guard !isBusy else { return }
        errorText = nil
        refreshStatus()
        let needHsj = force || hsjdayZipSize <= 0
        let needGbb = force || gbbqZipSize <= 0
        guard needHsj || needGbb else {
            stageText = "数据源已齐全"
            return
        }
        isBusy = true
        isDownloading = true
        setIdleTimerDisabled(true)
        progressValue = 0
        elapsedText = ""
        logLines = []
        downloadedHsjdayThisSession = false
        runStartAt = Date()
        try? fm.createDirectory(at: rootDir, withIntermediateDirectories: true)
        if needHsj {
            let url = URL(string: "https://data.tdx.com.cn/vipdoc/hsjday.zip")!
            startDownload(url: url, dest: hsjdayZipURL, label: "hsjday.zip") { [weak self] r in
                guard let self = self else { return }
                switch r {
                case .success:
                    self.downloadedHsjdayThisSession = true
                    self.forceExtractNextRun = true
                    self.refreshStatus()
                    self.downloadGbbqIfNeeded(needed: needGbb)
                case .failure(let e):
                    self.finishDownload(error: e)
                }
            }
        } else {
            downloadGbbqIfNeeded(needed: needGbb)
        }
    }

    private func downloadGbbqIfNeeded(needed: Bool) {
        guard needed else {
            finishDownload(error: nil)
            return
        }
        let url = URL(string: "https://www.tdx.com.cn/products/data/data/dbf/gbbq.zip")!
        startDownload(url: url, dest: gbbqZipURL, label: "gbbq.zip") { [weak self] r in
            switch r {
            case .success: self?.finishDownload(error: nil)
            case .failure(let e): self?.finishDownload(error: e)
            }
        }
    }

    private func finishDownload(error: String?) {
        setIdleTimerDisabled(false)
        isBusy = false
        isDownloading = false
        progressValue = nil
        elapsedText = ""
        if let e = error {
            errorText = e
            stageText = "下载失败"
        } else {
            stageText = "数据源已就绪"
            if downloadedHsjdayThisSession { forceExtractNextRun = true }
        }
        appendLogLine(error.map { "下载失败：" + $0 } ?? "数据源下载完成")
        refreshStatus()
    }

    private func startDownload(url: URL, dest: URL, label: String,
                               completion: @escaping (Result<Void, String>) -> Void) {
        try? fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 3600
        cfg.timeoutIntervalForResource = 7200
        let session = URLSession(configuration: cfg)
        downloadSession = session
        var req = URLRequest(url: url, timeoutInterval: 3600)
        req.setValue(ua, forHTTPHeaderField: "User-Agent")
        req.cachePolicy = .reloadIgnoringLocalCacheData
        let start = Date()
        DispatchQueue.main.async {
            self.stageText = "连接 \(label)…"
            self.progressValue = 0
        }
        let task = session.downloadTask(with: req) { [weak self] tmp, resp, err in
            session.finishTasksAndInvalidate()
            // 注意：URLSession 的临时文件在 completion handler 返回后即被系统删除，
            // 必须在当前线程同步 move/copy 到目标路径，不能丢给 main.async
            var failure: String?
            var movedSize: Int64 = 0
            if let err = err {
                failure = "\(label) 下载失败：\(err.localizedDescription)"
            } else {
                let status = (resp as? HTTPURLResponse)?.statusCode ?? -1
                if let tmp = tmp, (200..<300).contains(status) {
                    do {
                        let bfm = FileManager.default
                        if bfm.fileExists(atPath: dest.path) { try bfm.removeItem(at: dest) }
                        do {
                            try bfm.moveItem(at: tmp, to: dest)
                        } catch {
                            try bfm.copyItem(at: tmp, to: dest)
                            try? bfm.removeItem(at: tmp)
                        }
                        movedSize = Self.fileSize(dest)
                    } catch {
                        failure = "\(label) 落盘失败：\(error.localizedDescription)"
                    }
                } else {
                    failure = "\(label) HTTP \(status)"
                }
            }
            DispatchQueue.main.async {
                self?.downloadTimer?.invalidate()
                self?.downloadTimer = nil
                self?.downloadSession = nil
                if let e = failure {
                    completion(.failure(e))
                    return
                }
                self?.appendLogLine(String(format: "%@ 下载完成：%@（%.1fs）",
                                           label, Self.formatBytes(Double(movedSize)),
                                           Date().timeIntervalSince(start)))
                completion(.success(()))
            }
        }
        downloadTimer?.invalidate()
        downloadTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] t in
            guard let self = self else { t.invalidate(); return }
            let received = task.countOfBytesReceived
            let expected = task.countOfBytesExpectedToReceive
            let fraction = task.progress.fractionCompleted
            DispatchQueue.main.async {
                if expected > 0 {
                    self.stageText = String(format: "正在下载 %@：%@ / %@（%d%%）",
                                            label, Self.formatBytes(Double(received)),
                                            Self.formatBytes(Double(expected)),
                                            Int(min(100, max(0, fraction * 100))))
                } else {
                    self.stageText = "正在下载 \(label)…"
                }
                self.progressValue = fraction > 0 ? fraction : 0
                if let st = self.runStartAt {
                    self.elapsedText = String(format: "已用时 %.0f 秒", Date().timeIntervalSince(st))
                }
            }
            if task.state == .completed || task.state == .canceling { t.invalidate() }
        }
        task.resume()
    }

    // MARK: - 运行解析器

    func runBenchmark(mode: String) {
        guard !isBusy else { return }
        errorText = nil
        refreshStatus()
        guard engineReady else {
            errorText = "Python 引擎不可用：\(engineStatusText)"
            return
        }
        guard let loc = PythonEngineHost.shared.locateEngineDir(),
              let manifest = PythonEngineHost.shared.engineManifest() else {
            errorText = "引擎定位失败"
            return
        }
        let dylibPath = PythonEngineHost.resolve(loc.path, manifest.layout.dylib)
        let homePath = PythonEngineHost.resolve(loc.path, manifest.layout.home)
        let openerPath = Bundle.main.bundlePath + "/opener"
        guard fm.fileExists(atPath: openerPath) else {
            errorText = "opener 不存在（构建异常）"
            return
        }
        let scriptPath = Bundle.main.bundlePath + "/PyScripts/tdx_parser_bench.py"
        guard fm.fileExists(atPath: scriptPath) else {
            errorText = "缺少 PyScripts/tdx_parser_bench.py（构建异常）"
            return
        }
        guard hasDataSources else {
            errorText = "数据源缺失：请先点击「下载数据源」"
            return
        }
        if mode == "incremental" && !hasBaseline {
            errorText = "未找到增量基线：请先执行「首次生成」"
            return
        }
        let free = Self.freeDiskBytes()
        let needBytes: Int64 = mode == "first" ? 4 * 1024 * 1024 * 1024 : 100 * 1024 * 1024
        if free < needBytes {
            let hint = mode == "first" ? "首次生成至少约需 4 GB" : "增量更新至少约需 100 MB"
            errorText = String(format: "可用空间不足（剩余 %.1f GB，%@）",
                               Double(free) / 1_000_000_000, hint)
            return
        }

        isBusy = true
        isDownloading = false
        setIdleTimerDisabled(true)
        runningMode = mode
        childPid = 0
        childGoneAt = nil
        lastProgressAt = nil
        stageText = "准备启动子进程…"
        progressValue = nil
        elapsedText = "已用时 0 秒"
        cancelRequested = false
        logLines = []
        runStartAt = Date()
        try? fm.removeItem(at: cancelFileURL)
        try? fm.createDirectory(at: rootDir, withIntermediateDirectories: true)

        let inputPath = rootDir.appendingPathComponent("run_input_\(mode).json")
        let outPath = resultURL(mode: mode)
        let wrapperPath = rootDir.appendingPathComponent("run_script.py")
        for u in [outPath, progressURL, logURL, stderrURL] { try? fm.removeItem(at: u) }

        let input: [String: Any] = [
            "mode": mode,
            "work_dir": rootDir.path,
            "hsjday_zip": hsjdayZipURL.path,
            "hsjday_dir": hsjdayDirURL.path,
            "gbbq_zip": gbbqZipURL.path,
            "gbbq_path": gbbqFileURL.path,
            "db_path": dbURL.path,
            "daily_db_path": dailyDbURL.path,
            "force_extract": forceExtractNextRun,
            "progress_path": progressURL.path,
            "log_path": logURL.path,
            "cancel_path": cancelFileURL.path,
        ]
        forceExtractNextRun = false
        do {
            let data = try JSONSerialization.data(withJSONObject: input)
            try data.write(to: inputPath, options: .atomic)
        } catch {
            failRun("写入输入参数失败：\(error.localizedDescription)")
            return
        }
        let wrapper = Self.wrapperScript(scriptPath: scriptPath, inPath: inputPath.path,
                                         outPath: outPath.path)
        do {
            try wrapper.write(to: wrapperPath, atomically: true, encoding: .utf8)
        } catch {
            failRun("写入执行脚本失败：\(error.localizedDescription)")
            return
        }

        let spawned = RootRunner.spawnDetachedPID(executable: openerPath,
                                                  arguments: ["--py", dylibPath, homePath,
                                                              wrapperPath.path, outPath.path,
                                                              stderrURL.path])
        guard spawned.sr == 0 else {
            failRun("拉起 Python 子进程失败（sr=\(spawned.sr)）")
            return
        }
        childPid = spawned.pid
        appendLogLine(String(format: "%@启动：子进程 pid=%d",
                             mode == "first" ? "首次生成" : "增量更新", spawned.pid))
        pollTimer?.invalidate()
        pollTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            self?.pollRunning()
        }
    }

    private func pollRunning() {
        guard isBusy else { stopPolling(); return }
        let outPath = resultURL(mode: runningMode)
        // ① 输出文件就绪（wrapper 原子替换写入）
        if let data = fm.contents(atPath: outPath.path),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            finishRun(obj)
            return
        }
        // ② 进度文件
        if let data = fm.contents(atPath: progressURL.path),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            lastProgressAt = Date()
            if let stage = obj["stage"] as? String, !stage.isEmpty {
                stageText = stage
            }
            let total = (obj["total"] as? NSNumber)?.doubleValue ?? 0
            let current = (obj["current"] as? NSNumber)?.doubleValue ?? 0
            if total > 0 {
                progressValue = min(1, max(0, current / total))
            } else {
                progressValue = nil
            }
            if let lines = obj["lines"] as? [String] {
                logLines = lines
            }
        }
        if let st = runStartAt {
            elapsedText = String(format: "已用时 %.0f 秒", Date().timeIntervalSince(st))
        }
        // ③ 子进程存活检查（opener 退出但无输出文件 = 子进程异常退出）
        if childPid > 0 {
            let alive = kill(childPid, 0) == 0 || errno == EPERM
            if !alive {
                if childGoneAt == nil { childGoneAt = Date() }
                if let gone = childGoneAt, Date().timeIntervalSince(gone) > 1.5 {
                    // 再确认一次输出文件是否已落盘
                    if fm.fileExists(atPath: outPath.path) { return }
                    let tail = Self.tailText(stderrURL, maxChars: 800)
                    failRun("Python 子进程异常退出（pid=\(childPid)）"
                        + (tail.isEmpty ? "" : "\nstderr 尾部：\n" + tail))
                    return
                }
            } else {
                childGoneAt = nil
            }
        }
        // ④ 兜底超时（6 小时）
        if let st = runStartAt, Date().timeIntervalSince(st) > 6 * 3600 {
            failRun("运行超时（6 小时）")
        }
    }

    /// 请求取消当前运行：写 cancel.flag，Python 在解压/建库/增量循环内检查后抛错退出（事务自动回滚）
    func cancelRun() {
        guard isBusy && !isDownloading && !cancelRequested else { return }
        cancelRequested = true
        stageText = "正在取消…"
        try? "1".write(to: cancelFileURL, atomically: true, encoding: .utf8)
    }

    private func finishRun(_ obj: [String: Any]) {
        stopPolling()
        setIdleTimerDisabled(false)
        isBusy = false
        childPid = 0
        childGoneAt = nil
        runningMode = ""
        try? fm.removeItem(at: cancelFileURL)
        let wasCancelled = cancelRequested
        cancelRequested = false
        if (obj["ok"] as? Bool) == true {
            let result = Self.parseResultObject(obj)
            if result.mode == "incremental" {
                incrementalResult = result
            } else {
                firstResult = result
            }
            stageText = "完成"
            progressValue = 1.0
            elapsedText = String(format: "总耗时 %.1f 秒", result.elapsedSec)
            if !result.lines.isEmpty { logLines = result.lines }
        } else {
            let err = (obj["error"] as? String) ?? "未知错误"
            if let lines = obj["lines"] as? [String], !lines.isEmpty { logLines = lines }
            if wasCancelled || err.contains("用户已取消") {
                errorText = "已取消运行"
                stageText = "已取消"
            } else {
                errorText = err
                stageText = "失败"
            }
            progressValue = nil
        }
        refreshStatus()
    }

    private func failRun(_ message: String) {
        stopPolling()
        setIdleTimerDisabled(false)
        isBusy = false
        isDownloading = false
        childPid = 0
        childGoneAt = nil
        runningMode = ""
        cancelRequested = false
        try? fm.removeItem(at: cancelFileURL)
        stageText = "失败"
        progressValue = nil
        errorText = message
        appendLogLine(message)
    }

    private func stopPolling() {
        pollTimer?.invalidate()
        pollTimer = nil
    }

    // MARK: - 清理

    func cleanData() {
        guard !isBusy else { return }
        stopPolling()
        setIdleTimerDisabled(false)
        try? fm.removeItem(at: rootDir)
        firstResult = nil
        incrementalResult = nil
        errorText = nil
        logLines = []
        stageText = "空闲"
        progressValue = nil
        elapsedText = ""
        runningMode = ""
        cancelRequested = false
        forceExtractNextRun = false
        downloadedHsjdayThisSession = false
        refreshStatus()
    }

    private func appendLogLine(_ line: String) {
        DispatchQueue.main.async {
            self.logLines.append(line)
            if self.logLines.count > 200 {
                self.logLines.removeFirst(self.logLines.count - 200)
            }
        }
    }

    // MARK: - 工具

    private static func wrapperScript(scriptPath: String, inPath: String, outPath: String) -> String {
        func b64(_ s: String) -> String { Data(s.utf8).base64EncodedString() }
        return """
        import sys as _sys
        _sys.dont_write_bytecode = True
        import base64 as _b64, json as _j, traceback as _tb, os as _os
        __kline_out__ = _b64.b64decode('\(b64(outPath))').decode()
        __kline_in__ = _b64.b64decode('\(b64(inPath))').decode()
        __kline_script__ = _b64.b64decode('\(b64(scriptPath))').decode()
        _kres = {"ok": False, "error": "unreachable"}
        try:
            with open(__kline_in__, "r", encoding="utf-8") as _f:
                kline_input = _j.load(_f)
            with open(__kline_script__, "r", encoding="utf-8") as _f:
                _src = _f.read()
            _g = {"__name__": "__main__", "__file__": __kline_script__, "kline_input": kline_input}
            exec(compile(_src, __kline_script__, "exec"), _g)
            _kres = _g.get("kline_result")
            if not isinstance(_kres, dict):
                _kres = {"ok": False, "error": "脚本未定义 kline_result"}
        except BaseException:
            _kres = {"ok": False, "error": _tb.format_exc()}
        try:
            _tmp = __kline_out__ + ".tmp"
            with open(_tmp, "w", encoding="utf-8") as _f:
                _j.dump(_kres, _f, ensure_ascii=False)
            _os.replace(_tmp, __kline_out__)
        except BaseException:
            pass
        """
    }

    private static func parseResultFile(_ url: URL) -> TdxBenchResult? {
        guard let data = FM.contents(atPath: url.path),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              (obj["ok"] as? Bool) == true else { return nil }
        return parseResultObject(obj)
    }

    private static func parseResultObject(_ obj: [String: Any]) -> TdxBenchResult {
        let mode = (obj["mode"] as? String) ?? "first"
        let elapsed = (obj["elapsed_sec"] as? NSNumber)?.doubleValue ?? 0
        let total = (obj["total_sec"] as? NSNumber)?.doubleValue ?? elapsed
        var summary: [String: Double] = [:]
        if let raw = obj["summary"] as? [String: Any] {
            for (k, v) in raw {
                if let n = v as? NSNumber { summary[k] = n.doubleValue }
            }
        }
        let lines = (obj["lines"] as? [String]) ?? []
        return TdxBenchResult(mode: mode, elapsedSec: elapsed, totalSec: total,
                              summary: summary, lines: lines)
    }

    private static let FM = FileManager.default

    private static func fileSize(_ url: URL) -> Int64 {
        guard let attrs = try? FM.attributesOfItem(atPath: url.path),
              let n = attrs[.size] as? NSNumber else { return 0 }
        return n.int64Value
    }

    private static func freeDiskBytes() -> Int64 {
        guard let attrs = try? FM.attributesOfFileSystem(forPath: NSHomeDirectory()),
              let n = attrs[.systemFreeSize] as? NSNumber else { return 0 }
        return n.int64Value
    }

    static func formatBytes(_ bytes: Double) -> String {
        if bytes >= 1_000_000_000 {
            return String(format: "%.2f GB", bytes / 1_000_000_000)
        }
        if bytes >= 1_000_000 {
            return String(format: "%.1f MB", bytes / 1_000_000)
        }
        if bytes >= 1_000 {
            return String(format: "%.0f KB", bytes / 1_000)
        }
        return String(format: "%.0f B", bytes)
    }

    private static func tailText(_ url: URL, maxChars: Int) -> String {
        guard let data = FM.contents(atPath: url.path),
              let s = String(data: data, encoding: .utf8), !s.isEmpty else { return "" }
        return s.count > maxChars ? String(s.suffix(maxChars)) : s
    }
}

// MARK: - 页面

struct TdxParserBenchView: View {

    var onClose: () -> Void

    @ObservedObject private var model = TdxParserBenchModel.shared

    var body: some View {
        VStack(spacing: 0) {
            navBar
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    statusSection
                    actionSection
                    if model.isBusy || model.errorText != nil {
                        progressSection
                    }
                    if let r = model.firstResult {
                        resultSection(title: "首次生成结果", result: r, isIncremental: false)
                    }
                    if let r = model.incrementalResult {
                        resultSection(title: "增量更新结果", result: r, isIncremental: true)
                    }
                    outputSection
                }
                .padding()
            }
        }
        .background(AppColors.pageBackground.ignoresSafeArea())
        .ignoresSafeArea(.container, edges: .bottom)
        .onAppear { model.refreshStatus() }
    }

    // MARK: 导航栏（与 Python 引擎实验室同款）

    private var navBar: some View {
        HStack {
            Button(action: { onClose() }) {
                Image(systemName: "chevron.left")
                    .font(.system(size: 24))
            }
            .padding(.leading, 16)

            Text("通达信数据生成耗时测试")
                .font(.system(size: 22, weight: .bold))
                .lineLimit(1)
                .minimumScaleFactor(0.7)

            Spacer()
        }
        .background(AppColors.pageBackground)
        .frame(height: 56)
    }

    // MARK: 状态区

    private var statusSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("环境与数据源")
                .font(.system(size: 13, weight: .semibold))
                .foregroundColor(AppColors.textSecondary)

            VStack(spacing: 0) {
                Button(action: { model.refreshStatus() }) {
                    HStack(spacing: 10) {
                        Text("刷新状态")
                            .font(.system(size: 16))
                            .foregroundColor(AppColors.textPrimary)
                        Spacer(minLength: 12)
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 18))
                            .foregroundColor(AppColors.accent)
                            .frame(width: 24, height: 24)
                    }
                    .padding(.horizontal, 16)
                    .frame(height: 48)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(model.isBusy)

                Divider()
                infoRow(title: "Python 引擎",
                        value: model.engineStatusText,
                        valueColor: model.engineReady ? AppColors.statusSuccess : AppColors.statusError)
                Divider()
                infoRow(title: "磁盘可用空间",
                        value: TdxParserBenchModel.formatBytes(Double(model.diskFreeBytes)),
                        valueColor: model.diskFreeBytes < 4_000_000_000 ? AppColors.statusWarning : AppColors.textSecondary)
                Divider()
                infoRow(title: "hsjday.zip",
                        value: model.hsjdayZipSize > 0
                            ? TdxParserBenchModel.formatBytes(Double(model.hsjdayZipSize))
                            : "未下载",
                        valueColor: model.hsjdayZipSize > 0 ? AppColors.textSecondary : AppColors.statusWarning)
                Divider()
                infoRow(title: "gbbq.zip",
                        value: model.gbbqZipSize > 0
                            ? TdxParserBenchModel.formatBytes(Double(model.gbbqZipSize))
                            : "未下载",
                        valueColor: model.gbbqZipSize > 0 ? AppColors.textSecondary : AppColors.statusWarning)
                Divider()
                infoRow(title: "hsjday 解压目录",
                        value: model.hsjdayExtracted ? "已解压" : "未解压（首次生成时解压）")
                Divider()
                infoRow(title: "增量基线",
                        value: model.baselineText)
            }
            .background(AppColors.cardBackground)
            .cornerRadius(12)

            Text("解析在隔离的 root 子进程（opener --py + Python 引擎）中运行，不占用进程内引擎队列，崩溃只影响子进程。数据与结果位于 Library/Caches/TdxParserBench（可用「清理测试数据」删除）。首次生成需下载约 538 MB 数据源并解压/建库；运行期间已禁止自动锁屏，请保持 App 前台（设备端耗时可能较长）。")
                .font(.system(size: 12))
                .foregroundColor(AppColors.textSecondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 4)
                .padding(.top, 4)
        }
    }

    // MARK: 操作区

    private var actionSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("操作")
                .font(.system(size: 13, weight: .semibold))
                .foregroundColor(AppColors.textSecondary)

            VStack(spacing: 0) {
                let hasSrc = model.hasDataSources
                actionRow(title: hasSrc ? "重新下载数据源（保留基线，更新到最新）"
                                        : "下载数据源（hsjday.zip + gbbq.zip）",
                          systemImage: "arrow.down.circle",
                          enabled: !model.isBusy,
                          showSpinner: model.isDownloading) {
                    model.downloadDataSources(force: hasSrc)
                }
                Divider()
                actionRow(title: "首次生成（全量重建，先清旧库）",
                          systemImage: "1.circle",
                          enabled: !model.isBusy && model.engineReady && model.hasDataSources,
                          showSpinner: model.isBusy && model.runningMode == "first") {
                    model.runBenchmark(mode: "first")
                }
                Divider()
                actionRow(title: "增量更新（沿用旧库，原地事务）",
                          systemImage: "2.circle",
                          enabled: !model.isBusy && model.engineReady && model.hasDataSources && model.hasBaseline,
                          showSpinner: model.isBusy && model.runningMode == "incremental") {
                    model.runBenchmark(mode: "incremental")
                }
                Divider()
                actionRow(title: "清理测试数据（删除 TdxParserBench 目录）",
                          systemImage: "trash",
                          tint: AppColors.statusError,
                          enabled: !model.isBusy) {
                    model.cleanData()
                }
            }
            .background(AppColors.cardBackground)
            .cornerRadius(12)

            Text("说明：「增量更新」沿用当前 tdx.db + tdx_daily.db 基线重跑解析器。数据源未变化时走「全部不变」分支（扫描 + 指纹校验 + 事务提交）；若先「重新下载数据源」更新到最新交易日再点增量，则会包含尾部新增 bar 的追加写入。")
                .font(.system(size: 12))
                .foregroundColor(AppColors.textSecondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 4)
                .padding(.top, 4)
        }
    }

    // MARK: 进度 / 错误

    private var progressSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(model.isBusy ? "运行进度" : "错误")
                .font(.system(size: 13, weight: .semibold))
                .foregroundColor(AppColors.textSecondary)

            VStack(alignment: .leading, spacing: 10) {
                if model.isBusy {
                    HStack(spacing: 10) {
                        if let p = model.progressValue {
                            ProgressView(value: p)
                                .frame(maxWidth: 220)
                            Text("\(Int(p * 100))%")
                                .font(.system(size: 12, design: .monospaced))
                                .foregroundColor(AppColors.textSecondary)
                        } else {
                            ProgressView()
                        }
                        Spacer(minLength: 0)
                    }
                    Text(model.stageText)
                        .font(.system(size: 15))
                        .foregroundColor(AppColors.textPrimary)
                        .fixedSize(horizontal: false, vertical: true)
                    if !model.elapsedText.isEmpty {
                        Text(model.elapsedText)
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundColor(AppColors.textSecondary)
                    }
                    if !model.isDownloading {
                        Button(action: { model.cancelRun() }) {
                            Text(model.cancelRequested ? "正在取消…" : "取消运行")
                                .font(.system(size: 14))
                                .foregroundColor(model.cancelRequested ? AppColors.textTertiary : AppColors.statusError)
                                .padding(.horizontal, 12)
                                .frame(height: 36)
                                .background(AppColors.pageBackground)
                                .cornerRadius(8)
                        }
                        .buttonStyle(.plain)
                        .disabled(model.cancelRequested)
                    }
                }
                if let err = model.errorText, !err.isEmpty {
                    Text(err)
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundColor(AppColors.statusError)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(AppColors.cardBackground)
            .cornerRadius(12)
        }
    }

    // MARK: 结果区

    private func resultSection(title: String, result: TdxBenchResult, isIncremental: Bool) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.system(size: 13, weight: .semibold))
                .foregroundColor(AppColors.textSecondary)
            VStack(spacing: 0) {
                infoRow(title: "总耗时（解析器墙钟）",
                        value: String(format: "%.1f 秒", result.elapsedSec),
                        valueColor: AppColors.textPrimary)
                if !isIncremental, let v = result.num("extract_sec") {
                    Divider()
                    infoRow(title: "解压 hsjday.zip", value: String(format: "%.1f 秒", v))
                }
                if let v = result.num("gbbq_sec") {
                    Divider()
                    infoRow(title: "解析 gbbq 除权表", value: String(format: "%.1f 秒", v))
                }
                if let v = result.num("names_sec") {
                    Divider()
                    infoRow(title: "拉取腾讯名称", value: String(format: "%.2f 秒", v))
                }
                if !isIncremental {
                    if let v = result.num("build_sec") {
                        Divider()
                        infoRow(title: "建库耗时（脚本内统计）", value: String(format: "%.1f 秒", v))
                    }
                } else {
                    if let v = result.num("incremental_sec") {
                        Divider()
                        infoRow(title: "增量完成（脚本内统计）", value: String(format: "%.1f 秒", v))
                    }
                    if let j = result.num("judge_sec"), let c = result.num("commit_sec") {
                        Divider()
                        infoRow(title: "判定+写入 / 提交",
                                value: String(format: "%.1f 秒 / %.1f 秒", j, c))
                    }
                    if let u = result.num("unchanged") {
                        Divider()
                        infoRow(title: "不变 / 仅追加 / 全量重算 / 新增",
                                value: String(format: "%.0f / %.0f / %.0f / %.0f",
                                              u,
                                              result.num("appended") ?? 0,
                                              result.num("rewritten") ?? 0,
                                              result.num("added") ?? 0))
                    }
                    if let d = result.num("daily_rows_written") {
                        Divider()
                        infoRow(title: "日线写入 / 周期行写入",
                                value: String(format: "%.0f / %.0f 行",
                                              d, result.num("period_rows_written") ?? 0))
                    }
                }
                if let v = result.num("meta_count") {
                    Divider()
                    infoRow(title: "meta 标的数", value: String(format: "%.0f 只", v))
                }
                if let v = result.num("db_size") {
                    Divider()
                    infoRow(title: "主库 tdx.db", value: TdxParserBenchModel.formatBytes(v))
                }
                if let v = result.num("daily_db_size") {
                    Divider()
                    infoRow(title: "日线库 tdx_daily.db", value: TdxParserBenchModel.formatBytes(v))
                }
            }
            .background(AppColors.cardBackground)
            .cornerRadius(12)
        }
    }

    // MARK: 日志输出区

    private var outputSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("输出日志（尾部）")
                .font(.system(size: 13, weight: .semibold))
                .foregroundColor(AppColors.textSecondary)

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        if model.logLines.isEmpty {
                            Text("（暂无输出）")
                                .font(.system(size: 12, design: .monospaced))
                                .foregroundColor(AppColors.textTertiary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        ForEach(Array(model.logLines.enumerated()), id: \.offset) { index, line in
                            Text(line)
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundColor(AppColors.textSecondary)
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .id(index)
                        }
                    }
                    .padding(10)
                }
                .frame(maxHeight: 280)
                .background(AppColors.cardBackground)
                .cornerRadius(12)
                .onChange(of: model.logLines.count) { count in
                    proxy.scrollTo(max(0, count - 1), anchor: .bottom)
                }
            }
        }
    }

    // MARK: 通用行

    private func actionRow(title: String, systemImage: String,
                           tint: Color = AppColors.accent,
                           enabled: Bool,
                           showSpinner: Bool = false,
                           action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Text(title)
                    .font(.system(size: 16))
                    .foregroundColor(enabled ? AppColors.textPrimary : AppColors.textTertiary)
                Spacer(minLength: 12)
                if showSpinner {
                    ProgressView()
                        .frame(width: 24, height: 24)
                } else {
                    Image(systemName: systemImage)
                        .font(.system(size: 18))
                        .foregroundColor(enabled ? tint : AppColors.textTertiary)
                        .frame(width: 24, height: 24)
                }
            }
            .padding(.horizontal, 16)
            .frame(height: 48)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
    }

    private func infoRow(title: String, value: String,
                         valueColor: Color = AppColors.textSecondary) -> some View {
        HStack(spacing: 10) {
            Text(title)
                .font(.system(size: 16))
            Spacer(minLength: 12)
            Text(value)
                .font(.system(size: 15))
                .foregroundColor(valueColor)
                .lineLimit(2)
                .minimumScaleFactor(0.7)
                .multilineTextAlignment(.trailing)
        }
        .padding(.horizontal, 16)
        .frame(minHeight: 48)
    }
}
