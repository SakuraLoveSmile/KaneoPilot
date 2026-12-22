"""Manual-track collector (protocol §5.35.1–5.35.2): the reference board's collector cases, ported.

Every case builds its own design folder and git repositories in a temporary directory,
with the operator's git configuration switched off, so nothing here reads real projects.
"""

from __future__ import annotations

import hashlib
import json
import os
import shutil
import subprocess
import tempfile
import time
import unittest
from datetime import datetime, timezone
from pathlib import Path
from unittest import mock

from kanpilot.workspace import jscompat as js
from kanpilot.workspace.collect import collect, find_packages

GIT_ID = ["-c", "user.name=Fixture", "-c", "user.email=fixture@example.test"]


def now_ms() -> int:
    return int(time.time() * 1000)


def iso(ms: int) -> str:
    """``new Date(ms).toISOString()``."""
    return datetime.fromtimestamp(ms / 1000, timezone.utc).isoformat(timespec="milliseconds").replace("+00:00", "Z")


def put(path: str, text: str) -> None:
    os.makedirs(os.path.dirname(path), exist_ok=True)
    Path(path).write_text(text, encoding="utf-8")


def git(cwd: str, *args: str) -> str:
    return subprocess.run(["git", "-C", cwd, *GIT_ID, *args], check=True, capture_output=True, text=True).stdout


class _Fixture(unittest.TestCase):
    def setUp(self):
        self.root = tempfile.mkdtemp(prefix="kp-workspace-")
        self.addCleanup(shutil.rmtree, self.root, True)
        env = mock.patch.dict(os.environ, {"GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1"})
        env.start()
        self.addCleanup(env.stop)

    def path(self, *parts: str) -> str:
        return os.path.join(self.root, *parts)

    def init_repo(self, path: str) -> str:
        os.makedirs(path, exist_ok=True)
        git(path, "init", "-q")
        return path


class PackagesTest(_Fixture):
    def test_packages_by_project_folder_nested_allowed_archives_old_links_and_no_spec_skipped(self):
        root = self.path("design")
        for d in ["demo/mvp", "demo/mvp/p1-01-edit", "demo/ask", "alpha/p0", "_archive/old", "app/_archive/settings",
                  "app/settings.v1-2026-11-28"]:
            put(os.path.join(root, d, "SPEC.md"), "# SPEC\n")
        os.makedirs(os.path.join(root, "demo/mvp/frames/target"))
        put(os.path.join(root, "README.md"), "# 索引\n")
        os.symlink("alpha/p0", os.path.join(root, "alpha-p0"))
        self.assertEqual(sorted(find_packages(root)), ["alpha/p0", "demo/ask", "demo/mvp", "demo/mvp/p1-01-edit"])
        self.assertEqual(find_packages(os.path.join(root, "没有这个目录")), [])


