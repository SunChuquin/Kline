//
//  FloatingAccessory.swift
//  Kline
//
//  快捷交易面板（FloatingAccessoryPanel）：由 K 线详情页工具栏「快捷交易」入口打开，
//  样式与内容沿用原悬浮按钮承载的底部面板（A / B / C 三套布局 + 训练态面板）。
//  原小悬浮按钮已移除；大悬浮按钮（FloatingAccessoryWheel）与共用几何见
//  FloatingAccessoryWheel.swift / FloatingAccessoryShared.swift。
//

import SwiftUI
import Combine

// MARK: - 快捷交易面板布局

/// 快捷交易面板覆盖高度偏好：图表上报「主图底边到屏幕底边」的高度（= 全部副图区域），
/// 多图取最大值，主图放大 / 无副图上报 -1（面板回退默认高度）。
struct QuickPanelSubchartHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = -1
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        let v = nextValue()
        if v > value { value = v }
    }
}

/// 快捷交易面板布局共享状态：仅承载低频几何值（图表面板高度、屏幕旋转时变化），
/// 由 KlineDetailView 上报、FloatingAccessoryPanel 读取（只观察它、不牵动根视图）。
@MainActor
final class QuickPanelLayout: ObservableObject {
    static let shared = QuickPanelLayout()
    /// 主图底边到屏幕底边的高度（= 所有副图区域高度）；nil = 未测量 / 主图放大
    @Published private(set) var subchartHeight: CGFloat?

    private init() {}

    func setSubchartHeight(_ value: CGFloat?) {
        if let old = subchartHeight, let new = value, abs(old - new) < 0.5 { return }
        if subchartHeight == nil && value == nil { return }
        subchartHeight = value
    }
}

// MARK: - 底部面板

/// 悬浮按钮点开的快捷交易工作台：贴底面板（只圆顶部两角，底边直达物理屏幕底边），
/// 顶部标题栏（图标 + 标题 + 纯图标关闭按钮）+ 内容区（交易/持仓/委托 + 底部固定确认区）。
/// 训练态切换为训练下单面板；正常态走 QuickPanelBView 工作台。
struct FloatingAccessoryPanel: View {
    let onClose: () -> Void

    /// 训练态：面板整体切到训练下单面板，标题与内容随之变化
    @ObservedObject private var training = TrainingSessionController.shared
    /// 图表上报的副图区域高度（快捷面板覆盖到主图底边，把全部副图盖住）
    @ObservedObject private var panelLayout = QuickPanelLayout.shared
    /// 是否处于图表选价模式（只订阅开关，选价预览更新由底部独立子视图订阅）
    @State private var isPricePicking = false

    /// 面板高度占屏幕高度比例（仅图表几何未就绪 / 主图放大无副图时回退）
    private var heightFraction: CGFloat {
        // 训练态：内容固定为「训练信息 + 持仓 + 条件单入口 + 紧凑票面 + 成交记录」，
        // 统一给足高度，避免票面/成交记录被裁
        if training.isActive { return 0.8 }
        return 0.60
    }

    /// 面板基础高度：优先「覆盖所有副图」—— 顶部贴齐主图底边（高度 = 主图底到屏幕底），
    /// 同时保证新工作台「标题栏 + 导航 + 底部确认区」有最低可用高度（矮屏横屏不被裁切）；
    /// 无副图几何时回退默认比例。
    private func basePanelHeight(in totalHeight: CGFloat) -> CGFloat {
        let fallback = min(totalHeight * heightFraction, 660)
        let measured = panelLayout.subchartHeight.flatMap { $0 > 0 ? $0 : nil } ?? fallback
        return min(max(measured, min(300, totalHeight)), totalHeight)
    }

    /// 选价模式在矮屏（如手机横屏）下收缩为紧凑选价栏，让主图完整露出以便拖动十字光标；
    /// 正常竖屏/大屏保持完整面板上下文，仅底部追加选价栏。
    private func isCompactPicker(in totalHeight: CGFloat) -> Bool {
        guard isPricePicking, !training.isActive else { return false }
        let measured = panelLayout.subchartHeight.flatMap { $0 > 0 ? $0 : nil } ?? (totalHeight * heightFraction)
        return measured < 260
    }

