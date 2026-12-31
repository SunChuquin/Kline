//
//  IndicatorDiskCache.swift
//  Kline
//
//  全市场全周期指标缓存落盘（schema 4）：共享指标线模板存在 manifest.json 中全市场全周期只存一份，
//  4 个周期 pack 文件内每条 Entry 只保存数值数组与少量逐点附加数据（线名/颜色/线形/线宽不再逐条重复）。
//  manifest.json 记录数据集指纹、各周期指标配置指纹与每条记录的偏移/长度（短键索引）。
//  主库或增量库变化（文件指纹变化）或指标配置变化时整体失效重算；
//  平时冷启动直接复用（只校验 manifest，不重算），打开图表时按 (metaID, period) 随机读取单条缓存。
//
//  设计要点：
//  - 不把 1GB+ 曲线全量常驻内存：读档按需从 pack 读切片，ChartCacheStore 只保留小 LRU；
//  - 二进制格式（小端）紧凑存储 Double 数组；模板颜色按亮/暗两套 RGBA 保存，恢复为动态 UIColor；
//  - 旧 schema 2/3 缓存启动时自动解码并按共享模板重写为 v4（不重算指标，pack 约减少 48MB）；
//  - 每周主库更新 / 增量库变化 / 指标配置变化，datasetFingerprint 或 configFingerprints 不匹配 → 自动失效。
//

import Foundation
import SwiftUI
import UIKit
import Combine

// MARK: - 二进制读写

private struct ByteWriter {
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

    mutating func writeInt64(_ v: Int64) {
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

    mutating func writeDoubles(_ values: [Double]) {
        writeInt32(Int32(values.count))
        values.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress, !values.isEmpty else { return }
            let raw = UnsafeRawBufferPointer(start: base, count: buf.count * MemoryLayout<Double>.size)
            data.append(contentsOf: raw)
        }
    }

    /// 不写长度前缀的 Double 原始数组（长度由 Entry 头的 valuesCount 决定）
    mutating func writeRawDoubles(_ values: [Double]) {
        guard !values.isEmpty else { return }
        values.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            let raw = UnsafeRawBufferPointer(start: base, count: buf.count * MemoryLayout<Double>.size)
            data.append(contentsOf: raw)
        }
    }

    mutating func writeInts(_ values: [Int]) {
        writeInt32(Int32(values.count))
        for v in values { writeInt32(Int32(v)) }
    }
}

private struct ByteReader {
    let data: Data
    var offset: Int = 0

    mutating func readUInt8() -> UInt8? {
        guard offset < data.count else { return nil }
        let v = data[offset]
        offset += 1
        return v
    }

    mutating func readBool() -> Bool? {
        guard let b = readUInt8() else { return nil }
        return b != 0
    }

    mutating func readInt32() -> Int32? {
        guard offset + 4 <= data.count else { return nil }
        let v: Int32 = data.withUnsafeBytes { raw in
            raw.loadUnaligned(fromByteOffset: offset, as: Int32.self)
        }
        offset += 4
        return Int32(littleEndian: v)
    }

    mutating func readUInt32() -> UInt32? {
        guard offset + 4 <= data.count else { return nil }
        let v: UInt32 = data.withUnsafeBytes { raw in
            raw.loadUnaligned(fromByteOffset: offset, as: UInt32.self)
        }
        offset += 4
        return UInt32(littleEndian: v)
    }

    mutating func readFloat() -> Float? {
        guard offset + 4 <= data.count else { return nil }
        let bits: UInt32 = data.withUnsafeBytes { raw in
            raw.loadUnaligned(fromByteOffset: offset, as: UInt32.self)
        }
        offset += 4
        return Float(bitPattern: UInt32(littleEndian: bits))
    }

    mutating func readDouble() -> Double? {
        guard offset + 8 <= data.count else { return nil }
        let bits: UInt64 = data.withUnsafeBytes { raw in
            raw.loadUnaligned(fromByteOffset: offset, as: UInt64.self)
        }
        offset += 8
        return Double(bitPattern: UInt64(littleEndian: bits))
    }

    mutating func readString() -> String? {
        guard let len32 = readInt32(), len32 >= 0 else { return nil }
        let len = Int(len32)
        guard offset + len <= data.count else { return nil }
        let bytes = data.subdata(in: offset..<(offset + len))
        offset += len
        return String(data: bytes, encoding: .utf8)
    }

    mutating func readDoubles() -> [Double]? {
        guard let count32 = readInt32(), count32 >= 0 else { return nil }
        return readRawDoubles(count: Int(count32))
    }

    mutating func readRawDoubles(count: Int) -> [Double]? {
        guard count >= 0 else { return nil }
        let byteCount = count * MemoryLayout<Double>.size
        guard byteCount >= 0, offset + byteCount <= data.count else { return nil }
        var values = [Double](repeating: 0, count: count)
        if count > 0 {
            let start = offset
            values.withUnsafeMutableBytes { dst in
                data.withUnsafeBytes { src in
                    if let d = dst.baseAddress, let s = src.baseAddress {
                        memcpy(d, s.advanced(by: start), byteCount)
                    }
                }
            }
        }
        offset += byteCount
        return values
    }

    mutating func readInts() -> [Int]? {
        guard let count32 = readInt32(), count32 >= 0 else { return nil }
        let count = Int(count32)
        guard offset + count * 4 <= data.count else { return nil }
        var values: [Int] = []
        values.reserveCapacity(count)
        for _ in 0..<count {
            guard let v = readInt32() else { return nil }
            values.append(Int(v))
        }
        return values
    }
}

// MARK: - 颜色编解码（亮/暗双套 RGBA，恢复动态色）

private struct RGBAComponents {
    let r: Float
    let g: Float
    let b: Float
    let a: Float

    init(r: Float, g: Float, b: Float, a: Float) {
        self.r = r; self.g = g; self.b = b; self.a = a
    }

    init(uiColor: UIColor) {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 1
        if uiColor.getRed(&r, green: &g, blue: &b, alpha: &a) {
            self.r = Float(r); self.g = Float(g); self.b = Float(b); self.a = Float(a)
            return
        }
        var w: CGFloat = 0
        if uiColor.getWhite(&w, alpha: &a) {
            self.r = Float(w); self.g = Float(w); self.b = Float(w); self.a = Float(a)
            return
        }
        self.r = 0.5; self.g = 0.5; self.b = 0.5; self.a = Float(a)
    }

    init(reader: inout ByteReader) {
        self.r = reader.readFloat() ?? 0.5
        self.g = reader.readFloat() ?? 0.5
        self.b = reader.readFloat() ?? 0.5
        self.a = reader.readFloat() ?? 1
    }

    func write(to writer: inout ByteWriter) {
        writer.writeFloat(r); writer.writeFloat(g); writer.writeFloat(b); writer.writeFloat(a)
    }

    var uiColor: UIColor {
        UIColor(red: CGFloat(r), green: CGFloat(g), blue: CGFloat(b), alpha: CGFloat(a))
    }
}

private enum DiskColorCodec {
    /// 颜色编码缓存：指标线颜色是少量固定调色板重复使用，避免每条线都做两次 trait 解析
    private static var cache: [UIColor: (light: RGBAComponents, dark: RGBAComponents)] = [:]

    static func encode(_ color: Color) -> (light: RGBAComponents, dark: RGBAComponents) {
        let base = UIColor(color)
        if let cached = cache[base] { return cached }
        let light = RGBAComponents(uiColor: base.resolvedColor(with: UITraitCollection(userInterfaceStyle: .light)))
        let dark = RGBAComponents(uiColor: base.resolvedColor(with: UITraitCollection(userInterfaceStyle: .dark)))
        let pair = (light, dark)
        cache[base] = pair
        return pair
    }

    static func decode(light: RGBAComponents, dark: RGBAComponents) -> Color {
        let lightColor = light.uiColor
        let darkColor = dark.uiColor
        return Color(UIColor { traits in
            traits.userInterfaceStyle == .dark ? darkColor : lightColor
        })
    }
}

