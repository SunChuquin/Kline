//
//  ConfigCloudSync.swift
//  Kline
//
//  CNB 配置云同步：把 CNB 仓库的一个独立分支（默认 app-config）当作配置数据云服务器。
//  令牌文件固定放在 Documents/cnb_token.txt（支持 `Token: <令牌>` 行或首行裸令牌；
//  可选 `Git Username:` / `Repo:` / `Branch:` 行覆盖默认值）。
//
//  云端分支结构：
//    manifest.json                     ← schema / version / updatedAt / deviceId / files{sha256,size}
//    Favorites/favorites.json          ← 与本地 Documents 相对路径一一对应
//    Simulation/sim.json
//    Layouts/*.json
//    Market/market_columns.json
//    ChartCombos.json
//    indicator/**/*.tdx、formula/picker/*.tdx、formula/strategy/*.tdx
//
//  五种模式（文件级三方合并，base 为上次同步时的云端快照）：
//    上传：本地覆盖云端（orphan commit 强推独立分支）
//    下载：云端覆盖本地（校验 sha256/size 后原子覆盖，删除云端不存在的受管文件）
//    合并：拉取云端并保留本地（冲突本地优先，只写本地，不推送）
//    同步：提交本地到云端（冲突云端优先，强推合并结果）
//    自动：先合并再上传（冲突本地优先，强推合并结果）
//

import Foundation
import Combine

// MARK: - 常量

nonisolated enum ConfigCloudConstants {
    static let tokenFileName = "cnb_token.txt"
    static let defaultUsername = "cnb"
    static let defaultRepo = "sunchuquin/kline-data"
    static let defaultBranch = "app-config"
    static let manifestPath = "manifest.json"
    /// 不在联机同步 4 类里、但纳入配置云同步的额外配置文件（Documents 相对路径）
    static let marketColumnsPath = "Market/market_columns.json"
    static let chartCombosPath = "ChartCombos.json"
    static let schemaVersion = 1
    static let maxFileBytes = 16 * 1024 * 1024
    static let maxTotalBytes = 64 * 1024 * 1024
}

// MARK: - 模型

nonisolated struct ConfigCloudFileMeta: Codable, Equatable, Sendable {
    let sha256: String
    let size: Int
}

nonisolated struct ConfigCloudManifest: Codable, Equatable, Sendable {
    let schema: Int
    let version: Int64
    let updatedAt: String
    let deviceId: String
    let files: [String: ConfigCloudFileMeta]
}

/// 本地保存的上次同步基线（base = 上次成功同步时云端的分支快照）
nonisolated struct ConfigCloudBaseState: Codable, Sendable {
    var schema: Int
    var commit: String?
    var version: Int64
    var updatedAt: String
    var files: [String: Data]
}

nonisolated struct ConfigCloudSnapshot: Sendable {
    let manifest: ConfigCloudManifest
    let files: [String: Data]
    let commitSHA: String
}

nonisolated struct ConfigCloudTokenConfig: Sendable {
    let token: String
    let username: String
    let repo: String
    let branch: String
}

nonisolated struct ConfigCloudMergeResult: Sendable {
    let merged: [String: Data]
    let conflicts: [String]
}

// MARK: - 核心引擎（无 UI 状态）

