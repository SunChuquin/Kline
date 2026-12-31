//
//  StepSnapshotBuilder.swift
//  IndicatorCacheBuilder
//
//  预计算月/季/年图的周步与月/季日期快照指标末值（统一周线聚合口径）：
//  - 日期网格：月线=周线日期；季线=周线+月线日期；年线=周线+月线+季线日期（去重升序）；
//  - 形成中大周期 K 线由周线聚合（左界 weekStart >= 周期起点，右界 weekly.date <= asOf）；
//  - 快照只存该形成中 bar 的 27 条默认指标输出值（按正式缓存条目实际存在的线掩码过滤）；
//  - 每个 (metaId, 目标周期) 一个块，块格式与 iOS IndicatorDiskCache 对齐（小端）：
//      int32 version=1
//      int32 count
//      uint32 mask[4]（main / sub0 / sub1 / sub2）
//      int32 dates[count]（升序 YYYYMMDD）
//      double values[count × presentLineCount]（行优先，快照内按模板槽位升序）
//

import Foundation

enum StepTargetPeriod: String, CaseIterable {
    case monthly = "月线"
    case quarterly = "季线"
    case yearly = "年线"

    var folder: String {
        switch self {
        case .monthly: return "monthly"
        case .quarterly: return "quarterly"
        case .yearly: return "yearly"
        }
    }

    func periodStart(_ date: Int) -> Int {
        let (y, m, _) = stepYMD(date)
        switch self {
        case .monthly:
            return y * 10000 + m * 100 + 1
        case .quarterly:
            let qm = ((m - 1) / 3) * 3 + 1
            return y * 10000 + qm * 100 + 1
        case .yearly:
            return y * 10000 + 101
        }
    }
}

// MARK: - 日期工具（纯整数公历，避免逐点 Calendar 开销）

private func stepYMD(_ date: Int) -> (Int, Int, Int) {
    (date / 10000, (date / 100) % 100, date % 100)
}

private func stepDaysFromCivil(_ y0: Int, _ m: Int, _ d: Int) -> Int {
    var y = y0
    y -= m <= 2 ? 1 : 0
    let era = (y >= 0 ? y : y - 399) / 400
    let yoe = y - era * 400
    let doy = (153 * (m + (m > 2 ? -3 : 9)) + 2) / 5 + d - 1
    let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
    return era * 146097 + doe - 719468
}

private func stepCivilFromDays(_ z0: Int) -> (Int, Int, Int) {
    let z = z0 + 719468
    let era = (z >= 0 ? z : z - 146096) / 146097
    let doe = z - era * 146097
    let yoe = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365
    let y = yoe + era * 400
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100)
    let mp = (5 * doy + 2) / 153
    let d = doy - (153 * mp + 2) / 5 + 1
    let m = mp + (mp < 10 ? 3 : -9)
    return (y + (m <= 2 ? 1 : 0), m, d)
}

private func stepWeekStart(_ date: Int) -> Int {
    let (y, m, d) = stepYMD(date)
    let days = stepDaysFromCivil(y, m, d)
    // 1970-01-01 是周四（周一=0 → 3）
    let mondayIdx = ((days % 7) + 7 + 3) % 7
    let startDays = days - mondayIdx
    let (sy, sm, sd) = stepCivilFromDays(startDays)
    return sy * 10000 + sm * 100 + sd
}

// MARK: - 模板布局校验

struct StepTemplateLayout {
    let groupCounts: [Int]      // main / sub0 / sub1 / sub2
    let groupOffsets: [Int]     // 扁平 27 值中的起始下标
    let subSlots: [Int]
}

func validateStepTemplate(_ template: IndicatorTemplate) throws -> StepTemplateLayout {
    let expectedMain = ["M1", "M2", "M3", "M4", "STOR", "MIDR", "WEKR", "WEKS", "MIDS", "STOS"]
    let expectedSubs: [[String]] = [
        ["K", "D", "J", "Q", "W", "E", "R"],
        ["K", "D", "J", "Q", "W", "E", "R"],
        ["F", "A", "M"]
    ]
    guard template.main.map(\.name) == expectedMain else {
        throw CLIError("步进快照仅支持默认指标配置：主图模板线名不符 \(template.main.map(\.name))")
    }
    let subs = template.subs.sorted { $0.slot < $1.slot }
    guard subs.count == 3, subs.map(\.slot) == [0, 1, 2] else {
        throw CLIError("步进快照仅支持默认指标配置：副图槽位不符")
    }
    for i in 0..<3 where subs[i].lines.map(\.name) != expectedSubs[i] {
        throw CLIError("步进快照仅支持默认指标配置：副图\(i)线名不符 \(subs[i].lines.map(\.name))")
    }
    let counts = [template.main.count] + subs.map { $0.lines.count }
    var offsets: [Int] = []
    var acc = 0
    for c in counts { offsets.append(acc); acc += c }
    return StepTemplateLayout(groupCounts: counts, groupOffsets: offsets, subSlots: subs.map(\.slot))
}