private enum BarColorCodec {
    static func raw(_ mode: BarColorMode) -> UInt8 {
        switch mode {
        case .fixed: return 0
        case .sign: return 1
        case .candle: return 2
        }
    }

    static func mode(_ raw: UInt8) -> BarColorMode {
        switch raw {
        case 1: return .sign
        case 2: return .candle
        default: return .fixed
        }
    }
}

// MARK: - 共享指标线模板与 Entry 二进制编解码（schema 4）

/// 全市场全周期共用一份指标线展示元数据（名称/亮暗颜色/线形/线宽等）。
/// 各 Entry 只保存自己的数值数组与少量逐点附加数据，不再重复存模板。
private struct IndicatorTemplateRGBA: Codable, Equatable {
    var r: Float
    var g: Float
    var b: Float
    var a: Float

    init(_ c: RGBAComponents) {
        r = c.r; g = c.g; b = c.b; a = c.a
    }

    var components: RGBAComponents {
        RGBAComponents(r: r, g: g, b: b, a: a)
    }
}

private struct IndicatorTemplateLine: Codable, Equatable {
    var name: String
    var light: IndicatorTemplateRGBA
    var dark: IndicatorTemplateRGBA
    var style: String
    var lineWidth: Double
    var hideValue: Bool
    var barColor: UInt8
    var stickWidth: Double
    var breakOnNaN: Bool

    init(line: IndicatorLine) {
        let pair = DiskColorCodec.encode(line.color)
        name = line.name
        light = IndicatorTemplateRGBA(pair.light)
        dark = IndicatorTemplateRGBA(pair.dark)
        style = line.style.rawValue
        lineWidth = line.lineWidth
        hideValue = line.hideValue
        barColor = BarColorCodec.raw(line.barColor)
        stickWidth = line.stickWidth
        breakOnNaN = line.breakOnNaN
    }

    func makeLine(values: [Double], markerColors: [Color]?, values2: [Double]?,
                  keyIndices: [Int]?) -> IndicatorLine {
        IndicatorLine(name: name,
                      values: values,
                      color: DiskColorCodec.decode(light: light.components, dark: dark.components),
                      style: TDXLineStyle(rawValue: style) ?? .solid,
                      lineWidth: lineWidth,
                      hideValue: hideValue,
                      barColor: BarColorCodec.mode(barColor),
                      markerColors: markerColors,
                      values2: values2,
                      stickWidth: stickWidth,
                      breakOnNaN: breakOnNaN,
                      keyIndices: keyIndices)
    }
}

private struct IndicatorTemplateSub: Codable, Equatable {
    var slot: Int
    var lines: [IndicatorTemplateLine]
}

private struct IndicatorTemplate: Codable, Equatable {
    var main: [IndicatorTemplateLine]
    var subs: [IndicatorTemplateSub]
}

/// 预计算的步进快照：仅含当前形成中目标周期 bar 的指标末值（顺序与正式缓存条目曲线一致）。
struct StepSnapshot {
    let main: [Double]
    let subs: [Int: [Double]]
}

private enum EntryDiskCodecError: Error {
    case unknownLine(String)
    case inconsistentLength
    case extraSubSlot(Int)
}

private enum EntryDiskCodec {
    /// v2：模板共享 + 紧凑数值。布局：
    /// version / valuesCount / [main + 各副图槽位：bitmap(按模板线数) + present 线数据]。
    /// 每条线数据：raw Double[valuesCount] + extrasMask(UInt8) + 可选 markerColors/values2/keyIndices。
    static let blobVersion: Int32 = 2

    static func encode(_ entry: ChartCacheStore.Entry, template: IndicatorTemplate) throws -> Data {
        let allLines: [IndicatorLine] = entry.mainCurves
            + entry.subCurves.keys.sorted().flatMap { entry.subCurves[$0] ?? [] }
        let valuesCount: Int
        if let first = allLines.first {
            let n = first.values.count
            guard allLines.allSatisfy({ $0.values.count == n }) else {
                throw EntryDiskCodecError.inconsistentLength
            }
            valuesCount = n
        } else {
            valuesCount = 0
        }
        let templateSlots = Set(template.subs.map(\.slot))
        for (slot, lines) in entry.subCurves where !templateSlots.contains(slot) && !lines.isEmpty {
            throw EntryDiskCodecError.extraSubSlot(slot)
        }

        var w = ByteWriter()
        w.writeInt32(blobVersion)
        w.writeInt32(Int32(valuesCount))
        try writeGroup(lines: entry.mainCurves, templateLines: template.main,
                       valuesCount: valuesCount, to: &w)
        for sub in template.subs.sorted(by: { $0.slot < $1.slot }) {
            let lines = entry.subCurves[sub.slot] ?? []
            try writeGroup(lines: lines, templateLines: sub.lines,
                           valuesCount: valuesCount, to: &w)
        }
        return w.data
    }

    static func decode(_ data: Data, template: IndicatorTemplate) -> ChartCacheStore.Entry? {
        var r = ByteReader(data: data)
        guard let version = r.readInt32(), version == blobVersion,
              let valuesCount32 = r.readInt32(), valuesCount32 >= 0 else { return nil }
        let valuesCount = Int(valuesCount32)
        guard let main = decodeGroup(templateLines: template.main, valuesCount: valuesCount, r: &r) else {
            return nil
        }
        var subs: [Int: [IndicatorLine]] = [:]
        for sub in template.subs.sorted(by: { $0.slot < $1.slot }) {
            guard let lines = decodeGroup(templateLines: sub.lines, valuesCount: valuesCount, r: &r) else {
                return nil
            }
            subs[sub.slot] = lines
        }
        guard r.offset == data.count else { return nil }
        let entry = ChartCacheStore.Entry()
        entry.mainCurves = main
        entry.subCurves = subs
        entry.isPrefetching = false
        return entry
    }

