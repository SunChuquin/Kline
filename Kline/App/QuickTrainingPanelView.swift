//
//  QuickTrainingPanelView.swift
//  Kline
//
//  训练下单 · 极简交易控制条（与快捷交易 QuickPanelBView 同步的布局与交互）
//  - 顶部一体化导航：训练下单标题 + 交易/持仓/委托 Tab + 条件单/预警入口 + 关闭；
//  - 训练信息行：标的名（双盲隐藏）/ 训练日 / 交易模式 / 交易笔数 / 完成态；
//  - 交易 Tab 固定无滚动三行：核心参数行 + 十档仓位比例行 + 紧凑资金信息与下单按钮同行；
//  - 下单只走 TrainingSessionController.placeTrade，不触碰模拟账户，所有既有校验/引擎结算保持原样；
//  - 持仓 Tab：当前训练持仓指标 + 成交记录（内部滚动）；委托 Tab：下一根委托队列（内部滚动）。
//

import SwiftUI
import Foundation

private func qtpProfitColor(_ value: Double) -> Color {
    if value > 0 { return AppColors.marketUp }
    if value < 0 { return AppColors.marketDown }
    return AppColors.textSecondary
}

struct QuickTrainingPanelView: View {
    let onClose: () -> Void

    @ObservedObject private var training = TrainingSessionController.shared
    @ObservedObject private var rules = SimTradeRulesProjection.shared
    @State private var isPricePicking = false

    private enum Segment: String, CaseIterable, Identifiable {
        case trade, position, order

        var id: String { rawValue }
        var title: String {
            switch self {
            case .trade:    return "交易"
            case .position: return "持仓"
            case .order:    return "委托"
            }
        }
    }

    @State private var segment: Segment = .trade
    @State private var direction: SimOrderDirection = .buy
    @State private var priceType: SimPriceType = .limit
    @State private var price: Double = 0
    @State private var priceText: String = ""
    @State private var qty: Int = 100
    @State private var qtyText: String = "100"
    @State private var didEditPrice = false
    @State private var selectedRatio: Double?
    @State private var errorText: String?
    @State private var successText: String?
    @State private var programmaticPriceText = ""
    @State private var programmaticQtyText = ""

    // MARK: 派生数据（训练账户口径）

    private var lastPrice: Double? { training.currentClose }
    private var effectivePrice: Double {
        priceType == .market ? (lastPrice ?? 0) : price
    }
    private var availableCash: Double { training.buyingPower }
    private var buyAvail: Int? {
        rules.affordableQty(cash: availableCash, price: effectivePrice)
    }
    private var sellAvail: Int? { training.sellableQty }
    private var availQty: Int? { direction.isBuy ? buyAvail : sellAvail }
    private var amount: Double { effectivePrice * Double(qty) }
    private var commission: Double? { rules.commission(amount: amount) }
    private var totalFee: Double? { rules.fee(amount: amount, direction: direction) }
    private var dirColor: Color { direction.isBuy ? AppColors.marketUp : AppColors.marketDown }

    // MARK: Body

    var body: some View {
        GeometryReader { geo in
            let wide = geo.size.width >= 600
            VStack(spacing: 0) {
                navBar
                Rectangle().fill(AppColors.separator).frame(height: 0.5)
                if let meta = training.meta {
                    infoStrip(meta: meta, wide: wide)
                    Rectangle().fill(AppColors.separator).frame(height: 0.5)
                    switch segment {
                    case .trade:    tradePage(wide: wide)
                    case .position: positionPage
                    case .order:    orderPage
                    }
                } else {
                    QuickHintLine(text: "暂无进行中的训练", topPadding: 36)
                }
            }
            .frame(width: geo.size.width, height: geo.size.height, alignment: .top)
        }
        .background(AppColors.cardBackground)
        .onAppear(perform: handleAppear)
        .onReceive(QuickTradePricePicker.shared.$isPicking) { picking in
            isPricePicking = picking
        }
        .onReceive(training.$trainingDate) { _ in
            // 训练日推进：未手动改价时委托价跟随训练日收盘价，并同步已选仓位比例
            if priceType == .limit, !didEditPrice, let close = training.currentClose {
                price = close
            }
            refreshPriceText()
            applySelectedRatioIfNeeded()
        }
        .onChange(of: availQty) { _ in
            applySelectedRatioIfNeeded()
        }
        .onChange(of: priceType) { _ in
            refreshPriceText()
            applySelectedRatioIfNeeded()
        }
    }

