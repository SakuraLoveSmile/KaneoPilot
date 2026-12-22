"""Running a manual-track scan (protocol §5.35.3, §5.35.6).

``run_scan`` starts ``worker.py`` in its own process group, so a hung git or node call is
killed with it. ``workspace-scan`` calls it once; the engine's ``Refresher`` calls it every
60 seconds on a background thread. Nothing here imports the engine.
"""

from __future__ import annotations

import json
import os
import signal
import subprocess
import sys
import threading
import time
from pathlib import Path
from typing import Any, Callable, Dict, Optional, Tuple

from .. import db, util
from . import state

SCAN_TIMEOUT_SECONDS = 60
REFRESH_SECONDS = 60
_CORE = Path(__file__).resolve().parent.parent.parent


def _kill_group(proc: subprocess.Popen) -> None:
    try:
        os.killpg(proc.pid, signal.SIGKILL)
    except (ProcessLookupError, PermissionError):
        proc.kill()


def run_scan(config: Dict[str, Any], now: int, timeout: float = SCAN_TIMEOUT_SECONDS,
             on_start: Optional[Callable[[subprocess.Popen], None]] = None) -> Tuple[Optional[Dict[str, Any]], Optional[str]]:
    """One scan in a child process: ``(snapshot, None)`` or ``(None, reason)``."""
    request = json.dumps({"links_file": config["links_file"], "node_path": config["node_path"],
                          "visible": config["visible"], "now": now}, ensure_ascii=False).encode("utf-8")
    env = dict(os.environ)
    env["PYTHONPATH"] = str(_CORE) + (os.pathsep + env["PYTHONPATH"] if env.get("PYTHONPATH") else "")
    try:
        proc = subprocess.Popen([sys.executable, "-m", "kanpilot.workspace.worker"], stdin=subprocess.PIPE,
                                stdout=subprocess.PIPE, stderr=subprocess.PIPE, cwd=str(_CORE), env=env,
                                start_new_session=True)
    except OSError as exc:
        return None, f"扫描进程起不来：{exc.strerror or exc}"
    if on_start is not None:
        on_start(proc)
    try:
        out, err = proc.communicate(request, timeout=timeout)
    except subprocess.TimeoutExpired:
        _kill_group(proc)
        proc.communicate()
        return None, f"扫描超过 {int(timeout)} 秒，已中止"
    try:
        answer = json.loads(out.decode("utf-8"))
    except ValueError:
        tail = err.decode("utf-8", errors="replace").strip().splitlines()
        return None, f"扫描进程异常退出（{proc.returncode}）" + (f"：{tail[-1]}" if tail else "")
    if isinstance(answer, dict) and isinstance(answer.get("snapshot"), dict):
        return answer["snapshot"], None
    reason = answer.get("error") if isinstance(answer, dict) else None
    return None, str(reason) if reason else "扫描没有返回结果"


class Refresher:
    """The engine's background scan: at most one at a time, every 60 seconds, never in the way.

    ``poke`` is called once per engine turn and returns at once. The scan runs on a thread with
    its own database connection; every failure ends in the log or in the snapshot's ``error``,
    none reaches the reconciler. Without a ``links_file`` each round is a single settings read.
    """

    def __init__(self, db_path, *, interval: float = REFRESH_SECONDS, log: Optional[Callable[[str], None]] = None,
                 scan: Optional[Callable[..., Tuple[Optional[Dict[str, Any]], Optional[str]]]] = None,
                 clock: Callable[[], float] = time.monotonic):
        self._db_path = db_path
        self._interval = interval
        self._log = log or (lambda message: None)
        self._scan = scan or run_scan
        self._clock = clock
        self._last: Optional[float] = None
        self._thread: Optional[threading.Thread] = None
        self._child: Optional[subprocess.Popen] = None
        self._stopped = False

    def poke(self) -> bool:
        """Start a round when one is due and none is running; True when it started."""
        now = self._clock()
        if (self._stopped or (self._thread is not None and self._thread.is_alive())
                or (self._last is not None and now - self._last < self._interval)):
            return False
        self._last = now
        self._thread = threading.Thread(target=self._round, name="workspace-scan", daemon=True)
        try:
            self._thread.start()
        except RuntimeError as exc:  # no thread to spare: the engine turn matters more
            self._thread = None
            self._log(f"手动轨刷新没起来：{exc}")
            return False
        return True

    def stop(self, timeout: float = 5.0) -> None:
        """Engine shutdown: end a running scan together with its git and node children."""
        self._stopped = True
        child = self._child
        if child is not None and child.poll() is None:
            _kill_group(child)
        if self._thread is not None:
            self._thread.join(timeout)

    def _started(self, proc: subprocess.Popen) -> None:
        self._child = proc
        if self._stopped:  # stop() came between the check and the start
            _kill_group(proc)

    def _round(self) -> None:
        try:
            config = self._with_conn(state.config_for)
            if config["links_file"] is None or self._stopped:
                return
            now = int(time.time() * 1000)
            snapshot, error = self._scan(config, now, on_start=self._started)
            self._child = None
            if self._stopped:
                return
            self._with_conn(lambda conn: state.store(conn, snapshot, error, now, config["links_file"]))
            if error:
                self._log("手动轨扫描失败：" + util.redact(error))
        except Exception as exc:  # noqa: BLE001 - the manual board never takes the engine down
            self._log("手动轨刷新出错：" + util.redact(f"{type(exc).__name__}: {exc}"))

    def _with_conn(self, fn):
        conn = db.connect(self._db_path)
        try:
            return fn(conn)
        finally:
            conn.close()
