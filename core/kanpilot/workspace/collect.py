"""Manual-track collector: a port of flow-board ``lib/collect.mjs`` (protocol §5.35).

Reads files and git and assembles the board. Read-only: writes no repository, record
or design package; every git call carries ``--no-optional-locks``. Keep it in step
with the JavaScript original function by function: ``python3 -m
kanpilot.workspace.parity`` compares the whole board and must report no difference.

Two deliberate differences, both outside what parity compares:

* ``onlyDesignProjects`` missing counts as true (protocol §5.35.2, DT00 D8), and
  ``visible`` per-project overrides apply on top;
* the skill runs through the bridge (``bridge.py``) instead of an in-process import.
"""

from __future__ import annotations

import concurrent.futures
import hashlib
import math
import re
import subprocess
import threading
import time
from typing import Any, Callable, Dict, List, Optional, Tuple

from . import bridge as _bridge
from .jscompat import (UNDEF, basename, date_parse, days_between, dirname, ge, get, gt, is_dir_entry, is_file_entry, join,
                       js_default_sort, js_index_of, js_len, js_max, js_sorted, js_str, js_trim, json_parse, latest, list_names,
                       locale_compare, mtime, nullish, number, opt, or_null, or_zero, read_bytes, read_text, readdir, relative,
                       resolve, sub, truthy, unique)
from .jsre import escape_js, replace, search, split, test
from .qoder import qoder_progress
from .rules import (SkillPrompt, derive, hold, landing_items, landing_prompt, nudge, parse_acceptance, parse_open_items,
                    parse_readme_status, parse_record, parse_review, prompt_for, prompt_role, require_model)

VERSION = 2
GIT_TIMEOUT_SECONDS = 30
MAX_BUFFER = 64 << 20
WORKERS = 8


# ---------- reading ----------

def git(repo: Any, *args: str) -> Optional[str]:
    """flow-board ``git``: stdout, or None when git fails, times out or prints too much."""
    try:
        proc = subprocess.run(["git", "--no-optional-locks", "-c", "core.quotePath=false", "-C", repo, *args],
                              stdin=subprocess.DEVNULL, capture_output=True, timeout=GIT_TIMEOUT_SECONDS, check=False)
    except (OSError, subprocess.SubprocessError, ValueError):
        return None
    if proc.returncode != 0 or len(proc.stdout) > MAX_BUFFER or len(proc.stderr) > MAX_BUFFER:
        return None
    return proc.stdout.decode("utf-8", errors="replace")


def lines(s: Any) -> List[str]:
    """``(s ?? "").split("\\n").filter(Boolean)``."""
    return [line for line in s.split("\n") if line] if isinstance(s, str) else []


def _same(a: Any, b: Any) -> bool:
    """SameValueZero for JSON values: no 1 == True, NaN equals NaN."""
    if isinstance(a, bool) or isinstance(b, bool) or a is None or b is None:
        return a is b
    if isinstance(a, (int, float)) and isinstance(b, (int, float)):
        return a == b or (math.isnan(a) and math.isnan(b))
    return type(a) is type(b) and a == b


def _includes(container: Any, value: Any) -> bool:
    """``container?.includes(value)``."""
    if container is None or container is UNDEF:
        return False
    if isinstance(container, list):
        return any(_same(v, value) for v in container)
    if isinstance(container, str):
        return js_str(value) in container
    raise TypeError("includes is not a function")


def _rel(record: Dict[str, Any], base: str) -> str:
    """``r.rel ?? relative(base, r.path)``."""
    rel = record.get("rel")
    return rel if rel is not None and rel is not UNDEF else relative(base, record["path"])


class Memo:
    """``memo(fn)`` over threads: each key is computed once; later callers wait for it."""

    def __init__(self, fn: Callable[[Any], Any]):
        self._fn = fn
        self._lock = threading.Lock()
        self._futures: Dict[Any, concurrent.futures.Future] = {}

    def __call__(self, key: Any) -> Any:
        with self._lock:
            future = self._futures.get(key)
            owner = future is None
            if owner:
                future = concurrent.futures.Future()
                self._futures[key] = future
        if owner:
            try:
                future.set_result(self._fn(key))
            except BaseException as exc:  # noqa: BLE001 - re-raised to every caller
                future.set_exception(exc)
        return future.result()


def worktrees(repo: Any) -> List[Dict[str, Any]]:
    """A repository's worktrees, main checkout first."""
    out: List[Dict[str, Any]] = []
    for line in lines(git(repo, "worktree", "list", "--porcelain")):
        if line.startswith("worktree "):
            out.append({"path": line[9:], "branch": None})
        elif line.startswith("branch ") and out:
            out[-1]["branch"] = line[7:].replace("refs/heads/", "", 1)
    return out


def dirty(tree: str, sub_path: str = ".") -> Dict[str, Any]:
    """Uncommitted files (untracked included) and when the newest of them changed."""
    files = [replace(r'^"|"$', replace(r"^.* -> ", line[3:], ""), "", "g")
             for line in lines(git(tree, "status", "--porcelain", "--untracked-files=all", "--", sub_path))]
    return {"files": files, "newest": latest([mtime(join(tree, f)) for f in files])}


class RepoState:
    """flow-board ``readRepo``: the git facts of one repository for one scan."""

    def __init__(self, path: str, trees: List[Dict[str, Any]], main: str, branches: Dict[str, Dict[str, Any]],
                 push: Optional[Dict[str, Any]]):
        self.path = path
        self.name = basename(path)
        self.trees = trees
        self.main = main
        self.branches = branches
        self.push = push
        main_s = js_str(main)
        self.dirty = Memo(lambda tree: dirty(tree))
        self.unique = Memo(lambda branch: len([l for l in lines(git(path, "cherry", main_s, js_str(branch))) if l.startswith("+")]))
        self.design_files = Memo(lambda branch: len(lines(git(path, "diff", "--name-only", f"{main_s}...{js_str(branch)}",
                                                              "--", "docs/design"))))


def read_repo(repo: str) -> Optional[RepoState]:
    trees = worktrees(repo)
    if not trees:
        return None
    main = nullish(trees[0]["branch"], "HEAD")
    fields = "%(refname:short)%00%(upstream:short)%00%(committerdate:unix)"
    out = git(repo, "for-each-ref", "refs/heads", f"--format={fields}%00%(ahead-behind:{js_str(main)})")
    fast = out is not None  # ahead-behind needs git 2.41
    if not fast:
        out = git(repo, "for-each-ref", "refs/heads", f"--format={fields}")
    branches: Dict[str, Dict[str, Any]] = {}
    for line in lines(out):
        parts = line.split("\0")
        name = parts[0]
        upstream = parts[1] if len(parts) > 1 else UNDEF
        at = parts[2] if len(parts) > 2 else UNDEF
        branches[name] = {"name": name, "upstream": upstream if truthy(upstream) else None, "at": or_null(_times_1000(number(at))),
                          "ahead": or_zero(number(parts[3].split(" ")[0])) if fast else None}
    if not fast:
        for b in branches.values():
            b["ahead"] = or_zero(number(git(repo, "rev-list", "--count", f"{js_str(main)}..{b['name']}")))
    upstream = (branches.get(main) or {}).get("upstream")
    push = None
    if truthy(upstream):
        push = {"upstream": upstream, "ahead": or_zero(number(git(repo, "rev-list", "--count", f"{upstream}..{js_str(main)}")))}
    return RepoState(repo, trees, main, branches, push)


