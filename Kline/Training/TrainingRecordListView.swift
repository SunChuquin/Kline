//
//  TrainingRecordListView.swift
//  Kline
//
//  「K 线单人训练」记录管理页（全屏二级页）：会话列表 + 单会话交易明细。
//  顶部 44pt 导航栏（‹ 返回 / 训练记录 / 清空）+ 分隔线 + 会话列表（名称代码 / 起止日期·交易笔数·状态 / 创建时间 / 进入·删除）
//  + 空态；点行右侧 chevron 进入「交易明细」页（本文件内 TrainingTradeDetailView，状态切换 + 淡入淡出）。
//  数据源：`TrainingStore.shared.sessions`（已按 createdAt 倒序，本页不再二次排序）；
//  约定：iOS 15 兼容（不用 List / NavigationStack / @Observable）；配色一律语义色（正红负绿）；
//  行高固定，命中区 ≥ 44×44pt；删除一律自绘按钮 + confirmationDialog 二次确认。
//

import SwiftUI

/// 训练记录页共用时间格式：yyyy-MM-dd HH:mm
private let trainingRecordDateFormatter: DateFormatter = {
    let formatter = DateFormatter()
    formatter.dateFormat = "yyyy-MM-dd HH:mm"
    return formatter
}()

struct TrainingRecordListView: View {
    /// 关闭回调（由呈现方置 nil）
    let onClose: () -> Void

    @ObservedObject private var store = TrainingStore.shared
    /// 当前查看的会话 id（nil = 会话列表；非 nil = 交易明细）。只存 id，明细页每次取 store 的最新记录，
    /// 避免进入明细后会话摘要（结束日期 / 交易笔数 / 状态）停留在进入时的旧快照
    @State private var detailSessionID: String? = nil
    /// 待删除的单条会话（非 nil 触发二次确认）
    @State private var deleteTarget: TrainSessionRecord? = nil
    /// 「清空全部」二次确认
    @State private var showClearConfirm = false
    /// 多选模式（支持勾选多条记录批量删除）
    @State private var isSelecting = false
    /// 多选模式下已勾选的会话 id
    @State private var selectedSessionIDs: Set<String> = []
    /// 批量删除二次确认
    @State private var showBatchDeleteConfirm = false

    // 显式 init：本视图含 private 存储属性（与同目录 AlertRecordView 同惯例）
    init(onClose: @escaping () -> Void) {
        self.onClose = onClose
    }

