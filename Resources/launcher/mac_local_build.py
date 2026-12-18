#!/usr/bin/env python3
"""
Mac-local Unity incremental build controller, disk/cache inspector,
active-build-guarded cache cleaner, thermal profiler, and 5-phase log parser
for XYY_Mac_Helper.

Pure Python 3.9+ stdlib:
- Zero hardcoded personal paths, volume names, LAN IPs, or credentials (R5).
- Symlink-safe & containment-verified directory sizing and cache cleanup.
- Active-build detection via `Temp/UnityLockfile` (`lsof`) + `ps` process tree,
  enforcing lock guards against concurrent builds and destructive cache deletion.
- Thermal profiles:
  * `silent` ("静音能效核 (推荐)", default): `taskpolicy -b` + `renice +15`
  * `balanced` ("折中档"): main `taskpolicy -B -t 2 -l 3` + `renice +12`,
    children `taskpolicy -B -t 3 -l 4` + `renice +15`
  * `full_speed` ("满速"): unthrottled (`taskpolicy -B -t 0 -l 0` + `renice 0`)
- F14 package naming: `XYY_Mac_CL<cl>_<yyyyMMdd_HHmm>`.
"""
from __future__ import annotations

from datetime import datetime
import glob
import json
import os
import plistlib
import re
import shlex
import shutil
import signal
import subprocess
import sys
import threading
import time
from typing import Any, Optional

_SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))
if _SCRIPT_DIR not in sys.path:
    sys.path.insert(0, _SCRIPT_DIR)
_RESOURCES_DIR = os.path.dirname(_SCRIPT_DIR)
if _RESOURCES_DIR not in sys.path:
    sys.path.insert(0, _RESOURCES_DIR)

import mac_lan_dist
import p4_helper


APP_SUPPORT_DIR = os.path.expanduser("~/Library/Application Support/XYY_Mac_Helper")
LAUNCHER_STATE_DIR = os.path.join(APP_SUPPORT_DIR, "launcher")
LOCAL_BUILD_STATE_PATH = os.path.join(LAUNCHER_STATE_DIR, "local_build_state.json")

DEFAULT_UNITY_BINARY = "/Applications/Unity/Unity.app/Contents/MacOS/Unity"

THERMAL_LABELS = {
    "silent": "静音能效核 (推荐)",
    "balanced": "折中档",
    "full_speed": "满速",
}

_CS_DIAGNOSTIC_RE = re.compile(r"\.cs\(\d+,\d+\):|\b(?:warning|error)\s+CS\d+\b")
_STEP_COUNTER_RE = re.compile(r"^\s*\[\s*(\d+)\s*/\s*(\d+)\b")

PHASES = [
    ("asset_import", 1, "资产导入", 0.00, 0.25),
    ("hybridclr", 2, "HybridCLR", 0.25, 0.40),
    ("xasset_shader", 3, "xasset AB & Shader", 0.40, 0.65),
    ("il2cpp_clang", 4, "IL2CPP & Clang", 0.65, 0.92),
    ("archive", 5, "归档", 0.92, 1.00),
]
PHASE_META = {p[0]: p for p in PHASES}

CHILD_TOOL_KEYWORDS = (
    "UnityShaderCompiler",
    "Unity.ILPP.Runner",
    "il2cpp",
    "bee_backend",
    "clang++",
    "clang",
    "ld",
    "UnityPackageManager",
    "UnityAutoQuitter",
    "Unity",
)


class MacLocalBuildError(RuntimeError):
    pass


# ---------------------------------------------------------------------------
# Helpers & Normalization
# ---------------------------------------------------------------------------

def _fmt_iso_local() -> str:
    return datetime.now().astimezone().isoformat(timespec="seconds")


def normalize_thermal_profile(raw: str) -> str:
    val = (raw or "").strip().lower()
    if val in ("", "silent", "eco", "quiet", "low"):
        return "silent"
    if val in ("balanced", "mid", "medium"):
        return "balanced"
    if val in ("full_speed", "full", "max", "unthrottled"):
        return "full_speed"
    raise MacLocalBuildError(f"不支持的降噪档位：{raw}（可选 silent / balanced / full_speed）")


def _find_p4_binary() -> Optional[str]:
    cand = p4_helper.find_p4_binary()
    return cand if (cand and os.path.isfile(cand) and os.access(cand, os.X_OK)) else None


def _load_state() -> dict[str, Any]:
    if not os.path.isfile(LOCAL_BUILD_STATE_PATH):
        return {}
    try:
        with open(LOCAL_BUILD_STATE_PATH, "r", encoding="utf-8") as f:
            data = json.load(f)
        return data if isinstance(data, dict) else {}
    except Exception:
        return {}


def _save_state(data: dict[str, Any]) -> None:
    os.makedirs(LAUNCHER_STATE_DIR, exist_ok=True)
    tmp = LOCAL_BUILD_STATE_PATH + ".tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        json.dump(data, f, ensure_ascii=False, indent=2)
    os.replace(tmp, LOCAL_BUILD_STATE_PATH)


def resolve_build_workspace(build_workspace: str) -> tuple[str, str, bool]:
    """
    Normalize build_workspace whether caller passes <root> (containing client/unity)
    or <unity_dir> directly.
    Returns (build_root, unity_dir, workspace_valid).
    """
    raw = os.path.abspath(os.path.expanduser((build_workspace or "").strip()))
    if not raw:
        return ("", "", False)

    client_unity = os.path.join(raw, "client", "unity")
    if os.path.isdir(client_unity):
        build_root = raw
        unity_dir = client_unity
    elif (
        os.path.isdir(os.path.join(raw, "Assets"))
        or os.path.isdir(os.path.join(raw, "ProjectSettings"))
        or os.path.isdir(os.path.join(raw, "Library"))
        or os.path.isdir(os.path.join(raw, "Build"))
    ):
        unity_dir = raw
        norm_u = os.path.normpath(raw)
        parent1 = os.path.dirname(norm_u)
        if os.path.basename(norm_u) == "unity" and os.path.basename(parent1) == "client":
            build_root = os.path.dirname(parent1)
        else:
            build_root = norm_u
    else:
        build_root = raw
        unity_dir = client_unity if os.path.isdir(os.path.join(raw, "client")) else raw

    valid = os.path.isdir(unity_dir) and any(
        os.path.exists(os.path.join(unity_dir, sub))
        for sub in ("Assets", "ProjectSettings", "Library", "Build", "Logs")
    )
    return (build_root, unity_dir, valid)


def resolve_script_path(build_root: str, unity_dir: str, script_path: str = "") -> Optional[str]:
    explicit = (script_path or "").strip()
    if explicit:
        abs_s = os.path.abspath(os.path.expanduser(explicit))
        return abs_s if os.path.isfile(abs_s) else abs_s
    for cand in (
        os.path.join(os.path.dirname(os.path.abspath(__file__)), "run_osx_build.sh"),
        os.path.join(build_root, "scripts", "run_osx_build.sh"),
        os.path.join(unity_dir, "scripts", "run_osx_build.sh"),
        os.path.join(build_root, "run_osx_build.sh"),
    ):
        if cand and os.path.isfile(cand):
            return cand
    return None


def resolve_p4_cl(source_workspace: str) -> Optional[str]:
    src = (source_workspace or "").strip()
    if not src:
        return None
    abs_src = os.path.abspath(os.path.expanduser(src))
    if not os.path.isdir(abs_src):
        return None
    cfg = p4_helper.resolve_p4_config()
    p4_bin = cfg["binary"]
    if not p4_bin or not (os.path.isfile(p4_bin) and os.access(p4_bin, os.X_OK)):
        return None
    p4_env = p4_helper.build_p4_env(
        port=cfg["port"],
        user=cfg["user"],
        client=cfg["client"],
        password=cfg["password"],
        binary=p4_bin,
    )
    cmd = [p4_bin, "-d", abs_src] + p4_helper.global_p4_flags(cfg["port"], cfg["user"], cfg["client"]) + ["changes", "-m", "1", "...#have"]
    try:
        proc = subprocess.run(
            cmd,
            env=p4_env,
            capture_output=True,
            text=True,
            timeout=8,
            check=False,
        )
        if proc.returncode != 0 and cfg["password"] and p4_helper.is_p4_auth_error(proc.stderr + "\n" + proc.stdout):
            ok, _ = p4_helper.try_auto_login(
                binary=p4_bin,
                env=p4_env,
                port=cfg["port"],
                user=cfg["user"],
                password=cfg["password"],
                workspace=abs_src,
            )
            if ok:
                proc = subprocess.run(
                    cmd,
                    env=p4_env,
                    capture_output=True,
                    text=True,
                    timeout=8,
                    check=False,
                )
        if proc.returncode != 0:
            return None
        m = re.search(r"\bChange\s+(\d+)\s+on\b", proc.stdout)
        if m:
            return m.group(1)
    except Exception:
        return None
    return None


# ---------------------------------------------------------------------------
# Volume & Directory Inspection (Symlink-Safe)
# ---------------------------------------------------------------------------

def _existing_ancestor(path: str) -> str:
    cur = os.path.abspath(os.path.expanduser(path or "/"))
    while cur and cur != "/" and not os.path.exists(cur):
        cur = os.path.dirname(cur)
    return cur if os.path.exists(cur) else "/"


def _dir_size_no_symlinks(path: str) -> tuple[bool, int, int]:
    """
    Recursively compute (exists, total_bytes, direct_item_count) without EVER
    following symlinks (so symlinked Assets/ or UserPackages/ are untouched).
    """
    if not path or os.path.islink(path) or not os.path.isdir(path):
        return (False, 0, 0)

    total_bytes = 0
    direct_count = 0
    try:
        with os.scandir(path) as it:
            for entry in it:
                if not entry.name.startswith("."):
                    direct_count += 1
    except OSError:
        pass

    stack = [path]
    while stack:
        cur = stack.pop()
        try:
            with os.scandir(cur) as it:
                for entry in it:
                    try:
                        if entry.is_symlink():
                            continue
                        if entry.is_file(follow_symlinks=False):
                            total_bytes += entry.stat(follow_symlinks=False).st_size
                        elif entry.is_dir(follow_symlinks=False):
                            stack.append(entry.path)
                    except OSError:
                        continue
        except OSError:
            continue
    return (True, total_bytes, direct_count)


