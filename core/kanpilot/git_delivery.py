"""Bounded Git operations for task delivery; never mutate the primary checkout."""

from __future__ import annotations

import fnmatch
import hashlib
import json
import os
import re
import stat
import subprocess
import tempfile
import time
from collections import OrderedDict
from pathlib import Path, PurePosixPath
from urllib.parse import urlsplit

from . import branch_naming, constants, util


class GitDeliveryError(Exception):
    def __init__(self, code, message, *, files=None):
        self.code = code
        self.message = _redact(message)
        self.files = files
        super().__init__(self.message)


def _redact(message):
    # Git errors may echo a credential-bearing origin URL. Do not expose URLs.
    value = re.sub(r"(?:https?|ssh)://[^\s'\"]+", "[远端仓库]", str(message))
    value = re.sub(r"(?i)((?:token|password|api[_-]?key|secret)\s*[=:]\s*)[^\s'\"]+",
                   r"\1«redacted»", value)
    return util.redact(value)


def git_env() -> dict:
    return dict(os.environ, GIT_TERMINAL_PROMPT="0", LC_ALL="C")


def _git(args, cwd, timeout, *, env=None, input=None):
    try:
        result = subprocess.run(["git", "-C", str(cwd), *args],
                                capture_output=True, timeout=timeout, env=env if env is not None else git_env(), input=input)
    except (OSError, subprocess.SubprocessError) as exc:
        raise GitDeliveryError("delivery_commit_failed", "Git 操作失败：" + str(exc)) from exc
    if result.returncode:
        detail = _redact(result.stderr.decode("utf-8", "replace")).encode("utf-8")[-2048:].decode("utf-8", "replace")
        raise GitDeliveryError("delivery_commit_failed", "Git 操作失败：" + detail)
    return result


def _value(args, cwd, timeout=10):
    return _git(args, cwd, timeout).stdout.decode("utf-8", "surrogateescape").strip()


def _recode(exc, code, message):
    return GitDeliveryError(code, message + "：" + exc.message)


def _local_probe(args, *, timeout, label, **kwargs):
    """Read local transport configuration without turning uncertainty into absence."""
    if timeout <= 0:
        raise GitDeliveryError("git_probe_timeout", label + "超时，暂时无法确认仓库")
    try:
        return subprocess.run(args, timeout=timeout, **kwargs)
    except subprocess.TimeoutExpired as exc:
        raise GitDeliveryError("git_probe_timeout", label + "超时，暂时无法确认仓库") from exc
    except FileNotFoundError as exc:
        raise GitDeliveryError("git_unavailable", label + "所需的本机程序不可用") from exc
    except (OSError, subprocess.SubprocessError) as exc:
        # These exceptions can contain the complete command, origin URL or
        # private SSH configuration. Persist only the failing probe stage.
        raise GitDeliveryError("git_probe_failed", label + "失败，暂时无法确认仓库") from exc


def _probe_git(args, cwd, *, label="Git 远端探测", missing_origin=False):
    from .automation_policy import git_probe_timeout
    result = _local_probe(["git", "-C", str(cwd), *args], timeout=git_probe_timeout(),
                          label=label, capture_output=True, env=git_env())
    if result.returncode:
        if missing_origin and b"No such remote 'origin'" in result.stderr:
            raise GitDeliveryError("origin_missing", "仓库未配置 origin 远端")
        raise GitDeliveryError("git_probe_failed", label + "失败，请检查本机 Git 配置")
    return result


def _probe_value(args, cwd, *, label="Git 远端探测", missing_origin=False):
    return _probe_git(args, cwd, label=label, missing_origin=missing_origin).stdout.decode(
        "utf-8", "surrogateescape").strip()


def _github_ssh_alias(host, port, cwd, *, strict=False):
    """Expand local OpenSSH configuration; never connect or replace the URL."""
    if (not re.fullmatch(r"[A-Za-z0-9_][A-Za-z0-9_.-]*", host)
            or port not in (None, 22, 443)
            or "GIT_SSH" in os.environ or "GIT_SSH_COMMAND" in os.environ):
        return False
    from .automation_policy import git_probe_timeout
    deadline = time.monotonic() + git_probe_timeout()
    try:
        variant = os.environ.get("GIT_SSH_VARIANT")
        if cwd is not None:
            transport = _local_probe(["git", "-C", str(cwd), "config", "--null", "--get-regexp",
                                      r"^(core\.sshcommand|ssh\.variant)$"],
                                     capture_output=True, timeout=deadline - time.monotonic(),
                                     label="Git SSH 配置探测", env=git_env())
            if transport.returncode not in (0, 1):
                raise GitDeliveryError("git_probe_failed", "Git SSH 配置探测失败，请检查本机 Git 配置")
            config_variant = None
            for entry in transport.stdout.split(b"\0"):
                key, _, value = entry.partition(b"\n")
                if key == b"core.sshcommand":
                    # Do not execute a repository's alternate SSH command.
                    return False
                if key == b"ssh.variant":
                    config_variant = value.decode("utf-8", "replace")
            if variant is None:
                variant = config_variant
        if variant not in (None, "auto", "ssh"):
            return False
        args = ["ssh", "-G", "-oCanonicalizeHostname=no", "-l", "git"]
        if port is not None:
            args += ["-p", str(port)]
        result = _local_probe([*args, host], cwd=cwd, capture_output=True,
                              text=True, errors="replace", timeout=deadline - time.monotonic(),
                              label="SSH 别名配置探测")
        if result.returncode:
            raise GitDeliveryError("git_probe_failed", "SSH 别名配置探测失败，请检查本机 SSH 配置")
    except GitDeliveryError:
        if strict:
            raise
        return False
    fields = {}
    for line in result.stdout.splitlines():
        key, _, value = line.partition(" ")
        if key in ("hostname", "user", "port"):
            if key in fields:
                return False
            fields[key] = value.strip()
    return (fields.get("hostname", "").lower() in ("github.com", "ssh.github.com")
            and fields.get("user") == "git" and fields.get("port") in ("22", "443"))


def github_repository(url: str, *, cwd=None, strict=False) -> Optional[str]:
    """Parse GitHub origins, resolving SSH host aliases in their repository."""
    if not isinstance(url, str):
        return None
    url = url.strip()
    scp = re.fullmatch(r"git@([^:]+):([^/]+/[^/]+)", url, re.I)
    alias_host = None
    alias_port = None
    if scp:
        host, name = scp.groups()
        if host.lower() != "github.com":
            if not url.startswith("git@"):
                return None
            alias_host = host
    else:
        try:
            parts = urlsplit(url)
            hostname = parts.hostname
            port = parts.port  # Reject malformed ports before accepting an origin.
        except ValueError:
            return None
        if parts.scheme not in ("https", "ssh") or parts.query or parts.fragment:
            return None
        if hostname != "github.com":
            if parts.scheme != "ssh" or parts.username != "git" or parts.password is not None:
                return None
            alias_host, alias_port = hostname, port
            if not alias_host:
                return None
        name = parts.path[1:] if parts.path.startswith("/") else parts.path
    name = name[:-4] if name.endswith(".git") else name
    if not re.fullmatch(r"[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+", name):
        return None
    if alias_host is not None:
        # urlsplit strips embedded tabs/newlines; validate the original alias
        # URL as well so normalization cannot hide an invalid SSH address.
        if re.search(r"\s|[\x00-\x1f\x7f]", url) or not _github_ssh_alias(alias_host, alias_port, cwd, strict=strict):
            return None
    return name


def origin_github_repo(repo: str) -> Optional[str]:
    try:
        return github_repository(_value(["remote", "get-url", "origin"], repo), cwd=repo)
    except GitDeliveryError:
        return None


def require_github_origin(repo: str, *, check_push=False) -> str:
    """Strict local-only origin check for automation boundaries.

    Unlike the legacy Optional API, transient probe failures retain their
    error category so callers can retry the same stage without rerunning work.
    """
    url = _probe_value(["remote", "get-url", "origin"], repo, missing_origin=True)
    slug = github_repository(url, cwd=repo, strict=True)
    if not slug:
        raise GitDeliveryError("origin_not_github", "origin 不是可核验的 GitHub 仓库，请检查远端或 SSH 配置")
    if check_push:
        _push_target(repo, slug)
    return slug


def _push_target(worktree, expected_repo):
    targets = _probe_value(["remote", "get-url", "--push", "--all", "origin"], worktree,
                           label="Git 推送目标探测", missing_origin=True).splitlines()
    if (len(targets) != 1 or not expected_repo
            or (github_repository(targets[0], cwd=worktree, strict=True) or "").lower() != expected_repo.lower()):
        raise GitDeliveryError("branch_diverged", "origin 推送目标必须是已核验的单一 GitHub 仓库")
    target = targets[0]
    # A resolved URL passed explicitly to push is subject to rewriting again.
    # Refuse unstable rewrite chains without removing authentication or hooks.
    resolved = _probe_value(["ls-remote", "--get-url", target], worktree, label="Git URL 改写探测")
    push_rewrites = []
    for entry in _probe_git(["config", "--null", "--list"], worktree,
                            label="Git 推送配置探测").stdout.split(b"\0"):
        key, _, value = entry.partition(b"\n")
        name, prefix = os.fsdecode(key), os.fsdecode(value)
        if name.startswith("url.") and name.endswith(".pushinsteadof") and target.startswith(prefix):
            push_rewrites.append((prefix, name[4:-len(".pushinsteadof")]))
    push_resolved = target
    if push_rewrites:
        prefix, replacement = max(push_rewrites, key=lambda rule: len(rule[0]))
        push_resolved = replacement + target[len(prefix):]
    if resolved != target or push_resolved != target:
        raise GitDeliveryError("branch_diverged", "推送目标存在重复 URL 改写，未推送")
    return target


