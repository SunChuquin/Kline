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

/// 单周期的缓存更新计划
enum IndicatorPeriodUpdate: Equatable {
    case clean
    case partial(IndicatorChangedParts)
    case full

    var changedParts: IndicatorChangedParts {
        switch self {
        case .clean: return IndicatorChangedParts()
        case .partial(let c): return c
        case .full: return IndicatorChangedParts(main: true, subs: [0, 1, 2])
        }
    }
}

// MARK: - 磁盘缓存管理

/// 磁盘缓存 v3：按周期分 4 个独立 pack 文件（每周/月/季/年各一份），
/// manifest 仍保持每条 (metaID, period) 一个索引条目（条目数不变，启动解析开销不增长）。
/// 指标配置变更时只重写受影响周期的 pack 文件：
/// - 未变更的周期文件原样保留；
/// - 变更周期内按 part（主图 / 副图0/1/2）复用旧条目中未变更的曲线，只计算变更 part，
///   再写出新 pack 文件并原子切换 manifest，旧文件删除，磁盘占用不膨胀。
final class IndicatorDiskCache {
    static let shared = IndicatorDiskCache()

    static let schemaVersion = 3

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
        /// 周期 rawValue → 该周期 4 个 part 的指纹（旧 schema 2 无此字段）
        var partFingerprints: [String: IndicatorConfigParts]? = nil
        /// 周期 rawValue → 该周期 pack 文件名（旧 schema 2 无此字段，单文件 pack.bin）
        var packFiles: [String: String]? = nil
        var entries: [EntryMeta]
        var createdAt: Double
        var totalBytes: Int64
    }

    private struct RewriteWriter {
        let period: KlinePeriod
        let fileName: String
        let url: URL
        let handle: FileHandle
        var offset: Int64 = 0
        var metas: [EntryMeta] = []
    }

    private let fm = FileManager.default
    private let dirName = "IndicatorCache"
    private let legacyPackName = "pack.bin"
    private let manifestName = "manifest.json"

    /// 校验后的磁盘索引（metaID+period → 切片元信息）
    private var index: [ChartCacheStore.CacheKey: EntryMeta] = [:]
    private var manifest: Manifest?
    /// 当前 pack 文件结构完整可读的周期
    private var packValidPeriods: Set<KlinePeriod> = []
    private var prepared = false
    private var cacheValid = false

    /// 增量重写状态：按周期打开新 pack 文件，全部成功后再原子切换 manifest
    private var rewriters: [KlinePeriod: RewriteWriter] = [:]
    private var rewriting = false
    private var rewriteOldManifest: Manifest?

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
        if prepared { return cacheValid }
        let t0 = CFAbsoluteTimeGetCurrent()
        prepared = true
        cacheValid = false
        guard !rewriting else {
            switchProbe("cache.ensurePrepared rewriting=true → false \(probeMs(t0))ms \(probeThread())")
            return false
        }
        excludeDirFromBackupIfNeeded()
        ensureDir()

        guard fm.fileExists(atPath: manifestURL.path) else {
            switchProbe("cache.ensurePrepared noManifest \(probeMs(t0))ms \(probeThread())")
            return false
        }
        do {
            let data = try Data(contentsOf: manifestURL)
            let m = try Self.manifestDecoder.decode(Manifest.self, from: data)
            if m.schemaVersion == 2 {
                // 旧版单 pack（schema 2）→ 迁移为 v3 四周期分片文件（不重算指标）
                guard migrateLegacy(manifest: m) else {
                    switchProbe("cache.ensurePrepared migrateFail \(probeMs(t0))ms \(probeThread())")
                    return false
                }
                let migratedData = try Data(contentsOf: manifestURL)
                let newM = try Self.manifestDecoder.decode(Manifest.self, from: migratedData)
                let ok = prepareManifest(newM, manifestBytes: migratedData.count)
                switchProbe("cache.ensurePrepared migrated ok=\(ok) entries=\(index.count) manifestMB=\(String(format: "%.2f", Double(migratedData.count) / 1048576)) ms=\(probeMs(t0))ms \(probeThread())")
                return ok
            }
            guard m.schemaVersion == Self.schemaVersion else {
                invalidate(reason: "schemaVersion \(m.schemaVersion) != \(Self.schemaVersion)")
                switchProbe("cache.ensurePrepared schemaMismatch \(probeMs(t0))ms \(probeThread())")
                return false
            }
            let ok = prepareManifest(m, manifestBytes: data.count)
            switchProbe("cache.ensurePrepared ok=\(ok) entries=\(index.count) manifestMB=\(String(format: "%.2f", Double(data.count) / 1048576)) ms=\(probeMs(t0))ms \(probeThread())")
            return ok
        } catch {
            invalidate(reason: "manifest 解析失败：\(error.localizedDescription)")
            switchProbe("cache.ensurePrepared parseError=\(error.localizedDescription.prefix(80)) \(probeMs(t0))ms \(probeThread())")
            return false
        }
    }

    /// schema 2（单 pack.bin）迁移到 v3（按周期分 pack 文件）：只做字节搬运、不重算任何指标。
    private func migrateLegacy(manifest legacy: Manifest) -> Bool {
        let oldPackURL = dirURL.appendingPathComponent(legacyPackName)
        guard fm.fileExists(atPath: oldPackURL.path) else {
            invalidate(reason: "旧版 pack.bin 缺失，无法迁移")
            return false
        }
        let datasetFP = Self.computeDatasetFingerprint()
        // 旧包（schema 2）的数据集指纹是 mtime/size 形式：只要当前文件仍与旧指纹一致，
        // 就视为行情数据未变，迁移后直接采用新的语义指纹，无需重算指标。
        guard Self.legacyDatasetFingerprintMatchesCurrent(legacy.datasetFingerprint) else {
            DebugLogger.shared.log("[IndicatorDiskCache] 旧版缓存数据指纹已变化，放弃迁移并清理")
            try? fm.removeItem(atPath: oldPackURL.path)
            try? fm.removeItem(atPath: manifestURL.path)
            return false
        }
        let t0 = CFAbsoluteTimeGetCurrent()
        guard let reader = try? FileHandle(forReadingFrom: oldPackURL) else { return false }
        var writers: [KlinePeriod: (name: String, url: URL, handle: FileHandle, offset: Int64)] = [:]
        var createdFiles: [URL] = []
        func cleanup() {
            for (_, w) in writers { try? w.handle.close() }
            for url in createdFiles { try? fm.removeItem(at: url) }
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
            for meta in legacy.entries {
                guard let p = KlinePeriod(rawValue: meta.period), var w = writers[p] else { continue }
                guard meta.length > 0, meta.offset >= 0 else { continue }
                try reader.seek(toOffset: UInt64(meta.offset))
                guard let blob = try reader.read(upToCount: meta.length), blob.count == meta.length else {
                    throw NSError(domain: "IndicatorDiskCache.migrate", code: 1)
                }
                try w.handle.write(contentsOf: blob)
                var newMeta = meta
                newMeta.offset = w.offset
                newEntries.append(newMeta)
                w.offset += Int64(meta.length)
                writers[p] = w
            }
        } catch {
            try? reader.close()
            cleanup()
            DebugLogger.shared.log("[IndicatorDiskCache] 迁移失败（读取旧 pack）：\(error.localizedDescription)")
            return false
        }
        try? reader.close()
        var packFiles: [String: String] = [:]
        for (p, w) in writers {
            try? w.handle.synchronize()
            try? w.handle.close()
            packFiles[p.rawValue] = w.name
        }
        // 能确认旧指纹与当前配置一致的周期才写入 partFingerprints；不一致的周期留空，之后按整周期重算
        let currentFPs = Self.currentConfigFingerprints()
        var partFPs: [String: IndicatorConfigParts] = [:]
        for p in KlinePeriod.allCases {
            if legacy.configFingerprints[p.rawValue] == currentFPs[p.rawValue] {
                partFPs[p.rawValue] = KlineChartView.currentConfigParts(period: p)
            }
        }
        let newManifest = Manifest(
            schemaVersion: Self.schemaVersion,
            datasetFingerprint: datasetFP,
            configFingerprints: legacy.configFingerprints,
            partFingerprints: partFPs,
            packFiles: packFiles,
            entries: newEntries,
            createdAt: Date().timeIntervalSince1970,
            totalBytes: newEntries.reduce(0) { $0 + Int64($1.length) })
        do {
            let data = try Self.manifestEncoder.encode(newManifest)
            try data.write(to: manifestURL, options: .atomic)
            try? fm.removeItem(atPath: oldPackURL.path)
            let ms = (CFAbsoluteTimeGetCurrent() - t0) * 1000
            let msg = String(
                format: "[IndicatorDiskCache] 旧版缓存迁移完成：%d 条 → %d 个周期文件 · 耗时 %.0fms",
                newEntries.count, packFiles.count, ms)
            DebugLogger.shared.log(msg)
            Self.appendMetrics(msg)
            return true
        } catch {
            cleanup()
            DebugLogger.shared.log("[IndicatorDiskCache] 迁移失败（写 manifest）：\(error.localizedDescription)")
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
        let msg = String(
            format: "[IndicatorDiskCache] 命中沙盒磁盘缓存：%d 条 · pack=%.1fMB · manifest=%.2fMB · 周期=%@ · dataset=%@",
            index.count, Double(packBytes) / 1024.0 / 1024.0, Double(manifestBytes) / 1024.0 / 1024.0,
            KlinePeriod.allCases.filter { validPeriods.contains($0) }.map(\.rawValue).joined(separator: "/"),
            datasetFP)
        DebugLogger.shared.log(msg)
        Self.appendMetrics(msg)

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

    /// 计算单周期更新计划：clean / partial(仅变更 part) / full
    func periodUpdatePlan(metas: [MetaItem], period: KlinePeriod) -> IndicatorPeriodUpdate {
        guard ensurePrepared(), cacheValid, packValidPeriods.contains(period),
              let m = manifest else { return .full }
        let currentParts = KlineChartView.currentConfigParts(period: period)
        let currentFP = currentParts.fullFingerprint
        var allEntriesMatch = true
        for meta in metas {
            guard let em = index[ChartCacheStore.CacheKey(metaId: meta.id, period: period)] else {
                return .full
            }
            if em.configFingerprint != currentFP { allEntriesMatch = false; break }
        }
        if allEntriesMatch { return .clean }
        guard let oldParts = m.partFingerprints?[period.rawValue], oldParts.subs.count == 3 else {
            return .full
        }
        var changed = IndicatorChangedParts()
        if oldParts.main != currentParts.main { changed.main = true }
        for i in 0..<3 where oldParts.subs[i] != currentParts.subs[i] {
            changed.subs.insert(i)
        }
        if changed.isEmpty { return .full }
        return .partial(changed)
    }

    /// 读取原始条目（不校验配置指纹，供增量重写时复用未变更 part）
    func loadRawEntry(metaId: Int, period: KlinePeriod) -> ChartCacheStore.Entry? {
        guard ensurePrepared(), cacheValid, packValidPeriods.contains(period) else { return nil }
        let key = ChartCacheStore.CacheKey(metaId: metaId, period: period)
        guard let meta = index[key] else { return nil }
        return decodeEntry(meta: meta, period: period)
    }

    /// 按需读取单条缓存并发码（同步、切片读；仅 main 线程调用）
    func loadEntry(metaId: Int, period: KlinePeriod, currentFingerprint: String) -> ChartCacheStore.Entry? {
        let t0 = CFAbsoluteTimeGetCurrent()
        let preparedOK = ensurePrepared()
        let valid = cacheValid
        let periodValid = packValidPeriods.contains(period)
        guard preparedOK, valid, periodValid else {
            switchProbe("cache.loadEntry miss meta=\(metaId) p=\(period.rawValue) reason=notReady prepared=\(preparedOK) valid=\(valid) periodValid=\(periodValid) \(probeMs(t0))ms \(probeThread())")
            return nil
        }
        let key = ChartCacheStore.CacheKey(metaId: metaId, period: period)
        guard let meta = index[key] else {
            switchProbe("cache.loadEntry miss meta=\(metaId) p=\(period.rawValue) reason=noIndex \(probeMs(t0))ms \(probeThread())")
            return nil
        }
        guard meta.configFingerprint == currentFingerprint else {
            switchProbe("cache.loadEntry miss meta=\(metaId) p=\(period.rawValue) reason=fpMismatch entryFp=\(meta.configFingerprint.prefix(16)) curFp=\(currentFingerprint.prefix(16)) \(probeMs(t0))ms \(probeThread())")
            return nil
        }
        let tDecode = CFAbsoluteTimeGetCurrent()
        let entry = decodeEntry(meta: meta, period: period)
        switchProbe("cache.loadEntry \(entry == nil ? "decodeFail" : "hit") meta=\(metaId) p=\(period.rawValue) bytes=\(meta.length) main=\(entry?.mainCurves.count ?? -1) subLines=\(entry?.subCurves.values.reduce(0) { $0 + $1.count } ?? -1) bgEnd=\(entry?.bgCoverageEnd ?? -1) decode=\(probeMs(tDecode))ms total=\(probeMs(t0))ms \(probeThread())")
        return entry
    }

    private func decodeEntry(meta: EntryMeta, period: KlinePeriod) -> ChartCacheStore.Entry? {
        guard let fileName = manifest?.packFiles?[period.rawValue] else { return nil }
        let tRead = CFAbsoluteTimeGetCurrent()
        guard let slice = readSlice(fileName: fileName, offset: meta.offset, length: meta.length) else {
            switchProbe("cache.decode readFail meta=\(meta.metaId) p=\(period.rawValue) offset=\(meta.offset) len=\(meta.length) read=\(probeMs(tRead))ms \(probeThread())")
            return nil
        }
        let readMs = probeMs(tRead)
        let tDec = CFAbsoluteTimeGetCurrent()
        guard let entry = EntryDiskCodec.decode(slice) else {
            switchProbe("cache.decode decodeFail meta=\(meta.metaId) p=\(period.rawValue) bytes=\(slice.count) read=\(readMs)ms decode=\(probeMs(tDec))ms \(probeThread())")
            return nil
        }
        let decodeMs = probeMs(tDec)
        entry.coverageStart = meta.coverageStart
        entry.coverageEnd = meta.coverageEnd
        entry.bgCoverageEnd = meta.bgCoverageEnd
        entry.prefetchDone = meta.prefetchDone
        entry.configFingerprint = meta.configFingerprint
        entry.isPrefetching = false
        switchProbe("cache.decode ok meta=\(meta.metaId) p=\(period.rawValue) bytes=\(slice.count) read=\(readMs)ms decode=\(decodeMs)ms main=\(entry.mainCurves.count) subLines=\(entry.subCurves.values.reduce(0) { $0 + $1.count }) bgEnd=\(entry.bgCoverageEnd) \(probeThread())")
        return entry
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

    // MARK: 增量重写（按周期分片，part 级复用旧曲线）

    /// 开始重写指定周期：每个周期新建独立 pack 文件（旧 manifest/pack 在 finish 前保持有效）
    func beginRewrite(periods: [KlinePeriod]) -> Bool {
        guard !rewriting else { return false }
        ensureDir()
        rewriters.removeAll()
        for p in periods {
            let name = "pack_\(p.folderName)_\(UUID().uuidString).bin"
            let url = dirURL.appendingPathComponent(name)
            guard fm.createFile(atPath: url.path, contents: nil),
                  let handle = try? FileHandle(forWritingTo: url) else {
                cancelRewrite()
                DebugLogger.shared.log("[IndicatorDiskCache] 创建重写 pack 失败 period=\(p.rawValue)")
                return false
            }
            rewriters[p] = RewriteWriter(period: p, fileName: name, url: url, handle: handle)
        }
        rewriting = true
        rewriteOldManifest = manifest
        return true
    }

    @discardableResult
    func appendRewriteEntry(_ entry: ChartCacheStore.Entry, metaId: Int, period: KlinePeriod) -> Bool {
        guard rewriting, var w = rewriters[period] else { return false }
        let blob = EntryDiskCodec.encode(entry)
        do {
            try w.handle.write(contentsOf: blob)
        } catch {
            DebugLogger.shared.log("[IndicatorDiskCache] 写入重写 pack 失败 meta=\(metaId) period=\(period.rawValue)：\(error.localizedDescription)")
            return false
        }
        let meta = EntryMeta(metaId: metaId,
                             period: period.rawValue,
                             offset: w.offset,
                             length: blob.count,
                             coverageStart: entry.coverageStart,
                             coverageEnd: entry.coverageEnd,
                             bgCoverageEnd: entry.bgCoverageEnd,
                             prefetchDone: entry.prefetchDone,
                             configFingerprint: entry.configFingerprint)
        w.metas.append(meta)
        w.offset += Int64(blob.count)
        rewriters[period] = w
        return true
    }

    /// 结束重写：生成新 manifest（条目数不变）并原子写入，成功后删除被替换的旧 pack 文件
    @discardableResult
    func finishRewrite(newConfigFingerprints: [String: String],
                       newPartFingerprints: [String: IndicatorConfigParts]) -> Bool {
        guard rewriting else { return false }
        let oldManifest = rewriteOldManifest
        var newPackFiles = oldManifest?.packFiles ?? [:]
        var newConfigFPs = oldManifest?.configFingerprints ?? [:]
        var newPartFPs = oldManifest?.partFingerprints ?? [:]
        var byKey: [ChartCacheStore.CacheKey: EntryMeta] = [:]
        if let oldEntries = oldManifest?.entries {
            for e in oldEntries {
                if let p = KlinePeriod(rawValue: e.period) {
                    byKey[ChartCacheStore.CacheKey(metaId: e.metaId, period: p)] = e
                }
            }
        }
        let oldPackFiles = oldManifest?.packFiles ?? [:]
        var replacedOldFiles: [URL] = []
        for (p, w) in rewriters {
            try? w.handle.synchronize()
            try? w.handle.close()
            newPackFiles[p.rawValue] = w.fileName
            if let oldName = oldPackFiles[p.rawValue], oldName != w.fileName {
                replacedOldFiles.append(dirURL.appendingPathComponent(oldName))
            }
            byKey = byKey.filter { $0.key.period != p }
            for m in w.metas {
                byKey[ChartCacheStore.CacheKey(metaId: m.metaId, period: p)] = m
            }
        }
        for (raw, fp) in newConfigFingerprints { newConfigFPs[raw] = fp }
        for (raw, parts) in newPartFingerprints { newPartFPs[raw] = parts }

        let periodOrder: [String: Int] = Dictionary(
            uniqueKeysWithValues: KlinePeriod.allCases.enumerated().map { ($1.rawValue, $0) })
        let sortedKeys = byKey.keys.sorted { a, b in
            if a.metaId != b.metaId { return a.metaId < b.metaId }
            return (periodOrder[a.period.rawValue] ?? 99) < (periodOrder[b.period.rawValue] ?? 99)
        }
        let newEntries = sortedKeys.compactMap { byKey[$0] }
        let totalBytes = newEntries.reduce(Int64(0)) { $0 + Int64($1.length) }
        let newManifest = Manifest(
            schemaVersion: Self.schemaVersion,
            datasetFingerprint: oldManifest?.datasetFingerprint ?? Self.computeDatasetFingerprint(),
            configFingerprints: newConfigFPs,
            partFingerprints: newPartFPs,
            packFiles: newPackFiles,
            entries: newEntries,
            createdAt: Date().timeIntervalSince1970,
            totalBytes: totalBytes)
        let rewrittenPeriodNames = rewriters.keys.map(\.rawValue).sorted().joined(separator: "/")
        do {
            let data = try Self.manifestEncoder.encode(newManifest)
            try data.write(to: manifestURL, options: .atomic)
            for url in replacedOldFiles { try? fm.removeItem(at: url) }
            rewriters.removeAll()
            rewriting = false
            rewriteOldManifest = nil
            manifest = newManifest

            var idx: [ChartCacheStore.CacheKey: EntryMeta] = [:]
            idx.reserveCapacity(newEntries.count)
            for e in newEntries {
                if let p = KlinePeriod(rawValue: e.period) {
                    idx[ChartCacheStore.CacheKey(metaId: e.metaId, period: p)] = e
                }
            }
            index = idx
            var valid: Set<KlinePeriod> = []
            for p in KlinePeriod.allCases {
                guard let name = newPackFiles[p.rawValue] else { continue }
                let url = dirURL.appendingPathComponent(name)
                guard let size = ((try? fm.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.int64Value else { continue }
                var maxEnd: Int64 = 0
                for (key, meta) in idx where key.period == p {
                    maxEnd = max(maxEnd, meta.offset + Int64(meta.length))
                }
                if size >= maxEnd { valid.insert(p) }
            }
            packValidPeriods = valid
            cacheValid = !valid.isEmpty
            prepared = true
            let msg = String(
                format: "[IndicatorDiskCache] 增量更新完成：%d 条 · 重写周期=%@ · 有效数据=%.1fMB · manifest=%.2fMB",
                newEntries.count, rewrittenPeriodNames,
                Double(totalBytes) / 1024.0 / 1024.0,
                Double(data.count) / 1024.0 / 1024.0)
            DebugLogger.shared.log(msg)
            Self.appendMetrics(msg)
            return true
        } catch {
            DebugLogger.shared.log("[IndicatorDiskCache] 写 manifest 失败：\(error.localizedDescription)")
            cancelRewrite()
            return false
        }
    }

    /// 取消重写：关闭并删除新 pack 文件，旧 manifest/pack 与索引保持不变
    func cancelRewrite() {
        for (_, w) in rewriters {
            try? w.handle.close()
            try? fm.removeItem(at: w.url)
        }
        rewriters.removeAll()
        rewriting = false
        rewriteOldManifest = nil
    }

    /// 清空磁盘缓存（数据源整体变化 / 显式清理时调用）
    func clearAll() {
        for (_, w) in rewriters {
            try? w.handle.close()
            try? fm.removeItem(at: w.url)
        }
        rewriters.removeAll()
        rewriting = false
        rewriteOldManifest = nil
        index = [:]
        manifest = nil
        packValidPeriods = []
        cacheValid = false
        prepared = false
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
        prepared = false
        cacheValid = false
        index = [:]
        manifest = nil
        packValidPeriods = []
        rewriting = false
        rewriters.removeAll()
        rewriteOldManifest = nil
        return ensurePrepared()
    }

    var storedEntryCount: Int {
        rewriting ? rewriters.values.reduce(0) { $0 + $1.metas.count } : index.count
    }

    /// 当前各周期 pack 名称（诊断/测试用）
    var packFileNames: [String: String] {
        manifest?.packFiles ?? [:]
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
