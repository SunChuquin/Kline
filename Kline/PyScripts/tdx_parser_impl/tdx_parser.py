# -*- coding: utf-8 -*-
# 设备端副本：由 src/tdx_parser.py 适配而来，供「通达信数据生成耗时测试」在 Python 引擎子进程中执行。
# 与 PC 原版的三处差异（其余逻辑保持逐行一致）：
#   1) gbbq 解密内联为纯标准库实现（去掉 pytdx / pandas 依赖，结果与 pytdx 逐条一致）；
#   2) 腾讯名称接口改用 http（设备端实测可用，避免 Python 侧 TLS 证书/握手问题）；
#   3) 跳过 hsjday 远端版本探测（hsjday.zip / gbbq.zip 由 App 侧下载到本地后传入）。
"""
tdx_parser.py —— 通达信 hsjday + gbbq → 前复权 tdx.db 全自动生成

联网约定：
  · 本脚本内所有下载/请求（通达信版本检查、hsjday.zip、gbbq.zip、腾讯名称接口）
    固定直连、始终绕过系统代理与环境变量代理（curl --noproxy '*' / urllib 空 ProxyHandler），
    不再提供走代理的开关，避免被本机代理配置影响而失败。

数据来源（默认全自动，不再需要人工从通达信导出前复权 txt）：
  1. hsjday.zip（沪深京全量未复权日线 .day，32 字节/条）
     页面：https://www.tdx.com.cn/article/vipdata.html
     下载：https://data.tdx.com.cn/vipdoc/hsjday.zip
     更新日期：https://data.tdx.com.cn/vipdoc/_hsjdayinfo.js
     - 每次运行检查远端更新日期 / ETag / Last-Modified 与本地 zip、解压目录是否一致；
       不是最新 → 自动下载并解压到 ~/Downloads/hsjday（Windows: C:\\Users\\sunck\\Downloads\\hsjday）
     - 解压后按文件名号段自动删除全部「基金 / 债券」.day（只保留股票与指数），
       zip 原包保持不变；对历史已解压目录同样幂等清理
  2. gbbq（除权除息 / 股本变迁表，前复权因子的唯一来源）
     官方：https://www.tdx.com.cn/products/data/data/dbf/gbbq.zip
     下载失败时回退本机通达信：C:\\new_tdx64\\T0002\\hq_cache\\gbbq
  3. 标的不再依赖 universe.txt 白名单：直接扫描 hsjday 解压目录里剩余的全部 .day
     - meta.file 由 .day 文件名生成：sh600010.day → SH#600010（SZ#/BJ# 同理）
     - meta.code 取 6 位代码；name **唯一来源：腾讯批量行情接口** qt.gtimg.cn/q=…
       （每批 80 只、4 并发、失败退避重试 2 次，GBK 解码；不读本地 tnf / 基线 meta / 缓存）：
         · 只对「最近 60 个自然日内有交易」的候选拉取（过滤早已退市的旧代码）；
         · 名称含「退市」或以「退」结尾、空名、纯数字的剔除；
         · 除权除息日腾讯简称会带 XD/XR/DR 前缀（如 XD贵州茅），与通达信本地 tnf 行为一致，
           次日刷新自动恢复；
         · 网络失败只少名称不抛异常；--no-download 时禁用联网，无法解析名称。
     - meta.type 由 category/subtype 推导：主板股票→沪深主板；其他股票→对应子类名（创业板A股等）；
       交易所指数→沪深京指数；通达信板块/行业指数→扩展行情指数
     - EXCLUDED_SUBTYPES 里的子类不入库（排除 科创板A股/创业板A股/北交所A股/沪市B股/深市B股，
       通达信自编指数：概念/行业/旧板块/上证999xxx伪代码，以及深市板块指数 sz395xxx）；
       只保留 沪深主板A股 + 交易所指数（沪市/中证系列、深市指数；北交所指数已排除）；
       EXCLUDED_FILES 额外剔除单个标的（如 SH#000003 Ｂ股指数）；
       名称库查不到名称（name 只能是纯代码）的标的同样不入库；
       只过滤入库，不删除 hsjday 中的 .day 文件

前复权算法（逐事件仿射，已与通达信客户端前复权导出 txt 逐行核对，6128 行零误差）：
  每 10 股：派息 a、配股价 c、送转 s、配股 q
  P' = (P - a/10 + c*q/10) / (1 + s/10 + q/10)
  历史价依次套用其后的每一次除权事件，得到前复权 OHLC（保留 2 位小数）；vol/amo 保持原值。
  只应用已生效事件（除权日 <= 该标的最后一根 K 线日期），保证最新一根前复权价 = 真实现价。

输出拆成两个数据库（同步维护）：
  · 主库 tdx.db：meta / weekly / monthly / quarterly / yearly + 内部增量状态表 build_state，
    不含 daily 表（体积小、便于设备端同步）。
  · 日线库 tdx_daily.db（默认与主库同目录，--daily-db 可覆盖）：只有 daily 一张表
    （meta_id, date, open, high, low, close, vol, amo），存前复权 OHLCV/AMO。

增量更新 + 指纹校验（默认自动启用；无基线时自动全量重建）：
  build_state 为每只标的保存两个指纹：
    eff_events_sig  —— gbbq 中「除权日 <= 最后一根K线日期」的生效事件列表的 sha256
    raw_prefix_sig  —— 旧 .day 前 raw_rows 条记录（raw_rows*32 字节）的 sha256
  逐只判定：
    · 事件指纹变 / 原始历史被改写 → 该只全历史重算（四张周期表 + 日线库全部重写）
    · 仅有尾部新增 K 线、指纹一致 → 只算新增日线（此时新 bar 无新除权，前复权=原始价）+ 更新
      当期周/月/季/年 bar + meta.last_date/last_size
    · 都没变 → 跳过，不写任何历史行
  增量采用**原地事务**：ATTACH 日线库到主库连接，BEGIN IMMEDIATE ... COMMIT 一次原子提交
  （回滚日志模式 DELETE），不复制整库；出错/中断自动回滚。若主库被第三方工具（如 DB Browser）
  占用导致拿不到写锁，会报错退出并提示关闭后重跑（已做的改动全部回滚，不会半写）。
  使用 --rebuild 可强制全量重建。

meta 表新增分类字段（按 .day 文件名「市场前缀 + 代码号段」自动推断，不依赖外部资料）：
  category  stock 股票 / index 指数 / fund 基金 / bond 债券·回购 / unknown 待确认
  subtype   如 沪市主板A股、科创板A股、创业板A股、深市指数、ETF、REITs、可转债、国债逆回购 等
            （规则见 _CODE_RULES；sh000xxx 是指数、sz000xxx 是股票，必须带市场前缀判断）

为什么也不再需要旧前复权 txt：
  hsjday.zip 是“上市至今”的完整快照，gbbq 是完整除权表；任意日期的前复权价只由
  「当日原始价 + 该日之后的所有除权事件」决定，是纯函数。增量更新只是跳过「指纹没变、
  结果必然相同」的标的（仍以旧库为基线），不会再出现“同尺寸复权改写被增量漏掉”的问题。
  file（如 SH#600010）是稳定主键；增量更新沿用旧库 meta.id，新增标的追加编号。

用法：
  python src/tdx_parser.py                    # 自动：有基线走增量，否则全量重建
  python src/tdx_parser.py --rebuild          # 强制全量重建（主库 + 日线库）
  python src/tdx_parser.py --check-only       # 只检查本地/远端版本，不下载不建库
  python src/tdx_parser.py --no-download      # 离线：只用本地 hsjday / gbbq
  python src/tdx_parser.py --force-download   # 强制重新拉取
  python src/tdx_parser.py --db ... --daily-db ... --hsjday-dir ... --gbbq path
"""

import argparse
import bisect
import concurrent.futures
import email.utils
import hashlib
import json
import os
import pickle
import re
import shutil
import sqlite3
import struct
import sys
import tempfile
import time
import urllib.parse
import urllib.request
import zipfile
from datetime import datetime, date, timedelta
from typing import List, Dict, Any, Optional, Tuple


# 强制以 UTF-8 输出/读取（设备端 std 流可能为 None / 不可重配，逐项容错）
if hasattr(sys.stdout, 'reconfigure'):
    try:
        sys.stdout.reconfigure(encoding='utf-8')
    except Exception:
        pass
if hasattr(sys.stdin, 'reconfigure'):
    try:
        sys.stdin.reconfigure(encoding='utf-8')
    except Exception:
        pass

SRC_DIR = os.path.dirname(os.path.abspath(__file__))

# 设备端 iOS 只有 POSIX 路径；实际路径由 bench 显式传入（此处仅保留默认常量定义）
DEFAULT_DB = os.path.abspath(os.path.join(SRC_DIR, '..', '..', 'tdx.db'))
LOCAL_TDX_DIR = os.path.expanduser('~/.new_tdx64')
LOCAL_TDX_GBBQ = os.path.join(LOCAL_TDX_DIR, 'T0002', 'hq_cache', 'gbbq')
DEFAULT_DAILY_DB = os.path.join(os.path.dirname(DEFAULT_DB), 'tdx_daily.db')

_DOWNLOAD_DIR = os.path.join(os.path.expanduser('~'), 'Downloads')
DEFAULT_HSJDAY_ZIP = os.path.join(_DOWNLOAD_DIR, 'hsjday.zip')
DEFAULT_HSJDAY_DIR = os.path.join(_DOWNLOAD_DIR, 'hsjday')
DEFAULT_GBBQ_ZIP = os.path.join(_DOWNLOAD_DIR, 'gbbq.zip')
DEFAULT_GBBQ_EXTRACTED = os.path.join(_DOWNLOAD_DIR, 'gbbq', 'gbbq')

HSJDAY_INFO_URL = 'https://data.tdx.com.cn/vipdoc/_hsjdayinfo.js'
HSJDAY_ZIP_URL = 'https://data.tdx.com.cn/vipdoc/hsjday.zip'
GBBQ_ZIP_URL = 'https://www.tdx.com.cn/products/data/data/dbf/gbbq.zip'
UA = ('Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
      '(KHTML, like Gecko) Chrome/124.0 Safari/537.36')

# gbbq 的 market 编码：0=深，1=沪，2=北
MARKET_ID = {'sh': 1, 'sz': 0, 'bj': 2}

_DAY_STRUCT = struct.Struct('<IIIIIfII')

# 设备端可选取消标志：由 App 写入文件，解压/建库/增量循环定期检查（None = 不启用）
CANCEL_FLAG_PATH = None


def _check_cancel() -> bool:
    return bool(CANCEL_FLAG_PATH) and os.path.exists(CANCEL_FLAG_PATH)


class TDXDatabase:
    """
    通达信数据库操作封装类
    用于访问和操作 tdx.db 中的 meta, weekly, monthly, quarterly, yearly 表
    """

    # 定义允许操作的表名和对应的字段，防止 SQL 注入和非法操作
    TABLE_SCHEMA = {
        'weekly': ['file', 'date', 'open', 'high', 'low', 'close', 'vol', 'amo'],
        'monthly': ['file', 'date', 'open', 'high', 'low', 'close', 'vol', 'amo'],
        'quarterly': ['file', 'date', 'open', 'high', 'low', 'close', 'vol', 'amo'],
        'yearly': ['file', 'date', 'open', 'high', 'low', 'close', 'vol', 'amo'],
        'meta': ['file', 'name', 'type', 'code', 'category', 'subtype'],
    }

    def __init__(self, db_path: str):
        """
        初始化数据库连接

        Args:
            db_path: SQLite 数据库文件的路径
        """
        self.db_path = db_path
        self.conn = None
        self.cursor = None

        # 检查文件是否存在，如果不存在则尝试创建空数据库
        if not os.path.exists(db_path):
            print(f"警告: 数据库文件 {db_path} 不存在，将创建新文件")
            # 创建目录（如果路径包含文件夹）
            os.makedirs(os.path.dirname(db_path), exist_ok=True)

        self._connect()

    def _connect(self):
        """建立数据库连接"""
        try:
            self.conn = sqlite3.connect(self.db_path)
            self.conn.row_factory = sqlite3.Row  # 使查询结果可以通过列名访问
            self.cursor = self.conn.cursor()
            # 开启外键约束（如果需要）
            # self.cursor.execute("PRAGMA foreign_keys = ON;")
            print(f"成功连接到数据库: {self.db_path}")
        except sqlite3.Error as e:
            print(f"连接数据库失败: {e}")
            raise

    def close(self):
        """关闭数据库连接"""
        if self.conn:
            self.conn.close()
            print("数据库连接已关闭")

    def __enter__(self):
        """支持 with 语句"""
        return self

    def __exit__(self, exc_type, exc_val, exc_tb):
        """退出 with 语句时自动关闭连接"""
        self.close()

    def _validate_table_and_fields(self, table: str, fields: List[str]) -> None:
        """
        校验表名和字段是否合法

        Args:
            table: 表名
            fields: 字段列表

        Raises:
            ValueError: 如果表名或字段不合法
        """
        if table not in self.TABLE_SCHEMA:
            raise ValueError(f"非法表名: {table}，允许的表名: {list(self.TABLE_SCHEMA.keys())}")

        valid_fields = self.TABLE_SCHEMA[table]
        for field in fields:
            if field not in valid_fields:
                raise ValueError(f"表 {table} 中不存在字段: {field}，合法字段: {valid_fields}")

    def insert(self, table: str, data: Dict[str, Any]) -> int:
        """
        插入一行数据

        Args:
            table: 表名
            data: 字段名 -> 值的字典

        Returns:
            int: 插入的行ID (lastrowid)
        """
        fields = list(data.keys())
        self._validate_table_and_fields(table, fields)

        placeholders = ','.join(['?' for _ in fields])
        field_names = ','.join(fields)
        values = [data[field] for field in fields]

        sql = f"INSERT OR REPLACE INTO {table} ({field_names}) VALUES ({placeholders})"

        try:
            self.cursor.execute(sql, values)
            self.conn.commit()
            return self.cursor.lastrowid
        except sqlite3.Error as e:
            self.conn.rollback()
            print(f"插入数据失败: {e}")
            raise

    def insert_bulk(self, table: str, fields: List[Any], values_list: List[List[Any]]) -> int:
        """
        批量插入数据 (高效)

        Args:
            table: 表名
            fields: 列表，每个代表一行字段
            values_list: 列表，每个代表一行数据

        Returns:
            int: 受影响的行数
        """
        placeholders = ','.join(['?' for _ in fields])
        field_names = ','.join(fields)

        sql = f"INSERT OR REPLACE INTO {table} ({field_names}) VALUES ({placeholders})"

        try:
            self.cursor.executemany(sql, values_list)
            self.conn.commit()
            return self.cursor.rowcount
        except sqlite3.Error as e:
            self.conn.rollback()
            print(f"批量插入失败: {e}")
            raise

    def insert_tables(self, data: Dict) -> int:
        """
        批量插入多张表的数据 (高效)

        :param data:

        Returns:
            int: 受影响的行数
        """
        is_commit = False
        try:
            for table in data.keys():
                fields = data[table][0]
                values_list = data[table][1]
                if len(values_list) == 0 or values_list[0] is None:
                    continue
                is_commit = True

                placeholders = ','.join(['?' for _ in fields])
                field_names = ','.join(fields)

                sql = f"INSERT OR REPLACE INTO {table} ({field_names}) VALUES ({placeholders})"

                self.cursor.executemany(sql, values_list)
        except sqlite3.Error as e:
            self.conn.rollback()
            print(f"批量插入失败: {e}")
            raise
        if is_commit:
            self.conn.commit()
        return self.cursor.rowcount

    def query(self, sql: str, params: Tuple = ()) -> List[Dict[str, Any]]:
        """
        执行自定义查询 SQL，返回结果列表

        Args:
            sql: SQL 查询语句
            params: 参数元组，用于参数化查询

        Returns:
            List[Dict]: 查询结果列表，每行是一个字典
        """
        try:
            self.cursor.execute(sql, params)
            rows = self.cursor.fetchall()
            return [dict(row) for row in rows]
        except sqlite3.Error as e:
            print(f"查询失败: {e}")
            raise

    def query_one(self, sql: str, params: Tuple = ()) -> Optional[Dict[str, Any]]:
        """
        执行查询，返回第一条结果

        Args:
            sql: SQL 查询语句
            params: 参数元组

        Returns:
            Dict or None: 第一条结果，如果没有结果则返回 None
        """
        try:
            self.cursor.execute(sql, params)
            row = self.cursor.fetchone()
            return dict(row) if row else None
        except sqlite3.Error as e:
            print(f"查询失败: {e}")
            raise

    def select(
            self,
            table: str,
            fields: List[str] = None,
            where: str = None,
            where_params: Tuple = (),
            order_by: str = None,
            limit: int = None,
            offset: int = None
    ) -> List[Dict[str, Any]]:
        """
        便捷查询方法：从指定表中选择数据

        Args:
            table: 表名
            fields: 要查询的字段列表，默认查询所有字段 ('*')
            where: WHERE 子句 (不含 'WHERE' 关键字)，如 'file = ? AND date > ?'
            where_params: WHERE 子句的参数
            order_by: ORDER BY 子句 (不含 'ORDER BY' 关键字)
            limit: LIMIT 数量
            offset: OFFSET 数量

        Returns:
            List[Dict]: 查询结果列表
        """
        if table not in self.TABLE_SCHEMA:
            raise ValueError(f"非法表名: {table}")

        field_str = '*' if fields is None else ','.join(fields)
        sql = f"SELECT {field_str} FROM {table}"

        if where:
            sql += f" WHERE {where}"
        if order_by:
            sql += f" ORDER BY {order_by}"
        if limit is not None:
            sql += f" LIMIT {limit}"
        if offset is not None:
            sql += f" OFFSET {offset}"

        return self.query(sql, where_params)

    def update(
            self,
            table: str,
            data: Dict[str, Any],
            where: str,
            where_params: Tuple = ()
    ) -> int:
        """
        更新数据

        Args:
            table: 表名
            data: 要更新的字段名 -> 值字典
            where: WHERE 子句 (不含 'WHERE' 关键字)
            where_params: WHERE 子句的参数

        Returns:
            int: 受影响的行数
        """
        fields = list(data.keys())
        self._validate_table_and_fields(table, fields)

        set_clause = ','.join([f"{field}=?" for field in fields])
        values = [data[field] for field in fields] + list(where_params)

        sql = f"UPDATE {table} SET {set_clause} WHERE {where}"

        try:
            self.cursor.execute(sql, values)
            self.conn.commit()
            return self.cursor.rowcount
        except sqlite3.Error as e:
            self.conn.rollback()
            print(f"更新失败: {e}")
            raise

    def delete(self, table: str, where: str, where_params: Tuple = ()) -> int:
        """
        删除数据

        Args:
            table: 表名
            where: WHERE 子句 (不含 'WHERE' 关键字)
            where_params: WHERE 子句的参数

        Returns:
            int: 受影响的行数
        """
        if table not in self.TABLE_SCHEMA:
            raise ValueError(f"非法表名: {table}")

        sql = f"DELETE FROM {table} WHERE {where}"

        try:
            self.cursor.execute(sql, where_params)
            self.conn.commit()
            return self.cursor.rowcount
        except sqlite3.Error as e:
            self.conn.rollback()
            print(f"删除失败: {e}")
            raise


