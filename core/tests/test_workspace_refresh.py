"""The engine's background refresh and the doctor row (protocol §5.35.6)."""

from __future__ import annotations

import json
import signal
import subprocess
import threading
import time
import unittest
from unittest import mock

from helpers import KanpilotTestCase  # noqa: E402
from kanpilot.engine import health, loop
from kanpilot.workspace import scan as workspace_scan


class RefreshCase(KanpilotTestCase):
    def setUp(self):
        super().setUp()
        (self.root / "design").mkdir()
        registry = self.root / "registry.json"
        registry.write_text('{"projects": []}', encoding="utf-8")
        self.links = self.root / "links.json"  # a real but empty workspace
        self.links.write_text(json.dumps({"designRoot": str(self.root / "design"), "registry": str(registry), "packages": {}}),
                              encoding="utf-8")

    def configure(self):
        self.call("set-workspace-config", {"links_file": str(self.links)})

    def view(self):
        return self.call("workspace-view")


class RefresherTest(RefreshCase):
    def setUp(self):
        super().setUp()
        self.now = 0.0
        self.logged = []

    def refresher(self, scan):
        made = workspace_scan.Refresher(self.db_path, log=self.logged.append, scan=scan, clock=lambda: self.now)
        self.addCleanup(made.stop)
        return made

    def finish(self, refresher):
        refresher._thread.join(20)
        self.assertFalse(refresher._thread.is_alive())

    def test_without_a_links_file_nothing_is_scanned(self):
        calls = []
        refresher = self.refresher(lambda *args, **kwargs: calls.append(args))
        self.assertTrue(refresher.poke())
        self.finish(refresher)
        self.assertEqual((calls, self.logged, self.view()["configured"]), ([], [], False))

    def test_one_round_a_minute_and_one_at_a_time(self):
        self.configure()
        release, started = threading.Event(), []

        def scan(config, now, on_start=None):
            started.append(now)
            release.wait(20)
            return {"version": 2, "scanned_at": now}, None

        refresher = self.refresher(scan)
        self.assertTrue(refresher.poke())
        self.now = 120  # due again, but the first round is still running
        self.assertFalse(refresher.poke())
        release.set()
        self.finish(refresher)
        self.assertTrue(refresher.poke())
        self.finish(refresher)
        self.now = 179.9
        self.assertFalse(refresher.poke())
        self.now = 180
        self.assertTrue(refresher.poke())
        self.finish(refresher)
        self.assertEqual(len(started), 3)
        self.assertEqual((self.view()["scanned_at"], self.logged), (started[-1], []))

    def test_a_failed_scan_is_stored_and_logged(self):
        self.configure()
        refresher = self.refresher(lambda config, now, on_start=None: (None, "links.json 读不出来"))
        refresher.poke()
        self.finish(refresher)
        self.assertEqual(self.view()["error"], "links.json 读不出来")
        self.assertEqual(self.logged, ["手动轨扫描失败：links.json 读不出来"])

    def test_an_exception_ends_in_the_log(self):
        self.configure()

        def scan(config, now, on_start=None):
            raise RuntimeError("boom")

        refresher = self.refresher(scan)
        refresher.poke()
        self.finish(refresher)
        self.assertEqual(self.logged, ["手动轨刷新出错：RuntimeError: boom"])
        self.assertIsNone(self.view()["error"])

    def test_a_result_for_a_replaced_links_file_is_dropped(self):
        self.configure()

        def scan(config, now, on_start=None):
            self.call("set-workspace-config", {"links_file": None})  # the user clears it while the scan runs
            return {"version": 2, "scanned_at": now}, None

        refresher = self.refresher(scan)
        refresher.poke()
        self.finish(refresher)
        self.configure()
        self.assertEqual((self.view()["snapshot"], self.logged), (None, []))

    def test_stop_kills_a_running_scan_with_its_children(self):
        self.configure()
        started, procs = threading.Event(), []

        def scan(config, now, on_start=None):
            proc = subprocess.Popen(["/bin/sh", "-c", "sleep 60 & wait"], start_new_session=True)
            procs.append(proc)
            on_start(proc)
            started.set()
            proc.wait()
            return None, "killed"

        refresher = self.refresher(scan)
        refresher.poke()
        self.assertTrue(started.wait(20))
        began = time.monotonic()
        refresher.stop()
        self.assertLess(time.monotonic() - began, 5)
        self.assertEqual(procs[0].returncode, -signal.SIGKILL)
        self.now = 600
        self.assertFalse(refresher.poke())
        self.assertEqual((self.view()["error"], self.logged), (None, []))  # a shutdown is not a failed scan


