"""Skill bridge (protocol §5.35.8): node runs the skill's own gate / workflow / prompts functions.

Uses a fixture skill folder in a temporary directory; the cases that need node skip
when node is not installed. Nothing here reads a real skill or design package.
"""

from __future__ import annotations

import math
import os
import shutil
import stat
import tempfile
import time
import unittest
from pathlib import Path
from unittest import mock

from kanpilot.workspace import bridge
from kanpilot.workspace import jscompat as js
from kanpilot.workspace.collect import collect

GATE = """\
import { basename } from "node:path";
import { writeFileSync } from "node:fs";
import { pathToFileURL } from "node:url";

export function gateState(dir) {
  const name = basename(dir);
  if (name === "throws") throw new Error("boom\\nsecond line");
  if (name === "nan") return { state: "review", who: "reviewer", next: "复核设计", round: 2, since: NaN, approval: null };
  return { state: "ok", who: "builder", next: "开工", since: 1, approval: { at: 1797000000000 }, prompt: "按定稿开工" };
}

export function designReviews(dir) {
  return basename(dir) === "nan" ? [{ round: 2, defects: null, at: 5 }] : [];
}

// The real gate.mjs records ledger events from its command line only; the bridge must never run it as main.
if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  writeFileSync(new URL("../main-ran", import.meta.url), "main ran");
}
"""

PROMPTS = """\
export const start = ({ title = "默认标题", want = "" } = {}) => `开新设计：${title} ${want}`;
export const draw = ({ title, want = "画" } = {}) => `画板：${title} ${want}`;
export const build = ({ dir, title = "没有标题", structural }) => `开工：${title}（${dir}）${structural ? "结构" : ""}`;
export const fixBuild = (a) => `修复第 ${a.round} 轮`;
export const reviewBuild = (a) => `复核第 ${a.round} 轮 ${a.tree ?? "无工作树"}`;
export const stop = () => "停";
export const echo = (a) => `${a.list.length}:${typeof a.list[1]}:${Number.isNaN(a.n)}:${a.inf === Infinity}`;
export const explode = () => { throw new Error("prompt broke\\nmore"); };
"""

WORKFLOW = """\
import { basename } from "node:path";
export function resume(dir) {
  if (basename(dir) === "throws") throw new Error("ledger broken");
  return { next: "review", built: true, events: [], at: 7 };
}
"""

NODE = bridge.find_node()


class EncodingTest(unittest.TestCase):
    def test_javascript_values_cross_the_json_boundary(self):
        self.assertEqual(bridge.encode({"a": js.UNDEF, "b": [js.UNDEF, math.nan, math.inf, -math.inf, None], "c": None}),
                         {"b": [{"$js": "undefined"}, {"$js": "NaN"}, {"$js": "Infinity"}, {"$js": "-Infinity"}, None], "c": None})
        self.assertIs(bridge._revive({"$js": "undefined"}), js.UNDEF)
        self.assertTrue(math.isnan(bridge._revive({"$js": "NaN"})))
        self.assertEqual(bridge._revive({"$js": "x"}), {"$js": "x"})
        self.assertEqual(bridge._revive({"$js": "NaN", "other": 1}), {"$js": "NaN", "other": 1})

    def test_node_lookup(self):
        with tempfile.TemporaryDirectory() as root:
            fake = os.path.join(root, "node")
            Path(fake).write_text("#!/bin/sh\n")
            self.assertIsNone(bridge.find_node(fake))  # not executable
            os.chmod(fake, os.stat(fake).st_mode | stat.S_IXUSR)
            self.assertEqual(bridge.find_node(fake), fake)
            self.assertIsNone(bridge.find_node(os.path.join(root, "missing")))

    def test_without_a_skill_or_node_nothing_runs(self):
        with mock.patch.object(bridge, "run") as run:
            no_skill = bridge.Skill(js.UNDEF, "/usr/bin/true")
            no_skill.load(["/d"], [])
            no_node = bridge.Skill("/skill", None)
            no_node.load(["/d"], [])
        run.assert_not_called()
        self.assertEqual(no_skill.error, "links.json 里没写 skill")
        self.assertEqual(no_node.error, "技能读不了：找不到 node")
        self.assertIsNone(no_node.read_gate("/d"))
        self.assertEqual(no_node.prompts([]), [])


