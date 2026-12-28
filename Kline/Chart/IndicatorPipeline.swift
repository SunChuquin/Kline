//
//  IndicatorPipeline.swift
//  Kline
//
//  指标/预计算域：IndicatorComputationStore 状态模型 + 计算管线（3b 起包含 extension 方法）。
//  从 KlineChartView.swift 拆分而来：按"低频写入、无 .onChange 挂钩"原则打包，
//  收敛视图属性区；写入仍触发本视图 body 重绘（与原 @State 行为一致，性能中性）。
//  全部状态写入收敛在主线程（预计算循环 Task { @MainActor in } 包裹，detached 只跑纯函数）。
//

import Foundation
import SwiftUI
import Combine

/// 指标/预计算状态模型：KlineChartView 每实例一份（@StateObject 持有），
/// init 内完成跳空缺口一次性计算与 (标的, 周期) 缓存恢复（指纹一致时）。
final class IndicatorComputationStore: ObservableObject {
    // MARK: @Published（body 直接读 / 动画挂钩——若降为普通 var 渲染/动画会静默失效）
    /// 主图叠加指标曲线（渲染直接来源：mainCanvas / mainLegendRow / priceRange）
    @Published var mainCurves: [IndicatorLine] = []
    /// 后台正确计算的覆盖末端（绝对索引）：从数据开头（最左）向右逐块推进，
    /// 保证 EMA/SMA 等递归指标从第一根开始累积、数值最正确；覆盖到可见窗口末端后才替换前台近似结果。
    /// 进度条（showCoverageBar/coverageProgressBar）与 .animation(value:) 依赖此值
    @Published var bgCoverageEnd = 0

    // MARK: 普通 var（body 零读，写入不触发 objectWillChange；若未来进 body/onChange 须升 @Published）
    /// 指标已计算的覆盖区间（绝对索引，随滑动/缩放单调扩展）：
    /// 左右滑动时，只要可见窗口仍落在已覆盖范围内就复用曲线不重算，保证"已经计算过的部分不丢失"。
    /// 覆盖区间跨度超上限时（超大幅滑动）重置为当前需要区间，避免退化为全量计算
    var indicatorCoverageStart = 0
    var indicatorCoverageEnd = -1
    /// 历史指标预计算任务 token（nil = 无任务）：打开标的后分块向更久远历史预计算指标，
    /// 切换周期/标的/指标或用户交互时更新使其失效。仅管线方法读写，纯取消哨兵
    var prefetchToken: UUID? = nil
    /// 主图各指标结果缓存（class 引用，原地改 units 本就不触发重绘——原设计保留；
    /// 引用替换仅发生在缓存恢复路径，必伴随 mainCurves @Published 写）
    var mainCache = MainIndicatorCache()
    /// 缠论结构 dump 的最近一次结构指纹（空 = 尚未写盘）：结构未变不重复落盘
    var chanDumpKey = ""
    /// 主图最近一次求值区间（绝对下标 + 根数）：绘制探针用，定位通道数组与可见窗口的对齐关系
    var lastMainCalc: (start: Int, end: Int, count: Int)? = nil
    /// 主图绘制探针的最近一次键（同可见窗口不重复落盘）
    var drawProbeKey = ""

    // MARK: 【首帧引擎实验】引擎异步求值代数 token
    // 引擎求值为主线程收集请求 → 后台 Python → 主线程回填；配置/区间变化再次触发时递增代数，
    // 完成回调校验代数一致才提交，防止旧配置结果覆盖新配置（与 prefetchToken 同思路）
    /// 主图引擎求值代数
    var engineMainGen = 0
    /// 副图引擎求值代数（按 SubChartModel 实例区分，3 个副图并发互不干扰）
    var engineSubGens: [ObjectIdentifier: Int] = [:]
    /// 主图波次合并提交标记：同波次 N 个单元完成回调只触发一次组装+提交
    var mainCommitScheduled = false
    /// 已完成全量预取时所依据的**指标配置指纹**（nil = 尚未跑完）：
    /// 联动态（metaId=nil）无 ChartCacheStore 可依，靠它保证每格 (标的,周期) 同一配置只跑一次全量
    /// （否则每次手势/出现都重跑）；配置一变指纹即不一致 → 自动允许重跑一次。单图下与缓存短路互为双保险。
    var prefetchDoneFingerprint: String? = nil

    // MARK: let（init 一次定，此后只读）
    /// 全数据集预计算的跳空缺口（只在数据加载时计算一次，避免每次重绘全量扫描）
    let gaps: [GapInfo]
    /// 指标覆盖区间最大跨度：防止一次滑到很老的历史后覆盖区间扩展到全量
    let maxCoverageSpan = 2000
    /// 指标计算左侧预热根数：往前多算这一段历史，保证 MA（需前 N 根）与 EMA/SMA 等递归指标
    /// 在可见窗口内已收敛、数值准确；也避免每次拖动/缩放后全量重算。
    /// 取 50 使前台近似总计算量 ≈ 可见窗口(默认100) + 预热(50) ≈ 150 根，降低打开标的时的卡顿；
    /// 长周期指标在可见窗口前段的收敛精度会略降，由后台单次全量预取随后覆盖为正确值
    let indicatorWarmup = 50

    /// - Parameters:
    ///   - all: 全量K线（升序）
    ///   - metaId: 标的 id；nil 时跳过缓存恢复（无标的预览等场景）
    ///   - period: 当前周期（缺口计算无关周期；缓存按 (标的, 周期) 维度恢复）
    init(all: [KlineItem], metaId: Int?, period: KlinePeriod) {
        let tInit = CFAbsoluteTimeGetCurrent()
        // 全数据集预计算跳空缺口（一次计算，绘制时只按可见区间过滤）
        let tGap = CFAbsoluteTimeGetCurrent()
        self.gaps = Self.computeGaps(all)
        let gapMs = probeMs(tGap)
        // 同一标的内切换周期：从 (标的, 周期) 缓存恢复上次的计算结果与覆盖状态，
        // 保证切回该周期时已算过的部分不重算、不丢失（LRU 保留最近 3 个标的的所有周期）。
        // 仅当缓存所用指标配置指纹与当前一致时才恢复，否则视为无效、按新配置重新计算
        if let metaId {
            let tEntry = CFAbsoluteTimeGetCurrent()
            let entry = ChartCacheStore.shared.entry(for: metaId, period: period)
            let entryMs = probeMs(tEntry)
            let fingerprint = KlineChartView.currentConfigFingerprint(period: period)
            let fpMatch = entry.configFingerprint == fingerprint
            let nonEmpty = !entry.mainCurves.isEmpty
            let lenOK = entry.mainCurves.allSatisfy({ $0.values.count <= all.count })
            // 恢复条件：配置一致 + 主图曲线非空且不超出当前数据长度（空数组 allSatisfy 恒真，必须显式排除）。
            // 主库追加新 K 线后缓存曲线会短于当前数据（如周线/季线新一周/新一季）：前缀仍对应当前数据
            // （追加型更新）→ 复用并尾部补 NaN，切卡后立即显示已算历史（避免该周期几秒内只有 K 线），
            // 后台全量预取随后精确刷新；缓存长于当前数据（主库删减）不复用。
            if fpMatch, nonEmpty, lenOK {
                let aligned = entry.mainCurves.allSatisfy({ $0.values.count == all.count })
                if aligned {
                    mainCurves = entry.mainCurves
                    mainCache = entry.mainCache
                } else {
                    mainCurves = entry.mainCurves.map { Self.padLine($0, to: all.count) }
                    mainCache = Self.paddedCache(entry.mainCache, to: all.count)
                }
                indicatorCoverageStart = entry.coverageStart
                // 覆盖末端钳制到当前数据长度：缓存来自更长数据（主库变化/历史日期截断）时，
                // 不能恢复越界值，否则 calcEnd 越界使 calcData 为空、指标不显示
                indicatorCoverageEnd = min(entry.coverageEnd, all.count - 1)
                bgCoverageEnd = min(entry.bgCoverageEnd, all.count - 1)
                switchProbe("store.init meta=\(metaId) period=\(period.rawValue) rows=\(all.count) restore=true aligned=\(aligned) main=\(mainCurves.count) bgEnd=\(bgCoverageEnd) cov=\(indicatorCoverageStart)..\(indicatorCoverageEnd) entry=\(entryMs)ms gap=\(gapMs)ms init=\(probeMs(tInit))ms \(probeThread())")
            } else {
                switchProbe("store.init meta=\(metaId) period=\(period.rawValue) rows=\(all.count) restore=false fpMatch=\(fpMatch) nonEmpty=\(nonEmpty) lenOK=\(lenOK) main=\(entry.mainCurves.count) entryBg=\(entry.bgCoverageEnd) fp=\(entry.configFingerprint.prefix(16)) cur=\(fingerprint.prefix(16)) entry=\(entryMs)ms gap=\(gapMs)ms init=\(probeMs(tInit))ms \(probeThread())")
            }
        } else {
            switchProbe("store.init meta=nil period=\(period.rawValue) rows=\(all.count) restore=skip gap=\(gapMs)ms init=\(probeMs(tInit))ms \(probeThread())")
        }
    }

    /// 曲线尾部补 NaN 到指定长度（缓存曲线短于当前数据时复用前缀，用于主库追加新 K 线后的过渡显示）
    static func padLine(_ line: IndicatorLine, to length: Int) -> IndicatorLine {
        guard line.values.count < length else { return line }
        var out = line
        let missing = length - line.values.count
        out.values = line.values + Array(repeating: .nan, count: missing)
        if let v2 = line.values2 {
            out.values2 = v2 + Array(repeating: .nan, count: max(0, length - v2.count))
        }
        if let mc = line.markerColors {
            out.markerColors = mc + Array(repeating: Color.clear, count: max(0, length - mc.count))
        }
        return out
    }

    /// 主图行缓存深复制并补齐曲线长度（与 padLine 同口径，不污染 entry 内的原缓存）
    static func paddedCache(_ src: MainIndicatorCache, to length: Int) -> MainIndicatorCache {
        let c = MainIndicatorCache()
        c.units = src.units
        for (id, var set) in c.units {
            for i in set.rows.indices {
                if let line = set.rows[i].line {
                    set.rows[i].line = padLine(line, to: length)
                }
            }
            c.units[id] = set
        }
        return c
    }

    /// 跳空缺口计算（采用维护缺口列表的线性算法：缺口形成后，某根后续K线价格触及缺口区间即视为回补，
    /// 记录该K线索引为 filledIdx；从未被回补的缺口 filledIdx 为 nil（持续显示））。
    static func computeGaps(_ items: [KlineItem]) -> [GapInfo] {
        guard items.count > 1 else { return [] }
        struct Pending {
            let startIdx: Int
            let top: Double
            let bottom: Double
            let isUp: Bool
        }
        var pending: [Pending] = []
        var result: [GapInfo] = []
        for (i, cur) in items.enumerated() {
            // 当前K线触及缺口区间即回补完成，记录回补位置
            var filled: [Pending] = []
            pending.removeAll { g in
                let isFilled = cur.high >= g.bottom && cur.low <= g.top
                if isFilled { filled.append(g) }
                return isFilled
            }
            for g in filled {
                result.append(GapInfo(startIdx: g.startIdx, top: g.top, bottom: g.bottom, isUp: g.isUp, filledIdx: i))
            }
            // 与上一根K线之间形成新缺口
            if i > 0 {
                let prev = items[i - 1]
                if cur.low > prev.high {
                    pending.append(Pending(startIdx: i, top: cur.low, bottom: prev.high, isUp: true))
                } else if cur.high < prev.low {
                    pending.append(Pending(startIdx: i, top: prev.low, bottom: cur.high, isUp: false))
                }
            }
        }
        // 遍历结束后仍未回补的缺口（一直显示）
        for g in pending {
            result.append(GapInfo(startIdx: g.startIdx, top: g.top, bottom: g.bottom, isUp: g.isUp, filledIdx: nil))
        }
        return result
    }
}

// MARK: - 后台预计算（分块向历史扩展指标覆盖区间）

/// 预计算每块的指标计算请求（主线程构造，Sendable，可跨线程传给后台求值）
struct PrefetchCalcRequest {
    let calcStart: Int
    let calcEnd: Int
    let data: [KlineItem]        // 裁剪区间数据
    let volumes: [Double]        // 裁剪区间成交量
    let turnovers: [Double]      // 裁剪区间成交额
    /// 主图公式文本（仅启用的指标，按顺序；空串表示未启用/无自定义指标）
    let mainFormulas: [String]
    /// 主图公式对应的指标 id（与 mainFormulas 一一对应；.tdx id 或 MainIndicatorCache.customKey），
    /// 供主线程按 id 决定颜色/样式组装
    let mainIDs: [String]
    /// 副图请求（3 个，与 subTop/subBottom/subThird 对应）
    let subs: [SubPrefetchRequest]
}

struct SubPrefetchRequest {
    let kind: String
    /// 自定义指标公式（启用自定义时非空，优先于系统公式）
    let customFormula: String?
    /// 系统指标公式（已替换参数）
    let formula: String?
    /// VOL/AMO 的均线周期
    let volPeriods: [Int]
}

/// 后台求值结果（原始输出行，主线程再组装为 IndicatorLine）
struct PrefetchCalcResult {
    /// 与 mainFormulas 一一对应
    let main: [[TDXOutputLine]]
    /// 与 subs 一一对应（VOL/AMO 为空，主线程用成交量/成交额组装）
    let subs: [[TDXOutputLine]]
}

// MARK: - 后台预计算辅助（文件级私有）
// 后台预计算（prefetchOtherPeriod/makeFullRequest/commitToCache）为 static 上下文，
// 而本工程构建配置下实例方法无法用「裸名」引用 static 成员，故用文件级函数复用，
// 与 KlineChartView 实例内配色/命名/参数逻辑保持一致。

private let prefetchUpColor = AppColors.marketUp
private let prefetchDownColor = AppColors.marketDown
private let prefetchMa10Color = Color.orange
private let prefetchBollColor = Color(red: 0.4, green: 0.4, blue: 0.9)

private func prefetchMaColor(_ i: Int) -> Color {
    let colors = [AppColors.textPrimary.opacity(0.75), Color.orange, Color.pink, AppColors.accent,
                  Color(red: 0.9, green: 0.6, blue: 0), Color.teal, Color.purple, Color.brown]
    return colors[i % colors.count]
}

private func prefetchDisplayName(_ raw: String) -> String { raw.replacingOccurrences(of: "NOTEXT_", with: "") }

private func prefetchCustomLineColor(_ index: Int, line: TDXOutputLine, indicatorColor: Color?) -> Color {
    if let hex = line.colorHex, let c = Color(hex: hex) { return c }
    if let indicatorColor { return indicatorColor }
    let palette = [AppColors.accent, Color(red: 0.9, green: 0.35, blue: 0.1), Color(red: 0.2, green: 0.55, blue: 0.85),
                   Color(red: 0.6, green: 0.25, blue: 0.7), Color.teal, Color.pink]
    return palette[index % palette.count]
}

private func prefetchLineColor(from line: TDXOutputLine, fallback: Color) -> Color {
    if let hex = line.colorHex, let c = Color(hex: hex) { return c }
    return fallback
}

// MARK: - 主图数据驱动辅助（主图指标集合来自 .tdx，SCOPE=main）

