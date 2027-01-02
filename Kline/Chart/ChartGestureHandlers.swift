//
//  ChartGestureHandlers.swift
//  Kline
//
//  图表手势处理：单指拖动状态机（主图光标/第二光标/平移缩放）、副图整体卡片切换手势、
//  双指手势回调与退出窗口推算。从 KlineChartView.swift 拆分（方法平移，private 放宽 internal）。
//

import SwiftUI
import UIKit

extension KlineChartView {

    func chartDragGesture(width: CGFloat, candleSpacing: CGFloat,
                                  mainTop: CGFloat, mainBottom: CGFloat,
                                  s1Top: CGFloat, s1Bottom: CGFloat,
                                  s2Top: CGFloat, s2Bottom: CGFloat,
                                  s3Top: CGFloat, s3Bottom: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .local)
            .onChanged { value in
                // 新触摸立即终止进行中的惯性滑动（含对齐归零）；未在惯性中时为空操作
                cancelPanInertia()
                // 图表选价模式：主图任意触摸/拖动都只移动十字光标选价，不平移不缩放
                if isPricePicking {
                    drag.isDragging = true
                    drag.lastTouchX = value.location.x
                    // 仅主图区域可作为价格选取坐标；副图/图例区域触摸忽略，避免把 y 夹到边界误选极值
                    guard value.location.y >= mainTop, value.location.y <= mainBottom else { return }
                    updatePricePicker(at: value.location, candleSpacing: candleSpacing,
                                      mainTop: mainTop, mainBottom: mainBottom,
                                      mainHeight: mainBottom - mainTop)
                    return
                }
                // 本次横向位移增量（相对上一次记录的触摸 x），用于「光标撞到主图边缘后继续同向拖动 → 窗口反向滚动」
                let cursorDx = value.location.x - drag.lastTouchX
                guard !menuIsOpen else { return }
                // 双指手势进行中：平移/缩放由双指手势统一处理，单指手势跳过，避免重复平移/误触发
                if drag.twoFingerActive { return }
                // 手势作用域固定为起点所在区域：主图由图表手势状态机处理；
                // 所有副图面板整体视作一个手势区域，由独立的 subAreaTapGesture 处理两侧轻点切标，
                // 主图状态机对副图起点全程忽略（副图拖动不再触发任何切换）。
                let sy = value.startLocation.y
                let startInMain = isInPanel(sy, mainTop, mainBottom)
                let startInS1 = isInPanel(sy, s1Top, s1Bottom)
                let startInS2 = isInPanel(sy, s2Top, s2Bottom)
                let startInS3 = isInPanel(sy, s3Top, s3Bottom)
                if !startInMain && (startInS1 || startInS2 || startInS3) {
                    // 训练态不处理副图触摸信号：直接返回，不写任何手势状态
                    if isTrainingMode { return }
                    // 副图手势交给 subAreaTapGesture：这里每帧都会进入 onChanged，
                    // 必须避免重复写 @State（否则每个拖动帧都让整个 KlineChartView body 重算，旧设备明显掉帧）
                    if !drag.startedInSubchart { drag.startedInSubchart = true }
                    return
                }
                if drag.startedInSubchart { drag.startedInSubchart = false }
                guard startInMain else { return }
                if !drag.beginLogged {
                    drag.beginLogged = true
                    DebugLogger.shared.log("[惯性手势] 开始 起点y=\(String(format: "%.0f", sy)) 面板=\(startInMain ? "主图" : (startInS1 ? "副图1" : "副图2")) twoFinger=\(drag.twoFingerActive) frozen=\(isLinkedFrozenView) 光标=\(selectedIndex != nil)")
                }
                // 多周期联动范围框：起点命中竖轴 → 本次手势只编辑该侧边界。
                // 命中后全程 return，绝不进入光标/平移/缩放分支（与主图视口严格隔离）。
                if rangeLinkEnabled {
                    if !drag.rangeDragDecided {
                        drag.rangeDragDecided = true
                        drag.rangeDragEdge = linkedRangeEdge(atX: value.startLocation.x,
                                                             startIndex: startIndex,
                                                             candleSpacing: candleSpacing,
                                                             panOffset: panOffset)
                        // 命中范围框竖轴：终止可能仍在跑的光标贴边自动滚动，
                        // 否则它会在范围框拖动期间持续移动主图视口（违反视口/选区隔离）
                        if drag.rangeDragEdge != nil {
                            stopEdgeAutoScroll()
                        }
                    }
                    if let edge = drag.rangeDragEdge {
                        drag.isDragging = true
                        drag.lastTouchX = value.location.x
                        // 3pt 阈值：轻点竖轴不改范围
                        if abs(value.translation.width) >= 3 || abs(value.translation.height) >= 3 {
                            drag.rangeDragActive = true
                        }
                        if drag.rangeDragActive {
                            dragLinkedRange(edge: edge, toX: value.location.x,
                                            startIndex: startIndex, candleSpacing: candleSpacing)
                        }
                        return
                    }
                }
                // 联动会话中非来源的**同周期**视图：忽略一切单指操作
                // （不接管来源、不平移缩放、不放光标；双指平移/缩放在独立手势层，不受影响）
                if isLinkedFrozenView { return }
                // 联动会话中非来源的小周期范围框 / 大周期复盘视图：
                // - 本地第二光标**已存在** → 单指拖动只移动第二光标（不接管来源、不平移缩放）；
                // - 第二光标**不存在** → 不拦截，单指照常走下方 pan/zoom 逻辑（双指缩放在独立手势层，始终可用）。
                if isLinkedSecondCursorView && secondCursorIndex != nil {
                    drag.isDragging = true
                    drag.lastTouchX = value.location.x
                    if abs(value.translation.width) > 6 || abs(value.translation.height) > 6 {
                        let col = Int((value.location.x / candleSpacing).rounded(.down))
                        let idx = startIndex + col
                        if idx >= startIndex && idx <= endIndex {
                            secondCursorIndex = idx
                            secondCursorY = value.location.y
                            drag.secondCursorDragging = true   // 注意：不能写 drag.cursorDragging，否则会隐藏范围框
                        }
                    }
                    return
                }
                drag.isDragging = true
                // 记录最近触摸位置，作为双指缩放时的锚点（双指质心）
                drag.lastTouchX = value.location.x

                if selectedIndex != nil {
                    // 仅当真正拖动（移动超过阈值）时光标跟随手指；纯点击不移动光标，
                    // 避免"点击取消光标"时先跳到触摸位置再消失
                    if abs(value.translation.width) > 6 || abs(value.translation.height) > 6 {
                        let col = Int((value.location.x / candleSpacing).rounded(.down))
                        let idx = startIndex + col
                        let maxOff = max(0, sortedData.count - count)
                        // 贴边自动拖动进行中：只要手指仍停在主图外侧一半（越过中线）就保持
                        // 「光标贴边 + 窗口持续滚动」，与手指是否还在移动无关（动画器在滚）；
                        // 手指退回内侧一半内才解除，交回下方常规跟随逻辑
                        if drag.edgeAutoScrollDir != 0 {
                            let stillOutside = drag.edgeAutoScrollDir > 0
                                ? value.location.x > width / 2
                                : value.location.x < width / 2
                            if stillOutside {
                                linkUserDragging = true
                                crosshairY = value.location.y
                                drag.cursorDragging = true
                                return
                            }
                            stopEdgeAutoScroll()
                        }
                        // 光标撞到主图左缘仍继续向左拖：光标越过左缘继续朝更早的K线走
                        //（内容向右滚动、左侧露出更早数据），光标贴左缘；
                        // 随后转入「按住持续滚动」——手指停住不动也继续滚，直至抬手或手指退回内侧一半
                        if col <= 0 && cursorDx < -0.5 {
                            linkUserDragging = true
                            endOffset = min(maxOff, endOffset + 1)
                            selectedIndex = max(0, startIndex)
                            crosshairY = value.location.y
                            startEdgeAutoScroll(direction: -1, candleSpacing: candleSpacing)
                        }
                        // 光标撞到主图右缘仍继续向右拖：光标越过右缘继续朝更新的K线走
                        //（内容向左滚动、右侧露出更新数据），光标贴右缘；同样转入「按住持续滚动」
                        else if col >= (count - 1) && cursorDx > 0.5 {
                            linkUserDragging = true
                            endOffset = max(0, endOffset - 1)
                            selectedIndex = min(sortedData.count - 1, endIndex)
                            crosshairY = value.location.y
                            startEdgeAutoScroll(direction: 1, candleSpacing: candleSpacing)
                        }
                        // 常规：光标在窗口内跟随手指
                        else if idx >= startIndex && idx <= endIndex {
                            linkUserDragging = true   // 用户直接拖动光标（用于联动来源标记）
                            selectedIndex = idx
                            crosshairY = value.location.y
                        }
                        drag.cursorDragging = true
                    }
                } else if startInMain && drag.dragMode == .none {
                    if abs(value.translation.height) > abs(value.translation.width) && abs(value.translation.height) > 4 {
                        drag.dragMode = .zoom
                        DebugLogger.shared.log("[惯性手势] 模式判定 → zoom（垂直主导 w=\(String(format: "%.1f", value.translation.width)) h=\(String(format: "%.1f", value.translation.height))，该手势不产生横向惯性）")
                    } else if abs(value.translation.width) > 4 {
                        drag.dragMode = .pan
                        drag.resetPanIntent()   // 抬手意图（最后移动时间/方向）从本次平移起点重新累计
                        DebugLogger.shared.log("[惯性手势] 模式判定 → pan（水平平移）")
                    }
                    drag.lastPanWidth = 0; drag.lastPanHeight = 0
                }

                if drag.dragMode == .zoom {
                    let deltaY = value.translation.height - drag.lastPanHeight
                    drag.lastPanHeight = value.translation.height
                    visibleCount = clamp(visibleCount + deltaY * 0.5, 20, CGFloat(capVisibleCount))
                } else if drag.dragMode == .pan {
                    let delta = value.translation.width - drag.lastPanWidth
                    drag.lastPanWidth = value.translation.width
                    // 记录轨迹（停顿计时 + 末段/峰值速度比较 + 净滑动距离）
                    drag.markPanMove(deltaX: delta, totalX: value.translation.width)
                    // 亚像素平滑平移：先累计像素偏移，累计满一根K线间距才进位移动窗口，保证缓慢拖动也平滑跟手
                    panOffset += delta
                    // 到达数据边界时最多滑出屏幕宽度 1/10 的空白，避免把 K 线拖出大片空白
                    let maxOver = width / 10
                    panOffset = clamp(panOffset, -maxOver, maxOver)
                    let shift = Int((panOffset / candleSpacing).rounded())
                    if shift != 0 {
                        // 下界随右缘走（训练态 = 训练日锚定值）：右缘已被钉住时 applied=0，
                        // 只保留亚像素"橡皮筋"余量，不出现"窗口不动却在进位来回弹"的抖动
                        let newOffset = clamp(endOffset + shift, minPanEndOffset, max(0, sortedData.count - count))
                        let applied = newOffset - endOffset
                        endOffset = newOffset
                        panOffset -= CGFloat(applied) * candleSpacing
                    }
                }
                // 手势不暂停后台预计算：进度条持续推进到消失；
                // 松开后 startPrefetch 会因 token 仍在（任务在跑）而直接跳过，不会重复启动
            }
            .onEnded { value in
                // 图表选价模式：抬手保持选价十字光标显示，仅复位手势状态
                if isPricePicking {
                    drag.isDragging = false
                    drag.cursorDragging = false
                    drag.secondCursorDragging = false
                    drag.dragMode = .none
                    drag.lastPanWidth = 0
                    drag.lastPanHeight = 0
                    drag.twoFingerActive = false
                    drag.beginLogged = false
                    drag.needsRefreshAfterDrag = false
                    linkUserDragging = false
                    panOffset = 0
                    return
                }
                // 训练态：起点落在副图的手势整体不处理（不切标、不放置光标、不做惯性/收尾）
                if isTrainingMode {
                    let sy = value.startLocation.y
                    if !isInPanel(sy, mainTop, mainBottom),
                       isInPanel(sy, s1Top, s1Bottom) || isInPanel(sy, s2Top, s2Bottom)
                            || isInPanel(sy, s3Top, s3Bottom) {
                        drag.isDragging = false
                        drag.cursorDragging = false
                        drag.secondCursorDragging = false
                        drag.dragMode = .none
                        drag.lastPanWidth = 0
                        drag.lastPanHeight = 0
                        drag.twoFingerActive = false
                        drag.beginLogged = false
                        drag.needsRefreshAfterDrag = false
                        linkUserDragging = false
                        return
                    }
                }
                // 副图起点手势由 subAreaTapGesture 负责，这里直接复位防御性状态并返回
                if drag.startedInSubchart {
                    drag.startedInSubchart = false
                    drag.isDragging = false
                    drag.cursorDragging = false
                    drag.secondCursorDragging = false
                    drag.dragMode = .none
                    drag.lastPanWidth = 0
                    drag.lastPanHeight = 0
                    drag.twoFingerActive = false
                    drag.beginLogged = false
                    linkUserDragging = false
                    return
                }
                // 多周期联动范围框：本次手势若命中竖轴，抬手只复位手势状态；
                // 不触发轻点放/清光标、不启动惯性、不重算窗口（视口没有变化）
                let wasRangeDrag = drag.rangeDragEdge != nil
                drag.rangeDragDecided = false
                drag.rangeDragEdge = nil
                drag.rangeDragActive = false
                if wasRangeDrag {
                    drag.isDragging = false
                    drag.cursorDragging = false
                    drag.secondCursorDragging = false
                    drag.dragMode = .none
                    drag.lastPanWidth = 0
                    drag.lastPanHeight = 0
                    drag.beginLogged = false
                    drag.twoFingerActive = false
                    linkUserDragging = false
                    drag.needsRefreshAfterDrag = false
                    panOffset = 0
                    // 与普通手势收尾同一口径：范围框拖动期间被 isDragging 推迟的后台指标提交，
                    // 在这里一次性补提交/恢复预取；视口与数据都没变，命中缓存时开销极低
                    refreshCurves()
                    startPrefetch()
                    return
                }
                // 惯性判定：仅「主图区平移拖动」抬手时触发；四条件（停顿/距离/末段同向/末段未明显减速）见 releaseDirection。
                // 光标拖动（dragMode == .none）、垂直缩放均不产生惯性。
                let wasPan = drag.dragMode == .pan
                let flingDir: CGFloat = drag.releaseDirection(isPanGesture: wasPan, width: width, source: "单指")
                let endStartMain = isInPanel(value.startLocation.y, mainTop, mainBottom)
                DebugLogger.shared.log("[惯性手势] 抬手 pan=\(wasPan) 方向=\(flingDir) 起点主图=\(endStartMain) menu=\(menuIsOpen) frozen=\(isLinkedFrozenView) 光标=\(selectedIndex != nil) endOffset=\(endOffset) maxOffset=\(max(0, sortedData.count - count)) panOffset=\(String(format: "%.1f", panOffset)) count=\(count) data=\(sortedData.count)")
                drag.beginLogged = false
                drag.lastPanWidth = 0; drag.lastPanHeight = 0; drag.dragMode = .none
                // 兜底：无论手势如何结束（含双指手势被中断），都清除双指状态，避免残留拦截后续单指拖动
                drag.twoFingerActive = false
                // 光标贴边自动拖动进行中：抬手**不停止**——继续以每秒一根K线的速度滚动，
                // 直到该光标被现有任何方式清除、手指反向退回主图内侧一半、或滚到数据边界。
                // 因此这里不做 panOffset 对齐与指标重算（滚动仍在继续），只复位手势态。
                // 例外：本次是轻点（无位移）→ 视为"清除光标"操作，停滚动并照常走下方轻点逻辑
                if drag.edgeAutoScrollDir != 0 {
                    drag.isDragging = false
                    let isTapOnAutoScroll = abs(value.translation.width) < 6 && abs(value.translation.height) < 6
                    if !isTapOnAutoScroll { return }
                    stopEdgeAutoScroll()
                }
                // 联动非来源的**同周期**视图：单指手势全程忽略，不产生任何光标/窗口变化
                if isLinkedFrozenView {
                    drag.isDragging = false
                    drag.cursorDragging = false
                    drag.secondCursorDragging = false
                    return
                }
                // 联动非来源的小周期范围框 / 大周期复盘视图且本地第二光标**已存在**：
                // 拖动结束复位标记；轻点则只在本地取消第二光标（不发布、不影响来源视图的
                // 合成/范围框与其他视图；整组联动的取消仍由来源视图再点一下负责）。
                // 第二光标不存在时不走这里——复盘/范围框视图的拖动是正常 pan/zoom，轻点在下方放置第二光标。
                if isLinkedSecondCursorView && secondCursorIndex != nil {
                    let wasSecondDragging = drag.secondCursorDragging
                    drag.isDragging = false
                    drag.secondCursorDragging = false
                    panOffset = 0
                    guard !menuIsOpen, !suppressCrosshair else { return }
                    if !wasSecondDragging {
                        let y = value.location.y
                        let inPanel = isInPanel(y, mainTop, mainBottom)
                            || isInPanel(y, s1Top, s1Bottom) || isInPanel(y, s2Top, s2Bottom)
                        let isTap = abs(value.translation.width) < 6 && abs(value.translation.height) < 6
                        if isTap && inPanel { clearSecondCursor() }
                    }
                    return
                }
                // 关键：无论手势如何结束（含提前 return 的分支），都必须重置拖拽状态，
                // 否则 isDragging 一直为 true，后续切换/修改指标的重算都会被跳过
                drag.isDragging = false
                // 用户拖动结束，清除联动来源标记（之后的光标变化都是回声/联动，不再触发左侧居中）
                linkUserDragging = false
                // 平移/缩放会改变可见窗口，指标裁剪区间需跟随；这里无条件重算一次。
                // 无窗口变化（如轻点）时裁剪区间缓存键不变，直接复用缓存，开销几乎为零
                drag.needsRefreshAfterDrag = false
                // 四条件全部满足的甩动抬手 → 启动横向惯性滑动：沿滑动主方向匀速
                // 滑行 2 秒、走 2 屏K线，到点（或撞到数据边界）直接停在对齐位置。
                // 停顿/短距微调/末段减速或反向回位：不启动惯性（panOffset 立即对齐归零）。
                // 惯性期间平移推进与本 pan 分支同构；对齐归零/重算/预取延迟到惯性结束。
                if startPanInertia(direction: flingDir, width: width, candleSpacing: candleSpacing) { return }
                panOffset = 0
                refreshCurves()
                // 拖动结束，恢复后台历史预计算（从当前已覆盖区间继续向历史扩展）
                startPrefetch()
                guard !menuIsOpen else { drag.cursorDragging = false; return }
                if drag.cursorDragging { drag.cursorDragging = false; return }
                let y = value.location.y
                // 轻点放置/取消光标的作用域同样不含副图3（面板手势已禁用，预留给虚拟按钮）
                let inPanel = isInPanel(y, mainTop, mainBottom) || isInPanel(y, s1Top, s1Bottom) || isInPanel(y, s2Top, s2Bottom)
                let isTap = abs(value.translation.width) < 6 && abs(value.translation.height) < 6
                // 「边」调节分割线时禁止产生/清除十字光标
                if suppressCrosshair { return }
                // 多周期联动范围框待放置态：在任意联动视图主图轻点 → 以该 K 线为中心生成初始范围；
                // 其他手势（拖动平移/惯性）照常可用；副图/图例轻点不响应
                if rangeLinkEnabled, linkSync.rangePlacementPending, linkSync.rangeSelection == nil {
                    guard isTap, isInPanel(y, mainTop, mainBottom) else { return }
                    placeInitialLinkedRange(atX: value.location.x,
                                            candleSpacing: candleSpacing,
                                            startIndex: startIndex)
                    return
                }
                if isTap && inPanel {
                    let col = Int((value.location.x / candleSpacing).rounded(.down))
                    let idx = startIndex + col
                    if isLinkedSecondCursorView {
                        // 非来源复盘/范围框视图：轻点放置纯本地第二光标（走到这里时它必然不存在），
                        // 不设联动来源标记、不写 selectedIndex，因此不会接管来源/广播给其他视图，
                        // 复盘视图里再点也只取消本地第二光标，绝无可能取消整组联动。
                        // 仅限主图区域轻点放置：副图一/副图二区域轻点不放（副图三面板手势整体禁用）。
                        if isInPanel(y, mainTop, mainBottom), idx >= startIndex && idx <= endIndex {
                            secondCursorIndex = idx
                            secondCursorY = y
                        }
                    } else {
                        // 点击（无论放置还是清除光标）都视为用户直接操作（联动来源），
                        // 让本次取消/放置都能被联动到其它视图
                        linkUserDragging = true
                        if selectedIndex != nil {
                            selectedIndex = nil; crosshairY = nil
                        } else if idx >= startIndex && idx <= endIndex {
                            // 点击创建光标也视为用户直接操作（联动来源标记），使右视图点击能同步到左视图
                            selectedIndex = idx; crosshairY = value.location.y
                        }
                    }
                }
            }
    }

    /// 记录当前图表的周期与指标配置状态到沙盒 debug_log.txt（供外部自动化校验）
    func logChartState() {
        let mains = config.mainIndicators(for: self.period).sorted().joined(separator: ",")
        let subs = config.subSelections(for: self.period)
            .map { sel in sel.customID.map { "\(sel.kind)#\(String($0.uuidString.prefix(8)))" } ?? sel.kind }
            .joined(separator: ",")
        let custom = config.activeCustomIndicatorID(for: self.period)
            .map { String($0.uuidString.prefix(8)) } ?? "无"
        DebugLogger.shared.log("图表出现 标的:\(metaId.map(String.init) ?? "无") 周期:\(self.period.rawValue) 主图:[\(mains)] 副图:[\(subs)] 自定义:\(custom)")
    }

    // MARK: - 副图两侧轻点切换（左右滑动切换已删除）

    /// 副图整体区域轻点手势：起点落在任意副图面板（副图1/2/3 统一）且抬手位移 < 6pt 时，
    /// 按整屏中线判定左/右半区，交给 KlineCardSwitchController 瞬间切换上一个 / 下一个标的。
    /// 副图区域内拖动不再做任何卡片跟手位移或切换。
    func subAreaTapGesture(chartOriginY: CGFloat,
                           s1Top: CGFloat, s1Bottom: CGFloat,
                           s2Top: CGFloat, s2Bottom: CGFloat,
                           s3Top: CGFloat, s3Bottom: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 0,
                    coordinateSpace: .named(KlineCardSwitchController.coordinateName))
            .onEnded { value in
                guard !drag.twoFingerActive,
                      let controller = cardSwitch,
                      cardSwitchPageWidth > 1,
                      !menuIsOpen,
                      !isTrainingMode else { return }
                // 范围框待放置期间副图轻点不切标（避免在等待点按主图时误切标的）
                if rangeLinkEnabled, linkSync.rangePlacementPending, linkSync.rangeSelection == nil { return }
                let isTap = abs(value.translation.width) < 6 && abs(value.translation.height) < 6
                guard isTap else { return }
                let localY = value.startLocation.y - chartOriginY
                let inSub = isInPanel(localY, s1Top, s1Bottom)
                    || isInPanel(localY, s2Top, s2Bottom)
                    || isInPanel(localY, s3Top, s3Bottom)
                guard inSub else { return }
                controller.handleSubAreaTap(atX: value.location.x, pageWidth: cardSwitchPageWidth)
            }
    }

    // MARK: - 图表选价模式（快捷交易面板委托价选价，复用既有十字光标）

    /// 响应选价模式开关：进入时保存原看盘光标快照并把十字光标定位到初始委托价；
    /// 退出时恢复原光标（原先无光标则清除），保证不影响普通看盘十字光标。
    func handlePricePickerStateChange(_ picking: Bool) {
        // 当前页所有周期视图（周/月/季/年及未来新增周期）都可参与选价；
        // 邻卡预渲染（reportsQuickPanelGeometry=false）不参与，避免不可见图表污染选价
        guard reportsQuickPanelGeometry else { return }
        if picking {
            guard !isPricePicking else { return }
            pricePickHadCursor = selectedIndex != nil
            pricePickSavedSelectedIndex = selectedIndex
            pricePickSavedCrosshairY = crosshairY
            isPricePicking = true
            isPickChartActive = false
            pricePickPreview = nil
        } else if isPricePicking {
            isPricePicking = false
            isPickChartActive = false
            pricePickPreview = nil
            if pricePickHadCursor {
                selectedIndex = pricePickSavedSelectedIndex
                crosshairY = pricePickSavedCrosshairY
            } else {
                selectedIndex = nil
                crosshairY = nil
            }
            pricePickSavedSelectedIndex = nil
            pricePickSavedCrosshairY = nil
            pricePickHadCursor = false
        }
    }

    /// 选价手势：横向定位所在 K 线、纵向夹在当前图表主图区域内，
    /// 使用当前图表自己的 priceRange/priceAtY 反算价格并按报价单位量化后回传面板
    func updatePricePicker(at location: CGPoint, candleSpacing: CGFloat,
                           mainTop: CGFloat, mainBottom: CGFloat, mainHeight: CGFloat) {
        let y = min(max(location.y, mainTop), mainBottom)
        let col = Int((location.x / max(candleSpacing, 1)).rounded(.down))
        let idx = min(max(startIndex + col, startIndex), endIndex)
        selectedIndex = idx
        crosshairY = y
        if let raw = priceAtY(y, mainTop: mainTop, mainBottom: mainBottom, mainHeight: mainHeight) {
            let q = QuickTradePricePicker.shared.quantized(raw)
            if q > 0 {
                if pricePickPreview != q { pricePickPreview = q }
                if !isPickChartActive { isPickChartActive = true }
                QuickTradePricePicker.shared.updatePreview(q, token: chartPickToken)
            }
        }
    }

    // MARK: - 双指手势（由 TwoFingerGestureHook 回调驱动）

    /// 双指手势开始：以双指质心起始位置对应K线为缩放锚点，初始化缩放基准
    func handleTwoFingerBegin(centroidX: CGFloat, width: CGFloat) {
        guard !isPricePicking else { return }
        drag.twoFingerActive = true
        // 双指接管：终止进行中的惯性滑动，并取消单指 pan 状态（否则抬手时会用
        // 双指接管前的陈旧移动记录误触发一次惯性）；抬手意图状态清零，从双指质心重新累计
        cancelPanInertia()
        // 同时终止「光标贴边自动拖动」：双指接管后窗口由双指手势统一控制
        stopEdgeAutoScroll()
        drag.dragMode = .none
        drag.lastPanWidth = 0
        drag.resetPanIntent()
        // 双指手势接管：复位单指光标拖动状态，避免粘滞导致联动被忽略
        linkUserDragging = false
        drag.cursorDragging = false
        // 双指接管同时作废「范围框单指拖动」latch：单指手势被双指打断时 onEnded 未必会来，
        // 残留的 rangeDragEdge 会让下一次单指触摸被误判为范围框拖动
        drag.rangeDragDecided = false
        drag.rangeDragEdge = nil
        drag.rangeDragActive = false
        selectedIndex = nil; crosshairY = nil
        clearSecondCursor()
        zoomBase = visibleCount
        zoomAnchorIndex = nil
        let spacing = width / CGFloat(max(1, count))
        let anchor = startIndex + Int((max(0, centroidX) / spacing).rounded(.down))
        zoomAnchorIndex = clamp(anchor, 0, max(0, sortedData.count - 1))
        zoomAnchorOffset = (CGFloat(zoomAnchorIndex! - startIndex) + 0.5) * spacing
        // 手势不暂停后台预计算：进度条持续推进到消失
    }

    /// 双指手势中：质心横向位移 dx → 平移（锚点K线随双指移动）；缩放 scale → 围绕锚点缩放
    func handleTwoFingerChange(scale: CGFloat, centroidDeltaX: CGFloat, width: CGFloat) {
        guard drag.twoFingerActive, !isPricePicking else { return }
        // 记录轨迹（与单指同源；纯缩放 deltaX=0 时不刷新不计轨迹）
        drag.twoFingerTravelX += centroidDeltaX
        drag.markPanMove(deltaX: centroidDeltaX, totalX: drag.twoFingerTravelX)
        // 平移：锚点屏幕位置随双指质心整体横向位移移动
        zoomAnchorOffset += centroidDeltaX
        // 缩放：围绕锚点缩放（锚点K线保持在同一屏幕位置）
        let newCountF = clamp(zoomBase / scale, 20, CGFloat(capVisibleCount))
        let newCount = max(1, Int(newCountF.rounded()))
        visibleCount = newCountF
        if let anchor = zoomAnchorIndex {
            let spacing1 = width / CGFloat(newCount)
            let newStartF = CGFloat(anchor) - zoomAnchorOffset / spacing1 + 0.5
            let newStart = Int(newStartF.rounded())
            let newEnd = newStart + newCount - 1
            let maxEnd = sortedData.count - 1
            let minEnd = max(0, newCount - 1)
            let clampedEnd = min(maxEnd, max(minEnd, newEnd))
            endOffset = maxEnd - clampedEnd
        }
    }

    /// 双指手势结束：复位缩放状态；双指快速横向滑动抬手 → 与单指一致的惯性滑动，
    /// 恢复后台历史预计算（惯性启动时延迟到惯性结束再做）
    func handleTwoFingerEnd(width: CGFloat) {
        if isPricePicking {
            drag.twoFingerActive = false
            return
        }
        zoomBase = visibleCount
        zoomAnchorIndex = nil
        zoomAnchorOffset = 0
        drag.twoFingerActive = false
        // 与单指同一判定（停顿/距离/末段同向/末段未明显减速），方向取滑动主方向
        let dir = drag.releaseDirection(isPanGesture: true, width: width, source: "双指")
        drag.resetPanIntent()
        // 联动冻结视图（非来源同周期）不产生惯性
        if !isLinkedFrozenView {
            let spacing = width / CGFloat(max(1, count))
            if startPanInertia(direction: dir, width: width, candleSpacing: spacing, source: "双指") { return }
        }
        startPrefetch()
    }

    /// 退出放大时按十字光标设定可见窗口：
    /// - 两个光标 A/B：显示 A前10根 + A + A与B之间 + B + B后10根
    /// - 一个光标：以光标为中心显示 100 根（前49 + 光标 + 后50）
    /// - 无光标：保持最新 100 根
    func applyExitWindowFromCursors() {
        let maxEnd = max(0, sortedData.count - 1)
        // 两个光标（固定光标 + 活动光标）：A=左、B=右，显示 [A-10 ... B+10]
        if let aIdx = pinnedIndex, let bIdx = renderCursorIndex, aIdx != bIdx {
            let left = min(aIdx, bIdx)
            let right = max(aIdx, bIdx)
            let start = max(0, left - 10)
            let end = min(maxEnd, right + 10)
            visibleCount = CGFloat(max(20, end - start + 1))
            endOffset = max(0, maxEnd - end)
            return
        }
        // 一个光标：以光标所在K线为中心展开「本视图默认可见数」（前后各半）
        if let center = renderCursorIndex ?? pinnedIndex {
            let n = max(2, Int(viewDefaultVisibleCount.rounded()))
            let half = n / 2
            let start = clamp(center - (half - 1), 0, max(0, maxEnd - (n - 1)))
            let end = min(maxEnd, start + n - 1)
            visibleCount = CGFloat(n)
            endOffset = max(0, maxEnd - end)
            return
        }
        // 无光标：恢复最新「本视图默认可见数」根
        visibleCount = viewDefaultVisibleCount
        endOffset = 0
    }

    /// 生成覆盖单个图表面板区域的双指手势层（按面板分片，不覆盖 legend 行的按钮）
    func twoFingerLayer(width: CGFloat, rect: CGRect) -> some View {
        TwoFingerGestureHook(
            onBegin: { cx in handleTwoFingerBegin(centroidX: cx, width: width) },
            onChange: { scale, dx in handleTwoFingerChange(scale: scale, centroidDeltaX: dx, width: width) },
            onEnd: { handleTwoFingerEnd(width: width) }
        )
        .frame(width: rect.width, height: rect.height)
        .position(x: rect.midX, y: rect.midY)
    }

}
