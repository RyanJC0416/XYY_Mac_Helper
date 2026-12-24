#!/usr/bin/env python3
"""
Mac-native Packaged Client Launcher (QAGM HTTP DistServer + CrossOver runner) for XYY_Mac_Helper.

Pure Python 3.9+ stdlib backend:
- Dynamically reads `<workspace>/client/dev/tools/qagm/Build/launcher.conf` at runtime
  (zero hardcoded internal IPs, URLs, or credentials).
- Implements the QAGM HTTP Distribution Server protocol (`DistCommon` / `DistManifest` /
  `DistDownloader` / `DistInstaller`):
  * Branch listing (`branches.json`), version catalog (`latest.json` + `versions.json`)
  * Line-oriented TSV manifests (`manifest.tsv`) + incremental diff (`diff-r<from>.tsv`)
  * Multi-threaded `.pack` downloads with HTTP Range resume & SHA-256 verification
  * Sequential per-pack extraction with SHA-256 verification & atomic replacement
  * Disk file reuse on first install / migration + obsolete file cleanup
  * Verify & HTTP Range single-file repair (no 20 GB re-download)
- Launches `summer_pc.exe` via CrossOver (`cxbottle` / `wine`) with Apple Silicon
  best-performance defaults: win11_64 bottle, D3DMetal + MetalFX + MSync + Rosetta AVX2 + 1x.
"""
from __future__ import annotations

import argparse
from concurrent.futures import ThreadPoolExecutor
from dataclasses import dataclass, field
from datetime import datetime
import glob
import gzip
import hashlib
import http.client
import json
import os
import re
import shlex
import shutil
import signal
import socket
import subprocess
import sys
import threading
import time
from typing import Any, Callable, Optional
from urllib.error import HTTPError, URLError
from urllib.parse import urlsplit
from urllib.request import ProxyHandler, Request, build_opener

_SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))
if _SCRIPT_DIR not in sys.path:
    sys.path.insert(0, _SCRIPT_DIR)

import mac_lan_dist
import mac_local_build


APP_SUPPORT_DIR = os.path.expanduser("~/Library/Application Support/XYY_Mac_Helper")
LAUNCHER_STATE_DIR = os.path.join(APP_SUPPORT_DIR, "launcher")
LAUNCHER_STATE_PATH = os.path.join(LAUNCHER_STATE_DIR, "state.json")

CROSSOVER_APP = "/Applications/CrossOver.app"
CROSSOVER_BOTTLES_DIR = os.path.expanduser("~/Library/Application Support/CrossOver/Bottles")
WINE_PREFIXES_DIR = os.path.join(LAUNCHER_STATE_DIR, "prefixes")
GPTK_DEFAULT_DIR = os.path.join(LAUNCHER_STATE_DIR, "gptk")
DEFAULT_BOTTLE_NAME = "XYY_Client"

# Protocol constants (strictly matching WinExe/DistCommon.cs.txt)
SCHEMA_VERSION = 1
HASH_ALGO = "sha256"
PACK_ID_PREFIX = "p_"
PACK_SUFFIX = ".pack"
STORE_DIR = "store"
RELEASES_DIR = "releases"
LATEST_NAME = "latest.json"
VERSIONS_NAME = "versions.json"
BRANCHES_NAME = "branches.json"
MANIFEST_NAME = "manifest.tsv"
TSV_MAGIC = "SUMMERDIST"

LOCAL_STATE_DIR = ".launcher"
LOCAL_STATE_NAME = "state.json"
LOCAL_MANIFEST_NAME = "manifest.tsv"
LOCAL_TEMP_DIR = "tmp"

DEFAULT_CONCURRENCY = 6
COPY_BUFFER_SIZE = 1024 * 1024  # 1 MB
RANGE_GAP_BYTES = 256 * 1024    # Coalesce adjacent files within 256 KB gap
MAX_SPAN_BYTES = 64 * 1024 * 1024  # Cap each Range span to 64 MB for smooth cancel/balance
CONNECT_TIMEOUT_SEC = 15
READ_TIMEOUT_SEC = 180
MAX_RETRY_PER_PACK = 3
EMPTY_SHA256 = "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"


class LauncherError(RuntimeError):
    pass


class CancelledError(LauncherError):
    pass


# ---------------------------------------------------------------------------
# Event Stream Emitter (aligned with xyy_psp.py / xyy_submit.py)
# ---------------------------------------------------------------------------

class EventEmitter:
    def __init__(self, stream: bool = False) -> None:
        self.stream = stream
        self._lock = threading.Lock()

    @staticmethod
    def _ts() -> str:
        return time.strftime("%H:%M:%S")

    def emit(self, event: str, **payload: Any) -> None:
        if not self.stream:
            return
        obj = {"event": event, "ts": self._ts(), **payload}
        line = json.dumps(obj, ensure_ascii=False) + "\n"
        with self._lock:
            sys.stdout.write(line)
            sys.stdout.flush()

    def log(self, level: str, message: str) -> None:
        self.emit("log", level=level, message=message)


def format_size(num_bytes: int) -> str:
    val = float(max(0, num_bytes))
    for unit in ("B", "KB", "MB", "GB", "TB"):
        if val < 1024.0 or unit == "TB":
            if unit == "B":
                return f"{int(val)} B"
            return f"{val:.2f} {unit}"
        val /= 1024.0
    return f"{num_bytes} B"


# ---------------------------------------------------------------------------
# Dynamic Workspace & Config Discovery (Zero hardcoded IPs or credentials)
# ---------------------------------------------------------------------------

def resolve_dist_conf_path(workspace_root: str) -> str:
    ws = os.path.normpath((workspace_root or "").strip())
    candidates = [
        os.path.join(ws, "client/dev/tools/qagm/Build/launcher.conf"),
        os.path.join(ws, "dev/tools/qagm/Build/launcher.conf"),
        os.path.join(ws, "tools/qagm/Build/launcher.conf"),
        os.path.join(ws, "qagm/Build/launcher.conf"),
        os.path.join(ws, "Build/launcher.conf"),
        os.path.join(ws, "launcher.conf"),
    ]
    for c in candidates:
        if c and os.path.isfile(c):
            return c
    return os.path.join(ws, "client/dev/tools/qagm/Build/launcher.conf")


def default_storage_root(workspace_root: str) -> str:
    """Default local build storage on internal SSD outside iCloud Drive."""
    return os.path.expanduser("~/Games/XYY_Client_Builds")


def load_dist_config(workspace_root: str, base_url_override: str = "") -> dict[str, Any]:
    path = resolve_dist_conf_path(workspace_root)
    cfg: dict[str, Any] = {
        "config_path": path,
        "config_exists": os.path.isfile(path),
        "base_url": "",
        "default_branch": "trunk",
        "exec_path": "summer_pc.exe",
        "concurrency": DEFAULT_CONCURRENCY,
    }
    if cfg["config_exists"]:
        try:
            with open(path, "r", encoding="utf-8", errors="replace") as f:
                for raw in f:
                    line = raw.strip()
                    if not line or line.startswith("#") or "=" not in line:
                        continue
                    k, v = line.split("=", 1)
                    k = k.strip().lower()
                    v = v.strip()
                    if k == "base_url":
                        cfg["base_url"] = v.rstrip("/")
                    elif k == "branch" and v:
                        cfg["default_branch"] = v.strip("/")
                    elif k == "exec_path" and v:
                        cfg["exec_path"] = v.replace("\\", "/")
                    elif k == "concurrency":
                        try:
                            n = int(v)
                            if 1 <= n <= 16:
                                cfg["concurrency"] = n
                        except ValueError:
                            pass
        except Exception as exc:
            cfg["config_error"] = str(exc)

    if base_url_override.strip():
        cfg["base_url"] = base_url_override.strip().rstrip("/")
    return cfg


def load_saved_state() -> dict[str, Any]:
    if os.path.isfile(LAUNCHER_STATE_PATH):
        try:
            with open(LAUNCHER_STATE_PATH, "r", encoding="utf-8") as f:
                data = json.load(f)
            if isinstance(data, dict):
                return data
        except Exception:
            pass
    return {}


def save_state(patch: dict[str, Any]) -> None:
    try:
        state = load_saved_state()
        state.update(patch)
        os.makedirs(LAUNCHER_STATE_DIR, exist_ok=True)
        tmp = LAUNCHER_STATE_PATH + ".tmp"
        with open(tmp, "w", encoding="utf-8") as f:
            json.dump(state, f, ensure_ascii=False, indent=2)
        os.replace(tmp, LAUNCHER_STATE_PATH)
    except Exception:
        pass


def normalize_branch_path(branch: str) -> str:
    b = (branch or "").strip().strip("/")
    return b or "trunk"


def branch_dir_name(branch_path: str) -> str:
    name = normalize_branch_path(branch_path)
    if name.startswith("branches/"):
        name = name.split("/", 1)[1]
    name = name.replace("/", "_")
    return f"Game_{name}"


# ---------------------------------------------------------------------------
# Dist Protocol URLs & TSV Manifest / Diff / Local State
# ---------------------------------------------------------------------------

def join_url(base_url: str, *parts: str) -> str:
    out = (base_url or "").rstrip("/")
    for p in parts:
        seg = (p or "").strip("/")
        if seg:
            out += "/" + seg
    return out


def pack_rel_path(pack_id: str) -> str:
    core = pack_id[len(PACK_ID_PREFIX):] if pack_id.startswith(PACK_ID_PREFIX) else pack_id
    a = core[:2] if len(core) >= 2 else "00"
    b = core[2:4] if len(core) >= 4 else "00"
    return f"{a}/{b}/{pack_id}{PACK_SUFFIX}"


def branches_url(base_url: str) -> str:
    return join_url(base_url, BRANCHES_NAME)


def latest_url(base_url: str, branch: str) -> str:
    return join_url(base_url, branch, LATEST_NAME)


def versions_url(base_url: str, branch: str) -> str:
    return join_url(base_url, branch, VERSIONS_NAME)


def manifest_url(base_url: str, branch: str, revision: int) -> str:
    return join_url(base_url, branch, RELEASES_DIR, f"r{revision}", MANIFEST_NAME)


def diff_url(base_url: str, branch: str, revision: int, from_revision: int) -> str:
    return join_url(base_url, branch, RELEASES_DIR, f"r{revision}", f"diff-r{from_revision}.tsv")


def pack_url(base_url: str, pack_id: str) -> str:
    return join_url(base_url, STORE_DIR, pack_rel_path(pack_id))


def escape_tsv(text: str) -> str:
    if not text:
        return ""
    return text.replace("\\", "\\\\").replace("\t", "\\t").replace("\r", "").replace("\n", "\\n")


def unescape_tsv(text: str) -> str:
    if not text or "\\" not in text:
        return text or ""
    out: list[str] = []
    i = 0
    n = len(text)
    while i < n:
        c = text[i]
        if c == "\\" and i + 1 < n:
            nxt = text[i + 1]
            if nxt == "t":
                out.append("\t")
                i += 2
                continue
            if nxt == "n":
                out.append("\n")
                i += 2
                continue
            if nxt == "\\":
                out.append("\\")
                i += 2
                continue
        out.append(c)
        i += 1
    return "".join(out)


def safe_local_path(game_root: str, rel_path: str) -> str:
    norm = rel_path.replace("\\", "/").lstrip("/")
    parts = [p for p in norm.split("/") if p and p != "."]
    if not parts or any(p == ".." for p in parts):
        raise LauncherError(f"清单包含非法路径：{rel_path}")
    root_abs = os.path.abspath(game_root)
    full = os.path.abspath(os.path.join(root_abs, *parts))
    if not (full == root_abs or full.startswith(root_abs + os.sep)):
        raise LauncherError(f"清单路径越界：{rel_path}")
    return full


def sha256_file(path: str) -> str:
    h = hashlib.sha256()
    with open(path, "rb") as f:
        while True:
            chunk = f.read(COPY_BUFFER_SIZE)
            if not chunk:
                break
            h.update(chunk)
    return h.hexdigest()


@dataclass
class DistPackRef:
    pack_id: str
    size: int
    sha256: str


@dataclass
class DistFileEntry:
    path: str
    size: int
    sha256: str
    pack_id: str
    offset: int


@dataclass
class DistManifestDiff:
    from_revision: int = 0
    to_revision: int = 0
    created_at: str = ""
    note: str = ""
    removed: list[str] = field(default_factory=list)
    changed: list[DistFileEntry] = field(default_factory=list)
    packs: dict[str, DistPackRef] = field(default_factory=dict)

    @classmethod
    def parse_tsv(cls, text: str) -> "DistManifestDiff":
        diff = cls()
        for raw in text.splitlines():
            if not raw:
                continue
            if raw[0] == "#":
                key, _, val = raw[1:].partition("\t")
                if key == "from":
                    diff.from_revision = _parse_int(val)
                elif key == "to":
                    diff.to_revision = _parse_int(val)
                elif key == "created":
                    diff.created_at = val
                elif key == "note":
                    diff.note = unescape_tsv(val)
                continue
            parts = raw.split("\t")
            if len(parts) < 2:
                continue
            kind = parts[0]
            if kind == "P" and len(parts) >= 4:
                diff.packs[parts[1]] = DistPackRef(parts[1], _parse_int(parts[2]), parts[3].lower())
            elif kind == "R":
                diff.removed.append(parts[1])
            elif kind == "F" and len(parts) >= 6:
                diff.changed.append(
                    DistFileEntry(parts[1], _parse_int(parts[2]), parts[3].lower(), parts[4], _parse_int(parts[5]))
                )
        return diff


@dataclass
class DistManifest:
    schema: int = SCHEMA_VERSION
    branch: str = ""
    revision: int = 0
    created_at: str = ""
    note: str = ""
    hash_algo: str = HASH_ALGO
    packs: dict[str, DistPackRef] = field(default_factory=dict)
    files: list[DistFileEntry] = field(default_factory=list)

    @property
    def total_bytes(self) -> int:
        return sum(e.size for e in self.files)

    def index_by_path_ci(self) -> dict[str, DistFileEntry]:
        return {e.path.lower(): e for e in self.files}

    @classmethod
    def parse_tsv(cls, text: str) -> "DistManifest":
        m = cls()
        for raw in text.splitlines():
            if not raw:
                continue
            if raw[0] == "#":
                key, _, val = raw[1:].partition("\t")
                if key == TSV_MAGIC:
                    m.schema = _parse_int(val) or SCHEMA_VERSION
                elif key == "branch":
                    m.branch = val
                elif key == "revision":
                    m.revision = _parse_int(val)
                elif key == "created":
                    m.created_at = val
                elif key == "hash":
                    m.hash_algo = val or HASH_ALGO
                elif key == "note":
                    m.note = unescape_tsv(val)
                continue
            parts = raw.split("\t")
            if len(parts) < 2:
                continue
            kind = parts[0]
            if kind == "P" and len(parts) >= 4:
                m.packs[parts[1]] = DistPackRef(parts[1], _parse_int(parts[2]), parts[3].lower())
            elif kind == "F" and len(parts) >= 6:
                m.files.append(
                    DistFileEntry(parts[1], _parse_int(parts[2]), parts[3].lower(), parts[4], _parse_int(parts[5]))
                )
        return m

    @classmethod
    def load_file(cls, path: str) -> Optional["DistManifest"]:
        if not os.path.isfile(path):
            return None
        try:
            with open(path, "r", encoding="utf-8", errors="replace") as f:
                return cls.parse_tsv(f.read())
        except Exception:
            return None

    def to_tsv(self) -> str:
        lines = [
            f"#{TSV_MAGIC}\t{self.schema}",
            f"#branch\t{self.branch}",
            f"#revision\t{self.revision}",
            f"#created\t{self.created_at}",
            f"#hash\t{self.hash_algo}",
            f"#note\t{escape_tsv(self.note)}",
            f"#packs\t{len(self.packs)}",
            f"#files\t{len(self.files)}",
            f"#bytes\t{self.total_bytes}",
        ]
        for pid in sorted(self.packs.keys()):
            p = self.packs[pid]
            lines.append(f"P\t{p.pack_id}\t{p.size}\t{p.sha256}")
        for e in self.files:
            lines.append(f"F\t{e.path}\t{e.size}\t{e.sha256}\t{e.pack_id}\t{e.offset}")
        return "\n".join(lines) + "\n"

    def save_file(self, path: str) -> None:
        os.makedirs(os.path.dirname(path), exist_ok=True)
        tmp = path + ".tmp"
        with open(tmp, "w", encoding="utf-8", newline="\n") as f:
            f.write(self.to_tsv())
        os.replace(tmp, path)

    def apply_diff(self, diff: DistManifestDiff) -> "DistManifest":
        res = DistManifest(
            schema=self.schema,
            branch=self.branch,
            revision=diff.to_revision,
            created_at=diff.created_at,
            note=diff.note,
            hash_algo=self.hash_algo,
        )
        removed = {p.lower() for p in diff.removed}
        changed = {e.path.lower(): e for e in diff.changed}
        for old in self.files:
            low = old.path.lower()
            if low in removed or low in changed:
                continue
            res.files.append(old)
        res.files.extend(diff.changed)
        res.files.sort(key=lambda e: e.path)

        used_packs = {e.pack_id for e in res.files}
        for pid in used_packs:
            if pid in diff.packs:
                res.packs[pid] = diff.packs[pid]
            elif pid in self.packs:
                res.packs[pid] = self.packs[pid]
            else:
                raise LauncherError(f"差分合并失败：缺少包 {pid} 的信息")
        return res