/// 主图指标条目：启用的 .tdx 主图指标 + 主图自定义指标
struct MainIndicatorEntry {
    let id: String       // .tdx 文件名 id，或 MainIndicatorCache.customKey
    let formula: String
    let isCustom: Bool
}

/// 计算当前启用的主图指标条目（顺序：.tdx 主图 defs → 自定义）
func mainIndicatorEntries(store: SystemIndicatorStore,
                                  customStore: CustomIndicatorStore,
                                  config: ChartConfigStore,
                                  customFormula: String?,
                                  period: KlinePeriod) -> [MainIndicatorEntry] {
    guard !config.showBareK else { return [] }
    var entries: [MainIndicatorEntry] = []
    for def in store.mainIndicatorDefs(period: period) where config.mainIndicators(for: period).contains(def.id) {
        entries.append(MainIndicatorEntry(id: def.id,
                                          formula: store.formula(for: def.id, values: [:], period: period) ?? "",
                                          isCustom: false))
    }
    if let customFormula {
        entries.append(MainIndicatorEntry(id: MainIndicatorCache.customKey,
                                          formula: customFormula, isCustom: true))
    }
    return entries
}

/// 主图指标公式是否引用缠论通道（CHANBI/CHANSEG 系列）：是则求值必须用全量 K 线
func referencesChanChannel(_ formula: String) -> Bool {
    let f = formula.uppercased()
    return f.contains("CHANBI") || f.contains("CHANSEG")
}

/// 主图指标默认颜色（未被公式 COLORXXX 覆盖时使用）
private func mainLineDefaultColor(_ id: String, _ i: Int) -> Color {
    switch id {
    case "BOLL": return i == 0 ? prefetchMa10Color : prefetchBollColor
    case "SAR": return prefetchUpColor
    default: return prefetchMaColor(i)
    }
}

/// 缠论通道行（8 通道）：整行无值时也**保留行**，保证"屏幕里还有 K 线"时指标不整体隐藏
/// （结构尚未形成只会让该行画不出东西，不应导致整条指标消失）。
/// 普通指标行不受影响：31 个内置指标的整行 NaN 丢弃行为保持逐字节不变。
private func isChanRow(_ out: TDXOutputLine) -> Bool {
    out.chanKind != nil || out.breakOnNaN
}

/// 主图输出行组装为 IndicatorLine：方向性标记（如 SAR）画红绿点，其余按公式样式/颜色
private func buildMainLine(id: String, isCustom: Bool, customColor: Color?,
                           i: Int, out: TDXOutputLine) -> IndicatorLine? {
    if tdxAllNaN(out.values), !isChanRow(out) { return nil }
    let name = prefetchDisplayName(out.name)
    if out.markerDirections != nil {
        return IndicatorLine(name: name, values: out.values, color: prefetchUpColor,
                             style: .pointdot, lineWidth: 1, hideValue: out.hideValue,
                             markerColors: out.markerDirections?.map { $0 ? prefetchUpColor : prefetchDownColor })
    }
    let color: Color
    if isCustom {
        color = prefetchCustomLineColor(i, line: out, indicatorColor: customColor)
    } else {
        color = prefetchLineColor(from: out, fallback: mainLineDefaultColor(id, i))
    }
    return IndicatorLine(name: name, values: out.values, color: color,
                         style: out.style, lineWidth: out.lineWidth, hideValue: out.hideValue,
                         values2: out.values2, stickWidth: out.stickWidth,
                         breakOnNaN: out.breakOnNaN, keyIndices: out.keyIndices,
                         chanKind: out.chanKind)
}

/// VOL/AMO 量均线固定周期（0=隐藏，公式固定值，不再支持编辑）
private let volMAFixedPeriods: [Int] = [5, 10, 0, 0, 0, 0, 0, 0]

// MARK: - 缠论结构 dump（设备侧可读：Documents/chan_dump.json）

/// 通道折线端点：keyIndices（笔/段端点 bar）+ 该 bar 的曲线值
private func chanPoints(_ line: IndicatorLine?, data: [KlineItem]) -> [[String: Any]] {
    guard let line, let keys = line.keyIndices else { return [] }
    var out: [[String: Any]] = []
    out.reserveCapacity(keys.count)
    for k in keys {
        guard k >= 0, k < line.values.count, k < data.count else { continue }
        let v = line.values[k]
        guard v.isFinite else { continue }
        out.append(["idx": k, "date": data[k].date, "price": v])
    }
    return out
}

/// 合并「已确认端点」与「末笔/末段未确认端点」：同一 idx 只保留一条（共用顶点归已确认），
/// 未确认末端追加并打 `unconfirmed: true` 标记。这样 dump 的笔数/段数与拆分通道前完全一致，
/// 同时能看出哪一段按 CL-V1 顺延成了未确认。
private func mergeChanPoints(_ confirmed: [[String: Any]],
                             _ unconfirmed: [[String: Any]]) -> [[String: Any]] {
    guard !unconfirmed.isEmpty else { return confirmed }
    var out = confirmed
    let known = Set(confirmed.compactMap { $0["idx"] as? Int })
    for p in unconfirmed {
        guard let idx = p["idx"] as? Int, !known.contains(idx) else { continue }
        var q = p
        q["unconfirmed"] = true
        out.append(q)
    }
    return out.sorted { (($0["idx"] as? Int) ?? 0) < (($1["idx"] as? Int) ?? 0) }
}

/// 中枢区间：ZG/ZD 轨**连续同时有值**的一段 = 一个中枢（与绘制出来的水平轨完全同源）
private func chanCenters(_ zg: IndicatorLine?, _ zd: IndicatorLine?,
                         data: [KlineItem]) -> [[String: Any]] {
    guard let zg, let zd else { return [] }
    let n = min(min(zg.values.count, zd.values.count), data.count)
    var out: [[String: Any]] = []
    var i = 0
    while i < n {
        guard zg.values[i].isFinite, zd.values[i].isFinite else { i += 1; continue }
        let start = i
        var hi = zg.values[i]
        var lo = zd.values[i]
        while i + 1 < n, zg.values[i + 1].isFinite, zd.values[i + 1].isFinite {
            i += 1
            hi = zg.values[i]
            lo = zd.values[i]
        }
        let end = i
        out.append(["startIdx": start, "endIdx": end,
                    "startDate": data[start].date, "endDate": data[end].date,
                    "zg": hi, "zd": lo])
        i += 1
    }
    return out
}

/// 缠论结构导出：主图提交时若存在通道曲线，写 Documents/chan_dump.json（PC 侧用
/// sandbox_cli.py get chan_dump.json <本地路径> 读取）。导出的数值全部派生自最终提交的曲线，
/// 与主图实际绘制逐点同源；笔数 = 端点数 − 1、段数 = 段端点数 − 1（相邻两笔/两段共用端点 bar）。
/// 结构未变（同标的/周期/根数/端点与中枢数）不重复写盘，避免拖拽缩放期间反复落盘。
extension KlineChartView {
    func writeChanDumpIfNeeded(_ curves: [IndicatorLine]) {
        guard !sortedData.isEmpty else { return }
        let biLine = curves.first { $0.chanKind == "CHANBI" }
        let segLine = curves.first { $0.chanKind == "CHANSEG" }
        guard biLine != nil || segLine != nil else { return }
        let biPts = mergeChanPoints(chanPoints(biLine, data: sortedData),
                                    chanPoints(curves.first { $0.chanKind == "CHANBIUC" }, data: sortedData))
        let segPts = mergeChanPoints(chanPoints(segLine, data: sortedData),
                                     chanPoints(curves.first { $0.chanKind == "CHANSEGUC" }, data: sortedData))
        let biCenters = chanCenters(curves.first { $0.chanKind == "CHANBIZG" },
                                    curves.first { $0.chanKind == "CHANBIZD" }, data: sortedData)
        let segCenters = chanCenters(curves.first { $0.chanKind == "CHANSEGZG" },
                                     curves.first { $0.chanKind == "CHANSEGZD" }, data: sortedData)
        let key = "\(metaId ?? -1)|\(period.rawValue)|\(sortedData.count)"
            + "|\(sortedData[0].date)|\(sortedData[sortedData.count - 1].date)"
            + "|\(biPts.count)|\(segPts.count)|\(biCenters.count)|\(segCenters.count)"
        guard key != computation.chanDumpKey else { return }
        computation.chanDumpKey = key
        let symbol = metaId.flatMap { id in
            DatabaseManager.shared.metaList.first { $0.id == id }?.code
        } ?? "?"
        let obj: [String: Any] = [
            "symbol": symbol,
            "metaId": metaId ?? -1,
            "period": period.rawValue,
            "barCount": sortedData.count,
            "firstDate": sortedData[0].date,
            "lastDate": sortedData[sortedData.count - 1].date,
            "biCount": max(0, biPts.count - 1),
            "segCount": max(0, segPts.count - 1),
            "biCenterCount": biCenters.count,
            "segCenterCount": segCenters.count,
            "bi": biPts,
            "seg": segPts,
            "biCenters": biCenters,
            "segCenters": segCenters,
            "generatedAt": Int(Date().timeIntervalSince1970),
        ]
        guard let json = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]) else { return }
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        try? json.write(to: docs.appendingPathComponent("chan_dump.json"), options: .atomic)
    }
}

// MARK: - 主图绘制探针（设备侧可读：Documents/chan_draw_probe.json / .jsonl）

/// 记录「通道数组全局下标 -> 可见窗口局部下标 -> 画布 x」的映射，用于核对中枢矩形、
/// 封口竖线、笔折线拐点是否与 K 线柱落在同一根 bar 上（PC 侧经 KlineHTTP 读取）。
/// 只在可见窗口（或布局宽度）变化时落盘一次；同窗口不重复写。
extension KlineChartView {
    func recordChanDrawProbe(candleSpacing: CGFloat, canvasWidth: CGFloat,
                             priceMin: Double, priceMax: Double, canvasSliceCount: Int) {
        guard !sortedData.isEmpty else { return }
        let chanLines = computation.mainCurves.filter { $0.chanKind != nil }
        guard !chanLines.isEmpty else { return }
        let si = startIndex, ei = endIndex
        guard si >= 0, si <= ei, ei < sortedData.count else { return }
        let key = "\(metaId ?? -1)|\(period.rawValue)|\(si)|\(ei)|\(sortedData.count)"
            + "|\(Int((candleSpacing * 100).rounded()))"
        guard key != computation.drawProbeKey else { return }
        computation.drawProbeKey = key

        /// 绘制坐标系：局部下标 -> 画布 x（与蜡烛同一口径）
        func x(_ local: Int) -> Double { (Double(local) + 0.5) * Double(candleSpacing) }
        // 与 MainChartCanvas 同口径的抽样参数（cols/step），供修复前后对照
        let cols = max(Int(canvasWidth / 2), 1)
        let sliceCount = ei - si + 1
        let step = max(1, (sliceCount + cols - 1) / cols)

        var curveObjs: [[String: Any]] = []
        for line in chanLines {
            var o: [String: Any] = [
                "name": line.name,
                "chanKind": line.chanKind ?? "?",
                "valuesCount": line.values.count,
                "values2Count": line.values2?.count ?? -1,
                "breakOnNaN": line.breakOnNaN,
                "keyCount": line.keyIndices?.count ?? -1,
                "keyFirstGlobal": line.keyIndices?.first ?? -1,
                "keyLastGlobal": line.keyIndices?.last ?? -1,
                // 曲线数组是否与数据等长：false 表示曲线是旧长度的陈旧结果
                "aligned": line.values.count == sortedData.count,
            ]
            // k 关键下标：全局 -> mainKeyIndices 之后的局部（只留窗口内）
            if let keys = line.keyIndices {
                let inside = keys.filter { $0 >= si && $0 <= ei }
                o["keysInWindow"] = inside.count
                o["keysSample"] = inside.prefix(6).map {
                    ["g": $0, "l": $0 - si, "x": x($0 - si)] as [String: Any]
                }
            }
            // 摊平值在窗口内的连续有值段（全局/局部/取值/绘制 x 范围）
            var runs: [[String: Any]] = []
            let upper = min(ei, line.values.count - 1)
            var runCount = 0, singleBarRuns = 0, outOfBandRuns = 0
            // 抽样集合对照：修复前 = step 采样 ∪ 末根 ∪ 关键下标；修复后 = 再把每段首末与段后 NaN 断点并入
            var pickedBefore = Set(Array(stride(from: 0, to: sliceCount, by: step)))
            pickedBefore.insert(sliceCount - 1)
            if let keys = line.keyIndices {
                for g in keys where g >= si && g <= ei { pickedBefore.insert(g - si) }
            }
            var pickedAfter = pickedBefore
            var i = si
            while i <= upper {
                guard line.values[i].isFinite else { i += 1; continue }
                let s = i
                while i + 1 <= upper, line.values[i + 1].isFinite { i += 1 }
                runCount += 1
                if s == i { singleBarRuns += 1 }
                if line.values[s] < priceMin || line.values[s] > priceMax { outOfBandRuns += 1 }
                pickedAfter.insert(s - si)
                pickedAfter.insert(i - si)
                if i + 1 <= upper { pickedAfter.insert(i + 1 - si) }
                if runs.count < 24 {
                    runs.append(["gStart": s, "gEnd": i, "lStart": s - si, "lEnd": i - si,
                                 "xStart": x(s - si), "xEnd": x(i - si), "v": line.values[i]])
                }
                i += 1
            }
            o["valueRunsInWindow"] = runs
            o["runsInWindowCount"] = runCount
            o["singleBarRuns"] = singleBarRuns
            o["outOfBandRuns"] = outOfBandRuns
            // 中枢轨道行：越界段在绘制层被钳到画布边缘（虚线 + 降透明度），此处记录钳制计数作为证据
            let rail = KlineChartView.isChanRail(line.chanKind)
            o["isRail"] = rail
            if rail {
                o["railRunsInWindow"] = runCount
                o["railClampedRuns"] = outOfBandRuns
                o["railInBandRuns"] = runCount - outOfBandRuns
            }
            o["pickedBeforeCount"] = pickedBefore.count
            o["pickedAfterCount"] = pickedAfter.count
            o["pickedBeforeSample"] = pickedBefore.sorted().prefix(8).map { $0 + si }
            o["pickedAfterSample"] = pickedAfter.sorted().prefix(8).map { $0 + si }
            // 每段是否真的还有绘制点：修复前后各算一次（>=2 点才能画线，单 bar 段由补画横线兜底）
            o["runsDrawableBefore"] = runs.prefix(24).filter { r in
                let a = r["gStart"] as? Int ?? 0, b = r["gEnd"] as? Int ?? 0
                let cnt = (a...b).filter { pickedBefore.contains($0 - si) }.count
                return cnt >= 2 || (cnt == 1 && a == b)
            }.count
            o["runsDrawableAfter"] = runs.prefix(24).filter { r in
                let a = r["gStart"] as? Int ?? 0, b = r["gEnd"] as? Int ?? 0
                let cnt = (a...b).filter { pickedAfter.contains($0 - si) }.count
                return cnt >= 2 || (cnt == 1 && a == b)
            }.count
            curveObjs.append(o)
        }

        // 已知中枢样例：距可见窗口最近的笔中枢（全数组扫描，与 chan_dump.json 同源同序）
        var centerSample: [String: Any] = [:]
        if let zg = chanLines.first(where: { $0.chanKind == "CHANBIZG" }),
           let zd = chanLines.first(where: { $0.chanKind == "CHANBIZD" }) {
            let n = min(min(zg.values.count, zd.values.count), sortedData.count)
            var best: (g0: Int, g1: Int)? = nil
            var i = 0
            while i < n {
                guard zg.values[i].isFinite, zd.values[i].isFinite else { i += 1; continue }
                let s = i
                while i + 1 < n, zg.values[i + 1].isFinite, zd.values[i + 1].isFinite { i += 1 }
                let e = i
                if best == nil || abs(s - si) < abs(best!.g0 - si) { best = (s, e) }
                i += 1
            }
            if let b = best {
                // K 线价格带：中枢 [zd, zg] 必须落在该 bar 区间内，否则说明通道值与 bar 未对齐
                var barHigh = -Double.infinity
                var barLow = Double.infinity
                for k in b.g0...b.g1 {
                    barHigh = max(barHigh, sortedData[k].high)
                    barLow = min(barLow, sortedData[k].low)
                }
                let zgV = zg.values[b.g0], zdV = zd.values[b.g0]
                centerSample = [
                    "kind": "CHANBI",
                    "globalStart": b.g0, "globalEnd": b.g1,
                    "localStart": b.g0 - si, "localEnd": b.g1 - si,
                    "inWindow": b.g0 <= ei && b.g1 >= si,
                    "xStart": x(b.g0 - si), "xEnd": x(b.g1 - si),
                    "startDate": sortedData[b.g0].date, "endDate": sortedData[b.g1].date,
                    "zg": zgV, "zd": zdV,
                    "barHigh": barHigh, "barLow": barLow,
                    "zgInBand": zgV >= barLow && zgV <= barHigh,
                    "zdInBand": zdV >= barLow && zdV <= barHigh,
                    // 映射口径：绘制下标 = 全局下标 - startIndex，故映射差 = -startIndex
                    "mappingDelta": -si,
                ]
            }
        }

        let calc = computation.lastMainCalc
        // y 轴挤压证据：可见窗口内 K 线自身价格带 vs 实际 y 轴范围（K 线占比 = kBand / yBand）
        let winHigh = (si...ei).map { sortedData[$0].high }.max() ?? 0
        let winLow = (si...ei).map { sortedData[$0].low }.min() ?? 0
        let yBand = priceMax - priceMin
        let obj: [String: Any] = [
            "generatedAt": Int(Date().timeIntervalSince1970),
            "metaId": metaId ?? -1,
            "period": period.rawValue,
            "eval": ["calcStart": calc?.start ?? -1, "calcEnd": calc?.end ?? -1, "calcCount": calc?.count ?? -1],
            // 主图抽样口径：cols = Int(宽度/2)，step = ceil(可见根数/cols)
            "draw": ["cols": cols, "step": step, "sliceCount": sliceCount],
            "aligned": chanLines.allSatisfy { $0.values.count == sortedData.count },
            "visible": [
                "startIndex": si, "endIndex": ei, "barCount": sortedData.count, "count": count,
                "canvasSliceCount": canvasSliceCount,
                "firstDate": sortedData[si].date, "lastDate": sortedData[ei].date,
                "candleSpacing": Double(candleSpacing), "canvasWidth": Double(canvasWidth),
                "priceMin": priceMin, "priceMax": priceMax,
                "kLow": winLow, "kHigh": winHigh, "kBand": winHigh - winLow, "yBand": yBand,
                "kRatio": (winHigh - winLow) / max(yBand, 0.000001),
                "xFirstCandle": x(0), "xLastCandle": x(ei - si),
            ],
            "curves": curveObjs,
            "centerSample": centerSample,
        ]
        guard let json = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]) else { return }
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        try? json.write(to: docs.appendingPathComponent("chan_draw_probe.json"), options: .atomic)
        // 追加到 jsonl：保留最近若干次可见窗口，便于对照不同区间（超 400KB 从头写）
        var record = json
        record.append(0x0A)
        let jsonl = docs.appendingPathComponent("chan_draw_probe.jsonl")
        let existing = ((try? FileManager.default.attributesOfItem(atPath: jsonl.path))?[.size] as? Int) ?? 0
        if existing > 400_000 {
            try? record.write(to: jsonl, options: .atomic)
        } else if let handle = try? FileHandle(forWritingTo: jsonl) {
            handle.seekToEndOfFile()
            handle.write(record)
            try? handle.close()
        } else {
            try? record.write(to: jsonl, options: .atomic)
        }
        let calcText = calc.map { "\($0.start)...\($0.end)(\($0.count))" } ?? "?"
        let spacingText = String(format: "%.3f", Double(candleSpacing))
        DebugLogger.shared.log("[ChanProbe] 可见=\(si)...\(ei)(\(ei - si + 1)) 求值=\(calcText) "
            + "曲线=\(chanLines.count) step=\(step)/cols=\(cols) "
            + "中枢g=\(centerSample["globalStart"] ?? "?") "
            + "l=\(centerSample["localStart"] ?? "?") x=\(centerSample["xStart"] ?? "?") "
            + "宽度=\(Int(canvasWidth)) 间距=\(spacingText)")
    }
}