def _times_1000(value: Any) -> Any:
    return value * 1000


def repo_reader() -> Callable[[Any], Optional[RepoState]]:
    """One per scan: each repository is read once."""
    memo = Memo(read_repo)
    return lambda repo: memo(resolve(repo))


def convention_branches(st: RepoState, ident: str) -> List[str]:
    low = ident.lower()
    return [b for b in st.branches if b == f"wp/{low}" or b.startswith(f"wp/{low}-")]


def landing_for(st: RepoState, branches: List[Any], records: List[Dict[str, Any]], extra: Optional[Dict[str, Any]] = None) -> Dict[str, Any]:
    """What is left after sign-off: uncommitted, unmerged, merged-but-not-cleaned branches; records; ledger; baselines."""
    main = st.trees[0]
    main_dirty = set(st.dirty(main["path"])["files"])
    code = []
    for name in branches:
        b = st.branches.get(name) if isinstance(name, str) else None
        if not b or name == st.main:
            continue
        tree = next((t for t in st.trees[1:] if t["branch"] == name), None)
        files = st.dirty(tree["path"])["files"] if tree is not None else []
        code.append({"branch": name, "path": tree["path"] if tree is not None else None, "dirty": len(files),
                     "unique": st.unique(name) if truthy(b["ahead"]) else 0,
                     "withRecord": tree is not None and any(_rel(r, tree["path"]) in files for r in records)})
    facts = {"main": st.main, "code": code, **(extra or {}),
             "records": [{"name": r.get("name", UNDEF), "uncommitted": _rel(r, main["path"]) in main_dirty} for r in records]}
    return {"known": len(branches) > 0, "items": landing_items(facts)}


def newest_copy(bases: List[str], rel: str) -> Optional[Dict[str, Any]]:
    """The most recently changed copy of a record among several checkouts."""
    copies = []
    for base in bases:
        if mtime(join(base, rel)) is None:
            continue
        changed = len(dirty(base, rel)["files"]) > 0
        commit = number(git(base, "log", "-1", "--format=%ct", "--", rel)) * 1000
        copies.append({"base": base, "at": mtime(join(base, rel)) if changed or not truthy(commit) else commit})
    ordered = js_sorted(copies, lambda a, b: sub(b["at"], a["at"]))
    return ordered[0] if ordered else None


UI_SOURCE = r"\.(tsx?|jsx?|vue|svelte|css|scss|swift|rs)$"
NOT_UI = r"(^|\/)(e2e|tests?|__tests__|docs|scripts|tools)\/|\.(test|spec)\.|(^|\/)\.tmp-"


def commit_times(tree: str, sub_path: str) -> Dict[str, Any]:
    """When each file under a folder was last committed, from one git log."""
    times: Dict[str, Any] = {}
    at: Any = None
    for line in lines(git(tree, "log", "--format=@%ct", "--name-only", "--", sub_path)):
        if line.startswith("@"):
            at = number(line[1:]) * 1000
        elif line not in times:
            times[line] = at
    return times


def walk(directory: str) -> List[str]:
    out: List[str] = []
    for entry in readdir(directory):
        if entry.name.startswith("."):
            continue
        p = join(directory, entry.name)
        if is_dir_entry(entry):
            out.extend(walk(p))
        elif is_file_entry(entry):
            out.append(p)
    return out


# ---------- design packages ----------

def find_packages(root: Any, rel: str = "", depth: int = 3) -> List[str]:
    """Folders with a SPEC.md under the design root, three levels deep; _archives and .v1- versions skipped."""
    ids: List[str] = []
    for entry in readdir(join(root, rel)):
        if not is_dir_entry(entry) or test(r"^[._]|\.v\d+-", entry.name):
            continue
        ident = join(rel, entry.name)
        if mtime(join(root, ident, "SPEC.md")) is not None:
            ids.append(ident)
        if depth > 1:
            ids.extend(find_packages(root, ident, depth - 1))
    return ids


def pngs(directory: str) -> List[str]:
    return [f for f in list_names(directory) if f.endswith(".png")]


def record_name(rel: str) -> str:
    """A record's short name: G6, P1-03, ab-p0-4; the file name when it has no number."""
    name = replace(r"\.plan$", basename(rel, ".md"), "")
    m = search(r"^([A-Za-z]+\d[\d-]*[a-d]?(?=-|$)|[a-z]+-[a-z]+\d*-\d+)", name)
    return replace(r"-$", m.group(0), "") if m else name


def expand(bases: List[str], pattern: Any) -> List[str]:
    if "*" not in pattern:
        return [pattern]
    src = "^" + re.sub(r"[.+?^${}()|\[\]\\]", lambda m: "\\" + m.group(0), basename(pattern)).replace("*", ".*") + "$"
    names: Dict[str, bool] = {}
    for b in bases:
        for f in list_names(join(b, dirname(pattern))):
            if test(src, f):
                names[f] = True
    return [join(dirname(pattern), f) for f in js_default_sort(names)]


_EVENT_LABELS = {"approve": "已定稿", "build": "已登记实现证据", "review": "已登记独立复核", "accept": "已登记用户验收"}


def _object_entries(value: Any) -> List[Any]:
    if isinstance(value, dict):
        return list(value.items())
    if isinstance(value, (list, str)):
        return [(str(i), v) for i, v in enumerate(value)]
    return []


def _js_array(value: Any) -> List[Any]:
    if not isinstance(value, list):
        raise TypeError("evidence.filter is not a function")
    return value


def _is_user_return(ident: Any) -> bool:
    return test(r"^UA[1-9]\d*$", js_str(nullish(ident, "")))


def _is_question(ident: Any) -> bool:
    return test(r"^Q[1-9]\d*$", js_str(nullish(ident, "")))


