//
//  CnbWeeklySyncView.swift
//  Kline
//
//  个人中心 → 调试工具 →「行情主库周更（CNB）」全屏页：
//  手动检查 CNB 周更主库（manifest 交易日比对）→ 下载分片并解压校验 → 原子替换本地主库。
//  验证用调试页，展示本地/远程交易日、文件大小与分片信息、下载进度与完整日志。
//

import SwiftUI
import UIKit
import Combine

// MARK: - 模型（单例：关闭页面不丢运行状态）

final class CnbWeeklySyncModel: ObservableObject {

    static let shared = CnbWeeklySyncModel()

    enum CheckState: Equatable {
        case idle
        case checking
        case latest
        case outdated
        case failed
    }

    // MARK: 本地状态

    @Published var localTradeDate = 0
    @Published var localMetaCount = 0
    @Published var localDBSize: Int64 = 0
    @Published var localStateText = "读取中…"
    @Published var diskFreeBytes: Int64 = 0
    /// 本地交易日是否来自上次周更记录（否则回落到 meta.max(last_date)）
    @Published var localFromAppliedRecord = false

    // MARK: 远程状态

    @Published var remoteTradeDate: Int? = nil
    @Published var remoteMetaCount: Int? = nil
    @Published var remoteGeneratedText = "—"
    @Published var remoteCompressedText = "—"
    @Published var remoteOriginalText = "—"
    @Published var remoteChunkText = "—"
    @Published var remoteCompressedSHA256Prefix = "—"

    // MARK: 主库 / 指标缓存日期对照

    /// 本地指标缓存生成时间（Documents/IndicatorCache/manifest.json 的 createdAt）
    @Published var localCacheCreatedAt: Date? = nil
    /// CNB 指标缓存生成时间 / 对应主库交易日 / 提交时间（indicator-cache/index.json）
    @Published var remoteCacheGeneratedAt: Date? = nil
    @Published var remoteCacheSourceMainTradeDate: Int? = nil
    @Published var remoteCachePushedAt: Date? = nil
    @Published var remoteCacheIndex: CnbWeeklySync.CnbIndicatorCacheIndex? = nil
    @Published var cacheDownloadSizeText = "—"
    @Published var isCacheDownloading = false
    /// 远程主库生成时间（用于缓存日期兜底比较）
    @Published var remoteGeneratedDate: Date? = nil
    /// 云上主库 ↔ 缓存是否匹配（nil = 尚未比对）
    @Published var cachePairMatched: Bool? = nil
    @Published var cachePairText = "尚未检查"
    /// 本地指标缓存 ↔ CNB 缓存是否最新（nil = 尚未比对）
    @Published var localCacheLatest: Bool? = nil
    @Published var localCacheCompareText = "尚未检查"

    // MARK: 检查状态

    @Published var checkState: CheckState = .idle
    @Published var checkMessage = "尚未检查"

    // MARK: 运行状态

    @Published var isBusy = false
    @Published var stageText = "空闲"
    @Published var progressValue: Double? = nil
    @Published var elapsedText = ""
    @Published var logLines: [String] = []
    @Published var errorText: String? = nil
    @Published var successText: String? = nil

    private var manifest: CnbWeeklyManifest?
    private var runStartAt: Date?
    private var elapsedTimer: Timer?

    var remoteAvailable: Bool { manifest != nil }
    var canUpdate: Bool { !isBusy && checkState == .outdated && manifest != nil }
    var canCheck: Bool { !isBusy && checkState != .checking }

    private init() {
        refreshLocal()
    }

    // MARK: - 本地状态

