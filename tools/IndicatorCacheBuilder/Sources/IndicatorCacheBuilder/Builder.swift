//
//  Builder.swift
//  IndicatorCacheBuilder
//
//  全市场指标缓存构建（按 meta.id % N == i 分片）与分片合并。
//  流程镜像 iOS IndicatorCacheGenerator + IndicatorPipeline.makeFullRequest / commitToCache：
//  取数（SQLite 升序）→ Python 整批求值（tdx_eval）→ 样式组装 → EntryDiskCodec 落盘 → manifest 片段。
//

import Foundation

struct BuildOptions {
    let dbPath: String
    let outDir: String
    let shardIndex: Int
    let shardCount: Int
    let pyScripts: String
    let indicatorsDir: String
    let workerScript: String
    let python: String
    let workers: Int
    let baseline: Int?
}

struct PeriodEntry {
    let periodIndex: Int
    let blob: Data
    let meta: EntryMeta
}

struct StepPeriodEntry {
    let periodIndex: Int
    let blob: Data
    let meta: StepEntryMeta
}

struct MetaResult {
    let entries: [PeriodEntry]
    let stepEntries: [StepPeriodEntry]
}

struct WorkerSlot {
    let db: Database
    let worker: TDXWorker
}

struct CalcResult {
    var main: [[TDXOutputLine]]
    var subs: [[TDXOutputLine]]
}

// MARK: - 日志

func log(_ message: String) {
    let line = "[IndicatorCacheBuilder] \(message)\n"
    if let data = line.data(using: .utf8) {
        FileHandle.standardError.write(data)
    }
}

// MARK: - 样式组装（镜像 IndicatorPipeline.swift 文件级函数 + commitToCache）

func prefetchDisplayName(_ raw: String) -> String {
    raw.replacingOccurrences(of: "NOTEXT_", with: "")
}

func mainLineDefaultColor(_ id: String, _ i: Int) -> DiskColor {
    switch id {
    case "BOLL": return i == 0 ? ColorCodec.orange : ColorCodec.bollLine
    case "SAR": return ColorCodec.marketUp
    default: return ColorCodec.maColor(i)
    }
}

func lineColor(from line: TDXOutputLine, fallback: DiskColor) -> DiskColor {
    if let hex = line.colorHex, let c = ColorCodec.fromHex(hex) { return c }
    return fallback
}

func customLineColor(_ index: Int, line: TDXOutputLine, indicatorColor: DiskColor?) -> DiskColor {
    if let hex = line.colorHex, let c = ColorCodec.fromHex(hex) { return c }
    if let indicatorColor { return indicatorColor }
    let palette = ColorCodec.customPalette
    return palette[index % palette.count]
}

func buildMainLine(id: String, isCustom: Bool, customColor: DiskColor?,
                   i: Int, out: TDXOutputLine) -> IndicatorLine? {
    if tdxAllNaN(out.values), !isChanRow(out) { return nil }
    return mainLineDescriptor(id: id, isCustom: isCustom, customColor: customColor,
                              i: i, out: out, values: out.values)
}

/// 生成主图指标线的静态展示元数据（不依赖数据；供共享模板与条目组装共用）
func mainLineDescriptor(id: String, isCustom: Bool, customColor: DiskColor?,
                        i: Int, out: TDXOutputLine, values: [Double]) -> IndicatorLine {
    let name = prefetchDisplayName(out.name)
    if out.markerDirections != nil {
        return IndicatorLine(name: name, values: values, color: ColorCodec.marketUp,
                             style: .pointdot, lineWidth: 1, hideValue: out.hideValue,
                             markerColors: out.markerDirections?.map { $0 ? ColorCodec.marketUp : ColorCodec.marketDown })
    }
    let color: DiskColor
    if isCustom {
        color = customLineColor(i, line: out, indicatorColor: customColor)
    } else {
        color = lineColor(from: out, fallback: mainLineDefaultColor(id, i))
    }
    return IndicatorLine(name: name, values: values, color: color,
                         style: out.style, lineWidth: out.lineWidth, hideValue: out.hideValue,
                         values2: out.values2, stickWidth: out.stickWidth,
                         breakOnNaN: out.breakOnNaN, keyIndices: out.keyIndices,
                         chanKind: out.chanKind)
}