def inspect_volume(target_path: str, workspace_bytes: int = 0) -> dict[str, Any]:
    probe = _existing_ancestor(target_path)
    try:
        vfs = os.statvfs(probe)
        total_bytes = int(vfs.f_frsize * vfs.f_blocks)
        avail_bytes = int(vfs.f_frsize * vfs.f_bavail)
        used_bytes = max(0, total_bytes - int(vfs.f_frsize * vfs.f_bfree))
    except OSError:
        total_bytes = 0
        avail_bytes = 0
        used_bytes = 0

    mount_point = probe
    volume_name = os.path.basename(probe) or "/"
    filesystem = ""

    # Find mount point if diskutil is available
    cur = probe
    try:
        st_probe = os.stat(probe)
        while cur != "/":
            parent = os.path.dirname(cur)
            if os.stat(parent).st_dev != st_probe.st_dev:
                mount_point = cur
                break
            cur = parent
        else:
            mount_point = "/"
    except OSError:
        pass

    try:
        proc = subprocess.run(
            ["/usr/sbin/diskutil", "info", "-plist", mount_point],
            capture_output=True,
            timeout=4,
            check=False,
        )
        if proc.returncode == 0 and proc.stdout:
            plist = plistlib.loads(proc.stdout)
            if isinstance(plist, dict):
                mount_point = str(plist.get("MountPoint") or mount_point)
                volume_name = str(plist.get("VolumeName") or volume_name or mount_point)
                filesystem = str(
                    plist.get("FileSystemPersonality")
                    or plist.get("FilesystemName")
                    or plist.get("FilesystemType")
                    or filesystem
                )
                d_total = plist.get("APFSContainerSize") or plist.get("ContainerTotalSize") or plist.get("TotalSize")
                d_free = plist.get("APFSContainerFree") if plist.get("APFSContainerFree") is not None else plist.get("FreeSpace")
                if isinstance(d_total, int) and d_total > 0:
                    total_bytes = d_total
                if isinstance(d_free, int) and d_free >= 0:
                    avail_bytes = d_free
                if total_bytes > 0 and avail_bytes >= 0:
                    used_bytes = max(0, total_bytes - avail_bytes)
    except Exception:
        pass

    mounted = os.path.exists(target_path) or os.path.exists(mount_point)
    return {
        "mounted": bool(mounted),
        "mount_point": mount_point,
        "volume_name": volume_name,
        "filesystem": filesystem or "APFS",
        "total_bytes": int(total_bytes),
        "used_bytes": int(used_bytes),
        "available_bytes": int(avail_bytes),
        "workspace_bytes": int(max(0, workspace_bytes)),
    }


def _resolve_build_osx_dir(build_root: str, unity_dir: str) -> str:
    u_osx = os.path.join(unity_dir, "Build", "OSX")
    if os.path.isdir(u_osx) or os.path.isdir(os.path.join(unity_dir, "Build")):
        return u_osx
    r_osx = os.path.join(build_root, "Build", "OSX")
    if os.path.isdir(r_osx):
        return os.path.realpath(r_osx)
    return u_osx


# ---------------------------------------------------------------------------
# Active-Build Detection & Process Tree
# ---------------------------------------------------------------------------

def _parse_etime_sec(etime: str) -> int:
    s = (etime or "").strip()
    if not s:
        return 0
    days = 0
    if "-" in s:
        d_part, s = s.split("-", 1)
        try:
            days = int(d_part)
        except ValueError:
            days = 0
    parts = s.split(":")
    try:
        nums = [int(p) for p in parts]
    except ValueError:
        return 0
    if len(nums) == 3:
        return days * 86400 + nums[0] * 3600 + nums[1] * 60 + nums[2]
    if len(nums) == 2:
        return days * 86400 + nums[0] * 60 + nums[1]
    if len(nums) == 1:
        return days * 86400 + nums[0]
    return 0


def _list_ps_processes() -> list[dict[str, Any]]:
    proc = subprocess.run(
        ["/bin/ps", "-ax", "-o", "pid=,ppid=,nice=,pri=,etime=,command="],
        capture_output=True,
        text=True,
        timeout=5,
        check=False,
    )
    rows: list[dict[str, Any]] = []
    for line in proc.stdout.splitlines():
        m = re.match(r"^\s*(\d+)\s+(\d+)\s+(-?\d+)\s+(-?\d+)\s+(\S+)\s+(.*)$", line)
        if not m:
            continue
        pid = int(m.group(1))
        ppid = int(m.group(2))
        nice = int(m.group(3))
        pri = int(m.group(4))
        etime = m.group(5)
        cmd = m.group(6).strip()
        rows.append({
            "pid": pid,
            "ppid": ppid,
            "nice": nice,
            "pri": pri,
            "etime": etime,
            "elapsed_sec": _parse_etime_sec(etime),
            "command": cmd,
            "name": os.path.basename(cmd.split()[0]) if cmd else "",
        })
    return rows


def _read_pid_pri(pid: int) -> Optional[int]:
    if pid <= 0:
        return None
    try:
        r = subprocess.run(
            ["/bin/ps", "-o", "pri=", "-p", str(pid)],
            capture_output=True,
            text=True,
            timeout=3,
            check=False,
        )
        txt = (r.stdout or "").strip()
        return int(txt) if txt and re.match(r"^-?\d+$", txt) else None
    except Exception:
        return None


def _lsof_lockfile_pids(lockfile_path: str) -> list[int]:
    if not lockfile_path or not os.path.exists(lockfile_path):
        return []
    pids: list[int] = []
    try:
        proc = subprocess.run(
            ["/usr/sbin/lsof", "-F", "pcn", "--", lockfile_path],
            capture_output=True,
            text=True,
            timeout=5,
            check=False,
        )
        for line in proc.stdout.splitlines():
            if line.startswith("p") and line[1:].isdigit():
                pids.append(int(line[1:]))
    except Exception:
        pass
    return sorted(set(pids))


def _cmd_matches_path(cmd: str, target_paths: list[str]) -> bool:
    for p in target_paths:
        if not p:
            continue
        clean = p.rstrip("/")
        if not clean:
            continue
        # Match exact path boundary (followed by space, quote, slash, or end of string)
        pattern = re.escape(clean) + r"(?:/|\s|\"|'|$)"
        if re.search(pattern, cmd):
            return True
    return False


def _extract_cmdline_arg(cmd: str, flag: str) -> str:
    try:
        tokens = shlex.split(cmd)
    except ValueError:
        tokens = cmd.split()
    for i, tok in enumerate(tokens):
        if tok == flag and i + 1 < len(tokens):
            return tokens[i + 1]
    return ""


def detect_active_build(build_root: str, unity_dir: str) -> dict[str, Any]:
    real_unity = os.path.realpath(unity_dir) if unity_dir else ""
    real_root = os.path.realpath(build_root) if build_root else ""
    unity_candidates = [p for p in dict.fromkeys([unity_dir, real_unity]) if p]
    root_candidates = [p for p in dict.fromkeys([build_root, real_root]) if p]

    lockfile_path = os.path.join(unity_dir, "Temp", "UnityLockfile") if unity_dir else ""
    lock_pids = _lsof_lockfile_pids(lockfile_path)

    all_procs = _list_ps_processes()
    by_pid = {p["pid"]: p for p in all_procs}
    children_map: dict[int, list[int]] = {}
    for p in all_procs:
        children_map.setdefault(p["ppid"], []).append(p["pid"])

    self_pid = os.getpid()
    unity_pids: list[int] = list(lock_pids)
    wrapper_pids: list[int] = []

    for p in all_procs:
        pid = p["pid"]
        if pid == self_pid:
            continue
        cmd = p["command"]
        if "Unity" in p["name"] or "/Unity.app/Contents/MacOS/Unity" in cmd:
            if "-projectPath" in cmd and _cmd_matches_path(cmd, unity_candidates):
                if pid not in unity_pids:
                    unity_pids.append(pid)
        if ("run_osx_build" in cmd or "mac-build-run" in cmd) and "mac-build-status" not in cmd:
            if _cmd_matches_path(cmd, root_candidates + unity_candidates):
                if pid not in wrapper_pids:
                    wrapper_pids.append(pid)

    # Check if a unity_pid's parent is the build wrapper
    for upid in unity_pids:
        uproc = by_pid.get(upid)
        if uproc:
            ppid = uproc["ppid"]
            pproc = by_pid.get(ppid)
            if pproc and ("run_osx_build" in pproc["command"] or "bash" in pproc["name"] or "sh" == pproc["name"]):
                if _cmd_matches_path(pproc["command"], root_candidates + unity_candidates) and ppid not in wrapper_pids:
                    wrapper_pids.append(ppid)

    main_pid: Optional[int] = unity_pids[0] if unity_pids else (wrapper_pids[0] if wrapper_pids else None)
    wrapper_pid: Optional[int] = wrapper_pids[0] if wrapper_pids else None

    seeds = list(dict.fromkeys(wrapper_pids + unity_pids))
    tree_pids: list[int] = []
    seen = set()
    queue = list(seeds)
    while queue:
        cur = queue.pop(0)
        if cur in seen or cur == self_pid:
            continue
        seen.add(cur)
        tree_pids.append(cur)
        for ch in children_map.get(cur, []):
            if ch not in seen:
                queue.append(ch)

    child_pids = [pid for pid in tree_pids if pid != main_pid]
    child_infos = []
    for pid in child_pids:
        info = by_pid.get(pid)
        if info:
            child_infos.append({
                "pid": pid,
                "ppid": info["ppid"],
                "name": info["name"],
                "nice": info["nice"],
                "etime": info["etime"],
                "command": info["command"],
            })

    active = bool(unity_pids or wrapper_pids)
    main_proc = by_pid.get(main_pid) if main_pid else None
    wrap_proc = by_pid.get(wrapper_pid) if wrapper_pid else None

    elapsed_sec = 0
    if wrap_proc and wrap_proc["elapsed_sec"] > 0:
        elapsed_sec = wrap_proc["elapsed_sec"]
    elif main_proc:
        elapsed_sec = main_proc["elapsed_sec"]

    cmd_str = (main_proc or wrap_proc or {}).get("command", "")
    log_from_cmd = _extract_cmdline_arg(cmd_str, "-logFile") if cmd_str else ""

    # Infer thermal profile from actual kernel PRI first (PRI <= 4 is always DARWIN_BG / silent),
    # then recorded state, then nice fallback.
    detected_thermal: Optional[str] = None
    if active:
        if main_proc is not None and main_proc.get("pri", 31) <= 4:
            detected_thermal = "silent"
        if not detected_thermal:
            st = _load_state()
            rec_pid = st.get("active_pid")
            rec_wrap = st.get("active_wrapper_pid")
            if rec_pid in tree_pids or rec_wrap in tree_pids:
                rec_th = st.get("thermal_profile")
                if rec_th in THERMAL_LABELS and rec_th != "silent":
                    detected_thermal = rec_th
        if not detected_thermal and main_proc is not None:
            n = main_proc["nice"]
            if n >= 10:
                detected_thermal = "balanced"
            else:
                detected_thermal = "full_speed"

    external = True
    if active:
        st = _load_state()
        if st.get("launched_by_helper") and (st.get("active_pid") in tree_pids or st.get("active_wrapper_pid") in tree_pids):
            external = False

    return {
        "active": active,
        "external": external,
        "pid": main_pid,
        "wrapper_pid": wrapper_pid,
        "unity_pids": unity_pids,
        "lockfile_pids": lock_pids,
        "child_pids": child_pids,
        "tree_pids": tree_pids,
        "child_processes": child_infos,
        "command": cmd_str,
        "log_file_arg": log_from_cmd,
        "elapsed_sec": elapsed_sec,
        "detected_thermal": detected_thermal,
    }


# ---------------------------------------------------------------------------
# 5-Phase Log Parser & Wrapper Summary
# ---------------------------------------------------------------------------

def _locate_logs(build_root: str, unity_dir: str, active_info: dict[str, Any]) -> tuple[str, str]:
    """Return (unity_log_path, wrapper_log_path)."""
    log_from_cmd = active_info.get("log_file_arg") or ""
    unity_log = log_from_cmd if (log_from_cmd and os.path.isfile(log_from_cmd)) else ""

    log_dirs = [d for d in (os.path.join(unity_dir, "Logs"), os.path.join(build_root, "Logs")) if os.path.isdir(d)]
    if not unity_log:
        cands: list[str] = []
        for ld in log_dirs:
            cands.extend(glob.glob(os.path.join(ld, "*_player_osx.log")))
        if not cands:
            for ld in log_dirs:
                cands.extend(glob.glob(os.path.join(ld, "build*.log")))
        cands = [c for c in cands if not c.endswith("_wrapper.log") and os.path.isfile(c)]
        if cands:
            cands.sort(key=lambda p: os.path.getmtime(p), reverse=True)
            unity_log = cands[0]

    wrapper_log = ""
    if unity_log and unity_log.endswith("_player_osx.log"):
        cand_wrap = unity_log[:-len("_player_osx.log")] + "_wrapper.log"
        if os.path.isfile(cand_wrap):
            wrapper_log = cand_wrap
    if not wrapper_log:
        wcands: list[str] = []
        for ld in log_dirs:
            wcands.extend(glob.glob(os.path.join(ld, "*_wrapper.log")))
        wcands = [c for c in wcands if os.path.isfile(c)]
        if wcands:
            wcands.sort(key=lambda p: os.path.getmtime(p), reverse=True)
            wrapper_log = wcands[0]

    return (unity_log, wrapper_log)


