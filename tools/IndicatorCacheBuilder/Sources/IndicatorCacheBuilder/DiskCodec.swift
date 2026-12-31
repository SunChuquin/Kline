//
//  DiskCodec.swift
//  IndicatorCacheBuilder
//
//  镜像 iOS Kline/Chart/IndicatorDiskCache.swift：
//  - schema 4 共享指标线模板（全市场全周期共用一份线定义元数据）
//  - EntryDiskCodec 二进制格式 v2（小端，仅存每条线数值与少量逐点附加数据）
//  - IndicatorConfigParts / EntryMeta / Manifest（schema 4）
//

import Foundation

enum TDXLineStyle: String {
    case solid
    case dotline
    case pointdot
    case stick
    case nodraw
}

enum BarColorMode: UInt8 {
    case fixed = 0
    case sign = 1
    case candle = 2
}

struct IndicatorLine {
    let name: String
    var values: [Double]
    let color: DiskColor
    let style: TDXLineStyle
    let lineWidth: Double
    let hideValue: Bool
    var barColor: BarColorMode = .fixed
    var markerColors: [DiskColor]? = nil
    var values2: [Double]? = nil
    var stickWidth: Double = 0
    var breakOnNaN: Bool = false
    var keyIndices: [Int]? = nil
    var chanKind: String? = nil
}

/// ChartCacheStore.Entry 的落盘子集
struct CacheEntry {
    var mainCurves: [IndicatorLine] = []
    var subCurves: [Int: [IndicatorLine]] = [:]
    var coverageStart: Int = 0
    var coverageEnd: Int = -1
    var bgCoverageEnd: Int = 0
    var prefetchDone: Bool = false
    var configFingerprint: String = ""
}

// MARK: - 共享指标线模板（manifest 中只保存一份）

struct IndicatorTemplateRGBA: Codable, Equatable {
    var r: Float
    var g: Float
    var b: Float
    var a: Float

    init(_ c: RGBA) {
        r = c.r; g = c.g; b = c.b; a = c.a
    }

    var rgba: RGBA { RGBA(r: r, g: g, b: b, a: a) }
}

struct IndicatorTemplateLine: Codable, Equatable {
    var name: String
    var light: IndicatorTemplateRGBA
    var dark: IndicatorTemplateRGBA
    var style: String
    var lineWidth: Double
    var hideValue: Bool
    var barColor: UInt8
    var stickWidth: Double
    var breakOnNaN: Bool

    init(name: String, color: DiskColor, style: TDXLineStyle, lineWidth: Double,
         hideValue: Bool, barColor: BarColorMode, stickWidth: Double, breakOnNaN: Bool) {
        self.name = name
        self.light = IndicatorTemplateRGBA(color.light)
        self.dark = IndicatorTemplateRGBA(color.dark)
        self.style = style.rawValue
        self.lineWidth = lineWidth
        self.hideValue = hideValue
        self.barColor = barColor.rawValue
        self.stickWidth = stickWidth
        self.breakOnNaN = breakOnNaN
    }

    init(line: IndicatorLine) {
        self.init(name: line.name, color: line.color, style: line.style, lineWidth: line.lineWidth,
                  hideValue: line.hideValue, barColor: line.barColor,
                  stickWidth: line.stickWidth, breakOnNaN: line.breakOnNaN)
    }
}

struct IndicatorTemplateSub: Codable, Equatable {
    var slot: Int
    var lines: [IndicatorTemplateLine]
}

struct IndicatorTemplate: Codable, Equatable {
    var main: [IndicatorTemplateLine]
    var subs: [IndicatorTemplateSub]
}

struct ByteWriter {
    var data = Data()

    mutating func writeByte(_ v: UInt8) {
        data.append(v)
    }

    mutating func writeBool(_ v: Bool) {
        data.append(v ? 1 : 0)
    }

    mutating func writeInt32(_ v: Int32) {
        var x = v.littleEndian
        withUnsafeBytes(of: &x) { data.append(contentsOf: $0) }
    }

    mutating func writeUInt32(_ v: UInt32) {
        var x = v.littleEndian
        withUnsafeBytes(of: &x) { data.append(contentsOf: $0) }
    }

    mutating func writeFloat(_ v: Float) {
        var bits = v.bitPattern.littleEndian
        withUnsafeBytes(of: &bits) { data.append(contentsOf: $0) }
    }

    mutating func writeDouble(_ v: Double) {
        var bits = v.bitPattern.littleEndian
        withUnsafeBytes(of: &bits) { data.append(contentsOf: $0) }
    }

    mutating func writeString(_ s: String) {
        let bytes = Array(s.utf8)
        writeInt32(Int32(bytes.count))
        data.append(contentsOf: bytes)
    }

    /// 不写长度前缀的 Double 原始数组（长度由 Entry 头的 valuesCount 决定）
    mutating func writeRawDoubles(_ values: [Double]) {
        guard !values.isEmpty else { return }
        values.withUnsafeBytes { raw in
            data.append(contentsOf: raw)
        }
    }

    mutating func writeInts(_ values: [Int]) {
        writeInt32(Int32(values.count))
        for v in values { writeInt32(Int32(v)) }
    }

    mutating func writeRGBA(_ c: RGBA) {
        writeFloat(c.r)
        writeFloat(c.g)
        writeFloat(c.b)
        writeFloat(c.a)
    }
}