@dataclass
class DistLocalState:
    revision: int = 0
    branch: str = ""
    installed_at: str = ""
    pending_revision: int = 0
    cl: str = ""
    build_type: str = ""
    note: str = ""
    build_time: str = ""
    app_version: str = ""

    @classmethod
    def load(cls, path: str) -> "DistLocalState":
        st = cls()
        if not os.path.isfile(path):
            return st
        try:
            with open(path, "r", encoding="utf-8", errors="replace") as f:
                for raw in f:
                    line = raw.strip()
                    if not line or line.startswith("#") or "=" not in line:
                        continue
                    k, v = line.split("=", 1)
                    k = k.strip().lower()
                    v = v.strip()
                    if k == "revision":
                        st.revision = _parse_int(v)
                    elif k == "branch":
                        st.branch = v
                    elif k == "installed_at":
                        st.installed_at = v
                    elif k == "pending_revision":
                        st.pending_revision = _parse_int(v)
                    elif k == "cl":
                        st.cl = v
                    elif k == "build_type":
                        st.build_type = v
                    elif k == "note":
                        st.note = v
                    elif k == "build_time":
                        st.build_time = v
                    elif k == "app_version":
                        st.app_version = v
        except Exception:
            return cls()
        return st

    def save(self, path: str) -> None:
        os.makedirs(os.path.dirname(path), exist_ok=True)
        lines = [
            "# 本地安装状态，由启动器自动维护，请勿手工编辑",
            f"revision={self.revision}",
            f"branch={self.branch}",
            f"installed_at={self.installed_at}",
            f"pending_revision={self.pending_revision}",
        ]
        if self.cl:
            lines.append(f"cl={self.cl}")
        if self.build_type:
            lines.append(f"build_type={self.build_type}")
        if self.note:
            lines.append(f"note={self.note.replace(chr(10), ' ').replace(chr(13), '')}")
        if self.build_time:
            lines.append(f"build_time={self.build_time}")
        if self.app_version:
            lines.append(f"app_version={self.app_version}")
        content = "\n".join(lines) + "\n"
        tmp = path + ".tmp"
        with open(tmp, "w", encoding="utf-8", newline="\n") as f:
            f.write(content)
        os.replace(tmp, path)


def _parse_int(text: str) -> int:
    try:
        return int(str(text).strip())
    except Exception:
        return 0


# ---------------------------------------------------------------------------
# HTTP Client (Direct LAN by default, gzip for text, Range for packs/repair)
# ---------------------------------------------------------------------------

def _make_opener():
    # Direct LAN connection by default (matches DistNet.CreateRequest).
    # Only allow env proxy when explicitly opted-in for CLI diagnostics.
    if os.environ.get("XYY_LAUNCHER_ALLOW_PROXY") == "1":
        return build_opener()
    return build_opener(ProxyHandler({}))


def _describe_net_error(exc: Exception, url: str) -> str:
    if isinstance(exc, HTTPError):
        return f"HTTP {exc.code} {exc.reason}：{url}"
    reason = getattr(exc, "reason", exc)
    msg = str(reason)
    if "No route to host" in msg or "Errno 65" in msg:
        return (
            f"无法直连内网分发服务器（{url}）：{msg}。"
            "请确认已连入内网，并在「系统设置 → 隐私与安全性 → 本地网络」中允许 XYY_Mac_Helper 访问本地网络。"
        )
    if isinstance(reason, socket.timeout) or "timed out" in msg.lower():
        return f"连接分发服务器超时：{url}（请确认内网已连通）"
    return f"请求失败（{url}）：{msg}"


def http_get_text(
    url: str,
    cancel_evt: Optional[threading.Event] = None,
    timeout: int = CONNECT_TIMEOUT_SEC,
    allow_404: bool = False,
) -> Optional[str]:
    opener = _make_opener()
    last_err = ""
    for attempt in range(1, MAX_RETRY_PER_PACK + 1):
        if cancel_evt and cancel_evt.is_set():
            raise CancelledError("已取消")
        req = Request(
            url,
            headers={
                "Accept-Encoding": "gzip",
                "User-Agent": "XYY_Mac_Helper/DistClient",
            },
        )
        try:
            with opener.open(req, timeout=timeout) as resp:
                raw = resp.read()
                if (resp.headers.get("Content-Encoding") or "").lower() == "gzip":
                    raw = gzip.decompress(raw)
                return raw.decode("utf-8", errors="replace")
        except HTTPError as exc:
            if exc.code == 404 and allow_404:
                return None
            last_err = _describe_net_error(exc, url)
            if exc.code == 404:
                raise LauncherError(last_err)
        except (URLError, OSError, http.client.HTTPException) as exc:
            last_err = _describe_net_error(exc, url)

        if attempt < MAX_RETRY_PER_PACK:
            time.sleep(0.4 * attempt)
    raise LauncherError(last_err or f"下载文本失败：{url}")


def http_get_json(url: str, allow_404: bool = False) -> Any:
    text = http_get_text(url, allow_404=allow_404)
    if text is None:
        return None
    try:
        return json.loads(text)
    except Exception as exc:
        raise LauncherError(f"解析 JSON 失败（{url}）：{exc}")


# ---------------------------------------------------------------------------
# Concurrent Coalesced-Range Streamer & Range Repair (HTTP/1.1 Keep-Alive)
# ---------------------------------------------------------------------------

@dataclass
class RangeSlice:
    offset: int
    size: int
    sha256: str
    targets: list[DistFileEntry]


@dataclass
class RangeSpan:
    pack_id: str
    start: int
    end: int  # exclusive
    pack_size: int
    slices: list[RangeSlice]

    @property
    def byte_len(self) -> int:
        return self.end - self.start


def build_range_spans(
    files: list[DistFileEntry],
    packs: dict[str, DistPackRef],
    gap_bytes: int = RANGE_GAP_BYTES,
    max_span_bytes: int = MAX_SPAN_BYTES,
) -> tuple[list[DistFileEntry], list[RangeSpan]]:
    """
    Group files into coalesced HTTP Range spans per pack.
    Eliminates pack-fragmentation bloat (e.g. 111 GB raw packs -> ~20 GB live spans)
    while keeping HTTP request counts low and handling deduped/identical offsets cleanly.
    """
    empty_files: list[DistFileEntry] = []
    by_pack: dict[str, list[DistFileEntry]] = {}
    for e in files:
        if e.size <= 0:
            empty_files.append(e)
        else:
            by_pack.setdefault(e.pack_id, []).append(e)

    spans: list[RangeSpan] = []
    for pack_id, group in by_pack.items():
        pref = packs.get(pack_id)
        pack_size = pref.size if pref else 0
        group.sort(key=lambda e: (e.offset, e.size))

        cur_span: Optional[RangeSpan] = None
        for entry in group:
            e_start = entry.offset
            e_end = entry.offset + entry.size
            if cur_span is not None:
                last_sl = cur_span.slices[-1]
                # Exact duplicate (offset, size) content dedup inside the same pack
                if e_start == last_sl.offset and entry.size == last_sl.size and entry.sha256 == last_sl.sha256:
                    last_sl.targets.append(entry)
                    continue
                # Strictly monotonic non-overlapping coalesce within gap & span cap
                if e_start >= cur_span.end and (e_start - cur_span.end) <= gap_bytes and (e_end - cur_span.start) <= max_span_bytes:
                    cur_span.slices.append(RangeSlice(e_start, entry.size, entry.sha256, [entry]))
                    cur_span.end = e_end
                    continue
            cur_span = RangeSpan(
                pack_id=pack_id,
                start=e_start,
                end=e_end,
                pack_size=pack_size,
                slices=[RangeSlice(e_start, entry.size, entry.sha256, [entry])],
            )
            spans.append(cur_span)

    # Download largest spans first so threads finish evenly with minimal tail latency
    spans.sort(key=lambda sp: sp.byte_len, reverse=True)
    return empty_files, spans


class _ThreadHttpClient:
    """Thread-local HTTP/1.1 Keep-Alive connection to the distribution server."""

    def __init__(self, base_url: str) -> None:
        parsed = urlsplit(base_url)
        self.scheme = parsed.scheme.lower()
        self.host = parsed.hostname or ""
        self.port = parsed.port or (443 if self.scheme == "https" else 80)
        self.base_path = parsed.path.rstrip("/")
        self._tls = threading.local()

    def _get_conn(self) -> http.client.HTTPConnection:
        conn = getattr(self._tls, "conn", None)
        if conn is None:
            if self.scheme == "https":
                conn = http.client.HTTPSConnection(self.host, self.port, timeout=READ_TIMEOUT_SEC)
            else:
                conn = http.client.HTTPConnection(self.host, self.port, timeout=READ_TIMEOUT_SEC)
            self._tls.conn = conn
        return conn

    def close_thread_conn(self) -> None:
        conn = getattr(self._tls, "conn", None)
        if conn is not None:
            try:
                conn.close()
            except Exception:
                pass
            self._tls.conn = None

    def open_range(self, rel_url_path: str, start: int, end_inclusive: int) -> http.client.HTTPResponse:
        path = f"{self.base_path}/{rel_url_path.lstrip('/')}"
        headers = {
            "Accept-Encoding": "identity",
            "Connection": "keep-alive",
            "Range": f"bytes={start}-{end_inclusive}",
            "User-Agent": "XYY_Mac_Helper/DistClient",
        }
        conn = self._get_conn()
        conn.request("GET", path, headers=headers)
        return conn.getresponse()