def is_today(date_string):
    return datetime.strptime(date_string, '%Y%m%d').date() == date.today()


def windows_sort_key(filename):
    """
    模拟 Windows 资源管理器的排序规则
    """

    def convert(text):
        # 将数字转换为整数，文本转为小写
        return int(text) if text.isdigit() else text.lower()

    # 拆分数字和文本
    parts = re.split(r'(\d+)', filename)
    return [convert(part) for part in parts]


def sort_like_windows(file_list):
    """按 Windows 风格排序"""
    return sorted(file_list, key=windows_sort_key)


# ============================================================================
# 网络 / 数据源版本管理（hsjday.zip、gbbq.zip）
# ============================================================================

# 本脚本所有联网请求固定直连，始终绕过系统代理与代理环境变量：
#   · curl 显式加 --noproxy '*'（同时覆盖 ~/.curlrc、http_proxy/https_proxy/all_proxy）
#   · urllib 统一走空 ProxyHandler 的 opener（不读 macOS 系统代理 / 环境变量）
# 通达信与腾讯行情源直连更稳定；不要再改回走系统代理。
_CURL_NO_PROXY_ARGS = ['--noproxy', '*']
_NO_PROXY_OPENER = urllib.request.build_opener(urllib.request.ProxyHandler({}))


def _curl_bin():
    # 设备端无 curl：返回 None，网络路径统一走 urllib（仅腾讯名称接口实际用到）
    return None


def _http_get_text(url: str, timeout: int = 20) -> Optional[str]:
    """curl 优先（urllib 会被通达信反爬 JS 页拦截），无 curl 时退回 urllib。"""
    curl = _curl_bin()
    try:
        if curl:
            r = subprocess.run([curl, '-sL', *_CURL_NO_PROXY_ARGS, '-A', UA,
                                '--max-time', str(timeout), url],
                               capture_output=True, timeout=timeout + 10)
            if r.returncode == 0 and r.stdout:
                return r.stdout.decode('utf-8', 'ignore')
        else:
            req = urllib.request.Request(url, headers={'User-Agent': UA})
            with _NO_PROXY_OPENER.open(req, timeout=timeout) as resp:
                return resp.read().decode('utf-8', 'ignore')
    except Exception as e:
        print(f"  [net] 请求失败 {url}: {e}")
    return None


def _http_head(url: str, timeout: int = 20) -> Optional[Dict[str, Any]]:
    curl = _curl_bin()
    try:
        if curl:
            r = subprocess.run([curl, '-sIL', *_CURL_NO_PROXY_ARGS, '-A', UA,
                                '--max-time', str(timeout), url],
                               capture_output=True, timeout=timeout + 10)
            text = r.stdout.decode('iso-8859-1', 'ignore') if r.stdout else ''
        else:
            req = urllib.request.Request(url, method='HEAD', headers={'User-Agent': UA})
            with _NO_PROXY_OPENER.open(req, timeout=timeout) as resp:
                text = 'HTTP/1.1 200 OK\r\n' + '\r\n'.join(
                    f'{k}: {v}' for k, v in resp.headers.items())
    except Exception:
        return None

    headers = {}
    for block in re.split(r'(?im)^HTTP/\S+.*$', text):
        for line in block.splitlines():
            if ':' in line:
                k, v = line.split(':', 1)
                headers[k.strip().lower()] = v.strip()
    if not headers:
        return None
    out = {'etag': headers.get('etag'), 'last_modified': headers.get('last-modified')}
    cl = headers.get('content-length')
    if cl and cl.isdigit():
        out['content_length'] = int(cl)
    return out


def _download_file(url: str, dest: str, timeout: int = 900) -> Tuple[int, float]:
    """下载到 dest.part 后原子替换；返回 (字节数, 耗时秒)。"""
    part = dest + '.part'
    os.makedirs(os.path.dirname(os.path.abspath(dest)), exist_ok=True)
    if os.path.exists(part):
        os.remove(part)
    t0 = time.time()
    curl = _curl_bin()
    ok = False
    if curl:
        r = subprocess.run([curl, '-sSL', *_CURL_NO_PROXY_ARGS, '--fail', '--retry', '2',
                            '-A', UA, '--max-time', str(timeout), '-o', part, url])
        ok = (r.returncode == 0 and os.path.isfile(part))
    else:
        try:
            req = urllib.request.Request(url, headers={'User-Agent': UA})
            with _NO_PROXY_OPENER.open(req, timeout=timeout) as resp, open(part, 'wb') as f:
                shutil.copyfileobj(resp, f, 1 << 20)
            ok = True
        except Exception as e:
            print(f"  [net] 下载失败: {e}")
    if not ok or not os.path.isfile(part):
        if os.path.exists(part):
            os.remove(part)
        raise RuntimeError(f"下载失败: {url}")
    size = os.path.getsize(part)
    os.replace(part, dest)
    return size, time.time() - t0


def _ymd_from_text(s: Optional[str]) -> int:
    m = re.search(r'(\d{4})-(\d{1,2})-(\d{1,2})', s or '')
    if not m:
        return 0
    return int(m.group(1)) * 10000 + int(m.group(2)) * 100 + int(m.group(3))


def _read_json(path: str) -> dict:
    try:
        with open(path, encoding='utf-8') as f:
            return json.load(f)
    except Exception:
        return {}


def _write_json(path: str, obj: dict) -> None:
    try:
        os.makedirs(os.path.dirname(os.path.abspath(path)), exist_ok=True)
        with open(path, 'w', encoding='utf-8') as f:
            json.dump(obj, f, ensure_ascii=False, indent=2)
    except Exception as e:
        print(f"  [warn] 写状态文件失败 {path}: {e}")


def replace_db_file(tmp_path: str, db_path: str) -> None:
    """把构建好的临时库替换到目标路径。
    目标被其他程序占用（如 DB Browser 打开着 tdx.db）时先重试原子替换；
    仍失败则退化为原地覆盖写入（提示关闭占用程序后重新打开以看到新数据）。"""
    last_err: Optional[Exception] = None
    for _ in range(3):
        try:
            os.replace(tmp_path, db_path)
            return
        except PermissionError as e:
            last_err = e
            time.sleep(0.5)
    print("  [warn] 目标库被其他程序占用（如 DB Browser 正打开该库），无法原子替换，"
          "改为原地覆盖写入 ...", flush=True)
    try:
        shutil.copyfile(tmp_path, db_path)
        os.remove(tmp_path)
        print("  [warn] 已原地覆盖写回；若第三方 DB 工具正打开该库，请关闭后重新打开以看到新数据")
    except Exception:
        raise last_err if last_err else RuntimeError(f"无法替换数据库: {db_path}")


def fetch_hsjday_remote() -> Optional[dict]:
    """设备端：hsjday.zip 由 App 侧下载到本地后传入，跳过远端版本探测。"""
    return None


def fetch_gbbq_remote() -> Optional[dict]:
    head = _http_head(GBBQ_ZIP_URL)
    if not head or not any(head.get(k) for k in ('etag', 'last_modified', 'content_length')):
        return None
    head['url'] = GBBQ_ZIP_URL
    return head


def scan_day_dir(base_dir: str) -> Tuple[int, int]:
    """扫描 hsjday 目录，返回 (最新交易日 YYYYMMDD, .day 文件数)。只读每个文件最后 32 字节。"""
    latest = 0
    count = 0
    for mkt in ('sh', 'sz', 'bj'):
        d = os.path.join(base_dir, mkt, 'lday')
        if not os.path.isdir(d):
            continue
        for fn in os.listdir(d):
            if not fn.endswith('.day'):
                continue
            count += 1
            try:
                with open(os.path.join(d, fn), 'rb') as f:
                    f.seek(0, os.SEEK_END)
                    size = f.tell()
                    if size < 32:
                        continue
                    f.seek(size - 32)
                    dt = struct.unpack_from('<I', f.read(32), 0)[0]
                if dt > latest:
                    latest = dt
            except OSError:
                continue
    return latest, count


def _extract_hsjday_zip(zip_path: str, dest_dir: str, marker: dict) -> Tuple[int, float]:
    """解压到临时目录后整目录替换，避免半解压状态。"""
    tmp = dest_dir + '.extracting'
    old = dest_dir + '.old'
    t0 = time.time()
    if os.path.exists(tmp):
        shutil.rmtree(tmp)
    os.makedirs(tmp)
    with zipfile.ZipFile(zip_path) as z:
        names = z.namelist()
        for i, name in enumerate(names, 1):
            if i % 100 == 1 and _check_cancel():
                raise RuntimeError("用户已取消")
            # 通达信 zip 内部用 Windows 反斜杠路径（如 sh\lday\sh600010.day），
            # macOS/Linux 上需规范化为 '/' 才能解出 sh/lday/ 目录结构
            norm = name.replace('\\', '/').lstrip('/')
            if norm and not norm.endswith('/') and '..' not in norm.split('/'):
                target = os.path.join(tmp, *norm.split('/'))
                os.makedirs(os.path.dirname(target), exist_ok=True)
                with z.open(name) as src, open(target, 'wb') as dst:
                    shutil.copyfileobj(src, dst, 1 << 20)
            if i % 3000 == 0:
                print(f"  [hsjday] 解压 {i}/{len(names)} ...", flush=True)
    _write_json(os.path.join(tmp, '.hsjday_source.json'), marker)
    if os.path.exists(old):
        shutil.rmtree(old)
    if os.path.exists(dest_dir):
        os.replace(dest_dir, old)
    os.replace(tmp, dest_dir)
    shutil.rmtree(old, ignore_errors=True)
    return len(names), time.time() - t0


def prune_hsjday_funds_bonds(dir_path: str) -> dict:
    """清理 hsjday 解压目录：
      1) 删除全部「基金 / 债券」.day（按文件名号段分类）
      2) 删除非「6 位数字代码」的非标准历史文件（如 sz200b07.day，通达信旧伪代码，无成交量）
    只保留股票与指数。返回 {'removed_fund', 'removed_bond', 'removed_invalid', 'remaining', 'kept'}。"""
    removed = {'fund': 0, 'bond': 0, 'invalid': 0}
    kept: Dict[str, int] = {}
    for mkt in ('sh', 'sz', 'bj'):
        d = os.path.join(dir_path, mkt, 'lday')
        if not os.path.isdir(d):
            continue
        for fn in os.listdir(d):
            if not fn.endswith('.day'):
                continue
            code = fn[2:-4] if fn.startswith(mkt) else fn[:-4]
            if len(code) != 6 or not code.isdigit():
                try:
                    os.remove(os.path.join(d, fn))
                    removed['invalid'] += 1
                except OSError as e:
                    print(f"  [warn] 删除 {fn} 失败: {e}")
                continue
            cat, _sub = classify_day(mkt, code)
            if cat in ('fund', 'bond'):
                try:
                    os.remove(os.path.join(d, fn))
                    removed[cat] += 1
                except OSError as e:
                    print(f"  [warn] 删除 {fn} 失败: {e}")
            else:
                kept[cat] = kept.get(cat, 0) + 1
    return {
        'removed_fund': removed['fund'],
        'removed_bond': removed['bond'],
        'removed_invalid': removed['invalid'],
        'remaining': sum(kept.values()),
        'kept': kept,
    }


