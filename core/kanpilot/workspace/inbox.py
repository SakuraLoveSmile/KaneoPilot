"""The manual track in the needs-you inbox (protocol §5.35.5).

``attention-list`` carries ``manual``: the stored snapshot turned into the rows flow-board
shows under 「等你处理」, followed by its two folded lists (records waiting to be tried,
branches left behind). Labels, sentences and order follow flow-board's page, so the desktop
and the phone only render. Reads the snapshot; never scans, never writes.
"""

from __future__ import annotations

import hashlib
import os
from typing import Any, Dict, List, Optional

from . import state

RECENT_DAYS = 14  # older records often kept 「待体验」 after the work was done
FIELDS = ("manual_id", "kind", "label", "project_id", "project_name", "title", "stage", "who", "next", "since", "days",
          "recent", "prompt", "model", "path", "rel", "branch", "lane", "plan_tier")
_EXECUTION = {"doing": "已开工", "review": "待复核", "reviewing": "独立复核", "accepting": "独立验收", "accept": "待体验", "land": "收尾"}
_STATE = {"todo": "未开始", "doing": "实现中", "accept": "待体验", "done": "已验收", "ended": "已结束", "paused": "已暂停",
          "deferred": "已后移", "unknown": "没认出"}


def _row(kind: str, key: str, **fields: Any) -> Dict[str, Any]:
    row = dict.fromkeys(FIELDS)
    row.update(fields, kind=kind, manual_id=f"man_{kind}_{hashlib.sha1(key.encode('utf-8')).hexdigest()[:12]}")
    if row["since"] is not None:
        row["since"] = int(row["since"])  # file times carry fractions of a millisecond
    return row


def _package(pkg: Dict[str, Any], project_name: Optional[str]) -> Dict[str, Any]:
    judge, land = pkg["who"] == "decide", pkg["stage"] == "land"
    if land:
        label = "收尾"
    elif not judge:
        label = "派活"
    elif pkg["stage"] == "gate":
        label = "定稿"
    else:
        label = "结论" if len(pkg.get("records") or []) > 1 else "签字"
    text = pkg["next"] + (f"：{pkg['detail']}" if pkg.get("detail") else "")
    if pkg.get("blocked_by"):
        text += f"；开工要等「{'」「'.join(pkg['blocked_by'])}」签字"
    return _row("package", pkg["id"], label=label, project_id=pkg.get("project_id"), project_name=project_name,
                title=pkg.get("title"), stage=pkg["stage"], who=pkg["who"], next=text, since=pkg.get("since"), days=pkg.get("days"),
                prompt=None if judge else pkg.get("prompt"), model=pkg.get("model"), path=pkg.get("dir"))


def _planned(card: Dict[str, Any], project_name: Optional[str]) -> Dict[str, Any]:
    execution = card.get("execution") or {}
    return _row("planned", f"{card['roadmap_id']}\0{card['id']}", label=_EXECUTION.get(execution.get("state"), "下一步"),
                project_id=card.get("project_id"), project_name=project_name, title=card.get("title"), stage=execution.get("state"),
                next=card.get("next"), since=execution.get("at"), prompt=card.get("prompt"), model=card.get("model"),
                path=card.get("path"))


def _plan_done(road: Dict[str, Any], project_name: Optional[str]) -> Dict[str, Any]:
    return _row("plan_done", road["id"], label="排计划", project_id=road.get("project_id"), project_name=project_name,
                title=f"{road.get('title') or road['id']}的计划都做完了", who="decide", next="计划里的项都已验收、收好，下一批还没写进计划。",
                path=road.get("path"))


def _trial(record: Dict[str, Any]) -> Dict[str, Any]:
    days = record.get("days")
    return _row("trial", record["path"], label="待体验", project_id=record.get("project_id"), project_name=record.get("project"),
                title=record.get("title"), who="decide", since=record.get("at"), days=days,
                recent=days is not None and days <= RECENT_DAYS, path=record["path"], rel=record.get("rel"),
                branch=record.get("branch"), lane=record.get("lane"), plan_tier=record.get("plan_tier"))


