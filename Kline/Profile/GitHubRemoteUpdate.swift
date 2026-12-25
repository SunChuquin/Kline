//
//  GitHubRemoteUpdate.swift
//  Kline
//
//  Created on 2026/9/16.
//

import Foundation
import CryptoKit

// MARK: - 远程更新（GitHub Release 最新构建 IPA）

/// GitHub 最新 release 的信息（App 端据此判断是否有新版本）
struct GitHubReleaseInfo {
    /// Release 说明里的构建号（= GitHub run number），解析失败为 nil
    var buildNumber: Int?
    /// 发布时间本地化短格式（如 "09-16 08:30"）
    var publishedText: String?
    /// Kline.ipa 资产的官方 sha256（GitHub API assets[].digest，"sha256:hex" 去前缀；缺失为 nil）
    var ipaSHA256: String?
}

/// App 更新查询与 IPA 下载（公开仓库，无需鉴权）。
///
/// CI（build.yml）每次构建后双写：
/// - 主源：腾讯 CNB 仓库 sunchuquin/kline-data 的 app-builds 分支（manifest.json + Kline.ipa，
///   孤儿提交强推只保留最新一份，境内直连）；
/// - 备份：GitHub latest Release（/releases/latest 拿构建号 + releases/latest/download/Kline.ipa）。
/// App 端优先 CNB，失败自动回退 GitHub。
enum GitHubUpdateService {
    static let repoOwner = "SunChuquin"
    static let repoName = "Kline"

    /// 最新 release 的 JSON 信息接口（公开免鉴权）
    static var latestReleaseURL: URL {
        URL(string: "https://api.github.com/repos/\(repoOwner)/\(repoName)/releases/latest")!
    }
    /// 最新 IPA 稳定下载地址（公开免鉴权，重定向到 CDN 签名 URL）
    static var latestIpaURL: URL {
        URL(string: "https://github.com/\(repoOwner)/\(repoName)/releases/latest/download/Kline.ipa")!
    }

    // MARK: CNB 主源（sunchuquin/kline-data / app-builds 分支，匿名 raw 直链）

    /// 最新构建清单（buildNumber / commit / builtAt / ipaSize / ipaSHA256）
    static var cnbManifestURL: URL {
        URL(string: "https://cnb.cool/sunchuquin/kline-data/-/git/raw/app-builds/manifest.json")!
    }
    /// 最新 IPA 直链（公开免鉴权）
    static var cnbIpaURL: URL {
        URL(string: "https://cnb.cool/sunchuquin/kline-data/-/git/raw/app-builds/Kline.ipa")!
    }

    // MARK: 引擎包 Release（prerelease 固定 tag，与 App 的 latest 通道互不干扰）
    // 版本钉死：tag/资产名与 PythonEngineHost.tipaFileName 及 engine.yml 默认值同步升级（三处）

    /// 引擎 Release 固定 tag（prerelease 不会出现在 /releases/latest，绝不干扰 App 更新检查）
    static var engineReleaseURL: URL {
        URL(string: "https://api.github.com/repos/\(repoOwner)/\(repoName)/releases/tags/engine-3.14.7")!
    }
    /// 引擎 .tipa 资产名（同 PythonEngineHost.tipaFileName）
    static let engineTipaName = "KlineEngine-3.14.7.tipa"
    /// 引擎 .tipa 稳定下载地址（Release 固定 tag 资产，公开免鉴权）
    static var engineTipaURL: URL {
        URL(string: "https://github.com/\(repoOwner)/\(repoName)/releases/download/engine-3.14.7/\(engineTipaName)")!
    }

    /// 当前已安装版本的构建号（CFBundleVersion = CI 注入的 GitHub run number）
    static var currentBuildNumber: Int? {
        (Bundle.main.infoDictionary?["CFBundleVersion"] as? String).flatMap(Int.init)
    }

