//
//  LinkedKlineTile.swift
//  Kline
//
//  联动多视图中的单个视图块：标的统一跟随当前打开标的，周期由联动布局（全局配置）指定；
//  自行加载该标的该周期的数据并渲染 KlineChartView。副图整体手势由详情页统一接管切换标的；
//  副图二 🔍 搜索切换当前打开标的（所有视图跟随；标的组合页禁用）。
//
//  Created by 孙楚昆 on 2026/8/31.
//

import SwiftUI
import UIKit
import Combine

/// 联动单视图块：负责加载数据 + 渲染图表 + 副图搜索
struct LinkedKlineTile: View {
    /// 当前视图的配置（标的跟随当前主标的 + 本格周期），父层驱动；变化时本视图重新加载
    var view: LinkedViewConfig
    /// 当前主标的 metaID（运行时 tile 数据槽 / 信息行拖动标记按它分桶；联动布局持久化不再按标的）
    let ownerMetaID: Int
    /// 历史保留参数：早期左右不对称联动时仅第一个（左）视图据此居中。当前所有视图联动一律居中，
    /// 该值图表内部已不读取，仅沿调用链透传（仍按 v.index == 0 传入以保持调用形态）
    let linkAutoCenter: Bool
    /// 当前是否处于「边」边线调节（禁止十字光标）
    let suppressCrosshair: Bool
    /// 光标联动总开关：true → 本视图 publish/applyLink；false → 各视图光标独立
    let cursorLinkEnabled: Bool
    /// 联动「回溯历史数据」开关：false（默认）= 仅按日期同步各周期十字光标；true = 完整联动复盘
    var linkReplayEnabled: Bool = false
    /// 清光标广播令牌（外层切换光标联动开关/退出联动时更新）
    let cursorClearToken: UUID
    /// 信息栏「主图指标按钮」桥接（由详情页持有并渲染，本视图转交给图表同步标题/点击行为）
    let mainLegendPortal: MainLegendPortal
    /// 多视图共享的 DualLinkSync 联动同步对象：所有 tile 共用同一个，光标 publish/apply 才能真正互通
    let sharedLinkSync: DualLinkSync
    /// 训练态右边界日期（YYYYMMDD；nil = 正常模式）：透传给内部 K 线图，把右缘锁到「日期 ≤ 训练日」的最后一根
    var trainingMaxDate: Int? = nil
    /// 隐藏未来数据时的右缘截断日期（光标联动「隐藏未来」开关；训练态优先）
    var futureHideMaxDate: Int? = nil
    /// 自动播放期间隐藏所有联动光标（暂停后恢复显示）
    var hideLinkedCursors: Bool = false
    /// 训练态买卖信号标记（key = 训练日 YYYYMMDD）：透传给内部 K 线图，
    /// 由图表按本格自身周期做区间聚合后绘制 B/S/T，保证多图各周期视图同样可见
    var trainingSignalMarks: [Int: TrainSignalMark] = [:]
    /// 训练起始日（YYYYMMDD；nil = 非训练态）：透传给内部 K 线图，在本格画出训练区间左端竖轴
    var trainingStartDate: Int? = nil
    /// 行情页所选账户的买卖点信号（key = 成交日 YYYYMMDD）：透传给内部 K 线图按本格周期聚合绘制
    var tradeSignals: [Int: SimTradeSignal] = [:]
    /// 多周期联动范围框模式总开关：透传给内部 K 线图
    var rangeLinkEnabled: Bool = false
    /// 是否最右侧视图（初始范围基准视图）：只有它负责发布初始范围
    var isRangeBaseTile: Bool = false
    /// 是否允许副图二 🔍 搜索切换标的（标的组合页关闭，避免单个视图脱离组合配置）
    var allowsSearch: Bool = true
    /// 副图整体手势切换标的的共享控制器 + 整页宽度
    var cardSwitch: KlineCardSwitchController? = nil
    var cardSwitchPageWidth: CGFloat = 0
    /// 副图二搜索选中标的：上抛父层切换「当前打开标的」（所有联动视图统一跟随）
    var onSelectMainMeta: ((MetaItem) -> Void)? = nil

