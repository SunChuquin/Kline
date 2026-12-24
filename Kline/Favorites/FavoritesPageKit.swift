//
//  FavoritesPageKit.swift
//  Kline
//
//  自选页共享骨架：跨布局共享的页面状态模型 FavoritesPageModel 与子视图
//  （工具条 / 编辑态开关 / 分组 Tab 条 / 表格主体 / 编辑态多选列表 / 长按面板与弹窗浮层）。
//  编辑态：手动 / 公式 /「全部」三类分组都可进（`List(selection:)` 多选 + 手动组保留拖拽排序），
//  底部批量条见 FavoritesRowMenu.swift（FavoritesBatchBar：按分组类型裁剪可用项）。
//  长按面板与备注 / 预警弹窗见 FavoritesRowMenu.swift：全部挂在容器层 overlay，
//  行与卡片自身不挂 menu（系统 .contextMenu 会把行换宿主重排 → 列错位 / 被裁）。
//  A 档（FavoritesLayoutAView）由它们组合而成；后续 B/C/D 三档复用同一套骨架。
//  写法与行情页 MarketPageKit.swift 同惯例：模型由容器 @StateObject 持有，
//  各布局视图与子视图以 @ObservedObject 消费。
//

import SwiftUI
import Combine
import UIKit

// MARK: - 页面状态模型（四档布局共用）

/// 自选页状态模型：分组 Tab / 当前分组标的 / 排序快照 / 浮层开关 / 横向滚动 / 公式刷新进度。
/// 由容器 `FavoritesView` 以 `@StateObject` 持有，各布局视图以 `@ObservedObject` 消费。
/// 数据源变化（自选分组 / 数据库加载 / 行缓存 / 列配置）由容器层的 @ObservedObject 触发重算，
/// 模型内只保留 UI 状态与派生数据（不在 body 里做全表重计算以外的副作用）。
@MainActor
final class FavoritesPageModel: ObservableObject {

    // MARK: 共享数据源（全部是既有单例，不新增数据源）
    let fav = FavoritesStore.shared
    let dbm = DatabaseManager.shared
    let rowCache = MarketRowCache.shared
    let colCfg = MarketConfigStore.shared
    let detailRouter = DetailRouter.shared
    let comboStore = ChartComboStore.shared

    // MARK: UI 状态（跨布局共享）
    @Published var showEditingMode: Bool = false
    @Published var hScrollOffset: CGFloat = 0
    @Published var tableVisibleWidth: CGFloat = 0
    @Published var refreshProgress: (groupID: UUID, done: Int, total: Int)? = nil
    @Published var showColumnPanel: Bool = false
    @Published var showManageSheet: Bool = false
    @Published var showAddSheet: Bool = false
    @Published var formulaEditorTarget: FavoritesGroup? = nil
    @Published var addGroupTarget: MetaItem? = nil
    /// 长按操作面板目标（nil = 未打开；挂在容器层 overlay，行内不挂任何 menu）
    @Published var rowMenuTarget: FavoritesRowMenuTarget? = nil
    /// 备注弹窗目标（全局备注，所有分组 / 行情页共享同一条）
    @Published var noteEditorTarget: FavoritesRowMenuTarget? = nil
    /// 预警弹窗载体（面板单只「设置预警」= 1 只；批量预警 = N 只，同一弹窗与创建路径）
    @Published var batchAlertTarget: BatchAlertTarget? = nil
    /// 批量编辑：多选集合（`List(selection:)` 的 SelectionValue = metaID）
    @Published var batchSelection: Set<Int> = []
    /// 批量备注弹窗载体（打开瞬间快照选中标的）
    @Published var batchNoteTarget: BatchNoteTarget? = nil
    /// 批量「移到分组」选择器开关（confirmationDialog 承载，沿用项目既有选择器规范）
    @Published var batchGroupPickerActive: Bool = false
    /// 搜索页面激活状态
    @Published var homeSearchActive: Bool = false
    /// 标的组合新建 / 编辑弹窗请求
    @Published var comboEditorRequest: ComboEditorRequest? = nil
    /// 布局自身常驻占据的横向宽度（B 档左侧分组侧栏 216pt；其余档 0），
    /// 由容器按当前布局写入：容器实测的是整页宽度，含侧栏时必须扣掉才是表格可视宽
    @Published var tableWidthInset: CGFloat = 0

    /// 表格渲染快照（按分组 / 固顶 / 排序规则在缓存就绪后统一生成，body 不再即时排序）
    @Published private(set) var tableRows: [MarketRow] = []
    /// 当前分组缓存加载进度（0...1；nil = 不显示进度条；完成后短暂显示 100% 再隐藏）
    @Published private(set) var cacheProgress: Double? = nil

    // MARK: 内部（横向拖拽，不参与渲染，无需 Published）
    var hDragStart: CGFloat = 0
    var panAxisIsH: Bool? = nil
    /// 本次横向拖动是否起始于冻结列区域（该场景切换左侧边栏展开/折叠，不滚动表格）
    var panOnFrozen = false
    /// 冻结列区域跟手拖动：起点展开进度与换算宽度（首次判定主轴时记录）
    var frozenPanStartProgress: CGFloat = 0
    var frozenPanWidth: CGFloat = 1
    /// 排序等待全部行缓存就绪后再落一次顺序
    private var sortPending = false
    private var rebuildScheduled = false
    private var progressHideItem: DispatchWorkItem?
    private var snapshotGroupID: UUID?
    /// 订阅令牌（切分组 / 切布局时清空多选）
    private var cancellables = Set<AnyCancellable>()