    private static func writeGroup(lines: [IndicatorLine],
                                   templateLines: [IndicatorTemplateLine],
                                   valuesCount: Int,
                                   to w: inout ByteWriter) throws {
        var slotToLine: [Int: IndicatorLine] = [:]
        var used = Set<Int>()
        for line in lines {
            let desc = IndicatorTemplateLine(line: line)
            var found: Int? = nil
            for (i, t) in templateLines.enumerated() where !used.contains(i) && t == desc {
                found = i
                break
            }
            guard let slot = found else {
                throw EntryDiskCodecError.unknownLine(line.name)
            }
            guard line.values.count == valuesCount else {
                throw EntryDiskCodecError.inconsistentLength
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
                    let pair = DiskColorCodec.encode(c)
                    pair.light.write(to: &w)
                    pair.dark.write(to: &w)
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

    private static func decodeGroup(templateLines: [IndicatorTemplateLine],
                                    valuesCount: Int,
                                    r: inout ByteReader) -> [IndicatorLine]? {
        let byteCount = (templateLines.count + 7) / 8
        var bits = [UInt8](repeating: 0, count: byteCount)
        for i in 0..<byteCount {
            guard let b = r.readUInt8() else { return nil }
            bits[i] = b
        }
        var out: [IndicatorLine] = []
        for (idx, t) in templateLines.enumerated() {
            let present = (bits[idx / 8] & UInt8(1 << (idx % 8))) != 0
            guard present else { continue }
            guard let values = r.readRawDoubles(count: valuesCount),
                  let extras = r.readUInt8() else { return nil }

            var markerColors: [Color]? = nil
            if extras & 1 != 0 {
                guard let count32 = r.readInt32(), count32 >= 0 else { return nil }
                var colors: [Color] = []
                colors.reserveCapacity(Int(count32))
                for _ in 0..<Int(count32) {
                    let light = RGBAComponents(reader: &r)
                    let dark = RGBAComponents(reader: &r)
                    colors.append(DiskColorCodec.decode(light: light, dark: dark))
                }
                markerColors = colors
            }
            var values2: [Double]? = nil
            if extras & 2 != 0 {
                guard let count32 = r.readInt32(), count32 >= 0,
                      let arr = r.readRawDoubles(count: Int(count32)) else { return nil }
                values2 = arr
            }
            var keyIndices: [Int]? = nil
            if extras & 4 != 0 {
                guard let keys = r.readInts() else { return nil }
                keyIndices = keys
            }
            out.append(t.makeLine(values: values, markerColors: markerColors,
                                  values2: values2, keyIndices: keyIndices))
        }
        return out
    }
}

/// 旧 schema 2/3 的 Entry 二进制格式（仅用于本地一次性迁移 v3→v4，不再写新盘）。
private enum LegacyEntryDiskCodec {
    static let blobVersion: Int32 = 1

    static func decode(_ data: Data) -> ChartCacheStore.Entry? {
        var r = ByteReader(data: data)
        guard r.readInt32() == blobVersion,
              let coverageStart = r.readInt32(),
              let coverageEnd = r.readInt32(),
              let bgCoverageEnd = r.readInt32(),
              let prefetchDone = r.readBool(),
              let fingerprint = r.readString(),
              let mainCount32 = r.readInt32(), mainCount32 >= 0 else { return nil }

        let entry = ChartCacheStore.Entry()
        entry.coverageStart = Int(coverageStart)
        entry.coverageEnd = Int(coverageEnd)
        entry.bgCoverageEnd = Int(bgCoverageEnd)
        entry.prefetchDone = prefetchDone
        entry.configFingerprint = fingerprint
        entry.isPrefetching = false

        var mainCurves: [IndicatorLine] = []
        mainCurves.reserveCapacity(Int(mainCount32))
        for _ in 0..<Int(mainCount32) {
            guard let line = readLine(from: &r) else { return nil }
            mainCurves.append(line)
        }
        entry.mainCurves = mainCurves

        guard let subCount32 = r.readInt32(), subCount32 >= 0 else { return nil }
        var subs: [Int: [IndicatorLine]] = [:]
        for _ in 0..<Int(subCount32) {
            guard let slot = r.readInt32(),
                  let lineCount32 = r.readInt32(), lineCount32 >= 0 else { return nil }
            var lines: [IndicatorLine] = []
            lines.reserveCapacity(Int(lineCount32))
            for _ in 0..<Int(lineCount32) {
                guard let line = readLine(from: &r) else { return nil }
                lines.append(line)
            }
            subs[Int(slot)] = lines
        }
        entry.subCurves = subs
        return entry
    }

    private static func readLine(from r: inout ByteReader) -> IndicatorLine? {
        guard let name = r.readString(),
              let values = r.readDoubles() else { return nil }

        let light = RGBAComponents(reader: &r)
        let dark = RGBAComponents(reader: &r)
        let color = DiskColorCodec.decode(light: light, dark: dark)

        guard let styleRaw = r.readString(),
              let lineWidth = r.readDouble(),
              let hideValue = r.readBool(),
              let barRaw = r.readUInt8(),
              let hasMarkers = r.readBool() else { return nil }

        let style = TDXLineStyle(rawValue: styleRaw) ?? .solid

        var markerColors: [Color]? = nil
        if hasMarkers {
            guard let count32 = r.readInt32(), count32 >= 0 else { return nil }
            var colors: [Color] = []
            colors.reserveCapacity(Int(count32))
            for _ in 0..<Int(count32) {
                let ml = RGBAComponents(reader: &r)
                let md = RGBAComponents(reader: &r)
                colors.append(DiskColorCodec.decode(light: ml, dark: md))
            }
            markerColors = colors
        }

        guard let hasV2 = r.readBool() else { return nil }
        var values2: [Double]? = nil
        if hasV2 {
            guard let v2 = r.readDoubles() else { return nil }
            values2 = v2
        }

        guard let stickWidth = r.readDouble(),
              let breakOnNaN = r.readBool(),
              let hasKeys = r.readBool() else { return nil }
        var keyIndices: [Int]? = nil
        if hasKeys {
            guard let keys = r.readInts() else { return nil }
            keyIndices = keys
        }

        guard let hasChan = r.readBool() else { return nil }
        if hasChan {
            guard r.readString() != nil else { return nil }
        }

        return IndicatorLine(name: name,
                             values: values,
                             color: color,
                             style: style,
                             lineWidth: lineWidth,
                             hideValue: hideValue,
                             barColor: BarColorCodec.mode(barRaw),
                             markerColors: markerColors,
                             values2: values2,
                             stickWidth: stickWidth,
                             breakOnNaN: breakOnNaN,
                             keyIndices: keyIndices)
    }
}

// MARK: - 指标配置 part 指纹（周期 + 主图/三副图）

/// 单周期指标配置拆成 4 个 part 指纹（主图 + 3 个副图槽位）。
/// 每个 part 的字符串包含该 part 的指标选择与公式（参数值在公式文本里），
/// 用于精确判断「只改了月线副图2」这类局部变化，避免整周期/整缓存重算。
struct IndicatorConfigParts: Equatable, Codable {
    var main: String
    var subs: [String]

    /// 与既有 `currentConfigFingerprint(period:)` 完全一致的组合串（保持指纹兼容）
    var fullFingerprint: String {
        ([main] + subs).joined(separator: "\u{1F}")
    }
}

/// 某周期相对旧缓存发生变化的部分（主图 / 副图槽位下标集合）
struct IndicatorChangedParts: Equatable {
    var main: Bool = false
    var subs: Set<Int> = []
    var isEmpty: Bool { !main && subs.isEmpty }
}

// MARK: - 磁盘缓存管理

/// 磁盘缓存 v4：共享指标线模板（manifest.template 全市场全周期只存一份线定义元数据），
/// 按周期分 4 个独立 pack 文件；每条 Entry 只保存数值数组与少量逐点附加数据，
/// manifest entries 使用短键（m/p/o/l/cs/ce/bg/pd）并去掉逐条 configFingerprint。
/// 旧 schema 2/3 缓存启动时自动解码旧条目并按共享模板重写为 v4（不重算指标）。
final class IndicatorDiskCache {
    static let shared = IndicatorDiskCache()

    static let schemaVersion = 4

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

    private struct Manifest: Codable {
        var schemaVersion: Int
        var datasetFingerprint: String
        var configFingerprints: [String: String]
        /// 周期 rawValue → 该周期 4 个 part 的指纹（旧 schema 2 无此字段）
        var partFingerprints: [String: IndicatorConfigParts]? = nil
        /// 全市场全周期共享的指标线模板（v4 必有）
        var template: IndicatorTemplate
        /// 周期 rawValue → 该周期 pack 文件名（旧 schema 2 无此字段，单文件 pack.bin）
        var packFiles: [String: String]? = nil
        /// 月/季/年周步（及月/季日期）快照 pack（可选：老 v4 缓存无此字段时自动回退实时求值）
        var stepPackFiles: [String: String]? = nil
        var stepEntries: [StepEntryMeta]? = nil
        var entries: [EntryMeta]
        var createdAt: Double
        var totalBytes: Int64
    }

    private struct ManifestVersionProbe: Codable {
        var schemaVersion: Int
    }

    /// 旧 schema 2/3 manifest（长键名 + 每条 Entry 重复 configFingerprint），仅用于本地迁移 v4
    private struct LegacyEntryMeta: Codable {
        var metaId: Int
        var period: String
        var offset: Int64
        var length: Int
        var coverageStart: Int
        var coverageEnd: Int
        var bgCoverageEnd: Int
        var prefetchDone: Bool
        var configFingerprint: String
    }

    private struct LegacyManifest: Codable {
        var schemaVersion: Int
        var datasetFingerprint: String
        var configFingerprints: [String: String]
        var partFingerprints: [String: IndicatorConfigParts]?
        var packFiles: [String: String]?
        var entries: [LegacyEntryMeta]
        var createdAt: Double
        var totalBytes: Int64
    }

    private let fm = FileManager.default
    private let dirName = "IndicatorCache"
    private let legacyPackName = "pack.bin"
    private let manifestName = "manifest.json"
    /// 状态锁：启动后台预热 ensurePrepared 与主线程读缓存/替换缓存可并发调用，
    /// 递归锁保护 index/manifest/prepared 等状态（loadEntry → ensurePrepared 为重入）
    private let stateLock = NSRecursiveLock()

    /// 校验后的磁盘索引（metaID+period → 切片元信息）
    private var index: [ChartCacheStore.CacheKey: EntryMeta] = [:]
    private var manifest: Manifest?
    /// 当前 pack 文件结构完整可读的周期
    private var packValidPeriods: Set<KlinePeriod> = []
    private var prepared = false
    private var cacheValid = false

    // MARK: 步进快照（周步 + 月/季日期）索引与块缓存

    private var stepIndex: [ChartCacheStore.CacheKey: StepEntryMeta] = [:]
    private var stepValidPeriods: Set<KlinePeriod> = []
    private var stepPackFiles: [String: String] = [:]
    private var stepPackBytes: Int64 = 0
    private struct StepBlockKey: Hashable {
        let metaId: Int
        let periodRaw: String
    }
    private struct StepBlock {
        let dates: [Int]
        let masks: [UInt32]
        let values: [Double]
        let lineCount: Int
    }
    private var stepBlockCache: [StepBlockKey: StepBlock] = [:]
    private var stepBlockOrder: [StepBlockKey] = []
    private let stepBlockLimit = 16

    private static let manifestEncoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = []
        return e
    }()
    private static let manifestDecoder = JSONDecoder()

    private init() {}

    // MARK: 路径

    private var dirURL: URL {
        let docs = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return docs.appendingPathComponent(dirName, isDirectory: true)
    }

    private var manifestURL: URL { dirURL.appendingPathComponent(manifestName) }

    private func ensureDir() {
        if !fm.fileExists(atPath: dirURL.path) {
            try? fm.createDirectory(at: dirURL, withIntermediateDirectories: true)
        }
        excludeDirFromBackupIfNeeded()
    }

    /// 缓存目录排除 iCloud / iTunes 备份：沙盒 Documents 默认会随整机备份上传，
    /// 本缓存完全可再生（约 1GB），显式标记排除，避免占用用户 iCloud 备份空间
    private func excludeDirFromBackupIfNeeded() {
        guard fm.fileExists(atPath: dirURL.path) else { return }
        if let values = try? dirURL.resourceValues(forKeys: [.isExcludedFromBackupKey]),
           values.isExcludedFromBackup == true { return }
        var url = dirURL
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        do {
            try url.setResourceValues(values)
            DebugLogger.shared.log("[IndicatorDiskCache] 已标记缓存目录排除 iCloud 备份")
        } catch {
            DebugLogger.shared.log("[IndicatorDiskCache] 标记排除 iCloud 备份失败：\(error.localizedDescription)")
        }
    }

    // MARK: 指纹

    private static var bundleBuildVersion: String {
        (Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String) ?? "-"
    }

    /// 数据指纹：主库的**行情内容语义指纹** + 主库基线日期 + 缓存格式/包版本。
    /// 不再使用文件 mtime/大小：每日名称同步（只改 meta.name）、外部重拷同一份库、
    /// SQLite 打开/切换 journal_mode 等非行情变化不应导致指标缓存整库失效重算。
    static func computeDatasetFingerprint() -> String {
        var parts: [String] = []
        parts.append("schema=\(schemaVersion)")
        parts.append("build=\(bundleBuildVersion)")
        parts.append("baseline=\(DatabaseManager.shared.mainDBBaselineDate)")
        parts.append("main=\(DatabaseManager.shared.semanticKlineFingerprint())")
        return parts.joined(separator: "|")
    }

    /// 放宽后的数据指纹比较：忽略 `build=`（App 构建号）、`baseline=`（设备首次安装日期）
    /// 以及历史遗留的 `live=` 字段，只比较 `schema=` / `main=`（主库语义指纹）。
    /// 用于接受 CNB 下发缓存（其 build/baseline 来自生成环境，与设备必然不同）。
    static func dataFingerprintMatches(local: String, remote: String) -> Bool {
        let l = parseFingerprint(local)
        let r = parseFingerprint(remote)
        for key in ["schema", "main"] {
            guard let lv = l[key], let rv = r[key], lv == rv else { return false }
        }
        return true
    }

    private static func parseFingerprint(_ s: String) -> [String: String] {
        var out: [String: String] = [:]
        for token in s.split(separator: "|") {
            let parts = token.split(separator: "=", maxSplits: 1).map(String.init)
            if parts.count == 2 { out[parts[0]] = parts[1] }
        }
        return out
    }

    /// 旧版数据集指纹（mtime/size 形式）是否仍与当前文件一致：用于升级新指纹格式时免重算直接采用
    private static func legacyDatasetFingerprintMatchesCurrent(_ oldFP: String) -> Bool {
        let tokens = oldFP.split(separator: "|").map(String.init)
        guard tokens.contains("build=\(bundleBuildVersion)"),
              tokens.contains("baseline=\(DatabaseManager.shared.mainDBBaselineDate)") else {
            return false
        }
        for path in [DatabaseManager.writableDBPath] {
            let name = URL(fileURLWithPath: path).lastPathComponent
            let expected: String
            if let attrs = try? FileManager.default.attributesOfItem(atPath: path) {
                let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
                let mtime = Int64(((attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0) * 1000)
                expected = "\(name):\(size):\(mtime)"
            } else {
                expected = "\(name):missing"
            }
            guard tokens.contains(expected) else { return false }
        }
        return true
    }

    /// v3 旧缓存迁移：忽略 schema/build/baseline 差异，只要求主库语义指纹一致
    private static func legacyMainFingerprintMatchesCurrent(_ oldFP: String) -> Bool {
        guard let oldMain = parseFingerprint(oldFP)["main"],
              let curMain = parseFingerprint(computeDatasetFingerprint())["main"] else { return false }
        return !oldMain.isEmpty && oldMain == curMain
    }

    /// 当前各周期指标配置指纹
    static func currentConfigFingerprints(periods: [KlinePeriod] = KlinePeriod.allCases) -> [String: String] {
        var out: [String: String] = [:]
        for p in periods {
            out[p.rawValue] = KlineChartView.currentConfigFingerprint(period: p)
        }
        return out
    }

    // MARK: 校验 / 迁移 / 读档

    /// 校验并加载磁盘缓存。数据源变化（主库/增量库更新）才整体失效；
    /// 指标配置变化不再整库删除，由 `periodUpdatePlan` 按周期/part 做智能增量重写。
    @discardableResult
    func ensurePrepared() -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        if prepared { return cacheValid }
        prepared = true
        cacheValid = false
        excludeDirFromBackupIfNeeded()
        ensureDir()

        guard fm.fileExists(atPath: manifestURL.path) else { return false }
        do {
            let data = try Data(contentsOf: manifestURL)
            let probe = try Self.manifestDecoder.decode(ManifestVersionProbe.self, from: data)
            switch probe.schemaVersion {
            case 2, 3:
                // 旧版缓存（schema 2/3）→ 迁移为 v4 共享模板结构（不重算指标）
                let legacy = try Self.manifestDecoder.decode(LegacyManifest.self, from: data)
                guard migrateLegacy(manifest: legacy) else { return false }
                let migratedData = try Data(contentsOf: manifestURL)
                let newM = try Self.manifestDecoder.decode(Manifest.self, from: migratedData)
                return prepareManifest(newM, manifestBytes: migratedData.count)
            case Self.schemaVersion:
                let m = try Self.manifestDecoder.decode(Manifest.self, from: data)
                return prepareManifest(m, manifestBytes: data.count)
            default:
                invalidate(reason: "schemaVersion \(probe.schemaVersion) != \(Self.schemaVersion)")
                return false
            }
        } catch {
            invalidate(reason: "manifest 解析失败：\(error.localizedDescription)")
            return false
        }
    }

    private func readExact(handle: FileHandle, offset: Int64, length: Int) -> Data? {
        guard offset >= 0, length >= 0 else { return nil }
        do {
            try handle.seek(toOffset: UInt64(offset))
            var data = Data()
            data.reserveCapacity(length)
            while data.count < length {
                guard let chunk = try handle.read(upToCount: length - data.count), !chunk.isEmpty else {
                    return nil
                }
                data.append(chunk)
            }
            return data
        } catch {
            return nil
        }
    }

    /// 旧 schema 2/3 缓存一次性迁移到 v4：解码旧条目的完整曲线，用共享模板重新编码；
    /// 旧 manifest 的每条 configFingerprint/线定义不再重复写入。不重算任何指标。
    private func migrateLegacy(manifest legacy: LegacyManifest) -> Bool {
        let t0 = CFAbsoluteTimeGetCurrent()
        let oldPackURL = dirURL.appendingPathComponent(legacyPackName)
        if legacy.schemaVersion == 2 {
            guard fm.fileExists(atPath: oldPackURL.path) else {
                invalidate(reason: "旧版 pack.bin 缺失，无法迁移")
                return false
            }
            guard Self.legacyDatasetFingerprintMatchesCurrent(legacy.datasetFingerprint) else {
                invalidate(reason: "旧版缓存数据指纹已变化，放弃迁移并清理")
                return false
            }
        } else {
            guard let packs = legacy.packFiles, !packs.isEmpty else {
                invalidate(reason: "旧版 manifest 缺少 pack 文件映射")
                return false
            }
            guard Self.legacyMainFingerprintMatchesCurrent(legacy.datasetFingerprint) else {
                invalidate(reason: "旧版缓存主库指纹变化，放弃迁移并清理")
                return false
            }
            for (_, name) in packs {
                let url = dirURL.appendingPathComponent(name)
                guard fm.fileExists(atPath: url.path) else {
                    invalidate(reason: "旧版周期 pack 缺失：\(name)")
                    return false
                }
            }
        }

        func packageURL(for period: String) -> URL? {
            if legacy.schemaVersion == 2 { return oldPackURL }
            guard let name = legacy.packFiles?[period] else { return nil }
            return dirURL.appendingPathComponent(name)
        }

        var readers: [String: FileHandle] = [:]
        func reader(for url: URL) -> FileHandle? {
            if let existing = readers[url.path] { return existing }
            guard let h = try? FileHandle(forReadingFrom: url) else { return nil }
            readers[url.path] = h
            return h
        }
        func closeReaders() {
            for (_, h) in readers { try? h.close() }
            readers.removeAll()
        }

        // 1) 从最大条目（通常是最长历史标的的周线，含全部输出线）提取唯一共享模板
        guard let sample = legacy.entries.max(by: { $0.length < $1.length }),
              sample.length > 0,
              let sampleURL = packageURL(for: sample.period),
              let sampleReader = reader(for: sampleURL),
              let sampleBlob = readExact(handle: sampleReader, offset: sample.offset, length: sample.length),
              let sampleEntry = LegacyEntryDiskCodec.decode(sampleBlob) else {
            closeReaders()
            DebugLogger.shared.log("[IndicatorDiskCache] 旧版缓存迁移失败：无法解码模板样本条目")
            return false
        }
        let template = IndicatorTemplate(
            main: sampleEntry.mainCurves.map { IndicatorTemplateLine(line: $0) },
            subs: sampleEntry.subCurves.keys.sorted().map { slot in
                IndicatorTemplateSub(slot: slot,
                                     lines: (sampleEntry.subCurves[slot] ?? []).map { IndicatorTemplateLine(line: $0) })
            })

        // 2) 创建 v4 四个周期 pack 并逐条重写
        var writers: [KlinePeriod: (name: String, url: URL, handle: FileHandle, offset: Int64)] = [:]
        var createdFiles: [URL] = []
        func cleanup() {
            for (_, w) in writers { try? w.handle.close() }
            for url in createdFiles { try? fm.removeItem(at: url) }
            closeReaders()
        }
        for p in KlinePeriod.allCases {
            let name = "pack_\(p.folderName)_\(UUID().uuidString).bin"
            let url = dirURL.appendingPathComponent(name)
            guard fm.createFile(atPath: url.path, contents: nil),
                  let h = try? FileHandle(forWritingTo: url) else {
                cleanup()
                return false
            }
            createdFiles.append(url)
            writers[p] = (name, url, h, 0)
        }
        var newEntries: [EntryMeta] = []
        newEntries.reserveCapacity(legacy.entries.count)
        do {
            for old in legacy.entries {
                guard let p = KlinePeriod(rawValue: old.period), var w = writers[p] else { continue }
                guard old.length > 0, old.offset >= 0 else { continue }
                guard let url = packageURL(for: old.period),
                      let rd = reader(for: url),
                      let blob = readExact(handle: rd, offset: old.offset, length: old.length),
                      let oldEntry = LegacyEntryDiskCodec.decode(blob) else {
                    throw NSError(domain: "IndicatorDiskCache.migrate", code: 1,
                                  userInfo: [NSLocalizedDescriptionKey:
                                    "旧条目读取/解码失败 meta=\(old.metaId) period=\(old.period)"])
                }
                let newBlob = try EntryDiskCodec.encode(oldEntry, template: template)
                try w.handle.write(contentsOf: newBlob)
                let meta = EntryMeta(metaId: old.metaId, period: old.period,
                                     offset: w.offset, length: newBlob.count,
                                     coverageStart: old.coverageStart,
                                     coverageEnd: old.coverageEnd,
                                     bgCoverageEnd: old.bgCoverageEnd,
                                     prefetchDone: old.prefetchDone)
                newEntries.append(meta)
                w.offset += Int64(newBlob.count)
                writers[p] = w
            }
        } catch {
            cleanup()
            DebugLogger.shared.log("[IndicatorDiskCache] 旧版缓存迁移失败（重写条目）：\(error.localizedDescription)")
            return false
        }
        closeReaders()
        var packFiles: [String: String] = [:]
        for (p, w) in writers {
            try? w.handle.synchronize()
            try? w.handle.close()
            packFiles[p.rawValue] = w.name
        }
        let partFPs: [String: IndicatorConfigParts]?
        if let existing = legacy.partFingerprints {
            partFPs = existing
        } else {
            // schema 2：仅旧整条配置指纹与当前一致的周期写入 part 信息
            let currentFPs = Self.currentConfigFingerprints()
            var out: [String: IndicatorConfigParts] = [:]
            for p in KlinePeriod.allCases {
                if legacy.configFingerprints[p.rawValue] == currentFPs[p.rawValue] {
                    out[p.rawValue] = KlineChartView.currentConfigParts(period: p)
                }
            }
            partFPs = out
        }
        let oldBytes = legacy.entries.reduce(Int64(0)) { $0 + Int64($1.length) }
        let newManifest = Manifest(
            schemaVersion: Self.schemaVersion,
            datasetFingerprint: Self.computeDatasetFingerprint(),
            configFingerprints: legacy.configFingerprints,
            partFingerprints: partFPs,
            template: template,
            packFiles: packFiles,
            entries: newEntries,
            createdAt: legacy.createdAt,
            totalBytes: newEntries.reduce(0) { $0 + Int64($1.length) })
        do {
            let data = try Self.manifestEncoder.encode(newManifest)
            try data.write(to: manifestURL, options: .atomic)
            var oldNames = Set<String>()
            if let packs = legacy.packFiles { oldNames.formUnion(packs.values) }
            if legacy.schemaVersion == 2 { oldNames.insert(legacyPackName) }
            for name in oldNames {
                try? fm.removeItem(at: dirURL.appendingPathComponent(name))
            }
            let ms = (CFAbsoluteTimeGetCurrent() - t0) * 1000
            let msg = String(
                format: "[IndicatorDiskCache] 旧版缓存迁移 v%d→v4 完成：%d 条 · pack %.2fMB → %.2fMB · manifest %.2fMB · 耗时 %.0fms",
                legacy.schemaVersion, newEntries.count,
                Double(oldBytes) / 1048576.0, Double(newManifest.totalBytes) / 1048576.0,
                Double(data.count) / 1048576.0, ms)
            DebugLogger.shared.log(msg)
            Self.appendMetrics(msg)
            return true
        } catch {
            cleanup()
            DebugLogger.shared.log("[IndicatorDiskCache] 旧版缓存迁移失败（写 manifest）：\(error.localizedDescription)")
            return false
        }
    }

    private func prepareManifest(_ m: Manifest, manifestBytes: Int) -> Bool {
        var m = m
        let datasetFP = Self.computeDatasetFingerprint()
        var adoptedNewFingerprint = false
        if m.datasetFingerprint != datasetFP {
            if Self.legacyDatasetFingerprintMatchesCurrent(m.datasetFingerprint) {
                // 仅指纹格式升级（mtime 形式 → 语义形式），文件仍一致：免重算直接采用新指纹
                m.datasetFingerprint = datasetFP
                adoptedNewFingerprint = true
                let msg = "[IndicatorDiskCache] 数据集指纹升级为语义指纹（文件未变，复用现有缓存）"
                DebugLogger.shared.log(msg)
                Self.appendMetrics(msg)
            } else if Self.dataFingerprintMatches(local: datasetFP, remote: m.datasetFingerprint) {
                // 放宽校验：仅 build（App 构建号）/ baseline（首次安装日期）不同，主库与增量库数据一致 → 直接复用
                m.datasetFingerprint = datasetFP
                adoptedNewFingerprint = true
                let msg = "[IndicatorDiskCache] 数据集指纹仅 build/baseline 不同，按数据指纹匹配复用缓存（CNB 下发缓存可用）"
                DebugLogger.shared.log(msg)
                Self.appendMetrics(msg)
            } else {
                let detail = "数据指纹变化（主库/增量库行情内容更新）old=\(m.datasetFingerprint) new=\(datasetFP)"
                DebugLogger.shared.log("[IndicatorDiskCache] \(detail)")
                Self.appendMetrics("[IndicatorDiskCache] \(detail)")
                invalidate(reason: "数据指纹变化（主库/增量库更新）")
                return false
            }
        }
        guard let packFiles = m.packFiles, !packFiles.isEmpty else {
            invalidate(reason: "manifest 缺少 pack 文件映射")
            return false
        }
        var allIdx: [ChartCacheStore.CacheKey: EntryMeta] = [:]
        allIdx.reserveCapacity(m.entries.count)
        var maxEnd: [KlinePeriod: Int64] = [:]
        for meta in m.entries {
            guard let p = KlinePeriod(rawValue: meta.period) else { continue }
            allIdx[ChartCacheStore.CacheKey(metaId: meta.metaId, period: p)] = meta
            maxEnd[p] = max(maxEnd[p] ?? 0, meta.offset + Int64(meta.length))
        }
        var validPeriods: Set<KlinePeriod> = []
        var packBytes: Int64 = 0
        for p in KlinePeriod.allCases {
            guard let name = packFiles[p.rawValue] else { continue }
            let url = dirURL.appendingPathComponent(name)
            guard let size = ((try? fm.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.int64Value,
                  size >= (maxEnd[p] ?? 0) else {
                DebugLogger.shared.log("[IndicatorDiskCache] 周期 pack 缺失或不完整：\(p.rawValue)，该周期将重算")
                continue
            }
            validPeriods.insert(p)
            packBytes += size
        }
        index = allIdx.filter { validPeriods.contains($0.key.period) }
        packValidPeriods = validPeriods
        manifest = m
        cacheValid = !validPeriods.isEmpty

        // 步进快照索引（可选；缺失/损坏只禁用步进缓存，不影响完整曲线缓存）
        var newStepIndex: [ChartCacheStore.CacheKey: StepEntryMeta] = [:]
        var newStepValid: Set<KlinePeriod> = []
        var newStepFiles: [String: String] = [:]
        var newStepBytes: Int64 = 0
        stepBlockCache.removeAll()
        stepBlockOrder.removeAll()
        if let stepFiles = m.stepPackFiles, let stepEntries = m.stepEntries,
           !stepFiles.isEmpty, !stepEntries.isEmpty {
            var maxStepEnd: [KlinePeriod: Int64] = [:]
            newStepIndex.reserveCapacity(stepEntries.count)
            for se in stepEntries {
                guard let p = KlinePeriod(rawValue: se.period), p != .weekly else { continue }
                newStepIndex[ChartCacheStore.CacheKey(metaId: se.metaId, period: p)] = se
                maxStepEnd[p] = max(maxStepEnd[p] ?? 0, se.offset + Int64(se.length))
            }
            for p in KlinePeriod.allCases where p != .weekly {
                guard let name = stepFiles[p.rawValue] else { continue }
                let url = dirURL.appendingPathComponent(name)
                guard let size = ((try? fm.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.int64Value,
                      size >= (maxStepEnd[p] ?? 0) else {
                    DebugLogger.shared.log("[IndicatorDiskCache] 步进 pack 缺失或不完整：\(p.rawValue)，该周期 as-of 回退实时求值")
                    continue
                }
                newStepValid.insert(p)
                newStepFiles[p.rawValue] = name
                newStepBytes += size
            }
        }
        stepIndex = newStepIndex.filter { newStepValid.contains($0.key.period) }
        stepValidPeriods = newStepValid
        stepPackFiles = newStepFiles
        stepPackBytes = newStepBytes
        let msg = String(
            format: "[IndicatorDiskCache] 命中沙盒磁盘缓存：%d 条 · pack=%.1fMB · manifest=%.2fMB · 周期=%@ · dataset=%@",
            index.count, Double(packBytes) / 1024.0 / 1024.0, Double(manifestBytes) / 1024.0 / 1024.0,
            KlinePeriod.allCases.filter { validPeriods.contains($0) }.map(\.rawValue).joined(separator: "/"),
            datasetFP)
        DebugLogger.shared.log(msg)
        Self.appendMetrics(msg)
        if newStepValid.isEmpty {
            let stepMsg = "[IndicatorDiskCache] 步进快照不可用（旧缓存或缺失），as-of 将回退实时求值"
            DebugLogger.shared.log(stepMsg)
            Self.appendMetrics(stepMsg)
        } else {
            let stepMsg = String(
                format: "[IndicatorDiskCache] 步进快照就绪：%d 块 · pack=%.1fMB · 周期=%@",
                stepIndex.count, Double(newStepBytes) / 1024.0 / 1024.0,
                KlinePeriod.allCases.filter { newStepValid.contains($0) }.map(\.rawValue).joined(separator: "/"))
            DebugLogger.shared.log(stepMsg)
            Self.appendMetrics(stepMsg)
            // 抽样解码一个步进块，校验格式/文件未损坏；失败只禁用步进缓存，不影响完整曲线缓存
            if let sample = stepIndex.values.first,
               let p = KlinePeriod(rawValue: sample.period),
               let name = newStepFiles[p.rawValue],
               let slice = readSlice(fileName: name, offset: sample.offset, length: sample.length),
               let block = decodeStepBlock(slice, template: m.template) {
                let okMsg = "[IndicatorDiskCache] 步进快照抽样解码通过：meta=\(sample.metaId) period=\(p.rawValue) 快照=\(block.dates.count) 线数=\(block.lineCount)"
                DebugLogger.shared.log(okMsg)
                Self.appendMetrics(okMsg)
            } else {
                stepIndex = [:]
                stepValidPeriods = []
                stepPackFiles = [:]
                stepPackBytes = 0
                let badMsg = "[IndicatorDiskCache] 步进快照抽样解码失败，禁用步进缓存（as-of 回退实时求值）"
                DebugLogger.shared.log(badMsg)
                Self.appendMetrics(badMsg)
            }
        }

        // 抽样解码验证（任取一条可读条目，校验编码版本/文件未损坏）
        if let sample = index.values.first,
           let p = KlinePeriod(rawValue: sample.period) {
            let t0 = CFAbsoluteTimeGetCurrent()
            if let entry = decodeEntry(meta: sample, period: p) {
                let ms = (CFAbsoluteTimeGetCurrent() - t0) * 1000
                let mainLines = entry.mainCurves.count
                let subLines = entry.subCurves.values.reduce(0) { $0 + $1.count }
                let sampleMsg = String(
                    format: "[IndicatorDiskCache] 抽样解码通过：meta=%d period=%@ 主图%d线 副图%d线 读取+解码=%.1fms",
                    sample.metaId, p.rawValue, mainLines, subLines, ms)
                DebugLogger.shared.log(sampleMsg)
                Self.appendMetrics(sampleMsg)
            } else {
                invalidate(reason: "抽样解码失败")
                return false
            }
        }
        if adoptedNewFingerprint, cacheValid {
            if let data = try? Self.manifestEncoder.encode(m) {
                try? data.write(to: manifestURL, options: .atomic)
            }
        }
        return cacheValid
    }

    /// 读取磁盘缓存 manifest 记录的各周期指标配置（主图+3 副图 part 串，含指标选择与公式/参数）。
    /// 用于「一键恢复到当前指标缓存的配置」；nil = 缓存未就绪 / 该周期无效 / manifest 无配置信息。
    func cachedConfigParts(for period: KlinePeriod) -> IndicatorConfigParts? {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard ensurePrepared(), cacheValid, packValidPeriods.contains(period),
              let parts = manifest?.partFingerprints?[period.rawValue],
              parts.subs.count == 3 else { return nil }
        return parts
    }

    /// 按需读取单条缓存并发码（同步、切片读；仅 main 线程调用）。
    /// 支持 part 级复用：整条指纹不匹配时，仍加载 part 指纹匹配的部分（主图 / 副图槽位各自判定），
    /// 不匹配的 part 在 Entry 中留空指纹，由上层只重算缺失 part。
    func loadEntry(metaId: Int, period: KlinePeriod, currentParts: IndicatorConfigParts) -> ChartCacheStore.Entry? {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard ensurePrepared(), cacheValid, packValidPeriods.contains(period) else { return nil }
        let key = ChartCacheStore.CacheKey(metaId: metaId, period: period)
        guard let meta = index[key] else { return nil }
        // 缓存对应的 part 配置指纹：优先 manifest.partFingerprints（schema v3），
        // 旧缓存缺少 part 信息时只有整条指纹匹配才可复用
        let storedParts: IndicatorConfigParts
        if let parts = manifest?.partFingerprints?[period.rawValue], parts.subs.count == 3 {
            storedParts = parts
        } else if manifest?.configFingerprints[period.rawValue] == currentParts.fullFingerprint {
            storedParts = currentParts
        } else {
            return nil
        }
        let mainMatches = storedParts.main == currentParts.main
        var subMatches: [Bool] = []
        for i in 0..<3 {
            let cur = i < currentParts.subs.count ? currentParts.subs[i] : ""
            let old = i < storedParts.subs.count ? storedParts.subs[i] : ""
            subMatches.append(cur == old)
        }
        guard mainMatches || subMatches.contains(true) else { return nil }
        guard let entry = decodeEntry(meta: meta, period: period) else { return nil }
        // 匹配的 part 保留指纹并标 ready（可复用曲线）；不匹配的 part 清空曲线（待重算）
        entry.mainFingerprint = mainMatches ? storedParts.main : ""
        entry.mainReady = mainMatches
        if !mainMatches {
            entry.mainCurves = []
            entry.mainCache = MainIndicatorCache()
        }
        entry.subFingerprints = ["", "", ""]
        entry.subReady = [false, false, false]
        for i in 0..<3 {
            if subMatches[i] {
                entry.subFingerprints[i] = storedParts.subs[i]
                entry.subReady[i] = true
            } else {
                entry.subCurves[i] = nil
            }
        }
        entry.configFingerprint = storedParts.fullFingerprint
        if !mainMatches || subMatches.contains(false) {
            // 仅部分 part 可复用：完成标记/覆盖进度归零，由上层只重算缺失 part
            entry.prefetchDone = false
            entry.bgCoverageEnd = 0
            entry.coverageStart = 0
            entry.coverageEnd = -1
        }
        return entry
    }

    private func decodeEntry(meta: EntryMeta, period: KlinePeriod) -> ChartCacheStore.Entry? {
        guard let template = manifest?.template,
              let fileName = manifest?.packFiles?[period.rawValue],
              let slice = readSlice(fileName: fileName, offset: meta.offset, length: meta.length),
              let entry = EntryDiskCodec.decode(slice, template: template) else { return nil }
        entry.coverageStart = meta.coverageStart
        entry.coverageEnd = meta.coverageEnd
        entry.bgCoverageEnd = meta.bgCoverageEnd
        entry.prefetchDone = meta.prefetchDone
        entry.configFingerprint = manifest?.configFingerprints[period.rawValue]
            ?? manifest?.partFingerprints?[period.rawValue]?.fullFingerprint ?? ""
        entry.isPrefetching = false
        return entry
    }

    // MARK: 步进快照读取（月/季/年周步 + 月/季日期）

    /// 当前缓存内步进快照是否对应当前指标配置（part 级一致）
    func stepCacheMatches(period: KlinePeriod, currentParts: IndicatorConfigParts) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard ensurePrepared(), cacheValid, stepValidPeriods.contains(period) else { return false }
        if let parts = manifest?.partFingerprints?[period.rawValue], parts.subs.count == 3 {
            return parts == currentParts
        }
        return manifest?.configFingerprints[period.rawValue] == currentParts.fullFingerprint
    }

    /// 某标的该目标周期是否存在可用步进快照块（用于跳过训练态后续日期的 Python 预取）
    func hasStepCache(metaId: Int, period: KlinePeriod) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard ensurePrepared(), cacheValid, stepValidPeriods.contains(period) else { return false }
        return stepIndex[ChartCacheStore.CacheKey(metaId: metaId, period: period)] != nil
    }

    /// 后台预热单个 `(标的, 目标周期)` 的步进快照块：避免第一次光标联动时在主线程同步读盘/解码。
    /// 读盘与解码在锁外完成，仅索引/模板快照和最终入 LRU 时短暂加锁。
    func preloadStepBlock(metaId: Int, period: KlinePeriod) {
        guard period != .weekly else { return }
        let bkey = StepBlockKey(metaId: metaId, periodRaw: period.rawValue)
        let key = ChartCacheStore.CacheKey(metaId: metaId, period: period)
        stateLock.lock()
        if stepBlockCache[bkey] != nil {
            stateLock.unlock()
            return
        }
        stateLock.unlock()
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self else { return }
            self.stateLock.lock()
            if self.stepBlockCache[bkey] != nil {
                self.stateLock.unlock()
                return
            }
            guard self.ensurePrepared(), self.cacheValid, self.stepValidPeriods.contains(period),
                  let meta = self.stepIndex[key], let template = self.manifest?.template,
                  let fileName = self.stepPackFiles[period.rawValue] else {
                self.stateLock.unlock()
                return
            }
            let offset = meta.offset
            let length = meta.length
            self.stateLock.unlock()
            guard let slice = self.readSlice(fileName: fileName, offset: offset, length: length),
                  let block = self.decodeStepBlock(slice, template: template) else { return }
            self.stateLock.lock()
            defer { self.stateLock.unlock() }
            guard self.cacheValid, self.stepValidPeriods.contains(period), self.stepIndex[key] != nil else { return }
            if self.stepBlockCache[bkey] == nil {
                self.stepBlockOrder.append(bkey)
                while self.stepBlockOrder.count > self.stepBlockLimit, let old = self.stepBlockOrder.first {
                    self.stepBlockOrder.removeFirst()
                    self.stepBlockCache[old] = nil
                }
            }
            self.stepBlockCache[bkey] = block
        }
    }

    /// 读取某标的某目标周期在指定日期（精确匹配）的步进快照；缺失返回 nil（调用方回退实时求值）。
    func stepSnapshot(metaId: Int, period: KlinePeriod, date: Int) -> StepSnapshot? {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard ensurePrepared(), cacheValid, stepValidPeriods.contains(period) else { return nil }
        let key = ChartCacheStore.CacheKey(metaId: metaId, period: period)
        guard let meta = stepIndex[key], let template = manifest?.template else { return nil }
        let bkey = StepBlockKey(metaId: metaId, periodRaw: period.rawValue)
        if let block = stepBlockCache[bkey] {
            return makeStepSnapshot(block, date: date, template: template)
        }
        guard let fileName = stepPackFiles[period.rawValue],
              let slice = readSlice(fileName: fileName, offset: meta.offset, length: meta.length),
              let block = decodeStepBlock(slice, template: template) else { return nil }
        if stepBlockCache[bkey] == nil {
            stepBlockOrder.append(bkey)
            while stepBlockOrder.count > stepBlockLimit, let old = stepBlockOrder.first {
                stepBlockOrder.removeFirst()
                stepBlockCache[old] = nil
            }
        }
        stepBlockCache[bkey] = block
        return makeStepSnapshot(block, date: date, template: template)
    }

    private func decodeStepBlock(_ data: Data, template: IndicatorTemplate) -> StepBlock? {
        var r = ByteReader(data: data)
        guard let ver = r.readInt32(), ver == 1,
              let count32 = r.readInt32(), count32 > 0 else { return nil }
        let count = Int(count32)
        guard count <= data.count / 4 else { return nil }
        var masks: [UInt32] = []
        masks.reserveCapacity(4)
        for _ in 0..<4 {
            guard let m = r.readUInt32() else { return nil }
            masks.append(m)
        }
        let subs = template.subs.sorted { $0.slot < $1.slot }
        guard subs.count == 3 else { return nil }
        let limits = [template.main.count, subs[0].lines.count, subs[1].lines.count, subs[2].lines.count]
        var lineCount = 0
        for i in 0..<4 {
            let limit = limits[i]
            let validMask: UInt32 = limit >= 32 ? UInt32.max : (limit <= 0 ? 0 : ((UInt32(1) << UInt32(limit)) - 1))
            guard (masks[i] & ~validMask) == 0 else { return nil }
            lineCount += masks[i].nonzeroBitCount
        }
        guard lineCount > 0 else { return nil }
        var dates: [Int] = []
        dates.reserveCapacity(count)
        for _ in 0..<count {
            guard let d = r.readInt32() else { return nil }
            dates.append(Int(d))
        }
        guard let values = r.readRawDoubles(count: count * lineCount), r.offset == data.count else {
            return nil
        }
        return StepBlock(dates: dates, masks: masks, values: values, lineCount: lineCount)
    }

    private func makeStepSnapshot(_ block: StepBlock, date: Int, template: IndicatorTemplate) -> StepSnapshot? {
        var lo = 0
        var hi = block.dates.count - 1
        var found: Int? = nil
        while lo <= hi {
            let mid = (lo + hi) / 2
            let d = block.dates[mid]
            if d == date { found = mid; break }
            if d < date { lo = mid + 1 } else { hi = mid - 1 }
        }
        guard let idx = found else { return nil }
        let subs = template.subs.sorted { $0.slot < $1.slot }
        var off = idx * block.lineCount
        let mainCount = block.masks[0].nonzeroBitCount
        guard off + mainCount <= block.values.count else { return nil }
        let main = Array(block.values[off..<(off + mainCount)])
        off += mainCount
        var subMap: [Int: [Double]] = [:]
        for (gi, sub) in subs.enumerated() {
            let c = block.masks[gi + 1].nonzeroBitCount
            guard off + c <= block.values.count else { return nil }
            subMap[sub.slot] = Array(block.values[off..<(off + c)])
            off += c
        }
        return StepSnapshot(main: main, subs: subMap)
    }

    private func readSlice(fileName: String, offset: Int64, length: Int) -> Data? {
        guard length > 0 else { return nil }
        let url = dirURL.appendingPathComponent(fileName)
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        do {
            try handle.seek(toOffset: UInt64(offset))
            guard let data = try handle.read(upToCount: length), data.count == length else {
                return nil
            }
            return data
        } catch {
            return nil
        }
    }

    /// 清空磁盘缓存（数据源整体变化 / 显式清理时调用）
    func clearAll() {
        stateLock.lock()
        defer { stateLock.unlock() }
        index = [:]
        manifest = nil
        packValidPeriods = []
        cacheValid = false
        prepared = false
        stepIndex = [:]
        stepValidPeriods = []
        stepPackFiles = [:]
        stepPackBytes = 0
        stepBlockCache.removeAll()
        stepBlockOrder.removeAll()
        try? fm.removeItem(at: manifestURL)
        if let files = try? fm.contentsOfDirectory(atPath: dirURL.path) {
            for f in files where f.hasSuffix(".bin") {
                try? fm.removeItem(at: dirURL.appendingPathComponent(f))
            }
        }
    }

    /// 性能指标日志同样记录磁盘缓存命中/抽样解码信息（不依赖调试日志开关）
    private static func appendMetrics(_ message: String) {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "HH:mm:ss.SSS"
        let line = "\(f.string(from: Date())) \(message)\n"
        guard let data = line.data(using: .utf8) else { return }
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let url = docs.appendingPathComponent("full_warmup_metrics.log")
        if FileManager.default.fileExists(atPath: url.path) {
            if let handle = try? FileHandle(forWritingTo: url) {
                defer { try? handle.close() }
                handle.seekToEndOfFile()
                handle.write(data)
            }
        } else {
            try? data.write(to: url, options: .atomic)
        }
    }

    private func invalidate(reason: String) {
        let msg = "[IndicatorDiskCache] 缓存失效：\(reason)，删除旧缓存"
        DebugLogger.shared.log(msg)
        Self.appendMetrics(msg)
        clearAll()
        prepared = true
        cacheValid = false
    }

    // MARK: 统计

    /// 外部（CNB 下载）替换 Documents/IndicatorCache 目录后调用：清空内存索引并重新加载磁盘 manifest。
    @discardableResult
    func reloadAfterExternalReplace() -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        prepared = false
        cacheValid = false
        index = [:]
        manifest = nil
        packValidPeriods = []
        stepIndex = [:]
        stepValidPeriods = []
        stepPackFiles = [:]
        stepPackBytes = 0
        stepBlockCache.removeAll()
        stepBlockOrder.removeAll()
        return ensurePrepared()
    }

    var storedEntryCount: Int {
        stateLock.lock()
        defer { stateLock.unlock() }
        return index.count
    }

    /// 当前各周期 pack 名称（诊断/测试用）
    var packFileNames: [String: String] {
        stateLock.lock()
        defer { stateLock.unlock() }
        return manifest?.packFiles ?? [:]
    }

    // MARK: 本地缓存日期（供 CNB 主库/缓存日期对照）

    /// 读取本地 IndicatorCache/manifest.json 的生成时间（createdAt）。
    /// 不同生成端（App / macOS CLI）的 JSON 字段顺序不同，createdAt 不一定在尾部 4KB，
    /// 因此改为直接读完整 manifest 搜索（16MB 读取一次，频率很低）。
    static func readLocalCacheCreatedAt() -> Date? {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let url = docs.appendingPathComponent("IndicatorCache", isDirectory: true)
            .appendingPathComponent("manifest.json")
        guard let data = try? Data(contentsOf: url),
              let text = String(data: data, encoding: .utf8) else { return nil }
        guard let r = text.range(of: #""createdAt"\s*:\s*([0-9]+(?:\.[0-9]+)?)"#,
                                 options: .regularExpression) else { return nil }
        let token = String(text[r])
        guard let numStr = token.split(separator: ":").last else { return nil }
        guard let ts = Double(numStr.trimmingCharacters(in: .whitespacesAndNewlines)) else { return nil }
        return Date(timeIntervalSince1970: ts)
    }
}
