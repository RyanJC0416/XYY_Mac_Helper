#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""ProjectXYY macOS native exporter core (pure Python 3.9+ stdlib, zero external deps).

Serves three callers identically without duplicating logic:
  1. XYY_Mac_Helper native SwiftUI 灵枢导表台 (via subprocess + streaming JSON/logs)
  2. ~/.local/bin/xyy-export CLI
  3. mcp_server.py stdio MCP server for Antigravity / AI agents
"""
from __future__ import annotations

import argparse
import datetime
import json
import os
import re
import shutil
import stat
import subprocess
import sys
import tempfile
import time
import unicodedata
import xml.etree.ElementTree as ET
import zipfile
from typing import Callable, Optional

_RESOURCES_DIR = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
if _RESOURCES_DIR not in sys.path:
    sys.path.insert(0, _RESOURCES_DIR)
import p4_helper
try:
    import agent_event_log
except Exception:
    agent_event_log = None

BIN_FILES = ["data.bytes", "lan_chinese.bytes", "lan_english.bytes"]
_NS_MAIN = "http://schemas.openxmlformats.org/spreadsheetml/2006/main"
_NS_REL = "http://schemas.openxmlformats.org/officeDocument/2006/relationships"
_NS_PKG_REL = "http://schemas.openxmlformats.org/package/2006/relationships"


# ── Path & Environment Resolution ─────────────────────────────

def _extended_path_env() -> dict[str, str]:
    env = os.environ.copy()
    home = os.path.expanduser("~")
    extra_bins = [
        os.path.join(home, ".local", "bin"),
        "/usr/local/share/dotnet",
        "/opt/homebrew/bin",
        "/usr/local/bin",
        os.path.join(home, ".dotnet"),
    ]
    cur = env.get("PATH", "")
    parts = [p for p in cur.split(":") if p]
    for b in reversed(extra_bins):
        if b not in parts and os.path.isdir(b):
            parts.insert(0, b)
    env["PATH"] = ":".join(parts)
    if os.path.isdir("/usr/local/share/dotnet") and not env.get("DOTNET_ROOT"):
        env["DOTNET_ROOT"] = "/usr/local/share/dotnet"
    env.setdefault("DOTNET_ROLL_FORWARD", "Major")
    return env


def _find_p4_binary() -> str:
    return p4_helper.find_p4_binary()


def resolve_env(workspace: Optional[str] = None) -> dict[str, str]:
    candidates: list[str] = []
    for raw in (
        workspace,
        os.environ.get("XYY_WORKSPACE"),
    ):
        if raw and raw.strip():
            candidates.append(os.path.normpath(raw.strip()))

    # Fallback: ask `p4 info` for Client root
    if not any(os.path.isdir(os.path.join(c, "client", "dev", "design")) for c in candidates):
        try:
            cfg = p4_helper.resolve_p4_config()
            p4_env = p4_helper.build_p4_env(
                base_env=_extended_path_env(),
                port=cfg["port"],
                user=cfg["user"],
                client=cfg["client"],
                password=cfg["password"],
                binary=cfg["binary"],
            )
            cmd = [cfg["binary"]] + p4_helper.global_p4_flags(cfg["port"], cfg["user"], cfg["client"]) + ["info"]
            out = subprocess.check_output(
                cmd,
                env=p4_env,
                stdin=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
                timeout=5,
            ).decode("utf-8", errors="replace")
            for line in out.splitlines():
                if line.lower().startswith("client root:"):
                    cr = line.split(":", 1)[1].strip()
                    if cr:
                        candidates.append(os.path.normpath(cr))
        except Exception:
            pass

    ws_root = ""
    for c in candidates:
        if os.path.isdir(os.path.join(c, "client", "dev", "design")):
            ws_root = c
            break
    if not ws_root:
        ws_root = candidates[0] if candidates else os.getcwd()

    design_root = os.path.join(ws_root, "client", "dev", "design")
    unity_root = os.path.join(ws_root, "client", "unity")
    original_excel = os.path.join(design_root, "original_excel")
    excel_dir = os.path.join(design_root, "excel")
    bin_data_dir = os.path.join(unity_root, "Assets", "design", "public_output", "bin_data")
    merge_xml_dir = os.path.join(design_root, "output", "public_output", "merge_xml")

    script_dir = os.path.dirname(os.path.abspath(__file__))
    bundled_bincmd_dir = os.path.normpath(os.path.join(script_dir, "..", "bincmd", "macos-arm64"))
    out_bincmd_dir = os.path.join(design_root, "tools", "Output_BinTools", "macos-arm64")
    bincmd_exe = os.path.join(out_bincmd_dir, "BinCmd")

    return {
        "workspace_root": ws_root,
        "design_root": design_root,
        "unity_root": unity_root,
        "original_excel": original_excel,
        "excel_dir": excel_dir,
        "bin_data_dir": bin_data_dir,
        "merge_xml_dir": merge_xml_dir,
        "bincmd_dir": out_bincmd_dir,
        "bincmd_exe": bincmd_exe,
        "bundled_bincmd_dir": bundled_bincmd_dir,
    }


def _latest_bintools_src_mtime(ws_root: str) -> float:
    latest = 0.0
    for sub in ("BinCore", "BinCmd"):
        base = os.path.join(ws_root, "client", "dev", "tools", "BinTools", sub)
        if not os.path.isdir(base):
            continue
        for dirpath, dirnames, filenames in os.walk(base):
            dirnames[:] = [d for d in dirnames if d not in ("bin", "obj")]
            for fn in filenames:
                if fn.endswith((".cs", ".csproj")):
                    try:
                        mt = os.path.getmtime(os.path.join(dirpath, fn))
                        if mt > latest:
                            latest = mt
                    except OSError:
                        pass
    return latest


def ensure_bincmd_installed(env: dict[str, str], log: Callable[[str], None] = lambda _m: None) -> tuple[bool, str]:
    exe = env["bincmd_exe"]
    target_dir = env["bincmd_dir"]
    bundled = env["bundled_bincmd_dir"]
    bundled_exe = os.path.join(bundled, "BinCmd")
    dst_core = os.path.join(target_dir, "BinCore.dll")
    src_core = os.path.join(bundled, "BinCore.dll")

    needs_sync = not os.path.isfile(exe)
    if not needs_sync and os.path.isfile(src_core):
        if not os.path.isfile(dst_core) or os.path.getmtime(src_core) > os.path.getmtime(dst_core) + 1:
            needs_sync = True

    if needs_sync and os.path.isdir(bundled) and os.path.isfile(bundled_exe):
        os.makedirs(target_dir, exist_ok=True)
        for name in os.listdir(bundled):
            src = os.path.join(bundled, name)
            dst = os.path.join(target_dir, name)
            if os.path.isfile(src):
                shutil.copy2(src, dst)
        log(f"[sync] 已同步 macOS 原生 BinCmd 至 {target_dir}")

    latest_src = _latest_bintools_src_mtime(env["workspace_root"])
    needs_build = (
        (not os.path.isfile(exe))
        or (not os.path.isfile(dst_core))
        or (latest_src > os.path.getmtime(dst_core) + 1)
    )
    if needs_build:
        csproj = os.path.join(env["workspace_root"], "client", "dev", "tools", "BinTools", "BinCmd", "BinCmd.csproj")
        dotnet_bin = shutil.which("dotnet", path=_extended_path_env().get("PATH"))
        if os.path.isfile(csproj) and dotnet_bin:
            reason = "本地未找到 macOS BinCmd" if not os.path.isfile(exe) else "检测到 BinTools 源码更新"
            log(f"[build] {reason}，正在使用 {dotnet_bin} 编译 OSX-arm64...")
            os.makedirs(target_dir, exist_ok=True)
            proc = subprocess.run(
                [dotnet_bin, "build", csproj, "-c", "OSX-arm64", "-r", "osx-arm64", "-o", target_dir],
                env=_extended_path_env(),
                capture_output=True,
                text=True,
                timeout=180,
            )
            if proc.returncode != 0:
                tail = (proc.stderr or proc.stdout or "").strip()[-400:]
                return False, f"BinCmd 编译失败，请先在「Mac 适配 → BinTools 导表工具」打上 macOS 补丁后重试：\n{tail}"
            log(f"[build] 已自动编译 macOS 原生 BinCmd 至 {target_dir}")
        elif os.path.isfile(exe):
            log("[WARN] 检测到 BinTools 源码有更新，但本机未安装 .NET SDK，将继续使用现有 BinCmd（若遇新规则缺失请安装 .NET SDK 或更新 Helper）")
        else:
            return False, f"未找到 macOS 原生 BinCmd：{exe}（请先在「Mac 适配 → BinTools 导表工具」打补丁并安装 .NET SDK）"

    try:
        mode = os.stat(exe).st_mode
        if not (mode & stat.S_IXUSR):
            os.chmod(exe, mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)
    except OSError:
        pass
    return True, exe


# ── Pure-Stdlib OOXML Reader & Zero-Formula Writer ────────────

def _col_to_index(col: str) -> int:
    n = 0
    for ch in col:
        n = n * 26 + (ord(ch) - 64)
    return n


def _index_to_col(idx: int) -> str:
    out: list[str] = []
    while idx > 0:
        idx, rem = divmod(idx - 1, 26)
        out.append(chr(65 + rem))
    return "".join(reversed(out))


def _xml_escape(text: str) -> str:
    return (
        text.replace("&", "&amp;")
        .replace("<", "&lt;")
        .replace(">", "&gt;")
        .replace('"', "&quot;")
    )


def _read_shared_strings(z: zipfile.ZipFile) -> list[str]:
    if "xl/sharedStrings.xml" not in z.namelist():
        return []
    root = ET.fromstring(z.read("xl/sharedStrings.xml"))
    strings: list[str] = []
    for si in root:
        parts = []
        for el in si.iter():
            if el.tag.endswith("}t") or el.tag == "t":
                if el.text:
                    parts.append(el.text)
        strings.append("".join(parts))
    return strings


def _resolve_workbook_sheets(z: zipfile.ZipFile) -> list[tuple[str, str]]:
    rels_root = ET.fromstring(z.read("xl/_rels/workbook.xml.rels"))
    rid_map: dict[str, str] = {}
    for rel in rels_root:
        rid = rel.attrib.get("Id", "")
        tgt = rel.attrib.get("Target", "").lstrip("/")
        if tgt and not tgt.startswith("xl/"):
            tgt = "xl/" + tgt
        if rid and tgt:
            rid_map[rid] = tgt

    wb_root = ET.fromstring(z.read("xl/workbook.xml"))
    sheets: list[tuple[str, str]] = []
    for el in wb_root.iter():
        if el.tag.endswith("}sheet") or el.tag == "sheet":
            name = el.attrib.get("name", "")
            rid = None
            for k, v in el.attrib.items():
                if k == "r:id" or k.endswith("}id"):
                    rid = v
                    break
            if name and rid in rid_map and rid_map[rid] in z.namelist():
                sheets.append((name, rid_map[rid]))
    return sheets


def _extract_cell_text(cell_el: ET.Element, sst: list[str]) -> tuple[str, str]:
    """Return (kind, value_str) ignoring <f> formula completely and reading only cached value.
    kind is one of: 'n' (numeric), 'b' (boolean), 's' (string), 'empty'."""
    t = cell_el.attrib.get("t", "")
    v_el = None
    is_el = None
    for child in cell_el:
        tag = child.tag.split("}")[-1]
        if tag == "v":
            v_el = child
        elif tag == "is":
            is_el = child

    if t == "inlineStr" and is_el is not None:
        txt = "".join(el.text for el in is_el.iter() if (el.tag.endswith("}t") or el.tag == "t") and el.text)
        return ("s", txt) if txt != "" else ("empty", "")

    raw_v = v_el.text if (v_el is not None and v_el.text is not None) else ""
    if raw_v == "":
        return ("empty", "")

    if t == "s":
        try:
            s_val = sst[int(raw_v)]
            return ("s", s_val) if s_val != "" else ("empty", "")
        except Exception:
            return ("s", raw_v)
    if t == "str" or t == "e":
        return ("s", raw_v)
    if t == "b":
        return ("b", raw_v)
    return ("n", raw_v)


def _read_a2_from_sheet(z: zipfile.ZipFile, sheet_xml_path: str, sst: list[str]) -> str:
    raw = z.read(sheet_xml_path)
    # Fast scan for row 2 cell A2
    root = ET.fromstring(raw)
    for row in root.iter():
        if not (row.tag.endswith("}row") or row.tag == "row"):
            continue
        r_attr = row.attrib.get("r", "")
        if r_attr and int(r_attr) > 2:
            break
        if r_attr == "2":
            for c in row:
                if c.attrib.get("r") == "A2":
                    _kind, val = _extract_cell_text(c, sst)
                    return val.strip()
    return ""


def _wb_short_name(big_xlsx: str) -> str:
    base = os.path.splitext(os.path.basename(big_xlsx))[0]
    return re.sub(r"(?i)^global_", "", base)


def resolve_small_sheet_path(env: dict[str, str], big_xlsx: str, sheet_name: str, table_name: str) -> str:
    """Resolve exact small .xlsx path preserving any existing depot filename casing."""
    original_excel = env["original_excel"]
    excel_dir = env["excel_dir"]
    wb_short = _wb_short_name(big_xlsx)

    try:
        rel = os.path.relpath(os.path.realpath(big_xlsx), os.path.realpath(original_excel))
        parent_parts = [p for p in os.path.dirname(rel).split(os.sep) if p and p != "."]
    except ValueError:
        parent_parts = [os.path.basename(os.path.dirname(big_xlsx))]

    target_dir = os.path.join(excel_dir, *parent_parts, wb_short)
    if not os.path.isdir(target_dir):
        # Fallback search under excel/*/<wb_short>
        if os.path.isdir(excel_dir):
            for root, dirs, _files in os.walk(excel_dir):
                for d in dirs:
                    if d.lower() == wb_short.lower():
                        target_dir = os.path.join(root, d)
                        break
                if os.path.isdir(target_dir):
                    break

    expected_suffix = f"_{sheet_name}_{table_name}.xlsx".lower()
    table_suffix = f"_{table_name}.xlsx".lower()

    if os.path.isdir(target_dir):
        entries = sorted(os.listdir(target_dir))
        for fn in entries:
            if fn.startswith("~$"):
                continue
            if fn.lower().endswith(expected_suffix):
                return os.path.join(target_dir, fn)
        for fn in entries:
            if fn.startswith("~$"):
                continue
            if fn.lower().endswith(table_suffix):
                return os.path.join(target_dir, fn)

    return os.path.join(target_dir, f"global_{sheet_name}_{table_name}.xlsx")


def probe_workbook(env: dict[str, str], big_xlsx: str) -> list[dict]:
    if not os.path.isfile(big_xlsx) or os.path.basename(big_xlsx).startswith(("~$", "#")):
        return []
    sheets_out: list[dict] = []
    try:
        with zipfile.ZipFile(big_xlsx, "r") as z:
            sst = _read_shared_strings(z)
            for sname, spath in _resolve_workbook_sheets(z):
                if sname.startswith("#"):
                    continue
                a2 = _read_a2_from_sheet(z, spath, sst)
                if not a2 or not a2.startswith("Res"):
                    continue
                dest = resolve_small_sheet_path(env, big_xlsx, sname, a2)
                sheets_out.append({
                    "sheet_name": sname,
                    "table_name": a2,
                    "small_path": dest,
                    "small_exists": os.path.isfile(dest),
                })
    except Exception:
        return []
    return sheets_out


def _nfc_lower(s: str) -> str:
    return unicodedata.normalize("NFC", s).lower()


def _build_checked_out_map(pending_cls: Optional[list[dict]]) -> dict[str, str]:
    """Map normalized relative path under original_excel/ -> CL id."""
    mapping: dict[str, str] = {}
    marker = "/design/original_excel/"
    for item in (pending_cls or []):
        cl_id = str(item.get("cl", ""))
        for depot_path in item.get("big_excels", []):
            norm_dp = unicodedata.normalize("NFC", depot_path)
            idx = norm_dp.lower().find(marker)
            if idx >= 0:
                rel = norm_dp[idx + len(marker):].lstrip("/")
                mapping[_nfc_lower(rel)] = cl_id
    return mapping


def scan_workbooks(env: dict[str, str], pending_cls: Optional[list[dict]] = None) -> list[dict]:
    orig = env["original_excel"]
    if not os.path.isdir(orig):
        return []
    checked_out_map = _build_checked_out_map(pending_cls)
    results: list[dict] = []
    for root, dirs, files in os.walk(orig):
        dirs[:] = sorted(d for d in dirs if not d.startswith(("#", ".")))
        for fn in sorted(files):
            if fn.startswith(("~$", "#", ".")) or not fn.lower().endswith(".xlsx"):
                continue
            full = os.path.join(root, fn)
            rel = unicodedata.normalize("NFC", os.path.relpath(full, orig).replace("\\", "/"))
            category = rel.split("/")[0] if "/" in rel else ""
            sheets = probe_workbook(env, full)
            if sheets:
                co_cl = checked_out_map.get(_nfc_lower(rel), "")
                results.append({
                    "name": unicodedata.normalize("NFC", fn),
                    "path": full,
                    "rel_path": rel,
                    "category": category,
                    "sheets": sheets,
                    "checked_out": bool(co_cl),
                    "checked_out_cl": co_cl,
                })
    results.sort(key=lambda wb: (0 if wb["checked_out"] else 1, wb["category"].lower(), wb["name"].lower()))
    return results


def export_big_sheet_to_small(big_xlsx: str, sheet_name: str, dest_xlsx: str) -> dict:
    """Export one sheet from big workbook to a clean zero-formula small .xlsx."""
    if not os.path.isfile(big_xlsx):
        raise FileNotFoundError(f"大表不存在: {big_xlsx}")

    with zipfile.ZipFile(big_xlsx, "r") as z:
        sst_in = _read_shared_strings(z)
        sheets = dict(_resolve_workbook_sheets(z))
        if sheet_name not in sheets:
            raise ValueError(f"{os.path.basename(big_xlsx)} 中不存在切页 '{sheet_name}'")
        sh_root = ET.fromstring(z.read(sheets[sheet_name]))

    rows_data: dict[int, dict[int, tuple[str, str]]] = {}
    max_row = 1
    max_col = 1

    for row_el in sh_root.iter():
        if not (row_el.tag.endswith("}row") or row_el.tag == "row"):
            continue
        r_idx_str = row_el.attrib.get("r", "")
        r_idx = int(r_idx_str) if r_idx_str.isdigit() else (max_row + 1 if rows_data else 1)
        row_cells: dict[int, tuple[str, str]] = {}
        fallback_col = 0
        for c_el in row_el:
            if not (c_el.tag.endswith("}c") or c_el.tag == "c"):
                continue
            ref = c_el.attrib.get("r", "")
            m = re.match(r"^([A-Z]+)(\d+)$", ref)
            if m:
                c_idx = _col_to_index(m.group(1))
                r_idx = int(m.group(2))
            else:
                fallback_col += 1
                c_idx = fallback_col
            fallback_col = c_idx
            kind, val = _extract_cell_text(c_el, sst_in)
            if kind != "empty":
                row_cells[c_idx] = (kind, val)
                if c_idx > max_col:
                    max_col = c_idx
        if row_cells:
            rows_data[r_idx] = row_cells
            if r_idx > max_row:
                max_row = r_idx

    # Build clean sharedStrings & sheet1.xml (ZERO <f> formulas!)
    sst_out: list[str] = []
    sst_index: dict[str, int] = {}
    total_str_refs = 0

    def intern(s: str) -> int:
        idx = sst_index.get(s)
        if idx is None:
            idx = len(sst_out)
            sst_out.append(s)
            sst_index[s] = idx
        return idx

    sheet_rows_xml: list[str] = []
    for r_idx in sorted(rows_data):
        cells_xml: list[str] = []
        row_cells = rows_data[r_idx]
        for c_idx in sorted(row_cells):
            kind, val = row_cells[c_idx]
            ref = f"{_index_to_col(c_idx)}{r_idx}"
            if kind == "n":
                cells_xml.append(f'<c r="{ref}"><v>{_xml_escape(val)}</v></c>')
            elif kind == "b":
                cells_xml.append(f'<c r="{ref}" t="b"><v>{_xml_escape(val)}</v></c>')
            else:
                s_idx = intern(val)
                total_str_refs += 1
                cells_xml.append(f'<c r="{ref}" t="s"><v>{s_idx}</v></c>')
        sheet_rows_xml.append(f'<row r="{r_idx}">{"".join(cells_xml)}</row>')

    dim_ref = f"A1:{_index_to_col(max_col)}{max_row}"
    sheet1_xml = (
        '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
        f'<worksheet xmlns="{_NS_MAIN}">'
        f'<dimension ref="{dim_ref}"/>'
        f'<sheetData>{"".join(sheet_rows_xml)}</sheetData>'
        '</worksheet>'
    )
    sst_items = "".join(f'<si><t xml:space="preserve">{_xml_escape(s)}</t></si>' for s in sst_out)
    shared_strings_xml = (
        '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
        f'<sst xmlns="{_NS_MAIN}" count="{total_str_refs}" uniqueCount="{len(sst_out)}">{sst_items}</sst>'
    )
    workbook_xml = (
        '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
        f'<workbook xmlns="{_NS_MAIN}" xmlns:r="{_NS_REL}">'
        f'<sheets><sheet name="{_xml_escape(sheet_name)}" sheetId="1" r:id="rId1"/></sheets>'
        '</workbook>'
    )
    wb_rels_xml = (
        '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
        f'<Relationships xmlns="{_NS_PKG_REL}">'
        '<Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet1.xml"/>'
        '<Relationship Id="rId2" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/sharedStrings" Target="sharedStrings.xml"/>'
        '<Relationship Id="rId3" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/styles" Target="styles.xml"/>'
        '</Relationships>'
    )
    pkg_rels_xml = (
        '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
        f'<Relationships xmlns="{_NS_PKG_REL}">'
        '<Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="xl/workbook.xml"/>'
        '</Relationships>'
    )
    styles_xml = (
        '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
        f'<styleSheet xmlns="{_NS_MAIN}">'
        '<fonts count="1"><font><sz val="11"/><name val="Calibri"/></font></fonts>'
        '<fills count="2"><fill><patternFill patternType="none"/></fill><fill><patternFill patternType="gray125"/></fill></fills>'
        '<borders count="1"><border><left/><right/><top/><bottom/><diagonal/></border></borders>'
        '<cellStyleXfs count="1"><xf numFmtId="0" fontId="0" fillId="0" borderId="0"/></cellStyleXfs>'
        '<cellXfs count="1"><xf numFmtId="0" fontId="0" fillId="0" borderId="0" xfId="0"/></cellXfs>'
        '<cellStyles count="1"><cellStyle name="Normal" xfId="0" builtinId="0"/></cellStyles>'
        '</styleSheet>'
    )
    content_types_xml = (
        '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
        '<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">'
        '<Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>'
        '<Default Extension="xml" ContentType="application/xml"/>'
        '<Override PartName="/xl/workbook.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml"/>'
        '<Override PartName="/xl/worksheets/sheet1.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"/>'
        '<Override PartName="/xl/sharedStrings.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sharedStrings+xml"/>'
        '<Override PartName="/xl/styles.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.styles+xml"/>'
        '</Types>'
    )

    parts = {
        "[Content_Types].xml": content_types_xml.encode("utf-8"),
        "_rels/.rels": pkg_rels_xml.encode("utf-8"),
        "xl/workbook.xml": workbook_xml.encode("utf-8"),
        "xl/_rels/workbook.xml.rels": wb_rels_xml.encode("utf-8"),
        "xl/styles.xml": styles_xml.encode("utf-8"),
        "xl/sharedStrings.xml": shared_strings_xml.encode("utf-8"),
        "xl/worksheets/sheet1.xml": sheet1_xml.encode("utf-8"),
    }
    # Self-verify all XML parts before touching disk
    for raw_xml in parts.values():
        ET.fromstring(raw_xml)

    os.makedirs(os.path.dirname(dest_xlsx), exist_ok=True)
    if os.path.exists(dest_xlsx) and not os.access(dest_xlsx, os.W_OK):
        os.chmod(dest_xlsx, os.stat(dest_xlsx).st_mode | stat.S_IWUSR)

    tmp_path = f"{dest_xlsx}.tmp.{os.getpid()}"
    try:
        with zipfile.ZipFile(tmp_path, "w", zipfile.ZIP_DEFLATED) as out_z:
            for name, payload in parts.items():
                out_z.writestr(name, payload)
        with zipfile.ZipFile(tmp_path, "r") as check_z:
            bad = check_z.testzip()
            if bad is not None:
                raise RuntimeError(f"Zip CRC 校验失败: {bad}")
        ooxml_errs = validate_xlsx_ooxml(tmp_path, expect_zero_formulas=True)
        if ooxml_errs:
            raise RuntimeError("导出小表 OOXML 自检失败: " + "; ".join(ooxml_errs[:5]))
        os.replace(tmp_path, dest_xlsx)
    finally:
        if os.path.exists(tmp_path):
            try:
                os.remove(tmp_path)
            except OSError:
                pass

    return {
        "big_path": big_xlsx,
        "sheet_name": sheet_name,
        "small_path": dest_xlsx,
        "rows": len(rows_data),
        "cols": max_col,
        "shared_strings": len(sst_out),
        "formulas_written": 0,
    }


def validate_xlsx_ooxml(xlsx_path: str, expect_zero_formulas: bool = False) -> list[str]:
    """校验 .xlsx 的 OOXML 结构完整性（拦截 mc:Ignorable 缺命名空间、ContentType 错写、sharedStrings 错位、公式残留）。"""
    errors: list[str] = []
    if not os.path.isfile(xlsx_path):
        return [f"文件不存在: {xlsx_path}"]
    ns = {"m": _NS_MAIN}
    try:
        with zipfile.ZipFile(xlsx_path, "r") as zf:
            bad = zf.testzip()
            if bad is not None:
                errors.append(f"ZIP 损坏: {bad}")
            names = zf.namelist()
            if "[Content_Types].xml" not in names:
                errors.append("缺少 [Content_Types].xml")
            else:
                ct = zf.read("[Content_Types].xml").decode("utf-8", errors="replace")
                if "openxmlformats-officedocument.sharedStrings+xml" in ct:
                    errors.append("[Content_Types].xml 中 sharedStrings 漏写 spreadsheetml.")

            for n in names:
                if not (n.endswith(".xml") or n.endswith(".rels")):
                    continue
                raw = zf.read(n).decode("utf-8", errors="replace")
                try:
                    ET.fromstring(raw)
                except Exception as exc:
                    errors.append(f"XML 解析失败({n}): {exc}")
                    continue
                if re.search(r"xmlns:ns\d+=", raw):
                    errors.append(f"存在 ElementTree 自动前缀污染({n})")
                m_ign = re.search(r'mc:Ignorable="([^"]+)"', raw)
                if m_ign:
                    for prefix in m_ign.group(1).split():
                        if f"xmlns:{prefix}=" not in raw:
                            errors.append(f"mc:Ignorable({n}) 引用未声明命名空间 '{prefix}'")

            si_cnt: Optional[int] = None
            sst_count_attr: Optional[str] = None
            if "xl/sharedStrings.xml" in names:
                sst = ET.fromstring(zf.read("xl/sharedStrings.xml"))
                si_cnt = len(sst.findall("m:si", ns))
                u_attr = sst.attrib.get("uniqueCount")
                sst_count_attr = sst.attrib.get("count")
                if u_attr is not None and int(u_attr) != si_cnt:
                    errors.append(f"sharedStrings uniqueCount 不一致: attr={u_attr}, actual={si_cnt}")

            total_s = 0
            formula_cnt = 0
            for n in names:
                if not (n.startswith("xl/worksheets/sheet") and n.endswith(".xml")):
                    continue
                sh = ET.fromstring(zf.read(n))
                prev_r = 0
                seen_si: dict[str, str] = {}
                for row in sh.findall(".//m:sheetData/m:row", ns):
                    rn = int(row.attrib.get("r", "0"))
                    if rn <= prev_r:
                        errors.append(f"行号非递增({n}): {prev_r}->{rn}")
                    prev_r = rn
                    prev_c = 0
                    for c in row.findall("m:c", ns):
                        ref = c.attrib.get("r", "")
                        m_ref = re.match(r"^([A-Z]+)(\d+)$", ref)
                        if not m_ref or int(m_ref.group(2)) != rn:
                            errors.append(f"单元格坐标异常({n}): row={rn}, ref={ref}")
                        else:
                            cnum = _col_to_index(m_ref.group(1))
                            if cnum <= prev_c:
                                errors.append(f"列序非递增({n}): {ref}")
                            prev_c = cnum
                        if c.attrib.get("t") == "s":
                            total_s += 1
                            v = c.find("m:v", ns)
                            if si_cnt is None or v is None or v.text is None or not (0 <= int(v.text) < si_cnt):
                                errors.append(f"sharedStrings 索引越界({n} {ref})")
                        f_el = c.find("m:f", ns)
                        if f_el is not None:
                            formula_cnt += 1
                            if f_el.attrib.get("t") == "shared" and "ref" in f_el.attrib and "si" in f_el.attrib:
                                si_id = f_el.attrib["si"]
                                if si_id in seen_si:
                                    errors.append(f"共享公式 si 重复({n} {ref}): si={si_id}")
                                seen_si[si_id] = ref
            if sst_count_attr is not None and int(sst_count_attr) != total_s:
                errors.append(f"sharedStrings count 不一致: attr={sst_count_attr}, actual={total_s}")
            if expect_zero_formulas and formula_cnt > 0:
                errors.append(f"导出小表残留公式: {formula_cnt} 处")
    except Exception as exc:
        errors.append(f"打开 ZIP 失败: {exc}")
    return errors


# ── Perforce UTF-8 Helpers ────────────────────────────────────

def _run_p4(
    ws_root: str,
    args: list[str],
    stdin_text: Optional[str] = None,
    timeout: int = 60,
    _retried_auth: bool = False,
) -> tuple[int, str, str]:
    cfg = p4_helper.resolve_p4_config()
    p4_env = p4_helper.build_p4_env(
        base_env=_extended_path_env(),
        port=cfg["port"],
        user=cfg["user"],
        client=cfg["client"],
        password=cfg["password"],
        binary=cfg["binary"],
    )
    cmd = [cfg["binary"], "-d", ws_root] + p4_helper.global_p4_flags(cfg["port"], cfg["user"], cfg["client"]) + args
    run_kwargs = dict(
        capture_output=True,
        encoding="utf-8",
        errors="replace",
        env=p4_env,
        timeout=timeout,
    )
    if stdin_text is not None:
        run_kwargs["input"] = stdin_text
    else:
        run_kwargs["stdin"] = subprocess.DEVNULL
    proc = subprocess.run(cmd, **run_kwargs)
    if (
        proc.returncode != 0
        and not _retried_auth
        and cfg["password"]
        and p4_helper.is_p4_auth_error(proc.stderr + "\n" + proc.stdout)
    ):
        ok, _ = p4_helper.try_auto_login(
            binary=cfg["binary"],
            env=p4_env,
            port=cfg["port"],
            user=cfg["user"],
            password=cfg["password"],
            workspace=ws_root,
        )
        if ok:
            return _run_p4(ws_root, args, stdin_text=stdin_text, timeout=timeout, _retried_auth=True)
    return proc.returncode, proc.stdout, proc.stderr


def _run_p4_with_paths(ws_root: str, args: list[str], paths: list[str], timeout: int = 60) -> tuple[int, str, str]:
    if not paths:
        return 0, "", ""
    with tempfile.NamedTemporaryFile("w", encoding="utf-8", suffix=".txt", delete=False) as tf:
        tf.write("\n".join(paths) + "\n")
        arg_file = tf.name
    try:
        return _run_p4(ws_root, ["-x", arg_file] + args, timeout=timeout)
    finally:
        try:
            os.remove(arg_file)
        except OSError:
            pass


def check_sync(env: dict[str, str], paths: list[str]) -> dict:
    """Iron Rule #9: check haveRev == headRev on tracked files via p4 fstat."""
    ws_root = env["workspace_root"]
    if not paths:
        return {"up_to_date": [], "stale": [], "untracked": []}
    rc, out, err = _run_p4_with_paths(ws_root, ["fstat", "-T", "depotFile,clientFile,haveRev,headRev"], paths)
    up_to_date: list[dict] = []
    stale: list[dict] = []
    untracked: list[str] = []

    records: list[dict[str, str]] = []
    cur: dict[str, str] = {}
    for line in out.splitlines():
        s = line.strip()
        if not s:
            if cur:
                records.append(cur)
                cur = {}
        elif s.startswith("... "):
            k_v = s[4:].split(" ", 1)
            cur[k_v[0]] = k_v[1] if len(k_v) > 1 else ""
    if cur:
        records.append(cur)

    for line in err.splitlines():
        s = line.strip()
        if "no such file(s)" in s or "not on client" in s:
            untracked.append(s)

    seen_clients = set()
    for r in records:
        have = r.get("haveRev", "")
        head = r.get("headRev", "")
        cf = r.get("clientFile", "")
        df = r.get("depotFile", "")
        if cf:
            seen_clients.add(os.path.normpath(cf))
        item = {"depotFile": df, "clientFile": cf, "haveRev": have, "headRev": head}
        if not head:
            untracked.append(cf or df)
        elif have == head:
            up_to_date.append(item)
        else:
            stale.append(item)

    if rc != 0 and not records and err.strip():
        untracked.append(err.strip())

    return {"up_to_date": up_to_date, "stale": stale, "untracked": untracked}


