//
//  MarketPageKit.swift
//  Kline
//
//  行情页共享骨架：按布局分发的容器（MarketView）与 A/B/C/D 四档布局共用的
//  页面状态模型 MarketPageModel、顶部一级菜单 / 二级胶囊、表格主体、行长按菜单与浮层。
//  枚举 TopField / PickerField / FavField / MarketTab 仍定义在 MarketView.swift 顶部。
//

import SwiftUI
import Combine
import UIKit

// MARK: - B 档侧栏条目

/// 侧栏条目（B 档）：一级分区 + 其下二级条目；`badge` 为数量角标，nil 表示无真实数据源（界面显示 "-"）。
/// 放在文件级（而非 `MarketPageModel` 内嵌）以避开 `@MainActor` 类型的内嵌类型隔离约束。
struct MarketTopMenuItem: Identifiable {
    let field: TopField
    let title: String
    /// 二级分类的 rawValue（选中判定用；「自选」分组为分组 UUID 字符串）
    let key: String
    let badge: String?
    /// 可选图标覆盖（「自选」按分组类型给图标；nil 时按 field/key 推导）
    var icon: String? = nil
    var id: String { "\(field.rawValue)_\(key)" }
}

// MARK: - 跨页跳转（首页空态等入口请求行情页切到指定分类）

/// 一次性路由：请求行情页打开指定一级分类（如首页「我的自选」空态 → 自选）
@MainActor
final class MarketPageRouter: ObservableObject {
    static let shared = MarketPageRouter()
    @Published var pendingTopMenu: TopField?

    private init() {}

    func open(_ field: TopField) {
        pendingTopMenu = field
    }

    func consumePending() -> TopField? {
        defer { pendingTopMenu = nil }
        return pendingTopMenu
    }
}

// MARK: - 页面状态模型（四档布局共用）

/// 行情页状态模型：分类状态 + 列表快照 + 浮层开关 + 横向滚动 / 列宽调整逻辑。
/// 由容器 `MarketView` 以 `@StateObject` 持有，各布局视图以 `@ObservedObject` 消费。
@MainActor
final class MarketPageModel: ObservableObject {

    // MARK: 共享数据源（全部是既有单例，不新增数据源）
    let databaseManager = DatabaseManager.shared
    let fav = FavoritesStore.shared
    let rowCache = MarketRowCache.shared
    let colCfg = MarketConfigStore.shared

    // MARK: 分类状态
    @Published var topMenu: TopField = .market
    @Published var secondLevelVisible: Bool = false
    @Published var selectedTab: MarketTab = .mainBoard
    @Published var pickerSeg: PickerField = .trend

    // MARK: 列表快照与配置
    /// **渲染用的行快照**：由 `scheduleRefresh()` 写入，避免在计算属性里做预取副作用（否则会死循环触发重绘）。
    @Published var displayRows: [MarketRow] = []
    /// 当前列表缓存加载进度（0...1；nil = 不显示进度条；完成后短暂显示 100% 再隐藏）
    @Published private(set) var cacheProgress: Double? = nil
    /// 「边」边线调节模式：开启后表头/数据行列边界显示可拖分隔线，左右拖动调整列宽并持久化
    @Published var edgeAdjust = false
    /// 整表横向滚动偏移（冻结前 N 列固定，其余列平移）
    @Published var hScrollOffset: CGFloat = 0
    /// 表格宿主实测宽度（安全区内，异形屏横屏已扣除刘海侧 inset）
    @Published var tableVisibleWidth: CGFloat = 0
    /// 布局自身常驻占据的横向宽度（B 档左侧分类侧栏 = 容器宽/4；其余档 0），
    /// 由容器按当前布局写入：容器实测的是整页宽度，含侧栏时必须扣掉才是表格可视宽
    @Published var tableWidthInset: CGFloat = 0

    // MARK: 浮层
    @Published var showColumnPanel = false
    @Published var addGroupTarget: MetaItem? = nil
    /// 长按操作面板目标（nil = 未打开；面板挂在容器层 overlay，行 / 磁贴不挂任何 menu）
    @Published var rowMenuTarget: FavoritesRowMenuTarget? = nil
    /// 备注弹窗目标（全局备注，与自选页共享同一条）
    @Published var noteEditorTarget: FavoritesRowMenuTarget? = nil
    /// 预警弹窗目标（单只预警 = 1 只；批量预警 = N 只，同一弹窗与创建路径）
    @Published var alertSheetTargets: [MetaItem] = []

    // MARK: 批量编辑（长按面板「批量编辑」进入；列表换成简易多选列表 + 底部批量条）
    /// 是否处于批量编辑态：true 时表格/磁贴整体换成 `MarketBatchList`
    @Published var batchMode = false
    /// 批量编辑：多选集合（SelectionValue = metaID）
    @Published var batchSelection: Set<Int> = []
    /// 批量备注弹窗载体（打开瞬间快照选中标的）；批量预警复用上面的 alertSheetTargets
    @Published var batchNoteTarget: BatchNoteTarget? = nil
    /// 点击顶部搜索图标后弹出搜索页（复用 HomeView 搜索模式，等同双击首页的效果）
    @Published var homeSearchActive = false
    /// 公式管理中心页（全屏 overlay）开合：仅「选股」Tab 工具区入口触发
    @Published var showFormulaCenter = false

    // MARK: 内部
    var hDragStart: CGFloat = 0
    var panAxisIsH: Bool? = nil
    /// 本次横向拖动是否起始于冻结列区域（该场景切换左侧边栏展开/折叠，不滚动表格）
    var panOnFrozen = false
    /// 冻结列区域跟手拖动：起点展开进度与换算宽度（首次判定主轴时记录）
    var frozenPanStartProgress: CGFloat = 0
    var frozenPanWidth: CGFloat = 1
    /// 排序/筛选等待全部行缓存就绪后再落一次顺序
    private var sortPending = false
    private var progressHideItem: DispatchWorkItem?

    private var cancellables = Set<AnyCancellable>()