def _parse_wrapper_log(wrapper_log: str) -> dict[str, Any]:
    if not wrapper_log or not os.path.isfile(wrapper_log):
        return {}
    info: dict[str, Any] = {}
    try:
        with open(wrapper_log, "r", encoding="utf-8", errors="replace") as f:
            for line in f:
                m_start = re.search(r"START=([0-9T:\-+Z]+)", line)
                if m_start:
                    info["started_at"] = m_start.group(1)
                m_cl = re.search(r"\bCL=(\d+)", line)
                if m_cl:
                    info["cl"] = m_cl.group(1)
                m_pkg = re.search(r"\bPACKAGE_NAME=([^\s]+)", line)
                if m_pkg:
                    info["package_name"] = m_pkg.group(1)
                m_ts = re.search(r"\bTRIGGER_STAMP=([0-9_]+)", line)
                if m_ts:
                    info["build_timestamp"] = m_ts.group(1)
                m_prof = re.search(r"\bPROFILE=([A-Za-z0-9_-]+)", line)
                if m_prof:
                    raw_prof = m_prof.group(1).lower()
                    info["thermal"] = {"quiet": "silent", "silent": "silent", "balanced": "balanced", "full": "full"}.get(raw_prof, "silent")
                m_clean = re.search(r"\bCLEAN_BUILD_CACHE=(true|false)", line, re.IGNORECASE)
                if m_clean:
                    info["mode"] = "full" if m_clean.group(1).lower() == "true" else "incremental"
                m_end = re.search(r"END=([0-9T:\-+Z]+)\s+EXIT_CODE=(-?\d+)\s+ELAPSED_SEC=(\d+)", line)
                if m_end:
                    info["finished_at"] = m_end.group(1)
                    info["exit_code"] = int(m_end.group(2))
                    info["duration_sec"] = int(m_end.group(3))
    except OSError:
        pass
    return info


def parse_build_log(
    unity_log: str,
    wrapper_log: str = "",
    active_info: Optional[dict[str, Any]] = None,
    tail_lines: int = 60,
) -> dict[str, Any]:
    phase_id, phase_idx, phase_label, lo, hi = PHASES[0]
    imported_count = 0
    current_item = ""
    raw_lines_tail: list[str] = []
    last_error = ""
    cl_from_log = ""
    build_success_marker = False
    phase_sub_hint = 0.0
    hybridclr_started = False
    hybridclr_finished = False
    step_done = 0
    step_total = 0
    step_phase = 0
    log_age_sec: Optional[int] = None

    if unity_log and os.path.isfile(unity_log):
        try:
            log_age_sec = max(0, int(time.time() - os.path.getmtime(unity_log)))
        except OSError:
            log_age_sec = None
        try:
            with open(unity_log, "r", encoding="utf-8", errors="replace") as f:
                for raw in f:
                    line = raw.rstrip("\r\n")
                    stripped = line.strip()
                    if stripped:
                        raw_lines_tail.append(line)
                        if len(raw_lines_tail) > max(1, tail_lines):
                            raw_lines_tail.pop(0)

                    # Capture real [done/total] step counters (Bee / Csc / IL2CPP / AB)
                    m_step = _STEP_COUNTER_RE.match(line)
                    if m_step:
                        d_val = int(m_step.group(1))
                        t_val = int(m_step.group(2))
                        if t_val >= 2 and 0 <= d_val <= t_val:
                            step_done = d_val
                            step_total = t_val
                            step_phase = phase_idx

                    # Extract dev_version CL from build parameter log if present
                    if not cl_from_log and "build parameter:" in line and "dev_version=" in line:
                        m_cl = re.search(r"dev_version=([A-Za-z0-9_-]+)", line)
                        if m_cl:
                            cl_from_log = m_cl.group(1)

                    # Phase 1 asset import tracking
                    if line.startswith("Start importing "):
                        imported_count += 1
                        rest = line[len("Start importing "):]
                        idx_guid = rest.find(" using Guid(")
                        current_item = rest[:idx_guid].strip() if idx_guid > 0 else rest.strip()
                        continue

                    # CRITICAL: Skip AssetDatabase import & artifact lines so importing
                    # HybridCLRBuildCommand.cs or BuildBundles.cs does NOT falsely jump phases!
                    if stripped.startswith("-> ") or stripped.startswith("Start importing "):
                        continue

                    # Exclude C# compiler diagnostic lines so warnings/errors in editor scripts
                    # during Phase 1 compilation do not prematurely advance Phases 2-5.
                    if _CS_DIAGNOSTIC_RE.search(line):
                        continue

                    # Ignore PerformBuilder's Logger.E("Build app success.") quirk
                    if "Build app success." in line:
                        build_success_marker = True

                    # Phase 2: HybridCLR (runs inside BundleBuilder.Preprocess before actual AB packing)
                    if phase_idx < 2 and any(sig in line for sig in (
                        "代码热更新启用，切换成 IL2CPP",
                        "compile finish!!! buildDir:",
                        "GenerateStripedAOTDlls",
                        "== StripAssembliesTo",
                        "[RunAssemblyStripper]",
                        "[MethodBridgeGeneratorCommand]",
                        "[GenericReferenceWriter]",
                        "HybridCLRBuildCommand",
                        "HybridCLR generate all finish",
                    )):
                        phase_idx = 2
                        phase_id, _, phase_label, lo, hi = PHASES[1]
                        phase_sub_hint = 0.2
                        hybridclr_started = True
                        step_done = step_total = step_phase = 0

                    if phase_idx == 2:
                        if "GenerateStripedAOTDlls" in line:
                            hybridclr_started = True
                            phase_sub_hint = max(phase_sub_hint, 0.45)
                        elif "[MethodBridgeGeneratorCommand]" in line:
                            hybridclr_started = True
                            phase_sub_hint = max(phase_sub_hint, 0.7)
                        elif "HybridCLR generate all finish" in line or "无需执行HyBridCLR" in line:
                            hybridclr_finished = True
                            phase_sub_hint = max(phase_sub_hint, 0.95)

                    # Phase 3: xasset AB & Shader (do NOT jump here on "Compiling shader " while HybridCLR is still running)
                    _xasset_real_markers = (
                        "Build step:CollectAssets start",
                        "Build step:ShaderVariantCollector start",
                        "Build step:BuildBundles start",
                        "Start building AssetBundles",
                        "[BundlesCacheDiag]",
                        "Build step:BuildVersions start",
                        "Finish BuildBundles",
                        "Start Build Player Assets",
                        "Start Build Update Info",
                        "Save and refresh assets before build",
                    )
                    _in_hybridclr = hybridclr_started and not hybridclr_finished
                    if phase_idx < 3 and (
                        any(sig in line for sig in _xasset_real_markers)
                        or (not _in_hybridclr and "Compiling shader " in line)
                    ):
                        hybridclr_finished = True
                        phase_idx = 3
                        phase_id, _, phase_label, lo, hi = PHASES[2]
                        phase_sub_hint = 0.15
                        step_done = step_total = step_phase = 0

                    if phase_idx == 3:
                        if "Build step:ShaderVariantCollector" in line or "Compiling shader " in line:
                            phase_sub_hint = max(phase_sub_hint, 0.35)
                        elif "Build step:BuildBundles" in line or "Start building AssetBundles" in line:
                            phase_sub_hint = max(phase_sub_hint, 0.55)
                        elif "Finish BuildBundles" in line or "Build step:BuildVersions" in line:
                            phase_sub_hint = max(phase_sub_hint, 0.8)
                        elif "Save and refresh assets before build" in line:
                            phase_sub_hint = max(phase_sub_hint, 0.95)

                    # Phase 4: IL2CPP & Clang (only after Phase 3 / xasset has started, not during HybridCLR StripAOTDlls)
                    if phase_idx < 4 and not _in_hybridclr and (
                        any(sig in line for sig in (
                            "[Build app]构建",
                            "[Build app]Build app with pc.result=",
                            "Build app success.",
                            "Exiting batchmode successfully now",
                        ))
                        or (phase_idx >= 3 and any(sig in line for sig in (
                            "Building Library/Bee/",
                            "UnityLinker",
                            "il2cpp",
                            "clang",
                            "UnityPlayer",
                        )))
                    ):
                        phase_idx = 4
                        phase_id, _, phase_label, lo, hi = PHASES[3]
                        phase_sub_hint = 0.15
                        step_done = step_total = step_phase = 0

                    if phase_idx == 4:
                        if "il2cpp" in line or "Building Library/Bee/" in line:
                            phase_sub_hint = max(phase_sub_hint, 0.45)
                        elif "clang" in line or "UnityPlayer" in line:
                            phase_sub_hint = max(phase_sub_hint, 0.72)
                        elif "Build app success." in line or "Exiting batchmode successfully now" in line:
                            phase_sub_hint = max(phase_sub_hint, 0.96)

                    # Phase 5: Archive
                    if phase_idx < 5 and any(sig in line for sig in (
                        "[Archive]",
                        "正在归档",
                        "mac_local_build: archiving",
                    )):
                        phase_idx = 5
                        phase_id, _, phase_label, lo, hi = PHASES[4]
                        phase_sub_hint = 0.5
        except OSError:
            pass

    # Check wrapper log for archive markers or exit info
    wrap_info = _parse_wrapper_log(wrapper_log)
    if wrapper_log and os.path.isfile(wrapper_log):
        try:
            with open(wrapper_log, "r", encoding="utf-8", errors="replace") as f:
                wlines = [ln.rstrip("\r\n") for ln in f if ln.strip()]
            for wl in wlines:
                if phase_idx < 5 and ("[Archive]" in wl or "正在归档" in wl):
                    phase_idx = 5
                    phase_id, _, phase_label, lo, hi = PHASES[4]
                    phase_sub_hint = 0.5
            if not raw_lines_tail and wlines:
                raw_lines_tail = wlines[-tail_lines:]
        except OSError:
            pass

    # Combine with active child process signals (only advance forward, never jump out of active HybridCLR)
    if active_info and active_info.get("active") and not (hybridclr_started and not hybridclr_finished):
        child_names = {c.get("name", "") for c in active_info.get("child_processes", [])}
        if phase_idx >= 3 and any(n in child_names for n in ("clang", "clang++", "ld")):
            if phase_idx < 4:
                phase_idx = 4
                phase_id, _, phase_label, lo, hi = PHASES[3]
                phase_sub_hint = max(phase_sub_hint, 0.6)
        elif phase_idx >= 3 and any(n in child_names for n in ("il2cpp", "bee_backend")):
            if phase_idx < 4:
                phase_idx = 4
                phase_id, _, phase_label, lo, hi = PHASES[3]
                phase_sub_hint = max(phase_sub_hint, 0.35)

    # Compute smooth fraction (prefer real [done/total] denominator when present for active phase)
    has_real_steps = step_total >= 2 and step_phase == phase_idx
    if has_real_steps:
        sub = min(1.0, step_done / float(step_total))
        fraction = round(lo + (hi - lo) * sub, 4)
    elif phase_idx == 1:
        # Smoothly map 0..120,000 imported assets across 0.02..0.24
        sub = min(1.0, imported_count / 120000.0)
        fraction = round(0.02 + 0.22 * sub, 4)
    else:
        fraction = round(lo + (hi - lo) * min(max(phase_sub_hint, 0.1), 0.98), 4)

    return {
        "phase": phase_id,
        "phase_index": phase_idx,
        "phase_label": phase_label,
        "fraction": fraction,
        "imported_count": imported_count,
        "step_done": step_done if has_real_steps else None,
        "step_total": step_total if has_real_steps else None,
        "log_age_sec": log_age_sec,
        "current_item": current_item,
        "cl_from_log": cl_from_log,
        "build_success_marker": build_success_marker,
        "wrapper_info": wrap_info,
        "log_tail": raw_lines_tail[-tail_lines:],
        "last_error": last_error,
    }


