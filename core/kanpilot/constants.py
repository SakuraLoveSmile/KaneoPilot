"""Frozen constants from docs/protocol.md §6 and docs/state-model.md.

Filesystem roots are environment-overridable (KANPILOT_*) so the core can run
against an isolated sandbox in tests.  Defaults match the frozen spec.
"""

from __future__ import annotations

import os
from pathlib import Path
import re

SCHEMA_VERSION = 7
DEFAULT_WORKTREE_POOL_SIZE = 4
DEFAULT_WORKTREE_CONCURRENCY_LIMIT = 4
DEFAULT_WORKTREE_RETENTION_DAYS = 7
DEFAULT_WORKTREE_POOL_LEASE_SECONDS = 86400

# Save states (protocol.md §5.15.1): orthogonal to task.status lifecycle.
SAVE_STATES = ("active", "archived", "trashed", "purged")

# Session (execution round) save states (protocol.md §5.16 + §5.20 v2)：
# 会话保存状态与任务保存状态正交；purged 为终态（永久从列表移除，历史与
# 文件保留，不可恢复）。
SESSION_SAVE_STATES = ("active", "trashed", "purged")

# 执行轮次后端与运行状态（protocol.md §5.16.1 / §5.18 / §5.23.3）。v1.6 起派发
# 后端为 pi（pi CLI 子进程）；v2 起规划轮次由 Codex 适配器执行（backend="codex"）；
# v3 起任务执行轮次可为 PI-Desktop 本机 MCP 控制面（backend="pi_desktop"）。
# 历史行保留旧值，读取层按「已弃用」处理。
ROUND_BACKENDS = ("pi", "codex", "pi_desktop", "codex_desktop", "qoder")
LEGACY_ROUND_BACKENDS = ("dsh", "headless")  # 历史行可能携带；只读展示
ROUND_RUN_STATUSES = ("pending", "running", "finished", "failed", "unknown")

# v2（protocol §5.22）：手动规划链路材料限制与 Codex 规划适配。
PLANNER_EXECUTOR_ID = "kaneo-planner"
PLAN_INPUT_FILE_MAX_BYTES = 20 * 1024 * 1024    # 单文件 ≤20 MiB
PLAN_INPUT_TOTAL_MAX_BYTES = 100 * 1024 * 1024  # 每任务材料合计 ≤100 MiB
# `.pi/**` 是执行端私有证据/运行材料（lsof 全量输出、录像、APK、日志）。整包内联
# 会把规划材料撑到 100 MiB、把规划拖到 1800s 超时；只内联小体积文本，其余登记
# 在 changes 里让规划器知道有这份改动但不读正文。
PLAN_INPUT_EVIDENCE_FILE_MAX_BYTES = 128 * 1024  # 证据材料单文件内联上限
# Native Review evidence is copied whole; planning/source snapshot limits stay unchanged.
NATIVE_REVIEW_EVIDENCE_FILE_MAX_BYTES = 128 * 1024 * 1024
NATIVE_REVIEW_EVIDENCE_TOTAL_MAX_BYTES = 512 * 1024 * 1024
PLAN_IMAGE_SUFFIXES = {".png", ".jpg", ".jpeg", ".webp"}
PLAN_TEXT_SUFFIXES = {".txt", ".log", ".md", ".text"}
DEFAULT_CODEX_BIN = "codex"
DEFAULT_CODEX_HOME = "~/.codex"
# 规划 runner 心跳间隔上限（≤ min(lease/3, 60)）。
PLANNER_HEARTBEAT_MAX_SECONDS = 60
PLANNER_EVENTS_NAME = "events.jsonl"
PLANNER_CODEX_LOG_NAME = "codex.jsonl"

# pi 执行配置（protocol.md §5.17.1，v1.6）：初始默认。调度台改配置只写
# settings.exec_config，不修改 pi 全局配置；凭据只查就绪态（pi auth check
# 退出码），不读不存密钥值。
EXEC_CONFIG_DEFAULTS = {
    "provider": "CloseAI",
    "model": "deepseek-flash",
    "reasoning_effort": "xhigh",
    "agent_preset": "default",
}
EXEC_CONFIG_KEYS = (
    "provider", "model", "reasoning_effort", "agent_preset",
)

