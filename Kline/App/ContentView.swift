//
//  ContentView.swift
//  line
//
//  Created by 孙楚昆 on 2026/6/12.
//

import SwiftUI
import Combine

struct ContentView: View {
    /// 启动默认落在「行情」页（自选已并入行情页；tab 下标：首页 0 / 行情 1 / 模拟 2）
    @State private var selectedTab = 1
    @State private var isSearching = false
    @State private var isProfilePresented = false
    @State private var isTestPresented = false
    /// 悬浮按钮点开的快捷面板是否呈现
    @State private var isAccessoryPanelPresented = false
    @State private var lastHomeTapTime: Date?
    @State private var lastSimulateTapTime: Date?
    /// 底部导航栏实测高度：两个悬浮按钮的下边界要避开它。
    /// 不避开时按钮能被拖到物理屏幕底边、与 Tab 的命中区重叠 ——
    /// 想点「首页 / 模拟」切换时容易误触到按钮（它比 Tab 更靠上、命中区 56/128.8pt 也更大）
    @State private var bottomBarHeight: CGFloat = 0
    @ObservedObject private var detailRouter = DetailRouter.shared
    /// 训练页当前标的（meta 非 nil 即训练态）。
    /// 不用 @ObservedObject 观察 TrainingSessionController：它每次推进训练日都会发布，
    /// 会把根视图整树重算（含悬浮按钮），训练态悬浮按钮响应会变慢。
    /// 这里只订阅低频的 `$meta` 变化，训练日推进不再触发根视图重绘。
    @State private var trainingMeta: MetaItem? = nil
    /// 训练是否已完成（低频：只在推进到最新 K 线 / 关闭时发布）
    @State private var trainingFinished = false
    /// 本次训练结束提示是否已被用户关闭（继续查看）
    @State private var trainingFinishedDismissed = false
    /// 训练设置窗（自绘居中浮层，要盖住底部导航栏，故由根层承载）
    @ObservedObject private var trainingSetupRouter = TrainingSetupRouter.shared
    /// 训练条件单 / 预警记录页（训练态浮层，同样盖住底部导航栏）
    @ObservedObject private var trainingCondRouter = TrainingCondRouter.shared
    /// 全屏布局编辑器（首页/个人中心入口都置位它，见 PageLayoutEditorView.swift）
    @ObservedObject private var layoutEditorRouter = HomeLayoutEditorRouter.shared
    /// 悬浮按钮可见性依赖的两个低频标志：由 coordinator 对应 publisher 驱动本地状态。
    /// 不直接 @ObservedObject 观察 coordinator，否则旋转推进光标 / 手势占用 / 吸附等高频发布
    /// 会触发根视图整树重算，悬浮按钮拖动、转圈和点击响应明显变慢。
    @State private var accessoryPopupActive = false
    @State private var accessoryDetailLoaded = false
    /// 全 App 显示主题（个人中心可切换：日间 / 夜间 / 跟随系统）
    @ObservedObject private var themeStore = KlineThemeStore.shared
    /// 图表配置（K 线设置「悬浮按钮」开关；默认关闭）
    @ObservedObject private var chartConfig = ChartConfigStore.shared
    private let doubleTapInterval: TimeInterval = 0.3

    // 菜单按钮配置 - 参考通达信手机版风格（自选已并入行情页侧栏，不再单列底部 Tab）
    let menuItems = [
        (icon: "house", title: "首页"),
        (icon: "chart.bar", title: "行情"),
        (icon: "gamecontroller", title: "模拟")
    ]

    // 底部菜单对应的 UITest 定位标识（与 KlineUITests 冒烟用例约定一致）
    private let tabIDs = ["tab.home", "tab.market", "tab.simulation"]

    private var detailItem: MetaItem? { detailRouter.item }

    /// 悬浮按钮是否启用：普通 K 线页跟随 K 线设置开关（默认关闭）；训练态强制常驻开启、不可关闭
    private var isAccessoryEnabled: Bool {
        chartConfig.showFloatingAccessory || trainingMeta != nil
    }

    /// 悬浮按钮当前是否应显示：悬浮按钮已启用
    /// + 详情页打开 + 快捷交易面板没开 + K 线详情页无弹窗
    /// + K 线详情页首屏已加载完成（加载中不显示，避免页面还在转圈时按钮先露面）。
    /// 联动多图光标自动移动另有 hidesDuringCursorAutoMove() modifier 处理，不在此聚合
    private var isButtonVisible: Bool {
        isAccessoryEnabled
            && !isAccessoryPanelPresented && !trainingCondRouter.isPresented
            && !accessoryPopupActive
            && accessoryDetailLoaded
            && !(trainingMeta != nil && trainingFinished && !trainingFinishedDismissed)
    }