class EngineRefreshTest(RefreshCase):
    def test_live_engine_fills_the_snapshot(self):
        self.configure()
        logged = []

        def until_scanned(seconds):
            deadline = time.monotonic() + 30
            while self.view()["snapshot"] is None and time.monotonic() < deadline:
                time.sleep(0.05)

        loop.Reconciler(self.db_path, log=logged.append).run(instance_id="refresh-live", max_ticks=1, sleeper=until_scanned)
        view = self.view()
        self.assertEqual((view["stale"], view["error"], view["snapshot"]["projects"]), (False, None, []))
        self.assertEqual([line for line in logged if "手动轨" in line], [])

    def test_shadow_diagnostic_never_scans(self):
        self.configure()
        with mock.patch.object(workspace_scan, "Refresher") as refresher:
            loop.Reconciler(self.db_path, mode="shadow", force_mode=True).run(instance_id="refresh-shadow", max_ticks=1,
                                                                              sleeper=lambda seconds: None)
        refresher.assert_not_called()

    def test_a_hung_scan_never_holds_an_engine_turn(self):
        self.configure()
        release, sleeps = threading.Event(), []
        self.addCleanup(release.set)

        def hung(config, now, on_start=None):
            release.wait(60)
            return None, "hung"

        def sleeper(seconds):
            sleeps.append(seconds)
            if len(sleeps) == 3:
                release.set()

        began = time.monotonic()
        with mock.patch.object(workspace_scan, "run_scan", hung), \
                mock.patch("kanpilot.engine.health.renew_lease", wraps=health.renew_lease) as renew:
            result = loop.Reconciler(self.db_path).run(instance_id="refresh-hung", max_ticks=3, sleeper=sleeper)
        self.assertEqual((result["ticks"], result["failures"], renew.call_count, len(sleeps)), (3, 0, 3, 3))
        self.assertLess(time.monotonic() - began, 30)


class DoctorRowTest(RefreshCase):
    def row(self):
        return next(c for c in self.call("doctor")["checks"] if c["name"] == "workspace")

    def test_the_row_reports_the_stored_scan(self):
        self.assertEqual(self.row(), {"name": "workspace", "ok": True, "detail": "没配置手动轨工作区"})
        self.configure()
        row = self.row()
        self.assertTrue(row["ok"])
        self.assertTrue(row["detail"].startswith("还没扫描过；node "), row["detail"])
        self.assertIsNone(self.call("workspace-scan")["error"])
        row = self.row()
        self.assertTrue(row["ok"])
        self.assertRegex(row["detail"], r"^\d+ 秒前扫描；links\.json 里没写 skill；node ")
        self.links.write_text("{", encoding="utf-8")
        self.call("workspace-scan")
        row = self.row()
        self.assertFalse(row["ok"])
        self.assertTrue(row["detail"].startswith("最近一次扫描失败：links.json 不是有效的 JSON"), row["detail"])
        self.links.unlink()
        self.assertTrue(self.row()["detail"].startswith("links.json 不在了；"))

    def test_an_unreadable_skill_fails_the_row(self):
        config = json.loads(self.links.read_text(encoding="utf-8"))
        self.links.write_text(json.dumps({**config, "skill": str(self.root / "no-such-skill")}), encoding="utf-8")
        self.configure()
        self.assertIsNone(self.call("workspace-scan")["error"])  # the board stays readable without the skill
        row = self.row()
        self.assertFalse(row["ok"])
        self.assertTrue(row["detail"].startswith("技能读不了："), row["detail"])


if __name__ == "__main__":
    unittest.main()