    init() {
        // 数据源的 objectWillChange 全部在主线程发布，直接转发到本模型 → 所有 Observed 本模型的
        // 子视图（表格主体、Tab 条、列表行等）能在数据源变化时立即重算，不依赖容器层逐层传递。
        // 根因：之前只在容器 FavoritesView Observed fav，但子视图 FavoritesLayoutAView /
        // FavoritesTableBody 只 Observed model；model 自身没发 objectWillChange → 子视图不重算，
        // 直到用户触发别的 @Published（如长按打开 rowMenuTarget）才间接刷新。
        forward(fav.objectWillChange)
        forward(dbm.objectWillChange)
        forward(colCfg.objectWillChange)
        forward(comboStore.objectWillChange)

        // 跨分组 / 跨档位的多选语义不清（"看不见的行"不应被批量动作命中）→ 一旦切换就清空。
        // 放在模型里订阅，避免在 GroupTabs / B 侧栏 / D 看板 / 容器等每个写入点各加一段守卫。
        fav.$selectedGroupID
            .dropFirst()
            .sink { [weak self] _ in self?.setBatchSelection([]) }
            .store(in: &cancellables)

        // 行数据变化：只更新进度 / 就绪后落排序；不再把每次行更新转发成整表重算或重排
        rowCache.rowsDidChange
            .sink { [weak self] _ in self?.handleRowCacheUpdate() }
            .store(in: &cancellables)

        // 分组切换：拿新分组 id 立即重建快照，避免新标题下先闪一帧旧分组行
        fav.$selectedGroupID
            .dropFirst()
            .sink { [weak self] gid in
                guard let self else { return }
                if let gid, self.tabs.contains(where: { $0.id == gid }) {
                    self.rebuildTableRows(groupID: gid)
                } else {
                    self.scheduleRebuild()
                }
            }
            .store(in: &cancellables)
        // 排序规则 / 库加载等变化：合并到主线程下一周期重建一次表格快照
        fav.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.scheduleRebuild() }
            .store(in: &cancellables)
        colCfg.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.scheduleRebuild() }
            .store(in: &cancellables)
        dbm.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.scheduleRebuild() }
            .store(in: &cancellables)
    }

    /// 把数据源的 objectWillChange 转发到本模型（与 MarketPageModel.forward 同模式）
    private func forward<P: Publisher>(_ publisher: P) where P.Failure == Never {
        publisher
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
    }

    // MARK: - 派生数据（与改造前 FavoritesView 的计算属性等价）

    /// Tab 列表：内置四项（我的自选 / 我的指数 / 当前持仓 / 历史持仓）+ 其余非隐藏自建 / 公式分组
    var tabs: [FavoritesGroup] {
        fav.sidebarGroups
    }

    /// 表格冻结列数（「行情表设置」面板可配置：第 1 列恒冻结，第 2/3 列可开关；范围 1~3）
    var frozenCount: Int {
        colCfg.frozenCount(for: .favorites)
    }

    /// 当前选中分组（选中态失配时回退到首个 Tab）
    var currentGroup: FavoritesGroup {
        let gid = fav.selectedGroupID
        if let g = tabs.first(where: { $0.id == gid }) { return g }
        return tabs.first ?? fav.myStocksGroup
    }

    /// 当前分组内的标的
    var currentItems: [MetaItem] {
        items(groupID: currentGroup.id)
    }

    /// 当前表格渲染快照（已按排序规则排序并做固顶优先分区；值齐后一次性生成）
    var sortedRows: [MarketRow] { tableRows }

    /// 可视列里冻结前 N 列后，其余列的最大可左移量（整表横向滚动上限）
    var maxHOffset: CGFloat {
        // 可视宽度用实测宿主宽（安全区内）再扣掉布局自带的常驻横向占位（B 档侧栏）；
        // 首帧未测量完成前退回 UIScreen 估算
        let hostW = tableVisibleWidth > 0 ? tableVisibleWidth : UIScreen.main.bounds.width
        let visW = max(0, hostW - tableWidthInset)
        return max(0, MarketTableRow.scrollContentWidth(for: .favorites, config: colCfg, frozenCount: frozenCount)
             - visW)
    }

    /// 可视宽 / 侧栏占位变化后，把横向滚动偏移夹回有效范围（避免越界露白）
    func clampHScrollOffset() {
        let minOffset = -maxHOffset
        if hScrollOffset < minOffset { hScrollOffset = minOffset }
    }

    /// 指定分组内的标的
    func items(groupID: UUID) -> [MetaItem] {
        fav.resolveMetaItems(groupID: groupID, allMeta: dbm.metaList)
    }

    // MARK: - 表格快照（值齐后一次性排序，body 只读快照）

    /// 表格出现时若快照尚未建立（或分组不匹配）触发一次重建
    func ensureTableRows() {
        if snapshotGroupID != currentGroup.id || (tableRows.isEmpty && !currentItems.isEmpty) {
            scheduleRebuild()
        }
    }

    /// 合并同一主线程周期内的多次重建请求
    private func scheduleRebuild() {
        guard !rebuildScheduled else { return }
        rebuildScheduled = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.rebuildScheduled = false
            self.rebuildTableRows()
        }
    }

    /// 重建当前分组表格快照：只预取尚未缓存的行；有排序规则时等全部行缓存就绪后再落顺序
    private func rebuildTableRows(groupID explicitGroupID: UUID? = nil) {
        guard dbm.isLoaded else {
            if !tableRows.isEmpty { tableRows = [] }
            snapshotGroupID = nil
            sortPending = false
            clearProgress()
            return
        }
        let groupID = explicitGroupID ?? currentGroup.id
        let sameGroup = snapshotGroupID == groupID
        snapshotGroupID = groupID
        let raw = rowCache.rows(for: items(groupID: groupID), prefetch: true)
        let base = partitionPinned(raw, groupID: groupID)
        let total = base.count
        if total == 0 {
            applyTableRows([], animated: false)
            sortPending = false
            clearProgress()
            return
        }
        let ready = base.reduce(0) { $0 + ($1.isReady ? 1 : 0) }
        let allReady = total == 0 || ready == total || !DebugPerfSwitches.chain1PrefetchEnabled
        if colCfg.sortRule(for: .favorites) != nil {
            if allReady {
                sortPending = false
                applyTableRows(sortedRows(from: raw, groupID: groupID),
                               animated: sameGroup && !tableRows.isEmpty)
                finishProgressIfNeeded()
            } else {
                sortPending = true
                applyTableRows(base, animated: false)
                updateProgress(ready: ready, total: total)
            }
        } else {
            sortPending = false
            applyTableRows(base, animated: false)
            if allReady {
                finishProgressIfNeeded()
            } else {
                updateProgress(ready: ready, total: total)
            }
        }
    }

    /// 行缓存合并通知回调：推进进度；排序等待全部就绪后只重排一次
    private func handleRowCacheUpdate() {
        guard dbm.isLoaded else { return }
        let groupID = currentGroup.id
        if snapshotGroupID != groupID {
            scheduleRebuild()
            return
        }
        let raw = items(groupID: groupID).compactMap { rowCache.rows[$0.id] }
        let total = raw.count
        guard total > 0 else {
            clearProgress()
            return
        }
        let ready = raw.reduce(0) { $0 + ($1.isReady ? 1 : 0) }
        let allReady = ready == total || !DebugPerfSwitches.chain1PrefetchEnabled
        if !allReady {
            if colCfg.sortRule(for: .favorites) != nil { sortPending = true }
            updateProgress(ready: ready, total: total)
            return
        }
        if sortPending {
            sortPending = false
            applyTableRows(sortedRows(from: raw, groupID: groupID), animated: true)
        }
        finishProgressIfNeeded()
    }

    /// 写入表格快照：仅行集合/顺序变化时赋值；排序完成时轻动画过渡
    private func applyTableRows(_ rows: [MarketRow], animated: Bool) {
        guard rows.map(\.id) != tableRows.map(\.id) else { return }
        if animated {
            withAnimation(.easeInOut(duration: 0.2)) { tableRows = rows }
        } else {
            tableRows = rows
        }
    }

    /// 按列配置排序规则排序并做「固顶优先」稳定分区
    private func sortedRows(from raw: [MarketRow], groupID: UUID) -> [MarketRow] {
        let base = colCfg.sortRule(for: .favorites).map { raw.sorted(by: $0) } ?? raw
        return partitionPinned(base, groupID: groupID)
    }

    /// 固顶优先：在页面级排序规则**之后**做稳定分区 —— 固顶项按固顶顺序恒排最前，
    /// 其余保持排序后的原顺序（不用 sorted，避免不稳定排序打乱其余行）
    private func partitionPinned(_ base: [MarketRow], groupID: UUID) -> [MarketRow] {
        let pinned = fav.pinnedIDs(groupID: groupID)
        guard !pinned.isEmpty else { return base }
        var byID: [Int: MarketRow] = [:]
        byID.reserveCapacity(base.count)
        for row in base { byID[row.metaID] = row }
        var head: [MarketRow] = []
        var taken: Set<Int> = []
        for id in pinned {
            guard let row = byID[id], taken.insert(id).inserted else { continue }
            head.append(row)
        }
        guard !head.isEmpty else { return base }
        let rest = base.filter { !taken.contains($0.metaID) }
        return head + rest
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

    func countOfGroup(_ g: FavoritesGroup) -> Int {
        if g.id == FavoritesStore.comboGroupID {
            return comboStore.combos.count
        }
        return items(groupID: g.id).count
    }

    /// 打开「新增标的组合」弹窗
    func openNewComboEditor() {
        comboEditorRequest = ComboEditorRequest(editing: nil)
    }

    /// 打开「编辑标的组合」弹窗
    func openEditComboEditor(_ combo: ChartCombo) {
        comboEditorRequest = ComboEditorRequest(editing: combo)
    }

    // MARK: - 动作

    /// 预取所有分组内标的的行数据（已缓存行会自动跳过），并重建当前分组表格快照
    func prefetchAllGroups() {
        if DebugPerfSwitches.chain1PrefetchEnabled {
            var all: Set<Int> = []
            for g in tabs {
                for m in items(groupID: g.id) {
                    all.insert(m.id)
                }
            }
            let metas = dbm.metaList.filter { all.contains($0.id) }
            _ = rowCache.rows(for: metas)
        }
        scheduleRebuild()
    }

    /// 下拉刷新当前分组：公式分组走公式重算；手动分组走行缓存刷新
    func refreshCurrentGroup() {
        if currentGroup.kind == .formula {
            refreshFormulaGroup(id: currentGroup.id)
        } else {
            rowCache.refresh(metas: currentItems)
            scheduleRebuild()
        }
    }

    /// 刷新公式分组（全市场跑公式，进度回写 refreshProgress）
    func refreshFormulaGroup(id: UUID) {
        guard let g = fav.groups.first(where: { $0.id == id }), g.kind == .formula else { return }
        setRefreshProgress(id, done: 0, total: 0)
        // 范围：全市场（用户量不大，这个 Demo 可以接受；后续按行业限制就是在此传入子集）
        let pool = dbm.metaList
        let total = pool.count
        setRefreshProgress(id, done: 0, total: total)
        fav.refreshFormulaGroup(id: id, candidates: pool, cache: rowCache,
                                progress: { [weak self] d, t in
                                    self?.setRefreshProgress(id, done: d, total: t)
                                },
                                completion: { [weak self] cnt in
                                    DebugLogger.shared.log("[Favorites] formulaGroup \(g.name) matches=\(cnt)/\(total)")
                                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                                        self?.clearRefreshProgress(groupID: id)
                                    }
                                })
    }

    /// 手动分组拖动排序后落盘。
    /// 与改造前 forceSaveOrder 等价：借助公开 API（rename 回同名）触发 saveToDisk。
    func saveManualOrder(groupID: UUID, orderedMetaIDs: [Int]) {
        guard let idx = fav.groups.firstIndex(where: { $0.id == groupID }) else { return }
        guard fav.groups[idx].kind == .manual else { return }
        fav.groups[idx].manualMetaIDs = orderedMetaIDs
        fav.renameGroup(id: groupID, name: fav.groups[idx].name)
    }

    /// 横向拖拽：按主轴向驱动 hScrollOffset（冻结列固定、其余列平移）；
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
                        // 同值不写：避免拖动中每帧无谓地触发重绘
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
        let frozenW = MarketTableRow.frozenWidth(for: .favorites, config: colCfg, frozenCount: frozenCount)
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

    // MARK: - 长按操作面板（自绘，替代系统 .contextMenu；面板挂在容器层 overlay）

    /// 当前是否处于「手动分组编辑态列表」语境（该语境的面板额外给「从该分组移除」）
    var isManualEditingList: Bool {
        showEditingMode && currentGroup.kind == .manual
            && !FavoritesStore.isVirtualGroupID(currentGroup.id)
    }

    /// 自选页上下文：当前分组 + 非行情页
    func menuTarget(for meta: MetaItem) -> FavoritesRowMenuTarget {
        FavoritesRowMenuTarget(meta: meta, groupID: currentGroup.id, isMarketPage: false)
    }

    /// 打开长按面板（同值不写，避免 @Published 发布风暴）
    func openRowMenu(_ target: FavoritesRowMenuTarget) {
        if rowMenuTarget != target { rowMenuTarget = target }
    }

    /// 面板项（按「可用性矩阵」算好后交给面板；不可用的项给 reason 供面板在其下方说明）
    ///
    /// - 手动分组：固顶 / 移前移后 / 加入其它分组 / 备注 / 设置·取消预警 / 取消自选
    /// - 公式分组：固顶 / 加入其它分组 / 备注 / 设置·取消预警（移前移后置灰给原因；取消自选不出现）
    /// - 「全部」虚拟组：加入其它分组 / 备注 / 设置·取消预警 / 取消自选（无固顶与移前移后）
    func rowMenuItems(for target: FavoritesRowMenuTarget,
                      includeRemoveFromGroup: Bool = false,
                      includeBatchEdit: Bool = true) -> [FavoritesRowMenuItem] {
        let meta = target.meta
        guard let gid = target.groupID else { return [] }
        let group = fav.groups.first(where: { $0.id == gid })
        let isVirtual = FavoritesStore.isVirtualGroupID(gid)
        var items: [FavoritesRowMenuItem] = []

        // 固顶：手动分组与公式分组都可固顶（纯显示层，与公式刷新结果无关）；虚拟分组无实体 → 不出现
        if !isVirtual, group != nil {
            let pinned = fav.isPinned(groupID: gid, metaID: meta.id)
            items.append(FavoritesRowMenuItem(action: .togglePin,
                                              title: pinned ? "取消固顶" : "固顶",
                                              icon: pinned ? "pin.slash" : "pin"))
        }

        // 移到最前 / 最后：仅手动实体分组且当前无页面级排序规则才可用
        if !isVirtual, let group = group {
            let sortRule = colCfg.sortRule(for: .favorites)
            var blockReason: String?
            if group.kind == .formula {
                blockReason = "顺序由公式计算得到"
            } else if let rule = sortRule {
                let orderText = rule.order == .descending ? "降序" : "升序"
                blockReason = "当前按 \(rule.field.title)\(orderText) 排序，暂不可手动定位"
            }
            let index = group.manualMetaIDs.firstIndex(of: meta.id)
            let notInGroup = "不在该分组内"

            let firstEnabled = blockReason == nil && index != nil && index != 0
            var firstReason = blockReason
            if firstReason == nil, firstEnabled == false {
                firstReason = index == nil ? notInGroup : "已在最前"
            }
            items.append(FavoritesRowMenuItem(action: .moveToFirst, title: "移到最前",
                                              icon: "arrow.up.to.line",
                                              enabled: firstEnabled, reason: firstReason))

            let lastEnabled = blockReason == nil && index != nil && index != group.manualMetaIDs.count - 1
            var lastReason = blockReason
            if lastReason == nil, lastEnabled == false {
                lastReason = index == nil ? notInGroup : "已在最后"
            }
            items.append(FavoritesRowMenuItem(action: .moveToLast, title: "移到最后",
                                              icon: "arrow.down.to.line",
                                              enabled: lastEnabled, reason: lastReason))
        }

        // 加入其它分组（复用既有 AddToGroupSheet）
        items.append(FavoritesRowMenuItem(action: .addToGroup, title: "加入其它分组",
                                          icon: "folder.badge.plus"))

        // 批量编辑入口：已在编辑态时不出现（冗余）。插在「加入其它分组」之后、备注之前 ——
        // 面板项多时会进 320pt 滚动容器，放末尾可能要先滚动才看得见
        if includeBatchEdit {
            items.append(FavoritesRowMenuItem(action: .batchEdit, title: "批量编辑",
                                              icon: "checklist"))
        }

        // 备注…（有备注时右侧给首行摘要）
        let note = fav.note(for: meta.id)
        items.append(FavoritesRowMenuItem(action: .note, title: "备注…", icon: "note.text",
                                          trailing: note.map { FavoritesRowMenuItem.noteSummary($0) }))

        // 设置 / 取消预警（无可用模拟账户且尚未设置预警时置灰并说明）
        let hasAlert = FavoritesAlertKit.hasAlert(metaID: meta.id)
        let canAlert = hasAlert || FavoritesAlertKit.accountID != nil
        items.append(FavoritesRowMenuItem(action: .toggleAlert,
                                          title: hasAlert ? "取消预警" : "设置预警",
                                          icon: hasAlert ? "bell.slash" : "bell",
                                          enabled: canAlert,
                                          reason: canAlert ? nil : "请先在模拟页创建账户"))

        // 编辑态：仅从该分组移除（保留其它分组里的自选）
        if includeRemoveFromGroup, !isVirtual, group?.kind == .manual {
            items.append(FavoritesRowMenuItem(action: .removeFromGroup, title: "从该分组移除",
                                              icon: "trash", destructive: true))
        }

        // 取消自选 / 加自选：公式分组成员由公式决定，故不出现；
        // 手动分组与虚拟自选分组（我的自选 / 我的指数 / 持仓）都有（持仓组内未自选的显示「加自选」）
        if isVirtual || group?.kind == .manual {
            let favorited = fav.isFavorited(meta.id)
            if FavoritesStore.isHoldingsGroupID(gid), !favorited {
                items.append(FavoritesRowMenuItem(action: .toggleFavorite, title: "加自选",
                                                  icon: "star"))
            } else {
                items.append(FavoritesRowMenuItem(action: .toggleFavorite, title: "取消自选",
                                                  icon: "star.slash", destructive: true))
            }
        }
        return items
    }

    /// 执行面板动作（面板已在调用处关闭）
    func performRowMenu(_ action: FavoritesRowMenuAction, for target: FavoritesRowMenuTarget) {
        let meta = target.meta
        switch action {
        case .togglePin:
            if let gid = target.groupID { fav.togglePin(groupID: gid, metaID: meta.id) }
        case .moveToFirst:
            if let gid = target.groupID { fav.moveToFirst(groupID: gid, metaID: meta.id) }
        case .moveToLast:
            if let gid = target.groupID { fav.moveToLast(groupID: gid, metaID: meta.id) }
        case .addToGroup:
            addGroupTarget = meta
        case .batchEdit:
            enterEditingMode(preselect: meta.id)
        case .note:
            noteEditorTarget = target
        case .toggleAlert:
            if FavoritesAlertKit.hasAlert(metaID: meta.id) {
                Task { await FavoritesAlertKit.cancelAlerts(metaID: meta.id) }
            } else {
                // 单只预警也走批量预警弹窗（count = 1），同一套创建路径
                batchAlertTarget = BatchAlertTarget(metas: [meta])
            }
        case .toggleFavorite:
            fav.toggleFavorite(meta.id)
        case .removeFromGroup:
            if let gid = target.groupID { fav.removeFromGroup(id: gid, metaID: meta.id) }
        }
    }

    // MARK: - 批量编辑（多选 + 底部批量条）

    /// 当前分组是否内置虚拟组（无实体：固顶 / 移到分组不适用，移出即取消自选）
    private var isVirtualGroupSelected: Bool {
        FavoritesStore.isVirtualGroupID(currentGroup.id)
    }

    /// 进入 / 退出编辑态：退出时清空多选（避免残留选择在下次进入时命中"看不见的行"）
    func toggleEditingMode() {
        // 标的组合组是自定义布局列表，不参与批量编辑
        guard currentGroup.id != FavoritesStore.comboGroupID else { return }
        if showEditingMode {
            setBatchSelection([])
            showEditingMode = false
        } else {
            showEditingMode = true
        }
    }

    /// 进入编辑态并预选指定标的（长按面板「批量编辑」入口用：长按哪只就勾上哪只）。
    /// 已在编辑态时只更新选择，不重复置位
    func enterEditingMode(preselect: Int?) {
        if !showEditingMode { showEditingMode = true }
        setBatchSelection(preselect.map { [$0] } ?? [])
    }

    /// 写多选（同值不写，避免 @Published 发布风暴）
    func setBatchSelection(_ new: Set<Int>) {
        if batchSelection != new { batchSelection = new }
    }

    /// 选中标的快照：按当前分组原始顺序（Set 无序，动作一律按显示顺序执行）
    func batchSelectedMetas() -> [MetaItem] {
        guard !batchSelection.isEmpty else { return [] }
        let selected = batchSelection
        return currentItems.filter { selected.contains($0.id) }
    }

    /// 批量条项目（按当前分组类型的可用性矩阵裁剪 / 置灰；不可用项给原因供批量条显示一行说明）
    ///
    /// - 手动分组：10 项全可用
    /// - 公式分组：移出 / 移到分组 置灰（原因「顺序由公式计算得到」，拖拽排序同样不提供）
    /// - 虚拟自选分组（我的自选 / 我的指数）：只保留 取消自选 / 备注 / 预警 / 全选 / 取消全选
    /// - 虚拟持仓分组（当前持仓 / 历史持仓）：移出置灰（成员由模拟交易自动生成）
    func batchBarItems() -> [FavoritesBatchItem] {
        let isVirtual = isVirtualGroupSelected
        let isHoldings = FavoritesStore.isHoldingsGroupID(currentGroup.id)
        let isFormula = currentGroup.kind == .formula
        let hasSelection = !batchSelection.isEmpty
        let removeReason = isFormula ? "顺序由公式计算得到" : (isHoldings ? "持仓由模拟交易自动生成" : nil)
        let hasAccount = FavoritesAlertKit.accountID != nil
        var items: [FavoritesBatchItem] = []

        items.append(FavoritesBatchItem(action: .removeFromGroup,
                                        title: isVirtual ? "取消自选" : "移出",
                                        icon: "folder.badge.minus",
                                        enabled: hasSelection && !isFormula && !isHoldings,
                                        reason: removeReason))
        if !isVirtual {
            items.append(FavoritesBatchItem(action: .moveToGroup, title: "移到分组",
                                            icon: "folder.badge.plus",
                                            enabled: hasSelection && !isFormula,
                                            reason: isFormula ? "顺序由公式计算得到" : nil))
            items.append(FavoritesBatchItem(action: .pin, title: "固顶",
                                            icon: "pin", enabled: hasSelection))
            items.append(FavoritesBatchItem(action: .unpin, title: "取消固顶",
                                            icon: "pin.slash", enabled: hasSelection))
        }
        items.append(FavoritesBatchItem(action: .setNote, title: "设置备注",
                                        icon: "note.text", enabled: hasSelection))
        items.append(FavoritesBatchItem(action: .clearNote, title: "清除备注",
                                        icon: "trash", enabled: hasSelection))
        items.append(FavoritesBatchItem(action: .setAlert, title: "设置预警",
                                        icon: "bell", enabled: hasSelection && hasAccount,
                                        reason: hasAccount ? nil : "请先在模拟页创建账户"))
        items.append(FavoritesBatchItem(action: .cancelAlert, title: "取消预警",
                                        icon: "bell.slash", enabled: hasSelection))
        // 全选是「从无到有」的入口：批量条只在当前分组有行时才渲染（空态走列表空态），故恒可用；
        // 已全选时再点为幂等 no-op；取消全选要有选择才有意义。
        // 注意：本方法在批量条 body 内调用，故只用 O(1) 状态（不在此处遍历分组标的 / 行缓存）
        items.append(FavoritesBatchItem(action: .selectAll, title: "全选",
                                        icon: "checkmark.circle", enabled: true))
        items.append(FavoritesBatchItem(action: .deselectAll, title: "取消全选",
                                        icon: "circle", enabled: hasSelection))
        return items
    }

    /// 执行批量动作（动作完成后清空选择并保持编辑态；单个标的失败只记日志、继续处理其余标的）
    func performBatch(_ action: FavoritesBatchAction) {
        switch action {
        case .selectAll:
            // 全选 = 当前列表已显示的行（sortedRows 的 metaID 集合）
            setBatchSelection(Set(sortedRows.map(\.metaID)))
        case .deselectAll:
            setBatchSelection([])

        case .removeFromGroup:
            let gid = currentGroup.id
            if FavoritesStore.isVirtualGroupID(gid) {
                // 虚拟分组无实体可移出：我的自选 / 我的指数 = 取消自选；持仓分组不支持移出（按钮已禁用）
                if !FavoritesStore.isHoldingsGroupID(gid) {
                    for meta in batchSelectedMetas() where fav.isFavorited(meta.id) {
                        fav.toggleFavorite(meta.id)
                    }
                }
            } else {
                for meta in batchSelectedMetas() {
                    fav.removeFromGroup(id: gid, metaID: meta.id)
                }
            }
            finishBatch()

        case .moveToGroup:
            // 目标分组由 confirmationDialog 选择，选完调 performBatchMoveToGroup(_:)
            batchGroupPickerActive = true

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
            batchAlertTarget = BatchAlertTarget(metas: batchSelectedMetas())

        case .cancelAlert:
            for meta in batchSelectedMetas() { Task { await FavoritesAlertKit.cancelAlerts(metaID: meta.id) } }
            finishBatch()
        }
    }

    /// 批量移到分组（用户在选择器里点了目标分组）：加入目标分组 + 从当前分组移除
    func performBatchMoveToGroup(_ target: FavoritesGroup) {
        let gid = currentGroup.id
        for meta in batchSelectedMetas() {
            fav.addToGroup(id: target.id, metaID: meta.id)
            // 当前组为虚拟组（含「全部」/ 自选四项）时没有实体可移除，只做加入
            if !FavoritesStore.isVirtualGroupID(gid) { fav.removeFromGroup(id: gid, metaID: meta.id) }
        }
        finishBatch()
    }

    /// 批量备注落库（弹窗「保存」传文本；「清空」传空串 = 删除 key）
    func applyBatchNote(_ text: String) {
        let metas = batchNoteTarget?.metas ?? []
        for meta in metas { fav.setNote(metaID: meta.id, text: text) }
        finishBatch()
    }

    /// 批量预警创建（弹窗「应用到 N 只」）：对快照标的各建一条同规则 alertOnly 条件单；
    /// 失败原因由 FavoritesAlertKit 记 DebugLogger，不中断其余标的
    func applyBatchAlert(compareUp: Bool, triggerPrice: Double) {
        let metas = batchAlertTarget?.metas ?? []
        finishBatch()
        // 建单校验走引擎（async）；引擎不可用 → 逐条显式失败并记日志，不中断其余标的
        Task { await FavoritesAlertKit.setAlerts(metas: metas, compareUp: compareUp, triggerPrice: triggerPrice) }
    }

    /// 批量固顶 / 取消固顶：按列表当前显示顺序逐个执行（Set 无序，不能按点击顺序）；
    /// 用 `isPinned` 先判方向，保证「固顶」不会把已固顶项反向取消（反之亦然）
    private func setBatchPinned(_ pinned: Bool) {
        let gid = currentGroup.id
        guard !FavoritesStore.isVirtualGroupID(gid) else { return }
        let selected = batchSelection
        for row in sortedRows where selected.contains(row.metaID) {
            if fav.isPinned(groupID: gid, metaID: row.metaID) != pinned {
                fav.togglePin(groupID: gid, metaID: row.metaID)
            }
        }
        finishBatch()
    }

    /// 批量动作收尾：只清空选择、保持编辑态（用户常连续做多组批量动作）
    private func finishBatch() {
        setBatchSelection([])
    }

    // MARK: - 刷新进度回写（同值不写）

    func setRefreshProgress(_ groupID: UUID, done: Int, total: Int) {
        if let p = refreshProgress, p.groupID == groupID, p.done == done, p.total == total { return }
        refreshProgress = (groupID, done, total)
    }

    func clearRefreshProgress(groupID: UUID) {
        guard let p = refreshProgress, p.groupID == groupID else { return }
        refreshProgress = nil
    }
}