def _workflow_of(w: Any, events_out: List[Any]) -> Any:
    """The part of readPackage that digests ``resume()``.

    Returns the workflow facts or None; raises where the JavaScript throws. The latest
    ledger event goes to ``events_out`` first, so it survives a later throw as in JavaScript.
    """
    blocking = nullish(get(w, "blockingIssues"), {})
    issues = [k for k, _ in _object_entries(blocking) if _is_user_return(k)]
    raw_evidence = get(w, "evidence")
    events = _js_array(nullish(raw_evidence, []))
    user_events = [ev for ev in events if _is_user_return(get(ev, "id"))]
    if truthy(get(w, "dirty")) or truthy(get(w, "notice")):
        return None
    observed = []
    for ev in events:
        action, ev_id = get(ev, "action"), get(ev, "id")
        if action == "block" and _is_user_return(ev_id):
            label = "已登记验收退回"
        elif action == "resolve" and _is_user_return(ev_id):
            label = "已登记修复回执"
        else:
            label = _EVENT_LABELS.get(action) if isinstance(action, str) else None
        observed.append({"at": date_parse(get(ev, "at")), "label": label})
    observed = js_sorted([o for o in observed if gt(o["at"], 0) and truthy(o["label"])], lambda a, b: b["at"] - a["at"])
    events_out.append(observed[0] if observed else None)
    last_build = next((ev for ev in reversed(events) if get(ev, "action") == "build"), None) if raw_evidence is not None else None
    workflow = {
        "next": get(w, "next"),
        "built": UNDEF if raw_evidence is None else any(get(ev, "action") == "build" for ev in events),
        "userReturns": issues,
        "hadUserReturn": any(get(ev, "action") == "block" for ev in user_events),
        "userResolveAt": latest([date_parse(get(ev, "at")) for ev in user_events if get(ev, "action") == "resolve"]),
        "buildAt": or_null(date_parse(opt(last_build, "at"))),
        "at": latest([date_parse(get(ev, "at")) for ev in events
                      if get(ev, "id") in issues or get(ev, "action") in ("build", "resolve")]),
        "questions": [{"id": k, "evidence": js_str(nullish(v, ""))} for k, v in _object_entries(blocking) if _is_question(k)],
        "questionAt": latest([date_parse(get(ev, "at")) for ev in events if get(ev, "action") == "block" and _is_question(get(ev, "id"))]),
    }
    return workflow


def read_package(root: str, ident: str, link: Dict[str, Any], now: float, skill: _bridge.Skill, model_policy: Any,
                 repo_of: Callable[[Any], Optional[RepoState]]) -> Dict[str, Any]:
    """One design package. Returns {"p", "prompt", "model"}: the prompt may still be a SkillPrompt."""
    directory = join(root, ident)
    gate = skill.read_gate(directory)
    readme, manifest, arch = (read_text(join(directory, f)) for f in ("README.md", "frames/manifest.js", "ARCHITECTURE.md"))
    repo_state = repo_of(link["repo"]) if truthy(link.get("repo")) else None
    trees = repo_state.trees if repo_state is not None else []
    linked = [t for t in trees if _includes(link.get("branches"), t["branch"])]
    # Records and frames may be in a task worktree or in the main checkout.
    bases = [t["path"] for t in [*linked, trees[0] if trees else None] if t]

    target = pngs(join(directory, "frames/target"))
    impl_dirs = [join(directory, "impl")] + ([join(b, link["impl"]) for b in bases] if truthy(link.get("impl")) else [])
    impl: Dict[str, Any] = {"matched": 0, "newest": None, "dir": None}
    for d in impl_dirs:
        have = set(pngs(d))
        hit = [f for f in target if f in have]
        if len(hit) > impl["matched"]:
            impl = {"matched": len(hit), "newest": latest([mtime(join(d, f)) for f in hit]), "dir": d}

    reviews = []
    for f in [f for f in list_names(join(directory, "review")) if test(r"^round-\d+.*\.md$", f)]:
        p = join(directory, "review", f)
        body = read_text(p)
        reviews.append({**parse_review(body if body is not None else "", f), "at": mtime(p), "path": p})

    records = []
    for pattern in nullish(link.get("records"), []):
        for rel in expand(bases, pattern):
            copy = newest_copy(bases, rel)
            if not copy:
                continue
            path = join(copy["base"], rel)
            body = read_text(path)
            parsed = parse_acceptance(body) if "acceptance/records/" in rel else parse_record(body)
            date = parsed.get("date")
            records.append({"name": record_name(rel), "state": parsed["state"],
                            "at": date_parse(f"{date}T12:00:00") if truthy(date) else copy["at"], "path": path, "rel": rel})

    code = []
    for t in linked:
        main = nullish(trees[0]["branch"], "HEAD")
        d = repo_state.dirty(t["path"])
        ahead = number(git(t["path"], "rev-list", "--count", f"{js_str(main)}..HEAD"))
        commit = git(t["path"], "log", "-1", "--format=%ct")
        changed = git(t["path"], "diff", "--name-only", f"{js_str(main)}...HEAD")
        ui = [f for f in unique([*d["files"], *lines(changed)]) if test(UI_SOURCE, f) and not test(NOT_UI, f)]
        code.append({"branch": t["branch"], "path": t["path"], "dirty": len(d["files"]), "ahead": or_zero(ahead),
                     "at": latest([number(commit) * 1000 if truthy(ahead) else None, d["newest"]]),
                     "uiAt": latest([mtime(join(t["path"], f)) for f in ui]),
                     "upstream": nullish((repo_state.branches.get(t["branch"]) or {}).get("upstream"), None),
                     "designFiles": repo_state.design_files(t["branch"]) if truthy(ahead) else 0})

    package_at = latest([mtime(join(directory, f)) for f in ("README.md", "SPEC.md", "ARCHITECTURE.md", "HANDOFF.md")])
    arch_pending = arch is not None and test(r"no cross-review yet|cross-review[^.\n]*pending|待交叉评审|尚未交叉评审", arch, "i")
    gate_state = gate.get("state") if isinstance(gate, dict) else UNDEF
    gate_open = gate_state in ("ok", "exempt")
    workflow = None
    workflow_event = None
    if skill.has_resume and gate_open and truthy(mtime(join(directory, "workflow.json"))):
        events_out: List[Any] = []
        try:
            workflow = _workflow_of(skill.resume(directory), events_out)
        except Exception:  # noqa: BLE001 - older or unavailable ledgers keep the file-based flow
            workflow = None
        workflow_event = events_out[0] if events_out else None
    m = search(r'"tier":\s*"([smp])"', manifest) if manifest is not None else None
    tier = m.group(1).upper() if m else None  # packages from before 2026-12-11 have none
    open_items = parse_open_items(readme) if truthy(readme) else readme
    baselines = [f for f in list_names(join(directory, "baselines")) if not f.startswith(".")]
    all_accepted = len(records) > 0 and all(r["state"] in ("done", "ended") for r in records)
    landing = None
    if all_accepted and repo_state is not None:
        landing = landing_for(repo_state, nullish(link.get("branches"), []), records,
                              {"ledger": nullish(workflow.get("next") if workflow else None, None), "tier": tier, "baselines": baselines})
    d = derive({"workflow": workflow, "target": len(target), "impl": impl, "reviews": reviews, "archPending": arch_pending,
                "records": records, "readme": parse_readme_status(readme) if truthy(readme) else readme, "packageAt": package_at,
                "started": any(truthy(c["ahead"]) or truthy(c["dirty"]) for c in code), "uiAt": latest([c["uiAt"] for c in code]),
                "gate": gate, "landing": landing, "openItems": open_items})
    canvas_at = mtime(join(directory, "canvas/reference.html"))
    file_at = latest([impl["newest"], package_at, canvas_at, *[x["at"] for x in [*reviews, *code]],
                      *[mtime(r["path"]) for r in records]])
    approval = gate.get("approval") if isinstance(gate, dict) else None
    gate_event = {"at": approval["at"], "label": "已定稿"} if isinstance(approval, dict) and truthy(approval.get("at")) else None
    dated = [r for r in reviews if truthy(r["at"])]
    latest_review = js_sorted(dated, lambda a, b: sub(b["at"], a["at"]))[0] if dated else None
    review_event = ({"at": latest_review["at"], "label": f"第 {js_str(latest_review['round'])} 轮复核报告已出"}
                    if latest_review is not None else None)
    candidates = [workflow_event, gate_event, review_event, {"at": file_at, "label": "检测到文件更新"} if truthy(file_at) else file_at]
    kept = [v for v in candidates if isinstance(v, dict) and truthy(v.get("at"))]
    recent_progress = js_sorted(kept, lambda a, b: sub(b["at"], a["at"]))[0] if kept else None
    activity = latest([impl["newest"], package_at, canvas_at, gate.get("since", UNDEF) if isinstance(gate, dict) else UNDEF,
                       *[x["at"] for x in [*reviews, *code, *records]]])

    def has(file: str) -> bool:
        return mtime(join(directory, file)) is not None

    title_m = search(r'"title":\s*"([^"]+)"', manifest) if manifest is not None else None
    gate_out: Any = gate
    if truthy(gate):
        gate_out = {"state": gate.get("state", UNDEF), "next": gate.get("next", UNDEF), "detail": nullish(gate.get("detail"), None),
                    "version": nullish(gate.get("version"), None), "approval": gate.get("approval", UNDEF),
                    "sheet": has("compare/approval.html"),
                    "reviews": [{"round": r.get("round", UNDEF), "problems": r.get("problems", UNDEF), "at": r.get("at", UNDEF),
                                 "path": r.get("file", UNDEF)} for r in gate["reviews"]]}
    p = nudge({
        "id": ident, "dir": directory,
        "title": nullish(link.get("title"), title_m.group(1) if title_m else None, ident),
        "tier": tier,
        "linked": truthy(link.get("repo")),
        "main": repo_state.main if repo_state is not None else None,
        "landing": landing["items"] if landing is not None else [],
        "openItems": nullish(open_items, None),
        "questions": nullish(workflow.get("questions") if workflow else None, []),
        "baselines": baselines,
        **d,
        "days": days_between(d["since"], now),
        "activity": activity, "recentProgress": recent_progress, "activityDays": days_between(activity, now),
        "after": nullish(link.get("after"), []),
        "frames": {"target": len(target), "matched": impl["matched"], "at": impl["newest"]},
        "canCompare": impl["dir"] == join(directory, "impl") and has("compare/compare.html"),
        # A new design can start from it: it is no copy of another package (no base), its pages live here.
        "canStart": (manifest is not None and not test(r'"base":\s*\[\s*"', manifest) and gate_open and has("canvas/reference.html")),
        "repo": nullish(link.get("repo"), None),
        "gate": gate_out,
        "reviews": [{"round": r["round"], "defects": r["defects"], "at": r["at"], "path": r["path"]} for r in reviews],
        "records": records, "code": code,
    })
    role = prompt_role(p, gate)
    model: Any = role
    if role:
        models = link.get("models")
        model = nullish(models.get(role) if isinstance(models, dict) else None,
                        model_policy.get(role) if isinstance(model_policy, dict) else None)
    return {"p": p, "prompt": prompt_for(p, gate, skill.has_prompts), "model": model}