    func refreshLocal() {
        diskFreeBytes = CnbWeeklySync.freeDiskBytes()
        // 本地指标缓存生成日期：后台只读 manifest 尾部 4KB，不解析 16MB 全量 manifest
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let d = IndicatorDiskCache.readLocalCacheCreatedAt()
            DispatchQueue.main.async {
                self?.localCacheCreatedAt = d
                self?.updateCacheCompare()
            }
        }
        guard let st = CnbWeeklySync.readLocalState() else {
            localTradeDate = 0
            localMetaCount = 0
            localDBSize = 0
            localFromAppliedRecord = false
            localStateText = "未找到 Documents/tdx.db"
            return
        }
        localTradeDate = st.tradeDate
        localMetaCount = st.metaCount
        localDBSize = st.dbBytes
        localFromAppliedRecord = st.storedTradeDate > 0 && st.tradeDate == st.storedTradeDate
        let source = localFromAppliedRecord ? "周更记录" : "meta.max(last_date)"
        localStateText = "交易日 \(st.tradeDate) · \(st.metaCount) 只 · \(CnbWeeklySync.formatBytes(st.dbBytes))（来源：\(source)）"
    }

    // MARK: - 检查更新

    func checkForUpdate() {
        guard !isBusy, checkState != .checking else { return }
        errorText = nil
        successText = nil
        checkState = .checking
        checkMessage = "正在拉取 CNB manifest…"
        refreshLocal()
        CnbWeeklySync.fetchManifest { [weak self] result in
            guard let self = self else { return }
            switch result {
            case .failure(let msg):
                self.checkState = .failed
                self.checkMessage = "检查失败：\(msg)"
                self.errorText = msg
            case .success(let m):
                self.manifest = m
                self.remoteTradeDate = m.tradeDate
                self.remoteMetaCount = m.parser?.metaCount
                self.remoteGeneratedText = m.generatedAtISO ?? (m.generatedAt.map { String($0) } ?? "—")
                self.remoteGeneratedDate = Self.parseISO(m.generatedAtISO)
                    ?? m.generatedAt.map { Date(timeIntervalSince1970: TimeInterval($0)) }
                self.remoteCompressedText = CnbWeeklySync.formatBytes(m.db.compressedBytes)
                self.remoteOriginalText = CnbWeeklySync.formatBytes(m.db.originalBytes)
                self.remoteChunkText = "\(m.db.chunks.count) 片（\(m.db.compression)）"
                self.remoteCompressedSHA256Prefix = String(m.db.compressedSHA256.prefix(12)) + "…"
                self.refreshLocal()
                self.refreshRemoteCacheInfo()
                if m.tradeDate > self.localTradeDate {
                    self.checkState = .outdated
                    let localText = self.localTradeDate > 0 ? "\(self.localTradeDate)" : "未知"
                    self.checkMessage = "发现新主库：交易日 \(m.tradeDate)（本地 \(localText)）"
                    self.appendLog("发现新主库：远程交易日 \(m.tradeDate) > 本地 \(localText)")
                } else {
                    self.checkState = .latest
                    self.checkMessage = "已是最新：交易日 \(self.localTradeDate)"
                    self.appendLog("已是最新：远程交易日 \(m.tradeDate) ≤ 本地 \(self.localTradeDate)，无需更新")
                }
            }
        }
    }

    // MARK: - 主库 / 指标缓存日期对照

    /// 拉取 CNB 指标缓存 index.json，刷新云上主库↔缓存、本地缓存↔CNB 缓存两组对照。
    func refreshRemoteCacheInfo() {
        CnbWeeklySync.fetchIndicatorCacheIndex { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let idx):
                self.remoteCacheIndex = idx
                self.remoteCacheGeneratedAt = Self.parseISO(idx.generatedAt)
                    ?? idx.generatedAtUnix.map { Date(timeIntervalSince1970: $0) }
                self.remoteCacheSourceMainTradeDate = idx.sourceMainTradeDate
                self.remoteCachePushedAt = Self.parseISO(idx.pushedAt)
                let downloadBytes = idx.compressedShardBytes ?? idx.totalStoredBytes ?? 0
                self.cacheDownloadSizeText = "下载 \(CnbWeeklySync.formatBytes(downloadBytes)) / 解压后 \(CnbWeeklySync.formatBytes(idx.originalPackBytes))"
            case .failure(let msg):
                self.remoteCacheIndex = nil
                self.remoteCacheGeneratedAt = nil
                self.remoteCacheSourceMainTradeDate = nil
                self.remoteCachePushedAt = nil
                self.cacheDownloadSizeText = "—"
                self.appendLog("指标缓存索引获取失败：\(msg)")
            }
            self.updateCacheCompare()
        }
    }

    /// 是否可下载指标缓存：需已拉取远程索引、空闲、且本地主库不落后于 CNB 主库
    /// （缓存对应新主库，本地旧主库会被数据指纹校验拒绝，且更新主库会清掉旧缓存，所以必须先更新主库）
    var canDownloadCache: Bool {
        guard !isBusy, remoteCacheIndex != nil else { return false }
        if let rt = remoteTradeDate, localTradeDate < rt { return false }
        return true
    }

    /// 下载 CNB 指标缓存并替换本地 Documents/IndicatorCache
    func startCacheDownload() {
        guard !isBusy, let idx = remoteCacheIndex else { return }
        if let rt = remoteTradeDate, localTradeDate < rt {
            errorText = "本地主库落后于 CNB 主库（本地 \(localTradeDate)，远程 \(rt)），请先更新主库再下载指标缓存"
            appendLog("下载指标缓存中止：本地主库落后，先更新主库")
            return
        }
        isBusy = true
        isCacheDownloading = true
        errorText = nil
        successText = nil
        progressValue = 0
        stageText = "准备下载指标缓存…"
        logLines = []
        refreshLocal()
        runStartAt = Date()
        elapsedText = "已用时 0 秒"
        setIdleTimerDisabled(true)
        startElapsedTimer()
        let downloadBytes = idx.compressedShardBytes ?? idx.totalStoredBytes ?? 0
        appendLog("开始下载指标缓存：生成 \(Self.formatDate(remoteCacheGeneratedAt)) · 下载 \(CnbWeeklySync.formatBytes(downloadBytes)) · 解压后 \(CnbWeeklySync.formatBytes(idx.originalPackBytes))")
        appendLog("将替换 Documents/IndicatorCache，请保持 App 前台且不要锁屏")
        CnbIndicatorCacheSync.performUpdate(index: idx, log: { [weak self] line in
            self?.appendLog(line)
        }, progress: { [weak self] fraction, text in
            guard let self else { return }
            self.progressValue = fraction
            self.stageText = text
        }, completion: { [weak self] result in
            guard let self else { return }
            self.stopElapsedTimer()
            self.isCacheDownloading = false
            self.isBusy = false
            self.setIdleTimerDisabled(false)
            self.refreshLocal()
            switch result {
            case .failure(let msg):
                self.errorText = msg
                self.stageText = "指标缓存更新失败"
                self.progressValue = nil
                self.appendLog("指标缓存更新失败：\(msg)")
            case .success(let summary):
                self.progressValue = 1.0
                self.stageText = "指标缓存更新完成"
                self.successText = "指标缓存已更新（\(summary.entryCount) 条，\(CnbWeeklySync.formatBytes(summary.decodedBytes))，耗时 \(String(format: "%.1f", summary.elapsed)) 秒）"
                self.appendLog("指标缓存更新成功：\(summary.entryCount) 条")
            }
        })
    }

    /// 依据日期计算匹配/最新结论：
    /// - 云上：缓存声明对应的主库交易日 == CNB 主库交易日（缺失时退回“缓存生成时间 ≥ 主库生成时间”）
    /// - 本地缓存：本地缓存生成时间 ≥ CNB 缓存生成时间
    func updateCacheCompare() {
        guard let remoteTrade = remoteTradeDate else {
            cachePairMatched = nil
            cachePairText = "尚未检查"
            localCacheLatest = nil
            localCacheCompareText = "尚未检查"
            return
        }
        if let src = remoteCacheSourceMainTradeDate {
            let ok = src == remoteTrade
            cachePairMatched = ok
            cachePairText = ok ? "匹配（同为主库交易日 \(src)）"
                : "不匹配（缓存对应主库 \(src)，当前主库 \(remoteTrade)）"
        } else if let cg = remoteCacheGeneratedAt, let mg = remoteGeneratedDate {
            let ok = cg >= mg
            cachePairMatched = ok
            cachePairText = ok ? "匹配（缓存生成晚于主库）" : "不匹配（缓存早于主库生成）"
        } else {
            cachePairMatched = nil
            cachePairText = "未获取到 CNB 指标缓存日期"
        }
        if let rg = remoteCacheGeneratedAt {
            if let lg = localCacheCreatedAt {
                let ok = lg >= rg
                localCacheLatest = ok
                localCacheCompareText = ok ? "本地缓存已最新" : "本地缓存落后于 CNB 缓存"
            } else {
                localCacheLatest = false
                localCacheCompareText = "本地无指标缓存"
            }
        } else {
            localCacheLatest = nil
            localCacheCompareText = "未获取到 CNB 指标缓存日期"
        }
    }

    static func parseISO(_ s: String?) -> Date? {
        guard let s, !s.isEmpty else { return nil }
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        if let d = f.date(from: s) { return d }
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f.date(from: s)
    }

    static func formatDate(_ date: Date?) -> String {
        guard let date else { return "—" }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm"
        return f.string(from: date)
    }

    // MARK: - 下载并替换

    func startUpdate() {
        guard !isBusy, let m = manifest else { return }
        guard m.tradeDate > localTradeDate else {
            checkState = .latest
            checkMessage = "已是最新：交易日 \(localTradeDate)"
            return
        }
        isBusy = true
        errorText = nil
        successText = nil
        progressValue = 0
        stageText = "准备更新…"
        logLines = []
        refreshLocal()
        runStartAt = Date()
        elapsedText = "已用时 0 秒"
        setIdleTimerDisabled(true)
        startElapsedTimer()
        appendLog("开始更新主库：交易日 \(m.tradeDate) · \(m.db.chunks.count) 片 · 压缩 \(CnbWeeklySync.formatBytes(m.db.compressedBytes)) · 解压后 \(CnbWeeklySync.formatBytes(m.db.originalBytes))")
        appendLog("请保持 App 前台且不要锁屏；更新完成后旧主库备份为 Documents/tdx.db.bak")

        CnbWeeklySync.performUpdate(manifest: m, log: { [weak self] line in
            self?.appendLog(line)
        }, progress: { [weak self] fraction, text in
            guard let self = self else { return }
            self.progressValue = fraction
            self.stageText = text
        }, completion: { [weak self] result in
            guard let self = self else { return }
            self.stopElapsedTimer()
            self.isBusy = false
            self.setIdleTimerDisabled(false)
            self.refreshLocal()
            switch result {
            case .failure(let msg):
                self.errorText = msg
                self.stageText = "更新失败"
                self.progressValue = nil
                self.appendLog("更新失败：\(msg)")
                if let mm = self.manifest, mm.tradeDate > self.localTradeDate {
                    self.checkState = .outdated
                    self.checkMessage = "有新版但更新失败，可重试"
                } else {
                    self.checkState = .failed
                    self.checkMessage = "更新失败：\(msg)"
                }
            case .success(let summary):
                self.progressValue = 1.0
                self.stageText = "更新完成"
                let elapsed = String(format: "%.1f", summary.elapsed)
                self.successText = "已更新至交易日 \(summary.tradeDate)（\(summary.metaCount) 只，耗时 \(elapsed) 秒）；旧主库已备份为 Documents/tdx.db.bak"
                self.checkState = .latest
                self.checkMessage = "已是最新：交易日 \(self.localTradeDate)"
                self.appendLog("更新成功：交易日 \(summary.tradeDate) · meta \(summary.metaCount) 只 · 耗时 \(elapsed) 秒")
            }
            self.refreshLocal()
        })
    }

    // MARK: - 日志 / 计时 / 锁屏

    func appendLog(_ line: String) {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "HH:mm:ss"
        logLines.append("[\(f.string(from: Date()))] \(line)")
        if logLines.count > 300 {
            logLines.removeFirst(logLines.count - 300)
        }
    }

    private func startElapsedTimer() {
        elapsedTimer?.invalidate()
        elapsedTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            guard let self = self, let start = self.runStartAt else { return }
            self.elapsedText = String(format: "已用时 %.0f 秒", Date().timeIntervalSince(start))
        }
    }

    private func stopElapsedTimer() {
        elapsedTimer?.invalidate()
        elapsedTimer = nil
    }

    private func setIdleTimerDisabled(_ disabled: Bool) {
        DispatchQueue.main.async {
            UIApplication.shared.isIdleTimerDisabled = disabled
        }
    }
}

