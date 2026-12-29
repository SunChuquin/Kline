//
//  KlineChartView.swift
//  Kline
//
//  Created by 孙楚昆 on 2026/8/5.
//

import SwiftUI
import Combine
import UIKit

// MARK: - K线调试日志（可用开关控制）
/// 是否输出 [KlineDebug] 调试日志。排查副图曲线/后台预计算问题时改为 `true`，定位完成后改回 `false`。
/// 调试日志总开关：false = 关闭所有调试控制台输出（联动/副图/光标/预计算等）。
/// private let 常量在 Release 下由编译器做死代码消除，无任何运行时开销。
private let klineDebugLoggingEnabled = false

/// 统一调试日志入口：总开关为 false 时直接空实现；@autoclosure 保证字符串拼接零开销。
/// （internal：IndicatorPipeline.swift 的管线方法也使用）
func klineDebug(_ message: @autoclosure () -> String) {
    #if DEBUG
    if klineDebugLoggingEnabled { print(message()) }
    #endif
}

/// 绘制层探针：记录「缠论通道行实际送入 stroke 的点数/游程/坐标/颜色」，
/// 落盘 Documents/chan_stroke_probe.jsonl（同窗口同通道只写一次）。
/// 用于区分「数据层没值」「绘制层丢点」「坐标层错位」「画了但不可见（alpha/越界）」。
final class ChanStrokeProbe {
    static let shared = ChanStrokeProbe()
    private var seen = Set<String>()
    private let url: URL? = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first?
        .appendingPathComponent("chan_stroke_probe.jsonl")
    private init() {}

    func record(key: String, row: [String: Any]) {
        guard !seen.contains(key) else { return }
        if seen.count > 400 { seen.removeAll() }   // 防无限增长：清空后允许重写同窗口
        seen.insert(key)
        // JSONSerialization 遇到 NaN/±Inf 会抛 ObjC 异常（NSInvalidArgumentException
        // "Invalid number value (NaN) in JSON write"），try? 接不住，直接 abort 闪退。
        // 探针里「窗口内无有效点」时坐标初值就是 .nan（如 drawPolyRuns 的 firstX），
        // 故序列化前统一把非有限数值替换成 -1（与 yMin/yMax 的"无值哨兵"口径一致）。
        let safeRow = row.mapValues { Self.sanitized($0) }
        guard let url,
              let data = try? JSONSerialization.data(withJSONObject: safeRow, options: [.sortedKeys])
        else { return }
        var line = data
        line.append(0x0A)
        if let fh = try? FileHandle(forWritingTo: url) {
            fh.seekToEndOfFile()
            fh.write(line)
            try? fh.close()
        } else {
            try? line.write(to: url, options: .atomic)
        }
    }

    /// 探针行数值兜底：NaN/±Inf 统一替换为哨兵 -1。
    /// 非有限值只可能来自「该通道在当前窗口内没有有效点」（如 drawPolyRuns 的 firstX 初值 .nan），
    /// 配合行内 points 字段即可判读为"本窗口无值"，不会与真实坐标混淆。
    private static func sanitized(_ value: Any) -> Any {
        switch value {
        case let d as Double: return d.isFinite ? d : -1.0
        case let f as Float: return f.isFinite ? Double(f) : -1.0
        case let c as CGFloat: return c.isFinite ? Double(c) : -1.0
        default: return value
        }
    }
}


/// 行情 K 线图。
struct KlineChartView: View {
    private let series: ChartSeries
    /// 当前标的 ID（用于按 (标的, 周期) 读写指标计算缓存；nil 时不使用缓存）
    let metaId: Int?
    /// 当前行情周期（用于主图指标名称按钮显示 "周线: MA" 之类前缀）
    let period: KlinePeriod
    /// 是否使用独立的副图模型实例（双联动左右视图各用一套，避免共享模型被不同数据长度的曲线互相覆盖）
    let isolatedSubs: Bool
    /// 是否为联动多图 tile（影响时间轴周期数显示等联动专属样式）
    let isLinkedTile: Bool
    /// 历史保留的透传参数：早期左右视图不对称联动时，仅部分视图据此决定是否居中。
    /// 当前对称联动语义下，所有视图每次收到联动都一律滚动居中，本字段已无读取方，仅沿调用链透传。
    private let linkAutoCenter: Bool
    /// 光标联动开关（详情页顶部「联」字按钮的联动态）：
    ///   true  → 本视图光标主动 publish 到 linkSync，并 apply 其它视图的联动
    ///   false → 视图光标完全独立，不参与发布与接收
    let cursorLinkEnabled: Bool
    /// 联动「回溯历史数据」开关：false（默认）= 简单模式，按日期同步各周期十字光标（小周期仍用双竖轴范围框），
    /// 不做复盘合成 / 未来淡化 / 来源周期数据懒加载；true = 完整联动复盘逻辑
    let linkReplayEnabled: Bool
    /// 清光标广播令牌（外层切换 cursorLinkEnabled 或整体退出联动时更新 UUID，
    /// 本视图 onChange 清空自身 selectedIndex/pinnedIndex 等所有光标状态）
    let cursorClearToken: UUID
    /// 自动播放期间隐藏所有联动光标（仅隐藏十字光标绘制，不影响联动日期/as-of/隐藏未来逻辑）
    let hideLinkedCursors: Bool
    /// 是否为训练态（隐藏未来数据也复用 trainingMaxDate 截断机制，但只有训练态禁止副图点击切标）
    let isTrainingMode: Bool
    /// 是否双盲训练态：隐藏时间轴与光标日期标签（避免暴露具体日期）
    let isBlindTraining: Bool
    /// 联动复盘：本视图显示标的的 metaID（tile 传入；单图为 nil）。
    /// 大周期视图合成"形成中K线"时，用它取**本标的**的来源周期数据（跨标的互不借用）。
    let linkedMetaID: Int?
    /// 联动模式下隐藏行情行里的"额"（成交额）字段：时间轴上一行 与 时间轴内 pinned 覆盖 均隐藏
    let hideQuoteTurnover: Bool
    /// 训练态右边界上限日期（YYYYMMDD；nil = 正常模式）：右缘不得超过「日期 ≤ 该日」的最后一根 K 线
    let trainingMaxDate: Int?
    /// 训练态主图买卖信号标记（key = YYYYMMDD 训练日）：B 买入 / S 卖出 / T 做 T，
    /// 实心圆 = 手动下单、空心圆 = 条件单触发；非训练态为空
    let trainingSignalMarks: [Int: TrainSignalMark]
    /// 训练起始日（YYYYMMDD；nil = 非训练态）：主图上画一条固定虚线竖轴 + 顶部日期标签，
    /// 标出本次训练区间的左端（右端即图表右缘的训练当前日），周/月等周期会聚合到包含该日的那根 K 线
    let trainingStartDate: Int?
    /// 行情页所选账户的买卖点信号（key = 成交日 YYYYMMDD）：B 买 / S 卖，主图按当前周期聚合绘制；
    /// 「不看账户」时为空
    let tradeSignals: [Int: SimTradeSignal]
    /// 副图整体手势切换标的的共享控制器（所有副图共用一个；nil = 不响应）
    let cardSwitch: KlineCardSwitchController?
    /// 整页宽度（卡片跟手位移的换算基准）
    let cardSwitchPageWidth: CGFloat
    /// 当前周期后台预计算全部完成后的回调（用于外层继续预计算其它未计算周期）
    let onPeriodPrefetched: ((KlinePeriod) -> Void)?
    /// 是否已向父层上报「首屏图表内容加载完毕」（只报一次；视图销毁时撤销）
    @State private var contentReadyReported = false
    /// 内容就绪兜底超时令牌：正常由内容驱动，超时仅防引擎异常导致悬浮按钮永不出现
    @State private var contentReadyToken = 0
    /// 📌 固定光标模式开关（由详情页顶部按钮持有；开启时固定第一个光标，点击切换第二个光标）
    @Binding var pinEnabled: Bool
    /// 是否有任意光标在屏幕上（供详情页控制 📌 按钮可点/高亮）
    let onHasCursorChange: ((Bool) -> Void)?
    /// 禁止产生十字光标（「边」调节分割线状态开启时置 true）：点击/拖动/联动都不生成光标
    let suppressCrosshair: Bool
    /// 副图二指标栏最右侧是否显示 🔍 搜索按钮（点击由外层接管，用于覆盖式搜索栏）
    let showSubTwoSearchButton: Bool
    /// 副图二 🔍 按钮点击回调
    let onSubTwoSearch: (() -> Void)?
    /// 信息栏「主图指标名称按钮」桥接：非 nil 时按钮不在图表内渲染，
    /// 由外层（详情页信息栏最左侧）显示，标题/点击行为通过它同步
    let mainLegendPortal: MainLegendPortal?
    /// 双视图联动同步（左周线/右月线共用；单视图时传入独立空对象，cursorDate 不变化、无副作用）。
    /// 用 @ObservedObject 观察其 cursorDate 变化，触发 .onChange 联动光标
    @ObservedObject var linkSync: DualLinkSync
    /// 联动复盘源周期数据缓存：目标大周期视图在来源数据到达后重绘合成K线
    @ObservedObject var linkSourceCache = LinkSourceBarCache.shared
    /// 联动：本视图是否正由用户直接拖动光标（用于区分「右侧用户操作」与「左侧拖动回声」）
    @State var linkUserDragging = false
    /// 联动复盘 as-of 结果模型：主图曲线/三副图按数组下标的合成点值 + 后台任务序号。
    /// 全部为低频异步写入（合成内容/光标/配置变化时才调度），封装成 ObservableObject 以收敛视图属性区；
    /// 无 .onChange 挂钩，写入仍触发本视图 body 重绘（与原 @State 行为一致，性能中性）。
    @StateObject var asOfModel = ReplayAsOfModel()
    @Binding var chartStyle: ChartStyle
    @Binding var displaySettings: ChartDisplaySettings
    /// 联动多图模式：本视图在联动布局里的下标（用于判定「谁是当前激活公式编辑器的视图」）
    let selfIndex: Int
    /// 当前正在编辑公式的联动视图下标（detail 持有）；nil = 无编辑器打开。
    /// 所有联动 tile 共享同一 showCustomEditor，仅 owner（selfIndex == editorOwnerIndex）真正弹出全屏编辑器，
    /// 避免多个 tile 同时弹出半屏编辑器。
    @Binding var editorOwnerIndex: Int?
    /// 编辑器被激活时冒泡（联动 tile 据此把 editorOwnerIndex = 自己下标）。
    var onEditorActivate: (() -> Void)?
    /// 进入时用该值初始化可见K线数（来自 K 线设置里各周期「K线数量」配置；nil = 默认 100）。
    var initialVisibleCount: CGFloat? = nil
    /// 单图的**默认可见 K 线数**（各周期「K线数量」配置缺省时的兜底值，所有默认可见数均以此为基准）
    static let defaultVisibleCount: CGFloat = 100
    /// 行情数据行固定高度（与时间轴同高）：位于主图指标两行下方、主图上方
    static let quoteRowHeight: CGFloat = 18
    /// 本视图的**默认可见 K 线数**：有配置用配置值，无配置回落 `defaultVisibleCount`。
    /// 「回到最新 / 恢复默认窗口」等复位路径都复用它，避免复位后与当前周期配置不一致。
    var viewDefaultVisibleCount: CGFloat { initialVisibleCount ?? Self.defaultVisibleCount }
    /// 信息行被拖动上报（多图重置按钮高亮用）：任一信息行内容被拖动置 true。
    var onInfoRowPanned: ((Bool) -> Void)? = nil
    /// 是否为主格（单图 / 联动多图的第一格）：只有主格消费悬浮按钮（新按钮）转圈发出的光标命令，
    /// 其余格完全不响应。默认 false，避免影响既有调用点。
    var isMainTile: Bool = false
    /// 多周期联动范围框模式：本视图是否显示共享范围框（拖动编辑在 ChartGestureHandlers 中）
    let rangeLinkEnabled: Bool
    /// 是否最右侧视图：负责在模式开启且选区为空时发布初始范围（当前屏幕最右三根）
    let isRangeBaseTile: Bool
    /// 首屏图表内容（K线数据 + 主/副图指标 + as-of 合成点）是否已加载完：上抛详情页用于延后悬浮按钮出现
    let onContentReady: ((Bool) -> Void)?

    // 交互状态
    @State var selectedIndex: Int? = nil
    /// 联动开启后、非来源的**小周期范围框视图**里的「第二个十字光标」：纯本地状态，
    /// 不发布到 linkSync、不影响来源视图的合成/淡化、也不会让其他视图出现第二份光标；
    /// 各视图相互独立。仅来源视图再点一下（或任何全局清场）时才清除。
    @State var secondCursorIndex: Int? = nil
    @State var secondCursorY: CGFloat? = nil
    /// 副图三「裸」按钮控制的主图裸K：仅隐藏主图指标显示，不触发重算、不清除 mainCurves 缓存
    @State var bareFromSub = false
    /// 联动光标会话标记：收到有效联动光标/范围时置 true，来源光标消失时置 false。
    /// 当前实现下每次 applyLinkCursor 都无条件把目标K线（或范围）滚动居中，居中不再依赖本标记
    /// （旧「仅第一次出现时居中、之后拖动只移动不居中」的语义已废弃）；目前只写不读，
    /// 保留以便日后需要区分「首次出现 / 持续拖动」时复用。
    @State var linkCursorActive = false
    /// 📌 开启时固定下来的第一个光标（不可被点击清除；只随 pinEnabled 关闭而清除）
    @State var pinnedIndex: Int? = nil
    @State var pinnedY: CGFloat? = nil
    /// 固定光标固定时刻的横轴价格（仅主图区域有效）：平移/缩放后横轴价格不随可见窗口价格范围变化
    @State var pinnedPrice: Double? = nil
    @State var visibleCount: CGFloat = KlineChartView.defaultVisibleCount
    @State var endOffset: Int = 0
    @State var zoomBase: CGFloat = 100
    // 缩放锚点：以双指位置对应的K线为基线缩放（而非屏幕最右端）
    @State var zoomAnchorIndex: Int? = nil
    @State var zoomAnchorOffset: CGFloat = 0
    @State var drag = DragState()
    /// 亚像素平移偏移（px）：缓慢拖动时画面平滑跟手，累计满一根K线间距才进位移动可见窗口
    @State var panOffset: CGFloat = 0

    @State var crosshairY: CGFloat? = nil
    /// 已消费的悬浮按钮转圈命令序号（第二层去重）：同一序号只施加一次；
    /// 订阅时那一发重放主要由订阅处的 dropFirst 挡掉，这里再防重复投递
    @State var lastAccessoryAdvanceSeq = 0
    /// 已消费的「点击新按钮 B' → 窗口平移」命令序号（第二层去重，同上）
    @State var lastAccessoryNudgeSeq = 0
    /// 上一次观察到的「转圈中」状态：只在 true → false 的边沿做收尾，
    /// 订阅时的初始 false / 转圈中的 true 都不写任何状态（空转期零副作用）
    @State var accessoryWasRotating = false
    /// 主图面板竖直中线（由 body 内的 mainCenterY 同步而来）：转圈生成光标且无手指位置时，
    /// 横线停在这里。不在 body 内直接读它——那个 mainCenterY 是 GeometryReader 闭包的局部量
    @State var accessoryMainCenterY: CGFloat = 0
    /// 主图面板高度（同样由 body 内的 mainHeight 同步而来）：悬浮按钮点击推进光标时，
    /// 需要把该根 K 线收盘价换算成横线 y（priceToY 依赖 mainTop/mainHeight）
    @State var accessoryMainHeight: CGFloat = 0
    /// 指标/预计算状态域（跳空缺口、主图曲线、覆盖区间、预计算 token 等）：
    /// 从 7 个散落 @State 收敛为 ObservableObject（IndicatorPipeline.swift）。
    /// 全部低频写入、无 .onChange 挂钩，写入触发本视图重绘（与原 @State 行为一致，性能中性）
    @StateObject var computation: IndicatorComputationStore
    @ObservedObject var customStore = CustomIndicatorStore.shared
    @ObservedObject var config = ChartConfigStore.shared

    /// 主图放大模式：隐藏三个副图 K 线区域（副图名称/指标栏保留并挤到最下方），主图占满剩余空间
    @State var mainFullscreen = false

    // 三个副图（同一实例跨页面复用，配置不重置）
    @StateObject var subTop: SubChartModel
    @StateObject var subBottom: SubChartModel
    @StateObject var subThird: SubChartModel

    /// 自定义指标公式编辑器是否打开（由详情页持有状态，打开时隐藏顶部栏实现真全屏）
    @Binding var showCustomEditor: Bool
    /// 系统指标公式编辑器是否打开（由详情页持有状态，打开时隐藏顶部栏实现真全屏）
    @Binding var showSystemEditor: Bool
    /// 编辑器 / 指标面板的 UI 瞬时状态（sheet 开关、编辑器目标、挂起重算）。
    /// 全部低频离散、无 .onChange 挂钩，封装成 ObservableObject 以收敛视图属性区；写入触发本视图重绘，性能中性。
    @StateObject var editorUI = ChartEditorUIState()