def list_pending_cls(env: dict[str, str]) -> list[dict]:
    ws_root = env["workspace_root"]
    # Get current client & user from p4 set / info
    rc_i, out_i, _ = _run_p4(ws_root, ["info"])
    user = ""
    client = ""
    if rc_i == 0:
        for line in out_i.splitlines():
            if line.lower().startswith("user name:"):
                user = line.split(":", 1)[1].strip()
            elif line.lower().startswith("client name:"):
                client = line.split(":", 1)[1].strip()

    ch_args = ["changes", "-s", "pending", "-l"]
    if client:
        ch_args.extend(["-c", client])
    elif user:
        ch_args.extend(["-u", user])

    rc_c, out_c, _ = _run_p4(ws_root, ch_args)
    cl_descs: dict[str, str] = {"default": "默认变更集 (default)"}
    cur_cl = None
    cur_desc_lines: list[str] = []
    if rc_c == 0:
        for line in out_c.splitlines():
            m = re.match(r"^Change\s+(\d+)\s+on\s+", line)
            if m:
                if cur_cl:
                    cl_descs[cur_cl] = " ".join(cur_desc_lines).strip() or f"CL {cur_cl}"
                cur_cl = m.group(1)
                cur_desc_lines = []
            elif cur_cl and line.strip():
                cur_desc_lines.append(line.strip())
        if cur_cl:
            cl_descs[cur_cl] = " ".join(cur_desc_lines).strip() or f"CL {cur_cl}"

    rc_o, out_o, _ = _run_p4(ws_root, ["opened"])
    by_cl: dict[str, dict] = {}
    if rc_o == 0:
        for line in out_o.splitlines():
            s = line.strip()
            if not s:
                continue
            m = re.match(r"^(.+?)#(\d+|none)\s+-\s+(\S+)\s+(default change|change\s+(\d+))", s)
            if not m:
                continue
            depot_file = m.group(1)
            cl_id = "default" if m.group(4) == "default change" else m.group(5)
            bucket = by_cl.setdefault(cl_id, {
                "cl": cl_id,
                "description": cl_descs.get(cl_id, f"CL {cl_id}"),
                "big_excels": [],
                "small_excels": [],
                "other_count": 0,
                "has_data_bytes": False,
                "total_files": 0,
            })
            bucket["total_files"] += 1
            low = depot_file.lower()
            if "/design/original_excel/" in low and low.endswith(".xlsx"):
                bucket["big_excels"].append(depot_file)
            elif "/design/excel/" in low and low.endswith(".xlsx"):
                bucket["small_excels"].append(depot_file)
            else:
                bucket["other_count"] += 1
            if low.endswith(".bytes") and "/bin_data/" in low:
                bucket["has_data_bytes"] = True

    def _cl_sort_key(item: dict):
        has_xlsx = 0 if (item["big_excels"] or item["small_excels"]) else 1
        cl_num = -int(item["cl"]) if item["cl"].isdigit() else 1
        return (has_xlsx, cl_num)

    return sorted(by_cl.values(), key=_cl_sort_key)


