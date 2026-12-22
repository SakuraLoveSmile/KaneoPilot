"""Manual-track workspace commands (protocol §5.35.3).

``workspace-view`` is read-only, ``workspace-scan`` writes only the ``workspace_snapshot``
setting and ``set-workspace-config`` only ``workspace_config``. Nothing here imports the engine.
"""

from __future__ import annotations

import os
import time
from typing import Any, Dict, Optional

from .. import db, util
from . import bridge, scan, state
from .projection import counts, for_project


def _file(value: Optional[str], field: str, executable: bool) -> Optional[str]:
    if value is None:
        return None
    if not os.path.isabs(value):
        raise util.bad_request(f"{field} 必须是绝对路径")
    if not os.path.isfile(value):
        raise util.bad_request(f"{field} 指向的文件不存在")
    if executable and not os.access(value, os.X_OK):
        raise util.bad_request(f"{field} 不可执行")
    return value


def cmd_set_workspace_config(ctx, payload):
    updates: Dict[str, Any] = {}
    if "links_file" in payload:
        updates["links_file"] = _file(payload["links_file"], "links_file", executable=False)
    if "node_path" in payload:
        updates["node_path"] = _file(payload["node_path"], "node_path", executable=True)
    visible = payload.get("visible", {})
    for key, value in visible.items():
        if not key or not (value is None or isinstance(value, bool)):
            raise util.bad_request("visible 的键是项目编号，值只能是 true、false 或 null")
    with db.write_txn(ctx.conn):
        config = state.config_for(ctx.conn)
        config.update(updates)
        for key, value in visible.items():
            if value is None:
                config["visible"].pop(key, None)
            else:
                config["visible"][key] = value
        db.set_setting(ctx.conn, state.CONFIG_KEY, config)
    return {"config": config}


def _now_ms(ctx) -> int:
    return int(ctx.now.timestamp() * 1000)


def cmd_workspace_scan(ctx, payload):
    config = state.config_for(ctx.conn)
    if config["links_file"] is None:
        return {"configured": False, "scanned_at": None, "took_ms": 0, "counts": None, "error": "还没配置 links.json",
                "stored": False}
    now = _now_ms(ctx)
    started = time.monotonic()
    snapshot, error = scan.run_scan(config, now)
    took = int((time.monotonic() - started) * 1000)
    stored = state.store(ctx.conn, snapshot, error, now, config["links_file"])
    return {"configured": True, "scanned_at": now if snapshot is not None else None, "took_ms": took,
            "counts": counts(snapshot) if snapshot is not None else None, "error": error, "stored": stored}


def cmd_workspace_view(ctx, payload):
    view = {"config": state.config_for(ctx.conn), **state.read(ctx.conn, _now_ms(ctx))}
    project_id = payload.get("project_id")
    if project_id is not None and view["snapshot"] is not None:
        view["snapshot"] = for_project(view["snapshot"], project_id)
        if view["snapshot"] is None:
            raise util.KanpilotError("not_found", "工作区里没有这个项目")
    return view


def doctor_check(ctx) -> Dict[str, Any]:
    """``doctor``'s ``workspace`` row (§5.35.6): the stored result and the files it needs; never scans.

    Fails only when the board cannot be trusted: links.json gone, the last scan failed, the skill
    could not be read. Not configured, or a links file without a skill, is information.
    """
    config = state.config_for(ctx.conn)
    links_file = config["links_file"]
    if links_file is None:
        return {"name": "workspace", "ok": True, "detail": "没配置手动轨工作区"}
    view = state.read(ctx.conn, _now_ms(ctx))
    skill_error = (view["snapshot"] or {}).get("skill_error")
    problems = []
    if not os.path.isfile(links_file):
        problems.append("links.json 不在了")
    if view["error"]:
        problems.append(f"最近一次扫描失败：{view['error']}")
    if skill_error and skill_error != bridge.NO_SKILL:
        problems.append(skill_error)
    if view["scanned_at"] is None:
        facts = "还没扫描过"
    else:
        facts = f"{view['age_seconds']} 秒前扫描" + ("（已过期）" if view["stale"] else "")
        if skill_error == bridge.NO_SKILL:
            facts += f"；{skill_error}"
    facts += f"；node {bridge.find_node(config['node_path']) or '没找到'}"
    return {"name": "workspace", "ok": not problems, "detail": "；".join([*problems, facts])}