enum EntryDiskCodec {
    static let blobVersion: Int32 = 2

    /// v2：共享模板 + 紧凑数值数组。
    /// 布局：version / valuesCount / [每 group：bitmap(按模板线数) + 依次 present 线数据]。
    /// 每条线数据：raw Double[valuesCount] + extrasMask(UInt8) + 可选 markerColors/values2/keyIndices。
    static func encode(_ entry: CacheEntry, template: IndicatorTemplate) throws -> Data {
        let valuesCount = try inferValuesCount(entry)
        var w = ByteWriter()
        w.writeInt32(blobVersion)
        w.writeInt32(Int32(valuesCount))

        try writeGroup(templateLines: template.main, entryLines: entry.mainCurves,
                       valuesCount: valuesCount, to: &w)
        let sortedSubs = template.subs.sorted { $0.slot < $1.slot }
        for sub in sortedSubs {
            let lines = entry.subCurves[sub.slot] ?? []
            try writeGroup(templateLines: sub.lines, entryLines: lines,
                           valuesCount: valuesCount, to: &w)
        }
        return w.data
    }

    private static func inferValuesCount(_ entry: CacheEntry) throws -> Int {
        let allLines: [IndicatorLine] = entry.mainCurves
            + entry.subCurves.keys.sorted().flatMap { entry.subCurves[$0] ?? [] }
        guard let first = allLines.first else { return 0 }
        let n = first.values.count
        if allLines.contains(where: { $0.values.count != n }) {
            throw CLIError("同一条目内指标线长度不一致，无法编码共享模板 v2")
        }
        return n
    }

    private static func writeGroup(templateLines: [IndicatorTemplateLine],
                                   entryLines: [IndicatorLine],
                                   valuesCount: Int,
                                   to w: inout ByteWriter) throws {
        var slotToLine: [Int: IndicatorLine] = [:]
        var used = Set<Int>()
        for line in entryLines {
            let desc = IndicatorTemplateLine(line: line)
            var found: Int? = nil
            for (i, t) in templateLines.enumerated() where !used.contains(i) && t == desc {
                found = i
                break
            }
            guard let slot = found else {
                throw CLIError("指标线未出现在共享模板中：name=\(line.name) style=\(line.style.rawValue)")
            }
            guard line.values.count == valuesCount else {
                throw CLIError("指标线 \(line.name) 数值长度 \(line.values.count) != valuesCount \(valuesCount)")
            }
            used.insert(slot)
            slotToLine[slot] = line
        }

        let byteCount = (templateLines.count + 7) / 8
        var bits = [UInt8](repeating: 0, count: byteCount)
        for slot in used {
            bits[slot / 8] |= UInt8(1 << (slot % 8))
        }
        for b in bits { w.writeByte(b) }

        for slot in slotToLine.keys.sorted() {
            guard let line = slotToLine[slot] else { continue }
            w.writeRawDoubles(line.values)

            var extras: UInt8 = 0
            if line.markerColors != nil { extras |= 1 }
            if line.values2 != nil { extras |= 2 }
            if line.keyIndices != nil { extras |= 4 }
            w.writeByte(extras)

            if let markers = line.markerColors {
                w.writeInt32(Int32(markers.count))
                for c in markers {
                    w.writeRGBA(c.light)
                    w.writeRGBA(c.dark)
                }
            }
            if let v2 = line.values2 {
                w.writeInt32(Int32(v2.count))
                w.writeRawDoubles(v2)
            }
            if let keys = line.keyIndices {
                w.writeInts(keys)
            }
        }
    }
}

// MARK: - manifest 结构（与 iOS IndicatorDiskCache schema 4 对齐）

struct IndicatorConfigParts: Codable, Equatable {
    var main: String
    var subs: [String]

    var fullFingerprint: String {
        ([main] + subs).joined(separator: "\u{1F}")
    }
}

struct EntryMeta: Codable {
    var metaId: Int
    var period: String
    var offset: Int64
    var length: Int
    var coverageStart: Int
    var coverageEnd: Int
    var bgCoverageEnd: Int
    var prefetchDone: Bool

    enum CodingKeys: String, CodingKey {
        case metaId = "m"
        case period = "p"
        case offset = "o"
        case length = "l"
        case coverageStart = "cs"
        case coverageEnd = "ce"
        case bgCoverageEnd = "bg"
        case prefetchDone = "pd"
    }
}

/// 步进快照块索引：每个 (metaId, 目标周期) 一个连续块，块内按日期升序保存 27 线末值。
struct StepEntryMeta: Codable {
    var metaId: Int
    var period: String
    var offset: Int64
    var length: Int

    enum CodingKeys: String, CodingKey {
        case metaId = "m"
        case period = "p"
        case offset = "o"
        case length = "l"
    }
}

struct Manifest: Codable {
    var schemaVersion: Int
    var datasetFingerprint: String
    var configFingerprints: [String: String]
    var partFingerprints: [String: IndicatorConfigParts]?
    var template: IndicatorTemplate
    var packFiles: [String: String]?
    var stepPackFiles: [String: String]? = nil
    var stepEntries: [StepEntryMeta]? = nil
    var entries: [EntryMeta]
    var createdAt: Double
    var totalBytes: Int64
}
