//
//  SystemIndicatorStore.swift
//  Kline
//
//  系统指标定义存储：内置公式模板随 App 打包（bundle/Indicators/*.tdx）。
//  单目录存储：Documents/indicator/*.tdx（四个周期共用同一份模板；分周期参数统一用 PERIOD() 语法表达）。
//  模板头 `PERIODS=weekly,monthly`（仅自定义指标适用范围需要时写）控制该模板在哪些周期可见。
//  首启/重置后用 bundle 内置模板补齐该目录；用户可通过文件 App 单独改某份 .tdx。
//
//  Created by 孙楚昆 on 2026/8/29.
//

import Foundation
import Combine

/// 系统指标定义（公式模板）
struct SystemIndicatorDef {
    let id: String                 // 与文件名同名，如 "MACD"
    let name: String
    let scope: IndicatorScope
    let group: String              // 副图分组（如 量能/趋向/超买超卖；主图或未定义时为空）
    let coord: Int?                // COORD= 可选字段：nil=未声明（显示坐标值）；0=隐藏图左侧顶底坐标值；其他值=显示
    let formulaTemplate: String    // 公式模板（固定值，不含占位符）

    /// 该指标所在图是否隐藏左侧顶底坐标值（仅 COORD=0 隐藏）
    var hideCoord: Bool { coord == 0 }
}

/// 系统指标仓库：按周期分目录加载并解析 .tdx 定义文件
final class SystemIndicatorStore: ObservableObject {
    static let shared = SystemIndicatorStore()

    /// 副图分组展示顺序（内置，用于选择页排序；分组归属由 .tdx 的 GROUP= 决定）
    static let subGroupOrder: [String] = ["量能", "趋向", "超买超卖"]

    /// 主图指标展示顺序（内置，用于选择页排序；是否为主图由 .tdx 的 SCOPE= 决定）
    static let mainOrder: [String] = ["MA", "EMA", "BOLL", "CMK", "SAR"]

    /// 定义版本：供 currentConfigParts 缓存判定公式是否变化（重载/保存模板后自增）
    private(set) var defsRevision: Int = 0

    /// 已加载的定义：key = 周期目录名（weekly...），value = 该周期的 {指标 id: 定义}
    @Published var defs: [String: [String: SystemIndicatorDef]] = [:] {
        didSet { defsRevision &+= 1 }
    }

    /// Documents 下可写指标目录（单目录，四周期共用同一份模板）
    static var writableDir: String {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return docs.appendingPathComponent("indicator", isDirectory: true).path
    }

    /// 模板适用范围（由 USER_*.tdx 的 PERIODS= 头解析；缺省 = 全周期）
    private var currentApplicability: [String: Set<KlinePeriod>] = [:]

    private let builtinSubdir = "Indicators"
    private let fileExt = "tdx"

    private init() {
        loadAllPeriods()
    }

    /// 解析 .tdx 内容（KIND= / NAME= / SCOPE= / GROUP= / COORD= / FORMULA: 后为多行模板）
    func parse(content: String, id: String) -> SystemIndicatorDef? {
        var name = id
        var scope = IndicatorScope.sub
        var group = ""
        var coord: Int? = nil
        var template: [String] = []
        var inFormula = false
        // 头部预扫描：兜住 KIND= 被写在 FORMULA: 之后的手工粘贴场景——
        // 遍历所有行，只要出现 KIND= 且取值不是 TECH（含无法解析的未知值），一律不装载
        for raw in content.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("KIND=") {
                let value = String(line.dropFirst(5)).trimmingCharacters(in: .whitespaces).uppercased()
                if FormulaKind(rawValue: value) != .tech { return nil }
            }
        }
        for raw in content.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if inFormula {
                if !line.isEmpty { template.append(line) }
                continue
            }
            if line.hasPrefix("KIND=") {
                // KIND= 类型头：仅 TECH 在此装载；选股/策略或未知取值一律不装载，保证与选股/策略目录零交叉
                let kindValue = String(line.dropFirst(5)).trimmingCharacters(in: .whitespaces).uppercased()
                guard FormulaKind(rawValue: kindValue) == .tech else { return nil }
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
        return SystemIndicatorDef(id: id, name: name, scope: scope, group: group,
                                  coord: coord,
                                  formulaTemplate: template.joined(separator: "\n"))
    }