/// 主图各指标按「输出行」缓存计算结果：每个输出行（如一条 MA）独立缓存，
/// 例如 MA 组加一根 MA120，只有那一行的单元文本变化，其余 9 条均线复用缓存。
/// 数据变化（切换周期/标的）会重建 K 线页并重置此缓存，天然全量重算。
final class MainIndicatorCache {
    /// 单个指标的缓存：公式快照 + 拆分的输出行单元 + 每行结果
    struct UnitSet {
        /// 上次生成 units 时的完整公式文本（参数变则变，触发重新拆分）
        var formulaKey = ""
        var units: [TDXOutputLineUnit] = []
        var rows: [Row] = []
    }
    /// 单行缓存：该行单元文本 + 计算结果
    struct Row {
        var key = ""
        var line: IndicatorLine? = nil
    }
    /// 按指标 id（.tdx 文件名）缓存各主图指标的单元结果；数据驱动，新增指标自动加入
    var units: [String: UnitSet] = [:]
    /// 主图自定义指标的固定缓存 key（区别于 .tdx 系统指标）
    static let customKey = "__custom__"

    /// 草稿模式深复制：units 是值类型字典/结构体数组，赋值即独立副本，避免污染全量缓存
    func copyForDraft() -> MainIndicatorCache {
        let c = MainIndicatorCache()
        c.units = units
        return c
    }
}


// MARK: - KlineChartView 指标/预计算管线方法（3b 从 KlineChartView.swift 拆分，private 放宽为 internal）

extension KlineChartView {

    /// 当前数据身份（标的-周期-根数-首尾日期）：用于判断共享副图模型里的曲线是否属于当前数据
    var dataOwnerKey: String {
        let first = sortedData.first?.date ?? 0
        let last = sortedData.last?.date ?? 0
        return "\(metaId.map(String.init) ?? "0")-\(period.rawValue)-\(sortedData.count)-\(first)-\(last)"
    }

    /// 前台引擎波次合并键：必须带数据身份（标的/周期/根数/首尾日期）与求值区间。
    /// 只按根数/区间合并时，同一帧内不同标的（如切卡瞬间当前页与邻卡、新旧视图残留）相同根数的请求
    /// 会被合并成一次 Python 求值、串用第一份 bars，导致指标曲线错乱/不完整
    func waveBarsKey(calcStart: Int, calcEnd: Int) -> String {
        "wave|\(dataOwnerKey)|\(calcStart)|\(calcEnd)"
    }

    func displayName(_ raw: String) -> String { raw.replacingOccurrences(of: "NOTEXT_", with: "") }

    func customLineColor(_ index: Int, line: TDXOutputLine, indicatorColor: Color?) -> Color {
        if let hex = line.colorHex, let c = Color(hex: hex) { return c }
        if let indicatorColor { return indicatorColor }
        let palette = [AppColors.accent, Color(red: 0.9, green: 0.35, blue: 0.1), Color(red: 0.2, green: 0.55, blue: 0.85),
                       Color(red: 0.6, green: 0.25, blue: 0.7), Color.teal, Color.pink]
        return palette[index % palette.count]
    }

    // MARK: - 指标计算区间（裁剪）

    /// 指标计算区间的起点索引（绝对，需要区间）：可见窗口起点往前推预热长度，最小为 0
    var indicatorCalcStart: Int { max(0, startIndex - computation.indicatorWarmup) }
    /// 指标计算区间的终点索引（绝对，需要区间）：覆盖到可见窗口末端即可
    var indicatorCalcEnd: Int { max(indicatorCalcStart, endIndex) }

    /// 本次指标计算区间：与已覆盖区间合并（只扩不缩），并更新覆盖状态。
    /// 可见窗口落在已覆盖范围内时直接复用已覆盖区间 → 缓存键不变 → 不重算、不倒退；
    /// 需要区间超出已覆盖且扩展后跨度超上限时保持已覆盖区间，避免丢弃已算的全量历史
    func mergedCalcRange(needStart: Int, needEnd: Int) -> (start: Int, end: Int) {
        if computation.indicatorCoverageEnd >= 0 {
            // 需要区间完全落在已覆盖范围内：直接复用已覆盖区间（不重算、不倒退）
            if needStart >= computation.indicatorCoverageStart && needEnd <= computation.indicatorCoverageEnd {
                return (computation.indicatorCoverageStart, computation.indicatorCoverageEnd)
            }
            // 需要区间超出已覆盖：尝试扩展（只扩不缩）；扩展后跨度超上限时保持已覆盖区间
            let mergedStart = min(computation.indicatorCoverageStart, needStart)
            let mergedEnd = max(computation.indicatorCoverageEnd, needEnd)
            if mergedEnd - mergedStart + 1 <= computation.maxCoverageSpan {
                computation.indicatorCoverageStart = mergedStart
                computation.indicatorCoverageEnd = mergedEnd
                return (mergedStart, mergedEnd)
            }
            return (computation.indicatorCoverageStart, computation.indicatorCoverageEnd)
        }
        computation.indicatorCoverageStart = needStart
        computation.indicatorCoverageEnd = needEnd
        return (needStart, needEnd)
    }

    /// 取 [start...end] 一段作为指标计算数据（越界/空数据安全）
    func calcData(from start: Int, to end: Int) -> [KlineItem] {
        guard !sortedData.isEmpty, start <= end, end < sortedData.count else { return [] }
        return Array(sortedData[start...end])
    }

    /// 把「裁剪区间」的计算结果填充回全量长度：前段/后段用 NaN 占位（markerColors 用透明色占位），
    /// 绘制与取值处本就跳过 NaN，因此既有索引逻辑保持不变，只是计算量大幅下降
    func padToFull(_ line: IndicatorLine, calcStart: Int, calcEnd: Int) -> IndicatorLine {
        guard calcStart > 0 || calcEnd < sortedData.count - 1 else { return line }
        var values = Array(repeating: Double.nan, count: calcStart) + line.values
        let missing = sortedData.count - values.count
        if missing > 0 { values += Array(repeating: Double.nan, count: missing) }
        var result = line
        result.values = values
        if let v2 = line.values2 {
            var values2 = Array(repeating: Double.nan, count: calcStart) + v2
            let v2Missing = sortedData.count - values2.count
            if v2Missing > 0 { values2 += Array(repeating: Double.nan, count: v2Missing) }
            result.values2 = values2
        }
        if let mc = line.markerColors {
            var colors = Array(repeating: Color.clear, count: calcStart) + mc
            let colorMissing = sortedData.count - colors.count
            if colorMissing > 0 { colors += Array(repeating: Color.clear, count: colorMissing) }
            result.markerColors = colors
        }
        return result
    }