def get_cl_excels(env: dict[str, str], cl_num: str) -> tuple[list[str], list[str]]:
    """Return (depot_paths, local_paths) for .xlsx files in a CL."""
    ws_root = env["workspace_root"]
    args = ["opened"] if cl_num == "default" else ["opened", "-c", cl_num]
    rc, out, _ = _run_p4(ws_root, args)
    if rc != 0:
        return [], []
    depots: list[str] = []
    for line in out.splitlines():
        s = line.strip()
        if cl_num == "default" and " default change " not in s:
            continue
        m = re.match(r"^(.+?)#(?:\d+|none)\s+-", s)
        if m and m.group(1).lower().endswith(".xlsx"):
            depots.append(m.group(1))
    if not depots:
        return [], []
    sync_info = check_sync(env, depots)
    locals_out: list[str] = []
    for item in sync_info["up_to_date"] + sync_info["stale"]:
        if item.get("clientFile"):
            locals_out.append(item["clientFile"])
    return depots, locals_out


def _resolve_auto_cl(env: dict[str, str], files: list[str]) -> str:
    """If selected big Excels are all checked out in a single numeric CL, reuse it; otherwise 'new'."""
    orig = os.path.realpath(env["original_excel"])
    checked_out_map = _build_checked_out_map(list_pending_cls(env))
    cl_candidates: set[str] = set()
    for fp in files:
        real_fp = os.path.realpath(fp)
        if real_fp.startswith(orig + os.sep) and real_fp.lower().endswith(".xlsx"):
            rel = unicodedata.normalize("NFC", os.path.relpath(real_fp, orig).replace("\\", "/"))
            cl_id = checked_out_map.get(_nfc_lower(rel), "")
            if cl_id.isdigit():
                cl_candidates.add(cl_id)
    if len(cl_candidates) == 1:
        return next(iter(cl_candidates))
    return "new"