def origin_branch_info(repo, preferred=None, *, timeout=None):
    """Local remote refs only. Unknown probe results remain None, never absent."""
    from .automation_policy import git_probe_timeout
    try:
        raw = _value(["for-each-ref", "--format=%(refname)%00%(symref)", "refs/remotes/origin/"],
                     repo, timeout if timeout is not None else git_probe_timeout())
        refs = {}
        for line in raw.splitlines():
            name, _, target = line.partition("\0")
            refs[name] = target
        target = refs.get("refs/remotes/origin/HEAD")
        default = target[len("refs/remotes/origin/"):] if target and target.startswith("refs/remotes/origin/") and target in refs else None
        exists = ("refs/remotes/origin/" + preferred in refs) if preferred else None
        return default, exists
    except GitDeliveryError:
        return None, None


def missing_base_message(base, default):
    return "origin 上不存在分支 " + base + ("（默认分支 " + default + "）" if default else "")


def resolve_base(repo: str, preferred: Optional[str]) -> tuple:
    try:
        default, exists = origin_branch_info(repo, preferred)
        base = preferred or default
        if not base or base.startswith("-"):
            raise GitDeliveryError("delivery_base_unknown", "无法确定 origin 默认交付目标分支")
        if preferred and exists is False:
            raise GitDeliveryError("delivery_base_unknown", missing_base_message(base, default))
        sha = _value(["rev-parse", "--verify", "refs/remotes/origin/" + base + "^{commit}"], repo)
        return base, sha
    except GitDeliveryError as exc:
        if exc.code == "delivery_base_unknown":
            raise
        raise _recode(exc, "delivery_base_unknown", "无法确定交付目标分支") from exc


class PlanBaseChoiceRequired(GitDeliveryError):
    def __init__(self, message, branch, local_sha, remote_sha):
        super().__init__("plan_base_choice_required", message)
        self.candidates = {"branch": branch, "local_sha": local_sha, "remote_sha": remote_sha}


def _ref_commit(repo, ref):
    rows = _value(["for-each-ref", "--format=%(refname) %(objectname)", ref], repo)
    return next((sha for name, sha in (line.split() for line in rows.splitlines()) if name == ref), None)


def _choose_base(prompt, choice):
    if choice is None:
        raise prompt
    current = prompt.candidates
    source = choice.get("source") if isinstance(choice, dict) else None
    if (source not in ("local", "remote") or not current[source + "_sha"]
            or choice != dict(current, source=source)):
        raise PlanBaseChoiceRequired("候选提交已变化，请按当前版本重新选择。 " + prompt.message,
                                     current["branch"], current["local_sha"], current["remote_sha"])
    return current["branch"], current[source + "_sha"]


def _plan_base(repo, preferred, *, task_branch=None, choice=None, reviewed=False):
    """Read the live target and freeze its fetched commit without updating any local heads."""
    if preferred:
        try:
            valid = _value(["check-ref-format", "--branch", preferred], repo)
        except GitDeliveryError as exc:
            raise GitDeliveryError("delivery_base_unknown", "目标分支名称无效") from exc
        if valid != preferred:
            raise GitDeliveryError("delivery_base_unknown", "请使用明确的目标分支名称")
    refs = ["HEAD"]
    if preferred:
        refs.append("refs/heads/" + preferred)
    if task_branch:
        refs.append("refs/heads/" + task_branch)
    base = preferred
    try:
        listing = _value(["ls-remote", "--symref", "origin", *refs], repo, 20)
        advertised = {}
        default = None
        for line in listing.splitlines():
            value, _, ref = line.partition("\t")
            if ref == "HEAD" and value.startswith("ref: refs/heads/"):
                default = value[len("ref: refs/heads/"):]
            else:
                advertised[ref] = value
        base = preferred or default
        if not base or (preferred and "refs/heads/" + preferred not in advertised):
            raise GitDeliveryError("delivery_base_unknown", missing_base_message(preferred, default)
                                   if preferred else "无法确定 origin 默认交付分支，请配置目标分支")
        if task_branch and "refs/heads/" + task_branch in advertised:
            raise GitDeliveryError("branch_exists", "origin 上已有本任务同名分支，不能收养")
        # Fetch the advertised object, with no destination or configured refmap.
        # Even a custom fetch refspec cannot move a local branch or index.
        remote = advertised.get("refs/heads/" + base) if preferred else advertised.get("HEAD")
        if not remote or not re.fullmatch(r"[0-9a-f]{40,64}", remote):
            raise GitDeliveryError("delivery_base_unknown", "远端目标分支没有有效提交")
        _git(["-c", "remote.origin.followRemoteHEAD=never", "fetch", "--no-prune", "--no-prune-tags", "--no-tags",
              "--no-recurse-submodules", "--no-write-fetch-head", "--refmap=", "origin", remote], repo, 60)
    except GitDeliveryError as exc:
        if exc.code != "delivery_commit_failed":
            raise
        base = base or origin_branch_info(repo)[0]
        if not base:
            raise GitDeliveryError("git_transient", "无法同步或确定 origin 的默认分支，请恢复连接或配置交付目标分支后重试") from exc
        local = _ref_commit(repo, "refs/heads/" + base)
        if reviewed or not local:
            raise _recode(exc, "git_transient", "无法同步规划目标分支，请恢复连接后重试") from exc
        return _choose_base(PlanBaseChoiceRequired(
            f"远端同步未完成。可重试同步，或使用本地 {base} 的已提交版本开始规划。",
            base, local, None), choice)
    remote = _value(["rev-parse", "--verify", remote + "^{commit}"], repo)
    local = _ref_commit(repo, "refs/heads/" + base)
    if local and local != remote and not reviewed:
        ancestor = _local_probe(["git", "-C", str(repo), "--no-replace-objects", "merge-base", local, remote],
                                timeout=10, label="规划基线核对", capture_output=True, env=git_env())
        if ancestor.returncode not in (0, 1):
            raise GitDeliveryError("git_probe_failed", "无法核对本地与远端提交历史")
        if ancestor.returncode == 0 and ancestor.stdout.decode().strip() != local:
            return _choose_base(PlanBaseChoiceRequired(
                f"本地 {base} 有 origin/{base} 中没有的提交，请选择本次规划使用的版本。",
                base, local, remote), choice)
        if ancestor.returncode == 1 and _value(["rev-parse", "--is-shallow-repository"], repo) == "true":
            raise GitDeliveryError("worktree_invalid", "浅克隆历史不足，请补全历史后重新规划")
    if choice is not None:
        raise GitDeliveryError("conflict", "规划基线已变化，请重新开始规划以使用最新远端版本")
    return base, remote


def manual_workspace_base(repo, release_policy, *, task_branch=None, choice=None, managed=False):
    if managed or (release_policy.get("release") or {}).get("enabled"):
        return _plan_base(repo, release_policy.get("delivery_base"), task_branch=task_branch, choice=choice)
    if choice is not None:
        raise GitDeliveryError("conflict", "项目交付策略已变化，请重新开始规划")
    return (_value(["rev-parse", "--abbrev-ref", "HEAD"], repo),
            _value(["rev-parse", "--verify", "HEAD^{commit}"], repo))


def _task_id(task_id):
    if not isinstance(task_id, str) or not re.fullmatch(r"[a-z0-9]{8,64}", task_id):
        raise GitDeliveryError("worktree_invalid", "任务标识必须为 8 至 64 位小写字母或数字")


def prepare_branch_worktree(repo, task_id, *, base_branch, worktrees_root, initial_head_sha=None, branch=None) -> dict:
    _task_id(task_id)
    branch = branch or branch_naming.new_branch(task_id)
    if not branch_naming.matches(branch, task_id):
        raise GitDeliveryError("worktree_invalid", "分支与任务编号不符")
    base, sha = _plan_base(repo, base_branch, task_branch=branch, reviewed=initial_head_sha is not None)
    head = sha
    if initial_head_sha is not None:
        if not isinstance(initial_head_sha, str) or not re.fullmatch(r"[0-9a-f]{40,64}", initial_head_sha):
            raise GitDeliveryError("worktree_invalid", "修复基线提交标识无效")
        head = _value(["rev-parse", "--verify", initial_head_sha + "^{commit}"], repo)
        if head != initial_head_sha:
            raise GitDeliveryError("worktree_invalid", "修复基线提交不精确")
    path = Path(worktrees_root).expanduser() / task_id / "run"
    refs = set(_value(["for-each-ref", "--format=%(refname)", "refs/heads/" + branch], repo).splitlines())
    if "refs/heads/" + branch in refs:
        listing = _value(["worktree", "list", "--porcelain"], repo)
        registered = any(dict(line.split(" ", 1) for line in block.splitlines() if " " in line).get("worktree") == str(path)
                         and "branch refs/heads/" + branch in block.splitlines()
                         for block in listing.strip().split("\n\n"))
        if not registered or path.is_symlink():
            raise GitDeliveryError("branch_exists", "本任务分支没有在预期路径登记工作树，未自动收养")
        if not path.is_dir():
            raise GitDeliveryError("branch_exists", "本任务分支的工作树目录缺失，未自动收养")
        try:
            if (_common_dir(path) != _common_dir(repo)
                    or Path(_value(["rev-parse", "--show-toplevel"], path)).resolve() != path.resolve()
                    or _value(["symbolic-ref", "--short", "HEAD"], path) != branch):
                raise GitDeliveryError("branch_exists", "预期工作树归属或分支不符，不能收养")
            own_commits = int(_value(["rev-list", "--count", head + "..refs/heads/" + branch], repo))
            if own_commits:
                raise GitDeliveryError("branch_exists", "本任务分支有 " + str(own_commits) + " 个目标分支之外的自有提交，未自动收养")
            if _git(["status", "--porcelain=v1", "-z", "--untracked-files=all", "--ignored"], path, 10).stdout:
                raise GitDeliveryError("branch_exists", "本地分支工作树含未提交或未跟踪文件，不能收养")
            _git(["merge", "--ff-only", "--no-overwrite-ignore", head], path, 60)
        except GitDeliveryError as exc:
            if exc.code == "branch_exists":
                raise
            raise _recode(exc, "branch_exists", "本地分支无法安全快进，未收养") from exc
        return {"branch": branch, "worktree_path": str(path), "base_branch": base,
                "base_sha": sha, "head_sha": head, "adopted": True}
    if os.path.lexists(path):
        raise GitDeliveryError("branch_exists", "本任务工作树路径已存在，未创建工作树")
    try:
        path.parent.mkdir(parents=True, exist_ok=True)
        _git(["worktree", "add", "-b", branch, str(path), head], repo, 60)
    except (GitDeliveryError, OSError) as exc:
        raise GitDeliveryError("git_transient", "创建任务工作树失败：" + str(exc)) from exc
    return {"branch": branch, "worktree_path": str(path), "base_branch": base,
            "base_sha": sha, "head_sha": head}