    var body: some View {
        GeometryReader { geo in
            let compactPicker = isCompactPicker(in: geo.size.height)
            VStack(spacing: 0) {
                // 顶部标题栏：快捷交易图标 + 标题 + 纯图标关闭按钮（ToolbarIconButton 规范）
                HStack(spacing: 8) {
                    Image(systemName: "bolt.fill")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundColor(AppColors.accent)
                    Text(training.isActive ? "训练下单" : "快捷交易")
                        .font(.system(size: 16, weight: .bold))
                        .foregroundColor(AppColors.textPrimary)
                    Spacer(minLength: 8)
                    ToolbarIconButton(icon: "xmark", label: "关闭",
                                      accessibilityIdentifier: "accessory.close") {
                        close()
                    }
                }
                .padding(.leading, 16)
                .padding(.trailing, 4)
                .frame(height: 44)
                .background(AppColors.cardBackground)
                Rectangle().fill(AppColors.separator).frame(height: 0.5)

                if training.isActive {
                    // 训练态内容仍由外层统一纵向滚动
                    ScrollView(.vertical, showsIndicators: false) {
                        QuickTrainingPanelView(onClose: onClose)
                            .frame(maxWidth: .infinity, alignment: .top)
                    }
                } else {
                    // 正常态工作台：始终挂载以保留表单状态；紧凑选价时视觉隐藏并让出高度
                    ZStack(alignment: .top) {
                        QuickPanelBView(onClose: onClose)
                            .frame(maxWidth: .infinity, maxHeight: compactPicker ? 1 : .infinity)
                            .opacity(compactPicker ? 0 : 1)
                            .allowsHitTesting(!compactPicker)
                        if compactPicker {
                            QuickPricePickerBar()
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: compactPicker ? nil : .infinity)
                }

                if isPricePicking && !compactPicker {
                    QuickPricePickerBar()
                }
            }
            .frame(width: geo.size.width,
                   height: isPricePicking && !training.isActive && compactPicker
                        ? 96
                        : basePanelHeight(in: geo.size.height),
                   alignment: .top)
            .background(AppColors.cardBackground)
            // 只圆顶部两角：底边贴紧物理屏幕底边
            .clipShape(TopRoundedCornerRect(radius: 16))
            // ⚠️ 固定高度面板直接加 .ignoresSafeArea 无效：容器内默认居中放置，
            // 面板只下移半个 inset、底部仍留灰缝。必须用贪婪 frame(alignment:.bottom)
            // 把面板钉在容器底边（与 bottomSheet 同一处理）
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
            .ignoresSafeArea(edges: .bottom)
        }
        // 不加全屏遮罩/点外关闭：面板只覆盖副图区域，上方主图需保持可见并可正常
        // 点击十字光标、左右拖动（手势穿透到下层 KlineDetailView）；关闭走头部关闭按钮。
        .onReceive(QuickTradePricePicker.shared.$isPicking) { picking in
            isPricePicking = picking
        }
        .onDisappear {
            QuickTradePricePicker.shared.cancel()
        }
    }

    /// 关闭统一走淡出动画（同时退出图表选价，避免遗留选价光标）
    private func close() {
        if QuickTradePricePicker.shared.isPicking { QuickTradePricePicker.shared.cancel() }
        withAnimation(.easeOut(duration: 0.15)) { onClose() }
    }
}

/// 图表选价模式固定操作栏：独立观察 picker，只重绘选价栏本身（不牵动整块快捷交易面板）
private struct QuickPricePickerBar: View {
    @ObservedObject private var picker = QuickTradePricePicker.shared

