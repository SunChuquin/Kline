//
//  MarketLayoutBView.swift
//  Kline
//
//  行情页 B 档布局（分类侧栏 + 表格）：
//  regular（≥600，iPad / iPhone 横屏）：左侧常驻分类侧栏（一级分区标题 + 二级条目 +
//  数量角标 + 分组管理入口），宽度对齐 K 线联动多图 4 视图默认单格宽度（容器宽 / 4）；
//  右侧工作区（当前分类名 + 数量 + 工具条 + 共享表格主体），形态与交互不变。
//  紧凑宽（<600，iPhone 竖屏 414）：侧栏 + 工作区固有宽 ~512 超出屏宽（侧栏条目被挤到
//  x=-49、工作区「搜索」按钮 +37pt 出屏），侧栏展开改为铺满整页的「分类」全屏页面
//  （覆盖工具条与表格，内容复用常驻侧栏），工作区占满整页、工具条全按钮回到屏内；
//  展开：工具条「分类」入口 / 表格冻结列区域右滑；折叠：全屏页内左滑 / 左上角返回 / 选中分类。
//  分类状态与 A 档共用（topMenu / selectedTab / pickerSeg / favSeg），切换布局不丢分类。
//

import SwiftUI
import Combine
import UIKit

/// 抽屉选项的 Hashable 补齐（SidebarDrawer 的 Selection 约束）：MarketTopMenuItem 定义在
/// MarketPageKit.swift（本任务不动该文件），以「field + key」判定身份——badge 只是数量角标
/// （随行情数变化），不参与相等，否则选中高亮会被角标变化击穿
extension MarketTopMenuItem: Hashable {
    static func == (lhs: MarketTopMenuItem, rhs: MarketTopMenuItem) -> Bool { lhs.id == rhs.id }
    func hash(into hasher: inout Hasher) { hasher.combine(id) }
}

struct MarketLayoutBView: View {
    @ObservedObject var model: MarketPageModel
    /// 自选分组页状态（自选并入行情页后，自选分组列表 / 表格 / 工具条共用此模型）
    @ObservedObject var favoritesModel: FavoritesPageModel
    /// 数据库加载态（与 A 档一致：未加载完显示「加载中」，加载完按有无标的显示空态或表格）
    @ObservedObject private var databaseManager = DatabaseManager.shared

    /// 页面可用宽度：由顶层 WidthReader 上报。0 表示尚未上报——此时按 regular（侧栏常驻）
    /// 形态渲染，保证 iPad 首帧与既有 UITest 场景完全一致（与自选 B 同一范式）
    @State private var availableWidth: CGFloat = 0

    /// K 线买卖点账户单选弹窗
    @ObservedObject private var chartAccountRouter = MarketChartAccountRouter.shared
    /// 数据截止日期选择面板开合（工具条日期入口触发）
    @State private var showCutoffDatePanel = false
    /// 面板草稿：是否按日期截止（确认后才写入全局配置）
    @State private var cutoffPickerEnabled = false
    /// 日期选择器当前选中值（确认后才写入全局截止日）
    @State private var cutoffPickerDate = Date()

    /// 紧凑宽度形态（可用宽 < 600，iPhone 竖屏 414 命中）：侧栏展开为全屏页面，工作区占满整页
    private var isCompact: Bool {
        CompactWidth.isCompact(availableWidth)
    }

    /// 常驻侧栏宽度：按内容收窄（约容器宽 / 6）
    private var sidebarWidth: CGFloat {
        MarketCategorySidebar.regularWidth(for: availableWidth)
    }

    /// 紧凑态侧栏全屏页开关绑定：与共享显隐状态同源（工具条「分类」入口 / 冻结列右滑都能开合）
    private var compactSidebarBinding: Binding<Bool> {
        Binding(get: { MarketSidebarVisibilityStore.shared.isCompactExpanded },
                set: { MarketSidebarVisibilityStore.shared.setCompactExpanded($0) })
    }