// MARK: - 编辑态开关按钮（四档共用：文案「编辑」→「完成」）

/// 编辑态开关（A/B/C/D 四档共用）：统一 IconButton，选中态强调色。
/// 退出编辑态时由 `FavoritesPageModel.toggleEditingMode()` 一并清空多选。
struct FavoritesEditToggleButton: View {
    @ObservedObject var model: FavoritesPageModel

    var body: some View {
        ToolbarIconButton(icon: model.showEditingMode ? "line.3.horizontal.circle.fill" : "line.3.horizontal",
                          label: model.showEditingMode ? "完成编辑" : "编辑",
                          isActive: model.showEditingMode,
                          accessibilityIdentifier: "favorites.edit") {
            model.toggleEditingMode()
        }
    }
}

/// 自选页全局刷新按钮（A/B/C/D 四档共用）：统一 IconButton，忙碌时显示进度圈。
struct FavoritesRefreshButton: View {
    @ObservedObject var model: FavoritesPageModel

    /// 可点条件：当前不在刷新中
    private var tappable: Bool { model.refreshProgress == nil }

    var body: some View {
        ToolbarIconButton(icon: "arrow.clockwise",
                          label: "刷新",
                          isBusy: model.refreshProgress != nil,
                          accessibilityIdentifier: "favorites.refresh") {
            model.refreshCurrentGroup()
        }
        .disabled(!tappable)
        .accessibilityValue(accessibilityValue)
    }