class ScopeTest(_Fixture):
    def setUp(self):
        super().setUp()
        design, repos = self.path("Design"), self.path("repos")
        for name in ["Alpha", "Beta", "Gamma", "Delta"]:
            self.init_repo(os.path.join(repos, name))
        for name in ["Alpha", "Beta"]:
            put(os.path.join(repos, name, "docs/plans/a.md"), f"# {name} A\n\n- 状态：待体验\n")
        put(os.path.join(design, "alpha/p0/SPEC.md"), "# SPEC\n")
        put(os.path.join(design, "demo/mvp/SPEC.md"), "# SPEC\n")
        registry = self.path("registry.json")
        put(registry, json.dumps({"projects": [
            {"project_id": "alpha", "path": os.path.join(repos, "Alpha"), "record_dir": "docs/plans"},
            {"project_id": "beta", "path": os.path.join(repos, "Beta"), "record_dir": "docs/plans"},
            {"project_id": "gone", "path": os.path.join(repos, "Gone"), "record_dir": "docs/plans"},
        ]}))
        # 登记表和链接里的路径写法不必一字不差：末尾多一个斜杠也要对得上。
        self.config = {"designRoot": design, "registry": registry, "repoRoots": [repos], "packages": {
            "alpha/p0": {"repo": os.path.join(repos, "Alpha") + "/"},
            "demo/mvp": {"repo": os.path.join(repos, "Gamma")},
        }}

    def test_only_projects_with_design_packages_and_count_the_hidden(self):
        everything = collect({**self.config, "onlyDesignProjects": False}, now_ms())
        self.assertEqual([p["name"] for p in everything["projects"]], ["Alpha", "Beta"])
        self.assertEqual(everything["missing"], ["Gone"])
        self.assertEqual(everything["unregistered"], ["Delta", "Gamma"])
        self.assertEqual(len(everything["trials"]), 2)
        self.assertEqual(everything["hidden"], 0)

        only = collect({**self.config, "onlyDesignProjects": True}, now_ms())
        self.assertEqual([p["name"] for p in only["projects"]], ["Alpha"])
        self.assertEqual([i["project"] for i in only["trials"]], ["Alpha"])
        self.assertEqual(only["missing"], [])
        self.assertEqual(only["unregistered"], ["Gamma"])  # 有设计包却没登记，照样提醒
        self.assertEqual(only["hidden"], 2)  # Beta 和 Gone

    def test_pilot_default_shows_design_projects_only(self):
        default = collect(self.config, now_ms())
        self.assertEqual([p["name"] for p in default["projects"]], ["Alpha"])
        self.assertEqual(default["hidden"], 2)

    def test_per_project_switch_overrides_the_default(self):
        state = collect(self.config, now_ms(), visible={"beta": True, "alpha": False, "gone": True})
        self.assertEqual([p["name"] for p in state["projects"]], ["Beta"])
        self.assertEqual([i["project"] for i in state["trials"]], ["Beta"])
        self.assertEqual(state["missing"], ["Gone"])
        self.assertEqual(state["hidden"], 1)
        self.assertEqual(state["unregistered"], ["Gamma"])

    def test_without_a_skill_the_board_still_scans(self):
        state = collect(self.config, now_ms())
        self.assertEqual(state["skillError"], "links.json 里没写 skill")
        self.assertIsNone(state["newDesign"])
        self.assertEqual(sorted(p["id"] for p in state["open"]), ["alpha/p0", "demo/mvp"])
        no_node = collect({**self.config, "skill": self.path("skill")}, now_ms(), node_path=self.path("no-such-node"))
        self.assertEqual(no_node["skillError"], "技能读不了：找不到 node")
        self.assertEqual(len(no_node["open"]), 2)


