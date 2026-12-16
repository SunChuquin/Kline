//
//  HomeLayoutDView.swift
//  Kline
//
//  首页 D 档布局（工作台混排）：横滑快捷入口行 + 内容区混排。
//  - 大盘概览条（非紧凑，作大卡）
//  - 模拟账户 + 我的自选（均紧凑；自选只取前 3 条、无走势图），各占一半宽、顶部对齐
//  - 涨幅榜卡（横滑 chips）
//  共享骨架：HomeLayoutScaffold（标题栏 + 快捷入口行 + 滚动内容区）；
//  数据由 HomePageModel 提供，入口动作由 HomeEntryActions 统一注入（本档不持状态、不发命令）。
//

import SwiftUI

struct HomeLayoutDView: View {
    @ObservedObject var model: HomePageModel
    let actions: HomeEntryActions

    /// 统一紧凑判定（竖屏垂直堆栈规则 2026-10-20）：宿主注入的实测可用宽 < 600 →
    /// 「模拟账户 + 我的自选」垂直堆叠各占全宽；否则双卡并排原样。
    @CompactWidthValue private var isCompactWidth

    var body: some View {
        HomeLayoutScaffold(onProfile: actions.onProfile,
                           onTapEntry: { actions.perform($0) }) {
            // 大盘概览条：非紧凑，作「大卡」
            HomeSectionCard(title: "大盘概览") {
                HomeMarketOverviewStrip(rows: model.indexQuotes, breadth: model.breadth,
                                        compact: false)
            }

            // 模拟账户 + 我的自选（前 3 条）：宽屏各占一半宽并排；
            // 竖屏垂直堆叠各占全宽——容器统一走 AdaptiveStack
            AdaptiveStack(hAlignment: .top, hSpacing: 12, vSpacing: 12) {
                HomeSectionCard(title: "模拟账户", compact: true) {
                    HomeSimSummaryBlock(model: model, compact: true,
                                        onTap: { actions.onSelectTab(3) })
                }
                .frame(maxWidth: .infinity, alignment: .top)

                HomeSectionCard(title: "我的自选", compact: true) {
                    HomeFavoritesBlock(rows: Array(model.favoriteRows.prefix(3)),
                                       compact: true, showsSparkline: false,
                                       onOpen: actions.openDetail,
                                       onEmptyTap: { actions.onSelectTab(1) })
                }
                .frame(maxWidth: .infinity, alignment: .top)
            }

            // 涨幅榜：横滑 chips
            HomeSectionCard(title: "涨幅榜") {
                HomeTopGainersBlock(rows: model.topGainers, style: .chips, compact: false,
                                    isReady: model.isMarketReady, onOpen: actions.openDetail)
            }
        }
    }
}

#Preview {
    HomeLayoutDView(model: HomePageModel(),
                    actions: HomeEntryActions(onSelectTab: { _ in }, onSearch: {},
                                              onOpenFormula: { _ in }, onOpenCondOrder: {},
                                              onOpenAlertRecords: {}, onOpenLayoutEditor: {},
                                              onOpenLANSync: {}, onOpenPythonLab: {}, onProfile: {}))
}
