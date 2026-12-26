//
//  CnbWeeklySync.swift
//  Kline
//
//  CNB 周更主库下载链路（CNB 仓库 sunchuquin/kline-data / 分支 tdx-data / tdx 目录）：
//  1) 拉取 manifest.json 并与本地主库交易日比对（只升不降：trade_date > 本地交易日才提示更新）；
//  2) 按分片顺序下载 gzip 流片段（流式校验单片 sha256，同时用 Compression 解压到 staged 主库）；
//  3) 校验压缩流整体 sha256 / 解压后大小与 original_sha256；
//  4) 打开 staged 主库做 SQLite integrity_check + 必需表/列/行数校验；
//  5) 回主线程原子替换 Documents/tdx.db（旧库备份 tdx.db.bak），重开并重载 metaList，
//     刷新自选/模拟交易/训练/行情缓存（meta.id 重排时自动重锚），协调 tdx_live.db 叠加冲突；
//  6) 统一自增 dataVersion 驱动全 App 热刷新。
//

import Foundation
import SQLite3
import CryptoKit
import Compression

// MARK: - 文案错误

nonisolated struct CnbSyncError: Error, LocalizedError, Sendable {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

// MARK: - 清单模型

nonisolated struct CnbWeeklyManifest: Decodable, Sendable {
    nonisolated struct SourceInfo: Decodable, Sendable {
        let url: String?
        let bytes: Int64?
        let sha256: String?
    }

    nonisolated struct ParserInfo: Decodable, Sendable {
        let impl: String?
        let mode: String?
        let metaCount: Int?
        let rows: [String: Int]?

        enum CodingKeys: String, CodingKey {
            case impl, mode, rows
            case metaCount = "meta_count"
        }
    }

    nonisolated struct ChunkInfo: Decodable, Sendable {
        let file: String
        let bytes: Int64
        let sha256: String
    }

    nonisolated struct DBInfo: Decodable, Sendable {
        let file: String
        let originalBytes: Int64
        let originalSHA256: String
        let compression: String
        let compressedBytes: Int64
        let compressedSHA256: String
        let chunks: [ChunkInfo]

        enum CodingKeys: String, CodingKey {
            case file, compression, chunks
            case originalBytes = "original_bytes"
            case originalSHA256 = "original_sha256"
            case compressedBytes = "compressed_bytes"
            case compressedSHA256 = "compressed_sha256"
        }
    }

    let schema: Int
    let channel: String
    let tradeDate: Int
    let generatedAt: Int?
    let generatedAtISO: String?
    let source: [String: SourceInfo]?
    let parser: ParserInfo?
    let db: DBInfo
    let status: String?

    enum CodingKeys: String, CodingKey {
        case schema, channel, source, parser, db, status
        case tradeDate = "trade_date"
        case generatedAt = "generated_at"
        case generatedAtISO = "generated_at_iso"
    }
}

// MARK: - 同步服务

nonisolated enum CnbWeeklySync {

    static let manifestURLString = "https://cnb.cool/sunchuquin/kline-data/-/git/raw/tdx-data/tdx/manifest.json"
    static let baseURLString = "https://cnb.cool/sunchuquin/kline-data/-/git/raw/tdx-data/tdx/"

    static let appliedTradeDateKey = "kline.cnbweekly.appliedTradeDate"
    static let appliedGeneratedAtKey = "kline.cnbweekly.appliedGeneratedAt"
    static let appliedOriginalSHA256Key = "kline.cnbweekly.appliedOriginalSHA256"

    private static let workQueue = DispatchQueue(label: "com.sunck.kline.cnb.weekly.sync",
                                                 qos: .userInitiated)

    nonisolated struct LocalState: Sendable {
        let tradeDate: Int
        let storedTradeDate: Int
        let storedGeneratedAt: Int
        let storedOriginalSHA256: String?
        let metaMaxLastDate: Int
        let metaCount: Int
        let dbBytes: Int64
        let path: String
    }

    nonisolated struct UpdateSummary: Sendable {
        let tradeDate: Int
        let metaCount: Int
        let elapsed: TimeInterval
        let liveRemoved: Bool
    }

    private static var workDir: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("CnbWeeklySync", isDirectory: true)
    }

    static var stagedDBPath: String {
        workDir.appendingPathComponent("tdx.db.staged").path
    }

    // MARK: - 本地状态

    /// 读取当前 Documents/tdx.db 的交易日（优先 UserDefaults 中记录的上次周更 trade_date，
    /// 与 meta.max(last_date) 取大者，兼容外部整库替换）与标的数量/文件大小。
    static func readLocalState() -> LocalState? {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let path = docs.appendingPathComponent("tdx.db").path
        let fm = FileManager.default
        guard fm.fileExists(atPath: path) else { return nil }
        let size = ((try? fm.attributesOfItem(atPath: path))?[.size] as? NSNumber)?.int64Value ?? 0

        var metaCount = 0
        var maxLastDate = 0
        var handle: OpaquePointer?
        if sqlite3_open_v2(path, &handle, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let h = handle {
            defer { sqlite3_close(h) }
            sqlite3_busy_timeout(h, 1500)
            var stmt: OpaquePointer?
            if sqlite3_prepare_v2(h, "SELECT COUNT(*), COALESCE(MAX(last_date), 0) FROM meta;",
                                  -1, &stmt, nil) == SQLITE_OK {
                if sqlite3_step(stmt) == SQLITE_ROW {
                    metaCount = Int(sqlite3_column_int64(stmt, 0))
                    maxLastDate = Int(sqlite3_column_int64(stmt, 1))
                }
                sqlite3_finalize(stmt)
            }
        } else if handle != nil {
            sqlite3_close(handle)
        }

        let stored = UserDefaults.standard.integer(forKey: appliedTradeDateKey)
        let storedGeneratedAt = UserDefaults.standard.integer(forKey: appliedGeneratedAtKey)
        let storedSHA = UserDefaults.standard.string(forKey: appliedOriginalSHA256Key)
        let tradeDate = max(stored, maxLastDate)
        return LocalState(tradeDate: tradeDate, storedTradeDate: stored,
                          storedGeneratedAt: storedGeneratedAt,
                          storedOriginalSHA256: storedSHA,
                          metaMaxLastDate: maxLastDate, metaCount: metaCount,
                          dbBytes: size, path: path)
    }

    /// 远程主库是否比本地新：除交易日外，同一交易日被重新生成/强推（内容指纹或生成时间变化）也视为有更新。
    static func isRemoteNewer(_ m: CnbWeeklyManifest, than local: LocalState?) -> Bool {
        guard let local else { return true }
        if m.tradeDate != local.tradeDate { return m.tradeDate > local.tradeDate }
        let remoteSHA = m.db.originalSHA256.lowercased()
        if let localSHA = local.storedOriginalSHA256?.lowercased(), !localSHA.isEmpty, !remoteSHA.isEmpty {
            return remoteSHA != localSHA
        }
        if let remoteGen = m.generatedAt, local.storedGeneratedAt > 0 {
            return remoteGen > local.storedGeneratedAt
        }
        // 本地从未记录过指纹/生成时间：同交易日时保守提示一次更新，拉取后即可建立基线
        return m.generatedAt != nil || !remoteSHA.isEmpty
    }

    // MARK: - 清单拉取与校验

    static func fetchManifest(completion: @escaping (Result<CnbWeeklyManifest, String>) -> Void) {
        guard let url = URL(string: manifestURLString) else {
            completion(.failure("manifest URL 非法"))
            return
        }
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        req.httpMethod = "GET"
        req.setValue("Kline-iOS", forHTTPHeaderField: "User-Agent")
        let session = URLSession(configuration: makeDirectEphemeralConfig())
        session.dataTask(with: req) { data, resp, err in
            session.finishTasksAndInvalidate()
            let result: Result<CnbWeeklyManifest, String>
            if let err = err {
                result = .failure("网络错误：\(err.localizedDescription)")
            } else {
                let status = (resp as? HTTPURLResponse)?.statusCode ?? -1
                if (200..<300).contains(status), let data = data {
                    do {
                        let manifest = try JSONDecoder().decode(CnbWeeklyManifest.self, from: data)
                        try validate(manifest)
                        result = .success(manifest)
                    } catch let e as CnbSyncError {
                        result = .failure(e.message)
                    } catch {
                        result = .failure("manifest 解析失败：\(error.localizedDescription)")
                    }
                } else {
                    let snippet = data.map { String(decoding: $0.prefix(120), as: UTF8.self) } ?? ""
                    let clean = snippet.replacingOccurrences(of: "\n", with: " ")
                        .replacingOccurrences(of: "\r", with: " ")
                    result = .failure("HTTP \(status)" + (clean.isEmpty ? "" : "：\(clean)"))
                }
            }
            switch result {
            case .success(let m):
                DebugLogger.shared.log("[CNB周更] manifest 获取成功：trade_date=\(m.tradeDate) · meta=\(m.parser?.metaCount ?? 0) 只 · 压缩=\(formatBytes(m.db.compressedBytes)) · 分片=\(m.db.chunks.count)")
            case .failure(let msg):
                DebugLogger.shared.log("[CNB周更] manifest 获取失败：\(msg)")
            }
            DispatchQueue.main.async { completion(result) }
        }.resume()
    }

    // MARK: 指标缓存日期（indicator-cache 分支 index.json，仅用于主库/缓存日期对照）

    static let indicatorCacheIndexURLString =
        "https://cnb.cool/sunchuquin/kline-data/-/git/raw/indicator-cache/index.json"

    nonisolated struct IndicatorCacheRemoteInfo: Sendable {
        let generatedAt: String?
        let generatedAtUnix: Double?
        let sourceMainTradeDate: Int?
        let sourceMainGeneratedAt: String?
        let pushedAt: String?
    }

    /// 拉取 CNB indicator-cache/index.json（小文件），拿到缓存生成日期与对应主库日期。
    /// 仅做日期展示/匹配判断；失败不阻断主库更新流程。回调在主线程。
    static func fetchIndicatorCacheInfo(completion: @escaping (Result<IndicatorCacheRemoteInfo, String>) -> Void) {
        let busted = indicatorCacheIndexURLString + "?t=\(Int(Date().timeIntervalSince1970))"
        guard let url = URL(string: busted) else {
            completion(.failure("缓存索引 URL 非法"))
            return
        }
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        req.httpMethod = "GET"
        req.setValue("Kline-iOS", forHTTPHeaderField: "User-Agent")
        let session = URLSession(configuration: makeDirectEphemeralConfig())
        session.dataTask(with: req) { data, resp, err in
            session.finishTasksAndInvalidate()
            let result: Result<IndicatorCacheRemoteInfo, String>
            if let err = err {
                result = .failure("网络错误：\(err.localizedDescription)")
            } else {
                let status = (resp as? HTTPURLResponse)?.statusCode ?? -1
                if (200..<300).contains(status), let data = data,
                   let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                    let info = IndicatorCacheRemoteInfo(
                        generatedAt: obj["generatedAt"] as? String,
                        generatedAtUnix: (obj["generatedAtUnix"] as? NSNumber)?.doubleValue,
                        sourceMainTradeDate: (obj["sourceMainTradeDate"] as? NSNumber)?.intValue,
                        sourceMainGeneratedAt: obj["sourceMainGeneratedAt"] as? String,
                        pushedAt: obj["pushedAt"] as? String)
                    result = .success(info)
                } else {
                    result = .failure("HTTP \(status)")
                }
            }
            DispatchQueue.main.async { completion(result) }
        }.resume()
    }

    // MARK: 指标缓存完整索引（indicator-cache/index.json，供下载分片/校验）

    nonisolated struct CnbIndicatorCacheIndex: Decodable, Sendable {
        nonisolated struct Shard: Decodable, Sendable {
            let name: String
            let size: Int64
            let sha256: String
        }
        nonisolated struct Pack: Decodable, Sendable {
            let originalPack: String
            let gzSize: Int64
            let shards: [Shard]
        }
        nonisolated struct FileInfo: Decodable, Sendable {
            let name: String
            let size: Int64
            let sha256: String
        }
        let schema: Int
        let datasetFingerprint: String?
        let entryCount: Int?
        let originalPackBytes: Int64
        let originalManifestBytes: Int64
        let originalTotalBytes: Int64
        let compressedShardBytes: Int64?
        let totalStoredBytes: Int64?
        let packs: [String: Pack]
        let files: [FileInfo]
        let generatedAt: String?
        let generatedAtUnix: Double?
        let sourceMainTradeDate: Int?
        let sourceMainGeneratedAt: String?
        let sourceMainOriginalSHA256: String?
        let pushedAt: String?
    }

    /// 拉取完整 index.json（含 packs/shards 列表与 sha256），回调在主线程。
    static func fetchIndicatorCacheIndex(completion: @escaping (Result<CnbIndicatorCacheIndex, String>) -> Void) {
        let busted = indicatorCacheIndexURLString + "?t=\(Int(Date().timeIntervalSince1970))"
        guard let url = URL(string: busted) else {
            completion(.failure("缓存索引 URL 非法"))
            return
        }
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        req.httpMethod = "GET"
        req.setValue("Kline-iOS", forHTTPHeaderField: "User-Agent")
        let session = URLSession(configuration: makeDirectEphemeralConfig())
        session.dataTask(with: req) { data, resp, err in
            session.finishTasksAndInvalidate()
            let result: Result<CnbIndicatorCacheIndex, String>
            if let err = err {
                result = .failure("网络错误：\(err.localizedDescription)")
            } else {
                let status = (resp as? HTTPURLResponse)?.statusCode ?? -1
                if (200..<300).contains(status), let data = data {
                    do {
                        result = .success(try JSONDecoder().decode(CnbIndicatorCacheIndex.self, from: data))
                    } catch {
                        result = .failure("缓存索引解析失败：\(error.localizedDescription)")
                    }
                } else {
                    result = .failure("HTTP \(status)")
                }
            }
            DispatchQueue.main.async { completion(result) }
        }.resume()
    }

    private static func validate(_ m: CnbWeeklyManifest) throws {
        guard m.schema == 1 else { throw CnbSyncError("manifest schema 不支持：\(m.schema)") }
        guard m.channel == "tdx-weekly" else { throw CnbSyncError("manifest channel 不符：\(m.channel)") }
        if let status = m.status, !status.isEmpty, status != "ok" {
            throw CnbSyncError("manifest status=\(status)（生产流水线未成功，拒绝更新）")
        }
        guard m.tradeDate > 10_000_000 else { throw CnbSyncError("manifest trade_date 非法：\(m.tradeDate)") }
        let db = m.db
        guard db.file == "tdx.db" else { throw CnbSyncError("manifest db.file 不符：\(db.file)") }
        guard db.compression.lowercased() == "gzip" else {
            throw CnbSyncError("manifest compression 不支持：\(db.compression)")
        }
        guard db.originalBytes > 0 else { throw CnbSyncError("manifest original_bytes 非法") }
        guard db.originalSHA256.count == 64, isHex(db.originalSHA256) else {
            throw CnbSyncError("manifest original_sha256 非法")
        }
        guard db.compressedBytes > 0, db.compressedBytes < 600_000_000 else {
            throw CnbSyncError("manifest compressed_bytes 异常：\(db.compressedBytes)")
        }
        guard db.compressedSHA256.count == 64, isHex(db.compressedSHA256) else {
            throw CnbSyncError("manifest compressed_sha256 非法")
        }
        guard !db.chunks.isEmpty else { throw CnbSyncError("manifest 未声明任何分片") }
        var total: Int64 = 0
        for c in db.chunks {
            guard !c.file.isEmpty, !c.file.contains("/"), !c.file.contains("..") else {
                throw CnbSyncError("manifest 分片文件名非法：\(c.file)")
            }
            guard c.bytes > 0 else { throw CnbSyncError("manifest 分片大小非法：\(c.file)") }
            guard c.sha256.count == 64, isHex(c.sha256) else {
                throw CnbSyncError("manifest 分片 sha256 非法：\(c.file)")
            }
            total += c.bytes
        }
        guard total == db.compressedBytes else {
            throw CnbSyncError("manifest 分片总大小（\(total)）与 compressed_bytes（\(db.compressedBytes)）不一致")
        }
    }

    private static func isHex(_ s: String) -> Bool {
        s.unicodeScalars.allSatisfy { CharacterSet(charactersIn: "0123456789abcdefABCDEF").contains($0) }
    }

    // MARK: - 更新主流程

    static func performUpdate(manifest m: CnbWeeklyManifest,
                              log: @escaping (String) -> Void,
                              progress: @escaping (_ fraction: Double, _ text: String) -> Void,
                              completion: @escaping (Result<UpdateSummary, String>) -> Void) {
        workQueue.async {
            let startedAt = Date()
            do {
                try runPrepare(manifest: m, log: log, progress: progress)
                DispatchQueue.main.async {
                    applyReplacement(manifest: m, startedAt: startedAt,
                                     log: log, progress: progress, completion: completion)
                }
            } catch {
                cleanupStaged()
                let msg = (error as? CnbSyncError)?.message ?? error.localizedDescription
                postLog(log, "更新失败：\(msg)")
                DispatchQueue.main.async { completion(.failure(msg)) }
            }
        }
    }

    /// 后台：磁盘检查 → 分片流式下载/解压 → 压缩/原始哈希校验 → SQLite 完整性/契约校验（产物为 staged 文件）
    private static func runPrepare(manifest m: CnbWeeklyManifest,
                                   log: @escaping (String) -> Void,
                                   progress: @escaping (Double, String) -> Void) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: workDir, withIntermediateDirectories: true)
        cleanupStaged()

        let free = freeDiskBytes()
        let need = m.db.originalBytes + 128 * 1024 * 1024
        postLog(log, "磁盘空间：可用 \(formatBytes(free))，至少需要 \(formatBytes(need))（解压后 \(formatBytes(m.db.originalBytes)) + 余量）")
        guard free >= need else {
            throw CnbSyncError("磁盘空间不足：可用 \(formatBytes(free))，至少需要 \(formatBytes(need))")
        }

        postProgress(progress, 0.03, "准备下载主库（\(m.db.chunks.count) 片 / 压缩 \(formatBytes(m.db.compressedBytes))）…")

        let decoder = try GzipStreamDecoder(outputPath: stagedDBPath)
        defer { decoder.destroy() }
        let sink = GzipChunkSink(decoder: decoder, compressedBytes: m.db.compressedBytes)

        var completedBytes: Int64 = 0
        for (idx, chunk) in m.db.chunks.enumerated() {
            guard let url = URL(string: baseURLString + chunk.file) else {
                throw CnbSyncError("分片 URL 非法：\(chunk.file)")
            }
            let chunkIndex = idx + 1
            let chunkStart = completedBytes
            postLog(log, "下载分片 \(chunkIndex)/\(m.db.chunks.count)：\(chunk.file)（\(formatBytes(chunk.bytes))）")
            let onData: (Data) throws -> Void = { data in
                try sink.consume(data)
            }
            let onProgress: (Int64) -> Void = { received in
                let done = min(m.db.compressedBytes, chunkStart + received)
                let ratio = m.db.compressedBytes > 0 ? Double(done) / Double(m.db.compressedBytes) : 0
                let frac = 0.05 + 0.75 * ratio
                let text = String(format: "下载并解压分片 %d/%d：%@ / %@（%d%%）",
                                  chunkIndex, m.db.chunks.count,
                                  formatBytes(done), formatBytes(m.db.compressedBytes),
                                  Int(ratio * 100))
                postProgress(progress, frac, text)
            }
            try downloadChunk(url: url, expectedBytes: chunk.bytes,
                              onData: onData, onProgress: onProgress)
            try sink.finishChunk(expectedBytes: chunk.bytes, expectedSHA: chunk.sha256)
            completedBytes += chunk.bytes
            postLog(log, "分片 \(chunkIndex)/\(m.db.chunks.count) 下载完成，chunk sha256 校验通过")
        }

        if m.db.compressedSHA256.count == 64 {
            let compressedDigest = sink.finalizeCompressedDigest()
            guard compressedDigest == m.db.compressedSHA256.lowercased() else {
                throw CnbSyncError("压缩流整体 sha256 不符（期望 \(m.db.compressedSHA256.prefix(12))…，实际 \(compressedDigest.prefix(12))…）")
            }
            postLog(log, "压缩流整体 sha256 校验通过")
        }

        postProgress(progress, 0.82, "gzip 解压收尾并校验原始主库…")
        postLog(log, "所有分片完成，收尾解压并校验 original_sha256…")
        // finish 内部会关闭写句柄；defer destroy 负责释放流与缓冲区
        let (decodedBytes, decodedSHA) = try decoder.finish()
        guard decodedBytes == m.db.originalBytes else {
            throw CnbSyncError("解压后主库大小不符：期望 \(m.db.originalBytes) B，实际 \(decodedBytes) B")
        }
        guard decodedSHA.lowercased() == m.db.originalSHA256.lowercased() else {
            throw CnbSyncError("解压后主库 original_sha256 不符（期望 \(m.db.originalSHA256.prefix(12))…，实际 \(decodedSHA.prefix(12))…）")
        }
        postLog(log, "解压完成：\(formatBytes(decodedBytes))，original_sha256 校验通过")

        try validateStagedDatabase(path: stagedDBPath, manifest: m, log: log, progress: progress)
    }

    // MARK: - 主线程应用替换与热刷新

    @MainActor
    private static func applyReplacement(manifest m: CnbWeeklyManifest,
                                         startedAt: Date,
                                         log: @escaping (String) -> Void,
                                         progress: @escaping (Double, String) -> Void,
                                         completion: @escaping (Result<UpdateSummary, String>) -> Void) {
        postProgress(progress, 0.94, "原子替换主库（旧库备份 tdx.db.bak）…")
        postLog(log, "开始原子替换主库：关闭旧连接 → 备份 tdx.db.bak → 换入新库 → 重开")
        DatabaseManager.shared.replaceMainDatabase(stagedPath: stagedDBPath, tradeDate: m.tradeDate) { result in
            switch result {
            case .failure(let msg):
                cleanupStaged()
                postLog(log, "替换主库失败：\(msg)")
                completion(.failure(msg))
            case .success(let metaCount):
                UserDefaults.standard.set(m.tradeDate, forKey: appliedTradeDateKey)
                if let g = m.generatedAt {
                    UserDefaults.standard.set(g, forKey: appliedGeneratedAtKey)
                }
                UserDefaults.standard.set(m.db.originalSHA256.lowercased(), forKey: appliedOriginalSHA256Key)
                postLog(log, "新主库已重开并重载 meta：\(metaCount) 只；旧主库备份为 Documents/tdx.db.bak")

                // 1) 各 Store 按 file / code 重译或重锚（主库全量重建可能导致 meta.id 重排）
                FavoritesStore.shared.reloadMetaMapsAfterMainDBReplace()
                SimStore.shared.reanchorAfterMainDBReplace()
                TrainingStore.shared.reanchorMetaIDs()
                MarketRowCache.shared.resetAfterMainDBReplace()
                remapDetailRouter(metaList: DatabaseManager.shared.metaList)
                postLog(log, "已刷新自选 / 模拟交易 / 训练 / 行情缓存（metaID 重排自动重锚）")

                // 2) 增量库叠加冲突处理，再统一发 dataVersion 热刷新
                reconcileLiveOverlay(manifest: m, log: log) { liveRemoved in
                    DatabaseManager.shared.notifyMainDBContentChanged()
                    let elapsed = Date().timeIntervalSince(startedAt)
                    postProgress(progress, 1.0, "更新完成")
                    postLog(log, String(format: "主库周更完成：交易日 %d · %d 只 · 耗时 %.1f 秒%@",
                                        m.tradeDate, metaCount, elapsed,
                                        liveRemoved ? " · 已清理旧增量库" : ""))
                    completion(.success(UpdateSummary(tradeDate: m.tradeDate, metaCount: metaCount,
                                                      elapsed: elapsed, liveRemoved: liveRemoved)))
                }
            }
        }
    }

    @MainActor
    private static func remapDetailRouter(metaList: [MetaItem]) {
        var byFile: [String: MetaItem] = [:]
        byFile.reserveCapacity(metaList.count)
        for m in metaList { byFile[m.file] = m }
        let router = DetailRouter.shared
        if let cur = router.item, let next = byFile[cur.file] {
            router.item = next
        }
        let remapped = router.navItems.compactMap { byFile[$0.file] }
        if !remapped.isEmpty { router.navItems = remapped }
        if let cur = router.item,
           let idx = router.navItems.firstIndex(where: { $0.file == cur.file }) {
            router.navIndex = idx
        }
    }

    /// 增量库冲突处理：新主库已覆盖到 trade_date，旧增量库若最新日期未超过新主库则清理（否则旧值会覆盖新主库）；
    /// 若增量库确实更新（最新日期 > 新主库交易日）则保留并继续按「live 覆盖 main」叠加。
    @MainActor
    private static func reconcileLiveOverlay(manifest m: CnbWeeklyManifest,
                                             log: @escaping (String) -> Void,
                                             done: @escaping (Bool) -> Void) {
        guard LiveDataStore.shared.isAvailable else {
            done(false)
            return
        }
        let liveLatest = LiveDataStore.shared.status.latestDate
        if liveLatest > m.tradeDate {
            postLog(log, "增量库最新交易日 \(liveLatest) 晚于新主库 \(m.tradeDate)，保留增量库继续叠加")
            done(false)
            return
        }
        postLog(log, "增量库最新交易日 \(liveLatest <= 0 ? "未知" : String(liveLatest)) 未超过新主库 \(m.tradeDate)，清理旧增量库避免覆盖新主库")
        LiveDataStore.shared.removeOverlayAfterMainDBReplaced { removed in
            if removed.isEmpty {
                postLog(log, "增量库无需清理")
            } else {
                postLog(log, "已清理增量库：\(removed.joined(separator: ", "))")
            }
            done(!removed.isEmpty)
        }
    }

    // MARK: - 分片下载（流式，数据直接喂给解压/哈希）

    private static func downloadChunk(url: URL,
                                      expectedBytes: Int64,
                                      onData: @escaping (Data) throws -> Void,
                                      onProgress: @escaping (Int64) -> Void) throws {
        let sem = DispatchSemaphore(value: 0)
        let box = CnbResultBox<Result<Void, CnbSyncError>>()
        let downloader = ChunkDownloader(url: url, expectedBytes: expectedBytes,
                                         onData: onData, onProgress: onProgress) { err in
            if let err = err {
                box.set(.failure(CnbSyncError(err)))
            } else {
                box.set(.success(()))
            }
            sem.signal()
        }
        downloader.start()
        withExtendedLifetime(downloader) { sem.wait() }
        guard let result = box.get() else {
            throw CnbSyncError("分片下载未返回结果")
        }
        if case .failure(let e) = result {
            throw e
        }
    }

    // MARK: - staged 主库校验

    private static func validateStagedDatabase(path: String, manifest m: CnbWeeklyManifest,
                                               log: @escaping (String) -> Void,
                                               progress: @escaping (Double, String) -> Void) throws {
        postLog(log, "校验 SQLite 完整性（PRAGMA integrity_check）…")
        var handle: OpaquePointer?
        let rc = sqlite3_open_v2(path, &handle, SQLITE_OPEN_READONLY, nil)
        guard rc == SQLITE_OK, let db = handle else {
            if handle != nil { sqlite3_close(handle) }
            throw CnbSyncError("无法打开解压后的主库（rc=\(rc)）")
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 5000)

        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "PRAGMA integrity_check;", -1, &stmt, nil) == SQLITE_OK else {
            throw CnbSyncError("integrity_check 准备失败：\(String(cString: sqlite3_errmsg(db)))")
        }
        var checkRows: [String] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let c = sqlite3_column_text(stmt, 0) { checkRows.append(String(cString: c)) }
        }
        sqlite3_finalize(stmt)
        guard checkRows.count == 1, checkRows[0].lowercased() == "ok" else {
            throw CnbSyncError("SQLite integrity_check 失败：\(checkRows.prefix(3).joined(separator: "; "))")
        }

        let requiredTables = ["meta", "weekly", "monthly", "quarterly", "yearly"]
        for t in requiredTables {
            guard hasTable(db, name: t) else { throw CnbSyncError("新主库缺少表：\(t)") }
        }
        for col in ["id", "file", "code", "name", "type", "first_date", "last_date"] {
            guard hasColumn(db, table: "meta", column: col) else {
                throw CnbSyncError("新主库 meta 缺少列：\(col)")
            }
        }
        for t in ["weekly", "monthly", "quarterly", "yearly"] {
            for col in ["meta_id", "date", "open", "high", "low", "close", "vol", "amo"] {
                guard hasColumn(db, table: t, column: col) else {
                    throw CnbSyncError("新主库 \(t) 缺少列：\(col)")
                }
            }
        }

        let metaCount = countRows(db, table: "meta")
        guard metaCount > 0 else { throw CnbSyncError("新主库 meta 为空") }
        if let expected = m.parser?.metaCount, expected > 0, metaCount != expected {
            throw CnbSyncError("meta 行数不符：清单声明 \(expected)，实际 \(metaCount)")
        }
        if let rows = m.parser?.rows {
            for t in ["weekly", "monthly", "quarterly", "yearly"] {
                if let expected = rows[t], expected > 0 {
                    let actual = countRows(db, table: t)
                    guard actual == expected else {
                        throw CnbSyncError("\(t) 行数不符：清单声明 \(expected)，实际 \(actual)")
                    }
                }
            }
        }
        postLog(log, "SQLite 校验通过：integrity_check=ok · meta=\(metaCount) 只 · 四张周期表行数与清单一致")
        postProgress(progress, 0.92, "主库完整性校验通过（meta \(metaCount) 只）")
    }

    private static func hasTable(_ db: OpaquePointer, name: String) -> Bool {
        var stmt: OpaquePointer?
        let sql = "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ? LIMIT 1;"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return false }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, name, -1, SQLITE_TRANSIENT)
        return sqlite3_step(stmt) == SQLITE_ROW
    }

    private static func hasColumn(_ db: OpaquePointer, table: String, column: String) -> Bool {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "PRAGMA table_info(\(table));", -1, &stmt, nil) == SQLITE_OK else {
            return false
        }
        defer { sqlite3_finalize(stmt) }
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let c = sqlite3_column_text(stmt, 1), String(cString: c) == column { return true }
        }
        return false
    }

    private static func countRows(_ db: OpaquePointer, table: String) -> Int {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT COUNT(*) FROM \(table);", -1, &stmt, nil) == SQLITE_OK else {
            return -1
        }
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else { return -1 }
        return Int(sqlite3_column_int64(stmt, 0))
    }

    // MARK: - 回调 / 工具

    private static func postLog(_ log: @escaping (String) -> Void, _ message: String) {
        DebugLogger.shared.log("[CNB周更] \(message)")
        DispatchQueue.main.async { log(message) }
    }

    private static func postProgress(_ progress: @escaping (Double, String) -> Void,
                                     _ fraction: Double, _ text: String) {
        let f = min(1.0, max(0.0, fraction))
        DispatchQueue.main.async { progress(f, text) }
    }

    static func cleanupStaged() {
        let fm = FileManager.default
        for path in [stagedDBPath, stagedDBPath + "-wal", stagedDBPath + "-shm", stagedDBPath + "-journal"] {
            if fm.fileExists(atPath: path) { try? fm.removeItem(atPath: path) }
        }
    }

    static func freeDiskBytes() -> Int64 {
        guard let attrs = try? FileManager.default.attributesOfFileSystem(forPath: NSHomeDirectory()),
              let n = attrs[.systemFreeSize] as? NSNumber else { return 0 }
        return n.int64Value
    }

    static func formatBytes(_ bytes: Int64) -> String {
        formatBytes(Double(bytes))
    }

    static func formatBytes(_ bytes: Double) -> String {
        if bytes >= 1_000_000_000 {
            return String(format: "%.2f GB", bytes / 1_000_000_000)
        }
        if bytes >= 1_000_000 {
            return String(format: "%.1f MB", bytes / 1_000_000)
        }
        if bytes >= 1_000 {
            return String(format: "%.1f KB", bytes / 1_000)
        }
        return String(format: "%.0f B", bytes)
    }
}

