#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""tdx_parser_bench.py — 设备端测量 src/tdx_parser.py 的「首次生成 / 增量更新」耗时。

调用方式（与 KlinePythonBridge / 隔离执行包装一致）：
  注入全局 kline_input，执行后读取模块级 kline_result。

输入（kline_input）：
  mode          "first"（删除旧库后全量重建，force_full=True）| "incremental"（沿用旧库原地增量）
  work_dir      工作目录（默认父级决定各默认路径）
  hsjday_zip / hsjday_dir / gbbq_zip / gbbq_path / db_path / daily_db_path
  force_extract 是否强制重新解压 hsjday.zip（App 侧刚重新下载 zip 时传 true）
  progress_path 进度 JSON 路径（默认 <work_dir>/progress.json，App 轮询展示）
  log_path      运行日志路径（默认 <work_dir>/bench.log）

输出（kline_result）：
  {"ok": true, "mode": ..., "elapsed_sec": ..., "summary": {...}, "lines": [...]}
  失败：{"ok": false, "error": "traceback..."}

说明：
  - 真正执行解析逻辑的是 PyScripts/tdx_parser_impl/tdx_parser.py（src/tdx_parser.py 的设备端副本，
    仅去掉 pytdx/pandas 依赖、名称接口改 http、跳过 hsjday 远端版本探测）；
  - gbbq.zip 解压成 gbbq 文件、首次生成前清理旧库等准备步骤单独计时（summary.prepare_sec / clean_sec）；
  - 进度阶段由解析器 stdout 行推导（解压 / 解析 gbbq / 拉取名称 / 扫描 / 全量重建 / 增量更新）。
