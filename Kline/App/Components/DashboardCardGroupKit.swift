//
//  DashboardCardGroupKit.swift
//  Kline
//
//  通用功能卡片组：容器 + 横向分页器 + 快捷入口宫格 + 卡片网格 + 自定义条目列表。
//  容器只负责布局与尺寸，内容模型与卡片视图均由调用方传入，不依赖具体业务数据。
//

import SwiftUI

// MARK: - 自定义条目

/// 自定义条目：标题必填，副标题 / 角标可选
struct DashboardCustomItem: Identifiable, Equatable {
    let id: Int
    let title: String
    let subtitle: String?
    let badge: String?
}

// MARK: - 分组配色（日 / 夜两套）

private struct DashboardGroupPalette {
    let isDark: Bool
    let groupFill: Color
    let border: Color
    let primaryText: Color
    let secondaryText: Color
    let divider: Color
    let badgeFill: Color

    static func resolve(_ scheme: ColorScheme) -> DashboardGroupPalette {
        if scheme == .dark {
            return DashboardGroupPalette(
                isDark: true,
                groupFill: AppColors.cardBackground,
                border: AppColors.separator,
                primaryText: AppColors.textPrimary,
                secondaryText: AppColors.textSecondary,
                divider: AppColors.separator,
                badgeFill: AppColors.positive
            )
        }
        return DashboardGroupPalette(
            isDark: false,
            groupFill: AppColors.cardBackground,
            border: AppColors.separator,
            primaryText: AppColors.textPrimary,
            secondaryText: AppColors.textSecondary,
            divider: AppColors.separator,
            badgeFill: AppColors.positive
        )
    }
}

// MARK: - 尺寸规范（容器统一 / 子组件按类型独立）

private enum DashboardMetrics {
    static let cardRadius: CGFloat = 20
    static let cardPadding: CGFloat = 15
    static let headerSpacing: CGFloat = 12

    static let hSpacing: CGFloat = 10
    static let vSpacing: CGFloat = 16

    static let shortcutMinWidth: CGFloat = 72
    static let shortcutHeight: CGFloat = 68
    static let shortcutIconTile: CGFloat = 44
    static let shortcutIconSize: CGFloat = 28

    static let cardMinWidth: CGFloat = 150
    static let cardRowHeight: CGFloat = 156
    static let cardVSpacing: CGFloat = 12

    static let customMinWidth: CGFloat = 130
    static let customRowHeight: CGFloat = 56
    static let customVSpacing: CGFloat = 10

    static func fitColumns(minItemWidth: CGFloat, availableWidth: CGFloat) -> Int {
        guard availableWidth > 0, minItemWidth > 0 else { return 0 }
        let count = Int((availableWidth + hSpacing) / (minItemWidth + hSpacing))
        return max(1, count)
    }

    static func effectiveColumns(configured: Int,
                                 minItemWidth: CGFloat,
                                 availableWidth: CGFloat) -> Int {
        let fit = fitColumns(minItemWidth: minItemWidth, availableWidth: availableWidth)
        if configured <= 0 { return fit > 0 ? fit : 1 }
        guard fit > 0 else { return max(configured, 1) }
        return max(1, min(configured, fit))
    }
}

// MARK: - 内容区实测宽度（由容器注入给子网格）

private struct DashboardContentWidthKey: EnvironmentKey {
    static let defaultValue: CGFloat = 0
}

extension EnvironmentValues {
    fileprivate var dashboardContentWidth: CGFloat {
        get { self[DashboardContentWidthKey.self] }
        set { self[DashboardContentWidthKey.self] = newValue }
    }
}

private struct DashboardWidthPreferenceKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

// MARK: - 统一容器

struct DashboardCardGroup<Content: View>: View {
    var title: String?
    var subtitle: String?
    @ViewBuilder let content: Content

    @Environment(\.colorScheme) private var colorScheme
    @State private var measuredWidth: CGFloat = 0

    private var palette: DashboardGroupPalette { .resolve(colorScheme) }

    var body: some View {
        VStack(alignment: .leading, spacing: DashboardMetrics.headerSpacing) {
            if hasHeader {
                VStack(alignment: .leading, spacing: 3) {
                    if let title, !title.isEmpty {
                        Text(title)
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundColor(palette.primaryText)
                            .lineLimit(1)
                    }
                    if let subtitle, !subtitle.isEmpty {
                        Text(subtitle)
                            .font(.system(size: 11))
                            .foregroundColor(palette.secondaryText)
                            .lineLimit(1)
                    }
                }
            }
            content
        }
        .padding(DashboardMetrics.cardPadding)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: DashboardMetrics.cardRadius, style: .continuous)
                .fill(palette.groupFill)
                .overlay(
                    RoundedRectangle(cornerRadius: DashboardMetrics.cardRadius, style: .continuous)
                        .stroke(palette.border, lineWidth: 0.5)
                )
        )
        .background(
            GeometryReader { geo in
                Color.clear.preference(
                    key: DashboardWidthPreferenceKey.self,
                    value: max(geo.size.width - DashboardMetrics.cardPadding * 2, 0)
                )
            }
        )
        .onPreferenceChange(DashboardWidthPreferenceKey.self) { measuredWidth = $0 }
        .environment(\.dashboardContentWidth, measuredWidth)
    }

    private var hasHeader: Bool {
        (title?.isEmpty == false) || (subtitle?.isEmpty == false)
    }
}

