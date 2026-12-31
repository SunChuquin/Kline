//
//  QuickPanelBView.swift
//  Kline
//
//  快捷交易工作台：顶部信息架构为「功能导航（交易/持仓/委托 + 交易设置）+ 行情信息区 + 交易操作区 + 底部下单确认区」。
//  - 交易页：股票行情（最新价/涨跌/开高低/量额 + 迷你走势）+ 买卖切换 + 委托价（手动/步进/十字光标选价）
//    + 数量（手动/步进/仓位比例）+ 价格快捷（跌停/-5%/-1%/+1%/+5%/涨停）+ 底部固定确认区；
//  - 持仓页：持仓数量 / 可卖 / 成本 / 现价 / 浮盈 / 盈亏率 + 行内「卖出」直达交易页；
//  - 委托页：方向 / 委托价 / 委托量 / 已成交 / 未成交 / 状态 + 撤单 / 全部撤单。
//  所有下单仍走 SimStore.submit（引擎校验/资金/T+1/涨跌停原样保留），费用与可买可卖走 SimTradeRulesProjection。
//  配色全部复用 AppColors 语义 Token，自动跟随明暗主题。
//

import SwiftUI
import Foundation

// MARK: - 文件内助手

private func qpProfitColor(_ value: Double) -> Color {
    if value > 0 { return AppColors.marketUp }
    if value < 0 { return AppColors.marketDown }
    return AppColors.textSecondary
}

/// 标的元信息：优先取行情元信息，缺失时用持仓自带的代码 / 名称兜底（避免行情未就绪时丢标的）
@MainActor
private func qpMetaItem(metaID: Int, code: String, name: String) -> MetaItem {
    SimQuoteCenter.meta(metaID: metaID)
        ?? MetaItem(id: metaID, file: "", code: code, name: name,
                    type: "", firstDate: nil, lastDate: nil)
}

// MARK: - 快捷交易工作台

struct QuickPanelBView: View {
    let onClose: () -> Void

    // MARK: 数据源

    @ObservedObject private var store = SimStore.shared
    @ObservedObject private var detailRouter = DetailRouter.shared
    @ObservedObject private var rowCache = MarketRowCache.shared
    @ObservedObject private var dbm = DatabaseManager.shared
    @ObservedObject private var rules = SimTradeRulesProjection.shared
    @ObservedObject private var pricePicker = QuickTradePricePicker.shared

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

    @State private var segment: Segment = .trade
    /// 面板内选中的标的（持仓页「卖」带入；未选中时以 DetailRouter 当前标的为准）
    @State private var pickedMeta: MetaItem?

    // 下单表单状态（与 TradeTicketView 同口径，独立承载以便底部确认区固定与图表选价联动）
    @State private var direction: SimOrderDirection = .buy
    @State private var priceType: SimPriceType = .limit
    @State private var price: Double = 0
    @State private var priceText: String = ""
    @State private var qty: Int = 100
    @State private var qtyText: String = "100"
    @State private var didEditPrice = false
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

    private var isFallbackMeta: Bool {
        pickedMeta == nil && detailRouter.item == nil
    }

    private var metaID: Int { tradeMeta?.id ?? 0 }

    private var lastPrice: Double? {
        tradeMeta.flatMap { SimQuoteCenter.lastPrice(metaID: $0.id) }
    }

    private var prevClose: Double? {
        tradeMeta.flatMap { SimQuoteCenter.prevClose(metaID: $0.id) }
    }

    private var limitRange: ClosedRange<Double>? {
        rules.limitRange(prevClose: prevClose)
    }

    private var effectivePrice: Double {
        priceType == .market ? (lastPrice ?? 0) : price
    }

    private var position: SimPosition? {
        guard let accountID = concreteAccountID else { return nil }
        return store.position(accountID: accountID, metaID: metaID)
    }