    var body: some View {
        VStack(spacing: 0) {
            Rectangle().fill(AppColors.separator).frame(height: 0.5)
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 4) {
                        Image(systemName: "scope").font(.system(size: 10, weight: .bold))
                        Text("图表选价").font(.system(size: 10.5, weight: .semibold))
                    }
                    .foregroundColor(AppColors.accent)
                    Text(picker.previewPrice.map { SimFormat.price($0) } ?? "—")
                        .font(.system(size: 19, weight: .bold, design: .monospaced))
                        .foregroundColor(AppColors.textPrimary)
                        .lineLimit(1)
                }
                VStack(alignment: .leading, spacing: 1) {
                    Text("在主图上拖动十字光标")
                        .font(.system(size: 10.5))
                        .foregroundColor(AppColors.textSecondary)
                    Text("选择价格后点「确认」回填委托价")
                        .font(.system(size: 10.5))
                        .foregroundColor(AppColors.textSecondary)
                }
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                Spacer(minLength: 4)
                Button {
                    QuickTradePricePicker.shared.cancel()
                } label: {
                    Text("取消")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundColor(AppColors.textSecondary)
                        .frame(width: 44, height: 34)
                        .background(RoundedRectangle(cornerRadius: 8).fill(AppColors.cardHoverBackground))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("quickTrade.pickCancel")
                Button {
                    QuickTradePricePicker.shared.confirm()
                } label: {
                    Text("确认")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundColor(Color.white)
                        .frame(width: 48, height: 34)
                        .background(RoundedRectangle(cornerRadius: 8)
                            .fill(picker.previewPrice != nil ? AppColors.accent : AppColors.textTertiary))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(picker.previewPrice == nil)
                .accessibilityIdentifier("quickTrade.pickConfirm")
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 7)
            .background(AppColors.cardBackground)
        }
    }
}

// MARK: - 训练下单面板

/// 训练态下的快捷面板内容：训练信息行 + 训练持仓行 + 复用下单票面。
/// 成交只经 TrainingSessionController.placeTrade 落训练 sqlite，全程不触碰模拟账户。
private struct QuickTrainingPanelView: View {
    let onClose: () -> Void

    @ObservedObject private var training = TrainingSessionController.shared

    var body: some View {
        VStack(spacing: 0) {
            if let meta = training.meta {
                infoRow(meta: meta)
                positionRow
                conditionEntryRow
                pendingSection
                TradeTicketView(style: .panel,
                                // 训练无模拟账户：用「全部账户汇总」占位 id（store.account 取不到真实账户）
                                accountID: SimStore.allAccountID,
                                metaID: meta.id,
                                code: meta.code,
                                name: meta.name,
                                initialDirection: .buy,
                                initialPriceType: .limit,
                                initialQty: 100,
                                onSubmit: { _ in })
                    .id("quickTraining.ticket.\(meta.id)")
                // 成交记录：紧跟票面下方，每笔含方向/价格/数量/已实现盈亏，顶部汇总已实现盈亏
                tradeHistorySection
            } else {
                Text("暂无进行中的训练")
                    .font(.system(size: 12))
                    .foregroundColor(AppColors.textSecondary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 24)
            }
            Spacer(minLength: 12)
        }
        .frame(maxWidth: .infinity, alignment: .top)
    }

    /// 训练信息行：标的名 + 代码、训练日、已交易笔数，结束态追加「训练已完成」
    private func infoRow(meta: MetaItem) -> some View {
        HStack(spacing: 8) {
            // 双盲训练：隐藏标的名称与代码（含训练日日期），仅显示中性模式名，避免面板泄露标的信息
            Text(training.isBlind ? training.blindTitle : meta.name)
                .font(.system(size: 13, weight: .bold))
                .foregroundColor(AppColors.textPrimary)
                .lineLimit(1)
            if !training.isBlind {
                Text(meta.code)
                    .font(.system(size: 11))
                    .foregroundColor(AppColors.textSecondary)
                    .lineLimit(1)
            }
            Text(training.settlementRule.title)
                .font(.system(size: 10, weight: .semibold))
                .foregroundColor(AppColors.textSecondary)
                .padding(.horizontal, 5)
                .padding(.vertical, 1)
                .background(Capsule().fill(AppColors.cardHoverBackground))
            if !training.isBlind {
                Text("训练日 \(TrainSessionRecord.dateText(training.trainingDate))")
                    .font(.system(size: 11))
                    .foregroundColor(AppColors.textSecondary)
                    .lineLimit(1)
            }
            Text("已交易 \(training.trades.count) 笔")
                .font(.system(size: 11))
                .foregroundColor(AppColors.textSecondary)
                .lineLimit(1)
            if training.isFinished {
                Text("训练已完成")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(AppColors.marketDown)
                    .lineLimit(1)
            }
            Spacer(minLength: 4)
        }
        .padding(.horizontal, 16)
        .frame(height: 30)
    }

