#!/usr/bin/env python3
"""
Mac-native Perforce Release Merge engine for XYY_Mac_Helper (⌘3 提交工具 · Release 合入).

Pure Python 3.9+ stdlib module reusing `xyy_submit.py` (`P4Runner`, `EventEmitter`,
`SubmitControlFence`, bundled arm64 `p4` with `-Mj -ztag -C utf8`).

Key safety guarantees:
1. Sparse Release workspace isolation: explicit `-c <merge_client>` + cwd=<merge_root>,
   hard-asserting target client/root never matches or overlaps the main dev workspace.
2. Fast non-blocking status detection: `changes -l -m N` + range-scoped
   `interchanges <src>/...@<min_cl>,#head <dst>/...` (~0.7s instead of ~5.6s unbounded).
3. Multi-CL same-file overlap protection: blocks Pending-only mode on overlapping files;
   auto-submit mode runs strictly ascending per CL (`integ -> resolve -> verify -> submit`).
4. Post-merge NodeCanvas BT `.asset` `_serializedGraph` single-line JSON integrity check
   + P4 conflict-marker scan before submit.
5. Hard Agent/CLI submit red-line gate: `--auto-submit` requires `XYY_HELPER_INTERNAL=1`
   (injected exclusively by XYY_Mac_Helper.app GUI).
"""
from __future__ import annotations

import json
import os
import re
import socket
import sys
import time
from datetime import datetime
from typing import Any, Optional

_RES_DIR = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
if _RES_DIR not in sys.path:
    sys.path.insert(0, _RES_DIR)
import p4_helper  # noqa: E402

# ---------------------------------------------------------------------------
# Constants & Matchers
# ---------------------------------------------------------------------------

TAPD_PATTERNS = [
    re.compile(r"\[(?:STORY|BUG|TASK|REQ|TAPD)\s*[:#-]?\s*\d+\]", re.IGNORECASE),
    re.compile(r"(?:--story|--bug|--task|entry_id)\s*[:=]\s*\d+", re.IGNORECASE),
    re.compile(r"\b(?:TAPD|STORY|BUG|TASK)[#:\s-]+\d{5,}\b", re.IGNORECASE),
]

BINARY_EXTENSIONS = {
    ".xlsx", ".xls", ".xlsm", ".xlsb", ".bytes", ".svrbin", ".bin", ".dat",
    ".uasset", ".umap", ".unitypackage", ".bundle", ".ab",
    ".png", ".jpg", ".jpeg", ".tga", ".psd", ".exr", ".hdr", ".dds", ".ktx", ".astc",
    ".fbx", ".obj", ".blend", ".max", ".mb", ".ma",
    ".wav", ".mp3", ".ogg", ".bnk", ".wem", ".mp4", ".mov", ".webm",
    ".dll", ".so", ".dylib", ".a", ".lib", ".exe", ".pdb", ".zip", ".7z", ".gz",
}

CONFLICT_MARKERS = (
    ">>>> ORIGINAL",
    "==== THEIRS",
    "==== YOURS",
    "<<<<",
)


def escape_p4_path(path: str) -> str:
    """Convert a depot or local path into a safe single-escaped P4 arg (no double-escaping %40 -> %2540)."""
    return p4_helper.to_p4_file_arg(path)


def local_host_candidates(info: Optional[dict[str, Any]] = None) -> set[str]:
    cands: set[str] = set()
    raw_names = [socket.gethostname()]
    try:
        raw_names.append(socket.getfqdn())
    except Exception:
        pass
    if info:
        ch = str(info.get("clientHost") or "").strip()
        if ch:
            raw_names.append(ch)
    for name in raw_names:
        low = name.strip().lower()
        if not low:
            continue
        cands.add(low)
        if low.endswith(".local"):
            cands.add(low[:-6])
        else:
            cands.add(low + ".local")
        short = low.split(".", 1)[0]
        if short:
            cands.add(short)
    return cands


def is_local_client_host(host: str, local_hosts: set[str], root: str = "") -> bool:
    h = (host or "").strip().lower()
    if h:
        if h in local_hosts:
            return True
        if h.endswith(".local") and h[:-6] in local_hosts:
            return True
        if h.split(".", 1)[0] in local_hosts:
            return True
        return False
    # Empty host field in Perforce means any host; use POSIX root as Mac locality heuristic
    return root.startswith("/")


def stream_short_name(stream: str) -> str:
    s = (stream or "").strip().rstrip("/")
    if not s:
        return ""
    return s.rsplit("/", 1)[-1]


def extract_tapd_tags(desc: str) -> list[str]:
    text = desc or ""
    tags: list[str] = []
    seen: set[str] = set()
    for pat in TAPD_PATTERNS:
        for m in pat.finditer(text):
            tok = m.group(0).strip()
            key = tok.lower()
            if key not in seen:
                seen.add(key)
                tags.append(tok)
    return tags


def is_art_only_path(depot_or_rel: str) -> bool:
    norm = (depot_or_rel or "").replace("\\", "/").lower()
    return "/artonly/" in norm or norm.startswith("artonly/")


def is_binary_file(depot_path: str, p4_type: str = "") -> bool:
    t = (p4_type or "").lower()
    if "binary" in t or "ubinary" in t or "apple" in t:
        return True
    _, ext = os.path.splitext((depot_path or "").lower())
    return ext in BINARY_EXTENSIONS


def is_bt_asset_path(depot_path: str) -> bool:
    low = (depot_path or "").lower()
    if not low.endswith(".asset"):
        return False
    return "/bt/" in low or "/bt_" in low or "/ai/" in low or "behaviour" in low or "behavior" in low


def _paths_overlap(a: str, b: str) -> bool:
    if not a or not b:
        return False
    na = os.path.realpath(os.path.abspath(a))
    nb = os.path.realpath(os.path.abspath(b))
    if na == nb:
        return True
    try:
        common = os.path.commonpath([na, nb])
        return common == na or common == nb
    except ValueError:
        return False


def _format_unix_time(ts_raw: Any) -> str:
    try:
        ts = int(ts_raw)
        if ts <= 0:
            return ""
        return datetime.fromtimestamp(ts).strftime("%m-%d %H:%M")
    except Exception:
        return ""


def _parse_rev_int(rev_str: Any) -> int:
    s = str(rev_str or "").strip().lstrip("#")
    try:
        return int(s)
    except Exception:
        return 0