    func recomputeMainCurves(force: Bool = false) {
        let tMain = CFAbsoluteTimeGetCurrent()
        let metaTag = metaId.map(String.init) ?? "-"
        // 指标/设置面板打开期间不计算（全量计算开销大），只标记主图待重算，关闭返回后再算
        if menuIsOpen {
            switchProbe("main.skip menuOpen meta=\(metaTag) p=\(period.rawValue) force=\(force)")
            editorUI.pendingMainRefresh = true; return
        }
        // 拖拽期间禁止任何指标重算（重算随总 K 数线性增长，是拖拽卡顿根源）；
        // force=true 用于用户显式切换/修改指标，确保立即生效
        if !force, drag.isDragging {
            switchProbe("main.skip dragging meta=\(metaTag) p=\(period.rawValue)")
            drag.needsRefreshAfterDrag = true; return
        }
        // 主图放大（全屏裸K）：不计算任何主图指标
        if mainFullscreen { computation.mainCurves = []; return }
        // 后台正确计算已覆盖整个可见窗口且指标配置未变（如退出放大恢复显示）：
        // 直接从缓存恢复完整曲线，避免在主线程全量重算所有主图指标造成明显卡顿。
        // 配置真正变化时指纹不一致，不会命中恢复，照常走下方 force 重算
        if computation.bgCoverageEnd >= endIndex - 1, let metaId = metaId {
            let entry = ChartCacheStore.shared.entry(for: metaId, period: period)
            let aligned = entry.mainCurves.allSatisfy { $0.values.count == sortedData.count }
            // 前缀可用（缓存短于当前数据，如主库追加新 K 线）：允许差 1 根，init 已补齐到当前长度
            let prefix = !entry.mainCurves.isEmpty
                && entry.mainCurves.allSatisfy { $0.values.count <= sortedData.count }
            let fpMatch = entry.configFingerprint == Self.currentConfigFingerprint(period: self.period)
            let entryBgOK = entry.bgCoverageEnd >= endIndex - 1
            if fpMatch, entryBgOK, !entry.mainCurves.isEmpty, aligned || prefix {
                if aligned {
                    computation.mainCurves = entry.mainCurves
                    computation.mainCache = entry.mainCache
                }
                switchProbe("main.cacheRestore hit meta=\(metaId) p=\(period.rawValue) force=\(force) aligned=\(aligned) prefix=\(prefix) lines=\(entry.mainCurves.count) bgEnd=\(entry.bgCoverageEnd) elapsed=\(probeMs(tMain))ms")
                return
            }
            switchProbe("main.cacheRestore miss meta=\(metaId) p=\(period.rawValue) force=\(force) fpMatch=\(fpMatch) entryBgOK=\(entryBgOK) nonEmpty=\(!entry.mainCurves.isEmpty) aligned=\(aligned) prefix=\(prefix) lines=\(entry.mainCurves.count) entryBg=\(entry.bgCoverageEnd) endIdx=\(endIndex)")
        }
        // 后台正确计算已覆盖整个可见窗口（从数据开头起算，数值最正确）：
        // 未强制重算时直接复用后台结果；指标配置变化（force）时用正确覆盖区间重算，避免退化为近似
        let bgCovered = computation.bgCoverageEnd >= endIndex
        // 数据追加后旧曲线长度会短于数据：此时即使"已覆盖"也不能复用，否则可见窗口右移即整行消失
        let aligned = computation.mainCurves.allSatisfy { $0.values.count == sortedData.count }
        // 滑动复核审计：每次重算入口记录一次决策依据（滑动期间应命中下面的复用分支，不触发 chan 计算）
        DebugLogger.shared.log("[ChanCalc] 求值复核 si=\(startIndex) ei=\(endIndex) bgEnd=\(computation.bgCoverageEnd) force=\(force) curves=\(computation.mainCurves.count) aligned=\(aligned) covered=\(bgCovered)")
        if bgCovered, !force, !computation.mainCurves.isEmpty, aligned {
            switchProbe("main.reuse covered meta=\(metaTag) p=\(period.rawValue) lines=\(computation.mainCurves.count) elapsed=\(probeMs(tMain))ms")
            return
        }
        // 后台尚未覆盖可见窗口（如缩放到全部 / 滑到未算区域）：不在此同步计算近似指标，
        // 同步计算量随可见 K 数线性增长，显示全部时会阻塞主线程卡顿；保持当前已覆盖曲线，
        // 未覆盖部分渲染时因 NaN 自然显示裸K，由后台 prefetch 继续推进覆盖后替换
        if !force, !bgCovered, !computation.mainCurves.isEmpty, aligned {
            switchProbe("main.reuse notCovered meta=\(metaTag) p=\(period.rawValue) lines=\(computation.mainCurves.count) elapsed=\(probeMs(tMain))ms")
            return
        }
        var curves: [IndicatorLine] = []
        var didScheduleAsyncMainWave = false
        if !config.showBareK {
            let store = SystemIndicatorStore.shared
            let custom = activeCustomIndicator
            // 计算区间选择（同 recomputeSub）：
            // - 正确覆盖（bgCovered）用全量已覆盖区间；
            // - 关闭图表指标预热（个人中心性能开关）时：直接一次计算完整历史 [0...末根]（训练态限制到训练日）；
            // - 否则 mergedCalcRange 近似前台（可见+50根预热），全量由后台预取随后覆盖。
            var calcStart: Int
            var calcEnd: Int
            if bgCovered {
                calcStart = 0
                // 钳制到当前数据长度：防止覆盖末端越界使 calcData 返回空、主图指标整片消失
                calcEnd = min(computation.bgCoverageEnd, sortedData.count - 1)
            } else if !DebugPerfSwitches.chartWarmupEnabled {
                let fullEnd = max(0, sortedData.count - 1)
                calcStart = 0
                calcEnd = trainingMaxDate == nil ? fullEnd : max(0, min(indicatorCalcEnd, fullEnd))
                computation.indicatorCoverageStart = 0
                computation.indicatorCoverageEnd = calcEnd
            } else {
                (calcStart, calcEnd) = mergedCalcRange(needStart: indicatorCalcStart, needEnd: indicatorCalcEnd)
            }

            // 数据驱动：主图指标集合来自 .tdx（SCOPE=main），只计算已启用的，按输出行缓存
            let entries = mainIndicatorEntries(store: store, customStore: customStore,
                                               config: config, customFormula: custom?.formula,
                                               period: self.period)
            // 缠论通道是整段历史算法（笔/段/中枢依赖全量 K 线），可见窗口切片会得到不同结构：
            // 只要启用了引用通道的主图指标，求值区间强制全量，保证与 chan.py CL-V1 逐项一致
            if !sortedData.isEmpty, entries.contains(where: { referencesChanChannel($0.formula) }) {
                calcStart = 0
                calcEnd = sortedData.count - 1
            }
            // 绘制探针：记录本次主图求值区间（绝对下标 + 根数）
            computation.lastMainCalc = (calcStart, calcEnd, calcEnd - calcStart + 1)
            let customColor = customStore.indicators.first { $0.id == config.activeCustomIndicatorID(for: self.period) }?.color
            let activeIDs = Set(entries.map { $0.id })
            // ===== 【首帧引擎实验】原 Swift 前台主图求值（2026-10-12 临时注释禁用，真机体验反馈后决定去留）=====
            // for entry in entries {
            //     curves += mainRows(for: entry.id, enabled: true, formula: entry.formula,
            //                        calcStart: calcStart, calcEnd: calcEnd,
            //                        build: { i, out in
            //                            buildMainLine(id: entry.id, isCustom: entry.isCustom,
            //                                          customColor: entry.isCustom ? customColor : nil,
            //                                          i: i, out: out)
            //                        })
            // }
            // ===== 引擎路径：缓存有单元的条目按单元粒度提交；formulaKey 变化（首开/改指标）的
            //       条目按公式文本直接进波次（text_eval 内部拆分，免独立 split 轮次）——
            //       两条路同帧合并为一次 Python call，完成后回填单元缓存并提交 =====
            let (pending, formulaLevel) = collectMainPendingUnits(entries: entries, calcStart: calcStart, calcEnd: calcEnd)
            assembleMainCurvesFromCache(into: &curves, entries: entries)
            switchProbe("main.compute meta=\(metaTag) p=\(period.rawValue) force=\(force) bgCovered=\(bgCovered) calc=\(calcStart)..\(calcEnd) entries=\(entries.count) cachedLines=\(curves.count) pendingUnits=\(pending.count) formulaLevel=\(formulaLevel.count) elapsed=\(probeMs(tMain))ms \(probeThread())")
            if !formulaLevel.isEmpty {
                didScheduleAsyncMainWave = true
                evaluateMainFormulasViaEngine(formulaLevel, entries: entries, customColor: customColor,
                                              calcStart: calcStart, calcEnd: calcEnd)
            }
            if !pending.isEmpty {
                didScheduleAsyncMainWave = true
                evaluateMainPendingViaEngine(pending, entries: entries, customColor: customColor,
                                             calcStart: calcStart, calcEnd: calcEnd)
            }
            // 清理已禁用/不再使用的指标缓存，避免残留占用
            for key in computation.mainCache.units.keys where !activeIDs.contains(key) {
                computation.mainCache.units[key] = nil
            }
        } else {
            // 裸K：不显示指标，清空自定义缓存（其余指标缓存保留，切回裸K时复用）
            computation.mainCache.units[MainIndicatorCache.customKey] = nil
            if !DebugPerfSwitches.chartWarmupEnabled {
                let fullEnd = max(0, sortedData.count - 1)
                computation.indicatorCoverageStart = 0
                computation.indicatorCoverageEnd = trainingMaxDate == nil ? fullEnd : max(0, min(indicatorCalcEnd, fullEnd))
            }
        }
        commitMainCurves(curves)
        switchProbe("main.commit meta=\(metaTag) p=\(period.rawValue) force=\(force) lines=\(curves.count) asyncWave=\(didScheduleAsyncMainWave) elapsed=\(probeMs(tMain))ms \(probeThread())")
        // 关闭预热且没有异步主图波次（裸K/无公式）：直接标记覆盖完成，后续滑动复用全量结果
        if !DebugPerfSwitches.chartWarmupEnabled, !didScheduleAsyncMainWave {
            markDirectFullCoverageIfNeeded()
        }
    }

    /// 关闭图表指标预热时：前台一次性全历史计算完成后，标记覆盖完成，
    /// 让后续拖动/缩放直接复用本次结果，不再启动后台全量预取。
    private func markDirectFullCoverageIfNeeded() {
        guard !DebugPerfSwitches.chartWarmupEnabled, !sortedData.isEmpty else { return }
        let covered = max(0, min(computation.indicatorCoverageEnd, sortedData.count - 1))
        computation.bgCoverageEnd = max(computation.bgCoverageEnd, covered)
        if let metaId {
            let e = ChartCacheStore.shared.entry(for: metaId, period: period)
            // 旧缓存来自其它长度的数据：先重置其覆盖末端与完成标记，避免越界/误判
            let sameDataLength = e.mainCurves.allSatisfy { $0.values.count == sortedData.count }
                && e.bgCoverageEnd <= sortedData.count - 1
            if !sameDataLength {
                e.bgCoverageEnd = 0
                e.prefetchDone = false
            }
            e.bgCoverageEnd = max(e.bgCoverageEnd, covered)
            if covered >= sortedData.count - 1 {
                e.prefetchDone = true
                e.isPrefetching = false
            }
        }
        if covered >= sortedData.count - 1 {
            computation.prefetchDoneFingerprint = Self.currentConfigFingerprint(period: period)
        }
    }

    /// 主图提交：写 mainCurves + (标的, 周期) 缓存写回。
    /// 原 recomputeMainCurves 末尾提交块抽为公共提交点——引擎异步完成回填后也走此提交，
    /// 内容与原实现逐行一致（原位置已注释见 recomputeMainCurves 末行）
    func commitMainCurves(_ curves: [IndicatorLine]) {
        computation.mainCurves = curves
        // 缠论结构 dump（无通道曲线时内部直接返回；结构未变不重复写盘）
        writeChanDumpIfNeeded(curves)
        // 写回 (标的, 周期) 缓存：切走再回来时恢复主图曲线与覆盖状态，不重复计算
        if let metaId = metaId {
            let store = ChartCacheStore.shared
            let fp = Self.currentConfigFingerprint(period: self.period)
            // 配置已变：先失效旧缓存（清完成标记/覆盖/曲线），避免旧配置的“已完成”被误用
            if store.invalidateIfConfigChanged(metaId: metaId, period: period, currentFingerprint: fp) {
                // 本视图预计算进度也归零，避免写回 max 把缓存覆盖末端顶回旧值（否则恢复后 bgCovered 误判、副图空白）
                computation.bgCoverageEnd = 0
                // 取消仍在跑的旧后台任务（其 request/增量状态属于旧配置），并立即用新配置重启，
                // 否则旧任务会以旧配置结果覆盖新配置曲线（切换指标后点击主图副图被清空/错乱）
                klineDebug("[KlineDebug] 主图配置变化 bgCoverageEnd=0 重启prefetch")
                computation.prefetchToken = nil
                startPrefetch()
            }
            let e = store.entry(for: metaId, period: period)
            // 旧缓存来自其它长度的数据（主库变化/历史日期截断）：不继承其覆盖末端与完成标记，
            // 否则 startPrefetch 会误判已全量而跳过，指标停留在近似曲线（切卡后加载不完整）
            let sameDataLength = e.mainCurves.allSatisfy { $0.values.count == sortedData.count }
                && e.bgCoverageEnd <= sortedData.count - 1
            if !sameDataLength {
                e.bgCoverageEnd = 0
                e.prefetchDone = false
            }
            e.mainCurves = computation.mainCurves
            e.mainCache = computation.mainCache
            e.coverageStart = computation.indicatorCoverageStart
            e.coverageEnd = computation.indicatorCoverageEnd
            // 覆盖末端只增不减（同一数据长度内），避免后台/旧任务已算得更远时被本次写回往回推
            e.bgCoverageEnd = max(e.bgCoverageEnd, computation.bgCoverageEnd)
            e.configFingerprint = fp
        }
    }

    // MARK: - 【首帧引擎实验】主图引擎求值路径

    /// 主图过期单元（输出行缓存 key 不一致的单元），供引擎批量求值
    private struct MainPendingUnit {
        let entryIndex: Int
        let unitIndex: Int
        let text: String              // 单元公式文本（Python 拆分产物；回填时与缓存当前文本核对防错位）
    }

    /// 同步收集主图求值请求。返回 (pending, formulaLevel)：
    /// - pending：缓存已有单元且 key 不一致的行（单元粒度，直接可提交波次）；
    /// - formulaLevel：formulaKey 变化（首开/改指标）的条目——缓存先标新 key、units 置空，
    ///   按公式文本整体进波次（text_eval 内部拆分），完成后由回填写回单元缓存。
    private func collectMainPendingUnits(entries: [MainIndicatorEntry],
                                         calcStart: Int, calcEnd: Int)
        -> (pending: [MainPendingUnit], formulaLevel: [(entryIndex: Int, entry: MainIndicatorEntry)]) {
        var pending: [MainPendingUnit] = []
        var formulaLevel: [(entryIndex: Int, entry: MainIndicatorEntry)] = []
        for (ei, entry) in entries.enumerated() {
            let formulaKey = "\(entry.formula)|\(calcStart)|\(calcEnd)"
            var cache = computation.mainCache.units[entry.id] ?? MainIndicatorCache.UnitSet()
            if cache.formulaKey != formulaKey {
                cache.formulaKey = formulaKey
                cache.units = []
                cache.rows = []
                computation.mainCache.units[entry.id] = cache
                formulaLevel.append((ei, entry))
            } else {
                for (ui, unit) in cache.units.enumerated()
                where ui < cache.rows.count && cache.rows[ui].key != unit.text {
                    pending.append(MainPendingUnit(entryIndex: ei, unitIndex: ui, text: unit.text))
                }
            }
        }
        return (pending, formulaLevel)
    }

    /// 主图 formula 级引擎求值（首开/改指标路径）：公式文本直接进波次（免独立 split 轮次，
    /// text_eval 内部拆分），完成回调把单元文本+各行结果写回单元缓存并统一提交。
    private func evaluateMainFormulasViaEngine(_ formulas: [(entryIndex: Int, entry: MainIndicatorEntry)],
                                               entries: [MainIndicatorEntry],
                                               customColor: Color?,
                                               calcStart: Int, calcEnd: Int) {
        let calcData = calcData(from: calcStart, to: calcEnd)
        guard !calcData.isEmpty, !formulas.isEmpty else { return }
        guard KlinePythonBridge.shared.isReady else {
            engineReadyRetry { self.recomputeMainCurves() }
            return
        }
        computation.engineMainGen += 1
        let gen = computation.engineMainGen
        let barsKey = waveBarsKey(calcStart: calcStart, calcEnd: calcEnd)
        let tSubmit = CFAbsoluteTimeGetCurrent()
        switchProbe("main.engine submitFormulas meta=\(metaId.map(String.init) ?? "-") p=\(period.rawValue) gen=\(gen) calc=\(calcStart)..\(calcEnd) bars=\(calcData.count) count=\(formulas.count)")
        for f in formulas {
            PyTDXWave.shared.submitFormula(barsKey: barsKey, data: calcData, formulaText: f.entry.formula) { units in
                // 代数不一致 = 求值期间配置/区间已变化再触发，丢弃本批结果
                guard self.computation.engineMainGen == gen else { return }
                let entry = entries[f.entryIndex]
                var cache = self.computation.mainCache.units[entry.id] ?? MainIndicatorCache.UnitSet()
                guard cache.formulaKey == "\(entry.formula)|\(calcStart)|\(calcEnd)" else { return }
                // 回填单元缓存：文本（后续改参数走单元粒度增量）+ 各行结果（成功且非全 NaN 才写 line）
                cache.units = units.map { TDXOutputLineUnit(name: $0.name, text: $0.text) }
                cache.rows = units.enumerated().map { i, unit in
                    var row = MainIndicatorCache.Row()
                    if unit.error == nil, let out = unit.lines.last,
                       let built = buildMainLine(id: entry.id, isCustom: entry.isCustom,
                                                 customColor: entry.isCustom ? customColor : nil,
                                                 i: i, out: out),
                       !self.allNaN(built.values) || isChanRow(out) {
                        row.key = unit.text
                        row.line = self.padToFull(built, calcStart: calcStart, calcEnd: calcEnd)
                    }
                    return row
                }
                self.computation.mainCache.units[entry.id] = cache
                switchProbe("main.engine formulaCallback meta=\(self.metaId.map(String.init) ?? "-") p=\(self.period.rawValue) entry=\(entry.id) gen=\(gen) units=\(units.count) elapsed=\(probeMs(tSubmit))ms")
                self.scheduleMainCommit(entries: entries)
            }
        }
    }

    /// 从单元缓存组装主图曲线（镜像 mainRows 尾部：已算好的行按 entries 顺序追加）
    private func assembleMainCurvesFromCache(into curves: inout [IndicatorLine], entries: [MainIndicatorEntry]) {
        for entry in entries {
            guard let cache = computation.mainCache.units[entry.id] else { continue }
            for row in cache.rows {
                if let line = row.line { curves.append(line) }
            }
        }
    }