    init() {
        // 数据源的 objectWillChange 全部在主线程发布，直接转发（不加线程跳转，保持与改造前同一帧刷新时机）。
        // 作用：列配置 / 库加载等变化时，直接观察本模型的子视图（表格主体、边线覆盖层）能重算，
        // 不依赖容器重跑 body 后的逐层传递。
        forward(colCfg.objectWillChange)
        forward(databaseManager.objectWillChange)
        // 自选分组增删改 / 分组切换 / 数量变化 → 侧栏「自选」分组列表与选中态即时刷新
        forward(fav.objectWillChange)
        // 行缓存改为合并通知：这里只做进度推进与「值齐后再排序」，不再把通知转发成整表重算
        rowCache.rowsDidChange
            .sink { [weak self] _ in self?.handleRowCacheUpdate() }
            .store(in: &cancellables)

        // 批量编辑：切换分类 / 一级二级菜单 / 布局 / 磁贴表格态后，行集已完全不同，
        // 「看不见的行」不应继续被批量动作命中 → 清空选择、但保持批量态
        // （与自选页「切分组清空选择、保持编辑态」口径一致，见 FavoritesPageKit.init）
        $selectedTab.dropFirst().sink { [weak self] _ in self?.setBatchSelection([]) }
            .store(in: &cancellables)
        $topMenu.dropFirst().sink { [weak self] _ in self?.setBatchSelection([]) }
            .store(in: &cancellables)
        $pickerSeg.dropFirst().sink { [weak self] _ in self?.setBatchSelection([]) }
            .store(in: &cancellables)

        // ⚠️ 自选页没有的坑：切到无标的分类时四档都渲染空态视图，批量列表与「完成」按钮会一起消失，
        // 用户将卡在批量态且没有出口 → 行集变空即自动退出批量编辑
        $displayRows.map(\.isEmpty).removeDuplicates().dropFirst()
            .sink { [weak self] isEmpty in
                guard isEmpty, let self, self.batchMode else { return }
                self.exitBatchMode()
            }
            .store(in: &cancellables)

        // 数据截止日期变化：截止日前未上市的标的隐藏 → 行集变化，重建 displayRows
        // （receive(on: main) 延后一轮，确保 cutoffDate / UserDefaults 已写入）
        DataCutoffStore.shared.$cutoffDate
            .receive(on: DispatchQueue.main)
            .dropFirst()
            .sink { [weak self] _ in self?.scheduleRefresh() }
            .store(in: &cancellables)
    }

    /// 把数据源的 objectWillChange 转发到本模型
    private func forward<P: Publisher>(_ publisher: P) where P.Failure == Never {
        publisher
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
    }

    // MARK: - 派生数据

    /// 当前「市场」二级分类对应的 meta.type 取值集合
    /// （ETF指数 合并展示原「指数」+「ETF」两类内容）
    private var currentTypes: [String] {
        selectedTypes(for: selectedTab)
    }

    /// 给定「市场」二级分类 → 对应的 meta.type 取值集合（B 档侧栏数量角标也用它）
    func selectedTypes(for tab: MarketTab) -> [String] {
        switch tab {
        case .mainBoard: return ["沪深主板"]
        case .etfIndex: return ["沪深京指数", "扩展行情指数"]
        }
    }

    /// 当前二级分类名（B 档右侧工作区标题；选股按二级状态，自选显示当前分组名）
    var currentCategoryTitle: String {
        switch topMenu {
        case .market: return selectedTab.rawValue
        case .picker: return pickerSeg.rawValue
        case .fav: return currentFavoritesGroup.name
        }
    }

    /// 侧栏「自选」分组列表：内置四项（我的自选 / 我的指数 / 当前持仓 / 历史持仓）
    /// 置顶 + 其余非隐藏自建 / 公式分组（与自选页分组口径一致）
    var favoriteGroups: [FavoritesGroup] {
        fav.sidebarGroups
    }

    /// 当前选中的自选分组（选中 id 失效 / 被隐藏时回退到首个分组，即「我的自选」）
    var currentFavoritesGroup: FavoritesGroup {
        let groups = favoriteGroups
        if let gid = fav.selectedGroupID, let g = groups.first(where: { $0.id == gid }) {
            return g
        }
        return groups.first ?? fav.myStocksGroup
    }

    /// 某个一级分区下的二级条目（B 档侧栏用）
    func topMenuItems(for field: TopField) -> [MarketTopMenuItem] {
        switch field {
        case .market:
            // 侧栏不显示计数角标（避免异步数据未就绪时出现假 0）
            return MarketTab.allCases.map { tab in
                MarketTopMenuItem(field: .market, title: tab.rawValue, key: tab.rawValue, badge: nil)
            }
        case .picker:
            return PickerField.allCases.map { p in
                MarketTopMenuItem(field: .picker, title: p.rawValue, key: p.rawValue, badge: nil)
            }
        case .fav:
            // 自选已并入行情页：侧栏固定四项（我的自选 / 我的指数 / 当前持仓 / 历史持仓）+ 其余非隐藏分组
            // 不显示计数角标
            return favoriteGroups.map { g in
                let icon: String
                if g.id == FavoritesStore.myStocksGroupID {
                    icon = "star.fill"
                } else if g.id == FavoritesStore.myIndicesGroupID {
                    icon = "chart.line.uptrend.xyaxis"
                } else if g.id == FavoritesStore.currentPositionsGroupID {
                    icon = "briefcase.fill"
                } else if g.id == FavoritesStore.historicalPositionsGroupID {
                    icon = "clock.arrow.circlepath"
                } else if g.id == FavoritesStore.comboGroupID {
                    icon = "square.grid.2x2.fill"
                } else {
                    icon = g.kind == .manual ? "folder.fill" : "function"
                }
                return MarketTopMenuItem(field: .fav, title: g.name, key: g.id.uuidString,
                                         badge: nil, icon: icon)
            }
        }
    }

    /// 「市场」某二级分类的标的数量（B 档侧栏角标；与表格同口径：截止日前未上市的标的隐藏）
    func itemCount(tab: MarketTab) -> Int {
        let types = selectedTypes(for: tab)
        let cutoff = DataCutoffStore.shared.cutoffDate
        return databaseManager.metaList.filter { types.contains($0.type) && $0.isVisible(underCutoff: cutoff) }.count
    }

    /// B 档侧栏点击某条目：写一级 + 对应二级状态，再刷新（分类状态与 A 档共用）
    func setSidebarSelection(_ item: MarketTopMenuItem) {
        topMenu = item.field
        switch item.field {
        case .market:
            if let tab = MarketTab(rawValue: item.key), selectedTab != tab { selectedTab = tab }
        case .picker:
            if let p = PickerField(rawValue: item.key), pickerSeg != p { pickerSeg = p }
        case .fav:
            if let gid = UUID(uuidString: item.key), fav.selectedGroupID != gid {
                fav.selectedGroupID = gid
            }
        }
        scheduleRefresh()
    }