def _create_or_edit_cl(env: dict[str, str], files: list[str], checkout_cl: Optional[str], cl_desc: str, log: Callable[[str], None]) -> Optional[str]:
    if not checkout_cl or not files:
        return None
    ws_root = env["workspace_root"]
    target_cl = _resolve_auto_cl(env, files) if checkout_cl == "auto" else checkout_cl
    if target_cl == "new":
        rc, spec, err = _run_p4(ws_root, ["change", "-o"])
        if rc != 0:
            log(f"[WARN] p4 change -o 失败: {err.strip()}")
            return None
        new_lines: list[str] = []
        in_desc = False
        for line in spec.splitlines():
            if line.startswith("Description:"):
                in_desc = True
                new_lines.append(f"Description:\n\t{cl_desc}")
                continue
            if in_desc:
                if line.startswith("\t"):
                    continue
                in_desc = False
            new_lines.append(line)
        rc2, out2, err2 = _run_p4(ws_root, ["change", "-i"], stdin_text="\n".join(new_lines) + "\n")
        m = re.search(r"Change\s+(\d+)", out2)
        if rc2 != 0 or not m:
            log(f"[WARN] 创建 CL 失败: {err2.strip() or out2.strip()}")
            return None
        target_cl = m.group(1)
        log(f"[OK] 已创建 CL {target_cl}")

    safe_files = [f for f in files if not f.lower().endswith(".bytes")]
    if safe_files:
        rc_e, out_e, err_e = _run_p4_with_paths(ws_root, ["edit", "-c", target_cl], safe_files)
        if rc_e != 0 and ("already opened" in (out_e + err_e).lower() or "currently opened" in (out_e + err_e).lower()):
            _run_p4_with_paths(ws_root, ["reopen", "-c", target_cl], safe_files)
        log(f"[OK] 已检出 {len(safe_files)} 个 Excel 至 CL {target_cl}（已排除 .bytes）")
    return target_cl