def _clean_original_desc(desc: str) -> str:
    lines = []
    for raw in (desc or "").splitlines():
        s = raw.rstrip()
        if s.strip() == "[Submit By SubmitTool]":
            continue
        lines.append(s)
    while lines and not lines[-1].strip():
        lines.pop()
    return "\n".join(lines).strip()


def build_merge_description(
    original_desc: str,
    source_stream: str,
    source_cl: str,
    target_stream: str,
    original_author: str,
) -> str:
    """Official p4merge_tool compatible description format."""
    src_short = stream_short_name(source_stream) or "dev"
    dst_short = stream_short_name(target_stream) or target_stream
    cleaned = _clean_original_desc(original_desc)
    suffix = f"[MERGE] {src_short}@{source_cl} -> {dst_short} (p4merge_tool, 原提交人 {original_author})"
    if cleaned:
        return f"{cleaned}\n{suffix}"
    return suffix


# ---------------------------------------------------------------------------
# Post-merge Integrity Verification (NodeCanvas BT JSON + Conflict Markers)
# ---------------------------------------------------------------------------

def validate_bt_asset_json(local_path: str) -> tuple[bool, str]:
    """
    Verify NodeCanvas BehaviourTree `.asset` `_serializedGraph` single-line JSON integrity.
    Returns (ok, message). Non-BT `.asset` files pass cleanly.
    """
    if not os.path.isfile(local_path):
        return True, ""
    try:
        with open(local_path, "r", encoding="utf-8", errors="replace") as f:
            content = f.read()
    except OSError as e:
        return False, f"无法读取文件进行校验: {e}"

    for marker in CONFLICT_MARKERS:
        if marker in content:
            return False, f"检测到未解决冲突标记 ({marker})"

    if "_serializedGraph:" not in content and "_graphSource:" not in content:
        return True, ""

    lines = content.splitlines()
    raw_val_parts: list[str] = []
    found_idx = -1
    base_indent = 0
    for idx, line in enumerate(lines):
        m = re.match(r"^(\s*)_serializedGraph:\s*(.*)$", line)
        if m:
            found_idx = idx
            base_indent = len(m.group(1))
            raw_val_parts.append(m.group(2))
            break

    # If _serializedGraph is empty, verify YAML _graphSource structure (modern NodeCanvas Unity YAML format)
    if found_idx < 0 or not (raw_val_parts[0] if raw_val_parts else "").strip():
        if "_graphSource:" in content:
            node_count = len(re.findall(r"^\s*-\s+_position:", content, flags=re.MULTILINE))
            if not content.lstrip().startswith("%YAML"):
                return False, "行为树 YAML 头部缺失 (%YAML)"
            return True, f"BT YAML 结构合法（nodes≈{node_count}）"
        return True, ""

    # Gather wrapped YAML scalar continuation lines if present
    for nxt in lines[found_idx + 1:]:
        if not nxt.strip():
            break
        cur_indent = len(nxt) - len(nxt.lstrip(" "))
        if cur_indent <= base_indent:
            break
        # Stop if next sibling YAML key appears
        if re.match(r"^\s*[A-Za-z_][A-Za-z0-9_]*:\s*", nxt) and not raw_val_parts[0].startswith(("'", '"')):
            break
        raw_val_parts.append(nxt.strip())

    raw_scalar = " ".join(p for p in raw_val_parts if p is not None).strip()
    if not raw_scalar or raw_scalar in ("''", '""', "null", "~"):
        return True, ""

    json_str = raw_scalar
    if len(raw_scalar) >= 2 and raw_scalar[0] == "'" and raw_scalar[-1] == "'":
        # YAML single-quoted string: '' represents a literal '
        json_str = raw_scalar[1:-1].replace("''", "'")
    elif len(raw_scalar) >= 2 and raw_scalar[0] == '"' and raw_scalar[-1] == '"':
        # YAML/JSON double-quoted string
        try:
            json_str = json.loads(raw_scalar)
        except Exception:
            json_str = raw_scalar[1:-1].replace('\\"', '"').replace("\\\\", "\\")

    try:
        parsed = json.loads(json_str)
    except Exception as e:
        return False, f"_serializedGraph JSON 解析失败: {e}"

    if not isinstance(parsed, dict):
        return False, "_serializedGraph 根节点不是 JSON 对象"
    if "nodes" in parsed and not isinstance(parsed["nodes"], list):
        return False, "_serializedGraph.nodes 不是数组"
    return True, f"BT JSON 合法（nodes={len(parsed.get('nodes', [])) if isinstance(parsed.get('nodes'), list) else 0}）"


def scan_text_conflict_markers(local_path: str) -> Optional[str]:
    if not os.path.isfile(local_path):
        return None
    try:
        if os.path.getsize(local_path) > 15 * 1024 * 1024:
            return None
        with open(local_path, "rb") as f:
            head = f.read(4096)
            if b"\x00" in head:
                return None
            rest = f.read()
        text = (head + rest).decode("utf-8", errors="replace")
    except OSError:
        return None
    for marker in CONFLICT_MARKERS:
        if marker in text:
            return marker
    return None


# ---------------------------------------------------------------------------
# Helpers for Stream & Client Inspection
# ---------------------------------------------------------------------------

def _list_user_clients(p4: Any, user: str, local_hosts: set[str], current_client: str = "") -> list[dict[str, Any]]:
    if not user:
        return []
    recs = p4.run_json(["clients", "-u", user], allow_fail=True)
    items: list[dict[str, Any]] = []
    for rec in recs:
        cname = str(rec.get("client") or "").strip()
        if not cname:
            continue
        root = str(rec.get("Root") or "").strip()
        host = str(rec.get("Host") or "").strip()
        stream = str(rec.get("Stream") or "").strip()
        line_end = str(rec.get("LineEnd") or "").strip()
        is_local = is_local_client_host(host, local_hosts, root=root)
        items.append({
            "name": cname,
            "root": root,
            "host": host,
            "stream": stream,
            "line_end": line_end,
            "is_local_host": is_local,
        })
    items.sort(key=lambda x: (0 if x["is_local_host"] else 1, 0 if x["name"] == current_client else 1, x["name"].lower()))
    return items


