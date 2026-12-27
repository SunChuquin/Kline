//
//  ProfileDetailView.swift
//  Kline
//
//  Created by 孙楚昆 on 2026/6/24.
//
//  个人中心 = 桌面级双栏设置面板：
//    Header  ：返回 + 标题
//    Sidebar ：左侧分类导航（账户 / 主题外观 / 页面布局 / 公式与策略 / 数据与同步 / 调试工具）
//    Content ：右侧当前分类的设置内容，独立滚动
//    Footer  ：即时生效提示 + 当前构建号
//  左导航只切换右侧内容，不重建整个页面；所有原有功能入口与浮层逻辑保持不变。
//

import SwiftUI

struct ProfileDetailView: View {
    @Binding var isPresented: Bool

    // MARK: - 左侧分类导航

    /// 个人中心的分类分域（顺序即左导航展示顺序）
    private enum Category: String, CaseIterable, Identifiable {
        case account
        case appearance
        case layout
        case formula
        case sync
        case debug

        var id: String { rawValue }

        var title: String {
            switch self {
            case .account:    return "账户"
            case .appearance: return "主题外观"
            case .layout:     return "页面布局"
            case .formula:    return "公式与策略"
            case .sync:       return "数据与同步"
            case .debug:      return "调试工具"
            }
        }

        /// 右侧内容区标题下的一句话说明
        var subtitle: String {
            switch self {
            case .account:    return "账户信息与当前构建"
            case .appearance: return "日间 / 夜间 / 跟随系统"
            case .layout:     return "页面布局固定为方案 B，可微调页面配置"
            case .formula:    return "技术指标、选股指标与交易策略"
            case .sync:       return "本地服务、版本更新、行情主库与局域网联机同步"
            case .debug:      return "调试日志、引擎实验室与行情卡片样张"
            }
        }

        var icon: String {
            switch self {
            case .account:    return "person.crop.circle"
            case .appearance: return "circle.lefthalf.filled"
            case .layout:     return "rectangle.split.3x1"
            case .formula:    return "function"
            case .sync:       return "arrow.triangle.2.circlepath"
            case .debug:      return "hammer"
            }
        }
    }

    /// 当前选中的分类
    @State private var selectedCategory: Category = .account

    /// 主题选择弹窗开合（弹窗本身在页面容器层呈现，避免被 ScrollView 裁剪）
    @State private var showThemePanel = false
    /// 公式管理中心页（全屏 overlay）开合
    @State private var showFormulaCenter = false
    /// 布局编辑器（全屏 overlay）开合
    @State private var showLayoutEditor = false
    /// Python 引擎实验室（Phase-0 调试页；引擎不进 IPA，按需下载加载，不点不动作）
    @State private var showPythonLab = false
    /// 通达信数据生成耗时测试（首次生成 / 增量更新）
    @State private var showTdxParserBench = false
    /// 行情指数卡片样张（临时视觉验收页；接入真实数据后移除）
    @State private var showIndexCardGallery = false
    /// 启动预热档位选择弹窗开合（统一单选弹窗 SelectionPopover）
    @State private var showPrewarmLevelPanel = false
    /// 数据截止日期选择面板开合
    @State private var showCutoffDatePanel = false
    /// 日期选择器当前选中值（确认后才写入全局截止日）
    @State private var cutoffPickerDate = Date()
    /// 全局数据截止日期（行情缓存卡片内选择/清除）
    @ObservedObject private var dataCutoff = DataCutoffStore.shared
    /// 配置云同步（CNB 独立分支，五模式）
    @ObservedObject private var configCloud = ConfigCloudSync.shared
    /// 联机同步（局域网设备间同步，全屏 overlay）
    @State private var showLANSync = false
    @ObservedObject private var themeStore = KlineThemeStore.shared
    /// 行情行缓存（「启动预热全市场行情」持久开关绑定）
    @ObservedObject private var marketRows = MarketRowCache.shared
    /// 调试日志写入开关（持久化，默认关闭）
    @ObservedObject private var debugLogConfig = DebugLogConfigStore.shared
    /// 启动性能对比开关（持久化，默认全部开启）
    @ObservedObject private var debugPerfConfig = DebugPerfConfigStore.shared

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()