# ── Native BinCmd Runner ──────────────────────────────────────

def snapshot_bin_files(env: dict[str, str]) -> dict[str, dict]:
    snap: dict[str, dict] = {}
    bdir = env["bin_data_dir"]
    for bf in BIN_FILES:
        fp = os.path.join(bdir, bf)
        if os.path.isfile(fp):
            st = os.stat(fp)
            snap[bf] = {
                "exists": True,
                "size": st.st_size,
                "mtime_ns": st.st_mtime_ns,
                "mtime": datetime.datetime.fromtimestamp(st.st_mtime).strftime("%Y-%m-%d %H:%M:%S"),
                "writable": os.access(fp, os.W_OK),
            }
        else:
            snap[bf] = {"exists": False, "size": 0, "mtime_ns": 0, "mtime": "-", "writable": False}
    return snap


def _unlock_bin_outputs(env: dict[str, str], log: Callable[[str], None]):
    bdir = env["bin_data_dir"]
    if not os.path.isdir(bdir):
        return
    for bf in BIN_FILES:
        fp = os.path.join(bdir, bf)
        if os.path.isfile(fp) and not os.access(fp, os.W_OK):
            os.chmod(fp, os.stat(fp).st_mode | stat.S_IWUSR)
            log(f"[chmod] 已解除只读：{bf}")


def _clean_stale_bintools_outputs(env: dict[str, str], server_mode: bool = False):
    design_root = env["design_root"]
    if server_mode:
        # 仅在服务端模式清理服务端产物，避免普通客户端导表误删 PSP 依赖的 .svrbin
        dirs = (os.path.join(design_root, "tools", "Output_BinTools", "server_bin"),)
        ext_targets = ((os.path.join(design_root, "output", "server", "server_bin"), ".svrbin"),)
    else:
        dirs = (
            os.path.join(design_root, "tools", "Output_BinTools", "client_output", "lua_data", "data", "config_tmp"),
            os.path.join(design_root, "tools", "Output_BinTools", "client_output", "lua_data", "data", "config"),
        )
        ext_targets = ((os.path.join(design_root, "output", "public_output", "xml_data"), ".xml"),)
    for d in dirs:
        if os.path.isdir(d):
            for name in os.listdir(d):
                p = os.path.join(d, name)
                if os.path.isfile(p):
                    try:
                        os.remove(p)
                    except OSError:
                        pass
    for d, ext in ext_targets:
        if os.path.isdir(d):
            for root, _dirs, files in os.walk(d):
                for fn in files:
                    if fn.endswith(ext):
                        try:
                            os.remove(os.path.join(root, fn))
                        except OSError:
                            pass