    /// 下载产物落地路径：沙盒 Documents/Downloads/Kline.ipa（App 容器内必然可写）。
    /// 与 USB 部署链路 /install-local(scope=sandbox) 的
    /// `/sandbox/Downloads` 一致；不要写公共 Downloads（跨容器 rename 会 EPERM）。
    static var targetIpaPath: String {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].path
        return docs + "/Downloads/Kline.ipa"
    }

    /// 查询最新 App 构建：CNB 主源优先，失败自动回退 GitHub Release（备份）。
    /// completion 在主线程回调：(info, errorMessage) 互斥，主线程无需再切。
    static func fetchLatestRelease(completion: @escaping (GitHubReleaseInfo?, String?) -> Void) {
        fetchCNBRelease { info, cnbErr in
            if let info {
                completion(info, nil)
                return
            }
            fetchRelease(url: latestReleaseURL, assetName: "Kline.ipa") { ghInfo, ghErr in
                if let ghInfo {
                    completion(ghInfo, nil)
                } else {
                    completion(nil, "CNB：\(cnbErr ?? "未知错误")；GitHub：\(ghErr ?? "未知错误")")
                }
            }
        }
    }

    /// 查询 CNB manifest（主源）。字段与 CI 写入的 manifest.json 对齐：
    /// { "schema":1, "buildNumber":N, "commit":"...", "builtAt":"ISO8601", "ipaSize":N, "ipaSHA256":"..." }
    private static func fetchCNBRelease(completion: @escaping (GitHubReleaseInfo?, String?) -> Void) {
        // 加时间戳穿透 CDN 缓存（孤儿强推覆盖后边缘节点可能仍回旧 manifest）
        let busted = cnbManifestURL.absoluteString + "?t=\(Int(Date().timeIntervalSince1970))"
        let url = URL(string: busted) ?? cnbManifestURL
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        req.httpMethod = "GET"
        req.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        URLSession.shared.dataTask(with: req) { data, resp, err in
            DispatchQueue.main.async {
                if let err = err {
                    completion(nil, err.localizedDescription)
                    return
                }
                let status = (resp as? HTTPURLResponse)?.statusCode ?? -1
                guard (200..<300).contains(status) else {
                    completion(nil, "CNB HTTP \(status)")
                    return
                }
                guard let data = data,
                      let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                    completion(nil, "CNB manifest 解析失败（HTTP \(status)）")
                    return
                }
                // 2xx 但没有构建号：按失败处理，绝不能把"远程未知"当成"已是最新"
                guard let buildNumber = (obj["buildNumber"] as? NSNumber)?.intValue, buildNumber > 0 else {
                    completion(nil, "CNB manifest 缺少构建号")
                    return
                }
                var sha = (obj["ipaSHA256"] as? String)?.lowercased()
                if sha?.isEmpty == true { sha = nil }
                var publishedText: String?
                if let iso = obj["builtAt"] as? String,
                   let d = ISO8601DateFormatter().date(from: iso) {
                    let f = DateFormatter()
                    f.dateFormat = "MM-dd HH:mm"
                    publishedText = f.string(from: d)
                }
                completion(GitHubReleaseInfo(buildNumber: buildNumber, publishedText: publishedText, ipaSHA256: sha), nil)
            }
        }.resume()
    }

    /// 查询引擎包 release（固定 tag；构建号取说明里的「构建：run #N」）
    static func fetchEngineRelease(completion: @escaping (GitHubReleaseInfo?, String?) -> Void) {
        fetchRelease(url: engineReleaseURL, assetName: engineTipaName, completion: completion)
    }

    /// 通用 release 查询：构建号从 body/title/tag 依序找首个 "#N"；
    /// sha256 取指定资产 assets[].digest（"sha256:hex" 去前缀）。
    private static func fetchRelease(url: URL, assetName: String,
                                     completion: @escaping (GitHubReleaseInfo?, String?) -> Void) {
        var req = URLRequest(url: url, timeoutInterval: 15)
        req.httpMethod = "GET"
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        URLSession.shared.dataTask(with: req) { data, resp, err in
            DispatchQueue.main.async {
                if let err = err {
                    completion(nil, err.localizedDescription)
                    return
                }
                let status = (resp as? HTTPURLResponse)?.statusCode ?? -1
                guard let data = data,
                      let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                    completion(nil, "响应解析失败（HTTP \(status)）")
                    return
                }
                // 非 2xx：GitHub API 的 message 比"空 Release"更有诊断价值（限流 / 代理拦截 / 404）
                guard (200..<300).contains(status) else {
                    let message = (obj["message"] as? String) ?? Self.bodySnippet(data)
                    completion(nil, "GitHub API HTTP \(status)：\(message)")
                    return
                }
                // 构建号提取：优先 notes 里的 "#N"（gh release --notes 写入），title/tag 兜底
                let body = obj["body"] as? String ?? ""
                let title = obj["name"] as? String ?? ""
                let tag = obj["tag_name"] as? String ?? ""
                var num: Int?
                for src in [body, title, tag] {
                    if let r = src.range(of: #"#\d+"#, options: .regularExpression) {
                        num = Int(src[r].dropFirst())
                        break
                    }
                }
                // 2xx 但没有构建号：同样按失败上报——绝不能把"远程未知"当成"已是最新"
                guard let buildNumber = num else {
                    let hint = [title, body, tag].first { !$0.isEmpty } ?? ""
                    completion(nil, "Release 响应缺少构建号（HTTP \(status)"
                        + (hint.isEmpty ? "" : "，\(hint.prefix(60))") + "）")
                    return
                }
                // 指定资产的官方 sha256（assets[].digest 形如 "sha256:hex..."）：
                // 下载完成后据此做完整性校验（防 CDN 缓存旧包/代理截断——TrollStore 解包失败的根因）
                var assetSHA256: String?
                if let assets = obj["assets"] as? [[String: Any]] {
                    for a in assets where (a["name"] as? String) == assetName {
                        if let digest = a["digest"] as? String, digest.hasPrefix("sha256:") {
                            assetSHA256 = String(digest.dropFirst("sha256:".count)).lowercased()
                        }
                        break
                    }
                }
                var publishedText: String?
                if let iso = obj["published_at"] as? String,
                   let d = ISO8601DateFormatter().date(from: iso) {
                    let f = DateFormatter()
                    f.dateFormat = "MM-dd HH:mm"
                    publishedText = f.string(from: d)
                }
                completion(GitHubReleaseInfo(buildNumber: buildNumber, publishedText: publishedText, ipaSHA256: assetSHA256), nil)
            }
        }.resume()
    }

    /// 原始响应片段（错误信息兜底）：压成单行并截断，避免日志被劫持页/错误页刷爆
    private static func bodySnippet(_ data: Data) -> String {
        let text = String(decoding: data.prefix(200), as: UTF8.self)
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
        return text.isEmpty ? "（空响应）" : text
    }

    /// 下载最新 IPA 到沙盒 Documents/Downloads（App 容器内，必然可写）。
    /// 主源 CNB，失败（网络/HTTP/完整性校验）自动回退 GitHub Release 备份源。
    /// - URL 带时间戳穿透参数：强推覆盖后 CDN 边缘可能仍回旧包/混合内容，`?t=` 强制回源。
    /// - 落地后完整性校验：ZIP 魔数 + sha256（expectedSHA256 来自 manifest / release assets[].digest），
    ///   不合格即删除并尝试下一源，绝不把坏包递给 TrollStore（此前「failed to extract ipa file」的根因）。
    /// progress 在主线程回调 0~1；completion:(sizeBytes, errorMessage) 互斥，主线程回调。
    static func downloadLatestIPA(expectedSHA256: String? = nil,
                                  progress: @escaping (Double) -> Void,
                                  completion: @escaping (Int64?, String?) -> Void) {
        let sources: [(name: String, url: URL)] = [
            ("CNB", cnbIpaURL),
            ("GitHub", latestIpaURL)
        ]
        downloadFromSources(sources, index: 0, expectedSHA256: expectedSHA256,
                            progress: progress, errors: [], completion: completion)
    }

    /// 按顺序尝试各下载源：任一源成功即完成；全部失败返回合并错误。
    private static func downloadFromSources(_ sources: [(name: String, url: URL)], index: Int,
                                            expectedSHA256: String?,
                                            progress: @escaping (Double) -> Void,
                                            errors: [String],
                                            completion: @escaping (Int64?, String?) -> Void) {
        guard index < sources.count else {
            completion(nil, errors.joined(separator: "；"))
            return
        }
        let source = sources[index]
        downloadSingle(url: source.url, expectedSHA256: expectedSHA256, progress: progress) { size, err in
            if let err = err {
                downloadFromSources(sources, index: index + 1, expectedSHA256: expectedSHA256,
                                    progress: progress, errors: errors + ["\(source.name)：\(err)"],
                                    completion: completion)
                return
            }
            completion(size, nil)
        }
    }

    /// 单源下载 + 完整性校验。
    private static func downloadSingle(url baseURL: URL,
                                       expectedSHA256: String?,
                                       progress: @escaping (Double) -> Void,
                                       completion: @escaping (Int64?, String?) -> Void) {
        let target = targetIpaPath
        let parent = (target as NSString).deletingLastPathComponent
        if !FileManager.default.fileExists(atPath: parent) {
            try? FileManager.default.createDirectory(atPath: parent, withIntermediateDirectories: true)
        }
        if FileManager.default.fileExists(atPath: target) {
            try? FileManager.default.removeItem(atPath: target)
        }

        // 稳定地址加时间戳穿透（重定向到 CDN 签名 URL，query 透传）
        let busted = baseURL.absoluteString + "?t=\(Int(Date().timeIntervalSince1970))"
        let url = URL(string: busted) ?? baseURL

        // ephemeral 会话：不缓存 IPA；downloadTask 直接落盘临时文件
        let session = URLSession(configuration: .ephemeral)
        let task = session.downloadTask(with: url) { tmpURL, resp, err in
            session.finishTasksAndInvalidate()
            DispatchQueue.main.async {
                if let err = err {
                    completion(nil, err.localizedDescription)
                    return
                }
                let status = (resp as? HTTPURLResponse)?.statusCode ?? -1
                guard let tmp = tmpURL, (200..<300).contains(status) else {
                    completion(nil, "HTTP \(status)")
                    return
                }
                do {
                    // tmp（CFNetwork 临时文件）与目标同在 App 容器内，rename 应成功；极端情况退回拷贝
                    let targetURL = URL(fileURLWithPath: target)
                    do {
                        try FileManager.default.moveItem(at: tmp, to: targetURL)
                    } catch {
                        try FileManager.default.copyItem(at: tmp, to: targetURL)
                        try? FileManager.default.removeItem(at: tmp)   // 拷贝成功后清理临时文件
                    }
                    // 完整性校验：不过关删除文件并报可读错误（调用方保持 .failed，可重试）
                    if let problem = Self.integrityProblem(at: target, expectedSHA256: expectedSHA256) {
                        try? FileManager.default.removeItem(atPath: target)
                        completion(nil, problem)
                        return
                    }
                    let size = (try? FileManager.default.attributesOfItem(atPath: target))?[.size] as? Int64 ?? 0
                    completion(size, nil)
                } catch {
                    completion(nil, error.localizedDescription)
                }
            }
        }
        // 进度采样：downloadTask.progress 无进度回调，用定时器逐帧读取（前台下载，假定不切后台）
        var poll: Timer?
        poll = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { _ in
            progress(task.progress.fractionCompleted)
            if task.progress.isFinished || task.progress.isCancelled {
                poll?.invalidate()
            }
        }
        task.resume()
    }

    /// 下载落地文件的完整性校验：返回 nil = 通过；否则返回可读问题文案。
    /// ① ZIP 魔数 PK\x03\x04（拦代理劫持返回的 HTML 错误页）；② 大小下限；③ sha256 精确比对。
    static func integrityProblem(at path: String, expectedSHA256: String?) -> String? {
        guard let fh = FileHandle(forReadingAtPath: path) else { return "下载文件不可读" }
        defer { try? fh.close() }
        guard let head = try? fh.read(upToCount: 4), head.count == 4 else {
            return "下载文件过小（可能是空响应或代理错误页）"
        }
        guard head.prefix(2) == Data("PK".utf8) else {
            return "下载内容不是 IPA（ZIP 魔数不符——疑似代理劫持/CDN 错误页）"
        }
        let size = (try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? Int64 ?? 0
        guard size > 1_000_000 else {
            return "下载文件异常（\(size) 字节，疑似截断）"
        }
        guard let expected = expectedSHA256?.lowercased(), !expected.isEmpty else { return nil }
        guard let actual = Self.fileSHA256(path: path) else { return "sha256 计算失败" }
        guard actual == expected else {
            return "sha256 不匹配（期望 \(expected.prefix(12))…，实际 \(actual.prefix(12))…——下载不完整，请重试）"
        }
        return nil
    }

    /// 文件 sha256（CryptoKit 流式，写法对齐 PythonEngineHost.fileSHA256）
    static func fileSHA256(path: String) -> String? {
        guard let fh = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? fh.close() }
        var hasher = SHA256()
        while true {
            guard let chunk = try? fh.read(upToCount: 1 << 20), !chunk.isEmpty else { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}