    /// 当前「市场」二级分类下的全部标的（搜索已改为独立搜索页，不在此就地过滤）；
    /// 数据截止日期早于首次行情日期的标的（当时尚未上市、无数据）隐藏
    var tabItems: [MetaItem] {
        let cutoff = DataCutoffStore.shared.cutoffDate
        return databaseManager.metaList.filter {
            currentTypes.contains($0.type) && $0.isVisible(underCutoff: cutoff)
        }
    }

    /// 表格冻结列数（「行情表设置」面板可配置：第 1 列恒冻结，第 2/3 列可开关；范围 1~3）
    var frozenCount: Int {
        colCfg.frozenCount(for: .marketBoard)
    }

    /// 当前排序字段（无排序时为 nil）
    var currentSortField: MarketField? {
        colCfg.sortRule(for: .marketBoard)?.field
    }

    /// 当前页面是否有任一字段筛选生效（决定 bars 到位后是否防抖重刷）
    var hasActiveFilters: Bool {
        !colCfg.activeFilters(for: .marketBoard).isEmpty
    }

    /// 字段筛选配置的 Equatable 快照（供 onChange 检测「表头设置」里筛选变化）
    var filterConfigKey: [String] {
        colCfg.config(for: .marketBoard).columns
            .filter { !$0.filterLabels.isEmpty }
            .map { "\($0.field.rawValue)=\($0.filterLabels.sorted().joined(separator: "|"))" }
    }

    /// 可视列里冻结前 N 列后，其余列的最大可左移量（整表横向滚动上限）
    var maxHOffset: CGFloat {
        // 可视宽度用实测宿主宽（安全区内）再扣掉布局自带的常驻横向占位（B 档侧栏）；
        // 首帧未测量完成前退回 UIScreen 估算
        let hostW = tableVisibleWidth > 0 ? tableVisibleWidth : UIScreen.main.bounds.width
        let visW = max(0, hostW - tableWidthInset)
        return max(0, MarketTableRow.scrollContentWidth(for: .marketBoard, config: colCfg, frozenCount: frozenCount)
             - visW)
    }

    /// 可视宽 / 侧栏占位变化后，把横向滚动偏移夹回有效范围（避免越界露白）
    func clampHScrollOffset() {
        let minOffset = -maxHOffset
        if hScrollOffset < minOffset { hScrollOffset = minOffset }
    }

    // MARK: - 刷新

    /// 列表刷新入口（tab / 加载完毕 / 收藏变化 / 排序规则或列配置变化时调用）。
    /// 只对尚未缓存的行发起预取；已缓存行直接复用，不重新读库。
    /// 有排序规则或字段筛选时，等待全部行缓存就绪后再落一次顺序（加载期间显示进度条与占位顺序）。
    func scheduleRefresh() {
        // 自选模式由 FavoritesPageModel / FavoritesTableBody 接管表格，本模型的行情行快照留空
        if topMenu == .fav {
            if !displayRows.isEmpty { displayRows = [] }
            sortPending = false
            clearProgress()
            return
        }
        guard databaseManager.isLoaded else {
            displayRows = []
            sortPending = false
            clearProgress()
            return
        }
        let metas = tabItems
        // 1) 分固定 / 非固定
        let pinnedMetas = metas.filter { fav.isPinned($0.id) }
        let othersMetas = metas.filter { !fav.isPinned($0.id) }

        // 2) 注册所有行的壳（prefetch:false，不触发低优预取抢占 inFlight）
        for m in metas { _ = rowCache.row(for: m, prefetch: false) }

        // 3) 仅对尚未取过 bars 的行发起预取（已缓存行在 prefetchPrioritized 内部跳过）
        if !pinnedMetas.isEmpty || !othersMetas.isEmpty {
            rowCache.prefetchPrioritized(high: pinnedMetas, low: othersMetas)
        }

        // 4) 取当前分区行并统计就绪度
        let pair = partitionCurrentRows()
        let all = pair.pinned + pair.others
        let total = all.count
        if total == 0 {
            applyBaseRows([])
            sortPending = false
            clearProgress()
            return
        }
        let ready = all.reduce(0) { $0 + ($1.isReady ? 1 : 0) }
        // 链路 1 调试开关关闭时不会加载，不阻塞排序等待
        let allReady = total == 0 || ready == total || !DebugPerfSwitches.chain1PrefetchEnabled

        if hasSortOrFilter {
            if allReady {
                sortPending = false
                applyOrderedRows(pinned: pair.pinned, others: pair.others,
                                 animated: !displayRows.isEmpty)
                finishProgressIfNeeded()
            } else {
                sortPending = true
                applyBaseRows(all)
                updateProgress(ready: ready, total: total)
            }
        } else {
            sortPending = false
            applyBaseRows(all)
            if allReady {
                finishProgressIfNeeded()
            } else {
                updateProgress(ready: ready, total: total)
            }
        }
    }

    /// 当前分类是否有排序或字段筛选生效（决定是否需要等全部行就绪后再落顺序）
    private var hasSortOrFilter: Bool {
        colCfg.sortRule(for: .marketBoard) != nil || hasActiveFilters
    }

    /// 当前「市场」二级分类下的行分区（固顶 / 非固顶，顺序与 tabItems 一致）
    private func partitionCurrentRows() -> (pinned: [MarketRow], others: [MarketRow]) {
        var pinnedRows: [MarketRow] = []
        var otherRows: [MarketRow] = []
        for m in tabItems {
            guard let row = rowCache.rows[m.id] else { continue }
            if fav.isPinned(m.id) { pinnedRows.append(row) } else { otherRows.append(row) }
        }
        return (pinnedRows, otherRows)
    }

    /// 写入基础顺序（固顶在前，其余按列表原顺序）；仅在行集合变化时赋值
    private func applyBaseRows(_ rows: [MarketRow]) {
        if rows.map(\.id) != displayRows.map(\.id) {
            displayRows = rows
        }
    }