def parse_bintools_lines(raw_lines: list[str]) -> dict:
    """Parse BinCmd stdout including indented ConsoleGUIHandler Build Log tree.
    Pairs PublicHelper.ErrorMsg's embedded newline (<path>\\n[Sheet:...]reason)
    so every Check/Data/Rule/Numerical/Config error carries its exact table filename.
    """
    fatal_errors: list[str] = []
    check_errors: list[str] = []
    check_error_details: list[str] = []
    warnings: list[str] = []

    in_build_log = False
    current_cat = ""
    current_is_check = False
    pending_file = ""
    pending_tag = ""
    last_table = ""

    def record_detail(cat: str, is_check: bool, table_part: str, detail_part: str):
        nonlocal last_table
        tbl = os.path.basename(table_part) if table_part else ""
        if tbl:
            last_table = tbl
        elif not tbl and last_table:
            tbl = last_table
        if tbl and detail_part:
            msg = f"[{cat}] {tbl} → {detail_part}"
        elif tbl:
            msg = f"[{cat}] {tbl}"
        else:
            msg = f"[{cat}] {detail_part}"
        target = check_error_details if is_check else fatal_errors
        if msg and msg not in target:
            target.append(msg)

    def flush_pending(detail: str = ""):
        nonlocal pending_file, pending_tag
        if pending_file:
            record_detail(current_cat or "Error", current_is_check, pending_file, detail)
            pending_file = ""
            pending_tag = ""
        elif detail:
            record_detail(current_cat or "Error", current_is_check, pending_tag, detail)
            pending_tag = ""
        elif pending_tag and current_cat:
            record_detail(current_cat, current_is_check, "", pending_tag)
            pending_tag = ""

    pipe_re = re.compile(r"^( *)\| (.*)$")

    for line in raw_lines:
        s = line.strip()
        if not in_build_log:
            if not s:
                continue
            if any(tok in s for tok in ("无法创建文件", "无法写入", "遇到错误", "Can't Open Config File", "Unhandled exception", "Fatal error", "生成client bianray bin遇到错误")):
                if s not in fatal_errors:
                    fatal_errors.append(s)
                continue
            if "停止转bin" in s or "excel数据检查出错误" in s:
                if s not in check_errors:
                    check_errors.append(s)
                continue
            if s == "构建日志:":
                in_build_log = True
                current_cat = ""
                current_is_check = False
                pending_file = ""
                pending_tag = ""
                last_table = ""
            continue

        # Inside 构建日志:
        if not s or line.startswith("Time Cost[") or line.startswith("Last MakeBin"):
            flush_pending()
            in_build_log = False
            continue

        pm = pipe_re.match(line)
        if pm:
            indent = len(pm.group(1))
            text = pm.group(2).strip()
            if indent <= 4:
                flush_pending()
                last_table = ""
                err_m = re.search(r"\((\d+)\s*Error\)", text)
                cat_name = re.sub(r"\(.*\)$", "", text).strip()
                current_cat = cat_name or text
                current_is_check = ("Check Error" in text)
                if err_m and int(err_m.group(1)) > 0:
                    if current_is_check:
                        if text not in check_errors:
                            check_errors.append(text)
                    elif text not in fatal_errors:
                        fatal_errors.append(text)
            elif indent <= 8:
                flush_pending()
                last_table = ""
                if any(tok in text for tok in (".xlsx", ".xls", ".xml", "/", "\\")):
                    pending_file = text
                else:
                    pending_tag = text
            else:
                if pending_file:
                    flush_pending()
                if any(tok in text for tok in (".xlsx", ".xls", ".xml", "/", "\\")):
                    pending_file = text
                else:
                    record_detail(current_cat or "Error", current_is_check, pending_tag or last_table, text)
        else:
            # Embedded newline continuation from PublicHelper.ErrorMsg.DumpMsg
            flush_pending(detail=s)

    flush_pending()
    return {
        "fatal_errors": fatal_errors,
        "check_errors": check_errors,
        "check_error_details": check_error_details,
        "warnings": warnings,
    }


def _exec_single_bincmd(
    env: dict[str, str],
    exe_path: str,
    server_mode: bool,
    stream: bool,
    log: Callable[[str], None],
) -> dict:
    _clean_stale_bintools_outputs(env, server_mode=server_mode)
    if not server_mode:
        _unlock_bin_outputs(env, log)

    pre_snap = snapshot_bin_files(env)
    cmd = [exe_path] + (["--server"] if server_mode else [])
    log(f"[...] 执行 macOS 原生 BinCmd ({'服务端 .svrbin' if server_mode else '客户端 data.bytes'} 模式)...")

    t0 = time.time()
    proc = subprocess.Popen(
        cmd,
        cwd=env["bincmd_dir"],
        stdin=subprocess.DEVNULL,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        env=_extended_path_env(),
    )

    raw_lines: list[str] = []
    assert proc.stdout is not None
    for raw in proc.stdout:
        line = raw.decode("utf-8", errors="replace").rstrip("\r\n")
        raw_lines.append(line)
        if stream and line.strip():
            if line.strip() == "| bat Error":
                continue
            log(f"  | {line}")
    rc = proc.wait(timeout=180)
    elapsed = round(time.time() - t0, 2)

    post_snap = snapshot_bin_files(env)
    for bf in BIN_FILES:
        pre = pre_snap.get(bf, {})
        post = post_snap.get(bf, {})
        post["touched"] = bool(
            post.get("exists")
            and (
                not pre.get("exists")
                or post.get("mtime_ns") != pre.get("mtime_ns")
                or post.get("size") != pre.get("size")
            )
        )

    parsed = parse_bintools_lines(raw_lines)
    fatal_errors: list[str] = parsed["fatal_errors"]
    check_errors: list[str] = parsed["check_errors"]
    check_error_details: list[str] = parsed["check_error_details"]
    warnings: list[str] = parsed["warnings"]

    joined_out = "\n".join(raw_lines)
    all_five_clean = all(
        f"{cat}(无Error)" in joined_out
        for cat in ("Config Error", "Rule Error", "Numerical Error", "Data Error", "Check Error")
    )
    bytes_touched = bool(post_snap.get("data.bytes", {}).get("touched"))

    if rc != 0 and not fatal_errors and not check_errors:
        if all_five_clean and (server_mode or bytes_touched):
            log("[INFO] 五类配置/规则校验均为 0 Error，data.bytes 已刷新（未检出的只读 .cs 辅助文件已跳过）")
        else:
            fatal_errors.append(f"BinCmd 退出码异常: {rc}")

    if not server_mode and not fatal_errors and not check_errors:
        if not bytes_touched:
            fatal_errors.append("BinCmd 未生成或更新 data.bytes（疑似静默写失败）")

    svr_cnt = 0
    if server_mode:
        svr_dir = os.path.join(env["design_root"], "output", "server", "server_bin")
        svr_cnt = sum(1 for fn in os.listdir(svr_dir) if fn.endswith(".svrbin")) if os.path.isdir(svr_dir) else 0
        if not fatal_errors and not check_errors and svr_cnt == 0:
            fatal_errors.append("BinCmd (--server) 未生成任何 .svrbin 文件")

    success = (len(fatal_errors) == 0 and len(check_errors) == 0 and (svr_cnt > 0 if server_mode else bytes_touched))
    if server_mode:
        log(f"[{'OK' if success else 'FAIL'}] BinCmd 服务端完成 ({elapsed}s): 生成 {svr_cnt} 个 .svrbin")
    else:
        log(f"[{'OK' if success else 'FAIL'}] BinCmd 客户端完成 ({elapsed}s): fatal={len(fatal_errors)}, check_errors={len(check_errors)}, data.bytes touched={bytes_touched}")
    return {
        "success": success,
        "returncode": rc,
        "fatal_errors": fatal_errors,
        "check_errors": check_errors,
        "check_error_details": check_error_details,
        "warnings": warnings,
        "generated_bytes": post_snap,
        "server_bin_count": svr_cnt,
        "elapsed": elapsed,
        "raw_lines": raw_lines,
    }