nonisolated enum ConfigCloudSyncEngine {

    // MARK: 受管配置路径

    /// 是否属于可同步的配置（联机同步 4 类 + 行情列配置 + 图表组合；不含主库 tdx.db）
    static func isManagedConfigPath(_ path: String) -> Bool {
        if path == "Favorites/favorites.json"
            || path == "Simulation/sim.json"
            || path == ConfigCloudConstants.marketColumnsPath
            || path == ConfigCloudConstants.chartCombosPath {
            return true
        }
        if path.hasPrefix("Layouts/") {
            let rest = String(path.dropFirst("Layouts/".count))
            return !rest.isEmpty && !rest.contains("/") && rest.hasSuffix(".json")
        }
        if path.hasPrefix("indicator/") {
            let rest = String(path.dropFirst("indicator/".count))
            return !rest.isEmpty && rest.hasSuffix(".tdx")
        }
        if path.hasPrefix("formula/picker/") {
            let rest = String(path.dropFirst("formula/picker/".count))
            return !rest.isEmpty && !rest.contains("/") && rest.hasSuffix(".tdx")
        }
        if path.hasPrefix("formula/strategy/") {
            let rest = String(path.dropFirst("formula/strategy/".count))
            return !rest.isEmpty && !rest.contains("/") && rest.hasSuffix(".tdx")
        }
        return false
    }

    // MARK: 令牌文件解析

    static func isValidRepo(_ repo: String) -> Bool {
        let parts = repo.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return false }
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_.")
        for p in parts {
            guard !p.isEmpty, p != ".", p != "..",
                  p.unicodeScalars.allSatisfy({ allowed.contains($0) }) else { return false }
        }
        return true
    }

    static func isValidBranch(_ branch: String) -> Bool {
        guard !branch.isEmpty, branch.count <= 128 else { return false }
        if branch.hasPrefix("-") || branch.hasPrefix("/") || branch.hasSuffix("/") { return false }
        let forbidden = ["..", " ", "~", "^", ":", "?", "*", "[", "\\", "\0"]
        for f in forbidden where branch.contains(f) { return false }
        return true
    }

    /// 解析 Documents/cnb_token.txt；失败抛 ConfigCloudError（错误信息不含令牌内容）
    static func loadTokenConfig(docs: URL) throws -> ConfigCloudTokenConfig {
        let url = docs.appendingPathComponent(ConfigCloudConstants.tokenFileName)
        guard let text = try? String(contentsOf: url, encoding: .utf8) else {
            throw ConfigCloudError("未找到令牌文件：Documents/\(ConfigCloudConstants.tokenFileName)")
        }
        var token: String?
        var username = ConfigCloudConstants.defaultUsername
        var repo = ConfigCloudConstants.defaultRepo
        var branch = ConfigCloudConstants.defaultBranch

        for rawLine in text.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty || line.hasPrefix("#") { continue }
            if let colon = line.firstIndex(of: ":") {
                let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                switch key {
                case "token":
                    if token == nil, !value.isEmpty { token = value }
                case "git username", "username":
                    if !value.isEmpty { username = value }
                case "repo":
                    if !value.isEmpty { repo = value }
                case "branch":
                    if !value.isEmpty { branch = value }
                default:
                    break
                }
            } else if token == nil {
                token = line
            }
        }
        guard let tk = token, !tk.isEmpty, !tk.contains(where: { $0.isWhitespace }) else {
            throw ConfigCloudError("令牌文件内容无效：需要 `Token: <令牌>` 或首行令牌")
        }
        guard !username.isEmpty, !username.contains(where: { $0.isWhitespace || $0 == ":" }) else {
            throw ConfigCloudError("令牌文件中的 Git Username 无效")
        }
        guard isValidRepo(repo) else {
            throw ConfigCloudError("令牌文件中的 Repo 格式无效（应为 owner/name）")
        }
        guard isValidBranch(branch) else {
            throw ConfigCloudError("令牌文件中的 Branch 格式无效")
        }
        return ConfigCloudTokenConfig(token: tk, username: username, repo: repo, branch: branch)
    }

    // MARK: 本地快照

    /// 读取当前本地受管配置（Documents 相对路径 → 内容）
    static func localSnapshot(docs: URL) -> [String: Data] {
        var out: [String: Data] = [:]
        for entry in LANSyncSupport.configFileEntries(docs: docs) {
            let url = docs.appendingPathComponent(entry.path)
            if let data = try? Data(contentsOf: url) {
                out[entry.path] = data
            }
        }
        // 额外受管配置：行情表列配置 / 图表组合（文件不存在时不进入快照）
        for rel in [ConfigCloudConstants.marketColumnsPath, ConfigCloudConstants.chartCombosPath] {
            let url = docs.appendingPathComponent(rel)
            if let data = try? Data(contentsOf: url) {
                out[rel] = data
            }
        }
        return out
    }

    /// 把目标快照写入本地（原子覆盖变化文件、删除目标中不存在的受管文件）
    @discardableResult
    static func applySnapshot(_ target: [String: Data], docs: URL) throws -> (written: [String], deleted: [String]) {
        let fm = FileManager.default
        let current = localSnapshot(docs: docs)
        var written: [String] = []
        var deleted: [String] = []

        for path in current.keys.sorted() where target[path] == nil {
            guard isManagedConfigPath(path) else { continue }
            let url = docs.appendingPathComponent(path)
            if fm.fileExists(atPath: url.path) {
                try fm.removeItem(at: url)
                deleted.append(path)
            }
        }
        for path in target.keys.sorted() {
            guard let data = target[path] else { continue }
            guard isManagedConfigPath(path) else { continue }
            if current[path] == data { continue }
            _ = try GitPackBuilder.validatedComponents(path)
            let url = docs.appendingPathComponent(path)
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url, options: .atomic)
            written.append(path)
        }
        return (written, deleted)
    }

    // MARK: manifest

    static func makeManifest(files: [String: Data],
                             version: Int64,
                             deviceId: String) -> ConfigCloudManifest {
        var metas: [String: ConfigCloudFileMeta] = [:]
        for (path, data) in files {
            metas[path] = ConfigCloudFileMeta(sha256: GitPackCrypto.sha256Hex(data), size: data.count)
        }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return ConfigCloudManifest(schema: ConfigCloudConstants.schemaVersion,
                                   version: version,
                                   updatedAt: formatter.string(from: Date()),
                                   deviceId: deviceId,
                                   files: metas)
    }

    static func encodeManifest(_ manifest: ConfigCloudManifest) throws -> Data {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        do {
            return try enc.encode(manifest)
        } catch {
            throw ConfigCloudError("云端 manifest 编码失败：\(error.localizedDescription)")
        }
    }

    static func decodeManifest(_ data: Data) throws -> ConfigCloudManifest {
        let manifest: ConfigCloudManifest
        do {
            manifest = try JSONDecoder().decode(ConfigCloudManifest.self, from: data)
        } catch {
            throw ConfigCloudError("云端 manifest 解析失败：\(error.localizedDescription)")
        }
        guard manifest.schema == ConfigCloudConstants.schemaVersion else {
            throw ConfigCloudError("云端配置 schema 不受支持（\(manifest.schema)）")
        }
        var total = 0
        for (path, meta) in manifest.files {
            guard isManagedConfigPath(path) else {
                throw ConfigCloudError("云端 manifest 含不允许的路径：\(path)")
            }
            _ = try GitPackBuilder.validatedComponents(path)
            guard meta.size >= 0, meta.size <= ConfigCloudConstants.maxFileBytes else {
                throw ConfigCloudError("云端文件大小超出限制：\(path)")
            }
            guard meta.sha256.count == 64, GitPackCrypto.bytes(fromHex: meta.sha256) != nil else {
                throw ConfigCloudError("云端文件校验值非法：\(path)")
            }
            total += meta.size
            guard total <= ConfigCloudConstants.maxTotalBytes else {
                throw ConfigCloudError("云端配置总大小超出限制")
            }
        }
        return manifest
    }

    static func nextVersion(previous: Int64) -> Int64 {
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        return max(now, previous + 1)
    }

    // MARK: 本地基线

    static func baseStateURL() -> URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("ConfigCloudSync", isDirectory: true)
            .appendingPathComponent("base.json")
    }

    static func loadBaseState() -> ConfigCloudBaseState {
        let url = baseStateURL()
        guard let data = try? Data(contentsOf: url),
              let state = try? JSONDecoder().decode(ConfigCloudBaseState.self, from: data) else {
            return ConfigCloudBaseState(schema: ConfigCloudConstants.schemaVersion,
                                        commit: nil, version: 0, updatedAt: "", files: [:])
        }
        return state
    }

    static func saveBaseState(_ state: ConfigCloudBaseState) throws {
        let url = baseStateURL()
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            let enc = JSONEncoder()
            enc.outputFormatting = [.sortedKeys]
            try enc.encode(state).write(to: url, options: .atomic)
        } catch {
            throw ConfigCloudError("保存本地同步基线失败：\(error.localizedDescription)")
        }
    }

    // MARK: 云端读取

    /// 读取云端配置快照；分支不存在（manifest 404 且无分支引用）返回 nil。
    /// 校验失败/读取期间分支变化自动重试一次。
    static func fetchCloudSnapshot(config: ConfigCloudTokenConfig) async throws -> ConfigCloudSnapshot? {
        var lastError: ConfigCloudError?
        for attempt in 0..<2 {
            do {
                return try await fetchCloudSnapshotOnce(config: config)
            } catch let e as ConfigCloudError {
                lastError = e
                if attempt == 0 && e.retryable { continue }
                throw e
            }
        }
        throw lastError ?? ConfigCloudError("云端配置读取失败")
    }

    private static func fetchCloudSnapshotOnce(config: ConfigCloudTokenConfig) async throws -> ConfigCloudSnapshot? {
        let refs = try await ConfigCloudGitClient.fetchRefs(repo: config.repo,
                                                             username: config.username,
                                                             token: config.token)
        let branchRef = "refs/heads/\(config.branch)"
        let head = refs.refs[branchRef]
        let bust = Int64(Date().timeIntervalSince1970 * 1000)
        let manifestData = try await ConfigCloudGitClient.fetchRaw(repo: config.repo,
                                                                   branch: config.branch,
                                                                   path: ConfigCloudConstants.manifestPath,
                                                                   bust: bust)
        guard let manifestData = manifestData else {
            if head == nil { return nil }
            throw ConfigCloudError("云端分支 \(config.branch) 存在但缺少 manifest.json")
        }
        guard let commitSHA = head else {
            throw ConfigCloudError("云端分支 \(config.branch) 引用缺失，无法确定版本")
        }
        let manifest = try decodeManifest(manifestData)
        let files = try await downloadFiles(manifest: manifest, config: config, bust: bust)

        // 下载期间云端若被其他设备更新，放弃本次结果并重试
        let refsAfter = try await ConfigCloudGitClient.fetchRefs(repo: config.repo,
                                                                 username: config.username,
                                                                 token: config.token)
        if refsAfter.refs[branchRef] != commitSHA {
            throw ConfigCloudError("云端配置在读取期间发生变化，请重试", retryable: true)
        }
        return ConfigCloudSnapshot(manifest: manifest, files: files, commitSHA: commitSHA)
    }

    private static func downloadFiles(manifest: ConfigCloudManifest,
                                      config: ConfigCloudTokenConfig,
                                      bust: Int64) async throws -> [String: Data] {
        let paths = manifest.files.keys.sorted()
        var out: [String: Data] = [:]
        let batchSize = 5
        var index = 0
        while index < paths.count {
            let batch = Array(paths[index..<min(index + batchSize, paths.count)])
            index += batchSize
            try await withThrowingTaskGroup(of: (String, Data).self) { group in
                for path in batch {
                    guard let meta = manifest.files[path] else { continue }
                    group.addTask {
                        guard let data = try await ConfigCloudGitClient.fetchRaw(repo: config.repo,
                                                                                  branch: config.branch,
                                                                                  path: path,
                                                                                  bust: bust) else {
                            throw ConfigCloudError("云端缺少清单中的文件：\(path)", retryable: true)
                        }
                        guard data.count == meta.size,
                              GitPackCrypto.sha256Hex(data) == meta.sha256.lowercased() else {
                            throw ConfigCloudError("云端文件校验失败：\(path)", retryable: true)
                        }
                        return (path, data)
                    }
                }
                for try await (path, data) in group {
                    out[path] = data
                }
            }
            // 批次间轻微退避，避免大量指标文件下载触发 CNB raw 限流（429）
            if index < paths.count {
                try? await Task.sleep(nanoseconds: 60_000_000)
            }
        }
        return out
    }

    // MARK: 三方合并（文件级）

    /// base/local/cloud 三方合并：
    /// - local == cloud → 取该值
    /// - 只有一方相对 base 变化 → 取变化方
    /// - 双方都变化且不同 → 冲突，按 localWins 取本地或云端
    static func mergeSnapshots(base: [String: Data],
                               local: [String: Data],
                               cloud: [String: Data],
                               localWins: Bool) -> ConfigCloudMergeResult {
        let paths = Set(base.keys).union(local.keys).union(cloud.keys).sorted()
        var merged: [String: Data] = [:]
        var conflicts: [String] = []
        for path in paths {
            let b = base[path]
            let l = local[path]
            let c = cloud[path]
            let result: Data?
            if l == c {
                result = l
            } else if l == b {
                result = c
            } else if c == b {
                result = l
            } else {
                conflicts.append(path)
                result = localWins ? l : c
            }
            if let r = result { merged[path] = r }
        }
        return ConfigCloudMergeResult(merged: merged, conflicts: conflicts)
    }

    // MARK: 执行入口

    static func execute(_ mode: ConfigCloudSyncMode) async throws -> String {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let config = try loadTokenConfig(docs: docs)
        let local = localSnapshot(docs: docs)
        let baseState = loadBaseState()

        switch mode {
        case .upload:
            return try await upload(config: config, docs: docs, local: local, baseState: baseState)
        case .download:
            return try await download(config: config, docs: docs)
        case .merge:
            return try await merge(config: config, docs: docs, local: local, base: baseState.files)
        case .sync:
            return try await mergeAndPush(config: config, docs: docs, local: local,
                                          baseState: baseState, localWins: false, label: "同步")
        case .auto:
            return try await mergeAndPush(config: config, docs: docs, local: local,
                                          baseState: baseState, localWins: true, label: "自动")
        }
    }

    // MARK: 上传

    private static func upload(config: ConfigCloudTokenConfig,
                               docs: URL,
                               local: [String: Data],
                               baseState: ConfigCloudBaseState) async throws -> String {
        let version = nextVersion(previous: baseState.version)
        let manifest = makeManifest(files: local, version: version, deviceId: LANSyncSupport.deviceUniqueID)
        let manifestData = try encodeManifest(manifest)
        var commitFiles = local
        commitFiles[ConfigCloudConstants.manifestPath] = manifestData
        let built = try GitPackBuilder.buildCommit(files: commitFiles, message: "config upload v\(version)")

        let refs = try await ConfigCloudGitClient.fetchRefs(repo: config.repo,
                                                            username: config.username,
                                                            token: config.token)
        let old = refs.refs["refs/heads/\(config.branch)"]
        try await ConfigCloudGitClient.push(repo: config.repo, branch: config.branch,
                                            oldSHA: old, newSHA: built.commitSHA, pack: built.pack,
                                            username: config.username, token: config.token)
        try saveBaseState(ConfigCloudBaseState(schema: ConfigCloudConstants.schemaVersion,
                                               commit: built.commitSHA, version: version,
                                               updatedAt: manifest.updatedAt, files: local))
        return "已上传 \(local.count) 个配置（版本 \(version)）"
    }

    // MARK: 下载

    private static func download(config: ConfigCloudTokenConfig, docs: URL) async throws -> String {
        guard let cloud = try await fetchCloudSnapshot(config: config) else {
            throw ConfigCloudError("云端分支 \(config.branch) 尚无配置，请先上传")
        }
        let diff = try applySnapshot(cloud.files, docs: docs)
        try saveBaseState(ConfigCloudBaseState(schema: ConfigCloudConstants.schemaVersion,
                                               commit: cloud.commitSHA, version: cloud.manifest.version,
                                               updatedAt: cloud.manifest.updatedAt, files: cloud.files))
        if !diff.written.isEmpty || !diff.deleted.isEmpty {
            await reloadStores()
        }
        return "已下载云端配置（版本 \(cloud.manifest.version)）：写入 \(diff.written.count)，删除 \(diff.deleted.count)"
    }

    // MARK: 合并（只写本地，本地优先）

    private static func merge(config: ConfigCloudTokenConfig,
                              docs: URL,
                              local: [String: Data],
                              base: [String: Data]) async throws -> String {
        guard let cloud = try await fetchCloudSnapshot(config: config) else {
            try saveBaseState(ConfigCloudBaseState(schema: ConfigCloudConstants.schemaVersion,
                                                   commit: nil, version: 0, updatedAt: "", files: [:]))
            return "云端尚无配置，已保留本地"
        }
        let outcome = mergeSnapshots(base: base, local: local, cloud: cloud.files, localWins: true)
        let diff = try applySnapshot(outcome.merged, docs: docs)
        // base 更新为云端快照：本地相对云端的差异（含本地优先解决结果）保留，便于后续上传/同步
        try saveBaseState(ConfigCloudBaseState(schema: ConfigCloudConstants.schemaVersion,
                                               commit: cloud.commitSHA, version: cloud.manifest.version,
                                               updatedAt: cloud.manifest.updatedAt, files: cloud.files))
        if !diff.written.isEmpty || !diff.deleted.isEmpty {
            await reloadStores()
        }
        return "已合并（本地优先）：写入 \(diff.written.count)，删除 \(diff.deleted.count)，冲突 \(outcome.conflicts.count)"
    }

    // MARK: 同步 / 自动（合并后强推）

    private static func mergeAndPush(config: ConfigCloudTokenConfig,
                                     docs: URL,
                                     local: [String: Data],
                                     baseState: ConfigCloudBaseState,
                                     localWins: Bool,
                                     label: String) async throws -> String {
        let cloud = try await fetchCloudSnapshot(config: config)
        let cloudFiles = cloud?.files ?? [:]
        let cloudVersion = cloud?.manifest.version ?? 0
        let cloudCommit = cloud?.commitSHA
        let outcome = mergeSnapshots(base: baseState.files, local: local, cloud: cloudFiles, localWins: localWins)

        let version = nextVersion(previous: max(baseState.version, cloudVersion))
        let manifest = makeManifest(files: outcome.merged, version: version, deviceId: LANSyncSupport.deviceUniqueID)
        let manifestData = try encodeManifest(manifest)
        var commitFiles = outcome.merged
        commitFiles[ConfigCloudConstants.manifestPath] = manifestData
        let built = try GitPackBuilder.buildCommit(files: commitFiles,
                                                   message: "config \(label) v\(version)")

        // 强推前再次确认云端分支未被其他设备更新
        let refs = try await ConfigCloudGitClient.fetchRefs(repo: config.repo,
                                                            username: config.username,
                                                            token: config.token)
        let currentHead = refs.refs["refs/heads/\(config.branch)"]
        if currentHead != cloudCommit {
            throw ConfigCloudError("云端配置已更新，请重新操作")
        }
        try await ConfigCloudGitClient.push(repo: config.repo, branch: config.branch,
                                            oldSHA: currentHead, newSHA: built.commitSHA, pack: built.pack,
                                            username: config.username, token: config.token)
        let diff = try applySnapshot(outcome.merged, docs: docs)
        try saveBaseState(ConfigCloudBaseState(schema: ConfigCloudConstants.schemaVersion,
                                               commit: built.commitSHA, version: version,
                                               updatedAt: manifest.updatedAt, files: outcome.merged))
        if !diff.written.isEmpty || !diff.deleted.isEmpty {
            await reloadStores()
        }
        return "\(label)完成（版本 \(version)）：写入 \(diff.written.count)，删除 \(diff.deleted.count)，冲突 \(outcome.conflicts.count)"
    }

    // MARK: 热重载

    private static func reloadStores() async {
        await MainActor.run {
            LANSyncReload.apply(scopes: ["favorites", "sim", "layouts", "indicators"])
            // 配置云同步额外纳入的两类配置：行情表列配置 / 图表组合
            MarketConfigStore.shared.reloadFromDisk()
            ChartComboStore.shared.reloadFromDisk()
        }
    }
}

