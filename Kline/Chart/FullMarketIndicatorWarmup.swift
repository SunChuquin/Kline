//
//  FullMarketIndicatorWarmup.swift
//  Kline
//
//  启动后后台全量预热：全市场标的 × 全周期（周/月/季/年）用与图表完全一致的
//  Python 指标管线做「全量历史」计算并写入 ChartCacheStore。
//  - 串行执行（Python 引擎本身串行 workQueue），主线程仅做配置快照/曲线组装与进度发布；
//  - 进度写入共享对象，复用行情/自选表头进度条（TableCacheProgressBar）显示整体进度；
//  - 全过程输出性能日志（总耗时、分周期耗时、平均/瞬时速度、内存占用），用于评估可行性。
//

import Foundation
import Combine
import Darwin

@MainActor
final class FullMarketIndicatorWarmup: ObservableObject {
    static let shared = FullMarketIndicatorWarmup()

    /// 整体进度 0...1；nil = 未开始/已完成隐藏（与表头进度条复用）
    @Published private(set) var progress: Double? = nil
    @Published private(set) var completed: Int = 0
    @Published private(set) var total: Int = 0
    @Published private(set) var isRunning: Bool = false
    /// 本轮更新是否因「配置在计算途中再次变化」而中止（仅此情况需自动重排一次，失败/内存保护不重试）
    private(set) var shouldRetryOnFinish: Bool = false

    private var cancellables = Set<AnyCancellable>()
    private var hasStarted = false
    private var startScheduled = false

    /// 内存保护阈值（MB）：超过后中止实验性全量预热并落日志，避免进程被系统强杀
    private let memoryAbortMB: Double = 2600
    /// 启动延迟：等首帧与首轮数据库/引擎初始化稳定后再开始
    private let startDelay: TimeInterval = 1.5
    /// 性能日志输出间隔（任务数）
    private let logEveryTasks = 20