    // 基础序列一次性缓存（供指标按需计算复用，避免拖拽/重算时反复整表 map）
    private let sortedAll: [KlineItem]
    private let baseCloses, baseHighs, baseLows, baseOpens, baseVolumes, baseTurnovers: [Double]

    init(series: ChartSeries, chartStyle: Binding<ChartStyle>,
         displaySettings: Binding<ChartDisplaySettings> = .constant(ChartDisplaySettings()),
         showCustomEditor: Binding<Bool> = .constant(false),
         showSystemEditor: Binding<Bool> = .constant(false),
         metaId: Int? = nil,
         period: KlinePeriod = .weekly,
         isolatedSubs: Bool = false,
         isLinkedTile: Bool = false,
         linkAutoCenter: Bool = false,
         cursorLinkEnabled: Bool = false,
         linkReplayEnabled: Bool = false,
         cursorClearToken: UUID = UUID(),
         hideLinkedCursors: Bool = false,
         isTrainingMode: Bool = false,
         isBlindTraining: Bool = false,
         linkedMetaID: Int? = nil,
         hideQuoteTurnover: Bool = false,
         trainingMaxDate: Int? = nil,
         trainingSignalMarks: [Int: TrainSignalMark] = [:],
         trainingStartDate: Int? = nil,
         tradeSignals: [Int: SimTradeSignal] = [:],
         cardSwitch: KlineCardSwitchController? = nil,
         cardSwitchPageWidth: CGFloat = 0,
         onPeriodPrefetched: ((KlinePeriod) -> Void)? = nil,
         pinEnabled: Binding<Bool> = .constant(false),
         onHasCursorChange: ((Bool) -> Void)? = nil,
         suppressCrosshair: Bool = false,
         showSubTwoSearchButton: Bool = false,
         onSubTwoSearch: (() -> Void)? = nil,
         mainLegendPortal: MainLegendPortal? = nil,
         linkSync: DualLinkSync? = nil,
         selfIndex: Int = 0,
         editorOwnerIndex: Binding<Int?> = .constant(nil),
         onEditorActivate: (() -> Void)? = nil,
         initialVisibleCount: CGFloat? = nil,
         onInfoRowPanned: ((Bool) -> Void)? = nil,
         isMainTile: Bool = false,
         rangeLinkEnabled: Bool = false,
         isRangeBaseTile: Bool = false,
         onContentReady: ((Bool) -> Void)? = nil) {
        self.series = series
        self.metaId = metaId
        self.period = period
        self.isolatedSubs = isolatedSubs
        self.isLinkedTile = isLinkedTile
        self.linkAutoCenter = linkAutoCenter
        self.cursorLinkEnabled = cursorLinkEnabled
        self.linkReplayEnabled = linkReplayEnabled
        self.cursorClearToken = cursorClearToken
        self.hideLinkedCursors = hideLinkedCursors
        self.isTrainingMode = isTrainingMode
        self.isBlindTraining = isBlindTraining
        self.linkedMetaID = linkedMetaID
        self.hideQuoteTurnover = hideQuoteTurnover
        self.trainingMaxDate = trainingMaxDate
        self.trainingSignalMarks = trainingSignalMarks
        self.trainingStartDate = trainingStartDate
        self.tradeSignals = tradeSignals
        self.cardSwitch = cardSwitch
        self.cardSwitchPageWidth = cardSwitchPageWidth
        self.onPeriodPrefetched = onPeriodPrefetched
        self._pinEnabled = pinEnabled
        self.onHasCursorChange = onHasCursorChange
        self.suppressCrosshair = suppressCrosshair
        self.showSubTwoSearchButton = showSubTwoSearchButton
        self.onSubTwoSearch = onSubTwoSearch
        self.mainLegendPortal = mainLegendPortal
        self.linkSync = linkSync ?? DualLinkSync()
        self.selfIndex = selfIndex
        self._editorOwnerIndex = editorOwnerIndex
        self.onEditorActivate = onEditorActivate
        self.initialVisibleCount = initialVisibleCount
        self.onInfoRowPanned = onInfoRowPanned
        self.isMainTile = isMainTile
        self.rangeLinkEnabled = rangeLinkEnabled
        self.isRangeBaseTile = isRangeBaseTile
        self.onContentReady = onContentReady
        self._chartStyle = chartStyle
        self._displaySettings = displaySettings
        self._showCustomEditor = showCustomEditor
        self._showSystemEditor = showSystemEditor
        let all = series.sorted
        self.sortedAll = all
        self.baseCloses = series.closes
        self.baseHighs = series.highs
        self.baseLows = series.lows
        self.baseOpens = series.opens
        self.baseVolumes = series.volumes
        self.baseTurnovers = series.turnovers
        // 首帧就用配置的 K 线数量初始化，避免 @State 默认 100 根在 onAppear 前闪一帧
        // （钻取单图切换/邻卡预览曾出现「先 100 根再变 40 根」）
        let initialVisible = initialVisibleCount.map { min(max($0, 20), CGFloat(all.count)) }
        self._visibleCount = State(initialValue: initialVisible ?? Self.defaultVisibleCount)
        // 指标/预计算状态域：缺口一次性计算 + (标的, 周期) 缓存恢复在 store init 内完成。
        // 训练态不使用全局全量缓存（进入训练时一次性算全历史并常驻本视图状态），避免训练中穿插读写全局缓存
        self._computation = StateObject(wrappedValue: IndicatorComputationStore(
            all: all, metaId: metaId, period: period, restoreCache: !isTrainingMode))
        // 副图复用共享仓库中的同一实例，保证切换周期/重新进入后指标不重置；
        // 双联动（isolatedSubs）时改用独立实例，复制共享配置，曲线各自按本视图数据计算，互不覆盖
        let store = ChartConfigStore.shared
        // 双联动隔离视图：直接按本视图周期解析三副图选择到独立实例（不落地共享模型，
        // 避免左右周线/月线先后 init 时互相覆盖选择，保证右月线副图也按自身周期记忆显示）
        if isolatedSubs {
            let sels = store.subSelections(for: period)
            let cachedMetaId = metaId
            let cachedPeriod = period
            // 用 @StateObject 保存隔离模型：@StateObject 只取首次创建的值并跨 re-init 稳定保留，
            // 避免双联动视图被反复 init 时 @ObservedObject 采纳新建空模型导致副图曲线清空。
            // 缓存预填放在 wrappedValue 的惰性表达式里：只在首次安装 StateObject 时读一次缓存，
            // 不在 KlineChartView 被 SwiftUI 反复 init 时重复查缓存/读盘。
            let useCache = !isTrainingMode
            self._subTop = StateObject(wrappedValue: Self.makeIsolatedSubModel(
                selection: sels[0], slot: 0, metaId: cachedMetaId,
                period: cachedPeriod, all: all, loadCache: useCache))
            self._subBottom = StateObject(wrappedValue: Self.makeIsolatedSubModel(
                selection: sels[1], slot: 1, metaId: cachedMetaId,
                period: cachedPeriod, all: all, loadCache: useCache))
            self._subThird = StateObject(wrappedValue: Self.makeIsolatedSubModel(
                selection: sels[2], slot: 2, metaId: cachedMetaId,
                period: cachedPeriod, all: all, loadCache: useCache))
        } else {
            // 非隔离：应用该周期记忆到共享模型并持有同一实例（保持跨页面/切周期指标不重置）
            store.applySubKinds(for: period)
            self._subTop = StateObject(wrappedValue: store.subTop)
            self._subBottom = StateObject(wrappedValue: store.subBottom)
            self._subThird = StateObject(wrappedValue: store.subThird)
        }
        // 注：指标/预计算域（主图曲线/覆盖/缺口）的缓存恢复已移入 IndicatorComputationStore.init。
        // 注：非隔离（单图）副图使用跨页面共享模型，不在 init 里按缓存清空/覆盖：
        // KlineChartView 会因 body 重算被 SwiftUI 反复 init，若在 init 里动共享模型，会在光标变化等
        // 重算时把未切换副图的现有曲线清空（切指标后后台未完成时尤其明显）。
        // 其副图曲线的正确性由 recomputeSub（内部含 bgCovered 时的缓存恢复路径）统一负责。
        // 隔离视图（联动多图 tile）的副图模型是本格私有的，已在上面惰性创建时首帧预填缓存。
        // 周期签名校验（声明周期 vs K 线尾部日期间距推断周期）放在 onAppear 执行，
        // 不在 init 阶段跑：避免 Xcode Debug 模式在 init 阶段执行 Calendar/日期相关代码
        // 或 Main Thread Checker / Swift Concurrency 检查时触发断言，出现详情页崩溃。
    }

    /// 创建联动隔离副图模型；若 (标的, 周期) 指标缓存完整且配置一致，首帧直接预填缓存曲线。
    /// 仅在 @StateObject 首次安装（wrappedValue 惰性求值）时执行，不影响后续 body 重算。
    private static func makeIsolatedSubModel(selection: SubChartSelection,
                                             slot: Int,
                                             metaId: Int?,
                                             period: KlinePeriod,
                                             all: [KlineItem],
                                             loadCache: Bool = true) -> SubChartModel {
        let m = subModel(from: selection)
        guard loadCache, let metaId, !all.isEmpty else { return m }
        let entry = ChartCacheStore.shared.entry(for: metaId, period: period)
        let fp = currentConfigFingerprint(period: period)
        guard entry.configFingerprint == fp, entry.bgCoverageEnd >= all.count - 1,
              let curves = entry.subCurves[slot], !curves.isEmpty,
              curves.allSatisfy({ $0.values.count == all.count }) else { return m }
        m.curves = curves
        let customInd = CustomIndicatorStore.shared.indicators.first { $0.id == m.activeCustomID }
        m.titleName = (m.isCustom ? customInd?.name : nil) ?? m.kind
        m.color = customInd?.color ?? Color(hex: "0050FF")!
        return m
    }

    /// 当前主图自定义指标（从共享仓库中按当前周期激活的 ID 派生）
    var activeCustomIndicator: CustomIndicator? {
        customStore.indicators.first { $0.id == config.activeCustomIndicatorID(for: self.period) && availableInCurrentPeriod($0) }
    }

    // MARK: - 配色

    var upColor: Color { AppColors.marketUp }
    var downColor: Color { AppColors.marketDown }
    var gridColor: Color { AppColors.textTertiary.opacity(0.22) }
    var axisTextColor: Color { AppColors.textPrimary.opacity(0.55) }
    private var bollColor: Color { Color(red: 0.4, green: 0.4, blue: 0.9) }
    private var ma5Color: Color { AppColors.textPrimary.opacity(0.75) }
    private var ma10Color: Color { Color.orange }
    private var ma20Color: Color { Color.pink }

    func maColor(_ i: Int) -> Color {
        let colors = [AppColors.textPrimary.opacity(0.75), Color.orange, Color.pink, AppColors.accent,
                      Color(red: 0.9, green: 0.6, blue: 0), Color.teal, Color.purple, Color.brown]
        return colors[i % colors.count]
    }

    var sortedData: [KlineItem] { sortedAll }
    private var closes: [Double] { baseCloses }
    private var highs: [Double] { baseHighs }
    private var lows: [Double] { baseLows }
    private var opens: [Double] { baseOpens }
    var volumes: [Double] { baseVolumes }
    var turnovers: [Double] { baseTurnovers }

    // MARK: - 可见窗口

    var count: Int { min(max(20, Int(visibleCount.rounded())), capVisibleCount) }
    var maxVisibleCount: Int { sortedData.count }
    /// 可见 K 线数上限：非放大与放大模式都允许显示全部 K 线（不限制）
    var capVisibleCount: Int { maxVisibleCount }
    /// 训练态右边界：包含训练日的本周期 K 线索引（nil = 非训练态 / 无数据）。
    /// 通达信口径下周期 K 线 date 为周期末（周线周五/月末），因此取「所属周期区间包含训练日」的那根，
    /// 而不是按 date <= 训练日取前一根（否则月中训练日会丢掉当月的形成中 K 线）。
    var trainingEndIndex: Int? {
        guard let maxDate = trainingMaxDate, !sortedData.isEmpty else { return nil }
        return containingIndex(to: maxDate)
    }
    /// 右缘（endIndex）的硬上界：训练态取训练日索引，否则取最后一根
    var maxEndIndexUpperBound: Int { trainingEndIndex ?? (sortedData.count - 1) }
    /// 训练态右缘锚定偏移：取该值时 endIndex 恰落在训练日（打开与推进后据此把右缘钉到训练日）
    var maxEndOffset: Int { max(0, (sortedData.count - 1) - maxEndIndexUpperBound) }
    /// 横向平移的 endOffset **下界**：训练态不得把右缘推到训练日之后（下界即训练日锚定值），
    /// 非训练态为 0（与改动前完全一致）。
    /// 平移 / 惯性 / 贴边滚动 / 悬浮按钮推进都必须以它为下界：若允许 endOffset 越过锚点，
    /// endIndex 会被 `min(maxEndIndexUpperBound)` 钉住不动、而 panOffset 仍在累计进位 →
    /// 表现为边界上"滑一格又弹回"的高频抖动（用户实证：训练态惯性滑动期间）。
    var minPanEndOffset: Int { trainingMaxDate == nil ? 0 : maxEndOffset }
    /// 朝「更新方向」还能推进多少根 K 线：按**可见窗口右缘**度量（等于 maxEndIndexUpperBound - endIndex）。
    /// 非训练态下该值恒等于 endOffset（与原实现一致）；训练态下右缘被钉住时为 0，据此立即停住惯性/滚动。
    var panRoomTowardNewer: Int { max(0, maxEndIndexUpperBound - endIndex) }
    var endIndex: Int {
        let maxEnd = sortedData.count - 1
        let minEnd = max(0, count - 1)
        // 训练态：只收紧右缘上界到训练日索引——训练日之后的 K 线一律不进可见窗口，
        // 而向左查看更早历史不受限（endOffset 的常规钳制保持不变）
        return min(maxEndIndexUpperBound, max(minEnd, maxEnd - endOffset))
    }
    var startIndex: Int { max(0, endIndex - count + 1) }
    var slice: [KlineItem] {
        guard startIndex <= endIndex, startIndex >= 0, endIndex < sortedData.count else { return [] }
        return Array(sortedData[startIndex...endIndex])
    }
    /// 曲线数组按可见窗口切片：长度不足（数据追加后曲线仍为旧长度）时钳位并用 NaN 补齐，
    /// 绝不整条返回空数组——否则一旦窗口末端越过旧数组长度，整条指标（含所有通道）会瞬间消失。
    private func sliceArr(_ arr: [Double]) -> [Double] {
        let n = max(0, endIndex - startIndex + 1)
        guard n > 0, startIndex < arr.count else { return [] }
        var out = [Double](repeating: .nan, count: n)
        let lo = max(0, startIndex)
        let hi = min(endIndex, arr.count - 1)
        if lo <= hi {
            for i in lo...hi { out[i - startIndex] = arr[i] }
        }
        return out
    }
    func sliceColors(_ arr: [Color]?) -> [Color]? {
        guard let arr, !arr.isEmpty, startIndex <= endIndex, endIndex < arr.count else { return arr }
        return Array(arr[startIndex...endIndex])
    }

    // MARK: - 镜像（多/空）

    /// 主图是否开启空头镜像（纯取负）
    var mainMirrored: Bool { config.mainMirrored }

    /// 取负：主图开启镜像时把数值取负
    func mir(_ v: Double) -> Double { mainMirrored ? -v : v }

    /// 可见窗口曲线的取负版本（用于画布），未镜像时原样返回
    func mirroredSliceArr(_ values: [Double]) -> [Double] {
        let s = sliceArr(values)
        guard mainMirrored else { return s }
        return s.map { -$0 }
    }

    /// 副图可见窗口曲线的取负版本（全局空头镜像开启时）
    func subMirroredSliceArr(_ values: [Double]) -> [Double] {
        let s = sliceArr(values)
        guard config.mainMirrored else { return s }
        return s.map { -$0 }
    }

    /// 镜像后的可见 K 线（OHLC 取负；日期/量额不变，仅供画布绘制）
    var mirroredSlice: [KlineItem] {
        guard mainMirrored else { return slice }
        return slice.map { it in
            KlineItem(date: it.date, open: -it.open, high: -it.high, low: -it.low,
                      close: -it.close, volume: it.volume, turnover: it.turnover)
        }
    }

    /// 镜像后的跳空缺口（top/bottom 取负）
    var mirroredGaps: [GapInfo] {
        guard mainMirrored else { return computation.gaps }
        return computation.gaps.map { g in GapInfo(startIdx: g.startIdx, top: -g.top, bottom: -g.bottom, isUp: g.isUp, filledIdx: g.filledIdx) }
    }

    /// 镜像后的最新一根 K 线（最新价线用）。
    /// 训练态取「形成中」合成K线：最新价线应落在**训练日收盘**上，而不是库内那根含训练日之后数据的完整大周期K线。
    var mirroredLatest: KlineItem? {
        guard let last = trainingFormingBar ?? sortedAll.last else { return nil }
        guard mainMirrored else { return last }
        return KlineItem(date: last.date, open: -last.open, high: -last.high, low: -last.low,
                         close: -last.close, volume: last.volume, turnover: last.turnover)
    }

