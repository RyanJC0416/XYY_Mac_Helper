#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
XYY_Mac_Helper — 技能数值表（Global_法宝战斗_技能.xlsx · 伤害页）本地调参台后端服务。
纯 Python 3.9+ 标准库实现（零第三方依赖）：
  - 只读解析 技能主表 / 伤害 / 数值参数，精确复现 Excel 公式并输出人话诊断（含普攻隐性撞上限等）；
  - 纯字符串级 OOXML 手术写盘（严禁 ElementTree.tostring / openpyxl 保存），支持调参、复制新增段、
    蓄力拆独立段、安全调行序、一键补漏公式与扩容 12:1000；
  - 写盘前四道安全门禁：Excel 锁检测 / sha256 防并发覆盖 / p4 fstat 防旧版覆盖 / 写前自动备份 + 临时文件严格 OOXML 自检；
  - 一键调用包内 xyy_exporter.py 执行小表导出与 BinCmd 校验（永不执行 p4 submit）。
"""
from __future__ import annotations

import argparse
import hashlib
import json
import math
import os
import re
import secrets
import shutil
import subprocess
import sys
import tempfile
import threading
import time
import urllib.parse
import zipfile
import xml.etree.ElementTree as ET
from datetime import datetime
from decimal import Decimal, ROUND_HALF_UP
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from typing import Any

M = "{http://schemas.openxmlformats.org/spreadsheetml/2006/main}"
NS = {"m": "http://schemas.openxmlformats.org/spreadsheetml/2006/main"}

REL_BIG_XLSX = "client/dev/design/original_excel/法宝战斗/Global_法宝战斗_技能.xlsx"
REL_SMALL_DMG = "client/dev/design/excel/法宝战斗/法宝战斗_技能/Global_伤害_ResSpellDmg.xlsx"

STRING_INPUT_COLS = {"C", "AM", "AN", "AO", "AR"}
NUMERIC_INPUT_COLS = {"A", "AL", "AP", "AQ", "AS", "AT", "AU", "AV", "AW", "AX", "AY", "AH", "AI", "AJ", "AK"}
EDITABLE_COLS = STRING_INPUT_COLS | NUMERIC_INPUT_COLS - {"A"}
FORMULA_COLS_22 = [
    "B", "D", "G", "Q", "AD", "AE",
    "AZ", "BA", "BB", "BC", "BD", "BE", "BF", "BG", "BH", "BI", "BJ", "BK", "BL", "BM", "BN", "BO",
]
CORE_FORMULA_COLS = [
    "B", "AZ", "BA", "BB", "BC", "BD", "BE", "BF", "BG", "BH", "BI", "BJ", "BK", "BL", "BM", "BN", "BO",
]
GQ_FORMULA_COLS = ["G", "Q", "AD", "AE"]


def col_to_num(col: str) -> int:
    n = 0
    for ch in col:
        n = n * 26 + (ord(ch) - 64)
    return n


def xl_round(val: float, digits: int = 0) -> float:
    d = Decimal(repr(float(val)))
    q = Decimal("1") if digits == 0 else Decimal("1." + "0" * digits)
    return float(d.quantize(q, rounding=ROUND_HALF_UP))


def fmt_num(val: Any) -> str:
    if isinstance(val, bool):
        return "1" if val else "0"
    if isinstance(val, int):
        return str(val)
    fv = float(val)
    if abs(fv - round(fv)) < 1e-12 and abs(fv) < 1e15:
        return str(int(round(fv)))
    return repr(fv)


def xml_esc(s: str) -> str:
    return s.replace("&", "&amp;").replace("<", "&lt;").replace(">", "&gt;").replace('"', "&quot;")


def xml_esc_text(s: str) -> str:
    return s.replace("&", "&amp;").replace("<", "&lt;").replace(">", "&gt;")


def to_float(v: Any, default: float = 0.0) -> float:
    if v is None or v == "":
        return default
    try:
        return float(v)
    except Exception:
        return default


def norm_al_key(v: Any) -> str:
    if v is None or v == "":
        return ""
    try:
        f = float(v)
        if f == int(f):
            return str(int(f))
        return str(f)
    except Exception:
        return str(v).strip()


def sha256_file(path: str) -> str:
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(65536), b""):
            h.update(chunk)
    return h.hexdigest()


# =============================================================================
# OOXML 严格校验器（内置零依赖版，与 check_excel_ooxml.py 核心规则对齐）
# =============================================================================

def validate_xlsx_ooxml(path: str, is_small: bool = False) -> list[str]:
    errors: list[str] = []
    if not os.path.exists(path):
        return [f"FILE_NOT_FOUND: {path}"]
    try:
        with zipfile.ZipFile(path, "r") as zf:
            bad_zip = zf.testzip()
            if bad_zip is not None:
                errors.append(f"CORRUPT_ZIP_ENTRY: {bad_zip}")
            names = zf.namelist()
            if "[Content_Types].xml" not in names:
                errors.append("MISSING_PART: [Content_Types].xml")
            else:
                ct = zf.read("[Content_Types].xml").decode("utf-8", errors="replace")
                if "openxmlformats-officedocument.sharedStrings+xml" in ct:
                    errors.append("BAD_CONTENT_TYPE: sharedStrings 缺少 spreadsheetml.")

            for n in names:
                if not (n.endswith(".xml") or n.endswith(".rels")):
                    continue
                raw = zf.read(n).decode("utf-8", errors="replace")
                try:
                    ET.fromstring(raw)
                except Exception as exc:
                    errors.append(f"XML_PARSE_ERR({n}): {exc}")
                    continue
                ns_auto = re.findall(r"xmlns:(ns\d+)=", raw)
                if ns_auto:
                    errors.append(f"ET_AUTO_NS({n}): {sorted(set(ns_auto))}")
                m = re.search(r'mc:Ignorable="([^"]+)"', raw)
                if m:
                    for prefix in m.group(1).split():
                        if f"xmlns:{prefix}=" not in raw:
                            errors.append(f"UNDECLARED_MC_IGNORABLE({n}): {prefix}")

            si_cnt = None
            sst_count_attr = None
            if "xl/sharedStrings.xml" in names:
                sst = ET.fromstring(zf.read("xl/sharedStrings.xml"))
                si_cnt = len(sst.findall("m:si", NS))
                u_attr = sst.attrib.get("uniqueCount")
                sst_count_attr = sst.attrib.get("count")
                if u_attr is not None and int(u_attr) != si_cnt:
                    errors.append(f"SST_UNIQUE_MISMATCH: attr={u_attr} actual={si_cnt}")

            total_s_refs = 0
            formula_cnt = 0
            for n in names:
                if not (n.startswith("xl/worksheets/sheet") and n.endswith(".xml")):
                    continue
                sh = ET.fromstring(zf.read(n))
                prev_r = 0
                masters: dict[str, tuple[str, int, int]] = {}
                slaves: list[tuple[int, str, str]] = []
                for row in sh.findall(".//m:sheetData/m:row", NS):
                    rn = int(row.attrib.get("r", "0"))
                    if rn <= prev_r:
                        errors.append(f"ROW_ORDER({n}): {prev_r} -> {rn}")
                    prev_r = rn
                    prev_c = 0
                    for c in row.findall("m:c", NS):
                        ref = c.attrib.get("r", "")
                        m_ref = re.match(r"^([A-Z]+)(\d+)$", ref)
                        if not m_ref or int(m_ref.group(2)) != rn:
                            errors.append(f"BAD_CELL_REF({n}): row={rn} ref={ref}")
                        else:
                            col_s = m_ref.group(1)
                            cnum = col_to_num(col_s)
                            if cnum <= prev_c:
                                errors.append(f"COL_ORDER({n}): row={rn} ref={ref}")
                            prev_c = cnum
                        if c.attrib.get("t") == "s":
                            total_s_refs += 1
                            v = c.find("m:v", NS)
                            if si_cnt is None or v is None or v.text is None:
                                errors.append(f"SST_EMPTY({n} {ref})")
                            else:
                                idx = int(v.text)
                                if not (0 <= idx < si_cnt):
                                    errors.append(f"SST_OOB({n} {ref}): {idx} >= {si_cnt}")
                        f_el = c.find("m:f", NS)
                        if f_el is not None:
                            formula_cnt += 1
                            if f_el.attrib.get("t") == "shared" and "si" in f_el.attrib:
                                si_id = f_el.attrib["si"]
                                if "ref" in f_el.attrib:
                                    if si_id in masters:
                                        errors.append(f"DUP_SHARED_SI({n} {ref}): si={si_id}")
                                    m_rng = re.match(r"^([A-Z]+)(\d+)(?::([A-Z]+)(\d+))?$", f_el.attrib["ref"])
                                    if m_rng:
                                        masters[si_id] = (m_rng.group(1), int(m_rng.group(2)), int(m_rng.group(4) or m_rng.group(2)))
                                else:
                                    slaves.append((rn, m_ref.group(1) if m_ref else "", si_id))
                            if n == "xl/worksheets/sheet2.xml" and rn >= 12 and f_el.text:
                                cleaned = re.sub(r"数值参数!\$?[A-Z]+\$?\d+(?::\$?[A-Z]+\$?\d+)?", "", f_el.text)
                                cleaned = re.sub(r"\$[A-Z]+\$12:\$[A-Z]+\$\d+", "", cleaned)
                                rnums = [int(x.group(1)) for x in re.finditer(r"(?<![A-Z0-9_])\$?[A-Z]{1,2}\$?(\d+)(?![A-Z0-9_])", cleaned)]
                                wrong = [x for x in rnums if x != rn]
                                if wrong:
                                    errors.append(f"BAD_FORMULA_ROW_REF({ref}): wrong={wrong}")
                for srn, scol, ssi in slaves:
                    if ssi not in masters:
                        errors.append(f"ORPHAN_SHARED_SLAVE({n} {scol}{srn}): si={ssi}")
                    else:
                        mc, sr, er = masters[ssi]
                        if mc != scol or not (sr <= srn <= er):
                            errors.append(f"OOB_SHARED_SLAVE({n} {scol}{srn}): si={ssi} range={mc}{sr}:{mc}{er}")

            if sst_count_attr is not None and int(sst_count_attr) != total_s_refs:
                errors.append(f"SST_COUNT_MISMATCH: attr={sst_count_attr} actual={total_s_refs}")
            if is_small and formula_cnt > 0:
                errors.append(f"SMALL_TABLE_HAS_FORMULAS: count={formula_cnt}")
    except Exception as exc:
        errors.append(f"ZIP_ERR: {exc}")
    return errors


# =============================================================================
# 伤害页公式引擎 & 人话诊断
# =============================================================================

def parse_sheet_cells(xml_bytes: bytes, sst: list[str]) -> dict[int, dict[str, dict[str, Any]]]:
    root = ET.fromstring(xml_bytes)
    rows: dict[int, dict[str, dict[str, Any]]] = {}
    for row in root.findall(f".//{M}sheetData/{M}row"):
        rn = int(row.attrib["r"])
        d: dict[str, dict[str, Any]] = {}
        for c in row.findall(f"{M}c"):
            ref = c.attrib["r"]
            col = re.match(r"([A-Z]+)", ref).group(1)
            t = c.attrib.get("t", "")
            f_el = c.find(f"{M}f")
            v_el = c.find(f"{M}v")
            val: Any = None
            if v_el is not None and v_el.text is not None:
                val = sst[int(v_el.text)] if t == "s" else v_el.text
            d[col] = {
                "val": val,
                "t": t,
                "s": c.attrib.get("s"),
                "has_f": f_el is not None,
                "f": f_el.text if f_el is not None else None,
            }
        rows[rn] = d
    return rows


def load_numeric_params(s6_rows: dict[int, dict[str, dict[str, Any]]]) -> dict[str, Any]:
    p: dict[str, Any] = {
        "b3": float(s6_rows[3]["B"]["val"]),  # 僵直系数 0.4
        "b4": float(s6_rows[4]["B"]["val"]),  # CD系数 0.6
        "b5": float(s6_rows[5]["B"]["val"]),  # 修正指数 0.5
        "b6": float(s6_rows[6]["B"]["val"]),  # 档内下限 0.8
        "b7": float(s6_rows[7]["B"]["val"]),  # 档内上限 1.25
        "tiers": {},
        "tier_order": [],
        "levels": [],
        "total_atk": {},
        "base_atk": {},
    }
    for idx, r in enumerate(range(11, 16), start=1):
        name = str(s6_rows[r]["A"]["val"])
        tinfo = {
            "name": name,
            "idx": idx,
            "B": float(s6_rows[r]["B"]["val"]),  # 基准SA
            "C": float(s6_rows[r]["C"]["val"]),  # r残值
            "D": float(s6_rows[r]["D"]["val"]),  # 标准CD
            "E": float(s6_rows[r]["E"]["val"]),  # 标准僵直
            "F": float(s6_rows[r]["F"]["val"]),  # 标准消耗
            "G": float(s6_rows[r]["G"]["val"]),  # 标准分
            "H": float(s6_rows[r]["H"]["val"]),  # 下限SA
            "I": float(s6_rows[r]["I"]["val"]),  # 上限SA
            "J": float(s6_rows[r]["J"]["val"]),  # 效率下限(SA/s)
        }
        p["tiers"][name] = tinfo
        p["tier_order"].append(name)
    for lv, r in enumerate(range(19, 49), start=1):
        row = s6_rows[r]
        tot = float(row["E"]["val"])
        base = float(row["F"]["val"])
        p["total_atk"][lv] = tot
        p["base_atk"][lv] = base
        p["levels"].append({
            "lv": lv,
            "realm": str(row.get("B", {}).get("val") or ""),
            "sub_realm": str(row.get("C", {}).get("val") or ""),
            "ext_ratio": to_float(row.get("D", {}).get("val")),
            "total_atk": tot,
            "base_atk": base,
            "grow_atk": to_float(row.get("G", {}).get("val")),
            "std_dps": to_float(row.get("M", {}).get("val")),
            "guard_rec": to_float(row.get("P", {}).get("val")),
        })
    return p


def evaluate_all_rows(rows_inputs: dict[int, dict[str, Any]], params: dict[str, Any]) -> dict[int, dict[str, Any]]:
    """与 Excel 伤害页公式 100% 等价的计算器（全表 318+ 行零误差验证）。"""
    by_al: dict[str, list[int]] = {}
    for rn, d in rows_inputs.items():
        if rn < 12:
            continue
        k = norm_al_key(d.get("AL"))
        if k != "":
            by_al.setdefault(k, []).append(rn)

    out: dict[int, dict[str, Any]] = {}
    for rn in sorted(rows_inputs.keys()):
        if rn < 12:
            continue
        d = rows_inputs[rn]
        ao = str(d.get("AO") or "").strip()
        al_key = norm_al_key(d.get("AL"))
        ap_raw = d.get("AP")
        aq = to_float(d.get("AQ"), 0.0)
        as_val = to_float(d.get("AS"), 0.0)
        at = to_float(d.get("AT"), 0.0)
        av = to_float(d.get("AV"), 0.0)
        aw = to_float(d.get("AW"), 0.0)
        ax = to_float(d.get("AX"), 0.0)
        ay = to_float(d.get("AY"), 0.0)
        ah = to_float(d.get("AH"), 0.0)
        ai = to_float(d.get("AI"), 0.0)
        aj = to_float(d.get("AJ"), 0.0)
        ak = to_float(d.get("AK"), 0.0)

        res: dict[str, Any] = {}
        hints: list[dict[str, str]] = []

        if ao == "" or ao not in params["tiers"]:
            for c in ("AZ", "BA", "BB", "BC", "BD", "BE", "BF", "BG", "BH", "BI", "BJ", "BK", "BL", "BM", "BN", "BO"):
                res[c] = ""
            # 若原本没有公式（手工行），优先保留原本的 G/Q/AD/AE；否则用 AH/AI/AJ/AK
            res["G"] = to_float(d.get("G"), ah) if not d.get("_has_gq_f", True) else ah
            res["Q"] = to_float(d.get("Q"), ai) if not d.get("_has_gq_f", True) else ai
            res["AD"] = to_float(d.get("AD"), aj) if not d.get("_has_gq_f", True) else aj
            res["AE"] = to_float(d.get("AE"), ak) if not d.get("_has_gq_f", True) else ak
            if ao == "":
                hints.append({"level": "info", "code": "MANUAL", "text": "档位(AO)为空：不走自动公式，直接导出原值(AH~AK)。"})
            else:
                hints.append({"level": "error", "code": "BAD_TIER", "text": f"未知档位 '{ao}'，请改为 普攻/技能/法宝/强击/神通。"})
        else:
            tier = params["tiers"][ao]
            az = tier["idx"]
            peers = by_al.get(al_key, [])
            ba = max((to_float(rows_inputs[pr].get("AV"), 0.0) for pr in peers), default=0.0)
            bb = sum(to_float(rows_inputs[pr].get("AW"), 0.0) for pr in peers)
            bc = len(peers)
            bd = params["b3"] * ba + params["b4"] * (math.sqrt(max(aq, 0.0) / tier["D"]) if tier["D"] > 0 else 0.0)
            be = 1.0 if (as_val <= 0 or tier["F"] <= 0) else (1.0 + 0.4 * (as_val / tier["F"] - 1.0))
            bf = (1.0 if tier["G"] <= 0 else ((bd / tier["G"]) ** params["b5"])) * be
            bg = ax if ao == "强击" else (min(params["b7"], max(params["b6"], bf)) * ax)
            bh = tier["B"] * bg
            bi = (bh * aw / bb) if bb > 0 else 0.0
            ap_int = int(to_float(ap_raw, 1.0))
            ap_clamped = min(30, max(1, ap_int))
            bj = params["total_atk"][ap_clamped]
            bk = tier["C"]
            bl = int(xl_round(bi * bk * 10000.0, 0))
            bm = int(xl_round(bi * (1.0 - bk) * bj, 0))
            if aq <= 0:
                bn: Any = ""
            else:
                bn = ((bh / ax) / aq) if ax > 0 else (bh / aq)

            parts: list[str] = []
            if al_key == "":
                parts.append("未映射技能 ")
                hints.append({"level": "error", "code": "NO_AL", "text": "spell_id(AL) 为空，无法分组汇总僵直与权重。"})
            if ao not in ("强击", "普攻") and bf > params["b7"]:
                parts.append("夹上限 ")
                hints.append({
                    "level": "warn",
                    "code": "CLAMP_HIGH",
                    "text": f"原始修正 BF={bf:.3f} > 上限 {params['b7']}，已被夹死在 {params['b7']}；再加大僵直/CD 不会提伤，请改 k 强度系数。",
                })
            elif ao == "普攻" and bf > params["b7"]:
                max_av = tier["E"] * (params["b7"] ** 2)
                hints.append({
                    "level": "warn",
                    "code": "NORMAL_CLAMP_HIGH",
                    "text": f"普攻标准僵直 {tier['E']}s，当前技能僵直 {ba:.2f}s > {max_av:.2f}s 已隐性撞上 {params['b7']} 上限（BO 列不标红）；继续调僵直无效，请调 k 强度系数。",
                })
            if ao not in ("强击", "普攻") and bf < params["b6"]:
                parts.append("夹下限 ")
                hints.append({
                    "level": "info",
                    "code": "CLAMP_LOW",
                    "text": f"原始修正 BF={bf:.3f} < 下限 {params['b6']}，按保底 {params['b6']} 计算（可调 k 精准控伤）。",
                })
            elif ao == "普攻" and bf < params["b6"]:
                hints.append({
                    "level": "info",
                    "code": "NORMAL_CLAMP_LOW",
                    "text": f"普攻原始修正 BF={bf:.3f} < {params['b6']}，按保底 {params['b6']} 计算。",
                })
            if ao == "强击":
                hints.append({
                    "level": "info",
                    "code": "HEAVY_DIRECT",
                    "text": f"强击档跳过僵直/CD 夹取，直接按 基准SA({tier['B']}) × k({ax}) 输出纯百分比倍率。",
                })
            if bk >= 0.999:
                hints.append({
                    "level": "info",
                    "code": "PURE_RATIO",
                    "text": f"{ao}档 r残值=100%（0 固定伤害、不退环境）：改「技能等级 AP」只改变 B 列预览基础攻，不会改变导出倍率 G。",
                })
            if bc != at:
                parts.append("段数不符 ")
                hints.append({
                    "level": "error",
                    "code": "SEG_MISMATCH",
                    "text": f"实际同组段数 BC={bc} ≠ 填写的总段数 AT={int(at)}，请同步 AT 或核对 AL 分组键。",
                })
            if ay > 1:
                parts.append("共享ID ")
                hints.append({
                    "level": "warn",
                    "code": "SHARED_ID",
                    "text": f"共有 {int(ay)} 个技能共用此伤害ID，建议拆分独立伤害ID 避免互相污染。",
                })
            if bn != "" and float(bn) < tier["J"]:
                parts.append("效率低于下档 ")
                hints.append({
                    "level": "warn",
                    "code": "LOW_EFF",
                    "text": f"每秒效率 {float(bn):.4f} SA/s 低于{ao}档下限 {tier['J']} SA/s（CD 偏长）。",
                })
            mismatch_detail = []
            for pr in peers:
                if to_float(rows_inputs[pr].get("AQ"), 0.0) != aq:
                    mismatch_detail.append("CD")
                if to_float(rows_inputs[pr].get("AP"), 0.0) != to_float(ap_raw, 0.0):
                    mismatch_detail.append("技能等级")
                if str(rows_inputs[pr].get("AO") or "") != ao:
                    mismatch_detail.append("档位")
            if mismatch_detail:
                parts.append("技能级参数不一致")
                uniq = "/".join(sorted(set(mismatch_detail)))
                hints.append({
                    "level": "error",
                    "code": "PARAM_INCONSISTENT",
                    "text": f"同组 spell_id={al_key} 各段的「{uniq}」不一致！若为蓄力不同阶段，请点「拆分为独立段」。",
                })
            if bc > 1 and bb > 0:
                share_pct = (aw / bb) * 100.0
                hints.append({
                    "level": "info",
                    "code": "MULTI_STAGE",
                    "text": f"同组共 {bc} 段（权重和 {bb:g}），本段分摊 {share_pct:.1f}% 总伤，统一按组内最大僵直 {ba:g}s 计分。",
                })
            bo = " ".join("".join(parts).split())

            res.update({
                "AZ": az, "BA": ba, "BB": bb, "BC": bc, "BD": bd, "BE": be,
                "BF": bf, "BG": bg, "BH": bh, "BI": bi, "BJ": bj, "BK": bk,
                "BL": bl, "BM": bm, "BN": bn, "BO": bo,
                "G": bl, "Q": bm, "AD": 0, "AE": 10000,
            })

        g_val = float(res["G"])
        q_val = float(res["Q"])
        try:
            ap_for_b = min(30, max(1, int(float(ap_raw)))) if (ap_raw is not None and ap_raw != "") else 1
        except Exception:
            ap_for_b = 1
        base_atk = params["base_atk"][ap_for_b]
        res["B"] = xl_round(base_atk * g_val / 10000.0 + q_val, 1)
        res["D"] = g_val / 10000.0
        res["hints"] = hints
        out[rn] = res
    return out


# =============================================================================
# P4 / 锁文件 / 备份 / 导表工具
# =============================================================================

def check_excel_lock(xlsx_path: str) -> dict[str, Any]:
    d = os.path.dirname(xlsx_path)
    base = os.path.basename(xlsx_path)
    lock_file = os.path.join(d, "~$" + base)
    has_lock_file = os.path.exists(lock_file)
    lsof_open = False
    try:
        r = subprocess.run(["lsof", xlsx_path], capture_output=True, text=True, timeout=3)
        if r.returncode == 0 and r.stdout.strip():
            lsof_open = True
    except Exception:
        pass
    return {
        "locked": has_lock_file or lsof_open,
        "lock_file": has_lock_file,
        "lsof_open": lsof_open,
    }


def check_p4_fstat(workspace: str, paths: list[str]) -> dict[str, Any]:
    result: dict[str, Any] = {"ok": False, "files": {}, "error": None}
    try:
        with tempfile.NamedTemporaryFile("w", encoding="utf-8", delete=False, suffix=".txt") as tf:
            for p in paths:
                tf.write(p + "\n")
            af = tf.name
        try:
            r = subprocess.run(
                ["p4", "-C", "utf8", "-x", af, "fstat"],
                cwd=workspace,
                capture_output=True,
                text=True,
                timeout=10,
            )
        finally:
            try:
                os.unlink(af)
            except OSError:
                pass
        if r.returncode != 0:
            result["error"] = (r.stderr or r.stdout).strip()[:300]
            return result
        cur: dict[str, Any] = {}
        blocks: list[dict[str, Any]] = []
        for line in r.stdout.splitlines():
            s = line.strip()
            if not s:
                if cur:
                    blocks.append(cur)
                    cur = {}
                continue
            m = re.match(r"^\.\.\.\s+(?:\.\.\.\s+)?(\S+)\s*(.*)$", s)
            if m:
                k, v = m.group(1), m.group(2).strip()
                if k.startswith("otherOpen") and k != "otherOpen":
                    cur.setdefault("otherOpens", []).append(v)
                else:
                    cur[k] = v
        if cur:
            blocks.append(cur)
        for b in blocks:
            cf = b.get("clientFile") or b.get("depotFile") or ""
            have = b.get("haveRev", "")
            head = b.get("headRev", "")
            b["stale"] = bool(have and head and have != head)
            result["files"][cf] = b
        result["ok"] = True
    except Exception as exc:
        result["error"] = str(exc)
    return result


def p4_edit_file(workspace: str, path: str) -> tuple[bool, str]:
    try:
        with tempfile.NamedTemporaryFile("w", encoding="utf-8", delete=False, suffix=".txt") as tf:
            tf.write(path + "\n")
            af = tf.name
        try:
            r = subprocess.run(
                ["p4", "-C", "utf8", "-x", af, "edit"],
                cwd=workspace,
                capture_output=True,
                text=True,
                timeout=10,
            )
        finally:
            try:
                os.unlink(af)
            except OSError:
                pass
        if r.returncode == 0:
            return True, r.stdout.strip()
        return False, (r.stderr or r.stdout).strip()
    except Exception as exc:
        return False, str(exc)


def backup_big_xlsx(big_path: str) -> str:
    bdir = Path.home() / "Library" / "Application Support" / "XYY_Mac_Helper" / "skill_damage_backups"
    bdir.mkdir(parents=True, exist_ok=True)
    ts = datetime.now().strftime("%Y%m%d_%H%M%S")
    dst = bdir / f"Global_法宝战斗_技能_{ts}.xlsx"
    shutil.copy2(big_path, dst)
    # 仅保留最近 20 份备份
    backups = sorted(bdir.glob("Global_法宝战斗_技能_*.xlsx"), key=lambda p: p.stat().st_mtime, reverse=True)
    for old in backups[20:]:
        try:
            old.unlink()
        except OSError:
            pass
    return str(dst)


# =============================================================================
# 纯字符串级 OOXML 手术写盘（零 ElementTree.tostring）
# =============================================================================

def build_formula_cell_xml(col: str, r: int, res: dict[str, Any], existing_s: str | None = None) -> str:
    s_attr = f' s="{existing_s}"' if existing_s else ""
    ref = f"{col}{r}"
    formulas = {
        "B": f"ROUND(INDEX(数值参数!$F$19:$F$48,IF(ISNUMBER(AP{r}),MIN(30,MAX(1,INT(AP{r}))),1))*G{r}/10000+Q{r},1)",
        "D": f"G{r}/10000",
        "G": f'IF($AO{r}="",AH{r},BL{r})',
        "Q": f'IF($AO{r}="",AI{r},BM{r})',
        "AD": f'IF($AO{r}="",AJ{r},0)',
        "AE": f'IF($AO{r}="",AK{r},10000)',
        "AZ": f'IF($AO{r}="","",MATCH($AO{r},数值参数!$A$11:$A$15,0))',
        "BA": f'IF($AO{r}="","",_xlfn.MAXIFS($AV$12:$AV$1000,$AL$12:$AL$1000,$AL{r}))',
        "BB": f'IF($AO{r}="","",SUMIFS($AW$12:$AW$1000,$AL$12:$AL$1000,$AL{r}))',
        "BC": f'IF($AO{r}="","",COUNTIFS($AL$12:$AL$1000,$AL{r}))',
        "BD": f'IF($AO{r}="","",数值参数!$B$3*BA{r}+数值参数!$B$4*IF(INDEX(数值参数!$D$11:$D$15,AZ{r})&gt;0,SQRT(MAX(AQ{r},0)/INDEX(数值参数!$D$11:$D$15,AZ{r})),0))',
        "BE": f'IF($AO{r}="","",IF(OR(AS{r}&lt;=0,INDEX(数值参数!$F$11:$F$15,AZ{r})&lt;=0),1,1+0.4*(AS{r}/INDEX(数值参数!$F$11:$F$15,AZ{r})-1)))',
        "BF": f'IF($AO{r}="","",IF(INDEX(数值参数!$G$11:$G$15,AZ{r})&lt;=0,1,(BD{r}/INDEX(数值参数!$G$11:$G$15,AZ{r}))^数值参数!$B$5)*BE{r})',
        "BG": f'IF($AO{r}="","",IF($AO{r}="强击",AX{r},MIN(数值参数!$B$7,MAX(数值参数!$B$6,BF{r}))*AX{r}))',
        "BH": f'IF($AO{r}="","",INDEX(数值参数!$B$11:$B$15,AZ{r})*BG{r})',
        "BI": f'IF($AO{r}="","",IF(BB{r}&gt;0,BH{r}*AW{r}/BB{r},0))',
        "BJ": f'IF($AO{r}="","",INDEX(数值参数!$E$19:$E$48,MIN(30,MAX(1,AP{r}))))',
        "BK": f'IF($AO{r}="","",INDEX(数值参数!$C$11:$C$15,AZ{r}))',
        "BL": f'IF($AO{r}="","",ROUND(BI{r}*BK{r}*10000,0))',
        "BM": f'IF($AO{r}="","",ROUND(BI{r}*(1-BK{r})*BJ{r},0))',
        "BN": f'IF(OR($AO{r}="",AQ{r}&lt;=0),"",IF(AX{r}&gt;0,(BH{r}/AX{r})/AQ{r},BH{r}/AQ{r}))',
        "BO": f'IF($AO{r}="","",TRIM(IF($AL{r}="","未映射技能 ","")&amp;IF(AND($AO{r}&lt;&gt;"强击",$AO{r}&lt;&gt;"普攻",BF{r}&gt;数值参数!$B$7),"夹上限 ","")&amp;IF(AND($AO{r}&lt;&gt;"强击",$AO{r}&lt;&gt;"普攻",BF{r}&lt;数值参数!$B$6),"夹下限 ","")&amp;IF(BC{r}&lt;&gt;AT{r},"段数不符 ","")&amp;IF(AY{r}&gt;1,"共享ID ","")&amp;IF(AND(BN{r}&lt;&gt;"",N(BN{r})&lt;INDEX(数值参数!$J$11:$J$15,AZ{r})),"效率低于下档 ","")&amp;IF(COUNTIFS($AL$12:$AL$1000,$AL{r},$AQ$12:$AQ$1000,"&lt;&gt;"&amp;AQ{r})+COUNTIFS($AL$12:$AL$1000,$AL{r},$AP$12:$AP$1000,"&lt;&gt;"&amp;AP{r})+COUNTIFS($AL$12:$AL$1000,$AL{r},$AO$12:$AO$1000,"&lt;&gt;"&amp;$AO{r})&gt;0,"技能级参数不一致","")))',
    }
    f_xml = formulas[col]
    val = res[col]
    if isinstance(val, str):
        v_xml = "<v/>" if val == "" else f"<v>{xml_esc_text(val)}</v>"
        return f'<c r="{ref}"{s_attr} t="str"><f>{f_xml}</f>{v_xml}</c>'
    return f'<c r="{ref}"{s_attr}><f>{f_xml}</f><v>{fmt_num(val)}</v></c>'


def shift_formula_row(formula_xml: str, from_row: int, to_row: int) -> str:
    if from_row == to_row:
        return formula_xml
    token_pat = re.compile(
        r"(数值参数!\$?[A-Z]+\$?\d+(?::\$?[A-Z]+\$?\d+)?)"
        r"|(\$[A-Z]+\$12:\$[A-Z]+\$\d+)"
        r"|((?<![A-Z0-9_!])(\$?[A-Z]{1,2})(\$?)(\d+)(?![A-Z0-9_]))"
    )
    def repl(m: re.Match) -> str:
        if m.group(1) or m.group(2):
            return m.group(0)
        col_part, dollar, r_str = m.group(4), m.group(5), m.group(6)
        if int(r_str) == from_row and dollar == "":
            return f"{col_part}{to_row}"
        return m.group(0)
    return token_pat.sub(repl, formula_xml)


def parse_cells_from_row_xml(rxml: str) -> tuple[str, list[tuple[str, str]]]:
    """返回 (row_open_tag, [(col, cell_xml), ...])，严格处理自闭合 <c .../>。"""
    m_open = re.match(r"^(<row\s+[^>]+>)(.*)(</row>)$", rxml, flags=re.DOTALL)
    if not m_open:
        m_self = re.match(r"^(<row\s+[^/>]+)/>$", rxml)
        assert m_self, f"Unrecognized row xml: {rxml[:80]}"
        return m_self.group(1) + ">", []
    open_tag, body = m_open.group(1), m_open.group(2)
    cell_pat = re.compile(r'<c r="([A-Z]+)\d+"[^/>]*(?:/>|>.*?</c>)', flags=re.DOTALL)
    cells = [(cm.group(1), cm.group(0)) for cm in cell_pat.finditer(body)]
    return open_tag, cells


def get_cell_style_attr(cxml: str) -> str | None:
    m = re.match(r'^<c\s+r="[A-Z]+\d+"([^/>]*)(?:/>|>)', cxml)
    if not m:
        return None
    ms = re.search(r'\bs="(\d+)"', m.group(1))
    return ms.group(1) if ms else None


def upsert_cell_in_cells(cells: list[tuple[str, str]], col: str, new_cxml: str) -> list[tuple[str, str]]:
    """按列序号升序原地替换或插入单元格，保持 COL_ORDER 严格递增。"""
    target_num = col_to_num(col)
    out: list[tuple[str, str]] = []
    inserted = False
    for c, xml_s in cells:
        cn = col_to_num(c)
        if cn == target_num:
            out.append((col, new_cxml))
            inserted = True
        elif not inserted and cn > target_num:
            out.append((col, new_cxml))
            out.append((c, xml_s))
            inserted = True
        else:
            out.append((c, xml_s))
    if not inserted:
        out.append((col, new_cxml))
    return out


def remove_cell_in_cells(cells: list[tuple[str, str]], col: str) -> list[tuple[str, str]]:
    return [(c, x) for c, x in cells if c != col]


def update_formula_cached_val(cxml: str, ref: str, new_val: Any) -> str:
    pat = re.compile(r'^<c r="([^"]+)"([^/>]*)>(<f(?:\s[^/>]*)?/>|<f(?:\s[^/>]*)?>[^<]*</f>)(?:<v>[^<]*</v>|<v/>)?</c>$', flags=re.DOTALL)
    m = pat.match(cxml)
    assert m, f"Not a formula cell {ref}: {cxml[:120]}"
    attrs_clean = re.sub(r'\s+t="[^"]*"', "", m.group(2))
    f_tag = m.group(3)
    if isinstance(new_val, str):
        v_tag = "<v/>" if new_val == "" else f"<v>{xml_esc_text(new_val)}</v>"
        return f'<c r="{ref}"{attrs_clean} t="str">{f_tag}{v_tag}</c>'
    return f'<c r="{ref}"{attrs_clean}>{f_tag}<v>{fmt_num(new_val)}</v></c>'


def apply_mutations_to_xlsx(
    big_path: str,
    payload: dict[str, Any],
) -> dict[str, Any]:
    """
    核心无损写盘引擎：
    payload 支持：
      - row_edits: { "<orig_row>": { col: val, ... } }
      - new_rows: [ { "temp_id": str, "clone_from_orig_row": int, "A": int, ...fields } ]
      - slot_ops: [ { "op": "insert_after", "target_key": "orig:207"|"new:xxx"|"end", "temp_id": "xxx" }
                  | { "op": "move", "key": "orig:643", "target_key": "orig:207", "position": "after"|"before" } ]
      - auto_fix_formulas: bool (默认 True，确保全表无漏公式并扩至 1000 行)
    """
    row_edits_raw: dict[str, dict[str, Any]] = payload.get("row_edits") or {}
    row_edits: dict[int, dict[str, Any]] = {int(k): v for k, v in row_edits_raw.items() if v}
    new_rows_list: list[dict[str, Any]] = payload.get("new_rows") or []
    new_rows_by_tid = {str(nr["temp_id"]): nr for nr in new_rows_list}
    slot_ops: list[dict[str, Any]] = payload.get("slot_ops") or []
    auto_fix = bool(payload.get("auto_fix_formulas", True))

    with zipfile.ZipFile(big_path, "r") as z:
        files = {n: z.read(n) for n in z.namelist()}

    s2_xml = files["xl/worksheets/sheet2.xml"].decode("utf-8")
    wb_xml = files["xl/workbook.xml"].decode("utf-8")
    sst_xml = files["xl/sharedStrings.xml"].decode("utf-8")
    ct_xml = files["[Content_Types].xml"].decode("utf-8")
    rels_xml = files["xl/_rels/workbook.xml.rels"].decode("utf-8")

    # 解析 SST
    sst_root = ET.fromstring(files["xl/sharedStrings.xml"])
    sst_list = ["".join(si.itertext()) for si in sst_root.findall(f"{M}si")]
    sst_map: dict[str, int] = {}
    for idx, s in enumerate(sst_list):
        sst_map.setdefault(s, idx)
    appended_sis: list[str] = []

    def intern_str(s: str) -> int:
        if s in sst_map:
            return sst_map[s]
        idx = len(sst_list)
        sst_list.append(s)
        sst_map[s] = idx
        appended_sis.append(f"<si><t>{xml_esc_text(s)}</t></si>")
        return idx

    # 解析 sheet6 参数
    s6_rows = parse_sheet_cells(files["xl/worksheets/sheet6.xml"], sst_list)
    params = load_numeric_params(s6_rows)

    # 只读解析全部共享公式母本
    root2 = ET.fromstring(files["xl/worksheets/sheet2.xml"])
    shared_masters: dict[str, tuple[int, str, int, int, str]] = {}
    for c_el in root2.findall(f".//{M}sheetData/{M}row/{M}c"):
        f_el = c_el.find(f"{M}f")
        if f_el is not None and f_el.attrib.get("t") == "shared" and "ref" in f_el.attrib:
            si = f_el.attrib["si"]
            ref_attr = f_el.attrib["ref"]
            m_cell = re.match(r"^([A-Z]+)(\d+)$", c_el.attrib["r"])
            m_ref = re.match(r"^([A-Z]+)(\d+)(?::([A-Z]+)(\d+))?$", ref_attr)
            if m_cell and m_ref:
                col, mr = m_cell.group(1), int(m_cell.group(2))
                sr, er = int(m_ref.group(2)), int(m_ref.group(4) or m_ref.group(2))
                shared_masters[si] = (mr, col, sr, er, xml_esc_text(f_el.text or ""))

    # 切分 sheetData 中的行
    sd_m = re.search(r"(<sheetData>)(.*?)(</sheetData>)", s2_xml, flags=re.DOTALL)
    assert sd_m, "sheetData not found"
    sd_body = sd_m.group(2)
    row_pat = re.compile(r'<row r="(\d+)"(?:[^/>]*/|[^/>]*>.*?</row)>', flags=re.DOTALL)
    rows_raw: dict[int, str] = {}
    pos = 0
    for rm in row_pat.finditer(sd_body):
        assert sd_body[pos:rm.start()].strip() == ""
        rows_raw[int(rm.group(1))] = rm.group(0)
        pos = rm.end()
    assert sd_body[pos:].strip() == ""

    orig_max = max(rows_raw.keys())
    orig_parsed = parse_sheet_cells(files["xl/worksheets/sheet2.xml"], sst_list)

    # 1. 构建物理行槽位列表 (12..orig_max)，应用 slot_ops（插入与移动）
    # 槽位标识： "orig:<rn>" (存在于 rows_raw 且 r>=12) 或 "gap:<rn>" (空行号) 或 "new:<tid>"
    slots: list[str] = [f"orig:{r}" if r in rows_raw else f"gap:{r}" for r in range(12, orig_max + 1)]
    inserted_tids: set[str] = set()

    for op in slot_ops:
        kind = op.get("op")
        if kind == "insert_after":
            tid = str(op["temp_id"])
            assert tid in new_rows_by_tid, f"Unknown new_row temp_id: {tid}"
            key = f"new:{tid}"
            if key in slots:
                slots.remove(key)
            tkey = str(op.get("target_key") or "end")
            if tkey == "end" or tkey not in slots:
                slots.append(key)
            else:
                idx = slots.index(tkey)
                slots.insert(idx + 1, key)
            inserted_tids.add(tid)
        elif kind == "move":
            key = str(op["key"])
            tkey = str(op["target_key"])
            position = str(op.get("position", "after"))
            if key not in slots or tkey not in slots or key == tkey:
                continue
            slots.remove(key)
            idx = slots.index(tkey)
            slots.insert(idx + (1 if position == "after" else 0), key)

    # 任何未显式出现在 slot_ops 中的 new_rows 补在末尾（或按其 insert_after_key 插入）
    for nr in new_rows_list:
        tid = str(nr["temp_id"])
        if tid in inserted_tids:
            continue
        key = f"new:{tid}"
        tkey = str(nr.get("insert_after_key") or "end")
        if tkey != "end" and tkey in slots:
            slots.insert(slots.index(tkey) + 1, key)
        else:
            slots.append(key)

    # 计算首条发生位置偏移的行（若无重排/新增则为 None）
    orig_slots = [f"orig:{r}" if r in rows_raw else f"gap:{r}" for r in range(12, orig_max + 1)]
    first_shift_row: int | None = None
    for i in range(max(len(slots), len(orig_slots))):
        a = orig_slots[i] if i < len(orig_slots) else None
        b = slots[i] if i < len(slots) else None
        if a != b:
            first_shift_row = 12 + i
            break

    # 若发生行偏移：截断任何跨过 first_shift_row-1 -> first_shift_row 的共享公式母本
    if first_shift_row is not None:
        cutoff = first_shift_row - 1
        for si, (mr, col, sr, er, _fraw) in shared_masters.items():
            if sr <= cutoff < er and mr in rows_raw:
                old_ref = f'ref="{col}{sr}:{col}{er}"'
                new_ref = f'ref="{col}{sr}:{col}{cutoff}"' if sr < cutoff else f'ref="{col}{cutoff}"'
                if old_ref in rows_raw[mr]:
                    rows_raw[mr] = rows_raw[mr].replace(old_ref, new_ref, 1)

    # 2. 生成新行号映射与每行基础 XML（已应用输入编辑、新增克隆、行号重写、共享公式拆平）
    new_max_row = 12 + len(slots) - 1
    row_limit = max(1000, new_max_row + 200)

    def rewrite_row_cells_to_new_r(old_r: int, new_r: int, rxml: str, materialize_shared: bool) -> str:
        open_tag, cells = parse_cells_from_row_xml(rxml)
        open_tag = re.sub(r'r="\d+"', f'r="{new_r}"', open_tag, count=1)
        out_cells: list[tuple[str, str]] = []
        for col, cxml in cells:
            cxml_n = re.sub(rf'^<c r="{col}{old_r}"', f'<c r="{col}{new_r}"', cxml, count=1)
            if materialize_shared or old_r != new_r:
                fm = re.search(r"<f([^/>]*)(/>|>(.*?)</f>)", cxml_n, flags=re.DOTALL)
                if fm:
                    f_attrs, f_end, f_body = fm.group(1), fm.group(2), fm.group(3)
                    if 't="shared"' in f_attrs:
                        m_si = re.search(r'\bsi="(\d+)"', f_attrs)
                        assert m_si, f"Missing si on {col}{old_r}"
                        mr, mcol, _sr, _er, m_fraw = shared_masters[m_si.group(1)]
                        assert mcol == col
                        new_f = shift_formula_row(m_fraw, mr, new_r)
                    else:
                        assert f_end != "/>"
                        new_f = shift_formula_row(f_body, old_r, new_r)
                    cxml_n = cxml_n[:fm.start()] + f"<f>{new_f}</f>" + cxml_n[fm.end():]
            out_cells.append((col, cxml_n))
        return open_tag + "".join(x for _, x in out_cells) + "</row>"

    def apply_input_edits_to_row(rn: int, rxml: str, edits: dict[str, Any]) -> str:
        open_tag, cells = parse_cells_from_row_xml(rxml)
        cell_map = dict(cells)
        for col, raw_val in edits.items():
            if col not in EDITABLE_COLS and col != "A":
                continue
            ref = f"{col}{rn}"
            st = get_cell_style_attr(cell_map[col]) if col in cell_map else None
            s_attr = f' s="{st}"' if st else ""
            if raw_val is None or (isinstance(raw_val, str) and raw_val.strip() == ""):
                # 清除数值/字符串内容（保留样式为空格或移除）
                if st:
                    cells = upsert_cell_in_cells(cells, col, f'<c r="{ref}"{s_attr}/>')
                else:
                    cells = remove_cell_in_cells(cells, col)
                continue
            if col in STRING_INPUT_COLS:
                idx = intern_str(str(raw_val).strip())
                cells = upsert_cell_in_cells(cells, col, f'<c r="{ref}"{s_attr} t="s"><v>{idx}</v></c>')
            else:
                v_str = fmt_num(float(raw_val)) if isinstance(raw_val, (int, float)) else str(raw_val).strip()
                cells = upsert_cell_in_cells(cells, col, f'<c r="{ref}"{s_attr}><v>{xml_esc_text(v_str)}</v></c>')
        return open_tag + "".join(x for _, x in cells) + "</row>"

    def build_new_row_xml(new_r: int, nr_spec: dict[str, Any]) -> str:
        clone_r = int(nr_spec.get("clone_from_orig_row") or 207)
        if clone_r not in rows_raw:
            # 兜底：取最后一行有效数据行作为模板
            clone_r = max(r for r in rows_raw if r >= 12)
        base_xml = rewrite_row_cells_to_new_r(clone_r, new_r, rows_raw[clone_r], materialize_shared=True)
        # 构造输入覆盖（含 A ID）
        edits: dict[str, Any] = {}
        for k in (EDITABLE_COLS | {"A"}):
            if k in nr_spec:
                edits[k] = nr_spec[k]
        return apply_input_edits_to_row(new_r, base_xml, edits)

    new_rows_xml: dict[int, str] = {}
    for r in range(1, 12):
        if r in rows_raw:
            new_rows_xml[r] = rows_raw[r]

    row_needs_formula_restore: set[int] = set()
    edited_new_rows: set[int] = set()

    for idx, slot in enumerate(slots):
        new_r = 12 + idx
        if slot.startswith("gap:"):
            continue
        if slot.startswith("orig:"):
            old_r = int(slot.split(":", 1)[1])
            moved = (first_shift_row is not None and new_r >= first_shift_row)
            rxml = rewrite_row_cells_to_new_r(old_r, new_r, rows_raw[old_r], materialize_shared=moved)
            if old_r in row_edits:
                rxml = apply_input_edits_to_row(new_r, rxml, row_edits[old_r])
                edited_new_rows.add(new_r)
            new_rows_xml[new_r] = rxml
            # 检查该行是否缺公式（用于自动补全）
            if auto_fix and orig_parsed.get(old_r, {}).get("A", {}).get("val"):
                od = orig_parsed[old_r]
                ao_now = row_edits.get(old_r, {}).get("AO", od.get("AO", {}).get("val"))
                miss_core = any(not od.get(c, {}).get("has_f", False) for c in CORE_FORMULA_COLS)
                miss_gq = bool(ao_now) and any(not od.get(c, {}).get("has_f", False) for c in GQ_FORMULA_COLS)
                if miss_core or miss_gq:
                    row_needs_formula_restore.add(new_r)
        elif slot.startswith("new:"):
            tid = slot.split(":", 1)[1]
            rxml = build_new_row_xml(new_r, new_rows_by_tid[tid])
            new_rows_xml[new_r] = rxml
            row_needs_formula_restore.add(new_r)
            edited_new_rows.add(new_r)

    # 先拼回临时 sheet2 并统一扩容 $12:$622/$644 -> $12:$1000（或 row_limit）
    range_pat = re.compile(r"(\$(?:AL|AO|AP|AQ|AV|AW)\$12:\$(?:AL|AO|AP|AQ|AV|AW)\$)(\d+)\b")
    for rn in list(new_rows_xml.keys()):
        if rn < 12:
            continue
        def _grow(m: re.Match) -> str:
            cur_end = int(m.group(2))
            return f"{m.group(1)}{max(cur_end, row_limit)}"
        new_rows_xml[rn] = range_pat.sub(_grow, new_rows_xml[rn])

    # 3. 统一重新解析所有新行输入，并精确计算全表公式缓存值！
    mid_sd = "".join(new_rows_xml[r] for r in sorted(new_rows_xml.keys()))
    mid_s2_xml = s2_xml[:sd_m.start(2)] + mid_sd + s2_xml[sd_m.end(2):]
    mid_parsed = parse_sheet_cells(mid_s2_xml.encode("utf-8"), sst_list)

    # 仅拦截本次新增行引入的重复伤害 ID（不因原表历史重复如 8007001 误拦正常编辑）
    existing_ids: set[str] = set()
    for rn, d in orig_parsed.items():
        if rn >= 12:
            aid = d.get("A", {}).get("val")
            if aid is not None and str(aid).strip() != "":
                existing_ids.add(str(aid).strip())
    new_ids_seen: set[str] = set()
    for nr in new_rows_list:
        s_id = str(nr.get("A", "")).strip()
        if not s_id:
            raise ValueError("新增行的伤害 ID(A列) 不能为空")
        if s_id in existing_ids or s_id in new_ids_seen:
            raise ValueError(f"新增行伤害 ID 重复：{s_id} 已存在于表中或与另一新增行冲突")
        new_ids_seen.add(s_id)

    inputs_for_eval: dict[int, dict[str, Any]] = {}
    for rn, d in mid_parsed.items():
        if rn < 12:
            continue
        if not d.get("A", {}).get("val"):
            continue
        row_in = {c: info["val"] for c, info in d.items()}
        row_in["_has_gq_f"] = (rn in row_needs_formula_restore) or all(d.get(c, {}).get("has_f", False) for c in GQ_FORMULA_COLS)
        inputs_for_eval[rn] = row_in

    eval_res = evaluate_all_rows(inputs_for_eval, params)

    # 4. 补全缺失公式行 + 刷新所有受影响行的缓存值 <v>
    restored_count = 0
    refreshed_count = 0
    for rn in sorted(inputs_for_eval.keys()):
        res = eval_res[rn]
        rxml = new_rows_xml[rn]
        open_tag, cells = parse_cells_from_row_xml(rxml)
        cell_map = dict(cells)

        if rn in row_needs_formula_restore:
            for col in FORMULA_COLS_22:
                st = get_cell_style_attr(cell_map[col]) if col in cell_map else None
                cells = upsert_cell_in_cells(cells, col, build_formula_cell_xml(col, rn, res, st))
            new_rows_xml[rn] = open_tag + "".join(x for _, x in cells) + "</row>"
            restored_count += 1
            continue

        # 检查是否需要更新已有公式单元格的缓存值 <v>
        need_refresh = rn in edited_new_rows
        if not need_refresh:
            for chk_c in ("B", "G", "Q", "BA", "BB", "BC", "BO"):
                if not mid_parsed[rn].get(chk_c, {}).get("has_f", False):
                    continue
                old_v = mid_parsed[rn][chk_c]["val"]
                new_v = res[chk_c]
                if isinstance(new_v, str):
                    if (old_v or "") != new_v:
                        need_refresh = True
                        break
                else:
                    if old_v is None or old_v == "" or abs(to_float(old_v) - float(new_v)) > 1e-6:
                        need_refresh = True
                        break
        if need_refresh:
            changed = False
            for col in FORMULA_COLS_22:
                if col in cell_map and mid_parsed[rn].get(col, {}).get("has_f", False):
                    new_c = update_formula_cached_val(cell_map[col], f"{col}{rn}", res[col])
                    if new_c != cell_map[col]:
                        cells = upsert_cell_in_cells(cells, col, new_c)
                        changed = True
            if changed:
                new_rows_xml[rn] = open_tag + "".join(x for _, x in cells) + "</row>"
                refreshed_count += 1

    # 拼回最终 sheet2_xml
    final_sd = "".join(new_rows_xml[r] for r in sorted(new_rows_xml.keys()))
    s2_xml = s2_xml[:sd_m.start(2)] + final_sd + s2_xml[sd_m.end(2):]

    # 更新 dimension / autoFilter / _FilterDatabase / conditionalFormatting / dataValidations
    s2_xml = re.sub(r'<dimension ref="A1:BO\d+"/>', f'<dimension ref="A1:BO{new_max_row}"/>', s2_xml, count=1)
    s2_xml = re.sub(r'<autoFilter ref="A8:BO\d+"/>', f'<autoFilter ref="A8:BO{new_max_row}"/>', s2_xml, count=1)
    wb_xml = re.sub(r"伤害!\$A\$8:\$BO\$\d+", f"伤害!$A$8:$BO${new_max_row}", wb_xml)

    def _grow_sqref(m: re.Match) -> str:
        col_s, num_s = m.group(1), int(m.group(2))
        if num_s >= 600:
            return f"{col_s}{max(num_s, row_limit)}"
        return m.group(0)

    def _grow_tag_sqrefs(xml_text: str, tag: str) -> str:
        def _r(m: re.Match) -> str:
            sq = re.sub(r"([A-Z]{1,2})(\d+)", _grow_sqref, m.group(2))
            return f'{m.group(1)}{sq}{m.group(3)}'
        return re.sub(rf'(<{tag}[^>]*\bsqref=")([^"]+)(")', _r, xml_text)

    s2_xml = _grow_tag_sqrefs(s2_xml, "conditionalFormatting")
    s2_xml = _grow_tag_sqrefs(s2_xml, "dataValidation")

    # 重建 SST count & uniqueCount
    if appended_sis:
        sst_xml = sst_xml.replace("</sst>", "".join(appended_sis) + "</sst>", 1)

    total_s_refs = 0
    for name in files:
        if name.startswith("xl/worksheets/sheet") and name.endswith(".xml"):
            data = s2_xml.encode("utf-8") if name == "xl/worksheets/sheet2.xml" else files[name]
            sh_root = ET.fromstring(data)
            for c in sh_root.findall(f".//{M}c"):
                if c.attrib.get("t") == "s":
                    total_s_refs += 1
    sst_xml = re.sub(r'\bcount="\d+"', f'count="{total_s_refs}"', sst_xml, count=1)
    sst_xml = re.sub(r'\buniqueCount="\d+"', f'uniqueCount="{len(sst_list)}"', sst_xml, count=1)

    # 清理过期 calcChain.xml 并确保 fullCalcOnLoad="1"
    if 'fullCalcOnLoad="1"' not in wb_xml:
        wb_xml = re.sub(r"<calcPr([^/>]*)/>", r'<calcPr\1 fullCalcOnLoad="1"/>', wb_xml, count=1)
    ct_xml = re.sub(r'<Override PartName="/xl/calcChain\.xml"[^>]*/>', "", ct_xml)
    rels_xml = re.sub(r'<Relationship[^>]*Target="calcChain\.xml"[^>]*/>', "", rels_xml)

    # 写入临时文件并强制跑内置严格 OOXML 自检，通过才原子替换！
    tmp_out = big_path + ".tmp_skill_tool"
    try:
        with zipfile.ZipFile(tmp_out, "w", compression=zipfile.ZIP_DEFLATED) as zout:
            for name in files:
                if name == "xl/calcChain.xml":
                    continue
                if name == "xl/worksheets/sheet2.xml":
                    data = s2_xml.encode("utf-8")
                elif name == "xl/sharedStrings.xml":
                    data = sst_xml.encode("utf-8")
                elif name == "xl/workbook.xml":
                    data = wb_xml.encode("utf-8")
                elif name == "[Content_Types].xml":
                    data = ct_xml.encode("utf-8")
                elif name == "xl/_rels/workbook.xml.rels":
                    data = rels_xml.encode("utf-8")
                else:
                    data = files[name]
                zout.writestr(name, data)

        ooxml_errors = validate_xlsx_ooxml(tmp_out, is_small=False)
        if ooxml_errors:
            raise RuntimeError("OOXML 严格自检失败，已中止写盘：" + "; ".join(ooxml_errors[:5]))
        os.replace(tmp_out, big_path)
    finally:
        if os.path.exists(tmp_out):
            try:
                os.unlink(tmp_out)
            except OSError:
                pass

    return {
        "new_max_row": new_max_row,
        "edited_rows": len(row_edits),
        "added_rows": len(new_rows_list),
        "reordered": first_shift_row is not None,
        "restored_formula_rows": restored_count,
        "refreshed_cached_rows": refreshed_count,
        "sst_count": total_s_refs,
        "sst_unique": len(sst_list),
        "ooxml_ok": True,
    }


# =============================================================================
# 数据读取快照（给前端渲染）
# =============================================================================

def load_full_snapshot(workspace: str) -> dict[str, Any]:
    big_path = os.path.join(workspace, REL_BIG_XLSX)
    small_path = os.path.join(workspace, REL_SMALL_DMG)
    if not os.path.exists(big_path):
        raise FileNotFoundError(f"找不到技能大表：{big_path}")

    file_sha = sha256_file(big_path)
    file_mtime = datetime.fromtimestamp(os.path.getmtime(big_path)).strftime("%Y-%m-%d %H:%M:%S")
    lock_info = check_excel_lock(big_path)
    p4_info = check_p4_fstat(workspace, [big_path, small_path])

    with zipfile.ZipFile(big_path, "r") as z:
        sst = ["".join(si.itertext()) for si in ET.fromstring(z.read("xl/sharedStrings.xml")).findall(f"{M}si")]
        s1_cells = parse_sheet_cells(z.read("xl/worksheets/sheet1.xml"), sst)
        s2_cells = parse_sheet_cells(z.read("xl/worksheets/sheet2.xml"), sst)
        s6_cells = parse_sheet_cells(z.read("xl/worksheets/sheet6.xml"), sst)

    params = load_numeric_params(s6_cells)

    spell_names: dict[str, dict[str, str]] = {}
    for rn, d in s1_cells.items():
        if rn < 10:
            continue
        sid = d.get("A", {}).get("val")
        if sid:
            spell_names[str(sid)] = {
                "name": str(d.get("B", {}).get("val") or ""),
                "ga": str(d.get("E", {}).get("val") or ""),
            }

    inputs_for_eval: dict[int, dict[str, Any]] = {}
    for rn, d in s2_cells.items():
        if rn < 12:
            continue
        aid = d.get("A", {}).get("val")
        if aid is None or str(aid).strip() == "":
            continue
        row_in = {c: info["val"] for c, info in d.items()}
        row_in["_has_gq_f"] = all(d.get(c, {}).get("has_f", False) for c in GQ_FORMULA_COLS)
        inputs_for_eval[rn] = row_in

    eval_res = evaluate_all_rows(inputs_for_eval, params)

    rows_out: list[dict[str, Any]] = []
    missing_formula_rows = 0
    warning_rows = 0
    hidden_clamp_rows = 0

    for rn in sorted(inputs_for_eval.keys()):
        d = s2_cells[rn]
        ev = eval_res[rn]
        ao = str(d.get("AO", {}).get("val") or "").strip()
        miss = [c for c in CORE_FORMULA_COLS if not d.get(c, {}).get("has_f", False)]
        if ao != "":
            miss.extend([c for c in GQ_FORMULA_COLS if not d.get(c, {}).get("has_f", False)])
        if miss:
            missing_formula_rows += 1
        bo_str = str(ev.get("BO") or "")
        if bo_str:
            warning_rows += 1
        if any(h["code"] == "NORMAL_CLAMP_HIGH" for h in ev["hints"]):
            hidden_clamp_rows += 1

        al_raw = d.get("AL", {}).get("val")
        al_key = norm_al_key(al_raw)
        rows_out.append({
            "orig_row": rn,
            "key": f"orig:{rn}",
            "A": int(float(d["A"]["val"])) if str(d["A"]["val"]).replace(".", "", 1).isdigit() else d["A"]["val"],
            "C": str(d.get("C", {}).get("val") or ""),
            "AL": al_key,
            "AM": str(d.get("AM", {}).get("val") or ""),
            "AN": str(d.get("AN", {}).get("val") or ""),
            "AO": ao,
            "AP": int(to_float(d.get("AP", {}).get("val"), 1)) if d.get("AP", {}).get("val") not in (None, "") else "",
            "AQ": to_float(d.get("AQ", {}).get("val"), 0.0),
            "AR": str(d.get("AR", {}).get("val") or ""),
            "AS": to_float(d.get("AS", {}).get("val"), 0.0),
            "AT": int(to_float(d.get("AT", {}).get("val"), 1)) if d.get("AT", {}).get("val") not in (None, "") else 1,
            "AU": int(to_float(d.get("AU", {}).get("val"), 1)) if d.get("AU", {}).get("val") not in (None, "") else 1,
            "AV": to_float(d.get("AV", {}).get("val"), 0.0),
            "AW": to_float(d.get("AW", {}).get("val"), 1.0),
            "AX": to_float(d.get("AX", {}).get("val"), 1.0),
            "AY": int(to_float(d.get("AY", {}).get("val"), 1)),
            "AH": to_float(d.get("AH", {}).get("val"), 0.0),
            "AI": to_float(d.get("AI", {}).get("val"), 0.0),
            "AJ": to_float(d.get("AJ", {}).get("val"), 0.0),
            "AK": to_float(d.get("AK", {}).get("val"), 0.0),
            "disk_G": to_float(d.get("G", {}).get("val"), 0.0),
            "disk_Q": to_float(d.get("Q", {}).get("val"), 0.0),
            "disk_B": to_float(d.get("B", {}).get("val"), 0.0),
            "missing_formulas": miss,
            "calc": {k: v for k, v in ev.items() if k != "hints"},
            "hints": ev["hints"],
            "spell_main_name": spell_names.get(al_key, {}).get("name", ""),
        })

    big_p4 = None
    for cf, info in p4_info.get("files", {}).items():
        if "Global_法宝战斗_技能.xlsx" in cf:
            big_p4 = info
            break
    small_p4 = None
    for cf, info in p4_info.get("files", {}).items():
        if "Global_伤害_ResSpellDmg.xlsx" in cf:
            small_p4 = info
            break

    return {
        "workspace": workspace,
        "big_path": big_path,
        "small_path": small_path,
        "file_sha256": file_sha,
        "file_mtime": file_mtime,
        "lock": lock_info,
        "p4": {
            "ok": p4_info["ok"],
            "error": p4_info["error"],
            "big": big_p4,
            "small": small_p4,
        },
        "summary": {
            "total_rows": len(rows_out),
            "missing_formula_rows": missing_formula_rows,
            "warning_rows": warning_rows,
            "hidden_clamp_rows": hidden_clamp_rows,
        },
        "params": params,
        "rows": rows_out,
    }


def run_export_pipeline(workspace: str, exporter_script: str | None) -> dict[str, Any]:
    big_path = os.path.join(workspace, REL_BIG_XLSX)
    small_path = os.path.join(workspace, REL_SMALL_DMG)
    tables_json = json.dumps({big_path: ["伤害"]}, ensure_ascii=False)

    cmd: list[str]
    if exporter_script and os.path.exists(exporter_script):
        cmd = [sys.executable, "-u", exporter_script, "--workspace", workspace, "run-pipeline", "--tables-json", tables_json]
    else:
        cli = os.path.expanduser("~/.local/bin/xyy-export")
        if os.path.exists(cli):
            cmd = [cli, "--workspace", workspace, "run-pipeline", "--tables-json", tables_json]
        else:
            return {"ok": False, "error": "找不到导表脚本 xyy_exporter.py 或 ~/.local/bin/xyy-export", "output": ""}

    t0 = time.time()
    r = subprocess.run(cmd, cwd=workspace, capture_output=True, text=True, timeout=180)
    elapsed = round(time.time() - t0, 2)
    combined = (r.stdout + "\n" + r.stderr).strip()
    big_errs = validate_xlsx_ooxml(big_path, is_small=False)
    small_errs = validate_xlsx_ooxml(small_path, is_small=True)
    ok = (r.returncode == 0) and (not big_errs) and (not small_errs)
    return {
        "ok": ok,
        "returncode": r.returncode,
        "elapsed": elapsed,
        "output": combined[-8000:],
        "ooxml_big_errors": big_errs,
        "ooxml_small_errors": small_errs,
    }


# =============================================================================
# HTTP 服务（仅监听 127.0.0.1 + Token 鉴权）
# =============================================================================

class ServerContext:
    def __init__(self, workspace: str, token: str, exporter_script: str | None, html_path: str):
        self.workspace = workspace
        self.token = token
        self.exporter_script = exporter_script
        self.html_path = html_path
        self.write_lock = threading.Lock()


def make_handler(ctx: ServerContext):
    class Handler(BaseHTTPRequestHandler):
        def log_message(self, format: str, *args: Any) -> None:
            return  # 静默标准访问日志，避免刷屏 Swift stdout

        def _send_json(self, code: int, obj: Any) -> None:
            raw = json.dumps(obj, ensure_ascii=False).encode("utf-8")
            self.send_response(code)
            self.send_header("Content-Type", "application/json; charset=utf-8")
            self.send_header("Content-Length", str(len(raw)))
            self.send_header("Cache-Control", "no-store")
            self.end_headers()
            self.wfile.write(raw)

        def _check_token(self) -> bool:
            if not ctx.token:
                return True
            hdr = self.headers.get("X-Token", "")
            if secrets.compare_digest(hdr, ctx.token):
                return True
            parsed = urllib.parse.urlparse(self.path)
            qs = urllib.parse.parse_qs(parsed.query)
            qtok = qs.get("token", [""])[0]
            return secrets.compare_digest(qtok, ctx.token)

        def do_GET(self) -> None:
            parsed = urllib.parse.urlparse(self.path)
            if parsed.path in ("/", "/index.html"):
                if not self._check_token():
                    self._send_json(403, {"error": "Invalid token"})
                    return
                try:
                    html = Path(ctx.html_path).read_bytes()
                    self.send_response(200)
                    self.send_header("Content-Type", "text/html; charset=utf-8")
                    self.send_header("Content-Length", str(len(html)))
                    self.send_header("Cache-Control", "no-store")
                    self.end_headers()
                    self.wfile.write(html)
                except Exception as exc:
                    self._send_json(500, {"error": f"index.html 读取失败: {exc}"})
                return

            if parsed.path == "/api/health":
                self._send_json(200, {"ok": True, "workspace": ctx.workspace})
                return

            if not self._check_token():
                self._send_json(403, {"error": "Forbidden"})
                return

            if parsed.path == "/api/data":
                try:
                    snap = load_full_snapshot(ctx.workspace)
                    self._send_json(200, snap)
                except Exception as exc:
                    self._send_json(500, {"error": str(exc)})
                return

            self._send_json(404, {"error": "Not found"})

        def do_POST(self) -> None:
            if not self._check_token():
                self._send_json(403, {"error": "Forbidden"})
                return
            parsed = urllib.parse.urlparse(self.path)
            length = int(self.headers.get("Content-Length", "0"))
            raw_body = self.rfile.read(length) if length > 0 else b"{}"
            try:
                body = json.loads(raw_body.decode("utf-8"))
            except Exception as exc:
                self._send_json(400, {"error": f"无效 JSON: {exc}"})
                return

            if parsed.path == "/api/save":
                with ctx.write_lock:
                    try:
                        big_path = os.path.join(ctx.workspace, REL_BIG_XLSX)
                        # 1. Excel 锁检测
                        lock = check_excel_lock(big_path)
                        if lock["locked"]:
                            self._send_json(409, {"error": "检测到 Excel 正在打开 Global_法宝战斗_技能.xlsx，请先关闭 Excel 再保存。"})
                            return
                        # 2. 并发 sha256 检测
                        exp_sha = body.get("expected_sha256")
                        cur_sha = sha256_file(big_path)
                        if exp_sha and exp_sha != cur_sha:
                            self._send_json(409, {"error": "磁盘上的大表已被外部修改（哈希已变化），请先点「刷新」同步最新内容后再保存。"})
                            return
                        # 3. P4 版本安全门禁（铁律 #9）
                        p4 = check_p4_fstat(ctx.workspace, [big_path])
                        big_p4 = next((v for k, v in p4.get("files", {}).items() if "Global_法宝战斗_技能.xlsx" in k), None)
                        p4_note = ""
                        if big_p4:
                            if big_p4.get("stale"):
                                self._send_json(
                                    409,
                                    {
                                        "error": f"大表落后远端版本（本地 #{big_p4.get('haveRev')} < 远端 #{big_p4.get('headRev')}），已拦截写盘！请先在 P4 拉新或安全合并后再保存。"
                                    },
                                )
                                return
                            if not big_p4.get("action") and not os.access(big_path, os.W_OK):
                                ok_ed, msg_ed = p4_edit_file(ctx.workspace, big_path)
                                if not ok_ed:
                                    self._send_json(409, {"error": f"大表只读且自动 p4 edit 失败：{msg_ed}"})
                                    return
                                p4_note = f"已自动 p4 edit：{msg_ed}"

                        # 4. 自动备份 + 纯字符串级 OOXML 写入 + 严格自检
                        bk_path = backup_big_xlsx(big_path)
                        save_report = apply_mutations_to_xlsx(big_path, body)
                        save_report["backup_path"] = bk_path
                        if p4_note:
                            save_report["p4_note"] = p4_note

                        # 5. 可选联动导表（不执行 p4 submit）
                        export_report = None
                        if body.get("also_export"):
                            export_report = run_export_pipeline(ctx.workspace, ctx.exporter_script)

                        fresh = load_full_snapshot(ctx.workspace)
                        self._send_json(200, {
                            "ok": True,
                            "save_report": save_report,
                            "export_report": export_report,
                            "snapshot": fresh,
                        })
                    except Exception as exc:
                        self._send_json(500, {"error": str(exc)})
                return

            if parsed.path == "/api/export":
                with ctx.write_lock:
                    try:
                        big_path = os.path.join(ctx.workspace, REL_BIG_XLSX)
                        lock = check_excel_lock(big_path)
                        if lock["locked"]:
                            self._send_json(409, {"error": "检测到 Excel 正在打开大表，建议先保存并关闭 Excel 再导表。"})
                            return
                        rep = run_export_pipeline(ctx.workspace, ctx.exporter_script)
                        self._send_json(200 if rep["ok"] else 500, rep)
                    except Exception as exc:
                        self._send_json(500, {"error": str(exc)})
                return

            if parsed.path == "/api/reveal":
                target = os.path.join(ctx.workspace, REL_BIG_XLSX)
                if os.path.exists(target):
                    subprocess.Popen(["open", "-R", target])
                self._send_json(200, {"ok": True})
                return

            self._send_json(404, {"error": "Not found"})

    return Handler


def run_self_test(workspace: str) -> int:
    """在临时目录复制真实大表，验证编辑、复制新增、拆独立段、调行序、OOXML 严格自检全链路。"""
    big_src = os.path.join(workspace, REL_BIG_XLSX)
    with tempfile.TemporaryDirectory(prefix="xyy_skill_dmg_test_") as td:
        tmp_big = os.path.join(td, "Global_法宝战斗_技能.xlsx")
        shutil.copy2(big_src, tmp_big)

        # 1. 测试原表零误差 + 诊断
        snap = load_full_snapshot(workspace)
        assert snap["summary"]["total_rows"] >= 600
        assert snap["summary"]["missing_formula_rows"] == 0
        print(f"[PASS] load_full_snapshot: {snap['summary']}")

        # 2. 在临时副本上测试：改参数 + 新增一行插在 R209 后 + 把 R645 移到 R210
        res = apply_mutations_to_xlsx(tmp_big, {
            "row_edits": {
                "207": {"AO": "普攻", "AX": 1.5},
                "208": {"AO": "普攻", "AX": 2.2},
                "209": {"AO": "普攻", "AX": 3.0},
            },
            "new_rows": [{
                "temp_id": "t_new_1",
                "clone_from_orig_row": 209,
                "A": 8103304,
                "C": "灵剑蓄力_4段_测试",
                "AL": "8103304",
                "AO": "技能",
                "AP": 5,
                "AV": 3.5,
                "AX": 1.2,
            }],
            "slot_ops": [
                {"op": "insert_after", "target_key": "orig:209", "temp_id": "t_new_1"},
                {"op": "move", "key": "orig:645", "target_key": "new:t_new_1", "position": "after"},
            ],
            "auto_fix_formulas": True,
        })
        errs = validate_xlsx_ooxml(tmp_big, is_small=False)
        assert not errs, f"OOXML errors: {errs}"
        # 检查新行位置与计算结果
        with zipfile.ZipFile(tmp_big, "r") as z:
            sst = ["".join(si.itertext()) for si in ET.fromstring(z.read("xl/sharedStrings.xml")).findall(f"{M}si")]
            s2 = parse_sheet_cells(z.read("xl/worksheets/sheet2.xml"), sst)
        assert s2[207]["A"]["val"] == "8103301" and s2[207]["B"]["val"] == "106.1", s2[207]["B"]
        assert s2[208]["A"]["val"] == "8103302" and s2[208]["B"]["val"] == "155.7", s2[208]["B"]
        assert s2[209]["A"]["val"] == "8103303" and s2[209]["B"]["val"] == "212.3", s2[209]["B"]
        assert s2[210]["A"]["val"] == "8103304" and s2[210]["B"]["has_f"] is True
        assert s2[211]["A"]["val"] == "8118301" and s2[211]["B"]["has_f"] is True
        print(f"[PASS] apply_mutations_to_xlsx + OOXML strict validation: {res}")
    return 0


def main() -> int:
    ap = argparse.ArgumentParser(description="XYY_Mac_Helper 技能数值调参台后端")
    ap.add_argument("--workspace", required=True, help="Perforce 工作区根目录")
    ap.add_argument("--port", type=int, default=0, help="监听端口（默认 0 自动分配）")
    ap.add_argument("--exporter-script", default="", help="xyy_exporter.py 路径")
    ap.add_argument("--no-token", action="store_true", help="关闭鉴权 Token（仅限本机调试）")
    ap.add_argument("--self-test", action="store_true", help="在临时副本上运行端到端写盘自测并退出")
    args = ap.parse_args()

    if args.self_test:
        return run_self_test(args.workspace)

    here = Path(__file__).resolve().parent
    html_path = str(here / "index.html")
    exp_script = args.exporter_script or str(here.parent / "exporter" / "xyy_exporter.py")
    token = "" if args.no_token else secrets.token_urlsafe(20)

    ctx = ServerContext(args.workspace, token, exp_script, html_path)
    srv = ThreadingHTTPServer(("127.0.0.1", args.port), make_handler(ctx))
    actual_port = srv.server_address[1]
    print("READY " + json.dumps({"port": actual_port, "token": token}, ensure_ascii=False), flush=True)
    try:
        srv.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        srv.server_close()
    return 0


if __name__ == "__main__":
    sys.exit(main())