// MARK: - 同步模式

nonisolated enum ConfigCloudSyncMode: String, CaseIterable, Identifiable, Sendable {
    case upload
    case download
    case merge
    case sync
    case auto

    var id: String { rawValue }

    var title: String {
        switch self {
        case .upload: return "上传"
        case .download: return "下载"
        case .merge: return "合并"
        case .sync: return "同步"
        case .auto: return "自动"
        }
    }

    var subtitle: String {
        switch self {
        case .upload: return "本地覆盖云端（强推独立分支）"
        case .download: return "云端覆盖本地"
        case .merge: return "拉取云端并保留本地（冲突本地优先，只写本地）"
        case .sync: return "提交本地到云端（冲突云端优先，强推合并结果）"
        case .auto: return "先合并再上传（冲突本地优先，强推合并结果）"
        }
    }

    var icon: String {
        switch self {
        case .upload: return "arrow.up.circle.fill"
        case .download: return "arrow.down.circle.fill"
        case .merge: return "arrow.triangle.merge"
        case .sync: return "arrow.triangle.2.circlepath.circle.fill"
        case .auto: return "gearshape.2.fill"
        }
    }
}

// MARK: - UI 状态

@MainActor
final class ConfigCloudSync: ObservableObject {
    static let shared = ConfigCloudSync()

