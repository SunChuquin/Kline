//
//  MarketRowCache.swift
//  Kline
//
//  字段行缓存与后台预取器：行情/自选/首页展示惰性拉取每只标的最近 N 根年线并转成 MarketRow（@MainActor 单例）。从 MarketFieldKit.swift 拆分。
//

import Foundation
import SwiftUI
import Combine

// MARK: - 启动预热档位

/// 启动预热范围档位（个人中心 → 数据与同步 → 行情缓存）。
/// 与总开关 `prewarmOnLaunch` 配合：开关关闭时档位不生效；开启后按档位对应范围在启动时后台预热。
enum MarketPrewarmLevel: String, CaseIterable, Identifiable {
    /// 仅自选：自选全部分组（「全部」虚拟分组去重并集）
    case favoritesOnly
    /// 自选全部分组 + 首页指数条 4 只指数
    case favoritesWithIndices
    /// 沪深主板全量
    case mainBoard
    /// ETF指数：沪深京指数 + 扩展行情指数
    case etfIndex
    /// 全市场：沪深主板 + 沪深京指数 + 扩展行情指数
    case all

    var id: String { rawValue }

    var title: String {
        switch self {
        case .favoritesOnly:        return "仅自选"
        case .favoritesWithIndices: return "自选 + 首页指数"
        case .mainBoard:            return "沪深主板"
        case .etfIndex:             return "ETF指数"
        case .all:                  return "全市场"
        }
    }
}

// MARK: - 缓存 + 后台预取器

/// 字段行缓存：负责从 DatabaseManager 异步拉每只标的最近 N 根年线并转成 MarketRow
@MainActor
final class MarketRowCache: ObservableObject {
    static let shared = MarketRowCache()
    private let db: DatabaseManager = DatabaseManager.shared

    /// 行情/自选/首页展示使用年线表；公式、条件单、模拟交易仍使用周线表。
    private let displayPeriodTable = KlinePeriod.yearly.folderName
    private let tradingPeriodTable = KlinePeriod.weekly.folderName

    /// 每只标的一次取全量年线（年线每只最多约 37 根；取全量供 latest / cutoff 两套口径在内存切窗共用，
    /// 切换数据截止开关时无需重新读库）。每套口径窗口只需最后 2 根（MarketRow.lookbackWindow）。
    private let fullYearlyLimit = 64
    /// 首页迷你走势等按需场景的历史长度
    private let sparklineLookback = 80
    /// 条件单快照字段（含 MA）按需取数长度
    private let conditionSnapshotLookback = 80

    /// key: metaID
    private(set) var rows: [Int: MarketRow] = [:]

    /// 行数据变化通知（同一轮主线程内的多次回写合并为一次）
    private let rowsDidChangeSubject = PassthroughSubject<Void, Never>()
    var rowsDidChange: AnyPublisher<Void, Never> { rowsDidChangeSubject.eraseToAnyPublisher() }
    private var notifyScheduled = false

