//
//  TradingLayoutSettings.swift
//  Kline
//
//  个人中心的布局入口：布局方案已固定为方案 B，不再提供多方案切换；
//  仅保留布局编辑器入口（用于微调当前方案 B 的页面配置）。
//

import SwiftUI

// MARK: - 布局编辑器入口行

/// 「布局编辑器」设置行（整行可点打开全屏编辑器）
struct LayoutEditorSettingRow: View {
    var onOpen: () -> Void

    var body: some View {
        SettingsControlRow(title: "布局编辑器", minHeight: 44) {
            HStack(spacing: 3) {
                Text("首页")
                    .font(.system(size: 12))
                Image(systemName: "chevron.right")
                    .font(.system(size: 12))
            }
            .foregroundColor(AppColors.accent)
        }
        .contentShape(Rectangle())
        .onTapGesture { onOpen() }
    }
}
