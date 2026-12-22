"""Parity check between flow-board's collector and the core port (protocol §5.35.7).

    python3 -m kanpilot.workspace.parity --links <links.json> --board <flow-board folder>

Runs flow-board's ``collect(config, now)`` under node and the core ``collect`` with the
same ``now`` and the same links, normalises both (``scannedAt``/``tookMs`` dropped, null
equal to missing, NaN as null) and lists every path whose value differs. Exit status:
0 no difference, 1 differences, 2 the check itself failed or a run was not read-only.

Read-only guard (§5.35.7, KP-DT03 T9): before and after both runs, the
``git status --porcelain`` of every worktree of every registered or linked repository and
the SHA-256 of every file under the design root must stay the same.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import math
import os
import subprocess
import sys
import time
from pathlib import Path
from typing import Any, Dict, List, Optional, Tuple

from . import bridge
from .collect import collect, git, worktrees
from .jscompat import UNDEF, json_parse, read_text

_JS_RUNNER = """
import { readFileSync } from "node:fs";
const { collect } = await import(process.env.PARITY_COLLECT_URL);
const config = JSON.parse(readFileSync(process.env.PARITY_LINKS, "utf8"));
const state = await collect(config, Number(process.env.PARITY_NOW));
process.stdout.write(JSON.stringify(state));
"""
_DROPPED = ("scannedAt", "tookMs")


def run_flow_board(node: str, board: Path, links: Path, now: int, timeout: float = 300) -> Tuple[Dict[str, Any], float]:
    env = dict(os.environ, PARITY_COLLECT_URL=(board / "lib" / "collect.mjs").resolve().as_uri(), PARITY_LINKS=str(links),
               PARITY_NOW=str(now))
    started = time.monotonic()
    proc = subprocess.run([node, "--input-type=module", "-e", _JS_RUNNER], env=env, capture_output=True, timeout=timeout, check=False)
    took = time.monotonic() - started
    if proc.returncode != 0:
        raise RuntimeError("flow-board collect failed: " + proc.stderr.decode("utf-8", errors="replace").strip()[-2000:])
    return json.loads(proc.stdout.decode("utf-8")), took


def normalize(value: Any) -> Any:
    """null equals missing, NaN/±Infinity print as null, undefined is missing."""
    if value is UNDEF or (isinstance(value, float) and not math.isfinite(value)):
        return None
    if isinstance(value, dict):
        out = {}
        for k, v in value.items():
            n = normalize(v)
            if n is not None:
                out[k] = n
        return out
    if isinstance(value, (list, tuple)):
        return [normalize(v) for v in value]
    return value


def _equal(a: Any, b: Any) -> bool:
    if isinstance(a, bool) != isinstance(b, bool):
        return False
    return a == b


def diff(a: Any, b: Any, path: str = "$", out: Optional[List[Tuple[str, Any, Any]]] = None, limit: int = 200) -> List[Tuple[str, Any, Any]]:
    """Paths where ``a`` (flow-board) and ``b`` (core) differ."""
    out = [] if out is None else out
    if len(out) >= limit:
        return out
    if isinstance(a, dict) and isinstance(b, dict):
        for key in sorted(set(a) | set(b)):
            if key not in a:
                out.append((f"{path}.{key}", "<missing>", b[key]))
            elif key not in b:
                out.append((f"{path}.{key}", a[key], "<missing>"))
            else:
                diff(a[key], b[key], f"{path}.{key}", out, limit)
    elif isinstance(a, list) and isinstance(b, list):
        if len(a) != len(b):
            out.append((f"{path}.length", len(a), len(b)))
        for i, (x, y) in enumerate(zip(a, b)):
            diff(x, y, f"{path}[{i}]", out, limit)
    elif not _equal(a, b):
        out.append((path, a, b))
    return out


def _short(value: Any, width: int = 160) -> str:
    text = value if isinstance(value, str) else json.dumps(value, ensure_ascii=False)
    return text if len(text) <= width else text[: width - 1] + "…"


# ---------- read-only guard ----------

def _repos(config: Dict[str, Any]) -> List[str]:
    raw = read_text(config.get("registry"))
    registry = json_parse(raw) if raw is not None else {"projects": []}
    paths = {p["path"] for p in registry.get("projects", []) if isinstance(p.get("path"), str)}
    for link in (config.get("packages") or {}).values():
        if isinstance(link, dict) and isinstance(link.get("repo"), str):
            paths.add(link["repo"])
    return sorted(p for p in paths if os.path.isdir(p))


def readonly_snapshot(config: Dict[str, Any]) -> Dict[str, Any]:
    trees: Dict[str, Optional[str]] = {}
    for repo in _repos(config):
        for tree in worktrees(repo) or [{"path": repo}]:
            trees[tree["path"]] = git(tree["path"], "status", "--porcelain", "--untracked-files=all")
    files: Dict[str, str] = {}
    root = config.get("designRoot")
    if isinstance(root, str) and os.path.isdir(root):
        for folder, dirs, names in os.walk(root):
            dirs[:] = [d for d in dirs if d != ".git"]
            for name in names:
                path = os.path.join(folder, name)
                try:
                    with open(path, "rb") as fh:
                        files[path] = hashlib.sha256(fh.read()).hexdigest()
                except OSError:
                    files[path] = "<unreadable>"
    return {"git": trees, "files": files}


def readonly_changes(before: Dict[str, Any], after: Dict[str, Any]) -> List[str]:
    changes = []
    for key in ("git", "files"):
        for path in sorted(set(before[key]) | set(after[key])):
            if before[key].get(path) != after[key].get(path):
                changes.append(f"{key}: {path}")
    return changes


# ---------- main ----------

def main(argv: Optional[List[str]] = None) -> int:
    parser = argparse.ArgumentParser(prog="python3 -m kanpilot.workspace.parity", description=__doc__.split("\n\n")[0])
    parser.add_argument("--links", required=True, type=Path, help="flow-board links.json")
    parser.add_argument("--board", required=True, type=Path, help="flow-board folder (holds lib/collect.mjs)")
    parser.add_argument("--now", type=int, help="scan time in ms (default: now)")
    parser.add_argument("--node", help="node to use (default: PATH)")
    parser.add_argument("--limit", type=int, default=60, help="most differences to list")
    parser.add_argument("--dump", type=Path, help="write flow-board.json and core.json into this folder")
    parser.add_argument("--no-readonly-check", action="store_true", help="skip the git status / file hash guard")
    args = parser.parse_args(argv)

    node = bridge.find_node(args.node)
    if not node:
        print("找不到 node", file=sys.stderr)
        return 2
    raw = read_text(str(args.links))
    if raw is None:
        print(f"读不了 {args.links}", file=sys.stderr)
        return 2
    config = json_parse(raw)
    now = args.now if args.now is not None else int(time.time() * 1000)

    before = None if args.no_readonly_check else readonly_snapshot(config)
    js, js_took = run_flow_board(node, args.board, args.links, now)
    started = time.monotonic()
    py = collect(config, now, node_path=args.node)
    py_took = time.monotonic() - started
    changes = [] if before is None else readonly_changes(before, readonly_snapshot(config))

    left = normalize({k: v for k, v in js.items() if k not in _DROPPED})
    right = normalize({k: v for k, v in py.items() if k not in _DROPPED})
    if args.dump:
        args.dump.mkdir(parents=True, exist_ok=True)
        (args.dump / "flow-board.json").write_text(json.dumps(left, ensure_ascii=False, indent=1), encoding="utf-8")
        (args.dump / "core.json").write_text(json.dumps(right, ensure_ascii=False, indent=1), encoding="utf-8")
    found = diff(left, right, limit=args.limit)

    sizes = ", ".join(f"{k} {len(left[k])}" for k in ("waiting", "planned", "trials", "open", "signed", "roadmaps", "leftovers",
                                                      "drafts", "projects") if isinstance(left.get(k), list))
    print(f"now={now}  flow-board {js_took:.2f}s  core {py_took:.2f}s  ({sizes})")
    if before is not None and not changes:
        print(f"只读核对：{len(before['git'])} 个工作树、{len(before['files'])} 个文件，前后没有变化")
    if changes:
        print(f"只读检查没过：{len(changes)} 处变化")
        for line in changes[:40]:
            print("  " + line)
    if found:
        print(f"差异 {len(found)}{'+' if len(found) >= args.limit else ''} 处（左 flow-board，右 core）：")
        for path, a, b in found:
            print(f"  {path}\n    - {_short(a)}\n    + {_short(b)}")
    else:
        print("差异 0 处")
    if changes:
        return 2
    return 1 if found else 0


if __name__ == "__main__":
    sys.exit(main())