    var body: some View {
        // 顶层测宽（WidthReader 只允许在页面顶层包裹，见其文档）
        WidthReader(onChange: { availableWidth = $0 }) {
            Group {
                if isCompact {
                    compactBody
                } else {
                    regularBody
                }
            }
            // 页面级稳定坐标系：侧栏跟手拖动期间工作区随侧栏宽变化而移动，
            // 手势位移必须基于页面坐标换算，避免列表局部坐标系位移造成反馈抖动
            .coordinateSpace(name: MarketPageCoordinate.name)
            .overlay {
                if chartAccountRouter.isPickerPresented {
                    MarketChartAccountPickerOverlay(onClose: { chartAccountRouter.close() })
                        .transition(.opacity)
                }
                // 数据截止日期选择面板（工具条日期入口弹出；与账户弹窗同一层，居中显示）
                if showCutoffDatePanel {
                    DismissibleOverlayCard(onDismiss: { closeCutoffPicker() }) {
                        MarketCutoffDatePanel(draftEnabled: $cutoffPickerEnabled,
                                              pickerDate: $cutoffPickerDate,
                                              onConfirm: { enabled, date in
                                                  DataCutoffStore.shared.setCutoff(enabled ? date : nil)
                                                  closeCutoffPicker()
                                              },
                                              onCancel: { closeCutoffPicker() })
                    }
                    .zIndex(1001)
                }
            }
            .onAppear {
                DebugLogger.shared.log("[MarketSidebar] regularWidth=\(Int(sidebarWidth)) available=\(Int(availableWidth))")
            }
            .onChange(of: sidebarWidth) { w in
                DebugLogger.shared.log("[MarketSidebar] regularWidth → \(Int(w)) available=\(Int(availableWidth))")
            }
            .onChange(of: isCompact) { compact in
                // 旋转跨过 600 阈值（竖屏 ↔ 横屏）：紧凑全屏侧栏随紧凑态消失，
                // 复位开关避免转回窄屏时残留展开
                if !compact { MarketSidebarVisibilityStore.shared.setCompactExpanded(false) }
            }
            .onChange(of: model.topMenu) { field in
                // 行情页与自选页各有一套编辑态：切走时退出，避免隐藏状态残留
                if field == .fav {
                    model.exitBatchMode()
                } else if favoritesModel.showEditingMode {
                    favoritesModel.toggleEditingMode()
                }
            }
            .onDisappear { chartAccountRouter.close() }
        }
    }

    // MARK: - 常规宽主体（≥600：常驻侧栏跟手展开/折叠 + 工作区）

