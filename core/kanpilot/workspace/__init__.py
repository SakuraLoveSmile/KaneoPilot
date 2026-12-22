"""Manual-track workspace: read-only collection of hand-run development (protocol §5.35).

Separate from the automation engine: nothing here imports engine internals, creates
Kaneo tasks, schedules work, spends money or writes ``runtime_operations``. The only
state it writes is the ``workspace_snapshot`` setting (``workspace-scan``).
"""