# v3（protocol §5.23.3）：任务执行后端词表与 PI-Desktop 配置块字段名。
# backend 缺省按 "pi" 解释；pi_desktop 子块五字段须用户显式保存
# （permission_mode 不自动补 auto）。
EXEC_BACKENDS = ("pi", "pi_desktop", "codex")
EXEC_PI_DESKTOP_KEYS = (
    "connection_file", "provider_id", "model_id", "thinking_level",
    "permission_mode",
)
EXEC_PI_DESKTOP_ALL_KEYS = (
    "model_source", "connection_file", "provider_id", "model_id",
    "thinking_level", "permission_mode",
)
EXEC_PERMISSION_MODES = ("ask", "accept-edits", "auto")
MODEL_SOURCES = ("inherit", "custom")
DEFAULT_MODEL_SOURCE = "inherit"
DEFAULT_PI_DESKTOP_CONNECTION_FILE = "~/.pi-desktop-plus/mcp-control.json"

# v5（protocol §5.25 / T7）：KaneoPilot 项目自有标准 MCP 服务契约
MCP_SERVER_NAME = "kaneopilot"
MCP_SERVER_VERSION = "1.0.0"
MCP_PROTOCOL_VERSION = "2025-06-18"
MCP_COMPATIBLE_VERSIONS = ("2025-06-18", "2025-03-26")
MCP_TOOL_CONTRACT_VERSION = "kp-mcp-v1"
# PI-Desktop 本机 MCP 控制面所需工具清单（protocol §5.23.3 能力门）。
PI_DESKTOP_REQUIRED_TOOLS = (
    "pi_turn_get", "pi_session_create", "pi_session_configure",
    "pi_agent_prompt", "pi_agent_status", "pi_session_get",
    "pi_agent_stop", "pi_agent_abort", "pi_desktop_invoke",
)
# 任务执行轮次固定以 Goal 模式建会话（protocol §5.23.9）：Goal 是契约模式——
# 首轮协商出「目标契约」，审批后宿主在同会话开启执行轮次。审批经这两个工具
# 完成；缺其一则派发会在审批门停滞，故启动前即失败（unsupported_tools）。
PI_DESKTOP_GOAL_TOOLS = ("pi_plans_pending", "pi_plans_resolve")
PI_DESKTOP_INPUT_TOOLS = ("pi_asks_pending", "pi_asks_resolve")
# 执行端提问的最长等待。24h 会让无人值守流程停摆整天（历史多轮就是卡在这里），
# 默认降到 1h：超时按既有失败处理转人工，用户仍可在设置里调高。
EXECUTION_QUESTION_MAX_WAIT_SECONDS = 3600
PI_DESKTOP_EXEC_MODE = "goal"
# 派发就绪（exec-capabilities / probe / worker 工具门）要求的完整工具集：
# 基础工具 + Goal 契约审批工具，缺任一即判不可用（不做事后半残派发）。
PI_DESKTOP_DISPATCH_TOOLS = (PI_DESKTOP_REQUIRED_TOOLS
                             + PI_DESKTOP_GOAL_TOOLS + PI_DESKTOP_INPUT_TOOLS)
# T5-A（protocol §5.23.10）：Goal 报告只读工具。旧记录沿历史能力门；
# 新 kp-stage-v1 执行在 worker 原生启动前还要求 verification_report 语义能力。
PI_DESKTOP_GOAL_REPORT_TOOLS = ("pi_goal_report_list", "pi_goal_report_get")
# T6（protocol §5.23.10）：`pi_session_create.inputSchema.properties.projectName`
# 是旧 Plus 与新 Plus 的兼容门；缺字段 → 明确阻断，不静默派发 UUID 名称。
PI_SESSION_CREATE_PROJECT_NAME_CAPABILITY = "projectName"
PI_DESKTOP_NAMING_CAPABILITY_MISSING = "版本缺少工作区命名能力"
# MCP 单请求上限 2 MiB——计划正文超限在发送前明确失败，不截断。
PI_DESKTOP_MCP_MAX_REQUEST_BYTES = 2 * 1024 * 1024

