//
//  LocalUpdateView.swift
//  Kline
//
//  Created on 2026/9/4.
//

import SwiftUI
import UIKit

/// 「本地更新」卡片组（个人中心内）：只保留三条状态行，行高固定 48，
/// 任何状态与点击都只替换右侧状态图标（图标位固定 24x24），
/// 不新增文本 / 额外行 / 列表，**布局永不变形**。
///
/// 1. 在线服务：进入个人中心（或回前台）自动探测一次本地 HTTP 服务（部署助手链路依赖它）；
///    探测中 = 黄「=」，在线 = 绿勾，离线 = 红叉且整行可点 = 重连。
/// 2. 检查新版（最新#N 当前 #M）：**页面打开即自动检查一次**，之后也可点这一行复检；
///    未检查 = 灰「=」，检查中 = 黄「…」，下载中 = 黄「圆圈+百分比数字」，
///    已是最新 = 绿勾，有新版或失败 = 红叉（点击 = 下载并安装 / 重试）。
/// 3. 更新引擎（最新#N 当前 #M）：引擎包（KlineEngine .tipa）独立通道，结构同 2——
///    远程构建号取引擎 Release（prerelease 固定 tag）说明里的「构建：run #N」，
///    当前构建号取已安装 Engine.app Info.plist 的 CFBundleVersion（engine.yml 注入）。
///    点击有新版 = 下载 .tipa（sidecar + Release digest 双校验）→ 拉起 TrollStore 安装。
/// 4. 更新主库（最新交易日 当前交易日）：CNB 周更主库（tdx-data 分支），结构同上——
///    点击有新版 = 下载分片、校验并原子替换 Documents/tdx.db（旧库备份 tdx.db.bak）。
/// 5. 更新指标缓存（最新生成日期 当前生成日期）：CNB 指标缓存（indicator-cache 分支），结构同上——
///    点击有新版 = 若本地主库落后先自动更新主库，再下载 gzip 分片解压替换 Documents/IndicatorCache。
/// 6. 一键更新（先主库后缓存）：依次检查并拉取最新主库，主库完成后自动拉取指标缓存。
///
/// 下载新版前会把沙盒内现有的 Kline.ipa 归档为 Kline_<当前构建号>.ipa（可回退手动安装），
/// 归档只保留版本号最大的 10 个，避免磁盘被历史 IPA 占满。
struct LocalUpdateView: View {

    @Environment(\.scenePhase) private var scenePhase

    /// 第二行的远程更新状态（引擎行复用同一组语义）
    /// nonisolated：纯值枚举，其自动派生的 Equatable/Hashable 需在非隔离闭包（如下载进度
    /// Timer 回调）里可用，避免"main actor-isolated conformance"告警。
    nonisolated private enum RemoteState {
        case idle          // 未检查
        case checking      // 检查中
        case latest        // 已是最新
        case outdated      // 有新版（点击 = 下载并安装）
        case downloading   // 下载中
        case failed        // 检查/下载失败（点击 = 重试）
    }

    /// 归档保留数量：下载前归档上一版，超过该数量则按版本号从大到小保留
    private static let archiveKeepCount = 10

    @State private var serverOK = false
    @State private var serverProbing = false          // 在线服务探测中
    @State private var remoteState: RemoteState = .idle
    /// 远程最新构建号（检查成功后写入，用于标题「最新#N」）
    @State private var remoteBuildNumber: Int? = nil
    /// 远程 Kline.ipa 的官方 sha256（assets[].digest，下载落地后完整性校验用）
    @State private var remoteIPASHA256: String? = nil
    /// 下载进度 0~100（下载中显示在圆圈里）
    @State private var downloadPercent = 0

    /// 引擎行（更新引擎）：状态结构完全对齐 App 行
    @State private var engineState: RemoteState = .idle
    /// 远程引擎 Release 构建号（说明里「构建：run #N」）
    @State private var engineRemoteBuildNumber: Int? = nil
    /// 远程 .tipa 的官方 sha256（assets[].digest，与 sidecar 双校验）
    @State private var engineTipaSHA256: String? = nil
    /// 引擎包下载进度 0~100（采样自 PythonEngineHost.downloadProgress）
    @State private var engineDownloadPercent = 0

    /// 主库行（CNB 周更主库）：状态结构同上
    @State private var mainDBState: RemoteState = .idle
    @State private var mainDBRemoteTradeDate: Int? = nil
    @State private var mainDBLocalTradeDate: Int = 0
    @State private var mainDBContentOnlyUpdate: Bool = false
    @State private var mainDBDownloadPercent: Int = 0
    @State private var mainDBManifest: CnbWeeklyManifest? = nil