    /// 训练持仓行：持仓 / 均价 / 浮盈浮亏（金额 + 相对持仓均价的百分比）+ 可卖数量；无持仓显示「空仓」
    private var positionRow: some View {
        HStack(spacing: 8) {
            if training.positionQty > 0 {
                let floating = training.floatingPnl ?? 0
                let avg = training.avgCost
                let rate = avg > 0 ? ((training.currentClose ?? avg) / avg * 100 - 100) : 0
                Text("持仓 \(SimFormat.shares(training.positionQty)) 股 · 均价 \(SimFormat.price(avg))")
                    .font(.system(size: 11))
                    .foregroundColor(AppColors.textSecondary)
                    .lineLimit(1)
                Text("浮盈 \(SimFormat.signed(floating))（\(String(format: "%+.2f%%", rate))）")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(floating >= 0 ? AppColors.marketUp : AppColors.marketDown)
                    .lineLimit(1)
                Spacer(minLength: 8)
                Text(training.lockedQty > 0
                     ? "可卖 \(SimFormat.shares(training.sellableQty))（锁定 \(SimFormat.shares(training.lockedQty))）"
                     : "可卖 \(SimFormat.shares(training.sellableQty))")
                    .font(.system(size: 11))
                    .foregroundColor(training.lockedQty > 0 ? Color(.systemOrange) : AppColors.textSecondary)
                    .lineLimit(1)
                if training.accountType == .fixedAmount {
                    Text("可用 \(SimFormat.amount(training.cash))")
                        .font(.system(size: 11))
                        .foregroundColor(AppColors.textSecondary)
                        .lineLimit(1)
                }
            } else {
                Text("空仓")
                    .font(.system(size: 11))
                    .foregroundColor(AppColors.textSecondary)
                    .lineLimit(1)
                Spacer(minLength: 8)
                Text(training.accountType == .percent
                     ? "百分比账户 · 按仓位比例"
                     : "金额账户 · 可用 \(SimFormat.amount(training.cash))")
                    .font(.system(size: 11))
                    .foregroundColor(AppColors.textSecondary)
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, 16)
        .frame(height: 26)
        .background(AppColors.cardBackground)
    }

    /// 成交记录：本标的本次训练的逐笔成交（新 → 旧），卖出笔显示已实现盈亏并着色；
    /// 顶部一行汇总「已实现盈亏」，与持仓行的「浮盈浮亏」配合即可看到账户盈亏全貌
    private var tradeHistorySection: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Text("成交记录")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(AppColors.textPrimary)
                Text("\(training.trades.count) 笔")
                    .font(.system(size: 11))
                    .foregroundColor(AppColors.textSecondary)
                Spacer(minLength: 8)
                // 已实现盈亏 = 卖出笔盈亏之和 − 买入笔费用之和（与顶栏「盈」的分子同源）
                let realized = training.trades.reduce(0.0) { $0 + ($1.pnl ?? -$1.fee) }
                Text("已实现 \(SimFormat.signed(realized))")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(realized >= 0 ? AppColors.marketUp : AppColors.marketDown)
            }
            .padding(.horizontal, 16)
            .frame(height: 26)
            .background(AppColors.cardBackground)