    @Published private(set) var isBusy = false
    @Published private(set) var runningMode: ConfigCloudSyncMode?
    @Published private(set) var lastStatus = "尚未执行"
    @Published private(set) var lastError: String?
    @Published private(set) var tokenReady = false
    @Published private(set) var tokenSummary = "未找到令牌文件"
    @Published private(set) var lastBaseSummary = "尚无同步基线"

    private init() {
        refreshEnvironment()
    }

    /// 重新检测令牌文件与本地基线（进入页面 / 操作结束后调用）
    func refreshEnvironment() {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        do {
            let cfg = try ConfigCloudSyncEngine.loadTokenConfig(docs: docs)
            tokenReady = true
            tokenSummary = "令牌已就绪 · \(cfg.repo) · 分支 \(cfg.branch)"
        } catch {
            tokenReady = false
            let msg = (error as? ConfigCloudError)?.message ?? error.localizedDescription
            tokenSummary = msg
        }
        let base = ConfigCloudSyncEngine.loadBaseState()
        if base.version > 0 || base.commit != nil {
            let shortCommit = String((base.commit ?? "").prefix(8))
            lastBaseSummary = "上次基线：版本 \(base.version)"
                + (shortCommit.isEmpty ? "" : " · \(shortCommit)")
                + " · \(base.files.count) 个文件"
        } else {
            lastBaseSummary = "尚无同步基线"
        }
    }

    func run(_ mode: ConfigCloudSyncMode) {
        guard !isBusy else { return }
        Task { _ = await perform(mode) }
    }

    @discardableResult
    func perform(_ mode: ConfigCloudSyncMode) async -> Result<String, Error> {
        guard !isBusy else {
            return .failure(ConfigCloudError("已有同步任务进行中"))
        }
        isBusy = true
        runningMode = mode
        lastError = nil
        lastStatus = "\(mode.title)中…"
        DebugLogger.shared.log("[配置云同步] 开始：\(mode.rawValue)")
        do {
            let summary = try await ConfigCloudSyncEngine.execute(mode)
            isBusy = false
            runningMode = nil
            lastStatus = summary
            lastError = nil
            refreshEnvironment()
            DebugLogger.shared.log("[配置云同步] 成功：\(mode.rawValue) \(summary)")
            return .success(summary)
        } catch {
            let msg = (error as? ConfigCloudError)?.message ?? error.localizedDescription
            isBusy = false
            runningMode = nil
            lastStatus = "\(mode.title)失败"
            lastError = msg
            refreshEnvironment()
            DebugLogger.shared.log("[配置云同步] 失败：\(mode.rawValue) \(msg)")
            return .failure(ConfigCloudError(msg))
        }
    }
}
