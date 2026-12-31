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
    /// 主图曲线提交版本：commitMainCurves 每次提交递增，供首屏内容就绪判断驱动
    @Published var mainCurvesRevision = 0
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
    /// 当前在途预取所依据的配置 parts（判断是否同一配置；配置变化时可作废旧任务重发）
    var prefetchParts: IndicatorConfigParts? = nil
    /// 主图各指标结果缓存（class 引用，原地改 units 本就不触发重绘——原设计保留；
    /// 引用替换仅发生在缓存恢复路径，必伴随 mainCurves @Published 写）
    var mainCache = MainIndicatorCache()
    /// 已完成全量预取时所依据的**指标配置指纹**（nil = 尚未跑完）：
    /// 联动态（metaId=nil）无 ChartCacheStore 可依，靠它保证每格 (标的,周期) 同一配置只跑一次全量
    /// （否则每次手势/出现都重跑）；配置一变指纹即不一致 → 自动允许重跑一次。单图下与缓存短路互为双保险。
    var prefetchDoneFingerprint: String? = nil

    // MARK: let（init 一次定，此后只读）
    /// 全数据集预计算的跳空缺口（只在数据加载时计算一次，避免每次重绘全量扫描）
    let gaps: [GapInfo]
    /// 指标覆盖区间最大跨度：防止一次滑到很老的历史后覆盖区间扩展到全量
    let maxCoverageSpan = 2000
    /// - Parameters:
    ///   - all: 全量K线（升序）
    ///   - metaId: 标的 id；nil 时跳过缓存恢复（无标的预览等场景）
    ///   - period: 当前周期（缺口计算无关周期；缓存按 (标的, 周期) 维度恢复）
    ///   - restoreCache: 是否从全局指标缓存恢复；训练态传 false（训练态独立内存全量计算，不读写全局缓存）
    init(all: [KlineItem], metaId: Int?, period: KlinePeriod, restoreCache: Bool = true) {
        // 全数据集预计算跳空缺口（一次计算，绘制时只按可见区间过滤）
        self.gaps = Self.computeGaps(all)
        // 同一标的内切换周期：从 (标的, 周期) 缓存恢复上次的计算结果与覆盖状态，
        // 保证切回该周期已算过的部分不重算、不丢失（LRU 保留最近 3 个标的的所有周期）。
        // 仅当缓存所用指标配置指纹与当前一致时才恢复，否则视为无效、按新配置重新计算
        if restoreCache, let metaId {
            let entry = ChartCacheStore.shared.entry(for: metaId, period: period)
            let parts = KlineChartView.currentConfigParts(period: period)
            // 仅恢复「主图 part 指纹一致且与当前数据等长」的缓存曲线；
            // 指纹不符/长度不符的 part 留给后台 startPrefetch 只补缺失部分
            if entry.mainUsable(currentPart: parts.main, dataCount: all.count) {
                mainCurves = entry.mainCurves
                mainCache = entry.mainCache
                indicatorCoverageStart = entry.coverageStart
                indicatorCoverageEnd = min(entry.coverageEnd, max(-1, all.count - 1))
                bgCoverageEnd = min(entry.bgCoverageEnd, max(0, all.count - 1))
                if entry.prefetchDone {
                    prefetchDoneFingerprint = parts.fullFingerprint
                }
            }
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
    /// 当前周期（公式内 PERIOD(周,月,季,年) 按此取值）
    let period: KlinePeriod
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

/// 主图指标默认颜色（未被公式 COLORXXX 覆盖时使用）
private func mainLineDefaultColor(_ id: String, _ i: Int) -> Color {
    switch id {
    case "BOLL": return i == 0 ? prefetchMa10Color : prefetchBollColor
    case "SAR": return prefetchUpColor
    default: return prefetchMaColor(i)
    }
}

/// 主图输出行组装为 IndicatorLine：方向性标记（如 SAR）画红绿点，其余按公式样式/颜色
private func buildMainLine(id: String, isCustom: Bool, customColor: Color?,
                           i: Int, out: TDXOutputLine) -> IndicatorLine? {
    if tdxAllNaN(out.values) { return nil }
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
                         breakOnNaN: out.breakOnNaN, keyIndices: out.keyIndices)
}

/// VOL/AMO 量均线固定周期（0=隐藏，公式固定值，不再支持编辑）
private let volMAFixedPeriods: [Int] = [5, 10, 0, 0, 0, 0, 0, 0]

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

    func displayName(_ raw: String) -> String { raw.replacingOccurrences(of: "NOTEXT_", with: "") }

    func customLineColor(_ index: Int, line: TDXOutputLine, indicatorColor: Color?) -> Color {
        if let hex = line.colorHex, let c = Color(hex: hex) { return c }
        if let indicatorColor { return indicatorColor }
        let palette = [AppColors.accent, Color(red: 0.9, green: 0.35, blue: 0.1), Color(red: 0.2, green: 0.55, blue: 0.85),
                       Color(red: 0.6, green: 0.25, blue: 0.7), Color.teal, Color.pink]
        return palette[index % palette.count]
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

    // MARK: - 缓存恢复到视图 / 指标重算入口（仅恢复缓存或触发后台补齐，不做前台近似）

    /// 将缓存条目中可用的主图曲线同步到当前视图（不触发计算）
    @discardableResult
    func restoreMainCurvesFromCache(_ entry: ChartCacheStore.Entry, parts: IndicatorConfigParts) -> Bool {
        guard entry.mainUsable(currentPart: parts.main, dataCount: sortedData.count) else { return false }
        if computation.mainCurves != entry.mainCurves {
            computation.mainCurves = entry.mainCurves
            computation.mainCurvesRevision += 1
        }
        computation.mainCache = entry.mainCache
        return true
    }

    /// 将缓存条目中某副图槽位曲线同步到视图模型（不触发计算）
    @discardableResult
    func restoreSubCurvesFromCache(_ m: SubChartModel, slot: Int,
                                   entry: ChartCacheStore.Entry, parts: IndicatorConfigParts) -> Bool {
        guard slot >= 0, slot < parts.subs.count,
              entry.subUsable(slot: slot, currentPart: parts.subs[slot], dataCount: sortedData.count),
              let cached = entry.subCurves[slot] else { return false }
        let customInd = customStore.indicators.first { $0.id == m.activeCustomID }
        let title = (m.isCustom ? customInd?.name : nil) ?? m.kind
        if m.curvesOwner != dataOwnerKey || m.curves != cached {
            m.curves = cached
            m.curvesOwner = dataOwnerKey
            m.curvesRevision += 1
            m.titleName = title
            m.color = customInd?.color ?? Color(hex: "0050FF")!
        } else if m.titleName != title {
            m.titleName = title
            m.color = customInd?.color ?? Color(hex: "0050FF")!
        }
        return true
    }

    /// 主图指标重算入口：
    /// - CNB 缓存（内存/磁盘）主图 part 可用 → 直接恢复；
    /// - 不可用 → 清掉旧配置曲线并触发后台 startPrefetch 只补缺失 part；
    /// - 不再做可见窗口前台近似求值。
    func recomputeMainCurves(force: Bool = false) {
        if menuIsOpen { editorUI.pendingMainRefresh = true; return }
        if !force, drag.isDragging { drag.needsRefreshAfterDrag = true; return }
        if mainFullscreen {
            if !computation.mainCurves.isEmpty { computation.mainCurves = [] }
            return
        }
        let parts = Self.currentConfigParts(period: period)
        if isBareK {
            if !computation.mainCurves.isEmpty { computation.mainCurves = [] }
            return
        }
        if isTrainingMode || metaId == nil {
            if !force, computation.prefetchDoneFingerprint == parts.fullFingerprint,
               computation.bgCoverageEnd >= sortedData.count - 1,
               computation.mainCurves.allSatisfy({ $0.values.count == sortedData.count }) {
                return
            }
            if computation.prefetchDoneFingerprint != parts.fullFingerprint,
               !computation.mainCurves.isEmpty {
                computation.mainCurves = []
            }
            startPrefetch()
            return
        }
        guard let metaId else { return }
        let store = ChartCacheStore.shared
        let entry = store.entry(for: metaId, period: period)
        store.invalidateChangedParts(metaId: metaId, period: period, currentParts: parts)
        if restoreMainCurvesFromCache(entry, parts: parts) { return }
        if !computation.mainCurves.isEmpty { computation.mainCurves = [] }
        startPrefetch()
    }

    func allNaN(_ values: [Double]) -> Bool { values.allSatisfy { $0.isNaN } }

    /// 公式输出行颜色：优先公式 COLORXXX，否则用默认配色
    func lineColor(from line: TDXOutputLine, fallback: Color) -> Color {
        if let hex = line.colorHex, let c = Color(hex: hex) { return c }
        return fallback
    }

    /// 引擎未就绪：ensureOnce 后每 0.25s 轮询，就绪即重试（上限 10s，超时放弃、下次触发再试）
    func engineReadyRetry(attempt: Int = 0, retry: @escaping () -> Void) {
        KlinePythonBridge.shared.ensureOnce()
        if attempt > 40 {
            DebugLogger.shared.log("[PyTDXBridge] 等待引擎就绪超时（10s），本轮放弃重试")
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

    /// 副图指标重算入口：与主图同口径（缓存命中的槽位直接恢复；缺失槽位后台按 part 补齐）
    func recomputeSub(_ m: SubChartModel, force: Bool = false) {
        if menuIsOpen {
            if !editorUI.pendingSubCharts.contains(where: { $0 === m }) { editorUI.pendingSubCharts.append(m) }
            return
        }
        if !force, drag.isDragging { drag.needsRefreshAfterDrag = true; return }
        if mainFullscreen {
            if !m.curves.isEmpty { m.curves = [] }
            m.titleName = m.kind
            return
        }
        let slot = m === subTop ? 0 : (m === subBottom ? 1 : 2)
        let parts = Self.currentConfigParts(period: period)
        if isTrainingMode || metaId == nil {
            if !force, computation.prefetchDoneFingerprint == parts.fullFingerprint,
               computation.bgCoverageEnd >= sortedData.count - 1,
               m.curvesOwner == dataOwnerKey,
               m.curves.allSatisfy({ $0.values.count == sortedData.count }) {
                return
            }
            if computation.prefetchDoneFingerprint != parts.fullFingerprint, !m.curves.isEmpty {
                m.curves = []
            }
            startPrefetch()
            return
        }
        guard let metaId else { return }
        let store = ChartCacheStore.shared
        let entry = store.entry(for: metaId, period: period)
        store.invalidateChangedParts(metaId: metaId, period: period, currentParts: parts)
        if restoreSubCurvesFromCache(m, slot: slot, entry: entry, parts: parts) { return }
        if !m.curves.isEmpty { m.curves = [] }
        if m.curvesOwner != dataOwnerKey { m.curvesOwner = dataOwnerKey }
        startPrefetch()
    }

    /// 后台补齐缺失指标（唯一计算路径）：
    /// - CNB 缓存（内存/磁盘）可复用的 part 不重算，只算缺失的 part（主图一项 + 副图 3 槽位各自判断）；
    /// - 前台不再做可见窗口近似求值；
    /// - 训练态/无全局缓存视图：一次性全历史计算，只写本视图不落全局缓存。
    func startPrefetch() {
        guard !sortedData.isEmpty else { return }
        let dataFull = sortedData
        let parts = Self.currentConfigParts(period: period)
        if computation.prefetchToken != nil {
            if computation.prefetchParts == parts { return }
            // 配置已变化：作废旧任务（结果回包会因 token/parts 不匹配丢弃），重发新任务
            computation.prefetchToken = nil
            computation.prefetchParts = nil
        }

        if isTrainingMode || metaId == nil {
            if computation.prefetchDoneFingerprint == parts.fullFingerprint,
               computation.bgCoverageEnd >= dataFull.count - 1 { return }
            guard let fullReq = Self.makeFullRequest(data: dataFull, period: period) else { return }
            let missingMain = !config.showBareK
            let missingSubs: Set<Int> = [0, 1, 2]
            let req = Self.makePartialEvalRequest(full: fullReq, recomputeMain: missingMain, recomputeSubs: missingSubs)
            if Self.requestNeedsPython(fullReq: fullReq, recomputeMain: missingMain, recomputeSubs: missingSubs),
               !KlinePythonBridge.shared.isReady {
                KlinePythonBridge.shared.ensureOnce()
                engineReadyRetry { self.startPrefetch() }
                return
            }
            let token = UUID()
            computation.prefetchToken = token
            computation.prefetchParts = parts
            Task { @MainActor in
                defer {
                    if self.computation.prefetchToken == token {
                        self.computation.prefetchToken = nil
                        self.computation.prefetchParts = nil
                    }
                }
                let result = await Task.detached(priority: .utility) {
                    Self.evaluatePartialRequest(req)
                }.value
                guard self.computation.prefetchToken == token, let result,
                      self.sortedData.count == dataFull.count,
                      Self.currentConfigParts(period: self.period) == parts else { return }
                self.commitPartialPrefetch(req: req, result: result, fullReq: fullReq, parts: parts,
                                           entry: nil, missingMain: missingMain, missingSubs: missingSubs)
            }
            return
        }

        guard let metaId else { return }
        let store = ChartCacheStore.shared
        let entry = store.entry(for: metaId, period: period)
        store.invalidateChangedParts(metaId: metaId, period: period, currentParts: parts)
        let isBare = config.showBareK
        let mainValid = isBare || entry.mainUsable(currentPart: parts.main, dataCount: dataFull.count)
        var subValid: [Bool] = []
        for i in 0..<3 {
            let cur = i < parts.subs.count ? parts.subs[i] : ""
            subValid.append(entry.subUsable(slot: i, currentPart: cur, dataCount: dataFull.count))
        }
        if mainValid && subValid.allSatisfy({ $0 }) {
            let wasDone = entry.prefetchDone && computation.prefetchDoneFingerprint == parts.fullFingerprint
            entry.prefetchDone = true
            entry.isPrefetching = false
            entry.coverageStart = 0
            entry.coverageEnd = dataFull.count - 1
            entry.bgCoverageEnd = dataFull.count - 1
            entry.configFingerprint = parts.fullFingerprint
            computation.bgCoverageEnd = dataFull.count - 1
            computation.indicatorCoverageStart = 0
            computation.indicatorCoverageEnd = dataFull.count - 1
            computation.prefetchDoneFingerprint = parts.fullFingerprint
            if !isBare { _ = restoreMainCurvesFromCache(entry, parts: parts) }
            let models = [subTop, subBottom, subThird]
            for i in 0..<3 { _ = restoreSubCurvesFromCache(models[i], slot: i, entry: entry, parts: parts) }
            if !wasDone { onPeriodPrefetched?(period) }
            return
        }
        guard let fullReq = Self.makeFullRequest(data: dataFull, period: period) else { return }
        let missingMain = !isBare && !mainValid
        let missingSubs = Set((0..<3).filter { !subValid[$0] })
        let req = Self.makePartialEvalRequest(full: fullReq, recomputeMain: missingMain, recomputeSubs: missingSubs)
        if Self.requestNeedsPython(fullReq: fullReq, recomputeMain: missingMain, recomputeSubs: missingSubs),
           !KlinePythonBridge.shared.isReady {
            KlinePythonBridge.shared.ensureOnce()
            engineReadyRetry { self.startPrefetch() }
            return
        }
        let token = UUID()
        computation.prefetchToken = token
        computation.prefetchParts = parts
        Task { @MainActor in
            defer {
                if self.computation.prefetchToken == token {
                    self.computation.prefetchToken = nil
                    self.computation.prefetchParts = nil
                }
            }
            let result = await Task.detached(priority: .utility) {
                Self.evaluatePartialRequest(req)
            }.value
            guard self.computation.prefetchToken == token, let result,
                  self.sortedData.count == dataFull.count,
                  Self.currentConfigParts(period: self.period) == parts else { return }
            self.commitPartialPrefetch(req: req, result: result, fullReq: fullReq, parts: parts,
                                       entry: entry, missingMain: missingMain, missingSubs: missingSubs)
        }
    }

    /// 是否需要调用 Python（仅 VOL/AMO 等本地可组装项不算）
    static func requestNeedsPython(fullReq: PrefetchCalcRequest, recomputeMain: Bool,
                                   recomputeSubs: Set<Int>) -> Bool {
        if recomputeMain, fullReq.mainFormulas.contains(where: { !$0.isEmpty }) { return true }
        for i in recomputeSubs where i < fullReq.subs.count {
            let s = fullReq.subs[i]
            if let f = s.customFormula ?? s.formula, !f.isEmpty { return true }
        }
        return false
    }

    /// 提交后台补齐结果：写视图曲线 + 写回内存缓存条目（仅缺失 part）
    func commitPartialPrefetch(req: PrefetchCalcRequest, result: PrefetchCalcResult,
                               fullReq: PrefetchCalcRequest, parts: IndicatorConfigParts,
                               entry: ChartCacheStore.Entry?, missingMain: Bool, missingSubs: Set<Int>) {
        let assembled = Self.assemblePartialCurves(fullReq: fullReq, result: result, period: period,
                                                   recomputeMain: missingMain, recomputeSubs: missingSubs)
        let models = [subTop, subBottom, subThird]
        if missingMain {
            let curves = assembled.main ?? []
            computation.mainCurves = curves
            computation.mainCurvesRevision += 1
            if let entry {
                entry.mainCurves = curves
                entry.mainFingerprint = parts.main
                entry.mainReady = true
                entry.mainCache = MainIndicatorCache()
            }
        }
        for slot in missingSubs where slot >= 0 && slot < 3 {
            let curves = assembled.subs[slot] ?? []
            let m = models[slot]
            let customInd = customStore.indicators.first { $0.id == m.activeCustomID }
            m.curves = curves
            m.curvesOwner = dataOwnerKey
            m.curvesRevision += 1
            m.titleName = (m.isCustom ? customInd?.name : nil) ?? m.kind
            m.color = customInd?.color ?? Color(hex: "0050FF")!
            if let entry {
                entry.subCurves[slot] = curves
                if slot < entry.subFingerprints.count { entry.subFingerprints[slot] = parts.subs[slot] }
                if slot < entry.subReady.count { entry.subReady[slot] = true }
            }
        }
        let count = sortedData.count
        if let entry {
            entry.configFingerprint = parts.fullFingerprint
            entry.coverageStart = 0
            entry.coverageEnd = count - 1
            let isBare = config.showBareK
            var allValid = isBare || entry.mainUsable(currentPart: parts.main, dataCount: count)
            for i in 0..<3 {
                let cur = i < parts.subs.count ? parts.subs[i] : ""
                if !entry.subUsable(slot: i, currentPart: cur, dataCount: count) { allValid = false }
            }
            if allValid {
                entry.prefetchDone = true
                entry.bgCoverageEnd = count - 1
                computation.bgCoverageEnd = count - 1
                computation.indicatorCoverageStart = 0
                computation.indicatorCoverageEnd = count - 1
                computation.prefetchDoneFingerprint = parts.fullFingerprint
                finishPrefetch()
            } else {
                entry.isPrefetching = false
            }
        } else {
            computation.bgCoverageEnd = count - 1
            computation.indicatorCoverageStart = 0
            computation.indicatorCoverageEnd = count - 1
            computation.prefetchDoneFingerprint = parts.fullFingerprint
        }
    }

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
        let rs = PyTDXFormulaBridge.evaluateText(formulas: texts, data: req.data, timeout: timeout,
                                                 period: req.period, priority: .background)
        guard rs.count == texts.count else { return nil }
        var main = Array(repeating: [] as [TDXOutputLine], count: req.mainFormulas.count)
        var subs = Array(repeating: [] as [TDXOutputLine], count: req.subs.count)
        for (k, r) in rs.enumerated() {
            guard case .success(let lines) = r else { return nil }   // 任一公式失败 → 整批降级
            if k < mainSlots.count {
                main[mainSlots[k]] = lines
            } else {
                let si = subSlots[k - mainSlots.count]
                if si < subs.count { subs[si] = lines }
            }
        }
        // 无状态求值：不产出增量状态；VOL/AMO 副图保持空行，主线程用成交量/成交额组装
        return PrefetchCalcResult(main: main, subs: subs)
    }

    // MARK: - 后台预计算其它周期（写入全局缓存，不触碰可见视图）

    /// 当前指标配置 parts/fingerprint 缓存：
    /// 联动复盘每次光标移动都会通过 asOfTrigger / stepSnapshot / refreshCurves 反复查询；
    /// 若每次重新拼公式串（约 1KB + 遍历副图公式）会白白消耗主线程 CPU。
    private static let configPartsCacheLock = NSRecursiveLock()
    private static var configPartsCache: [KlinePeriod: (signature: String, parts: IndicatorConfigParts, full: String)] = [:]

    /// 只由“轻量配置状态”组成的缓存签名：不含公式拼接，变化时自动 miss。
    private static func configPartsSignature(period: KlinePeriod) -> String {
        let config = ChartConfigStore.shared
        let customStore = CustomIndicatorStore.shared
        let system = SystemIndicatorStore.shared
        let mainIDs = config.mainIndicators(for: period).sorted().joined(separator: ",")
        let active = config.activeCustomIndicatorID(for: period)?.uuidString ?? ""
        let subs = config.subSelections(for: period)
            .map { "\($0.kind)#\($0.customID?.uuidString ?? "")" }
            .joined(separator: "|")
        return "\(period.rawValue)|\(config.indicatorConfigRevision)|\(system.defsRevision)|\(customStore.indicatorsRevision)|\(config.showBareK)|\(mainIDs)|\(active)|\(subs)"
    }

    /// 当前指标配置指纹：主图开关/参数 + 三个副图指标与参数（含自定义指标公式）。
    /// 用于判断某 (标的, 周期) 的缓存是否仍与当前配置一致：配置变了 → 缓存视为无效、重算。
    static func currentConfigParts(period: KlinePeriod) -> IndicatorConfigParts {
        let signature = configPartsSignature(period: period)
        configPartsCacheLock.lock()
        defer { configPartsCacheLock.unlock() }
        if let cached = configPartsCache[period], cached.signature == signature {
            return cached.parts
        }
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
        let parts = IndicatorConfigParts(main: mainPart, subs: subParts)
        configPartsCache[period] = (signature, parts, parts.fullFingerprint)
        return parts
    }

    static func currentConfigFingerprint(period: KlinePeriod) -> String {
        let signature = configPartsSignature(period: period)
        configPartsCacheLock.lock()
        if let cached = configPartsCache[period], cached.signature == signature {
            let full = cached.full
            configPartsCacheLock.unlock()
            return full
        }
        configPartsCacheLock.unlock()
        _ = currentConfigParts(period: period)
        configPartsCacheLock.lock()
        let full = configPartsCache[period]?.full ?? ""
        configPartsCacheLock.unlock()
        return full
    }

    /// 后台预计算指定 (标的, 周期) 的完整指标并写入缓存。
    /// 用于「当前周期算完后，继续计算其它未计算周期」：不依赖可见视图，
    /// 结果写入 ChartCacheStore，用户切换到该周期时由 init 直接恢复、无需等待。
    /// 幂等：该周期已标记完成或正在预计算时直接返回。
    /// 后台预计算指定 (标的, 周期) 的缺失指标 part 并写入缓存。
    /// 用于「当前周期算完后，继续补齐其它未计算周期」：只算缓存用不上的 part，已可用 part 直接复用。
    static func prefetchOtherPeriod(metaId: Int, period: KlinePeriod, data: [KlineItem]) {
        guard !data.isEmpty else { return }
        let store = ChartCacheStore.shared
        let parts = currentConfigParts(period: period)
        let entry = store.entry(for: metaId, period: period)
        store.invalidateChangedParts(metaId: metaId, period: period, currentParts: parts)
        let isBare = ChartConfigStore.shared.showBareK
        let mainValid = isBare || entry.mainUsable(currentPart: parts.main, dataCount: data.count)
        var subValid: [Bool] = []
        for i in 0..<3 {
            let cur = i < parts.subs.count ? parts.subs[i] : ""
            subValid.append(entry.subUsable(slot: i, currentPart: cur, dataCount: data.count))
        }
        if mainValid && subValid.allSatisfy({ $0 }) {
            entry.prefetchDone = true
            entry.bgCoverageEnd = data.count - 1
            return
        }
        guard !entry.isPrefetching else { return }
        guard let fullReq = makeFullRequest(data: data, period: period) else { return }
        let missingMain = !isBare && !mainValid
        let missingSubs = Set((0..<3).filter { !subValid[$0] })
        let req = makePartialEvalRequest(full: fullReq, recomputeMain: missingMain, recomputeSubs: missingSubs)
        if requestNeedsPython(fullReq: fullReq, recomputeMain: missingMain, recomputeSubs: missingSubs),
           !KlinePythonBridge.shared.isReady {
            KlinePythonBridge.shared.ensureOnce()
            return
        }
        let dataCount = data.count
        entry.isPrefetching = true
        Task { @MainActor in
            let result = await Task.detached(priority: .utility) {
                evaluatePartialRequest(req)
            }.value
            defer { entry.isPrefetching = false }
            guard let result, currentConfigParts(period: period) == parts else { return }
            let assembled = assemblePartialCurves(fullReq: fullReq, result: result, period: period,
                                                  recomputeMain: missingMain, recomputeSubs: missingSubs)
            if missingMain {
                entry.mainCurves = assembled.main ?? []
                entry.mainFingerprint = parts.main
                entry.mainReady = true
                entry.mainCache = MainIndicatorCache()
            }
            for slot in missingSubs {
                entry.subCurves[slot] = assembled.subs[slot] ?? []
                if slot < entry.subFingerprints.count { entry.subFingerprints[slot] = parts.subs[slot] }
                if slot < entry.subReady.count { entry.subReady[slot] = true }
            }
            entry.configFingerprint = parts.fullFingerprint
            entry.coverageStart = 0
            entry.coverageEnd = dataCount - 1
            entry.bgCoverageEnd = dataCount - 1
            entry.prefetchDone = true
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
        return PrefetchCalcRequest(calcStart: 0, calcEnd: data.count - 1, period: period, data: data,
                                   volumes: volumes, turnovers: turnovers, mainFormulas: main, mainIDs: mainIDs,
                                   subs: subs)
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
        return PrefetchCalcRequest(calcStart: req.calcStart, calcEnd: req.calcEnd, period: req.period,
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
                    guard !tdxAllNaN(out.values) else { continue }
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