class DistDownloader:
    def __init__(self, base_url: str, concurrency: int, cancel_evt: threading.Event, emitter: EventEmitter) -> None:
        self.base_url = base_url.rstrip("/")
        self.concurrency = max(1, min(16, concurrency or DEFAULT_CONCURRENCY))
        self.cancel_evt = cancel_evt
        self.emitter = emitter
        self._use_proxy_opener = os.environ.get("XYY_LAUNCHER_ALLOW_PROXY") == "1"
        self._http_pool = _ThreadHttpClient(self.base_url)

        self._lock = threading.Lock()
        self._done_bytes = 0
        self._total_bytes = 0
        self._done_items = 0
        self._total_items = 0
        self._current_item = ""
        self._last_report_ts = 0.0
        self._last_sample_ts = 0.0
        self._last_sample_bytes = 0
        self._speed_bps = 0.0

    def _emit_progress(self, stage: str, item_unit: str, force: bool = False) -> None:
        now = time.monotonic()
        with self._lock:
            elapsed = now - self._last_sample_ts
            if not force and (now - self._last_report_ts) < 0.2:
                return
            if elapsed >= 0.15:
                delta = self._done_bytes - self._last_sample_bytes
                instant = max(0.0, delta / elapsed)
                self._speed_bps = instant if self._speed_bps <= 0 else (self._speed_bps * 0.6 + instant * 0.4)
                self._last_sample_ts = now
                self._last_sample_bytes = self._done_bytes
            self._last_report_ts = now

            done_b = self._done_bytes
            total_b = self._total_bytes
            done_i = self._done_items
            total_i = self._total_items
            speed_mbs = self._speed_bps / (1024.0 * 1024.0)
            cur = self._current_item

        frac = (done_b / float(total_b)) if total_b > 0 else (1.0 if force else 0.0)
        frac = max(0.0, min(1.0, frac))
        eta_sec = -1
        if self._speed_bps > 1024 and total_b > done_b:
            eta_sec = int((total_b - done_b) / self._speed_bps)
        elif force:
            eta_sec = 0

        self.emitter.emit(
            "progress",
            stage=stage,
            done_files=done_i,
            total_files=total_i,
            item_unit=item_unit,
            done_bytes=done_b,
            total_bytes=total_b,
            fraction=round(frac, 4),
            speed_mb_s=round(speed_mbs, 2),
            eta_sec=eta_sec,
            current_file=cur,
        )

    def stream_spans_to_disk(
        self,
        game_root: str,
        empty_files: list[DistFileEntry],
        spans: list[RangeSpan],
        stage: str = "下载并落盘文件",
    ) -> None:
        total_files = len(empty_files) + sum(len(sl.targets) for sp in spans for sl in sp.slices)
        total_bytes = sum(sp.byte_len for sp in spans)

        self._done_bytes = 0
        self._total_bytes = total_bytes
        self._done_items = 0
        self._total_items = total_files
        self._current_item = ""
        now = time.monotonic()
        self._last_sample_ts = now
        self._last_report_ts = 0.0
        self._last_sample_bytes = 0
        self._speed_bps = 0.0

        self._emit_progress(stage, "文件", force=True)

        # Write 0-byte files immediately without network I/O
        for ef in empty_files:
            if self.cancel_evt.is_set():
                raise CancelledError("已取消")
            if ef.sha256 and ef.sha256.lower() != EMPTY_SHA256:
                raise LauncherError(f"空文件哈希异常：{ef.path}")
            target_path = safe_local_path(game_root, ef.path)
            os.makedirs(os.path.dirname(target_path), exist_ok=True)
            tmp_path = target_path + ".part"
            with open(tmp_path, "wb"):
                pass
            os.replace(tmp_path, target_path)
            with self._lock:
                self._done_items += 1
                self._current_item = ef.path

        if not spans:
            self._emit_progress(stage, "文件", force=True)
            return

        first_error: list[Exception] = []
        err_lock = threading.Lock()

        def worker(span: RangeSpan) -> None:
            if self.cancel_evt.is_set():
                return
            try:
                self._fetch_span_with_retry(game_root, span, stage)
            except Exception as exc:
                with err_lock:
                    if not first_error:
                        first_error.append(exc)
                self.cancel_evt.set()

        workers = min(self.concurrency, len(spans))
        with ThreadPoolExecutor(max_workers=workers, thread_name_prefix="dist-range") as pool:
            futs = [pool.submit(worker, sp) for sp in spans]
            for f in futs:
                f.result()

        if first_error:
            raise first_error[0]
        if self.cancel_evt.is_set():
            raise CancelledError("已取消")
        self._emit_progress(stage, "文件", force=True)

    def _fetch_span_with_retry(self, game_root: str, span: RangeSpan, stage: str) -> None:
        last_err = ""
        for attempt in range(1, MAX_RETRY_PER_PACK + 1):
            if self.cancel_evt.is_set():
                raise CancelledError("已取消")
            bytes_counted = 0
            files_counted = 0
            try:
                bytes_counted, files_counted = self._fetch_span_once(game_root, span, stage)
                return
            except CancelledError:
                raise
            except Exception as exc:
                self._http_pool.close_thread_conn()
                # Roll back partial accounting from failed attempt before retry
                if bytes_counted or files_counted:
                    with self._lock:
                        self._done_bytes = max(0, self._done_bytes - bytes_counted)
                        self._done_items = max(0, self._done_items - files_counted)
                last_err = str(exc)
            if attempt < MAX_RETRY_PER_PACK:
                time.sleep(0.35 * attempt)

        raise LauncherError(last_err or f"下载区间失败：{span.pack_id} [{span.start}..{span.end}]")

    def _fetch_span_once(self, game_root: str, span: RangeSpan, stage: str) -> tuple[int, int]:
        rel_path = f"{STORE_DIR}/{pack_rel_path(span.pack_id)}"
        url = pack_url(self.base_url, span.pack_id)
        end_incl = span.end - 1
        bytes_counted = 0
        files_counted = 0

        def drain_stream(stream_reader: Callable[[int], bytes]) -> None:
            nonlocal bytes_counted, files_counted
            cursor = span.start
            for sl in span.slices:
                if self.cancel_evt.is_set():
                    raise CancelledError("已取消")
                gap = sl.offset - cursor
                while gap > 0:
                    chunk = stream_reader(min(COPY_BUFFER_SIZE, gap))
                    if not chunk:
                        raise LauncherError(f"区间流提前结束（{span.pack_id}，间隙还差 {gap} 字节）")
                    n = len(chunk)
                    gap -= n
                    cursor += n
                    bytes_counted += n
                    with self._lock:
                        self._done_bytes += n
                    self._emit_progress(stage, "文件", force=False)

                primary = sl.targets[0]
                primary_path = safe_local_path(game_root, primary.path)
                os.makedirs(os.path.dirname(primary_path), exist_ok=True)
                tmp_path = primary_path + ".part"
                h = hashlib.sha256()
                remaining = sl.size
                try:
                    with open(tmp_path, "wb") as out:
                        while remaining > 0:
                            if self.cancel_evt.is_set():
                                raise CancelledError("已取消")
                            chunk = stream_reader(min(COPY_BUFFER_SIZE, remaining))
                            if not chunk:
                                raise LauncherError(f"包内容不足：{primary.path} 还差 {remaining} 字节")
                            out.write(chunk)
                            h.update(chunk)
                            n = len(chunk)
                            remaining -= n
                            cursor += n
                            bytes_counted += n
                            with self._lock:
                                self._done_bytes += n
                            self._emit_progress(stage, "文件", force=False)

                    if h.hexdigest().lower() != sl.sha256.lower():
                        raise LauncherError(f"文件 SHA-256 校验失败：{primary.path}")

                    # Write any deduplicated co-targets before moving primary into place
                    for extra in sl.targets[1:]:
                        extra_path = safe_local_path(game_root, extra.path)
                        os.makedirs(os.path.dirname(extra_path), exist_ok=True)
                        extra_tmp = extra_path + ".part"
                        try:
                            shutil.copyfile(tmp_path, extra_tmp)
                            os.replace(extra_tmp, extra_path)
                        except Exception:
                            _safe_unlink(extra_tmp)
                            raise

                    os.replace(tmp_path, primary_path)
                except Exception:
                    _safe_unlink(tmp_path)
                    raise

                n_files = len(sl.targets)
                files_counted += n_files
                with self._lock:
                    self._done_items += n_files
                    self._current_item = primary.path
                self._emit_progress(stage, "文件", force=False)

        if self._use_proxy_opener:
            opener = _make_opener()
            req = Request(
                url,
                headers={
                    "Accept-Encoding": "identity",
                    "Range": f"bytes={span.start}-{end_incl}",
                    "User-Agent": "XYY_Mac_Helper/DistClient",
                },
            )
            try:
                with opener.open(req, timeout=READ_TIMEOUT_SEC) as resp:
                    status = getattr(resp, "status", 0)
                    full_ok = status == 200 and span.start == 0 and span.pack_size == span.end
                    if status != 206 and not full_ok:
                        raise LauncherError(f"服务端未按 Range 响应（HTTP {status}）：{url}")
                    drain_stream(resp.read)
            except CancelledError:
                raise
            except (HTTPError, URLError, OSError, http.client.HTTPException) as exc:
                raise LauncherError(_describe_net_error(exc, url))
            return bytes_counted, files_counted

        try:
            resp = self._http_pool.open_range(rel_path, span.start, end_incl)
            status = resp.status
            full_ok = status == 200 and span.start == 0 and span.pack_size == span.end
            if status != 206 and not full_ok:
                resp.read()
                raise LauncherError(f"HTTP {status} {resp.reason}：{url}")
            drain_stream(resp.read)
            # Ensure keep-alive socket is completely drained & reusable
            if (resp.getheader("Connection") or "").lower() == "close":
                self._http_pool.close_thread_conn()
        except CancelledError:
            self._http_pool.close_thread_conn()
            raise
        except (OSError, http.client.HTTPException) as exc:
            self._http_pool.close_thread_conn()
            raise LauncherError(_describe_net_error(exc, url))

        return bytes_counted, files_counted

    def fetch_file_range(self, entry: DistFileEntry, target_path: str) -> None:
        url = pack_url(self.base_url, entry.pack_id)
        opener = _make_opener()
        last_err = ""
        for attempt in range(1, MAX_RETRY_PER_PACK + 1):
            if self.cancel_evt.is_set():
                raise CancelledError("已取消")
            tmp = target_path + ".part"
            try:
                os.makedirs(os.path.dirname(target_path), exist_ok=True)
                if entry.size == 0:
                    with open(tmp, "wb"):
                        pass
                else:
                    req = Request(
                        url,
                        headers={
                            "Accept-Encoding": "identity",
                            "Range": f"bytes={entry.offset}-{entry.offset + entry.size - 1}",
                            "User-Agent": "XYY_Mac_Helper/DistClient",
                        },
                    )
                    with opener.open(req, timeout=READ_TIMEOUT_SEC) as resp:
                        status = getattr(resp, "status", 0)
                        if status != 206:
                            raise LauncherError(f"服务端未按 Range 响应（HTTP {status}），无法精确修复")
                        remaining = entry.size
                        with open(tmp, "wb") as out:
                            while remaining > 0:
                                if self.cancel_evt.is_set():
                                    raise CancelledError("已取消")
                                chunk = resp.read(min(COPY_BUFFER_SIZE, remaining))
                                if not chunk:
                                    break
                                out.write(chunk)
                                remaining -= len(chunk)
                        if remaining > 0:
                            raise LauncherError(f"内容不足，还差 {remaining} 字节")

                if sha256_file(tmp).lower() != entry.sha256.lower():
                    raise LauncherError("提取内容 SHA-256 校验失败")
                os.replace(tmp, target_path)
                return
            except CancelledError:
                _safe_unlink(tmp)
                raise
            except Exception as exc:
                _safe_unlink(tmp)
                last_err = _describe_net_error(exc, url) if isinstance(exc, (HTTPError, URLError)) else str(exc)

            if attempt < MAX_RETRY_PER_PACK:
                time.sleep(0.4 * attempt)

        raise LauncherError(f"修复 {entry.path} 失败：{last_err}")


def _safe_unlink(path: str) -> None:
    try:
        if os.path.isfile(path) or os.path.islink(path):
            os.unlink(path)
    except OSError:
        pass


# ---------------------------------------------------------------------------
# Local Inspection & Installer (Plan / Extract / Verify / Repair)
# ---------------------------------------------------------------------------

def dir_size_bytes(path: str) -> int:
    if not os.path.isdir(path):
        return 0
    total = 0
    for root, _, files in os.walk(path):
        for fn in files:
            try:
                total += os.path.getsize(os.path.join(root, fn))
            except OSError:
                pass
    return total


def _read_manifest_header(manifest_path: str) -> dict[str, str]:
    """Read only leading `#key\tvalue` header lines from manifest.tsv (<1ms)."""
    hdr: dict[str, str] = {}
    if not os.path.isfile(manifest_path):
        return hdr
    try:
        with open(manifest_path, "r", encoding="utf-8", errors="replace") as f:
            for _ in range(32):
                line = f.readline()
                if not line:
                    break
                if not line.startswith("#"):
                    break
                key, _, val = line[1:].rstrip("\r\n").partition("\t")
                if key:
                    hdr[key.strip().lower()] = unescape_tsv(val.strip())
    except OSError:
        pass
    return hdr


def _find_game_exe_in_dir(cand_dir: str, exec_rel: str) -> tuple[str, bool]:
    """Check preferred exec_rel first, then fallback to any non-crashhandler .exe in cand_dir."""
    if exec_rel:
        pref = os.path.join(cand_dir, exec_rel.replace("\\", "/"))
        if os.path.isfile(pref):
            return pref, True
    try:
        for ent in os.scandir(cand_dir):
            if not ent.is_file():
                continue
            low = ent.name.lower()
            if low.endswith(".exe") and "crashhandler" not in low and "unins" not in low:
                return ent.path, True
    except OSError:
        pass
    fallback = os.path.join(cand_dir, (exec_rel or "summer_pc.exe").replace("\\", "/"))
    return fallback, False


def _extract_win_build_meta(note: str, dir_name: str) -> tuple[str, str]:
    """Extract (cl, build_type) from manifest note or folder name."""
    text = f"{note} {dir_name}"
    cl = ""
    m_cl = re.search(r"\bCL[_ -]?(\d{5,})\b", text, re.IGNORECASE)
    if m_cl:
        cl = m_cl.group(1)

    low_note = (note or "").lower()
    low_dir = (dir_name or "").lower()
    build_type = ""
    if "development" in low_note or low_note.startswith("w_dev") or "dev" in re.split(r"[\s|_\-]+", low_note):
        build_type = "development"
    elif "release" in re.split(r"[\s|_\-]+", low_note) or low_note.startswith("w_r_"):
        build_type = "release"
    elif "dev" in re.split(r"[\s|_\-]+", low_dir):
        build_type = "development"
    elif "release" in re.split(r"[\s|_\-]+", low_dir):
        build_type = "release"
    return cl, build_type


def _list_running_pids_for_dir(repo_dir: str, exec_name: str) -> list[int]:
    """Match running game processes belonging to a specific repo_dir (fallback to exec_name)."""
    name = os.path.basename(exec_name or "summer_pc.exe").lower()
    dir_low = os.path.abspath(repo_dir).lower()
    matched: list[int] = []
    try:
        proc = subprocess.run(["/bin/ps", "-axo", "pid=,command="], capture_output=True, text=True, timeout=5)
        for line in proc.stdout.splitlines():
            s = line.strip()
            if not s:
                continue
            parts = s.split(None, 1)
            if len(parts) < 2 or not parts[0].isdigit():
                continue
            cmd_low = parts[1].lower()
            if name in cmd_low and dir_low in cmd_low:
                matched.append(int(parts[0]))
    except Exception:
        pass
    return matched


VERSIONS_META_CACHE_PATH = os.path.join(LAUNCHER_STATE_DIR, "versions_meta_cache.json")
_UNITY_BUNDLE_VER_RE = re.compile(rb"(?:^|[\x00-\x1f])(0\.\d+\.(\d{5,7})\.\d{5,12})(?:[\x00-\x1f]|$)")
_NOTE_TIME_RE = re.compile(r"\b(\d{4}-\d{2}-\d{2}\s+\d{2}:\d{2}(?::\d{2})?)\b")


def _load_versions_meta_cache() -> dict[str, dict[str, dict[str, str]]]:
    if not os.path.isfile(VERSIONS_META_CACHE_PATH):
        return {}
    try:
        with open(VERSIONS_META_CACHE_PATH, "r", encoding="utf-8") as f:
            data = json.load(f)
        return data if isinstance(data, dict) else {}
    except Exception:
        return {}


def _save_versions_meta_cache(branch: str, items: list[dict[str, Any]]) -> None:
    if not branch or not items:
        return
    try:
        cache = _load_versions_meta_cache()
        bkey = normalize_branch_path(branch)
        entry = cache.get(bkey) if isinstance(cache.get(bkey), dict) else {}
        for it in items:
            rev = str(it.get("revision") or "").strip()
            if not rev:
                continue
            entry[rev] = {
                "cl": str(it.get("changelist") or "").strip(),
                "build_type": str(it.get("build_type") or "").strip(),
                "note": str(it.get("message") or it.get("note") or "").strip(),
                "date": str(it.get("date") or "").strip(),
            }
        cache[bkey] = entry
        os.makedirs(LAUNCHER_STATE_DIR, exist_ok=True)
        tmp = VERSIONS_META_CACHE_PATH + ".tmp"
        with open(tmp, "w", encoding="utf-8") as f:
            json.dump(cache, f, ensure_ascii=False)
        os.replace(tmp, VERSIONS_META_CACHE_PATH)
    except Exception:
        pass


def _lookup_remote_version_meta(base_url: str, branch: str, revision: str) -> dict[str, str]:
    """Look up (branch, revision) metadata from local cache first, then quick versions.json fetch."""
    bkey = normalize_branch_path(branch)
    rev = str(revision or "").strip()
    if not bkey or not rev:
        return {}
    cache = _load_versions_meta_cache()
    cached = (cache.get(bkey) or {}).get(rev)
    if isinstance(cached, dict) and (cached.get("cl") or cached.get("note")):
        return cached
    if not base_url:
        return cached if isinstance(cached, dict) else {}
    try:
        raw = http_get_json(versions_url(base_url, bkey), allow_404=True, timeout=4)
        vlist = raw.get("versions", []) if isinstance(raw, dict) else []
        parsed: list[dict[str, Any]] = []
        matched: dict[str, str] = {}
        for v in vlist:
            if not isinstance(v, dict):
                continue
            r = str(_parse_int(str(v.get("revision") or 0)))
            if r == "0":
                continue
            bt = str(v.get("build_type") or "").strip().lower()
            cl = str(v.get("changelist") or "").strip()
            note = str(v.get("note") or "").strip()
            dt = _fmt_iso_local(str(v.get("published_at") or ""))
            parsed.append({"revision": r, "changelist": cl, "build_type": bt, "message": note, "date": dt})
            if r == rev:
                matched = {"cl": cl, "build_type": bt, "note": note, "date": dt}
        if parsed:
            _save_versions_meta_cache(bkey, parsed)
        return matched
    except Exception:
        return cached if isinstance(cached, dict) else {}


def _extract_unity_bundle_version(cand_dir: str, exec_abs: str) -> tuple[str, str]:
    """Read Unity bundleVersion (e.g. `0.0.250398.1524403558`) & embedded CL from globalgamemanagers (<3ms)."""
    cands: list[str] = []
    if exec_abs:
        stem = os.path.splitext(os.path.basename(exec_abs))[0]
        cands.append(os.path.join(cand_dir, f"{stem}_Data", "globalgamemanagers"))
    try:
        for ent in os.scandir(cand_dir):
            if ent.is_dir() and ent.name.endswith("_Data"):
                ggm = os.path.join(ent.path, "globalgamemanagers")
                if ggm not in cands:
                    cands.append(ggm)
    except OSError:
        pass
    for ggm in cands:
        if not os.path.isfile(ggm):
            continue
        try:
            with open(ggm, "rb") as f:
                data = f.read(4 * 1024 * 1024)
            m = _UNITY_BUNDLE_VER_RE.search(data)
            if m:
                ver_str = m.group(1).decode("ascii", errors="ignore")
                cl_str = m.group(2).decode("ascii", errors="ignore")
                return ver_str, cl_str
        except OSError:
            continue
    return "", ""


