//
//  OverlayComponents.swift
//  Kline
//
//  通用弹层外壳与选项面板、下拉触发按钮、底部面板容器、顶部圆角 Shape。
//  自选/行情/搜索页共用遮罩弹层与长按面板，主题/布局/字段筛选共用列表式选项面板。
//

import SwiftUI

// MARK: - 顶部圆角矩形（iOS 15 兼容的 UnevenRoundedRectangle 替代）

/// 底部面板贴紧物理屏幕底边时使用：只圆顶部两角，底部两角为直角，
/// 避免贴底后底部圆角缝隙露出深色遮罩。
struct TopRoundedCornerRect: Shape {
    var radius: CGFloat

    func path(in rect: CGRect) -> Path {
        var p = Path()
        let r = min(radius, min(rect.width, rect.height) / 2)
        p.move(to: CGPoint(x: rect.minX, y: rect.minY + r))
        p.addArc(center: CGPoint(x: rect.minX + r, y: rect.minY + r),
                 radius: r, startAngle: .degrees(180), endAngle: .degrees(270), clockwise: false)
        p.addLine(to: CGPoint(x: rect.maxX - r, y: rect.minY))
        p.addArc(center: CGPoint(x: rect.maxX - r, y: rect.minY + r),
                 radius: r, startAngle: .degrees(270), endAngle: .degrees(0), clockwise: false)
        p.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
        p.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
        p.closeSubpath()
        return p
    }
}

// MARK: - 遮罩弹层容器

/// 面板 / 弹窗的容器层包装：25% 黑遮罩（可点关闭）+ 居中卡片 + 统一转场与层级。
/// 自选页、行情页、搜索页共用。
struct DismissibleOverlayCard<Content: View>: View {
    let onDismiss: () -> Void
    private let content: Content

    init(onDismiss: @escaping () -> Void, @ViewBuilder content: () -> Content) {
        self.onDismiss = onDismiss
        self.content = content()
    }

    var body: some View {
        ZStack {
            Color.black.opacity(0.25)
                .ignoresSafeArea()
                .onTapGesture { onDismiss() }
            content
        }
        .transition(.opacity)
        .zIndex(1000)
        .ignoresSafeArea(.keyboard)
    }
}

// MARK: - 底部面板容器

/// 通用底部面板：35% 黑遮罩（点击关闭）+ 贴底面板 + 顶部圆角。
struct BottomSheetContainer<Content: View>: View {
    private let width: CGFloat
    private let height: CGFloat
    private let heightFraction: CGFloat
    private let maxHeight: CGFloat
    private let cornerRadius: CGFloat
    private let onClose: () -> Void
    private let content: Content

    init(geometry: GeometryProxy,
         heightFraction: CGFloat,
         maxHeight: CGFloat = 660,
         cornerRadius: CGFloat = 16,
         onClose: @escaping () -> Void,
         @ViewBuilder content: () -> Content) {
        self.width = geometry.size.width
        self.height = geometry.size.height
        self.heightFraction = heightFraction
        self.maxHeight = maxHeight
        self.cornerRadius = cornerRadius
        self.onClose = onClose
        self.content = content()
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            Color.black.opacity(0.35).ignoresSafeArea().frame(maxHeight: .infinity)
                .contentShape(Rectangle())
                .onTapGesture { withAnimation { onClose() } }
            VStack(spacing: 0) {
                content.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            }
            .frame(width: width, height: min(height * heightFraction, maxHeight))
            .background(AppColors.pageBackground)
            // 只圆顶部两角：底边贴紧物理屏幕底边后，底部若保留圆角，两角会露出深色遮罩
            .clipShape(TopRoundedCornerRect(radius: cornerRadius))
            // ⚠️ 固定高度面板直接加 .ignoresSafeArea 无效：必须用贪婪 frame(alignment:.bottom)
            // 把面板钉在容器底边
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
            .ignoresSafeArea(edges: .bottom)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - 选项列表浮层面板

/// 列表式选项面板（210pt 固定宽、行内 padding h12/v10 + Divider、底部「完成」、圆角 12）。
/// 支持单选 / 多选 / 可选「全部（不筛选）」行。
struct OptionListPanel<Item: Identifiable>: View {
    let items: [Item]
    let titleFor: (Item) -> String
    let isSelected: (Item) -> Bool
    let onToggle: (Item) -> Void
    let onClose: () -> Void
    var includesAllOption: Bool = false
    var allTitle: String = "全部（不筛选）"
    var isAllSelected: Bool = false
    var onSelectAll: (() -> Void)? = nil
    var width: CGFloat = 210
    var maxListHeight: CGFloat = 320

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(spacing: 0) {
                    if includesAllOption {
                        optionRow(title: allTitle, selected: isAllSelected) {
                            onSelectAll?()
                        }
                        Divider()
                    }
                    ForEach(items) { item in
                        optionRow(title: titleFor(item), selected: isSelected(item)) {
                            onToggle(item)
                        }
                        Divider()
                    }
                }
            }
            .frame(maxHeight: maxListHeight)

            DoneActionButton {
                withAnimation(.easeOut(duration: 0.15)) { onClose() }
            }
        }
        .frame(width: width)
        .background(AppColors.cardBackground)
        .cornerRadius(12)
        .shadow(color: .black.opacity(0.2), radius: 12, y: 4)
    }

    private func optionRow(title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                Text(title)
                    .foregroundColor(AppColors.textPrimary)
                Spacer()
                if selected {
                    Image(systemName: "checkmark")
                        .foregroundColor(AppColors.accent)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

// MARK: - 下拉触发按钮

/// 设置行右侧的轻量下拉触发按钮（图标 + 当前值，强调色，高 28）。
struct OptionsTriggerButton: View {
    let icon: String
    let title: String
    @Binding var isOpen: Bool
    var accessibilityIdentifier: String? = nil

    var body: some View {
        Button {
            withAnimation(.easeOut(duration: 0.15)) { isOpen.toggle() }
        } label: {
            HStack(spacing: 3) {
                Image(systemName: icon)
                    .font(.system(size: 12))
                Text(title)
                    .font(.system(size: 12))
                    .lineLimit(1)
            }
            .foregroundColor(AppColors.accent)
        }
        .buttonStyle(.plain)
        .frame(height: 28)
        .accessibilityIdentifier(accessibilityIdentifier ?? "")
    }
}