    /// 合并通知：避免逐只标的一只一次 objectWillChange 触发整表重算
    private func notifyRowsChanged() {
        guard !notifyScheduled else { return }
        notifyScheduled = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.notifyScheduled = false
            self.objectWillChange.send()
            self.rowsDidChangeSubject.send()
        }
    }

    /// 正在预取中的 metaID 集合（防止同一标的多连查询）
    private var inFlight: Set<Int> = []

    /// 阶段 C：等待 Python 引擎计算快照的标的 bars（key: 口径槽位 → metaID → bars；两套口径分开排队）
    private var pythonSnapshotPending: [MarketRowCutoffSlot: [Int: [KlineItem]]] = [:]
    /// 阶段 C：Python 快照计算防抖定时器
    private var pythonSnapshotTimer: Timer?
    /// 已缓存的 cutoff 口径参考日期（nil = 未缓存：启动默认只缓存 latest，开启历史日期时才按需加载并缓存）
    private var cutoffCacheReference: Int?
    /// cutoff 口径快照代次：修改截止日期时自增；旧代次的在途回调结果直接丢弃（避免旧日期数值覆盖新日期）
    private var cutoffSnapshotEpoch = 0
    /// 数据截止日期变化已由 reloadForCutoffChange 处理 → 跳过紧随其后的 dataVersion 全量重取
    private var skipNextDataVersionPrefetch = false

    /// 交易/条件单专用周线快照（与行情表格的年线 pythonValues 隔离）。
    private var tradingValues: [Int: [MarketField: Double?]] = [:]
    private var tradingQuoteLoaded: Set<Int> = []
    private var tradingQuoteInFlight: Set<Int> = []
    private var tradingCancellables = Set<AnyCancellable>()

    // MARK: - 按需长历史（不进入行缓存 recentBars）
    /// 首页迷你走势已加载的 metaID（按需，只服务首页少数卡片）
    private var sparklineLoaded: Set<Int> = []
    private var sparklineInFlight: Set<Int> = []
    /// 公式求值用 80 根周线缓存（仅用户点击刷新选股/跑选股时填充）
    private var formulaHistory: [Int: [KlineItem]] = [:]
    private var formulaHistoryInFlight: Set<Int> = []
    /// 阶段 C：防抖间隔（收集多个标的后一次性批量计算）
    private let pythonSnapshotDebounce: TimeInterval = 0.2
    /// 单批上限（按单口径计数）：待算标的达到此数即**立即结算**。
    /// §11.41：字段计算已只有引擎一个来源，而长预取会让 0.2s 防抖被每只重置 → 结算被饿死、
    /// 数值列一路空到整批结束。达到上限即结算可让可见行先出值。
    private let pythonSnapshotMaxBatch = 50

    /// 单次引擎**读**调用带的标的数（§11.42：`db_query_batch` 按批摊薄传输开销）。
    /// 50 只 × 80 根 ≈ 2.8 万数值 ≈ 300KB JSON，单次往返 ~15-20ms。
    private let engineBatchSize = 50

    /// 后台计算队列（公式条件分组 / 批量字段值也用这）
    let computeQueue = DispatchQueue(label: "com.sunck.kline.market.compute",
                                     qos: .utility,
                                     attributes: .concurrent)

    /// 每轮预取完成后是否已做过一次"补试空行"。避免陷入无限重试
    private var didEmergencyRetry = false

    // MARK: - App 启动预热（行情数值改为启动时即加载）

    /// 最近一次已执行的启动预热档位（幂等：同档位重复触发跳过；切档 / 开关重开按新档位补跑）
    private var prewarmedLevel: MarketPrewarmLevel?
    /// 观察数据库就绪信号
    private var isLoadedCancellable: AnyCancellable?
    /// 观察增量库数据版本信号（热刷新）
    private var dataVersionCancellable: AnyCancellable?
    /// 观察「启动预热全市场行情」开关与档位：运行中打开 / 切档时立即补跑预热
    private var prewarmConfigCancellable: AnyCancellable?

    // MARK: - 启动预热配置（个人中心 → 数据与同步，持久化，默认关闭）

    /// 是否在 App 启动时后台预热行情行（默认关闭：进入行情/自选等页面再按需加载）
    @Published var prewarmOnLaunch: Bool = false {
        didSet { UserDefaults.standard.set(prewarmOnLaunch, forKey: Self.prewarmOnLaunchKey) }
    }
    /// UserDefaults 键：启动预热全市场行情开关
    static let prewarmOnLaunchKey = "kline.market.prewarmOnLaunch"
    /// 启动预热范围档位（开关开启时生效；默认全市场，与旧版「开启即全市场」行为一致）
    @Published var prewarmLevel: MarketPrewarmLevel = .all {
        didSet { UserDefaults.standard.set(prewarmLevel.rawValue, forKey: Self.prewarmLevelKey) }
    }
    /// UserDefaults 键：启动预热范围档位
    static let prewarmLevelKey = "kline.market.prewarmLevel"

    /// 行情页顶部三个分类对应的 meta.type 取值（全市场档口径）
    private static let marketTypes: Set<String> = ["沪深主板", "沪深京指数", "扩展行情指数"]
    /// 各档位 meta.type 口径（与行情页分类 / 首页聚合一致）
    private static let mainBoardType = "沪深主板"
    private static let etfIndexTypes: Set<String> = ["沪深京指数", "扩展行情指数"]
    /// 首页指数条优先口径（与 HomePageModel 一致：沪深京优先，无则扩展行情兜底）
    private static let homeIndexPrimaryType = "沪深京指数"
    private static let homeIndexFallbackType = "扩展行情指数"

    private init() {
        // 读取持久化配置（未设置过 → 开关默认关闭、档位默认全市场；init 内赋值不触发 didSet）
        prewarmOnLaunch = UserDefaults.standard.bool(forKey: Self.prewarmOnLaunchKey)
        if let raw = UserDefaults.standard.string(forKey: Self.prewarmLevelKey),
           let saved = MarketPrewarmLevel(rawValue: raw) {
            prewarmLevel = saved
        }
        // 数据库就绪后预热行情数值，无需等行情页首次打开（受 prewarmOnLaunch 开关门控）
        isLoadedCancellable = db.$isLoaded
            .filter { $0 }
            .first()
            .sink { [weak self] _ in
                self?.prewarmMarketData(isLoaded: true)
                Task { @MainActor [weak self] in
                    await self?.refreshTradingQuotes(for: SimStore.shared.positions(accountID: nil).map(\.metaID), force: true)
                }
            }
        // 若先于本对象创建时数据库已就绪，立即补一次
        if db.isLoaded {
            prewarmMarketData(isLoaded: true)
            Task { @MainActor [weak self] in
                await self?.refreshTradingQuotes(for: SimStore.shared.positions(accountID: nil).map(\.metaID), force: true)
            }
        }
        // 持仓集合变化后，按需补取交易口径（周线）快照；数量通常只覆盖实际持仓。
        SimStore.shared.$positions
            .map { $0.map(\.metaID) }
            .removeDuplicates()
            .sink { [weak self] metaIDs in
                Task { @MainActor [weak self] in
                    await self?.refreshTradingQuotes(for: metaIDs)
                }
            }
            .store(in: &tradingCancellables)
        // 增量库内容变化（dataVersion 仅在内容确实变化时自增）→ 只重取受影响的行
        dataVersionCancellable = db.$dataVersion
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.handleDataVersionChange() }
        // 个人中心打开开关 / 切换档位：立即按当前档位补跑预热
        // （同档位由 prewarmedLevel 幂等跳过，已缓存行由 prefetchPrioritized 自动跳过；降档不清已有缓存）
        prewarmConfigCancellable = Publishers.CombineLatest($prewarmOnLaunch, $prewarmLevel)
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] enabled, _ in
                guard enabled else { return }
                self?.prewarmMarketData()
            }
    }

    /// 当前截止参考日期（开启 = cutoffDate；关闭 = lastDate：关闭时也按它预缓存 cutoff 口径）
    private var cutoffReference: Int { DataCutoffStore.shared.cutoffReferenceDate }
    /// 当前展示口径（截止开关开 → cutoff；关 → latest）
    private var activeSlot: MarketRowCutoffSlot {
        DataCutoffStore.shared.cutoffDate == nil ? .latest : .cutoff
    }

    /// 对外入口：App 启动 / 数据库就绪时调用，幂等（只在首次真正预取）。
    /// - Parameter isLoaded: 数据库就绪标志。调用方（如 onReceive）已确认就绪时传入 true，
    ///   避免预热内部再依赖读 `db.isLoaded`（已验证 @Published 值与属性读取存在时序差异）。
    func prewarmMarketData(isLoaded: Bool? = nil) {
        prewarmMarketBars(isLoaded: isLoaded)
    }

    /// App 启动预热：按个人中心「启动预热全市场行情」开关（`prewarmOnLaunch`，默认关闭）
    /// 与档位（`prewarmLevel`）预热对应范围的行情 bars；自选 / 首页指数优先，其余随后。
    /// 同档位幂等（`prewarmedLevel`）：关闭时跳过且不记录，之后手动打开开关仍可触发；
    /// 切换档位时按新档位补跑（已缓存行自动跳过，降档不清已有缓存）。
    private func prewarmMarketBars(isLoaded: Bool? = nil) {
        // 链路 1 调试开关关闭：不做启动全市场预热（重启后生效）
        guard DebugPerfSwitches.chain1PrefetchEnabled else { return }
        let loaded = isLoaded ?? db.isLoaded
        guard loaded else { return }
        guard prewarmOnLaunch else {
            DebugLogger.shared.log("[Cache] prewarmMarketBars 跳过：个人中心「启动预热全市场行情」未开启（默认关闭）")
            return
        }
        let level = prewarmLevel
        guard prewarmedLevel != level else { return }
        let all = db.metaList
        guard !all.isEmpty else {
            // 数据库就绪但暂时没拉到标的（极早时机），交回下轮观察重试不影响
            return
        }
        let pair = prewarmTargets(for: level, allMeta: all)
        prewarmedLevel = level
        // 关键：必须先为每只标的注册行壳，否则 prefetchPrioritized 回写时
        // `rows[m.id]?.setBars(arr)` 因 rows[id] 为 nil（可选链）被静默丢弃。
        for m in pair.high { _ = row(for: m, prefetch: false) }
        for m in pair.low { _ = row(for: m, prefetch: false) }
        DebugLogger.shared.log("[Cache] prewarmMarketBars level=\(level.rawValue): total=\(pair.high.count + pair.low.count) high=\(pair.high.count) low=\(pair.low.count)")
        prefetchPrioritized(high: pair.high, low: pair.low)
    }

    // MARK: - 启动预热范围（档位 → 标的集合）

    /// 首页指数条默认 4 只指数（口径与 HomePageModel 一致：沪深京指数优先，库内没有时回退扩展行情指数）
    nonisolated static func homeIndexMetas(from allMeta: [MetaItem]) -> [MetaItem] {
        let primary = allMeta.filter { $0.type == homeIndexPrimaryType }
        let pool = primary.isEmpty ? allMeta.filter { $0.type == homeIndexFallbackType } : primary
        return Array(pool.prefix(4))
    }

    /// 某档位对应的预热标的集合（按 meta 顺序、id 去重；UI 档位说明与预热共用同一口径）
    static func prewarmMetas(for level: MarketPrewarmLevel, allMeta: [MetaItem]) -> [MetaItem] {
        let favorites = FavoritesStore.shared.resolveMetaItems(groupID: FavoritesStore.allGroupID,
                                                               allMeta: allMeta)
        switch level {
        case .favoritesOnly:
            return favorites
        case .favoritesWithIndices:
            var seen = Set<Int>()
            var out: [MetaItem] = []
            for m in homeIndexMetas(from: allMeta) + favorites {
                if seen.insert(m.id).inserted { out.append(m) }
            }
            return out
        case .mainBoard:
            return allMeta.filter { $0.type == mainBoardType }
        case .etfIndex:
            return allMeta.filter { etfIndexTypes.contains($0.type) }
        case .all:
            return allMeta.filter { marketTypes.contains($0.type) }
        }
    }

    /// 档位标的按优先级拆分：自选 / 首页指数优先（high）先跑，其余（low）随后。
    private func prewarmTargets(for level: MarketPrewarmLevel, allMeta: [MetaItem])
        -> (high: [MetaItem], low: [MetaItem]) {
        let targets = Self.prewarmMetas(for: level, allMeta: allMeta)
        switch level {
        case .favoritesOnly:
            // 全是自选：统一高优先级（无其他标的竞争）
            return (targets, [])
        case .favoritesWithIndices:
            // 首页指数条先出数，其余自选随后
            let indexIDs = Set(Self.homeIndexMetas(from: allMeta).map(\.id))
            return (targets.filter { indexIDs.contains($0.id) },
                    targets.filter { !indexIDs.contains($0.id) })
        case .mainBoard, .etfIndex, .all:
            // 自选高优先（沿用原全市场预热「自选先跑」口径），其余低优先
            var high: [MetaItem] = []
            var low: [MetaItem] = []
            for m in targets {
                if FavoritesStore.shared.isFavorited(m.id) {
                    high.append(m)
                } else {
                    low.append(m)
                }
            }
            return (high, low)
        }
    }

    // MARK: - 入口：取一行（若缓存已有直接给；否则后台预取）

    /// 获取某 metaID 的行对象。
    /// - prefetch: true → bars 为空时立即触发后台预取；false → 仅注册空壳（用于"已在外部安排好预取顺序"的场景）。
    func row(for meta: MetaItem, prefetch: Bool = true) -> MarketRow {
        if let r = rows[meta.id] {
            // 仅对尚未取过 bars 的行触发预取；已缓存（含空数据已结算）不重复读库
            if prefetch, !r.barsSettled, db.isLoaded {
                self.prefetch(metas: [meta])
            }
            return r
        }
        let r = MarketRow(meta: meta)
        rows[meta.id] = r
        notifyRowsChanged()
        if prefetch, db.isLoaded { self.prefetch(metas: [meta]) }
        return r
    }

    /// 批量行（用于行情/自选列表批量预取，避免逐只异步）
    /// - prefetch: true → 未就绪的会主动触发后台 prefetch；false → 仅注册空壳（调用方自行安排预取顺序）。
    func rows(for metas: [MetaItem], prefetch: Bool = true) -> [MarketRow] {
        guard !metas.isEmpty else { return [] }
        var result: [MarketRow] = []
        var needFetch: [MetaItem] = []
        var added = false
        for m in metas {
            if let r = rows[m.id] {
                result.append(r)
                if prefetch, !r.barsSettled { needFetch.append(m) }
            } else {
                let r = MarketRow(meta: m)
                rows[m.id] = r
                added = true
                result.append(r)
                if prefetch { needFetch.append(m) }
            }
        }
        if added { notifyRowsChanged() }
        if prefetch, db.isLoaded, !needFetch.isEmpty { self.prefetch(metas: needFetch) }
        return result
    }

    /// 主库 meta.name 更新后：只刷新内存中受影响行的名称文本（不清 bars、不重取网络行情）。
    /// 更新后发合并通知，让 SwiftUI 重绘名称列。
    func applyMetaNameUpdates(_ names: [Int: String]) {
        guard !names.isEmpty else { return }
        var byId: [Int: MetaItem] = [:]
        byId.reserveCapacity(db.metaList.count)
        for m in db.metaList { byId[m.id] = m }
        var touched = 0
        for (id, name) in names {
            guard let row = rows[id], let meta = byId[id], meta.name == name, row.meta.name != name else { continue }
            row.updateMeta(meta)
            touched += 1
        }
        if touched > 0 {
            notifyRowsChanged()
            DebugLogger.shared.log("[Cache] meta.name 更新 → 行缓存刷新 \(touched) 只")
        }
    }

    /// 主库整库替换后：清空所有按 metaID 缓存的派生数据（meta.id 可能重排，旧 id 缓存必须丢弃），
    /// 并重新建立新 metaList 的行缓存（若开启启动预热则立即重取）。
    func resetAfterMainDBReplace() {
        rows.removeAll()
        inFlight.removeAll()
        pythonSnapshotPending.removeAll()
        pythonSnapshotTimer?.invalidate()
        pythonSnapshotTimer = nil
        tradingValues.removeAll()
        tradingQuoteLoaded.removeAll()
        tradingQuoteInFlight.removeAll()
        sparklineLoaded.removeAll()
        sparklineInFlight.removeAll()
        formulaHistory.removeAll()
        formulaHistoryInFlight.removeAll()
        didEmergencyRetry = false
        prewarmedLevel = nil
        cutoffCacheReference = nil
        skipNextDataVersionPrefetch = false
        if prewarmOnLaunch {
            prewarmMarketBars(isLoaded: true)
        }
        notifyRowsChanged()
        DebugLogger.shared.log("[Cache] 主库整库替换 → 已清空按 metaID 的行缓存（新 meta \(db.metaList.count) 只）")
    }

    /// 数据截止日期变化（开启历史日期 / 关闭恢复最新 / 修改日期）：
    /// - 关闭（最新）：只切换展示口径为 latest（已缓存，瞬时）；
    /// - 开启历史日期且该日期已缓存（同一会话内再次开启）：只切换展示口径为 cutoff（瞬时）；
    /// - 首次开启 / 修改日期：按需加载 cutoff 口径（后台读截止年周线聚合 partial 年线 + 重算 cutoff 快照并缓存），
    ///   latest 口径不受影响；启动时不再预缓存 cutoff 口径，避免启动进度条太久；
    /// - 尚未取到全量年线的行：按正常预取补齐。
    /// 同时清空按截止日期截断的派生缓存（迷你走势 / 公式历史 / 交易周线快照，保持原口径按需重取）。
    func reloadForCutoffChange() {
        guard db.isLoaded else { notifyRowsChanged(); return }
        // 紧随其后的 dataVersion 递增（DatabaseManager.notifyDataCutoffChanged）不再触发全量重取
        skipNextDataVersionPrefetch = true
        let newActive = activeSlot
        let cutoffDate = DataCutoffStore.shared.cutoffDate
        let newRef = cutoffReference
        // 仅开启历史日期且该日期尚未缓存（或日期变化）时才加载 cutoff 口径
        let needCutoffReload = cutoffDate != nil && cutoffCacheReference != newRef

        if needCutoffReload {
            cutoffCacheReference = newRef
            // cutoff 口径窗口将变 → 作废其 pending 与在途快照回调（旧日期结果不再写入）
            pythonSnapshotPending[.cutoff] = [:]
            if pythonSnapshotPending.values.allSatisfy({ $0.isEmpty }) {
                pythonSnapshotTimer?.invalidate()
                pythonSnapshotTimer = nil
            }
            cutoffSnapshotEpoch += 1
        }
        tradingValues.removeAll()
        tradingQuoteLoaded.removeAll()
        tradingQuoteInFlight.removeAll()
        sparklineLoaded.removeAll()
        sparklineInFlight.removeAll()
        formulaHistory.removeAll()
        formulaHistoryInFlight.removeAll()
        didEmergencyRetry = false
        prewarmedLevel = nil

        var needPrefetch: [MetaItem] = []
        for row in rows.values {
            row.setActiveSlot(newActive)
            if !row.barsSettled {
                needPrefetch.append(row.meta)
                continue
            }
            if needCutoffReload {
                // 首次开启 / 修改日期：作废 cutoff 口径旧值（当前展示 cutoff 时显示 "-"），等新 partial 年线回写后重算
                row.invalidateCutoffSlot()
            }
        }
        if !needPrefetch.isEmpty { prefetch(metas: needPrefetch) }
        if needCutoffReload { reloadCutoffYearBars(ref: newRef) }
        notifyRowsChanged()
        DebugLogger.shared.log("[Cache] 截止日期变化 → 切换口径=\(newActive == .latest ? "latest" : "cutoff")"
                               + " ref=\(newRef) cutoffReload=\(needCutoffReload)")
        let tradingIDs = Array(Set(
            SimStore.shared.positions(accountID: nil).map(\.metaID)
            + SimStore.shared.condOrders(accountID: nil).map(\.metaID)
        ))
        if !tradingIDs.isEmpty {
            Task { @MainActor [weak self] in
                await self?.refreshTradingQuotes(for: tradingIDs, force: true)
            }
        }
    }

    /// 修改数据截止日期后：后台按新日期批量重读「截止年周线」并聚合 partial 年线，
    /// 回主线程重切 cutoff 口径窗口并重算 cutoff 口径快照（latest 口径不受影响，不重读年线）
    private func reloadCutoffYearBars(ref: Int) {
        let metas = rows.values.filter { $0.barsSettled }.map { $0.meta }
        guard !metas.isEmpty else { return }
        let batchSize = engineBatchSize
        let limit = fullYearlyLimit
        let dbm = db
        let weeklyTable = KlinePeriod.weekly.folderName
        computeQueue.async { [weak self] in
            let yearStart = (ref / 10000) * 10000 + 101
            var start = 0
            while start < metas.count {
                let end = min(start + batchSize, metas.count)
                let chunk = Array(metas[start..<end])
                let requests = chunk.map { (metaID: $0.id, limit: limit) }
                let weekly = dbm.fetchPeriodLimitedViaEngineBatch(table: weeklyTable, requests: requests,
                                                                   applyCutoff: true, cutoffOverride: ref)
                var entries: [(metaID: Int, cutoffYearBar: KlineItem?)] = []
                entries.reserveCapacity(chunk.count)
                for m in chunk {
                    let w = Array((weekly[m.id] ?? []).reversed()).filter { $0.date >= yearStart && $0.date <= ref }
                    entries.append((m.id, aggregatePartialYearBar(from: w)))
                }
                Task { @MainActor in
                    MarketRowCache.shared.applyCutoffYearBars(entries, ref: ref)
                }
                start = end
            }
        }
    }

    /// 回写新截止日的 partial 年线：重切 cutoff 窗口并重算 cutoff 快照（期间又改日期 → 丢弃过期结果）
    private func applyCutoffYearBars(_ entries: [(metaID: Int, cutoffYearBar: KlineItem?)], ref: Int) {
        guard ref == cutoffReference else { return }
        for e in entries {
            guard let row = rows[e.metaID], row.barsSettled else { continue }
            let needsSnapshot = row.resliceCutoff(cutoff: ref, cutoffYearBar: e.cutoffYearBar)
            if needsSnapshot, let window = row.barsWindow(for: .cutoff) {
                enqueuePythonSnapshot(metaID: row.metaID, bars: window, slot: .cutoff)
            }
        }
        notifyRowsChanged()
    }

    /// 整体刷新：清空缓存并为给定列表重建空壳后重新预取（仅用户主动下拉刷新/DB 重建后调用）
    func refresh(metas: [MetaItem]) {
        rows.removeAll()
        for m in metas { rows[m.id] = MarketRow(meta: m) }
        didEmergencyRetry = false
        guard db.isLoaded, !metas.isEmpty else {
            notifyRowsChanged()
            return
        }
        prefetch(metas: metas)
        notifyRowsChanged()
    }

    // MARK: - ObservedObject 级别取值（SwiftUI 才会在 objectWillChange 后真正重算）

    /// 某标的已加载的迷你走势收盘价序列（未加载时为空数组；配合 ensureSparklines 使用）
    func recentCloses(for metaID: Int) -> [Double] {
        rows[metaID]?.recentCloses ?? []
    }

    /// 用 metaID 取某字段的文本值。必须通过 ObservedObject（rowCache）访问，
    /// 否则引用类型 MarketRow 的值变化不会让 SwiftUI 重算 Text（一直显示 "-"）。
    func textFor(_ metaID: Int, _ field: MarketField) -> String {
        guard let row = rows[metaID] else { return "—" }
        return row.text(field)
    }

    func numberFor(_ metaID: Int, _ field: MarketField) -> Double? {
        guard let row = rows[metaID] else { return nil }
        return row.number(field)
    }

    func colorFor(_ metaID: Int, _ field: MarketField) -> Color {
        guard let row = rows[metaID] else { return AppColors.textPrimary }
        return Color(row.tintColor(field))
    }

    /// 主动重试：对仍未就绪（空）的行补取一次。
    /// - force: true 立即补（无去重）；false 且本轮已补过则跳过，避免连环重试。
    func retryEmptyRows(force: Bool = false) {
        guard db.isLoaded else { return }
        // 补试范围：还没取到 bars 的行，或 bars 已取但引擎快照失败的行（仅供引擎就绪/显式补试触发）
        let pending = rows.values
            .filter { !$0.hasBars || ($0.snapshotSettled && !$0.snapshotSucceeded) }
            .map { $0.meta }
        guard !pending.isEmpty, force || !didEmergencyRetry else { return }
        didEmergencyRetry = true
        prefetch(metas: pending)
    }

    /// 数据版本变化（`DatabaseManager.dataVersion` 自增：主库整库替换 / 数据截止日期变化）
    /// → 全部已建行重新预取。
    /// - 不清空 bars 再重取，避免整屏闪白：后台取完直接 setBars 覆盖。
    private func handleDataVersionChange() {
        guard db.isLoaded else { return }
        if skipNextDataVersionPrefetch {
            skipNextDataVersionPrefetch = false
            DebugLogger.shared.log("[Cache] dataVersion 变化（数据截止日期）→ 已由双口径缓存切换处理，跳过全量重取")
            return
        }
        let affected = rows.values.map { $0.meta }
        // 基础数据变化 → 公式历史与迷你走势缓存失效（下次使用时按需重取）
        formulaHistory.removeAll()
        sparklineLoaded.removeAll()
        let tradingMetaIDs = SimStore.shared.positions(accountID: nil).map(\.metaID)
        DebugLogger.shared.log("[Cache] dataVersion 变化 → 重取行 n=\(affected.count)")
        if !affected.isEmpty { prefetch(metas: affected) }
        Task { @MainActor [weak self] in
            await self?.refreshTradingQuotes(for: tradingMetaIDs, force: true)
        }
    }

    // MARK: - 迷你走势按需加载（只取首页需要的少数标的）

    /// 为指定标的按需加载迷你走势收盘价（长历史只拉这些，不拉全市场）。
    /// 幂等：已加载/加载中的标的跳过；完成后写回行并通知一次刷新。
    func ensureSparklines(for metas: [MetaItem]) {
        var targets: [MetaItem] = []
        for m in metas where !sparklineLoaded.contains(m.id) && !sparklineInFlight.contains(m.id) {
            sparklineInFlight.insert(m.id)
            targets.append(m)
        }
        guard !targets.isEmpty else { return }
        let limit = sparklineLookback
        let dbm = db
        let table = displayPeriodTable
        let metaByID = Dictionary(uniqueKeysWithValues: targets.map { ($0.id, $0) })
        computeQueue.async { [weak self] in
            var closesByMeta: [Int: [Double]] = [:]
            var start = 0
            while start < targets.count {
                let end = min(start + 50, targets.count)
                let chunk = Array(targets[start..<end])
                let requests = chunk.map { (metaID: $0.id, limit: limit) }
                let barsByMeta = dbm.fetchPeriodLimitedViaEngineBatch(table: table, requests: requests)
                for m in chunk {
                    let bars = Array((barsByMeta[m.id] ?? []).reversed())
                    if !bars.isEmpty { closesByMeta[m.id] = bars.map(\.close) }
                }
                start = end
            }
            Task { @MainActor in
                guard let self else { return }
                for m in targets { self.sparklineInFlight.remove(m.id) }
                for (id, closes) in closesByMeta {
                    if self.rows[id] == nil, let meta = metaByID[id] {
                        _ = self.row(for: meta, prefetch: false)
                    }
                    self.sparklineLoaded.insert(id)
                    self.rows[id]?.setSparklineCloses(closes)
                }
                if !closesByMeta.isEmpty { self.notifyRowsChanged() }
            }
        }
    }

    // MARK: - 公式求值用历史周线（按需：用户点击刷新选股/跑选股时批量加载）

    /// 批量准备公式求值历史（最近 80 根，升序）。必须在用户手动触发刷新后才调用。
    /// 完成后在主线程回调；未取到数据的标的不会进入公式求值（命中判定为未命中）。
    func prepareFormulaHistory(metas: [MetaItem], limit: Int? = nil,
                               completion: @escaping () -> Void) {
        let lookback = limit ?? 80
        let need = metas.filter { formulaHistory[$0.id] == nil && !formulaHistoryInFlight.contains($0.id) }
        guard !need.isEmpty else { completion(); return }
        for m in need { formulaHistoryInFlight.insert(m.id) }
        let batchSize = engineBatchSize
        let dbm = db
        let table = tradingPeriodTable
        computeQueue.async { [weak self] in
            var results: [Int: [KlineItem]] = [:]
            var start = 0
            while start < need.count {
                let end = min(start + batchSize, need.count)
                let chunk = Array(need[start..<end])
                let requests = chunk.map { (metaID: $0.id, limit: lookback) }
                let map = dbm.fetchPeriodLimitedViaEngineBatch(table: table, requests: requests)
                for m in chunk {
                    let bars = Array((map[m.id] ?? []).reversed())
                    if !bars.isEmpty { results[m.id] = bars }
                }
                start = end
            }
            Task { @MainActor in
                guard let self else { return }
                for m in need { self.formulaHistoryInFlight.remove(m.id) }
                for (id, bars) in results { self.formulaHistory[id] = bars }
                completion()
            }
        }
    }

    // MARK: - 条件单检查用快照字段（按需取 80 根计算 MA 等）

    /// 条件单「立即检查」前按需准备交易口径扩展快照字段（含 MA5/10/20/60）。
    /// 只对本次涉及的标的取最近 80 根周线并调用引擎计算，结果写入交易专用缓存，不污染年线表格行。
    func prepareConditionSnapshots(for metaIDs: [Int]) async {
        let unique = Array(Set(metaIDs))
        guard !unique.isEmpty, db.isLoaded else { return }
        for id in unique { tradingQuoteInFlight.insert(id) }
        defer {
            for id in unique { tradingQuoteInFlight.remove(id) }
        }
        let dbm = db
        let table = tradingPeriodTable
        let batchSize = engineBatchSize
        let lookback = conditionSnapshotLookback
        let barsByMeta: [Int: [KlineItem]] = await withCheckedContinuation { cont in
            computeQueue.async {
                var out: [Int: [KlineItem]] = [:]
                var start = 0
                while start < unique.count {
                    let end = min(start + batchSize, unique.count)
                    let chunk = Array(unique[start..<end])
                    let requests = chunk.map { (metaID: $0, limit: lookback) }
                    let map = dbm.fetchPeriodLimitedViaEngineBatch(table: table, requests: requests)
                    for id in chunk {
                        let bars = Array((map[id] ?? []).reversed())
                        if !bars.isEmpty { out[id] = bars }
                    }
                    start = end
                }
                cont.resume(returning: out)
            }
        }
        guard !barsByMeta.isEmpty else { return }
        let fields = ["latestPrice", "prevClose", "high", "low", "changePct",
                      "ma5", "ma10", "ma20", "ma60"]
        let symbols: [[String: Any]] = barsByMeta.map { (metaID, bars) in
            let barsDict = bars.map { ["date": $0.date, "open": $0.open, "high": $0.high,
                                       "low": $0.low, "close": $0.close,
                                       "volume": $0.volume, "turnover": $0.turnover] }
            return ["metaID": metaID, "bars": barsDict]
        }
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            QuoteSnapshotBridge.snapshotBatch(symbols: symbols, fields: fields) { [weak self] r in
                guard let self else { cont.resume(); return }
                if case .success(let results) = r {
                    for (metaIDStr, fieldValues) in results {
                        guard let metaID = Int(metaIDStr) else { continue }
                        var values = self.tradingValues[metaID] ?? [:]
                        for (fieldName, value) in fieldValues {
                            guard let field = MarketField(rawValue: fieldName) else { continue }
                            values[field] = value as? Double
                        }
                        self.tradingValues[metaID] = values
                        self.tradingQuoteLoaded.insert(metaID)
                    }
                    self.notifyRowsChanged()
                }
                cont.resume()
            }
        }
    }

    // MARK: - 模拟交易/委托票周线快照（与年线展示行隔离）

    /// 读取交易口径字段（周线）；尚未按需加载时返回 nil。
    func tradingNumberFor(_ metaID: Int, _ field: MarketField) -> Double? {
        tradingValues[metaID]?[field] ?? nil
    }

    /// 交易口径字段文本；复用 MarketRow 的纯格式化，不读取年线 pythonValues。
    func tradingTextFor(_ metaID: Int, _ field: MarketField) -> String {
        guard let meta = db.metaList.first(where: { $0.id == metaID }) else { return "—" }
        return MarketRow.render(field, meta: meta, number: tradingNumberFor(metaID, field), bars: nil)
    }

    /// 交易口径涨跌色。
    func tradingColorFor(_ metaID: Int, _ field: MarketField) -> Color {
        guard field.isTintedByChange else { return AppColors.textPrimary }
        let pct = tradingNumberFor(metaID, .changePct) ?? 0
        if pct > 0 { return AppColors.marketUp }
        if pct < 0 { return AppColors.marketDown }
        return AppColors.textPrimary
    }

    /// 按需刷新模拟交易/委托票使用的最近 2 根周线快照。只服务实际持仓、委托票和条件单相关标的。
    func refreshTradingQuotes(for metaIDs: [Int], force: Bool = false) async {
        let unique = Array(Set(metaIDs)).filter { $0 > 0 }
        guard !unique.isEmpty, db.isLoaded else { return }
        let targets = unique.filter { id in
            if tradingQuoteInFlight.contains(id) { return false }
            return force || !tradingQuoteLoaded.contains(id)
        }
        guard !targets.isEmpty else { return }
        for id in targets { tradingQuoteInFlight.insert(id) }
        defer {
            for id in targets { tradingQuoteInFlight.remove(id) }
        }

        let dbm = db
        let table = tradingPeriodTable
        let barsByMeta: [Int: [KlineItem]] = await withCheckedContinuation { cont in
            computeQueue.async {
                let requests = targets.map { (metaID: $0, limit: 2) }
                let map = dbm.fetchPeriodLimitedViaEngineBatch(table: table, requests: requests)
                var out: [Int: [KlineItem]] = [:]
                for id in targets {
                    let bars = Array((map[id] ?? []).reversed())
                    if !bars.isEmpty { out[id] = bars }
                }
                cont.resume(returning: out)
            }
        }
        guard !barsByMeta.isEmpty else { return }

        let fields = ["latestPrice", "prevClose", "open", "high", "low", "volume", "turnover",
                      "change", "changePct", "amplitude"]
        let symbols: [[String: Any]] = barsByMeta.map { metaID, bars in
            let barsDict = bars.map { ["date": $0.date, "open": $0.open, "high": $0.high,
                                       "low": $0.low, "close": $0.close,
                                       "volume": $0.volume, "turnover": $0.turnover] }
            return ["metaID": metaID, "bars": barsDict]
        }
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            QuoteSnapshotBridge.snapshotBatch(symbols: symbols, fields: fields) { [weak self] result in
                guard let self else { cont.resume(); return }
                if case .success(let results) = result {
                    for (metaIDStr, fieldValues) in results {
                        guard let metaID = Int(metaIDStr) else { continue }
                        var values = self.tradingValues[metaID] ?? [:]
                        for (fieldName, value) in fieldValues {
                            guard let field = MarketField(rawValue: fieldName) else { continue }
                            values[field] = value as? Double
                        }
                        self.tradingValues[metaID] = values
                        self.tradingQuoteLoaded.insert(metaID)
                    }
                    self.notifyRowsChanged()
                }
                cont.resume()
            }
        }
    }

    // MARK: - 阶段 C：Python 引擎行情快照批量计算

    /// 将某口径的标的 bars 加入 Python 快照计算 pending 队列，启动 debounce 定时器。
    /// 达到 debounce 间隔或单口径批上限后，一次性批量调用 Python 引擎计算该口径的字段值。
    private func enqueuePythonSnapshot(metaID: Int, bars: [KlineItem], slot: MarketRowCutoffSlot) {
        // 链路 3 调试开关关闭：跳过 Python 快照计算（数值列显示 "-"，用于隔离其主线程 JSON 开销）
        guard DebugPerfSwitches.chain3SnapshotEnabled, !bars.isEmpty else {
            rows[metaID]?.markSnapshotSettled(success: false, for: slot)
            return
        }
        pythonSnapshotPending[slot, default: [:]][metaID] = bars
        pythonSnapshotTimer?.invalidate()
        // §11.41：长预取期间防抖会被每只重置（结算饿死）→ 单口径达到单批上限立即结算，
        // 保证用户可见的行先拿到引擎字段值（而不是空到整批预取结束）。
        let slotPendingCount = pythonSnapshotPending[slot]?.count ?? 0
        guard slotPendingCount < pythonSnapshotMaxBatch else {
            pythonSnapshotTimer = nil
            flushPythonSnapshot()
            return
        }
        pythonSnapshotTimer = Timer.scheduledTimer(withTimeInterval: pythonSnapshotDebounce, repeats: false) { [weak self] _ in
            // Timer 回调非隔离，显式切回主线程再执行快照批量计算
            guard let self else { return }
            Task { @MainActor in
                self.flushPythonSnapshot()
            }
        }
    }

    /// 为某行的两套口径（latest / cutoff）排入 Python 快照计算（空窗口直接标记结算）
    private func enqueueSnapshots(for row: MarketRow) {
        for slot in [MarketRowCutoffSlot.latest, .cutoff] {
            guard let window = row.barsWindow(for: slot) else { continue }
            if window.isEmpty {
                row.markSnapshotSettled(success: false, for: slot)
                continue
            }
            enqueuePythonSnapshot(metaID: row.metaID, bars: window, slot: slot)
        }
    }

    /// 执行 Python 快照批量计算：按「当前展示口径优先」依次对各口径 pending 调用 quote_snapshot_batch，
    /// 计算结果写入对应 MarketRow 口径槽位，并通知 UI 重绘。
    private func flushPythonSnapshot() {
        guard DebugPerfSwitches.chain3SnapshotEnabled else {
            pythonSnapshotTimer?.invalidate()
            pythonSnapshotTimer = nil
            for (slot, pending) in pythonSnapshotPending {
                for metaID in pending.keys {
                    rows[metaID]?.markSnapshotSettled(success: false, for: slot)
                }
            }
            pythonSnapshotPending.removeAll()
            notifyRowsChanged()
            return
        }
        let active = activeSlot
        let slotOrder: [MarketRowCutoffSlot] = active == .latest ? [.latest, .cutoff] : [.cutoff, .latest]
        var batches: [(slot: MarketRowCutoffSlot, batch: [Int: [KlineItem]])] = []
        for slot in slotOrder {
            guard let pending = pythonSnapshotPending[slot], !pending.isEmpty else { continue }
            batches.append((slot, pending))
            pythonSnapshotPending[slot] = [:]
        }
        guard !batches.isEmpty else { return }
        pythonSnapshotTimer = nil

        // 构建符合 quote_snapshot_batch 输入格式的 symbols 数组
        // 性能验证：自选/行情页已移除多年涨幅、均线、量比等长历史字段，
        // 仅保留基础字段（均只需最后一根 + 前一根 close），因此每只只传最近 2 根 bar：
        // 快照 payload 由「40 只 × 80 根 × 7 字段」降为「40 只 × 2 根 × 7 字段」（约 40 倍缩减）。
        let allFields: [String] = [
            "latestPrice", "prevClose", "open", "high", "low", "volume", "turnover",
            "change", "changePct", "amplitude",
        ]
        for entry in batches {
            let slot = entry.slot
            let batch = entry.batch
            let epoch = cutoffSnapshotEpoch
            let symbols: [[String: Any]] = batch.map { (metaID, bars) in
                let recentBars = Array(bars.suffix(2))
                let barsDict = recentBars.map { ["date": $0.date, "open": $0.open, "high": $0.high,
                                                 "low": $0.low, "close": $0.close,
                                                 "volume": $0.volume, "turnover": $0.turnover] }
                return ["metaID": metaID, "bars": barsDict]
            }
            QuoteSnapshotBridge.snapshotBatch(symbols: symbols, fields: allFields) { [weak self] r in
                guard let self else { return }
                // 修改截止日期后旧代次的 cutoff 快照结果作废（避免旧日期数值覆盖新日期）
                if slot == .cutoff, epoch != self.cutoffSnapshotEpoch { return }
                switch r {
                case .success(let results):
                    var succeeded = Set<Int>()
                    for (metaIDStr, fieldValues) in results {
                        guard let metaID = Int(metaIDStr),
                              let row = self.rows[metaID] else { continue }
                        succeeded.insert(metaID)
                        var values: [MarketField: Double?] = [:]
                        for (fieldName, value) in fieldValues {
                            guard let field = MarketField(rawValue: fieldName) else { continue }
                            values[field] = value as? Double
                        }
                        row.setSnapshotValues(values, for: slot)
                    }
                    for metaID in batch.keys {
                        self.rows[metaID]?.markSnapshotSettled(success: succeeded.contains(metaID), for: slot)
                    }
                    // §11.41：字段值全部来自引擎；此处对象变化即「引擎值已写入」→ 需 UI 重绘
                    self.notifyRowsChanged()
                    DebugLogger.shared.log("[Cache] Python 快照批量计算完成 n=\(results.count) slot=\(slot == .latest ? "latest" : "cutoff")")
                case .failure(let f):
                    DebugLogger.shared.log("[Cache] Python 快照批量计算失败：\(f)——呈显式空态（不做 Swift 兜底）")
                    // §11.41：清空引擎字段值 → 该批标的的数值列渲染 "-"（显式空态）；
                    // 不再回落到 Swift 现状计算（Swift 算法已随本批次删除）。
                    for metaID in batch.keys {
                        self.rows[metaID]?.clearSnapshotValues(for: slot)
                        self.rows[metaID]?.markSnapshotSettled(success: false, for: slot)
                    }
                    self.notifyRowsChanged()
                }
            }
        }
    }

    /// 清空所有 Python 快照 pending 和计算结果（引擎不可用时调用）。
    func clearPythonSnapshotCache() {
        pythonSnapshotTimer?.invalidate()
        pythonSnapshotTimer = nil
        pythonSnapshotPending.removeAll()
        for row in rows.values {
            row.clearAllSnapshotValues()
        }
        notifyRowsChanged()
    }

    // MARK: - 预取实现（每只标的查最近 lookback 根 DESC，翻转为 ASC 存入行）

    /// 整批预取入口：把传入列表当低优先级，串行 for 循环 + 逐只回写 + 单只刷新 UI。
    /// 置顶/自选标的请用 `prefetchPrioritized(high:low:)` 先放高优先级。
    private func prefetch(metas: [MetaItem]) {
        guard !metas.isEmpty else { return }
        // 链路 1 关闭：不发起任何主动/按需行预取（重启后生效）
        guard DebugPerfSwitches.chain1PrefetchEnabled else { return }
        // 链路 4 关闭：引擎就绪前不发首轮预取（避免失败后整批重取）；就绪后由 retryEmptyRows 补首次取数
        guard DebugPerfSwitches.chain4EngineWarmupEnabled || KlinePythonBridge.shared.isReady else { return }
        var targets: [MetaItem] = []
        for m in metas {
            guard !inFlight.contains(m.id) else { continue }
            inFlight.insert(m.id)
            targets.append(m)
        }
        guard !targets.isEmpty else { return }
        // §11.42：按批预取（drop 到后台队列；批内逐只回写）
        runPrefetchBatch(targets: targets, label: "low")
    }

    /// 整批预取入口（后台派发）：`prefetch` 与 dataVersion 热刷新共用。
    private func runPrefetchBatch(targets: [MetaItem], label: String) {
        guard !targets.isEmpty else { return }
        let limit = self.fullYearlyLimit
        let batchSize = self.engineBatchSize
        let dbm = db
        let table = displayPeriodTable
        let weeklyTable = KlinePeriod.weekly.folderName
        let ref = cutoffReference
        // 仅开启历史日期时才同时缓存 cutoff 口径；默认（最新）只取年线，避免启动进度条太久
        let needCutoff = DataCutoffStore.shared.cutoffDate != nil
        computeQueue.async { [weak self] in
            let read: ([(metaID: Int, limit: Int)]) -> [Int: (yearly: [KlineItem], cutoffYearBar: KlineItem?)] = { requests in
                // 年线全量（未截断）；开启历史日期时再读截止年周线（聚合 partial 年线）
                let yearly = dbm.fetchPeriodLimitedViaEngineBatch(table: table, requests: requests, applyCutoff: false)
                if !needCutoff {
                    var out: [Int: (yearly: [KlineItem], cutoffYearBar: KlineItem?)] = [:]
                    out.reserveCapacity(requests.count)
                    for r in requests { out[r.metaID] = (yearly[r.metaID] ?? [], nil) }
                    return out
                }
                let weekly = dbm.fetchPeriodLimitedViaEngineBatch(table: weeklyTable, requests: requests,
                                                                   applyCutoff: true, cutoffOverride: ref)
                let yearStart = (ref / 10000) * 10000 + 101
                var out: [Int: (yearly: [KlineItem], cutoffYearBar: KlineItem?)] = [:]
                out.reserveCapacity(requests.count)
                for r in requests {
                    let w = Array((weekly[r.metaID] ?? []).reversed()).filter { $0.date >= yearStart && $0.date <= ref }
                    out[r.metaID] = (yearly[r.metaID] ?? [], aggregatePartialYearBar(from: w))
                }
                return out
            }
            self?.runEngineBatches(targets: targets, label: label, limit: limit, ref: ref,
                                   prepareCutoff: needCutoff, batchSize: batchSize, verbose: false, read: read)
        }
    }

    /// 置顶/自选预取：高优先级先跑，低优先级随后。
    /// 已经取过 bars 的缓存行直接跳过，不再重复读库（排序 / 切页 / 重进页面只复用缓存）。
    func prefetchPrioritized(high: [MetaItem], low: [MetaItem]) {
        // 本方法本身在 MainActor：先在主线程做 inFlight 去重，切到后台后不能再碰 inFlight。
        guard !high.isEmpty || !low.isEmpty else { return }
        guard DebugPerfSwitches.chain1PrefetchEnabled else { return }
        guard DebugPerfSwitches.chain4EngineWarmupEnabled || KlinePythonBridge.shared.isReady else { return }
        var highTargets: [MetaItem] = []
        for m in high {
            if rows[m.id]?.barsSettled == true { continue }
            guard !inFlight.contains(m.id) else { continue }
            inFlight.insert(m.id)
            highTargets.append(m)
        }
        var lowTargets: [MetaItem] = []
        for m in low {
            if rows[m.id]?.barsSettled == true { continue }
            guard !inFlight.contains(m.id) else { continue }
            inFlight.insert(m.id)
            lowTargets.append(m)
        }
        DebugLogger.shared.log("[Cache] prefetchPrioritized scheduled: high=\(highTargets.count)(in: \(high.count)), low=\(lowTargets.count)(in: \(low.count))")
        guard !highTargets.isEmpty || !lowTargets.isEmpty else { return }

        let limit = self.fullYearlyLimit
        let batchSize = self.engineBatchSize
        let dbm = db
        let table = displayPeriodTable
        let weeklyTable = KlinePeriod.weekly.folderName
        let ref = cutoffReference
        // 仅开启历史日期时才同时缓存 cutoff 口径；默认（最新）只取年线，避免启动进度条太久
        let needCutoff = DataCutoffStore.shared.cutoffDate != nil
        computeQueue.async { [weak self] in
            // 引擎读闭包在本闭包内构造（MainActor 上下文）→ 由 nonisolated 的 runEngineBatches 调用
            let read: ([(metaID: Int, limit: Int)]) -> [Int: (yearly: [KlineItem], cutoffYearBar: KlineItem?)] = { requests in
                // 年线全量（未截断）；开启历史日期时再读截止年周线（聚合 partial 年线）
                let yearly = dbm.fetchPeriodLimitedViaEngineBatch(table: table, requests: requests, applyCutoff: false)
                if !needCutoff {
                    var out: [Int: (yearly: [KlineItem], cutoffYearBar: KlineItem?)] = [:]
                    out.reserveCapacity(requests.count)
                    for r in requests { out[r.metaID] = (yearly[r.metaID] ?? [], nil) }
                    return out
                }
                let weekly = dbm.fetchPeriodLimitedViaEngineBatch(table: weeklyTable, requests: requests,
                                                                   applyCutoff: true, cutoffOverride: ref)
                let yearStart = (ref / 10000) * 10000 + 101
                var out: [Int: (yearly: [KlineItem], cutoffYearBar: KlineItem?)] = [:]
                out.reserveCapacity(requests.count)
                for r in requests {
                    let w = Array((weekly[r.metaID] ?? []).reversed()).filter { $0.date >= yearStart && $0.date <= ref }
                    out[r.metaID] = (yearly[r.metaID] ?? [], aggregatePartialYearBar(from: w))
                }
                return out
            }
            DebugLogger.shared.log("[Cache] computeQueue: HIGH BATCH START n=\(highTargets.count)")
            // 高优先级：按批取 → 批内逐只立即回写刷新 UI
            self?.runEngineBatches(targets: highTargets, label: "high", limit: limit, ref: ref,
                                   prepareCutoff: needCutoff, batchSize: batchSize, verbose: true, read: read)
            DebugLogger.shared.log("[Cache] computeQueue: HIGH BATCH END; LOW BATCH n=\(lowTargets.count)")
            // 低优先级：接着同一后台线程跑（inFlight 已在主线程登记，无需回主线程）
            self?.runEngineBatches(targets: lowTargets, label: "low", limit: limit, ref: ref,
                                   prepareCutoff: needCutoff, batchSize: batchSize, verbose: false, read: read)
        }
    }

    /// 共用的"按批取 + 整批回主线程回写"实现（§11.42）。
    /// 每批一次引擎调用（`db_query_batch`，摊薄单只 ~12ms 的传输开销），
    /// 批内写完统一由 `notifyRowsChanged()` 合并成一次 UI 刷新通知。
    /// ⚠️ 必须由**后台队列**调用（内部是同步阻塞的引擎调用）→ 本方法 `nonisolated`；
    /// 引擎读以闭包（`read`）传入——闭包在 MainActor 调用点构造，故不产生隔离告警；
    /// UI 侧写入一律显式 `Task { @MainActor in }` 跳回主线程。
    private nonisolated func runEngineBatches(targets: [MetaItem], label: String, limit: Int, ref: Int,
                                              prepareCutoff: Bool, batchSize: Int, verbose: Bool,
                                              read: ([(metaID: Int, limit: Int)]) -> [Int: (yearly: [KlineItem], cutoffYearBar: KlineItem?)]) {
        guard !targets.isEmpty else { return }
        var start = 0
        while start < targets.count {
            let end = min(start + batchSize, targets.count)
            let chunk = Array(targets[start..<end])
            let requests = chunk.map { (metaID: $0.id, limit: limit) }
            let barsByMeta = read(requests)
            let entries = chunk.map { m -> (metaID: Int, bars: [KlineItem], cutoffYearBar: KlineItem?, ref: Int, prepareCutoff: Bool) in
                let got = barsByMeta[m.id]
                return (metaID: m.id, bars: Array((got?.yearly ?? []).reversed()),
                        cutoffYearBar: got?.cutoffYearBar, ref: ref, prepareCutoff: prepareCutoff)
            }
            Task { @MainActor in
                MarketRowCache.shared.applyPrefetchedBarsBatch(entries, label: label, verbose: verbose)
            }
            start = end
        }
    }

    /// 单只回写实现（不发 UI 通知，由调用方决定逐只发还是批末发）
    private func applyPrefetchedBarsItem(metaID: Int, bars: [KlineItem], cutoffYearBar: KlineItem?,
                                         ref: Int, prepareCutoff: Bool, label: String, verbose: Bool) {
        inFlight.remove(metaID)
        guard let row = rows[metaID] else { return }
        // 预取期间修改了截止日期（仅需要 cutoff 口径时）→ 丢弃按旧日期聚合的 partial 年线，按新日期重新取数
        if prepareCutoff, ref != cutoffReference {
            prefetch(metas: [row.meta])
            return
        }
        // 写入全量年线并派生 latest 口径（开启历史日期时同时派生 cutoff 口径）；两套快照重置
        row.setFullBars(bars, cutoffReference: cutoffReference, cutoffYearBar: cutoffYearBar,
                        prepareCutoff: prepareCutoff)
        row.setActiveSlot(activeSlot)
        if bars.isEmpty {
            DebugLogger.shared.log("[Cache] prefetch(\(label)) empty metaID=\(metaID)")
        } else if verbose, let last = bars.last {
            DebugLogger.shared.log("[Cache] prefetch(\(label)) OK metaID=\(metaID) bars=\(bars.count) lastClose=\(last.close)")
        }
        // 阶段 C：已准备口径分别排入 Python 快照计算（空窗口直接标记结算）
        enqueueSnapshots(for: row)
    }

    /// 整批回写：批内逐只写入后在主线程合并发一次 UI 刷新通知
    private func applyPrefetchedBarsBatch(_ entries: [(metaID: Int, bars: [KlineItem], cutoffYearBar: KlineItem?, ref: Int, prepareCutoff: Bool)],
                                          label: String, verbose: Bool) {
        guard !entries.isEmpty else { return }
        for e in entries {
            applyPrefetchedBarsItem(metaID: e.metaID, bars: e.bars, cutoffYearBar: e.cutoffYearBar,
                                    ref: e.ref, prepareCutoff: e.prepareCutoff, label: label, verbose: verbose)
        }
        notifyRowsChanged()
    }

    // MARK: - 指标公式条件分组的计算（给自动分组用）

    /// 计算「某条件公式」在某只标的上的最新结果（仅用户触发刷新选股 / 跑选股时调用）。
    /// 公式求值使用按需准备的 80 根历史周线（`prepareFormulaHistory` 填充），
    /// 不再依赖行缓存 recentBars（默认只有 2 根）。
    /// 规则：
    ///   - 公式必须有至少 1 条 OUTPUT 语句（或无冒号赋值 := 的最后一行）
    ///   - 取「最后一条输出线 values.last ?? 0」> 0 → 命中
    ///   - 解析/求值出错 → 未命中（默认未命中，日志丢到 DebugLogger）
    nonisolated func matchFormula(metaID: Int, formulaRaw: String, completion: @escaping (Bool) -> Void) {
        Task { @MainActor in
            guard let bars = formulaHistory[metaID], !bars.isEmpty else {
                // 未准备历史周线（未点击刷新/无数据）→ 未命中，绝不阻塞预取
                completion(false)
                return
            }
            computeQueue.async {
                switch PyTDXFormulaBridge.evaluateText(formulas: [formulaRaw], data: bars, period: .weekly).first {
                case .some(.success(let outputs)):
                    guard let first = outputs.first else {
                        completion(false); return
                    }
                    let v = first.values.last ?? 0
                    completion(v > 0)
                case .some(.failure(let msg)):
                    DebugLogger.shared.log("[MarketRowCache] matchFormula failed meta=\(metaID) err=\(msg)")
                    completion(false)
                case .none:
                    completion(false)
                }
            }
        }
    }
}

