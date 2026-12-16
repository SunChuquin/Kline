//
//  Cards.swift
//  Kline
//
//  通用卡片外壳：CardSurface（背景 / 圆角 / 轻阴影）、SectionCard（带小标题的内容卡片）、
//  InfoCard（设置/信息卡片）与 NavigationCardRow（图标 + 双行文字 + 右侧箭头/进度）。
//  统一首页、配置渲染器、通用布局控件、个人中心、局域网同步等页面卡片外观。
//

import SwiftUI

// MARK: - 卡片表面

struct CardSurfaceModifier: ViewModifier {
    var background: Color = AppColors.cardBackground
    var cornerRadius: CGFloat = 12
    var shadow: Bool = false

    func body(content: Content) -> some View {
        content
            .background(background)
            .cornerRadius(cornerRadius)
            .shadow(color: shadow ? Color.black.opacity(0.05) : Color.clear,
                    radius: shadow ? 4 : 0,
                    x: 0,
                    y: shadow ? 2 : 0)
    }
}

extension View {
    /// 统一卡片表面：背景 + 圆角 + 可选轻阴影（默认无阴影）。
    func cardSurface(background: Color = AppColors.cardBackground,
                     cornerRadius: CGFloat = 12,
                     shadow: Bool = false) -> some View {
        modifier(CardSurfaceModifier(background: background,
                                     cornerRadius: cornerRadius,
                                     shadow: shadow))
    }
}

// MARK: - 带标题内容卡片

struct SectionCard<Content: View>: View {
    var title: String? = nil
    var compact: Bool = false
    var titleFontSize: CGFloat = 13
    var titleColor: Color = AppColors.textSecondary
    var background: Color = AppColors.cardBackground
    private let content: Content

    init(title: String? = nil,
         compact: Bool = false,
         titleFontSize: CGFloat = 13,
         titleColor: Color = AppColors.textSecondary,
         background: Color = AppColors.cardBackground,
         @ViewBuilder content: () -> Content) {
        self.title = title
        self.compact = compact
        self.titleFontSize = titleFontSize
        self.titleColor = titleColor
        self.background = background
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: compact ? 8 : 10) {
            if let title = title {
                Text(title)
                    .font(.system(size: titleFontSize))
                    .foregroundColor(titleColor)
            }
            content
        }
        .padding(compact ? 10 : 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .cardSurface(background: background)
    }
}

// MARK: - 信息卡片

struct InfoCard<Content: View>: View {
    var padding: CGFloat = 16
    var background: Color = AppColors.cardBackground
    private let content: Content

    init(padding: CGFloat = 16,
         background: Color = AppColors.cardBackground,
         @ViewBuilder content: () -> Content) {
        self.padding = padding
        self.background = background
        self.content = content()
    }

    var body: some View {
        content
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .cardSurface(background: background)
    }
}

// MARK: - 可点导航卡片行

struct NavigationCardRow: View {
    let icon: String?
    let title: String
    var subtitle: String? = nil
    var isBusy: Bool = false
    var showsChevron: Bool = true
    var accessibilityIdentifier: String? = nil
    let action: () -> Void

    var body: some View {
        if let accessibilityIdentifier = accessibilityIdentifier {
            button.accessibilityIdentifier(accessibilityIdentifier)
        } else {
            button
        }
    }

    private var button: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                if let icon = icon {
                    Image(systemName: icon)
                        .font(.system(size: 16))
                        .foregroundColor(AppColors.accent)
                }
                VStack(alignment: .leading, spacing: 3) {
                    Text(title)
                        .font(.system(size: 16))
                        .foregroundColor(AppColors.textPrimary)
                        .lineLimit(1)
                    if let subtitle = subtitle {
                        Text(subtitle)
                            .font(.system(size: 12))
                            .foregroundColor(AppColors.textSecondary)
                    }
                }
                Spacer(minLength: 12)
                if isBusy {
                    ProgressView()
                } else if showsChevron {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundColor(AppColors.textTertiary)
                }
            }
            .padding(.horizontal, 16)
            .frame(minHeight: 56)
            .cardSurface()
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(isBusy)
    }
}