    private var accessibilityValue: String {
        if let p = model.refreshProgress { return "\(p.done)/\(p.total)" }
        return ""
    }
}

// MARK: - 表格主体（吸顶表头 + 数据行 + 冻结列横向滚动 + 下拉刷新 + 空态/加载态）

/// 表格主体：表头 + 数据行 + 冻结列横向滚动 + 下拉刷新 + 空态/加载态。
struct FavoritesTableBody: View {
    @ObservedObject var model: FavoritesPageModel

    var body: some View {
        if model.currentGroup.id == FavoritesStore.comboGroupID {
            FavoritesComboListBody(model: model)
        } else if !model.dbm.isLoaded {
            loadingView
        } else if model.currentItems.isEmpty {
            if model.currentGroup.kind == .formula {
                formulaGroupEmptyState
            } else {
                emptyStateView
            }
        } else {
            VStack(spacing: 0) {
                // 缓存加载进度条（全部就绪后显示 100% 再隐藏）
                if let progress = model.cacheProgress {
                    TableCacheProgressBar(progress: progress)
                }
                // 表头（吸顶，冻结前3列，横向跟随整表滚动）
                QuoteTableHeader(page: .favorites, config: model.colCfg, rowCache: model.rowCache,
                                 frozenCount: model.frozenCount, xOffset: model.hScrollOffset)
                listBody
            }
        }
    }