def _local_task_id(task_id):
    if not isinstance(task_id, str) or not re.fullmatch(r"[a-zA-Z0-9][a-zA-Z0-9_-]{0,127}", task_id):
        raise GitDeliveryError("worktree_invalid", "任务标识不适合创建工作树")


def prepare_local_branch_worktree(repo, task_id, *, worktrees_root, base_sha=None, base_branch=None,
                                  mode="manual", initial_head_sha=None, branch=None) -> dict:
    """Freeze committed local HEAD without fetching or copying primary changes."""
    _local_task_id(task_id)
    try:
        if base_sha is not None and not re.fullmatch(r"[0-9a-f]{40,64}", base_sha):
            raise GitDeliveryError("worktree_invalid", "修复基线提交标识无效")
        sha = _value(["rev-parse", "--verify", (base_sha or "HEAD") + "^{commit}"], repo)
        head = _value(["rev-parse", "--verify", initial_head_sha + "^{commit}"], repo) if initial_head_sha else sha
        base = base_branch or _value(["rev-parse", "--abbrev-ref", "HEAD"], repo)
        branch = branch or branch_naming.new_branch(task_id)
        if not branch_naming.matches(branch, task_id):
            raise GitDeliveryError("worktree_invalid", "分支与任务编号不符")
        path = Path(worktrees_root).expanduser().resolve() / task_id / "run"
        _git(["check-ref-format", "--branch", branch], repo, 10)
        refs = _value(["for-each-ref", "--format=%(refname)",
                       "refs/heads/" + branch, "refs/remotes/origin/" + branch], repo)
        if refs or os.path.lexists(path):
            raise GitDeliveryError("branch_exists", "任务分支或工作树路径已存在，未覆盖现有成果")
        path.parent.mkdir(parents=True, exist_ok=True)
        _git(["worktree", "add", "-b", branch, str(path), head], repo, 60)
    except GitDeliveryError as exc:
        raise _recode(exc, "worktree_invalid", "创建本地任务工作树失败") from exc
    except OSError as exc:
        raise GitDeliveryError("worktree_invalid", "创建本地任务工作树失败：" + str(exc)) from exc
    return {"mode": mode, "workspace_version": 1, "branch": branch,
            "worktree_path": str(path), "base_branch": base,
            "base_sha": sha, "head_sha": head}


def _common_dir(repo):
    value = Path(_value(["rev-parse", "--git-common-dir"], repo))
    return (value if value.is_absolute() else Path(repo) / value).resolve()


def verify_branch_worktree(delivery: dict, *, require_clean: bool,
                           expected_head: Optional[str], pending_document=None) -> None:
    try:
        path = Path(delivery.get("worktree_path") or "").expanduser()
        if not delivery.get("worktree_path") or not path.is_dir():
            raise GitDeliveryError("worktree_invalid", "任务工作树不存在")
        # Callers with a task record supply repository. Otherwise discover the
        # primary checkout from Git's worktree registry (delivery's frozen shape
        # intentionally contains no repository field).
        repo = delivery.get("repository")
        if not repo:
            listing = _value(["worktree", "list", "--porcelain"], path)
            repo = listing.splitlines()[0].removeprefix("worktree ")
        if (path.resolve() == Path(repo).expanduser().resolve()
                or _common_dir(path) != _common_dir(repo)
                or Path(_value(["rev-parse", "--show-toplevel"], path)).resolve() != path.resolve()
                or _value(["symbolic-ref", "--short", "HEAD"], path) != delivery.get("branch")):
            raise GitDeliveryError("worktree_invalid", "任务工作树归属或分支不符")
        if expected_head and _value(["rev-parse", "HEAD"], path) != expected_head:
            raise GitDeliveryError("worktree_invalid", "任务工作树 HEAD 与登记不符")
        if require_clean:
            # 构建产物不算「未提交改动」：执行器跑 verify 必然生成它们，而
            # commit_worktree 只提交交付路径，产物留在工作树。若这里不放行，
            # 每次提交后的干净核验都会把产物误判成残留改动。
            leftover = [c for c in effective_worktree_changes(str(path))
                        if not is_build_artifact(c["path"])
                        and not (c["status"] == "??" and c["path"] == pending_document)]
            if leftover:
                raise GitDeliveryError("worktree_invalid", "任务工作树有未提交改动")
    except (GitDeliveryError, OSError, IndexError) as exc:
        raise GitDeliveryError("worktree_invalid", "工作树核验失败：" + str(exc)) from exc


def _merge_marker(path, name):
    marker = Path(_value(["rev-parse", "--git-path", name], path))
    marker = marker if marker.is_absolute() else Path(path) / marker
    if not marker.exists():
        return None
    if marker.is_symlink() or not marker.is_file():
        raise GitDeliveryError("worktree_invalid", "合并状态文件身份不可确认")
    return marker.read_text(encoding="ascii").strip()


def verify_conflict_merge(delivery, target_base_sha):
    """Recognize only this exact unfinished, two-parent merge; never repair it."""
    verify_branch_worktree(delivery, require_clean=False, expected_head=delivery["head_sha"])
    path = delivery["worktree_path"]
    if (_merge_marker(path, "MERGE_HEAD") != target_base_sha
            or _merge_marker(path, "ORIG_HEAD") != delivery["head_sha"]):
        raise GitDeliveryError("worktree_invalid", "现有合并不属于本次冻结提交，保留工作树等待处理")
    return Path(path)


def verify_conflict_remote(delivery, *, expected_repo, target_base_sha):
    """Read exact remote branch tips, without changing any local ref or tree."""
    path = delivery["worktree_path"]
    if origin_github_repo(path) != expected_repo:
        raise GitDeliveryError("branch_diverged", "origin 仓库与已冻结 GitHub 仓库不符")
    names = ["refs/heads/" + delivery["branch"], "refs/heads/" + delivery["base_branch"]]
    for name in names:
        _git(["check-ref-format", name], path, 10)
    raw = _value(["ls-remote", "--heads", "origin", *names], path, 60)
    refs = {}
    for line in raw.splitlines():
        sha, separator, name = line.partition("\t")
        if not separator or name in refs:
            raise GitDeliveryError("branch_diverged", "远端分支身份不可确认")
        refs[name] = sha
    if refs != dict(zip(names, [delivery["head_sha"], target_base_sha])):
        raise GitDeliveryError("branch_diverged", "PR 来源或目标分支已经变化，请重新核验")


def prepare_conflict_merge(delivery, *, expected_repo, target_base_sha, resume=False):
    """Caller must persist an operation intent before invoking this mutator."""
    verify_conflict_remote(delivery, expected_repo=expected_repo, target_base_sha=target_base_sha)
    path = delivery["worktree_path"]
    if resume:
        return verify_conflict_merge(delivery, target_base_sha)
    verify_branch_worktree(delivery, require_clean=True, expected_head=delivery["head_sha"])
    if _merge_marker(path, "MERGE_HEAD") is not None:
        raise GitDeliveryError("worktree_invalid", "工作树已有未归属的合并，未覆盖")
    # Fetch explicit heads only. No destination ref, checkout, reset, or cleanup.
    _git(["fetch", "--no-tags", "origin", "refs/heads/" + delivery["branch"],
          "refs/heads/" + delivery["base_branch"]], path, 60)
    verify_conflict_remote(delivery, expected_repo=expected_repo, target_base_sha=target_base_sha)
    verify_branch_worktree(delivery, require_clean=True, expected_head=delivery["head_sha"])
    if _merge_marker(path, "MERGE_HEAD") is not None:
        raise GitDeliveryError("worktree_invalid", "准备期间工作树合并状态已变化，未覆盖")
    try:
        result = subprocess.run(["git", "-C", str(path), "merge", "--no-commit", "--no-ff", "--no-overwrite-ignore", target_base_sha],
                                capture_output=True, timeout=120, env=git_env())
    except (OSError, subprocess.SubprocessError) as exc:
        raise GitDeliveryError("worktree_invalid", "合并准备结果未知，保留现场等待核对") from exc
    if result.returncode not in (0, 1):
        raise GitDeliveryError("worktree_invalid", "合并准备失败，保留现场：" + _redact(result.stderr.decode("utf-8", "replace"))[-1024:])
    return verify_conflict_merge(delivery, target_base_sha)