    /// 本格加载目标（owner + 格下标 + 标的 + 周期）：SwiftUI 复用视图时用它作为 onChange 的新值，
    /// 不依赖旧快照 self.ownerMetaID / self.view，避免切标后把数据写进旧 owner 槽导致新页一直转圈。
    private struct TileTarget: Equatable {
        let owner: Int
        let index: Int
        let metaID: Int
        let period: KlinePeriod
    }
    private var tileTarget: TileTarget {
        TileTarget(owner: ownerMetaID, index: view.index, metaID: view.metaID, period: view.period)
    }

    @Binding var showCustomEditor: Bool
    @Binding var showSystemEditor: Bool
    /// 当前正在编辑公式的联动视图下标（由详情页持有）；仅 self 下标与之相等时才全屏弹出编辑器
    @Binding var editorOwnerIndex: Int?

    let onCursorChange: (Bool) -> Void
    /// 📌 固定光标开关：联动多图里由详情页工具条传入真实绑定（固定各视图现有光标）
    var pinEnabled: Binding<Bool> = .constant(false)

    @ObservedObject private var databaseManager = DatabaseManager.shared
    @ObservedObject private var linkedStore = LinkedViewStore.shared
    @ObservedObject private var config = ChartConfigStore.shared

    /// ⚠️ 历史遗留（保留字段，实际 series/isLoading 现在统一走 linkedStore.tileData 共享槽）
    /// 旧 @State chartSeries / isLoading 因 .id 重建时跨实例生命周期丢失，造成
    /// 「SWIPE_IMMEDIATE_LOAD 在旧实例写入正确 series → onAppear 新实例读不到 → 再次查 DB」
    /// 的竞态。保留这些字段只为兼容可能存在的引用点；实际读写均通过 currentSlot/currentSeries。
    @State private var chartSeries: ChartSeries? = nil
    @State private var isLoading = true
    /// 递增加载序号：丢弃过期异步结果，避免快速切周期时旧结果覆盖新周期数据
    @State private var loadTicket = 0

    /// 当前视图对应的共享数据槽（读写全部走这里）
    private var currentSlot: LinkedTileDataSlot {
        linkedStore.slot(ownerMetaID: ownerMetaID, tileIndex: view.index)
    }
    /// 当前用于渲染的 series：共享槽最新值，无则 fallback 到本地 @State
    private var currentSeries: ChartSeries? {
        let s = currentSlot
        if s.loadedMetaID == view.metaID, s.loadedPeriod == view.period {
            return s.series  // 槽中是本次(metaID,period)的结果：直接采用
        }
        // 槽中目标对不上（比如刚切完还没写入，或遗留旧结果）：退回到本地 @State
        return chartSeries
    }
    /// 当前用于显示加载占位的 isLoading：共享槽值（含在途/加载中标记）OR 本地值
    private var currentLoading: Bool {
        let s = currentSlot
        if s.loadedMetaID == view.metaID, s.loadedPeriod == view.period {
            return s.isLoading  // 目标匹配 → 以槽为准
        }
        return s.isLoading || isLoading
    }

    /// 副图二 🔍 搜索栏是否展开
    @State private var showSearch = false
    @State private var searchText = ""
    @FocusState private var searchFocused: Bool
    // Full 键盘避让：键盘 Full/缩小 状态 + 输入行底部全局 y（供结果面板限高计算）
    @ObservedObject private var kbDock = KeyboardDockState.shared
    @State private var inputRowBottomY: CGFloat = 0