            if training.trades.isEmpty {
                Text("本次训练暂无成交")
                    .font(.system(size: 11))
                    .foregroundColor(AppColors.textSecondary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
            } else {
                // 单次训练成交量为几十笔量级，直接铺开，由外层面板 ScrollView 统一滚动（避免嵌套滚动冲突）
                LazyVStack(spacing: 0) {
                    ForEach(training.trades.reversed()) { t in
                        tradeRow(t)
                    }
                }
            }
        }
    }

    /// 下一根委托队列：展示「已挂单、待下一根（周线）收盘价成交」的手动委托（当根成交模式恒为空，不渲染）
    @ViewBuilder
    private var pendingSection: some View {
        if !training.pendingOrders.isEmpty || training.pendingRejectText != nil {
            VStack(spacing: 0) {
                HStack(spacing: 6) {
                    Text("下一根委托")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(AppColors.textPrimary)
                    Text("\(training.pendingOrders.count) 笔待成交")
                        .font(.system(size: 11))
                        .foregroundColor(AppColors.textSecondary)
                    Spacer(minLength: 8)
                    Text("下一根判定 · 触及委托价成交")
                        .font(.system(size: 11))
                        .foregroundColor(AppColors.textSecondary)
                }
                .padding(.horizontal, 16)
                .frame(height: 26)
                .background(AppColors.cardBackground)

                ForEach(training.pendingOrders) { o in
                    HStack(spacing: 8) {
                        if !training.isBlind {
                            Text(TrainSessionRecord.dateText(o.placedDate))
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundColor(AppColors.textSecondary)
                        }
                        Text(o.direction == .buy ? "买" : "卖")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundColor(Color.white)
                            .frame(width: 16, height: 14)
                            .background(RoundedRectangle(cornerRadius: 3)
                                .fill(o.direction == .buy ? AppColors.marketUp : AppColors.marketDown))
                        Text(SimFormat.price(o.price))
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundColor(AppColors.textSecondary)
                        Text("×\(SimFormat.shares(o.qty))")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundColor(AppColors.textSecondary)
                        Spacer(minLength: 8)
                        Text("待成交")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundColor(Color(.systemOrange))
                    }
                    .padding(.horizontal, 16)
                    .frame(height: 22)
                    .overlay(alignment: .bottom) {
                        Rectangle()
                            .fill(AppColors.separator)
                            .frame(height: 0.5)
                            .padding(.leading, 16)
                    }
                }

                if let reject = training.pendingRejectText {
                    Text(reject)
                        .font(.system(size: 11))
                        .foregroundColor(Color(.systemOrange))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 4)
                }
            }
        }
    }

    /// 单笔成交行：日期 · 买卖标记 · 成交价 × 数量 · 触发来源（条件单）· 已实现盈亏（买入为「—」）
    private func tradeRow(_ t: TrainTradeRecord) -> some View {
        HStack(spacing: 8) {
            if !training.isBlind {
                Text(t.tradeDateText)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundColor(AppColors.textSecondary)
            }
            Text(t.direction == .buy ? "买" : "卖")
                .font(.system(size: 10, weight: .bold))
                .foregroundColor(Color.white)
                .frame(width: 16, height: 14)
                .background(RoundedRectangle(cornerRadius: 3)
                    .fill(t.direction == .buy ? AppColors.marketUp : AppColors.marketDown))
            Text(SimFormat.price(t.price))
                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                .foregroundColor(AppColors.textPrimary)
            Text("×\(SimFormat.shares(t.qty))")
                .font(.system(size: 11, design: .monospaced))
                .foregroundColor(AppColors.textSecondary)
            if t.trigger == .cond {
                Text(t.condKind ?? "条件单")
                    .font(.system(size: 9))
                    .foregroundColor(Color(.systemOrange))
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            if let pnl = t.pnl {
                Text(SimFormat.signed(pnl))
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundColor(pnl >= 0 ? AppColors.marketUp : AppColors.marketDown)
            } else {
                Text("—")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundColor(AppColors.textSecondary)
            }
        }
        .padding(.horizontal, 16)
        .frame(height: 24)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(AppColors.separator)
                .frame(height: 0.5)
                .padding(.leading, 16)
        }
    }

    /// 条件单 / 预警入口：关面板后打开训练条件单管理页（浮层由 ContentView 根层承载）
    private var conditionEntryRow: some View {
        HStack(spacing: 10) {
            Button {
                onClose()
                TrainingCondRouter.shared.isPresented = true
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "bell.badge")
                        .font(.system(size: 12))
                    Text("条件单 / 预警")
                        .font(.system(size: 12.5, weight: .semibold))
                    if !training.monitoringConditions.isEmpty {
                        Text("\(training.monitoringConditions.count)")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundColor(Color.white)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Capsule().fill(AppColors.accent))
                    }
                }
                .foregroundColor(AppColors.accent)
                .frame(maxWidth: .infinity)
                .frame(height: 36)
                .background(RoundedRectangle(cornerRadius: 8).fill(AppColors.accent.opacity(0.1)))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("quickTraining.conds")
        }
        .padding(.horizontal, 16)
        .padding(.top, 6)
    }
}