    /// 主图价格范围：开启镜像时取负（数值与坐标标签都会镜像为负）
    private func mirroredRange(_ r: ClosedRange<Double>) -> ClosedRange<Double> {
        guard mainMirrored else { return r }
        return (-r.upperBound)...(-r.lowerBound)
    }

    /// 指标栏取值：有光标时取光标值，否则取可见窗口最右侧值。
    /// 全部改为 O(1)/有界查找，避免拖拽时对整表做 O(n) 反向扫描（卡顿根源之一）。

    // MARK: - 指标序列计算


    /// 主图是否裸K：用户手动设置 或 主图放大模式（全屏裸K，不计算任何指标）
    var isBareK: Bool { bareFromSub || config.showBareK || mainFullscreen }

    /// 自定义公式编辑器全屏弹出控制：单图直接挂 showCustomEditor；联动仅「激活者」tile 弹出。
    private var customEditorBinding: Binding<Bool> {
        Binding(
            get: { showCustomEditor && (!isLinkedTile || editorOwnerIndex == selfIndex) },
            set: { if !$0 { showCustomEditor = false } }
        )
    }
    /// 系统指标编辑器全屏弹出控制：同上。
    private var systemEditorBinding: Binding<Bool> {
        Binding(
            get: { showSystemEditor && (!isLinkedTile || editorOwnerIndex == selfIndex) },
            set: { if !$0 { showSystemEditor = false } }
        )
    }



    // MARK: - 主图价格区间

    /// 参与主图价格范围计算的可见 K 线：训练态把右缘那根替换为「形成中」合成形态
    /// （其余情况与 slice 完全一致，零额外开销）
    private var displayRangeSlice: [KlineItem] {
        guard let idx = trainingFormingIndex, let f = trainingFormingBar,
              idx >= startIndex, idx <= endIndex else { return slice }
        var arr = slice
        arr[idx - startIndex] = f
        return arr
    }

    /// 缠论中枢轨道通道（区间内常值、区间外 NaN）：绘制时对超出 y 轴范围的轨道削顶钳边
    static func isChanRail(_ kind: String?) -> Bool {
        switch kind {
        case "CHANBIZG", "CHANBIZD", "CHANSEGZG", "CHANSEGZD": return true
        default: return false
        }
    }

    var priceRange: ClosedRange<Double> {
        guard !slice.isEmpty else { return 0...100 }
        // 训练态：右缘那根（含训练日）替换为「形成中」合成形态后参与范围计算——
        // 否则会把训练日之后的极值（整周/整月的高低点）算进 y 轴，等于泄漏未来数据
        let ranged = displayRangeSlice
        var minLow = ranged.map(\.low).min() ?? 0
        var maxHigh = ranged.map(\.high).max() ?? 100
        // 默认打开"指标不挤压K线"：范围只按K线自身计算；关闭时才纳入指标线范围（K线被挤压）
        // 缠论中枢轨道**不并入** y 轴范围（K 线优先）：越界轨道由绘制层钳到画布边缘 + 虚线提示，
        // 避免「把 K 线压扁」与「轨道被裁掉看不见」两种糟糕结果同时出现。
        if !displaySettings.indicatorNotSqueezeKline {
            let offsets = Array(startIndex...endIndex).filter { $0 < closes.count }
            var all: [Double] = []
            for line in computation.mainCurves {
                for idx in offsets where idx < line.values.count {
                    let v = line.values[idx]
                    if !v.isNaN { all.append(v) }
                }
            }
            if let minV = all.min() { minLow = min(minLow, minV) }
            if let maxV = all.max() { maxHigh = max(maxHigh, maxV) }
        }
        let padding = (maxHigh - minLow) * 0.05
        let range = (minLow - padding)...(maxHigh + padding)
        // 空头镜像：价格范围取负，K线与指标随之镜像
        return mirroredRange(range)
    }

    // MARK: - 副图坐标范围

    func subRange(_ m: SubChartModel) -> (min: Double, max: Double) {
        let offsets = Array(startIndex...endIndex)
        var values: [Double] = []
        for line in m.curves {
            for idx in offsets where idx < line.values.count {
                let v = line.values[idx]
                if !v.isNaN { values.append(v) }
            }
        }
        let r: (min: Double, max: Double)
        if m.kind == "VOL" || m.kind == "AMO" {
            // VOL/AMO 无公式模板，是成交量/成交额柱，最低值恒为 0
            let mx = values.max() ?? 1
            r = (0, mx * 1.08)
        } else if let mn = values.min(), let mx = values.max(), mn != mx {
            // 其余均为 .tdx 公式输出曲线，统一按实际数据 min/max 加留白，不按指标名特判
            let pad = (mx - mn) * 0.05
            r = (mn - pad, mx + pad)
        } else {
            r = (0, 100)
        }
        // 空头镜像（取负）：范围镜像为 (-max)...(-min)，曲线随之镜像
        if config.mainMirrored { return (-r.max, -r.min) }
        return r
    }

    // MARK: - 手势

    var menuIsOpen: Bool { editorUI.showMainSheet || editorUI.showSubSheet || showCustomEditor || showSystemEditor }

    func clamp<V: Comparable>(_ v: V, _ lo: V, _ hi: V) -> V { min(max(v, lo), hi) }

    /// 标签文本实际渲染宽度（含左右各 4pt 内边距）：用于贴边判定，避免用估算半宽导致提前贴边


    // MARK: - Body

