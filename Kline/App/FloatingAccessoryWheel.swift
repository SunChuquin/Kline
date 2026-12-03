//
//  FloatingAccessoryWheel.swift
//  Kline
//
//  原大悬浮按钮已增量改造为「动态式十字光标摇杆」：
//  - 默认仍停留在原悬浮位置，保留 A' / B' 两道同心圆与中心圆点的轻量视觉；
//  - 只能从默认底座的圆盘内按下激活，激活时底座中心瞬移到初始触点；
//  - 初始触点同时是摇杆帽中心，因此按下瞬间的光标偏移恒为 0；
//  - 拖动时摇杆帽在固定半径内做二维位移，只有 X 轴按线性比例映射为相对
//    本次激活基准的 K 线根数（满程 ±10 根，离散步进，无定时器、无连续移动）；
//  - 松手/取消后停止控制，摇杆帽回中、底座回到默认落位。
//
//  原「整钮拖动吸附」与「环上转圈」已被本次摇杆交互取代；中心圆区域的轻点
//  保留原语义：非训练态平移窗口一根并在右缘放光标，训练态推进一个训练日。
//  共用几何 / 落位 / 持久化仍在 FloatingAccessoryShared.swift。
//

import Foundation
import SwiftUI
import Combine

/// 动态摇杆驱动 K 线十字光标
struct FloatingAccessoryWheel: View {

    /// 底部需避让的高度（普通详情页底部栏；与原悬浮按钮保持一致）
    var bottomClearance: CGFloat = 0

    /// 已落位的默认中心点；nil 表示尚未初始化
    @State private var center: CGPoint?
    /// 本次激活的动态底座中心；nil = Idle，使用默认落位。
    /// 只在触摸开始时写入一次，onChanged 不跟随手指重定位。
    @State private var activeCenter: CGPoint?
    /// 摇杆帽相对动态中心的显示偏移（已做圆周半径限制）
    @State private var knobOffset: CGSize = .zero
    /// 是否处于一次有效触摸会话中（含按下但尚未产生步进）
    @State private var isActive = false
    /// 是否处于闲置低透明度状态
    @State private var isDimmed = false
    /// 点击时的果冻缩放（仅保留给原中心轻点动作）
    @State private var jellyScale: CGFloat = 1
    /// 闲置淡出计时令牌：每次触碰自增使在途计时作废
    @State private var idleFadeToken = 0
    /// 当前摇杆会话号；0 = 无会话
    @State private var joystickSession = 0
    /// 本次会话已发布的目标根数（相对激活基准），用于只在整数目标变化时发命令
    @State private var deliveredCandles = 0
    /// 本次触摸是否曾产生非零步进；产生过步进后，松手不得再触发旧的点击平移
    @State private var didStep = false
    /// 本次触摸是否从原 B' 中心圆区域起手（只有该区域的轻点保留旧点击动作）
    @State private var startedInInnerCircle = false
    /// App 进入后台 / 系统中断时结束会话，避免触摸取消后状态粘滞
    @Environment(\.scenePhase) private var scenePhase

    /// 满程对应的 K 线数量：中心到最大水平距离 = ±10 根
    private let maxBars = 10

    /// 摇杆帽中心的活动半径。取 B' 内半径减去摇杆帽半径与 2pt 视觉余量，
    /// 使摇杆帽到达边界时仍完整位于内圆 B' 内；这是固定半径，不随手指位置变化。
    private var joystickRadius: CGFloat {
        max(1, FloatingAccessoryMetrics.wheelInnerDiameter / 2
            - FloatingAccessoryMetrics.wheelDotDiameter / 2 - 2)
    }

    /// 整体透明度：激活时保持完整可见；闲置 0.5 秒后降到 25%。
    /// 不再沿用旧转圈按钮「按住时 50%」的弱化反馈。
    private var overallOpacity: Double {
        if isActive { return 1 }
        return isDimmed ? 0.25 : 1.0
    }