    /// 按当前排序规则与字段筛选，从行分区生成最终列表并写入 displayRows（值齐后只执行一次）
    private func applyOrderedRows(pinned: [MarketRow], others: [MarketRow], animated: Bool) {
        let list: [MarketRow]
        if let rule = colCfg.sortRule(for: .marketBoard) {
            list = pinned.sorted(by: rule) + others.sorted(by: rule)
        } else {
            list = pinned + others
        }
        let filters = colCfg.activeFilters(for: .marketBoard)
        let filtered: [MarketRow]
        if filters.isEmpty {
            filtered = list
        } else {
            filtered = list.filter { row in
                for (field, options) in filters {
                    guard let v = row.number(field) else { return false }
                    // 同字段多档命中任一即可（OR）
                    if !options.contains(where: { $0.matches(v) }) { return false }
                }
                return true
            }
        }
        guard filtered.map(\.id) != displayRows.map(\.id) else { return }
        if animated {
            withAnimation(.easeInOut(duration: 0.2)) { displayRows = filtered }
        } else {
            displayRows = filtered
        }
    }

    /// 行缓存合并通知回调：只推进进度与「值齐后再排序」，不触发整表重算
    private func handleRowCacheUpdate() {
        guard topMenu != .fav, databaseManager.isLoaded else { return }
        let pair = partitionCurrentRows()
        let all = pair.pinned + pair.others
        let total = all.count
        guard total > 0 else {
            clearProgress()
            return
        }
        let ready = all.reduce(0) { $0 + ($1.isReady ? 1 : 0) }
        let allReady = ready == total || !DebugPerfSwitches.chain1PrefetchEnabled
        if !allReady {
            if hasSortOrFilter { sortPending = true }
            updateProgress(ready: ready, total: total)
            return
        }
        if sortPending {
            sortPending = false
            applyOrderedRows(pinned: pair.pinned, others: pair.others, animated: true)
        }
        finishProgressIfNeeded()
    }

    // MARK: 缓存加载进度条

    private func updateProgress(ready: Int, total: Int) {
        progressHideItem?.cancel()
        progressHideItem = nil
        guard total > 0 else {
            clearProgress()
            return
        }
        let ratio = floor(Double(ready) / Double(total) * 100) / 100
        let value = min(max(ratio, 0), 1)
        if cacheProgress != value { cacheProgress = value }
    }