# ---------- task records ----------

def read_project(proj: Dict[str, Any], now: float) -> Dict[str, Any]:
    path = proj["path"]
    name = basename(path)
    if mtime(path) is None:
        return {"id": proj.get("project_id", UNDEF), "name": name, "missing": "path"}
    trees = worktrees(path)
    record_dir = proj.get("record_dir", UNDEF)
    root = join(path, record_dir)
    items: Dict[str, Dict[str, Any]] = {}

    def add(base: str, file: str, at: Any, branch: Any) -> None:
        rel = relative(base, file)
        if not rel.endswith(".md") or test(r"\.prompt\.md$|(^|\/)README\.md$", rel, "i"):
            return
        body = read_text(file)
        if body is None:
            return
        if at is None or at is UNDEF:
            at = mtime(file)
        # After a squash merge the main checkout's copy is newer; a branch copy wins only when it is newer.
        existing = items.get(rel)
        if existing is not None and gt(existing["at"], at):
            return
        state = parse_record(body)["state"]
        tm = search(r"^#\s+(.+)$", body, "m")
        title = js_trim(tm.group(1)) if tm else basename(rel, ".md")
        items[rel] = {"rel": rel, "path": file, "title": title, "state": state, "at": at, "days": days_between(at, now), "branch": branch}

    times = commit_times(path, record_dir)
    changed = set(dirty(path, record_dir)["files"])
    for f in walk(root):
        rel = relative(path, f)
        add(path, f, mtime(f) if rel in changed or rel not in times else times[rel], None)
    # A record changed on a task branch counts in its worktree version (the main checkout updates after the merge).
    for t in trees[1:]:
        local_files = dirty(t["path"], record_dir)["files"]
        local = set(local_files)
        committed = lines(git(t["path"], "diff", "--name-only", f"{js_str(nullish(trees[0]['branch'], 'HEAD'))}...HEAD", "--", record_dir))
        wt = commit_times(t["path"], record_dir) if committed else {}
        for rel in unique([*committed, *local_files]):
            f = join(t["path"], rel)
            add(t["path"], f, mtime(f) if rel in local else wt.get(rel, UNDEF), t["branch"])

    all_items = js_sorted([i for i in items.values() if i["state"] != "moved"],
                          lambda a, b: sub(nullish(b["at"], 0), nullish(a["at"], 0)))
    return {"id": proj.get("project_id", UNDEF), "name": name, "path": path, "items": all_items,
            "activity": nullish(all_items[0]["at"], None) if all_items else None,
            "activityDays": nullish(all_items[0]["days"], None) if all_items else None,
            "missing": None if all_items else "records"}


# ---------- the next planned items that have no design package yet ----------