            // 双栏主体：左侧分类导航固定宽，右侧内容独立滚动
            GeometryReader { geo in
                HStack(spacing: 0) {
                    sidebar(width: sidebarWidth(for: geo.size.width))
                    Divider()
                    content
                }
            }

            Divider()
            footer
        }
        // 内容延伸到物理屏幕底边 + 背景铺满（否则 2018 等机型底部 20pt 露出下层导航栏）
        .background(AppColors.pageBackground.ignoresSafeArea())
        .ignoresSafeArea(.container, edges: .bottom)
        // 容器层浮层：居中显示主题选择弹窗（与行情表设置的字段筛选弹窗同做法，
        // 放在页面根而非行内，避免被 ScrollView 裁剪）
        .overlay {
            if showThemePanel {
                DismissibleOverlayCard(onDismiss: {
                    withAnimation(.easeOut(duration: 0.15)) { showThemePanel = false }
                }) {
                    KlineThemeOptionsPanel(theme: $themeStore.theme,
                                           onClose: { showThemePanel = false })
                }
            }
            // 公式管理中心：全屏页面（铺满，无遮罩），关闭走页内「返回」
            if showFormulaCenter {
                ZStack {
                    FormulaCenterView(initialKind: .tech, onClose: { showFormulaCenter = false })
                }
                .transition(.opacity)
                .zIndex(1000)
            }
            // 布局编辑器：全屏页面（铺满，无遮罩），关闭走页内「返回」
            if showLayoutEditor {
                ZStack { PageLayoutEditorView(onClose: { showLayoutEditor = false }) }
                    .transition(.opacity)
                    .zIndex(1000)
            }
            // Python 引擎实验室：全屏页面（铺满，无遮罩），关闭走页内「返回」
            if showPythonLab {
                ZStack { PythonEngineLabView(onClose: { showPythonLab = false }) }
                    .transition(.opacity)
                    .zIndex(1000)
            }
            // 通达信数据生成耗时测试：全屏页面（铺满，无遮罩），关闭走页内「返回」
            if showTdxParserBench {
                ZStack { TdxParserBenchView(onClose: { showTdxParserBench = false }) }
                    .transition(.opacity)
                    .zIndex(1000)
            }
            // 联机同步：全屏页面（铺满，无遮罩），关闭走页内「返回」
            if showLANSync {
                ZStack { LANSyncView(onClose: { showLANSync = false }) }
                    .transition(.opacity)
                    .zIndex(1000)
            }
            // 行情卡片样张：临时视觉验收页（模拟数据）
            if showIndexCardGallery {
                ZStack { MarketIndexCardGalleryView(onClose: { showIndexCardGallery = false }) }
                    .transition(.opacity)
                    .zIndex(1000)
            }
            // 启动预热档位：统一单选弹窗（自带遮罩），放在页面根避免被 ScrollView 裁剪
            if showPrewarmLevelPanel {
                SelectionPopover(
                    title: "选择预热档位",
                    items: MarketPrewarmLevel.allCases,
                    selection: marketRows.prewarmLevel,
                    titleFor: { $0.title },
                    subtitleFor: { prewarmLevelSubtitle($0) },
                    onSelect: { level in
                        DebugLogger.shared.log("[settings] 启动预热档位选择: \(level.rawValue)")
                        guard marketRows.prewarmLevel != level else { return }
                        marketRows.prewarmLevel = level
                    },
                    onClose: {
                        withAnimation(.easeOut(duration: 0.15)) { showPrewarmLevelPanel = false }
                    }
                )
                .transition(.opacity)
                .zIndex(1001)
            }
            // 数据截止日期选择面板（自绘卡片，避免被 ScrollView 裁剪）
            if showCutoffDatePanel {
                DismissibleOverlayCard(onDismiss: {
                    withAnimation(.easeOut(duration: 0.15)) { showCutoffDatePanel = false }
                }) {
                    cutoffDatePanel
                }
                .transition(.opacity)
                .zIndex(1001)
            }
        }
        // 浮层互斥：任一打开时关掉其余（iOS 15 的 onChange 为单参数闭包）
        .onChange(of: showThemePanel) { newValue in
            if newValue { showFormulaCenter = false; showLayoutEditor = false }
        }
        .onChange(of: showFormulaCenter) { newValue in
            if newValue { showThemePanel = false; showLayoutEditor = false }
        }
        .onChange(of: showLayoutEditor) { newValue in
            if newValue { showThemePanel = false; showFormulaCenter = false }
        }
    }

    // MARK: - 顶部栏

    private var header: some View {
        HStack(spacing: 4) {
            // 返回按钮：保持原有「关闭个人中心」行为
            Button(action: {
                isPresented = false
            }) {
                Image(systemName: "chevron.left")
                    .font(.system(size: 20, weight: .semibold))
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("返回")
            .accessibilityIdentifier("profile.close")

            VStack(alignment: .leading, spacing: 1) {
                Text("个人中心")
                    .font(.system(size: 20, weight: .bold))
                Text("设置")
                    .font(.system(size: 11))
                    .foregroundColor(AppColors.textSecondary)
            }

            Spacer(minLength: 0)
        }
        .padding(.leading, 4)
        .padding(.trailing, 16)
        .frame(height: 56)
        .background(AppColors.pageBackground)
    }

    // MARK: - 左侧分类导航

    /// 侧栏宽度：随可用宽自适应（iPhone 竖屏 132pt，iPad 约 200~240pt）
    private func sidebarWidth(for totalWidth: CGFloat) -> CGFloat {
        min(240, max(132, totalWidth * 0.26))
    }

    private func sidebar(width: CGFloat) -> some View {
        PageSidebar(width: width, background: AppColors.sidebarBackground) {
            VStack(spacing: 4) {
                ForEach(Category.allCases) { category in
                    sidebarItem(category)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 12)
        }
    }

    /// 单个分类项：图标 + 名称，选中态用主题色文字 + 淡色圆角底
    private func sidebarItem(_ category: Category) -> some View {
        SidebarRow(icon: category.icon,
                   title: category.title,
                   isSelected: selectedCategory == category,
                   height: 44,
                   horizontalPadding: 10,
                   cornerRadius: 10,
                   spacing: 10,
                   iconSize: 16,
                   iconWeight: .medium,
                   iconWidth: 22,
                   fontSize: 14,
                   unselectedWeight: .regular,
                   selectedWeight: .semibold,
                   selectedBackground: AppColors.selectedBackground,
                   selectedTitleColor: AppColors.accent,
                   unselectedTitleColor: AppColors.textPrimary,
                   selectedIconColor: AppColors.accent,
                   unselectedIconColor: AppColors.textPrimary,
                   minimumScaleFactor: 0.8,
                   accessibilityIdentifier: "profile.category.\(category.rawValue)",
                   action: {
            withAnimation(.easeOut(duration: 0.15)) { selectedCategory = category }
        })
    }

    // MARK: - 右侧内容

    private var content: some View {
        ScrollView(.vertical, showsIndicators: true) {
            VStack(alignment: .leading, spacing: 20) {
                // 分类标题 + 说明（对齐桌面设置面板的内容区标题）
                VStack(alignment: .leading, spacing: 3) {
                    Text(selectedCategory.title)
                        .font(.system(size: 22, weight: .bold))
                    Text(selectedCategory.subtitle)
                        .font(.system(size: 12))
                        .foregroundColor(AppColors.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                categoryContent
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(AppColors.pageBackground)
    }

    @ViewBuilder
    private var categoryContent: some View {
        switch selectedCategory {
        case .account:    accountSection
        case .appearance: appearanceSection
        case .layout:     layoutSection
        case .formula:    formulaSection
        case .sync:       syncSection
        case .debug:      debugSection
        }
    }

    // MARK: - 分类内容

    /// 账户：头像 / 用户名 / ID（保留原占位信息）
    private var accountSection: some View {
        settingsCard("账户信息") {
            VStack(spacing: 10) {
                Image(systemName: "person.circle.fill")
                    .font(.system(size: 84))
                    .foregroundColor(AppColors.accent)
                Text("用户名")
                    .font(.system(size: 20, weight: .semibold))
                Text("ID: 123456")
                    .font(.system(size: 13))
                    .foregroundColor(AppColors.textSecondary)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 28)
        }
    }

    /// 主题外观：Kline 显示主题
    private var appearanceSection: some View {
        settingsCard("显示") {
            settingRow { KlineThemeSettingRow(isOpen: $showThemePanel) }
        }
    }

    /// 页面布局：统一方案 B，仅保留布局编辑器入口
    private var layoutSection: some View {
        settingsCard("自定义") {
            settingRow { LayoutEditorSettingRow { showLayoutEditor = true } }
        }
    }

    /// 公式与策略：公式管理中心入口
    private var formulaSection: some View {
        settingsCard("公式") {
            settingRow { FormulaCenterSettingRow { showFormulaCenter = true } }
        }
    }

    /// 数据与同步：行情缓存（启动预热开关）/ 本地更新（含主库与指标缓存更新）/ 联机同步
    private var syncSection: some View {
        VStack(alignment: .leading, spacing: 24) {
            // 启动全市场行情行预热（持久化，默认关闭）：关闭时进入行情/自选页按需加载；
            // 开启后可按档位选择预热范围（切换档位立即补跑新增范围，降档不清已缓存）
            settingsCard("行情缓存") {
                SettingsToggleRow(title: "启动预热全市场行情",
                                  subtitle: "开启后 App 启动即按所选档位在后台预热行情；关闭则进入行情/自选页时按需加载，减少启动卡顿",
                                  isOn: $marketRows.prewarmOnLaunch,
                                  minHeight: 64,
                                  horizontalPadding: 16,
                                  verticalPadding: 12,
                                  titleFontSize: 16,
                                  subtitleFontSize: 12,
                                  accessibilityIdentifier: "profile.marketPrewarm.toggle")
                if marketRows.prewarmOnLaunch {
                    insetDivider
                    SettingsSelectionRow(title: "预热档位",
                                         value: marketRows.prewarmLevel.title,
                                         minHeight: 52,
                                         horizontalPadding: 16,
                                         titleFontSize: 16,
                                         valueFontSize: 14,
                                         accessibilityIdentifier: "profile.marketPrewarm.level") {
                        showPrewarmLevelPanel = true
                    }
                    insetDivider
                    SettingsHintRow(text: "当前范围：" + prewarmLevelSubtitle(marketRows.prewarmLevel))
                        .padding(.horizontal, 16)
                        .padding(.bottom, 6)
                }
                insetDivider
                SettingsSelectionRow(title: "数据截止日期",
                                     value: DataCutoffStore.displayText(dataCutoff.cutoffDate),
                                     minHeight: 52,
                                     horizontalPadding: 16,
                                     titleFontSize: 16,
                                     valueFontSize: 14,
                                     accessibilityIdentifier: "profile.dataCutoff.select") {
                    cutoffPickerDate = dataCutoff.cutoffDate.flatMap(DataCutoffStore.date(from:)) ?? Date()
                    showCutoffDatePanel = true
                }
                insetDivider
                SettingsStatusRow(title: "清除日期（恢复最新日期）",
                                  enabled: dataCutoff.cutoffDate != nil,
                                  titleFontSize: 16,
                                  horizontalPadding: 16,
                                  action: { dataCutoff.setCutoff(nil) }) {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 18))
                        .foregroundColor(dataCutoff.cutoffDate == nil ? AppColors.textTertiary : AppColors.statusError)
                }
                .accessibilityIdentifier("profile.dataCutoff.clear")
                insetDivider
                SettingsHintRow(text: dataCutoff.cutoffDate == nil
                                ? "当前显示最新数据；选择历史日期后隐藏该日期之后的未来行情、图表与账户数据"
                                : "已隐藏 \(DataCutoffStore.displayText(dataCutoff.cutoffDate)) 之后的行情表格、标的图表与账户数据")
                    .padding(.horizontal, 16)
                    .padding(.bottom, 6)
            }

            LocalUpdateView()

            configCloudCard

            settingsCard("局域网") {
                linkRow("联机同步", identifier: "profile.lansync.entry") { showLANSync = true }
            }
        }
    }

    /// 配置云同步（CNB 独立分支）：令牌状态 + 五模式操作（上传/下载/合并/同步/自动）
    private var configCloudCard: some View {
        settingsCard("配置云同步（CNB）") {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 4) {
                    Image(systemName: configCloud.tokenReady ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                        .font(.system(size: 11))
                        .foregroundColor(configCloud.tokenReady ? AppColors.statusSuccess : AppColors.statusWarning)
                    Text(configCloud.tokenSummary)
                        .font(.system(size: 11))
                        .foregroundColor(AppColors.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 16)
                .padding(.top, 10)
                .padding(.bottom, 4)

                SettingsHintRow(text: configCloud.lastBaseSummary)
                    .padding(.horizontal, 16)

                if let err = configCloud.lastError {
                    HStack(spacing: 4) {
                        Image(systemName: "xmark.octagon.fill")
                            .font(.system(size: 11))
                        Text(err)
                            .font(.system(size: 11))
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 0)
                    }
                    .foregroundColor(AppColors.statusError)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 4)
                }

                SettingsHintRow(text: configCloud.lastStatus)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 2)

                insetDivider
                ForEach(ConfigCloudSyncMode.allCases) { mode in
                    configCloudModeRow(mode)
                    insetDivider
                }

                SettingsLinkRow(title: "重新检测令牌文件",
                                identifier: "profile.configCloud.refresh",
                                minHeight: 44,
                                horizontalPadding: 16,
                                titleFontSize: 14) {
                    configCloud.refreshEnvironment()
                }

                SettingsHintRow(text: "令牌文件固定为 Documents/\(ConfigCloudConstants.tokenFileName)（支持 `Token: <令牌>` 行）；默认仓库 \(ConfigCloudConstants.defaultRepo) · 分支 \(ConfigCloudConstants.defaultBranch)")
                    .padding(.horizontal, 16)
                    .padding(.bottom, 6)
            }
            .onAppear { configCloud.refreshEnvironment() }
        }
    }

    /// 单个同步模式行：标题 + 说明 + 右侧图标（执行中显示进度圈）
    private func configCloudModeRow(_ mode: ConfigCloudSyncMode) -> some View {
        Button(action: { configCloud.run(mode) }) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(mode.title)
                        .font(.system(size: 16))
                        .foregroundColor(AppColors.textPrimary)
                    Text(mode.subtitle)
                        .font(.system(size: 11))
                        .foregroundColor(AppColors.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 12)
                if configCloud.isBusy && configCloud.runningMode == mode {
                    ProgressView()
                        .scaleEffect(0.8)
                } else {
                    Image(systemName: mode.icon)
                        .font(.system(size: 16))
                        .foregroundColor(configCloud.isBusy ? AppColors.textTertiary : AppColors.accent)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .frame(minHeight: 52)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(configCloud.isBusy)
        .accessibilityIdentifier("profile.configCloud.\(mode.rawValue)")
    }

    /// 数据截止日期选择面板：日期选择 + 确定 / 清除（恢复最新）
    private var cutoffDatePanel: some View {
        let cal = Calendar.current
        let minDate = DataCutoffStore.date(from: 19900101) ?? Date.distantPast
        let maxDate = cal.startOfDay(for: Date())
        let boundDate = min(max(cutoffPickerDate, minDate), maxDate)
        return VStack(alignment: .leading, spacing: 12) {
            Text("选择数据截止日期")
                .font(.system(size: 16, weight: .bold))
                .foregroundColor(AppColors.textPrimary)
            Text("选择后隐藏该日期之后的行情表格、标的图表、账户与交割单数据；清除后恢复最新")
                .font(.system(size: 12))
                .foregroundColor(AppColors.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            DatePicker("", selection: Binding(
                get: { boundDate },
                set: { cutoffPickerDate = $0 }
            ), in: minDate...maxDate, displayedComponents: .date)
            .datePickerStyle(.graphical)
            .labelsHidden()
            .environment(\.locale, Locale(identifier: "zh_CN"))
            HStack(spacing: 10) {
                Button("清除日期（恢复最新）") {
                    dataCutoff.setCutoff(nil)
                    withAnimation(.easeOut(duration: 0.15)) { showCutoffDatePanel = false }
                }
                .buttonStyle(.plain)
                .font(.system(size: 14, weight: .medium))
                .foregroundColor(dataCutoff.cutoffDate == nil ? AppColors.textTertiary : AppColors.statusError)
                .disabled(dataCutoff.cutoffDate == nil)
                Spacer(minLength: 8)
                Button("取消") {
                    withAnimation(.easeOut(duration: 0.15)) { showCutoffDatePanel = false }
                }
                .buttonStyle(.plain)
                .font(.system(size: 14, weight: .medium))
                .foregroundColor(AppColors.textSecondary)
                Button("确定") {
                    dataCutoff.setCutoff(DataCutoffStore.yyyymmdd(from: boundDate))
                    withAnimation(.easeOut(duration: 0.15)) { showCutoffDatePanel = false }
                }
                .buttonStyle(.plain)
                .font(.system(size: 14, weight: .semibold))
                .foregroundColor(AppColors.accent)
            }
        }
        .padding(16)
        .frame(maxWidth: 360)
        // 实心卡片背景（避免透出下方设置列表）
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

    /// 预热档位说明（范围 + 实时数量；与 MarketRowCache.prewarmMetas 同口径）
    private func prewarmLevelSubtitle(_ level: MarketPrewarmLevel) -> String {
        let n = MarketRowCache.prewarmMetas(for: level, allMeta: DatabaseManager.shared.metaList).count
        switch level {
        case .favoritesOnly:
            return "自选全部分组，共 \(n) 只"
        case .favoritesWithIndices:
            return "自选全部分组 + 首页 4 只指数，共 \(n) 只"
        case .mainBoard:
            return "沪深主板全量，共 \(n) 只"
        case .etfIndex:
            return "沪深京指数 + 扩展行情指数，共 \(n) 只"
        case .all:
            return "沪深主板 + 沪深京指数 + 扩展行情指数，共 \(n) 只"
        }
    }

    /// 调试工具：调试日志写入开关 + Python 引擎实验室 + 行情卡片样张（临时）
    private var debugSection: some View {
        VStack(alignment: .leading, spacing: 24) {
            // 调试日志写入开关（持久化，默认关闭）：关闭时 DebugLogger 不做任何写盘操作
            settingsCard("调试日志") {
                SettingsToggleRow(title: "写入调试日志",
                                  subtitle: "默认关闭。开启后才会将运行日志写入 Documents/debug_log.txt 并输出系统日志（供排障取证）；关闭时不做任何日志写操作，避免额外磁盘开销",
                                  isOn: $debugLogConfig.fileLoggingEnabled,
                                  minHeight: 64,
                                  horizontalPadding: 16,
                                  verticalPadding: 12,
                                  titleFontSize: 16,
                                  subtitleFontSize: 12,
                                  accessibilityIdentifier: "profile.debug.fileLogging.toggle")
            }

            // 启动性能对比开关：按项说明默认值，改动后重启 App 对比启动流畅度
            settingsCard("性能对比开关（按项默认值，改动后重启生效）") {
                SettingsToggleRow(title: "链路1 启动预取",
                                  subtitle: "启动时主动预取自选全部分组与全市场预热；关闭后不做主动预取（行情数值不加载）",
                                  isOn: $debugPerfConfig.chain1PrefetchEnabled,
                                  minHeight: 64,
                                  horizontalPadding: 16,
                                  verticalPadding: 12,
                                  titleFontSize: 16,
                                  subtitleFontSize: 12,
                                  accessibilityIdentifier: "profile.debug.perf.chain1.toggle")
                insetDivider
                SettingsToggleRow(title: "链路2 逐行刷新",
                                  subtitle: "每回写一只标的立即触发整页 UI 刷新；关闭后改为每批合并通知一次",
                                  isOn: $debugPerfConfig.chain2RowNotifyEnabled,
                                  minHeight: 64,
                                  horizontalPadding: 16,
                                  verticalPadding: 12,
                                  titleFontSize: 16,
                                  subtitleFontSize: 12,
                                  accessibilityIdentifier: "profile.debug.perf.chain2.toggle")
                insetDivider
                SettingsToggleRow(title: "链路3 Python 快照",
                                  subtitle: "行情字段的 Python 快照计算（含主线程 JSON 编解码）；关闭后跳过计算，数值列显示 -",
                                  isOn: $debugPerfConfig.chain3SnapshotEnabled,
                                  minHeight: 64,
                                  horizontalPadding: 16,
                                  verticalPadding: 12,
                                  titleFontSize: 16,
                                  subtitleFontSize: 12,
                                  accessibilityIdentifier: "profile.debug.perf.chain3.toggle")
                insetDivider
                SettingsToggleRow(title: "链路4 引擎预热",
                                  subtitle: "启动加载引擎并空跑 tdx_eval 预热 + 未就绪首轮预取；关闭后跳过预热，等引擎就绪再首次预取",
                                  isOn: $debugPerfConfig.chain4EngineWarmupEnabled,
                                  minHeight: 64,
                                  horizontalPadding: 16,
                                  verticalPadding: 12,
                                  titleFontSize: 16,
                                  subtitleFontSize: 12,
                                  accessibilityIdentifier: "profile.debug.perf.chain4.toggle")
                insetDivider
                SettingsToggleRow(title: "图表指标预热（默认开启）",
                                  subtitle: "开启：打开图表先算可见窗口+50根快速上屏，再后台全历史替换；关闭：不做预热，打开图表直接一次计算完整历史（首屏更慢，但曲线一开始就最准）",
                                  isOn: $debugPerfConfig.chartWarmupEnabled,
                                  minHeight: 76,
                                  horizontalPadding: 16,
                                  verticalPadding: 12,
                                  titleFontSize: 16,
                                  subtitleFontSize: 12,
                                  accessibilityIdentifier: "profile.debug.perf.chartWarmup.toggle")
            }

            settingsCard("调试入口") {
                linkRow("Python 引擎实验室") { showPythonLab = true }
                insetDivider
                linkRow("通达信数据生成耗时测试", identifier: "profile.tdxParserBench.entry") {
                    showThemePanel = false
                    showFormulaCenter = false
                    showLayoutEditor = false
                    showPythonLab = false
                    showLANSync = false
                    showIndexCardGallery = false
                    showTdxParserBench = true
                }
                insetDivider
                linkRow("行情卡片样张（临时）", identifier: "profile.indexCardGallery.entry") {
                    // 与原实现一致：打开样张前先关掉其它浮层
                    showThemePanel = false
                    showFormulaCenter = false
                    showLayoutEditor = false
                    showPythonLab = false
                    showTdxParserBench = false
                    showLANSync = false
                    showIndexCardGallery = true
                }
            }
        }
    }

    // MARK: - 底部状态栏

    private var footer: some View {
        HStack(spacing: 6) {
            Image(systemName: "checkmark.seal")
                .font(.system(size: 12))
            Text("主题与布局修改即时生效")
                .font(.system(size: 12))
            Spacer(minLength: 12)
            if let build = GitHubUpdateService.currentBuildNumber {
                Text("构建 #\(build)")
                    .font(.system(size: 12, design: .monospaced))
            }
        }
        .foregroundColor(AppColors.textSecondary)
        .padding(.horizontal, 16)
        .frame(height: 40)
        .background(AppColors.sidebarBackground)
    }

    // MARK: - 通用行与卡片

    /// 内容卡片：13pt semibold 灰标题 + secondarySystemBackground 圆角 12 容器
    /// （与「本地更新」卡片组同规格）
    private func settingsCard<Content: View>(_ title: String,
                                             @ViewBuilder content: () -> Content) -> some View {
        SettingsGroupCard(title: title) {
            content()
        }
    }

    /// 设置行容器：左右 16pt、最小行高 48pt（保留各设置行原有的点击区域）
    private func settingRow<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        SettingsRowContainer {
            content()
        }
    }

    /// 卡片内分隔线（左侧缩进 16pt，不画到卡片圆角边缘）
    private var insetDivider: some View {
        SettingsInsetDivider(leadingInset: 16, usesSystemDivider: true)
    }

    /// 整行可点的跳转行（标题 + 右侧 chevron，命中区 48pt）
    /// 标识直接打在 Button 上，保证 UI 测试能按 buttons[...] 命中
    private func linkRow(_ title: String, identifier: String? = nil,
                         action: @escaping () -> Void) -> some View {
        SettingsLinkRow(title: title, identifier: identifier, action: action)
    }
}

#Preview {
    ProfileDetailView(isPresented: .constant(true))
}