    var body: some View {
        ZStack {
            // 主内容区 + 底部导航栏：VStack 自主控制布局（不用 safeAreaInset——
            // 实测其槽位内容上的 ignoresSafeArea 不生效，背景无法铺满屏幕底部区域）。
            // VStack 整体 ignoresSafeArea(edges:.bottom) 使底栏背景直达物理屏幕底边；
            // mainContentView 高度自动扣除底栏，结构上不可能遮挡。
            // 导航栏不保留 home indicator 安全区垫高（用户要求所有机型与 mini4 形态一致、
            // 均一行高度贴底，系统指示条绘制在按钮行上层）
            VStack(spacing: 0) {
                // 防御（窄屏适配）：页面固有最小宽可能超过物理屏宽（实测行情 ~512pt、
                // 模拟 ~1022pt，而 iPhone 11 竖屏仅 414pt），固有宽一旦向外传播会把
                // 本 VStack 连同根 ZStack 整体撑宽，居中后整屏左移，底部 Tab 栏
                // （maxWidth .infinity 四等分按钮）随之越出物理屏幕（实测 tab.home x=-49）。
                // 处理：包一层 GeometryReader + 固定 frame 钳制——GeometryReader 只向外
                // 报告提议尺寸、不透传子视图固有宽，页面溢出被隔离在页面内部；外层固定
                // frame 钉成可用区域的精确尺寸，内层保留 maxWidth/maxHeight infinity
                // 维持原有「撑满可用区域」语义。GeometryReader 默认 topLeading 对齐，
                // 但内容与 geo 同尺寸、不产生位移；底部 ignoresSafeArea 行为不变。
                GeometryReader { geo in
                    mainContentView
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .frame(width: geo.size.width, height: geo.size.height)
                        // 全局页面底色：所有页面共用同一语义背景（未自设背景的页面不再
                        // 落到系统窗口的纯黑/纯白，日间与夜间都保持统一层次）
                        .background(AppColors.pageBackground)
                        // 紧凑宽度单一事实来源：把根层实测可用宽注入环境，
                        // 首页/模拟/布局编辑器预览内的 AdaptiveStack 与 widget 共用
                        .environment(\.klineAvailableWidth, geo.size.width)
                }

                bottomMenuBar
                    // 实测底栏高度（含 1pt 分隔线）供悬浮按钮避让；底栏高度由内容决定，
                    // 上报值只写入 @State、不参与布局，故不会引起布局循环
                    .background(
                        GeometryReader { g in
                            Color.clear.preference(key: BottomBarHeightKey.self, value: g.size.height)
                        }
                    )
            }
            .ignoresSafeArea(edges: .bottom)

            // 全屏 K 线详情（覆盖整个屏幕，含底部栏）
            if let item = detailItem {
                KlineDetailView(item: item,
                                onOpenQuickPanel: {
                                    withAnimation(.easeOut(duration: 0.2)) { isAccessoryPanelPresented = true }
                                }) {
                    DetailRouter.shared.close()
                }
                .transition(.opacity.animation(.easeInOut(duration: 0.2)))
            }

            // 全屏布局编辑器（覆盖整个屏幕，含底部栏）：
            // 挂在根 ZStack 而非首页内部——首页在 VStack 里只占底栏以上的区域，
            // 页面内 overlay 永远盖不住底部导航栏（用户要求编辑器全屏）。
            // 防御（窄屏适配）：编辑器固有宽实测 ~459pt，超过 iPhone 11 竖屏 414pt，
            // 作为根 ZStack 直接子视图同样会撑宽根容器、拖歪 Tab 栏几何；与
            // mainContentView 一样包 GeometryReader + 固定 frame 钳制，只向外报告
            // 提议尺寸。编辑器内部自带 ignoresSafeArea（背景 + 底部边缘），
            // 全屏覆盖能力不受此钳制影响。
            if layoutEditorRouter.isPresented {
                GeometryReader { geo in
                    PageLayoutEditorView(page: layoutEditorRouter.page) {
                        layoutEditorRouter.isPresented = false
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .frame(width: geo.size.width, height: geo.size.height)
                    // 编辑器盖在根 ZStack 上、不在 mainContentView 子树内，
                    // 需单独注入实测宽：编辑器的全屏预览（PageLayoutRenderer）据此竖排
                    .environment(\.klineAvailableWidth, geo.size.width)
                }
                .transition(.opacity.animation(.easeInOut(duration: 0.2)))
            }

            // 全屏训练 K 线页（覆盖整个屏幕，含底部栏）：压在同层最后，保证在最上层；
            // trainer.close() 会置 meta = nil，页面随之消失
            if let meta = trainingMeta {
                KlineDetailView(item: meta, isTraining: true,
                                onOpenQuickPanel: {
                                    withAnimation(.easeOut(duration: 0.2)) { isAccessoryPanelPresented = true }
                                },
                                onClose: { TrainingSessionController.shared.close() })
                    .transition(.opacity)
            }

            // 训练推进到最新 K 线：居中卡片提示「训练结束」（双盲同样提示，不暴露标的与日期）
            if trainingMeta != nil, trainingFinished, !trainingFinishedDismissed {
                TrainingFinishedOverlay {
                    trainingFinishedDismissed = true
                }
                .transition(.opacity)
            }
        }
        .onAppear {
            // 训练态若在根视图出现前已建立（如从后台恢复/快速点击），补一次初始同步，避免漏收 $meta 首值
            trainingMeta = TrainingSessionController.shared.meta
            // App 启动即实例化行情行缓存，触发行情数值预热（无需等行情页首次打开）
            _ = MarketRowCache.shared
            MarketRowCache.shared.prewarmMarketData()
            // 主库若已就绪，立即趁启动进度条阶段后台预热指标磁盘缓存/模板定义
            if DatabaseManager.shared.isLoaded { KlineApp.StartupIndicatorPrewarm.start() }
        }
        .onReceive(DatabaseManager.shared.$isLoaded) { loaded in
            // 数据库就绪即预热（直接透传就绪标志，不依赖内部再读 db.isLoaded）
            MarketRowCache.shared.prewarmMarketData(isLoaded: loaded)
            if loaded { KlineApp.StartupIndicatorPrewarm.start() }
        }
        // 底栏高度实测值回填（0 是首帧的占位值，不覆盖）
        .onPreferenceChange(BottomBarHeightKey.self) { h in
            if h > 0 { bottomBarHeight = h }
        }
        // 训练激活即清掉普通详情页，避免两个全屏页叠加
        .onChange(of: trainingMeta) { newValue in
            if newValue != nil { DetailRouter.shared.close() }
            trainingFinishedDismissed = false
        }
        // 只订阅低频的「训练标的」和悬浮按钮可见性标志；高频发布（训练日推进 / 转圈命令 /
        // 手势占用等）不会触发根视图重算，训练态悬浮按钮操作响应保持跟手
        .onReceive(TrainingSessionController.shared.$meta) { trainingMeta = $0 }
        .onReceive(TrainingSessionController.shared.$isFinished) { finished in
            trainingFinished = finished
            if !finished { trainingFinishedDismissed = false }
        }
        .onReceive(FloatingAccessoryCoordinator.shared.$isDetailViewPopupActive) { accessoryPopupActive = $0 }
        .onReceive(FloatingAccessoryCoordinator.shared.$isDetailViewLoaded) { accessoryDetailLoaded = $0 }
        // 全局禁用键盘避让：键盘弹出/缩小/收起全程不参与本页布局，
        // 导航栏与页面位置恒定；搜索栏均锚定在页面顶部无需腾空间；
        // 需要避让的公式编辑器走 fullScreenCover 独立呈现图层，不受此全局设置影响
        .ignoresSafeArea(.keyboard)
        .overlay(
            // 全屏覆盖层
            Group {
                if isProfilePresented {
                    ProfileDetailView(isPresented: $isProfilePresented)
                        .transition(.opacity)
                }
                if isTestPresented {
                    ProfileView(isPresented: $isTestPresented)
                        .transition(.opacity)
                }
            }
        )
        // 悬浮按钮（仿辅助触控，两个）与快捷面板：**只在 K 线详情页打开时显示**。
        // K 线详情页是根视图的全屏 overlay（detailItem != nil），自选/行情列表页不再显示按钮。
        // KlineDetailView 内任何弹窗（设置/搜索/编辑器/confirmationDialog/钻取）都会通过 coordinator
        // 的 isDetailViewPopupActive 推送出来，此处统一隐藏按钮；弹窗全部关闭后自动恢复。
        // 首屏加载期间同样不显示（isDetailViewLoaded 由 KlineDetailView 加载完成后锁存推送），
        // 避免页面还在转圈 / 白屏时按钮先出现。
        // 联动多图光标自动移动期间同样自动隐藏（hidesDuringCursorAutoMove）
        .overlay(
            Group {
                // 普通 K 线页仅开启「悬浮按钮」设置时创建；训练态强制常驻开启（不可关闭）
                if (detailItem != nil || trainingMeta != nil), isAccessoryEnabled {
                    // 新按钮（转圈驱动光标）：点击 B' 让被驱动那一格的窗口朝更新方向平移一根（内部走协调对象命令，
                    // 不需要外层注入 action）；面板呈现期间同样隐藏，否则它会压在面板的全屏遮罩之上
                    // 详情页/训练页为全屏覆盖（已盖住底部导航栏），不再避让底栏；
                    // 默认落位才能是真·屏幕右下角
                    FloatingAccessoryWheel(bottomClearance: 0)
                        .opacity(isButtonVisible ? 1 : 0)
                        .allowsHitTesting(isButtonVisible)
                        .hidesDuringCursorAutoMove()
                }
                if isAccessoryPanelPresented {
                    FloatingAccessoryPanel {
                        withAnimation(.easeOut(duration: 0.2)) { isAccessoryPanelPresented = false }
                    }
                    .transition(.opacity)
                }
            }
        )
        // 异形屏横屏适配（全 App 唯一一处）：仅刘海侧保留安全区 inset，
        // 另一侧贴紧物理屏幕边缘。行情/自选表格、K线页、底部导航栏、各覆盖层
        // 全部继承此根布局安全区；页面内禁止重复叠加（二次外扩会越过物理边缘）。
        .notchSideOnlySafeArea()
        // 隐藏系统状态栏：Info.plist 已用 UIStatusBarHidden +
        // UIViewControllerBasedStatusBarAppearance=false 做 app 级配置（主手段，全机型/全版本一致），
        // 这里在根视图再叠一层 SwiftUI 声明，防止某代系统上 app 级配置被宿主控制器覆盖
        .statusBarHidden(true)
        // 主题：nil = 跟随系统；.light/.dark = 强制该外观。挂在根视图上，
        // 主内容区、底部栏、K 线全屏页、个人中心等所有覆盖层一并实时跟随
        .preferredColorScheme(themeStore.theme.colorScheme)
        // 训练设置窗浮层（居中卡片 + 遮罩）：挂在根层最上方，可盖住底部导航栏
        .trainingSetupSheet(isPresented: $trainingSetupRouter.isPresented)
        // 训练条件单 / 预警记录页（训练态浮层）：挂在最上层，盖住底部导航栏
        .trainingCondSheet(isPresented: $trainingCondRouter.isPresented)
    }

    // MARK: - 底部导航栏（VStack 底部固定段）
    // 高度 = 分隔线1pt + 按钮行（上图下字，图标20 + 文字11，约46pt），
    // 所有机型一致、按钮行直接贴物理屏幕底边。
    // 不做 home indicator 安全区垫高（用户要求与 mini4 形态统一，指示条绘制在按钮上层）；
    // 背景由外层 VStack 的 ignoresSafeArea(edges:.bottom) 铺到物理屏幕底边
    private var bottomMenuBar: some View {
        VStack(spacing: 0) {
            // 顶部分隔线（使用负offset往上挪）
            AppColors.separator
                .frame(height: 1)
                .offset(y: -2)
            // 菜单按钮（上图下字：图标在上、文字在下）
            HStack {
                ForEach(0..<menuItems.count, id: \.self) { index in
                    Button(action: {
                        handleTabTap(index: index)
                    }) {
                        VStack(spacing: 2) {
                            Image(systemName: menuItems[index].icon)
                                .font(.system(size: 20))
                            Text(menuItems[index].title)
                                .font(.system(size: 11))
                        }
                        .foregroundColor(selectedTab == index ? AppColors.accent : AppColors.textSecondary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6)
                    }
                    .accessibilityIdentifier(tabIDs[index])
                }
            }
        }
        .background(AppColors.sidebarBackground)
    }

    // MARK: - 处理菜单按钮点击
    private func handleTabTap(index: Int) {
        if index == 0 && selectedTab == 0 {
            // 点击的是主页按钮，且当前已经在主页
            let now = Date()
            let currentLastTime = lastHomeTapTime
            if let lastTime = currentLastTime, now.timeIntervalSince(lastTime) < doubleTapInterval {
                // 双击：打开搜索页面
                isSearching = true
                lastHomeTapTime = nil
            } else {
                // 第一次点击
                lastHomeTapTime = now
                // 延迟清除记录
                DispatchQueue.main.asyncAfter(deadline: .now() + doubleTapInterval) {
                    if self.lastHomeTapTime == now {
                        self.lastHomeTapTime = nil
                    }
                }
            }
        } else if index == 2 && selectedTab == 2 {
            // 点击的是模拟按钮，且当前已经在模拟页面
            let now = Date()
            let currentLastTime = lastSimulateTapTime
            if let lastTime = currentLastTime, now.timeIntervalSince(lastTime) < doubleTapInterval {
                // 双击：打开测试页面
                isTestPresented = true
                lastSimulateTapTime = nil
            } else {
                // 第一次点击
                lastSimulateTapTime = now
                // 延迟清除记录
                DispatchQueue.main.asyncAfter(deadline: .now() + doubleTapInterval) {
                    if self.lastSimulateTapTime == now {
                        self.lastSimulateTapTime = nil
                    }
                }
            }
        } else {
            // 点击其他按钮
            selectedTab = index
            lastHomeTapTime = nil
            lastSimulateTapTime = nil
        }
    }

    // MARK: - 主内容视图切换
    @ViewBuilder
    private var mainContentView: some View {
        switch selectedTab {
        case 0:
            HomeView(isSearching: $isSearching, isProfilePresented: $isProfilePresented, selectedTab: $selectedTab)
        case 1:
            MarketView()
        case 2:
            SimulationView()
        default:
            HomeView(isSearching: $isSearching, isProfilePresented: $isProfilePresented, selectedTab: $selectedTab)
        }
    }
}

// MARK: - 底部导航栏高度上报

/// 回传底部导航栏实际渲染高度（悬浮按钮据此避开 Tab 命中区）
struct BottomBarHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = nextValue()
    }
}

