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
        /// 计算该缓存时所用的指标配置指纹：配置（主/副图指标与参数）变了，缓存视为无效需重算
        var configFingerprint = ""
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
        let t0 = CFAbsoluteTimeGetCurrent()
        let e: Entry
        if let existing = entries[key] {
            e = existing
            switchProbe("cache.entry src=mem meta=\(metaId) p=\(period.rawValue) \(probeMs(t0))ms \(probeThread())")
        } else if let diskEntry = IndicatorDiskCache.shared.loadEntry(
            metaId: metaId, period: period,
            currentFingerprint: KlineChartView.currentConfigFingerprint(period: period)) {
            entries[key] = diskEntry
            e = diskEntry
            switchProbe("cache.entry src=disk meta=\(metaId) p=\(period.rawValue) main=\(diskEntry.mainCurves.count) subLines=\(diskEntry.subCurves.values.reduce(0) { $0 + $1.count }) bgEnd=\(diskEntry.bgCoverageEnd) fp=\(diskEntry.configFingerprint.prefix(16)) \(probeMs(t0))ms \(probeThread())")
        } else {
            e = Entry()
            entries[key] = e
            switchProbe("cache.entry src=empty meta=\(metaId) p=\(period.rawValue) curFp=\(KlineChartView.currentConfigFingerprint(period: period).prefix(16)) \(probeMs(t0))ms \(probeThread())")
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
            let fp = KlineChartView.currentConfigFingerprint(period: p)
            let src: Entry?
            if let existing = entries[key] {
                src = existing
            } else if let disk = IndicatorDiskCache.shared.loadEntry(metaId: metaId, period: p,
                                                                     currentFingerprint: fp) {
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

    /// 指标配置变化时，使该 (标的, 周期) 缓存失效：
    /// 若缓存所用指纹与当前配置不一致（旧配置残留），清掉「完成标记 / 覆盖末端 / 曲线」，
    /// 防止旧配置的完成状态被误当成当前配置的完成状态（否则切换周期后进度条卡死、指标不更新）。
    /// 返回 true 表示确实发生了失效重置（调用方应同步把自身预计算进度归零，避免写回把覆盖末端顶回去）
    @discardableResult
    func invalidateIfConfigChanged(metaId: Int, period: KlinePeriod, currentFingerprint: String) -> Bool {
        let key = CacheKey(metaId: metaId, period: period)
        let target: Entry?
        if let draftMetaID {
            target = metaId == draftMetaID ? draftEntries[key] : nil
        } else {
            target = entries[key]
        }
        guard let e = target else { return false }
        guard e.configFingerprint != currentFingerprint else { return false }
        // 新建空条目（尚无任何旧配置缓存）：只记录当前配置指纹，不算「配置变化」。
        // 若返回 true，调用方会立即启动后台全量预取（Python 全历史），抢占同帧的前台预热波次，
        // 导致切卡后新标的几秒内只有 K 线、指标迟迟不显示（预热结果迟到还会被全量完成后的保护忽略）
        if e.configFingerprint.isEmpty {
            e.configFingerprint = currentFingerprint
            return false
        }
        e.prefetchDone = false
        e.bgCoverageEnd = 0
        e.mainCurves = []
        e.mainCache = MainIndicatorCache()
        e.subCurves = [:]
        e.configFingerprint = currentFingerprint
        return true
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
