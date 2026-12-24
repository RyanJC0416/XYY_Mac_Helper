#!/usr/bin/env python3
"""
Mac-native `.app` LAN distribution backend for XYY_Mac_Helper.

Pure Python 3.9+ stdlib:
- Runtime-only configuration & state (zero hardcoded internal LAN IPs, paths, or secrets).
- Built-in LAN Host (`mac-serve`): packages a `.app` bundle preserving symlinks & POSIX
  permissions into a fast `.tar.gz` archive, generates `manifest.json`, and serves it via
  `ThreadingHTTPServer` HTTP/1.1 with `Accept-Ranges: bytes` (`200`, `206`, `416`).
- LAN Pull Client (`mac-inspect`, `mac-pull`): fetches manifest or direct archive URLs,
  supports HTTP Range resume via `.part` + `download.meta.json`, verifies SHA-256, runs
  Python 3.9-compatible TarSlip/ZipSlip/symlink-escape pre-extraction validation,
  preserves `.framework` symlinks & executable bits (`chmod +x`), clears
  `com.apple.quarantine`, and performs atomic `.app` swap with backup/restore.
- Native lifecycle (`mac-status`, `mac-launch`, `mac-kill`, `mac-purge`, `mac-lan-ips`).
"""
from __future__ import annotations

from datetime import datetime
import glob
import gzip
import hashlib
import html
import http.client
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
import plistlib
import posixpath
import re
import shlex
import shutil
import socket
import stat
import subprocess
import sys
import tarfile
import threading
import time
from typing import Any, Optional
from urllib.error import HTTPError, URLError
from urllib.parse import unquote, urljoin, urlsplit
from urllib.request import ProxyHandler, Request, build_opener
import zipfile


APP_SUPPORT_DIR = os.path.expanduser("~/Library/Application Support/XYY_Mac_Helper")
LAUNCHER_STATE_DIR = os.path.join(APP_SUPPORT_DIR, "launcher")
MAC_GLOBAL_STATE_PATH = os.path.join(LAUNCHER_STATE_DIR, "mac_state.json")
LAN_HOST_CACHE_ROOT = os.path.join(LAUNCHER_STATE_DIR, "lan_host")
DEFAULT_MAC_INSTALL_DIR = os.path.expanduser("~/Games/XYY_Mac_Builds")
LOCAL_APP_STATE_NAME = ".xyy_mac_app_state.json"
STAGING_DIR_NAME = ".xyy_mac_staging"

CONNECT_TIMEOUT_SEC = 15
READ_TIMEOUT_SEC = 180
CHUNK_SIZE = 1024 * 1024  # 1 MB
MAX_RETRY = 3
DEFAULT_PORT = 18080


class MacLanError(RuntimeError):
    pass


class MacLanCancelledError(MacLanError):
    pass


# ---------------------------------------------------------------------------
# Helpers & Networking
# ---------------------------------------------------------------------------

def _fmt_iso_local() -> str:
    return datetime.now().astimezone().isoformat(timespec="seconds")


_XYY_PKG_RE = re.compile(r"XYY_Mac_CL([A-Za-z0-9_-]+)_(\d{8}_\d{4})")


def format_xyy_package_name(cl: str, build_ts: str = "") -> str:
    raw_cl = str(cl or "").strip()
    if raw_cl.upper().startswith("CL"):
        raw_cl = raw_cl[2:].strip()
    clean_cl = re.sub(r"[^A-Za-z0-9_-]+", "", raw_cl) or "0"
    raw_ts = re.sub(r"[^0-9_]", "", str(build_ts or "").strip())
    if not re.fullmatch(r"\d{8}_\d{4}", raw_ts):
        raw_ts = datetime.now().strftime("%Y%m%d_%H%M")
    return f"XYY_Mac_CL{clean_cl}_{raw_ts}"


def parse_xyy_package_name(name: str) -> tuple[str, str]:
    m = _XYY_PKG_RE.search(str(name or ""))
    if not m:
        return ("", "")
    return (m.group(1), m.group(2))


def read_build_meta_sidecar(path: str) -> dict[str, str]:
    if not path:
        return {"package_name": "", "cl": "", "build_timestamp": ""}
    abs_p = os.path.abspath(os.path.expanduser(path))
    stem = abs_p
    for ext in (".tar.gz", ".tgz", ".zip"):
        if stem.lower().endswith(ext):
            stem = stem[: -len(ext)]
            break
    parent = os.path.dirname(abs_p)
    base = os.path.basename(abs_p)
    base_stem = os.path.splitext(base)[0]
    candidates = [
        abs_p + ".build_meta.json",
        stem + ".build_meta.json",
        stem + ".manifest.json",
        os.path.join(parent, f"{base_stem}.build_meta.json"),
        os.path.join(parent, "build_metadata.json"),
        os.path.join(abs_p, "Contents", "Resources", "xyy_build_meta.json"),
        os.path.join(parent, "xyy_build_meta.json"),
        os.path.join(parent, ".build_meta.json"),
    ]
    for cand in candidates:
        if os.path.isfile(cand):
            try:
                with open(cand, "r", encoding="utf-8") as f:
                    data = json.load(f)
                if isinstance(data, dict):
                    pkg = str(data.get("package_name") or "").strip()
                    cl_val = str(data.get("cl") or "").strip()
                    bts = str(data.get("build_timestamp") or "").strip()
                    btag = str(data.get("build_tag") or "").strip()
                    bprof = str(data.get("profile") or "").strip()
                    if pkg and (not cl_val or not bts):
                        p_cl, p_ts = parse_xyy_package_name(pkg)
                        cl_val = cl_val or p_cl
                        bts = bts or p_ts
                    if cl_val and bts and not pkg:
                        pkg = format_xyy_package_name(cl_val, bts)
                    if pkg or cl_val or bts or btag:
                        return {
                            "package_name": pkg,
                            "cl": cl_val,
                            "build_timestamp": bts,
                            "build_tag": btag,
                            "build_profile": bprof,
                        }
            except Exception:
                continue
    return {"package_name": "", "cl": "", "build_timestamp": "", "build_tag": "", "build_profile": ""}


def _format_size(num_bytes: int) -> str:
    val = float(max(0, num_bytes))
    for unit in ("B", "KB", "MB", "GB", "TB"):
        if val < 1024.0 or unit == "TB":
            if unit == "B":
                return f"{int(val)} B"
            return f"{val:.2f} {unit}"
        val /= 1024.0
    return f"{num_bytes} B"


def _make_opener():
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
            f"无法直连局域网地址（{url}）：{msg}。"
            "请确认与分享方处于同一局域网，并在「系统设置 → 隐私与安全性 → 本地网络」中允许 XYY_Mac_Helper 访问本地网络。"
        )
    if "Connection refused" in msg or "Errno 61" in msg:
        return f"目标服务拒绝连接（{url}）：请确认对方已启动内网分享服务且端口未被防火墙拦截。"
    if isinstance(reason, socket.timeout) or "timed out" in msg.lower():
        return f"连接超时（{url}）：请检查网络连通性及目标主机防火墙。"
    return f"网络请求失败（{url}）：{msg}"


