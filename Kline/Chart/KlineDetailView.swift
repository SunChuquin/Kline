//
//  KlineDetailView.swift
//  Kline
//
//  Created by 孙楚昆 on 2026/8/5.
//

import SwiftUI
import Combine
import UIKit

/// 顶部第一行工具栏高度（供可拖分隔线覆盖层的起始偏移对齐）
struct TopBarHeightPreferenceKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = nextValue()
    }
}

/// 全局详情页路由：在根视图以全屏 overlay 呈现 K 线详情，避免 fullScreenCover 偶发白屏
final class DetailRouter: ObservableObject {
    static let shared = DetailRouter()
    @Published var item: MetaItem? = nil
    /// 普通标的列表导航上下文（来源分组快照，滑动不跨分组）
    @Published var navItems: [MetaItem] = []
    @Published var navIndex: Int = 0
    /// 标的组合导航上下文（来源「标的组合」分组快照，滑动不跨分组）
    @Published var activeCombo: ChartCombo? = nil
    @Published var navCombos: [ChartCombo] = []
    @Published var comboIndex: Int = 0

    /// 滑动切换的页面目标
    enum Page {
        case meta(MetaItem)
        case combo(ChartCombo)
    }

    /// 从列表打开普通标的：记录候选列表与当前位置（滑动限定在该列表内，不跨分组）
    func open(_ item: MetaItem, in list: [MetaItem]) {
        activeCombo = nil
        navCombos = []
        comboIndex = 0
        navItems = list
        navIndex = list.firstIndex(where: { $0.id == item.id }) ?? 0
        self.item = item
    }

    /// 从「标的组合」列表打开组合：记录组合列表与当前位置
    func openCombo(_ combo: ChartCombo, in list: [ChartCombo]) {
        navItems = []
        navIndex = 0
        navCombos = list
        comboIndex = list.firstIndex(where: { $0.id == combo.id }) ?? 0
        activeCombo = combo
        item = combo.views.first.map(Self.metaItem(for:))
    }

    /// 直接选中某标的（搜索切换）：退出组合模式，同步 item 与 navIndex
    func select(_ next: MetaItem) {
        activeCombo = nil
        navCombos = []
        item = next
        if let i = navItems.firstIndex(where: { $0.id == next.id }) {
            navIndex = i
        }
    }

    /// 某方向是否还有同分组内的上一个 / 下一个页面
    func canMovePage(_ dir: Int) -> Bool {
        if !navCombos.isEmpty {
            let t = comboIndex + dir
            return t >= 0 && t < navCombos.count
        }
        let t = navIndex + dir
        return t >= 0 && t < navItems.count
    }

    /// 查看某方向相邻页面（不移动当前下标；供轮播卡片的左右邻卡预渲染）
    func peekPage(_ dir: Int) -> Page? {
        if !navCombos.isEmpty {
            let t = comboIndex + dir
            guard t >= 0, t < navCombos.count else { return nil }
            return .combo(navCombos[t])
        }
        let t = navIndex + dir
        guard t >= 0, t < navItems.count else { return nil }
        return .meta(navItems[t])
    }

    /// 同分组内切换页面（dir = -1 上一个 / +1 下一个）；越界返回 nil（不跨分组）
    @discardableResult
    func movePage(_ dir: Int) -> Page? {
        if !navCombos.isEmpty {
            let t = comboIndex + dir
            guard t >= 0, t < navCombos.count else { return nil }
            comboIndex = t
            let combo = navCombos[t]
            activeCombo = combo
            item = combo.views.first.map(Self.metaItem(for:))
            return .combo(combo)
        }
        let t = navIndex + dir
        guard t >= 0, t < navItems.count else { return nil }
        navIndex = t
        activeCombo = nil
        let next = navItems[t]
        item = next
        return .meta(next)
    }

    /// 关闭详情页并清除导航上下文
    func close() {
        item = nil
        activeCombo = nil
        navCombos = []
        navItems = []
        navIndex = 0
        comboIndex = 0
    }

    /// 由组合视图配置解析对应 MetaItem（优先主库，缺失时用组合保存的字段构造兜底）
    static func metaItem(for view: LinkedViewConfig) -> MetaItem {
        if let hit = DatabaseManager.shared.metaList.first(where: { $0.id == view.metaID }) {
            return hit
        }
        return MetaItem(id: view.metaID, file: "", code: view.code,
                        name: view.name, type: view.type, firstDate: nil, lastDate: nil)
    }
}

// MARK: - 副图两侧轻点切换（已移除左右滑动切换）

/// 副图两侧轻点切换控制器：所有副图（含联动多图各列、钻取单图）共用同一个实例，
/// 轻点屏幕左半区瞬间切换上一个标的，右半区瞬间切换下一个标的（不跨分组由 canMove 约束）。
/// 左右滑动切换卡片的跟手位移/吸附逻辑已删除，副图拖动不再触发任何切换。
final class KlineCardSwitchController: ObservableObject {
    /// 稳定坐标系名：挂在 KlineDetailView 顶层，用于换算整屏中线与轻点 x 坐标
    static let coordinateName = "klineDetailCardSpace"

    /// 方向是否允许切换（dir: -1 上一个 / +1 下一个）
    var canMove: ((Int) -> Bool)?
    /// 切换回调（由 KlineDetailView 执行实际换页）
    var onSwitch: ((Int) -> Void)?
    /// 目标方向邻卡是否已预渲染就绪（数据已写入共享槽、图表已挂载）
    var neighborReady: ((Int) -> Bool)?
    /// 预览帧回调：设置 previewOffset 的同一事务里调用，供外层把顶部标题同步切到目标页
    var onPreviewSwitch: ((Int) -> Void)?
    /// 预览取消（reset）回调：清空预览标题
    var onPreviewCancel: (() -> Void)?
    /// 锁定切换（指标试算期间锁定当前标的）
    var isLocked: Bool = false

    /// 预览位移：0 = 显示当前页；±pageWidth = 先把已预渲染好的邻卡瞬时铺到视口
    @Published var previewOffset: CGFloat = 0

    private var isProcessing = false
    private var pendingDirections: [Int] = []
    private var generation = 0
    private let previewDelay: TimeInterval = 0.03
    private let neighborWaitTimeout: TimeInterval = 0.8
    private let neighborPollInterval: TimeInterval = 0.025

    /// 副图整体区域轻点：以整屏中线为界，左半区切换上一个，右半区切换下一个。
    /// 若邻卡已预渲染：先把邻卡瞬时显示出来（无动画），等一帧后重建可交互当前页，
    /// 重建阻塞期间屏幕保持邻卡画面而不是黑屏；连续点击会排队，等新邻页就绪后依次切换。
    func handleSubAreaTap(atX x: CGFloat, pageWidth: CGFloat) {
        let dir: Int = x < pageWidth / 2 ? -1 : 1
        switchProbe("controller.tap x=\(String(format: "%.0f", x)) pageW=\(String(format: "%.0f", pageWidth)) dir=\(dir) locked=\(isLocked) canMove=\(canMove?(dir) ?? false) processing=\(isProcessing) pending=\(pendingDirections.count)")
        guard !isLocked, pageWidth > 1 else { return }
        guard canMove?(dir) ?? false else { return }
        pendingDirections.append(dir)
        if !isProcessing { processNext(pageWidth: pageWidth) }
    }

    private func processNext(pageWidth: CGFloat) {
        guard !isLocked, !isProcessing, !pendingDirections.isEmpty else { return }
        let dir = pendingDirections.removeFirst()
        guard canMove?(dir) ?? false else {
            switchProbe("controller.next skip dir=\(dir) canMove=false pending=\(pendingDirections.count)")
            if !pendingDirections.isEmpty {
                DispatchQueue.main.async { [weak self] in self?.processNext(pageWidth: pageWidth) }
            }
            return
        }
        isProcessing = true
        let gen = generation
        let t0 = CFAbsoluteTimeGetCurrent()
        let ready = neighborReady?(dir) ?? false
        switchProbe("controller.next dir=\(dir) gen=\(gen) neighborReady=\(ready) pending=\(pendingDirections.count)")
        if ready {
            performPreviewSwitch(dir: dir, pageWidth: pageWidth, gen: gen)
        } else {
            waitNeighborReady(dir: dir, deadline: Date().addingTimeInterval(neighborWaitTimeout),
                              gen: gen, pageWidth: pageWidth, startedAt: t0)
        }
    }

    private func waitNeighborReady(dir: Int, deadline: Date, gen: Int, pageWidth: CGFloat,
                                   startedAt: CFAbsoluteTime, polls: Int = 0) {
        DispatchQueue.main.asyncAfter(deadline: .now() + neighborPollInterval) { [weak self] in
            guard let self, self.generation == gen else { return }
            if self.isLocked {
                switchProbe("controller.wait dir=\(dir) gen=\(gen) aborted=locked elapsed=\(probeMs(startedAt))ms polls=\(polls)")
                self.finishStep(pageWidth: pageWidth)
                return
            }
            if self.neighborReady?(dir) ?? false {
                switchProbe("controller.wait dir=\(dir) gen=\(gen) ready=true elapsed=\(probeMs(startedAt))ms polls=\(polls + 1)")
                self.performPreviewSwitch(dir: dir, pageWidth: pageWidth, gen: gen)
            } else if Date() < deadline {
                self.waitNeighborReady(dir: dir, deadline: deadline, gen: gen, pageWidth: pageWidth,
                                       startedAt: startedAt, polls: polls + 1)
            } else {
                switchProbe("controller.wait dir=\(dir) gen=\(gen) timeout elapsed=\(probeMs(startedAt))ms polls=\(polls + 1) → directSwitch")
                self.performDirectSwitch(dir: dir, gen: gen)
                self.finishStep(pageWidth: pageWidth)
            }
        }
    }

    private func performPreviewSwitch(dir: Int, pageWidth: CGFloat, gen: Int) {
        let tSched = CFAbsoluteTimeGetCurrent()
        var t = Transaction()
        t.disablesAnimations = true
        withTransaction(t) {
            previewOffset = dir > 0 ? -pageWidth : pageWidth
            // 预览帧同时通知外层切换顶部标题，避免当前页重建阻塞期间标题仍停留在旧标的
            onPreviewSwitch?(dir)
        }
        switchProbe("controller.preview dir=\(dir) gen=\(gen) offset=\(String(format: "%.0f", previewOffset)) wait=\(previewDelay * 1000)ms")
        DispatchQueue.main.asyncAfter(deadline: .now() + previewDelay) { [weak self] in
            guard let self, self.generation == gen else { return }
            let drift = (CFAbsoluteTimeGetCurrent() - tSched) * 1000 - previewDelay * 1000
            switchProbe("controller.previewTimerFired dir=\(dir) gen=\(gen) drift=\(String(format: "%.1f", drift))ms（主线程阻塞指示）")
            self.performDirectSwitch(dir: dir, gen: gen)
            self.finishStep(pageWidth: pageWidth)
        }
    }

    private func performDirectSwitch(dir: Int, gen: Int) {
        guard generation == gen else { return }
        let t0 = CFAbsoluteTimeGetCurrent()
        var t = Transaction()
        t.disablesAnimations = true
        withTransaction(t) {
            onSwitch?(dir)
            previewOffset = 0
        }
        switchProbe("controller.switch dir=\(dir) gen=\(gen) onSwitch+offset elapsed=\(probeMs(t0))ms")
    }

    private func finishStep(pageWidth: CGFloat) {
        isProcessing = false
        guard !pendingDirections.isEmpty, !isLocked else { return }
        switchProbe("controller.finish pending=\(pendingDirections.count) nextDelay=40ms")
        let tSched = CFAbsoluteTimeGetCurrent()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.04) { [weak self] in
            let drift = (CFAbsoluteTimeGetCurrent() - tSched) * 1000 - 40
            switchProbe("controller.finishTimerFired drift=\(String(format: "%.1f", drift))ms")
            self?.processNext(pageWidth: pageWidth)
        }
    }

    /// 页面关闭/锁定/切换其它入口时复位
    func reset() {
        switchProbe("controller.reset gen=\(generation) pending=\(pendingDirections.count) processing=\(isProcessing) offset=\(String(format: "%.0f", previewOffset))")
        generation += 1
        isProcessing = false
        pendingDirections.removeAll()
        var t = Transaction()
        t.disablesAnimations = true
        withTransaction(t) {
            previewOffset = 0
            onPreviewCancel?()
        }
    }
}

/// 轻点切换宿主：当前页 + 预渲染的左右邻卡并排摆放；平时显示当前页，
/// 点击时由 controller.previewOffset 瞬时把已渲染好的邻卡铺到视口，避免重建当前页期间黑屏。
private struct KlineCardCarouselHost: View {
    @ObservedObject var controller: KlineCardSwitchController
    let current: AnyView
    let prev: AnyView?
    let next: AnyView?

    var body: some View {
        GeometryReader { geo in
            let w = max(1, geo.size.width)
            let h = max(1, geo.size.height)
            ZStack(alignment: .topLeading) {
                if let prev {
                    prev
                        .frame(width: w, height: h, alignment: .topLeading)
                        // 每页先按页面宽度裁剪再平移：当前页被平移到屏幕外时，
                        // 其内部最右侧视图溢出的指标信息栏不会露到屏幕内（切标闪烁）
                        .clipped()
                        .offset(x: -w + controller.previewOffset)
                }
                if let next {
                    next
                        .frame(width: w, height: h, alignment: .topLeading)
                        .clipped()
                        .offset(x: w + controller.previewOffset)
                }
                current
                    .frame(width: w, height: h, alignment: .topLeading)
                    .clipped()
                    .offset(x: controller.previewOffset)
            }
            .frame(width: w, height: h, alignment: .topLeading)
            .clipped()
        }
    }
}

// MARK: - 相邻标的轻量数据预取（仅预取数据/缓存，不再渲染邻卡图表）

/// 一张相邻页的描述（由当前显示模式与导航目标推导）
private struct KlineCardPage {
    let id: String
    let meta: MetaItem
    let views: [LinkedViewConfig]
    let isLinked: Bool
    /// 钻取单图：保持的周期
    let drillPeriod: KlinePeriod?
    /// 普通单图：当前设置周期
    let singlePeriod: KlinePeriod?
    /// 联动 tile 数据槽 owner（普通标的 = meta.id；组合 = 组合稳定负 ID）
    let ownerID: Int
}

/// 单图预取缓存：相邻标的的 series 供切换后的当前钻取页直接复用，避免切换瞬间闪加载态。
@MainActor
private enum KlineNeighborSeriesCache {
    private static var cache: [String: ChartSeries] = [:]

    private static func key(_ metaID: Int, _ period: KlinePeriod) -> String {
        "\(metaID)-\(period.rawValue)"
    }

    static func get(metaID: Int, period: KlinePeriod) -> ChartSeries? {
        cache[key(metaID, period)]
    }

    static func set(metaID: Int, period: KlinePeriod, series: ChartSeries) {
        if cache.count > 32 { cache.removeAll() }
        cache[key(metaID, period)] = series
    }

    static func removeAll() {
        cache.removeAll()
    }
}

/// 相邻页轻量数据预取器：只预取 DB series 与指标缓存到共享槽/内存 LRU，
/// 不再渲染任何邻卡图表（左右滑动切换已删除，点击两侧切换时直接复用预取结果）。
private struct KlineNeighborDataPrewarmer: View {
    let prev: KlineCardPage?
    let next: KlineCardPage?
    @ObservedObject private var db = DatabaseManager.shared

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .allowsHitTesting(false)
            .onAppear { preload() }
            .onChange(of: pageKey) { _ in preload() }
            .onChange(of: db.isLoaded) { loaded in
                if loaded { preload() }
            }
            .onChange(of: db.dataVersion) { _ in
                // 增量库内容变化：作废相邻页旧缓存后重新预取
                invalidatePage(prev)
                invalidatePage(next)
                KlineNeighborSeriesCache.removeAll()
                preload()
            }
    }

    private var pageKey: String {
        func desc(_ p: KlineCardPage?) -> String {
            guard let p else { return "-" }
            let views = p.views.map { "\($0.metaID)-\($0.period.rawValue)" }.joined(separator: ",")
            return "\(p.id):\(p.ownerID):\(p.isLinked):\(p.meta.id):\(views):\(p.drillPeriod?.rawValue ?? "-"):\(p.singlePeriod?.rawValue ?? "-")"
        }
        return desc(prev) + "|" + desc(next)
    }

    private func preload() {
        guard db.isLoaded else { return }
        switchProbe("prewarmer.preload prev=\(prev?.id ?? "-") next=\(next?.id ?? "-")")
        if let prev { preloadPage(prev) }
        if let next { preloadPage(next) }
    }

    private func preloadPage(_ page: KlineCardPage) {
        if page.isLinked {
            for v in page.views { preloadLinkedTile(page: page, view: v) }
        } else {
            let period = page.drillPeriod ?? page.singlePeriod ?? ChartConfigStore.shared.selectedPeriod
            preloadSingle(meta: page.meta, period: period)
        }
    }

    private func preloadLinkedTile(page: KlineCardPage, view: LinkedViewConfig) {
        let store = LinkedViewStore.shared
        let slot = store.slot(ownerMetaID: page.ownerID, tileIndex: view.index)
        if slot.loadedMetaID == view.metaID, slot.loadedPeriod == view.period,
           slot.series != nil, !slot.isLoading {
            return
        }
        guard store.tryBeginFlight(ownerMetaID: page.ownerID, tileIndex: view.index,
                                   metaID: view.metaID, period: view.period) else {
            switchProbe("prewarmer.linked skip(inFlight) owner=\(page.ownerID) tile=\(view.index) target=\(view.metaID)/\(view.period.rawValue)")
            return
        }
        let owner = page.ownerID
        let idx = view.index
        let metaID = view.metaID
        let period = view.period
        let tStart = CFAbsoluteTimeGetCurrent()
        DispatchQueue.global(qos: .userInitiated).async {
            let tDB = CFAbsoluteTimeGetCurrent()
            let rows = DatabaseManager.shared.fetchBars(metaId: metaID, period: period)
            let dbMs = probeMs(tDB)
            DispatchQueue.main.async {
                let s = store.slot(ownerMetaID: owner, tileIndex: idx)
                guard s.inFlightMetaID == metaID, s.inFlightPeriod == period else {
                    switchProbe("prewarmer.linked drop(过期) owner=\(owner) tile=\(idx) target=\(metaID)/\(period.rawValue) rows=\(rows.count) db=\(dbMs)ms")
                    return
                }
                let tCommit = CFAbsoluteTimeGetCurrent()
                if rows.isEmpty {
                    store.commitSlot(ownerMetaID: owner, tileIndex: idx,
                                     metaID: metaID, period: period, series: nil, isLoading: false)
                } else {
                    let series = ChartSeries(data: rows)
                    store.commitSlot(ownerMetaID: owner, tileIndex: idx,
                                     metaID: metaID, period: period, series: series, isLoading: false)
                    KlineChartView.verifyPeriodSignature(series: series, declared: period, metaId: metaID)
                }
                let commitMs = probeMs(tCommit)
                let tPre = CFAbsoluteTimeGetCurrent()
                ChartCacheStore.shared.prewarm(metaId: metaID, periods: KlinePeriod.allCases)
                switchProbe("prewarmer.linked done owner=\(owner) tile=\(idx) meta=\(metaID) period=\(period.rawValue) rows=\(rows.count) db=\(dbMs)ms commit=\(commitMs)ms prewarm=\(probeMs(tPre))ms total=\(probeMs(tStart))ms")
            }
        }
    }

    private func preloadSingle(meta: MetaItem, period: KlinePeriod) {
        let metaID = meta.id
        if KlineNeighborSeriesCache.get(metaID: metaID, period: period) != nil {
            let t0 = CFAbsoluteTimeGetCurrent()
            ChartCacheStore.shared.prewarm(metaId: metaID, periods: KlinePeriod.allCases)
            switchProbe("prewarmer.single cacheHit meta=\(metaID) period=\(period.rawValue) prewarm=\(probeMs(t0))ms")
            return
        }
        let tStart = CFAbsoluteTimeGetCurrent()
        DispatchQueue.global(qos: .userInitiated).async {
            let tDB = CFAbsoluteTimeGetCurrent()
            let rows = DatabaseManager.shared.fetchBars(metaId: metaID, period: period)
            let dbMs = probeMs(tDB)
            guard !rows.isEmpty else {
                switchProbe("prewarmer.single empty meta=\(metaID) period=\(period.rawValue) db=\(dbMs)ms")
                return
            }
            let series = ChartSeries(data: rows)
            DispatchQueue.main.async {
                KlineNeighborSeriesCache.set(metaID: metaID, period: period, series: series)
                let tPre = CFAbsoluteTimeGetCurrent()
                ChartCacheStore.shared.prewarm(metaId: metaID, periods: KlinePeriod.allCases)
                switchProbe("prewarmer.single done meta=\(metaID) period=\(period.rawValue) rows=\(rows.count) db=\(dbMs)ms prewarm=\(probeMs(tPre))ms total=\(probeMs(tStart))ms")
            }
        }
    }

    private func invalidatePage(_ page: KlineCardPage?) {
        guard let page, page.isLinked else { return }
        for v in page.views {
            LinkedViewStore.shared.commitSlot(ownerMetaID: page.ownerID, tileIndex: v.index,
                                              metaID: v.metaID, period: v.period,
                                              series: nil, isLoading: false)
        }
    }
}