def run_bintools(
    env: dict[str, str],
    server_mode: bool = False,
    stream: bool = False,
    log: Callable[[str], None] = lambda _m: None,
) -> dict:
    ok, exe_or_err = ensure_bincmd_installed(env, log=log)
    if not ok:
        return {
            "success": False,
            "returncode": -1,
            "fatal_errors": [exe_or_err],
            "check_errors": [],
            "check_error_details": [],
            "generated_bytes": snapshot_bin_files(env),
            "elapsed": 0.0,
            "output_tail": "",
        }

    # 显式 --server 仅跑服务端；默认模式先跑客户端再自动跑服务端，与 Windows BinToolsV2 一致同时产出 data.bytes 和 .svrbin
    if server_mode:
        srv = _exec_single_bincmd(env, exe_or_err, server_mode=True, stream=stream, log=log)
        return {
            "success": srv["success"],
            "returncode": srv["returncode"],
            "fatal_errors": srv["fatal_errors"],
            "check_errors": srv["check_errors"],
            "check_error_details": srv["check_error_details"],
            "warnings": srv["warnings"],
            "generated_bytes": srv["generated_bytes"],
            "elapsed": srv["elapsed"],
            "output_tail": "\n".join(srv["raw_lines"][-80:]),
        }

    cli = _exec_single_bincmd(env, exe_or_err, server_mode=False, stream=stream, log=log)
    if not cli["success"]:
        return {
            "success": False,
            "returncode": cli["returncode"],
            "fatal_errors": cli["fatal_errors"],
            "check_errors": cli["check_errors"],
            "check_error_details": cli["check_error_details"],
            "warnings": cli["warnings"],
            "generated_bytes": cli["generated_bytes"],
            "elapsed": cli["elapsed"],
            "output_tail": "\n".join(cli["raw_lines"][-80:]),
        }

    srv = _exec_single_bincmd(env, exe_or_err, server_mode=True, stream=stream, log=log)
    total_elapsed = round(cli["elapsed"] + srv["elapsed"], 2)
    fatal_errors = cli["fatal_errors"] + [e for e in srv["fatal_errors"] if e not in cli["fatal_errors"]]
    check_errors = cli["check_errors"] + [e for e in srv["check_errors"] if e not in cli["check_errors"]]
    check_details = cli["check_error_details"] + [e for e in srv["check_error_details"] if e not in cli["check_error_details"]]
    warnings = cli["warnings"] + [w for w in srv["warnings"] if w not in cli["warnings"]]
    combined_lines = cli["raw_lines"] + srv["raw_lines"]
    success = cli["success"] and srv["success"]
    log(f"[{'OK' if success else 'FAIL'}] 全量导表完成 ({total_elapsed}s): 客户端 data.bytes 已刷新 + 服务端 {srv['server_bin_count']} 个 .svrbin")
    return {
        "success": success,
        "returncode": 0 if success else (srv["returncode"] or cli["returncode"]),
        "fatal_errors": fatal_errors,
        "check_errors": check_errors,
        "check_error_details": check_details,
        "warnings": warnings,
        "generated_bytes": cli["generated_bytes"],
        "elapsed": total_elapsed,
        "output_tail": "\n".join(combined_lines[-80:]),
    }


# ── Orchestrated Pipeline ─────────────────────────────────────

def run_pipeline_action(
    env: dict[str, str],
    cl: Optional[str] = None,
    selections: Optional[dict[str, list[str]]] = None,
    bintools_only: bool = False,
    skip_big_to_small: bool = False,
    skip_bintools: bool = False,
    checkout_cl: Optional[str] = None,
    cl_desc: str = "[config] export tables",
    ignore_stale: bool = False,
    server_mode: bool = False,
    stream: bool = False,
    log: Callable[[str], None] = lambda _m: None,
) -> dict:
    t0 = time.time()
    result: dict = {
        "success": False,
        "cl": cl,
        "sync_check": {"up_to_date": [], "stale": [], "untracked": []},
        "exported_small_sheets": [],
        "bintools": None,
        "checked_out_cl": None,
        "fatal_errors": [],
        "elapsed": 0.0,
    }

    target_files_to_check: list[str] = []
    if cl:
        _depots, locals_list = get_cl_excels(env, cl)
        if not locals_list and not bintools_only:
            result["fatal_errors"].append(f"CL {cl} 中未找到 .xlsx 文件")
            result["elapsed"] = round(time.time() - t0, 2)
            return result
        target_files_to_check.extend(locals_list)

    if selections:
        for big_path, sheet_names in selections.items():
            target_files_to_check.append(big_path)
            for sname in sheet_names:
                for probed in probe_workbook(env, big_path):
                    if probed["sheet_name"] == sname:
                        if os.path.isfile(probed["small_path"]):
                            target_files_to_check.append(probed["small_path"])

    # Iron Rule #9: check haveRev == headRev before modifying/exporting
    if target_files_to_check:
        dedup = list(dict.fromkeys(target_files_to_check))
        log(f"[...] 铁律 #9：核查 {len(dedup)} 个 Excel 的 Perforce 版本...")
        sync_res = check_sync(env, dedup)
        result["sync_check"] = sync_res
        if sync_res["stale"] and not ignore_stale:
            stale_names = [os.path.basename(s["clientFile"] or s["depotFile"]) + f" (#{s['haveRev']}/#{s['headRev']})" for s in sync_res["stale"]]
            msg = "发现过期 Excel（请先 p4 sync 再操作）：" + ", ".join(stale_names)
            log(f"[BLOCK] {msg}")
            result["fatal_errors"].append(msg)
            result["elapsed"] = round(time.time() - t0, 2)
            return result
        log(f"[OK] 版本校验通过：最新={len(sync_res['up_to_date'])}, 过期={len(sync_res['stale'])}")

    touched_excels: list[str] = []
    if not bintools_only and not skip_big_to_small:
        work_selections: dict[str, list[str]] = dict(selections or {})
        if cl and not work_selections:
            orig_dir = os.path.realpath(env["original_excel"])
            for lp in target_files_to_check:
                if os.path.realpath(lp).startswith(orig_dir + os.sep) and lp.lower().endswith(".xlsx"):
                    probed = probe_workbook(env, lp)
                    if probed:
                        work_selections[lp] = [p["sheet_name"] for p in probed]

        for big_path, sheet_names in work_selections.items():
            big_ooxml_errs = validate_xlsx_ooxml(big_path, expect_zero_formulas=False)
            if big_ooxml_errs:
                msg = f"大表 OOXML 结构损坏({os.path.basename(big_path)}): " + "; ".join(big_ooxml_errs[:4])
                result["fatal_errors"].append(msg)
                log(f"[BLOCK] {msg}")
                result["elapsed"] = round(time.time() - t0, 2)
                return result
            touched_excels.append(big_path)
            probed_map = {p["sheet_name"]: p for p in probe_workbook(env, big_path)}
            for sname in sheet_names:
                info = probed_map.get(sname)
                if not info:
                    msg = f"{os.path.basename(big_path)} 中未找到可导出的切页 '{sname}'"
                    result["fatal_errors"].append(msg)
                    log(f"[FAIL] {msg}")
                    result["elapsed"] = round(time.time() - t0, 2)
                    return result
                exp_res = export_big_sheet_to_small(big_path, sname, info["small_path"])
                result["exported_small_sheets"].append(exp_res)
                touched_excels.append(info["small_path"])
                log(f"[OK] 大表→小表(零公式): {os.path.basename(info['small_path'])} ({exp_res['rows']} 行)")

    if skip_bintools and not bintools_only:
        log("[OK] 已导出零公式小表，等待常驻 BinTools 服务自动增量刷新 data.bytes...")
        bin_ok = True
    else:
        bin_res = run_bintools(env, server_mode=server_mode, stream=stream, log=log)
        result["bintools"] = bin_res
        if bin_res["fatal_errors"]:
            result["fatal_errors"].extend(bin_res["fatal_errors"])
        bin_ok = bool(bin_res["success"])

    if bin_ok and checkout_cl and touched_excels:
        result["checked_out_cl"] = _create_or_edit_cl(env, touched_excels, checkout_cl, cl_desc, log)

    result["success"] = bool(len(result["fatal_errors"]) == 0 and bin_ok)
    result["elapsed"] = round(time.time() - t0, 2)
    return result


# ── CLI Entrypoint ────────────────────────────────────────────

