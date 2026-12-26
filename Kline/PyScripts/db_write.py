#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""db_write.py — 数据层「读路径」下沉（主库按批取数）。

op:
  · db_query_batch —— 主库 K 线按批读（bin 通道出参）。

注：设备侧写库链路（合并主库 / 增量库写入 / 裁剪）已随日线周期停用而移除，
本脚本仅保留 `db_query_batch`。

IO 契约：注入 `kline_input`（含 op），脚本末尾置 `kline_result`；当前用 `__bin_out__` 走二进制出参。
"""


def _err(msg):
    return {"ok": False, "error": msg}


def _int(v):
    return int(v or 0)


_SQL_BARS = ("SELECT date, open, high, low, close, vol, amo FROM %s WHERE meta_id = ?")


def _bars_for(cur, table, meta_id, limit, max_date=None):
    """取某只标的的主库原始行（DESC）；表不存在 / prepare 失败 → 空数组（非错误）。

    口径逐字对齐 Swift `DatabaseManager.runBarsQuery`：
      · `vol` / `amo` **只有 REAL 类型才取列值，其余（含 INTEGER / NULL）取 0**；
      · `max_date` 非空时只取 date <= max_date（全局数据截止日期截断）。
    """
    sql = _SQL_BARS % table
    args = [meta_id]
    if max_date is not None:
        sql += " AND date <= ?"
        args.append(_int(max_date))
    sql += " ORDER BY date DESC"
    if limit is not None:
        sql += " LIMIT ?"
        args.append(max(1, _int(limit)))
    rows = []
    for r in cur.execute(sql, args):
        def _real(i):
            v = r[i]
            return float(v) if isinstance(v, float) else 0.0
        rows.append([_int(r[0]), _real(1), _real(2), _real(3), _real(4), _real(5), _real(6)])
    return rows


def _op_db_query_batch(inp):
    """主库 K 线**按批读**（§11.42 按批摊薄；§11.45 出参改走 **bin 通道**）。

    输入：{"dbPath", "table", "symbols": [{"metaID": 1, "limit": 80|None}, ...], "maxDate": YYYYMMDD|None}
    输出：{"ok": true, "__bin_out__": {"<metaID>": [date,open,high,low,close,vol,amo, <下一行>…]}}
          每个被请求的 metaID 都出现（无行 → 空序列）。
    """
    import os
    import sqlite3

    db_path = inp.get("dbPath")
    table = inp.get("table")
    if not db_path or not os.path.exists(db_path) or not table:
        return _err("dbPath / table 缺失或库不存在")
    symbols = inp.get("symbols")
    if not isinstance(symbols, list):
        return _err("symbols 须为数组")
    max_date = inp.get("maxDate")
    if max_date is not None:
        max_date = _int(max_date)

    conn = sqlite3.connect(db_path, timeout=30.0)
    try:
        cur = conn.cursor()
        out = {}
        for sym in symbols:
            if not isinstance(sym, dict):
                continue
            meta_id = sym.get("metaID")
            if meta_id is None:
                continue
            key = str(_int(meta_id))
            try:
                rows = _bars_for(cur, table, _int(meta_id), sym.get("limit"), max_date)
            except Exception:  # noqa: BLE001 —— 与逐只读的「prepare 失败返回空」同口径
                rows = []
            flat = []
            for r in rows:
                flat.extend(r)          # 每行 7 个数：date,open,high,low,close,vol,amo
            out[key] = flat
        return {"ok": True, "__bin_out__": out}
    finally:
        conn.close()


_OPS = {
    "db_query_batch": _op_db_query_batch,
}


def _main():
    inp = globals().get("kline_input")
    if not isinstance(inp, dict):
        return _err("kline_input 未注入或不是对象")
    op = inp.get("op")
    handler = _OPS.get(op)
    if handler is None:
        return _err("未知 op: %r（仅支持 %s）" % (op, " / ".join(sorted(_OPS))))
    try:
        out = handler(inp)
    except Exception as exc:  # noqa: BLE001 —— 形状非法即 ok=False
        return _err("%s 执行异常：%s" % (op, exc))
    if isinstance(out, dict) and out.get("ok") is False:
        return out
    result = {"ok": True}
    if isinstance(out, dict):
        result.update(out)
    return result


kline_result = _main()