    @ViewBuilder
    private var listBody: some View {
        // 三类分组（手动 / 公式 /「全部」虚拟组）都可进入编辑态：批量动作按分组类型裁剪可用项
        // （旧行为「公式组切编辑回退只读列表」已修掉）
        if model.showEditingMode {
            FavoritesManualEditingList(model: model)
        } else {
            standardList
        }
    }

    /// 标准只读/点击模式列表（共享表单渲染，只读模型快照）
    private var standardList: some View {
        QuoteTableList(rows: model.tableRows, dividerLeadingInset: 30) { row in
            rowCard(row: row)
        }
        .onAppear { model.ensureTableRows() }
        .simultaneousGesture(model.rowMenuTarget == nil ? model.horizontalDragGesture : nil)
        .refreshable {
            model.refreshCurrentGroup()
        }
    }

    /// 行卡片（标准模式）
    private func rowCard(row: MarketRow) -> some View {
        let meta = row.meta
        // 与改造前一致：点击上下文取当前分组标的快照
        let items = model.currentItems
        return HStack(spacing: 0) {
            // 整行单元格（冻结前3列 + 滚动列）；自选页无需自选高亮，样式与行情页非自选行一致
            MarketTableRow(page: .favorites, mode: .data(meta: meta), config: model.colCfg, rowCache: model.rowCache,
                           onOpen: { m in
                model.detailRouter.open(m, in: items)
            }, frozenCount: model.frozenCount, xOffset: model.hScrollOffset,
                           isPinned: model.fav.isPinned(groupID: model.currentGroup.id, metaID: meta.id))
        }
        .padding(.trailing, 8)
        .frame(height: 45)
        // 长按出操作面板：面板挂在容器层 overlay，**行自身无任何样式改动** ——
        // 不用 .contextMenu（它走 UIContextMenuInteraction 抬升快照管线，会把行换宿主重排，
        // 行内 GeometryReader 实测宽 + 常量列宽 + offset + clipped 会因此列错位 / 被裁）
        .onLongPressGesture(minimumDuration: 0.5) {
            withAnimation(.easeOut(duration: 0.15)) {
                model.openRowMenu(model.menuTarget(for: meta))
            }
        }
        .accessibilityIdentifier("favorites.rowCard")
    }