# ---------------------------------------------------------------------------
# Artifacts Scanning & F14 Chronological Sort
# ---------------------------------------------------------------------------

def _ts_sort_key(item: dict[str, Any]) -> tuple[str, int, float, str, str]:
    bts = str(item.get("build_timestamp") or "")
    cl_str = str(item.get("cl") or "")
    try:
        cl_num = int(re.sub(r"[^0-9]", "", cl_str) or "0")
    except ValueError:
        cl_num = 0
    mtime_val = float(item.get("_mtime") or 0.0)
    mod_iso = str(item.get("modified_iso") or "")
    return (bts, cl_num, mtime_val, mod_iso, str(item.get("name") or ""))


def _read_package_dir_metadata(pkg_dir: str) -> dict[str, Any]:
    meta_path = os.path.join(pkg_dir, "build_metadata.json")
    if not os.path.isfile(meta_path):
        return {}
    try:
        with open(meta_path, "r", encoding="utf-8", errors="replace") as f:
            data = json.load(f)
        return data if isinstance(data, dict) else {}
    except Exception:
        return {}


def scan_artifacts(build_root: str, unity_dir: str, share_app_path: str = "") -> list[dict[str, Any]]:
    osx_dir = _resolve_build_osx_dir(build_root, unity_dir)
    packages_dir = os.path.join(osx_dir, "Packages")
    players_dir = os.path.join(osx_dir, "Players")
    archives_dir = os.path.join(osx_dir, "Archives")
    real_share = os.path.realpath(share_app_path) if share_app_path else ""

    items: list[dict[str, Any]] = []
    packaged_app_names: set[str] = set()
    packaged_pkg_names: set[str] = set()
    newest_packaged_mtime = 0.0

    # 1. Versioned package directories staged by run_osx_build.sh: Build/OSX/Packages/XYY_Mac_CL<cl>_<ts>/*.app
    if os.path.isdir(packages_dir) and not os.path.islink(packages_dir):
        try:
            for pkg_dir_name in os.listdir(packages_dir):
                if pkg_dir_name.startswith("."):
                    continue
                pkg_dir = os.path.join(packages_dir, pkg_dir_name)
                if os.path.islink(pkg_dir) or not os.path.isdir(pkg_dir):
                    continue
                meta = _read_package_dir_metadata(pkg_dir)
                app_name = str(meta.get("app_name") or "").strip()
                app_path = os.path.join(pkg_dir, app_name) if app_name else ""
                if not (app_path and os.path.isdir(app_path) and not os.path.islink(app_path)):
                    app_path = ""
                    app_name = ""
                    try:
                        for child in sorted(os.listdir(pkg_dir)):
                            cand = os.path.join(pkg_dir, child)
                            if child.endswith(".app") and os.path.isdir(cand) and not os.path.islink(cand):
                                app_name = child
                                app_path = cand
                                break
                    except OSError:
                        pass
                if not app_path:
                    continue
                _, size_b, _ = _dir_size_no_symlinks(app_path)
                mtime = os.path.getmtime(app_path)
                newest_packaged_mtime = max(newest_packaged_mtime, mtime)
                packaged_app_names.add(app_name)
                end_utc = str(meta.get("end_utc") or "").strip()
                if end_utc:
                    try:
                        dt = datetime.fromisoformat(end_utc.replace("Z", "+00:00")).astimezone()
                        mod_iso = dt.isoformat(timespec="seconds")
                    except Exception:
                        mod_iso = datetime.fromtimestamp(mtime).astimezone().isoformat(timespec="seconds")
                else:
                    mod_iso = datetime.fromtimestamp(mtime).astimezone().isoformat(timespec="seconds")
                cl_raw = meta.get("cl")
                cl_val = str(cl_raw).strip() if cl_raw not in (None, "") else ""
                bts_val = str(meta.get("build_timestamp") or "").strip()
                pkg_val = str(meta.get("package_name") or "").strip()
                p_cl, p_ts = mac_lan_dist.parse_xyy_package_name(pkg_dir_name)
                if p_cl:
                    cl_val = cl_val or p_cl
                if p_ts:
                    bts_val = bts_val or p_ts
                if not pkg_val:
                    pkg_val = mac_lan_dist.format_xyy_package_name(cl_val, bts_val) if (cl_val and bts_val) else pkg_dir_name
                if pkg_val:
                    packaged_pkg_names.add(pkg_val)
                running_pids = mac_lan_dist.list_running_mac_app_pids(app_path)
                is_shared = bool(real_share and os.path.realpath(app_path) == real_share)
                items.append({
                    "path": app_path,
                    "package_dir": pkg_dir,
                    "name": app_name,
                    "kind": "app",
                    "package_name": pkg_val,
                    "cl": cl_val or None,
                    "build_timestamp": bts_val or None,
                    "modified_iso": mod_iso,
                    "size_bytes": size_b,
                    "is_running": len(running_pids) > 0,
                    "is_lan_shared": is_shared,
                    "_mtime": mtime,
                })
        except OSError:
            pass

    # 2. Hot-build Players/ outputs (skip unversioned duplicate when an equivalent Packages/ build exists)
    if os.path.isdir(players_dir) and not os.path.islink(players_dir):
        try:
            for name in os.listdir(players_dir):
                if name.startswith("."):
                    continue
                p = os.path.join(players_dir, name)
                if os.path.islink(p):
                    continue
                if name.endswith(".app") and os.path.isdir(p):
                    mtime = os.path.getmtime(p)
                    meta = mac_lan_dist.read_build_meta_sidecar(p)
                    cl_val = meta["cl"]
                    bts_val = meta["build_timestamp"]
                    pkg_val = meta["package_name"]
                    if not pkg_val:
                        p_cl, p_ts = mac_lan_dist.parse_xyy_package_name(name)
                        if p_cl and p_ts:
                            cl_val = cl_val or p_cl
                            bts_val = bts_val or p_ts
                            pkg_val = mac_lan_dist.format_xyy_package_name(cl_val, bts_val)
                    # Avoid duplicating Players/Summer.app scratch copy when Packages/ already holds the staged build
                    if pkg_val and pkg_val in packaged_pkg_names:
                        continue
                    if not pkg_val and name in packaged_app_names and mtime <= newest_packaged_mtime + 120.0:
                        continue
                    _, size_b, _ = _dir_size_no_symlinks(p)
                    mod_iso = datetime.fromtimestamp(mtime).astimezone().isoformat(timespec="seconds")
                    running_pids = mac_lan_dist.list_running_mac_app_pids(p)
                    is_shared = bool(real_share and os.path.realpath(p) == real_share)
                    items.append({
                        "path": p,
                        "name": name,
                        "kind": "app",
                        "package_name": pkg_val or os.path.splitext(name)[0],
                        "cl": cl_val or None,
                        "build_timestamp": bts_val or None,
                        "modified_iso": mod_iso,
                        "size_bytes": size_b,
                        "is_running": len(running_pids) > 0,
                        "is_lan_shared": is_shared,
                        "_mtime": mtime,
                    })
                elif name.endswith((".tar.gz", ".tgz", ".zip")) and os.path.isfile(p):
                    size_b = os.path.getsize(p)
                    mtime = os.path.getmtime(p)
                    mod_iso = datetime.fromtimestamp(mtime).astimezone().isoformat(timespec="seconds")
                    meta = mac_lan_dist.read_build_meta_sidecar(p)
                    cl_val = meta["cl"]
                    bts_val = meta["build_timestamp"]
                    pkg_val = meta["package_name"]
                    if not pkg_val:
                        p_cl, p_ts = mac_lan_dist.parse_xyy_package_name(name)
                        if p_cl and p_ts:
                            cl_val = cl_val or p_cl
                            bts_val = bts_val or p_ts
                            pkg_val = mac_lan_dist.format_xyy_package_name(cl_val, bts_val)
                    items.append({
                        "path": p,
                        "name": name,
                        "kind": "archive",
                        "package_name": pkg_val or re.sub(r"\.(tar\.gz|tgz|zip)$", "", name, flags=re.IGNORECASE),
                        "cl": cl_val or None,
                        "build_timestamp": bts_val or None,
                        "modified_iso": mod_iso,
                        "size_bytes": size_b,
                        "is_running": False,
                        "is_lan_shared": False,
                        "_mtime": mtime,
                    })
        except OSError:
            pass

    if os.path.isdir(archives_dir) and not os.path.islink(archives_dir):
        try:
            for name in os.listdir(archives_dir):
                if name.startswith(".") or not name.endswith((".tar.gz", ".tgz", ".zip")):
                    continue
                p = os.path.join(archives_dir, name)
                if os.path.islink(p) or not os.path.isfile(p):
                    continue
                size_b = os.path.getsize(p)
                mtime = os.path.getmtime(p)
                mod_iso = datetime.fromtimestamp(mtime).astimezone().isoformat(timespec="seconds")
                meta = mac_lan_dist.read_build_meta_sidecar(p)
                cl_val = meta["cl"]
                bts_val = meta["build_timestamp"]
                pkg_val = meta["package_name"]
                if not pkg_val:
                    p_cl, p_ts = mac_lan_dist.parse_xyy_package_name(name)
                    if p_cl and p_ts:
                        cl_val = cl_val or p_cl
                        bts_val = bts_val or p_ts
                        pkg_val = mac_lan_dist.format_xyy_package_name(cl_val, bts_val)
                items.append({
                    "path": p,
                    "name": name,
                    "kind": "archive",
                    "package_name": pkg_val or re.sub(r"\.(tar\.gz|tgz|zip)$", "", name, flags=re.IGNORECASE),
                    "cl": cl_val or None,
                    "build_timestamp": bts_val or None,
                    "modified_iso": mod_iso,
                    "size_bytes": size_b,
                    "is_running": False,
                    "is_lan_shared": False,
                    "_mtime": mtime,
                })
        except OSError:
            pass

    items.sort(key=_ts_sort_key, reverse=True)
    for it in items:
        it.pop("_mtime", None)
    return items


# ---------------------------------------------------------------------------
# Status Operation
# ---------------------------------------------------------------------------

