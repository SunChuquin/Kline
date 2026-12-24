//
//  IndicatorDiskCache.swift
//  Kline
//
//  全市场全周期指标缓存落盘：把 ChartCacheStore.Entry 以紧凑二进制打包写入沙盒
//  Documents/IndicatorCache/pack.bin，并配套 manifest.json 记录数据集指纹、各周期指标配置指纹
//  与每条记录的偏移/长度。主库或增量库变化（文件指纹变化）或指标配置变化时整体失效重算；
//  平时冷启动直接复用（只校验 manifest，不重算），打开图表时按 (metaID, period) 随机读取单条缓存。
//
//  设计要点：
//  - 不把 1GB+ 曲线全量常驻内存：读档按需从 pack 读切片，ChartCacheStore 只保留小 LRU；
//  - 全量预热时逐条计算->逐条落盘->不保留内存条目，峰值内存远低于纯内存方案；
//  - 二进制格式（小端）紧凑存储 Double 数组；颜色按亮/暗两套 RGBA 保存，恢复为动态 UIColor；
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
        let count = Int(count32)
        let byteCount = count * MemoryLayout<Double>.size
        guard offset + byteCount <= data.count else { return nil }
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

// MARK: - Entry 二进制编解码

private enum EntryDiskCodec {
    static let blobVersion: Int32 = 1

    static func encode(_ entry: ChartCacheStore.Entry) -> Data {
        var w = ByteWriter()
        w.writeInt32(blobVersion)
        w.writeInt32(Int32(entry.coverageStart))
        w.writeInt32(Int32(entry.coverageEnd))
        w.writeInt32(Int32(entry.bgCoverageEnd))
        w.writeBool(entry.prefetchDone)
        w.writeString(entry.configFingerprint)

        w.writeInt32(Int32(entry.mainCurves.count))
        for line in entry.mainCurves { writeLine(line, to: &w) }

        let subKeys = entry.subCurves.keys.sorted()
        w.writeInt32(Int32(subKeys.count))
        for key in subKeys {
            let lines = entry.subCurves[key] ?? []
            w.writeInt32(Int32(key))
            w.writeInt32(Int32(lines.count))
            for line in lines { writeLine(line, to: &w) }
        }
        return w.data
    }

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

    private static func writeLine(_ line: IndicatorLine, to w: inout ByteWriter) {
        w.writeString(line.name)
        w.writeDoubles(line.values)

        let color = DiskColorCodec.encode(line.color)
        color.light.write(to: &w)
        color.dark.write(to: &w)

        w.writeString(line.style.rawValue)
        w.writeDouble(line.lineWidth)
        w.writeBool(line.hideValue)
        w.writeByte(BarColorCodec.raw(line.barColor))

        if let markers = line.markerColors {
            w.writeBool(true)
            w.writeInt32(Int32(markers.count))
            for c in markers {
                let pair = DiskColorCodec.encode(c)
                pair.light.write(to: &w)
                pair.dark.write(to: &w)
            }
        } else {
            w.writeBool(false)
        }

        if let v2 = line.values2 {
            w.writeBool(true)
            w.writeDoubles(v2)
        } else {
            w.writeBool(false)
        }

        w.writeDouble(line.stickWidth)
        w.writeBool(line.breakOnNaN)

        if let keys = line.keyIndices {
            w.writeBool(true)
            w.writeInts(keys)
        } else {
            w.writeBool(false)
        }

        if let ck = line.chanKind {
            w.writeBool(true)
            w.writeString(ck)
        } else {
            w.writeBool(false)
        }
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
        var chanKind: String? = nil
        if hasChan {
            guard let ck = r.readString() else { return nil }
            chanKind = ck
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
                             keyIndices: keyIndices,
                             chanKind: chanKind)
    }
}

// MARK: - 磁盘缓存管理

final class IndicatorDiskCache {
    static let shared = IndicatorDiskCache()

    static let schemaVersion = 1

    struct EntryMeta: Codable {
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