    /// 空态：按当前分组给对应文案（内置虚拟分组各有专属提示）
    private var emptyStateView: some View {
        let gid = model.currentGroup.id
        let icon: String
        let message: String
        let subtitle: String
        if gid == FavoritesStore.myIndicesGroupID {
            icon = "chart.line.uptrend.xyaxis"
            message = "还没有指数自选"
            subtitle = "在行情页长按指数行即可加自选"
        } else if gid == FavoritesStore.currentPositionsGroupID {
            icon = "briefcase"
            message = "当前没有持仓"
            subtitle = "在模拟页买入后，持仓标的会自动出现在这里"
        } else if gid == FavoritesStore.historicalPositionsGroupID {
            icon = "clock.arrow.circlepath"
            message = "暂无历史持仓"
            subtitle = "清仓后的标的会自动归档到这里"
        } else if gid == FavoritesStore.myStocksGroupID {
            icon = "star.slash"
            message = "还没有自选股"
            subtitle = "在行情页面长按股票行即可加自选，或点击右上角 + 新建分组"
        } else {
            icon = "star.slash"
            message = "此分组暂无股票"
            subtitle = "在行情页面长按股票行即可加自选，或点击右上角 + 新建分组"
        }
        return MarketEmptyStateView(icon: icon, message: message, subtitle: subtitle)
    }