    /// 建立目录、同步内置模板并加载定义（单目录：四周期共用同一份 .tdx，按 PERIODS= 过滤可见周期）。
    private func loadAllPeriods() {
        let fm = FileManager.default
        let dir = Self.writableDir
        if !fm.fileExists(atPath: dir) {
            try? fm.createDirectory(atPath: dir, withIntermediateDirectories: true)
        }
        // 每次加载都同步 bundle 中尚缺的内置模板（只复制不存在的文件，保留用户修改副本）
        copyBuiltin(to: dir)
        let scanned = scanDefinitions()
        defs = scanned.byPeriod
        currentApplicability = scanned.applicability
        calibrateWithPythonIfNeeded(scanned.items)
    }

    /// 重新扫描单目录并重建各周期定义（不触发 Python 校准）
    private func reloadDefinitionsFromDisk() {
        let scanned = scanDefinitions()
        defs = scanned.byPeriod
        currentApplicability = scanned.applicability
    }

    /// 扫描单目录：解析全部 .tdx + PERIODS 适用范围 → 各周期定义表
    private func scanDefinitions() -> (byPeriod: [String: [String: SystemIndicatorDef]],
                                       applicability: [String: Set<KlinePeriod>],
                                       items: [(id: String, content: String)]) {
        let fm = FileManager.default
        let dir = Self.writableDir
        var base: [String: SystemIndicatorDef] = [:]
        var applicability: [String: Set<KlinePeriod>] = [:]
        var items: [(id: String, content: String)] = []
        if let files = try? fm.contentsOfDirectory(atPath: dir) {
            for f in files.sorted() where f.hasSuffix(".\(fileExt)") {
                let id = (f as NSString).deletingPathExtension
                let path = dir + "/" + f
                let content = (try? String(contentsOfFile: path, encoding: .utf8)) ?? ""
                items.append((id: id, content: content))
                guard let def = parse(content: content, id: id) else { continue }
                base[id] = def
                applicability[id] = Self.parseApplicability(content) ?? Set(KlinePeriod.allCases)
            }
        }
        var byPeriod: [String: [String: SystemIndicatorDef]] = [:]
        for period in KlinePeriod.allCases {
            byPeriod[period.folderName] = base.filter { applicability[$0.key]?.contains(period) ?? true }
        }
        return (byPeriod, applicability, items)
    }