// MARK: - 横向分页器（TabView page 样式 + 自绘页点）

private struct DashboardPager<Content: View>: View {
    let pageCount: Int
    let pageHeight: CGFloat
    @ViewBuilder let content: (Int) -> Content

    @State private var selection = 0

    var body: some View {
        VStack(spacing: 8) {
            TabView(selection: $selection) {
                ForEach(0..<max(pageCount, 1), id: \.self) { index in
                    content(index)
                        .tag(index)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .never))
            .frame(height: pageHeight)

            if pageCount > 1 {
                HStack(spacing: 5) {
                    ForEach(0..<pageCount, id: \.self) { index in
                        Circle()
                            .fill(index == selection ? AppColors.accent
                                                     : AppColors.accent.opacity(0.25))
                            .frame(width: 5, height: 5)
                    }
                }
                .frame(maxWidth: .infinity)
            }
        }
    }
}

// MARK: - 快捷功能入口宫格

struct DashboardShortcutGrid: View {
    let entries: [QuickEntryItem]
    let hotEntries: Set<String>
    let badgeText: String
    let configuredColumns: Int
    let rowsPerPage: Int
    let paging: Bool
    var emptyText: String = "未选择快捷入口"
    let onTap: (QuickEntryItem) -> Void

    @Environment(\.dashboardContentWidth) private var contentWidth

    private var columns: Int {
        DashboardMetrics.effectiveColumns(configured: configuredColumns,
                                          minItemWidth: DashboardMetrics.shortcutMinWidth,
                                          availableWidth: contentWidth)
    }

    var body: some View {
        if entries.isEmpty {
            DashboardEmptyHint(text: emptyText)
        } else if paging {
            let rows = max(rowsPerPage, 1)
            let perPage = columns * rows
            let pages = Array(chunked(entries, size: perPage).prefix(DashboardPaging.maxPages))
            DashboardPager(pageCount: pages.count,
                           pageHeight: CGFloat(rows) * DashboardMetrics.shortcutHeight
                                      + CGFloat(rows - 1) * DashboardMetrics.vSpacing) { index in
                grid(pages[index])
            }
        } else {
            grid(entries)
        }
    }

    private func grid(_ items: [QuickEntryItem]) -> some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(),
                                                     spacing: DashboardMetrics.hSpacing),
                                 count: columns),
                  spacing: DashboardMetrics.vSpacing) {
            ForEach(items) { item in
                DashboardShortcutCell(item: item,
                                      badge: hotEntries.contains(item.id) ? badgeText : nil,
                                      action: { onTap(item) })
            }
        }
    }
}

private struct DashboardShortcutCell: View {
    let item: QuickEntryItem
    let badge: String?
    let action: () -> Void

    @Environment(\.colorScheme) private var colorScheme

    private var palette: DashboardGroupPalette { .resolve(colorScheme) }

