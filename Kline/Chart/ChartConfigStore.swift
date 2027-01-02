//
//  ChartConfigStore.swift
//  Kline
//
//  图表配置持久化仓库：指标启用集合/裸K/镜像/分栏位置等跨页面持久化。
//  从 KlineChartView.swift 拆分而来（纯类型移动）。
//

import SwiftUI
import Combine

// MARK: - K 线数量配置对象

/// K 线数量配置对象：单图与联动多图分别独立配置（各自按周期记忆根数）
enum ChartVisibleCountScope: String, CaseIterable, Identifiable {
    case single
    case linked

    var id: String { rawValue }
    var title: String {
        switch self {
        case .single: return "单图"
        case .linked: return "联动多图"
        }
    }
}

// MARK: - 图表配置持久化仓库

/// 图表配置持久化仓库：K 线页重建（切换周期 / 返回行情重新进入）时保持指标与设置不重置。
final class ChartConfigStore: ObservableObject {
    static let shared = ChartConfigStore()

    /// 主图叠加指标（按周期独立，key = 周期；缺省用默认集合）。数据驱动，key 为 .tdx 指标 id。
    /// 全局持久化：只按周期记忆，与标的无关（任何标的共用同一份周期选择）。
    @Published var mainIndicatorsByPeriod: [KlinePeriod: Set<String>] = [:] {
        didSet { persistMainIndicators() }
    }
    /// 主图默认启用集合（MA + CMK）
    private static let defaultMainIndicators: Set<String> = ["MA", "CMK"]
    /// 当前周期启用的主图指标（缺省 MA + CMK）
    func mainIndicators(for period: KlinePeriod) -> Set<String> {
        mainIndicatorsByPeriod[period] ?? Self.defaultMainIndicators
    }
    /// 切换某主图指标的启用状态并保存到对应周期
    func toggleMainIndicator(_ id: String, period: KlinePeriod) {
        var cur = mainIndicators(for: period)
        if cur.contains(id) { cur.remove(id) } else { cur.insert(id) }
        var copy = mainIndicatorsByPeriod
        copy[period] = cur
        mainIndicatorsByPeriod = copy
    }
    /// 主图指标按周期落盘：周期 rawValue → 指标 id 数组
    private func persistMainIndicators() {
        writeMainIndicators()
    }
    private func writeMainIndicators() {
        var box: [String: [String]] = [:]
        for (period, ids) in mainIndicatorsByPeriod {
            box[period.rawValue] = ids.sorted()
        }
        if let data = try? JSONEncoder().encode(box) {
            UserDefaults.standard.set(data, forKey: Self.mainIndicatorsByPeriodKey)
        }
    }
    @Published var showBareK = false {
        didSet {
            UserDefaults.standard.set(showBareK, forKey: Self.showBareKKey)
        }
    }
    /// 悬浮按钮显示开关（K 线设置「显示」）：默认关闭；
    /// 关闭时禁用且不显示悬浮按钮，开启后恢复显示（持久化，重启保留）
    @Published var showFloatingAccessory: Bool = false {
        didSet { UserDefaults.standard.set(showFloatingAccessory, forKey: Self.showFloatingAccessoryKey) }
    }
    // 当前行情周期（跨页面/跨标的持久，返回行情再进入时保持上次选择）
    @Published var selectedPeriod: KlinePeriod = .weekly
    // K线类型与图层显示（设置面板）；显示组配置全标的统一持久记忆
    @Published var chartStyle: ChartStyle = .bare {
        didSet { UserDefaults.standard.set(chartStyle.rawValue, forKey: Self.chartStyleKey) }
    }
    @Published var displaySettings = ChartDisplaySettings() {
        didSet {
            if let data = try? JSONEncoder().encode(displaySettings) {
                UserDefaults.standard.set(data, forKey: Self.displaySettingsKey)
            }
        }
    }
    /// 单图各周期可见 K 线数量（K 线设置「K线数量 · 单图」；沿用旧版共享 key 兼容历史配置，
    /// 全局持久化、与标的无关）
    @Published var singleVisibleCountByPeriod: [KlinePeriod: Int] = [:] {
        didSet {
            var box: [String: Int] = [:]
            for (period, count) in singleVisibleCountByPeriod {
                box[period.rawValue] = count
            }
            if let data = try? JSONEncoder().encode(box) {
                UserDefaults.standard.set(data, forKey: Self.visibleCountByPeriodKey)
            }
        }
    }
    /// 联动多图各周期可见 K 线数量（K 线设置「K线数量 · 联动多图」，与单图独立配置；
    /// 全局持久化、与标的无关）
    @Published var linkedVisibleCountByPeriod: [KlinePeriod: Int] = [:] {
        didSet {
            var box: [String: Int] = [:]
            for (period, count) in linkedVisibleCountByPeriod {
                box[period.rawValue] = count
            }
            if let data = try? JSONEncoder().encode(box) {
                UserDefaults.standard.set(data, forKey: Self.linkedVisibleCountByPeriodKey)
            }
        }
    }
    /// 某周期当前配置的可见 K 线数量（按单图 / 联动多图区分配置；未设置过 → 默认 100）
    func visibleCountOption(for period: KlinePeriod, scope: ChartVisibleCountScope = .single) -> Int {
        let box = scope == .single ? singleVisibleCountByPeriod : linkedVisibleCountByPeriod
        return box[period] ?? Self.defaultVisibleCountOption
    }
    /// 某周期当前配置的可见 K 线数量（CGFloat，供图表初始化）
    func visibleCount(for period: KlinePeriod, scope: ChartVisibleCountScope = .single) -> CGFloat {
        CGFloat(visibleCountOption(for: period, scope: scope))
    }
    /// 设置某周期（指定单图/联动多图）的可见 K 线数量（仅接受下拉候选值 20~120 步进 10）
    func setVisibleCount(_ count: Int, for period: KlinePeriod, scope: ChartVisibleCountScope = .single) {
        guard Self.visibleCountOptions.contains(count),
              visibleCountOption(for: period, scope: scope) != count else { return }
        switch scope {
        case .single:
            var next = singleVisibleCountByPeriod
            next[period] = count
            singleVisibleCountByPeriod = next
        case .linked:
            var next = linkedVisibleCountByPeriod
            next[period] = count
            linkedVisibleCountByPeriod = next
        }
    }
    // 主图自定义指标（按周期独立，全局持久化、与标的无关）
    @Published var activeCustomByPeriod: [KlinePeriod: UUID] = [:] {
        didSet { persistActiveCustom() }
    }
    /// 当前周期激活的自定义指标 id
    func activeCustomIndicatorID(for period: KlinePeriod) -> UUID? {
        activeCustomByPeriod[period]
    }
    func setActiveCustom(_ id: UUID?, for period: KlinePeriod) {
        var copy = activeCustomByPeriod
        if let id { copy[period] = id } else { copy.removeValue(forKey: period) }
        activeCustomByPeriod = copy
    }
    /// 主图激活的自定义指标按周期落盘：周期 rawValue → 自定义指标 UUID 字符串
    private func persistActiveCustom() {
        writeActiveCustom()
    }
    private func writeActiveCustom() {
        var box: [String: String] = [:]
        for (period, id) in activeCustomByPeriod {
            box[period.rawValue] = id.uuidString
        }
        if let data = try? JSONEncoder().encode(box) {
            UserDefaults.standard.set(data, forKey: Self.activeCustomByPeriodKey)
        }
    }
    // 全局多/空镜像（顶部导航栏按钮控制）：开启后主图与所有副图图形取负镜像（空头）
    @Published var mainMirrored = false
    /// 双联动的各分隔线位置（归一化 0..1，长度为 视图数-1；2视图=[左分界]，3=[左,中]，4=[左,中,右]）。
    /// 每靠一条分隔线独立持久记忆，点击「边」后可拖动调整对应视图宽度。
    @Published var dualSplitPositions: [Double] = [0.5] {
        didSet {
            if let data = try? JSONEncoder().encode(dualSplitPositions) {
                UserDefaults.standard.set(data, forKey: Self.splitPositionsKey)
            }
        }
    }
    /// UserDefaults 键：双联动各分隔线位置
    static let splitPositionsKey = "kline.dualLink.splitPositions"
    /// 旧版单一占比键（兼容迁移到新数组模型）
    static let legacySplitRatioKey = "kline.dualLink.splitRatio"