    /// 主图引擎求值：主线程收集请求 → 后台 Python 批量求值（一次 call）→ 主线程回填缓存并提交。
    /// 引擎未就绪 → ensureOnce + 轮询重试
    private func evaluateMainPendingViaEngine(_ pending: [MainPendingUnit],
                                              entries: [MainIndicatorEntry],
                                              customColor: Color?,
                                              calcStart: Int, calcEnd: Int) {
        let calcData = calcData(from: calcStart, to: calcEnd)
        guard !calcData.isEmpty, !pending.isEmpty else { return }
        guard KlinePythonBridge.shared.isReady else {
            engineReadyRetry { self.recomputeMainCurves() }
            return
        }
        computation.engineMainGen += 1
        let gen = computation.engineMainGen
        // 与前台同构的一次求值波次：主图全部过期单元 + 同帧副图请求由 PyTDXWave
        // 合并为**一次** Python call（bars 只零拷贝一份），结果按下标发回各请求方
        let barsKey = waveBarsKey(calcStart: calcStart, calcEnd: calcEnd)
        let tSubmit = CFAbsoluteTimeGetCurrent()
        switchProbe("main.engine submitUnits meta=\(metaId.map(String.init) ?? "-") p=\(period.rawValue) gen=\(gen) calc=\(calcStart)..\(calcEnd) bars=\(calcData.count) count=\(pending.count)")
        for p in pending {
            PyTDXWave.shared.submit(barsKey: barsKey, data: calcData, unitText: p.text) { r in
                // 代数不一致 = 求值期间配置/区间已变化再触发，丢弃本批结果
                guard self.computation.engineMainGen == gen else {
                    DebugLogger.shared.log("[PyTDXBridge] 诊断 主图completion丢弃 gen=\(gen) cur=\(self.computation.engineMainGen) unit=\(p.unitIndex)")
                    return
                }
                guard case .success(let outs) = r else {
                    if case .failure(let msg) = r {
                        DebugLogger.shared.log("[PyTDXBridge] 主图单元 '\(p.text.prefix(24))' 求值失败：\(msg)")
                    }
                    return // 失败不锁 key → 下次 recompute 自动重试
                }
                // 回填单元缓存（镜像 mainRows：key 先行锁定防反复重试，line 仅成功且非全 NaN 时写入）
                let entry = entries[p.entryIndex]
                guard var cache = self.computation.mainCache.units[entry.id],
                      p.unitIndex < cache.units.count, p.unitIndex < cache.rows.count,
                      cache.units[p.unitIndex].text == p.text else {
                    let why = self.computation.mainCache.units[entry.id] == nil ? "缺cache" :
                        (p.unitIndex >= (self.computation.mainCache.units[entry.id]?.units.count ?? 0) ? "越界" : "text不匹配")
                    DebugLogger.shared.log("[PyTDXBridge] 诊断 主图回填失败 entry=\(entry.id) unit=\(p.unitIndex) 原因=\(why)")
                    return
                }
                cache.rows[p.unitIndex].key = p.text
                if let out = outs.last,
                   let built = buildMainLine(id: entry.id, isCustom: entry.isCustom,
                                             customColor: entry.isCustom ? customColor : nil,
                                             i: p.unitIndex, out: out),
                   !self.allNaN(built.values) || isChanRow(out) {
                    cache.rows[p.unitIndex].line = self.padToFull(built, calcStart: calcStart, calcEnd: calcEnd)
                } else {
                    let nanCount = outs.last.map { $0.values.filter { !$0.isNaN }.count } ?? -1
                    DebugLogger.shared.log("[PyTDXBridge] 诊断 主图回填line=nil entry=\(entry.id) unit=\(p.unitIndex) outs=\(outs.count) 有效值=\(nanCount)")
                    cache.rows[p.unitIndex].line = nil
                }
                self.computation.mainCache.units[entry.id] = cache
                switchProbe("main.engine unitCallback meta=\(self.metaId.map(String.init) ?? "-") p=\(self.period.rawValue) entry=\(entry.id) unit=\(p.unitIndex) gen=\(gen) elapsed=\(probeMs(tSubmit))ms")
                self.scheduleMainCommit(entries: entries)
            }
        }
    }

    /// 主图合并提交：同波次各单元完成回调都只回填缓存，最后一个回填完后统一组装+提交一次
    /// （N 个单元只触发一次 mainCurves 写；拖拽中不提交，松手后 recompute 从缓存组装）
    private func scheduleMainCommit(entries: [MainIndicatorEntry]) {
        guard !computation.mainCommitScheduled else { return }
        computation.mainCommitScheduled = true
        let tSched = CFAbsoluteTimeGetCurrent()
        DispatchQueue.main.async {
            let drift = probeMs(tSched)
            self.computation.mainCommitScheduled = false
            guard !self.drag.isDragging else {
                DebugLogger.shared.log("[PyTDXBridge] 诊断 主图commit跳过(拖拽中)")
                return
            }
            // 后台全量预取已按当前配置完成：忽略迟到的前台预热波次提交，
            // 避免近似曲线覆盖已经算好的全历史曲线（关闭全量缓存时新切标的更容易触发该竞态）
            if DebugPerfSwitches.chartWarmupEnabled,
               self.computation.bgCoverageEnd >= self.sortedData.count - 1,
               self.computation.prefetchDoneFingerprint == Self.currentConfigFingerprint(period: self.period) {
                DebugLogger.shared.log("[PyTDXBridge] 忽略迟到的预热主图提交（全量预取已完成）")
                return
            }
            var curves: [IndicatorLine] = []
            let tCommit = CFAbsoluteTimeGetCurrent()
            self.assembleMainCurvesFromCache(into: &curves, entries: entries)
            DebugLogger.shared.log("[PyTDXBridge] 诊断 主图commit 组装=\(curves.count)行")
            self.commitMainCurves(curves)
            switchProbe("main.engine commit meta=\(self.metaId.map(String.init) ?? "-") p=\(self.period.rawValue) lines=\(curves.count) schedDelay=\(drift)ms commit=\(probeMs(tCommit))ms")
            if !DebugPerfSwitches.chartWarmupEnabled {
                // 关闭预热：本次前台波次已是完整历史，标记完成，不再启动后台预取
                self.markDirectFullCoverageIfNeeded()
                return
            }
            self.kickPrefetchAfterWarmup()
        }
    }

    /// 前台预热波次落盘后再启动后台全量预取（联动多图 tile 需要，无论是否带 metaId）：
    /// 保证顺序「先预热（可见+预热近似，快速上屏）→ 再全量（精确历史曲线）」，
    /// 且让预热波次的引擎调用先入队，避免全量抢跑把队列占满（用户实证"多图都是全量"）。
    /// 去重交给 startPrefetch 的配置指纹守卫（同一配置全量一次）；预热波次落盘是
    /// 「引擎已空出来」的可靠时点，比定时器稳，且天然对该格的所有并发提交幂等。
    private func kickPrefetchAfterWarmup() {
        guard metaId == nil || isLinkedTile else { return }
        // 由 startPrefetch 内部指纹守卫兜底：同一配置已全量 → 直接返回；换指标后指纹变 → 再跑一次
        startPrefetch()
    }

    /// 引擎未就绪：ensureOnce 后每 0.25s 轮询，就绪即重试（上限 10s）。
    /// 引擎未安装等永久失败场景由上限兜底——期间指标由 Swift 后台预计算补齐
    func engineReadyRetry(attempt: Int = 0, retry: @escaping () -> Void) {
        KlinePythonBridge.shared.ensureOnce()
        if attempt > 40 {
            DebugLogger.shared.log("[PyTDXBridge] 等待引擎就绪超时（10s），本轮放弃重试（Swift 后台预计算兜底）")
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
            if KlinePythonBridge.shared.isReady {
                retry()
            } else {
                self.engineReadyRetry(attempt: attempt + 1, retry: retry)
            }
        }
    }

    /// 整行是否全为 NaN（周期为 0 的 MA 行等）
    func allNaN(_ values: [Double]) -> Bool { values.allSatisfy { $0.isNaN } }

    /// 公式输出行颜色：优先公式 COLORXXX，否则用默认配色
    func lineColor(from line: TDXOutputLine, fallback: Color) -> Color {
        if let hex = line.colorHex, let c = Color(hex: hex) { return c }
        return fallback
    }

    func recomputeSub(_ m: SubChartModel, force: Bool = false) {
        let tSub = CFAbsoluteTimeGetCurrent()
        let slotIdx = m === subTop ? 0 : (m === subBottom ? 1 : 2)
        let metaTag = metaId.map(String.init) ?? "-"
        // 诊断：每次调用都打印（含调用来源栈），定位曲线被清空的具体路径
        klineDebug("[KlineDebug] recomputeSub调用 \(m.kind) 现curves=\(m.curves.count) force=\(force) bgEnd=\(computation.bgCoverageEnd) endIdx=\(endIndex) mainFS=\(mainFullscreen) 栈:\(Thread.callStackSymbols.prefix(3).joined(separator:" < "))")
        // 指标/设置面板打开期间不计算（全量计算开销大），只标记该副图待重算，关闭返回后再算
        if menuIsOpen {
            switchProbe("sub.skip menuOpen kind=\(m.kind) slot=\(slotIdx) meta=\(metaTag) p=\(period.rawValue) force=\(force)")
            if !editorUI.pendingSubCharts.contains(where: { $0 === m }) { editorUI.pendingSubCharts.append(m) }
            return
        }
        // 拖拽期间禁止任何指标重算（重算随总 K 数线性增长，是拖拽卡顿根源）；
        // force=true 用于用户显式切换/修改指标，确保立即生效
        if !force, drag.isDragging {
            switchProbe("sub.skip dragging kind=\(m.kind) slot=\(slotIdx) meta=\(metaTag) p=\(period.rawValue)")
            drag.needsRefreshAfterDrag = true; return
        }
        // 主图放大模式：副图不显示也不计算指标值（退出放大时重新计算）
        if mainFullscreen {
            if !m.curves.isEmpty { klineDebug("[KlineDebug] 清空(mainFullscreen): \(m.kind)") }
            m.curves = []
            m.titleName = m.kind
            return
        }
        // 诊断：进入 recomputeSub 时曲线已为空（说明之前被某路径清空）
        if m.curves.isEmpty { klineDebug("[KlineDebug] recomputeSub进入时空: \(m.kind) bgEnd=\(computation.bgCoverageEnd) endIdx=\(endIndex) force=\(force)") }
        // 后台正确计算已覆盖整个可见窗口且指标配置未变（如退出放大恢复显示）：
        // 直接从缓存恢复该槽位完整曲线，避免在主线程全量重算副图指标造成明显卡顿。
        // 配置真正变化时指纹不一致，不会命中恢复，照常走下方 force 重算
        if computation.bgCoverageEnd >= endIndex - 1, let metaId = metaId {
            let entry = ChartCacheStore.shared.entry(for: metaId, period: period)
            let slot = m === subTop ? 0 : (m === subBottom ? 1 : 2)
            let fpMatch = entry.configFingerprint == Self.currentConfigFingerprint(period: self.period)
            let entryBgOK = entry.bgCoverageEnd >= endIndex - 1
            let rawCurves = entry.subCurves[slot]
            let nonEmpty = !(rawCurves?.isEmpty ?? true)
            let lenOK = rawCurves?.allSatisfy({ $0.values.count <= sortedData.count }) ?? false
            if fpMatch, entryBgOK, nonEmpty, lenOK, let curves = rawCurves {
                // 缓存曲线短于当前数据（主库追加新 K 线）：尾部补 NaN 复用前缀，先完整显示已算历史
                let padded = curves.allSatisfy({ $0.values.count == sortedData.count })
                    ? curves : curves.map { IndicatorComputationStore.padLine($0, to: sortedData.count) }
                klineDebug("[KlineDebug] 恢复缓存: \(m.kind) curves=\(padded.count)")
                m.curves = padded
                m.curvesOwner = dataOwnerKey
                let customInd = customStore.indicators.first { $0.id == m.activeCustomID }
                m.titleName = (m.isCustom ? customInd?.name : nil) ?? m.kind
                m.color = customInd?.color ?? Color(hex: "0050FF")!
                switchProbe("sub.cacheRestore hit kind=\(m.kind) slot=\(slot) meta=\(metaId) p=\(period.rawValue) force=\(force) curves=\(padded.count) entryBg=\(entry.bgCoverageEnd) elapsed=\(probeMs(tSub))ms")
                return
            }
            switchProbe("sub.cacheRestore miss kind=\(m.kind) slot=\(slot) meta=\(metaId) p=\(period.rawValue) force=\(force) fpMatch=\(fpMatch) entryBgOK=\(entryBgOK) curves=\(rawCurves?.count ?? -1) lenOK=\(lenOK) entryBg=\(entry.bgCoverageEnd) bgEnd=\(computation.bgCoverageEnd) endIdx=\(endIndex)")
        }
        // 后台正确计算已覆盖整个可见窗口：未强制重算时直接复用；指标变化（force）时用正确覆盖区间重算。
        // 注意：m.curves 是跨周期共享的副图模型曲线，切换周期/配置/标的后可能残留其它数据的旧曲线
        // （长度可能与当前一致，但数据身份不同）。此时绝不能因 bgCovered 提前返回，必须按当前数据重算，
        // 否则副图显示的是上一个标的/周期的曲线（指标错乱、不完整）
        let bgCovered = computation.bgCoverageEnd >= endIndex
        let curvesMatchCurrentData = m.curves.allSatisfy { $0.values.count == sortedData.count }
        let curvesOwnedByCurrent = m.curvesOwner == dataOwnerKey
        if bgCovered, !force, !m.curves.isEmpty, curvesMatchCurrentData, curvesOwnedByCurrent {
            klineDebug("[KlineDebug] return(bgCovered) \(m.kind) curves=\(m.curves.count)")
            switchProbe("sub.reuse covered kind=\(m.kind) slot=\(slotIdx) meta=\(metaTag) p=\(period.rawValue) curves=\(m.curves.count) elapsed=\(probeMs(tSub))ms")
            return
        }
        // 后台尚未覆盖可见窗口：不在此同步计算近似指标（显示全部时会卡顿），
        // 保持当前已覆盖曲线，未覆盖部分渲染时因 NaN 自然显示为空，由后台 prefetch 补齐
        if !force, !bgCovered, !m.curves.isEmpty, curvesMatchCurrentData, curvesOwnedByCurrent {
            klineDebug("[KlineDebug] return(未覆盖) \(m.kind) curves=\(m.curves.count)")
            switchProbe("sub.reuse notCovered kind=\(m.kind) slot=\(slotIdx) meta=\(metaTag) p=\(period.rawValue) curves=\(m.curves.count) elapsed=\(probeMs(tSub))ms")
            return
        }
        klineDebug("[KlineDebug] 进入计算 \(m.kind) 旧curves=\(m.curves.count) bgCovered=\(bgCovered) 匹配=\(curvesMatchCurrentData) force=\(force)")
        let custom = customStore.indicators.first { $0.id == m.activeCustomID }
        // 计算区间选择：
        // - 正确覆盖（bgCovered）用全量已覆盖区间；否则 mergedCalcRange 近似前台（可见+预热）。
        // - 【2026-10-16 修正】原「联动隔离+force 首开用全量 [0...count-1]」例外已删除：
        //   Swift 求值时代全量前台计算毫秒级，下沉 Python 后 A8 上要等数秒（真机实证）。
        //   前台只算可见+预热快速上屏，全量正确性由后台单次全量预取随后覆盖。
        let (calcStart, calcEnd): (Int, Int)
        if bgCovered {
            calcStart = 0
            // 钳制到当前数据长度：防止覆盖末端越界使 calcData 返回空、副图指标整片消失
            calcEnd = min(computation.bgCoverageEnd, sortedData.count - 1)
        } else if !DebugPerfSwitches.chartWarmupEnabled {
            let fullEnd = max(0, sortedData.count - 1)
            calcStart = 0
            calcEnd = trainingMaxDate == nil ? fullEnd : max(0, min(indicatorCalcEnd, fullEnd))
            computation.indicatorCoverageStart = 0
            computation.indicatorCoverageEnd = max(computation.indicatorCoverageEnd, calcEnd)
        } else {
            (calcStart, calcEnd) = mergedCalcRange(needStart: indicatorCalcStart, needEnd: indicatorCalcEnd)
        }
        let calcData = calcData(from: calcStart, to: calcEnd)
        switchProbe("sub.compute kind=\(m.kind) slot=\(slotIdx) meta=\(metaTag) p=\(period.rawValue) force=\(force) bgCovered=\(bgCovered) calc=\(calcStart)..\(calcEnd) bars=\(calcData.count) oldCurves=\(m.curves.count) elapsed=\(probeMs(tSub))ms \(probeThread())")
        var curves: [IndicatorLine] = []
        if m.activeCustomID != nil, let custom {
            // ===== 【首帧引擎实验】原 Swift 前台求值（2026-10-12 临时注释禁用，真机体验反馈后决定去留）=====
            // if let lines = try? TDXFormulaEngine.evaluate(formula: custom.formula, data: calcData) {
            //     for (i, line) in lines.enumerated() {
            //         let built = IndicatorLine(name: displayName(line.name), values: line.values,
            //                                   color: customLineColor(i, line: line, indicatorColor: custom.color),
            //                                   style: line.style, lineWidth: line.lineWidth, hideValue: line.hideValue)
            //         curves.append(padToFull(built, calcStart: calcStart, calcEnd: calcEnd))
            //     }
            // }
            // ===== 引擎替代路径：完成回调内组装并提交 =====
            evaluateSubViaEngine(m, formula: custom.formula, custom: custom,
                                 calcStart: calcStart, calcEnd: calcEnd, calcData: calcData)
            return
        } else if m.kind == "VOL" || m.kind == "AMO" {
            let isAmo = m.kind == "AMO"
            let baseAll = isAmo ? turnovers : volumes
            // 始终裁剪到 [calcStart...calcEnd]，padToFull 会补齐前后 NaN 到全量长度
            let baseSlice = baseAll.isEmpty ? [] : Array(baseAll[calcStart...min(calcEnd, baseAll.count - 1)])
            curves.append(padToFull(IndicatorLine(name: m.kind, values: baseSlice,
                                                  color: isAmo ? upColor : downColor,
                                                  style: .stick, lineWidth: 1, hideValue: false, barColor: .candle),
                                    calcStart: calcStart, calcEnd: calcEnd))
            for (i, p) in volMAFixedPeriods.enumerated() where p > 0 {
                curves.append(padToFull(IndicatorLine(name: "MA\(p)", values: ChartSeries.ma(values: baseSlice, period: p),
                                                      color: maColor(i), style: .solid, lineWidth: 1, hideValue: false),
                                        calcStart: calcStart, calcEnd: calcEnd))
            }
        } else {
                // ===== 【首帧引擎实验】原 Swift 前台求值（2026-10-12 临时注释禁用，真机体验反馈后决定去留）=====
                // if let formula = SystemIndicatorStore.shared.formula(for: m.kind, values: [:], period: self.period),
                //    let lines = try? TDXFormulaEngine.evaluate(formula: formula, data: calcData) {
                //     for (i, line) in lines.enumerated() {
                //         guard !allNaN(line.values) else { continue }
                //         let built = IndicatorLine(name: displayName(line.name), values: line.values,
                //                                   color: lineColor(from: line, fallback: maColor(i)),
                //                                   style: line.style, lineWidth: line.lineWidth,
                //                                   hideValue: line.hideValue,
                //                                   barColor: line.colorStick ? .sign : .fixed,
                //                                   markerColors: line.markerDirections?.map { $0 ? upColor : downColor })
                //         curves.append(padToFull(built, calcStart: calcStart, calcEnd: calcEnd))
                //     }
                // }
                // ===== 引擎替代路径：完成回调内组装并提交 =====
                if let formula = SystemIndicatorStore.shared.formula(for: m.kind, values: [:], period: self.period) {
                    evaluateSubViaEngine(m, formula: formula, custom: nil,
                                         calcStart: calcStart, calcEnd: calcEnd, calcData: calcData)
                    return
                }
        }
        // VOL/AMO 与无公式路径：保持同步提交；引擎路径在完成回调经 commitSubCurves 提交
        let tSyncCommit = CFAbsoluteTimeGetCurrent()
        commitSubCurves(m, curves: curves, custom: custom)
        switchProbe("sub.syncCommit kind=\(m.kind) slot=\(slotIdx) meta=\(metaTag) p=\(period.rawValue) curves=\(curves.count) commit=\(probeMs(tSyncCommit))ms total=\(probeMs(tSub))ms")
    }

