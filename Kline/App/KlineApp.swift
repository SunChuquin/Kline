//
//  KlineApp.swift
//  Kline
//
//  Created by 孙楚坤 on 2026/6/19.
//

import SwiftUI
import UIKit

/// 方向：跟随系统自动旋转（支持全部方向，竖屏即竖屏比例布局）。
/// 方向声明见 pbxproj 的 INFOPLIST_KEY_UISupportedInterfaceOrientations_*，
/// 此处不再做任何强制锁定。
final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication,
                     supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        return .all
    }
}

@main
struct KlineApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) var appDelegate

    /// 应用版本号，便于通过设备日志识别已安装的构建
    static let appVersion = "1.0.2"

    init() {
        // UI 测试专用：带 -uitest-reset 启动时先清空用户态（用例级 hermetic 隔离，见 UITestStateReset）。
        // 必须放在任何 Store 读盘之前，故置于 init 首行。
        UITestStateReset.runIfRequested()

        // 日志滚动：上次会话归档为 debug_log.prev.txt（保留一份），本次清空重新记录；
        // 排障取证通道：debug_log.txt（本次）/ debug_log.prev.txt（上次）/ py_stderr.log
        DebugLogger.shared.rollOnLaunch()
        DebugLogger.shared.log("== App 启动 == 版本:\(KlineApp.appVersion)")

        // 启动本地 HTTP 服务器（A2 本地更新安装 + 🥈 远程更新触发）
        KlineHTTPServer.shared.start()

        // 每日首次打开：后台联网检查并刷新全部标的名称为腾讯最新简称（仅变更时写主库 meta.name；
        // 执行日期持久化在 Documents/meta_name_sync.json；UI 测试不触发网络）
        if !UITestStateReset.isRequested {
            MetaNameSync.start()
        }

        // 【首帧引擎实验】R1 启动后台预热：引擎加载 + tdx_eval 空转 text 调用（编译/AST 缓存
        // 一次性成本全部移出用户链路，首个真实求值直接进入稳态）；预热必须后台异步，绝不阻塞启动主线程
        KlinePythonBridge.shared.warmUp()

        // 阶段 A5-1：交易域信任链（套件 8）——启动即校验脚本哈希 / 版本锁，
        // 供 §9.10 降级矩阵判定交易可用性（过渡期 mode=.swift 时该闸门不生效）。
        SimRulesTrust.shared.refresh()

        // 屏幕几何探针（设备兼容调试设施，常驻保留）：-screen-probe 门控，零生产开销
        ScreenGeometryProbe.installIfNeeded()
    }

    /// 启动期后台预热：趁启动进度条（行情行缓存预取）加载期间，把首次开 K 线图的一次性成本提前付掉：
    /// 1) IndicatorDiskCache.ensurePrepared()：manifest 解码 + SQLite 语义指纹 + pack 校验 + 抽样解码；
    /// 2) SystemIndicatorStore.shared：指标目录/内置模板同步与定义扫描解析（在后台线程完成其懒初始化）。
    /// 必须等主库就绪后调用（数据指纹依赖主库已打开），由 ContentView 在 isLoaded 时触发。
    enum StartupIndicatorPrewarm {
        private static let started: Void = {
            DispatchQueue.global(qos: .utility).async {
                let t0 = CFAbsoluteTimeGetCurrent()
                _ = IndicatorDiskCache.shared.ensurePrepared()
                _ = SystemIndicatorStore.shared
                let ms = (CFAbsoluteTimeGetCurrent() - t0) * 1000
                DebugLogger.shared.log(String(format: "[StartupPrewarm] 指标磁盘缓存与模板定义预热完成（%.0fms）", ms))
            }
        }()

        static func start() { _ = started }
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
        }
    }
}

// MARK: - 屏幕几何探针（设备兼容调试设施，常驻保留）
//
// 带 `-screen-probe` 启动时：把窗口尺寸 + 安全区 inset（含刘海左右）写入沙盒日志
// Documents/debug_log.txt，启动后 2s 记一次，此后每次设备方向变化（0.6s 防抖）再记一次。
// 用途：设备兼容排障时运行时确认实际可用宽度与安全区（非代码推断）；不带参数时零开销。
// 常规启动（含 Release）不注入该参数，不产生任何日志或行为差异。
enum ScreenGeometryProbe {
    static let launchArgument = "-screen-probe"

    static func installIfNeeded() {
        guard ProcessInfo.processInfo.arguments.contains(launchArgument) else { return }
        log()
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { log() }
        NotificationCenter.default.addObserver(forName: UIDevice.orientationDidChangeNotification,
                                               object: nil, queue: .main) { _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { log() }
        }
    }

    static func log() {
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first,
              let window = scene.windows.first else { return }
        let f = window.frame
        let s = window.safeAreaInsets
        let orientName: String
        switch scene.interfaceOrientation {
        case .portrait: orientName = "portrait"
        case .portraitUpsideDown: orientName = "portraitUpsideDown"
        case .landscapeLeft: orientName = "landscapeLeft"
        case .landscapeRight: orientName = "landscapeRight"
        default: orientName = "unknown(\(scene.interfaceOrientation.rawValue))"
        }
        DebugLogger.shared.log("[ScreenProbe] orient=\(orientName) window=\(Int(f.width))x\(Int(f.height)) safeArea top=\(String(format: "%.1f", s.top)) bottom=\(String(format: "%.1f", s.bottom)) left=\(String(format: "%.1f", s.left)) right=\(String(format: "%.1f", s.right)) scale=\(window.screen.scale)")
    }
}
