//
//  HomeSimSummaryBlock.swift
//  Kline
//
//  模拟账户汇总（首页数据适配层）：读取 HomePageModel / 模拟持仓并格式化为展示模型，
//  交给 AccountSummaryView 渲染。
//

import SwiftUI

struct HomeSimSummaryBlock: View {
    @ObservedObject var model: HomePageModel
    /// 统计账户：nil / 失效 / 全部账户 id = 全部账户汇总（由 HomePageModel 归一）
    var accountIDString: String? = nil
    let compact: Bool
    let onTap: () -> Void

    /// 直接观察行缓存：持仓现价 / 盈亏随 bars 到位刷新
    @ObservedObject private var rowCache = MarketRowCache.shared

    var body: some View {
        let summary = model.simSummary(accountIDString: accountIDString)
        let positions = model.topPositions(accountIDString: accountIDString)
        let positionModels = positions.map { position -> AccountPositionRowModel in
            let snap = model.simSnapshot(for: position)
            return AccountPositionRowModel(
                id: String(describing: position.id),
                name: position.name,
                code: position.code,
                priceText: SimFormat.price(snap.lastPrice),
                profitText: SimFormat.signed(snap.profit),
                profitPctText: SimFormat.pct(snap.profitPct * 100),
                profitColor: MarketQuotePalette.profitColor(snap.profit),
                profitPctColor: MarketQuotePalette.profitColor(snap.profitPct)
            )
        }
        let viewModel = AccountSummaryViewModel(
            totalAssetsText: SimFormat.amount0(summary.totalAssets),
            dayProfitMetric: AccountSummaryMetricModel(
                label: "当日盈亏",
                value: SimFormat.signed0(summary.dayProfit),
                extra: SimFormat.pct(summary.dayProfitPct * 100),
                valueColor: MarketQuotePalette.profitColor(summary.dayProfit)
            ),
            positionPctMetric: AccountSummaryMetricModel(
                label: "持仓占比",
                value: SimFormat.pct(summary.positionPct * 100),
                extra: nil,
                valueColor: AppColors.textPrimary
            ),
            positions: positionModels,
            emptyText: "暂无持仓"
        )
        AccountSummaryView(model: viewModel, compact: compact, onTap: onTap)
    }
}
