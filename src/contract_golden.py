# -*- coding: utf-8 -*-
"""
contract_golden.py —— PC 侧契约 golden 生成器（纯标准库 · 无网络 · 无随机 · 输出确定）

用途
----
指标模板解析口径在 PC Python 与 App Swift 各有一份实现。
本脚本复用 PC 侧既有实现产出确定性 golden JSON，供 Swift 单元测试断言同值。
输出（UTF-8、indent=2、ensure_ascii=False、键序固定）：

    KlineTests/Fixtures/indicator_templates.json

用法
----
    cd <仓库根目录>
    python src/contract_golden.py        # Windows 环境（无 python3 命令）

重新生成时机
------------
指标模板解析（check_indicators.py parse_tdx、SystemIndicatorStore.parse）口径改动后重跑本脚本，
并连同对应 Swift 断言一起评审提交。

indicator_templates.json 与被测 Swift 函数
------------------------------------------
  → SystemIndicatorStore.parse(content:id:)
    KIND= 缺失（本 corpus 全部如此）或 KIND=TECH → accepted；出现 KIND= 且取值非
    TECH（SELECT/TRADE/未知）→ rejected。formulaTemplate 与 Swift 一致为 '\n' join 串。

确定性
------
无 random、无网络，连续运行两次输出字节级一致。
"""

import glob
import json
import os
import sys

REPO_ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SRC_DIR = os.path.join(REPO_ROOT, "src")
OUT_DIR = os.path.join(REPO_ROOT, "KlineTests", "Fixtures")

sys.path.insert(0, SRC_DIR)
sys.path.insert(0, REPO_ROOT)

import check_indicators                  # noqa: E402  复用：parse_tdx


def write_json(name, payload):
    path = os.path.join(OUT_DIR, name)
    text = json.dumps(payload, ensure_ascii=False, indent=2) + "\n"
    with open(path, "w", encoding="utf-8", newline="\n") as fh:
        fh.write(text)
    return path


# ---------------------------------------------------------------------------
# indicator_templates.json —— 指标模板解析 golden
# 复用：check_indicators.parse_tdx（与 SystemIndicatorStore.parse 同规则）
# ---------------------------------------------------------------------------

def build_indicator_templates():
    folder = os.path.join(REPO_ROOT, "Kline", "Indicators")
    templates = []
    for path in sorted(glob.glob(os.path.join(folder, "*.tdx"))):
        fid = os.path.splitext(os.path.basename(path))[0]
        with open(path, "r", encoding="utf-8-sig") as fh:
            content = fh.read()
        name, scope, group, template = check_indicators.parse_tdx(content, fid)
        kind = None
        for raw in content.splitlines():
            line = raw.strip()
            if line.startswith("KIND="):
                kind = line[5:].strip().upper()
                break
        # SystemIndicatorStore.parse(:65-73)：KIND 缺失 → 通过；KIND=TECH → 通过；其余 → 拒载
        expected = "accepted" if (kind is None or kind == "TECH") else "rejected"
        templates.append({
            "fileName": os.path.basename(path),
            "kind": kind,
            "name": name,
            "scope": scope,
            "group": group,
            "formulaTemplate": "\n".join(template),
            "swiftExpected": expected,
        })
    return {
        "notes": "指标模板解析契约。name/scope/group/formulaTemplate 由 check_indicators.parse_tdx"
                 "（与 SystemIndicatorStore.parse 同规则）计算：SCOPE=MAIN/主图 → main 否则 sub；"
                 "formulaTemplate 为 FORMULA: 后各行以 '\\n' join（与 Swift formulaTemplate 一致）。"
                 "kind 从内容中提取 KIND= 行（本 corpus 全部缺失 → null）。swiftExpected：KIND 缺失或"
                 " TECH → accepted；出现 KIND= 且非 TECH → rejected（头部预扫描，含未知取值）。",
        "templates": templates,
    }


# ---------------------------------------------------------------------------

def main():
    os.makedirs(OUT_DIR, exist_ok=True)
    ind = build_indicator_templates()
    write_json("indicator_templates.json", ind)
    print("✅ %-28s %7d bytes" % ("indicator_templates.json",
                                    os.path.getsize(os.path.join(OUT_DIR, "indicator_templates.json"))))
    print("   指标模板 %d 份" % len(ind["templates"]))


if __name__ == "__main__":
    main()
