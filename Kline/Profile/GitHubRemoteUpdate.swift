//
//  GitHubRemoteUpdate.swift
//  Kline
//
//  Created on 2026/9/16.
//

import Foundation
import CryptoKit

// MARK: - 远程更新（CNB 最新构建 IPA 与引擎包 .tipa）

/// 远程最新构建的信息（App 端据此判断是否有新版本）
struct GitHubReleaseInfo {
    /// 构建号（= CI run number），解析失败为 nil
    var buildNumber: Int?
    /// 发布时间本地化短格式（如 "09-16 08:30"）
    var publishedText: String?
    /// 产物官方 sha256（App IPA / 引擎 tipa，来自 CNB manifest；缺失为 nil）
    var ipaSHA256: String?
}

/// App 更新与引擎包查询/下载（公开 CNB raw，无需鉴权）。
///
/// CI 产物统一发布到腾讯 CNB 仓库 sunchuquin/kline-data 的独立孤儿分支：
/// - app-builds：build.yml 每次构建产出 manifest.json + Kline.ipa（只保留最新一份）；
/// - engine-builds：engine.yml 手动发布产出 manifest.json + KlineEngine-<ver>.tipa + .sha256 sidecar。
/// App 端查询与下载均走 CNB，不依赖 GitHub Release。
/// （类型名 GitHubUpdateService / GitHubReleaseInfo 为历史命名，调用方较多，保留不改。）
enum GitHubUpdateService {
    // MARK: CNB App 更新源（app-builds 分支，匿名 raw 直链）

    /// 最新构建清单（buildNumber / commit / builtAt / ipaSize / ipaSHA256）
    static var cnbManifestURL: URL {
        URL(string: "https://cnb.cool/sunchuquin/kline-data/-/git/raw/app-builds/manifest.json")!
    }
    /// 最新 IPA 直链（公开免鉴权）
    static var cnbIpaURL: URL {
        URL(string: "https://cnb.cool/sunchuquin/kline-data/-/git/raw/app-builds/Kline.ipa")!
    }

    // MARK: CNB 引擎包源（engine-builds 分支，与 app-builds 互不干扰）
    // 版本钉死：tipa 文件名与 PythonEngineHost.tipaFileName 及 engine.yml 默认值同步升级（三处）

    /// 引擎包清单（buildNumber / engineVersion / tipaName / tipaSize / tipaSHA256）
    static var engineManifestURL: URL {
        URL(string: "https://cnb.cool/sunchuquin/kline-data/-/git/raw/engine-builds/manifest.json")!
    }
    /// 引擎 .tipa 文件名（同 PythonEngineHost.tipaFileName）
    static let engineTipaName = "KlineEngine-3.14.7.tipa"
    /// 引擎 .tipa 直链（同目录另有 .sha256 sidecar 供 downloadTipa 校验，公开免鉴权）
    static var engineTipaURL: URL {
        URL(string: "https://cnb.cool/sunchuquin/kline-data/-/git/raw/engine-builds/\(engineTipaName)")!
    }

    /// 当前已安装版本的构建号（CFBundleVersion = CI 注入的 run number）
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

    /// 查询最新 App 构建（CNB 唯一源）。
    /// completion 在主线程回调：(info, errorMessage) 互斥，主线程无需再切。
    static func fetchLatestRelease(completion: @escaping (GitHubReleaseInfo?, String?) -> Void) {
        fetchCNBManifest(url: cnbManifestURL, shaKey: "ipaSHA256", completion: completion)
    }

    /// 查询引擎包构建（CNB engine-builds 唯一源）。
    /// 字段：{ "schema":1, "engineVersion":"3.14.7", "buildNumber":N, "commit":"...", "builtAt":"ISO8601",
    ///         "tipaName":"KlineEngine-3.14.7.tipa", "tipaSize":N, "tipaSHA256":"..." }
    static func fetchEngineRelease(completion: @escaping (GitHubReleaseInfo?, String?) -> Void) {
        fetchCNBManifest(url: engineManifestURL, shaKey: "tipaSHA256", completion: completion)
    }

    /// 通用 CNB manifest 查询（App 与引擎共用）：buildNumber / builtAt / 指定 sha 字段。
    private static func fetchCNBManifest(url manifestURL: URL, shaKey: String,
                                         completion: @escaping (GitHubReleaseInfo?, String?) -> Void) {
        // 加时间戳穿透 CDN 缓存（孤儿强推覆盖后边缘节点可能仍回旧 manifest）
        let busted = manifestURL.absoluteString + "?t=\(Int(Date().timeIntervalSince1970))"
        let url = URL(string: busted) ?? manifestURL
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
                var sha = (obj[shaKey] as? String)?.lowercased()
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

    /// 下载最新 IPA 到沙盒 Documents/Downloads（App 容器内，必然可写）。
    /// 唯一源 CNB。
    /// - URL 带时间戳穿透参数：强推覆盖后 CDN 边缘可能仍回旧包/混合内容，`?t=` 强制回源。
    /// - 落地后完整性校验：ZIP 魔数 + sha256（expectedSHA256 来自 manifest），
    ///   不合格即删除报错，绝不把坏包递给 TrollStore（此前「failed to extract ipa file」的根因）。
    /// progress 在主线程回调 0~1；completion:(sizeBytes, errorMessage) 互斥，主线程回调。
    static func downloadLatestIPA(expectedSHA256: String? = nil,
                                  progress: @escaping (Double) -> Void,
                                  completion: @escaping (Int64?, String?) -> Void) {
        downloadSingle(url: cnbIpaURL, expectedSHA256: expectedSHA256,
                       progress: progress, completion: completion)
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