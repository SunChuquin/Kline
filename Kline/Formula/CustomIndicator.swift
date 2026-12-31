//
//  CustomIndicator.swift
//  Kline
//
//  用户自定义指标模型与持久化存储（UserDefaults）。
//
//  Created by 孙楚昆 on 2026/8/16.
//

import SwiftUI
import Combine

/// 公式指标作用域：主图叠加 / 副图
enum IndicatorScope: String, Codable, CaseIterable, Identifiable {
    case main = "主图指标"
    case sub = "副图指标"
    var id: String { rawValue }
}

/// 用户自定义的主图叠加指标
struct CustomIndicator: Identifiable, Codable, Hashable {
    var id: UUID = UUID()
    var name: String
    var formula: String
    /// 作用域（主图或副图）
    var scope: IndicatorScope = .sub
    /// 线条颜色（十六进制字符串，如 "1E88E5"）
    var colorHex: String = "1E88E5"
    /// 适用范围：该自定义指标可用的周期。nil = 全周期（所有周期都可用）。
    /// 单份 USER_<名称>.tdx 落地时写入 PERIODS= 头控制各周期可见性；分周期参数请用 PERIOD() 语法。
    var applicablePeriods: [KlinePeriod]?

    var color: Color {
        Color(hex: colorHex) ?? AppColors.accent
    }
}

/// 持久化兼容：旧数据里 applicablePeriods 可能含已停用的 "日线"。
/// 逐条按 rawValue 过滤未知周期，避免整个自定义指标数组解码失败被清空。
extension CustomIndicator {
    private enum CodingKeys: String, CodingKey {
        case id, name, formula, scope, colorHex, applicablePeriods
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = (try? c.decode(UUID.self, forKey: .id)) ?? UUID()
        name = try c.decode(String.self, forKey: .name)
        formula = try c.decode(String.self, forKey: .formula)
        scope = (try? c.decode(IndicatorScope.self, forKey: .scope)) ?? .sub
        colorHex = (try? c.decode(String.self, forKey: .colorHex)) ?? "1E88E5"
        if let raw = try? c.decode([String].self, forKey: .applicablePeriods) {
            let mapped = raw.compactMap { KlinePeriod(rawValue: $0) }
            applicablePeriods = mapped.isEmpty ? nil : mapped
        } else {
            applicablePeriods = nil
        }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(name, forKey: .name)
        try c.encode(formula, forKey: .formula)
        try c.encode(scope, forKey: .scope)
        try c.encode(colorHex, forKey: .colorHex)
        try c.encodeIfPresent(applicablePeriods, forKey: .applicablePeriods)
    }
}

/// 自定义指标仓库：负责增删改查与 UserDefaults 持久化
final class CustomIndicatorStore: ObservableObject {
    static let shared = CustomIndicatorStore()

    /// 自定义指标版本：增删改（含草稿回退/提交）后自增，供 currentConfigParts 缓存失效
    private(set) var indicatorsRevision: Int = 0

    @Published var indicators: [CustomIndicator] = [] {
        didSet { indicatorsRevision &+= 1 }
    }

    private let storageKey = "custom_indicators_v1"

    private init() {
        load()
    }

    private func load() {
        guard let data = UserDefaults.standard.data(forKey: storageKey),
              let decoded = try? JSONDecoder().decode([CustomIndicator].self, from: data) else {
            indicators = []
            return
        }
        indicators = decoded
    }

    private func save() {
        if let data = try? JSONEncoder().encode(indicators) {
            UserDefaults.standard.set(data, forKey: storageKey)
        }
    }

    func add(_ indicator: CustomIndicator) {
        indicators.append(indicator)
        guard !IndicatorDraftGate.suppressPersistence else { return }
        materializeTDX(indicator)
        save()
    }

    func update(_ indicator: CustomIndicator) {
        guard let idx = indicators.firstIndex(where: { $0.id == indicator.id }) else { return }
        let old = indicators[idx]
        if !IndicatorDraftGate.suppressPersistence {
            // 名称可能变了：先移除旧名称在所有周期的 USER_*.tdx，再按新适用范围落地
            dematerializeTDX(old)
        }
        indicators[idx] = indicator
        guard !IndicatorDraftGate.suppressPersistence else { return }
        materializeTDX(indicator)
        save()
    }

    func delete(_ id: UUID) {
        guard let ind = indicators.first(where: { $0.id == id }) else { return }
        if !IndicatorDraftGate.suppressPersistence {
            dematerializeTDX(ind)
        }
        indicators.removeAll { $0.id == id }
        guard !IndicatorDraftGate.suppressPersistence else { return }
        save()
        SystemIndicatorStore.shared.reloadAllPeriods()
    }

    // MARK: - 指标试算草稿：回退 / 提交落地

