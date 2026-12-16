//
//  HomeLayoutBView.swift
//  Kline
//
//  首页 B 档布局（默认档，卡片网格）：横滑快捷入口行 + 内容区卡片网格。
//  - 大盘概览卡（非紧凑）
//  - 我的自选 + 模拟账户：各占一半宽、顶部对齐（带迷你走势）
//  - 涨幅榜通栏卡（列表行）
//  共享骨架：HomeLayoutScaffold（标题栏 + 快捷入口行 + 滚动内容区）；
//  数据由 HomePageModel 提供，入口动作由 HomeEntryActions 统一注入（本档不持状态、不发命令）。
//

import SwiftUI

struct HomeLayoutBView: View {
    @ObservedObject var model: HomePageModel
    let actions: HomeEntryActions

    /// 统一紧凑判定（竖屏垂直堆栈规则 2026-10-20）：宿主注入的实测可用宽 < 600 →
    /// 「我的自选 + 模拟账户」垂直堆叠各占全宽；否则并排原样。
    @CompactWidthValue private var isCompactWidth

    var body: some View {
        HomeLayoutScaffold(onProfile: actions.onProfile,
                           onTapEntry: { actions.perform($0) }) {
            HomeSectionCard(title: "大盘概览") {
                HomeMarketOverviewStrip(rows: model.indexQuotes, breadth: model.breadth,
                                        compact: false)
            }

            // 我的自选 + 模拟账户：宽屏各占一半宽并排（顶部对齐）；
            // 竖屏垂直堆叠各占全宽——容器统一走 AdaptiveStack，与
            // 配置驱动路径 / 模拟页共用同一套紧凑判定
            AdaptiveStack(hAlignment: .top, hSpacing: 12, vSpacing: 12) {
                HomeSectionCard(title: "我的自选", compact: isCompactWidth) {
                    HomeFavoritesBlock(rows: model.favoriteRows, compact: isCompactWidth,
                                       showsSparkline: !isCompactWidth,
                                       onOpen: actions.openDetail,
                                       onEmptyTap: { actions.onSelectTab(1) })
                }
                .frame(maxWidth: .infinity, alignment: .top)

                HomeSectionCard(title: "模拟账户", compact: isCompactWidth) {
                    HomeSimSummaryBlock(model: model, compact: isCompactWidth,
                                        onTap: { actions.onSelectTab(3) })
                }
                .frame(maxWidth: .infinity, alignment: .top)
            }

            HomeSectionCard(title: "涨幅榜") {
                HomeTopGainersBlock(rows: model.topGainers, style: .list, compact: false,
                                    isReady: model.isMarketReady, onOpen: actions.openDetail)
            }
        }
    }
}

#Preview {
    HomeLayoutBView(model: HomePageModel(),
                    actions: HomeEntryActions(onSelectTab: { _ in }, onSearch: {},
                                              onOpenFormula: { _ in }, onOpenCondOrder: {},
                                              onOpenAlertRecords: {}, onOpenLayoutEditor: {},
                                              onOpenLANSync: {}, onOpenPythonLab: {}, onProfile: {}))
}