# v4（protocol §5.24.1）：四个模型调用点各自的后端词表与缺省值。缺字段一律
# 按旧语义解释（codex/pi），旧数据零迁移；切换后端不删除另一分支字段。
PLANNER_BACKENDS = ("codex", "pi_desktop", "claude", "codex_desktop", "qoder")
PLANNER_BACKEND = "codex"
# kp-e02：控制端配置已退役（dispatch/monitor/delivery 是确定性流程）——
# controller_backend 的词表、缺省值、字段名与控制端会话模式常量都已删除。
REVIEW_BACKENDS = ("pi", "pi_desktop", "claude", "codex", "codex_desktop", "qoder")
REVIEW_BACKEND = "pi"

# v4 工具门（protocol §5.24.2）：控制端不建 Goal 会话，只需基础工具；
# 计划/Review 需读并安全关闭产物检点，故要求基础 + 契约审批工具。
PI_DESKTOP_CONTROLLER_TOOLS = PI_DESKTOP_REQUIRED_TOOLS
PI_DESKTOP_PLAN_TOOLS = PI_DESKTOP_REQUIRED_TOOLS + PI_DESKTOP_GOAL_TOOLS
# 各角色的 Plus 会话模式：规划与 Review plan + auto；任务执行 goal。
# kp-e02：控制端会话（agent 模式）已随确定性调度退役。
PI_DESKTOP_PLAN_MODE = "plan"
# 规划独立于 Review 权限；新请求使用 auto，既有请求保留其固化快照。
PI_DESKTOP_PLANNER_PERMISSION_MODE = "auto"
# Review 新轮次使用 auto；与规划权限独立，历史快照不改写。
PI_DESKTOP_REVIEW_PERMISSION_MODE = "auto"
# 兼容既有 ask 轮次（Plan 模式本身不是 OS 只读沙箱）。
PI_DESKTOP_READONLY_PERMISSION_MODE = "ask"
# v4：Review 最终答复的结论与 fix 优先级枚举（后者与 bridge.VALID_PRIORITIES
# 同源，新增值须两处同步）。
REVIEW_CONCLUSIONS = ("pass", "changes_requested", "blocked")
REVIEW_FIX_PRIORITIES = ("no-priority", "low", "medium", "high", "urgent")
# T5-D（protocol §5.23.10）：执行终态落地后给 Host 完成 outbox/报告发布的宽限
# （期间只读查询，绝不重发 prompt）。
GOAL_REPORT_GRACE_SECONDS = 60.0
# 报告不可读/损坏时最多允许的有界重读次数（此后交人工，区分于「已验证失败」）。
GOAL_REPORT_MAX_REREAD = 1


# 能力/环境查询的进程接缝（protocol.md §5.17.2）：测试经 env 指向隔离夹具。
DEFAULT_PI_HOME = "~/.pi"
DEFAULT_PI_BIN = "pi"

# pi 轮次启动与超时（protocol.md §5.18.3/§5.18.4）。
DEFAULT_PI_START_WAIT_SECONDS = 30   # dispatch-start 等待 session 事件的上限
DEFAULT_PI_ROUND_TIMEOUT_SECONDS = 14400  # 4h：超时 → 明确异常，不自动重提

# 会话消息读取缺省页大小（protocol §5.15.5 session-messages limit 省略时）。
DEFAULT_SESSION_MESSAGE_LIMIT = 500

# task.status values that block archive/trash (protocol.md §5.15.2):
# planning / dispatch-in-flight / executing / reviewing.
ARCHIVE_BLOCKED_STATUSES = frozenset(
    {"planning", "dispatching", "prepared", "submitting", "running", "in_review"}
)

# 执行轮次运行记录会话读取（v1.6：pi 轮次 events.jsonl + job.json）。
DEFAULT_SESSION_POLL_SECONDS = 2
# 运行记录根目录缺省值；可被 DB setting ``session_runs_root`` 覆盖（字符串路径，
# 支持 ~ 展开；空字符串视为未设置），或经 list-sessions payload 临时覆盖。
DEFAULT_SESSION_RUNS_ROOT = "~/Library/Application Support/KaneoPilot/runs"
# list-sessions 缺省模式：root 下任务目录数超过该阈值时轻量核验（只 stat 不读
# 文件内容），associated 态由 get-session/session-messages 补齐。
LIST_SESSIONS_LIGHT_THRESHOLD = 50

# Public builds contain no service-specific identities. Configure locally.
PROJECTS = {}
WORKSPACE_ID = ""