"""

import importlib.util
import json
import os
import re
import sys
import time
import zipfile

# 设备端 bundle / Engine.app 目录对 root 可写：禁止写 .pyc，避免污染已签名包体
sys.dont_write_bytecode = True


def _now():
    return time.time()


class _Progress:
    """把进度与最近日志原子写入 progress.json，供 App 轮询展示。"""

    def __init__(self, path, start_ts, log_path):
        self.path = path
        self.start_ts = start_ts
        self.log_path = log_path
        self.lines = []
        self.phase = "running"
        self.stage = "准备"
        self.current = 0
        self.total = 0
        self.message = ""
        self._last_write = 0.0
        self._logf = None
        try:
            self._logf = open(log_path, "w", encoding="utf-8")
        except Exception:
            self._logf = None
        self._stage_marks = {
            "[hsjday] 检查数据版本": "检查 hsjday 数据源",
            "[gbbq] 解析除权除息表": "解析 gbbq 除权除息表",
            "[name]": "拉取腾讯名称",
            "清理基金/债券": "清理基金/债券 .day",
            "扫描解压目录": "扫描 hsjday 目录",
            "[db] 全量重建": "全量重建（主库 + 日线库）",
            "[db] 增量更新": "增量更新（原地事务）",
            "开始原地事务增量更新": "增量更新：逐只指纹判定与写入",
            "已提交": "提交事务",
            "生成完成": "完成",
            "增量更新完成": "完成",
        }

    def write_log_raw(self, s):
        if self._logf is not None:
            try:
                self._logf.write(s)
                self._logf.flush()
            except Exception:
                pass

    def close(self):
        if self._logf is not None:
            try:
                self._logf.flush()
                self._logf.close()
            except Exception:
                pass
            self._logf = None

    def write(self, force=False):
        now = _now()
        if not force and now - self._last_write < 0.25:
            return
        self._last_write = now
        doc = {
            "phase": self.phase,
            "stage": self.stage,
            "current": int(self.current),
            "total": int(self.total),
            "percent": (round(self.current / self.total, 4) if self.total > 0 else -1),
            "message": self.message,
            "elapsed_sec": round(now - self.start_ts, 1),
            "lines": self.lines[-60:],
        }
        tmp = self.path + ".tmp"
        try:
            with open(tmp, "w", encoding="utf-8") as f:
                json.dump(doc, f, ensure_ascii=False)
            os.replace(tmp, self.path)
        except Exception:
            pass

    def set_stage(self, stage):
        if stage != self.stage:
            self.stage = stage
            self.current = 0
            self.total = 0
            self.message = ""
            self.write(force=True)
            return True
        return False

    def add_line(self, line):
        self.lines.append(line)
        if len(self.lines) > 400:
            del self.lines[:len(self.lines) - 400]
        # 阶段切换
        for mark, stage in self._stage_marks.items():
            if mark in line:
                if self.set_stage(stage):
                    pass
                break
        # 解压 hsjday 进度
        m = re.search(r"解压\s+(\d+)/(\d+)", line)
        if m:
            self.set_stage("解压 hsjday.zip")
            self.current, self.total = int(m.group(1)), int(m.group(2))
            self.message = line
            self.write(force=(self.total > 0 and self.current >= self.total))
            return
        # 建库/增量进度
        m = re.search(r"进度:\s*(\d+)/(\d+)", line)
        if m:
            self.current, self.total = int(m.group(1)), int(m.group(2))
            self.message = line
            self.write(force=(self.total > 0 and self.current >= self.total))
            return
        self.write(force=False)


class _Tee:
    def __init__(self, prog):
        self.prog = prog
        self._buf = ""

    def write(self, s):
        if not isinstance(s, str):
            s = str(s)
        self.prog.write_log_raw(s)
        self._buf += s
        while True:
            idxs = [i for i in (self._buf.find("\n"), self._buf.find("\r")) if i >= 0]
            if not idxs:
                break
            idx = min(idxs)
            line = self._buf[:idx].strip()
            self._buf = self._buf[idx + 1:]
            if line:
                self.prog.add_line(line)
        return len(s)

    def flush(self):
        rest = self._buf.strip()
        self._buf = ""
        if rest:
            self.prog.add_line(rest)
        self.prog.write_log_raw("")

    def isatty(self):
        return False


def _extract_gbbq_if_needed(gbbq_zip, gbbq_path):
    if os.path.isfile(gbbq_path):
        return False
    if not os.path.isfile(gbbq_zip):
        raise RuntimeError("缺少 gbbq.zip，请先下载数据源")
    with zipfile.ZipFile(gbbq_zip) as z:
        names = z.namelist()
        member = "gbbq" if "gbbq" in names else next(
            (n for n in names if n == "gbbq" or n.endswith("/gbbq")), None)
        if not member:
            raise RuntimeError("gbbq.zip 内找不到 gbbq 文件")
        data = z.read(member)
    part = gbbq_path + ".part"
    with open(part, "wb") as f:
        f.write(data)
    os.replace(part, gbbq_path)
    return True


def _extract_summary(log_text, elapsed_run, phases, db_path, daily_db_path):
    summary = {}
    summary.update(phases)
    summary["generator_sec"] = round(elapsed_run, 2)

    def grab(pattern):
        m = re.search(pattern, log_text)
        return m.group(1) if m else None

    def grab_int(pattern):
        m = re.search(pattern, log_text)
        if not m:
            return None
        try:
            return int(m.group(1).replace(",", ""))
        except Exception:
            return None

    def grab_float(pattern):
        m = re.search(pattern, log_text)
        if not m:
            return None
        try:
            return float(m.group(1))
        except Exception:
            return None

    gbbq_sec = grab_float(r"只标的，用时\s*([\d.]+)s")
    if gbbq_sec is not None:
        summary["gbbq_sec"] = gbbq_sec
    extract_sec = grab_float(r"解压完成.*?用时\s*([\d.]+)s")
    if extract_sec is not None:
        summary["extract_sec"] = extract_sec
    names_sec = grab_float(r"\[name\].*?用时\s*([\d.]+)s")
    if names_sec is not None:
        summary["names_sec"] = names_sec
    build_sec = grab_float(r"建库耗时\s*([\d.]+)s")
    if build_sec is not None:
        summary["build_sec"] = build_sec
    inc_sec = grab_float(r"增量更新完成（([\d.]+)s")
    if inc_sec is not None:
        summary["incremental_sec"] = inc_sec
    m = re.search(r"判定\+写入\s*([\d.]+)s，提交\s*([\d.]+)s", log_text)
    if m:
        summary["judge_sec"] = float(m.group(1))
        summary["commit_sec"] = float(m.group(2))
    m = re.search(r"不变\s*([\d,]+)\s*只\s*\|\s*仅追加\s*([\d,]+)\s*只\s*\|\s*"
                  r"全量重算\s*([\d,]+)\s*只\s*\|\s*新增\s*([\d,]+)\s*只", log_text)
    if m:
        vals = [int(x.replace(",", "")) for x in m.groups()]
        summary.update({"unchanged": vals[0], "appended": vals[1],
                        "rewritten": vals[2], "added": vals[3]})
    m = re.search(r"日线写入\s*([\d,]+)\s*行\s*\|\s*主库周期行写入\s*([\d,]+)\s*行", log_text)
    if m:
        summary["daily_rows_written"] = int(m.group(1).replace(",", ""))
        summary["period_rows_written"] = int(m.group(2).replace(",", ""))
    meta = grab_int(r"meta\s+([\d,]+)\s*只")
    if meta is not None:
        summary["meta_count"] = meta
    for key, path in (("db_size", db_path), ("daily_db_size", daily_db_path)):
        try:
            if os.path.isfile(path):
                summary[key] = os.path.getsize(path)
        except OSError:
            pass
    if "meta_count" not in summary:
        try:
            import sqlite3
            conn = sqlite3.connect("file:" + os.path.abspath(db_path) + "?mode=ro", uri=True)
            try:
                summary["meta_count"] = conn.execute("select count(*) from meta").fetchone()[0]
            finally:
                conn.close()
        except Exception:
            pass
    return summary


def _run_benchmark(inp):
    t_all = _now()
    mode = inp.get("mode")
    work_dir = inp.get("work_dir") or "."
    os.makedirs(work_dir, exist_ok=True)
    try:
        os.umask(0)
    except Exception:
        pass

    hsjday_dir = inp.get("hsjday_dir") or os.path.join(work_dir, "hsjday")
    hsjday_zip = inp.get("hsjday_zip") or os.path.join(work_dir, "hsjday.zip")
    gbbq_zip = inp.get("gbbq_zip") or os.path.join(work_dir, "gbbq.zip")
    gbbq_path = inp.get("gbbq_path") or os.path.join(work_dir, "gbbq")
    db_path = inp.get("db_path") or os.path.join(work_dir, "tdx.db")
    daily_db_path = inp.get("daily_db_path") or os.path.join(work_dir, "tdx_daily.db")
    progress_path = inp.get("progress_path") or os.path.join(work_dir, "progress.json")
    log_path = inp.get("log_path") or os.path.join(work_dir, "bench.log")

    prog = _Progress(progress_path, t_all, log_path)
    prog.phase = "preparing"
    prog.stage = "准备数据源"
    prog.write(force=True)
    result = {"ok": False, "mode": mode, "lines": [], "summary": {}}
    phases = {}
    try:
        # ① gbbq.zip → gbbq（首次需要解压）
        t0 = _now()
        prog.set_stage("解压 gbbq.zip")
        _extract_gbbq_if_needed(gbbq_zip, gbbq_path)
        phases["prepare_sec"] = round(_now() - t0, 3)

        if mode == "first":
            t0 = _now()
            prog.set_stage("清理旧库（首次生成）")
            for p in (db_path, daily_db_path):
                for suf in ("", "-wal", "-shm", "-journal"):
                    fp = p + suf
                    if os.path.exists(fp):
                        try:
                            os.remove(fp)
                        except OSError:
                            pass
            phases["clean_sec"] = round(_now() - t0, 3)
        elif mode == "incremental":
            if not (os.path.isfile(db_path) and os.path.isfile(daily_db_path)):
                raise RuntimeError("未找到增量基线（tdx.db / tdx_daily.db），请先执行「首次生成」")
        else:
            raise RuntimeError("未知 mode: %r" % (mode,))

        # ② 加载设备端解析器副本（模块名非 __main__，不会触发其 CLI 入口）
        impl_path = os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                 "tdx_parser_impl", "tdx_parser.py")
        if not os.path.isfile(impl_path):
            raise RuntimeError("缺少设备端解析器实现: " + impl_path)
        prog.set_stage("加载解析器")
        spec = importlib.util.spec_from_file_location("tdx_parser_dev_impl", impl_path)
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)
        mod.CANCEL_FLAG_PATH = inp.get("cancel_path") or None

        # ③ 执行解析器（stdout/stderr 重定向到 Tee：进度 + 日志）
        prog.phase = "running"
        prog.set_stage("启动解析器")
        tee = _Tee(prog)
        old_out, old_err = sys.stdout, sys.stderr
        sys.stdout = tee
        sys.stderr = tee
        t_run = _now()
        try:
            mod.TDXDataGenerator(
                db_path=db_path,
                daily_db_path=daily_db_path,
                hsjday_dir=hsjday_dir,
                hsjday_zip=hsjday_zip,
                gbbq_path=gbbq_path,
                auto_download=True,
                force_download=bool(inp.get("force_extract", False)),
                check_only=False,
                force_full=(mode == "first"),
            )
        finally:
            elapsed_run = _now() - t_run
            try:
                tee.flush()
            finally:
                sys.stdout = old_out
                sys.stderr = old_err

        log_text = "\n".join(prog.lines)
        if mode == "incremental" and "未找到可用增量基线" in log_text:
            raise RuntimeError("增量基线校验未通过，解析器已回退全量重建；请查看日志")

        summary = _extract_summary(log_text, elapsed_run, phases, db_path, daily_db_path)
        summary["total_sec"] = round(_now() - t_all, 2)
        result.update({
            "ok": True,
            "mode": mode,
            "elapsed_sec": round(elapsed_run, 3),
            "total_sec": round(_now() - t_all, 3),
            "summary": summary,
            "lines": prog.lines[-200:],
        })
        prog.phase = "done"
        prog.stage = "完成"
        prog.current = prog.total = 0
        prog.message = "总耗时 %.1fs" % elapsed_run
        prog.write(force=True)
        return result
    except BaseException as e:  # SystemExit 也要捕获并转成可读错误
        import traceback
        tb = traceback.format_exc()
        prog.add_line("[benchmark error] " + str(e))
        prog.phase = "error"
        prog.stage = "失败"
        prog.message = str(e)[:500]
        prog.write(force=True)
        result.update({"ok": False, "error": tb, "lines": prog.lines[-200:]})
        return result
    finally:
        prog.close()


def _entry():
    inp = globals().get("kline_input")
    if not isinstance(inp, dict):
        return {"ok": True}
    if inp.get("op") == "__contract_probe__" or not inp.get("mode"):
        return {"ok": True}
    return _run_benchmark(inp)


kline_result = _entry()