def roadmap_rows(plan: Any, prefix: Any) -> List[Dict[str, Any]]:
    rows = []
    for line in split(r"\r?\n", plan if isinstance(plan, str) else ""):
        if not line.startswith("|"):
            continue
        cells = [js_trim(v) for v in line.split("|")[1:]] + [UNDEF] * 4
        ident, title, design, dependency = cells[:4]
        if (not (isinstance(ident, str) and ident.startswith(js_str(prefix) + "-")) or not test(r"^P\d+-\d+$", ident)
                or not truthy(title) or not test(r"^[是否](?:$|[（(])", js_str(nullish(design, "")))):
            continue
        rows.append({"id": ident, "title": title, "needsDesign": design.startswith("是"), "dependency": dependency})
    return rows


def has_visual_approval(root: str, preview: Any) -> bool:
    """A visual approval is separate from the design gate and binds only the reviewed HTML."""
    if not truthy(preview):
        return False
    path = join(root, preview["id"], preview["file"])
    try:
        raw = read_text(replace(r"\.html$", path, ".approval.json"))
        record = json_parse("null" if raw is None else raw)
        if not truthy(record) or not isinstance(record, dict):
            return False
        words = record.get("words")
        if (record.get("scope") != "visual-design" or record.get("preview") != basename(path)
                or not isinstance(words, str) or not js_trim(words) or not truthy(record.get("reviewedAt"))
                or not test(r"^[a-f0-9]{64}$", js_str(record.get("sha256", UNDEF)))):
            return False
        data = read_bytes(path)
        return data is not None and hashlib.sha256(data).hexdigest() == record["sha256"]
    except Exception:  # noqa: BLE001
        return False


def planned_spec(root: str, parent: Any, ident: str) -> Optional[Dict[str, Any]]:
    prefix = f"review/{ident.lower()}/"
    file = f"{prefix}SPEC.md"
    approval = f"{prefix}SPEC-approval.md"
    body = read_text(join(root, parent, file))
    record = read_text(join(root, parent, approval))
    if not (isinstance(body, str) and js_trim(body)):
        return None
    hm = search(r"^- SHA-256：([a-f0-9]{64})\s*$", record, "m") if record is not None else None
    rec = record if record is not None else ""
    confirmed = (test(r"^- 确认时间：\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}", rec, "m")
                 and test(r"^- 用户原话：「[^」\n]+」", rec, "m")
                 and test(r"^- 确认范围：仅 SPEC(?:。|$)", rec, "m")
                 and hm is not None and hm.group(1) == hashlib.sha256(body.encode("utf-8")).hexdigest())
    return {"id": parent, "file": file, "approval": approval if confirmed else None}


def spec_execution(repo: Any, ident: str, main_record: Any, qoder: Any, now: float) -> Optional[Dict[str, Any]]:
    """Progress of a planned item without its own design package, from worktrees and the acceptance record."""
    if not truthy(repo):
        return None
    prefix = f"wp/{ident.lower()}"
    trees = [t for t in worktrees(repo) if t["branch"] == prefix or (isinstance(t["branch"], str) and t["branch"].startswith(f"{prefix}-"))]
    rel = f"docs/acceptance/records/{ident}.md"
    copy = newest_copy([*[t["path"] for t in trees], repo], rel)
    body = read_text(join(copy["base"], rel)) if copy else main_record
    state = parse_acceptance(body)["state"] if truthy(body) else None
    if state == "done":
        return {"state": state}
    signal = qoder_progress(qoder, ident, [t["path"] for t in trees], now)
    record = join(copy["base"], rel) if copy else copy
    if (signal is not None and truthy(signal.get("active"))
            and not (state == "accept" and copy is not None and gt(copy["at"], signal["updatedAt"]) and signal["stage"] == "review")):
        acceptance = signal["stage"] == "acceptance"
        return {"state": "accepting" if acceptance else "reviewing",
                "next": "Qoder 独立验收已启动 · 等验收结果" if acceptance else "Qoder 独立复核已启动 · 等复核结果",
                "at": signal["updatedAt"], "record": record}
    if truthy(body):
        sm = search(r"^\s*-?\s*步骤[:：]\s*([^\n]+)", body, "m")
        step = js_trim(sm.group(1)) if sm else ""
        if state == "accept":
            verified = (signal is not None and signal.get("stage") == "acceptance" and truthy(signal.get("ended"))
                        and copy is not None and ge(copy["at"], signal["startedAt"]))
            return {"state": "accept", "next": "Qoder 独立验收已完成 · 待你验收" if verified else "待体验 · 由你验收",
                    "at": signal["updatedAt"] if verified else None, "record": record}
        if state == "doing" and test(r"等待独立复核|待独立复核", step):
            return {"state": "review", "next": "待独立复核 · 由复核方核对本轮证据", "record": record}
        if state == "doing":
            return {"state": "doing", "next": "实现中 · 执行方完成实现与验证", "record": record}
    base: Any = 0
    if trees:
        head = git(repo, "rev-parse", "HEAD")
        base = js_trim(head) if head is not None else UNDEF
    for tree in trees:
        local = dirty(tree["path"])
        committed = git(tree["path"], "diff", "--name-only", f"{js_str(base)}...HEAD") if truthy(base) else base
        changed = unique([*local["files"], *lines(committed)])
        if any(test(r"^(src|app|lib|packages|drizzle|scripts|e2e|test|tests)\/", f)
               or test(r"^(package\.json|package-lock\.json|pnpm-lock\.yaml|yarn\.lock)$", f) for f in changed):
            return {"state": "doing", "next": "实现中 · 执行方完成实现与验证", "branch": tree["branch"]}
    return None


def row_landing(st: RepoState, ident: str, branches: List[str]) -> Dict[str, Any]:
    """What a finished planned item without a design package still needs: by branch convention."""
    rel = f"docs/acceptance/records/{ident}.md"
    copy = newest_copy([t["path"] for i, t in enumerate(st.trees) if i == 0 or t["branch"] in branches], rel)
    record = join(copy["base"] if copy else st.trees[0]["path"], rel)
    return {"record": record, **landing_for(st, branches, [{"name": ident, "path": record, "rel": rel}])}