def op_mac_build_status(
    build_workspace: str,
    source_workspace: str = "",
    script_path: str = "",
    share_app_path: str = "",
    tail_lines: int = 60,
) -> dict[str, Any]:
    build_root, unity_dir, valid = resolve_build_workspace(build_workspace)
    resolved_script = resolve_script_path(build_root, unity_dir, script_path) if build_root else None
    current_cl = resolve_p4_cl(source_workspace) if source_workspace else None

    if not build_root or not os.path.exists(build_root):
        return {
            "success": True,
            "build_workspace": build_workspace,
            "unity_dir": unity_dir,
            "workspace_valid": False,
            "resolved_script_path": resolved_script,
            "current_cl": current_cl,
            "volume": None,
            "directories": [],
            "artifacts": [],
            "active_build": {
                "running": False,
                "external": False,
                "pid": None,
                "child_pids": [],
                "command": None,
                "log_path": None,
                "phase": "asset_import",
                "phase_label": "资产导入",
                "fraction": None,
                "elapsed_sec": 0,
                "started_at": None,
                "detected_thermal": None,
                "cl": None,
                "package_name": None,
                "log_tail": [],
            },
            "last_summary": _load_state().get("last_summary"),
            "error": "请先选择有效的 Mac 构建工作区路径" if not build_workspace else f"目录不存在：{build_workspace}",
        }

    active_info = detect_active_build(build_root, unity_dir)
    is_active = bool(active_info.get("active"))
    osx_dir = _resolve_build_osx_dir(build_root, unity_dir)

    # Directory breakdown (non-symlink)
    lib_ex, lib_b, lib_cnt = _dir_size_no_symlinks(os.path.join(unity_dir, "Library"))
    il2_ex, il2_b, il2_cnt = _dir_size_no_symlinks(os.path.join(unity_dir, "Library", "Il2cppBuildCache"))
    hyb_ex, hyb_b, hyb_cnt = _dir_size_no_symlinks(os.path.join(unity_dir, "HybridCLRData"))
    ply_ex, ply_b, ply_cnt = _dir_size_no_symlinks(os.path.join(osx_dir, "Players"))
    pkg_ex, pkg_b, pkg_cnt = _dir_size_no_symlinks(os.path.join(osx_dir, "Packages"))
    arc_ex, arc_b, arc_cnt = _dir_size_no_symlinks(os.path.join(osx_dir, "Archives"))
    bc_ex, bc_b, bc_cnt = _dir_size_no_symlinks(os.path.join(osx_dir, "BundlesCache"))
    bo_ex, bo_b, _ = _dir_size_no_symlinks(os.path.join(osx_dir, "Bundles"))
    pa_ex, pa_b, _ = _dir_size_no_symlinks(os.path.join(osx_dir, "PlayerAssets"))
    log_ex, log_b, log_cnt = _dir_size_no_symlinks(os.path.join(unity_dir, "Logs"))
    tmp_ex, tmp_b, tmp_cnt = _dir_size_no_symlinks(os.path.join(unity_dir, "Temp"))
    obj_ex, obj_b, obj_cnt = _dir_size_no_symlinks(os.path.join(unity_dir, "Obj"))

    _, build_all_b, _ = _dir_size_no_symlinks(os.path.join(unity_dir, "Build"))
    _, user_set_b, _ = _dir_size_no_symlinks(os.path.join(unity_dir, "UserSettings"))
    _, proj_data_b, _ = _dir_size_no_symlinks(os.path.join(unity_dir, "ProjectData"))
    workspace_bytes = lib_b + hyb_b + build_all_b + log_b + tmp_b + obj_b + user_set_b + proj_data_b

    directories = [
        {
            "id": "library",
            "label": "Library",
            "rel_path": "Library",
            "abs_path": os.path.join(unity_dir, "Library"),
            "exists": lib_ex,
            "size_bytes": lib_b,
            "item_count": lib_cnt,
            "locked_by_active_build": is_active,
            "clean_category": "library",
        },
        {
            "id": "il2cpp_cache",
            "label": "IL2CPP 编译缓存",
            "rel_path": "Library/Il2cppBuildCache",
            "abs_path": os.path.join(unity_dir, "Library", "Il2cppBuildCache"),
            "exists": il2_ex,
            "size_bytes": il2_b,
            "item_count": il2_cnt,
            "locked_by_active_build": is_active,
            "clean_category": "temp_cache",
        },
        {
            "id": "hybridclr",
            "label": "HybridCLRData",
            "rel_path": "HybridCLRData",
            "abs_path": os.path.join(unity_dir, "HybridCLRData"),
            "exists": hyb_ex,
            "size_bytes": hyb_b,
            "item_count": hyb_cnt,
            "locked_by_active_build": is_active,
            "clean_category": "library",
        },
        {
            "id": "players",
            "label": "构建产物 (Packages & Players)",
            "rel_path": "Build/OSX/Packages",
            "abs_path": os.path.join(osx_dir, "Packages") if pkg_ex else os.path.join(osx_dir, "Players"),
            "exists": ply_ex or pkg_ex or arc_ex,
            "size_bytes": ply_b + pkg_b + arc_b,
            "item_count": ply_cnt + pkg_cnt + arc_cnt,
            "locked_by_active_build": False,
            "clean_category": "old_players",
        },
        {
            "id": "bundles_cache",
            "label": "AB 增量缓存 (BundlesCache)",
            "rel_path": "Build/OSX/BundlesCache",
            "abs_path": os.path.join(osx_dir, "BundlesCache"),
            "exists": bc_ex or bo_ex or pa_ex,
            "size_bytes": bc_b + bo_b + pa_b,
            "item_count": bc_cnt,
            "locked_by_active_build": is_active,
            "clean_category": "temp_cache",
        },
        {
            "id": "logs",
            "label": "构建日志 (Logs)",
            "rel_path": "Logs",
            "abs_path": os.path.join(unity_dir, "Logs"),
            "exists": log_ex,
            "size_bytes": log_b,
            "item_count": log_cnt,
            "locked_by_active_build": False,
            "clean_category": "logs",
        },
        {
            "id": "temp_obj",
            "label": "临时文件 (Temp & Obj)",
            "rel_path": "Temp + Obj",
            "abs_path": os.path.join(unity_dir, "Temp"),
            "exists": tmp_ex or obj_ex,
            "size_bytes": tmp_b + obj_b,
            "item_count": tmp_cnt + obj_cnt,
            "locked_by_active_build": is_active,
            "clean_category": "temp_cache",
        },
    ]

    volume = inspect_volume(unity_dir, workspace_bytes=workspace_bytes)
    artifacts = scan_artifacts(build_root, unity_dir, share_app_path=share_app_path)

    unity_log, wrapper_log = _locate_logs(build_root, unity_dir, active_info)
    parsed_log = parse_build_log(unity_log, wrapper_log=wrapper_log, active_info=active_info, tail_lines=tail_lines)

    st = _load_state()
    state_matches_active = (
        is_active
        and (
            st.get("active_pid") in active_info.get("tree_pids", [])
            or st.get("active_wrapper_pid") in active_info.get("tree_pids", [])
        )
    )
    active_cl = (
        (st.get("cl") if state_matches_active else None)
        or parsed_log.get("cl_from_log")
        or current_cl
    )
    active_pkg = st.get("package_name") if state_matches_active else None
    if not active_pkg and is_active and active_cl:
        # Derive readable package name preview from wrapper start timestamp if available
        w_start = parsed_log.get("wrapper_info", {}).get("started_at", "")
        bts = ""
        if w_start:
            try:
                dt = datetime.fromisoformat(w_start.replace("Z", "+00:00")).astimezone()
                bts = dt.strftime("%Y%m%d_%H%M")
            except Exception:
                bts = ""
        if bts:
            active_pkg = mac_lan_dist.format_xyy_package_name(active_cl, bts)

    lib_bytes = next((int(d.get("size_bytes") or 0) for d in directories if d.get("id") == "library"), 0)
    active_build_payload = {
        "running": is_active,
        "external": bool(active_info.get("external")),
        "pid": active_info.get("pid"),
        "child_pids": active_info.get("child_pids", []),
        "command": active_info.get("command") or None,
        "log_path": unity_log or None,
        "phase": parsed_log["phase"],
        "phase_index": parsed_log["phase_index"],
        "phase_label": parsed_log["phase_label"],
        "fraction": parsed_log["fraction"] if is_active else None,
        "imported_count": parsed_log.get("imported_count", 0),
        "step_done": parsed_log.get("step_done"),
        "step_total": parsed_log.get("step_total"),
        "log_age_sec": parsed_log.get("log_age_sec"),
        "library_bytes": lib_bytes if lib_bytes > 0 else None,
        "elapsed_sec": active_info.get("elapsed_sec", 0),
        "started_at": parsed_log.get("wrapper_info", {}).get("started_at") or (st.get("started_at") if state_matches_active else None),
        "detected_thermal": active_info.get("detected_thermal"),
        "cl": active_cl,
        "package_name": active_pkg,
        "log_tail": parsed_log["log_tail"],
    }

    def _parse_iso_epoch(ts_str: Any) -> float:
        s = str(ts_str or "").strip()
        if not s:
            return 0.0
        try:
            dt = datetime.fromisoformat(s.replace("Z", "+00:00"))
            if dt.tzinfo is None:
                dt = dt.astimezone()
            return dt.timestamp()
        except Exception:
            return 0.0

    last_summary = st.get("last_summary")
    if not is_active:
        winfo = parsed_log.get("wrapper_info") or {}
        if winfo or unity_log:
            newest_app = next((a for a in artifacts if a.get("kind") == "app"), None)
            newest_arc = next((a for a in artifacts if a.get("kind") == "archive"), None)
            exit_code = winfo.get("exit_code")
            ok = (exit_code == 0) if exit_code is not None else bool(parsed_log.get("build_success_marker"))
            cl_val = (newest_app or {}).get("cl") or winfo.get("cl") or parsed_log.get("cl_from_log") or current_cl
            pkg_val = (
                (newest_app or {}).get("package_name")
                or (newest_arc or {}).get("package_name")
                or winfo.get("package_name")
                or (f"XYY_Mac_CL{cl_val}" if cl_val else "上次构建")
            )
            log_iso = ""
            if unity_log and os.path.isfile(unity_log):
                try:
                    log_iso = datetime.fromtimestamp(os.path.getmtime(unity_log)).astimezone().isoformat(timespec="seconds")
                except OSError:
                    log_iso = ""
            synth_fin = str(winfo.get("finished_at") or "")
            if not synth_fin:
                cand_isos = [
                    str((newest_app or {}).get("modified_iso") or ""),
                    str((newest_arc or {}).get("modified_iso") or ""),
                    log_iso,
                ]
                cand_isos.sort(key=_parse_iso_epoch, reverse=True)
                synth_fin = cand_isos[0] if cand_isos else ""
            synth_summary = {
                "success": ok,
                "package_name": pkg_val,
                "cl": cl_val,
                "build_timestamp": (newest_app or newest_arc or {}).get("build_timestamp") or winfo.get("build_timestamp"),
                "mode": winfo.get("mode") or "incremental",
                "thermal": winfo.get("thermal") or "silent",
                "duration_sec": int(winfo.get("duration_sec") or 0),
                "finished_at": synth_fin,
                "app_path": (newest_app or {}).get("path"),
                "archive_path": (newest_arc or {}).get("path"),
                "size_bytes": int((newest_app or newest_arc or {}).get("size_bytes") or 0),
                "log_path": unity_log or None,
                "error_message": None if ok else (f"退出码 {exit_code}" if exit_code is not None else "构建未完成"),
            }
            if not last_summary:
                last_summary = synth_summary
            else:
                last_ep = _parse_iso_epoch(last_summary.get("finished_at"))
                synth_ep = _parse_iso_epoch(synth_fin)
                if synth_ep > last_ep or (synth_ep == 0.0 and last_ep == 0.0 and synth_fin > str(last_summary.get("finished_at") or "")):
                    last_summary = synth_summary

    return {
        "success": True,
        "build_workspace": build_root,
        "unity_dir": unity_dir,
        "workspace_valid": valid,
        "resolved_script_path": resolved_script,
        "current_cl": current_cl,
        "volume": volume,
        "directories": directories,
        "artifacts": artifacts,
        "active_build": active_build_payload,
        "last_summary": last_summary,
        "error": None if valid else "未检测到 Unity 工程结构（缺少 Assets / ProjectSettings / Library）",
    }