TODO_SLUGS = {"to-do", "todo"}
REVIEW_SLUGS = {"in-review", "review"}
DONE_SLUGS = {"done"}
IN_PROGRESS_SLUG = "in-progress"

STAGES = ("plan", "dispatch", "monitor", "review", "delivery")

# task.status lifecycle values (protocol.md §2).
TASK_STATUSES = (
    "needs_plan", "planning", "ready", "dispatching", "prepared",
    "submitting", "running", "in_review", "needs_user", "done",
)
DISPATCH_MID_STATUSES = ("dispatching", "prepared", "submitting")

REQUEST_KINDS = ("plan-scan", "plan", "dispatch", "monitor", "review", "delivery")
KIND_STAGE = {
    "plan-scan": "plan",
    "plan": "plan",
    "dispatch": "dispatch",
    "monitor": "monitor",
    "review": "review",
    "delivery": "delivery",
}

# Claim guards (protocol.md §4.4): kind -> allowed task.status set (None = no task).
CLAIM_GUARDS = {
    "plan": {"needs_plan"},
    "dispatch": {"ready"},
    "monitor": {"running", "in_review"},
    "review": {"in_review"},
    "delivery": {"in_review"},
    "plan-scan": None,
}

# enqueue kind inference (protocol.md §5.3).
ENQUEUE_INFER = {
    "needs_plan": "plan",
    "ready": "dispatch",
    "running": "monitor",
    "in_review": "review",
}

# Board columns (protocol.md §2 看板列, state-model.md §2.1) — fixed order.
BOARD_COLUMNS = (
    "needs_plan", "todo", "in_progress", "in_review", "done", "failed",
)

# needs_user failure_code values that mean a real failure (→ failed column,
# protocol.md §5.14.1); every other code is a block classified by failure_stage.
BOARD_FAILURE_CODES = frozenset(
    {"validation_failed", "dispatch_failed", "execution_failed", "plan_failed"}
)

# Frontmatter requirements (protocol.md §6).
PLAN_META_REQUIRED = (
    "task_id", "project_id", "project_name", "repository", "source_sha256",
    "requirements_sha256", "planner_model", "reasoning_effort",
    "implementation_status", "generated_at",
)
PLAN_META_REQUIRED_REVIEW_FIX = PLAN_META_REQUIRED + (
    "review_report_path", "review_report_sha256",
    "review_source_task_id", "review_key",
)
STANDARD_PLANNER = {"planner_model": "gpt-6-astra", "reasoning_effort": "medium"}
REVIEW_FIX_PLANNER = {"planner_model": "gpt-5.6-sol", "reasoning_effort": "xhigh"}

# protocol §5.27：任务内一次性 AI 处理（合并冲突 / 构建失败 / 检查失败）共用同一
# direct 修复链。判断「本修复是否由 AI 处理入口授权」时统一引用此集合，避免各处
# 手写元组漂移。
AI_ACTION_KINDS = ("merge_conflict", "build_failure", "check_failure")

# protocol §5.27（2026-11-19）：一次性 AI 处理可单独指定模型。只覆盖 Plus 分支的
# model_id / thinking_level，其余字段仍跟随通用执行配置；空块 = 跟随通用配置。
# 快照在准备时读取一次并随 action_config 冻结，改设置只影响新的候选。
ONE_SHOT_CONFIG_KEY = "one_shot"
ONE_SHOT_CONFIG_KEYS = ("model_id", "thinking_level")

REVIEW_MARKER_PREFIX = "<!-- codex-kaneo-review:"

DISPATCH_INSTRUCTION = (
    "任务标识：{marker}。读取并完整执行所附计划，保留现有改动，"
    "按计划使用 subagent 和独立 worktree，完成验证并报告结果。"
)

# v1.6（protocol §5.18.3）：新 claim（backend=pi）的无附件指令形态。
DISPATCH_INSTRUCTION_PI = (
    "任务标识：{marker}。读取并完整执行计划文件 {plan_path}，"
    "保留现有改动，按计划使用 subagent 和独立 worktree，完成验证并报告结果。"
)