@unittest.skipUnless(NODE, "node is not installed")
class SkillBridgeTest(unittest.TestCase):
    def setUp(self):
        self.root = tempfile.mkdtemp(prefix="kp-skill-")
        self.addCleanup(shutil.rmtree, self.root, True)
        self.skill = os.path.join(self.root, "skill")
        self.write("gate.mjs", GATE)
        self.write("prompts.mjs", PROMPTS)
        self.write("workflow.mjs", WORKFLOW)
        self.ok, self.nan, self.throws = (os.path.join(self.root, "pkg", n) for n in ("ok", "nan", "throws"))

    def write(self, name: str, text: str) -> None:
        os.makedirs(os.path.join(self.skill, "scripts"), exist_ok=True)
        Path(self.skill, "scripts", name).write_text(text, encoding="utf-8")

    def loaded(self, dirs=(), ledgers=()) -> bridge.Skill:
        skill = bridge.Skill(self.skill, NODE)
        skill.load(list(dirs), list(ledgers))
        return skill

    def test_gate_results_keep_javascript_values(self):
        skill = self.loaded([self.ok, self.nan, self.throws])
        self.assertIsNone(skill.error)
        self.assertEqual((skill.has_gate, skill.has_prompts, skill.has_resume), (True, True, True))
        ok = skill.read_gate(self.ok)
        self.assertEqual((ok["state"], ok["prompt"], ok["reviews"]), ("ok", "按定稿开工", []))
        nan = skill.read_gate(self.nan)
        self.assertTrue(math.isnan(nan["since"]))
        self.assertEqual(nan["reviews"], [{"round": 2, "defects": None, "at": 5}])
        broken = skill.read_gate(self.throws)
        self.assertEqual(broken, {"state": "unchecked", "who": "designer", "next": "规范关读不了这个包：boom",
                                  "since": None, "approval": None, "reviews": []})
        self.assertFalse(os.path.exists(os.path.join(self.skill, "main-ran")))

    def test_resume_and_prompts(self):
        skill = self.loaded([], [self.ok, self.throws])
        self.assertEqual(skill.resume(self.ok)["next"], "review")
        with self.assertRaises(RuntimeError):
            skill.resume(self.throws)
        out = skill.prompts([
            {"name": "build", "args": {"dir": "/d", "title": js.UNDEF, "structural": True}},  # undefined: the default applies
            {"name": "echo", "args": {"list": [1, js.UNDEF], "n": math.nan, "inf": math.inf}},
            {"name": "start", "args": {}},
        ])
        self.assertEqual(out, ["开工：没有标题（/d）结构", "2:undefined:true:true", "开新设计：默认标题 "])
        with self.assertRaisesRegex(RuntimeError, "^技能提示词 explode 出错：prompt broke$"):
            skill.prompts([{"name": "explode", "args": {}}])

    def test_missing_workflow_is_fine_and_broken_modules_are_reported(self):
        os.remove(os.path.join(self.skill, "scripts", "workflow.mjs"))
        skill = self.loaded([self.ok])
        self.assertIsNone(skill.error)
        self.assertEqual((skill.has_gate, skill.has_resume), (True, False))
        self.write("gate.mjs", "export function gateState( {\n")
        broken = self.loaded([self.ok])
        self.assertTrue(broken.error.startswith("技能读不了："), broken.error)
        self.assertNotIn("\n", broken.error)
        self.assertIsNone(broken.read_gate(self.ok))

    def test_skill_changed_between_the_two_calls(self):
        skill = self.loaded([self.ok])
        self.write("prompts.mjs", "export const build = (\n")
        self.assertEqual(skill.prompts([{"name": "build", "args": {}}]), [None])
        self.assertFalse(skill.has_prompts)
        self.assertTrue(skill.error.startswith("技能读不了："), skill.error)

    def test_a_hung_skill_times_out(self):
        self.write("gate.mjs", "export function gateState() { for (;;) {} }\nexport function designReviews() { return []; }\n")
        started = time.monotonic()
        with self.assertRaisesRegex(bridge.BridgeError, "桥接超过 1 秒没有返回"):
            bridge.run(NODE, self.skill, [{"op": "gate", "dir": self.ok}], timeout=1)
        self.assertLess(time.monotonic() - started, 10)

    def test_collect_end_to_end(self):
        design = os.path.join(self.root, "Design")
        for name in ("ok", "nan"):
            os.makedirs(os.path.join(design, "app", name))
            Path(design, "app", name, "SPEC.md").write_text("# 包\n", encoding="utf-8")
        state = collect({"designRoot": design, "registry": os.path.join(self.root, "none.json"), "skill": self.skill},
                        int(time.time() * 1000))
        self.assertIsNone(state["skillError"])
        ok = next(p for p in state["open"] if p["id"] == "app/ok")
        self.assertEqual([ok["stage"], ok["who"], ok["prompt"]], ["build", "dispatch", "按定稿开工"])
        self.assertEqual(ok["since"], 1797000000000)  # approval time
        nan = next(p for p in state["open"] if p["id"] == "app/nan")
        self.assertEqual([nan["stage"], nan["who"]], ["gate", "reviewer"])
        self.assertTrue(math.isnan(nan["since"]))
        self.assertIsNone(js.json_safe(nan)["since"])
        self.assertEqual(state["newDesign"]["start"], "开新设计：{{title}} {{want}}")
        self.assertEqual(state["newDesign"]["draw"], "画板：{{title}} {{want}}")
        self.assertIsNone(state["newDesign"]["model"])
        self.assertFalse(os.path.exists(os.path.join(self.skill, "main-ran")))


if __name__ == "__main__":
    unittest.main()
