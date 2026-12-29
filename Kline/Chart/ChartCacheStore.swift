//
//  ChartCacheStore.swift
//  Kline
//
//  图表指标计算缓存：按 (标的ID, 周期) 缓存主图/副图曲线与计算覆盖状态，
//  同一标的内切换周期或重新进入时不重复计算；LRU 保留最近 3 个标的的所有周期缓存。
//
//  Created by 孙楚昆 on 2026/8/29.
//

import SwiftUI

/// 图表指标计算缓存仓库（全局单例）
final class ChartCacheStore {
    static let shared = ChartCacheStore()

    /// 单个 (标的, 周期) 的指标计算缓存
    final class Entry {
        /// 主图指标曲线（值类型，计算后写回）
        var mainCurves: [IndicatorLine] = []
        /// 主图各指标按输出行的缓存（class 引用，与视图共享同一实例）
        var mainCache = MainIndicatorCache()
        /// 副图曲线（槽位 0/1/2 → subTop/subBottom/subThird）
        var subCurves: [Int: [IndicatorLine]] = [:]
        /// 前台近似计算的覆盖区间（绝对索引）
        var coverageStart = 0
        var coverageEnd = -1
        /// 后台正确计算的覆盖末端（从数据开头向右推进）
        var bgCoverageEnd = 0
        /// 该周期是否已完成全量正确预计算（用于“当前周期算完后继续算其它周期”）
        var prefetchDone = false
        /// 后台预计算是否进行中（避免对同一周期重复启动）
        var isPrefetching = false
        /// 计算该缓存时所用的指标配置整条指纹（兼容旧逻辑/诊断）
        var configFingerprint = ""
        /// 主图 part 的配置指纹（READY 时代表该曲线对应的配置；空串也可能是合法配置）
        var mainFingerprint = ""
        /// 三个副图槽位各自的配置指纹
        var subFingerprints: [String] = ["", "", ""]
        /// part 是否已有按该指纹计算完成的曲线（允许配置串为空 / 曲线为空的合法结果）
        var mainReady = false
        var subReady: [Bool] = [false, false, false]

        /// 主图缓存是否可直接复用（已完成且指纹一致、曲线长度与当前数据对齐）
        func mainUsable(currentPart: String, dataCount: Int) -> Bool {
            mainReady && mainFingerprint == currentPart
                && mainCurves.allSatisfy { $0.values.count == dataCount }
        }

        /// 副图槽位缓存是否可直接复用
        func subUsable(slot: Int, currentPart: String, dataCount: Int) -> Bool {
            guard slot >= 0, slot < 3, slot < subFingerprints.count, slot < subReady.count else { return false }
            guard subReady[slot], subFingerprints[slot] == currentPart else { return false }
            guard let curves = subCurves[slot] else { return false }
            return curves.allSatisfy { $0.values.count == dataCount }
        }
    }

    struct CacheKey: Hashable {
        let metaId: Int
        let period: KlinePeriod
    }

    /// 深度复制条目：草稿模式持有独立副本，不污染全量内存缓存（尤其 mainCache 是 class 引用）
    func deepCopyEntry(_ src: Entry) -> Entry {
        let e = Entry()
        e.mainCurves = src.mainCurves
        e.mainCache = src.mainCache.copyForDraft()
        e.subCurves = src.subCurves
        e.coverageStart = src.coverageStart
        e.coverageEnd = src.coverageEnd
        e.bgCoverageEnd = src.bgCoverageEnd
        e.prefetchDone = src.prefetchDone
        e.isPrefetching = false
        e.configFingerprint = src.configFingerprint
        e.mainFingerprint = src.mainFingerprint
        e.subFingerprints = src.subFingerprints
        e.mainReady = src.mainReady
        e.subReady = src.subReady
        return e
    }

    private var entries: [CacheKey: Entry] = [:]
    /// 标的 LRU 顺序（最近使用的在末尾）
    private var metaOrder: [Int] = []
    /// 内存 LRU 上限：全量结果落盘后按需读盘，内存只保留少量最近使用的标的
    private let maxMetaCount = 12

    /// 草稿模式（指标试算）隔离缓存：只保存当前锁定标的的副本，绝不写全量缓存/磁盘
    private var draftEntries: [CacheKey: Entry] = [:]
    private var draftMetaID: Int? = nil
    var isDraftScoped: Bool { draftMetaID != nil }

    /// 获取 (标的, 周期) 的缓存条目（不存在则先尝试沙盒磁盘缓存，再创建空条目），并更新标的 LRU
    func entry(for metaId: Int, period: KlinePeriod) -> Entry {
        let key = CacheKey(metaId: metaId, period: period)
        if let draftMetaID {
            if metaId == draftMetaID {
                if let e = draftEntries[key] { return e }
                let e = Entry()
                draftEntries[key] = e
                return e
            }
            // 草稿模式锁定当前标的：其他标的（理论上不会出现）返回不落库的临时条目，避免污染全量缓存
            return Entry()
        }
        let e: Entry
        if let existing = entries[key] {
            e = existing
        } else if let diskEntry = IndicatorDiskCache.shared.loadEntry(
            metaId: metaId, period: period,
            currentParts: KlineChartView.currentConfigParts(period: period)) {
            entries[key] = diskEntry
            e = diskEntry
        } else {
            e = Entry()
            entries[key] = e
        }
        touch(metaId)
        return e
    }

