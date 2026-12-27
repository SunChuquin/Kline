//
//  FavoritesLayoutBView.swift
//  Kline
//
//  自选页 B 档布局：分组侧栏 + 表格工作区。
//  regular（≥600，iPad / iPhone 横屏）：左侧 216pt 常驻分组侧栏（一行直达切换分组 /
//  公式分组行内刷新 / 底部新建与管理）+ 右侧工作区 = 分组标题 + 工具条 + 共享表格主体，
//  形态与交互完全不变。
//  紧凑宽（<600，iPhone 竖屏 414pt）：常驻侧栏让整页固有宽 ~475 超出屏宽，收纳为
//  header「分组」抽屉入口（SidebarDrawer，用户选定交互），工作区占满整页；
//  分组行 / 底部新建管理入口与侧栏共用同一份组件，切换 / 刷新 / 新建 / 管理路径不丢。
//  与 A/C/D 同源：同一份 FavoritesPageModel 与 FavoritesTableBody，
//  切布局不丢失当前分组、排序、筛选（都挂在 model / 共享 Store 上）。
//

import SwiftUI

struct FavoritesLayoutBView: View {
    @ObservedObject var model: FavoritesPageModel

    /// 页面可用宽度：由顶层 WidthReader 上报。0 表示尚未上报——
    /// 此时按 regular（侧栏常驻）形态渲染，保证 iPad 首帧与既有 UITest 场景完全一致
    @State private var availableWidth: CGFloat = 0

    /// 紧凑宽度形态（可用宽 < 600）：侧栏折叠为抽屉入口，工作区占满整页
    private var isCompact: Bool {
        CompactWidth.isCompact(availableWidth)
    }

    /// 紧凑态分组抽屉开关（header「分组」入口按钮 toggle）
    @State private var groupDrawerActive = false

    var body: some View {
        // 顶层测宽（WidthReader 只允许在页面顶层包裹，见其文档）
        WidthReader(onChange: { availableWidth = $0 }) {
            Group {
                if isCompact {
                    compactBody
                } else {
                    HStack(spacing: 0) {
                        FavoritesGroupSidebar(model: model)
                        // 侧栏与工作区之间的 1pt 分隔线
                        Rectangle()
                            .fill(AppColors.separator)
                            .frame(width: 1)
                        workspace
                    }
                }
            }
            .coordinateSpace(name: MarketPageCoordinate.name)
            .onChange(of: isCompact) { compact in
                // 旋转跨过 600 阈值（竖屏 ↔ 横屏）：抽屉随紧凑态消失，
                // 复位开关避免转回窄屏时抽屉残留展开
                if !compact { groupDrawerActive = false }
            }
        }
    }

    // MARK: - 紧凑态主体（<600：侧栏收纳为抽屉）

