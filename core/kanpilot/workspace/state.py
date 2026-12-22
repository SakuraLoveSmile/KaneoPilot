"""The manual track's two ``settings`` keys (protocol §5.35.2) and nothing else.

Kept apart from the scan so that the inbox, which every desktop heartbeat reads, loads
neither the collector nor its rules.
"""

from __future__ import annotations

import functools
import hashlib
from pathlib import Path
from typing import Any, Dict, Optional

from .. import db

CONFIG_KEY = "workspace_config"
SNAPSHOT_KEY = "workspace_snapshot"
STALE_SECONDS = 180
_PACKAGE = Path(__file__).resolve().parent
_META = ("core_version", "error", "error_at", "links_file")


@functools.lru_cache(maxsize=1)
def core_version() -> str:
    """Fingerprint of the judging code: a snapshot written by other code is stale."""
    digest = hashlib.sha256()
    for path in sorted(_PACKAGE.glob("*.py")) + [_PACKAGE / "skill_bridge.mjs"]:
        try:
            data = path.read_bytes()
        except OSError:
            continue
        digest.update(path.name.encode("utf-8") + b"\0" + data + b"\0")
    return digest.hexdigest()[:12]


def config_for(conn) -> Dict[str, Any]:
    raw = db.get_setting(conn, CONFIG_KEY, {})
    raw = raw if isinstance(raw, dict) else {}
    visible = raw.get("visible") if isinstance(raw.get("visible"), dict) else {}
    return {"links_file": raw.get("links_file") if isinstance(raw.get("links_file"), str) else None,
            "node_path": raw.get("node_path") if isinstance(raw.get("node_path"), str) else None,
            "visible": {k: v for k, v in visible.items() if isinstance(k, str) and isinstance(v, bool)}}


def _number(value: Any) -> bool:
    return isinstance(value, (int, float)) and not isinstance(value, bool)


def read(conn, now: int) -> Dict[str, Any]:
    """The stored snapshot as every read command sees it; never scans (§5.35.3)."""
    links_file = config_for(conn)["links_file"]
    raw = db.get_setting(conn, SNAPSHOT_KEY) if links_file is not None else None
    stored = raw if isinstance(raw, dict) and raw.get("links_file") == links_file else {}
    scanned_at = stored.get("scanned_at") if _number(stored.get("scanned_at")) else None
    age = max(0, int((now - scanned_at) / 1000)) if scanned_at is not None else None
    return {"configured": links_file is not None,
            "snapshot": {k: v for k, v in stored.items() if k not in _META} if scanned_at is not None else None,
            "scanned_at": scanned_at, "age_seconds": age,
            "stale": links_file is not None and (age is None or age > STALE_SECONDS
                                                 or stored.get("core_version") != core_version()),
            "error": stored.get("error")}


def store(conn, snapshot: Optional[Dict[str, Any]], error: Optional[str], now: int, links_file: str) -> bool:
    """Write one scan's result. False when it lost: a newer scan is stored, or the links file changed meanwhile."""
    with db.write_txn(conn):
        if config_for(conn)["links_file"] != links_file:
            return False
        current = db.get_setting(conn, SNAPSHOT_KEY)
        current = current if isinstance(current, dict) and current.get("links_file") == links_file else None
        if current is not None and _number(current.get("scanned_at")) and current["scanned_at"] > now:
            return False
        if snapshot is not None:
            value = {**snapshot, "core_version": core_version(), "links_file": links_file, "error": None}
        else:  # keep the last good projection, mark why it is not fresh
            base = current or {"version": 2, "scanned_at": None, "core_version": None, "links_file": links_file}
            value = {**base, "error": error, "error_at": now}
        db.set_setting(conn, SNAPSHOT_KEY, value)
    return True
