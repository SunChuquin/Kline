//
//  ChartLegendKit.swift
//  Kline
//
//  图例与信息行域：主/副图指标栏、图例条目、门户同步、量额格式化、
//  时间轴刻度、指标覆盖进度条、轴上行情数据行。从 KlineChartView.swift 拆分（方法平移）。
//

import SwiftUI
import UIKit

extension KlineChartView {

    func legendValue(_ arr: [Double]) -> Double? {
        if let idx = legendCursorIndex, idx >= 0, idx < arr.count, !arr[idx].isNaN { return arr[idx] }
        let start = min(endIndex, arr.count - 1)
        guard start >= 0 else { return nil }
        // 从最近K线（endIndex）往回取「最近」的有限值：未全量计算时曲线只覆盖可见窗口附近，
        // 覆盖区间起点的指标可能尚未收敛（值为 0/NaN）。若从 endIndex-250 递增取「最早」有限值，
        // 会命中覆盖起点的 0，导致图例误显示 0；应从 endIndex 递减取最近的有效值（图例应为当前值）。
        for i in stride(from: start, through: max(0, start - 250), by: -1) {
            let v = arr[i]
            if v.isFinite { return v }
        }
        return nil
    }
    func legendValueFor(_ line: IndicatorLine) -> Double? { legendValue(line.values) }

// MARK: - 图例行 / 指标栏 / 时间轴 / 行情行