    /// 紧凑态：无侧栏，工作区占满整页；分组收纳进 header 抽屉。
    /// 抽屉 overlay 挂在表格内容区（header 下方）：面板从 header 下缘下拉展开，
    /// 锚点按钮不被遮罩盖住、保持可点（再点一次即收起）
    private var compactBody: some View {
        VStack(spacing: 0) {
            workspaceHeader
            Divider()
            FavoritesTableBody(model: model)
                .overlay {
                    groupDrawer
                }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(AppColors.pageBackground)
    }

    /// 分组抽屉（紧凑态）：行与底部入口照搬常驻侧栏（FavoritesGroupRow /
    /// FavoritesGroupFooterButtons 与侧栏共用同一份结构），分组切换 / 公式组行内
    /// 刷新 / 新建 / 管理四条路径一条不丢
    private var groupDrawer: some View {
        SidebarDrawer(
            isPresented: $groupDrawerActive,
            title: "分组",
            options: model.tabs,
            selection: model.currentGroup,
            onSelect: { g in
                if model.fav.selectedGroupID != g.id { model.fav.selectedGroupID = g.id }
            },
            rowContent: { g, active in
                FavoritesGroupRow(model: model, group: g, active: active)
            },
            footer: {
                FavoritesGroupFooterButtons(model: model)
            },
            preferredWidth: FavoritesGroupSidebar.width(for: model)
        )
    }

    // MARK: - 右侧工作区

    private var workspace: some View {
        VStack(spacing: 0) {
            workspaceHeader
            Divider()
            // 加载态 / 空态 / （吸顶表头 + 列表）由共享表格主体负责
            FavoritesTableBody(model: model)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(AppColors.pageBackground)
    }

    /// 一行标题（当前分组名 + N 只）+ 工具条（表头设置 / 编辑 / 公式分组刷新选股）。
    /// 紧凑态：标题位换成「分组」抽屉入口（图标 + 当前分组名 + 下拉箭头），搜索 / 表头
    /// 设置收成纯图标按钮、间距与内边距收紧——侧栏收纳后工作区 414pt，
    /// 以「全部按钮可见可点、不出屏」为准，风格不大改
    private var workspaceHeader: some View {
        HStack(spacing: isCompact ? 6 : 10) {
            if isCompact {
                groupDrawerAnchor
            } else {
                Text(model.currentGroup.name)
                    .font(.system(size: 16, weight: .bold))
                    .lineLimit(1)
            }
            if model.currentGroup.id == FavoritesStore.comboGroupID {
                Text("\(model.comboStore.combos.count) 个")
                    .font(.system(size: 12))
                    .foregroundColor(AppColors.textSecondary)
                    .fixedSize()
            } else {
                Text("\(model.currentItems.count) 只")
                    .font(.system(size: 12))
                    .foregroundColor(AppColors.textSecondary)
                    .fixedSize()
            }
            Spacer(minLength: isCompact ? 4 : 8)
            if model.currentGroup.id == FavoritesStore.comboGroupID {
                ToolbarIconButton(icon: "plus",
                                  label: "新增标的组合",
                                  style: .accent,
                                  accessibilityIdentifier: "favorites.combo.add") {
                    model.openNewComboEditor()
                }
            } else {
                // 刷新监控标的列表（全局刷新按钮）
                refreshButton
                // 搜索按钮（统一 IconButton）
                iconToolButton("magnifyingglass", label: "搜索") {
                    model.homeSearchActive = true
                }
                if model.currentGroup.kind == .formula {
                    formulaRefreshButton(group: model.currentGroup)
                }
                // 表头设置（统一 IconButton）
                iconToolButton("slider.horizontal.3", label: "表头设置") {
                    model.showColumnPanel = true
                }
                // 编辑态开关：与 A/C/D 档同一按钮（文案「编辑」→「完成」，退出时清空多选）
                FavoritesEditToggleButton(model: model)
            }
        }
        .padding(.horizontal, isCompact ? 12 : 16)
        .frame(height: 46)
        .background(AppColors.pageBackground)
    }

    /// 紧凑态「分组」抽屉入口（锚点）：侧栏图标 + 当前分组名 + 下拉箭头。
    /// 分组名加粗并承载 favorites.title 无障碍标识（紧凑态侧栏标题消失，标识移到这里；
    /// 探针用例按 staticTexts 查询，故用 onTapGesture 而非 Button——Button 会把
    /// 内部 Text 合并成按钮元素导致查询落空）
    private var groupDrawerAnchor: some View {
        CompactDrawerAnchor(title: model.currentGroup.name,
                            spacing: 4,
                            titleAccessibilityIdentifier: "favorites.title",
                            usesButton: false) {
            groupDrawerActive.toggle()
        }
    }

    /// 刷新按钮（统一 IconButton）
    private var refreshButton: some View {
        FavoritesRefreshButton(model: model)
    }

    /// 工具条胶囊按钮（文字 + 图标）：外观 28pt，命中区纵向补到 44pt
    /// 通用图标工具按钮：统一 IconButton
    private func iconToolButton(_ systemName: String, label: String,
                                style: ToolbarIconButton.Style = .normal,
                                action: @escaping () -> Void) -> some View {
        ToolbarIconButton(icon: systemName, label: label, style: style, action: action)
    }

    /// 公式分组的「刷新选股」：统一 IconButton，刷新中显示进度圈
    private func formulaRefreshButton(group: FavoritesGroup) -> some View {
        ToolbarIconButton(icon: "arrow.clockwise",
                          label: "刷新选股",
                          style: .accent,
                          isBusy: model.refreshProgress?.groupID == group.id,
                          accessibilityIdentifier: "favorites.formula.refresh") {
            model.refreshFormulaGroup(id: group.id)
        }
    }
}

// MARK: - 分组行 / 底部入口（常驻侧栏与紧凑抽屉共用）

/// 分组行：图标 + 名称 + 公式组行尾刷新（刷新中显示进度）+ 数量。
/// 纯视觉行（不带点击手势）：常驻侧栏与紧凑抽屉各自挂点击——侧栏直切分组，
/// 抽屉经 SidebarDrawer 统一「收起后回调」，两边样式与交互保持同一份
private struct FavoritesGroupRow: View {
    @ObservedObject var model: FavoritesPageModel
    let group: FavoritesGroup
    /// 是否当前选中分组（选中态蓝字 + 浅蓝底）
    let active: Bool

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: iconName)
                .font(.system(size: 12))
                .foregroundColor(active ? AppColors.accent : AppColors.textSecondary)
                .frame(width: 18, height: 18)
            Text(group.name)
                .font(.system(size: 13, weight: .semibold))
                .lineLimit(1)
                .minimumScaleFactor(0.65)
            Spacer(minLength: 3)
            if group.kind == .formula {
                formulaRefreshButton
            }
            Text("\(model.countOfGroup(group))")
                .font(.system(size: 11, design: .monospaced))
                .foregroundColor(active ? AppColors.accent : AppColors.textSecondary)
        }
        .foregroundColor(active ? AppColors.accent : AppColors.textPrimary)
        .padding(.horizontal, 6)
        .frame(height: 44)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 9)
            .fill(active ? AppColors.accent.opacity(0.12) : Color.clear))
    }

    /// 分组图标：内置虚拟分组各有专属图标，自定义组用文件夹，公式组用函数符
    private var iconName: String {
        if group.id == FavoritesStore.myStocksGroupID { return "star.fill" }
        if group.id == FavoritesStore.myIndicesGroupID { return "chart.line.uptrend.xyaxis" }
        if group.id == FavoritesStore.currentPositionsGroupID { return "briefcase.fill" }
        if group.id == FavoritesStore.historicalPositionsGroupID { return "clock.arrow.circlepath" }
        if group.id == FavoritesStore.comboGroupID { return "square.grid.2x2.fill" }
        if group.id == model.fav.allGroup.id { return "tray.full.fill" }
        return group.kind == .manual ? "folder.fill" : "function"
    }

    /// 公式分组行尾刷新按钮：刷新中显示 done/total，其余时间显示刷新图标
    /// （Button 优先于抽屉外层 onTapGesture：行内刷新不会误触选中 / 收起）
    private var formulaRefreshButton: some View {
        Button {
            model.refreshFormulaGroup(id: group.id)
        } label: {
            Group {
                if let p = model.refreshProgress, p.groupID == group.id {
                    Text("\(p.done)/\(p.total)")
                        .font(.system(size: 9.5, design: .monospaced))
                        .foregroundColor(AppColors.textSecondary)
                } else {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 12))
                        .foregroundColor(AppColors.accent)
                }
            }
            .frame(width: 24, height: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// 底部固定入口（自选页侧栏/抽屉与行情页侧栏「自选」分组共用）：管理分组（新建分组已合入弹窗内）
struct FavoritesGroupFooterButtons: View {
    @ObservedObject var model: FavoritesPageModel

    var body: some View {
        VStack(spacing: 0) {
            Divider()
            footerButton("管理分组", icon: "slider.horizontal.3") { model.showManageSheet = true }
                .padding(8)
                .background(AppColors.cardBackground)
        }
    }

    private func footerButton(_ title: String, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: icon).font(.system(size: 12, weight: .medium))
                Text(title).font(.system(size: 12, weight: .medium))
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
    }
}