# ---------------------------------------------------------------------------
# Symlink-Safe & Active-Build-Guarded Cache Cleanup
# ---------------------------------------------------------------------------

def _assert_safe_contained_target(target_path: str, unity_dir: str) -> str:
    if not target_path:
        raise MacLocalBuildError("清理目标路径为空")
    abs_p = os.path.abspath(os.path.expanduser(target_path))
    if os.path.islink(abs_p):
        raise MacLocalBuildError(f"安全拦截：禁止清理符号链接路径 {abs_p}")
    real_unity = os.path.realpath(unity_dir)
    real_target = os.path.realpath(abs_p)
    try:
        common = os.path.commonpath([real_unity, real_target])
    except ValueError:
        raise MacLocalBuildError(f"安全拦截：目标路径越界 {abs_p}")
    if common != real_unity or real_target == real_unity:
        raise MacLocalBuildError(f"安全拦截：目标路径不在独立构建目录内 {abs_p}")
    # Also ensure no parent symlink along relative path inside unity_dir
    rel = os.path.relpath(abs_p, os.path.abspath(unity_dir))
    if rel.startswith(".."):
        raise MacLocalBuildError(f"安全拦截：禁止跨越工作区边界清理 {abs_p}")
    cur = os.path.abspath(unity_dir)
    for part in rel.split(os.sep):
        if part in ("", "."):
            continue
        cur = os.path.join(cur, part)
        if os.path.islink(cur):
            raise MacLocalBuildError(f"安全拦截：路径中包含符号链接 {cur}")
    return abs_p


def _remove_path_safe(path: str, unity_dir: str) -> int:
    safe_p = _assert_safe_contained_target(path, unity_dir)
    if not os.path.lexists(safe_p):
        return 0
    if os.path.isdir(safe_p):
        _, sz, _ = _dir_size_no_symlinks(safe_p)
        # Double-check inside directory before rmtree that no symlink dir is followed (rmtree never follows symlinks)
        shutil.rmtree(safe_p)
        return sz
    sz = os.path.getsize(safe_p)
    os.unlink(safe_p)
    return sz


def op_mac_build_clean(
    build_workspace: str,
    category: str,
    keep_latest: Optional[int] = None,
    targets: Optional[list[str]] = None,
    share_app_path: str = "",
    confirm_library: bool = False,
) -> dict[str, Any]:
    build_root, unity_dir, _ = resolve_build_workspace(build_workspace)
    if not build_root or not os.path.isdir(unity_dir):
        raise MacLocalBuildError(f"构建工作区目录不存在：{build_workspace}")

    cat = (category or "").strip().lower()
    cat_alias = {
        "players": "old_players",
        "archives": "old_players",
        "ab_cache": "temp_cache",
        "temp_obj": "temp_cache",
        "il2cpp_cache": "temp_cache",
    }
    norm_cat = cat_alias.get(cat, cat)
    if norm_cat not in ("old_players", "logs", "temp_cache", "library"):
        raise MacLocalBuildError(f"未知清理类别：{category}（可选 old_players / logs / temp_cache / library）")

    # MANDATORY ACTIVE-BUILD GUARD
    active_info = detect_active_build(build_root, unity_dir)
    is_active = bool(active_info.get("active"))
    if is_active and norm_cat in ("temp_cache", "library"):
        raise MacLocalBuildError(
            f"检测到构建运行中（PID {active_info.get('pid')}），已锁定保护运行期缓存目录，禁止清理 {norm_cat}"
        )

    if norm_cat == "library" and not confirm_library:
        raise MacLocalBuildError("清理独立 Library 缓存需要二次确认标志（--confirm-library），下次构建将触发全量重导入")

    osx_dir = _resolve_build_osx_dir(build_root, unity_dir)
    real_share = os.path.realpath(share_app_path) if share_app_path else ""

    freed_bytes = 0
    deleted_items: list[str] = []
    skipped_items: list[str] = []

    if targets:
        real_unity = os.path.realpath(unity_dir)
        active_log, active_wrap = _locate_logs(build_root, unity_dir, active_info) if is_active else ("", "")
        active_log_reals = {os.path.realpath(x) for x in (active_log, active_wrap) if x}
        active_protected_prefixes = (
            ("library",),
            ("hybridclrdata",),
            ("temp",),
            ("obj",),
            ("build", "osx", "bundlescache"),
            ("build", "osx", "bundles"),
            ("build", "osx", "playerassets"),
            ("build", "osx", "updateinfo"),
            ("build", "osx", "playerupdate"),
            ("build", "osx", "current"),
        )
        library_protected_prefixes = (
            ("library",),
            ("hybridclrdata",),
        )
        library_temp_exempt_prefixes = (
            ("library", "il2cppbuildcache"),
            ("library", "bee", "artifacts"),
            ("hybridclrdata", "strippedaotdllstempproj"),
        )

        def _starts_with_prefix(parts: tuple[str, ...], prefix: tuple[str, ...]) -> bool:
            return len(parts) >= len(prefix) and parts[:len(prefix)] == prefix

        def _overlaps_prefix(parts: tuple[str, ...], prefix: tuple[str, ...]) -> bool:
            return _starts_with_prefix(parts, prefix) or _starts_with_prefix(prefix, parts)

        validated_targets: list[str] = []
        # Validate every explicit target upfront before deleting anything
        for t in targets:
            safe_t = _assert_safe_contained_target(t, unity_dir)
            real_t = os.path.realpath(safe_t)
            rel_t = os.path.relpath(real_t, real_unity)
            rel_parts = tuple(p.lower() for p in rel_t.split(os.sep) if p and p != ".")

            # Enforce path-based active-build protection regardless of category
            if is_active:
                if real_t in active_log_reals:
                    raise MacLocalBuildError(f"构建运行中，禁止删除正在写入的日志文件：{safe_t}")
                if rel_parts == ("logs",) and any(
                    os.path.commonpath([real_t, alr]) == real_t for alr in active_log_reals
                ):
                    raise MacLocalBuildError(f"构建运行中，禁止删除正在写入的日志目录：{safe_t}")
                if any(_overlaps_prefix(rel_parts, pref) for pref in active_protected_prefixes):
                    raise MacLocalBuildError(
                        f"检测到构建运行中（PID {active_info.get('pid')}），已锁定保护运行期目录，禁止删除：{safe_t}"
                    )

            # Enforce path-based --confirm-library check regardless of category
            is_lib_target = any(_starts_with_prefix(rel_parts, pref) for pref in library_protected_prefixes)
            is_lib_temp_exempt = any(_starts_with_prefix(rel_parts, pref) for pref in library_temp_exempt_prefixes)
            if is_lib_target and not is_lib_temp_exempt and not confirm_library:
                raise MacLocalBuildError("清理独立 Library 缓存需要二次确认标志（--confirm-library），下次构建将触发全量重导入")

            # Enforce running .app guard even when no Unity build is active
            apps_to_check: list[str] = []
            if safe_t.lower().endswith(".app"):
                apps_to_check.append(safe_t)
            else:
                cur_anc = os.path.dirname(safe_t)
                while len(cur_anc) > len(os.path.abspath(unity_dir)):
                    if cur_anc.lower().endswith(".app"):
                        apps_to_check.append(cur_anc)
                        break
                    cur_anc = os.path.dirname(cur_anc)
                if os.path.isdir(safe_t) and not os.path.islink(safe_t):
                    try:
                        with os.scandir(safe_t) as it:
                            for child in it:
                                if child.name.lower().endswith(".app") and child.is_dir(follow_symlinks=False):
                                    apps_to_check.append(child.path)
                    except OSError:
                        pass
            for app_to_check in apps_to_check:
                if mac_lan_dist.list_running_mac_app_pids(app_to_check):
                    raise MacLocalBuildError(f"应用正在运行中，禁止删除：{safe_t}")

            # Enforce LAN-shared .app guard regardless of category
            if real_share:
                try:
                    share_common = os.path.commonpath([real_share, real_t])
                except ValueError:
                    share_common = ""
                if share_common in (real_share, real_t):
                    raise MacLocalBuildError(f"应用正在内网分享中，禁止删除：{safe_t}")

            validated_targets.append(safe_t)

        for safe_t in validated_targets:
            freed_bytes += _remove_path_safe(safe_t, unity_dir)
            deleted_items.append(safe_t)
        return {
            "success": True,
            "category": norm_cat,
            "freed_bytes": freed_bytes,
            "deleted_items": deleted_items,
            "skipped_items": skipped_items,
            "message": f"已清理 {len(deleted_items)} 项，释放 {mac_lan_dist._format_size(freed_bytes)}",
        }

    if norm_cat == "old_players":
        keep_n = 2 if keep_latest is None else max(0, int(keep_latest))
        artifacts = scan_artifacts(build_root, unity_dir, share_app_path=share_app_path)
        apps = [a for a in artifacts if a["kind"] == "app"]
        archives = [a for a in artifacts if a["kind"] == "archive"]

        for idx, item in enumerate(apps):
            p = item["path"]
            rm_target = item.get("package_dir") or p
            if idx < keep_n or item["is_running"] or item["is_lan_shared"]:
                skipped_items.append(rm_target)
                continue
            freed_bytes += _remove_path_safe(rm_target, unity_dir)
            deleted_items.append(rm_target)
            if not item.get("package_dir"):
                meta_p = p + ".build_meta.json"
                if os.path.lexists(meta_p) and not os.path.islink(meta_p):
                    freed_bytes += _remove_path_safe(meta_p, unity_dir)

        for idx, item in enumerate(archives):
            p = item["path"]
            if idx < keep_n:
                skipped_items.append(p)
                continue
            freed_bytes += _remove_path_safe(p, unity_dir)
            deleted_items.append(p)
            stem = re.sub(r"\.(tar\.gz|tgz|zip)$", "", p, flags=re.IGNORECASE)
            for sidecar in (p + ".build_meta.json", stem + ".build_meta.json", stem + ".manifest.json"):
                if os.path.lexists(sidecar) and not os.path.islink(sidecar):
                    freed_bytes += _remove_path_safe(sidecar, unity_dir)

    elif norm_cat == "logs":
        logs_dir = os.path.join(unity_dir, "Logs")
        keep_n = 0 if keep_latest is None else max(0, int(keep_latest))
        active_log, active_wrap = _locate_logs(build_root, unity_dir, active_info) if is_active else ("", "")
        protected_logs = {os.path.realpath(x) for x in (active_log, active_wrap) if x}
        if os.path.isdir(logs_dir) and not os.path.islink(logs_dir):
            log_entries: list[tuple[float, str]] = []
            for name in os.listdir(logs_dir):
                if name.startswith("."):
                    continue
                p = os.path.join(logs_dir, name)
                if os.path.islink(p):
                    skipped_items.append(p)
                    continue
                try:
                    log_entries.append((os.path.getmtime(p), p))
                except OSError:
                    continue
            log_entries.sort(key=lambda x: x[0], reverse=True)
            kept = 0
            for _, p in log_entries:
                if os.path.realpath(p) in protected_logs:
                    skipped_items.append(p)
                    continue
                if kept < keep_n:
                    kept += 1
                    skipped_items.append(p)
                    continue
                freed_bytes += _remove_path_safe(p, unity_dir)
                deleted_items.append(p)

    elif norm_cat == "temp_cache":
        cand_dirs = [
            os.path.join(unity_dir, "Temp"),
            os.path.join(unity_dir, "Obj"),
            os.path.join(osx_dir, "BundlesCache"),
            os.path.join(osx_dir, "Bundles"),
            os.path.join(osx_dir, "PlayerAssets"),
            os.path.join(osx_dir, "UpdateInfo"),
            os.path.join(osx_dir, "PlayerUpdate"),
            os.path.join(osx_dir, "Current"),
            os.path.join(unity_dir, "Library", "Il2cppBuildCache"),
            os.path.join(unity_dir, "Library", "Bee", "artifacts"),
            os.path.join(unity_dir, "HybridCLRData", "StrippedAOTDllsTempProj"),
        ]
        for p in cand_dirs:
            if os.path.lexists(p):
                freed_bytes += _remove_path_safe(p, unity_dir)
                deleted_items.append(p)

    elif norm_cat == "library":
        cand_dirs = [
            os.path.join(unity_dir, "Library"),
            os.path.join(unity_dir, "HybridCLRData"),
        ]
        for p in cand_dirs:
            if os.path.lexists(p):
                freed_bytes += _remove_path_safe(p, unity_dir)
                deleted_items.append(p)

    msg = (
        f"已清理 {len(deleted_items)} 项，释放 {mac_lan_dist._format_size(freed_bytes)}"
        if deleted_items
        else "没有可清理的过期缓存项"
    )
    return {
        "success": True,
        "category": norm_cat,
        "freed_bytes": freed_bytes,
        "deleted_items": deleted_items,
        "skipped_items": skipped_items,
        "message": msg,
    }


