//
//  HomePageModel.swift
//  Kline
//
//  首页共享数据模型：B/C/D 三档布局与内容区共用的只读快照
//  （指数条 / 沪深主板涨跌家数 / 我的自选 Top5 / 沪深主板涨幅榜 Top5 / 模拟账户汇总与持仓）。
//  数据全部取自既有单例（DatabaseManager / MarketRowCache / FavoritesStore / SimStore），
//  不新增数据源、不改持久化结构。
//  设计要点：
//  - 全表遍历与 O(n) 聚合只在本模型内做：行数据陆续到位时经 250ms 防抖合并重算
//    （写法对齐 MarketPageModel.scheduleOverviewRefresh），布局视图只读快照，
//    body 内不做任何遍历 / 聚合（否则会拖慢滚动并造成重复计算）；
//  - 所有 @Published 赋值同值不写（项目既有教训：同值赋值也会发布 → 无谓重绘）；
//  - 模型 @MainActor：行缓存 / 库加载 / 自选 / 模拟均在主线程发布，订阅内不跨线程碰 rows。
//

import Foundation
import Combine

// MARK: - 沪深主板涨跌家数

/// 沪深主板聚合快照（口径与行情页 D 档概览一致）
struct HomeBreadth: Equatable {
    var validCount = 0
    var up = 0
    var down = 0
    var flat = 0
    var limitUp = 0       // 年涨跌幅 >= +9.8% 的数量（沿用字段名，首页展示为年线强涨家数）
    var limitDown = 0     // 年涨跌幅 <= -9.8% 的数量（沿用字段名，首页展示为年线强跌家数）
}

// MARK: - 首页状态模型（三档共用）

@MainActor
final class HomePageModel: ObservableObject {

    // MARK: 共享数据源（全部是既有单例，不新增数据源）
    private let db = DatabaseManager.shared
    private let rowCache = MarketRowCache.shared
    private let fav = FavoritesStore.shared
    private let sim = SimStore.shared

    // MARK: 只读快照（聚合结果写在这里，视图只读）
    /// 前 4 只「沪深京指数」（行数据由 App 启动预热负责，首页不重复预取）
    @Published private(set) var indexQuotes: [MarketRow] = []
    /// 沪深主板涨跌家数；尚无有效聚合时为 nil（界面显示「加载中」，不伪造数值）
    @Published private(set) var breadth: HomeBreadth? = nil
    /// 我的自选 Top 5（「全部」虚拟分组的前 5 只）
    @Published private(set) var favoriteRows: [MarketRow] = []
    /// 沪深主板涨幅榜 Top 5（按涨跌幅降序）
    @Published private(set) var topGainers: [MarketRow] = []
    /// ETF指数（沪深京指数 + 扩展行情指数）涨幅榜 Top 5
    @Published private(set) var etfTopGainers: [MarketRow] = []
    /// 是否已有可用的主板聚合（决定内容区「加载中」占位）
    @Published private(set) var isMarketReady: Bool = false
    /// 是否已有可用的 ETF指数聚合
    @Published private(set) var isEtfReady: Bool = false

    // MARK: 内部
    /// 行数据到位后的防抖重算任务（合并高频 rows 回写）
    private var marketDebounce: DispatchWorkItem? = nil
    private var cancellables = Set<AnyCancellable>()

    /// meta.type 口径（与行情页 / 启动预热一致）
    private static let indexType = "沪深京指数"
    /// 扩展行情指数：部分数据库（如种子库）只有这一种指数口径。
    /// 首页大盘概览优先沪深京，库内一只都没有时回退到该类型，避免概览永远停在「指数加载中」。
    private static let extendedIndexType = "扩展行情指数"
    /// 编辑器显式选中指数时允许的 meta.type 集合（与默认回退口径一致）
    private static let indexTypes: Set<String> = [indexType, extendedIndexType]
    /// 板块 → meta.type 集合（与 MarketPageModel.selectedTypes 同口径）
    private static let mainBoardTypes: Set<String> = ["沪深主板"]
    private static let etfIndexTypes: Set<String> = ["沪深京指数", "扩展行情指数"]