    /// 解析模板头 `PERIODS=weekly,monthly`（支持 folderName 或周期 rawValue；缺省/all = 全周期）
    private static func parseApplicability(_ content: String) -> Set<KlinePeriod>? {
        for raw in content.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard line.hasPrefix("PERIODS=") else { continue }
            let val = String(line.dropFirst(8)).trimmingCharacters(in: .whitespaces)
            if val.isEmpty || val.lowercased() == "all" || val == "全周期" { return Set(KlinePeriod.allCases) }
            var set = Set<KlinePeriod>()
            for token in val.split(separator: ",") {
                let t = String(token).trimmingCharacters(in: .whitespaces)
                if let p = KlinePeriod.allCases.first(where: { $0.folderName == t.lowercased() || $0.rawValue == t }) {
                    set.insert(p)
                }
            }
            return set.isEmpty ? nil : set
        }
        return nil
    }

    /// 复制内置模板到指标目录（缺失则补齐，保留用户改动）
    private func copyBuiltin(to dir: String) {
        let fm = FileManager.default
        // 兼容两种打包方式：打包进 Indicators/ 子目录，或按通配符扁平化到 bundle 根目录
        var urls = Bundle.main.urls(forResourcesWithExtension: fileExt, subdirectory: builtinSubdir) ?? []
        if urls.isEmpty {
            urls = Bundle.main.urls(forResourcesWithExtension: fileExt, subdirectory: nil) ?? []
        }
        for src in urls {
            let dst = dir + "/" + src.lastPathComponent
            if !fm.fileExists(atPath: dst) {
                try? fm.copyItem(at: src, to: URL(fileURLWithPath: dst))
            }
        }
    }

    /// 读取 bundle 内内置模板内容（用于恢复编译时内容）
    private func builtinContent(for id: String) -> String? {
        var url = Bundle.main.url(forResource: id, withExtension: fileExt, subdirectory: builtinSubdir)
        if url == nil { url = Bundle.main.url(forResource: id, withExtension: fileExt, subdirectory: nil) }
        guard let url else { return nil }
        return try? String(contentsOf: url, encoding: .utf8)
    }

    /// 某周期的全部定义
    func defs(for period: KlinePeriod) -> [String: SystemIndicatorDef] {
        defs[period.folderName] ?? [:]
    }

    /// 外部（如自定义指标增删改落地 USER_*.tdx 后）触发重载所有周期的定义
    func reloadAllPeriods() {
        loadAllPeriods()
    }

    /// 用参数替换公式模板中的 {key} 占位符，返回可直接求值的公式（只查该周期的定义）
    func formula(for id: String, values: [String: String], period: KlinePeriod) -> String? {
        guard let def = defs(for: period)[id] else { return nil }
        var s = def.formulaTemplate
        for (k, v) in values {
            s = s.replacingOccurrences(of: "{\(k)}", with: v)
        }
        return s
    }

    /// 某周期可写副本的（仅 FORMULA 部分）公式模板
    func template(for id: String, period: KlinePeriod) -> String? {
        defs(for: period)[id]?.formulaTemplate
    }

    /// 该周期所有副图 .tdx 定义（SCOPE=sub），按组序 + id 排序
    func subIndicatorDefs(period: KlinePeriod) -> [SystemIndicatorDef] {
        defs(for: period).values
            .filter { $0.scope == .sub }
            .sorted { a, b in
                let ia = Self.subGroupOrder.firstIndex(of: a.group) ?? Int.max
                let ib = Self.subGroupOrder.firstIndex(of: b.group) ?? Int.max
                if ia != ib { return ia < ib }
                return a.id < b.id
            }
    }

    /// 该周期所有主图 .tdx 定义（SCOPE=main），按 mainOrder + id 排序
    func mainIndicatorDefs(period: KlinePeriod) -> [SystemIndicatorDef] {
        defs(for: period).values
            .filter { $0.scope == .main }
            .sorted { a, b in
                let ia = Self.mainOrder.firstIndex(of: a.id) ?? Int.max
                let ib = Self.mainOrder.firstIndex(of: b.id) ?? Int.max
                if ia != ib { return ia < ib }
                return a.id < b.id
            }
    }

    /// 把新公式模板写回沙盒单目录的 <id>.tdx，并重载定义。
    /// COORD 行原样保留（否则公式编辑保存会丢失坐标值显隐配置）。
    @discardableResult
    func saveTemplate(_ template: String, for id: String) -> Bool {
        guard let def = anyDef(for: id) else { return false }
        let scopeStr = def.scope == .main ? "main" : "sub"
        let groupLine = def.group.isEmpty ? "" : "GROUP=\(def.group)\n"
        let coordLine = def.coord.map { "COORD=\($0)\n" } ?? ""
        let content = "KIND=TECH\nNAME=\(def.name)\nSCOPE=\(scopeStr)\n\(groupLine)\(coordLine)FORMULA:\n\(template)"
        if IndicatorDraftGate.suppressPersistence {
            return applyDraftContent(content, for: id)
        }
        return write(content, for: id)
    }

    /// 恢复该指标的「编译时内容」：把内置打包模板复制回沙盒单目录并重载。
    @discardableResult
    func restoreBuiltin(for id: String) -> Bool {
        guard let content = builtinContent(for: id) else { return false }
        if IndicatorDraftGate.suppressPersistence {
            return applyDraftContent(content, for: id)
        }
        return write(content, for: id)
    }

    /// 重置全部内置指标为「编译时内容」：把 bundle 内每个内置 .tdx 覆盖写回单目录。
    @discardableResult
    func restoreAllBuiltin() -> Bool {
        var urls = Bundle.main.urls(forResourcesWithExtension: fileExt, subdirectory: builtinSubdir) ?? []
        if urls.isEmpty { urls = Bundle.main.urls(forResourcesWithExtension: fileExt, subdirectory: nil) ?? [] }
        var ok = true
        for src in urls {
            guard let content = try? String(contentsOf: src, encoding: .utf8) else { ok = false; continue }
            let id = src.deletingPathExtension().lastPathComponent
            if IndicatorDraftGate.suppressPersistence {
                if !applyDraftContent(content, for: id) { ok = false }
            } else if !write(content, for: id) {
                ok = false
            }
        }
        return ok
    }

    /// 按指标缓存配置恢复若干指标公式模板（写单目录；保留原 KIND/NAME/SCOPE/GROUP/COORD）。
    @discardableResult
    func restoreTemplates(_ templates: [String: String]) -> Bool {
        var ok = true
        for (id, formula) in templates {
            let def = anyDef(for: id)
                ?? builtinContent(for: id).flatMap { parse(content: $0, id: id) }
            guard let def else { ok = false; continue }
            let scopeStr = def.scope == .main ? "main" : "sub"
            let groupLine = def.group.isEmpty ? "" : "GROUP=\(def.group)\n"
            let coordLine = def.coord.map { "COORD=\($0)\n" } ?? ""
            let content = "KIND=TECH\nNAME=\(def.name)\nSCOPE=\(scopeStr)\n\(groupLine)\(coordLine)FORMULA:\n\(formula)"
            if IndicatorDraftGate.suppressPersistence {
                if !applyDraftContent(content, for: id) { ok = false }
            } else if !write(content, for: id) {
                ok = false
            }
        }
        return ok
    }

    /// 彻底重置：删除沙盒指标目录（含旧周期子目录与自定义 USER 文件）→ 清空自定义指标 →
    /// 从 bundle 内置模板重建单目录（与重启后的首启重建同一机制）
    @discardableResult
    func resetAllTemplatesAndCustomIndicators() -> Bool {
        let fm = FileManager.default
        if fm.fileExists(atPath: Self.writableDir) {
            try? fm.removeItem(atPath: Self.writableDir)
        }
        CustomIndicatorStore.shared.clearAll()
        loadAllPeriods()
        return !(defs(for: .weekly).isEmpty)
    }

    private func anyDef(for id: String) -> SystemIndicatorDef? {
        for period in KlinePeriod.allCases {
            if let def = defs(for: period)[id] { return def }
        }
        return nil
    }

    // MARK: - 指标试算草稿（内存试算，不写 .tdx 磁盘文件）

    /// 草稿期间改过的模板：key = 指标 id，value = 完整 .tdx 原文
    private var draftDirtyTemplates: [String: String] = [:]

    func beginDraft() {
        draftDirtyTemplates.removeAll()
    }

    /// 草稿态写入：只改内存 defs + 记录脏模板，不落盘
    private func applyDraftContent(_ content: String, for id: String) -> Bool {
        guard let def = parse(content: content, id: id) else { return false }
        let periods = Self.parseApplicability(content) ?? Set(KlinePeriod.allCases)
        currentApplicability[id] = periods
        var all = defs
        for period in KlinePeriod.allCases where periods.contains(period) {
            var section = all[period.folderName] ?? [:]
            section[id] = def
            all[period.folderName] = section
        }
        defs = all
        draftDirtyTemplates[id] = content
        return true
    }

    /// 取消草稿：丢弃内存改动，从磁盘重新加载（草稿期间磁盘未被修改）
    func discardDraft() {
        draftDirtyTemplates.removeAll()
        loadAllPeriods()
    }

    /// 提交草稿：把脏模板写回沙盒单目录后再整体重载
    func commitDraft() {
        guard !draftDirtyTemplates.isEmpty else { reloadAllPeriods(); return }
        let fm = FileManager.default
        let dir = Self.writableDir
        try? fm.createDirectory(atPath: dir, withIntermediateDirectories: true)
        for (id, content) in draftDirtyTemplates {
            try? content.write(toFile: dir + "/\(id).tdx", atomically: true, encoding: .utf8)
        }
        draftDirtyTemplates.removeAll()
        reloadAllPeriods()
    }

    /// 写入沙盒单目录的 .tdx 并重载定义
    private func write(_ content: String, for id: String) -> Bool {
        let fm = FileManager.default
        let dir = Self.writableDir
        try? fm.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let path = dir + "/\(id).tdx"
        do {
            try content.write(toFile: path, atomically: true, encoding: .utf8)
        } catch {
            return false
        }
        reloadDefinitionsFromDisk()
        return anyDef(for: id) != nil
    }

    // MARK: - Python 后台权威校准（候选 1：指标模板解析）

    /// 校准防重入：loadAllPeriods/reloadAllPeriods 可能连续触发，简单串行化——in-flight 期间新轮次直接跳过
    private let calibrateLock = NSLock()
    private var calibrateInFlight = false

    /// 后台权威校准：把本轮 Swift 解析过的 .tdx 原文（单目录，每文件一条）交给 Python（template_parse.py）对拍并修正 defs。
    /// - 同步路径零依赖：仅异步派发；isReady 为纯只读检查，引擎未就绪（如首帧）静默跳过，绝不触发引擎初始化；
    /// - 输入条目顺序与 keys 平行数组一致，脚本契约保证输出顺序与输入一致；
    /// - 失败（超时/脚本错误/解码失败）只记日志，defs 保持 Swift 解析结果持续服务。
    private func calibrateWithPythonIfNeeded(_ contents: [(id: String, content: String)]) {
        guard !contents.isEmpty else { return }
        calibrateLock.lock()
        if calibrateInFlight {
            calibrateLock.unlock()
            return
        }
        calibrateInFlight = true
        calibrateLock.unlock()

        DispatchQueue.global().async { [weak self] in
            guard let self else { return }
            // 前置：引擎未就绪只读跳过（首启必然走到，静默不刷日志）；惰性激活后台加载一次
            guard KlinePythonBridge.shared.isReady else {
                KlinePythonBridge.shared.ensureOnce()
                self.calibrateLock.lock()
                self.calibrateInFlight = false
                self.calibrateLock.unlock()
                return
            }
            let items: [[String: Any]] = contents.map { ["id": $0.id, "content": $0.content] }
            let keys: [String] = contents.map { $0.id }
            let t0 = CFAbsoluteTimeGetCurrent()
            KlinePythonBridge.shared.callJSON(script: "template_parse", input: ["items": items], timeout: 5.0,
                                              priority: .background) { [weak self] r in
                guard let self else { return }
                // defs 为 @Published：对拍与变更一律回主线程（call 的早期前置失败可能同步回调在后台线程）
                let work = {
                    self.applyTemplateCalibration(result: r, keys: keys,
                                                  inputCount: items.count,
                                                  elapsed: CFAbsoluteTimeGetCurrent() - t0)
                    self.calibrateLock.lock()
                    self.calibrateInFlight = false
                    self.calibrateLock.unlock()
                }
                if Thread.isMainThread { work() } else { DispatchQueue.main.async(execute: work) }
            }
        }
    }

    /// 当前是否有一轮 Python 模板校准在途（含主线程应用结果阶段）
    var isCalibrationInFlight: Bool {
        calibrateLock.lock()
        defer { calibrateLock.unlock() }
        return calibrateInFlight
    }

    /// 把 Python 校准结果对拍进 defs（必须在主线程执行）：以 Python accepted 结果为权威
    private func applyTemplateCalibration(result: Result<[String: Any], PyBridgeError>,
                                          keys: [String],
                                          inputCount: Int,
                                          elapsed: TimeInterval) {
        let dict: [String: Any]
        switch result {
        case .failure(let e):
            let reason: String
            switch e {
            case .engineNotReady(let m): reason = "引擎未就绪：\(m)"
            case .timeout:               reason = "超时"
            case .scriptError(let m):    reason = "脚本错误：\(m)"
            }
            DebugLogger.shared.log("[PyBridge] 模板校准失败（\(Int(elapsed * 1000))ms），沿用 Swift 解析结果——\(reason)")
            return
        case .success(let d):
            dict = d
        }
        guard let entries = dict["result"] as? [[String: Any]] else {
            DebugLogger.shared.log("[PyBridge] 模板校准失败（\(Int(elapsed * 1000))ms），沿用 Swift 解析结果——输出解码失败")
            return
        }
        guard entries.count == keys.count else {
            DebugLogger.shared.log("[PyBridge] 模板校准失败（\(Int(elapsed * 1000))ms），沿用 Swift 解析结果——结果条数 \(entries.count) ≠ 输入 \(keys.count)")
            return
        }
        var all = defs
        var diffCount = 0
        var details: [String] = []
        for (i, e) in entries.enumerated() {
            let id = keys[i]
            let periods = currentApplicability[id] ?? Set(KlinePeriod.allCases)
            let accepted = (e["accepted"] as? Bool) ?? false
            var existing: SystemIndicatorDef? = nil
            for p in periods {
                if let def = all[p.folderName]?[id] { existing = def; break }
            }
            if accepted {
                guard let name = e["name"] as? String,
                      let scopeStr = e["scope"] as? String,
                      let template = e["formulaTemplate"] as? String else {
                    details.append("\(id)：Python 条目字段缺失（防御跳过，不做变更）")
                    continue
                }
                let group = e["group"] as? String ?? ""
                let coord = e["coord"] as? Int
                let scope: IndicatorScope = (scopeStr == "main") ? .main : .sub
                guard let def = existing else {
                    // Swift parse 返回 nil（拒载）而 Python 通过 → 补挂定义
                    diffCount += 1
                    let newDef = SystemIndicatorDef(id: id, name: name, scope: scope, group: group,
                                                    coord: coord, formulaTemplate: template)
                    for p in periods { all[p.folderName]?[id] = newDef }
                    details.append("\(id)：Swift 无此定义而 Python 通过 → 新增")
                    continue
                }
                var fieldDiffs: [String] = []
                if def.name != name { fieldDiffs.append("name「\(def.name)」→「\(name)」") }
                if def.scope != scope { fieldDiffs.append("scope \(def.scope)→\(scope)") }
                if def.group != group { fieldDiffs.append("group「\(def.group)」→「\(group)」") }
                if def.coord != coord { fieldDiffs.append("coord \(String(describing: def.coord))→\(String(describing: coord))") }
                if def.formulaTemplate != template {
                    fieldDiffs.append("formulaTemplate \(Self.preview(def.formulaTemplate))→\(Self.preview(template))")
                }
                if !fieldDiffs.isEmpty {
                    diffCount += 1
                    let newDef = SystemIndicatorDef(id: def.id, name: name, scope: scope, group: group,
                                                    coord: coord, formulaTemplate: template)
                    for p in periods { all[p.folderName]?[id] = newDef }
                    details.append("\(id)：\(fieldDiffs.joined(separator: "；"))")
                }
            } else if existing != nil {
                // Python 拒载而 Swift defs 中存在 → 移除
                diffCount += 1
                for p in KlinePeriod.allCases { all[p.folderName]?.removeValue(forKey: id) }
                details.append("\(id)：Python 拒载而 Swift 存在 → 移除")
            }
        }
        if diffCount > 0 { defs = all }
        DebugLogger.shared.log(String(format: "[PyBridge] 模板校准完成：输入 %d 条，差异 %d 条（%.0fms）",
                                      inputCount, diffCount, elapsed * 1000))
        for d in details {
            DebugLogger.shared.log("[PyBridge] 模板校准差异——\(d)")
        }
    }

    /// 差异日志的长文本预览（模板全文防刷屏，超 120 字截断）
    private static func preview(_ s: String) -> String {
        s.count > 120 ? "\(s.prefix(120))…（共\(s.count)字）" : s
    }
}