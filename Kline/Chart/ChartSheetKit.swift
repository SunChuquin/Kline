//
//  ChartSheetKit.swift
//  Kline
//
//  指标选择面板域：底部面板容器、主/副图指标格子与自定义指标行、参数入口、
//  面板头尾组件与内置指标重置。从 KlineChartView.swift 拆分（方法平移）。
//

import SwiftUI

extension KlineChartView {

    // MARK: - 底部面板容器

    func bottomSheet<Content: View>(geometry: GeometryProxy, heightFraction: CGFloat,
                                            @ViewBuilder content: () -> Content,
                                            onClose: @escaping () -> Void) -> some View {
        BottomSheetContainer(geometry: geometry, heightFraction: heightFraction, onClose: onClose) {
            content()
        }
    }

    // MARK: - 主图选择页（紧凑分组 + 编辑图标）

    var mainSheetContent: some View {
        VStack(spacing: 0) {
            sheetHeader(title: "主图指标") { editorUI.showMainSheet = false }
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    // 系统主图指标（数据驱动，集合来自 .tdx SCOPE=main）
                    groupHeader("技术指标公式 · 主图")
                    LazyVGrid(columns: gridColumns, spacing: 8) {
                        ForEach(mainIndicatorDefsForSheet, id: \.id) { def in
                            mainTile(def.name, on: config.mainIndicators(for: self.period).contains(def.id)) { toggleMain(def.id) }
                        }
                    }
                    .padding(.horizontal, 16).padding(.bottom, 6)

                    // 系统指标公式编辑入口
                    if !mainIndicatorDefsForSheet.isEmpty {
                        paramEntryRow(title: "公式编辑 · 技术指标公式") {
                            editorUI.showMainSheet = false
                            editorUI.systemEditorIsMain = true
                            onEditorActivate?()
                            showSystemEditor = true
                        }
                    }

                    groupHeader("自定义技术指标（主图）")
                    HStack {
                        Button("+ 新增/管理") { editorUI.showMainSheet = false; editorUI.editorTarget = .main; onEditorActivate?(); showCustomEditor = true }
                            .font(.system(size: 13)).foregroundColor(AppColors.accent)
                    }
                    .padding(.horizontal, 16).padding(.vertical, 8)
                    if mainCustoms.isEmpty {
                        Text("暂无主图自定义技术指标").font(.system(size: 12)).foregroundColor(AppColors.textTertiary)
                            .padding(.horizontal, 16).padding(.bottom, 12)
                    } else {
                        ForEach(mainCustoms) { ind in mainCustomRow(ind) }
                    }
                    Spacer(minLength: 24)
                }
            }
        }
    }

    var gridColumns: [GridItem] { [GridItem(.adaptive(minimum: 80), spacing: 8)] }

    /// 主图选择页数据驱动指标列表（来自 .tdx SCOPE=main）
    var mainIndicatorDefsForSheet: [SystemIndicatorDef] { SystemIndicatorStore.shared.mainIndicatorDefs(period: self.period) }
    var mainCustoms: [CustomIndicator] { customStore.indicators.filter { $0.scope == .main && availableInCurrentPeriod($0) } }

    /// 该自定义指标是否适用于当前周期（适用范围为全周期 nil 也包含当前周期）
    func availableInCurrentPeriod(_ ind: CustomIndicator) -> Bool {
        let applicable = CustomIndicatorStore.applicablePeriods(of: ind)
        return applicable.contains(period)
    }

    func toggleMain(_ id: String) {
        config.toggleMainIndicator(id, period: self.period)
        recomputeMainCurves(force: true)
    }

    /// 主图指标格：复选框（多选）
    func mainTile(_ title: String, on: Bool, action: @escaping () -> Void) -> some View {
        Button {
            action()
        } label: {
            VStack(spacing: 6) {
                Image(systemName: on ? "checkmark.square.fill" : "square")
                    .font(.system(size: 14))
                    .foregroundColor(on ? AppColors.accent : AppColors.textTertiary.opacity(0.6))
                Text(title).font(.system(size: 13)).foregroundColor(AppColors.textPrimary)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 12)
            .background(Color(uiColor: .systemGray6).opacity(on ? 1 : 0.45))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(on ? AppColors.accent : AppColors.textTertiary.opacity(0.25), lineWidth: on ? 1.5 : 1))
        }
    }

    func mainCustomRow(_ ind: CustomIndicator) -> some View {
        HStack {
            Button {
                if activeCustomIndicator?.id == ind.id { activateCustom(nil) } else { activateCustom(ind) }
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: activeCustomIndicator?.id == ind.id ? "checkmark.circle.fill" : "circle")
                        .foregroundColor(activeCustomIndicator?.id == ind.id ? AppColors.accent : AppColors.textTertiary)
                    RoundedRectangle(cornerRadius: 2).fill(ind.color).frame(width: 14, height: 5)
                    Text(ind.name).font(.system(size: 14)).foregroundColor(AppColors.textPrimary)
                }
            }
            Spacer()
            Button {
                editorUI.showMainSheet = false; editorUI.editorTarget = .main; onEditorActivate?(); showCustomEditor = true
            } label: {
                Image(systemName: "pencil").font(.system(size: 13)).foregroundColor(AppColors.textTertiary)
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 9)
    }

    // MARK: - 副图选择页（紧凑分组 + 编辑图标）

    var subSheetContent: some View {
        let m = model(for: editorUI.editingSlot)
        return VStack(spacing: 0) {
            sheetHeader(title: "选择副图指标 · \(slotTitle(editorUI.editingSlot))") { editorUI.showSubSheet = false }
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(subSelectionGroups, id: \.0) { g, kinds in
                        groupHeader(g)
                        LazyVGrid(columns: gridColumns, spacing: 8) {
                            ForEach(kinds, id: \.self) { k in
                                subTile(k, selected: !m.isCustom && m.kind == k) {
                                    m.activeCustomID = nil
                                    m.kind = k
                                    recordCurrentSubKinds()
                                    recomputeSub(m, force: true)
                                }
                            }
                        }
                        .padding(.horizontal, 16).padding(.bottom, 6)
                    }

                    // 公式式系统指标（有 .tdx 模板，如 MACD/KDJ）才提供公式编辑；VOL/AMO 无模板不提供
                    if !m.isCustom,
                       SystemIndicatorStore.shared.template(for: m.kind, period: self.period) != nil {
                        paramEntryRow(title: "\(m.kind) 公式编辑 · 技术指标公式") {
                            editorUI.showSubSheet = false
                            editorUI.systemEditorIsMain = false
                            editorUI.systemEditorSubId = m.kind
                            onEditorActivate?()
                            showSystemEditor = true
                        }
                    }

                    groupHeader("自定义技术指标（副图）")
                    HStack {
                        Button("+ 新增/管理") { editorUI.showSubSheet = false; editorUI.editorTarget = .sub; onEditorActivate?(); showCustomEditor = true }
                            .font(.system(size: 13)).foregroundColor(AppColors.accent)
                    }
                    .padding(.horizontal, 16).padding(.vertical, 8)
                    if subCustoms.isEmpty {
                        Text("暂无副图自定义技术指标").font(.system(size: 12)).foregroundColor(AppColors.textTertiary)
                            .padding(.horizontal, 16).padding(.bottom, 12)
                    } else {
                        ForEach(subCustoms) { ind in subCustomRow(ind, model: m) }
                    }
                    Spacer(minLength: 24)
                }
            }
        }
    }

    /// 副图选择分组（数据驱动）：内置无模板的 VOL/AMO + 所有 SCOPE=sub 的 .tdx，按 GROUP 分组
    var subSelectionGroups: [(String, [String])] {
        let store = SystemIndicatorStore.shared
        var map: [String: [String]] = [:]
        // 内置无模板项：VOL/AMO 走专用成交量柱绘制，不在 .tdx 中
        map["量能", default: []].append("VOL")
        map["量能", default: []].append("AMO")
        // .tdx 副图：GROUP 取自定义的 tdx 字段
        for def in store.subIndicatorDefs(period: self.period) {
            let g = def.group.isEmpty ? "其他" : def.group
            map[g, default: []].append(def.id)
        }
        var result: [(String, [String])] = []
        for g in SystemIndicatorStore.subGroupOrder where map[g] != nil {
            result.append((g, map[g]!))
        }
        for g in map.keys where !SystemIndicatorStore.subGroupOrder.contains(g) {
            result.append((g, map[g]!))
        }
        return result
    }

    /// 副图指标格：单选，选中名称蓝色
    func subTile(_ title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button {
            action()
        } label: {
            Text(title)
                .font(.system(size: 13, weight: selected ? .semibold : .regular))
                .foregroundColor(selected ? AppColors.accent : AppColors.textPrimary)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
                .background(Color(uiColor: .systemGray6).opacity(selected ? 1 : 0.45))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(selected ? AppColors.accent : AppColors.textTertiary.opacity(0.25), lineWidth: selected ? 1.5 : 1))
        }
    }

    var subCustoms: [CustomIndicator] { customStore.indicators.filter { $0.scope == .sub && availableInCurrentPeriod($0) } }
    func slotTitle(_ slot: SubSlot) -> String {
        switch slot {
        case .top: return "副图一"
        case .bottom: return "副图二"
        case .third: return "副图三"
        }
    }

    func subCustomRow(_ ind: CustomIndicator, model m: SubChartModel) -> some View {
        HStack {
            Button {
                activateSubCustom(m, ind)
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: m.activeCustomID == ind.id ? "checkmark.circle.fill" : "circle")
                        .foregroundColor(m.activeCustomID == ind.id ? AppColors.accent : AppColors.textTertiary)
                    RoundedRectangle(cornerRadius: 2).fill(ind.color).frame(width: 14, height: 5)
                    Text(ind.name).font(.system(size: 14)).foregroundColor(AppColors.textPrimary)
                    if m.activeCustomID == ind.id {
                        Text("当前").font(.system(size: 10)).foregroundColor(AppColors.accent)
                    }
                }
            }
            Spacer()
            Button {
                editorUI.showSubSheet = false; editorUI.editorTarget = .sub; onEditorActivate?(); showCustomEditor = true
            } label: {
                Image(systemName: "pencil").font(.system(size: 13)).foregroundColor(AppColors.textTertiary)
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 9)
    }

    // MARK: - 主体 UI 组件

    /// 全宽参数入口按钮行（打开全屏参数编辑页）
    func paramEntryRow(title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: "slider.horizontal.3")
                    .font(.system(size: 13))
                Text(title)
                    .font(.system(size: 13))
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.system(size: 11))
                    .foregroundColor(AppColors.textTertiary)
            }
            .foregroundColor(AppColors.accent)
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .background(AppColors.accent.opacity(0.06))
            .cornerRadius(8)
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 8)
    }

    func groupHeader(_ title: String) -> some View {
        Text(title)
            .font(.system(size: 11, weight: .medium))
            .foregroundColor(AppColors.textTertiary)
            .padding(.horizontal, 16).padding(.top, 10).padding(.bottom, 2)
    }

    func sheetHeader(title: String, onClose: @escaping () -> Void) -> some View {
        HStack {
            Text(title).font(.system(size: 16, weight: .bold)).foregroundColor(AppColors.textPrimary)
            Spacer()
            Button("重置内置指标") { editorUI.restoreCacheConfigAlert = .confirm }
                .font(.system(size: 13)).foregroundColor(AppColors.statusError)
            Button("完成") { onClose() }.font(.system(size: 14)).foregroundColor(AppColors.accent)
        }
        .padding(.horizontal, 16).padding(.vertical, 12)
        .alert(item: Binding(get: { editorUI.restoreCacheConfigAlert },
                             set: { editorUI.restoreCacheConfigAlert = $0 })) { item in
            switch item {
            case .confirm:
                return Alert(
                    title: Text("重置内置指标"),
                    message: Text("将删除沙盒指标目录（含旧周期子目录）与全部自定义指标，从内置模板重建单目录公式并恢复默认指标选择，确定重置吗？"),
                    primaryButton: .destructive(Text("重置")) { performResetBuiltinIndicators() },
                    secondaryButton: .cancel(Text("取消")))
            case .failed(let msg):
                return Alert(title: Text("无法重置内置指标"),
                             message: Text(msg),
                             dismissButton: .default(Text("好")))
            }
        }
    }

    /// 重置内置指标：
    /// 删除 Documents/indicator（含旧 weekly/monthly/quarterly/yearly 子目录与 USER_*.tdx）→
    /// 清空自定义指标 → 从 bundle 内置模板重建单目录（与重启后的首启重建同一机制）→
    /// 清空内存缓存并按默认指标选择刷新图表（CNB 磁盘缓存保留，默认配置可继续命中）。
    func performResetBuiltinIndicators() {
        let ok = SystemIndicatorStore.shared.resetAllTemplatesAndCustomIndicators()
        guard ok else {
            editorUI.restoreCacheConfigAlert = .failed("重建内置模板失败，请重试或重启 App。")
            return
        }
        ChartCacheStore.shared.clearMemoryOnly()
        ChartConfigStore.shared.resetIndicatorConfigToDefaults()
        syncSubSelectionsFromStore()
        DebugLogger.shared.log("[重置内置指标] 已清空沙盒指标目录与自定义指标，并重建内置模板")
    }
}