// MARK: - 训练结束提示

/// 训练推进到最新 K 线（达到该标的最新库日期）时的结束提示（居中卡片 + 半透明遮罩）。
/// 用自定义覆盖层而非系统 alert：避免与详情页既有的试算/草稿 alert 互相抢占。
/// 双盲训练同样只展示中性文案与统计，不暴露标的名称、代码与具体日期。
private struct TrainingFinishedOverlay: View {
    let onDismiss: () -> Void

    @ObservedObject private var training = TrainingSessionController.shared

    var body: some View {
        GeometryReader { geo in
            ZStack {
                Color.black.opacity(0.35)
                    .ignoresSafeArea()
                    .contentShape(Rectangle())
                    .onTapGesture { onDismiss() }

                VStack(spacing: 12) {
                    Image(systemName: "flag.checkered")
                        .font(.system(size: 28, weight: .semibold))
                        .foregroundColor(AppColors.accent)
                    Text("训练结束")
                        .font(.system(size: 17, weight: .bold))
                        .foregroundColor(AppColors.textPrimary)
                    Text(training.isBlind
                         ? "\(training.blindTitle)已推进到最新 K 线，本次训练完成"
                         : "已推进到最新 K 线，本次训练完成")
                        .font(.system(size: 13))
                        .foregroundColor(AppColors.textSecondary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)

                    let stats = training.rangeStats
                    HStack(spacing: 12) {
                        statItem("成交", "\(stats.trades) 笔")
                        statItem("区间涨跌", String(format: "%+.2f%%", stats.change))
                        statItem("持仓收益", String(format: "%+.2f%%", stats.pnl))
                    }
                    .padding(.top, 2)

                    Button {
                        onDismiss()
                    } label: {
                        Text("继续查看")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundColor(Color.white)
                            .frame(maxWidth: .infinity)
                            .frame(height: 42)
                            .background(RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .fill(AppColors.accent))
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("training.finished.dismiss")
                    .padding(.top, 4)
                }
                .padding(20)
                .frame(maxWidth: 320)
                .background(AppColors.cardBackground)
                .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                .shadow(color: Color.black.opacity(0.25), radius: 24, y: 8)
                .padding(.horizontal, 24)
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
    }

    private func statItem(_ title: String, _ value: String) -> some View {
        VStack(spacing: 3) {
            Text(value)
                .font(.system(size: 14, weight: .bold))
                .foregroundColor(AppColors.textPrimary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
            Text(title)
                .font(.system(size: 10))
                .foregroundColor(AppColors.textSecondary)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity)
    }
}

#Preview {
    ContentView()
}