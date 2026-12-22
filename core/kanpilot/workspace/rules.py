"""Manual-track judging rules: a port of flow-board ``lib/rules.mjs`` (protocol §5.35.1).

All pure functions: text or evidence in, stage out. Reading files and git is in
``collect.py``. Progress comes from evidence (frames, review reports, acceptance
records); a hand-written status line in a README only reveals that it went stale.

Keep this file in step with the JavaScript original line by line: the parity
tool (``python3 -m kanpilot.workspace.parity``) compares the whole board.
"""

from __future__ import annotations

from typing import Any, Dict, List, Optional

from .jscompat import UNDEF, ge, gt, js_join, js_sorted, js_str, js_trim, latest, le, num, nullish, sub, truthy
from .jsre import finditer, replace, search, split, test

# 统一开发流程的状态词（development-workflow.md §7），外加旧记录里的同义词。
WORDS = [
    (r"^(未开始|仅计划)", "todo"),
    (r"^实现中", "doing"),
    (r"^待体验", "accept"),
    (r"^(已验收|已发布|DONE\b)", "done"),
    (r"^已结束", "ended"),
    (r"^(已暂停|暂停中?)(?=$|[\s*（(，,。；;：:])", "paused"),
]


def _lines(text: str) -> List[str]:
    return split(r"\r?\n", text)


def state_of(text: str) -> Optional[str]:
    head = replace(r"^[\s*>\-]+", text, "")
    for pattern, state in WORDS:
        if test(pattern, head):
            return state
    return None


def parse_record(text: str) -> Dict[str, str]:
    """任务记录的状态：认「状态：」「**状态**：」「状态为」「Status:」和「## 状态」标题，取第一处。"""
    lines = _lines(text)[:80]
    if any(test(r"当前状态以.*为准", line) for line in lines[:8]):
        return {"state": "moved"}
    for i, line in enumerate(lines):
        if line.startswith("|"):
            continue
        if test(r"^#+\s*(当前)?状态\s*$", line):
            nxt = next((l for l in lines[i + 1:] if js_trim(l)), None)
            s = state_of(nxt) if nxt else None
            if s:
                return {"state": s}
            continue
        for m in finditer(r"(?:状态|\bstatus)\**\s*(?:[:：]|仍?为|\s)\s*", line, "gi"):
            s = state_of(line[m.end():])
            if s:
                return {"state": s}
    return {"state": "unknown"}


def first_date(text: str) -> Optional[str]:
    m = search(r"\d{4}-\d{2}-\d{2}", text)
    return m.group(0) if m else None


def parse_acceptance(text: str) -> Dict[str, Any]:
    """逐轮追加的验收记录：顶部有「当前状态」就以它为准，否则取全文最后一次结论。"""
    lines = _lines(text)
    top = next((l for l in lines[:10] if test(r"当前状态[:：]", l)), None)
    if top:
        rest = replace(r"^.*?当前状态[:：]\s*", top, "")
        label = replace(r"^[\s*]+", rest, "")
        if test(r"^(已验收|通过)", label):
            state = "done"
        elif test(r"^实现中(?=$|[\s*（(：:，,。；;])", label):
            state = "doing"
        elif test(r"^已结束", label):
            state = "ended"
        elif test(r"^(?:已)?暂停", label):
            state = "paused"
        elif test(r"^(?:G\d+\s*)?(?:正式验收\s*)?(?:已)?(?:后移|延期|暂缓)", label):
            state = "deferred"
        else:
            state = "accept"
        return {"state": state, "date": first_date(top)}
    last: Dict[str, Any] = {"state": "unknown", "date": None}
    for i, raw in enumerate(lines):
        if raw.startswith("|"):
            continue
        if test(r"^#+\s*结论\s*$", raw):
            nxt = next((l for l in lines[i + 1:] if js_trim(l)), None)
            line = "- 结论：" + (nxt if nxt is not None else "")
        else:
            line = raw
        done = (test(r"^\**已验收", line) or test(r"状态\s*(?:为|[:：])?\s*\**\s*已验收", line)
                or test(r"^-\s*结论[:：]\s*\**通过", line))
        wait = test(r"(状态|^\*\*).*(等待用户|待用户)(验收|结论|并排签字)", line)
        if done:
            last = {"state": "done", "date": nullish(first_date(line), last["date"])}
        elif wait:
            last = {"state": "accept", "date": nullish(first_date(line), last["date"])}
    return last