    /// 预取某标的各周期指标缓存到内存 LRU（供相邻标的点击切换时首帧直接命中）
    func prewarm(metaId: Int, periods: [KlinePeriod]) {
        guard draftMetaID == nil else { return }
        for p in periods {
            _ = entry(for: metaId, period: p)
        }
    }

    // MARK: - 草稿模式（指标试算）隔离

    /// 进入草稿：复制当前标的各周期的一份缓存副本（优先内存，其次磁盘），全量缓存保持不动
    func beginDraftCopy(metaId: Int, periods: [KlinePeriod]) {
        draftEntries.removeAll()
        draftMetaID = metaId
        for p in periods {
            let key = CacheKey(metaId: metaId, period: p)
            let parts = KlineChartView.currentConfigParts(period: p)
            let src: Entry?
            if let existing = entries[key] {
                src = existing
            } else if let disk = IndicatorDiskCache.shared.loadEntry(metaId: metaId, period: p,
                                                                     currentParts: parts) {
                src = disk
            } else {
                src = nil
            }
            draftEntries[key] = src.map { deepCopyEntry($0) } ?? Entry()
        }
    }

    /// 结束草稿：丢弃所有副本缓存（全量缓存与磁盘从未被草稿写入）
    func endDraft() {
        draftEntries.removeAll()
        draftMetaID = nil
    }

    /// 提交后丢弃指定周期的内存条目（下次访问按新配置重新从新磁盘缓存读取）
    func discardMemoryEntries(forPeriods periods: Set<KlinePeriod>) {
        guard !periods.isEmpty else { return }
        entries = entries.filter { !periods.contains($0.key.period) }
    }

    /// 预热专用：获取/创建缓存条目但不更新 LRU（保留兼容）
    func warmupEntry(for metaId: Int, period: KlinePeriod) -> Entry {
        let key = CacheKey(metaId: metaId, period: period)
        if let existing = entries[key] { return existing }
        let e = Entry()
        entries[key] = e
        return e
    }

    /// 当前内存缓存条目数（性能日志用）
    var entryCount: Int { entries.count }

    /// 内存 + 磁盘缓存条目数（性能日志用）
    var totalEntryCount: Int { entries.count + IndicatorDiskCache.shared.storedEntryCount }

    /// 配置对比（part 粒度）：清掉与当前配置不符的 part 曲线并返回变更集合；
    /// 指纹一致且曲线长度匹配的 part 保持原样（不整条失效、不整条重算）。
    /// 返回空集合表示无需清理（没有已失效的旧 part），上层仍应按 `mainUsable/subUsable` 判断缺失。
    @discardableResult
    func invalidateChangedParts(metaId: Int, period: KlinePeriod,
                                currentParts: IndicatorConfigParts) -> IndicatorChangedParts {
        let key = CacheKey(metaId: metaId, period: period)
        let target: Entry?
        if let draftMetaID {
            target = metaId == draftMetaID ? draftEntries[key] : nil
        } else {
            target = entries[key]
        }
        guard let e = target else { return IndicatorChangedParts() }
        var changed = IndicatorChangedParts()
        if e.mainReady && e.mainFingerprint != currentParts.main {
            e.mainCurves = []
            e.mainCache = MainIndicatorCache()
            e.mainFingerprint = ""
            e.mainReady = false
            changed.main = true
        }
        for i in 0..<3 {
            let cur = i < currentParts.subs.count ? currentParts.subs[i] : ""
            if i >= e.subFingerprints.count {
                e.subFingerprints.append("")
                e.subReady.append(false)
            }
            if e.subReady[i] && e.subFingerprints[i] != cur {
                e.subCurves[i] = nil
                e.subFingerprints[i] = ""
                e.subReady[i] = false
                changed.subs.insert(i)
            }
        }
        if !changed.isEmpty {
            e.prefetchDone = false
            e.bgCoverageEnd = 0
            e.coverageStart = 0
            e.coverageEnd = -1
        }
        return changed
    }

    private func touch(_ metaId: Int) {
        metaOrder.removeAll { $0 == metaId }
        metaOrder.append(metaId)
        // 淘汰超出上限的最久未使用标的
        while metaOrder.count > maxMetaCount {
            let oldest = metaOrder.removeFirst()
            entries = entries.filter { $0.key.metaId != oldest }
        }
    }

    /// 清空全部缓存（数据源切换 / 底层行情数据整体更新时调用，防止旧配置曲线残留）
    /// 同时清掉沙盒磁盘缓存（缓存由 CNB 下发，主库变化后旧缓存失效，下次按需重新获取）。
    func clearAll() {
        clearMemoryOnly()
        IndicatorDiskCache.shared.clearAll()
    }

    /// 仅清内存 LRU（保留沙盒磁盘指标缓存）：数据截止日期变化时调用——
    /// 磁盘缓存是按全量主库数据生成的（CNB 下发），不应因视图截断（cutoff）而被删除；
    /// 截断后曲线长度与 bars 不匹配的条目在图表加载时自动跳过重算，切回最新仍可复用磁盘缓存。
    func clearMemoryOnly() {
        entries.removeAll()
        metaOrder.removeAll()
        draftEntries.removeAll()
        draftMetaID = nil
    }

    /// 外部替换磁盘缓存（CNB 下载）后：清内存 LRU（不删磁盘）并让 IndicatorDiskCache 重新加载。
    @discardableResult
    func reloadFromDiskAfterExternalReplace() -> Bool {
        entries.removeAll()
        metaOrder.removeAll()
        draftEntries.removeAll()
        draftMetaID = nil
        return IndicatorDiskCache.shared.reloadAfterExternalReplace()
    }
}