    /// 全部就绪：进度推到 100%，短暂停留后隐藏进度条
    private func finishProgressIfNeeded() {
        guard let current = cacheProgress, current != 1 else { return }
        progressHideItem?.cancel()
        cacheProgress = 1
        let item = DispatchWorkItem { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.cacheProgress = nil
                self.progressHideItem = nil
            }
        }
        progressHideItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: item)
    }

    private func clearProgress() {
        progressHideItem?.cancel()
        progressHideItem = nil
        if cacheProgress != nil { cacheProgress = nil }
    }

    /// 一级菜单点击：
    /// - 二级隐藏时：任意点击均展开对应二级菜单；
    /// - 二级显示时：点当前选中项收起；点其他项仅切换内容、保持显示。
    func tapTopMenu(_ field: TopField) {
        if secondLevelVisible {
            if topMenu == field {
                withAnimation(.easeInOut(duration: 0.18)) { secondLevelVisible = false }
                return
            }
            topMenu = field
        } else {
            topMenu = field
            withAnimation(.easeInOut(duration: 0.18)) { secondLevelVisible = true }
        }
        scheduleRefresh()
    }

    // MARK: - 横向滚动 / 列宽

    /// 横向拖拽：侦测主轴向驱动 hScrollOffset（冻结列固定、其余列平移）；
    /// 起点落在冻结列区域时不滚动表格，改为跟手切换左侧边栏（常驻侧栏随手指拉出/推回；
    /// 紧凑宽全屏侧栏页随手指拉出）；用 simultaneousGesture 挂在外层垂直 ScrollView 上，
    /// 上下滑动不受影响。手势采用页面级稳定坐标系换算位移（列表自身会随侧栏宽度移动）。
    var horizontalDragGesture: some Gesture {
        DragGesture(minimumDistance: 8, coordinateSpace: .named(MarketPageCoordinate.name))
            .onChanged { v in
                if self.panAxisIsH == nil {
                    let isHorizontal = abs(v.translation.width) > abs(v.translation.height)
                    self.panAxisIsH = isHorizontal
                    self.panOnFrozen = isHorizontal && self.isStartInFrozenArea(v.startLocation.x)
                    if self.panOnFrozen { self.beginFrozenPan() }
                    if isHorizontal, !self.panOnFrozen { self.hDragStart = self.hScrollOffset }
                }
                if self.panAxisIsH == true {
                    if self.panOnFrozen {
                        self.updateFrozenPan(translationX: v.translation.width)
                    } else {
                        let next = min(0, max(-self.maxHOffset, self.hDragStart + v.translation.width))
                        if self.hScrollOffset != next { self.hScrollOffset = next }
                    }
                }
            }
            .onEnded { v in
                if self.panOnFrozen {
                    self.endFrozenPan(predictedTranslationX: v.predictedEndTranslation.width)
                } else if self.panAxisIsH == true {
                    self.hDragStart = self.hScrollOffset
                }
                self.panOnFrozen = false
                self.panAxisIsH = nil
            }
    }

    /// 横滑起点是否落在冻结列区域（页面坐标系；宽度与行内冻结区同口径）：
    /// 常规宽工作区从当前侧栏可见宽度之后起算，紧凑宽工作区从页面左缘起算
    private func isStartInFrozenArea(_ startX: CGFloat) -> Bool {
        let frozenW = MarketTableRow.frozenWidth(for: .marketBoard, config: colCfg, frozenCount: frozenCount)
        if CompactWidth.isCompact(tableVisibleWidth) {
            return startX >= 0 && startX <= frozenW
        }
        let sidebarWidth = MarketCategorySidebar.regularWidth(for: tableVisibleWidth)
        let progress = MarketSidebarVisibilityStore.shared.regularProgress
        let offset = sidebarWidth * progress + (progress > 0.001 ? 0.5 : 0)
        return startX >= offset && startX <= offset + frozenW
    }

    /// 冻结列区域跟手拖动开始：记录起点进度与换算宽度（常规宽按侧栏宽，紧凑宽按页面宽）
    private func beginFrozenPan() {
        let store = MarketSidebarVisibilityStore.shared
        if CompactWidth.isCompact(tableVisibleWidth) {
            frozenPanStartProgress = store.compactProgress
            frozenPanWidth = max(1, tableVisibleWidth > 0 ? tableVisibleWidth : UIScreen.main.bounds.width)
        } else {
            frozenPanStartProgress = store.regularProgress
            frozenPanWidth = max(1, MarketCategorySidebar.regularWidth(for: tableVisibleWidth))
        }
    }

    /// 冻结列区域跟手拖动中：按手指位移实时更新侧栏展开进度
    /// （左滑把侧栏推回左侧，右滑把侧栏拉出；进度自动夹紧 0...1）
    private func updateFrozenPan(translationX: CGFloat) {
        let p = frozenPanStartProgress + translationX / frozenPanWidth
        let store = MarketSidebarVisibilityStore.shared
        if CompactWidth.isCompact(tableVisibleWidth) {
            store.dragCompact(to: p)
        } else {
            store.dragRegular(to: p)
        }
    }

    /// 冻结列区域跟手拖动结束：按惯性预测位置（predictedEndTranslation）决定吸附到展开或折叠
    /// （与图片轮播松手后按速度切换 / 回弹同一判据：预测落点过半即切换）
    private func endFrozenPan(predictedTranslationX: CGFloat) {
        let predicted = frozenPanStartProgress + predictedTranslationX / frozenPanWidth
        let expanded = predicted > 0.5
        let store = MarketSidebarVisibilityStore.shared
        if CompactWidth.isCompact(tableVisibleWidth) {
            store.settleCompact(expanded: expanded)
        } else {
            store.settleRegular(expanded: expanded)
        }
    }

    /// 拖动某列分隔线：把最新宽度写回该列对应字段的 widthOverride（持久化到沙盒 JSON）。
    /// 与默认宽一致时清空覆盖值，恢复可跟随默认宽联动。
    func onResizeColumn(_ col: ColumnLayout, _ width: CGFloat) {
        let f = col.overrideField
        let override = MarketTableRow.shouldClearOverride(width, col: col) ? nil : width
        colCfg.setWidthOverride(f, width: override, page: .marketBoard)
        // 收窄可能导致滚动偏移越界：夹回有效范围
        if hScrollOffset < -maxHOffset { hScrollOffset = -maxHOffset }
    }

    // MARK: - 长按操作面板（自绘，替代系统 .contextMenu；面板挂在容器层 overlay）

    /// 行情页上下文：无分组 + 行情页标记（面板不给固顶 / 移前移后）
    func menuTarget(for meta: MetaItem) -> FavoritesRowMenuTarget {
        FavoritesRowMenuTarget(meta: meta, groupID: nil, isMarketPage: true)
    }

    /// 打开长按面板（同值不写，避免 @Published 发布风暴）
    func openRowMenu(_ target: FavoritesRowMenuTarget) {
        if rowMenuTarget != target { rowMenuTarget = target }
    }

    /// 面板项：加自选 / 取消自选、固定 / 取消固定、加入指定分组、批量编辑、备注…、设置 / 取消预警
    /// （行情页无分组概念，故不出现移前移后；口径与搜索页共用 `MetaRowMenuKit`，
    /// 「加入指定分组」复用既有 AddToGroupSheet）
    /// `includeBatchEdit`：已在批量态时不显示（冗余项）
    func rowMenuItems(for target: FavoritesRowMenuTarget) -> [FavoritesRowMenuItem] {
        MetaRowMenuKit.items(for: target.meta, includeBatchEdit: !batchMode)
    }

    /// 执行面板动作（面板已在调用处关闭）：需要弹窗的动作写进本模型的浮层目标
    func performRowMenu(_ action: FavoritesRowMenuAction, for target: FavoritesRowMenuTarget) {
        guard let outcome = MetaRowMenuKit.perform(action, for: target) else { return }
        switch outcome {
        case .addToGroup(let meta):
            addGroupTarget = meta
        case .note(let noteTarget):
            noteEditorTarget = noteTarget
        case .alert(let meta):
            alertSheetTargets = [meta]
        case .batchEdit(let metaID):
            enterBatchMode(preselect: metaID)
        }
    }

    // MARK: - 批量编辑（多选 + 底部批量条）

    /// 进入批量编辑态并预选指定标的（长按面板「批量编辑」入口用：长按哪只就勾上哪只）
    func enterBatchMode(preselect: Int?) {
        if !batchMode { batchMode = true }
        setBatchSelection(preselect.map { [$0] } ?? [])
    }

    /// 退出批量编辑态：清空选择并回到表格 / 磁贴
    func exitBatchMode() {
        setBatchSelection([])
        if batchMode { batchMode = false }
    }

    /// 写多选（同值不写，避免 @Published 发布风暴）
    func setBatchSelection(_ new: Set<Int>) {
        if batchSelection != new { batchSelection = new }
    }

    /// 选中标的快照：按列表当前显示顺序（Set 无序，动作一律按显示顺序执行）
    func batchSelectedMetas() -> [MetaItem] {
        guard !batchSelection.isEmpty else { return [] }
        let selected = batchSelection
        return displayRows.map(\.meta).filter { selected.contains($0.id) }
    }

    /// 批量条项目：行情页无分组上下文，故只给「行情页适用子集」
    /// （加 / 取消自选、固顶 / 取消固顶、设置 / 清除备注、设置 / 取消预警、全选 / 取消全选）。
    /// 「加自选」与「取消自选」刻意拆成两个独立项（与自选页的 固顶/取消固顶、设置备注/清除备注 一致），
    /// 由执行侧「先判方向」保证不会反向操作
    func batchBarItems() -> [MarketBatchItem] {
        let hasSelection = !batchSelection.isEmpty
        let hasAccount = FavoritesAlertKit.accountID != nil
        return [
            MarketBatchItem(action: .addFavorite, title: "加自选",
                           icon: "star", enabled: hasSelection),
            MarketBatchItem(action: .removeFavorite, title: "取消自选",
                           icon: "star.slash", enabled: hasSelection),
            MarketBatchItem(action: .pin, title: "固顶",
                           icon: "pin", enabled: hasSelection),
            MarketBatchItem(action: .unpin, title: "取消固顶",
                           icon: "pin.slash", enabled: hasSelection),
            MarketBatchItem(action: .setNote, title: "设置备注",
                           icon: "note.text", enabled: hasSelection),
            MarketBatchItem(action: .clearNote, title: "清除备注",
                           icon: "trash", enabled: hasSelection),
            MarketBatchItem(action: .setAlert, title: "设置预警",
                           icon: "bell", enabled: hasSelection && hasAccount,
                           reason: hasAccount ? nil : "请先在模拟页创建账户"),
            MarketBatchItem(action: .cancelAlert, title: "取消预警",
                           icon: "bell.slash", enabled: hasSelection),
            // 全选是「从无到有」的入口：批量条只在有行时才渲染，故恒可用；已全选时再点为幂等 no-op
            MarketBatchItem(action: .selectAll, title: "全选",
                           icon: "checkmark.circle", enabled: true),
            MarketBatchItem(action: .deselectAll, title: "取消全选",
                           icon: "circle", enabled: hasSelection)
        ]
    }

    /// 执行批量动作（动作完成后清空选择并保持批量态；单个标的失败只记日志、继续处理其余标的）
    func performBatch(_ action: MarketBatchAction) {
        switch action {
        case .selectAll:
            setBatchSelection(Set(displayRows.map(\.metaID)))
        case .deselectAll:
            setBatchSelection([])

        case .addFavorite:
            // ⚠️ toggleFavorite 是纯 toggle：裸调会把「已自选」的反向删掉，故必须先判方向
            for meta in batchSelectedMetas() where !fav.isFavorited(meta.id) {
                fav.toggleFavorite(meta.id)
            }
            finishBatch()

        case .removeFavorite:
            for meta in batchSelectedMetas() where fav.isFavorited(meta.id) {
                fav.toggleFavorite(meta.id)
            }
            finishBatch()

        case .pin:
            setBatchPinned(true)
        case .unpin:
            setBatchPinned(false)

        case .setNote:
            batchNoteTarget = BatchNoteTarget(metas: batchSelectedMetas())

        case .clearNote:
            for meta in batchSelectedMetas() { fav.setNote(metaID: meta.id, text: "") }
            finishBatch()

        case .setAlert:
            // 批量预警复用既有预警弹窗载体（1 只与 N 只同一套创建路径）
            alertSheetTargets = batchSelectedMetas()

        case .cancelAlert:
            for meta in batchSelectedMetas() { Task { await FavoritesAlertKit.cancelAlerts(metaID: meta.id) } }
            finishBatch()
        }
    }

    /// 批量固顶 / 取消固顶：按列表当前显示顺序逐个执行（Set 无序，不能按点击顺序）；
    /// 用 `isPinned` 先判方向，保证「固顶」不会把已固顶项反向取消（反之亦然）
    private func setBatchPinned(_ pinned: Bool) {
        let selected = batchSelection
        for row in displayRows where selected.contains(row.metaID) {
            if fav.isPinned(row.metaID) != pinned {
                if pinned { fav.pin(row.metaID) } else { fav.unpin(row.metaID) }
            }
        }
        finishBatch()
    }

    /// 批量备注落库（弹窗「保存」传文本；「清空」传空串 = 删除 key）
    func applyBatchNote(_ text: String) {
        let metas = batchNoteTarget?.metas ?? []
        for meta in metas { fav.setNote(metaID: meta.id, text: text) }
        finishBatch()
    }

    /// 批量动作收尾：只清空选择、保持批量态（用户可继续下一轮选择）
    func finishBatch() {
        setBatchSelection([])
    }
}