def _http_get_text(
    url: str,
    cancel_evt: Optional[threading.Event] = None,
    timeout: int = CONNECT_TIMEOUT_SEC,
    allow_404: bool = False,
) -> Optional[str]:
    opener = _make_opener()
    last_err = ""
    for attempt in range(1, MAX_RETRY + 1):
        if cancel_evt and cancel_evt.is_set():
            raise MacLanCancelledError("已取消")
        req = Request(
            url,
            headers={
                "Accept-Encoding": "gzip",
                "Cache-Control": "no-cache",
                "User-Agent": "XYY_Mac_Helper/MacLanClient",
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
            if exc.code in (400, 401, 403, 404):
                raise MacLanError(last_err)
        except (URLError, OSError, http.client.HTTPException) as exc:
            last_err = _describe_net_error(exc, url)
        if attempt < MAX_RETRY:
            time.sleep(0.35 * attempt)
    raise MacLanError(last_err or f"请求失败：{url}")


def _http_get_json(
    url: str,
    cancel_evt: Optional[threading.Event] = None,
    allow_404: bool = False,
) -> Any:
    text = _http_get_text(url, cancel_evt=cancel_evt, allow_404=allow_404)
    if text is None:
        return None
    try:
        return json.loads(text)
    except Exception as exc:
        raise MacLanError(f"解析远端 JSON 失败（{url}）：{exc}")


def _http_head_meta(url: str, cancel_evt: Optional[threading.Event] = None) -> dict[str, Any]:
    opener = _make_opener()
    if cancel_evt and cancel_evt.is_set():
        raise MacLanCancelledError("已取消")
    req = Request(
        url,
        method="HEAD",
        headers={"User-Agent": "XYY_Mac_Helper/MacLanClient"},
    )
    try:
        with opener.open(req, timeout=CONNECT_TIMEOUT_SEC) as resp:
            cl = resp.headers.get("Content-Length")
            size = int(cl) if cl and cl.isdigit() else 0
            etag = (resp.headers.get("ETag") or "").strip()
            accept_ranges = (resp.headers.get("Accept-Ranges") or "").lower() == "bytes"
            return {"size": size, "etag": etag, "accept_ranges": accept_ranges}
    except HTTPError as exc:
        if exc.code not in (405, 501):
            raise MacLanError(_describe_net_error(exc, url))
    except (URLError, OSError, http.client.HTTPException) as exc:
        raise MacLanError(_describe_net_error(exc, url))

    # Fallback: GET first byte for servers that reject HEAD
    req2 = Request(
        url,
        headers={
            "Range": "bytes=0-0",
            "User-Agent": "XYY_Mac_Helper/MacLanClient",
        },
    )
    try:
        with opener.open(req2, timeout=CONNECT_TIMEOUT_SEC) as resp:
            cr = resp.headers.get("Content-Range") or ""
            size = 0
            m = re.search(r"/(\d+)$", cr.strip())
            if m:
                size = int(m.group(1))
            else:
                cl = resp.headers.get("Content-Length")
                if cl and cl.isdigit():
                    size = int(cl)
            etag = (resp.headers.get("ETag") or "").strip()
            return {"size": size, "etag": etag, "accept_ranges": resp.status == 206}
    except (HTTPError, URLError, OSError, http.client.HTTPException) as exc:
        raise MacLanError(_describe_net_error(exc, url))


def _sha256_file(
    path: str,
    cancel_evt: Optional[threading.Event] = None,
    emitter: Any = None,
    stage: str = "校验 SHA-256",
) -> str:
    h = hashlib.sha256()
    total = os.path.getsize(path)
    done = 0
    last_emit = 0.0
    fname = os.path.basename(path)
    with open(path, "rb") as f:
        while True:
            if cancel_evt and cancel_evt.is_set():
                raise MacLanCancelledError("已取消")
            buf = f.read(CHUNK_SIZE)
            if not buf:
                break
            h.update(buf)
            done += len(buf)
            now = time.monotonic()
            if emitter and (now - last_emit >= 0.15 or done >= total):
                last_emit = now
                emitter.emit(
                    "progress",
                    stage=stage,
                    done_bytes=done,
                    total_bytes=total,
                    fraction=(done / total) if total > 0 else 1.0,
                    item_unit="MB",
                    current_file=fname,
                )
    return h.hexdigest().lower()


def normalize_pull_url(raw_url: str) -> str:
    s = (raw_url or "").strip()
    if not s:
        raise MacLanError("请先输入局域网拉取地址（URL）")
    if "://" not in s:
        s = "http://" + s
    parts = urlsplit(s)
    if parts.scheme.lower() not in ("http", "https"):
        raise MacLanError(f"不支持的 URL 协议：{parts.scheme}（仅支持 http / https）")
    if not parts.netloc or not parts.hostname:
        raise MacLanError(f"无效的 URL 地址：{raw_url}")
    if s.endswith("/") and parts.path not in ("", "/"):
        s = s.rstrip("/")
    elif s.endswith("/") and parts.path == "/":
        s = s.rstrip("/")
    return s


def _sanitize_bundle_name(name: str) -> str:
    clean = os.path.basename((name or "").strip())
    if not clean or clean in (".", "..") or "/" in clean or "\\" in clean or "\x00" in clean:
        raise MacLanError(f"非法的 .app 名称：{name!r}")
    if not clean.lower().endswith(".app"):
        clean = clean + ".app"
    return clean


def _sanitize_archive_filename(name: str) -> str:
    clean = os.path.basename((name or "").strip())
    if not clean or clean in (".", "..") or "/" in clean or "\\" in clean or "\x00" in clean:
        raise MacLanError(f"非法的归档文件名：{name!r}")
    return clean


def _safe_app_relative_path(rel: str) -> Optional[str]:
    raw = (rel or "").strip()
    if not raw or "\x00" in raw or "\\" in raw or raw.startswith("/"):
        return None
    parts = [p for p in raw.split("/") if p]
    if not parts or any(p in (".", "..") for p in parts):
        return None
    return os.path.join(*parts)


# ---------------------------------------------------------------------------
# LAN IP Discovery (RFC 5737 probe + /sbin/ifconfig — zero private IP literals)
# ---------------------------------------------------------------------------

def detect_lan_ips() -> dict[str, Any]:
    primary_ip = ""
    try:
        sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        sock.settimeout(0.5)
        try:
            # RFC 5737 TEST-NET-1 non-routable probe solely for local route interface selection
            sock.connect(("192.0.2.1", 80))
            cand = sock.getsockname()[0]
            if cand and not cand.startswith("127.") and not cand.startswith("169.254.") and cand != "0.0.0.0":
                primary_ip = cand
        finally:
            sock.close()
    except OSError:
        pass

    iface_ips: list[tuple[str, str]] = []
    try:
        proc = subprocess.run(
            ["/sbin/ifconfig"],
            capture_output=True,
            text=True,
            timeout=3,
            check=False,
        )
        cur_iface = ""
        cur_flags = ""
        cur_status = ""
        cur_inets: list[str] = []

        def _flush() -> None:
            if not cur_iface or not cur_inets:
                return
            if "LOOPBACK" in cur_flags or cur_iface.startswith(("lo", "awdl", "llw", "anpi", "utun", "gif", "stf")):
                return
            if "UP" not in cur_flags or "RUNNING" not in cur_flags:
                return
            if cur_status == "inactive":
                return
            for ip in cur_inets:
                if ip.startswith("127.") or ip.startswith("169.254.") or ip == "0.0.0.0":
                    continue
                iface_ips.append((cur_iface, ip))

        for line in proc.stdout.splitlines():
            if line and not line[0].isspace():
                _flush()
                cur_iface = line.split(":", 1)[0].strip()
                cur_flags = line
                cur_status = ""
                cur_inets = []
            else:
                s = line.strip()
                if s.startswith("status:"):
                    cur_status = s.split(":", 1)[1].strip().lower()
                elif s.startswith("inet "):
                    parts = s.split()
                    if len(parts) >= 2:
                        cur_inets.append(parts[1])
        _flush()
    except Exception:
        pass

    def _iface_rank(item: tuple[str, str]) -> tuple[int, int, str]:
        iface, ip = item
        is_primary = 0 if ip == primary_ip else 1
        if iface in ("en0", "en1"):
            return (0, is_primary, iface)
        if iface.startswith("en"):
            return (1, is_primary, iface)
        if iface.startswith("bridge"):
            return (2, is_primary, iface)
        return (3, is_primary, iface)

    iface_ips.sort(key=_iface_rank)
    ips: list[str] = []
    for _, ip in iface_ips:
        if ip not in ips:
            ips.append(ip)
    if primary_ip and primary_ip not in ips:
        primary_ip = ips[0] if ips else ""
    elif not primary_ip and ips:
        primary_ip = ips[0]
    return {"success": True, "primary_ip": primary_ip, "ips": ips}


# ---------------------------------------------------------------------------
# Bundle Inspection, Process Listing & Player.log Discovery
# ---------------------------------------------------------------------------

def inspect_app_bundle(app_path: str) -> dict[str, Any]:
    plist_path = os.path.join(app_path, "Contents", "Info.plist")
    if not os.path.isfile(plist_path):
        raise MacLanError(f"无效的 Mac 应用包（缺少 Contents/Info.plist）：{app_path}")
    try:
        with open(plist_path, "rb") as f:
            plist = plistlib.load(f)
    except Exception as exc:
        raise MacLanError(f"读取 Info.plist 失败（{plist_path}）：{exc}")

    bundle_id = str(plist.get("CFBundleIdentifier") or "").strip()
    bundle_name = str(plist.get("CFBundleName") or plist.get("CFBundleDisplayName") or os.path.splitext(os.path.basename(app_path))[0]).strip()
    short_ver = str(plist.get("CFBundleShortVersionString") or "").strip()
    bundle_ver = str(plist.get("CFBundleVersion") or "").strip()
    version = short_ver or bundle_ver or "1.0.0"

    macos_dir = os.path.join(app_path, "Contents", "MacOS")
    if not os.path.isdir(macos_dir):
        raise MacLanError(f"无效的 Mac 应用包（缺少 Contents/MacOS）：{app_path}")

    cf_exec = str(plist.get("CFBundleExecutable") or "").strip()
    exec_rel = ""
    if cf_exec and os.path.isfile(os.path.join(macos_dir, cf_exec)):
        exec_rel = f"Contents/MacOS/{cf_exec}"
    else:
        for entry in sorted(os.listdir(macos_dir)):
            cand = os.path.join(macos_dir, entry)
            if os.path.isfile(cand) and not os.path.islink(cand):
                exec_rel = f"Contents/MacOS/{entry}"
                break
    if not exec_rel:
        raise MacLanError(f"无效的 Mac 应用包（Contents/MacOS 下无可执行文件）：{app_path}")

    return {
        "app_name": os.path.basename(app_path),
        "bundle_name": bundle_name,
        "bundle_id": bundle_id,
        "version": version,
        "short_version": short_ver or version,
        "bundle_version": bundle_ver or "1",
        "executable": exec_rel,
    }


def list_running_mac_app_pids(app_path: str) -> list[int]:
    if not app_path:
        return []
    marker = os.path.realpath(os.path.join(app_path, "Contents", "MacOS"))
    raw_marker = os.path.abspath(os.path.join(app_path, "Contents", "MacOS"))
    pids: list[int] = []
    try:
        proc = subprocess.run(
            ["/bin/ps", "-ax", "-o", "pid=,command="],
            capture_output=True,
            text=True,
            timeout=3,
            check=False,
        )
        for line in proc.stdout.splitlines():
            s = line.strip()
            if not s:
                continue
            parts = s.split(None, 1)
            if len(parts) < 2 or not parts[0].isdigit():
                continue
            pid = int(parts[0])
            cmd = parts[1]
            if (marker and marker in cmd) or (raw_marker and raw_marker in cmd):
                pids.append(pid)
    except Exception:
        pass
    return pids


def find_latest_mac_player_log(bundle_id: str = "", bundle_name: str = "") -> str:
    logs_root = os.path.expanduser("~/Library/Logs")
    patterns = [
        os.path.join(logs_root, "*", "Player.log"),
        os.path.join(logs_root, "*", "*", "Player.log"),
    ]
    cands: list[str] = []
    for pat in patterns:
        for p in glob.glob(pat):
            if os.path.isfile(p) and "/Unity/" not in p:
                cands.append(p)
    if not cands:
        return ""

    def _score(p: str) -> tuple[int, float]:
        low = p.lower()
        match = 0
        if bundle_name and bundle_name.lower() in low:
            match = 2
        elif bundle_id:
            parts = [seg.lower() for seg in bundle_id.split(".") if len(seg) >= 3]
            if any(seg in low for seg in parts):
                match = 1
        try:
            mt = os.path.getmtime(p)
        except OSError:
            mt = 0.0
        return (match, mt)

    cands.sort(key=_score, reverse=True)
    return cands[0]


def _ensure_executable_bits(app_path: str, manifest_exec: str = "") -> None:
    macos_dir = os.path.join(app_path, "Contents", "MacOS")
    if os.path.isdir(macos_dir):
        for entry in os.listdir(macos_dir):
            full = os.path.join(macos_dir, entry)
            if os.path.isfile(full) and not os.path.islink(full):
                mode = stat.S_IMODE(os.stat(full).st_mode)
                os.chmod(full, mode | 0o755)
    rel = _safe_app_relative_path(manifest_exec)
    if rel:
        target = os.path.join(app_path, rel)
        if os.path.isfile(target) and not os.path.islink(target):
            mode = stat.S_IMODE(os.stat(target).st_mode)
            os.chmod(target, mode | 0o755)


def _clear_quarantine(app_path: str) -> None:
    subprocess.run(
        ["/usr/bin/xattr", "-dr", "com.apple.quarantine", app_path],
        capture_output=True,
        check=False,
    )


def _resolve_install_dir(install_dir: str) -> str:
    raw = (install_dir or "").strip()
    if not raw:
        return DEFAULT_MAC_INSTALL_DIR
    return os.path.abspath(os.path.expanduser(raw))


def _load_local_app_state(install_dir: str) -> dict[str, Any]:
    path = os.path.join(install_dir, LOCAL_APP_STATE_NAME)
    if not os.path.isfile(path):
        return {}
    try:
        with open(path, "r", encoding="utf-8") as f:
            data = json.load(f)
            return data if isinstance(data, dict) else {}
    except Exception:
        return {}


def _save_local_app_state(install_dir: str, payload: dict[str, Any]) -> None:
    os.makedirs(install_dir, exist_ok=True)
    path = os.path.join(install_dir, LOCAL_APP_STATE_NAME)
    tmp = path + ".tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        json.dump(payload, f, ensure_ascii=False, indent=2)
    os.replace(tmp, path)


def _update_global_mac_state(install_dir: str, app_path: str) -> None:
    os.makedirs(LAUNCHER_STATE_DIR, exist_ok=True)
    data: dict[str, Any] = {}
    if os.path.isfile(MAC_GLOBAL_STATE_PATH):
        try:
            with open(MAC_GLOBAL_STATE_PATH, "r", encoding="utf-8") as f:
                loaded = json.load(f)
                if isinstance(loaded, dict):
                    data = loaded
        except Exception:
            data = {}
    data["last_install_dir"] = install_dir
    data["last_app_path"] = app_path
    data["updated_at"] = _fmt_iso_local()
    tmp = MAC_GLOBAL_STATE_PATH + ".tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        json.dump(data, f, ensure_ascii=False, indent=2)
    os.replace(tmp, MAC_GLOBAL_STATE_PATH)


def _sanitize_slot_name(name: str, fallback: str = "Summer") -> str:
    raw = os.path.basename((name or "").strip())
    cleaned = re.sub(r"[^A-Za-z0-9._\-\u4e00-\u9fff]+", "_", raw).strip("._ ")
    return cleaned or fallback


def _inspect_slot_item(
    app_path: str,
    slot_dir: str,
    inst_dir: str,
    is_legacy_root: bool = False,
) -> Optional[dict[str, Any]]:
    try:
        info = inspect_app_bundle(app_path)
    except MacLanError:
        return None
    state = _load_local_app_state(slot_dir)
    st_manifest = state.get("manifest") if isinstance(state.get("manifest"), dict) else {}
    state_app_name = str(state.get("app_name") or st_manifest.get("app_name") or "")
    same_app = (not state_app_name) or (state_app_name == info["app_name"])

    cl_val = str(st_manifest.get("cl") or "") if same_app else ""
    bts_val = str(st_manifest.get("build_timestamp") or "") if same_app else ""
    pkg_val = str(st_manifest.get("package_name") or "") if same_app else ""

    # Fallback to sidecar build metadata (handles manually copied / local-built .app bundles without state json)
    sidecar = read_build_meta_sidecar(app_path)
    cl_val = cl_val or sidecar.get("cl", "")
    bts_val = bts_val or sidecar.get("build_timestamp", "")
    pkg_val = pkg_val or sidecar.get("package_name", "")
    build_tag = sidecar.get("build_tag", "")
    build_profile = sidecar.get("build_profile", "")

    if not is_legacy_root:
        slot_name = os.path.basename(slot_dir)
        p_cl, p_ts = parse_xyy_package_name(slot_name)
        if p_cl:
            cl_val = cl_val or p_cl
        if p_ts:
            bts_val = bts_val or p_ts
        if not pkg_val:
            pkg_val = format_xyy_package_name(cl_val, bts_val) if (cl_val and bts_val) else slot_name
    if not cl_val:
        # Extract embedded CL from Unity CFBundleShortVersionString (e.g. `0.0.251062.1303123823`)
        m_v = re.match(r"^0\.\d+\.(\d{5,7})\.\d+$", str(info.get("short_version") or info.get("version") or "").strip())
        if m_v:
            cl_val = m_v.group(1)
    if not pkg_val:
        # Also try parsing CL/timestamp from app_name itself
        p_cl, p_ts = parse_xyy_package_name(info["app_name"])
        cl_val = cl_val or p_cl
        bts_val = bts_val or p_ts
        pkg_val = os.path.splitext(info["app_name"])[0]

    try:
        mtime = os.path.getmtime(app_path)
    except OSError:
        mtime = 0.0
    installed_at = str(state.get("installed_at") or "") if same_app else ""
    if not installed_at and mtime > 0:
        installed_at = datetime.fromtimestamp(mtime).astimezone().isoformat(timespec="seconds")

    updated_at = ""
    if installed_at:
        try:
            updated_at = datetime.fromisoformat(installed_at.replace("Z", "+00:00")).astimezone().strftime("%Y-%m-%d %H:%M")
        except Exception:
            updated_at = installed_at[:16].replace("T", " ")

    size_b = int(st_manifest.get("size") or 0) if same_app else 0
    if size_b <= 0:
        size_b = _dir_size_bytes(app_path)
    running_pids = list_running_mac_app_pids(app_path)
    src_url = str(state.get("source_url") or "") if same_app else ""
    if src_url == "local_build":
        source_kind = "local_build"
    elif src_url.lower().startswith(("http://", "https://")):
        source_kind = "lan_pull"
    else:
        source_kind = "manual"

    manifest = {
        "schema": int(st_manifest.get("schema") or 1) if same_app else 1,
        "platform": "macos",
        "app_name": info["app_name"],
        "bundle_name": info["bundle_name"],
        "bundle_id": info["bundle_id"],
        "version": str(st_manifest.get("version") or info["version"]) if same_app else info["version"],
        "short_version": info["short_version"],
        "bundle_version": info["bundle_version"],
        "timestamp": str(st_manifest.get("timestamp") or installed_at),
        "package_name": pkg_val,
        "cl": cl_val,
        "build_timestamp": bts_val,
        "archive": str(st_manifest.get("archive") or "") if same_app else "",
        "archive_format": str(st_manifest.get("archive_format") or ("local" if src_url == "local_build" else "tar.gz")) if same_app else "local",
        "size": size_b,
        "sha256": str(st_manifest.get("sha256") or state.get("sha256") or "") if same_app else "",
        "executable": info["executable"],
        "note": str(st_manifest.get("note") or "") if same_app else "",
    }
    return {
        "path": app_path,
        "slot_dir": slot_dir if not is_legacy_root else "",
        "app_name": info["app_name"],
        "bundle_name": info["bundle_name"],
        "bundle_id": info["bundle_id"],
        "package_name": pkg_val,
        "cl": cl_val,
        "build_timestamp": bts_val,
        "version": manifest["version"],
        "build_tag": build_tag,
        "build_profile": build_profile,
        "installed_at": installed_at,
        "updated_at": updated_at,
        "source_url": src_url,
        "source_kind": source_kind,
        "size_bytes": size_b,
        "running": len(running_pids) > 0,
        "running_pids": running_pids,
        "manifest": manifest,
        "_sort_bts": bts_val,
        "_sort_mtime": mtime,
    }


def _scan_installed_apps(install_dir: str) -> list[dict[str, Any]]:
    if not os.path.isdir(install_dir):
        return []
    found: list[dict[str, Any]] = []
    seen_real: set[str] = set()
    skip_dirs = {"Logs", "Library", "Temp", "Archives", "__MACOSX"}

    def _walk(cur_dir: str, depth: int) -> None:
        if depth > 3:
            return
        try:
            entries = list(os.scandir(cur_dir))
        except OSError:
            return
        for ent in entries:
            name = ent.name
            if name.startswith("."):
                continue
            if ent.is_symlink() or not ent.is_dir(follow_symlinks=False):
                continue
            p = ent.path
            if name.endswith(".app"):
                rp = os.path.realpath(p)
                if rp not in seen_real:
                    is_root = (cur_dir == install_dir)
                    item = _inspect_slot_item(p, cur_dir, install_dir, is_legacy_root=is_root)
                    if item:
                        seen_real.add(rp)
                        found.append(item)
            elif depth < 3 and name not in skip_dirs:
                _walk(p, depth + 1)

    _walk(install_dir, 1)

    def _key(it: dict[str, Any]) -> tuple[str, int, float, str]:
        bts = str(it.get("_sort_bts") or "")
        cl_s = str(it.get("cl") or "")
        cl_n = int(cl_s) if cl_s.isdigit() else 0
        return (bts, cl_n, float(it.get("_sort_mtime") or 0.0), str(it.get("package_name") or ""))

    found.sort(key=_key, reverse=True)
    for it in found:
        it.pop("_sort_bts", None)
        it.pop("_sort_mtime", None)
    return found


def _find_installed_app(install_dir: str, app_name: str = "") -> str:
    apps = _scan_installed_apps(install_dir)
    if app_name:
        clean = _sanitize_bundle_name(app_name)
        for it in apps:
            if it["app_name"] == clean:
                return it["path"]
    if apps:
        return apps[0]["path"]
    return ""


# ---------------------------------------------------------------------------
# Remote Inspection
# ---------------------------------------------------------------------------

def _validate_manifest_dict(raw: Any, manifest_url: str) -> tuple[dict[str, Any], str]:
    if not isinstance(raw, dict):
        raise MacLanError(f"远端清单格式无效（非 JSON 对象）：{manifest_url}")
    if "revision" in raw and "types" in raw and "archive" not in raw:
        raise MacLanError(
            "该地址是 Windows 版 QAGM 分发服务元数据（仅包含 revision/manifest.tsv），"
            "请切换到「Windows (CrossOver/Wine)」模式，或输入 Mac 版 .app 的局域网分发地址。"
        )
    archive_raw = str(raw.get("archive") or "").strip()
    if not archive_raw:
        raise MacLanError(f"远端清单缺少 archive 字段：{manifest_url}")
    if ".." in archive_raw.split("/") or "\\" in archive_raw or "\x00" in archive_raw:
        raise MacLanError(f"远端清单 archive 路径不安全：{archive_raw}")
    archive_url = urljoin(manifest_url, archive_raw)
    arc_parts = urlsplit(archive_url)
    if arc_parts.scheme.lower() not in ("http", "https") or not arc_parts.netloc:
        raise MacLanError(f"远端清单解析出的归档地址无效：{archive_url}")

    archive_file = _sanitize_archive_filename(unquote(arc_parts.path))
    app_name_raw = str(raw.get("app_name") or "").strip()
    if app_name_raw:
        app_name = _sanitize_bundle_name(app_name_raw)
    else:
        stem = archive_file
        for ext in (".tar.gz", ".tgz", ".zip"):
            if stem.lower().endswith(ext):
                stem = stem[: -len(ext)]
                break
        app_name = _sanitize_bundle_name(stem)

    size_val = raw.get("size")
    try:
        size_int = int(size_val) if size_val is not None else 0
    except (TypeError, ValueError):
        size_int = 0

    sha = str(raw.get("sha256") or "").strip().lower()
    if sha and not re.fullmatch(r"[0-9a-f]{64}", sha):
        raise MacLanError(f"远端清单 sha256 格式无效：{sha}")

    raw_pkg = str(raw.get("package_name") or "").strip()
    raw_cl = str(raw.get("cl") or "").strip()
    raw_bts = str(raw.get("build_timestamp") or "").strip()
    if raw_pkg and (not raw_cl or not raw_bts):
        p_cl, p_ts = parse_xyy_package_name(raw_pkg)
        raw_cl = raw_cl or p_cl
        raw_bts = raw_bts or p_ts
    if not raw_pkg:
        p_cl, p_ts = parse_xyy_package_name(archive_file)
        if p_cl and p_ts:
            raw_cl = raw_cl or p_cl
            raw_bts = raw_bts or p_ts
            raw_pkg = format_xyy_package_name(raw_cl, raw_bts)
    if not raw_pkg and raw_cl and raw_bts:
        raw_pkg = format_xyy_package_name(raw_cl, raw_bts)

    manifest = {
        "schema": int(raw.get("schema") or 1),
        "platform": str(raw.get("platform") or "macos"),
        "app_name": app_name,
        "bundle_name": str(raw.get("bundle_name") or os.path.splitext(app_name)[0]),
        "bundle_id": str(raw.get("bundle_id") or ""),
        "version": str(raw.get("version") or raw.get("short_version") or "1.0.0"),
        "short_version": str(raw.get("short_version") or raw.get("version") or "1.0.0"),
        "bundle_version": str(raw.get("bundle_version") or "1"),
        "timestamp": str(raw.get("timestamp") or ""),
        "package_name": raw_pkg,
        "cl": raw_cl,
        "build_timestamp": raw_bts,
        "archive": archive_file,
        "archive_format": str(raw.get("archive_format") or ("zip" if archive_file.lower().endswith(".zip") else "tar.gz")),
        "size": max(0, size_int),
        "sha256": sha,
        "executable": str(raw.get("executable") or ""),
        "note": str(raw.get("note") or ""),
    }
    return manifest, archive_url


def op_mac_inspect(url: str, cancel_evt: Optional[threading.Event] = None) -> dict[str, Any]:
    norm = normalize_pull_url(url)
    path_low = urlsplit(norm).path.lower()

    if path_low.endswith(".tar.gz") or path_low.endswith(".tgz") or path_low.endswith(".zip"):
        meta = _http_head_meta(norm, cancel_evt=cancel_evt)
        archive_file = _sanitize_archive_filename(unquote(urlsplit(norm).path))
        stem = archive_file
        fmt = "tar.gz"
        for ext, fmt_name in ((".tar.gz", "tar.gz"), (".tgz", "tar.gz"), (".zip", "zip")):
            if stem.lower().endswith(ext):
                stem = stem[: -len(ext)]
                fmt = fmt_name
                break
        app_name = _sanitize_bundle_name(stem)
        p_cl, p_ts = parse_xyy_package_name(archive_file)
        pkg_name = format_xyy_package_name(p_cl, p_ts) if (p_cl and p_ts) else ""
        manifest = {
            "schema": 1,
            "platform": "macos",
            "app_name": app_name,
            "bundle_name": os.path.splitext(app_name)[0],
            "bundle_id": "",
            "version": "直链归档",
            "short_version": "直链归档",
            "bundle_version": "1",
            "timestamp": "",
            "package_name": pkg_name,
            "cl": p_cl,
            "build_timestamp": p_ts,
            "archive": archive_file,
            "archive_format": fmt,
            "size": meta.get("size", 0),
            "sha256": "",
            "executable": "",
            "note": "直接归档 URL（无 manifest.json）",
        }
        return {
            "success": True,
            "resolved_url": norm,
            "manifest_url": "",
            "archive_url": norm,
            "manifest": manifest,
            "direct_archive": True,
            "etag": meta.get("etag", ""),
        }

    if path_low.endswith(".json"):
        raw = _http_get_json(norm, cancel_evt=cancel_evt, allow_404=False)
        manifest, archive_url = _validate_manifest_dict(raw, norm)
        return {
            "success": True,
            "resolved_url": norm,
            "manifest_url": norm,
            "archive_url": archive_url,
            "manifest": manifest,
            "direct_archive": False,
        }

    # Base URL: try <base>/manifest.json then <base>/latest.json
    cand_manifest = f"{norm}/manifest.json"
    raw = _http_get_json(cand_manifest, cancel_evt=cancel_evt, allow_404=True)
    used_url = cand_manifest
    if raw is None:
        cand_latest = f"{norm}/latest.json"
        raw = _http_get_json(cand_latest, cancel_evt=cancel_evt, allow_404=True)
        used_url = cand_latest
    if raw is None:
        raise MacLanError(f"未在 {norm} 找到 manifest.json 或 latest.json（404）")
    manifest, archive_url = _validate_manifest_dict(raw, used_url)
    return {
        "success": True,
        "resolved_url": used_url,
        "manifest_url": used_url,
        "archive_url": archive_url,
        "manifest": manifest,
        "direct_archive": False,
    }


# ---------------------------------------------------------------------------
# Secure Extraction (Python 3.9 compatible — no tarfile filter="data")
# ---------------------------------------------------------------------------

_MAX_SYMLINK_RESOLVE_HOPS = 32


def _is_within_root(path_real: str, root_real: str) -> bool:
    return path_real == root_real or path_real.startswith(root_real + os.sep)


def _cleanup_extract_dir_contents(extract_real: str) -> None:
    if not os.path.isdir(extract_real):
        return

    def _on_rm_error(func: Any, path: str, _exc_info: Any) -> None:
        try:
            os.chmod(path, 0o700)
            func(path)
        except OSError:
            pass

    for entry in os.listdir(extract_real):
        p = os.path.join(extract_real, entry)
        try:
            if os.path.islink(p) or not os.path.isdir(p):
                os.unlink(p)
            else:
                shutil.rmtree(p, onerror=_on_rm_error)
        except OSError:
            pass


def _validate_archive_relpath(raw_name: str) -> str:
    if not raw_name or "\x00" in raw_name or "\\" in raw_name or raw_name.startswith("/"):
        raise MacLanError(f"归档安全校验失败：非法路径 {raw_name!r}")
    parts = [p for p in raw_name.split("/") if p]
    if any(p == ".." for p in parts):
        raise MacLanError(f"归档安全校验失败：检测到路径穿越（..）：{raw_name!r}")
    norm = posixpath.normpath(raw_name.rstrip("/"))
    if norm in ("..", "/") or norm.startswith("../") or norm.startswith("/"):
        raise MacLanError(f"归档安全校验失败：规范化路径越界 {raw_name!r}")
    return norm


def _check_no_symlink_ancestors(
    rel_norm: str,
    blocked_ancestors_lower: set[str],
    context_label: str,
    err_prefix: str,
) -> None:
    cur = rel_norm
    while "/" in cur:
        cur = cur.rsplit("/", 1)[0]
        if cur.casefold() in blocked_ancestors_lower:
            raise MacLanError(f"{err_prefix}：成员 {context_label!r} 穿越符号链接目录 {cur!r}")


def _resolve_virtual_symlink_target(
    member_norm: str,
    link_target: str,
    symlink_map_lower: dict[str, str],
    err_prefix: str,
) -> list[str]:
    if not link_target or "\x00" in link_target or "\\" in link_target or link_target.startswith("/"):
        raise MacLanError(f"{err_prefix}：禁止绝对或非法符号链接 {member_norm!r} -> {link_target!r}")

    parent_parts = member_norm.split("/")[:-1] if "/" in member_norm else []
    stack: list[str] = list(parent_parts)
    queue: list[str] = [seg for seg in link_target.split("/") if seg not in ("", ".")]
    hops = 0

    while queue:
        seg = queue.pop(0)
        if seg == "..":
            if not stack:
                raise MacLanError(f"{err_prefix}：符号链接逃逸解压根目录 {member_norm!r} -> {link_target!r}")
            stack.pop()
            continue

        cand_key = "/".join(stack + [seg]).casefold()
        if cand_key in symlink_map_lower:
            hops += 1
            if hops > _MAX_SYMLINK_RESOLVE_HOPS:
                raise MacLanError(f"{err_prefix}：检测到符号链接循环或嵌套过深 {member_norm!r} -> {link_target!r}")
            nested_target = symlink_map_lower[cand_key]
            if not nested_target or "\x00" in nested_target or "\\" in nested_target or nested_target.startswith("/"):
                raise MacLanError(f"{err_prefix}：禁止绝对或非法符号链接 {member_norm!r} -> {nested_target!r}")
            nested_segs = [s for s in nested_target.split("/") if s not in ("", ".")]
            queue = nested_segs + queue
        else:
            stack.append(seg)

    return stack


def _verify_tar_member_runtime_paths(
    extract_real: str,
    dst: str,
    is_hardlink: bool = False,
    link_dst: str = "",
) -> None:
    parent_dir = os.path.dirname(dst)
    rel_parent = os.path.relpath(parent_dir, extract_real)
    if rel_parent != ".":
        cur = extract_real
        for part in rel_parent.split(os.sep):
            if not part or part == ".":
                continue
            cur = os.path.join(cur, part)
            if os.path.islink(cur):
                raise MacLanError(f"归档安全校验失败：解压时父目录为符号链接 {cur!r}")
    parent_real = os.path.realpath(parent_dir)
    if not _is_within_root(parent_real, extract_real):
        raise MacLanError(f"归档安全校验失败：解压父目录逃逸根目录 {parent_dir!r} -> {parent_real!r}")
    if os.path.islink(dst):
        raise MacLanError(f"归档安全校验失败：目标路径已存在符号链接 {dst!r}")
    if is_hardlink:
        link_parent_real = os.path.realpath(os.path.dirname(link_dst))
        if not _is_within_root(link_parent_real, extract_real):
            raise MacLanError(f"归档安全校验失败：硬链接目标父目录逃逸根目录 {link_dst!r}")
        if os.path.islink(link_dst):
            raise MacLanError(f"归档安全校验失败：禁止硬链接指向符号链接 {link_dst!r}")
        link_real = os.path.realpath(link_dst)
        if not link_real.startswith(extract_real + os.sep):
            raise MacLanError(f"归档安全校验失败：硬链接目标逃逸根目录 {link_dst!r} -> {link_real!r}")


def _verify_extracted_tree_contained(extract_real: str, err_prefix: str = "归档安全校验失败") -> None:
    for root, dirs, files in os.walk(extract_real, topdown=True, followlinks=False):
        root_real = os.path.realpath(root)
        if not _is_within_root(root_real, extract_real):
            raise MacLanError(f"{err_prefix}：解压目录逃逸根目录 {root!r} -> {root_real!r}")
        real_dirs: list[str] = []
        for d in dirs:
            dp = os.path.join(root, d)
            if os.path.islink(dp):
                resolved = os.path.realpath(dp)
                if not _is_within_root(resolved, extract_real):
                    raise MacLanError(f"{err_prefix}：符号链接逃逸解压根目录 {dp!r} -> {resolved!r}")
            else:
                real_dirs.append(d)
        dirs[:] = real_dirs
        for fn in files:
            fp = os.path.join(root, fn)
            if os.path.islink(fp):
                resolved = os.path.realpath(fp)
                if not _is_within_root(resolved, extract_real):
                    raise MacLanError(f"{err_prefix}：符号链接逃逸解压根目录 {fp!r} -> {resolved!r}")


def _extract_tar_gz_safe(
    archive_path: str,
    extract_dir: str,
    emitter: Any = None,
    cancel_evt: Optional[threading.Event] = None,
) -> None:
    extract_real = os.path.realpath(extract_dir)
    with tarfile.open(archive_path, "r:gz") as tf:
        members = tf.getmembers()
        symlink_map_lower: dict[str, str] = {}
        blocked_ancestors_lower: set[str] = set()
        seen_members_lower: dict[str, tuple[str, bool, bool]] = {}
        normalized_names: list[str] = []

        # Pass 1: validate every member path & type before extracting anything
        for m in members:
            if cancel_evt and cancel_evt.is_set():
                raise MacLanCancelledError("已取消")
            if m.isdev() or m.ischr() or m.isblk() or m.isfifo():
                raise MacLanError(f"归档安全校验失败：禁止设备/FIFO 节点 {m.name!r}")
            if not (m.isdir() or m.isreg() or m.issym() or m.islnk()):
                raise MacLanError(f"归档安全校验失败：不支持的成员类型 {m.name!r} (type={m.type!r})")
            norm = _validate_archive_relpath(m.name)
            if norm == "." and not m.isdir():
                raise MacLanError(f"归档安全校验失败：非法根成员 {m.name!r}")

            is_dir = m.isdir()
            is_link = m.issym() or m.islnk()
            key = norm.casefold()
            if key in seen_members_lower:
                prev_norm, prev_is_dir, prev_is_link = seen_members_lower[key]
                if prev_norm != norm:
                    raise MacLanError(f"归档安全校验失败：检测到大小写冲突路径 {m.name!r} 与 {prev_norm!r}")
                if prev_is_link or is_link or not (prev_is_dir and is_dir):
                    raise MacLanError(f"归档安全校验失败：检测到重复路径 {m.name!r}")
            else:
                seen_members_lower[key] = (norm, is_dir, is_link)

            normalized_names.append(norm)
            if m.issym():
                link = m.linkname or ""
                if not link or "\x00" in link or "\\" in link or link.startswith("/"):
                    raise MacLanError(f"归档安全校验失败：禁止绝对或非法符号链接 {m.name!r} -> {link!r}")
                symlink_map_lower[key] = link
                blocked_ancestors_lower.add(key)
            elif m.islnk():
                blocked_ancestors_lower.add(key)

        # Pass 2: validate parent traversal (case-insensitive) & virtual symlink chain resolution
        for m, norm in zip(members, normalized_names):
            _check_no_symlink_ancestors(norm, blocked_ancestors_lower, m.name, "归档安全校验失败")

            if m.issym():
                link = m.linkname or ""
                _resolve_virtual_symlink_target(norm, link, symlink_map_lower, "归档安全校验失败")
            elif m.islnk():
                link = m.linkname or ""
                link_norm = _validate_archive_relpath(link)
                if link_norm == ".":
                    raise MacLanError(f"归档安全校验失败：硬链接目标非法 {m.name!r} -> {link!r}")
                _check_no_symlink_ancestors(link_norm, blocked_ancestors_lower, f"{m.name} -> {link}", "归档安全校验失败")
                if link_norm.casefold() in symlink_map_lower:
                    raise MacLanError(f"归档安全校验失败：禁止硬链接指向符号链接 {m.name!r} -> {link!r}")
                resolved = os.path.normpath(os.path.join(extract_real, link_norm))
                if not resolved.startswith(extract_real + os.sep):
                    raise MacLanError(f"归档安全校验失败：硬链接逃逸解压根目录 {m.name!r} -> {link!r}")

        # Pass 3: extract with runtime realpath containment, progress & deferred directory attrs
        try:
            dir_members: list[tuple[tarfile.TarInfo, str]] = []
            total = max(1, len(members))
            last_emit = 0.0
            for idx, (m, norm) in enumerate(zip(members, normalized_names), start=1):
                if cancel_evt and cancel_evt.is_set():
                    raise MacLanCancelledError("已取消")
                if norm != ".":
                    dst = os.path.join(extract_real, norm)
                    link_dst = ""
                    if m.islnk():
                        link_norm = _validate_archive_relpath(m.linkname or "")
                        link_dst = os.path.join(extract_real, link_norm)
                    _verify_tar_member_runtime_paths(
                        extract_real,
                        dst,
                        is_hardlink=m.islnk(),
                        link_dst=link_dst,
                    )

                if m.isdir():
                    dir_members.append((m, norm))
                    tf.extract(m, path=extract_real, set_attrs=False)
                else:
                    tf.extract(m, path=extract_real, set_attrs=True)
                    if m.issym() and norm != ".":
                        sym_real = os.path.realpath(os.path.join(extract_real, norm))
                        if not _is_within_root(sym_real, extract_real):
                            raise MacLanError(f"归档安全校验失败：符号链接逃逸解压根目录 {m.name!r} -> {sym_real!r}")

                now = time.monotonic()
                if emitter and (now - last_emit >= 0.12 or idx == total):
                    last_emit = now
                    emitter.emit(
                        "progress",
                        stage="解压 .app 归档",
                        done_files=idx,
                        total_files=total,
                        fraction=idx / total,
                        item_unit="文件",
                        current_file=m.name,
                    )

            dir_members.sort(key=lambda item: len(item[1]), reverse=True)
            for d, d_norm in dir_members:
                if d_norm == ".":
                    continue
                dirpath = os.path.join(extract_real, d_norm)
                if os.path.islink(dirpath) or not _is_within_root(os.path.realpath(dirpath), extract_real):
                    raise MacLanError(f"归档安全校验失败：目录属性目标逃逸根目录 {d.name!r}")
                try:
                    tf.chown(d, dirpath, numeric_owner=False)
                    tf.chmod(d, dirpath)
                    tf.utime(d, dirpath)
                except Exception:
                    pass

            _verify_extracted_tree_contained(extract_real, "归档安全校验失败")
        except Exception:
            _cleanup_extract_dir_contents(extract_real)
            raise


def _extract_zip_safe(
    archive_path: str,
    extract_dir: str,
    emitter: Any = None,
    cancel_evt: Optional[threading.Event] = None,
) -> None:
    extract_real = os.path.realpath(extract_dir)
    with zipfile.ZipFile(archive_path, "r") as zf:
        infos = zf.infolist()
        symlink_map_lower: dict[str, str] = {}
        blocked_ancestors_lower: set[str] = set()
        seen_members_lower: dict[str, tuple[str, bool, bool]] = {}
        norm_list: list[str] = []
        symlink_targets: list[Optional[str]] = []

        # Pass 1: collect & validate member paths, types, and case collisions
        for info in infos:
            if cancel_evt and cancel_evt.is_set():
                raise MacLanCancelledError("已取消")
            norm = _validate_archive_relpath(info.filename)
            if norm == ".":
                raise MacLanError(f"ZIP 安全校验失败：非法根成员 {info.filename!r}")
            mode = (info.external_attr >> 16) & 0o170000
            if mode in (0o010000, 0o020000, 0o060000, 0o140000):
                raise MacLanError(f"ZIP 安全校验失败：禁止设备/FIFO/Socket 节点 {info.filename!r}")
            is_sym = mode == 0o120000
            is_dir = info.is_dir() and not is_sym

            key = norm.casefold()
            if key in seen_members_lower:
                prev_norm, prev_is_dir, prev_is_sym = seen_members_lower[key]
                if prev_norm != norm:
                    raise MacLanError(f"ZIP 安全校验失败：检测到大小写冲突路径 {info.filename!r} 与 {prev_norm!r}")
                if prev_is_sym or is_sym or not (prev_is_dir and is_dir):
                    raise MacLanError(f"ZIP 安全校验失败：检测到重复路径 {info.filename!r}")
            else:
                seen_members_lower[key] = (norm, is_dir, is_sym)

            norm_list.append(norm)
            if is_sym:
                raw_target = zf.read(info).decode("utf-8", errors="replace")
                if "\r" in raw_target or "\n" in raw_target or "\x00" in raw_target:
                    raise MacLanError(f"ZIP 安全校验失败：非法符号链接 {info.filename!r} -> {raw_target!r}")
                target = raw_target.strip()
                if not target or "\\" in target or target.startswith("/"):
                    raise MacLanError(f"ZIP 安全校验失败：非法符号链接 {info.filename!r} -> {target!r}")
                symlink_map_lower[key] = target
                blocked_ancestors_lower.add(key)
                symlink_targets.append(target)
            else:
                symlink_targets.append(None)

        # Pass 2: validate parent traversal (case-insensitive) & virtual symlink chain resolution
        for info, norm, target in zip(infos, norm_list, symlink_targets):
            _check_no_symlink_ancestors(norm, blocked_ancestors_lower, info.filename, "ZIP 安全校验失败")
            if target is not None:
                _resolve_virtual_symlink_target(norm, target, symlink_map_lower, "ZIP 安全校验失败")

    if emitter:
        emitter.emit("progress", stage="使用 ditto 解压 .zip", fraction=-1.0, item_unit="文件", current_file=os.path.basename(archive_path))
    try:
        proc = subprocess.run(
            ["/usr/bin/ditto", "-xk", archive_path, extract_real],
            capture_output=True,
            text=True,
            check=False,
        )
        if proc.returncode != 0:
            raise MacLanError(f"ditto 解压失败（exit={proc.returncode}）：{proc.stderr.strip() or proc.stdout.strip()}")
        _verify_extracted_tree_contained(extract_real, "ZIP 安全校验失败")
    except Exception:
        _cleanup_extract_dir_contents(extract_real)
        raise


def _locate_extracted_app(extract_dir: str, preferred_name: str = "") -> str:
    top_apps: list[str] = []
    for entry in sorted(os.listdir(extract_dir)):
        if entry == "__MACOSX" or entry.startswith("."):
            continue
        p = os.path.join(extract_dir, entry)
        if entry.lower().endswith(".app") and os.path.isdir(p):
            top_apps.append(p)
    if not top_apps:
        # Check 1 level deeper in case the archive had a single wrapper directory
        for entry in sorted(os.listdir(extract_dir)):
            if entry == "__MACOSX" or entry.startswith("."):
                continue
            sub = os.path.join(extract_dir, entry)
            if os.path.isdir(sub) and not os.path.islink(sub):
                for sub_e in sorted(os.listdir(sub)):
                    p = os.path.join(sub, sub_e)
                    if sub_e.lower().endswith(".app") and os.path.isdir(p):
                        top_apps.append(p)
    if not top_apps:
        raise MacLanError("归档解压后未找到任何 .app 应用包")
    if preferred_name:
        for p in top_apps:
            if os.path.basename(p) == preferred_name:
                return p
    if len(top_apps) > 1:
        names = ", ".join(os.path.basename(p) for p in top_apps)
        raise MacLanError(f"归档内包含多个 .app（{names}），无法确定安装目标")
    return top_apps[0]


# ---------------------------------------------------------------------------
# Download with HTTP Range Resume
# ---------------------------------------------------------------------------

def _download_archive_with_resume(
    archive_url: str,
    staging_dir: str,
    archive_filename: str,
    expected_size: int,
    expected_sha256: str,
    etag: str,
    emitter: Any = None,
    cancel_evt: Optional[threading.Event] = None,
) -> str:
    os.makedirs(staging_dir, exist_ok=True)
    part_path = os.path.join(staging_dir, archive_filename + ".part")
    final_path = os.path.join(staging_dir, archive_filename)
    meta_path = os.path.join(staging_dir, "download.meta.json")

    if os.path.isfile(final_path):
        actual_size = os.path.getsize(final_path)
        if expected_size > 0 and actual_size == expected_size:
            if not expected_sha256:
                return final_path
            if _sha256_file(final_path, cancel_evt=cancel_evt, emitter=emitter) == expected_sha256:
                return final_path
        try:
            os.unlink(final_path)
        except OSError:
            pass

    resume_offset = 0
    saved_meta: dict[str, Any] = {}
    if os.path.isfile(meta_path):
        try:
            with open(meta_path, "r", encoding="utf-8") as f:
                m = json.load(f)
                if isinstance(m, dict):
                    saved_meta = m
        except Exception:
            saved_meta = {}

    if os.path.isfile(part_path) and saved_meta:
        same_url = saved_meta.get("archive_url") == archive_url
        same_sha = (not expected_sha256) or (saved_meta.get("sha256") == expected_sha256)
        same_etag = (not etag) or (not saved_meta.get("etag")) or (saved_meta.get("etag") == etag)
        if same_url and same_sha and same_etag:
            psize = os.path.getsize(part_path)
            if expected_size > 0 and psize == expected_size:
                os.replace(part_path, final_path)
                return final_path
            if 0 < psize and (expected_size <= 0 or psize < expected_size):
                resume_offset = psize
        if resume_offset == 0:
            try:
                os.unlink(part_path)
            except OSError:
                pass
    elif os.path.isfile(part_path):
        try:
            os.unlink(part_path)
        except OSError:
            pass

    opener = _make_opener()
    start_ts = time.monotonic()

    for attempt in range(2):
        headers: dict[str, str] = {"User-Agent": "XYY_Mac_Helper/MacLanClient"}
        if resume_offset > 0:
            headers["Range"] = f"bytes={resume_offset}-"
            if emitter:
                emitter.log("INFO", f"检测到断点缓存，从 {_format_size(resume_offset)} 处继续拉取…")
        req = Request(archive_url, headers=headers)
        try:
            with opener.open(req, timeout=READ_TIMEOUT_SEC) as resp:
                status = getattr(resp, "status", 200)
                resp_etag = (resp.headers.get("ETag") or etag or "").strip()
                cl_raw = resp.headers.get("Content-Length")
                cl_int = int(cl_raw) if cl_raw and cl_raw.isdigit() else 0

                if status == 206 and resume_offset > 0:
                    cr = (resp.headers.get("Content-Range") or "").strip()
                    m = re.match(r"^bytes\s+(\d+)-(\d+)/(\d+|\*)$", cr, re.IGNORECASE)
                    if m and int(m.group(1)) == resume_offset:
                        mode = "ab"
                        total_bytes = int(m.group(3)) if m.group(3).isdigit() else (expected_size or (resume_offset + cl_int))
                        done_bytes = resume_offset
                    else:
                        resume_offset = 0
                        mode = "wb"
                        total_bytes = expected_size or cl_int
                        done_bytes = 0
                else:
                    resume_offset = 0
                    mode = "wb"
                    total_bytes = expected_size or cl_int
                    done_bytes = 0

                with open(meta_path, "w", encoding="utf-8") as mf:
                    json.dump(
                        {
                            "archive_url": archive_url,
                            "sha256": expected_sha256,
                            "size": total_bytes,
                            "etag": resp_etag,
                            "updated_at": _fmt_iso_local(),
                        },
                        mf,
                        ensure_ascii=False,
                    )

                session_bytes = 0
                last_emit = 0.0
                with open(part_path, mode) as out_f:
                    while True:
                        if cancel_evt and cancel_evt.is_set():
                            raise MacLanCancelledError("已取消下载")
                        chunk = resp.read(CHUNK_SIZE)
                        if not chunk:
                            break
                        out_f.write(chunk)
                        done_bytes += len(chunk)
                        session_bytes += len(chunk)
                        now = time.monotonic()
                        if emitter and (now - last_emit >= 0.12 or (total_bytes > 0 and done_bytes >= total_bytes)):
                            last_emit = now
                            elapsed = max(0.05, now - start_ts)
                            speed_mbs = (session_bytes / 1048576.0) / elapsed
                            rem_bytes = max(0, total_bytes - done_bytes) if total_bytes > 0 else 0
                            eta = int(rem_bytes / max(1.0, session_bytes / elapsed)) if total_bytes > 0 and session_bytes > 0 else -1
                            emitter.emit(
                                "progress",
                                stage="下载 Mac .app 归档",
                                done_bytes=done_bytes,
                                total_bytes=total_bytes,
                                fraction=(done_bytes / total_bytes) if total_bytes > 0 else -1.0,
                                speed_mb_s=round(speed_mbs, 2),
                                eta_sec=eta,
                                item_unit="MB",
                                current_file=archive_filename,
                            )
                os.replace(part_path, final_path)
                return final_path
        except HTTPError as exc:
            if exc.code == 416 and resume_offset > 0 and attempt == 0:
                resume_offset = 0
                try:
                    os.unlink(part_path)
                except OSError:
                    pass
                continue
            raise MacLanError(_describe_net_error(exc, archive_url))
        except (URLError, OSError, http.client.HTTPException) as exc:
            raise MacLanError(_describe_net_error(exc, archive_url))

    raise MacLanError(f"下载失败：{archive_url}")


# ---------------------------------------------------------------------------
# Subcommand Implementations
# ---------------------------------------------------------------------------

def op_mac_status(install_dir: str = "", app_name: str = "") -> dict[str, Any]:
    inst_dir = _resolve_install_dir(install_dir)
    installed_apps = _scan_installed_apps(inst_dir)
    primary = None
    if app_name:
        clean = _sanitize_bundle_name(app_name)
        primary = next((it for it in installed_apps if it["app_name"] == clean), None)
    if primary is None and installed_apps:
        primary = installed_apps[0]

    installed = primary is not None
    app_path = primary["path"] if primary else ""
    local_manifest = primary["manifest"] if primary else None
    running_pids = primary["running_pids"] if primary else []
    bundle_id = primary["bundle_id"] if primary else ""
    bundle_name = primary["bundle_name"] if primary else ""

    lan_info = detect_lan_ips()
    player_log = find_latest_mac_player_log(bundle_id=bundle_id, bundle_name=bundle_name)

    return {
        "success": True,
        "install_dir": inst_dir,
        "installed_app_path": app_path,
        "app_path": app_path,
        "app_name": (local_manifest or {}).get("app_name", ""),
        "installed": installed,
        "running": any(it["running"] for it in installed_apps),
        "running_pids": running_pids,
        "local_manifest": local_manifest,
        "installed_at": (primary or {}).get("installed_at", ""),
        "source_url": (primary or {}).get("source_url", ""),
        "installed_apps": installed_apps,
        "lan_ips": lan_info.get("ips", []),
        "player_log_path": player_log,
    }


def op_mac_pull(
    url: str,
    install_dir: str = "",
    force: bool = False,
    emitter: Any = None,
    cancel_evt: Optional[threading.Event] = None,
) -> dict[str, Any]:
    inst_dir = _resolve_install_dir(install_dir)
    os.makedirs(inst_dir, exist_ok=True)
    if emitter:
        emitter.emit("state", phase="running")
        emitter.log("INFO", f"正在检查远端清单：{url}")

    inspected = op_mac_inspect(url, cancel_evt=cancel_evt)
    manifest = inspected["manifest"]
    archive_url = inspected["archive_url"]
    archive_file = manifest["archive"]
    expected_sha = manifest.get("sha256", "").lower()
    expected_size = int(manifest.get("size") or 0)
    direct_archive = bool(inspected.get("direct_archive"))
    etag = str(inspected.get("etag") or "")

    # Check skip if matching SHA-256 already installed in any slot
    if not force and expected_sha:
        for it in _scan_installed_apps(inst_dir):
            local_m = it.get("manifest") or {}
            if str(local_m.get("sha256") or "").lower() == expected_sha:
                app_path = it["path"]
                msg = f"本地 {it['package_name']} 已存在（v{manifest['version']}，SHA-256 一致）"
                if emitter:
                    emitter.log("OK", msg)
                    emitter.emit("progress", stage="已是最新", fraction=1.0, item_unit="文件")
                    emitter.emit("result", success=True, message=msg, app_path=app_path, version=manifest["version"])
                return {"success": True, "skipped": True, "app_path": app_path, "manifest": manifest, "message": msg}

    staging_dir = os.path.join(inst_dir, STAGING_DIR_NAME)
    if emitter:
        size_str = _format_size(expected_size) if expected_size > 0 else "未知大小"
        emitter.log("INFO", f"开始拉取 {archive_file}（{size_str}）← {archive_url}")

    archive_path = _download_archive_with_resume(
        archive_url=archive_url,
        staging_dir=staging_dir,
        archive_filename=archive_file,
        expected_size=expected_size,
        expected_sha256=expected_sha,
        etag=etag,
        emitter=emitter,
        cancel_evt=cancel_evt,
    )

    # Size check
    actual_size = os.path.getsize(archive_path)
    if expected_size > 0 and actual_size != expected_size:
        try:
            os.unlink(archive_path)
        except OSError:
            pass
        raise MacLanError(f"归档大小校验失败：期望 {expected_size} 字节，实际 {actual_size} 字节")

    # SHA-256 check BEFORE extraction or modifying existing .app
    actual_sha = _sha256_file(archive_path, cancel_evt=cancel_evt, emitter=emitter)
    if expected_sha and actual_sha != expected_sha:
        for p in (archive_path, os.path.join(staging_dir, "download.meta.json")):
            try:
                if os.path.exists(p):
                    os.unlink(p)
            except OSError:
                pass
        raise MacLanError(f"SHA-256 校验失败：期望 {expected_sha[:12]}…，实际 {actual_sha[:12]}…（已保护现有版本不被覆盖）")
    manifest["sha256"] = expected_sha or actual_sha
    manifest["size"] = actual_size
    if emitter:
        emitter.log("OK", f"SHA-256 校验通过：{manifest['sha256'][:16]}…")

    # Extract safely into staging/extract
    extract_dir = os.path.join(staging_dir, "extract")
    if os.path.exists(extract_dir):
        shutil.rmtree(extract_dir)
    os.makedirs(extract_dir, exist_ok=True)

    arc_low = archive_file.lower()
    if arc_low.endswith(".tar.gz") or arc_low.endswith(".tgz"):
        _extract_tar_gz_safe(archive_path, extract_dir, emitter=emitter, cancel_evt=cancel_evt)
    elif arc_low.endswith(".zip"):
        _extract_zip_safe(archive_path, extract_dir, emitter=emitter, cancel_evt=cancel_evt)
    else:
        raise MacLanError(f"不支持的归档格式：{archive_file}（仅支持 .tar.gz / .tgz / .zip）")

    preferred = "" if direct_archive else manifest["app_name"]
    staged_app = _locate_extracted_app(extract_dir, preferred_name=preferred)
    app_info = inspect_app_bundle(staged_app)
    final_app_name = app_info["app_name"] if direct_archive else manifest["app_name"]
    final_app_name = _sanitize_bundle_name(final_app_name)
    manifest["app_name"] = final_app_name
    manifest["bundle_name"] = app_info["bundle_name"]
    manifest["bundle_id"] = app_info["bundle_id"]
    if direct_archive or not manifest.get("version"):
        manifest["version"] = app_info["version"]
    manifest["executable"] = manifest.get("executable") or app_info["executable"]

    _ensure_executable_bits(staged_app, manifest_exec=manifest.get("executable", ""))
    _clear_quarantine(staged_app)
    if emitter:
        emitter.log("INFO", "已设置 Contents/MacOS 可执行权限并移除 com.apple.quarantine")

    pkg_slot = str(manifest.get("package_name") or "").strip()
    if not pkg_slot:
        c_val = str(manifest.get("cl") or "").strip()
        b_val = str(manifest.get("build_timestamp") or "").strip()
        pkg_slot = format_xyy_package_name(c_val, b_val) if (c_val and b_val) else f"{os.path.splitext(final_app_name)[0]}_v{manifest['version']}"
    slot_name = _sanitize_slot_name(pkg_slot, fallback=os.path.splitext(final_app_name)[0])
    slot_dir = os.path.join(inst_dir, slot_name)
    os.makedirs(slot_dir, exist_ok=True)
    target_app = os.path.join(slot_dir, final_app_name)
    running_pids = list_running_mac_app_pids(target_app)
    if running_pids:
        raise MacLanError(f"{slot_name}/{final_app_name} 正在运行中（PID {running_pids}），请先强杀后再覆盖安装")

    # Atomic swap with backup/restore inside slot_dir
    backup_app = os.path.join(staging_dir, "backup.app")
    if os.path.lexists(backup_app):
        shutil.rmtree(backup_app, ignore_errors=True)
    had_existing = os.path.lexists(target_app)
    if had_existing:
        os.replace(target_app, backup_app)
    try:
        os.replace(staged_app, target_app)
    except Exception:
        if had_existing and os.path.lexists(backup_app) and not os.path.lexists(target_app):
            try:
                os.replace(backup_app, target_app)
            except OSError:
                pass
        raise

    now_iso = _fmt_iso_local()
    _save_local_app_state(
        slot_dir,
        {
            "app_name": final_app_name,
            "app_path": target_app,
            "source_url": url,
            "resolved_url": inspected.get("resolved_url", url),
            "installed_at": now_iso,
            "sha256": manifest["sha256"],
            "manifest": manifest,
        },
    )
    _update_global_mac_state(inst_dir, target_app)
    shutil.rmtree(staging_dir, ignore_errors=True)

    msg = f"已安装 {final_app_name}（v{manifest['version']}，{_format_size(actual_size)}）"
    if emitter:
        emitter.log("OK", msg)
        emitter.emit("progress", stage="安装完成", fraction=1.0, item_unit="文件", current_file=final_app_name)
        emitter.emit("result", success=True, message=msg, app_path=target_app, version=manifest["version"])
    return {
        "success": True,
        "skipped": False,
        "app_path": target_app,
        "manifest": manifest,
        "message": msg,
    }


def _dir_size_bytes(root_dir: str) -> int:
    total = 0
    for cur, _, files in os.walk(root_dir, followlinks=False):
        for fn in files:
            fp = os.path.join(cur, fn)
            if os.path.islink(fp):
                continue
            try:
                total += os.path.getsize(fp)
            except OSError:
                pass
    return total


def _copy_app_with_progress(
    src_app: str,
    dst_app: str,
    total_bytes: int,
    emitter: Optional[Any] = None,
    cancel_evt: Optional[threading.Event] = None,
) -> int:
    """Copy .app bundle preserving symlinks & permissions while streaming byte progress."""
    copied_bytes = 0
    last_emit = 0.0
    src_root = os.path.abspath(src_app)

    for cur, dirs, files in os.walk(src_root, followlinks=False):
        if cancel_evt is not None and cancel_evt.is_set():
            raise MacLanError("已取消本地部署任务")
        rel_dir = os.path.relpath(cur, src_root)
        target_dir = dst_app if rel_dir == "." else os.path.join(dst_app, rel_dir)
        os.makedirs(target_dir, exist_ok=True)
        try:
            shutil.copystat(cur, target_dir, follow_symlinks=False)
        except OSError:
            pass

        # Handle symlinked subdirectories without descending
        keep_dirs: list[str] = []
        for d in dirs:
            src_d = os.path.join(cur, d)
            dst_d = os.path.join(target_dir, d)
            if os.path.islink(src_d):
                if os.path.lexists(dst_d):
                    os.unlink(dst_d)
                os.symlink(os.readlink(src_d), dst_d)
            else:
                keep_dirs.append(d)
        dirs[:] = keep_dirs

        for fn in files:
            if cancel_evt is not None and cancel_evt.is_set():
                raise MacLanError("已取消本地部署任务")
            src_f = os.path.join(cur, fn)
            dst_f = os.path.join(target_dir, fn)
            if os.path.islink(src_f):
                if os.path.lexists(dst_f):
                    os.unlink(dst_f)
                os.symlink(os.readlink(src_f), dst_f)
                continue
            shutil.copy2(src_f, dst_f, follow_symlinks=False)
            try:
                copied_bytes += os.path.getsize(src_f)
            except OSError:
                pass
            now = time.monotonic()
            if emitter and total_bytes > 0 and (now - last_emit >= 0.25):
                last_emit = now
                frac = min(0.95, 0.05 + 0.90 * (copied_bytes / float(total_bytes)))
                rel_file = fn if rel_dir == "." else os.path.join(rel_dir, fn)
                emitter.emit(
                    "progress",
                    stage="复制应用包",
                    done=copied_bytes,
                    total=total_bytes,
                    fraction=round(frac, 4),
                    item_unit="B",
                    current_file=rel_file,
                )
    return copied_bytes


def op_mac_install_local(
    source_app: str,
    install_dir: str = "",
    cl: str = "",
    build_timestamp: str = "",
    package_name: str = "",
    emitter: Optional[Any] = None,
    cancel_evt: Optional[threading.Event] = None,
) -> dict[str, Any]:
    src_app = os.path.abspath(os.path.expanduser((source_app or "").strip()))
    if not src_app or not os.path.isdir(src_app) or not src_app.endswith(".app"):
        raise MacLanError(f"无效的源应用包路径：{source_app}")

    app_info = inspect_app_bundle(src_app)
    inst_dir = _resolve_install_dir(install_dir)
    os.makedirs(inst_dir, exist_ok=True)

    final_app_name = _sanitize_bundle_name(app_info["app_name"])

    # Resolve package metadata from arguments / sidecar / build_metadata.json
    cl_val = str(cl or "").strip()
    bts_val = str(build_timestamp or "").strip()
    pkg_val = str(package_name or "").strip()
    sidecar = read_build_meta_sidecar(src_app)
    cl_val = cl_val or sidecar.get("cl", "")
    bts_val = bts_val or sidecar.get("build_timestamp", "")
    pkg_val = pkg_val or sidecar.get("package_name", "")

    parent_meta_path = os.path.join(os.path.dirname(src_app), "build_metadata.json")
    if os.path.isfile(parent_meta_path):
        try:
            with open(parent_meta_path, "r", encoding="utf-8", errors="replace") as f:
                pm = json.load(f)
            if isinstance(pm, dict):
                if not cl_val and pm.get("cl") not in (None, ""):
                    cl_val = str(pm["cl"]).strip()
                if not bts_val and pm.get("build_timestamp"):
                    bts_val = str(pm["build_timestamp"]).strip()
                if not pkg_val and pm.get("package_name"):
                    pkg_val = str(pm["package_name"]).strip()
        except Exception:
            pass

    if not pkg_val:
        p_cl, p_ts = parse_xyy_package_name(os.path.basename(os.path.dirname(src_app)))
        if p_cl:
            cl_val = cl_val or p_cl
        if p_ts:
            bts_val = bts_val or p_ts
        if cl_val and bts_val:
            pkg_val = format_xyy_package_name(cl_val, bts_val)
    if not pkg_val:
        pkg_val = os.path.splitext(final_app_name)[0]

    slot_name = _sanitize_slot_name(pkg_val, fallback=os.path.splitext(final_app_name)[0])
    slot_dir = os.path.join(inst_dir, slot_name)
    os.makedirs(slot_dir, exist_ok=True)
    target_app = os.path.join(slot_dir, final_app_name)
    if os.path.realpath(src_app) == os.path.realpath(target_app):
        raise MacLanError("源应用包已在目标安装目录中，无需重复部署")

    running_pids = list_running_mac_app_pids(target_app)
    if running_pids:
        raise MacLanError(f"{slot_name}/{final_app_name} 正在运行中（PID {running_pids}），请先到「Mac 原生 (.app)」停止后再部署")

    staging_dir = os.path.join(inst_dir, f".xyy_mac_local_staging_{os.getpid()}")
    if os.path.lexists(staging_dir):
        shutil.rmtree(staging_dir, ignore_errors=True)
    os.makedirs(staging_dir, exist_ok=True)
    staged_app = os.path.join(staging_dir, final_app_name)

    try:
        total_bytes = _dir_size_bytes(src_app)
        same_fs = False
        try:
            same_fs = os.stat(src_app).st_dev == os.stat(staging_dir).st_dev
        except OSError:
            same_fs = False

        if emitter:
            emitter.emit(
                "progress",
                stage="准备部署",
                done=0,
                total=total_bytes,
                fraction=0.04,
                item_unit="B",
                current_file=final_app_name,
            )
            mode_desc = "APFS 同卷零拷贝独立克隆" if same_fs else "跨盘实体复制"
            emitter.log("INFO", f"▶ 部署到 Mac 原生目录（{mode_desc}，{_format_size(total_bytes)}）：{src_app} -> {target_app}")

        cloned_ok = False
        if same_fs:
            proc = subprocess.run(
                ["/bin/cp", "-c", "-R", src_app, staged_app],
                capture_output=True,
                text=True,
                check=False,
            )
            if proc.returncode == 0 and os.path.isdir(staged_app):
                cloned_ok = True
            else:
                shutil.rmtree(staged_app, ignore_errors=True)
                if emitter:
                    emitter.log("WARN", "APFS CoW 克隆未生效，自动回退流式复制")

        if not cloned_ok:
            _copy_app_with_progress(
                src_app,
                staged_app,
                total_bytes=total_bytes,
                emitter=emitter,
                cancel_evt=cancel_evt,
            )

        _ensure_executable_bits(staged_app, manifest_exec=app_info.get("executable", ""))
        _clear_quarantine(staged_app)

        backup_app = os.path.join(staging_dir, "backup.app")
        if os.path.lexists(backup_app):
            shutil.rmtree(backup_app, ignore_errors=True)
        had_existing = os.path.lexists(target_app)
        if had_existing:
            os.replace(target_app, backup_app)
        try:
            os.replace(staged_app, target_app)
        except Exception:
            if had_existing and os.path.lexists(backup_app) and not os.path.lexists(target_app):
                try:
                    os.replace(backup_app, target_app)
                except OSError:
                    pass
            raise

        now_iso = _fmt_iso_local()
        manifest = {
            "schema": 1,
            "platform": "macos",
            "app_name": final_app_name,
            "bundle_name": app_info["bundle_name"],
            "bundle_id": app_info["bundle_id"],
            "version": app_info["version"],
            "short_version": app_info["short_version"],
            "bundle_version": app_info["bundle_version"],
            "timestamp": now_iso,
            "package_name": pkg_val,
            "cl": cl_val,
            "build_timestamp": bts_val,
            "archive": "",
            "archive_format": "local",
            "size": total_bytes,
            "sha256": "",
            "executable": app_info["executable"],
            "note": f"来自本机本地构建 ({os.path.basename(os.path.dirname(src_app))})",
        }
        _save_local_app_state(
            slot_dir,
            {
                "app_name": final_app_name,
                "app_path": target_app,
                "source_url": "local_build",
                "resolved_url": src_app,
                "installed_at": now_iso,
                "sha256": "",
                "manifest": manifest,
            },
        )
        _update_global_mac_state(inst_dir, target_app)
    finally:
        shutil.rmtree(staging_dir, ignore_errors=True)

    msg = f"已部署 {pkg_val} 到 Mac 原生目录：{target_app}"
    if emitter:
        emitter.log("OK", msg)
        emitter.emit("progress", stage="部署完成", fraction=1.0, item_unit="文件", current_file=final_app_name)
        emitter.emit("result", success=True, message=msg, app_path=target_app, package_name=pkg_val, cl=cl_val)
    return {
        "success": True,
        "app_path": target_app,
        "install_dir": inst_dir,
        "package_name": pkg_val,
        "cl": cl_val,
        "manifest": manifest,
        "message": msg,
    }


def _resolve_target_app_path(app_path: str = "", install_dir: str = "") -> str:
    raw = (app_path or "").strip()
    if raw:
        expanded = os.path.abspath(os.path.expanduser(raw))
        if not os.path.isdir(expanded):
            raise MacLanError(f"未找到指定的 .app：{expanded}")
        return expanded
    inst_dir = _resolve_install_dir(install_dir)
    found = _find_installed_app(inst_dir)
    if not found:
        raise MacLanError(f"目录 {inst_dir} 下尚未安装任何 .app，请先拉取打包版")
    return found


def op_mac_launch(
    app_path: str = "",
    install_dir: str = "",
    extra_args: str = "",
    emitter: Any = None,
) -> dict[str, Any]:
    target = _resolve_target_app_path(app_path=app_path, install_dir=install_dir)
    info = inspect_app_bundle(target)
    _ensure_executable_bits(target, manifest_exec=info.get("executable", ""))
    _clear_quarantine(target)

    # 关闭苹果 Metal 运行时调试/校验层，避免已有历史包在 Metal 驱动层产生额外 CPU/GPU 校验开销
    cmd = [
        "/usr/bin/open",
        "-n",
        "--env",
        "MTL_DEBUG_LAYER=0",
        "--env",
        "MTL_SHADER_VALIDATION=0",
        target,
    ]
    extra = (extra_args or "").strip()
    extra_tokens = shlex.split(extra) if extra else []
    if extra_tokens:
        # 同步反写 Unity macOS Player 偏好 plist，使窗口模式与分辨率在直接双击启动时也能持久化生效
        bundle_id = str(info.get("bundle_id") or "").strip()
        if bundle_id:
            pref_pairs: list[tuple[str, int]] = []
            for idx, tok in enumerate(extra_tokens):
                if idx + 1 >= len(extra_tokens):
                    break
                nxt = extra_tokens[idx + 1]
                if tok == "-screen-fullscreen" and nxt in ("0", "1"):
                    # Unity FullScreenMode: 1 = FullScreenWindow, 3 = Windowed
                    pref_pairs.append(("Screenmanager Fullscreen mode", 1 if nxt == "1" else 3))
                    pref_pairs.append(("Screenmanager Is Fullscreen mode", 1 if nxt == "1" else 0))
                elif tok == "-screen-width" and nxt.isdigit():
                    pref_pairs.append(("Screenmanager Resolution Width", int(nxt)))
                elif tok == "-screen-height" and nxt.isdigit():
                    pref_pairs.append(("Screenmanager Resolution Height", int(nxt)))
            for key, val in pref_pairs:
                subprocess.run(
                    ["/usr/bin/defaults", "write", bundle_id, key, "-int", str(val)],
                    capture_output=True,
                    check=False,
                )
        cmd.append("--args")
        cmd.extend(extra_tokens)

    if emitter:
        emitter.emit("state", phase="running")
        emitter.log("INFO", f"正在启动原生 Mac 应用：{target}")

    proc = subprocess.run(cmd, capture_output=True, text=True, check=False)
    if proc.returncode != 0:
        err = proc.stderr.strip() or proc.stdout.strip() or f"open 退出码 {proc.returncode}"
        raise MacLanError(f"启动 {info['app_name']} 失败：{err}")

    time.sleep(0.35)
    pids = list_running_mac_app_pids(target)
    msg = f"已启动 {info['app_name']}" + (f"（PID {pids}）" if pids else "")
    if emitter:
        emitter.log("OK", msg)
        emitter.emit("result", success=True, message=msg, app_path=target, version=info["version"])
    return {"success": True, "app_path": target, "running_pids": pids, "message": msg}


def op_mac_kill(app_path: str = "", install_dir: str = "") -> dict[str, Any]:
    try:
        target = _resolve_target_app_path(app_path=app_path, install_dir=install_dir)
    except MacLanError:
        return {"success": True, "killed": 0, "message": "未找到已安装的 Mac 应用，无需终止"}
    pids = list_running_mac_app_pids(target)
    if not pids:
        return {"success": True, "killed": 0, "message": "当前没有正在运行的 Mac 打包版进程"}
    for pid in pids:
        try:
            os.kill(pid, 15)  # SIGTERM
        except OSError:
            pass
    deadline = time.monotonic() + 0.6
    while time.monotonic() < deadline:
        if not list_running_mac_app_pids(target):
            break
        time.sleep(0.1)
    survivors = list_running_mac_app_pids(target)
    for pid in survivors:
        try:
            os.kill(pid, 9)  # SIGKILL
        except OSError:
            pass
    return {"success": True, "killed": len(pids), "message": f"已终止 {len(pids)} 个 Mac 应用进程"}


def op_mac_purge(app_path: str = "", install_dir: str = "") -> dict[str, Any]:
    inst_dir = _resolve_install_dir(install_dir)
    target = ""
    if app_path:
        target = os.path.abspath(os.path.expanduser(app_path))
    else:
        target = _find_installed_app(inst_dir)

    if target and list_running_mac_app_pids(target):
        raise MacLanError("目标 .app 正在运行中，请先强杀再删除")

    removed: list[str] = []
    if target and os.path.lexists(target):
        parent_dir = os.path.dirname(target)
        # If stored inside a versioned slot subdir under inst_dir, remove the whole slot dir cleanly
        if os.path.realpath(os.path.dirname(parent_dir)) == os.path.realpath(inst_dir):
            shutil.rmtree(parent_dir)
            removed.append(os.path.basename(parent_dir))
        else:
            shutil.rmtree(target)
            removed.append(os.path.basename(target))
            for meta_name in (LOCAL_APP_STATE_NAME, STAGING_DIR_NAME):
                p = os.path.join(inst_dir, meta_name)
                if os.path.isdir(p):
                    shutil.rmtree(p, ignore_errors=True)
                    removed.append(meta_name)
                elif os.path.isfile(p):
                    try:
                        os.unlink(p)
                        removed.append(meta_name)
                    except OSError:
                        pass
    return {
        "success": True,
        "message": f"已删除：{', '.join(removed)}" if removed else "目录已为空，无需清理",
    }


def op_mac_player_log(install_dir: str = "", app_path: str = "", tail_lines: int = 150) -> dict[str, Any]:
    bundle_id = ""
    bundle_name = ""
    try:
        target = _resolve_target_app_path(app_path=app_path, install_dir=install_dir)
        info = inspect_app_bundle(target)
        bundle_id = info.get("bundle_id", "")
        bundle_name = info.get("bundle_name", "")
    except MacLanError:
        pass
    path = find_latest_mac_player_log(bundle_id=bundle_id, bundle_name=bundle_name)
    if not path or not os.path.isfile(path):
        return {"success": True, "path": "", "content": "（本机暂未找到 Mac 版 Unity Player.log，请先启动一次游戏）"}
    with open(path, "r", encoding="utf-8", errors="replace") as f:
        lines = f.readlines()
    return {"success": True, "path": path, "content": "".join(lines[-tail_lines:])}


# ---------------------------------------------------------------------------
# Built-in LAN Host Packager & Range-Capable HTTP/1.1 Server (`mac-serve`)
# ---------------------------------------------------------------------------

def _compute_app_fingerprint(app_path: str) -> str:
    h = hashlib.sha256()
    file_count = 0
    total_size = 0
    max_mtime_ns = 0
    for root, dirs, files in os.walk(app_path, topdown=True, followlinks=False):
        dirs.sort()
        files.sort()
        # Do not recurse into symlinked directories
        real_dirs: list[str] = []
        for d in dirs:
            dp = os.path.join(root, d)
            if os.path.islink(dp):
                file_count += 1
                h.update(f"L:{os.path.relpath(dp, app_path)}->{os.readlink(dp)}\n".encode("utf-8", errors="replace"))
            else:
                real_dirs.append(d)
        dirs[:] = real_dirs
        for fn in files:
            fp = os.path.join(root, fn)
            rel = os.path.relpath(fp, app_path)
            st = os.lstat(fp)
            file_count += 1
            if st.st_mtime_ns > max_mtime_ns:
                max_mtime_ns = st.st_mtime_ns
            if stat.S_ISLNK(st.st_mode):
                h.update(f"L:{rel}->{os.readlink(fp)}\n".encode("utf-8", errors="replace"))
            else:
                total_size += st.st_size
                if fn == "Info.plist" or rel.startswith("Contents/MacOS/"):
                    h.update(f"F:{rel}:{st.st_size}:{st.st_mtime_ns}:{stat.S_IMODE(st.st_mode)}\n".encode("utf-8"))
    h.update(f"SUMMARY:{file_count}:{total_size}:{max_mtime_ns}".encode("utf-8"))
    return h.hexdigest()


def _package_app_for_lan_host(
    app_path: str,
    share_dir: str,
    force_repack: bool = False,
    cl: str = "",
    build_timestamp: str = "",
    package_name: str = "",
    emitter: Any = None,
    cancel_evt: Optional[threading.Event] = None,
) -> tuple[dict[str, Any], str]:
    info = inspect_app_bundle(app_path)
    os.makedirs(share_dir, exist_ok=True)
    fp_path = os.path.join(share_dir, ".pack_fingerprint.json")
    manifest_path = os.path.join(share_dir, "manifest.json")
    fingerprint = _compute_app_fingerprint(app_path)

    sidecar = read_build_meta_sidecar(app_path)
    resolved_cl = str(cl or "").strip() or sidecar["cl"]
    resolved_bts = str(build_timestamp or "").strip() or sidecar["build_timestamp"]
    resolved_pkg = str(package_name or "").strip() or sidecar["package_name"]
    if resolved_pkg and (not resolved_cl or not resolved_bts):
        p_cl, p_ts = parse_xyy_package_name(resolved_pkg)
        resolved_cl = resolved_cl or p_cl
        resolved_bts = resolved_bts or p_ts
    if resolved_cl and not resolved_bts:
        resolved_bts = datetime.now().strftime("%Y%m%d_%H%M")
    if resolved_cl and resolved_bts and not resolved_pkg:
        resolved_pkg = format_xyy_package_name(resolved_cl, resolved_bts)

    if not force_repack and os.path.isfile(fp_path) and os.path.isfile(manifest_path):
        try:
            with open(fp_path, "r", encoding="utf-8") as f:
                fp_data = json.load(f)
            with open(manifest_path, "r", encoding="utf-8") as f:
                cached_manifest = json.load(f)
            cached_arc = os.path.join(share_dir, str(cached_manifest.get("archive") or ""))
            meta_match = (
                str(fp_data.get("package_name") or "") == resolved_pkg
                and str(fp_data.get("cl") or "") == resolved_cl
                and str(fp_data.get("build_timestamp") or "") == resolved_bts
            )
            if fp_data.get("fingerprint") == fingerprint and meta_match and os.path.isfile(cached_arc):
                if emitter:
                    emitter.log("OK", f"复用现有打包归档：{os.path.basename(cached_arc)}（{_format_size(os.path.getsize(cached_arc))}）")
                return cached_manifest, cached_arc
        except Exception:
            pass

    safe_ver = re.sub(r"[^A-Za-z0-9._-]+", "_", info["version"]).strip("._") or "1.0.0"
    safe_stem = re.sub(r"[^A-Za-z0-9._-]+", "_", os.path.splitext(info["app_name"])[0]).strip("._") or "App"
    if resolved_pkg:
        safe_pkg = re.sub(r"[^A-Za-z0-9._-]+", "_", resolved_pkg).strip("._") or safe_stem
        archive_name = f"{safe_pkg}.tar.gz"
    else:
        archive_name = f"{safe_stem}-{safe_ver}.tar.gz"
    archive_path = os.path.join(share_dir, archive_name)
    tmp_archive = archive_path + ".tmp"

    # Collect items using followlinks=False so .framework symlinks are preserved cleanly
    entries: list[tuple[str, str, bool]] = []  # (disk_path, arcname, is_exec_candidate)
    app_base = info["app_name"]
    entries.append((app_path, app_base, False))
    for root, dirs, files in os.walk(app_path, topdown=True, followlinks=False):
        dirs.sort()
        files.sort()
        rel_root = os.path.relpath(root, app_path)
        arc_root = app_base if rel_root == "." else os.path.join(app_base, rel_root)

        real_dirs: list[str] = []
        for d in dirs:
            dp = os.path.join(root, d)
            arc = os.path.join(arc_root, d)
            entries.append((dp, arc, False))
            if not os.path.islink(dp):
                real_dirs.append(d)
        dirs[:] = real_dirs

        for fn in files:
            fp = os.path.join(root, fn)
            arc = os.path.join(arc_root, fn)
            is_macos_bin = (rel_root == os.path.join("Contents", "MacOS")) and not os.path.islink(fp)
            entries.append((fp, arc, is_macos_bin))

    total = max(1, len(entries))
    if emitter:
        emitter.log("INFO", f"正在打包 {info['app_name']}（共 {total} 项，保留符号链接与可执行权限）…")

    last_emit = 0.0
    with tarfile.open(tmp_archive, "w:gz", compresslevel=1) as tf:
        for idx, (disk_path, arcname, ensure_exec) in enumerate(entries, start=1):
            if cancel_evt and cancel_evt.is_set():
                raise MacLanCancelledError("已取消打包")

            def _tar_filter(ti: tarfile.TarInfo, _exec: bool = ensure_exec) -> tarfile.TarInfo:
                if _exec and ti.isreg():
                    ti.mode = (ti.mode & 0o777) | 0o755
                return ti

            tf.add(disk_path, arcname=arcname, recursive=False, filter=_tar_filter)
            now = time.monotonic()
            if emitter and (now - last_emit >= 0.12 or idx == total):
                last_emit = now
                emitter.emit(
                    "progress",
                    stage="打包 .app 为 .tar.gz",
                    done_files=idx,
                    total_files=total,
                    fraction=idx / total,
                    item_unit="文件",
                    current_file=arcname,
                )

    sha256 = _sha256_file(tmp_archive, cancel_evt=cancel_evt, emitter=emitter)
    size = os.path.getsize(tmp_archive)
    os.replace(tmp_archive, archive_path)

    # Remove stale archives in share_dir
    for existing in os.listdir(share_dir):
        if existing != archive_name and existing.endswith((".tar.gz", ".tgz", ".tmp")):
            try:
                os.unlink(os.path.join(share_dir, existing))
            except OSError:
                pass

    manifest = {
        "schema": 1,
        "platform": "macos",
        "app_name": info["app_name"],
        "bundle_name": info["bundle_name"],
        "bundle_id": info["bundle_id"],
        "version": info["version"],
        "short_version": info["short_version"],
        "bundle_version": info["bundle_version"],
        "timestamp": _fmt_iso_local(),
        "package_name": resolved_pkg,
        "cl": resolved_cl,
        "build_timestamp": resolved_bts,
        "archive": archive_name,
        "archive_format": "tar.gz",
        "size": size,
        "sha256": sha256,
        "executable": info["executable"],
        "note": "",
    }
    tmp_manifest = manifest_path + ".tmp"
    with open(tmp_manifest, "w", encoding="utf-8") as f:
        json.dump(manifest, f, ensure_ascii=False, indent=2)
    os.replace(tmp_manifest, manifest_path)

    with open(fp_path + ".tmp", "w", encoding="utf-8") as f:
        json.dump(
            {
                "fingerprint": fingerprint,
                "archive": archive_name,
                "package_name": resolved_pkg,
                "cl": resolved_cl,
                "build_timestamp": resolved_bts,
                "updated_at": _fmt_iso_local(),
            },
            f,
        )
    os.replace(fp_path + ".tmp", fp_path)

    if emitter:
        emitter.log("OK", f"打包完成：{archive_name}（{_format_size(size)} · SHA-256 {sha256[:12]}…）")
    return manifest, archive_path


class _RangeLanServer(ThreadingHTTPServer):
    allow_reuse_address = True
    daemon_threads = True


def _parse_single_byte_range(range_header: str, file_size: int) -> Optional[tuple[int, int]]:
    """
    Parse RFC 9110 single byte range header.
    Returns (start, end) inclusive, or None if invalid/unsatisfiable.
    """
    raw = (range_header or "").strip()
    if not raw.lower().startswith("bytes="):
        return None
    spec = raw[6:].strip()
    if "," in spec or "-" not in spec:
        return None
    left, right = spec.split("-", 1)
    left = left.strip()
    right = right.strip()
    if file_size <= 0:
        return None
    if left == "":
        # Suffix range: -N
        if not right.isdigit():
            return None
        suffix = int(right)
        if suffix <= 0:
            return None
        start = max(0, file_size - suffix)
        end = file_size - 1
        return (start, end)
    if not left.isdigit():
        return None
    start = int(left)
    if start >= file_size:
        return None
    if right == "":
        return (start, file_size - 1)
    if not right.isdigit():
        return None
    end = int(right)
    if end < start:
        return None
    return (start, min(end, file_size - 1))


def op_mac_serve(
    app_path: str,
    port: int = DEFAULT_PORT,
    host: str = "0.0.0.0",
    share_dir: str = "",
    force_repack: bool = False,
    cl: str = "",
    build_timestamp: str = "",
    package_name: str = "",
    emitter: Any = None,
    cancel_evt: Optional[threading.Event] = None,
) -> dict[str, Any]:
    if not app_path:
        raise MacLanError("请先选择要分享的本地 .app 包路径")
    abs_app = os.path.abspath(os.path.expanduser(app_path))
    if not os.path.isdir(abs_app):
        raise MacLanError(f"未找到本地 .app：{abs_app}")
    info = inspect_app_bundle(abs_app)

    if not share_dir:
        key_src = info.get("bundle_id") or abs_app
        key_hash = hashlib.sha1(key_src.encode("utf-8")).hexdigest()[:12]
        share_dir_resolved = os.path.join(LAN_HOST_CACHE_ROOT, key_hash)
    else:
        share_dir_resolved = os.path.abspath(os.path.expanduser(share_dir))

    if emitter:
        emitter.emit("state", phase="running")

    manifest, archive_path = _package_app_for_lan_host(
        app_path=abs_app,
        share_dir=share_dir_resolved,
        force_repack=force_repack,
        cl=cl,
        build_timestamp=build_timestamp,
        package_name=package_name,
        emitter=emitter,
        cancel_evt=cancel_evt,
    )
    archive_name = manifest["archive"]
    archive_size = os.path.getsize(archive_path)
    manifest_bytes = json.dumps(manifest, ensure_ascii=False, indent=2).encode("utf-8")
    etag_val = f"\"{manifest['sha256'][:16]}\""

    class _Handler(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def log_message(self, format: str, *args: Any) -> None:
            if emitter:
                msg = format % args
                emitter.log("INFO", f"[HTTP {self.client_address[0]}] {msg}")

        def _send_bytes(self, status: int, body: bytes, content_type: str, head_only: bool = False) -> None:
            self.send_response(status)
            self.send_header("Content-Type", content_type)
            self.send_header("Content-Length", str(len(body)))
            self.send_header("Cache-Control", "no-store")
            self.send_header("Connection", "close")
            self.end_headers()
            if not head_only and body:
                self.wfile.write(body)

        def _serve_archive(self, head_only: bool = False) -> None:
            range_hdr = self.headers.get("Range")
            if range_hdr:
                parsed = _parse_single_byte_range(range_hdr, archive_size)
                if parsed is None:
                    self.send_response(416)
                    self.send_header("Content-Range", f"bytes */{archive_size}")
                    self.send_header("Content-Length", "0")
                    self.send_header("Accept-Ranges", "bytes")
                    self.send_header("Connection", "close")
                    self.end_headers()
                    return
                start, end = parsed
                length = end - start + 1
                self.send_response(206)
                self.send_header("Content-Type", "application/gzip")
                self.send_header("Accept-Ranges", "bytes")
                self.send_header("Content-Range", f"bytes {start}-{end}/{archive_size}")
                self.send_header("Content-Length", str(length))
                self.send_header("ETag", etag_val)
                self.send_header("Connection", "close")
                self.end_headers()
                if head_only:
                    return
                try:
                    with open(archive_path, "rb") as f:
                        f.seek(start)
                        remaining = length
                        while remaining > 0:
                            if cancel_evt and cancel_evt.is_set():
                                break
                            buf = f.read(min(CHUNK_SIZE, remaining))
                            if not buf:
                                break
                            self.wfile.write(buf)
                            remaining -= len(buf)
                except (BrokenPipeError, ConnectionResetError):
                    pass
                return

            self.send_response(200)
            self.send_header("Content-Type", "application/gzip")
            self.send_header("Accept-Ranges", "bytes")
            self.send_header("Content-Length", str(archive_size))
            self.send_header("Content-Disposition", f'attachment; filename="{archive_name}"')
            self.send_header("ETag", etag_val)
            self.send_header("Connection", "close")
            self.end_headers()
            if head_only:
                return
            try:
                with open(archive_path, "rb") as f:
                    while True:
                        if cancel_evt and cancel_evt.is_set():
                            break
                        buf = f.read(CHUNK_SIZE)
                        if not buf:
                            break
                        self.wfile.write(buf)
            except (BrokenPipeError, ConnectionResetError):
                pass

        def do_HEAD(self) -> None:
            path = unquote(urlsplit(self.path).path)
            if path in ("/manifest.json", "/latest.json"):
                self._send_bytes(200, manifest_bytes, "application/json; charset=utf-8", head_only=True)
            elif path == f"/{archive_name}":
                self._serve_archive(head_only=True)
            elif path == "/":
                self._send_bytes(200, b"", "text/html; charset=utf-8", head_only=True)
            else:
                self._send_bytes(404, b"Not Found", "text/plain; charset=utf-8", head_only=True)

        def do_GET(self) -> None:
            path = unquote(urlsplit(self.path).path)
            if path in ("/manifest.json", "/latest.json"):
                self._send_bytes(200, manifest_bytes, "application/json; charset=utf-8", head_only=False)
                return
            if path == f"/{archive_name}":
                self._serve_archive(head_only=False)
                return
            if path == "/":
                esc_app = html.escape(manifest["app_name"])
                esc_ver = html.escape(manifest["version"])
                esc_arc = html.escape(archive_name)
                esc_sha = html.escape(manifest["sha256"])
                page = f"""<!doctype html>
<html><head><meta charset="utf-8"><title>{esc_app} - LAN Share</title>
<style>body{{font-family:-apple-system,sans-serif;max-width:680px;margin:40px auto;padding:0 16px;line-height:1.6}}code{{background:#f2f2f7;padding:2px 6px;border-radius:4px}}</style>
</head><body>
<h2>{esc_app} (v{esc_ver})</h2>
<p>Size: {_format_size(archive_size)} | SHA-256: <code>{esc_sha}</code></p>
<ul>
<li><a href="/manifest.json">/manifest.json</a></li>
<li><a href="/{esc_arc}">/{esc_arc}</a></li>
</ul>
</body></html>""".encode("utf-8")
                self._send_bytes(200, page, "text/html; charset=utf-8", head_only=False)
                return
            self._send_bytes(404, b"Not Found", "text/plain; charset=utf-8", head_only=False)

    try:
        httpd = _RangeLanServer((host, int(port)), _Handler)
    except OSError as exc:
        raise MacLanError(
            f"启动本地 HTTP 服务失败（{host}:{port}）：{exc}。"
            "请更换端口，或检查 macOS 本地网络与防火墙设置。"
        )

    actual_port = httpd.server_address[1]
    lan_info = detect_lan_ips()
    ips: list[str] = lan_info.get("ips") or []
    urls = [f"http://{ip}:{actual_port}/manifest.json" for ip in ips]
    if not urls:
        urls = [f"http://127.0.0.1:{actual_port}/manifest.json"]
    primary_host = ips[0] if ips else "127.0.0.1"
    archive_url = f"http://{primary_host}:{actual_port}/{archive_name}"
    manifest_url = f"http://{primary_host}:{actual_port}/manifest.json"

    # Watch stdin for "quit\n" / EOF so parent Swift app can stop cleanly
    if cancel_evt is not None:
        def _watch_stdin() -> None:
            try:
                while not cancel_evt.is_set():
                    line = sys.stdin.readline()
                    if not line or line.strip().lower() == "quit":
                        cancel_evt.set()
                        break
            except Exception:
                pass
        if not sys.stdin.isatty():
            t_in = threading.Thread(target=_watch_stdin, daemon=True)
            t_in.start()

    srv_thread = threading.Thread(target=httpd.serve_forever, kwargs={"poll_interval": 0.25}, daemon=True)
    srv_thread.start()

    if emitter:
        emitter.emit(
            "server_ready",
            port=actual_port,
            lan_ips=ips,
            urls=urls,
            manifest_url=manifest_url,
            archive_url=archive_url,
            app_path=abs_app,
            version=manifest["version"],
            manifest=manifest,
        )
        emitter.log("OK", f"内网 HTTP 分发服务已就绪：{urls[0]}")
    else:
        sys.stdout.write(
            json.dumps(
                {
                    "event": "server_ready",
                    "port": actual_port,
                    "lan_ips": ips,
                    "urls": urls,
                    "manifest_url": manifest_url,
                    "archive_url": archive_url,
                    "manifest": manifest,
                },
                ensure_ascii=False,
            )
            + "\n"
        )
        sys.stdout.flush()

    try:
        while srv_thread.is_alive():
            if cancel_evt and cancel_evt.is_set():
                break
            time.sleep(0.2)
    finally:
        httpd.shutdown()
        httpd.server_close()
        srv_thread.join(timeout=2.0)

    if emitter:
        emitter.log("WARN", "内网 HTTP 分发服务已停止")
        emitter.emit("result", success=True, message="内网 HTTP 分发服务已停止")
    return {"success": True, "port": actual_port, "urls": urls, "message": "内网 HTTP 分发服务已停止"}
