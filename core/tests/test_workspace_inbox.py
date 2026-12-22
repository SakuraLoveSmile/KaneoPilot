"""``attention-list.manual`` (protocol §5.35.5): rows, wording, order, ids and counts."""

from __future__ import annotations

import json
import os
import subprocess
import unittest
from pathlib import Path
from unittest import mock

from helpers import KanpilotTestCase  # noqa: E402
from kanpilot import db, mobile_access
from kanpilot.workspace import inbox, state

GIT_ID = ["-c", "user.name=Fixture", "-c", "user.email=fixture@example.test"]
EMPTY_COUNTS = {"todo": 0, "waiting": 0, "planned": 0, "plan_done": 0, "trials": 0, "trials_recent": 0, "leftovers": 0,
                "leftovers_dirty": 0, "total": 0}
NOT_CONFIGURED = {"configured": False, "scanned_at": None, "stale": False, "error": None, "items": [], "counts": EMPTY_COUNTS}


def pkg(ident, who="dispatch", stage="build", **over):
    return {"id": ident, "who": who, "stage": stage, "next": f"{ident} 的下一步", "detail": "", "blocked_by": [], "records": [],
            "landing": [], "title": f"{ident} 标题", "since": 1700000000123.75, "days": 2, "prompt": f"{ident} 提示词", "model": None,
            "dir": f"/design/{ident}", "repo": "/repos/Alpha", "project_id": "alpha", **over}


def snapshot(**over):
    base = {"open": [], "signed": [], "waiting": [], "planned": [], "roadmaps": [], "trials": [], "leftovers": [],
            "visibility": {"alpha": {"name": "Alpha"}, "beta": {"name": "Beta"}}}
    base.update(over)
    return base