def parse_review(text: str, file: str = "") -> Dict[str, Any]:
    """复核报告的结论行。"""
    m = search(r"round-(\d+)", file)
    rnd = int(m.group(1)) if m else 1
    line = next((l for l in _lines(text) if test(r"复核完成[:：]", l)), "")
    n = search(r"(\d+)\s*个缺陷", line)
    if n:
        return {"round": rnd, "defects": int(n.group(1))}
    return {"round": rnd, "defects": 0 if test(r"等待用户并排签字|零缺陷|(无|没有)新?缺陷", line) else None}


def parse_readme_status(text: str) -> Optional[Dict[str, Any]]:
    """README 顶部的手写状态行，以及它自称走到哪一步。"""
    for line in _lines(text)[:15]:
        m = search(r"(?:状态|\bStatus|Package status)\**\s*[:：]\**\s*(.+)$", line, "i")
        if not m:
            continue
        said = js_trim(m.group(1).replace("**", ""))
        return {"said": said, "claims": claimed_stage(said)}
    return None


_OPEN_LABEL = (r"^\s*(?:[-*]\s+)?\**\s*(?:open before sign-?off|签字前(?:还)?(?:没|未|待|要|需要?)(?:解决|处理)(?:的事)?)"
               r"\s*(?:[（(]([^）)]*)[）)])?\s*\**\s*[:：]\s*\**\s*(.+)$")


def parse_open_items(text: Optional[str]) -> Optional[Dict[str, Any]]:
    """README 开头记着的「签字前还没解决」的事：{text, date, count}，没有就是 None。"""
    for line in _lines(text if text is not None else "")[:40]:
        m = search(_OPEN_LABEL, line, "i")
        if not m:
            continue
        body = js_trim(m.group(2).replace("**", ""))
        if not body or test(r"^(无|没有|none)(?=$|[\s。.，,；;（(])", body, "i"):
            return None
        return {"text": body, "date": nullish(first_date(m.group(1) if m.group(1) is not None else ""), first_date(body)),
                "count": len([s for s in split(r"[；;]\s*", body) if js_trim(s)])}
    return None


def claimed_stage(s: str) -> Optional[str]:
    if test(r"implementation not started|nothing is built|实现未开始", s, "i"):
        return "package"
    if test(r"signed off|已签字|已验收", s, "i"):
        return "signed"
    if test(r"下一步[:：]?\s*修复|退回实现方", s):
        return "build"
    if test(r"等待用户(验收|并排签字)", s):
        return "sign"
    if test(r"等待独立复核", s):
        return "review"
    return None


# 看板上的六步，对应 ui-design-handoff 的 5–6、7、8、9、10，再加签字之后的收尾。
RANK = {"package": 0, "gate": 0, "build": 1, "review": 2, "sign": 3, "land": 4, "signed": 5}


def landing_items(f: Dict[str, Any]) -> List[Dict[str, str]]:
    """签字之后还差什么，按先后排好；空列表就是收好了。"""
    items: List[Dict[str, str]] = []

    def add(kind: str, short: str, nxt: str, text: str) -> None:
        items.append({"kind": kind, "short": short, "next": nxt, "text": text})

    main = js_str(f.get("main", UNDEF))
    for c in f["code"]:
        if truthy(c["dirty"]):
            n, branch = js_str(c["dirty"]), js_str(c["branch"])
            add("uncommitted", f"{n} 个没提交", f"签字了，代码还没提交（{n} 个文件）",
                f"{branch}：{n} 个文件没提交{'（含验收记录）' if truthy(c.get('withRecord')) else ''}")
    for c in f["code"]:
        if truthy(c["unique"]):
            n, branch = js_str(c["unique"]), js_str(c["branch"])
            add("unmerged", f"{n} 个提交没合入", f"签字了，分支还没合入 {main}（{n} 个提交）", f"{branch}：{n} 个提交不在 {main} 上")
    loose = [r.get("name", UNDEF) for r in f["records"] if truthy(r.get("uncommitted"))]
    if loose:
        add("record", "记录没提交", "签字了，验收记录还没提交", f"{js_join(loose, '、')} 的验收记录在 {main} 上还没提交")
    if truthy(f.get("ledger")) and f.get("ledger") != "accepted":
        add("ledger", "账本没登记", "签字了，账本还没登记验收", "设计包账本里还没登记这次验收（accept）")
    baselines = f.get("baselines")
    if f.get("tier") == "P" and not (isinstance(baselines, (list, str)) and len(baselines)):
        add("baseline", "没冻结基线", "签字了，还没冻结回归基线", "P 档签字后要冻结回归基线（tools/baseline.mjs freeze）")
    for c in f["code"]:
        if not truthy(c["dirty"]) and not truthy(c["unique"]):
            branch = js_str(c["branch"])
            add("cleanup", "待清理", "已合入，工作树和分支待清理",
                f"{branch}：已合入，工作树还在 {js_str(c['path'])}" if truthy(c.get("path")) else f"{branch}：已合入，分支还没删")
    return items