    func subLegendRow(model m: SubChartModel, height: CGFloat) -> some View {
        return ZStack {
            HStack(spacing: 8) {
                IndicatorNameButton(title: m.titleName, onTap: {
                    editorUI.editingSlot = (m === subTop) ? .top : (m === subBottom ? .bottom : .third)
                    editorUI.showMainSheet = false
                    withAnimation { editorUI.showSubSheet = !editorUI.showSubSheet }
                })
                // 数值内容区：多图(联动 tile)可单指横向拖动查看完整数据；单图保持原始紧凑布局
                if isLinkedTile {
                    InfoPannerCenter(ownerIndex: selfIndex, onDragStateChange: { dirty in if dirty { self.onInfoRowPanned?(true) } }) {
                        let isVolAmo = (m.kind == "VOL" || m.kind == "AMO")
                        let legendSlot = m === subTop ? 0 : (m === subBottom ? 1 : 2)
                        HStack(spacing: 8) {
                            ForEach(Array(m.curves.enumerated()), id: \.offset) { lineOffset, line in
                                legendItem(line, mirrored: config.mainMirrored,
                                           formatter: isVolAmo ? { formatVolume($0) } : nil,
                                           valueOverride: legendFollowsSecondCursor
                                               ? nil
                                               : subVolAmoOverride(m, lineOffset: lineOffset) ?? asOfSubOverride(slot: legendSlot, lineIndex: lineOffset))
                            }
                        }
                        .fixedSize(horizontal: true, vertical: false)
                    }
                } else {
                    // VOL/AMO 的数值按转换单位显示（万/亿/万亿），其余指标按默认格式；
                    // 联动复盘：VOL/AMO 柱线读合成累加量/额，其余指标行读 as-of 重算值；同图 MA 均量线走 as-of
                    let isVolAmo = (m.kind == "VOL" || m.kind == "AMO")
                    let legendSlot = m === subTop ? 0 : (m === subBottom ? 1 : 2)
                    ForEach(Array(m.curves.enumerated()), id: \.offset) { lineOffset, line in
                        legendItem(line, mirrored: config.mainMirrored,
                                   formatter: isVolAmo ? { formatVolume($0) } : nil,
                                   valueOverride: legendFollowsSecondCursor
                                       ? nil
                                       : subVolAmoOverride(m, lineOffset: lineOffset) ?? asOfSubOverride(slot: legendSlot, lineIndex: lineOffset))
                    }
                    Spacer()
                }
                // 副图1：最右侧「回到最新」按钮（右指带尾单箭头）。
                // 屏幕最右 K 线不是最后一根时高亮可点；点击直接加载最新 K 线（可见数回到本视图默认值）
                if m === subTop {
                    let atLatest = endIndex >= sortedData.count - 1
                    Button {
                        withAnimation(.easeInOut(duration: 0.25)) {
                            visibleCount = viewDefaultVisibleCount
                            endOffset = 0
                        }
                    } label: {
                        Image(systemName: "arrow.right")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundColor(atLatest ? AppColors.textTertiary.opacity(0.35) : AppColors.accent)
                            .frame(width: 22, height: 22, alignment: .center)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(atLatest)
                }
                // 副图2：最右侧 🔍 搜索按钮（联动态显示；点击由外层接管覆盖式搜索栏）
                // 训练态：切换标的入口屏蔽，🔍 不显示（trainingMaxDate != nil 即训练态）
                if m === subBottom && showSubTwoSearchButton && trainingMaxDate == nil {
                    Button {
                        onSubTwoSearch?()
                    } label: {
                        Image(systemName: "magnifyingglass")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundColor(AppColors.textSecondary)
                            .frame(width: 22, height: 22, alignment: .center)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
                // 副图3：最右侧「裸」按钮 —— 主图裸K开关（单图/联动均可显示）。
                // 仅切换渲染层隐藏主图指标，不触发主图重算、不清除 mainCurves 缓存（切回立即显示）。
                // 高亮样式与顶部导航栏「多/空」一致：开启=蓝，关闭=灰。
                if m === subThird {
                    Button {
                        bareFromSub.toggle()
                    } label: {
                        Text("裸")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundColor(bareFromSub ? AppColors.accent : AppColors.textTertiary)
                            .frame(width: 22, height: 22, alignment: .center)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .frame(height: height)
            .background(AppColors.pageBackground)
        }
        .frame(height: height)
    }

    // MARK: - 主图指标栏

    /// 副图 VOL/AMO 的合成量/额覆盖值：仅 stick 柱线（VOL/AMO 本体）取合成累加量/额，其余返回 nil。
    /// （联动复盘 / 训练态使用；非合成态自然返回 nil，行为与原内联逻辑一致）
    func subVolAmoOverride(_ m: SubChartModel, lineOffset: Int) -> Double? {
        guard m.kind == "VOL" || m.kind == "AMO" else { return nil }
        guard lineOffset < m.curves.count else { return nil }
        let line = m.curves[lineOffset]
        guard line.style == .stick else { return nil }
        // 联动复盘：光标正好渲染在合成点上
        if let r = linkReplayState, let s = r.synthetic, r.idx == renderCursorIndex {
            return m.kind == "AMO" ? s.turnover : s.volume
        }
        // 训练态：形成中K线正好是图例在读的那根
        if let i = trainingFormingIndex, let s = trainingFormingBar,
           i == (legendCursorIndex ?? endIndex) {
            return m.kind == "AMO" ? s.turnover : s.volume
        }
        return nil
    }

    func mainLegendRow(height: CGFloat) -> some View {
        ZStack {
            HStack(spacing: 8) {
                // 若提供 portal 且 hideInChart=true（联动 tile 场景）：按钮挪到外层信息栏格子左侧，
                // 图内不重复渲染；若 portal 未提供或 hideInChart=false（单图）：按钮保持在图内指标栏
                let shouldHideButtonInChart = (mainLegendPortal?.hideInChart ?? false)
                if !shouldHideButtonInChart {
                    IndicatorNameButton(title: mainLegendTitle, onTap: {
                        editorUI.showSubSheet = false
                        withAnimation { editorUI.showMainSheet = !editorUI.showMainSheet }
                    })
                }
                if isBareK {
                    legendText("裸K")
                    // 裸K/主图放大态同样需要占位把右侧放大按钮推到行尾：
                    // 缺此 Spacer 时，点击放大后按钮会从行尾跳到「裸K」右侧（视觉上整行往左挤）
                    Spacer()
                }
                if !isBareK {
                    if isLinkedTile {
                        // 多图(联动 tile)：指标数值区可单指横向拖动查看完整数据；
                        // fixedSize 使文本按完整单行自然宽呈现，不压缩/换行/省略，超宽靠拖动查看
                        InfoPannerCenter(ownerIndex: selfIndex, onDragStateChange: { dirty in if dirty { self.onInfoRowPanned?(true) } }) {
                            HStack(spacing: 8) {
                                ForEach(Array(computation.mainCurves.enumerated()), id: \.offset) { li, line in
                                    // 联动复盘：合成点指标读数用 as-of 重算值（镜像取负仍由 legendItem 处理）；
                                    // 本地第二光标存在时数值栏跟随第二光标读真实值，必须关闭 as-of 覆盖
                                    legendItem(line, mirrored: config.mainMirrored,
                                               valueOverride: legendFollowsSecondCursor ? nil : asOfMainOverride(li))
                                }
                            }
                            .fixedSize(horizontal: true, vertical: false)
                        }
                    } else {
                        // 单图：保持原始紧凑布局（数值区随内容自适应排列，末尾 Spacer 把右侧按钮推向右端）
                        ForEach(Array(computation.mainCurves.enumerated()), id: \.offset) { li, line in
                            legendItem(line, mirrored: config.mainMirrored,
                                       valueOverride: legendFollowsSecondCursor ? nil : asOfMainOverride(li))
                        }
                        Spacer()
                    }
                }
                // 主图放大开关：进入后主图全屏裸K、显示全部 K 线；放大期间若手势缩放/拖动或两光标定位改变了视口，
                // 再次点击一律退出放大回到主图+副图：全显状态退出恢复原视图，非全显状态保留当前可见窗口。
                // 存在两个十字光标时（无论放大还是非放大），点击不切换放大状态，只定位到两个光标之间的 K 线。
                // 联动 tile（portal.hideInChart=true）：按钮由外层信息栏第一行（LinkedInfoCell）渲染，
                // 图内指标数值栏（第二行）不再重复显示。
                if !(mainLegendPortal?.hideInChart ?? false) {
                    let z = mainZoomButtonState()
                    Button {
                        handleMainZoomTap()
                    } label: {
                        Image(systemName: z.icon)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundColor(z.active ? AppColors.accent : AppColors.textTertiary)
                            .frame(width: 22, height: 22, alignment: .center)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(z.accessibilityLabel)
                }
            }
            .padding(.horizontal, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .frame(height: height)
            .background(AppColors.pageBackground)
        }
        .frame(height: height)
    }

    /// 主图放大按钮展示状态（单图行内按钮与联动信息栏第一行按钮共用）：
    /// 图标语义：存在两个十字光标时显示"放大镜"（点击只定位到两光标之间的 K 线，不切换放大状态）；
    /// 否则未放大显示"放大主图"，放大态显示"退出主图放大"（无论当前是否全显）
    func mainZoomButtonState() -> MainZoomButtonState {
        let hasTwoCursors = pinnedIndex != nil && renderCursorIndex != nil && pinnedIndex != renderCursorIndex
        let icon = hasTwoCursors ? "magnifyingglass" : "arrow.down.right.and.arrow.up.left"
        let label = hasTwoCursors
            ? "显示两个光标之间的K线"
            : (mainFullscreen ? "退出主图放大" : "放大主图")
        return MainZoomButtonState(show: true, icon: icon,
                                   active: hasTwoCursors || mainFullscreen,
                                   accessibilityLabel: label)
    }

    /// 主图放大按钮点击行为（单图行内按钮与联动信息栏第一行按钮共用）：
    /// 两光标 → 只定位两光标之间；放大中 → 退出放大；未放大 → 进入放大
    func handleMainZoomTap() {
        let hasTwoCursors = pinnedIndex != nil && renderCursorIndex != nil && pinnedIndex != renderCursorIndex
        if hasTwoCursors {
            // 存在两个十字光标：不切换放大/取消放大状态，
            // 只让屏幕显示两个光标之间的 K 线（A前10 + A与B之间 + B + B后10）
            withAnimation(.easeInOut(duration: 0.25)) {
                applyExitWindowFromCursors()
            }
        } else if mainFullscreen {
            // 处于放大态：退出放大回到主图+副图布局。
            // 全显状态（全部 K 线在视图内）→ 恢复原视图；
            // 非全显（手势缩放或两光标定位放大后的内容）→ 保留当前可见窗口，不重置缩放
            let isShowingAll = count >= maxVisibleCount
            withAnimation(.easeInOut(duration: 0.25)) {
                mainFullscreen = false
                if isShowingAll {
                    applyExitWindowFromCursors()
                }
            }
        } else {
            // 进入放大：主图全屏裸K，所有 K 线进入屏幕
            withAnimation(.easeInOut(duration: 0.25)) {
                mainFullscreen = true
                visibleCount = CGFloat(maxVisibleCount)
                endOffset = 0
            }
        }
        // 放大状态下双指缩放时，DragGesture 可能被 MagnificationGesture 抢占而 onEnded 未触发，
        // 导致 drag.isDragging 残留 true 拦截后续指标重算；这里强制重置并 force 重算，
        // 保证退出放大后主图和副图指标立即恢复计算
        drag.isDragging = false
        drag.needsRefreshAfterDrag = false
        // 放大模式主图裸K、副图隐藏，无需预计算；退出放大后恢复预计算
        if mainFullscreen {
            computation.prefetchToken = nil
        } else {
            startPrefetch()
        }
        refreshCurves(force: true)
    }

    /// 主图指标名称按钮：固定显示当前时间周期，如"周线: MA"、"月线: 裸K"
    var mainLegendTitle: String {
        if isBareK { return "\(period.rawValue): 裸K" }
        let store = SystemIndicatorStore.shared
        var parts: [String] = []
        for def in store.mainIndicatorDefs(period: self.period) where config.mainIndicators(for: self.period).contains(def.id) {
            parts.append(def.name)
        }
        if let a = activeCustomIndicator { parts.append(a.name) }
        if parts.isEmpty { return "\(period.rawValue): 裸K" }
        return "\(period.rawValue): \(parts.joined(separator: "/"))"
    }

    /// 把主图指标按钮的标题/点击行为同步给外层信息栏（提供 portal 时）。
    /// - 单图：portal.hideInChart == false（按钮渲染在图内主图指标栏）→ 完整标题 "周线: MA/CMK"
    /// - 联动：portal.hideInChart == true（按钮渲染在信息栏格子里）→ 只显示周期 "周线"
    func syncMainLegendPortal() {
        guard let portal = mainLegendPortal else { return }
        let newTitle = portal.hideInChart ? period.rawValue : mainLegendTitle
        if portal.title != newTitle { portal.title = newTitle }
        portal.onTap = {
            self.editorUI.showSubSheet = false
            withAnimation { self.editorUI.showMainSheet = !self.editorUI.showMainSheet }
        }
        // 联动 tile：主图栏第一行（信息栏格子）承载主图放大按钮，同步图标/高亮/无障碍文案与点击行为；
        // 单图仍由图内主图指标栏右侧按钮渲染，无需同步
        if portal.hideInChart {
            let state = mainZoomButtonState()
            if portal.zoomState != state { portal.zoomState = state }
            portal.onZoomTap = { self.handleMainZoomTap() }
        }
    }

    /// 副图坐标数值格式化
    func subFormatter(for kind: String) -> (Double) -> String {
        // VOL/AMO 按转换单位显示（万/亿/万亿）；其余均为 .tdx 公式输出，统一按量级自适应精度
        guard kind != "VOL", kind != "AMO" else { return { formatVolume($0) } }
        return { v in
            let av = abs(v)
            if av >= 1000 { return String(format: "%.0f", v) }
            if av >= 1 { return String(format: "%.2f", v) }
            return String(format: "%.3f", v)
        }
    }

    func legendItem(_ line: IndicatorLine, format: String = "%.2f", mirrored: Bool = false, formatter: ((Double) -> String)? = nil,
                            valueOverride: Double? = nil) -> some View {
        // NOTEXT_ 前缀的输出线：不显示名称也不显示数值（仅保留线条）
        if line.hideValue { return AnyView(EmptyView()) }
        let name = legendName(line)
        let color = line.color
        // 联动复盘：VOL/AMO 合成量/额由外部显式覆盖，优先于曲线数组读数
        if let value = valueOverride ?? legendValueFor(line), !value.isNaN {
            if value == 0 {
                klineDebug("[KlineDebug] ⚠️图例值=0 \(name) endIdx=\(endIndex) sel=\(String(describing: selectedIndex)) valuesCount=\(line.values.count) nan=\(line.values.filter{$0.isNaN}.count)")
            }
            let v = mirrored ? -value : value
            let valueText = formatter?(v) ?? String(format: format, v)
            return AnyView(Text("\(name):\(valueText)")
                .font(.system(size: 12))
                .foregroundColor(color))
        } else {
            return AnyView(Text(name)
                .font(.system(size: 11))
                .foregroundColor(color))
        }
    }

    /// 均线类指标名称直接显示参数数值（MA5/EMA5 → 5），用于主图 MA/EMA、VOL/AMO/CR 的量均线；其余指标保留原名
    func legendName(_ line: IndicatorLine) -> String {
        let n = line.name
        for prefix in ["EMA", "MA"] {
            if n.hasPrefix(prefix) {
                let rest = n.dropFirst(prefix.count)
                if Int(rest) != nil { return String(rest) }
            }
        }
        return n
    }

    func legendText(_ text: String) -> some View {
        HStack(spacing: 3) {
            Circle().fill(AppColors.textTertiary).frame(width: 6, height: 6)
            Text(text).font(.system(size: 11)).foregroundColor(AppColors.textTertiary)
        }
    }

    func formatVolume(_ v: Double) -> String {
        if v >= 1000000000000 { return String(format: "%.2f万亿", v / 1000000000000) }
        else if v >= 100000000 { return String(format: "%.2f亿", v / 100000000) }
        else if v >= 10000 { return String(format: "%.2f万", v / 10000) }
        else { return String(format: "%.0f", v) }
    }

    /// 主图竖轴顶部标签的垂直位置：单行时保持原轴顶对齐；两行（第二个光标）时整体下移，让标签完全落在主图内、顶部不外溢

    func timeAxis(width: CGFloat, candleSpacing: CGFloat, height: CGFloat) -> some View {
        let left = sortedData[startIndex].formattedDateWithWeekday
        let right = sortedData[endIndex].formattedDateWithWeekday
        return ZStack {
            // 指标覆盖进度条：直观显示已计算的历史范围（背景层，文字在上层不受影响）
            if showCoverageBar {
                coverageProgressBar(width: width, height: height)
            }
            HStack(spacing: 0) {
                Text(left).font(.system(size: 11)).foregroundColor(AppColors.textTertiary)
                if !isLinkedTile {
                    Text("   周期数\(count)个").font(.system(size: 11)).foregroundColor(AppColors.textTertiary)
                }
                Spacer()
            }
            .padding(.leading, 12)   // 起始文字朝中间偏移 4pt
            Text(right).font(.system(size: 11)).foregroundColor(AppColors.textTertiary)
                .frame(maxWidth: .infinity, alignment: .trailing)
                .padding(.trailing, 4)   // 截止文字朝中间偏移 4pt
            // 联动多图：时间轴中间只显示周期数字，居中显示（单图保持「周期数xxx个」样式）
            if isLinkedTile {
                Text("\(count)").font(.system(size: 11)).foregroundColor(AppColors.textTertiary)
                    .frame(maxWidth: .infinity, alignment: .center)
            }
            // 📌 开启且第一个固定光标存在时：固定光标的行情数据覆盖显示在时间轴上（第二个光标出现后依然持续显示）
            if let pinnedIndex, pinnedIndex >= startIndex, pinnedIndex <= endIndex {
                let item = sortedData[pinnedIndex]
                let prev = prevClose(of: pinnedIndex)
                let changePct = prev > 0 ? (item.close - prev) / prev * 100 : 0
                // 振幅 = (最高 − 最低) / 昨收 × 100；无昨收（首根）时以开盘价为基数，与行情表口径一致
                let ampBase = pinnedIndex > 0 && prev > 0 ? prev : item.open
                let amplitude = ampBase > 0 ? (item.high - item.low) / ampBase * 100 : 0
                // 时间轴行情覆盖：多图可单指横向拖动查看完整数据；单图保持原始紧凑布局
                let overlayContent = HStack(spacing: 6) {
                    axisKV("开", String(format: "%.2f", item.open), AppColors.textPrimary)
                    axisKV("收", String(format: "%.2f", item.close), item.isUp ? upColor : downColor)
                    axisKV("高", String(format: "%.2f", item.high), upColor)
                    axisKV("低", String(format: "%.2f", item.low), downColor)
                    axisKV("涨", String(format: "%+.2f%%", changePct), changePct >= 0 ? upColor : downColor)
                    axisKV("振", String(format: "%.2f%%", amplitude), AppColors.textPrimary)
                    if !hideQuoteTurnover {
                        axisKV("额", item.formattedTurnover, AppColors.textPrimary)
                    }
                }
                Group {
                    if isLinkedTile {
                        // fixedSize：覆盖内容按完整单行自然宽呈现，不压缩/省略，超宽靠拖动查看；
                        // initiallyCentered：行情数据栏初始在可视范围内居中（指标数据栏仍左对齐）
                        InfoPannerCenter(ownerIndex: selfIndex,
                                         initiallyCentered: true,
                                         onDragStateChange: { dirty in if dirty { self.onInfoRowPanned?(true) } }) {
                            overlayContent.fixedSize(horizontal: true, vertical: false)
                        }
                    } else {
                        overlayContent
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 2)
                .background(AppColors.pageBackground.opacity(0.95))
                .frame(maxWidth: .infinity, alignment: .center)
            }
        }
        .frame(width: width, height: height)
        .background(AppColors.pageBackground)
    }

    /// 是否显示指标覆盖进度条：后台正确计算尚未覆盖全部历史（非放大模式），算完（bgCoverageEnd 到末尾）后消失
    var showCoverageBar: Bool {
        !mainFullscreen && !sortedData.isEmpty && computation.bgCoverageEnd < sortedData.count - 1
    }

    /// 时间轴栏中间的指标覆盖进度条：高亮段表示后台已正确计算的覆盖范围 [0...bgCoverageEnd]
    /// 占全部数据的比例（横向代表 旧→新），从数据开头（最左）向右逐块推进，直观显示当前标的
    /// 已"精确计算"了多少历史；与普通从左往右推动的进度条不同，它反映的是真实计算覆盖范围
    func coverageProgressBar(width: CGFloat, height: CGFloat) -> some View {
        let total = CGFloat(max(1, sortedData.count))
        let endRatio = CGFloat(min(computation.bgCoverageEnd, sortedData.count - 1) + 1) / total
        let barWidth = min(width * 0.72, 340)
        let barHeight: CGFloat = 4
        return ZStack(alignment: .leading) {
            Capsule().fill(AppColors.textTertiary.opacity(0.18))
            Capsule()
                .fill(AppColors.accent)
                .frame(width: max(0, barWidth * endRatio), height: barHeight)
        }
        .frame(width: barWidth, height: barHeight)
        .position(x: width / 2, y: height / 2)
        .animation(.easeInOut(duration: 0.15), value: computation.bgCoverageEnd)
    }

    /// 行情信息栏当前取数的 K 线下标：
    /// 光标（联动复盘/范围框视图里本地「第二个十字光标」存在时取第二光标）所在根，否则取屏幕最右边那根。
    /// 光标索引不在当前可见窗口内（如自动播放推进窗口后旧光标越界）时回落到最右一根，避免整行空白。
    var quoteRowIndex: Int {
        if let c = legendCursorIndex, c >= startIndex, c <= endIndex, c >= 0, c < sortedData.count {
            return c
        }
        return endIndex
    }

    /// 行情信息栏取数用的 K 线：第二光标一律读真实K线；联动复盘光标索引处才读合成K线（开收高低/量额随合成变化）
    func quoteRowItem(at index: Int) -> KlineItem {
        legendFollowsSecondCursor ? sortedData[index] : cursorDisplayItem(at: index)
    }

    /// 百分比口径基数（昨收）：有上一根且昨收 > 0 用昨收；首根无昨收时退化用本根开盘价（与行情表口径一致）。
    /// 镜像模式分子分母同号，百分比数值不变，直接用原始价格计算。
    func quotePctBase(at index: Int, item: KlineItem) -> Double {
        if index > 0, index < sortedData.count, sortedData[index - 1].close > 0 {
            return sortedData[index - 1].close
        }
        return item.open
    }

    /// 行情数据行（位于主图指标两行下方、主图上方）：
    /// 十字光标出现时显示光标所在K线 开/收/高/低/额（绝对值），
    /// 无光标时显示当前屏幕最右边那根K线的行情数据（固定光标的行情数据改由时间轴覆盖显示）
    func axisQuoteRow(width: CGFloat, height: CGFloat) -> some View {
        ZStack {
            let quoteIndex = quoteRowIndex
            if quoteIndex >= startIndex, quoteIndex <= endIndex, quoteIndex >= 0, quoteIndex < sortedData.count {
                let item = quoteRowItem(at: quoteIndex)
                // 空头镜像：开/收/高/低取负显示
                let o = mir(item.open), c = mir(item.close), h = mir(item.high), l = mir(item.low)
                let isUpMirror = mainMirrored ? !item.isUp : item.isUp
                // 行情数据行：多图可单指横向拖动查看完整数据；单图保持原始紧凑布局
                let quoteRowContent = HStack(spacing: 6) {
                    axisKV("开", String(format: "%.2f", o), AppColors.textPrimary)
                    axisKV("收", String(format: "%.2f", c), isUpMirror ? upColor : downColor)
                    axisKV("高", String(format: "%.2f", h), upColor)
                    axisKV("低", String(format: "%.2f", l), downColor)
                    if !hideQuoteTurnover {
                        axisKV("额", item.formattedTurnover, AppColors.textPrimary)
                    }
                }
                Group {
                    if isLinkedTile {
                        // fixedSize：行情内容按完整单行自然宽呈现，不压缩/省略，超宽靠拖动查看；
                        // initiallyCentered：行情数据栏初始在可视范围内居中（指标数据栏仍左对齐）
                        InfoPannerCenter(ownerIndex: selfIndex,
                                         initiallyCentered: true,
                                         onDragStateChange: { dirty in if dirty { self.onInfoRowPanned?(true) } }) {
                            quoteRowContent.fixedSize(horizontal: true, vertical: false)
                        }
                    } else {
                        quoteRowContent
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 2)
                .frame(maxWidth: .infinity, alignment: .center)
            }
        }
        .frame(width: width, height: height)
        .background(AppColors.pageBackground)
    }

    /// 行情百分比行（位于行情数据行正下方、主图上方）：
    /// 显示光标所在K线（无光标时最右K线）的开盘/收盘/最高/最低相对昨收的百分比与振幅百分比；
    /// 涨跌方向按正负红涨绿跌着色，振幅无方向用主文字色。
    func axisQuotePctRow(width: CGFloat, height: CGFloat) -> some View {
        ZStack {
            let quoteIndex = quoteRowIndex
            if quoteIndex >= startIndex, quoteIndex <= endIndex, quoteIndex >= 0, quoteIndex < sortedData.count {
                let item = quoteRowItem(at: quoteIndex)
                let base = quotePctBase(at: quoteIndex, item: item)
                let openPct = base > 0 ? (item.open - base) / base * 100 : 0
                let closePct = base > 0 ? (item.close - base) / base * 100 : 0
                let highPct = base > 0 ? (item.high - base) / base * 100 : 0
                let lowPct = base > 0 ? (item.low - base) / base * 100 : 0
                let amplitude = base > 0 ? (item.high - item.low) / base * 100 : 0
                let pctRowContent = HStack(spacing: 6) {
                    axisKV("开", String(format: "%+.2f%%", openPct), openPct >= 0 ? upColor : downColor)
                    axisKV("收", String(format: "%+.2f%%", closePct), closePct >= 0 ? upColor : downColor)
                    axisKV("高", String(format: "%+.2f%%", highPct), highPct >= 0 ? upColor : downColor)
                    axisKV("低", String(format: "%+.2f%%", lowPct), lowPct >= 0 ? upColor : downColor)
                    axisKV("振", String(format: "%.2f%%", amplitude), AppColors.textPrimary)
                }
                Group {
                    if isLinkedTile {
                        InfoPannerCenter(ownerIndex: selfIndex,
                                         initiallyCentered: true,
                                         onDragStateChange: { dirty in if dirty { self.onInfoRowPanned?(true) } }) {
                            pctRowContent.fixedSize(horizontal: true, vertical: false)
                        }
                    } else {
                        pctRowContent
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 2)
                .frame(maxWidth: .infinity, alignment: .center)
            }
        }
        .frame(width: width, height: height)
        .background(AppColors.pageBackground)
    }

    /// 时间轴上紧凑的"标题:值"单元（标题灰色小字、值带色）
    func axisKV(_ title: String, _ value: String, _ color: Color) -> some View {
        HStack(spacing: 2) {
            Text(title).font(.system(size: 11)).foregroundColor(AppColors.textTertiary)
            Text(value).font(.system(size: 11)).foregroundColor(color)
        }
    }

/// 光标所在K线的前一根收盘价（涨幅基准）

    func prevClose(of index: Int) -> Double {
        guard index > 0, index < sortedData.count else { return index < sortedData.count ? sortedData[index].close : 0 }
        return sortedData[index - 1].close
    }

}