def read_roadmap(root: str, link: Dict[str, Any], packages: List[Dict[str, Any]], model_policy: Any, links: Dict[str, Any],
                 now: float, repo_of: Callable[[Any], Optional[RepoState]]) -> Optional[Dict[str, Any]]:
    """Walk the plan table row by row (flow-board ``readRoadmap``)."""
    parent_id = link.get("parent", UNDEF)
    parent = next((p for p in packages if p["id"] == parent_id), None)
    if parent is None:
        return None
    path = join(root, parent_id, link.get("plan", UNDEF))
    plan = read_text(path)
    st = repo_of(parent["repo"]) if truthy(parent["repo"]) else None
    repo: Any = st.trees[0]["path"] if st is not None else UNDEF
    # Only explicitly listed prerequisite acceptances; a G6 moved to the end does not block P1.
    seeking = all(any(r["name"] == rid and r["state"] == "done" for r in parent["records"]) for rid in nullish(link.get("requires"), []))
    out: Dict[str, Any] = {"id": parent_id, "title": link.get("title", UNDEF), "path": path, "rows": [], "next": None, "landing": [], "claimed": []}
    for row in roadmap_rows(plan, link.get("prefix", UNDEF)):
        def add(status: str, step: Any = None, row: Dict[str, Any] = row) -> None:
            out["rows"].append({"id": row["id"], "title": row["title"], "status": status, "step": step})
        branches = convention_branches(st, row["id"]) if st is not None else []
        out["claimed"].extend(branches)
        folder = f"{js_str(parent_id)}/{row['id'].lower()}"
        existing = [p for p in packages if p["id"] == folder or p["id"].startswith(folder + "-")]
        if existing:
            busy = next((p for p in existing if p["stage"] not in ("signed", "land")), None)
            if busy is not None:
                add("open", busy["stage"])
                seeking = False  # shown by the package's own row; no second card, no skipping ahead
            else:
                add("land" if any(p["stage"] == "land" for p in existing) else "done")
            continue
        record: Any = read_text(join(repo, "docs/acceptance/records", row["id"] + ".md")) if truthy(repo) else repo
        if truthy(record) and parse_acceptance(record)["state"] == "done":
            execution: Any = {"state": "done"}
        elif not row["needsDesign"] and (seeking or len(branches) > 0):
            execution = spec_execution(repo, row["id"], record, link.get("qoderSessions", UNDEF), now)
        else:
            execution = None
        title = f"{js_str(link.get('title', UNDEF))} · {row['id']} {row['title']}"
        if isinstance(execution, dict) and execution.get("state") == "done":
            land = row_landing(st, row["id"], branches) if st is not None else None
            if not (land is not None and land["items"]):
                add("done")
                continue
            add("land")
            card = {"id": row["id"], "title": title, "main": st.main, "records": [{"name": row["id"], "path": land["record"]}],
                    "landing": land["items"]}
            rest = "、".join(i["short"] for i in land["items"][1:])
            out["landing"].append({**card, "path": land["record"], "execution": {"state": "land"},
                                   "next": land["items"][0]["next"] + (f"；还有{rest}" if rest else ""), "prompt": landing_prompt(card)})
            continue
        if not seeking:
            add("open" if truthy(execution) or truthy(record) else "todo", nullish(execution.get("state") if isinstance(execution, dict) else None, None))
            continue
        seeking = False
        section = next((s for s in split(r"^##\s+", plan, "m") if s.startswith(row["id"] + " ")), None)
        notes = [line for line in split(r"\r?\n", nullish(section, "")) if test(r"^- (目标|设计轮要画|先补 SPEC)[:：]", line)]
        spec: Any = False if row["needsDesign"] else planned_spec(root, parent_id, row["id"])
        if truthy(execution):
            add("open", execution["state"])
            out["next"] = {"id": row["id"], "title": title, "path": nullish(execution.get("record"), path), "spec": spec,
                           "execution": execution, "next": execution.get("next", UNDEF), "prompt": None}
            continue
        if truthy(record):
            add("open")  # open acceptance evidence: it cannot claim to still wait for design
            continue
        add("next")
        if truthy(spec):
            prompt = "\n".join([f"请按已确认的 SPEC 实现{title}。", f"计划：{path}（{row['id']}）。",
                                f"SPEC：{join(root, spec['id'], spec['file'])}",
                                f"确认记录：{join(root, spec['id'], spec['approval'])}。先核对 SPEC 指纹及前置工作。",
                                *[line for line in notes if test(r"^- 目标[:：]", line)],
                                "不另出画板，不改已确认规则。按 SPEC 跑隔离样例并提交验证结果，留给用户验收；不要自行签字、提交或合并。"]
                               ) if truthy(spec["approval"]) else None
            out["next"] = {"id": row["id"], "title": title, "next": "SPEC 已确认 · 待安排实现" if truthy(spec["approval"]) else "SPEC 待确认",
                           "path": path, "spec": spec, "prompt": prompt, "model": None}
            continue
        preview_id = next((k for k in links if k == folder or k.startswith(folder + "-")), UNDEF)
        file = links[preview_id].get("draftPreview", UNDEF) if truthy(preview_id) else preview_id
        preview = ({"id": preview_id, "file": file}
                   if isinstance(file, str) and test(r"^review\/[a-z0-9-]+\.html$", file, "i") and mtime(join(root, preview_id, file)) is not None
                   else None)
        visual_approved = has_visual_approval(root, preview)
        nxt = ("设计稿已定稿，待补交接包" if visual_approved else "设计稿待确认" if preview else "待开始设计" if row["needsDesign"] else "待补规范")
        prompt_lines = [f"请处理{title}，先读 {path} 中对应章节。", *notes]
        if preview:
            where = join(root, preview["id"], preview["file"])
            prompt_lines.append(f"用户已确认的画板：{where}。保持画板，不拿历史首稿做依据。" if visual_approved
                                else f"已有设计稿：{where}。先了解现稿和用户最新反馈，不把预览当定稿。")
        if row["needsDesign"]:
            prompt_lines.append("用 ui-design-handoff 补齐交接包，按规范关走独立复核。不启动实现，不改应用代码。" if visual_approved
                                else "用 ui-design-handoff 按我的反馈调整画板，先给我看，不改应用代码。没有新反馈就停在评审。" if preview
                                else "用 ui-design-handoff 开始画板设计，先给我看设计稿，不改应用代码。")
        else:
            prompt_lines.append("这项不需要单独出画板；先把文案与规则补进 SPEC，等我确认，不改应用代码。")
        design_model = (model_policy.get("design") if isinstance(model_policy, dict) else None) if row["needsDesign"] else False
        out["next"] = {"id": row["id"], "title": title, "next": nxt, "path": path, "preview": preview, "visualApproved": visual_approved,
                       **require_model("\n".join(prompt_lines), design_model)}
    # No next item left: up to the last one (last) or everything done and landed (finished).
    left = any(r["status"] in ("next", "todo") for r in out["rows"])
    out["end"] = ("finished" if all(r["status"] == "done" for r in out["rows"]) else "last") if out["rows"] and not left else None
    return out