// MARK: - 页面

struct CnbWeeklySyncView: View {

    var onClose: () -> Void
    @ObservedObject private var model = CnbWeeklySyncModel.shared
    @State private var showConfirmUpdate = false
    @State private var showConfirmCacheDownload = false

    var body: some View {
        VStack(spacing: 0) {
            navBar
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    statusSection
                    actionSection
                    if model.isBusy || model.errorText != nil || model.successText != nil {
                        progressSection
                    }
                    outputSection
                }
                .padding()
            }
        }
        .background(AppColors.pageBackground.ignoresSafeArea())
        .ignoresSafeArea(.container, edges: .bottom)
        .onAppear {
            model.refreshLocal()
            if !model.isBusy, model.checkState == .idle {
                model.checkForUpdate()
            }
        }
        .alert("更新行情主库？", isPresented: $showConfirmUpdate) {
            Button("取消", role: .cancel) {}
            Button("下载并替换") { model.startUpdate() }
        } message: {
            Text("将下载约 \(model.remoteCompressedText)（解压后 \(model.remoteOriginalText)），校验通过后原子替换 Documents/tdx.db，旧库备份为 tdx.db.bak。请保持 App 前台。")
        }
        .alert("下载并替换指标缓存？", isPresented: $showConfirmCacheDownload) {
            Button("取消", role: .cancel) {}
            Button("下载并替换") { model.startCacheDownload() }
        } message: {
            Text("将下载 \(model.cacheDownloadSizeText)，解压后替换 Documents/IndicatorCache。下载期间请保持 App 前台且不要锁屏；若本地主库落后，请先更新主库。")
        }
    }

    // MARK: 导航栏

    private var navBar: some View {
        HStack {
            Button(action: { onClose() }) {
                Image(systemName: "chevron.left")
                    .font(.system(size: 24))
            }
            .padding(.leading, 16)
            .disabled(model.isBusy)

            Text("行情主库周更（CNB）")
                .font(.system(size: 22, weight: .bold))
                .lineLimit(1)
                .minimumScaleFactor(0.7)

            Spacer()
        }
        .background(AppColors.pageBackground)
        .frame(height: 56)
    }

    // MARK: 状态区

    private var statusSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("版本与清单")
                .font(.system(size: 13, weight: .semibold))
                .foregroundColor(AppColors.textSecondary)

            VStack(spacing: 0) {
                infoRow(title: "本地主库", value: model.localStateText, valueColor: AppColors.textPrimary)
                Divider()
                infoRow(title: "远程交易日（CNB）",
                        value: model.remoteTradeDate.map { "\($0)" } ?? "未获取",
                        valueColor: remoteDateColor)
                Divider()
                infoRow(title: "远程标的数", value: model.remoteMetaCount.map { "\($0) 只" } ?? "—")
                Divider()
                infoRow(title: "远程生成时间", value: model.remoteGeneratedText)
                Divider()
                infoRow(title: "CNB 指标缓存生成", value: CnbWeeklySyncModel.formatDate(model.remoteCacheGeneratedAt))
                Divider()
                infoRow(title: "缓存对应主库交易日",
                        value: model.remoteCacheSourceMainTradeDate.map { "\($0)" } ?? "—",
                        valueColor: cachePairColor)
                Divider()
                infoRow(title: "CNB 缓存提交时间", value: CnbWeeklySyncModel.formatDate(model.remoteCachePushedAt))
                Divider()
                infoRow(title: "指标缓存大小", value: model.cacheDownloadSizeText)
                Divider()
                infoRow(title: "本地指标缓存生成", value: CnbWeeklySyncModel.formatDate(model.localCacheCreatedAt))
                Divider()
                infoRow(title: "云上主库 ↔ 缓存", value: model.cachePairText, valueColor: cachePairColor)
                Divider()
                infoRow(title: "本地缓存 ↔ CNB 缓存", value: model.localCacheCompareText, valueColor: localCacheCompareColor)
                Divider()
                infoRow(title: "压缩 / 解压后",
                        value: model.remoteAvailable ? "\(model.remoteCompressedText) / \(model.remoteOriginalText)" : "—")
                Divider()
                infoRow(title: "分片信息", value: model.remoteAvailable ? model.remoteChunkText : "—")
                Divider()
                infoRow(title: "压缩流 sha256", value: model.remoteCompressedSHA256Prefix)
                Divider()
                infoRow(title: "检查状态", value: model.checkMessage, valueColor: checkColor)
                Divider()
                infoRow(title: "磁盘可用空间", value: CnbWeeklySync.formatBytes(model.diskFreeBytes))
            }
            .background(AppColors.cardBackground)
            .cornerRadius(12)

            Text("数据源：CNB 仓库 sunchuquin/kline-data（tdx-data 分支 tdx 目录，每周六 08:30 生成）。更新只升不降：远程 trade_date 大于本地交易日才允许替换。下载为流式解压（不保存压缩分片），校验分片 sha256、压缩流 sha256、original_sha256、SQLite integrity_check 与表/列/行数后原子换入。主库替换后自动刷新自选/模拟交易/训练/行情缓存并重锚 metaID；tdx_live.db 若未比新主库更新会被清理，避免旧值覆盖。")
                .font(.system(size: 12))
                .foregroundColor(AppColors.textSecondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 4)
                .padding(.top, 4)
        }
    }

    private var remoteDateColor: Color {
        guard model.remoteTradeDate != nil else { return AppColors.textTertiary }
        return model.checkState == .outdated ? AppColors.statusWarning : AppColors.statusSuccess
    }

    private var checkColor: Color {
        switch model.checkState {
        case .idle: return AppColors.textTertiary
        case .checking: return AppColors.statusWarning
        case .latest: return AppColors.statusSuccess
        case .outdated: return AppColors.statusWarning
        case .failed: return AppColors.statusError
        }
    }

    private var cachePairColor: Color {
        switch model.cachePairMatched {
        case .some(true): return AppColors.statusSuccess
        case .some(false): return AppColors.statusWarning
        case .none: return AppColors.textTertiary
        }
    }

    private var localCacheCompareColor: Color {
        switch model.localCacheLatest {
        case .some(true): return AppColors.statusSuccess
        case .some(false): return AppColors.statusWarning
        case .none: return AppColors.textTertiary
        }
    }

    // MARK: 操作区

    private var actionSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("操作")
                .font(.system(size: 13, weight: .semibold))
                .foregroundColor(AppColors.textSecondary)

            VStack(spacing: 0) {
                actionRow(title: "检查更新（拉取 CNB manifest）",
                          systemImage: "arrow.clockwise",
                          enabled: model.canCheck,
                          showSpinner: model.checkState == .checking) {
                    model.checkForUpdate()
                }
                Divider()
                actionRow(title: updateButtonTitle,
                          systemImage: "arrow.down.circle",
                          enabled: model.canUpdate,
                          showSpinner: model.isBusy && !model.isCacheDownloading) {
                    showConfirmUpdate = true
                }
                Divider()
                actionRow(title: cacheDownloadButtonTitle,
                          systemImage: "square.and.arrow.down",
                          enabled: model.canDownloadCache,
                          showSpinner: model.isCacheDownloading) {
                    showConfirmCacheDownload = true
                }
                Divider()
                actionRow(title: "刷新本地状态",
                          systemImage: "info.circle",
                          enabled: !model.isBusy) {
                    model.refreshLocal()
                }
            }
            .background(AppColors.cardBackground)
            .cornerRadius(12)
        }
    }

    private var updateButtonTitle: String {
        if model.isBusy { return model.isCacheDownloading ? "正在处理…" : "正在更新主库…" }
        if let d = model.remoteTradeDate, model.checkState == .outdated || model.checkState == .latest {
            return model.checkState == .outdated
                ? "下载并替换主库（交易日 \(d)）"
                : "已是最新（交易日 \(d)）"
        }
        return "下载并替换主库（先检查更新）"
    }

    private var cacheDownloadButtonTitle: String {
        if model.isCacheDownloading { return "正在下载指标缓存…" }
        if model.isBusy { return "正在处理…" }
        if model.remoteCacheIndex == nil { return "下载指标缓存（先检查更新）" }
        if let rt = model.remoteTradeDate, model.localTradeDate < rt {
            return "先更新主库后再下载指标缓存"
        }
        return "下载并替换指标缓存（CNB）"
    }

    // MARK: 进度 / 结果

    private var progressSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(model.isBusy ? "更新进度" : "结果")
                .font(.system(size: 13, weight: .semibold))
                .foregroundColor(AppColors.textSecondary)

            VStack(alignment: .leading, spacing: 10) {
                if model.isBusy {
                    HStack(spacing: 10) {
                        if let p = model.progressValue {
                            ProgressView(value: p)
                                .frame(maxWidth: 220)
                            Text("\(Int((p * 100).rounded()))%")
                                .font(.system(size: 12, design: .monospaced))
                                .foregroundColor(AppColors.textSecondary)
                        } else {
                            ProgressView()
                        }
                        Spacer(minLength: 0)
                    }
                    Text(model.stageText)
                        .font(.system(size: 15))
                        .foregroundColor(AppColors.textPrimary)
                        .fixedSize(horizontal: false, vertical: true)
                    if !model.elapsedText.isEmpty {
                        Text(model.elapsedText)
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundColor(AppColors.textSecondary)
                    }
                }
                if let success = model.successText, !success.isEmpty {
                    Text(success)
                        .font(.system(size: 13))
                        .foregroundColor(AppColors.statusSuccess)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let err = model.errorText, !err.isEmpty {
                    Text(err)
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundColor(AppColors.statusError)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(AppColors.cardBackground)
            .cornerRadius(12)
        }
    }

    // MARK: 日志

    private var outputSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("更新日志")
                .font(.system(size: 13, weight: .semibold))
                .foregroundColor(AppColors.textSecondary)

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        if model.logLines.isEmpty {
                            Text("（暂无日志）")
                                .font(.system(size: 12, design: .monospaced))
                                .foregroundColor(AppColors.textTertiary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        ForEach(Array(model.logLines.enumerated()), id: \.offset) { index, line in
                            Text(line)
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundColor(AppColors.textSecondary)
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .id(index)
                        }
                    }
                    .padding(10)
                }
                .frame(maxHeight: 300)
                .background(AppColors.cardBackground)
                .cornerRadius(12)
                .onChange(of: model.logLines.count) { count in
                    proxy.scrollTo(max(0, count - 1), anchor: .bottom)
                }
            }
        }
    }

    // MARK: 通用行

    private func actionRow(title: String, systemImage: String,
                           tint: Color = AppColors.accent,
                           enabled: Bool,
                           showSpinner: Bool = false,
                           action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Text(title)
                    .font(.system(size: 16))
                    .foregroundColor(enabled ? AppColors.textPrimary : AppColors.textTertiary)
                Spacer(minLength: 12)
                if showSpinner {
                    ProgressView()
                        .frame(width: 24, height: 24)
                } else {
                    Image(systemName: systemImage)
                        .font(.system(size: 18))
                        .foregroundColor(enabled ? tint : AppColors.textTertiary)
                        .frame(width: 24, height: 24)
                }
            }
            .padding(.horizontal, 16)
            .frame(height: 48)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
    }

    private func infoRow(title: String, value: String,
                         valueColor: Color = AppColors.textSecondary) -> some View {
        HStack(spacing: 10) {
            Text(title)
                .font(.system(size: 15))
            Spacer(minLength: 12)
            Text(value)
                .font(.system(size: 14))
                .foregroundColor(valueColor)
                .lineLimit(3)
                .minimumScaleFactor(0.7)
                .multilineTextAlignment(.trailing)
        }
        .padding(.horizontal, 16)
        .frame(minHeight: 48)
    }
}
