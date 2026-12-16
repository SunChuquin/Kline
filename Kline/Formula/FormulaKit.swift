//
//  FormulaKit.swift
//  Kline
//
//  公式 / 策略 / 回测页面共享部件：
//  · FormulaProgressTrack / FormulaInlineActionButton：进度条与行内动作按钮
//  · FormulaColorSwatchButton / FormulaSymbolChip：公式编辑器选项与符号快捷输入
//  · FormulaRowActionButton 与公式中心各类行（系统指标 / 自定义指标 / 选股 / 策略）
//  · FormulaValidationView：策略校验结果展示
//  · RuleRow + StrategyRuleRow：策略规则行（类型下拉 + 动态参数 + 删除）
//

import SwiftUI
import UIKit

// MARK: - 进度条

struct FormulaProgressTrack: View {
    let ratio: Double?

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(AppColors.textSecondary.opacity(0.2))
                if let ratio = ratio {
                    Capsule()
                        .fill(AppColors.accent)
                        .frame(width: geo.size.width * CGFloat(min(max(ratio, 0), 1)))
                }
            }
        }
        .frame(height: 3)
    }
}

// MARK: - 行内小动作按钮

struct FormulaInlineActionButton: View {
    let title: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundColor(AppColors.accent)
                .padding(.horizontal, 12)
                .frame(height: 32)
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(AppColors.accent, lineWidth: 1))
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

// MARK: - 公式编辑器颜色 / 符号控件

struct FormulaColorSwatchButton: View {
    let name: String
    let hex: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            RoundedRectangle(cornerRadius: 5)
                .fill(Color(hex: hex)!)
                .frame(height: 24)
                .frame(maxWidth: .infinity)
                .overlay(
                    RoundedRectangle(cornerRadius: 5)
                        .stroke(AppColors.textPrimary.opacity(0.15), lineWidth: 1)
                )
        }
    }
}

struct FormulaSymbolChip: View {
    let symbol: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(symbol)
                .font(.system(size: 12, design: .monospaced))
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .foregroundColor(AppColors.textPrimary)
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
                .background(Color(uiColor: .systemGray6))
                .cornerRadius(6)
        }
    }
}

// MARK: - 公式中心行按钮与行组件

struct FormulaRowActionButton: View {
    let title: String
    var color: Color = AppColors.accent
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 13))
                .foregroundColor(color)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

struct FormulaSystemRow: View {
    let name: String
    let detail: String
    let onTap: () -> Void

    var body: some View {
        Button(action: onTap) {
            HStack(spacing: 10) {
                Text(name)
                    .font(.system(size: 15, weight: .medium))
                    .foregroundColor(AppColors.textPrimary)
                Spacer(minLength: 8)
                Text(detail)
                    .font(.system(size: 11))
                    .foregroundColor(AppColors.textTertiary)
            }
            .padding(.horizontal, 12)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

struct FormulaCustomIndicatorRow: View {
    let name: String
    let color: Color
    let detail: String
    let onTap: () -> Void

    var body: some View {
        Button(action: onTap) {
            HStack(spacing: 8) {
                RoundedRectangle(cornerRadius: 2)
                    .fill(color)
                    .frame(width: 14, height: 5)
                Text(name)
                    .font(.system(size: 15, weight: .medium))
                    .foregroundColor(AppColors.textPrimary)
                Spacer(minLength: 8)
                Text(detail)
                    .font(.system(size: 11))
                    .foregroundColor(AppColors.textTertiary)
            }
            .padding(.horizontal, 12)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

struct FormulaPickerRow: View {
    let name: String
    let summary: String
    let referenceCount: Int
    let onEdit: () -> Void
    let onDelete: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text(name)
                    .font(.system(size: 15, weight: .medium))
                    .foregroundColor(AppColors.textPrimary)
                Text(summary)
                    .font(.system(size: 11))
                    .foregroundColor(AppColors.textTertiary)
                    .lineLimit(1)
                Text("被 \(referenceCount) 个自选分组引用")
                    .font(.system(size: 11))
                    .foregroundColor(AppColors.accent)
            }
            Spacer(minLength: 8)
            FormulaRowActionButton(title: "编辑", action: onEdit)
            FormulaRowActionButton(title: "删除", color: AppColors.statusError, action: onDelete)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 4)
    }
}

struct FormulaStrategyRow: View {
    let name: String
    let summary: String
    let ruleCount: Int
    let onDetail: () -> Void
    let onEdit: () -> Void
    let onDelete: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text(name)
                    .font(.system(size: 15, weight: .medium))
                    .foregroundColor(AppColors.textPrimary)
                Text(summary)
                    .font(.system(size: 11))
                    .foregroundColor(AppColors.textTertiary)
                    .lineLimit(1)
                Text("\(ruleCount) 条规则")
                    .font(.system(size: 11))
                    .foregroundColor(AppColors.accent)
            }
            Spacer(minLength: 8)
            FormulaRowActionButton(title: "详情", action: onDetail)
            FormulaRowActionButton(title: "编辑", action: onEdit)
            FormulaRowActionButton(title: "删除", color: AppColors.statusError, action: onDelete)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 4)
    }
}

// MARK: - 策略校验展示

struct FormulaValidationView: View {
    let errors: [String]?
    let saveError: String?

