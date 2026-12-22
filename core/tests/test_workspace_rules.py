"""Manual-track rules (protocol §5.35.1): the reference board's rule cases, ported with neutral names.

The rules are a line-by-line port of a JavaScript original, so these cases also pin the
JavaScript semantics the port relies on (undefined vs null, NaN, string coercion).
"""

from __future__ import annotations

import math
import unittest
from datetime import datetime, timezone

from kanpilot.workspace import jscompat as js
from kanpilot.workspace import jsre
from kanpilot.workspace.rules import (SkillPrompt, derive, hold, landing_items, landing_prompt, nudge, parse_acceptance,
                                      parse_open_items, parse_readme_status, parse_record, parse_review, prompt_for,
                                      prompt_role, require_model)


def T(d: int, h: int = 9) -> int:
    """Local time on 2026-12-<d> at <h>:00, in epoch milliseconds (``new Date(2026, 11, d, h)``)."""
    return int(datetime(2026, 12, d, h).timestamp() * 1000)


def state(text: str) -> str:
    return parse_record(text)["state"]


BASE = {"target": 10, "impl": {"matched": 10, "newest": T(4)}, "reviews": [], "records": [], "archPending": False,
        "started": False, "uiAt": None, "packageAt": T(1), "readme": None}
NONE = {"matched": 0, "newest": None}


def at(**over):
    d = derive({**BASE, **over})
    return [d["stage"], d["who"]]


class RecordParsingTest(unittest.TestCase):
    def test_every_status_spelling_is_read(self):
        self.assertEqual(state("# A\n\n状态：实现中"), "doing")
        self.assertEqual(state("# A\n\n- **状态**：待体验（等用户）"), "accept")
        self.assertEqual(state("# A\n\n> id: X; tier: T1; status: 已验收"), "done")
        self.assertEqual(state("# A\n\nStatus: DONE"), "done")
        self.assertEqual(state("# A\n\n## 状态\n\n未开始"), "todo")
        self.assertEqual(state("# A\n\n当前状态仍为待体验"), "accept")
        self.assertEqual(state("# A\n\n- 状态：已发布"), "done")
        # 停掉不做的计划：收尾了，但不算你验收过
        self.assertEqual(state("# A\n\n- 状态：已结束（2026-12-18），不做：用户决定停掉"), "ended")
        # 你决定先放下的；受阻（还在做）仍是实现中
        self.assertEqual(state("# A\n\n- 状态：已暂停（2026-12-18 起，等真实派活试过再定）"), "paused")
        self.assertEqual(state("# A\n\n- 状态：实现中，等接口文档（受阻）"), "doing")
        self.assertEqual(state("# A\n\n- 状态：暂停该部分的讨论"), "unknown")

    def test_first_status_wins_and_tables_do_not_count(self):
        self.assertEqual(state("状态：待体验\n\n状态：已验收"), "accept")
        self.assertEqual(state("| 状态：已验收 |\n正文"), "unknown")
        self.assertEqual(state("状态：规格已冻结"), "unknown")
        self.assertEqual(state("当前状态以 B 记录为准\n\n状态：实现中"), "moved")

    def test_acceptance_top_status_first_else_last_conclusion(self):
        self.assertEqual(parse_acceptance("当前状态：**实现中**（待修复）\n状态：等待用户验收"), {"state": "doing", "date": None})
        self.assertEqual(parse_acceptance("# P1\n\n当前状态：**已验收**（2026-12-08）\n\n状态：等待用户验收"),
                         {"state": "done", "date": "2026-12-08"})
        self.assertEqual(parse_acceptance("# G1\n\n**已验收**（2026-12-03）\n\n状态：等待用户结论（2026-12-05）")["state"], "accept")
        self.assertEqual(parse_acceptance("# G1\n\n状态：等待用户结论（2026-12-05）\n\n- 结论：通过")["state"], "done")
        # 结论单独成标题的真实写法
        self.assertEqual(parse_acceptance("# P1-03\n\n### 结论\n\n通过。用户 2026-12-14 确认「P1-03 通过」"),
                         {"state": "done", "date": "2026-12-14"})
        self.assertEqual(parse_acceptance("# G2\n\n### 结论\n\n不通过，退回")["state"], "unknown")
        self.assertEqual(parse_acceptance("# P2\n\n当前状态：已暂停（用户 2026-12-18 决定）")["state"], "paused")
        self.assertEqual(parse_acceptance("# P2\n\n当前状态：已结束，不做了")["state"], "ended")
        self.assertEqual(parse_acceptance("# G6\n\n当前状态：G6 暂缓到收尾")["state"], "deferred")

    def test_open_items_before_sign_off_in_english_and_chinese(self):
        real = ("# 设置页\n\n- **Open before sign-off (found 2026-12-14):** three frames show the default state (`a`, `b`); "
                "the sidebar sits 6px lower; no independent review has been done.\n")
        got = parse_open_items(real)
        self.assertEqual(set(got), {"text", "date", "count"})
        self.assertEqual((got["date"], got["count"]), ("2026-12-14", 3))
        self.assertEqual(parse_open_items("# X\n\n- **签字前还没解决：** 补截 2 张；侧栏低 6px")["count"], 2)
        self.assertIsNone(parse_open_items("# X\n\n签字前要处理：无"))
        # 讲流程的句子不算：「签字前」后面没跟「没解决、要处理」这类词
        self.assertIsNone(parse_open_items("# X\n\n- 签字前：先跑规范关，再并排看"))
        self.assertIsNone(parse_open_items(None))

    def test_review_report_fixed_sentence_and_seen_variants(self):
        self.assertEqual(parse_review("复核完成：5 个缺陷，退回实现方", "round-1-report.md"), {"round": 1, "defects": 5})
        self.assertEqual(parse_review("复核完成：等待用户并排签字", "round-2-report.md"), {"round": 2, "defects": 0})
        self.assertEqual(parse_review("# 报告\n\n**复核完成：上一轮的问题全部修好；结论：通过（可进入验收）。无新缺陷。**",
                                      "round-2-report.md")["defects"], 0)
        self.assertEqual(parse_review("还在看，目前 3 个缺陷", "round-3-report.md"), {"round": 3, "defects": None})