def leftover_text(left: Dict[str, Any]) -> str:
    dirty, files, task = left.get("dirty"), left.get("files") or [], left.get("task")
    parts = []
    if left.get("unpushed"):
        parts.append(f"{left['unpushed']} 个提交没推送到 {left.get('upstream')}")
    if dirty:
        names = f"（{'、'.join(files)}{' 等' if dirty > len(files) else ''}）" if left.get("main") and files else ""
        parts.append(f"{dirty} 个文件没提交{names}")
    if left.get("unique"):
        parts.append(f"{left['unique']} 个提交不在主分支上")
    if not left.get("main") and not dirty and not left.get("unique"):
        parts.append("已合入，工作树还在" if left.get("path") else "已合入，分支没删")
    if task:
        parts.append(f"对应 {task['name']}（{_STATE.get(task['state'], task['state'])}）")
    if left.get("design_files"):
        parts.append(f"带着设计包 {left['design_files']} 个文件，推送前要拿掉")
    if left.get("odd_upstream"):
        parts.append(f"跟踪的远程是 {left.get('upstream')}")
    return "，".join(parts)


def _leftover(left: Dict[str, Any]) -> Dict[str, Any]:
    # A main branch can be both uncommitted and unpushed: two rows, so the key says which.
    key = f"{left['repo_path']}\0{left['branch']}\0{'push' if left.get('unpushed') else ''}"
    return _row("leftover", key, label="没收好", project_id=left.get("project_id"), project_name=left["repo"], title=left["branch"],
                next=leftover_text(left), since=left.get("at"), path=left.get("path") or left["repo_path"], branch=left["branch"])


def rows(snapshot: Dict[str, Any]) -> List[Dict[str, Any]]:
    """The plan's next items first, then finished plans, packages (cleanup-only ones last), trials, leftovers."""
    names = {key: entry["name"] for key, entry in snapshot["visibility"].items()}
    packages = {pkg["id"]: pkg for pkg in snapshot["open"] + snapshot["signed"]}

    def name(pkg: Optional[Dict[str, Any]]) -> Optional[str]:
        repo = (pkg or {}).get("repo")
        return names.get((pkg or {}).get("project_id")) or (os.path.basename(repo.rstrip("/")) if repo else None)

    waiting = [packages[key] for key in snapshot["waiting"]]
    out = [_package(pkg, name(pkg)) for pkg in waiting]
    planned = [(card, _planned(card, name(packages.get(card["roadmap_id"])))) for card in snapshot["planned"]]
    tidy = [pkg["stage"] == "land" and all(i["kind"] == "cleanup" for i in pkg.get("landing") or []) for pkg in waiting]
    cut = tidy.index(True) if True in tidy else len(out)
    out[cut:cut] = [row for card, row in planned if row["stage"] == "land"]
    finished = [_plan_done(road, name(packages.get(road["id"]))) for road in snapshot["roadmaps"] if road["end"] == "finished"]
    return ([row for card, row in planned if row["stage"] != "land"] + finished + out
            + [_trial(record) for record in snapshot["trials"]] + [_leftover(left) for left in snapshot["leftovers"]])


def counts(items: List[Dict[str, Any]], snapshot: Optional[Dict[str, Any]]) -> Dict[str, int]:
    """``todo`` is flow-board's 「等你处理」 number; trials and leftovers are folded and counted apart."""
    of = {kind: sum(1 for item in items if item["kind"] == kind) for kind in ("package", "planned", "plan_done", "trial", "leftover")}
    left = snapshot["leftovers"] if items and snapshot is not None else []
    return {"todo": of["package"] + of["planned"] + of["plan_done"], "waiting": of["package"], "planned": of["planned"],
            "plan_done": of["plan_done"], "trials": of["trial"], "trials_recent": sum(1 for item in items if item["recent"]),
            "leftovers": of["leftover"], "leftovers_dirty": sum(1 for x in left if x.get("dirty") and not x.get("main")),
            "total": len(items)}


def manual(conn, now: int) -> Dict[str, Any]:
    """The ``manual`` field of ``attention-list``. A snapshot this code cannot read never breaks the inbox."""
    seen = state.read(conn, now)
    snapshot, items = seen["snapshot"], []
    out = {"configured": seen["configured"], "scanned_at": seen["scanned_at"], "stale": seen["stale"], "error": seen["error"]}
    if snapshot is not None:
        try:
            items = rows(snapshot)
        except Exception:  # noqa: BLE001 - written by another version; the next scan replaces it
            out.update(stale=True, error=seen["error"] or "快照和当前版本对不上，等下一次扫描")
    return {**out, "items": items, "counts": counts(items, snapshot)}