def _stream_sort_key(rec: dict[str, Any]) -> tuple[int, str, int]:
    name = str(rec.get("name") or rec.get("Name") or stream_short_name(str(rec.get("stream") or rec.get("Stream") or "")))
    # Extract YYYY_MM_DD or YYYYMMDD date tokens to sort newest releases first
    m = re.search(r"(\d{4})[_-]?(\d{2})[_-]?(\d{2})", name)
    date_num = int(f"{m.group(1)}{m.group(2)}{m.group(3)}") if m else 0
    upd = 0
    try:
        upd = int(rec.get("update") or rec.get("Update") or 0)
    except Exception:
        pass
    return (date_num, name.lower(), upd)


def _fetch_streams(p4: Any, pattern: str) -> list[dict[str, Any]]:
    recs = p4.run_json(["streams", pattern], allow_fail=True)
    out: list[dict[str, Any]] = []
    for rec in recs:
        s = str(rec.get("Stream") or "").strip()
        if not s:
            continue
        out.append({
            "stream": s,
            "name": str(rec.get("Name") or stream_short_name(s)),
            "type": str(rec.get("Type") or ""),
            "parent": str(rec.get("Parent") or ""),
            "options": str(rec.get("Options") or ""),
            "update": int(rec.get("Update") or 0) if str(rec.get("Update") or "").isdigit() else 0,
        })
    return out


def _describe_cl(p4: Any, cl: str) -> dict[str, Any]:
    recs = p4.run_json(["describe", "-s", str(cl)], allow_fail=True)
    if not recs:
        return {}
    rec = recs[0]
    if rec.get("severity", 0) >= 3 and "change" not in rec:
        return {}
    files: list[dict[str, Any]] = []
    idx = 0
    while f"depotFile{idx}" in rec:
        files.append({
            "depotFile": str(rec.get(f"depotFile{idx}", "")),
            "action": str(rec.get(f"action{idx}", "")),
            "rev": _parse_rev_int(rec.get(f"rev{idx}", 0)),
            "type": str(rec.get(f"type{idx}", "")),
        })
        idx += 1
    return {
        "change": str(rec.get("change") or cl),
        "user": str(rec.get("user") or ""),
        "client": str(rec.get("client") or ""),
        "time": int(rec.get("time") or 0) if str(rec.get("time") or "").isdigit() else 0,
        "status": str(rec.get("status") or ""),
        "desc": str(rec.get("desc") or ""),
        "files": files,
    }


def _make_merge_runner(base_p4: Any, target_client: str, target_root: str) -> Any:
    cls = type(base_p4)
    return cls(
        workspace=target_root,
        p4port=base_p4.p4port,
        p4user=base_p4.p4user,
        p4client=target_client,
        p4password=base_p4.p4password,
        p4bin=base_p4.p4bin,
    )


def _assert_workspace_isolated(
    main_client: str,
    main_root: str,
    target_client: str,
    target_root: str,
    target_stream: str,
    target_client_stream: str,
    is_local: bool,
) -> list[str]:
    errs: list[str] = []
    if not target_client:
        errs.append("未选择目标 Release 合入 Workspace")
        return errs
    if main_client and target_client.lower() == main_client.lower():
        errs.append(f"安全拦截：合入 Workspace 不能与主开发工作区 ({main_client}) 相同，请使用独立轻量 Release Workspace")
    if not is_local:
        errs.append(f"所选 Workspace ({target_client}) 属于其他机器，无法在本机执行合入")
    if not target_root or not target_root.startswith("/"):
        errs.append(f"所选 Workspace ({target_client}) 根路径 ({target_root}) 非本机 POSIX 路径")
    elif main_root and _paths_overlap(main_root, target_root):
        errs.append(f"安全拦截：合入根目录 ({target_root}) 与主开发工作区 ({main_root}) 重叠")
    if target_stream and target_client_stream and target_client_stream.rstrip("/") != target_stream.rstrip("/"):
        errs.append(
            f"Workspace ({target_client}) 绑定的 Stream 为 {target_client_stream}，与目标 Stream ({target_stream}) 不一致"
        )
    return errs


# ---------------------------------------------------------------------------
# Subcommand 1: merge-meta
# ---------------------------------------------------------------------------

def cmd_merge_meta(p4: Any) -> dict[str, Any]:
    info = p4.get_info()
    user = str(info.get("userName") or p4.p4user or "")
    main_client = str(info.get("clientName") or p4.p4client or "")
    main_root = str(info.get("clientRoot") or p4.workspace or "")
    local_host = str(info.get("clientHost") or socket.gethostname())
    local_hosts = local_host_candidates(info)

    rel_streams = _fetch_streams(p4, "//xyy_project/release_*")
    rel_streams.sort(key=_stream_sort_key, reverse=True)

    dev_streams = _fetch_streams(p4, "//xyy_project/dev*")
    # Put //xyy_project/dev first, then dev_design, then others by name
    def _dev_rank(item: dict[str, Any]) -> tuple[int, str]:
        s = item["stream"]
        if s == "//xyy_project/dev":
            return (0, s)
        if s == "//xyy_project/dev_design":
            return (1, s)
        if s == "//xyy_project/dev_program":
            return (2, s)
        return (3, s.lower())

    dev_streams.sort(key=_dev_rank)
    if not any(x["stream"] == "//xyy_project/dev" for x in dev_streams):
        dev_streams.insert(0, {
            "stream": "//xyy_project/dev",
            "name": "dev",
            "type": "development",
            "parent": "//xyy_project/trunk",
            "options": "",
            "update": 0,
        })

    workspaces = _list_user_clients(p4, user, local_hosts, current_client=main_client)

    default_parent = os.path.dirname(main_root.rstrip("/")) if main_root.startswith("/") else ""
    if not default_parent or default_parent == "/":
        default_parent = os.path.join(os.path.expanduser("~"), "WorkSpace")

    return {
        "success": True,
        "p4user": user,
        "local_host": local_host,
        "main_client": main_client,
        "main_root": main_root,
        "main_stream": str(info.get("clientStream") or ""),
        "default_merge_parent_dir": default_parent,
        "source_streams": dev_streams,
        "target_streams": rel_streams,
        "workspaces": workspaces,
    }


# ---------------------------------------------------------------------------
# Subcommand 2: merge-create-client
# ---------------------------------------------------------------------------

