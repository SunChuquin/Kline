//
//  QuickPanelBView.swift
//  Kline
//
//  快捷交易 · 极简交易控制条（最终改版）
//  - 顶部一体化导航：标题 + 交易/持仓/委托 Tab + 交易设置 + 关闭；
//  - 交易 Tab 固定无滚动三行：核心参数行（买卖/限价市价/委托价±/选价/数量±）
//    + 十档仓位比例行（1/10…全仓，蓝色选中态）+ 资金信息与紧凑下单按钮同行；
//  - 删除行情摘要、迷你图、价格百分比/涨跌停快捷按钮等冗余内容，不重复展示 K 线已有信息；
//  - 十字光标选价支持当前页任意周期图表（周/月/季/年及未来新增周期），
//    以用户实际操作的图表自己的坐标/价格轴为准，通过 QuickTradePricePicker 令牌区分来源；
//  - 所有颜色复用 AppColors 语义 Token，自动适配明暗主题；下单仍走 SimStore.submit 原有校验。
//

import SwiftUI
import Foundation

// MARK: - 文件内助手

private func qpProfitColor(_ value: Double) -> Color {
    if value > 0 { return AppColors.marketUp }
    if value < 0 { return AppColors.marketDown }
    return AppColors.textSecondary
}

@MainActor
private func qpMetaItem(metaID: Int, code: String, name: String) -> MetaItem {
    SimQuoteCenter.meta(metaID: metaID)
        ?? MetaItem(id: metaID, file: "", code: code, name: name,
                    type: "", firstDate: nil, lastDate: nil)
}

// MARK: - 快捷交易控制条

struct QuickPanelBView: View {
    let onClose: () -> Void

    // MARK: 数据源

    @ObservedObject private var store = SimStore.shared
    @ObservedObject private var detailRouter = DetailRouter.shared
    @ObservedObject private var rowCache = MarketRowCache.shared
    @ObservedObject private var dbm = DatabaseManager.shared
    @ObservedObject private var rules = SimTradeRulesProjection.shared
    @State private var isPricePicking = false

    // MARK: UI 状态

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

    /// 仓位快捷十档（比例按可用资金/可卖数量计算，不做当前数量乘法）
    /// 训练下单面板复用同一份比例档位定义，保持两处一致
    static let positionRatios: [(title: String, ratio: Double)] = [
        ("1/10", 0.10),
        ("1/8",  0.125),
        ("1/6",  1.0 / 6.0),
        ("1/5",  0.20),
        ("1/4",  0.25),
        ("1/3",  1.0 / 3.0),
        ("1/2",  0.50),
        ("2/3",  2.0 / 3.0),
        ("3/4",  0.75),
        ("全仓",  1.0),
    ]

    @State private var segment: Segment = .trade
    @State private var pickedMeta: MetaItem?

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
    @State private var showSellConfirm = false
    @State private var programmaticPriceText = ""
    @State private var programmaticQtyText = ""
    @AppStorage("quickPanel.confirmSell") private var confirmSellBeforeOrder = false

    // MARK: 派生数据

    private var concreteAccountID: UUID? {
        guard let id = store.selectedAccountID, id != SimStore.allAccountID,
              store.account(id: id) != nil else { return nil }
        return id
    }

    private var account: SimAccount? {
        concreteAccountID.flatMap { store.account(id: $0) }
    }

    private var positions: [SimPosition] {
        store.positions(accountID: store.queryAccountID)
    }

    private var activeOrders: [SimOrder] {
        store.activeOrders(accountID: store.queryAccountID)
    }

    private var allOrders: [SimOrder] {
        store.orders(accountID: store.queryAccountID)
    }

    private var defaultMeta: MetaItem? {
        if let position = store.positions(accountID: concreteAccountID).first {
            return qpMetaItem(metaID: position.metaID, code: position.code, name: position.name)
        }
        return dbm.metaList.first
    }

    private var tradeMeta: MetaItem? {
        pickedMeta ?? detailRouter.item ?? defaultMeta
    }