    private var formulaGroupEmptyState: some View {
        let hasMatches = model.currentGroup.cachedMatches != nil
        return EmptyStateView(icon: "function",
                              title: hasMatches ? "暂无符合条件的股票" : "尚未选股",
                              subtitle: hasMatches
                                  ? "可以修改公式阈值或再次刷新查看最新结果"
                                  : "点击右上角「刷新选股」即可按公式计算所有股票的最新一期信号",
                              style: .fullScreen,
                              iconColor: AppColors.accent,
                              actionTitle: "立即刷新选股",
                              actionIcon: "arrow.clockwise",
                              actionFilled: true,
                              action: {
            model.refreshFormulaGroup(id: model.currentGroup.id)
        })
    }

    private var loadingView: some View {
        VStack(spacing: 16) {
            ProgressView()
            Text("自选页面准备中...").foregroundColor(AppColors.textTertiary)
        }
        .frame(maxHeight: .infinity)
    }
}

// MARK: - 编辑态列表（多选 + 拖拽排序 + 底部批量条）

/// 编辑态列表：手动 / 公式 /「全部」三类分组都可进入。
/// - 多选：`List(selection:)`，SelectionValue = `metaID`（Int），行用 `.tag(metaID)`；
///   写入统一走 `model.setBatchSelection`（同值不写）
/// - 拖拽排序：仅手动实体分组提供 `.onMove`（公式组顺序由公式算、「全部」组是虚拟并集）——
///   不提供拖拽手柄，而不是"提供但 no-op"，避免出现拖了没反应的手柄
/// - 行数据取分组**原始顺序**（手动组 = manualMetaIDs 顺序；不走 sortedRows，避免固顶分区 /
///   排序规则打乱拖动语义）
/// - 底部常驻批量条；编辑态不挂横向手势（本就与横滑互斥）
struct FavoritesManualEditingList: View {
    @ObservedObject var model: FavoritesPageModel

    private var gid: UUID { model.currentGroup.id }

    /// 拖拽排序可用性：仅手动实体分组（虚拟分组无实体）
    private var canReorder: Bool {
        model.currentGroup.kind == .manual && !FavoritesStore.isVirtualGroupID(gid)
    }

    /// 编辑态行数据：分组原始顺序
    private var editingItems: [MetaItem] { model.items(groupID: gid) }

    /// 多选绑定：统一经 `setBatchSelection` 写入（同值不写）
    private var selection: Binding<Set<Int>> {
        Binding(get: { model.batchSelection },
                set: { model.setBatchSelection($0) })
    }

