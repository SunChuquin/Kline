//
//  Indicators.swift
//  IndicatorCacheBuilder
//
//  镜像 iOS SystemIndicatorStore 的 .tdx 模板解析与 ChartConfigStore 默认配置：
//  默认主图 MA+CMK（SCOPE=main），副图 CDJ/COL/MACD；无自定义指标、非裸K。
//

import Foundation

enum IndicatorScope {
    case main
    case sub
}

struct SystemIndicatorDef {
    let id: String
    let name: String
    let scope: IndicatorScope
    let group: String
    let coord: Int?
    let formulaTemplate: String
}

/// VOL/AMO 量均线固定周期（0=隐藏，公式固定值，与 IndicatorPipeline.swift 一致）
let volMAFixedPeriods: [Int] = [5, 10, 0, 0, 0, 0, 0, 0]

final class IndicatorStore {
    static let mainOrder: [String] = ["MA", "EMA", "BOLL", "CMK", "SAR"]
    static let subGroupOrder: [String] = ["量能", "趋向", "超买超卖"]

    let defs: [String: SystemIndicatorDef]

    private init(defs: [String: SystemIndicatorDef]) {
        self.defs = defs
    }

    static func load(dir: String) throws -> IndicatorStore {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(atPath: dir) else {
            throw CLIError("无法读取指标目录：\(dir)")
        }
        var section: [String: SystemIndicatorDef] = [:]
        for f in files where f.hasSuffix(".tdx") {
            let id = (f as NSString).deletingPathExtension
            let path = dir + "/" + f
            let content = (try? String(contentsOfFile: path, encoding: .utf8)) ?? ""
            if let def = parse(content: content, id: id) {
                section[id] = def
            }
        }
        return IndicatorStore(defs: section)
    }

    /// 解析 .tdx 内容（KIND= / NAME= / SCOPE= / GROUP= / COORD= / FORMULA: 后为多行模板）
    static func parse(content: String, id: String) -> SystemIndicatorDef? {
        var name = id
        var scope: IndicatorScope = .sub
        var group = ""
        var coord: Int? = nil
        var template: [String] = []
        var inFormula = false

        // 头部预扫描：KIND= 取值不是 TECH（含未知值）一律不装载
        for raw in content.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("KIND=") {
                let value = String(line.dropFirst(5)).trimmingCharacters(in: .whitespaces).uppercased()
                if value != "TECH" { return nil }
            }
        }
        for raw in content.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if inFormula {
                if !line.isEmpty { template.append(line) }
                continue
            }
            if line.hasPrefix("KIND=") {
                let kindValue = String(line.dropFirst(5)).trimmingCharacters(in: .whitespaces).uppercased()
                guard kindValue == "TECH" else { return nil }
            } else if line.hasPrefix("NAME=") {
                name = String(line.dropFirst(5))
            } else if line.hasPrefix("SCOPE=") {
                let v = String(line.dropFirst(6)).uppercased()
                scope = (v == "MAIN" || v == "主图") ? .main : .sub
            } else if line.hasPrefix("GROUP=") {
                group = String(line.dropFirst(6)).trimmingCharacters(in: .whitespaces)
            } else if line.hasPrefix("COORD=") {
                coord = Int(line.dropFirst(6).trimmingCharacters(in: .whitespaces))
            } else if line == "FORMULA:" || line == "FORMULA" {
                inFormula = true
            } else if line.hasPrefix("FORMULA=") {
                inFormula = true
                let rest = String(line.dropFirst(8))
                if !rest.isEmpty { template.append(rest) }
            }
        }
        guard !template.isEmpty else { return nil }
        return SystemIndicatorDef(id: id, name: name, scope: scope, group: group, coord: coord,
                                  formulaTemplate: template.joined(separator: "\n"))
    }

    /// 用参数替换公式模板中的 {key} 占位符（默认配置 values 为空）
    func formula(for id: String, values: [String: String] = [:]) -> String? {
        guard let def = defs[id] else { return nil }
        var s = def.formulaTemplate
        for (k, v) in values {
            s = s.replacingOccurrences(of: "{\(k)}", with: v)
        }
        return s
    }

    /// 该周期所有主图 .tdx 定义（SCOPE=main），按 mainOrder + id 排序
    func mainIndicatorDefs() -> [SystemIndicatorDef] {
        defs.values
            .filter { $0.scope == .main }
            .sorted { a, b in
                let ia = Self.mainOrder.firstIndex(of: a.id) ?? Int.max
                let ib = Self.mainOrder.firstIndex(of: b.id) ?? Int.max
                if ia != ib { return ia < ib }
                return a.id < b.id
            }
    }
}

/// 周期定义（与 iOS KlinePeriod 对齐）
struct PeriodSpec {
    let raw: String
    let folder: String
    let table: String
}

let allPeriods: [PeriodSpec] = [
    PeriodSpec(raw: "周线", folder: "weekly", table: "weekly"),
    PeriodSpec(raw: "月线", folder: "monthly", table: "monthly"),
    PeriodSpec(raw: "季线", folder: "quarterly", table: "quarterly"),
    PeriodSpec(raw: "年线", folder: "yearly", table: "yearly"),
]

let periodOrder: [String: Int] = Dictionary(uniqueKeysWithValues: allPeriods.enumerated().map { ($1.raw, $0) })

struct MainIndicatorEntry {
    let id: String
    let formula: String
    let isCustom: Bool
}

struct SubRequest {
    let kind: String
    let customFormula: String?
    let formula: String?
    let volPeriods: [Int]
}

enum DefaultConfig {
    static let mainIndicators: Set<String> = ["MA", "CMK"]
    static let subKinds: [String] = ["CDJ", "COL", "MACD"]
    static let showBareK = false
}

/// 默认配置下的主图指标条目（顺序：.tdx 主图 defs → 自定义；默认无自定义）
func mainIndicatorEntries(store: IndicatorStore) -> [MainIndicatorEntry] {
    guard !DefaultConfig.showBareK else { return [] }
    var entries: [MainIndicatorEntry] = []
    for def in store.mainIndicatorDefs() where DefaultConfig.mainIndicators.contains(def.id) {
        entries.append(MainIndicatorEntry(id: def.id,
                                          formula: store.formula(for: def.id, values: [:]) ?? "",
                                          isCustom: false))
    }
    return entries
}

func makeSubRequests(store: IndicatorStore) -> [SubRequest] {
    DefaultConfig.subKinds.map { kind in
        let formula: String? = (kind == "VOL" || kind == "AMO") ? nil : store.formula(for: kind, values: [:])
        return SubRequest(kind: kind, customFormula: nil, formula: formula, volPeriods: volMAFixedPeriods)
    }
}

/// 镜像 KlineChartView.currentConfigParts(period:)（默认配置：无自定义指标）
func currentConfigParts(store: IndicatorStore) -> IndicatorConfigParts {
    let entries = mainIndicatorEntries(store: store)
    let mainPart = entries.map { "\($0.id)::\($0.formula)" }.joined(separator: "§")
    var subParts: [String] = []
    for kind in DefaultConfig.subKinds {
        var s = kind
        if kind == "VOL" || kind == "AMO" {
            s += "|" + volMAFixedPeriods.map(String.init).joined(separator: ",")
        } else {
            s += "|" + (store.formula(for: kind, values: [:]) ?? "")
        }
        subParts.append(s)
    }
    return IndicatorConfigParts(main: mainPart, subs: subParts)
}
