//
//  ConfigCloudGit.swift
//  Kline
//
//  配置云同步 · 纯 Swift 最小 Git Smart HTTP 客户端（不依赖 libgit2 / SwiftGit2）：
//  1) GitPackBuilder：构造 blob / 嵌套 tree / orphan commit 并打包为 v2 packfile
//     （pack 内对象内容为不含 Git 对象头的原始内容；zlib 封装 + Adler-32 + SHA-1 本地实现）
//  2) ConfigCloudGitClient：info/refs 引用发现 + receive-pack 强推（Basic 认证 cnb:<token>）
//  3) 直连 URLSession（清空系统代理，避免继承开发机代理导致 CNB 慢/失败）
//  令牌只放在 Authorization 头里，不写日志、不拼进 URL。
//

import Foundation
import Compression
import CryptoKit

// MARK: - 错误

nonisolated struct ConfigCloudError: Error, LocalizedError, Sendable {
    let message: String
    /// 是否可重试（云端读取期间被并发更新 / 文件校验瞬时不一致）
    let retryable: Bool

    init(_ message: String, retryable: Bool = false) {
        self.message = message
        self.retryable = retryable
    }

    var errorDescription: String? { message }
}

// MARK: - 哈希 / zlib 工具

nonisolated enum GitPackCrypto {
    static func sha1Bytes(_ data: Data) -> [UInt8] {
        Array(Insecure.SHA1.hash(data: data))
    }

    static func sha1Hex(_ data: Data) -> String {
        hexString(sha1Bytes(data))
    }

    static func sha256Hex(_ data: Data) -> String {
        hexString(Array(SHA256.hash(data: data)))
    }

    static func hexString(_ bytes: [UInt8]) -> String {
        var out = ""
        out.reserveCapacity(bytes.count * 2)
        for b in bytes {
            out += String(format: "%02x", b)
        }
        return out
    }

    static func bytes(fromHex hex: String) -> [UInt8]? {
        let chars = Array(hex.utf8)
        guard chars.count % 2 == 0 else { return nil }
        var out: [UInt8] = []
        out.reserveCapacity(chars.count / 2)
        var i = 0
        while i < chars.count {
            guard let hi = hexVal(chars[i]), let lo = hexVal(chars[i + 1]) else { return nil }
            out.append((hi << 4) | lo)
            i += 2
        }
        return out
    }

    private static func hexVal(_ c: UInt8) -> UInt8? {
        switch c {
        case 48...57: return c - 48
        case 65...70: return c - 55
        case 97...102: return c - 87
        default: return nil
        }
    }

    static func adler32(_ data: Data) -> UInt32 {
        var a: UInt32 = 1
        var b: UInt32 = 0
        for byte in data {
            a = (a + UInt32(byte)) % 65521
            b = (b + a) % 65521
        }
        return (b << 16) | a
    }

    /// zlib 压缩：Compression 的 COMPRESSION_ZLIB 输出 raw deflate，
    /// 需要在外层补 zlib 头（0x78 0x9C）和 Adler-32 大端校验尾。
    static func zlibCompress(_ data: Data) throws -> Data {
        if data.isEmpty {
            // 空内容的 zlib 流：78 9C + 空存储块 + Adler-32(空)=1
            return Data([0x78, 0x9C, 0x03, 0x00, 0x00, 0x00, 0x00, 0x01])
        }
        var capacity = max(64, data.count + data.count / 100 + 128)
        while true {
            var dst = [UInt8](repeating: 0, count: capacity)
            let written = data.withUnsafeBytes { (srcPtr: UnsafeRawBufferPointer) -> Int in
                guard let src = srcPtr.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                return compression_encode_buffer(&dst, capacity, src, data.count, nil, COMPRESSION_ZLIB)
            }
            if written > 0 {
                var out = Data([0x78, 0x9C])
                out.append(contentsOf: dst[0..<written])
                var ad = adler32(data).bigEndian
                withUnsafeBytes(of: &ad) { out.append(contentsOf: $0) }
                return out
            }
            capacity *= 2
            if capacity > data.count * 4 + 1024 {
                throw ConfigCloudError("配置压缩失败（数据大小 \(data.count) B）")
            }
        }
    }
}

// MARK: - Git packfile 构造器