    var body: some View {
        GeometryReader { geometry in
            let width = max(1, geometry.size.width)
            let candleSpacing = width / CGFloat(max(1, count))
            let legendHeight: CGFloat = 18
            // 时间轴固定紧凑高度，把剩余空间全部还给主图，消除底部大块空白；
            // 双盲训练隐藏整条时间轴（高度置 0 且不渲染时间轴行，多出的高度还给图表）
            let timeHeight: CGFloat = isBlindTraining ? 0 : 18
            // 行情数据行 + 百分比行固定高度（各与时间轴同高）：两行位于主图指标两行下方、主图上方
            let quoteHeight = Self.quoteRowHeight
            let quoteTotalHeight = quoteHeight * 2
            let chartHeight = max(1, geometry.size.height - 4 * legendHeight - timeHeight - quoteTotalHeight)
            // 主图放大模式下副图（含名称/指标栏）完全不显示，主图占满全部剩余空间
            let sub1Height = mainFullscreen ? 0 : chartHeight * 0.15
            let sub2Height = sub1Height
            let sub3Height = sub1Height
            let mainHeight = mainFullscreen
                // 放大模式：副图不显示，主图占满 legend 行 + 行情行 + 百分比行 + 时间轴之外的剩余空间，
                // 保证 VStack 总高度仍等于屏幕高度，顶部 legend 栏和底部时间轴位置不因居中而偏移
                ? max(1, geometry.size.height - legendHeight - timeHeight - quoteTotalHeight)
                : max(1, chartHeight - sub1Height - sub2Height - sub3Height)

            // 主图面板顶 = 主图指标数值栏 + 行情数据行 + 百分比行
            let mainTop = legendHeight + quoteTotalHeight
            let mainBottom = mainTop + mainHeight
            let mainCenterY = mainTop + mainHeight / 2
            let s1Top = mainBottom + legendHeight
            let s1Bottom = s1Top + sub1Height
            let s2Top = s1Bottom + legendHeight
            let s2Bottom = s2Top + sub2Height
            let s3Top = s2Bottom + legendHeight
            let s3Bottom = s3Top + sub3Height

            ZStack {
                VStack(spacing: 0) {
                    mainLegendRow(height: legendHeight).zIndex(30)
                    // 行情信息栏（两行）：上行 开/收/高/低/额 绝对值，下行 开/收/高/低 相对昨收百分比 + 振幅百分比；
                    // 联动 tile 中两行作为一个整体同步横向拖动
                    axisQuoteRows(width: width, height: quoteTotalHeight)
                    mainChart(width: width, candleSpacing: candleSpacing, height: mainHeight,
                              secondCursorIndex: (isLinkedSecondCursorView && !hideLinkedCursors) ? secondCursorIndex : nil)
                    if !mainFullscreen {
                        subLegendRow(model: subTop, height: legendHeight).zIndex(30)
                        subChart(model: subTop, width: width, candleSpacing: candleSpacing, height: sub1Height,
                                 slot: .top, secondCursorIndex: (isLinkedSecondCursorView && !hideLinkedCursors) ? secondCursorIndex : nil)
                        subLegendRow(model: subBottom, height: legendHeight).zIndex(30)
                        subChart(model: subBottom, width: width, candleSpacing: candleSpacing, height: sub2Height,
                                 slot: .bottom, secondCursorIndex: (isLinkedSecondCursorView && !hideLinkedCursors) ? secondCursorIndex : nil)
                        subLegendRow(model: subThird, height: legendHeight).zIndex(30)
                        subChart(model: subThird, width: width, candleSpacing: candleSpacing, height: sub3Height,
                                 slot: .third, secondCursorIndex: (isLinkedSecondCursorView && !hideLinkedCursors) ? secondCursorIndex : nil)
                    }
                    // 底部仅剩时间轴一行（贴底）；双盲训练隐藏时间轴
                    if !isBlindTraining {
                        timeAxis(width: width, candleSpacing: candleSpacing, height: timeHeight)
                    }
                }
                // 双指手势层：按面板分片覆盖（主图/各副图各一块），不覆盖 legend 行的按钮，
                // 面板上的单指触摸沿响应链派发给祖先 ZStack 上的 chartDragGesture
                twoFingerLayer(width: width, rect: CGRect(x: 0, y: mainTop, width: width, height: mainHeight))
                if !mainFullscreen {
                    twoFingerLayer(width: width, rect: CGRect(x: 0, y: s1Top, width: width, height: sub1Height))
                    twoFingerLayer(width: width, rect: CGRect(x: 0, y: s2Top, width: width, height: sub2Height))
                    // 副图3 不挂双指层：面板手势整体禁用（虚拟按钮预留区）
                }
            }
            .contentShape(Rectangle())
            .gesture(chartDragGesture(width: width, candleSpacing: candleSpacing, mainTop: mainTop, mainBottom: mainBottom,
                                      s1Top: s1Top, s1Bottom: s1Bottom, s2Top: s2Top, s2Bottom: s2Bottom,
                                      s3Top: s3Top, s3Bottom: s3Bottom))
            // 训练态不挂副图轻点手势（含手动手势识别开销），避免副图点击信号影响训练态交互
            .simultaneousGesture(subAreaTapGesture(
                chartOriginY: geometry.frame(in: .named(KlineCardSwitchController.coordinateName)).minY,
                s1Top: s1Top, s1Bottom: s1Bottom,
                s2Top: s2Top, s2Bottom: s2Bottom,
                s3Top: s3Top, s3Bottom: s3Bottom),
                including: isTrainingMode ? GestureMask.none : .all)
            .overlay {
                // 本层全部是纯装饰覆盖（范围框蓝轴/底纹、十字光标横竖线与标签、联动第二光标），
                // 不含任何可点击控件；整体禁用命中测试，避免大面积 Rectangle（尤其范围框底纹）
                // 截走触摸导致点在范围框区域内无法触发放置/取消第二光标。
                // 所有触摸统一由下层 chartDragGesture 处理。
                ZStack(alignment: .topLeading) {
                    // 范围框：光标联动模式用旧的双竖轴（来源大周期→本视图小周期）；
                    // 多周期联动范围框模式用共享选区按日期映射出的可编辑范围框。
                    // 两模式互斥：cursorLinkEnabled 与 rangeLinkEnabled 不会同时为真。
                    // 自动播放期间隐藏所有联动光标（含小周期视图的范围框）
                    if !hideLinkedCursors, let rg = activeRangeIndices {
                        LinkRangeAxisOverlay(startIndex: startIndex, endIndex: endIndex,
                                             left: rg.left, right: rg.right, candleSpacing: candleSpacing,
                                             panOffset: panOffset,
                                             panels: mainFullscreen
                                                ? [(mainTop, mainBottom)]
                                                : [(mainTop, mainBottom),
                                                   (s1Top, s1Bottom),
                                                   (s2Top, s2Bottom),
                                                   (s3Top, s3Bottom)])
                            .equatable()
                    }
                    // 可交互光标横线 y：
                    //   联动接收态 → 按联动K线收盘价反算（fixedPrice 同步传入，标签精确显示收盘价）；
                    //   本地手指操作/单图 → 手指位置 crosshairY，轻点等无手指位置时回退主图中线。
                    let interactiveCY = linkedCursorClose.map {
                        priceToY($0, mainTop: mainTop, mainBottom: mainBottom, mainHeight: mainHeight)
                    } ?? crosshairY ?? mainCenterY
                    cursorOverlay(index: hideLinkedCursors ? nil : renderCursorIndex, y: interactiveCY, compare: pinnedIndex, fixedPrice: linkedCursorClose, width: width, height: geometry.size.height,
                                  candleSpacing: candleSpacing,
                                  mainTop: mainTop, mainBottom: mainBottom, mainHeight: mainHeight,
                                  s1Top: s1Top, s1Bottom: s1Bottom, s1Height: sub1Height,
                                  s2Top: s2Top, s2Bottom: s2Bottom, s2Height: sub2Height,
                                  s3Top: s3Top, s3Bottom: s3Bottom, s3Height: sub3Height)
                    // 固定光标：横线 y 用固定价格反算（主图），平移/缩放后价格不随可见窗口变化
                    let pinnedCY = pinnedPrice.map { priceToY($0, mainTop: mainTop, mainBottom: mainBottom, mainHeight: mainHeight) } ?? pinnedY
                    cursorOverlay(index: hideLinkedCursors ? nil : pinnedIndex, y: pinnedCY, compare: nil, fixedPrice: pinnedPrice, width: width, height: geometry.size.height,
                                  candleSpacing: candleSpacing,
                                  mainTop: mainTop, mainBottom: mainBottom, mainHeight: mainHeight,
                                  s1Top: s1Top, s1Bottom: s1Bottom, s1Height: sub1Height,
                                  s2Top: s2Top, s2Bottom: s2Bottom, s2Height: sub2Height,
                                  s3Top: s3Top, s3Bottom: s3Bottom, s3Height: sub3Height)
                    // 非来源的小周期范围框 / 大周期复盘视图的本地「第二个十字光标」：横线 + 左侧数值标签。
                    // 竖线（分段贯穿主图/副图）与顶部日期标签由各面板内 secondary 竖线绘制；
                    // 不发布联动、不影响来源与其他视图（复盘画面下与联动复盘十字光标并存）
                    if !hideLinkedCursors, isLinkedSecondCursorView, let sIdx = secondCursorIndex, let sY = secondCursorY {
                        let cy = min(max(sY, 0), geometry.size.height)
                        let valueText = crosshairValueText(at: cy, mainTop: mainTop, mainBottom: mainBottom, mainHeight: mainHeight,
                                                           s1Top: s1Top, s1Bottom: s1Bottom, s1Height: sub1Height,
                                                           s2Top: s2Top, s2Bottom: s2Bottom, s2Height: sub2Height,
                                                           s3Top: s3Top, s3Bottom: s3Bottom, s3Height: sub3Height)
                        let lineGap = crosshairLineGap(index: sIdx, compare: nil, otherIndex: nil, otherCompare: nil,
                                                       cy: cy, candleSpacing: candleSpacing, width: width,
                                                       mainTop: mainTop, mainHeight: mainHeight)
                        SecondCursorHorizontalOverlay(startIndex: startIndex, endIndex: endIndex, index: sIdx, y: cy,
                                                      width: width, height: geometry.size.height,
                                                      candleSpacing: candleSpacing,
                                                      mainTop: mainTop, mainBottom: mainBottom, mainHeight: mainHeight,
                                                      s1Top: s1Top, s1Bottom: s1Bottom, s1Height: sub1Height,
                                                      s2Top: s2Top, s2Bottom: s2Bottom, s2Height: sub2Height,
                                                      s3Top: s3Top, s3Bottom: s3Bottom, s3Height: sub3Height,
                                                      valueText: valueText, gapRanges: lineGap)
                            .equatable()
                    }
                }
                .allowsHitTesting(false)
                // 范围框底纹/竖轴跟随 panOffset 亚像素平移时可能暂时越出视图边界，
                // 统一裁剪在本视图内，避免画到相邻 tile
                .clipped()
            }
            // 公式编辑器：用 fullScreenCover（窗口级、不受联动 tile 半屏 frame 限制）呈现，做到真全屏。
            // 联动时多 tile 共享 showCustomEditor，只有「激活者」tile（selfIndex == editorOwnerIndex）真正弹出。
            .fullScreenCover(isPresented: customEditorBinding) {
                FormulaEditorView(data: sortedData, period: period) {
                    showCustomEditor = false
                } onSaved: { ind in
                    switch editorUI.editorTarget {
                    case .main: activateCustom(ind)
                    case .sub:
                        let m = model(for: editorUI.editingSlot)
                        activateSubCustom(m, ind)
                    }
                }
            }
            .fullScreenCover(isPresented: systemEditorBinding) {
                if let isMain = editorUI.systemEditorIsMain {
                    SystemIndicatorEditorContainer(data: sortedData, isMain: isMain, period: self.period, initialSubId: editorUI.systemEditorSubId) {
                        showSystemEditor = false
                    } onSaved: { _ in
                        if isMain {
                            recomputeMainCurves(force: true)
                        } else {
                            recomputeSub(model(for: editorUI.editingSlot), force: true)
                        }
                    }
                }
            }
            .overlay {
                if editorUI.showMainSheet {
                    bottomSheet(geometry: geometry, heightFraction: 0.8) {
                        mainSheetContent
                    } onClose: { editorUI.showMainSheet = false }
                } else if editorUI.showSubSheet {
                    bottomSheet(geometry: geometry, heightFraction: 0.8) {
                        subSheetContent
                    } onClose: { editorUI.showSubSheet = false }
                }
            }
            .onChange(of: pinEnabled) { enabled in
                if enabled {
                    // 开启：把当前屏幕上那一个光标固定下来，准备点击产生第二个光标
                    guard let idx = selectedIndex else { return }
                    pinnedIndex = idx
                    pinnedY = crosshairY
                    // 记录固定时刻的横轴价格（仅主图区域有效）：平移/缩放后固定光标的横线仍位于该价格处
                    if let cy = crosshairY, isInPanel(cy, mainTop, mainBottom) {
                        pinnedPrice = priceAtY(cy, mainTop: mainTop, mainBottom: mainBottom, mainHeight: mainHeight)
                    } else {
                        pinnedPrice = nil
                    }
                    selectedIndex = nil
                    crosshairY = nil
                } else {
                    // 关闭：清除所有光标
                    selectedIndex = nil
                    crosshairY = nil
                    pinnedIndex = nil
                    pinnedY = nil
                    pinnedPrice = nil
                    clearSecondCursor()
                }
                notifyHasCursor()
            }
            // 把主图竖直中线与高度同步给 @State（供悬浮按钮点击/转圈生成光标时取用）：
            // 只在本视图自己读写，切换主图放大会经 onChange 更新
            .onAppear {
                accessoryMainCenterY = mainCenterY
                accessoryMainHeight = mainHeight
            }
            .onChange(of: mainCenterY) { accessoryMainCenterY = $0 }
            .onChange(of: mainHeight) { accessoryMainHeight = $0 }
        }
        .background(AppColors.pageBackground)
        .onAppear {
            // 应用当前周期的 K 线数量配置（.id 重建后 @State 已回到默认 100，这里写入配置值）
            if let saved = initialVisibleCount {
                visibleCount = clamp(saved, 20, CGFloat(capVisibleCount))
            }
            // 训练态：打开即以训练日为右缘（endOffset 取锚定值，使 endIndex 落在训练日）
            if trainingMaxDate != nil { endOffset = maxEndOffset }
            // 切标/视图重建后若光标联动仍保留进度日期（切换标的保持日期位置）：
            // 按该日期重新定位视口；来源视图同步刷新来源周期/范围/日期序列（自动播放按新标的周期推进）
            if cursorLinkEnabled, let date = linkSync.cursorDate {
                if linkSync.sourceID == selfIndex {
                    linkSync.sourcePeriod = period
                    linkSync.sourceRange = KlinePeriod.periodDateRange(period, date: date)
                    let dates = sortedData.map(\.date)
                    if linkSync.sourceDates != dates { linkSync.sourceDates = dates }
                }
                applyLinkCursor(date)
            }
            // 记录当前图表配置状态（周期/主图/副图/自定义），供外部读取 debug_log.txt 做自动化校验
            logChartState()
            // 周期一致性校验（单图模式）：联动态下真正的校验在 LinkedKlineTile.loadData 的
            // chartSeries 赋值那一瞬间做（避免 "view.period 已切换但 series 还是旧值" 的
            // 假阳性）。单图模式这里安全，因为构造参数 series/period/metaId 来自同步
            // cache，天然对齐。isolatedSubs (metaId==nil, 联动态 tile) 跳过本次校验，
            // 改由 loadData 侧调用 static 版本。
            if metaId != nil { verifyPeriodSignature() }
            // 联动复盘：切周期/标的导致 .id 重建后，若联动光标仍在（cursorDate 未变、
            // 不会再收到 onChange），立即补一次来源数据加载请求，命中缓存则当帧即可合成
            ensureLinkSourceBars()
            // 训练态：确保「形成中K线」所需的（本标的, 周线）数据已请求；到达后经 revision 触发重绘
            ensureTrainingSourceBars()
            // as-of 同理：重建后若合成态成立，直接按缓存恢复/调度指标点重算；
            // 训练态同时排好后续若干训练日的 as-of 预取队列（等全历史指标算完后再启动）
            scheduleAsOf(effectiveAsOfTrigger)
            refreshTrainingAsOfPrefetch()
            // 把主图指标按钮标题/点击行为同步给外层信息栏
            syncMainLegendPortal()
            // 副图配置已持久化在共享仓库，无需重置
            // 联动隔离视图（isolatedSubs=metaId=nil）：强制前台同步重算，
            // 不依赖共享缓存/后台预计算推进，保证搜索切标后新标的副图第一时间完整显示。
            // 普通单图（有缓存可用）：先走不强制路径，命中缓存恢复/短可见窗口近似后由后台补齐。
            refreshCurves(force: isolatedSubs)
            // 先显示当前可见窗口（不卡），随后后台全量预计算更久远历史指标。
            // 单图：此处立即发起（有 (标的,周期) 缓存短路，一次性）。
            // 联动多图 tile：**不**在此立即发起——缓存未命中时立即发起会抢在预热波次之前占住
            // 共享引擎队列，把前台近似顶成全量（用户实证"多图都是全量"）；改为预热波次落盘后触发，
            // 见 kickPrefetchAfterWarmup()（保证「先预热 → 再全量」的顺序与每格只跑一次）。
            // 缓存命中时 startPrefetch 本身会被完成标记短路，跳过调用无副作用。
            if metaId != nil && !isLinkedTile { startPrefetch() }
            notifyHasCursor()
            // 多周期联动范围框：模式已开启且本格是最右侧基准视图时补发初始范围
            // （模式开启瞬间由 onChange 触发；本处覆盖「tile 数据晚到、KlineChartView 后创建」的时序）
            publishInitialLinkedRangeIfNeeded()
            // 首屏内容就绪判断（缓存命中时当帧即就绪；异步波次由下方 onChange 驱动）
            scheduleContentReadyFallback()
            DispatchQueue.main.async { evaluateChartContentReady() }
        }
        .onChange(of: rangeLinkEnabled) { on in
            if on {
                publishInitialLinkedRangeIfNeeded()
            } else {
                // 模式关闭：清掉可能残留的拖拽 latch（共享选区由外层清）
                drag.rangeDragDecided = false
                drag.rangeDragEdge = nil
                drag.rangeDragActive = false
            }
        }
        .onChange(of: isRangeBaseTile) { _ in
            // 视图数量变化导致「谁是最右格」改变时，由新的最右格补发初始范围（仅选区为空时生效）
            publishInitialLinkedRangeIfNeeded()
        }
        // 信息栏「适配范围框」按钮：按视图 index 广播，只有匹配的 tile 调整自己的视口
        .onReceive(NotificationCenter.default.publisher(for: .klineFitRange)) { note in
            guard rangeLinkEnabled,
                  let idx = note.userInfo?["idx"] as? Int,
                  idx == selfIndex else { return }
            fitLinkedRangeToViewport()
        }
        // 外层传入的可见 K 线数变化（典型：在 K 线设置里修改当前周期的「K线数量」）
        // → **立即应用**，无需等待图表实例重建。
        .onChange(of: initialVisibleCount) { newValue in
            guard let v = newValue else { return }
            visibleCount = clamp(v, 20, CGFloat(capVisibleCount))
        }
        .onChange(of: mainLegendTitle) { _ in
            // 指标配置/裸K/放大模式等引起标题变化时，同步给外层信息栏按钮
            syncMainLegendPortal()
        }
        // 联动 tile：主图放大按钮在信息栏第一行渲染，下列状态变化会影响其图标/高亮/文案，
        // 需同步给 portal（单图场景 portal 不渲染该按钮，同步为空操作）
        .onChange(of: mainFullscreen) { _ in syncMainLegendPortal() }
        .onChange(of: pinnedIndex) { _ in syncMainLegendPortal() }
        .onChange(of: renderCursorIndex) { _ in syncMainLegendPortal() }
        .onChange(of: count) { _ in syncMainLegendPortal() }
        .onDisappear {
            // 视图被移除（切换周期/退出详情页）时停止本视图的预计算任务：
            // 否则任务会继续向「共享的副图模型」写曲线，与切换后的新视图抢写，
            // 导致副图曲线错位/变空。其它周期由后台 prefetchOtherPeriod 独立补齐
            computation.prefetchToken = nil
            // 同时终止惯性滑动：CADisplayLink 持有动画器 target，不终止会随悬空闭包
            // 继续写已销毁视图的 @State（白耗帧且可能掩盖新视图的初始状态）
            cancelPanInertia()
            // 「光标贴边自动拖动」同为 CADisplayLink 驱动，同样必须终止
            stopEdgeAutoScroll()
            // 离开训练图表：清掉尚未开始的后续训练日 as-of 预取，避免后台继续白算
            asOfModel.prefetchQueue = []
            asOfModel.prefetchAllowed = false
            // 取消内容就绪兜底计时；若已上报就绪则撤销（页面切换/图表重建时由新实例重新上报）
            contentReadyToken += 1
            if contentReadyReported {
                contentReadyReported = false
                onContentReady?(false)
            }
        }
        .onChange(of: sortedData.count) { _ in
            // 数据刷新（实时K线追加/历史预取落盘等）：终止惯性——动画器闭包持有旧的
            // 数据副本，边界钳制（sortedData.count - count）会与新数据失真
            cancelPanInertia()
            stopEdgeAutoScroll()
            // 训练态：数据长度变化后若右缘落后于训练日，重新锚定到训练日
            if trainingMaxDate != nil, maxEndIndexUpperBound > endIndex { endOffset = maxEndOffset }
        }
        // 训练日推进（trainingMaxDate 变化）：新的右缘上界超过当前右缘时，把右缘跟进到新的训练日
        // （nearestIndex / sortedData 变化都由本模块自行重算：切周期时视图 .id 重建走 onAppear）。
        // ⚠️ 这里**不重载任何数据**：训练日的推进只等价于「窗口右移一根」，右缘那根的「形成中」形态
        // 由 trainingFormingBar 单点合成 + as-of 指标点重算跟随（与非训练态手拖主图同一条廉价路径），
        // 因此不会出现"整屏白屏转圈 / 图表重建"的闪烁。
        .onChange(of: trainingMaxDate) { newValue in
            guard newValue != nil else {
                // 隐藏未来 / 自动播放结束（显示未来）/ 训练结束：恢复显示完整数据；
                // 光标联动仍有光标时以光标日期为中心重新定位（保持播放进度位置），否则回到最新
                if cursorLinkEnabled, let date = linkSync.cursorDate {
                    applyLinkCursor(date, force: true)
                } else {
                    endOffset = 0
                }
                return
            }
            ensureTrainingSourceBars()
            if maxEndIndexUpperBound > endIndex { endOffset = maxEndOffset }
        }
        .onChange(of: selectedIndex) { newIdx in
            klineDebug("[KlineDebug] 光标变化(selectedIndex) -> new:\(String(describing: newIdx)) | 变化后副图:[\(subTop.kind):\(subTop.curves.count), \(subBottom.kind):\(subBottom.curves.count), \(subThird.kind):\(subThird.curves.count)] pinned:\(String(describing: pinnedIndex))")
            notifyHasCursor()
            publishLinkCursor(index: newIdx)
            // 「光标贴边自动拖动」的唯一停法之一：该光标被现有任何方式清除（轻点清除、
            // 关闭光标联动、退出联动、切周期/标的销毁视图等最终都会让 selectedIndex 归 nil）
            if newIdx == nil { stopEdgeAutoScroll() }
        }
        // 悬浮按钮（新按钮）环上转圈 → 光标推进命令。仅主格消费（其余格在方法内直接 return）；
        // 无命令时本路径不写任何状态，既有手势/惯性/贴边自动滚动/联动发布全部不参与。
        // dropFirst：@Published 订阅时会立即重放当前值，而这只表现为「建立订阅那一刻的旧命令」——
        // 必须丢掉（否则「无光标 → 生成」分支会让新出现的图表凭空长出一个光标）；seq 再去重一层
        .onReceive(FloatingAccessoryCoordinator.shared.$cursorAdvance.dropFirst()) { cmd in
            applyAccessoryCursorAdvance(cmd)
        }
        // 点击新按钮 B' → 被驱动那一格的可见窗口朝「更新」方向平移一根。
        // 同样只由主格消费、同样 dropFirst + seq 两层去重，空转期零写入
        .onReceive(FloatingAccessoryCoordinator.shared.$windowNudge.dropFirst()) { cmd in
            applyAccessoryWindowNudge(cmd)
        }
        // 转圈结束收尾：只在 true → false 的边沿动作（订阅时的初始 false 与转圈中的 true 都不写状态），
        // isRotating 由按钮侧在 onEnded / onDisappear 置 false，故视图销毁也走这条收尾
        .onReceive(FloatingAccessoryCoordinator.shared.$isRotating) { rotating in
            finishAccessoryRotation(rotating)
        }
        .onChange(of: cursorClearToken) { _ in
            // 外层广播：清掉本视图所有十字光标（切换光标联动开/关、退出联动等场景）
            clearLocalCursors()
        }
        // 点击新按钮 B' 的「清除屏幕上全部视图的光标」广播。
        // ⚠️ 消费端**跳过主格**：主格由 applyAccessoryWindowNudge 在「放光标之前」同步清自己，
        // 若这里也把主格清一遍，清除就会取决于投递时序 —— 一旦晚于放光标那一步，
        // 刚放好的光标会被自己擦掉（表现为「点了 B' 永远看不到最右缘那个光标」）。
        // 这里**只清本地光标**，不碰共享的 linkSync：联动光标字段一律由主格在同步块里清理并重发，
        // 否则其它格的这套写入同样可能晚于主格的发布、把刚建立的联动来源又清成 nil
        .onReceive(FloatingAccessoryCoordinator.shared.$clearAllCursorsSeq.dropFirst()) { _ in
            guard !isMainTile else { return }
            clearLocalCursors()
        }
        .onChange(of: linkSync.cursorDate) { date in
            applyLinkCursor(date)
        }
        .onChange(of: effectiveAsOfTrigger) { t in
            // 合成内容/光标日期/训练日/指标配置变化 → 调度（或清空）as-of 单点重算
            scheduleAsOf(t)
            // 训练态：触发变化意味着训练日推进/配置变化 → 重建「后续 N 步」as-of 预取窗口
            refreshTrainingAsOfPrefetch()
            evaluateChartContentReady()
        }
        .onChange(of: computation.bgCoverageEnd) { _ in
            // 训练态全历史指标算完后才启动后续训练日 as-of 预取，避免抢占启动波次
            pumpTrainingAsOfPrefetch()
            evaluateChartContentReady()
        }
        // 内容就绪驱动：主图/三副图提交版本 + as-of 结果应用（任一到位后重新评估）
        .onChange(of: computation.mainCurvesRevision) { _ in evaluateChartContentReady() }
        .onChange(of: subTop.curvesRevision) { _ in evaluateChartContentReady() }
        .onChange(of: subBottom.curvesRevision) { _ in evaluateChartContentReady() }
        .onChange(of: subThird.curvesRevision) { _ in evaluateChartContentReady() }
        .onChange(of: asOfModel.appliedIndex) { _ in evaluateChartContentReady() }
        .onChange(of: suppressCrosshair) { on in
            // 「边」开启时清除可能残留的十字光标（含固定光标、联动第二光标），并同步联动/上报
            if on { clearLocalCursors() }
        }
        .onChange(of: pinnedIndex) { newIdx in
            klineDebug("[KlineDebug] 光标变化(pinnedIndex) -> new:\(String(describing: newIdx)) | 变化后副图:[\(subTop.kind):\(subTop.curves.count), \(subBottom.kind):\(subBottom.curves.count), \(subThird.kind):\(subThird.curves.count)] selected:\(String(describing: selectedIndex))")
            notifyHasCursor()
        }
        .onChange(of: linkSync.cursorDate) { date in
            applyLinkCursor(date)
        }
        .onChange(of: config.showBareK) { _ in
            // 顶部栏裸K按钮切换后立即重算（隐藏/恢复主图指标）
            recomputeMainCurves(force: true)
        }
        .onChange(of: config.indicatorConfigRevision) { _ in
            // 指标试算取消回退 / 提交后：把覆盖状态与曲线重新对齐到当前配置对应的缓存条目
            reloadCurvesFromCacheOnConfigRestore()
        }
        .onChange(of: config.mainMirrored) { _ in
            // 全局多/空镜像（顶部导航栏控制）切换：价格范围取负会改变固定光标的价格映射，
            // 切换时清除固定光标避免错位
            pinnedIndex = nil; pinnedY = nil; pinnedPrice = nil
            notifyHasCursor()
        }
        .onChange(of: customStore.indicators) { _ in
            syncCustomAfterStoreChange()
            // 自定义指标被新增/编辑/删除，必须强制重算；
            // 否则后台已覆盖全量（bgCovered）时 refreshCurves 会被 `!force` 提前 return，
            // 导致编辑后的指标不更新
            refreshCurves(force: true)
        }
        .onChange(of: menuIsOpen) { isOpen in
            // 面板关闭返回 K 线页：重算期间被挂起的指标（主图/具体副图）。
            // 被挂起说明用户在面板里改了指标/参数，必须 force 重算；
            // 否则后台已覆盖全量（bgCovered）时 `!force` 会提前 return，导致切换指标无反应
            if !isOpen {
                if editorUI.pendingMainRefresh {
                    editorUI.pendingMainRefresh = false
                    recomputeMainCurves(force: true)
                }
                if !editorUI.pendingSubCharts.isEmpty {
                    let subs = editorUI.pendingSubCharts
                    editorUI.pendingSubCharts.removeAll()
                    for m in subs { recomputeSub(m, force: true) }
                }
            }
        }
    }