    private var availableCash: Double { account?.cash ?? 0 }
    private var buyAvail: Int? { rules.affordableQty(cash: availableCash, price: effectivePrice) }
    private var sellAvail: Int? { rules.sellableQty(position: position) }
    private var availQty: Int? { direction.isBuy ? buyAvail : sellAvail }
    private var amount: Double { effectivePrice * Double(qty) }
    private var commission: Double? { rules.commission(amount: amount) }
    private var stampTax: Double? { rules.stampTax(amount: amount, direction: direction) }
    private var totalFee: Double? { rules.fee(amount: amount, direction: direction) }
    private var dirColor: Color { direction.isBuy ? AppColors.marketUp : AppColors.marketDown }

    // MARK: Body

    var body: some View {
        GeometryReader { geo in
            let wide = geo.size.width >= 620
            VStack(spacing: 0) {
                navBar
                Rectangle().fill(AppColors.separator).frame(height: 0.5)
                switch segment {
                case .trade:    tradePage(wide: wide, showMiniChart: geo.size.width >= 380)
                case .position: positionPage
                case .order:    orderPage
                }
            }
            .frame(width: geo.size.width, height: geo.size.height, alignment: .top)
        }
        .background(AppColors.pageBackground)
        .onAppear(perform: handleAppear)
        .onChange(of: lastPrice) { newValue in
            guard priceType == .limit, !didEditPrice, let value = newValue else {
                if priceType == .market { refreshPriceText() }
                return
            }
            price = value
            writePriceText(SimFormat.price(value))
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
        var metas: [MetaItem] = []
        if let meta = tradeMeta { metas.append(meta) }
        metas.append(contentsOf: positions.prefix(12).map {
            qpMetaItem(metaID: $0.metaID, code: $0.code, name: $0.name)
        })
        if !metas.isEmpty { _ = rowCache.rows(for: metas) }
        refreshQuotes(for: tradeMeta)
        if price == 0, let last = lastPrice { price = last }
        writeQtyText("\(qty)")
        refreshPriceText()
    }

    private func refreshQuotes(for meta: MetaItem?) {
        guard let meta else { return }
        rowCache.ensureSparklines(for: [meta])
        Task { await rowCache.refreshTradingQuotes(for: [meta.id]) }
    }

    // MARK: - 功能导航栏（三 Tab + 交易设置入口）

    private var navBar: some View {
        HStack(spacing: 2) {
            ForEach(Segment.allCases) { seg in
                segmentTab(seg)
            }
            Spacer(minLength: 4)
            settingsMenu
        }
        .padding(.horizontal, 8)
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
            HStack(spacing: 4) {
                Text(seg.title)
                    .font(.system(size: 13.5, weight: selected ? .bold : .medium))
                if badge > 0 {
                    Text("\(badge)")
                        .font(.system(size: 9.5, weight: .bold))
                        .foregroundColor(selected ? AppColors.accent : AppColors.textSecondary)
                        .padding(.horizontal, 4)
                        .frame(minWidth: 15, minHeight: 15)
                        .background(Capsule().fill(selected ? AppColors.selectedBackground : AppColors.cardHoverBackground))
                }
            }
            .foregroundColor(selected ? AppColors.accent : AppColors.textSecondary)
            .padding(.horizontal, 10)
            .frame(height: 40)
            .overlay(alignment: .bottom) {
                if selected {
                    Rectangle().fill(AppColors.accent).frame(height: 2).padding(.horizontal, 8)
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
                errorText = nil
                successText = nil
            } label: {
                Label("委托价恢复跟随最新价", systemImage: "arrow.triangle.2.circlepath")
            }
            Button {
                confirmSellBeforeOrder.toggle()
            } label: {
                Label(confirmSellBeforeOrder ? "关闭卖出前确认" : "开启卖出前确认",
                      systemImage: confirmSellBeforeOrder ? "checkmark.shield.fill" : "checkmark.shield")
            }
            Button {
                refreshQuotes(for: tradeMeta)
            } label: {
                Label("刷新行情快照", systemImage: "arrow.clockwise")
            }
        } label: {
            Image(systemName: "gearshape")
                .font(.system(size: 16, weight: .medium))
                .foregroundColor(AppColors.textSecondary)
                .frame(width: 36, height: 40)
                .contentShape(Rectangle())
        }
        .accessibilityLabel("交易设置")
        .accessibilityIdentifier("quickPanel.settings")
    }

    private func switchSegment(_ next: Segment) {
        guard next != segment else { return }
        if pricePicker.isPicking { QuickTradePricePicker.shared.cancel() }
        errorText = nil
        successText = nil
        withAnimation(.easeInOut(duration: 0.15)) { segment = next }
    }

    // MARK: - 交易页

    @ViewBuilder
    private func tradePage(wide: Bool, showMiniChart: Bool) -> some View {
        if let meta = tradeMeta {
            VStack(spacing: 0) {
                ScrollView(.vertical, showsIndicators: false) {
                    VStack(spacing: 0) {
                        if isFallbackMeta {
                            Text("标的：\(meta.name) · 点「持仓」页「卖出」可带入持仓标的")
                                .font(.system(size: 10.5))
                                .foregroundColor(AppColors.textTertiary)
                                .lineLimit(1)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, 16)
                                .padding(.vertical, 4)
                                .background(AppColors.pageBackground)
                        }
                        quoteSection(meta: meta, showMiniChart: showMiniChart)
                        if concreteAccountID != nil {
                            tradeForm(meta: meta, wide: wide)
                        } else {
                            QuickHintLine(text: "全部账户汇总不可下单，请在行情区切换为具体账户", topPadding: 18)
                        }
                    }
                }
                if concreteAccountID != nil {
                    tradeFooter
                }
            }
        } else {
            QuickHintLine(text: "暂无可交易标的，请先到「自选」Tab 添加标的")
        }
    }