def find_drafts(root: Any, package_ids: List[str]) -> List[Dict[str, Any]]:
    """Design drafts outside every package: folders with .html, three levels deep."""
    def inside(rel: str) -> bool:
        return any(rel == p or rel.startswith(p + "/") for p in package_ids)

    out: List[Dict[str, Any]] = []

    def visit(rel: str, depth: int) -> None:
        entries = readdir(join(root, rel))
        pages = [e.name for e in entries if is_file_entry(e) and e.name.endswith(".html")]
        if rel and pages:
            times = [mtime(join(root, rel, f)) for f in pages]
            i = js_index_of(times, js_max(times))
            out.append({"id": rel, "count": len(pages), "at": times[i] if i >= 0 else UNDEF, "latest": pages[i] if i >= 0 else UNDEF})
        if depth > 0:
            for e in entries:
                sub_rel = join(rel, e.name)
                if is_dir_entry(e) and not test(r"^[._]|\.v\d+-", e.name) and not inside(sub_rel):
                    visit(sub_rel, depth - 1)

    visit("", 3)
    return js_sorted(out, lambda a, b: sub(b["at"], a["at"]))


def read_leftovers(st: RepoState, claimed: set, items: List[Dict[str, Any]]) -> List[Dict[str, Any]]:
    """Unfinished things in a design repository: dirty or unpushed main, branches no package or row claims."""
    out: List[Dict[str, Any]] = []
    main = st.trees[0]
    md = st.dirty(main["path"])
    if md["files"]:
        out.append({"repo": st.name, "branch": st.main, "main": True, "path": main["path"], "dirty": len(md["files"]),
                    "files": md["files"][:3], "at": md["newest"]})
    if st.push is not None and truthy(st.push["ahead"]):
        out.append({"repo": st.name, "branch": st.main, "main": True, "unpushed": st.push["ahead"], "upstream": st.push["upstream"],
                    "at": nullish((st.branches.get(st.main) or {}).get("at"), None)})
    for b in st.branches.values():
        if b["name"] == st.main or f"{st.path}\0{b['name']}" in claimed:
            continue
        tree = next((t for t in st.trees[1:] if t["branch"] == b["name"]), None)
        d = st.dirty(tree["path"]) if tree is not None else {"files": [], "newest": None}
        uniq = st.unique(b["name"]) if truthy(b["ahead"]) else 0
        task = None
        for i in items:
            key = record_name(i["rel"])
            if test(r"\d", key) and js_len(key) >= 4 and test(f"(^|[/_-]){escape_js(key)}($|[/_-])", b["name"], "i"):
                task = i
                break
        out.append({"repo": st.name, "branch": b["name"], "path": tree["path"] if tree is not None else None,
                    "dirty": len(d["files"]), "unique": uniq, "designFiles": st.design_files(b["name"]) if truthy(uniq) else 0,
                    "upstream": b["upstream"], "oddUpstream": truthy(b["upstream"]) and not b["upstream"].endswith(f"/{b['name']}"),
                    "at": latest([b["at"], d["newest"]]),
                    "task": {"name": record_name(task["rel"]), "state": task["state"], "path": task["path"]} if task is not None else None})
    return out


# ---------- the board ----------

def _pmap(pool: concurrent.futures.ThreadPoolExecutor, fn: Callable[..., Any], items: List[Any]) -> List[Any]:
    return [f.result() for f in [pool.submit(fn, item) for item in items]]


def collect(config: Dict[str, Any], now: float, *, visible: Optional[Dict[str, Any]] = None,
            node_path: Optional[str] = None, skill: Optional[_bridge.Skill] = None) -> Dict[str, Any]:
    """flow-board ``collect(config, now)``. ``visible`` maps project_id → bool (protocol §5.35.2)."""
    return collect_with_scope(config, now, visible=visible, node_path=node_path, skill=skill)[0]