    /// UserDefaults 键：显示组（K线类型 / 图层显示 / 裸K）。全标的统一，persist 于本 store。
    static let chartStyleKey = "kline.config.chartStyle"
    static let showBareKKey = "kline.config.showBareK"
    static let displaySettingsKey = "kline.config.displaySettings"
    /// UserDefaults 键：悬浮按钮显示开关（默认 false）
    static let showFloatingAccessoryKey = "kline.config.showFloatingAccessory"
    /// UserDefaults 键：单图各周期可见 K 线数量（全局，与标的无关；旧版共享 key，语义迁移为单图配置）
    static let visibleCountByPeriodKey = "kline.config.visibleCountByPeriod"
    /// UserDefaults 键：联动多图各周期可见 K 线数量（全局，与标的无关）
    static let linkedVisibleCountByPeriodKey = "kline.config.linkedVisibleCountByPeriod"
    /// UserDefaults 键：各周期启用的主图指标（全局，与标的无关）
    static let mainIndicatorsByPeriodKey = "kline.config.mainIndicatorsByPeriod"
    /// UserDefaults 键：各周期激活的主图自定义指标（全局，与标的无关）
    static let activeCustomByPeriodKey = "kline.config.activeCustomByPeriod"
    /// UserDefaults 键：各周期三副图指标选择（全局，与标的无关）
    static let subSelectionsByPeriodKey = "kline.config.subSelectionsByPeriod"
    /// K 线数量下拉候选（20、30、...、120）
    static let visibleCountOptions: [Int] = Array(stride(from: 20, through: 120, by: 10))
    static let defaultVisibleCountOption = 100

