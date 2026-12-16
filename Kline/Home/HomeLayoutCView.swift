//
//  HomeLayoutCView.swift
//  Kline
//
//  首页 C 档布局（分区列表 / 紧凑通栏）：横滑快捷入口行 + 四块通栏内容卡。
//  顺序：大盘概览 → 我的自选 → 模拟账户 → 涨幅榜（列表行）；全部紧凑（行高 40、无走势图）。
//  共享骨架：HomeLayoutScaffold（标题栏 + 快捷入口行 + 滚动内容区）；
//  数据由 HomePageModel 提供，入口动作由 HomeEntryActions 统一注入（本档不持状态、不发命令）。
//

import SwiftUI

struct HomeLayoutCView: View {
    @ObservedObject var model: HomePageModel
    let actions: HomeEntryActions

    var body: some View {
        HomeLayoutScaffold(onProfile: actions.onProfile,
                           onTapEntry: { actions.perform($0) }) {
            HomeSectionCard(title: "大盘概览", compact: true) {
                HomeMarketOverviewStrip(rows: model.indexQuotes, breadth: model.breadth,
                                        compact: true)
            }

            HomeSectionCard(title: "我的自选", compact: true) {
                HomeFavoritesBlock(rows: model.favoriteRows, compact: true,
                                   showsSparkline: false,
                                   onOpen: actions.openDetail,
                                   onEmptyTap: { actions.onSelectTab(1) })
            }

            HomeSectionCard(title: "模拟账户", compact: true) {
                HomeSimSummaryBlock(model: model, compact: true,
                                    onTap: { actions.onSelectTab(3) })
            }

            HomeSectionCard(title: "涨幅榜", compact: true) {
                HomeTopGainersBlock(rows: model.topGainers, style: .list, compact: true,
                                    isReady: model.isMarketReady, onOpen: actions.openDetail)
            }
        }
    }
}

#Preview {
    HomeLayoutCView(model: HomePageModel(),
                    actions: HomeEntryActions(onSelectTab: { _ in }, onSearch: {},
                                              onOpenFormula: { _ in }, onOpenCondOrder: {},
                                              onOpenAlertRecords: {}, onOpenLayoutEditor: {},
                                              onOpenLANSync: {}, onOpenPythonLab: {}, onProfile: {}))
}