def ensure_hsjday(zip_path: str, dir_path: str, auto_download: bool = True,
                  force_download: bool = False, check_only: bool = False) -> dict:
    """
    检查本地 hsjday 是否最新；不是最新且有网时自动下载 zip 并解压。
    返回 {'latest_date', 'count', 'remote', 'up_to_date', 'downloaded', 'extracted'}
    """
    print("\n[hsjday] 检查数据版本 ...")
    remote = fetch_hsjday_remote()
    state = _read_json(zip_path + '.state.json')
    zip_exists = os.path.isfile(zip_path)
    latest_date, day_count = scan_day_dir(dir_path)
    dir_ready = day_count > 0
    remote_date = int(remote.get('date', 0)) if remote else 0

    if remote:
        parts = []
        if remote.get('soft_time'):
            parts.append(f"更新日期 {remote['soft_time']}")
        if remote.get('soft_size'):
            parts.append(f"大小 {remote['soft_size']}")
        if remote.get('etag'):
            parts.append(f"ETag {remote['etag']}")
        remote_desc = ' / '.join(parts)
    else:
        remote_desc = '不可用（离线或网络异常）'
    local_parts = [f"{dir_path}（{day_count} 个 .day，最新交易日 {latest_date or '-'}）"]
    if zip_exists:
        local_parts.append(f"zip {os.path.getsize(zip_path):,} B")
    print(f"  远端: {remote_desc}")
    print(f"  本地: {'，'.join(local_parts)}")

    def zip_matches_remote() -> bool:
        if not (remote and zip_exists):
            return False
        if remote.get('etag') and state.get('etag') and state['etag'] == remote['etag']:
            return True
        if remote.get('soft_time') and state.get('soft_time') and state['soft_time'] == remote['soft_time']:
            return True
        if remote.get('content_length') and os.path.getsize(zip_path) == remote['content_length']:
            return True
        return False

    data_is_latest = bool(remote_date and dir_ready and latest_date >= remote_date)

    if check_only:
        if not remote:
            print(f"  [检查] 无法连接通达信服务器，只能确认本地最新交易日 {latest_date or '-'}")
        elif data_is_latest:
            print(f"  [检查] ✓ 本地已是最新（远端更新 {remote.get('soft_time', remote_date)}，"
                  f"本地数据最新交易日 {latest_date}）")
        else:
            print(f"  [检查] ✗ 本地不是最新：远端更新 {remote.get('soft_time', '-')}，"
                  f"本地数据最新交易日 {latest_date or '-'}，运行本脚本会自动下载")
        return {'latest_date': latest_date, 'count': day_count, 'remote': remote,
                'up_to_date': data_is_latest, 'downloaded': False, 'extracted': False}

    downloaded = extracted = False
    need_download = False
    if auto_download and remote:
        if force_download or (not zip_matches_remote() and not data_is_latest):
            need_download = True

    if need_download:
        print(f"  → 本地不是最新，开始下载 hsjday.zip（{remote.get('soft_size', '')}）...", flush=True)
        try:
            size, cost = _download_file(HSJDAY_ZIP_URL, zip_path)
            if remote.get('content_length') and size != remote['content_length']:
                print(f"  [warn] 下载大小 {size:,} 与远端 Content-Length "
                      f"{remote['content_length']:,} 不一致")
            state = {
                'etag': remote.get('etag'), 'last_modified': remote.get('last_modified'),
                'content_length': size, 'soft_time': remote.get('soft_time'),
                'date': remote_date, 'downloaded_at': int(time.time()),
            }
            _write_json(zip_path + '.state.json', state)
            zip_exists = True
            downloaded = True
            print(f"  → 下载完成 {size:,} B，用时 {cost:.1f}s"
                  f"（{size / max(cost, 0.001) / 1024 / 1024:.1f} MB/s）")
        except Exception as e:
            print(f"  [warn] 下载 hsjday.zip 失败: {e}")
            if not dir_ready and not zip_exists:
                raise
            print("  [warn] 继续使用本地已有数据")

    need_extract = False
    if not dir_ready:
        need_extract = zip_exists
    elif force_download and zip_exists:
        need_extract = True
    elif remote_date and latest_date < remote_date and zip_exists:
        need_extract = True

    if need_extract:
        print(f"  → 解压 {zip_path} → {dir_path} ...", flush=True)
        marker = {'etag': state.get('etag'), 'soft_time': state.get('soft_time'),
                  'date': remote_date, 'extracted_at': int(time.time())}
        n_members, cost = _extract_hsjday_zip(zip_path, dir_path, marker)
        latest_date, day_count = scan_day_dir(dir_path)
        extracted = True
        print(f"  → 解压完成 {n_members} 个文件，最新交易日 {latest_date}，用时 {cost:.1f}s")
    elif not dir_ready:
        raise SystemExit(f"[hsjday] 本地无可用数据：{dir_path} 不存在，且 zip 不存在或无法下载")

    # 清理基金 / 债券 .day 与非标准旧文件：下载解压后执行；对已解压的旧目录同样生效（幂等）
    prune = prune_hsjday_funds_bonds(dir_path)
    kept_desc = ' / '.join(f"{k} {v:,}" for k, v in sorted(prune['kept'].items()))
    extra = f"、非标准旧文件 {prune['removed_invalid']:,} 个" if prune.get('removed_invalid') else ''
    print(f"  → 清理基金/债券 .day：删除 基金 {prune['removed_fund']:,} 个、"
          f"债券 {prune['removed_bond']:,} 个{extra}；剩余 {prune['remaining']:,} 个 .day（{kept_desc}）")
    latest_date, day_count = scan_day_dir(dir_path)

    up_to_date = bool(remote_date and latest_date >= remote_date)
    if remote:
        if up_to_date:
            print(f"  ✓ hsjday 已是最新（数据最新交易日 {latest_date}）")
        elif not auto_download:
            print(f"  ⚠️ hsjday 不是最新（远端 {remote_date}，本地 {latest_date}），"
                  f"但已禁用下载，继续用本地数据")
        else:
            print(f"  ⚠️ 下载/解压后仍非最新（远端 {remote_date}，本地 {latest_date}）")
    else:
        print(f"  ⚠️ 无法获取远端版本，使用本地数据（最新交易日 {latest_date}）")
    return {'latest_date': latest_date, 'count': day_count, 'remote': remote,
            'up_to_date': up_to_date, 'downloaded': downloaded, 'extracted': extracted,
            'prune': prune}


def ensure_gbbq(gbbq_zip: str, gbbq_extracted: str, local_fallback: str,
                auto_download: bool = True, force_download: bool = False,
                check_only: bool = False) -> dict:
    """检查/拉取官方 gbbq.zip；失败回退本机通达信 gbbq。返回 {'path', 'source'}。"""
    print("\n[gbbq] 检查数据版本 ...")
    remote = fetch_gbbq_remote()
    state = _read_json(gbbq_zip + '.state.json')
    have = os.path.isfile(gbbq_extracted)

    if remote:
        parts = []
        if remote.get('last_modified'):
            parts.append(f"Last-Modified {remote['last_modified']}")
        if remote.get('content_length'):
            parts.append(f"大小 {remote['content_length']:,} B")
        if remote.get('etag'):
            parts.append(f"ETag {remote['etag']}")
        remote_desc = ' / '.join(parts)
    else:
        remote_desc = '不可用（离线或网络异常）'
    local_desc = (f"{gbbq_extracted}（{os.path.getsize(gbbq_extracted):,} B）" if have
                  else '无已下载版本')
    if os.path.isfile(local_fallback):
        local_desc += f"；兜底 {local_fallback}"
    print(f"  远端: {remote_desc}")
    print(f"  本地: {local_desc}")

    def matches() -> bool:
        if not (remote and state):
            return False
        if remote.get('etag') and state.get('etag'):
            return remote['etag'] == state['etag']
        if remote.get('last_modified') and state.get('last_modified'):
            return remote['last_modified'] == state['last_modified']
        return False

    if check_only:
        if not remote:
            print(f"  [检查] 无法连接通达信服务器；本地 "
                  f"{'有官方缓存' if have else ('有本机兜底' if os.path.isfile(local_fallback) else '无可用 gbbq')}")
        elif have and matches():
            print("  [检查] ✓ 本地 gbbq 已是最新")
        else:
            print("  [检查] ✗ 本地 gbbq 不是最新，运行本脚本会自动下载")
        return {'path': gbbq_extracted if have else local_fallback, 'source': 'check-only'}

    need_download = bool(remote and auto_download and (force_download or not have or not matches()))
    if need_download:
        print("  → 下载官方 gbbq.zip ...", flush=True)
        try:
            size, cost = _download_file(GBBQ_ZIP_URL, gbbq_zip)
            with zipfile.ZipFile(gbbq_zip) as z:
                member = 'gbbq' if 'gbbq' in z.namelist() else next(
                    (n for n in z.namelist() if n == 'gbbq' or n.endswith('/gbbq')), None)
                if not member:
                    raise RuntimeError('gbbq.zip 内找不到 gbbq 文件')
                data = z.read(member)
            os.makedirs(os.path.dirname(os.path.abspath(gbbq_extracted)), exist_ok=True)
            part = gbbq_extracted + '.part'
            with open(part, 'wb') as f:
                f.write(data)
            os.replace(part, gbbq_extracted)
            _write_json(gbbq_zip + '.state.json', {
                'etag': remote.get('etag'), 'last_modified': remote.get('last_modified'),
                'content_length': size, 'downloaded_at': int(time.time()),
            })
            have = True
            print(f"  → 下载并解压 gbbq 完成：zip {size:,} B / gbbq {len(data):,} B，"
                  f"用时 {cost:.1f}s")
        except Exception as e:
            print(f"  [warn] 获取官方 gbbq.zip 失败: {e}")

    if have:
        return {'path': gbbq_extracted, 'source': '官方 gbbq.zip'}
    if os.path.isfile(local_fallback):
        print(f"  ⚠️ 使用本机通达信 gbbq 兜底: {local_fallback}")
        return {'path': local_fallback, 'source': '本机通达信兜底'}
    raise SystemExit('[gbbq] 无可用 gbbq：官方下载失败，且本机兜底不存在')


# ============================================================================
# 日线读取 + gbbq 除权除息 + 前复权（仿射）
# ============================================================================

def decode_day_bytes(buf: bytes) -> List[tuple]:
    """把 .day 原始字节解码为 [(date, open, high, low, close, amount, volume)]（价格为元）。"""
    n = len(buf) // 32
    rows = []
    for i in range(n):
        d, o, h, l, c, amt, vol, _ = _DAY_STRUCT.unpack_from(buf, i * 32)
        rows.append((d, o / 100.0, h / 100.0, l / 100.0, c / 100.0, amt, vol))
    return rows


def read_day(path: str) -> List[tuple]:
    """读取未复权 .day：32 字节/条，<IIIIIfII = 日期,开,高,低,收(分),成交额,成交量,保留。
    返回 [(date, open, high, low, close, amount, volume)]（价格为元，保留原始未复权价）。"""
    with open(path, 'rb') as f:
        return decode_day_bytes(f.read())


def read_day_with_sig(path: str) -> Tuple[List[tuple], str, int]:
    """读 .day，同时返回记录区 sha256 指纹与文件字节数：(bars, raw_sig, size)。"""
    with open(path, 'rb') as f:
        buf = f.read()
    n = len(buf) // 32
    body = buf[:n * 32]
    return decode_day_bytes(body), hashlib.sha256(body).hexdigest(), len(buf)


def events_signature(events_effective: list) -> str:
    """生效除权事件列表的指纹（完整 (date,a,b,c,d) 序列，gbbq 修改旧值也会变）。"""
    h = hashlib.sha256()
    for e in sorted(events_effective, key=lambda x: x[0]):
        h.update(repr(tuple(e)).encode('utf-8'))
        h.update(b';')
    return h.hexdigest()


def is_stock_code(mkt: str, code: str) -> bool:
    """是否为个股（用于成交量溢出兜底，指数不适用）。"""
    if mkt == 'sh':
        return code[:3] in ('600', '601', '603', '605', '688', '689')
    if mkt == 'sz':
        return code[:3] in ('000', '001', '002', '003', '300', '301')
    return code[:2] in ('43', '83', '87', '92')


# ============================================================================
# 代码号段 → category / subtype 分类（仅凭 市场+代码 判断，依据交易所号段约定）
#   category: stock 股票 / index 指数 / fund 基金 / bond 债券·回购 / unknown 待确认
# ============================================================================

_CODE_RULES: Dict[Tuple[str, str], Tuple[str, str]] = {}


def _add_rules(category: str, subtype: str, market: str, *prefixes: str) -> None:
    for p in prefixes:
        _CODE_RULES[(market, p)] = (category, subtype)


# ---- 股票 ----
_add_rules('stock', '沪市主板A股', 'sh', '600', '601', '603', '605')
_add_rules('stock', '科创板A股', 'sh', '688', '689')
_add_rules('stock', '沪市B股', 'sh', '900')
_add_rules('stock', '深市主板A股', 'sz', '000', '001', '002', '003')
_add_rules('stock', '创业板A股', 'sz', '300', '301', '302')
_add_rules('stock', '深市B股', 'sz', '200', '201')
_add_rules('stock', '北交所A股', 'bj', '920', '43', '83', '87')

# ---- 指数 ----
_add_rules('index', '沪市/中证系列指数', 'sh', '000')
_add_rules('index', '通达信概念指数', 'sh', '880')
_add_rules('index', '通达信行业指数', 'sh', '881')
_add_rules('index', '通达信旧板块指数', 'sh', '887', '888')
_add_rules('index', '上证/通达信指数', 'sh', '999')
_add_rules('index', '深市指数', 'sz', '399')
_add_rules('index', '深市板块指数', 'sz', '395')
_add_rules('index', '北交所指数', 'bj', '899')

# ---- 基金（ETF / LOF / 封闭式 / 分级 / REITs）----
_add_rules('fund', '封闭式/老基金', 'sh', '500')
_add_rules('fund', 'LOF/分级等基金', 'sh', '501')
_add_rules('fund', '分级/LOF基金', 'sh', '502')
_add_rules('fund', '封闭式基金', 'sh', '505')
_add_rules('fund', '科创板封闭基金', 'sh', '506')
_add_rules('fund', 'REITs', 'sh', '508')
_add_rules('fund', 'ETF', 'sh', '510', '512', '515', '516', '517', '530', '560', '561', '562', '563')
_add_rules('fund', 'ETF(债券/货币)', 'sh', '511')
_add_rules('fund', 'ETF(跨境)', 'sh', '513')
_add_rules('fund', 'ETF(黄金)', 'sh', '518')
_add_rules('fund', 'ETF(港股/跨境)', 'sh', '520')
_add_rules('fund', 'ETF(科创板)', 'sh', '588')
_add_rules('fund', 'ETF(跨境)', 'sz', '158')
_add_rules('fund', 'ETF', 'sz', '159')
_add_rules('fund', 'LOF/封闭基金', 'sz', '160', '161', '162', '163', '164', '165', '166', '167', '168', '169')
_add_rules('fund', 'REITs', 'sz', '180', '181')
_add_rules('fund', '封闭式基金(老)', 'sz', '184')
_add_rules('fund', '历史基金', 'sz', '188')

# ---- 债券 / 回购 ----
_add_rules('bond', '可转债', 'sh', '110', '111', '113', '118')
_add_rules('bond', '可交换债(EB)', 'sh', '132')
_add_rules('bond', '国债逆回购', 'sh', '204')
_add_rules('bond', '可交换债(EB)', 'sz', '120')        # 深交所：120xxx 可交换公司债券（120001-004）
_add_rules('bond', '可转债', 'sz', '123', '127', '128')
_add_rules('bond', '可转债(老)', 'sz', '125', '126', '129')
_add_rules('bond', '定向可转债', 'sz', '124')
_add_rules('bond', '国债逆回购(R)', 'sz', '131')
_add_rules('bond', '北交所债券', 'bj', '821')          # 北交所债券代码段（821014 25川商01、821033 K26新证2）

# 按要求暂不入库的子类（2026-12-19）：
#   · 股票：科创板A股 / 创业板A股 / 北交所A股 / 沪市B股 / 深市B股（只保留沪深主板A股）
#   · 指数：去掉通达信自编指数与旧伪代码（概念 660 + 行业 468 + 旧板块 190 + 上证 999xxx 伪代码 10）、
#           深市板块指数（sz395xxx 14 只）、北交所指数（bj899xxx 2 只）
# 仅影响 tdx.db 的入库筛选，不删除 hsjday 目录里的 .day 文件（后续放开某类时从集合移除即可）
EXCLUDED_SUBTYPES = {
    # 股票
    '科创板A股', '创业板A股', '北交所A股', '沪市B股', '深市B股',
    # 指数：通达信自编 / 旧伪代码 / 深市板块指数 / 北交所指数
    '通达信概念指数', '通达信行业指数', '通达信旧板块指数', '上证/通达信指数', '深市板块指数', '北交所指数',
}