nonisolated enum GitPackBuilder {
    struct BuildResult {
        let commitSHA: String
        let pack: Data
        let objectCount: Int
    }

    private final class TreeNode {
        var files: [String: Data] = [:]
        var dirs: [String: TreeNode] = [:]
    }

    /// 路径安全校验：禁止空段 / 绝对路径 / `.` / `..` / 反斜杠 / NUL
    static func validatedComponents(_ path: String) throws -> [String] {
        guard !path.isEmpty,
              !path.hasPrefix("/"),
              !path.contains("\\"),
              !path.contains("\0") else {
            throw ConfigCloudError("非法配置路径：\(path)")
        }
        let comps = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard comps.count <= 16 else { throw ConfigCloudError("配置路径层级过深：\(path)") }
        for c in comps {
            guard !c.isEmpty, c != ".", c != "..", c.utf8.count <= 255 else {
                throw ConfigCloudError("非法配置路径：\(path)")
            }
        }
        return comps
    }

    /// 构造一个 orphan commit（无 parent）：blob → 嵌套 tree → commit → v2 packfile。
    /// - Parameters:
    ///   - files: Documents 相对路径 → 文件内容（至少包含 manifest.json）
    ///   - message: commit message
    static func buildCommit(files: [String: Data],
                            message: String,
                            timestamp: Int = Int(Date().timeIntervalSince1970),
                            authorName: String = "Kline",
                            authorEmail: String = "kline@local") throws -> BuildResult {
        guard !files.isEmpty else { throw ConfigCloudError("没有可提交的配置内容") }

        let root = TreeNode()
        for (path, content) in files {
            let comps = try validatedComponents(path)
            var node = root
            for comp in comps.dropLast() {
                if node.files[comp] != nil {
                    throw ConfigCloudError("配置路径冲突：\(path)")
                }
                if let next = node.dirs[comp] {
                    node = next
                } else {
                    let next = TreeNode()
                    node.dirs[comp] = next
                    node = next
                }
            }
            let leaf = comps[comps.count - 1]
            guard node.dirs[leaf] == nil else { throw ConfigCloudError("配置路径冲突：\(path)") }
            node.files[leaf] = content
        }

        var objects: [(type: UInt8, content: Data)] = []
        let treeSHAHex = try writeTree(root, objects: &objects)

        let ident = "\(authorName) <\(authorEmail)> \(timestamp) +0800"
        let commitText = "tree \(treeSHAHex)\nauthor \(ident)\ncommitter \(ident)\n\n\(message)\n"
        let commitData = Data(commitText.utf8)
        var commitRaw = objectHeader("commit", commitData.count)
        commitRaw.append(commitData)
        let commitSHA = GitPackCrypto.sha1Hex(commitRaw)
        objects.append((1, commitData))

        // 去重：相同对象只写一份（避免服务端 index-pack 报 duplicate object）
        var seen = Set<String>()
        var unique: [(type: UInt8, content: Data)] = []
        unique.reserveCapacity(objects.count)
        for obj in objects {
            var raw = objectHeader(typeName(obj.type), obj.content.count)
            raw.append(obj.content)
            let key = GitPackCrypto.sha1Hex(raw)
            if seen.insert(key).inserted {
                unique.append(obj)
            }
        }

        var pack = Data("PACK".utf8)
        appendUInt32BE(&pack, 2)
        appendUInt32BE(&pack, UInt32(unique.count))
        for obj in unique {
            try appendPackObject(&pack, type: obj.type, content: obj.content)
        }
        pack.append(contentsOf: GitPackCrypto.sha1Bytes(pack))
        return BuildResult(commitSHA: commitSHA, pack: pack, objectCount: unique.count)
    }

    // MARK: 私有

    private static func typeName(_ type: UInt8) -> String {
        switch type {
        case 1: return "commit"
        case 2: return "tree"
        case 3: return "blob"
        default: return "blob"
        }
    }

    private static func objectHeader(_ type: String, _ size: Int) -> Data {
        Data("\(type) \(size)\0".utf8)
    }

    private static func appendUInt32BE(_ data: inout Data, _ value: UInt32) {
        var v = value.bigEndian
        withUnsafeBytes(of: &v) { data.append(contentsOf: $0) }
    }

    /// 写 tree 对象：条目格式 `<mode> <name>\0<20 字节 SHA>`，
    /// 排序按 Git 规则（目录名按 name + "/" 参与字节序比较），目录 mode 为 `40000`。
    private static func writeTree(_ node: TreeNode,
                                  objects: inout [(type: UInt8, content: Data)]) throws -> String {
        struct Entry {
            let mode: String
            let name: String
            let sha: [UInt8]
            let sortKey: [UInt8]
        }
        var entries: [Entry] = []
        entries.reserveCapacity(node.files.count + node.dirs.count)

        for (name, data) in node.files {
            var raw = objectHeader("blob", data.count)
            raw.append(data)
            let sha = GitPackCrypto.sha1Bytes(raw)
            objects.append((3, data))
            entries.append(Entry(mode: "100644", name: name, sha: sha, sortKey: Array(name.utf8)))
        }
        for (name, sub) in node.dirs {
            let shaHex = try writeTree(sub, objects: &objects)
            guard let sha = GitPackCrypto.bytes(fromHex: shaHex) else {
                throw ConfigCloudError("内部错误：tree SHA 转换失败")
            }
            entries.append(Entry(mode: "40000", name: name, sha: sha,
                                 sortKey: Array(name.utf8) + [0x2F]))
        }
        entries.sort { $0.sortKey.lexicographicallyPrecedes($1.sortKey) }

        var treeData = Data()
        for e in entries {
            treeData.append(Data("\(e.mode) \(e.name)\0".utf8))
            treeData.append(contentsOf: e.sha)
        }
        var raw = objectHeader("tree", treeData.count)
        raw.append(treeData)
        let treeSHA = GitPackCrypto.sha1Bytes(raw)
        objects.append((2, treeData))
        return GitPackCrypto.hexString(treeSHA)
    }

    private static func appendPackObject(_ pack: inout Data,
                                         type: UInt8,
                                         content: Data) throws {
        var size = content.count
        var byte = (type << 4) | UInt8(size & 0x0F)
        size >>= 4
        while size > 0 {
            pack.append(byte | 0x80)
            byte = UInt8(size & 0x7F)
            size >>= 7
        }
        pack.append(byte)
        pack.append(try GitPackCrypto.zlibCompress(content))
    }
}