SLACK = 5 * 60000  # 截帧前后几分钟内的改动算同一轮


def _cell(state: str, text: Any = "") -> Dict[str, Any]:
    return {"state": state, "text": text}


def gate_cell(gate: Optional[Dict[str, Any]]) -> Dict[str, Any]:
    """「规范」那一格。gate 是技能 gate.mjs 的 gateState()：看板不自己判断设计过没过关。"""
    if not truthy(gate):
        return _cell("none", "没读到")
    state = gate.get("state")
    if state == "exempt":
        return _cell("none", "没查")
    if state == "ok":
        return _cell("done", "已定稿")
    if state == "returned":
        return _cell("back", "你退回" if gate.get("by") == "user" else f"退回 {js_str(gate.get('count', UNDEF))} 个")
    if state == "unchecked":
        text = "改过，要重查" if truthy(gate.get("approval")) else "还没查"
    elif state == "broken":
        text = f"{js_str(gate.get('count', UNDEF))} 处没过"
    elif state == "review":
        text = f"第 {js_str(gate.get('round', UNDEF))} 轮复核"
    else:
        text = "等你定稿"
    return _cell("now", text)


def _f(obj: Dict[str, Any], key: str) -> Any:
    """``obj.key`` on a parsed JSON object: a missing key reads as undefined."""
    return obj.get(key, UNDEF)


def _is_zero(value: Any) -> bool:
    """``value === 0``."""
    return isinstance(value, (int, float)) and not isinstance(value, bool) and value == 0


def _top_review(reviews: List[Dict[str, Any]]) -> Optional[Dict[str, Any]]:
    ordered = js_sorted(reviews, lambda a, b: sub(_f(b, "round"), _f(a, "round")))
    return ordered[0] if ordered else None


_gate_field = _f  # a gateState key the bridge dropped was undefined