    var body: some View {
        VStack(spacing: 0) {
            List(selection: selection) {
                if canReorder {
                    ForEach(editingItems) { meta in
                        editingRow(meta).tag(meta.id)
                    }
                    .onMove { from, to in
                        var items = editingItems
                        items.move(fromOffsets: from, toOffset: to)
                        model.saveManualOrder(groupID: gid, orderedMetaIDs: items.map { $0.id })
                    }
                } else {
                    ForEach(editingItems) { meta in
                        editingRow(meta).tag(meta.id)
                    }
                }
            }
            .listStyle(.plain)
            .environment(\.editMode, .constant(.active))

            // 底部批量条（高度固定；无选择时动作置灰）
            FavoritesBatchBar(model: model)
        }
    }

    /// 编辑态行：与只读态同一套 MarketTableRow + 长按操作面板
    private func editingRow(_ meta: MetaItem) -> some View {
        HStack(spacing: 0) {
            // 自选页内容本身即自选结果，无需再用灰底/红字标记，样式与行情页非自选行一致
            MarketTableRow(page: .favorites, mode: .data(meta: meta), config: model.colCfg, rowCache: model.rowCache,
                           onOpen: { m in
                model.detailRouter.open(m, in: model.items(groupID: gid))
            }, frozenCount: model.frozenCount, xOffset: model.hScrollOffset,
                           isPinned: model.fav.isPinned(groupID: gid, metaID: meta.id))
            // 长按出同一套操作面板（该列表的「从该分组移除」并入面板项）
            .onLongPressGesture(minimumDuration: 0.5) {
                withAnimation(.easeOut(duration: 0.15)) {
                    model.openRowMenu(model.menuTarget(for: meta))
                }
            }
        }
        .accessibilityIdentifier("favorites.rowCard")
    }
}

// MARK: - 浮层（列配置 / 管理分组 / 新建分组 / 公式编辑 / 加入分组 / 长按面板 / 备注 / 预警）

/// 自选页呈现层：挂在容器层，四档布局共用。
/// - 长按操作面板 / 备注弹窗 / 预警弹窗 / 批量备注弹窗（容器层 overlay，四档共用同一套）
/// - 批量「移到分组」选择器（confirmationDialog，沿用项目既有选择器规范）
/// - 行情表设置面板 sheet
/// - 管理分组 sheet
/// - 新建分组 sheet
/// - 公式分组编辑 sheet
/// - 加入分组 sheet
struct FavoritesSheets: ViewModifier {
    @ObservedObject var model: FavoritesPageModel

    func body(content: Content) -> some View {
        content
            // 长按面板 / 备注 / 预警：容器层 overlay（行内零改动，长按前后行几何逐值不变）
            .overlay { rowMenuLayers }
            // 批量「移到分组」：目标分组用 confirmationDialog 选（选择器统一规范，不用 Menu）
            .confirmationDialog("移到分组", isPresented: $model.batchGroupPickerActive,
                                titleVisibility: .visible) {
                ForEach(model.fav.groups.filter { $0.kind == .manual }) { g in
                    Button(g.name) { model.performBatchMoveToGroup(g) }
                }
                Button("取消", role: .cancel) { }
            }
            .sheet(isPresented: $model.showColumnPanel) {
                MarketColumnConfigPanel(page: .favorites, configStore: model.colCfg)
            }
            .sheet(isPresented: $model.showManageSheet) {
                FavManageSheet(fav: model.fav)
            }
            .sheet(isPresented: $model.showAddSheet) {
                FavAddGroupSheet(fav: model.fav)
            }
            .sheet(item: Binding(
                get: { model.formulaEditorTarget.map(IdentifiableGroup.init) },
                set: { model.formulaEditorTarget = $0?.group }
            )) { wrap in
                FavFormulaEditorSheet(group: wrap.group, fav: model.fav)
            }
            .sheet(item: Binding(
                get: { model.addGroupTarget.map(FavIdentifiableMeta.init) },
                set: { model.addGroupTarget = $0?.meta }
            )) { wrap in
                AddToGroupSheet(meta: wrap.meta, fav: model.fav)
            }
    }

    @ViewBuilder
    private var rowMenuLayers: some View {
        if let target = model.rowMenuTarget {
            DismissibleOverlayCard(onDismiss: { closeRowMenu() }) {
                FavoritesRowMenuPanel(title: target.meta.name,
                                      subtitle: target.meta.displayCode,
                                      items: model.rowMenuItems(for: target,
                                                                includeRemoveFromGroup: model.isManualEditingList,
                                                                includeBatchEdit: !model.showEditingMode),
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
        if let target = model.batchNoteTarget, let first = target.metas.first {
            DismissibleOverlayCard(onDismiss: { closeBatchNote() }) {
                FavoritesNoteSheet(meta: first,
                                   initialText: "",
                                   titleOverride: "批量备注 · \(target.count) 只",
                                   onSave: { text in
                                       model.applyBatchNote(text)
                                       closeBatchNote()
                                   },
                                   onClear: {
                                       // 批量「清空」= 删除这批标的的备注 key
                                       model.applyBatchNote("")
                                       closeBatchNote()
                                   },
                                   onCancel: { closeBatchNote() })
            }
        }
        if let target = model.batchAlertTarget {
            DismissibleOverlayCard(onDismiss: { closeBatchAlert() }) {
                FavoritesBatchAlertSheet(metas: target.metas,
                                         onApply: { compareUp, price in
                                             closeBatchAlert()
                                             model.applyBatchAlert(compareUp: compareUp,
                                                                   triggerPrice: price)
                                         },
                                         onCancel: { closeBatchAlert() })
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

    private func closeBatchNote() {
        guard model.batchNoteTarget != nil else { return }
        withAnimation(.easeOut(duration: 0.15)) { model.batchNoteTarget = nil }
    }

    private func closeBatchAlert() {
        guard model.batchAlertTarget != nil else { return }
        withAnimation(.easeOut(duration: 0.15)) { model.batchAlertTarget = nil }
    }
}

extension View {
    /// 挂载自选页全部呈现层（四档布局共用）
    func favoritesSheets(model: FavoritesPageModel) -> some View {
        modifier(FavoritesSheets(model: model))
    }
}