def _extract_build_time(note: str, created_raw: str) -> str:
    m = _NOTE_TIME_RE.search(note or "")
    if m:
        return m.group(1)
    if created_raw:
        return _fmt_iso_local(created_raw)
    return ""


def _format_pipeline_note(cl: str, note: str, app_version: str = "") -> str:
    parts: list[str] = []
    if cl:
        parts.append(f"CL{cl}")
    if note:
        parts.append(note)
    elif app_version:
        parts.append(f"v{app_version}")
    return " ".join(parts)


def scan_local_builds(
    storage_root: str,
    exec_rel: str,
    active_repo_dir: str,
    global_pids: Optional[list[int]] = None,
    base_url: str = "",
) -> list[dict[str, Any]]:
    """Scan storage_root for all existing Windows builds (Helper-managed & manually placed)."""
    sroot = os.path.abspath(os.path.expanduser((storage_root or "").strip()))
    if not sroot or not os.path.isdir(sroot):
        return []

    active_abs = os.path.abspath(active_repo_dir) if active_repo_dir else ""
    candidates: list[tuple[str, str]] = []  # (dir_path, display_dir_name)

    # Check if storage_root itself directly holds a build
    root_exe, root_has_exe = _find_game_exe_in_dir(sroot, exec_rel)
    root_has_meta = os.path.isfile(os.path.join(sroot, LOCAL_STATE_DIR, LOCAL_STATE_NAME)) or os.path.isfile(
        os.path.join(sroot, LOCAL_STATE_DIR, LOCAL_MANIFEST_NAME)
    )
    if root_has_exe or root_has_meta:
        candidates.append((sroot, os.path.basename(sroot)))

    # Scan all non-hidden direct subdirectories (Game_* and manually placed build folders)
    try:
        for ent in os.scandir(sroot):
            if ent.name.startswith("."):
                continue
            if ent.is_symlink() or not ent.is_dir(follow_symlinks=False):
                continue
            candidates.append((os.path.abspath(ent.path), ent.name))
    except OSError:
        pass

    found: list[dict[str, Any]] = []
    seen: set[str] = set()
    for cand_dir, dir_name in candidates:
        rp = os.path.realpath(cand_dir)
        if rp in seen:
            continue
        state_dir = os.path.join(cand_dir, LOCAL_STATE_DIR)
        state_path = os.path.join(state_dir, LOCAL_STATE_NAME)
        manifest_path = os.path.join(state_dir, LOCAL_MANIFEST_NAME)
        exec_abs, exec_exists = _find_game_exe_in_dir(cand_dir, exec_rel)
        has_state = os.path.isfile(state_path)
        has_manifest = os.path.isfile(manifest_path)
        if not (exec_exists or has_state or has_manifest):
            continue
        seen.add(rp)

        st = DistLocalState.load(state_path) if has_state else DistLocalState()
        m_hdr = _read_manifest_header(manifest_path) if has_manifest else {}

        rev_int = st.revision if st.revision > 0 else _parse_int(m_hdr.get("revision", ""))
        revision = str(rev_int) if rev_int > 0 else ""

        branch = (st.branch or m_hdr.get("branch") or "").strip()
        if not branch:
            if dir_name.startswith("Game_"):
                branch = dir_name[len("Game_"):]
            else:
                branch = dir_name

        note = (st.note or m_hdr.get("note") or "").strip()
        note_cl, note_bt = _extract_win_build_meta(note, dir_name)

        # Tier 1: Local Unity binary globalgamemanagers bundleVersion (`0.0.<CL>.<ts>`)
        app_version = st.app_version.strip()
        bin_cl = ""
        if not app_version or not (st.cl or note_cl):
            b_ver, b_cl = _extract_unity_bundle_version(cand_dir, exec_abs)
            app_version = app_version or b_ver
            bin_cl = b_cl

        cl = (st.cl or note_cl or bin_cl).strip()
        build_type = (st.build_type or note_bt).strip().lower()
        build_time = (st.build_time or _extract_build_time(note, m_hdr.get("created", ""))).strip()

        # Tier 2: Cached / quick remote versions.json backfill when cl or note still missing
        if branch and revision and (not cl or not note):
            rm = _lookup_remote_version_meta(base_url, branch, revision)
            if rm:
                cl = cl or rm.get("cl", "")
                note = note or rm.get("note", "")
                build_type = build_type or rm.get("build_type", "")
                build_time = build_time or _extract_build_time(note, "") or rm.get("date", "")

        pipeline_note = _format_pipeline_note(cl, note, app_version)

        size_bytes = _parse_int(m_hdr.get("bytes", ""))
        if size_bytes <= 0:
            size_bytes = dir_size_bytes(cand_dir)

        updated_raw = st.installed_at or m_hdr.get("created", "")
        updated_at = _fmt_iso_local(updated_raw) if updated_raw else ""
        mtime = 0.0
        try:
            mtime = os.path.getmtime(exec_abs if exec_exists else cand_dir)
            if not updated_at:
                updated_at = datetime.fromtimestamp(mtime).astimezone().strftime("%Y-%m-%d %H:%M")
        except OSError:
            pass

        is_active = bool(active_abs and os.path.abspath(cand_dir) == active_abs)
        pids = _list_running_pids_for_dir(cand_dir, os.path.basename(exec_abs))
        if not pids and is_active and global_pids:
            pids = list(global_pids)

        found.append({
            "dir_name": dir_name,
            "repo_dir": cand_dir,
            "branch": branch,
            "revision": revision,
            "cl": cl,
            "build_type": build_type,
            "note": note,
            "pipeline_note": pipeline_note,
            "app_version": app_version,
            "build_time": build_time,
            "size_bytes": size_bytes,
            "updated_at": updated_at,
            "exec_path": exec_abs,
            "exec_exists": exec_exists,
            "has_manifest": has_manifest,
            "is_active": is_active,
            "running": len(pids) > 0,
            "running_pids": pids,
            "_sort_mtime": mtime,
        })

    found.sort(
        key=lambda x: (
            1 if x["is_active"] else 0,
            1 if x["running"] else 0,
            x["updated_at"],
            x["_sort_mtime"],
            x["dir_name"],
        ),
        reverse=True,
    )
    for item in found:
        item.pop("_sort_mtime", None)
    return found


def inspect_local_repo(repo_dir: str, exec_rel: str) -> dict[str, Any]:
    state_dir = os.path.join(repo_dir, LOCAL_STATE_DIR)
    state_path = os.path.join(state_dir, LOCAL_STATE_NAME)
    manifest_path = os.path.join(state_dir, LOCAL_MANIFEST_NAME)
    tmp_dir = os.path.join(state_dir, LOCAL_TEMP_DIR)

    st = DistLocalState.load(state_path)
    m_hdr = _read_manifest_header(manifest_path) if os.path.isfile(manifest_path) else {}
    has_manifest = os.path.isfile(manifest_path)
    exec_abs = os.path.join(repo_dir, exec_rel.replace("\\", "/")) if exec_rel else ""
    exec_exists = bool(exec_abs and os.path.isfile(exec_abs))
    pending_bytes = dir_size_bytes(tmp_dir) if os.path.isdir(tmp_dir) else 0
    has_files = False
    if os.path.isdir(repo_dir):
        try:
            with os.scandir(repo_dir) as it:
                has_files = next(it, None) is not None
        except OSError:
            has_files = False

    note = (st.note or m_hdr.get("note") or "").strip()
    note_cl, _ = _extract_win_build_meta(note, os.path.basename(repo_dir))
    app_version = st.app_version.strip()
    bin_cl = ""
    if exec_exists and (not app_version or not (st.cl or note_cl)):
        b_ver, b_cl = _extract_unity_bundle_version(repo_dir, exec_abs)
        app_version = app_version or b_ver
        bin_cl = b_cl
    cl = (st.cl or note_cl or bin_cl).strip()

    return {
        "repo_dir": repo_dir,
        "exists": os.path.isdir(repo_dir),
        "has_files": has_files,
        "is_svn": has_manifest,  # legacy field name kept for smooth decode compatibility
        "has_manifest": has_manifest,
        "revision": str(st.revision) if st.revision > 0 else "",
        "pending_revision": str(st.pending_revision) if st.pending_revision > 0 else "",
        "pending_bytes": pending_bytes,
        "installed_at": st.installed_at,
        "cl": cl,
        "app_version": app_version,
        "note": note,
        "url": "",
        "exec_path": exec_abs,
        "exec_exists": exec_exists,
        "size_mb": 0,
    }


def _file_matches_size(path: str, size: int) -> bool:
    try:
        return os.path.isfile(path) and os.path.getsize(path) == size
    except OSError:
        return False


def _file_matches_hash(path: str, entry: DistFileEntry) -> bool:
    if not _file_matches_size(path, entry.size):
        return False
    try:
        return sha256_file(path).lower() == entry.sha256.lower()
    except OSError:
        return False


def _plan_update(
    game_root: str,
    local: Optional[DistManifest],
    target: DistManifest,
    verify_existing: bool,
    cancel_evt: threading.Event,
    emitter: EventEmitter,
) -> tuple[list[DistFileEntry], list[str], list[DistPackRef], int]:
    local_by_path = local.index_by_path_ci() if local else {}
    files_to_write: list[DistFileEntry] = []
    reused = 0
    total_files = len(target.files)
    last_ts = time.monotonic()

    for idx, want in enumerate(target.files, 1):
        if cancel_evt.is_set():
            raise CancelledError("已取消")
        lpath = safe_local_path(game_root, want.path)
        have = local_by_path.get(want.path.lower())
        same_in_manifest = bool(have and have.sha256.lower() == want.sha256.lower())

        if same_in_manifest and not verify_existing:
            if _file_matches_size(lpath, want.size):
                continue
        elif verify_existing or same_in_manifest:
            if _file_matches_hash(lpath, want):
                reused += 1
                continue
        files_to_write.append(want)

        if verify_existing and (time.monotonic() - last_ts) >= 0.25:
            last_ts = time.monotonic()
            emitter.emit(
                "progress",
                stage="扫描已有文件（可复用免重下）",
                done_files=idx,
                total_files=total_files,
                item_unit="文件",
                done_bytes=0,
                total_bytes=0,
                fraction=round(idx / float(max(1, total_files)), 4),
                speed_mb_s=0.0,
                eta_sec=-1,
                current_file=want.path,
            )

    needed_packs: dict[str, DistPackRef] = {}
    for e in files_to_write:
        if e.pack_id in needed_packs:
            continue
        pref = target.packs.get(e.pack_id)
        if not pref:
            raise LauncherError(f"目标清单缺少包声明：{e.pack_id}")
        needed_packs[e.pack_id] = pref

    files_to_delete: list[str] = []
    if local:
        target_by_path = target.index_by_path_ci()
        for e in local.files:
            if e.path.lower() not in target_by_path:
                files_to_delete.append(e.path)

    return files_to_write, files_to_delete, list(needed_packs.values()), reused


def _delete_obsolete_files(game_root: str, rel_paths: list[str]) -> None:
    root_abs = os.path.abspath(game_root)
    for rel in rel_paths:
        try:
            full = safe_local_path(game_root, rel)
            _safe_unlink(full)
            parent = os.path.dirname(full)
            while parent != root_abs and parent.startswith(root_abs + os.sep):
                if os.path.basename(parent) == LOCAL_STATE_DIR:
                    break
                try:
                    os.rmdir(parent)
                except OSError:
                    break
                parent = os.path.dirname(parent)
        except Exception:
            pass


def _resolve_target_manifest(
    base_url: str,
    branch: str,
    revision: int,
    local: Optional[DistManifest],
    cancel_evt: threading.Event,
    emitter: EventEmitter,
) -> DistManifest:
    if local and local.revision > 0 and local.revision != revision and local.branch == branch:
        d_url = diff_url(base_url, branch, revision, local.revision)
        text = http_get_text(d_url, cancel_evt=cancel_evt, allow_404=True)
        if text is not None:
            try:
                diff = DistManifestDiff.parse_tsv(text)
                target = local.apply_diff(diff)
                emitter.log("INFO", f"已取得差分清单 r{local.revision} → r{revision}（变化 {len(diff.changed)} 项，删除 {len(diff.removed)} 项）")
                return target
            except Exception as exc:
                emitter.log("WARN", f"差分合并失败，回落全量清单：{exc}")
        else:
            emitter.log("INFO", f"无 r{local.revision} → r{revision} 差分，拉取全量清单…")

    m_url = manifest_url(base_url, branch, revision)
    text = http_get_text(m_url, cancel_evt=cancel_evt)
    assert text is not None
    target = DistManifest.parse_tsv(text)
    if not target.files:
        raise LauncherError("目标版本清单为空，可能是服务端数据异常")
    if not target.branch:
        target.branch = branch
    if target.revision <= 0:
        target.revision = revision
    return target


# ---------------------------------------------------------------------------
# CrossOver 26.1 & Free Open-Source Wine + Apple D3DMetal (GPTK) Runners
# ---------------------------------------------------------------------------

def resolve_crossover_app(crossover_path: str = "") -> str:
    p = os.path.expanduser((crossover_path or "").strip()).rstrip("/")
    return p or CROSSOVER_APP


def inspect_crossover(crossover_path: str = "") -> dict[str, Any]:
    app_path = resolve_crossover_app(crossover_path)
    bin_dir = os.path.join(app_path, "Contents/SharedSupport/CrossOver/bin")
    wine_bin = os.path.join(bin_dir, "wine")
    cxbottle_bin = os.path.join(bin_dir, "cxbottle")
    installed = os.path.isdir(app_path) and os.path.isfile(wine_bin)
    version = ""
    if installed:
        plist = os.path.join(app_path, "Contents/Info.plist")
        try:
            version = subprocess.check_output(
                ["/usr/bin/defaults", "read", plist, "CFBundleShortVersionString"],
                stdin=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
                timeout=3,
            ).decode("utf-8", errors="ignore").strip()
        except Exception:
            pass
    bottles: list[str] = []
    if os.path.isdir(CROSSOVER_BOTTLES_DIR):
        for name in sorted(os.listdir(CROSSOVER_BOTTLES_DIR)):
            full = os.path.join(CROSSOVER_BOTTLES_DIR, name)
            if os.path.isdir(full) and os.path.isfile(os.path.join(full, "cxbottle.conf")):
                bottles.append(name)
    return {
        "installed": installed,
        "app_path": app_path,
        "version": version,
        "wine_bin": wine_bin,
        "cxbottle_bin": cxbottle_bin,
        "bottles": bottles,
        "default_bottle": DEFAULT_BOTTLE_NAME,
    }


def _wine_bin_from_candidate(cand: str) -> tuple[str, str, str]:
    """Resolve an .app bundle, directory, or executable to (wine_bin, wine_lib_dir, display_path)."""
    p = os.path.expanduser((cand or "").strip()).rstrip("/")
    if not p:
        return "", "", ""
    if os.path.isfile(p) and os.access(p, os.X_OK):
        parent_bin = os.path.dirname(p)
        lib_dir = os.path.normpath(os.path.join(parent_bin, "..", "lib"))
        return p, lib_dir, p
    if os.path.isdir(p):
        rel_bins = [
            "Contents/SharedSupport/wine/bin/wine",
            "Contents/SharedSupport/wine/bin/wine64",
            "Contents/Resources/wine/bin/wine",
            "Contents/Resources/wine/bin/wine64",
            "bin/wine",
            "bin/wine64",
            "wine/bin/wine",
            "wine/bin/wine64",
        ]
        for rb in rel_bins:
            full = os.path.join(p, rb)
            if os.path.isfile(full) and os.access(full, os.X_OK):
                lib_dir = os.path.normpath(os.path.join(os.path.dirname(full), "..", "lib"))
                return full, lib_dir, p
    return "", "", ""