    var body: some View {
        Group {
            if currentLoading {
                AppColors.pageBackground
                    .overlay(ProgressView().progressViewStyle(CircularProgressViewStyle(tint: AppColors.textTertiary)))
            } else if let series = currentSeries {
                kline(series: series)
            } else {
                emptyView
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // 身份绑定：同一 owner 下，每一格 (index, metaID, period) 有唯一 SwiftUI identity。
        //
        // 必须把 metaID 和 period 也纳入 identity 的原因：iOS 16 的 onChange(of:) 对 struct let
        // 形参属性的"回调里读 self.view.* 永远是旧快照"这个坑不可修（Task.yield/async 之后
        // self.view 仍然指向调用 onChange 前的旧 view 值，日志已反复实锤）。与其继续在 onChange
        // 上绕弯路，不如直接让 SwiftUI 在「视图的语义 (标的,周期,职责 index, owner)」发生任何
        // 变化时**销毁老 tile、创建全新实例**。
        //
        // 配合共享数据槽 (linkedStore.tileData)：老实例发起的查询、写入的 series，
        // 新实例 onAppear 时直接从槽里拿到（只要目标 metaID/period 对得上），彻底不用重复查。
        .id("\(ownerMetaID)-\(view.index)-\(view.metaID)-\(view.period.rawValue)")
        // onAppear 入口：优先查共享槽 → 已有命中或已在飞 → 0 次 DB 查询；无则发起一次。
        // 完全绕开 onChange/self.view 旧快照坑。
        .onAppear { tryLoadOnAppear() }
        // 视图销毁 / .id 重建时上报「本视图已无光标」：否则父层按视图下标聚合的光标集合
        // 会残留旧下标，把工具条一直卡在图钉态（新实例会按自己的状态重新上报）
        .onDisappear { onCursorChange(false) }
        // ⚠️ 配置变化驱动重载（单视图重置按钮等外部改配置的通道）：
        // 实测 .id 重建在「父级原地更新 tile（ForEach identity 不变）」时**不可靠**——
        // 重建不一定发生，onAppear 不一定触发（reset 后只出现图表 period 参数变了、
        // 数据没重载的现场，debug log 无任何 loadData）。因此与 SWIPE_IMMEDIATE_LOAD
        // 同一模式：在 onChange 里用**闭包参数 newValue** 显式触发 loadData（绝不能读
        // self.view.*，iOS16 旧快照坑）。若 .id 重建确实发生了，新实例 onAppear 的
        // tryLoadOnAppear 会命中刚提交的槽位缓存，tryBeginFlight 槽位守卫防重复查询，
        // 两条路径自然收敛，不会双重加载。
        .onChange(of: tileTarget) { newTarget in
            DebugLogger.shared.log("[LinkedTile#\(newTarget.index)] CONFIG_CHANGE \(newTarget.owner)/\(newTarget.metaID)/\(newTarget.period.rawValue)（外部改配置，显式重载）")
            // 全部使用 newTarget 的显式值：iOS16 的 onChange 闭包捕获的 self 可能是旧快照，
            // 若仍用旧 ownerMetaID 写共享槽，新 owner 的 UI 永远读不到结果 → 切标后一直转圈。
            loadData(targetMetaID: newTarget.metaID, targetPeriod: newTarget.period,
                     initiator: "CONFIG_CHANGE", owner: newTarget.owner,
                     tileIndex: newTarget.index)
        }
        // 增量库热刷新（dataVersion 仅在内容确实变化时自增）：isLoaded 已为 true 时上面两条都不会触发，
        // 故此处补一条。先作废本格共享槽（否则 loadData 的「槽位已持有 series → SKIP」守卫会拦住重查），
        // 再用闭包参数触发的同一通道加载（绝不在闭包里读 self.view.*）。
        .onChange(of: databaseManager.dataVersion) { _ in
            guard databaseManager.isLoaded else { return }
            let idx = view.index
            let targetMetaID = view.metaID
            let targetPeriod = view.period
            DebugLogger.shared.log("[LinkedTile#\(idx)] DATA_VERSION 变化 → 作废槽位并重查 meta=\(targetMetaID) period=\(targetPeriod.rawValue)")
            linkedStore.commitSlot(ownerMetaID: ownerMetaID, tileIndex: idx,
                                   metaID: targetMetaID, period: targetPeriod,
                                   series: nil, isLoading: false)
            loadData(targetMetaID: targetMetaID, targetPeriod: targetPeriod, initiator: "DATA_VERSION")
        }
    }

    /// onAppear 阶段的加载决策（共享槽 + 在途登记 → 绝大多数命中后根本不查 DB）
    private func tryLoadOnAppear() {
        let t0 = CFAbsoluteTimeGetCurrent()
        let s = currentSlot
        // 1) 命中已成功缓存过的同目标 → 直接用，根本不碰 DB
        if s.loadedMetaID == view.metaID, s.loadedPeriod == view.period {
            switchProbe("tile.onAppear idx=\(view.index) owner=\(ownerMetaID) meta=\(view.metaID) p=\(view.period.rawValue) slotHit=true rows=\(s.series?.sorted.count ?? 0) \(probeMs(t0))ms")
            DebugLogger.shared.log("[LinkedTile#\(view.index)] onAppear⤵️ 命中缓存 meta=\(view.metaID) period=\(view.period.rawValue) rows=\(s.series?.sorted.count ?? 0)")
            // 即便已缓存，若 DB 未就绪仍保持 loading 外观
            if !databaseManager.isLoaded {
                linkedStore.markLoading(ownerMetaID: ownerMetaID, tileIndex: view.index)
                return
            }
            return
        }
        // 2) 已有相同目标在飞（前一个实例 SWIPE_IMMEDIATE_LOAD 发起的）→ 直接等待结果
        if s.inFlightMetaID == view.metaID, s.inFlightPeriod == view.period {
            DebugLogger.shared.log("[LinkedTile#\(view.index)] onAppear⏳ 发现已在途 meta=\(view.metaID) period=\(view.period.rawValue) → 跳过重复查询")
            linkedStore.markLoading(ownerMetaID: ownerMetaID, tileIndex: view.index)
            return
        }
        // 3) DB 未就绪 → 等 loaded 后再次由外部 onChange(databaseManager.isLoaded) 触发
        guard databaseManager.isLoaded else {
            linkedStore.markLoading(ownerMetaID: ownerMetaID, tileIndex: view.index)
            return
        }
        // 4) 以上都不满足 → 真正发起一次加载
        loadData(targetMetaID: view.metaID, targetPeriod: view.period, initiator: "onAppear")
    }

    // MARK: - 数据加载

    /// 加载当前 (targetMetaID, targetPeriod) 的 K 线数据。
    ///
    /// ⚠️ **参数必须显式传入**，绝不允许在函数体内部再读 `self.view.metaID / self.view.period` 作为目标。
    ///
    /// - Parameters:
    ///   - targetMetaID: 本次必须去查的标的 ID
    ///   - targetPeriod: 本次必须去查的周期
    ///   - initiator: 日志标记（"onAppear" / "SWIPE_IMMEDIATE_LOAD" / "SWITCH_ITEM" / "SEARCH"）
    private func loadData(targetMetaID: Int, targetPeriod: KlinePeriod,
                          initiator: String = "caller", owner: Int? = nil,
                          tileIndex: Int? = nil) {
        let t0 = CFAbsoluteTimeGetCurrent()
        let idx = tileIndex ?? view.index
        // 共享槽归属 owner：默认取当前视图的 ownerMetaID；onChange 旧快照路径显式传入新 owner
        let ownerID = owner ?? ownerMetaID
        // 0) DB 未就绪：只把该格标记为加载中，返回后由 isLoaded.onChange 驱动真查询
        guard databaseManager.isLoaded else {
            linkedStore.markLoading(ownerMetaID: ownerID, tileIndex: idx)
            return
        }
        // 0.5) 槽位命中守卫：目标 (metaID, period) 已成功持有 series → 无需重复查询。
        //    背景：多路触发（SWIPE_IMMEDIATE_LOAD / CONFIG_CHANGE onChange / .id 重建
        //    onAppear）可能先后到达，若前一路已完成提交，后路直接复用，避免同数据反复查库。
        //    series 为 nil（明确无数据）或在途/加载中不拦截，保证"重查拿新数据"语义不变。
        let held = linkedStore.slot(ownerMetaID: ownerID, tileIndex: idx)
        if held.loadedMetaID == targetMetaID, held.loadedPeriod == targetPeriod,
           held.series != nil, !held.isLoading {
            DebugLogger.shared.log("[LinkedTile#\(idx)] loadData⏭️ [\(initiator)] SKIP(槽位已持有 \(targetPeriod.rawValue))")
            return
        }
        // 1) 全局在途登记：同 (owner,index,metaID,period) 只允许一次在飞；已经有在飞的直接跳过。
        //    这样 SWIPE_IMMEDIATE_LOAD 在旧实例先登记 → 新实例 onAppear 随后到达时发现已在飞，
        //    根本不重复查，也就不会出现 "新实例的ticket把旧实例正确结果作废" 的反向竞态。
        let started = linkedStore.tryBeginFlight(ownerMetaID: ownerID, tileIndex: idx,
                                                 metaID: targetMetaID, period: targetPeriod)
        // 2) 本地 @State ticket：**仅在真正发起查询时递增**。
        //    ⚠️ SKIP(inFlight) 路径绝不递增——同目标在途结果本就该提交到共享槽，
        //    若此处自增 ticket 会把它判为过期丢弃（查询回来了却不写槽），tile 永远
        //    卡在加载态。2026-09-13 单视图重置的 CONFIG_CHANGE onChange 通道引入过
        //    此回归（滑动切标的/切周期全部卡加载），根因即 SKIP 路径误增 ticket。
        let ticket: Int
        if started {
            ticket = loadTicket + 1
            loadTicket = ticket
        } else {
            ticket = loadTicket  // 仅用于日志展示当前值，不影响任何守卫
        }
        DebugLogger.shared.log("[LinkedTile#\(idx)] loadData⤴️ [\(initiator)] ticket=\(ticket) \(started ? "START" : "SKIP(inFlight)") targetMeta=\(targetMetaID) targetPeriod=\(targetPeriod.rawValue) owner=\(ownerID)")
        switchProbe("tile.loadData idx=\(idx) owner=\(ownerID) meta=\(targetMetaID) p=\(targetPeriod.rawValue) initiator=\(initiator) \(started ? "START" : "SKIP(inFlight)")")
        guard started else {
            // 已经有完全相同目标在飞：仅把本地 UI 显示为 loading，其余交给在途结果写入共享槽。
            linkedStore.markLoading(ownerMetaID: ownerID, tileIndex: idx)
            return
        }
        // 3) 本地兜底 @State 也做一次清空（共享槽不会主动清空旧 series，保留旧周期视觉占位）。
        chartSeries = nil
        isLoading = true
        mainLegendPortal.title = ""
        // 加载期间图表尚未就绪：同步隐藏信息栏第一行的主图放大按钮（新图表 onAppear 会重新同步）
        mainLegendPortal.zoomState = MainZoomButtonState()
        DispatchQueue.global(qos: .userInitiated).async {
            let rows = databaseManager.fetchBars(metaId: targetMetaID, period: targetPeriod)
            DispatchQueue.main.async {
                // ─── 两层守卫（本地实例 ticket + 共享 inFlight 匹配）─────────────────────
                // ① 本地 @State ticket 对不上 → 本地实例生命周期已经跑到更新一轮的 loadData，
                //    但因为我们已经把真正的"写入权威"切到共享槽，所以这里仅当辅助淘汰判断。
                guard self.loadTicket == ticket else {
                    DebugLogger.shared.log("[LinkedTile#\(idx)] loadData⏭️ [\(initiator)] 丢弃过期结果 ticket=\(ticket) current=\(self.loadTicket) rows=\(rows.count) target=\(targetPeriod.rawValue)")
                    // 注意：不清共享槽 inFlight（因为那一轮 inFlight 可能属于更新一轮的查询，
                    // 只有 commitSlot 成功写入时才会"同目标匹配后才清"，天然安全）。
                    return
                }
                // ② 共享槽当前 inFlight 目标必须仍就是本次查询目标 → 快速连切两次周期时，
                //    第一次的查询结果返回，但 inFlight 已经被第二次覆盖，此时第一次结果必须作废，
                //    绝对不能把旧周期/旧标的的 series 写进共享槽覆盖用户最新选择。
                let s = self.linkedStore.slot(ownerMetaID: ownerID, tileIndex: idx)
                guard s.inFlightMetaID == targetMetaID, s.inFlightPeriod == targetPeriod else {
                    DebugLogger.shared.log("[LinkedTile#\(idx)] loadData⏭️ [\(initiator)] 共享槽 inFlight 不匹配 current=\(s.inFlightMetaID.map(String.init) ?? "-")/\(s.inFlightPeriod?.rawValue ?? "-") vs target=\(targetMetaID)/\(targetPeriod.rawValue) rows=\(rows.count)")
                    return
                }
                // ─── 写入：以共享槽为权威，同时同步到本地 @State 作 fallback 兼容 ──────────
                if rows.isEmpty {
                    self.linkedStore.commitSlot(ownerMetaID: ownerID, tileIndex: idx,
                                                metaID: targetMetaID, period: targetPeriod,
                                                series: nil, isLoading: false)
                    self.chartSeries = nil
                    self.isLoading = false
                    DebugLogger.shared.log("[LinkedTile#\(idx)] loadData✅ [\(initiator)] ticket=\(ticket) rows=0 → empty period=\(targetPeriod.rawValue)")
                } else {
                    let newSeries = ChartSeries(data: rows)
                    self.linkedStore.commitSlot(ownerMetaID: ownerID, tileIndex: idx,
                                                metaID: targetMetaID, period: targetPeriod,
                                                series: newSeries, isLoading: false)
                    // 周期签名校验（写共享槽成功后，真正唯一可靠的校验点）
                    KlineChartView.verifyPeriodSignature(series: newSeries,
                                                         declared: targetPeriod,
                                                         metaId: targetMetaID)
                    self.chartSeries = newSeries
                    self.isLoading = false
                    switchProbe("tile.loadData done idx=\(idx) owner=\(ownerID) meta=\(targetMetaID) p=\(targetPeriod.rawValue) initiator=\(initiator) rows=\(rows.count) elapsed=\(probeMs(t0))ms")
                    DebugLogger.shared.log("[LinkedTile#\(idx)] loadData✅ [\(initiator)] ticket=\(ticket) rows=\(rows.count) period=\(targetPeriod.rawValue) firstDate=\(newSeries.sorted.first?.date ?? 0) lastDate=\(newSeries.sorted.last?.date ?? 0)")
                }
            }
        }
    }

    // MARK: - 子视图

    private var emptyView: some View {
        VStack(spacing: 10) {
            Image(systemName: "chart.bar.xaxis")
                .font(.system(size: 40))
                .foregroundColor(AppColors.textTertiary.opacity(0.5))
            Text("暂无\(view.displayCode) \(view.period.rawValue)数据")
                .font(.system(size: 12))
                .foregroundColor(AppColors.textTertiary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(AppColors.pageBackground)
    }

    /// 渲染单个 K 线图，并把副图二搜索栏作为 overlay 覆盖
    private func kline(series: ChartSeries) -> some View {
        KlineChartView(series: series, chartStyle: $config.chartStyle, displaySettings: $config.displaySettings,
                       showCustomEditor: $showCustomEditor, showSystemEditor: $showSystemEditor,
                       // 接入共享 ChartCacheStore，按 (metaID, period) 读写全量落盘指标缓存：
                       // 各格周期不同、key 相互隔离；副图仍使用本格独立的隔离模型（isolatedSubs），
                       // 卡片切换后新图表首帧即可从内存/磁盘缓存恢复主图+副图，不再重跑 Python 引擎。
                       metaId: view.metaID, period: view.period,
                       // 主图放大按钮：联动多图每格主图指标栏右侧与单图一致显示「放大/退出放大」，
                       // 仅作用于本格（放大 = 隐藏本格三个副图、主图裸K占满本格并全显本格数据）
                       isolatedSubs: true, isLinkedTile: true, linkAutoCenter: linkAutoCenter,
                       cursorLinkEnabled: cursorLinkEnabled,
                       linkReplayEnabled: linkReplayEnabled,
                       cursorClearToken: cursorClearToken,
                       hideLinkedCursors: hideLinkedCursors,
                       isTrainingMode: trainingMaxDate != nil,
                       // 联动复盘：本视图标的 metaID，供大周期视图用本标的来源周期数据合成"形成中K线"
                       linkedMetaID: view.metaID,
                       // 联动：时间轴上一行 + 时间轴 pinned 覆盖 都不显示"额"（成交额）
                       hideQuoteTurnover: true,
                       // 训练态右边界：本格按其自身周期取「日期 ≤ 训练日」的最后一根作为右缘上界
                       trainingMaxDate: trainingMaxDate ?? futureHideMaxDate,
                       // 训练态买卖信号：本格按自身周期做区间聚合后绘制 B/S/T
                       trainingSignalMarks: trainingSignalMarks,
                       // 训练起始日：本格按自身周期聚合到包含起始日的那根 K 线上画竖轴
                       trainingStartDate: trainingStartDate,
                       // 行情页账户买卖点：本格按自身周期聚合后绘制 B/S
                       tradeSignals: tradeSignals,
                       cardSwitch: cardSwitch,
                       cardSwitchPageWidth: cardSwitchPageWidth,
                       onPeriodPrefetched: { _ in },
                       pinEnabled: pinEnabled,
                       onHasCursorChange: onCursorChange,
                       suppressCrosshair: suppressCrosshair,
                       // 训练态 / 标的组合页：搜索切换入口屏蔽，副图二 🔍 不显示
                       showSubTwoSearchButton: trainingMaxDate == nil && allowsSearch,
                       onSubTwoSearch: {
                           showSearch = true
                           // 打开搜索栏时弹起系统键盘
                           DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                               searchFocused = true
                           }
                       },
                       mainLegendPortal: mainLegendPortal,
                       linkSync: sharedLinkSync,
                       selfIndex: view.index, editorOwnerIndex: $editorOwnerIndex,
                       onEditorActivate: { editorOwnerIndex = view.index },
                       initialVisibleCount: config.visibleCount(for: view.period),
                       onInfoRowPanned: { panned in
                           // 信息行被拖动 → 标记该视图重置按钮高亮可点
                           if panned { linkedStore.markInfoRowPanned(owner: ownerMetaID, index: view.index) }
                       },
                       // 主格 = 第一格（index 0）：只有它消费悬浮按钮转圈发出的光标命令，其余格零响应
                       isMainTile: view.index == 0,
                       // 多周期联动范围框：模式开关 + 是否最右侧基准视图
                       rangeLinkEnabled: rangeLinkEnabled,
                       isRangeBaseTile: isRangeBaseTile)
            .overlay {
                // 副图二 🔍 覆盖式搜索栏：顶部锚定，正好落在本视图主图指标数值栏
                // （KlineChartView 第一行 mainLegendRow）；overlay 默认居中会落在副图一指标栏区域
                if showSearch {
                    chartSearchBar
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                }
            }
            .id(chartIdentity)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// 图表身份：绑定(owner, 标的, 周期)。周期/标的/组合页切换必定创建全新图表状态
    /// （全新隔离副图 @StateObject，曲线由 (metaID, period) 指标缓存首帧恢复），避免折返复用残留或串扰。
    private var chartIdentity: String {
        "\(ownerMetaID)-\(view.metaID)-\(view.period.rawValue)"
    }

    // MARK: - 副图二搜索栏（覆盖式）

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
                TextField("搜索\(view.name)", text: $searchText)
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
            // 实测输入行底部的全局 y（屏幕坐标），供 Full 键盘避让计算
            .background(
                GeometryReader { g in
                    Color.clear
                        .onAppear { inputRowBottomY = g.frame(in: .global).maxY }
                        .onChange(of: g.frame(in: .global).maxY) { inputRowBottomY = $0 }
                }
            )

            if !searchText.isEmpty {
                searchResultList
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

    private var searchResultList: some View {
        SearchContentView(searchText: $searchText) { result in
            // 副图二搜索：切换当前打开标的（所有联动视图统一跟随，选中后关闭搜索栏）
            showSearch = false
            searchText = ""
            searchFocused = false
            DebugLogger.shared.log("[LinkedTile#\(view.index)] SEARCH_SELECT meta=\(view.metaID)→\(result.id) period=\(view.period.rawValue) name=\(result.name) code=\(result.code)")
            onSelectMainMeta?(result)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - 搜索候选项列表（复用行情页搜索逻辑）

/// 搜索候选结果容器：内部执行与行情页相同的模糊搜索，把命中项回调给父层
struct SearchContentView: View {
    @Binding var searchText: String
    /// 点击某条时回调选中标的
    let onSelect: (MetaItem) -> Void
    @ObservedObject private var databaseManager = DatabaseManager.shared
    @State private var results: [MetaItem] = []
    @State private var searchTask: DispatchWorkItem?

    var body: some View {
        Group {
            if results.isEmpty {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        Text("没有匹配的标的")
                            .font(.system(size: 13))
                            .foregroundColor(AppColors.textTertiary)
                            .padding(12)
                    }
                }
            } else {
                SearchResultList(items: results,
                                 lazyAlignment: .leading,
                                 showsDivider: true,
                                 dividerLeadingInset: 12,
                                 onSelect: onSelect) { item in
                    SearchResultRow(title: item.name,
                                    subtitle: item.displayCode,
                                    layout: .inline,
                                    titleFontSize: 14,
                                    titleWeight: .regular,
                                    titleColor: AppColors.textPrimary,
                                    subtitleFontSize: 12,
                                    subtitleColor: AppColors.textTertiary,
                                    horizontalPadding: 12,
                                    verticalPadding: 9,
                                    minHeight: nil)
                }
            }
        }
        .onChange(of: searchText) { newValue in
            performSearch(keyword: newValue)
        }
        .onAppear { performSearch(keyword: searchText) }
    }

    private func performSearch(keyword: String) {
        searchTask?.cancel()
        let task = DispatchWorkItem {
            let kw = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !kw.isEmpty else {
                DispatchQueue.main.async { self.results = [] }
                return
            }
            let hits = databaseManager.searchMeta(keyword: kw)
            DispatchQueue.main.async { self.results = hits }
        }
        searchTask = task
        DispatchQueue.global(qos: .userInitiated).async(execute: task)
    }
}

// MARK: - iPad 键盘 Full/缩小 状态跟踪

/// 跟踪 iPad 键盘「Full（停靠全行）」与「缩小（浮动小键盘/迷你条）」状态：
/// Full → 键盘占满屏幕底部整行，会持续遮挡其上方内容，覆盖式搜索结果面板需主动限高避让；
/// 缩小 → 宽度远小于屏宽且可被用户拖动到任意位置，布局不做避让（用户可自行拖开）。
/// 判定依据 keyboardWillChangeFrame 的 endFrame：可见且宽度 ≥ 屏宽 85% 视为 Full。
/// （浮动小键盘约 iPhone 宽度、迷你条更窄，均远小于 iPad 屏宽的 85%，不会误判为 Full）
final class KeyboardDockState: ObservableObject {
    static let shared = KeyboardDockState()

    /// 键盘是否处于 Full（停靠全行）状态；不可见时为 false
    @Published private(set) var isFull = false
    /// 键盘顶边 y（当前方向屏幕坐标，与视图 .global 坐标同基准）；键盘不可见时 = 屏幕底边 y
    @Published private(set) var topY: CGFloat = UIScreen.main.bounds.maxY
    /// 最近一次键盘动画时长（供视图动画同步，避免面板调整与键盘动画脱节产生闪烁）
    @Published private(set) var lastAnimDuration: Double = 0.25

    private var cancellable: AnyCancellable?

    private init() {
        // [weak self] 防止闭包持有共享单例造成引用环；sink 存于自身属性，生命周期 = 单例
        cancellable = NotificationCenter.default.publisher(
            for: UIApplication.keyboardWillChangeFrameNotification
        )
        .receive(on: DispatchQueue.main)
        .sink { [weak self] note in
            guard let self,
                  let end = note.userInfo?[UIApplication.keyboardFrameEndUserInfoKey] as? CGRect else { return }
            let dur = (note.userInfo?[UIApplication.keyboardAnimationDurationUserInfoKey] as? Double) ?? 0.25
            let screen = UIScreen.main.bounds
            let visible = end.minY < screen.maxY - 1          // 键盘未完全滑出屏幕底部
            let full = visible && end.width >= screen.width * 0.85
            // 仅在实际变化时发布：浮动键盘拖动过程中会连续发通知，静默吸收避免无效刷新
            if full != isFull || (full && abs(end.minY - topY) > 0.5) || (!visible && topY != screen.maxY) {
                lastAnimDuration = max(0.1, dur)
                isFull = full
                topY = visible ? end.minY : screen.maxY
            }
        }
    }
}