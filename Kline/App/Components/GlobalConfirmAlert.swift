//
//  GlobalConfirmAlert.swift
//  Kline
//
//  全局确认弹窗：任意页面 / 后台调度可发起，由根视图（ContentView）统一呈现，
//  盖住底部导航栏、全屏 K 线页、训练页、布局编辑器等所有页面。
//  支持「确认 / 取消」两个选择与可选自动确认倒计时（到点未操作按「确认」执行）。
//

import SwiftUI
import Combine

// MARK: - 请求模型

/// 一次全局确认请求：弹窗文案 + 确认/取消回调 + 可选自动确认截止时间。
struct GlobalConfirmRequest: Identifiable {
    let id = UUID()
    let title: String
    let message: String
    var confirmTitle: String = "确认"
    var cancelTitle: String = "取消"
    /// 自动确认截止时间（nil = 不自动确认）；到点未操作按「确认」执行
    let deadline: Date?
    let onConfirm: () -> Void
    let onCancel: () -> Void
}

// MARK: - 全局路由器

/// 全局确认弹窗路由器（单例）：同一时间只承载一个确认请求。
/// ⚠️ ask / confirm / cancel 均须在主线程调用；回调统一派发回主线程。
final class GlobalConfirmRouter: ObservableObject {
    static let shared = GlobalConfirmRouter()

    @Published private(set) var request: GlobalConfirmRequest?

    /// 超时自动确认任务（新请求 / 关闭时取消旧任务）
    private var timeoutWork: DispatchWorkItem?

    private init() {}

    /// 发起一次全局确认请求。
    /// - Parameters:
    ///   - timeout: 自动确认秒数（nil = 不自动确认）；到点未操作按「确认」执行
    ///   - onConfirm: 用户点「确认」或超时自动确认后回调（主线程）
    ///   - onCancel: 用户点「取消」/ 点遮罩（或被新请求顶掉）后回调（主线程）
    func ask(title: String,
             message: String,
             confirmTitle: String = "确认",
             cancelTitle: String = "取消",
             timeout: TimeInterval? = nil,
             onConfirm: @escaping () -> Void,
             onCancel: @escaping () -> Void) {
        // 已有未完成请求：先按取消收尾，避免旧回调丢失
        if request != nil { finish(confirmed: false) }
        let deadline = timeout.map { Date().addingTimeInterval($0) }
        let req = GlobalConfirmRequest(title: title, message: message,
                                       confirmTitle: confirmTitle, cancelTitle: cancelTitle,
                                       deadline: deadline,
                                       onConfirm: onConfirm, onCancel: onCancel)
        request = req
        if let timeout {
            let work = DispatchWorkItem { [weak self] in
                guard let self, self.request?.id == req.id else { return }
                self.confirm()
            }
            timeoutWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + timeout, execute: work)
        }
    }

    /// 用户点「确认」：关闭弹窗并触发 onConfirm（同时取消自动确认定时）
    func confirm() { finish(confirmed: true) }

    /// 用户点「取消」/ 点遮罩：关闭弹窗并触发 onCancel（同时取消自动确认定时）
    func cancel() { finish(confirmed: false) }

    private func finish(confirmed: Bool) {
        timeoutWork?.cancel()
        timeoutWork = nil
        guard let req = request else { return }
        request = nil
        DispatchQueue.main.async {
            if confirmed { req.onConfirm() } else { req.onCancel() }
        }
    }
}

// MARK: - 全局确认弹窗视图（挂在 ContentView 根层）

/// 全局确认弹窗（居中卡片 + 半透明遮罩）：观察 GlobalConfirmRouter，无请求时不渲染、不拦截点击。
struct GlobalConfirmAlertView: View {
    @ObservedObject private var router = GlobalConfirmRouter.shared

    var body: some View {
        Group {
            if let req = router.request {
                DismissibleOverlayCard(onDismiss: { router.cancel() }) {
                    card(req)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .allowsHitTesting(router.request != nil)
    }

    private func card(_ req: GlobalConfirmRequest) -> some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 10) {
                Text(req.title)
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundColor(AppColors.textPrimary)
                Text(req.message)
                    .font(.system(size: 13))
                    .foregroundColor(AppColors.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                if let deadline = req.deadline {
                    // 倒计时展示：只刷新这一小块文本，避免整卡片每秒重绘
                    TimelineView(.periodic(from: .now, by: 0.5)) { context in
                        let remaining = max(0, Int(ceil(deadline.timeIntervalSince(context.date))))
                        Text("\(remaining) 秒后自动确认")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundColor(AppColors.statusWarning)
                            .monospacedDigit()
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 20)
            .padding(.top, 20)
            .padding(.bottom, 16)

            Divider()

            HStack(spacing: 12) {
                Button {
                    router.cancel()
                } label: {
                    Text(req.cancelTitle)
                        .font(.system(size: 15, weight: .medium))
                        .foregroundColor(AppColors.textPrimary)
                        .frame(maxWidth: .infinity)
                        .frame(height: 44)
                        .background(AppColors.cardHoverBackground)
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("globalConfirm.cancel")

                PrimaryActionButton(title: req.confirmTitle,
                                    height: 44,
                                    cornerRadius: 12,
                                    fontSize: 15,
                                    accessibilityIdentifier: "globalConfirm.confirm") {
                    router.confirm()
                }
            }
            .padding(16)
        }
        .frame(maxWidth: 320)
        .background(AppColors.cardBackground)
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        .shadow(color: Color.black.opacity(0.25), radius: 24, y: 8)
        .padding(.horizontal, 24)
    }
}