def derive(e: Dict[str, Any]) -> Dict[str, Any]:
    """由证据推导一个设计包走到哪一步、下一步是什么、该谁动。

    e: {target, impl: {matched, newest}, reviews: [{round, defects, at}], archPending, records: [{name, state, at}],
        started, uiAt, packageAt, readme, gate, landing: {items, known}, openItems, workflow}
    who: decide 等用户判断；dispatch 等用户派活；designer 设计方；builder 执行方；reviewer 复核方；
         blocked 排在别的包后面（见 hold）；paused 你暂停了。
    """
    target = e["target"]
    impl = e["impl"]
    records = e["records"]
    gate = _f(e, "gate")
    if gate is UNDEF:  # `gate = null` destructuring default
        gate = None
    review = _top_review(e["reviews"])
    rv_at = _f(review, "at") if review is not None else UNDEF
    rv_defects = _f(review, "defects") if review is not None else UNDEF
    rv_round = _f(review, "round") if review is not None else UNDEF
    matched = impl["matched"]
    newest = _f(impl, "newest")
    ui_at = _f(e, "uiAt")
    package_at = _f(e, "packageAt")
    # 已结束（停掉不做）的那份不挡签字，算收尾。
    accepted = [r for r in records if _f(r, "state") in ("done", "ended")]
    waiting = next((r for r in records if _f(r, "state") == "accept"), None)
    deferred = [r for r in records if _f(r, "state") == "deferred"]
    frames = f"{js_str(matched)}/{js_str(target)} 帧"
    gates = f"{len(accepted)}/{len(records)} 已验收" if len(records) > 1 else ""
    if review is None:
        mark = "没有记录"
    elif rv_defects is None:
        mark = "没写结论"
    elif truthy(rv_defects):
        mark = f"退回 {js_str(rv_defects)} 个"
    else:
        mark = "零缺陷"
    reviewed = _cell("done" if review is not None else "none", mark)

    def at(stage: str, nxt: Any, who: Any, since: Any, cells: List[Dict[str, Any]], detail: Any = UNDEF) -> Dict[str, Any]:
        return {"stage": stage, "next": nxt, "who": who, "since": since, "cells": cells,
                "detail": "" if detail is UNDEF else detail}

    # 帧比界面代码旧就不作数；但之后有人复核过当前代码的，以复核为准。
    outdated = num(ui_at) > num(newest) + SLACK and not (review is not None and ge(rv_at, ui_at))
    done = _cell("done")
    passed = gate_cell(gate)
    early = truthy(_f(e, "started")) or matched > 0
    gate_state = gate.get("state", UNDEF) if isinstance(gate, dict) else UNDEF
    gate_ok = gate_state in ("ok", "exempt")
    wf = _f(e, "workflow")
    wf = wf if isinstance(wf, dict) else None
    returned = wf is not None and truthy(wf.get("hadUserReturn")) and truthy(wf.get("built"))
    waiting_for_new_build = (returned and truthy(wf.get("userResolveAt"))
                             and (not truthy(wf.get("buildAt")) or le(wf["buildAt"], wf["userResolveAt"])))
    wf_next = wf.get("next", UNDEF) if wf is not None else UNDEF

    def review_cell(suffix: str = "") -> Dict[str, Any]:
        if review is not None:
            return _cell("back" if truthy(rv_defects) else "done", mark + suffix)
        return _cell("todo")

    def wf_since() -> Any:
        return nullish(wf.get("at"), newest, package_at)

    if records and len(accepted) == len(records):
        # 签了字还不算完：代码要进主分支、工作树要清掉（统一开发流程 §7）。
        cells = [done, passed, _cell("done", frames if truthy(matched) else ""), reviewed, _cell("done", gates)]
        landing = _f(e, "landing")
        landing = landing if isinstance(landing, dict) else None
        left = nullish(_f(landing, "items") if landing is not None else UNDEF, [])
        signed_at = latest([_f(x, "at") for x in accepted])
        rest = "、".join(i["short"] for i in left[1:])
        if left:
            r = at("land", left[0]["next"] + (f"；还有{rest}" if rest else ""), "dispatch", signed_at, cells + [_cell("now", left[0]["short"])])
        else:
            r = at("signed", "", None, signed_at,
                   cells + [_cell("done", "已合入" if landing is not None and truthy(_f(landing, "known")) else "")])
    elif truthy(gate) and not gate_ok:
        # 没定稿就不算能开工，不管代码写到哪了。从没定稿过却已经在写，先叫停。
        stop = early and not truthy(gate.get("approval"))
        nxt = f"没过规范关就开工了，先让执行方停下；设计这边{js_str(_gate_field(gate, 'next'))}" if stop else _gate_field(gate, "next")
        r = at("gate", nxt, "dispatch" if stop else _gate_field(gate, "who"), nullish(_gate_field(gate, "since"), package_at),
               [done, passed, _cell("back", "先停下") if early else _cell("todo"), _cell("todo"), _cell("todo", gates)],
               "" if stop else _gate_field(gate, "detail"))
        r["stop"] = stop
    elif gate_ok and wf is not None and _has_items(wf.get("questions")):
        # 执行方碰到设计里的冲突或缺口，在账本里记了编号问题（Q1…）：先改设计包，不在代码里自己定。
        ids = [_f(q, "id") for q in wf["questions"]]
        r = at("build", f"执行方提了 {len(ids)} 个问题，先改设计包再接着做", "dispatch",
               nullish(wf.get("questionAt"), newest, package_at),
               [done, passed, _cell("back", f"{len(ids)} 个问题待答"), review_cell(), _cell("todo", gates)], js_join(ids, "、"))
        r["workflowStep"] = "questions"
    elif gate_ok and wf_next != "accepted" and wf is not None and _has_items(wf.get("userReturns")):
        r = at("build", "并排对比已完成，退回执行方修复", "builder", wf_since(),
               [done, passed, _cell("now", "按验收意见修复"), review_cell("（上一轮）"), _cell("back", "用户已退回")],
               "代码较上一轮截图更新，修复收齐后重新截帧" if outdated else "依据用户提供的本轮并排结论")
        r["workflowStep"] = "userReturn"
    elif (gate_ok and returned and wf_next != "accepted"
          and (wf_next == "build" or (wf_next == "review" and waiting_for_new_build))):
        r = at("build", "重新截帧并登记实现证据", "builder", wf_since(),
               [done, passed, _cell("now", "待更新证据"), _cell("todo", "旧复核不适用"), _cell("todo", gates)])
        r["workflowStep"] = "rebuildEvidence"
    elif (gate_ok and wf_next == "review" and not waiting_for_new_build
          and target > 0 and matched == target and review is not None and _is_zero(rv_defects)
          and truthy(wf.get("buildAt"))
          and gt(rv_at, wf["buildAt"]) and ge(rv_at, nullish(newest, 0)) and ge(rv_at, nullish(ui_at, 0))):
        # 只有报告，尚未核对并登记：不自动过关，也不把同一次复核再派一遍。
        r = at("review", f"第 {js_str(rv_round)} 轮报告通过，待核对登记", "builder", rv_at,
               [done, passed, _cell("done", frames), _cell("now", "报告通过 · 待登记"), _cell("todo", gates)])
        r["workflowStep"] = "reviewRecord"
    elif (gate_ok and returned and not outdated and not waiting_for_new_build and wf_next == "review"
          and (review is None or _is_zero(rv_defects) or (truthy(wf.get("buildAt")) and le(rv_at, wf["buildAt"])))):
        rnd = js_str(num(nullish(rv_round, 0)) + 1)
        r = at("review", f"开第 {rnd} 轮独立复核", "dispatch", wf_since(),
               [done, passed, _cell("done", frames), _cell("now", f"待第 {rnd} 轮"), _cell("todo", gates)])
    elif not truthy(matched) and truthy(_f(e, "started")):
        r = at("build", "继续实现，还没有截帧", "builder", nullish(ui_at, package_at),
               [done, passed, _cell("now", "已开工"), _cell("todo"), _cell("todo", gates)])
    elif not truthy(matched) and truthy(_f(e, "archPending")) and gate_state != "ok":  # 走规范关的包，架构在那里一起审
        r = at("package", "让另一个模型交叉评审架构", "dispatch", package_at,
               [_cell("now", "待交叉评审"), passed, _cell("todo"), _cell("todo"), _cell("todo", gates)])
    elif not truthy(matched):
        approval = gate.get("approval") if isinstance(gate, dict) else None
        approval_at = approval.get("at", UNDEF) if isinstance(approval, dict) else UNDEF
        r = at("build", "交给执行方开工", "dispatch", nullish(approval_at, package_at),
               [done, passed, _cell("now", "未开工"), _cell("todo"), _cell("todo", gates)], f"{js_str(target)} 个目标帧")
    elif matched < target:
        r = at("build", "继续实现", "builder", newest, [done, passed, _cell("now", frames), _cell("todo"), _cell("todo", gates)])
    elif review is not None and truthy(rv_defects) and le(newest, rv_at):
        r = at("build", f"修复第 {js_str(rv_round)} 轮复核的 {js_str(rv_defects)} 个缺陷", "builder", rv_at,
               [done, passed, _cell("now", "修复中"), _cell("back", mark), _cell("todo", gates)])
    elif outdated:
        r = at("build", "截帧后又改过代码，要重新截帧", "builder", ui_at,
               [done, passed, _cell("now", "待重新截帧"), review_cell(), _cell("todo", gates)])
    elif review is not None and truthy(rv_defects):
        nxt_round = js_str(num(rv_round) + 1)
        r = at("review", f"开第 {nxt_round} 轮独立复核", "dispatch", newest,
               [done, passed, _cell("done", frames), _cell("now", f"待第 {nxt_round} 轮"), _cell("todo", gates)],
               f"上一轮退回 {js_str(rv_defects)} 个，已重新截帧")
    elif review is not None and rv_defects is None:
        r = at("review", f"第 {js_str(rv_round)} 轮复核还没写结论", "reviewer", rv_at,
               [done, passed, _cell("done", frames), _cell("now", "复核中"), _cell("todo", gates)])
    elif deferred and len(accepted) + len(deferred) == len(records):
        names = js_join([_f(x, "name") for x in deferred], "、")
        r = at("sign", names + " 已后移，待收尾阶段再验收", "blocked", latest([_f(x, "at") for x in deferred]),
               [done, passed, _cell("done", frames), reviewed, _cell("todo", gates or "已后移")])
    elif (review is not None and _is_zero(rv_defects)) or waiting is not None:
        many = len(records) > 1 and waiting is not None
        if many:
            detail = gates
        elif review is not None:
            again = "，之后又重新截过帧" if num(newest) > num(rv_at) + SLACK else ""
            detail = f"{frames}已截，第 {js_str(rv_round)} 轮复核{mark}{again}"
        else:
            detail = f"{frames}已截，没有独立复核记录"
        since = _f(waiting, "at") if many else latest([rv_at, _f(waiting, "at") if waiting is not None else UNDEF, newest])
        r = at("sign", f"给 {js_str(_f(waiting, 'name'))} 下结论" if many else "并排签字", "decide", since,
               [done, passed, _cell("done", frames), reviewed, _cell("now", gates or "等你签字")], detail)
    else:
        r = at("review", "开第 1 轮独立复核", "dispatch", newest,
               [done, passed, _cell("done", frames), _cell("now", "待第 1 轮"), _cell("todo", gates)], f"{frames}已截")

    if r["stage"] not in ("land", "signed"):
        r["cells"] = r["cells"] + [_cell("todo")]

    # README 里记着签字前还没解决的事：先派人解决，不叫你签字。
    open_items = _f(e, "openItems")
    if truthy(open_items) and r["stage"] == "sign" and r["who"] == "decide":
        n = js_str(_f(open_items, "count"))
        date = _f(open_items, "date")
        r = {**r, "who": "dispatch", "next": f"签字前还有 {n} 件事没解决",
             "detail": f"README 里{f' {js_str(date)} ' if truthy(date) else ''}记的", "workflowStep": "openItems",
             "cells": [_cell("back", f"先解决 {n} 件事") if i == 4 else c for i, c in enumerate(r["cells"])]}

    # 你暂停了，而且没有别的在进行：不轮到任何人，也不出提示词。
    paused = [x for x in records if _f(x, "state") == "paused"]
    if (paused and r["stage"] not in ("land", "signed")
            and all(_f(x, "state") in ("done", "ended", "paused") for x in records)):
        r = {**r, "who": "paused", "next": "已暂停：" + js_join([_f(x, "name") for x in paused], "、"), "detail": "",
             "since": nullish(latest([_f(x, "at") for x in paused]), r["since"])}

    # 只报「写旧了」：README 说的步骤落在证据后面。说得更靠前的可能指设计包本身签字，不算。
    readme = _f(e, "readme")
    claims = _f(readme, "claims") if isinstance(readme, dict) else UNDEF
    still_true = claims == "package" and r["stage"] == "build" and not early  # 写着还没实现，确实还没实现
    stale = (_f(readme, "said") if truthy(claims) and not still_true and num(RANK.get(claims, UNDEF)) < RANK[r["stage"]]
             else None)
    return {**r, "stale": stale}