    /// 屏幕上是否有任意光标（固定光标或可交互光标），通知详情页用于控制 📌 按钮。
    /// 只在状态真正翻转时回调：光标在窗口内逐根移动时 has 恒为 true，若不判重会每帧触发
    /// 父层（KlineDetailView）状态写入与整页 body 重算，拖动/转圈光标明显掉帧
    func notifyHasCursor() {
        let has = renderCursorIndex != nil || pinnedIndex != nil
        guard drag.lastNotifiedHasCursor != has else { return }
        drag.lastNotifiedHasCursor = has
        onHasCursorChange?(has)
    }

    // MARK: - 首屏图表内容就绪（驱动悬浮按钮在内容加载完后才出现）

    /// 主图内容是否就绪：裸K / 无主图指标公式 → 即就绪；否则要求主图曲线已提交且与当前数据对齐
    private var mainContentReady: Bool {
        if isBareK { return true }
        let expected = mainIndicatorEntries(store: SystemIndicatorStore.shared,
                                            customStore: customStore, config: config,
                                            customFormula: activeCustomIndicator?.formula,
                                            period: period)
        if expected.isEmpty { return true }
        guard !computation.mainCurves.isEmpty else { return false }
        return computation.mainCurves.allSatisfy { $0.values.count == sortedData.count }
    }

    /// 副图内容是否就绪：三个槽位均已提交过归属当前数据的曲线（含合法空曲线）
    private var subsContentReady: Bool {
        subTop.curvesOwner == dataOwnerKey
            && subBottom.curvesOwner == dataOwnerKey
            && subThird.curvesOwner == dataOwnerKey
    }

    /// as-of 合成点是否就绪：训练态/大周期形成中 K 线需要当前触发对应的点值结果已应用
    private var asOfContentReady: Bool {
        guard let t = effectiveAsOfTrigger else { return true }
        return asOfModel.appliedIndex == t.idx && asOfModel.currentKey == asOfKey(for: t)
    }

    private var isChartContentReady: Bool {
        guard !sortedData.isEmpty else { return true }
        return mainContentReady && subsContentReady && asOfContentReady
    }

    /// 内容就绪即上报一次；之后训练日推进/光标移动不再回退显示状态（由详情页锁存）
    func evaluateChartContentReady() {
        guard !contentReadyReported, isChartContentReady else { return }
        contentReadyReported = true
        contentReadyToken += 1   // 取消兜底超时
        onContentReady?(true)
        DebugLogger.shared.log("[Accessory] 图表内容就绪 \(period.rawValue) main=\(computation.mainCurves.count) subs=[\(subTop.curves.count),\(subBottom.curves.count),\(subThird.curves.count)] asOf=\(asOfModel.appliedIndex.map(String.init) ?? "none")")
    }

    /// 异常兜底：引擎不可用等导致指标永远不提交时，10 秒后仍允许按钮出现（正常几百毫秒内即由内容驱动）
    private func scheduleContentReadyFallback() {
        contentReadyToken += 1
        let token = contentReadyToken
        DispatchQueue.main.asyncAfter(deadline: .now() + 10) {
            guard token == contentReadyToken, !contentReadyReported else { return }
            DebugLogger.shared.log("[Accessory] 图表内容就绪等待超时（10s），兜底放行 \(period.rawValue)")
            contentReadyReported = true
            onContentReady?(true)
        }
    }

    /// 消费悬浮按钮（新按钮）转圈命令（仅主格生效，其余格与无命令时零写入）。
    /// 语义为「按转圈步进」：每步 1 根，不使用 startEdgeAutoScroll 那套按时间跑的无限动画器——
    /// 那会让「转一圈推进多少根」取决于用户转得多快，破坏 18°/根（一圈 20 根）的对应关系。
    /// 分支：
    ///   ① 无光标：按方向在对应边缘生成光标（这一根消耗在「生成」上）
    ///   ② 光标在窗口内：平移 candles 根（夹在 startIndex...endIndex）
    ///   ③ 光标已贴该方向边缘：可见窗口同向平移本次推进的根数（endOffset 减/加根数）并把光标锁回新边缘
    ///   ④ 已到数据边界（endOffset 没变）：什么都不做，自然停住、无过冲
    /// ①②③ 都会置「本地光标模式」标记（与既有贴边生成/贴边自动滚动同态）：让 renderCursorIndex
    /// 走本地 selectedIndex、并让光标推进能经 publishLinkCursor 对外发布；抬手时由收尾统一复位
    private func applyAccessoryCursorAdvance(_ cmd: FloatingAccessoryCursorAdvance?) {
        guard isMainTile, let cmd else { return }
        guard cmd.seq != lastAccessoryAdvanceSeq else { return }
        lastAccessoryAdvanceSeq = cmd.seq
        // 方向：正 = 顺时针 = 朝更晚的数据（右），负 = 逆时针 = 朝更早的数据（左）
        let dir = cmd.candles > 0 ? 1 : -1

        guard let cur = selectedIndex else {
            // ① 无光标：按方向在对应边缘生成（这一根就消耗在生成上）
            linkUserDragging = true
            drag.cursorDragging = true
            if crosshairY == nil, accessoryMainCenterY > 0 { crosshairY = accessoryMainCenterY }
            selectedIndex = dir > 0 ? endIndex : startIndex
            return
        }

        // ② 窗口内平移
        let target = clamp(cur + cmd.candles, startIndex, endIndex)
        if target != cur {
            linkUserDragging = true
            drag.cursorDragging = true
            selectedIndex = target
            return
        }

        // ③ 已贴边：窗口按同方向平移「本次推进的根数」并把光标锁回新的边缘。
        // 方向取反与既有贴边分支（手指朝右推时 endOffset 减小、露出更晚的 K 线）完全一致；
        // 平移量与本次命令的根数一致（快速转动时一条命令可能带多根），这样「转一圈 = 窗口走 20 根」
        // 才严格成立；夹在 minPanEndOffset...maxEndOffset（训练态下界即训练日锚定值），到边界后差值自然为 0（④）
        let steps = abs(cmd.candles)
        let maxEndOffset = max(0, sortedData.count - count)
        let newEndOffset = clamp(endOffset + (dir > 0 ? -steps : steps), minPanEndOffset, maxEndOffset)
        guard newEndOffset != endOffset else { return }   // ④ 已到数据边界：什么都不做
        linkUserDragging = true
        drag.cursorDragging = true
        endOffset = newEndOffset
        // 窗口已平移 → endIndex / startIndex 随之变化，把光标重新锁回该方向的新边缘
        selectedIndex = dir > 0 ? endIndex : startIndex
    }

    /// 清掉本视图的所有十字光标（可交互光标 / 固定光标 / 联动第二光标与范围框）并上报。
    /// 三处调用共用：cursorClearToken 外层广播、「边」开启、点击新按钮 B' 的同步清除
    private func clearLocalCursors() {
        selectedIndex = nil; crosshairY = nil
        pinnedIndex = nil; pinnedY = nil; pinnedPrice = nil
        clearSecondCursor()
        notifyHasCursor()
    }

    /// 消费「点击新按钮 B'」，分两种语义：
    /// - **主格已存在普通可交互光标**（`selectedIndex != nil`）：以该光标当前位置为基准向右推进 candles 根，
    ///   不清任何光标、也不把光标重放到最右缘（贴边时改为平移窗口并锁回新边缘）；见 `advanceExistingCursor`。
    /// - **主格没有可交互光标**：**先**（按需）清除屏幕上全部视图的光标，**再**把可见窗口朝**更新**方向平移
    ///   candles 根（屏幕上 K 线整体左移、右缘进来一根更晚的），**最后**把光标放在平移后的**最右侧可见 K 线**上。
    ///
    /// **第 0 步为什么按需清、以及按什么顺序清**：若本视图**已是联动驱动来源**（或联动未开启）且
    /// **光标已在最右侧可见 K 线**上（`selectedIndex == endIndex`），当前状态就已经是本次点击的终态，
    /// 整轮清除纯属多余 —— 它会把横线一并清掉、随后又重置到主图中线，表现为「横线无端跳回中线」的闪烁。
    /// 需要清时，顺序固定为「同步清自己（含共享联动光标字段）→ 广播请其它格清本地光标 → 移窗 → 放光标」，
    /// 广播消费端跳过主格，故主格刚放好的光标不会被任何晚到的投递擦掉。
    ///
    /// **为什么先移窗、后放光标**：终态即「光标停在可见窗口最右侧那一根」，与既有「光标贴边推进」同一惯用法
    /// （`applyAccessoryCursorAdvance` 分支③ 推进窗口后会把光标重新锁回新边缘）；反过来先放再移，
    /// 光标最后会落在右缘左边一根，与需求不符。
    ///
    /// **为什么放光标时要显式 `publishLinkCursor`**：这里把 `cursorDragging` 置 true 后**必须马上复位**
    /// （否则后续轻点会被 onEnded 的 cursorDragging 分支吞掉，光标再也点不掉 —— 既有教训），
    /// 而 `selectedIndex` 的 `.onChange` 要到下一次渲染才触发，那时标记已复位、发布会被守卫挡掉；
    /// 所以在这一个同步块里直接发布一次联动光标，让其余格能自洽地跟随。
    /// 仅主格生效；其余格、无命令时一律零写入
    private func applyAccessoryWindowNudge(_ cmd: FloatingAccessoryWindowNudge?) {
        guard isMainTile, let cmd else { return }
        guard cmd.seq != lastAccessoryNudgeSeq else { return }
        lastAccessoryNudgeSeq = cmd.seq
        // ⓪-0 已有普通可交互光标：本点击改为「以现有光标为基准向右推进」，不走下面的清场+贴右缘逻辑。
        //      否则会把用户当前看着的那个光标清掉再在最右缘重放，表现为「点一下光标就跳到屏幕最右」。
        if let cur = selectedIndex {
            advanceExistingCursor(from: cur, by: cmd.candles)
            return
        }
        // ⓪ 按需清光标：只有「光标已在最右侧可见 K 线上」**且**「本视图已是联动驱动来源、或联动未开启」时才省。
        //    省掉的理由：那正是本次点击的终态，再清一轮纯属多余，而且会把横线一并清掉、随后又重置到
        //    主图中线，表现为「横线无端跳回中线」的闪烁。
        //    清的顺序必须确定：**先同步清自己**（含共享的联动光标字段），**再**广播请其它格清自己的本地光标
        //    （广播消费端会跳过主格，见其订阅处注释），**最后**才移窗、放光标 —— 这样无论广播何时投递，
        //    主格刚放好的光标都不会被擦掉
        let isSourceOrNoLink = !cursorLinkEnabled || linkSync.sourceID == selfIndex
        let alreadySelfConsistent = isSourceOrNoLink && selectedIndex == endIndex
        if !alreadySelfConsistent {
            clearLocalCursors()
            linkSync.cursorDate = nil
            linkSync.sourceRange = nil
            linkSync.sourceID = nil
            FloatingAccessoryCoordinator.shared.clearAllCursors()
        }
        // ① 移窗：方向取反与既有贴边分支一致，朝「更新」看 → endOffset 减小
        // （下界 minPanEndOffset：训练态右缘不得越过训练日）
        let maxEndOffset = max(0, sortedData.count - count)
        let newEndOffset = clamp(endOffset - cmd.candles, minPanEndOffset, maxEndOffset)
        let didShift = newEndOffset != endOffset
        if didShift { endOffset = newEndOffset }
        // ② 放光标：本地光标模式标记 + 显式发布 + 立即复位（理由见上方注释）
        linkUserDragging = true
        drag.cursorDragging = true
        selectedIndex = endIndex
        // 横线贴住这根 K 线的收盘价（无主图几何时退回主图中线）
        snapCrosshairToClose(at: endIndex)
        publishLinkCursor(index: endIndex)
        linkUserDragging = false
        drag.cursorDragging = false
        // 与「平移手势结束」同一口径收尾：一次指标重算 + 恢复预取（单次点击不是高频路径）
        if didShift {
            refreshCurves()
            startPrefetch()
        }
    }

    /// 主图面板区域的上下边界（与 body 内 mainTop/mainBottom 同口径，由缓存的中线与高度派生）
    private var accessoryMainTop: CGFloat { accessoryMainCenterY - accessoryMainHeight / 2 }
    private var accessoryMainBottom: CGFloat { accessoryMainCenterY + accessoryMainHeight / 2 }

    /// 把可交互光标的横线贴到指定索引那根 K 线的收盘价上。
    /// 取值与绘制严格同源（复盘取合成K线、训练态右缘取形成中K线、镜像取负），再用 priceToY 反算 y；
    /// 主图几何尚未同步（高度为 0）时退回主图中线。
    private func snapCrosshairToClose(at index: Int) {
        guard index >= 0, index < sortedData.count else { return }
        guard accessoryMainHeight > 0 else {
            if accessoryMainCenterY > 0 { crosshairY = accessoryMainCenterY }
            return
        }
        let close = mir(cursorDisplayItem(at: index).close)
        crosshairY = priceToY(close, mainTop: accessoryMainTop,
                              mainBottom: accessoryMainBottom, mainHeight: accessoryMainHeight)
    }

    /// 横轴是否已经贴住该索引 K 线的收盘价（容差 0.5pt：同一套 priceToY 计算出的值才视为「已贴紧」）。
    /// 主图几何未同步时无法判定，直接视为「已贴紧」，保持原有推进行为。
    private func isCrosshairAtClose(at index: Int) -> Bool {
        guard accessoryMainHeight > 0, index >= 0, index < sortedData.count else { return true }
        guard let y = crosshairY else { return false }
        let close = mir(cursorDisplayItem(at: index).close)
        let closeY = priceToY(close, mainTop: accessoryMainTop,
                              mainBottom: accessoryMainBottom, mainHeight: accessoryMainHeight)
        return abs(y - closeY) <= 0.5
    }

    /// 点击 B' 但主格已有普通可交互光标：以该光标当前位置为基准推进 candles 根。
    /// **前置条件**：横轴必须已经贴住当前光标的收盘价；未贴住时本次点击只做「贴近收盘价」，不推进光标。
    /// - 光标仍在可见窗口内：只移光标，不动窗口（与转圈分支②同一口径）；
    /// - 光标已贴住推进方向的边缘：改为平移可见窗口并把光标锁回新边缘（与转圈分支③同一口径），
    ///   这样「点一下 = 向右一根」在贴边时也能继续前进；
    /// - 已到数据边界：窗口移不动，光标原地不动（不过冲）。
    /// 所有写入都在「有光标」之后；不清任何光标（与无光标路径的按需清场互斥）。
    private func advanceExistingCursor(from cur: Int, by candles: Int) {
        // 横轴还没贴住收盘价：本次点击只负责「贴近」，不推进（用户口径：先贴紧，下一次点击才平移）
        guard isCrosshairAtClose(at: cur) else {
            snapCrosshairToClose(at: cur)
            return
        }
        let dir = candles > 0 ? 1 : -1
        // 方向语义与转圈一致：正 = 朝更晚的数据（屏幕右）
        let target = clamp(cur + candles, startIndex, endIndex)
        linkUserDragging = true
        drag.cursorDragging = true
        if target != cur {
            selectedIndex = target
            // 横线贴住目标这根 K 线的收盘价
            snapCrosshairToClose(at: target)
            // selectedIndex 的 onChange 要到下一帧才触发，那时标记已复位会被守卫挡掉 → 这里同步发布一次
            publishLinkCursor(index: target)
            linkUserDragging = false
            drag.cursorDragging = false
            return
        }
        // 贴边：光标已在推进方向边缘，改为平移窗口 N 根并锁回新边缘
        let steps = abs(candles)
        let maxEndOffset = max(0, sortedData.count - count)
        let newEndOffset = clamp(endOffset + (dir > 0 ? -steps : steps), minPanEndOffset, maxEndOffset)
        guard newEndOffset != endOffset else {
            // 数据边界：光标已到首/尾，保持原位（横线仍贴回该根收盘价）
            snapCrosshairToClose(at: cur)
            linkUserDragging = false
            drag.cursorDragging = false
            return
        }
        endOffset = newEndOffset
        let edge = dir > 0 ? endIndex : startIndex
        selectedIndex = edge
        snapCrosshairToClose(at: edge)
        publishLinkCursor(index: edge)
        linkUserDragging = false
        drag.cursorDragging = false
        refreshCurves()
        startPrefetch()
    }