def prepare_snapshot_worktree(repo, task_id, *, sha, purpose, worktrees_root, conn=None, holder_id=None) -> str:
    _local_task_id(task_id)
    if purpose not in ("review", "plan") or not re.fullmatch(r"[0-9a-f]{40,64}", sha or ""):
        raise GitDeliveryError("worktree_invalid", "快照类型或提交标识无效")
    if conn is not None:
        from . import worktree_pool
        lease = worktree_pool.acquire(conn, repo, stage=purpose, holder_id=holder_id, sha=sha,
                                      task_id=task_id, worktrees_root=worktrees_root)
        if lease["state"] == "waiting":
            raise util.KanpilotError("worktree_pool_waiting", "仓库槽位已满")
        return lease["path"]
    path = Path(worktrees_root).expanduser() / task_id / (purpose + "-" + sha[:12])
    try:
        if os.path.lexists(path):
            if (not path.is_dir() or _common_dir(path) != _common_dir(repo)
                    or Path(_value(["rev-parse", "--show-toplevel"], path)).resolve() != path.resolve()
                    or _value(["rev-parse", "HEAD"], path) != sha
                    or _snapshot_has_disallowed_changes(path, purpose)):
                raise GitDeliveryError("worktree_invalid", "已有快照工作树与登记不符")
            if _value(["rev-parse", "--abbrev-ref", "HEAD"], path) != "HEAD":
                raise GitDeliveryError("worktree_invalid", "快照工作树不是 detached HEAD")
        else:
            raise GitDeliveryError("worktree_invalid", "新快照必须经核心槽位租约创建")
    except (GitDeliveryError, OSError) as exc:
        raise GitDeliveryError("worktree_invalid", "创建或核验快照失败：" + str(exc)) from exc
    return str(path)


def _snapshot_has_disallowed_changes(path, purpose):
    if purpose != "plan":
        return bool(_git(["status", "--porcelain=v1", "-z", "--untracked-files=all"], path, 10).stdout)
    material_name = ".kaneopilot-plan-material"
    for change in worktree_changes(str(path)):
        parts = Path(change["path"]).parts
        material = len(parts) >= 2 and parts[0] == material_name
        plus_plan = (len(parts) == 3 and parts[:2] == (".pi", "plan")
                     and Path(parts[2]).suffix == ".md")
        if (change["status"] != "??" or ".." in parts
                or not (material or plus_plan)):
            return True
    # Plus writes SubmitPlan Markdown in this isolated snapshot. Check the
    # actual tree as well as Git status, including ignored entries; .pi is not
    # a blanket exemption, and neither parent directory may be a symlink.
    plus_root = path / ".pi"
    if os.path.lexists(plus_root):
        if not stat.S_ISDIR(plus_root.lstat().st_mode):
            return True
        tracked = {os.fsdecode(name) for name in
                   _git(["ls-files", "-z", "--", ".pi"], path, 10).stdout.split(b"\0") if name}
        pending_plus = [plus_root]
        while pending_plus:
            directory = pending_plus.pop()
            with os.scandir(directory) as entries:
                for entry in entries:
                    relative = Path(entry.path).relative_to(path)
                    name = relative.as_posix()
                    parts = relative.parts
                    mode = entry.stat(follow_symlinks=False).st_mode
                    in_plan = parts[:2] == (".pi", "plan")
                    if stat.S_ISDIR(mode):
                        if name != ".pi/plan" and not any(t.startswith(name + "/") for t in tracked):
                            return True
                        pending_plus.append(Path(entry.path))
                    elif stat.S_ISREG(mode):
                        if name not in tracked and not (len(parts) == 3 and in_plan and relative.suffix == ".md"):
                            return True
                    elif not (stat.S_ISLNK(mode) and name in tracked and not in_plan):
                        return True
    # Inspect the whole material tree, including entries hidden by .gitignore.
    # Never follow symlinks: even an empty symlink directory could redirect the
    # next runner's copies outside this snapshot.
    material_root = path / material_name
    if not os.path.lexists(material_root):
        return False
    if not stat.S_ISDIR(material_root.lstat().st_mode):
        return True
    pending = [material_root]
    while pending:
        directory = pending.pop()
        with os.scandir(directory) as entries:
            for entry in entries:
                mode = entry.stat(follow_symlinks=False).st_mode
                if stat.S_ISDIR(mode):
                    pending.append(Path(entry.path))
                elif not stat.S_ISREG(mode):
                    return True
    return False


def _parse_worktree_status(raw):
    records = raw.split(b"\0")
    changes, index = [], 0
    while index < len(records) and records[index]:
        record = records[index]
        status = record[:2].decode("ascii")
        name = os.fsdecode(record[3:])
        index += 1
        names = [name]
        if "R" in status or "C" in status:
            names.append(os.fsdecode(records[index]))
            index += 1
        changes.extend({"path": name, "status": status} for name in names)
    return changes


def worktree_changes(worktree: str) -> list:
    raw = _git(["status", "--porcelain=v1", "-z", "--untracked-files=all"], worktree, 10).stdout
    changes = _parse_worktree_status(raw)
    for change in changes:
        path = Path(worktree) / change["path"]
        # Do not follow an untracked symlink out of this worktree.
        try:
            size = path.lstat().st_size
        except (FileNotFoundError, NotADirectoryError):
            size = 0
        except OSError as exc:
            raise GitDeliveryError("delivery_commit_failed", "无法检查候选文件：" + str(exc)) from exc
        change["size"] = size
    return changes


def _goal_material(worktree, change, tracked):
    relative = Path(change["path"])
    parts = relative.parts
    # New staging does not confer repository ownership; existing HEAD files,
    # deletions and links must remain actual delivery changes.
    if (change["status"] not in ("??", "A ", "AM", " A")
            or relative.is_absolute() or len(parts) != 3
            or parts[:2] != (".pi", "goal") or ".." in parts
            or relative.suffix != ".md" or change["path"] in tracked):
        return False
    path = Path(worktree)
    try:
        return (stat.S_ISDIR((path / ".pi").lstat().st_mode)
                and stat.S_ISDIR((path / ".pi" / "goal").lstat().st_mode)
                and stat.S_ISREG((path / relative).lstat().st_mode))
    except OSError:
        return False


def _runtime_material_path(name):
    # Git reports an untracked embedded checkout as one opaque "path/" entry.
    parts = (name[:-1] if name.endswith("/") else name).split("/")
    return (len(parts) >= 5 and parts[:3] == [".pi", "kanpilot", "codex"]
            and not any(part in ("", ".", "..") for part in parts)
            and re.fullmatch(r"[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}", parts[3]) is not None)


def _validate_evidence_material_tree(worktree):
    """Git omits special files (for example FIFO), so status alone is insufficient."""
    root = Path(worktree) / ".pi"
    try:
        if not os.path.lexists(root) or not stat.S_ISDIR(root.lstat().st_mode):
            return
        root = root / "evidence"
        if not os.path.lexists(root):
            return
        pending = [root]
        while pending:
            directory = pending.pop()
            if not stat.S_ISDIR(directory.lstat().st_mode) or os.path.lexists(directory / ".git"):
                raise GitDeliveryError("worktree_invalid", "执行证据包含链接、特殊目录或嵌套仓库")
            with os.scandir(directory) as entries:
                for entry in entries:
                    mode = entry.stat(follow_symlinks=False).st_mode
                    if stat.S_ISDIR(mode):
                        pending.append(Path(entry.path))
                    elif not stat.S_ISREG(mode):
                        raise GitDeliveryError("worktree_invalid", "执行证据必须是普通文件，材料已保留")
    except OSError as exc:
        raise GitDeliveryError("worktree_invalid", "执行证据目录身份无法确认") from exc


def _evidence_material(worktree, change):
    """Keep new native-verification evidence outside delivery without following links."""
    parts = Path(change["path"]).parts
    if change["status"] != "??" or len(parts) < 3 or parts[:2] != (".pi", "evidence"):
        return False
    if any(part in ("", ".", "..") for part in parts):
        raise GitDeliveryError("worktree_invalid", "执行证据路径身份无法确认")
    parent = Path(worktree)
    try:
        for part in parts[:-1]:
            parent = parent / part
            if (not stat.S_ISDIR(parent.lstat().st_mode)
                    or os.path.lexists(parent / ".git")):
                raise GitDeliveryError("worktree_invalid", "执行证据包含链接、特殊目录或嵌套仓库")
        if not stat.S_ISREG((Path(worktree) / change["path"]).lstat().st_mode):
            raise GitDeliveryError("worktree_invalid", "执行证据必须是普通文件，材料已保留")
    except OSError as exc:
        raise GitDeliveryError("worktree_invalid", "执行证据文件身份无法确认") from exc
    return True


def _effective_changes(worktree):
    _validate_evidence_material_tree(worktree)
    changes = worktree_changes(worktree)
    tracked = {os.fsdecode(name) for name in
               _git(["ls-tree", "-r", "--name-only", "-z", "HEAD", "--", ".pi/goal", ".pi/kanpilot/codex"],
                    worktree, 10).stdout.split(b"\0") if name}
    index = _git(["ls-files", "--stage", "-z"], worktree, 10).stdout
    indexed = {os.fsdecode(entry.split(b"\t", 1)[1]) for entry in index.split(b"\0") if entry}
    effective, material, sample = [], [], None
    try:
        for change in changes:
            name = change["path"]
            owned_name = name.removesuffix("/")
            if _goal_material(worktree, change, tracked):
                material.append(change)
                continue
            if _evidence_material(worktree, change):
                material.append(change)
                continue
            if (change["status"] == "??" and owned_name not in tracked and owned_name not in indexed
                    and _runtime_material_path(name)):
                if sample is None:
                    sample = _RetryDirectorySample(worktree)
                parts = (name[:-1] if name.endswith("/") else name).split("/")
                directory, ancestor = sample.parent(parts)
                if ancestor is not None:
                    raise GitDeliveryError("worktree_invalid", "运行材料目录身份无法确认")
                try:
                    entry = os.stat(parts[-1], dir_fd=directory, follow_symlinks=False)
                except FileNotFoundError:
                    continue  # A private runtime file can disappear while Gradle runs.
                if name.endswith("/"):
                    if not stat.S_ISDIR(entry.st_mode):
                        raise GitDeliveryError("worktree_invalid", "运行材料目录类型已变化")
                    # Prove the opaque checkout directory itself without scanning
                    # it or opening its Git repository; verify its identity below.
                    _, leaf_ancestor = sample.parent(parts + ["."])
                    if leaf_ancestor is not None:
                        raise GitDeliveryError("worktree_invalid", "运行材料目录身份无法确认")
                elif not (stat.S_ISREG(entry.st_mode) or stat.S_ISLNK(entry.st_mode)):
                    raise GitDeliveryError("worktree_invalid", "运行材料包含不支持的文件类型")
                # Tool setup deliberately creates leaf links to the shared cache.
                # Keep material untouched; never read links or embedded repos.
                material.append(change)
                continue
            effective.append(change)
        if sample is not None:
            sample.verify()
        if index != _git(["ls-files", "--stage", "-z"], worktree, 10).stdout:
            raise GitDeliveryError("worktree_invalid", "交付分类期间索引已变化")
        return effective, material
    except OSError as exc:
        raise GitDeliveryError("worktree_invalid", "运行材料目录核验失败") from exc
    finally:
        if sample is not None:
            sample.close()


