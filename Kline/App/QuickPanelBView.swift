//
//  QuickPanelBView.swift
//  Kline
//
//  快捷面板方案 B（分页式面板）：账户条 +「交易 / 持仓 / 委托」三分段（带角标）+ 分段内容区。
//  布局方案统一固定为 B，仅保留方案 B 实现。
//

import SwiftUI
import Foundation

// MARK: - 方案 B 文件内助手

/// 盈亏正负着色（涨红跌绿）
private func qpProfitColor(_ value: Double) -> Color {
    value < 0 ? AppColors.marketDown : AppColors.marketUp
}

/// 标的元信息：优先取行情元信息，缺失时用持仓自带的代码 / 名称兜底（避免行情未就绪时丢标的）
@MainActor
private func qpMetaItem(metaID: Int, code: String, name: String) -> MetaItem {
    SimQuoteCenter.meta(metaID: metaID)
        ?? MetaItem(id: metaID, file: "", code: code, name: name,
                    type: "", firstDate: nil, lastDate: nil)
}

// MARK: - 方案 B：分页式面板（唯一布局）

/// 方案 B：账户条 +「交易 / 持仓 / 委托」三分段（带角标）+ 分段内容区。
/// 交易页复用 TradeTicketView(.panel)；持仓页行内「卖」带入标的与可卖数量后切回交易页。
struct QuickPanelBView: View {
    let onClose: () -> Void

    // MARK: 数据源（均为单例，只在 body / onAppear 等主线程上下文访问）

    @ObservedObject private var store = SimStore.shared
    @ObservedObject private var detailRouter = DetailRouter.shared
    @ObservedObject private var rowCache = MarketRowCache.shared
    @ObservedObject private var dbm = DatabaseManager.shared

    // MARK: 交互状态

    /// 分段
    private enum Segment: String, CaseIterable, Identifiable {
        case trade, position, order

        var id: String { rawValue }

        var title: String {
            switch self {
            case .trade: return "交易"
            case .position: return "持仓"
            case .order: return "委托"
            }
        }
    }

    @State private var segment: Segment = .trade
    /// 面板内选中的标的（持仓页「卖」带入；详情页态未选中时以 DetailRouter 的标的为准）
    @State private var pickedMeta: MetaItem?
    /// 带入下单卡的初始方向与数量（TradeTicketView 内部是 @State，靠 .id 强制重建才能生效）
    @State private var pendingDirection: SimOrderDirection = .buy
    @State private var pendingQty: Int = 100

    var body: some View {
        VStack(spacing: 0) {
            accountBar
            segmentBar
            switch segment {
            case .trade: tradeSection
            case .position: positionSection
            case .order: orderSection
            }
            Spacer(minLength: 12)
        }
        .frame(maxWidth: .infinity, alignment: .top)
        .onAppear(perform: handleAppear)
    }

    private func handleAppear() {
        // 注册持仓标的行情预取（幂等，内部会做 T+1 日切）
        Task { await store.prepareQuotes() }
        // 交易页标的 + 持仓页标的的行情预取，避免现价长期为空（全部汇总时只取前若干条）
        var metas: [MetaItem] = []
        if let meta = tradeMeta { metas.append(meta) }
        metas.append(contentsOf: positions.prefix(12).map {
            qpMetaItem(metaID: $0.metaID, code: $0.code, name: $0.name)
        })
        if !metas.isEmpty { _ = rowCache.rows(for: metas) }
    }

    // MARK: - 派生数据

    /// 可下单的具体账户 id（「全部账户汇总」或无效账户时为 nil）
    private var concreteAccountID: UUID? {
        guard let id = store.selectedAccountID, id != SimStore.allAccountID,
              store.account(id: id) != nil else { return nil }
        return id
    }

    /// 当前查询口径（全部汇总时为聚合）下的持仓
    private var positions: [SimPosition] {
        store.positions(accountID: store.queryAccountID)
    }

    /// 当前查询口径下的在途委托
    private var activeOrders: [SimOrder] {
        store.activeOrders(accountID: store.queryAccountID)
    }

    /// 交易页默认标的：该账户第一个持仓，无持仓则取元信息列表首条
    private var defaultMeta: MetaItem? {
        if let position = store.positions(accountID: concreteAccountID).first {
            return qpMetaItem(metaID: position.metaID, code: position.code, name: position.name)
        }
        return dbm.metaList.first
    }

