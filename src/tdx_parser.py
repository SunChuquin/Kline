# -*- coding: utf-8 -*-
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
import platform
import re
import shutil
import sqlite3
import struct
import subprocess
import sys
import tempfile
import time
import urllib.parse
import urllib.request
import zipfile
from datetime import datetime, date, timedelta
from typing import List, Dict, Any, Optional, Tuple


# 强制以 UTF-8 输出/读取，避免 Windows 控制台中文乱码
if hasattr(sys.stdout, 'reconfigure'):
    sys.stdout.reconfigure(encoding='utf-8')
    sys.stdin.reconfigure(encoding='utf-8')

SRC_DIR = os.path.dirname(os.path.abspath(__file__))

if platform.system() == 'Windows':
    # 与旧版 tdx_parser 默认路径保持兼容（旧版从 src 运行时的 ../../../../tdx.db）
    DEFAULT_DB = os.path.abspath(os.path.join(SRC_DIR, '..', '..', '..', '..', 'tdx.db'))
    LOCAL_TDX_DIR = r'C:\new_tdx64'
else:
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
    return shutil.which('curl.exe') or shutil.which('curl')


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
    """远端 hsjday 版本信息：_hsjdayinfo.js（更新日期）+ HEAD hsjday.zip（ETag/Last-Modified/大小）。"""
    info: Dict[str, Any] = {'url': HSJDAY_ZIP_URL}
    js = _http_get_text(f'{HSJDAY_INFO_URL}?t={int(time.time()) // 10}')
    if js:
        mt = re.search(r'HSJDAY_SOFT_TIME\s*=\s*"([^"]+)"', js)
        ms = re.search(r'HSJDAY_SOFT_SIZE\s*=\s*"([^"]+)"', js)
        if mt:
            info['soft_time'] = mt.group(1)
        if ms:
            info['soft_size'] = ms.group(1)
    head = _http_head(HSJDAY_ZIP_URL)
    if head:
        info.update({k: v for k, v in head.items() if v is not None})
    if 'soft_time' not in info and info.get('last_modified'):
        try:
            dt = email.utils.parsedate_to_datetime(info['last_modified']) + timedelta(hours=8)
            info['soft_time'] = dt.strftime('%Y-%m-%d %H:%M:%S')
        except Exception:
            pass
    if info.get('soft_time'):
        info['date'] = _ymd_from_text(info['soft_time'])
    if not any(info.get(k) for k in ('etag', 'last_modified', 'soft_time', 'content_length')):
        return None
    return info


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


def load_xdxr(gbbq_path: str) -> Dict[str, List[Tuple[int, float, float, float, float]]]:
    """解密 gbbq，只取 category=1（除权除息），返回 {"market:code": [(date, 派息, 配股价, 送转, 配股)]}。
    数值口径均为「每 10 股」。带临时 pickle 缓存（按文件 size+mtime 失效）。"""
    from pytdx.reader.gbbq_reader import GbbqReader

    st = os.stat(gbbq_path)
    stamp = (os.path.abspath(gbbq_path), st.st_size, st.st_mtime_ns)
    cache = os.path.join(tempfile.gettempdir(), 'kline_gbbq_events_v1.pkl')
    try:
        with open(cache, 'rb') as f:
            old_stamp, events = pickle.load(f)
        if old_stamp == stamp:
            return events
    except Exception:
        pass

    df = GbbqReader().get_df(gbbq_path)
    # pytdx 返回列按位置命名：market/code/date/category/a/b/c/d
    df.columns = ['market', 'code', 'date', 'category', 'a', 'b', 'c', 'd']
    df = df[df['category'] == 1]

    events: Dict[str, List[Tuple[int, float, float, float, float]]] = {}
    for (market, code), sub in df.groupby(['market', 'code']):
        evs = [(int(r.date), float(r.a), float(r.b), float(r.c), float(r.d))
               for r in sub.itertuples(index=False)]
        events[f"{int(market)}:{code}"] = sorted(evs, key=lambda x: x[0])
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

TENCENT_QT_URL = 'https://qt.gtimg.cn/q='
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
        周期 bar 的 date = 该周期**最后一个交易日**（通达信口径：周线取周内最后交易日/通常周五，
        月/季/年取期末最后交易日）；open=首日开、high=max、low=min、close=末日收、vol/amo 累加。"""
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
                    # 通达信口径：周期 bar 的日期取该周期最后一个交易日
                    if row[1] > cur[1]:
                        cur[1] = row[1]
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
                    # 通达信口径：周期 bar 日期推进到该周期最后一个交易日
                    new_date = max(last_date, bars[-1][0])
                    mc.execute(
                        f"UPDATE {p} SET date=?, high=?, low=?, close=?, vol=?, amo=? "
                        f"WHERE meta_id=? AND date=?",
                        (new_date, hi, lo, close, vol, amo, meta_id, last_date))
                    last_date = new_date
                    last_high, last_low, last_close, last_vol, last_amo = hi, lo, close, vol, amo
                elif k > last_key:
                    first = bars[0]
                    hi = max(x[2] for x in bars)
                    lo = min(x[3] for x in bars)
                    close = bars[-1][4]
                    vol = sum(x[5] for x in bars)
                    amo = sum(x[6] for x in bars)
                    # 新周期 bar 日期同样取该周期最后一个交易日
                    end_date = bars[-1][0]
                    mc.execute(
                        f"INSERT INTO {p} (meta_id, date, open, high, low, close, vol, amo) "
                        f"VALUES (?,?,?,?,?,?,?,?)",
                        (meta_id, end_date, first[1], hi, lo, close, vol, amo))
                    last_date, last_open, last_high, last_low, last_close, last_vol, last_amo = (
                        end_date, first[1], hi, lo, close, vol, amo)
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
