//
//  SymbolSearchComponents.swift
//  Kline
//
//  标的搜索/选择行与列表组件：SymbolSearchRow 支持堆叠、行内、标题+代码+尾部三种布局，
//  SymbolSearchList 统一 ScrollView/LazyVStack/Button/分隔线与搜索提示行。
//

import SwiftUI

// MARK: - 标的搜索行

struct SymbolSearchRow: View {
    enum Layout {
        /// 名称在上、代码在下，右侧为自定义尾部件
        case stacked
        /// 名称在左、代码在右（无尾部件）
        case inline
        /// 名称 + 代码在左、右侧为自定义尾部件
        case titleAndCode
    }

    let name: String
    let code: String
    var layout: Layout = .stacked
    var nameFontSize: CGFloat = 15
    var nameWeight: Font.Weight = .medium
    var nameColor: Color = AppColors.textPrimary
    var codeFontSize: CGFloat = 11
    var codeColor: Color = AppColors.textSecondary
    var nameCodeSpacing: CGFloat = 2
    var horizontalPadding: CGFloat = 16
    var verticalPadding: CGFloat = 0
    var minHeight: CGFloat? = 44
    var nameLineLimit: Int? = nil
    var codeLineLimit: Int? = nil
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
                VStack(alignment: .leading, spacing: nameCodeSpacing) {
                    nameText
                    codeText
                }
                Spacer(minLength: 8)
                if let trailing = trailing {
                    trailing
                }
            }
        case .inline:
            HStack(spacing: 8) {
                nameText
                Spacer(minLength: 8)
                codeText
            }
        case .titleAndCode:
            HStack(spacing: 8) {
                nameText
                codeText
                Spacer(minLength: 8)
                if let trailing = trailing {
                    trailing
                }
            }
        }
    }

    private var nameText: some View {
        Text(name)
            .font(.system(size: nameFontSize, weight: nameWeight))
            .foregroundColor(nameColor)
            .lineLimit(nameLineLimit)
    }

    private var codeText: some View {
        Text(code)
            .font(.system(size: codeFontSize))
            .foregroundColor(codeColor)
            .lineLimit(codeLineLimit)
    }
}

// MARK: - 标的搜索列表

struct SymbolSearchList<Row: View>: View {
    let items: [MetaItem]
    var headerText: String? = nil
    var lazyAlignment: HorizontalAlignment = .center
    var showsDivider: Bool = false
    var dividerLeadingInset: CGFloat = 0
    var rowAccessibilityPrefix: String? = nil
    var bottomPadding: CGFloat = 0
    private let onSelect: (MetaItem) -> Void
    private let row: (MetaItem) -> Row

    init(items: [MetaItem],
         headerText: String? = nil,
         lazyAlignment: HorizontalAlignment = .center,
         showsDivider: Bool = false,
         dividerLeadingInset: CGFloat = 0,
         rowAccessibilityPrefix: String? = nil,
         bottomPadding: CGFloat = 0,
         onSelect: @escaping (MetaItem) -> Void,
         @ViewBuilder row: @escaping (MetaItem) -> Row) {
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
    private func rowButton(_ item: MetaItem) -> some View {
        if let prefix = rowAccessibilityPrefix {
            Button {
                onSelect(item)
            } label: {
                row(item)
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("\(prefix)\(item.id)")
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