def hold(p: Dict[str, Any], blockers: List[str]) -> Dict[str, Any]:
    """排在前面的包还没签字时，后面的包不能开工，也就不算等用户处理。"""
    if p["stage"] == "build" and p["who"] == "dispatch" and blockers:
        return {**p, "who": "blocked", "next": "等「" + js_join(blockers, "」「") + "」签字后开工", "detail": ""}
    return p


def nudge(p: Dict[str, Any]) -> Dict[str, Any]:
    """轮到设计方，但隔天还没动静：要你再派一次。"""
    if p["who"] == "designer" and num(p.get("activityDays")) >= 1:
        return {**p, "who": "dispatch"}
    return p


def prompt_role(p: Dict[str, Any], gate: Optional[Dict[str, Any]]) -> Optional[str]:
    """指定模型只约束对应角色。"""
    if truthy(p.get("stop")) or p.get("workflowStep") == "reviewRecord" or p["who"] == "paused" or p["stage"] == "land":
        return None
    if p.get("workflowStep") == "questions":
        return "design"
    if p.get("workflowStep") == "openItems":
        return "build"
    if p["stage"] == "gate":
        state = gate.get("state") if isinstance(gate, dict) else None
        if state in ("unchecked", "broken", "returned"):
            return "design"
        if state == "review":
            return "designReview"
    if p["stage"] == "build":
        return "build"
    if p["stage"] == "review":
        return "buildReview"
    return None