    /// 指标缓存行（CNB indicator-cache）：状态结构同上
    @State private var cacheState: RemoteState = .idle
    @State private var cacheRemoteIndex: CnbWeeklySync.CnbIndicatorCacheIndex? = nil
    @State private var cacheRemoteGeneratedAt: Date? = nil
    @State private var cacheLocalCreatedAt: Date? = nil
    @State private var cacheDownloadPercent: Int = 0
    /// 缓存更新失败原因（显示在行标题，便于直接看到失败点）
    @State private var cacheErrorMessage: String? = nil

    /// 一键更新行（先主库后缓存）：状态 / 进度 / 失败原因
    @State private var oneClickState: RemoteState = .idle
    @State private var oneClickPercent: Int = 0
    @State private var oneClickErrorMessage: String? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 24) {
            localUpdateSection
        }
        .onAppear {
            refreshServerStatus()
            // 页面打开即自动检查一次 Git 最新版本；已在检查/下载中则不打断
            if !remoteBusy { checkGitHubUpdate() }
            // 引擎行同款：页面打开自动检查一次引擎 Release
            if !engineBusy { checkEngineUpdate() }
            // 主库 / 指标缓存行同款：页面打开自动检查一次
            if !mainDBBusy { checkMainDBUpdate() }
            if !cacheBusy { checkCacheUpdate() }
        }
        // 回前台重新探测：服务器此时会自检并可能重建监听，界面要跟着显示真实结果
        .onChange(of: scenePhase) { phase in
            if phase == .active { refreshServerStatus() }
        }
    }

    /// 「本地更新」卡片组（原有两条状态行，规格不变）
    private var localUpdateSection: some View {
        SettingsGroupCard(title: "本地更新") {
            statusRow(title: "在线服务",
                      enabled: !serverOK && !serverProbing,
                      action: reconnectServer) {
                Image(systemName: serverIcon.0)
                    .font(.system(size: 18))
                    .foregroundColor(serverIcon.1)
            }

            SettingsInsetDivider(leadingInset: 0, usesSystemDivider: true)

            statusRow(title: remoteTitle,
                      enabled: remoteTappable,
                      action: onRemoteRowTap) {
                remoteStatusIcon
            }

            SettingsInsetDivider(leadingInset: 0, usesSystemDivider: true)

            statusRow(title: engineTitle,
                      enabled: engineTappable,
                      action: onEngineRowTap) {
                engineStatusIcon
            }

            SettingsInsetDivider(leadingInset: 0, usesSystemDivider: true)

            statusRow(title: mainDBTitle,
                      enabled: mainDBTappable,
                      action: onMainDBRowTap) {
                remoteStateIcon(mainDBState, percent: mainDBDownloadPercent)
            }

            SettingsInsetDivider(leadingInset: 0, usesSystemDivider: true)

            statusRow(title: cacheTitle,
                      enabled: cacheTappable,
                      action: onCacheRowTap) {
                remoteStateIcon(cacheState, percent: cacheDownloadPercent)
            }

            SettingsInsetDivider(leadingInset: 0, usesSystemDivider: true)

            statusRow(title: oneClickTitle,
                      enabled: oneClickTappable,
                      action: onOneClickRowTap) {
                remoteStateIcon(oneClickDisplayState, percent: oneClickDisplayPercent)
            }
        }
    }

    // MARK: - 状态行

    /// 状态行：行高固定、右侧图标位固定 —— 换图标/换色都不改变布局
    private func statusRow<Icon: View>(title: String, enabled: Bool,
                                       action: @escaping () -> Void,
                                       @ViewBuilder icon: () -> Icon) -> some View {
        SettingsStatusRow(title: title, enabled: enabled, action: action) {
            icon()
        }
    }

    /// 在线服务行：黄「=」探测中 / 绿勾在线 / 红叉离线
    private var serverIcon: (String, Color) {
        if serverProbing { return ("minus.circle.fill", AppColors.statusWarning) }
        return serverOK ? ("checkmark.circle.fill", AppColors.statusSuccess) : ("xmark.circle.fill", AppColors.statusError)
    }

    /// 检查新版行：灰「=」未检查 / 黄「…」检查中 / 黄进度圈 下载中 / 绿勾最新 / 红叉有新版或失败
    @ViewBuilder
    private var remoteStatusIcon: some View {
        remoteStateIcon(remoteState, percent: downloadPercent)
    }

    /// 引擎行图标：与 App 行同一套状态语义
    @ViewBuilder
    private var engineStatusIcon: some View {
        remoteStateIcon(engineState, percent: engineDownloadPercent)
    }

    /// 状态图标构造器（App 行 / 引擎行共用）
    @ViewBuilder
    private func remoteStateIcon(_ state: RemoteState, percent: Int) -> some View {
        switch state {
        case .idle:
            Image(systemName: "minus.circle.fill")
                .font(.system(size: 18))
                .foregroundColor(AppColors.textTertiary)
        case .checking:
            Image(systemName: "ellipsis.circle.fill")
                .font(.system(size: 18))
                .foregroundColor(AppColors.statusWarning)
        case .downloading:
            downloadProgressIcon(percent)
        case .latest:
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 18))
                .foregroundColor(AppColors.statusSuccess)
        case .outdated, .failed:
            Image(systemName: "xmark.circle.fill")
                .font(.system(size: 18))
                .foregroundColor(AppColors.statusError)
        }
    }

    /// 下载进度：圆圈包着百分比数字（0~100），占位与其它状态图标一致（24x24）
    private func downloadProgressIcon(_ percent: Int) -> some View {
        ZStack {
            Circle()
                .stroke(AppColors.statusWarning.opacity(0.3), lineWidth: 2)
            Circle()
                .trim(from: 0, to: CGFloat(percent) / 100)
                .stroke(AppColors.statusWarning, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                .rotationEffect(.degrees(-90))
            Text("\(percent)")
                .font(.system(size: 9, weight: .semibold, design: .monospaced))
                .foregroundColor(AppColors.statusWarning)
                .lineLimit(1)
                .minimumScaleFactor(0.6)
        }
    }

    private var remoteTitle: String {
        let latest = remoteBuildNumber.map { "最新#\($0)" } ?? "远程未知"
        let current = GitHubUpdateService.currentBuildNumber.map { "#\($0)" } ?? "#?"
        return "检查新版（\(latest) 当前 \(current)）"
    }

    /// 引擎行标题：远程构建号取引擎 Release，当前取已装 Engine.app 的 CFBundleVersion
    private var engineTitle: String {
        let latest = engineRemoteBuildNumber.map { "最新#\($0)" } ?? "远程未知"
        let current = PythonEngineHost.shared.installedEngineBuildNumber.map { "#\($0)" } ?? "#?"
        return "更新引擎（\(latest) 当前 \(current)）"
    }

    /// 检查/下载进行中
    private var remoteBusy: Bool {
        switch remoteState {
        case .checking, .downloading: return true
        default: return false
        }
    }

    /// 进行中不可点；其余状态都可点（最新时再点 = 复检）
    private var remoteTappable: Bool { !remoteBusy }

    private var engineBusy: Bool {
        switch engineState {
        case .checking, .downloading: return true
        default: return false
        }
    }

    private var engineTappable: Bool { !engineBusy }

    /// 主库行标题：远程取 CNB 主库 manifest.trade_date，当前取本地主库交易日
    private var mainDBTitle: String {
        let latest = mainDBRemoteTradeDate.map { "\($0)" } ?? "远程未知"
        let current = mainDBLocalTradeDate > 0 ? "\(mainDBLocalTradeDate)" : "未知"
        if mainDBContentOnlyUpdate && mainDBState == .outdated {
            return "更新主库（最新 \(latest) 当前 \(current) · 内容有更新）"
        }
        return "更新主库（最新 \(latest) 当前 \(current)）"
    }

    /// 指标缓存行标题：远程取 CNB indicator-cache 生成日期，当前取本地 IndicatorCache 生成日期
    private var cacheTitle: String {
        if let err = cacheErrorMessage {
            return "更新指标缓存（失败：\(err)）"
        }
        let latest = Self.shortDate(cacheRemoteGeneratedAt)
        let current = Self.shortDate(cacheLocalCreatedAt)
        return "更新指标缓存（最新 \(latest) 当前 \(current)）"
    }

    private var mainDBBusy: Bool {
        switch mainDBState {
        case .checking, .downloading: return true
        default: return false
        }
    }

    private var cacheBusy: Bool {
        switch cacheState {
        case .checking, .downloading: return true
        default: return false
        }
    }

    /// 一键更新行标题（失败时显示原因）
    private var oneClickTitle: String {
        if oneClickState == .failed, let err = oneClickErrorMessage, !err.isEmpty {
            return "一键更新（失败：\(err)）"
        }
        return "一键更新（主库 → 指标缓存）"
    }

    private var oneClickBusy: Bool {
        switch oneClickState {
        case .checking, .downloading: return true
        default: return false
        }
    }

    /// 一键更新行的图标状态：主库/缓存任一行红叉 → 红叉；两者都绿勾 → 绿勾；
    /// 任一行进行中 → 跟随其进行中/进度；自身执行一键更新时按自身阶段/进度显示。
    private var oneClickDisplayState: RemoteState {
        if oneClickBusy { return oneClickState }
        if mainDBState == .outdated || mainDBState == .failed
            || cacheState == .outdated || cacheState == .failed {
            return .outdated
        }
        if mainDBState == .downloading || cacheState == .downloading { return .downloading }
        if mainDBState == .checking || cacheState == .checking { return .checking }
        if mainDBState == .latest && cacheState == .latest { return .latest }
        return .idle
    }

    private var oneClickDisplayPercent: Int {
        if oneClickBusy { return oneClickPercent }
        if mainDBState == .downloading { return mainDBDownloadPercent }
        if cacheState == .downloading { return cacheDownloadPercent }
        return 0
    }

    private var oneClickTappable: Bool {
        !oneClickBusy && !mainDBBusy && !cacheBusy
    }

    private var mainDBTappable: Bool { !mainDBBusy && !oneClickBusy }
    private var cacheTappable: Bool { !cacheBusy && !oneClickBusy }

    // MARK: - 在线服务（自动探测；离线点击重连）

    private func refreshServerStatus() {
        serverProbing = true
        KlineHTTPServer.shared.probe { ok in
            DispatchQueue.main.async {
                self.serverOK = ok
                self.serverProbing = false
                DebugLogger.shared.log("本地更新面板探测本地服务：\(ok ? "在线" : "离线")")
            }
        }
    }

    private func reconnectServer() {
        serverProbing = true
        // 旧监听失效后状态可能仍是 .ready，必须强制重建；随后复探确认结果
        KlineHTTPServer.shared.restart()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            KlineHTTPServer.shared.probe { ok in
                DispatchQueue.main.async {
                    self.serverOK = ok
                    self.serverProbing = false
                    DebugLogger.shared.log("本地服务重连：\(ok ? "成功" : "失败")")
                }
            }
        }
    }

    // MARK: - 检查新版（页面打开自动检查一次；有新版时点击 = 下载并安装）

    private func onRemoteRowTap() {
        switch remoteState {
        case .idle, .latest, .failed: checkGitHubUpdate()
        case .outdated:               downloadAndInstallLatest()
        case .checking, .downloading: break
        }
    }

    private func checkGitHubUpdate() {
        remoteState = .checking
        GitHubUpdateService.fetchLatestRelease { info, err in
            if let err = err {
                self.remoteState = .failed
                DebugLogger.shared.log("检查新版失败：\(err)")
                return
            }
            guard let n = info?.buildNumber else {
                // fetchRelease 正常路径必带构建号；缺失即远程未知，绝不能显示成"已是最新"
                self.remoteState = .failed
                DebugLogger.shared.log("检查新版失败：远程构建号缺失")
                return
            }
            let cur = GitHubUpdateService.currentBuildNumber
            self.remoteBuildNumber = n
            self.remoteIPASHA256 = info?.ipaSHA256
            if let c = cur, n > c {
                self.remoteState = .outdated
                DebugLogger.shared.log("发现新版本 #\(n)（当前 #\(c)）")
            } else {
                self.remoteState = .latest
                DebugLogger.shared.log("已是最新（远程 #\(n)，当前 #\(cur.map(String.init) ?? "?")）")
            }
        }
    }

    private func downloadAndInstallLatest() {
        // 先把现有 Kline.ipa 归档为 Kline_<当前构建号>.ipa，避免下载直接覆盖上一版
        archiveCurrentIPA()
        downloadPercent = 0
        remoteState = .downloading
        GitHubUpdateService.downloadLatestIPA(expectedSHA256: remoteIPASHA256, progress: { p in
            let pct = Int((p * 100).rounded())
            self.downloadPercent = min(100, max(0, pct))
        }) { _, err in
            if let err = err {
                self.remoteState = .failed
                DebugLogger.shared.log("下载最新 IPA 失败：\(err)")
                return
            }
            // 与 /install-local(scope=sandbox) 同一条链路：
            // 沙盒路径 IPA + opener 守护 → 装完自动打开新版（届时本页状态归零）
            KlineHTTPServer.shared.start()
            let dlURL = "http://127.0.0.1:\(KlineHTTPServer.shared.port)/sandbox/Downloads/Kline.ipa"
            let trollURL = "apple-magnifier://install?url=\(dlURL.percentEncodedForQuery)"
            // 拉起 TrollStore 前先申请后台执行时间：否则 App 切后台被挂起后，
            // TrollStore 从 127.0.0.1 取 IPA 会一直连得上却收不到数据，安装卡死（更谈不上自动打开）
            keepServingIPAForInstall()
            KlineHTTPServer.shared.triggerTrollStoreInstall(trollURL: trollURL)
            self.remoteState = .latest
            DebugLogger.shared.log("已下载最新 IPA，已拉起 TrollStore 安装")
        }
    }

    // MARK: - 更新引擎（引擎 Release 固定 tag → 下载 .tipa → TrollStore 安装）

    private func onEngineRowTap() {
        switch engineState {
        case .idle, .latest, .failed: checkEngineUpdate()
        case .outdated:               downloadAndInstallEngine()
        case .checking, .downloading: break
        }
    }

    private func checkEngineUpdate() {
        engineState = .checking
        GitHubUpdateService.fetchEngineRelease { info, err in
            if let err = err {
                self.engineState = .failed
                DebugLogger.shared.log("检查引擎更新失败：\(err)")
                return
            }
            guard let n = info?.buildNumber else {
                // CNB manifest 缺少构建号——远程状态未知，按失败处理（可点重试）
                self.engineState = .failed
                DebugLogger.shared.log("引擎 manifest 构建号解析失败")
                return
            }
            self.engineRemoteBuildNumber = n
            self.engineTipaSHA256 = info?.ipaSHA256
            let cur = PythonEngineHost.shared.installedEngineBuildNumber
            // 未安装 Engine.app（或内嵌引擎）时视为有新版：提示下载安装
            if let c = cur, n <= c {
                self.engineState = .latest
                DebugLogger.shared.log("引擎已是最新（远程 #\(n)，当前 #\(c)）")
            } else {
                self.engineState = .outdated
                DebugLogger.shared.log("发现新引擎 #\(n)（当前 \(cur.map { "#\($0)" } ?? "未安装")）")
            }
        }
    }

    private func downloadAndInstallEngine() {
        engineDownloadPercent = 0
        engineState = .downloading
        // 进度采样：PythonEngineHost.downloadTipa 内部维护 downloadProgress（主线程 0~1）
        let poll = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { t in
            self.engineDownloadPercent = min(100, max(0, Int((PythonEngineHost.shared.downloadProgress * 100).rounded())))
            if self.engineState != .downloading { t.invalidate() }
        }
        PythonEngineHost.shared.downloadTipa(from: GitHubUpdateService.engineTipaURL) { result in
            poll.invalidate()
            switch result {
            case .failure(let msg):
                self.engineState = .failed
                DebugLogger.shared.log("下载引擎包失败：\(msg)")
            case .success(let path):
                // Release digest 复核（与 sidecar 校验互为独立来源，双保险——对齐 App IPA 链路）
                if let problem = GitHubUpdateService.integrityProblem(at: path, expectedSHA256: self.engineTipaSHA256) {
                    try? FileManager.default.removeItem(atPath: path)
                    self.engineState = .failed
                    DebugLogger.shared.log("引擎包完整性校验失败：\(problem)")
                    return
                }
                // 与 App 行同一条安装链路：本地 HTTP /sandbox 路由 + opener 守护 + apple-magnifier URL
                PythonEngineHost.shared.installViaTrollStore()
                self.engineState = .latest
                DebugLogger.shared.log("已下载引擎包并通过校验，已拉起 TrollStore 安装")
            }
        }
    }

    // MARK: - 安装期间保持本地服务可服务

    /// 拉起 TrollStore 前申请一段后台执行时间：App 会随 URL scheme 切到后台，
    /// 若被系统挂起，本地 HTTP 监听虽然还能被连上，但没人回包 →
    /// TrollStore 取 127.0.0.1 的 IPA 会卡住（部署助手那条路有 USB 转发兜底，故只有手动安装会踩到）。
    /// 到期自动释放，不影响正常后台行为。
    private func keepServingIPAForInstall(seconds: Double = 30) {
        var taskID = UIBackgroundTaskIdentifier.invalid
        taskID = UIApplication.shared.beginBackgroundTask(withName: "kline-serve-ipa") {
            if taskID != .invalid {
                UIApplication.shared.endBackgroundTask(taskID)
                taskID = .invalid
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) {
            if taskID != .invalid {
                UIApplication.shared.endBackgroundTask(taskID)
                taskID = .invalid
            }
        }
        DebugLogger.shared.log("已申请后台执行时间 \(Int(seconds))s，确保 TrollStore 能取到沙盒 IPA")
    }

    // MARK: - 上一版 IPA 归档与清理（沙盒 Documents/Downloads）

    /// 下载新版前：把现有 Kline.ipa 改名为 Kline_<当前构建号>.ipa，
    /// 以便新版本有问题时可用归档包手动装回；随后只保留版本号最大的 N 个归档。
    private func archiveCurrentIPA() {
        let fm = FileManager.default
        let current = GitHubUpdateService.targetIpaPath                  // .../Documents/Downloads/Kline.ipa
        let dir = (current as NSString).deletingLastPathComponent
        guard fm.fileExists(atPath: current) else { return }             // 首次下载：无可归档
        let build = GitHubUpdateService.currentBuildNumber.map(String.init) ?? "unknown"
        let archive = dir + "/Kline_\(build).ipa"
        // 同版本重复下载：先清掉旧归档，避免同名 move 失败
        if fm.fileExists(atPath: archive) { try? fm.removeItem(atPath: archive) }
        do {
            // 同容器内直接 rename（跨容器会 EPERM，故不做跨目录搬运）
            try fm.moveItem(atPath: current, toPath: archive)
            DebugLogger.shared.log("已归档上一版 IPA：Kline_\(build).ipa")
        } catch {
            // 归档失败不阻断下载（下载流程会自行重建 Kline.ipa）
            DebugLogger.shared.log("归档上一版 IPA 失败：\(error)")
        }
        pruneArchives(in: dir, keeping: Self.archiveKeepCount)
    }

    /// 归档清理：目录内 Kline_<版本号>.ipa 超过 limit 个时，按版本号从大到小保留 limit 个
    private func pruneArchives(in dir: String, keeping limit: Int) {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: dir) else { return }
        var archives: [(version: Int, name: String)] = []
        for name in names where name.hasPrefix("Kline_") && name.hasSuffix(".ipa") {
            if let v = Int(name.dropFirst("Kline_".count).dropLast(".ipa".count)) {
                archives.append((v, name))
            }
        }
        guard archives.count > limit else { return }
        archives.sort { $0.version > $1.version }
        for item in archives.dropFirst(limit) {
            try? fm.removeItem(atPath: dir + "/" + item.name)
            DebugLogger.shared.log("清理旧归档 IPA：\(item.name)")
        }
    }

    // MARK: - 更新主库（CNB 周更主库）

    private func onMainDBRowTap() {
        guard !oneClickBusy else { return }
        oneClickState = .idle
        oneClickErrorMessage = nil
        switch mainDBState {
        case .idle, .latest, .failed: checkMainDBUpdate()
        case .outdated:               startMainDBUpdate()
        case .checking, .downloading: break
        }
    }

    private func refreshMainDBLocalTradeDate() {
        mainDBLocalTradeDate = CnbWeeklySync.readLocalState()?.tradeDate ?? 0
    }

    private func checkMainDBUpdate() {
        guard !mainDBBusy else { return }
        refreshMainDBLocalTradeDate()
        mainDBState = .checking
        CnbWeeklySync.fetchManifest { result in
            DispatchQueue.main.async {
                switch result {
                case .failure(let msg):
                    self.mainDBState = .failed
                    DebugLogger.shared.log("检查主库更新失败：\(msg)")
                case .success(let m):
                    let local = CnbWeeklySync.readLocalState()
                    let needsUpdate = CnbWeeklySync.isRemoteNewer(m, than: local)
                    self.mainDBManifest = m
                    self.mainDBRemoteTradeDate = m.tradeDate
                    self.mainDBLocalTradeDate = local?.tradeDate ?? 0
                    self.mainDBContentOnlyUpdate = needsUpdate && (local?.tradeDate == m.tradeDate)
                    self.mainDBState = needsUpdate ? .outdated : .latest
                }
            }
        }
    }

    private func startMainDBUpdate(onProgress: ((Double) -> Void)? = nil,
                                   completion: ((Bool) -> Void)? = nil) {
        guard let m = mainDBManifest, mainDBState != .downloading else {
            completion?(false)
            return
        }
        mainDBState = .downloading
        mainDBDownloadPercent = 0
        CnbWeeklySync.performUpdate(manifest: m, log: { _ in }, progress: { fraction, _ in
            self.mainDBDownloadPercent = min(100, max(0, Int((fraction * 100).rounded())))
            onProgress?(fraction)
        }, completion: { result in
            switch result {
            case .failure:
                self.mainDBState = .failed
                completion?(false)
            case .success:
                self.mainDBState = .latest
                self.refreshMainDBLocalTradeDate()
                // 主库替换后旧指标缓存已清空：缓存行标记为需更新
                self.cacheLocalCreatedAt = IndicatorDiskCache.readLocalCacheCreatedAt()
                if self.cacheRemoteIndex != nil { self.cacheState = .outdated }
                completion?(true)
            }
        })
    }

    // MARK: - 一键更新（先主库，完成后自动拉取指标缓存）

    private func onOneClickRowTap() {
        guard oneClickTappable else { return }
        startOneClickUpdate()
    }

    private func startOneClickUpdate() {
        guard !oneClickBusy, !mainDBBusy, !cacheBusy else { return }
        oneClickState = .checking
        oneClickPercent = 0
        oneClickErrorMessage = nil
        refreshMainDBLocalTradeDate()
        CnbWeeklySync.fetchManifest { result in
            DispatchQueue.main.async {
                switch result {
                case .failure(let msg):
                    self.mainDBState = .failed
                    self.oneClickState = .failed
                    self.oneClickErrorMessage = msg
                    DebugLogger.shared.log("一键更新：检查主库失败：\(msg)")
                case .success(let m):
                    let local = CnbWeeklySync.readLocalState()
                    let needsMain = CnbWeeklySync.isRemoteNewer(m, than: local)
                    self.mainDBManifest = m
                    self.mainDBRemoteTradeDate = m.tradeDate
                    self.mainDBLocalTradeDate = local?.tradeDate ?? 0
                    self.mainDBContentOnlyUpdate = needsMain && (local?.tradeDate == m.tradeDate)
                    self.mainDBState = needsMain ? .outdated : .latest
                    if needsMain {
                        self.oneClickState = .downloading
                        self.startMainDBUpdate(onProgress: { fraction in
                            // 进度回调是异步派发，可能晚于完成回调到达；仅更新进度，不覆盖最终状态
                            guard self.oneClickState == .downloading else { return }
                            self.oneClickPercent = min(100, max(0, Int((fraction * 100).rounded())))
                        }, completion: { ok in
                            if ok {
                                self.continueOneClickToCache()
                            } else {
                                self.oneClickState = .failed
                                self.oneClickErrorMessage = "主库更新失败"
                                DebugLogger.shared.log("一键更新：主库更新失败")
                            }
                        })
                    } else {
                        self.continueOneClickToCache()
                    }
                }
            }
        }
    }

    /// 主库完成后的第二步：检查并拉取指标缓存
    private func continueOneClickToCache() {
        oneClickState = .checking
        oneClickPercent = 0
        cacheLocalCreatedAt = IndicatorDiskCache.readLocalCacheCreatedAt()
        refreshMainDBLocalTradeDate()
        CnbWeeklySync.fetchIndicatorCacheIndex { result in
            DispatchQueue.main.async {
                switch result {
                case .failure(let msg):
                    self.cacheRemoteIndex = nil
                    self.cacheRemoteGeneratedAt = nil
                    self.cacheState = .failed
                    self.oneClickState = .failed
                    self.oneClickErrorMessage = msg
                    DebugLogger.shared.log("一键更新：检查指标缓存失败：\(msg)")
                case .success(let idx):
                    self.cacheRemoteIndex = idx
                    let remoteDate = Self.parseISODate(idx.generatedAt)
                        ?? idx.generatedAtUnix.map { Date(timeIntervalSince1970: $0) }
                    self.cacheRemoteGeneratedAt = remoteDate
                    let local = self.cacheLocalCreatedAt
                    let localOK: Bool = {
                        guard let local, let remoteDate else { return false }
                        return local >= remoteDate
                    }()
                    let sourceTrade = idx.sourceMainTradeDate ?? 0
                    let mainBehind = sourceTrade > 0 && self.mainDBLocalTradeDate > 0
                        && self.mainDBLocalTradeDate < sourceTrade
                    let needsCache = !(localOK && !mainBehind)
                    self.cacheState = needsCache ? .outdated : .latest
                    if needsCache {
                        self.oneClickState = .downloading
                        self.oneClickPercent = 0
                        self.startCacheUpdate(onProgress: { fraction in
                            // 进度回调是异步派发，可能晚于完成回调到达；仅更新进度，不覆盖最终状态
                            guard self.oneClickState == .downloading else { return }
                            self.oneClickPercent = min(100, max(0, Int((fraction * 100).rounded())))
                        }, completion: { ok, err in
                            if ok {
                                self.oneClickState = .latest
                                self.oneClickErrorMessage = nil
                                DebugLogger.shared.log("一键更新完成：主库与指标缓存均为最新")
                            } else {
                                self.oneClickState = .failed
                                self.oneClickErrorMessage = err ?? "指标缓存更新失败"
                                DebugLogger.shared.log("一键更新：指标缓存更新失败：\(err ?? "未知")")
                            }
                        })
                    } else {
                        self.oneClickState = .latest
                        self.oneClickErrorMessage = nil
                        DebugLogger.shared.log("一键更新完成：主库与指标缓存均已是最新")
                    }
                }
            }
        }
    }

    // MARK: - 更新指标缓存（CNB indicator-cache）

    private func onCacheRowTap() {
        guard !oneClickBusy else { return }
        oneClickState = .idle
        oneClickErrorMessage = nil
        switch cacheState {
        case .idle, .latest, .failed: checkCacheUpdate()
        case .outdated:               startCacheUpdate()
        case .checking, .downloading: break
        }
    }

    private func checkCacheUpdate() {
        guard !cacheBusy else { return }
        cacheState = .checking
        cacheErrorMessage = nil
        cacheLocalCreatedAt = IndicatorDiskCache.readLocalCacheCreatedAt()
        refreshMainDBLocalTradeDate()
        CnbWeeklySync.fetchIndicatorCacheIndex { result in
            DispatchQueue.main.async {
                switch result {
                case .failure(let msg):
                    self.cacheRemoteIndex = nil
                    self.cacheRemoteGeneratedAt = nil
                    self.cacheState = .failed
                    DebugLogger.shared.log("检查指标缓存失败：\(msg)")
                case .success(let idx):
                    self.cacheRemoteIndex = idx
                    let remoteDate = Self.parseISODate(idx.generatedAt)
                        ?? idx.generatedAtUnix.map { Date(timeIntervalSince1970: $0) }
                    self.cacheRemoteGeneratedAt = remoteDate
                    let local = self.cacheLocalCreatedAt
                    let localOK: Bool = {
                        guard let local, let remoteDate else { return false }
                        return local >= remoteDate
                    }()
                    let sourceTrade = idx.sourceMainTradeDate ?? 0
                    let mainBehind = sourceTrade > 0 && self.mainDBLocalTradeDate > 0
                        && self.mainDBLocalTradeDate < sourceTrade
                    self.cacheState = (localOK && !mainBehind) ? .latest : .outdated
                }
            }
        }
    }

    private func startCacheUpdate(onProgress: ((Double) -> Void)? = nil,
                                  completion: ((Bool, String?) -> Void)? = nil) {
        guard let idx = cacheRemoteIndex, cacheState != .downloading else {
            completion?(false, "状态不可更新")
            return
        }
        let sourceTrade = idx.sourceMainTradeDate ?? 0
        let localTrade = CnbWeeklySync.readLocalState()?.tradeDate ?? 0
        if sourceTrade > 0 && localTrade < sourceTrade {
            // 本地主库落后：先自动更新主库，成功后再继续下载缓存
            if mainDBState == .downloading {
                // 主库正在下载中：保持待更新态，等主库完成后再点即可，不置红叉
                cacheState = .outdated
                completion?(false, "主库正在更新中")
                return
            }
            guard mainDBManifest != nil else {
                // 主库 manifest 尚未拉取：先触发检查，缓存保持待更新态
                cacheState = .outdated
                checkMainDBUpdate()
                completion?(false, "主库信息未就绪")
                return
            }
            startMainDBUpdate(completion: { ok in
                if ok {
                    self.startCacheUpdate(onProgress: onProgress, completion: completion)
                } else {
                    self.cacheState = .failed
                    completion?(false, "主库更新失败")
                }
            })
            return
        }
        cacheState = .downloading
        cacheDownloadPercent = 0
        CnbIndicatorCacheSync.performUpdate(index: idx, log: { _ in }, progress: { fraction, _ in
            self.cacheDownloadPercent = min(100, max(0, Int((fraction * 100).rounded())))
            onProgress?(fraction)
        }, completion: { result in
            switch result {
            case .failure(let msg):
                self.cacheState = .failed
                self.cacheErrorMessage = msg
                DebugLogger.shared.log("更新指标缓存失败：\(msg)")
                completion?(false, msg)
            case .success:
                self.cacheState = .latest
                self.cacheErrorMessage = nil
                self.cacheLocalCreatedAt = IndicatorDiskCache.readLocalCacheCreatedAt()
                completion?(true, nil)
            }
        })
    }

    private static func parseISODate(_ s: String?) -> Date? {
        guard let s, !s.isEmpty else { return nil }
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        if let d = f.date(from: s) { return d }
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f.date(from: s)
    }

    private static func shortDate(_ d: Date?) -> String {
        guard let d else { return "未知" }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "MM-dd HH:mm"
        return f.string(from: d)
    }
}
