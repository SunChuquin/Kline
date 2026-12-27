//
//  MarketRow.swift
//  Kline
//
//  单只股票一行的字段值模型（subscript 取值 + 最近 N 根年线缓存 + 格式化）。从 MarketFieldKit.swift 拆分。
//

import Foundation
import SwiftUI
import UIKit

// MARK: - 单只股票的一行数据（包含值缓存）

/// 数据截止口径槽位：latest = 最新日期口径；cutoff = 截止日期口径（按 cutoffReference 截断）
enum MarketRowCutoffSlot: Hashable {
    case latest
    case cutoff
}

/// 一行数据：字段值通过 subscript 取值；nil 表示该字段当前无有效值（比如 K线不足、数据还没加载完）
/// 双口径缓存：每只标的只取一次全量年线，内存中同时维护「最新日期」与「截止日期」两套窗口 + 引擎字段值，
/// 切换数据截止开关时只切换展示口径（瞬时），无需重新读库/重算。
final class MarketRow: Identifiable, Hashable {
    let metaID: Int
    private(set) var meta: MetaItem
    /// 迷你走势收盘价（只对首页卡片等少数标的按需拉取长历史，不随全市场行预取）
    private(set) var sparklineCloses: [Double] = []

    /// 每套口径的窗口根数（基础行情字段只需要最后一根 + 前一根 close）
    static let lookbackWindow = 2

    /// 全量年线缓存（升序，旧→新；未按截止日期过滤，两套口径共用一次 DB 读取）
    private(set) var fullBars: [KlineItem]?
    /// 全量年线是否已完成一次取数（含取回空数据，避免无数据标的被反复重取）
    private(set) var fullBarsSettled: Bool = false
    /// 各口径的最近 bars 窗口（升序；空数组 = 该口径无数据）
    private var barsBySlot: [MarketRowCutoffSlot: [KlineItem]] = [:]
    /// 各口径的引擎字段值缓存（阶段 C / §11.41：**字段计算的唯一来源**）
    private var valuesBySlot: [MarketRowCutoffSlot: [MarketField: Double?]] = [:]
    /// 各口径引擎字段是否已完成一轮计算 / 是否成功产出
    private var snapshotSettledSlots: Set<MarketRowCutoffSlot> = []
    private var snapshotSucceededSlots: Set<MarketRowCutoffSlot> = []
    /// 当前展示口径（截止开关开 → cutoff；关 → latest）
    private(set) var activeSlot: MarketRowCutoffSlot = .latest
    /// cutoff 口径最近一次切窗使用的截止日期（相同则切窗不重置快照）
    private(set) var cutoffReference: Int?
    /// 文本渲染缓存：字段 key 是 rawValue + _txt 后缀（按当前展示口径渲染）
    private var textCache: [String: String] = [:]

    /// 当前展示口径的最近 bars（nil = 尚未完成预取；空数组 = 已取但该口径无数据）
    var recentBars: [KlineItem]? { barsBySlot[activeSlot] }
    /// 当前展示口径是否有数据
    var hasBars: Bool { (recentBars?.isEmpty ?? true) == false }
    /// 全量年线是否已完成取数（原 barsSettled 语义：含空数据已结算）
    var barsSettled: Bool { fullBarsSettled }
    /// 当前展示口径的引擎字段是否已结算（成功 / 失败 / 空数据均置 true）
    var snapshotSettled: Bool { snapshotSettledSlots.contains(activeSlot) }
    /// 当前展示口径的引擎字段是否成功产出结果（阶段 C 唯一来源）
    var snapshotSucceeded: Bool { snapshotSucceededSlots.contains(activeSlot) }

    /// 行缓存是否完全就绪（bars 已取过 + 引擎字段已结算）：列表排序与进度条按此口径
    var isReady: Bool { barsSettled && snapshotSettled }

    /// 迷你走势用的收盘价序列（按需加载）；无数据返回空数组
    var recentCloses: [Double] { sparklineCloses }

    /// 写入按需加载的迷你走势收盘价
    func setSparklineCloses(_ closes: [Double]) {
        sparklineCloses = closes
    }

    init(meta: MetaItem) {
        self.metaID = meta.id
        self.meta = meta
    }

