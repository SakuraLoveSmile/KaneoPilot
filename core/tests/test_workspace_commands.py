"""Workspace commands (protocol §5.35.3–5.35.4) on an isolated database and fixture folders."""

from __future__ import annotations

import json
import os
import stat
import subprocess
import time
import unittest
from pathlib import Path
from unittest import mock

from helpers import KanpilotTestCase  # noqa: E402
from kanpilot import db
from kanpilot.workspace import bridge, state
from kanpilot.workspace import scan as workspace_scan
from kanpilot.workspace.projection import snake_key, triage

GIT_ID = ["-c", "user.name=Fixture", "-c", "user.email=fixture@example.test"]


def put(path: Path, text: str) -> Path:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(text, encoding="utf-8")
    return path


class TriageTest(unittest.TestCase):
    def test_lane_and_plan_tier_from_the_record_head(self):
        self.assertEqual(triage("# A\n\n- 状态：实现中\n- 质量通道：严格质量（依据：改 DB 结构（schema 8））\n- 计划档：完整档\n"),
                         {"lane": "strict", "lane_basis": "改 DB 结构（schema 8）", "plan_tier": "full"})
        self.assertEqual(triage("- **质量通道**：最小修复（依据：未命中严格条件）\n- **计划档**：轻量档"),
                         {"lane": "lean", "lane_basis": "未命中严格条件", "plan_tier": "light"})
        # The template placeholder and unknown words are not a triage: Pilot does not guess.
        self.assertEqual(triage("- 质量通道：<最小修复 / 严格质量>（依据：…）\n- 计划档：看情况"),
                         {"lane": None, "lane_basis": None, "plan_tier": None})
        self.assertEqual(triage(None), {"lane": None, "lane_basis": None, "plan_tier": None})
        # Only the first line counts; table rows do not.
        self.assertEqual(triage("| 质量通道：严格质量 |\n- 质量通道：最小修复\n- 质量通道：严格质量")["lane"], "lean")

    def test_snake_case_keys(self):
        self.assertEqual([snake_key(k) for k in ("activityDays", "noRecords", "skillError", "uiAt", "id")],
                         ["activity_days", "no_records", "skill_error", "ui_at", "id"])