    @ViewBuilder
    var body: some View {
        if let errors = errors {
            if !errors.isEmpty || saveError != nil {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(Array(errors.enumerated()), id: \.offset) { _, e in
                        Text("✗ \(e)")
                            .font(.system(size: 12))
                            .foregroundColor(AppColors.statusError)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if let saveError = saveError {
                        Text("✗ \(saveError)")
                            .font(.system(size: 12))
                            .foregroundColor(AppColors.statusError)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        } else {
            // 引擎校验结果未就绪（`.engine` 冷缓存）：显示占位，**绝不**显示「已通过」
            Text("\(StrategyProjection.placeholderText) 校验中")
                .font(.system(size: 12))
                .foregroundColor(AppColors.textTertiary)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

// MARK: - 策略规则行模型与视图

/// 一条规则行的可辨识模型：编辑器内部以结构化方式持有参数，写库时才序列化成 RULES 文本
struct RuleRow: Identifiable {
    var id = UUID()
    var kind: StrategyRuleKind
    var params: [String: String]
}

/// 一条策略规则行：左侧类型下拉 + 条件单中文名，右侧按 specs 动态渲染的参数，末尾删除。
struct StrategyRuleRow: View {
    @Binding var row: RuleRow
    let specs: [StrategyParamSpec]
    let conditionOrderTitle: String
    let directiveOverrideSummary: String?
    let onChangeKind: (StrategyRuleKind) -> Void
    let onDelete: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 10) {
                VStack(alignment: .leading, spacing: 4) {
                    kindMenu
                    // 该规则对应的条件单中文名（帮助理解映射关系）
                    Text(conditionOrderTitle)
                        .font(.system(size: 11))
                        .foregroundColor(AppColors.textTertiary)
                    // 该规则自带的指令覆盖（优先于交易指令区块）
                    if let summary = directiveOverrideSummary, !summary.isEmpty {
                        Text("指令：\(summary)")
                            .font(.system(size: 11))
                            .foregroundColor(AppColors.textTertiary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 8)
                Button(action: onDelete) {
                    Image(systemName: "trash")
                        .font(.system(size: 14))
                        .foregroundColor(AppColors.statusError)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }

            if specs.isEmpty {
                // `.engine` 目录未就绪：给显式占位，**不渲染空 specs**
                Text(StrategyProjection.placeholderText + " 参数加载中")
                    .font(.system(size: 11))
                    .foregroundColor(AppColors.textTertiary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                ForEach(specs, id: \.key) { spec in
                    paramControl(spec)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }

    /// 规则类型下拉（8 种）；切换时只重置本行参数
    private var kindMenu: some View {
        Menu {
            ForEach(StrategyRuleKind.allCases) { k in
                Button(k.title) { onChangeKind(k) }
            }
        } label: {
            HStack(spacing: 4) {
                Text(row.kind.title)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundColor(AppColors.textPrimary)
                Image(systemName: "chevron.down")
                    .font(.system(size: 10))
                    .foregroundColor(AppColors.textTertiary)
            }
            .padding(.horizontal, 10)
            .frame(minHeight: 44)
            .background(Color(uiColor: .systemGray6))
            .cornerRadius(6)
            .contentShape(Rectangle())
        }
    }

    /// 单个参数输入：按 specs 的 type 渲染下拉 / 数值框（带单位）/ 文本框
    @ViewBuilder
    private func paramControl(_ spec: StrategyParamSpec) -> some View {
        HStack(spacing: 8) {
            Text(spec.title)
                .font(.system(size: 12))
                .foregroundColor(AppColors.textPrimary)
                .frame(width: 68, alignment: .leading)

            switch spec.type {
            case .option:
                optionMenu(spec)
            case .number, .percent:
                valueField(spec: spec, keyboard: .decimalPad)
                unitText(spec)
            case .integer:
                valueField(spec: spec, keyboard: .numberPad)
                unitText(spec)
            case .text:
                valueField(spec: spec, keyboard: .default)
                unitText(spec)
            }

            Spacer(minLength: 0)
        }
    }

    /// 枚举参数下拉：显示值本身（未设置时显示 specs 的默认值作为占位）
    private func optionMenu(_ spec: StrategyParamSpec) -> some View {
        let current = row.params[spec.key] ?? ""
        let display = current.isEmpty ? spec.placeholder : current
        return Menu {
            ForEach(spec.options, id: \.self) { opt in
                Button(opt) { row.params[spec.key] = opt }
            }
        } label: {
            HStack(spacing: 4) {
                Text(display)
                    .font(.system(size: 13))
                    .foregroundColor(current.isEmpty ? AppColors.textTertiary : AppColors.textPrimary)
                Image(systemName: "chevron.down")
                    .font(.system(size: 10))
                    .foregroundColor(AppColors.textTertiary)
            }
            .padding(.horizontal, 10)
            .frame(minHeight: 36)
            .background(Color(uiColor: .systemGray6))
            .cornerRadius(6)
            .contentShape(Rectangle())
        }
    }

    /// 数值 / 文本参数输入框
    private func valueField(spec: StrategyParamSpec, keyboard: UIKeyboardType) -> some View {
        TextField(spec.placeholder, text: Binding(
            get: { row.params[spec.key] ?? "" },
            set: { row.params[spec.key] = $0 }
        ))
        .font(.system(size: 13))
        .keyboardType(keyboard)
        .padding(.horizontal, 8)
        .frame(height: 36)
        .background(Color(uiColor: .systemGray6))
        .cornerRadius(6)
        .frame(maxWidth: 140)
    }

    @ViewBuilder
    private func unitText(_ spec: StrategyParamSpec) -> some View {
        if !spec.unit.isEmpty {
            Text(spec.unit)
                .font(.system(size: 12))
                .foregroundColor(AppColors.textTertiary)
        }
    }
}