def effective_worktree_changes(worktree: str) -> list:
    """Delivery candidates excluding generated goals and private runtime material."""
    return _effective_changes(worktree)[0]


def _literal_pathspecs(paths):
    return b"".join(os.fsencode(":(literal)" + name) + b"\0" for name in paths)


def _stage_delivery_paths(worktree, paths, *, env=None):
    indexed = {os.fsdecode(name) for name in
               _git(["ls-files", "--cached", "-z"], worktree, 10, env=env).stdout.split(b"\0") if name}
    # A staged deletion/rename is already absent from the ordinary index. Git
    # rejects a literal path that is absent from both the index and worktree.
    paths = [name for name in paths if name in indexed or os.path.lexists(Path(worktree) / name)]
    if paths:
        _git(["add", "-A", "--pathspec-from-file=-", "--pathspec-file-nul"],
             worktree, 60, env=env, input=_literal_pathspecs(paths))


def _index_tree_without_goal_material(path):
    """Inspect recovery staging without rewriting unique user staging."""
    _, material = _effective_changes(path)
    # Untracked runtime files and goals cannot affect the index. Only a goal
    # explicitly staged by the execution side needs removal from this copy.
    material = [change for change in material if change["status"] != "??"]
    if not material:
        return _value(["write-tree"], path)
    index = Path(_value(["rev-parse", "--git-path", "index"], path))
    if not index.is_absolute():
        index = Path(path) / index
    with tempfile.TemporaryDirectory(prefix="kanpilot-recovery-index-") as temp:
        copied = Path(temp) / "index"
        copied.write_bytes(index.read_bytes())
        env = dict(git_env(), GIT_INDEX_FILE=str(copied))
        _git(["reset", "-q", "--pathspec-from-file=-", "--pathspec-file-nul"],
             path, 60, env=env, input=_literal_pathspecs(c["path"] for c in material))
        return _git(["write-tree"], path, 60, env=env).stdout.decode().strip()


def _require_no_new_material_commit(path, base, head):
    # Recovery cannot accept generated material inserted by a hook after the
    # private tree was frozen. Inspect the commit, not mutable worktree bytes;
    # existing modifications/deletions and detected renames remain changes.
    records = _git(["diff", "--name-status", "-z", "--find-renames", base, head], path, 10).stdout.split(b"\0")
    cursor = 0
    while cursor < len(records) and records[cursor]:
        status = records[cursor].decode("ascii")
        name = os.fsdecode(records[cursor + 1])
        cursor += 3 if status.startswith(("R", "C")) else 2
        relative = Path(name)
        if status != "A":
            continue
        if _runtime_material_path(name):
            raise GitDeliveryError("delivery_commit_failed", "未登记提交包含新运行材料，保留本地提交但不交付")
        if (len(relative.parts) != 3 or relative.parts[:2] != (".pi", "goal")
                or relative.suffix != ".md"):
            continue
        entry = _git(["ls-tree", "-z", head, "--", ":(literal)" + name], path, 10).stdout
        if entry.startswith((b"100644 blob ", b"100755 blob ")):
            raise GitDeliveryError("delivery_commit_failed", "未登记提交包含新生成 goal 材料，保留本地提交但不交付")


def is_build_artifact(path: str) -> bool:
    """路径是否为构建产物（``constants.DELIVERY_ARTIFACT_PATTERNS``）。

    目录模式（以 ``/`` 结尾）匹配路径中**任意一段**，因此
    ``pkg/__pycache__/m.cpython-311.pyc`` 与顶层 ``__pycache__/`` 同样命中，
    段内仍可用通配符（``*.egg-info/`` 命中 ``pkg.egg-info``）；其余模式按文件名
    ``fnmatch``。匹配大小写不敏感——``.DS_Store`` 与 ``.ds_store`` 都排除。
    """
    parts = [part.lower() for part in PurePosixPath(path.replace("\\", "/")).parts
             if part not in ("", ".", "..")]
    name = parts[-1] if parts else ""
    for pattern in constants.DELIVERY_ARTIFACT_PATTERNS:
        if pattern.endswith("/"):
            needle = pattern[:-1].lower()
            if any(fnmatch.fnmatch(part, needle) for part in parts):
                return True
        elif fnmatch.fnmatch(name, pattern.lower()):
            return True
    return False


def artifact_pathspecs() -> list:
    """``DELIVERY_ARTIFACT_PATTERNS`` → ``git reset`` 用的 pathspec 列表。

    目录模式（尾 ``/``）展开成 ``:(glob)**/<dir>/**``（任意深度下该目录内的所有
    文件，含顶层），文件模式展开成 ``:(glob)**/<pattern>``。用 ``:(glob)`` 让
    ``*`` 不跨目录分隔符，与 :func:`is_build_artifact` 的逐段语义一致。
    """
    return [":(glob)**/" + pattern + ("**" if pattern.endswith("/") else "")
            for pattern in constants.DELIVERY_ARTIFACT_PATTERNS]


def deliverable_paths(changes) -> tuple:
    """把 ``worktree_changes`` 结果拆成 (交付路径, 产物路径)。

    产物不进提交：执行器跑 verify 时必然生成 ``__pycache__/*.pyc`` 之类，
    提交它们会把本机二进制差异带进分支，多个任务分支间内容不同即 add/add 冲突
    （沙盒 PR #2/#3 CONFLICTING 的根因）。
    """
    deliverable, artifacts = [], []
    for change in changes:
        (artifacts if is_build_artifact(change["path"]) else deliverable).append(
            change["path"])
    return deliverable, artifacts


def _budget_timeout(deadline, ceiling=10, heartbeat=None):
    if deadline is not None:
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            raise GitDeliveryError("verification_identity_unconfirmed", "整组验证时限已用尽")
        if heartbeat is not None:
            heartbeat()
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                raise GitDeliveryError("verification_identity_unconfirmed", "整组验证时限已用尽")
        return min(ceiling, remaining)
    return ceiling


def _candidate_state(worktree, relative_path, *, deadline=None, heartbeat=None, _parent_fd=None):
    """Read a candidate through directory descriptors, never following a link."""
    relative = Path(relative_path)
    _budget_timeout(deadline, heartbeat=heartbeat)
    parts = relative.parts
    if relative.is_absolute() or not parts or any(x in (".", "..") for x in parts):
        raise GitDeliveryError("worktree_invalid", "工作树候选路径无效")
    directory = (os.dup(_parent_fd) if _parent_fd is not None else
                 os.open(worktree, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW))
    try:
        for part in (() if _parent_fd is not None else parts[:-1]):
            try:
                entry = os.stat(part, dir_fd=directory, follow_symlinks=False)
            except FileNotFoundError:
                return {"kind": "missing"}
            if stat.S_ISLNK(entry.st_mode):
                target = os.fsencode(os.readlink(part, dir_fd=directory))
                return {"kind": "ancestor_symlink", "sha256": hashlib.sha256(target).hexdigest()}
            if not stat.S_ISDIR(entry.st_mode):
                return {"kind": "missing"}
            child = os.open(part, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=directory)
            os.close(directory)
            directory = child
        name = parts[-1]
        try:
            entry = os.stat(name, dir_fd=directory, follow_symlinks=False)
        except FileNotFoundError:
            return {"kind": "missing"}
        if stat.S_ISLNK(entry.st_mode):
            target = os.fsencode(os.readlink(name, dir_fd=directory))
            return {"kind": "symlink", "sha256": hashlib.sha256(target).hexdigest()}
        if not stat.S_ISREG(entry.st_mode):
            raise GitDeliveryError("worktree_invalid", "工作树改动包含不支持的文件类型")
        fd = os.open(name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=directory)
        with os.fdopen(fd, "rb") as source:
            before = os.fstat(source.fileno())
            if not stat.S_ISREG(before.st_mode):
                raise GitDeliveryError("worktree_invalid", "工作树文件类型在核验期间发生变化")
            digest = hashlib.sha256()
            for chunk in iter(lambda: source.read(1024 * 1024), b""):
                _budget_timeout(deadline, heartbeat=heartbeat)
                digest.update(chunk)
            after = os.fstat(source.fileno())
        def identity(info):
            return (info.st_dev, info.st_ino, info.st_mode, info.st_size,
                    info.st_mtime_ns, info.st_ctime_ns)
        if (identity(before) != identity(after)
                or identity(after) != identity(os.stat(name, dir_fd=directory, follow_symlinks=False))):
            raise GitDeliveryError("worktree_invalid", "工作树文件在核验期间发生变化")
        return {"kind": "file", "sha256": digest.hexdigest(), "size": after.st_size,
                "mode": stat.S_IMODE(after.st_mode)}
    finally:
        os.close(directory)