// MARK: - 线程安全结果盒

private nonisolated final class CnbResultBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T?
    func set(_ v: T) { lock.lock(); value = v; lock.unlock() }
    func get() -> T? { lock.lock(); defer { lock.unlock() }; return value }
}

// MARK: - gzip 头解析

private nonisolated enum GzipHeaderParser {
    /// 返回 gzip 头总长度；数据不足返回 nil；非法返回错误。
    static func parse(_ data: Data) throws -> Int? {
        let b = [UInt8](data)
        guard b.count >= 10 else { return nil }
        guard b[0] == 0x1f, b[1] == 0x8b, b[2] == 0x08 else {
            throw CnbSyncError("解压失败：非 gzip 数据（魔数/压缩方法不符）")
        }
        let flg = b[3]
        var i = 10
        if flg & 0x04 != 0 {                 // FEXTRA
            guard b.count >= i + 2 else { return nil }
            let xlen = Int(b[i]) | (Int(b[i + 1]) << 8)
            i += 2
            guard b.count >= i + xlen else { return nil }
            i += xlen
        }
        if flg & 0x08 != 0 {                 // FNAME
            while true {
                guard i < b.count else { return nil }
                let c = b[i]; i += 1
                if c == 0 { break }
            }
        }
        if flg & 0x10 != 0 {                 // FCOMMENT
            while true {
                guard i < b.count else { return nil }
                let c = b[i]; i += 1
                if c == 0 { break }
            }
        }
        if flg & 0x02 != 0 {                 // FHCRC
            guard b.count >= i + 2 else { return nil }
            i += 2
        }
        return i
    }
}