// MARK: - 条目线掩码（与 EntryDiskCodec v2 的模板匹配保持同源）

private func matchTemplateSlots(lines: [IndicatorLine],
                                templateLines: [IndicatorTemplateLine],
                                label: String) throws -> [Int] {
    var used = Set<Int>()
    var out: [Int] = []
    for line in lines {
        let desc = IndicatorTemplateLine(line: line)
        var found: Int? = nil
        for (i, t) in templateLines.enumerated() where !used.contains(i) && t == desc {
            found = i
            break
        }
        guard let slot = found else {
            throw CLIError("步进快照：指标线未出现在共享模板中 \(label)/\(line.name)")
        }
        used.insert(slot)
        out.append(slot)
    }
    return out.sorted()
}

func stepTemplateMasks(entry: CacheEntry, template: IndicatorTemplate) throws -> [UInt32] {
    var masks: [UInt32] = []
    let mainSlots = try matchTemplateSlots(lines: entry.mainCurves, templateLines: template.main, label: "main")
    var mask: UInt32 = 0
    for s in mainSlots { mask |= (1 << UInt32(s)) }
    masks.append(mask)
    let subs = template.subs.sorted { $0.slot < $1.slot }
    for sub in subs {
        let lines = entry.subCurves[sub.slot] ?? []
        let slots = try matchTemplateSlots(lines: lines, templateLines: sub.lines, label: "sub\(sub.slot)")
        var m: UInt32 = 0
        for s in slots { m |= (1 << UInt32(s)) }
        masks.append(m)
    }
    return masks
}

// MARK: - 默认指标增量状态机（逐条镜像 tdx_eval.py 的函数语义）

private struct StepPrefixState {
    var ema12: Double? = nil
    var ema26: Double? = nil
    var emaHHV3: Double? = nil
    var emaLV3: Double? = nil
    var emaStor3: Double? = nil
    var emaMidr3: Double? = nil
    var emaWekr3: Double? = nil
    var emaWekS3: Double? = nil
    var emaMids3: Double? = nil
    var emaStos3: Double? = nil
    var lastMaTyp10: Double? = nil
    var cdjValue: Double? = nil
    var cdjK: Double? = nil
    var cdjD: Double? = nil
    var colValue: Double? = nil
    var colK: Double? = nil
    var colD: Double? = nil
    var emaF9: Double? = nil
}

@inline(__always)
private func stepEma(_ prev: Double?, _ input: Double, _ k: Double) -> (Double, Double?) {
    if input.isNaN { return (.nan, prev) }
    if let p = prev {
        let cur = input * k + p * (1.0 - k)
        return (cur, cur)
    }
    return (input, input)
}

@inline(__always)
private func stepSma(_ prev: Double?, _ input: Double) -> (Double, Double?) {
    if input.isNaN { return (.nan, prev) }
    if let p = prev {
        let cur = (1.0 * input + (3.0 - 1.0) * p) / 3.0
        return (cur, cur)
    }
    return (input, input)
}

@inline(__always)
private func stepDiv(_ x: Double, _ y: Double) -> Double {
    y == 0 ? 0.0 : x / y
}

@inline(__always)
private func rollingMax(_ arr: [Double], _ idx: Int, _ period: Int, _ current: Double) -> Double {
    let start = max(0, idx - period + 1)
    var mx = -Double.greatestFiniteMagnitude
    var cnt = 0
    if start < idx {
        for j in start..<idx {
            let v = arr[j]
            if v.isNaN { continue }
            if v > mx { mx = v }
            cnt += 1
        }
    }
    if !current.isNaN {
        if current > mx { mx = current }
        cnt += 1
    }
    return cnt > 0 ? mx : .nan
}

