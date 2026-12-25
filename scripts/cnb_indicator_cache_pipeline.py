#!/usr/bin/env python3
"""CNB 指标缓存固定生产流程（模拟器版）：

  1) 构建/安装最新 Debug 模拟器 App（含 IndicatorCacheGenerator 启动参数入口）
  2) 拉 CNB tdx-data/manifest.json，确认模拟器 Documents/tdx.db 已是最新主库（sha256 对比）；
     不是则下载分片流式解压、校验、原子替换，并清理旧 IndicatorCache / tdx_live.db
  3) 重置模拟器 App 的指标配置为默认（MA+CMK / CDJ/COL/MACD），写主库记录
  4) 启动 App 带 -kline-generate-indicator-cache，等待 Documents/indicator_cache_generation.json 完成
  5) 校验生成的 IndicatorCache/manifest.json 的 main= 指纹与模拟器主库一致、条目齐全
  6) gzip 分片（80MiB）、生成 index.json（真实 sourceMain 日期/SHA/语义指纹），推 CNB indicator-cache 分支

用法：
  python3 scripts/cnb_indicator_cache_pipeline.py [--udid <sim-udid>] [--skip-build] [--skip-upload]

令牌：环境变量 CNB_TOKEN，或 /Volumes/home/repositories/kline-data.txt 的 Token: 行。
"""

import argparse
import base64
import concurrent.futures
import datetime
import gzip
import hashlib
import json
import os
import plistlib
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

CNB_REPO = "sunchuquin/kline-data"
CNB_RAW = "https://cnb.cool/sunchuquin/kline-data/-/git/raw"
CNB_GIT = "https://cnb.cool/sunchuquin/kline-data.git"
TDX_BRANCH = "tdx-data"
CACHE_BRANCH = "indicator-cache"
BUNDLE_ID = "com.sunck.Kline"
DERIVED = "/tmp/kline-cnb-check"
APP_PATH = os.path.join(DERIVED, "Build/Products/Debug-iphonesimulator/Kline.app")
SHARD = 80 * 1024 * 1024
TOKEN_FILE = "/Volumes/home/repositories/kline-data.txt"
TZ = ZoneInfo("Asia/Shanghai")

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


def booted_udid():
    out = run(["xcrun", "simctl", "list", "devices", "booted", "-j"]).stdout
    d = json.loads(out)
    for devs in d.get("devices", {}).values():
        for x in devs:
            if x.get("state") == "Booted":
                return x["udid"]
    die("没有已启动的模拟器，请先 boot 一台模拟器")


def app_container(udid):
    return run(["xcrun", "simctl", "get_app_container", udid, BUNDLE_ID, "data"]).stdout.strip()


def build_and_install(udid):
    log("构建 Debug 模拟器 App…")
    run(["xcodebuild", "-project", "Kline.xcodeproj", "-scheme", "Kline", "-configuration", "Debug",
         "-sdk", "iphonesimulator", "-derivedDataPath", DERIVED, "CODE_SIGNING_ALLOWED=NO", "build"])
    if not os.path.isdir(APP_PATH):
        die(f"未找到构建产物 {APP_PATH}")
    run(["xcrun", "simctl", "terminate", udid, BUNDLE_ID], check=False)
    log("安装到模拟器…")
    run(["xcrun", "simctl", "install", udid, APP_PATH])


def semantic_fingerprint(db_path):
    con = sqlite3.connect(f"file:{db_path}?mode=ro", uri=True)
    try:
        meta = con.execute("SELECT COUNT(*), COALESCE(MAX(last_date),0), "
                           "COALESCE(SUM(COALESCE(last_size,0)),0), COALESCE(SUM(COALESCE(first_date,0)),0) FROM meta").fetchone()
        bs = con.execute("SELECT COUNT(*), COALESCE(MAX(updated_at),0), COALESCE(MAX(last_date),0) FROM build_state").fetchone()
        return f"meta={meta[0]}:{meta[1]}:{meta[2]}:{meta[3]}|bs={bs[0]}:{bs[1]}:{bs[2]}"
    finally:
        con.close()