def require_model(prompt: Any, model: Any) -> Dict[str, Any]:
    if not truthy(prompt) or not isinstance(model, dict) or not truthy(model.get("name")) or not truthy(model.get("id")):
        return {"prompt": prompt, "model": None}
    name, ident = js_str(model["name"]), js_str(model["id"])
    return {"model": model["name"],
            "prompt": f"模型要求：本任务必须使用 {name}（{ident}）。请在开工前选择该模型，或显式调用该模型的子代理。"
                      f"如果当前工具无法选择或无法确认正在使用该模型，请暂停并说明，不要自动换用其他模型。\n\n{prompt}"}


class SkillPrompt:
    """A prompt that only the skill's prompts.mjs can write: resolved through the bridge (§5.35.8)."""

    __slots__ = ("name", "args")

    def __init__(self, name: str, args: Dict[str, Any]):
        self.name = name
        self.args = args

    def __repr__(self) -> str:
        return f"SkillPrompt({self.name!r})"


def prompt_for(p: Dict[str, Any], gate: Optional[Dict[str, Any]], prompts: bool) -> Any:
    """下一步该发的提示词：文字、技能提示词（SkillPrompt），或 None。"""
    if p["who"] == "paused" or p.get("workflowStep") == "reviewRecord":
        return None
    if p["stage"] == "land":
        return landing_prompt(p)
    if p.get("workflowStep") == "openItems":
        return _open_items_prompt(p)
    if p.get("workflowStep") == "questions":
        return _questions_prompt(p)
    if p.get("workflowStep") in ("userReturn", "rebuildEvidence"):
        start = ("请在现有实现工作树修复用户并排验收退回的问题。以用户提供的本轮并排对比结论为准；缺结论先索取，不要把旧独立复核缺陷当作本轮意见。"
                 if p["workflowStep"] == "userReturn" else "请在现有实现工作树重新采集并登记当前实现的证据；不要重新发起实现。")
        last_code = p["code"][-1] if p["code"] else None
        tree = f"现有实现工作树：{js_str(last_code['path'])}\n" if last_code is not None and truthy(last_code.get("path")) else ""
        return (f"{start}\n\n设计包：{js_str(p.get('dir', UNDEF))}\n{tree}"
                "先运行设计包的 tools/gate.mjs 与 tools/workflow.mjs resume，核对当前 generation 和未解除的 UA 项；规范关未放行则停止。"
                "不改已定稿设计。完成后重新截帧、导出清单并跑相关检查，按最新 generation 与修复证据逐项解除已解决的 UA，再登记新实现证据，"
                "交给独立会话复核（旧复核不沿用），再请用户并排验收。不要自行签字、提交、推送或合并。")
    if not prompts:
        return None
    # Keys JavaScript leaves undefined stay UNDEF: the bridge drops them, so the skill's defaults apply.
    facts = {"dir": p.get("dir", UNDEF), "title": p.get("title", UNDEF), "structural": p.get("tier") in ("M", "P")}
    code = p["code"][-1] if p["code"] else None
    place = {"tree": code.get("path", UNDEF), "branch": code.get("branch", UNDEF)} if code is not None else {}
    last = _top_review(p["reviews"])
    if truthy(p.get("stop")):
        return SkillPrompt("stop", facts)
    if p["stage"] == "gate":
        return gate["prompt"] if isinstance(gate, dict) and gate.get("prompt") is not None else None
    if p["stage"] == "build" and last is not None and truthy(last["defects"]) and le(p["frames"]["at"], last["at"]):
        return SkillPrompt("fixBuild", {**facts, **place, "round": last["round"], "defects": last["defects"],
                                        "report": last.get("path", UNDEF)})
    if p["stage"] == "build":
        if isinstance(gate, dict) and gate.get("state") == "ok":
            return gate.get("prompt")
        return SkillPrompt("build", facts)
    if p["stage"] == "review":
        rnd = last["round"] if p["who"] == "reviewer" else (last["round"] if last is not None else 0) + 1
        return SkillPrompt("reviewBuild", {**facts, **place, "round": rnd})
    return None