def main(argv: Optional[list[str]] = None) -> int:
    parser = argparse.ArgumentParser(prog="xyy-export", description="ProjectXYY macOS 原生导表工具")
    parser.add_argument("--workspace", default=None, help="工作区根目录")
    sub = parser.add_subparsers(dest="cmd", required=True)

    p_scan = sub.add_parser("scan", help="扫描环境、BinCmd 状态、Pending CL 与大表清单")
    p_scan.add_argument("--json", action="store_true")

    p_sync = sub.add_parser("check-sync", help="校验 Excel 是否与 P4 #head 对齐（铁律 #9）")
    p_sync.add_argument("--cl", default=None)
    p_sync.add_argument("--files", nargs="*", default=[])
    p_sync.add_argument("--json", action="store_true")

    p_exp = sub.add_parser("export-sheets", help="大表切页无公式导出到小表")
    p_exp.add_argument("--big", required=True, help="大表路径")
    p_exp.add_argument("--sheets", nargs="*", default=None, help="指定切页名，留空则导出全部可导切页")
    p_exp.add_argument("--out-dir", default=None, help="可选覆盖输出目录（测试用）")
    p_exp.add_argument("--json", action="store_true")

    p_bin = sub.add_parser("run-bintools", help="运行 macOS 原生 osx-arm64 BinCmd")
    p_bin.add_argument("--server", action="store_true")
    p_bin.add_argument("--stream", action="store_true")
    p_bin.add_argument("--json", action="store_true")

    p_run = sub.add_parser("run-pipeline", help="执行完整导表管线")
    p_run.add_argument("--cl", default=None)
    p_run.add_argument("--tables-json", default=None, help='JSON dict: {"/path/big.xlsx": ["sheet1"]}')
    p_run.add_argument("--bintools-only", action="store_true")
    p_run.add_argument("--skip-big-to-small", action="store_true")
    p_run.add_argument("--skip-bintools", action="store_true")
    p_run.add_argument("--checkout-cl", default=None, help='CL 编号或 "new"')
    p_run.add_argument("--cl-desc", default="[config] table update")
    p_run.add_argument("--ignore-stale", action="store_true")
    p_run.add_argument("--server", action="store_true")
    p_run.add_argument("--stream", action="store_true")
    p_run.add_argument("--json", action="store_true")

    args = parser.parse_args(argv)
    env = resolve_env(args.workspace)

    stream_mode = bool(getattr(args, "stream", False))
    agent_tracked = args.cmd in ("export-sheets", "run-bintools", "run-pipeline", "check-sync")

    def _infer_level(msg: str) -> str:
        up = msg.upper()
        if "[FAIL]" in up or "[ERROR]" in up or "[BLOCK]" in up or "FATAL" in up:
            return "FAIL"
        if "[WARN]" in up:
            return "WARN"
        if "[OK]" in up:
            return "OK"
        return "INFO"

    def cli_log(msg: str):
        if agent_tracked and agent_event_log is not None and msg:
            agent_event_log.emit_agent_event(
                module="exporter",
                action=args.cmd,
                event="log",
                level=_infer_level(msg),
                message=msg,
            )
        if stream_mode or not getattr(args, "json", False):
            print(msg, flush=True)

    if agent_tracked and agent_event_log is not None:
        detail = ""
        if args.cmd == "run-pipeline" and getattr(args, "cl", None):
            detail = f" --cl {args.cl}"
        elif args.cmd == "export-sheets" and getattr(args, "big", None):
            detail = f" {os.path.basename(args.big)}"
        agent_event_log.emit_agent_event(
            module="exporter",
            action=args.cmd,
            event="start",
            level="INFO",
            message=f"▶ xyy-export {args.cmd}{detail}",
        )

    if args.cmd == "scan":
        ok, exe_or_err = ensure_bincmd_installed(env, log=lambda m: print(m, file=sys.stderr, flush=True))
        pending_cls = list_pending_cls(env)
        payload = {
            "env": env,
            "bincmd_ready": ok,
            "bincmd_status": exe_or_err,
            "bin_files": snapshot_bin_files(env),
            "pending_cls": pending_cls,
            "workbooks": scan_workbooks(env, pending_cls=pending_cls),
        }
        print(json.dumps(payload, ensure_ascii=False, indent=2))
        return 0

    if args.cmd == "check-sync":
        paths = list(args.files or [])
        if args.cl:
            _depots, locals_list = get_cl_excels(env, args.cl)
            paths.extend(locals_list)
        res = check_sync(env, list(dict.fromkeys(paths)))
        ok = not res["stale"]
        if agent_event_log is not None:
            agent_event_log.emit_agent_event(
                module="exporter",
                action="check-sync",
                event="result",
                level="OK" if ok else "FAIL",
                message=f"同步检查：最新 {len(res['up_to_date'])} · 过期 {len(res['stale'])}",
                success=ok,
            )
        print(json.dumps(res, ensure_ascii=False, indent=2))
        return 0 if ok else 1

    if args.cmd == "export-sheets":
        big_ooxml_errs = validate_xlsx_ooxml(args.big, expect_zero_formulas=False)
        if big_ooxml_errs:
            if agent_event_log is not None:
                agent_event_log.emit_agent_event(
                    module="exporter",
                    action="export-sheets",
                    event="result",
                    level="FAIL",
                    message=f"大表 OOXML 校验失败（{len(big_ooxml_errs)} 项）：{big_ooxml_errs[0]}",
                    success=False,
                )
            print(json.dumps({"exported": [], "ooxml_errors": big_ooxml_errs}, ensure_ascii=False, indent=2))
            return 1
        probed = probe_workbook(env, args.big)
        wanted = set(args.sheets) if args.sheets else {p["sheet_name"] for p in probed}
        exported = []
        for p in probed:
            if p["sheet_name"] not in wanted:
                continue
            dest = p["small_path"]
            if args.out_dir:
                os.makedirs(args.out_dir, exist_ok=True)
                dest = os.path.join(args.out_dir, os.path.basename(dest))
            exported.append(export_big_sheet_to_small(args.big, p["sheet_name"], dest))
        if agent_event_log is not None:
            ok = bool(exported)
            agent_event_log.emit_agent_event(
                module="exporter",
                action="export-sheets",
                event="result",
                level="OK" if ok else "FAIL",
                message=f"切页导出完成：共 {len(exported)} 张小表（{os.path.basename(args.big)}）",
                success=ok,
            )
        print(json.dumps({"exported": exported}, ensure_ascii=False, indent=2))
        return 0 if exported else 1

    if args.cmd == "run-bintools":
        res = run_bintools(env, server_mode=args.server, stream=args.stream, log=cli_log)
        if agent_event_log is not None:
            ok = bool(res.get("success"))
            fe = len(res.get("fatal_errors") or [])
            ce = len(res.get("check_errors") or [])
            elapsed = res.get("elapsed", 0)
            msg = (
                f"BinTools 完成（0 Error，耗时 {elapsed:.1f}s，data.bytes 已更新）"
                if ok
                else f"BinTools 失败（fatal={fe}, check_errors={ce}，耗时 {elapsed:.1f}s）"
            )
            agent_event_log.emit_agent_event(
                module="exporter",
                action="run-bintools",
                event="result",
                level="OK" if ok else "FAIL",
                message=msg,
                success=ok,
            )
        if args.json:
            print("__JSON_RESULT__=" + json.dumps(res, ensure_ascii=False) if stream_mode else json.dumps(res, ensure_ascii=False, indent=2))
        return 0 if res["success"] else 1

    if args.cmd == "run-pipeline":
        sel = json.loads(args.tables_json) if args.tables_json else None
        res = run_pipeline_action(
            env,
            cl=args.cl,
            selections=sel,
            bintools_only=args.bintools_only,
            skip_big_to_small=args.skip_big_to_small,
            skip_bintools=args.skip_bintools,
            checkout_cl=args.checkout_cl,
            cl_desc=args.cl_desc,
            ignore_stale=args.ignore_stale,
            server_mode=args.server,
            stream=args.stream,
            log=cli_log,
        )
        if agent_event_log is not None:
            ok = bool(res.get("success"))
            elapsed = res.get("elapsed", 0)
            cl_tag = f" CL {res.get('checked_out_cl')}" if res.get("checked_out_cl") else ""
            msg = (
                f"导表管线完成{cl_tag}（耗时 {elapsed:.1f}s）"
                if ok
                else f"导表管线失败（{'; '.join((res.get('fatal_errors') or ['校验不通过'])[:2])}）"
            )
            agent_event_log.emit_agent_event(
                module="exporter",
                action="run-pipeline",
                event="result",
                level="OK" if ok else "FAIL",
                message=msg,
                success=ok,
            )
        if args.json:
            print("__JSON_RESULT__=" + json.dumps(res, ensure_ascii=False) if stream_mode else json.dumps(res, ensure_ascii=False, indent=2))
        return 0 if res["success"] else 1

    return 1


if __name__ == "__main__":
    raise SystemExit(main())