// MARK: - 流式 gzip 解压写入器（Compression COMPRESSION_ZLIB = raw deflate）

private nonisolated final class GzipStreamDecoder {
    private static let outCap = 256 * 1024
    private static let writeThreshold = 1 << 20

    private let stream: UnsafeMutablePointer<compression_stream>
    private let outBuf: UnsafeMutablePointer<UInt8>
    private let fh: FileHandle
    private var hasher = SHA256()
    private var buffer = Data()
    private var initialized = false
    private var destroyed = false
    private var closed = false
    private(set) var ended = false
    private(set) var totalWritten: Int64 = 0

    init(outputPath: String) throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: outputPath) { try fm.removeItem(atPath: outputPath) }
        guard fm.createFile(atPath: outputPath, contents: nil) else {
            throw CnbSyncError("无法创建临时主库文件（磁盘已满或不可写）")
        }
        let handle: FileHandle
        do {
            handle = try FileHandle(forWritingTo: URL(fileURLWithPath: outputPath))
        } catch {
            throw CnbSyncError("无法打开临时主库写入句柄：\(error.localizedDescription)")
        }
        let s = UnsafeMutablePointer<compression_stream>.allocate(capacity: 1)
        let buf = UnsafeMutablePointer<UInt8>.allocate(capacity: Self.outCap)
        let status = compression_stream_init(s, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB)
        guard status == COMPRESSION_STATUS_OK else {
            s.deallocate()
            buf.deallocate()
            try? handle.close()
            throw CnbSyncError("gzip 解压流初始化失败（status=\(status.rawValue)）")
        }
        self.fh = handle
        self.stream = s
        self.outBuf = buf
        self.initialized = true
        self.buffer.reserveCapacity(Self.writeThreshold)
    }

    deinit { destroy() }

    func feed(_ data: Data) throws {
        guard !data.isEmpty, !ended else { return }
        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            stream.pointee.src_ptr = base
            stream.pointee.src_size = raw.count
            try processLoop(flags: 0)
        }
    }

    private func processLoop(flags: Int32) throws {
        while true {
            let beforeSrc = stream.pointee.src_size
            stream.pointee.dst_ptr = outBuf
            stream.pointee.dst_size = Self.outCap
            let status = compression_stream_process(stream, flags)
            let produced = Self.outCap - stream.pointee.dst_size
            if produced > 0 { try emit(produced) }
            if status == COMPRESSION_STATUS_END { ended = true; return }
            if status == COMPRESSION_STATUS_ERROR {
                throw CnbSyncError("gzip 解压失败（解压流错误）")
            }
            if flags == 0 {
                if stream.pointee.src_size == 0 && produced < Self.outCap { return }
                if stream.pointee.src_size > 0 && produced == 0 && stream.pointee.src_size == beforeSrc {
                    throw CnbSyncError("gzip 解压失败（流无进展）")
                }
            } else {
                // FINALIZE 可能先返回 OK 并吐出残余输出（produced > 0），下一次调用才返回 END；
                // 不能因单次 produced < outCap 就提前返回，否则会把完整流误判为“压缩流不完整”
                // （年线等小包实测：FINALIZE 第一次 OK 输出 64KB，第二次才 END）。
                if produced == 0 { return }
            }
        }
    }

    /// 收尾（FINALIZE 冲刷残余输出），返回解压字节数与 sha256；同时关闭输出句柄
    func finish() throws -> (bytes: Int64, sha256: String) {
        if !ended {
            var dummy: UInt8 = 0
            try withUnsafePointer(to: &dummy) { ptr in
                stream.pointee.src_ptr = ptr
                stream.pointee.src_size = 0
                try processLoop(flags: Int32(COMPRESSION_STREAM_FINALIZE.rawValue))
            }
        }
        guard ended else {
            throw CnbSyncError("gzip 解压未正常结束（压缩流不完整）")
        }
        try flushBuffer()
        if !closed {
            try? fh.close()
            closed = true
        }
        let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        return (totalWritten, digest)
    }

    private func emit(_ count: Int) throws {
        guard count > 0 else { return }
        let data = Data(bytes: outBuf, count: count)
        hasher.update(data: data)
        totalWritten += Int64(count)
        buffer.append(data)
        if buffer.count >= Self.writeThreshold { try flushBuffer() }
    }

    private func flushBuffer() throws {
        guard !buffer.isEmpty else { return }
        do {
            try fh.write(contentsOf: buffer)
        } catch {
            throw CnbSyncError("写入临时主库失败：\(error.localizedDescription)")
        }
        buffer.removeAll(keepingCapacity: true)
    }

    func destroy() {
        guard !destroyed else { return }
        destroyed = true
        if initialized { _ = compression_stream_destroy(stream) }
        stream.deallocate()
        outBuf.deallocate()
        if !closed { try? fh.close() }
    }
}