    private var metaID: Int { tradeMeta?.id ?? 0 }

    private var lastPrice: Double? {
        tradeMeta.flatMap { SimQuoteCenter.lastPrice(metaID: $0.id) }
    }

    private var effectivePrice: Double {
        priceType == .market ? (lastPrice ?? 0) : price
    }

    private var position: SimPosition? {
        guard let accountID = concreteAccountID else { return nil }
        return store.position(accountID: accountID, metaID: metaID)
    }

    /// 具体账户可用资金（下单/仓位计算用）
    private var availableCash: Double { account?.cash ?? 0 }
    /// 展示用可用资金（全部账户汇总时显示汇总现金）
    private var displayCash: Double {
        concreteAccountID != nil ? availableCash : store.summary(accountID: nil).cash
    }
    private var buyAvail: Int? {
        guard concreteAccountID != nil else { return nil }
        return rules.affordableQty(cash: availableCash, price: effectivePrice)
    }
    private var sellAvail: Int? { rules.sellableQty(position: position) }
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
                switch segment {
                case .trade:    tradePage(wide: wide)
                case .position: positionPage
                case .order:    orderPage
                }
            }
            .frame(width: geo.size.width, height: geo.size.height, alignment: .top)
        }
        .background(AppColors.cardBackground)
        .onAppear(perform: handleAppear)
        .onReceive(QuickTradePricePicker.shared.$isPicking) { picking in
            isPricePicking = picking
        }
        .onChange(of: lastPrice) { newValue in
            guard priceType == .limit, !didEditPrice, let value = newValue else {
                if priceType == .market { refreshPriceText() }
                return
            }
            price = value
            writePriceText(SimFormat.price(value))
            applySelectedRatioIfNeeded()
        }
        .onChange(of: availQty) { _ in
            // 可用资金/可卖数量变化（行情价、账户切换、规则就绪）时，已选比例同步重算
            applySelectedRatioIfNeeded()
        }
        .confirmationDialog(
            "确认卖出 \(tradeMeta?.name ?? "") \(SimFormat.shares(qty)) 股？",
            isPresented: $showSellConfirm, titleVisibility: .visible
        ) {
            Button("确认卖出", role: .destructive) { submitOrder() }
            Button("取消", role: .cancel) { }
        }
    }

    private func handleAppear() {
        Task { await store.prepareQuotes() }
        refreshMetaQuote()
        if price == 0, let last = lastPrice { price = last }
        writeQtyText("\(qty)")
        refreshPriceText()
    }

    private func refreshMetaQuote() {
        guard let meta = tradeMeta else { return }
        Task { await rowCache.refreshTradingQuotes(for: [meta.id]) }
    }

    // MARK: - 顶部一体化导航（标题 + Tab + 设置 + 关闭）

    private var navBar: some View {
        HStack(spacing: 0) {
            Text("快捷交易")
                .font(.system(size: 14.5, weight: .heavy))
                .foregroundColor(AppColors.textPrimary)
                .fixedSize()
                .padding(.leading, 12)
                .padding(.trailing, 4)
            ForEach(Segment.allCases) { seg in
                segmentTab(seg)
            }
            Spacer(minLength: 2)
            settingsMenu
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
            case .position: return positions.count
            case .order: return activeOrders.count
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
        .accessibilityIdentifier("quickPanel.seg.\(seg.rawValue)")
    }

    private var settingsMenu: some View {
        Menu {
            Button {
                priceType = .limit
                didEditPrice = false
                if let last = lastPrice { price = last }
                refreshPriceText()
                applySelectedRatioIfNeeded()
                errorText = nil
                successText = nil
            } label: {
                Label("委托价恢复跟随最新价", systemImage: "arrow.triangle.2.circlepath")
            }
            Button {
                selectedRatio = nil
            } label: {
                Label("取消仓位比例选中", systemImage: "xmark.square")
            }
            Button {
                confirmSellBeforeOrder.toggle()
            } label: {
                Label(confirmSellBeforeOrder ? "关闭卖出前确认" : "开启卖出前确认",
                      systemImage: confirmSellBeforeOrder ? "checkmark.shield.fill" : "checkmark.shield")
            }
        } label: {
            Image(systemName: "gearshape")
                .font(.system(size: 18, weight: .regular))
                .foregroundColor(AppColors.textSecondary)
                .frame(width: 40, height: 40)
                .contentShape(Rectangle())
        }
        .accessibilityLabel("交易设置")
        .accessibilityIdentifier("quickPanel.settings")
    }

    private func switchSegment(_ next: Segment) {
        guard next != segment else { return }
        if isPricePicking { QuickTradePricePicker.shared.cancel() }
        errorText = nil
        successText = nil
        withAnimation(.easeInOut(duration: 0.15)) { segment = next }
    }

    // MARK: - 交易 Tab（固定三行，无纵向滚动）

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
                cash: displayCash,
                amount: amount,
                commission: commission,
                totalFee: totalFee,
                errorText: errorText,
                successText: successText,
                submitTitle: "\(direction.title) · \(SimFormat.amount(amount))",
                dirColor: dirColor,
                onSubmit: handleSubmitTap
            )
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    /// 第一行：买卖切换 / 限价市价 / 委托价输入 / 价格−＋ / 十字光标选价 / 数量输入 / 数量−＋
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
            .accessibilityIdentifier("quickTrade.pickPrice")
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
            refreshPriceText()
            applySelectedRatioIfNeeded()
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
                .accessibilityIdentifier("quickTrade.price")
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
                .accessibilityIdentifier("quickTrade.qty")
        }
        .padding(.horizontal, wide ? 5 : 2)
        .frame(maxWidth: .infinity)
        .frame(height: height)
        .background(RoundedRectangle(cornerRadius: 7).fill(AppColors.cardHoverBackground))
    }

    /// 第二行：十档仓位快捷（蓝色选中态）
    private func ratioRow(wide: Bool) -> some View {
        HStack(spacing: wide ? 5 : 3) {
            ForEach(Array(Self.positionRatios.enumerated()), id: \.offset) { _, item in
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

    // MARK: - 持仓 Tab（列表内部滚动）

    @ViewBuilder
    private var positionPage: some View {
        let list = positions
        if list.isEmpty {
            QuickHintLine(text: "暂无持仓", topPadding: 36)
        } else {
            ScrollView(.vertical, showsIndicators: false) {
                LazyVStack(spacing: 0) {
                    ForEach(list) { position in
                        positionRow(position)
                        Rectangle().fill(AppColors.separator).frame(height: 0.5)
                    }
                }
            }
        }
    }

    private func positionRow(_ position: SimPosition) -> some View {
        let snap = store.snapshot(for: position)
        let sellable = rules.sellableQty(position: position) ?? position.availableQty
        let profitColor = qpProfitColor(snap.profit)
        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Text(position.name)
                    .font(.system(size: 13, weight: .bold))
                    .foregroundColor(AppColors.textPrimary)
                    .lineLimit(1)
                Text(position.code)
                    .font(.system(size: 10.5))
                    .foregroundColor(AppColors.textSecondary)
                    .lineLimit(1)
                Spacer(minLength: 6)
                QuickOutlineButton(title: "卖出", color: AppColors.marketDown, width: 44, height: 24) {
                    sellFromPosition(position)
                }
            }
            HStack(spacing: 8) {
                posMetric("持仓", SimFormat.shares(position.qty), color: AppColors.textPrimary)
                posMetric("可卖", SimFormat.shares(sellable), color: AppColors.accent, emphasized: true)
                posMetric("成本", SimFormat.price(position.costPrice), color: AppColors.textPrimary)
                posMetric("浮动盈亏", SimFormat.signed(snap.profit), color: profitColor, emphasized: true)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
        .background(AppColors.cardBackground)
    }

    private func posMetric(_ title: String, _ value: String,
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

    private func sellFromPosition(_ position: SimPosition) {
        let lot = max(rules.lotSize, 1)
        if store.selectedAccountID == SimStore.allAccountID {
            store.selectedAccountID = position.accountID
        }
        let meta = qpMetaItem(metaID: position.metaID, code: position.code, name: position.name)
        pickedMeta = meta
        direction = .sell
        priceType = .limit
        didEditPrice = false
        selectedRatio = nil
        errorText = nil
        successText = nil
        if let last = SimQuoteCenter.lastPrice(metaID: position.metaID), last > 0 {
            price = last
        } else {
            price = position.costPrice
        }
        writePriceText(SimFormat.price(price))
        refreshMetaQuote()
        let fallbackQty = max(lot, ((rules.sellableQty(position: position) ?? position.availableQty) / lot) * lot)
        qty = fallbackQty
        writeQtyText("\(qty)")
        segment = .trade
        Task { @MainActor in
            if let sellable = await rules.sellableQtyAsync(position: position) {
                let q = max(0, sellable / lot * lot)
                qty = q
                writeQtyText("\(q)")
            }
        }
    }

    // MARK: - 委托 Tab（列表内部滚动）

    @ViewBuilder
    private var orderPage: some View {
        let list = allOrders
        if list.isEmpty {
            QuickHintLine(text: "暂无委托", topPadding: 36)
        } else {
            VStack(spacing: 0) {
                if !activeOrders.isEmpty {
                    HStack(spacing: 8) {
                        Text("在途委托 \(activeOrders.count) 笔")
                            .font(.system(size: 11))
                            .foregroundColor(AppColors.textSecondary)
                        Spacer(minLength: 8)
                        QuickOutlineButton(title: "全部撤单", color: AppColors.marketDown, width: 62, height: 24) {
                            Task { _ = await store.cancelAll(accountID: store.queryAccountID) }
                        }
                    }
                    .padding(.horizontal, 14)
                    .frame(height: 30)
                    .background(AppColors.pageBackground)
                    Rectangle().fill(AppColors.separator).frame(height: 0.5)
                }
                ScrollView(.vertical, showsIndicators: false) {
                    LazyVStack(spacing: 0) {
                        ForEach(Array(list.prefix(80))) { order in
                            orderRow(order)
                            Rectangle().fill(AppColors.separator).frame(height: 0.5)
                        }
                    }
                }
            }
        }
    }

    private func orderRow(_ order: SimOrder) -> some View {
        let unfilled = max(0, order.qty - order.filledQty)
        let statusColor: Color = {
            if order.status.isActive { return AppColors.statusWarning }
            if order.status == .filled { return AppColors.statusSuccess }
            return AppColors.textTertiary
        }()
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                QuickDirectionTag(direction: order.direction)
                Text(order.name)
                    .font(.system(size: 12.5, weight: .bold))
                    .foregroundColor(AppColors.textPrimary)
                    .lineLimit(1)
                Text(order.code)
                    .font(.system(size: 10.5))
                    .foregroundColor(AppColors.textSecondary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Text(order.status.title)
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundColor(statusColor)
                if order.status.isActive {
                    QuickOutlineButton(title: "撤单", color: AppColors.accent, width: 40, height: 22) {
                        Task { await store.cancelOrder(id: order.id) }
                    }
                }
            }
            HStack(spacing: 10) {
                orderField("委托价", order.priceType == .market
                           ? "市价"
                           : (order.price.map { SimFormat.price($0) } ?? "—"))
                orderField("委托量", SimFormat.shares(order.qty))
                orderField("已成交", SimFormat.shares(order.filledQty))
                orderField("未成交", SimFormat.shares(unfilled))
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
        .background(AppColors.cardBackground)
    }

    private func orderField(_ title: String, _ value: String) -> some View {
        HStack(spacing: 3) {
            Text(title)
                .font(.system(size: 9.5))
                .foregroundColor(AppColors.textTertiary)
            Text(value)
                .font(.system(size: 11, weight: .medium, design: .monospaced))
                .foregroundColor(AppColors.textPrimary)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
        }
    }

    // MARK: - 表单行为（与 TradeTicketView 同口径）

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
        // 用户手动修改数量：取消仓位比例选中态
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

    /// 选择仓位比例：基于当前方向实际可买资金 / 可卖持仓计算合法整手数量
    private func applyRatio(_ ratio: Double) {
        selectedRatio = ratio
        errorText = nil
        successText = nil
        let computed = ratioQty(ratio, from: availQty ?? 0)
        qty = computed
        writeQtyText("\(computed)")
    }

    /// 已选仓位比例时，价格/可用资金/可卖数量变化后同步重算数量；未选比例不动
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
            if let sellable = sellAvail {
                let maxSell = max(0, sellable / lot * lot)
                if qty > maxSell { qty = maxSell }
                if qty == 0, maxSell > 0 { qty = min(max(lot * 100, lot), maxSell) }
            } else if qty == 0 {
                qty = lot * 100
            }
        } else if qty == 0 {
            qty = lot * 100
        }
        writeQtyText("\(qty)")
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
        if direction == .sell, confirmSellBeforeOrder {
            showSellConfirm = true
        } else {
            submitOrder()
        }
    }

    private func submitOrder() {
        errorText = nil
        successText = nil
        guard let accountID = concreteAccountID, let meta = tradeMeta else {
            errorText = "请先选择具体账户并确认标的"
            return
        }
        let draft = SimOrderDraft(accountID: accountID,
                                  metaID: meta.id,
                                  code: meta.code,
                                  name: meta.name,
                                  direction: direction,
                                  priceType: priceType,
                                  price: priceType == .limit ? price : nil,
                                  qty: qty)
        Task {
            switch await store.submit(draft) {
            case .success(let order):
                successText = "已提交\(order.direction.title) \(SimFormat.price(order.price ?? effectivePrice)) × \(SimFormat.shares(order.qty))"
                refreshMetaQuote()
            case .failure(let rejection):
                errorText = rejection.message
            }
        }
    }
}

// MARK: - 紧凑步进按钮（普通/训练下单面板共用）

struct QuickStepButton: View {
    let icon: String
    let label: String
    let width: CGFloat
    let height: CGFloat
    var enabled: Bool = true
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 11, weight: .bold))
                .foregroundColor(enabled ? AppColors.textPrimary : AppColors.textTertiary)
                .frame(width: width, height: height)
                .background(RoundedRectangle(cornerRadius: 7).fill(AppColors.cardHoverBackground))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .accessibilityLabel(label)
    }
}

