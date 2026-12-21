//
//  HomeSimSummaryBlock.swift
//  Kline
//
//  模拟账户汇总（首页数据适配层）：读取 HomePageModel / 模拟持仓并格式化为展示模型，
//  交给 SummaryBlockView 渲染。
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
        let rows = positions.map { position -> SummaryRowModel in
            let snap = model.simSnapshot(for: position)
            return SummaryRowModel(
                id: String(describing: position.id),
                title: position.name,
                subtitle: position.code,
                valueText: SimFormat.price(snap.lastPrice),
                detailText: SimFormat.signed(snap.profit),
                detailSecondaryText: SimFormat.pct(snap.profitPct * 100),
                detailColor: TrendPalette.emphasisColor(for: snap.profit),
                detailSecondaryColor: TrendPalette.emphasisColor(for: snap.profitPct)
            )
        }
        let viewModel = SummaryBlockModel(
            primaryLabel: "总资产",
            primaryValueText: SimFormat.amount0(summary.totalAssets),
            metrics: [
                SummaryMetricModel(
                    label: "本周盈亏",
                    valueText: SimFormat.signed0(summary.dayProfit),
                    extraText: SimFormat.pct(summary.dayProfitPct * 100),
                    valueColor: TrendPalette.emphasisColor(for: summary.dayProfit)
                ),
                SummaryMetricModel(
                    label: "持仓占比",
                    valueText: SimFormat.pct(summary.positionPct * 100),
                    extraText: nil,
                    valueColor: AppColors.textPrimary
                )
            ],
            rows: rows,
            emptyText: "暂无持仓"
        )
        SummaryBlockView(model: viewModel, compact: compact, onTap: onTap)
    }
}