    /// 交易页当前标的：面板内选中的标的优先（持仓页「卖」的显式选择），
    /// 其次详情页态标的，最后兜底默认标的
    private var tradeMeta: MetaItem? {
        pickedMeta ?? detailRouter.item ?? defaultMeta
    }

    /// 是否在用兜底标的（此时显示引导灰字）
    private var isFallbackMeta: Bool {
        pickedMeta == nil && detailRouter.item == nil
    }

    // MARK: - 账户条 / 分段

    /// 账户条：左账户切换 chip / 中可用资金 / 右交易时段指示
    private var accountBar: some View {
        HStack(spacing: 8) {
            QuickAccountChip()

            Spacer(minLength: 8)

            Text("可用 \(qpAmountText(store.summary(accountID: store.queryAccountID).cash))")
                .font(.system(size: 12))
                .foregroundColor(AppColors.textSecondary)
                .lineLimit(1)

            Spacer(minLength: 8)

            QuickSessionIndicator()
        }
        .padding(.horizontal, 16)
        .frame(height: 40)
        .background(AppColors.cardBackground)
        .overlay(alignment: .bottom) {
            Rectangle().fill(AppColors.separator).frame(height: 0.5)
        }
    }

    /// 三分段：选中项 systemBackground 底 + 圆角 6 + 轻阴影，未选中文字灰；右侧红色小胶囊角标
    private var segmentBar: some View {
        SegmentedBar(options: [
            SegmentedOption(id: Segment.trade.rawValue, title: Segment.trade.title),
            SegmentedOption(id: Segment.position.rawValue, title: Segment.position.title, badge: positions.count),
            SegmentedOption(id: Segment.order.rawValue, title: Segment.order.title, badge: activeOrders.count)
        ], selectedID: segment.rawValue, style: .panelTrack, fontSize: 12) { id in
            if let next = Segment(rawValue: id) { segment = next }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
    }

    // MARK: - 分段：交易

    @ViewBuilder
    private var tradeSection: some View {
        if let meta = tradeMeta {
            if isFallbackMeta {
                Text("标的：\(meta.name) · 点下方「持仓」页的「卖」可带入")
                    .font(.system(size: 11))
                    .foregroundColor(AppColors.textSecondary)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16)
                    .frame(height: 26)
            }

            QuickQuoteHeader(meta: meta)

            if let accountID = concreteAccountID {
                TradeTicketView(style: .panel,
                                accountID: accountID,
                                metaID: meta.id,
                                code: meta.code,
                                name: meta.name,
                                initialDirection: pendingDirection,
                                initialPriceType: .limit,
                                initialQty: pendingQty,
                                onSubmit: { _ in })
                    // 方向 / 数量是组件内部 @State：仅改入参不会重置，必须换 id 强制重建
                    .id("quickPanelB.ticket.\(meta.id)-\(pendingDirection.rawValue)-\(pendingQty)")
            } else {
                QuickHintLine(text: "全部账户汇总不可下单，请先在账户条选择具体账户")
            }
        } else {
            QuickHintLine(text: "暂无可交易标的，请先到「自选」Tab 添加标的")
        }
    }

    // MARK: - 分段：持仓

    @ViewBuilder
    private var positionSection: some View {
        let list = positions
        if list.isEmpty {
            QuickHintLine(text: "暂无持仓")
        } else {
            positionHeaderRow
            ForEach(list) { position in
                positionRow(position: position)
            }
        }
    }

    /// 持仓表头（列宽与数据行一致）
    private var positionHeaderRow: some View {
        HStack(spacing: 8) {
            Text("名称 / 代码").frame(width: 88, alignment: .leading)
            Text("持仓").frame(width: 64, alignment: .trailing)
            Text("成本 / 现价").frame(width: 80, alignment: .trailing)
            Text("盈亏").frame(maxWidth: .infinity, alignment: .trailing)
            Text("操作").frame(width: 32, alignment: .trailing)
        }
        .font(.system(size: 10.5))
        .foregroundColor(AppColors.textSecondary)
        .padding(.horizontal, 16)
        .frame(height: 24)
        .background(AppColors.cardBackground)
    }