class DeriveTest(unittest.TestCase):
    def test_from_package_to_signature(self):
        self.assertEqual(at(impl=NONE, archPending=True), ["package", "dispatch"])
        self.assertEqual(at(impl=NONE), ["build", "dispatch"])
        self.assertEqual(at(impl=NONE, started=True), ["build", "builder"])
        self.assertEqual(at(impl={"matched": 4, "newest": T(4)}), ["build", "builder"])
        self.assertEqual(at(), ["review", "dispatch"])
        self.assertEqual(at(reviews=[{"round": 1, "defects": None, "at": T(5)}]), ["review", "reviewer"])
        self.assertEqual(at(reviews=[{"round": 1, "defects": 8, "at": T(5)}]), ["build", "builder"])
        self.assertEqual(at(reviews=[{"round": 1, "defects": 8, "at": T(3)}]), ["review", "dispatch"])
        self.assertEqual(at(reviews=[{"round": 1, "defects": 8, "at": T(3)}, {"round": 2, "defects": 0, "at": T(5)}]),
                         ["sign", "decide"])
        self.assertEqual(at(records=[{"name": "A", "state": "done", "at": T(6)}]), ["signed", None])
        # 停掉不做的那份不挡签字
        self.assertEqual(at(records=[{"name": "A", "state": "done", "at": T(6)}, {"name": "B", "state": "ended", "at": T(5)}]),
                         ["signed", None])

    def test_ui_code_changed_after_frames_means_not_ready(self):
        self.assertEqual(at(uiAt=T(6)), ["build", "builder"])
        self.assertEqual(at(uiAt=T(6), records=[{"name": "A", "state": "accept", "at": T(5)}]), ["build", "builder"])
        self.assertEqual(at(uiAt=T(4) + 60000), ["review", "dispatch"])

        def passed(day):
            return [{"round": 2, "defects": 0, "at": T(day)}]

        self.assertEqual(at(uiAt=T(6), reviews=passed(5)), ["build", "builder"])
        self.assertEqual(at(uiAt=T(6), reviews=passed(7)), ["sign", "decide"])  # 复核看的就是改后的代码

    def test_waiting_since_last_frame_or_that_gate(self):
        self.assertEqual(derive({**BASE, "records": [{"name": "A", "state": "accept", "at": T(3)}]})["since"], T(4))
        gate = derive({**BASE, "records": [{"name": "G1", "state": "done", "at": T(2)}, {"name": "G2", "state": "accept", "at": T(3)}]})
        self.assertEqual(gate["since"], T(3))
        self.assertEqual(gate["next"], "给 G2 下结论")

    def test_readme_is_stale_only_behind_the_evidence(self):
        def readme(text):
            return parse_readme_status(f"# X\n\n**Status:** {text}")

        self.assertRegex(derive({**BASE, "readme": readme("implementation not started")})["stale"], "not started")
        self.assertIsNone(derive({**BASE, "readme": readme("signed off by the user")})["stale"])
        self.assertIsNone(derive({**BASE, "readme": readme("等待独立复核")})["stale"])

    def test_unsigned_package_before_blocks_start_not_review(self):
        ready = derive({**BASE, "impl": NONE})
        self.assertEqual(hold(ready, ["A"])["who"], "blocked")
        self.assertEqual(hold(ready, ["A"])["next"], "等「A」签字后开工")
        self.assertEqual(hold(ready, [])["who"], "dispatch")
        self.assertEqual(hold(derive({**BASE, "impl": NONE, "archPending": True}), ["A"])["who"], "dispatch")

    def test_landing_after_signature(self):
        def code(**over):
            return {"branch": "wp/p1-05-beta", "path": "/wt/p1-05", "dirty": 0, "unique": 0, "withRecord": False, **over}

        def items(over, extra=None):
            return [i["kind"] for i in landing_items({"main": "main", "code": [code(**over)],
                                                      "records": [{"name": "P1-05", "uncommitted": False}], **(extra or {})})]

        # 分支一个提交都没有，改动连同验收记录全没提交；账本也没登记验收
        self.assertEqual(items({"dirty": 55, "withRecord": True}, {"ledger": "accept"}), ["uncommitted", "ledger"])
        self.assertRegex(landing_items({"main": "main", "code": [code(dirty=55, withRecord=True)], "records": []})[0]["text"],
                         "55 个文件没提交（含验收记录）")
        self.assertEqual(items({"unique": 3}), ["unmerged"])
        self.assertEqual(items({}), ["cleanup"])  # 合入了，工作树还在
        self.assertEqual(items({}, {"ledger": "accepted", "tier": "P", "baselines": []}), ["baseline", "cleanup"])
        self.assertEqual([i["kind"] for i in landing_items({"main": "main", "code": [],
                                                            "records": [{"name": "G1", "uncommitted": True}]})], ["record"])
        self.assertEqual(landing_items({"main": "main", "code": [], "records": [{"name": "G1", "uncommitted": False}], "tier": "M"}), [])

        signed = {**BASE, "records": [{"name": "P1-05", "state": "done", "at": T(6)}]}
        left = landing_items({"main": "main", "code": [code(dirty=55, withRecord=True)], "records": [], "ledger": "accept"})
        d = derive({**signed, "landing": {"items": left, "known": True}})
        self.assertEqual([d["stage"], d["who"]], ["land", "dispatch"])
        self.assertEqual(d["next"], "签字了，代码还没提交（55 个文件）；还有账本没登记")
        self.assertEqual(len(d["cells"]), 6)
        self.assertEqual(d["cells"][-1], {"state": "now", "text": "55 个没提交"})
        self.assertEqual(derive({**signed, "landing": {"items": [], "known": True}})["cells"][-1], {"state": "done", "text": "已合入"})
        # 没链接分支，看不出合没合入
        self.assertEqual(derive({**signed, "landing": {"items": [], "known": False}})["cells"][-1]["text"], "")
        self.assertEqual(derive({**BASE})["cells"][-1], {"state": "todo", "text": ""})

        p = {**d, "title": "Demo P1-05 搜索", "dir": "/design/p1-05", "main": "main",
             "records": [{"name": "P1-05", "path": "/wt/p1-05/docs/acceptance/records/P1-05.md"}], "landing": left, "code": []}
        prompt = prompt_for(p, {"state": "ok"}, False)
        self.assertRegex(prompt, "合入 main")
        self.assertRegex(prompt, "补登记 accept")
        self.assertRegex(prompt, "设计包和 docs/design/ 不进仓库")
        self.assertRegex(prompt, "不要推送")
        self.assertIsNone(prompt_role(p, {"state": "ok"}))
        # 只差清理：不再叫人合入
        tidy = landing_prompt({**p, "landing": landing_items({"main": "main", "code": [code()], "records": []})})
        self.assertRegex(tidy, "已经合入 main，按统一开发流程 §7 清理")
        self.assertNotRegex(tidy, "合入 main，合入后|提交号")

    def test_open_items_stop_the_signature_and_go_to_dispatch(self):
        open_items = {"text": "三帧截成默认状态；侧栏低 6px；没做独立复核", "date": "2026-12-14", "count": 3}
        waiting = {**BASE, "records": [{"name": "ui-1203", "state": "accept", "at": T(4)}]}
        self.assertEqual(at(**waiting), ["sign", "decide"])
        d = derive({**waiting, "openItems": open_items})
        self.assertEqual([d["stage"], d["who"], d["next"]], ["sign", "dispatch", "签字前还有 3 件事没解决"])
        self.assertEqual(d["cells"][4]["state"], "back")
        p = {**d, "title": "App 设置页", "dir": "/design/settings", "openItems": open_items,
             "code": [{"path": "/wt/settings", "branch": "feat/x"}]}
        self.assertRegex(prompt_for(p, None, False), r"侧栏低 6px[\s\S]*独立复核[\s\S]*不要自行签字")
        self.assertEqual(prompt_role(p, None), "build")
        # 还在实现的不改：README 那行只在要你签字时拦一下
        self.assertEqual(at(impl=NONE, openItems=open_items), ["build", "dispatch"])

    def test_paused_is_nobodys_turn_unless_something_else_is_open(self):
        paused = derive({**BASE, "impl": {"matched": 51, "newest": T(4)}, "target": 144,
                         "records": [{"name": "ab-p0-3", "state": "done", "at": T(3)},
                                     {"name": "ab-p0-4", "state": "paused", "at": T(5)},
                                     {"name": "ab-p0-5", "state": "paused", "at": T(5)}]})
        self.assertEqual(paused["who"], "paused")
        self.assertEqual(paused["next"], "已暂停：ab-p0-4、ab-p0-5")
        self.assertIsNone(prompt_for({**paused, "code": [], "reviews": [], "frames": {"at": T(4)}}, None, True))
        self.assertEqual(derive({**BASE, "records": [{"name": "A", "state": "accept", "at": T(3)},
                                                     {"name": "B", "state": "paused", "at": T(5)}]})["who"], "decide")
        self.assertNotEqual(derive({**BASE, "records": [{"name": "A", "state": "done", "at": T(3)},
                                                        {"name": "B", "state": "paused", "at": T(5)}]})["stage"], "signed")

    def test_builder_questions_go_back_to_the_design_package(self):
        e = {**BASE, "impl": {"matched": 4, "newest": T(4)}, "gate": {"state": "ok"},
             "workflow": {"next": "resolve", "built": False, "userReturns": [],
                          "questions": [{"id": "Q1", "evidence": "HANDOFF 报告第 1 条：SPEC §4 与帧不一致"}], "questionAt": T(5)}}
        d = derive(e)
        self.assertEqual([d["stage"], d["who"], d["workflowStep"], d["since"]], ["build", "dispatch", "questions", T(5)])
        self.assertEqual(d["next"], "执行方提了 1 个问题，先改设计包再接着做")
        p = {**d, "title": "Demo P1-09", "dir": "/design/p1-09", "questions": e["workflow"]["questions"], "code": [], "reviews": []}
        self.assertRegex(prompt_for(p, e["gate"], False), r"Q1：HANDOFF 报告第 1 条[\s\S]*SPEC §9[\s\S]*不改应用代码")
        self.assertEqual(prompt_role(p, e["gate"]), "design")
        # 没定稿时还是规范关优先
        self.assertEqual(derive({**e, "gate": {"state": "broken", "next": "先改"}})["stage"], "gate")

    def test_days_count_calendar_days(self):
        self.assertEqual(js.days_between(T(13, 23), T(14, 1)), 1)
        self.assertIsNone(js.days_between(None, T(14)))

    def test_deferred_acceptance_is_neither_waiting_nor_passed(self):
        parsed = parse_acceptance("# G6\n\n**当前状态：G6 正式验收后移到最后一轮，尚未通过；不影响后面的步骤。**\n\n- 结论：通过")
        self.assertEqual(parsed["state"], "deferred")
        records = [{"name": "G5", "state": "done", "at": T(3)}, {"name": "G6", **parsed, "at": T(5)}]
        paused = derive({**BASE, "records": records, "reviews": [{"round": 1, "defects": 0, "at": T(4)}]})
        self.assertEqual(paused["who"], "blocked")
        self.assertEqual(paused["next"], "G6 已后移，待收尾阶段再验收")
        self.assertEqual(paused["cells"][4], {"state": "todo", "text": "1/2 已验收"})  # 第 5 格是签字，第 6 格是收尾
        self.assertEqual(derive({**BASE, "records": [*records, {"name": "G4", "state": "accept", "at": T(3)}]})["who"], "decide")
        self.assertEqual(derive({**BASE, "records": [{**r, "state": "done"} for r in records]})["stage"], "signed")

    def test_user_side_by_side_return_beats_an_old_review(self):
        e = {**BASE, "gate": {"state": "ok"}, "reviews": [{"round": 1, "defects": 1, "at": T(5)}],
             "records": [{"state": "accept"}], "workflow": {"next": "resolve", "built": True, "userReturns": ["UA1"], "at": T(6)}}
        d = derive(e)
        self.assertEqual(d["stage"], "build")
        self.assertEqual(d["who"], "builder")
        self.assertEqual(d["next"], "并排对比已完成，退回执行方修复")
        p = prompt_for({**d, "dir": "/design/p", "code": [{"path": "/work"}]}, e["gate"], False)
        self.assertRegex(p, "用户提供的本轮并排对比结论")
        self.assertRegex(p, "独立会话复核")
        self.assertNotRegex(p, "第 1 轮|R1")
        self.assertEqual(derive({**e, "gate": {"state": "broken", "next": "先定稿"}})["stage"], "gate")
        self.assertEqual(derive({**e, "records": [{"state": "done"}]})["stage"], "signed")

    def test_after_a_return_the_ledger_decides_rebuild_then_review(self):
        e = {**BASE, "gate": {"state": "ok"}, "reviews": [{"round": 2, "defects": 0, "at": T(5)}],
             "records": [{"state": "accept"}], "workflow": {"next": "build", "built": True, "hadUserReturn": True, "userReturns": []}}
        wf = e["workflow"]
        self.assertRegex(derive(e)["next"], "重新截帧")
        self.assertEqual(derive({**e, "workflow": {**wf, "next": "review"}})["stage"], "review")
        self.assertEqual(derive({**e, "reviews": [{"round": 1, "defects": 1, "at": T(5)}],
                                 "workflow": {**wf, "next": "review", "buildAt": T(6)}})["stage"], "review")
        self.assertEqual(derive({**e, "workflow": None})["stage"], "sign")
        self.assertEqual(derive({**e, "workflow": {**wf, "hadUserReturn": False, "next": "review"}})["stage"], "sign")
        self.assertEqual(derive({**e, "uiAt": T(6), "workflow": {**wf, "next": "review"}})["stage"], "build")
        self.assertRegex(derive({**e, "workflow": {**wf, "next": "review", "buildAt": T(5), "userResolveAt": T(6)}})["next"], "重新截帧")
        self.assertEqual(derive({**e, "workflow": {**wf, "next": "review", "buildAt": T(7), "userResolveAt": T(6)}})["stage"], "review")

    def test_zero_defect_report_on_current_build_only_needs_recording(self):
        e = {**BASE, "gate": {"state": "ok"}, "reviews": [{"round": 3, "defects": 0, "at": T(7)}],
             "workflow": {"next": "review", "built": True, "hadUserReturn": True, "buildAt": T(6), "userResolveAt": T(5)}}
        wf = e["workflow"]
        d = derive(e)
        self.assertEqual(d["workflowStep"], "reviewRecord")
        self.assertEqual(d["next"], "第 3 轮报告通过，待核对登记")
        self.assertIsNone(prompt_for(d, e["gate"], True))
        self.assertEqual(d["cells"][-1]["state"], "todo")
        self.assertEqual(derive({**e, "workflow": {**wf, "hadUserReturn": False}})["workflowStep"], "reviewRecord")
        self.assertEqual(derive({**e, "workflow": {**wf, "buildAt": T(8)}})["next"], "开第 4 轮独立复核")
        self.assertEqual(derive({**e, "workflow": {**wf, "next": "accept"}})["stage"], "sign")
        self.assertNotEqual(derive({**e, "uiAt": T(8)}).get("workflowStep"), "reviewRecord")
        self.assertNotEqual(derive({**e, "impl": {**e["impl"], "matched": 9}}).get("workflowStep"), "reviewRecord")