/// 滑动均值：跳过 NaN/无效点，只有窗口内全部为有效值时输出（镜像 ChartSeries.ma）
func chartSeriesMA(_ values: [Double], period: Int) -> [Double] {
    var result = [Double](repeating: .nan, count: values.count)
    guard period > 0 else { return result }
    var sum = 0.0
    var valid = 0
    for i in 0..<values.count {
        let v = values[i]
        if v.isFinite { sum += v; valid += 1 }
        let outIdx = i - period
        if outIdx >= 0, values[outIdx].isFinite { sum -= values[outIdx]; valid -= 1 }
        if valid >= period { result[i] = sum / Double(period) }
    }
    return result
}

/// 镜像 KlineChartView.evaluatePrefetchViaPython：主图+副图公式合并为一次求值；任一公式失败 → nil
/// periodRaw：当前周期 rawValue（公式内 PERIOD(周,月,季,年) 按此取值）
func evaluatePrefetch(mainFormulas: [String], subs: [SubRequest], bars: [KlineItem],
                      worker: TDXWorker, periodRaw: String) -> CalcResult? {
    var texts: [String] = []
    var mainSlots: [Int] = []
    var subSlots: [Int] = []
    for (i, f) in mainFormulas.enumerated() where !f.isEmpty {
        texts.append(f)
        mainSlots.append(i)
    }
    for (i, s) in subs.enumerated() {
        guard let f = s.customFormula ?? s.formula, !f.isEmpty else { continue }
        texts.append(f)
        subSlots.append(i)
    }
    if texts.isEmpty {
        return CalcResult(main: Array(repeating: [], count: mainFormulas.count),
                          subs: Array(repeating: [], count: subs.count))
    }
    let barsData = BarsData(
        c: bars.map(\.close), h: bars.map(\.high), l: bars.map(\.low),
        o: bars.map(\.open), v: bars.map(\.volume), a: bars.map(\.turnover)
    )
    let rs: [Result<[TDXOutputLine], FormulaFailure>]
    do {
        rs = try worker.evaluate(texts: texts, bars: barsData, period: periodRaw)
    } catch {
        log("Python 求值失败：\(error)")
        return nil
    }
    guard rs.count == texts.count else { return nil }
    var main = Array(repeating: [] as [TDXOutputLine], count: mainFormulas.count)
    var sub = Array(repeating: [] as [TDXOutputLine], count: subs.count)
    for (k, r) in rs.enumerated() {
        guard case .success(let lines) = r else {
            if case .failure(let msg) = r {
                log("公式求值失败：\(msg.message)")
            }
            return nil
        }
        if k < mainSlots.count {
            main[mainSlots[k]] = lines
        } else {
            let si = subSlots[k - mainSlots.count]
            if si < sub.count { sub[si] = lines }
        }
    }
    return CalcResult(main: main, subs: sub)
}

/// 镜像 KlineChartView.commitToCache（calcStart=0、calcEnd=末尾，无需 NaN 填充）
func commitToCache(mainIDs: [String], subs: [SubRequest], result: CalcResult,
                   entry: inout CacheEntry, bars: [KlineItem], fingerprint: String) {
    var curves: [IndicatorLine] = []
    for (idx, id) in mainIDs.enumerated() {
        guard idx < result.main.count else { continue }
        let isCustom = id == "__custom__"
        for (i, out) in result.main[idx].enumerated() {
            guard !tdxAllNaN(out.values) || isChanRow(out) else { continue }
            if let built = buildMainLine(id: id, isCustom: isCustom, customColor: nil, i: i, out: out) {
                curves.append(built)
            }
        }
    }
    entry.mainCurves = curves

    var subCurves: [Int: [IndicatorLine]] = [:]
    for (i, _) in DefaultConfig.subKinds.enumerated() {
        guard i < subs.count, i < result.subs.count else { continue }
        let subReq = subs[i]
        let raw = result.subs[i]
        var sc: [IndicatorLine] = []
        if subReq.customFormula != nil {
            for (j, out) in raw.enumerated() {
                guard !tdxAllNaN(out.values) else { continue }
                sc.append(IndicatorLine(name: prefetchDisplayName(out.name), values: out.values,
                                        color: customLineColor(j, line: out, indicatorColor: nil),
                                        style: out.style, lineWidth: out.lineWidth, hideValue: out.hideValue))
            }
        } else if subReq.kind == "VOL" || subReq.kind == "AMO" {
            let isAmo = subReq.kind == "AMO"
            let baseSlice = isAmo ? bars.map(\.turnover) : bars.map(\.volume)
            sc.append(IndicatorLine(name: subReq.kind, values: baseSlice,
                                    color: isAmo ? ColorCodec.marketUp : ColorCodec.marketDown,
                                    style: .stick, lineWidth: 1, hideValue: false, barColor: .candle))
            for (p, periodVal) in subReq.volPeriods.enumerated() where periodVal > 0 {
                sc.append(IndicatorLine(name: "MA\(periodVal)",
                                        values: chartSeriesMA(baseSlice, period: periodVal),
                                        color: ColorCodec.maColor(p),
                                        style: .solid, lineWidth: 1, hideValue: false))
            }
        } else if subReq.formula != nil {
            for (j, out) in raw.enumerated() {
                guard !tdxAllNaN(out.values) else { continue }
                sc.append(IndicatorLine(name: prefetchDisplayName(out.name), values: out.values,
                                        color: lineColor(from: out, fallback: ColorCodec.maColor(j)),
                                        style: out.style, lineWidth: out.lineWidth, hideValue: out.hideValue,
                                        barColor: out.colorStick ? .sign : .fixed,
                                        markerColors: out.markerDirections?.map { $0 ? ColorCodec.marketUp : ColorCodec.marketDown }))
            }
        }
        subCurves[i] = sc
    }
    entry.subCurves = subCurves
    entry.coverageStart = 0
    entry.coverageEnd = bars.count - 1
    entry.bgCoverageEnd = bars.count - 1
    entry.configFingerprint = fingerprint
}