    /// 转圈结束（`isRotating` true → false）收尾，口径对齐既有贴边自动滚动的 onFinish：
    /// 复位「本地光标模式」标记、对齐亚像素偏移、做一次指标重算并恢复预取。
    /// 幂等：只有 true → false 的边沿才动作 —— 订阅时的初始 false、转圈中的 true、
    /// 以及重复的 false 都不写任何状态，保证空转期零副作用
    private func finishAccessoryRotation(_ rotating: Bool) {
        guard isMainTile else { return }
        guard accessoryWasRotating != rotating else { return }
        accessoryWasRotating = rotating
        guard !rotating else { return }   // 起转：无需收尾
        // 转圈期间命令路径把 cursorDragging / linkUserDragging 置为 true，必须复位，
        // 否则后续第一次轻点会被「cursorDragging 分支」吞掉（既有贴边自动滚动同一处教训）
        drag.cursorDragging = false
        linkUserDragging = false
        panOffset = 0
        refreshCurves()
        startPrefetch()
    }

    func refreshCurves(force: Bool = false) {
        klineDebug("[KlineDebug] refreshCurves force=\(force) bgEnd=\(computation.bgCoverageEnd) endIdx=\(endIndex) cursor=\(selectedIndex == nil ? "无" : "有")")
        recomputeMainCurves(force: force)
        recomputeSub(subTop, force: force)
        recomputeSub(subBottom, force: force)
        recomputeSub(subThird, force: force)
    }


    func model(for slot: SubSlot) -> SubChartModel {
        switch slot {
        case .top: return subTop
        case .bottom: return subBottom
        case .third: return subThird
        }
    }

    func activateCustom(_ ind: CustomIndicator?) {
        config.setActiveCustom(ind?.id, for: self.period)
        recomputeMainCurves(force: true)
    }

    func activateSubCustom(_ m: SubChartModel, _ ind: CustomIndicator?) {
        m.activeCustomID = ind?.id
        recordCurrentSubKinds()
        recomputeSub(m, force: true)
    }

    /// 把本图表三副图选择记入周期记忆：取本视图实际持有的模型
    /// （单图为共享模型，联动多图为各格隔离模型），保证联动模式下同样按周期持久化
    func recordCurrentSubKinds() {
        ChartConfigStore.shared.recordSubKinds(for: self.period,
                                               top: subTop, bottom: subBottom, third: subThird)
    }

    private func syncCustomAfterStoreChange() {
        if let cur = config.activeCustomIndicatorID(for: self.period),
           !customStore.indicators.contains(where: { $0.id == cur }) {
            config.setActiveCustom(nil, for: self.period)
        }
        for m in [subTop, subBottom, subThird] {
            if m.activeCustomID != nil,
               !customStore.indicators.contains(where: { $0.id == m.activeCustomID }) {
                m.activeCustomID = nil
            }
        }
    }

    /// 把本视图副图模型的选择同步为 ChartConfigStore 当前快照（草稿回退/提交后调用）
    func syncSubSelectionsFromStore() {
        let sels = ChartConfigStore.shared.subSelections(for: period)
        let models = [subTop, subBottom, subThird]
        for (i, m) in models.enumerated() where i < sels.count {
            let s = sels[i]
            if m.kind != s.kind { m.kind = s.kind }
            if m.activeCustomID != s.customID { m.activeCustomID = s.customID }
        }
    }

    /// 配置快照切换（草稿回退/提交）后：先把覆盖状态对齐到当前配置的缓存条目，
    /// 再同步副图选择并强制刷新，避免草稿期间 bgCoverageEnd 归零导致旧缓存无法恢复。
    func reloadCurvesFromCacheOnConfigRestore() {
        computation.prefetchToken = nil
        if !isTrainingMode, let metaId {
            let entry = ChartCacheStore.shared.entry(for: metaId, period: period)
            let fp = KlineChartView.currentConfigFingerprint(period: period)
            if entry.configFingerprint == fp,
               entry.mainCurves.allSatisfy({ $0.values.count == sortedData.count }) {
                computation.mainCurves = entry.mainCurves
                computation.mainCache = entry.mainCache
                computation.indicatorCoverageStart = entry.coverageStart
                computation.indicatorCoverageEnd = entry.coverageEnd
                computation.bgCoverageEnd = entry.bgCoverageEnd
                computation.prefetchDoneFingerprint = nil
            }
        }
        syncSubSelectionsFromStore()
        syncCustomAfterStoreChange()
        refreshCurves(force: true)
        if metaId != nil && !isLinkedTile { startPrefetch() }
    }

    // MARK: - 主图


    private func kv(_ title: String, _ value: Double, _ color: Color) -> some View {
        HStack(spacing: 2) {
            Text(title).font(.system(size: 9)).foregroundColor(AppColors.textTertiary)
            Text(String(format: "%.2f", value)).font(.system(size: 9)).foregroundColor(color)
        }
    }

    private func yPosition(for price: Double, in height: CGFloat) -> CGFloat {
        yPos(price, min: priceRange.lowerBound, max: priceRange.upperBound, height: height)
    }
    private func yPos(_ value: Double, min minValue: Double, max maxValue: Double, height: CGFloat) -> CGFloat {
        let range = maxValue - minValue
        guard range > 0 else { return height }
        return height * CGFloat(1 - (value - minValue) / range)
    }

    // MARK: - 周期签名校验（诊断用）

    /// 依据数据尾部 K 线日期间距推断实际周期签名；与声明周期不一致时记录日志
    /// （static 版本，供外部在"数据刚加载完成"这一刻调用——联动态 tile 的 loadData、
    /// 单图模式 onAppear 都能使用。static 版本的好处：调用者有完整上下文，
    /// 不必依赖调用时 KlineChartView 的 self.series / self.period 是否和当时的
    /// 数据同步，避免假阳性。）
    static func verifyPeriodSignature(series: ChartSeries, declared: KlinePeriod, metaId: Int?) {
        let all = series.sorted
        guard all.count >= 3 else { return }
        // ⚠️ 必须 Array(...) 转成新数组：all.suffix(6) 返回的是 ArraySlice，
        // 保留了原数组的原始索引（如 994...999），直接用 tail[0]/tail[1] 会因
        // SliceBuffer 越界触发 Fatal error: Index out of bounds。
        let tail = Array(all.suffix(6))
        var gaps: [Int] = []
        for i in 1..<tail.count {
            let prev = tail[i - 1].date
            let curr = tail[i].date
            let days = dateDiffDays(yymmdd1: prev, yymmdd2: curr)
            if days > 0 { gaps.append(days) }
        }
        guard !gaps.isEmpty else { return }
        let avgGap = Double(gaps.reduce(0, +)) / Double(gaps.count)
        // 最小周期为周线：尾间距不足 4 天不参与周期推断（避免误报）
        let inferred: KlinePeriod?
        switch avgGap {
        case 0..<4:     inferred = nil
        case 4..<14:    inferred = .weekly
        case 14..<60:   inferred = .monthly
        case 60..<150:  inferred = .quarterly
        default:        inferred = .yearly
        }
        if let inferred = inferred, inferred != declared {
            let mid = metaId.map(String.init) ?? "nil"
            DebugLogger.shared.log("⚠️ [周期签名不匹配] 标的:\(mid) 声明周期:\(declared.rawValue) 推断周期:\(inferred.rawValue) 尾间距(天)=\(gaps) 均值≈\(String(format:"%.1f",avgGap)) K数=\(all.count)")
        }
    }

    /// 实例方法（单图 onAppear 入口）：self.series 和 self.period 是本视图真正渲染时
    /// 的构造参数，在单图模式下它们在 init 时就已经「对齐」——单图是一次性加载所有
    /// 周期并从 (metaID,period) cache 直接取当前，没有联动态那种 view.period 先变、
    /// series 异步后才更新的时间差。所以这里直接调用 static 版本即可。
    private func verifyPeriodSignature() {
        Self.verifyPeriodSignature(series: series, declared: period, metaId: metaId)
    }

    /// 两个 YYYYMMDD 整数日期之间的天数差（d2 - d1）。用于周期签名推断。
    private static func dateDiffDays(yymmdd1 d1: Int, yymmdd2 d2: Int) -> Int {
        func toComps(_ d: Int) -> DateComponents {
            DateComponents(year: d / 10000, month: (d / 100) % 100, day: d % 100)
        }
        // Calendar(identifier:) 为非 failable init，无需解包回退
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0) ?? .current
        guard let a = cal.date(from: toComps(d1)),
              let b = cal.date(from: toComps(d2)) else { return 0 }
        return cal.dateComponents([.day], from: a, to: b).day ?? 0
    }
}

// MARK: - 主图 Canvas

struct MainChartCanvas: View, Equatable {
    let slice: [KlineItem]
    let chartStyle: ChartStyle
    let candleSpacing: CGFloat
    let height: CGFloat
    let priceMin: Double
    let priceMax: Double
    let curves: [CanvasCurve]
    let upColor, downColor, gridColor: Color
    let showGap: Bool
    let showLatestPriceLine: Bool
    /// 缺口回补后是否整体隐藏（关闭时仅截止到回补位置、保留形成到截止区域）
    let gapDisappearAfterFill: Bool
    /// 预计算的跳空缺口（全数据集一次计算，绘制时按可见区间过滤）
    let gaps: [GapInfo]
    /// 可见区间的绝对起点索引（用于把缺口绝对索引换算为画布坐标）
    let sliceStart: Int
    /// 整个数据集的最后一根K线（最新价线固定在最新收盘价位置，与屏幕滚动位置无关）
    let latest: KlineItem?
    /// 联动复盘：光标所在大周期K线的单点合成替换（本地索引 + 已镜像处理的合成K线）
    var syntheticBar: SyntheticBar? = nil
    /// 联动复盘：未来淡化起始本地索引（含）；nil = 不淡化
    var dimFromIndex: Int? = nil
    var dimAlpha: Double = 1.0 / 3.0
    /// 训练态主图买卖信号标记（key = YYYYMMDD）：按可见切片日期查找后绘制。
    /// 实心圆 = 手动下单，空心圆 = 条件单触发；买入 / 做 T 画在 K 线下方，卖出画在上方。
    var signalMarks: [Int: TrainSignalMark] = [:]
    /// 训练起始日（YYYYMMDD）：命中可见切片时画一条虚线竖轴 + 顶部日期标签，标出训练区间左端
    var trainingStartDate: Int? = nil
    /// 行情页所选账户的买卖点信号（key = 成交日 YYYYMMDD）：买 B 红、卖 S 绿，画在 K 线上下方
    var tradeSignals: [Int: SimTradeSignal] = [:]

    var body: some View {
        Canvas { ctx, size in
            let w = size.width
            let h = size.height
            for ratio: CGFloat in [0, 0.25, 0.5, 0.75, 1] {
                let y = h * ratio
                var p = Path(); p.move(to: CGPoint(x: 0, y: y)); p.addLine(to: CGPoint(x: w, y: y))
                ctx.stroke(p, with: .color(gridColor), lineWidth: 0.5)
            }

            // 可见 K 数很大时，绘制开销只与屏幕列宽成正比，与总/可见 K 数无关
            let cols = max(Int(w / 2.0), 1)
            let lineStep = max(1, (slice.count + cols - 1) / cols)
            let candleWidth = max(1.5, candleSpacing * 0.7)

            if showGap {
                drawGaps(ctx, h: h)
            }

            switch chartStyle {
            case .bare, .solid:
                drawCandles(ctx, h: h, candleWidth: candleWidth, hollow: chartStyle == .bare, cols: cols)
            case .close:
                // 收盘线：复盘态先把合成点收盘价替换进序列，再按"历史原色 / 未来淡化"分段绘制
                var closeValues = slice.map(\.close)
                if let sb = syntheticBar, sb.index >= 0, sb.index < closeValues.count {
                    closeValues[sb.index] = sb.item.close
                }
                strokeLine(ctx, values: closeValues, color: Color(red: 0.2, green: 0.4, blue: 0.9),
                           h: h, style: .solid, lineWidth: 1, step: lineStep,
                           dimFrom: dimFromIndex, dimAlpha: dimAlpha)
            case .ohlc:
                drawOHLC(ctx, h: h, candleWidth: candleWidth, step: lineStep)
            }

            for curve in curves { drawCurve(ctx, curve: curve, h: h, step: lineStep) }

            if showLatestPriceLine, let latest {
                let y = yPos(latest.close, h: h)
                var p = Path(); p.move(to: CGPoint(x: 0, y: y)); p.addLine(to: CGPoint(x: w, y: y))
                // 复盘态：最新价线属于"未来"，同步淡化（光标在最后一根时 dimFromIndex=nil，不淡化）
                let baseColor = latest.isUp ? upColor.opacity(0.6) : downColor.opacity(0.6)
                let lineColor = dimFromIndex == nil ? baseColor : baseColor.opacity(dimAlpha)
                ctx.stroke(p, with: .color(lineColor),
                           style: StrokeStyle(lineWidth: 0.5, dash: [12, 6]))
            }

            // 账户买卖点（B 买红 / S 卖绿）：画在 K 线上下方
            drawTradeSignals(ctx, w: w, h: h)

            // 训练态买卖信号（B/S/T）画在最上层，避免被 K 线 / 指标曲线遮挡
            drawSignalMarks(ctx, w: w, h: h)

            // 训练起始日竖轴：画在信号标记之上（虚线 + 顶部日期标签），始终可见
            drawTrainingStartLine(ctx, w: w, h: h)
        }
    }

    /// 训练起始日固定竖轴：在起始日那根 K 线上画一条灰色虚线（贯穿主图全高）+ 顶部「起始 YYYYMMDD」标签，
    /// 让训练者一眼看出本次训练从哪一天开始（区间右端即图表右缘的训练当前日）。
    /// 起始日不在可见窗口内时整条不画。
    private func drawTrainingStartLine(_ ctx: GraphicsContext, w: CGFloat, h: CGFloat) {
        guard let start = trainingStartDate,
              let index = slice.firstIndex(where: { $0.date == start }) else { return }
        let x = (CGFloat(index) + 0.5) * candleSpacing
        guard x >= 0, x <= w else { return }
        var line = Path()
        line.move(to: CGPoint(x: x, y: 0))
        line.addLine(to: CGPoint(x: x, y: h))
        ctx.stroke(line, with: .color(Self.trainingStartColor),
                   style: StrokeStyle(lineWidth: 1, dash: [4, 3]))

        // 顶部标签：只标「起始」，不写日期（日期位置直接由竖轴落在 K 线上、看横轴即知）
        let resolved = ctx.resolve(Text("起始")
            .font(.system(size: 9, weight: .bold))
            .foregroundColor(.white))
        let textSize = resolved.measure(in: CGSize(width: w, height: h))
        let labelW = textSize.width + 8
        let labelH = textSize.height + 2
        let centerX = min(max(x, labelW / 2), max(labelW / 2, w - labelW / 2))
        let rect = CGRect(x: centerX - labelW / 2, y: 1, width: labelW, height: labelH)
        ctx.fill(Path(roundedRect: rect, cornerRadius: 3), with: .color(Self.trainingStartColor))
        ctx.draw(resolved, at: CGPoint(x: centerX, y: rect.midY), anchor: .center)
    }

    /// 训练起始竖轴色：中性灰，与光标蓝线 / 买卖信号蓝橙 / K 线红绿都不冲突，深浅色主题下都可读
    static let trainingStartColor = AppColors.textTertiary

    /// 训练态主图买卖信号：按可见切片的日期查标记，在对应 K 线上下方画圆点 + 字母。
    /// 实心圆 = 手动下单，空心圆 = 条件单触发（颜色区分）；买入 / 做 T 在下方，卖出在上方。
    private func drawSignalMarks(_ ctx: GraphicsContext, w: CGFloat, h: CGFloat) {
        guard !signalMarks.isEmpty else { return }
        let radius: CGFloat = 6.5
        for (index, bar) in slice.enumerated() {
            guard let mark = signalMarks[bar.date] else { continue }
            let x = (CGFloat(index) + 0.5) * candleSpacing
            guard x >= -radius, x <= w + radius else { continue }
            let edgeY = mark.isBelow ? yPos(bar.low, h: h) : yPos(bar.high, h: h)
            let center = CGPoint(x: x, y: mark.isBelow ? edgeY + radius + 2 : edgeY - radius - 2)
            let circle = Path(ellipseIn: CGRect(x: center.x - radius, y: center.y - radius,
                                                width: radius * 2, height: radius * 2))
            let color: Color = mark.isConditional ? Self.signalCondColor : Self.signalManualColor
            if mark.isConditional {
                ctx.stroke(circle, with: .color(color), lineWidth: 1.4)
            } else {
                ctx.fill(circle, with: .color(color))
            }
            let text = Text(mark.text)
                .font(.system(size: 9, weight: .heavy))
                .foregroundColor(mark.isConditional ? color : Color.white)
            ctx.draw(ctx.resolve(text), at: center, anchor: .center)
        }
    }

    /// 手动下单信号色（蓝）/ 条件单触发信号色（橙）：均避开 K 线红绿，深浅色主题下都可读
    static let signalManualColor = Color(red: 0.20, green: 0.45, blue: 0.90)
    static let signalCondColor = Color(red: 0.95, green: 0.55, blue: 0.10)