class PilotAdditionsTest(unittest.TestCase):
    """What the port adds on top of the reference cases: deferred skill prompts and missing-key semantics."""

    def test_skill_prompts_are_deferred_to_the_bridge(self):
        build = prompt_for({**derive({**BASE, "impl": NONE}), "code": [], "reviews": [], "dir": "/d", "title": "T"}, None, True)
        self.assertIsInstance(build, SkillPrompt)
        self.assertEqual(build.name, "build")
        self.assertIs(build.args["structural"], False)
        # Without prompts.mjs there is nothing to send.
        self.assertIsNone(prompt_for({**derive({**BASE, "impl": NONE}), "code": [], "reviews": []}, None, False))
        # A key JavaScript leaves undefined stays undefined, so the bridge drops it and the skill default applies.
        review = prompt_for({**derive(BASE), "code": [{"path": "/wt"}], "reviews": []}, None, True)
        self.assertEqual(review.name, "reviewBuild")
        self.assertEqual(review.args["round"], 1)
        self.assertIs(review.args["branch"], js.UNDEF)

    def test_gate_without_a_skill_prompt_sends_nothing(self):
        d = derive({**BASE, "impl": NONE, "gate": {"state": "unchecked", "who": "designer", "next": "先跑规范关"}})
        self.assertEqual([d["stage"], d["who"], d["stop"]], ["gate", "designer", False])
        self.assertIsNone(prompt_for({**d, "code": [], "reviews": []}, {"state": "unchecked"}, True))
        self.assertEqual(prompt_role(d, {"state": "unchecked"}), "design")

    def test_started_without_approval_is_stopped_first(self):
        d = derive({**BASE, "gate": {"state": "unchecked", "who": "designer", "next": "先跑规范关", "approval": None}})
        self.assertTrue(d["stop"])
        self.assertEqual(d["who"], "dispatch")
        self.assertEqual(d["next"], "没过规范关就开工了，先让执行方停下；设计这边先跑规范关")
        stop = prompt_for({**d, "code": [], "reviews": []}, None, True)
        self.assertEqual(stop.name, "stop")
        self.assertIsNone(prompt_role(d, None))

    def test_gate_since_may_be_nan_and_still_wins_over_package_time(self):
        d = derive({**BASE, "impl": NONE, "gate": {"state": "review", "who": "reviewer", "next": "复核", "round": 2, "since": math.nan}})
        self.assertEqual(d["who"], "reviewer")
        self.assertTrue(math.isnan(d["since"]))  # `NaN ?? packageAt` is NaN; JSON prints it as null
        self.assertIsNone(js.json_safe(d)["since"])
        self.assertEqual(d["cells"][1], {"state": "now", "text": "第 2 轮复核"})

    def test_missing_gate_detail_falls_back_to_the_default(self):
        d = derive({**BASE, "impl": NONE, "gate": {"state": "broken", "who": "designer", "next": "改", "count": 2}})
        self.assertEqual(d["detail"], "")  # `detail = ""` default applies to undefined
        self.assertEqual(d["cells"][1]["text"], "2 处没过")

    def test_require_model_and_nudge(self):
        self.assertEqual(require_model("做", None), {"prompt": "做", "model": None})
        self.assertEqual(require_model(None, {"name": "M", "id": "m"}), {"prompt": None, "model": None})
        wrapped = require_model("做", {"name": "M", "id": "m-1"})
        self.assertEqual(wrapped["model"], "M")
        self.assertTrue(wrapped["prompt"].startswith("模型要求：本任务必须使用 M（m-1）。"))
        self.assertTrue(wrapped["prompt"].endswith("\n\n做"))
        self.assertEqual(nudge({"who": "designer", "activityDays": 1})["who"], "dispatch")
        self.assertEqual(nudge({"who": "designer", "activityDays": None})["who"], "designer")