// MARK: - 单条 (meta, period) 构建

func buildEntry(bars: [KlineItem], worker: TDXWorker, mainEntries: [MainIndicatorEntry],
                subs: [SubRequest], fingerprint: String, periodRaw: String) -> CacheEntry {
    var entry = CacheEntry()
    entry.configFingerprint = fingerprint
    if bars.isEmpty {
        entry.prefetchDone = false
        return entry
    }
    let mainFormulas = mainEntries.map(\.formula)
    let mainIDs = mainEntries.map(\.id)
    let hasMain = mainFormulas.contains { !$0.isEmpty }
    let hasSub = subs.contains { r in
        if let c = r.customFormula, !c.isEmpty { return true }
        if let f = r.formula, !f.isEmpty { return true }
        return r.kind == "VOL" || r.kind == "AMO"
    }
    let result = evaluatePrefetch(mainFormulas: mainFormulas, subs: subs, bars: bars,
                                  worker: worker, periodRaw: periodRaw)
        ?? CalcResult(main: Array(repeating: [], count: mainFormulas.count),
                      subs: Array(repeating: [], count: subs.count))
    if hasMain || hasSub {
        let mainNonEmpty = result.main.contains { !$0.isEmpty }
        let subNonEmpty = result.subs.contains { !$0.isEmpty }
        if !(mainNonEmpty || subNonEmpty) {
            entry.prefetchDone = false
            return entry
        }
    }
    commitToCache(mainIDs: mainIDs, subs: subs, result: result, entry: &entry,
                  bars: bars, fingerprint: fingerprint)
    entry.prefetchDone = true
    return entry
}

func buildOneMeta(metaId: Int, slot: WorkerSlot, mainEntries: [MainIndicatorEntry],
                  subs: [SubRequest], fingerprint: String,
                  template: IndicatorTemplate, stepLayout: StepTemplateLayout) throws -> MetaResult {
    var barsByPeriod: [String: [KlineItem]] = [:]
    for p in allPeriods {
        barsByPeriod[p.raw] = slot.db.fetchBars(metaId: metaId, table: p.table)
    }
    let weeklyBars = barsByPeriod["周线"] ?? []
    let monthlyBars = barsByPeriod["月线"] ?? []
    let quarterlyBars = barsByPeriod["季线"] ?? []
    var out: [PeriodEntry] = []
    out.reserveCapacity(allPeriods.count)
    var steps: [StepPeriodEntry] = []
    for (pi, p) in allPeriods.enumerated() {
        let bars = barsByPeriod[p.raw] ?? []
        let entry = buildEntry(bars: bars, worker: slot.worker, mainEntries: mainEntries,
                               subs: subs, fingerprint: fingerprint, periodRaw: p.raw)
        let blob = try EntryDiskCodec.encode(entry, template: template)
        let meta = EntryMeta(metaId: metaId, period: p.raw, offset: 0, length: blob.count,
                             coverageStart: entry.coverageStart,
                             coverageEnd: entry.coverageEnd,
                             bgCoverageEnd: entry.bgCoverageEnd,
                             prefetchDone: entry.prefetchDone)
        out.append(PeriodEntry(periodIndex: pi, blob: blob, meta: meta))
        if let target = StepTargetPeriod(rawValue: p.raw), !bars.isEmpty,
           let step = try buildStepSnapshotBlock(target: target, weeklyBars: weeklyBars,
                                                monthlyBars: monthlyBars, quarterlyBars: quarterlyBars,
                                                targetBars: bars, entry: entry,
                                                template: template, layout: stepLayout) {
            let stepMeta = StepEntryMeta(metaId: metaId, period: p.raw, offset: 0, length: step.blob.count)
            steps.append(StepPeriodEntry(periodIndex: pi, blob: step.blob, meta: stepMeta))
        }
    }
    return MetaResult(entries: out, stepEntries: steps)
}