# ---------------------------------------------------------------------------
# Thermal Profile Enforcement & Live Switching
# ---------------------------------------------------------------------------

def _apply_pid_policy(pid: int, thermal: str, is_child: bool) -> bool:
    if pid <= 0:
        return False
    # Use reversible taskpolicy -p flags ONLY (avoid one-way renice +15 which non-root cannot undo).
    if thermal == "silent":
        tp_cmd = ["/usr/sbin/taskpolicy", "-b", "-p", str(pid)]
    elif thermal == "balanced":
        if is_child:
            tp_cmd = ["/usr/sbin/taskpolicy", "-B", "-t", "3", "-l", "4", "-p", str(pid)]
        else:
            tp_cmd = ["/usr/sbin/taskpolicy", "-B", "-t", "2", "-l", "3", "-p", str(pid)]
    else:  # full_speed
        tp_cmd = ["/usr/sbin/taskpolicy", "-B", "-t", "0", "-l", "0", "-p", str(pid)]

    try:
        r = subprocess.run(tp_cmd, capture_output=True, text=True, timeout=3, check=False)
        return r.returncode == 0
    except Exception:
        return False


def apply_thermal_to_tree(main_pid: Optional[int], child_pids: list[int], thermal: str) -> list[int]:
    applied: list[int] = []
    if main_pid and main_pid > 0:
        if _apply_pid_policy(main_pid, thermal, is_child=False):
            applied.append(main_pid)
    for cpid in child_pids:
        if cpid and cpid > 0 and cpid != main_pid:
            if _apply_pid_policy(cpid, thermal, is_child=True):
                applied.append(cpid)
    return applied


def op_mac_build_thermal(
    build_workspace: str,
    thermal: str,
    pid: int = 0,
) -> dict[str, Any]:
    norm_thermal = normalize_thermal_profile(thermal)
    build_root, unity_dir, _ = resolve_build_workspace(build_workspace)
    active_info = detect_active_build(build_root, unity_dir) if build_root else {"active": False, "pid": None, "child_pids": []}

    target_main = pid if pid > 0 else active_info.get("pid")
    child_pids: list[int] = list(active_info.get("child_pids") or [])
    if pid > 0 and not child_pids:
        # Collect descendants for explicit PID
        procs = _list_ps_processes()
        cmap: dict[int, list[int]] = {}
        for p in procs:
            cmap.setdefault(p["ppid"], []).append(p["pid"])
        q = [pid]
        seen = {pid}
        while q:
            cur = q.pop(0)
            for ch in cmap.get(cur, []):
                if ch not in seen:
                    seen.add(ch)
                    child_pids.append(ch)
                    q.append(ch)

    if not target_main:
        raise MacLocalBuildError("当前未检测到运行中的构建进程，无法切换降噪档位")

    applied = apply_thermal_to_tree(target_main, child_pids, norm_thermal)
    # Verify actual kernel PRI: macOS XNU rejects un-backgrounding processes spawned with `taskpolicy -b <cmd>`
    actual_pri = _read_pid_pri(target_main)
    locked_in_bg = bool(applied) and norm_thermal != "silent" and actual_pri is not None and actual_pri <= 4

    st = _load_state()
    st["thermal_profile"] = "silent" if locked_in_bg else norm_thermal
    if active_info.get("pid"):
        st["active_pid"] = active_info.get("pid")
    if active_info.get("wrapper_pid"):
        st["active_wrapper_pid"] = active_info.get("wrapper_pid")
    _save_state(st)

    label = THERMAL_LABELS[norm_thermal]
    if locked_in_bg:
        return {
            "success": False,
            "thermal": "silent",
            "label": THERMAL_LABELS["silent"],
            "main_pid": target_main,
            "applied_pids": applied,
            "message": f"内核拒绝提权（PID {target_main} 启动时已被锁死在静音档 PRI={actual_pri}）；已修复脚本，下轮构建起支持实时升降档",
        }

    msg = (
        f"已切换为「{label}」（作用于 {len(applied)} 个进程 · PRI={actual_pri}）"
        if applied and actual_pri is not None
        else (
            f"已切换为「{label}」（作用于 {len(applied)} 个进程）"
            if applied
            else f"原构建进程已结束，已将默认档位保存为「{label}」"
        )
    )
    return {
        "success": True,
        "thermal": norm_thermal,
        "label": label,
        "main_pid": target_main,
        "applied_pids": applied,
        "message": msg,
    }


def op_mac_build_stop(
    build_workspace: str,
    pid: int = 0,
    force: bool = False,
) -> dict[str, Any]:
    build_root, unity_dir, _ = resolve_build_workspace(build_workspace)
    active_info = detect_active_build(build_root, unity_dir) if build_root else {"active": False, "tree_pids": []}
    tree_pids: list[int] = list(active_info.get("tree_pids") or [])
    if pid > 0 and pid not in tree_pids:
        tree_pids.insert(0, pid)
    if not tree_pids:
        return {"success": True, "killed": 0, "message": "当前没有运行中的构建进程"}

    sig = signal.SIGKILL if force else signal.SIGTERM
    killed = 0
    # Terminate children first, then wrapper/Unity
    for p in reversed(tree_pids):
        try:
            os.kill(p, sig)
            killed += 1
        except OSError:
            pass
    return {
        "success": True,
        "killed": killed,
        "pids": tree_pids,
        "message": f"已向构建进程树（{killed} 个进程）发送 {'SIGKILL' if force else 'SIGTERM'}",
    }


# ---------------------------------------------------------------------------
# Build Runner & F14 Archiver
# ---------------------------------------------------------------------------

def _package_output_archive(
    app_path: str,
    archives_dir: str,
    package_name: str,
    cl: str,
    build_ts: str,
    mode: str,
    thermal: str,
    emitter: Any = None,
) -> tuple[str, dict[str, Any]]:
    os.makedirs(archives_dir, exist_ok=True)
    # Write sidecar next to .app first so mac_lan_dist picks it up automatically too
    app_meta = {
        "package_name": package_name,
        "cl": cl,
        "build_timestamp": build_ts,
        "mode": mode,
        "thermal": thermal,
        "created_at": _fmt_iso_local(),
    }
    app_meta_path = app_path + ".build_meta.json"
    with open(app_meta_path + ".tmp", "w", encoding="utf-8") as f:
        json.dump(app_meta, f, ensure_ascii=False, indent=2)
    os.replace(app_meta_path + ".tmp", app_meta_path)

    manifest, archive_path = mac_lan_dist._package_app_for_lan_host(
        app_path=app_path,
        share_dir=archives_dir,
        force_repack=True,
        cl=cl,
        build_timestamp=build_ts,
        package_name=package_name,
        emitter=emitter,
    )
    # Write named manifest & build_meta sidecars alongside archive
    named_manifest_path = os.path.join(archives_dir, f"{package_name}.manifest.json")
    with open(named_manifest_path + ".tmp", "w", encoding="utf-8") as f:
        json.dump(manifest, f, ensure_ascii=False, indent=2)
    os.replace(named_manifest_path + ".tmp", named_manifest_path)

    arc_meta_path = archive_path + ".build_meta.json"
    with open(arc_meta_path + ".tmp", "w", encoding="utf-8") as f:
        json.dump({**app_meta, "archive": os.path.basename(archive_path), "sha256": manifest.get("sha256", "")}, f, ensure_ascii=False, indent=2)
    os.replace(arc_meta_path + ".tmp", arc_meta_path)
    return archive_path, manifest