class JsCompatTest(unittest.TestCase):
    def test_truthiness(self):
        for value in (math.nan, 0, 0.0, "", None, js.UNDEF, False):
            self.assertFalse(js.truthy(value), repr(value))
        for value in ({}, [], "0", -1, math.inf, True):
            self.assertTrue(js.truthy(value), repr(value))

    def test_nullish_and_ordering(self):
        self.assertEqual(js.nullish(None, js.UNDEF, 0, 5), 0)
        self.assertTrue(math.isnan(js.nullish(math.nan, 1)))
        self.assertEqual(js.num(None), 0)
        self.assertTrue(math.isnan(js.num(js.UNDEF)))
        self.assertTrue(js.ge(None, 0))  # null >= 0
        self.assertFalse(js.gt(js.UNDEF, -1))  # undefined > -1 is false
        self.assertFalse(js.le(js.UNDEF, 1))
        self.assertTrue(math.isnan(js.sub(js.UNDEF, 1)))

    def test_string_coercion(self):
        self.assertEqual(js.js_str(None), "null")
        self.assertEqual(js.js_str(js.UNDEF), "undefined")
        self.assertEqual(js.js_str(True), "true")
        self.assertEqual(js.js_str(3.0), "3")
        self.assertEqual(js.js_str(1.5), "1.5")
        self.assertEqual(js.js_str(math.nan), "NaN")
        self.assertEqual(js.js_str([1, None, js.UNDEF, "a"]), "1,,,a")
        self.assertEqual(js.js_str({}), "[object Object]")
        self.assertEqual(js.js_join([None, "a", js.UNDEF], "、"), "、a、")

    def test_latest_follows_math_max(self):
        self.assertEqual(js.latest([None, 0, 3, js.UNDEF, 2]), 3)
        self.assertIsNone(js.latest([]))
        self.assertIsNone(js.latest([0, None]))
        self.assertIsNone(js.latest(["x", 2]))  # Math.max over a non-number is NaN, and NaN || null is null
        self.assertEqual(js.latest(["7", 2]), 7)

    def test_utf16_lengths_and_default_sort(self):
        self.assertEqual(js.js_len("\U0001F600a"), 3)
        self.assertEqual(js.js_slice("ab\U0001F600", 1, 4), "b\U0001F600")
        # Array.prototype.sort compares UTF-16 code units: an astral character sorts before U+FF21.
        self.assertEqual(js.js_default_sort(["\uff21", "\U0001F600", "b", "B"]), ["B", "b", "\U0001F600", "\uff21"])

    def test_date_parse(self):
        # A date alone is UTC midnight; a date and time without a zone is local time.
        self.assertEqual(js.date_parse("2026-12-14"), int(datetime(2026, 12, 14, tzinfo=timezone.utc).timestamp() * 1000))
        self.assertEqual(js.date_parse("2026-12-14T09:00:00"), T(14))  # no zone: local time
        self.assertEqual(js.date_parse("2026-12-16T09:22:48+08:00"), js.date_parse("2026-12-16T01:22:48Z"))
        self.assertTrue(math.isnan(js.date_parse("yesterday")))
        self.assertTrue(math.isnan(js.date_parse(None)))

    def test_json_safe(self):
        self.assertEqual(js.json_safe({"a": js.UNDEF, "b": [js.UNDEF, math.inf, 1], "c": None}), {"b": [None, None, 1], "c": None})