@inline(__always)
private func rollingMin(_ arr: [Double], _ idx: Int, _ period: Int, _ current: Double) -> Double {
    let start = max(0, idx - period + 1)
    var mn = Double.greatestFiniteMagnitude
    var cnt = 0
    if start < idx {
        for j in start..<idx {
            let v = arr[j]
            if v.isNaN { continue }
            if v < mn { mn = v }
            cnt += 1
        }
    }
    if !current.isNaN {
        if current < mn { mn = current }
        cnt += 1
    }
    return cnt > 0 ? mn : .nan
}

/// 计算当前 bar 的 27 条线输出（写进 out[模板完整顺序]），并推进 prefix 状态到包含当前 bar。
/// 公式常量逐条镜像默认 .tdx 文件与 tdx_eval.py 的运算顺序。
private func stepComputeBar(state: inout StepPrefixState,
                            idx: Int,
                            high h: Double, low l: Double, close c: Double, volume v: Double,
                            highs: [Double], lows: [Double], closes: [Double], volumes: [Double],
                            out: inout [Double]) {
    // ---- 主图 MA ----
    @inline(__always)
    func maClose(_ period: Int) -> Double {
        let start = max(0, idx - period + 1)
        var s = 0.0
        var cnt = 0
        if start < idx {
            for j in start..<idx {
                let x = closes[j]
                if !x.isNaN { s += x; cnt += 1 }
            }
        }
        if !c.isNaN { s += c; cnt += 1 }
        return cnt > 0 ? s / Double(cnt) : .nan
    }
    out[0] = maClose(5)
    out[1] = maClose(10)
    out[2] = maClose(20)
    out[3] = maClose(60)

    // ---- 主图 CMK ----
    let kCm = 2.0 / (10.0 + 1.0)
    let k3 = 2.0 / (3.0 + 1.0)
    let hhv10 = rollingMax(highs, idx, 10, h)
    let llv10 = rollingMin(lows, idx, 10, l)
    let (hv, nextHV) = stepEma(state.emaHHV3, hhv10, k3)
    state.emaHHV3 = nextHV
    let (lv, nextLV) = stepEma(state.emaLV3, llv10, k3)
    state.emaLV3 = nextLV
    let hlc = state.lastMaTyp10 ?? .nan

    let inStor = 2.0 * hv - lv
    let inMidr = hlc + hv - lv
    let inWekr = hlc * 2.0 - lv
    let inWeks = hlc * 2.0 - hv
    let inMids = hlc - hv + lv
    let inStos = 2.0 * lv - hv
    let (stor, nStor) = stepEma(state.emaStor3, inStor, k3)
    state.emaStor3 = nStor
    let (midr, nMidr) = stepEma(state.emaMidr3, inMidr, k3)
    state.emaMidr3 = nMidr
    let (wekr, nWekr) = stepEma(state.emaWekr3, inWekr, k3)
    state.emaWekr3 = nWekr
    let (weks, nWeks) = stepEma(state.emaWekS3, inWeks, k3)
    state.emaWekS3 = nWeks
    let (mids, nMids) = stepEma(state.emaMids3, inMids, k3)
    state.emaMids3 = nMids
    let (stos, nStos) = stepEma(state.emaStos3, inStos, k3)
    state.emaStos3 = nStos
    out[4] = stor
    out[5] = midr
    out[6] = wekr
    out[7] = weks
    out[8] = mids
    out[9] = stos

    // MA((H+L+C)/3, 10) 供下一根的 REF(...,1) 使用
    let typCur: Double
    if idx == 0 {
        typCur = (h + l + c) / 3.0
    } else {
        let start = max(0, idx - 9)
        var s = 0.0
        var cnt = 0
        for j in start..<idx {
            let t = (highs[j] + lows[j] + closes[j]) / 3.0
            if !t.isNaN { s += t; cnt += 1 }
        }
        let tCur = (h + l + c) / 3.0
        if !tCur.isNaN { s += tCur; cnt += 1 }
        typCur = cnt > 0 ? s / Double(cnt) : .nan
    }
    state.lastMaTyp10 = typCur

    // ---- 副图0 CDJ（9,3,1）----
    let lowMin9 = rollingMin(lows, idx, 9, l)
    let highMax9 = rollingMax(highs, idx, 9, h)
    let rsvCdj = stepDiv(c - lowMin9, highMax9 - lowMin9) * 100.0
    let (cdjVal, nCdjVal) = stepSma(state.cdjValue, rsvCdj)
    state.cdjValue = nCdjVal
    let (cdjK, nCdjK) = stepSma(state.cdjK, cdjVal)
    state.cdjK = nCdjK
    let (cdjD, nCdjD) = stepSma(state.cdjD, cdjK)
    state.cdjD = nCdjD
    let cdjJ = 3.0 * cdjK - 2.0 * cdjD
    let cdjBase = 10
    out[cdjBase] = cdjK
    out[cdjBase + 1] = cdjD
    out[cdjBase + 2] = cdjJ
    out[cdjBase + 3] = 15.0
    out[cdjBase + 4] = 85.0
    out[cdjBase + 5] = 35.0
    out[cdjBase + 6] = 65.0

    // ---- 副图1 COL（9,3,1，量能）----
    let volMin9 = rollingMin(volumes, idx, 9, v)
    let volMax9 = rollingMax(volumes, idx, 9, v)
    let rsvCol = stepDiv(v - volMin9, volMax9 - volMin9) * 100.0
    let (colVal, nColVal) = stepSma(state.colValue, rsvCol)
    state.colValue = nColVal
    let (colK, nColK) = stepSma(state.colK, colVal)
    state.colK = nColK
    let (colD, nColD) = stepSma(state.colD, colK)
    state.colD = nColD
    let colJ = 3.0 * colK - 2.0 * colD
    let colBase = 17
    out[colBase] = colK
    out[colBase + 1] = colD
    out[colBase + 2] = colJ
    out[colBase + 3] = -5.0
    out[colBase + 4] = 105.0
    out[colBase + 5] = 35.0
    out[colBase + 6] = 65.0

    // ---- 副图2 MACD（12,26,9）----
    let k12 = 2.0 / (12.0 + 1.0)
    let k26 = 2.0 / (26.0 + 1.0)
    let k9 = 2.0 / (9.0 + 1.0)
    let (e12, nE12) = stepEma(state.ema12, c, k12)
    state.ema12 = nE12
    let (e26, nE26) = stepEma(state.ema26, c, k26)
    state.ema26 = nE26
    let f = e12 - e26
    let (a, nA) = stepEma(state.emaF9, f, k9)
    state.emaF9 = nA
    let macd = (f - a) * 2.0
    let macdBase = 24
    out[macdBase] = f
    out[macdBase + 1] = a
    out[macdBase + 2] = macd

    _ = kCm
}

