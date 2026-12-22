"""Python side of the skill bridge (protocol §5.35.8).

The design gate, the review rounds of the gate, the ledger and the skill's prompt texts
are the skill's own JavaScript. The collector never re-implements them: it runs
``skill_bridge.mjs`` with node, in two calls per scan:

1. ``gate`` for every design package and ``resume`` for every package with a ledger;
2. ``prompt`` for every skill prompt the rules picked (and the new-design prompts).

Failures never stop a scan: without node, a skill folder or loadable modules the
board keeps everything else and reports ``skill_error`` (「技能读不了：…」).
"""

from __future__ import annotations

import json
import math
import os
import shutil
import subprocess
from pathlib import Path
from typing import Any, Dict, Iterable, List, Optional

from .jscompat import UNDEF, truthy

BRIDGE = Path(__file__).with_name("skill_bridge.mjs")
TIMEOUT_SECONDS = 30
NODE_FALLBACKS = ("/usr/local/bin/node", "/opt/homebrew/bin/node")
NO_SKILL = "links.json 里没写 skill"
_CONSTANTS = {"NaN": math.nan, "Infinity": math.inf, "-Infinity": -math.inf, "undefined": UNDEF}


class BridgeError(Exception):
    """The bridge could not run or did not answer; the message is one line."""


def find_node(configured: Optional[str] = None) -> Optional[str]:
    """The node to run: the configured one, else PATH, else the usual install places."""
    if configured:
        return configured if os.path.isfile(configured) and os.access(configured, os.X_OK) else None
    found = shutil.which("node")
    if found:
        return found
    for candidate in (*NODE_FALLBACKS, os.path.expanduser("~/.npm-global/bin/node")):
        if os.path.isfile(candidate) and os.access(candidate, os.X_OK):
            return candidate
    return None


def encode(value: Any) -> Any:
    """Make a value JSON-safe for the bridge: undefined keys dropped, NaN/±Infinity tagged."""
    if isinstance(value, float) and not math.isfinite(value):
        return {"$js": "NaN" if math.isnan(value) else ("Infinity" if value > 0 else "-Infinity")}
    if isinstance(value, dict):
        return {k: encode(v) for k, v in value.items() if v is not UNDEF}
    if isinstance(value, (list, tuple)):
        return [{"$js": "undefined"} if v is UNDEF else encode(v) for v in value]
    if value is UNDEF:
        return None
    return value


def _revive(obj: Dict[str, Any]) -> Any:
    if len(obj) == 1 and isinstance(obj.get("$js"), str) and obj["$js"] in _CONSTANTS:
        return _CONSTANTS[obj["$js"]]
    return obj


def first_line(text: Any) -> str:
    return str(text).split("\n")[0]


def run(node: str, skill: str, ops: List[Dict[str, Any]], timeout: float = TIMEOUT_SECONDS) -> Dict[str, Any]:
    """One bridge call. Raises BridgeError when node fails, times out or answers nonsense."""
    payload = json.dumps(encode({"skill": skill, "ops": ops}), ensure_ascii=False, allow_nan=False).encode("utf-8")
    try:
        proc = subprocess.run([node, str(BRIDGE)], input=payload, capture_output=True, timeout=timeout, check=False)
    except subprocess.TimeoutExpired:
        raise BridgeError(f"桥接超过 {int(timeout)} 秒没有返回") from None
    except OSError as exc:
        raise BridgeError(f"node 运行不了（{exc.strerror or exc}）") from None
    if proc.returncode != 0:
        reason = proc.stderr.decode("utf-8", errors="replace").strip() or f"node 退出码 {proc.returncode}"
        raise BridgeError(first_line(reason))
    try:
        answer = json.loads(proc.stdout.decode("utf-8", errors="replace"), object_hook=_revive)
    except ValueError:
        raise BridgeError("桥接的输出不是 JSON") from None
    if not isinstance(answer, dict) or not isinstance(answer.get("results"), list) or len(answer["results"]) != len(ops):
        raise BridgeError("桥接的输出缺少结果")
    return answer


class Skill:
    """What the collector knows about the skill for one scan (flow-board ``loadSkill`` + ``readGate``)."""

    def __init__(self, folder: Any, node: Optional[str]):
        self.folder = folder
        self.node = node
        self.error: Optional[str] = None
        self.has_gate = False
        self.has_prompts = False
        self.has_resume = False
        self._gates: Dict[str, Dict[str, Any]] = {}
        self._resumes: Dict[str, Dict[str, Any]] = {}

    # ---- phase 1 ----
    def load(self, dirs: Iterable[str], ledger_dirs: Iterable[str]) -> None:
        if not truthy(self.folder):
            self.error = NO_SKILL
            return
        if not self.node:
            self.error = "技能读不了：找不到 node"
            return
        dirs, ledger_dirs = list(dirs), list(ledger_dirs)
        ops = [{"op": "gate", "dir": d} for d in dirs] + [{"op": "resume", "dir": d} for d in ledger_dirs]
        try:
            answer = run(self.node, self.folder, ops)
        except BridgeError as exc:
            self.error = f"技能读不了：{exc}"
            return
        if "error" in answer:
            self.error = f"技能读不了：{first_line(answer['error'])}"
            return
        loaded = answer.get("loaded") or {}
        self.has_gate = bool(loaded.get("gate"))
        self.has_prompts = bool(loaded.get("prompts"))
        self.has_resume = bool(loaded.get("resume"))
        results = answer["results"]
        for d, result in zip(dirs, results[:len(dirs)]):
            self._gates[d] = result
        for d, result in zip(ledger_dirs, results[len(dirs):]):
            self._resumes[d] = result

    def read_gate(self, directory: str) -> Optional[Dict[str, Any]]:
        """flow-board ``readGate``: gateState + designReviews, a fallback when they throw, None without the skill."""
        if not self.has_gate:
            return None
        result = self._gates.get(directory)
        if result is not None and "ok" in result:
            return result["ok"]
        reason = first_line(result["error"]) if result is not None and "error" in result else "桥接没有返回这个包"
        return {"state": "unchecked", "who": "designer", "next": f"规范关读不了这个包：{reason}",
                "since": None, "approval": None, "reviews": []}

    def resume(self, directory: str) -> Any:
        """``workflow.resume(dir)``; raises like the JavaScript call would."""
        result = self._resumes.get(directory)
        if result is None or "ok" not in result:
            raise RuntimeError(result.get("error") if result else "resume was not asked")
        return result["ok"]

    # ---- phase 2 ----
    def prompts(self, calls: List[Dict[str, Any]]) -> List[Any]:
        """Resolve skill prompts. A prompt that throws fails the scan, as it fails flow-board's."""
        if not calls:
            return []
        try:
            answer = run(self.node, self.folder, [{"op": "prompt", "name": c["name"], "args": c["args"]} for c in calls])
        except BridgeError as exc:
            self.error = f"技能读不了：{exc}"
            self.has_prompts = False
            return [None] * len(calls)
        if "error" in answer:  # the skill loaded for phase 1 but not now (changed in between)
            self.error = f"技能读不了：{first_line(answer['error'])}"
            self.has_prompts = False
            return [None] * len(calls)
        out = []
        for call, result in zip(calls, answer["results"]):
            if "ok" not in result:
                raise RuntimeError(f"技能提示词 {call['name']} 出错：{first_line(result.get('error', '没有返回'))}")
            out.append(result["ok"])
        return out