# 按具体文件额外剔除的标的（不属于整类排除）
EXCLUDED_FILES = {
    'SH#000003',   # Ｂ股指数（沪市）
}


def classify_day(mkt: str, code: str) -> Tuple[str, str]:
    """按 .day 文件名（市场+代码）推断 (category, subtype)；无法识别 → ('unknown','未识别')。
    注意：sh 000xxx 是指数而 sz 000xxx 是股票，必须带市场前缀一起判断。"""
    r = _CODE_RULES.get((mkt, code[:3])) or _CODE_RULES.get((mkt, code[:2]))
    return r if r else ('unknown', '未识别')


def classify_day_file(mkt: str, filename: str) -> Tuple[str, str]:
    """按 .day 文件名（如 sh600010.day）推断 (category, subtype)。"""
    code = filename[2:-4] if filename.startswith(mkt) else filename[:-4]
    return classify_day(mkt, code)


GBBQ_HEX_KEYS = (
    "38 A7 C2 1D E0 6A 17 E2 D1 39 A2 40 9C BA 46 AF 42 C6 FF 05 74 EA DA BB 89 B4 F8 44 AC 89 D7 F2 98 7F B6 BC E4 F7 6B 75 05 04 58 67 79 C8 6D C6 2B 06 96 8C FB 86 06 8B BF D6 E8 E1 87 49 6B 36 C7 18 02 79 53 25 72 72 13 CC 04 0B 90 24 0C DC DB 03 1A D5 2E 04 85 5C 7E 8E BD 02 26 2D BD 06 1B 50 34 99 1B A2 24 04 F2 88 35 C8 89 EA D5 FB 12 24 BB B5 3B 29 CA 14 A6 04 CE A9 A8 58 02 B9 AA E3 97 A3 A6 22 57 BB AD A0 22 5F EB 05 86 11 C3 ED B1 3F 39 C2 36 D1 4A 43 C8 64 4D B0 6E 3A 7C 51 6D F7 8E C6 DF F3 8E A4 1E 74 9D B2 22 05 4D 07 3F 96 7F 97 F9 63 B9 C4 2B 98 75 F6 D6 84 56 DC 15 D3 52 8B 60 F3 D6 0E A9 AD 07 07 E9 02 86 58 C2 32 9C 90 BC C9 19 BF B0 54 7A F8 CC A8 27 63 82 29 EE FB 98 11 BF 35 29 62 91 93 95 FC F4 F0 08 E4 B2 3A B4 5E B3 B0 2E 3E 20 C1 D7 43 59 7D C6 29 5F 69 74 7F B2 77 E1 0E FA 85 A1 C9 77 73 83 B3 CB 1C 60 DB E9 53 69 FC B3 18 59 15 0F 97 8A 7A C8 83 F5 49 DC 1B 3E 86 C1 95 45 46 E2 16 67 7F 12 35 A0 BB 27 FB CC F8 30 7E 4F C8 6D AB 18 B2 0D 01 CC 79 20 80 7B FA 37 AA 14 9E 85 E8 25 E9 D4 2D 35 4E 8F D3 DE B0 06 8D 15 15 52 65 E8 39 03 28 09 02 67 99 3D 13 BA F3 68 5C 4C 89 B0 E3 6B AE 16 5C 88 25 F8 33 03 19 02 5B 29 7B 2A 41 2D 75 49 48 9B B3 B6 B3 BF AA DF 8C 95 FE 0F 13 B8 7B 02 BB 52 E1 1C 34 C3 9B 87 59 E2 46 CC 22 77 4B D7 C4 2C 31 AA 84 7C 44 51 88 15 1A CC AE 40 9D 1F 44 97 29 98 45 60 74 47 A1 0D A5 73 F0 53 FF 01 F9 F4 9A F1 36 07 D0 2D A0 79 2D 81 23 25 AD 4B 9C C8 BC 12 55 4D D4 BB 95 B1 B9 BE 7D A6 E6 A0 53 BA 83 8C DD 7E E9 4B ED BA 28 42 D8 FF 98 69 35 CA 4E 9C 9D 57 D6 CF A0 89 5C A2 E7 54 D2 AF 4C FB 54 C4 B4 4F C3 BA F8 A2 58 69 19 79 0E A8 0E 3D C8 04 FD 26 32 C8 E1 02 8B A7 1C C3 91 25 E5 D8 49 DB DF 19 5F 16 F5 A7 8B 18 23 04 D4 BF FB 44 C4 61 7C 79 6E C8 90 15 B5 EB 50 87 CA 7A 69 47 2F AF A8 B5 A2 8A 84 C4 41 79 E8 DE 0C AC D0 D5 6F 34 C6 CB A7 76 F9 00 24 42 05 26 7E 7B 14 86 59 7B DB 1C 62 D5 B7 3E F7 17 44 27 4B D2 C6 6F FF C8 49 55 AD 65 52 2D 43 C2 33 9B 63 AB 3D 54 54 28 E2 02 65 03 9A 03 4B 8F 64 1A 92 52 DE 32 D6 2B F0 BE BE 1D 54 B1 7C 70 41 9B 90 55 DA 71 55 21 B9 B6 68 90 19 5F BC AA B4 55 0E E6 81 4C A3 BE BC 64 D7 59 00 59 BD 0F 6A 57 1A A6 A0 D5 1A 0A 80 D3 09 06 73 5A 51 E2 DD 29 66 AC A0 86 29 21 2B 7A 6D 9E 3A 68 D0 A3 DC A7 2B 85 A0 4C D4 F0 C5 C4 43 E4 CF 0C 19 81 30 B6 F6 BE 71 F5 AC 25 AA CF 42 90 06 64 1B 45 29 FD 3A A3 B6 0B 9D 29 9F FA 31 B8 6D D8 EC 43 F5 92 7E 35 22 E0 C3 D3 09 06 61 71 DA E8 36 0A 19 F6 23 81 CB 89 E0 67 6E FE B1 E6 47 72 63 5C 25 18 E0 B4 65 85 EF B5 1B 26 23 90 89 CC EE E3 01 77 95 63 DF C4 AC BF E6 37 14 99 15 49 8A 96 02 91 AA 1D 98 21 57 5E 87 96 C7 B5 87 08 3F 58 06 52 58 17 8F AB A8 4E A1 7A 60 B1 69 5E 9C BE E2 D0 C5 12 59 DF 31 EB D2 19 54 96 E2 10 11 8E 68 B4 1A 2D D3 2F AB 12 F7 FE F3 A7 F7 61 FC F7 7C CB FC 87 8C 6A 10 40 29 7B 30 D6 0D 13 4C 71 CD 5E AB 36 A2 F1 4C 05 ED 53 88 E5 FF 8E 71 79 5D B5 AF D3 67 6D C4 44 6B AB C1 A7 AA 38 D8 70 1E 08 E6 D2 36 7B 88 11 96 DB D2 68 D9 FF D8 50 2B 3A A9 CC 45 1A CA CD D2 05 C6 FC A0 35 0C EE 98 2B 5C B2 39 6A 27 12 8F 97 EC CB 7B B6 C0 27 F6 A7 48 75 09 82 98 CA 3A 5D E3 96 0C A5 D2 B3 6C A4 D1 1F AE 99 67 B0 3D D6 9A 7A 3E 00 8B FD 45 32 F7 9F 28 7C 94 03 DB 64 AA 44 80 D2 27 AF B3 73 87 57 31 EB 08 D9 BA 73 4D 2C 77 03 BF F5 0F 47 3C 22 DA 3F B9 F1 9A 1B 22 83 16 EE F4 18 FC 08 E8 3B 30 1C 04 50 AA 4C E3 28 53 AB DE F8 5F 32 D9 E1 78 7B F1 C5 A8 CA 85 B6 9F 89 1F 40 B8 2C 88 D7 C1 66 34 45 D6 46 FD 7B F3 72 A3 32 55 23 CF B5 B0 79 AB A0 F1 00 5C DB EE 3F 51 AA AE C0 89 8E 47 A5 30 4E 4B DD D6 AE D8 6D 40 1C 4E 8E FB 0C 60 8D 54 1E 2F 17 B7 3A ED DE DC 81 F5 72 85 B7 A6 39 31 6F 47 50 84 43 C5 11 F3 6A 26 8E BA 7F 81 98 31 FD 13 6B 83 C9 11 61 48 64 FA E3 F5 39 2C 12 11 C1 6D 4D 03 13 A6 C2 E0 DF F5 32 8E 5B 35 A7 7F 08 F7 85 27 0D 71 9D B8 CE 9C 1E BA 77 3A F6 A1 A7 26 94 29 C0 20 10 65 75 6E EF AA 32 0C 66 91 3A 4E 0E 74 E2 8A FE B6 F8 17 C7 A7 E4 D8 35 67 2E F0 83 A8 9F A6 28 13 40 A3 96 DC 49 83 55 E1 85 AB BD 4D ED 88 FA 36 69 A9 77 59 5A 9C D0 A0 B1 3D EB 31 16 DC 3E 29 7B 39 01 5B D4 FF 5C E5 9E DA F7 55 D5 3F E3 3B 51 76 83 8E 40 AE E1 2E E8 3E F8 08 B7 B0 24 26 91 AD 82 4C 2E 2F 37 7A 34 A1 05 BD 8C 9A 75 52 5C CD 59 80 CB 92 F8 B1 F8 A5 F2 2C 9F 4A 59 BF EF 76 A3 74 4F E1 C9 7C 7F 91 D9 0D 12 05 B2 8E D0 E0 BB 46 D4 5C 44 2F 65 6D 7A 1C 02 86 FB 7E 7D B6 2A 57 B9 DB 80 CD 02 BF E7 9E 35 21 FB BE 28 13 82 9F F0 74 F7 92 55 DE F2 7B F2 F2 7D F5 A0 14 0F 99 4D 25 F4 DC 11 17 7A 77 65 77 CC BE EF 90 88 E8 FD B2 4E 8E F5 26 FE 53 5D 65 A9 74 47 0B CB E9 E8 71 95 95 87 6C FD 86 94 A7 E5 FC 20 00 1E 0A 0A E3 85 17 24 D4 D0 73 8A 11 1E 1E EF 83 E3 D7 E1 BF CC 98 07 6D 70 37 3A 8F 31 17 55 4E 60 A8 C8 AB 4F 08 2D 37 76 E6 2B 58 DD 81 0F D1 6E 9A A6 55 3D 80 82 99 9E 2D 16 9A DF 4E CB 3B 5D DA A8 53 08 C7 FF 54 DD C6 11 31 1A B6 EB A3 03 08 4A FB B4 45 EC C0 7C 0D C6 CF CB 1B 78 46 88 8F F4 6A 15 62 2F 17 12 E6 41 64 76 58 96 78 DB 29 B5 6A AE DE 63 41 6F BE 9B 37 6C C9 D0 EC 1B F6 79 17 9E FE 79 0E B1 82 28 F2 06 15 C2 BE 96 9C E0 81 80 D7 00 DB 95 87 4B C0 0D 91 55 5B 1F 86 22 64 74 EA 1B 89 85 D2 DD F7 9F F1 D9 09 06 64 FA 6D 59 72 EF CE 66 A7 03 D1 99 E8 DF AE D7 63 5F 60 5F AB 6E C5 22 C8 3A 94 6A 3B 00 72 F8 DB 90 E7 05 DC A2 89 0F 83 AA 03 FE 42 14 1C 8A E6 1C 9E DB D8 D0 CA 97 21 6C AD ED 0A E0 A2 9E EC C1 FF D1 B4 8A 9A AD AB 34 0B 13 3F B5 18 8D 85 9E 0D F9 FB AC 21 2E DD 7A DE BF 9F 7E BD BF 84 DF F5 FD 1E BE E1 1F 0F F8 18 9D 73 09 02 29 B7 5B 26 7E 44 75 04 4D B1 AA 2F 3A DB 46 38 12 D1 41 35 91 29 06 DF C9 98 69 92 02 F2 48 12 A9 71 D2 AE 3B 23 6D 1C E2 6B 8B 75 87 4A 13 A7 1F 81 4D 29 65 53 0A 3A 34 CE 6D E6 31 8D 7E 4E DD 25 6E 76 44 82 3C 47 36 4C B9 C4 9B F4 4F 84 43 11 56 C2 94 53 7E B0 2E 36 DA EB 77 5F C1 64 E2 CA 9F BE 29 D8 06 36 53 D0 6F 82 19 DA BC 8C 5F 4D 45 E7 21 37 9E 90 A6 D4 33 A8 64 4D EC BC 90 5E FE 8E 8B CA 17 7C FF AC 96 BB 21 CF 3D 24 71 3B C2 A1 74 68 85 CF 32 8E 7F 63 39 C5 E7 8E A5 E0 CD 3A F5 9A B8 FD 43 D4 43 39 08 8E 45 76 5F DF E9 17 54 59 12 ED D0 E9 3D 6F 3F 02 14 8A 0A 47 9A D1 E7 FA 4E A1 41 00 50 EF 60 9D 4D C1 CA 87 98 40 E7 B2 0F 76 C0 9D 71 EF D7 46 93 C1 2B 9F 11 B8 F9 05 AC ED A7 72 6B F5 11 9B 3E 0A 04 21 7D 06 D7 46 76 7B AD AE 9D 95 A6 47 68 05 AD F5 38 7C C7 A5 5A CA B2 CB 48 18 C1 F2 62 55 98 36 39 08 80 C5 28 B1 06 E4 FB 46 11 3C 38 A1 4F 1C FE A1 81 B7 FC DB 94 B0 7A FE B5 74 F1 BB 92 AA FF B0 FE 1E 31 8B C6 BC F0 4F 1A FE 91 C5 7A 9C 73 09 4A 32 90 51 01 8B 12 C0 20 CA 3C CB 14 83 D3 C7 7C 5A 12 79 EE 56 1A 36 C4 09 E2 3E DC E8 CE F1 C1 A1 9E 99 DA 64 4F CF 1E D6 2B 70 27 86 3E CF BE 75 1C 39 9B F9 53 63 C1 6B 58 CC 71 D2 07 41 88 BB 14 70 96 F1 68 CE 13 75 FE F4 A0 C8 85 A2 67 18 49 56 0D 07 94 1D 74 61 89 0C 32 49 9D 0D 94 73 4A AB 1A E9 0F E0 BA B6 4A 34 F9 33 1D B3 71 C2 B8 64 D7 0B CB 19 F7 BD E0 69 3E 24 96 B1 C4 28 09 5F 58 AE 8A C0 83 99 19 64 4D 44 37 55 A6 9B A1 42 50 84 B8 18 29 B5 21 91 58 23 88 EB 8F 13 4A 24 09 EC 0F 6D 7D AF 3E FC F7 F3 9F 34 39 15 C4 84 03 BB 7E 67 39 5F 2A 2C 67 94 F4 A6 B5 02 3F 45 56 79 0C 2A 9B 25 77 67 C2 3B CC F2 71 3B 4F 83 2A 8D 8C 53 0D 18 49 54 CA 58 0E BE 8B 3A 53 74 FC 6F 47 28 07 8E C1 F5 53 D3 34 4B 08 05 FF E9 14 29 40 1B 57 AD 77 EC E8 DA DA 35 55 A7 78 03 56 4C 7C B2 ED 3B B5 61 65 91 DF 41 B4 5D C9 B7 9B 13 82 41 15 D7 B3 6E 1C C8 15 B4 F0 F3 3F 91 4B A1 C8 90 78 91 39 5A 21 55 DA 6A E1 2C BA C9 38 69 F6 AE A8 2B 8C B7 14 C1 35 82 35 A0 78 47 56 C0 9A A7 7F 74 14 64 85 F1 B7 48 BC 55 8C 6A A4 95 1C CB F3 52 F9 54 61 15 27 56 43 D0 27 95 E3 35 AA 39 DC 23 38 DA EF 1F 27 65 3A AB F7 CC BB 25 DB 00 36 34 96 D1 F7 C4 EC 44 37 42 7E 17 18 67 C8 9C 9A 5B 39 08 5C 3C F4 92 F1 16 31 88 FA 12 44 9E 79 27 1C C2 0B 46 AC CD 1F 39 B8 9F 9A 56 34 0A 85 86 C2 B1 B1 9B 31 CE 47 57 05 3E A7 AE 3F 3E 01 2D C5 B9 C1 CB BA AB 0A 2A D2 71 E4 EC F8 0A 71 85 CC A1 CA 6E EF 9D 87 22 38 5D 80 81 F7 1A 6C 31 7B 82 86 BD 7F 10 9D 89 B6 F7 AF E4 41 0D 4F 97 28 80 34 06 3E 19 3A 21 60 ED 54 18 02 0F 2F D5 D5 3B A5 87 01 21 38 1B A6 99 32 28 E9 8D 6F 02 35 60 85 BD 64 C4 B0 26 7E 68 D1 E6 97 B5 32 6E B2 4F EB 06 4C 4D C2 97 8E 6B 30 22 C0 B4 3D 47 93 78 67 AC 27 42 DD 5C 3C 27 ED 0A 6C E4 4A 0D 0F DF 52 63 A6 70 76 09 F0 2E 58 F6 05 B2 DF EE C9 1F CB 1D 11 0C A1 8B 19 26 B8 10 2C 81 48 FF 98 EF 30 36 0C 01 C5 4A D9 AC 05 72 89 C7 3F D6 4D E0 17 BA BA B3 D3 E8 1B 0C 8C C8 DF 6B FE 7E BA 91 FD F6 A0 CB 59 19 B0 01 2F D7 0B A0 62 0F 5F CE 74 B8 EB 42 89 B5 BE CA C9 EF DA 9A BB C6 66 1B E0 65 EE D4 3A CE D9 CC 0E BB 85 50 41 45 01 BA 1B 29 11 6F 34 11 55 03 DD 0C B5 99 56 3A 93 4D 4D 95 6D CE C3 51 E0 15 54 3E FF 2F A3 DA 59 EC 3D 59 2D 62 FC 64 39 D6 7B C8 80 78 1D D7 FD E8 0B 5D 8A ED 1A 9D 98 CB C2 EE 78 47 30 AD 8F 64 A5 82 12 23 DA B3 3E CA 4C 85 7A 80 D5 9F 46 20 D6 EE D1 F9 33 FA 1F C5 9C 8E F9 1E 66 51 A5 46 68 DC B7 7F A8 5A DE E6 18 D7 8C 2B 5D EA A8 EC 6B 8B 48 C1 92 5A C1 B1 6A 5E 37 82 22 4B 6A B6 F0 40 16 89 16 A5 81 F8 D4 1B 20 26 86 35 E5 AD C1 01 6E C9 B5 D0 69 C5 0B 31 08 51 5D 35 FC 74 F5 13 04 7A F4 57 10 53 5B A4 CC 8B 21 82 82 15 4B 8C 3D 6B DA 91 85 CB D6 CF 05 80 D0 F0 CF 0D DF 7A B4 99 C7 F8 D5 4C 76 56 30 E9 65 B6 58 60 C1 C0 39 8A 42 54 BC 4A 48 8B A1 D9 5C 32 05 7A 1C BB 50 51 5B 7F C7 75 2D 68 55 E6 83 7B C3 98 FD E6 D5 B8 DA A8 31 01 78 F5 60 8B 1A D2 FD 51 34 47 FA AF 23 AE E2 DE 15 A7 07 66 69 35 9A 40 61 55 25 98 23 54 2A 50 C9 7D A6 CE 74 F8 19 0C 8E 63 E5 49 2F F9 17 05 FD 39 15 55 F4 B0 91 BF 60 B7 B2 40 2E 7A D3 68 86 C0 FC 38 88 AB B9 03 8A 04 05 1A 9F 61 AE F2 D3 B8 A4 29 F8 51 43 CF 84 26 4A 90 6E 13 27 AF 7B 52 DB F9 00 E8 AE C0 B5 6F 64 03 57 20 59 7C F5 E1 65 A8 47 C3 BD EE 72 2A 85 E2 70 8D EA 9D 98 D4 2A D5 70 A2 E9 76 A2 DA E6 7C B0 F7 14 D9 23 B6 88 C0 B3 6F 42 12 F4 69 0C 15 81 D6 F7 0B B7 1B DF 15 E6 75 63 13 53 B3 20 43 79 90 34 E3 34 48 80 D6 86 BB 45 A2 85 DD F8 23 64 3B D5 68 AB 99 53 34 C6 25 0A 87 73 17 37 56 39 BA 8C 0E 39 24 4B CC AA 98 84 0C 2F 27 E6 E2 AC 86 34 5D 1E 25 AE FD 1E FF 3C 27 AD 26 18 4A 1A E5 09 61 5D 83 5F 2C DC 41 A7 C6 07 55 5B B5 0B 71 FE 86 E7 30 A1 BC 27 AF 5F 24 51 1A DD 20 F6 32 9E 3D 64 6F DC 43 65 2A 80 CB 95 C4 B6 F0 E1 F3 CF 6C F2 C2 9C EA 81 88 0C 2D D2 DA 74 82 C6 A5 1E 98 D3 BC 71 ED E2 0B 05 DA BB 0E FA 35 0A 2C D5 C8 62 E7 B1 AF 95 14 6C 83 7D F1 CE 9F 13 6B D8 68 C9 A5 F5 87 2E A5 8F D7 5C B2 C6 99 37 31 5A A4 D0 E2 43 DF C8 BE BD 10 C0 D8 22 63 95 46 1E E7 8C A8 61 E4 74 02 6C B4 30 F3 06 15 11 E6 2A 3A 0D 3B 2F B9 3B B3 83 40 18 79 FB 39 38 B7 CE 4D BA F6 9E AA E1 8F 32 1C B1 68 DD 5C 2C 37 65 61 73 3D C6 34 56 CD EA BC 77 6A A1 7D 6A F1 F9 78 AF 0F D9 C2 AA D3 D7 A8 2D A8 6E BC 19 83 96 B5 A3 3E B3 B2 5C 54 AD 77 CE 1D E5 D5 AA B3 0D 36 7A 32 7D 5C A3 60 66 8D 84 A0 BD 4F 0F A9 09 89 B8 EC 14 8A 2B 2B 74 8E 75 77 5A 8E B2 51 D0 26 D6 06 8C 9A CA 31 D6 94 17 F0 14 D7 43 1C 82 0C 00 83 E6 75 05 5C 52 AB 0C 38 8F A3 35 77 52 E8 3E 3B CB 48 81 E3 25 B1 A9 40 12 76 4F 16 F1 CE 3D D7 23 89 44 D7 3F 24 7E B7 46 66 C1 16 7A 17 B2 2A 99 F1 AC 3C C9 9D C5 FE 89 BE BF 2C 68 BC 2C A7 F1 C5 2F 26 1E CC D1 AF 7D AA 7D C5 94 4A 4D C4 87 97 2D 2B 6A 5E 5E BF 39 82 18 AB 8C B9 DC 80 83 A1 D1 80 D2 65 FE 2E CC 6A F1 02 84 B2 36 60 37 24 4E 5E 57 AD A5 C5 50 1A 5E A4 5C 31 B6 93 60 57 AC EB ED 65 3F BF EA C7 08 CA 13 00 93 E5 E6 79 F6 37 20 CA B4 6E 39 9E 83 4F 15 8B 15 CD E7 8C 90 93 B0 85 91 9B AE 21 EF 03 D0 A4 B6 2A B4 C6 D3 07 04 92 54 72 8E EC 2E B3 47 6C CE 42 06 7F E0 5B 96 F2 48 8B FA 8F 83 E2 47 10 A5 B7 30 F8 68 B0 FD 02 74 6F 48 71 D7 F1 2E DF A1 52 61 76 99 47 BE 0A 2F F8 F2 69 9D AD 03 FA E6 84 A7 CF 35 7D 8F 5F C5 A6 9B 21 66 35 BC 58 D5 89 B5 E0 9F 11 F0 A8 8A 1F C8 3C 24 B2 B7 F1 6C 8A DB 3B 39 7A CA D0 EF 15 61 22 72 FD FC 02 3D BD 76 35 9E E1 C6 D7 2C B2 59 E1 03 E0 FF 7A 87 03 79 9F 61 AB CC 49 98 C2 41 CF 6E 9B AA 52 9B D0 08 B5 9E 23 F6 C1 39 82 77 16 5D D4 E1 B3 AD A0 0C 58 F8 E2 67 00 6A 0B 4B D2 6C E1 C5 6B 9D BA 3F 40 82 C5 28 B8 C1 60 75 85 EE C4 FA 04 ED 62 64 B6 29 10 67 4B 9B D6 6C 0E 06 62 64 83 CA F0 2F 2D B8 F6 0A D7 D7 6A 1C 58 14 BE 18 60 80 29 02 CD F6 B1 95 A5 6D 2E 27 9C 08 E3 1F C5 C2 07 7F 63 7F DB 82 C6 C6 85 AC A6 D2 4C F1 7F DB 1D CF 86 20 56 60 C0 24 E0 C0 42 0B 4E 00 5F 8B 78 60 FE EA EC 6D 31 93 49 70 EB 2A 45 4F 92 9B 6C 17 28 BB 89 FC C0 07 84 CC AD 1B 85 F2 85 18 5C 3D 5A 60 54 AF 03 9D 9E E4 26 D3 86 AA 0B 7C A3 32 9C C2 0F 3A D4 3E 1F 52 43 A8 31 E9 70 FC 0C B4 7C F5 E3 C7 6F 11 ED 22 4C 0C 1B 82 CB 72 A4 95 28 1A D4 1B E5 C4 6E D7 F1 EC BF 25 2C B8 92 87 A8 D2 15 79 34 39 C0 BE 0D C8 68 2D F2 D3 8E 01 09 3C 48 94 32 69 89 D5 C0 5D E8 2C E6 A6 97 59 4B 9A C6 61 B0 9E DB 81 DC D3 F9 47 34 84 00 CA 87 BE 5D 6D 56 F3 01 02 3B FF FF FF FF 00 00 00 00"
)