DEFAULT_LEASE_SECONDS = 1200
DEFAULT_MONITOR_INTERVAL_SECONDS = 120
BUSINESS_TICK_FRESH_SECONDS = 300
DEFAULT_PLAN_SCAN_INTERVAL_HOURS = 24
DEFAULT_PLAN_SCAN_ANCHOR = "09:00 Asia/Shanghai"

VALID_RESOLVE_ACTIONS = (
    "retry", "restore", "accept_duplicate", "mark_sent",
    "replan", "release_lost", "mark_done", "dismiss", "resume", "accept_verification", "recover_review", "reverify", "retry_verification", "revert_engine_fix", "continue_delivery", "await_input",
)

ERROR_CODES = (
    "bad_request", "not_found", "conflict", "stale_run", "busy", "paused",
    "guard_failed", "validation_failed", "remote_unavailable",
    "remote_conflict", "evidence_invalid", "send_conflict", "already_done",
    "migration_needed", "internal",
)


def _home() -> Path:
    return Path.home()


def app_support() -> Path:
    return Path(os.environ.get(
        "KANPILOT_APP_SUPPORT",
        str(_home() / "Library" / "Application Support" / "KaneoPilot"),
    )).expanduser()


def default_db_path() -> Path:
    override = os.environ.get("KANPILOT_DB")
    if override:
        return Path(override).expanduser()
    return app_support() / "kanpilot.db"


def plan_root() -> Path:
    return Path(os.environ.get(
        "KANPILOT_PLAN_ROOT", str(_home() / "Documents" / "Code" / "Plan"),
    )).expanduser()


def repos_root() -> Path:
    return Path(os.environ.get(
        "KANPILOT_REPOS_ROOT",
        str(_home() / "Documents" / "Code" / "Project" / "Personal Project"),
    )).expanduser()


def legacy_state_root() -> Path:
    return Path(os.environ.get(
        "KANPILOT_LEGACY_ROOT",
        str(_home() / "Library" / "Application Support" / "Codex"),
    )).expanduser()


def review_reports_root() -> Path:
    """评审报告根（v4 §5.24.5）：默认 ``<APP_SUPPORT>/reports``。

    `register-review`/`dispatch_validate` 用它做 ``util.inside`` 边界校验，因此
    写入方与校验方必须同一根。v3 的 ``<LEGACY_ROOT>/KaneoReviewer/reports`` 仅作
    历史路径，不再是默认；``KANPILOT_REPORTS_ROOT`` 覆盖仍然生效（隔离夹具与
    需要保留旧目录的部署可用）。
    """
    return Path(os.environ.get(
        "KANPILOT_REPORTS_ROOT",
        str(app_support() / "reports"),
    )).expanduser()


def sources_dir() -> Path:
    return Path(os.environ.get(
        "KANPILOT_SOURCES_DIR", str(app_support() / "sources"),
    )).expanduser()


def default_session_runs_root() -> Path:
    """headless 运行记录默认根目录（protocol.md §5.15.5）。动态解析 constants.app_support() / "runs" """
    if DEFAULT_SESSION_RUNS_ROOT != "~/Library/Application Support/KaneoPilot/runs":
        return Path(DEFAULT_SESSION_RUNS_ROOT).expanduser()
    return app_support() / "runs"


def core_root() -> Path:
    return Path(__file__).resolve().parent.parent


def pi_home() -> Path:
    """pi 家目录（protocol.md §5.17.2，v1.6）：KANPILOT_PI_HOME > PI_HOME >
    ~/.pi。测试经 env 指向隔离夹具，不读用户真实配置。"""
    override = os.environ.get("KANPILOT_PI_HOME") or os.environ.get("PI_HOME")
    if override:
        return Path(override).expanduser()
    return Path(DEFAULT_PI_HOME).expanduser()


def pi_bin() -> str:
    """pi 可执行（protocol.md §5.17.2）：KANPILOT_PI_BIN > PATH 上 pi >
    ~/.npm-global/bin/pi（Finder 启动的 app PATH 不含用户 bin 目录时的
    回退）。返回值优先为可直接执行的绝对路径。"""
    override = os.environ.get("KANPILOT_PI_BIN")
    if override:
        return override
    import shutil

    found = shutil.which(DEFAULT_PI_BIN)
    if found:
        return found
    fallback = _home() / ".npm-global" / "bin" / "pi"
    if fallback.is_file():
        return str(fallback)
    return DEFAULT_PI_BIN