// MARK: - 行情页批量动作

/// 行情页批量动作（与自选页的 `FavoritesBatchAction` 是两套：行情页无分组上下文，
/// 故不含「移出 / 移到分组」；固顶走行情页的全局固顶 API）
enum MarketBatchAction: String, Identifiable {
    case addFavorite
    case removeFavorite
    case pin
    case unpin
    case setNote
    case clearNote
    case setAlert
    case cancelAlert
    case selectAll
    case deselectAll

    var id: String { rawValue }
}

/// 批量条单项：动作 / 标题 / 图标 / 是否可用 / 不可用原因（不可用原因在条上统一显示一行）
struct MarketBatchItem: Identifiable {
    let action: MarketBatchAction
    let title: String
    let icon: String
    var enabled: Bool = true
    var reason: String? = nil

    var id: String { action.rawValue }
}

// MARK: - 工具条（B 档共用）

/// 工作区工具条按钮组：表头设置 / 边线调整 / 搜索（「选股」一级额外给公式入口）。
/// 视觉为小胶囊（28pt 高），命中区撑到 44pt 高。
struct MarketToolBar: View {
    @ObservedObject var model: MarketPageModel

    var body: some View {
        HStack(spacing: 0) {
            MarketToolButton(icon: "slider.horizontal.3", title: "表头设置") {
                model.showColumnPanel = true
            }
            MarketToolButton(icon: "arrow.left.and.right.square", title: "边线调整",
                             isActive: model.edgeAdjust,
                             linkStyle: true) {
                model.edgeAdjust.toggle()
            }
            MarketToolButton(icon: "magnifyingglass", title: "搜索") {
                model.homeSearchActive = true
            }
            if model.topMenu == .picker {
                MarketToolButton(icon: "function", title: "公式", style: .accent) {
                    model.showFormulaCenter = true
                }
            }
        }
    }
}

/// 工具条单个按钮：统一 IconButton（纯图标 + 无障碍标签），不再显示文字胶囊。
struct MarketToolButton: View {
    let icon: String
    let title: String
    var isActive: Bool = false
    var style: ToolbarIconButton.Style = .normal
    /// 高亮/非高亮样式对齐「联动光标」按钮（强调色 / 三级文字色，无选中底色）
    var linkStyle: Bool = false
    let action: () -> Void

    var body: some View {
        ToolbarIconButton(icon: icon,
                          label: title,
                          style: style,
                          isActive: isActive,
                          linkStyle: linkStyle,
                          action: action)
    }
}

// MARK: - 表格主体（吸顶表头 + 数据行 + 横向滚动 + 边线覆盖层 + 下拉刷新）

/// 表格主体：行情页统一表格（表头 + 数据行 + 冻结列横向滚动 + 边线调整 + 下拉刷新）。
struct MarketTableBody: View {
    @ObservedObject var model: MarketPageModel

    var body: some View {
        // 批量编辑态：连表头一起换成简易多选列表 —— 批量态下排序无意义，
        // 且简易行与列网格（冻结列 + 横向 offset）不对齐会误导
        if model.batchMode {
            MarketBatchList(model: model)
        } else {
            tableContent
        }
    }

