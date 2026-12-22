"""Qoder progress signal: a port of flow-board ``lib/qoder-progress.mjs`` (protocol §5.35.1).

Read-only workflow signal. Never serves Qoder transcripts, snippets, prompts or session
IDs: the result is only ``{stage, startedAt, updatedAt, ended, active}``.

One deliberate difference: JavaScript parses every transcript once per worktree; here
each file is parsed once and the per-worktree pass runs over the parsed rows. Parsing a
line never depends on the worktree, so the result is the same.
"""

from __future__ import annotations

import math
import os
import stat as _stat
from typing import Any, Dict, List, Optional

from .jscompat import (date_parse, get, is_file_entry, join, js_slice, js_sorted, js_str, json_parse, mtime_ms_of, nullish,
                       opt, read_text, readdir, truthy)
from .jsre import split, test

FRESH = 15 * 60_000
LOOKBACK = 24 * 60 * 60_000
MAX_BYTES = 4 * 1024 * 1024
MAX_FILES = 12
_STOPPED = ("end_turn", "stop_sequence", "max_tokens", "refusal")
_SKIP = object()  # a line JSON.parse rejects


def _task_text(message: Any) -> Any:
    content = opt(message, "content")
    if isinstance(content, str):
        return content
    if isinstance(content, list):
        for x in content:
            if get(x, "type") == "text":  # x.type throws on null, as in JavaScript
                return nullish(opt(x, "text"), "")
        return ""
    return ""


def _parse_rows(jsonl: str) -> List[Any]:
    rows: List[Any] = []
    for line in jsonl.split("\n"):
        try:
            rows.append(json_parse(line))
        except (ValueError, RecursionError):
            rows.append(_SKIP)
    return rows


def _progress(rows: List[Any], ident: str, tree: str) -> Optional[Dict[str, Any]]:
    task: Optional[Dict[str, Any]] = None
    for row in rows:
        if row is _SKIP:
            continue
        at = date_parse(opt(row, "timestamp"))
        if not math.isfinite(at) or truthy(row.get("isSidechain")):
            continue
        kind = row.get("type")
        if kind == "user" and not truthy(row.get("sourceToolAssistantUUID")) and not truthy(row.get("isMeta")):
            body = _task_text(row.get("message"))
            if not truthy(body) or not test(r"^任务[:：]", js_str(body)):
                continue
            task = None
            if not isinstance(body, str):
                raise TypeError("body.slice(...).split is not a function")
            first = split(r"\r?\n|\\n", js_slice(body, 0, 900))[0]
            if ident not in first or tree not in js_slice(body, 0, 2400):
                continue
            if test(r"独立.{0,8}验收|重新验收|重验.*验收", first):
                stage = "acceptance"
            elif test(r"独立复核|独立.{0,5}评审", first):
                stage = "review"
            else:
                stage = None
            if stage:
                task = {"stage": stage, "startedAt": at, "updatedAt": at, "ended": False}
        elif (task is not None and not task["ended"]
              and (kind == "assistant" or (kind == "user" and truthy(row.get("sourceToolAssistantUUID"))))):
            task["updatedAt"] = max(task["updatedAt"], at)
            if kind == "assistant" and opt(row.get("message"), "stop_reason") in _STOPPED:
                task["ended"] = True
    return task


def task_progress(jsonl: str, ident: str, tree: str) -> Optional[Dict[str, Any]]:
    """flow-board ``taskProgress``: the latest independent review/acceptance task for one worktree."""
    return _progress(_parse_rows(jsonl), ident, tree)


def qoder_progress(directory: Any, ident: str, trees: List[str], now: float) -> Optional[Dict[str, Any]]:
    """flow-board ``qoderProgress``; None on any error."""
    if not truthy(directory) or not trees:
        return None
    try:
        files = []
        for entry in readdir(directory):
            if not is_file_entry(entry) or not test(r"^[a-f0-9-]{36}\.jsonl$", entry.name, "i"):
                continue
            path = join(directory, entry.name)
            try:
                st = os.lstat(path)
            except OSError:
                continue
            at = mtime_ms_of(st)
            if _stat.S_ISREG(st.st_mode) and now - at < LOOKBACK and st.st_size <= MAX_BYTES:
                files.append({"file": path, "at": at})
        files = js_sorted(files, lambda a, b: b["at"] - a["at"])[:MAX_FILES]
        signals = []
        for f in files:
            raw = read_text(f["file"])
            rows = _parse_rows(raw if raw is not None else "")
            for tree in trees:
                signal = _progress(rows, ident, tree)
                if signal:
                    signals.append(signal)
        signals = js_sorted([t for t in signals if t["startedAt"] <= now], lambda a, b: b["startedAt"] - a["startedAt"])
        phases = [t for t in signals
                  if not t["ended"] and now - t["updatedAt"] <= FRESH
                  and not any(later["ended"] and later["startedAt"] > t["startedAt"] and later["updatedAt"] >= t["updatedAt"]
                              and (later["stage"] == t["stage"] or later["stage"] == "acceptance") for later in signals)]
        if phases:
            return {**phases[0], "active": True}
        if signals and signals[0]["ended"]:
            return {**signals[0], "active": False}
        return None
    except Exception:  # noqa: BLE001 - mirrors the JavaScript catch-all
        return None