    init() {
        // 行数据陆续到位（启动预热 / 自选预取）→ 250ms 合并重算，避免逐行到位都做一次全表聚合
        rowCache.rowsDidChange
            .sink { [weak self] _ in self?.scheduleMarketRefresh() }
            .store(in: &cancellables)

        // 自选增删改 / 分组变更 → 立即重算自选块
        // （objectWillChange 在写入前发布，跳一帧再读，保证拿到最新分组）
        fav.objectWillChange
            .sink { [weak self] _ in
                guard let self else { return }
                Task { @MainActor in self.refreshFavorites() }
            }
            .store(in: &cancellables)

        // 模拟账户 / 持仓 / 条件单变化 → 转发一次（汇总按需读取，便宜，不缓存）
        sim.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)

        // 数据库就绪 → 首次重算（预热随后写入 bars，再经 rowsDidChange 防抖补算）
        db.$isLoaded
            .sink { [weak self] loaded in if loaded { self?.scheduleMarketRefresh() } }
            .store(in: &cancellables)

        // 订阅建立时若数据已就绪，立即补一次首算
        refreshAll()
    }

    // MARK: - 刷新时机

    /// 行数据到位后的防抖重算（250ms 合并）
    private func scheduleMarketRefresh() {
        marketDebounce?.cancel()
        // 显式切回 MainActor 再调用（DispatchWorkItem 的 block 不保证隔离继承）
        let m = self
        let item = DispatchWorkItem {
            Task { @MainActor in m.refreshAll() }
        }
        marketDebounce = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: item)
    }

    /// 一次性重算全部快照（全部在主线程、只读已就绪行）
    private func refreshAll() {
        refreshIndexQuotes()
        refreshFavorites()
        refreshMarketAggregates()
    }

    // MARK: - 指数条

    /// 默认前 4 只指数：沪深京优先；库内没有沪深京时回退扩展行情指数（种子库场景）。
    /// 用 `prefetch: false` 只注册行壳 —— 指数 bars 由 App 启动预热统一负责，
    /// 首页不再触发预取（避免抢占预热队列）；未就绪的行照常展示（行内部显示占位符），绝不伪造数值。
    private func refreshIndexQuotes() {
        let primary = db.metaList.lazy.filter { $0.type == Self.indexType }
        let pool = primary.isEmpty
            ? db.metaList.lazy.filter { $0.type == Self.extendedIndexType }
            : primary
        let metas = Array(pool.prefix(4))
        let rows = metas.map { rowCache.row(for: $0, prefetch: false) }
        // 同值不写：按 metaID 比较，避免引用比较永远不等导致的无谓重绘
        if rows.map({ $0.meta.id }) != indexQuotes.map({ $0.meta.id }) {
            indexQuotes = rows
        }
        // 迷你走势只给首页这几张卡片按需取长历史，不全市场取 80 根
        rowCache.ensureSparklines(for: rows.map(\.meta))
    }

    // MARK: - 我的自选

    /// 我的自选 Top 5：「全部」虚拟分组（已合并所有手动分组并去重）的前 5 只，触发行预取
    private func refreshFavorites() {
        let items = fav.resolveMetaItems(groupID: fav.allGroup.id, allMeta: db.metaList)
        let rows = rowCache.rows(for: Array(items.prefix(5)), prefetch: true)
        if rows.map({ $0.meta.id }) != favoriteRows.map({ $0.meta.id }) {
            favoriteRows = rows
        }
        rowCache.ensureSparklines(for: rows.map(\.meta))
    }

    // MARK: - 沪深主板聚合（涨跌家数 + 涨幅榜）

    /// 主板与 ETF指数两套口径在同一次行缓存遍历预算内各算一次（多遍历一遍 ETF 集合的成本可忽略）：
    /// 涨 / 跌 / 平 = 年线 pct > 0 / < 0 / == 0；强涨 >= 9.8、强跌 <= -9.8（仅主板统计，沿用原阈值分档）；
    /// 涨幅榜按 `number(.changePct)` 降序、过滤 nil 后取前 5。
    private func refreshMarketAggregates() {
        let main = boardAggregate(types: Self.mainBoardTypes, includesBreadth: true)
        let etf = boardAggregate(types: Self.etfIndexTypes, includesBreadth: false)

        // 尚无有效聚合 → breadth 保持 nil（内容区显示「加载中」），不伪造数值
        if breadth != main.breadth { breadth = main.breadth }
        if isMarketReady != main.ready { isMarketReady = main.ready }
        if main.top.map({ $0.meta.id }) != topGainers.map({ $0.meta.id }) {
            topGainers = main.top
        }
        if isEtfReady != etf.ready { isEtfReady = etf.ready }
        if etf.top.map({ $0.meta.id }) != etfTopGainers.map({ $0.meta.id }) {
            etfTopGainers = etf.top
        }
        // 涨幅榜迷你走势也只对榜单前 5 只按需取长历史
        rowCache.ensureSparklines(for: main.top.map(\.meta) + etf.top.map(\.meta))
    }

    /// 单个板块口径聚合：有效行（hasBars 且 changePct 非 nil）涨跌家数 + 涨幅榜 Top 5
    private func boardAggregate(types: Set<String>, includesBreadth: Bool)
        -> (breadth: HomeBreadth?, top: [MarketRow], ready: Bool) {
        var breadth = HomeBreadth()
        var ranked: [(row: MarketRow, pct: Double)] = []
        for row in rowCache.rows.values where types.contains(row.meta.type) && row.hasBars {
            guard let pct = row.number(.changePct) else { continue }
            if includesBreadth {
                breadth.validCount += 1
                if pct > 0 { breadth.up += 1 } else if pct < 0 { breadth.down += 1 } else { breadth.flat += 1 }
                if pct >= 9.8 { breadth.limitUp += 1 }
                if pct <= -9.8 { breadth.limitDown += 1 }
            }
            ranked.append((row, pct))
        }
        let ready = !ranked.isEmpty
        let top = ranked.sorted(by: { $0.pct > $1.pct }).prefix(5).map(\.row)
        return (includesBreadth && ready ? breadth : nil, top, ready)
    }

    // MARK: - 模拟账户（只读转发；金额口径由 SimStore 负责，模型不缓存）

    /// 全部账户汇总
    var simSummary: SimStore.SimAccountSummary { sim.summary(accountID: nil) }

    /// 持仓前 5
    var simTopPositions: [SimPosition] { Array(sim.positions(accountID: nil).prefix(5)) }

    /// 单笔持仓快照（现价 / 市值 / 盈亏）
    func simSnapshot(for p: SimPosition) -> SimStore.SimPositionSnapshot { sim.snapshot(for: p) }

    // MARK: - 布局控件参数化取数（编辑器配置 → 数据；nil/失效一律回落默认口径）

    /// 大盘概览 / 指数卡片指数行：
    /// - selectedIDs 缺省（nil）或显式空数组 = 默认前 `limit` 只指数（沪深京优先，无则回退扩展行情）；
    /// - 显式选择：按配置顺序返回，未知 / 非指数 id 过滤，防御性上限 `limit`（编辑器已限）；
    /// - 有效 id 为 0 个（全部失效）时整体回落默认前 `limit` 只（规格：空选不清空本控件）。
    /// - `limit` 默认 4（大盘概览条口径）；指数卡片控件按列数上限传 6。
    func indexRows(selectedIDs: [String]?, limit: Int = 4) -> [MarketRow] {
        let cap = max(limit, 1)
        guard let selectedIDs, !selectedIDs.isEmpty else {
            let primary = db.metaList.lazy.filter { $0.type == Self.indexType }
            let pool = primary.isEmpty
                ? db.metaList.lazy.filter { $0.type == Self.extendedIndexType }
                : primary
            let metas = Array(pool.prefix(cap))
            guard !metas.isEmpty else { return indexQuotes }
            scheduleIndexSparklines(metas)
            // 指数 bars 归启动预热统一管，这里不触发预取
            return rowsReadyOnly(metas, prefetch: false)
        }
        // 持久化键 = meta.file（跨主库 meta.id 重排稳定）；旧版纯数字 metaID 视为失效 → 回落默认
        var lookup: [String: MetaItem] = [:]
        for meta in db.metaList where Self.indexTypes.contains(meta.type) {
            lookup[meta.file] = meta
        }
        var seen = Set<String>()
        var metas: [MetaItem] = []
        for raw in selectedIDs {
            guard let meta = lookup[raw] else { continue }
            if seen.insert(meta.file).inserted { metas.append(meta) }
            if metas.count >= cap { break }
        }
        guard !metas.isEmpty else { return indexRows(selectedIDs: nil, limit: cap) }
        scheduleIndexSparklines(metas)
        // 指数 bars 归启动预热统一管，这里不触发预取
        return rowsReadyOnly(metas, prefetch: false)
    }

    /// 布局控件 body 内调用 indexRows 时，延后一帧注册迷你走势按需预取，避免视图更新期间发布状态
    private func scheduleIndexSparklines(_ metas: [MetaItem]) {
        guard !metas.isEmpty else { return }
        DispatchQueue.main.async { [weak self] in
            self?.rowCache.ensureSparklines(for: metas)
        }
    }

    /// 我的自选行：
    /// - groupIDString 缺省 / 失效 = 「全部」虚拟分组（所有手动分组去重并集）；
    /// - limit <= 0 = 默认前 5。
    func favoriteRows(groupIDString: String?, limit: Int) -> [MarketRow] {
        let groupID = resolveFavoriteGroupID(groupIDString)
        let items = fav.resolveMetaItems(groupID: groupID, allMeta: db.metaList)
        let cap = limit > 0 ? limit : 5
        return rowsReadyOnly(Array(items.prefix(cap)), prefetch: true)
    }

    /// body 周期内安全取行：注册表 builder 在 SwiftUI body 求值时调用本模型，
    /// 而 `MarketRowCache.rows` 是 @Published——同步插壳会触发「view 更新期发布」紫警。
    /// 故此处只读已注册行；未注册的先给临时壳，随后异步注册 / 预取并发一次 objectWillChange，
    /// 下一轮渲染即换成缓存内的稳定行（行视图本身观察行缓存，bars 到位照常刷新）。
    private func rowsReadyOnly(_ metas: [MetaItem], prefetch: Bool) -> [MarketRow] {
        guard !metas.isEmpty else { return [] }
        var result: [MarketRow] = []
        var missing: [MetaItem] = []
        for meta in metas {
            if let cached = rowCache.rows[meta.id] {
                result.append(cached)
            } else {
                result.append(MarketRow(meta: meta))
                missing.append(meta)
            }
        }
        if !missing.isEmpty {
            let toRegister = missing
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                _ = self.rowCache.rows(for: toRegister, prefetch: prefetch)
                self.objectWillChange.send()
            }
        }
        return result
    }

    private func resolveFavoriteGroupID(_ raw: String?) -> UUID {
        if let raw, let uuid = UUID(uuidString: raw),
           uuid == FavoritesStore.allGroupID || fav.groups.contains(where: { $0.id == uuid }) {
            return uuid
        }
        return FavoritesStore.allGroupID
    }

    /// 模拟账户汇总：accountIDString 缺省 / 失效 / 全部账户 id → 全部账户汇总
    func simSummary(accountIDString: String?) -> SimStore.SimAccountSummary {
        sim.summary(accountID: resolveSimAccountID(accountIDString))
    }

    /// 指定账户持仓前 5（缺省 / 全部 = 全部持仓前 5）
    func topPositions(accountIDString: String?) -> [SimPosition] {
        Array(sim.positions(accountID: resolveSimAccountID(accountIDString)).prefix(5))
    }

    private func resolveSimAccountID(_ raw: String?) -> UUID? {
        guard let raw, let uuid = UUID(uuidString: raw),
              uuid != SimStore.allAccountID, sim.account(id: uuid) != nil else { return nil }
        return uuid
    }

    /// 涨幅榜行：board == "etfIndex" → ETF指数口径；其他 / 缺省 → 沪深主板
    func gainersRows(board: String?) -> [MarketRow] {
        board == "etfIndex" ? etfTopGainers : topGainers
    }

    /// 涨幅榜对应板块的聚合就绪态
    func gainersReady(board: String?) -> Bool {
        board == "etfIndex" ? isEtfReady : isMarketReady
    }
}