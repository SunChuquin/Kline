#!/usr/bin/env python3
"""CNB 指标缓存固定生产流程（macOS 原生 CLI 并行版）：

  1) swift build -c release --package-path tools/IndicatorCacheBuilder（编译 CLI）
  2) 拉 CNB tdx-data/manifest.json，下载最新主库到本地并校验（直连，不走代理）
  3) 启动 N 个 CLI shard 进程并行计算（meta.id % N == i，每 shard 输出独立缓存目录）
  4) 合并 N 份分片 IndicatorCache（CLI --merge：按周期拼接 pack、重算 offset/length、生成总 manifest）
  5) 校验合并缓存 main= 指纹与主库一致、条目齐全、全部 prefetchDone、coverage 到数据末尾
  6) （仅 --push 时）gzip 4 个 pack 并行、80MiB 分片、生成 index.json，推 CNB indicator-cache

用法：
  python3 scripts/cnb_indicator_cache_pipeline.py [--shards 8] [--workers 1] [--skip-build] [--work-dir DIR]
  python3 scripts/cnb_indicator_cache_pipeline.py --push        # 实际发布到 CNB（默认仅验证不推送）

令牌：环境变量 CNB_TOKEN，或 /Volumes/home/repositories/kline-data.txt 的 Token: 行（仅 --push 需要）。
"""

import argparse
import base64
import concurrent.futures
import datetime
import hashlib
import json
import os
import re
import shutil
import sqlite3
import subprocess
import sys
import tempfile
import time
import urllib.request
import zlib
from zoneinfo import ZoneInfo

CNB_RAW = "https://cnb.cool/sunchuquin/kline-data/-/git/raw"
CNB_GIT = "https://cnb.cool/sunchuquin/kline-data.git"
TDX_BRANCH = "tdx-data"
CACHE_BRANCH = "indicator-cache"
SHARD = 80 * 1024 * 1024
TOKEN_FILE = "/Volumes/home/repositories/kline-data.txt"
TZ = ZoneInfo("Asia/Shanghai")
TDX_LOCAL = "/tmp/kline-cache-tdx.db"
MARKET_TYPES = ("沪深主板", "沪深京指数", "扩展行情指数")
PERIODS = 4

REPO_ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
PACKAGE_DIR = os.path.join(REPO_ROOT, "tools/IndicatorCacheBuilder")
WORKER_SCRIPT = os.path.join(PACKAGE_DIR, "tdx_worker.py")
PY_SCRIPTS = os.path.join(REPO_ROOT, "Kline/PyScripts")
INDICATORS = os.path.join(REPO_ROOT, "Kline/Indicators")

OPENER = urllib.request.build_opener(urllib.request.ProxyHandler({}))


def log(msg):
    print(f"[pipeline] {msg}", flush=True)


def die(msg, code=1):
    print(f"[pipeline] 失败：{msg}", file=sys.stderr, flush=True)
    sys.exit(code)


def read_token():
    tok = os.environ.get("CNB_TOKEN", "").strip()
    if tok:
        return tok
    if os.path.exists(TOKEN_FILE):
        with open(TOKEN_FILE, encoding="utf-8") as f:
            for line in f:
                if line.startswith("Token:"):
                    return line.split(":", 1)[1].strip()
    die("未找到 CNB_TOKEN（环境变量或 kline-data.txt）")


def http_json(url, timeout=30):
    req = urllib.request.Request(url + ("&" if "?" in url else "?") + f"t={int(time.time())}",
                                 headers={"User-Agent": "kline-cache-pipeline"})
    with OPENER.open(req, timeout=timeout) as r:
        return json.loads(r.read().decode("utf-8"))


def http_stream(url, timeout=120):
    req = urllib.request.Request(url + ("&" if "?" in url else "?") + f"t={int(time.time())}",
                                 headers={"User-Agent": "kline-cache-pipeline"})
    return OPENER.open(req, timeout=timeout)