    private init() {
        // 同时等待「主库 metaList 就绪」与「Python 引擎就绪」后启动（均为幂等一次性）
        Publishers.CombineLatest(DatabaseManager.shared.$isLoaded, PythonEngineHost.shared.$isLoaded)
            .filter { $0 && $1 }
            .first()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.scheduleStartIfNeeded()
            }
            .store(in: &cancellables)
        if DatabaseManager.shared.isLoaded && PythonEngineHost.shared.isLoaded {
            scheduleStartIfNeeded()
        }
    }

    /// 对外入口：启动流程可主动调用（只在 DB 与引擎均就绪、且持久化全量缓存开关开启时才真正启动）
    func startIfNeeded() {
        guard DebugPerfSwitches.fullMarketCacheEnabled else {
            DebugLogger.shared.log("[FullWarmup] 持久化全量缓存开关关闭，跳过全市场预热")
            return
        }
        if DatabaseManager.shared.isLoaded && PythonEngineHost.shared.isLoaded {
            scheduleStartIfNeeded()
        }
    }

    private func scheduleStartIfNeeded() {
        guard DebugPerfSwitches.fullMarketCacheEnabled else { return }
        guard !hasStarted, !startScheduled else { return }
        startScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + startDelay) { [weak self] in
            guard let self else { return }
            self.startScheduled = false
            self.beginIfReady()
        }
    }

    private func beginIfReady() {
        guard DebugPerfSwitches.fullMarketCacheEnabled else { return }
        guard !hasStarted, DatabaseManager.shared.isLoaded, PythonEngineHost.shared.isLoaded else {
            return
        }
        hasStarted = true
        // 启动延迟期间若已有后台智能更新在跑（例如用户先改了指标），不再并发启动一轮
        if isRunning { return }
        isRunning = true
        progress = 0
        completed = 0
        total = 0
        Task { await runStartup() }
    }

    // MARK: - 主流程（串行，每任务一次 await 让出主线程）

    private func runStartup() async {
        guard DatabaseManager.shared.isLoaded, PythonEngineHost.shared.isLoaded else {
            isRunning = false
            progress = nil
            return
        }
        let ok = await performCacheUpdate(reason: "startup")
        finishProgressDisplay(success: ok)
    }

    /// 当前配置相对磁盘缓存是否有任何周期/part 需要更新（供非试算态配置变更监听使用）
    func hasPendingCacheUpdate() -> Bool {
        guard DebugPerfSwitches.fullMarketCacheEnabled else { return false }
        guard DatabaseManager.shared.isLoaded, PythonEngineHost.shared.isLoaded else { return false }
        let metas = MarketRowCache.prewarmMetas(for: .all, allMeta: DatabaseManager.shared.metaList)
        guard !metas.isEmpty else { return false }
        guard ChartCacheStore.shared.prepareDiskCache() else { return true }
        for p in KlinePeriod.allCases {
            if ChartCacheStore.shared.periodUpdatePlan(for: metas, period: p) != .clean { return true }
        }
        return false
    }

    /// 非试算态修改指标后的后台智能更新（只重算变化周期/part；变化期间可中止并在结束后重排）
    @discardableResult
    func performBackgroundCacheUpdate() async -> Bool {
        guard DebugPerfSwitches.fullMarketCacheEnabled else { return true }
        guard !isRunning, DatabaseManager.shared.isLoaded, PythonEngineHost.shared.isLoaded else { return false }
        guard hasPendingCacheUpdate() else { return true }
        isRunning = true
        progress = 0
        completed = 0
        total = 0
        let ok = await performCacheUpdate(reason: "normal-edit")
        finishProgressDisplay(success: ok)
        return ok
    }

    /// 草稿模式提交：按当前配置与磁盘缓存的 part 差异做智能更新（调用方等待完成后持久化配置）
    @discardableResult
    func performDraftCommitUpdate() async -> Bool {
        // 持久化全量缓存关闭：不做全市场重算，草稿提交只持久化配置并丢弃副本
        guard DebugPerfSwitches.fullMarketCacheEnabled else { return true }
        guard !isRunning, DatabaseManager.shared.isLoaded, PythonEngineHost.shared.isLoaded else { return false }
        isRunning = true
        progress = 0
        completed = 0
        total = 0
        let ok = await performCacheUpdate(reason: "draft-commit")
        finishProgressDisplay(success: ok)
        return ok
    }

    private func finishProgressDisplay(success: Bool) {
        isRunning = false
        if success {
            progress = 1.0
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
                guard let self, !self.isRunning else { return }
                self.progress = nil
            }
        } else {
            progress = nil
        }
    }

    /// 等系统指标模板校准完成（最多 2 秒；引擎未就绪时校准会立即跳过，不会卡住）
    private func waitForTemplateCalibrationIfNeeded() async {
        _ = SystemIndicatorStore.shared
        let deadline = Date().addingTimeInterval(2.0)
        while SystemIndicatorStore.shared.isCalibrationInFlight, Date() < deadline {
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
    }

    private func partDescription(_ c: IndicatorChangedParts) -> String {
        var items: [String] = []
        if c.main { items.append("主图") }
        let names = ["副图1", "副图2", "副图3"]
        for i in c.subs.sorted() where i < names.count { items.append(names[i]) }
        return items.isEmpty ? "无" : items.joined(separator: "+")
    }

    /// 核心更新：先算更新计划（未变周期直接跳过），仅重写变化周期的 pack 文件；
    /// 变化周期内按 part 复用旧条目未变更曲线，只求值变化 part。
    private func performCacheUpdate(reason: String) async -> Bool {
        guard DebugPerfSwitches.fullMarketCacheEnabled else {
            DebugLogger.shared.log("[FullWarmup] 持久化全量缓存开关关闭，跳过本轮更新[\(reason)]")
            hasStarted = false
            return false
        }
        let db = DatabaseManager.shared
        let cache = ChartCacheStore.shared
        let metas = MarketRowCache.prewarmMetas(for: .all, allMeta: db.metaList)
        let periods = KlinePeriod.allCases
        guard !metas.isEmpty else {
            trace("[FullWarmup] 跳过：全市场标的为空")
            return true
        }
        if reason == "startup" { Self.resetMetricsFile() }
        // 等待模板 Python 校准落地后再快照配置指纹，避免校准在预热途中改写 defs
        // 导致 finalConfigParts != configParts 而每轮都中止、永远写不进 manifest
        await waitForTemplateCalibrationIfNeeded()
        let tStart = CFAbsoluteTimeGetCurrent()
        let memStart = Self.residentMemoryMB()
        shouldRetryOnFinish = false
        let startDataVersion = db.dataVersion
        let datasetFP = IndicatorDiskCache.computeDatasetFingerprint()
        let configParts = Dictionary(uniqueKeysWithValues: periods.map {
            ($0, KlineChartView.currentConfigParts(period: $0))
        })
        // 1) 加载磁盘缓存（数据变化时内部已清空旧缓存）并计算逐周期更新计划
        let prepared = cache.prepareDiskCache()
        if !prepared {
            // 无可读缓存（或旧数据已失效）：清理残留分片后做全量重建
            cache.clearAll()
        }
        var plans: [KlinePeriod: IndicatorPeriodUpdate] = [:]
        var dirtyPeriods: [KlinePeriod] = []
        for p in periods {
            let plan = cache.periodUpdatePlan(for: metas, period: p)
            plans[p] = plan
            if plan != .clean { dirtyPeriods.append(p) }
        }
        if dirtyPeriods.isEmpty {
            trace(String(
                format: "[FullWarmup] 命中沙盒磁盘缓存：跳过全量计算（%d 只 × %d 周期 = %d 条，dataset=%@）",
                metas.count, periods.count, metas.count * periods.count, datasetFP))
            return true
        }

        let totalTasks = metas.count * dirtyPeriods.count
        total = totalTasks
        completed = 0
        progress = 0
        let planDesc = dirtyPeriods.map { p -> String in
            switch plans[p] ?? .full {
            case .full: return "\(p.rawValue)=全量"
            case .partial(let c): return "\(p.rawValue)=\(partDescription(c))"
            case .clean: return ""
            }
        }.filter { !$0.isEmpty }.joined(separator: " ")
        trace(String(
            format: "[FullWarmup] 智能更新开始[%@]：标的=%d 只 × 周期=%d = %d 任务（未变更周期跳过）；计划：%@；内存=%.1fMB；dataset=%@",
            reason, metas.count, dirtyPeriods.count, totalTasks, planDesc, memStart, datasetFP))

        guard cache.beginDiskRewrite(periods: dirtyPeriods) else {
            trace("[FullWarmup] 创建重写 pack 失败，中止更新")
            return false
        }

        var failures = 0
        var skippedEmpty = 0
        var aborted = false
        var abortedByCacheSwitch = false
        var diskWriteFailed = false
        var lastLogAt = tStart
        var periodCount: [KlinePeriod: Int] = [:]
        var periodEvalMs: [KlinePeriod: Double] = [:]
        var periodFetchMs: [KlinePeriod: Double] = [:]
        var periodCommitMs: [KlinePeriod: Double] = [:]

        outerLoop: for meta in metas {
            for period in dirtyPeriods {
                if Task.isCancelled {
                    aborted = true
                    break outerLoop
                }
                if DatabaseManager.shared.dataVersion != startDataVersion {
                    trace("[FullWarmup] 数据版本变化(\(startDataVersion)→\(DatabaseManager.shared.dataVersion))，中止本轮更新")
                    aborted = true
                    break outerLoop
                }
                if !DebugPerfSwitches.fullMarketCacheEnabled {
                    trace("[FullWarmup] 持久化全量缓存开关已关闭，中止本轮更新")
                    aborted = true
                    abortedByCacheSwitch = true
                    break outerLoop
                }
                let plan = plans[period] ?? .full
                let fp = configParts[period]?.fullFingerprint ?? KlineChartView.currentConfigFingerprint(period: period)

                let tFetch0 = CFAbsoluteTimeGetCurrent()
                let data = await Self.fetchBarsAsync(metaID: meta.id, period: period)
                let fetchMs = (CFAbsoluteTimeGetCurrent() - tFetch0) * 1000

                var evalMs = 0.0
                var commitMs = 0.0
                var computedOK = false
                let entry = ChartCacheStore.Entry()

                if data.isEmpty {
                    skippedEmpty += 1
                    entry.configFingerprint = fp
                    entry.prefetchDone = false
                    computedOK = true
                } else if case .partial(let changed) = plan,
                          let old = cache.loadRawDiskEntry(metaId: meta.id, period: period),
                          Self.oldEntryReusable(old: old, dataCount: data.count, changed: changed) {
                    // ===== part 级增量：未变更曲线直接复用旧条目，只求值变化 part =====
                    if let fullReq = KlineChartView.makeFullRequest(data: data, period: period) {
                        let evalReq = KlineChartView.makePartialEvalRequest(
                            full: fullReq, recomputeMain: changed.main, recomputeSubs: changed.subs)
                        let tEval0 = CFAbsoluteTimeGetCurrent()
                        let partialResult = await Self.evaluateOptionalAsync(evalReq)
                        evalMs = (CFAbsoluteTimeGetCurrent() - tEval0) * 1000
                        if let partialResult {
                            let curves = KlineChartView.assemblePartialCurves(
                                fullReq: fullReq, result: partialResult, period: period,
                                recomputeMain: changed.main, recomputeSubs: changed.subs)
                            let merged = Self.mergePartialEntry(
                                old: old, curves: curves, dataCount: data.count,
                                fingerprint: fp, changed: changed)
                            entry.configFingerprint = merged.configFingerprint
                            entry.mainCurves = merged.mainCurves
                            entry.mainCache = merged.mainCache
                            entry.subCurves = merged.subCurves
                            entry.coverageStart = merged.coverageStart
                            entry.coverageEnd = merged.coverageEnd
                            entry.bgCoverageEnd = merged.bgCoverageEnd
                            entry.prefetchDone = merged.prefetchDone
                            entry.isPrefetching = false
                            computedOK = true
                        } else {
                            failures += 1
                            if failures <= 5 {
                                trace("[FullWarmup] 增量求值失败示例 meta=\(meta.code) \(meta.name) period=\(period.rawValue) parts=\(partDescription(changed))")
                            }
                            // 单条失败不放弃整轮缓存：写空占位（当前指纹、prefetchDone=false），
                            // 打开该标的时按需重算；否则每次启动都会因个别公式失败而整库重算
                            entry.configFingerprint = fp
                            entry.prefetchDone = false
                            entry.isPrefetching = false
                            computedOK = true
                        }
                    } else {
                        failures += 1
                        entry.configFingerprint = fp
                        entry.prefetchDone = false
                        entry.isPrefetching = false
                        computedOK = true
                    }
                } else {
                    // ===== 整周期/该标的全量求值 =====
                    entry.configFingerprint = fp
                    entry.isPrefetching = true
                    if let req = KlineChartView.makeFullRequest(data: data, period: period) {
                        let tEval0 = CFAbsoluteTimeGetCurrent()
                        let result = await Self.evaluateAsync(req)
                        evalMs = (CFAbsoluteTimeGetCurrent() - tEval0) * 1000
                        let failed = Self.looksFailed(req: req, result: result)
                        if failed {
                            failures += 1
                            if failures <= 5 {
                                trace("[FullWarmup] 求值失败示例 meta=\(meta.code) \(meta.name) period=\(period.rawValue) bars=\(data.count)")
                            }
                            entry.configFingerprint = fp
                            entry.prefetchDone = false
                            entry.isPrefetching = false
                            computedOK = true
                        } else {
                            let tCommit0 = CFAbsoluteTimeGetCurrent()
                            KlineChartView.commitToCache(req, result, entry: entry,
                                                         data: data, fingerprint: fp, period: period)
                            entry.prefetchDone = true
                            entry.isPrefetching = false
                            commitMs = (CFAbsoluteTimeGetCurrent() - tCommit0) * 1000
                            computedOK = true
                        }
                    } else {
                        failures += 1
                        entry.configFingerprint = fp
                        entry.prefetchDone = false
                        entry.isPrefetching = false
                        computedOK = true
                    }
                }

                if computedOK {
                    if !cache.appendDiskRewriteEntry(entry, metaId: meta.id, period: period) {
                        diskWriteFailed = true
                        trace("[FullWarmup] 落盘失败，中止更新：meta=\(meta.code) period=\(period.rawValue)")
                        aborted = true
                        break outerLoop
                    }
                }

                completed += 1
                let ratio = Double(completed) / Double(totalTasks)
                progress = ratio

                periodCount[period, default: 0] += 1
                periodFetchMs[period, default: 0] += fetchMs
                periodEvalMs[period, default: 0] += evalMs
                periodCommitMs[period, default: 0] += commitMs

                let now = CFAbsoluteTimeGetCurrent()
                let shouldLog = completed == 1
                    || completed % logEveryTasks == 0
                    || completed == totalTasks
                    || (now - lastLogAt) >= 5.0
                if shouldLog {
                    lastLogAt = now
                    let elapsed = now - tStart
                    let avgMs = elapsed / Double(completed) * 1000
                    let rate = Double(completed) / max(elapsed, 0.001)
                    let mem = Self.residentMemoryMB()
                    let eta = max(0, elapsed / Double(completed) * Double(totalTasks - completed))
                    trace(String(
                        format: "[FullWarmup] 进度 %d/%d (%.1f%%) meta=%@/%@ period=%@ bars=%d | 用时 %.1fs 平均 %.0fms/任务 %.2f任务/s ETA %.0fs | 内存 %.0fMB (+%.0f) 已写 %d 失败 %d 空 %d",
                        completed, totalTasks, ratio * 100,
                        meta.code, meta.name, period.rawValue, data.count,
                        elapsed, avgMs, rate, eta,
                        mem, mem - memStart, completed,
                        failures, skippedEmpty))
                }

                if completed % 10 == 0 {
                    let mem = Self.residentMemoryMB()
                    if mem > memoryAbortMB {
                        trace(String(
                            format: "[FullWarmup] ⛔️ 内存保护中止：已完成 %d/%d（%.1f%%），内存 %.0fMB 超过阈值 %.0fMB，用时 %.1fs",
                            completed, totalTasks, ratio * 100, mem, memoryAbortMB,
                            CFAbsoluteTimeGetCurrent() - tStart))
                        aborted = true
                        break outerLoop
                    }
                }
                await Task.yield()
            }
        }

        // 落盘前最后复核：数据/指标配置未发生变化，且无失败才切换 manifest
        let finalDataVersion = DatabaseManager.shared.dataVersion
        let finalDatasetFP = IndicatorDiskCache.computeDatasetFingerprint()
        let finalConfigParts = Dictionary(uniqueKeysWithValues: periods.map {
            ($0, KlineChartView.currentConfigParts(period: $0))
        })
        let cacheStillValid = finalDataVersion == startDataVersion
            && finalDatasetFP == datasetFP
            && finalConfigParts == configParts
        var diskPersisted = false
        if !aborted && cacheStillValid && !diskWriteFailed {
            let newConfigFPs = Dictionary(uniqueKeysWithValues: dirtyPeriods.map {
                ($0.rawValue, configParts[$0]!.fullFingerprint)
            })
            let newPartFPs = Dictionary(uniqueKeysWithValues: dirtyPeriods.map {
                ($0.rawValue, configParts[$0]!)
            })
            diskPersisted = cache.finishDiskRewrite(newConfigFingerprints: newConfigFPs,
                                                    newPartFingerprints: newPartFPs)
            if diskPersisted {
                ChartCacheStore.shared.discardMemoryEntries(forPeriods: Set(dirtyPeriods))
                if failures > 0 {
                    trace("[FullWarmup] 注意：\(failures) 条指标求值失败已写入空占位，缓存仍生效，打开对应标的时按需重算")
                }
            } else {
                diskWriteFailed = true
            }
        } else {
            cache.cancelDiskRewrite()
            if !aborted && !diskWriteFailed && !cacheStillValid {
                trace("[FullWarmup] 更新期间数据或指标配置变化，放弃写入磁盘缓存")
                shouldRetryOnFinish = true
            }
        }

        let elapsed = CFAbsoluteTimeGetCurrent() - tStart
        let memEnd = Self.residentMemoryMB()
        var statsLines: [String] = []
        for p in dirtyPeriods {
            let c = periodCount[p] ?? 0
            guard c > 0 else { continue }
            let fetchAvg = (periodFetchMs[p] ?? 0) / Double(c)
            let evalAvg = (periodEvalMs[p] ?? 0) / Double(c)
            let commitAvg = (periodCommitMs[p] ?? 0) / Double(c)
            statsLines.append(String(format: "%@: n=%d 取数%.1fms 计算%.1fms 组装%.1fms",
                                     p.rawValue, c, fetchAvg, evalAvg, commitAvg))
        }
        trace(String(
            format: "[FullWarmup] %@[%@]：%d/%d 完成（%.1f%%）用时 %.1fs 平均 %.0fms/任务 %.2f任务/s | 内存 %.1f→%.1fMB (+%.1f) 落盘=%@ 磁盘条目 %d 失败 %d 空 %d 写盘失败=%@ 计划=%@ | %@",
            aborted ? "中止" : "完成", reason,
            completed, totalTasks, totalTasks > 0 ? Double(completed) / Double(totalTasks) * 100 : 0,
            elapsed, elapsed / Double(max(completed, 1)) * 1000,
            Double(completed) / max(elapsed, 0.001),
            memStart, memEnd, memEnd - memStart,
            diskPersisted ? "成功" : "未写入",
            cache.totalEntryCount, failures, skippedEmpty,
            diskWriteFailed ? "是" : "否", planDesc,
            statsLines.joined(separator: " ; ")))
        // 因开关关闭中止：允许之后重新开启时能再次发起全市场预热
        if abortedByCacheSwitch { hasStarted = false }
        return diskPersisted
    }

    // MARK: - 性能指标日志（不依赖调试日志开关，独立落盘便于读取完整数据）

    private func trace(_ message: String) {
        DebugLogger.shared.log(message)
        Self.appendMetrics(message)
    }

    private static var metricsURL: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return docs.appendingPathComponent("full_warmup_metrics.log")
    }

    private static func resetMetricsFile() {
        try? Data().write(to: metricsURL, options: .atomic)
    }

    private static func appendMetrics(_ message: String) {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "HH:mm:ss.SSS"
        let line = "\(f.string(from: Date())) \(message)\n"
        guard let data = line.data(using: .utf8) else { return }
        let url = metricsURL
        if FileManager.default.fileExists(atPath: url.path) {
            if let handle = try? FileHandle(forWritingTo: url) {
                defer { try? handle.close() }
                handle.seekToEndOfFile()
                handle.write(data)
            }
        } else {
            try? data.write(to: url, options: .atomic)
        }
    }

    // MARK: - 后台取数 / 求值

    private nonisolated static func fetchBarsAsync(metaID: Int, period: KlinePeriod) async -> [KlineItem] {
        await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .utility).async {
                let bars = DatabaseManager.shared.fetchBars(metaId: metaID, period: period)
                // fetchBars 固定按 date DESC 返回（新→旧）；指标管线与图表统一按 date 升序（旧→新）
                // 求值与按下标渲染，这里必须转为升序，否则整条指标曲线会倒序错位（缓存全错）。
                let ordered = bars.sorted { $0.date < $1.date }
                cont.resume(returning: ordered)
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

    /// 部分求值：失败返回 nil（用于中止更新，避免把半成品写入缓存）
    private nonisolated static func evaluateOptionalAsync(_ req: PrefetchCalcRequest) async -> PrefetchCalcResult? {
        await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .utility).async {
                cont.resume(returning: KlineChartView.evaluatePartialRequest(req))
            }
        }
    }

    /// 旧条目能否安全复用未变更 part（数据未变、覆盖完整、未变更曲线长度与当前数据对齐）
    private nonisolated static func oldEntryReusable(old: ChartCacheStore.Entry,
                                                     dataCount: Int,
                                                     changed: IndicatorChangedParts) -> Bool {
        guard old.prefetchDone else { return false }
        if !changed.main {
            guard old.mainCurves.allSatisfy({ $0.values.count == dataCount }) else { return false }
        }
        for slot in 0..<3 where !changed.subs.contains(slot) {
            guard let curves = old.subCurves[slot],
                  curves.allSatisfy({ $0.values.count == dataCount }) else { return false }
        }
        return true
    }

    /// 合并部分重算结果：变更 part 用新曲线，未变更 part 保留旧条目曲线
    private nonisolated static func mergePartialEntry(old: ChartCacheStore.Entry,
                                                      curves: KlineChartView.PartialCurveResult,
                                                      dataCount: Int,
                                                      fingerprint: String,
                                                      changed: IndicatorChangedParts) -> ChartCacheStore.Entry {
        let e = ChartCacheStore.Entry()
        e.mainCurves = changed.main ? (curves.main ?? []) : old.mainCurves
        e.mainCache = MainIndicatorCache()
        var subs = old.subCurves
        for slot in changed.subs {
            subs[slot] = curves.subs[slot] ?? []
        }
        e.subCurves = subs
        e.coverageStart = 0
        e.coverageEnd = dataCount - 1
        e.bgCoverageEnd = dataCount - 1
        e.prefetchDone = true
        e.isPrefetching = false
        e.configFingerprint = fingerprint
        return e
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
        // VOL/AMO 副图原始结果本就为空（组装阶段按成交量/成交额生成），以主图是否出数为主判据
        return !(mainNonEmpty || subNonEmpty)
    }

    // MARK: - 内存占用（MB，优先 phys_footprint）

    private nonisolated static func residentMemoryMB() -> Double {
        // phys_footprint 才是 iOS jetsam 口径（resident_size 会把被压缩的内存算小）
        var vmInfo = task_vm_info_data_t()
        var vmCount = mach_msg_type_number_t(
            MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let vmKR: kern_return_t = withUnsafeMutablePointer(to: &vmInfo) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(vmCount)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &vmCount)
            }
        }
        if vmKR == KERN_SUCCESS, vmInfo.phys_footprint > 0 {
            return Double(vmInfo.phys_footprint) / 1024.0 / 1024.0
        }
        var info = mach_task_basic_info_data_t()
        var count = mach_msg_type_number_t(
            MemoryLayout<mach_task_basic_info_data_t>.size / MemoryLayout<natural_t>.size)
        let kr: kern_return_t = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return 0 }
        return Double(info.resident_size) / 1024.0 / 1024.0
    }
}