def worktree_state_sha256(delivery, *, detached=False) -> str:
    """Fingerprint HEAD and current candidate contents, with no credential output."""
    if not delivery.get("head_sha"):
        raise GitDeliveryError("worktree_invalid", "交付 HEAD 登记缺失")
    def verify():
        if not detached:
            verify_branch_worktree(delivery, require_clean=False, expected_head=delivery["head_sha"])
            return
        path = Path(delivery.get("worktree_path") or "").expanduser()
        repo = Path(delivery.get("repository") or "").expanduser()
        if (not delivery.get("worktree_path") or not delivery.get("repository")
                or path.resolve() == repo.resolve()
                or _common_dir(path) != _common_dir(repo)
                or Path(_value(["rev-parse", "--show-toplevel"], path)).resolve() != path.resolve()
                or _value(["rev-parse", "--abbrev-ref", "HEAD"], path) != "HEAD"
                or _value(["rev-parse", "HEAD"], path) != delivery["head_sha"]):
            raise GitDeliveryError("worktree_invalid", "旧执行工作树归属或 HEAD 不符")
    try:
        verify()
        worktree = str(Path(delivery["worktree_path"]).expanduser())
        raw = _git(["status", "--porcelain=v1", "-z", "--untracked-files=all"], worktree, 10).stdout
        candidates = _parse_worktree_status(raw)
        records = [{**change, **_candidate_state(worktree, change["path"])}
                   for change in sorted(candidates, key=lambda x: (x["path"], x["status"]))]
        # Detect changes to the branch or candidate set during streaming reads.
        verify()
        after = _git(["status", "--porcelain=v1", "-z", "--untracked-files=all"], worktree, 10).stdout
        if raw != after:
            raise GitDeliveryError("worktree_invalid", "工作树状态在核验期间发生变化")
        encoded = json.dumps({"v": 1, "head_sha": delivery["head_sha"], "changes": records},
                             ensure_ascii=True, sort_keys=True, separators=(",", ":")).encode("ascii")
        return hashlib.sha256(encoded).hexdigest()
    except (OSError, GitDeliveryError) as exc:
        raise GitDeliveryError("worktree_invalid", "工作树状态核验失败") from exc


