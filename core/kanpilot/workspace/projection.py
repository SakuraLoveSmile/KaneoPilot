"""Workspace snapshot projection (protocol §5.35.4).

The collector keeps flow-board's version-2 shape with camelCase keys. The snapshot is the
same tree made JSON-safe (NaN → null, undefined dropped) with snake_case keys, plus Pilot's
additions, which never take part in the parity check:

* ``project_id`` on design packages, roadmaps, planned cards, trials and leftover
  branches, by repository path; ``roadmap_id`` on planned cards; ``repo_path`` on leftovers;
* ``lane`` / ``lane_basis`` / ``plan_tier`` on task records, read from the record's
  「质量通道：」「计划档：」 lines (development workflow §1); null when a line is missing;
* ``hygiene``: records without a status line, each with a prompt to add one (Pilot does
  not guess a status);
* ``visibility``: every registered project with its display switch.
"""

from __future__ import annotations

import re
from typing import Any, Dict, Iterable, List, Optional

from .jscompat import json_safe, read_text, resolve

_UPPER = re.compile(r"[A-Z]")
_FIELD = re.compile(r"^\s*(?:[-*>]\s*)*\**\s*(质量通道|计划档)\s*\**\s*[:：]\s*(.*)$")
_BASIS = re.compile(r"[（(]\s*依据\s*[:：]\s*(.+)[）)]\s*$")
LANE_WORDS = (("严格质量", "strict"), ("最小修复", "lean"), ("严格", "strict"), ("strict", "strict"), ("lean", "lean"))
TIER_WORDS = (("完整档", "full"), ("轻量档", "light"), ("完整", "full"), ("轻量", "light"), ("full", "full"), ("light", "light"))
HEAD_LINES = 60


def snake_key(key: str) -> str:
    """``activityDays`` → ``activity_days``: an underscore before each capital, then lower case."""
    return _UPPER.sub(lambda m: "_" + m.group(0).lower(), key)


def snake(value: Any) -> Any:
    if isinstance(value, dict):
        return {snake_key(k): snake(v) for k, v in value.items()}
    if isinstance(value, list):
        return [snake(v) for v in value]
    return value


def _word(text: str, words: Iterable[tuple]) -> Optional[str]:
    lowered = text.lower()
    for word, value in words:
        if lowered.startswith(word):
            return value
    return None


def triage(text: Optional[str]) -> Dict[str, Optional[str]]:
    """The record's quality lane and plan tier, from the first such lines in its head."""
    out: Dict[str, Optional[str]] = {"lane": None, "lane_basis": None, "plan_tier": None}
    if not text:
        return out
    seen = set()
    for line in text.splitlines()[:HEAD_LINES]:
        if line.startswith("|"):
            continue
        m = _FIELD.match(line)
        if not m or m.group(1) in seen:
            continue
        seen.add(m.group(1))
        rest = m.group(2).replace("*", "").strip()
        if m.group(1) == "质量通道":
            out["lane"] = _word(rest, LANE_WORDS)
            basis = _BASIS.search(rest) if out["lane"] else None
            out["lane_basis"] = basis.group(1).strip() if basis else None
        else:
            out["plan_tier"] = _word(rest, TIER_WORDS)
    return out


def hygiene_prompt(project: str, path: str) -> str:
    return "\n".join([
        f"请给「{project}」的这份任务记录补一行状态：{path}",
        "它头部没有状态行，看板读不出走到了哪一步。按统一开发流程的状态词，在标题下加一行"
        "「- 状态：未开始 / 实现中 / 待体验 / 已验收」之一；停掉不做写「已结束」，先放下写「已暂停」。",
        "依据记录里写的实测和验证判断；拿不准就写「实现中」，下一行写明还缺什么。记录已经挪到别处的，改写成「当前状态以 <新记录> 为准」。",
        "只加这一行，不改其他内容，不提交。",
    ])


def _under(path: str, root: str) -> bool:
    return path == root or path.startswith(root.rstrip("/") + "/")