def update_main_db(udid, container, tdx_manifest):
    """确保模拟器 Documents/tdx.db 与 CNB 最新主库一致（sha256 对比）。返回 (semantic_fp, replaced)。"""
    docs = os.path.join(container, "Documents")
    os.makedirs(docs, exist_ok=True)
    db_path = os.path.join(docs, "tdx.db")
    want_sha = tdx_manifest["db"]["original_sha256"].lower()
    want_size = tdx_manifest["db"]["original_bytes"]

    if os.path.exists(db_path) and os.path.getsize(db_path) == want_size:
        actual = sha256_file(db_path)
        if actual == want_sha:
            log("模拟器主库已与 CNB 最新主库一致（sha256 相同），跳过下载")
            return semantic_fingerprint(db_path), False

    log(f"模拟器主库不是 CNB 最新（期望 {want_size} B sha256 {want_sha[:12]}…），开始下载 {len(tdx_manifest['db']['chunks'])} 片…")
    staged = db_path + ".staged"
    if os.path.exists(staged):
        os.remove(staged)
    h = hashlib.sha256()
    total = 0
    decomp = zlib.decompressobj(16 + zlib.MAX_WBITS)
    base = f"{CNB_RAW}/{TDX_BRANCH}/tdx/"
    with open(staged, "wb") as out:
        for i, chunk in enumerate(tdx_manifest["db"]["chunks"]):
            log(f"  下载主库分片 {i+1}/{len(tdx_manifest['db']['chunks'])}：{chunk['file']}（{chunk['bytes']} B）")
            with http_stream(base + chunk["file"]) as r:
                while True:
                    buf = r.read(1 << 20)
                    if not buf:
                        break
                    h.update(buf)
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
    actual_sha = sha256_file(staged)
    if actual_sha != want_sha:
        die(f"主库 original_sha256 不符：期望 {want_sha[:12]}…，实际 {actual_sha[:12]}…")
    if os.path.exists(db_path):
        os.replace(db_path, db_path + ".bak")
    os.replace(staged, db_path)
    log("模拟器主库已更新到 CNB 最新主库")

    # 清理旧增量库/旧缓存/旧状态
    for name in ("tdx_live.db", "indicator_cache_generation.json", "indicator_cache_generation.log"):
        p = os.path.join(docs, name)
        if os.path.exists(p):
            os.remove(p)
    cache_dir = os.path.join(docs, "IndicatorCache")
    if os.path.isdir(cache_dir):
        shutil.rmtree(cache_dir)
    return semantic_fingerprint(db_path), True


def patch_plist(container, tdx_manifest):
    """写主库记录、baseline，并清除指标配置键（生成器还会再重置一次）。"""
    plist_path = os.path.join(container, "Library/Preferences", f"{BUNDLE_ID}.plist")
    os.makedirs(os.path.dirname(plist_path), exist_ok=True)
    data = {}
    if os.path.exists(plist_path):
        try:
            with open(plist_path, "rb") as f:
                data = plistlib.load(f)
        except Exception:
            data = {}
    for k in ("kline.config.mainIndicatorsByPeriod", "kline.config.activeCustomByPeriod",
              "kline.config.subSelectionsByPeriod", "kline.config.showBareK"):
        data.pop(k, None)
    data["kline.cnbweekly.appliedTradeDate"] = int(tdx_manifest["trade_date"])
    if tdx_manifest.get("generated_at") is not None:
        data["kline.cnbweekly.appliedGeneratedAt"] = int(tdx_manifest["generated_at"])
    iso = tdx_manifest.get("generated_at_iso", "")
    if len(iso) >= 10:
        try:
            data["kline.maindb.baselineDate"] = int(iso[:10].replace("-", ""))
        except ValueError:
            pass
    with open(plist_path, "wb") as f:
        plistlib.dump(data, f, fmt=plistlib.FMT_BINARY)