    /// 仅更新标的基础信息（当前用于每日 meta.name 刷新）：失效文本缓存，保留 K 线与其他字段缓存
    func updateMeta(_ newMeta: MetaItem) {
        guard newMeta.id == metaID else { return }
        meta = newMeta
        textCache.removeAll(keepingCapacity: true)
    }

    var id: Int { metaID }

    // MARK: - 双口径缓存写入

    /// 写入全量年线（升序）并按截止参考日派生两套口径窗口；两套快照重置（需重新计算）
    func setFullBars(_ bars: [KlineItem], cutoffReference: Int?) {
        fullBars = bars
        fullBarsSettled = true
        self.cutoffReference = cutoffReference
        barsBySlot = [
            .latest: Array(bars.suffix(Self.lookbackWindow)),
            .cutoff: Self.cutoffWindow(bars, cutoff: cutoffReference),
        ]
        valuesBySlot.removeAll(keepingCapacity: true)
        snapshotSettledSlots.removeAll()
        snapshotSucceededSlots.removeAll()
        textCache.removeAll(keepingCapacity: true)
    }

    /// 重新切 cutoff 口径窗口（修改数据截止日期时调用）；参考日未变 → 不动（返回 false）。
    /// - Returns: 是否需要为 cutoff 口径重算引擎快照（窗口为空时直接标记结算并返回 false）
    @discardableResult
    func resliceCutoff(cutoff: Int?) -> Bool {
        guard fullBarsSettled else { return false }
        guard cutoff != cutoffReference else { return false }
        cutoffReference = cutoff
        let window = Self.cutoffWindow(fullBars ?? [], cutoff: cutoff)
        barsBySlot[.cutoff] = window
        valuesBySlot[.cutoff] = nil
        snapshotSettledSlots.remove(.cutoff)
        snapshotSucceededSlots.remove(.cutoff)
        if activeSlot == .cutoff { textCache.removeAll(keepingCapacity: true) }
        if window.isEmpty {
            // 截止日前无数据（如截止日后上市）：标记结算（失败态），避免进度条/排序一直等待
            snapshotSettledSlots.insert(.cutoff)
            return false
        }
        return true
    }

    /// 切换当前展示口径（数据截止开关开/关）；相同则无操作
    func setActiveSlot(_ slot: MarketRowCutoffSlot) {
        guard activeSlot != slot else { return }
        activeSlot = slot
        textCache.removeAll(keepingCapacity: true)
    }

    /// 某口径的最近 bars 窗口（nil = 尚未派生）
    func barsWindow(for slot: MarketRowCutoffSlot) -> [KlineItem]? {
        barsBySlot[slot]
    }

    /// 写入某口径的引擎字段值（整批替换）。
    /// ⚠️ §11.41 回归点：**必须同时失效该口径（若为当前展示口径）的文本缓存**。引擎值到达前 UI 已经渲染过一次，
    /// 那时 `number()` 为空 → `text()` 把 `"-"` 写进 `textCache`；若不失效，
    /// 之后引擎真值写入也不会让 `text()` 更新，表现为**行情表/卡片全列恒显 "-"**（2026-10-19 实测）。
    func setSnapshotValues(_ values: [MarketField: Double?], for slot: MarketRowCutoffSlot) {
        valuesBySlot[slot] = values
        if slot == activeSlot { textCache.removeAll(keepingCapacity: true) }
    }

    /// 标记某口径引擎字段本轮已结算（成功/失败/跳过都置位，供进度条与排序等待判定）
    func markSnapshotSettled(success: Bool, for slot: MarketRowCutoffSlot) {
        snapshotSettledSlots.insert(slot)
        if success { snapshotSucceededSlots.insert(slot) } else { snapshotSucceededSlots.remove(slot) }
    }

    /// 清空某口径的引擎字段值（引擎失败时调用）→ 该口径呈**显式空态**（渲染 "-"）。
    func clearSnapshotValues(for slot: MarketRowCutoffSlot) {
        valuesBySlot[slot] = nil
        if slot == activeSlot { textCache.removeAll(keepingCapacity: true) }
    }

    /// 清空两套口径的引擎字段值（引擎不可用时调用）→ 呈显式空态（渲染 "-"）。
    func clearAllSnapshotValues() {
        valuesBySlot.removeAll()
        snapshotSettledSlots = [.latest, .cutoff]
        snapshotSucceededSlots.removeAll()
        textCache.removeAll(keepingCapacity: true)
    }