    private var tableContent: some View {
        ZStack(alignment: .topLeading) {
            VStack(spacing: 0) {
                // 缓存加载进度条（启动全市场指标预热时优先显示整体计算进度）
                TableProgressBarHost(rowProgress: model.cacheProgress)
                // 表头（吸顶，冻结前 N 列）
                QuoteTableHeader(page: .marketBoard, config: model.colCfg, rowCache: model.rowCache,
                                 frozenCount: model.frozenCount, xOffset: model.hScrollOffset)
                // 列表：外层垂直 ScrollView 保留上下滚动/懒加载；
                // 横向用手势驱动 hScrollOffset（冻结前 N 列不动，其余列平移）
                QuoteTableList(rows: model.displayRows, lazyAlignment: .leading) { row in
                    rowCard(row: row)
                }
                // 面板打开期间也禁用横向拖动：避免长按 / 面板弹出时整表位移
                // （批量态下表已不在树上，这里补 batchMode 只为语义明确 + 防御）
                .simultaneousGesture((model.edgeAdjust || model.rowMenuTarget != nil || model.batchMode)
                                     ? nil : model.horizontalDragGesture)
                .refreshable {
                    // 重新拉 meta + 刷新 rows（触发重新计算字段值）
                    model.rowCache.refresh(metas: model.tabItems)
                    model.scheduleRefresh()
                }
            }

            // 边线调节覆盖层：开启时才叠加可拖分隔线
            if model.edgeAdjust {
                ColumnResizeOverlay(
                    cols: MarketTableRow.renderedColumns(for: .marketBoard, config: model.colCfg),
                    frozenCount: model.frozenCount,
                    xOffset: model.hScrollOffset,
                    onResize: { col, width in model.onResizeColumn(col, width) }
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
        }
    }

    private func rowCard(row: MarketRow) -> some View {
        let meta = row.meta
        let isPositioned = model.fav.isPositioned(meta.id)
        let isPinned = model.fav.isPinned(meta.id)
        return HStack(spacing: 0) {
            // 整行单元格（冻结前 N 列 + 滚动列）；持仓高亮由 MarketTableRow.isPositioned 呈现
            MarketTableRow(page: .marketBoard, mode: .data(meta: meta), config: model.colCfg, rowCache: model.rowCache,
                           onOpen: { meta in
                // 预取当前 Tab 全部 rows，便于详情页左右切换时 tile 直接命中缓存
                let ctx = model.displayRows.map { $0.meta }
                DetailRouter.shared.open(meta, in: ctx)
            }, frozenCount: model.frozenCount, xOffset: model.hScrollOffset,
                           isPositioned: isPositioned, isPinned: isPinned)
        }
        .padding(.trailing, 8)
        .accessibilityIdentifier("market.rowCard")
        // 长按出操作面板：面板挂在容器层 overlay，**行自身无任何样式改动** ——
        // 不用 .contextMenu（它走 UIContextMenuInteraction 抬升快照管线，会把行换宿主重排，
        // 行内 GeometryReader 实测宽 + 常量列宽 + offset + clipped 会因此列错位 / 被裁）
        .onLongPressGesture(minimumDuration: 0.5) {
            withAnimation(.easeOut(duration: 0.15)) {
                model.openRowMenu(model.menuTarget(for: meta))
            }
        }
    }
}

// MARK: - 批量编辑（简易多选列表 + 底部批量条）

/// 行情页批量编辑列表：勾选圈 + 名称/代码 + 现价 + 涨跌幅，整行点击即切换选中；底部常驻批量条。
/// ⚠️ 刻意**不用** `List(selection:)` + `editMode`：自选页编辑态把 `MarketTableRow` 放进 List 且
/// 照常传 onOpen，而该行在整行挂了 `.onTapGesture`（见 MarketTableRow.body 末尾）——
/// 二者谁抢到 tap 由 UIKit 触碰管线决定、静态无法判定；这里用自绘勾选圈 + 自己的 onTapGesture，
/// 语义 100% 确定，同时避免 List 行内缩进破坏列对齐。
/// 数值与颜色沿用表格口径（`rowCache.textFor/colorFor`），与只读态看到的一致。
struct MarketBatchList: View {
    @ObservedObject var model: MarketPageModel
    /// 观察行缓存（合并通知）：批量列表的价格 / 涨跌幅随行值更新时刷新
    @ObservedObject private var rowCache = MarketRowCache.shared

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(model.displayRows) { row in
                        batchRow(row.meta)
                        Divider()
                    }
                }
            }
            MarketBatchBar(model: model)
        }
    }

    /// 单行：勾选圈（44pt 命中区）+ 名称/代码双行 + 右侧现价 / 涨跌幅（红涨绿跌，与表格一致）
    private func batchRow(_ meta: MetaItem) -> some View {
        BatchSelectableRow(title: meta.name,
                           subtitle: meta.displayCode,
                           valueText: rowCache.textFor(meta.id, .latestPrice),
                           valueColor: rowCache.colorFor(meta.id, .latestPrice),
                           secondaryValueText: rowCache.textFor(meta.id, .changePct),
                           secondaryValueColor: rowCache.colorFor(meta.id, .changePct),
                           isSelected: model.batchSelection.contains(meta.id),
                           height: 52,
                           accessibilityIdentifier: "market.batchRow") {
            var next = model.batchSelection
            if model.batchSelection.contains(meta.id) { next.remove(meta.id) } else { next.insert(meta.id) }
            model.setBatchSelection(next)
        }
    }
}

/// 行情页批量条：`BatchActionBar` 的薄适配层；比自选页多一个常驻「完成」按钮
/// （行情页没有工具栏「编辑/完成」开关，批量态只能靠它退出）
struct MarketBatchBar: View {
    @ObservedObject var model: MarketPageModel

    private var items: [MarketBatchItem] { model.batchBarItems() }

    private var countText: String {
        model.batchSelection.isEmpty ? "未选择" : "已选 \(model.batchSelection.count) 只"
    }