def cmd_merge_create_client(
    p4: Any,
    target_stream: str,
    client_name: str = "",
    root_dir: str = "",
) -> dict[str, Any]:
    target_stream = (target_stream or "").strip().rstrip("/")
    if not target_stream.startswith("//"):
        return {"success": False, "error": f"非法目标 Stream: {target_stream}"}

    info = p4.get_info()
    user = str(info.get("userName") or p4.p4user or "").strip()
    main_client = str(info.get("clientName") or p4.p4client or "").strip()
    main_root = str(info.get("clientRoot") or p4.workspace or "").strip()
    local_host = str(info.get("clientHost") or socket.gethostname()).strip()
    if not user:
        return {"success": False, "error": "无法识别当前 P4 用户名"}

    s_short = stream_short_name(target_stream)
    safe_short = re.sub(r"[^A-Za-z0-9_.-]+", "_", s_short)
    final_name = (client_name or "").strip() or f"{user}_Mac_{safe_short}_merge"
    if not re.match(r"^[A-Za-z0-9_.-]+$", final_name):
        return {"success": False, "error": f"Workspace 名称包含非法字符: {final_name}"}
    if main_client and final_name.lower() == main_client.lower():
        return {"success": False, "error": "不能覆盖当前主开发 Workspace"}

    default_parent = os.path.dirname(main_root.rstrip("/")) if main_root.startswith("/") else ""
    if not default_parent or default_parent == "/":
        default_parent = os.path.join(os.path.expanduser("~"), "WorkSpace")
    final_root = os.path.expanduser((root_dir or "").strip()) or os.path.join(default_parent, f"XYY_Merge_{safe_short}")
    final_root = os.path.abspath(final_root)

    if main_root and _paths_overlap(main_root, final_root):
        return {
            "success": False,
            "error": f"安全拦截：轻量工作区目录 ({final_root}) 与主工作区 ({main_root}) 存在嵌套或重叠，请换一个独立目录",
        }

    # Check if client already exists
    local_hosts = local_host_candidates(info)
    existing = _list_user_clients(p4, user, local_hosts, current_client=main_client)
    for item in existing:
        if item["name"].lower() == final_name.lower():
            return {
                "success": False,
                "error": f"Workspace {final_name} 已存在（Stream: {item['stream']}, Root: {item['root']}），请直接在下拉列表选择或更换名称",
            }

    os.makedirs(final_root, exist_ok=True)
    spec_lines = [
        f"Client:\t{final_name}",
        f"Owner:\t{user}",
        f"Host:\t{local_host}",
        "Description:",
        f"\tSparse Release merge workspace for {target_stream} (created by XYY_Mac_Helper; zero full sync).",
        f"Root:\t{final_root}",
        "Options:\tnoallwrite noclobber nocompress unlocked nomodtime rmdir",
        "SubmitOptions:\tsubmitunchanged",
        "LineEnd:\tlocal",
        f"Stream:\t{target_stream}",
        "",
    ]
    _, out, err = p4.run_text(["client", "-i"], stdin_text="\n".join(spec_lines), timeout=30)
    combined = (out + "\n" + err).strip()
    return {
        "success": True,
        "client": {
            "name": final_name,
            "root": final_root,
            "host": local_host,
            "stream": target_stream,
            "line_end": "local",
            "is_local_host": True,
        },
        "message": f"已创建轻量 Release Workspace {final_name}（零全量 sync）",
        "raw": combined,
    }


# ---------------------------------------------------------------------------
# Subcommand 3: merge-candidates
# ---------------------------------------------------------------------------

def _scan_pending_merges(base_p4: Any, target_client: str, target_root: str, user: str) -> dict[str, str]:
    """Return {source_cl: pending_target_cl} for pending CLs on target_client."""
    if not target_client:
        return {}
    mp4 = _make_merge_runner(base_p4, target_client, target_root if os.path.isdir(target_root) else base_p4.workspace)
    args = ["changes", "-s", "pending", "-l", "-c", target_client]
    if user:
        args.extend(["-u", user])
    recs = mp4.run_json(args, allow_fail=True)
    # Also verify which pending CLs actually have opened files
    opened_recs = mp4.run_json(["opened"], allow_fail=True)
    opened_cls = {str(r.get("change") or "") for r in opened_recs if "depotFile" in r}

    mapping: dict[str, str] = {}
    pat = re.compile(r"\[MERGE\]\s+[A-Za-z0-9_.-]+@(\d+)\s*->")
    for rec in recs:
        pcl = str(rec.get("change") or "").strip()
        if not pcl or (opened_cls and pcl not in opened_cls):
            continue
        desc = str(rec.get("desc") or "")
        for m in pat.finditer(desc):
            mapping[m.group(1)] = pcl
    return mapping