def op_mac_build_run(
    build_workspace: str,
    source_workspace: str = "",
    script_path: str = "",
    mode: str = "incremental",
    thermal: str = "silent",
    cl: str = "",
    build_timestamp: str = "",
    tag: str = "",
    extra_args: str = "",
    emitter: Any = None,
    cancel_evt: Optional[threading.Event] = None,
) -> dict[str, Any]:
    build_root, unity_dir, valid = resolve_build_workspace(build_workspace)
    if not build_root or not valid:
        raise MacLocalBuildError(f"无效的 Mac 构建工作区：{build_workspace}")

    norm_mode = (mode or "incremental").strip().lower()
    if norm_mode not in ("incremental", "full"):
        raise MacLocalBuildError(f"不支持的构建模式：{mode}（可选 incremental / full）")
    norm_thermal = normalize_thermal_profile(thermal)

    # Active-build guard (prevent concurrent build on same workspace)
    active_info = detect_active_build(build_root, unity_dir)
    if active_info.get("active"):
        raise MacLocalBuildError(f"当前工作区已有构建正在运行（PID {active_info.get('pid')}），请勿重复启动")

    resolved_cl = (cl or "").strip() or (resolve_p4_cl(source_workspace) or "")
    if not resolved_cl:
        raise MacLocalBuildError("未能获取 P4 CL 号（请在配置中指定源码工作区或传入 --cl）")

    bts = re.sub(r"[^0-9_]", "", (build_timestamp or "").strip())
    if not re.fullmatch(r"\d{8}_\d{4}", bts):
        bts = datetime.now().strftime("%Y%m%d_%H%M")
    package_name = mac_lan_dist.format_xyy_package_name(resolved_cl, bts)
    run_tag = (tag or "").strip() or f"build_{bts}"

    resolved_script = resolve_script_path(build_root, unity_dir, script_path)
    logs_dir = os.path.join(unity_dir, "Logs")
    os.makedirs(logs_dir, exist_ok=True)
    unity_log = os.path.join(logs_dir, f"{run_tag}_player_osx.log")
    wrap_log = os.path.join(logs_dir, f"{run_tag}_wrapper.log")

    clean_flag = "true" if norm_mode == "full" else "false"
    user_extra_params = ""
    if extra_args and extra_args.strip():
        ea = extra_args.strip()
        if not ea.startswith(","):
            ea = "," + ea
        user_extra_params = ea
    extra_params = f",dev_version={resolved_cl},clean_build_cache={clean_flag}{user_extra_params}"

    env = os.environ.copy()
    env["XYY_BUILD_MODE"] = norm_mode
    env["XYY_THERMAL_PROFILE"] = norm_thermal
    env["XYY_PACKAGE_NAME"] = package_name
    env["XYY_BUILD_CL"] = resolved_cl
    env["XYY_BUILD_TS"] = bts
    env["XYY_BUILD_TAG"] = run_tag
    env["XYY_CLEAN_BUILD_CACHE"] = clean_flag
    env["XYY_BUILD_PROJECT_PATH"] = unity_dir
    if source_workspace and source_workspace.strip():
        env["XYY_SOURCE_WORKSPACE"] = os.path.abspath(os.path.expanduser(source_workspace.strip()))

    if resolved_script:
        if not os.path.isfile(resolved_script):
            raise MacLocalBuildError(f"构建脚本不存在：{resolved_script}")
        raw_cmd = ["/bin/bash", resolved_script, run_tag, extra_params]
    else:
        if not os.path.isfile(DEFAULT_UNITY_BINARY):
            raise MacLocalBuildError(f"未找到构建脚本且默认 Unity 不存在：{DEFAULT_UNITY_BINARY}")
        base_kv = [
            "perform_type=3",
            "build_type=2",
            "updatable=0",
            "build_bundles=true",
            "build_app_name=Summer",
            "build_abi=arm64",
            "hotupdate_script=true",
            "major_version=0",
            "minor_version=0",
            "branch_name=dev_program",
            "region_name=cn",
            "channel_name=tz",
            "build_host=localhost",
        ]
        if "dev_version=" not in user_extra_params:
            base_kv.append(f"dev_version={resolved_cl}")
        if "clean_build_cache=" not in user_extra_params:
            base_kv.append(f"clean_build_cache={clean_flag}")
        params = "parameters:" + ",".join(base_kv) + user_extra_params
        raw_cmd = [
            DEFAULT_UNITY_BINARY,
            "-batchmode",
            "-quit",
            "-projectPath",
            unity_dir,
            "-buildTarget",
            "OSXUniversal",
            "-logFile",
            unity_log,
            "-executeMethod",
            "summer.editor.PerformBuilder.CommandLineBuildApp",
            params,
        ]

    # Always spawn normally (PRI=31, NI=0) and apply reversible `taskpolicy -b -p` afterward,
    # never `taskpolicy -b <cmd>` which permanently clamps PRI=4 in XNU.
    launch_cmd = raw_cmd

    started_iso = _fmt_iso_local()
    t0 = time.monotonic()
    if emitter:
        emitter.emit("state", phase="running")
        emitter.log("INFO", f"开始 Mac 构建：{package_name}（{norm_mode} · {THERMAL_LABELS[norm_thermal]}）")
        emitter.emit(
            "progress",
            phase="asset_import",
            phase_label="资产导入",
            fraction=0.01,
            package_name=package_name,
            cl=resolved_cl,
            thermal=norm_thermal,
        )

    wrap_fh = open(wrap_log, "a", encoding="utf-8") if not resolved_script else None
    if wrap_fh:
        wrap_fh.write(f"[{run_tag}] START={started_iso} PKG={package_name}\n")
        wrap_fh.flush()

    proc = subprocess.Popen(
        launch_cmd,
        cwd=build_root,
        env=env,
        stdout=wrap_fh if wrap_fh else subprocess.DEVNULL,
        stderr=subprocess.STDOUT if wrap_fh else subprocess.DEVNULL,
        stdin=subprocess.DEVNULL,
        start_new_session=True,
    )

    state_obj = _load_state()
    state_obj.update({
        "launched_by_helper": True,
        "active_wrapper_pid": proc.pid,
        "active_pid": proc.pid,
        "thermal_profile": norm_thermal,
        "cl": resolved_cl,
        "build_timestamp": bts,
        "package_name": package_name,
        "started_at": started_iso,
    })
    _save_state(state_obj)

    # Apply initial thermal policy to spawned pid
    _apply_pid_policy(proc.pid, norm_thermal, is_child=False)

    last_line_count = 0
    last_phase = ""
    last_frac = -1.0
    last_thermal_check = 0.0

    try:
        while proc.poll() is None:
            if cancel_evt and cancel_evt.is_set():
                # User cancelled streaming monitor; wait - should cancel stop the build or detach?
                # If mac-build-run is explicitly cancelled via SIGTERM/SIGINT, leave detached build intact unless mac-build-stop is called.
                break

            now = time.monotonic()
            cur_active = detect_active_build(build_root, unity_dir)
            if now - last_thermal_check >= 2.0:
                last_thermal_check = now
                cur_thermal = _load_state().get("thermal_profile") or norm_thermal
                if cur_thermal in THERMAL_LABELS:
                    main_p = cur_active.get("pid") or proc.pid
                    ch_pids = cur_active.get("child_pids") or []
                    apply_thermal_to_tree(main_p, ch_pids, cur_thermal)

            if os.path.isfile(unity_log):
                parsed = parse_build_log(unity_log, wrapper_log=wrap_log, active_info=cur_active, tail_lines=80)
                if emitter:
                    cur_tail = parsed["log_tail"]
                    if len(cur_tail) > 0:
                        # Emit progress whenever phase/fraction updates
                        if parsed["phase"] != last_phase or abs(parsed["fraction"] - last_frac) >= 0.01:
                            last_phase = parsed["phase"]
                            last_frac = parsed["fraction"]
                            emitter.emit(
                                "progress",
                                phase=parsed["phase"],
                                phase_label=parsed["phase_label"],
                                fraction=parsed["fraction"],
                                current_file=parsed.get("current_item", ""),
                                package_name=package_name,
                                cl=resolved_cl,
                                elapsed_sec=int(now - t0),
                            )
                        # Stream newly appended lines
                        try:
                            with open(unity_log, "r", encoding="utf-8", errors="replace") as lf:
                                all_lines = lf.read().splitlines()
                            if len(all_lines) > last_line_count:
                                new_lines = all_lines[last_line_count:]
                                last_line_count = len(all_lines)
                                for ln in new_lines[-20:]:
                                    if ln.strip():
                                        emitter.log("RAW", ln)
                        except OSError:
                            pass

            time.sleep(1.5)
    finally:
        if wrap_fh:
            rc_tmp = proc.poll()
            if rc_tmp is not None:
                wrap_fh.write(f"[{run_tag}] END={_fmt_iso_local()} EXIT_CODE={rc_tmp} ELAPSED_SEC={int(time.monotonic() - t0)}\n")
            wrap_fh.close()

    rc = proc.poll()
    if rc is None:
        # Detached without waiting for completion
        return {
            "success": True,
            "detached": True,
            "pid": proc.pid,
            "package_name": package_name,
            "cl": resolved_cl,
            "build_timestamp": bts,
            "message": f"构建在后台继续运行（PID {proc.pid}）",
        }

    elapsed = int(time.monotonic() - t0)
    osx_dir = _resolve_build_osx_dir(build_root, unity_dir)
    packages_dir = os.path.join(osx_dir, "Packages")
    players_dir = os.path.join(osx_dir, "Players")
    archives_dir = os.path.join(osx_dir, "Archives")

    # Prefer the versioned, signed .app staged by run_osx_build.sh in Build/OSX/Packages/<package_name>/
    staged_app_path = ""
    staged_pkg_dir = os.path.join(packages_dir, package_name)
    if os.path.isdir(staged_pkg_dir) and not os.path.islink(staged_pkg_dir):
        for n in sorted(os.listdir(staged_pkg_dir)):
            cand = os.path.join(staged_pkg_dir, n)
            if n.endswith(".app") and os.path.isdir(cand) and not os.path.islink(cand):
                staged_app_path = cand
                break

    app_path = staged_app_path
    if not app_path and os.path.isdir(players_dir):
        apps = [
            os.path.join(players_dir, n)
            for n in os.listdir(players_dir)
            if n.endswith(".app") and os.path.isdir(os.path.join(players_dir, n))
        ]
        if apps:
            apps.sort(key=lambda p: os.path.getmtime(p), reverse=True)
            app_path = apps[0]

    archive_path = ""
    size_bytes = 0
    if rc == 0 and staged_app_path:
        # run_osx_build.sh already staged & ad-hoc signed Packages/<package_name>/*.app;
        # skip redundant 20GB Archives/*.tar.gz compression (LAN Host builds its own cache on demand).
        _, size_bytes, _ = _dir_size_no_symlinks(staged_app_path)
    elif rc == 0 and app_path:
        if emitter:
            emitter.emit(
                "progress",
                phase="archive",
                phase_label="归档",
                fraction=0.94,
                package_name=package_name,
                cl=resolved_cl,
                elapsed_sec=elapsed,
            )
            emitter.log("INFO", f"正在归档 {os.path.basename(app_path)} -> {package_name}.tar.gz")
        archive_path, arc_manifest = _package_output_archive(
            app_path=app_path,
            archives_dir=archives_dir,
            package_name=package_name,
            cl=resolved_cl,
            build_ts=bts,
            mode=norm_mode,
            thermal=_load_state().get("thermal_profile") or norm_thermal,
            emitter=emitter,
        )
        size_bytes = int(arc_manifest.get("size") or 0)
        if not size_bytes:
            _, size_bytes, _ = _dir_size_no_symlinks(app_path)
    elif app_path:
        _, size_bytes, _ = _dir_size_no_symlinks(app_path)

    success = (rc == 0) and bool(app_path)
    err_msg = None
    if not success:
        if rc != 0:
            err_msg = f"构建脚本退出异常（exit={rc}），请查看 {unity_log}"
        else:
            err_msg = f"构建返回 0 但未在 {players_dir} 找到产出的 .app"

    summary = {
        "success": success,
        "package_name": package_name,
        "cl": resolved_cl,
        "build_timestamp": bts,
        "mode": norm_mode,
        "thermal": _load_state().get("thermal_profile") or norm_thermal,
        "duration_sec": elapsed,
        "finished_at": _fmt_iso_local(),
        "app_path": app_path or None,
        "archive_path": archive_path or None,
        "size_bytes": size_bytes,
        "log_path": unity_log,
        "error_message": err_msg,
    }
    st = _load_state()
    st["launched_by_helper"] = False
    st["active_pid"] = None
    st["active_wrapper_pid"] = None
    st["last_summary"] = summary
    _save_state(st)

    if emitter:
        if success:
            emitter.emit("progress", phase="archive", phase_label="归档", fraction=1.0, package_name=package_name, cl=resolved_cl, elapsed_sec=elapsed)
            emitter.log("OK", f"构建成功：{package_name}（耗时 {elapsed}s）")
            emitter.emit("result", success=True, message=f"构建完成：{package_name}", app_path=app_path, archive_path=archive_path, package_name=package_name, cl=resolved_cl, build_timestamp=bts)
        else:
            emitter.log("FAIL", err_msg or "构建失败")
            emitter.emit("result", success=False, error=err_msg, message=err_msg or "构建失败")

    return {
        "success": success,
        "package_name": package_name,
        "cl": resolved_cl,
        "build_timestamp": bts,
        "app_path": app_path,
        "archive_path": archive_path,
        "duration_sec": elapsed,
        "summary": summary,
        "error": err_msg,
        "message": f"构建完成：{package_name}" if success else (err_msg or "构建失败"),
    }