def _detect_d3dmetal(wine_lib_dir: str) -> tuple[bool, str, str]:
    """
    Detect Apple's official free Game Porting Toolkit (D3DMetal.framework).
    Returns (found, external_lib_dir, wine_dll_dir).
    """
    candidates: list[tuple[str, str]] = []
    if wine_lib_dir:
        candidates.append((os.path.join(wine_lib_dir, "external"), os.path.join(wine_lib_dir, "wine/x86_64-windows")))
    candidates.extend([
        (os.path.join(GPTK_DEFAULT_DIR, "lib/external"), os.path.join(GPTK_DEFAULT_DIR, "lib/wine/x86_64-windows")),
        (os.path.join(GPTK_DEFAULT_DIR, "external"), os.path.join(GPTK_DEFAULT_DIR, "wine/x86_64-windows")),
    ])
    for ext_dir, dll_dir in candidates:
        fw = os.path.join(ext_dir, "D3DMetal.framework")
        if os.path.isdir(fw):
            return True, ext_dir, dll_dir if os.path.isdir(dll_dir) else ""
    return False, "", ""


def inspect_wine(wine_path: str = "", bottle_name: str = DEFAULT_BOTTLE_NAME) -> dict[str, Any]:
    candidates: list[str] = []
    if (wine_path or "").strip():
        candidates.append(wine_path.strip())
    else:
        candidates.extend([
            "/Applications/Wine Crossover.app",
            "/Applications/Wine Staging.app",
            "/Applications/Wine Stable.app",
            shutil.which("wine64") or "",
            shutil.which("wine") or "",
            "/opt/homebrew/bin/wine64",
            "/opt/homebrew/bin/wine",
            "/usr/local/bin/wine64",
            "/usr/local/bin/wine",
        ])

    wine_bin = ""
    wine_lib = ""
    resolved_path = os.path.expanduser((wine_path or "").strip())
    for c in candidates:
        wb, wl, dp = _wine_bin_from_candidate(c)
        if wb:
            wine_bin, wine_lib, resolved_path = wb, wl, dp
            break

    version = ""
    if resolved_path.endswith(".app"):
        plist = os.path.join(resolved_path, "Contents/Info.plist")
        if os.path.isfile(plist):
            try:
                version = subprocess.check_output(
                    ["/usr/bin/defaults", "read", plist, "CFBundleShortVersionString"],
                    stdin=subprocess.DEVNULL,
                    stderr=subprocess.DEVNULL,
                    timeout=3,
                ).decode("utf-8", errors="ignore").strip()
            except Exception:
                pass
    if wine_bin and not version:
        try:
            version = subprocess.check_output(
                [wine_bin, "--version"],
                stdin=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
                timeout=4,
            ).decode("utf-8", errors="ignore").strip()
        except Exception:
            pass

    d3d_ok, d3d_ext, d3d_dll = _detect_d3dmetal(wine_lib)
    prefix_dir = os.path.join(WINE_PREFIXES_DIR, bottle_name or DEFAULT_BOTTLE_NAME)

    return {
        "installed": bool(wine_bin),
        "wine_bin": wine_bin,
        "wine_lib": wine_lib,
        "wine_path": resolved_path,
        "version": version,
        "d3dmetal_installed": d3d_ok,
        "d3dmetal_ext_dir": d3d_ext,
        "d3dmetal_dll_dir": d3d_dll,
        "prefix_dir": prefix_dir,
    }


def _update_cxbottle_env(bottle_name: str, env_map: dict[str, str]) -> None:
    """Safely update [EnvironmentVariables] keys in bottle's cxbottle.conf."""
    conf_path = os.path.join(CROSSOVER_BOTTLES_DIR, bottle_name, "cxbottle.conf")
    if not os.path.isfile(conf_path):
        return
    with open(conf_path, "r", encoding="utf-8", errors="replace") as f:
        lines = [ln.rstrip("\r") for ln in f.read().splitlines()]

    sec_start = -1
    sec_end = len(lines)
    for i, line in enumerate(lines):
        s = line.strip()
        if s == "[EnvironmentVariables]":
            sec_start = i
            continue
        if sec_start >= 0 and s.startswith("[") and s.endswith("]"):
            sec_end = i
            break

    if sec_start < 0:
        lines.append("")
        lines.append("[EnvironmentVariables]")
        for k, v in env_map.items():
            lines.append(f'"{k}" = "{v}"')
    else:
        existing_idx: dict[str, int] = {}
        for i in range(sec_start + 1, sec_end):
            m = re.match(r'^\s*"([^"]+)"\s*=', lines[i])
            if m:
                existing_idx[m.group(1)] = i
        insert_lines: list[str] = []
        for k, v in env_map.items():
            entry = f'"{k}" = "{v}"'
            if k in existing_idx:
                lines[existing_idx[k]] = entry
            else:
                insert_lines.append(entry)
        if insert_lines:
            lines[sec_end:sec_end] = insert_lines

    tmp = conf_path + ".tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        f.write("\n".join(lines) + "\n")
    os.replace(tmp, conf_path)


def _set_retina_mode(wine_bin: str, bottle_name: str, enabled: bool) -> None:
    """Keep RetinaMode=N by default so macOS doesn't render at 4x HiDPI pixel cost."""
    if not wine_bin or not os.path.isfile(wine_bin):
        return
    val = "Y" if enabled else "N"
    try:
        subprocess.run(
            [
                wine_bin, "--bottle", bottle_name,
                "reg", "add", r"HKCU\Software\Wine\Mac Driver",
                "/v", "RetinaMode", "/t", "REG_SZ", "/d", val, "/f",
            ],
            stdin=subprocess.DEVNULL,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            timeout=20,
        )
    except Exception:
        pass


def ensure_wine_prefix(
    wine_bin: str,
    prefix_dir: str,
    high_res: bool,
    base_env: dict[str, str],
    emitter: Optional[EventEmitter] = None,
) -> None:
    os.makedirs(prefix_dir, exist_ok=True)
    created = not os.path.isfile(os.path.join(prefix_dir, "system.reg"))
    env = base_env.copy()
    env["WINEPREFIX"] = prefix_dir
    env["WINEARCH"] = "win64"
    env.setdefault("WINEDLLOVERRIDES", "mscoree,mshtml=")
    if created:
        if emitter:
            emitter.log("INFO", f"首次初始化免费 Wine 独立容器：{prefix_dir}（win64）…")
        proc = subprocess.run(
            [wine_bin, "wineboot", "--init"],
            env=env,
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            timeout=120,
        )
        if proc.returncode != 0:
            msg = proc.stdout.decode("utf-8", errors="replace").strip()[-300:]
            raise LauncherError(f"初始化 Wine 容器失败（exit={proc.returncode}）：{msg}")
        if emitter:
            emitter.log("OK", "Wine 独立容器初始化完成")

    val = "Y" if high_res else "N"
    if created or not high_res:
        try:
            subprocess.run(
                [
                    wine_bin, "reg", "add", r"HKCU\Software\Wine\Mac Driver",
                    "/v", "RetinaMode", "/t", "REG_SZ", "/d", val, "/f",
                ],
                env=env,
                stdin=subprocess.DEVNULL,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
                timeout=20,
            )
        except Exception:
            pass


def build_perf_env_map(
    backend: str = "d3dmetal",
    msync: bool = True,
    metalfx: bool = True,
    avx: bool = True,
    metal_hud: bool = False,
) -> dict[str, str]:
    b = (backend or "d3dmetal").strip().lower()
    if b not in ("d3dmetal", "dxmt", "dxvk", "wined3d"):
        b = "d3dmetal"
    return {
        "CX_GRAPHICS_BACKEND": b,
        "WINEMSYNC": "1" if msync else "0",
        "WINEESYNC": "0",
        "D3DM_ENABLE_METALFX": "1" if (b == "d3dmetal" and metalfx) else "0",
        "DXMT_ENABLE_NVEXT": "1" if b == "dxmt" else "0",
        "ROSETTA_ADVERTISE_AVX": "1" if avx else "0",
        "MTL_HUD_ENABLED": "1" if metal_hud else "0",
    }


def ensure_crossover_bottle(
    bottle_name: str,
    backend: str,
    msync: bool,
    metalfx: bool,
    avx: bool,
    metal_hud: bool,
    high_res: bool,
    crossover_path: str = "",
    emitter: Optional[EventEmitter] = None,
) -> dict[str, Any]:
    cx = inspect_crossover(crossover_path)
    if not cx["installed"]:
        raise LauncherError(
            f"未在 {cx['app_path']} 检测到 CrossOver。请确认 CrossOver 路径，或在右侧切换「Wine + D3DMetal (免费)」备选方案。"
        )
    bottle_dir = os.path.join(CROSSOVER_BOTTLES_DIR, bottle_name)
    created = False
    if not os.path.isfile(os.path.join(bottle_dir, "cxbottle.conf")):
        if emitter:
            emitter.log("INFO", f"正在创建高性能 CrossOver 容器 `{bottle_name}`（win11_64）…")
        proc = subprocess.run(
            [
                cx["cxbottle_bin"],
                "--bottle", bottle_name,
                "--create",
                "--template", "win11_64",
                "--description", "XYY_Mac_Helper High-Performance Game Bottle",
            ],
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            timeout=120,
        )
        if proc.returncode != 0:
            msg = proc.stdout.decode("utf-8", errors="replace").strip()
            raise LauncherError(f"创建 CrossOver 容器失败：{msg or proc.returncode}")
        created = True
        if emitter:
            emitter.log("OK", f"容器 `{bottle_name}` 创建完成")

    env_map = build_perf_env_map(
        backend=backend, msync=msync, metalfx=metalfx, avx=avx, metal_hud=metal_hud
    )
    _update_cxbottle_env(bottle_name, env_map)
    if created or not high_res:
        _set_retina_mode(cx["wine_bin"], bottle_name, enabled=high_res)
    return cx


def list_running_game_pids(exec_name: str = "summer_pc.exe") -> list[int]:
    target = os.path.basename(exec_name or "summer_pc.exe").lower()
    pids: list[int] = []
    try:
        out = subprocess.check_output(
            ["/bin/ps", "-ax", "-o", "pid=,command="],
            stdin=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            timeout=5,
        ).decode("utf-8", errors="ignore")
        for line in out.splitlines():
            s = line.strip()
            if not s:
                continue
            parts = s.split(None, 1)
            if len(parts) < 2:
                continue
            pid_s, cmd = parts
            low = cmd.lower()
            if target in low and "xyy_launcher.py" not in low and "grep" not in low:
                try:
                    pids.append(int(pid_s))
                except ValueError:
                    pass
    except Exception:
        pass
    return pids


def find_latest_player_log(bottle_name: str, engine: str = "crossover") -> str:
    roots = (
        [os.path.join(WINE_PREFIXES_DIR, bottle_name), os.path.join(CROSSOVER_BOTTLES_DIR, bottle_name)]
        if engine == "wine"
        else [os.path.join(CROSSOVER_BOTTLES_DIR, bottle_name), os.path.join(WINE_PREFIXES_DIR, bottle_name)]
    )
    for bottle_dir in roots:
        if not os.path.isdir(bottle_dir):
            continue
        pattern = os.path.join(bottle_dir, "drive_c/users/*/AppData/LocalLow/*/*/Player.log")
        candidates = glob.glob(pattern)
        if not candidates:
            pattern2 = os.path.join(bottle_dir, "drive_c/users/*/AppData/LocalLow/**/Player.log")
            candidates = glob.glob(pattern2, recursive=True)
        if candidates:
            candidates.sort(key=lambda p: os.path.getmtime(p), reverse=True)
            return candidates[0]
    return ""


# ---------------------------------------------------------------------------
# Subcommand Implementations
# ---------------------------------------------------------------------------

def _fmt_iso_local(raw: str) -> str:
    s = (raw or "").strip()
    if not s:
        return ""
    try:
        dt = datetime.fromisoformat(s.replace("Z", "+00:00")).astimezone()
        return dt.strftime("%Y-%m-%d %H:%M")
    except Exception:
        return s[:16].replace("T", " ")


def op_status(
    workspace: str,
    storage_root_arg: str,
    branch_arg: str,
    bottle_arg: str,
    base_url_override: str = "",
    engine_arg: str = "crossover",
    crossover_path_arg: str = "",
    wine_path_arg: str = "",
) -> dict[str, Any]:
    cfg = load_dist_config(workspace, base_url_override=base_url_override)
    saved = load_saved_state()
    engine = (engine_arg or saved.get("engine") or "crossover").strip().lower()
    if engine not in ("crossover", "wine"):
        engine = "crossover"
    cx = inspect_crossover(crossover_path_arg or saved.get("crossover_path", ""))
    bottle_name = (bottle_arg or saved.get("bottle_name") or DEFAULT_BOTTLE_NAME).strip() or DEFAULT_BOTTLE_NAME
    wn = inspect_wine(wine_path_arg or saved.get("wine_path", ""), bottle_name=bottle_name)

    storage_root = (storage_root_arg or saved.get("storage_root") or default_storage_root(workspace)).strip()
    branch_path = normalize_branch_path(branch_arg or saved.get("last_branch") or cfg["default_branch"])
    repo_dir = os.path.join(storage_root, branch_dir_name(branch_path))
    local_info = inspect_local_repo(repo_dir, cfg["exec_path"])
    pids = list_running_game_pids(cfg["exec_path"])
    local_builds = scan_local_builds(
        storage_root, cfg["exec_path"], repo_dir, global_pids=pids, base_url=cfg["base_url"]
    )
    if local_info["exists"] and not local_info.get("cl"):
        for lb in local_builds:
            if lb.get("is_active"):
                local_info["cl"] = lb.get("cl", "")
                local_info["app_version"] = lb.get("app_version", "")
                local_info["note"] = lb.get("note", "")
                break
    player_log = find_latest_player_log(bottle_name, engine=engine)

    return {
        "success": True,
        "protocol": "http-dist",
        "engine": engine,
        "config_path": cfg["config_path"],
        "config_exists": bool(cfg["config_exists"] and cfg["base_url"]),
        "remote_url": cfg["base_url"],
        "default_branch": cfg["default_branch"],
        "exec_path": cfg["exec_path"],
        "concurrency": cfg["concurrency"],
        "svn_available": True,  # HTTP DistServer needs zero external CLI tools
        "svn_bin": "",
        "svn_version": "HTTP-Dist",
        "crossover_installed": cx["installed"],
        "crossover_path": cx["app_path"],
        "crossover_version": cx["version"],
        "wine_installed": wn["installed"],
        "wine_path": wn["wine_path"],
        "wine_bin": wn["wine_bin"],
        "wine_version": wn["version"],
        "d3dmetal_installed": wn["d3dmetal_installed"],
        "d3dmetal_path": wn["d3dmetal_ext_dir"],
        "bottles": cx["bottles"],
        "bottle_name": bottle_name,
        "bottle_exists": bottle_name in cx["bottles"],
        "storage_root": storage_root,
        "branch": branch_path,
        "local": local_info,
        "local_builds": local_builds,
        "running": len(pids) > 0,
        "running_pids": pids,
        "player_log_path": player_log,
    }


