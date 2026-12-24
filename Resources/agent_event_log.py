#!/usr/bin/env python3
"""
Shared lightweight JSONL event bridge for external Agent / Terminal CLI calls.

When XYY_Mac_Helper itself spawns a Python CLI child process, it sets
`XYY_HELPER_INTERNAL=1` in the child environment so this module becomes a pure
no-op (preventing duplicate echoed logs inside Helper UI).

When an external Agent or terminal user runs `xyy_psp.py`, `xyy-export`, or
`xyy-submit`, events are appended line-by-line (with immediate flush) to:
    ~/Library/Caches/XYY_Mac_Helper/agent_cli_events.jsonl
so the running XYY_Mac_Helper app can tail and render `[Agent]` logs in real
time and refresh module status upon completion.
"""
from __future__ import annotations

import json
import os
import threading
import time
from typing import Any, Optional

EVENT_CACHE_DIR = os.path.expanduser("~/Library/Caches/XYY_Mac_Helper")
EVENT_LOG_PATH = os.path.join(EVENT_CACHE_DIR, "agent_cli_events.jsonl")
MAX_BYTES_BEFORE_TRIM = 400 * 1024  # ~400 KB (~2000+ lines)
MAX_LINES = 2000
KEEP_LINES = 1200

_WRITE_LOCK = threading.Lock()


def is_internal_helper_call() -> bool:
    return os.environ.get("XYY_HELPER_INTERNAL", "").strip() == "1"


def _trim_if_needed(path: str) -> None:
    try:
        if os.path.getsize(path) <= MAX_BYTES_BEFORE_TRIM:
            return
        with open(path, "r", encoding="utf-8", errors="replace") as f:
            lines = f.readlines()
        if len(lines) <= MAX_LINES:
            return
        tail = lines[-KEEP_LINES:]
        tmp = f"{path}.trim.{os.getpid()}.tmp"
        with open(tmp, "w", encoding="utf-8") as tf:
            tf.writelines(tail)
            tf.flush()
        os.replace(tmp, path)
    except Exception:
        pass


def emit_agent_event(
    module: str,
    action: str,
    event: str = "log",
    level: str = "INFO",
    message: str = "",
    server: str = "",
    success: Optional[bool] = None,
    extra: Optional[dict[str, Any]] = None,
) -> None:
    """Append one JSONL event for external CLI runs. Never raises."""
    if is_internal_helper_call():
        return
    try:
        payload: dict[str, Any] = {
            "ts": time.strftime("%H:%M:%S"),
            "epoch": round(time.time(), 3),
            "pid": os.getpid(),
            "module": module,
            "action": action,
            "event": event,
            "level": level,
            "message": message,
        }
        if server:
            payload["server"] = server
        if success is not None:
            payload["success"] = bool(success)
        if extra:
            for k, v in extra.items():
                if k not in payload and v is not None:
                    payload[k] = v

        line = json.dumps(payload, ensure_ascii=False) + "\n"
        with _WRITE_LOCK:
            os.makedirs(EVENT_CACHE_DIR, exist_ok=True)
            with open(EVENT_LOG_PATH, "a", encoding="utf-8") as f:
                f.write(line)
                f.flush()
            _trim_if_needed(EVENT_LOG_PATH)
    except Exception:
        pass