def agents_dir() -> Path:
    """agent.md 预设目录（protocol.md §5.17.1，v1.6）：
    KANPILOT_AGENTS_DIR > <app_support>/agents。agent_preset 对应
    该目录下 ``<name>.md`` 文件（经 pi --system-prompt 注入）。"""
    override = os.environ.get("KANPILOT_AGENTS_DIR")
    if override:
        return Path(override).expanduser()
    return app_support() / "agents"


_WORKFLOW_BEGIN = "<!-- development-workflow:begin v1 -->"
_WORKFLOW_END = "<!-- development-workflow:end -->"
_PROJECT_ID_RE = re.compile(r"[a-z0-9]+(?:-[a-z0-9]+)*\Z")
_AGENTS_PROJECT_ID_RE = re.compile(r"^Project-ID:\s*([^\r\n]+)$", re.MULTILINE)
_PARENT_PROJECT_PREFIX = {
    "personal project": "personal",
    "personal-project": "personal",
    "fork project": "fork",
    "fork-project": "fork",
}


def project_dir_name(repository) -> str:
    """Resolve the unified Project Worktree container directory name for a repository.

    Priority:
    1. ``Project-ID: <id>`` in ``<repository>/AGENTS.md`` (regular non-symlink file).
    2. Parent directory mapping (``Personal Project`` -> ``personal-<slug>``,
       ``Fork Project`` -> ``fork-<slug>``).
    3. Fallback to the repository directory name.
    """
    path = Path(repository).expanduser().resolve()
    name = path.name
    if not name:
        return ""
    agents = path / "AGENTS.md"
    if agents.is_file() and not agents.is_symlink():
        try:
            text = agents.read_text(encoding="utf-8", errors="ignore")[:65536]
        except OSError:
            text = ""
        block = text
        if _WORKFLOW_BEGIN in text:
            start = text.index(_WORKFLOW_BEGIN) + len(_WORKFLOW_BEGIN)
            end = text.find(_WORKFLOW_END, start)
            if end != -1:
                block = text[start:end]
        matches = [match.strip() for match in _AGENTS_PROJECT_ID_RE.findall(block)]
        if len(matches) == 1 and _PROJECT_ID_RE.fullmatch(matches[0]):
            return matches[0]
    prefix = _PARENT_PROJECT_PREFIX.get(path.parent.name.strip().lower())
    if prefix:
        slug = re.sub(r"[^a-z0-9]+", "-", name.lower()).strip("-")
        if slug:
            return f"{prefix}-{slug}"
    return name


def worktrees_root(setting_value=None) -> Path:
    """独立 worktree 根（protocol.md §5.18.1）：settings.worktrees_root >
    KANPILOT_WORKTREES_ROOT > <app_support>/worktrees。"""
    if isinstance(setting_value, str) and setting_value:
        return Path(setting_value).expanduser()
    override = os.environ.get("KANPILOT_WORKTREES_ROOT")
    if override:
        return Path(override).expanduser()
    return app_support() / "worktrees"


def repo_path_for(project_name: str) -> Path:
    return repos_root() / project_name

def codex_home() -> Path:
    """Codex CLI 家目录（protocol.md §5.22.3，v2）：KANPILOT_CODEX_HOME >
    CODEX_HOME > ~/.codex。只查 auth.json 存在性，不读凭据值。"""
    override = os.environ.get("KANPILOT_CODEX_HOME") or os.environ.get("CODEX_HOME")
    if override:
        return Path(override).expanduser()
    return Path(DEFAULT_CODEX_HOME).expanduser()


def codex_bin() -> str:
    """Codex 可执行：KANPILOT_CODEX_BIN > PATH 上 codex >
    ~/.npm-global/bin/codex 回退（与 pi_bin 同策略）。"""
    override = os.environ.get("KANPILOT_CODEX_BIN")
    if override:
        return override
    import shutil

    found = shutil.which(DEFAULT_CODEX_BIN)
    if found:
        return found
    fallback = _home() / ".npm-global" / "bin" / DEFAULT_CODEX_BIN
    if fallback.is_file():
        return str(fallback)
    return DEFAULT_CODEX_BIN


