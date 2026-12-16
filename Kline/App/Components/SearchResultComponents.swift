//
//  SearchResultComponents.swift
//  Kline
//
//  通用搜索结果行与结果列表：行支持堆叠、行内、标题+副标题+尾部三种布局；
//  列表统一 ScrollView / LazyVStack / Button / 分隔线 / 提示行，条目模型由调用方泛型注入。
//

import SwiftUI

// MARK: - 搜索结果行

struct SearchResultRow: View {
    enum Layout {
        /// 标题在上、副标题在下，右侧为自定义尾部件
        case stacked
        /// 标题在左、副标题在右（无尾部件）
        case inline
        /// 标题 + 副标题在左、右侧为自定义尾部件
        case titleWithSubtitle
    }

    let title: String
    let subtitle: String
    var layout: Layout = .stacked
    var titleFontSize: CGFloat = 15
    var titleWeight: Font.Weight = .medium
    var titleColor: Color = AppColors.textPrimary
    var subtitleFontSize: CGFloat = 11
    var subtitleColor: Color = AppColors.textSecondary
    var titleSubtitleSpacing: CGFloat = 2
    var horizontalPadding: CGFloat = 16
    var verticalPadding: CGFloat = 0
    var minHeight: CGFloat? = 44
    var titleLineLimit: Int? = nil
    var subtitleLineLimit: Int? = nil
    var trailing: AnyView? = nil

    var body: some View {
        content
            .padding(.horizontal, horizontalPadding)
            .padding(.vertical, verticalPadding)
            .frame(minHeight: minHeight)
            .contentShape(Rectangle())
    }

    @ViewBuilder
    private var content: some View {
        switch layout {
        case .stacked:
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: titleSubtitleSpacing) {
                    titleText
                    subtitleText
                }
                Spacer(minLength: 8)
                if let trailing = trailing {
                    trailing
                }
            }
        case .inline:
            HStack(spacing: 8) {
                titleText
                Spacer(minLength: 8)
                subtitleText
            }
        case .titleWithSubtitle:
            HStack(spacing: 8) {
                titleText
                subtitleText
                Spacer(minLength: 8)
                if let trailing = trailing {
                    trailing
                }
            }
        }
    }

    private var titleText: some View {
        Text(title)
            .font(.system(size: titleFontSize, weight: titleWeight))
            .foregroundColor(titleColor)
            .lineLimit(titleLineLimit)
    }

    private var subtitleText: some View {
        Text(subtitle)
            .font(.system(size: subtitleFontSize))
            .foregroundColor(subtitleColor)
            .lineLimit(subtitleLineLimit)
    }
}

// MARK: - 搜索结果列表

struct SearchResultList<Item: Identifiable, Row: View>: View {
    let items: [Item]
    var headerText: String? = nil
    var lazyAlignment: HorizontalAlignment = .center
    var showsDivider: Bool = false
    var dividerLeadingInset: CGFloat = 0
    var rowAccessibilityPrefix: String? = nil
    var bottomPadding: CGFloat = 0
    private let onSelect: (Item) -> Void
    private let row: (Item) -> Row

    init(items: [Item],
         headerText: String? = nil,
         lazyAlignment: HorizontalAlignment = .center,
         showsDivider: Bool = false,
         dividerLeadingInset: CGFloat = 0,
         rowAccessibilityPrefix: String? = nil,
         bottomPadding: CGFloat = 0,
         onSelect: @escaping (Item) -> Void,
         @ViewBuilder row: @escaping (Item) -> Row) {
        self.items = items
        self.headerText = headerText
        self.lazyAlignment = lazyAlignment
        self.showsDivider = showsDivider
        self.dividerLeadingInset = dividerLeadingInset
        self.rowAccessibilityPrefix = rowAccessibilityPrefix
        self.bottomPadding = bottomPadding
        self.onSelect = onSelect
        self.row = row
    }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: lazyAlignment, spacing: 0) {
                if let headerText = headerText {
                    Text(headerText)
                        .font(.system(size: 11))
                        .foregroundColor(AppColors.textTertiary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 8)
                }
                ForEach(items) { item in
                    rowButton(item)
                    if showsDivider {
                        Divider().padding(.leading, dividerLeadingInset)
                    }
                }
            }
            .padding(.bottom, bottomPadding)
        }
    }

    @ViewBuilder
    private func rowButton(_ item: Item) -> some View {
        if let prefix = rowAccessibilityPrefix {
            Button {
                onSelect(item)
            } label: {
                row(item)
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("\(prefix)\(String(describing: item.id))")
        } else {
            Button {
                onSelect(item)
            } label: {
                row(item)
            }
            .buttonStyle(.plain)
        }
    }
}