def op_branches(workspace: str, base_url_override: str = "") -> dict[str, Any]:
    cfg = load_dist_config(workspace, base_url_override=base_url_override)
    if not cfg["base_url"]:
        raise LauncherError("未找到 client/dev/tools/qagm/Build/launcher.conf 或 base_url 为空")

    data = http_get_json(branches_url(cfg["base_url"]), allow_404=True)
    items: list[dict[str, Any]] = []
    if isinstance(data, dict) and isinstance(data.get("branches"), list):
        for b in data["branches"]:
            if not isinstance(b, dict):
                continue
            path = normalize_branch_path(str(b.get("path") or ""))
            name = str(b.get("name") or path).strip() or path
            items.append({
                "name": name,
                "path": path,
                "remote_url": join_url(cfg["base_url"], path),
                "is_default": bool(b.get("default")),
            })
    if not items:
        b = cfg["default_branch"]
        items.append({"name": b, "path": b, "remote_url": join_url(cfg["base_url"], b), "is_default": True})
    return {"success": True, "items": items, "count": len(items)}


def op_revisions(workspace: str, branch: str, limit: int = 80, base_url_override: str = "") -> dict[str, Any]:
    cfg = load_dist_config(workspace, base_url_override=base_url_override)
    if not cfg["base_url"]:
        raise LauncherError("未找到 client/dev/tools/qagm/Build/launcher.conf 或 base_url 为空")
    bpath = normalize_branch_path(branch or cfg["default_branch"])

    latest_data = http_get_json(latest_url(cfg["base_url"], bpath), allow_404=True) or {}
    latest_rev = str(latest_data.get("revision") or "") if isinstance(latest_data, dict) else ""
    latest_by_type: dict[str, str] = {}
    if isinstance(latest_data, dict) and isinstance(latest_data.get("types"), dict):
        for k, v in latest_data["types"].items():
            iv = _parse_int(str(v))
            if iv > 0:
                latest_by_type[str(k).lower()] = str(iv)

    vers_data = http_get_json(versions_url(cfg["base_url"], bpath))
    raw_list = vers_data.get("versions", []) if isinstance(vers_data, dict) else []
    items: list[dict[str, Any]] = []
    for v in raw_list:
        if not isinstance(v, dict):
            continue
        rev = _parse_int(str(v.get("revision") or 0))
        if rev <= 0:
            continue
        bt = str(v.get("build_type") or "release").strip().lower()
        if bt not in ("release", "development"):
            bt = "release"
        items.append({
            "revision": str(rev),
            "build_type": bt,
            "changelist": str(v.get("changelist") or "").strip(),
            "changelist_time": str(v.get("changelist_time") or "").strip(),
            "tag": str(v.get("tag") or "").strip(),
            "author": str(v.get("author") or "").strip(),
            "date": _fmt_iso_local(str(v.get("published_at") or "")),
            "message": str(v.get("note") or "").strip(),
            "total_bytes": _parse_int(str(v.get("total_bytes") or 0)),
            "delta_bytes": _parse_int(str(v.get("delta_bytes") or 0)),
        })

    items.sort(key=lambda x: _parse_int(x["revision"]), reverse=True)
    _save_versions_meta_cache(bpath, items)
    if limit > 0:
        items = items[:limit]

    if not latest_rev and items:
        latest_rev = items[0]["revision"]

    return {
        "success": True,
        "branch": bpath,
        "latest_revision": latest_rev,
        "latest_by_type": latest_by_type,
        "items": items,
        "count": len(items),
    }


def _cleanup_other_builds(storage_root: str, keep_dir_name: str, emitter: EventEmitter) -> tuple[int, int]:
    """Delete sibling Game_* build directories under storage_root after a successful sync."""
    sroot_abs = os.path.abspath(os.path.expanduser(storage_root))
    if not os.path.isdir(sroot_abs) or not keep_dir_name.startswith("Game_"):
        return 0, 0
    removed_names: list[str] = []
    freed_bytes = 0
    try:
        entries = list(os.scandir(sroot_abs))
    except OSError:
        return 0, 0
    for ent in entries:
        if not ent.name.startswith("Game_") or ent.name == keep_dir_name:
            continue
        if ent.is_symlink() or not ent.is_dir(follow_symlinks=False):
            continue
        full = os.path.abspath(ent.path)
        if os.path.dirname(full) != sroot_abs:
            continue
        sz = dir_size_bytes(full)
        try:
            shutil.rmtree(full)
            removed_names.append(ent.name)
            freed_bytes += sz
        except OSError as exc:
            emitter.log("WARN", f"自动清理旧版本 {ent.name} 失败：{exc}")
    if removed_names:
        emitter.log(
            "OK",
            f"已自动清理 {len(removed_names)} 个其他旧版本目录（{', '.join(removed_names)}），释放 {format_size(freed_bytes)} 空间",
        )
    return len(removed_names), freed_bytes


def op_sync(
    workspace: str,
    storage_root: str,
    branch: str,
    revision: str,
    fix: bool,
    emitter: EventEmitter,
    cancel_evt: threading.Event,
    base_url_override: str = "",
    clean_others: bool = True,
) -> dict[str, Any]:
    cfg = load_dist_config(workspace, base_url_override=base_url_override)
    if not cfg["base_url"]:
        raise LauncherError("未找到 client/dev/tools/qagm/Build/launcher.conf 或 base_url 为空")

    pids = list_running_game_pids(cfg["exec_path"])
    if pids:
        raise LauncherError(f"检测到打包版客户端仍在运行（PID: {pids}），请先关闭或点击「强杀游戏」再拉取或修复。")

    sroot = (storage_root or default_storage_root(workspace)).strip()
    bpath = normalize_branch_path(branch or cfg["default_branch"])
    repo_dir = os.path.join(sroot, branch_dir_name(bpath))
    os.makedirs(repo_dir, exist_ok=True)
    save_state({"storage_root": sroot, "last_branch": bpath})

    state_dir = os.path.join(repo_dir, LOCAL_STATE_DIR)
    state_path = os.path.join(state_dir, LOCAL_STATE_NAME)
    local_manifest_path = os.path.join(state_dir, LOCAL_MANIFEST_NAME)
    temp_dir = os.path.join(state_dir, LOCAL_TEMP_DIR)

    downloader = DistDownloader(cfg["base_url"], cfg["concurrency"], cancel_evt, emitter)
    emitter.emit("state", phase="running")

    # ---- Mode A: Verify & Range Repair (--fix when local manifest exists) ----
    if fix:
        local_manifest = DistManifest.load_file(local_manifest_path)
        if local_manifest is not None:
            emitter.log("INFO", f"开始校验本地 r{local_manifest.revision} 共 {len(local_manifest.files):,} 个文件（SHA-256）…")
            broken: list[DistFileEntry] = []
            missing_cnt = 0
            corrupt_cnt = 0
            total_bytes = local_manifest.total_bytes
            done_bytes = 0
            start_ts = time.monotonic()
            last_report = 0.0

            for idx, entry in enumerate(local_manifest.files, 1):
                if cancel_evt.is_set():
                    raise CancelledError("已取消")
                lpath = safe_local_path(repo_dir, entry.path)
                if not os.path.isfile(lpath):
                    broken.append(entry)
                    missing_cnt += 1
                elif not _file_matches_hash(lpath, entry):
                    broken.append(entry)
                    corrupt_cnt += 1
                done_bytes += entry.size
                now = time.monotonic()
                if (now - last_report) >= 0.2 or idx == len(local_manifest.files):
                    last_report = now
                    elapsed = max(now - start_ts, 0.1)
                    speed_bps = done_bytes / elapsed
                    eta_sec = int((total_bytes - done_bytes) / speed_bps) if (speed_bps > 1024 and total_bytes > done_bytes) else 0
                    emitter.emit(
                        "progress",
                        stage="校验本地文件完整性",
                        done_files=idx,
                        total_files=len(local_manifest.files),
                        item_unit="文件",
                        done_bytes=done_bytes,
                        total_bytes=total_bytes,
                        fraction=round(min(1.0, done_bytes / float(max(1, total_bytes))), 4),
                        speed_mb_s=round(speed_bps / (1024.0 * 1024.0), 2),
                        eta_sec=eta_sec,
                        current_file=entry.path,
                    )

            if not broken:
                emitter.log("OK", f"校验完好：全部 {len(local_manifest.files):,} 个文件与清单一致，无需修复")
                local_info = inspect_local_repo(repo_dir, cfg["exec_path"])
                res = {"success": True, "branch": bpath, "local": local_info, "message": f"校验完好：r{local_manifest.revision} 全部文件完整"}
                emitter.emit("result", **res)
                return res

            broken_bytes = sum(e.size for e in broken)
            emitter.log("WARN", f"发现异常：缺失 {missing_cnt} 个，损坏 {corrupt_cnt} 个（共 {format_size(broken_bytes)}），开始 HTTP Range 精确补齐…")
            heal_done = 0
            heal_start = time.monotonic()
            for idx, entry in enumerate(broken, 1):
                if cancel_evt.is_set():
                    raise CancelledError("已取消")
                lpath = safe_local_path(repo_dir, entry.path)
                downloader.fetch_file_range(entry, lpath)
                heal_done += entry.size
                elapsed = max(time.monotonic() - heal_start, 0.1)
                speed_bps = heal_done / elapsed
                eta_sec = int((broken_bytes - heal_done) / speed_bps) if (speed_bps > 1024 and broken_bytes > heal_done) else 0
                emitter.emit(
                    "progress",
                    stage="按需 Range 修复文件",
                    done_files=idx,
                    total_files=len(broken),
                    item_unit="文件",
                    done_bytes=heal_done,
                    total_bytes=broken_bytes,
                    fraction=round(min(1.0, heal_done / float(max(1, broken_bytes))), 4),
                    speed_mb_s=round(speed_bps / (1024.0 * 1024.0), 2),
                    eta_sec=eta_sec,
                    current_file=entry.path,
                )
            emitter.log("OK", f"修复完成：已精准补回 {len(broken)} 个文件（{format_size(broken_bytes)}）")
            local_info = inspect_local_repo(repo_dir, cfg["exec_path"])
            res = {"success": True, "branch": bpath, "local": local_info, "message": f"修复完成：补回 {len(broken)} 个损坏/缺失文件"}
            emitter.emit("result", **res)
            return res
        else:
            emitter.log("INFO", "本地尚无清单记录，将转为全量校验复用拉取…")

    # ---- Mode B: Install / Incremental Diff Update ----
    target_rev = _parse_int(revision)
    if target_rev <= 0:
        emitter.log("INFO", f"正在查询 {bpath} 最新版本…")
        latest_data = http_get_json(latest_url(cfg["base_url"], bpath))
        target_rev = _parse_int(str((latest_data or {}).get("revision") or 0))
        if target_rev <= 0:
            raise LauncherError(f"无法获取分支 {bpath} 的最新版本号")

    local_manifest = DistManifest.load_file(local_manifest_path)
    local_state = DistLocalState.load(state_path)
    first_install = local_manifest is None
    if first_install:
        emitter.log("INFO", f"首次安装 {bpath} r{target_rev} → {repo_dir}")
    else:
        emitter.log("INFO", f"当前本地版本 r{local_state.revision or local_manifest.revision} → 目标版本 r{target_rev}")

    emitter.emit(
        "progress",
        stage=f"拉取 r{target_rev} 清单与计算差异",
        done_files=0,
        total_files=0,
        item_unit="文件",
        done_bytes=0,
        total_bytes=0,
        fraction=-1.0,
        speed_mb_s=0.0,
        eta_sec=-1,
        current_file="",
    )

    target_manifest = _resolve_target_manifest(
        cfg["base_url"], bpath, target_rev, local_manifest, cancel_evt, emitter
    )
    emitter.log(
        "INFO",
        f"目标清单 r{target_manifest.revision}：共 {len(target_manifest.files):,} 个文件 / {format_size(target_manifest.total_bytes)}",
    )

    has_existing_files = any(name != LOCAL_STATE_DIR for name in os.listdir(repo_dir))
    verify_existing = (first_install or local_state.pending_revision != 0) and has_existing_files
    if verify_existing:
        emitter.log("INFO", "检测到目录内已有文件，正在校验可复用文件以断点续传…")

    files_to_write, files_to_delete, _packs_to_fetch, reused = _plan_update(
        repo_dir, local_manifest, target_manifest, verify_existing, cancel_evt, emitter
    )

    if not files_to_write and not files_to_delete:
        target_manifest.save_file(local_manifest_path)
        rm_meta = _lookup_remote_version_meta(cfg["base_url"], bpath, str(target_manifest.revision))
        b_ver, b_cl = _extract_unity_bundle_version(repo_dir, os.path.join(repo_dir, cfg["exec_path"]))
        sync_note = (target_manifest.note or rm_meta.get("note", "")).strip()
        n_cl, n_bt = _extract_win_build_meta(sync_note, branch_dir_name(bpath))
        DistLocalState(
            revision=target_manifest.revision,
            branch=bpath,
            installed_at=datetime.now().astimezone().isoformat(timespec="seconds"),
            pending_revision=0,
            cl=(rm_meta.get("cl") or n_cl or b_cl).strip(),
            build_type=(rm_meta.get("build_type") or n_bt).strip(),
            note=sync_note,
            build_time=_extract_build_time(sync_note, target_manifest.created_at) or rm_meta.get("date", ""),
            app_version=b_ver,
        ).save(state_path)
        shutil.rmtree(temp_dir, ignore_errors=True)
        emitter.log("OK", f"本地已是 r{target_manifest.revision}，全部文件一致无需更新")
        if clean_others:
            _cleanup_other_builds(sroot, branch_dir_name(bpath), emitter)
        local_info = inspect_local_repo(repo_dir, cfg["exec_path"])
        res = {"success": True, "branch": bpath, "local": local_info, "message": f"已是最新：r{target_manifest.revision}"}
        emitter.emit("result", **res)
        return res

    # Clean any legacy full-pack temp cache before streaming directly to disk
    if os.path.isdir(temp_dir):
        shutil.rmtree(temp_dir, ignore_errors=True)

    empty_files, range_spans = build_range_spans(files_to_write, target_manifest.packs)
    dl_bytes = sum(sp.byte_len for sp in range_spans)
    raw_pack_bytes = sum(p.size for p in _packs_to_fetch)
    write_bytes = sum(e.size for e in files_to_write)
    summary_parts = [
        f"智能区间拉取 {format_size(dl_bytes)}（{len(range_spans):,} 个合并区间，{cfg['concurrency']} 路 Keep-Alive 并发，直写落盘）",
        f"写入 {len(files_to_write):,} 个文件（{format_size(write_bytes)}）",
    ]
    if raw_pack_bytes > dl_bytes + 512 * 1024 * 1024:
        summary_parts.append(f"已跳过 {format_size(raw_pack_bytes - dl_bytes)} 历史包冗余")
    if files_to_delete:
        summary_parts.append(f"删除 {len(files_to_delete):,} 个旧文件")
    if reused:
        summary_parts.append(f"本地复用 {reused:,} 个")
    emitter.log("INFO", "，".join(summary_parts))

    # Disk space check (no 111 GB pack cache; only actual files + 256 MB margin)
    need_free = write_bytes + 256 * 1024 * 1024
    try:
        free_bytes = shutil.disk_usage(sroot).free
        if free_bytes < need_free:
            raise LauncherError(
                f"磁盘可用空间不足：当前剩余 {format_size(free_bytes)}，本次拉取至少需要 {format_size(need_free)}"
            )
    except LauncherError:
        raise
    except OSError:
        pass

    # Record pending revision so cancel/resume automatically verifies & reuses written files
    DistLocalState(
        revision=local_state.revision,
        branch=local_state.branch or bpath,
        installed_at=local_state.installed_at,
        pending_revision=target_manifest.revision,
    ).save(state_path)

    # 1. Stream coalesced HTTP Range spans directly to target files with SHA-256 verification
    if files_to_write:
        downloader.stream_spans_to_disk(
            repo_dir, empty_files, range_spans, stage=f"下载并落盘 r{target_manifest.revision}"
        )

    # 2. Delete removed files
    if files_to_delete:
        emitter.log("INFO", f"正在清理 {len(files_to_delete):,} 个旧版本遗留文件…")
        _delete_obsolete_files(repo_dir, files_to_delete)

    # 3. Commit local manifest & state
    target_manifest.save_file(local_manifest_path)
    rm_meta = _lookup_remote_version_meta(cfg["base_url"], bpath, str(target_manifest.revision))
    b_ver, b_cl = _extract_unity_bundle_version(repo_dir, os.path.join(repo_dir, cfg["exec_path"]))
    sync_note = (target_manifest.note or rm_meta.get("note", "")).strip()
    n_cl, n_bt = _extract_win_build_meta(sync_note, branch_dir_name(bpath))
    DistLocalState(
        revision=target_manifest.revision,
        branch=bpath,
        installed_at=datetime.now().astimezone().isoformat(timespec="seconds"),
        pending_revision=0,
        cl=(rm_meta.get("cl") or n_cl or b_cl).strip(),
        build_type=(rm_meta.get("build_type") or n_bt).strip(),
        note=sync_note,
        build_time=_extract_build_time(sync_note, target_manifest.created_at) or rm_meta.get("date", ""),
        app_version=b_ver,
    ).save(state_path)

    emitter.log("OK", f"拉取完成：当前版本 r{target_manifest.revision}（零临时包冗余，实际占盘约 {format_size(target_manifest.total_bytes)}）")
    if clean_others:
        _cleanup_other_builds(sroot, branch_dir_name(bpath), emitter)
    local_info = inspect_local_repo(repo_dir, cfg["exec_path"])
    msg = f"已就绪：{bpath} r{target_manifest.revision}"
    res = {"success": True, "branch": bpath, "local": local_info, "message": msg}
    emitter.emit("result", **res)
    return res