    /// 取 N 个视图的分隔线位置；长度不足时补齐到 N-1 个（默认均分）
    func dualDividers(for count: Int) -> [Double] {
        let need = max(0, count - 1)
        guard need > 0 else { return [] }
        if dualSplitPositions.count == need { return dualSplitPositions }
        // 长度不匹配：重建为均分
        return (1...need).map { Double($0) / Double(count) }
    }

    // 三个副图（跨周期共享实例，但选择按周期记忆）
    let subTop = SubChartModel()
    let subBottom = SubChartModel()
    let subThird = SubChartModel()

    /// 三副图按周期记忆（key = 周期，value = 三副图选择；无记忆时用默认 CDJ/COL/MACD）
    /// 全局持久化：只按周期记忆，与标的无关（任何标的共用同一份周期选择）。
    private var subscriptByPeriod: [KlinePeriod: [SubChartSelection]] = [:] {
        didSet { persistSubSelections() }
    }

    /// 三副图默认选择
    private static let defaultSubSelections: [SubChartSelection] = [
        SubChartSelection(kind: "CDJ", customID: nil),
        SubChartSelection(kind: "COL", customID: nil),
        SubChartSelection(kind: "MACD", customID: nil),
    ]

    /// 取某周期的三副图记忆（无记忆时返回默认选择），不修改共享模型。
    /// 后台预计算、双联动隔离视图等"不落地共享模型"的读取统一走这里，保证副图按周期完全独立。
    func subSelections(for period: KlinePeriod) -> [SubChartSelection] {
        if let s = subscriptByPeriod[period], s.count == 3 { return s }
        return Self.defaultSubSelections
    }