    private var regularBody: some View {
        HStack(spacing: 0) {
            MarketSidebarHost(model: model, favoritesModel: favoritesModel, sidebarWidth: sidebarWidth)
            VStack(spacing: 0) {
                workspaceBar
                Divider()
                content
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    // MARK: - 紧凑态主体（<600：侧栏展开为全屏页面）

    /// 紧凑态：无侧栏，工作区占满整页；分类侧栏为全屏卡片覆盖整页（覆盖工具条与表格）。
    /// 打开：工具条「分类」入口 / 表格冻结列区域右滑；折叠：全屏页内左滑 / 左上角返回 / 选中分类。
    private var compactBody: some View {
        VStack(spacing: 0) {
            workspaceBar
            Divider()
            content
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(AppColors.pageBackground)
        .overlay {
            CompactSidebarHost(model: model, favoritesModel: favoritesModel,
                               pageWidth: availableWidth > 0 ? availableWidth : UIScreen.main.bounds.width)
        }
    }

    /// 工具条（regular / 紧凑共用一份数据与工具按钮，标题位按形态切换）
    private var workspaceBar: some View {
        MarketWorkspaceBar(model: model, favoritesModel: favoritesModel,
                           isCompact: isCompact, drawerActive: compactSidebarBinding,
                           onOpenCutoffPicker: { openCutoffPicker() })
    }

    /// 打开数据截止日期选择面板：开关初值 = 当前是否开启；日期初值 = 当前截止日，
    /// 未开启时取上次选中日期（首次为当年年初第一天），并收起账户弹窗避免叠层
    private func openCutoffPicker() {
        chartAccountRouter.close()
        let store = DataCutoffStore.shared
        cutoffPickerEnabled = store.isEnabled
        let initial = store.cutoffDate ?? store.lastDate
        cutoffPickerDate = DataCutoffStore.date(from: initial) ?? Date()
        withAnimation(.easeOut(duration: 0.15)) { showCutoffDatePanel = true }
    }

    private func closeCutoffPicker() {
        guard showCutoffDatePanel else { return }
        withAnimation(.easeOut(duration: 0.15)) { showCutoffDatePanel = false }
    }

    @ViewBuilder
    private var content: some View {
        if model.topMenu == .fav {
            // 自选并入：表格主体完全复用自选页实现（排序 / 固顶 / 空态 / 编辑态 / 长按菜单）
            FavoritesTableBody(model: favoritesModel)
        } else if databaseManager.isLoaded {
            if model.tabItems.isEmpty {
                MarketEmptyStateView(icon: "magnifyingglass", message: "暂无标的")
            } else {
                MarketTableBody(model: model)
            }
        } else {
            VStack(spacing: 16) {
                ProgressView()
                Text("加载中...").foregroundColor(AppColors.textTertiary)
            }
            .frame(maxHeight: .infinity)
        }
    }

}

// MARK: - 常规宽常驻侧栏宿主（跟手展开/折叠）

/// 常驻左侧边栏宿主（≥600）：宽度 / 位移 / 透明度随展开进度跟手变化
/// （progress 1 = 完整常驻；0 = 完全推回左屏外，工作区同步展宽占满整页）。
/// 独立成子视图观察进度：拖动期间只刷新侧栏本身，不触发整页（含表格）重算。
private struct MarketSidebarHost: View {
    @ObservedObject var model: MarketPageModel
    @ObservedObject var favoritesModel: FavoritesPageModel
    @ObservedObject private var store = MarketSidebarVisibilityStore.shared
    /// 侧栏完整宽度（容器宽 / 4）
    let sidebarWidth: CGFloat

    var body: some View {
        let p = store.regularProgress
        HStack(spacing: 0) {
            MarketCategorySidebar(model: model, favoritesModel: favoritesModel)
                .frame(width: sidebarWidth, alignment: .leading)
                .offset(x: -(1 - p) * sidebarWidth)
                .opacity(Double(p))
                .frame(width: sidebarWidth * p, alignment: .leading)
                .clipped()
                .allowsHitTesting(p > 0.999)
            if p > 0.001 {
                Divider()
                    .opacity(Double(p))
            }
        }
    }
}

// MARK: - 紧凑宽全屏侧栏宿主（跟手拉出/推回）

/// 紧凑宽侧栏全屏页宿主（<600）：整页卡片随展开进度跟手从左侧拉出 / 推回
/// （progress 0 = 完全收起在左屏外；1 = 铺满整页覆盖工具条与表格）。
/// 页内内容复用常驻侧栏；左滑手势实时更新进度，抬手按惯性预测位置吸附展开或折叠。
/// 独立成子视图观察进度：拖动期间只刷新页面位移，不触发底层表格重算。
private struct CompactSidebarHost: View {
    @ObservedObject var model: MarketPageModel
    @ObservedObject var favoritesModel: FavoritesPageModel
    @ObservedObject private var store = MarketSidebarVisibilityStore.shared
    /// 页面宽度（整页卡片横向位移基准）
    let pageWidth: CGFloat

    /// 拖动起点进度（nil = 当前未处于横向拖动）
    @State private var dragStartProgress: CGFloat? = nil
    /// 主轴锁定：nil = 未判定；true = 横向拖动；false = 纵向（交给侧栏列表滚动）
    @State private var dragAxisIsHorizontal: Bool? = nil

    var body: some View {
        let p = store.compactProgress
        let w = max(1, pageWidth)
        VStack(spacing: 0) {
            header
            Divider()
            MarketCategorySidebar(model: model, favoritesModel: favoritesModel,
                                  onItemSelected: { store.setCompactExpanded(false) })
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(AppColors.cardBackground)
        .contentShape(Rectangle())
        .offset(x: -(1 - p) * w)
        .opacity(p > 0.001 ? 1 : 0)
        .allowsHitTesting(p > 0.001)
        .accessibilityHidden(p <= 0.001)
        .simultaneousGesture(closeSwipeGesture(width: w))
        .accessibilityIdentifier("market.compactSidebar")
    }

    /// 页头：左上角返回折叠按钮 + 标题「分类」
    private var header: some View {
        HStack(spacing: 4) {
            Button {
                store.setCompactExpanded(false)
            } label: {
                Image(systemName: "chevron.left")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundColor(AppColors.textPrimary)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("折叠侧栏")
            .accessibilityIdentifier("market.compactSidebar.close")
            Text("分类")
                .font(.system(size: 18, weight: .bold))
                .foregroundColor(AppColors.textPrimary)
            Spacer(minLength: 0)
        }
        .padding(.trailing, 16)
        .frame(height: 48)
        .background(AppColors.pageBackground)
    }

    /// 全屏侧栏跟手左滑折叠：横向拖动实时更新展开进度（卡片随手指推回左侧），
    /// 抬手按惯性预测位置（predictedEndTranslation）决定吸附展开或折叠（与图片轮播判据一致）
    private func closeSwipeGesture(width w: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 8, coordinateSpace: .named(MarketPageCoordinate.name))
            .onChanged { v in
                if dragAxisIsHorizontal == nil {
                    dragAxisIsHorizontal = abs(v.translation.width) > abs(v.translation.height)
                    if dragAxisIsHorizontal == true { dragStartProgress = store.compactProgress }
                }
                guard dragAxisIsHorizontal == true, let start = dragStartProgress else { return }
                store.dragCompact(to: start + v.translation.width / w)
            }
            .onEnded { v in
                defer {
                    dragStartProgress = nil
                    dragAxisIsHorizontal = nil
                }
                guard dragAxisIsHorizontal == true, let start = dragStartProgress else { return }
                let predicted = start + v.predictedEndTranslation.width / w
                store.settleCompact(expanded: predicted > 0.5)
            }
    }
}

// MARK: - 侧栏分类折叠状态

/// 分类侧栏的分组展开/折叠状态（独立于当前选中分类）：
/// 只持久化「已折叠」的分组（缺省全展开，后续新增一级分类自动展开），
/// 复用 UserDefaults，与 KlineThemeStore / ChartConfigStore 同惯例。
final class MarketSidebarCollapseStore: ObservableObject {
    static let shared = MarketSidebarCollapseStore()

    private static let key = "kline.marketSidebar.collapsedSections"

    @Published private(set) var collapsed: Set<TopField>

    private init() {
        let raw = UserDefaults.standard.stringArray(forKey: Self.key) ?? []
        collapsed = Set(raw.compactMap { TopField(rawValue: $0) })
    }

    func isCollapsed(_ field: TopField) -> Bool {
        collapsed.contains(field)
    }

    func setCollapsed(_ value: Bool, for field: TopField) {
        if value {
            guard !collapsed.contains(field) else { return }
            collapsed.insert(field)
        } else {
            guard collapsed.contains(field) else { return }
            collapsed.remove(field)
        }
        UserDefaults.standard.set(collapsed.map(\.rawValue), forKey: Self.key)
    }
}

// MARK: - 侧栏显隐状态（冻结列区域跟手横滑切换）

/// 行情/自选 B 档左侧分类侧栏显隐状态（表格冻结列区域跟手左右滑动 / 工具条入口切换）：
/// - 常驻侧栏形态（宽度 ≥ 600）：`regularProgress` 0...1 驱动侧栏跟手展开 / 折叠（1 = 展开）；
/// - 紧凑宽形态（< 600）：`compactProgress` 0...1 驱动全屏侧栏页跟手拉出 / 推回（1 = 展开）。
/// 手势拖动期间实时更新 progress（不带动画，卡片/侧栏跟随手指）；抬手后按惯性预测位置
/// 吸附到 0 / 1（带动画）。逻辑状态（isCollapsed / isCompactExpanded）只在吸附落位时翻转。
/// 会话级状态（不持久化）：常驻侧栏默认展开、紧凑全屏页默认收起。
final class MarketSidebarVisibilityStore: ObservableObject {
    static let shared = MarketSidebarVisibilityStore()

    /// 常驻侧栏逻辑状态：true = 折叠（侧栏隐藏，工作区占满整页）；false = 展开（常驻侧栏）
    @Published private(set) var isCollapsed = false

    /// 紧凑宽侧栏全屏页逻辑状态：true = 展开（全屏分类页覆盖整页）；false = 收起（表格工作区）
    @Published private(set) var isCompactExpanded = false

    /// 常驻侧栏展开进度 0...1（1 = 展开，0 = 折叠）：拖动期间实时跟随，抬手后吸附 0/1
    @Published private(set) var regularProgress: CGFloat = 1

    /// 紧凑宽全屏页展开进度 0...1（1 = 全屏展开，0 = 收起）：拖动期间实时跟随，抬手后吸附 0/1
    @Published private(set) var compactProgress: CGFloat = 0

    /// 常驻侧栏逻辑状态变化信号（仅落位变化时发送；供容器同步表格横向占位，
    /// 不随跟手进度高频触发）
    var collapsedPublisher: AnyPublisher<Bool, Never> { $isCollapsed.eraseToAnyPublisher() }

    private init() {}

    // MARK: 跟手拖动（手势 onChanged 调用，不带动画）

    /// 设置常驻侧栏展开进度（自动夹紧 0...1；同值不写避免拖动中无谓发布）
    func dragRegular(to progress: CGFloat) {
        let p = min(max(progress, 0), 1)
        if regularProgress != p { regularProgress = p }
    }

    /// 设置紧凑宽全屏页展开进度（自动夹紧 0...1；同值不写避免拖动中无谓发布）
    func dragCompact(to progress: CGFloat) {
        let p = min(max(progress, 0), 1)
        if compactProgress != p { compactProgress = p }
    }

    // MARK: 吸附落位 / 入口切换（带动画，从当前跟手进度平滑过渡）

    /// 常驻侧栏吸附到展开 / 折叠（抬手或入口触发）
    func settleRegular(expanded: Bool) {
        let target: CGFloat = expanded ? 1 : 0
        let collapsed = !expanded
        let apply = {
            if self.isCollapsed != collapsed { self.isCollapsed = collapsed }
            if self.regularProgress != target { self.regularProgress = target }
        }
        withAnimation(.easeOut(duration: 0.22)) { apply() }
    }

    /// 紧凑宽全屏页吸附到展开 / 收起（抬手或入口触发）
    func settleCompact(expanded: Bool) {
        let target: CGFloat = expanded ? 1 : 0
        let apply = {
            if self.isCompactExpanded != expanded { self.isCompactExpanded = expanded }
            if self.compactProgress != target { self.compactProgress = target }
        }
        withAnimation(.easeOut(duration: 0.22)) { apply() }
    }

    /// 常驻侧栏折叠状态设置（等价 settleRegular）
    func setCollapsed(_ value: Bool) {
        settleRegular(expanded: !value)
    }

    /// 紧凑宽全屏页展开状态设置（等价 settleCompact；工具条入口 / 旋转复位）
    func setCompactExpanded(_ value: Bool) {
        settleCompact(expanded: value)
    }
}

// MARK: - 左侧分类侧栏

/// 分类侧栏：按一级分区（市场 / 选股 / 自选）列出全部二级条目，支持分组折叠
/// （点击分类标题整行切换展开/折叠，保持 `market.topMenu.<一级名>` 标识）。
/// 当前选中条目所属分类始终展开：既禁止折叠该分组，也在一级分类变化时自动展开。
struct MarketCategorySidebar: View {
    @ObservedObject var model: MarketPageModel
    /// 自选分组管理入口（新建 / 管理分组浮层开关由该模型承载）
    @ObservedObject var favoritesModel: FavoritesPageModel
    /// 点击二级条目后的可选回调（紧凑全屏侧栏页用它选中即折叠返回表格；常驻侧栏不传）
    var onItemSelected: (() -> Void)? = nil
    @ObservedObject private var collapseStore = MarketSidebarCollapseStore.shared

    /// 侧栏宽度：非紧凑态按内容收窄（原页宽 1/4 → 1/6，再缩短 1/5 → 约页宽 1/7.5），
    /// 下限 112pt 保证「图标 + 4 字分类名」可读。
    /// 容器据此写入 model.tableWidthInset 修正表格横向滚动上限；首帧未实测（<=0）时退回屏幕宽估算。
    static func regularWidth(for pageWidth: CGFloat) -> CGFloat {
        let w = pageWidth > 0 ? pageWidth : UIScreen.main.bounds.width
        return max(112, (w / 6 * 0.8).rounded())
    }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView(.vertical, showsIndicators: true) {
                VStack(spacing: 0) {
                    ForEach(TopField.allCases) { field in
                        let expanded = isExpanded(field)
                        sectionHeader(field, expanded: expanded)
                        if expanded {
                            sectionItems(field)
                        }
                    }
                }
                .padding(.vertical, 6)
            }
            // 自选分组管理入口：固定在侧栏底部，不随内容滚动
            MarketFavoritesGroupFooter(model: favoritesModel)
        }
        .background(AppColors.cardBackground)
        .onAppear { expandActiveSection() }
        .onChange(of: model.topMenu) { _ in expandActiveSection() }
    }

    /// 展开判定：当前选中条目所属分组恒展开，其余分组按持久化折叠状态
    private func isExpanded(_ field: TopField) -> Bool {
        field == model.topMenu || !collapseStore.isCollapsed(field)
    }

    /// 展开当前选中条目所属分类（从持久化状态恢复时保持一致）
    private func expandActiveSection() {
        let active = model.topMenu
        guard collapseStore.isCollapsed(active) else { return }
        withAnimation(.easeInOut(duration: 0.22)) {
            collapseStore.setCollapsed(false, for: active)
        }
    }

    /// 点击分类标题：切换折叠/展开；当前选中条目所属分组禁止折叠
    private func toggleSection(_ field: TopField) {
        guard field != model.topMenu else { return }
        let nextCollapsed = !collapseStore.isCollapsed(field)
        withAnimation(.easeInOut(duration: 0.22)) {
            collapseStore.setCollapsed(nextCollapsed, for: field)
        }
    }

    /// 一级分区标题行：小字灰色 + 右侧小号 chevron（展开向下 / 折叠向右），整行可点
    private func sectionHeader(_ field: TopField, expanded: Bool) -> some View {
        Button {
            toggleSection(field)
        } label: {
            HStack(spacing: 6) {
                Text(field.rawValue)
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundColor(AppColors.textSecondary)
                Spacer(minLength: 0)
                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundColor(AppColors.textSecondary)
                    .rotationEffect(.degrees(expanded ? 0 : -90))
                    .animation(.easeInOut(duration: 0.22), value: expanded)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 16)
            .frame(height: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.top, field == TopField.allCases.first ? 0 : 6)
        .accessibilityIdentifier("market.topMenu.\(field.rawValue)")
    }

    /// 分组内容：展开时显示该分类下全部二级条目，折叠时整体隐藏（高度动画过渡）
    private func sectionItems(_ field: TopField) -> some View {
        VStack(spacing: 0) {
            ForEach(model.topMenuItems(for: field)) { item in
                itemRow(item)
            }
        }
        .clipped()
        .transition(.opacity)
    }

    /// 二级条目行：按钮（图标 + 名称，选中蓝底），点击切分类
    private func itemRow(_ item: MarketTopMenuItem) -> some View {
        Button {
            model.setSidebarSelection(item)
            onItemSelected?()
        } label: {
            MarketCategoryRow(item: item, selected: isSelected(item))
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 8)
    }

    /// 选中判定：一级 + 对应的二级状态都命中
    private func isSelected(_ item: MarketTopMenuItem) -> Bool {
        guard model.topMenu == item.field else { return false }
        switch item.field {
        case .market: return model.selectedTab.rawValue == item.key
        case .picker: return model.pickerSeg.rawValue == item.key
        case .fav: return model.currentFavoritesGroup.id.uuidString == item.key
        }
    }
}

/// 行情页侧栏底部自选分组管理入口（原 FavoritesLayoutBView 内的 FavoritesGroupFooterButtons 迁入；
/// 自选页已并入行情页，原独立自选页布局代码已删除）
private struct MarketFavoritesGroupFooter: View {
    @ObservedObject var model: FavoritesPageModel

    var body: some View {
        VStack(spacing: 0) {
            Divider()
            Button(action: { model.showManageSheet = true }) {
                HStack(spacing: 5) {
                    Image(systemName: "slider.horizontal.3").font(.system(size: 12, weight: .medium))
                    Text("管理分组").font(.system(size: 12, weight: .medium))
                }
                .foregroundColor(AppColors.accent)
                .frame(maxWidth: .infinity)
                .frame(height: 44)
                .background(RoundedRectangle(cornerRadius: 8)
                    .fill(AppColors.pageBackground))
                .overlay(RoundedRectangle(cornerRadius: 8)
                    .stroke(AppColors.separator, lineWidth: 0.5))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(8)
            .background(AppColors.cardBackground)
        }
    }
}

/// 二级条目行视图（纯视觉）：图标 + 名称，选中项蓝底高亮（不显示计数角标）。
/// 常驻侧栏与紧凑抽屉共用同一份；点击由各自宿主挂（侧栏 Button 直切，抽屉行切完收抽屉）
private struct MarketCategoryRow: View {
    let item: MarketTopMenuItem
    let selected: Bool

    var body: some View {
        SidebarRow(icon: Self.icon(for: item),
                   title: item.title,
                   isSelected: selected,
                   badge: item.badge,
                   height: 44,
                   horizontalPadding: 10,
                   cornerRadius: 9,
                   spacing: 8,
                   iconSize: 14,
                   iconWeight: .regular,
                   iconWidth: 24,
                   fontSize: 13,
                   unselectedWeight: .semibold,
                   selectedWeight: .semibold,
                   selectedBackground: AppColors.accent.opacity(0.12),
                   selectedTitleColor: AppColors.accent,
                   unselectedTitleColor: AppColors.textPrimary,
                   selectedIconColor: AppColors.accent,
                   unselectedIconColor: AppColors.textSecondary,
                   badgeColor: AppColors.textSecondary,
                   badgeFontSize: 11.5,
                   minimumScaleFactor: 0.75)
    }

    /// 条目图标（按二级分类区分；自选分组由条目自带图标）
    static func icon(for item: MarketTopMenuItem) -> String {
        if let icon = item.icon { return icon }
        switch item.field {
        case .market:
            return item.key == MarketTab.mainBoard.rawValue ? "chart.bar.xaxis" : "chart.line.uptrend.xyaxis"
        case .picker:
            if item.key == PickerField.trend.rawValue { return "arrow.up.right" }
            if item.key == PickerField.oscillation.rawValue { return "waveform" }
            if item.key == PickerField.reversal.rawValue { return "arrow.uturn.backward" }
            return "flame"
        case .fav:
            return "folder.fill"
        }
    }
}

// MARK: - 右侧工作区工具条

/// 工作区工具条：当前二级分类名 + 数量 + 工具按钮。
/// - 市场 / 选股：表头设置 / 边线调整 / 搜索（选股额外给公式）
/// - 自选：复用自选页工具条（刷新 / 搜索 / 公式分组刷新 / 表头设置 / 编辑态开关）
/// 紧凑态：标题位换成「分类」抽屉入口（图标 + 当前分类名 + 下拉箭头），点击开合抽屉
private struct MarketWorkspaceBar: View {
    @ObservedObject var model: MarketPageModel
    @ObservedObject var favoritesModel: FavoritesPageModel
    var isCompact: Bool = false
    /// 紧凑态分类抽屉开关（标题位入口按钮 toggle）
    @Binding var drawerActive: Bool
    /// 点击数据截止日期入口（开启截止后显示的日期按钮）
    var onOpenCutoffPicker: () -> Void = {}

    private var isFavoritesMode: Bool { model.topMenu == .fav }

    private var title: String {
        isFavoritesMode ? favoritesModel.currentGroup.name : model.currentCategoryTitle
    }

    private var countText: String {
        if isFavoritesMode, favoritesModel.currentGroup.id == FavoritesStore.comboGroupID {
            return "\(favoritesModel.comboStore.combos.count) 个"
        }
        let count = isFavoritesMode ? favoritesModel.currentItems.count : model.displayRows.count
        return "\(count) 只"
    }

    private var isComboGroup: Bool {
        isFavoritesMode && favoritesModel.currentGroup.id == FavoritesStore.comboGroupID
    }

    /// 紧凑宽且自选分组（工具条按钮最多）时隐藏数量，给账户筛选 / 数据截止按钮让位；其余形态保持原样
    private var showsCount: Bool {
        if isCompact && isFavoritesMode && !isComboGroup { return false }
        return true
    }

    var body: some View {
        HStack(spacing: 8) {
            if isCompact {
                categoryDrawerAnchor
            } else {
                Text(title)
                    .font(.system(size: 16, weight: .bold))
                    .lineLimit(1)
            }
            if showsCount {
                Text(countText)
                    .font(.system(size: 11.5))
                    .foregroundColor(AppColors.textSecondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            MarketCutoffControl(isCompact: isCompact, onOpenPicker: onOpenCutoffPicker)
            MarketChartAccountButton()
            if isFavoritesMode {
                favoritesToolbar
            } else {
                MarketToolBar(model: model)
            }
        }
        .padding(.horizontal, 12)
        .frame(height: 44)
        .background(AppColors.pageBackground)
    }

    /// 自选分组工具条（与自选页 B 档工具条同口径，搜索改走行情页搜索覆盖层）
    private var favoritesToolbar: some View {
        Group {
            if isComboGroup {
                // 标的组合分组：右上角只保留「新增」入口
                ToolbarIconButton(icon: "plus",
                                  label: "新增标的组合",
                                  style: .accent,
                                  accessibilityIdentifier: "favorites.combo.add") {
                    favoritesModel.openNewComboEditor()
                }
            } else {
                HStack(spacing: 0) {
                    FavoritesRefreshButton(model: favoritesModel)
                    ToolbarIconButton(icon: "magnifyingglass", label: "搜索") {
                        model.homeSearchActive = true
                    }
                    if favoritesModel.currentGroup.kind == .formula {
                        ToolbarIconButton(icon: "arrow.clockwise",
                                          label: "刷新选股",
                                          style: .accent,
                                          isBusy: favoritesModel.refreshProgress?.groupID == favoritesModel.currentGroup.id,
                                          accessibilityIdentifier: "favorites.formula.refresh") {
                            favoritesModel.refreshFormulaGroup(id: favoritesModel.currentGroup.id)
                        }
                    }
                    ToolbarIconButton(icon: "slider.horizontal.3", label: "表头设置") {
                        favoritesModel.showColumnPanel = true
                    }
                    FavoritesEditToggleButton(model: favoritesModel)
                }
            }
        }
    }

    /// 紧凑态「分类」抽屉入口（锚点）：侧栏图标 + 当前分类名 + 下拉箭头，点击开合抽屉。
    /// 无障碍标识沿用一级菜单 `market.topMenu.<当前一级名>`——紧凑态侧栏分区标题随侧栏
    /// 收进抽屉，标识移驻入口（与自选 B 把 favorites.title 移驻分组入口同一处理）：
    /// 点「市场」即展开分类抽屉，语义与 A 档「点一级菜单展开二级」一致，UITest 锚点不丢
    private var categoryDrawerAnchor: some View {
        CompactDrawerAnchor(title: title,
                            spacing: 4,
                            accessibilityIdentifier: "market.topMenu.\(model.topMenu.rawValue)") {
            drawerActive.toggle()
        }
    }
}

// MARK: - 数据截止日期切换控件（行情/自选工具条共用）

/// 工具条「数据截止日期」切换控件（行情分组与自选分组共用，统一全局配置）：
/// - 切换按钮默认关闭 = 最新日期（不截断）；
/// - 开启 = 按上次选中日期截断（首次默认当年年初第一天）；
/// - 日期入口常显：开启显示当前截止日，关闭（最新）显示主库最新交易日；点击弹出日期选择面板；
/// - 紧凑态（<600）空间有限：只保留图标按钮，点击直接打开面板（面板内含切换开关与日期选择）。
private struct MarketCutoffControl: View {
    @ObservedObject private var cutoff = DataCutoffStore.shared
    /// 主库最新交易日（截止关闭时日期入口显示该日期）
    @ObservedObject private var db = DatabaseManager.shared
    var isCompact: Bool = false
    let onOpenPicker: () -> Void

    /// 日期入口文本：开启 = 当前截止日；关闭（最新）= 主库最新交易日
    private var dateText: String {
        if cutoff.isEnabled { return DataCutoffStore.displayText(cutoff.cutoffDate) }
        if let latest = db.latestTradeDate { return DataCutoffStore.displayText(latest) }
        return "最新"
    }

    var body: some View {
        if isCompact {
            // 紧凑态：单个图标按钮 = 打开面板（面板内「按日期截止」开关 + 日期选择器）
            toggleButton(onTap: onOpenPicker)
        } else {
            HStack(spacing: 0) {
                Button(action: onOpenPicker) {
                    Text(dateText)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundColor(cutoff.isEnabled ? AppColors.accent : AppColors.textSecondary)
                        .lineLimit(1)
                        .padding(.horizontal, 8)
                        .frame(height: 28)
                        .background(Capsule().fill(cutoff.isEnabled
                                                   ? AppColors.accent.opacity(0.12)
                                                   : AppColors.cardHoverBackground))
                        // 视觉胶囊 28pt，命中区撑到 44pt 高（与右侧 ToolbarIconButton 触摸区域一致）
                        .frame(height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(cutoff.isEnabled ? "选择数据截止日期" : "选择数据截止日期（当前显示最新交易日）")
                .accessibilityIdentifier("market.cutoff.date")
                toggleButton(onTap: {
                    withAnimation(.easeOut(duration: 0.15)) {
                        cutoff.setEnabled(!cutoff.isEnabled)
                    }
                })
            }
        }
    }

    /// 切换按钮：高亮 / 非高亮样式与 K 线「联动光标」按钮一致（开启=强调色、关闭=三级文字色，无选中底色）；
    /// 尺寸沿用 ToolbarIconButton 规格（40×40 视觉 / 44×44 命中 / 20pt 图标）。
    private func toggleButton(onTap: @escaping () -> Void) -> some View {
        Button(action: onTap) {
            Image(systemName: "calendar")
                .font(.system(size: 20, weight: .regular))
                .foregroundColor(cutoff.isEnabled ? AppColors.accent : AppColors.textTertiary)
                .frame(width: 40, height: 40)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .frame(width: 44, height: 44)
        .contentShape(Rectangle())
        .accessibilityLabel(cutoff.isEnabled
                            ? "数据截止日期（已开启，点击关闭恢复最新）"
                            : "数据截止日期（已关闭，点击按日期截止）")
        .accessibilityIdentifier("market.cutoff.toggle")
    }
}

/// 数据截止日期选择面板：切换开关（默认关闭 = 最新日期）+ 开启后显示日期选择 + 取消 / 确定。
/// 开关与日期均为草稿状态，点「确定」才写入全局配置（关闭开关 = 恢复最新日期）。
private struct MarketCutoffDatePanel: View {
    @Binding var draftEnabled: Bool
    @Binding var pickerDate: Date
    let onConfirm: (Bool, Int) -> Void
    let onCancel: () -> Void

    var body: some View {
        let cal = Calendar.current
        let minDate = DataCutoffStore.date(from: 19900101) ?? Date.distantPast
        let maxDate = cal.startOfDay(for: Date())
        let boundDate = min(max(pickerDate, minDate), maxDate)
        return VStack(alignment: .leading, spacing: 12) {
            Text("数据截止日期")
                .font(.system(size: 16, weight: .bold))
                .foregroundColor(AppColors.textPrimary)
            Toggle(isOn: $draftEnabled) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("按日期截止")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundColor(AppColors.textPrimary)
                    Text(draftEnabled
                         ? "已隐藏 \(DataCutoffStore.displayText(DataCutoffStore.yyyymmdd(from: boundDate))) 之后的行情、图表与账户数据"
                         : "关闭时显示最新数据")
                        .font(.system(size: 12))
                        .foregroundColor(AppColors.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .toggleStyle(.switch)
            .tint(AppColors.accent)
            .accessibilityIdentifier("market.cutoff.switch")
            if draftEnabled {
                DatePicker("", selection: Binding(
                    get: { boundDate },
                    set: { pickerDate = $0 }
                ), in: minDate...maxDate, displayedComponents: .date)
                .datePickerStyle(.graphical)
                .labelsHidden()
                .environment(\.locale, Locale(identifier: "zh_CN"))
                .frame(maxWidth: .infinity)
            }
            HStack(spacing: 10) {
                Spacer(minLength: 8)
                Button("取消") { onCancel() }
                    .buttonStyle(.plain)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundColor(AppColors.textSecondary)
                Button("确定") { onConfirm(draftEnabled, DataCutoffStore.yyyymmdd(from: boundDate)) }
                    .buttonStyle(.plain)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(AppColors.accent)
            }
        }
        .padding(16)
        .frame(maxWidth: 360)
        // 实心卡片背景（避免透出下方表格）
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(AppColors.cardBackground)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(AppColors.separator.opacity(0.8), lineWidth: 0.5)
        )
        .shadow(color: Color.black.opacity(0.18), radius: 16, y: 6)
    }
}

#Preview {
    MarketLayoutBView(model: MarketPageModel(), favoritesModel: FavoritesPageModel())
}