class JsRegexTest(unittest.TestCase):
    def test_classes_are_javascript_classes(self):
        self.assertFalse(jsre.test(r"^\d+$", "\u0661\u0662"))  # Arabic-Indic digits are not \d
        self.assertFalse(jsre.test(r"^\w+$", "é"))
        self.assertTrue(jsre.test(r"^\s$", "\u3000"))
        self.assertTrue(jsre.test(r"^\s$", "\ufeff"))
        self.assertFalse(jsre.test(r"^\s$", "\x85"))  # NEL is not JavaScript white space
        self.assertFalse(jsre.test(r"^.$", "\u2028"))  # `.` stops at every line terminator

    def test_anchors(self):
        self.assertFalse(jsre.test(r"a$", "a\n"))  # `$` without m is the end of input only
        self.assertTrue(jsre.test(r"^b$", "a\nb\nc", "m"))
        self.assertTrue(jsre.test(r"^b$", "a\u2028b", "m"))
        self.assertTrue(jsre.test(r"\bstatus", "Status: x", "i"))

    def test_replace_split_and_escape(self):
        self.assertEqual(jsre.replace(r"a", "aaa", "b"), "baa")
        self.assertEqual(jsre.replace(r"a", "aaa", "b", "g"), "bbb")
        self.assertEqual(jsre.split(r"\r?\n", "x\r\ny\nz"), ["x", "y", "z"])
        self.assertEqual(jsre.escape_js("a.b*c[d]"), r"a\.b\*c\[d\]")

    def test_unsupported_flags_fail_loudly(self):
        with self.assertRaises(ValueError):
            jsre.rx("a", "u")


if __name__ == "__main__":
    unittest.main()
