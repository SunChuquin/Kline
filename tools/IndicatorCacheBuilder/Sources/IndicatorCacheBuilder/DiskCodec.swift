//
//  DiskCodec.swift
//  IndicatorCacheBuilder
//
//  镜像 iOS Kline/Chart/IndicatorDiskCache.swift：
//  - EntryDiskCodec 二进制格式（小端）
//  - IndicatorConfigParts / EntryMeta / Manifest（schema 3）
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
    static let blobVersion: Int32 = 1

    static func encode(_ entry: CacheEntry) -> Data {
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

    private static func writeLine(_ line: IndicatorLine, to w: inout ByteWriter) {
        w.writeString(line.name)
        w.writeDoubles(line.values)

        w.writeRGBA(line.color.light)
        w.writeRGBA(line.color.dark)

        w.writeString(line.style.rawValue)
        w.writeDouble(line.lineWidth)
        w.writeBool(line.hideValue)
        w.writeByte(line.barColor.rawValue)

        if let markers = line.markerColors {
            w.writeBool(true)
            w.writeInt32(Int32(markers.count))
            for c in markers {
                w.writeRGBA(c.light)
                w.writeRGBA(c.dark)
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
}

// MARK: - manifest 结构（与 iOS IndicatorDiskCache 对齐）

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
    var configFingerprint: String
}

struct Manifest: Codable {
    var schemaVersion: Int
    var datasetFingerprint: String
    var configFingerprints: [String: String]
    var partFingerprints: [String: IndicatorConfigParts]?
    var packFiles: [String: String]?
    var entries: [EntryMeta]
    var createdAt: Double
    var totalBytes: Int64
}