// MARK: - 分组侧栏（B 档 regular 形态）

/// 常驻分组侧栏：顶部「自选」标题 + 「分组」小标题，分组行整行可点切换，
/// 公式分组行尾带刷新按钮（刷新中显示进度），底部固定「新建分组 / 管理分组」。
/// 行与底部入口和紧凑抽屉共用同一份组件（FavoritesGroupRow / FavoritesGroupFooterButtons），
/// 保证两种形态交互一致
struct FavoritesGroupSidebar: View {
    @ObservedObject var model: FavoritesPageModel

    /// 侧栏宽度：按最长分组名与是否含公式刷新按钮估算，限制在 150~196pt（原固定 216pt 偏宽）。
    /// 容器据此写入 model.tableWidthInset 修正表格横向滚动上限；紧凑宽下侧栏折叠为抽屉，容器写入 0。
    static func width(for model: FavoritesPageModel) -> CGFloat {
        let longestName = model.tabs.map { $0.name.count }.max() ?? 4
        let hasFormula = model.tabs.contains { $0.kind == .formula }
        // 左右边距 16 + 行内边距 20 + 图标 24 + 间距 9 + 数量约 30 + 余量 8
        let base: CGFloat = 16 + 20 + 24 + 9 + 30 + 8
        let formulaExtra: CGFloat = hasFormula ? 36 : 0
        let estimated = base + formulaExtra + CGFloat(longestName) * 13.5
        return min(196, max(150, estimated.rounded()))
    }

    /// 非紧凑态（常驻侧栏）宽度：在内容估算宽度基础上直接缩小 1/3
    static func regularWidth(for model: FavoritesPageModel) -> CGFloat {
        max(96, (width(for: model) * 2 / 3).rounded())
    }

    var body: some View {
        VStack(spacing: 0) {
            // 侧栏标题：页标题「自选」自带无障碍标识
            HStack(spacing: 8) {
                Text("自选")
                    .font(.system(size: 18, weight: .bold))
                    .accessibilityIdentifier("favorites.title")
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 14)
            .frame(height: 48)

            SidebarSectionLabel(text: "分组", horizontalPadding: 14, bottomPadding: 5)

            ScrollView {
                LazyVStack(spacing: 2) {
                    ForEach(model.tabs) { g in
                        FavoritesGroupRow(model: model, group: g, active: g.id == model.currentGroup.id)
                            .contentShape(Rectangle())
                            .onTapGesture {
                                if model.fav.selectedGroupID != g.id { model.fav.selectedGroupID = g.id }
                            }
                    }
                }
                .padding(.horizontal, 6)
                .padding(.bottom, 8)
            }

            FavoritesGroupFooterButtons(model: model)
        }
        .frame(width: Self.regularWidth(for: model))
        .background(AppColors.cardBackground)
    }
}

#Preview {
    FavoritesLayoutBView(model: FavoritesPageModel())
}