    var body: some View {
        GeometryReader { geo in
            let bounds = FloatingAccessoryPlacement.bounds(
                in: geo.size,
                diameter: FloatingAccessoryMetrics.wheelOuterDiameter,
                bottomClearance: bottomClearance
            )
            let defaultCenter = FloatingAccessoryPlacement.clamped(
                center ?? resolvedCenter(in: geo.size, bounds: bounds),
                in: bounds
            )
            // 激活期间允许底座中心就是触点，即使靠近屏幕边缘导致外圈暂时出屏；
            // 若此时仍夹取到默认合法范围，初始触点与动态中心就不再重合，会产生错误初始偏移。
            let shown = activeCenter ?? defaultCenter

            disc
                .frame(width: FloatingAccessoryMetrics.wheelOuterDiameter,
                       height: FloatingAccessoryMetrics.wheelOuterDiameter)
                .scaleEffect(jellyScale)
                .compositingGroup()
                .opacity(overallOpacity)
                .contentShape(Circle())
                .position(shown)
                // ⚠️ 手势必须挂在 .position 之后：此处 value 的坐标系是 GeometryReader
                // 容器坐标，触点与 activeCenter 可直接相减，不受 scaleEffect 影响。
                .gesture(
                    DragGesture(minimumDistance: 0, coordinateSpace: .local)
                        .onChanged { value in
                            if !isActive {
                                // 动态中心固定为 startLocation，而不是原底座中心。
                                // 随后用当前 location 计算的是「按下之后的移动量」；
                                // 若首帧仍在起点，偏移自然为 0，不会把按偏的距离算进去。
                                beginTouch(at: value.startLocation, defaultCenter: defaultCenter)
                            }
                            updateDrag(to: value.location)
                        }
                        .onEnded { value in
                            endTouch(translation: value.translation)
                        }
                )
                .onAppear {
                    let resolved = FloatingAccessoryPlacement.clamped(
                        center ?? resolvedCenter(in: geo.size, bounds: bounds),
                        in: bounds
                    )
                    center = resolved
                    reportSide(of: resolved, in: geo.size)
                    scheduleIdleFade()
                }
                .onDisappear {
                    idleFadeToken += 1
                    cancelActiveSession()
                    FloatingAccessoryCoordinator.shared.endGesture(.secondary)
                }
                .onChange(of: scenePhase) { phase in
                    // 来电、控制中心、切 App 等可能只给取消而不给 onEnded；统一按释放处理。
                    if phase != .active, isActive {
                        endTouch(translation: .zero, treatAsTap: false)
                    }
                }
                .onChange(of: geo.size) { newSize in
                    // 激活中不重定位动态中心；否则旋转/分屏会破坏本次触摸基准。
                    guard !isActive else { return }
                    let b = FloatingAccessoryPlacement.bounds(
                        in: newSize,
                        diameter: FloatingAccessoryMetrics.wheelOuterDiameter,
                        bottomClearance: bottomClearance
                    )
                    let resolved = FloatingAccessoryPlacement.clamped(
                        center ?? resolvedCenter(in: newSize, bounds: b),
                        in: b
                    )
                    center = resolved
                    reportSide(of: resolved, in: newSize)
                }
                .onReceive(FloatingAccessoryCoordinator.shared.$activeOwner) { owner in
                    // 旧 primary 按钮已移除；只在确有其他手势占用者时响应。
                    guard let owner, owner != .secondary else { return }
                    if isActive { endTouch(translation: .zero, treatAsTap: false) }
                    forceIdle()
                }
                .accessibilityIdentifier("accessory2.button")
                .accessibilityLabel("K线十字光标摇杆")
                .accessibilityValue(isActive ? "拖动中，相对基准 \(deliveredCandles) 根" : "就绪")
        }
    }

    // MARK: - 视觉