def wait_generation(udid, container, timeout):
    status_path = os.path.join(container, "Documents", "indicator_cache_generation.json")
    log("启动模拟器 App 生成指标缓存（-kline-generate-indicator-cache）…")
    run(["xcrun", "simctl", "terminate", udid, BUNDLE_ID], check=False)
    run(["xcrun", "simctl", "launch", udid, BUNDLE_ID, "-kline-generate-indicator-cache"])
    start = time.time()
    last_print = 0
    while time.time() - start < timeout:
        time.sleep(2)
        if not os.path.exists(status_path):
            continue
        try:
            with open(status_path, encoding="utf-8") as f:
                st = json.load(f)
        except Exception:
            continue
        now = time.time()
        if st.get("status") == "running" and now - last_print >= 10:
            last_print = now
            log(f"  生成进度 {st.get('completed')}/{st.get('total')} "
                f"({st.get('tasksPerSecond', 0):.2f} 任务/s) 失败 {st.get('failures', 0)}")
        if st.get("status") == "done" and st.get("success"):
            log(f"生成完成：{st.get('entryCount')} 条，用时 {st.get('elapsedSeconds', 0):.1f}s，失败 {st.get('failures', 0)}")
            run(["xcrun", "simctl", "terminate", udid, BUNDLE_ID], check=False)
            return st
        if st.get("status") == "failed":
            die(f"生成器失败：{st.get('error')}")
    die(f"等待生成超时（{timeout}s）")


def validate_cache(container, expect_main_fp, tdx_manifest):
    cache_dir = os.path.join(container, "Documents", "IndicatorCache")
    manifest_path = os.path.join(cache_dir, "manifest.json")
    if not os.path.exists(manifest_path):
        die(f"未找到 {manifest_path}")
    with open(manifest_path, encoding="utf-8") as f:
        m = json.load(f)
    ds = m.get("datasetFingerprint", "")
    # datasetFingerprint 形如 schema=3|build=N|baseline=...|main=meta=...|bs=...|live=missing，
    # main= 的值本身含 |bs=...，不能简单按 | 拆；用正则取 main= 到 |live= 之间
    mm = re.search(r"\|main=(.*?)\|live=", ds)
    remote_main = mm.group(1) if mm else ""
    if remote_main != expect_main_fp:
        die(f"生成的缓存 main 指纹与模拟器主库不一致：\n  缓存 main={remote_main}\n  主库 main={expect_main_fp}")
    entries = m.get("entries", [])
    done = sum(1 for e in entries if e.get("prefetchDone"))
    log(f"缓存校验通过：entries={len(entries)} prefetchDone={done} dataset={ds}")
    packs = m.get("packFiles", {})
    for period, name in packs.items():
        p = os.path.join(cache_dir, name)
        if not os.path.exists(p):
            die(f"缺少 pack 文件 {name}")
    # 检查 pack 大小满足 entries 最大 end
    max_end = {}
    for e in entries:
        name = packs.get(e["period"])
        if name:
            max_end[name] = max(max_end.get(name, 0), int(e["offset"]) + int(e["length"]))
    for name, need in max_end.items():
        size = os.path.getsize(os.path.join(cache_dir, name))
        if size < need:
            die(f"pack 不完整：{name} size={size} < {need}")
    return cache_dir, manifest_path, m, len(entries), done