/// 用最长历史标的的周线求值一次，得到全配置的完整输出线元数据（含全 NaN 线），
/// 作为所有标的、所有周期共用的唯一一份指标线模板。
func makeSharedTemplate(mainEntries: [MainIndicatorEntry], subs: [SubRequest],
                        slot: WorkerSlot) throws -> IndicatorTemplate {
    guard let templateMeta = slot.db.metaIdWithMostRows(table: "weekly") else {
        throw CLIError("无法找到周线标的信息，生成共享指标线模板失败")
    }
    let bars = slot.db.fetchBars(metaId: templateMeta, table: "weekly")
    guard !bars.isEmpty else {
        throw CLIError("最长周线标的 meta=\(templateMeta) 数据为空，生成共享指标线模板失败")
    }
    let mainFormulas = mainEntries.map(\.formula)
    guard let result = evaluatePrefetch(mainFormulas: mainFormulas, subs: subs, bars: bars,
                                        worker: slot.worker, periodRaw: "周线") else {
        throw CLIError("共享指标线模板求值失败（meta=\(templateMeta)）")
    }

    var mainLines: [IndicatorTemplateLine] = []
    for (idx, id) in mainEntries.enumerated() {
        guard idx < result.main.count else { continue }
        let isCustom = id.id == "__custom__"
        for (i, out) in result.main[idx].enumerated() {
            let desc = mainLineDescriptor(id: id.id, isCustom: isCustom, customColor: nil,
                                          i: i, out: out, values: [])
            mainLines.append(IndicatorTemplateLine(line: desc))
        }
    }

    var subGroups: [IndicatorTemplateSub] = []
    for (i, _) in DefaultConfig.subKinds.enumerated() {
        guard i < subs.count, i < result.subs.count else { continue }
        let subReq = subs[i]
        let raw = result.subs[i]
        var lines: [IndicatorTemplateLine] = []
        if subReq.customFormula != nil {
            for (j, out) in raw.enumerated() {
                let desc = IndicatorLine(name: prefetchDisplayName(out.name), values: [],
                                         color: customLineColor(j, line: out, indicatorColor: nil),
                                         style: out.style, lineWidth: out.lineWidth,
                                         hideValue: out.hideValue)
                lines.append(IndicatorTemplateLine(line: desc))
            }
        } else if subReq.kind == "VOL" || subReq.kind == "AMO" {
            let isAmo = subReq.kind == "AMO"
            lines.append(IndicatorTemplateLine(line: IndicatorLine(
                name: subReq.kind, values: [],
                color: isAmo ? ColorCodec.marketUp : ColorCodec.marketDown,
                style: .stick, lineWidth: 1, hideValue: false, barColor: .candle)))
            for (p, periodVal) in subReq.volPeriods.enumerated() where periodVal > 0 {
                lines.append(IndicatorTemplateLine(line: IndicatorLine(
                    name: "MA\(periodVal)", values: [], color: ColorCodec.maColor(p),
                    style: .solid, lineWidth: 1, hideValue: false)))
            }
        } else if subReq.formula != nil {
            for (j, out) in raw.enumerated() {
                let desc = IndicatorLine(name: prefetchDisplayName(out.name), values: [],
                                         color: lineColor(from: out, fallback: ColorCodec.maColor(j)),
                                         style: out.style, lineWidth: out.lineWidth,
                                         hideValue: out.hideValue,
                                         barColor: out.colorStick ? .sign : .fixed)
                lines.append(IndicatorTemplateLine(line: desc))
            }
        }
        subGroups.append(IndicatorTemplateSub(slot: i, lines: lines))
    }
    return IndicatorTemplate(main: mainLines, subs: subGroups)
}

// MARK: - 目录清理

func removeOldCacheFiles(_ dir: String) {
    let fm = FileManager.default
    guard let files = try? fm.contentsOfDirectory(atPath: dir) else { return }
    for f in files {
        if f == "manifest.json"
            || (f.hasPrefix("pack_") && f.hasSuffix(".bin"))
            || (f.hasPrefix("step_") && f.hasSuffix(".bin")) {
            try? fm.removeItem(atPath: dir + "/" + f)
        }
    }
}

