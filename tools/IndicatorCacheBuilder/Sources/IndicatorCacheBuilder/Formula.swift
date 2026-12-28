//
//  Formula.swift
//  IndicatorCacheBuilder
//
//  镜像 iOS PyTDXFormulaBridge 的文本行组装（assembleTextLine / applyOptions）
//  + 常驻 Python 子进程（tdx_worker.py）的 NDJSON 请求/响应客户端。
//

import Foundation

struct FormulaFailure: Error, ExpressibleByStringLiteral {
    let message: String
    init(_ message: String) { self.message = message }
    init(stringLiteral value: String) { self.message = value }
}

struct TDXOutputLine {
    let name: String
    var values: [Double]
    var style: TDXLineStyle = .solid
    var lineWidth: Double = 1
    var colorHex: String? = nil
    var hideValue: Bool = false
    var markerDirections: [Bool]? = nil
    var colorStick: Bool = false
    var values2: [Double]? = nil
    var stickWidth: Double = 0
    var breakOnNaN: Bool = false
    var keyIndices: [Int]? = nil
    var isAnonymous: Bool = false
    var chanKind: String? = nil
}

func tdxAllNaN(_ values: [Double]) -> Bool {
    values.allSatisfy { $0.isNaN }
}

/// 缠论通道行（8 通道）：整行无值时也保留行
func isChanRow(_ out: TDXOutputLine) -> Bool {
    out.chanKind != nil || out.breakOnNaN
}

/// 输出线样式选项（DOTLINE/POINTDOT/STICK/COLORSTICK/NODRAW/COLORXXX/LINETHICKn/Ln）
func applyOptions(_ options: [String], to line: inout TDXOutputLine) {
    for opt in options {
        let up = opt.uppercased()
        switch up {
        case "DOTLINE": line.style = .dotline
        case "POINTDOT": line.style = .pointdot
        case "STICK": line.style = .stick
        case "COLORSTICK": line.style = .stick; line.colorStick = true
        case "NODRAW": line.style = .nodraw
        default:
            if up.hasPrefix("COLOR"), let hex = TDXFormulaColor.hex(forOption: up) {
                line.colorHex = hex
            } else if up.hasPrefix("LINETHICK"), let n = Int(up.dropFirst("LINETHICK".count)) {
                line.lineWidth = Double(min(max(n, 1), 8))
            } else if up.hasPrefix("L"), up.count >= 2, let n = Int(up.dropFirst()), n <= 8 {
                line.lineWidth = Double(min(max(n, 1), 8))
            }
        }
    }
}

/// 序列解码：null（Python 非有限值）→ NaN，数字 → Double
func decodeValues(_ any: Any?) -> [Double] {
    guard let raw = any as? [Any] else { return [] }
    var values = [Double](repeating: .nan, count: raw.count)
    for (i, e) in raw.enumerated() {
        if let d = e as? Double {
            values[i] = d
        } else if let n = e as? NSNumber {
            values[i] = n.doubleValue
        }
    }
    return values
}

/// __bin_b64__ 小端 float64 数组解码
func decodeDoublesBase64(_ s: String) -> [Double]? {
    guard let data = Data(base64Encoded: s), data.count % 8 == 0 else { return nil }
    let count = data.count / 8
    var out = [Double](repeating: 0, count: count)
    if count > 0 {
        data.withUnsafeBytes { raw in
            out.withUnsafeMutableBytes { dst in
                if let d = dst.baseAddress, let r = raw.baseAddress {
                    memcpy(d, r, data.count)
                }
            }
        }
    }
    return out
}

/// bin 通道行内联（镜像 PyTDXFormulaBridge.inlineBinaryLines）：
/// results[i].units[j].lines[k] 若带 "b" / "b2" 键，用解码后的数值序列替换为 "v" / "v2"
func inlineBinaryLines(_ results: [[String: Any]], arrays: [String: [Double]]) -> [[String: Any]] {
    guard !arrays.isEmpty else { return results }
    var out: [[String: Any]] = []
    out.reserveCapacity(results.count)
    for var r in results {
        if var units = r["units"] as? [[String: Any]] {
            for ui in units.indices {
                guard var lines = units[ui]["lines"] as? [[String: Any]] else { continue }
                for li in lines.indices {
                    if let key = lines[li]["b"] as? String, let vals = arrays[key] {
                        lines[li]["v"] = vals
                        lines[li].removeValue(forKey: "b")
                    }
                    if let key2 = lines[li]["b2"] as? String, let vals2 = arrays[key2] {
                        lines[li]["v2"] = vals2
                        lines[li].removeValue(forKey: "b2")
                    }
                }
                units[ui]["lines"] = lines
            }
            r["units"] = units
        }
        out.append(r)
    }
    return out
}

/// SAR 方向解码：0/1 → false/true
func decodeDirs(_ any: Any?) -> [Bool]? {
    guard let raw = any as? [Any] else { return nil }
    var dirs = [Bool](repeating: true, count: raw.count)
    for (i, e) in raw.enumerated() {
        if let n = e as? NSNumber { dirs[i] = n.intValue != 0 }
    }
    return dirs
}