    /// 把某周期的三副图记忆应用进共享 subTop/subBottom/subThird（无记忆时用默认）
    func applySubKinds(for period: KlinePeriod) {
        let sels = subSelections(for: period)
        apply(sels[0], to: subTop)
        apply(sels[1], to: subBottom)
        apply(sels[2], to: subThird)
    }

    /// 一键恢复到指标缓存配置：把某周期的主图/副图选择与主图激活自定义指标写回仓库并持久化
    func restoreCachedSelection(period: KlinePeriod, main: Set<String>,
                                subs: [SubChartSelection], activeCustom: UUID?) {
        if mainIndicatorsByPeriod[period] != main {
            var copy = mainIndicatorsByPeriod
            copy[period] = main
            mainIndicatorsByPeriod = copy
        }
        let normalizedSubs = subs.count == 3 ? subs : Self.defaultSubSelections
        if subscriptByPeriod[period] != normalizedSubs {
            var copy = subscriptByPeriod
            copy[period] = normalizedSubs
            subscriptByPeriod = copy
        }
        if activeCustomByPeriod[period] != activeCustom {
            setActiveCustom(activeCustom, for: period)
        }
    }
    /// 记录三副图的选择（含自定义指标 id）到某周期。
    /// 必须显式传入调用方图表的三副图模型：联动多图（isolatedSubs）下各格使用独立模型，
    /// 共享仓库的 subTop/subBottom/subThird 并不是该格实际选择，读取它们会记错周期记忆。
    func recordSubKinds(for period: KlinePeriod,
                        top: SubChartModel, bottom: SubChartModel, third: SubChartModel) {
        subscriptByPeriod[period] = [sel(from: top), sel(from: bottom), sel(from: third)]
    }
    /// 三副图选择按周期落盘：周期 rawValue → 三个副图选择
    private func persistSubSelections() {
        writeSubSelections()
    }
    private func writeSubSelections() {
        var box: [String: [SubChartSelection]] = [:]
        for (period, sels) in subscriptByPeriod {
            box[period.rawValue] = sels
        }
        if let data = try? JSONEncoder().encode(box) {
            UserDefaults.standard.set(data, forKey: Self.subSelectionsByPeriodKey)
        }
    }

    // MARK: - 指标配置变更通知

    /// 指标配置/模板变更后自增：驱动各 KlineChartView 重新同步副图选择并强制刷新
    @Published private(set) var indicatorConfigRevision: Int = 0
    func bumpIndicatorConfigRevision() { indicatorConfigRevision &+= 1 }

    /// 重置指标配置为默认（「重置内置指标」调用）：清空四周期主/副图选择与自定义激活，恢复非裸K
    func resetIndicatorConfigToDefaults() {
        mainIndicatorsByPeriod = [:]
        activeCustomByPeriod = [:]
        showBareK = false
        subscriptByPeriod = [:]
        bumpIndicatorConfigRevision()
    }

    private func apply(_ s: SubChartSelection, to m: SubChartModel) {
        if m.kind != s.kind || m.activeCustomID != s.customID {
            m.kind = s.kind
            m.activeCustomID = s.customID
        }
    }
    private func sel(from m: SubChartModel) -> SubChartSelection {
        SubChartSelection(kind: m.kind, customID: m.activeCustomID)
    }