// MARK: - 底部紧凑信息 + 下单 / 选价操作区（固定高度，不随内容增长；普通/训练共用）

struct QuickTradeFooter: View {
    let isPicking: Bool
    let direction: SimOrderDirection
    let availText: String
    let cash: Double
    let amount: Double
    let commission: Double?
    let totalFee: Double?
    let errorText: String?
    let successText: String?
    let submitTitle: String
    let dirColor: Color
    /// 普通模拟交易显示账户切换菜单；训练面板无模拟账户，传 false
    var showsAccountMenu: Bool = true
    let onSubmit: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            Rectangle().fill(AppColors.separator).frame(height: 0.5)
            if isPicking {
                QuickPickerFooter()
            } else {
                HStack(spacing: 8) {
                    VStack(alignment: .leading, spacing: 1) {
                        HStack(spacing: 6) {
                            Text(availText)
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundColor(AppColors.textPrimary)
                                .lineLimit(1)
                                .minimumScaleFactor(0.75)
                            if showsAccountMenu {
                                QuickAccountMenu {
                                    HStack(spacing: 2) {
                                        Text("可用 \(qpAmountText(cash))")
                                            .font(.system(size: 10.5, design: .monospaced))
                                            .foregroundColor(AppColors.textSecondary)
                                            .lineLimit(1)
                                        Image(systemName: "chevron.down")
                                            .font(.system(size: 8))
                                            .foregroundColor(AppColors.textTertiary)
                                    }
                                    .contentShape(Rectangle())
                                }
                                .accessibilityIdentifier("quickTrade.accountMenu")
                            } else {
                                Text("可用 \(qpAmountText(cash))")
                                    .font(.system(size: 10.5, design: .monospaced))
                                    .foregroundColor(AppColors.textSecondary)
                                    .lineLimit(1)
                            }
                        }
                        .lineLimit(1)
                        feeLine
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    Spacer(minLength: 2)
                    Button(action: onSubmit) {
                        Text(submitTitle)
                            .font(.system(size: 13.5, weight: .heavy))
                            .foregroundColor(Color.white)
                            .lineLimit(1)
                            .minimumScaleFactor(0.7)
                            .padding(.horizontal, 12)
                            .frame(minWidth: 86, minHeight: 36)
                            .background(RoundedRectangle(cornerRadius: 8).fill(dirColor))
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .fixedSize(horizontal: true, vertical: false)
                    .accessibilityIdentifier("quickTrade.submit")
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
            }
        }
        .background(AppColors.cardBackground)
    }

    @ViewBuilder
    private var feeLine: some View {
        if let message = errorText {
            Text(message)
                .font(.system(size: 10.5, weight: .medium))
                .foregroundColor(AppColors.statusError)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
        } else if let message = successText {
            Text(message)
                .font(.system(size: 10.5, weight: .medium))
                .foregroundColor(AppColors.statusSuccess)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
        } else {
            let commissionText = commission.map { SimFormat.amount($0) } ?? "—"
            let totalText = totalFee.map { SimFormat.amount($0) } ?? "—"
            (
                Text("预计成交 ").foregroundColor(AppColors.textTertiary)
                + Text(SimFormat.amount(amount)).foregroundColor(AppColors.textPrimary).fontWeight(.semibold)
                + Text(" · 手续费 ").foregroundColor(AppColors.textTertiary)
                + Text(commissionText).foregroundColor(AppColors.textPrimary)
                + Text(" · 合计 ").foregroundColor(AppColors.textTertiary)
                + Text(totalText).foregroundColor(AppColors.textPrimary).fontWeight(.semibold)
            )
            .font(.system(size: 10, weight: .medium, design: .monospaced))
            .lineLimit(1)
            .minimumScaleFactor(0.7)
        }
    }
}

// MARK: - 选价模式底部操作栏（观察 previewPrice，只重绘本栏；普通/训练共用）

struct QuickPickerFooter: View {
    @ObservedObject private var picker = QuickTradePricePicker.shared

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "scope")
                .font(.system(size: 14, weight: .bold))
                .foregroundColor(AppColors.accent)
            VStack(alignment: .leading, spacing: 0) {
                Text("图表选价 · 在任意周期 K 线拖动十字光标")
                    .font(.system(size: 9.5))
                    .foregroundColor(AppColors.textSecondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                Text(picker.previewPrice.map { SimFormat.price($0) } ?? "—")
                    .font(.system(size: 17, weight: .bold, design: .monospaced))
                    .foregroundColor(AppColors.textPrimary)
                    .lineLimit(1)
            }
            Spacer(minLength: 4)
            Button {
                QuickTradePricePicker.shared.cancel()
            } label: {
                Text("取消")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(AppColors.textSecondary)
                    .frame(width: 46, height: 32)
                    .background(RoundedRectangle(cornerRadius: 8).fill(AppColors.cardHoverBackground))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("quickTrade.pickCancel")
            Button {
                QuickTradePricePicker.shared.confirm()
            } label: {
                Text("确认")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(Color.white)
                    .frame(width: 46, height: 32)
                    .background(RoundedRectangle(cornerRadius: 8)
                        .fill(picker.previewPrice != nil ? AppColors.accent : AppColors.textTertiary))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(picker.previewPrice == nil)
            .accessibilityIdentifier("quickTrade.pickConfirm")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .frame(height: 50)
        .background(AppColors.cardBackground)
    }
}