    /// 副图提交：防空保护 + (标的, 周期) 缓存写回。
    /// 原 recomputeSub 末尾提交块抽为公共提交点——引擎异步完成回填后也走此提交，
    /// 内容与原实现逐行一致（原位置见 recomputeSub 末段）
    func commitSubCurves(_ m: SubChartModel, curves: [IndicatorLine], custom: CustomIndicator?) {
        // 后台全量预取已按当前配置完成：忽略迟到的前台预热副图提交，避免近似曲线覆盖全历史曲线
        if DebugPerfSwitches.chartWarmupEnabled,
           computation.bgCoverageEnd >= sortedData.count - 1,
           computation.prefetchDoneFingerprint == Self.currentConfigFingerprint(period: self.period) {
            DebugLogger.shared.log("[PyTDXBridge] 忽略迟到的预热副图提交 \(m.kind)（全量预取已完成）")
            return
        }
        // 防空保护：重算结果为空（如公式在裁剪区间求值失败/裁剪数据异常）时保留旧曲线，
        // 避免副图被清空变空白；后台分块预计算随后会用正确结果覆盖。
        // 例外：旧曲线属于其它标的/周期数据（共享副图模型残留）时不能保留，否则显示的是上一个标的的曲线
        if !curves.isEmpty || m.curves.isEmpty || m.curvesOwner != dataOwnerKey {
            m.curves = curves
            m.curvesOwner = dataOwnerKey
            m.titleName = (m.isCustom ? custom?.name : nil) ?? m.kind
            m.color = custom?.color ?? Color(hex: "0050FF")!
        } else {
            klineDebug("[KlineDebug] 防空:计算空保留旧 \(m.kind) 旧=\(m.curves.count)")
        }
        // 写回 (标的, 周期) 缓存：副图曲线按槽位存储，切回该周期时直接恢复
        if let metaId = metaId {
            let store = ChartCacheStore.shared
            let fp = Self.currentConfigFingerprint(period: self.period)
            // 配置已变：失效旧缓存并同步本地覆盖状态，取消旧后台任务后用新配置重启，
            // 否则本地 bgCoverageEnd 保持旧大值会导致 startPrefetch 误判已算完而跳过重算
            if store.invalidateIfConfigChanged(metaId: metaId, period: period, currentFingerprint: fp) {
                klineDebug("[KlineDebug] 副图配置变化(\(m.kind)) bgCoverageEnd=0 重启prefetch | 三副图count=[\(subTop.curves.count),\(subBottom.curves.count),\(subThird.curves.count)] 当前m=\(m.curves.count)")
                computation.bgCoverageEnd = 0
                computation.prefetchToken = nil
                startPrefetch()
            }
            let e = store.entry(for: metaId, period: period)
            let slot = m === subTop ? 0 : (m === subBottom ? 1 : 2)
            e.subCurves[slot] = m.curves
            e.configFingerprint = fp
        }
        // 关闭预热时：副图前台波次同样按完整历史求值，提交后直接标记覆盖完成
        if !DebugPerfSwitches.chartWarmupEnabled {
            markDirectFullCoverageIfNeeded()
        }
    }

    /// 副图引擎求值：主线程取公式文本 → 后台 Python（解析+求值全在 Python）→ 主线程组装提交。
    /// 引擎未就绪 → ensureOnce + 轮询重试
    private func evaluateSubViaEngine(_ m: SubChartModel, formula: String, custom: CustomIndicator?,
                                      calcStart: Int, calcEnd: Int, calcData: [KlineItem]) {
        guard !calcData.isEmpty else {
            commitSubCurves(m, curves: [], custom: custom)
            return
        }
        guard KlinePythonBridge.shared.isReady else {
            switchProbe("sub.engine notReady kind=\(m.kind) meta=\(metaId.map(String.init) ?? "-") p=\(period.rawValue) → retry")
            engineReadyRetry { self.recomputeSub(m) }
            return
        }
        let key = ObjectIdentifier(m)
        computation.engineSubGens[key, default: 0] += 1
        let gen = computation.engineSubGens[key] ?? 0
        // 波次提交：与同帧主图请求合并为一次 Python call（bars 共享一份）
        let barsKey = waveBarsKey(calcStart: calcStart, calcEnd: calcEnd)
        let tSubmit = CFAbsoluteTimeGetCurrent()
        switchProbe("sub.engine submit kind=\(m.kind) custom=\(custom != nil) meta=\(metaId.map(String.init) ?? "-") p=\(period.rawValue) gen=\(gen) calc=\(calcStart)..\(calcEnd) bars=\(calcData.count) formulaLen=\(formula.count)")
        PyTDXWave.shared.submit(barsKey: barsKey, data: calcData, unitText: formula) { r in
            let cbElapsed = probeMs(tSubmit)
            // 代数不一致 = 求值期间配置/区间已变化再触发，丢弃本批结果
            guard self.computation.engineSubGens[key] == gen else {
                DebugLogger.shared.log("[PyTDXBridge] 诊断 副图completion丢弃 kind=\(m.kind) gen=\(gen) cur=\(self.computation.engineSubGens[key] ?? -1)")
                switchProbe("sub.engine drop kind=\(m.kind) gen=\(gen) cur=\(self.computation.engineSubGens[key] ?? -1) elapsed=\(cbElapsed)ms")
                return
            }
            guard case .success(let outs) = r else {
                if case .failure(let msg) = r {
                    DebugLogger.shared.log("[PyTDXBridge] 副图 \(m.kind) 引擎求值失败：\(msg)")
                    switchProbe("sub.engine fail kind=\(m.kind) elapsed=\(cbElapsed)ms err=\(msg.prefix(80))")
                }
                return
            }
            let tAssemble = CFAbsoluteTimeGetCurrent()
            var curves: [IndicatorLine] = []
            if custom != nil {
                // 自定义指标组装（与原 custom 分支逐行一致）
                for (j, out) in outs.enumerated() {
                    let built = IndicatorLine(name: self.displayName(out.name), values: out.values,
                                              color: self.customLineColor(j, line: out, indicatorColor: custom?.color),
                                              style: out.style, lineWidth: out.lineWidth, hideValue: out.hideValue)
                    curves.append(self.padToFull(built, calcStart: calcStart, calcEnd: calcEnd))
                }
            } else {
                // 系统指标组装（与原 system 分支逐行一致）
                for (j, out) in outs.enumerated() {
                    guard !self.allNaN(out.values) else { continue }
                    let built = IndicatorLine(name: self.displayName(out.name), values: out.values,
                                              color: self.lineColor(from: out, fallback: self.maColor(j)),
                                              style: out.style, lineWidth: out.lineWidth,
                                              hideValue: out.hideValue,
                                              barColor: out.colorStick ? .sign : .fixed,
                                              markerColors: out.markerDirections?.map { $0 ? self.upColor : self.downColor })
                    curves.append(self.padToFull(built, calcStart: calcStart, calcEnd: calcEnd))
                }
            }
            // 拖拽中不提交，松手后 recompute 补齐
            guard !self.drag.isDragging else {
                DebugLogger.shared.log("[PyTDXBridge] 诊断 副图commit跳过(拖拽中) kind=\(m.kind) 组装=\(curves.count)行")
                return
            }
            DebugLogger.shared.log("[PyTDXBridge] 诊断 副图commit kind=\(m.kind) 组装=\(curves.count)行")
            let assembleMs = probeMs(tAssemble)
            let tCommit = CFAbsoluteTimeGetCurrent()
            self.commitSubCurves(m, curves: curves, custom: custom)
            switchProbe("sub.engine callback kind=\(m.kind) gen=\(gen) elapsed=\(cbElapsed)ms assemble=\(assembleMs)ms commit=\(probeMs(tCommit))ms curves=\(curves.count)")
        }
    }