def cmd_merge_candidates(
    p4: Any,
    source_stream: str,
    target_stream: str,
    target_client: str = "",
    limit: int = 50,
    author: str = "",
) -> dict[str, Any]:
    t0 = time.time()
    src = (source_stream or "//xyy_project/dev").strip().rstrip("/")
    dst = (target_stream or "").strip().rstrip("/")
    if not src.startswith("//") or not dst.startswith("//"):
        return {"success": False, "error": "请先选择有效的源 Stream 与目标 Stream"}

    limit = max(10, min(int(limit or 50), 200))
    info = p4.get_info()
    cur_user = str(info.get("userName") or p4.p4user or "")

    # 1. Fast submitted CL list (~70ms)
    chg_args = ["changes", "-l", "-m", str(limit), "-s", "submitted"]
    if author:
        chg_args.extend(["-u", author])
    chg_args.append(f"{src}/...")
    chg_recs = p4.run_json(chg_args, allow_fail=True)

    raw_cls: list[dict[str, Any]] = []
    min_cl_int: Optional[int] = None
    for rec in chg_recs:
        cid = str(rec.get("change") or "").strip()
        if not cid.isdigit():
            continue
        cint = int(cid)
        if min_cl_int is None or cint < min_cl_int:
            min_cl_int = cint
        raw_cls.append(rec)

    # 2. Range-scoped `interchanges` (~670ms vs 5.6s unbounded!)
    unmerged_set: set[str] = set()
    interchanges_ok = False
    interchanges_err = ""
    if min_cl_int is not None:
        ic_args = ["interchanges", f"{src}/...@{min_cl_int},#head", f"{dst}/..."]
        ic_recs = p4.run_json(ic_args, timeout=25, allow_fail=True)
        err_msgs = []
        for rec in ic_recs:
            cid = str(rec.get("change") or "").strip()
            if cid.isdigit():
                unmerged_set.add(cid)
            elif rec.get("severity", 0) >= 3 and rec.get("data"):
                txt = str(rec.get("data")).strip()
                if "already integrated" not in txt.lower():
                    err_msgs.append(txt)
        if err_msgs:
            interchanges_err = "; ".join(err_msgs[:2])
        else:
            interchanges_ok = True

    # 3. Pending CL detection on target merge workspace (~35ms)
    pending_map: dict[str, str] = {}
    if target_client:
        target_root = ""
        c_recs = p4.run_json(["clients", "-u", cur_user], allow_fail=True) if cur_user else []
        for cr in c_recs:
            if str(cr.get("client") or "").lower() == target_client.lower():
                target_root = str(cr.get("Root") or "")
                break
        pending_map = _scan_pending_merges(p4, target_client, target_root, cur_user)

    items: list[dict[str, Any]] = []
    for rec in raw_cls:
        cid = str(rec.get("change") or "").strip()
        desc = str(rec.get("desc") or "").strip()
        one_line = " ".join(desc.splitlines()).strip()
        short_desc = one_line[:110] + ("…" if len(one_line) > 110 else "")
        tapd_tags = extract_tapd_tags(desc)
        pending_cl = pending_map.get(cid, "")

        if pending_cl:
            merge_status = "pending"
        elif not interchanges_ok:
            merge_status = "unknown"
        elif cid in unmerged_set:
            merge_status = "unmerged"
        else:
            merge_status = "merged"

        ts_val = int(rec.get("time") or 0) if str(rec.get("time") or "").isdigit() else 0
        items.append({
            "cl": cid,
            "user": str(rec.get("user") or ""),
            "client": str(rec.get("client") or ""),
            "time": ts_val,
            "date_str": _format_unix_time(ts_val),
            "desc": desc,
            "short_desc": short_desc or "（无描述）",
            "has_tapd": bool(tapd_tags),
            "tapd_tags": tapd_tags,
            "merge_status": merge_status,
            "pending_cl": pending_cl,
            "is_mine": bool(cur_user and str(rec.get("user") or "").lower() == cur_user.lower()),
        })

    return {
        "success": True,
        "source_stream": src,
        "target_stream": dst,
        "target_client": target_client,
        "interchanges_ok": interchanges_ok,
        "interchanges_error": interchanges_err,
        "elapsed_ms": int((time.time() - t0) * 1000),
        "items": items,
    }


# ---------------------------------------------------------------------------
# Subcommand 4: merge-preflight
# ---------------------------------------------------------------------------