// MARK: - 分片接收器（跳过 gzip 头/尾，逐片流式校验 sha256）

private nonisolated final class GzipChunkSink {
    private let decoder: GzipStreamDecoder
    private let inflateEndOffset: Int64

    private var headerParsed = false
    private var pendingHeader = Data()
    private var globalConsumed: Int64 = 0

    private var chunkHasher = SHA256()
    private var chunkBytes: Int64 = 0
    private var compressedHasher = SHA256()
    private var compressedDigestTaken = false

    init(decoder: GzipStreamDecoder, compressedBytes: Int64) {
        self.decoder = decoder
        self.inflateEndOffset = max(0, compressedBytes - 8)
    }

    func consume(_ data: Data) throws {
        guard !data.isEmpty else { return }
        chunkHasher.update(data: data)
        compressedHasher.update(data: data)
        chunkBytes += Int64(data.count)

        if !headerParsed {
            pendingHeader.append(data)
            if let headerLen = try GzipHeaderParser.parse(pendingHeader) {
                headerParsed = true
                let total = pendingHeader.count
                globalConsumed = Int64(total)
                if headerLen < total {
                    let slice = pendingHeader.subdata(in: headerLen..<total)
                    try feedInflate(slice, startOffset: Int64(headerLen))
                }
                pendingHeader.removeAll(keepingCapacity: false)
            }
            return
        }
        let start = globalConsumed
        globalConsumed += Int64(data.count)
        try feedInflate(data, startOffset: start)
    }

    private func feedInflate(_ data: Data, startOffset: Int64) throws {
        let endOffset = startOffset + Int64(data.count)
        if startOffset >= inflateEndOffset { return }
        let usableEnd = min(endOffset, inflateEndOffset)
        let len = Int(usableEnd - startOffset)
        guard len > 0 else { return }
        if len == data.count {
            try decoder.feed(data)
        } else {
            try decoder.feed(data.prefix(len))
        }
    }

    func finishChunk(expectedBytes: Int64, expectedSHA: String) throws {
        guard headerParsed else {
            throw CnbSyncError("gzip 头解析失败（首片数据不足或格式异常）")
        }
        guard chunkBytes == expectedBytes else {
            throw CnbSyncError("分片大小不符：期望 \(expectedBytes) B，实际 \(chunkBytes) B")
        }
        let actual = chunkHasher.finalize().map { String(format: "%02x", $0) }.joined()
        let expected = expectedSHA.lowercased()
        guard actual == expected else {
            throw CnbSyncError("分片 sha256 不符（期望 \(expected.prefix(12))…，实际 \(actual.prefix(12))…）")
        }
        chunkHasher = SHA256()
        chunkBytes = 0
    }

    func finalizeCompressedDigest() -> String {
        guard !compressedDigestTaken else { return "" }
        compressedDigestTaken = true
        return compressedHasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

// MARK: - URLSession 分片下载器（后台串行 delegate 队列）

/// CNB 是境内直连服务：显式清空代理，避免模拟器/开发机继承系统代理（如 127.0.0.1:10808）
/// 导致大文件下载变慢或卡顿。真机无系统代理时行为不变。
private func makeDirectEphemeralConfig() -> URLSessionConfiguration {
    let cfg = URLSessionConfiguration.ephemeral
    cfg.connectionProxyDictionary = [:]
    return cfg
}

private nonisolated final class ChunkDownloader: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let url: URL
    private let expectedBytes: Int64
    private let onData: (Data) throws -> Void
    private let onProgress: (Int64) -> Void
    private let onFinish: (String?) -> Void

    private var session: URLSession?
    private var task: URLSessionDataTask?
    private var statusCode = -1
    private var received: Int64 = 0
    private var failure: String?
    private var lastReportAt = Date.distantPast
    private var lastReportBytes: Int64 = 0

    init(url: URL, expectedBytes: Int64,
         onData: @escaping (Data) throws -> Void,
         onProgress: @escaping (Int64) -> Void,
         onFinish: @escaping (String?) -> Void) {
        self.url = url
        self.expectedBytes = expectedBytes
        self.onData = onData
        self.onProgress = onProgress
        self.onFinish = onFinish
    }

    func start() {
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        queue.qualityOfService = .userInitiated
        let cfg = makeDirectEphemeralConfig()
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        cfg.timeoutIntervalForRequest = 60
        cfg.timeoutIntervalForResource = 900
        let s = URLSession(configuration: cfg, delegate: self, delegateQueue: queue)
        session = s
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 60)
        req.httpMethod = "GET"
        req.setValue("Kline-iOS", forHTTPHeaderField: "User-Agent")
        let t = s.dataTask(with: req)
        task = t
        t.resume()
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        let code = (response as? HTTPURLResponse)?.statusCode ?? -1
        statusCode = code
        if (200..<300).contains(code) {
            completionHandler(.allow)
        } else {
            failure = "HTTP \(code)"
            completionHandler(.cancel)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard failure == nil else { return }
        received += Int64(data.count)
        if received > expectedBytes {
            failure = "分片大小超出清单声明（> \(expectedBytes) B）"
            dataTask.cancel()
            return
        }
        do {
            try onData(data)
        } catch {
            failure = (error as? CnbSyncError)?.message ?? error.localizedDescription
            dataTask.cancel()
            return
        }
        let now = Date()
        if now.timeIntervalSince(lastReportAt) >= 0.2 || received - lastReportBytes >= 2_000_000 {
            lastReportAt = now
            lastReportBytes = received
            onProgress(received)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if failure == nil {
            if let error = error {
                let ns = error as NSError
                if ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled {
                    failure = "下载被取消"
                } else {
                    failure = "下载失败：\(error.localizedDescription)"
                }
            } else if !(200..<300).contains(statusCode) {
                failure = "HTTP \(statusCode)"
            } else if received != expectedBytes {
                failure = "分片大小不符（期望 \(expectedBytes) B，收到 \(received) B）"
            }
        }
        onProgress(received)
        session.finishTasksAndInvalidate()
        onFinish(failure)
    }
}

// MARK: - CNB 指标缓存下载（indicator-cache 分支：manifest + gzip 分片 → 解压 → 替换 Documents/IndicatorCache）

nonisolated enum CnbIndicatorCacheSync {
    static let baseURLString = "https://cnb.cool/sunchuquin/kline-data/-/git/raw/indicator-cache/"
    static let cacheDirName = "IndicatorCache"

    nonisolated struct UpdateSummary: Sendable {
        let entryCount: Int
        let decodedBytes: Int64
        let elapsed: TimeInterval
    }

    private static let workQueue = DispatchQueue(label: "com.sunck.kline.cnb.indicatorcache.sync",
                                                 qos: .userInitiated)

    private static var workDir: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("CnbIndicatorCache", isDirectory: true)
    }
    private static var stagingDir: URL { workDir.appendingPathComponent("staging", isDirectory: true) }
    private static var oldDir: URL { workDir.appendingPathComponent("old", isDirectory: true) }
    private static var cacheDir: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(cacheDirName, isDirectory: true)
    }

    static func performUpdate(index: CnbWeeklySync.CnbIndicatorCacheIndex,
                              log: @escaping (String) -> Void,
                              progress: @escaping (Double, String) -> Void,
                              completion: @escaping (Result<UpdateSummary, String>) -> Void) {
        workQueue.async {
            let startedAt = Date()
            do {
                let prepared = try runPrepare(index: index, log: log, progress: progress)
                DispatchQueue.main.async {
                    applyReplacement(index: index, decodedBytes: prepared.decodedBytes,
                                     datasetFingerprint: prepared.datasetFingerprint,
                                     startedAt: startedAt, log: log, progress: progress, completion: completion)
                }
            } catch {
                cleanupStaging()
                let msg = (error as? CnbSyncError)?.message ?? error.localizedDescription
                postLog(log, "指标缓存更新失败：\(msg)")
                DispatchQueue.main.async { completion(.failure(msg)) }
            }
        }
    }

    /// 后台：磁盘检查 → 下载 manifest + 各 pack 的 gzip 分片（流式解压到 staging）→ 分片 sha256 / 解压大小校验。
    private static func runPrepare(index: CnbWeeklySync.CnbIndicatorCacheIndex,
                                   log: @escaping (String) -> Void,
                                   progress: @escaping (Double, String) -> Void) throws -> (decodedBytes: Int64, datasetFingerprint: String?) {
        let fm = FileManager.default
        try fm.createDirectory(at: workDir, withIntermediateDirectories: true)
        cleanupStaging()
        try fm.createDirectory(at: stagingDir, withIntermediateDirectories: true)

        let free = CnbWeeklySync.freeDiskBytes()
        let need = index.originalPackBytes + 256 * 1024 * 1024
        postLog(log, "磁盘空间：可用 \(CnbWeeklySync.formatBytes(free))，至少需要 \(CnbWeeklySync.formatBytes(need))（解压后 \(CnbWeeklySync.formatBytes(index.originalPackBytes)) + 余量）")
        guard free >= need else {
            throw CnbSyncError("磁盘空间不足：可用 \(CnbWeeklySync.formatBytes(free))，至少需要 \(CnbWeeklySync.formatBytes(need))")
        }

        let ts = Int(Date().timeIntervalSince1970)
        guard let manifestFile = index.files.first(where: { $0.name == "manifest.json" }) else {
            throw CnbSyncError("缓存索引缺少 manifest.json 条目")
        }
        guard let manifestURL = URL(string: baseURLString + "manifest.json?t=\(ts)") else {
            throw CnbSyncError("manifest URL 非法")
        }
        postProgress(progress, 0.02, "下载指标缓存清单（\(CnbWeeklySync.formatBytes(manifestFile.size))）…")
        postLog(log, "下载 manifest.json（\(CnbWeeklySync.formatBytes(manifestFile.size))）")
        let manifestPath = stagingDir.appendingPathComponent("manifest.json").path
        let manifestSHA = try downloadFile(url: manifestURL, expectedBytes: manifestFile.size, to: manifestPath)
        guard manifestSHA == manifestFile.sha256.lowercased() else {
            throw CnbSyncError("manifest.json sha256 不符（期望 \(manifestFile.sha256.prefix(12))…，实际 \(manifestSHA.prefix(12))…）")
        }
        postLog(log, "manifest.json 下载完成，sha256 校验通过")
        let manifestInfo = parseManifestInfo(manifestPath: manifestPath)
        let packMaxEnd = manifestInfo.maxEnd

        let packNames = index.packs.keys.sorted()
        guard !packNames.isEmpty else { throw CnbSyncError("缓存索引未声明任何 pack") }
        let shardTotal = packNames.reduce(Int64(0)) { $0 + (index.packs[$1]?.gzSize ?? 0) }
        let totalCompressed = max(1, (index.compressedShardBytes ?? shardTotal) + manifestFile.size)
        var doneBytes: Int64 = manifestFile.size
        var decodedTotal: Int64 = 0

        for (packIdx, packName) in packNames.enumerated() {
            guard let pack = index.packs[packName], !pack.shards.isEmpty else { continue }
            let declaredShardBytes = pack.shards.reduce(Int64(0)) { $0 + $1.size }
            guard declaredShardBytes == pack.gzSize else {
                throw CnbSyncError("\(pack.originalPack) 分片大小之和与 gzSize 不符")
            }
            let outPath = stagingDir.appendingPathComponent(pack.originalPack).path
            let decoder = try GzipStreamDecoder(outputPath: outPath)
            defer { decoder.destroy() }
            let sink = GzipChunkSink(decoder: decoder, compressedBytes: pack.gzSize)
            postLog(log, "下载 \(pack.originalPack)（\(pack.shards.count) 片 / 压缩 \(CnbWeeklySync.formatBytes(pack.gzSize))）")
            for (shardIdx, shard) in pack.shards.enumerated() {
                guard let url = URL(string: baseURLString + shard.name + "?t=\(ts)") else {
                    throw CnbSyncError("分片 URL 非法：\(shard.name)")
                }
                let shardStart = doneBytes
                let onData: (Data) throws -> Void = { try sink.consume($0) }
                let onProgress: (Int64) -> Void = { received in
                    let done = min(totalCompressed, shardStart + received)
                    let ratio = Double(done) / Double(totalCompressed)
                    postProgress(progress, 0.02 + 0.93 * ratio,
                                 "下载指标缓存 \(packIdx + 1)/\(packNames.count)：\(pack.originalPack) 分片 \(shardIdx + 1)/\(pack.shards.count)（\(Int(ratio * 100))%）")
                }
                try downloadChunk(url: url, expectedBytes: shard.size, onData: onData, onProgress: onProgress)
                try sink.finishChunk(expectedBytes: shard.size, expectedSHA: shard.sha256)
                doneBytes += shard.size
                postLog(log, "\(shard.name) 下载完成，sha256 校验通过")
            }
            let (decodedBytes, _) = try decoder.finish()
            if let needBytes = packMaxEnd[pack.originalPack], needBytes > 0, decodedBytes < needBytes {
                throw CnbSyncError("\(pack.originalPack) 解压大小不足：期望 ≥ \(needBytes) B，实际 \(decodedBytes) B")
            }
            decodedTotal += decodedBytes
            postLog(log, "\(pack.originalPack) 解压完成（\(CnbWeeklySync.formatBytes(decodedBytes))）")
        }
        postProgress(progress, 0.96, "指标缓存下载与校验完成，准备替换…")
        return (decodedTotal, manifestInfo.datasetFingerprint)
    }

    /// 主线程：先校验缓存数据指纹与本地主库一致（忽略 build/baseline），再原子替换 Documents/IndicatorCache
    /// （旧目录暂存 → 换入 → 删除旧目录；失败回滚）并重载磁盘索引。
    @MainActor
    private static func applyReplacement(index: CnbWeeklySync.CnbIndicatorCacheIndex,
                                         decodedBytes: Int64,
                                         datasetFingerprint: String?,
                                         startedAt: Date,
                                         log: @escaping (String) -> Void,
                                         progress: @escaping (Double, String) -> Void,
                                         completion: @escaping (Result<UpdateSummary, String>) -> Void) {
        // 先比对数据指纹：缓存若与本地主库不是同一份数据（例如 CNB 缓存对应旧主库），直接拒绝、不替换本地缓存
        if let remoteFP = datasetFingerprint {
            let localFP = IndicatorDiskCache.computeDatasetFingerprint()
            guard IndicatorDiskCache.dataFingerprintMatches(local: localFP, remote: remoteFP) else {
                cleanupStaging()
                let msg = "CNB 指标缓存与本地主库数据不匹配（缓存与本地主库不是同一份数据），未替换本地缓存；请先更新主库或等待 CNB 重算缓存"
                postLog(log, msg)
                completion(.failure(msg))
                return
            }
        }
        postProgress(progress, 0.97, "替换本地指标缓存…")
        let fm = FileManager.default
        let targetDir = cacheDir
        let staging = stagingDir
        let old = oldDir
        do {
            try fm.createDirectory(at: workDir, withIntermediateDirectories: true)
            if fm.fileExists(atPath: old.path) { try fm.removeItem(at: old) }
            let hadOld = fm.fileExists(atPath: targetDir.path)
            if hadOld { try fm.moveItem(at: targetDir, to: old) }
            do {
                try fm.moveItem(at: staging, to: targetDir)
            } catch {
                if hadOld { try? fm.moveItem(at: old, to: targetDir) }
                throw error
            }
            if hadOld { try? fm.removeItem(at: old) }
            let reloaded = ChartCacheStore.shared.reloadFromDiskAfterExternalReplace()
            guard reloaded else {
                let msg = "指标缓存替换后校验失败（缓存已被清理）：请确认主库与缓存匹配"
                postLog(log, msg)
                completion(.failure(msg))
                return
            }
            let elapsed = Date().timeIntervalSince(startedAt)
            let entryCount = index.entryCount ?? 0
            postProgress(progress, 1.0, "指标缓存已更新")
            postLog(log, String(format: "指标缓存更新完成：%d 条 · %@ · 耗时 %.1f 秒",
                                entryCount, CnbWeeklySync.formatBytes(decodedBytes), elapsed))
            completion(.success(UpdateSummary(entryCount: entryCount, decodedBytes: decodedBytes, elapsed: elapsed)))
        } catch {
            cleanupStaging()
            let msg = "替换指标缓存失败：\(error.localizedDescription)"
            postLog(log, msg)
            completion(.failure(msg))
        }
    }

    // MARK: 下载辅助

    private static func downloadChunk(url: URL,
                                      expectedBytes: Int64,
                                      onData: @escaping (Data) throws -> Void,
                                      onProgress: @escaping (Int64) -> Void) throws {
        let sem = DispatchSemaphore(value: 0)
        let box = CnbResultBox<Result<Void, CnbSyncError>>()
        let downloader = ChunkDownloader(url: url, expectedBytes: expectedBytes,
                                         onData: onData, onProgress: onProgress) { err in
            if let err = err {
                box.set(.failure(CnbSyncError(err)))
            } else {
                box.set(.success(()))
            }
            sem.signal()
        }
        downloader.start()
        withExtendedLifetime(downloader) { sem.wait() }
        guard let result = box.get() else { throw CnbSyncError("下载未返回结果") }
        if case .failure(let e) = result { throw e }
    }

    private static func downloadFile(url: URL, expectedBytes: Int64, to path: String) throws -> String {
        let fm = FileManager.default
        if fm.fileExists(atPath: path) { try? fm.removeItem(atPath: path) }
        guard fm.createFile(atPath: path, contents: nil) else {
            throw CnbSyncError("无法创建临时文件：\(URL(fileURLWithPath: path).lastPathComponent)")
        }
        let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
        defer { try? handle.close() }
        var hasher = SHA256()
        let onData: (Data) throws -> Void = { data in
            hasher.update(data: data)
            try handle.write(contentsOf: data)
        }
        try downloadChunk(url: url, expectedBytes: expectedBytes, onData: onData, onProgress: { _ in })
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// 从缓存 manifest 取数据指纹，并计算每个 pack 需要的最大字节（entries 的 offset+length 最大值）
    private static func parseManifestInfo(manifestPath: String) -> (maxEnd: [String: Int64], datasetFingerprint: String?) {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: manifestPath)),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return ([:], nil) }
        let fp = obj["datasetFingerprint"] as? String
        guard let packFiles = obj["packFiles"] as? [String: String],
              let entries = obj["entries"] as? [[String: Any]] else { return ([:], fp) }
        var out: [String: Int64] = [:]
        for e in entries {
            guard let period = e["period"] as? String,
                  let file = packFiles[period],
                  let offset = (e["offset"] as? NSNumber)?.int64Value,
                  let length = (e["length"] as? NSNumber)?.int64Value else { continue }
            out[file] = max(out[file] ?? 0, offset + length)
        }
        return (out, fp)
    }

    private static func cleanupStaging() {
        let fm = FileManager.default
        if fm.fileExists(atPath: stagingDir.path) { try? fm.removeItem(at: stagingDir) }
    }

    private static func postLog(_ log: @escaping (String) -> Void, _ message: String) {
        DebugLogger.shared.log("[CNB指标缓存] \(message)")
        // 缓存更新日志始终写入 metrics 文件：DebugLogger 文件日志开关默认关闭，
        // 失败时也能在沙盒 full_warmup_metrics.log 里看到具体卡在哪一步。
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "HH:mm:ss.SSS"
        let line = "\(f.string(from: Date())) [CNB指标缓存] \(message)\n"
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let url = docs.appendingPathComponent("full_warmup_metrics.log")
        if let data = line.data(using: .utf8) {
            if FileManager.default.fileExists(atPath: url.path) {
                if let h = try? FileHandle(forWritingTo: url) {
                    defer { try? h.close() }
                    h.seekToEndOfFile()
                    h.write(data)
                }
            } else {
                try? data.write(to: url, options: .atomic)
            }
        }
        DispatchQueue.main.async { log(message) }
    }

    private static func postProgress(_ progress: @escaping (Double, String) -> Void,
                                     _ fraction: Double, _ text: String) {
        let f = min(1.0, max(0.0, fraction))
        DispatchQueue.main.async { progress(f, text) }
    }
}