def collect_with_scope(config: Dict[str, Any], now: float, *, visible: Optional[Dict[str, Any]] = None,
                       node_path: Optional[str] = None,
                       skill: Optional[_bridge.Skill] = None) -> Tuple[Dict[str, Any], Dict[str, Any]]:
    """``collect`` plus what the projection needs and flow-board does not print (§5.35.4).

    The scope holds every registered project with its visibility, the roadmap each planned
    card came from and the repository path of each leftover (its ``repo`` is only a folder
    name); none of them enters the collector output, so parity is unaffected.
    """
    started = time.monotonic()
    root = config.get("designRoot", UNDEF)
    ids = find_packages(root)
    raw_registry = read_text(config.get("registry", UNDEF))
    registry = json_parse(raw_registry if raw_registry is not None else '{"projects":[]}')
    # flow-board throws without "packages" once there is a package; Pilot reads a missing map as empty (§5.35.2).
    links = config.get("packages")
    links = links if isinstance(links, dict) else {}
    model_policy = nullish(config.get("promptModels"), {})
    roadmaps_cfg = nullish(config.get("roadmaps"), [])

    def link_for(ident: str) -> Dict[str, Any]:
        """A planned package inherits its parent's repo and the acceptance record of its number; links.json still wins."""
        m = search(r"^(p\d+-\d+)(?:-|$)", basename(ident), "i")
        wp = m.group(1).upper() if m else UNDEF
        roadmap = next((r for r in roadmaps_cfg if r.get("parent") == dirname(ident)
                        and wp.startswith(js_str(r.get("prefix", UNDEF)) + "-")), UNDEF) if truthy(wp) else wp
        repo = opt(links.get(roadmap["parent"]), "repo") if truthy(roadmap) else roadmap
        link: Dict[str, Any] = {}
        if truthy(repo):
            link.update({"repo": repo, "records": [f"docs/acceptance/records/{wp}.md"]})
        entry = links.get(ident)
        if isinstance(entry, dict):
            link.update(entry)
        return link

    design_repos = unique([resolve(r) for r in (link_for(i).get("repo") for i in ids) if truthy(r)])
    design_set = set(design_repos)
    only_design = True if "onlyDesignProjects" not in config else truthy(config["onlyDesignProjects"])
    overrides = visible if isinstance(visible, dict) else {}

    def shown(path: Any) -> bool:
        return not only_design or resolve(path) in design_set

    def shown_project(p: Dict[str, Any]) -> bool:
        override = overrides.get(p.get("project_id")) if isinstance(p.get("project_id"), str) else None
        return bool(override) if isinstance(override, bool) else shown(p["path"])

    in_scope = [p for p in registry["projects"] if shown_project(p)]
    repo_of = repo_reader()
    dirs = [join(root, i) for i in ids]
    if skill is None:
        skill = _bridge.Skill(config.get("skill", UNDEF), _bridge.find_node(node_path))
        skill.load(dirs, [d for d in dirs if truthy(mtime(join(d, "workflow.json")))])

    with concurrent.futures.ThreadPoolExecutor(max_workers=WORKERS) as pool:
        package_futures = [pool.submit(read_package, root, i, link_for(i), now, skill, model_policy, repo_of) for i in ids]
        project_futures = [pool.submit(read_project, p, now) for p in in_scope]
        drafts = find_drafts(root, ids)
        read = [f.result() for f in package_futures]
        projects = [f.result() for f in project_futures]

        # Skill prompts (phase 2 of the bridge), then the model requirement.
        calls: List[Dict[str, Any]] = [{"name": r["prompt"].name, "args": r["prompt"].args} for r in read if isinstance(r["prompt"], SkillPrompt)]
        new_design_args = [{"name": "start", "args": {"base": "{{base}}", "baseTitle": "{{baseTitle}}", "repo": "{{repo}}",
                                                      "title": "{{title}}", "want": "{{want}}"}},
                           {"name": "draw", "args": {"title": "{{title}}", "want": "{{want}}"}}] if skill.has_prompts else []
        resolved = iter(skill.prompts(calls + new_design_args)) if calls or new_design_args else iter(())
        packages = []
        for r in read:
            prompt = next(resolved) if isinstance(r["prompt"], SkillPrompt) else r["prompt"]
            packages.append({**r["p"], **require_model(prompt, r["model"])})
        start_text, draw_text = (next(resolved), next(resolved)) if new_design_args else (None, None)

        roadmaps = [r for r in (read_roadmap(root, link, packages, model_policy, links, now, repo_of) for link in roadmaps_cfg) if r]
        # Waiting for you: the plan's next item first, then landing cards of items without a package.
        planned = [r["next"] for r in roadmaps if truthy(r["next"])] + [card for r in roadmaps for card in r["landing"]]
        # A signed package that only needs landing does not block the ones after it (after waits for the signature).
        unsigned = {p["id"]: p["title"] for p in packages if p["stage"] not in ("signed", "land")}
        open_list = []
        for p in js_sorted([p for p in packages if p["stage"] != "signed"], lambda a, b: sub(nullish(b["activity"], 0), nullish(a["activity"], 0))):
            blocked_by = [unsigned[i] for i in p["after"] if i in unsigned]
            held = hold(p, blocked_by)
            open_list.append({**held, "blockedBy": blocked_by, "prompt": None if held["who"] == "blocked" else p["prompt"]})

        def tidy_only(p: Dict[str, Any]) -> int:
            return int(p["stage"] == "land" and all(i["kind"] == "cleanup" for i in p["landing"]))

        waiting = [p["id"] for p in js_sorted([p for p in open_list if p["who"] in ("decide", "dispatch")],
                                              lambda a, b: _js_or_cmp(locale_compare(a["who"], b["who"]), tidy_only(a) - tidy_only(b),
                                                                      sub(nullish(a["since"], 0), nullish(b["since"], 0))))]
        live = [p for p in projects if not truthy(p.get("missing"))]

        claimed = set()
        for i in ids:
            link = link_for(i)
            if truthy(link.get("repo")):
                for b in nullish(link.get("branches"), []):
                    claimed.add(f"{resolve(link['repo'])}\0{js_str(b)}")
        for r in roadmaps:
            repo = next((p for p in packages if p["id"] == r["id"]), {}).get("repo")
            if truthy(repo):
                for b in r["claimed"]:
                    claimed.add(f"{resolve(repo)}\0{js_str(b)}")
        items_of = {resolve(p["path"]): p["items"] for p in live}

        def weight(item: Dict[str, Any]) -> int:
            if truthy(item.get("dirty")) and not truthy(item.get("main")):
                return 0
            return 1 if truthy(item.get("unique")) else 2 if truthy(item.get("main")) else 3

        def leftovers_of(repo: str) -> List[Tuple[Dict[str, Any], str]]:
            st = repo_of(repo)
            return [(x, st.path) for x in read_leftovers(st, claimed, items_of.get(repo, []))] if st is not None else []

        leftovers = js_sorted([x for group in _pmap(pool, leftovers_of, design_repos) for x in group],
                              lambda a, b: _js_or_cmp(weight(a[0]) - weight(b[0]),
                                                      sub(nullish(b[0].get("at"), 0), nullish(a[0].get("at"), 0))))

    # A record already listed as「等你签字」is not counted again as 待体验.
    listed = {r["path"] for p in open_list if p["stage"] == "sign" for r in p["records"]}
    trials = js_sorted([{**i, "project": p["name"]} for p in live for i in p["items"] if i["state"] == "accept" and i["path"] not in listed],
                       lambda a, b: sub(b["at"], a["at"]))

    registered = {p["path"] for p in registry["projects"]}
    unregistered = []
    for r in nullish(config.get("repoRoots"), []):
        for name in list_names(r):
            candidate = join(r, name)
            if candidate not in registered and shown(candidate) and mtime(join(r, name, ".git")) is not None:
                unregistered.append(name)

    design_model = model_policy.get("design") if isinstance(model_policy, dict) else None
    new_design = None
    if skill.has_prompts:
        bases = js_sorted([p for p in packages if truthy(p["canStart"]) and not any(p["id"].startswith(f"{i}/") for i in ids)],
                          lambda a, b: sub(nullish(b["activity"], 0), nullish(a["activity"], 0)))
        new_design = {"model": require_model("draft", design_model)["model"],
                      "bases": [{"id": p["id"], "dir": p["dir"], "title": p["title"], "repo": p["repo"]} for p in bases],
                      "start": require_model(start_text, design_model)["prompt"],
                      "draw": require_model(draw_text, design_model)["prompt"]}

    scope = {
        "projects": [{"project_id": p.get("project_id"), "name": basename(p["path"]), "path": p["path"],
                      "has_design": resolve(p["path"]) in design_set, "default": shown(p["path"]), "visible": shown_project(p)}
                     for p in registry["projects"] if isinstance(p.get("path"), str)],
        "planned_roadmaps": [r["id"] for r in roadmaps if truthy(r["next"])] + [r["id"] for r in roadmaps for _ in r["landing"]],
        "leftover_repos": [path for _, path in leftovers],
    }
    return {
        "version": VERSION,
        "scannedAt": now, "tookMs": int((time.monotonic() - started) * 1000),
        "waiting": waiting, "planned": planned, "trials": trials, "open": open_list,
        "signed": js_sorted([p for p in packages if p["stage"] == "signed"], lambda a, b: sub(b["since"], a["since"])),
        "roadmaps": [{"id": r["id"], "title": r["title"], "path": r["path"], "rows": r["rows"], "end": r["end"]} for r in roadmaps],
        "leftovers": [item for item, _ in leftovers], "drafts": drafts,
        "projects": live,
        "hidden": len(registry["projects"]) - len(in_scope),
        "missing": [p["name"] for p in projects if p.get("missing") == "path"],
        "noRecords": [p["name"] for p in projects if p.get("missing") == "records"],
        "unregistered": js_default_sort(unregistered),
        "skillError": nullish(skill.error, None),
        "newDesign": new_design,
    }, scope


def _js_or_cmp(*values: Any) -> Any:
    """``a || b || c`` over comparator results."""
    for value in values[:-1]:
        if truthy(value):
            return value
    return values[-1]