    /// 行情页账户买卖点：买 B 画在 K 线下方（红），卖 S 画在 K 线上方（绿）
    private func drawTradeSignals(_ ctx: GraphicsContext, w: CGFloat, h: CGFloat) {
        guard !tradeSignals.isEmpty else { return }
        let radius: CGFloat = 6.5
        let minCenterY = radius
        let maxCenterY = max(h - radius, radius)
        for (index, bar) in slice.enumerated() {
            guard let signal = tradeSignals[bar.date] else { continue }
            let x = (CGFloat(index) + 0.5) * candleSpacing
            guard x >= -radius, x <= w + radius else { continue }
            if signal.hasBuy {
                let edgeY = yPos(bar.low, h: h)
                let centerY = min(max(edgeY + radius + 2, minCenterY), maxCenterY)
                drawTradeBadge(ctx, text: "B", color: AppColors.marketUp,
                               center: CGPoint(x: x, y: centerY), radius: radius)
            }
            if signal.hasSell {
                let edgeY = yPos(bar.high, h: h)
                let centerY = min(max(edgeY - radius - 2, minCenterY), maxCenterY)
                drawTradeBadge(ctx, text: "S", color: AppColors.marketDown,
                               center: CGPoint(x: x, y: centerY), radius: radius)
            }
        }
    }

    private func drawTradeBadge(_ ctx: GraphicsContext, text: String, color: Color,
                                center: CGPoint, radius: CGFloat) {
        let circle = Path(ellipseIn: CGRect(x: center.x - radius, y: center.y - radius,
                                            width: radius * 2, height: radius * 2))
        ctx.fill(circle, with: .color(color))
        let resolved = ctx.resolve(Text(text)
            .font(.system(size: 9, weight: .heavy))
            .foregroundColor(.white))
        ctx.draw(resolved, at: center, anchor: .center)
    }

    /// 跳空缺口：使用预计算的缺口列表，仅绘制位于当前可见区间内的缺口。
    /// - 关闭"缺口回补后消失"（默认）：已回补的缺口延长到回补K线位置即截止，保留形成到截止区域
    /// - 开启：已回补的缺口整体隐藏；未回补的缺口从形成位置延长到可见末尾
    /// 每次重绘只遍历缺口列表（数量很少），不对可见K线全量扫描，拖拽/缩放不卡顿。
    private func drawGaps(_ ctx: GraphicsContext, h: CGFloat) {
        guard !gaps.isEmpty else { return }
        let lastVisibleIdx = sliceStart + slice.count - 1
        for gap in gaps {
            // 缺口形成位置必须在可见区间内
            guard gap.startIdx >= sliceStart && gap.startIdx <= lastVisibleIdx else { continue }
            let endIdx: Int
            if gapDisappearAfterFill {
                // 开启：已回补（截止）的缺口整体隐藏
                if gap.filledIdx != nil { continue }
                endIdx = lastVisibleIdx
            } else {
                // 关闭（默认）：已回补的缺口延长到回补位置截止；未回补延长到可见末尾
                endIdx = gap.filledIdx.map { min($0, lastVisibleIdx) } ?? lastVisibleIdx
            }
            guard endIdx >= gap.startIdx else { continue }
            let xStart = CGFloat(gap.startIdx - sliceStart) * candleSpacing
            let width = CGFloat(endIdx - gap.startIdx + 1) * candleSpacing
            let y0 = yPos(gap.top, h: h)
            let y1 = yPos(gap.bottom, h: h)
            let rect = CGRect(x: xStart, y: min(y0, y1), width: max(0.5, width), height: max(0.5, abs(y1 - y0)))
            // 联动复盘：缺口整体位于未来淡化区时同步降透明度；跨边界的缺口保持原色
            let gapDim: Double = (dimFromIndex.map { (gap.startIdx - sliceStart) >= $0 } ?? false) ? dimAlpha : 1.0
            let color = (gap.isUp ? upColor.opacity(0.18) : downColor.opacity(0.18)).opacity(gapDim)
            ctx.fill(Path(rect), with: .color(color))
            ctx.stroke(Path(rect), with: .color(color.opacity(0.8 * gapDim)), lineWidth: 0.5)
        }
    }

    /// 按屏幕列数对 K 线聚合绘制：列足够宽时分笔绘制，否则按块合并保留开收高低极值。
    private func drawCandles(_ ctx: GraphicsContext, h: CGFloat, candleWidth: CGFloat, hollow: Bool, cols: Int) {
        let n = slice.count
        guard n > 0 else { return }
        let blockLen = max(1, (n + cols - 1) / cols)
        if blockLen == 1 {
            for li in 0..<n {
                // 联动复盘：合成索引单点替换；未来淡化区整体降透明度
                let item = effectiveItem(li)
                let x = (CGFloat(li) + 0.5) * candleSpacing
                drawOneCandle(ctx, open: item.open, close: item.close, low: item.low, high: item.high,
                              x: x, candleWidth: candleWidth, h: h, hollow: hollow,
                              color: dimmed(item.isUp ? upColor : downColor, li))
            }
            return
        }
        var lo = 0
        while lo < n {
            let hi = min(n, lo + blockLen)
            var low = Double.greatestFiniteMagnitude
            var high = -Double.greatestFiniteMagnitude
            for k in lo..<hi {
                // 合成点在超聚合块内时也参与包络（极窄窗口场景）
                let it = effectiveItem(k)
                if it.low < low { low = it.low }
                if it.high > high { high = it.high }
            }
            let open = effectiveItem(lo).open
            let close = effectiveItem(hi - 1).close
            let span = hi - lo
            let x = (CGFloat(lo) + CGFloat(span) * 0.5) * candleSpacing
            let baseColor = effectiveItem(hi - 1).isUp ? upColor : downColor
            // 整块都在未来区才淡化（跨合成/淡化边界的块保持原色，避免半块变色）
            let color = (dimFromIndex.map { lo >= $0 } ?? false) ? baseColor.opacity(dimAlpha) : baseColor
            drawOneCandle(ctx, open: open, close: close, low: low, high: high,
                          x: x, candleWidth: max(1.5, candleWidth), h: h, hollow: hollow, color: color)
            lo = hi
        }
    }

    private func drawOneCandle(_ ctx: GraphicsContext, open: Double, close: Double, low: Double, high: Double,
                               x: CGFloat, candleWidth: CGFloat, h: CGFloat, hollow: Bool, color: Color) {
        let yH = yPos(high, h: h)
        let yL = yPos(low, h: h)
        let bodyTop = yPos(max(open, close), h: h)
        let bodyBottom = yPos(min(open, close), h: h)
        let rect = CGRect(x: x - candleWidth / 2, y: bodyTop, width: candleWidth, height: max(1, bodyBottom - bodyTop))
        let isHollow = hollow && close >= open
        // 影线分上下两段、跳过实体矩形内部（先画影线再画实体，实体填充会盖住重叠部分）：
        // 淡化区颜色是半透明的（opacity(dimAlpha)），若整条影线先画、再被同色半透明实体覆盖，
        // 重叠处 alpha 叠加为 1-(1-a)²，明显高于实体本身（a=1/3 时 0.33→0.56），
        // 视觉上就是实心蜡烛矩形正中多出一条更深的竖线；不淡化（不透明）时本就看不出来。
        // 空心蜡烛内部用画布底色填充、影线本就不可见，仍按整条绘制
        var wick = Path()
        if isHollow {
            wick.move(to: CGPoint(x: x, y: yH)); wick.addLine(to: CGPoint(x: x, y: yL))
        } else {
            wick.move(to: CGPoint(x: x, y: yH)); wick.addLine(to: CGPoint(x: x, y: bodyTop))
            wick.move(to: CGPoint(x: x, y: bodyBottom)); wick.addLine(to: CGPoint(x: x, y: yL))
        }
        ctx.stroke(wick, with: .color(color), lineWidth: 1)
        if isHollow {
            // 悬空蜡烛：内部填充画布底色（夜间自适应），只留描边
            ctx.fill(Path(rect), with: .color(AppColors.pageBackground))
            ctx.stroke(Path(rect), with: .color(color), lineWidth: 1)
        } else {
            ctx.fill(Path(rect), with: .color(color))
        }
    }

    /// 美国线：K 数过多时按步长采样，保留首尾点。
    private func drawOHLC(_ ctx: GraphicsContext, h: CGFloat, candleWidth: CGFloat, step: Int) {
        for li in decimatedIndices(count: slice.count, step: step) {
            // 联动复盘：合成索引单点替换、未来淡化
            let item = effectiveItem(li)
            let x = (CGFloat(li) + 0.5) * candleSpacing
            let color = dimmed(item.isUp ? upColor : downColor, li)
            let yH = yPos(item.high, h: h)
            let yL = yPos(item.low, h: h)
            var bar = Path(); bar.move(to: CGPoint(x: x, y: yH)); bar.addLine(to: CGPoint(x: x, y: yL))
            ctx.stroke(bar, with: .color(color), lineWidth: max(1, candleWidth * 0.12))
            let oy = yPos(item.open, h: h)
            var op = Path(); op.move(to: CGPoint(x: x - candleSpacing * 0.18, y: oy)); op.addLine(to: CGPoint(x: x, y: oy))
            ctx.stroke(op, with: .color(color), lineWidth: 1)
            let cy = yPos(item.close, h: h)
            var cl = Path(); cl.move(to: CGPoint(x: x, y: cy)); cl.addLine(to: CGPoint(x: x + candleSpacing * 0.18, y: cy))
            ctx.stroke(cl, with: .color(color), lineWidth: 1)
        }
    }

    private func drawCurve(_ ctx: GraphicsContext, curve: CanvasCurve, h: CGFloat, step: Int) {
        // STICKLINE：双端值行 → 逐 bar 竖线（缠论中枢封口），不走折线路径
        if let low = curve.values2 {
            drawStickRange(ctx, curve: curve, low: low, h: h, step: step)
            return
        }
        // 缠论中枢轨道（区间内常值横线）：K 线优先的 y 轴下，越界轨道钳到画布边缘并以虚线/降透明度
        // 提示"真实值在屏幕外"，既不压扁 K 线，也不会整条轨道消失
        if KlineChartView.isChanRail(curve.chanKind) {
            drawRailRuns(ctx, curve: curve, h: h, dimFrom: dimFromIndex, dimAlpha: dimAlpha)
            return
        }
        // 缠论笔/段折线：**不做抽样**，窗口内每一段有值区间逐点绘制。
        // 笔/段是全历史一条超长游程，游程起点通常在窗口之外；任何"按 step 抽样 + 依赖游程起点"
        // 的写法都可能把窗口内这一段整条跳过。这里直接按窗口切片逐点描边，
        // 保证「窗口内存在有效值 ⇒ 该段必然画出」，且外形与分段直线完全一致。
        if curve.chanKind != nil {
            drawPolyRuns(ctx, curve: curve, h: h, dimFrom: dimFromIndex, dimAlpha: dimAlpha)
            return
        }
        let extra = curve.keyIndices
        switch curve.style {
        case .dotline:
            strokeLine(ctx, values: curve.values, color: curve.color, h: h, style: .dotline, lineWidth: curve.lineWidth, step: step,
                       dimFrom: dimFromIndex, dimAlpha: dimAlpha, extra: extra, breakOnNaN: curve.breakOnNaN)
        case .pointdot:
            let colors = curve.markerColors
            for idx in decimatedIndices(count: curve.values.count, step: step, extra: extra) {
                let v = curve.values[idx]
                guard !v.isNaN else { continue }
                let x = (CGFloat(idx) + 0.5) * candleSpacing
                let y = yPos(v, h: h)
                let c = dimmed(colors?[idx] ?? curve.color, idx)
                var dot = Path()
                dot.addEllipse(in: CGRect(x: x - 1.5, y: y - 1.5, width: 3, height: 3))
                ctx.fill(dot, with: .color(c))
            }
        case .stick:
            let barWidth = max(0.6, candleSpacing * 0.55)
            let yBase = yPos(0, h: h)
            for i in decimatedIndices(count: curve.values.count, step: step, extra: extra) {
                let v = curve.values[i]
                guard !v.isNaN else { continue }
                let x = (CGFloat(i) + 0.5) * candleSpacing
                let yv = yPos(v, h: h)
                let rect = CGRect(x: x - barWidth / 2, y: min(yBase, yv), width: barWidth, height: max(0.5, abs(yBase - yv)))
                ctx.fill(Path(rect), with: .color(dimmed(curve.color, i)))
            }
        case .solid:
            strokeLine(ctx, values: curve.values, color: curve.color, h: h, style: .solid, lineWidth: curve.lineWidth, step: step,
                       dimFrom: dimFromIndex, dimAlpha: dimAlpha, extra: extra, breakOnNaN: curve.breakOnNaN)
        case .nodraw:
            break
        }
    }

    /// 缠论中枢轨道绘制：区间内常值 → 逐段等宽横线。
    /// y 轴采用 K 线优先（不并入轨道范围），故轨道值可能落在 [priceMin, priceMax] 之外：
    /// 越界段**钳到画布上/下边缘**并改用虚线 + 降透明度，明确表示"真实值在屏幕外"，
    /// 既不会把 K 线压扁，也不会让整条轨道被裁掉看不见。
    private func drawRailRuns(_ ctx: GraphicsContext, curve: CanvasCurve, h: CGFloat,
                              dimFrom: Int?, dimAlpha: Double) {
        let values = curve.values
        let boundary = dimFrom ?? values.count
        var runs = 0, clamped = 0
        var yMin = CGFloat.greatestFiniteMagnitude, yMax = -CGFloat.greatestFiniteMagnitude
        var i = 0
        while i < values.count {
            if values[i].isNaN { i += 1; continue }
            var j = i
            while j + 1 < values.count, !values[j + 1].isNaN { j += 1 }
            let v = values[i]   // 轨道在区间内恒为常值
            let above = v > priceMax
            let below = v < priceMin
            let outOfBand = above || below
            let y = outOfBand ? (above ? 0 : h) : yPos(v, h: h)
            runs += 1
            if outOfBand { clamped += 1 }
            yMin = min(yMin, y); yMax = max(yMax, y)
            // 与折线同口径：段首/段尾各向外扩半根 K 线（单 bar 段即一根等宽横线）
            func stroke(_ a: Int, _ b: Int, dim: Bool) {
                guard a <= b else { return }
                var x0 = (CGFloat(a) + 0.5) * candleSpacing
                var x1 = (CGFloat(b) + 0.5) * candleSpacing
                if a == i { x0 -= candleSpacing * 0.5 }
                if b == j { x1 += candleSpacing * 0.5 }
                var p = Path()
                p.move(to: CGPoint(x: x0, y: y))
                p.addLine(to: CGPoint(x: x1, y: y))
                var color = dim ? curve.color.opacity(dimAlpha) : curve.color
                var style = StrokeStyle(lineWidth: curve.lineWidth)
                if outOfBand {
                    color = color.opacity(0.55)
                    style = StrokeStyle(lineWidth: curve.lineWidth, dash: [4, 3])
                }
                ctx.stroke(p, with: .color(color), style: style)
            }
            // 联动复盘：历史段原色、未来段淡化
            if i < boundary { stroke(i, min(j, boundary - 1), dim: false) }
            if j >= boundary { stroke(max(i, boundary), j, dim: true) }
            i = j + 1
        }
        recordStrokeProbe(kind: curve.chanKind ?? "RAIL", extra: [
            "path": "rail", "runs": runs, "points": runs * 2, "style": curve.style.rawValue,
            "clampedRuns": clamped, "yMin": Double(yMin), "yMax": Double(yMax),
            "rgba": Self.rgba(curve.color), "lineWidth": curve.lineWidth,
        ])
    }

    /// 缠论笔/段折线绘制（**不做抽样**）：窗口切片里的每一段有值区间逐点描边。
    /// 笔/段是一条贯穿历史的超长游程，游程起点几乎总在窗口左侧之外；这里只按窗口内
    /// 的数组下标画，绝不因为"游程起点不在窗口内"而跳过，只要窗口内有值就必然画出那一段。
    private func drawPolyRuns(_ ctx: GraphicsContext, curve: CanvasCurve, h: CGFloat,
                              dimFrom: Int?, dimAlpha: Double) {
        let values = curve.values
        let boundary = dimFrom ?? values.count
        let s: StrokeStyle = curve.style == .dotline
            ? StrokeStyle(lineWidth: curve.lineWidth, dash: [3, 3])
            : StrokeStyle(lineWidth: curve.lineWidth)
        var hist = Path()
        var fut = Path()
        var runs = 0, points = 0
        var yMin = CGFloat.greatestFiniteMagnitude, yMax = -CGFloat.greatestFiniteMagnitude
        var xFirst = CGFloat.nan, yFirst = CGFloat.nan, xLast = CGFloat.nan, yLast = CGFloat.nan
        var i = 0
        while i < values.count {
            if values[i].isNaN { i += 1; continue }
            var j = i
            while j + 1 < values.count, !values[j + 1].isNaN { j += 1 }
            runs += 1
            var histInRun = false, futInRun = false
            for k in i...j {
                let x = (CGFloat(k) + 0.5) * candleSpacing
                let y = yPos(values[k], h: h)
                points += 1
                yMin = min(yMin, y); yMax = max(yMax, y)
                if xFirst.isNaN { xFirst = x; yFirst = y }
                xLast = x; yLast = y
                if k < boundary {
                    if histInRun { hist.addLine(to: CGPoint(x: x, y: y)) }
                    else { hist.move(to: CGPoint(x: x, y: y)); histInRun = true }
                } else {
                    if futInRun { fut.addLine(to: CGPoint(x: x, y: y)) }
                    else { fut.move(to: CGPoint(x: x, y: y)); futInRun = true }
                }
            }
            i = j + 1
        }
        if points > 1 { ctx.stroke(hist, with: .color(curve.color), style: s) }
        if points > 1 { ctx.stroke(fut, with: .color(curve.color.opacity(dimAlpha)), style: s) }
        recordStrokeProbe(kind: curve.chanKind ?? "POLY", extra: [
            "path": "poly", "runs": runs, "points": points,
            "style": curve.style.rawValue, "valuesCount": values.count,
            "firstX": Double(xFirst), "firstY": Double(yFirst),
            "lastX": Double(xLast), "lastY": Double(yLast),
            "yMin": yMin.isFinite ? Double(yMin) : -1, "yMax": yMax.isFinite ? Double(yMax) : -1,
            "rgba": Self.rgba(curve.color), "lineWidth": curve.lineWidth,
            "canvasW": Double(canvasWidthForProbe),
        ])
    }