/// 文本通道行组装：{"n":名, "v":[...], "opts":[...], "d"?:[...]} → TDXOutputLine
func assembleTextLine(_ l: [String: Any]) -> TDXOutputLine? {
    guard let name = l["n"] as? String else { return nil }
    var line = TDXOutputLine(name: name, values: decodeValues(l["v"]))
    if let opts = l["opts"] as? [String] {
        applyOptions(opts, to: &line)
    }
    line.hideValue = name.hasPrefix("NOTEXT_")
    if let dirs = decodeDirs(l["d"]) {
        line.markerDirections = dirs
    }
    if l["v2"] != nil {
        line.values2 = decodeValues(l["v2"])
    }
    if let w = l["w"] as? NSNumber {
        line.stickWidth = w.doubleValue
    }
    if (l["brk"] as? Bool) == true {
        line.breakOnNaN = true
    }
    if let raw = l["k"] as? [Any] {
        line.keyIndices = raw.compactMap { ($0 as? NSNumber)?.intValue }
    }
    if (l["anon"] as? Bool) == true {
        line.isAnonymous = true
        line.hideValue = true
    }
    if let ck = l["ck"] as? String {
        line.chanKind = ck
    }
    return line
}

/// text op 结果 dict → 整式输出行（任一单元失败 → 整式 .failure；成功 → 各单元目标行）
func decodeTextLines(_ dict: [String: Any]) -> Result<[TDXOutputLine], FormulaFailure> {
    let units = (dict["units"] as? [[String: Any]]) ?? []
    var lines: [TDXOutputLine] = []
    for u in units {
        if let e = u["error"] as? String { return .failure(FormulaFailure(e)) }
        guard (u["ok"] as? Bool) == true,
              let raw = u["lines"] as? [[String: Any]] else {
            return .failure("(单元缺输出)")
        }
        let unitLines = raw.compactMap { assembleTextLine($0) }
        guard let target = unitLines.last else { return .failure("(单元缺输出)") }
        lines.append(target)
    }
    return .success(lines)
}

struct BarsData {
    let c: [Double]
    let h: [Double]
    let l: [Double]
    let o: [Double]
    let v: [Double]
    let a: [Double]
}

/// 常驻 Python 求值子进程（NDJSON over stdin/stdout）
final class TDXWorker {
    private let process = Process()
    private let stdinPipe = Pipe()
    private let stdoutPipe = Pipe()
    private var readBuffer = Data()
    private let python: String
    private let workerScript: String
    private let pyScripts: String

    init(python: String, workerScript: String, pyScripts: String) throws {
        self.python = python
        self.workerScript = workerScript
        self.pyScripts = pyScripts
        process.standardInput = stdinPipe
        process.standardOutput = stdoutPipe
        process.standardError = FileHandle.standardError
        try start()
    }

    private func start() throws {
        if python.contains("/") {
            process.executableURL = URL(fileURLWithPath: python)
            process.arguments = ["-u", workerScript, "--scripts", pyScripts]
        } else {
            process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            process.arguments = [python, "-u", workerScript, "--scripts", pyScripts]
        }
        try process.run()
    }

    func close() {
        try? stdinPipe.fileHandleForWriting.close()
        if process.isRunning {
            process.terminate()
        }
        process.waitUntilExit()
    }

    deinit {
        if process.isRunning {
            try? stdinPipe.fileHandleForWriting.close()
            process.terminate()
        }
    }

    /// 批量求值（与 iOS evaluateText 同构：每条公式返回全部输出行 / 失败原因）
    /// period：当前周期 rawValue（公式内 PERIOD(周,月,季,年) 按此取值）
    func evaluate(texts: [String], bars: BarsData, period: String? = nil) throws -> [Result<[TDXOutputLine], FormulaFailure>] {
        guard !texts.isEmpty else { return [] }
        var req: [String: Any] = [
            "__text__": 1,
            "__bin__": 1,
            "mode": "eval",
            "texts": texts.enumerated().map { ["id": $0.offset, "text": $0.element] },
            "bars": [
                "c": bars.c, "h": bars.h, "l": bars.l,
                "o": bars.o, "v": bars.v, "a": bars.a
            ]
        ]
        if let period { req["period"] = period }
        var payload: Data
        do {
            payload = try JSONSerialization.data(withJSONObject: req, options: [])
        } catch {
            return texts.map { _ in .failure(FormulaFailure("请求序列化失败：\(error.localizedDescription)")) }
        }
        payload.append(0x0A)
        try stdinPipe.fileHandleForWriting.write(contentsOf: payload)

        let line = try readLine()
        guard let obj = try JSONSerialization.jsonObject(with: line) as? [String: Any] else {
            return texts.map { _ in .failure("text op 输出非法") }
        }
        guard (obj["ok"] as? Bool) == true,
              let rawResults = obj["results"] as? [[String: Any]],
              rawResults.count == texts.count else {
            return texts.map { _ in .failure("text op 输出非法") }
        }
        var arrays: [String: [Double]] = [:]
        if let b64 = obj["__bin_b64__"] as? [String: String] {
            for (key, value) in b64 {
                if let decoded = decodeDoublesBase64(value) {
                    arrays[key] = decoded
                }
            }
        }
        let results = inlineBinaryLines(rawResults, arrays: arrays)
        return results.map { r in
            if (r["ok"] as? Bool) == true {
                return decodeTextLines(r)
            }
            return .failure(FormulaFailure((r["error"] as? String) ?? "(缺 error)"))
        }
    }

    private func readLine() throws -> Data {
        let handle = stdoutPipe.fileHandleForReading
        while true {
            if let idx = readBuffer.firstIndex(of: 0x0A) {
                let line = readBuffer.subdata(in: readBuffer.startIndex..<idx)
                readBuffer.removeSubrange(readBuffer.startIndex...idx)
                return line
            }
            // availableData 阻塞到有数据即返回（read(upToCount:) 会在管道上等满 65536 字节）
            let chunk = handle.availableData
            if chunk.isEmpty {
                throw CLIError("公式子进程提前退出（python=\(python) script=\(workerScript)）")
            }
            readBuffer.append(chunk)
        }
    }
}