class RowsTest(unittest.TestCase):
    def test_labels_follow_the_board(self):
        record = {"name": "G1", "state": "accept"}
        cases = [
            (pkg("a", "decide", "sign", records=[record]), "签字"),
            (pkg("b", "decide", "sign", records=[record, record]), "结论"),
            (pkg("c", "decide", "gate"), "定稿"),
            (pkg("d", "dispatch", "gate"), "派活"),
            (pkg("e", "dispatch", "land", landing=[{"kind": "cleanup"}]), "收尾"),
        ]
        out = inbox.rows(snapshot(open=[p for p, _ in cases], waiting=[p["id"] for p, _ in cases]))
        self.assertEqual([r["label"] for r in out], [label for _, label in cases])
        # A prompt is something to dispatch; what waits for the user's own judgement carries none.
        self.assertEqual([r["prompt"] is not None for r in out], [False, False, False, True, True])
        self.assertTrue(all(tuple(r) == inbox.FIELDS for r in out))
        self.assertEqual((out[0]["project_name"], out[0]["since"], out[0]["days"], out[0]["path"]),
                         ("Alpha", 1700000000123, 2, "/design/a"))

    def test_next_line_joins_detail_and_blockers(self):
        p = pkg("a", detail="第 2 轮打回", blocked_by=["甲", "乙"])
        row, = inbox.rows(snapshot(open=[p], waiting=["a"]))
        self.assertEqual(row["next"], "a 的下一步：第 2 轮打回；开工要等「甲」「乙」签字")

    def test_order_plan_first_cleanup_last(self):
        cards = [{"id": "P1-02", "roadmap_id": "plan", "project_id": "beta", "title": "计划 · P1-02", "next": "待开始设计", "prompt": "做 P1-02",
                  "model": "Model A", "path": "/design/plan/p1.md"},
                 {"id": "P1-01", "roadmap_id": "plan", "project_id": "beta", "title": "计划 · P1-01", "next": "代码还没提交",
                  "execution": {"state": "land"}, "prompt": "收尾 P1-01", "path": "/repos/Beta/P1-01.md"}]
        parent = pkg("plan", "builder", "build", repo="/repos/Beta", project_id="beta")
        packages = [pkg("sign", "decide", "sign"), pkg("land", "dispatch", "land", landing=[{"kind": "commit"}, {"kind": "cleanup"}]),
                    pkg("tidy", "dispatch", "land", landing=[{"kind": "cleanup"}]), parent]
        roads = [{"id": "plan", "title": "甲计划", "path": "/design/plan/p1.md", "end": None, "project_id": "beta"},
                 {"id": "other", "title": "乙计划", "path": "/design/other/p1.md", "end": "finished", "project_id": None}]
        trials = [{"path": "/repos/Alpha/new.md", "rel": "new.md", "title": "新的", "project": "Alpha", "project_id": "alpha", "at": 5,
                   "days": 14, "branch": None, "lane": "strict", "plan_tier": "full"},
                  {"path": "/repos/Beta/old.md", "rel": "old.md", "title": "旧的", "project": "Beta", "project_id": "beta", "at": 1,
                   "days": 15, "branch": "feat/x", "lane": None, "plan_tier": None}]
        left = {"repo": "Alpha", "repo_path": "/repos/Alpha", "project_id": "alpha", "branch": "main", "main": True, "at": 9}
        leftovers = [{**left, "dirty": 1, "files": ["a.txt"], "path": "/repos/Alpha"}, {**left, "unpushed": 2, "upstream": "origin/main"}]
        out = inbox.rows(snapshot(open=packages, waiting=["sign", "land", "tidy"], planned=cards, roadmaps=roads, trials=trials,
                                  leftovers=leftovers))
        self.assertEqual([(r["kind"], r["label"], r["title"]) for r in out], [
            ("planned", "下一步", "计划 · P1-02"), ("plan_done", "排计划", "乙计划的计划都做完了"),
            ("package", "签字", "sign 标题"), ("package", "收尾", "land 标题"), ("planned", "收尾", "计划 · P1-01"),
            ("package", "收尾", "tidy 标题"),
            ("trial", "待体验", "新的"), ("trial", "待体验", "旧的"), ("leftover", "没收好", "main"), ("leftover", "没收好", "main")])
        self.assertEqual(len({r["manual_id"] for r in out}), len(out))  # main both uncommitted and unpushed: two rows, two ids
        self.assertEqual([r["recent"] for r in out if r["kind"] == "trial"], [True, False])
        self.assertEqual((out[0]["project_name"], out[0]["prompt"], out[0]["model"]), ("Beta", "做 P1-02", "Model A"))
        self.assertEqual((out[6]["lane"], out[6]["plan_tier"], out[7]["lane"]), ("strict", "full", None))
        self.assertEqual(inbox.counts(out, snapshot(leftovers=leftovers)), {
            "todo": 6, "waiting": 3, "planned": 2, "plan_done": 1, "trials": 2, "trials_recent": 1, "leftovers": 2,
            "leftovers_dirty": 0, "total": 10})
        self.assertEqual([r["manual_id"] for r in out], [r["manual_id"] for r in inbox.rows(snapshot(
            open=packages, waiting=["sign", "land", "tidy"], planned=cards, roadmaps=roads, trials=trials, leftovers=leftovers))])

    def test_plan_without_a_linked_project_uses_the_repo_folder(self):
        parent = pkg("plan", "builder", repo="/repos/Gamma/", project_id=None)
        card = {"id": "P1-01", "roadmap_id": "plan", "project_id": None, "title": "计划 · P1-01", "next": "待补规范"}
        row, = inbox.rows(snapshot(open=[parent], planned=[card]))
        self.assertEqual((row["project_id"], row["project_name"], row["prompt"]), (None, "Gamma", None))
        del parent["repo"]  # a package without a repository link: the collector leaves the key out
        self.assertIsNone(inbox.rows(snapshot(open=[parent], planned=[card]))[0]["project_name"])

    def test_leftover_sentences(self):
        cases = [
            ({"main": True, "dirty": 5, "files": ["a", "b", "c"]}, "5 个文件没提交（a、b、c 等）"),
            ({"main": True, "dirty": 1, "files": ["a"]}, "1 个文件没提交（a）"),
            ({"main": True, "unpushed": 3, "upstream": "origin/main"}, "3 个提交没推送到 origin/main"),
            ({"dirty": 2, "unique": 4, "path": "/wt"}, "2 个文件没提交，4 个提交不在主分支上"),
            ({"dirty": 0, "unique": 0, "path": "/wt"}, "已合入，工作树还在"),
            ({"dirty": 0, "unique": 0, "path": None}, "已合入，分支没删"),
            ({"unique": 1, "task": {"name": "t13", "state": "accept"}, "design_files": 2, "odd_upstream": True, "upstream": "origin/x"},
             "1 个提交不在主分支上，对应 t13（待体验），带着设计包 2 个文件，推送前要拿掉，跟踪的远程是 origin/x"),
        ]
        for left, text in cases:
            self.assertEqual(inbox.leftover_text(left), text)


