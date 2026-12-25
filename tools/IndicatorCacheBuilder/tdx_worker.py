#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""常驻 TDX 公式求值子进程（NDJSON 请求/响应）。

由 IndicatorCacheBuilder 用 `python3 -u tdx_worker.py --scripts <Kline/PyScripts>` 启动：
- 从 stdin 逐行读 JSON 请求（与 tdx_eval._run_text 同构：__text__/__bin__/mode/texts/bars）；
- 调用 Kline/PyScripts/tdx_eval.py 的 _run_text（__bin__ 模式：数值数组走 __bin_out__）；
- 把 __bin_out__ 的 float64 数组按小端打包 + base64 回传（键 __bin_b64__），
  与 iOS PyTDXFormulaBridge.inlineBinaryLines 的二进制通道同构，避免 JSON 十进制往返丢 1ulp；
- 向 stdout 写一行紧凑 JSON 响应。

进程常驻，AST 缓存（tdx_eval 挂在 __main__ 上）跨请求复用，避免每条公式重启解释器。
"""

import argparse
import array
import base64
import json
import os
import sys
import traceback


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--scripts", required=True, help="Kline/PyScripts 目录")
    args = ap.parse_args()

    sys.path.insert(0, os.path.abspath(args.scripts))
    import tdx_eval  # noqa: E402

    stdin = sys.stdin.buffer
    stdout = sys.stdout
    while True:
        raw = stdin.readline()
        if not raw:
            break
        line = raw.strip()
        if not line:
            continue
        try:
            req = json.loads(line.decode("utf-8"))
            req["__bin__"] = 1
            res = tdx_eval._run_text(req)
            bin_out = res.pop("__bin_out__", None)
            if bin_out:
                b64 = {}
                for key, values in bin_out.items():
                    arr = array.array("d", values)
                    if sys.byteorder != "little":
                        arr.byteswap()
                    b64[key] = base64.b64encode(arr.tobytes()).decode("ascii")
                res["__bin_b64__"] = b64
        except Exception:
            res = {"ok": False, "error": traceback.format_exc()}
        stdout.write(json.dumps(res, separators=(",", ":"), ensure_ascii=False, allow_nan=False))
        stdout.write("\n")
        stdout.flush()


if __name__ == "__main__":
    main()