def landing_prompt(p: Dict[str, Any]) -> str:
    """收尾的提示词。不授权推送，也不删远端分支（统一开发流程 §7）。"""
    kinds = {i["kind"] for i in p["landing"]}
    main = js_str(nullish(p.get("main"), "main"))
    merge = any(k in kinds for k in ("uncommitted", "unmerged", "record"))
    steps: List[str] = []
    if "uncommitted" in kinds or "record" in kinds:
        steps.append("核对没提交的改动都属于这个任务，再提交；设计包和 docs/design/ 不进仓库。")
    if merge:
        steps.append(f"合入 {main}，合入后跑项目约定的检查。")
    if "ledger" in kinds:
        steps.append("在设计包里运行 node tools/workflow.mjs resume，按它的提示补登记 accept，证据用验收记录里用户的原话。")
    if "baseline" in kinds:
        steps.append("按设计技能第 11 步冻结回归基线（node tools/baseline.mjs freeze），把基线编号写进验收记录。")
    steps.append(("合入并验证后" if merge else f"已经合入 {main}，")
                 + "按统一开发流程 §7 清理这个任务的工作树和本地分支：先确认没有独有改动、没有在跑的进程，远端分支先留着。")
    parts: List[Any] = [f"请给「{js_str(p.get('title', UNDEF))}」收尾：用户已经验收。",
                        truthy(p.get("dir")) and f"设计包：{js_str(p['dir'])}"]
    parts += [f"验收记录（{js_str(r.get('name', UNDEF))}）：{js_str(r.get('path', UNDEF))}" for r in p["records"]]
    parts += ["还差："] + [f"- {js_str(i['text'])}" for i in p["landing"]]
    parts += ["要做："] + [f"{n + 1}. {s}" for n, s in enumerate(steps)]
    parts.append(f"不要推送，推送等我另说。做完告诉我{'合入的提交号和' if merge else ''}清理结果。")
    return "\n".join(x for x in parts if truthy(x))