class WorkspaceCommandsTest(KanpilotTestCase):
    def setUp(self):
        super().setUp()
        env = mock.patch.dict(os.environ, {"GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1"})
        env.start()
        self.addCleanup(env.stop)
        self.ws = self.root / "workspace"
        repos = self.ws / "repos"
        for name in ("Alpha", "Beta"):
            (repos / name).mkdir(parents=True)
            subprocess.run(["git", "-C", str(repos / name), "init", "-q"], check=True)
        put(repos / "Alpha/docs/plans/a.md", "# Alpha A\n\n- 状态：待体验\n- 质量通道：严格质量（依据：改 DB 结构）\n- 计划档：完整档\n")
        put(repos / "Alpha/docs/plans/b.md", "# Alpha B\n\n没有状态行。\n")
        put(repos / "Beta/docs/plans/a.md", "# Beta A\n\n- 状态：待体验\n")
        for name in ("Alpha", "Beta"):  # records are committed on the main branch, as in real projects
            subprocess.run(["git", "-C", str(repos / name), "add", "."], check=True)
            subprocess.run(["git", "-C", str(repos / name), *GIT_ID, "commit", "--no-gpg-sign", "-qm", "records"], check=True)
        put(self.ws / "Design/alpha/p0/SPEC.md", "# SPEC\n")
        registry = put(self.ws / "registry.json", json.dumps({"projects": [
            {"project_id": "alpha", "path": str(repos / "Alpha"), "record_dir": "docs/plans"},
            {"project_id": "beta", "path": str(repos / "Beta"), "record_dir": "docs/plans"},
        ]}))
        self.links = put(self.ws / "links.json", json.dumps({
            "designRoot": str(self.ws / "Design"), "registry": str(registry), "repoRoots": [str(repos)],
            "packages": {"alpha/p0": {"repo": str(repos / "Alpha")}},
        }))

    def snapshot_setting(self):
        conn = db.connect(self.db_path)
        try:
            return db.get_setting(conn, state.SNAPSHOT_KEY)
        finally:
            conn.close()

    def write_snapshot(self, value):
        conn = db.connect(self.db_path)
        try:
            db.set_setting(conn, state.SNAPSHOT_KEY, value)
            conn.commit()
        finally:
            conn.close()

    def test_not_configured(self):
        self.assertEqual(self.call("workspace-view"), {"configured": False, "snapshot": None, "scanned_at": None,
                                                       "age_seconds": None, "stale": False, "error": None,
                                                       "config": {"links_file": None, "node_path": None, "visible": {}}})
        scan = self.call("workspace-scan")
        self.assertEqual((scan["configured"], scan["error"], scan["stored"]), (False, "还没配置 links.json", False))
        self.assertIsNone(self.snapshot_setting())

    def test_config_is_validated_and_merged(self):
        for payload in ({"links_file": "relative/links.json"}, {"links_file": str(self.ws / "missing.json")},
                        {"node_path": str(self.links)},  # exists but is not executable
                        {"visible": {"alpha": "yes"}}, {"visible": {"": True}}, {"other": 1}):
            self.assertEqual(self.call_err("set-workspace-config", payload).code, "bad_request", payload)
        node = put(self.ws / "bin/node", "#!/bin/sh\n")
        node.chmod(node.stat().st_mode | stat.S_IXUSR)
        config = self.call("set-workspace-config", {"links_file": str(self.links), "node_path": str(node),
                                                    "visible": {"alpha": True, "beta": False}})["config"]
        self.assertEqual(config, {"links_file": str(self.links), "node_path": str(node), "visible": {"alpha": True, "beta": False}})
        config = self.call("set-workspace-config", {"visible": {"alpha": None}})["config"]
        self.assertEqual(config["visible"], {"beta": False})
        self.assertEqual(config["links_file"], str(self.links))
        self.assertIsNone(self.call("set-workspace-config", {"node_path": None})["config"]["node_path"])

    def test_scan_then_view(self):
        self.call("set-workspace-config", {"links_file": str(self.links)})
        scan = self.call("workspace-scan")
        self.assertIsNone(scan["error"])
        self.assertTrue(scan["stored"])
        self.assertEqual(scan["counts"], {"waiting": 1, "planned": 0, "trials": 1, "open": 1, "signed": 0, "leftovers": 0,
                                          "drafts": 0, "hygiene": 1})
        view = self.call("workspace-view")
        self.assertEqual((view["configured"], view["stale"], view["error"]), (True, False, None))
        self.assertEqual(view["config"], {"links_file": str(self.links), "node_path": None, "visible": {}})
        self.assertEqual(view["scanned_at"], scan["scanned_at"])
        self.assertLessEqual(view["age_seconds"], 60)
        snap = view["snapshot"]
        for key in ("no_records", "skill_error", "new_design", "scanned_at", "took_ms", "hygiene", "visibility"):
            self.assertIn(key, snap)
        for key in ("core_version", "links_file", "error_at"):
            self.assertNotIn(key, snap)
        self.assertEqual(snap["skill_error"], "links.json 里没写 skill")
        self.assertEqual([p["name"] for p in snap["projects"]], ["Alpha"])  # design projects only by default
        items = {i["rel"]: i for i in snap["projects"][0]["items"]}
        self.assertEqual({k: items["docs/plans/a.md"][k] for k in ("state", "lane", "lane_basis", "plan_tier")},
                         {"state": "accept", "lane": "strict", "lane_basis": "改 DB 结构", "plan_tier": "full"})
        self.assertEqual((items["docs/plans/b.md"]["state"], items["docs/plans/b.md"]["lane"]), ("unknown", None))
        self.assertEqual([(t["title"], t["project_id"], t["lane"]) for t in snap["trials"]], [("Alpha A", "alpha", "strict")])
        self.assertEqual([(h["project_id"], h["rel"], h["title"]) for h in snap["hygiene"]], [("alpha", "docs/plans/b.md", "Alpha B")])
        self.assertIn(str(self.ws / "repos/Alpha/docs/plans/b.md"), snap["hygiene"][0]["prompt"])
        self.assertEqual([(p["id"], p["project_id"], p["stage"], p["who"]) for p in snap["open"]], [("alpha/p0", "alpha", "build", "dispatch")])
        self.assertIn("activity_days", snap["open"][0])
        self.assertEqual({k: {f: v[f] for f in ("name", "visible", "default", "has_design")} for k, v in snap["visibility"].items()},
                         {"alpha": {"name": "Alpha", "visible": True, "default": True, "has_design": True},
                          "beta": {"name": "Beta", "visible": False, "default": False, "has_design": False}})

        # Per-project switch, then the one-project view.
        self.call("set-workspace-config", {"visible": {"beta": True}})
        self.call("workspace-scan")
        snap = self.call("workspace-view")["snapshot"]
        self.assertEqual([p["name"] for p in snap["projects"]], ["Alpha", "Beta"])
        self.assertEqual(snap["visibility"]["beta"]["visible"], True)
        beta = self.call("workspace-view", {"project_id": "beta"})["snapshot"]
        self.assertEqual([p["name"] for p in beta["projects"]], ["Beta"])
        self.assertEqual([t["title"] for t in beta["trials"]], ["Beta A"])
        self.assertEqual((beta["open"], beta["waiting"], beta["hygiene"]), ([], [], []))
        self.assertEqual(list(beta["visibility"]), ["beta"])
        self.assertEqual(self.call_err("workspace-view", {"project_id": "nope"}).code, "not_found")

    def test_view_is_stale_when_old_or_from_other_code_or_another_links_file(self):
        self.call("set-workspace-config", {"links_file": str(self.links)})
        self.call("workspace-scan")
        stored = self.snapshot_setting()
        self.write_snapshot({**stored, "core_version": "older-code"})
        self.assertTrue(self.call("workspace-view")["stale"])
        self.write_snapshot({**stored, "scanned_at": stored["scanned_at"] - (state.STALE_SECONDS + 5) * 1000})
        view = self.call("workspace-view")
        self.assertTrue(view["stale"])
        self.assertGreater(view["age_seconds"], state.STALE_SECONDS)
        other = put(self.ws / "other-links.json", self.links.read_text(encoding="utf-8"))
        self.call("set-workspace-config", {"links_file": str(other)})
        view = self.call("workspace-view")
        self.assertEqual((view["snapshot"], view["stale"]), (None, True))

    def test_failed_scan_keeps_the_last_snapshot(self):
        self.call("set-workspace-config", {"links_file": str(self.links)})
        good = self.call("workspace-scan")
        self.links.write_text("{not json", encoding="utf-8")
        failed = self.call("workspace-scan")
        self.assertTrue(failed["error"].startswith("links.json 不是有效的 JSON："), failed["error"])
        self.assertEqual((failed["counts"], failed["scanned_at"], failed["stored"]), (None, None, True))
        view = self.call("workspace-view")
        self.assertEqual(view["scanned_at"], good["scanned_at"])
        self.assertEqual(view["error"], failed["error"])
        self.assertEqual([p["name"] for p in view["snapshot"]["projects"]], ["Alpha"])

    def test_newer_scan_wins_and_a_replaced_links_file_loses(self):
        self.call("set-workspace-config", {"links_file": str(self.links)})
        conn = db.connect(self.db_path)
        try:
            links = str(self.links)
            self.assertTrue(state.store(conn, {"version": 2, "scanned_at": 2000}, None, 2000, links))
            self.assertFalse(state.store(conn, {"version": 2, "scanned_at": 1000}, None, 1000, links))
            self.assertFalse(state.store(conn, None, "late failure", 1500, links))
            self.assertEqual(db.get_setting(conn, state.SNAPSHOT_KEY)["scanned_at"], 2000)
            self.assertIsNone(db.get_setting(conn, state.SNAPSHOT_KEY)["error"])
            self.assertFalse(state.store(conn, {"version": 2, "scanned_at": 3000}, None, 3000, str(self.ws / "other-links.json")))
        finally:
            conn.close()

    @unittest.skipUnless(bridge.find_node(), "node is not installed")
    def test_timeout_kills_the_scan_and_its_children(self):
        skill, pid_file = self.ws / "skill", self.ws / "bridge.pid"
        put(skill / "scripts/gate.mjs",
            'import { writeFileSync } from "node:fs";\n'
            f'export function gateState() {{ writeFileSync({json.dumps(str(pid_file))}, String(process.pid)); for (;;) {{}} }}\n'
            "export function designReviews() { return []; }\n")
        put(skill / "scripts/prompts.mjs", "export const start = () => '';\n")
        config = json.loads(self.links.read_text(encoding="utf-8"))
        put(self.links, json.dumps({**config, "skill": str(skill)}))
        started = time.monotonic()
        snapshot, error = workspace_scan.run_scan({"links_file": str(self.links), "node_path": None, "visible": {}},
                                                       int(time.time() * 1000), timeout=3)
        self.assertIsNone(snapshot)
        self.assertEqual(error, "扫描超过 3 秒，已中止")
        self.assertLess(time.monotonic() - started, 15)
        pid = int(pid_file.read_text())
        for _ in range(40):  # the bridge's node was in the killed process group
            try:
                os.kill(pid, 0)
            except ProcessLookupError:
                break
            time.sleep(0.05)
        else:
            self.fail(f"node {pid} outlived the scan timeout")


if __name__ == "__main__":
    unittest.main()