def project(state: Dict[str, Any], scope: Dict[str, Any]) -> Dict[str, Any]:
    """Collector output → snapshot body (JSON-safe, snake_case, with Pilot's additions)."""
    by_repo: Dict[str, str] = {}
    for p in scope["projects"]:
        if isinstance(p.get("project_id"), str):
            by_repo.setdefault(resolve(p["path"]), p["project_id"])

    def of_repo(repo: Any) -> Optional[str]:
        return by_repo.get(resolve(repo)) if isinstance(repo, str) and repo else None

    snap = snake(json_safe(state))
    package_project: Dict[str, Optional[str]] = {}
    for key in ("open", "signed"):
        for pkg in snap[key]:
            pkg["project_id"] = of_repo(pkg.get("repo"))
            package_project[pkg["id"]] = pkg["project_id"]
    for road in snap["roadmaps"]:
        road["project_id"] = package_project.get(road["id"])
    for card, road_id in zip(snap["planned"], scope["planned_roadmaps"]):
        card["roadmap_id"] = road_id
        card["project_id"] = package_project.get(road_id)
    for left, repo_path in zip(snap["leftovers"], scope["leftover_repos"]):
        left["repo_path"] = repo_path
        left["project_id"] = of_repo(repo_path)

    record_project: Dict[str, Any] = {}
    triaged: Dict[str, Dict[str, Optional[str]]] = {}
    hygiene: List[Dict[str, Any]] = []
    for proj in snap["projects"]:
        for item in proj.get("items", []):
            path = item.get("path")
            if path not in triaged:
                triaged[path] = triage(read_text(path) if isinstance(path, str) else None)
            item.update(triaged[path])
            record_project[path] = proj.get("id")
            if item.get("state") == "unknown":
                hygiene.append({"project": proj.get("name"), "project_id": proj.get("id"), "rel": item.get("rel"),
                                "path": path, "title": item.get("title"), "prompt": hygiene_prompt(proj.get("name"), path)})
    for trial in snap["trials"]:
        path = trial.get("path")
        trial.update(triaged.get(path) or triage(read_text(path) if isinstance(path, str) else None))
        trial["project_id"] = record_project.get(path)
    snap["hygiene"] = hygiene
    snap["visibility"] = {p["project_id"]: {"name": p["name"], "path": p["path"], "visible": p["visible"],
                                            "default": p["default"], "has_design": p["has_design"]}
                          for p in scope["projects"] if isinstance(p.get("project_id"), str)}
    return snap


def counts(snapshot: Dict[str, Any]) -> Dict[str, int]:
    return {key: len(snapshot.get(key) or []) for key in
            ("waiting", "planned", "trials", "open", "signed", "leftovers", "drafts", "hygiene")}


def for_project(snapshot: Dict[str, Any], project_id: str) -> Optional[Dict[str, Any]]:
    """The snapshot narrowed to one project (§5.35.3); None when the project is not registered."""
    vis = (snapshot.get("visibility") or {}).get(project_id)
    if vis is None:
        return None
    root = resolve(vis["path"])
    out = dict(snapshot)
    out["projects"] = [p for p in snapshot.get("projects", []) if p.get("id") == project_id]
    for key in ("trials", "open", "signed", "planned", "roadmaps", "leftovers", "hygiene"):
        out[key] = [x for x in snapshot.get(key, []) if x.get("project_id") == project_id]
    kept = {p["id"] for p in out["open"]}
    out["waiting"] = [i for i in snapshot.get("waiting", []) if i in kept]
    out["drafts"] = []
    out["unregistered"] = []
    out["missing"] = [n for n in snapshot.get("missing", []) if n == vis["name"]]
    out["no_records"] = [n for n in snapshot.get("no_records", []) if n == vis["name"]]
    if isinstance(out.get("new_design"), dict):
        out["new_design"] = {**out["new_design"], "bases": [b for b in out["new_design"].get("bases", [])
                                                            if isinstance(b.get("repo"), str) and _under(resolve(b["repo"]), root)]}
    out["visibility"] = {project_id: vis}
    return out