    /// 截止口径窗口：全量 bars 中 date <= cutoff 的最后 lookbackWindow 根（cutoff nil → 全量最后窗口）
    private static func cutoffWindow(_ bars: [KlineItem], cutoff: Int?) -> [KlineItem] {
        guard let cutoff else { return Array(bars.suffix(lookbackWindow)) }
        return Array(bars.filter { $0.date <= cutoff }.suffix(lookbackWindow))
    }

    static func == (lhs: MarketRow, rhs: MarketRow) -> Bool {
        lhs.metaID == rhs.metaID
    }
    func hash(into hasher: inout Hasher) {
        hasher.combine(metaID)
    }

    // MARK: - 字段取值入口

    /// 获取字段的 Double 值（数值字段）；非数值字段 / 引擎尚未给出该字段返回 nil。
    /// §11.41：**引擎为字段计算的唯一来源**（`quote_snapshot_batch` → `setPythonValue`）。
    /// Swift 现状算法（compute / rangePct / ytdPct / ma）与其运行时回退已整体删除；
    /// 对拍基准移到测试目标 `QuoteSnapshotOracle`（仅回归网用，生产不可达）。
    func number(_ f: MarketField) -> Double? {
        guard let v = valuesBySlot[activeSlot]?[f] else { return nil }
        return v
    }

    /// 获取字段的文本值（用于表格显示）
    func text(_ f: MarketField) -> String {
        let key = "\(f.rawValue)_txt"
        if let s = textCache[key] { return s }
        let s = Self.render(f, meta: meta, number: number(f), bars: recentBars)
        textCache[key] = s
        return s
    }

    /// 字段颜色：根据 changePct 的正负给出红/绿/主文字色（A 股红涨绿跌，走全局 Token）
    func tintColor(_ f: MarketField) -> UIColor {
        guard f.isTintedByChange else { return AppColors.textPrimaryUI }
        let pct = number(.changePct) ?? 0
        if pct > 0 { return AppColors.marketUpUI }
        if pct < 0 { return AppColors.marketDownUI }
        return AppColors.textPrimaryUI
    }

    // MARK: - 纯函数渲染（只做展示格式化，不做数值计算）

    /// 给定 meta + bars → 渲染成字符串
    static func render(_ f: MarketField, meta: MetaItem, number: Double?, bars: [KlineItem]?) -> String {
        switch f {
        case .code: return meta.displayCode
        case .name: return meta.name
        case .type: return meta.type
        case .lastDate:
            // 数据日期直接取 meta.lastDate，不再依赖行缓存保留历史 K 线
            guard let lastDate = meta.lastDate else { return "-" }
            let s = String(lastDate)
            guard s.count == 8 else { return s }
            return "\(s.prefix(4))-\(s.dropFirst(4).prefix(2))-\(s.dropFirst(6))"
        case .volume:
            guard let v = number else { return "-" }
            return formatVolume(v)
        case .turnover:
            guard let v = number else { return "-" }
            return formatTurnover(v)
        case .changePct, .amplitude, .turnoverRate,
             .pct3d, .pct5d, .pct10d, .pct20d, .pct60d, .pctYTD:
            guard let v = number else { return "-" }
            let sign = v > 0 ? "+" : ""
            return "\(sign)\(String(format: "%.2f", v))%"
        case .change:
            guard let v = number else { return "-" }
            let sign = v > 0 ? "+" : ""
            return "\(sign)\(String(format: "%.2f", v))"
        case .volRatio:
            guard let v = number else { return "-" }
            return String(format: "%.2f", v)
        case .latestPrice, .prevClose, .open, .high, .low,
             .ma5, .ma10, .ma20, .ma60:
            guard let v = number else { return "-" }
            return String(format: "%.2f", v)
        }
    }

    // MARK: - 辅助（展示格式化）

    static func formatVolume(_ v: Double) -> String {
        if v >= 100_000_000 { return String(format: "%.2f亿", v / 100_000_000) }
        if v >= 10_000 { return String(format: "%.2f万", v / 10_000) }
        return String(format: "%.0f", v)
    }
    static func formatTurnover(_ v: Double) -> String { formatVolume(v) }
}