    /// A' / B' 两个同心圆 + 摇杆帽 C'。
    /// C' 在 Idle 时位于圆心；激活后其 offset 完全来自本次触摸的二维偏移。
    private var disc: some View {
        let outer = FloatingAccessoryMetrics.wheelOuterDiameter
        let inner = FloatingAccessoryMetrics.wheelInnerDiameter
        let stroke = FloatingAccessoryMetrics.ringStroke
        let strokeWidth = FloatingAccessoryMetrics.ringStrokeWidth
        return ZStack {
            Circle()
                .strokeBorder(stroke, lineWidth: strokeWidth)
                .frame(width: outer, height: outer)
            Circle()
                .strokeBorder(stroke.opacity(isActive ? 0.75 : 0.5), lineWidth: strokeWidth)
                .frame(width: inner, height: inner)
            knob
        }
        .frame(width: outer, height: outer)
    }

    /// 摇杆帽：沿用原 C' 的直径、实心语义色与 1pt 外描边；不使用游戏摇杆式厚重视觉。
    private var knob: some View {
        Circle()
            .fill(FloatingAccessoryMetrics.ringStroke)
            .frame(width: FloatingAccessoryMetrics.wheelDotDiameter,
                   height: FloatingAccessoryMetrics.wheelDotDiameter)
            .overlay(
                Circle().stroke(FloatingAccessoryMetrics.ringStroke,
                                lineWidth: FloatingAccessoryMetrics.wheelDotStrokeWidth)
            )
            .offset(knobOffset)
            .opacity(isDimmed && !isActive ? 0 : 1)
            .scaleEffect(isActive ? 1.08 : 1)
            .animation(.easeOut(duration: 0.08), value: isActive)
    }

    // MARK: - 触摸状态机

    /// 在默认底座的有效圆盘内按下。手势本身只挂在底座上，因此这里不需要再做
    /// 全图命中判定；startLocation 是容器坐标，直接作为本次动态中心。
    private func beginTouch(at startLocation: CGPoint, defaultCenter: CGPoint) {
        cancelIdleFade()
        isActive = true
        activeCenter = startLocation
        knobOffset = .zero
        deliveredCandles = 0
        didStep = false
        joystickSession = FloatingAccessoryCoordinator.shared.beginJoystickSession()
        startedInInnerCircle = distance(from: startLocation, to: defaultCenter)
            <= FloatingAccessoryMetrics.wheelInnerDiameter / 2
        FloatingAccessoryCoordinator.shared.beginGesture(.secondary)
    }

    /// 拖动：先对手指偏移做圆周限制，再只用限制后的 X 分量计算目标根数。
    private func updateDrag(to location: CGPoint) {
        guard let center = activeCenter else { return }
        let dx = location.x - center.x
        let dy = location.y - center.y
        let distance = (dx * dx + dy * dy).squareRoot()

        if distance > joystickRadius, distance > 0 {
            let scale = joystickRadius / distance
            knobOffset = CGSize(width: dx * scale, height: dy * scale)
        } else {
            knobOffset = CGSize(width: dx, height: dy)
        }

        let normalizedX = Double(knobOffset.width / joystickRadius)
        let magnitude = min(Double(maxBars), abs(normalizedX) * Double(maxBars))
        // 与需求中的 C 层 round 一致：0.5 根向远离零的方向取整（5% 即第 1 档），
        // 不使用 Swift rounded() 默认的「银行家舍入」，避免正负半档行为不一致。
        let bars = Int(magnitude.rounded(.toNearestOrAwayFromZero))
        let target = normalizedX > 0 ? bars : (normalizedX < 0 ? -bars : 0)

        // 只有整数目标变化才发布；手指静止、纯 Y 拖动以及同一档内的微小抖动零命令。
        guard target != deliveredCandles else { return }
        deliveredCandles = target
        if target != 0 { didStep = true }
        FloatingAccessoryCoordinator.shared.updateJoystick(session: joystickSession, candles: target)
    }