def cmd_merge_preflight(
    p4: Any,
    source_stream: str,
    target_stream: str,
    target_client: str,
    cl_list: list[str],
    mode: str = "pending",
    exclude_art_only: bool = True,
    allow_no_tapd: bool = False,
) -> dict[str, Any]:
    src = (source_stream or "//xyy_project/dev").strip().rstrip("/")
    dst = (target_stream or "").strip().rstrip("/")
    ordered_cls = sorted({str(c).strip() for c in cl_list if str(c).strip().isdigit()}, key=lambda x: int(x))

    blocking_errors: list[str] = []
    warnings: list[str] = []

    if not ordered_cls:
        blocking_errors.append("请至少勾选 1 个待合入的源 CL")

    info = p4.get_info()
    cur_user = str(info.get("userName") or p4.p4user or "")
    main_client = str(info.get("clientName") or p4.p4client or "")
    main_root = str(info.get("clientRoot") or p4.workspace or "")
    local_hosts = local_host_candidates(info)

    # Locate target client spec & check hard isolation
    clients = _list_user_clients(p4, cur_user, local_hosts, current_client=main_client)
    target_meta = next((c for c in clients if c["name"].lower() == (target_client or "").lower()), None)
    if target_meta is None:
        blocking_errors.append(f"找不到目标 Workspace: {target_client or '（未选）'}")
        target_root = ""
    else:
        target_root = target_meta["root"]
        blocking_errors.extend(_assert_workspace_isolated(
            main_client=main_client,
            main_root=main_root,
            target_client=target_meta["name"],
            target_root=target_root,
            target_stream=dst,
            target_client_stream=target_meta["stream"],
            is_local=target_meta["is_local_host"],
        ))

    # Check currently opened files in target merge client
    existing_opened_count = 0
    existing_opened_paths: set[str] = set()
    if target_meta is not None and not blocking_errors:
        mp4 = _make_merge_runner(p4, target_meta["name"], target_root if os.path.isdir(target_root) else p4.workspace)
        opened_recs = mp4.run_json(["opened"], allow_fail=True)
        for orec in opened_recs:
            df = str(orec.get("depotFile") or "")
            if df:
                existing_opened_count += 1
                existing_opened_paths.add(df.lower())
        if existing_opened_count > 0:
            warnings.append(
                f"目标 Workspace ({target_meta['name']}) 当前已有 {existing_opened_count} 个未提交打开文件，合入时请注意避免同文件冲突"
            )

    # Describe all selected CLs
    src_prefix = src + "/"
    dst_prefix = dst + "/"
    cl_descs: list[dict[str, Any]] = []
    all_target_files_esc: list[str] = []
    rel_to_cls: dict[str, list[str]] = {}
    excluded_art_only_count = 0

    for cl in ordered_cls:
        d = _describe_cl(p4, cl)
        if not d:
            blocking_errors.append(f"无法读取 CL {cl} 的详细信息（可能不存在或无权限）")
            continue
        if d.get("status") != "submitted":
            blocking_errors.append(f"CL {cl} 状态为 {d.get('status') or 'unknown'}，仅支持合入已提交 CL")
        cl_descs.append(d)

        tapd_tags = extract_tapd_tags(d.get("desc", ""))
        if not tapd_tags and not allow_no_tapd:
            blocking_errors.append(f"CL {cl} 缺少 TAPD 单号（如 [STORY/BUG/TASK xxx]），如需强制合入请勾选「允许无单号合入」")

        for f in d.get("files", []):
            df = f["depotFile"]
            if not df.startswith(src_prefix):
                continue
            rel = df[len(src_prefix):]
            if exclude_art_only and is_art_only_path(rel):
                excluded_art_only_count += 1
                continue
            rel_to_cls.setdefault(rel, []).append(cl)
            dst_file = dst_prefix + rel
            all_target_files_esc.append(escape_p4_path(dst_file))

    # Multi-CL same-file overlap detection
    overlap_files = sorted([rel for rel, cids in rel_to_cls.items() if len(cids) > 1])
    if overlap_files:
        sample = ", ".join(os.path.basename(x) for x in overlap_files[:4])
        more = f" 等 {len(overlap_files)} 个文件" if len(overlap_files) > 4 else ""
        if mode == "pending":
            blocking_errors.append(
                f"多 CL 触及同一文件（{sample}{more}）：仅合至 Pending CL 模式会相互覆盖/冲突，请分次合入或使用「合入并直接提交」按 CL 升序逐一提交"
            )
        else:
            warnings.append(
                f"勾选的多个 CL 触及同一文件（{sample}{more}），自动提交模式将严格按 CL 升序逐个 integ -> resolve -> 校验 -> submit"
            )

    # Batch query `p4 integrated` + `p4 files` on target stream to detect intermediate unmerged CLs
    unique_dst_esc = sorted(set(all_target_files_esc))
    target_head_rev: dict[str, int] = {}
    max_integ_from_rev: dict[str, int] = {}

    if unique_dst_esc:
        file_recs = p4.run_batched_json(["files"], unique_dst_esc, allow_fail=True, timeout=30)
        for frec in file_recs:
            tf = str(frec.get("depotFile") or "")
            if tf and frec.get("action") != "delete":
                target_head_rev[tf.lower()] = _parse_rev_int(frec.get("rev", 0))

        integ_recs = p4.run_batched_json(["integrated"], unique_dst_esc, allow_fail=True, timeout=30)
        for irec in integ_recs:
            to_f = str(irec.get("toFile") or "").lower()
            from_f = str(irec.get("fromFile") or "")
            how = str(irec.get("how") or "").lower()
            if not to_f or not from_f.startswith(src_prefix):
                continue
            if "from" not in how and "ignored" not in how:
                continue
            end_rev = _parse_rev_int(irec.get("endFromRev", 0))
            if end_rev > max_integ_from_rev.get(to_f, 0):
                max_integ_from_rev[to_f] = end_rev

    # Build per-CL detailed preflight reports
    cl_reports: list[dict[str, Any]] = []
    intermediate_gap_files = 0
    binary_piggyback_files = 0
    bt_asset_count = 0

    for d in cl_descs:
        cl = d["change"]
        desc = d.get("desc", "")
        tapd_tags = extract_tapd_tags(desc)
        file_items: list[dict[str, Any]] = []
        cl_excluded = 0

        for f in d.get("files", []):
            df = f["depotFile"]
            if not df.startswith(src_prefix):
                continue
            rel = df[len(src_prefix):]
            if exclude_art_only and is_art_only_path(rel):
                cl_excluded += 1
                continue

            dst_file = dst_prefix + rel
            dst_low = dst_file.lower()
            src_rev = int(f.get("rev") or 0)
            rel_head = target_head_rev.get(dst_low, 0)
            last_from_rev = max_integ_from_rev.get(dst_low, 0)
            already_integ = (last_from_rev >= src_rev and src_rev > 0)
            is_bin = is_binary_file(df, f.get("type", ""))
            is_bt = is_bt_asset_path(df)

            has_gap = False
            gap_note = ""
            if not already_integ and src_rev > 1:
                if last_from_rev > 0 and last_from_rev < src_rev - 1:
                    has_gap = True
                    gap_note = f"dev #{last_from_rev + 1}..#{src_rev - 1} 未合入"
                elif last_from_rev == 0 and rel_head > 0:
                    has_gap = True
                    gap_note = f"目标已存在 #{rel_head} 但无此源历史（可能含未合入中间改动）"

            piggyback = has_gap and is_bin
            if has_gap:
                intermediate_gap_files += 1
            if piggyback:
                binary_piggyback_files += 1
            if is_bt:
                bt_asset_count += 1

            opened_conflict = dst_low in existing_opened_paths
            if opened_conflict:
                blocking_errors.append(
                    f"目标 Workspace 已检出 {os.path.basename(rel)}，请先提交或回退后再合入 CL {cl}"
                )

            file_items.append({
                "depotFile": df,
                "targetDepotFile": dst_file,
                "relPath": p4_helper.unescape_p4_path(rel),
                "action": f.get("action", ""),
                "rev": src_rev,
                "type": f.get("type", ""),
                "targetHeadRev": rel_head,
                "lastIntegratedFromRev": last_from_rev,
                "alreadyIntegrated": already_integ,
                "hasIntermediateGap": has_gap,
                "gapNote": gap_note,
                "isBinary": is_bin,
                "binaryPiggybackRisk": piggyback,
                "isBtAsset": is_bt,
                "isOverlap": rel in overlap_files,
            })

        if not file_items:
            warnings.append(f"CL {cl} 过滤后没有可合入 {dst} 的文件（可能均属 ArtOnly 或非源分支路径）")

        cl_reports.append({
            "cl": cl,
            "user": d.get("user", ""),
            "desc": desc,
            "has_tapd": bool(tapd_tags),
            "tapd_tags": tapd_tags,
            "preview_merge_desc": build_merge_description(desc, src, cl, dst, d.get("user", "")),
            "excluded_art_only": cl_excluded,
            "files": file_items,
        })

    if intermediate_gap_files > 0:
        warnings.append(
            f"发现 {intermediate_gap_files} 个文件存在未合入的 dev 中间版本（REL#head 落后于 DEV#(rev-1)），请确认是否需连带合入前置 CL"
        )
    if binary_piggyback_files > 0:
        warnings.append(
            f"二进制搭车告警：{binary_piggyback_files} 个二进制文件（如 .xlsx/.bytes/美术资源）存在未合入中间版本，合入会整体带入中间改动！"
        )
    if bt_asset_count > 0:
        warnings.append(
            f"包含 {bt_asset_count} 个行为树 .asset：合入后将自动校验 _serializedGraph 单行 JSON 完整性，异常自动阻断提交"
        )

    return {
        "success": True,
        "can_proceed": len(blocking_errors) == 0,
        "mode": mode,
        "source_stream": src,
        "target_stream": dst,
        "target_client": target_client,
        "target_root": target_root,
        "ordered_cls": ordered_cls,
        "blocking_errors": blocking_errors,
        "warnings": warnings,
        "overlap_files": overlap_files,
        "excluded_art_only_count": excluded_art_only_count,
        "existing_opened_count": existing_opened_count,
        "cl_reports": cl_reports,
    }