    /// 打开标的后，在后台分块正确计算全部历史指标：
    /// 前台已先显示当前可见窗口的近似值（Python 波次求值）；随后后台**单次全量** Python 调用
    /// 算完整段历史（总计算量 = 1N，零拷贝 bin 通道），完成后一次性替换前台近似曲线。
    /// 用户交互（拖动/缩放）或切换周期/标的/指标时 token 失效，任务自动停止。
    /// 增量状态机与 Swift 分块降级已删除（2026-10-15 用户决策）：图表指标计算唯一路径 = Python 引擎
    func startPrefetch() {
        let tStart = CFAbsoluteTimeGetCurrent()
        let metaTag = metaId.map(String.init) ?? "-"
        // 图表指标预热关闭：不做两段式（前台预热+后台全量预取），打开图表直接一次算完整历史
        guard DebugPerfSwitches.chartWarmupEnabled else { return }
        guard !sortedData.isEmpty, !mainFullscreen, computation.prefetchToken == nil else {
            if computation.prefetchToken != nil {
                switchProbe("prefetch skip busy meta=\(metaTag) p=\(period.rawValue)")
            }
            return
        }
        // 本实例（= 一个 (标的,周期)）已按**当前配置**跑完一次全量 → 直接复用：
        // 联动态（metaId=nil）没有 ChartCacheStore 短路，靠这条内存指纹保证「同一配置只跑一次全量」；
        // 配置变化后指纹不一致 → 放行重跑一次。单图模式下与下面缓存短路互为双保险。
        let fingerprint = Self.currentConfigFingerprint(period: period)
        // 除配置指纹一致外，还要求已覆盖到**当前**数据末端：数据更新（主库周更/整库替换）后
        // bgCoverageEnd 仍是旧末根，若不重算，mainCurves 会停留在旧长度的数组上，
        // 可见窗口一旦越过旧末根，所有通道都会被切片失败整行丢弃（"整个缠论指标都不显示"）。
        if computation.prefetchDoneFingerprint == fingerprint,
           computation.bgCoverageEnd >= sortedData.count - 1 {
            switchProbe("prefetch skip doneFP meta=\(metaTag) p=\(period.rawValue) rows=\(sortedData.count)")
            return
        }
        // 该周期已完成全量正确预计算（可能由上次会话/后台链式预计算完成）：无需再算。
        // 仅当缓存曲线确实与当前数据对齐（长度一致、覆盖末端不越界）、且所用指标配置与当前一致才跳过，
        // 防止「完成标记」与「实际曲线/数据长度」不一致（主库变化/历史日期截断）时误判已全量、
        // 指标停留在前台近似曲线（切卡后加载不完整）
        if let metaId = metaId {
            let entry = ChartCacheStore.shared.entry(for: metaId, period: period)
            let entryAligned = !entry.mainCurves.isEmpty
                && entry.mainCurves.allSatisfy { $0.values.count == sortedData.count }
                && entry.bgCoverageEnd <= sortedData.count - 1
            if entry.prefetchDone, entry.bgCoverageEnd >= sortedData.count - 1, entryAligned,
               entry.configFingerprint == Self.currentConfigFingerprint(period: self.period) {
                switchProbe("prefetch skip entryDone meta=\(metaTag) p=\(period.rawValue) rows=\(sortedData.count) entryBg=\(entry.bgCoverageEnd)")
                return
            }
        }
        // 标记缓存条目正在预计算，避免后台「其它周期预计算」对该周期重复启动
        if let metaId = metaId {
            ChartCacheStore.shared.entry(for: metaId, period: period).isPrefetching = true
        }
        let token = UUID()
        computation.prefetchToken = token
        // 单次全量调用：引擎就绪 → 一次 bin 调用算完整段 [0..count-1]
        let dataFull = sortedData
        guard let req = Self.makeFullRequest(data: dataFull, period: period) else {
            computation.prefetchToken = nil
            if let metaId = metaId {
                ChartCacheStore.shared.entry(for: metaId, period: period).isPrefetching = false
            }
            switchProbe("prefetch skip reqNil meta=\(metaTag) p=\(period.rawValue) rows=\(dataFull.count)")
            return
        }
        switchProbe("prefetch start meta=\(metaTag) p=\(period.rawValue) rows=\(dataFull.count) mainFormulas=\(req.mainFormulas.count) subs=\(req.subs.count)")
        Task { @MainActor in
            // 让同帧提交的前台预热波次（PyTDXWave 下一 tick 冲刷）先进入引擎队列：
            // 否则全量预取会抢占引擎队列，预热曲线迟迟不返回，切卡后几秒内只有 K 线、指标不显示
            try? await Task.sleep(nanoseconds: 80_000_000)
            guard self.computation.prefetchToken == token else { return }
            let tEval = CFAbsoluteTimeGetCurrent()
            let r = await Task.detached(priority: .utility) {
                Self.evaluatePrefetchViaPython(req)
            }.value
            let evalElapsed = probeMs(tEval)
            guard self.computation.prefetchToken == token else {
                switchProbe("prefetch drop(token过期) meta=\(metaTag) p=\(period.rawValue) rows=\(dataFull.count) eval=\(evalElapsed)ms ok=\(r != nil)")
                return
            }
            // 无论成败先复位任务标记（成功走 finishPrefetch 再标 done；失败仅记录，指标保持前台近似）
            defer {
                if self.computation.prefetchToken == token {
                    self.computation.prefetchToken = nil
                    if let metaId = self.metaId {
                        ChartCacheStore.shared.entry(for: metaId, period: self.period).isPrefetching = false
                    }
                }
            }
            guard let r else {
                DebugLogger.shared.log("[Prefetch] Python 全量求值失败（引擎未就绪/超时/脚本报错），本周期保持前台近似曲线")
                switchProbe("prefetch fail meta=\(metaTag) p=\(period.rawValue) rows=\(dataFull.count) eval=\(evalElapsed)ms")
                return
            }
            // 指标配置在计算期间变化：丢弃旧配置结果（新配置会重新触发预取）
            guard Self.currentConfigFingerprint(period: self.period) == fingerprint else {
                switchProbe("prefetch drop(配置变化) meta=\(metaTag) p=\(period.rawValue) rows=\(dataFull.count) eval=\(evalElapsed)ms")
                return
            }
            let tCommit = CFAbsoluteTimeGetCurrent()
            self.commitPrefetch(req, r, updateCurves: true)
            let commitMs = probeMs(tCommit)
            self.computation.bgCoverageEnd = dataFull.count - 1
            self.computation.prefetchDoneFingerprint = fingerprint
            if let metaId = self.metaId {
                let entry = ChartCacheStore.shared.entry(for: metaId, period: self.period)
                entry.bgCoverageEnd = max(entry.bgCoverageEnd, dataFull.count - 1)
            }
            self.finishPrefetch()
            switchProbe("prefetch done meta=\(metaTag) p=\(period.rawValue) rows=\(dataFull.count) eval=\(evalElapsed)ms commit=\(commitMs)ms total=\(probeMs(tStart))ms")
        }
    }

    /// 当前周期全量正确预计算完成：标记缓存并回调外层继续预计算其它未计算周期
    func finishPrefetch() {
        guard let metaId = metaId else { return }
        let cache = ChartCacheStore.shared
        let entry = cache.entry(for: metaId, period: period)
        entry.prefetchDone = true
        entry.isPrefetching = false
        // 让外层（详情页）拿到其它未计算周期的数据并后台预计算，不切换可见周期
        onPeriodPrefetched?(period)
    }

    /// 后台线程：对请求中的每个公式求值（纯计算，无任何 UI/状态访问，线程安全）。
    /// Python 引擎唯一路径（bin 零拷贝，无状态整段求值 0..calcEnd）；失败返回空结果
    /// （各槽位空行，commitPrefetch 保持前台近似曲线不被清空）。
    nonisolated static func evaluatePrefetch(_ req: PrefetchCalcRequest) -> PrefetchCalcResult {
        evaluatePrefetchViaPython(req) ?? PrefetchCalcResult(
            main: Array(repeating: [], count: req.mainFormulas.count),
            subs: Array(repeating: [], count: req.subs.count))
    }

    /// Python 路径：全部主图+副图公式文本合并为**一次** bin 调用（解析+求值全在 Python），
    /// 整段 [0..calcEnd] 无状态求值，总计算量 = 1N。
    /// 失败（引擎未就绪/超时/脚本报错）→ nil。
    private nonisolated static func evaluatePrefetchViaPython(_ req: PrefetchCalcRequest) -> PrefetchCalcResult? {
        let t0 = CFAbsoluteTimeGetCurrent()
        var texts: [String] = []
        var mainSlots: [Int] = []   // texts 下标 → mainFormulas 下标
        var subSlots: [Int] = []    // texts 下标（偏移 mainSlots.count 后）→ subs 下标
        for (i, f) in req.mainFormulas.enumerated() where !f.isEmpty {
            texts.append(f)
            mainSlots.append(i)
        }
        for (i, s) in req.subs.enumerated() {
            guard let f = s.customFormula ?? s.formula, !f.isEmpty else { continue }
            texts.append(f)
            subSlots.append(i)
        }
        if texts.isEmpty {
            // 全部公式为空：直接回空结果
            return PrefetchCalcResult(main: Array(repeating: [], count: req.mainFormulas.count),
                                      subs: Array(repeating: [], count: req.subs.count))
        }
        // 超时随根数放宽（整段重算成本随历史线性增长；周线上限约千根级）
        let timeout: TimeInterval = max(20.0, Double(req.data.count) / 1000.0 * 2.0 + 10.0)
        let rs = PyTDXFormulaBridge.evaluateText(formulas: texts, data: req.data, timeout: timeout)
        let elapsed = probeMs(t0)
        guard rs.count == texts.count else {
            switchProbe("prefetch.py fail bars=\(req.data.count) texts=\(texts.count) elapsed=\(elapsed)ms \(probeThread())")
            return nil
        }
        var main = Array(repeating: [] as [TDXOutputLine], count: req.mainFormulas.count)
        var subs = Array(repeating: [] as [TDXOutputLine], count: req.subs.count)
        for (k, r) in rs.enumerated() {
            guard case .success(let lines) = r else {
                switchProbe("prefetch.py formulaFail idx=\(k) bars=\(req.data.count) texts=\(texts.count) elapsed=\(elapsed)ms \(probeThread())")
                return nil   // 任一公式失败 → 整批降级
            }
            if k < mainSlots.count {
                main[mainSlots[k]] = lines
            } else {
                let si = subSlots[k - mainSlots.count]
                if si < subs.count { subs[si] = lines }
            }
        }
        // 无状态求值：不产出增量状态；VOL/AMO 副图保持空行，主线程用成交量/成交额组装
        switchProbe("prefetch.py done bars=\(req.data.count) texts=\(texts.count) timeout=\(String(format: "%.0f", timeout))s elapsed=\(elapsed)ms \(probeThread())")
        return PrefetchCalcResult(main: main, subs: subs)
    }

    /// 主线程：把后台求得的原始输出行组装为 IndicatorLine，更新主图/副图曲线（含标题与颜色）。
    /// updateCurves=false 时只更新进度（bgCoverageEnd 由调用方设置），保持前台近似曲线不变，
    /// 直到正确覆盖推进到可见窗口末端才替换为正确结果
    func commitPrefetch(_ req: PrefetchCalcRequest, _ result: PrefetchCalcResult, updateCurves: Bool) {
        guard updateCurves else { return }
        let tCommit = CFAbsoluteTimeGetCurrent()
        // ===== 进入commit时的副图快照（任何修改前，诊断用）=====
        klineDebug("[KlineDebug] commit进入快照 | [\(subTop.kind):\(subTop.curves.count), \(subBottom.kind):\(subBottom.curves.count), \(subThird.kind):\(subThird.curves.count)] cursor=\(selectedIndex == nil ? "无" : "有") bgEnd=\(computation.bgCoverageEnd)")
        let cs = req.calcStart, ce = req.calcEnd
        // 绘制探针：记录本次主图求值区间（绝对下标 + 根数）
        computation.lastMainCalc = (cs, ce, ce - cs + 1)
        // ---- 主图（数据驱动，与 makeFullRequest 的 mainFormulas/mainIDs 一一对应）----
        var curves: [IndicatorLine] = []
        let customColor = customStore.indicators.first { $0.id == config.activeCustomIndicatorID(for: self.period) }?.color
        for (idx, id) in req.mainIDs.enumerated() {
            guard idx < result.main.count else { continue }
            let isCustom = id == MainIndicatorCache.customKey
            for (i, out) in result.main[idx].enumerated() {
                guard !allNaN(out.values) || isChanRow(out) else { continue }
                if let built = buildMainLine(id: id, isCustom: isCustom,
                                             customColor: isCustom ? customColor : nil, i: i, out: out) {
                    curves.append(padToFull(built, calcStart: cs, calcEnd: ce))
                }
            }
        }
        computation.mainCurves = curves
        // ---- 副图 ----
        for (i, m) in [subTop, subBottom, subThird].enumerated() {
            guard i < req.subs.count, i < result.subs.count else { continue }
            let subReq = req.subs[i]
            let raw = result.subs[i]
            var subCurves: [IndicatorLine] = []
            if subReq.customFormula != nil {
                let customInd = customStore.indicators.first { $0.id == m.activeCustomID }
                for (j, out) in raw.enumerated() {
                    guard !allNaN(out.values) else { continue }
                    subCurves.append(padToFull(IndicatorLine(name: displayName(out.name), values: out.values,
                                                             color: customLineColor(j, line: out, indicatorColor: customInd?.color),
                                                             style: out.style, lineWidth: out.lineWidth, hideValue: out.hideValue),
                                               calcStart: cs, calcEnd: ce))
                }
            } else if subReq.kind == "VOL" || subReq.kind == "AMO" {
                let isAmo = subReq.kind == "AMO"
                let baseSlice = isAmo ? req.turnovers : req.volumes
                subCurves.append(padToFull(IndicatorLine(name: subReq.kind, values: baseSlice,
                                                         color: isAmo ? upColor : downColor,
                                                         style: .stick, lineWidth: 1, hideValue: false, barColor: .candle),
                                           calcStart: cs, calcEnd: ce))
                for (p, period) in subReq.volPeriods.enumerated() where period > 0 {
                    subCurves.append(padToFull(IndicatorLine(name: "MA\(period)", values: ChartSeries.ma(values: baseSlice, period: period),
                                                             color: maColor(p), style: .solid, lineWidth: 1, hideValue: false),
                                               calcStart: cs, calcEnd: ce))
                }
            } else if subReq.formula != nil {
                for (j, out) in raw.enumerated() {
                    guard !allNaN(out.values) else { continue }
                    subCurves.append(padToFull(IndicatorLine(name: displayName(out.name), values: out.values,
                                                             color: lineColor(from: out, fallback: maColor(j)),
                                                             style: out.style, lineWidth: out.lineWidth,
                                                             hideValue: out.hideValue,
                                                             barColor: out.colorStick ? .sign : .fixed,
                                                             markerColors: out.markerDirections?.map { $0 ? upColor : downColor }),
                                               calcStart: cs, calcEnd: ce))
                }
            }
            // 后台求值失败（subCurves 为空，如增量求值对某指标抛错）时保持前台/上次曲线，
            // 避免后台失败结果把副图清空（副图空白）；前台 recomputeSub(force:true) 已用非增量
            // 求值算好当前指标曲线，此时保留它比覆盖为空更合理
            if !subCurves.isEmpty || m.curves.isEmpty {
                let old = m.curves.count
                klineDebug("[KlineDebug] commit覆盖 \(subReq.kind) \(old)->\(subCurves.count)")
                if old > 0 && subCurves.isEmpty {
                    klineDebug("[KlineDebug]   ↑ 非空被清空！调用栈:\(Thread.callStackSymbols.prefix(6).joined(separator:" | "))")
                }
                m.curves = subCurves
                m.curvesOwner = dataOwnerKey
                let customInd = customStore.indicators.first { $0.id == m.activeCustomID }
                m.titleName = (m.isCustom ? customInd?.name : nil) ?? m.kind
                m.color = customInd?.color ?? Color(hex: "0050FF")!
            } else {
                klineDebug("[KlineDebug] commit保留旧 \(subReq.kind) 旧=\(m.curves.count)")
            }
        }
        // 写回 (标的, 周期) 缓存：后台正确结果落盘，切走再回来直接恢复
        if let metaId = metaId {
            let store = ChartCacheStore.shared
            let fp = Self.currentConfigFingerprint(period: self.period)
            store.invalidateIfConfigChanged(metaId: metaId, period: period, currentFingerprint: fp)
            let e = store.entry(for: metaId, period: period)
            // 旧缓存来自其它长度的数据（主库变化/历史日期截断）：不继承其覆盖末端与完成标记
            let sameDataLength = e.mainCurves.allSatisfy { $0.values.count == sortedData.count }
                && e.bgCoverageEnd <= sortedData.count - 1
            if !sameDataLength {
                e.bgCoverageEnd = 0
                e.prefetchDone = false
            }
            e.mainCurves = computation.mainCurves
            e.mainCache = computation.mainCache
            e.coverageStart = computation.indicatorCoverageStart
            e.coverageEnd = computation.indicatorCoverageEnd
            // 覆盖末端只增不减（同一数据长度内）
            e.bgCoverageEnd = max(e.bgCoverageEnd, computation.bgCoverageEnd)
            e.configFingerprint = fp
            for (i, m) in [subTop, subBottom, subThird].enumerated() {
                e.subCurves[i] = m.curves
            }
        }
        switchProbe("prefetch.commit meta=\(metaId.map(String.init) ?? "-") p=\(period.rawValue) main=\(computation.mainCurves.count) subs=[\(subTop.curves.count),\(subBottom.curves.count),\(subThird.curves.count)] elapsed=\(probeMs(tCommit))ms")
    }

