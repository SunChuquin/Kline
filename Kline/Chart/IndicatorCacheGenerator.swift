//
//  IndicatorCacheGenerator.swift
//  Kline
//
//  指标缓存生成专用入口（仅启动参数 `-kline-generate-indicator-cache` 触发，正常启动无副作用）。
//  供 scripts/cnb_indicator_cache_pipeline.py 在模拟器上固定流程：
//  确认主库已更新 → 重置默认指标配置 → 全市场 × 全周期全量计算 → 写 Documents/IndicatorCache
//  → 写 Documents/indicator_cache_generation.json 状态供脚本判定完成 → 脚本分片上传 CNB。
//
//  正常 App 启动不会执行本类逻辑（不恢复用户侧全市场预热/持久化缓存开关）。
//

import Foundation

@MainActor
final class IndicatorCacheGenerator {
    static let shared = IndicatorCacheGenerator()
    static let launchArgument = "-kline-generate-indicator-cache"

    private static let statusFileName = "indicator_cache_generation.json"
    private static let logFileName = "indicator_cache_generation.log"

    private var started = false

    private init() {}

    /// 由 KlineApp.init 调用：仅当带生成参数时启动；否则立即返回。
    func runIfRequested() {
        guard ProcessInfo.processInfo.arguments.contains(Self.launchArgument) else { return }
        guard !started else { return }
        started = true
        resetStatusFile()
        appendLog("检测到 \(Self.launchArgument)，开始生成指标缓存")
        Task { @MainActor in
            await run()
        }
    }