def _fit_16_9(req_w: int, req_h: int, max_w: int, max_h: int) -> tuple[int, int]:
    """Keep exact 16:9 aspect ratio so macOS menu bar/dock/titlebar never squash only height."""
    w, h = req_w, req_h
    if max_w > 0 and max_h > 0 and (w > max_w or h > max_h):
        scale = min(max_w / float(req_w), max_h / float(req_h))
        # Snap to exact 16:9 multiples (16k x 9k)
        k = max(40, int((req_h * scale) // 9))
        w, h = 16 * k, 9 * k
    return w, h


def op_launch(
    workspace: str,
    storage_root: str,
    branch: str,
    bottle: str,
    backend: str,
    msync: bool,
    metalfx: bool,
    avx: bool,
    metal_hud: bool,
    high_res: bool,
    unity_gfx: str,
    window_mode: str,
    extra_args: str,
    emitter: EventEmitter,
    max_width: int = 0,
    max_height: int = 0,
    engine: str = "crossover",
    crossover_path: str = "",
    wine_path: str = "",
    repo_dir_override: str = "",
) -> dict[str, Any]:
    cfg = load_dist_config(workspace)
    saved = load_saved_state()
    sroot = (storage_root or saved.get("storage_root") or default_storage_root(workspace)).strip()
    bpath = normalize_branch_path(branch or saved.get("last_branch") or cfg["default_branch"])
    bottle_name = (bottle or saved.get("bottle_name") or DEFAULT_BOTTLE_NAME).strip() or DEFAULT_BOTTLE_NAME
    eng = (engine or saved.get("engine") or "crossover").strip().lower()
    if eng not in ("crossover", "wine"):
        eng = "crossover"
    if repo_dir_override and repo_dir_override.strip():
        repo_dir = os.path.abspath(os.path.expanduser(repo_dir_override.strip()))
        exec_abs, exec_exists = _find_game_exe_in_dir(repo_dir, cfg["exec_path"])
        if not exec_exists:
            raise LauncherError(f"未在目录 {repo_dir} 找到可执行文件（期望 {cfg['exec_path']}）。")
    else:
        repo_dir = os.path.join(sroot, branch_dir_name(bpath))
        exec_abs = os.path.join(repo_dir, cfg["exec_path"])
        if not os.path.isfile(exec_abs):
            raise LauncherError(f"未找到可执行文件：{exec_abs}，请先点击「拉取打包版」。")

    unity_args: list[str] = []
    window_presets = {
        "900p": (1600, 900),
        "720p": (1280, 720),
        "1080p": (1920, 1080),
    }
    if window_mode in window_presets:
        req_w, req_h = window_presets[window_mode]
        w, h = _fit_16_9(req_w, req_h, max_width, max_height)
        if (w, h) != (req_w, req_h):
            emitter.log(
                "INFO",
                f"当前屏幕窗口可用区约 {max_width}×{max_height}，已按标准 16:9 自动适配为 {w}×{h}（避免高度被裁变形）",
            )
        unity_args.extend(["-screen-fullscreen", "0", "-screen-width", str(w), "-screen-height", str(h)])
    elif window_mode == "fullscreen":
        unity_args.extend(["-screen-fullscreen", "1"])

    if unity_gfx == "d3d11":
        unity_args.append("-force-d3d11")
    elif unity_gfx == "d3d12":
        unity_args.append("-force-d3d12")

    if extra_args.strip():
        unity_args.extend(shlex.split(extra_args.strip()))

    emitter.emit("state", phase="running")
    launch_env = os.environ.copy()
    perf_env = build_perf_env_map(
        backend=backend, msync=msync, metalfx=metalfx, avx=avx, metal_hud=metal_hud
    )
    launch_env.update(perf_env)

    log_dir = os.path.join(LAUNCHER_STATE_DIR, "logs")
    os.makedirs(log_dir, exist_ok=True)

    if eng == "wine":
        wn = inspect_wine(wine_path, bottle_name=bottle_name)
        if not wn["installed"]:
            raise LauncherError(
                "未检测到开源 Wine 引擎。请点击界面中的「Agent 安装提示词」按指引安装 Wine Crossover + Apple D3DMetal (GPTK)，或手动选择 Wine 路径。"
            )
        prefix_dir = wn["prefix_dir"]
        launch_env["WINEPREFIX"] = prefix_dir
        launch_env["WINEARCH"] = "win64"
        if wn["d3dmetal_installed"]:
            ext_dir = wn["d3dmetal_ext_dir"]
            prev_dyld = launch_env.get("DYLD_FALLBACK_LIBRARY_PATH", "")
            launch_env["DYLD_FALLBACK_LIBRARY_PATH"] = f"{ext_dir}:{prev_dyld}" if prev_dyld else ext_dir
            if wn["d3dmetal_dll_dir"]:
                prev_dll = launch_env.get("WINEDLLPATH", "")
                launch_env["WINEDLLPATH"] = f"{wn['d3dmetal_dll_dir']}:{prev_dll}" if prev_dll else wn["d3dmetal_dll_dir"]
            emitter.log("INFO", f"已加载 Apple D3DMetal (GPTK)：{ext_dir}")
        else:
            emitter.log("WARN", "未检测到 D3DMetal.framework，将使用 Wine 默认图形后端（建议按 Agent 提示词补装免费 GPTK 以获得满血帧率）")

        ensure_wine_prefix(wn["wine_bin"], prefix_dir, high_res=high_res, base_env=launch_env, emitter=emitter)
        save_state({
            "storage_root": sroot,
            "last_branch": bpath,
            "bottle_name": bottle_name,
            "engine": "wine",
            "wine_path": wn["wine_path"],
        })
        cmd = [wn["wine_bin"], exec_abs] + unity_args
        wine_log = os.path.join(log_dir, "wine_launch.log")
        emitter.log(
            "INFO",
            f"开源 Wine 启动档位：Wine={wn['wine_path']} · D3DMetal={'已启用' if wn['d3dmetal_installed'] else '未安装'}"
            f" · MSync={'开' if msync else '关'} · MetalFX={'开' if metalfx else '关'}"
            f" · AVX2={'开' if avx else '关'} · Retina={'开' if high_res else '关(1x)'}",
        )
        summary_msg = f"已通过开源 Wine 启动 {os.path.basename(exec_abs)}（{'D3DMetal' if wn['d3dmetal_installed'] else 'Default'} + {'MSync' if msync else 'Default'}）"
    else:
        cx = ensure_crossover_bottle(
            bottle_name=bottle_name,
            backend=backend,
            msync=msync,
            metalfx=metalfx,
            avx=avx,
            metal_hud=metal_hud,
            high_res=high_res,
            crossover_path=crossover_path,
            emitter=emitter,
        )
        save_state({
            "storage_root": sroot,
            "last_branch": bpath,
            "bottle_name": bottle_name,
            "engine": "crossover",
            "crossover_path": cx["app_path"],
        })
        cmd = [cx["wine_bin"], "--bottle", bottle_name, "--workdir", repo_dir, "--", exec_abs] + unity_args
        wine_log = os.path.join(log_dir, "crossover_launch.log")
        emitter.log(
            "INFO",
            f"CrossOver 启动档位：容器={bottle_name} · 后端={perf_env['CX_GRAPHICS_BACKEND'].upper()}"
            f" · MSync={'开' if msync else '关'} · MetalFX={'开' if (backend == 'd3dmetal' and metalfx) else '关'}"
            f" · AVX2={'开' if avx else '关'} · Retina={'开' if high_res else '关(1x极速)'}",
        )
        summary_msg = f"已启动 {os.path.basename(exec_abs)}（{perf_env['CX_GRAPHICS_BACKEND'].upper()} + {'MSync' if msync else 'Default'}）"

    if unity_args:
        emitter.log("INFO", f"Unity 启动参数：{' '.join(unity_args)}")

    log_fp = open(wine_log, "wb")
    try:
        proc = subprocess.Popen(
            cmd,
            cwd=repo_dir,
            env=launch_env,
            stdin=subprocess.DEVNULL,
            stdout=log_fp,
            stderr=subprocess.STDOUT,
            start_new_session=True,
        )
    finally:
        log_fp.close()

    # Wait briefly to catch immediate wine/bottle startup errors instead of reporting false success
    for _ in range(6):
        time.sleep(0.25)
        rc = proc.poll()
        if rc is not None:
            if rc != 0:
                tail = ""
                try:
                    with open(wine_log, "r", encoding="utf-8", errors="replace") as lf:
                        tail = lf.read().strip()[-400:]
                except OSError:
                    pass
                raise LauncherError(f"{'Wine' if eng == 'wine' else 'CrossOver'} 启动失败（exit={rc}）：{tail or '详见 ' + wine_log}")
            break

    emitter.log("OK", f"已拉起 {os.path.basename(exec_abs)}（PID={proc.pid}，日志：{wine_log}）")
    res = {
        "success": True,
        "pid": proc.pid,
        "engine": eng,
        "bottle": bottle_name,
        "exec_path": exec_abs,
        "wine_log": wine_log,
        "message": summary_msg,
    }
    emitter.emit("result", **res)
    return res


def op_purge(workspace: str, storage_root: str, branch: str, repo_dir_override: str = "") -> dict[str, Any]:
    cfg = load_dist_config(workspace)
    pids = list_running_game_pids(cfg["exec_path"])
    if pids:
        raise LauncherError(f"检测到打包版客户端仍在运行（PID: {pids}），请先关闭或点击「强杀游戏」后再清空。")

    saved = load_saved_state()
    sroot = os.path.abspath(os.path.expanduser((storage_root or saved.get("storage_root") or default_storage_root(workspace)).strip()))
    home_abs = os.path.abspath(os.path.expanduser("~"))

    if repo_dir_override and repo_dir_override.strip():
        repo_dir = os.path.abspath(os.path.expanduser(repo_dir_override.strip()))
        dir_name = os.path.basename(repo_dir)
        # Safety boundary: only allow deleting a direct child directory under storage_root
        if (
            not repo_dir.startswith(sroot + os.sep)
            or os.path.dirname(repo_dir) != sroot
            or repo_dir in ("/", home_abs, sroot)
            or dir_name.startswith(".")
        ):
            raise LauncherError(f"路径安全校验失败，仅允许删除存放根目录下的子包目录：{repo_dir}")
    else:
        bpath = normalize_branch_path(branch or saved.get("last_branch") or cfg["default_branch"])
        dir_name = branch_dir_name(bpath)
        repo_dir = os.path.abspath(os.path.join(sroot, dir_name))
        # Safety boundary: only ever delete the dedicated Game_<branch> subdirectory under storage_root
        if (
            not dir_name.startswith("Game_")
            or not repo_dir.startswith(sroot + os.sep)
            or repo_dir in ("/", home_abs, sroot)
        ):
            raise LauncherError(f"路径安全校验失败，拒绝删除：{repo_dir}")

    if not os.path.isdir(repo_dir):
        return {
            "success": True,
            "freed_bytes": 0,
            "deleted_files": 0,
            "message": f"本地目录 {dir_name} 本就为空，无需清理",
        }

    freed_bytes = 0
    deleted_files = 0
    failed: list[str] = []
    for root, dirs, files in os.walk(repo_dir, topdown=False):
        for fn in files:
            full = os.path.join(root, fn)
            try:
                if not os.path.islink(full):
                    freed_bytes += os.path.getsize(full)
                os.unlink(full)
                deleted_files += 1
            except OSError as exc:
                if len(failed) < 5:
                    failed.append(f"{os.path.relpath(full, repo_dir)}: {exc.strerror or exc}")
        for dn in dirs:
            full = os.path.join(root, dn)
            try:
                if os.path.islink(full):
                    os.unlink(full)
                else:
                    os.rmdir(full)
            except OSError:
                pass

    try:
        os.rmdir(repo_dir)
    except OSError:
        pass

    if failed:
        raise LauncherError(
            f"部分文件被占用无法删除（已释放 {format_size(freed_bytes)}）：" + "；".join(failed)
        )

    freed_text = format_size(freed_bytes)
    return {
        "success": True,
        "repo_dir": repo_dir,
        "freed_bytes": freed_bytes,
        "deleted_files": deleted_files,
        "message": f"已清空 {dir_name}（删除 {deleted_files:,} 个文件，释放 {freed_text} 硬盘空间）",
    }


def op_kill(workspace: str) -> dict[str, Any]:
    cfg = load_dist_config(workspace)
    pids = list_running_game_pids(cfg["exec_path"])
    if not pids:
        return {"success": True, "killed": 0, "message": "当前未检测到运行中的打包版进程"}
    for pid in pids:
        try:
            os.kill(pid, 15)
        except Exception:
            pass
    time.sleep(0.6)
    remain = list_running_game_pids(cfg["exec_path"])
    for pid in remain:
        try:
            os.kill(pid, 9)
        except Exception:
            pass
    return {"success": True, "killed": len(pids), "message": f"已终止 {len(pids)} 个打包版游戏进程"}


def op_player_log(bottle: str, engine: str = "crossover", tail_lines: int = 120) -> dict[str, Any]:
    path = find_latest_player_log(bottle or DEFAULT_BOTTLE_NAME, engine=engine)
    if not path or not os.path.isfile(path):
        return {"success": True, "path": "", "content": "（容器内暂无 Unity Player.log，请先启动一次游戏）"}
    with open(path, "r", encoding="utf-8", errors="replace") as f:
        lines = f.readlines()
    content = "".join(lines[-tail_lines:])
    return {"success": True, "path": path, "content": content}


# ---------------------------------------------------------------------------
# CLI Entrypoint
# ---------------------------------------------------------------------------

def main(argv: Optional[list[str]] = None) -> int:
    parser = argparse.ArgumentParser(
        prog="xyy_launcher.py",
        description="Mac-native packaged client QAGM HTTP DistServer + CrossOver runner",
    )
    parser.add_argument("--workspace", default="")
    parser.add_argument("--base-url", default="")
    sub = parser.add_subparsers(dest="cmd", required=True)

    p_st = sub.add_parser("status")
    p_st.add_argument("--storage-root", default="")
    p_st.add_argument("--branch", default="")
    p_st.add_argument("--bottle", default="")
    p_st.add_argument("--engine", choices=["crossover", "wine"], default="crossover")
    p_st.add_argument("--crossover-path", default="")
    p_st.add_argument("--wine-path", default="")
    p_st.add_argument("--json", action="store_true")

    p_br = sub.add_parser("branches")
    p_br.add_argument("--json", action="store_true")

    p_rv = sub.add_parser("revisions")
    p_rv.add_argument("--branch", default="trunk")
    p_rv.add_argument("--limit", type=int, default=80)
    p_rv.add_argument("--json", action="store_true")

    p_sy = sub.add_parser("sync")
    p_sy.add_argument("--storage-root", default="")
    p_sy.add_argument("--branch", default="trunk")
    p_sy.add_argument("--revision", default="")
    p_sy.add_argument("--fix", action="store_true")
    p_sy.add_argument("--clean-others", action="store_true", default=True)
    p_sy.add_argument("--no-clean-others", dest="clean_others", action="store_false")
    p_sy.add_argument("--stream", action="store_true")
    p_sy.add_argument("--json", action="store_true")

    p_ln = sub.add_parser("launch")
    p_ln.add_argument("--storage-root", default="")
    p_ln.add_argument("--branch", default="trunk")
    p_ln.add_argument("--repo-dir", default="")
    p_ln.add_argument("--engine", choices=["crossover", "wine"], default="crossover")
    p_ln.add_argument("--crossover-path", default="")
    p_ln.add_argument("--wine-path", default="")
    p_ln.add_argument("--bottle", default=DEFAULT_BOTTLE_NAME)
    p_ln.add_argument("--backend", default="d3dmetal")
    p_ln.add_argument("--msync", action="store_true", default=True)
    p_ln.add_argument("--no-msync", dest="msync", action="store_false")
    p_ln.add_argument("--metalfx", action="store_true", default=True)
    p_ln.add_argument("--no-metalfx", dest="metalfx", action="store_false")
    p_ln.add_argument("--avx", action="store_true", default=True)
    p_ln.add_argument("--no-avx", dest="avx", action="store_false")
    p_ln.add_argument("--metal-hud", action="store_true", default=False)
    p_ln.add_argument("--high-res", action="store_true", default=False)
    p_ln.add_argument("--unity-gfx", choices=["auto", "d3d11", "d3d12"], default="auto")
    p_ln.add_argument("--window-mode", choices=["900p", "720p", "1080p", "fullscreen", "native"], default="900p")
    p_ln.add_argument("--max-width", type=int, default=0)
    p_ln.add_argument("--max-height", type=int, default=0)
    p_ln.add_argument("--extra-args", default="")
    p_ln.add_argument("--stream", action="store_true")
    p_ln.add_argument("--json", action="store_true")

    p_kl = sub.add_parser("kill")
    p_kl.add_argument("--json", action="store_true")

    p_pg = sub.add_parser("purge")
    p_pg.add_argument("--storage-root", default="")
    p_pg.add_argument("--branch", default="trunk")
    p_pg.add_argument("--repo-dir", default="")
    p_pg.add_argument("--json", action="store_true")

    p_pl = sub.add_parser("player-log")
    p_pl.add_argument("--bottle", default=DEFAULT_BOTTLE_NAME)
    p_pl.add_argument("--engine", choices=["crossover", "wine"], default="crossover")
    p_pl.add_argument("--tail", type=int, default=120)
    p_pl.add_argument("--json", action="store_true")

    # Mac-native .app LAN distribution subcommands (work with --workspace "")
    p_mst = sub.add_parser("mac-status")
    p_mst.add_argument("--install-dir", default="")
    p_mst.add_argument("--app-name", default="")
    p_mst.add_argument("--json", action="store_true")

    p_min = sub.add_parser("mac-inspect")
    p_min.add_argument("--url", required=True)
    p_min.add_argument("--json", action="store_true")

    p_mpl = sub.add_parser("mac-pull")
    p_mpl.add_argument("--url", required=True)
    p_mpl.add_argument("--install-dir", default="")
    p_mpl.add_argument("--force", action="store_true")
    p_mpl.add_argument("--stream", action="store_true")
    p_mpl.add_argument("--json", action="store_true")

    p_mil = sub.add_parser("mac-install-local")
    p_mil.add_argument("--source-app", required=True)
    p_mil.add_argument("--install-dir", default="")
    p_mil.add_argument("--cl", default="")
    p_mil.add_argument("--build-timestamp", default="")
    p_mil.add_argument("--package-name", default="")
    p_mil.add_argument("--stream", action="store_true")
    p_mil.add_argument("--json", action="store_true")

    p_mln = sub.add_parser("mac-launch")
    p_mln.add_argument("--app-path", default="")
    p_mln.add_argument("--install-dir", default="")
    p_mln.add_argument("--extra-args", default="")
    p_mln.add_argument("--stream", action="store_true")
    p_mln.add_argument("--json", action="store_true")

    p_mkl = sub.add_parser("mac-kill")
    p_mkl.add_argument("--app-path", default="")
    p_mkl.add_argument("--install-dir", default="")
    p_mkl.add_argument("--json", action="store_true")

    p_mpg = sub.add_parser("mac-purge")
    p_mpg.add_argument("--app-path", default="")
    p_mpg.add_argument("--install-dir", default="")
    p_mpg.add_argument("--json", action="store_true")

    p_mplog = sub.add_parser("mac-player-log")
    p_mplog.add_argument("--app-path", default="")
    p_mplog.add_argument("--install-dir", default="")
    p_mplog.add_argument("--tail", type=int, default=150)
    p_mplog.add_argument("--json", action="store_true")

    p_mips = sub.add_parser("mac-lan-ips")
    p_mips.add_argument("--json", action="store_true")

    p_msrv = sub.add_parser("mac-serve")
    p_msrv.add_argument("--app-path", required=True)
    p_msrv.add_argument("--port", type=int, default=mac_lan_dist.DEFAULT_PORT)
    p_msrv.add_argument("--host", default="0.0.0.0")
    p_msrv.add_argument("--share-dir", default="")
    p_msrv.add_argument("--force-repack", action="store_true")
    p_msrv.add_argument("--cl", default="")
    p_msrv.add_argument("--build-timestamp", default="")
    p_msrv.add_argument("--package-name", default="")
    p_msrv.add_argument("--stream", action="store_true")
    p_msrv.add_argument("--json", action="store_true")

    # Mac-local Unity build & cache subcommands (work with --workspace "")
    p_mbst = sub.add_parser("mac-build-status")
    p_mbst.add_argument("--build-workspace", required=True)
    p_mbst.add_argument("--source-workspace", default="")
    p_mbst.add_argument("--script-path", default="")
    p_mbst.add_argument("--share-app-path", default="")
    p_mbst.add_argument("--tail", type=int, default=60)
    p_mbst.add_argument("--json", action="store_true")

    p_mbcl = sub.add_parser("mac-build-clean")
    p_mbcl.add_argument("--build-workspace", required=True)
    p_mbcl.add_argument("--category", required=True)
    p_mbcl.add_argument("--keep-latest", type=int, default=None)
    p_mbcl.add_argument("--targets", default="")
    p_mbcl.add_argument("--share-app-path", default="")
    p_mbcl.add_argument("--confirm-library", action="store_true")
    p_mbcl.add_argument("--json", action="store_true")

    p_mbrn = sub.add_parser("mac-build-run")
    p_mbrn.add_argument("--build-workspace", required=True)
    p_mbrn.add_argument("--source-workspace", default="")
    p_mbrn.add_argument("--script-path", default="")
    p_mbrn.add_argument("--mode", choices=["incremental", "full"], default="incremental")
    p_mbrn.add_argument("--thermal", default="silent")
    p_mbrn.add_argument("--cl", default="")
    p_mbrn.add_argument("--build-timestamp", default="")
    p_mbrn.add_argument("--tag", default="")
    p_mbrn.add_argument("--extra-args", default="")
    p_mbrn.add_argument("--stream", action="store_true")
    p_mbrn.add_argument("--json", action="store_true")

    p_mbth = sub.add_parser("mac-build-thermal")
    p_mbth.add_argument("--build-workspace", required=True)
    p_mbth.add_argument("--pid", type=int, default=0)
    p_mbth.add_argument("--thermal", required=True)
    p_mbth.add_argument("--json", action="store_true")

    p_mbsp = sub.add_parser("mac-build-stop")
    p_mbsp.add_argument("--build-workspace", required=True)
    p_mbsp.add_argument("--pid", type=int, default=0)
    p_mbsp.add_argument("--force", action="store_true")
    p_mbsp.add_argument("--json", action="store_true")

    args = parser.parse_args(argv)
    emitter = EventEmitter(stream=getattr(args, "stream", False))
    cancel_evt = threading.Event()

    def _handle_sig(_signum: int, _frame: Any) -> None:
        cancel_evt.set()

    signal.signal(signal.SIGTERM, _handle_sig)
    signal.signal(signal.SIGINT, _handle_sig)

    try:
        if args.cmd == "status":
            res = op_status(
                args.workspace, args.storage_root, args.branch, args.bottle,
                base_url_override=args.base_url,
                engine_arg=args.engine,
                crossover_path_arg=args.crossover_path,
                wine_path_arg=args.wine_path,
            )
        elif args.cmd == "branches":
            res = op_branches(args.workspace, base_url_override=args.base_url)
        elif args.cmd == "revisions":
            res = op_revisions(args.workspace, args.branch, limit=args.limit, base_url_override=args.base_url)
        elif args.cmd == "sync":
            res = op_sync(
                args.workspace, args.storage_root, args.branch, args.revision, args.fix,
                emitter, cancel_evt, base_url_override=args.base_url,
                clean_others=args.clean_others,
            )
        elif args.cmd == "launch":
            res = op_launch(
                args.workspace, args.storage_root, args.branch, args.bottle,
                args.backend, args.msync, args.metalfx, args.avx, args.metal_hud,
                args.high_res, args.unity_gfx, args.window_mode, args.extra_args, emitter,
                max_width=args.max_width, max_height=args.max_height,
                engine=args.engine, crossover_path=args.crossover_path, wine_path=args.wine_path,
                repo_dir_override=args.repo_dir,
            )
        elif args.cmd == "kill":
            res = op_kill(args.workspace)
        elif args.cmd == "purge":
            res = op_purge(args.workspace, args.storage_root, args.branch, repo_dir_override=args.repo_dir)
        elif args.cmd == "player-log":
            res = op_player_log(args.bottle, engine=args.engine, tail_lines=args.tail)
        elif args.cmd == "mac-status":
            res = mac_lan_dist.op_mac_status(install_dir=args.install_dir, app_name=args.app_name)
        elif args.cmd == "mac-inspect":
            res = mac_lan_dist.op_mac_inspect(url=args.url, cancel_evt=cancel_evt)
        elif args.cmd == "mac-pull":
            res = mac_lan_dist.op_mac_pull(
                url=args.url,
                install_dir=args.install_dir,
                force=args.force,
                emitter=emitter,
                cancel_evt=cancel_evt,
            )
        elif args.cmd == "mac-install-local":
            res = mac_lan_dist.op_mac_install_local(
                source_app=args.source_app,
                install_dir=args.install_dir,
                cl=args.cl,
                build_timestamp=args.build_timestamp,
                package_name=args.package_name,
                emitter=emitter,
                cancel_evt=cancel_evt,
            )
        elif args.cmd == "mac-launch":
            res = mac_lan_dist.op_mac_launch(
                app_path=args.app_path,
                install_dir=args.install_dir,
                extra_args=args.extra_args,
                emitter=emitter,
            )
        elif args.cmd == "mac-kill":
            res = mac_lan_dist.op_mac_kill(app_path=args.app_path, install_dir=args.install_dir)
        elif args.cmd == "mac-purge":
            res = mac_lan_dist.op_mac_purge(app_path=args.app_path, install_dir=args.install_dir)
        elif args.cmd == "mac-player-log":
            res = mac_lan_dist.op_mac_player_log(
                install_dir=args.install_dir,
                app_path=args.app_path,
                tail_lines=args.tail,
            )
        elif args.cmd == "mac-lan-ips":
            res = mac_lan_dist.detect_lan_ips()
        elif args.cmd == "mac-serve":
            res = mac_lan_dist.op_mac_serve(
                app_path=args.app_path,
                port=args.port,
                host=args.host,
                share_dir=args.share_dir,
                force_repack=args.force_repack,
                cl=args.cl,
                build_timestamp=args.build_timestamp,
                package_name=args.package_name,
                emitter=emitter,
                cancel_evt=cancel_evt,
            )
        elif args.cmd == "mac-build-status":
            res = mac_local_build.op_mac_build_status(
                build_workspace=args.build_workspace,
                source_workspace=args.source_workspace,
                script_path=args.script_path,
                share_app_path=args.share_app_path,
                tail_lines=args.tail,
            )
        elif args.cmd == "mac-build-clean":
            targets_list = None
            if args.targets.strip():
                parsed_t = json.loads(args.targets)
                if not isinstance(parsed_t, list):
                    raise LauncherError("--targets 必须为 JSON 字符串数组")
                targets_list = [str(x) for x in parsed_t]
            res = mac_local_build.op_mac_build_clean(
                build_workspace=args.build_workspace,
                category=args.category,
                keep_latest=args.keep_latest,
                targets=targets_list,
                share_app_path=args.share_app_path,
                confirm_library=args.confirm_library,
            )
        elif args.cmd == "mac-build-run":
            res = mac_local_build.op_mac_build_run(
                build_workspace=args.build_workspace,
                source_workspace=args.source_workspace,
                script_path=args.script_path,
                mode=args.mode,
                thermal=args.thermal,
                cl=args.cl,
                build_timestamp=args.build_timestamp,
                tag=args.tag,
                extra_args=args.extra_args,
                emitter=emitter,
                cancel_evt=cancel_evt,
            )
        elif args.cmd == "mac-build-thermal":
            res = mac_local_build.op_mac_build_thermal(
                build_workspace=args.build_workspace,
                thermal=args.thermal,
                pid=args.pid,
            )
        elif args.cmd == "mac-build-stop":
            res = mac_local_build.op_mac_build_stop(
                build_workspace=args.build_workspace,
                pid=args.pid,
                force=args.force,
            )
        else:
            raise LauncherError(f"Unknown subcommand: {args.cmd}")

        if getattr(args, "stream", False):
            return 0 if res.get("success", True) else 1
        sys.stdout.write(json.dumps(res, ensure_ascii=False, indent=None if getattr(args, "json", False) else 2) + "\n")
        return 0 if res.get("success", True) else 1
    except (CancelledError, mac_lan_dist.MacLanCancelledError):
        err_obj = {"success": False, "error": "已中止（已落盘的文件保留，下次拉取将自动校验复用续传）", "message": "已中止"}
        if getattr(args, "stream", False):
            emitter.log("WARN", err_obj["error"])
            emitter.emit("result", **err_obj)
        else:
            sys.stdout.write(json.dumps(err_obj, ensure_ascii=False) + "\n")
        return 130
    except Exception as exc:
        err_obj = {"success": False, "error": str(exc), "message": str(exc)}
        if getattr(args, "stream", False):
            emitter.log("FAIL", str(exc))
            emitter.emit("result", **err_obj)
        else:
            sys.stdout.write(json.dumps(err_obj, ensure_ascii=False) + "\n")
            sys.stdout.flush()
        return 1


if __name__ == "__main__":
    sys.exit(main())