// MARK: - 构建入口（分片）

func runBuild(_ options: BuildOptions) throws {
    let store = try IndicatorStore.load(dir: options.indicatorsDir)
    let mainEntries = mainIndicatorEntries(store: store)
    let subs = makeSubRequests(store: store)
    let parts = currentConfigParts(store: store)
    let fingerprint = parts.fullFingerprint

    let metaDB = try Database(path: options.dbPath)
    let mainFP = metaDB.semanticKlineFingerprint()
    let baseline = options.baseline ?? metaDB.maxLastDate()
    let datasetFP = "schema=4|build=1|baseline=\(baseline)|main=\(mainFP)"
    let marketTypes: Set<String> = ["沪深主板", "沪深京指数", "扩展行情指数"]
    let allMetaIds = metaDB.metaRows()
        .filter { marketTypes.contains($0.type) }
        .map(\.id)
    metaDB.close()

    let metas = allMetaIds.filter { $0 % options.shardCount == options.shardIndex }
    guard !metas.isEmpty else {
        throw CLIError("分片 \(options.shardIndex)/\(options.shardCount) 没有可处理的标的（全市场 \(allMetaIds.count) 只）")
    }

    let fm = FileManager.default
    try fm.createDirectory(atPath: options.outDir, withIntermediateDirectories: true)
    removeOldCacheFiles(options.outDir)

    // 每周期一个 pack 文件（UUID 命名与 iOS 一致）
    var packNames: [String] = []
    var packHandles: [FileHandle] = []
    for p in allPeriods {
        let name = "pack_\(p.folder)_\(UUID().uuidString).bin"
        let path = options.outDir + "/" + name
        guard fm.createFile(atPath: path, contents: nil),
              let handle = try? FileHandle(forWritingTo: URL(fileURLWithPath: path)) else {
            throw CLIError("无法创建 pack 文件：\(path)")
        }
        packNames.append(name)
        packHandles.append(handle)
    }
    defer {
        for h in packHandles { try? h.close() }
    }

    // 月/季/年步进快照：每目标周期一个 step pack 文件
    var stepPackNames: [String: String] = [:]
    var stepPackHandles: [String: FileHandle] = [:]
    for target in StepTargetPeriod.allCases {
        let name = "step_\(target.folder)_\(UUID().uuidString).bin"
        let path = options.outDir + "/" + name
        guard fm.createFile(atPath: path, contents: nil),
              let handle = try? FileHandle(forWritingTo: URL(fileURLWithPath: path)) else {
            throw CLIError("无法创建 step pack 文件：\(path)")
        }
        stepPackNames[target.rawValue] = name
        stepPackHandles[target.rawValue] = handle
    }
    defer {
        for (_, h) in stepPackHandles { try? h.close() }
    }

    let workerCount = max(1, options.workers)
    var slots: [WorkerSlot] = []
    for _ in 0..<workerCount {
        let db = try Database(path: options.dbPath)
        let worker = try TDXWorker(python: options.python,
                                   workerScript: options.workerScript,
                                   pyScripts: options.pyScripts)
        slots.append(WorkerSlot(db: db, worker: worker))
    }
    defer {
        for s in slots {
            s.worker.close()
            s.db.close()
        }
    }

    let template = try makeSharedTemplate(mainEntries: mainEntries, subs: subs, slot: slots[0])
    let stepLayout = try validateStepTemplate(template)
    log("共享指标线模板：主图 \(template.main.count) 线，副图 \(template.subs.map { "\($0.slot):\($0.lines.count)" }.joined(separator: "/")) 线")
    log("开始构建分片 \(options.shardIndex)/\(options.shardCount)：\(metas.count)/\(allMetaIds.count) 只 × \(allPeriods.count) 周期；workers=\(workerCount)；dataset=\(datasetFP)")

    var packOffsets = [Int64](repeating: 0, count: allPeriods.count)
    var allEntryMetas: [EntryMeta] = []
    allEntryMetas.reserveCapacity(metas.count * allPeriods.count)
    var stepOffsets: [String: Int64] = [:]
    var allStepMetas: [StepEntryMeta] = []
    allStepMetas.reserveCapacity(metas.count * 3)

    let startAt = Date()
    let total = metas.count
    var processed = 0
    var failures = 0
    let batchSize = workerCount

    while processed < total {
        let end = min(processed + batchSize, total)
        let count = end - processed
        var batch = [Result<MetaResult, Error>?](repeating: nil, count: count)
        if count == 1 {
            batch[0] = Result(catching: {
                try buildOneMeta(metaId: metas[processed], slot: slots[0],
                                 mainEntries: mainEntries, subs: subs,
                                 fingerprint: fingerprint, template: template,
                                 stepLayout: stepLayout)
            })
        } else {
            let lock = NSLock()
            DispatchQueue.concurrentPerform(iterations: count) { j in
                let r = Result(catching: {
                    try buildOneMeta(metaId: metas[processed + j], slot: slots[j],
                                     mainEntries: mainEntries, subs: subs,
                                     fingerprint: fingerprint, template: template,
                                     stepLayout: stepLayout)
                })
                lock.lock()
                batch[j] = r
                lock.unlock()
            }
        }
        for j in 0..<count {
            guard let result = batch[j] else { continue }
            let metaResult = try result.get()
            for pe in metaResult.entries {
                let pi = pe.periodIndex
                let handle = packHandles[pi]
                try handle.write(contentsOf: pe.blob)
                var em = pe.meta
                em.offset = packOffsets[pi]
                em.length = pe.blob.count
                packOffsets[pi] += Int64(pe.blob.count)
                allEntryMetas.append(em)
                if !em.prefetchDone { failures += 1 }
            }
            for se in metaResult.stepEntries {
                guard let handle = stepPackHandles[se.meta.period] else { continue }
                try handle.write(contentsOf: se.blob)
                var sm = se.meta
                sm.offset = stepOffsets[se.meta.period] ?? 0
                sm.length = se.blob.count
                stepOffsets[se.meta.period] = sm.offset + Int64(sm.length)
                allStepMetas.append(sm)
            }
        }
        processed = end
        if processed % 50 == 0 || processed == total {
            let elapsed = Date().timeIntervalSince(startAt)
            let rate = Double(processed) / max(elapsed, 0.001)
            log(String(format: "[%d/%d] %d/%d metas · %.1fs · %.2f metas/s · 未完成条目 %d",
                       processed, total, processed, total, elapsed, rate, failures))
        }
    }

    for h in packHandles { try? h.synchronize() }
    for (_, h) in stepPackHandles { try? h.synchronize() }

    let periodEntries = allEntryMetas.sorted { a, b in
        if a.metaId != b.metaId { return a.metaId < b.metaId }
        return (periodOrder[a.period] ?? 99) < (periodOrder[b.period] ?? 99)
    }
    let stepEntries = allStepMetas.sorted { a, b in
        if a.metaId != b.metaId { return a.metaId < b.metaId }
        return (periodOrder[a.period] ?? 99) < (periodOrder[b.period] ?? 99)
    }
    var packFiles: [String: String] = [:]
    for (i, p) in allPeriods.enumerated() {
        packFiles[p.raw] = packNames[i]
    }
    let configFPs = Dictionary(uniqueKeysWithValues: allPeriods.map { ($0.raw, fingerprint) })
    let partFPs = Dictionary(uniqueKeysWithValues: allPeriods.map { ($0.raw, parts) })
    let totalBytes = periodEntries.reduce(Int64(0)) { $0 + Int64($1.length) }
    let stepBytes = stepEntries.reduce(Int64(0)) { $0 + Int64($1.length) }
    let manifest = Manifest(
        schemaVersion: 4,
        datasetFingerprint: datasetFP,
        configFingerprints: configFPs,
        partFingerprints: partFPs,
        template: template,
        packFiles: packFiles,
        stepPackFiles: stepPackNames,
        stepEntries: stepEntries,
        entries: periodEntries,
        createdAt: Date().timeIntervalSince1970,
        totalBytes: totalBytes
    )
    let encoder = JSONEncoder()
    encoder.outputFormatting = []
    let manifestData = try encoder.encode(manifest)
    try manifestData.write(to: URL(fileURLWithPath: options.outDir + "/manifest.json"), options: .atomic)

    let elapsed = Date().timeIntervalSince(startAt)
    log(String(format: "分片 %d/%d 完成：%d 条 · 完整曲线 %.1fMB · 步进快照 %d 块/%.1fMB · 用时 %.1fs · 未完成 %d",
               options.shardIndex, options.shardCount, periodEntries.count,
               Double(totalBytes) / 1048576.0, stepEntries.count, Double(stepBytes) / 1048576.0,
               elapsed, failures))

    let summary: [String: Any] = [
        "status": "ok",
        "mode": "build",
        "shardIndex": options.shardIndex,
        "shardCount": options.shardCount,
        "metas": metas.count,
        "entryCount": periodEntries.count,
        "failures": failures,
        "elapsedSeconds": elapsed,
        "datasetFingerprint": datasetFP,
        "outDir": options.outDir
    ]
    printSummary(summary)
}