def run(cmd, check=True, timeout=None, env=None, capture=True):
    p = subprocess.run(cmd, check=False, timeout=timeout, env=env,
                       stdout=subprocess.PIPE if capture else None,
                       stderr=subprocess.PIPE if capture else None, text=True)
    if check and p.returncode != 0:
        raise RuntimeError(f"命令失败 rc={p.returncode}: {' '.join(cmd[:4])}\n{p.stderr[-800:] if p.stderr else ''}")
    return p


def sha256_file(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def semantic_fingerprint(db_path):
    con = sqlite3.connect(f"file:{db_path}?mode=ro", uri=True)
    try:
        meta = con.execute("SELECT COUNT(*), COALESCE(MAX(last_date),0), "
                           "COALESCE(SUM(COALESCE(last_size,0)),0), COALESCE(SUM(COALESCE(first_date,0)),0) FROM meta").fetchone()
        bs = con.execute("SELECT COUNT(*), COALESCE(MAX(updated_at),0), COALESCE(MAX(last_date),0) FROM build_state").fetchone()
        return f"meta={meta[0]}:{meta[1]}:{meta[2]}:{meta[3]}|bs={bs[0]}:{bs[1]}:{bs[2]}"
    finally:
        con.close()


def market_meta_count(db_path):
    con = sqlite3.connect(f"file:{db_path}?mode=ro", uri=True)
    try:
        marks = ",".join("?" for _ in MARKET_TYPES)
        return con.execute(f"SELECT COUNT(*) FROM meta WHERE type IN ({marks})", MARKET_TYPES).fetchone()[0]
    finally:
        con.close()


def fetch_tdx_local(tdx_manifest):
    """下载 CNB 最新主库到本地临时文件并校验（各 CLI shard 共用同一份）。"""
    want_sha = tdx_manifest["db"]["original_sha256"].lower()
    want_size = tdx_manifest["db"]["original_bytes"]
    if os.path.exists(TDX_LOCAL) and os.path.getsize(TDX_LOCAL) == want_size \
            and sha256_file(TDX_LOCAL) == want_sha:
        log("本地主库缓存与 CNB 最新主库一致，复用")
        return TDX_LOCAL
    log(f"下载 CNB 最新主库（{len(tdx_manifest['db']['chunks'])} 片，解压后 {want_size} B）…")
    staged = TDX_LOCAL + ".staged"
    if os.path.exists(staged):
        os.remove(staged)
    decomp = zlib.decompressobj(16 + zlib.MAX_WBITS)
    total = 0
    base = f"{CNB_RAW}/{TDX_BRANCH}/tdx/"
    with open(staged, "wb") as out:
        for i, chunk in enumerate(tdx_manifest["db"]["chunks"]):
            log(f"  主库分片 {i+1}/{len(tdx_manifest['db']['chunks'])}：{chunk['file']}")
            with http_stream(base + chunk["file"]) as r:
                while True:
                    buf = r.read(1 << 20)
                    if not buf:
                        break
                    data = decomp.decompress(buf)
                    if data:
                        out.write(data)
                        total += len(data)
            if i == len(tdx_manifest["db"]["chunks"]) - 1:
                tail = decomp.flush()
                if tail:
                    out.write(tail)
                    total += len(tail)
    if total != want_size:
        die(f"主库解压大小不符：期望 {want_size}，实际 {total}")
    if sha256_file(staged) != want_sha:
        die("主库 original_sha256 不符")
    os.replace(staged, TDX_LOCAL)
    log("本地主库下载并校验完成")
    return TDX_LOCAL


# MARK: - CLI 构建 / 并行分片 / 合并

def build_cli():
    log("编译 release CLI（swift build -c release --package-path tools/IndicatorCacheBuilder）…")
    t0 = time.time()
    run(["swift", "build", "-c", "release", "--package-path", PACKAGE_DIR], timeout=900)
    binary = os.path.join(PACKAGE_DIR, ".build/release/IndicatorCacheBuilder")
    if not os.path.isfile(binary):
        p = run(["swift", "build", "-c", "release", "--show-bin-path", "--package-path", PACKAGE_DIR], timeout=120)
        binary = os.path.join(p.stdout.strip(), "IndicatorCacheBuilder")
    if not os.path.isfile(binary):
        die(f"未找到 CLI 构建产物：{binary}")
    log(f"CLI 编译完成：{binary}（{time.time()-t0:.1f}s）")
    return binary


def tail_lines(path, n=6):
    try:
        with open(path, "r", encoding="utf-8", errors="replace") as f:
            lines = [ln.rstrip() for ln in f if ln.strip()]
        return lines[-n:]
    except OSError:
        return []


def run_shards(binary, n, workers, tdx_local, tdx_manifest, work_dir, timeout):
    """并行启动 N 个 CLI shard 进程；返回各 shard 输出目录列表。"""
    shard_dirs = []
    procs = []
    for i in range(n):
        sdir = os.path.join(work_dir, f"shard-{i}-of-{n}")
        if os.path.isdir(sdir):
            shutil.rmtree(sdir)
        os.makedirs(sdir, exist_ok=True)
        log_path = os.path.join(work_dir, f"shard-{i}.log")
        logf = open(log_path, "w", encoding="utf-8")
        cmd = [binary, "--db", tdx_local, "--out", sdir, "--shard", f"{i}/{n}",
               "--py-scripts", PY_SCRIPTS, "--indicators", INDICATORS,
               "--workers", str(workers), "--baseline", str(tdx_manifest["trade_date"]),
               "--worker-script", WORKER_SCRIPT]
        p = subprocess.Popen(cmd, stdout=logf, stderr=subprocess.STDOUT, text=True)
        procs.append({"index": i, "proc": p, "logf": logf, "log": log_path, "dir": sdir})
        shard_dirs.append(sdir)
    log(f"已启动 {n} 个并行分片（每 shard workers={workers}）…")
    start = time.time()
    last_print = 0.0
    remaining = set(range(n))
    try:
        while remaining:
            if time.time() - start > timeout:
                for item in procs:
                    if item["proc"].poll() is None:
                        item["proc"].kill()
                die(f"等待分片生成超时（{timeout}s）")
            time.sleep(1)
            for item in procs:
                i = item["index"]
                if i not in remaining:
                    continue
                rc = item["proc"].poll()
                if rc is None:
                    continue
                item["logf"].close()
                remaining.discard(i)
                if rc != 0:
                    tail = "\n".join(tail_lines(item["log"], 12))
                    die(f"分片 {i} 生成失败（rc={rc}）：\n{tail}")
                if not os.path.isfile(os.path.join(item["dir"], "manifest.json")):
                    die(f"分片 {i} 缺少 manifest.json：{item['dir']}")
            if remaining and time.time() - last_print >= 10:
                last_print = time.time()
                parts = []
                for item in procs:
                    i = item["index"]
                    if i not in remaining:
                        parts.append(f"{i}:完成")
                        continue
                    lines = tail_lines(item["log"], 1)
                    parts.append(f"{i}:{lines[-1][:70] if lines else '启动中'}")
                log("  " + " | ".join(parts))
    finally:
        for item in procs:
            if item["proc"].poll() is None:
                item["proc"].kill()
            if not item["logf"].closed:
                item["logf"].close()
    elapsed = time.time() - start
    log(f"并行生成总耗时 {elapsed:.1f}s")
    return shard_dirs, elapsed


def merge_shards(shard_dirs, out_dir, binary):
    os.makedirs(out_dir, exist_ok=True)
    log(f"合并 {len(shard_dirs)} 份分片缓存 → {out_dir}…")
    cmd = [binary, "--merge", "--out", out_dir] + shard_dirs
    p = run(cmd, timeout=1800)
    for line in (p.stderr or "").splitlines():
        if line.strip():
            log("  " + line.strip())
    mp = os.path.join(out_dir, "manifest.json")
    if not os.path.isfile(mp):
        die(f"合并后缺少 manifest：{mp}")
    with open(mp, encoding="utf-8") as f:
        m = json.load(f)
    return out_dir, mp, m, len(m.get("entries", []))


def validate_merged(cache_dir, m, expect_main_fp, expect_entry_count=None):
    ds = m.get("datasetFingerprint", "")
    mm = re.search(r"\|main=(.*?)(?:\|live=|$)", ds)
    remote_main = mm.group(1) if mm else ""
    if remote_main != expect_main_fp:
        die(f"缓存 main 指纹与主库不一致：\n  缓存 main={remote_main}\n  主库 main={expect_main_fp}")
    entries = m.get("entries", [])
    if expect_entry_count is not None and len(entries) != expect_entry_count:
        die(f"条目数不符：期望 {expect_entry_count}，实际 {len(entries)}")
    # schema 4 起 entries 使用短键（m/p/o/l/cs/ce/bg/pd），兼容读取旧键
    def ef(e, short, long):
        return e.get(short, e.get(long))
    if int(m.get("schemaVersion", 0)) == 4 and not isinstance(m.get("template"), dict):
        die("schema 4 manifest 缺少共享 template")
    keys = set()
    for e in entries:
        k = (int(ef(e, "m", "metaId")), ef(e, "p", "period"))
        if k in keys:
            die(f"合并后存在重复条目：{k}")
        keys.add(k)
    done = sum(1 for e in entries if ef(e, "pd", "prefetchDone"))
    if done != len(entries):
        die(f"存在未完成条目：prefetchDone={done} / {len(entries)}")
    for e in entries:
        cs_v = ef(e, "cs", "coverageStart")
        cs = int(cs_v) if cs_v is not None else -1
        if cs != 0:
            die(f"coverageStart 非 0：meta={ef(e, 'm', 'metaId')} period={ef(e, 'p', 'period')} cs={cs_v}")
        ce_v = ef(e, "ce", "coverageEnd")
        bg_v = ef(e, "bg", "bgCoverageEnd")
        ce = int(ce_v) if ce_v is not None else -1
        bge = int(bg_v) if bg_v is not None else -1
        if ce < 0 or ce != bge:
            die(f"coverage/bgCoverageEnd 异常：meta={ef(e, 'm', 'metaId')} period={ef(e, 'p', 'period')} ce={ce} bge={bge}")
    log(f"缓存校验通过：entries={len(entries)} prefetchDone={done} dataset={ds}")
    packs = m.get("packFiles", {})
    max_end = {}
    for e in entries:
        name = packs.get(ef(e, "p", "period"))
        if name:
            max_end[name] = max(max_end.get(name, 0), int(ef(e, "o", "offset")) + int(ef(e, "l", "length")))
    for name, need in max_end.items():
        p = os.path.join(cache_dir, name)
        if not os.path.exists(p):
            die(f"缺少 pack 文件 {name}")
        size = os.path.getsize(p)
        if size < need:
            die(f"pack 不完整：{name} size={size} < {need}")
    # 步进快照索引（周步 + 月/季日期快照）
    step_packs = m.get("stepPackFiles") or {}
    step_entries = m.get("stepEntries") or []
    if not step_packs or not step_entries:
        die("schema 4 manifest 缺少步进快照 stepPackFiles/stepEntries")
    step_keys = set()
    step_max_end = {}
    for e in step_entries:
        k = (int(ef(e, "m", "metaId")), ef(e, "p", "period"))
        if k in step_keys:
            die(f"合并后存在重复步进条目：{k}")
        step_keys.add(k)
        name = step_packs.get(k[1])
        if not name:
            die(f"步进快照缺少 pack 映射：{k}")
        step_max_end[name] = max(step_max_end.get(name, 0),
                                 int(ef(e, "o", "offset")) + int(ef(e, "l", "length")))
    for name, need in step_max_end.items():
        p = os.path.join(cache_dir, name)
        if not os.path.exists(p):
            die(f"缺少步进 pack 文件 {name}")
        size = os.path.getsize(p)
        if size < need:
            die(f"步进 pack 不完整：{name} size={size} < {need}")
    log(f"步进快照校验通过：blocks={len(step_entries)} packs={sorted(step_packs.values())}")
    return len(entries), done


def push_cache_to_cnb(cache_dir, manifest_path, m, tdx_manifest, main_fp, token):
    work = tempfile.mkdtemp(prefix="kline-indicator-cache-upload-")
    try:
        shutil.copy2(manifest_path, os.path.join(work, "manifest.json"))
        gz_dir = os.path.join(work, "gz")
        os.makedirs(gz_dir)
        # 完整曲线 pack 与步进 pack 都以「周期」为字典键，不能直接 update 否则会覆盖完整曲线 pack
        pack_names = []
        seen_packs = set()
        for mapping in (m.get("packFiles", {}), m.get("stepPackFiles") or {}):
            for name in mapping.values():
                if name not in seen_packs:
                    seen_packs.add(name)
                    pack_names.append(name)
        pack_paths = {name: os.path.join(cache_dir, name) for name in pack_names}
        log(f"gzip 压缩 pack（-n -6，{len(pack_paths)} 个文件 / 4 路并行）…")
        with concurrent.futures.ThreadPoolExecutor(max_workers=4) as ex:
            futs = [ex.submit(run, ["sh", "-c", f"gzip -n -6 -c '{p}' > '{os.path.join(gz_dir, name + '.gz')}'"], False, None)
                    for name, p in pack_paths.items()]
            for fut in futs:
                fut.result()

        files = []
        packs_meta = {}
        total_shards = 0
        manifest_size = os.path.getsize(os.path.join(work, "manifest.json"))
        files.append({"name": "manifest.json", "role": "indicator-disk-cache-manifest",
                      "size": manifest_size, "sha256": sha256_file(os.path.join(work, "manifest.json"))})
        for name in sorted(pack_paths.keys()):
            gz = os.path.join(gz_dir, name + ".gz")
            gz_size = os.path.getsize(gz)
            shards = []
            with open(gz, "rb") as src:
                idx = 0
                while True:
                    buf = src.read(SHARD)
                    if not buf:
                        break
                    part_name = f"{name}.gz.{idx:03d}"
                    part_path = os.path.join(work, part_name)
                    with open(part_path, "wb") as dst:
                        dst.write(buf)
                    sh = sha256_file(part_path)
                    shards.append({"name": part_name, "size": len(buf), "sha256": sh})
                    files.append({"name": part_name, "role": "gzip-shard", "size": len(buf), "sha256": sh})
                    total_shards += len(buf)
                    idx += 1
            packs_meta[name] = {
                "originalPack": name,
                "compression": "gzip",
                "gzSize": gz_size,
                "shards": shards,
                "mergeHint": f"cat {name}.gz.0* | gunzip > {name}",
            }
            log(f"  {name}: {gz_size} B → {len(shards)} 片")

        orig_pack_bytes = sum(os.path.getsize(p) for p in pack_paths.values())
        orig_total = orig_pack_bytes + manifest_size
        createdAt = float(m.get("createdAt", time.time()))
        index = {
            "schema": 1,
            "description": "Kline IndicatorDiskCache v4 全市场全周期缓存（共享指标线模板 + 周步/月季日期快照，按周期 4 个 pack + 3 个 step pack + manifest）",
            "generatedFrom": f"IndicatorCacheBuilder CLI ({len(m.get('entries', []))} entries, dataset={m.get('datasetFingerprint')})",
            "datasetFingerprint": m.get("datasetFingerprint"),
            "entryCount": len(m.get("entries", [])),
            "originalPackBytes": orig_pack_bytes,
            "originalManifestBytes": manifest_size,
            "originalTotalBytes": orig_total,
            "compressedShardBytes": total_shards,
            "totalStoredBytes": total_shards + manifest_size,
            "compression": "gzip",
            "shardLimitBytes": SHARD,
            "packs": packs_meta,
            "files": files,
            "generatedAt": datetime.datetime.fromtimestamp(createdAt, TZ).isoformat(timespec="seconds"),
            "generatedAtUnix": createdAt,
            "sourceMainTradeDate": int(tdx_manifest["trade_date"]),
            "sourceMainGeneratedAt": tdx_manifest.get("generated_at_iso"),
            "sourceMainOriginalSHA256": tdx_manifest["db"]["original_sha256"],
            "sourceMainSemanticFingerprint": main_fp,
            "pushedAt": datetime.datetime.now(TZ).isoformat(timespec="seconds"),
        }
        with open(os.path.join(work, "index.json"), "w", encoding="utf-8") as f:
            json.dump(index, f, ensure_ascii=False, indent=2)
            f.write("\n")

        run(["git", "-C", work, "init", "-q", "-b", CACHE_BRANCH])
        run(["git", "-C", work, "config", "user.name", "sunck"])
        run(["git", "-C", work, "config", "user.email", "1715216365@qq.com"])
        auth = base64.b64encode(f"cnb:{token}".encode()).decode()
        env = {k: v for k, v in os.environ.items()
               if k.lower() not in ("http_proxy", "https_proxy", "all_proxy", "no_proxy")}
        env["GIT_TERMINAL_PROMPT"] = "0"
        git = ["git", "-C", work, "-c", "credential.helper=", "-c", "http.proxy=", "-c", "https.proxy=",
               "-c", f"http.extraHeader=Authorization: Basic {auth}", "-c", "http.postBuffer=104857600"]

        shards = sorted(f for f in os.listdir(work) if ".bin.gz." in f)
        batches = [["index.json", "manifest.json"]]
        cur, cur_size = [], 0
        for f in shards:
            sz = os.path.getsize(os.path.join(work, f))
            if cur and cur_size + sz > 85 * 1024 * 1024:
                batches.append(cur)
                cur, cur_size = [], 0
            cur.append(f)
            cur_size += sz
        if cur:
            batches.append(cur)

        log(f"推送 {CACHE_BRANCH}：{len(batches)} 批 / {len(shards)} 分片 / {index['totalStoredBytes']/1048576:.1f} MiB…")
        for i, batch in enumerate(batches, 1):
            run(["git", "-C", work, "add"] + batch)
            run(["git", "-C", work, "commit", "-q", "-m", f"indicator-cache batch {i}/{len(batches)}"])
            push_cmd = git + (["push", "--force", CNB_GIT, f"{CACHE_BRANCH}:{CACHE_BRANCH}"] if i == 1
                              else ["push", CNB_GIT, f"{CACHE_BRANCH}:{CACHE_BRANCH}"])
            t0 = time.time()
            ok = False
            for attempt in range(1, 4):
                try:
                    run(push_cmd, timeout=300, env=env)
                    ok = True
                    break
                except Exception as e:
                    log(f"  batch {i} 第 {attempt} 次失败：{str(e)[-200:]}")
                    time.sleep(5)
            if not ok:
                die(f"batch {i} 推送失败")
            size_mb = sum(os.path.getsize(os.path.join(work, f)) for f in batch) / 1048576
            log(f"  batch {i}/{len(batches)} 完成：{size_mb:.1f} MiB / {time.time()-t0:.1f}s")

        remote = http_json(f"{CNB_RAW}/{CACHE_BRANCH}/index.json")
        if remote.get("sourceMainSemanticFingerprint") != main_fp:
            die("远端 index.json 的 sourceMainSemanticFingerprint 与本地主库不一致")
        log(f"已发布到 CNB：{CNB_RAW}/{CACHE_BRANCH}/index.json")
        return index
    finally:
        shutil.rmtree(work, ignore_errors=True)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--shards", type=int, default=8)
    ap.add_argument("--workers", type=int, default=1)
    ap.add_argument("--skip-build", action="store_true")
    ap.add_argument("--push", action="store_true", help="生成后推送到 CNB indicator-cache（默认仅验证不推送）")
    ap.add_argument("--only-if-changed", action="store_true",
                    help="CNB 缓存已对应最新主库（trade_date + original_sha256 一致）时直接跳过")
    ap.add_argument("--no-push", action="store_true", help="仅验证不推送（默认行为，保留兼容）")
    ap.add_argument("--skip-upload", action="store_true", help="--no-push 的别名")
    ap.add_argument("--timeout", type=int, default=1800)
    ap.add_argument("--work-dir", default="", help="工作目录（默认临时目录；指定时复用并保留）")
    args = ap.parse_args()

    os.chdir(REPO_ROOT)
    n = max(1, args.shards)
    workers = max(1, args.workers)
    push = args.push and not args.no_push and not args.skip_upload
    t_start = time.time()

    binary = os.path.join(PACKAGE_DIR, ".build/release/IndicatorCacheBuilder")
    if args.skip_build:
        if not os.path.isfile(binary):
            die(f"--skip-build 但未找到 CLI：{binary}")
        log(f"跳过编译（--skip-build），使用 {binary}")
    else:
        binary = build_cli()

    tdx_manifest = http_json(f"{CNB_RAW}/{TDX_BRANCH}/tdx/manifest.json")
    log(f"CNB 最新主库：trade_date={tdx_manifest['trade_date']} generated_at={tdx_manifest.get('generated_at_iso')} "
        f"sha256={tdx_manifest['db']['original_sha256'][:12]}…")
    if args.only_if_changed:
        try:
            remote_index = http_json(f"{CNB_RAW}/{CACHE_BRANCH}/index.json")
            same_trade = int(remote_index.get("sourceMainTradeDate") or 0) == int(tdx_manifest["trade_date"])
            same_sha = remote_index.get("sourceMainOriginalSHA256") == tdx_manifest["db"]["original_sha256"]
            if same_trade and same_sha:
                log(f"CNB 缓存已对应最新主库（trade_date={tdx_manifest['trade_date']}），跳过本次生成")
                return
        except Exception as exc:
            log(f"检查远端缓存失败（继续生成）：{exc}")
    tdx_local = fetch_tdx_local(tdx_manifest)
    main_fp = semantic_fingerprint(tdx_local)
    meta_count = market_meta_count(tdx_local)
    expect_entries = meta_count * PERIODS
    log(f"本地主库语义指纹：{main_fp}（全市场 {meta_count} 只 × {PERIODS} 周期 = {expect_entries} 条）")

    work_dir = args.work_dir or tempfile.mkdtemp(prefix="kline-indicator-cache-")
    os.makedirs(work_dir, exist_ok=True)
    log(f"工作目录：{work_dir}")

    shard_dirs, gen_elapsed = run_shards(binary, n, workers, tdx_local, tdx_manifest, work_dir, args.timeout)
    merged_dir = os.path.join(work_dir, "merged")
    merged_dir, merged_manifest_path, merged_manifest, entry_count = merge_shards(shard_dirs, merged_dir, binary)
    validate_merged(merged_dir, merged_manifest, main_fp, expect_entries)
    if entry_count == 0:
        die("合并后条目为空")

    if not push:
        log(f"未指定 --push，仅验证不推送 CNB（总耗时 {time.time()-t_start:.1f}s，生成 {gen_elapsed:.1f}s）")
        log(f"合并缓存目录：{merged_dir}")
        return
    token = read_token()
    index = push_cache_to_cnb(merged_dir, merged_manifest_path, merged_manifest, tdx_manifest, main_fp, token)
    log(f"完成：条目 {index['entryCount']}，原始 {index['originalTotalBytes']/1048576:.1f} MiB，"
        f"上传 {index['totalStoredBytes']/1048576:.1f} MiB，总耗时 {time.time()-t_start:.1f}s")
    if not args.work_dir:
        shutil.rmtree(work_dir, ignore_errors=True)


if __name__ == "__main__":
    main()