    private func handleAppear() {
        if price == 0, let close = training.currentClose { price = close }
        writeQtyText("\(qty)")
        refreshPriceText()
    }

    // MARK: - 顶部一体化导航

    private var navBar: some View {
        HStack(spacing: 0) {
            Text("训练下单")
                .font(.system(size: 14.5, weight: .heavy))
                .foregroundColor(AppColors.textPrimary)
                .fixedSize()
                .padding(.leading, 12)
                .padding(.trailing, 4)
            ForEach(Segment.allCases) { seg in
                segmentTab(seg)
            }
            Spacer(minLength: 2)
            conditionButton
            ToolbarIconButton(icon: "xmark", label: "关闭",
                              accessibilityIdentifier: "accessory.close") {
                if isPricePicking { QuickTradePricePicker.shared.cancel() }
                onClose()
            }
            .padding(.trailing, 2)
        }
        .frame(height: 40)
        .background(AppColors.cardBackground)
    }

    private func segmentTab(_ seg: Segment) -> some View {
        let selected = segment == seg
        let badge: Int = {
            switch seg {
            case .trade: return 0
            case .position: return training.positionQty > 0 ? 1 : 0
            case .order: return training.pendingOrders.count
            }
        }()
        return Button {
            switchSegment(seg)
        } label: {
            HStack(spacing: 3) {
                Text(seg.title)
                    .font(.system(size: 12.5, weight: selected ? .bold : .medium))
                if badge > 0 {
                    Text("\(badge)")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundColor(selected ? AppColors.accent : AppColors.textSecondary)
                        .padding(.horizontal, 3)
                        .frame(minWidth: 14, minHeight: 14)
                        .background(Capsule().fill(selected ? AppColors.selectedBackground : AppColors.cardHoverBackground))
                }
            }
            .foregroundColor(selected ? AppColors.accent : AppColors.textSecondary)
            .padding(.horizontal, 8)
            .frame(height: 40)
            .overlay(alignment: .bottom) {
                if selected {
                    Rectangle().fill(AppColors.accent).frame(height: 2).padding(.horizontal, 5)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("quickTraining.seg.\(seg.rawValue)")
    }

    /// 条件单 / 预警入口：保留原行为（关面板后打开训练条件单管理页）
    private var conditionButton: some View {
        let count = training.monitoringConditions.count
        return Button {
            if isPricePicking { QuickTradePricePicker.shared.cancel() }
            onClose()
            TrainingCondRouter.shared.isPresented = true
        } label: {
            ZStack(alignment: .topTrailing) {
                Image(systemName: "bell.badge")
                    .font(.system(size: 16, weight: .medium))
                    .foregroundColor(AppColors.textSecondary)
                    .frame(width: 34, height: 40)
                if count > 0 {
                    Text("\(count)")
                        .font(.system(size: 8, weight: .bold))
                        .foregroundColor(Color.white)
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .background(Capsule().fill(AppColors.accent))
                        .offset(x: 0, y: 4)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("条件单与预警")
        .accessibilityIdentifier("quickTraining.conds")
    }

    private func switchSegment(_ next: Segment) {
        guard next != segment else { return }
        if isPricePicking { QuickTradePricePicker.shared.cancel() }
        errorText = nil
        successText = nil
        withAnimation(.easeInOut(duration: 0.15)) { segment = next }
    }

    // MARK: - 训练信息行

    private func infoStrip(meta: MetaItem, wide: Bool) -> some View {
        HStack(spacing: 6) {
            Text(training.isBlind ? training.blindTitle : meta.name)
                .font(.system(size: 12, weight: .bold))
                .foregroundColor(AppColors.textPrimary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
            if !training.isBlind {
                if wide {
                    Text(meta.code)
                        .font(.system(size: 10))
                        .foregroundColor(AppColors.textSecondary)
                        .lineLimit(1)
                }
                Text("训练日 \(TrainSessionRecord.dateText(training.trainingDate))")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundColor(AppColors.textSecondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            Text(training.tradeMode.shortTitle)
                .font(.system(size: 9.5, weight: .semibold))
                .foregroundColor(AppColors.textSecondary)
                .padding(.horizontal, 5)
                .padding(.vertical, 1)
                .background(Capsule().fill(AppColors.cardHoverBackground))
                .lineLimit(1)
            if wide {
                Text(training.settlementRule.title)
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundColor(AppColors.textSecondary)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(Capsule().fill(AppColors.cardHoverBackground))
            }
            Text("已交易 \(training.trades.count) 笔")
                .font(.system(size: 10))
                .foregroundColor(AppColors.textSecondary)
                .lineLimit(1)
            if training.isFinished {
                Text("已完成")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundColor(AppColors.marketDown)
                    .lineLimit(1)
            }
            Spacer(minLength: 2)
        }
        .padding(.horizontal, wide ? 16 : 12)
        .frame(height: 24)
        .background(AppColors.cardBackground)
    }

    // MARK: - 交易 Tab（与快捷交易相同的固定三行，无滚动）

    private func tradePage(wide: Bool) -> some View {
        VStack(spacing: 0) {
            tradeControlRow(wide: wide)
                .padding(.horizontal, wide ? 16 : 12)
                .padding(.vertical, 7)
            ratioRow(wide: wide)
            Spacer(minLength: 0)
            QuickTradeFooter(
                isPicking: isPricePicking,
                direction: direction,
                availText: direction.isBuy
                    ? "可买 \(SimTradeRulesProjection.sharesText(buyAvail)) 股"
                    : "可卖 \(SimTradeRulesProjection.sharesText(sellAvail)) 股",
                cash: availableCash,
                amount: amount,
                commission: commission,
                totalFee: totalFee,
                errorText: errorText,
                successText: successText,
                submitTitle: submitTitle,
                dirColor: dirColor,
                showsAccountMenu: false,
                onSubmit: handleSubmitTap
            )
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    private var submitTitle: String {
        let action = training.tradeMode == .nextDayClose ? "\(direction.title)挂单" : direction.title
        return "\(action) · \(SimFormat.amount(amount))"
    }

    private func tradeControlRow(wide: Bool) -> some View {
        let h: CGFloat = 34
        let spacing: CGFloat = wide ? 5 : 2
        let stepW: CGFloat = wide ? 32 : 24
        let pickW: CGFloat = wide ? 34 : 25
        let toggleW: CGFloat = wide ? 44 : 26
        let typeW: CGFloat = wide ? 36 : 23
        let labelFont: CGFloat = wide ? 12 : 10
        let inputFont: CGFloat = wide ? 14 : 11.5
        return HStack(spacing: spacing) {
            directionToggle(width: toggleW, height: h, font: labelFont)
            priceTypeToggle(width: typeW, height: h, font: labelFont)
            priceField(height: h, font: inputFont, wide: wide)
            QuickStepButton(icon: "minus", label: "价格减", width: stepW, height: h,
                            enabled: priceType == .limit) { stepPrice(-rules.priceTick) }
            QuickStepButton(icon: "plus", label: "价格加", width: stepW, height: h,
                            enabled: priceType == .limit) { stepPrice(rules.priceTick) }
            Button {
                beginPricePick()
            } label: {
                Image(systemName: "scope")
                    .font(.system(size: wide ? 14 : 13, weight: .semibold))
                    .foregroundColor(isPricePicking ? Color.white : AppColors.accent)
                    .frame(width: pickW, height: h)
                    .background(RoundedRectangle(cornerRadius: 7)
                        .fill(isPricePicking ? AppColors.accent : AppColors.cardHoverBackground))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("图表选价")
            .accessibilityIdentifier("quickTraining.pickPrice")
            qtyField(height: h, font: inputFont, wide: wide)
            QuickStepButton(icon: "minus", label: "数量减", width: stepW, height: h) {
                stepQty(-rules.lotSize)
            }
            QuickStepButton(icon: "plus", label: "数量加", width: stepW, height: h) {
                stepQty(rules.lotSize)
            }
        }
    }

    private func directionToggle(width: CGFloat, height: CGFloat, font: CGFloat) -> some View {
        HStack(spacing: 1) {
            directionSegment(title: "买入", selected: direction.isBuy,
                             activeColor: AppColors.marketUp, width: width, height: height, font: font) {
                setDirection(.buy)
            }
            directionSegment(title: "卖出", selected: !direction.isBuy,
                             activeColor: AppColors.marketDown, width: width, height: height, font: font) {
                setDirection(.sell)
            }
        }
        .padding(2)
        .frame(height: height)
        .background(RoundedRectangle(cornerRadius: 8).fill(AppColors.cardHoverBackground))
    }

    private func directionSegment(title: String, selected: Bool, activeColor: Color,
                                  width: CGFloat, height: CGFloat, font: CGFloat,
                                  action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: font, weight: selected ? .bold : .medium))
                .foregroundColor(selected ? Color.white : AppColors.textSecondary)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
                .frame(width: width, height: height - 4)
                .background(RoundedRectangle(cornerRadius: 6).fill(selected ? activeColor : Color.clear))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func priceTypeToggle(width: CGFloat, height: CGFloat, font: CGFloat) -> some View {
        HStack(spacing: 1) {
            priceTypeSegment(title: "限价", type: .limit, width: width, height: height, font: font)
            priceTypeSegment(title: "市价", type: .market, width: width, height: height, font: font)
        }
        .padding(2)
        .frame(height: height)
        .background(RoundedRectangle(cornerRadius: 8).fill(AppColors.cardHoverBackground))
    }

    private func priceTypeSegment(title: String, type: SimPriceType,
                                  width: CGFloat, height: CGFloat, font: CGFloat) -> some View {
        let selected = priceType == type
        return Button {
            priceType = type
            errorText = nil
            successText = nil
        } label: {
            Text(title)
                .font(.system(size: font, weight: selected ? .semibold : .regular))
                .foregroundColor(selected ? AppColors.accent : AppColors.textSecondary)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
                .frame(width: width, height: height - 4)
                .background(RoundedRectangle(cornerRadius: 6)
                    .fill(selected ? AppColors.selectedBackground : Color.clear))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(type == .limit ? "限价" : "市价")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func priceField(height: CGFloat, font: CGFloat, wide: Bool) -> some View {
        HStack(spacing: 1) {
            Text("价")
                .font(.system(size: 9, weight: .medium))
                .foregroundColor(AppColors.textTertiary)
            TextField("0.00", text: $priceText)
                .textFieldStyle(.plain)
                .keyboardType(.decimalPad)
                .multilineTextAlignment(.center)
                .font(.system(size: font, weight: .bold, design: .monospaced))
                .foregroundColor(priceType == .limit ? AppColors.textPrimary : AppColors.textSecondary)
                .lineLimit(1)
                .onChange(of: priceText) { newValue in handlePriceTextChange(newValue) }
                .accessibilityIdentifier("quickTraining.price")
        }
        .padding(.horizontal, wide ? 5 : 2)
        .frame(maxWidth: .infinity)
        .frame(height: height)
        .background(RoundedRectangle(cornerRadius: 7).fill(AppColors.cardHoverBackground))
        .overlay(
            RoundedRectangle(cornerRadius: 7)
                .stroke(isPricePicking ? AppColors.accent : Color.clear, lineWidth: 1.2)
        )
        .opacity(priceType == .limit ? 1 : 0.65)
        .disabled(priceType != .limit)
    }

    private func qtyField(height: CGFloat, font: CGFloat, wide: Bool) -> some View {
        HStack(spacing: 1) {
            Text("量")
                .font(.system(size: 9, weight: .medium))
                .foregroundColor(AppColors.textTertiary)
            TextField("0", text: $qtyText)
                .textFieldStyle(.plain)
                .keyboardType(.numberPad)
                .multilineTextAlignment(.center)
                .font(.system(size: font, weight: .bold, design: .monospaced))
                .foregroundColor(AppColors.textPrimary)
                .lineLimit(1)
                .onChange(of: qtyText) { newValue in handleQtyTextChange(newValue) }
                .accessibilityIdentifier("quickTraining.qty")
        }
        .padding(.horizontal, wide ? 5 : 2)
        .frame(maxWidth: .infinity)
        .frame(height: height)
        .background(RoundedRectangle(cornerRadius: 7).fill(AppColors.cardHoverBackground))
    }

    private func ratioRow(wide: Bool) -> some View {
        HStack(spacing: wide ? 5 : 3) {
            ForEach(Array(QuickPanelBView.positionRatios.enumerated()), id: \.offset) { _, item in
                let selected = selectedRatio.map { abs($0 - item.ratio) < 0.0001 } ?? false
                Button {
                    applyRatio(item.ratio)
                } label: {
                    Text(item.title)
                        .font(.system(size: wide ? 12 : 10.5, weight: selected ? .semibold : .regular))
                        .foregroundColor(selected ? AppColors.accent : AppColors.textSecondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                        .frame(maxWidth: .infinity)
                        .frame(height: wide ? 30 : 28)
                        .background(RoundedRectangle(cornerRadius: 5)
                            .fill(selected ? AppColors.selectedBackground : AppColors.cardHoverBackground))
                        .overlay(
                            RoundedRectangle(cornerRadius: 5)
                                .stroke(selected ? AppColors.accent.opacity(0.65) : Color.clear, lineWidth: 1)
                        )
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("仓位 \(item.title)")
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .padding(.horizontal, wide ? 16 : 12)
        .padding(.vertical, 5)
    }

    // MARK: - 持仓 Tab（当前训练持仓 + 成交记录，内部滚动）

    private var positionPage: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(spacing: 0) {
                positionSummary
                Rectangle().fill(AppColors.separator).frame(height: 0.5)
                tradeHistorySection
            }
        }
    }

    private var positionSummary: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Text("当前持仓")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(AppColors.textPrimary)
                Spacer(minLength: 6)
                if training.positionQty > 0 {
                    QuickOutlineButton(title: "卖出", color: AppColors.marketDown, width: 44, height: 22) {
                        sellFromPosition()
                    }
                }
            }
            if training.positionQty > 0 {
                let floating = training.floatingPnl ?? 0
                let profitColor = qtpProfitColor(floating)
                HStack(spacing: 8) {
                    trMetric("持仓", SimFormat.shares(training.positionQty), color: AppColors.textPrimary)
                    trMetric("可卖", SimFormat.shares(training.sellableQty), color: AppColors.accent, emphasized: true)
                    trMetric("均价", SimFormat.price(training.avgCost), color: AppColors.textPrimary)
                    trMetric("浮动盈亏", SimFormat.signed(floating), color: profitColor, emphasized: true)
                }
                HStack(spacing: 8) {
                    if training.lockedQty > 0 {
                        Text("锁定 \(SimFormat.shares(training.lockedQty)) 股")
                            .font(.system(size: 10))
                            .foregroundColor(Color(.systemOrange))
                    }
                    Text("\(training.accountType.title) · 可用 \(SimFormat.amount(training.buyingPower))")
                        .font(.system(size: 10))
                        .foregroundColor(AppColors.textSecondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                    Spacer(minLength: 2)
                }
            } else {
                HStack(spacing: 8) {
                    Text("空仓")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundColor(AppColors.textSecondary)
                    Spacer(minLength: 6)
                    Text("\(training.accountType.title) · 可用 \(SimFormat.amount(training.buyingPower))")
                        .font(.system(size: 10))
                        .foregroundColor(AppColors.textSecondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
        .background(AppColors.cardBackground)
    }

    private func trMetric(_ title: String, _ value: String,
                          color: Color, emphasized: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(title)
                .font(.system(size: 9.5))
                .foregroundColor(AppColors.textTertiary)
            Text(value)
                .font(.system(size: 11, weight: emphasized ? .semibold : .medium, design: .monospaced))
                .foregroundColor(color)
                .lineLimit(1)
                .minimumScaleFactor(0.65)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var tradeHistorySection: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Text("成交记录")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundColor(AppColors.textPrimary)
                Text("\(training.trades.count) 笔")
                    .font(.system(size: 10.5))
                    .foregroundColor(AppColors.textSecondary)
                Spacer(minLength: 8)
                let realized = training.trades.reduce(0.0) { $0 + ($1.pnl ?? -$1.fee) }
                Text("已实现 \(SimFormat.signed(realized))")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundColor(realized >= 0 ? AppColors.marketUp : AppColors.marketDown)
            }
            .padding(.horizontal, 14)
            .frame(height: 26)
            .background(AppColors.cardBackground)

            if training.trades.isEmpty {
                Text("本次训练暂无成交")
                    .font(.system(size: 11))
                    .foregroundColor(AppColors.textSecondary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
            } else {
                LazyVStack(spacing: 0) {
                    ForEach(training.trades.reversed()) { t in
                        tradeRow(t)
                    }
                }
            }
        }
    }

    private func tradeRow(_ t: TrainTradeRecord) -> some View {
        HStack(spacing: 8) {
            if !training.isBlind {
                Text(t.tradeDateText)
                    .font(.system(size: 10.5, design: .monospaced))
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
                .font(.system(size: 10.5, design: .monospaced))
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
        .padding(.horizontal, 14)
        .frame(height: 24)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(AppColors.separator)
                .frame(height: 0.5)
                .padding(.leading, 14)
        }
    }

    // MARK: - 委托 Tab（下一根委托队列，内部滚动）

    @ViewBuilder
    private var orderPage: some View {
        if training.pendingOrders.isEmpty && training.pendingRejectText == nil {
            QuickHintLine(text: training.tradeMode == .nextDayClose
                          ? "暂无下一根委托"
                          : "当根收盘成交模式，无下一根委托", topPadding: 32)
        } else {
            ScrollView(.vertical, showsIndicators: false) {
                VStack(spacing: 0) {
                    HStack(spacing: 6) {
                        Text("下一根委托")
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundColor(AppColors.textPrimary)
                        Text("\(training.pendingOrders.count) 笔待成交")
                            .font(.system(size: 10.5))
                            .foregroundColor(AppColors.textSecondary)
                        Spacer(minLength: 8)
                        Text("触及委托价成交")
                            .font(.system(size: 10.5))
                            .foregroundColor(AppColors.textSecondary)
                    }
                    .padding(.horizontal, 14)
                    .frame(height: 26)
                    .background(AppColors.cardBackground)

                    ForEach(training.pendingOrders) { o in
                        HStack(spacing: 8) {
                            if !training.isBlind {
                                Text(TrainSessionRecord.dateText(o.placedDate))
                                    .font(.system(size: 10.5, design: .monospaced))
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
                                .foregroundColor(AppColors.textPrimary)
                            Text("×\(SimFormat.shares(o.qty))")
                                .font(.system(size: 10.5, design: .monospaced))
                                .foregroundColor(AppColors.textSecondary)
                            Spacer(minLength: 8)
                            Text("待成交")
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundColor(Color(.systemOrange))
                        }
                        .padding(.horizontal, 14)
                        .frame(height: 24)
                        .overlay(alignment: .bottom) {
                            Rectangle()
                                .fill(AppColors.separator)
                                .frame(height: 0.5)
                                .padding(.leading, 14)
                        }
                    }

                    if let reject = training.pendingRejectText {
                        Text(reject)
                            .font(.system(size: 10.5))
                            .foregroundColor(Color(.systemOrange))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 5)
                    }
                }
            }
        }
    }

    // MARK: - 行为（与 TradeTicketView 训练口径一致；下单走 TrainingSessionController.placeTrade）

    private func writePriceText(_ text: String) {
        programmaticPriceText = text
        priceText = text
    }

    private func writeQtyText(_ text: String) {
        programmaticQtyText = text
        qtyText = text
    }

    private func refreshPriceText() {
        if priceType == .market {
            writePriceText(lastPrice.map { SimFormat.price($0) } ?? "0.00")
        } else {
            guard !didEditPrice else { return }
            writePriceText(SimFormat.price(price))
        }
    }

    private func handlePriceTextChange(_ newValue: String) {
        guard newValue != programmaticPriceText else { return }
        didEditPrice = true
        errorText = nil
        successText = nil
        let cleaned = newValue.filter { $0.isNumber || $0 == "." }
        if cleaned != newValue { writePriceText(cleaned) }
        price = Double(cleaned) ?? 0
        applySelectedRatioIfNeeded()
    }

    private func handleQtyTextChange(_ newValue: String) {
        guard newValue != programmaticQtyText else { return }
        let cleaned = newValue.filter { $0.isNumber }
        if cleaned != newValue { writeQtyText(cleaned) }
        qty = max(0, Int(cleaned) ?? 0)
        selectedRatio = nil
        errorText = nil
        successText = nil
    }

    private func stepPrice(_ delta: Double) {
        guard priceType == .limit else { return }
        didEditPrice = true
        let base = price > 0 ? price : (lastPrice ?? 0)
        price = quantizePrice(max(0.01, base + delta))
        writePriceText(SimFormat.price(price))
        errorText = nil
        successText = nil
        applySelectedRatioIfNeeded()
    }

    private func stepQty(_ delta: Int) {
        qty = max(0, qty + delta)
        writeQtyText("\(qty)")
        selectedRatio = nil
        errorText = nil
        successText = nil
    }

    private func quantizePrice(_ value: Double) -> Double {
        let t = max(rules.priceTick, 0.0001)
        let decimals = max(0, min(6, Int((-log10(t)).rounded())))
        let scale = pow(10.0, Double(decimals))
        return (value * scale).rounded() / scale
    }

    private func ratioQty(_ ratio: Double, from available: Int) -> Int {
        let lot = max(rules.lotSize, 1)
        guard available > 0 else { return 0 }
        let raw = Int((Double(available) * ratio).rounded(.down))
        return max(0, raw / lot * lot)
    }

    private func applyRatio(_ ratio: Double) {
        selectedRatio = ratio
        errorText = nil
        successText = nil
        let computed = ratioQty(ratio, from: availQty ?? 0)
        qty = computed
        writeQtyText("\(computed)")
    }

    private func applySelectedRatioIfNeeded() {
        guard let ratio = selectedRatio else { return }
        let computed = ratioQty(ratio, from: availQty ?? 0)
        if computed != qty {
            qty = computed
            writeQtyText("\(computed)")
        }
    }

    private func setDirection(_ next: SimOrderDirection) {
        guard next != direction else { return }
        direction = next
        errorText = nil
        successText = nil
        if let ratio = selectedRatio {
            let computed = ratioQty(ratio, from: availQty ?? 0)
            qty = computed
            writeQtyText("\(computed)")
            return
        }
        let lot = max(rules.lotSize, 1)
        if next == .sell {
            let maxSell = max(0, (sellAvail ?? 0) / lot * lot)
            if qty > maxSell { qty = maxSell }
            if qty == 0, maxSell > 0 { qty = min(max(lot * 100, lot), maxSell) }
        } else if qty == 0 {
            qty = lot * 100
        }
        writeQtyText("\(qty)")
    }

    private func sellFromPosition() {
        let lot = max(rules.lotSize, 1)
        direction = .sell
        priceType = .limit
        selectedRatio = nil
        errorText = nil
        successText = nil
        if let close = training.currentClose, close > 0 {
            price = close
            didEditPrice = false
            writePriceText(SimFormat.price(close))
        }
        let q = max(0, training.sellableQty / lot * lot)
        qty = q
        writeQtyText("\(q)")
        segment = .trade
    }

    private func beginPricePick() {
        if priceType != .limit {
            priceType = .limit
            refreshPriceText()
        }
        errorText = nil
        successText = nil
        QuickTradePricePicker.shared.begin(initialPrice: max(price, lastPrice ?? 0),
                                           tick: rules.priceTick) { picked in
            didEditPrice = true
            price = picked
            writePriceText(SimFormat.price(picked))
            errorText = nil
            successText = nil
            applySelectedRatioIfNeeded()
        }
    }

    private func handleSubmitTap() {
        submitOrder()
    }

    private func submitOrder() {
        errorText = nil
        successText = nil
        let dir = direction
        let q = qty
        let limitPrice = effectivePrice
        Task {
            if let reason = await training.placeTrade(direction: dir, qty: q, note: "",
                                                      limitPrice: limitPrice) {
                errorText = reason
            } else {
                successText = training.tradeMode == .nextDayClose
                    ? "已挂单 · 下一根触及委托价成交"
                    : "已成交"
            }
        }
    }
}