    private struct Manifest: Codable {
        var schemaVersion: Int
        var datasetFingerprint: String
        var configFingerprints: [String: String]
        var entries: [EntryMeta]
        var createdAt: Double
        var totalBytes: Int64
    }

    private let fm = FileManager.default
    private let dirName = "IndicatorCache"
    private let packName = "pack.bin"
    private let manifestName = "manifest.json"

    /// 校验后的磁盘索引（metaID+period → 切片元信息）
    private var index: [ChartCacheStore.CacheKey: EntryMeta] = [:]
    private var prepared = false
    private var cacheValid = false

    /// 全量预热写入状态
    private var writerHandle: FileHandle?
    private var writing = false
    private var writerMetas: [EntryMeta] = []
    private var writerTotalBytes: Int64 = 0
    private var writerDatasetFP = ""
    private var writerConfigFPs: [String: String] = [:]
    private var writerCreatedAt: Double = 0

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

    private var packURL: URL { dirURL.appendingPathComponent(packName) }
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

    /// 数据指纹：主库 / 增量库文件大小+mtime + 主库基线日期 + 缓存格式/包版本
    static func computeDatasetFingerprint() -> String {
        var parts: [String] = []
        parts.append("schema=\(schemaVersion)")
        let version = (Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String) ?? "-"
        parts.append("build=\(version)")
        parts.append("baseline=\(DatabaseManager.shared.mainDBBaselineDate)")
        for path in [DatabaseManager.writableDBPath, LiveDataStore.writableDBPath] {
            let name = URL(fileURLWithPath: path).lastPathComponent
            if let attrs = try? FileManager.default.attributesOfItem(atPath: path) {
                let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
                let mtime = Int64(((attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0) * 1000)
                parts.append("\(name):\(size):\(mtime)")
            } else {
                parts.append("\(name):missing")
            }
        }
        return parts.joined(separator: "|")
    }

    /// 当前各周期指标配置指纹
    static func currentConfigFingerprints(periods: [KlinePeriod] = KlinePeriod.allCases) -> [String: String] {
        var out: [String: String] = [:]
        for p in periods {
            out[p.rawValue] = KlineChartView.currentConfigFingerprint(period: p)
        }
        return out
    }

    // MARK: 校验 / 读档

    /// 校验磁盘 manifest 是否与当前数据/配置匹配；不匹配则清掉旧缓存并返回 false
    @discardableResult
    func ensurePrepared() -> Bool {
        if prepared { return cacheValid }
        prepared = true
        cacheValid = false
        guard !writing else { return false }
        excludeDirFromBackupIfNeeded()

        guard fm.fileExists(atPath: manifestURL.path), fm.fileExists(atPath: packURL.path) else {
            return false
        }
        let datasetFP = Self.computeDatasetFingerprint()
        let configFPs = Self.currentConfigFingerprints()
        do {
            let data = try Data(contentsOf: manifestURL)
            let manifest = try Self.manifestDecoder.decode(Manifest.self, from: data)
            guard manifest.schemaVersion == Self.schemaVersion else {
                invalidate(reason: "schemaVersion \(manifest.schemaVersion) != \(Self.schemaVersion)")
                return false
            }
            guard manifest.datasetFingerprint == datasetFP else {
                invalidate(reason: "数据指纹变化（主库/增量库更新）")
                return false
            }
            guard manifest.configFingerprints == configFPs else {
                invalidate(reason: "指标配置指纹变化")
                return false
            }
            let packSize = ((try? fm.attributesOfItem(atPath: packURL.path))?[.size] as? NSNumber)?.int64Value ?? 0
            guard packSize >= manifest.totalBytes else {
                invalidate(reason: "pack 文件不完整")
                return false
            }
            var idx: [ChartCacheStore.CacheKey: EntryMeta] = [:]
            idx.reserveCapacity(manifest.entries.count)
            for meta in manifest.entries {
                guard let period = KlinePeriod(rawValue: meta.period) else { continue }
                idx[ChartCacheStore.CacheKey(metaId: meta.metaId, period: period)] = meta
            }
            index = idx
            cacheValid = true
            let hitMsg = String(
                format: "[IndicatorDiskCache] 命中沙盒磁盘缓存：%d 条 · pack=%.1fMB · manifest=%.2fMB · dataset=%@",
                idx.count, Double(packSize) / 1024.0 / 1024.0,
                Double(data.count) / 1024.0 / 1024.0, datasetFP)
            DebugLogger.shared.log(hitMsg)
            Self.appendMetrics(hitMsg)

            // 抽样解码验证（防止 pack 损坏或编码版本不一致）：校验不通过则整体失效重算
            if let sample = idx.values.first,
               let p = KlinePeriod(rawValue: sample.period),
               let fp = configFPs[sample.period] {
                let t0 = CFAbsoluteTimeGetCurrent()
                if let entry = loadEntry(metaId: sample.metaId, period: p, currentFingerprint: fp) {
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
            return true
        } catch {
            invalidate(reason: "manifest 解析失败：\(error.localizedDescription)")
            return false
        }
    }

    /// 是否已有覆盖「给定标的 × 给定周期」的完整磁盘缓存
    func hasCompleteCache(for metas: [MetaItem], periods: [KlinePeriod],
                          expectedConfigFingerprints: [String: String]) -> Bool {
        guard ensurePrepared() else { return false }
        let expectedCount = metas.count * periods.count
        guard index.count == expectedCount else {
            DebugLogger.shared.log("[IndicatorDiskCache] 磁盘缓存条目不完整：\(index.count)/\(expectedCount)，将重算")
            return false
        }
        for meta in metas {
            for period in periods {
                guard let entry = index[ChartCacheStore.CacheKey(metaId: meta.id, period: period)] else {
                    DebugLogger.shared.log("[IndicatorDiskCache] 磁盘缓存缺少 meta=\(meta.code) period=\(period.rawValue)，将重算")
                    return false
                }
                if entry.configFingerprint != expectedConfigFingerprints[period.rawValue] {
                    DebugLogger.shared.log("[IndicatorDiskCache] 单条配置指纹不匹配 meta=\(meta.code) period=\(period.rawValue)，将重算")
                    return false
                }
            }
        }
        return true
    }

    /// 按需读取单条缓存并发码（同步、切片读；仅 main 线程调用）
    func loadEntry(metaId: Int, period: KlinePeriod, currentFingerprint: String) -> ChartCacheStore.Entry? {
        guard ensurePrepared(), cacheValid, !writing else { return nil }
        let key = ChartCacheStore.CacheKey(metaId: metaId, period: period)
        guard let meta = index[key], meta.configFingerprint == currentFingerprint else { return nil }
        guard let slice = readSlice(offset: meta.offset, length: meta.length),
              let entry = EntryDiskCodec.decode(slice) else { return nil }
        // manifest 元信息覆盖 blob 内字段，保证一致
        entry.coverageStart = meta.coverageStart
        entry.coverageEnd = meta.coverageEnd
        entry.bgCoverageEnd = meta.bgCoverageEnd
        entry.prefetchDone = meta.prefetchDone
        entry.configFingerprint = meta.configFingerprint
        entry.isPrefetching = false
        return entry
    }

    private func readSlice(offset: Int64, length: Int) -> Data? {
        guard length > 0 else { return nil }
        guard let handle = try? FileHandle(forReadingFrom: packURL) else { return nil }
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

    // MARK: 全量预热写入

    func beginWarmup(datasetFingerprint: String, configFingerprints: [String: String]) -> Bool {
        ensureDir()
        // 清理上一轮旧缓存
        try? fm.removeItem(atPath: manifestURL.path)
        do {
            try Data().write(to: packURL, options: .atomic)
            let handle = try FileHandle(forWritingTo: packURL)
            try handle.seekToEnd()
            writerHandle = handle
        } catch {
            DebugLogger.shared.log("[IndicatorDiskCache] 预热创建 pack 失败：\(error.localizedDescription)")
            return false
        }
        writerMetas = []
        writerTotalBytes = 0
        writerDatasetFP = datasetFingerprint
        writerConfigFPs = configFingerprints
        writerCreatedAt = Date().timeIntervalSince1970
        writing = true
        prepared = true
        cacheValid = false
        index = [:]
        return true
    }

    @discardableResult
    func appendEntry(_ entry: ChartCacheStore.Entry, metaId: Int, period: KlinePeriod) -> Bool {
        guard writing, let handle = writerHandle else { return false }
        let blob = EntryDiskCodec.encode(entry)
        let offset = writerTotalBytes
        do {
            try handle.write(contentsOf: blob)
        } catch {
            DebugLogger.shared.log("[IndicatorDiskCache] 写入 pack 失败 meta=\(metaId) period=\(period.rawValue)：\(error.localizedDescription)")
            return false
        }
        let meta = EntryMeta(metaId: metaId,
                             period: period.rawValue,
                             offset: offset,
                             length: blob.count,
                             coverageStart: entry.coverageStart,
                             coverageEnd: entry.coverageEnd,
                             bgCoverageEnd: entry.bgCoverageEnd,
                             prefetchDone: entry.prefetchDone,
                             configFingerprint: entry.configFingerprint)
        writerMetas.append(meta)
        writerTotalBytes += Int64(blob.count)
        return true
    }

    @discardableResult
    func finishWarmup() -> Bool {
        guard writing else { return false }
        if let handle = writerHandle {
            try? handle.synchronize()
            try? handle.close()
        }
        writerHandle = nil
        writing = false

        let manifest = Manifest(schemaVersion: Self.schemaVersion,
                                datasetFingerprint: writerDatasetFP,
                                configFingerprints: writerConfigFPs,
                                entries: writerMetas,
                                createdAt: writerCreatedAt,
                                totalBytes: writerTotalBytes)
        do {
            let data = try Self.manifestEncoder.encode(manifest)
            try data.write(to: manifestURL, options: .atomic)
            var idx: [ChartCacheStore.CacheKey: EntryMeta] = [:]
            idx.reserveCapacity(writerMetas.count)
            for meta in writerMetas {
                if let p = KlinePeriod(rawValue: meta.period) {
                    idx[ChartCacheStore.CacheKey(metaId: meta.metaId, period: p)] = meta
                }
            }
            index = idx
            cacheValid = true
            prepared = true
            DebugLogger.shared.log(String(
                format: "[IndicatorDiskCache] 落盘完成：%d 条 · pack=%.1fMB · manifest=%.2fMB",
                idx.count,
                Double(writerTotalBytes) / 1024.0 / 1024.0,
                Double(data.count) / 1024.0 / 1024.0))
            writerMetas = []
            return true
        } catch {
            DebugLogger.shared.log("[IndicatorDiskCache] 写 manifest 失败：\(error.localizedDescription)")
            cancelWarmup()
            return false
        }
    }

    func cancelWarmup() {
        if let handle = writerHandle {
            try? handle.close()
        }
        writerHandle = nil
        writing = false
        writerMetas = []
        writerTotalBytes = 0
        try? fm.removeItem(atPath: packURL.path)
        try? fm.removeItem(atPath: manifestURL.path)
        index = [:]
        cacheValid = false
        prepared = true
    }

    /// 清空磁盘缓存（数据/配置失效时调用）
    func clearAll() {
        if writing || writerHandle != nil {
            try? writerHandle?.close()
        }
        writerHandle = nil
        writing = false
        writerMetas = []
        writerTotalBytes = 0
        index = [:]
        cacheValid = false
        prepared = false
        try? fm.removeItem(atPath: packURL.path)
        try? fm.removeItem(atPath: manifestURL.path)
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
        DebugLogger.shared.log("[IndicatorDiskCache] 缓存失效：\(reason)，删除旧缓存")
        clearAll()
        prepared = true
        cacheValid = false
    }

    // MARK: 统计

    var storedEntryCount: Int {
        writing ? writerMetas.count : index.count
    }
}