    var body: some View {
        ZStack {
            if let id = detailSessionID, let session = store.sessions.first(where: { $0.id == id }) {
                TrainingTradeDetailView(session: session) {
                    withAnimation(.easeInOut(duration: 0.18)) { detailSessionID = nil }
                }
                .transition(.opacity)
            } else {
                sessionsPage
                    .transition(.opacity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(AppColors.pageBackground.ignoresSafeArea())
        .onAppear { store.refresh() }
        .confirmationDialog("删除这条训练记录？", isPresented: deleteConfirmBinding,
                            titleVisibility: .visible, presenting: deleteTarget) { session in
            Button("删除", role: .destructive) { store.deleteSession(id: session.id) }
            Button("取消", role: .cancel) { }
        }
        .confirmationDialog("清空全部训练记录？", isPresented: $showClearConfirm,
                            titleVisibility: .visible) {
            Button("清空全部", role: .destructive) { store.deleteAll() }
            Button("取消", role: .cancel) { }
        }
        .confirmationDialog("删除选中的 \(selectedSessionIDs.count) 条训练记录？",
                            isPresented: $showBatchDeleteConfirm,
                            titleVisibility: .visible) {
            Button("删除所选", role: .destructive) {
                store.deleteSessions(ids: Array(selectedSessionIDs))
                selectedSessionIDs.removeAll()
                withAnimation(.easeInOut(duration: 0.18)) { isSelecting = false }
            }
            Button("取消", role: .cancel) { }
        }
        .onChange(of: store.sessions.map(\.id)) { ids in
            // 记录被删/刷新后同步勾选集，避免残留已不存在的 id 或空列表仍停在多选态
            selectedSessionIDs.formIntersection(Set(ids))
            if ids.isEmpty && isSelecting { isSelecting = false }
        }
        .onChange(of: detailSessionID) { id in
            if id != nil && isSelecting { exitSelecting() }
        }
    }

    private var isAllSelected: Bool {
        !store.sessions.isEmpty && selectedSessionIDs.count == store.sessions.count
    }

    private func exitSelecting() {
        isSelecting = false
        selectedSessionIDs.removeAll()
    }

    private func toggleSelection(_ id: String) {
        if selectedSessionIDs.contains(id) {
            selectedSessionIDs.remove(id)
        } else {
            selectedSessionIDs.insert(id)
        }
    }

    /// 「删除单条」二次确认的显隐桥接（目标置 nil 即关闭）
    private var deleteConfirmBinding: Binding<Bool> {
        Binding(get: { deleteTarget != nil },
                set: { if !$0 { deleteTarget = nil } })
    }

    // MARK: - 会话列表页

    private var sessionsPage: some View {
        VStack(spacing: 0) {
            listNavBar
            if store.sessions.isEmpty {
                emptyState
            } else {
                sessionList
                if isSelecting { selectionBottomBar }
            }
        }
    }

    private var listNavBar: some View {
        HStack(spacing: 8) {
            if isSelecting {
                Button("取消") {
                    withAnimation(.easeInOut(duration: 0.18)) { exitSelecting() }
                }
                .font(.system(size: 14))
                .foregroundColor(AppColors.accent)
                .frame(height: 44)
                .accessibilityIdentifier("trainingRecord.selectCancel")
            } else {
                ToolbarIconButton(icon: "chevron.left",
                                  label: "返回",
                                  accessibilityIdentifier: "trainingRecord.back") {
                    onClose()
                }
            }

            Spacer(minLength: 8)

            if isSelecting {
                Button(isAllSelected ? "取消全选" : "全选") {
                    if isAllSelected {
                        selectedSessionIDs.removeAll()
                    } else {
                        selectedSessionIDs = Set(store.sessions.map(\.id))
                    }
                }
                .font(.system(size: 14))
                .foregroundColor(AppColors.accent)
                .frame(height: 44)
                .accessibilityIdentifier("trainingRecord.selectAll")
            } else {
                Button("选择") {
                    withAnimation(.easeInOut(duration: 0.18)) {
                        isSelecting = true
                        selectedSessionIDs.removeAll()
                    }
                }
                .font(.system(size: 14))
                .foregroundColor(store.sessions.isEmpty ? AppColors.textTertiary : AppColors.accent)
                .frame(height: 44)
                .disabled(store.sessions.isEmpty)
                .accessibilityIdentifier("trainingRecord.select")

                // 清空：列表为空时置灰（避免无反应点击）
                ToolbarIconButton(icon: "trash",
                                  label: "清空",
                                  style: .destructive,
                                  accessibilityIdentifier: "trainingRecord.clearAll") {
                    showClearConfirm = true
                }
                .disabled(store.sessions.isEmpty)
            }
        }
        .padding(.horizontal, 16)
        .frame(height: 44)
        .frame(maxWidth: .infinity)
        .overlay {
            Text(isSelecting ? "已选 \(selectedSessionIDs.count) 条" : "训练记录")
                .font(.system(size: 15, weight: .semibold))
                .foregroundColor(AppColors.textPrimary)
                .allowsHitTesting(false)
        }
        .background(AppColors.pageBackground)
        .overlay(alignment: .bottom) {
            Rectangle().fill(AppColors.separator).frame(height: 0.5)
        }
    }

    /// 多选模式底部操作条：全选 / 删除所选
    private var selectionBottomBar: some View {
        HStack(spacing: 12) {
            Button(isAllSelected ? "取消全选" : "全选") {
                if isAllSelected {
                    selectedSessionIDs.removeAll()
                } else {
                    selectedSessionIDs = Set(store.sessions.map(\.id))
                }
            }
            .font(.system(size: 14))
            .foregroundColor(AppColors.accent)
            .frame(height: 40)

            Spacer()

            Button {
                showBatchDeleteConfirm = true
            } label: {
                Text("删除所选（\(selectedSessionIDs.count)）")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(selectedSessionIDs.isEmpty ? AppColors.textTertiary : Color.white)
                    .padding(.horizontal, 16)
                    .frame(height: 38)
                    .background(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(selectedSessionIDs.isEmpty ? AppColors.cardHoverBackground : Color.red)
                    )
            }
            .buttonStyle(.plain)
            .disabled(selectedSessionIDs.isEmpty)
            .accessibilityIdentifier("trainingRecord.deleteSelected")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(AppColors.pageBackground)
        .overlay(alignment: .top) {
            Rectangle().fill(AppColors.separator).frame(height: 0.5)
        }
    }

    private var sessionList: some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                // 直接用 store 的倒序派生（不再本页二次排序）
                ForEach(Array(store.sessions.enumerated()), id: \.element.id) { pair in
                    sessionRow(pair.element, index: pair.offset)
                    Divider().padding(.leading, 12)
                }
            }
            .padding(.bottom, 12)
        }
    }

    /// 单条会话：名称代码+标签 / 起止·状态·创建时间 / 买卖笔数·胜率·条件单·预警 / 盈亏·手续费·成交额 + 进入·删除
    private func sessionRow(_ session: TrainSessionRecord, index: Int) -> some View {
        let isSelected = selectedSessionIDs.contains(session.id)
        return HStack(spacing: 8) {
            if isSelecting {
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 20))
                    .foregroundColor(isSelected ? AppColors.accent : AppColors.textTertiary)
                    .frame(width: 28, height: 44)
            }
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 5) {
                    Text(session.name)
                        .font(.system(size: 15, weight: .medium))
                        .foregroundColor(AppColors.textPrimary)
                        .lineLimit(1)
                    Text(session.code)
                        .font(.system(size: 12))
                        .foregroundColor(AppColors.textSecondary)
                        .lineLimit(1)
                    if session.isBlind {
                        tag("双盲", color: AppColors.accent)
                    }
                    if let account = session.accountTypeText {
                        let accountTag = account == TrainAccountType.fixedAmount.title
                            ? "金额 \(session.capital.map { SimFormat.amount0($0) } ?? "—")"
                            : account
                        tag(accountTag, color: AppColors.textSecondary)
                    }
                    if let mode = session.tradeModeText {
                        tag(mode, color: AppColors.textSecondary)
                    }
                    Spacer(minLength: 0)
                }
                Text(subline(session))
                    .font(.system(size: 11.5))
                    .foregroundColor(AppColors.textSecondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                Text(statsLine(session))
                    .font(.system(size: 11.5))
                    .foregroundColor(AppColors.textSecondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                pnlLine(session)
            }

            Spacer(minLength: 4)

            if !isSelecting {
                detailButton(session, index: index)
                deleteButton(session, index: index)
            }
        }
        .padding(.leading, 12)
        .padding(.trailing, isSelecting ? 12 : 0)
        .frame(height: 96)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(isSelecting && isSelected ? AppColors.selectedBackground.opacity(0.6) : Color.clear)
        .contentShape(Rectangle())
        .onTapGesture {
            guard isSelecting else { return }
            withAnimation(.easeInOut(duration: 0.12)) { toggleSelection(session.id) }
        }
    }

    /// 小标签胶囊（双盲 / 账户 / 交易模式）
    private func tag(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.system(size: 9, weight: .semibold))
            .foregroundColor(color)
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(Capsule().fill(color.opacity(0.12)))
            .lineLimit(1)
    }

    /// 副行：起止日期（未结束显示「进行中」）· 状态 · 创建时间
    private func subline(_ session: TrainSessionRecord) -> String {
        let endText = session.endDate == nil ? "进行中" : session.endDateText
        return "起始 \(session.startDateText) ~ \(endText) · \(session.status.title)"
            + " · 创建 \(trainingRecordDateFormatter.string(from: session.createdAt))"
    }

    /// 统计行：买卖笔数 · 胜率 · 条件单/预警数 · 条件单触发笔数
    private func statsLine(_ session: TrainSessionRecord) -> String {
        let s = session.stats
        let win = s.winRate.map { String(format: "%.0f%%", $0 * 100) } ?? "—"
        return "交易 \(session.tradeCount) 笔（买 \(s.buyCount) / 卖 \(s.sellCount)）"
            + " · 胜率 \(win) · 条件单 \(s.condOrderCount) · 预警 \(s.alertCount)"
            + " · 条件触发 \(s.condTradeCount) 笔"
    }

    /// 盈亏行：已实现盈亏（红涨绿跌）· 手续费合计 · 成交额合计
    private func pnlLine(_ session: TrainSessionRecord) -> some View {
        let s = session.stats
        let pnlColor: Color = s.realizedPnl > 0 ? AppColors.marketUp
            : (s.realizedPnl < 0 ? AppColors.marketDown : AppColors.textSecondary)
        return HStack(spacing: 4) {
            Text("已实现")
                .font(.system(size: 11.5))
                .foregroundColor(AppColors.textSecondary)
            Text(SimFormat.signed(s.realizedPnl))
                .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                .foregroundColor(pnlColor)
            Text("· 手续费 \(SimFormat.amount(s.totalFee)) · 成交额 \(SimFormat.amount(s.totalAmount))")
                .font(.system(size: 11.5))
                .foregroundColor(AppColors.textSecondary)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
        }
        .lineLimit(1)
        .minimumScaleFactor(0.7)
    }

    /// 进入交易明细（命中区 44×44）
    private func detailButton(_ session: TrainSessionRecord, index: Int) -> some View {
        Button {
            withAnimation(.easeInOut(duration: 0.18)) { detailSessionID = session.id }
        } label: {
            Image(systemName: "chevron.right")
                .font(.system(size: 15))
                .foregroundColor(AppColors.textTertiary)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("trainingRecord.detail.\(index)")
    }

    /// 删除单条（命中区 44×44）
    private func deleteButton(_ session: TrainSessionRecord, index: Int) -> some View {
        Button {
            deleteTarget = session
        } label: {
            Image(systemName: "trash")
                .font(.system(size: 15))
                .foregroundColor(AppColors.textSecondary)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("trainingRecord.delete.\(index)")
    }

    // MARK: - 空态

    private var emptyState: some View {
        VStack(spacing: 10) {
            Image(systemName: "chart.line.uptrend.xyaxis")
                .font(.system(size: 34))
                .foregroundColor(AppColors.textTertiary)
            Text("暂无训练记录")
                .font(.system(size: 13))
                .foregroundColor(AppColors.textSecondary)
            Text("在 K 线图页发起「单人训练」，创建会话后训练记录会显示在这里")
                .font(.system(size: 12))
                .foregroundColor(AppColors.textSecondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - 交易明细页

/// 单会话交易明细（本文件内实现）：顶部 44pt 导航栏 + 会话摘要行 + 分段（成交 / 条件单 / 预警记录）。
private struct TrainingTradeDetailView: View {
    let session: TrainSessionRecord
    let onBack: () -> Void

    @State private var trades: [TrainTradeRecord] = []
    @State private var conditions: [TrainCondRecord] = []
    @State private var alerts: [TrainAlertRecord] = []
    /// 逐笔成交后的持仓快照（qty / 持仓均价），按 trade.id 索引；由 trades 顺序回放得出
    @State private var holdingAfter: [String: (qty: Int, avgCost: Double)] = [:]
    @State private var tab: DetailTab = .trades
    /// A5-3：条件单文案投影
    @ObservedObject private var projection = SimRulesProjection.shared

    private enum DetailTab: String, CaseIterable, Identifiable {
        case trades, conditions, alerts

        var id: String { rawValue }
        var title: String {
            switch self {
            case .trades:     return "成交"
            case .conditions: return "条件单"
            case .alerts:     return "预警记录"
            }
        }
    }

    /// 列宽（表头与各行列宽一致，横向滚动时保持对齐）
    private enum Col {
        static let seq: CGFloat = 44
        static let dir: CGFloat = 52
        static let mark: CGFloat = 44
        static let date: CGFloat = 92
        static let price: CGFloat = 84
        static let qty: CGFloat = 64
        static let holding: CGFloat = 64
        static let avgCost: CGFloat = 84
        static let amount: CGFloat = 96
        static let fee: CGFloat = 72
        static let pnl: CGFloat = 88
        static let trigger: CGFloat = 132
        static let note: CGFloat = 140
    }

    var body: some View {
        VStack(spacing: 0) {
            navBar
            summaryRow
            segmentBar
            Divider()
            content
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(AppColors.pageBackground.ignoresSafeArea())
        .onAppear {
            loadAll()
            SimRulesProjection.shared.request(conditions.map { $0.order })
        }
    }

    @ViewBuilder
    private var content: some View {
        switch tab {
        case .trades:
            if trades.isEmpty { emptyHint("暂无交易明细") } else { tradeTable }
        case .conditions:
            if conditions.isEmpty { emptyHint("本会话暂无条件单") } else { conditionList }
        case .alerts:
            if alerts.isEmpty { emptyHint("本会话暂无预警记录") } else { alertList }
        }
    }

    private var segmentBar: some View {
        TradeSegmentedRow(options: DetailTab.allCases.map { item in
            TradeSegOption(id: item.rawValue, title: segTitle(item), selected: item == tab)
        }, height: 30) { id in
            guard let next = DetailTab(rawValue: id), next != tab else { return }
            withAnimation(.easeInOut(duration: 0.15)) { tab = next }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
    }

    private func segTitle(_ item: DetailTab) -> String {
        switch item {
        case .trades:     return "成交 \(trades.count)"
        case .conditions: return "条件单 \(conditions.count)"
        case .alerts:     return "预警 \(alerts.count)"
        }
    }


    // MARK: 顶部栏

    private var navBar: some View {
        HStack(spacing: 8) {
            ToolbarIconButton(icon: "chevron.left",
                              label: "返回",
                              accessibilityIdentifier: "trainingRecord.detailBack") {
                onBack()
            }

            Spacer(minLength: 8)

            // 右侧显示标的名称
            Text(session.name)
                .font(.system(size: 13))
                .foregroundColor(AppColors.textSecondary)
                .lineLimit(1)
        }
        .padding(.horizontal, 16)
        .frame(height: 44)
        .frame(maxWidth: .infinity)
        .overlay {
            Text("交易明细")
                .font(.system(size: 15, weight: .semibold))
                .foregroundColor(AppColors.textPrimary)
        }
        .background(AppColors.pageBackground)
        .overlay(alignment: .bottom) {
            Rectangle().fill(AppColors.separator).frame(height: 0.5)
        }
    }

    // MARK: 会话摘要卡（标的/状态 + 训练配置 + 统计指标）

    private var summaryRow: some View {
        let endText = session.endDate == nil ? "进行中" : session.endDateText
        let s = session.stats
        let pnlColor: Color = s.realizedPnl > 0 ? AppColors.marketUp
            : (s.realizedPnl < 0 ? AppColors.marketDown : AppColors.textSecondary)
        let win = s.winRate.map { String(format: "%.0f%%", $0 * 100) } ?? "—"
        var configParts: [String] = []
        if let account = session.accountTypeText {
            if account == TrainAccountType.fixedAmount.title, let cap = session.capital {
                configParts.append("\(account) · 本金 \(SimFormat.amount(cap))")
            } else {
                configParts.append(account)
            }
        }
        if let mode = session.tradeModeText { configParts.append(mode) }
        if session.isBlind { configParts.append("双盲") }
        let configText = configParts.isEmpty ? "训练配置未记录" : configParts.joined(separator: " · ")
        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Text(session.name)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(AppColors.textPrimary)
                    .lineLimit(1)
                Text(session.code)
                    .font(.system(size: 11))
                    .foregroundColor(AppColors.textSecondary)
                    .lineLimit(1)
                Spacer(minLength: 6)
                Text(session.status.title)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundColor(session.status == .finished ? AppColors.textSecondary : AppColors.accent)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(Capsule().fill(AppColors.cardHoverBackground))
            }
            Text("起始 \(session.startDateText) ~ \(endText) · \(configText) · 创建 \(trainingRecordDateFormatter.string(from: session.createdAt))")
                .font(.system(size: 11))
                .foregroundColor(AppColors.textSecondary)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
            HStack(spacing: 10) {
                metricItem("成交", "\(session.tradeCount) 笔", color: AppColors.textPrimary)
                metricItem("买/卖", "\(s.buyCount) / \(s.sellCount)", color: AppColors.textPrimary)
                metricItem("胜率", win, color: AppColors.textPrimary)
                metricItem("已实现", SimFormat.signed(s.realizedPnl), color: pnlColor)
                metricItem("手续费", SimFormat.amount(s.totalFee), color: AppColors.textSecondary)
            }
            Text("成交额 \(SimFormat.amount(s.totalAmount)) · 条件单 \(s.condOrderCount)（触发成交 \(s.condTradeCount) 笔）· 预警 \(s.alertCount)")
                .font(.system(size: 11))
                .foregroundColor(AppColors.textSecondary)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(AppColors.cardBackground)
    }

    private func metricItem(_ title: String, _ value: String, color: Color) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(title)
                .font(.system(size: 9))
                .foregroundColor(AppColors.textTertiary)
            Text(value)
                .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                .foregroundColor(color)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
        }
    }

    // MARK: 成交表（横向 ScrollView 承载表头 + 列）

    private var tradeTable: some View {
        ScrollView(.vertical) {
            ScrollView(.horizontal, showsIndicators: true) {
                VStack(spacing: 0) {
                    headerRow
                    ForEach(trades) { trade in
                        tradeRow(trade)
                        Divider().padding(.leading, 8)
                    }
                }
            }
        }
    }

    private var headerRow: some View {
        HStack(spacing: 4) {
            headerCell("序号", width: Col.seq)
            headerCell("方向", width: Col.dir)
            headerCell("标记", width: Col.mark)
            headerCell("成交日期", width: Col.date)
            headerCell("成交价", width: Col.price, alignment: .trailing)
            headerCell("数量", width: Col.qty, alignment: .trailing)
            headerCell("持仓", width: Col.holding, alignment: .trailing)
            headerCell("持仓均价", width: Col.avgCost, alignment: .trailing)
            headerCell("成交额", width: Col.amount, alignment: .trailing)
            headerCell("手续费", width: Col.fee, alignment: .trailing)
            headerCell("盈亏", width: Col.pnl, alignment: .trailing)
            headerCell("触发来源", width: Col.trigger, alignment: .leading)
            headerCell("备注", width: Col.note, alignment: .leading)
        }
        .padding(.horizontal, 8)
        .frame(height: 34)
        .background(AppColors.cardBackground)
    }

    /// 单笔成交行（行高固定 44）
    private func tradeRow(_ trade: TrainTradeRecord) -> some View {
        HStack(spacing: 4) {
            cell("\(trade.seq)", width: Col.seq, color: AppColors.textSecondary, mono: true)
            cell(trade.direction.title, width: Col.dir,
                 color: trade.direction.isBuy ? AppColors.marketUp : AppColors.marketDown,
                 weight: .semibold)
            cell(trade.mark.rawValue, width: Col.mark, color: markColor(trade.mark), weight: .heavy)
            cell(trade.tradeDateText, width: Col.date, color: AppColors.textSecondary, mono: true)
            cell(String(format: "%.2f", trade.price), width: Col.price, alignment: .trailing, mono: true)
            cell("\(trade.qty)", width: Col.qty, alignment: .trailing, mono: true)
            let snapshot = holdingAfter[trade.id]
            cell("\(snapshot?.qty ?? 0)", width: Col.holding, alignment: .trailing, mono: true)
            cell(snapshot.map { String(format: "%.2f", $0.avgCost) } ?? "—",
                 width: Col.avgCost, alignment: .trailing, color: AppColors.textSecondary, mono: true)
            cell(String(format: "%.2f", trade.amount), width: Col.amount, alignment: .trailing, mono: true)
            cell(String(format: "%.2f", trade.fee), width: Col.fee, alignment: .trailing,
                 color: AppColors.textSecondary, mono: true)
            cell(pnlText(trade.pnl), width: Col.pnl, alignment: .trailing,
                 color: pnlColor(trade.pnl), mono: true)
            cell(triggerText(trade), width: Col.trigger, alignment: .leading,
                 color: trade.trigger == .cond ? AppColors.accent : AppColors.textSecondary)
            cell(trade.note, width: Col.note, alignment: .leading, color: AppColors.textSecondary)
        }
        .padding(.horizontal, 8)
        .frame(height: 44)
    }

    /// 触发来源文案：手动 / 条件单·类型
    private func triggerText(_ trade: TrainTradeRecord) -> String {
        guard trade.trigger == .cond else { return trade.trigger.title }
        guard let kind = trade.condKind, !kind.isEmpty else { return trade.trigger.title }
        return "\(trade.trigger.title)·\(kind)"
    }

    private func markColor(_ mark: TrainTradeMark) -> Color {
        switch mark {
        case .buy:      return AppColors.marketUp
        case .sell:     return AppColors.marketDown
        case .dayTrade: return AppColors.accent
        }
    }

    // MARK: 单元格

    private func headerCell(_ text: String, width: CGFloat,
                            alignment: Alignment = .center) -> some View {
        Text(text)
            .font(.system(size: 11.5, weight: .semibold))
            .foregroundColor(AppColors.textSecondary)
            .lineLimit(1)
            .frame(width: width, alignment: alignment)
    }

    private func cell(_ text: String, width: CGFloat, alignment: Alignment = .center,
                      color: Color = AppColors.textPrimary, weight: Font.Weight = .regular,
                      mono: Bool = false) -> some View {
        Text(text)
            .font(.system(size: 12.5, weight: weight, design: mono ? .monospaced : .default))
            .foregroundColor(color)
            .lineLimit(1)
            .frame(width: width, alignment: alignment)
    }

    // MARK: 盈亏格式与着色（nil → 「—」；正红负绿）

    private func pnlText(_ pnl: Double?) -> String {
        guard let pnl = pnl else { return "—" }
        return String(format: "%+.2f", pnl)
    }

    private func pnlColor(_ pnl: Double?) -> Color {
        guard let pnl = pnl else { return AppColors.textSecondary }
        if pnl > 0 { return AppColors.marketUp }
        if pnl < 0 { return AppColors.marketDown }
        return AppColors.textSecondary
    }

    private func emptyHint(_ text: String) -> some View {
        VStack(spacing: 8) {
            Image(systemName: "tray")
                .font(.system(size: 30))
                .foregroundColor(AppColors.textTertiary)
            Text(text)
                .font(.system(size: 13))
                .foregroundColor(AppColors.textSecondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: 条件单 / 预警记录列表（只读）

    private var conditionList: some View {
        ScrollView {
            LazyVStack(spacing: 8) {
                ForEach(conditions) { record in
                    let order = record.order
                    VStack(alignment: .leading, spacing: 5) {
                        HStack(spacing: 6) {
                            SimCondKindChip(kind: order.kind)
                            Text(SimRulesProjection.shared.conditionSummary(order))
                                .font(.system(size: 12.5))
                                .foregroundColor(AppColors.textPrimary)
                                .lineLimit(2)
                                .fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: 6)
                            if order.directive.isAlertOnly { SimCondAlertBadge() }
                            SimCondStatusTag(status: order.status)
                        }
                        Text("创建训练日 \(TrainSessionRecord.dateText(record.createdDate))"
                             + " · \(SimRulesProjection.shared.validitySummary(order))")
                            .font(.system(size: 11))
                            .foregroundColor(AppColors.textSecondary)
                        if !order.runtime.lastMessage.isEmpty {
                            Text(order.runtime.lastMessage)
                                .font(.system(size: 11))
                                .foregroundColor(AppColors.textSecondary)
                                .lineLimit(2)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 10).fill(AppColors.cardBackground))
                }
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 12)
        }
    }

    private var alertList: some View {
        ScrollView {
            LazyVStack(spacing: 8) {
                ForEach(alerts) { alert in
                    VStack(alignment: .leading, spacing: 5) {
                        HStack(spacing: 6) {
                            Image(systemName: "bell.badge")
                                .font(.system(size: 12))
                                .foregroundColor(AppColors.accent)
                            Text("训练日 \(alert.tradeDateText)")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundColor(AppColors.textPrimary)
                            Spacer(minLength: 6)
                            Text(SimFormat.price(alert.price))
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundColor(AppColors.textPrimary)
                        }
                        Text(alert.message)
                            .font(.system(size: 12.5))
                            .foregroundColor(AppColors.textSecondary)
                            .lineLimit(3)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 10).fill(AppColors.cardBackground))
                }
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 12)
        }
    }

    // MARK: 行为

    private func loadAll() {
        trades = TrainingStore.shared.trades(sessionID: session.id)
        conditions = TrainingStore.shared.conditions(sessionID: session.id)
        alerts = TrainingStore.shared.alerts(sessionID: session.id)
        holdingAfter = Self.holdingSnapshots(for: trades)
    }

    /// 按成交顺序回放持仓与均价，返回每笔成交后的持仓快照（key = trade.id）
    private static func holdingSnapshots(for trades: [TrainTradeRecord])
        -> [String: (qty: Int, avgCost: Double)] {
        var qty = 0
        var avgCost = 0.0
        var out: [String: (qty: Int, avgCost: Double)] = [:]
        for t in trades {
            if t.direction == .buy {
                let newQty = qty + t.qty
                avgCost = newQty > 0 ? (Double(qty) * avgCost + t.price * Double(t.qty)) / Double(newQty) : 0
                qty = newQty
            } else {
                qty = max(0, qty - t.qty)
                if qty == 0 { avgCost = 0 }
            }
            out[t.id] = (qty, avgCost)
        }
        return out
    }
}