    // MARK: - 后台预计算其它周期（写入全局缓存，不触碰可见视图）

    /// 当前指标配置指纹：主图开关/参数 + 三个副图指标与参数（含自定义指标公式）。
    /// 用于判断某 (标的, 周期) 的缓存是否仍与当前配置一致：配置变了 → 缓存视为无效、重算。
    static func currentConfigParts(period: KlinePeriod) -> IndicatorConfigParts {
        let config = ChartConfigStore.shared
        let customStore = CustomIndicatorStore.shared
        let store = SystemIndicatorStore.shared
        // 主图：数据驱动，条目来自 .tdx（SCOPE=main）+ 自定义，按 id+公式 参与指纹
        let customID = config.activeCustomIndicatorID(for: period)
        let custom = customStore.indicators.first { $0.id == customID }
        let entries = mainIndicatorEntries(store: store, customStore: customStore, config: config,
                                           customFormula: custom?.formula, period: period)
        let mainPart = entries.map { "\($0.id)::\($0.formula)" }.joined(separator: "§")
        // 副图：3 个槽位，按该周期记忆读取，含指标类型、公式（VOL/AMO 量均线周期）
        var subParts: [String] = []
        for sel in config.subSelections(for: period) {
            let customInd = sel.customID.flatMap { id in customStore.indicators.first { $0.id == id } }
            var s = sel.kind
            if let customInd {
                s += "|CUSTOM|" + customInd.formula
            } else if sel.kind == "VOL" || sel.kind == "AMO" {
                s += "|" + volMAFixedPeriods.map(String.init).joined(separator: ",")
            } else {
                s += "|" + (store.formula(for: sel.kind, values: [:], period: period) ?? "")
            }
            subParts.append(s)
        }
        return IndicatorConfigParts(main: mainPart, subs: subParts)
    }

    static func currentConfigFingerprint(period: KlinePeriod) -> String {
        currentConfigParts(period: period).fullFingerprint
    }

    /// 后台预计算指定 (标的, 周期) 的完整指标并写入缓存。
    /// 用于「当前周期算完后，继续计算其它未计算周期」：不依赖可见视图，
    /// 结果写入 ChartCacheStore，用户切换到该周期时由 init 直接恢复、无需等待。
    /// 幂等：该周期已标记完成或正在预计算时直接返回。
    static func prefetchOtherPeriod(metaId: Int, period: KlinePeriod, data: [KlineItem]) {
        guard !data.isEmpty else { return }
        let cache = ChartCacheStore.shared
        let currentFP = currentConfigFingerprint(period: period)
        // 配置已变化：先使旧缓存失效，避免旧配置的「已完成」被误判为无需计算
        cache.invalidateIfConfigChanged(metaId: metaId, period: period, currentFingerprint: currentFP)
        let entry = cache.entry(for: metaId, period: period)
        // 已按当前配置完成全量预计算 → 无需再算
        if entry.prefetchDone, entry.bgCoverageEnd >= data.count - 1 {
            switchProbe("prefetch.other skip done meta=\(metaId) p=\(period.rawValue) rows=\(data.count)")
            return
        }
        guard !entry.isPrefetching else {
            switchProbe("prefetch.other skip busy meta=\(metaId) p=\(period.rawValue) rows=\(data.count)")
            return
        }
        entry.isPrefetching = true
        // 记录本次计算所用的配置指纹，供恢复时校验是否已过期
        let fingerprint = currentFP
        guard let req = makeFullRequest(data: data, period: period) else { entry.isPrefetching = false; return }
        let tStart = CFAbsoluteTimeGetCurrent()
        switchProbe("prefetch.other start meta=\(metaId) p=\(period.rawValue) rows=\(data.count)")
        let result = Task.detached(priority: .utility) {
            Self.evaluatePrefetch(req)
        }
        Task { @MainActor in
            let r = await result.value
            let elapsed = probeMs(tStart)
            // 计算期间指标配置可能已变化：与本次快照不一致时丢弃旧配置结果，避免污染缓存
            guard currentConfigFingerprint(period: period) == fingerprint else {
                entry.isPrefetching = false
                switchProbe("prefetch.other drop(配置变化) meta=\(metaId) p=\(period.rawValue) rows=\(data.count) elapsed=\(elapsed)ms")
                return
            }
            let tCommit = CFAbsoluteTimeGetCurrent()
            Self.commitToCache(req, r, entry: entry, data: data, fingerprint: fingerprint, period: period)
            entry.isPrefetching = false
            entry.prefetchDone = true
            switchProbe("prefetch.other done meta=\(metaId) p=\(period.rawValue) rows=\(data.count) eval=\(elapsed)ms commit=\(probeMs(tCommit))ms")
        }
    }

    /// 构造指定 (标的, 周期) 全量指标计算请求（公式与可见视图完全一致，读取共享配置）
    static func makeFullRequest(data: [KlineItem], period: KlinePeriod) -> PrefetchCalcRequest? {
        guard !data.isEmpty else { return nil }
        let config = ChartConfigStore.shared
        let customStore = CustomIndicatorStore.shared
        let store = SystemIndicatorStore.shared
        let volumes = data.map(\.volume)
        let turnovers = data.map(\.turnover)
        // 主图：数据驱动，条目来自 .tdx（SCOPE=main）+ 自定义
        let customID = config.activeCustomIndicatorID(for: period)
        let custom = customStore.indicators.first { $0.id == customID }
        let entries = mainIndicatorEntries(store: store, customStore: customStore, config: config,
                                           customFormula: custom?.formula, period: period)
        let main = entries.map { $0.formula }
        let mainIDs = entries.map { $0.id }
        // 副图（3 个，按该周期记忆，与 subTop/subBottom/subThird 对应）
        var subs: [SubPrefetchRequest] = []
        for sel in config.subSelections(for: period) {
            let customInd = sel.customID.flatMap { id in customStore.indicators.first { $0.id == id } }
            let customFormula = customInd?.formula
            let formula = (sel.kind == "VOL" || sel.kind == "AMO") ? nil : store.formula(for: sel.kind, values: [:], period: period)
            subs.append(SubPrefetchRequest(kind: sel.kind, customFormula: customFormula, formula: formula, volPeriods: volMAFixedPeriods))
        }
        return PrefetchCalcRequest(calcStart: 0, calcEnd: data.count - 1, data: data,
                                   volumes: volumes, turnovers: turnovers, mainFormulas: main, mainIDs: mainIDs,
                                   subs: subs)
    }

    /// 主线程：把后台求得的原始输出行组装为 IndicatorLine 并写入全局缓存。
    /// 全量覆盖（calcStart=0、calcEnd=末尾），无需 NaN 填充
    @MainActor
    static func commitToCache(_ req: PrefetchCalcRequest, _ result: PrefetchCalcResult,
                                      entry: ChartCacheStore.Entry, data: [KlineItem], fingerprint: String, period: KlinePeriod) {
        let config = ChartConfigStore.shared
        var curves: [IndicatorLine] = []
        let customStore = CustomIndicatorStore.shared
        let customColor = customStore.indicators.first { $0.id == config.activeCustomIndicatorID(for: period) }?.color
        for (idx, id) in req.mainIDs.enumerated() {
            guard idx < result.main.count else { continue }
            let isCustom = id == MainIndicatorCache.customKey
            for (i, out) in result.main[idx].enumerated() {
                guard !tdxAllNaN(out.values) || isChanRow(out) else { continue }
                if let built = buildMainLine(id: id, isCustom: isCustom,
                                             customColor: isCustom ? customColor : nil, i: i, out: out) {
                    curves.append(built)
                }
            }
        }
        entry.mainCurves = curves
        // 副图
        var subCurves: [Int: [IndicatorLine]] = [:]
        let subSels = config.subSelections(for: period)
        for (i, sel) in subSels.enumerated() {
            guard i < req.subs.count, i < result.subs.count else { continue }
            let subReq = req.subs[i]
            let raw = result.subs[i]
            var sc: [IndicatorLine] = []
            if subReq.customFormula != nil {
                let customInd = sel.customID.flatMap { id in CustomIndicatorStore.shared.indicators.first { $0.id == id } }
                for (j, out) in raw.enumerated() {
                    guard !tdxAllNaN(out.values) else { continue }
                    sc.append(IndicatorLine(name: prefetchDisplayName(out.name), values: out.values,
                                            color: prefetchCustomLineColor(j, line: out, indicatorColor: customInd?.color),
                                            style: out.style, lineWidth: out.lineWidth, hideValue: out.hideValue))
                }
            } else if subReq.kind == "VOL" || subReq.kind == "AMO" {
                let isAmo = subReq.kind == "AMO"
                let baseSlice = isAmo ? req.turnovers : req.volumes
                sc.append(IndicatorLine(name: subReq.kind, values: baseSlice,
                                        color: isAmo ? prefetchUpColor : prefetchDownColor,
                                        style: .stick, lineWidth: 1, hideValue: false, barColor: .candle))
                for (p, period) in subReq.volPeriods.enumerated() where period > 0 {
                    sc.append(IndicatorLine(name: "MA\(period)", values: ChartSeries.ma(values: baseSlice, period: period),
                                            color: prefetchMaColor(p), style: .solid, lineWidth: 1, hideValue: false))
                }
            } else if subReq.formula != nil {
                for (j, out) in raw.enumerated() {
                    guard !tdxAllNaN(out.values) else { continue }
                    sc.append(IndicatorLine(name: prefetchDisplayName(out.name), values: out.values,
                                            color: prefetchLineColor(from: out, fallback: prefetchMaColor(j)),
                                            style: out.style, lineWidth: out.lineWidth, hideValue: out.hideValue,
                                            barColor: out.colorStick ? .sign : .fixed,
                                            markerColors: out.markerDirections?.map { $0 ? prefetchUpColor : prefetchDownColor }))
                }
            }
            subCurves[i] = sc
        }
        entry.subCurves = subCurves
        entry.coverageStart = 0
        entry.coverageEnd = data.count - 1
        entry.bgCoverageEnd = data.count - 1
        entry.configFingerprint = fingerprint
    }

    // MARK: - 按 part 增量重算（草稿提交 / 配置变更智能更新）

    struct PartialCurveResult {
        /// 重算后的主图曲线；nil 表示主图未变更（复用旧缓存）
        var main: [IndicatorLine]?
        /// 仅包含本次重算的副图槽位曲线
        var subs: [Int: [IndicatorLine]]
    }

    /// 构造部分求值请求：只保留需要重算 part 的公式，其余槽位置空跳过（不浪费 Python 计算）
    static func makePartialEvalRequest(full req: PrefetchCalcRequest,
                                       recomputeMain: Bool,
                                       recomputeSubs: Set<Int>) -> PrefetchCalcRequest {
        let mainFormulas = recomputeMain ? req.mainFormulas : []
        let mainIDs = recomputeMain ? req.mainIDs : []
        var subs: [SubPrefetchRequest] = []
        subs.reserveCapacity(req.subs.count)
        for (i, s) in req.subs.enumerated() {
            if recomputeSubs.contains(i), i < 3 {
                subs.append(s)
            } else {
                subs.append(SubPrefetchRequest(kind: "", customFormula: nil, formula: nil, volPeriods: []))
            }
        }
        return PrefetchCalcRequest(calcStart: req.calcStart, calcEnd: req.calcEnd,
                                   data: req.data, volumes: req.volumes, turnovers: req.turnovers,
                                   mainFormulas: mainFormulas, mainIDs: mainIDs, subs: subs)
    }

    /// 后台执行部分求值：失败返回 nil（用于中止本次更新，绝不写入半成品）
    nonisolated static func evaluatePartialRequest(_ req: PrefetchCalcRequest) -> PrefetchCalcResult? {
        evaluatePrefetchViaPython(req)
    }

    /// 主线程：把部分求值结果组装为主图/副图曲线
    @MainActor
    static func assemblePartialCurves(fullReq req: PrefetchCalcRequest,
                                      result: PrefetchCalcResult,
                                      period: KlinePeriod,
                                      recomputeMain: Bool,
                                      recomputeSubs: Set<Int>) -> PartialCurveResult {
        let config = ChartConfigStore.shared
        let customStore = CustomIndicatorStore.shared
        var mainOut: [IndicatorLine]? = nil
        if recomputeMain {
            var curves: [IndicatorLine] = []
            let customColor = customStore.indicators.first {
                $0.id == config.activeCustomIndicatorID(for: period)
            }?.color
            for (idx, id) in req.mainIDs.enumerated() {
                guard idx < result.main.count else { continue }
                let isCustom = id == MainIndicatorCache.customKey
                for (i, out) in result.main[idx].enumerated() {
                    guard !tdxAllNaN(out.values) || isChanRow(out) else { continue }
                    if let built = buildMainLine(id: id, isCustom: isCustom,
                                                 customColor: isCustom ? customColor : nil, i: i, out: out) {
                        curves.append(built)
                    }
                }
            }
            mainOut = curves
        }
        var subOut: [Int: [IndicatorLine]] = [:]
        let subSels = config.subSelections(for: period)
        for i in recomputeSubs.sorted() {
            guard i < 3, i < req.subs.count, i < result.subs.count, i < subSels.count else { continue }
            let sel = subSels[i]
            let subReq = req.subs[i]
            let raw = result.subs[i]
            var sc: [IndicatorLine] = []
            if subReq.customFormula != nil {
                let customInd = sel.customID.flatMap { id in customStore.indicators.first { $0.id == id } }
                for (j, out) in raw.enumerated() {
                    guard !tdxAllNaN(out.values) else { continue }
                    sc.append(IndicatorLine(name: prefetchDisplayName(out.name), values: out.values,
                                            color: prefetchCustomLineColor(j, line: out, indicatorColor: customInd?.color),
                                            style: out.style, lineWidth: out.lineWidth, hideValue: out.hideValue))
                }
            } else if subReq.kind == "VOL" || subReq.kind == "AMO" {
                let isAmo = subReq.kind == "AMO"
                let baseSlice = isAmo ? req.turnovers : req.volumes
                sc.append(IndicatorLine(name: subReq.kind, values: baseSlice,
                                        color: isAmo ? prefetchUpColor : prefetchDownColor,
                                        style: .stick, lineWidth: 1, hideValue: false, barColor: .candle))
                for (p, periodVal) in subReq.volPeriods.enumerated() where periodVal > 0 {
                    sc.append(IndicatorLine(name: "MA\(periodVal)", values: ChartSeries.ma(values: baseSlice, period: periodVal),
                                            color: prefetchMaColor(p), style: .solid, lineWidth: 1, hideValue: false))
                }
            } else if subReq.formula != nil {
                for (j, out) in raw.enumerated() {
                    guard !tdxAllNaN(out.values) else { continue }
                    sc.append(IndicatorLine(name: prefetchDisplayName(out.name), values: out.values,
                                            color: prefetchLineColor(from: out, fallback: prefetchMaColor(j)),
                                            style: out.style, lineWidth: out.lineWidth, hideValue: out.hideValue,
                                            barColor: out.colorStick ? .sign : .fixed,
                                            markerColors: out.markerDirections?.map { $0 ? prefetchUpColor : prefetchDownColor }))
                }
            }
            subOut[i] = sc
        }
        return PartialCurveResult(main: mainOut, subs: subOut)
    }

}