class RoadmapTest(_Fixture):
    def test_next_planned_item_through_design_spec_execution_and_landing(self):
        design, repo, parent = self.path("Design"), self.init_repo(self.path("Gamma")), "demo/mvp"

        def record(name, status):
            # 验收记录照真实做法提交到主分支：没提交的记录会让签了字的项停在「收尾」。
            put(os.path.join(repo, f"docs/acceptance/records/{name}.md"), f"# {name}\n\n当前状态：{status}\n")
            git(repo, "add", "docs/acceptance/records")
            git(repo, "commit", "--no-gpg-sign", "-qm", f"{name} {status}")

        for name, status in [("G0", "已验收"), ("G6", "G6 已后移"), ("P1-04", "已验收")]:
            record(name, status)
        put(os.path.join(design, parent, "SPEC.md"), "# MVP")
        put(os.path.join(design, parent, "frames/target/home.png"), "")
        put(os.path.join(design, parent, "impl/home.png"), "")
        put(os.path.join(design, parent, "p1-04-alpha/SPEC.md"), "# 设置页")
        put(os.path.join(design, parent, "plans/p1.md"), "\n".join([
            "| 编号 | 内容 | 需要设计轮 | 依赖 |",
            "| P1-04 | 设置页 | 是 | P0 全部 |",
            "| P1-05 | 搜索 | 是 | P0 全部 |",
            "| P1-06 | 抓取增强 | 否（先补 SPEC） | P0-08 |",
            "| P1-07 | 导出 | 是 | P0 全部 |",
            "## P1-05 搜索",
            "- 设计轮要画：搜索入口、结果列表。",
        ]))
        config = {
            "designRoot": design, "registry": self.path("none.json"),
            "packages": {
                parent: {"repo": repo, "records": ["docs/acceptance/records/G*.md"]},
                parent + "/p1-05-beta": {"draftPreview": "review/model-a-preview.html"},
            },
            "promptModels": {"design": {"name": "Model A", "id": "model-a-1"}},
            "roadmaps": [{"parent": parent, "plan": "plans/p1.md", "title": "Demo MVP", "prefix": "P1", "requires": ["G0"]}],
        }

        def scan(now=None):
            return collect(config, now_ms() if now is None else now)

        state = scan()
        self.assertEqual([[p["id"], p["next"]] for p in state["planned"]], [["P1-05", "待开始设计"]])
        self.assertRegex(state["planned"][0]["prompt"], "搜索入口、结果列表")
        self.assertRegex(state["planned"][0]["prompt"], r"^模型要求：.*Model A")
        self.assertIsNone(state["planned"][0]["preview"])
        preview = os.path.join(design, parent, "p1-05-beta/review/model-a-preview.html")
        put(preview, "<!doctype html>")
        draft = scan()["planned"][0]
        self.assertEqual(draft["next"], "设计稿待确认")
        self.assertEqual(draft["preview"]["file"], "review/model-a-preview.html")
        self.assertRegex(draft["prompt"], "不把预览当定稿")
        put(os.path.join(design, parent, "p1-05-beta/review/model-a-preview.approval.json"), json.dumps({
            "scope": "visual-design", "preview": "model-a-preview.html", "words": "设计稿定稿",
            "reviewedAt": "2026-12-16T09:22:48+08:00", "sha256": hashlib.sha256(b"<!doctype html>").hexdigest()}, ensure_ascii=False))
        accepted_draft = scan()["planned"][0]
        self.assertEqual(accepted_draft["next"], "设计稿已定稿，待补交接包")
        self.assertRegex(accepted_draft["prompt"], "不启动实现")
        put(preview, "<!doctype html><!-- changed -->")
        self.assertEqual(scan()["planned"][0]["next"], "设计稿待确认")
        self.assertTrue(any(p["id"].endswith("/p1-04-alpha") for p in state["signed"]))
        self.assertNotIn(parent, state["waiting"])

        put(os.path.join(design, parent, "p1-05-beta/SPEC.md"), "# 搜索")
        state = scan()
        self.assertEqual(len(state["planned"]), 0)
        self.assertTrue(any(p["id"].endswith("/p1-05-beta") for p in state["open"]))
        record("P1-05", "通过")
        state = scan()
        self.assertTrue(any(p["id"].endswith("/p1-05-beta") for p in state["signed"]))
        self.assertEqual([[p["id"], p["next"]] for p in state["planned"]], [["P1-06", "待补规范"]])
        self.assertNotRegex(state["planned"][0]["prompt"], "模型要求")

        spec = os.path.join(design, parent, "review/p1-06/SPEC.md")
        spec_body = "# P1-06 SPEC\n用户点击后才启动。\n"
        put(spec, spec_body)
        self.assertEqual(scan()["planned"][0]["next"], "SPEC 待确认")
        put(os.path.join(design, parent, "review/p1-06/SPEC-approval.md"),
            f"- 确认时间：2026-12-01 10:20:30（UTC+08）\n- 用户原话：「确认这版 SPEC」\n"
            f"- SHA-256：{hashlib.sha256(spec_body.encode('utf-8')).hexdigest()}\n- 确认范围：仅 SPEC。\n")
        spec_ready = scan()["planned"][0]
        self.assertEqual(spec_ready["next"], "SPEC 已确认 · 待安排实现")
        self.assertRegex(spec_ready["prompt"], "已确认的 SPEC 实现")
        self.assertNotRegex(spec_ready["prompt"], "模型要求|等我确认")
        put(spec, spec_body + "未确认改动")
        stale_spec = scan()["planned"][0]
        self.assertEqual(stale_spec["next"], "SPEC 待确认")
        self.assertIsNone(stale_spec["prompt"])
        put(spec, spec_body)

        git(repo, "commit", "--no-gpg-sign", "-qm", "base", "--allow-empty")
        worker = self.path("worker")
        git(repo, "worktree", "add", "-qb", "wp/p1-06-gamma", worker)
        self.assertEqual(scan()["planned"][0]["next"], "SPEC 已确认 · 待安排实现")
        put(os.path.join(worker, "src/fetch.ts"), "export {};\n")
        running = scan()["planned"][0]
        self.assertEqual(running["execution"]["state"], "doing")
        self.assertIsNone(running["prompt"])
        git(worker, "add", "src/fetch.ts")
        git(worker, "commit", "--no-gpg-sign", "-qm", "implementation")
        self.assertEqual(scan()["planned"][0]["execution"]["state"], "doing")
        put(os.path.join(worker, "docs/acceptance/records/P1-06.md"), "- 当前状态：实现中\n- 步骤：等待独立复核\n")
        self.assertEqual(scan()["planned"][0]["execution"]["state"], "review")
        put(os.path.join(worker, "docs/acceptance/records/P1-06.md"), "- 当前状态：待体验\n")
        self.assertEqual(scan()["planned"][0]["execution"]["state"], "accept")

        qoder, qfile = self.path("qoder"), "11111111-2222-3333-4444-555555555555.jsonl"
        config["roadmaps"][0]["qoderSessions"] = qoder
        t0 = now_ms() - 10000
        session = [
            {"type": "user", "timestamp": iso(t0),
             "message": {"content": f"任务：对 Demo MVP P1-06 做独立测试验收。worktree：{os.path.realpath(worker)}"}},
            {"type": "assistant", "timestamp": iso(t0 + 100), "message": {"stop_reason": "tool_use"}},
        ]

        def feed():
            put(os.path.join(qoder, qfile), "\n".join(json.dumps(x, ensure_ascii=False) for x in session))

        feed()
        accepting = scan()["planned"][0]
        self.assertEqual(accepting["execution"]["state"], "accepting")
        self.assertRegex(accepting["next"], "独立验收已启动")
        self.assertNotRegex(json.dumps(js.json_safe(accepting), ensure_ascii=False), "独立测试验收。worktree|11111111")
        self.assertEqual(scan(t0 + 16 * 60_000)["planned"][0]["execution"]["state"], "accept")
        session.append({"type": "assistant", "timestamp": iso(t0 + 500), "message": {"stop_reason": "end_turn"}})
        feed()
        self.assertEqual(scan()["planned"][0]["next"], "Qoder 独立验收已完成 · 待你验收")

        record("P1-06", "通过")
        # 验收了，但工作树里还有没提交的验收记录：P1-07 成了下一项，P1-06 出一张收尾卡
        state = scan()
        self.assertEqual([[p["id"], (p.get("execution") or {}).get("state")] for p in state["planned"]],
                         [["P1-07", None], ["P1-06", "land"]])
        self.assertRegex(state["planned"][1]["next"], "代码还没提交（1 个文件）")
        self.assertRegex(state["planned"][1]["prompt"], r"wp/p1-06-gamma：1 个文件没提交（含验收记录）[\s\S]*不要推送")
        self.assertEqual([[r["id"], r["status"]] for r in state["roadmaps"][0]["rows"]],
                         [["P1-04", "done"], ["P1-05", "done"], ["P1-06", "land"], ["P1-07", "next"]])
        self.assertIsNone(state["roadmaps"][0]["end"])
        os.remove(os.path.join(worker, "docs/acceptance/records/P1-06.md"))
        self.assertRegex(scan()["planned"][1]["next"], r"分支还没合入 \S+（1 个提交）")
        git(repo, "merge", "--no-ff", "--no-gpg-sign", "-qm", "merge P1-06", "wp/p1-06-gamma")
        self.assertRegex(scan()["planned"][1]["next"], "已合入，工作树和分支待清理")
        git(repo, "worktree", "remove", worker)
        git(repo, "branch", "-d", "wp/p1-06-gamma")
        state = scan()
        self.assertEqual([p["id"] for p in state["planned"]], ["P1-07"])
        self.assertEqual(next(r for r in state["roadmaps"][0]["rows"] if r["id"] == "P1-06")["status"], "done")
        record("G0", "待验收")
        self.assertEqual(scan()["planned"], [])

    def test_end_of_the_plan(self):
        design, repo = self.path("Design"), self.init_repo(self.path("Gamma"))

        def record(name, status):
            put(os.path.join(repo, f"docs/acceptance/records/{name}.md"), f"# {name}\n\n当前状态：{status}\n")
            git(repo, "add", ".")
            git(repo, "commit", "--no-gpg-sign", "-qm", name)

        record("G0", "已验收")
        put(os.path.join(design, "demo/mvp/SPEC.md"), "# MVP")
        put(os.path.join(design, "demo/mvp/p1-01-a/SPEC.md"), "# A")
        put(os.path.join(design, "demo/mvp/plans/p1.md"), "| P1-01 | 甲 | 是 | 无 |\n| P1-02 | 乙 | 否 | 无 |\n")
        config = {"designRoot": design, "registry": self.path("none.json"),
                  "packages": {"demo/mvp": {"repo": repo, "records": ["docs/acceptance/records/G*.md"]}},
                  "roadmaps": [{"parent": "demo/mvp", "plan": "plans/p1.md", "title": "Demo MVP", "prefix": "P1", "requires": ["G0"]}]}
        # P1-01 建了包还在做，P1-02 是下一项
        road = collect(config, now_ms())["roadmaps"][0]
        self.assertEqual([[r["id"], r["status"], r.get("step")] for r in road["rows"]], [["P1-01", "open", "build"], ["P1-02", "todo", None]])
        self.assertIsNone(road["end"])
        record("P1-02", "通过")
        self.assertEqual(collect(config, now_ms())["roadmaps"][0]["end"], "last")  # 最后一项也在做或做完了，之后没排
        record("P1-01", "通过")
        road = collect(config, now_ms())["roadmaps"][0]
        self.assertEqual([r["status"] for r in road["rows"]], ["done", "done"])
        self.assertEqual(road["end"], "finished")