    /// 取消草稿：恢复进入草稿前的自定义指标列表（草稿期间未写盘）
    func restoreFromDraft(_ snapshot: [CustomIndicator]) {
        indicators = snapshot
    }

    /// 提交草稿：清理旧沙盒 USER_*.tdx 后按当前列表重新落地（单份文件）并重载系统指标定义
    func commitDraftChanges() {
        let fm = FileManager.default
        let dir = SystemIndicatorStore.writableDir
        if let files = try? fm.contentsOfDirectory(atPath: dir) {
            for f in files where f.hasPrefix("USER_") && f.hasSuffix(".tdx") {
                try? fm.removeItem(atPath: dir + "/" + f)
            }
        }
        for ind in indicators { writeMaterializedFile(ind) }
        save()
        SystemIndicatorStore.shared.reloadAllPeriods()
    }

    /// 清空全部自定义指标（重置内置指标时调用）：内存 + UserDefaults + 沙盒 USER_*.tdx
    func clearAll() {
        let fm = FileManager.default
        let dir = SystemIndicatorStore.writableDir
        if let files = try? fm.contentsOfDirectory(atPath: dir) {
            for f in files where f.hasPrefix("USER_") && f.hasSuffix(".tdx") {
                try? fm.removeItem(atPath: dir + "/" + f)
            }
        }
        indicators = []
        UserDefaults.standard.removeObject(forKey: storageKey)
    }

    // MARK: - 沙盒 .tdx 落地（单份 USER_<名称>.tdx，适用范围写 PERIODS= 头）

    /// 某自定义指标适用的周期（nil = 全周期）
    static func applicablePeriods(of ind: CustomIndicator) -> [KlinePeriod] {
        ind.applicablePeriods ?? KlinePeriod.allCases
    }

    /// 删除该自定义指标已落地的单份文件
    private func dematerializeTDX(_ ind: CustomIndicator) {
        let fileNameBase = "USER_" + Self.sanitized(ind.name)
        let fm = FileManager.default
        let path = SystemIndicatorStore.writableDir + "/\(fileNameBase).tdx"
        if fm.fileExists(atPath: path) { try? fm.removeItem(atPath: path) }
    }

    /// 把该自定义指标落地为单份 USER_<名称>.tdx（适用范围写入 PERIODS= 头；分周期参数用 PERIOD() 语法）
    private func materializeTDX(_ ind: CustomIndicator) {
        writeMaterializedFile(ind)
        // 文件变化后，重载所有周期定义，使图表能读到最新的 USER_*.tdx
        SystemIndicatorStore.shared.reloadAllPeriods()
    }

    private func writeMaterializedFile(_ ind: CustomIndicator) {
        let applicable = Set(Self.applicablePeriods(of: ind))
        let fileName = Self.tdxFileName(for: ind)
        let fm = FileManager.default
        let scopeStr = ind.scope == .main ? "main" : "sub"
        var content = "KIND=TECH\nNAME=\(ind.name)\nSCOPE=\(scopeStr)\n"
        if applicable != Set(KlinePeriod.allCases) {
            let list = KlinePeriod.allCases.filter { applicable.contains($0) }.map { $0.folderName }
            content += "PERIODS=\(list.joined(separator: ","))\n"
        }
        content += "FORMULA:\n\(ind.formula)"
        let dir = SystemIndicatorStore.writableDir
        try? fm.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let path = dir + "/" + fileName
        try? content.write(toFile: path, atomically: true, encoding: .utf8)
    }

    /// 该自定义指标的沙盒文件名（隐式前缀 USER_ 区分自定义；界面显示仍用原名）
    static func tdxFileName(for ind: CustomIndicator) -> String {
        "USER_" + sanitized(ind.name)
    }

    /// 文件名安全化：仅保留字母数字、下划线、点、连字符与中文（防止非法文件名字符）
    static func sanitized(_ s: String) -> String {
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-. ")
        return String(s.unicodeScalars.compactMap { allowed.contains($0) ? Character($0) : nil })
    }
}

extension Color {
    /// 从 "#RRGGBB" 或 "RRGGBB" 十六进制字符串创建颜色
    init?(hex: String) {
        var s = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("#") { s.removeFirst() }
        guard s.count == 6, let value = UInt64(s, radix: 16) else { return nil }
        self.init(
            red: Double((value >> 16) & 0xFF) / 255,
            green: Double((value >> 8) & 0xFF) / 255,
            blue: Double(value & 0xFF) / 255
        )
    }

    var hexString: String {
        guard let components = UIColor(self).cgColor.components, components.count >= 3 else { return "1E88E5" }
        let r = Int(components[0] * 255)
        let g = Int(components[1] * 255)
        let b = Int(components[2] * 255)
        return String(format: "%02X%02X%02X", r, g, b)
    }
}