    /// 画布宽度（探针用）：坐标轴上的 x 超出它就意味着绘制在画布外
    private var canvasWidthForProbe: CGFloat { CGFloat(slice.count) * candleSpacing }

    /// 绘制层探针落盘：键 = 通道种类 + 窗口首末日期 + 点数 + 间距，同窗口同通道只写一次。
    /// 用于区分「数据层没值」「绘制层丢点」「坐标层错位」——PC 侧经 KlineHTTP 读取，不截图。
    private func recordStrokeProbe(kind: String, extra: [String: Any]) {
        var row: [String: Any] = [
            "kind": kind,
            "windowFirst": slice.first?.date ?? 0,
            "windowLast": slice.last?.date ?? 0,
            "sliceCount": slice.count,
            "candleSpacing": Double(candleSpacing),
            "height": Double(height),
            "priceMin": priceMin, "priceMax": priceMax,
            "at": Int(Date().timeIntervalSince1970),
        ]
        for (k, v) in extra { row[k] = v }
        let key = "\(kind)|\(slice.first?.date ?? 0)|\(slice.last?.date ?? 0)|\(slice.count)|\(Int(candleSpacing * 100))"
        ChanStrokeProbe.shared.record(key: key, row: row)
    }

    /// SwiftUI Color → RGBA（探针用：alpha=0 表示"画了也看不见"）
    static func rgba(_ c: Color) -> [Double] {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        UIColor(c).resolvedColor(with: UITraitCollection.current).getRed(&r, green: &g, blue: &b, alpha: &a)
        return [Double(r), Double(g), Double(b), Double(a)]
    }

    /// STICKLINE 绘制：条件成立的 bar 上画 PRICE1↔PRICE2 竖线（宽度 0 = 1pt 细线）。
    /// 抽样时强制保留关键 bar（中枢左右封口），避免封口竖线被跳掉。
    private func drawStickRange(_ ctx: GraphicsContext, curve: CanvasCurve, low: [Double], h: CGFloat, step: Int) {
        let rawW = curve.stickWidth
        let width: CGFloat = rawW <= 0 ? 1 : max(1, candleSpacing * CGFloat(min(max(rawW, 0.08), 1.0)))
        // 缠论中枢封口（breakOnNaN 行）：封口只落在中枢端点 bar 上、总数极少，直接全量绘制，
        // 不按 step 抽样，避免缩小时封口竖线被抽掉（"中枢四条边全部消失"）。
        let indices = curve.breakOnNaN ? Array(0..<curve.values.count)
                                       : decimatedIndices(count: curve.values.count, step: step, extra: curve.keyIndices)
        // 绘制探针统计（封口竖线同样要可观测）：实际描边根数 / 因两端同边被跳过 / 越界钳边 / y 范围
        var drawn = 0, flatSkipped = 0, clamped = 0
        var yMin: CGFloat = .nan, yMax: CGFloat = .nan
        var xFirst: CGFloat = .nan, xLast: CGFloat = .nan
        for i in indices {
            guard i < low.count else { break }
            let a = curve.values[i]
            let b = low[i]
            guard !a.isNaN, !b.isNaN else { continue }
            let x = (CGFloat(i) + 0.5) * candleSpacing
            var ya = yPos(a, h: h)
            var yb = yPos(b, h: h)
            var color = dimmed(curve.color, i)
            var style = StrokeStyle(lineWidth: width)
            // 缠论中枢封口：y 轴按 K 线优先，端点可能在屏幕外——钳到画布边缘并用虚线/降透明度提示越界
            if curve.breakOnNaN {
                let outOfBand = a < priceMin || a > priceMax || b < priceMin || b > priceMax
                ya = min(max(ya, 0), h)
                yb = min(max(yb, 0), h)
                // 两端都钳到同一边缘（整个中枢完全在屏幕外）→ 竖线长度为 0，不画
                guard abs(ya - yb) >= 0.5 else { flatSkipped += 1; continue }
                if outOfBand {
                    clamped += 1
                    color = color.opacity(0.55)
                    style = StrokeStyle(lineWidth: width, dash: [3, 3])
                }
            }
            var p = Path()
            p.move(to: CGPoint(x: x, y: ya))
            p.addLine(to: CGPoint(x: x, y: yb))
            ctx.stroke(p, with: .color(color), style: style)
            drawn += 1
            yMin = yMin.isNaN ? min(ya, yb) : min(yMin, min(ya, yb))
            yMax = yMax.isNaN ? max(ya, yb) : max(yMax, max(ya, yb))
            if xFirst.isNaN { xFirst = x }
            xLast = x
        }
        recordStrokeProbe(kind: curve.chanKind ?? "STICK", extra: [
            "path": "stick", "runs": drawn, "points": drawn, "bars": drawn,
            "flatSkipped": flatSkipped, "clampedRuns": clamped,
            "style": curve.style.rawValue, "valuesCount": curve.values.count,
            "firstX": xFirst.isNaN ? -1 : Double(xFirst), "lastX": xLast.isNaN ? -1 : Double(xLast),
            "yMin": yMin.isNaN ? -1 : Double(yMin), "yMax": yMax.isNaN ? -1 : Double(yMax),
            "rgba": Self.rgba(curve.color), "lineWidth": curve.lineWidth,
            "stickWidth": curve.stickWidth, "dashWhenOutOfBand": curve.breakOnNaN ? 1 : 0,
            "canvasW": Double(canvasWidthForProbe),
        ])
    }

    /// 折线绘制，支持联动复盘的「历史原色 / 未来淡化」两段着色：
    /// dimFrom 之前（含合成点 idx）原色，dimFrom 起（含）淡化。
    /// 默认 NaN 跨空顺连（现有指标行为不变）；breakOnNaN=true 时在 NaN 处断开（仅缠论通道行）。
    private func strokeLine(_ ctx: GraphicsContext, values: [Double], color: Color, h: CGFloat, style: TDXLineStyle, lineWidth: Double, step: Int = 1,
                            dimFrom: Int? = nil, dimAlpha: Double = 1.0 / 3.0,
                            extra: [Int]? = nil, breakOnNaN: Bool = false) {
        let s: StrokeStyle = style == .dotline ? StrokeStyle(lineWidth: lineWidth, dash: [3, 3]) : StrokeStyle(lineWidth: lineWidth)
        var indices = decimatedIndices(count: values.count, step: step, extra: extra)
        if breakOnNaN, step > 1 {
            // 缠论通道按 step 抽样时，必须保留每段有值区间（中枢轨道/笔段折线）的首末 bar 与段后第一个 NaN：
            // 否则长度 < step 的中枢区间会被整段抽没（放大/缩小时"部分中枢上下横线消失"），
            // 段间也可能因缺少 NaN 断点被错误连成斜线。
            var picked = Set(indices)
            for i in 0..<values.count where !values[i].isNaN {
                if i == 0 || values[i - 1].isNaN { picked.insert(i) }
                if i == values.count - 1 || values[i + 1].isNaN {
                    picked.insert(i)
                    if i + 1 < values.count { picked.insert(i + 1) }
                }
            }
            indices = picked.sorted()
        }
        let boundary = dimFrom ?? values.count
        // 历史段（i < boundary）
        var hist = Path(); var histStarted = false
        // 未来段（i >= boundary）
        var fut = Path(); var futStarted = false
        for i in indices {
            let v = values[i]
            if v.isNaN {
                if breakOnNaN { histStarted = false; futStarted = false }
                continue
            }
            let x = (CGFloat(i) + 0.5) * candleSpacing
            let y = yPos(v, h: h)
            if i < boundary {
                if histStarted { hist.addLine(to: CGPoint(x: x, y: y)) } else { hist.move(to: CGPoint(x: x, y: y)); histStarted = true }
            } else {
                if futStarted { fut.addLine(to: CGPoint(x: x, y: y)) } else { fut.move(to: CGPoint(x: x, y: y)); futStarted = true }
            }
        }
        if histStarted { ctx.stroke(hist, with: .color(color), style: s) }
        if futStarted { ctx.stroke(fut, with: .color(color.opacity(dimAlpha)), style: s) }
        if breakOnNaN {
            // 只有 1 根 bar 落在可见窗口内的中枢轨道：折线只有一个点画不出线，补一根等宽横线
            drawSingleBarRuns(ctx, values: values, color: color, h: h, lineWidth: lineWidth,
                              dimFrom: dimFrom, dimAlpha: dimAlpha)
        }
    }

    /// 缠论轨道单 bar 游程补画：区间只有一根可见 bar 时以该 bar 为中心画一根等宽横线
    private func drawSingleBarRuns(_ ctx: GraphicsContext, values: [Double], color: Color, h: CGFloat,
                                   lineWidth: Double, dimFrom: Int?, dimAlpha: Double) {
        let boundary = dimFrom ?? values.count
        var i = 0
        while i < values.count {
            if values[i].isNaN { i += 1; continue }
            var j = i
            while j + 1 < values.count, !values[j + 1].isNaN { j += 1 }
            if i == j {
                let x = (CGFloat(i) + 0.5) * candleSpacing
                let y = yPos(values[i], h: h)
                var p = Path()
                p.move(to: CGPoint(x: x - candleSpacing * 0.5, y: y))
                p.addLine(to: CGPoint(x: x + candleSpacing * 0.5, y: y))
                let c = i < boundary ? color : color.opacity(dimAlpha)
                ctx.stroke(p, with: .color(c), lineWidth: lineWidth)
            }
            i = j + 1
        }
    }

    private func yPos(_ v: Double, h: CGFloat) -> CGFloat {
        let range = priceMax - priceMin
        guard range > 0 else { return h }
        return h * CGFloat(1 - (v - priceMin) / range)
    }
}

/// 采样索引：当数据量超过屏幕能力时按 step 抽样并保留末点；step<=1 时返回全部。
/// extra 为必须保留的下标（缠论笔端点/中枢封口），并入抽样集合后按升序返回。
func decimatedIndices(count: Int, step: Int, extra: [Int]? = nil) -> [Int] {
    guard count > 0 else { return [] }
    if step <= 1 { return Array(0..<count) }
    var picked = Set<Int>()
    picked.reserveCapacity(count / step + 2)
    var i = 0
    while i < count {
        picked.insert(i)
        i += step
    }
    picked.insert(count - 1)
    if let extra {
        for k in extra where k >= 0 && k < count { picked.insert(k) }
    }
    return picked.sorted()
}

/// 指标名称按钮：单击立即切换选择面板；参数编辑入口在面板内。
/// （信息栏也用它渲染主图指标按钮，故不对本文件私有；图标已移除，只留标题。）
struct IndicatorNameButton: View {
    let title: String
    let onTap: () -> Void

    var body: some View {
        Button {
            onTap()
        } label: {
            Text(title)
                .font(.system(size: 10, weight: .medium))
                .foregroundColor(AppColors.textPrimary)
                .padding(.horizontal, 6).padding(.vertical, 3)
                .background(AppColors.textTertiary.opacity(0.12)).cornerRadius(4)
        }
    }
}

// MARK: - 副图 Canvas（VOL/AMO/MACD/KDJ/RSI/自定义通用）

struct SubChartCanvas: View, Equatable {
    let slice: [KlineItem]
    let candleSpacing: CGFloat
    let height: CGFloat
    let curves: [CanvasCurve]
    let rangeMin: Double
    let rangeMax: Double
    let upColor, downColor, gridColor: Color
    /// 联动复盘：未来淡化起始本地索引（含），nil = 不淡化
    var dimFromIndex: Int? = nil
    var dimAlpha: Double = 1.0 / 3.0
    /// 联动复盘：VOL/AMO 在光标索引处的合成柱（值已按镜像取负）
    var syntheticStick: SyntheticStick? = nil

    var body: some View {
        Canvas { ctx, size in
            let w = size.width
            let h = size.height
            // 可见 K 数很大时按步长采样，绘制开销与屏幕列宽成正比
            let cols = max(Int(w / 2.0), 1)
            let step = max(1, (slice.count + cols - 1) / cols)
            for curve in curves {
                switch curve.style {
                case .stick:
                    drawBars(ctx, curve: curve, h: h, step: step)
                case .dotline, .pointdot, .solid:
                    drawLine(ctx, curve: curve, h: h, step: step)
                case .nodraw:
                    break
                }
            }
        }
    }

    private func drawBars(_ ctx: GraphicsContext, curve: CanvasCurve, h: CGFloat, step: Int) {
        let barWidth = max(0.6, candleSpacing * 0.55)
        let yZero = yPos(0, h: h)
        for i in decimatedIndices(count: curve.values.count, step: step) {
            // 联动复盘：合成索引的柱（VOL/AMO）单点替换为合成量/额
            let synthHere = syntheticStick?.index == i ? syntheticStick : nil
            let v = synthHere?.value ?? curve.values[i]
            guard !v.isNaN else { continue }
            let x = (CGFloat(i) + 0.5) * candleSpacing
            let yv = yPos(v, h: h)
            let rect = CGRect(x: x - barWidth / 2, y: min(yZero, yv), width: barWidth, height: max(0.5, abs(yZero - yv)))
            var color: Color
            switch curve.barColor {
            case .sign: color = v >= 0 ? upColor.opacity(0.85) : downColor.opacity(0.85)
            case .candle:
                // 合成柱的涨跌按合成K线；否则按原 slice
                let isUp = synthHere?.isUp ?? (i < slice.count ? slice[i].isUp : v >= 0)
                color = isUp ? upColor.opacity(0.85) : downColor.opacity(0.85)
            case .fixed: color = curve.color
            }
            // 未来淡化区柱体降透明度（合成点本身不淡化）
            if let d = dimFromIndex, i >= d { color = color.opacity(dimAlpha) }
            ctx.fill(Path(rect), with: .color(color))
        }
    }

    private func drawLine(_ ctx: GraphicsContext, curve: CanvasCurve, h: CGFloat, step: Int) {
        if curve.style == .pointdot {
            let colors = curve.markerColors
            for idx in decimatedIndices(count: curve.values.count, step: step) {
                let v = curve.values[idx]
                guard !v.isNaN else { continue }
                let x = (CGFloat(idx) + 0.5) * candleSpacing
                let y = yPos(v, h: h)
                var c = colors?[idx] ?? curve.color
                if let d = dimFromIndex, idx >= d { c = c.opacity(dimAlpha) }
                var dot = Path()
                dot.addEllipse(in: CGRect(x: x - 1.5, y: y - 1.5, width: 3, height: 3))
                ctx.fill(dot, with: .color(c))
            }
            return
        }
        // 联动复盘：历史段原色、未来段淡化（NaN 在各段内自然断开）
        let boundary = dimFromIndex ?? curve.values.count
        var hist = Path(); var histStarted = false
        var fut = Path(); var futStarted = false
        for i in decimatedIndices(count: curve.values.count, step: step) {
            let v = curve.values[i]
            guard !v.isNaN else { continue }
            let x = (CGFloat(i) + 0.5) * candleSpacing
            let y = yPos(v, h: h)
            if i < boundary {
                if histStarted { hist.addLine(to: CGPoint(x: x, y: y)) } else { hist.move(to: CGPoint(x: x, y: y)); histStarted = true }
            } else {
                if futStarted { fut.addLine(to: CGPoint(x: x, y: y)) } else { fut.move(to: CGPoint(x: x, y: y)); futStarted = true }
            }
        }
        let s: StrokeStyle = curve.style == .dotline ? StrokeStyle(lineWidth: curve.lineWidth, dash: [3, 3]) : StrokeStyle(lineWidth: curve.lineWidth)
        if histStarted { ctx.stroke(hist, with: .color(curve.color), style: s) }
        if futStarted { ctx.stroke(fut, with: .color(curve.color.opacity(dimAlpha)), style: s) }
    }

    private func yPos(_ v: Double, h: CGFloat) -> CGFloat {
        let range = rangeMax - rangeMin
        guard range > 0 else { return h }
        return h * CGFloat(1 - (v - rangeMin) / range)
    }
}