class AttentionListTest(KanpilotTestCase):
    def setUp(self):
        super().setUp()
        env = mock.patch.dict(os.environ, {"GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1"})
        env.start()
        self.addCleanup(env.stop)
        self.ws = self.root / "workspace"
        self.repo = self.ws / "repos/Alpha"
        self.repo.mkdir(parents=True)
        self.git("init", "-q", "-b", "main")
        self.put(self.repo / "docs/plans/a.md", "# Alpha A\n\n- 状态：待体验\n- 质量通道：最小修复（依据：单模块）\n- 计划档：轻量档\n")
        self.git("add", ".")
        self.git("commit", "--no-gpg-sign", "-qm", "records")
        self.git("branch", "feat/merged")
        self.put(self.repo / "note.txt", "not committed\n")
        self.put(self.ws / "Design/alpha/p0/SPEC.md", "# SPEC\n")
        registry = self.put(self.ws / "registry.json", json.dumps({"projects": [
            {"project_id": "alpha", "path": str(self.repo), "record_dir": "docs/plans"}]}))
        self.links = self.put(self.ws / "links.json", json.dumps({
            "designRoot": str(self.ws / "Design"), "registry": str(registry), "repoRoots": [str(self.ws / "repos")],
            "packages": {"alpha/p0": {"repo": str(self.repo)}}}))

    def git(self, *args):
        subprocess.run(["git", "-C", str(self.repo), *GIT_ID, *args], check=True)

    def put(self, path: Path, text: str) -> Path:
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text, encoding="utf-8")
        return path

    def scan(self):
        self.call("set-workspace-config", {"links_file": str(self.links)})
        result = self.call("workspace-scan")
        self.assertIsNone(result["error"])
        return result

    def test_not_configured(self):
        self.assertEqual(self.call("attention-list")["manual"], NOT_CONFIGURED)

    def test_manual_rows_match_the_workspace_and_leave_the_automated_inbox_alone(self):
        info = self.make_ready_task(task_id="taskmanual000000000001")
        self.set_task_status(info["remote"]["id"], "needs_user", failure_code="pr_closed", failure_stage="delivery",
                             failure_reason="closed", blocked_summary="closed unmerged", blocked_at="2026-10-10T00:00:00+00:00")
        before = self.call("attention-list")
        scan = self.scan()
        listing = self.call("attention-list")
        self.assertEqual({k: v for k, v in listing.items() if k != "manual"}, {k: v for k, v in before.items() if k != "manual"})
        manual = listing["manual"]
        self.assertEqual((manual["configured"], manual["stale"], manual["error"], manual["scanned_at"]),
                         (True, False, None, scan["scanned_at"]))
        self.assertEqual([(i["kind"], i["label"], i["project_id"], i["title"]) for i in manual["items"]], [
            ("package", "派活", "alpha", "alpha/p0"), ("trial", "待体验", "alpha", "Alpha A"),
            ("leftover", "没收好", "alpha", "main"), ("leftover", "没收好", "alpha", "feat/merged")])
        self.assertEqual([i["next"] for i in manual["items"][2:]], ["1 个文件没提交（note.txt）", "已合入，分支没删"])
        for key in ("waiting", "planned", "trials", "leftovers"):
            self.assertEqual(manual["counts"][key], scan["counts"][key], key)
        self.assertEqual((manual["counts"]["todo"], manual["counts"]["total"]), (1, 4))
        # One inbox for every reader (§5.27.3 A15).
        for command in ("overview", "list-tasks", "desktop-status"):
            self.assertEqual(self.call(command)["attention"], listing, command)

    def test_one_project_view_keeps_its_leftovers(self):
        self.scan()
        snap = self.call("workspace-view", {"project_id": "alpha"})["snapshot"]
        self.assertEqual([(x["branch"], x["project_id"], x["repo_path"]) for x in snap["leftovers"]],
                         [("main", "alpha", str(self.repo)), ("feat/merged", "alpha", str(self.repo))])

    def test_a_snapshot_this_code_cannot_read_does_not_break_the_inbox(self):
        self.scan()
        conn = db.connect(self.db_path)
        try:
            stored = db.get_setting(conn, state.SNAPSHOT_KEY)
            db.set_setting(conn, state.SNAPSHOT_KEY, {**stored, "open": "another shape"})
        finally:
            conn.close()
        manual = self.call("attention-list")["manual"]
        self.assertEqual((manual["items"], manual["stale"], manual["error"], manual["counts"]),
                         ([], True, "快照和当前版本对不上，等下一次扫描", EMPTY_COUNTS))

    def test_the_phone_gets_prompts_but_no_local_path_fields(self):
        self.scan()
        manual = self.call("attention-list")["manual"]
        phone = mobile_access.project(manual)
        self.assertNotIn("configured", phone)  # the projection drops every key that names a config
        self.assertEqual(set(phone), {"scanned_at", "stale", "error", "items", "counts"})
        for sent, item in zip(phone["items"], manual["items"]):
            self.assertEqual(sent, {k: v for k, v in item.items() if k != "path"})


if __name__ == "__main__":
    unittest.main()
