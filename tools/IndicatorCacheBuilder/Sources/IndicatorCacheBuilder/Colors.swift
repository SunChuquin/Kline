//
//  Colors.swift
//  IndicatorCacheBuilder
//
//  纯 RGBA 颜色模型（macOS 无 UIKit/SwiftUI）：编码规则与 iOS DiskColorCodec 一致，
//  每条线保存亮/暗两套 RGBA Float32（alpha 混合）。
//

import Foundation

struct RGBA {
    var r: Float
    var g: Float
    var b: Float
    var a: Float
}

struct DiskColor {
    let light: RGBA
    let dark: RGBA
}

enum ColorCodec {
    /// 十六进制色（#RRGGBB 或 RRGGBB）：sRGB 通道 /255 后转 Float32（与 Color(hex:) + DiskColorCodec 一致）
    static func fromHex(_ hex: String) -> DiskColor? {
        var s = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("#") { s.removeFirst() }
        guard s.count == 6, let value = UInt64(s, radix: 16) else { return nil }
        let r = Float(Double((value >> 16) & 0xFF) / 255.0)
        let g = Float(Double((value >> 8) & 0xFF) / 255.0)
        let b = Float(Double(value & 0xFF) / 255.0)
        let c = RGBA(r: r, g: g, b: b, a: 1)
        return DiskColor(light: c, dark: c)
    }

    /// 静态 sRGB 颜色（Color(red:green:blue:)）：亮/暗相同，通道直接 Float32
    static func srgb(red: Double, green: Double, blue: Double, alpha: Float = 1) -> DiskColor {
        let c = RGBA(r: Float(red), g: Float(green), b: Float(blue), a: alpha)
        return DiskColor(light: c, dark: c)
    }

    private static func dynamic(lightHex: UInt32, darkHex: UInt32) -> DiskColor {
        func rgba(_ hex: UInt32) -> RGBA {
            RGBA(r: Float(Double((hex >> 16) & 0xFF) / 255.0),
                 g: Float(Double((hex >> 8) & 0xFF) / 255.0),
                 b: Float(Double(hex & 0xFF) / 255.0),
                 a: 1)
        }
        return DiskColor(light: rgba(lightHex), dark: rgba(darkHex))
    }

    // MARK: - AppColors / 系统色（与 iOS 生成缓存逐位一致；来源：现有 CNB 缓存解码值）

    /// AppColors.textPrimary.opacity(0.75)（0x1B2533 / 0xE8EDF4，alpha 0.75）
    static let textPrimary75 = DiskColor(
        light: RGBA(r: 0.10588235408067703, g: 0.1450980305671692, b: 0.19999998807907104, a: 0.75),
        dark: RGBA(r: 0.9098039269447327, g: 0.929411768913269, b: 0.95686274766922, a: 0.75))

    /// AppColors.accent（0x2878CC / 0x4B9FFF）
    static let accent = DiskColor(
        light: RGBA(r: 0.1568627506494522, g: 0.47058823704719543, b: 0.800000011920929, a: 1.0),
        dark: RGBA(r: 0.29411765933036804, g: 0.6235294342041016, b: 1.0, a: 1.0))

    static let marketUp = dynamic(lightHex: 0xE04141, darkHex: 0xF05252)
    static let marketDown = dynamic(lightHex: 0x1F9A5F, darkHex: 0x26A269)

    /// SwiftUI 系统色 Color.orange / .pink / .teal / .purple（iOS 26 亮/暗解析值）
    static let orange = DiskColor(
        light: RGBA(r: 1.0, g: 0.5529412031173706, b: 0.1568627506494522, a: 1.0),
        dark: RGBA(r: 1.0, g: 0.572549045085907, b: 0.1882352977991104, a: 1.0))
    static let pink = DiskColor(
        light: RGBA(r: 1.0, g: 0.1764705926179886, b: 0.3333333432674408, a: 1.0),
        dark: RGBA(r: 1.0, g: 0.21568627655506134, b: 0.37254902720451355, a: 1.0))
    static let teal = DiskColor(
        light: RGBA(r: 0.0, g: 0.7647058963775635, b: 0.8156862854957581, a: 1.0),
        dark: RGBA(r: 0.0, g: 0.8235294222831726, b: 0.8784313797950745, a: 1.0))
    static let purple = DiskColor(
        light: RGBA(r: 0.7960784435272217, g: 0.1882352977991104, b: 0.8784313797950745, a: 1.0),
        dark: RGBA(r: 0.8588235378265381, g: 0.20392157137393951, b: 0.9490196108818054, a: 1.0))
    static let brown = DiskColor(
        light: RGBA(r: Float(162.0 / 255.0), g: Float(132.0 / 255.0), b: Float(94.0 / 255.0), a: 1.0),
        dark: RGBA(r: Float(183.0 / 255.0), g: Float(138.0 / 255.0), b: Float(102.0 / 255.0), a: 1.0))

    static let bollLine = srgb(red: 0.4, green: 0.4, blue: 0.9)

    /// prefetchMaColor 调色板（与 IndicatorPipeline.swift 一致）
    static let maPalette: [DiskColor] = [
        textPrimary75, orange, pink, accent,
        srgb(red: 0.9, green: 0.6, blue: 0),
        teal, purple, brown
    ]

    static func maColor(_ i: Int) -> DiskColor {
        maPalette[i % maPalette.count]
    }

    /// prefetchCustomLineColor 调色板（自定义指标）
    static let customPalette: [DiskColor] = [
        accent,
        srgb(red: 0.9, green: 0.35, blue: 0.1),
        srgb(red: 0.2, green: 0.55, blue: 0.85),
        srgb(red: 0.6, green: 0.25, blue: 0.7),
        teal,
        pink
    ]
}

/// TDX 公式颜色选项（镜像 iOS TDXFormulaColor.hex(forOption:)）
enum TDXFormulaColor {
    static func hex(forOption option: String) -> String? {
        switch option.uppercased() {
        case "COLORBLACK": return "000000"
        case "COLORBLUE": return "0050FF"
        case "COLORGREEN": return "00C400"
        case "COLORCYAN": return "00FFFF"
        case "COLORRED": return "FF0000"
        case "COLORMAGENTA": return "FF00FF"
        case "COLORLIBERAL", "COLORORANGE": return "FF7F00"
        case "COLORBROWN": return "8B4513"
        case "COLORLIGRAY": return "C0C0C0"
        case "COLORGRAY": return "808080"
        case "COLORLILUE": return "ADD8E6"
        case "COLORLIGREEN": return "90EE90"
        case "COLORLICYAN": return "E0FFFF"
        case "COLORLIRED": return "FFB4B4"
        case "COLORLIMAGENTA": return "FFC0CB"
        case "COLORYELLOW": return "FFFF00"
        case "COLORWHITE": return "FFFFFF"
        default: return nil
        }
    }
}