def push_cache_to_cnb(cache_dir, manifest_path, m, tdx_manifest, main_fp, token):
    work = tempfile.mkdtemp(prefix="kline-indicator-cache-upload-")
    try:
        shutil.copy2(manifest_path, os.path.join(work, "manifest.json"))
        gz_dir = os.path.join(work, "gz")
        os.makedirs(gz_dir)
        packs = m.get("packFiles", {})
        pack_paths = {name: os.path.join(cache_dir, name) for name in packs.values()}
        log("gzip 压缩 pack（-n -6）…")
        with concurrent.futures.ThreadPoolExecutor(max_workers=4) as ex:
            futs = []
            for name, p in pack_paths.items():
                gz = os.path.join(gz_dir, name + ".gz")
                futs.append(ex.submit(run, ["sh", "-c", f"gzip -n -6 -c '{p}' > '{gz}'"], False, None))
            for fut in futs:
                fut.result()

        # 分片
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
        generated_at = datetime.datetime.fromtimestamp(createdAt, TZ).isoformat(timespec="seconds")
        index = {
            "schema": 1,
            "description": "Kline IndicatorDiskCache v3 全市场全周期缓存（App 生成，按周期 4 个 pack + manifest）",
            "generatedFrom": f"simulator IndicatorCache ({len(m.get('entries', []))} entries, dataset={m.get('datasetFingerprint')})",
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
            "generatedAt": generated_at,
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

        # git init + 分批推送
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
            push_cmd = git + ["push", "--force" if i == 1 else "--force-with-lease",
                              CNB_GIT, f"{CACHE_BRANCH}:{CACHE_BRANCH}"]
            # --force-with-lease 需要远端引用信息；简化：首批强推，后续普通 push
            if i > 1:
                push_cmd = git + ["push", CNB_GIT, f"{CACHE_BRANCH}:{CACHE_BRANCH}"]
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

        # 校验远端 index.json
        remote = http_json(f"{CNB_RAW}/{CACHE_BRANCH}/index.json")
        if remote.get("sourceMainSemanticFingerprint") != main_fp:
            die("远端 index.json 的 sourceMainSemanticFingerprint 与本地主库不一致")
        log(f"已发布到 CNB：{CACHE_RAW_URL}")
        return index
    finally:
        shutil.rmtree(work, ignore_errors=True)


CACHE_RAW_URL = f"{CNB_RAW}/{CACHE_BRANCH}/index.json"


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--udid", default="")
    ap.add_argument("--skip-build", action="store_true")
    ap.add_argument("--skip-generate", action="store_true")
    ap.add_argument("--skip-upload", action="store_true")
    ap.add_argument("--timeout", type=int, default=1800)
    args = ap.parse_args()

    os.chdir(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
    token = read_token()
    udid = args.udid or booted_udid()
    log(f"模拟器 UDID：{udid}")

    if not args.skip_build:
        build_and_install(udid)
    else:
        log("跳过构建/安装（--skip-build）")

    tdx_manifest = http_json(f"{CNB_RAW}/{TDX_BRANCH}/tdx/manifest.json")
    log(f"CNB 最新主库：trade_date={tdx_manifest['trade_date']} generated_at={tdx_manifest.get('generated_at_iso')} "
        f"sha256={tdx_manifest['db']['original_sha256'][:12]}…")

    container = app_container(udid)
    log(f"模拟器 App 数据容器：{container}")
    main_fp, replaced = update_main_db(udid, container, tdx_manifest)
    log(f"模拟器主库语义指纹：{main_fp}")
    patch_plist(container, tdx_manifest)

    if args.skip_generate:
        log("跳过生成（--skip-generate），直接校验已有缓存")
    else:
        st = wait_generation(udid, container, args.timeout)
    cache_dir, manifest_path, m, entry_count, done = validate_cache(container, main_fp, tdx_manifest)
    if entry_count == 0 or done != entry_count:
        log(f"注意：prefetchDone={done}/{entry_count}（存在空数据/失败占位条目）")

    if args.skip_upload:
        log("跳过上传（--skip-upload）")
        return
    index = push_cache_to_cnb(cache_dir, manifest_path, m, tdx_manifest, main_fp, token)
    log(f"完成：条目 {index['entryCount']}，原始 {index['originalTotalBytes']/1048576:.1f} MiB，"
        f"上传 {index['totalStoredBytes']/1048576:.1f} MiB")


if __name__ == "__main__":
    main()