/// 邻卡：与当前页同构的只读图表卡片（联动多图 / 单图），供点击切换前预先实例化并渲染。
private struct KlineNeighborCard: View {
    let page: KlineCardPage
    let showsInfoBar: Bool
    /// 是否显示副图二 🔍 搜索按钮（与当前页条件一致，避免切换预览时按钮消失再出现造成闪烁）
    let allowsSearch: Bool
    let tradeSignalsForMeta: (Int) -> [Int: SimTradeSignal]

    @ObservedObject private var config = ChartConfigStore.shared
    @State private var portals: [MainLegendPortal]
    @State private var dummyLinkSync = DualLinkSync()
    @State private var dummyToken = UUID()

    init(page: KlineCardPage, showsInfoBar: Bool, allowsSearch: Bool,
         tradeSignalsForMeta: @escaping (Int) -> [Int: SimTradeSignal]) {
        self.page = page
        self.showsInfoBar = showsInfoBar
        self.allowsSearch = allowsSearch
        self.tradeSignalsForMeta = tradeSignalsForMeta
        let count = max(1, page.views.count)
        _portals = State(initialValue: (0..<count).map { _ in MainLegendPortal(hideInChart: true) })
    }

    var body: some View {
        Group {
            if page.isLinked {
                linkedBody
            } else {
                singleBody
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(AppColors.pageBackground)
        // 邻卡内部指标信息栏（fixedSize 横向内容）可能超出单格宽度；裁剪掉溢出部分，
        // 避免点击切换预览时看到最右侧视图图例溢出到相邻页/屏幕的内容。
        .clipped()
        .allowsHitTesting(false)
        .onAppear { switchProbe("neighborCard appear id=\(page.id) linked=\(page.isLinked) views=\(page.views.count)") }
        .onDisappear { switchProbe("neighborCard disappear id=\(page.id)") }
        // 注意：不要在这里加 .drawingGroup()。
        // 实测 iPad mini 4（A8 / iOS 15）上 Canvas 放进 drawingGroup 后，主图与部分副图
        // 会被替换成黄底红色禁止符号占位（邻卡预览期间整片异常），去掉后恢复正常渲染。
    }

    private var linkedBody: some View {
        VStack(spacing: 0) {
            if showsInfoBar { infoBar }
            linkedArea
        }
    }

    private var infoBar: some View {
        let views = page.views
        let count = max(views.count, 1)
        let dividers = config.dualDividers(for: count)
        let bounds = [0.0] + dividers + [1.0]
        return GeometryReader { geo in
            let width = geo.size.width
            HStack(spacing: 0) {
                ForEach(Array(views.enumerated()), id: \.element.index) { i, v in
                    let cellW = CGFloat(bounds[i + 1] - bounds[i]) * width
                    let portal = portals[min(i, portals.count - 1)]
                    LinkedInfoCell(portal: portal,
                                   name: v.name,
                                   code: v.displayCode,
                                   isModified: false,
                                   onReset: {},
                                   resetID: "neighbor.reset.\(v.index)",
                                   zoomID: "neighbor.zoom.\(v.index)",
                                   onDrillIn: {},
                                   onFitRange: nil,
                                   fitID: "neighbor.fit.\(v.index)")
                        .frame(width: cellW, height: 22, alignment: .leading)
                }
            }
            .frame(width: width, height: 22, alignment: .leading)
            .overlay(alignment: .topLeading) {
                if count >= 2 {
                    ForEach(1..<count, id: \.self) { i in
                        Rectangle()
                            .fill(AppColors.textTertiary.opacity(0.5))
                            .frame(width: 1, height: 22)
                            .position(x: CGFloat(bounds[i]) * width, y: 11)
                    }
                }
            }
            .clipped()
        }
        .frame(height: 22)
        .background(AppColors.pageBackground)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(AppColors.textTertiary.opacity(0.3))
                .frame(height: 0.5)
        }
    }

    private var linkedArea: some View {
        GeometryReader { geo in
            let views = page.views
            let count = max(views.count, 1)
            let dividers = config.dualDividers(for: count)
            let bounds = [0.0] + dividers + [1.0]
            ZStack(alignment: .topLeading) {
                HStack(spacing: 0) {
                    ForEach(Array(views.enumerated()), id: \.element.index) { i, v in
                        let cellW = CGFloat(bounds[i + 1] - bounds[i]) * geo.size.width
                        let portal = portals[min(i, portals.count - 1)]
                        LinkedKlineTile(view: v,
                                        ownerMetaID: page.ownerID,
                                        linkAutoCenter: false,
                                        suppressCrosshair: true,
                                        cursorLinkEnabled: false,
                                        cursorClearToken: dummyToken,
                                        mainLegendPortal: portal,
                                        sharedLinkSync: dummyLinkSync,
                                        trainingMaxDate: nil,
                                        trainingSignalMarks: [:],
                                        trainingStartDate: nil,
                                        tradeSignals: tradeSignalsForMeta(v.metaID),
                                        rangeLinkEnabled: false,
                                        isRangeBaseTile: false,
                                        allowsSearch: allowsSearch,
                                        cardSwitch: nil,
                                        cardSwitchPageWidth: 0,
                                        onSelectMainMeta: nil,
                                        showCustomEditor: .constant(false),
                                        showSystemEditor: .constant(false),
                                        editorOwnerIndex: .constant(nil),
                                        onCursorChange: { _ in },
                                        pinEnabled: .constant(false))
                            .frame(width: cellW, height: geo.size.height, alignment: .topLeading)
                            .clipped()
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                ForEach(dividers.indices, id: \.self) { i in
                    Rectangle()
                        .fill(AppColors.textTertiary.opacity(0.5))
                        .frame(width: 1, height: geo.size.height)
                        .position(x: geo.size.width * CGFloat(dividers[i]),
                                  y: geo.size.height / 2)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var singleBody: some View {
        KlineNeighborSingleChart(meta: page.meta,
                                 period: page.drillPeriod ?? page.singlePeriod ?? config.selectedPeriod,
                                 tradeSignals: tradeSignalsForMeta(page.meta.id),
                                 showSearchButton: allowsSearch)
    }
}

/// 单图邻卡：异步加载目标 (标的, 周期) 数据后渲染只读 KlineChartView，写入共享缓存供切换后复用
private struct KlineNeighborSingleChart: View {
    let meta: MetaItem
    let period: KlinePeriod
    let tradeSignals: [Int: SimTradeSignal]
    let showSearchButton: Bool

    @ObservedObject private var db = DatabaseManager.shared
    @ObservedObject private var config = ChartConfigStore.shared
    @State private var series: ChartSeries? = nil
    @State private var loading = true
    @State private var dummyLinkSync = DualLinkSync()

    var body: some View {
        ZStack {
            AppColors.pageBackground
            if loading {
                ProgressView()
                    .progressViewStyle(CircularProgressViewStyle(tint: AppColors.textTertiary))
            } else if let series {
                KlineChartView(series: series,
                               chartStyle: $config.chartStyle,
                               displaySettings: $config.displaySettings,
                               metaId: meta.id,
                               period: period,
                               // 邻卡使用隔离副图模型，避免改写当前钻取页共享的副图曲线
                               isolatedSubs: true,
                               cursorLinkEnabled: false,
                               pinEnabled: .constant(false),
                               suppressCrosshair: true,
                               showSubTwoSearchButton: showSearchButton,
                               linkSync: dummyLinkSync,
                               initialVisibleCount: config.visibleCount(for: period))
                    .clipped()
                    .allowsHitTesting(false)
            } else {
                VStack(spacing: 12) {
                    Image(systemName: "chart.bar.xaxis")
                        .font(.system(size: 36))
                        .foregroundColor(AppColors.textTertiary.opacity(0.5))
                    Text("暂无K线数据")
                        .font(.system(size: 12))
                        .foregroundColor(AppColors.textTertiary)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear { load() }
        .onChange(of: period) { _ in load() }
        .onChange(of: meta.id) { _ in load() }
        .onChange(of: db.isLoaded) { loaded in
            if loaded { load() }
        }
    }

    private func load() {
        guard db.isLoaded else {
            loading = true
            return
        }
        let metaID = meta.id
        let targetPeriod = period
        if let cached = KlineNeighborSeriesCache.get(metaID: metaID, period: targetPeriod) {
            switchProbe("neighborSingle load cacheHit meta=\(metaID) period=\(targetPeriod.rawValue) rows=\(cached.sorted.count)")
            series = cached
            loading = false
            return
        }
        loading = true
        let tStart = CFAbsoluteTimeGetCurrent()
        DispatchQueue.global(qos: .userInitiated).async {
            let tDB = CFAbsoluteTimeGetCurrent()
            let rows = db.fetchBars(metaId: metaID, period: targetPeriod)
            let dbMs = probeMs(tDB)
            let loaded = rows.isEmpty ? nil : ChartSeries(data: rows)
            DispatchQueue.main.async {
                guard meta.id == metaID, self.period == targetPeriod else { return }
                self.series = loaded
                self.loading = false
                if let loaded {
                    KlineNeighborSeriesCache.set(metaID: metaID, period: targetPeriod, series: loaded)
                }
                switchProbe("neighborSingle load done meta=\(metaID) period=\(targetPeriod.rawValue) rows=\(rows.count) db=\(dbMs)ms total=\(probeMs(tStart))ms")
            }
        }
    }
}

/// 多周期联动范围框的共享逻辑时间范围（起止日期，YYYYMMDD，含首尾）。
/// 所有视图共用同一份；主图视口与单视图十字光标不经过它。
struct LinkedRangeSelection: Equatable {
    var startDate: Int
    var endDate: Int
}

/// 多视图联动同步对象：联动多图中的 2~4 个 K 线图通过它按日期（YYYYMMDD 整数）同步十字光标。
/// 所有视图共用同一个实例（KlineDetailView.linkSync → LinkedKlineTile.sharedLinkSync）。
final class DualLinkSync: ObservableObject {
    /// 当前联动光标所指K线的日期（nil = 无活动联动光标）：来源视图 publish、其余视图 onChange 接收
    @Published var cursorDate: Int? = nil
    /// 多周期联动范围框：所有视图共享同一段逻辑时间范围；nil = 未开启/未初始化。
    /// 只有范围框的左右边界由它驱动，主图视口与单视图光标不经过这里。
    @Published var rangeSelection: LinkedRangeSelection? = nil
    /// 【遗留字段】早期「左周线 / 右月线」双视图不对称联动时，标记 cursorDate 是否由右侧用户操作
    /// 产生、左视图据此决定是否居中。当前对称联动下所有视图一律居中，该字段已无读写方，仅保留定义。
    var lastCursorFromRightUser = false
    /// 产生当前 cursorDate 的「来源窗口期」：由来源视图在 publish 时写入。
    /// 更小周期视图据此用两根竖轴框出来源周期K线覆盖的时间范围（无需十字光标）。
    var sourcePeriod: KlinePeriod = .weekly
    /// 来源视图的完整日期序列（升序，YYYYMMDD）：自动播放据此按「光标所在视图的周期」逐根推进。
    /// 由来源视图 publishLinkCursor 时写入；非 @Published（避免每次光标移动触发整页重绘）。
    var sourceDates: [Int] = []
    @Published var sourceRange: (Int, Int)? = nil
    /// 当前联动光标会话的来源视图下标（= 发起视图的 KlineChartView.selfIndex）。
    /// 只有来源视图「再点一下」能取消整组联动光标；非来源小周期视图据此放置纯本地
    /// 「第二个十字光标」（不发布、不联动），非来源大周期/同周期视图据此忽略点击与拖动。
    /// cursorDate 被清空（取消/开关联动/开「边」/钻取/退出）时随之一并置 nil。
    var sourceID: Int? = nil
}

/// 光标联动自动播放定时器控制器：主线程 RunLoop common 模式（拖动/滚动期间也能继续 tick）
final class LinkedPlaybackController: ObservableObject {
    @Published private(set) var isPlaying = false
    private var timer: Timer?
    /// 每次 tick 回调（由 KlineDetailView 注入推进逻辑）
    var onTick: (() -> Void)?

    func start(interval: TimeInterval) {
        stop()
        isPlaying = true
        let t = Timer(timeInterval: max(0.05, interval), repeats: true) { [weak self] _ in
            self?.onTick?()
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        if isPlaying { isPlaying = false }
    }

    /// 播放中切换速度档位：按新间隔重启定时器（暂停状态不启动）
    func restart(interval: TimeInterval) {
        guard isPlaying else { return }
        start(interval: interval)
    }

    deinit { timer?.invalidate() }
}

/// 信息栏「主图指标名称按钮」桥接：图表把按钮标题（如"周线: MA"）与点击行为
/// （打开主图指标选择面板）同步给外层，外层在信息栏最左侧渲染按钮，
/// 无需了解图表内部状态即可保证两处显示与交互一致。
///
/// hideInChart 控制图内是否隐藏该按钮：
///   - true：联动 tile 场景，按钮在信息栏格子里显示，图表内部不重复渲染；
///   - false：单图场景，按钮保持在图表主图指标栏左侧，信息栏不重复显示。
///
/// 主图放大按钮同理：联动场景主图栏分两行（第一行信息栏格子、第二行图内指标数值栏），
/// 按钮渲染在信息栏第一行，由图表把图标/高亮/无障碍文案同步到 zoomState。
final class MainLegendPortal: ObservableObject {
    /// 按钮标题；图表未就绪/加载中时为空串
    @Published var title: String = ""
    /// 点击行为（打开主图指标选择面板）；由图表同步注入
    var onTap: (() -> Void)? = nil
    /// 主图放大按钮展示状态（show=false 时不显示；由图表同步注入）
    @Published var zoomState = MainZoomButtonState()
    /// 主图放大按钮点击行为（由图表同步注入）
    var onZoomTap: (() -> Void)? = nil
    /// true=按钮在信息栏显示、图内跳过；false=按钮在图内指标栏显示、信息栏跳过
    let hideInChart: Bool
    init(hideInChart: Bool) { self.hideInChart = hideInChart }
}

/// 主图放大按钮展示状态：单图行内按钮与联动信息栏第一行按钮共用同一套图标/高亮/文案语义
struct MainZoomButtonState: Equatable {
    /// 是否显示按钮（图表未就绪/加载中时为 false）
    var show: Bool = false
    /// SF Symbol 名称
    var icon: String = "arrow.down.right.and.arrow.up.left"
    /// 是否高亮（放大中或存在两个十字光标）
    var active: Bool = false
    /// 无障碍朗读文案
    var accessibilityLabel: String = "放大主图"
}

/// K 线设置「K线数量」下拉候选项（20/30/.../120）
private struct VisibleCountOption: Identifiable, Hashable {
    let value: Int
    var id: Int { value }
}

struct KlineDetailView: View {
    @ObservedObject private var databaseManager = DatabaseManager.shared
    @ObservedObject private var detailRouter = DetailRouter.shared

    /// 当前展示的标的（副图整体左右滑动时可在当前分组候选列表中切换）
    @State private var item: MetaItem
    var onClose: () -> Void
    /// 「快捷交易」入口：由根呈现层注入，打开现有 FloatingAccessoryPanel（快捷交易面板）
    var onOpenQuickPanel: () -> Void
    @State private var showSettings = false
    // 副图2 🔍 覆盖式搜索栏（单图模式：副图二指标栏右侧 🔍 打开；用于切换标的）
    @State private var showSearch = false
    @State private var searchText = ""
    @FocusState private var searchFocused: Bool
    // Full 键盘避让：键盘 Full/缩小 状态 + 输入行底部屏幕 y（供结果面板限高计算）
    @ObservedObject private var kbDock = KeyboardDockState.shared
    @State private var inputRowBottomY: CGFloat = 0
    /// 自定义指标公式编辑器是否打开（由 K 线图内部触发，此处负责隐藏顶部栏实现真全屏）
    @State private var showCustomEditor = false
    /// 系统指标公式编辑器是否打开（同样需隐藏顶部栏实现真全屏）
    @State private var showSystemEditor = false
    /// 联动多图：当前正在编辑公式的视图下标；仅该 tile 全屏弹出编辑器，其余 tile 不响应
    @State private var editorOwnerIndex: Int? = nil
    @ObservedObject private var config = ChartConfigStore.shared
    @ObservedObject private var linkedStore = LinkedViewStore.shared
    @State private var weeklySeries: ChartSeries? = nil
    @State private var monthlySeries: ChartSeries? = nil
    @State private var quarterlySeries: ChartSeries? = nil
    @State private var yearlySeries: ChartSeries? = nil
    @State private var isLoading = true
    /// 首屏加载完成锁存：isDetailViewLoaded 一旦为真即置 true 且不再回退。
    /// 后续切周期 / 静默热刷新导致的 isLoading 波动不再影响悬浮按钮可见性（避免按钮忽隐忽现）
    @State private var didFinishInitialLoad = false
    /// 悬浮按钮延迟出现令牌：图表出现后安排一次「1 秒后显示」，期间页面关闭 / 重进则自增作废在途任务
    @State private var accessoryShowToken = 0
    /// 📌 固定光标模式开关（高亮表示已开启）。联动状态下固定光标完全禁用（只允许单光标）
    @State private var pinEnabled = false
    /// 图表当前是否已有任意十字光标（单视图下控制 📌 按钮可用性）
    @State private var chartHasCursor = false
    /// 联动多图：哪些视图（下标）当前存在十字光标（含固定光标）。
    /// 联动下每个 tile 各自上报，必须做集合聚合——只用一个 Bool 会被后上报的 tile 覆盖。
    @State private var linkedCursorTiles: Set<Int> = []
    /// 单视图 / 联动多图模式：打开标的（含训练态）一律默认联动多图，多视图并排、可按日期同步光标；
    /// 单图模式通过联动信息栏各格子最右侧的 › 钻取进入，钻取页返回回到联动页面。
    @State private var dualLink = true
    /// 联动模式下的「光标联动开关」：关闭(灰)→ 各视图光标独立；开启(蓝)→ 任一视图的光标
    /// 按日期同步到所有视图；切换时自动清除屏幕上所有十字光标。
    @State private var cursorLinkEnabled = false
    /// 联动「回溯历史数据」开关（默认关闭）：关闭 = 简单模式，仅按日期把各周期（不分大小周期）的
    /// 十字光标同步触发，不做复盘合成 / 未来淡化 / 双竖轴范围框 / 来源周期数据加载；
    /// 开启 = 完整联动复盘逻辑（大周期合成形成中K线 + 未来淡化、小周期双竖轴范围框）
    @State private var linkedReplayEnabled = false
    /// 光标联动自动播放控制器（速度档位持久化；开始需屏幕已有光标，按光标所在视图周期推进）
    @StateObject private var linkedPlayback = LinkedPlaybackController()
    /// 传给 tile 的未来截断日期（仅自动播放隐藏未来时非 nil；暂停/停止后恢复 nil）
    @State private var futureHideDate: Int? = nil
    /// 当前是否存在联动光标（驱动开始/隐藏按钮可用状态；只在 nil↔非nil 切换时触发重绘）
    @State private var hasLinkCursor = false
    /// 自动播放速度档位下标（持久化到 UserDefaults；默认 1x）
    @State private var linkedPlaySpeedIndex: Int = {
        let v = UserDefaults.standard.object(forKey: "kline.linked.playbackSpeedIndex") as? Int
        return min(max(v ?? 1, 0), 3)
    }()

    /// 自动播放速度档位：label 显示在按钮上，interval 为每根 K 线推进间隔（秒）
    private static let linkedPlaySpeedOptions: [(label: String, interval: TimeInterval)] = [
        ("0.5x", 2.0), ("1x", 1.0), ("2x", 0.5), ("4x", 0.25)
    ]
    private static let linkedPlaySpeedKey = "kline.linked.playbackSpeedIndex"
    /// 「多周期联动范围框」模式开关：开启后所有视图显示可编辑的共享范围框；
    /// 与 cursorLinkEnabled 互斥（两种模式不能同时开启）。
    @State private var rangeLinkEnabled = false
    /// 初始范围兜底发布令牌：开启时自增；关闭/钻取自增作废在途兜底任务
    @State private var rangeFallbackToken = 0
    /// 广播清所有视图的十字光标：token 变化时每个 KlineChartView 在 onChange 内清空自身光标
    @State private var cursorClearToken = UUID()
    /// 「边」边线调节模式：开启后才显示可拖动的 DualSplitDivider 分界线，且禁止十字光标
    @State private var edgeAdjust = false
    /// 副图两侧轻点切换标的的共享控制器（左右滑动切换已删除）
    @State private var cardSwitch = KlineCardSwitchController()
    /// 邻卡预渲染就绪（当前页首屏加载完成后稍等再挂左右邻卡，避免首屏抢算力）
    @State private var neighborPagesReady = false
    /// 预览切换的目标页标题（让顶部标题在邻卡预览帧同步切换，不等当前页重建完成）
    @State private var previewHeaderMeta: MetaItem? = nil
    @State private var previewHeaderCombo: ChartCombo? = nil
    /// 设置面板当前活动的底部选择器。
    /// ⚠️ 用单一状态驱动**唯一一个** confirmationDialog，而不是在同一视图上叠 3 个
    /// presentation modifier —— iPad（regular width）上它会以 popover 呈现，多 modifier
    /// 会抢同一个锚点，导致弹窗尺寸坍缩/内容被裁、按钮点不到（iOS 18 真机复现，iOS 26 侥幸正常）。
    /// 这也是项目既有规范（见 SimCondListView 注释「同一视图不叠多个 presentation modifier」）。
    @State private var activeSettingsPicker: SettingsPicker?

    /// 设置面板的选择器种类（单值驱动唯一浮层）
    private enum SettingsPicker: Identifiable, Equatable {
        case period
        case viewCount
        case chartStyle
        case visibleCount(KlinePeriod)
        var id: String {
            switch self {
            case .period: return "period"
            case .viewCount: return "viewCount"
            case .chartStyle: return "chartStyle"
            case .visibleCount(let period): return "visibleCount.\(period.rawValue)"
            }
        }
    }

    /// 当前选中的设置分类（左侧导航）
    @State private var selectedSettingsSection: SettingsSection = .general

    /// 设置分类（左导航项，顺序即展示顺序）。
    private enum SettingsSection: String, CaseIterable, Identifiable, Equatable {
        case general
        case display
        case visibleCount

        var id: String { rawValue }
        var title: String {
            switch self {
            case .general: return "通用"
            case .display: return "显示"
            case .visibleCount: return "K线数量"
            }
        }
        var subtitle: String {
            switch self {
            case .general: return "行情周期与联动视图数量"
            case .display: return "K 线样式与图层显示"
            case .visibleCount: return "各周期可见的 K 线根数（与标的无关）"
            }
        }
        var icon: String {
            switch self {
            case .general: return "slider.horizontal.3"
            case .display: return "eye"
            case .visibleCount: return "chart.bar"
            }
        }
    }
    /// 从联动信息栏钻取到单图：nil=正常模式（单图 or 联动）；非 nil=正在显示某格子的钻取单图
    @State private var drillIn: (metaID: Int, period: KlinePeriod, name: String, code: String, type: String)? = nil
    /// 钻取前联动页面的用户状态快照：cursorLinkEnabled/linkedReplayEnabled/edgeAdjust/pinEnabled/rangeLinkEnabled/选区，返回联动时恢复
    @State private var drillInSnapshot: (cursorLinkEnabled: Bool, linkedReplayEnabled: Bool, edgeAdjust: Bool, pinEnabled: Bool,
                                         rangeLinkEnabled: Bool, rangeSelection: LinkedRangeSelection?)? = nil
    /// 钻取模式下的 chartSeries（因为钻取 metaID/周期 可能与主 item 不一致，单独加载）
    @State private var drillInSeries: ChartSeries? = nil
    /// 钻取加载中：进入时显示 loading 态，避免空白
    @State private var drillInLoading = false
    /// 双视图联动同步（周线/月线图共享）
    @State private var linkSync = DualLinkSync()
    /// 顶部第一行工具栏实测高度（用于信息栏起始位置对齐可拖覆盖层）
    @State private var measuredTopBarHeight: CGFloat = 0
    /// 单视图：hideInChart=false → 按钮保持在图表主图指标栏，信息栏不重复显示
    @StateObject private var mainLegendPortal = MainLegendPortal(hideInChart: false)
    /// 联动：hideInChart=true → 各 tile 图内跳过按钮，按钮统一显示在信息栏每格左侧
    @State private var tilePortals: [MainLegendPortal] = (0..<4).map { _ in MainLegendPortal(hideInChart: true) }
    /// 训练态标志（由根呈现层在训练会话激活时传入 true；默认 false 不影响既有调用点）
    private let isTraining: Bool
    /// 训练会话状态：观察训练日推进 / 交易笔数 / 完成态，驱动训练指示条与各 K 线图的右边界
    @ObservedObject private var trainer = TrainingSessionController.shared
    /// 行情页 K 线买卖点账户筛选 / 模拟成交 / 交割单（任一变化即时刷新主图买卖点）
    @ObservedObject private var chartAccountStore = MarketChartAccountStore.shared
    @ObservedObject private var simStore = SimStore.shared
    @ObservedObject private var statementStore = StatementStore.shared
    /// 指标试算草稿会话（按钮状态 / 锁定当前标的 / 提交进度遮罩）
    @ObservedObject private var draftSession = IndicatorDraftSession.shared
    /// 试算按钮确认弹窗状态（单一 alert 承载 confirm / commitFailed，避免同视图叠多个 alert）
    private enum DraftAlert: Equatable { case confirm, commitFailed }
    @State private var draftAlert: DraftAlert? = nil

    /// 是否处于训练态：入口参数开启且控制器确有会话（数据始终以控制器为准）
    private var trainingActive: Bool { isTraining && trainer.isActive }
    /// 透传给各 K 线图的右边界训练日（非训练态为 nil）
    private var trainingMaxDateValue: Int? { trainingActive ? trainer.trainingDate : nil }

    /// 某标的在行情页所选账户下的买卖点信号（模拟成交 + 交割单合并；不看账户/训练态为空）
    private func tradeSignals(for metaID: Int) -> [Int: SimTradeSignal] {
        guard !trainingActive else { return [:] }
        return SimTradeMarkBuilder.dailySignals(metaID: metaID,
                                                selection: chartAccountStore.selection)
    }

    init(item: MetaItem, isTraining: Bool = false,
         onOpenQuickPanel: @escaping () -> Void = {},
         onClose: @escaping () -> Void) {
        self._item = State(initialValue: item)
        self.isTraining = isTraining
        self.onOpenQuickPanel = onOpenQuickPanel
        self.onClose = onClose
    }

    private var currentSeries: ChartSeries? {
        switch config.selectedPeriod {
        case .weekly: return weeklySeries
        case .monthly: return monthlySeries
        case .quarterly: return quarterlySeries
        case .yearly: return yearlySeries
        }
    }

    /// K 线详情页是否有任何弹窗 / 覆盖层打开（聚合全部弹窗 state）。
    /// 为真时悬浮按钮应隐藏（避免压在弹窗之上）。推送到 FloatingAccessoryCoordinator，
    /// 由 ContentView 的 overlay 订阅后统一处理按钮可见性 —— KlineDetailView 不直接持有悬浮按钮
    private var isAnyPopupActive: Bool {
        showSettings || showSearch || showCustomEditor || showSystemEditor
        || activeSettingsPicker != nil
        || drillIn != nil
        || draftAlert != nil
    }

    /// 首屏是否已加载完成（为真才允许显示两个悬浮按钮）。
    /// 单图：主 series 查询结束（`isLoading` 落回 false）即可；
    /// 联动：还要等全部 tile 各自的共享数据槽跑完首屏加载（tile 在 HStack 中全部立即出现，
    /// 槽位由其 loadData 创建，故「槽位缺失」只可能是刚进入联动的那一两帧，按未加载处理）。
    /// ⚠️ 只读 `configs` / `tileData`；`configs(for:nameHint:)` 已改为纯推导（不写 @Published、不落盘）
    private var isDetailViewLoaded: Bool {
        guard !isLoading, !drillInLoading else { return false }
        guard effectiveDual else { return true }
        let views = linkedViews
        guard !views.isEmpty else { return false }
        return views.allSatisfy { v in
            linkedStore.tileData[LinkedTileDataKey(ownerMetaID: pageOwnerID, tileIndex: v.index)]?.isLoading == false
        }
    }

    /// 图表出现后再等 1 秒，才让两个悬浮按钮淡入（用户要求：按钮不与图表首帧抢视线）。
    /// 用令牌作废在途任务：页面关闭（onDisappear）会自增令牌，使尚未到点的那次延迟失效，
    /// 否则返回列表页 1 秒后按钮会自己冒出来
    private func scheduleAccessoryAppear() {
        accessoryShowToken += 1
        let token = accessoryShowToken
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
            guard token == accessoryShowToken else { return }
            FloatingAccessoryCoordinator.shared.setDetailViewLoaded(true)
            // 供外部读沙盒日志校验「图表出现 → 延迟 1 秒 → 按钮显示」这条链路
            DebugLogger.shared.log("悬浮按钮：图表出现后延迟 1 秒，两个按钮恢复显示")
        }
    }

    /// 当前联动页的视图数量（组合页按组合配置；普通页按全局联动布局）
    private var linkedViewCount: LinkedViewCount {
        LinkedViewCount(rawValue: linkedViews.count) ?? .two
    }

    /// 当前联动页的视图配置：
    /// - 标的组合页：每个视图各自使用组合里保存的标的与周期；
    /// - 普通标的页：全局周期布局 + 当前主标的填充。
    private var linkedViews: [LinkedViewConfig] {
        if let combo = detailRouter.activeCombo, !combo.views.isEmpty {
            return combo.views.sorted { $0.index < $1.index }
        }
        let hint = (name: item.name, code: item.code, type: item.type)
        return linkedStore.configs(for: item.id, nameHint: hint)
    }

    /// 当前页面联动 tile 数据槽 owner：普通标的页用 item.id，标的组合页用组合稳定负 ID
    private var pageOwnerID: Int {
        detailRouter.activeCombo?.pageOwnerID ?? item.id
    }

    // MARK: 钻取单图：effective* 覆盖计算属性

    /// 真正用于所有显示判断的"是否联动"：钻取模式下即使 dualLink=true，也强制单图布局
    private var effectiveDual: Bool { dualLink && drillIn == nil }
    private var effectiveName: String { drillIn?.name ?? item.name }
    private var effectiveCode: String { drillIn?.code ?? item.displayCode }
    private var effectiveType: String { drillIn?.type ?? item.type }
    private var effectiveMetaID: Int { drillIn?.metaID ?? item.id }
    private var effectivePeriod: KlinePeriod { drillIn?.period ?? config.selectedPeriod }
    /// 当前实际要显示的 series：钻取时用 drillInSeries，否则仍用 currentSeries
    private var effectiveSeries: ChartSeries? { drillIn != nil ? drillInSeries : currentSeries }

    /// 信息栏顶部相对整页顶部的偏移 = 顶部2留白 + 工具栏行实测高 + 分隔线0.5
    private var infoBarTopOffset: CGFloat {
        (measuredTopBarHeight > 0 ? measuredTopBarHeight : 34) + 2 + 0.5
    }

    var body: some View {
        GeometryReader { geometry in
            // 试算期间锁定当前标的；持久化全量缓存关闭时不做相邻页预取/预渲染（只计算屏幕内当前标的）
            let canPreloadNeighbors = neighborPagesReady && !draftSession.isActive
            let prevPage = canPreloadNeighbors ? detailRouter.peekPage(-1).map(makeCardPage) : nil
            let nextPage = canPreloadNeighbors ? detailRouter.peekPage(1).map(makeCardPage) : nil
            let showsNeighborInfoBar = !showCustomEditor && !showSystemEditor
            ZStack(alignment: .topLeading) {
                VStack(spacing: 0) {
                    // 自定义/系统指标公式编辑器（真全屏）打开时隐藏顶部栏
                    if !showCustomEditor && !showSystemEditor {
                        // 顶部留白压缩为小固定值，减少状态栏区域的空白
                        Color.clear
                            .frame(height: 2)

                        // 第一行：工具栏（单图：含返回+名称+代码+功能按钮；联动：仅返回+功能按钮）
                        // compactWidth（竖屏手机）：训练态时训练徽标独立成行挂在工具栏组内下方
                        toolbarRow(compactWidth: CompactWidth.isCompact(geometry.size.width))
                        // 工具栏与下方（信息栏或图表）之间的分界线
                        Rectangle()
                            .fill(AppColors.textTertiary.opacity(0.3))
                            .frame(height: 0.5)
                    }

                    // 当前页 + 预渲染的左右邻卡（无滑动；轻点副图两侧时先瞬时显示邻卡，再重建可交互当前页）
                    KlineCardCarouselHost(
                        controller: cardSwitch,
                        current: AnyView(currentCardContent(width: geometry.size.width)),
                        prev: prevPage.map { page in
                            AnyView(
                                KlineNeighborCard(page: page,
                                                  showsInfoBar: showsNeighborInfoBar,
                                                  allowsSearch: trainingMaxDateValue == nil && detailRouter.activeCombo == nil && !draftSession.isActive,
                                                  tradeSignalsForMeta: { metaID in tradeSignals(for: metaID) })
                                    .id(page.id)
                            )
                        },
                        next: nextPage.map { page in
                            AnyView(
                                KlineNeighborCard(page: page,
                                                  showsInfoBar: showsNeighborInfoBar,
                                                  allowsSearch: trainingMaxDateValue == nil && detailRouter.activeCombo == nil && !draftSession.isActive,
                                                  tradeSignalsForMeta: { metaID in tradeSignals(for: metaID) })
                                    .id(page.id)
                            )
                        }
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                }
                .frame(maxHeight: .infinity)
                .background(AppColors.pageBackground.ignoresSafeArea())

                // 「边」开启时：可拖分隔线覆盖层从信息栏顶部开始
                // （工具栏已独立，故固定偏移 = 顶部2留白 + 工具栏行实测高 + 分隔线0.5）
                if effectiveDual && edgeAdjust {
                    // 顺序很关键：必须先把覆盖层裁到「信息栏顶→屏幕底」的高度，再 offset 下移。
                    // 若先 offset 再 frame，offset 不改变布局尺寸，frame 的默认居中对齐会把
                    // 整屏高的内容在裁小后的容器里重新居中，实际起点变成 offset/2
                    // （真机曾表现为分隔线从工具栏中间开始画）
                    linkedDividerOverlay(width: geometry.size.width,
                                         height: max(0, geometry.size.height - infoBarTopOffset))
                        .offset(y: infoBarTopOffset)
                }

                // 相邻标的轻量预取（提前填充共享数据槽与内存指标缓存，邻卡挂载后可直接渲染）
                KlineNeighborDataPrewarmer(prev: prevPage, next: nextPage)
            }
            .coordinateSpace(name: KlineCardSwitchController.coordinateName)
            .overlay {
                if showSettings {
                    settingsOverlay(geometry: geometry)
                        .transition(.opacity)
                        .zIndex(10)
                }
                // 单图 副图2 🔍 覆盖式搜索栏：顶部锚定后下移工具栏高度，
                // 使搜索栏正好落在主图指标数值栏（KlineChartView 第一行 mainLegendRow）。
                // 不能用 overlay 默认居中：垂直居中恰好落在主图/副图一交界（副图一指标栏区域）
                if showSearch {
                    chartSearchBar
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                        .offset(y: infoBarTopOffset)
                        .transition(.opacity)
                        .zIndex(20)
                }
            }
            .onPreferenceChange(TopBarHeightPreferenceKey.self) { h in
                if h > 0 { measuredTopBarHeight = h }
            }
        }
        // 页面内容延伸到物理屏幕底边（时间轴贴底，不留 home indicator 空白；
        // 用户要求全 App 所有页面底部贴紧为0）。仅忽略 container 区，
        // 键盘避让行为不受影响；geometry.size.height 同步变大，
        // 分隔线覆盖层/设置面板/图表内部布局均按新高度自适应
        .ignoresSafeArea(.container, edges: .bottom)
        .onAppear {
            linkedPlayback.onTick = { advanceLinkedPlayback() }
            // 副图整体手势：卡片切换仅限当前分组导航列表内
            cardSwitch.canMove = { dir in
                !draftSession.isActive && !trainingActive && detailRouter.canMovePage(dir)
            }
            cardSwitch.onSwitch = { dir in
                applyPageMove(dir)
            }
            cardSwitch.onPreviewSwitch = { dir in
                guard let target = detailRouter.peekPage(dir) else { return }
                switch target {
                case .meta(let meta):
                    previewHeaderMeta = meta
                    previewHeaderCombo = nil
                case .combo(let combo):
                    previewHeaderCombo = combo
                    previewHeaderMeta = combo.views.first.map(DetailRouter.metaItem(for:))
                }
            }
            cardSwitch.onPreviewCancel = {
                previewHeaderMeta = nil
                previewHeaderCombo = nil
            }
            cardSwitch.neighborReady = { dir in
                guard !draftSession.isActive,
                      let page = detailRouter.peekPage(dir).map(makeCardPage) else { return false }
                return isNeighborPageReady(page)
            }
            cardSwitch.isLocked = draftSession.isActive || linkedPlayback.isPlaying
            if databaseManager.isLoaded {
                loadData()
            } else {
                // 数据库还没就绪，等就绪后再查
                isLoading = true
            }
        }
        .onChange(of: databaseManager.isLoaded) { loaded in
            if loaded {
                if isLoading { loadData() }
                if drillInLoading, let d = drillIn {
                    startDrillIn(metaID: d.metaID, period: d.period,
                                 name: d.name, code: d.code, type: d.type)
                }
            }
        }
        // 增量库热刷新（dataVersion 仅在内容确实变化时自增）：
        // isLoaded 保持 true 不会触发上面那条，故此处补一条重查；showLoading=false 静默换数据不闪屏。
        .onChange(of: databaseManager.dataVersion) { _ in
            guard databaseManager.isLoaded, !drillInLoading else { return }
            loadData(showLoading: false)
            // 钻取态：只重查钻取序列，不重跑 startDrillIn（避免重置 snapshot / 光标联动状态）
            if let d = drillIn {
                queryDrillInSeries(metaID: d.metaID, period: d.period)
            }
        }
        // 弹窗聚合推送到协调对象：ContentView 的悬浮按钮 overlay 订阅 isDetailViewPopupActive 后隐藏按钮。
        // 不在 ViewBuilder 闭包里写赋值语句（之前 buggy commit 的坑），用 onChange 在渲染循环外安全推送
        .onChange(of: isAnyPopupActive) { active in
            FloatingAccessoryCoordinator.shared.setDetailViewPopupActive(active)
        }
        // 设置面板的选择器**不再用系统 confirmationDialog**：iPad（regular）上它是 anchored popover，
        // 在本页全屏 overlay + ignoresSafeArea 的层级里锚点计算不稳定（iOS 18 真机表现为尺寸坍缩/
        // 偶发完全无响应）。改为 settingsOverlay 内自绘底部选择器，iPhone/iPad 表现一致、完全可控。
        // 两个悬浮按钮的出现时机：图表先露面，**再等 1 秒**按钮才淡入（避免与图表首帧抢视线）。
        // onAppear 先推初始值 false（保证本轮打开必先隐藏），页面关闭复位 false 并作废在途延迟任务
        .onAppear {
            FloatingAccessoryCoordinator.shared.setDetailViewLoaded(didFinishInitialLoad)
        }
        .onDisappear {
            accessoryShowToken += 1   // 作废在途的「1 秒后显示」，否则返回列表页后按钮会自己冒出来
            FloatingAccessoryCoordinator.shared.setDetailViewLoaded(false)
            cardSwitch.reset()
            linkedPlayback.stop()
            // 页面被外部关闭时兜底回退未提交的试算草稿，避免配置/草稿缓存孤立
            if draftSession.isActive && !draftSession.isCommitting {
                draftSession.cancelAndRollback()
            }
        }
        // 联动光标变化：同步按钮可用状态；隐藏未来（或自动播放期间）把截断日期跟随光标推进；
        // 光标被清除（取消/关闭联动/退出）时停止播放并恢复显示未来数据（持久化偏好保持不变）。
        .onReceive(linkSync.$cursorDate) { date in
            let has = date != nil
            if has != hasLinkCursor { hasLinkCursor = has }
            // 隐藏未来只由自动播放触发（播放期间各视图右缘钉在光标日期并跟随推进）
            if linkedPlayback.isPlaying { futureHideDate = date }
            if date == nil {
                linkedPlayback.stop()
                futureHideDate = nil
            }
        }
        .onChange(of: cursorLinkEnabled) { on in
            if !on {
                linkedReplayEnabled = false
                linkedPlayback.stop()
                futureHideDate = nil
            }
        }
        // 自动播放期间锁定副图点击切标手势；暂停/停止后恢复。
        // 自动播放开始即隐藏未来数据（各视图右缘钉在光标日期并随播放推进），暂停/停止即恢复显示。
        .onChange(of: linkedPlayback.isPlaying) { playing in
            cardSwitch.isLocked = draftSession.isActive || playing
            if playing { cardSwitch.reset() }
            if let date = linkSync.cursorDate {
                futureHideDate = playing ? date : nil
            } else {
                futureHideDate = nil
            }
        }
        .onChange(of: draftSession.isActive) { active in
            cardSwitch.isLocked = active || linkedPlayback.isPlaying
            if active { showSearch = false; searchText = ""; searchFocused = false }
            cardSwitch.reset()
        }
        .onChange(of: isDetailViewLoaded) { loaded in
            guard loaded, !didFinishInitialLoad else { return }
            didFinishInitialLoad = true
            // 悬浮按钮开关默认关闭：关闭时不调度按钮出现；训练态强制常驻开启，不受开关限制
            if config.showFloatingAccessory || isTraining { scheduleAccessoryAppear() }
            // 首屏完成后稍等再挂左右邻卡（预加载相邻标的图表，保证首次滑动就有真实卡片）
            if !neighborPagesReady {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                    if !neighborPagesReady { neighborPagesReady = true }
                }
            }
        }
        // 悬浮按钮开关变化：关闭时立即复位「已加载可显示」并作废在途延迟任务；
        // 开启时（图表首屏已加载完）补一次延迟出现流程，恢复显示悬浮按钮；训练态忽略关闭
        .onChange(of: config.showFloatingAccessory) { on in
            if on || isTraining {
                if didFinishInitialLoad { scheduleAccessoryAppear() }
            } else {
                accessoryShowToken += 1
                FloatingAccessoryCoordinator.shared.setDetailViewLoaded(false)
            }
        }
        // 键盘避让已由 ContentView 根部全局禁用（覆盖单图搜索与双联动 tile 搜索）；
        // 公式编辑器走 fullScreenCover 独立图层，自管键盘行为，不受影响
        //
        // 注：点击新按钮 B' 的「清除屏幕上全部视图的所有光标」**不在这里做**。
        // 这里只能换 cursorClearToken，而它走 .onChange、要到下一次渲染才生效，
        // 会把紧接着由主格放上去的新光标又擦掉；故改由每个 KlineChartView 同步订阅
        // FloatingAccessoryCoordinator.$clearAllCursorsSeq 自行清除（见 KlineChartView 内的同名注释）
        .alert(draftAlert == .commitFailed ? "更新失败" : "提交指标试算？",
               isPresented: Binding(get: { draftAlert != nil },
                                    set: { if !$0 { draftAlert = nil } })) {
            if draftAlert == .commitFailed {
                Button("好", role: .cancel) { draftAlert = nil }
            } else {
                Button("提交更新") {
                    draftAlert = nil
                    Task { @MainActor in
                        let ok = await draftSession.commit()
                        if !ok { draftAlert = .commitFailed }
                    }
                }
                Button("放弃并回退", role: .destructive) {
                    draftAlert = nil
                    draftSession.cancelAndRollback()
                }
                Button("继续试算", role: .cancel) { draftAlert = nil }
            }
        } message: {
            Text(draftAlert == .commitFailed
                 ? "提交失败，试算状态已保留，可重试或取消回退。"
                 : draftSession.summarizeChanges().description)
        }
    }

    /// 右上角试算按钮：关闭态点击开启草稿；开启态点击弹出提交/回退确认框
    private func handleDraftButtonTap() {
        if draftSession.isActive {
            draftAlert = .confirm
            return
        }
        _ = draftSession.begin(metaID: effectiveMetaID, name: effectiveName, code: effectiveCode)
    }

    /// 单图 副图2 🔍 覆盖式搜索栏（复用 SearchContentView 的模糊搜索逻辑；选中即切换当前标的）
    /// 输入行底部 y 实测方式与 LinkedKlineTile 完全一致（.global 直接读，不加补偿）：
    /// .offset 位移已反映在全局坐标中，之前额外加 topLayoutOffset 属重复补偿，
    /// 会导致结果面板限高偏短、面板与键盘之间露出K线缝隙
    private var chartSearchBar: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Button {
                    showSearch = false
                    searchText = ""
                    searchFocused = false
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(AppColors.textPrimary)
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                TextField("搜索代码/名称", text: $searchText)
                    .font(.system(size: 14))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 6)
                    .background(AppColors.cardHoverBackground)
                    .cornerRadius(6)
                    .focused($searchFocused)
                    .autocorrectionDisabled()
                if !searchText.isEmpty {
                    Button {
                        searchText = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 14))
                            .foregroundColor(AppColors.textTertiary)
                    }
                }
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 4)
            .background(AppColors.pageBackground)
            // 实测输入行底部全局 y（屏幕坐标，与 LinkedKlineTile 同款、不加任何补偿）
            .background(
                GeometryReader { g in
                    Color.clear
                        .onAppear { inputRowBottomY = g.frame(in: .global).maxY }
                        .onChange(of: g.frame(in: .global).maxY) { inputRowBottomY = $0 }
                }
            )

            if !searchText.isEmpty {
                SearchContentView(searchText: $searchText) { result in
                    showSearch = false
                    searchText = ""
                    searchFocused = false
                    // 切换到搜索选中的标的并重新加载数据（试算期间锁定当前标的）
                    guard !draftSession.isActive else { return }
                    detailRouter.select(result)
                    item = result
                    loadData()
                }
                // Full 键盘（停靠全行）：限高到键盘顶，保证结果完全可见；
                // 非 Full（浮动/迷你键盘用户可拖走）：nil 不限制，维持原显示
                .frame(maxHeight: searchResultMaxHeight, alignment: .top)
                // 动画时长同步键盘动画，避免面板调整与键盘动画脱节产生闪烁
                .animation(.easeInOut(duration: kbDock.lastAnimDuration), value: searchResultMaxHeight)
            }
        }
        .background(AppColors.pageBackground)
        .transition(.opacity)
    }

    /// Full 键盘时结果面板高度上限 = 键盘顶 − 输入行底；非 Full 或未测量时返回 nil（不限高）
    private var searchResultMaxHeight: CGFloat? {
        guard kbDock.isFull, inputRowBottomY > 0 else { return nil }
        return max(96, kbDock.topY - inputRowBottomY)
    }

    private func linkedDividerOverlay(width: CGFloat, height: CGFloat) -> some View {
        let totalWidth = width
        let views = linkedViews
        let count = views.count
        let dividers = config.dualDividers(for: count)
        let bounds = [0.0] + dividers + [1.0]
        return ZStack(alignment: .topLeading) {
            ForEach(dividers.indices, id: \.self) { i in
                DualSplitDivider(totalWidth: totalWidth,
                                 committed: dividers[i],
                                 minLimit: i == 0 ? 0.12 : (bounds[i] + 0.06),
                                 maxLimit: i == dividers.count - 1 ? 0.88 : (bounds[i + 2] - 0.06),
                                 onCommit: { newPos in
                                     updateDivider(at: i, count: count, to: newPos)
                                 })
            }
        }
        .frame(width: totalWidth, height: height)
    }

    /// 联动多图：是否至少有一个视图存在十字光标（含固定光标）。
    /// 只统计当前存在的 tile 下标，避免视图数量减少后残留下标把按钮卡在图钉态。
    private var linkedHasCursor: Bool {
        let count = linkedViews.count
        guard count > 0 else { return false }
        return linkedCursorTiles.contains { $0 < count }
    }

    /// 屏幕上是否存在共享范围框（范围框模式开启且共享选区非空时各视图都会画出可编辑范围框）
    private var linkedRangeBoxVisible: Bool {
        rangeLinkEnabled && linkSync.rangeSelection != nil
    }

    /// 联动多图工具条：把「调整视图分割线（边）」按钮换成 📌 图钉的条件。
    /// 联动多图 + 未开光标联动 + 屏幕上还有十字光标或范围框；
    /// 两者都消失后才恢复边线调节按钮。
    private var showsPinInLinkedToolbar: Bool {
        effectiveDual && !cursorLinkEnabled && (linkedHasCursor || linkedRangeBoxVisible)
    }

    /// 📌 图钉按钮：单图与「联动多图 + 有光标」共用同一套状态与视觉。
    /// canPin = 当前屏幕上是否存在可固定的光标；无光标时灰、不可点。
    private func pinToolbarButton(iconSize: CGFloat, btnH: CGFloat, width: CGFloat,
                                  canPin: Bool) -> some View {
        Button(action: {
            if pinEnabled {
                pinEnabled = false
            } else if canPin {
                pinEnabled = true
            }
        }) {
            Image(systemName: pinEnabled ? "pin.fill" : "pin")
                .font(.system(size: iconSize))
                .foregroundColor(pinEnabled ? AppColors.accent : AppColors.textTertiary)
                .frame(width: width, height: btnH)
                .contentShape(Rectangle())
        }
        .disabled(!pinEnabled && !canPin)
        .accessibilityLabel(pinEnabled ? "取消固定光标" : "固定光标")
    }

    /// 光标联动按钮颜色：光标联动开启=强调色；范围框模式开启（互斥禁用）=压暗；
    /// 其余情况（未联动 / 单图入口）=三级文字色。
    private func linkButtonColor(effectiveDual: Bool) -> Color {
        guard effectiveDual else { return AppColors.textTertiary }
        if rangeLinkEnabled { return AppColors.textTertiary.opacity(0.35) }
        return cursorLinkEnabled ? AppColors.accent : AppColors.textTertiary
    }

    /// 「多周期联动范围框」模式开关：
    /// 开启：清所有十字光标与光标联动残留，清空共享选区，由最右侧视图重新发布初始范围；
    /// 关闭：清空选区与残余光标，恢复光标联动按钮可用（不自动开启光标联动）。
    private func toggleRangeLinkMode() {
        guard !cursorLinkEnabled else { return }
        rangeFallbackToken += 1
        if rangeLinkEnabled {
            rangeLinkEnabled = false
            pinEnabled = false          // 退出范围框模式：范围框消失，图钉一并复位
            linkSync.rangeSelection = nil
            // 兜底清一次光标联动残留：新模式期间它们本应为 nil
            linkSync.cursorDate = nil
            linkSync.sourceRange = nil
            linkSync.sourceID = nil
            cursorClearToken = UUID()
        } else {
            // 「边」会通过 suppressCrosshair 禁用单视图十字光标，与本模式冲突 → 先关掉
            edgeAdjust = false
            pinEnabled = false          // 进入范围框模式：图钉从「未固定」开始
            cursorClearToken = UUID()
            linkSync.cursorDate = nil
            linkSync.sourceRange = nil
            linkSync.sourceID = nil
            linkSync.rangeSelection = nil   // 优先由最右侧 tile 在 onChange/onAppear 发布
            rangeLinkEnabled = true
            // 兜底：基准视图未加载/图表 onChange 未触发时，用最右侧「已加载且非空」的视图
            // 的最后三根 K 线发布初始范围，保证开启后一定能看到框
            scheduleRangeSelectionFallback(token: rangeFallbackToken)
        }
        DebugLogger.shared.log("[LinkedRange] 模式\(rangeLinkEnabled ? "开启" : "关闭") selection=\(String(describing: linkSync.rangeSelection))")
    }

    /// 开启模式后的初始范围兜底：短暂等待图表侧发布；仍为空则按最右侧已加载视图的最后三根 K 线发布。
    private func scheduleRangeSelectionFallback(token: Int) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
            guard rangeLinkEnabled, rangeFallbackToken == token,
                  linkSync.rangeSelection == nil else { return }
            guard let sel = fallbackInitialRangeSelection() else {
                DebugLogger.shared.log("[LinkedRange] 兜底初始范围：无可用已加载视图")
                return
            }
            linkSync.rangeSelection = sel
            DebugLogger.shared.log("[LinkedRange] 兜底初始范围 start=\(sel.startDate) end=\(sel.endDate)")
        }
    }

    /// 兜底初始范围：从右往左找第一个「已加载、周期匹配且非空」的联动视图，
    /// 用其最后三根 K 线覆盖的时间区间。仅用于覆盖加载/发布的时序空窗，不替代图表侧的正常发布。
    private func fallbackInitialRangeSelection() -> LinkedRangeSelection? {
        let views = linkedViews
        for v in views.reversed() {
            let key = LinkedTileDataKey(ownerMetaID: pageOwnerID, tileIndex: v.index)
            guard let slot = linkedStore.tileData[key],
                  slot.loadedMetaID == v.metaID,
                  slot.loadedPeriod == v.period,
                  let series = slot.series else { continue }
            let bars = series.sorted
            guard !bars.isEmpty else { continue }
            let right = bars.count - 1
            let left = max(0, right - 2)
            let start = KlinePeriod.periodDateRange(v.period, date: bars[left].date).0
            let end = KlinePeriod.periodDateRange(v.period, date: bars[right].date).1
            return LinkedRangeSelection(startDate: start, endDate: end)
        }
        return nil
    }

    /// 顶部第一行：工具栏（返回 + 功能按钮）
    /// 联动时整体 + 内部所有按钮高度压缩到 22pt（与信息栏一致），单视图保持原 34pt 尺寸
    /// - Parameter compactWidth: 页面可用宽 < 600（手机竖屏）。训练态此时徽标**独立成行**
    ///   （见 body 注释），不挤在工具栏行内；横屏（宽 ≥ 600）徽标仍排在名称代码右侧
    // MARK: - 光标联动自动播放 / 隐藏未来数据

    /// 切换速度档位并持久化；播放中按新间隔重启定时器
    private func cycleLinkedPlaySpeed() {
        linkedPlaySpeedIndex = (linkedPlaySpeedIndex + 1) % Self.linkedPlaySpeedOptions.count
        UserDefaults.standard.set(linkedPlaySpeedIndex, forKey: Self.linkedPlaySpeedKey)
        linkedPlayback.restart(interval: Self.linkedPlaySpeedOptions[linkedPlaySpeedIndex].interval)
    }

    /// 开始/暂停自动播放：开始前必须已有屏幕光标（可在任意视图，不要求最左侧）
    private func toggleLinkedPlayback() {
        if linkedPlayback.isPlaying {
            linkedPlayback.stop()
            return
        }
        guard cursorLinkEnabled, linkSync.cursorDate != nil else { return }
        linkedPlayback.start(interval: Self.linkedPlaySpeedOptions[linkedPlaySpeedIndex].interval)
    }

    /// 切换「回溯历史数据」：开启 = 完整联动复盘（大周期合成形成中K线 + 未来淡化、小周期双竖轴范围框）；
    /// 关闭 = 简单模式，仅按日期把各周期（不分大小周期）十字光标同步触发。切换时清除所有光标。
    private func toggleLinkedReplay() {
        linkedReplayEnabled.toggle()
        linkedPlayback.stop()
        pinEnabled = false
        cursorClearToken = UUID()
        linkSync.cursorDate = nil
        linkSync.sourceRange = nil
        linkSync.sourceID = nil
        futureHideDate = nil
    }

    /// 播放 tick：按来源视图（光标所在视图）的日期序列推进到下一根；到末尾自动暂停
    private func advanceLinkedPlayback() {
        guard cursorLinkEnabled, let cur = linkSync.cursorDate else {
            linkedPlayback.stop()
            return
        }
        let dates = linkSync.sourceDates
        guard let i = dates.firstIndex(of: cur), i + 1 < dates.count else {
            linkedPlayback.stop()
            return
        }
        let next = dates[i + 1]
        // 同步更新来源周期范围：小周期视图的范围框/联动定位随播放进度推进
        linkSync.sourceRange = KlinePeriod.periodDateRange(linkSync.sourcePeriod, date: next)
        linkSync.cursorDate = next
    }

    private func toolbarRow(compactWidth: Bool) -> some View {
        let compact = effectiveDual          // 联动（非钻取）：压缩到 22pt，和信息栏等高
        // 光标联动模式开启时：隐藏左右两侧其余 6 个按钮（边/图钉、范围框、镜像、设置、快捷交易、试算），
        // 只保留光标联动按钮，并让它自然贴到工具栏最右侧。
        let cursorLinkOnly = effectiveDual && cursorLinkEnabled
        let btnH:    CGFloat = compact ? 22 : 28
        let vPad:    CGFloat = compact ? 0  : 3
        let hPad:    CGFloat = compact ? 6  : 8
        let gap:     CGFloat = compact ? 4  : 6
        let iconSize:CGFloat = compact ? 12 : 15
        let backSize:CGFloat = compact ? 24 : 30
        let smallW:  CGFloat = compact ? 24 : 28   // 镜像
        let normW:   CGFloat = compact ? 26 : 32   // 边线、📌、联动、⚙
        let corner:  CGFloat = compact ? 4  : 6
        // 边线调节图标：trapezoid.and.line.vertical 为 iOS 15+，激活态用强调色区分

        let bar = HStack(spacing: gap) {
            // 返回按钮两级语义：
            //   1. 钻取单图（drillIn != nil）= 清 drillIn，恢复联动页面快照
            //   2. 联动多图（默认）= 关闭标的回到列表（单图模式由联动信息栏各格右侧 › 钻取进入）
            Button(action: {
                if draftSession.isActive {
                    // 试算期间锁定当前标的：返回键先弹提交/回退确认框
                    draftAlert = .confirm
                    return
                }
                if drillIn != nil {
                    // 1. 钻取单图 → 恢复联动页面（dualLink 本身未被清，仍是 true）
                    drillIn = nil
                    drillInSeries = nil
                    drillInLoading = false
                    cursorClearToken = UUID()
                    // 恢复快照：用户之前在联动页面打开的 cursorLinkEnabled / edgeAdjust / pinEnabled / 范围框模式
                    if let snap = drillInSnapshot {
                        cursorLinkEnabled = snap.cursorLinkEnabled
                        linkedReplayEnabled = snap.linkedReplayEnabled
                        edgeAdjust = snap.edgeAdjust
                        pinEnabled = snap.pinEnabled
                        // 先写选区再写开关：开关 on 时 base tile 的 onChange 会检查选区是否为空，
                        // 选区已恢复则不会被误判为「未初始化」而覆盖旧范围
                        linkSync.rangeSelection = snap.rangeSelection
                        rangeLinkEnabled = snap.rangeLinkEnabled
                    }
                    drillInSnapshot = nil
                } else {
                    // 2. 联动多图（默认）：关闭标的，回到自选/行情列表
                    onClose()
                }
            }) {
                Image(systemName: "chevron.left")
                    .font(.system(size: compact ? 13 : 16, weight: .semibold))
                    .foregroundColor(AppColors.textPrimary)
                    .frame(width: backSize, height: btnH)
                    .background(AppColors.cardHoverBackground)
                    .cornerRadius(corner)
            }
            .accessibilityIdentifier("kline.backButton")

            // 单图（普通单图 or 钻取单图）：在返回按钮右侧直接显示「标的名称 + 标的代码」，替代原先的独立信息栏
            if !compact {
                // 预览切换时用目标页标题，避免等当前页重建完成才更新（钻取单图切标不再滞后）
                Text(previewHeaderMeta?.name ?? effectiveName)
                    .font(.system(size: 14, weight: .bold))
                    .foregroundColor(AppColors.textPrimary)
                    .lineLimit(1)
                Text(previewHeaderMeta?.displayCode ?? effectiveCode)
                    .font(.system(size: 11))
                    .foregroundColor(AppColors.textTertiary)
                    .lineLimit(1)
            } else {
                // 联动多图：返回按钮右侧显示「联动模式 - 组合名/主标的名称 + 代码/视图数」
                if let combo = previewHeaderCombo ?? detailRouter.activeCombo {
                    (Text("联动模式 - ")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(AppColors.textPrimary)
                    + Text(combo.name)
                        .font(.system(size: 12, weight: .bold))
                        .foregroundColor(AppColors.textPrimary)
                    + Text("  \(combo.views.count)视图")
                        .font(.system(size: 10))
                        .foregroundColor(AppColors.textTertiary))
                        .lineLimit(1)
                } else {
                    (Text("联动模式 - ")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(AppColors.textPrimary)
                    + Text(previewHeaderMeta?.name ?? item.name)
                        .font(.system(size: 12, weight: .bold))
                        .foregroundColor(AppColors.textPrimary)
                    + Text("  \(previewHeaderMeta?.code ?? item.code)")
                        .font(.system(size: 10))
                        .foregroundColor(AppColors.textTertiary))
                        .lineLimit(1)
                }
            }

            // 训练态徽标（仅宽屏——横屏 848/iPad 徽标 ~310pt 与名称代码、按钮组同排放得下）：
            // 紧跟标的代码右侧，与联动指标数值栏同款 InfoPannerCenter（fixedSize 单行读数
            // 不换行不省略，超宽靠单指拖拽查看）；徽标段弹性占满剩余宽度（替换原 Spacer），
            // 右侧按钮组始终右对齐、位置与顺序和非训练态一致。
            // 竖屏（compactWidth）徽标不在此行——独立成行见下方 VStack 分支（用户指定位置：
            // 主图指标信息栏上方），工具栏行恢复与非训练态完全一致的 Spacer 布局。
            if trainingActive && !compactWidth {
                InfoPannerCenter {
                    trainingBadges
                }
                // 高度固定为按钮行高：内部是 GeometryReader（垂直贪婪），工具栏行高没有外部
                // 约束（联动 tile 行有外层 frame(height:)，这里没有），不夹紧会撑大工具栏行高、
                // 连带改变 TopBarHeightPreferenceKey 实测高度与信息栏偏移
                .frame(maxWidth: .infinity, minHeight: btnH, maxHeight: btnH)
            } else {
                Spacer()
            }

            // 「边」/📌 按钮：
            //   联动 + 光标联动开启：永远显示「边」（不出图钉）；
            //   联动 + 光标联动关闭：屏幕上有十字光标或范围框 → 显示📌（替换「边」，直到两者都消失）；
            //   单图状态（包括钻取单图）：始终显示📌，无光标时灰、不可点；有任意光标后可点→钉住第一个光标。
            if !cursorLinkOnly {
            if effectiveDual {
                if showsPinInLinkedToolbar {
                    // 屏幕上有十字光标或范围框：把「调整视图分割线」按钮临时换成📌，
                    // 直到十字光标与范围框都消失才恢复边线调节按钮
                    pinToolbarButton(iconSize: iconSize, btnH: btnH, width: normW,
                                     canPin: linkedHasCursor)
                } else {
                // 联动：显示边线调节图标（trapezoid.and.line.vertical）
                Button(action: {
                    let turningOn = !edgeAdjust
                    edgeAdjust = turningOn
                    // 开启边线调节即「清场」：终止当前联动光标会话。
                    // 各图表的本地光标由 onChange(of: suppressCrosshair) 清除；
                    // 但联动派生光标/双竖轴范围框由共享 cursorDate/sourceRange 驱动、
                    // 不依赖本地状态，必须在此显式清空——否则它们会在边线调节期间残留显示，
                    // 且期间点击被 suppressCrosshair 拦截、用户无法取消。关闭「边」不恢复。
                    if turningOn {
                        pinEnabled = false
                        linkSync.cursorDate = nil
                        linkSync.sourceRange = nil
                        linkSync.sourceID = nil
                        // 与范围框模式互斥：两套可拖覆盖层不能同时存在（见计划 D5）
                        rangeFallbackToken += 1
                        rangeLinkEnabled = false
                        linkSync.rangeSelection = nil
                    }
                }) {
                    // trapezoid.and.line.vertical 没有激活态语义，用强调色区分
                    Image(systemName: "trapezoid.and.line.vertical")
                        .font(.system(size: iconSize, weight: .bold))
                        .foregroundColor(edgeAdjust ? AppColors.accent : AppColors.textTertiary)
                        .frame(width: normW, height: btnH)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel(edgeAdjust ? "关闭边线调节" : "开启边线调节")
                }

                // 「多周期联动范围框」模式按钮：与光标联动互斥；开启后高亮，再次点击关闭
                Button(action: { toggleRangeLinkMode() }) {
                    Image(systemName: "arrow.left.and.right.square")
                        .font(.system(size: iconSize, weight: .bold))
                        .foregroundColor(rangeLinkEnabled
                                         ? AppColors.accent
                                         : (cursorLinkEnabled ? AppColors.textTertiary.opacity(0.35) : AppColors.textTertiary))
                        .frame(width: normW, height: btnH)
                        .contentShape(Rectangle())
                }
                .disabled(cursorLinkEnabled)
                .accessibilityLabel(rangeLinkEnabled ? "关闭多周期联动范围框" : "开启多周期联动范围框")
                .accessibilityIdentifier("kline.rangeLinkButton")
            } else {
                // 单图（含钻取）：始终显示📌按钮
                pinToolbarButton(iconSize: iconSize, btnH: btnH, width: normW,
                                 canPin: chartHasCursor)
            }
            }

            // 光标联动模式专属按钮组（速度档位 / 开始暂停 / 隐藏未来数据）：
            // 仅 cursorLinkOnly（联动 + 光标联动开启）时显示，位于光标联动按钮左侧；
            // 光标联动按钮保持最右，与之前「贴到最右侧图标按钮位置」一致。
            if cursorLinkOnly {
                // 回溯历史数据（默认关闭）：关闭 = 简单模式，仅按日期同步各周期（不分大小周期）十字光标；
                // 开启 = 完整联动复盘（大周期合成形成中K线 + 未来淡化、小周期双竖轴范围框）
                Button(action: toggleLinkedReplay) {
                    Image(systemName: "clock.arrow.circlepath")
                        .font(.system(size: iconSize, weight: .bold))
                        .foregroundColor(linkedReplayEnabled ? AppColors.accent : AppColors.textSecondary)
                        .frame(width: normW, height: btnH)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(linkedReplayEnabled ? "关闭回溯历史数据" : "开启回溯历史数据")
                .accessibilityIdentifier("kline.linkedReplayButton")

                // 自动播放速度档位：点击循环切换（0.5x / 1x / 2x / 4x），持久化到 UserDefaults
                Button(action: cycleLinkedPlaySpeed) {
                    Text(Self.linkedPlaySpeedOptions[linkedPlaySpeedIndex].label)
                        .font(.system(size: compact ? 10 : 11, weight: .bold, design: .monospaced))
                        .foregroundColor(AppColors.textSecondary)
                        .frame(width: normW + (compact ? 4 : 6), height: btnH)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("自动播放速度 \(Self.linkedPlaySpeedOptions[linkedPlaySpeedIndex].label)")

                // 开始 / 暂停：无光标时禁用（需先在任意视图点出光标）
                Button(action: toggleLinkedPlayback) {
                    Image(systemName: linkedPlayback.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: iconSize, weight: .bold))
                        .foregroundColor(linkedPlayback.isPlaying ? AppColors.accent : AppColors.textSecondary)
                        .frame(width: normW, height: btnH)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!linkedPlayback.isPlaying && !hasLinkCursor)
                .accessibilityLabel(linkedPlayback.isPlaying ? "暂停自动播放" : "开始自动播放")
            }

            // 联动按钮（personalhotspot）：
            //   普通单图（drillIn == nil）→ 进入联动模式
            //   钻取单图 → 禁用（此按钮不存在于钻取，因为 !effectiveDual 下仍为普通"进入联动"但意义上不应该操作，
            //     实际上钻取时 drillIn != nil，按当前需求：此按钮保持原样点击行为（进入联动会清理 drillIn 语义未定），
            //     简单起见，钻取单图时此按钮点进入联动=直接退出钻取+进入联动，我们先保持与单图一致即可；
            //   联动 → 切换光标联动开关 cursorLinkEnabled；
            Button(action: {
                // 与范围框模式互斥：范围框开启期间本按钮禁用（此处再兜底一次）
                guard !rangeLinkEnabled else { return }
                if !effectiveDual {
                    // 单图（含钻取） → 进入联动；若是钻取先清钻取状态+快照
                    if drillIn != nil {
                        drillIn = nil
                        drillInSeries = nil
                        drillInLoading = false
                        drillInSnapshot = nil
                    }
                    cursorLinkEnabled = false
                    pinEnabled = false
                    rangeFallbackToken += 1
                    rangeLinkEnabled = false
                    linkSync.rangeSelection = nil
                    withAnimation { dualLink = true }
                } else {
                    // 联动 → 切换光标联动开/关（进入按钮组；默认简单模式：仅按日期同步各周期十字光标，不回溯历史数据）
                    cursorLinkEnabled.toggle()
                    // 进入/退出时复位「回溯历史数据」，保证进入后默认为简单模式
                    linkedReplayEnabled = false
                    // 切换会清掉所有光标，固定光标状态一并复位（图钉只存在于「光标联动关闭」）
                    pinEnabled = false
                    cursorClearToken = UUID()
                    linkSync.cursorDate = nil
                    linkSync.sourceRange = nil
                    linkSync.sourceID = nil
                }
            }) {
                // personalhotspot 没有 .fill 变体：激活态由强调色区分
                Image(systemName: "personalhotspot")
                    .font(.system(size: iconSize, weight: .bold))
                    .foregroundColor(linkButtonColor(effectiveDual: effectiveDual))
                    .frame(width: normW, height: btnH)
                    .contentShape(Rectangle())
            }
            .disabled(effectiveDual && rangeLinkEnabled)
            .accessibilityLabel(
                !effectiveDual ? "进入联动模式"
                               : (cursorLinkEnabled ? "关闭光标联动（清除所有光标）" : "开启光标联动（所有视图按日期同步）"))

            if !cursorLinkOnly {
            // 镜像按钮：airplane.departure（正常）/ airplane.arrival（空头镜像）
            Button(action: {
                config.mainMirrored.toggle()
            }) {
                Image(systemName: config.mainMirrored ? "airplane.arrival" : "airplane.departure")
                    .font(.system(size: iconSize, weight: .bold))
                    .foregroundColor(config.mainMirrored ? AppColors.accent : AppColors.textTertiary)
                    .frame(width: smallW, height: btnH)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel(config.mainMirrored ? "关闭空头镜像" : "开启空头镜像")

            // K线设置
            Button(action: {
                withAnimation { showSettings = true }
            }) {
                Image(systemName: "gearshape")
                    .font(.system(size: iconSize))
                    .foregroundColor(AppColors.textTertiary)
                    .frame(width: normW, height: btnH)
                    .contentShape(Rectangle())
            }
            .accessibilityIdentifier("kline.settingsButton")

            // 快捷交易入口：位于设置按钮右侧，打开原悬浮按钮承载的快捷面板
            Button(action: onOpenQuickPanel) {
                Image(systemName: "bolt.fill")
                    .font(.system(size: iconSize))
                    .foregroundColor(AppColors.textTertiary)
                    .frame(width: normW, height: btnH)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("快捷交易")
            .accessibilityIdentifier("kline.quickPanelButton")

            // 指标试算按钮（默认关闭）：开启后当前标的进入草稿隔离试算，再点弹窗提交或回退
            if !trainingActive {
                DraftModeToolbarButton(iconSize: iconSize, btnH: btnH, width: normW) {
                    handleDraftButtonTap()
                }
            }
            }
        }
        .padding(.leading, hPad)
        .padding(.trailing, hPad)
        .padding(.vertical, vPad)

        // 竖屏训练态：训练徽标独立成行（用户验收反馈 2026-10-20）——位于工具栏行下方、
        // 信息栏/图表区上方，即**所有视图的主图指标信息栏上方**。独立全宽行（414−2×hPad
        // ≈ 398pt）容得下徽标单行 ~310pt 的完整读数（不再被名称/按钮挤压裁切）；
        // 仍包 InfoPannerCenter 以备徽标项未来增多超宽时可单指拖拽查看。
        // 挂在工具栏组内（而非 body 的 VStack）的原因：TopBarHeightPreferenceKey
        // 在本组外层测量，独立行高度自动计入 infoBarTopOffset——「边」分隔线覆盖层
        // 与搜索栏的 y 定位随之正确下移，无需另加偏移状态。
        return Group {
            if trainingActive && compactWidth {
                VStack(spacing: 0) {
                    bar
                    Rectangle()
                        .fill(AppColors.textTertiary.opacity(0.3))
                        .frame(height: 0.5)
                    InfoPannerCenter {
                        trainingBadges
                    }
                    .frame(height: compact ? 20 : 26)
                    .padding(.horizontal, hPad)
                }
            } else {
                bar
            }
        }
        .background(AppColors.pageBackground)
        // 测量工具栏行高度（供 infoBarTopOffset 对齐；竖屏训练态为含独立徽标行的整组高度）
        .background(
            GeometryReader { proxy in
                Color.clear.preference(key: TopBarHeightPreferenceKey.self,
                                       value: proxy.size.height)
            }
        )
    }

    /// 训练徽标：紧跟在顶栏「标的代码」右侧，单图与联动多图共用同一处（不再单独占一行）。
    /// 内容：训练中 / 已完成 + 笔（成交笔数）+ 高（区间最大涨幅）+ 低（区间最大回撤）+
    /// 振（训练振幅，无符号）+ 收（起始至今涨幅）+ 盈（训练账户盈亏）；
    /// 百分比项按涨跌着色（红涨绿跌），区间口径固定为 [起始训练日, 当前训练日]。
    @ViewBuilder
    private var trainingBadges: some View {
        if trainingActive {
            let stats = trainer.rangeStats
            HStack(spacing: 6) {
                Text(trainer.isFinished ? "训练已完成" : "训练中")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundColor(trainer.isFinished ? AppColors.textTertiary : AppColors.accent)
                badgeItem("笔", value: "\(stats.trades)", color: AppColors.textTertiary)
                badgeItem("高", value: percentText(stats.rally), color: signColor(stats.rally))
                badgeItem("低", value: percentText(stats.drawdown), color: signColor(stats.drawdown))
                // 振幅恒为非负，无正负号，用主色与「笔」的灰区分
                badgeItem("振", value: String(format: "%.2f%%", stats.amplitude), color: AppColors.textPrimary)
                badgeItem("收", value: percentText(stats.change), color: signColor(stats.change))
                badgeItem("盈", value: percentText(stats.pnl), color: signColor(stats.pnl))
            }
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
            .accessibilityIdentifier("training.badges")
        }
    }

    /// 单枚徽标：字母（灰色小字）+ 数值（按涨跌着色加粗）
    private func badgeItem(_ letter: String, value: String, color: Color) -> some View {
        HStack(spacing: 1) {
            Text(letter)
                .font(.system(size: 9, weight: .semibold))
                .foregroundColor(AppColors.textTertiary)
            Text(value)
                .font(.system(size: 10, weight: .bold))
                .foregroundColor(color)
        }
    }

    private func percentText(_ v: Double) -> String { String(format: "%+.2f%%", v) }
    private func signColor(_ v: Double) -> Color { v >= 0 ? upColor : downColor }
    /// 与 K 线主图同源的涨跌色（KlineChartView.upColor / downColor）
    private var upColor: Color { AppColors.marketUp }
    private var downColor: Color { AppColors.marketDown }

    /// 顶部第二行：信息栏（联动各视图标的代码+周期 / 单图：名称代码类型）
    /// width：整屏宽度（由最外层 GeometryReader 传入，避免在此函数内嵌 GeometryReader 导致布局溢出/错位）
    private func infoBarRow(width: CGFloat) -> some View {
        Group {
            if dualLink {
                // 联动：HStack(spacing:0) 按顺序排布各视图格子，每格宽度 = (right - left) 比例 × 整屏宽
                // 格子间竖线通过 overlay 在 exact x 位置绘制，与主图 dualSplitPositions 严格对齐
                infoLinkedRow(width: width)
                    .frame(height: 22)
            } else {
                // 单图：主图指标名称按钮保持在图表主图指标栏左侧，此处不重复显示
                HStack(spacing: 6) {
                    Text(item.name)
                        .font(.system(size: 14, weight: .bold))
                        .foregroundColor(AppColors.textPrimary)
                        .lineLimit(1)
                    Text(item.displayCode)
                        .font(.system(size: 11))
                        .foregroundColor(AppColors.textTertiary)
                        .lineLimit(1)
                    Spacer()
                    Text(item.type)
                        .font(.system(size: 10))
                        .foregroundColor(AppColors.textTertiary)
                        .lineLimit(1)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 3)
            }
        }
        .frame(width: width, height: dualLink ? 22 : nil, alignment: .leading)
        .background(AppColors.pageBackground)
        .overlay(
            // 信息栏与主图之间的分界线
            Rectangle()
                .fill(AppColors.textTertiary.opacity(0.3))
                .frame(height: 0.5),
            alignment: .bottom
        )
    }

    /// 联动信息栏：按视图数分格（与主图分隔线位置对齐，2/3/4视图均跟随 dualSplitPositions）
    ///
    /// ⚠️ 必须与 dualLinkArea 的 ForEach 完全对齐：两边都按 (offset → 第 N 格 → views[N] → views[N].index)
    /// 的顺序，然后「portal / 数据 / 渲染」全部用 views[N].index 访问。LinkedViewStore.configs(for:)
    /// 按 periods 顺序生成元素（index 恒等于数组下标），所以 offset == element.index 恒成立；
    /// 即便将来出现疏漏未排序，信息栏和 dualLinkArea 读同一个 views 数组的同一 offset，仍能保证
    /// 「显示名=该视图名」「显示周期=该视图 period」「chartSeries=该 tile identity 下的 series」
    /// 三者严格对齐，彻底消除「周线标签实际是月线数据」的错位观感。
    private func infoLinkedRow(width: CGFloat) -> some View {
        let views = linkedViews
        let count = max(views.count, 1)
        let dividers = config.dualDividers(for: count)
        let bounds = [0.0] + dividers + [1.0]
        return HStack(spacing: 0) {
            ForEach(Array(views.enumerated()), id: \.element.index) { i, v in
                let cellW = (bounds[i + 1] - bounds[i]) * Double(width)
                LinkedInfoCell(portal: tilePortal(at: v.index),
                               name: v.name,
                               code: v.displayCode,
                               isModified: isLinkedViewModified(v),
                               onReset: {
                                    // 重置按钮：先把该视图被拖动的信息行内容恢复默认对齐（行情数据行居中、指标数据栏左对齐），清拖动标记，再重置视图配置
                                    NotificationCenter.default.post(name: .klineInfoRowReset, object: nil, userInfo: ["idx": v.index])
                                    linkedStore.clearInfoRowPanned(owner: pageOwnerID, index: v.index)
                                    resetLinkedView(v)
                               },
                               resetID: "linked.resetButton.\(v.index)",
                               zoomID: "linked.zoomButton.\(v.index)",
                               onDrillIn: draftSession.isActive ? nil : {
                                    startDrillIn(metaID: v.metaID,
                                                 period: v.period,
                                                 name: v.name,
                                                 code: v.displayCode,
                                                 type: v.type)
                               },
                               onFitRange: rangeLinkEnabled ? {
                                    // 只广播给匹配 index 的 tile；该 tile 自行调整视口，不触碰共享选区
                                    NotificationCenter.default.post(name: .klineFitRange, object: nil,
                                                                    userInfo: ["idx": v.index])
                               } : nil,
                               fitID: "linked.fitRangeButton.\(v.index)")
                    .frame(width: CGFloat(cellW), height: 22, alignment: .leading)
            }
        }
        .frame(width: width, height: 22, alignment: .leading)
        // 格子间竖线：在 overlay 里按 bounds 比例精确定位 x，与主图分隔线一致
        .overlay(alignment: .topLeading) {
            if count >= 2 {
                ForEach(1..<count, id: \.self) { i in
                    let x = CGFloat(bounds[i]) * width
                    Rectangle()
                        .fill(AppColors.textTertiary.opacity(0.5))
                        .frame(width: 1, height: 22)
                        .position(x: x, y: 11)
                }
            }
        }
        .clipped()
    }

    /// 联动第 index 个视图的信息栏按钮桥接（越界兜底取最后一个，避免偶发崩溃）
    private func tilePortal(at index: Int) -> MainLegendPortal {
        tilePortals[min(max(index, 0), tilePortals.count - 1)]
    }

    // MARK: - 单视图重置（信息栏 arrow.counterclockwise 按钮）

    /// 联动视图第 slot 格的默认周期：与 setViewCount 生成规则一致（按 allCases 顺序取，
    /// slot 0=周线 1=月线 2=季线 3=年线，越界兜底周线）
    private func defaultLinkedPeriod(slot: Int) -> KlinePeriod {
        let periods = KlinePeriod.allCases
        return periods.indices.contains(slot) ? periods[slot] : .weekly
    }

    /// 视图配置是否偏离默认（周期偏离默认，或该视图信息行内容被拖动过）。
    /// 标的统一跟随当前主标的，不再参与判定；**按配置计算而非脏标记**：
    /// 设置页整组重置/改视图数量后各视图回到默认 → 自动变灰；手动改回默认也会自动变灰
    private func isLinkedViewModified(_ v: LinkedViewConfig) -> Bool {
        // 标的组合页的周期来自组合配置，不由全局联动布局管理 → 重置按钮不可用
        guard detailRouter.activeCombo == nil else { return false }
        return v.period != defaultLinkedPeriod(slot: v.index)
            || linkedStore.isInfoRowPanned(owner: pageOwnerID, index: v.index)
    }

    /// 单视图重置：恢复该视图默认周期（写回全局联动布局），tile 检测到 period 变化自动走加载流程
    /// （loading 转圈 = 重置过程反馈），完成后按钮自动变灰
    private func resetLinkedView(_ v: LinkedViewConfig) {
        guard detailRouter.activeCombo == nil, isLinkedViewModified(v) else { return }
        LinkedViewStore.shared.setPeriod(defaultLinkedPeriod(slot: v.index), forIndex: v.index)
    }

    /// 联动 tile 搜索选中标的（普通标的页）：切换当前打开标的（所有联动视图统一跟随）
    private func selectLinkedMainItem(_ meta: MetaItem) {
        guard !draftSession.isActive else { return }
        detailRouter.select(meta)
        applyLinkedMainItemChange(meta)
    }

    /// 卡片切换页面前的光标 / 联动残留清理（与旧切标逻辑同口径）。
    /// preserveDate 非 nil（光标联动播放进度中）时保留光标日期与来源信息，
    /// 新标的的各 tile 在 onAppear 按该日期重新定位，实现「切标保持播放进度日期位置」。
    private func clearPageSwitchStates(preserveDate: Int? = nil) {
        pinEnabled = false
        cursorClearToken = UUID()
        if let date = preserveDate {
            linkSync.cursorDate = date
            futureHideDate = linkedPlayback.isPlaying ? date : nil
        } else {
            linkSync.cursorDate = nil
            linkSync.sourceRange = nil
            linkSync.sourceID = nil
        }
        linkedCursorTiles.removeAll()
        chartHasCursor = false
    }

    /// 切标后按新页面视图校正来源视图身份/周期/范围（来源日期序列由来源 tile 在 onAppear 刷新）
    private func reconcileLinkSource(with views: [LinkedViewConfig], date: Int) {
        guard !views.isEmpty else { return }
        let target = views.first(where: { $0.index == linkSync.sourceID }) ?? views[0]
        linkSync.sourceID = target.index
        linkSync.sourcePeriod = target.period
        linkSync.sourceRange = KlinePeriod.periodDateRange(target.period, date: date)
    }

    /// 副图整体手势卡片切换：同分组内上一个 / 下一个标的或标的组合
    private func applyPageMove(_ dir: Int) {
        let tMove = CFAbsoluteTimeGetCurrent()
        guard !trainingActive, !draftSession.isActive else {
            switchProbe("detail.move skip dir=\(dir) training=\(trainingActive) draft=\(draftSession.isActive)")
            return
        }
        let wasCombo = detailRouter.activeCombo != nil
        let inDrill = drillIn != nil
        // 光标联动开启且有光标日期时保留播放进度日期（切换标的保持当前日期位置）
        let preserveDate: Int? = (effectiveDual && cursorLinkEnabled) ? linkSync.cursorDate : nil
        guard let page = detailRouter.movePage(dir) else {
            switchProbe("detail.move skip dir=\(dir) movePage=nil")
            return
        }
        switchProbe("detail.move start dir=\(dir) wasCombo=\(wasCombo) inDrill=\(inDrill) dual=\(effectiveDual) isLoading=\(isLoading) drillLoading=\(drillInLoading)")
        clearPageSwitchStates(preserveDate: preserveDate)
        previewHeaderMeta = nil
        previewHeaderCombo = nil
        switch page {
        case .combo(let combo):
            // 组合分组：整页切到下一个组合的联动多图（钻取态先退出钻取）
            drillIn = nil
            drillInSeries = nil
            drillInLoading = false
            drillInSnapshot = nil
            edgeAdjust = false
            rangeFallbackToken += 1
            rangeLinkEnabled = false
            linkSync.rangeSelection = nil
            dualLink = true
            if let next = detailRouter.item { item = next }
            if let date = preserveDate {
                reconcileLinkSource(with: combo.views.sorted { $0.index < $1.index }, date: date)
            }
            // 邻卡已预加载联动 tile，当前页直接无缝接管；静默刷新单图基础数据
            loadData(showLoading: false)
        case .meta(let next):
            if inDrill && !wasCombo, let d = drillIn {
                // 钻取单图：保持单图与当前钻取周期，切换同分组下一个标的
                item = next
                drillIn = (next.id, d.period, next.name, next.displayCode, next.type)
                if let cached = KlineNeighborSeriesCache.get(metaID: next.id, period: d.period) {
                    drillInSeries = cached
                    drillInLoading = false
                } else {
                    drillInLoading = true
                    drillInSeries = nil
                    if databaseManager.isLoaded {
                        queryDrillInSeries(metaID: next.id, period: d.period)
                    }
                }
                loadData(showLoading: false)
            } else {
                item = next
                if let date = preserveDate {
                    let hint = (name: next.name, code: next.code, type: next.type)
                    reconcileLinkSource(with: linkedStore.configs(for: next.id, nameHint: hint), date: date)
                }
                // 邻卡已预加载联动 tile：保持 isLoading 不重置，避免切换瞬间闪加载态
                loadData(showLoading: false)
            }
        }
        switchProbe("detail.move end dir=\(dir) meta=\(item.id) dual=\(effectiveDual) drill=\(drillIn != nil) isLoading=\(isLoading) drillLoading=\(drillInLoading) elapsed=\(probeMs(tMove))ms")
    }

    /// 联动模式下切换主标的：清掉旧标的的光标残留 + 切 item（各 tile 按新标的重新建槽加载）；
    /// 光标联动有进度日期时保留该日期位置。
    private func applyLinkedMainItemChange(_ next: MetaItem) {
        let preserveDate: Int? = (effectiveDual && cursorLinkEnabled) ? linkSync.cursorDate : nil
        pinEnabled = false
        cursorClearToken = UUID()
        if let date = preserveDate {
            linkSync.cursorDate = date
            futureHideDate = linkedPlayback.isPlaying ? date : nil
        } else {
            linkSync.cursorDate = nil
            linkSync.sourceRange = nil
            linkSync.sourceID = nil
        }
        linkedCursorTiles.removeAll()
        chartHasCursor = false
        item = next
        if let date = preserveDate {
            let hint = (name: next.name, code: next.code, type: next.type)
            reconcileLinkSource(with: linkedStore.configs(for: next.id, nameHint: hint), date: date)
        }
    }

    /// 当前页卡片内容（信息栏 + 图表区域）
    private func currentCardContent(width: CGFloat) -> some View {
        VStack(spacing: 0) {
            if !showCustomEditor && !showSystemEditor && effectiveDual {
                infoBarRow(width: width)
            }
            chartArea(pageWidth: width)
        }
        .background(AppColors.pageBackground)
    }

    /// 目标邻页是否已完成预渲染数据准备（共享槽有 series 或单图缓存命中）
    private func isNeighborPageReady(_ page: KlineCardPage) -> Bool {
        if page.isLinked {
            guard !page.views.isEmpty else {
                switchProbe("detail.neighborReady false page=\(page.id) reason=viewsEmpty")
                return false
            }
            for v in page.views {
                let s = linkedStore.slot(ownerMetaID: page.ownerID, tileIndex: v.index)
                if !(s.loadedMetaID == v.metaID && s.loadedPeriod == v.period
                     && s.series != nil && !s.isLoading) {
                    switchProbe("detail.neighborReady false page=\(page.id) tile=\(v.index) target=\(v.metaID)/\(v.period.rawValue) slot=\(s.loadedMetaID.map(String.init) ?? "-")/\(s.loadedPeriod?.rawValue ?? "-") seriesNil=\(s.series == nil) loading=\(s.isLoading) inFlight=\(s.inFlightMetaID.map(String.init) ?? "-")/\(s.inFlightPeriod?.rawValue ?? "-")")
                    return false
                }
            }
            return true
        } else {
            let p = page.drillPeriod ?? page.singlePeriod ?? config.selectedPeriod
            let hit = KlineNeighborSeriesCache.get(metaID: page.meta.id, period: p) != nil
            if !hit {
                switchProbe("detail.neighborReady false page=\(page.id) singleCacheMiss meta=\(page.meta.id) period=\(p.rawValue)")
            }
            return hit
        }
    }

    /// 依据导航目标与当前显示模式，构造相邻卡片的渲染描述
    private func makeCardPage(_ target: DetailRouter.Page) -> KlineCardPage {
        switch target {
        case .combo(let combo):
            let views = combo.views.sorted { $0.index < $1.index }
            let meta = views.first.map(DetailRouter.metaItem(for:)) ?? item
            return KlineCardPage(id: "combo-\(combo.id.uuidString)",
                                 meta: meta, views: views, isLinked: true,
                                 drillPeriod: nil, singlePeriod: nil,
                                 ownerID: combo.pageOwnerID)
        case .meta(let meta):
            if let d = drillIn {
                return KlineCardPage(id: "drill-\(meta.id)-\(d.period.rawValue)",
                                     meta: meta, views: [], isLinked: false,
                                     drillPeriod: d.period, singlePeriod: nil,
                                     ownerID: meta.id)
            }
            if effectiveDual {
                let hint = (name: meta.name, code: meta.code, type: meta.type)
                let views = linkedStore.configs(for: meta.id, nameHint: hint)
                let periodsKey = views.map { $0.period.rawValue }.joined(separator: "-")
                return KlineCardPage(id: "link-\(meta.id)-\(periodsKey)",
                                     meta: meta, views: views, isLinked: true,
                                     drillPeriod: nil, singlePeriod: nil,
                                     ownerID: meta.id)
            }
            let p = config.selectedPeriod
            return KlineCardPage(id: "single-\(meta.id)-\(p.rawValue)",
                                 meta: meta, views: [], isLinked: false,
                                 drillPeriod: nil, singlePeriod: p,
                                 ownerID: meta.id)
        }
    }

    private func chartArea(pageWidth: CGFloat) -> some View {
        ZStack {
            AppColors.pageBackground

            Group {
                if drillInLoading || (drillIn != nil && drillInSeries == nil && !isLoading) {
                    // 钻取加载中：显示转圈（避免钻取到空白时看起来卡住）
                    loadingView
                } else if isLoading {
                    loadingView
                } else if effectiveDual {
                    dualLinkArea()
                } else if effectiveSeries == nil {
                    emptyDataView
                } else if let s = effectiveSeries {
                    // metaID：钻取时 = drillIn.metaID（避免主图缓存被错误复用）；普通单图 = item.id
                    // period：钻取时 = drillIn.period；普通单图 = config.selectedPeriod
                    chartView(series: s,
                              period: effectivePeriod,
                              linked: false,
                              metaID: effectiveMetaID,
                              mainLegendPortal: mainLegendPortal,
                              cardSwitch: cardSwitch,
                              cardSwitchPageWidth: pageWidth)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// 双联动：左周线、右月线，十字光标按日期联动。
    /// 左右各用独立的副图模型（isolatedSubs），避免共享副图模型被不同数据长度的曲线互相覆盖。
    /// 中间分界线可分条按住拖动，调整对应两视图的宽度；占比持久记忆（config.dualSplitPositions）。
    /// 分界线是独立子视图，拖动时只重画分隔线本身（实时跟随、不重渲染左右图表，也不干扰图表手势），
    /// 松手才一次性把最终比例写入 config，图表随之调整。
    /// 双联动：按 LinkedViewStore 的全局布局横向排布 2/3/4 个视图（标的统一跟随当前主标的，每格独立周期）。
    /// 视图之间以细分界线分隔；副图一切周期（写回全局布局）、副图二切标的（切换当前主标的）。
    /// 2 个视图时「边」开启可拖动分界线调节左视图占比（保持既有功能）；3/4 视图等宽排列、仅显示划分界线。
    private func dualLinkArea() -> some View {
        GeometryReader { geo in
            let totalWidth = geo.size.width
            let views = linkedViews
            let count = views.count
            // 各分隔线位置（归一化）；2视图=[x]，3=[x1,x2]，4=[x1,x2,x3]
            let dividers = config.dualDividers(for: count)
            // 各视图左边界 = [0, d0, d1, ..., 1]
            let bounds = [0.0] + dividers + [1.0]
            ZStack(alignment: .topLeading) {
                HStack(spacing: 0) {
                    ForEach(Array(views.enumerated()), id: \.element.index) { i, v in
                        let left = CGFloat(bounds[i]) * totalWidth
                        let right = CGFloat(bounds[i + 1]) * totalWidth
                        // 最右侧视图 = 初始范围基准视图（用已取到的 views 判断，body 期不再读 store）
                        let cellW = right - left
                        tile(v, isRangeBaseTile: i == views.count - 1, pageWidth: totalWidth)
                            .frame(width: cellW, height: geo.size.height, alignment: .topLeading)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                // 视图之间的竖直分隔线（样式一致）
                ForEach(dividers.indices, id: \.self) { i in
                    Rectangle()
                        .fill(AppColors.textTertiary.opacity(0.5))
                        .frame(width: 1, height: geo.size.height)
                        .position(x: totalWidth * CGFloat(dividers[i]), y: geo.size.height / 2)
                        .allowsHitTesting(false)
                }
                // 注：可拖分隔线覆盖层由全局 linkedDividerOverlay 提供（横贯信息栏+主图）
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// 更新某视图数下第 i 条分隔线的位置，并写回持久化
    private func updateDivider(at index: Int, count: Int, to newPos: Double) {
        var dividers = config.dualDividers(for: count)
        guard index < dividers.count else { return }
        // 用相邻分隔线约束，避免越界翻转
        let lo = index == 0 ? 0.0 : (dividers[index - 1] + 0.02)
        let hi = index == dividers.count - 1 ? 1.0 : (dividers[index + 1] - 0.02)
        dividers[index] = min(hi, max(lo, newPos))
        config.dualSplitPositions = dividers
    }

    /// 单个联动视图块
    @ViewBuilder
    private func tile(_ v: LinkedViewConfig, isRangeBaseTile: Bool, pageWidth: CGFloat) -> some View {
        LinkedKlineTile(view: v,
                        ownerMetaID: pageOwnerID,
                        linkAutoCenter: v.index == 0,
                        suppressCrosshair: edgeAdjust,
                        // 所有 tile 共享同一个 cursorLinkEnabled / cursorClearToken / linkSync：
                        // 外层「联」字按钮统一控制光标联动开关、统一广播清光标
                        cursorLinkEnabled: cursorLinkEnabled,
                        linkReplayEnabled: linkedReplayEnabled,
                        cursorClearToken: cursorClearToken,
                        mainLegendPortal: tilePortal(at: v.index),
                        sharedLinkSync: linkSync,
                        // 训练态：各格右缘同样钳制到「日期 ≤ 训练日」的最后一根
                        trainingMaxDate: trainingMaxDateValue,
                        // 隐藏未来数据：各格右缘截断到当前光标日期并右对齐（训练态优先）
                        futureHideMaxDate: futureHideDate,
                        // 自动播放期间隐藏所有联动光标（暂停后恢复显示）
                        hideLinkedCursors: linkedPlayback.isPlaying,
                        // 训练态：各格主图同样绘制 B/S/T 信号标记（图表内部按本格周期做区间聚合）
                        trainingSignalMarks: trainingActive ? trainer.signalMarks : [:],
                        // 训练态：各格主图同样画出训练起始日竖轴（图表内部按本格周期聚合）
                        trainingStartDate: trainingActive ? trainer.startDate : nil,
                        // 行情页所选账户买卖点（按本格实际标的与周期聚合）
                        tradeSignals: tradeSignals(for: v.metaID),
                        // 多周期联动范围框：所有 tile 共享开关；只有最右侧视图发布初始范围
                        rangeLinkEnabled: rangeLinkEnabled,
                        isRangeBaseTile: isRangeBaseTile,
                        // 组合页禁用搜索切换（避免单个视图脱离组合配置）；试算期间锁定当前标的
                        allowsSearch: detailRouter.activeCombo == nil && !draftSession.isActive,
                        cardSwitch: cardSwitch,
                        cardSwitchPageWidth: pageWidth,
                        onSelectMainMeta: detailRouter.activeCombo == nil && !draftSession.isActive
                            ? { meta in selectLinkedMainItem(meta) } : nil,
                        showCustomEditor: $showCustomEditor,
                        showSystemEditor: $showSystemEditor,
                        editorOwnerIndex: $editorOwnerIndex,
                        onCursorChange: { has in
                            // 联动多图：按视图下标聚合「是否有光标」，供工具条决定显示📌 还是「边」
                            if has { linkedCursorTiles.insert(v.index) } else { linkedCursorTiles.remove(v.index) }
                            chartHasCursor = has
                        },
                        // 图钉开关交给各 tile：联动多图里由工具条的📌 按钮驱动（固定各视图现有光标）
                        pinEnabled: $pinEnabled)
    }

    private var loadingView: some View {
        VStack(spacing: 16) {
            ProgressView()
                .progressViewStyle(CircularProgressViewStyle(tint: AppColors.textTertiary))
            Text("正在加载行情数据...")
                .font(.system(size: 13))
                .foregroundColor(AppColors.textTertiary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(AppColors.pageBackground)
    }

    /// 设置面板：**全屏**展示
    /// 全屏设置页：顶部导航栏 + 纵向滚动内容。
    /// 视觉对齐个人中心：分组标题 + 深灰蓝卡片 + 语义分割线；选择项弹窗统一用 SelectionPopover。
    private func settingsOverlay(geometry: GeometryProxy) -> some View {
        ZStack {
            VStack(spacing: 0) {
                SettingsPanelHeader(title: "K线设置") {
                    withAnimation { showSettings = false }
                }

                if CompactWidth.isCompact(geometry.size.width) {
                    // 窄屏：顶部横向分类条，内容占满，避免左右分栏挤压
                    compactSectionBar
                    settingsSectionContent
                } else {
                    HStack(spacing: 0) {
                        settingsSidebar(width: settingsSidebarWidth(for: geometry.size.width))
                        Rectangle()
                            .fill(AppColors.separator)
                            .frame(width: 0.5)
                        settingsSectionContent
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .background(AppColors.pageBackground)

            // 统一单选弹窗（SelectionPopover 自带遮罩）：三处选择器共用同一组件
            if let picker = activeSettingsPicker {
                settingsSelectionPopover(picker)
                    .transition(.opacity)
                    .zIndex(2)
            }
        }
        .animation(.easeOut(duration: 0.15), value: activeSettingsPicker)
        .animation(.easeOut(duration: 0.15), value: selectedSettingsSection)
    }

    // MARK: - 左右分栏：左侧分类导航

    /// 侧栏宽度：宽屏 280、平板按比例收缩，最小 200
    private func settingsSidebarWidth(for totalWidth: CGFloat) -> CGFloat {
        min(280, max(200, totalWidth * 0.24))
    }

    private func settingsSidebar(width: CGFloat) -> some View {
        PageSidebar(width: width, background: AppColors.sidebarBackground) {
            VStack(spacing: 4) {
                ForEach(SettingsSection.allCases) { section in
                    settingsSidebarItem(section)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 12)
        }
    }

    /// 单个分类项：线性图标 + 名称；选中项蓝色文字/图标 + 深蓝灰圆角底
    private func settingsSidebarItem(_ section: SettingsSection) -> some View {
        SidebarRow(icon: section.icon,
                   title: section.title,
                   isSelected: selectedSettingsSection == section,
                   height: 56,
                   horizontalPadding: 12,
                   cornerRadius: 12,
                   spacing: 10,
                   iconSize: 16,
                   iconWeight: .medium,
                   iconWidth: 22,
                   fontSize: 15,
                   unselectedWeight: .regular,
                   selectedWeight: .semibold,
                   selectedBackground: AppColors.selectedBackground,
                   selectedTitleColor: AppColors.accent,
                   unselectedTitleColor: AppColors.textPrimary,
                   selectedIconColor: AppColors.accent,
                   unselectedIconColor: AppColors.textPrimary,
                   minimumScaleFactor: 0.8,
                   action: {
            withAnimation(.easeOut(duration: 0.15)) { selectedSettingsSection = section }
        })
    }

    /// 窄屏：顶部横向分类条（替代左侧栏，功能不丢）
    private var compactSectionBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(SettingsSection.allCases) { section in
                    let selected = selectedSettingsSection == section
                    Button {
                        withAnimation(.easeOut(duration: 0.15)) { selectedSettingsSection = section }
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: section.icon)
                                .font(.system(size: 14, weight: .medium))
                            Text(section.title)
                                .font(.system(size: 14, weight: selected ? .semibold : .regular))
                        }
                        .foregroundColor(selected ? AppColors.accent : AppColors.textPrimary)
                        .padding(.horizontal, 14)
                        .frame(height: 38)
                        .background(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .fill(selected ? AppColors.selectedBackground : Color.clear)
                        )
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
        }
        .background(AppColors.sidebarBackground)
    }

    // MARK: - 左右分栏：右侧内容区

    private var settingsSectionContent: some View {
        ScrollView(.vertical, showsIndicators: true) {
            VStack(alignment: .leading, spacing: 16) {
                // 分类标题 + 说明
                VStack(alignment: .leading, spacing: 3) {
                    Text(selectedSettingsSection.title)
                        .font(.system(size: 22, weight: .bold))
                        .foregroundColor(AppColors.textPrimary)
                    Text(selectedSettingsSection.subtitle)
                        .font(.system(size: 12))
                        .foregroundColor(AppColors.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                settingsSectionGroups
            }
            .padding(24)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(AppColors.pageBackground)
    }

    /// 当前分类下的设置卡片（沿用现有配置项与绑定，仅按分类归组）
    @ViewBuilder
    private var settingsSectionGroups: some View {
        switch selectedSettingsSection {
        case .general:
            SettingsGroupCard {
                SettingsSelectionRow(title: "行情周期",
                                     value: config.selectedPeriod.rawValue) {
                    DebugLogger.shared.log("[settings] 点击「行情周期」行")
                    activeSettingsPicker = .period
                }
                SettingsInsetDivider(leadingInset: 20)
                SettingsSelectionRow(title: "联动视图数量",
                                     value: linkedViewCount.label) {
                    DebugLogger.shared.log("[settings] 点击「联动视图数量」行")
                    activeSettingsPicker = .viewCount
                }
            }
        case .display:
            SettingsGroupCard {
                SettingsSelectionRow(title: "K线类型",
                                     value: config.chartStyle.rawValue) {
                    DebugLogger.shared.log("[settings] 点击「K线类型」行")
                    activeSettingsPicker = .chartStyle
                }
                SettingsInsetDivider(leadingInset: 20)
                SettingsToggleRow(title: "跳空缺口",
                                  subtitle: "在 K 线之间标出跳空缺口区域",
                                  isOn: $config.displaySettings.showGap)
                SettingsInsetDivider(leadingInset: 20)
                SettingsToggleRow(title: "缺口回补后消失",
                                  subtitle: "开启时缺口被回补后整体隐藏；关闭时仅截止，保留形成区",
                                  isOn: $config.displaySettings.gapDisappearAfterFill)
                SettingsInsetDivider(leadingInset: 20)
                SettingsToggleRow(title: "最新价线",
                                  subtitle: "在最新收盘价位置绘制水平虚线",
                                  isOn: $config.displaySettings.showLatestPriceLine)
                SettingsInsetDivider(leadingInset: 20)
                SettingsToggleRow(title: "指标不挤压K线",
                                  subtitle: "主图价格范围仅按 K 线计算；关闭后指标线会撑大范围",
                                  isOn: $config.displaySettings.indicatorNotSqueezeKline)
                SettingsInsetDivider(leadingInset: 20)
                SettingsToggleRow(title: "裸 K",
                                  subtitle: "开启后只显示 K 线、隐藏全部主图指标",
                                  isOn: $config.showBareK)
                SettingsInsetDivider(leadingInset: 20)
                SettingsToggleRow(title: "悬浮按钮",
                                  subtitle: isTraining ? "训练模式下常驻开启，不可关闭"
                                                       : "开启后在 K 线页面显示悬浮按钮；关闭时禁用且不显示（默认关闭）",
                                  isOn: isTraining ? .constant(true) : $config.showFloatingAccessory,
                                  accessibilityIdentifier: "kline.settings.floatingAccessory.toggle")
                    .disabled(isTraining)
            }
        case .visibleCount:
            SettingsGroupCard {
                VStack(spacing: 0) {
                    ForEach(Array(KlinePeriod.allCases.enumerated()), id: \.element) { idx, period in
                        if idx > 0 { SettingsInsetDivider(leadingInset: 20) }
                        SettingsSelectionRow(title: period.rawValue,
                                             value: "\(config.visibleCountOption(for: period))") {
                            DebugLogger.shared.log("[settings] 点击「\(period.rawValue) K线数量」行")
                            activeSettingsPicker = .visibleCount(period)
                        }
                    }
                }
            }
        }
    }

    /// 按当前选择器种类构建统一的 SelectionPopover（K 线设置三处共用）
    @ViewBuilder
    private func settingsSelectionPopover(_ picker: SettingsPicker) -> some View {
        switch picker {
        case .period:
            SelectionPopover(
                title: "选择行情周期",
                items: KlinePeriod.allCases,
                selection: config.selectedPeriod,
                titleFor: { $0.rawValue },
                onSelect: { newValue in
                    DebugLogger.shared.log("[picker] 行情周期选择: \(newValue.rawValue)")
                    withAnimation { config.selectedPeriod = newValue }
                },
                onClose: { activeSettingsPicker = nil }
            )
        case .viewCount:
            SelectionPopover(
                title: "选择联动视图数量",
                items: LinkedViewCount.allCases,
                selection: linkedViewCount,
                titleFor: { $0.label },
                footerActions: [
                    SelectionPopoverAction(title: "重置为默认配置", isDestructive: true) {
                        DebugLogger.shared.log("[picker] 联动视图数量: 点击重置")
                        LinkedViewStore.shared.reset()
                    }
                ],
                onSelect: { count in
                    DebugLogger.shared.log("[picker] 联动视图数量选择: \(count.rawValue) → \(count.label)")
                    LinkedViewStore.shared.setViewCount(count)
                },
                onClose: { activeSettingsPicker = nil }
            )
        case .visibleCount(let period):
            SelectionPopover(
                title: "\(period.rawValue) K线数量",
                items: ChartConfigStore.visibleCountOptions.map { VisibleCountOption(value: $0) },
                selection: VisibleCountOption(value: config.visibleCountOption(for: period)),
                titleFor: { "\($0.value)" },
                onSelect: { option in
                    DebugLogger.shared.log("[picker] \(period.rawValue) K线数量: \(option.value)")
                    config.setVisibleCount(option.value, for: period)
                },
                onClose: { activeSettingsPicker = nil }
            )
        case .chartStyle:
            SelectionPopover(
                title: "选择 K 线类型",
                items: ChartStyle.allCases,
                selection: config.chartStyle,
                titleFor: { $0.rawValue },
                onSelect: { newValue in
                    DebugLogger.shared.log("[picker] K线类型选择: \(newValue.rawValue)")
                    withAnimation { config.chartStyle = newValue }
                },
                onClose: { activeSettingsPicker = nil }
            )
        }
    }

    private func chartView(series: ChartSeries, period: KlinePeriod, linked: Bool, isolated: Bool = false,
                           linkAutoCenter: Bool = false, suppressCrosshair: Bool = false,
                           metaID: Int? = nil,   // nil = 用默认 item.id；钻取时传目标 metaID
                           mainLegendPortal: MainLegendPortal? = nil,
                           cardSwitch: KlineCardSwitchController? = nil,
                           cardSwitchPageWidth: CGFloat = 0) -> some View {
        KlineChartView(series: series, chartStyle: $config.chartStyle, displaySettings: $config.displaySettings,
                       showCustomEditor: $showCustomEditor, showSystemEditor: $showSystemEditor,
                       metaId: metaID ?? item.id, period: period,
                       isolatedSubs: isolated, linkAutoCenter: linkAutoCenter,
                       // 单视图：cursorLinkEnabled 无意义，传 false（不传也有默认值）；
                       // 联动：此处 helper 仅单图分支在使用 → 传 false；tile 分支自己传 cursorLinkEnabled
                       cursorLinkEnabled: linked && cursorLinkEnabled,
                       linkReplayEnabled: linked && cursorLinkEnabled && linkedReplayEnabled,
                       cursorClearToken: cursorClearToken,
                       isTrainingMode: trainingMaxDateValue != nil,
                       // 单图：保留"额"字段显示；联动 tile 分支传入 true 隐藏
                       hideQuoteTurnover: false,
                       // 训练态右边界：右缘钳制到训练日（nil = 正常模式）
                       trainingMaxDate: trainingMaxDateValue,
                       // 训练态主图买卖信号（B/S/T）：非训练态为空
                       trainingSignalMarks: trainingActive ? trainer.signalMarks : [:],
                       // 训练态主图：训练起始日竖轴 + 顶部「起始 YYYYMMDD」标签（nil = 非训练态）
                       trainingStartDate: trainingActive ? trainer.startDate : nil,
                       // 行情页所选账户买卖点（模拟成交 + 交割单）
                       tradeSignals: tradeSignals(for: metaID ?? item.id),
                       cardSwitch: cardSwitch,
                       cardSwitchPageWidth: cardSwitchPageWidth,
                       onPeriodPrefetched: { finished in
                           // 当前周期已全部算完：后台继续预计算其它未计算周期（不切换可见周期）
                           prefetchOtherPeriods(excluding: finished)
                       },
                       pinEnabled: $pinEnabled,
                       onHasCursorChange: { has in
                           chartHasCursor = has
                       },
                       suppressCrosshair: suppressCrosshair,
                       // 单图：副图二指标栏右侧也显示 🔍（与联动多图一致），点击打开覆盖式搜索栏切换标的；
                       // 训练态 / 组合页屏蔽搜索
                       showSubTwoSearchButton: trainingMaxDateValue == nil && detailRouter.activeCombo == nil && !draftSession.isActive,
                       onSubTwoSearch: {
                           showSearch = true
                           // 打开搜索栏时弹起系统键盘
                           DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                               searchFocused = true
                           }
                       },
                       mainLegendPortal: mainLegendPortal,
                       linkSync: linked ? linkSync : nil,
                       initialVisibleCount: config.visibleCount(for: period),
                       // 单图（含钻取单图）即主格：消费悬浮按钮转圈发出的光标命令
                       isMainTile: true)
            .id(series.sorted)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var emptyDataView: some View {
        VStack(spacing: 16) {
            Image(systemName: "chart.bar.xaxis")
                .font(.system(size: 48))
                .foregroundColor(AppColors.textTertiary)

            Text("暂无K线数据")
                .foregroundColor(AppColors.textTertiary)

            Text("\(item.name) (\(item.code))")
                .font(.system(size: 12))
                .foregroundColor(AppColors.textTertiary)
        }
        .frame(maxHeight: .infinity)
        .frame(maxWidth: .infinity)
        .background(AppColors.pageBackground)
    }

    private func loadData(showLoading: Bool = true) {
        // 数据库未就绪时先不查询，等待 isLoaded 触发
        guard databaseManager.isLoaded else {
            isLoading = true
            return
        }
        // 热刷新（增量库内容变化）时 showLoading=false：不切转圈、不清图例标题，静默换数据
        if showLoading {
            isLoading = true
            // 图表将重建，先清空信息栏按钮标题，避免短暂显示旧周期指标
            mainLegendPortal.title = ""
        }
        let tLoad = CFAbsoluteTimeGetCurrent()
        let logMetaID = item.id
        switchProbe("detail.loadData start meta=\(logMetaID) showLoading=\(showLoading)")

        // 后台串行加载并预计算指标（全量历史），避免阻塞主线程。
        // 周/月/季/年线表可能不存在，不存在时对应查询返回空、series 为 nil
        DispatchQueue.global(qos: .userInitiated).async {
            let tDB = CFAbsoluteTimeGetCurrent()
            let weekly = databaseManager.fetchWeeklyData(metaId: item.id)
            let monthly = databaseManager.fetchMonthlyData(metaId: item.id)
            let quarterly = databaseManager.fetchquarterlyData(metaId: item.id)
            let yearly = databaseManager.fetchYearlyData(metaId: item.id)
            let dbMs = probeMs(tDB)

            DispatchQueue.main.async {
                let tApply = CFAbsoluteTimeGetCurrent()
                self.weeklySeries = weekly.isEmpty ? nil : ChartSeries(data: weekly)
                self.monthlySeries = monthly.isEmpty ? nil : ChartSeries(data: monthly)
                self.quarterlySeries = quarterly.isEmpty ? nil : ChartSeries(data: quarterly)
                self.yearlySeries = yearly.isEmpty ? nil : ChartSeries(data: yearly)
                self.isLoading = false
                switchProbe("detail.loadData done meta=\(logMetaID) rows=[\(weekly.count),\(monthly.count),\(quarterly.count),\(yearly.count)] db=\(dbMs)ms mainApply=\(probeMs(tApply))ms total=\(probeMs(tLoad))ms")
            }
        }
    }

    /// 当前周期已全部算完后，在后台继续预计算其它未计算周期：
    /// 结果写入 ChartCacheStore，用户切到该周期时由 K 线图直接从缓存恢复，无需等待。
    /// 只处理已加载出数据、且尚未标记预计算完成的周期；不切换可见周期。
    /// 注意：当前正在显示的周期由可见 K 线图自己分块预计算，后台只补「不可见」的周期，
    /// 避免后台提前把可见周期标记为完成、与可见视图的进行中计算产生竞态
    private func prefetchOtherPeriods(excluding finished: KlinePeriod) {
        // 试算期间只维护当前标的副本缓存；持久化全量缓存关闭时不做其它周期预取
        guard !draftSession.isActive else { return }
        let metaId = item.id
        let visible = config.selectedPeriod
        for period in KlinePeriod.allCases where period != finished && period != visible {
            let data: [KlineItem]?
            switch period {
            case .weekly: data = weeklySeries?.sorted
            case .monthly: data = monthlySeries?.sorted
            case .quarterly: data = quarterlySeries?.sorted
            case .yearly: data = yearlySeries?.sorted
            }
            guard let data, !data.isEmpty else { continue }
            // 是否已预计算、配置是否已过期，由 KlineChartView.prefetchOtherPeriod 内部判断
            KlineChartView.prefetchOtherPeriod(metaId: metaId, period: period, data: data)
        }
    }

    /// 钻取单图：为任意 (metaID, period) 后台查询 K 线，结果写入 drillInSeries；
    /// 若 DB 未就绪则立即返回（isLoaded 变化后会由上层 retry 触发）。
    private func startDrillIn(metaID: Int, period: KlinePeriod,
                              name: String, code: String, type: String) {
        guard !draftSession.isActive else { return }
        // 1. 立即设置钻取状态：触发 effectiveDual=false，整页立刻切到单图布局（工具栏显示该标的信息）
        //    先 snapshot 再清，保证 snapshot 记录的是进入前的真实联动状态
        drillInSnapshot = (cursorLinkEnabled: cursorLinkEnabled,
                           linkedReplayEnabled: linkedReplayEnabled,
                           edgeAdjust: edgeAdjust,
                           pinEnabled: pinEnabled,
                           rangeLinkEnabled: rangeLinkEnabled,
                           rangeSelection: linkSync.rangeSelection)
        drillIn = (metaID, period, name, code, type)
        drillInLoading = true
        drillInSeries = nil
        // 2. 清联动残留状态（光标、边调、禁止的 pin、范围框）；dualLink 本身保留（用于返回联动时恢复）
        edgeAdjust = false
        pinEnabled = false
        rangeFallbackToken += 1
        rangeLinkEnabled = false
        linkSync.cursorDate = nil
        linkSync.sourceRange = nil
        linkSync.sourceID = nil
        linkSync.rangeSelection = nil
        cursorClearToken = UUID()

        if let cached = KlineNeighborSeriesCache.get(metaID: metaID, period: period) {
            drillInSeries = cached
            drillInLoading = false
            return
        }
        guard databaseManager.isLoaded else { return }   // DB 就绪后 onChange 会重试
        queryDrillInSeries(metaID: metaID, period: period)
    }

    /// 后台查询钻取目标 K 线并写回 series。
    /// 只做「查 + 写」，不触碰钻取状态机（snapshot / 光标 / 联动），供热刷新复用。
    private func queryDrillInSeries(metaID: Int, period: KlinePeriod) {
        DispatchQueue.global(qos: .userInitiated).async {
            let data: [KlineItem]
            switch period {
            case .weekly:  data = self.databaseManager.fetchWeeklyData(metaId: metaID)
            case .monthly: data = self.databaseManager.fetchMonthlyData(metaId: metaID)
            case .quarterly: data = self.databaseManager.fetchquarterlyData(metaId: metaID)
            case .yearly:  data = self.databaseManager.fetchYearlyData(metaId: metaID)
            }
            DispatchQueue.main.async {
                let series = data.isEmpty ? nil : ChartSeries(data: data)
                self.drillInSeries = series
                self.drillInLoading = false
                if let series {
                    KlineNeighborSeriesCache.set(metaID: metaID, period: period, series: series)
                }
            }
        }
    }
}

/// 联动信息栏单个格子：主图指标名称按钮（最左侧）+ 标的名称 + 标的代码 + 最右"钻取单图"按钮。
/// 独立观察 portal，指标标题变化只刷新本格子，不影响其它视图。
/// layoutPriority: 按钮（不截断，保持完整显示）> 名称（允许缩小）> 代码（允许缩小）；
/// name/code 加 minimumScaleFactor：宽度不足时先缩小字号，最后万不得已才尾部截断，
/// 按钮不缩放不截断、标题"周线"多长都完整显示。
/// onDrillIn 非 nil 时在最右侧显示 22×22 chevron.right 灰色按钮：点击进入该格子的单图模式。
private struct LinkedInfoCell: View {
    @ObservedObject var portal: MainLegendPortal
    let name: String
    let code: String
    /// 单视图重置：视图配置被改过（切标的/调周期）时高亮可点，点击恢复该视图默认配置；
    /// 样式对齐副图一指标栏 arrow.right 按钮（22×22、12pt semibold、灰0.35/蓝）
    var isModified: Bool = false
    var onReset: (() -> Void)? = nil
    /// 重置按钮的 UI 测试定位标识（按视图索引区分，如 "linked.resetButton.0"）
    var resetID: String = "linked.resetButton"
    /// 主图放大按钮的 UI 测试定位标识（按视图索引区分）
    var zoomID: String = "linked.zoomButton"
    /// 点击最右侧 chevron 按钮时触发；nil 时不显示钻取按钮
    var onDrillIn: (() -> Void)? = nil
    /// 适配范围框（仅「多周期联动范围框模式」下由外层传入非 nil）；nil 时不显示该按钮
    var onFitRange: (() -> Void)? = nil
    /// 适配范围框按钮的 UI 测试定位标识（按视图索引区分）
    var fitID: String = "linked.fitRangeButton"

    var body: some View {
        HStack(spacing: 4) {
            IndicatorNameButton(title: portal.title,
                                onTap: { portal.onTap?() })
                .layoutPriority(2)
            Text(name)
                .font(.system(size: 12, weight: .bold))
                .foregroundColor(AppColors.textPrimary)
                .lineLimit(1)
                .minimumScaleFactor(0.55)
                .layoutPriority(1)
            Text(code)
                .font(.system(size: 10))
                .foregroundColor(AppColors.textTertiary)
                .lineLimit(1)
                .minimumScaleFactor(0.55)
                .layoutPriority(0.5)
            Spacer(minLength: 6)
            if let onReset {
                Button(action: onReset) {
                    Image(systemName: "arrow.counterclockwise")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(isModified ? AppColors.accent : AppColors.textTertiary.opacity(0.35))
                        .frame(width: 22, height: 22, alignment: .center)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!isModified)
                .accessibilityIdentifier(resetID)
                // 默认（未修改）不高亮但保持可见的灰色禁用态，与副图一 arrow.right 按钮一致
            }
            if let onFitRange {
                // 适配范围框：仅调整本视图视口，让共享选区对应的双竖线范围完整入屏
                Button(action: onFitRange) {
                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(AppColors.textTertiary.opacity(0.7))
                        .frame(width: 22, height: 22, alignment: .center)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("适配范围框")
                .accessibilityIdentifier(fitID)
            }
            if portal.zoomState.show, let onZoomTap = portal.onZoomTap {
                // 主图放大按钮：与单图主图栏同一图标/高亮/无障碍语义，仅作用于本格
                // （放大 = 隐藏本格副图、主图裸K占满本格并全显本格全部K线）
                Button(action: onZoomTap) {
                    Image(systemName: portal.zoomState.icon)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundColor(portal.zoomState.active ? AppColors.accent : AppColors.textTertiary)
                        .frame(width: 22, height: 22, alignment: .center)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(portal.zoomState.accessibilityLabel)
                .accessibilityIdentifier(zoomID)
            }
            if let onDrillIn {
                Button(action: onDrillIn) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(AppColors.textTertiary.opacity(0.7))
                        .frame(width: 22, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 4)
    }
}

// MARK: - 指标试算按钮 / 提交进度遮罩

/// 右上角指标试算按钮：默认灰色关闭；开启后高亮为强调色，再点弹出提交/回退确认框
private struct DraftModeToolbarButton: View {
    let iconSize: CGFloat
    let btnH: CGFloat
    let width: CGFloat
    let onTap: () -> Void

    @ObservedObject private var draft = IndicatorDraftSession.shared

    var body: some View {
        Button(action: onTap) {
            Image(systemName: "testtube.2")
                .font(.system(size: iconSize))
                .foregroundColor(draft.isActive ? AppColors.accent : AppColors.textTertiary)
                .frame(width: width, height: btnH)
                .contentShape(Rectangle())
        }
        .disabled(draft.isCommitting)
        .opacity(draft.isCommitting ? 0.35 : 1)
        .accessibilityLabel(draft.isActive ? "指标试算中，点击提交或取消" : "开启指标试算")
        .accessibilityIdentifier("kline.draftModeButton")
    }
}