    var body: some View {
        BatchActionBar(entries: items.map {
            BatchBarEntry(id: $0.action.rawValue, title: $0.title, icon: $0.icon,
                          enabled: $0.enabled, reason: $0.reason)
        }, countText: countText, showsDone: true, onDone: {
            withAnimation(.easeOut(duration: 0.15)) { model.exitBatchMode() }
        }) { raw in
            guard let action = MarketBatchAction(rawValue: raw) else { return }
            model.performBatch(action)
        }
    }
}

// MARK: - 浮层（设置面板 / 加分组 / 搜索页 / 公式中心）

/// 行情页呈现层：挂在容器层，四档布局共用。
/// - 长按操作面板 / 备注弹窗 / 预警弹窗（容器层 overlay，与自选页共用 FavoritesRowMenu.swift）
/// - 行情表设置面板 sheet（回调进入列宽调整模式）
/// - 加入分组 sheet
/// - 搜索页 overlay（复用 HomeView 搜索模式）
/// - 公式管理中心 overlay
struct MarketSheets: ViewModifier {
    @ObservedObject var model: MarketPageModel

    func body(content: Content) -> some View {
        content
            // 点击顶部搜索图标：弹出与「双击首页」完全一致的搜索页面——
            // 直接复用 HomeView 的搜索模式（返回按钮+搜索框+SearchPageView），
            // 不新建任何搜索实现；isSearching=true 时 HomeView 即呈现搜索界面，
            // 点返回按钮写回 false → 覆盖层关闭、回到行情页
            .overlay {
                if model.homeSearchActive {
                    // selectedTab 传入常量 1（行情页）：本覆盖层只是搜索界面，不改底部 Tab 选中态
                    HomeView(isSearching: $model.homeSearchActive, isProfilePresented: .constant(false),
                             selectedTab: .constant(1))
                        .transition(.opacity)
                }
                // 公式管理中心：全屏页面（铺满，无遮罩），关闭走页内「返回」；
                // 挂在页面根视图的 overlay 上，避免被表格 ScrollView 裁剪
                if model.showFormulaCenter {
                    ZStack {
                        FormulaCenterView(initialKind: .picker, onClose: { model.showFormulaCenter = false })
                    }
                    .transition(.opacity)
                    .zIndex(1000)
                }
                rowMenuLayers
            }
            .sheet(isPresented: $model.showColumnPanel) {
                MarketColumnConfigPanel(page: .marketBoard, configStore: model.colCfg) {
                    // 点击「单元格宽度调整」：面板关闭后进入宽度调整模式
                    withAnimation(.easeInOut(duration: 0.15)) { model.edgeAdjust = true }
                }
            }
            .sheet(item: Binding(
                get: { model.addGroupTarget.map(IdentifiableMeta.init) },
                set: { model.addGroupTarget = $0?.meta }
            )) { wrap in
                AddToGroupSheet(meta: wrap.meta, fav: model.fav)
            }
    }

    /// 长按面板 / 备注 / 预警：与自选页同一套组件，仅面板项按行情页上下文裁剪
    @ViewBuilder
    private var rowMenuLayers: some View {
        if let target = model.rowMenuTarget {
            DismissibleOverlayCard(onDismiss: { closeRowMenu() }) {
                FavoritesRowMenuPanel(title: target.meta.name,
                                      subtitle: target.meta.displayCode,
                                      items: model.rowMenuItems(for: target),
                                      onSelect: { action in
                                          closeRowMenu()
                                          model.performRowMenu(action, for: target)
                                      },
                                      onCancel: { closeRowMenu() })
            }
        }
        if let target = model.noteEditorTarget {
            DismissibleOverlayCard(onDismiss: { closeNoteEditor() }) {
                FavoritesNoteSheet(meta: target.meta,
                                   initialText: model.fav.note(for: target.meta.id) ?? "",
                                   onSave: { text in
                                       model.fav.setNote(metaID: target.meta.id, text: text)
                                       closeNoteEditor()
                                   },
                                   onClear: {
                                       model.fav.setNote(metaID: target.meta.id, text: "")
                                       closeNoteEditor()
                                   },
                                   onCancel: { closeNoteEditor() })
            }
        }
        // 批量备注：复用自选页同一套弹窗（titleOverride 换成「批量备注 · N 只」）
        if let target = model.batchNoteTarget, let first = target.metas.first {
            DismissibleOverlayCard(onDismiss: { closeBatchNote() }) {
                FavoritesNoteSheet(meta: first,
                                   initialText: "",
                                   titleOverride: "批量备注 · \(target.count) 只",
                                   onSave: { text in
                                       closeBatchNote()
                                       model.applyBatchNote(text)
                                   },
                                   onClear: {
                                       closeBatchNote()
                                       model.applyBatchNote("")
                                   },
                                   onCancel: { closeBatchNote() })
            }
        }
        if !model.alertSheetTargets.isEmpty {
            DismissibleOverlayCard(onDismiss: { closeAlertSheet() }) {
                FavoritesBatchAlertSheet(metas: model.alertSheetTargets,
                                         onApply: { compareUp, price in
                                             let targets = model.alertSheetTargets
                                             closeAlertSheet()
                                             Task { await FavoritesAlertKit.setAlerts(metas: targets,
                                                                                     compareUp: compareUp,
                                                                                     triggerPrice: price) }
                                         },
                                         onCancel: { closeAlertSheet() })
            }
        }
    }

    private func closeRowMenu() {
        guard model.rowMenuTarget != nil else { return }
        withAnimation(.easeOut(duration: 0.15)) { model.rowMenuTarget = nil }
    }

    private func closeNoteEditor() {
        guard model.noteEditorTarget != nil else { return }
        withAnimation(.easeOut(duration: 0.15)) { model.noteEditorTarget = nil }
    }

    private func closeAlertSheet() {
        guard !model.alertSheetTargets.isEmpty else { return }
        withAnimation(.easeOut(duration: 0.15)) { model.alertSheetTargets = [] }
    }

    private func closeBatchNote() {
        guard model.batchNoteTarget != nil else { return }
        withAnimation(.easeOut(duration: 0.15)) { model.batchNoteTarget = nil }
    }
}

extension View {
    /// 挂载行情页全部呈现层（四档布局共用）
    func marketSheets(model: MarketPageModel) -> some View {
        modifier(MarketSheets(model: model))
    }
}

// MARK: - AddToGroupSheet 的 Binding(item:) 需要 Identifiable 包装 MetaItem

private struct IdentifiableMeta: Identifiable {
    let meta: MetaItem
    var id: Int { meta.id }
}
