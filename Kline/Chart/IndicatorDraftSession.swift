//
//  IndicatorDraftSession.swift
//  Kline
//
//  指标试算草稿模式：给「调指标要试很多次」提供的隔离试算会话。
//  - 开启后：锁定当前标的，复制当前标的各周期的一份缓存副本；
//    期间所有指标公式/选择/自定义指标改动只写内存与副本缓存，
//    不写 UserDefaults / .tdx / 磁盘缓存（持久化被 gate 抑制）。
//  - 再次点击按钮：确认提交 → 持久化配置并删除标的副本缓存（全市场缓存改由 CNB 下发，不再本地重算）；
//    取消回退 → 丢弃副本缓存并把公式/选择/自定义指标恢复到开启前。
//

import Foundation
import Combine
import SwiftUI

/// 草稿期间抑制配置持久化的全局开关（ChartConfigStore / CustomIndicatorStore / SystemIndicatorStore 共用）
enum IndicatorDraftGate {
    static var suppressPersistence = false
}

@MainActor
final class IndicatorDraftSession: ObservableObject {
    static let shared = IndicatorDraftSession()

    /// 是否处于试算草稿模式
    @Published private(set) var isActive = false
    /// 是否正在提交（全市场缓存重写中）：界面显示进度遮罩并禁用交互
    @Published private(set) var isCommitting = false
    /// 锁定的当前标的
    @Published private(set) var targetMetaID: Int? = nil
    @Published private(set) var targetName: String = ""
    @Published private(set) var targetCode: String = ""

    private var configSnapshot: ChartConfigStore.IndicatorConfigSnapshot?
    private var baselineParts: [KlinePeriod: IndicatorConfigParts] = [:]
    private var customBaseline: [CustomIndicator] = []

    private init() {}

    // MARK: - 开启 / 取消 / 提交

    @discardableResult
    func begin(metaID: Int, name: String, code: String) -> Bool {
        guard !isActive, !isCommitting else { return false }
        guard DatabaseManager.shared.isLoaded else { return false }
        configSnapshot = ChartConfigStore.shared.indicatorSnapshot()
        baselineParts = Dictionary(uniqueKeysWithValues: KlinePeriod.allCases.map {
            ($0, KlineChartView.currentConfigParts(period: $0))
        })
        customBaseline = CustomIndicatorStore.shared.indicators
        targetMetaID = metaID
        targetName = name
        targetCode = code
        // 先置 gate，再让各 store 进入草稿态，确保任何后续写入都不落盘
        IndicatorDraftGate.suppressPersistence = true
        SystemIndicatorStore.shared.beginDraft()
        ChartCacheStore.shared.beginDraftCopy(metaId: metaID, periods: KlinePeriod.allCases)
        isActive = true
        // 让现有图表把 computation 状态（尤其 mainCache 引用）切到副本条目，避免草稿改指标污染全量缓存
        ChartConfigStore.shared.bumpIndicatorConfigRevision()
        DebugLogger.shared.log("[Draft] 开启试算：meta=\(metaID) \(name) \(code)")
        return true
    }

    struct ChangeSummary {
        var changedParts: [KlinePeriod: IndicatorChangedParts] = [:]
        /// 配置/自定义指标有变化（包含名称/颜色等不影响曲线计算的变化）
        var hasOtherChange: Bool = false
        var hasAnyChange: Bool { !changedParts.isEmpty || hasOtherChange }
        var description: String
    }

    /// 对比草稿基线，列出受影响的周期与 part（只读比较，开销极小）
    func summarizeChanges() -> ChangeSummary {
        var changed: [KlinePeriod: IndicatorChangedParts] = [:]
        for p in KlinePeriod.allCases {
            let now = KlineChartView.currentConfigParts(period: p)
            let before = baselineParts[p] ?? now
            var cp = IndicatorChangedParts()
            if before.main != now.main { cp.main = true }
            if before.subs.count == now.subs.count {
                for i in 0..<now.subs.count where before.subs[i] != now.subs[i] {
                    cp.subs.insert(i)
                }
            } else {
                cp.subs = [0, 1, 2]
            }
            if !cp.isEmpty { changed[p] = cp }
        }
        // 名称/颜色/新增删除自定义指标等不影响指纹的变化也要提示
        let cfgChanged = configSnapshot != ChartConfigStore.shared.indicatorSnapshot()
        let customChanged = customBaseline != CustomIndicatorStore.shared.indicators
        let subNames = ["副图1", "副图2", "副图3"]
        var lines: [String] = []
        for p in KlinePeriod.allCases {
            guard let c = changed[p] else { continue }
            var items: [String] = []
            if c.main { items.append("主图") }
            for i in c.subs.sorted() { items.append(subNames[i]) }
            lines.append("\(p.rawValue) · \(items.joined(separator: "/"))")
        }
        let desc: String
        if lines.isEmpty {
            desc = customChanged || cfgChanged
                ? "指标显示设置/自定义指标信息有变化，但未检测到需要重算缓存的部分。"
                : "未检测到指标变化。"
        } else {
            desc = "检测到变化：" + lines.joined(separator: "；") + "。\n提交后仅持久化配置并删除当前标的副本缓存（全市场缓存改由 CNB 下发，不再本地重算）。"
        }
        return ChangeSummary(changedParts: changed,
                             hasOtherChange: cfgChanged || customChanged,
                             description: desc)
    }

    /// 取消并回退到开启前的指标缓存、公式与选择
    func cancelAndRollback() {
        guard isActive, !isCommitting else { return }
        DebugLogger.shared.log("[Draft] 取消试算并回退：meta=\(targetMetaID ?? -1)")
        ChartCacheStore.shared.endDraft()
        if let snap = configSnapshot {
            ChartConfigStore.shared.restoreIndicatorSnapshot(snap)
        }
        CustomIndicatorStore.shared.restoreFromDraft(customBaseline)
        SystemIndicatorStore.shared.discardDraft()
        IndicatorDraftGate.suppressPersistence = false
        isActive = false
        targetMetaID = nil
        targetName = ""
        targetCode = ""
        configSnapshot = nil
        baselineParts = [:]
        customBaseline = []
        // 所有 store 都恢复后再统一通知图表重算（系统模板重载可能晚于配置恢复）
        ChartConfigStore.shared.bumpIndicatorConfigRevision()
    }

    /// 提交：持久化配置并删除标的副本缓存（全市场缓存改由 CNB 定时下发，不再本地重算）
    @discardableResult
    func commit() async -> Bool {
        guard isActive, !isCommitting else { return false }
        isCommitting = true
        defer { isCommitting = false }
        // 持久化配置（绕过 gate）
        ChartConfigStore.shared.flushIndicatorPersistence()
        CustomIndicatorStore.shared.commitDraftChanges()
        SystemIndicatorStore.shared.commitDraft()
        IndicatorDraftGate.suppressPersistence = false
        ChartCacheStore.shared.endDraft()
        DebugLogger.shared.log("[Draft] 提交完成：已持久化配置并删除标的副本缓存")
        isActive = false
        targetMetaID = nil
        targetName = ""
        targetCode = ""
        configSnapshot = nil
        baselineParts = [:]
        customBaseline = []
        ChartConfigStore.shared.bumpIndicatorConfigRevision()
        return true
    }
}
