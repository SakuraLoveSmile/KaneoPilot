# kp-ws01 规划/Review 会话的工作区归属与标题

- 任务编号：kp-ws01-plan-session-workspace
- 状态：实现中（代码与隔离测试完成，实机待体验）
- 日期：2026-11-24（台北）
- 历史来源：基于 `main@28ba4e0` 的任务提交 `35c4d4a`。

## 目标与范围

修两处 Pi Desktop 侧观感问题（起因：一个 MediaPlayer 任务的规划停在 Pi 的 `plan` 项目里，且一条规划在侧边栏堆出多条同名会话）：

1. 规划、Review 建会话时把任务所属项目名与会话标题传给 Plus，不再让 Plus 用 worktree 目录名（`plan`/`review`）当工作区名。
2. 规划会话标题带规划轮次序号，同一任务的多次尝试在 Plus 侧可区分。

不在本次范围：工作树物理根按项目分离（见下「遗留」）、Pi 侧存量项目的改名、会话归档删除（Plus 控制面未提供该工具）。

## 已确认决定

- 展示名只用于展示，不参与身份、去重、路径或权限判定（沿用 protocol §5.23.10）。
- 规划/Review 与执行轮次同口径传 `projectName`；回显不符时不下发 prompt、保留会话 ID、`failure_code=plan_session_naming_mismatch`，且不自动重试（该码不在 `_PLANNER_RETRY_FAILURES`）。
- 旧版 Plus 不回显 `projectName` 时只记 `session_naming.workspace_verified=false`，继续本轮，不阻断规划。
- 复用一个 Pi 会话跨请求续写不在本次实现：`needs_input` 结束的轮次没有持久 turn，跨请求复用会改变 §5.22.3 的续接语义；改用可区分标题解决「多条同名会话」。

## 变更清单

- `core/kanpilot/pi_desktop_planner.py`：新增 `_workspace_display_name` / `_plan_round_ordinal` / `_session_display_title` 与模块级 `_naming_record`；`_fresh` 传 `title`/`project_name` 并在下发 prompt 前校验回显。
- `core/kanpilot/pi_desktop_review.py`：`_create_plan_session` 接受 `project_name`/`session_title`；`_fresh_round` 写入 `workspace_display_name`（`task.project_name`）与 `session_display_name`（`任务标题 · Review`）。
- `core/kanpilot/engine/attention.py`：`plan_session_naming_mismatch` → `needs_plan_input`。
- `docs/protocol.md` §5.23.10：补「规划与 Review 同口径」一条。
- `core/tests/test_plus_planner.py`：fake 回显 `projectName`（含 `echo|none|自定义` 开关），新增 3 条用例。
- `core/tests/test_plus_review.py`：新增 2 条用例。

## 验收场景

- 规划会话：`pi_session_create` 带 `projectName=<项目名>`、`title=<任务标题> · 规划 · 第N次`；Job 记 `session_naming`，回显一致时 `workspace_verified=true`。
- 回显不符：不下发 `agent_prompt`，请求 failed、`failure_code=plan_session_naming_mismatch`，只建过一次会话。
- 旧版不回显：照常规划到 ready，`workspace_returned` 为空、`workspace_verified=false`。
- Review：会话带 `projectName=<项目名>` 与 `<任务标题> · Review`。

## 实测

- `cd core && python3 -m pytest tests/test_plus_planner.py tests/test_plus_review.py tests/test_cli_review.py -q` → **149 passed, 20 subtests passed**（442.91s）。
- `cd core && python3 -m pytest tests/test_engine_attention_cmd.py tests/test_engine_board_attention.py tests/test_engine_retry.py -q` → **30 passed, 2 subtests passed**。
- 新增用例 `-k 'naming or project_name or round_title'` → 5 passed（planner 3 + review 2）。
- `python3 -m py_compile` 五个改动文件通过。

## 2026-11-24 未验证与遗留

- 未在真实 Plus（Pi Desktop）上跑一轮规划验证侧边栏显示；需一次真实规划后核对 Pi 的 `projects.name` 是否为新项目名。
- Pi 侧存量项目（如 id 43 名为 `plan`）不会被改名；历史会话保留原状。
- 工作树物理根仍为全局单根（`settings.worktrees_root`），所有项目的 plan/run/review worktree 都落在 `personal-kaneopilot/managed-worktrees/<task>/<stage>`；按项目分根属独立改造。

## 2026-12-04 · 接入开发线

- 基线 `dev@83f9ecd`，目标 `dev`。原分支的规划与 Review 会话命名已随项目工作区改动进入开发线。此次恢复规划工作区名不匹配时的关注项分类，并补齐协议及任务记录。
- 通过 `attention-list` 回归验证原因归入 `needs_plan_input`，同时保留原始失败码。规划和评审命名使用隔离的模拟 Plus 服务核验。

## 2026-12-04 · 开发版交付

- [PR #43](https://github.com/SakuraLoveSmile/KaneoPilot/pull/43) 已合入 `dev@68363fb`。三项修复一起从 `669082b` 发布[开发版 v0.6.2-dev.551](https://github.com/SakuraLoveSmile/KaneoPilot/releases/tag/v0.6.2-dev.551)。
- 合并后的 54 项本地定向测试通过。[集成构建 #550](https://github.com/SakuraLoveSmile/KaneoPilot/actions/runs/47262037621) 与[发布构建 #551](https://github.com/SakuraLoveSmile/KaneoPilot/actions/runs/47262069087) 均成功。已下载并核对全部四项资产、DMG 内 App 签名及三处随包源码。
- 状态：待体验。此次核验覆盖安装包，开发版更新后的真实任务操作仍待体验。