class _RetryDirectorySample:
    """Cache no-follow directory proofs, with a bounded number of open fds."""

    def __init__(self, worktree):
        self.worktree = worktree
        self.root = os.open(worktree, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
        self.identities = {(): self.identity(os.fstat(self.root))}
        self.opened = OrderedDict()

    @staticmethod
    def identity(info):
        return info.st_dev, info.st_ino, stat.S_IFMT(info.st_mode)

    def close(self):
        for fd in self.opened.values():
            os.close(fd)
        self.opened.clear()
        os.close(self.root)

    def parent(self, parts):
        """Return a borrowed parent fd or a protected missing/link state."""
        parent = tuple(parts[:-1])
        if parent in self.opened:
            self.opened.move_to_end(parent)
            return self.opened[parent], None
        prefix = parent
        while prefix and prefix not in self.opened:
            prefix = prefix[:-1]
        directory = os.dup(self.opened[prefix] if prefix else self.root)
        try:
            for part in parent[len(prefix):]:
                prefix = prefix + (part,)
                try:
                    entry = os.stat(part, dir_fd=directory, follow_symlinks=False)
                except FileNotFoundError:
                    return None, {"kind": "missing"}
                if stat.S_ISLNK(entry.st_mode):
                    target = os.fsencode(os.readlink(part, dir_fd=directory))
                    return None, {"kind": "ancestor_symlink", "sha256": hashlib.sha256(target).hexdigest()}
                if not stat.S_ISDIR(entry.st_mode):
                    raise GitDeliveryError("worktree_invalid", "工作树目录类型不可核验")
                child = os.open(part, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=directory)
                actual = self.identity(os.fstat(child))
                if actual != self.identity(entry) or self.identities.setdefault(prefix, actual) != actual:
                    os.close(child)
                    raise GitDeliveryError("worktree_invalid", "工作树目录在核验期间发生变化")
                os.close(directory)
                directory = child
            self.opened[parent] = os.dup(directory)
            if len(self.opened) > 32:
                _, oldest = self.opened.popitem(last=False)
                os.close(oldest)
            return self.opened[parent], None
        finally:
            os.close(directory)

    def verify(self):
        if self.identity(os.stat(self.worktree, follow_symlinks=False)) != self.identities[()]:
            raise GitDeliveryError("worktree_invalid", "工作树根目录在核验期间发生变化")
        # Walk proofs in lexical order, retaining only the current directory chain.
        chain, fds = (), [os.dup(self.root)]
        try:
            for parts, expected in sorted(self.identities.items()):
                if not parts:
                    continue
                common = 0
                while common < min(len(chain), len(parts)) and chain[common] == parts[common]:
                    common += 1
                while len(fds) > common + 1:
                    os.close(fds.pop())
                chain = chain[:common]
                for part in parts[common:]:
                    fd = os.open(part, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=fds[-1])
                    fds.append(fd)
                    chain += (part,)
                    if self.identity(os.fstat(fd)) != self.identities[chain]:
                        raise GitDeliveryError("worktree_invalid", "工作树目录在核验期间发生变化")
        finally:
            for fd in fds:
                os.close(fd)


def execution_retry_fingerprint_version(retry):
    version = retry.get("worktree_fingerprint_version", 1)
    if type(version) is not int or version not in (1, 2):
        raise GitDeliveryError("worktree_invalid", "重新执行工作树指纹版本无效")
    return version


def execution_retry_worktree_sha256(delivery, *, detached=False, version=2):
    """Versioned retry guard; generic worktree fingerprints retain v1 semantics."""
    if type(version) is not int or version not in (1, 2):
        raise GitDeliveryError("worktree_invalid", "重新执行工作树指纹版本无效")
    if version == 1:
        return worktree_state_sha256(delivery, detached=detached)

    def verify():
        if not delivery.get("head_sha"):
            raise GitDeliveryError("worktree_invalid", "交付 HEAD 登记缺失")
        if not detached:
            verify_branch_worktree(delivery, require_clean=False, expected_head=delivery["head_sha"])
            return
        path = Path(delivery.get("worktree_path") or "").expanduser()
        repo = Path(delivery.get("repository") or "").expanduser()
        if (not delivery.get("worktree_path") or not delivery.get("repository")
                or path.resolve() == repo.resolve() or _common_dir(path) != _common_dir(repo)
                or Path(_value(["rev-parse", "--show-toplevel"], path)).resolve() != path.resolve()
                or _value(["rev-parse", "--abbrev-ref", "HEAD"], path) != "HEAD"
                or _value(["rev-parse", "HEAD"], path) != delivery["head_sha"]):
            raise GitDeliveryError("worktree_invalid", "旧执行工作树归属或 HEAD 不符")

    sample = None
    try:
        verify()
        worktree = str(Path(delivery["worktree_path"]).expanduser())
        index = _git(["ls-files", "--stage", "-z"], worktree, 10).stdout
        indexed = {os.fsdecode(entry.split(b"\t", 1)[1]) for entry in index.split(b"\0") if entry}
        sample = _RetryDirectorySample(worktree)

        def candidates():
            raw = _git(["status", "--porcelain=v1", "-z", "--untracked-files=all"], worktree, 10).stdout
            protected = []
            for change in _parse_worktree_status(raw):
                parts = change["path"].split("/")
                if any(part in ("", ".", "..") for part in parts):
                    raise GitDeliveryError("worktree_invalid", "工作树候选路径无效")
                eligible = (change["status"] == "??" and change["path"] not in indexed
                            and len(parts) >= 6 and parts[:3] == [".pi", "kanpilot", "codex"]
                            and re.fullmatch(r"[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}", parts[3])
                            and parts[4] in ("config", "tmp", "analyzer", "pub-cache", "gradle"))
                directory, ancestor = sample.parent(parts)
                if eligible and ancestor is None:
                    try:
                        entry = os.stat(parts[-1], dir_fd=directory, follow_symlinks=False)
                    except FileNotFoundError:
                        continue  # A private runtime file may disappear during sampling.
                    if stat.S_ISREG(entry.st_mode):
                        continue
                    if not stat.S_ISLNK(entry.st_mode):
                        raise GitDeliveryError("worktree_invalid", "工作树改动包含不支持的文件类型")
                protected.append(change)
            return protected

        # Reacquire borrowed fds after classification; the bounded cache may evict them.
        def read_candidates():
            records = []
            for change in candidates():
                directory, ancestor = sample.parent(change["path"].split("/"))
                state = ancestor or _candidate_state(worktree, change["path"], _parent_fd=directory)
                records.append({**change, **state})
            return sorted(records, key=lambda item: (item["path"], item["status"]))

        records = read_candidates()
        verify()
        # Filter both sets under the same rules; private runtime additions/deletions are harmless.
        after = sorted(candidates(), key=lambda item: (item["path"], item["status"]))
        if ([{"path": row["path"], "status": row["status"]} for row in records] != after
                or index != _git(["ls-files", "--stage", "-z"], worktree, 10).stdout):
            raise GitDeliveryError("worktree_invalid", "工作树状态在核验期间发生变化")
        sample.verify()
        identity = {key: delivery.get(key) for key in ("repository", "worktree_path", "branch", "head_sha")}
        encoded = json.dumps({"v": 2, "identity": identity, "detached": detached,
                              "index_sha256": hashlib.sha256(index).hexdigest(), "changes": records},
                             ensure_ascii=True, sort_keys=True, separators=(",", ":")).encode("ascii")
        return hashlib.sha256(encoded).hexdigest()
    except (OSError, GitDeliveryError) as exc:
        raise GitDeliveryError("worktree_invalid", "工作树状态核验失败") from exc
    finally:
        if sample is not None:
            sample.close()


def source_state(worktree, *, deadline=None, heartbeat=None):
    """Source bytes used by both core verification and delivery commit."""
    names = _git(["ls-files", "--cached", "--others", "--exclude-standard", "-z"], worktree,
                 _budget_timeout(deadline, heartbeat=heartbeat)).stdout.decode().split("\0")
    records = []
    for name in sorted(set(names) - {""}):
        if name.startswith(".pi/") or is_build_artifact(name):
            continue
        state = _candidate_state(str(worktree), name, deadline=deadline, heartbeat=heartbeat)
        if state["kind"] == "missing":
            continue  # tracked deletions are absent from the staged tree too
        if "mode" in state:
            state["mode"] = "100755" if state["mode"] & 0o111 else "100644"
        records.append({"path": name, **state})
    return records


def source_state_sha256(worktree, *, deadline=None, heartbeat=None):
    return util.sha256_text(util.jdump(source_state(worktree, deadline=deadline, heartbeat=heartbeat)))


def index_source_sha256(worktree, *, env=None):
    records = []
    raw = _git(["ls-files", "--stage", "-z"], worktree, 10, env=env).stdout
    for entry in raw.split(b"\0"):
        if not entry:
            continue
        meta, name = entry.split(b"\t", 1)
        mode, sha, stage = meta.decode("ascii").split()
        name = os.fsdecode(name)
        if name.startswith(".pi/") or is_build_artifact(name):
            continue
        if stage != "0" or mode not in ("100644", "100755", "120000"):
            raise GitDeliveryError("delivery_commit_failed", "索引包含无法绑定的文件类型")
        records.append({"path": name, "mode": mode, "blob": sha})
    return util.sha256_text(util.jdump(sorted(records, key=lambda x: x["path"])))


def expected_index_source_sha256(worktree, *, deadline=None, heartbeat=None):
    """Freeze Git's clean/EOL representation while also binding raw bytes."""
    records = []
    for source in source_state(worktree, deadline=deadline, heartbeat=heartbeat):
        name = source["path"]
        if source["kind"] == "symlink":
            blob = _git(["hash-object", "--stdin"], worktree, _budget_timeout(deadline, heartbeat=heartbeat),
                        input=os.fsencode(os.readlink(Path(worktree) / name))).stdout.decode().strip()
            mode = "120000"
        elif source["kind"] == "file":
            blob = _git(["hash-object", "--path=" + name, "--", name], worktree,
                        _budget_timeout(deadline, heartbeat=heartbeat)).stdout.decode().strip()
            mode = source["mode"]
        else:
            raise GitDeliveryError("delivery_commit_failed", "源码包含无法绑定的文件类型")
        records.append({"path": name, "mode": mode, "blob": blob})
    return util.sha256_text(util.jdump(records))


def tree_source_sha256(worktree, revision, *, deadline=None, heartbeat=None):
    records = []
    for entry in _git(["ls-tree", "-rz", revision], worktree,
                      _budget_timeout(deadline, heartbeat=heartbeat)).stdout.split(b"\0"):
        if not entry:
            continue
        meta, name = entry.split(b"\t", 1)
        mode, kind, sha = meta.decode("ascii").split()
        name = os.fsdecode(name)
        if name.startswith(".pi/") or is_build_artifact(name):
            continue
        if kind != "blob":
            raise GitDeliveryError("delivery_commit_failed", "交付树包含无法绑定的文件类型")
        records.append({"path": name, "mode": mode, "blob": sha})
    return util.sha256_text(util.jdump(sorted(records, key=lambda x: x["path"])))


def _blocked_files(files):
    return [x["path"] for x in files
            if ((Path(x["path"]).name not in constants.DELIVERY_ALLOWED_NAMES
                 and any(fnmatch.fnmatch(Path(x["path"]).name, pattern)
                         for pattern in constants.DELIVERY_BLOCKED_PATTERNS))
                or x["size"] > constants.DELIVERY_MAX_FILE_BYTES)]


def _require_safe_files(files):
    blocked = _blocked_files(files)
    if blocked:
        raise GitDeliveryError("delivery_blocked_files", "交付包含敏感文件或超过 5MB 的文件", files=blocked)


def _committed_files(path, sha, parent=None, *, deadline=None, heartbeat=None):
    raw = _git(["diff-tree", "--root", "--no-commit-id", "--raw", "--no-abbrev", "-r",
                "--no-renames", "-z", *([parent, sha] if parent else [sha])], path,
               _budget_timeout(deadline, heartbeat=heartbeat)).stdout.split(b"\0")
    files = []
    for index in range(0, len(raw) - 1, 2):
        oid = raw[index].split()[3].decode("ascii")
        size = 0 if not oid.strip("0") else int(_value(["cat-file", "-s", oid], path,
            _budget_timeout(deadline, heartbeat=heartbeat)))
        files.append({"path": os.fsdecode(raw[index + 1]), "size": size})
    _require_safe_files(files)
    return [x["path"] for x in files]


def registered_task_changes(delivery, *, task_id, deadline=None, heartbeat=None):
    """Prove this task's already registered source, never arbitrary branch history."""
    path, head, base = (delivery.get(key) for key in ("worktree_path", "head_sha", "base_sha"))
    commits = delivery.get("commits") or []
    if (not isinstance(commits, list) or not commits
            or any(not isinstance(value, str) or not re.fullmatch(r"[0-9a-f]{40,64}", value)
                   for value in (head, base))):
        raise GitDeliveryError("worktree_invalid", "已提交成果缺少完整的任务登记")
    verify_branch_worktree(delivery, require_clean=True, expected_head=head)

    def value(args):
        return _value(args, path, _budget_timeout(deadline, heartbeat=heartbeat))

    value(["merge-base", "--is-ancestor", base, head])
    history = value(["rev-list", "--first-parent", base + ".." + head]).splitlines()
    head_run = None
    for sha in history:
        task_trailers = value(["show", "-s", "--format=%(trailers:key=Kaneo-Task,valueonly)", sha]).splitlines()
        run_trailers = value(["show", "-s", "--format=%(trailers:key=KaneoPilot-Run,valueonly)", sha]).splitlines()
        if (task_trailers != [task_id] or len(run_trailers) != 1
                or not any(isinstance(row, dict) and row.get("sha") == sha
                           and row.get("execution_run_id") == run_trailers[0] for row in commits)):
            raise GitDeliveryError("worktree_invalid", "分支包含未登记或不属于本任务的提交，不能复用")
        parents = value(["show", "-s", "--format=%P", sha]).split()
        if len(parents) not in (1, 2):
            raise GitDeliveryError("worktree_invalid", "任务提交的父提交身份无法确认")
        if len(parents) == 2:
            value(["merge-base", "--is-ancestor", parents[1], base])
        if sha == head:
            head_run = run_trailers[0]
    if history and head_run is None:
        raise GitDeliveryError("worktree_invalid", "当前任务 HEAD 缺少已登记成果")
    files = [name for name in _committed_files(path, head, base, deadline=deadline, heartbeat=heartbeat)
             if not name.startswith(".pi/") and not is_build_artifact(name)]
    verify_branch_worktree(delivery, require_clean=True, expected_head=head)
    return {"sha": head, "files": files, "source_execution_run_id": head_run}


def commit_worktree(delivery, *, task_id, title, execution_run_id, fix_round, timeout=300,
                    verified_source_sha256=None, verified_index_sha256=None,
                    merge_parent_sha=None) -> dict:
    if delivery.get("workspace_version") == 1:
        _local_task_id(task_id)
    else:
        _task_id(task_id)
    if not isinstance(execution_run_id, str) or not re.fullmatch(r"[A-Za-z0-9_.-]+", execution_run_id):
        raise GitDeliveryError("delivery_commit_failed", "执行轮次标识无效")
    verify_branch_worktree(delivery, require_clean=False, expected_head=None)
    path, expected = delivery["worktree_path"], delivery["head_sha"]
    if merge_parent_sha is not None:
        if (not isinstance(merge_parent_sha, str) or not re.fullmatch(r"[0-9a-f]{40,64}", merge_parent_sha)
                or merge_parent_sha == expected or not verified_source_sha256 or not verified_index_sha256):
            raise GitDeliveryError("delivery_commit_failed", "冲突处理必须绑定双父提交与完整验证树")
    head = _value(["rev-parse", "HEAD"], path)
    if head != expected:
        parents = _value(["show", "-s", "--format=%P", "HEAD"], path).split()
        trailers = _value(["show", "-s", "--format=%(trailers:key=KaneoPilot-Run,valueonly)", "HEAD"], path).splitlines()
        expected_parents = [expected, merge_parent_sha] if merge_parent_sha else [expected]
        task_trailers = _value(["show", "-s", "--format=%(trailers:key=Kaneo-Task,valueonly)", "HEAD"], path).splitlines() if merge_parent_sha else None
        if (parents == expected_parents and trailers == [execution_run_id]
                and (not merge_parent_sha or task_trailers == [task_id])):
            if merge_parent_sha and (_merge_marker(path, "MERGE_HEAD") is not None
                                     or _merge_marker(path, "ORIG_HEAD") != expected):
                raise GitDeliveryError("delivery_commit_failed", "未登记合并提交的恢复状态不符，保留现场")
            _require_no_new_material_commit(path, expected, head)
            if verified_source_sha256:
                if (source_state_sha256(path) != verified_source_sha256
                        or tree_source_sha256(path, head) != verified_index_sha256):
                    raise GitDeliveryError("delivery_commit_failed", "未登记提交内容与核心验证回执不符，保留本地提交")
                staged_tree = _index_tree_without_goal_material(path)
                if staged_tree != _value(["rev-parse", "HEAD^{tree}"], path):
                    # A recovery never resets possibly unique staging. Normal
                    # completion publishes the private index before DB phase 3.
                    raise GitDeliveryError("delivery_commit_failed", "未登记提交存在待确认索引，保留本地提交与暂存改动")
            verify_branch_worktree(delivery, require_clean=True, expected_head=head)
            return {"sha": head, "files": _committed_files(path, head, expected if merge_parent_sha else None)}
        raise GitDeliveryError("delivery_commit_failed", "分支被执行端或他人改动")
    if verified_source_sha256 and source_state_sha256(path) != verified_source_sha256:
        raise GitDeliveryError("delivery_commit_failed", "源码已变化，不能提交未经核心验证的内容")
    if merge_parent_sha:
        verify_conflict_merge(delivery, merge_parent_sha)
        if _git(["ls-files", "--unmerged", "-z"], path, 10).stdout:
            raise GitDeliveryError("delivery_commit_failed", "合并冲突尚未全部解决并暂存")
        if index_source_sha256(path) != verified_index_sha256:
            raise GitDeliveryError("delivery_commit_failed", "合并处理结果尚未完整暂存为已验证树，未提交")
    classification_index = _git(["ls-files", "--stage", "-z"], path, 10).stdout
    changes, material = _effective_changes(path)
    if not changes and not merge_parent_sha:
        raise GitDeliveryError("no_changes", "执行完成后没有可提交改动")
    _require_safe_files(changes)
    # Explicitly staged runtime additions are user-owned staging, not something
    # the material filter may silently discard. Require the user to unstage them.
    runtime_staged = [c for c in changes if _runtime_material_path(c["path"])
                      and "R" not in c["status"] and "C" not in c["status"]]
    if runtime_staged:
        tracked_runtime = {os.fsdecode(name) for name in
                           _git(["ls-tree", "-r", "--name-only", "-z", expected, "--", ".pi/kanpilot/codex"],
                                path, 10).stdout.split(b"\0") if name}
        if any(c["path"] not in tracked_runtime for c in runtime_staged):
            raise GitDeliveryError("delivery_commit_failed", "新运行材料已暂存，请移出暂存区后重新提交；索引和材料已保留")
    # 只提交交付路径：构建产物（__pycache__/*.pyc 等）留在工作树，不进提交。
    # 提交它们会把本机二进制差异带进分支，多任务分支间内容不同即 add/add 冲突
    # （沙盒 PR #2/#3 CONFLICTING 的根因）。
    deliverable, artifacts = deliverable_paths(changes)
    if not deliverable and not merge_parent_sha:
        raise GitDeliveryError(
            "no_changes",
            "可提交改动只有构建产物（" + "、".join(artifacts[:5]) + " 等），"
            "没有任务交付物")
    # Repeat HEAD immediately before changing the index; models may have touched
    # the branch between monitor completion and this command.
    if _value(["rev-parse", "HEAD"], path) != expected:
        raise GitDeliveryError("delivery_commit_failed", "分支被执行端或他人改动")
    if merge_parent_sha:
        verify_conflict_merge(delivery, merge_parent_sha)
    # Feed only classified delivery paths through NUL-delimited literal pathspecs.
    # Runtime caches must never enter Git's object database, even temporarily.
    # The source and destination of detected renames are both in this set.
    clean_title = " ".join(str(title or "").split())[:72]
    message = (f"kaneo({task_id}): {clean_title}\n\nKaneo-Task: {task_id}\n"
               f"KaneoPilot-Run: {execution_run_id}\nFix-Round: {fix_round}\n")
    with tempfile.TemporaryDirectory(prefix="kanpilot-commit-") as temp:
        message_path = Path(temp) / "message.txt"
        message_path.write_text(message, encoding="utf-8")
        if verified_source_sha256 or material:
            # Live verification and generated goal staging both need an
            # isolated index. Live commits additionally freeze the exact tree
            # before hooks and retain unverified commits as failure evidence.
            env = dict(git_env(), GIT_INDEX_FILE=str(Path(temp) / "index"))
            normal_index = Path(_value(["rev-parse", "--git-path", "index"], path))
            if not normal_index.is_absolute():
                normal_index = Path(path) / normal_index
            before_index = normal_index.read_bytes() if normal_index.exists() else None
            # Read goal staging from the frozen ordinary index, not from the
            # current worktree (which may contain a newer unstaged revision).
            goal_entries = b""
            entries = b""
            if before_index is not None:
                original_index = Path(temp) / "original-index"
                original_index.write_bytes(before_index)
                original_env = dict(git_env(), GIT_INDEX_FILE=str(original_index))
                entries = _git(["ls-files", "--stage", "-z"], path, 60, env=original_env).stdout
            # Bind classification to the exact frozen staging entries. A new
            # business entry is just as user-owned as a newly staged material;
            # reject the race instead of replacing it with the private index.
            if entries != classification_index:
                raise GitDeliveryError("delivery_commit_failed", "交付分类后索引条目已变化；索引和材料已保留")
            if material:
                material_paths = {c["path"].removesuffix("/") for c in material}
                goal_entries = b"".join(entry + b"\0" for entry in entries.split(b"\0")
                                        if entry and os.fsdecode(entry.split(b"\t", 1)[1]) in material_paths)
            _git(["read-tree", expected], path, 60, env=env)
            _stage_delivery_paths(path, deliverable, env=env)
            if verified_source_sha256 and (source_state_sha256(path) != verified_source_sha256
                    or index_source_sha256(path, env=env) != verified_index_sha256):
                raise GitDeliveryError("delivery_commit_failed", "验证源码与待提交索引不符，未提交")
            tree = _git(["write-tree"], path, 60, env=env).stdout.decode().strip()
            _git(["commit", "-F", str(message_path)], path, timeout, env=env)
            if _value(["rev-parse", "HEAD^{tree}"], path) != tree:
                raise GitDeliveryError("delivery_commit_failed", "提交钩子改变了已验证树；本地提交已保留但未登记或交付")
            if verified_source_sha256 and source_state_sha256(path) != verified_source_sha256:
                raise GitDeliveryError("delivery_commit_failed", "提交期间源码变化；本地提交已保留但未登记或交付")
            if goal_entries:
                # Only after checking the committed tree, restore generated
                # goal entries into the index to publish, outside that tree.
                _git(["update-index", "-z", "--index-info"], path, 60, env=env, input=goal_entries)
            # Updating the normal index avoids displaying the old HEAD as staged changes.
            # Respect concurrent index edits. Publish the already verified
            # private index under Git's own lock protocol, without resetting a
            # user's newly staged contents.
            lock = Path(str(normal_index) + ".lock")
            descriptor, owned_lock = None, False
            try:
                descriptor = os.open(lock, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
                owned_lock = True
                current_index = normal_index.read_bytes() if normal_index.exists() else None
                if current_index != before_index:
                    raise GitDeliveryError("delivery_commit_failed", "提交期间普通索引已变化，已保留本地提交与用户索引")
                with os.fdopen(descriptor, "wb") as stream:
                    descriptor = None
                    stream.write(Path(env["GIT_INDEX_FILE"]).read_bytes())
                    stream.flush()
                    os.fsync(stream.fileno())
                os.replace(lock, normal_index)
            except OSError as exc:
                raise GitDeliveryError("delivery_commit_failed", "普通索引无法安全更新，已保留本地提交：" + str(exc)) from exc
            finally:
                if descriptor is not None:
                    os.close(descriptor)
                if owned_lock and lock.exists():
                    lock.unlink()
        else:
            _stage_delivery_paths(path, deliverable)
            _git(["reset", "-q", "--", *artifact_pathspecs()], path, 60)
            _git(["commit", "-F", str(message_path)], path, timeout)
    head = _value(["rev-parse", "HEAD"], path)
    if merge_parent_sha:
        parents = _value(["show", "-s", "--format=%P", "HEAD"], path).split()
        run_trailers = _value(["show", "-s", "--format=%(trailers:key=KaneoPilot-Run,valueonly)", "HEAD"], path).splitlines()
        task_trailers = _value(["show", "-s", "--format=%(trailers:key=Kaneo-Task,valueonly)", "HEAD"], path).splitlines()
        if (parents != [expected, merge_parent_sha] or run_trailers != [execution_run_id]
                or task_trailers != [task_id] or _merge_marker(path, "MERGE_HEAD") is not None
                or _merge_marker(path, "ORIG_HEAD") != expected):
            raise GitDeliveryError("delivery_commit_failed", "合并提交身份或恢复状态不符；本地提交已保留但未交付")
    _require_no_new_material_commit(path, expected, head)
    verify_branch_worktree(delivery, require_clean=True, expected_head=head)
    return {"sha": head, "files": _committed_files(path, head, expected if merge_parent_sha else None)}


def push_branch(delivery, *, expected_repo, before_push=None, timeout=120) -> dict:
    verify_branch_worktree(delivery, require_clean=True, expected_head=delivery["head_sha"])
    branch = delivery["branch"]
    target = _push_target(delivery["worktree_path"], expected_repo)
    _committed_files(delivery["worktree_path"], delivery["head_sha"])
    verify_branch_worktree(delivery, require_clean=True, expected_head=delivery["head_sha"])
    if before_push:
        before_push()
    try:
        _git(["push", target, f"{delivery['head_sha']}:refs/heads/{branch}"], delivery["worktree_path"], timeout)
    except GitDeliveryError as exc:
        code = "branch_diverged" if any(x in exc.message.lower() for x in ("rejected", "non-fast-forward", "fetch first")) else "push_failed"
        raise _recode(exc, code, "推送任务分支失败") from exc
    return {"pushed_sha": delivery["head_sha"]}