def read_gbbq_records(gbbq_path: str) -> List[Tuple[int, str, int, int, float, float, float, float]]:
    """纯标准库解密 gbbq（算法与 pytdx.reader.gbbq_reader.GbbqReader 一致，无 pandas 依赖）。
    返回 [(market, code, datetime, category, a, b, c, d), ...]。"""
    bin_keys = bytes.fromhex(GBBQ_HEX_KEYS)
    with open(gbbq_path, "rb") as f:
        content = f.read()
    (count,) = struct.unpack_from("<I", content, 0)
    data_offset = 4
    keys = struct.unpack_from("<%dI" % (len(bin_keys) // 4), bin_keys, 0)
    k0 = keys[0]
    k44 = keys[0x44 // 4]
    k48 = keys[0x48 // 4:0x48 // 4 + 256]
    k448 = keys[0x448 // 4:0x448 // 4 + 256]
    k848 = keys[0x848 // 4:0x848 // 4 + 256]
    kC48 = keys[0xC48 // 4:0xC48 // 4 + 256]
    j_keys = [keys[j // 4] for j in range(0x40, 0, -4)]
    unpack_I = struct.Struct("<I").unpack_from
    unpack_rec = struct.Struct("<B7sIBffff").unpack_from
    pack_II = struct.Struct("<II").pack
    mask = 0xFFFFFFFF
    out = []
    for _ in range(count):
        clear = bytearray()
        for _blk in range(3):
            ebx, = unpack_I(content, data_offset)
            num = (k44 ^ ebx) & mask
            numold, = unpack_I(content, data_offset + 4)
            for jk in j_keys:
                eax = k448[(num & 0xff0000) >> 16]
                eax = (eax + k48[num >> 24]) & mask
                eax = (eax ^ k848[(num & 0xff00) >> 8]) & mask
                eax = (eax + kC48[num & 0xff]) & mask
                eax = (eax ^ jk) & mask
                ebx2 = num
                num = (numold ^ eax) & mask
                numold = ebx2
            numold = (numold ^ k0) & mask
            clear.extend(pack_II(numold, num))
            data_offset += 8
        clear.extend(content[data_offset:data_offset + 5])
        data_offset += 5
        v1, v2, v3, v4, v5, v6, v7, v8 = unpack_rec(clear, 0)
        out.append((int(v1), v2.rstrip(b"\x00").decode("utf-8"), int(v3), int(v4),
                    float(v5), float(v6), float(v7), float(v8)))
    return out


def load_xdxr(gbbq_path: str) -> Dict[str, List[Tuple[int, float, float, float, float]]]:
    """解密 gbbq，只取 category=1（除权除息），返回 {"market:code": [(date, 派息, 配股价, 送转, 配股)]}。
    数值口径均为「每 10 股」。带临时 pickle 缓存（按文件 size+mtime 失效）。"""
    st = os.stat(gbbq_path)
    stamp = (os.path.abspath(gbbq_path), st.st_size, st.st_mtime_ns)
    cache = os.path.join(tempfile.gettempdir(), 'kline_gbbq_events_dev_v1.pkl')
    try:
        with open(cache, 'rb') as f:
            old_stamp, events = pickle.load(f)
        if old_stamp == stamp:
            return events
    except Exception:
        pass

    events: Dict[str, List[Tuple[int, float, float, float, float]]] = {}
    for market, code, dt_int, category, a, b, c, d in read_gbbq_records(gbbq_path):
        if category != 1:
            continue
        events.setdefault(f"{market}:{code}", []).append((dt_int, a, b, c, d))
    for k in events:
        events[k].sort(key=lambda x: x[0])
    try:
        with open(cache, 'wb') as f:
            pickle.dump((stamp, events), f)
    except Exception:
        pass
    return events


def check_gbbq_freshness(events: Dict[str, list], warn_days: int = 10) -> int:
    """全市场「不晚于今天」的最新除权日距今超过 warn_days 天则告警；返回该日期。"""
    today = date.today()
    today_int = int(today.strftime('%Y%m%d'))
    latest = 0
    for evs in events.values():
        for e in evs:
            if latest < e[0] <= today_int:
                latest = e[0]
    if latest:
        try:
            gap = (today - datetime.strptime(str(latest), '%Y%m%d').date()).days
            if gap > warn_days:
                print(f"  [gbbq] ⚠️ 最新除权除息日 {latest} 距今 {gap} 天（>{warn_days}），"
                      f"gbbq 可能未及时更新")
        except ValueError:
            pass
    return latest


def affine_params(bars: List[tuple], events: list) -> List[Tuple[float, float]]:
    """
    逐事件仿射复权参数：返回每根 K 线的 (A, B)，前复权价 P' = P * A + B。
    单次除权：P' = (P - a/10 + c*q/10) / (1 + s/10 + q/10)，历史价依次套用其后的每一次除权。

    只应用「已生效」的除权事件（除权日 <= 最后一根 K 线日期）：gbbq 会提前收录已公告但尚未
    到除权日的事件，若提前应用，最新一根的前复权价就不再等于真实现价（前复权要求当前周期
    报价与 K 线显示价格一致）。
    """
    dates = [b[0] for b in bars]
    last_date = dates[-1] if dates else 0
    items = []
    for ev_date, fenhong, peigujia, songgu, peigu in events:
        if ev_date > last_date:
            continue
        pos = bisect.bisect_left(dates, ev_date) - 1
        if pos < 0:
            continue
        prev_close = bars[pos][4]
        if prev_close <= 0:
            continue
        s, q = songgu / 10.0, peigu / 10.0
        denom = 1.0 + s + q
        if denom <= 0:
            continue
        # 反向应用 P <- P / denom + (c*q - a/10) / denom
        items.append((ev_date, 1.0 / denom, (peigujia * q - fenhong / 10.0) / denom))
    items.sort(key=lambda x: x[0])

    n = len(bars)
    params: List[Tuple[float, float]] = [(1.0, 0.0)] * n
    A, B = 1.0, 0.0
    k = len(items) - 1
    for i in range(n - 1, -1, -1):
        while k >= 0 and items[k][0] > bars[i][0]:
            a, b = items[k][1], items[k][2]
            B = A * b + B
            A = A * a
            k -= 1
        params[i] = (A, B)
    return params


def derive_meta_type(category: str, subtype: str) -> str:
    """旧 App 的 meta.type 三分法兼容：沪深主板 / 沪深京指数 / 扩展行情指数；
    全市场新增的股票类型直接用子类名（创业板A股 / 科创板A股 / 北交所A股 / 沪市B股 / 深市B股）。"""
    if category == 'stock':
        return '沪深主板' if subtype in ('沪市主板A股', '深市主板A股') else subtype
    if category == 'index':
        if subtype in ('沪市/中证系列指数', '深市指数', '上证/通达信指数', '北交所指数'):
            return '沪深京指数'
        return '扩展行情指数'
    return subtype


# ============================================================================
# 名称来源（唯一）：腾讯批量行情接口 qt.gtimg.cn/q=…
#   · 只对「最近 NAME_NET_MAX_IDLE_DAYS 天内有交易」的候选拉取（过滤早已退市的旧代码）
#   · 每批 80 只、4 并发、失败退避重试 2 次；网络失败只少名称、不抛异常
#   · 仅存内存（不写 tnf/缓存/基线 meta；每次运行都从腾讯取最新简称）
# ============================================================================

TENCENT_QT_URL = 'http://qt.gtimg.cn/q='
NAME_NET_MAX_IDLE_DAYS = 60
NAME_BATCH_SIZE = 80
NAME_WORKERS = 4


def _parse_tencent_quote_names(text: str) -> Dict[Tuple[str, str], str]:
    """解析 qt.gtimg.cn 批量报价响应：v_sh600010="1~包钢股份~600010~..."。"""
    out: Dict[Tuple[str, str], str] = {}
    for line in text.split(';'):
        line = line.strip()
        if not line.startswith('v_'):
            continue
        m = re.match(r'v_([a-z]{2})(\d{6})="([^"]*)"', line)
        if not m:
            continue
        mkt, code, body = m.groups()
        p = body.split('~')
        name = p[1].strip() if len(p) > 1 else ''
        if name and name not in ('-', '--') and not name.isdigit():
            out[(mkt, code)] = name
    return out


def _fetch_tencent_names(codes: List[Tuple[str, str]], batch_size: int = NAME_BATCH_SIZE,
                         workers: int = NAME_WORKERS, timeout: int = 10,
                         retries: int = 2) -> Tuple[Dict[Tuple[str, str], str], dict]:
    """腾讯批量行情接口取名称：每批 80 只、4 线程并发、失败退避重试 2 次。
    返回 (names, {'batches', 'failed', 'elapsed'})；失败不抛异常，只是少返回。"""
    batches = [codes[i:i + batch_size] for i in range(0, len(codes), batch_size)]

    def do_batch(batch):
        last_err = None
        for attempt in range(retries + 1):
            try:
                url = TENCENT_QT_URL + ','.join(m + c for m, c in batch)
                req = urllib.request.Request(url, headers={'User-Agent': UA})
                with _NO_PROXY_OPENER.open(req, timeout=timeout) as resp:
                    raw = resp.read()
                return _parse_tencent_quote_names(raw.decode('gbk', 'ignore')), None
            except Exception as e:
                last_err = e
                time.sleep(0.4 * (attempt + 1))
        return {}, str(last_err)

    t0 = time.time()
    if len(batches) <= 1:
        outs = [do_batch(b) for b in batches]
    else:
        with concurrent.futures.ThreadPoolExecutor(max_workers=workers) as ex:
            outs = list(ex.map(do_batch, batches))
    result: Dict[Tuple[str, str], str] = {}
    failed = 0
    for names, err in outs:
        result.update(names)
        if err is not None:
            failed += 1
    return result, {'batches': len(batches), 'failed': failed,
                    'elapsed': time.time() - t0}


def collect_name_candidates(hsjday_dir: str) -> List[dict]:
    """按与 scan_hsjday_entries 相同的排除规则，收集所有需要名称的候选 .day。"""
    out: List[dict] = []
    for mkt in ('sh', 'sz', 'bj'):
        d = os.path.join(hsjday_dir, mkt, 'lday')
        if not os.path.isdir(d):
            continue
        for fn in os.listdir(d):
            if not fn.endswith('.day'):
                continue
            code = fn[2:-4] if fn.startswith(mkt) else fn[:-4]
            if len(code) != 6 or not code.isdigit():
                continue
            file_key = f"{mkt.upper()}#{code}"
            _cat, subtype = classify_day(mkt, code)
            if subtype in EXCLUDED_SUBTYPES or file_key in EXCLUDED_FILES:
                continue
            out.append({'mkt': mkt, 'code': code, 'path': os.path.join(d, fn)})
    return out


def _ymd_to_date(v: int):
    return datetime.strptime(str(v), '%Y%m%d').date()


def resolve_names(hsjday_dir: str, allow_network: bool = True,
                  latest_market_date: int = 0) -> Tuple[Dict[Tuple[str, str], str], dict]:
    """名称解析（唯一来源：腾讯批量行情接口）。

    · 只拉取「最近 NAME_NET_MAX_IDLE_DAYS 天内有交易」的候选（过滤早已退市的旧代码，
      避免把 540 只退市老代码带进库；当前活跃候选 3,747 只 / 47 批 / ~1s）；
    · 名称含「退市」或以「退」结尾的拒绝；空名/纯数字/- 拒绝；
    · 不做任何本地兜底（不读 tnf / 基线 meta / 缓存），网络失败只少名称不抛异常；
    · 除权除息日腾讯简称可能带 XD/XR/DR 前缀（如 XD贵州茅），与通达信本地 tnf 行为一致，
      次日刷新自动恢复。
    返回 ({ (mkt, code): name }, stats)。
    """
    stats = {'candidates': 0, 'active': 0, 'stale_skipped': 0, 'fetched': 0,
             'named': 0, 'rejected_delisted': 0, 'batches': 0, 'failed': 0, 'elapsed': 0.0}
    cands = collect_name_candidates(hsjday_dir)
    stats['candidates'] = len(cands)
    if not allow_network:
        print(f"[name] 名称来源仅腾讯批量接口；当前已禁用联网（--no-download），"
              f"无法解析名称（候选 {len(cands):,} 只）")
        return {}, stats

    latest = latest_market_date
    if not latest:
        latest, _ = scan_day_dir(hsjday_dir)
    latest_d = _ymd_to_date(latest) if latest else None

    todo = []
    for c in cands:
        try:
            with open(c['path'], 'rb') as f:
                f.seek(0, os.SEEK_END)
                sz = f.tell()
                if sz < 32:
                    continue
                f.seek(sz - 32)
                ld = struct.unpack_from('<I', f.read(32), 0)[0]
        except OSError:
            continue
        if latest_d is not None and ld > 0:
            try:
                idle = (latest_d - _ymd_to_date(ld)).days
            except ValueError:
                idle = 99999
            if idle > NAME_NET_MAX_IDLE_DAYS:
                stats['stale_skipped'] += 1
                continue
        c['last_date'] = ld
        todo.append(c)

    stats['active'] = len(todo)
    stats['fetched'] = len(todo)
    if not todo:
        print(f"[name] 腾讯名称：候选 {stats['candidates']:,} 只均为旧代码"
              f"（超 {NAME_NET_MAX_IDLE_DAYS} 天无交易），跳过联网")
        return {}, stats

    codes = [(c['mkt'], c['code']) for c in todo]
    got, fstats = _fetch_tencent_names(codes)
    stats['batches'] = fstats['batches']
    stats['failed'] = fstats['failed']
    stats['elapsed'] = fstats['elapsed']

    names: Dict[Tuple[str, str], str] = {}
    for c in todo:
        k = (c['mkt'], c['code'])
        nm = got.get(k, '')
        if not nm or nm.isdigit() or nm in ('-', '--'):
            continue
        if '退市' in nm or nm.endswith('退'):
            stats['rejected_delisted'] += 1
            continue
        names[k] = nm
    stats['named'] = len(names)
    print(f"[name] 腾讯名称：候选 {stats['candidates']:,}，活跃 {stats['active']:,}"
          f"（旧代码跳过 {stats['stale_skipped']:,}）→ 拉取 {stats['fetched']:,} 只，"
          f"命名 {stats['named']:,} 只（批次 {stats['batches']}，失败 {stats['failed']}，"
          f"退市/无效 {stats['rejected_delisted']}，用时 {stats['elapsed']:.2f}s）")
    return names, stats


def scan_hsjday_entries(hsjday_dir: str, names: Optional[Dict[Tuple[str, str], str]] = None
                        ) -> Tuple[List[dict], Dict[str, int], int]:
    """直接扫描 hsjday 解压目录（{sh,sz,bj}/lday/*.day）生成入库条目：
      file = 大写市场#代码（sh600010.day → SH#600010）；code = 6 位代码；
      category/subtype 按号段自动分类；type 由分类推导；name 取名称库。
      EXCLUDED_SUBTYPES 中的子类、以及名称库查不到（无名称/纯数字代码）的标的会被过滤掉
      （不删 .day，仅不入库）。
    返回 (entries, excluded_counts, total_files)。"""
    names = names or {}
    entries: List[dict] = []
    excluded: Dict[str, int] = {}
    total_files = 0
    for mkt in ('sh', 'sz', 'bj'):
        d = os.path.join(hsjday_dir, mkt, 'lday')
        if not os.path.isdir(d):
            continue
        for fn in os.listdir(d):
            if not fn.endswith('.day'):
                continue
            code = fn[2:-4] if fn.startswith(mkt) else fn[:-4]
            if len(code) != 6 or not code.isdigit():
                continue
            total_files += 1
            file_key = f"{mkt.upper()}#{code}"
            category, subtype = classify_day(mkt, code)
            if subtype in EXCLUDED_SUBTYPES:
                excluded[subtype] = excluded.get(subtype, 0) + 1
                continue
            if file_key in EXCLUDED_FILES:
                excluded['指定剔除'] = excluded.get('指定剔除', 0) + 1
                continue
            name = names.get((mkt, code), '')
            if not name or name == code or name.isdigit():
                # 没有名称（名称库里查不到，只能是纯代码）→ 不入库
                excluded['无名称(纯数字)'] = excluded.get('无名称(纯数字)', 0) + 1
                continue
            entries.append({
                'file': file_key,
                'code': code,
                'name': name,
                'type': derive_meta_type(category, subtype),
                'category': category,
                'subtype': subtype,
                'mkt': mkt,
                'path': os.path.join(d, fn),
            })
    entries.sort(key=lambda x: windows_sort_key(x['file']))
    return entries, excluded, total_files


class TDXDataGenerator:
    def __init__(self, db_path: Optional[str] = None, hsjday_dir: Optional[str] = None,
                 hsjday_zip: Optional[str] = None, gbbq_path: Optional[str] = None,
                 auto_download: bool = True,
                 force_download: bool = False, check_only: bool = False,
                 daily_db_path: Optional[str] = None, force_full: bool = False):
        self.db = db_path or DEFAULT_DB
        self.db_path = self.db
        self.daily_db_path = daily_db_path or os.path.join(
            os.path.dirname(os.path.abspath(self.db_path)), 'tdx_daily.db')
        self.hsjday_zip = hsjday_zip or DEFAULT_HSJDAY_ZIP
        self.hsjday_dir = hsjday_dir or (os.path.splitext(self.hsjday_zip)[0]
                                         if hsjday_zip else DEFAULT_HSJDAY_DIR)
        self.hsjday_latest_date = 0
        self.gbbq_path = gbbq_path
        self.auto_download = auto_download
        self.force_download = force_download
        self.check_only = check_only
        self.force_full = force_full
        self.date_cache: Dict[int, int] = {}
        self.skipped_files = {'空数据': [], '异常': []}
        self.stats: Dict[str, int] = {}
        self.run()

    def precompute_monday_cache_by_range(self):
        start_date = datetime(1990, 1, 1)
        # 多留 3 年余量：避免时钟/时区或数据日期略超前时 weekly 桶键 KeyError
        end_date = datetime.now() + timedelta(days=1100)
        current = start_date

        while current <= end_date:
            date_int = int(current.strftime('%Y%m%d'))
            if current.weekday() < 7:
                monday = current - timedelta(days=current.weekday())
                self.date_cache[date_int] = int(monday.strftime('%Y%m%d'))
            current += timedelta(days=1)

        print(f"✅ 日期映射表预计算完成，共 {len(self.date_cache)} 个交易日。")

    def period_key(self, date_int, period):
        """按周期将交易日 YYYYMMDD 归到对应的分组键"""
        s = str(date_int)
        year = int(s[:4])
        month = int(s[4:6])
        if period == 'weekly':
            return self.date_cache[date_int]      # 所在周的周一
        if period == 'monthly':
            return year * 100 + month             # YYYYMM
        if period == 'quarterly':
            return year * 10 + (month - 1) // 3 + 1  # YYYYQ, Q=1~4
        if period == 'yearly':
            return year                           # YYYY
        raise ValueError(f"未知周期: {period}")

    def _aggregate_rows(self, meta_id, bars, init_states):
        """周期聚合核心：bars = [(date, open, high, low, close, vol, amo), ...]
        返回 [daily_rows, weekly_rows, monthly_rows, quarterly_rows, yearly_rows]。
        周期 bar 的 date = 该周期首个交易日；open=首日开、high=max、low=min、close=末日收、vol/amo 累加。"""
        daily_rows = []
        periods = ['weekly', 'monthly', 'quarterly', 'yearly']
        state = {}
        for p in periods:
            last_key, groups = init_states.get(p, (None, {}))
            state[p] = [last_key, groups]

        for b in bars:
            row = [meta_id, b[0], b[1], b[2], b[3], b[4], b[5], b[6]]
            daily_rows.append(row)

            for p in periods:
                key = self.period_key(row[1], p)
                last_key, groups = state[p]
                if key != last_key:
                    groups[key] = row.copy()
                    state[p][0] = key
                else:
                    cur = groups[key]
                    cur[3] = max(cur[3], row[3])
                    cur[4] = min(cur[4], row[4])
                    cur[5] = row[5]
                    cur[6] += row[6]
                    cur[7] += row[7]

        return [
            daily_rows,
            list(state['weekly'][1].values()),
            list(state['monthly'][1].values()),
            list(state['quarterly'][1].values()),
            list(state['yearly'][1].values()),
        ]

    def handle_data(self, meta_id, content, init_states):
        """兼容旧接口：content 为通达信 txt 行（'YYYYMMDD;open;high;low;close;vol;amo'）。
        主库周期聚合口径的权威实现。"""
        bars = []
        for line in content:
            parts = line.split(';')
            parts[-1] = parts[-1].strip()
            bars.append((
                int(parts[0]),
                float(parts[1]),
                float(parts[2]),
                float(parts[3]),
                float(parts[4]),
                float(parts[5]) if parts[5] else None,
                float(parts[6]) if parts[6] else None,
            ))
        return self._aggregate_rows(meta_id, bars, init_states)

    def _create_schema(self, cursor):
        cursor.execute("""
            CREATE TABLE meta (
                id INTEGER PRIMARY KEY,
                file TEXT COLLATE BINARY UNIQUE,
                code TEXT,
                name TEXT,
                type TEXT,
                first_date INTEGER COLLATE BINARY,
                last_date INTEGER COLLATE BINARY,
                last_size INTEGER,
                category TEXT,
                subtype TEXT
            )
        """)
        # 不生成 daily 表：日线写入独立的 tdx_daily.db，仅在内存中用于聚合以下四张周期表
        for table in ('weekly', 'monthly', 'quarterly', 'yearly'):
            cursor.execute(f"""
                CREATE TABLE {table} (
                    meta_id INTEGER,
                    date INTEGER COLLATE BINARY,
                    open REAL,
                    high REAL,
                    low REAL,
                    close REAL,
                    vol REAL,
                    amo REAL,
                    PRIMARY KEY (meta_id, date),
                    FOREIGN KEY (meta_id) REFERENCES meta(id)
                )
            """)
        # 内部增量状态表：逐只保存复权事件指纹 / 原始历史指纹，用于下次运行判断是否需重算
        cursor.execute("""
            CREATE TABLE build_state (
                file TEXT PRIMARY KEY,
                meta_id INTEGER,
                eff_events_sig TEXT,
                raw_rows INTEGER,
                raw_prefix_sig TEXT,
                last_date INTEGER,
                updated_at INTEGER
            )
        """)

    def _create_daily_schema(self, cursor):
        """日线库（只有 daily 一张表）：前复权 OHLCV/AMO。"""
        cursor.execute("""
            CREATE TABLE daily (
                meta_id INTEGER,
                date INTEGER COLLATE BINARY,
                open REAL,
                high REAL,
                low REAL,
                close REAL,
                vol REAL,
                amo REAL,
                PRIMARY KEY (meta_id, date)
            )
        """)

    def _prepare_sources(self):
        """检查并准备 hsjday / gbbq 数据源，返回 (hsjday_dir, gbbq_path, gbbq_source)。"""
        hsj = ensure_hsjday(self.hsjday_zip, self.hsjday_dir, self.auto_download,
                            self.force_download, self.check_only)
        self.hsjday_latest_date = (hsj or {}).get('latest_date', 0) or 0
        if self.check_only:
            return None, None, None

        if self.gbbq_path:
            if not os.path.isfile(self.gbbq_path):
                raise SystemExit(f"[gbbq] 文件不存在: {self.gbbq_path}")
            gbb_info = {'path': self.gbbq_path, 'source': '指定路径'}
        else:
            gbb_info = ensure_gbbq(DEFAULT_GBBQ_ZIP, DEFAULT_GBBQ_EXTRACTED, LOCAL_TDX_GBBQ,
                                   self.auto_download, self.force_download)
        return self.hsjday_dir, gbb_info['path'], gbb_info['source']

    def run(self):
        t0 = time.time()
        print("=" * 72)
        print("通达信 hsjday + gbbq → 前复权 tdx.db（主库）+ tdx_daily.db（日线库）")
        print("=" * 72)

        _, gbbq_path, gbbq_source = self._prepare_sources()
        if self.check_only:
            if self.gbbq_path:
                print(f"\n[gbbq] 使用指定文件: {self.gbbq_path}")
            else:
                ensure_gbbq(DEFAULT_GBBQ_ZIP, DEFAULT_GBBQ_EXTRACTED, LOCAL_TDX_GBBQ,
                            auto_download=False, check_only=True)
            print("\n（--check-only：仅检查版本，未下载、未生成数据库）")
            return

        print(f"\n[gbbq] 解析除权除息表: {gbbq_path}（来源: {gbbq_source}）...", flush=True)
        t_g = time.time()
        events = load_xdxr(gbbq_path)
        print(f"  ✓ {len(events)} 只标的，用时 {time.time() - t_g:.1f}s")
        check_gbbq_freshness(events)

        names_map, _name_stats = resolve_names(
            self.hsjday_dir, allow_network=self.auto_download,
            latest_market_date=self.hsjday_latest_date)
        entries, excluded, total_files = scan_hsjday_entries(self.hsjday_dir, names_map)
        cat_summary: Dict[str, int] = {}
        for e in entries:
            cat_summary[e['category']] = cat_summary.get(e['category'], 0) + 1
        named = sum(1 for e in entries if e['name'] != e['code'])
        ex_desc = '、'.join(f"{k} {v:,}" for k, v in sorted(excluded.items())) or '无'
        print(f"\n[hsjday] 扫描解压目录: 共 {total_files:,} 个 .day；按排除规则过滤 "
              f"{sum(excluded.values()):,} 只（{ex_desc}）；入库候选 {len(entries):,} 只（"
              + " / ".join(f"{k} {v:,}" for k, v in sorted(cat_summary.items()))
              + f"）；名称库命中 {named:,} 只")
        if not entries:
            raise SystemExit('[db] hsjday 目录无任何 .day 标的')

        ok_inc, why_not = self._can_incremental()
        if self.force_full:
            print("\n[db] --rebuild：强制全量重建")
            self._build_database(entries, events)
        elif ok_inc:
            print(f"\n[db] 增量更新（基线：{os.path.abspath(self.db_path)} + "
                  f"{os.path.abspath(self.daily_db_path)}）")
            self._incremental_update(entries, events)
        else:
            print(f"\n[db] 未找到可用增量基线（{why_not}）→ 全量重建")
            self._build_database(entries, events)
        print(f"\n全部完成，总用时 {time.time() - t0:.1f}s")

    def _build_symbol_rows(self, meta_id: int, bars: List[tuple], evs: list, stock: bool):
        """计算单只标的的日线行（8 列）与四张周期表行。"""
        params = affine_params(bars, evs)
        daily_q = []
        daily_full = []
        for (d, o, h, l, c, amt, vol), (A, B) in zip(bars, params):
            v = int(vol)
            # 极少数巨量成交日（成交额/(量×价)>20），.day 以 1/100 存成交量，还原为股
            if stock and v and c > 0 and amt > 0 and amt / (v * c) > 20:
                v *= 100
            amo = round(amt, 2)
            qo = round(o * A + B, 2)
            qh = round(h * A + B, 2)
            ql = round(l * A + B, 2)
            qc = round(c * A + B, 2)
            daily_q.append((d, qo, qh, ql, qc, float(v), amo))
            daily_full.append((meta_id, d, qo, qh, ql, qc, float(v), amo))
        result = self._aggregate_rows(meta_id, daily_q, {})
        periods = {p: rows for p, rows in zip(
            ('weekly', 'monthly', 'quarterly', 'yearly'), result[1:])}
        return daily_full, periods

    def _can_incremental(self) -> Tuple[bool, str]:
        """检查是否存在可用的增量基线（主库无 daily 表且带 build_state，日线库存在且行数匹配）。"""
        db_path = os.path.abspath(self.db_path)
        daily_path = os.path.abspath(self.daily_db_path)
        if not os.path.isfile(db_path):
            return False, '主库不存在'
        if not os.path.isfile(daily_path):
            return False, '日线库不存在'
        try:
            c = sqlite3.connect('file:' + db_path.replace('\\', '/') + '?mode=ro', uri=True)
            try:
                tabs = {r[0] for r in c.execute(
                    "select name from sqlite_master where type='table'")}
                if 'daily' in tabs:
                    return False, '主库仍含旧 daily 表'
                need = {'meta', 'weekly', 'monthly', 'quarterly', 'yearly', 'build_state'}
                if not need.issubset(tabs):
                    return False, '主库缺少表: ' + ','.join(sorted(need - tabs))
                meta_count = c.execute('select count(*) from meta').fetchone()[0]
                state_count, state_rows = c.execute(
                    'select count(*), coalesce(sum(raw_rows),0) from build_state').fetchone()
            finally:
                c.close()
            if meta_count == 0 or state_count != meta_count:
                return False, (f'状态表与 meta 不一致'
                               f'（meta {meta_count:,} / state {state_count:,}）')
            d = sqlite3.connect('file:' + daily_path.replace('\\', '/') + '?mode=ro', uri=True)
            try:
                dtabs = {r[0] for r in d.execute(
                    "select name from sqlite_master where type='table'")}
                if 'daily' not in dtabs:
                    return False, '日线库缺少 daily 表'
                daily_count = d.execute('select count(*) from daily').fetchone()[0]
            finally:
                d.close()
            if daily_count != state_rows:
                return False, f'日线库行数 {daily_count:,} 与状态表 {state_rows:,} 不一致'
            return True, ''
        except Exception as e:
            return False, f'基线校验异常: {e}'

    def _update_periods_append(self, mc, meta_id: int, new_daily: List[tuple]) -> bool:
        """仅尾部追加新 bar（无新除权事件）时增量更新当期周/月/季/年 bar。
        new_daily: [(date, open, high, low, close, vol, amo), ...]（与前复权口径一致）。"""
        for p in ('weekly', 'monthly', 'quarterly', 'yearly'):
            last = mc.execute(
                f"SELECT date, open, high, low, close, vol, amo FROM {p} "
                f"WHERE meta_id=? ORDER BY date DESC LIMIT 1", (meta_id,)).fetchone()
            if last is None:
                return False
            last_date, last_open, last_high, last_low, last_close, last_vol, last_amo = last
            last_key = self.period_key(last_date, p)
            groups: List[Tuple[int, List[tuple]]] = []
            for b in new_daily:
                k = self.period_key(b[0], p)
                if groups and groups[-1][0] == k:
                    groups[-1][1].append(b)
                else:
                    groups.append((k, [b]))
            for k, bars in groups:
                if k == last_key:
                    hi = max([last_high] + [x[2] for x in bars])
                    lo = min([last_low] + [x[3] for x in bars])
                    close = bars[-1][4]
                    vol = last_vol + sum(x[5] for x in bars)
                    amo = last_amo + sum(x[6] for x in bars)
                    mc.execute(
                        f"UPDATE {p} SET high=?, low=?, close=?, vol=?, amo=? "
                        f"WHERE meta_id=? AND date=?",
                        (hi, lo, close, vol, amo, meta_id, last_date))
                    last_high, last_low, last_close, last_vol, last_amo = hi, lo, close, vol, amo
                elif k > last_key:
                    first = bars[0]
                    hi = max(x[2] for x in bars)
                    lo = min(x[3] for x in bars)
                    close = bars[-1][4]
                    vol = sum(x[5] for x in bars)
                    amo = sum(x[6] for x in bars)
                    mc.execute(
                        f"INSERT INTO {p} (meta_id, date, open, high, low, close, vol, amo) "
                        f"VALUES (?,?,?,?,?,?,?,?)",
                        (meta_id, first[0], first[1], hi, lo, close, vol, amo))
                    last_date, last_open, last_high, last_low, last_close, last_vol, last_amo = (
                        first[0], first[1], hi, lo, close, vol, amo)
                    last_key = k
                else:
                    return False
        return True

    def _incremental_update(self, entries: List[dict], events: Dict[str, list]):
        """基于旧主库 + 旧日线库的**原地增量更新**：
        ATTACH 日线库到主库连接，单事务（BEGIN IMMEDIATE ... COMMIT）原子提交，
        不复制整库；异常/中断自动回滚（回滚日志模式 DELETE）。
        每只标的先用两个指纹判定：复权事件是否变化 / 原始 .day 前缀是否被改写。"""
        self.precompute_monday_cache_by_range()
        db_path = os.path.abspath(self.db_path)
        daily_path = os.path.abspath(self.daily_db_path)

        t0 = time.time()
        conn = sqlite3.connect(db_path, timeout=15, isolation_level=None)
        mc = conn.cursor()
        dc = conn.cursor()
        in_tx = False
        try:
            conn.execute("PRAGMA busy_timeout=10000;")
            conn.execute("PRAGMA synchronous=NORMAL;")
            conn.execute("PRAGMA temp_store=MEMORY;")
            conn.execute("PRAGMA cache_size=-200000;")
            # 跨库单事务要求回滚日志模式（不能用 WAL）
            conn.execute("PRAGMA main.journal_mode=DELETE;")
            conn.execute("ATTACH DATABASE ? AS dly", (daily_path,))
            conn.execute("PRAGMA dly.journal_mode=DELETE;")
            conn.execute("BEGIN IMMEDIATE;")
            in_tx = True
            print(f"  开始原地事务增量更新（已锁定两库，{time.time() - t0:.1f}s）...", flush=True)

            old_meta = {r[1]: r for r in mc.execute(
                'SELECT id, file, code, name, type, first_date, last_date, last_size, '
                'category, subtype FROM main.meta')}
            old_state = {r[0]: r for r in mc.execute(
                'SELECT file, meta_id, eff_events_sig, raw_rows, raw_prefix_sig, last_date '
                'FROM main.build_state')}
            max_id = mc.execute('SELECT COALESCE(MAX(id), 0) FROM main.meta').fetchone()[0] or 0
            next_id = max_id + 1

            meta_sql = (
                "INSERT INTO main.meta (id, file, code, name, type, first_date, last_date, last_size, "
                "category, subtype) VALUES (?,?,?,?,?,?,?,?,?,?)")
            meta_update_sql = (
                "UPDATE main.meta SET code=?, name=?, type=?, first_date=?, last_date=?, "
                "last_size=?, category=?, subtype=? WHERE id=?")
            daily_sql = (
                "INSERT INTO dly.daily (meta_id, date, open, high, low, close, vol, amo) "
                "VALUES (?,?,?,?,?,?,?,?)")
            period_tables = ('weekly', 'monthly', 'quarterly', 'yearly')
            bar_sql = {t: f"INSERT INTO main.{t} (meta_id, date, open, high, low, close, vol, amo) "
                          f"VALUES (?,?,?,?,?,?,?,?)" for t in period_tables}
            state_sql = (
                "INSERT OR REPLACE INTO main.build_state "
                "(file, meta_id, eff_events_sig, raw_rows, raw_prefix_sig, last_date, updated_at) "
                "VALUES (?,?,?,?,?,?,?)")
            meta_fields_sql = (
                "UPDATE main.meta SET code=?, name=?, type=?, category=?, subtype=? WHERE id=?")

            unchanged = appended = rewritten = added = 0
            rows_daily = rows_period = 0
            total = len(entries)
            t_start = time.time()

            for idx, item in enumerate(entries, 1):
                if idx % 50 == 1 and _check_cancel():
                    raise RuntimeError("用户已取消")
                file = item['file']
                path = item['path']
                code = item['code']
                mkt = item['mkt']
                name = item['name']
                mtype = item['type']
                category = item['category']
                subtype = item['subtype']
                meta_row = old_meta.get(file)
                state = old_state.get(file)
                try:
                    with open(path, 'rb') as f:
                        buf = f.read()
                    n_new = len(buf) // 32
                    if n_new == 0:
                        self.skipped_files['空数据'].append(file)
                        continue
                    body = buf[:n_new * 32]
                    raw_size = len(buf)
                    last_date = _DAY_STRUCT.unpack_from(body, (n_new - 1) * 32)[0]
                    evs_all = sorted(events.get(f"{MARKET_ID[mkt]}:{code}", []),
                                     key=lambda x: x[0])
                    eff_events = [e for e in evs_all if e[0] <= last_date]
                    eff_sig = events_signature(eff_events)
                    stock = is_stock_code(mkt, code)

                    if meta_row is None:
                        action = 'new'
                        meta_id = next_id
                        next_id += 1
                    else:
                        meta_id = meta_row[0]
                        if state is None:
                            action = 'rewrite'
                        else:
                            old_rows, old_raw_sig = state[3], state[4]
                            if n_new < old_rows:
                                raw_status = 'rewrite'
                            else:
                                prefix_sig = hashlib.sha256(body[:old_rows * 32]).hexdigest()
                                if prefix_sig != old_raw_sig:
                                    raw_status = 'rewrite'
                                elif n_new == old_rows:
                                    raw_status = 'unchanged'
                                else:
                                    raw_status = 'append'
                            if eff_sig != state[2] or raw_status == 'rewrite':
                                action = 'rewrite'
                            elif raw_status == 'unchanged':
                                action = 'none'
                            else:
                                action = 'append'
                                # 二次校验日线库该只行数，防局部不一致
                                cnt = dc.execute(
                                    'SELECT COUNT(*) FROM dly.daily WHERE meta_id=?',
                                    (meta_id,)).fetchone()[0]
                                if cnt != old_rows:
                                    action = 'rewrite'
                except Exception as e:
                    self.skipped_files['异常'].append([file, str(e)[:100]])
                    print(f"\n  [异常] {file}: {e}")
                    continue

                # 无写入的判定：仅刷新 meta 名称/分类等元信息
                if action == 'none':
                    mc.execute(meta_fields_sql, (code, name, mtype, category, subtype, meta_id))
                    unchanged += 1
                    if idx % 500 == 0 or idx == total:
                        self._print_inc_progress(idx, total, t_start)
                    continue

                # 单只写操作放 SAVEPOINT，异常时回滚本只，不影响其他标的
                mc.execute('SAVEPOINT sym')
                try:
                    if action == 'append':
                        old_rows = state[3]
                        new_bars = decode_day_bytes(body[old_rows * 32:])
                        params = affine_params(new_bars, eff_events)
                        new_daily_q = []
                        new_daily_full = []
                        for (d, o, h, l, c, amt, vol), (A, B) in zip(new_bars, params):
                            v = int(vol)
                            if stock and v and c > 0 and amt > 0 and amt / (v * c) > 20:
                                v *= 100
                            amo = round(amt, 2)
                            qo = round(o * A + B, 2)
                            qh = round(h * A + B, 2)
                            ql = round(l * A + B, 2)
                            qc = round(c * A + B, 2)
                            new_daily_q.append((d, qo, qh, ql, qc, float(v), amo))
                            new_daily_full.append((meta_id, d, qo, qh, ql, qc, float(v), amo))
                        ok_periods = self._update_periods_append(mc, meta_id, new_daily_q)
                        if ok_periods:
                            dc.executemany(daily_sql, new_daily_full)
                            rows_daily += len(new_daily_full)
                            mc.execute(meta_update_sql,
                                       (code, name, mtype, meta_row[5], last_date, raw_size,
                                        category, subtype, meta_id))
                            mc.execute(state_sql, (file, meta_id, eff_sig, n_new,
                                                   hashlib.sha256(body).hexdigest(), last_date,
                                                   int(time.time())))
                            appended += 1
                        else:
                            # 周期表缺失末根等异常 → 该只退化为全量重算
                            action = 'rewrite'
                    if action in ('new', 'rewrite'):
                        bars = decode_day_bytes(body)
                        daily_full, periods = self._build_symbol_rows(
                            meta_id, bars, evs_all, stock)
                        if action == 'rewrite':
                            dc.execute('DELETE FROM dly.daily WHERE meta_id=?', (meta_id,))
                            for p in period_tables:
                                mc.execute(f'DELETE FROM main.{p} WHERE meta_id=?', (meta_id,))
                            mc.execute(meta_update_sql,
                                       (code, name, mtype, bars[0][0], bars[-1][0], raw_size,
                                        category, subtype, meta_id))
                            rewritten += 1
                        else:
                            mc.execute(meta_sql,
                                       (meta_id, file, code, name, mtype, bars[0][0],
                                        bars[-1][0], raw_size, category, subtype))
                            added += 1
                        dc.executemany(daily_sql, daily_full)
                        rows_daily += len(daily_full)
                        for tbl, rows in periods.items():
                            if rows:
                                mc.executemany(bar_sql[tbl], rows)
                                rows_period += len(rows)
                        mc.execute(state_sql, (file, meta_id, eff_sig, n_new,
                                               hashlib.sha256(body).hexdigest(), last_date,
                                               int(time.time())))
                    mc.execute('RELEASE sym')
                except Exception:
                    mc.execute('ROLLBACK TO sym')
                    mc.execute('RELEASE sym')
                    raise

                if idx % 500 == 0 or idx == total:
                    self._print_inc_progress(idx, total, t_start)

            t_commit = time.time()
            conn.execute('COMMIT;')
            in_tx = False
            print(f"\n  已提交（判定+写入 {t_commit - t_start:.1f}s，提交 {time.time() - t_commit:.1f}s）",
                  flush=True)
        except Exception as e:
            if in_tx:
                try:
                    conn.execute('ROLLBACK;')
                except Exception:
                    pass
            msg = str(e)
            if 'locked' in msg.lower() or 'busy' in msg.lower():
                raise SystemExit(
                    f"[db] 数据库被其他程序占用（如 DB Browser 正在打开 tdx.db），"
                    f"请关闭后重试；本次增量已回滚: {e}")
            raise
        finally:
            try:
                conn.execute('DETACH DATABASE dly')
            except Exception:
                pass
            conn.close()

        cost = time.time() - t0
        print(f"\n\n✅ 增量更新完成（{cost:.1f}s，原地事务，无整库复制）")
        print(f"   不变 {unchanged:,} 只 | 仅追加 {appended:,} 只 | 全量重算 {rewritten:,} 只 | "
              f"新增 {added:,} 只 | 跳过 {sum(len(v) for v in self.skipped_files.values())} 只")
        print(f"   日线写入 {rows_daily:,} 行 | 主库周期行写入 {rows_period:,} 行")
        print(f"   主库:   {db_path}（{os.path.getsize(db_path) / 1024 / 1024:.1f} MB）")
        print(f"   日线库: {daily_path}（{os.path.getsize(daily_path) / 1024 / 1024:.1f} MB）")
        if self.skipped_files['异常']:
            for item in self.skipped_files['异常'][:10]:
                print(f"     异常: {item}")

    @staticmethod
    def _print_inc_progress(idx: int, total: int, t_start: float):
        cost = time.time() - t_start
        print(f"\r  进度: {idx}/{total} ({idx / total * 100:.1f}%) 用时 {cost:.0f}s",
              end='', flush=True)

    def _build_database(self, mapped: List[dict], events: Dict[str, list]):
        self.precompute_monday_cache_by_range()
        db_path = os.path.abspath(self.db_path)
        daily_path = os.path.abspath(self.daily_db_path)
        os.makedirs(os.path.dirname(db_path), exist_ok=True)
        os.makedirs(os.path.dirname(daily_path), exist_ok=True)
        tmp = db_path + '.building'
        tmp_daily = daily_path + '.building'
        for p in (tmp, tmp_daily):
            for suf in ('', '-wal', '-shm', '-journal'):
                if os.path.exists(p + suf):
                    os.remove(p + suf)

        print(f"\n[db] 全量重建 → 主库 {db_path} + 日线库 {daily_path}", flush=True)
        t0 = time.time()
        conn = sqlite3.connect(tmp)
        dconn = sqlite3.connect(tmp_daily)
        for c in (conn, dconn):
            # 全新临时库：关 journal/sync 换写入速度；构建成功后再原子替换正式库
            c.execute("PRAGMA journal_mode=OFF;")
            c.execute("PRAGMA synchronous=OFF;")
            c.execute("PRAGMA temp_store=MEMORY;")
            c.execute("PRAGMA cache_size=-200000;")
        cur = conn.cursor()
        dcur = dconn.cursor()
        self._create_schema(cur)
        self._create_daily_schema(dcur)
        cur.execute("BEGIN;")
        dcur.execute("BEGIN;")

        meta_sql = ("INSERT INTO meta (id, file, code, name, type, first_date, last_date, last_size, "
                    "category, subtype) VALUES (?,?,?,?,?,?,?,?,?,?)")
        daily_sql = ("INSERT INTO daily (meta_id, date, open, high, low, close, vol, amo) "
                     "VALUES (?,?,?,?,?,?,?,?)")
        state_sql = ("INSERT OR REPLACE INTO build_state "
                     "(file, meta_id, eff_events_sig, raw_rows, raw_prefix_sig, last_date, updated_at) "
                     "VALUES (?,?,?,?,?,?,?)")
        cat_counts: Dict[str, int] = {}
        sub_counts: Dict[Tuple[str, str], int] = {}
        period_tables = ('weekly', 'monthly', 'quarterly', 'yearly')
        bar_sql = {t: f"INSERT INTO {t} (meta_id, date, open, high, low, close, vol, amo) "
                      f"VALUES (?,?,?,?,?,?,?,?)" for t in period_tables}
        stats = {t: 0 for t in ('daily',) + period_tables}
        meta_id = 0
        total = len(mapped)
        min_date = 0
        max_date = 0
        t_start = time.time()

        for idx, item in enumerate(mapped, 1):
            if idx % 50 == 1 and _check_cancel():
                raise RuntimeError("用户已取消")
            file = item['file']
            try:
                bars, raw_sig, raw_size = read_day_with_sig(item['path'])
                if not bars:
                    self.skipped_files['空数据'].append(file)
                    continue
                evs = sorted(events.get(f"{MARKET_ID[item['mkt']]}:{item['code']}", []),
                             key=lambda x: x[0])
                stock = is_stock_code(item['mkt'], item['code'])
                meta_id += 1
                daily_full, periods = self._build_symbol_rows(meta_id, bars, evs, stock)
                category, subtype = item['category'], item['subtype']
                cat_counts[category] = cat_counts.get(category, 0) + 1
                sub_counts[(category, subtype)] = sub_counts.get((category, subtype), 0) + 1
                cur.execute(meta_sql, (meta_id, file, item['code'], item['name'], item['type'],
                                       bars[0][0], bars[-1][0], raw_size, category, subtype))
                dcur.executemany(daily_sql, daily_full)
                stats['daily'] += len(daily_full)
                for tbl in period_tables:
                    rows = periods.get(tbl) or []
                    if rows:
                        cur.executemany(bar_sql[tbl], rows)
                        stats[tbl] += len(rows)
                eff_sig = events_signature([e for e in evs if e[0] <= bars[-1][0]])
                cur.execute(state_sql, (file, meta_id, eff_sig, len(bars), raw_sig,
                                        bars[-1][0], int(time.time())))
                if not min_date or bars[0][0] < min_date:
                    min_date = bars[0][0]
                if bars[-1][0] > max_date:
                    max_date = bars[-1][0]
            except Exception as e:
                self.skipped_files['异常'].append([file, str(e)[:100]])
                print(f"\n  [异常] {file}: {e}")
                continue

            if idx % 100 == 0 or idx == total:
                cost = time.time() - t_start
                print(f"\r  进度: {idx}/{total} ({idx / total * 100:.1f}%) "
                      f"meta={meta_id} 已写入 {sum(stats.values()):,} 行 用时 {cost:.0f}s",
                      end='', flush=True)

        if meta_id == 0:
            conn.close()
            dconn.close()
            os.remove(tmp)
            os.remove(tmp_daily)
            raise SystemExit('[db] 没有可用标的，构建中止')

        conn.commit()
        dconn.commit()
        conn.close()
        dconn.close()

        # 替换两个正式库（清掉旧 WAL/SHM，避免与新库错配；被占用时原地覆盖兜底）
        for base in (db_path, daily_path):
            for suf in ('-wal', '-shm'):
                p = base + suf
                if os.path.exists(p):
                    try:
                        os.remove(p)
                    except PermissionError:
                        pass
        replace_db_file(tmp, db_path)
        replace_db_file(tmp_daily, daily_path)

        self.stats = stats
        cost = time.time() - t0
        size = os.path.getsize(db_path)
        size_d = os.path.getsize(daily_path)
        print(f"\n\n✅ 生成完成（主库 + 日线库）")
        print(f"   主库:   {db_path}（{size / 1024 / 1024:.1f} MB）")
        print(f"   日线库: {daily_path}（{size_d / 1024 / 1024:.1f} MB）")
        print(f"   meta {meta_id} 只 | " + " | ".join(f"{k} {v:,}" for k, v in stats.items()))
        print(f"   分类: " + " | ".join(f"{k} {v:,}" for k, v in sorted(cat_counts.items()))
              + "  ｜ 子类: " + "、".join(f"{s}×{n}" for (_c, s), n in sorted(sub_counts.items())))
        print(f"   日期范围 {min_date} ~ {max_date} | 建库耗时 {cost:.1f}s")
        skip_total = sum(len(v) for v in self.skipped_files.values())
        if skip_total:
            print(f"   跳过 {skip_total} 只："
                  f"空数据 {len(self.skipped_files['空数据'])}、"
                  f"异常 {len(self.skipped_files['异常'])}")
            for item in self.skipped_files['异常'][:10]:
                print(f"     异常: {item}")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(
        description='通达信 hsjday + gbbq → 前复权 tdx.db（周期）+ tdx_daily.db（日线）；'
                    '默认自动增量更新，无基线时全量重建')
    parser.add_argument('--db', default=None,
                        help='主库路径（不含 daily 表；默认 %s）' % DEFAULT_DB)
    parser.add_argument('--daily-db', dest='daily_db', default=None,
                        help='日线库路径（只有 daily 表；默认与主库同目录的 tdx_daily.db）')
    parser.add_argument('--hsjday-dir', dest='hsjday_dir', default=None,
                        help='hsjday 解压目录（默认 %s）' % DEFAULT_HSJDAY_DIR)
    parser.add_argument('--hsjday-zip', dest='hsjday_zip', default=None,
                        help='hsjday.zip 路径（默认 %s）' % DEFAULT_HSJDAY_ZIP)
    parser.add_argument('--gbbq', default=None,
                        help='指定 gbbq 文件（默认自动获取官方 gbbq.zip，失败回退本机通达信）')
    parser.add_argument('--check-only', dest='check_only', action='store_true',
                        help='只检查本地/远端的 hsjday、gbbq 是否最新，不下载不建库')
    parser.add_argument('--no-download', dest='no_download', action='store_true',
                        help='不联网下载，仅使用本地已有的 hsjday / gbbq')
    parser.add_argument('--force-download', dest='force_download', action='store_true',
                        help='强制重新下载 hsjday.zip / gbbq.zip')
    parser.add_argument('--rebuild', action='store_true',
                        help='强制全量重建（忽略增量基线，重写主库 + 日线库）')
    # 兼容旧命令行（已无效果）
    parser.add_argument('--prev-dir', dest='prev_dir', default=None, help=argparse.SUPPRESS)
    parser.add_argument('--txt-compare', dest='txt_compare', default=None, help=argparse.SUPPRESS)
    args = parser.parse_args()
    if args.prev_dir or args.txt_compare:
        print("提示: --prev-dir / --txt-compare 已废弃并被忽略")

    print(f"\n开始时间: {time.strftime('%Y.%m.%d   %H:%M:%S')}")
    time0 = time.time()
    TDXDataGenerator(
        db_path=args.db,
        daily_db_path=args.daily_db,
        hsjday_dir=args.hsjday_dir,
        hsjday_zip=args.hsjday_zip,
        gbbq_path=args.gbbq,
        auto_download=not args.no_download,
        force_download=args.force_download,
        check_only=args.check_only,
        force_full=args.rebuild,
    )
    time1 = time.time()
    print(f"结束时间: {time.strftime('%Y.%m.%d   %H:%M:%S')}")

    _ = round((time1 - time0), 4)
    if int(_ // 60):
        print(f'run time:{int(_ // 60)}分{int(_ % 60)}秒')
    else:
        print(f'run time:{int(_ % 60)}秒')