// MARK: - 单个 (meta, 目标周期) 快照块生成

/// 返回 (blob, snapshotCount)；无有效快照或正式条目无线可存时返回 nil。
func buildStepSnapshotBlock(target: StepTargetPeriod,
                            weeklyBars: [KlineItem],
                            monthlyBars: [KlineItem],
                            quarterlyBars: [KlineItem],
                            targetBars: [KlineItem],
                            entry: CacheEntry,
                            template: IndicatorTemplate,
                            layout: StepTemplateLayout) throws -> (blob: Data, count: Int)? {
    guard !targetBars.isEmpty, !weeklyBars.isEmpty, entry.prefetchDone else { return nil }
    let masks = try stepTemplateMasks(entry: entry, template: template)
    guard masks.count == 4 else { return nil }
    let presentLineCount = masks.reduce(0) { $0 + $1.nonzeroBitCount }
    guard presentLineCount > 0 else { return nil }

    // 1) 日期网格：周线日期 ∪ 月线日期（季/年）∪ 季线日期（年）
    var dateSet = Set<Int>()
    dateSet.reserveCapacity(weeklyBars.count + monthlyBars.count + 16)
    for b in weeklyBars { dateSet.insert(b.date) }
    if target == .quarterly || target == .yearly {
        for b in monthlyBars { dateSet.insert(b.date) }
    }
    if target == .yearly {
        for b in quarterlyBars { dateSet.insert(b.date) }
    }
    let dates = dateSet.sorted()
    guard !dates.isEmpty else { return nil }

    // 2) 预提取目标周期 OHLCV 数组与周期起点
    let n = targetBars.count
    var highs = [Double](repeating: 0, count: n)
    var lows = [Double](repeating: 0, count: n)
    var closes = [Double](repeating: 0, count: n)
    var volumes = [Double](repeating: 0, count: n)
    var turnovers = [Double](repeating: 0, count: n)
    var tStarts = [Int](repeating: 0, count: n)
    for i in 0..<n {
        let b = targetBars[i]
        highs[i] = b.high
        lows[i] = b.low
        closes[i] = b.close
        volumes[i] = b.volume
        turnovers[i] = b.turnover
        tStarts[i] = target.periodStart(b.date)
    }
    let wDates = weeklyBars.map(\.date)
    let wStarts = weeklyBars.map { stepWeekStart($0.date) }

    // 3) 日期 → 所属目标周期下标（镜像 containingIndex(to:)）
    func containingTargetIndex(_ d: Int) -> Int {
        var lo = 0
        var hi = n - 1
        var ans = n - 1
        while lo <= hi {
            let mid = (lo + hi) / 2
            if targetBars[mid].date >= d {
                ans = mid
                hi = mid - 1
            } else {
                lo = mid + 1
            }
        }
        if tStarts[ans] <= d { return ans }
        return ans > 0 ? ans - 1 : ans
    }
    var dateTargetIdx = [Int](repeating: 0, count: dates.count)
    for i in 0..<dates.count {
        dateTargetIdx[i] = containingTargetIndex(dates[i])
    }

    // 4) 统一周线聚合：weekStart >= 目标周期起始，weekly.date <= asOf
    func formingOHLCV(targetIdx: Int, asOf: Int) -> (o: Double, h: Double, l: Double, c: Double, v: Double, a: Double) {
        let pStart = tStarts[targetIdx]
        var lo = 0
        var hi = wDates.count - 1
        var start = wDates.count
        while lo <= hi {
            let mid = (lo + hi) / 2
            if wStarts[mid] >= pStart {
                start = mid
                hi = mid - 1
            } else {
                lo = mid + 1
            }
        }
        var end = -1
        if start < wDates.count {
            lo = start
            hi = wDates.count - 1
            while lo <= hi {
                let mid = (lo + hi) / 2
                if wDates[mid] <= asOf {
                    end = mid
                    lo = mid + 1
                } else {
                    hi = mid - 1
                }
            }
        }
        guard start < wDates.count, end >= start else {
            let b = targetBars[targetIdx]
            return (b.open, b.high, b.low, b.close, b.volume, b.turnover)
        }
        var high = -Double.greatestFiniteMagnitude
        var low = Double.greatestFiniteMagnitude
        var volume = 0.0
        var turnover = 0.0
        for k in start...end {
            let b = weeklyBars[k]
            if b.high > high { high = b.high }
            if b.low < low { low = b.low }
            volume += b.volume
            turnover += b.turnover
        }
        return (weeklyBars[start].open, high, low, weeklyBars[end].close, volume, turnover)
    }

    // 5) 逐目标周期推进 prefix 状态；同时按日期处理对应快照
    var state = StepPrefixState()
    var buf = [Double](repeating: .nan, count: 27)
    var flat: [Double] = []
    flat.reserveCapacity(dates.count * presentLineCount)
    var dpos = 0
    for idx in 0..<n {
        while dpos < dates.count, dateTargetIdx[dpos] <= idx {
            guard dateTargetIdx[dpos] == idx else {
                dpos += 1
                continue
            }
            let d = dates[dpos]
            let f = formingOHLCV(targetIdx: idx, asOf: d)
            var snapState = state
            stepComputeBar(state: &snapState, idx: idx, high: f.h, low: f.l, close: f.c, volume: f.v,
                           highs: highs, lows: lows, closes: closes, volumes: volumes, out: &buf)
            // 按正式条目掩码过滤并写入（组顺序：main / sub0 / sub1 / sub2）
            for gi in 0..<4 {
                let base = layout.groupOffsets[gi]
                let cnt = layout.groupCounts[gi]
                let mask = masks[gi]
                for bit in 0..<cnt where (mask & (1 << UInt32(bit))) != 0 {
                    flat.append(buf[base + bit])
                }
            }
            dpos += 1
        }
        // 推进真实目标周期 K 线的 prefix 状态（供后续周期使用）
        stepComputeBar(state: &state, idx: idx, high: highs[idx], low: lows[idx],
                       close: closes[idx], volume: volumes[idx],
                       highs: highs, lows: lows, closes: closes, volumes: volumes, out: &buf)
    }
    guard dpos == dates.count, flat.count == dates.count * presentLineCount else {
        throw CLIError("步进快照生成不完整：dates=\(dates.count) processed=\(dpos)")
    }

    // 6) 编码块（小端）
    var w = ByteWriter()
    w.writeInt32(1)
    w.writeInt32(Int32(dates.count))
    for m in masks { w.writeUInt32(m) }
    for d in dates { w.writeInt32(Int32(d)) }
    w.writeRawDoubles(flat)
    return (w.data, dates.count)
}
