//
//  main.swift
//  IndicatorCacheBuilder
//
//  macOS 原生 Swift 命令行工具：在 Mac 上并行计算全市场指标缓存（替代模拟器 App 生成器）。
//  输出与 iOS IndicatorDiskCache schema 4 完全兼容（共享指标线模板 manifest.json + 4 个周期 pack）。
//
//  用法：
//    构建分片：
//      IndicatorCacheBuilder --db <tdx.db> --out <dir> --shard i/N \
//          --py-scripts <Kline/PyScripts> --indicators <Kline/Indicators> \
//          [--workers K] [--baseline YYYYMMDD] [--python python3] [--worker-script <tdx_worker.py>]
//    合并分片：
//      IndicatorCacheBuilder --merge --out <dir> <shardDir1> <shardDir2> ...
//

import Foundation

struct CLIError: Error, CustomStringConvertible {
    let message: String
    init(_ message: String) { self.message = message }
    var description: String { message }
}

func usage() -> String {
    """
    用法：
      IndicatorCacheBuilder --db <tdx.db> --out <dir> --shard i/N \\
          --py-scripts <Kline/PyScripts> --indicators <Kline/Indicators> \\
          [--workers K] [--baseline YYYYMMDD] [--python python3] [--worker-script <tdx_worker.py>]
      IndicatorCacheBuilder --merge --out <dir> <shardDir1> [<shardDir2> ...]
    """
}

func resolveWorkerScript(explicit: String) throws -> String {
    if !explicit.isEmpty {
        guard FileManager.default.fileExists(atPath: explicit) else {
            throw CLIError("找不到 worker 脚本：\(explicit)")
        }
        return explicit
    }
    let fm = FileManager.default
    var candidates: [String] = []
    candidates.append(fm.currentDirectoryPath + "/tools/IndicatorCacheBuilder/tdx_worker.py")
    // #filePath = <repo>/tools/IndicatorCacheBuilder/Sources/IndicatorCacheBuilder/main.swift
    let src = URL(fileURLWithPath: #filePath)
    let pkgRoot = src.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    candidates.append(pkgRoot.appendingPathComponent("tdx_worker.py").path)
    if let exe = Bundle.main.executableURL {
        candidates.append(exe.deletingLastPathComponent().appendingPathComponent("tdx_worker.py").path)
    }
    for c in candidates where fm.fileExists(atPath: c) {
        return c
    }
    throw CLIError("找不到 tdx_worker.py（可用 --worker-script 指定）")
}

func parseShard(_ raw: String) throws -> (Int, Int) {
    let parts = raw.split(separator: "/")
    guard parts.count == 2, let i = Int(parts[0]), let n = Int(parts[1]), n > 0, i >= 0, i < n else {
        throw CLIError("--shard 参数非法：\(raw)（应为 i/N，0 <= i < N）")
    }
    return (i, n)
}

func run() throws {
    let args = Array(CommandLine.arguments.dropFirst())
    var db = ""
    var out = ""
    var shardRaw = ""
    var pyScripts = ""
    var indicators = ""
    var workers = 1
    var baseline: Int? = nil
    var python = "python3"
    var workerScript = ""
    var merge = false
    var positional: [String] = []

    var idx = 0
    func nextValue(_ flag: String) throws -> String {
        idx += 1
        guard idx < args.count else { throw CLIError("参数 \(flag) 缺少取值") }
        return args[idx]
    }
    while idx < args.count {
        let a = args[idx]
        switch a {
        case "--db": db = try nextValue(a)
        case "--out": out = try nextValue(a)
        case "--shard": shardRaw = try nextValue(a)
        case "--py-scripts": pyScripts = try nextValue(a)
        case "--indicators": indicators = try nextValue(a)
        case "--workers":
            let v = try nextValue(a)
            guard let n = Int(v), n >= 1 else { throw CLIError("--workers 参数非法：\(v)") }
            workers = n
        case "--baseline":
            let v = try nextValue(a)
            guard let n = Int(v) else { throw CLIError("--baseline 参数非法：\(v)") }
            baseline = n
        case "--python": python = try nextValue(a)
        case "--worker-script": workerScript = try nextValue(a)
        case "--merge": merge = true
        case "-h", "--help":
            print(usage())
            return
        default:
            if a.hasPrefix("--") {
                throw CLIError("未知参数：\(a)\n\(usage())")
            }
            positional.append(a)
        }
        idx += 1
    }

    if merge {
        guard !out.isEmpty else { throw CLIError("--merge 需要 --out <dir>") }
        guard !positional.isEmpty else { throw CLIError("--merge 需要分片目录参数") }
        try runMerge(shardDirs: positional, outDir: out)
        return
    }

    guard !db.isEmpty, !out.isEmpty, !shardRaw.isEmpty,
          !pyScripts.isEmpty, !indicators.isEmpty else {
        throw CLIError("缺少必填参数（--db/--out/--shard/--py-scripts/--indicators）\n\(usage())")
    }
    guard positional.isEmpty else {
        throw CLIError("构建模式不接受位置参数：\(positional.joined(separator: " "))")
    }
    let fm = FileManager.default
    guard fm.fileExists(atPath: db) else { throw CLIError("数据库不存在：\(db)") }
    guard fm.fileExists(atPath: pyScripts + "/tdx_eval.py") else {
        throw CLIError("--py-scripts 目录缺少 tdx_eval.py：\(pyScripts)")
    }
    guard fm.fileExists(atPath: indicators) else {
        throw CLIError("--indicators 目录不存在：\(indicators)")
    }
    let (shardIndex, shardCount) = try parseShard(shardRaw)
    let resolvedWorker = try resolveWorkerScript(explicit: workerScript)
    let options = BuildOptions(
        dbPath: db, outDir: out, shardIndex: shardIndex, shardCount: shardCount,
        pyScripts: pyScripts, indicatorsDir: indicators, workerScript: resolvedWorker,
        python: python, workers: workers, baseline: baseline
    )
    try runBuild(options)
}

signal(SIGPIPE, SIG_IGN)

do {
    try run()
} catch {
    FileHandle.standardError.write("错误：\(error)\n".data(using: .utf8)!)
    exit(1)
}