def _open_items_prompt(p: Dict[str, Any]) -> str:
    code = p["code"][-1] if p["code"] else None
    items = p["openItems"]
    parts = [f"请先解决「{js_str(p.get('title', UNDEF))}」签字前还没解决的事，再交独立复核。",
             f"设计包：{js_str(p.get('dir', UNDEF))}",
             code is not None and truthy(code.get("path"))
             and f"现有实现工作树：{js_str(code['path'])}（分支 {js_str(code.get('branch', UNDEF))}）",
             f"README 里记着（{js_str(nullish(items.get('date'), '没写日期'))}）：{js_str(items.get('text', UNDEF))}",
             "逐条处理：重截受影响的帧，如实更新 impl/verdicts.md，处理完删掉 README 里这一行。然后交给没参与过的会话做独立复核。不要自行签字、提交、推送或合并。"]
    return "\n".join(x for x in parts if truthy(x))


def _has_items(value: Any) -> bool:
    """``value?.length`` is truthy."""
    return isinstance(value, (list, str)) and len(value) > 0


def _questions_prompt(p: Dict[str, Any]) -> str:
    return "\n".join([f"「{js_str(p.get('title', UNDEF))}」的执行方提了编号问题，先处理再接着实现：",
                      *[f"- {js_str(q.get('id', UNDEF))}：{js_str(q.get('evidence', UNDEF))}" for q in p["questions"]],
                      f"设计包：{js_str(p.get('dir', UNDEF))}",
                      "请用 ui-design-handoff 按「冲突或缺口 → 改设计包」处理：先给我看打算怎么改，我同意后再改包（帧和规则一起改），"
                      "在 SPEC §9 加一行带日期的记录，重跑规范关，等我在定稿单上看过。不改应用代码。"])