    /// 正常抬手。保留原 B' 中心圆的轻点动作，但本次一旦产生过非零步进就不再触发。
    private func endTouch(translation: CGSize, treatAsTap: Bool? = nil) {
        guard isActive else { return }
        let shouldTap = treatAsTap ?? (!didStep
            && startedInInnerCircle
            && max(abs(translation.width), abs(translation.height)) <= FloatingAccessoryMetrics.tapSlop)

        let session = joystickSession
        joystickSession = 0
        FloatingAccessoryCoordinator.shared.endJoystick(session: session)
        FloatingAccessoryCoordinator.shared.endGesture(.secondary)

        // 先停止逻辑会话，再在同一个动画事务里做纯视觉复位。
        // 动画只改变底座 position 与帽 offset，不回写任何光标/会话状态。
        withAnimation(.spring(response: 0.28, dampingFraction: 0.82)) {
            isActive = false
            activeCenter = nil
            knobOffset = .zero
        }
        startedInInnerCircle = false
        didStep = false

        if shouldTap {
            playJelly()
            if TrainingSessionController.shared.isActive {
                Task { await TrainingSessionController.shared.advanceOneBar() }
            } else {
                FloatingAccessoryCoordinator.shared.nudgeWindow(by: 1)
            }
        }
        scheduleIdleFade()
    }

    /// 视图消失等异常路径：只结束会话与复位，不执行点击动作。
    private func cancelActiveSession() {
        guard isActive else { return }
        let session = joystickSession
        joystickSession = 0
        FloatingAccessoryCoordinator.shared.endJoystick(session: session)
        isActive = false
        activeCenter = nil
        knobOffset = .zero
        didStep = false
        startedInInnerCircle = false
    }

    private func distance(from p: CGPoint, to center: CGPoint) -> CGFloat {
        let dx = p.x - center.x
        let dy = p.y - center.y
        return (dx * dx + dy * dy).squareRoot()
    }

    // MARK: - 闲置淡出

    private func scheduleIdleFade() {
        idleFadeToken += 1
        let token = idleFadeToken
        DispatchQueue.main.asyncAfter(deadline: .now() + FloatingAccessoryMetrics.wheelIdleFadeDelay) {
            guard token == idleFadeToken, !isActive else { return }
            withAnimation(.easeOut(duration: 0.45)) { isDimmed = true }
        }
    }

    private func cancelIdleFade() {
        idleFadeToken += 1
        if isDimmed { withAnimation(.easeOut(duration: 0.15)) { isDimmed = false } }
    }

    private func forceIdle() {
        idleFadeToken += 1
        if !isDimmed { withAnimation(.easeOut(duration: 0.45)) { isDimmed = true } }
    }

    // MARK: - 落位

    private func reportSide(of point: CGPoint, in size: CGSize) {
        guard size.width > 0 else { return }
        FloatingAccessoryCoordinator.shared.reportSide(
            .secondary,
            FloatingAccessoryPlacement.side(of: point, in: size)
        )
    }

    /// 默认落位沿用原规则：优先自身保存位置；首次出现位于旧按钮历史落位的对侧。
    private func resolvedCenter(in size: CGSize, bounds: FloatingAccessoryPlacement.Bounds) -> CGPoint {
        let oldSide: FloatingAccessoryPlacement.Side
        if let oldCenter = FloatingAccessoryStore.savedCenter(for: .primary) {
            oldSide = FloatingAccessoryPlacement.side(of: oldCenter, in: size)
        } else {
            oldSide = .right
        }
        let desiredSide = oldSide.opposite
        if let saved = FloatingAccessoryStore.savedCenter(for: .secondary),
           FloatingAccessoryPlacement.side(of: saved, in: size) == desiredSide {
            return FloatingAccessoryPlacement.clamped(saved, in: bounds)
        }
        return FloatingAccessoryPlacement.edgeCenter(on: desiredSide, in: size, bounds: bounds)
    }

    /// 原中心轻点的果冻反馈；点击动作立即执行，不等待动画。
    private func playJelly() {
        withAnimation(.easeOut(duration: 0.08)) { jellyScale = 0.82 }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
            withAnimation(.spring(response: 0.34, dampingFraction: 0.34)) { jellyScale = 1 }
        }
    }
}
