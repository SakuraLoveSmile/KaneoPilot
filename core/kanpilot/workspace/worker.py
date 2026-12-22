"""One manual-track scan in its own process (protocol §5.35.3, §5.35.6).

``workspace-scan`` and the engine refresh run ``python -m kanpilot.workspace.worker``
with a hard timeout, so a hung git or node call can be killed without touching the
caller. stdin: ``{links_file, node_path, visible, now}``; stdout: ``{snapshot}`` or
``{error}`` (one line, never a traceback).
"""

from __future__ import annotations

import json
import sys
from typing import Any, Dict

from .collect import collect_with_scope
from .jscompat import json_parse, read_text
from .projection import project


def scan(request: Dict[str, Any]) -> Dict[str, Any]:
    links_file = request["links_file"]
    raw = read_text(links_file)
    if raw is None:
        return {"error": f"读不了 links.json：{links_file}"}
    try:
        config = json_parse(raw)
    except ValueError as exc:
        return {"error": f"links.json 不是有效的 JSON：{exc}"}
    if not isinstance(config, dict):
        return {"error": "links.json 的顶层不是对象"}
    state, scope = collect_with_scope(config, request["now"], visible=request.get("visible"),
                                      node_path=request.get("node_path"))
    return {"snapshot": project(state, scope)}


def main() -> int:
    try:
        answer = scan(json.loads(sys.stdin.read()))
        text = json.dumps(answer, ensure_ascii=False, allow_nan=False)
    except Exception as exc:  # noqa: BLE001 - reported as one line; the caller keeps the old snapshot
        reason = str(exc).splitlines()[0] if str(exc) else ""
        text = json.dumps({"error": f"扫描出错：{type(exc).__name__}{'：' + reason if reason else ''}"}, ensure_ascii=False)
    sys.stdout.write(text)
    return 0


if __name__ == "__main__":
    sys.exit(main())