def planner_inputs_root(setting_value=None) -> Path:
    """规划材料不可变根目录（protocol §5.22.1）：settings.planner_inputs_root
    > KANPILOT_PLANNER_INPUTS > <app_support>/planner_inputs。"""
    if isinstance(setting_value, str) and setting_value:
        return Path(setting_value).expanduser()
    override = os.environ.get("KANPILOT_PLANNER_INPUTS")
    if override:
        return Path(override).expanduser()
    return app_support() / "planner_inputs"

# v5 deterministic automation and branch delivery (protocol §5.27).
DELIVERY_EXECUTOR_ID = "kaneo-delivery"
DELIVERY_SYNC_FAST_SECONDS = 300
DELIVERY_SYNC_FAST_WINDOW_SECONDS = 3600
DELIVERY_SYNC_SLOW_SECONDS = 1800
# 合并门连续未就绪多久后升级为待处理（避免每五分钟空转十小时）。
MERGE_STALL_SECONDS = 1800
INTAKE_INTERVAL_SECONDS = 300
INTAKE_MAX_ADOPT_PER_PASS = 3
INTAKE_LABEL_LOOKUPS_PER_PASS = 20
INTAKE_LABEL_RECHECK_SECONDS = 1800
RELEASE_DEFAULTS = {
    "enabled": False, "channel": "prerelease",
    "workflow_path": ".github/workflows/pilot-release.yml", "workflow_ref": "main",
    "version_base": "0.1.0", "required_assets": [], "required_jobs": [],
}
AUTOMATION_DEFAULTS = {
    "enabled": False, "label_filter": [], "auto_confirm_plan": True, "auto_merge_pr": False,
    "max_fix_rounds": 2, "max_task_minutes": 240, "max_task_cost_usd": 10.0,
    "delivery_base": None, "release": RELEASE_DEFAULTS,
    "policy_revision": 0, "updated_at": None,
}
AUTOMATION_GLOBAL_DEFAULTS = {"max_active_tasks": 2}
KANEO_MARKER_PREFIX = "[kaneopilot:"
DELIVERY_BRANCH_PREFIX = "kaneo/"
DELIVERY_BLOCKED_PATTERNS = (".env", ".env.*", "*.pem", "*.key", "*.p12", "id_rsa*")
DELIVERY_ALLOWED_NAMES = (".env.example",)
DELIVERY_MAX_FILE_BYTES = 5 * 1024 * 1024
# 构建产物：执行器在工作树跑 verify 时必然产生（Python 的 __pycache__/.pyc、
# pytest/mypy/ruff 缓存、node_modules、dist/build、.DS_Store 等）。它们不是任务
# 交付物——提交进去会把本机二进制差异带进分支，多个任务分支间因内容不同而
# add/add 冲突（沙盒 PR #2/#3 CONFLICTING 的根因）。目录模式以 "/" 结尾，
# 匹配路径中任意一段；其余按文件名 fnmatch。
DELIVERY_ARTIFACT_PATTERNS = (
    "__pycache__/", "*.py[cod]", ".pytest_cache/", ".mypy_cache/",
    ".ruff_cache/", ".tox/", ".coverage", "htmlcov/", "*.egg-info/",
    "node_modules/", "dist/", "build/", ".DS_Store", "Thumbs.db",
    ".venv/", "venv/", "*.so", "*.dylib", "*.class", "*.o", "*.a",
)
CLI_PLAN_DEFAULT_BUDGET_USD = 5.0
CLI_REVIEW_DEFAULT_BUDGET_USD = 5.0
CLI_MIN_BUDGET_USD = 0.5
AUTOMATION_REVIEW_BACKENDS = ("pi_desktop", "claude", "codex", "codex_desktop", "qoder")
DISPATCH_INSTRUCTION_BRANCH = (
    "任务标识：{marker}。当前目录 {worktree} 是本任务专用分支 {branch} 的工作树，直接在这里完整执行{plan_ref}。"
    "可以按计划使用 subagent，但所有改动必须落在本工作树；不要新建 worktree 或分支，不要 commit、push、reset、stash、rebase 或切换分支；"
    "提交与推送由调度台完成。每条 verify 命令分别使用一次终端工具调用执行，保留该调用的真实退出码；"
    "不将多项检查合并到同一次调用，也不用 echo 或文字总结代替退出码。最终答复逐条列出命令与退出码。"
)
# 所有引擎模式由执行端完成验证，调度台仅核对执行端提交的 Goal 报告。
DISPATCH_INSTRUCTION_BRANCH_LIVE = DISPATCH_INSTRUCTION_BRANCH
EXECUTION_VERIFICATION_COMMON_INSTRUCTION = (
    "验证由你在当前任务工作树执行，调度台不会替你运行检查。"
    "完成全部代码修改后，逐条执行计划 verify 块的命令，每条使用独立终端工具调用并保留真实退出码；"
    "不要合并多项检查或用 echo/文字总结替代工具结果。验证结束后不要再修改源码或文件，如需修改请重新逐条验证。"
)
EXECUTION_VERIFICATION_INSTRUCTION = EXECUTION_VERIFICATION_COMMON_INSTRUCTION + (
    "最后调用 SubmitGoalReport 提交结构化 Goal 报告，在 checks 中为每条冻结 verify 命令各写一条记录："
    "command 为计划中的命令原文，exitCode 为真实退出码，result 为 passed 或 failed。"
    "调度台以该报告为唯一结果来源，文字总结不能替代报告。环境缺失或失败请如实报告，最终答复逐条列出命令、退出码与剩余问题。"
)
CODEX_EXECUTION_REPORT_INSTRUCTION = (
    "最终答复只返回符合本轮 JSON Schema 的 JSON 对象：status、summary、checks、questions。"
    "checks 只记录实际执行过的冻结 verify 命令，command 为命令原文，exit_code 为真实整数退出码；"
    "completed 必须逐条覆盖全部冻结命令，needs_input 或 failed 可只列实际已运行项，未运行项及原因写入 summary 或 questions。"
    "全部工作、检查和计划要求的真实验收均完成才返回 completed；明确的执行或检查失败返回 failed 并在 summary 中说明原因。"
    "需要用户补充材料、测试设备、权限或授权测试会话、完成人工操作或真实验收、作出决定时，返回 needs_input 并填写 questions。"
    "每个问题写明具体缺口、可执行下一步和解除条件，保留现有成果并等待回答。"
    "检查全部通过或产物已生成，但仍缺上述验收条件时，属于等待补充材料或决定，不要报告 failed，也不能提前报告 completed。"
    "不得编造未运行检查的退出码。报告由 Codex CLI 输出文件接收，调度台会同时核对原生命令退出码和源码快照。"
)
CODEX_EXECUTION_VERIFICATION_INSTRUCTION = EXECUTION_VERIFICATION_COMMON_INSTRUCTION + CODEX_EXECUTION_REPORT_INSTRUCTION