    private func run() async {
        writeStatus(["status": "waiting", "success": false])
        // 1) 等主库与 Python 引擎就绪（最多 180s）
        let waitStart = Date()
        while !DatabaseManager.shared.isLoaded || !PythonEngineHost.shared.isLoaded {
            if Date().timeIntervalSince(waitStart) > 180 {
                fail("等待主库/引擎就绪超时（dbLoaded=\(DatabaseManager.shared.isLoaded) engineLoaded=\(PythonEngineHost.shared.isLoaded)）")
                return
            }
            try? await Task.sleep(nanoseconds: 300_000_000)
        }
        appendLog("主库与引擎就绪")

        // 2) 重置默认指标配置，并等模板校准完成（最多 5s）
        ChartConfigStore.shared.resetToDefaultsForCacheGeneration()
        _ = SystemIndicatorStore.shared
        let calStart = Date()
        while SystemIndicatorStore.shared.isCalibrationInFlight, Date().timeIntervalSince(calStart) < 5 {
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        appendLog("已重置默认指标配置（MA+CMK / CDJ/COL/MACD）")

        let metas = MarketRowCache.prewarmMetas(for: .all, allMeta: DatabaseManager.shared.metaList)
        guard !metas.isEmpty else {
            fail("全市场标的为空")
            return
        }
        let periods = KlinePeriod.allCases
        let datasetFP = IndicatorDiskCache.computeDatasetFingerprint()
        let configParts = Dictionary(uniqueKeysWithValues: periods.map {
            ($0, KlineChartView.currentConfigParts(period: $0))
        })
        appendLog("开始全量生成：\(metas.count) 只 × \(periods.count) 周期 = \(metas.count * periods.count) 条；dataset=\(datasetFP)")

        // 3) 清空旧缓存并开始重写 pack
        IndicatorDiskCache.shared.clearAll()
        guard IndicatorDiskCache.shared.beginRewrite(periods: periods) else {
            fail("beginRewrite 失败")
            return
        }

        let total = metas.count * periods.count
        var completed = 0
        var failures = 0
        let startAt = Date()

        for meta in metas {
            for period in periods {
                let data = await Self.fetchBarsAsync(metaID: meta.id, period: period)
                let fp = configParts[period]?.fullFingerprint ?? KlineChartView.currentConfigFingerprint(period: period)
                let entry = ChartCacheStore.Entry()
                entry.configFingerprint = fp
                entry.isPrefetching = false
                if data.isEmpty {
                    entry.prefetchDone = false
                } else if let req = KlineChartView.makeFullRequest(data: data, period: period) {
                    let result = await Self.evaluateAsync(req)
                    if Self.looksFailed(req: req, result: result) {
                        failures += 1
                        entry.prefetchDone = false
                    } else {
                        KlineChartView.commitToCache(req, result, entry: entry, data: data, fingerprint: fp, period: period)
                        entry.prefetchDone = true
                    }
                } else {
                    failures += 1
                    entry.prefetchDone = false
                }
                guard IndicatorDiskCache.shared.appendRewriteEntry(entry, metaId: meta.id, period: period) else {
                    IndicatorDiskCache.shared.cancelRewrite()
                    fail("appendRewriteEntry 失败：meta=\(meta.id) period=\(period.rawValue)")
                    return
                }
                completed += 1
                if completed % 100 == 0 || completed == total {
                    let elapsed = Date().timeIntervalSince(startAt)
                    let rate = Double(completed) / max(elapsed, 0.001)
                    writeStatus([
                        "status": "running",
                        "success": false,
                        "completed": completed,
                        "total": total,
                        "failures": failures,
                        "elapsedSeconds": elapsed,
                        "tasksPerSecond": rate,
                    ])
                    appendLog(String(format: "[%d/%d] %.1f%% 用时 %.1fs %.2f 任务/s 失败 %d",
                                     completed, total, Double(completed) / Double(total) * 100, elapsed, rate, failures))
                }
                await Task.yield()
            }
        }

        // 4) 收尾写 manifest
        let newConfigFPs = Dictionary(uniqueKeysWithValues: periods.map {
            ($0.rawValue, configParts[$0]!.fullFingerprint)
        })
        let newPartFPs = Dictionary(uniqueKeysWithValues: periods.map {
            ($0.rawValue, configParts[$0]!)
        })
        let ok = IndicatorDiskCache.shared.finishRewrite(newConfigFingerprints: newConfigFPs,
                                                          newPartFingerprints: newPartFPs)
        guard ok else {
            IndicatorDiskCache.shared.cancelRewrite()
            fail("finishRewrite 失败（写 manifest 失败）")
            return
        }
        let elapsed = Date().timeIntervalSince(startAt)
        appendLog(String(format: "生成完成：%d 条 · 用时 %.1f 秒 · 失败 %d", completed, elapsed, failures))
        writeStatus([
            "status": "done",
            "success": true,
            "datasetFingerprint": datasetFP,
            "entryCount": completed,
            "failures": failures,
            "elapsedSeconds": elapsed,
            "generatedAt": Date().timeIntervalSince1970,
            "configFingerprints": newConfigFPs,
        ])
    }

    private func fail(_ message: String) {
        appendLog("失败：\(message)")
        writeStatus(["status": "failed", "success": false, "error": message])
    }

    // MARK: - 后台取数 / 求值（与旧 FullMarketIndicatorWarmup 同口径）

    private nonisolated static func fetchBarsAsync(metaID: Int, period: KlinePeriod) async -> [KlineItem] {
        await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .utility).async {
                let bars = DatabaseManager.shared.fetchBars(metaId: metaID, period: period)
                // fetchBars 固定 date DESC（新→旧）；指标管线与图表统一按 date 升序（旧→新）
                cont.resume(returning: bars.sorted { $0.date < $1.date })
            }
        }
    }

    private nonisolated static func evaluateAsync(_ req: PrefetchCalcRequest) async -> PrefetchCalcResult {
        await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .utility).async {
                cont.resume(returning: KlineChartView.evaluatePrefetch(req))
            }
        }
    }

    /// 判断求值是否整体失败（Python 失败时 evaluatePrefetch 返回全空占位）
    private nonisolated static func looksFailed(req: PrefetchCalcRequest,
                                                 result: PrefetchCalcResult) -> Bool {
        let hasMain = req.mainFormulas.contains { !$0.isEmpty }
        let hasSub = req.subs.contains { req in
            if let c = req.customFormula, !c.isEmpty { return true }
            if let f = req.formula, !f.isEmpty { return true }
            return req.kind == "VOL" || req.kind == "AMO"
        }
        guard hasMain || hasSub else { return false }
        let mainNonEmpty = result.main.contains { !$0.isEmpty }
        let subNonEmpty = result.subs.contains { !$0.isEmpty }
        return !(mainNonEmpty || subNonEmpty)
    }

    // MARK: - 状态文件 / 日志

    private static var statusURL: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(statusFileName)
    }

    private static var logURL: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(logFileName)
    }

    private func resetStatusFile() {
        try? Data().write(to: Self.logURL, options: .atomic)
        writeStatus(["status": "starting", "success": false])
    }

    private func writeStatus(_ obj: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: obj,
                                                      options: [.prettyPrinted, .sortedKeys]) else { return }
        try? data.write(to: Self.statusURL, options: .atomic)
    }

    private func appendLog(_ message: String) {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "HH:mm:ss.SSS"
        let line = "\(f.string(from: Date())) \(message)\n"
        guard let data = line.data(using: .utf8) else { return }
        if let handle = try? FileHandle(forWritingTo: Self.logURL) {
            defer { try? handle.close() }
            handle.seekToEndOfFile()
            handle.write(data)
        } else {
            try? data.write(to: Self.logURL, options: .atomic)
        }
    }
}