    var body: some View {
        Button(action: action) {
            VStack(spacing: 7) {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(item.tint.opacity(palette.isDark ? 0.18 : 0.12))
                    .frame(width: DashboardMetrics.shortcutIconTile,
                           height: DashboardMetrics.shortcutIconTile)
                    .overlay(
                        Image(systemName: item.icon)
                            .font(.system(size: DashboardMetrics.shortcutIconSize,
                                          weight: .medium))
                            .foregroundColor(item.tint)
                    )
                    .overlay(alignment: .topTrailing) {
                        if let badge, !badge.isEmpty {
                            Text(badge)
                                .font(.system(size: 8, weight: .bold))
                                .foregroundColor(.white)
                                .lineLimit(1)
                                .fixedSize()
                                .padding(.horizontal, 4)
                                .padding(.vertical, 2)
                                .background(palette.badgeFill)
                                .clipShape(Capsule())
                                .offset(x: 8, y: -5)
                        }
                    }

                Text(item.title)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundColor(palette.primaryText)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
            }
            .frame(maxWidth: .infinity)
            .frame(height: DashboardMetrics.shortcutHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("dashboard.entry.\(item.id)")
        .accessibilityLabel(accessibilityText)
    }

    private var accessibilityText: String {
        var text = "\(item.title)，\(item.subtitle)"
        if let badge, !badge.isEmpty { text += "，\(badge)" }
        return text
    }
}

// MARK: - 通用卡片网格

/// 自适应列数 / 横向分页的卡片网格；条目模型与卡片内容由调用方注入。
struct DashboardCardGrid<Item: Identifiable, Card: View>: View {
    let items: [Item]
    let emptyText: String
    let configuredColumns: Int
    let rowsPerPage: Int
    let paging: Bool
    let minItemWidth: CGFloat
    let rowHeight: CGFloat
    let itemSpacing: CGFloat
    private let cardContent: (Item) -> Card

    init(items: [Item],
         emptyText: String,
         configuredColumns: Int,
         rowsPerPage: Int,
         paging: Bool,
         minItemWidth: CGFloat = 150,
         rowHeight: CGFloat = 156,
         itemSpacing: CGFloat = 12,
         @ViewBuilder cardContent: @escaping (Item) -> Card) {
        self.items = items
        self.emptyText = emptyText
        self.configuredColumns = configuredColumns
        self.rowsPerPage = rowsPerPage
        self.paging = paging
        self.minItemWidth = minItemWidth
        self.rowHeight = rowHeight
        self.itemSpacing = itemSpacing
        self.cardContent = cardContent
    }

    @Environment(\.dashboardContentWidth) private var contentWidth

    private var columns: Int {
        DashboardMetrics.effectiveColumns(configured: configuredColumns,
                                          minItemWidth: minItemWidth,
                                          availableWidth: contentWidth)
    }

    var body: some View {
        if items.isEmpty {
            DashboardEmptyHint(text: emptyText)
        } else if paging {
            let rowsPer = max(rowsPerPage, 1)
            let perPage = columns * rowsPer
            let pages = Array(chunked(items, size: perPage).prefix(DashboardPaging.maxPages))
            let pageHeight = CGFloat(rowsPer) * rowHeight
                              + CGFloat(rowsPer - 1) * itemSpacing
            DashboardPager(pageCount: pages.count, pageHeight: pageHeight) { index in
                grid(pages[index])
                    .frame(height: pageHeight, alignment: .top)
            }
        } else {
            grid(items)
        }
    }

    private func grid(_ gridItems: [Item]) -> some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(),
                                                     spacing: DashboardMetrics.hSpacing),
                                 count: columns),
                  spacing: itemSpacing) {
            ForEach(gridItems) { item in
                cardContent(item)
            }
        }
    }
}

// MARK: - 自定义条目列表

struct DashboardCustomList: View {
    let items: [DashboardCustomItem]
    let configuredColumns: Int
    let rowsPerPage: Int
    let paging: Bool
    var emptyText: String = "未配置条目：在检查器里填写「自定义条目」（每行：标题|副标题|角标）"

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dashboardContentWidth) private var contentWidth

    private var palette: DashboardGroupPalette { .resolve(colorScheme) }

    private var columns: Int {
        DashboardMetrics.effectiveColumns(configured: configuredColumns,
                                          minItemWidth: DashboardMetrics.customMinWidth,
                                          availableWidth: contentWidth)
    }

    var body: some View {
        if items.isEmpty {
            DashboardEmptyHint(text: emptyText)
        } else if paging {
            let rows = max(rowsPerPage, 1)
            let perPage = columns * rows
            let pages = Array(chunked(items, size: perPage).prefix(DashboardPaging.maxPages))
            DashboardPager(pageCount: pages.count,
                           pageHeight: CGFloat(rows) * DashboardMetrics.customRowHeight
                                      + CGFloat(rows - 1) * DashboardMetrics.customVSpacing) { index in
                grid(pages[index])
            }
        } else {
            grid(items)
        }
    }

    private func grid(_ items: [DashboardCustomItem]) -> some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(),
                                                     spacing: DashboardMetrics.hSpacing),
                                 count: columns),
                  spacing: DashboardMetrics.customVSpacing) {
            ForEach(items) { item in
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(item.title)
                            .font(.system(size: 13, weight: .medium))
                            .foregroundColor(palette.primaryText)
                            .lineLimit(1)
                        Spacer(minLength: 4)
                        if let badge = item.badge, !badge.isEmpty {
                            Text(badge)
                                .font(.system(size: 9, weight: .bold))
                                .foregroundColor(.white)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 2)
                                .background(palette.badgeFill)
                                .clipShape(Capsule())
                        }
                    }
                    if let subtitle = item.subtitle, !subtitle.isEmpty {
                        Text(subtitle)
                            .font(.system(size: 11))
                            .foregroundColor(palette.secondaryText)
                            .lineLimit(1)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .frame(height: DashboardMetrics.customRowHeight, alignment: .leading)
                .contentShape(Rectangle())
            }
        }
    }
}

// MARK: - 空态提示

private struct DashboardEmptyHint: View {
    let text: String

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "rectangle.dashed")
                .font(.system(size: 13))
            Text(text)
                .font(.system(size: 12))
                .lineLimit(2)
        }
        .foregroundColor(AppColors.textSecondary)
        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
    }
}

// MARK: - 分页 / 网格口径（与内容类型无关）

private enum DashboardPaging {
    static let maxPages = 10
    static let maxColumns = 100
    static let maxRowsPerPage = 5
}

// MARK: - 分组切页工具

private func chunked<T>(_ items: [T], size: Int) -> [[T]] {
    guard size > 0, !items.isEmpty else { return [] }
    return stride(from: 0, to: items.count, by: size).map {
        Array(items[$0..<min($0 + size, items.count)])
    }
}