class LandingTest(_Fixture):
    def test_landing_after_signature_leftover_branches_and_loose_drafts(self):
        design, repo = self.path("Design"), self.init_repo(self.path("Repo"))
        put(os.path.join(repo, "docs/records/a.md"), "# A\n\n- 状态：已验收\n")
        git(repo, "add", ".")
        git(repo, "commit", "--no-gpg-sign", "-qm", "record")
        main = git(repo, "branch", "--show-current").strip()
        put(os.path.join(design, "app/a/SPEC.md"), "# A\n")
        # 链接的分支在自己的工作树里，改动没提交
        wt = self.path("wt-a")
        git(repo, "worktree", "add", "-qb", "wp/a", wt)
        put(os.path.join(wt, "src/a.ts"), "export {};\n")
        # 没对上任何设计包的：有没提交改动的工作树、带着设计包的分支、合入了没删的分支
        stray = self.path("wt-stray")
        git(repo, "worktree", "add", "-qb", "wp/stray", stray)
        put(os.path.join(stray, "notes.md"), "x\n")
        git(repo, "branch", "old-merged")
        git(repo, "checkout", "-qb", "feat/design-inside")
        put(os.path.join(repo, "docs/design/frame.png"), "png")
        git(repo, "add", ".")
        git(repo, "commit", "--no-gpg-sign", "-qm", "carry design")
        git(repo, "checkout", "-q", main)
        # 画板阶段的稿子：不在任何设计包里
        put(os.path.join(design, "board/review/one.html"), "<!doctype html>")
        put(os.path.join(design, "board/review/two.html"), "<!doctype html>")
        put(os.path.join(design, "app/a/review/inside.html"), "<!doctype html>")  # 包里面的不算
        config = {"designRoot": design, "registry": self.path("none.json"),
                  "packages": {"app/a": {"repo": repo, "branches": ["wp/a"], "records": ["docs/records/a.md"]}}}

        def package(state):
            return next((p for p in state["open"] + state["signed"] if p["id"] == "app/a"))

        s = collect(config, now_ms())
        a = package(s)
        self.assertEqual(s["version"], 2)
        self.assertEqual([a["stage"], a["who"], a["next"]], ["land", "dispatch", "签字了，代码还没提交（1 个文件）"])
        self.assertEqual(a["cells"][-1], {"state": "now", "text": "1 个没提交"})
        self.assertEqual(s["waiting"], ["app/a"])
        self.assertRegex(a["prompt"], "wp/a：1 个文件没提交")
        self.assertEqual([[x["branch"], x["dirty"], x["unique"], x["designFiles"], bool(x.get("path"))] for x in s["leftovers"]],
                         [["wp/stray", 1, 0, 0, True], ["feat/design-inside", 0, 1, 1, False], ["old-merged", 0, 0, 0, False]])
        self.assertEqual([[d["id"], d["count"]] for d in s["drafts"]], [["board/review", 2]])

        # 提交了没合入 → 没合入；合入了工作树还在 → 待清理；清掉 → 收好
        git(wt, "add", ".")
        git(wt, "commit", "--no-gpg-sign", "-qm", "a")
        self.assertEqual(package(collect(config, now_ms()))["next"], f"签字了，分支还没合入 {main}（1 个提交）")
        git(repo, "merge", "--no-ff", "--no-gpg-sign", "-qm", "merge a", "wp/a")
        self.assertEqual(package(collect(config, now_ms()))["next"], "已合入，工作树和分支待清理")
        git(repo, "worktree", "remove", wt)
        git(repo, "branch", "-d", "wp/a")
        a = package(collect(config, now_ms()))
        self.assertEqual(a["stage"], "signed")
        self.assertEqual(a["cells"][-1], {"state": "done", "text": "已合入"})

    def test_scan_never_writes_the_repositories(self):
        design, repo = self.path("Design"), self.init_repo(self.path("Repo"))
        put(os.path.join(repo, "docs/records/a.md"), "# A\n\n- 状态：待体验\n")
        git(repo, "add", ".")
        git(repo, "commit", "--no-gpg-sign", "-qm", "record")
        put(os.path.join(repo, "notes.md"), "dirty\n")
        put(os.path.join(design, "app/a/SPEC.md"), "# A\n")
        config = {"designRoot": design, "registry": self.path("none.json"),
                  "packages": {"app/a": {"repo": repo, "records": ["docs/records/a.md"]}}}

        def snapshot():
            files = {}
            for base in (repo, design):
                for folder, _dirs, names in os.walk(base):
                    for name in names:
                        p = os.path.join(folder, name)
                        st = os.stat(p)
                        files[p] = (st.st_size, st.st_mtime_ns, hashlib.sha256(Path(p).read_bytes()).hexdigest())
            return files

        before = snapshot()
        collect(config, now_ms())
        self.assertEqual(snapshot(), before)  # not even .git/index is refreshed (--no-optional-locks)


if __name__ == "__main__":
    unittest.main()