AUTOMATION_FAILURE_STAGES = {
    "verification_environment_failure": "monitor", "fix_branch_unavailable": "monitor",
    "verification_unconfirmed": "monitor", "branch_exists": "plan", "delivery_base_unknown": "plan",
    "fix_rounds_exhausted": "review", "auto_budget_exceeded": "review", "automation_stopped": "review",
    "review_backend_unsupported": "review", "delivery_blocked_files": "delivery", "delivery_commit_failed": "delivery",
    "no_changes": "delivery", "branch_diverged": "delivery", "gh_unavailable": "delivery", "pr_closed": "delivery",
    "merge_checks_stalled": "delivery", "delivery_unknown": "delivery",
    "gh_missing": "delivery", "gh_timeout": "delivery", "gh_not_logged_in": "delivery",
}
AUTOMATION_FAILURE_CODES = frozenset(AUTOMATION_FAILURE_STAGES)


def gh_bin() -> str:
    return os.environ.get("KANPILOT_GH_BIN", "gh")


def claude_bin() -> str:
    return os.environ.get("KANPILOT_CLAUDE_BIN", "claude")


def qoder_bin() -> str:
    """Explicit override, PATH CLI, then user installs absent from Finder PATH."""
    import shutil
    found = (os.environ.get("KANPILOT_QODER_BIN")
             or shutil.which("qoder") or shutil.which("qodercli"))
    if found:
        return found
    for fallback in (_home() / ".qoder" / "entry" / "qoder",
                     _home() / ".local" / "bin" / "qodercli"):
        if fallback.is_file() and os.access(fallback, os.X_OK):
            return str(fallback)
    return "qoder"