    private func positionRow(position: SimPosition) -> some View {
        let snap = store.snapshot(for: position)
        return HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 1) {
                Text(position.name)
                    .font(.system(size: 12, weight: .bold))
                    .foregroundColor(AppColors.textPrimary)
                    .lineLimit(1)
                Text(position.code)
                    .font(.system(size: 10.5))
                    .foregroundColor(AppColors.textSecondary)
                    .lineLimit(1)
            }
            .frame(width: 88, alignment: .leading)

            Text(SimFormat.shares(position.qty))
                .font(.system(size: 12))
                .foregroundColor(AppColors.textPrimary)
                .lineLimit(1)
                .frame(width: 64, alignment: .trailing)

            VStack(alignment: .trailing, spacing: 1) {
                Text("成本 \(SimFormat.price(position.costPrice))")
                Text("现价 \(SimFormat.price(snap.lastPrice))")
            }
            .font(.system(size: 10.5))
            .foregroundColor(AppColors.textSecondary)
            .lineLimit(1)
            .frame(width: 80, alignment: .trailing)

            Text(SimFormat.signed(snap.profit))
                .font(.system(size: 12, weight: .semibold))
                .foregroundColor(qpProfitColor(snap.profit))
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                .frame(maxWidth: .infinity, alignment: .trailing)

            QuickOutlineButton(title: "卖", color: AppColors.marketDown) {
                sellFromPosition(position)
            }
        }
        .padding(.horizontal, 16)
        .frame(height: 44)
        .overlay(alignment: .bottom) {
            Rectangle().fill(AppColors.separator).frame(height: 0.5).padding(.leading, 16)
        }
    }

    /// 持仓页「卖」：带入该持仓标的与可卖数量（至少 1 手且为 1 手整数倍），切到交易页
    private func sellFromPosition(_ position: SimPosition) {
        let projection = SimTradeRulesProjection.shared
        let lot = max(projection.lotSize, 1)
        pickedMeta = qpMetaItem(metaID: position.metaID, code: position.code, name: position.name)
        pendingDirection = .sell
        segment = .trade
        Task {
            // 可卖数量走引擎（动作路径直接 await，避免 `nil` 退化成 1 手）
            let sellable = await projection.sellableQtyAsync(position: position) ?? 0
            pendingQty = max(lot, sellable / lot * lot)
        }
    }

    // MARK: - 分段：委托

    @ViewBuilder
    private var orderSection: some View {
        let list = activeOrders
        if list.isEmpty {
            QuickHintLine(text: "暂无在途委托")
        } else {
            ForEach(list) { order in
                orderRow(order: order)
            }

            Button {
                Task { _ = await store.cancelAll(accountID: store.queryAccountID) }
            } label: {
                Text("全部撤单")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(AppColors.marketDown)
                    .frame(maxWidth: .infinity)
                    .frame(height: 38)
                    .background(RoundedRectangle(cornerRadius: 8)
                        .fill(AppColors.marketDown.opacity(0.08)))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 16)
            .padding(.top, 10)
            .padding(.bottom, 8)
        }
    }

    private func orderRow(order: SimOrder) -> some View {
        HStack(spacing: 8) {
            QuickDirectionTag(direction: order.direction)

            Text(order.name)
                .font(.system(size: 12, weight: .bold))
                .foregroundColor(AppColors.textPrimary)
                .lineLimit(1)

            Text(orderDetailText(order))
                .font(.system(size: 10.5))
                .foregroundColor(AppColors.textSecondary)
                .lineLimit(1)

            Spacer(minLength: 6)

            QuickOutlineButton(title: "撤单", color: AppColors.accent, width: 40) {
                Task { await store.cancelOrder(id: order.id) }
            }
        }
        .padding(.horizontal, 16)
        .frame(height: 34)
        .overlay(alignment: .bottom) {
            Rectangle().fill(AppColors.separator).frame(height: 0.5).padding(.leading, 16)
        }
    }

    /// 委托明细：「市价 500 · 部成300」/「203.00 × 100 · 已报」
    private func orderDetailText(_ order: SimOrder) -> String {
        switch order.priceType {
        case .market:
            let filled = order.filledQty > 0 ? " · 部成\(SimFormat.shares(order.filledQty))" : ""
            return "市价 \(SimFormat.shares(order.qty))\(filled)"
        case .limit:
            let price = order.price.map { SimFormat.price($0) } ?? "—"
            return "\(price) × \(SimFormat.shares(order.qty)) · \(order.status.title)"
        }
    }
}