    // MARK: 行情信息区

    private func quoteSection(meta: MetaItem, showMiniChart: Bool) -> some View {
        let latest = rowCache.tradingNumberFor(meta.id, .latestPrice)
            ?? rowCache.numberFor(meta.id, .latestPrice)
        let prev = rowCache.tradingNumberFor(meta.id, .prevClose)
        let change = rowCache.tradingNumberFor(meta.id, .change)
            ?? ((latest != nil && (prev ?? 0) > 0) ? (latest! - prev!) : nil)
        let pct = rowCache.tradingNumberFor(meta.id, .changePct)
            ?? ((change != nil && (prev ?? 0) > 0) ? (change! / prev! * 100) : nil)
        let tint = qpProfitColor(pct ?? 0)
        let spark = rowCache.recentCloses(for: meta.id)

        return VStack(spacing: 6) {
            HStack(spacing: 8) {
                QuickAccountChip()
                Spacer(minLength: 6)
                Text("可用 \(qpAmountText(store.summary(accountID: store.queryAccountID).cash))")
                    .font(.system(size: 11))
                    .foregroundColor(AppColors.textSecondary)
                    .lineLimit(1)
                QuickSessionIndicator()
            }
            HStack(alignment: .center, spacing: 10) {
                quoteInfo(meta: meta, latest: latest, change: change, pct: pct, tint: tint)
                if showMiniChart {
                    Spacer(minLength: 4)
                    miniChart(spark, tint: tint)
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 7)
        .padding(.bottom, 9)
        .background(AppColors.cardBackground)
        .overlay(alignment: .bottom) {
            Rectangle().fill(AppColors.separator).frame(height: 0.5)
        }
    }

    private func quoteInfo(meta: MetaItem, latest: Double?, change: Double?,
                           pct: Double?, tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Text(meta.name)
                    .font(.system(size: 15, weight: .bold))
                    .foregroundColor(AppColors.textPrimary)
                    .lineLimit(1)
                Text(meta.code)
                    .font(.system(size: 11))
                    .foregroundColor(AppColors.textSecondary)
                    .lineLimit(1)
            }
            HStack(alignment: .center, spacing: 8) {
                Text(latest.map { SimFormat.price($0) } ?? "—")
                    .font(.system(size: 22, weight: .heavy, design: .monospaced))
                    .foregroundColor(tint)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                VStack(alignment: .leading, spacing: 0) {
                    Text(change.map { String(format: "%+.2f", $0) } ?? "—")
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .foregroundColor(tint)
                    Text(pct.map { String(format: "%+.2f%%", $0) } ?? "—")
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .foregroundColor(tint)
                }
            }
            HStack(spacing: 12) {
                quoteStat("今开", quotePrice(meta.id, .open))
                quoteStat("最高", quotePrice(meta.id, .high))
                quoteStat("最低", quotePrice(meta.id, .low))
            }
            HStack(spacing: 12) {
                quoteStat("成交量", rowCache.tradingTextFor(meta.id, .volume))
                quoteStat("成交额", rowCache.tradingTextFor(meta.id, .turnover))
            }
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    private func quotePrice(_ metaID: Int, _ field: MarketField) -> String {
        if let n = rowCache.tradingNumberFor(metaID, field), n > 0 {
            return SimFormat.price(n)
        }
        return "—"
    }

    private func quoteStat(_ title: String, _ value: String) -> some View {
        HStack(spacing: 2) {
            Text(title)
                .font(.system(size: 10))
                .foregroundColor(AppColors.textTertiary)
            Text(value)
                .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                .foregroundColor(AppColors.textSecondary)
                .lineLimit(1)
        }
    }

    private func miniChart(_ closes: [Double], tint: Color) -> some View {
        QuickMiniSparkline(values: closes, tint: tint)
            .frame(width: 92, height: 50)
            .padding(4)
            .background(RoundedRectangle(cornerRadius: 7).fill(AppColors.cardHoverBackground))
    }

    // MARK: 交易操作区（响应式：宽屏左右分栏 / 窄屏上下布局）

    @ViewBuilder
    private func tradeForm(meta: MetaItem, wide: Bool) -> some View {
        if wide {
            HStack(alignment: .top, spacing: 16) {
                VStack(alignment: .leading, spacing: 8) {
                    directionControl
                    priceGroup(meta: meta)
                    qtyGroup
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                VStack(alignment: .leading, spacing: 8) {
                    priceQuickGroup(meta: meta)
                    qtyQuickGroup
                    formMessage
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 9)
        } else {
            VStack(alignment: .leading, spacing: 8) {
                directionControl
                priceGroup(meta: meta)
                priceQuickGroup(meta: meta)
                qtyGroup
                qtyQuickGroup
                formMessage
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 9)
        }
    }

    private var directionControl: some View {
        TradeBigDirSegment(isBuy: direction.isBuy) { dir in
            setDirection(dir)
        }
        .frame(height: 38)
    }

    private func priceGroup(meta: MetaItem) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Text("委托价")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(AppColors.textSecondary)
                Spacer(minLength: 4)
                priceTypeToggle
            }
            HStack(spacing: 6) {
                TradeStepperButton(symbol: "−", size: 34, fontSize: 16,
                                   enabled: priceType == .limit) { stepPrice(-rules.priceTick) }
                TextField("0.00", text: $priceText)
                    .keyboardType(.decimalPad)
                    .multilineTextAlignment(.center)
                    .font(.system(size: 16, weight: .bold, design: .monospaced))
                    .foregroundColor(priceType == .limit ? AppColors.textPrimary : AppColors.textSecondary)
                    .frame(maxWidth: .infinity)
                    .frame(height: 34)
                    .background(RoundedRectangle(cornerRadius: 8).fill(AppColors.cardBackground))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8)
                            .stroke(pricePicker.isPicking ? AppColors.accent : Color.clear, lineWidth: 1.2)
                    )
                    .disabled(priceType != .limit)
                    .onChange(of: priceText) { newValue in handlePriceTextChange(newValue) }
                    .accessibilityIdentifier("quickTrade.price")
                TradeStepperButton(symbol: "＋", size: 34, fontSize: 16,
                                   enabled: priceType == .limit) { stepPrice(rules.priceTick) }
                Button {
                    beginPricePick()
                } label: {
                    Image(systemName: "scope")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundColor(pricePicker.isPicking ? Color.white : AppColors.accent)
                        .frame(width: 34, height: 34)
                        .background(RoundedRectangle(cornerRadius: 8)
                            .fill(pricePicker.isPicking ? AppColors.accent : AppColors.cardBackground))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("图表选价")
                .accessibilityIdentifier("quickTrade.pickPrice")
            }
            if pricePicker.isPicking {
                HStack(spacing: 4) {
                    Image(systemName: "scope").font(.system(size: 9, weight: .bold))
                    Text("图表选价中：在主图拖动十字光标选择价格")
                        .font(.system(size: 10))
                }
                .foregroundColor(AppColors.accent)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
            }
        }
    }