# ---------------------------------------------------------------------------
# Subcommand 5: merge-run (streaming NDJSON into SubmitLogPane)
# ---------------------------------------------------------------------------

def cmd_merge_run(
    p4: Any,
    source_stream: str,
    target_stream: str,
    target_client: str,
    cl_list: list[str],
    strategy: str = "am_fallback_at",
    auto_submit: bool = False,
    exclude_art_only: bool = True,
    allow_no_tapd: bool = False,
    emitter: Any = None,
    fence: Any = None,
) -> dict[str, Any]:
    t0 = time.time()
    src = (source_stream or "//xyy_project/dev").strip().rstrip("/")
    dst = (target_stream or "").strip().rstrip("/")

    def fail_out(msg: str, results: Optional[list[dict[str, Any]]] = None) -> dict[str, Any]:
        if emitter:
            emitter.log("FAIL", msg)
            emitter.emit("state", phase="failed", can_cancel=False)
        res = {
            "success": False,
            "auto_submit": auto_submit,
            "results": results or [],
            "message": msg,
            "error": msg,
            "elapsed": round(time.time() - t0, 2),
        }
        if emitter:
            emitter.emit("result", **res)
        return res

    # HARD AGENT / CLI SUBMIT RED-LINE GATE
    if auto_submit and os.environ.get("XYY_HELPER_INTERNAL") != "1":
        return fail_out(
            "安全拦截：禁止通过外部 CLI / Agent 执行 merge-run --auto-submit！"
            "请仅在 XYY_Mac_Helper 图形界面点击提交，或使用 --pending-only 模式生成 Pending CL。"
        )

    if emitter:
        emitter.emit("state", phase="preflight", can_cancel=True)
        emitter.log("INFO", f"开始预检：{src} -> {dst}（Workspace: {target_client}，策略: {strategy}，模式: {'自动提交' if auto_submit else '仅合至 Pending CL'}）")

    pre = cmd_merge_preflight(
        p4=p4,
        source_stream=src,
        target_stream=dst,
        target_client=target_client,
        cl_list=cl_list,
        mode="submit" if auto_submit else "pending",
        exclude_art_only=exclude_art_only,
        allow_no_tapd=allow_no_tapd,
    )
    if not pre.get("can_proceed"):
        reasons = "；".join(pre.get("blocking_errors") or ["预检未通过"])
        return fail_out(f"预检拦截：{reasons}")

    for w in pre.get("warnings", []):
        if emitter:
            emitter.log("WARN", w)

    target_root = str(pre.get("target_root") or "")
    os.makedirs(target_root, exist_ok=True)
    merge_p4 = _make_merge_runner(p4, target_client, target_root)

    # Confirm isolation one more time at runtime
    m_info = merge_p4.get_info()
    actual_client = str(m_info.get("clientName") or "")
    if actual_client.lower() != target_client.lower():
        return fail_out(f"运行时 Workspace 校验失败：期望 {target_client}，实际 {actual_client}")

    results: list[dict[str, Any]] = []
    cl_reports = pre.get("cl_reports", [])
    total = len(cl_reports)

    for idx, rep in enumerate(cl_reports, start=1):
        if fence and fence.is_cancel_requested():
            return fail_out("已按用户请求中止后续 CL 合入", results=results)

        cl = str(rep["cl"])
        author = str(rep.get("user") or "")
        merge_desc = str(rep.get("preview_merge_desc") or build_merge_description(rep.get("desc", ""), src, cl, dst, author))

        if not rep.get("files"):
            if emitter:
                emitter.log("WARN", f"[{idx}/{total}] CL {cl} 无有效可合入文件，已跳过")
            results.append({"source_cl": cl, "target_cl": "", "status": "skipped", "file_count": 0, "message": "无有效文件"})
            continue

        if emitter:
            emitter.emit("state", phase="integrating", can_cancel=True)
            emitter.log("INFO", f"[{idx}/{total}] 处理源 CL {cl}（原提交人 {author}，{len(rep['files'])} 文件）…")

        # 1. Create fresh pending CL on merge client
        spec_lines = [
            "Change:\tnew",
            "Description:",
            *[f"\t{ln}" for ln in merge_desc.splitlines()],
            "",
        ]
        _, chg_out, chg_err = merge_p4.run_text(["change", "-i"], stdin_text="\n".join(spec_lines), timeout=30)
        m_cl = re.search(r"Change\s+(\d+)\s+created", chg_out + "\n" + chg_err)
        if not m_cl:
            return fail_out(f"CL {cl} 创建目标 Pending CL 失败: {(chg_out + chg_err).strip()}", results=results)
        new_cl = m_cl.group(1)
        if emitter:
            emitter.log("INFO", f"  已创建目标 Pending CL #{new_cl}")

        # 2. Execute stream-level integration for this exact CL (`@=<cl>`)
        rc_i, out_i, err_i = merge_p4.run_text(
            ["integ", "-c", new_cl, "-o", f"{src}/...@={cl}", f"{dst}/..."],
            timeout=180,
            allow_fail=True,
        )
        combined_i = (out_i + "\n" + err_i).strip()
        if rc_i != 0 and "already integrated" not in combined_i.lower():
            # Clean up empty CL if nothing opened
            opened_chk = merge_p4.run_json(["opened", "-c", new_cl], allow_fail=True)
            if not any("depotFile" in r for r in opened_chk):
                merge_p4.run_text(["change", "-d", new_cl], allow_fail=True)
            return fail_out(f"CL {cl} 执行 p4 integ 失败: {combined_i}", results=results)

        # 3. Check opened files & strip ArtOnly if enabled
        opened_recs = [r for r in merge_p4.run_json(["opened", "-c", new_cl], allow_fail=True) if "depotFile" in r]
        if exclude_art_only and opened_recs:
            art_files = [escape_p4_path(str(r["depotFile"])) for r in opened_recs if is_art_only_path(str(r["depotFile"]))]
            if art_files:
                merge_p4.run_text(["revert", "-w", "-c", new_cl], arg_file_lines=art_files, timeout=60, allow_fail=True)
                if emitter:
                    emitter.log("INFO", f"  已自动剔除 {len(art_files)} 个 ArtOnly 文件")
                opened_recs = [r for r in merge_p4.run_json(["opened", "-c", new_cl], allow_fail=True) if "depotFile" in r]

        if not opened_recs:
            merge_p4.run_text(["change", "-d", new_cl], allow_fail=True)
            if emitter:
                emitter.log("OK", f"  CL {cl} 所有目标改动均已合入，已清理空 CL #{new_cl}")
            results.append({"source_cl": cl, "target_cl": "", "status": "already_merged", "file_count": 0, "message": "已全部合入"})
            continue

        # 4. Resolve conflicts scoped strictly to `-c <new_cl>`
        if emitter:
            emitter.emit("state", phase="resolving", can_cancel=True)
        if strategy == "force_at":
            _, r_out, r_err = merge_p4.run_text(["resolve", "-at", "-c", new_cl], timeout=180, allow_fail=True)
            if emitter:
                emitter.log("INFO", f"  已执行全量覆盖 resolve -at（{len(opened_recs)} 文件）")
        else:
            # Default: safe auto-merge (-am) first; fall back to accept theirs (-at) only on remaining conflicts
            merge_p4.run_text(["resolve", "-am", "-c", new_cl], timeout=180, allow_fail=True)
            rem_recs = merge_p4.run_json(["resolve", "-n", "-c", new_cl], allow_fail=True)
            rem_files = [str(r.get("clientFile") or r.get("fromFile") or "") for r in rem_recs if r.get("clientFile") or r.get("fromFile")]
            if rem_files:
                if emitter:
                    emitter.log("WARN", f"  -am 存在 {len(rem_files)} 处冲突，自动回落 -at（取源分支版本）…")
                merge_p4.run_text(["resolve", "-at", "-c", new_cl], timeout=180, allow_fail=True)
            elif emitter:
                emitter.log("OK", f"  智能合并 resolve -am 全部无冲突通过")

        # Verify zero unresolved items remain
        still_unres = [r for r in merge_p4.run_json(["resolve", "-n", "-c", new_cl], allow_fail=True) if r.get("clientFile") or r.get("fromFile")]
        if still_unres:
            return fail_out(
                f"CL {cl} -> Pending CL #{new_cl} 仍有 {len(still_unres)} 个文件未完成 resolve，已停留在 Pending CL 供核对",
                results=results,
            )

        # 5. Post-merge verification: NodeCanvas BT .asset JSON + text conflict markers
        depot_opened = [escape_p4_path(str(r["depotFile"])) for r in opened_recs]
        where_recs = merge_p4.run_batched_json(["where"], depot_opened, allow_fail=True, timeout=30)
        depot_to_local = {str(w.get("depotFile") or "").lower(): str(w.get("path") or "") for w in where_recs if w.get("path")}

        verify_errors: list[str] = []
        bt_checked = 0
        for orec in opened_recs:
            df = str(orec.get("depotFile") or "")
            act = str(orec.get("action") or "").lower()
            if "delete" in act:
                continue
            lp = depot_to_local.get(df.lower(), "")
            if not lp or not os.path.isfile(lp):
                continue
            if df.lower().endswith(".asset"):
                ok_bt, msg_bt = validate_bt_asset_json(lp)
                if not ok_bt:
                    verify_errors.append(f"{os.path.basename(lp)}: {msg_bt}（建议改用全量覆盖 -at 重试）")
                elif msg_bt:
                    bt_checked += 1
            elif not is_binary_file(df, str(orec.get("type") or "")):
                bad_marker = scan_text_conflict_markers(lp)
                if bad_marker:
                    verify_errors.append(f"{os.path.basename(lp)}: 残留冲突标记 {bad_marker}")

        if verify_errors:
            err_msg = f"CL {cl} -> Pending CL #{new_cl} 合后完整性校验未通过（已阻断提交，请核对）：" + "；".join(verify_errors[:3])
            results.append({"source_cl": cl, "target_cl": new_cl, "status": "verify_failed", "file_count": len(opened_recs), "message": err_msg})
            return fail_out(err_msg, results=results)

        if bt_checked > 0 and emitter:
            emitter.log("OK", f"  行为树 .asset 单行 JSON 完整性校验通过（{bt_checked} 个文件）")

        # 6. Pending-only OR Auto-Submit (GUI-only)
        if not auto_submit:
            msg = f"CL {cl} 已合入 Pending CL #{new_cl}（{len(opened_recs)} 文件，未提交）"
            if emitter:
                emitter.log("OK", f"  {msg}")
            results.append({"source_cl": cl, "target_cl": new_cl, "status": "pending", "file_count": len(opened_recs), "message": msg})
            continue

        # Double-check fence & GUI gate immediately before commit
        if os.environ.get("XYY_HELPER_INTERNAL") != "1":
            return fail_out("安全拦截：缺少 GUI 提交权限标识", results=results)
        if fence and not fence.enter_commit():
            return fail_out(f"已取消：CL {cl} 停留在 Pending CL #{new_cl} 未提交", results=results)

        if emitter:
            emitter.emit("state", phase="submitting", can_cancel=False)
            emitter.log("INFO", f"  正在提交目标 CL #{new_cl} 到 {dst}…")

        try:
            _, sub_out, sub_err = merge_p4.run_text(["submit", "-c", new_cl], timeout=300)
            combined_s = sub_out + "\n" + sub_err
            m_sub = re.search(r"Change\s+(\d+)\s+(?:renamed change (\d+)\s+and\s+)?submitted", combined_s)
            submitted_id = (m_sub.group(2) or m_sub.group(1)) if m_sub else new_cl
        except Exception as e:
            return fail_out(f"CL {cl} 提交目标 CL #{new_cl} 失败: {e}", results=results)

        msg = f"CL {cl} 已合入并提交为 CL #{submitted_id}（{len(opened_recs)} 文件）"
        if emitter:
            emitter.log("OK", f"  {msg}")
        results.append({"source_cl": cl, "target_cl": submitted_id, "status": "submitted", "file_count": len(opened_recs), "message": msg})

    done_msg = (
        f"Release 合入完成：共处理 {len(results)} 个源 CL（{dst}）"
        if auto_submit
        else f"已合入至 Pending CL：共处理 {len(results)} 个源 CL，请在核对后手动提交"
    )
    if emitter:
        emitter.log("OK", done_msg)
        emitter.emit("state", phase="done", can_cancel=False)
    res = {
        "success": True,
        "auto_submit": auto_submit,
        "results": results,
        "message": done_msg,
        "elapsed": round(time.time() - t0, 2),
    }
    if emitter:
        emitter.emit("result", **res)
    return res