    private init() {
        // 恢复显示组配置（K线类型 / 图层显示 / 裸K）：全标的统一记忆，重启保留。
        // 注意：通用组（行情周期/联动视图数量）由各自 store 负责持久化，本 init 不触碰。
        if let raw = UserDefaults.standard.string(forKey: Self.chartStyleKey),
           let style = ChartStyle(rawValue: raw) {
            chartStyle = style
        }
        showBareK = UserDefaults.standard.bool(forKey: Self.showBareKKey)
        // 悬浮按钮开关：默认关闭（未设置过 → false）
        showFloatingAccessory = UserDefaults.standard.bool(forKey: Self.showFloatingAccessoryKey)
        if let data = UserDefaults.standard.data(forKey: Self.displaySettingsKey),
           let ds = try? JSONDecoder().decode(ChartDisplaySettings.self, from: data) {
            displaySettings = ds
        }
        if let data = UserDefaults.standard.data(forKey: Self.visibleCountByPeriodKey),
           let box = try? JSONDecoder().decode([String: Int].self, from: data) {
            var loaded: [KlinePeriod: Int] = [:]
            for (raw, count) in box {
                guard let period = KlinePeriod(rawValue: raw),
                      Self.visibleCountOptions.contains(count) else { continue }
                loaded[period] = count
            }
            singleVisibleCountByPeriod = loaded
        }
        if let data = UserDefaults.standard.data(forKey: Self.linkedVisibleCountByPeriodKey),
           let box = try? JSONDecoder().decode([String: Int].self, from: data) {
            var loaded: [KlinePeriod: Int] = [:]
            for (raw, count) in box {
                guard let period = KlinePeriod(rawValue: raw),
                      Self.visibleCountOptions.contains(count) else { continue }
                loaded[period] = count
            }
            linkedVisibleCountByPeriod = loaded
        } else {
            // 首次从旧版「按周期统一配置」拆分为单图 / 联动多图两份：
            // 联动多图沿用旧版共享配置，避免升级后多图可见窗口突然变化；此后两份独立修改
            linkedVisibleCountByPeriod = singleVisibleCountByPeriod
        }
        // 恢复各周期主图指标选择（按周期全局记忆，与标的无关）
        if let data = UserDefaults.standard.data(forKey: Self.mainIndicatorsByPeriodKey),
           let box = try? JSONDecoder().decode([String: [String]].self, from: data) {
            var loaded: [KlinePeriod: Set<String>] = [:]
            for (raw, ids) in box {
                guard let period = KlinePeriod(rawValue: raw) else { continue }
                loaded[period] = Set(ids)
            }
            mainIndicatorsByPeriod = loaded
        }
        // 恢复各周期主图激活的自定义指标（按周期全局记忆，与标的无关）
        if let data = UserDefaults.standard.data(forKey: Self.activeCustomByPeriodKey),
           let box = try? JSONDecoder().decode([String: String].self, from: data) {
            var loaded: [KlinePeriod: UUID] = [:]
            for (raw, uuidString) in box {
                guard let period = KlinePeriod(rawValue: raw),
                      let id = UUID(uuidString: uuidString) else { continue }
                loaded[period] = id
            }
            activeCustomByPeriod = loaded
        }
        // 恢复各周期三副图指标选择（按周期全局记忆，与标的无关）
        if let data = UserDefaults.standard.data(forKey: Self.subSelectionsByPeriodKey),
           let box = try? JSONDecoder().decode([String: [SubChartSelection]].self, from: data) {
            var loaded: [KlinePeriod: [SubChartSelection]] = [:]
            for (raw, sels) in box {
                guard let period = KlinePeriod(rawValue: raw), sels.count == 3 else { continue }
                loaded[period] = sels
            }
            subscriptByPeriod = loaded
        }
        subTop.kind = "CDJ"
        subBottom.kind = "COL"
        subThird.kind = "MACD"
        // 恢复双联动分隔线位置记忆（优先新数组 key；旧单一占比 key 迁移为 [ratio]）
        if let data = UserDefaults.standard.data(forKey: Self.splitPositionsKey),
           let arr = try? JSONDecoder().decode([Double].self, from: data), !arr.isEmpty {
            dualSplitPositions = arr
        } else {
            let legacy = UserDefaults.standard.double(forKey: Self.legacySplitRatioKey)
            if legacy > 0 { dualSplitPositions = [legacy] }
        }
    }
}