    private var priceTypeToggle: some View {
        HStack(spacing: 0) {
            ForEach([SimPriceType.limit, .market], id: \.self) { type in
                let selected = priceType == type
                Button(type.title) {
                    priceType = type
                    errorText = nil
                    successText = nil
                    refreshPriceText()
                }
                .font(.system(size: 10.5, weight: selected ? .semibold : .regular))
                .foregroundColor(selected ? AppColors.accent : AppColors.textSecondary)
                .padding(.horizontal, 8)
                .frame(height: 22)
                .background(RoundedRectangle(cornerRadius: 6)
                    .fill(selected ? AppColors.selectedBackground : Color.clear))
                .buttonStyle(.plain)
            }
        }
        .padding(1)
        .background(RoundedRectangle(cornerRadius: 7).fill(AppColors.cardBackground))
    }

    private var qtyGroup: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Text("数量")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(AppColors.textSecondary)
                Spacer(minLength: 4)
                Text("\(rules.lotSize) 股整数倍")
                    .font(.system(size: 10))
                    .foregroundColor(AppColors.textTertiary)
            }
            HStack(spacing: 6) {
                TradeStepperButton(symbol: "−", size: 34, fontSize: 16) { stepQty(-rules.lotSize) }
                TextField("0", text: $qtyText)
                    .keyboardType(.numberPad)
                    .multilineTextAlignment(.center)
                    .font(.system(size: 16, weight: .bold, design: .monospaced))
                    .foregroundColor(AppColors.textPrimary)
                    .frame(maxWidth: .infinity)
                    .frame(height: 34)
                    .background(RoundedRectangle(cornerRadius: 8).fill(AppColors.cardBackground))
                    .onChange(of: qtyText) { newValue in handleQtyTextChange(newValue) }
                    .accessibilityIdentifier("quickTrade.qty")
                TradeStepperButton(symbol: "＋", size: 34, fontSize: 16) { stepQty(rules.lotSize) }
                Text("股")
                    .font(.system(size: 11))
                    .foregroundColor(AppColors.textSecondary)
                    .frame(width: 20)
            }
        }
    }

    private func priceQuickGroup(meta: MetaItem) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text("价格快捷")
                .font(.system(size: 10.5, weight: .medium))
                .foregroundColor(AppColors.textTertiary)
            HStack(spacing: 4) {
                quickPriceChip("跌停", target: limitRange.map { quantizePrice($0.lowerBound) },
                               color: AppColors.marketDown)
                quickPercentChip("-5%", pct: -0.05, color: AppColors.marketDown)
                quickPercentChip("-1%", pct: -0.01, color: AppColors.marketDown)
                quickPercentChip("+1%", pct: 0.01, color: AppColors.marketUp)
                quickPercentChip("+5%", pct: 0.05, color: AppColors.marketUp)
                quickPriceChip("涨停", target: limitRange.map { quantizePrice($0.upperBound) },
                               color: AppColors.marketUp)
            }
        }
    }

    private var qtyQuickGroup: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text("数量快捷")
                .font(.system(size: 10.5, weight: .medium))
                .foregroundColor(AppColors.textTertiary)
            TradePosChips(height: 28) { ratio in applyPosition(ratio) }
        }
    }

    private func quickPriceChip(_ title: String, target: Double?, color: Color) -> some View {
        Button {
            applyQuickPrice(target)
        } label: {
            Text(title)
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundColor(target != nil ? color : AppColors.textTertiary)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
                .frame(maxWidth: .infinity)
                .frame(height: 26)
                .background(RoundedRectangle(cornerRadius: 6).fill(AppColors.cardBackground))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(target == nil)
    }

    private func quickPercentChip(_ title: String, pct: Double, color: Color) -> some View {
        let target = percentPrice(pct: pct)
        return quickPriceChip(title, target: target, color: color)
    }

    @ViewBuilder
    private var formMessage: some View {
        if let message = errorText {
            Text(message)
                .font(.system(size: 11))
                .foregroundColor(AppColors.statusError)
                .fixedSize(horizontal: false, vertical: true)
        } else if let message = successText {
            Text(message)
                .font(.system(size: 11))
                .foregroundColor(AppColors.statusSuccess)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: 底部下单确认区（固定区域）

    private var tradeFooter: some View {
        VStack(spacing: 6) {
            HStack(spacing: 8) {
                Text(direction.isBuy
                     ? "可买 \(SimTradeRulesProjection.sharesText(buyAvail)) 股"
                     : "可卖 \(SimTradeRulesProjection.sharesText(sellAvail)) 股")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundColor(AppColors.textPrimary)
                    .lineLimit(1)
                Spacer(minLength: 8)
                Text("可用资金 \(SimFormat.amount(availableCash))")
                    .font(.system(size: 11))
                    .foregroundColor(AppColors.textSecondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            HStack(spacing: 6) {
                footerMetric("预计成交金额", SimFormat.amount(amount))
                Spacer(minLength: 4)
                footerMetric("预计手续费", commission.map { SimFormat.amount($0) } ?? "—")
                Spacer(minLength: 4)
                footerMetric("费用合计", totalFee.map { SimFormat.amount($0) } ?? "—")
            }
            if let message = errorText {
                Text(message)
                    .font(.system(size: 11))
                    .foregroundColor(AppColors.statusError)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
            } else if let message = successText {
                Text(message)
                    .font(.system(size: 11))
                    .foregroundColor(AppColors.statusSuccess)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Button {
                handleSubmitTap()
            } label: {
                Text(submitTitle)
                    .font(.system(size: 16, weight: .heavy))
                    .foregroundColor(Color.white)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                    .frame(maxWidth: .infinity)
                    .frame(height: 44)
                    .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(dirColor))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("quickTrade.submit")
        }
        .padding(.horizontal, 16)
        .padding(.top, 8)
        .padding(.bottom, 10)
        .background(AppColors.cardBackground)
        .overlay(alignment: .top) {
            Rectangle().fill(AppColors.separator).frame(height: 0.5)
        }
    }

    private func footerMetric(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(title)
                .font(.system(size: 9))
                .foregroundColor(AppColors.textTertiary)
            Text(value)
                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                .foregroundColor(AppColors.textPrimary)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
        }
    }

    private var submitTitle: String {
        "\(direction.title)下单 · \(SimFormat.amount(amount))"
    }

    // MARK: - 持仓页

    @ViewBuilder
    private var positionPage: some View {
        let list = positions
        if list.isEmpty {
            QuickHintLine(text: "暂无持仓")
        } else {
            ScrollView(.vertical, showsIndicators: false) {
                LazyVStack(spacing: 0) {
                    ForEach(list) { position in
                        positionRow(position)
                        Rectangle().fill(AppColors.separator).frame(height: 0.5)
                    }
                }
                .padding(.bottom, 8)
            }
        }
    }

    private func positionRow(_ position: SimPosition) -> some View {
        let snap = store.snapshot(for: position)
        let sellable = rules.sellableQty(position: position) ?? position.availableQty
        let profitColor = qpProfitColor(snap.profit)
        return VStack(alignment: .leading, spacing: 6) {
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
                QuickOutlineButton(title: "卖出", color: AppColors.marketDown, width: 44, height: 26) {
                    sellFromPosition(position)
                }
            }
            HStack(spacing: 8) {
                posMetric("持仓", SimFormat.shares(position.qty), color: AppColors.textPrimary)
                posMetric("可卖", SimFormat.shares(sellable), color: AppColors.accent, emphasized: true)
                posMetric("成本", SimFormat.price(position.costPrice), color: AppColors.textPrimary)
            }
            HStack(spacing: 8) {
                posMetric("现价", SimFormat.price(snap.lastPrice), color: AppColors.textPrimary)
                posMetric("浮动盈亏", SimFormat.signed(snap.profit), color: profitColor, emphasized: true)
                posMetric("盈亏率", String(format: "%+.2f%%", snap.profitPct * 100),
                          color: profitColor, emphasized: true)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(AppColors.cardBackground)
    }

    private func posMetric(_ title: String, _ value: String,
                           color: Color, emphasized: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(title)
                .font(.system(size: 9.5))
                .foregroundColor(AppColors.textTertiary)
            Text(value)
                .font(.system(size: 11.5, weight: emphasized ? .semibold : .medium, design: .monospaced))
                .foregroundColor(color)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// 持仓页「卖」：带入该持仓标的与可卖数量（整手），切回交易页
    private func sellFromPosition(_ position: SimPosition) {
        let lot = max(rules.lotSize, 1)
        // 全部账户汇总时切到该持仓所属账户，保证交易页可下单
        if store.selectedAccountID == SimStore.allAccountID {
            store.selectedAccountID = position.accountID
        }
        let meta = qpMetaItem(metaID: position.metaID, code: position.code, name: position.name)
        pickedMeta = meta
        direction = .sell
        priceType = .limit
        didEditPrice = false
        errorText = nil
        successText = nil
        if let last = SimQuoteCenter.lastPrice(metaID: position.metaID), last > 0 {
            price = last
        } else {
            price = position.costPrice
        }
        writePriceText(SimFormat.price(price))
        refreshQuotes(for: meta)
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

    // MARK: - 委托页

    @ViewBuilder
    private var orderPage: some View {
        let list = allOrders
        if list.isEmpty {
            QuickHintLine(text: "暂无委托")
        } else {
            VStack(spacing: 0) {
                if !activeOrders.isEmpty {
                    HStack(spacing: 8) {
                        Text("在途委托 \(activeOrders.count) 笔")
                            .font(.system(size: 11))
                            .foregroundColor(AppColors.textSecondary)
                        Spacer(minLength: 8)
                        Button {
                            Task { _ = await store.cancelAll(accountID: store.queryAccountID) }
                        } label: {
                            Text("全部撤单")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundColor(AppColors.marketDown)
                                .padding(.horizontal, 10)
                                .frame(height: 26)
                                .background(RoundedRectangle(cornerRadius: 6)
                                    .fill(AppColors.marketDown.opacity(0.1)))
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.horizontal, 16)
                    .frame(height: 34)
                    .background(AppColors.cardBackground)
                    Rectangle().fill(AppColors.separator).frame(height: 0.5)
                }
                ScrollView(.vertical, showsIndicators: false) {
                    LazyVStack(spacing: 0) {
                        ForEach(Array(list.prefix(80))) { order in
                            orderRow(order)
                            Rectangle().fill(AppColors.separator).frame(height: 0.5)
                        }
                    }
                    .padding(.bottom, 8)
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
                    QuickOutlineButton(title: "撤单", color: AppColors.accent, width: 40, height: 24) {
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
        .padding(.horizontal, 16)
        .padding(.vertical, 7)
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
                .minimumScaleFactor(0.75)
        }
    }

    // MARK: - 表单行为（与 TradeTicketView 同口径；下单走 SimStore.submit 既有校验）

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
    }

    private func handleQtyTextChange(_ newValue: String) {
        guard newValue != programmaticQtyText else { return }
        let cleaned = newValue.filter { $0.isNumber }
        if cleaned != newValue { writeQtyText(cleaned) }
        qty = max(0, Int(cleaned) ?? 0)
        errorText = nil
        successText = nil
    }

    private func quantizePrice(_ value: Double) -> Double {
        let t = max(rules.priceTick, 0.0001)
        let decimals = max(0, min(6, Int((-log10(t)).rounded())))
        let scale = pow(10.0, Double(decimals))
        return (value * scale).rounded() / scale
    }

    private func percentPrice(pct: Double) -> Double? {
        guard let prev = prevClose, prev > 0 else { return nil }
        var raw = prev * (1 + pct)
        if let range = limitRange {
            raw = min(max(raw, range.lowerBound), range.upperBound)
        }
        let q = quantizePrice(raw)
        return q > 0 ? q : nil
    }

    private func applyQuickPrice(_ target: Double?) {
        guard let target, target > 0 else { return }
        priceType = .limit
        didEditPrice = true
        price = quantizePrice(target)
        writePriceText(SimFormat.price(price))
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
    }

    private func stepQty(_ delta: Int) {
        qty = max(0, qty + delta)
        writeQtyText("\(qty)")
        errorText = nil
        successText = nil
    }

    private func applyPosition(_ ratio: Double) {
        let lot = max(rules.lotSize, 1)
        qty = max(0, Int(Double(availQty ?? 0) * ratio) / lot * lot)
        writeQtyText("\(qty)")
        errorText = nil
        successText = nil
    }

    private func setDirection(_ next: SimOrderDirection) {
        guard next != direction else { return }
        direction = next
        errorText = nil
        successText = nil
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
        guard tradeMeta != nil else { return }
        if priceType != .limit {
            priceType = .limit
            refreshPriceText()
        }
        let initial = price > 0 ? price : (lastPrice ?? 0)
        guard initial > 0 else {
            errorText = "暂无有效价格，无法使用图表选价"
            return
        }
        errorText = nil
        successText = nil
        QuickTradePricePicker.shared.begin(initialPrice: initial, tick: rules.priceTick) { picked in
            didEditPrice = true
            price = picked
            writePriceText(SimFormat.price(picked))
            errorText = nil
            successText = nil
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
                refreshQuotes(for: meta)
            case .failure(let rejection):
                errorText = rejection.message
            }
        }
    }
}

// MARK: - 迷你走势

/// 简洁行情迷你图：折线 + 底部渐变填充（不喧宾夺主；按值域自适应缩放）
private struct QuickMiniSparkline: View {
    let values: [Double]
    let tint: Color

    var body: some View {
        GeometryReader { geo in
            let pts = points(in: geo.size)
            ZStack {
                if pts.count >= 2 {
                    Path { path in
                        path.move(to: pts[0])
                        for pt in pts.dropFirst() { path.addLine(to: pt) }
                        path.addLine(to: CGPoint(x: pts[pts.count - 1].x, y: geo.size.height))
                        path.addLine(to: CGPoint(x: pts[0].x, y: geo.size.height))
                        path.closeSubpath()
                    }
                    .fill(LinearGradient(colors: [tint.opacity(0.22), tint.opacity(0.02)],
                                         startPoint: .top, endPoint: .bottom))
                    Path { path in
                        path.move(to: pts[0])
                        for pt in pts.dropFirst() { path.addLine(to: pt) }
                    }
                    .stroke(tint, style: StrokeStyle(lineWidth: 1.3, lineCap: .round, lineJoin: .round))
                } else {
                    Text("—")
                        .font(.system(size: 11))
                        .foregroundColor(AppColors.textTertiary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
    }

    private func points(in size: CGSize) -> [CGPoint] {
        guard values.count >= 2 else { return [] }
        let lo = values.min() ?? 0
        let hi = values.max() ?? 0
        let span = hi - lo
        let width = max(size.width - 4, 1)
        let height = max(size.height - 8, 1)
        let stepX = width / CGFloat(values.count - 1)
        return values.enumerated().map { idx, v in
            let ratio = span > 0 ? (v - lo) / span : 0.5
            let x = 2 + CGFloat(idx) * stepX
            let y = 4 + height - CGFloat(ratio) * height
            return CGPoint(x: x, y: y)
        }
    }
}