// MARK: - Git Smart HTTP 客户端

nonisolated enum ConfigCloudGitClient {
    struct RemoteRefs {
        let refs: [String: String]
        let capabilities: [String]
    }

    static func makeSession(timeout: TimeInterval = 30) -> URLSession {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.connectionProxyDictionary = [:]
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        cfg.timeoutIntervalForRequest = timeout
        cfg.timeoutIntervalForResource = timeout * 2
        cfg.httpAdditionalHeaders = ["User-Agent": "Kline-iOS"]
        return URLSession(configuration: cfg)
    }

    static func basicAuthHeader(username: String, token: String) -> String {
        let raw = "\(username):\(token)"
        return "Basic " + Data(raw.utf8).base64EncodedString()
    }

    static func parsePktLines(_ data: Data) -> [Data] {
        let bytes = [UInt8](data)
        var out: [Data] = []
        var i = 0
        while i + 4 <= bytes.count {
            let lenHex = String(decoding: bytes[i..<i + 4], as: UTF8.self)
            guard let n = Int(lenHex, radix: 16) else { break }
            i += 4
            if n == 0 { continue }       // flush-pkt
            if n < 4 { break }
            let end = min(i + (n - 4), bytes.count)
            out.append(Data(bytes[i..<end]))
            i = end
        }
        return out
    }

    private static func pktLine(_ payload: Data) -> Data {
        var out = Data(String(format: "%04x", payload.count + 4).utf8)
        out.append(payload)
        return out
    }

    // MARK: 引用发现

    static func fetchRefs(repo: String,
                          username: String,
                          token: String) async throws -> RemoteRefs {
        guard let url = URL(string: "https://cnb.cool/\(repo).git/info/refs?service=git-receive-pack") else {
            throw ConfigCloudError("CNB 仓库地址非法：\(repo)")
        }
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        req.httpMethod = "GET"
        req.setValue(basicAuthHeader(username: username, token: token), forHTTPHeaderField: "Authorization")
        req.setValue("application/x-git-receive-pack-advertisement", forHTTPHeaderField: "Accept")

        let session = makeSession(timeout: 30)
        defer { session.finishTasksAndInvalidate() }
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: req)
        } catch {
            throw ConfigCloudError("连接 CNB 失败：\(error.localizedDescription)")
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? -1
        guard status == 200 else {
            if status == 401 || status == 403 {
                throw ConfigCloudError("CNB 令牌无效或无仓库权限（HTTP \(status)）")
            }
            if status == 404 {
                throw ConfigCloudError("CNB 仓库不存在（HTTP 404）：\(repo)")
            }
            throw ConfigCloudError("获取云端分支失败（HTTP \(status)）")
        }
        return parseAdvertisement(data)
    }

    private static func parseAdvertisement(_ data: Data) -> RemoteRefs {
        var refs: [String: String] = [:]
        var caps: [String] = []
        for line in parsePktLines(data) {
            let text = String(decoding: line, as: UTF8.self)
            if text.hasPrefix("# service=") { continue }
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }
            let parts = trimmed.split(separator: " ", maxSplits: 1).map(String.init)
            guard parts.count == 2 else { continue }
            let sha = parts[0]
            var namePart = parts[1]
            if let nul = namePart.firstIndex(of: "\0") {
                let capText = String(namePart[namePart.index(after: nul)...])
                caps = capText.split(separator: " ").map(String.init)
                namePart = String(namePart[..<nul])
            }
            guard sha.count == 40, namePart.hasPrefix("refs/") else { continue }
            refs[namePart] = sha
        }
        return RemoteRefs(refs: refs, capabilities: caps)
    }

    // MARK: 强推（receive-pack）

    static func push(repo: String,
                     branch: String,
                     oldSHA: String?,
                     newSHA: String,
                     pack: Data,
                     username: String,
                     token: String) async throws {
        guard let url = URL(string: "https://cnb.cool/\(repo).git/git-receive-pack") else {
            throw ConfigCloudError("CNB 推送地址非法：\(repo)")
        }
        let old = oldSHA ?? String(repeating: "0", count: 40)
        var command = Data("\(old) \(newSHA) refs/heads/\(branch)".utf8)
        command.append(0)
        command.append(Data("report-status\n".utf8))
        var body = pktLine(command)
        body.append(Data("0000".utf8))
        body.append(pack)

        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 60)
        req.httpMethod = "POST"
        req.setValue(basicAuthHeader(username: username, token: token), forHTTPHeaderField: "Authorization")
        req.setValue("application/x-git-receive-pack-request", forHTTPHeaderField: "Content-Type")
        req.setValue("application/x-git-receive-pack-result", forHTTPHeaderField: "Accept")
        req.httpBody = body

        let session = makeSession(timeout: 60)
        defer { session.finishTasksAndInvalidate() }
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: req)
        } catch {
            throw ConfigCloudError("推送 CNB 失败：\(error.localizedDescription)")
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? -1
        guard status == 200 else {
            if status == 401 || status == 403 {
                throw ConfigCloudError("CNB 令牌无效或无推送权限（HTTP \(status)）")
            }
            let snippet = String(decoding: data.prefix(160), as: UTF8.self)
                .replacingOccurrences(of: "\n", with: " ")
            throw ConfigCloudError("云端拒绝推送（HTTP \(status)）" + (snippet.isEmpty ? "" : "：\(snippet)"))
        }
        let lines = parsePktLines(data).map {
            String(decoding: $0, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let unpack = lines.first(where: { $0.hasPrefix("unpack ") }), unpack != "unpack ok" {
            throw ConfigCloudError("云端解包失败：\(unpack)")
        }
        if let ng = lines.first(where: { $0.hasPrefix("ng ") }) {
            throw ConfigCloudError("云端拒绝更新分支：\(ng)")
        }
        let okLine = "ok refs/heads/\(branch)"
        if !lines.contains(okLine) && !lines.isEmpty {
            throw ConfigCloudError("云端未确认分支更新：\(lines.joined(separator: "；"))")
        }
    }

    // MARK: 云端 raw 读取

    /// 读取分支内单个文件（公开仓库 raw 匿名可读）；404 返回 nil。
    /// 对 CNB raw 限流（429）与临时 5xx 做指数退避重试，避免大量指标文件并发下载时中断。
    static func fetchRaw(repo: String,
                         branch: String,
                         path: String,
                         bust: Int64) async throws -> Data? {
        guard let url = rawURL(repo: repo, branch: branch, path: path, bust: bust) else {
            throw ConfigCloudError("云端文件地址非法：\(path)")
        }
        let session = makeSession(timeout: 20)
        defer { session.finishTasksAndInvalidate() }
        let maxAttempts = 5
        var attempt = 0
        while true {
            attempt += 1
            var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
            req.httpMethod = "GET"
            do {
                let (data, response) = try await session.data(for: req)
                let status = (response as? HTTPURLResponse)?.statusCode ?? -1
                if status == 404 { return nil }
                if (200..<300).contains(status) { return data }
                let retryableStatus = (status == 429 || status == 500 || status == 502
                                       || status == 503 || status == 504)
                if retryableStatus && attempt < maxAttempts {
                    let headerDelay = (response as? HTTPURLResponse)?
                        .value(forHTTPHeaderField: "Retry-After")
                        .flatMap { Double($0) } ?? 0
                    let backoff = 0.4 * Double(attempt)
                    let delay = min(3.0, max(headerDelay, backoff))
                    try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                    continue
                }
                throw ConfigCloudError("下载云端配置失败（\(path)，HTTP \(status)）", retryable: status == 429)
            } catch let e as ConfigCloudError {
                throw e
            } catch {
                if attempt < maxAttempts {
                    try? await Task.sleep(nanoseconds: UInt64(0.4 * Double(attempt) * 1_000_000_000))
                    continue
                }
                throw ConfigCloudError("下载云端配置失败（\(path)）：\(error.localizedDescription)")
            }
        }
    }

    static func rawURL(repo: String, branch: String, path: String, bust: Int64) -> URL? {
        let branchEncoded = branch.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? branch
        let pathEncoded = path.split(separator: "/", omittingEmptySubsequences: false).map { seg -> String in
            String(seg).addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? String(seg)
        }.joined(separator: "/")
        return URL(string: "https://cnb.cool/\(repo)/-/git/raw/\(branchEncoded)/\(pathEncoded)?t=\(bust)")
    }
}
