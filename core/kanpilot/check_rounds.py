"""Select the current GitHub Actions job only when its rerun identity is proven."""
import re
from collections import defaultdict

from . import gh_client, release_github


_JOB_URL = re.compile(
    r"https://github\.com/([A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+)/actions/runs/([1-9][0-9]{0,18})/job/([1-9][0-9]{0,18})")


def job_ids(url, repo):
    match = _JOB_URL.fullmatch(url) if isinstance(url, str) else None
    if match and match[1].casefold() == repo.casefold():
        return int(match[2]), int(match[3])
    return None, None


def _current_job(observed, history):
    """A partial rerun may leave other jobs on old attempts. Compare this job name only."""
    attempts = {}
    for job in history:
        attempt, job_id = job.get("run_attempt"), job.get("id")
        if (type(attempt) is not int or attempt < 1 or type(job_id) is not int
                or job_id < 1 or attempt in attempts):
            return None
        attempts[attempt] = job_id
    observed_ids = {job_id for _, job_id in observed}
    history_ids = set(attempts.values())
    if (len(observed_ids) != len(observed) or len(history_ids) != len(attempts)
            or not observed_ids <= history_ids):
        return None
    latest_id = attempts[max(attempts)]
    return next((index for index, job_id in observed if job_id == latest_id), None)


def current_checks(rollup, repo):
    """Keep independent, ambiguous and unverifiable checks as individual gate inputs."""
    groups = defaultdict(lambda: defaultdict(list))
    for index, check in enumerate(rollup):
        if not isinstance(check, dict) or check.get("__typename") != "CheckRun":
            continue
        run_id, job_id = job_ids(check.get("detailsUrl"), repo)
        name = check.get("name")
        if run_id and isinstance(name, str) and name:
            groups[run_id][name].append((index, job_id))

    superseded = set()
    counts = {}
    for run_id, names in groups.items():
        duplicates = {name: rows for name, rows in names.items() if len(rows) > 1}
        if not duplicates:
            continue
        try:
            jobs = release_github.all_run_jobs(repo, run_id)
        except gh_client.GhError:
            continue
        if any(not isinstance(job, dict) or job.get("run_id") != run_id
               or not isinstance(job.get("name"), str) for job in jobs):
            continue
        history = defaultdict(list)
        for job in jobs:
            history[job["name"]].append(job)
        for name, rows in duplicates.items():
            workflow = rollup[rows[0][0]].get("workflowName")
            if any(rollup[index].get("workflowName") != workflow for index, _ in rows):
                continue
            current = _current_job(rows, history[name])
            if current is not None:
                counts[current] = len(rows) - 1
                superseded.update(index for index, _ in rows if index != current)
    return [dict(check, superseded_runs=counts[i]) if i in counts else check
            for i, check in enumerate(rollup) if i not in superseded]
