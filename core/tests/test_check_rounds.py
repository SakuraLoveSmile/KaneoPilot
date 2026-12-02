"""The release page, merge gate, repair and rerun must observe the same checks."""
import pytest

from kanpilot import delivery_status, gh_client, pr_auto_merge, task_ai_check_failure, util


REPO = "owner/repo"


def check(run, job, conclusion):
    return {"__typename": "CheckRun", "workflowName": "Packages", "name": "test",
            "status": "COMPLETED" if conclusion else "IN_PROGRESS", "conclusion": conclusion,
            "detailsUrl": f"https://github.com/{REPO}/actions/runs/{run}/job/{job}"}


def job(job_id, attempt):
    return {"id": job_id, "run_id": 42, "run_attempt": attempt, "name": "test"}


def observe(monkeypatch, checks, jobs):
    pr = {"state": "OPEN", "number": 7, "url": f"https://github.com/{REPO}/pull/7",
          "headRefOid": "a" * 40, "baseRefName": "dev", "headRefName": "topic",
          "isCrossRepository": False, "isDraft": False, "mergeable": "MERGEABLE",
          "mergeStateStatus": "CLEAN", "reviewDecision": "", "statusCheckRollup": checks}
    reads = []

    def read(args, **kwargs):
        assert kwargs["read_only"] is True
        if args[:2] == ["pr", "view"]:
            return dict(pr)
        assert args[:2] == ["api", f"repos/{REPO}/actions/runs/42/jobs?filter=all&per_page=100&page=1"]
        reads.append(args[1])
        if jobs is None:
            raise gh_client.GhError("transient", "history unavailable")
        return {"jobs": jobs, "total_count": len(jobs)}

    monkeypatch.setattr(gh_client, "_run", read)
    return gh_client.pr_view(REPO, 7, merge_checks=True), reads


@pytest.mark.parametrize("latest,gate_state", [("SUCCESS", None), ("", "waiting_checks"), ("FAILURE", "blocked")])
def test_verified_attempts_share_current_job_across_consumers(monkeypatch, latest, gate_state):
    current = check(42, 11, latest)
    pr, reads = observe(monkeypatch, [current, check(42, 10, "FAILURE")], [job(11, 2), job(10, 1)])
    assert len(reads) == 1
    rows, _ = delivery_status._checks(pr, REPO)
    assert [(row["url"], row["superseded_runs"]) for row in rows] == [(current["detailsUrl"], 1)]
    gate = pr_auto_merge.eligibility(pr)
    assert (gate[0] if gate else None) == gate_state
    if latest == "FAILURE":
        assert [row["job_id"] for row in task_ai_check_failure._failing(pr, REPO)] == [11]
    else:
        with pytest.raises(util.KanpilotError, match="没有失败的检查"):
            task_ai_check_failure._failing(pr, REPO)


def test_independent_same_named_runs_remain_visible_and_actionable(monkeypatch):
    pr, reads = observe(monkeypatch, [check(42, 10, "FAILURE"), check(43, 11, "SUCCESS")], [])
    assert not reads
    rows, summary = delivery_status._checks(pr, REPO)
    assert summary["failed"] == summary["passed"] == 1
    assert [row["superseded_runs"] for row in rows] == [0, 0]
    assert pr_auto_merge.eligibility(pr)[0] == "blocked"
    assert [row["run_id"] for row in task_ai_check_failure._failing(pr, REPO)] == [42]


@pytest.mark.parametrize("history", [
    None, [], [job(11, 2)], [job(10, 1), job(11, 1)],
    [job(10, 1), job(11, 2), job(12, 3)], [job(10, 1), job(11, None)],
])
def test_ambiguous_or_incomplete_job_history_keeps_all_checks(monkeypatch, history):
    checks = [check(42, 10, "FAILURE"), check(42, 11, "SUCCESS")]
    pr, reads = observe(monkeypatch, checks, history)
    assert len(reads) == 1
    assert pr["statusCheckRollup"] == checks
    assert pr_auto_merge.eligibility(pr)[0] == "blocked"