func printSummary(_ obj: [String: Any]) {
    if let data = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]),
       let s = String(data: data, encoding: .utf8) {
        print(s)
    }
}

// MARK: - 分片合并

func readExact(_ handle: FileHandle, offset: Int64, length: Int) throws -> Data {
    guard length > 0 else { return Data() }
    try handle.seek(toOffset: UInt64(offset))
    var data = Data()
    data.reserveCapacity(length)
    while data.count < length {
        guard let chunk = try handle.read(upToCount: length - data.count), !chunk.isEmpty else {
            throw CLIError("分片 pack 读取不完整（offset=\(offset) length=\(length)）")
        }
        data.append(chunk)
    }
    return data
}

func runMerge(shardDirs: [String], outDir: String) throws {
    guard !shardDirs.isEmpty else { throw CLIError("--merge 需要至少一个分片目录") }
    let fm = FileManager.default
    var manifests: [(dir: String, manifest: Manifest)] = []
    for dir in shardDirs {
        let mp = dir + "/manifest.json"
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: mp)) else {
            throw CLIError("分片缺少 manifest：\(mp)")
        }
        let m = try JSONDecoder().decode(Manifest.self, from: data)
        guard m.schemaVersion == 4 else {
            throw CLIError("分片 manifest schemaVersion=\(m.schemaVersion) != 4：\(mp)")
        }
        manifests.append((dir, m))
    }
    let base = manifests[0].manifest
    for (dir, m) in manifests.dropFirst() {
        if m.datasetFingerprint != base.datasetFingerprint {
            throw CLIError("分片 datasetFingerprint 不一致：\(dir)")
        }
        if m.configFingerprints != base.configFingerprints {
            throw CLIError("分片 configFingerprints 不一致：\(dir)")
        }
        if let bp = base.partFingerprints, let mp = m.partFingerprints, bp != mp {
            throw CLIError("分片 partFingerprints 不一致：\(dir)")
        }
        if m.template != base.template {
            throw CLIError("分片 template 不一致：\(dir)")
        }
    }

    try fm.createDirectory(atPath: outDir, withIntermediateDirectories: true)
    removeOldCacheFiles(outDir)

    var sourceHandles: [String: FileHandle] = [:]
    defer { for (_, h) in sourceHandles { try? h.close() } }

    var newPackFiles: [String: String] = [:]
    var allEntries: [EntryMeta] = []
    var totalBytes: Int64 = 0
    var seen = Set<String>()

    for p in allPeriods {
        var items: [(metaId: Int, entry: EntryMeta, shardIndex: Int)] = []
        for (si, item) in manifests.enumerated() {
            for e in item.manifest.entries where e.period == p.raw {
                items.append((e.metaId, e, si))
            }
        }
        items.sort { $0.metaId < $1.metaId }
        if items.count > 1 {
            for i in 1..<items.count where items[i].metaId == items[i - 1].metaId {
                throw CLIError("分片合并存在重复条目：meta=\(items[i].metaId) period=\(p.raw)")
            }
        }
        let newName = "pack_\(p.folder)_\(UUID().uuidString).bin"
        let outPath = outDir + "/" + newName
        guard fm.createFile(atPath: outPath, contents: nil),
              let dst = try? FileHandle(forWritingTo: URL(fileURLWithPath: outPath)) else {
            throw CLIError("无法创建 pack 文件：\(outPath)")
        }
        var offset: Int64 = 0
        do {
            for it in items {
                let m = manifests[it.shardIndex].manifest
                guard let pf = m.packFiles?[p.raw] else {
                    throw CLIError("分片缺少 packFiles[\(p.raw)]：\(manifests[it.shardIndex].dir)")
                }
                let srcPath = manifests[it.shardIndex].dir + "/" + pf
                let key = "\(it.shardIndex)|\(pf)"
                let src: FileHandle
                if let existing = sourceHandles[key] {
                    src = existing
                } else {
                    guard let h = try? FileHandle(forReadingFrom: URL(fileURLWithPath: srcPath)) else {
                        throw CLIError("无法打开分片 pack：\(srcPath)")
                    }
                    sourceHandles[key] = h
                    src = h
                }
                let blob = try readExact(src, offset: it.entry.offset, length: it.entry.length)
                try dst.write(contentsOf: blob)
                var ne = it.entry
                ne.offset = offset
                ne.length = blob.count
                allEntries.append(ne)
                offset += Int64(blob.count)
                totalBytes += Int64(blob.count)
                let dedupKey = "\(it.metaId)|\(p.raw)"
                if !seen.insert(dedupKey).inserted {
                    throw CLIError("分片合并存在重复条目：meta=\(it.metaId) period=\(p.raw)")
                }
            }
            try dst.close()
        } catch {
            try? dst.close()
            throw error
        }
        newPackFiles[p.raw] = newName
        log("合并 \(p.raw)：\(items.count) 条 → \(newName)（\(offset) B）")
    }

    allEntries.sort { a, b in
        if a.metaId != b.metaId { return a.metaId < b.metaId }
        return (periodOrder[a.period] ?? 99) < (periodOrder[b.period] ?? 99)
    }

    // 合并步进快照 pack（月/季/年）
    var newStepPackFiles: [String: String] = [:]
    var allStepEntries: [StepEntryMeta] = []
    for p in allPeriods where StepTargetPeriod(rawValue: p.raw) != nil {
        var items: [(metaId: Int, entry: StepEntryMeta, shardIndex: Int)] = []
        for (si, item) in manifests.enumerated() {
            for e in item.manifest.stepEntries ?? [] where e.period == p.raw {
                items.append((e.metaId, e, si))
            }
        }
        items.sort { $0.metaId < $1.metaId }
        if items.count > 1 {
            for i in 1..<items.count where items[i].metaId == items[i - 1].metaId {
                throw CLIError("分片合并存在重复步进条目：meta=\(items[i].metaId) period=\(p.raw)")
            }
        }
        guard !items.isEmpty else { continue }
        let newName = "step_\(p.folder)_\(UUID().uuidString).bin"
        let outPath = outDir + "/" + newName
        guard fm.createFile(atPath: outPath, contents: nil),
              let dst = try? FileHandle(forWritingTo: URL(fileURLWithPath: outPath)) else {
            throw CLIError("无法创建 step pack 文件：\(outPath)")
        }
        var offset: Int64 = 0
        do {
            for it in items {
                let m = manifests[it.shardIndex].manifest
                guard let pf = m.stepPackFiles?[p.raw] else {
                    throw CLIError("分片缺少 stepPackFiles[\(p.raw)]：\(manifests[it.shardIndex].dir)")
                }
                let srcPath = manifests[it.shardIndex].dir + "/" + pf
                let key = "step|\(it.shardIndex)|\(pf)"
                let src: FileHandle
                if let existing = sourceHandles[key] {
                    src = existing
                } else {
                    guard let h = try? FileHandle(forReadingFrom: URL(fileURLWithPath: srcPath)) else {
                        throw CLIError("无法打开分片 step pack：\(srcPath)")
                    }
                    sourceHandles[key] = h
                    src = h
                }
                let blob = try readExact(src, offset: it.entry.offset, length: it.entry.length)
                try dst.write(contentsOf: blob)
                var ne = it.entry
                ne.offset = offset
                ne.length = blob.count
                allStepEntries.append(ne)
                offset += Int64(blob.count)
            }
            try dst.close()
        } catch {
            try? dst.close()
            throw error
        }
        newStepPackFiles[p.raw] = newName
        log("合并步进 \(p.raw)：\(items.count) 块 → \(newName)（\(offset) B）")
    }
    allStepEntries.sort { a, b in
        if a.metaId != b.metaId { return a.metaId < b.metaId }
        return (periodOrder[a.period] ?? 99) < (periodOrder[b.period] ?? 99)
    }
    let outManifest = Manifest(
        schemaVersion: 4,
        datasetFingerprint: base.datasetFingerprint,
        configFingerprints: base.configFingerprints,
        partFingerprints: base.partFingerprints,
        template: base.template,
        packFiles: newPackFiles,
        stepPackFiles: newStepPackFiles,
        stepEntries: allStepEntries,
        entries: allEntries,
        createdAt: Date().timeIntervalSince1970,
        totalBytes: totalBytes
    )
    let encoder = JSONEncoder()
    encoder.outputFormatting = []
    let data = try encoder.encode(outManifest)
    try data.write(to: URL(fileURLWithPath: outDir + "/manifest.json"), options: .atomic)

    let stepBytes = allStepEntries.reduce(Int64(0)) { $0 + Int64($1.length) }
    log("合并完成：\(allEntries.count) 条 · \(totalBytes) B · 步进 \(allStepEntries.count) 块 / \(stepBytes) B")
    let summary: [String: Any] = [
        "status": "ok",
        "mode": "merge",
        "entryCount": allEntries.count,
        "totalBytes": totalBytes,
        "stepEntryCount": allStepEntries.count,
        "stepTotalBytes": stepBytes,
        "outDir": outDir
    ]
    printSummary(summary)
}
