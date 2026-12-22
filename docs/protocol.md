# KaneoPilot 固定命令协议 v1

本文件是桌面端、pi 执行端与调度核心之间唯一的接口约定。任何改动只能由主 agent 发布新版本；实现者不得自行增删字段或语义。

## 1. 调用方式

核心是本地 CLI：`kanpilot`（实质为 `python3 <core>/kanpilot.py`）。文中的 `python3 …` 是进程形态的简写：核心及其拉起的子进程使用同一个解释器（`sys.executable`）。Mac App 内就是 App 内置的 Python 运行时（`Contents/Resources/python/bin/python3`，不查 `PATH`，见 [build-release.md](build-release.md)「内置 Python 运行时与架构」），开发与夹具可用环境变量 `KANPILOT_PYTHON` 指定；开发 CLI 直接用 `python3`。所有命令：

```
kanpilot <command> [--json '<payload>'] [--db <path>]
```

- 无 `--json` 时从 stdin 读 JSON payload（可为空对象 `{}`）。
- 成功：stdout 输出**单个 JSON 对象**，exit 0。
- 失败：stdout 输出 `{"error": "<人类可读原因>", "code": "<稳定错误码>"}`，exit 1。stderr 可含诊断，不得含凭据。
- 所有时间一律 ISO 8601 UTC（`YYYY-MM-DDTHH:MM:SS.ffffff+00:00`）；展示层自转时区。
- DB 路径解析顺序：`--db` > `KANPILOT_DB` 环境变量 > 默认 `~/Library/Application Support/KaneoPilot/kanpilot.db`。
- 未知命令、payload 缺必填字段、含未知字段均报 `bad_request`。
- 每个命令是独立进程调用；调用方不得假设进程存活等于操作存活（见心跳/失联语义）。

软件自身更新独立于调度命令：原生更新器按「静态更新索引 → 固定版本 manifest → 固定标签资产」的数据流读取元数据（索引暂不可用时才有限回退固定 GitHub API）、校验包并提供系统安装入口；Mac 随资源打包的 `app_update_installer.py` 仅在现有 App 安全退出门控后替换 App。更新器及助手均不读写调度 SQLite、任务或凭据，也不增加手机调度接口。索引契约见 [build-release.md](build-release.md#软件更新静态索引v1)，通道、清单与安装规则见 [build-release.md](build-release.md#app-内获取更新)。

## 2. 概念模型

- **task**：一个被跟踪的 Kaneo 任务。`task_id` 是 Kaneo 任务 ID。
- **request**：发给执行端的一次性工作项。`stage ∈ plan|dispatch|monitor|review`。同一 `idempotency_key` 只允许一个活动请求（`queued|claimed`）。
- **attempt**：一次领取执行记录（含证据）。request 被 claim 即产生 attempt。
- **event**：不可变时间线条目。
- **stage**：`plan`（规划）、`dispatch`（派发）、`monitor`（执行监控）、`review`（评审）。

### task.status（生命周期，单一字段）

| status | 含义 |
|---|---|
| `needs_plan` | 已发现/需求已变，无有效计划 |
| `planning` | plan 请求已被领取，计划制作中 |
| `ready` | 计划已发布，可派发（含尚无请求与请求排队中两种显示态） |
| `dispatching` | dispatch 请求已领取，UI 准备中 |
| `prepared` | UI 证据已核验，待触发发送 |
| `submitting` | Kaneo 已转 in-progress，待确认消息发出 |
| `running` | 已确认发送，pi worker 执行中 |
| `in_review` | 已进入评审阶段 |
| `needs_user` | 阻塞，需人工决定 |
| `done` | 已完成；是否归档由 save_state 独立表示 |

### request.status

`queued` → `claimed` → `succeeded | failed | cancelled`。`claimed` 且 `lease_expires_at < now` 在读取层派生为 **lost（执行端失联）**——状态仍保持 `claimed`，不自动释放、不自动重发。

### 显示态（派生，服务端在 `list-tasks`/`get-task` 计算）

`display_status` ∈ `待规划|规划中|就绪|已排队|派发中|执行中|评审中|需人工|执行端失联|已完成|已归档`：

- task `ready` 且有 `queued` dispatch 请求 → `已排队`
- task `ready` 无活动请求 → `就绪`
- task `dispatching|prepared|submitting` → `派发中`；其 claimed 请求失联 → `执行端失联`
- task `running|in_review|planning` 同理叠加失联显示
- task `needs_user` → `需人工`（附 `failure_reason`/`blocked_summary`）
- task `done` 且 `save_state=active` → `已完成`；已归档记录保持 `已归档`，不把完成等同于归档。
- `delivery.auto_merge` 为历史合并回执；读侧在 task 已 `done`、当前 head 与回执一致且 PR 为 `MERGED`/有 merged_at 时，将本轮提示显示为“PR 已合并，任务已完成”。仍在 `in_review` 时保持“等待完成同步”，不提前显示完成；不改写历史回执或触发远端操作。
- 其余直译

### 看板列（board_column，派生，桌面唯一分列依据）

`board_column` ∈ `needs_plan|todo|in_progress|in_review|done|failed`，由核心在 `list-tasks`/`get-task` 统一计算；桌面不得按中文标签、计划文件或历史失败记录自行归列。每个任务恰出现一次。

非 `needs_user` 状态直映射：

| task.status | board_column |
|---|---|
| `needs_plan` `planning` | `needs_plan` |
| `ready` `dispatching` `prepared` `submitting` | `todo` |
| `running` | `in_progress` |
| `in_review` | `in_review` |
| `done` | `done` |

`needs_user` 按**当前未解决的失败证据**分类（历史失败不覆盖恢复后状态）：

1. `send_state='unknown'`（发送不明）→ 不算失败，按 `failure_stage` 归列并附阻塞摘要；
2. `failure_code ∈ {validation_failed, dispatch_failed, execution_failed, plan_failed}` → `failed`（有明确证据的规划/派发/执行失败）；
3. 其余 `needs_user`（含 `remote_unavailable` `remote_conflict` `send_conflict` `send_unknown` `executor_lost` `interrupted_dispatch` `review_blocked` `observation_blocked` `reported` 及未识别码）→ 不算失败，按 `failure_stage` 归列并附阻塞摘要。

> **v1.3 起本节「看板列」以 §5.15.4 为准**：异常（needs_user、评审未通过、失联）统一进第六列 `failed`，由 `lifecycle_column` 保留生命周期位置、`exception` 给出结构化异常信息。v1.2 的 `failure_stage` 归列口径仅用于计算 `lifecycle_column`。

`failure_stage → board_column`：`needs_plan|planning|plan → needs_plan`；`ready|dispatching|prepared|submitting|dispatch → todo`；`running|monitor → in_progress`；`in_review|review → in_review`；`done → done`；缺失或不在表内（如历史 `needs_user` 值）时按 `task.stage` 同口径回退。

**失联不是失败**：任何列内 `claimed` 请求租约过期 → 保留本列，`blocked_reason` 标 `执行端失联`，`display_status` 照旧派生 `执行端失联`。

伴随字段（均在 TaskSummary/TaskDetail）：

- `board_substatus`（中文词表，列内当前子状态）：
  - `needs_plan`：`待规划`|`规划中`（planning）|`规划受阻`（阻塞归列）
  - `todo`：`就绪`|`已排队`（有 queued dispatch）|`派发中`（dispatching/prepared/submitting）|`派发受阻`（阻塞归列，含发送不明）
  - `in_progress`：`执行中`|`执行受阻`（阻塞归列）
  - `in_review`：`评审中`|`待修复`（当前周期结论 `changes_requested`，关联 `fix_task_id`）|`评审受阻`（阻塞归列）
  - `done`：`已完成`
  - `failed`：`规划失败`|`派发失败`|`执行失败`（按 failure_code；兜底 `失败`）
- `blocked_reason`：任一阻塞（needs_user 或活动请求失联）非空；失联时含失联请求 kind；失败列给具体原因。
- `last_checked_at`：最近一次执行观测时间 = max（最近 monitor/review 尝试 finished_at、活动请求 heartbeat_at、kaneo_checked_at），无则 null。
- `review_summary`：null 或 `{conclusion, registered_at, fix_task_id, review_key, report_path}`（当前周期；新一轮 in_review 起始即清空，下同）。
## 3. 命令总表

| 命令 | 使用方 | 副作用 |
|---|---|---|
| `doctor` | 桌面/运维 | 只读诊断（`--online` 时才访问网络） |
| `tick` | 执行端/桌面 | 按业务周期补建到期请求（v2 起不再建 plan-scan） |
| `overview` | 桌面 | 只读汇总 |
| `list-tasks` | 桌面 | 只读（默认排除 purged） |
| `get-task` | 桌面 | 只读（purged 返回只读审计详情） |
| `list-requests` | 桌面 | 只读（含失联派生态；`include_removed` 默认 false） |
| `get-request` | 桌面 | 只读：请求详情+attempts+合法动作+attention_state（v2） |
| `list-events` | 桌面 | 只读：标题/阶段/结果/中文摘要+游标翻页+搜索筛选（v2 扩展） |
| `enqueue` | 桌面 | 建请求（幂等；dispatch 支持 confirm_plan+expected_plan_sha256） |
| `set-priority` | 桌面 | 改排队顺序 |
| `set-paused` | 桌面 | 暂停/恢复领取 |
| `resolve` | 桌面 | 人工解除阻塞/释放失联（v2 起不再自动启动规划） |
| `recheck` | 桌面/执行端 | 重新核验远端+本地指纹 |
| `sync-tasks` | 桌面（手动获取） | 批量登记远端发现（v2 起不自动建 plan 请求） |
| `fetch-todos` | 桌面 | 只读：分页枚举远端 To Do+附件与不可选原因（v2） |
| `prepare-plan-input` | 桌面 | 建不可变规划材料目录（v2；不入队不调模型） |
| `start-plans` | 桌面 | 逐任务提交手动规划（v2；仅已授权项入队） |
| `claim` | 执行端 | 事务领取（含 tick；拒绝未授权规划请求） |
| `heartbeat` | 执行端 | 续租 |
| `report` | 执行端 | 记录请求结果 |
| `publish-plan` | 规划 runner | 登记已落盘计划（v2 新协议：request_id/run_id/planner_input_sha256） |
| `register-review` | review 执行端 | 登记评审结论与交付 |
| `create-review-fix` | review 执行端 | 受控创建修复任务（远端写；规划请求不再自动启动） |
| `repair-review-fix-workspace` | 本地修复入口 | 将尚未执行且完全干净的独立修复工作树快进到冻结的被评审提交，不启动规划或执行 |
| `advance-task` | monitor/review 执行端 | 受控 Kaneo 状态迁移（远端写） |
| `dispatch-prepare` | dispatch 执行端 | 核验 UI 证据 → prepared |
| `dispatch-begin-send` | dispatch 执行端 | 远端核验+转 in-progress → submitting |
| `dispatch-confirm` | dispatch 执行端 | 核验发送证据 → running |
| `dispatch-fail` | dispatch 执行端 | 失败记录 → needs_user |
| `migrate` | 主 agent/运维 | 备份并导入旧状态（幂等） |
| `archive-task` | 桌面 | 归档（移出活跃看板，可恢复） |
| `trash-task` | 桌面 | 移入本地回收站（可恢复） |
| `restore-task` | 桌面 | 从归档/回收站恢复（默认暂停自动推进） |
| `purge-task` | 桌面 | 仅从回收站永久从列表移除（v2；保留历史与文件） |
| `list-sessions` | 桌面 | 只读：按任务/执行轮次列出会话（含保存状态筛选） |
| `get-session` | 桌面 | 只读：会话详情与关联状态 |
| `session-messages` | 桌面 | 只读：按游标读取会话消息 |
| `trash-session` | 桌面 | 会话移入调度台回收站（幂等，不停进程不删文件） |
| `restore-session` | 桌面 | 会话从回收站恢复（幂等） |
| `purge-session` | 桌面 | 仅从回收站永久从列表移除该轮次（v2） |
| `get-exec-config` | 桌面 | 只读：PI 执行配置 |
| `set-exec-config` | 桌面 | 写 settings.exec_config（经能力校验，不改 pi 全局配置） |
| `exec-capabilities` | 桌面/执行端 | 只读：当前安装 pi 的能力与环境检查 |
| `pi-desktop-catalog` | 桌面 | 只读：获取 Plus provider/model 候选与默认值（T3.5，§5.23.6） |
| `dispatch-start` | dispatch 执行端 | 落盘启动意图并拉起该轮 pi worker（幂等） |
| `executor-status` | 桌面 | 只读：四个执行端 stage 的在途/最近一次运行状态（§5.19） |
| `get-plan` | 桌面 | 只读：已发布计划的核验正文（v3，§5.23.1） |
| `get-review-config` | 桌面 | 只读：Review 环境配置（v3，§5.23.4） |
| `set-review-config` | 桌面 | 写 settings.review_config（v3，§5.23.4；仅影响新 review 轮次） |
| `get-project-mappings` | 桌面 | 项目与本地仓库映射列表及状态；显式刷新成功时更新云端项目目录快照（T1，§5.26） |
| `set-project-mapping` | 桌面 | 写 settings.project_mappings（T1，§5.26；保存/停用/解除仓库映射） |
| `set-project-automation` | 桌面 | 更新项目自动处理策略与 revision（§5.27） |
| `set-automation-global` | 桌面 | 更新全局自动任务并发上限（§5.27） |
| `record-cost` | 角色 runner | 幂等登记该请求/轮次/阶段的成本（§5.27） |
| `delivery-commit` | monitor | 核验执行轮次并提交任务工作树（§5.27） |
| `delivery-publish` | delivery runner | 非强制推送、复用或创建 PR、写交付评论（§5.27） |
| `delivery-sync` | delivery runner | 读取 PR 状态并登记同步结果（§5.27） |
| `get-delivery-status` | 桌面 | 只读：读取 PR 状态、检查与合并门（§5.27） |
| `executor-instance` | App 调度器 | 登记/关闭本次 App 进程归属；不取消 Plus 会话或任务（§5.27） |
| `round-observe` | monitor 执行端 | 只读续接缺席的观察进程（幂等；不改任务状态，§5.23.7） |
| `get-goal-report` | monitor 执行端 | 只读：取回经身份/完整性校验的 Plus Goal 报告（T5，§5.23.10） |
| `record-goal-evaluation` | monitor 执行端 | 登记 AI 完成判定（幂等；校验 monitor claim 与报告底线，§5.23.10） |
| `report-execution-question` | worker | 登记/关闭当前轮次问题与等待区间（§5.28） |
| `save-execution-answers` | 桌面 | 保存当前问题草稿，不触达 Plus（§5.28） |
| `submit-execution-answers` | 桌面 | 收据先行，回答同一 Plus 待答请求（§5.28） |
| `reconcile-execution-question` | 桌面/核心 | 只读 Plus、核心结算送达与问题状态（§5.28） |
| `stop-execution` | 桌面/核心 | 收据先行停止当前轮次，观察终态再结算（§5.28） |

首次规划遇到基线选择时，单项返回 `code=plan_base_choice_required`、`input_id` 及 `base_candidates:{branch,local_sha,remote_sha}`，离线时 `remote_sha=null`。确认后以同一份材料重提，`base_choice` 原样携带三个候选字段与 `source:local|remote`。省略选择即重新探测。流程与适用项目见 [交付契约](release-contract.md)。

## 4. 通用行为

### 4.1 幂等与去重

- `enqueue` 默认 `idempotency_key = "<kind>:<task_id>"`；`plan-scan` 为 `"plan-scan:workspace"`。
- 已存在同 key 的 `queued|claimed` 请求时返回既有请求并带 `"deduplicated": true`，**不新建**——重复点击不重复派发。
- 每 task+kind 同时只允许一个活动请求。

### 4.2 领取（claim）事务

`claim` 在单个 `BEGIN IMMEDIATE` 事务内完成：

1. 先执行 `tick` 内联逻辑（见 §5.2）。
2. 若 stage 或全局暂停 → `{"claimed": false, "reason": "paused"}`。
3. `dispatch` 阶段额外要求当前无其他 `claimed` dispatch 请求（桌面 UI 单操作者）；有则 `{"claimed": false, "reason": "stage_busy"}`。
4. 取该 stage 下 `status='queued'` 且 `not_before <= now` 的请求，按 `priority ASC, created_at ASC` 取首条（或按 `request_id` 指定，指定时仍校验 stage/queued，但跳过 `not_before`——冷却期只约束自动取单；指定请求已 `claimed`（并发竞争失败）→ `{"claimed": false, "reason": "already_claimed"}`，其他非 queued 状态仍报错）。
5. 领取守卫（见 §4.4）失败 → 该请求标记 `failed`（attempt 记录原因），返回 `{"claimed": false, "reason": "guard_failed", "request_id": ..., "detail": ...}`；调用方可再次 claim 拿下一条。
6. 成功：置 `claimed`，写 `run_id`（新 UUID）、`claimed_by`、`claimed_at`、`heartbeat_at`、`lease_expires_at = now + lease_seconds`，attempt+event 落库，提交。
7. 返回请求及阶段上下文（dispatch 见 §4.5）。

并发两个 claim 只有一个成功；失败者得到 `claimed:false` 或下一条——由事务保证，不依赖文件锁。

### 4.3 租约与失联

- `lease_seconds` 默认 1200（settings 可改）。`heartbeat` 刷新 `heartbeat_at` 并把 `lease_expires_at` 顺延 `now + lease_seconds`。
- `heartbeat`/`report`/dispatch 子步骤均校验 `request_id + run_id` 匹配且 status=`claimed`；不符报 `stale_run`。
- 失联只读派生：`claimed` 且租约过期 → `display_status=执行端失联`。**不**因 PID、CLI 退出或时间流逝自动释放/重发；只有 `resolve` 的 `release_lost` 动作能解除。

### 4.4 领取守卫

按 kind 校验 task 当前状态，不符即守卫失败：

| kind | 允许 task.status | 附加校验 |
|---|---|---|
| `plan` | `needs_plan` | — |
| `dispatch` | `ready` | §4.5 全量校验（含远端） |
| `monitor` | `running` `in_review` | — |
| `review` | `in_review` | — |
| `delivery` | `in_review` | 受 PR 交付管理；Review 已通过；身份、租约与工作树核验（§5.27） |
| `plan-scan` | —（无 task） | — |

### 4.5 dispatch claim 校验与上下文

`claim` 对 dispatch 请求在事务外**先**执行与旧 `kaneo_dispatch.py check+claim` 等价的校验，全部通过才提交领取；任一失败按 §4.2-5 处理（task 转 `needs_user`，`failure_code=validation_failed|remote_unavailable` 区分确定性与暂时性）：

1. 计划文件存在、在任务项目的计划证据目录或历史 Plan 根内、无符号链接；frontmatter 含 `task_id` 匹配、`implementation_status=未开始`、项目 ID、名称匹配请求固化快照（缺少快照的旧记录须匹配已保存项目映射）、`repository` 等于注册仓库且目录存在、`source_sha256`；`plan_sha256` 重算等于登记值。
2. 来源快照（`tasks.source_path`）存在；规范化重算 `source_sha256` 等于计划值；`task.id`/`projectId` 一致。
3. `requirements_sha256` 由快照重算等于计划值（无快照或不可判 → `needs_user`）。
4. 远端 `get-task`：`projectId` 一致、普通任务 `status ∈ {to-do, todo}`、`requirements_sha256` 一致、列含当前状态与 `in-progress`。同任务修复轮及用户明确重新规划的自动交付周期按 §5.27 校验已接受的运行/Review 列；不放宽普通任务。远端不可达 → `remote_unavailable`（task 保持原状，不算阻塞）。
5. `plan_kind=review_fix` 追加：reviewer 登记 `fix_task_id/review_key/repair_plan_path/repair_plan_sha256` 全匹配、远端描述含 `<!-- codex-kaneo-review:KEY -->`；`standard` 要求远端描述**不**含该标记。
6. 无冲突发送证据（`send_state ∈ {unknown, sent}` 或 `sent=true` → `needs_user`，须走 `resolve`）。

返回上下文（与原 claim 同构）：

```json
{"claimed": true, "request_id": "...", "run_id": "...",
 "context": {"task_id": "...", "plan_path": "...",
   "attachment_name": "<plan 文件名>", "repository": "...",
   "project_id": "...", "plan_kind": "standard|review_fix",
   "session_marker": "<task_id>/<run_id>",
   "instruction": "任务标识：<task_id>/<run_id>。读取并完整执行所附计划，保留现有改动，按计划使用 subagent 和独立 worktree，完成验证并报告结果。",
   "original_todo_slug": "to-do", "requirements_sha256": "...",
   "source_sha256": "...", "lease_seconds": 1200}}
```

claim 成功后 task → `dispatching`（记录 `run_id`、`session_marker`、`sent=false`、`send_state='not_sent'`、`dispatch_lease_expires_at`）。

### 4.6 发送证据（evidence JSON）

dispatch-prepare/confirm 校验，字段全部来自 UI 观察，不得推测：

```json
{"session_marker": "<task>/<run>", "repository": "<abs>",
 "mode": "Agent", "model": "SWE-2 Max", "execution_mode": "Local",
 "attachment_name": "<exact file>", "attachment_visible": true,
 "instruction_visible": true, "message_visible": false,
 "session_title": null, "session_id": null}
```

校验规则同旧实现：marker/repository/mode/model/execution_mode/attachment 全等；prepare 要求 `instruction_visible`；confirm 额外要求 `message_visible === true` 且重算计划哈希未变。

### 4.7 报告（report）

`report {request_id, run_id, outcome, note?, send_state?, evidence?, progress?, kaneo_status?}`

- `outcome ∈ succeeded|failed|needs_user`。
- `succeeded`：请求→succeeded；按 kind 更新 task（monitor 带 `progress` 则更新 `last_progress`；`kaneo_status` 为观察值则记录）。
- `failed`：请求→failed，记录 reason；task 保持原状态（由 `needs_user` 或 resolve 决定后续）。
- `needs_user`：请求→failed，task→`needs_user`，写 `failure_reason`/`failure_code`（payload 可给）/`blocked_at`。**task 已是 `needs_user` 时**：保留既有 `failure_stage` 与 `failure_code`（除非 payload 显式给了 `failure_code`），只更新 `failure_reason`/`blocked_at`——不让后到的通用 report 抹掉阻塞发生点与分类（v1.2）。
- 任何 report 都写 attempt（outcome、evidence、note）与 event。

### 4.8 tick（业务周期调度）

`tick {project_ids?: string[]}` 幂等，有三个入口：`claim` 内联（全部项目，不传 preflight、不做自动确认）、CLI 手动调用、引擎每循环一次（仅有效 live 项目，见 §5.27.15）。过滤缺省为全部项目；传入时 monitor、review、托管处理及 ready preflight 都限于列出的项目。列表须非空，元素为非空且非纯空白字符串，去重；不合法时返回 `bad_request`。

- `plan-scan`：距上次该请求完成 ≥ `plan_scan_interval_hours`（默认 24）且无活动同 key 请求 → 建 `plan-scan`。
- `monitor`：每个 `running` 且无活动 monitor 请求的 task → 建 `monitor`（key `monitor:<task_id>`）。
- `review`：每个 `in_review` 且无活动 review 请求、无未消费的 review 结论的 task → 建 `review`（key `review:<task_id>`）。
- `queued` 请求的 `not_before` 语义：monitor 连续观察由 `not_before = 上次 report + monitor_interval_seconds`（有效默认 120 秒；旧存储值 900 按 120 解释，不重写 DB；其他已设值保持）控制，避免同一 task 每 tick 重复建。tick 只建 `not_before <= now` 不限制的请求——即 tick 创建时立即生效的是 not_before 已过期的；新 cycle 请求由 report 时写 not_before。实现上 tick 对 running task 建 monitor 请求的条件：无活动 monitor 请求 **且**（无历史 monitor 完成记录 或 最近一次完成时间 + interval <= now）。

### 4.9 暂停

`set-paused {stage: "dispatch"|"plan"|"monitor"|"review"|null, paused: bool}`；`null` = 全局。claim 只检查领取时刻的暂停位——**只阻止新领取，不影响已 claimed/running**。

### 4.10 人工解决（resolve）

`resolve {task_id, action, note?, expected_execution_run_id?, expected_plan_sha256?}`，action 只允许与当前事实相容的项（核心校验，非法 → `bad_request`）：

| action | 前置条件 | 效果 |
|---|---|---|
| `retry` | task `needs_user` 且 `send_state='not_sent'`（或非 dispatch 阻塞） | task→`ready`（dispatch 类）或 `needs_plan`（plan 类）；清阻塞字段；按原 kind 建新请求 |
| `restore` | `needs_user` 且 `send_state='unknown'` | 认定未发送：`sent=false, send_state='not_sent'`，task→`ready` 并建 dispatch 请求 |
| `accept_duplicate` | `needs_user` 且 `send_state='unknown'` | 接受可能重复执行：同 restore 建 dispatch 请求，`resolution` 记录用户知情 |
| `mark_sent` | `needs_user` 且 `send_state='unknown'` | 人工确认已发出：`sent=true, send_state='sent'`，task→`running`，建 monitor 请求 |
| `replan` | `needs_user`（任意来源） | task→`needs_plan`，建 plan 请求；独立工作树的新规划从目标分支准备，本轮改动不会带入 |
| `release_lost` | 存在 claimed 且租约过期请求 | 该请求→`cancelled`；task→阻塞前可安全态（dispatch 中途→`needs_user` send_state 保持；monitor/plan/review 中途→回原 status）并建相应新请求 |
| `mark_done` | `in_review`/`needs_user`/`running`（非 dispatch 中途） | task→`done` |
| `dismiss` | `needs_user` | 清阻塞字段，task→`ready`（不自动建请求） |

自动化与验证恢复动作（resume、recover_review、reverify、revert_engine_fix；accept_verification 已退役并明确拒绝）见 §5.27.4；撤回必须同时提供两个 expected 字段。所有 resolve 写 `event kind=resolved`（actor、action、note）。

### 4.11 错误码（稳定值）

`bad_request` `not_found` `conflict` `stale_run` `busy` `paused` `guard_failed` `validation_failed` `remote_unavailable` `remote_conflict` `evidence_invalid` `send_conflict` `already_done` `migration_needed` `internal`。

## 5. 命令详约

### 5.1 doctor

`doctor {online?: bool}` →

```json
{"ok": true, "checks": [
  {"name": "python", "ok": true, "detail": "3.10.10"},
  {"name": "python_runtime", "ok": true, "detail": "3.13.18 bundled /Applications/KaneoPilot.app/Contents/Resources/python/bin/python3; cafile /private/etc/ssl/cert.pem (exists)"},
  {"name": "db_writable", "ok": true, "detail": "<db path>"},
  {"name": "credentials", "ok": true, "detail": "present, baseUrl https://…"},
  {"name": "plan_root", "ok": true, "detail": "<path>"},
  {"name": "repos_root", "ok": true, "detail": "<path>"},
  {"name": "state_root", "ok": true, "detail": "<app support dir>"},
  {"name": "kaneo_ping", "ok": true, "detail": "HTTP 200", "skipped": false}]}
```

`online` 缺省 false → `kaneo_ping` `skipped:true`。凭据检查只验证文件可读、含 baseUrl+token，**不输出 token**。

`python_runtime`（离线，只读文件，不联网）：detail 含解释器路径、版本、来源（`sys.executable` 位于 App 包 `Contents/Resources/python/` 之下为 `bundled`，否则 `external`）以及 `ssl.get_default_verify_paths()` 的 cafile / capath 及其是否存在。来源只是信息，不影响 `ok`；仅当来源为 `bundled` 且证书文件与证书目录都不可用时 `ok:false`，detail 给出修复项。外置解释器（开发 CLI、Linux CI、宿主登记的 MCP 服务）一律 `ok:true`。现有 `python` 项（版本 ≥ 3.9）不变。

### 5.2 tick / overview / list / get

- TaskSummary/TaskDetail 新增只读 `task_relations: {parent: RelatedTask|null, children: [RelatedTask]}`；`RelatedTask = {task_id, title: string|null, display_status: string|null, available: bool}`。仅使用持久化 `review_source_task_id` 建立直接来源与二级任务关联，不按标题、时间或 review_key 猜测。来源必须存在、同项目同仓库、非自身且未 purged 才返回真实标题与状态；来源不可读时保留来源 ID、其余信息为 null、available=false。children 仅含同项目同仓库、非自身、未 purged 的直接子任务，按 created_at/task_id 稳定排序；归档/回收站记录仍可只读打开。投影不改变任务身份、状态、保存状态或远端关系，不自动完成原任务。

- `tick {project_ids?: string[]}` → `{"created": [{"request_id","kind","task_id"}], "skipped": [...]}`；缺省为全部项目，空列表或元素不是非空字符串时返回 `bad_request`。
- `overview {}` → `{"paused": {"global": false, "stages": ["dispatch"]}, "counts": {"tasks": {"ready": 3,...}, "board": {"needs_plan": 1, "todo": 2, "in_progress": 1, "in_review": 0, "done": 5, "failed": 0}, "requests": {"queued": 2, "claimed": 1, "lost": 0}}, "last_tick_at": ..., "schema_version": 1, "settings": {"lease_seconds": 1200, "monitor_interval_seconds": 120, "plan_scan_interval_hours": 24, "plan_scan_anchor": "09:00 Asia/Shanghai", "migration": {...}|null}, "paths": {"db": "...", "plan_root": "...", "repos_root": "...", "app_support": "...", "core": "..."}}`
- `list-tasks {stage?, status?, board_column?, needs_attention?: bool, save_state?: active|archived|trashed|all}` → `{"tasks": [TaskSummary]}`，`TaskSummary = {task_id, project_id, project_name, title, stage, status, display_status, board_column, lifecycle_column, exception, board_substatus, last_checked_at, review_summary, last_progress, blocked_reason, next_claim_at, active_request: {request_id, kind, status, priority, claimed_by, heartbeat_at, lease_expires_at, not_before}|null, kaneo_status, kaneo_checked_at, priority, plan_path, updated_at, save_state, saved_at, auto_advance_paused, move_out_eligibility: {allowed: bool, reason: string|null}}`。`board_column` 过滤参数按 §2/§5.15.4 归列结果过滤（派生后过滤）；`save_state` 缺省 `active`。
- `get-task {task_id}` → `{"task": TaskDetail}`，`TaskDetail = TaskSummary + {repository, plan_sha256, plan_kind, requirements_sha256, source_sha256, source_path, review_report_path, review_report_sha256, review_key, review_source_task_id, fix_task_id, session_id, session_title, session_marker, send_state, sent, run_id, failure_code, failure_reason, failure_stage, manual_recovery_required, allowed_actions: [...], enqueue_kind: plan|dispatch|monitor|review|null, attempts: [Attempt], links: {kaneo_task_url, plan_file, report_file}}`；`Attempt = {request_id, run_id, stage, kind, started_at, finished_at, outcome, send_state, note, evidence}`
  - `enqueue_kind`（2026-10-17 补充）：下一次 `enqueue` 将创建的请求 kind，由核心计算，桌面据此显示「安排下一步」的具体类别，不从 `status` 推导。仅当 `allowed_actions` 含 `enqueue` 时为 §5.3 推断表的对应值（`ready`→dispatch、`running`→monitor、`in_review`→review）；其余情形（含排队中/已领取中的活动请求、`needs_plan`、`confirm_dispatch` 待确认、已发送派发、`in_review` 且自动暂停、归档/回收站、purged）为 `null`。注意：§5.3 规定自动暂停任务的 `enqueue` 返回 `conflict`，而当前 `allowed_actions` 仅对 `in_review` 自动暂停任务撤回 `enqueue`（`ready`/`running` 自动暂停任务仍提供，待对齐）；本条按当前 `allowed_actions` 判定，`enqueue_kind` 与之保持一致。
- `list-requests {status?: queued|claimed|lost|failed|succeeded|cancelled|active, limit?: 200}` → `{"requests": [Request]}`，`Request = {request_id, idempotency_key, task_id, stage, kind, status, display_status, priority,`（`display_status` 用 §2 同一中文显示词汇；`status` 为库内原值，失联派生只在 `display_status` 标 `执行端失联`） not_before, requested_by, run_id, claimed_by, claimed_at, heartbeat_at, lease_expires_at, result, attempt_no, created_at, updated_at}`
- `list-events {task_id?, limit?: 200}` → `{"events": [{id, at, task_id, request_id, kind, actor, detail}]}` 倒序。

### 5.3 enqueue / set-priority / set-paused

- `enqueue {task_id, kind?, note?, confirm_plan?: bool, expected_plan_sha256?: str}`：kind 缺省按 task.status 推断（`needs_plan`→plan，`ready`→dispatch，`running`→monitor，`in_review`→review）；不允许的推断 → `bad_request`。→ `{"request": Request, "deduplicated": bool}`
  - **计划确认闸（v2）**：`kind="dispatch"` 且任务 `extra_json.plan_execution_hold` 为真时，必须 `confirm_plan:true` 且 `expected_plan_sha256` 等于任务当前 `plan_sha256`——同一事务内完成「哈希复核 + 建 dispatch 请求 + 解除 hold」；哈希不符或未确认 → `conflict`（不建请求、不解 hold）。`plan_execution_hold` 为假/无且 `confirm_plan` 未给时行为同旧版（直接排队）。自动领取与定点 `claim` 均不绕过 hold：hold 未解除前 dispatch 请求不得被领取。
  - `kind="plan"` 不再由本命令直接排队（v2 手动门控）：任务 `needs_plan` 时 enqueue 推断为 plan → `bad_request`（原因：规划需在规划面板确认材料后经 `start-plans` 提交）；其余 kind 照旧。
  - **排队中不再提供 enqueue（2026-10-17 补充）**：任务存在 `queued|claimed` 活动请求（§4.1 同一任务的活动请求）时，`allowed_actions` 不含 `enqueue`，`get-task.enqueue_kind` 为 `null`。理由：同 kind 的 `enqueue` 只会幂等返回既有请求（`deduplicated:true`）；不同 kind（如排队中的 `delivery` 之上再推断 `review`）会叠加第二个活动请求，二者都不是操作者的「安排下一步」。排队中的请求由 `set-priority` 调整顺序，排队中的 plan 由 `cancel-request` 撤回，失联的 claimed 请求由 `release_lost` 释放；请求结束（`succeeded|failed|cancelled`）或被释放后，`enqueue` 按上述规则重新出现。**命令语义不变**：`enqueue` 仍接受显式 kind 并按幂等键去重（§4.1）；引擎与自动化以显式 kind 调用 `enqueue` 时不读取 `allowed_actions`，不受本条约束。
- `set-priority {request_id? task_id?, priority: int}`：request_id 直接改 queued 请求；task_id 改其活动 queued 请求；无 → `not_found`。
- `set-paused {stage|null, paused}` → `{"paused": {...}}`

### 5.4 sync-tasks

`sync-tasks {executor: str, projects: [{project_id, project_name, repository?, tasks: [{task_id, title, kaneo_status, requirements_sha256, source_sha256, source_path}]}]}`

- upsert task；新 task → `needs_plan` + `plan` 请求。
- `requirements_sha256` 变化 → `needs_plan` + `plan` 请求（保留人工编辑由 planner 侧处理；核心只管状态）。
- `kaneo_status` 变化：→ done 则 task `done`；→ in-review 且 task `running` → `in_review`。
- **不得覆盖** `dispatching|prepared|submitting` 的 task 状态/指纹（只更新 `kaneo_status/kaneo_checked_at` 观察值）。
- → `{"upserted": n, "created_requests": [...], "changed": [...]}`

### 5.5 claim / heartbeat / report

- `claim {stage, executor, request_id?}` → §4.2/§4.5。非 dispatch 返回 `{"claimed": true, "request_id", "run_id", "context": {"task_id"?, "kind", "payload", "lease_seconds", "task": TaskSummary?}}`。
- `heartbeat {request_id, run_id, progress?}` → `{"ok": true, "lease_expires_at": ...}`；`progress` 写 task.last_progress。
- `report` 见 §4.7 → `{"ok": true, "request_status": ..., "task_status": ...}`。

### 5.6 publish-plan

`publish-plan {task_id, plan_path, plan_kind: standard|review_fix, source_sha256, requirements_sha256, generated_at, planner_model, reasoning_effort, request_id, run_id, planner_input_sha256}`

v2 起 `request_id`/`run_id`/`planner_input_sha256` 为必填；旧三字段形态的调用按 `bad_request` 拒绝。

- **事务外核验**（不占写锁）：计划文件在登记仓库的计划证据目录或历史 Plan 根内存在、无符号链接、frontmatter `task_id` 匹配、`implementation_status=未开始`、项目身份与 repository 匹配固化快照（缺少快照的旧记录匹配已保存映射）、重算 `plan_sha256`；`planner_input_sha256` 等于本轮规划输入快照哈希（`planner_inputs` 表 `input_sha256`，与请求 payload 登记一致）；远端 `get-task` 复验任务仍为 To Do 且 `requirements_sha256` 未变——远端不可达 → `remote_unavailable`（保留产物并阻塞发布，不写本地状态）。
- **事务内复核**（单 `BEGIN IMMEDIATE`）：任务活跃（`save_state='active'` 且非 `purged`）、请求为本任务当前 `claimed` 规划请求且 `run_id` 匹配、租约未过期、`planner_input_sha256` 一致；任一不符 → `conflict`/`stale_run`。
- **同一事务**：登记计划字段（plan_path/plan_sha256/plan_kind/generated_at/planner_model/reasoning_effort/source_sha256/requirements_sha256/repository），task→`ready`，置 `extra_json.plan_execution_hold=true`（安排执行前的手动确认闸），结束请求为 `succeeded` 并闭合 attempt；写 `plan_published` event。成功路径不再额外调用 `report succeeded`。
- **幂等**：同 `run_id`、同计划哈希的重复提交返回 `{"ok": true, "deduplicated": true, ...}`；发布事务提交后 runner 崩溃不得回退为失联或失败。
- **拒绝矩阵**：错误 `run_id`/`request_id`、过期租约、输入哈希不符、远端需求已变、远端不可达均拒绝；task `dispatching|prepared|submitting|running` → `conflict`（不得覆盖派发中输入）。
- → `{"ok": true, "task_status": "ready", "plan_sha256": "..."}`（或 deduplicated 幂等形）。

### 5.7 register-review

`register-review {task_id, run_id?, report_path, conclusion: pass|changes_requested|blocked, review_key?, fix_task_id?, fix_task_source_sha256?, repair_plan_path?, kaneo_status?}`

- 校验 report 文件在 Reviewer reports 根内存在、重算 `report_sha256`；fix/repair 字段互相一致（changes_requested 需 fix_task_id + review_key；给 repair_plan_path 则需存在且重算 sha）。
- 写 task.review_*；conclusion=pass → task 可 `done`（由 advance-task 或本命令带 `kaneo_status='done'` 共同确认时）；`blocked` → task `needs_user`。
- → `{"ok": true, "report_sha256": "..."}`

### 5.8 create-review-fix

`create-review-fix {source_task_id, title, description, priority, dedupe_key}` → 经内嵌 bridge 幂等创建（dedupe marker `<!-- codex-kaneo-review:KEY -->`），登记 fix task 行（`needs_plan`，plan_kind=review_fix，review_source_task_id，review_key）→ `{"ok": true, "fix_task_id": "...", "created": bool, "source_sha256": "..."}`。重复调用同 dedupe_key 返回已存在任务，`created:false`。

### 5.9 advance-task

`advance-task {task_id, run_id?, target: "in-review"|"done", expected_current: "in-progress"|"in-review"|"done", evidence_note?}`

- 允许的状态对：(in-progress→in-review)、(in-review→in-review)、(in-progress→done)、(in-review→done)、(done→done)。
- 核心经 bridge：`get-task` 验证 projectId/status/requirements → `update-status` → 再 `get-task` 验证目标态与指纹。**`expected==target` 为被动同步对**（`(in-review,in-review)`、`(done,done)`）：远端已在目标态时跳过 `update-status` 写，只做核验——用于 monitor 同步「远端被他人推进」的任务。
- **Review 前置守卫（v1.2）**：`target=done` 且 `expected_current="in-progress"` 时，要求 task 当前周期已登记 `review_conclusion=pass`；否则 `conflict`（执行完成不得跳过 Review 直接完成）。`expected_current="in-review"|"done"` 不受此限；`resolve mark_done` 人工登记不受此限；`sync-tasks` 观察到远端 `done` 属被动同步亦不受此限。
- 成功：`in-review` → task `in_review` + 建 review 请求（新一轮评审：清 `review_report_path`/`review_report_sha256` 与上一周期 `review_conclusion`/`review_registered_at`，保留 `fix_task_id`/`review_key` 历史关联）；`done` → task `done`。event `kaneo_transition`。
- 远端冲突 → `remote_conflict`，task 记 `kaneo_status` 观察值并 `needs_user`（`failure_code=remote_conflict`）。
- → `{"ok": true, "kaneo_status": "...", "task_status": "..."}`

### 5.10 dispatch-prepare / begin-send / confirm / fail

均要求 `{task_id, run_id}` 匹配 task.run_id 且该 task 有 `claimed` dispatch 请求（同一 run）。

- `dispatch-prepare {..., evidence}` → §4.6 校验 → task `prepared`，存 `ui_evidence` → `{"status":"prepared"}`
- `dispatch-begin-send {task_id, run_id}` → 要求 `prepared`；`lifecycle` 串行位（settings 内布尔，事务内检查）下：`get-task` 验 task/projectId、status ∈ {original_todo_slug, in-progress} 与 requirements → task `submitting` + `transition_started_at` → 远端仍是 original_todo_slug 才 bridge `update-status in-progress`（**已是 in-progress 则跳过写入**，`kaneo_transition` 记 `reused:true`）→ `get-task` 复验（连接层失败按 0/0.5/1.5s 退避重读）→ 存 `transition_verified_at` → `{"status":"submitting","action":"click visible Send once; verify message and attachment"}`。失败分三类（kp-nx01）：① 复读成功、远端身份与需求未变且仍在 original_todo_slug → `remote_unavailable` + `send_state=not_sent`（写入确定未生效，可直接重试）；② 复读失败，或 task/project/需求身份不符，或读到别的状态 → `remote_conflict` + `send_state=unknown`（结果不明，保留占用，`failure_stage` 记录）；③ 预检不符（任务/项目/需求/状态）→ `remote_conflict` + `send_state=unknown`，未写入。三类确定失败都在同一写事务内完成任务阻塞、请求/attempt 终态收尾并释放 dispatch 串行位；`unknown` 仍保留任务级 `lock_retained`/人工恢复要求，释放队列单飞不等于判定可重发。远端读取或写入后的本地回写前必须重验 task/run/claimed request，失配不得覆盖新轮次。
- **派发恢复授权（kp-nx01）**：只有自动化管理任务的 `remote_conflict` 派发阻塞可由用户显式 `resolve resume` 授权。原轮必须仍是 active 且受支持后端未写启动意图、无 pid/session，任务无 sent/sent_at/send 证据或已见消息/会话的 UI 证据，并保留 unknown 的 `lock_retained`/人工恢复标记；`dispatch-prepare` 留下但未含 `message_visible`、`session_id`、`turn_id` 的 UI 证据不等同于已发送，可与未核验的 `transition_started_at` 并存，`transition_verified_at` 仍禁止。动作入口同时要求 `failure_code=remote_conflict`、`failure_stage` 属于 dispatch/dispatching/prepared/submitting，并重核原轮未启动证据。远端必须仍是同一 task/project、需求哈希不变且已为 in-progress。授权写入现有 `resolution.dispatch_recovery`，绑定任务/项目/仓库、计划与来源身份、需求哈希、原 run/request 及新排队 request；身份材料缺失时不授予快捷恢复。queued 阶段还核对 task.run_id=source_run_id、source request 归属/终态及失败结果快照；有效授权在远端不再是同一任务/项目/需求的 In Progress 时拒绝，不得退回普通派发。不放宽 `expected_remote_slugs`，也不接受远端新需求。新 request 在 claim 事务内消费授权并绑定新 run；begin-send、confirm 与 Codex/Plus 启动意图落盘前重验身份和 request/run，失败或成功均置终态并留审计事件。历史已消费/失败/完成授权不得影响后续正常周期。queued 授权在领取前网络预检失败时，请求仍必须 failed 且 attempt 收尾，任务保持 ready；授权记录该失败 request/result 快照并等待显式重试，不得复用失败请求。仅用户显式 enqueue/confirm 在复核任务身份、source request/result、原轮未启动与未发送证据后，原子把授权重绑到新建 queued request；automation 不得静默重绑或撤销该授权，重绑前写 `dispatch_recovery_retry_pending`，重绑写 `dispatch_recovery_rebound`。
- 远端传输（kp-nx01）：bridge **默认直连** Kaneo——忽略继承的 `http_proxy/https_proxy`，只有显式合法 `KANEO_PROXY=http(s)://host[:port]`（端口 1–65535）才走代理；幂等 GET 的连接层失败（含响应体 `IncompleteRead`）重试 2 次（0.3s/1.2s 退避，每次按当前配置取 `min(KANEO_TIMEOUT, 8s)` 超时），写操作不自动重试，HTTP 业务错误/无效 JSON/超大响应不转成可重试传输错误；doctor 探针禁重试。失败文案保留脱敏后的真实原因、method/path、尝试次数与耗时，已知 token 在截断前脱敏，不得只写异常类名。
- `dispatch-confirm {..., evidence}` → §4.6 全校验（`message_visible`）+ `transition_verified_at` 存在 → task `running`、`sent=true`、`send_state='sent'`、`sent_at`、session_*；请求→succeeded；建 monitor 请求；释放 dispatch 串行位 → `{"status":"running"}`
- `dispatch-fail {..., send_state: not_sent|unknown, reason}` → task `needs_user`，`send_state`/`sent`/`failure_reason`/`failure_stage` 记录；请求→failed；`not_sent` 释放占用，`unknown` 保留占用标记（`lock_retained`）；释放 dispatch 串行位 → `{"status":"needs_user","send_state":...}`。若同 run 已由 begin-send 记录 `needs_user`，重复调用保持已有 `send_state`，只补关闭仍 claimed 的同 run 请求；不得重复追加 attempt 或用 auto-dispatch 的 `unknown` 覆盖已确认 `not_sent`。

### 5.11 recheck

`recheck {task_id}` → 重算计划/来源哈希 + 远端 `get-task`（可缺省 `offline:true` 只验本地）→ `{"task_id", "checks": [{name, ok, detail}], "kaneo_status"?, "requirements_sha256"?, "ok": bool}`；写 `kaneo_checked_at` 与观察 `kaneo_status`。

手动在线复校若读取了 PR 合并条件，`pr_merge_gate` 项另带 `gate_state: blocked | waiting | ready`，分别表示受阻、等待检查、条件已满足。该项的 `ok` 仍表示读取成功；顶层 `ok` 仍按既有检查项汇总。读取错误、旧响应或信息不足时，客户端不得仅凭 `ok` 推断 PR 可合并或任务验证通过。

### 5.12 migrate

`migrate {legacy_root?, plan_root?, backup_root?, dry_run?}` →

- 备份 `KaneoPlanner/KaneoExecutor/KaneoReviewer` 状态目录与 Plan 目录到 `backup_root/migration-<ts>/`（默认 app support 下），**原文件不动**。
- 导入三 manifest + 锁证据 → tasks/requests/attempts/events（映射见 state-model.md §6）。已 `running` 的 task 建 monitor 请求；`needs_user` 保持；`dispatching|prepared|submitting` 历史残留 → `needs_user` `interrupted`。
- 幂等：`settings.migration` 记录 manifest 哈希集合；重跑跳过已导入。
- → `{"ok": true, "backup_path": "...", "imported": {"tasks": n, "requests": n, "events": n}, "warnings": [...]}`

## 5.13 规范补充裁决（v1.1）

1. **哈希口径**：`source_sha256`/`requirements_sha256` 的「规范化重算」就是内嵌 bridge 的实现：`stable()`（dict/list 递归排序）→ `json.dumps(sort_keys=True, separators=(",",":"), ensure_ascii=False)` → sha256。`source_sha256 = add_hash(stable({task,comments,relations,activity}))`；`requirements_sha256 = requirements_hash(source)`（requirements-v1 schema，字段集见 bridge 实现）。与旧 manifest 既有值必须一致。
2. **settings 本版只读**：`lease_seconds`/`monitor_interval_seconds`/`plan_scan_interval_hours`/`plan_scan_anchor` 只有默认值，无 set-settings 命令（UI 只读展示）。测试改租约直接改库属测试设施。
3. **REVIEW_REPORTS_ROOT** = `~/Library/Application Support/Codex/KaneoReviewer/reports`（沿用旧根）。
4. **claim 空队列**：`{"claimed": false, "reason": "empty"}`（另有 `paused`/`stage_busy`/`guard_failed`）。
5. **`migrate.plan_root`** = 用户可见 Plan 根（备份对象+计划校验根），`legacy_root` = `~/Library/Application Support/Codex`。
6. **`advance-task.run_id`**：可选；提供时必须等于该 task 当前 `claimed` 请求的 `run_id`（即调用方本轮领取身份），与历史 dispatch run 无关。
7. **dispatch-confirm 校验失败**：`evidence_invalid`，task 停留 `submitting`（由 dispatch-fail 显式处置）。
8. **`list-requests status=active`** = `queued OR claimed`（含失联派生项，`display_status` 标 lost）。
9. **`sent` API 类型**：JSON `true|false|null`（库内 0/1/NULL 为内部表示）。
10. **resolve/set-priority 返回**：`{"ok": true, "task": TaskSummary}` / `{"ok": true, "request": Request}`。
11. **Kaneo 响应形状**以 bridge 解析口径为准（`as_list`/`unwrap_data` 宽容解析）；fake/stub 按真实服务形状对齐。
12. **`doctor` 凭据**：输出不含 token 值及 `accessToken`/`Bearer` 字样。

## 5.14 看板补充裁决（v1.2）

1. **failure_code 词表**（report `needs_user`/dispatch-fail/migrate 使用，供 §2 归列判定）：
   - 失败类（→ `failed`）：`plan_failed`（规划明确失败）、`validation_failed`（派发确定性校验）、`dispatch_failed`（派发执行失败且 send_state=not_sent）、`execution_failed`（执行明确失败）。
   - 阻塞类（按 failure_stage 归列）：`reported`（通用需人工）、`observation_blocked`（暂时无法查看进度/锁屏）、`remote_unavailable`、`remote_conflict`、`send_conflict`、`send_unknown`、`executor_lost`、`interrupted_dispatch`、`review_blocked`（评审受阻）。
   - 未识别/缺失码一律按阻塞类处理——失败列只认明确证据；`send_state='unknown'` 优先于一切 code 判阻塞。
2. **`board_column` 一致性**：`list-tasks` 与 `get-task` 同任务同列；`overview.counts` 增加 `board` 键：`{needs_plan,todo,in_progress,in_review,done,failed}` 各列计数（含 needs_user 归列结果）。
3. **待修复**：`in_review` 且当前周期 `review_conclusion='changes_requested'` → `board_substatus='待修复'`，`review_summary.fix_task_id` 关联修复任务；修复任务自身走 needs_plan→…→done 流程，不占原任务的列。
4. **恢复即恢复**：resolve 后阻塞字段清除，归列回到生命周期直映射；`extra_json` 中历史 `failure` 记录不影响归列。
5. **`sync-tasks` 远端 done**：观察到 `done` → task `done`（board_column=done），与 Review 守卫不冲突（被动同步非自动推进）。
6. **评审受阻**（`register-review blocked` 或 review report needs_user）：`failure_code=review_blocked` → 留 `in_review` 列，`board_substatus='评审受阻'`。
7. **桌面信任边界**：桌面只按 `board_column` 分列、`board_substatus` 标子状态、`blocked_reason` 显阻塞；不得用 `display_status`/plan_path 存在性/attempts 历史二次推断列归属。
8. **`list-tasks board_column` 非法值** → `bad_request`（与 §1 未知参数同口径）。

## 5.15 保存状态、异常归列与会话读取补充裁决（v1.3）

### 5.15.1 save_state（任务保存状态，独立于生命周期）

`save_state` 是任务在调度台的**保存状态**，与 `task.status` 生命周期正交，不复用生命周期值：

| save_state | 含义 |
|---|---|
| `active` | 活跃，出现在看板（默认） |
| `archived` | 已归档：移出活跃看板，保留全部详情/会话/计划/报告/执行记录与关联，可恢复 |
| `trashed` | 已移入本地回收站，可恢复 |
| `purged` | 永久从列表移除的终态（v2）：不可恢复、不排队、不修改；历史与文件全部保留，仅退出常规列表与统计 |

- 库内列：`tasks.save_state TEXT NOT NULL DEFAULT 'active'`、`tasks.saved_at TEXT`（移出时间）、`tasks.auto_advance_paused INTEGER NOT NULL DEFAULT 0`（恢复后默认暂停自动推进）。
- 归档/回收站**只影响调度台**：不删除 Kaneo 任务、计划文件、报告或执行端会话； Kaneo 状态不被本地异常分类或归档动作修改。
- **已完成（board_column=done）与已归档（save_state=archived）是两个概念**：归档不等于标记完成；默认不自动归档，显式启用全局自动归档时按 §5.15.7 执行。

### 5.15.2 archive-task / trash-task / restore-task

| 命令 | payload | 效果 |
|---|---|---|
| `archive-task` | `{task_id, expected_save_state?: string}` | save_state→`archived`，写 `saved_at`；同事务取消该任务 `queued` 请求；event `task_archived` |
| `trash-task` | `{task_id, expected_save_state?: string}` | save_state→`trashed`，写 `saved_at`；同事务取消 `queued` 请求；event `task_trashed` |
| `restore-task` | `{task_id, resume_auto?: bool=false}` | save_state→`active`、清 `saved_at`；`auto_advance_paused = resume_auto ? 0 : 1`；本地重算计划/来源哈希并尝试远端 `get-task` 观察（远端不可达→warning 不阻断）；按核验后状态重新归列；event `task_restored` |

- **禁用条件**（`conflict` + 中文原因，UI 展示）：`task.status ∈ {planning, dispatching, prepared, submitting, running, in_review}`（正在规划/派发/执行/评审）、存在**未解除失联**请求（`claimed` 且租约过期）、`send_state='unknown'`（发送不明），或存在 `claimed` 请求（已被执行端领取）。其余状态（含 `needs_user` 其他阻塞、`needs_plan`、`ready`、`done`）允许移出。核心统一在任务摘要输出 `move_out_eligibility: {allowed, reason}`。
- **已结束评审的整理例外（KP-UI08）**：`in_review` 但最新正式 Review pass 精确绑定当前执行、计划、报告路径/哈希、提交及修复轮，登记的 Review 请求已成功结束，执行轮次 `finished`，且当前 PR 已合并并无当前修复时，可归档/移入回收站。等待回答、失联、发送不明及 claimed 仍禁止。关联发布批次须已弃用，或为有核心 accepted 回执及 publication_proof 的 published；未发送、未知、读取受阻等未结清批次先处理原批次。当前独立补验证未核证通过时仍禁止。资格只读且命令在写事务中重新核对；回收不等于标记完成，不补造发布证明，也不触发新构建。
- **排队取消与领取竞争**：取消在单个 `BEGIN IMMEDIATE` 事务内对该任务 `status='queued'` 的请求执行 `cancelled`；事务内复核状态，若已被 `claimed`（执行端已领取）→ 中止并返回 `conflict`（原因：任务已被执行端领取，暂不能移出看板），不取消、不改保存状态。
- **保存状态冲突核验**：`archive-task` 与 `trash-task` 支持可选 `expected_save_state`；已处于目标状态按幂等成功处理；若当前保存状态与 `expected_save_state` 不符（且不是目标状态）则返回 `conflict`。
- **幂等**：对已处于目标 save_state 的任务返回 `{"ok": true, "deduplicated": true}`，不重复写事件。
- `restore-task` 对 `active` 任务同样幂等（仍执行状态核验并返回任务）。

### 5.15.3 调度入口排除（归档/回收站/恢复暂停）

- `list-tasks` 默认只返回 `save_state='active'`；新增过滤参数 `save_state` ∈ `active|archived|trashed|all`（非法值 `bad_request`）。`overview.counts` 只统计 active。
- `tick`：不为 `save_state != 'active'` 或 `auto_advance_paused=1` 的任务建 plan/monitor/review 请求（workspace 级 `plan-scan` 不受影响）。
- `claim`：候选请求所属任务 `save_state != 'active'` 或 `auto_advance_paused=1` → 跳过（自动取单时视不存在）；按 `request_id` 指定领取 → `{"claimed": false, "reason": "task_archived"|"task_paused"}`。
- `enqueue`：目标任务 `save_state != 'active'` → `conflict`；`auto_advance_paused=1` → `conflict`（原因：任务已暂停自动推进，请先恢复自动推进）。
- `sync-tasks`：`save_state != 'active'` 的任务**整体跳过**（不 upsert、不改状态/指纹、不建请求）——后续同步不得把归档/回收站任务重新导入看板。

### 5.15.4 看板归列 v1.3（board_column / lifecycle_column / exception）

读取层统一输出三个字段（TaskSummary/TaskDetail 均有）：

- **`lifecycle_column`**（纯生命周期位置，无异常逻辑）：`needs_plan|planning→needs_plan`；`ready|dispatching|prepared|submitting→todo`；`running→in_progress`；`in_review→in_review`；`done→done`；`needs_user` 按 `failure_stage` 归列（缺失回退 `task.stage`，同 v1.2 口径）。
- **`board_column`**（六列唯一分列依据；异常一律进第六列，正常列不再混入异常卡片）：
  1. `status='needs_user'` → `failed`；
  2. `in_review` 且当前周期 `review_conclusion='changes_requested'` → `failed`（评审未通过·待修复）；
  3. 存在活动 `claimed` 请求且租约过期（失联）→ `failed`；
  4. 其余按 status 直映射（同 lifecycle_column 的非 needs_user 部分）。
- **`exception`**（结构化异常信息；无异常为 `null`）：

```json
{"kind": "failed|send_unknown|manual_block|executor_lost|review_blocked|observation_blocked|review_rejected",
 "label": "规划失败|派发失败|执行失败|失败|发送不明|需人工处理|执行端失联|评审受阻|监控异常|评审未通过·待修复",
 "severity": "failed|blocked",
 "detail": "<原因文本，同 blocked_reason>",
 "failure_code": "<原始 failure_code 或 null>",
 "fix_task_id": "<review_rejected 时关联的修复任务，否则 null>"}
```

kind 判定：失联（规则 3）→ `executor_lost`；`changes_requested`（规则 2）→ `review_rejected`；`needs_user` 时 `send_state='unknown'` → `send_unknown`（优先于一切 code），`failure_code=observation_blocked` → `observation_blocked`，`failure_code=review_blocked` → `review_blocked`，`failure_code ∈ {validation_failed, dispatch_failed, execution_failed, plan_failed}` → `failed`，其余 → `manual_block`。`severity`：仅 `failed` 为 `failed`（红），其余为 `blocked`（橙）。

- `board_substatus` 在第六列等于 `exception.label`；前五列维持 v1.2 词表。
- **历史错误不影响已恢复任务**：resolve 清阻塞字段后归列回 lifecycle 直映射；`extra_json` 历史记录不参与归列。
- **观测异常自动清除**：`report outcome=succeeded` 且 `kind=monitor` 时，若任务处于 `needs_user` 且 `failure_code='observation_blocked'` → 清阻塞字段、任务回 `running`（监控连接恢复即自动清除对应观测异常）。
- **不自动解除的异常**：发送不明、人工阻塞、失联租约只经现有恢复流程（resolve `restore`/`accept_duplicate`/`mark_sent`/`retry`/`replan`/`dismiss`/`release_lost`）处理；**收到新会话日志不解除任何异常**。
- `list-tasks` 的 `board_column` 过滤参数沿用 v1.2 语义（派生后过滤），第六列值为 `failed`。

### 5.15.5 会话适配（本机运行记录）与会话命令

- 会话页 Plus 控制入口（2026-10-07）：`session-control-status {task_id,run_id}` 只读返回 `{task_id,run_id,request_id?,backend?,state,detail,connected,session_id?,turn_id?,observed_turn_id?,can_start,blocked_reason?,start_label}`；按已核验 job 中固化的连接读取 Plus 状态，不返回凭据、原始状态或权限请求正文。`state` 为 `unavailable|not_started|running|waiting_permission|idle|disconnected|executor_lost|unsupported`，错误原因脱敏。`observed_turn_id` 只取本次实时响应明确提供的当前 turn，缺失为 null；保留既有 `turn_id` 的历史回退兼容含义，新的真实状态核验只采信 `observed_turn_id`。
- `session-request-start {task_id,run_id,request_id}` 仅恢复同一已授权的 Plus 规划请求。活跃、未过期领取与存活原进程禁止重排；身份、当前轮次、活跃保存状态、暂停与材料授权必须再次核验。仅旧进程已退出且租约过期、尚未发送的轮次（无 session/turn/send_state）可将**同一 request**重新排队，保留原 payload 与 attempts，恢复领取前任务状态；队列中的重复请求幂等。已发送或发送未知不重发、不创建第二会话，按钮提供原因。返回 `{request_id,stage:"plan",queued:true,deduplicated:bool}`，App唤起原有单飞规划调度器；点击才启动，不因读取状态自动开始。该入口不直接调用 Plus prompt，不修改历史 job。
- Plus规划进程捕获意外内部异常时，对仍持有有效请求/轮次/租约的自身现场记录明确失败和terminal；失去归属不覆盖新领取。异常输出仅固定说明与异常类型，不持久化可能含凭据的原始异常文本，不自动重试或重发。

- **概览执行核验（KP-SV02）**：桌面 `check-execution-status {task_id,run_id}` 只检查任务当前绑定的执行轮次；调用前后核对 task/run/session 身份，切轮或绑定变化返回 `stale_run`，不展示旧结果。返回 `{task_id,run_id,backend?,checked_at,state,label,summary,next_step,original_failure?,checks:[{name,label,state,detail}]}`；顶层 state 为 `running|waiting_permission|finished|failed|aborted|not_started|unknown`，检查项 state 为 `confirmed|attention|unknown`。label/summary/next_step/检查项文字为可展示的脱敏中文。这里只读运行记录及绑定的 Plus 控制状态，不调用 Kaneo、模型、验证命令或任何恢复操作，不写 SQLite（含索引/缓存）、job、spec、事件或业务日志，不更新原失败记录。
  - 复用 `get-session(status_only)` 的来源/文件签名和进程身份核验，专用内部读取模式禁用其索引回填与缓存写入；缺失、半写、身份不符、过期缓存或冲突不能当作成功。原 job 终态及 terminal 必须相容，执行进程已退出才称原轮次结束；单独的超时派生失败不足以确认失败。
  - Plus 核对同 task/run/session 的实时 `session-control-status`；有后续 turn 时只接受该接口已核实的 continued 字段。Plus 空闲而原轮次仍 running 显示 unknown，不能当成完成；当前仍运行或等待权限如实展示，原失败作为单独历史证据保留。断连/无效或缺少当前 turn 身份显示 unknown。
  - Codex 仅在本轮记录 running 且 `observer_alive=true`（已有 worker/CLI 出生身份检查）时显示执行进程仍在运行；false/未知显示 unknown。历史 pi 的普通 PID 存活不足以确认身份，最多作为证据。未支持后端显示 unknown。finished 只表示执行轮次已结束，不能证明需求、验证、评审或人工验收完成。重复核验不创建请求；恢复仍走原显式确认入口。

- **核对成果并继续（KP-SV03）**：上述查询可附 `continuation:{session_id,turn_id,plan_sha256,job_sha256,detail}`，仅作为当前活跃执行的显式续接候选。缺字段时不开放入口，`state=finished` 本身不授予推进资格。`continue-execution {task_id,run_id,expected_session_id,recovery_turn_id,expected_plan_sha256,expected_job_sha256}` 独立于只读查询；用户确认同一会话后续轮次属于本任务后，核心重新核对当前任务/run、原失败 job/spec、冻结计划、工作树、会话归属、后续 turn 与原派发转录锚点、持久时序和 Plus 实时空闲状态。复用 §5.23.8 的显式 `round-observe` 恢复授权与 `turn_adopted` 审计链，不创建新执行轮次、不发送 prompt、不代批新 Goal；运行中、待权限/输入/计划审批、归档、身份或文件漂移拒绝。
- 续接返回 `{task_id,run_id,status,detail,request_id?,deduplicated?}`，`status=queued|starting|verification_required|blocked`。queued 仅表示同一 run 的 monitor 已排队，仍经完整 Goal 报告、每条冻结 verify、真实退出码、源码快照和标准 verdict 才能进入评审；starting 表示观察/收尾尚未完成，须重新核验，不得显示为验证通过；verification_required 表示保留成果并进入需补验证的阻塞，blocked 显示未推进原因。重复同一候选不重复启动观察或排队；切轮后的旧候选拒绝。原失败与续接关系保留在运行事件与核心审计中，不能改成原执行从未失败。
- 本次续接后因验证证据不足而阻塞的任务可返回 `verification_report_supplement:true`，且只有核心 `allowed_actions` 含 `retry_verification` 时显示“补齐验证报告”。该操作另经用户确认，并以 `resolve {action:"retry_verification",expected_execution_run_id,verification_report_supplement:true}` 绑定仅补验证意图；资格失效必须拒绝，不退回整份实施。需要修改代码时由“重新执行（沿用计划）”的独立确认发送该字段为 false，明确启动原计划的修复和验证；缺省保持核心按现有证据推导用途的兼容行为。旧 merge_conflict 补证不携带该新增字段，不能用 false 绕过其专用限制。沿既有新轮次/原工作树/当前配置/远端需求及计划身份守卫，冻结验证专用用途、正文与源码指纹；先核对原日志，必要时仅执行原冻结 verify 并提交正式结构化报告，不重新实施整份原计划。模型调用和费用须在确认中说明；缺证不会自动调用。验证专用轮次若改变被验证的源码则不能通过，需转由正常修复操作处理。已有 merge_conflict 补证语义保留，不以手工接受或无身份的追加 turn 绕过报告门禁。

- 正常等待事件日志（文件尚未生成或为空）返回 `session.state=pending`，不将等待说明写入表示读取错误的 `connection.detail`；界面按状态展示等待说明。真实读取/解析失败即使无快照而回退为 `pending`，仍保留 `connection.detail`；调用方不得仅凭 `pending` 隐藏错误。

- 数据源为**本机运行记录**（v1.6 起后端为 pi；v2 起规划轮次 backend=codex，见 §5.22.3；v3 起任务执行轮次可为 backend=pi_desktop，见 §5.23.3）：运行记录根目录取 settings `session_runs_root`，缺省 `~/Library/Application Support/KaneoPilot/runs`。按 `<root>/<task_id>/<run_id>/` 定位执行目录：先核验 `job.json` 的 `task_id`/`run_id` 与目录名一致且 `backend` 字段存在；`backend` 不在 `(pi, codex, pi_desktop)` 的历史轮次 → `unavailable` + detail「旧后端会话已弃用」，再读取同目录 `events.jsonl`。**不按标题猜测关联。**
- **路径安全**：task_id/run_id 仅允许 `[A-Za-z0-9._-]`；解析后的执行目录必须仍位于根目录内（拒绝 `..` 与符号链接逃逸）；身份不符或越界 → 读取失败（`state=unavailable` + detail 说明），不得读取他目录。
- **会话关联**：以 `task_id + run_id` 绑定确切会话（`session_marker = "<task_id>/<run_id>"`）。
- 会话状态 `state` ∈ `associated|pending|unavailable`：`associated` = 身份核验通过且 `events.jsonl` 成功解析；`pending` = 执行目录与 `job.json` 有效但 `events.jsonl` 尚未导出（UI 显示「等待会话记录」，UI 端继续轮询）；`unavailable` = 执行目录/`job.json` 缺失、身份不符、越界或旧后端弃用（UI 显示原因 + 重试）。连接状态 `connection.state` ∈ `ok|degraded|unavailable`：本机记录无推送订阅 → 恒 `degraded`（UI 按 `session_poll_seconds`，默认 2 秒增量检查导出更新）；根目录不存在等机制性失败 → `unavailable`。读取失败（如 JSON 半写入）时 `connection` 仍 `degraded`，`detail` 携带原因，**保留上一份有效内容，不当作空会话**。
- **半写入容忍**：`events.jsonl` 正在写入导致解析失败时，本轮返回上一份有效快照（进程内缓存）并在 `connection.detail` 说明；无上一份时按 `pending` 处理，不报「暂无消息」。
- 消息结构（稳定标识、顺序、类型、内容、修订版本、来源时间）：

```json
{"id": "<源稳定 id>", "seq": 12, "run_id": "...", "type": "user|assistant|tool_call|tool_result|command_output|system",
 "content": "<完整文本>", "revision": 3, "source_at": "ISO8601",
 "turn_id": "可选来源轮次", "tool_call_id": "可选工具身份", "is_error": false,
 "tool": {"name": "...", "input": "...", "output": "...", "exit_code": 0}}
```

`tool` 仅 tool_call/tool_result/command_output 类型出现。读取按 `seq` 排序、按 `id`+`revision` 去重/更新，游标推进不回退。`turn_id`/`tool_call_id`/`is_error`/`event_type`/`agent_name` 为可选来源元数据，只供桌面时间线分组、工具配对和错误标记使用，不能作为完成、失败或验证判定依据。

| 命令 | payload | 返回 |
|---|---|---|
| `list-sessions` | `{task_id?}` | `{"sessions": [SessionInfo]}`；缺省返回全部有关联任务的会话（active 任务优先） |
| `get-session` | `{task_id, run_id}` | `{"session": SessionInfo, "connection": {...}}` |
| `session-messages` | `{task_id, run_id?, cursor?, limit?, source_version?, force_reload?}` | `{"session": SessionInfo, "messages": [Message], "next_cursor": "...", "has_more": bool, "connection": {...}}` |

- `run_id` 缺省取该任务当前/最近一个带 `session_marker` 的执行轮次；无会话 → `state=pending`，`messages=[]`。
- 首次加载（无 cursor）返回完整历史；增量读取传 `next_cursor`；连接中断后重连由**调用方带最后 cursor** 补齐缺失（本地 `session_reads` 记录每会话读取位点，仅作位点记录，服务端**不得**在 payload 无 cursor 时隐式套用已存位点——那会让重开阅读器只拿到增量而丢历史）。半写入保留的上一份有效快照须**跨进程持久**（CLI 每次调用是新进程），持久位在 `session_reads`。
- **会话输出只作为进度展示**：完成/失败/进入评审仍由受控生命周期命令确认；原有定时监控保留为流程保障。
- 卡片分别显示「会话更新时间」（`session.updated_at`）与「最近状态检查」（`last_checked_at`），不把心跳时间当作进度更新时间。

#### 执行会话读取优化（2026-10-06）

**跨进程的小元数据快路径**

CLI 每次是新进程，不使用 Python 全局缓存解决轮询；也不为本次引入常驻读取 daemon 或数据库迁移。

新增内部键 `settings["session_snapshot_meta:<task_id>/<run_id>"]`，仅由核心命令写。字段为 `cache_schema:1`、`source_signature`、`source_version`、`record`、`max_seq`、`full_snapshot_available`。`record` 仅保存现有 SessionInfo 的来源摘要，不复制消息数组或完整 job 内容。签名包含规范化 runs 根、task/run/backend，以及 job/events 的 `dev/ino/size/mtime_ns/ctime_ns`；版本为规范化签名的 SHA-256。读取前后签名一致且解析新鲜成功，才保存该版本。保持现有路径越界、job 身份、后端和符号链接规则。

公共增补只涉及 `session-messages`：

| 方向 | 字段 | 行为 |
| --- | --- | --- |
| 请求 | `source_version?: string` | 调用方已读完该版本；未知或不匹配版本走正常读取 |
| 请求 | `force_reload?: bool`，默认 false | 强制读取来源，仍使用显式 cursor 做消息补齐，不清空 UI |
| 响应 | `source_version: string|null` | 只在稳定、成功的来源读取或已确认快路径返回有效值；失败/兜底/pending/unavailable 返回 null |

只有当前身份核验成功、前后签名稳定且与 meta 相符、请求版本与 meta 相同、显式 cursor 已到达 `meta.max_seq`、未要求强制刷新时，才返回 `messages=[] / has_more=false / 原 cursor`。此时不读 events 正文、不解码完整快照、不转换/排序消息、不序列化全文，也不解码大 revision map；仅更新读取位点的状态检查时间，并按当前 job/索引/时钟派生 SessionInfo 与允许操作。用 `session_store` 中的小型 touch 入口更新原字段，桌面仍不直接写库。

UI **仅在当前来源版本的分页全部读取完成（`has_more=false`）后**保存可确认版本；切轮次/重新打开清空，手动刷新传 `force_reload:true`。串行分页时不把未读完页的版本用于快返。旧客户端缺少字段继续正常读取，旧快照缺少 meta 时冷解析后升级内部缓存。首次无 cursor 必须仍读完整历史，不能拿数据库位点跳过正文。

超过现有 2 MB 全文快照上限时，成功解析后仍可保存小 meta，标记 `full_snapshot_available:false`；已读完的 UI 可使用无变化快路径。源变化、重新打开或强制刷新仍读来源。meta 不能代替最后有效全文：超限会话仍依赖 App 保留已加载正文；已有完整旧快照仍沿原失败兜底，不能声称已保证最新大文件跨进程恢复。

全文快照只在源版本变化且新鲜读取成功时尝试保存。文件追加、同尺寸改写、替换、截断、root/身份变化、半写失败必须使快路径失效；签名变化期间不重复盲读，不确认该版本，下次正常定时检查再读取。`get-session` 内部复用本次 `_associate` 已解析的事件生成 `round_detail/startup_turn_id`；引用内部 `_events`，不将它加入公共 JSON 或快照。

**本次维持既有 `seq:<n>` 游标、revision 映射与监控分页协议。** 已发现仅旧消息修订时响应游标可回退、首页 revision map 收入未来消息，以及 UI/monitor 共享修订位点的相邻问题；这些不是本次快路径的实现前提。本计划不顺带改自动监控。T1 的兼容检查须证明末端确认、重新打开、修订与分页没有因快路径被跳过；发现新增回归必须修正快路径，不靠修改监控完成判定消除失败。

源确实变化时仍走现有全量解析，因此本计划承诺降低无变化轮询成本和界面重复工作，不将其描述为完整的日志增量索引。


### 5.15.6 allowed_actions 新增

`archive`（可归档时）、`trash`（可移入回收站时）、`restore`（`save_state != active` 时）、`resume-auto`（`auto_advance_paused=1` **或** `automation.manual_takeover` 为真时）。禁用原因由 `blocked_reason`/命令错误原文提供。

> `resume-auto` 的第二个条件不可省：`resolve {action:"dismiss"}` 只在 review 阻塞时置 `auto_advance_paused=1`，非 review 路径的接管落在 `ready` 且不暂停——若只按暂停露出，那些任务的「交回自动化」入口在桌面端永不出现，D4 的单向门只关了一半。

### 5.15.7 已完成任务自动归档（KP-UI06，2026-11-04）

- 全局配置命令：`get-auto-archive-config {}` 与 `set-auto-archive-config {enabled: bool, after_days: int}`，均返回 `{config: {enabled, after_days}}`。缺省为 `{enabled:false, after_days:7}`；`after_days` 必须是 1–3650 的整数，布尔值不作为整数接受，非法值返回 `bad_request`。配置保存在既有 SQLite `settings.auto_archive_config`，读取默认值不产生写入；实际变更写 `auto_archive_config_changed` 审计事件，保存配置不立即归档。
- `tick` 的通用维护周期在 legacy/shadow/live 均适用，按当前配置对 `save_state=active`、`status=done` 且核心最终 `board_column=done` 的任务检查。归档计时使用稳定完成时间，不能取同步会改写的 `updated_at`：优先最近一次进入 done 的 `status_change` 事件；无可信完成时间的历史任务从首次检查起计时并持久化起点。重新开始后再次完成按新的完成时间计时。实际 `archived/trashed → active` 恢复后重新保留完整 N 天，active 幂等恢复不重置期限。
- 到达 `起点 + after_days × 24小时` 后，复用 §5.15.2 的事务内资格复核、领取竞争检查、queued 取消、保存状态更新和 `task_archived` 事件，actor 为 `scheduler` 并记录自动归档来源。存在活动发布/交付、执行领取、失联、发送不明或验证占用的任务跳过，不能藏起待处理事项；单项资格冲突不得中断其他候选。
- 全局暂停自动推进时暂停自动归档，恢复后按实际时间检查。任务级 `auto_advance_paused` 与保存状态整理独立；关闭自动归档仅停止后续处理，不自动恢复已归档项。自动检查依赖调度台运行并启用本机引擎；退出或关闭引擎期间不执行自动周期，重新运行后的周期补做已到期任务。显式核心 tick/claim 仍走同一维护规则；不需要模型、远端 Kaneo 写或文件删除。
- 沿用现有归档恢复入口与事件审计，无新增 task status 或 schema。完成/恢复计时辅助信息可保存在 `extra_json`，不影响旧客户端读取。

## 5.16 执行轮次索引与会话回收站（v1.5）

### 5.16.1 轮次索引 `execution_rounds`

以 `task_id + run_id` 唯一定位一个执行轮次（= session_marker 的两段），调度台本地表：

| 列 | 语义 |
|---|---|
| `task_id`, `run_id` | 复合主键；`session_marker = "<task_id>/<run_id>"` |
| `backend` | `pi`（历史行可为 `dsh`/`headless`，读取层已弃用为 unavailable） |
| `session_id`, `session_title` | 会话关联（pi 轮次由 worker 写入 job.json，读取层回填） |
| `run_status` | `pending\|running\|finished\|failed\|unknown`（最近观察值） |
| `config_json` | dispatch claim 时固化的 PI 执行配置快照（见 §5.17），此后设置变更不影响该轮 |
| `worktree_path` | 该轮独立 worktree 绝对路径（见 §5.18.1） |
| `started_at` | **启动意图落盘时间**（dispatch-start 事务写入；非空即禁止再创建进程） |
| `pid` | 已启动 worker 进程号（诊断/展示用，不作为存活或重启依据） |
| `save_state` | `active\|trashed`（会话保存状态，与任务 save_state 正交） |
| `saved_at`, `created_at`, `updated_at` | ISO 8601 UTC |

- **写入点**：① dispatch claim 时创建（backend/config 快照固化；v3 起 backend ∈ `pi|pi_desktop`，快照形状见 §5.23.3）；② 读取层回填——`list-sessions`/`get-session`/`trash-session`/`restore-session` 按 runs 根目录 `job.json` 身份核验（同 §5.15.5）后补入缺失行。
- **回填永不改写 `save_state`/`saved_at`**：已存在行只刷新 `backend/session_id/session_title/run_status/worktree_path/updated_at`——重复导入不得复活已删除会话。
- `run_status` 观察：pi 轮次以 `job.json.status` 为准并在读取时刷新索引；无 job.json/无 status 字段保持已存值（无则 `unknown`）。
- `run_status` 只是最近观察值，不作收尾信号；轮次是否已收尾以任务是否离开 observe/running 为准（§5.27.15）。
- 删除会话只改本表 `save_state`；不终止进程、不改任务生命周期、不删事件日志/运行记录/工作目录。

### 5.16.2 `trash-session` / `restore-session`

| 命令 | payload | 效果 |
|---|---|---|
| `trash-session` | `{task_id, run_id, expected_save_state?}` | `save_state→trashed`、写 `saved_at`；event `session_trashed` |
| `restore-session` | `{task_id, run_id}` | `save_state→active`、清 `saved_at`；event `session_restored` |

- 返回 `{"ok": true, "deduplicated": bool, "session": SessionInfo}`；已处于目标状态 → `deduplicated: true`，不重复写事件；`expected_save_state` 与当前不符（且非目标态）→ `conflict`。轮次不存在且无法经身份核验回填 → `not_found`。
- **禁止删除**（`conflict` + 中文原因；`list-sessions` 同轮返回 `blocked_reason` 同文案），任一成立即禁：
  1. **仍在执行/评审**：索引 `run_status='running'`，或该轮为任务当前轮次（task.session_marker 匹配）且 `task.status ∈ {planning, dispatching, prepared, submitting, running, in_review}`；
  2. **失联待处理**：存在 `run_id` 匹配且租约过期的 `claimed` dispatch 请求（未经常 `resolve release_lost` 解除）；
  3. **发送状态不明**：该轮为任务当前轮次且 `task.send_state='unknown'`。
- 删除**不停止进程**、不修改任务生命周期、不删除任何文件；`restore-session` 无禁止条件。两侧均可重复调用。
- 历史轮次（非当前轮次、run_status 非 running、无失联）允许删除。

### 5.16.3 `list-sessions` / `get-session` 扩展

- `list-sessions` payload 增加 `save_state ∈ active|trashed|all`，缺省 `active`；非法值 `bad_request`。
- `SessionInfo` 增加字段（`get-session`/`session-messages` 返回同扩展）：

```json
{"backend": "pi|dsh|headless", "run_status": "pending|running|finished|failed|unknown",
 "save_state": "active|trashed", "saved_at": "ISO|null",
 "allowed_actions": ["trash-session"] | ["restore-session"] | [],
 "blocked_reason": "<中文原因|null>"}
```

- `allowed_actions`：active 且非禁止 → `["trash-session"]`；trashed → `["restore-session"]`；active 且禁止 → `[]` + `blocked_reason`。

## 5.17 PI 执行配置与能力查询（v1.6）

KP-E01 起，`pi` 执行配置仅用于历史读取；设置命令仍兼容保存旧字段，但不能据此启动新执行。新派发的能力门与 Plus/Codex 配置以 §5.27.7、§5.23、§5.31 为准。

### 5.17.1 配置对象

settings 键 `exec_config`（JSON；v3 起允许 `backend`/`pi_desktop` 扩展字段，见 §5.23.3——缺省按 `backend:"pi"` 解释）：

```json
{"provider": "CloseAI", "model": "deepseek-flash",
 "reasoning_effort": "xhigh", "agent_preset": "default",
 "updated_at": "ISO"}
```

- **初始默认**（未保存时生效值）：`CloseAI / deepseek-flash / xhigh / default`。
- 执行问答扩展 `execution_question_max_wait_seconds`（非负整数，缺省3600，0不限）；在 `set-exec-config` 顶层接收并合并保存，派发快照冻结。`pi_desktop` 五字段授权配置形状不变，旧配置/快照缺省值见 §5.28.5。
- `agent_preset` 对应 `agents_dir`（缺省 `<app_support>/agents`，`KANPILOT_AGENTS_DIR` 覆盖）下的 `<name>.md` 文件；worker 经 `pi --system-prompt <file>` 注入。
- 凭据只查就绪态：`pi auth check --provider <p> --model <m>` 的退出码；任何命令、界面、日志、数据库**不得**输出或持久化凭据值，也不读取 `~/.pi` 之外的 pi-desktop 内部库。
- 调度台改配置只写本库 `settings.exec_config`；不写 `~/.pi/agent/*`、不动 pi 全局配置。

### 5.17.2 命令

- `get-exec-config {}` → `{"config": {...}|null, "defaults": {...}}`；`config=null` 表示从未保存，`defaults` 恒为初始默认。
- `set-exec-config {provider?, model?, reasoning_effort?, agent_preset?}`（至少一个字段；未知字段 `bad_request`）：
  - 对照 `exec-capabilities` 校验：`provider`/`model` 必须存在；`reasoning_effort` 必须是**该模型支持值之一**（禁止显示/接受模型不支持的等级）；`agent_preset` 必须在 roster（`<name>.md` 存在）且无 `broken`。
  - 失败 → `bad_request` + 具体原因，**不静默降级、不自动换模型或 agent**；成功 → 写 `exec_config` 并返回 `{"config": {...}}`。合并更新（只给部分字段时保留其余已存值；从未保存时其余字段取默认）。
- `exec-capabilities {}` →

```json
{"ok": true,
 "pi": {"path": "/path/to/pi|null", "version": "0.85.1|null",
        "home": "/Users/x/.pi"},
 "providers": [{"id": "CloseAI", "display_name": "CloseAI",
   "models": [{"id": "deepseek-flash", "name": "...",
               "reasoning_efforts": ["minimal","low","medium","xhigh"]}]}],
 "presets": [{"id": "default", "name": "default",
              "description": null, "broken": null,
              "path": "<agents_dir>/default.md"}],
 "checks": [{"name": "pi_binary", "ok": true, "detail": "..."}]}
```

  - 数据源：`PI_HOME`（缺省 `~/.pi`，`KANPILOT_PI_HOME` 覆盖）下 `agent/models.json` 的 `providers.<id>.models`；`reasoning_efforts` 由模型 `reasoning` + `thinkingLevelMap` 推导（reasoning=false → 空集）。preset roster = `agents_dir` 下全部 `*.md`（文件名 stem 为 id）。
  - `pi` 可执行：`KANPILOT_PI_BIN` 覆盖 → PATH 解析 → 回退 `~/.npm-global/bin/pi`（Finder 启动的 app PATH 不含用户 bin 目录）；运行 `<bin> --version` 取首个 `x.y.z` 形态行（超时 10s）。
  - `checks` 至少含：`pi_binary`、`models`（models.json 可读且含 providers）、`agent_preset`（agents_dir 下存在 *.md）、`credential`（当前配置 provider/model 的 `pi auth check` 退出码；detail 只写就绪/未就绪摘要，不写密钥值）。
  - 任一关键项失败 → `ok:false`，具体项 `ok:false` + detail（仍返回已解析到的部分）。

### 5.17.3 配置快照与派发阻断

- **快照固化**：dispatch claim 时把当前生效配置复制进该轮 `execution_rounds.config_json`；此后 `set-exec-config` 只影响新轮次。
- **派发阻断**：dispatch claim 校验链（§4.5）追加第 7 步 `exec-capabilities` 可用性检查（`ok==true`，即 pi 可执行、models.json 可读、当前配置的 provider/model/effort/preset 有效、凭据就绪）。不满足 → 按 §4.5 确定性失败处理（`validation_failed`，task → `needs_user`），**不自动换模型或 agent**；`dispatch-start` 落盘前复核同一条件（失败 → `validation_failed`，不启动进程）。
- 能力检查反映**当前进程环境**（pi auth 状态即执行端环境）；执行端环境缺凭据即阻止派发。

## 5.18 PI 执行接入（backend=pi，v1.6）

本节的 `backend=pi` 启动流程作为历史协议保留。KP-E01 起不再创建 pi 执行轮次，也不发送或启动未开始的旧 pi 轮次；已启动轮次的读取、会话身份核对和幂等回执继续可用。完成判定统一使用 §5.27.11 的结构化报告门，旧转录与人工接受不能放行。

### 5.18.1 后端、进程与 worktree

- **新 dispatch claim 按 `exec_config.backend` 固化**：缺省 `backend:"pi"`（claim context 增加 `backend` 与 `exec_config` 快照 `{provider, model, reasoning_effort, agent_preset}`）；v3 起 `backend:"pi_desktop"` 时走 §5.23.3 分支（快照 `{backend:"pi_desktop", connection_file, provider_id, model_id, thinking_level, permission_mode}`）。**历史轮次**（rounds.backend ∈ `dsh|headless` 等旧值）：DB 行保留，读取层返回 `unavailable` + detail「旧后端会话已弃用（仅 pi 可读）」，不取消、不重发。
- 每轮启动**独立 pi worker 进程**（`python3 -m kanpilot.pi_worker --spec <spec.json>`），并使用**独立 worktree**：执行分支持续使用 `worktrees_root/<task_id>/run`（2026-11-10 KP-WT01 起；此前为 `<task_id>/branch`，历史非分支执行回退仍为 `<task_id>/<run_id>`）；规划与评审使用 §5.29.6 的任务阶段树 `<task_id>/{plan,review}`，自 `task.repository` 创建；会话删除不删除 worktree。
- worker 拉起 `pi -p --mode json --session-dir <run_dir>/pi-sessions --model <provider>/<model> --thinking <level> --system-prompt <agent.md>`（`agent.md` 为空则不传该参数），`cwd=spec.cwd`，`start_new_session`，env 透传 + `PI_HOME`（`KANPILOT_PI_HOME` 优先）。stdout 逐行消费 JSONL：OSC 序列与非 JSON 行丢弃。
- 运行记录目录沿用 `<session_runs_root>/<task_id>/<run_id>/`（缺省 `~/Library/Application Support/KaneoPilot/runs`）：`job.json`（`backend:"pi"|"codex"|"pi_desktop"`、`session_id`/`session_title`、config 快照、pid、`status ∈ running|finished|failed`、起止时间、`exit_code`、`detail`；pi_desktop 轮次另含 §5.23.3 的 `turn_id`/`send_state`）+ `events.jsonl`。`job.json` 身份核验（task_id/run_id/backend）同 §5.15.5；身份不符 → 读取 `unavailable` + `run_status` 记 `failed`（detail=identity_mismatch），不读他目录。

### 5.18.2 pi 事件流 → events.jsonl（事件契约不变）

worker 把 `pi --mode json` 的 JSONL 帧映射为 `events.jsonl`，每行 `{"v":1, "seq":<int 单调递增>, "ts":"ISO", "type":...,...}`；**半写行容忍**（尾行截断丢弃，保留上一份有效内容），**首事件恒为 `session`**，收尾写序恒「job 先、session 补齐、terminal 最后」。pi → events 映射：

| pi 帧 | events `type` | Message.type | 说明 |
|---|---|---|---|
| `session`（id/name/cwd） | `session` | `system` | **首事件**，dispatch-confirm 核验凭据 |
| `message_end`（user） | `user` | `user` | 提示词/指令 |
| `message_end`（assistant，text+thinking 块拼接） | `assistant_message` | `assistant` | 同 seq 内容更新 → revision 变化 |
| `tool_execution_start` | `tool_call` | `tool_call` | `tool.name`/`tool.input` |
| `tool_execution_end` / `toolResult message_end` | `tool_result` 或 `command_output` | 同名 | bash 类工具 → `command_output`，exitCode 入 `tool.exit_code` |
| `turn_end`/`agent_end` | （驱动 job，不发消息） | — | `agent_end`+exit 0 → finished/completed |
| 进程终了 | `terminal` | `system` | `outcome`/`reason`，驱动 `run_status` |

- 稳定标识 `id = "round:<seq>"`、`seq` 排序、`id+revision` 去重/更新、`revision` 为内容 sha 派生整数——全部沿用 §5.15.5 口径；`run_id` 由命令层注入。
- `extension_ui_request` 等 UI 交互帧与 OSC 噪声**不进入** events.jsonl。
- 覆盖要求：正文、工具调用、命令输出、子 agent 事件均须透出到阅读器消息流。

### 5.18.3 派发状态机（pi 分支）

顺序：`claim(→dispatching, 固化快照)` → `dispatch-prepare` → `dispatch-begin-send`（远端迁移，语义不变）→ `dispatch-start` → `dispatch-confirm`（→running）；失败仍走 `dispatch-fail`。

- **claim context（v1.6）**：context 增加 `backend: "pi"` 与 `exec_config` 快照；`instruction` 为无附件形态——`任务标识：<task_id>/<run_id>。读取并完整执行计划文件 <plan_path>，保留现有改动，按计划使用 subagent 和独立 worktree，完成验证并报告结果。`
- **`dispatch-prepare` evidence**：`{"session_marker","repository","backend":"pi","config":{provider,model,reasoning_effort,agent_preset}}`。核心校验：marker/repository 等于任务；`backend` 与该轮一致；`config` 全等于该轮 `config_json` 快照；计划哈希自 claim 未变。通过 → `prepared`（存 `ui_evidence`）。
- **`dispatch-start {task_id, run_id}`**：要求 task `submitting`（即 `dispatch-begin-send` 已完成）、该轮有 claimed dispatch 请求、轮次 `backend=pi`。
  1. **可用性复核先行**：§5.17.3 门 → 失败 `validation_failed`（不落意图、不启动进程；任务交 dispatch-fail 处置）。
  2. **意图先落盘**：单事务写入启动意图 `started_at`；已存在启动意图 → 返回 `{"status":"started","deduplicated":true,...}`，**绝不创建第二个进程**（同一轮次只允许一次真实启动，不凭 PID 判断存活去重启）。
  3. 创建 worktree（已存在同路径则复用；`task.repository` 非 git 仓库时退化为普通目录并在 spec 记 `worktree_mode:"plain"`）→ 写 `spec.json`（含 `pi_home`/`agent_md`/`timeout_seconds` 等）→ 拉起 `kanpilot.pi_worker` 进程（独立会话，stdout/stderr 重定向 `worker.log`）→ 事务内记录 `pid`/`worktree_path` → event `round_started`；拉起失败 → `internal`（意图保留供取证）。
  4. 轮询 `events.jsonl` 首个 `session` 事件至多 `pi_start_wait_seconds`（默认 30，env `KANPILOT_PI_START_WAIT` 秒可覆盖）。
  - 返回 `{"status":"starting"|"started", "pid": int|null, "session_id": str|null, "worktree_path": "...", "deduplicated": bool}`；超时未见 session 事件 → `status:"starting"`、`session_id:null`（执行端经 `get-session` 轮询到 `session_id` 后再 confirm）。
- **`dispatch-confirm` evidence**：`{"session_marker","repository","backend":"pi","session_id":"...","protocol_seen":true,"config":{...}}`。核心校验：该轮启动意图已落盘且 `started_at` 非空；`events.jsonl` 已出现 session 事件且 `session_id` 匹配；`config` 等于快照 → 走既有 running 迁移（sent/send_state/monitor 请求/释放串行位不变）。session 事件缺失 → `evidence_invalid`，task 停留 `submitting`（同 §5.13-7 口径）。
- **`dispatch-fail` 沿用**；`send_state=unknown` 时保留启动意图（pid/session_id/config）供恢复与取证——发送结果不明不得清空恢复信息。

### 5.18.4 监控、完成判定与异常

- monitor 读取轮次状态与执行证据：`get-session` 返回的 `SessionInfo` 含 `run_status`，并返回 `round_detail`：

```json
{"round_detail": {"backend":"pi","run_status":"running","worktree_path":"...",
  "pid": 123, "started_at":"ISO|null","ended_at":"ISO|null","exit_code":0|null,
  "terminal":{"outcome":"completed|failed","reason":"..."}|null,
  "progress":{"text":"...","at":"ISO|null"}|null,
  "config":{...}}}
```

  执行证据 = `events.jsonl` 中的工具/命令输出与终止事件（经 `session-messages` 读取）。
- **最新进展（只读展示，KP-EP01）**：`round_detail.progress` 优先取最后一条有效 `progress` 事件；旧日志没有该事件时回退到最后一条非空助手消息，按同一规则取首个可用行。投影为 `{text, at}`。`text` 只取助手消息的首个非空行（去 Markdown 前缀、折叠空白、最多 160 字符，空内容/代码围栏/JSON 对象或数组不产出），`at` 取源消息时间（缺失时取事件时间）；无事件为 `null`。该字段只供界面显示「最新进展」，不参与完成、失败或验证判定，也不能据此推进状态。监控的 `last_progress` 在「仍在运行」分支优先写该文本，缺失时回退「本轮仍在运行」。
- **目标进度（只读展示，KP-EP01，2026-11-12）**：完整 `get-session` 的 `round_detail.goal_progress` 返回 `{title, markdown, items:[{id,label,status}], completed, total, revision, at}` 或 `null`。从当前目标成功的 `SubmitGoal` 与 `UpdateGoalProgress` 工具结果还原；进度须有输出 `details.ok=true`，不采纳调用中/失败结果；状态仅 `pending/in_progress/completed/failed`，完成数仅计 `completed`。按源消息修订消歧，新目标清空旧清单，按 job 的轮次关联限制串入。目标说明保留契约 markdown；尚无清单时 `items=[]/total=0`，不编造 `0/0` 完成比例。无目标/非目标轮次为 `null`；`status_only` 不带目标文字。复用已有采集事件，不额外访问 Plus、不新增命令或 schema；不是完成/失败/验收证据。
- **历史 Goal 转录证据的审计窗口（不作为新引擎完成凭据）**：有 Goal 审批标记时，只认同执行 turn 的消息或可信的执行起点之后的消息；保留消息原始 turn 身份与时间缺失标记，不以采集时间冒充执行开始。缺可信边界显式返回 `whole_round` / `unscoped_goal_window`，monitor 转 `verification_unconfirmed`；没有 Goal 标记的普通轮次沿用整轮证据。live 按 §5.27.11 核对当前执行轮次的 Plus 工具证据，不在本地代跑 verify。
- **新生成 Goal 材料的交付排除**：仅 HEAD 原本未跟踪、普通真实目录中的新 `.pi/goal/*.md` 普通文件可排除；不追随符号链接，不排除已有 tracked 文件的修改/删除或其他 `.pi` 文件。安全 Goal 材料不计作任务改动、不阻止干净检查、不进交付提交；用户已暂存的 Goal 材料保留。核心源码/索引指纹及 live 提交的 hook、恢复与索引并发核验仍按 §5.27.11。
- **完成判定须同时具备**：(a) 主会话 `terminal` 事件 `outcome=completed`；(b) 进程结果 `job.json.status=finished` 且 `exit_code=0`；(c) 验证证据（结构化报告覆盖冻结计划每条 verify，绑定原生命令整数退出码 0、当前轮次与源码；缺失转 verification_unconfirmed，不能人工接受绕过）。三者齐 → `advance-task --target in-review` → `report succeeded`（既有流程不变，Review 仍是 Done 的前置）。
- **明确异常**（→ `run_status=failed`，detail 记原因；monitor `report needs_user` + `failure_code=execution_failed`）：崩溃（进程非 0 退出/信号）、超时（超过 `pi_round_timeout_seconds`，默认 14400，settings 兼容旧键 `dsh_round_timeout_seconds` 回退）、日志截断（events.jsonl 尾部不完整且无 terminal）、身份不符（job.json/事件身份与目录不符）。**不自动重新提交、不自动重建轮次**。
 - **单独条件不得推动完成**：子 agent 结束、进程正常退出、模型自称完成——任一单独出现都不满足 (a)(b)(c)，任务保持 `running` 或按异常处置。

### 5.18.5 worktree 与评审衔接

- context / `get-task.execution_round` 提供 `worktree_path` 时，monitor 验证与 review 评审在该 worktree 内进行（`git -C <worktree>` 读改动）；主仓库检出不被改动。
- Done 后 worktree 与运行记录保留；受 PR 交付管理的任务由调度台提交，Review 通过后推送并开 PR，合并后完成；项目显式开启自动合并时按 §5.27.16 合并，否则只观察；普通手动任务沿旧流程。

### 5.18.6 引擎 verdict（Plus 执行验证，Pilot 核对结构化报告）

验证命令只由 Plus 执行。Pilot 不维护另一套 Java/SDK/设备验证环境，不在 live、shadow 或手动恢复路径执行计划中的 verify 命令。完成判定的结果来源是 Plus 结构化 Goal 报告，Pilot 不回查转录中的工具结果。Git 身份读取、源码指纹和既有交付提交保持在核心完成。

- 有效 diff 排除 `.pi/**` 与交付构建产物，必须非空；空转仍按既有质量阶梯处理。补验轮可计入当前任务已由核心登记的提交成果：核对同仓库任务分支、base/head、原任务/执行 trailer 及登记提交链，并确认相对基线仍有净源码差异；任意历史提交或无净源码变化不构成果。当前报告、冻结 verify 与当前源码快照仍须全部核验。无新源码时复用原提交 SHA、为当前 run 登记复用来源，禁止制造空提交；之后仍需新的独立 Review。
- **证据/记录收尾轮（2026-11-13）**：计划正文 `## 交付类型` 段写明「证据/记录收尾」时，本轮按声明**不产生源码 diff** 是预期行为。monitor verdict 放行空 diff 需三条同时成立：① 声明的 `plan_delivery_kind="evidence_only"`（publish-plan 由 `planfile.delivery_kind` 解析并投影到 get-task）；② 该轮 `.pi/**` 确有证据材料改动；③ 冻结 verify 命令逐条真实退出 0。缺任一条仍是空转失败。同类型轮次的 delivery-commit 返回 `outcome="unchanged"`：不创建空提交、沿用既有 head 继续评审，并记 `delivery_unchanged` 事件。Review 需核对声明与实际一致（证据落在声明位置、verify 真实通过、没有把该改代码的工作伪装成证据轮），不一致或 verify 失败仍按缺陷/验证失败处理。理由：只补证据、只准备依赖环境或只追加记录的任务在任何门禁下都无法产生源码 diff，历史上有两例因此永远无法自动完成。只有 `.pi/**` 变动、没有源码交付物的轮次仍判 `empty_diff`（不放宽门禁），但 `detail` 必须写明“只有 .pi/** 证据材料变动（N 项）”、给出可执行下一步，不能用泛化的“空转”让用户和自动重规划无从下手。
- verify 只接受执行环境能直接运行并返回退出码的命令。设备/模拟器/录屏类命令（首词 `adb`/`avdmanager`/`emulator`/`simctl`/`scrcpy`/`screencapture`/`idevice*`，或 `xcrun simctl`、`flutter run|drive|install` 前缀）在 `parse_verify_block` 直接拒收（2026-11-12）：执行环境没有真机或屏幕，写进 verify 只会让每轮验证必然失败；这类验收写进计划正文的「人工验收」清单。
- 计划冻结顶层 verify 围栏的 1–5 条命令。Plus 在本任务工作树逐条执行，并在完成时以结构化 Goal 报告（`SubmitGoalReport`）提交 `checks`，逐条列出冻结命令、退出码与结果。报告是完成判定的唯一结果来源；助手的文字总结不能作为通过依据。
- 核心核对 task/run/turn 身份、`plan_sha256` 与登记工作树。报告经 `read_goal_report` 读取并做身份核对（session、proposal、execution 相符；绝不按名称或标题匹配）。本轮执行 turn 与报告 turn 都必须属于已批准的 turn 链（含 `turn_adopted`）。规划、旧 turn、任意人工接续与其他 agent 的报告不能混用。报告不可用（not_found、pending、draft、failed、corrupt、truncated）为未确认。报告底线（不含 reviews，与 `verify_goal_completion` 的确定性部分同口径）要求 `ready`、`integrity.kind=structured`、`execution.status=completed`、`verdict=met`；任一不满足（如 fallback 报告）同为未确认。
- 冻结 verify 每条命令（去除行内 `VAR=value` 环境前缀与尾部中文注释、去首尾空白后，与检查命令精确相等）必须在报告 `checks` 中对应一条 `exitCode=0` 且 `result=passed` 的记录；缺一条即未确认。真实非零退出或 `result=failed` 为质量失败。
- Plus worker 在成功终态落地前记录 `verification_source_sha256`，核心与当前源码指纹比较，并前后复校 binding 与报告哈希。报告不带源码指纹，该终态快照用于补足“验证的树 = 交付的树”。
- `extra.engine_verdict` 收据新增 `evidence_source=goal_report`，并记录 `report_id`、`report_sha256` 与逐条覆盖结果。真实非零结果为质量失败；明确 Plus 环境错误为环境失败；报告缺失、身份变化、覆盖缺失为 unconfirmed，不自动启动质量补救。新通过收据仍绑定交付提交树。旧值 `plus_tool_results` 仅用于历史审计。
- 旧本机 `verification_checks` 和旧 engine verdict 保留供历史审计，不覆盖新的 Plus 结果、不作为当前完成门的替代凭据；历史 job 不得在只读恢复时补造“当时源码快照”。
- `verify_env` 保留配置兼容与历史查阅，不注入 Pilot 验证进程，也不作为 Plus 已配置的证明。Java/SDK/设备问题应在 Plus 实际执行环境处理。
- `engine-verdict {task_id, expected_execution_run_id, expected_plan_sha256, operation_id?}` 只核证，不派发模型、不代跑验证。相同操作去重必须同时符合当前证据来源、文件指纹和源码身份。

## 5.19 执行端调度（App 内置，v1.6）

本节为历史记录；已由 §5.27 的 EngineSupervisor + `engine run` 取代。当前周期 tick 见 §5.27.15，不再由 ExecutorScheduler 调用。

- 四个执行端（plan/dispatch/monitor/review）由 **KaneoPilot App 内置 ExecutorScheduler** 拉起：定时器按错开分钟触发（plan 0/15/30/45、dispatch 4/19/34/49、monitor 8/23/38/53、review 12/27/42/57 分，与旧 automation 契约一致）。
- 每次触发：`executor-status` 查单飞（该 stage `running` 非空则跳过）→ `python3 -m kanpilot.executor_runner --stage <stage>`（core 根为 cwd；PATH 注入 `~/.npm-global/bin`）。
- **常驻菜单栏**：关窗后继续调度，登录项可启用；退出 App 停止调度与本实例 MCP 服务，但不结束 Plus 会话。详见 §5.27。
- executor_runner 职责：渲染 `core/executor_prompts/<stage>.md`（`{PREAMBLE}` 展开、路径占位符替换；核心命令写成 `{PYTHON} {KANPILOT} <command>`，`{PYTHON}` 是核心自己的 `sys.executable`（shell 引用），不依赖执行端 shell 的 `PATH` 里有哪个 `python3`；`sys.executable` 为空时渲染失败，不猜解释器）→ 拉起 `pi -p --mode json --session-dir <app_support>/executor-sessions/<stage>/ --no-extensions --no-context-files --no-skills` → 事件流落 `<app_support>/executor-logs/<stage>-<ts>.log` → 超时（settings `executor_timeout_seconds`，缺省 1800s）终止进程组。
- runner 自己把运行记录写 `settings.executor_runs[stage]`（`pid/started_at/log/exit_code/finished_at`）——`executor-status` 读取的唯一数据源。
- `executor-status {}` → `{"stages": {"<stage>": {"running": <entry>|null, "last": <entry>|null}}}`；`running` = entry.pid 存活探测通过。
- **本地网络/代理**：macOS 本地网络隐私会拦截未授权 app 对 LAN（如模型端 `192.168.0.0/16`）的直连，pi 报 `Connection error`。调度器拉起子进程时探测系统 HTTP 代理（`CFNetworkCopySystemProxySettings`）并注入 `HTTP(S)_PROXY`（`NO_PROXY` 仅 localhost/127.0.0.1/::1），让 pi 经 loopback 代理转发到 LAN；模型在公网/localhost 时同样无害。

## 5.20 保存状态终态与永久从列表移除（v2，T1/T4）

### 5.20.1 `purged` 终态

`save_state` 增加第四个值 `purged`（终态）。语义：**永久从列表移除**——任务/轮次不再出现在任何常规列表与统计中，但数据库实体、requests/attempts/events、计划/报告/会话文件与 worktree **全部保留**，不物理删除、不释放磁盘空间。

- 只能从 `trashed` 发起；活跃或仅归档记录不得直接 purged。
- purged 任务/轮次不可经普通恢复入口恢复、不可排队、不可修改（任务仅允许下述用户显式 `reconnect-task` 例外；轮次仍不可恢复）、不被 `sync-tasks`/目录回填复活。所有写入口（enqueue/resolve/claim/report/publish-plan/dispatch-*/advance-task/register-review/create-review-fix/trash-*/restore-*/archive-*/set-priority）对 purged 目标一律拒绝（`conflict`），不只隐藏按钮。
- 明确 ID 的 `get-task`/`get-session`/`get-request` 仍可读取审计详情：返回 `read_only: true`、`allowed_actions: []`、附原因字段；不得报「不存在」。
- 运行记录（events）仍可打开只读详情；`list-events` 不受 purged 影响（历史照常可翻页查看，标题经 §5.21.3 规则回填）。

### 5.20.2 `purge-task` / `purge-session`

| 命令 | payload | 返回与语义 |
|---|---|---|
| `purge-task` | `{task_id, expected_save_state: "trashed"}` | `{ok, deduplicated}`；已 `purged` 为幂等成功。前置：`save_state` 必须为 `trashed`（否则 `conflict` 中文原因），且满足安全条件——无 `queued`/`claimed` 请求、无未解除失联、`send_state != 'unknown'`。同事务复核；条件不满足 → `conflict` 逐项给原因。 |
| `purge-session` | `{task_id, run_id, expected_save_state: "trashed"}` | 同上，精确到轮次（`execution_rounds.save_state`）。轮次不存在 → `not_found`。 |

- 永久移除任务后：其关联会话（`execution_rounds`）与请求退出常规列表及统计；`list-sessions`/`list-requests`/`list-tasks` 默认排除（`list-requests`/`list-sessions` 支持 `include_removed`/对任务 save_state 的排除由 `save_state='purged'` 天然过滤）。
- 每项独立事务，不回滚已成功项；「清空当前分类」由界面固定本次确认时的对象集合逐项调用，不把随后新进入回收站的对象一起清理。
- 确认文案（UI）：「永久从列表移除；保留历史记录与文件，不释放磁盘空间。」

## 5.21 可处理请求详情与可读事件（v2，T2/T3）

### 5.21.1 `get-request`

`get-request {request_id}` →

```json
{"request": {"request_id","idempotency_key","task_id","stage","kind","status",
 "display_status","priority","not_before","requested_by","run_id","claimed_by",
 "claimed_at","heartbeat_at","lease_expires_at","result","attempt_no",
 "created_at","updated_at"},
 "task": {TaskSummary}|null,
 "attempts": [Attempt],
 "allowed_actions": ["view","set-priority","release_lost","retry","replan","prepare_plan","fetch_todos", ...],
 "blocked_reason": "<中文原因|null>",
 "read_only": false,
 "log_path": "<该请求关联轮次的 events.jsonl 绝对路径|null>",
 "attention_state": "actionable|historical|informational"}
```

- `task` 为关联任务摘要（TaskSummary）；无任务（plan-scan）或任务已 purged 时为 `null`（purged 任务仍可经 `read_only:true` 的 `get-task` 查看）。
- `attempts` 按 `id` 升序；含结构化结果（result_json）、失败说明（note/failure）、`send_state`、`evidence`。
- `allowed_actions` 由核心按**当前任务状态与失败阶段**派生，UI 只渲染、不自判：
  - `queued`：`view`、`set-priority`；旧未确认规划（kind=plan 且 payload 无 `manual_authorized`）追加 `prepare_plan`（「准备规划」，打开材料面板）。
  - `claimed`：`view`（进度/日志）；失联（租约过期）追加 `release_lost`；不显示普通重试。
  - `failed`：按当前任务状态与失败阶段给合法动作——`retry`（send_state=not_sent/非 dispatch 阻塞）、`replan`（needs_user）、`release_lost`（失联遗留）、`prepare_plan`（规划类失败重试先打开材料面板）；发送结果不明（send_state=unknown）不出现普通重试。
  - `succeeded`/`cancelled`：`view`（只读）。
  - 无任务的旧 `plan-scan`：`view`、`fetch_todos`（「重新获取 To Do」进入规划面板；不恢复自动扫描）。
- `read_only`：purged 关联、或 `succeeded`/`cancelled`/`failed` 终态且无可执行动作时为 `true`。
- `attention_state`：`actionable`（queued/claimed/lost/当前失败需处理）｜`historical`（旧失败已有后续成功、任务已归档/回收/移除、或终态无待办）｜`informational`（succeeded/心跳等纯记录）。历史失败不冒充当前异常：同一任务的旧 failed 请求在已有更新成功请求或任务已离开该阶段时归入 `historical`/`informational`。

### 5.21.2 `list-events` 扩展

```text
输入：task_id?、stage?、result?、query?、before_id?、limit?
输出：{"events": [...], "next_before_id": <id|null>}
```

- 每页默认 `limit=100`，上限 `200`（>200 按 200 处理，非法值 `bad_request`）；`before_id` 为严格小于该 id 的游标（`id < before_id`），无则取最新页。排序恒 `id DESC`；翻页期间新追加事件（id 更大）不会使已翻页结果重复/错位。
- 每条事件在原字段（`id/at/task_id/request_id/kind/actor/detail`）上补充：`task_title`、`project_name`、`stage`、`result`、`summary`。
- **标题回填**：优先取仍保留的任务实体 `title`；任务已 purged/删除则取可读取的来源快照标题（`source_path` 快照 `task.title`）；确无标题 → `task_title="未保留标题 · <短id>"`（短 id 取前 8 位），不编造名称。`project_name` 同口径。
- **stage/result/summary 由核心统一派生**（`stage` 取事件关联请求/任务的阶段，`result` 取 request 终态或事件语义结论，`summary` 为中文一句话摘要）；未知事件 kind 显示中性摘要+原始类型，不猜成成功。
- **搜索**：`query` 在核心对**全部历史**执行（匹配 task_title/project_name/task_id/request_id/中文摘要/detail 原文），先过滤再按 `id DESC` 分页——不是只搜当前页。`stage`/`result` 同样先过滤后分页。
- 详情字段（原始 JSON `detail`、完整 `request_id`/`task_id`、`detail` 内哈希、actor）全部保留，供 UI 展开复制；不因无 task_id 而无法查看。

## 5.22 手动规划链路（v2，T5）

### 5.22.1 获取与准备

| 命令 | payload | 返回与副作用 |
|---|---|---|
| `fetch-todos` | `{}` | `{fetched_at, items[]}`；复用 bridge 分页读取每个 To Do 的描述/评论/关系/活动。每项含 `task_id/title/project_id/project_name/requirements_sha256/source_sha256/kaneo_status/repository/local_status/attachments[]/selectable/blocked_reason`。不导入任务、不创建请求。 |
| `prepare-plan-input` | `{task_id, expected_requirements_sha256, local_paths[], supplement, excluded_remote_ids[]}` | 重新获取该任务（bridge `get-task` 核验需求哈希）→ 建不可变材料目录 → `{input_id, input_sha256, files[], issues[], can_start}`。不入队、不调用模型。 |
| `start-plans` | `{items: [{input_id, input_sha256, expected_plan_sha256?, planner_method?, base_choice?}]}`（v3：`planner_method` ∈ `builtin|spec_plan`，缺省 `builtin`，见 §5.23.2） | 每任务独立提交 → `{results: [{task_id, request_id?, deduplicated?, code?, error?, waiting_reason?}]}`。只有成功项进入规划队列。 |

规则：

- 使用已保存项目映射与仓库路径；未映射项目仍展示但 `selectable=false` + `blocked_reason` 说明；不新增项目配置系统。
- 每个 To Do 独立规划、独立产出；同一时间只领取一个规划任务。
- 附件：图片 PNG/JPEG/WebP、日志 UTF-8 文本；单文件 ≤20 MiB、每任务材料合计 ≤100 MiB，超限明确报错（`validation_failed`），不静默截断。
- 重新规划材料的 `execution_worktree` 分支单独设证据上限（2026-11-12）：`.pi/**` 是执行端私有证据与运行材料（lsof 全量输出、录像、APK、日志），单文件只内联 ≤128 KiB 的文本，超限项仍在 `changes[]` 登记 `reason=evidence_too_large`，让规划器知道有这份改动但不读正文。理由是历史任务整包 222 文件/103.7 MB 的 `.pi/**` 证据把 Codex 规划拖到 1800s 超时并反复重规划。
- 识别任务附件中的可下载 URL、描述与评论中的 Markdown 图片/文件链接及 HTML 图片；未知附件结构/格式/失效链接列入 `issues[]` 且 `can_start=false`，须补齐或 `excluded_remote_ids` 明确排除后才能开始。
- 下载只向 Kaneo 同源地址发凭据；跨域/重定向不携带 `Authorization`；不输出凭据或带认证参数的 URL。
- 本地文件与已下载文件复制到应用管理的材料目录 `planner_inputs/<input_id>/`，记录 `name/source/media_type/sha256/size`；不依赖临时剪贴板路径长期存在。
- 描述/评论链接下载的文件（如无扩展名的 Kaneo `/api/asset/<id>`）按文件头魔数识别图片：PNG（`89 50 4E 47 0D 0A 1A 0A`）、JPEG（`FF D8 FF`）、WebP（`RIFF????WEBP`）。命中时 `media_type` 记 `image/png|image/jpeg|image/webp`；原名不带该类型扩展名时在原名后追加 `.png|.jpg|.webp`（不改原名其余部分、不改文件内容），使 Codex/Claude（按扩展名）与 Plus（按 media_type/扩展名）都把它作为图片附件。未命中保持原名与 `media_type=null`。只看文件内容，不信远端 `Content-Type`。
- `source_sha256`/`requirements_sha256` 保持原口径；补充说明、附件内容、排除项进入独立 `planner_input_sha256`（= `input_sha256`，对 manifest 规范化重算）。
- 源快照与附件按 `input_id` 存为不可变产物（`planner_inputs` 表 + 目录）；复用请求 `payload_json` 保存 manifest，不新增附件数据库表。

### 5.22.2 排队、去重与手动门控

- `kind=plan`、幂等键 `plan:<task_id>` 不变；`payload_json` 增加 `manual_authorized: true`、`input_id`、`planner_input_sha256`、材料 manifest、`model_config`（planner_model/reasoning_effort）、`confirmed_at`。
- `tick` 不再生成 `plan-scan`；`sync-tasks`、create-review-fix 登记、resolve retry/release_lost 不再自动创建/启动 plan 请求。需求变化仍更新状态与证据（task→needs_plan），但等待用户经 `prepare-plan-input`+`start-plans` 手动提交。
- 旧未授权 queued plan 请求（payload 无 `manual_authorized`）保留，UI 显示「等待确认材料」；用户提交时复用该请求（写回已确认输入 payload），不新建。
- 已授权 queued 且 `input_sha256` 相同 → 幂等返回原请求（`deduplicated:true`）；输入不同 → `conflict`（不偷偷替换材料）。`claimed` 请求不可覆盖。
- `start-plans` 前置拒绝：存在非规划活动请求、任务不活跃（非 active/purged）、`send_state=unknown`、或 ready 任务 `expected_plan_sha256` 与当前 `plan_sha256` 不符（重新规划需先确认现行计划）→ 逐项 `code`/`error`/`waiting_reason`。
- 自动领取与指定 `request_id` 的 `claim` 都检查 `manual_authorized`：未授权 plan 请求 → 自动取单跳过、定点 claim 返回 `claimed:false, reason:"unauthorized_plan"`；不增加 attempt、不改状态。
- 点击「开始规划」后立即唤起规划 runner（见 §5.22.3）；App 运行期间及重启后只继续领取**已确认**的队列，不自动发现新任务。
- 全局/阶段 `paused` 与任务 `auto_advance_paused` 始终生效，不因手动绕过；已排队但暂停时 UI 显示原因。

### 5.22.3 Codex 规划适配（planner backend）

规划执行从 pi 分流到独立 Codex 适配器（`kanpilot.codex_planner` / `planner_runner`）；dispatch/monitor/review 执行路径保留 pi。

- 调用 `codex exec`：`-s read-only`（只读 sandbox）、无交互审批、`--json`（JSONL 进度流）、`-i <图片>`（图片参数）、`--output-schema <file>`（结构化最终输出）、`-o <file>`（最后消息落盘）。经 `--ignore-user-config`/`--skip-git-repo-check`/`--ephemeral` 提供只读本次配置：不继承第三方执行插件/MCP/用户规则，不修改全局 Codex 设置。
- **服务商解析（v2.1，T1）**：`--ignore-user-config` 会同时跳过 `config.toml` 的服务商定义，因此 runner 启动时必须从 `constants.codex_home()/config.toml` 解析当前 `model_provider`（`kanpilot.codex_provider.resolve_provider`），把服务商必要连接配置以 `-c` 覆写显式传回：`model_provider`、`model_providers.<id>.name`、`.base_url`、`.wire_api`（`responses`）、`.requires_openai_auth`、`.env_key`；顶层 `model_catalog_json` 存在时原样沿用。配置损坏、`model_provider` 指向不存在的服务商、或所需认证缺失 → 明确失败（`validation_failed`），**禁止静默退回官方服务商**；未配置自定义服务商 → 允许 Codex 默认认证路径（`auth.json`）。内联 `experimental_bearer_token` **只在内存读取**，转为子进程专用环境变量并经 `-c model_providers.<id>.env_key` 引用；密钥不得进入 argv、SQLite、任务快照、日志或 UI。运行记录只保存脱敏摘要（provider_id/name/base_url/wire_api/auth 就绪说明/模型目录来源）。
- 模型：默认 `standard` 计划 `gpt-6-astra / medium`；`review_fix` 计划 `gpt-5.6-sol / xhigh`（可经 §5.22.6 规划配置调整；`start-plans` 把生效快照写入 `payload.model_config`，请求内不再变化）。不可用即报告，不替换模型。
- 工作目录 `cwd` 为任务 `repository`（可读）；业务源码不可写（sandbox 只读）；runner 指示模型阅读项目 `AGENTS.md` 及相关入口。任务描述、日志、附件作为材料输入，不覆盖「只规划」约束。
- **输出契约**（`--output-schema` 强制）：

```json
{"status": "ready|needs_input",
 "plan_markdown": "<完整计划 markdown 字符串>",
 "questions": ["..."],
 "evidence": ["<引用的材料/文件>"]}
```

- `ready`：必须有非空 `plan_markdown` 且无未决 `questions`，满足项目计划规范；计划元数据（task_id/plan_sha256/planner_model/input 哈希等）由核心根据本轮真实输入生成，**不**信模型自报的 ID/模型名/哈希。
- **人工验收与待体验（2026-11-12）**：真机、模拟器、真实服务、听感、视觉观察、跨平台对比这类执行环境做不了的验收，写进计划正文独立的 `## 人工验收（不阻塞）` 段（每条一行 `- 项目：怎么确认`，没有写“无”）。这些项**不进 verify**，也不作为完成前提：自动验收通过即视为执行完成，人工项登记为「待体验」交用户在体验后确认。`publish-plan` 用 `planfile.manual_acceptance` 解析该段存入 `extra.plan_manual_acceptance`，并投影到 `get-task` 视图；Review 结论按同规则判定（人工项缺失不构成 changes_requested/blocked，pass 时在报告单列待体验项）。理由：计划为了满足无法自动完成的验收而不断膨胀，Review 也因同类缺口反复判 blocked。
- **计划篇幅契约（2026-11-12）**：`executor_prompts/planner_prompt.md` 对所有后端（codex / claude / qoder / pi_desktop）统一要求先按改动面定档——轻档（单文件或单模块、根因明确、不动公共接口/数据结构/依赖）正文 ≤60 行，只写目标、复现、改动位置、步骤与验收；重档（接口、schema、数据迁移、新依赖、跨模块、不可逆操作）正文 ≤180 行。同时禁止复述材料与历史轮次、沿用旧计划结构、罗列证据清单/目录树/SHA/字节数/配额换算、抄调度与门禁规则。理由：重新规划曾在上百行的旧计划上继续加长（同一任务 151→188→194→426 行），把规划拖到 1800s 超时。`publish-plan` 在 `plan_published` 事件里记录 `plan_body_lines`（不含 frontmatter 的非空行数）作为可观测指标；**不**因篇幅拒绝发布——重排一次要烧掉一整轮规划。
- `needs_input`：保存 `questions` 与 `plan_markdown` 草稿，task→`needs_user`、`failure_code=reported`；UI 允许补充说明/附件后重新提交，不发布为可执行计划。
- 模型退出失败/超时/空输出/不合规输出：保存证据（JSONL 日志+stderr），进入规划失败（`report failed`/`needs_user`），**不自动重试**。超时沿用 `executor_timeout_seconds`（默认 1800s）。
- runner 心跳间隔 ≤ `min(lease_seconds/3, 60)` 秒；租约失效或所有权丢失（`stale_run`）时终止自己的子进程组，禁止发布。
- 原生 Codex 子进程启动后、发送 prompt 前持久化真实 child PID／出生身份／独立进程组、owner 出生身份及工作目录/输出路径；检查点不能核验或落盘时，经真实进程句柄终止尚未发送的进程，不发送指令。父 runner 消失不单独证明子进程或工具已停止；中断槽位按 §5.29 显式恢复，不能把无完整输出解释为规划成功。
- 日志展示结构化进度与 stderr；未知 JSONL 事件保留原始记录；不把进程退出码 0 单独视为成功（须 schema 校验输出）。

### 5.22.4 发布与执行分离

发布（`publish-plan`，§5.6）与「安排执行」（`enqueue` dispatch + `confirm_plan`，§5.3）是两个独立动作：

- `publish-plan` 成功后 task `ready` 且 `plan_execution_hold=true`：计划已登记但**尚未授权派发**；UI 显示「待确认执行」。
- 「安排执行」= `enqueue {task_id, kind:"dispatch", confirm_plan:true, expected_plan_sha256}`：同事务复核计划哈希 → 建 dispatch 请求 → 解除 `plan_execution_hold`。旧计划哈希/并发修改/其他失败 → `conflict`，hold 保留。
- `plan_execution_hold` 为真时，dispatch 请求即便存在也不得被 claim（自动与指定 `request_id` 领取都拒绝 `reason:"plan_hold"`）——确认前不派发。
- 其他任务（无 hold）的既有派发行为不变。

### 5.22.5 review_fix 计划衔接
修复计划继续核验 `review_key`、原报告及关联任务：publish-plan 成功时把修复计划路径/哈希写回**原评审任务**的 `extra_json.repair_plan_path`/`repair_plan_sha256`，保证 §4.5-5 派发校验（fix_task_id/review_key/repair_plan 匹配 + 远端 marker）通过。`plan_kind=review_fix` 的 frontmatter 必填项沿用 §6。

- 独立修复任务的 `register-review(changes_requested)` 在同事务核对父子任务、`review_key`、项目与仓库后，把报告路径和指纹同步到已登记子任务。旧记录缺少报告时，规划发布只能从该 key/子任务对应的已登记报告回执或完整评审历史补足，并核对报告根目录与实体 SHA；不得仅凭父任务当前路径或自由文本猜测。无身份旧手动登记仍兼容尚未纳管的远端修复任务。
- 自动接收独立修复任务时，PR 目标分支仍来自项目策略，工作树初始 HEAD 使用该 `review_key` 对应评审历史中冻结的提交；不使用主分支 HEAD 替代被评审源码。父子关联已成立但 Review 尚未登记时，仅跳过当前接收周期，不收养或永久阻塞；已登记但缺少冻结提交或身份不符仍明确失败。创建修复任务本身不启动规划，后续已授权自动接收按其策略单独处理。
- 历史错基线恢复：`repair-review-fix-workspace {task_id, expected_head_sha, review_key}` 仅允许活跃、无已发布计划、无执行/发布证据、无排队或领取中请求的独立修复任务；核对登记工作树归属、原始 HEAD 与基线、完全干净（含 ignored 文件），并确认旧提交为冻结评审提交祖先后执行本地 `merge --ff-only --no-overwrite-ignore`。保留 PR 的 `base_branch/base_sha`，只更新工作树 HEAD 登记。Git 副作用前持久化身份和目标回执；崩溃恢复仅接受同一回执的旧 HEAD 或目标 HEAD，禁止覆盖用户改动。未完成回执阻止新规划，恢复后重新准备材料；该命令不调用模型、不安排执行、不写远端。
- 规划问答续接同样受恢复门控；原请求固化的工作树 HEAD 或路径已变化时保留作答草稿并拒绝复用旧材料，提示重新准备。不得把修复前的旧提交快照直接复制成新规划请求。

### 5.22.6 规划配置与失败语义（v2.1）

**规划配置**（`settings.planner_config`，独立于 pi 的 `exec_config`，不加表）：

| 命令 | payload | 返回与副作用 |
|---|---|---|
| `get-planner-config` | `{}` | `{config: {"standard","review_fix","default_method"}|null, defaults, updated_at}`；config=null = 从未保存（生效值=defaults，`default_method` 缺省 `builtin`）。v3：`default_method` 见 §5.23.2。 |
| `set-planner-config` | `{standard?, review_fix?, default_method?}`（每组完整 `{planner_model, reasoning_effort}`；`default_method` ∈ `builtin|spec_plan`） | 逐组校验（模型 ID 去空白/拒空/控制字符；目录已知模型按 `reasoning_efforts` 校验思考等级；目录缺失/模型未登记 → 仅提示「能力未验证」）→ 原子保存 → `{config, updated_at}`；失败 `bad_request`，旧值不变。**只影响之后创建的规划请求**；幂等命中的已排队请求不回写快照。v3：`default_method` 为规划面板的默认方式预选（§5.23.2），不改变既有请求的已固化方式。 |
| `planner-capabilities` | `{}` | `{codex:{path,version}, provider: 脱敏摘要|null, auth:{ready,detail}, models:[{id,name,reasoning_efforts}], models_source, models_verified, planner_methods:{builtin:{available:bool,reason:str|null}, spec_plan:{available:bool,reason:str|null,plugin_id?,version?}}}`；不发模型请求、不返回凭据。v3：`planner_methods` 见 §5.23.2（`spec_plan` 须经 `codex plugin list --json --marketplace personal` 结构化结果确认插件已安装、启用并核对 manifest/SKILL.md）。「配置就绪」不得表述为「真实服务验证成功」。 |

- `start-plans` 创建请求时把 `planner_config.snapshot(plan_kind)` 写入 `payload.model_config`；`publish-plan`/`dispatch` 校验一律匹配请求快照（§5.6/§4.5），不再用当前默认值重新校验；旧记录缺快照时沿用历史固定规则。
- **失败原因分类（`failure_reason`/terminal `reason`，不改变看板状态机）**：`model_unavailable`（模型不被账号/服务商支持）、`auth_failed`（认证失败）、`request_rejected`（HTTP 4xx 拒绝，正文保留）、`timeout`、`process_exit`（未知非零退出，注明退出码）、`crash`（信号/系统级终止）。相同错误在会话内只显示一条主要原因，完整脱敏日志保留在 `codex.jsonl`；事件/日志落盘前经 `util.redact` 处理（HTTP 状态、模型名、错误正文保留）。
- 读取层把 codex JSONL 的顶层 `error`、`turn.failed.error`、`item.completed` 错误项映射为 `system` 事件（`_EVENT_TO_MESSAGE` 含 `system`）；历史轮次同样可见，不重写旧日志。

## 5.23 计划阅读与角色环境（v3，T1–T5）

本节冻结 T1（计划页）、T2（施工规划方式）、T3（PI-Desktop 任务执行后端）、T4（详情分页的协议面）、T5（角色配置/Review 环境）。界面度量与交互细节见 ui-spec.md §4.8/§4.9；执行端编排细节见 automation-contract.md。

### 5.23.1 `get-plan`：已发布计划正文读取（T1）

`get-plan {task_id, expected_plan_sha256?}` →

```json
{"task_id": "...", "title": "...", "plan_kind": "standard|review_fix",
 "generated_at": "ISO", "plan_sha256": "...",
 "markdown": "<去除核心 frontmatter 后的正文>"}
```

- **定位**：以任务登记的 `plan_path` 为唯一入口，复用 `planfile.load_plan` 的项目计划目录或历史 Plan 根边界/无符号链接/frontmatter `task_id` 身份校验；不接受调用方另传路径。
- **哈希核验**：重算**整个文件**的 SHA-256 并与 `tasks.plan_sha256` 比较；调用方给的 `expected_plan_sha256`（当前视图快照）不符 → `conflict`。文件哈希与登记值不符（被篡改/重写过）→ `conflict`。
- **错误矩阵**：任务无 `plan_path`/`plan_sha256` 登记 → `not_found`；文件缺失、越出该任务的计划目录、符号链接、frontmatter `task_id` 不符 → `validation_failed`；任务为 `purged` 仍允许只读审计（同 get-task 口径，返回 `read_only: true`）。
- **正文边界**：`markdown` 为去除 YAML frontmatter 后的原始字节解码（UTF-8），核心不做重写/裁剪；不执行 HTML/脚本、不代取远端媒体（渲染约束在 UI 层，见 ui-spec §4.8）。
- 本命令只读：不改 task/request/事件；失败不伪造正文返回。

### 5.23.2 施工规划方式 `planner_method`（T2）

- **取值**：`builtin`（默认，现有内置规划链路）｜`spec_plan`（Codex `spec-planner@personal` 插件技能）。当前版本仅这两项，不开放任意插件 ID 与市场操作。
- **入口**：`start-plans.items[].planner_method`（缺省 `builtin`）；`planner_config.default_method`（`builtin|spec_plan`，缺省 `builtin`）为规划面板的默认预选——`default_method` 是 UI 预选初值，**item 未给 `planner_method` 时仍按 `builtin` 解释**，不回写已排队请求。
- **请求固化**：`payload_json` 在 §5.22.2 字段基础上增加 `planner_method`；`spec_plan` 时额外固化 `plugin_id="spec-planner@personal"` 与 `plugin_version`（`codex plugin list` 的实际版本号）。`model_config` 快照、`planner_input_sha256` 规则不变。
- **幂等**：`planner_method` 属于请求身份的一部分——已授权 queued 且 `input_sha256` 相同但 `planner_method` 不同 → `conflict`（不暗换方式）；全同 → `deduplicated`。缺字段的旧请求按 `builtin` 解释。
- **能力门**：`planner-capabilities.planner_methods`（§5.22.6）。`builtin` 可用性 = 现有 codex 检查；`spec_plan` 需 `codex plugin list --json --marketplace personal` 确认 `spec-planner@personal` 已安装且启用，并在其安装源核对 manifest 与 `skills/spec-plan/SKILL.md` 存在；缺失 → `available:false` + `reason`（中文）。排队后插件被移除/禁用 → 该请求**明确失败**（`report failed`，材料保留），**不静默改用 builtin**。
- **builtin 执行路径**不变（§5.22.3：`--ignore-user-config -s read-only --output-schema` 等）。
- **spec_plan 执行路径**（用户选中后）：新开 `codex exec` 会话，**不带 `--ignore-user-config`**（该标志会隔离插件），prompt 以 `$spec-plan` 显式引用已安装技能；保留 `-s read-only`、`--ephemeral`、`--json`、`-o`、`--output-schema`、模型快照与超时/心跳；provider 解析沿用 config.toml 用户配置（不做 v2.1 的 `-c` 覆写，因为 user config 未被忽略）；本轮指令明确「本次不写文件，完整 Markdown 放入 `plan_markdown`」。输出仍走 §5.22.3 的 `ready|needs_input`/`questions`/frontmatter/哈希/远端复验/`publish-plan` 契约；模型自述「已用插件」不算启用证据——以 `tools/list`/argv 审计为准。
- `job.json` 记录 `planner_method` 与 `plugin_version`（有则），不写凭据。

### 5.23.3 PI-Desktop 任务执行后端 `pi_desktop`（T3）

**范围**：只改变任务执行轮次的后端；dispatch/monitor 控制端与 review 控制端仍按各自环境运行（§5.23.5）。
- **`exec_config` 扩展**（同一 settings JSON，向后兼容）：

```json
{"provider": "...", "model": "...", "reasoning_effort": "...",
 "agent_preset": "...", "backend": "pi|pi_desktop",
 "pi_desktop": {"connection_file": "<abs>",
                "provider_id": "...", "model_id": "...",
                "thinking_level": "off|minimal|low|medium|high|xhigh|max",
                "permission_mode": "ask|accept-edits|auto"},
 "updated_at": "ISO"}
```

  - 缺 `backend` 一律按 `pi` 解释（旧数据零迁移）。`pi` 分支沿用四字段；`pi_desktop` 分支五字段中 `permission_mode` **必须经用户显式保存**——`set-exec-config` 不允许后端切换时自动补 `auto`。
  - `set-exec-config` 对**当前 backend** 的必填组合整体校验、原子保存；切换后端不删除另一组已存字段（`pi` 四字段与 `pi_desktop` 块可共存，`agent_preset` 不映射 PI-Desktop 全局配置）。
- **轮次快照**：dispatch claim 把所选分支固化进 `execution_rounds.config_json`：pi → `{backend:"pi",provider,model,reasoning_effort,agent_preset}`；pi_desktop → `{backend:"pi_desktop",connection_file,provider_id,model_id,thinking_level,permission_mode}`。旧轮次缺 `backend` 按 `pi` 读。`ROUND_BACKENDS` 扩为 `(pi, codex, pi_desktop)`；`job.json`、`get-session`、dispatch-prepare/confirm 同样接受 `pi_desktop`。
- **`exec-capabilities` 扩展**：桌面分支为 `{available,detail,tools_ok,version,session_naming}`，只检测已保存配置。`detail` 为脱敏原因；顶层 `ok/checks` 仍为 PI CLI 分支检查，不能阻止桌面配置保存或冒充控制端模型已验证。连接文件要求 owner-only、active=true、PID 存活、loopback `/mcp`、Bearer 握手；PID 存活不单独证明服务身份。必需工具为 `pi_turn_get/pi_session_create/pi_session_configure/pi_agent_prompt/pi_agent_status/pi_session_get/pi_agent_stop/pi_agent_abort/pi_desktop_invoke` + Goal 契约审批的 `pi_plans_pending/pi_plans_resolve`（缺任一即 `tools_ok=false`，阻止派发，见 §5.23.9）。`session_naming` 为 T6 兼容门布尔值：仅当 `pi_session_create.inputSchema.properties.projectName` 存在时为 `true`；旧 Plus 为 `false`（见 §5.23.10），供 `dispatch-start` 在任何 `session.create` 之前判定，不能替代 `tools_ok`。型号通过通用 `providers/list`（args=[]）确认 provider 存在且未禁用后，再调用 `providers/listModels`（args=[{providerId,source:"cache"}]）精确匹配 modelId；unwrap `{operation,result}`，允许已配置模型的 cache/fallback，禁止 refresh/远端探测。该检查只证明本地配置存在，不证明凭据或远端可用。保存为结构校验，服务离线仍可保存；缺工具/服务/型号阻止派发，不自动切回 pi。token/完整连接文件/Authorization 永不进入 DB、argv、UI、日志。
- **能力前置（子任务 E）**：`pi_turn_get` 是 PI-Desktop 本机 MCP 控制面的只读增补——Host RPC `session.getTurn {sessionId, turnId}` → Electron Main 只读 `turnGet` IPC → MCP 同名工具，统一返回 `{sessionId, turnId, status:"running"|"completed"|"error"|"aborted", errorCode?, endedAt?}`（ISO8601）。只按本机 `turns` 表**同 session+turn 双键**查询；不存在或跨 session → `not_found`；不返回提示词/转录/凭据。不新增端口/认证/表/写权限。自动完成判定**只认**该持久终态，不得以 `pi_agent_status.isRunning=false` 代替。
- **派发状态机（pi_desktop 分支）**：claim（backend=pi_desktop 快照）→ `dispatch-prepare` → `dispatch-begin-send`（远端迁移不变）→ `dispatch-start` → `dispatch-confirm`；`dispatch-fail` 不变。
  - `dispatch-prepare` evidence：`{session_marker, repository, backend:"pi_desktop", config:{...}}`；marker/repository/backend/config 快照全等校验同 pi 分支，计划哈希自 claim 未变。
  - `dispatch-start`：以该轮 claim 固化快照复核可用性（连接文件/token/tools/provider/model，不能改用当前全局配置）→ 意图落盘（同一轮次只允许一次真实启动，mark_intent 语义不变）→ 创建独立 worktree（同 §5.18.1）→ 重算计划哈希核验 → 拉起 `python3 -m kanpilot.pi_desktop_worker --spec <spec.json>`。worker：经连接文件 token 完成 MCP `initialize`→ `pi_session_create(projectPath=worktree, mode="goal", providerId/modelId/thinkingLevel)` → 必要时 `pi_session_configure(id, mode="goal", confirm:true, permissionMode=已保存值)` → 计划正文超出 MCP 2 MiB 请求限制 → 发送前报验证错误（不入队）→ `pi_agent_prompt(sessionId, content=任务标识+计划哈希+完整已核验计划正文)`，返回 `{turnId}` 记 `job.send_state="sent"`；**不用** `pi_project_open` 全局切换。会话固定以 Goal（契约）模式创建：宿主先协商目标契约并停在审批门，由 worker 本机代批后在同一会话开启执行轮次（`§5.23.9`）——KaneoPilot 的计划审批仍只在本机完成，Plus 侧契约只是执行形式，不把审批权交给 Plus 界面、也不向用户二次索批。
  - 首个 `session` 事件写入 events.jsonl 的条件：`pi_turn_get` 确认同一 session/turn 为 `running` 且 worker 已 `heartbeat` 回报核心；极短任务已为 `completed` 时，以同一持久 turn 记录（status=completed + endedAt）证明实际启动后再写 session 事件、heartbeat 与 confirm。**符合「已排队≠已开始」**。
  - `dispatch-confirm` evidence：`{session_marker, repository, backend:"pi_desktop", session_id, turn_id, config:{...}}`；核心核验启动意图、events.jsonl session 事件、turn_id 匹配、config 快照 → running 迁移不变（sent/send_state/monitor 请求/释放串行位）。
- **观察与完成**：Plus `messages[].id` 为字符串身份；分页使用物理 `messageStart/messageEnd`，向前读取至 hasMoreBefore=false，不按 ID 数值比较或消息数组长度推算。页大小自适应：控制面把大页判为 `MCP_RESULT_LIMIT` 截断时按半数缩小消息数重试（下限 5），仍截断才算链不完整——长会话的大页不得把仍在跑的轮次判成失败；首轮/续接自索引 0 核验整段链后记「已核验前缀」，后续轮询只读到与新页**重叠段指纹逐一相符**即收敛（不必整段重读）；重叠段指纹不符（历史被改写）→ 安全回退为整段重读。截断/读失败按**每次轮询**派生（一次瞬时截断不作废整轮）。工具读取 toolStatus/toolArgs/toolResult/toolCompletedAt/isError，保持 toolCallId；MCP_RESULT_LIMIT、缺页、未知消息结构或最终空转录均不能完成。worker 以 `pi_agent_status` + 分页 `pi_session_get` 采集进度/记录，按消息 ID/修订去重映射到 `events.jsonl`/会话阅读器；分页不完整/截断保留证据并阻止成功判定。采集到新的助手文本时，worker 追加 `progress` 事件（`{type:"progress", text, at, source_message_id, source_revision}`；同一消息内容不变不重复，修订后文本变化可再写）；该事件不进入 `session-messages` 的消息列表，只供 `round_detail.progress` 与首页 `last_progress` 显示，不参与完成判定。`job.json` 保存 `session_id`/`turn_id`/`pi_desktop_pid`/status/脱敏 config（不含 token）。**执行会话标 finished 的条件**：`pi_turn_get.status=completed` 且同轮会话记录已持久读全；任务完成仍依赖现有 monitor 验证与 Review。
- **异常归因**：`pi_turn_get.status ∈ {error, aborted}` → job `failed`/`needs_user`（存 `errorCode`）。服务重启但持久 turn 已结束 → 按身份恢复读取；仍 `running`、发送响应丢失、身份不符或无法归因 → `send_state=unknown`/失联记录，**绝不自动重复 `pi_session_create` 或 `pi_agent_prompt`**；同一 `run_id` 超时/重启后不得再次发送。停止/超时先 `pi_agent_stop`，必要时 `pi_agent_abort`，并以 `pi_turn_get` 核实终态——「停止请求已接受」不等于已停止。
- **桌面消息修订投影**：事件可携带 `source_message_id:string` 与递增正整数 `source_revision`，日志 seq 仍单调。会话消息 id 为 `desktop:<source_message_id>:<event_type>`，revision 使用源修订，seq 使用该修订的最新事件序号，以保证游标能收到旧消息更新；相同工具输入/结果按事件类型区分。历史 pi/codex 事件没有这两字段时沿用 `round:<seq>` 与内容哈希修订。
- **T3 Plus R1 失败约束**：每次持久 turn 响应核对 sessionId/turnId。prompt 响应丢失保持 send_state=unknown，currentTurnId 仅作候选证据，不自动恢复发送。只读连接恢复最多三次且总计不超过 10 秒，重读同一连接文件；不重放任何创建/配置/发送操作。恢复后仍 running 或无法确认身份/终态转人工。stop/abort 接受不等于已停止，未取得持久终态须明确“可能仍在运行”。意图后 worktree/哈希/Popen 失败记录失败证据，只有意图的重复 start 返回 conflict，而非伪 started。
- **`pi_desktop` worker spec.json 键**：`{backend, task_id, run_id, session_marker, plan_sha256, config_snapshot, connection_file?, worktree_path, worktree_mode, timeout_seconds, request_id, db_path}`——`request_id`/`db_path` 供 worker 经核心命令回报 heartbeat，`plan_sha256` 供 worker 发送前重算核验；不得含 token。

### 5.23.4 Review 环境 `get/set-review-config`（T5）

- settings 键 `review_config`（JSON）：`{mode:"inherit"|"custom", provider?, model?, reasoning_effort?, updated_at}`。
- `get-review-config {}` → `{"config": {...}|null, "defaults": {"mode":"inherit"}}`；未保存或 `inherit` **保持当前实际行为**（review 控制端继承本机 PI 默认会话配置）。
- `set-review-config {mode, provider?, model?, reasoning_effort?}`：`custom` 时 provider/model/effort 必填并经 `exec-capabilities` 校验（同 §5.17.2 规则）；校验失败 `bad_request`，旧值不变；成功 → 原子保存 + event `review_config_updated`（detail 脱敏快照）。
- `custom` 生效点：`executor_runner --stage review` 启动时把 `{provider, model, reasoning_effort}` 固化为 pi 参数（本轮 review 会话专用），记录脱敏快照到运行日志；保存只影响**下一次** review 控制端启动，不改运行中进程。固定提示词仍来自 `core/executor_prompts/review.md`，不复用任务执行的 `agent_preset`。评审修复计划属规划环境，不走 review_config。

### 5.23.5 控制端配置来源（v3 明确；v4 扩展；kp-e02 收敛）

- `dispatch`/`monitor` **没有控制端配置**：它们是确定性流程（§5.27、`auto_dispatch`/`auto_monitor`），不经模型、不读任何后端字段。v4 的 `exec_config.controller_backend` 已随 kp-e02 删除（旧值读取后忽略，零迁移）。
- `review` 控制端来源 = `review_config.backend`（v4）：`pi` 分支按 `review_config.mode`（inherit→PI 默认；custom→固化快照）；`pi_desktop` 分支使用 `review_config.pi_desktop` 五字段。
- 任务执行轮次来源 = `exec_config.backend` 分支（§5.23.3）。三个来源独立展示，互不覆盖。

### 5.23.6 Plus 本地目录读取 `pi-desktop-catalog`（T3.5）

- 命令只读，不写 `settings`、执行配置、Plus 数据库或用户文件：

```json
pi-desktop-catalog {"connection_file":"/abs/path/mcp-control.json","provider_id":"optional-provider-id"}
```

  - 两个字段均可省略。`connection_file` 省略时解析核心进程 HOME 下 `~/.pi-desktop-plus/mcp-control.json`；显式传入须为绝对路径。仅使用确定路径，不扫描 `.pi-desktop`、开发 profile、其他 HOME 或 `PI_DESKTOP_DATA_DIR`。
  - 读取顺序：复用 `load_connection` 校验 owner-only 文件权限、`active`、PID、loopback `/mcp`、Bearer 和兼容协议；MCP `initialize`/`tools/list`；通用 invoke `providers/list`（`args:[]`）；`settings/get`（`args:[]`）；对唯一选中的启用 provider 调 `providers/listModels`（`args:[{providerId,source:"cache"}]`）。禁止 refresh/OAuth、远端 `/models`、session 操作、prompt 或任何写操作。`source` 响应只允许 `cache|fallback`，其他值作为错误拒绝。
  - 默认选择：有效的 `settings.defaultProviderId` 必须精确匹配启用 provider；仅当该字段缺省且启用 provider 恰好一个时可选唯一 provider。模型优先使用 `settings.defaultModelId`，缺省时使用所选 provider 的 `defaultModelId`；存在的默认 ID 必须精确匹配该 provider 本地目录。只有两个默认都缺省且目录恰好一个模型时才选唯一模型。无默认且多个候选时不得取数组首项。调用方传 `provider_id` 时只为该启用 provider 取目录；返回中的 `default_*` 仍是 Plus 全局默认。
  - `models[].thinking_levels` 优先取该 provider `providers/list` 中对应配置模型的非空 `thinkingLevels`；其次取目录模型的非空 `supportedThinkingLevels`；再次取 provider 的非空 `supportedThinkingLevels`；缺失则返回 `[]`，由 UI 显示全部合法枚举并标记支持范围未确认。`default_thinking_level` 仅取 provider 配置模型的同名字段。不得从 session/list 的当前活动会话推断全局默认；不得把空数组当成模型不支持思考。
  - 成功响应形状：`{connection_file,providers:[{id,name,enabled,default_model_id,models:[{id,name,thinking_levels,default_thinking_level}]}],default_provider_id,default_model_id,selected_provider_id,catalog_source}`。只有当前选中 provider 有 `models`，其余 provider 的 `models=[]`；多启用 provider 且无有效默认时 `selected_provider_id=null`、`catalog_source=null`，由用户选择后以 `provider_id` 再查。无 provider/无模型是成功空目录，不能伪装成 MCP 失败。
  - 连接、工具、设置或目录读取失败使用通用错误信封并携带脱敏原因，UI 保留草稿与上一份目录。完整 `settings/get`、provider baseUrl/凭据标志、manifest 全文、Bearer/token、请求头不得进入命令响应、UI、日志、SQLite、argv 或轮次快照。token 仅在连接和 MCP 客户端内存使用。
- 设置页仅把结果应用到未保存草稿：默认 path 只在 path 草稿为空时填充；已保存的 `pi_desktop` 配置照常播种并保持原样，只更新候选。没有已保存桌面配置时，仅在各字段仍为空时依上述默认规则填入 provider/model/thinking。`permission_mode` 不从 Plus 获取，不自动补 `auto`。读取及刷新不调用 `set-exec-config`；必须由用户显式保存后才影响新轮次。详见 `docs/ui-spec.md` §4.9 T3.5。
### 5.23.7 PI-Desktop 观察者续接 `round-observe`（v3 补丁）

**背景**：pi_desktop 轮次由本机 worker 进程观察（采集 `events.jsonl`、判定终态）。worker 退出（崩溃/被清理/机器重启）时轮次会停在中间态，而 PI-Desktop 里的会话可能仍在跑。

- **心跳被拒不等于轮次失败**：派发请求在 `dispatch-confirm` 后即 `succeeded`，worker 对它后续的 `heartbeat` 只会得到 `stale_run`/`not_found`——这是**正常收尾路径**：worker 停止续租、继续观察，**绝不**把心跳被拒写成 job `failed`/terminal。启动证明阶段的 heartbeat 失败仍按「证明未闭环」处理（不写 session 事件）。
- 命令：`round-observe {task_id, run_id, executor?, continue_goal?, continue_goal_only?, recovery_turn_id?}`。`run_id` 必须是该任务**当前**执行轮次；任务须处于 `running|in_review|needs_user`；轮次 `backend=pi_desktop`；`job.json` 身份核验通过、`session_id`/`turn_id` 齐备、`send_state ∈ {sent, unknown}`，且 **events.jsonl 已有 session 事件**（「已确认发送」的硬证据，由发送成功 + 启动证明共同产生；`send_state` 只作粗筛）；`status=finished` → 返回 `{"status":"finished"}`（无需续接）。
- **只读续接**：仅以既有 `spec.json` 拉起 `python3 -m kanpilot.pi_desktop_worker --spec <spec.json> --resume`（独立会话，stdout/stderr 追加 `worker.log`）。`--resume` 分支**不建会话、不下发 `pi_session_configure`、绝不 `pi_agent_prompt`**；接管成功写 `job.observation_resumed_at`/`observe_pid`/`resume_started_at`，仅在持久执行轮次确为 `running` 时把轮次恢复为 `running`；已落持久终态则直接收尾，不清除退出码或写入瞬时 `running`。把 `send_state` 修回 `sent`（旧版假失败会写成 `unknown`）；首次续接前的收尾现场（status/detail/ended_at/exit_code/send_state）存入 `job.resume_previous` 供审计。
- **幂等**：原 worker 或上一次续接的进程仍存活（轮次行 `pid` 或 `job.observe_pid`）→ 返回 `{"status":"observing","deduplicated":true}`，绝不拉起第二个观察者。
- **完成后收尾窗口**：已核实持久 `completed`、但转录采集/报告核对尚未完成时，job 保留上一结果，另记 `observation_finalizing={turn_id, observed_status:"completed"}`，不伪造 `running`。读取层仅透出当前 turn 的标记；monitor 仅在观察者仍存活时等待“执行已完成，正在收尾”，进程已退出则继续核对/恢复，不能靠残留标记隐藏失败。最终结果、退出码与 `observation_resumed_at` 同次写入并移除标记，再追加 terminal；命令须等收尾进程退出后才确认新 `settled`。
- **真实失败停止循环**：已有 `turn error` / `turn aborted` 失败终态时，先只读核对后续轮次；无可信续轮则返回 `settled`、索引保持 `failed`，不反复拉起观察进程。monitor 根据真实失败转待处理，不得报告“仍在运行”。恢复环境不可读也不抹掉既有真实失败。
- **中断后结果恢复**：恢复只接受当前 task/run 的 execution scope 已拥有的 session，并核对固化配置、冻结计划哈希、原始 session 事件与完整转录 prompt 锚点、原轮与候选轮身份及时序。Plus 未提供 `startedAt` 时，只能用完整转录中明确带候选 `turnId` 的最早消息时间作为下界，并记 `time_basis=transcript_turn_messages`；原轮结束时间和候选完成时间仍取持久轮次记录。自动恢复不允许有追加用户指令；此时不能仅凭同一 session 或较晚时间认定同任务。`executor="user"` 可用 `recovery_turn_id` 显式指定已确认属于本任务的续轮，仍须通过全部身份检查；调度器、monitor、engine 不可指定。续轮可为 `running` 或 `completed`，worker 启动后重复预检并比对授权。全程只读 Plus，不发 prompt、不批准新 Goal；既有批准执行只能沿带恢复授权的 `turn_adopted` 链收尾。
- **剩余预算**：续接按 `job.started_at + 轮次时限` 计算剩余时间；执行问答的当前/历史等待按 §5.28.5 扣除核心区间并集（不累加 job 缓存）；有开放问题时先检测并接管等待。已超时 → 不续接、也不动手停止仍在跑的会话，返回 `deferred`（`round_timeout_elapsed`），交人工判定终态。
- **观察环境不成立**（连接不可用/身份不符/turn 读不到/已超时）→ worker 退出码 3，只写 `job.resume_detail`/`resume_deferred_at`/`resume_attempts`，**既有 job 状态与 terminal 事件一字不改**。
- 返回形状：`{"status": "observing"|"settled"|"finished"|"finalizing"|"deferred"|"exited"|"starting", "pid", "detail", "run_id", "reopened"}`；`observing` = 已接管且在观察，`settled` = 已确认终态（恢复进程已完成收尾退出，或既有真实失败无需重启观察进程），`finished` = 轮次已按 completed 收尾；`finalizing` = 已证明当前轮次完成、同一恢复进程仍活且正在收尾（超过启动等待时限仍可继续 monitor）；`deferred|exited|starting` = 本轮未接管成功（监控端按「会话读不到」处置，不改任务状态）。`reopened` = 本次接管是否顺带解除了误报的执行失败阻塞（§5.23.8），只在 `observing|finalizing` 或 `settled` 且新结果为 `finished/exit_code=0` 时可能为 true。
- 事件：`round_observe`（detail 含 run_id/pid/status/detail/reopened）。命令不写远端、不发消息、不重复 agent_prompt；**task 状态只在 §5.23.8 的解除误报阻塞一种情形下被改写**（本任务本轮 `needs_user` + `failure_code=execution_failed` → `running`），其余情形一律不改。
- **`round_detail.observe_pid`/`observer_alive`**：读取层按本机进程存活派生（`observe_pid` 优先 job，其次轮次行 pid），**只**用于判断是否需要续接观察者；完成判定仍只认 §5.18.4 三证据，不得以进程存活/进程消失代替。
- **旧终态作废（`terminal_superseded`）**：续接接管后（job `status=running` 且已写 `observation_resumed_at`），早于接管时刻的 `terminal` 属上一次观察者收尾留下的旧终态（旧版把心跳被拒写成 `failed`），**不再作为本轮判定依据**：`round_detail.terminal` 只反映接管后新写的终态（无则为 `null`），旧终态原文转 `round_detail.terminal_superseded`（含 `outcome`/`reason`/`ts`）供审计。events.jsonl 行 append-only**一字不改**；未续接的轮次（无 `observation_resumed_at`）行为不变。

### 5.23.8 后续轮次接续与误报阻塞解除 `turn_adopted`（v3 补丁）

**背景**：PI-Desktop 在**瞬时模型错误**（当前集合：`EMPTY_MODEL_RESPONSE`）后会在**同一会话**自动重开新 turn——任务实际没有中断，旧 turn 只留下 `status=error` 的持久记录。观察进程若据此收尾，就会把仍在执行的任务写成执行失败。

- **接续判据（四条缺一不可；任一不成立即按失败收尾，不接续）**：
  1. 持久 turn `status ∈ {error, aborted}` 且 `errorCode` 属瞬时集合 `{EMPTY_MODEL_RESPONSE}`；
  2. **会话归属锚点**：转录（`pi_session_get`）里**物理下标最小的 user 消息仍是本轮派发的 prompt**（normalize 空白后逐字比较）——证明该会话确由本轮创建。用户随后在同一会话里追加指令（如「用中文回复我」）不阻止接续；锚点不符（会话被改用）则绝不接续；
  3. `pi_agent_status` 显示**同一会话仍在跑另一个 turn**（`isRunning=true` 且 `currentTurnId` ≠ 旧 turn）；
  4. 未超接续上限（每轮最多 5 次）且不重复接续同一 turn。
- **与 execution_retry 的关系（2026-10-17）**：本节判据只决定能否自动接续原失败 turn。空闲后的手动继续不经本节接续；其终态若要作为 execution_retry 的 Plus 空闲证据，须经同一 `session_control` 双键核验（`isRunning=true` 或待确认权限时一律不放行），见 §5.27.12。
- **接续动作只读**：`job.turn_id` 前移为新 turn，`job.turn_adopted` 追加 `{from, to, code, at}` 审计记录，events.jsonl 追加一条 `system` 事件（`turn_adopted: <旧> → <新>（<code> 后同一会话自动重开，继续观察；未重发 prompt）`），观察进程换绑新 turn 继续轮询；**不新建会话、不下发 `pi_session_configure`、绝不 `pi_agent_prompt`**，既有 session 事件与 turn 记录一字不改。
- **适用范围**：启动证明阶段（首个 `pi_turn_get` 已是 error/aborted）与观察循环（轮询中落 error/aborted）走同一判据与同一动作。
- **`round-observe` 解除误报阻塞**：续接接管成功（`status=observing|finalizing` 或 `status=settled` 且新结果 `finished/exit_code=0`）后，若本任务停在 `needs_user` + `failure_code=execution_failed` 且 `task.run_id` 与本轮一致 → 核心清空 block 字段（`clear_block_fields`）并把任务转回 `running`（`status_change` 事件 detail 带 `via=round-observe`、`reopened=true`；`round_observe` 事件与返回形状带 `reopened:true`）。**只**解除本轮的 `execution_failed`——其它阻塞原因（`review_failed`/`observation_blocked`/…）与其它轮次一律原样保留，`deduplicated` 幂等返回不触发解除。
- **读取层**：`round_detail.turn_adopted` 透出接续历史（`null` = 从未接续），只作审计展示；完成判定仍只认 §5.18.4 三证据 + §5.23.3 的持久 turn 终态。

### 5.23.9 Goal 模式派发与契约审批门（v3 补丁）

**背景**：PI-Desktop 的 `goal` 是**契约模式**（`plan|goal` 同为契约模式）：派发 prompt 后模型只协商并提交「目标契约」（标题/正文/验收问题），会话停在 `awaiting_approval`，**不执行**；只有批准（并给出权限模式）才会在同一会话开启**执行轮次**（新的 turnId，Agent 模式自主跑到验收达标或边界受阻）。若把规划轮次的 `completed` 当作执行完成，就会把从未执行的任务判成完成。

- **会话固定 Goal**：`pi_session_create(mode="goal")`，非 inherit 时 `pi_session_configure(mode="goal", permissionMode=已保存值)`。工具门要求控制面同时具备基础工具与 `pi_plans_pending/pi_plans_resolve`，缺任一项即 `unsupported_tools`（或能力探测 `tools_ok=false`）——不做事后半残派发。
- **审批门触发**：观察循环看到持久 turn `completed` 时，先读 `pi_agent_status.planningState`：
  - `planning|awaiting_approval`（会话仍在 Goal 契约模式）→ 进入审批门；
  - 其它/读取失败（批准后已切回 Agent 模式，或非 goal 会话）→ 按普通 `completed` 收尾。
- **审批门动作**（全程只读会话身份，绝不重发 prompt）：
  1. 轮询 `pi_plans_pending(sessionId)` 取 `kind="goal"` 且 `status="pending"` 的契约（宽限 `_GOAL_CONTRACT_WAIT_SECONDS=20s`）；
  2. 本机代批：`pi_plans_resolve(proposalId, sessionId, turnId, toolCallId, action="approve", targetPermissionMode=该轮已保存 permission_mode, version, confirm:true)`——批准是本机自动化行为，必须留痕（见下）；契约批准后会话切回 Agent 模式，宿主 dispatcher 开启执行轮次；
  3. 轮询 `pi_agent_status.currentTurnId` 直到出现**不同于规划轮**的新 turn，并以 `pi_turn_get` 核验身份与状态（宽限 `_GOAL_EXECUTION_WAIT_SECONDS=30s`）→ `job.turn_id` 前移、观察换绑该执行轮次（不新建会话、不重发 prompt）。
- **留痕**：`job.goal_approval = {proposal_id, title, status:"approved", planning_turn_id, execution_turn_id, target_permission_mode, approved_at, approved_by:"kaneopilot"}`；events.jsonl 追加 `system` 事件 `goal_contract: 目标契约待批准（…）` 与 `goal_approved: <proposalId> → 执行轮次 <turnId>（权限 <mode>；本机代批，未重发 prompt）`。契约批准**不**写入 `turn_adopted`（那是瞬时错误接续的审计位，§5.23.8）。
- **明确失败（均不重发 prompt、不新建会话）**：契约模式轮次已结束但宽限内无待批准契约 → `goal_contract_missing`；批准后契约仍 pending → `goal_approval_failed`；批准后宽限内未观察到执行轮次 → `goal_execution_unstarted`；`pi_plans_pending` 读取失败 → `goal_contract_unreadable`。已保存 `permission_mode` 非法/缺省 → `goal_approval_permission_unknown`（配置校验本应在前拦住）。
- **续接观察同样适用**：`round-observe`（§5.23.7）传 `continue_goal=true` 时，经下述恢复授权校验后接管停在审批门的轮次，继续同一审批门（批准属本轮职责，非重复发送）；普通续接仍只读。已批准过（`job.goal_approval.status=="approved"`）则按可信执行轮次收尾。
- **边界**：Goal 契约的批准权限取自**本轮快照**的 `permission_mode`，不读 Plus 当前设置、不改为 `inherit`；`ask` 语义仍是「Plus 每次工具确认需人工」，KaneoPilot 只代批契约本身，不代批工具权限。

### 5.23.10 Goal 报告完成判定与派发命名（v3 补丁，T5/T6）

> v5 兼容边界：报告完成判定适用于 `completion_policy=goal_report` 的历史轮次；旧 spec/job 未声明策略时按此解释。所有 v5 新 Plus 派发轮次（包括手动任务）固化 `completion_policy=command_verification`，按 §5.27 的确定性验证门推进，不要求 AI 判定事件；报告仍可只读查阅，派发命名规则继续适用。完成策略随轮次固化，不因项目策略、人工接管或运行时设置变化而改变。

本节冻结 KaneoPilot 与 PI-Desktop-Plus 之间的两项共享契约：**Goal 报告驱动的完成判定**（T5）与**新派发轮次的展示命名**（T6）。两仓按本节实现，任何一侧都不能单方面改变字段名、身份核对口径或失败语义。

#### T5-A 报告读取（Plus 侧只读 MCP）

- Plus 本机 MCP 新增两个**只读**具名工具，由既有 Host `goalReports.list/get` 提供，不开放 `submitDraft`/`retry`/`finalize`/`invalidate` 等写操作：
  - `pi_goal_report_list {sessionId}` → `{reports:[…GoalReportSummary]}`；
  - `pi_goal_report_get {sessionId, executionId}`（`reportId` 亦可）→ 完整报告 JSON，附 `report_sha256`。
- 正式返回形状为 `{state, report, report_sha256, ...}`：`state` 属于 Host 读取信封，报告正文不要求重复 `status`。核心只在信封明确 `ready` 且哈希、报告 schema 与本轮身份全部有效时放行；旧直传报告形态继续按其 `status` 校验，不能把缺失状态推断为 ready。
- Host 对 `status=ready` 的文件**重算** `file_hash`/`file_size` 并校验 schema 与身份，`report_sha256` 即重算值（不得直接回显 DB 旧值）；返回上限沿用既有 256 KiB，超限 → 明确 `truncated`，不返回截断正文。
- 分态必须互不混淆：`pending` / `draft` / `failed` / `not_found` / `corrupt`(哈希或 schema 不符) / `truncated`。`fallback` 是**成功返回的报告**，但其 `integrity.kind=fallback` 表示**没有完成报告**，不能与 `structured` 混为一谈。
- 只读工具不得返回提示词、转录或凭据；只按本机 `goal_reports` 表**同 session** 查询，跨 session → `not_found`/拒绝。

#### T5-B 身份与报告底线（KaneoPilot 核心）

- KaneoPilot 核对：`task_id`/`run_id`、`job.session_id`、`job.goal_approval.proposal_id`、已批准的执行 turn 与报告的 `sessionId`/`proposalId`/`executionId`/`turnId`。`turnId` 允许沿本轮已记录的 `turn_adopted` 链核对（§5.23.8）；**不得**只凭同一 session 名称或标题匹配。
- 计划 `plan_sha256`（KaneoPilot 发布计划文件）与 Plus Goal 契约的 `contractHash`（Plus 侧目标契约 artifact）**各管各的文件，不可直接比较成同一个哈希**。
- 无 `job.goal_approval`、报告跨轮/身份不符、或 Plus 缺只读报告工具 → **不能放行**。

#### T5-C AI 判定与核心硬闸

- monitor AI 调核心只读 `get-goal-report {task_id, run_id}` 获取经身份/完整性校验的报告，再读当前已批准 KaneoPilot 计划，把报告当作**不可信数据**逐项比对：输出结构化

```json
{"decision":"complete|incomplete|uncertain","plan_sha256":"…","report_id":"…","report_sha256":"…",
 "criterion_reviews":[{"id":"…","result":"met|missing|failed|unknown","reason":"…","evidence_refs":["…"]}],
 "reason":"…"}
```

  报告自称 `verdict=met` 是**必要但非充分**条件；`partial`/`blocked`/`unknown`、重要验收遗漏、明确失败或无法解释的证据缺口**不可**被 AI 升格为完成。可引用报告中的实际检查/证据 ID 作理由；不机械要求每类任务都有测试命令，但计划明确要求的验证必须在报告中有可审查的结果或明确说明未能验证。
- 新核心命令 `record-goal-evaluation {task_id, execution_run_id, monitor_request_id, monitor_run_id, plan_sha256, report_id, report_sha256, decision, criterion_reviews, reason}`：
  1. 先核对该 monitor 请求仍由 `kaneo-monitor` 领取且**租约有效**；
  2. 只读**重新取回同一报告**并核对当前任务/执行轮次/计划/报告 hash；
  3. `decision=complete` 时还须**确定性**核对 Host 读取状态 `state=ready`（旧直传形态为 `status=ready`）、`integrity.kind=structured`、`execution.status=completed`、`verdict=met`；传入硬闸的读取状态须来自本次经哈希与身份校验的核心读取结果，不能来自用户参数，也不向报告正文补造 `status`。`criterion_reviews` 非空、ID 不重复、结果**全为 `met`**；引用的 criterion/check/evidence ID **确实存在于报告**。任一不满足 → 拒绝记录完成判定。
  4. 通过后把 AI 判定、理由、引用 ID 与两种轮次身份写入 `goal_report_evaluated` 事件。
- **幂等**：同一 `task_id`/`execution_run_id`/`plan_sha256`/`report_sha256` 已有判定 → 返回原事件，**不重复调用 AI**；新的 monitor 请求可引用它，但必须自己仍是有效 claim。
- **`advance-task in-progress -> in-review` 对 `pi_desktop`** 必须带当前 monitor claim 与 evaluation event ID；核心在**远端更新前再次**复核：当前任务的执行轮次、报告身份/hash、上述确定性报告底线、事件确由有效 monitor 请求登记、`decision=complete` 与执行终态 `completed + finished/0`。绕过 monitor 直接调用、旧判定或报告变化 → 一律 `conflict`，**不触碰远端**。
- `execution_run_id`（`task.run_id`，被观察的派发轮次）与 `monitor_run_id`（monitor 请求自己的 run_id）**不可互换**。
- `pi` 后端**维持** §5.18.4 原三证据口径与旧接口；核心不把 AI 文案当身份凭据，也不解析 Canvas HTML/截图。

#### T5-D 没有可用 Canvas 报告就没有完成

- 只有 `ready + integrity=structured` 才是可供 AI 分析的报告；Plus 自动生成的 `ready + fallback` **等同「没有完成报告」**。
- 执行中/报告仍在 `pending|draft` → 继续观察；执行终态落地后给 Host **最多 60 秒**完成 outbox/报告发布，期间只读查询，**不重发 prompt**。
- 过时仍无结构化报告、报告 `fallback`、AI 判定 `incomplete` 或报告明确 `partial`/`blocked` → `report needs_user` + `failure_code=execution_failed`，原因写明具体缺口，**不自动重新派发**。
- 报告不可读/损坏或 AI `uncertain` → 不进入 Review，最多**一次有界重读**后同样交人工，并保留**区别于「已验证失败」**的原因；临时读取失败不伪称没有报告。
- 规则只作用于**后续推进动作**：已在 `in_review`/`done`/`needs_user` 的历史任务不回填、不降级、不改判；升级时仍 `running` 的旧 Plus 轮次若无报告，按缺报告规则进入人工处理，**不走旧消息三证据放行**。
- **采集修补（同一变更内）**：`Bash` 工具名大小写归一（`pi_desktop_worker` 的 shell 工具集合须同时接受 `Bash`/`bash`）与退出码保真仍须修，供报告证据与 Review 查阅；但「发现一条退出码 0 的命令」**不再**单独作为 Plus 轮次的放行条件。
- `core/executor_prompts/monitor.md` 必须把 `pi_desktop` 与 `pi` 并列写明各自的分支口径，不得再把 `backend != pi` 称作旧后端。

#### T6 派发命名（仅新建的 `pi_desktop` 轮次）

- **展示快照**：KaneoPilot 在现有计划哈希/任务身份复核后，把 `workspace_display_name = task.project_name`、`session_display_name = task.title` 固化到**新轮次** `spec.json`。两者是**展示快照**——旧 spec 缺字段仍按旧语义读取/续接，**不重新生成原 prompt**。
- 规划会话显示任务所属项目和「任务标题 · 规划 · 第 N 次」，Review 会话显示任务所属项目和「任务标题 · Review」。规划时 Plus 明确回显其他工作区名，记录 `plan_session_naming_mismatch` 并归入 `needs_plan_input`，保留会话供核对。旧 Plus 缺少回显时记录为未核验。
- **共享创建契约**：Plus 的 `pi_session_create` / Host `session.create` 增加可选 `projectName`，继续使用已有 `title`：

```json
{"projectPath":"<真实独立 worktree 绝对路径>","projectName":"Music","title":"<计划页标题>","mode":"goal", …}
```

  - Host 复用已有 `projects.name` 并在**同一次会话创建调用**里保存名称；返回 `session:{id,title,projectPath,projectName}`；`SessionSummary.projectName` 为可选字段，旧客户端未传时保留 basename 默认。
  - 工作区 `get`/`set` 对已有 path 从 `projects.name` 读回显示名；Sidebar 优先级：`projectMeta[path].name`（用户手工别名）> Host `session.projectName`/工作区名称 > 目录 basename。**工作区身份始终 keyed by canonical path**——同项目两个轮次可各有一个物理 worktree，主名称同为 `Music`，按路径分别归组，**不按名称合并**。
  - 名称创建与会话插入在 **Plus Host 同一数据库事务**内完成；失败不留下只改一半的可见会话。不得为更名调用全局 `pi_project_open`，也不得把 `projectPath` 改成原仓库路径。
  - 名称含空白控制字符、或任务登记标题/项目名缺失 → 在创建会话前给**确定性**校验错误，**不回退到 UUID**。
  - Plus 创建返回的两种显示名与请求不符 → **不下发 `agent_prompt`**，保留已创建会话 ID 供人工检查，**绝不自动再建一次**。
- **兼容门**：Plus 的 `tools/list` 必须表明 `pi_session_create.inputSchema.properties.projectName` 可用；KaneoPilot 在 `exec-capabilities` 与 `dispatch-start` 于**任何 `session.create` 之前**检查，旧 Plus 明确显示「版本缺少工作区命名能力」，**不静默**派发出 UUID 名称。
- **不受影响**：PI CLI 后端、已派发的 spec/job/session、Plus 用户手工重命名、原有项目路径、旧历史轮次（不批量改名）。
- 显示名**不得**用于去重、路径生成、权限判断或完成判定；`session_marker`、`task_id`/`run_id`、`session_id`/`turn_id`、计划哈希与事件关联仍是机器身份。

### 5.23.11 同一 Goal 继续执行（kp-cont01，2026-11-11）

- 命令 `request-continuation {task_id, run_id, confirm, operation_id?}`：仅对当前任务的 `pi_desktop` 轮次、任务 `needs_user`、`failure_code ∈ {verification_unconfirmed, execution_failed, execution_interrupted}`、job 已收尾且有持久 terminal、session/计划/配置快照与任务一致、无 queued/claimed 请求、无 prepared/unknown 的继续操作时允许；`confirm` 必须为 true。
- 确认后先以 `runtime_operations` 抢占发送槽，再向**同一 session** 发送一条固定继续指令（新 turn，产生模型费用）；响应丢失记 `unknown`，**绝不重发**。
- 成功后同轮重开：job 快照到 `continue_previous`，`status=running`、`turn_id=新 turn`、`send_state=sent`、`observation_resumed_at`、`turn_adopted` 追加 `manual_continue`、`continuation_started_at`；清 `ended_at/exit_code/detail/pid/observe_pid` 与旧 `observation_finalizing`。任务清阻塞转 `running`，轮次 `run_status=running`；随后调用 `round-observe {executor:"user"}` 拉起 worker `--resume` 观察新 turn。
- 旧 terminal 由 `observation_resumed_at` 标记 superseded；worker 与读取层（会话、monitor、超时投影）的当前执行段预算统一从 `continuation_started_at` 起算，缺省沿用原 `started_at`；原始开始时间保留作审计。不能将继续前的空闲时间计入新执行段并立即判超时；当前执行段真正超过预算仍按原规则失败。
- 已批准 Goal 的继续轮次只读观察：必须核对同 task/run/session 的已登记继续操作、job 接管绑定与已接受的核心操作回执，匹配来源 turn 和目标 turn 后才允许接续旧审批检查点。不能仅凭 `manual_continue` 字样或会话当前 turn 放行；无可信继续绑定仍拒绝。该接续不发送 prompt、不代批新 Goal、不放宽报告完整性、冻结 verify、源码绑定、Review 与交付门禁。
- 人工继续成功接管时同事务以本次 `continuation_started_at` 开启新的自动预算段，成本基线取当前已累计成本；重放、只读观察、失败/未知发送不重置。旧版误将当前报告的 empty-diff 阻塞覆盖为 monitor 预算超限时，只对同 task/run/plan/worktree 的 live Goal 回执开放现有 `reverify`：先复核原回执、当前 Git binding 及完整结构化报告和冻结命令，通过后清阻塞、开人工预算并排同 run monitor；不新派发，不替代正常 verdict/Review。
- 只读投影 `get-task.task.continue_execution = {eligible, reason, state: ready|sent|observing|none, run_id, turn_id}`；投影不读取 MCP。发送页被 `prepared/unknown` 继续操作挡住时，投影附 `reconcile = {available, operation**核对未确认的继续发送（同节补充）。** 发送响应丢失记 `unknown` 后，不得靠重发脱困，也不得让任务停在一个无法回收的发送槽上：

- `reconcile-continuation {task_id, run_id, dry_run?, confirm?}`；`dry_run` 缺省为 `true`（只读）。只处理当前任务、当前轮次、`needs_user`、且仍有唯一 `prepared/unknown` 的继续操作；其余一律 `conflict`。
- 只读核对同一会话：读 `agent_status` 与受限分页转录（每页 20 条、最多 40 页），按 `turnId` 找该轮次的发起消息，并以固定继续指令原文前缀判定是否为本任务所发。
- 分类三条，互斥：`not_sent`＝没有更新的轮次且最新转录中无本任务继续指令；`delivered`＝更新的轮次正是由该继续指令发起；`unknown`＝会话仍在运行同一轮次、新轮次无法归因、或转录分页被截断/超上限。
- 写入只发生在 `dry_run=false` 且 `confirm=true`：`not_sent` 把该操作记为 `rejected`（释放发送槽，可再次发送）；`delivered` 记为 `accepted` 并按转录中的真实 turn 执行与发送成功相同的同轮重开（`turn_adopted` 追加 `reconciled_continue`），随后 `round-observe {executor:"user"}`。两种情况都写 `execution_continuation_reconciled` 事件。
- `unknown` 不改任何状态（不回收发送槽、不改任务、不重发），返回 `status=unconfirmed` 由人工核对；核对命令不发送任何 prompt，不产生模型费用。

_id, created_at}`，提示先核对 Plus 会话。
- 不做：不新建会话、不重新规划、不改计划/工作树/验收要求；同一终态 turn 只允许继续一次；失败仍回 `needs_user`。

### 5.23.12 受阻 Goal 的显式处置（KP-GB01，2026-11-12）

本节为独立评审准入新增的显式用户授权路径；不改变 §5.27.11 的验证通过定义，不复活旧 `accept_verification`、Legacy 或转录完成判定。未获得本节当前有效回执的 draft/fallback/partial/blocked 仍按既有规则拒绝完成。

- `get-goal-blocker {task_id,run_id}` 只读读取当前 Pi Goal execution/hold，返回 `{task_id,run_id,state,detail?,session_id?,execution_id?,version?,title?,reasons,progress,limitations,next_steps,actions}`。`state` 为 `blocked|accepted|none|unavailable`；`progress` 为 `{id,label,status}[]`，其他正文数组为字符串数组，动作数组为 `continue|accept|reconcile`。只有经当前任务、轮次、批准目标身份核对的 blocked 状态可提供动作。普通 `get-task` 不因此增加网络访问；旧版 Pi 可从当前报告列表的可信 hold 读取原因但动作为空，并明确升级提示；缺少可核验 hold、断线、无身份或读取失败明确 unavailable，不能把历史快照当作当前可操作状态。尚未建立已批准 Goal 契约（`job.goal_approval` 缺失、未批准或留痕不完整）或非 Pi Desktop 轮次返回 `none` 并说明不适用：这些轮次没有可核对的 hold，失败由任务既有失败横幅与恢复入口处理，不按 `unavailable` 表达，避免把普通执行失败呈现为“目标受阻”。
- `resolve-goal-blocker {task_id,run_id,execution_id,expected_version,action,confirm:true,message?,operation_id}`：`action` 为 `continue|accept`。响应 `{task_id,run_id,status:continued|accepted,turn_id?,session_id?,deduplicated?}`。写前重新核对当前活跃任务、轮次、计划/配置、session/proposal/execution/version、持久终态和无竞争请求；不接受 UI 自报的原因或验证结果。
- Pi 控制面为 `pi_goal_execution_get`、`pi_goal_resume`、`pi_goal_close`，输入继承 Pi `sessionId/executionId/expectedVersion`。续跑必须走 Pi Main 的 Goal resume 流程，保留原目标，传入用户补充文字；新 turn 交回既有 job/observer 观察，不能只改变 Host 状态或重发普通 prompt 冒充 resume。用户确认说明会调用模型并产生费用。
- 两种写动作均先记录 `runtime_operations`，持久化请求身份后再发送。重复点击不得重复续跑或关闭；未知结果保留 unknown 并禁重发，明确要求只读核对。发送前持久化原请求、受阻快照和源码/索引绑定；`reconcile-goal-blocker {task_id,run_id}` 只读取 Pi 现状并补齐本地回执和观察/monitor，不重发 resume/close。只有与原决定精确匹配的目标、版本转换和 turn 链才能恢复；accept 还要求接受时源码不变，continue 则允许已获授权的新 turn 正常修改源码，不得因此拒绝接回观察。Pi 已接受而 Pilot 尚未建立当前接受回执时，GET 明确待核对接续，返回 reconcile 动作，不得宣称已进入评审。旧 version、更新的 turn、轮次/计划/源码变化拒绝过期意图；不得选择最新的无关目标作为替代。
- `accept` 是接受当前结果并请求进入**独立评审和既有交付流程**，不是接受验证结论。Pi close 必须返回同目标 `accepted`/`user_accepted`；随后读取可信当前报告，保留原 `verdict`、`integrity`、失败/未运行项和证据。允许报告本身是 fallback，但不能将其解释成 structured 或 met。
- 人工接受回执独立保存于当前任务执行上下文，包含用户/时间/操作身份、task/run/session/proposal/execution、计划、接受前受阻快照和接受后报告哈希、原缺项及源码绑定。统一准入校验区分 `verification_ok` 与 `review_authorized/admission_source=user_acceptance`；人工接受保持 `verification_ok=false`，只有当前有效人工回执可作为替代的评审准入凭据。报告、目标、源码、计划或轮次变化使该凭据失效；源码提交前后沿既有树/索引/提交回执校验保持同一内容，不能因核心提交的正常 HEAD 变化误判为新源码。
- 接受后仍走 monitor、核心提交、独立 Review、交付。独立评审材料必须携带人工接受原文、原缺项与证据，要求评审独立判断；不能把用户接受写成验证通过。未通过独立评审仍阻止交付，Review/交付的轮次、计划、提交树、报告和发布门禁保留。不得直接改 done 或伪造 terminal、命令退出码、审查结果。

## 5.24 全流程 Pi-Desktop-Plus 接入（v4，T6）

本节冻结 T6：把普通/修复计划生成、dispatch 控制端、monitor 控制端与 review 控制端的模型调用全部交到用户自己的 PI-Desktop-Plus 本机 MCP 控制面，KaneoPilot 继续负责确定性的队列、租约、审批与状态写入。界面度量见 ui-spec §4.10，执行端编排见 automation-contract §2。本节**不**改变 §5.22 的手动规划门、§5.23.1 的计划阅读、§5.23.3 的任务执行后端、§5.23.9 的 Goal 契约代批与 monitor/Review 状态机。


### 5.24.1 角色后端与配置形状（v4）

三个模型调用点各有**独立**后端选择，互不隐式联动（dispatch/monitor/delivery 是确定性流程，没有后端选择）：

| 调用点 | 配置键 | 新增字段 | 缺省解释 |
|---|---|---|---|
| 规划（standard/review_fix） | `settings.planner_config` | `backend: "codex"|"pi_desktop"` + `pi_desktop` 五字段块 | 缺 `backend` → `codex` |
| 任务执行 | `settings.exec_config.backend` | 无（沿用 §5.23.3） | 缺 → `pi` |
| review 控制端 | `settings.review_config` | `backend: "pi"|"pi_desktop"` + `pi_desktop` 五字段块 | 缺 `backend` → `pi` |

- `pi_desktop` 五字段沿用 §5.23.3：`connection_file/provider_id/model_id/thinking_level/permission_mode`；`permission_mode`：新规划固定 `auto`，Review 固定 `auto`，执行/控制端仍须用户显式保存；默认连接路径仍是 `~/.pi-desktop-plus/mcp-control.json`，不扫描 `.pi-desktop` 或其他 HOME。
- Codex 规划字段（`standard`/`review_fix` 的 `planner_model`/`reasoning_effort`）与 `default_method` 保留，切回 codex 时原样生效；Plus 分支使用 `thinking_level`（Plus 枚举），**不**把 codex `reasoning_effort` 当 Plus 思考等级。
- `review_config.mode`（inherit/custom）仅对 `backend="pi"` 生效；`backend="pi_desktop"` 必须有完整五字段，`mode` 不参与生效。
- `model_source="inherit"` 的 `pi_desktop` 块（kp-mag06，2026-11-23）只保存 `connection_file`/`permission_mode`（加 `model_source`）：`provider_id`/`model_id`/`thinking_level` 读取时一律丢弃、保存时不再写入；生效值由 §5.23.3 的目录探针解析 Plus 当前默认。`custom` 才是显式钉住，provider 被停用仍按目录校验报错（不静默换服务商）。
- 三个配置命令（`get/set-planner-config`、`get/set-exec-config`、`get/set-review-config`）的保存语义不变——原子保存、结构/枚举校验、**服务离线仍可保存**、切换后端不删除另一分支已存字段、失败 `bad_request` 且旧值不变；只扩展字段集合与返回形状。`get-*-config` 的 `config` 含各自 `backend`，未保存 → `null`（生效值取缺省）。
- 切换后端不改变已排队请求、已固化轮次与已启动控制轮：快照按 §5.22.6/§5.23.3 固定，保存只影响之后创建的请求与控制轮。

### 5.24.2 能力查询（v4）

- `planner-capabilities` 顶层增加 `backends`：`{codex:{…沿用 §5.22.6 字段…}, pi_desktop:{available,detail,tools_ok,version}}`。`pi_desktop` 分支只检测**已保存**的 `planner_config.pi_desktop` 五字段与 Plus 连接；`available=false` 时 `detail` 给中文原因（未保存配置/连接文件缺失/`active≠true`/PID 不存活/工具缺失/型号不在本地目录）。工具门 = §5.23.3 基础工具 + `pi_plans_pending`/`pi_plans_resolve`。
- `exec-capabilities`（§5.23.3）不再有 `controller` 字段（kp-e02 删除）：调度没有控制端，任务执行就绪态由 `ok`/`pi_desktop` 分支表达。
- 新增只读 `review-capabilities {}` → `{pi:{available,detail}, pi_desktop:{available,detail,tools_ok,version}}`：`pi` 分支 = `review_config` 的 pi 可用性（inherit，或 custom 时目标 provider/model/effort 在 PI 目录内）；`pi_desktop` 分支 = 五字段 + 连接 + 基础工具 + 契约审批工具。扩展响应时保留旧字段。
- 候选模型复用 `pi-desktop-catalog`（§5.23.6），严格 `source:"cache"`，不 refresh、不调远端 `/models`、不调用付费模型。
- 所有 `available=true` 只代表**本机配置与协议工具可用**，不证明凭据有效、模型在线或费用可用。缺配置/缺工具/型号不在目录 → 明确失败并给原因，**不**自动降级到 codex/pi，也不为 Plus 分支调用 Codex provider 解析或 PI auth check。

### 5.24.3 规划请求后端与 Plus 计划生成（v4）

- `start-plans.items[]` 增加可选 `planner_backend ∈ {codex, pi_desktop}`（缺省 `codex`；UI 总是提交明确值）。Plus 项在 `payload_json` 固化 `planner_backend` + `runtime_config`（五字段**脱敏**快照，无 token）；codex 项保留 `model_config` 快照。幂等判定包含 `planner_backend`、`planner_method` 与对应运行快照：同 `input_sha256` 但 backend 不同 → `conflict`（不暗换后端）；全同 → `deduplicated`。旧请求缺 `planner_backend` 按 `codex` 解释，不受后来改设置影响。
- Plus 分支只支持 `planner_method="builtin"`：`spec_plan` 是 Codex 插件运行方式，在 Plus 下**明确禁用**并给原因，不把技能文本复制给 Plus 后声称插件实际运行。codex 分支两方式不变（§5.23.2）。
- 执行路径（`planner_runner` 仍负责 claim/心跳/输入校验/frontmatter/哈希/`publish-plan`/hold）：
  1. 核对输入 manifest/哈希与请求快照，在**独立规划 worktree** 内按 manifest 的源码快照准备材料（涉及未提交文件时按 manifest 映出，不把旧 HEAD 当当前源码；该目录由核心管理，不清理用户仓库），且不把 SubmitPlan 的 `.pi/plan` 产物写进用户主工作区。复用同一提交的规划快照时，允许保留未跟踪的 `.pi/plan/*.md` 普通文件与原有 `.kaneopilot-plan-material` 材料；仅 `.pi/plan` 直层 Markdown 产物可豁免，`.pi` 其它新增内容、源码/已跟踪文件修改、规划产物的符号链接（含父目录与被忽略项）、特殊文件仍拒绝。HEAD中原有干净 `.pi` 配置保留，不能整树跳过其新增被忽略项；Review/交付工作树不使用此豁免。不删除旧产物、不修改 Git ignore。Git工作树错误按原分类和脱敏原因呈现，不降为 `planner_internal_error`。
  2. `pi_session_create(mode:"plan", projectPath=<规划worktree>, providerId/modelId/thinkingLevel=快照)` → 必要时 `pi_session_configure(id, permissionMode=<本轮权限快照>, confirm:true)`（新请求 `auto`，旧请求保留 `ask`）→ **发送前先落 `send_state="unknown"`** → `pi_agent_prompt(sessionId, content=任务+材料+角色指令)`；返回 `turnId` 并以持久 turn/`pi_agent_status` 取得启动证明后才登记 `sent`。复用 §5.23.3 的 transport、消息 Collector、脱敏与「只读重连」规则；**不**复用任务 worker 的 Goal 自动审批分支。
  3. `ready` 的**唯一**来源：该 session/turn 的 `kind="plan"` proposal（`pi_plans_pending(sessionId)`），必须严格匹配 `sessionId/turnId/toolCallId/proposalId/version`；runner 不从多个旧 proposal 猜选。terminal `completed` + 转录完整 + 产物身份匹配齐备才接收。
  4. 读取正文后调 `pi_plans_resolve(action:"reject", confirm:true)` 关闭该**生成阶段** proposal 并留痕「已导入 KaneoPilot；此会话不用于执行」；**不发 approve**、不生成 Plus 执行 turn。reject 失败 → 保留产物与身份、`plan_failed`，不发布。若期间该 proposal 已被批准或同会话出现执行 turn → `plan_approval_conflict`：报告冲突、禁止本地发布与二次派发，**不**声称已阻止 Plus 侧执行。reject 后须确认该 proposal 已 `rejected`（空 pending 清单不算成功）。
  5. 正文规范化为现有 `{status:"ready", plan_markdown, questions:[], evidence:[...]}` 后走现有发布逻辑；`task_id`/哈希由核心重算，不信模型自报。**frontmatter 的 `planner_model/reasoning_effort` 取本轮运行快照的**真值：codex 分支取 `model_config`，Plus 分支取 `runtime_config` 的 `model_id`/`thinking_level`（Plus 没有 codex 的 `reasoning_effort`，两者不得混用）；只有两者都缺（旧记录）才回落 §6 历史常量，并必须留痕（`model_pair_source` + 事件），不得让 Plus 计划在计划文件里声称一个从未运行的 Codex 模型。`publish-plan` 继续置 `plan_execution_hold=true`，用户确认后才 dispatch。
  6. `needs_input`：最终答复必须严格为 `{status:"needs_input", plan_markdown, questions:[...], evidence:[...]}`，**不提交 proposal**；completed + 完整最终答复经现有解析器校验后按 §5.22.3 处理（草稿保留、`report needs_user`）。不新增自动修复 JSON 的第二次模型调用。`ready` 无有效 proposal、空输出、混入 `needs_input` 与 proposal、分页不完整 → 明确失败并保留证据。
     - **无人值守硬策略**：规划会话的 create/configure 显式下发 `interactionMode:"unattended"`；权限快照仍独立保持，新请求 `auto`、旧 `ask` 不提升。发送前核对 Plus 实际回执及 `session_get` 读回的会话身份、`interactionMode:"unattended"` 和严格整数 `interactionPolicyVersion:1`。缺字段、不支持、配置失败或读回不符时明确阻断，绝不退回提示词禁令或发送 prompt。恢复已有未结算轮次只读核验，不改活动会话策略、不重发 prompt；已经结算的历史结果不要求重新连接 Plus。
     - Plus 在模型完成响应、任何同批工具执行之前拦截 `asktool`，不产生待答请求、不执行该批其他工具、不继续模型调用。持久 turn 为 `status:"error",errorCode:"INTERACTION_REQUIRED"`，`errorDetails` 为 `{kind:"interaction_required",toolName:"asktool",toolCallId,questions:[{question,options,multiSelect?}]}`。该核心控制结果优先于模型最终文本/proposal；核心把合法问题转为现有 `needs_input`/`needs_user` 路径，保存原始回执和问题证据，不发布计划、不批准契约。非法问题（空问题或 `invalidArguments:true`）明确失败，不制造用户答案。
     - 单选沿现有结构化问题选项；多选沿现有文本回答框，说明中保留全部选项/描述并明确可填写多个选项，不伪造推荐项。正常模型自行输出的 `needs_input` 仍走原路径。角色指令保留无人值守说明及禁令帮助模型选择，但它不是执行保障；保障由上述策略及 Plus 执行层落实。
  7. 附件：`pi_agent_prompt` 支持可选 `attachments`（类型取 Plus `AgentPromptAttachment` 真实定义）。图片按 manifest 逐一校验哈希，复制到该规划 project 根下独立材料子目录后传绝对路径；不得静默省略无法解析的图片；型号/附件不支持 → 明确阻塞（`attachment_unsupported`）。超过 `PI_DESKTOP_MCP_MAX_REQUEST_BYTES`（2 MiB）在发送前拒绝，不截断正文或图片。
- 失败分类扩展 §5.22.6：`plan_proposal_missing`、`plan_proposal_ambiguous`、`plan_approval_conflict`、`plan_reject_failed`、`attachment_unsupported`、`transcript_incomplete`；均不自动重试、不静默换后端或方式。
- review_fix 计划走同一 Plus 路径，仍核验 `review_key`/原报告/关联任务并按 §5.22.5 回写；修复计划仍由用户手动 `prepare-plan-input`/`start-plans` 发起，**不**因创建修复任务自动规划。

### 5.24.4 Plus dispatch / monitor 控制端（v4）

> **已退役（kp-e02，2026-11-22）**：dispatch/monitor 是 §5.27 的确定性流程
> （`auto_dispatch`/`auto_monitor`，不经模型、不读 `controller_backend`）。本节以下内容
> 只是 v4 历史契约：`exec_config.controller_backend`、`PI_DESKTOP_CONTROLLER_TOOLS` 的
> 控制端工具门、`mode="agent"` 控制会话与 `executor_prompts/{dispatch,monitor}.md` 均已删除；
> `pi_desktop_controller` 只保留 review/desktop 复用的工具函数。

- `executor_runner --stage dispatch|monitor` 按 `exec_config.controller_backend` 分流：`pi` 分支行为不变（runner 渲染 prompt 后以 `pi -p --mode json` 执行）；`pi_desktop` 分支创建独立 `mode:"agent"` 控制会话（`pi_session_create` → 必要时 `pi_session_configure(permissionMode=exec_config.pi_desktop.permission_mode, confirm:true)` → `pi_agent_prompt(渲染后的 <stage>.md)`），运行现有相应角色 prompt，模型/权限来自 `exec_config.pi_desktop`；该分支**不再**拉起 `pi -p`。调度器仍只拉 runner。
- **宿主环境必须显式传入**：Plus 的 shell 工具在宿主进程执行，不继承 runner 环境。控制轮 prompt 必须携带本控制轮固定的 `KANPILOT_DB`、`KANPILOT_APP_SUPPORT`、`KANPILOT_PLAN_ROOT`、`KANPILOT_REPOS_ROOT`、`KANPILOT_LEGACY_ROOT`、`KANEO_CREDENTIALS_PATH` 与核心根/可执行路径，经正确 shell 引号或 runner 生成的**固定本地包装器**调用既有 CLI；包装器只启动现有 CLI 并注入这些环境，不得暴露 token、绕过核心规则或变成替代状态管理脚本。工作目录使用独立控制目录，不更改 Plus 全局当前项目。
- **产物与检查点**：控制轮以 `invocation_id` 区分，产物落 `<APP_SUPPORT>/executor-sessions/<stage>/<invocation_id>/`（脱敏 job/events）；`settings.executor_runs[stage]` 增加 `backend/session_id/turn_id/invocation_id/config/send_state`，保留旧 `pid/started_at/log/exit_code/finished_at`。控制 `invocation_id` 与任务执行 `run_id` **不可混用**。
- 保留既有 dispatch/monitor 领取顺序、停止与 unknown 策略（automation-contract §2）：monitor **不**新建任务执行会话、不发执行 prompt，只经自己的控制会话调用 `get-session`/`round-observe` 观察既有轮次；Goal 契约门只由任务 worker 管理。
- Plus 控制会话 `completed` 只表示**控制模型回合结束**；请求是否成功以核心 claim/report 与请求结果为准。进程日志正常退出不得把 queued 标成 running——仍遵循「已排队≠已开始」。
- 发送与恢复：发送前持久 `send_state="unknown"`，响应不明不重发；已知 session/turn 只重连读取；恢复轮先查已保存身份，不重复 `pi_session_create`/`pi_agent_prompt`；`stale_run` 后停止该项；无已知 turn 的 unknown 保留人工阻塞，同一阶段禁止新控制轮重复发送。
- **单飞扩展**：既有 worker PID 与持久活跃/unknown 控制轮**都**能阻止重复启动；控制会话进程消失只触发只读恢复，不视为已完成。关闭/暂停 App 调度只阻止新轮，不擅停活跃 Plus turn。
- 心跳沿当前 request lease：`claim` 后每 ≤ `min(lease_seconds/3, 60)` 秒；心跳被拒（`stale_run`/`not_found`）按 §5.23.7 为正常收尾（停止续租，**不**写失败）。超时/停止复用 §5.23.3 的 `stop → abort → pi_turn_get` 有界处理与明确 unknown；权限等待不得标成功。
- 控制端连接失效/身份不符/工具缺失 → 明确失败（`pi_desktop_controller_unavailable`），**不**自动回退 pi。

### 5.24.5 Plus review 控制端（v4）

原生 Review 附件与通用规划/源码快照材料独立核算。Pi/Codex 共用完整冻结、逐文件复核及最终材料哈希守卫；保留完整 APK、录像和历史证据，不以额度校验作为 Review 通过。额度、安全类型和身份绑定的唯一依据见 [automation-contract.md](automation-contract.md)「交付任务的 Review 材料」。

- `executor_runner --stage review` 按 `review_config.backend` 分流；`pi` 分支沿用 §5.23.4（inherit/custom 固化 pi 参数）。
- Plus 分支：`claim(stage=review)` 后核对请求 `run_id`、任务本轮执行 worktree、计划哈希、执行证据与关联来源（**不得**只审主仓库）；runner 用只读 `git status/diff` 生成改动材料，并把计划/报告/执行证据复制到**专属 Review worktree** 的材料目录（该 worktree 是审查输入，不复用仍活动的执行会话）；`pi_session_create(mode:"plan", interactionMode:"unattended", …)` + `permissionMode:"auto"`，并按 §5.24.3 核验实际硬策略及版本，未确认时不发送。指令只要求审查并输出冻结结果（新轮次使用 review_text_v1），不 `SubmitPlan`、不 `SubmitGoal`、不代批任何契约。Plus 的 `INTERACTION_REQUIRED` 持久回执直接生成 `blocked` 报告，保留问题/选项，经现有 `review_blocked` 结算交回用户，不要求模型自行再整理、不登记 pass、不推进远端任务。已登记结论的确定性恢复不要求重新连接；无效拦截回执明确受阻，不伪造审查通过。
- 内部结算结果结构冻结为 `{"conclusion":"pass|changes_requested|blocked","report_markdown":"<非空>","fix":{"title","description","priority"}|null}`；`changes_requested` 必须有 `fix`；`priority ∈ no-priority|low|medium|high|urgent`（`bridge.VALID_PRIORITIES`）。Plus 无原生 outputSchema 能力：runner 在 `completed` + 完整转录后严格解析，**不**把 MCP `structuredContent` 当模型结构化输出保证。
- 新 Plus Review 指令使用 `review_text_v1` 传输，避免模型手工转义长 Markdown。最终答复依次为下列独占行及分段正文：`<<<KANPILOT_REVIEW_V1>>>`、`conclusion: <结论>`、`priority: <优先级>`、`<<<REPORT>>>`、报告原文、`<<<FIX_TITLE>>>`、修复标题、`<<<FIX_DESCRIPTION>>>`、修复说明、`<<<END_KANPILOT_REVIEW_V1>>>`。全部标记必须各出现一次且顺序固定，标记行保留给协议；报告/标题/说明中的引号、反斜杠、换行和 Markdown 代码块均直接保留，不做 JSON 转义。`changes_requested` 三段正文均非空；pass/blocked 的两个修复段必须为空且 priority=no-priority。允许唯一完整分段结果包一层无语言或 text 代码栅栏；允许该结果前后附普通叙述说明，说明不作为结论来源，移除时记录 `job.result_normalizations=removed_text_frame_commentary`，原转录保留。外侧若含 JSON 对象/数组、额外代码栅栏、协议样式标记或 conclusion/priority 字段（包括大小写、缩进、引号及冒号/等号变体）必须拒收；多份结果、缺段、重复标记及非法枚举仍禁止。只放宽传输外壳，不推断外侧自然语言的语义，也不改写分段正文；已有失败请求不因解析器升级自动重新结算。解析后组装上述冻结对象并走共享严格校验；`job.result_format=review_text_v1` 记录来源。合法历史 JSON 保持兼容（记 json）；严格 JSON 解析失败后，答复中的协议标记或版本头必须执行文本校验，失败不得从报告中的 JSON 示例提取结论；合法历史 JSON 报告中的标记字面量仍作为正文数据，外壳检查见下一条。损坏 JSON 不猜改、不从旧 assistant 消息取代最终答复。此传输格式不改变报告登记、请求租约、快照身份、proposal、超时或失败恢复规则。
- **CLI 后端（claude / codex / qoder）的输出帧（2026-11-23）**：CLI 分支沿 `executor_prompts/review_cli.md` 的 JSON 契约（`{conclusion, report_markdown, fix}`，Codex 经 `--output-schema` 传递）；`review_instruction` 对 CLI 后端只下发 JSON 要求（`output_format=json`），**不**再追加上一条的 review_text_v1 分段帧——同一条指令既要求 JSON 又写「不要输出 JSON」时，不强制 schema 的服务商会照后者作答。第三方服务商（如 Magpie 网关模型）不保证执行 `--output-schema`，因此 Codex 的 `last-message.txt` 若不是 JSON、但整体是合法 review_text_v1 分段帧，交给 Plus 同一严格解析器接收并记 `job.result_format=review_text_v1`（`result_normalizations` 同 Plus 规则）；既非 JSON 也非合法分段（缺段、乱序、额外 JSON 外壳、普通散文）仍判「缺少有效最终 JSON」→ `review_blocked`，不猜改、不从旧消息取结论。失败原因按实际情形区分且都仍是 `review_blocked`：「Codex Review 未写出最终消息」（退出码 0 但没有 `last-message.txt`）、「Codex Review 最终消息为空」（文件只有空白）、「Codex Review 缺少有效最终 JSON」（有内容但格式不符，附格式错误、分段校验原因与脱敏后截断 240 字符的最终消息开头）；`json.loads` 的 `char 0` 不再作为唯一诊断。Plus 分支的 review_text_v1 规则不变。
- 严格 JSON 解析失败后，只要最终答复仍含分段定界符 `<<<` 或 `>>>`（包括错拼或截断的标记），就必须按分段协议检查；唯一候选 JSON 代码块已成功解码为对象时，仅在其外侧检查定界符，对象正文中的标记、Python `>>>` 等字符保留原文。结果缺段、重复、乱序或错拼时明确报告“评审结果不完整或格式错误”，不得把损坏分段内的 JSON 示例提升为结论。最终消息的 thinking/思考草稿不作为报告来源。失败提示指向保留的 `transcript.json` 与现有“重新 Review”入口；只修正诊断，不自动重发模型请求或结算历史失败轮次。
- 历史 JSON 结果接收仅允许两项可审计的格式标准化：最终答复含唯一完整的 `json`/无语言代码栅栏时，可去掉栅栏外的普通说明（外侧含其他栅栏或 JSON 对象/数组标记则拒收）；`changes_requested.fix` 恰好只有非空 `title`、`description` 而缺 `priority` 时，补 `no-priority`，表示模型未指定优先级，不推断等级。标准化后仍走完整冻结结构校验；显式空值、非法优先级、其他缺字段/多字段、多块或无效 JSON 均受阻。原转录不改写，job 的 `result_normalizations` 和事件记录标准化动作；其他后端与共享严格校验器不变。已失败并结束租约的旧请求不得借此重放结算或跳过周期保护。
- 意外生成 proposal：只读确认本 session/turn 身份后 `pi_plans_resolve(action:"reject", confirm:true)` 关闭并记 `review_blocked`，**不**按其 markdown 登记 pass。
- 格式错误、转录不完整、身份不符、权限等待、超时 → 不写 pass、不推进 done，保留错误与证据。
- 报告与登记：runner 写 `<APP_SUPPORT>/reports/<task_id>/<run_id>.md`，核心重算报告哈希。
  - `pass`：`register-review(pass)` → `advance-task(done, expected_current=in-review)` → `report succeeded`。
  - `blocked`：`register-review(blocked)` → `report needs_user`（保留 `review_blocked` 分类）。
  - `changes_requested`：**先** `create-review-fix` 取得 `fix_task_id`/`source_sha256`，**再** `register-review(changes_requested, review_key, fix_task_id, fix_task_source_sha256)`，最后 `report succeeded`（修正 v3 自动化契约的相反顺序）；`dedupe_key = sha256(规范 JSON(源 task_id, 本周期任务执行 run_id, 已核验报告 sha))`，`review_key = dedupe_key`。
- **登记归属与周期保护**：`register-review` 增加可选 `request_id`、`expected_execution_run_id`；新自动 Review（Plus 与更新后的 CLI prompt）**必须**传 `request_id` + `run_id` + `expected_execution_run_id`。核心在事务内核对 `request.stage=review`、`task_id`、`status=claimed`、`run_id` 与未过期 lease，以及任务仍是该次执行对应的评审周期；失配 → `stale_run`/`conflict`，**不**写报告登记或 pass。无身份的旧手动调用保留兼容，但不作为新自动链路入口。`create-review-fix`/`advance-task` 的新 Review 调用同样传身份并走该校验；`advance` 的已完成恢复场景按未完成判定只读处理，不新推进。
- **部分成功恢复**：job 持久化 `execution_run_id`、最终结果/报告 sha、`dedupe_key`、fix 结果与 `register`/`advance`/`report` 的已确认检查点。恢复先以 `get-task`/`get-request` 读核心事实：登记内容与同一报告 sha/结论/key/fix 一致 → 跳过 `register`；不一致 → `conflict`，不覆盖新周期。`pass` 已 done → 核对当前报告对应的 pass 登记与远端 recheck 证据后跳过 `advance`；仍 `in-review` 且租约有效 → 只推进剩余动作。`changes_requested` 已存在同 key fix 与登记 → 只完成 `report`。`report` 响应丢失 → 读 `get-request`：该 request/run 已以相同 outcome 结束即认定汇报完成，**不**重放非幂等的 `report`；仍 `claimed` 且租约有效才继续。lease 失效/被新 run 接管 → 停止写入，`executor-status` 显示「评审收尾受阻」，交人工恢复；不重新调用模型、不自动领第二个 review、不因已有 `review_report_path` 静默判成功。
- 服务端无 CAS：本地 guard 只序列化本地写入，不声称阻止远端竞争。
## 6. 常量

- `PROJECTS = {}`、`WORKSPACE_ID = ""`：公开源码不携带部署标识。实际项目与仓库使用 §5.26 的本地配置；测试使用独立的合成标识。
- `PLAN_ROOT = ~/Documents/Code/Plan`
- `LEGACY_STATE_ROOT = ~/Library/Application Support/Codex`（KaneoPlanner/KaneoExecutor/KaneoReviewer）
- `APP_SUPPORT = ~/Library/Application Support/KaneoPilot`（DB、备份、报告缓存）
- `TODO_SLUGS = {to-do, todo}`；`REVIEW_SLUGS = {in-review, review}`；`DONE_SLUGS = {done}`。
- 计划 frontmatter 必填：`task_id project_id project_name repository source_sha256 requirements_sha256 planner_model reasoning_effort implementation_status generated_at`；planner_model/reasoning_effort 须与该请求的**运行快照**一致——codex 为 `model_config`（§5.22.6），Plus（`planner_backend="pi_desktop"`）为 `runtime_config.model_id`/`runtime_config.thinking_level`（§5.24.3）；旧记录两份快照都缺时才回落默认 `standard=gpt-6-astra/medium`、`review_fix=gpt-5.6-sol/xhigh`。review_fix 另含 `review_report_path review_report_sha256 review_source_task_id review_key`。
- v4（§5.24 T6 全流程 Plus 接入）：`PLANNER_BACKENDS=(codex,pi_desktop)`（缺省 `codex`）、`REVIEW_BACKENDS=(pi,pi_desktop)`（缺省 `pi`，存 `review_config.backend`）；每个后端分支各存自己的脱敏快照，切换不删除另一分支。`CONTROLLER_BACKENDS` 已随 kp-e02 删除（调度无控制端）。
- v4 工具门：Plus **计划/Review** = `PI_DESKTOP_REQUIRED_TOOLS + PI_DESKTOP_GOAL_TOOLS`（`pi_plans_pending`/`pi_plans_resolve` 用于读取并安全关闭产物检点）；Plus **任务执行** = `PI_DESKTOP_DISPATCH_TOOLS`（基础 + 契约审批）。缺任一即 `tools_ok=false`，不做事后半残派发。
- v4 会话模式与权限：Plus 计划/Review 固定 `mode=plan`；新规划固定 `permission_mode=auto`，Review 固定 `auto`。Plan 模式不是 OS 只读沙箱，规划可无需工具确认运行 Bash 并修改文件；旧规划请求保留原权限快照；任务执行固定 `mode=goal`（§5.23.9）；kp-e02 后不再有控制端会话。没有自动批准 Plus 工具权限的通道。
- v4 Review fix 优先级枚举：`no-priority|low|medium|high|urgent`；`register-review` 身份字段：`request_id`、`expected_execution_run_id`（新自动链路必传）。
- 已知限制：Kaneo 服务端无 CAS，桥接的先读后写有远端并发窗口；本地事务只序列化本地写入，不声称阻止人工远端竞争。

## 5.25 本机双向 MCP（schema 5）

- 执行问答增量增加 execution role 的 kp_runtime_input_pending/read 与 kp_runtime_input_respond/write，DTO、必需工具门、确认与送达规则见 §5.28；只读 worker 不获得 respond 权限。

- 项目服务为 `kaneopilot`，HTTP 只绑定 loopback，协商 `2025-06-18` / `2025-03-26`；stdio 是同一服务的逐行 JSON-RPC 桥，不建立第二份任务状态。
- 每次 HTTP 请求必须验证 Bearer、精确 Host、存在时的 Origin；transport session 绑定同一凭据、scope、协议与来源。撤销、过期、重启后的旧 grant 无效。管理凭据仅用于 `/admin/scopes` 与 initialize/initialized/ping 就绪检查，不可列出或调用模型工具。
- runtime/task grant 分离。角色 scope 是稳定 invocation 或 task/run 身份、安全文件名、固定项目/五字段运行配置与有效期；文件 owner-only，凭据不进模型、argv、数据库或日志。有效 scope 同 ID 只能复用完整快照，续期不得超出初始观察边界；过期后由本机管理端重新注册相同身份，新 token 替代旧 token。
- 新 Plus 轮次先检查项目 MCP 服务就绪，再经 `kp_runtime_session_create → session_configure → prompt`。不挂接 task grant，不要求 pi_session_attach_mcp，不向会话注入 kp_task 工具；runner 经核心命令完成状态转移。新规划固定 `plan/auto`，Review 固定 `plan/auto`，旧规划保留原权限快照，执行固定 `goal/auto`；dispatch/monitor/delivery 为确定性 Python 流程。历史轮次保留原只读恢复路径。
- `kp_runtime_session_create` 可选接收 `title` / `project_name`，分别透传 Plus `title` / `projectName`；返回 `session_id` 以及 Plus 实际返回的展示名，不以请求值补造成功回显。展示名不是角色配置或授权身份，不改变 scope 的项目路径/模型/模式校验；worker 按 §5.23.10 核对真实回显，不符时不发送 prompt。
- `kp_runtime_session_create/configure` 增加 `interaction_mode`，透传 Plus `interactionMode`，保留真实策略回执及 `interactionPolicyVersion`；runtime messages 读回保留这些字段，turn_get 保留 `errorDetails`。planner/review scope 在会话创建、配置和 prompt 门要求 `unattended`，prompt 门再次核验当前实际策略，并强制携带 `expected_interaction_mode:"unattended"`（Plus 为 `expectedInteractionMode`）；Plus 在 Host turn admission 原子比较，`INTERACTION_POLICY_MISMATCH` 明确记为 `not_sent` / `interaction_policy_unverified`，不从旧 turn 恢复。执行 scope 保持原配置，不借本修复提升权限。所有写操作继续先登记 `runtime_operations`，不绕过核心运行时域。
- session 归属由已接受的 create 收据核对；create 的项目和配置必须等于 scope 快照。所有 runtime 写用稳定 operation_id，短事务预留 `prepared→unknown` 后释放锁再调用 Plus；成功保存 accepted 和 session/turn/proposal 身份。同 ID 同参数返回已接受结果，不同工具/参数冲突；unknown 禁止自动重发。调用 Plus 时不持有 SQLite 写锁，允许其同步回调 task 工具。
- execution runtime role 可使用只读 `kp_runtime_goal_report_list {scope_id, session_id}` 和 `kp_runtime_goal_report_get {scope_id, session_id, execution_id?, report_id?}`（get 至少提供一种报告身份）。请求须校验有效 scope 与其已接受的 session 归属，只使用 scope 固化连接；查询不创建写操作收据、不重发执行。返回 Plus 报告分态、正文与哈希，完成底线仍按 §5.23.10 核验。其他角色读取执行报告走任务核心 `get-goal-report`；无 scope 的历史轮次仅沿已有历史只读 adapter 接缝读取，不开放写入口。
- `kp_runtime_proposal_resolve` 必带 `session_id/turn_id/proposal_id/tool_call_id/version/action`，先校验待审批记录身份；可选 target_permission_mode 仅执行 Goal 且等于授权权限快照；真实 Plus DTO 使用 `proposalId/toolCallId/confirm`。消息通过 `pi_session_get(id,messageBefore,messageLimit)` 物理分页，保持原字符串消息 ID 及工具字段。
- task 工具映射固定核心命令，输入复用 CLI 字段（包括 dispatch evidence），禁止未知字段。scope 只允许自己的 task/request/run；monitor 读取执行轮次时与其领取 run 分开。task 写在获取 SQLite 写锁后再次校验当前领取、租约、角色、任务与轮次，recheck 也属于写工具。monitor 只能被动保持 done/in-review 或有证据地 in-progress→in-review，不能直接推 done。
- `mcp-claim` 在领取提交的同一事务登记结果；并发同 operation 只领一次，同 scope 最多一项活跃领取。汇报丢响应后读取同一 `get-request` 核对，不盲目重报。scope 的内存绑定不是核心状态源。
- `tools/call.structuredContent` 和 content.text 同步为 `{ok:true,data:{...}}` 或 `{ok:false,error:{code,message}}`，outputSchema 描述完整信封。业务错误 `isError=true`。输入/输出限制 2 MiB，超限明确报错而非截断。
- 普通命令和服务不隐式升级旧库，只有显式 `migrate` 允许升级并生成一致性备份；新空隔离库可初始化，缺版本或不明已有表拒绝初始化。
- App 按 profile 保存服务启用状态并启动恢复；实际 Bearer initialize/initialized/ping 成功后才展示运行。退出/关闭只停止本实例的 Process，不按 manifest PID 终止外部进程，不杀 Plus 会话。设置 `pi-desktop-probe` 只握手和读工具，分别返回控制面可连接与 `attachment_supported`，不声明真实模型闭环已验证。

## 5.26 项目与本地仓库灵活映射 (T1)

- **存储与身份**：
  - 项目权威身份全链以 `project_id` 为唯一基准，显示名仅用于展示。
  - 映射保存于 SQLite `settings.project_mappings`：`{version: 1, revision: <int>, workspace_id: "<id>", items: {<project_id>: {project_name, repository, enabled, updated_at}}}`。无需升级 SQLite schema 版本（保持 v5）。
  - 未配置键时返回空项目集合（`revision=0`），不生成维护者项目的隐式映射。工作区依次读取已保存 `project_mappings.workspace_id`、独立 `settings.workspace_id`；已有映射、revision 与嵌套自动化字段保留，不在读取时写库。
  - `get-project-mappings {refresh_remote?: bool, current_only?: bool}` 默认仅本地读取。显式刷新须取得完整、格式有效的 Kaneo 非归档项目列表，成功后仅写 `settings.project_catalog`：`{workspace_id, fetched_at, projects: {<project_id>: <name>}}`。设置页显式传 `current_only:true`，列表以同工作区最近成功目录为准，云端已删除或归档的项目不再显示，未映射的现存项目继续可配置。成功的空列表也是有效目录；刷新失败或格式无效不覆盖快照，无快照时保留原本地项目列表。不同工作区不得复用目录。`current_only` 缺省 false，保留原有保存项目与本次成功获取项目的并集，供执行端/总览读取原有效引擎模式，不受设置列表过滤影响。
  - 目录快照只决定设置列表；不删除或停用保存的映射，不改变映射 revision、自动化策略、历史任务/请求/审计或执行快照。同 ID 项目重现后恢复展示原配置。后续本地读取、解除映射后的重读及重开页面沿用快照，不使已删除项目重新出现。`remote.status` 保留 `not_requested|ok|error`，`fetched_at` 返回最近成功目录时间；刷新错误由界面明确显示。
  - `set-config {workspace_id?, worktree_pool_size?, worktree_concurrency_limit?, worktree_retention_days?}` 至少提供一个字段，保留旧 pool 调用与响应。`worktree_pool_size`（1–32）只为历史兼容保留，不再决定容量；`worktree_concurrency_limit`（1–32）为全局规划/评审并发上限，`worktree_retention_days`（1–90）为任务终态后的阶段树保留天数（§5.29.6）。新工作区通过独立 setting 保存；若与已保存映射绑定的非空工作区不同，整次请求拒绝，包括同次 pool 修改。此入口不迁移或清空现有映射。
  - 首次安装先用 `set-config` 配置工作区，再在项目配置页获取 Kaneo 项目、选择仓库并保存。工作区为空时，项目刷新、待办查询和在线诊断在创建远端 client 前明确提示先配置。原先仅依赖硬编码默认标识且从未保存配置的安装需配置一次。
  - 路径支持空格、中文与 `~` 展开，core 自动规范化并校验绝对路径；Git 子目录自动定位至仓库根。
- **规划与执行链快照固化**：
  - `fetch-todos` 携带 `mapping_state`（`unmapped|available|disabled|missing|unreadable`）、`repository_kind`（`git|directory|null`）与 `blocked_reason`；未映射项目在规划列表中明确标红并阻止准备。
  - `prepare-plan-input` 提取当前有效映射的 `project_id/project_name/repository/project_mapping_revision` 写入 `manifest.task` 并固化至 `input_sha256`。
  - `start-plans` 事务内验证目标映射一致性并固化 `project_snapshot`；已有排队或执行中的请求不受后续映射修改影响。
  - `planfile.check_plan_meta` 与派发校验比对固化快照中的 ID、路径与名称；Git 项目的冻结计划写入登记仓库的 `<git-common-dir>/kanpilot/plans/<task_id>/`，任务分支上的 `docs/plans/<task_id>/<文件名>` 随 PR 合入。历史登记路径继续按 Plan 根与原哈希校验。
  - 默认运行记录根动态解析 `constants.app_support()/"runs"`，确保在隔离沙箱下运行。


 ### 5.27 引擎与用户动作（v5）
 
 本节覆盖长驻引擎、待处理列表、会话总览与诊断命令。旧版自动化流水线详细契约已移至 `docs/automation-contract.md`；本节仅保留与引擎命令和用户动作相关的接口。
 
#### 5.27.1 engine run
 
 长驻进程：DB 级单实例租约 + 心跳 + 退避重启。
 
 ```json
 engine run {stage?: string, executor_id?: string, lease_seconds?: int, mode?: live|shadow, intake?: bool, spawn?: bool, tick?: bool, force?: bool}
 ```
 
 - `stage` 缺省时读取 `settings.executor_runs` 当前未暂停且可领取的阶段。
 - **单实例租约**：在 `BEGIN IMMEDIATE` 事务内写入 `settings.executor_instances`（`instance_id, started_at, pid, stage, lease_expires_at`）；重复调用同一 `instance_id` 幂等续租。条目同时记录持有者进程启动时间（birth，`started_seconds`/`started_microseconds`，与 worker 登记同口径）。
 - 每循环在 intake 之后、spawn 之前执行业务 tick（§5.27.15）；`tick` 缺省同 `spawn`，`intake`/`spawn` 缺省 true。进程 `mode` 缺省 `live`，普通项目均为 `live`。仅 `mode:"shadow",force:true` 可用于整进程诊断，不迁移配置或推进业务；`legacy`、缺少 force 的 shadow 明确 `bad_request`。租约附记 `mode`/`force` 供独立 doctor 重建有效模式，历史租约模式归一规则同 §5.27.7。
 - **失联持有者接管**：另一引擎条目除「未过期」外，还须「持有进程存活」才阻止第二个长驻引擎。持有条目的 pid 经 birth 核验已不存在（进程退出且启动时间无法匹配）→ 该条目失联，`acquire_or_renew_lease` 放行接管，并把失联条目标记 `state=stopped`（附 `stopped_reason=holder_dead`），不得仅因 `lease_expires_at` 未到就无限期拒绝恢复。pid 复用由 birth 核验防混淆；`engine status` 与活动实例计数同口径（pid 已死不计为活动）。
 - **心跳**：启动后每 `min(lease_seconds/3, 60)` 秒刷新 `lease_expires_at`；租约过期前 60 秒主动续约。
 - **退避重启**：非零退出或信号终止时，按指数退避（1s → 2s → 4s → … → 上限 60s）重试；连续失败 5 次后进入 backoff 状态，由 `engine status` 展示。
 - **失联判定**：`lease_expires_at < now` 且无心跳 → 派生 `lost`；不自动释放、不自动重启。持有 pid 经 birth 核验已死 → 同样派生失联（可按上条接管），不自动释放、不自动重启。
 - 环境变量 `KANPILOT_EXECUTOR_INSTANCE_ID` 由 App 启动时生成 UUID 并传入 runner/worker；worker 启动后经 `executor-instance` 的 `register-worker` 登记真实 PID 与启动时间。
 - **旧 App 调度器互斥**：`executor-instance start` 首次登记时，App 的直接 Python CLI 调用经 `KANPILOT_SCHEDULER_PID` 与核心父 PID 一致核验后，由核心读取父进程 birth，保存为 `scheduler_pid`、`scheduler_started_seconds`、`scheduler_started_microseconds`，不接受调用者提供的进程身份，重复 start 不替换身份。引擎只在旧实例仍为 active 且调度进程经 birth 核验存活（或尚有存活归属 worker）时避让；已证明退出或 PID 被复用且无存活 worker 的旧实例不阻塞排队请求。birth 不可读但 PID 仍存活时保持避让；未标识直接调用、可执行 shim 及缺完整进程身份的历史 active 登记保持保守避让，核实失效后只经 `executor-instance stop` 关闭；不凭时间或 worker 为空自动停用。
 
#### 5.27.2 engine status

桌面每轮经内部只读命令 `desktop-status {}` 获取同一 SQLite 快照。响应的 `engine`、`attention`、`executor` 分别沿用 `engine-status {}`、`attention-list {}`、`executor-status {}` 的完整字段。暂停操作的回执优先于已在途的旧轮询。
 
 只读：返回当前引擎实例与存活 worker。
 
 ```json
 engine status {instance_id?: string}
 ```
 
 - 返回形状：
   ```json
   {"instances": [{"instance_id", "stage", "pid", "started_at", "lease_expires_at", "owned_workers": [{"pid", "started_seconds", "task_id", "run_id", "spec_path"}]}], "business_tick": {"last_tick_at": null, "age_seconds": null}}
   ```
 - 缺 `instance_id` 时返回全部实例。
 - `owned_workers` 仅返回该实例登记且启动时间仍匹配的进程；历史实例可在新登记时清除。
 - `business_tick` 读自 `settings.last_tick_at`，`age_seconds` 为距该时刻的非负秒数；时间缺失或无法解析时 age 为 null。该时间也会由手动/claim tick 刷新，不独立证明引擎 tick 成功。
 
#### 5.27.3 attention-list
 
 只读：聚合当前需要用户关注的任务与请求。
 
 ```json
 attention-list {save_state?: string, include_historical?: bool}
 ```
 
 - 聚合源：`needs_user` 任务 + 活动失败请求（`failed`/`lost`）+ 最近失败请求。
 - 同一任务不重复出现；按阶梯优先级排序（阶梯 4 > 阶梯 3 > 阶梯 2 > 阶梯 1）。
 - 返回形状（字段名单一来源；`reason_code` 等 6 个字段为 v6 新增，与既有字段并存，不破坏既有消费方）：
   ```json
   {"items": [{"attention_id", "task_id", "project_name", "title",
               "reason_code", "failure_code", "failure_stage", "failure_reason",
               "evidence", "blocked_summary",
               "recommended", "alternatives", "allowed_actions": [...],
               "attention_state": "actionable|historical|informational", "since", "question_preview": null}]}
   ```
 - `save_state` 缺省 `active`；`include_historical=true` 时包含已归档/回收站中的历史阻塞。
 - 顶层另有 `worktree_pool`（§5.29.6）与 `manual`（手动开发的待处理，KP-DT03，§5.35.5）；两者都不进 `items`，不改变它的计数与排序。

 **v6 新增字段语义（A15 契约）：**

 - `attention_id`：开放项稳定 ID。确定性派生为 `attn_<task_id>_<reason_code>`；同一任务同一 `reason_code` 复用同一 ID，重启后不变。任务至多一个开放项，因此 `attention_id` 在任务维度唯一。
 - `reason_code`：从 `failure_code` + 失败阶梯类别派生的稳定枚举，是 attention 的**分类主键**（`failure_code` 为原始失败码，保留原值）。派生规则：

   | reason_code | 来源 failure_code | 阶梯 | 含义 |
   |---|---|---|---|
   | `needs_plan_input` | `planner_failed`、`plan_missing` | 3 | 规划材料不足或规划失败，需重新规划 |
   | `execution_question` | `execution_input_required` | 3 | 执行中待答问题，轮次仍在运行（§5.28） |
   | `verify_unconfirmed` | `verification_unconfirmed` | 3 | Plus 验证失败或证据缺失（证据不明不自动质量补救） |
   | `review_changes_exhausted` | `review_blocked`、`review_fix_exhausted` | 3→4 | 同分支修复轮已达上限 |
   | `delivery_blocked` | `delivery_commit_failed`、`branch_diverged`、`delivery_unknown` | 3 | 提交/推送/PR 受阻；`delivery_unknown` 为交付写结果连续未知、只读对账仍不能证明 |
   | `remote_unavailable` | `remote_unavailable`、`remote_task_missing` | 1→2 | Kaneo 不可达或任务在远端已不存在 |
   | `plus_unreachable` | `plus_unreachable`、`plus_timeout` | 2 | Plus 控制面不可达/超时 |
   | `plus_send_unknown` | `send_state_unknown` | 2 | prompt 发送结果未知，禁止自动重发 |
   | `gh_environment` | `gh_missing`、`gh_not_logged_in`、`gh_timeout` | 2 | gh 未安装/未登录/超时 |
   | `push_rejected` | `push_rejected` | 3 | 非强制推送被拒（non-fast-forward） |
   | `pr_closed_unmerged` | `pr_closed_unmerged` | 3 | PR 已关闭未合并，不得标记 done |
   | `budget_exceeded` | `auto_budget_exceeded` | 4 | 成本或时限触顶 |
   | `concurrency_stalled` | `lease_expired`、`request_lost` | 1→2 | 租约过期/请求失联，需重新入队 |
   | `needs_user_other` | 其余 needs_user | 4 | 未归类的人工阻塞兜底 |

   `failure_code` 为空时按任务 `status`/`failure_stage` 归类；仍无法归类落 `needs_user_other`。`reason_code` 表由 `core/kanpilot/engine/attention.py` 的 `reason_code_for()` 实现，单测逐行覆盖。
 - `evidence`：结构化证据数组（非字符串拼接），每项含 `kind`（`event`/`request`/`probe`/`runtime_operation`）、`id`、`at`、`detail`。至少包含：触发本次阻塞的事件 id、关联失败请求 id（若有）、最近一次世界探测结果（若有）。不含 token、连接文件全文或整段 Plus 转录。
 - `recommended`：单个推荐动作，从 `allowed_actions` 按 `reason_code` 优先级派生（不引入第二张表）；`allowed_actions` 为空时为 `null`。
 - `alternatives`：其余可选动作数组（`allowed_actions` 去掉 `recommended` 后的有序列表）。
 - `since`：该开放项首次出现的 ISO-8601 时间戳（UTC）。同一任务同一 `reason_code` 复用首次出现时间，不随重复观测刷新；用于「等待多久」展示与排序稳定性。
 
#### 5.27.4 用户动作
 
 以下动作由 `resolve` 或专用命令实现，核心在事务内校验身份与任务状态，桌面只渲染 `allowed_actions`。
 
 | 动作 | 命令/action | 前置条件 | 效果 |
 |---|---|---|---|
 | take_over | resolve {action:"dismiss"} | automation=true，failure_code ∈ 阶梯 3/4 | manual_takeover=true，delivery.mode="manual"，回到 ready/needs_plan |
 | resume_auto | restore-task {resume_auto:true} | save_state=active，auto_advance_paused=1 | 清除暂停，继续原 phase |
 | dismiss | resolve {action:"dismiss"} | needs_user | 清除阻塞字段，回到对应 phase（自动化任务额外置 manual_takeover） |
 | retry | resolve {action:"retry"} | send_state=not_sent 或非 dispatch 阻塞 | 创建新 dispatch/plan/monitor/review 请求 |
 | replan | resolve {action:"replan"} | 任意 needs_user | needs_plan + plan_wanted，开新段 |
 | resolve | resolve {action:"release_lost"/"mark_sent"/"restore"/"accept_duplicate"} | 失联/发送不明/unknown | 释放失联/确认发送/恢复原任务 |
 | accept_verification（已退役） | resolve {action:"accept_verification"} | 不再提供 | conflict，不写入任何 override 或请求 |
 | review_recovery | resolve {action:"recover_review"} | review_blocked 历史误退 | 恢复 in_review + 新 review 请求 |
 | revert_engine_fix | resolve {action:"revert_engine_fix", expected_execution_run_id, expected_plan_sha256} | §5.27.12 候选成立 | needs_user/monitor，退还一次自动补救；不重新执行、不改工作树 |
 | 重新验证本轮 | resolve {action:"resume"} | failure_stage=monitor，verification_environment_failure（不限托管）或 fix_branch_unavailable | 原 run/plan/worktree → running + 可领取 monitor 请求，不重新 dispatch |
| 继续派发（写入后不明） | resolve {action:"resume"} | 自动化管理且身份材料齐全；failure_code=remote_conflict 且 failure_stage ∈ {dispatch, dispatching, prepared, submitting}；send_state=unknown 且保留 lock_retained/人工恢复标记，原轮无启动意图/pid/session/session_title、sent/sent_at/send 或已见消息/会话 UI 证据、transition_verified_at；允许无消息/会话标识的准备 UI 证据和未核验 transition_started_at，不可解析的 UI 证据按不成立处理；远端同一任务/项目、需求未变且已 in-progress | 用户显式确认后写身份绑定授权，清阻塞 → `ready` + 新 dispatch 请求；queued 核对原 run/source request，claim 消费授权，begin-send 幂等复验（不重复写远端）；远端状态或身份/证据漂移时拒绝，不退回普通派发 |
| answer_execution_questions | submit-execution-answers | §5.28 当前可答请求 | 回答同一 Plus 工具调用 |
| skip_execution_questions | submit-execution-answers {skip_all:true} | §5.28 当前可答请求 | 全部跳过，继续同一 turn |
| stop_execution | stop-execution | §5.28 当前轮次；界面二次确认 | 停止本轮，由观察者收尾 |
 
 - 所有动作写 `event kind=resolved`（actor、action、note）。
 - 危险操作须二次确认；动作结果写入 `resolution` JSON。
- `execution_input_required` 只允许上述三个执行问答动作。通用 `resolve`、归档、回收、重新规划或新派发不能绕过 §5.28 的活跃轮次守卫。
 
#### 5.27.5 session-view
 
 只读：任务/执行轮次的会话状态总览。
 
 ```json
 session-view {task_id?, run_id?, status_only?: bool}
 ```
 
 - `status_only=true` 时不请求 `session-messages`，仅返回状态摘要。
 - KP-SV01 桌面阅读器复用 §5.15.5 命令：状态与内容模式均以 `get-session(status_only:true)` 刷新轻量状态；仅内容模式再通过 `session-messages` 的 cursor/source_version 增量读取已导出消息。内容模式也持续核验 Plus 状态与恢复权限；切换为状态模式停止正文读取，返回时续读。无新增命令或 schema，读取不改变调度状态、运行进程或模型授权。内容可见时机取决于运行端事件导出，不承诺逐 token；Codex Desktop 只有领取/终态回执、尚无原生聊天桥接，界面须明确说明。
 - 返回形状：
   ```json
   {"session": {"task_id", "run_id", "backend", "run_status", "session_id", "turn_id", "save_state", "state", "connection": {"state": "ok|degraded|unavailable", "detail"}, "allowed_actions": [...], "blocked_reason"?, "execution_question": null}}
   ```
 - `run_status` ∈ `pending|running|finished|failed|unknown`。
 - 状态页刷新沿用既有 `session_poll_seconds`（默认 2s）；连接失败保留上一份有效状态并标「可能已过期」。
 - 旧后端（dsh/headless/ATIF）返回 `unavailable` + detail「旧后端会话已弃用」。
 
#### 5.27.6 doctor --live
 
 在线诊断：`doctor {online?: bool, live?: bool}`；`--live` 与 `online=true` 等价（CLI 同时接受 `--live` 与 `--online`，任一为真即进入在线模式）。
 
 ```json
 doctor --live {}
 ```
 
 - 返回：
   ```json
   {"ok": true, "checks": [
     {"name": "python", "ok": true, "detail": "3.10.10"},
     {"name": "python_runtime", "ok": true, "detail": "3.13.18 bundled /Applications/KaneoPilot.app/Contents/Resources/python/bin/python3; cafile /private/etc/ssl/cert.pem (exists)"},
     {"name": "db_writable", "ok": true, "detail": "<db path>"},
     {"name": "credentials", "ok": true, "detail": "present, baseUrl https://…"},
     {"name": "plan_root", "ok": true, "detail": "<path>"},
     {"name": "repos_root", "ok": true, "detail": "<path>"},
     {"name": "state_root", "ok": true, "detail": "<app support dir>"},
     {"name": "kaneo_ping", "ok": true, "detail": "HTTP 200", "skipped": false},
     {"name": "engine_lease", "ok": true, "detail": "active instances: 2"},
     {"name": "attention_backlog", "ok": true, "detail": "actionable: 3, historical: 1"}
   ]}
   ```
 - `online` 缺省 false → `kaneo_ping` `skipped:true`；`--live`/`--online` 任一强制包含连通性检查。
 - 凭据检查只验证文件可读、含 baseUrl+token，**不输出 token**。
 - 新增 `engine_lease`（当前活跃实例数与健康状态）与 `attention_backlog`（attention-list 聚合计数）检查项。`workspace`（手动轨工作区，KP-DT03）见 §5.35.6。
- `worktree_pool`（2026-11-10 KP-WT01 起）：按 §5.29.6 的阶段树统计，detail 为 `free: F, leased: L, quarantined: Q, unconfirmed: U, waiting: W`；`quarantined > 0` 或 `unconfirmed > 0` 时失败。历史池行与历史 `pool/**` 不计入。
 - `python_runtime` 检查项的语义同 §5.1（离线，来源仅为信息，仅 `bundled` 且无可用证书时失败）。
 - `plus` 仅核对实际依赖的连接（KP-ENV01）：当前规划、执行、评审中选用 `pi_desktop` 的角色，各自使用已保存的 `connection_file`（未填沿用既有默认路径）；仍需 Plus 的活动固化请求与执行轮次继续按自身快照核对，不因全局后端切换而隐藏。不同连接路径去重后全部检查，任一必需连接缺失、未启用、不可达或超时仍失败；终态历史轮次、仅保留的未选用 Plus 配置和已弃用 `controller_backend` 不形成依赖。没有依赖时返回 `ok:true, skipped:true`，明确「当前未使用 Plus」，即使历史连接文件存在也不探测。此规则不改变独立的 `plus_fallback_model` 模型目录核验。
 - `business_tick_fresh`：按引擎租约、state、holder birth 的共同口径判断活动实例，且仅检查 `save_state=active` 的 running/in_review 任务。存在该实例有效 live 项目的待观察任务时，`last_tick_at` 缺失、无效或 age >300 秒则失败，detail 给出时间与检查 business_tick actions/重启引擎的提示；否则通过。没有活动引擎或无需观察的 live 任务时通过并说明原因。有效模式按 §5.27.7 统一解析，仅显式 shadow+force 为诊断，不使用带 enabled/preflight 门的 intake 范围。

 **探针超时与失败区分（A8）：**

 - 每个探针有独立可配置超时（缺省：`kaneo_ping` 8s、`plus` 5s、`gh` 5s、`git` 5s；`KANPILOT_DOCTOR_TIMEOUT` 可整体覆盖）。git 探针不得使用短于 1s 的超时——历史实现用 70ms 量级超时导致把慢但正常的 git 调用误报为「非 git 仓库」，已修正为 5s 且对 `timeout` 与 `command not found` 分别归因。
 - 超时与真实失败必须区分：超时返回 `{"ok": false, "timeout": true, "detail": "… 超过 Ns"}`；真实失败（非零退出、缺工具、缺凭据）返回 `{"ok": false, "timeout": false, ...}`。二者不得合并为同一个 `ok:false`。
 - 探针失败时 `detail` 必须给出**明确可执行的修复项**（缺什么、去哪装、跑什么命令），不得只写「失败」。
 - 全部检查通过时顶层 `ok: true`；任一必需检查失败时 `ok: false`，且不得因单个可选探针失败而掩盖其余结果。


 **`plus_fallback_model` 检查项（仅在线模式；spike-fallback-model-id-20261010.md「失效与刷新」）：**

 - 扫各项目映射里配置的 `fallback_model`（条目层 `items[pid].fallback_model`，去重后逐个核对），
   用与引擎同一只读探针（`providers/list` + `providers/listModels {source:"cache"}`）确认
   provider 存在且模型在本地 cache 目录中。
 - 未配置 → `skipped:true` 且 `ok:true`（缺省不配置 = 不换模型，无需核对）；
   无 Plus 连接文件 → 同样 `skipped:true`（与 `plus` 检查同口径，不伪造失败）。
 - 配置且存在 → `ok:true`，detail 列出已核对的模型；配置但不存在 → `ok:false`，
   detail 必须给出**明确可执行的修复项**（改用同 provider 备选或刷新目录后重跑），
   并声明引擎不会静默换模型（届时按 `validation_failed` 阻塞）。
 - 该检查**只读**，绝不输出 token / 连接文件全文；detail 中模型 id 可原样出现（非凭据）。
 - 目录是 `source=cache` 的本地快照，可能随 Plus 升级或账号变更过期，因此需要可复跑；
   本项就是该复跑入口，不替代引擎侧探针。

#### 5.27.7 统一新引擎与历史模式迁移（KP-E01）

 ```json
 set-project-engine-mode {project_id, engine_mode?: "live", expected_revision?: int}
 ```

 - 普通项目统一使用 `live`。历史条目层或嵌套 `automation.engine_mode` 的 `legacy`、`shadow`、`live`、空值/缺省均归一为 `live`；未知非法值明确拒绝，不静默激活。统一解析供调度、领取、健康检查和证据守卫使用，读取不写库。
 - 兼容命令只允许 `live`（缺省也是 live）；旧模式与未知输入返回 `bad_request`，说明已退役。写入 `project_mappings.items[project_id].engine_mode`（**映射条目层**），清除嵌套旧 mode；带 revision CAS（`expected_revision` 提供时校验，冲突 → `conflict`）。新建映射直接保存 live。
 - 配套 `set-project-verify-env {project_id, verify_env, expected_revision?}` 同样写在条目层（`items[pid].verify_env`），仅保留历史配置兼容，不再注入 Pilot 验证进程；`verify_env` 必须是扁平字符串→字符串字典，**凭据类键（`TOKEN`/`SECRET`/`AUTHORIZATION`/`KANEO_TOKEN`/`PI_DESKTOP_TOKEN` 等）一律拒绝**——凭据走凭据文件，不进 `verify_env`。
 - Live 引擎取得单实例租约后、首次业务循环之前，在核心 `BEGIN IMMEDIATE` 事务内重读全部映射，校验后写为条目层 live 并清除嵌套 mode；整批只增加一次映射 revision，并保存迁移时间、原 revision 和各条目原模式（含是否缺省）的回执。重复启动无额外迁移写入；迁移失败整体回滚并释放本实例租约。不新增 schema 列或升版本。
 - 迁移不改自动化策略及其 revision、仓库、模型、预算、暂停、人工接管、任务、请求或执行轮次，不重发已有执行。开启自动处理的项目由新引擎接收/确认/补救；关闭自动处理仍阻止这些新动作，已授权观察、Review、交付按原规则继续。
 - Shadow 只保留 §5.27.1 的显式 CLI 诊断：整进程只计算决策、命令与 `explain()`，不迁移、不下发命令、不 intake/tick/spawn、不写补救或结算记录。允许实例租约/心跳等运行记录；真实执行的结构化验证要求不因诊断降级。
 - 新执行必须使用能提供当前结构化报告的后端（Plus 或 Codex CLI）。历史 `pi` 执行配置及轮次继续保留和读取，但新派发必须在启动执行端/发送前明确拒绝，提示显式选择支持的后端；不静默切换、不先执行后才发现报告不支持。已有轮次缺少有效报告时保留成果并转人工处置，不补发执行或人工伪造通过。

#### 5.27.8 set-project-fallback-model（场景 5 备用执行模型）

 ```json
 set-project-fallback-model {project_id, fallback_model?: {provider_id, model_id}, expected_revision?: int}
 ```

 - 写入 `project_mappings.items[project_id].fallback_model`（**映射条目层**，同 `engine_mode`/`verify_env` 的理由：`validate_automation` 的白名单会静默丢弃 `automation` 内的未知键）。
 - **缺省不配置 = 不换模型**。配置项只是「允许换」的前置条件，不是「一定换」——换不换由探针结果决定。
 - 触发条件：空 diff（`empty_diff`，阶梯 3 质量失败）进入同计划有界补救轮次时（空 diff 同计划至多一次；任务总补救 ≤2 轮，跨 replan 累计）。
 - **探针先行**：模型必须存在于 Plus 本地 cache 目录（只读 `providers/list` + `providers/listModels {source:"cache"}`，复用 `pi_desktop_backend.probe_connection`，不返回 token/连接文件全文）。探针失败 → `validation_failed`（阶梯 2 环境类，block + attention），**不静默换模型**。
 - 探针通过 → 记事件 `model`（`detail.model="fallback"`、`model_source="custom"`、provider/model），并用该模型快照重跑：`model_source="custom"` + `provider_id`/`model_id`，**沿用主模型的 `connection_file`/`thinking_level`/`permission_mode`**（不新增第二套凭据）。未配置 → 记 `model`（`detail.model="primary"`）+ 事件 `model_hint`（「建议配置备用模型」，带推荐值）。
 - 快照经一次性覆盖 `extra.engine_model_override` 落盘，dispatch claim 冻结轮次快照时应用（`exec_config.snapshot_with_model_override`）：只在计划身份（`plan_sha256`/`plan_generated_at`）一致时应用，**不写回** `settings.exec_config`（设置变更仍只影响新轮次），新执行轮次开始后由引擎清除，不套用到无关轮次。
 - 重跑授权见 §5.27.12：引擎以 `actor=automation` 经 execution_retry 或 resolve/replan 开启新轮次，保留既有轮次不得重发闸门。
 - 主执行后端不是 `pi_desktop` 时 fallback 不适用：按主模型重试并记 `reason="unsupported_backend"`，不换模型。
 - 推荐缺省值（**仅建议值，绝不隐式套用**）：`{"provider_id": "707a4c67-4ee0-484d-b635-730372501eaf", "model_id": "google/gemini-3.7-flash"}`，理由见 `docs/evidence/spike-fallback-model-id-20261010.md`（同 provider 复用鉴权、跨厂商 flash 档、目录内确认存在）。
 - 非法形状（缺 `provider_id`/`model_id`、非字符串、空串）→ `bad_request`；省略 `fallback_model` 或传 null → 清除配置，回到「不换模型」。
 - 不新增 schema 列、不升版本；旧数据（无该键）可回退。

#### 5.27.9 spawn 与 lifecycle 串行位（A14 并发派发）

 `lifecycle_owner` 是「同一时刻只允许一次 Kaneo 远端写」的全局串行位（state-model §5）。
 持锁的写入方：`dispatch-begin-send`（owner `begin-send:<run_id>`）、`advance-task`、
 `create-review-fix`；`recheck` 与 `register-review` **不**持锁。

 - 因此会被 spawn 的 worker 分成两类：`dispatch` / `monitor` / `delivery` 的 worker 会持锁
   （monitor 与 delivery 都经 `advance-task` 收尾），`plan` / `review` 不持锁。
 - **引擎在 `lifecycle_owner` 非空时不起前一类 worker**（`loop.plan_spawns` 的
   `lifecycle_busy`）：抢锁失败会被记成「已发生」的确定结果——dispatch 记
   `send_state=unknown`（begin-send 之后一律 unknown）并把任务推进 needs_user，
   而这一次发送根本没有发生。让行是安全的：请求保持 queued，下一 tick 重试。
 - 本轮让行的 stage 记在 `spawn` action 的 `deferred={stages:[...], reason:"lifecycle_serial_busy"}`，
   便于观测「为什么这个 tick 没起 worker」。已有 live runner 的 stage 不算让行。
 - `lifecycle_owner` 是无时间戳的普通 setting：worker 在 acquire 与 `finally` release
   之间硬崩会泄漏它，使这三类 stage 无限期让行（请求不丢、可恢复，但不再推进）。
   回收器需要协议对「无心跳串行位的陈旧判定」给出定义，属后续事项。

#### 5.27.10 `actor` 入参（A14 无人值守事件归属）

 A14 要求无人值守运行时 `actor=user` 的事件**仅限任务创建本身**。以下命令新增显式
 `actor`（`"user"` 缺省保持兼容，`"automation"` 表示无人值守调用方；非法值 → `bad_request`），
 与 `prepare-plan-input` 同一对词表：

 | 命令 | 事件 | 无人值守调用方 |
 |---|---|---|
 | `enqueue {task_id, kind?, actor?}` | `enqueued`（+ `confirm_plan` 时的 `resolved`） | 引擎 Reconciler 的每一次入队 |
 | `resolve {task_id, action, actor?}` | `resolved` | 引擎补救与用户动作；所有子事件继承显式 actor |
 | `recheck {task_id, offline?, actor?}` | `rechecked` | monitor stage 的无人值守复校 |

 - `enqueue` 的 `actor="automation"` 同时把 `requests.requested_by` 写为 `automation`
   （该列即 `enqueued` 事件的 actor）。历史调用方只设 `not_before` 时仍写 `engine`，
   不静默改变既有语义。
 - 其余 `requested_by` 取值不变：`scheduler`（legacy 自动推进）、`migration`、
   `user`（规划问答/评审决议等真正的用户动作）。


#### 5.27.11 live monitor 核心判定（Plus 结构化报告）

- 所有实际执行调用 engine-verdict 核对 §5.18.6 的 Plus 结构化报告（`evidence_source=goal_report`）；历史模式、旧转录、人工 override 与 shadow 旁路回执均不能作为完成凭据。Pilot 不执行 verify。
- 核心只读取冻结且哈希匹配的计划、可信本机 spec/job 与登记工作树，并经 `read_goal_report` 读取报告；拒绝 payload 自带的伪造检查。核对失败不得退回仓库根目录执行或让助手文字代替报告。
- 证据读取、Git 指纹与逐阶段核对受 monitor 租约和 runner 剩余时限约束，在 SQLite 写锁外进行，期间保留心跳与前后身份复校。
- 有效 diff 非空且 Plus 报告覆盖全部冻结命令并通过 → advance in-review、成本、report succeeded。requires_branch_review 先 delivery-commit，并核对 HEAD 提交树与冻结预期索引；manual detached 保留原未提交成果。旧本机成功回执不能绕过新 Plus 报告门。
- 环境失败 → verification_environment_failure，提示检查 Plus 执行环境。旧环境失败 resume 将原 run/plan/worktree 排回 monitor，只重新核对已有 Plus 证据，不新增模型调用、派发、执行轮或补救计数。缺失/未知/源码变化等证据未确认进入 attention，不触发自动质量修复；真实测试失败和空转仍沿既有质量阶梯。
- `remote_unavailable`（Kaneo 写成功、回读校验失败时按 fail-closed 置 needs_user）在 `failure_stage=monitor` 时提供「继续」：把原 run/plan/worktree 排回 monitor 重新对齐远端，已提交的交付与 `engine-verdict` 回执幂等复用，不重跑执行、不新增模型调用；远端状态已等于目标时只补本地状态并排入 Review。其他阶段不开放该操作（dispatch 阶段的远端不可达保持原状、不置 needs_user）。
- `resolve reverify` 只读重新核对当前 Plus 证据，保留远端状态、轮次、终态、计划及证据复校。`run-verification-checks` 兼容入口拒绝本地执行，历史状态接口可读取旧审计记录。
- 证据不足时提供独立 `retry_verification` 操作「让 Plus 重新执行并验证」：用户确认当前执行轮次，复用 execution_retry 的全部终态/Plus空闲（含 §5.27.12 的已核验手动继续放行）/远端 In Progress/需求与计划哈希/原工作树指纹守卫，沿用已确认计划及原工作树创建新执行轮次；明确会调用 Plus。身份不可确认不开放此操作，旧发送未知不重发。该操作不自动触发。
- 不支持在已完成 Plus 会话里任意追加 turn 后直接采纳为原轮次验证；不得宣传手动补验后“同步即可通过”。需通过上条有身份守卫的新执行轮次取得新证据。
- 新 `command_verification` 轮次从同次读取且哈希匹配的冻结计划解析 verify，保存 `spec.required_verification_commands`。首次创建会话或发送模型输入前，核对 Plus `pi_plans_resolve` 的 schema 支持 `requiredVerificationCommands: string[]`；缺能力明确阻塞升级，不降级为提示词。执行批准经 RuntimeClient → runtime MCP → Plus MCP → IPC → Host 透传该列表；runtime 以 scope 绑定的可信 spec 与计划哈希核对，调用者不得省略、替换或自定授权命令，操作回执哈希包含命令列表。
- 规划共享模板须明确上述命令格式与字节边界。`publish-plan` 按当前存储的实际执行后端（与规划后端独立，特殊一次性修复沿 action_config）在登记 ready 前复用 Plus Host 校验；不在发布写锁内解析需要连线的继承配置。派发再按实际冻结执行配置重验，防止发布后切换后端绕过；worker 保留对冻结计划的原守卫。无效 Plus verify 在前置阶段明确拒绝，不登记可执行成功计划，不放宽命令限制。
- Plus 验证命令长度前置失败的重新规划：仅用户显式 `resolve replan` 且给定当前 `expected_execution_run_id`，可在原 worker 已于建立 runtime/会话前因冻结命令超限失败时核验未发送 proof。必须绑定当前 task/run/request/round/spec/job/stage contract/配置/计划及原成果源码；原 job 为 failed/exit1/not_sent、无 session/turn/scope，唯一 terminal 为 verification_requirements_invalid，同原命令约束可复现长度拒绝；原 executor instance 的 PID 出生登记须证明进程已退出，无该 scope 的 runtime 操作或授权回执。前后安全文件读取及事务内 proof/状态重核通过后才按既有 replan 接受当前远端并清发送字段，追加独立审计。旧 job/request/计划终态不改，不扩展 resume/retry，其他 unknown 继续阻塞。
- Plus 仅在 `approve` Goal 时接受此字段，并在批准事务内绑定 proposal/execution；同一批准重放必须保留原绑定。列表为 1–200 条非空原文，每条 UTF-8 最多 4096 字节、总计最多 64 KiB，无重复或 NUL/CR/LF。正式报告提交前要求每条命令恰好有一条同原文 `checks.command`；整数退出码 0 对应 passed，非 0 对应 failed，met 必须全部通过。partial/blocked 可诚实记录失败或未执行及原因。缺项/矛盾在当前模型轮次返回可修正的工具错误，不写成功草稿；未绑定的历史 Goal 保持原契约。该门校验报告完整性，不将模型填入整数视为独立执行证明。
- 已就绪但 checks 不完整的报告明确列出缺少记录、整数退出码或状态矛盾及命令；不得显示为报告尚未就绪或真实测试失败。Pilot 继续核对报告底线、身份、源文件快照与全部冻结命令，不能人工补写报告或放宽成功门。

#### 5.27.12 自动补救闭环（A2）

- START_FIX_ROUND 必须真正执行新轮次，事件 actor=automation。空 diff 沿 execution_retry 同计划重跑一次（可用已配置且探针通过的备用模型）。verify_failed 仅在 same_branch_fix_ready(task, binding) 成立时 resolve replan 同分支修复；该纯内存判定要求 requires_branch_review、delivery.branch/worktree_path 与既有 binding 一致，分别返回 detached、no_branch_worktree、worktree_mismatch，不执行 Git。引擎与核心权威守卫共用，先于额度判断；不就绪 → fix_branch_unavailable/monitor，不创建补救、不耗额度。评审 changes_requested 同守卫，显式 failure_stage=review，fix_request=held，不调用 start_fix_round_inline。统一说明「本轮改动在独立工作树，无法同分支修复」；monitor 可 resume/replan/mark_done/dismiss，review 禁止 resume，两端均核对阶段。attention 沿 needs_user_other，不新增 reason_code。
- execution_retry 保留远端 In Progress、计划哈希、工作树身份与 expected_execution_run_id 守卫；只放行已绑定核心空 diff 回执的自动补救，绝不重发旧已发送轮次。Plus 空闲守卫（2026-10-17）：pi_desktop 分支要求 `isRunning=false` 且无待确认权限；`currentTurnId` 已指向原失败 turn 之后的手动继续时，仅当其经 `session_control` 双键核验为 finished/failed/aborted 才放行，细则见 state-model「执行失败的手动恢复」。该规则对用户 resume、retry_verification 与引擎 `actor=automation` 的 empty_diff 重跑一并生效；review 修复等其他 `_require_execution_terminal` 调用方仍拒绝任何后续 turn。
- **重试工作树指纹（KP-C04，2026-11-07）**：新确认的 `execution_retry` 登记 `worktree_fingerprint_version=2`，普通重试从准备、事务复核至领取/派发均使用同版本的专用指纹；特殊 `verification_recovery` 继续其独立源码/索引/合并快照门禁，亦必须通过版本校验。它绑定原工作树/仓库/分支/HEAD、Git 索引条目及受保护候选的 status、内容和 mode；只排除 `.pi/kanpilot/codex/<小写规范 UUID>/{config,tmp,analyzer,pub-cache,gradle}/` 下未跟踪且未暂存的真实普通运行文件，允许其内容及候选增删，避免后台 Gradle 日志阻塞恢复。Git 枚举的 tracked/staged、符号链接、非 UUID 或其他 `.pi` 路径和业务构建候选仍受保护，候选中特殊文件拒绝；不为 Git 未列出的节点新增递归扫描。排除使用 no-follow 目录链核验并在单次取样后复验目录身份，祖先替换或文件类型不明时拒绝，不读取链接外部目标。前后候选集在相同规则过滤后比较，索引前后相同且所有原有计划、终态、进程与远端守卫继续生效。缺版本字段的旧 queued 重试（包括 direct 修复重试恢复）继续 v1，未知/非法版本拒绝；不重算覆盖旧指纹，不更改 replan 等其他通用工作树指纹消费者。
- engine_fix_rounds 按任务跨 replan 累计至多 2。全历史（含已撤回）按 execution_run_id 去重，避免同轮再次补救；未撤回行用于额度、fix_round 阶梯、引擎与核心两处 empty_diff 同计划规则和引擎快速规划门。评审 automation.fix_round 是独立计数器，撤回绝不修改。领取/排队失败不产生虚假成功，预算上限继续生效。
- 补救前在 cmd_resolve 写事务内、任何状态转移前记录 before：task 的 status/stage/failure_code/failure_stage/failure_reason/blocked_at/blocked_summary/sent/send_state/sent_at/lock_retained；完整 delivery；automation 的 plan_wanted/plan_attempts/replan_requested_at/replan_remote_status/replan_worktree_sha256/last_skip。不得裁剪 delivery。
- 撤回候选只读取内存/数据库：有效 live 且托管、needs_user、failure_stage=plan、branch_exists 或 delivery_base_unknown；最近未撤回行为 verify_failed 且 run/plan 匹配；补救后无新规划生成/plan 请求/planner_inputs；无 queued/claimed 活动请求；原 engine_verdict 的 run/plan 匹配且有可复核 binding。详情候选不得扫描工作树。
- revert_engine_fix 三段式：事务外记录 resolution 快照，按 resume-monitor 口径只读核对远端项目及 in-progress/in-review/done，构造恢复 delivery 后的任务视图，以 git_probe_timeout 预算重算 binding；不符、失败或变化均 conflict 且零任务写入。事务内重新读取任务并比较快照、候选与两个 expected，禁止 spawn/远端/工作树扫描。缺任一 expected 为 bad_request，过期或不符为 conflict。
- 恢复显式写 needs_user、stage=monitor、failure_stage=monitor；统一分类器重判原检查，恢复 verification_environment_failure 或 verification_unconfirmed 及说明；sent=1/send_state=sent，sent_at/lock_retained 取 before。存量无 before 时，sent_at 必须来自本轮 dispatch_sent，lock_retained=0；binding.branch=HEAD 时完整 delivery 恢复 manual；其他情况须有充分归属证据并通过 binding，禁止猜测。
- delivery 用 db.set_extra 整体替换；automation 恢复 plan_attempts、关闭 plan_wanted、清理 replan_requested_at/replan_remote_status/replan_worktree_sha256/last_skip。所有 extra 修改基于事务内新鲜行一次合并写入。补救行仅加 reverted_at/reverted_by，不删除，engine_verdict 不改。被舍弃分支路径仅记 orphaned_branch，不操作磁盘；事件 engine_fix_reverted 含执行轮、计划摘要、恢复失败码、environment_reasons、orphaned_branch，另记 resolved。
- 桌面详情契约：托管任务持续提供 engine_fix_summary={used:int,max:int}（未撤回行数、硬上限与项目上限较小值），非托管为 null；engine_fix_revert 仅候选时为 {execution_run_id,plan_sha256,expected_failure_code}，否则 null；仅候选时 allowed_actions 含 revert_engine_fix。撤回后 candidate 消失，summary 仍提供退额证据。
- 显式 shadow 诊断只计算决策、不下补救命令、不写补救计数；历史 Legacy 配置按 §5.27.7 统一接管。

#### 5.27.13 评审与探针（A3）

- 评审快照仍要求 detached HEAD 且 HEAD==冻结 head_sha；git status 中只有 git_delivery.is_build_artifact 命中的路径（包括 tracked 修改）可忽略。源文件、重命名源与目标中任一非产物变化仍阻塞。CLI 与 Plus 同守卫。
- 快照新增文件（`ls-files --others --exclude-standard`）与有效 diff 同口径排除 `.pi/**` 与 `is_build_artifact` 命中的构建产物：执行端运行缓存（含 `.pi/kanpilot/codex/<run>/`）不是评审材料，不计入新增文件数量/字节上限，其增删不改变冻结指纹；真实新增文件的 1,000 个上限、安全 no-follow 读取与敏感材料拒绝保持不变。`verify_root` 使用同一排除口径核对快照目录。
- doctor --live 增加 Claude CLI 可用性探针；不调用付费模型，不输出凭据。后端与模型切换仅经核心配置命令，真实库切换需对应授权。


#### 5.27.14 原生读侧共享字段（B4/B5）

get-project-mappings.items 提供 engine_mode（按 §5.27.7 归一 live）、effective_engine_mode（仅显式整进程诊断可为 shadow）、verify_env（字典）、fallback_model（{provider_id,model_id}|null）；不改变既有 automation 投影。get-task.task 与 list-tasks.tasks 各项增加 phase/condition（state-model §7；Review通过或PR存在为delivery/syncing）以及 attention（当前active需人工项，形状与attention-list同一项逐字段相等，否则null）。纯读取，无新schema或状态写入。

`executor-status.automation.last_intake.projects[]` 可选提供 `project_name:string|null`：优先读取当前已保存项目映射中的非空名称，再取历史接收记录中的名称。未接收过任务的项目同样能显示名称；确实无名称时返回 null。此投影不读取远端、不写回历史接收记录或其他设置；旧客户端可忽略字段，新客户端兼容旧响应缺字段。

engine-verdict 可选 request_id/run_id（monitor租约身份）、budget_seconds:int（正数）；resolve 可选 engine_fix:dict 为引擎事务内补救参数，必须核验 automation actor 与绑定失败回执，不允许借其绕过发送守卫。


A1 交付补充：live 的判定回执只保存命令摘要，不保存原始命令中的凭据；交付提交使用私有 Git index 与冻结源码/tree 对照，保留仓库 hooks。hook 或并发变化导致最终提交 tree 与通过验证的 tree 不同则阻塞，不登记交付、不进入Review、不发布；异常本地提交保留以便恢复，不自动reset工作树。历史 shadow 收据仅留审计；显式诊断不执行 monitor 或创建验证副本。


统一引擎与手动规划兼容：engine-owned worker 携带进程 mode/force 与实例身份，核心在候选选择、定点领取及 dispatch 验证后的事务再次校验有效模式与活动引擎租约。普通项目全部 live；诊断不启动或领取 worker。用户通过 start-plans 明确授权的 plan 请求仍走核心单飞和原后端守卫，不据此开启项目自动处理。


手动处置边界：核心验证不读取人工 verification_override；所有普通项目的 allowed_actions 隐藏 accept_verification，直接 resolve 同样在任何写入前明确拒绝。可只读重新核对验证证据、修复/重规划，或使用其他核心允许的处置；历史模式不保留人工接受旁路。此约束不改变发送恢复或手动重新执行。

#### 5.27.15 运行中轮次的补给与收尾兜底

- 引擎对 `save_state=active AND status!=done` 任务所在项目按 §5.27.7 取有效模式，普通项目均执行业务 tick；不要求 enabled/preflight，以免已运行任务因临时环境失败而失去观察。显式 shadow 诊断不调用 tick、不新增请求。
- `Reconciler(enable_tick=False)` 默认关闭；`engine run` 的 `tick` 缺省同 spawn。开启时每循环在 intake 后、spawn 前，经核心 `tick {project_ids: sorted(pids)}` 补给，同循环可拉起新 monitor/review worker。空范围记录 `business_tick` / `executed=false` / `reason=no_live_projects`。
- 每循环 `min(lease_seconds/3,60)` 秒（默认 60 秒）；monitor 仍遵守有效默认 120 秒的间隔门，通常约 2–3 分钟观察一次。action 记录 created/skipped 计数和 created 明细；范围查询、命令或结果处理异常均以脱敏错误记 action/日志，继续 spawn 与续租，不持有包裹核心命令的外层写事务。
- 人工接管只停止自动化决策，不停止观察、收尾与评审：tick 的 monitor/review 覆盖普通及接管任务；托管的丢失租约释放、自动确认与 PR 交付补建仍跳过接管任务。
- `_round_settle` 仅对仍在 observe/running、无活动请求的托管任务生效：job.json 身份可信且含 ended_at/exit_code 即可补 monitor，不因 run_status 已为 finished/failed 跳过。每轮最多 2 次 settle，shadow 只计算不写；run_status/terminal_recorded 仅诊断。任务离开 observe/running 即不再 settle。
- 监控瞬时失败的次数与退避由当前执行共享：tick 与 round-settle 不能另开次数链；自动取消失联重试仍保留已用次数。绑定优先使用当前 `sent_at`，避免晚回填轮次时间误判为新执行。自动 `enqueue monitor` 必须提交恰好递增的 `retry_base`，且 `not_before` 不早于最近失败/取消终态时间加该次指数退避；缺省、回退、封顶或过早均拒绝。新执行、成功观察、明确人工观察恢复可开始新链，人工接管和非瞬时错误继续沿既有观察规则。
- settle 在业务 tick 前入队；两者共用 `monitor:<task>` 活动 key 去重。2 次预算只限制 settle，不限制 tick 按间隔继续观察。观察者恢复与本节收尾职责分离。

#### 5.27.16 项目自动合并 PR（2026-10-18）

- `automation.auto_merge_pr: bool` 默认 false，随 `set-project-automation` 保存并按 `expected_policy_revision` 防覆盖；旧配置无该字段视为关闭。独立于新任务接收开关 `enabled`，只控制已托管 PR 的交付。显式开启即授权该项目当前及后续符合条件的任务自动合并，界面保存前确认影响；关闭不撤销已发出的请求。首次由 false 开启时，将该项目待交付任务的 `next_sync_at` 提前为 now，仍由既有 delivery runner 领取和执行。
- 不启动模型，不自动解决冲突，不绕过 GitHub 分支保护，不用 admin/force，不改既有执行/Review 权限。`delivery-sync` 沿既有当前执行轮次、Review pass、报告摘要、提交、仓库及 claim/租约守卫；确认项目当前映射仓库与任务仓库一致、未全局暂停、未暂停该任务或转为人工处理。外部读取期间及写入前重核这些身份与开关/策略版本，变更则停止。
- OPEN PR 开启自动合并后读取 GitHub 结构化 `isDraft/mergeable/mergeStateStatus/reviewDecision/statusCheckRollup` 及既有 PR 身份。仅同仓库、同 base/head 分支、head=pushed=head_sha，非 draft、mergeable=MERGEABLE、mergeStateStatus=CLEAN、无 CHANGES_REQUESTED/REVIEW_REQUIRED，且按 下述 CI 重跑规则核对后，全部有效检查完成并结论为 SUCCESS/NEUTRAL/SKIPPED（status context 为 SUCCESS）时执行。空检查列表仅在 CLEAN 时可放行；字段缺失/未知、pending、failure、冲突、保护或 merge queue 阻止时均不写远端，保存具体等待/阻塞原因并继续观察，不伪造任务失败。主动发送前同时核对 Kaneo 原任务仍属当前项目、状态为 in-review，非空 requirements_sha256 与当前登记一致；源任务变化时阻止新合并，unknown/已合并仍允许只读对账。
- 采用 GitHub REST `PUT repos/{repo}/pulls/{number}/merge`，`sha` 固定已评审 head，`merge_method=merge`（保留来源提交祖先关系）；不支持该方式或服务器拒绝时显示原因，不自动换合并方式。GitHub 服务端原子核对 head；不声称本地锁能防止远端并发。实际合并仍受服务端权限与保护约束。
- 发送前在短事务写 `runtime_operations` 回执，固定身份由 task/run/review key/report/head/repo/PR 导出；同身份仅一次发送。先 prepared 再 unknown 后外部写，网络事务外。超时、断连、无效响应或崩溃留下 unknown，后续只读 PR 对账，禁止盲目重发（包含策略版本或 Review 身份变化）。预留事务内若同任务已有其他 prepared/unknown 合并回执，亦禁止新发送，避免重新评审绕过未决请求。已明确拒绝同身份不自动重试，提示到 GitHub 处理；已 MERGED 可对账。响应成功也须重新读取同身份 PR 并确认 MERGED 才登记 accepted、merged_at 与 pr_merged 事件。
- 读侧 `delivery.auto_merge` 可选对象：`{state, reason, head_sha, updated_at}`，state 为 `waiting_checks|blocked|merging|unknown|merged|disabled`。看板和详情展示 reason，unknown 明示结果待确认不会重复提交；不以此对象替代核心任务状态。无自动合并配置时保持被动观察。自动合并开启时 OPEN 等待沿用 300 秒快档检查；关闭时保留既有 5/30 分钟间隔。合并确认后复用 delivery runner 的 `advance-task` 同步 Kaneo/local done；同步失败保留已合并事实，不提前显示已完成。`reason` 必须点名拦下合并的对象：检查失败或运行中时列出检查名（可带 workflow，同名多次运行去重），检查全绿而状态仍非 CLEAN 时说明是保护规则/评审/目标分支，暂无可读检查时明说；`reason` 保持确定性（同一观测产生同一字符串，不拼时间、观测次数等动态内容），长期未就绪的连续观测以该字符串为键。任务停止轮询后（如升级为 `merge_checks_stalled`）该回执保持上次观测、不再自动刷新；用户手动 `recheck` 可只读重算该回执——不改任务状态、不写远端、不重置长期未就绪计数，未确认的合并回执与已前移的交付头不覆盖——使看板重新点名当前阻塞项。
- 本功能不调用模型、无新增模型费用；开发验证仅使用隔离 DB、临时 Git 仓库与 fake GitHub/Kaneo。真实开启项目开关及合并需与实现/测试证据分开报告。

#### 任务详情的 PR 只读观察（KP-DL01 / KP-UI11）

- 命令 `get-delivery-status {task_id, include_terminal_checks?: bool}`（桌面）只读：读一次本任务的交付投影，至多一次结构化 `gh pr view --json …statusCheckRollup`，并用 `pr_auto_merge.eligibility` 原样给出合并门结论。不写 SQLite、不发 GitHub 写、不重排 `next_sync_at`，因此不改变引擎 300/1800 秒的同步节奏，也不替代 `delivery-sync`。
- 响应：`{task_id, observed_at, live, error, delivery, pr, gate, checks, checks_summary}`。`delivery` 恒存在，字段来自交付投影（`notice` 是上次 `auto_merge` 观测；`notice_matches_head` 表示它是否仍对应当前 `head_sha`；`auto_merge_enabled` 取项目策略，缺失视为关闭）。
- `live=false` 且 `error=null`：非 PR 交付、缺少 PR 编号、默认跳过的已合并或已关闭 PR——没有可读现场，不是读取失败；此时 `pr/gate/checks/checks_summary` 均为 null。
- 发布页指定 `include_terminal_checks=true` 时也读取已合并或已关闭 PR 的检查，终态 `gate=null`。仓库和 PR 编号必须匹配登记的地址与现场地址。
- `live=false` 且 `error={code,message}`：GitHub 或仓库来源读取失败（`GhError.kind` / `GitDeliveryError.code`，原文脱敏）。
- `live=true`：`pr` 给 `state/is_draft/mergeable/merge_state_status/review_decision/head_sha/base_ref_name/url/head_matches_delivery`（`url` 同样只接受严格形状的 PR 页面地址，否则为空串）；`gate` 给 `{state,reason,ready}`，未阻塞时 `state=ready`、reason「检查与保护规则已满足，等待下一轮交付同步合并」。
- 页面、自动合并、修复及重跑使用同一份当前检查列表。同仓库同一 Actions run 有多个同名 CheckRun 时，按需读取该 run 的 jobs（含历史尝试），以 job ID 和 `run_attempt` 核对。仅在各次尝试内名称唯一、身份完整且最新作业已出现在 PR 观测中时，保留最高尝试号对应的检查；`superseded_runs` 是这次观测中已被替代的条数。不同 run、第三方检查、身份不完整或无法确认的记录逐项保留。排序 failed → running → unknown → passed，再按 workflow/name。检查名与 workflow 脱敏并截断（120/80）；`url` 只接受严格匹配本仓库的 `https://github.com/<repo>/actions/runs/<n>[/job/<m>]`，其余 null——地址类字段刻意不做 URL 脱敏（脱敏会把链接整段换成占位符，页面就用不了），只靠形状校验限定到本仓库。`statusCheckRollup` 不可读时 `checks=null` 而不是空数组。
- 每项检查可含 GitHub 的原始 `status` 和 `conclusion`，供发布页区分排队、运行、取消、中立与跳过。界面只读刷新，展示约定见 ui-spec §4。

## 5.28 执行期提问转交（P0 冻结，2026-10-14）

本节为执行期问答的目标契约。当前状态为实现中，接口尚未实现；源码、测试和候选实测齐备前不得宣称可用。执行保持 `goal/auto`、`interactive`，覆盖目标契约轮及执行轮；规划、Review、Team 托管输入、permission 确认不属于本节。部署顺序为先 Plus、后 KaneoPilot，不含手机端、远程访问、付费模型验证或正式安装。

#### 5.27.17 Review 直接修复会话（2026-10-19）

- 新 Review 的 `changes_requested` 统一登记同任务修复材料，不再自动调用 `create-review-fix`，不创建 Kaneo 子任务，不生成/发布新计划，不经过计划确认。沿用当前任务、原需求和已冻结计划的验证要求，在登记的同一分支工作树创建独立修复 run/session；普通执行的内部启动、观察和 Plus 验证设施可以复用，读侧保持评审修复语义。
- `fix_request` 增加 `mode:"direct"`，冻结 review_key、report_path/report_sha256、plan_sha256、source_execution_run_id、head_sha/branch/worktree_path、fix 标题与描述；状态为 `held|queued|running|awaiting_review`。不以累计修复轮数或历史 PR 字段判断当前修复状态。修复指令只要求处理本报告、保留现有功能并执行原计划验证及必要修复专项；不得把原计划全文作为“重新实现计划”的指令。新 run 固化修复正文和身份，恢复路径核对同一正文及身份，发送不明不得重发。
- 自动管理任务在原 Review 请求成功结算后、项目仍启用且同分支/暂停/预算/修复次数条件均满足时直接排队修复。原 Review 仍 claimed 时不可领取新修复 run，防止旧结算被新 task.run_id 覆盖。手动任务保留 held，在原生确认费用与影响后经 `start-review-repair` 开启；未授权的历史任务不因 App 更新自动启动。
- `start-review-repair {task_id, expected_execution_run_id, expected_review_key, expected_report_sha256, expected_plan_sha256}`：核对当前 changes_requested 或同身份 held 材料、无其他活动请求、同项目仓库和需求、原计划及报告字节、已审 head/干净工作树、可修复分支、暂停与额度；先冻结材料并保留旧报告历史，再在事务内重置本轮发送证据和当前 Review 指针并排队修复。相同身份重复操作只返回既有修复，不额外计次或创建会话；身份变化拒绝。无可用分支/材料、预算不足或暂停时保留具体原因，不生成替代计划或新子任务。
- 启动命令、派发领取及首次发送均复核原执行已有可信终态、观察者已退出，Plus 无仍在运行/等待权限或未核对的后续轮次；不能仅凭工作树暂时干净判断可并发写。手动 direct 修复持久保存用户授权身份，引擎仅将此授权用于同身份修复的 dispatch/monitor/review，不开启项目自动化。历史 `fix_task_id` 明确指向仍在处理的同项目同仓库子任务时，父任务保留待修复并提示先收尾该子任务，避免重复启动。
- direct 修复执行失败后的“重新执行”沿用同一修复轮、原报告和原计划，不新增二级任务或消耗新的 Review 修复次数。确认旧修复执行的可信终态及原始被评审执行的完成证据后，冻结旧修复 run、review_key、计划身份与当前工作树指纹，令修复状态回到 queued；派发请求携带同一 review_repair_key。领取时绑定唯一新 run，发送前再次核对旧终态与已确认工作树指纹，保留旧修复的未提交成果，不要求退回最初评审时的干净工作树。运行中、等待权限、发送结果不明或身份变化均不得重发。
- 旧版本若已留下“当前 run 为空、direct 修复仍为 running、execution_retry 精确指向旧修复 run”的派发阻塞，仅用户“重试派发”入口可恢复：先核验冻结报告、计划、需求、分支、当前工作树指纹、旧执行真实终态及远端同项目任务仍为 In Progress，再在事务内重查任务与旧轮次快照，排队同一修复轮。任一材料变化、有活动请求或核验期间状态变化则拒绝；读侧不得静默修正，重复点击不得额外排队。
- direct 修复已领取 run 但首次发送未成功时，不能仅凭 closed/not_sent 回执及暂未登记启动意图就撤回 run：迟到的启动命令尚可能继续。缺少可信退役屏障时，“重试派发”明确拒绝并提示先核验原派发状态，不排入必然再次失败的请求；不得将其当作上述当前 run 为空的历史形态恢复。
- 修复运行期间，不能凭 Kaneo 仍处于 `in-review`/`done` 的状态提前完成本地修复；必须核对本次验证与提交。预算或次数用尽不能经旧 `resolve resume` 绕过直接修复的启动检查。
- 修复完成后，Plus 执行验证，Pilot 只核对既有结构化证据；由核心提交本轮改动并打开新的 Review 周期。必须针对修复后的当前 run/head 复审，旧 pass、旧 PR/pushed_sha 不得跳过。通过后沿原手动或 PR 交付规则推进；仍需修改则在既有次数/预算限制内继续直接修复，受阻与执行失败继续区分。
- TaskSummary/TaskDetail 增 `review_repair` 可选投影：`{state,title,reason,round,max_rounds,review_key,report_path,report_sha256,plan_sha256,source_execution_run_id,repair_execution_run_id,session_id,can_start}`。`can_start` 为核心权威动作依据，身份字段用于上述命令；queued 显示“修复会话待启动”，running 显示“修复中”，awaiting_review 显示“修复后待复审”。历史二级任务及报告保留，不自动删除或重跑；父任务可经 §5.27.18 的显式收尾校验完成，不能仅凭子任务 done 完成。

#### 5.27.18 原始任务收尾校验（2026-10-19）

- 适用于当前仍在 `in_review`、当前登记 `changes_requested`、已有历史二级修复任务的原始任务。仅处理当前执行周期；从父 `review_history` 中同 `execution_run_id` 的 `changes_requested` 与精确 `fix_task_id/review_key/report_sha256/head_sha` 建立必需修复集合，核对当前登记也属于该集合。缺失、歧义、循环、跨项目/仓库、已永久移除或未绑定的直接子任务均阻止收尾，不以展示层过滤后的子任务集推断完整性。父/子存在活动请求或新的直接修复时不启动收尾。
- 固定命令 `closeout-parent-task {task_id, expected_context_sha256}` 不启动模型、不执行 verify、不创建计划、执行或 Review 请求。局部候选只读 SQL；网络与文件核对仅显式命令执行。所有二级任务完成后，原任务显示「待收尾校验」，主动作「校验并完成」。缺项返回结构化 `blocked` 结果和具体原因，保留状态与旧评审；可刷新后重核。界面不以子任务徽标自行决定完成。
- 核对父/子冻结计划及需求身份、原始评审报告字节、每个子任务当前执行与最终 head 对应的正式 Review pass/报告、可信 Plus 终态与结构化 Goal 报告、已保存验证回执与 Git 源码快照。已完成历史轮次的正式回执按其既有身份/覆盖规则核对，只作历史审计；有 PATH 前缀的旧检查不冒充新协议的逐字执行或最终检查点。工作树已清理时从仓库已提交 tree 核对，不能因清理而跳过证据或要求本地代跑验证。历史 pass、旧轮次、手工 mark_done、缺报告均不足。
- 真实读取每个子任务同仓库同 head/base 的 GitHub PR，要求 MERGED；固定同一目标分支 tip，确认包含父功能与每个修复提交。必须存在一个子任务的正式通过检查点，其提交已包含父功能及全部修复，且源码 tree 与目标 tip 一致；各自独立跑绿不能叠加为最终整合通过。检查点必须逐字覆盖自身冻结 verify，并以同一正式报告覆盖父任务及所有子任务的冻结 verify：通常按命令原文字节相等；仅允许简单 `flutter test test/..._test.dart ...` 的显式文件集合被同一检查点报告中的同形命令超集覆盖，忽略文件顺序，拒绝选项、shell 操作符、环境前缀、绝对/越界/通配路径，且文件须存在于检查点 tree。覆盖映射保存各任务原命令与实际检查命令，不伪造原命令执行记录，不改变 §5.27.11 对新报告冻结命令的逐字校验。其余命令不推断等价。
- 同一检查命令重复出现时以最后一条记录为准。原冻结命令存在逐字记录时，其最后结果必须通过，明确失败或未确认不能退回文件集合超集；没有逐字记录时，才采用最后一条符合上述覆盖规则的记录，不能以较早成功掩盖后续失败或未执行。
- 完成证据保存到 `extra.parent_closeout`，包含冻结 context、关联问题/修复、复用报告/验证/提交、目标分支 tip、覆盖映射、检查时间与剩余人工验收说明。独立结果优先于历史 `changes_requested` 显示；不改写旧 Review 为 pass、不替换父执行 run/计划。收尾确认软件交付及现有自动验证，原计划中真机/真实服务等未核验体验仍保留未核验，不能升级为人工已验收；结构化报告的非 met/未完成/硬性阻塞仍拒绝。
- 写远端前使用既有生命周期串行及 `runtime_operations` 固化身份、先 prepared/unknown 再事务外 Kaneo 写；父/子/计划/报告及目标 tip 在写前再次核对。远端父 task/project/requirements/status 必须匹配；每个必需子任务亦须逐个远端核对同 id/project/冻结 requirements 且仍为 done，不能凭尚未同步的本地 done 关闭父任务。允许同身份已 done 的只读对账。重复点击/重启不得重复发送；不明结果保存 unknown，后续只读核对，不盲重发，也不能通过新 context 绕过旧 unknown。写后确认远端 done 后才在短事务标本地 done 并保存 accepted 回执。服务端无 CAS，本地串行不消除远端并发窗口。
- 生命周期 owner 与调用进程身份持久化到操作回执；崩溃恢复须确认原调用已退出，方可释放本操作遗留 owner 并接管，不释放活跃调用或其他操作的锁。unknown 对账重新核对冻结的 `target_sha`、报告、源码及父子身份，并确认当前目标分支仍包含该冻结 tip；正常后续提交不要求重新验证，不改写历史校验目标。目标被移除、任务身份漂移或旧调用仍活跃时保留具体原因且不重复发送。
- TaskSummary/TaskDetail 可选 `parent_closeout`：`{state,title,reason,context_sha256,can_complete,required_children,completed_children,checked_at?,blockers:[{code,message}],evidence_task_id?,target_branch?,target_sha?,acceptance_note}`。state 为 `waiting_children|ready|blocked|unknown|completed`。ready/blocked/unknown 保持评审列，分别显示「待收尾校验」「收尾校验受阻」「完成同步待确认」；后两者属于阻塞，不属于失败；completed 由真实 done 显示「已完成」。动作 `closeout_parent` 仅由核心提供；收尾候选隐藏重新开启旧问题修复的入口，原始评审在历史中仍可查。


#### 5.27.19 构建与版本发布交付（2026-10-19）

权威共享契约见 [release-contract.md](release-contract.md)。项目显式开启后，PR 合并后的确定性交付继续执行 GitHub Actions 构建、核对固定提交与安装包来源并发布版本；父子修复共享批次。公开命令、配置、DTO、未知结果对账及全部完成门以该文件为准。旧项目默认关闭，历史 done 不自动补发，不新增模型调用，不在 Pilot 本机代跑 verify。工作流未进入远端且未真实构建时，不得声称远端交付已接通。

发布前配置另提供用户显式启动的 AI 辅助（KP-R02），命令和草稿规则见同一契约「发布配置 AI 辅助」。`ProjectMappingsView` 经核心收集有界本地材料，以独立只读 Codex CLI 分析并返回建议；调用先持久化 runtime operation，用户采纳后仍须沿原策略命令保存。这不是发布调度步骤，不修改任务或发布完成门，也不隐式调用模型。

开启发布的手动分支任务在 Review pass 后停待交付，Review 成功结算，不因尚未合并或发布误报 `review_blocked`。显式 `resolve continue_delivery` 复用当前正式 pass，经精确身份与证据核对后排队 PR 交付；历史 `release_required` 误阻塞的恢复、窄化引擎授权与重复操作规则均见发布契约，不以重新 Review 或开启项目自动化代替。

PR 头因目标分支前进（GitHub「Update branch」等）而前移时，默认仍按 `branch_diverged` 停止，不用强推改写已推送分支；用户可在证明「冻结提交与目标分支的干净合并且已评审路径逐字节不变」后经 CLI-only `rebind-delivery-head` 重绑交付头，评审证据不重写，合并与发布核对改用重绑后的头。自动合并因检查或保护规则长期未就绪时，连续观测达到阈值升级为 `merge_checks_stalled` 待处理项，不无限空转。两项的核对、回执与恢复口径见发布契约「交付头因目标分支前进而重绑」「合并门长期未就绪的升级」。

Release 正文的展示与归属分离及 CLI-only `repair-release-notes` 的一次写入、未知结果只对账规则，见发布契约「发布说明修正」。说明修正不能替代构建、发布或更新 feed 的验收。

### 5.28.1 发现、身份与存储

- Plus `pi_agent_status` 的摘要位于 `status.pendingInputs={count,requestIds}`；Main 合并，runtime `getStatus()` 不变。摘要和详情用同一过滤条件：排除 `teamManaged`/`teamPending`，`native-pi:` 返回空。`pi_asks_pending {sessionId}` 返回 `{sessionId,asks:[{requestId,toolCallId,turnId?,createdAt?,questions}]}`，不得沿 Renderer 的最多八项裁剪冒充完整列表。
- worker 每两秒先读摘要，发现新 requestId 再读详情。详情必须匹配当前 session 及 job.turn_id；缺省 turnId 时以同次观察的 status.currentTurnId 核验。不匹配不接受、不作答，不得用“当前唯一问题”猜身份。turn 终态需结合持久工具结果，不能仅因 completed 判过期。
- 外部身份为 `(session_id,request_id)`，核心还绑定 `task_id/run_id/turn_id/tool_call_id`。存放在 task.extra 的 execution_questions 集合，不新建第二状态源。worker/job 只是缓存，核心命令重新校验当前轮次及实际 job 归属。
- 请求首次 open 时间取核心 UTC 时间，不信任 Plus createdAt。重复同一身份、同一指纹幂等，不能重开已关闭记录或覆盖指纹不同的请求。问题上限为20题、每题100项、问题 UTF-8 JSON 64 KiB、身份字段512 UTF-8字节。非法/超限仍阻塞，但 `answerable=false`，保留安全摘要与拒绝原因，提示在 Plus 回答；不截断问题后伪装可答。
- 同任务多请求按 opened_at/request_id 稳定先进先出。主 DTO 只显示一份，`queued` 为其余开放请求数；关闭后选下一份，直到所有开放请求关闭才解除阻塞。历史问题和草稿保留。

### 5.28.2 稳定 DTO 与答案

`get-task.task`（任务详情）、`session-view.session` 增加 `execution_question`，无记录时为 null；有开放请求返回最早一份，否则返回当前 run 最近的关闭记录。attention-list 条目增量增加 `question_preview:{count,first_title,request_id}|null`，沿用同一 DTO，不由 Swift 再派生另一套状态。

```json
{
  "request_id":"…", "run_id":"…", "session_id":"…", "turn_id":"…", "tool_call_id":"…",
  "source":"plus_asktool", "questions_sha256":"…", "answerable":true,
  "state":"open", "delivery":"none", "answered_by":null,
  "opened_at":"…", "closed_at":null, "wait_seconds":0,
  "observer_alive":true, "queued":0,
  "questions":[{"id":"q0","title":"…","description":"","multi_select":false,
    "allow_custom":true,"required":false,
    "options":[{"id":"o0","label":"…","description":"…"}]}],
  "draft":[{"question_id":"q0","option_ids":["o0"],"text":"","skipped":false}],
  "submitted":null
}
```

- state 为 `open|answered|expired|stopped`；delivery 为 `none|submitting|accepted|not_pending|unknown|not_applied`；answered_by 为 `kaneopilot|plus|unknown|null`。submitted 非空时为 `{answers,operation_id,at,by}`，answers 是冻结的核心草稿形状，by 为调用端标签，不是权限来源。
- `questions_sha256` 是核心对规范化问题的规范 JSON（UTF-8、排序对象键、无多余空白）计算的 SHA256；不传给 Plus。选项原始 label 保留，显示时不得改写回送值。新增 multi_select 只用于执行 DTO，规划 DTO 不变。
- 每题身份为 q<i>，选项为 o<j>。answers 必须逐题按原顺序对应，拒绝未知、重复、遗漏 question_id/option_id 和超限文本。skipped=true 必须无选项与文本，回送 null；否则单选的自定义文本与选项互斥，多选去重后保持原选项顺序，可追加一项非空自定义文本。save可保存未完成条目（option_ids=[]、text=""、skipped=false）；submit对非跳过但没有任何有效值明确拒绝，不隐式代答。草稿同样校验身份、形状、互斥与上限。
- 回送 Plus 的 answers 是 `(null|string[])[]`。不超过20题，每题最多100个非空字符串（含多选的自定义项）。规范化答案 JSON UTF-8 上限1 MiB，并额外校验完整 MCP 编码请求不超过2 MiB，包含转义、身份和 JSON-RPC 信封；超限明确拒绝，不截断。skip_all 生成每题 null，不可答请求不走此入口。

### 5.28.3 五个核心命令

命令沿固定 JSON 信封，只能写 SQLite；远端副作用只经 §5.25 runtime 域。业务校验失败不改变已有草稿、请求或任务。
成功 data 共同字段为 `{task_id,run_id,execution_question}`，execution_question 沿 §5.28.2，可为null；
命令特定status/observer字段只作补充。桌面写后经get-task重读权威DTO，不从返回字符串推断任务状态。

| 命令与字段 | 行为 |
|---|---|
| `report-execution-question {task_id,run_id,session_id,turn_id,request_id,tool_call_id,questions?,state:open|closed|expired,detail?}` | worker 经 cli.run 调用。open 仅允许当前 running，或替换当前 run 的 observation_blocked/已有执行提问阻塞；核心规范化并登记。closed 结算身份一致、turn仍运行时已消失的请求，或 completed 且具有下述真实回答持久证据的请求。expired 在 turn 终止/丢失 waiter 的证据下结算。重复回报幂等。 |
| `save-execution-answers {task_id,request_id,questions_sha256,answers}` | 核验当前 run 的开放可答请求与指纹，保存完整草稿；不触达 Plus。submitting/unknown 的冻结答案不得修改。 |
| `submit-execution-answers {task_id,run_id,request_id,questions_sha256,answers|skip_all,operation_id}` | 短事务校验、预留并冻结答案，事务外调用 runtime.input_respond，再在短事务按当前 run/request/指纹/operation_id 条件结算；成功后确保有观察者。 |
| `reconcile-execution-question {task_id,run_id}` | 只读 Plus status/turn/pending，再写核心结算。结果未知可自动调用一次；无外部写、无自动重发，读取失败保留 unknown 与原草稿。 |
| `stop-execution {task_id,run_id,operation_id,reason?,abort?}` | 二次确认由 UI 承担；核心核验活动轮次后，经 runtime stop 收据先行。接受停止请求不等于已终止；确保观察者，按持久 turn 终态完成 stopped/失败恢复。未知结果不重发。worker可传reason=execution_question_expired；abort=true仅同run已有核心stop_requested_at且满10秒，使用新operation_id，不重新计时。UI不传内部字段。 |

- 同 operation_id、同冻结参数返回现有结果，不同参数冲突；本机并发提交只能一个预留成功，不持 SQLite 写锁等待 Plus。未答期间通用 resolve、重新派发、归档、回收等核心入口在外部 I/O 前及写事务内拒绝，不仅隐藏 UI 按钮。
- open：`running→needs_user`，failure_code=`execution_input_required`，reason_code=`execution_question`（阶梯3），blocked_summary=`执行中提问：<首题>（共 N 题）`。轮次仍 running，engine decide 对任务保持 BLOCK。
- 全部答完：仅当前 run 的 execution_input_required 清阻塞并 `needs_user→running`；外部其它阻塞原样保留，不触发重新规划或新派发。`round-observe` 的 §5.23.8 解除逻辑仍只作用 execution_failed，不得提前清除提问阻塞。
- 终止/过期：保留草稿和回答历史，核心同事务改为既有 execution_failed 恢复流程；不能保留已无开放问题的 execution_input_required，不能仅靠 worker.finalize 修改 job。最长等待原因 detail=`execution_question_expired`，显式停止保留 stopped 来源。
- 事件 kind 增加 `execution_question_opened/answered/closed`，中文分别为“执行中提问”“执行问题已回答”“执行问题已关闭”；同步 derive、Swift Labels 和固定枚举测试。只记录 operation_id/指纹/答案摘要/端来源，不记 token、请求头或连接文件全文。

### 5.28.4 送达、竞争与未知结果

- `kp_runtime_input_respond` 先 reserve_downstream，再调用 `pi_asks_resolve {sessionId,requestId,expectedToolCallId,answers,confirm:true}`，最后 complete_operation。Plus 由 runtime waiter 删除保证最多一次，桌面与 MCP 谁先答谁生效；本地锁不能阻止 Plus UI 竞争。
- `answered`：delivery=accepted，结算 answered_by=kaneopilot。`not_pending`：先读取持久 turn/status；turn 已终止时按持久证据规则结算，身份一致仍运行且问题消失可结算 answered。没有被接受的本地送达时来源为 plus，有未知本地送达时为 unknown；不能将未知送达冒充 Plus 端已答。
- 传输失败、断连或进程中断的应用结果不明：delivery=unknown，保持阻塞，核心答案冻结。只读 pending 仍在只说明该次读取尚待答，**不能证明原调用未生效**：原网络调用可能仍在途。原计划由 pending 直接推断 not_applied 的规则在此废止。
- not_applied 仅在原调用明确拒绝且可证明没有后续执行时使用。不得以 worker 退出、pending 快照、无回答或找不到回执单独证明未应用。
- unknown 后不自动重发。用户显式重新提交只能使用原冻结答案和新 operation_id；本机仍在 submitting 时拒绝重复提交，unknown 时允许同答案重试并保留各次收据。不同答案拒绝直到原结果确定，防止旧答案晚到覆盖用户新选择。重复最多得到 not_pending，不声称未知的旧调用被取消。
- 问题消失但 turn 不可读或身份无法核实：保持 unknown/阻塞，不猜结算。durable running 但 status.currentTurnId 缺省、pending为空时不得猜已回答；sidecar 重启造成 waiter 丢失不代表工具已答。晚到完成回执不能重新打开已关闭请求或覆盖更新的 run/operation；条件更新失败只保留审计回执。

- 快速完成：Plus 在现有 asktool toolResult.details 持久化 resolutionKind=`answered|stopped|aborted`。普通回答及 Decline all 为 answered，graceful-stop 取消为 stopped，abort 取消为 aborted。completed 时必须读取完整 transcript，匹配同 session/turn/toolCallId 且 resolutionKind=answered，才按 answered 正常收尾；错误、aborted、stopped 或缺少真实回答证据仍按 expired 处理。Plus session.get 的 message.turnId 必须来自同session消息ID对应的持久messages索引及同session turn归属，不按当前turn/时间猜测；索引未知保留缺省。input.resolved.by 仅事件可见，不作为持久来源证据，不新增表或历史 API。

### 5.28.5 等待、时限与恢复

观察者恢复只保证观察，不负责收尾；执行轮结束后的 monitor/review 补给与收尾见 §5.27.15。

- 最长等待默认3600秒（1小时，2026-11-12 由 86400 下调：24h 会让无人值守流程停摆整天，历史上多轮卡在这里）；执行配置增加非负整数 execution_question_max_wait_seconds，0为不限，派发冻结到该轮快照。旧快照缺省86400，不读当前设置覆盖旧轮次。成本预算不变。
- 核心是等待时间唯一权威。run 待答集合 `0→1` 开启等待区间，`1→0` 关闭；并发问题的等待取**区间并集**，不能将各请求重叠时长相加。开放区间计算到本次核心时间，历史区间重报/恢复不重复累计。
- 轮次剩余预算=`时限−max(0,now−started_at−等待并集时长)`；自动化预算扣除等待区间与本段 `[segment_started_at,now]` 的交集并集。新段采用新起点，不清除历史问答。job.input_wait_seconds 仅缓存；resume 从核心重建，不使用旧缓存再加一次。
- pending 检测先于 deadline 判断，包括 resume 第一轮与 Goal 契约轮。有开放问题不得因普通时限 stop/abort。最长等待达到后，经核心停止操作收据执行 stop；十秒后未见终态才 abort，原因 execution_question_expired，不扩大只读 client 的写权限。
- Plus graceful stop 预期关闭 ordinary waiter 并 completed；abort 是 aborted。P1 必须先红验证 spec17 的 stop 跳过规则（当前 runtime graceful stop 的 waiter 关闭尚缺实现），修复时保留 Team 与 preserveRunningTools 边界。worker 不得用 runtime idle 冒充成功完成。
- 观察续接保持同 task/run/session；只读接管活跃 ask，不传 continue_goal_only。continue_goal 状态门可接受该 run 的 execution_input_required，但不绕过 Goal 精确审批授权，也不获得回答/停止写权限。
- 提交后、App 后台恢复入口及任务详情“重新连接”汇入同一只读 observer ensure。engine 可发恢复意图，但 engine 关闭或正在诊断时仍有既有 recover-execution-goals 本机入口；不依赖 desktop_queue 领取。该 run 有问答历史、任务 running 且观察者缺席时，后台恢复继续检查；开放问题走普通只读观察，已答契约轮完成后仅沿既有精确 continue_goal_only 审批门续接。多路恢复必须有原子 launch reservation，PID检查只作存活核实，不能单靠检查后spawn宣称并发去重。
- scope 到期按 §5.25 同身份重新注册，新token替代旧token，accepted create收据仍证明session归属。只对可确认的授权过期恢复，不把全部forbidden作为可重试；只读重连允许身份一致且正在等答的running turn，保留原有历史恢复错误门。

### 5.28.6 runtime 工具、能力门与验收

- execution role 增加 `kp_runtime_input_pending {scope_id,session_id}`（read）、`kp_runtime_input_respond {scope_id,session_id,request_id,expected_tool_call_id,answers,operation_id}`（write）。guard校验有效scope、execution角色及accepted create的session归属，连接只取scope冻结值。其他角色拒绝。respond仅核心提交使用非只读client，不能放宽worker的通用_write门。
- PI_DESKTOP_INPUT_TOOLS 包含 pi_asks_pending/pi_asks_resolve，并入新派发必需工具列表。旧Plus明确unsupported_tools/能力tools_ok=false，发prompt前阻断；旧轮次只读恢复保留原能力，不凭新增工具门停止旧轮次。
- 隔离测试覆盖原计划全部验收：10秒内收件箱/通知；同turn原tool续跑；Plus先答与双端竞争；unknown不自动重发且同答案重试；重叠等待/六小时假时钟/最长等待；scope到期/observer崩溃及并发恢复；终态/重启草稿保留；engine关闭仍可回答；直接CLI非法动作拒绝；日志与DB不泄漏token；历史恢复不变。
- 单测/mock通过不能替代真实Rust Host、生产sidecar、loopback确定性SSE联合演练及原生问答卡/系统通知核验。候选记录base/head/源码与产物指纹；各未运行项明确NOT RUN。适用检查齐备后为待体验，只有用户确认该新功能才标已验收。


### 任务内 AI 一次性处理（2026-10-19）

首个处理类型为 `merge_conflict`，只由用户在原任务内显式启动，使用全局 `exec_config` 的脱敏配置快照；不创建 Kaneo 子任务或 plan 请求。启动确认授权一次处理会话及其正常验证、复审、交付链，不授权失败后无限重试。配置变更不改变已确认的轮次；原计划、执行及评审报告保留。

首版要求通用执行配置的后端为 Plus（`pi_desktop`），以获取可信结构化验证报告与源码快照；`pi` 缺少此证据能力时在只读预检明确拒绝，不自动切换后端或模型。该动作统一强制核对 Goal 报告并将完整验证树存入 `engine_verdict`，不沿用旧模式的转录判定或 shadow 旁路回执。

- `prepare-task-ai-action {task_id,kind:"merge_conflict"}` 只读核对任务、旧执行可信终态、原计划/评审哈希、干净任务分支、项目映射、Kaneo 来源及真实 GitHub PR。必须为同仓库 OPEN/CONFLICTING PR，远端 head 等于已评审提交，并取得真实 `baseRefOid`，不能使用旧 `delivery.base_sha` 替代。返回 `{candidate:{task_id,kind,title,context_sha256,config_sha256,pr_number,branch,base_branch,head_sha,base_sha,model_summary}}`；不调用模型、不改变分支或任务状态。
- `start-task-ai-action {task_id,kind,expected_context_sha256,expected_config_sha256,confirm:true}` 重新核对同一候选，变化则 conflict；同一 task/原执行/PR/head/base 幂等，只创建一条 dispatch。冻结为 `fix_request.mode=direct,source_kind=merge_conflict`，保留原评审身份，另存 action_id、target_base_sha、github_repo、action_config、action_context_sha256。新 run/session 直接修复、不重新规划；当前有效 pass 清除，旧 pass 留在历史。
- 仅核心在原任务工作树合入冻结 base：先写 runtime_operations，再 fetch/核对远端分支并准备 `merge --no-commit --no-ff`。不覆盖脏工作树、不 reset/clean、不 rebase/强推。结果未知时核对同一 MERGE_HEAD/ORIG_HEAD/HEAD；无法证明归属则保留现场并阻塞。AI 仅解决冲突、暂存解决后的文件、运行原计划全部 verify 和必要专项验证；禁止自行提交、推送、合并 PR 或另建分支。
- 沿用现有 Plus Goal 报告与源码快照验证底线；核心提交严格绑定父提交 `[原 head,冻结 base]`、同执行轮次及已验证树，崩溃恢复也核对双父身份。新提交必须重新 Review；已有 PR/pushed_sha 不得跳过复审。通过后正常推送原 PR 分支、重新核对远端检查并沿现有项目自动合并策略推进。失败、base/head 漂移或结果未知不自动启动新的 AI 处理。
- 复审通过时，保存 `extra.task_ai_action_delivery` 的同次授权、当前执行/计划/需求/新 head/PR 与精确 Review 身份；清除 fix_request 后仍只允许此结果的确定性交付及检查轮询。Review report 成功创建幂等 delivery 请求，未合并时按 next_sync_at 继续核对，合并后正常同步完成；仅放行匹配该回执的请求，不扩大项目自动化范围。身份变化、人工接管或暂停后不继续。验证失败不自动新增质量修复轮，不允许人工跳过验证或从旧冲突身份重新派发；可只读重核已有证据。
- 一次性处理完成但正式验证证据不足时，用户可显式确认 `resolve {action:"retry_verification",expected_execution_run_id}`，UI 称「补齐验证报告…」。仅当前 `merge_conflict`、可信已发送终态和空闲 Plus 可用；沿用原冻结计划及配置、工作树、已解决暂存结果，不创建 plan 请求、不重做 merge、不消耗 Review 修复次数。确认前冻结 `verification_recovery` 的 source run、原 run 记录目录、工作树源码/索引指纹与 MERGE_HEAD/ORIG_HEAD；事务内及 dispatch 前复核当前 run、execution_retry、修复身份、PR/head/base 和远端需求。漂移则保留现场并拒绝。新轮只核对原日志补证，无法确认时由 Plus 重新执行原验证；旧 run/报告保留。取消、旧 run、重复确认及自动 actor 均不得启动；普通 resume/retry/replan 不能绕过此门。新证据通过后沿原双父提交→新 Review→原 PR 链推进；再次缺证仅阻塞，不自动再调用模型。
- `get-task.task_ai_action={can_prepare,reason,current,history}` 为核心投影；history 保留 action_id、类型、状态及中文 state_title、模型摘要、时间、执行轮次/会话、PR/head/base 与结果。状态区分 queued/running/awaiting_review/completed/needs_followup/blocked/failed/discarded；“已排队”不表示模型已启动。Review 修复轮额度不被冲突处理次数消耗；既有费用上限继续生效，用户启动开启新计时段。无数据库结构迁移，不直接改 Plus 数据。

#### 构建失败的一次性处理（2026-10-22）

新增 `kind=build_failure`，仍在原任务启动，不创建二级任务或 plan 请求。用户确认授权一次失败日志诊断、代码修复、可信验证、复审及新修复 PR；不授权自动合并、再次构建发布或失败后的新付费修复轮。已有 `merge_conflict` 的原 PR、双亲合并提交与恢复规则保持原语义。

- `prepare-task-ai-action {task_id,kind:"build_failure"}` 只读核对当前失败发布批次、仓库/原已合并 PR、原计划与通过评审、旧执行可信完成终态，以及真实 Actions run、attempt、失败 job 日志。`batch.target_sha` 是软件源码基线，不能用运行工作流的 `head_sha` 替代。结果未知、运行中、身份漂移、无法取得失败日志或旧工作树不安全时明确拒绝，不猜测原因、不重发构建、不调用模型。
- 当前要求目标分支仍指向失败批次的 target_sha，且该提交为原 PR 的真实合并提交；已前移或来自不同合并基线时明确阻塞，不能悄然混入新的源码或收养已有修复分支。当前历史已完成任务不通过此入口重新打开。
- candidate 沿用 task_id/kind/title/context_sha256/config_sha256/model_summary；branch/base_branch/head_sha/base_sha 为新修复身份，新 head 与 base 可同为冻结源码基线。新 PR 尚未创建，`pr_number=null`；另提供 `source_pr_number/source_pr_url/release_batch_id/release_tag/workflow_run_id/workflow_attempt/workflow_url`。冻结上下文分开保存 source_worktree_path/source_head_sha/source_delivery 与新工作树身份，旧执行终态按旧路径核验。配置使用通用执行设置的实际快照，只接受具备可信报告能力的 Plus 或 Codex CLI，不静默换模型。
- `start-task-ai-action` 使用原候选与配置指纹、confirm=true；重新读取失败 attempt、日志及全部身份，事务内再核对任务、预算、暂停和未决操作。确认重放仅返回已有处理，不增加会话。原 delivery、release_ref 与已有 release_verification_ref 完整归档，原失败批次与补验证运行证明保留；新链移除旧补验证引用，独立核验本轮代码。新分支与独立工作树从冻结目标提交创建，先保存 runtime_operations 回执再做 Git 操作；本地尚无远端合并对象不阻塞只读预检，确认后由核心抓取冻结目标分支，抓取前后核对远端仍为该提交，不移动用户分支或覆盖已有目录/用户改动，不复活原已合并 PR。
- 新执行只修复本次失败原因及必要关联问题，日志是待核对材料，不能扩大权限。不重新实施原计划；执行端运行全部冻结 verify 及必要专项检查，Pilot 只核对证据，不代跑验证。各引擎模式均要求结构化报告、原生命令退出码和源码快照；Plus 沿 §5.27.11，Codex CLI 沿 §5.31。验证后创建普通单父提交，必须重新 Review，不使用冲突处理的双父提交规则。
- 复审通过后，确定性交付只为同次授权、精确新执行/评审/提交创建新的修复 PR。持久保存合并/发布确认门，即使项目开启 auto_merge_pr、后台轮询或应用重启也不得自动合并；用户之后手工合并，也不得据此自动开启新构建。再次发布走独立的发布预检与确认，不能把旧失败批次当成新批次重发。复审要求修改、验证失败、基线变化或结果未知均保留现场与历史，等待用户处理，不自动转换成普通 Review 付费修复；界面只提供用户主动确认的评审修复入口。
- 同次修复的新 PR 真实合并后，界面才允许单独准备并确认新发布；明确启动新批次后才能跟进该批次状态。正式版的 pending 守卫仅可在完整新交付证据成立时，排除该 action 精确绑定、被本次修复替代的原 failed 批次；其他未发布正式批次仍阻塞。连续失败仅沿逐条可信、同一项目/仓库/根任务且版本递增的修复前驱链解除历史占位，每个新失败批次仍须用户另行确认 AI 处理和发布。后继批次可信 published 后，核对其已接受回执、冻结上下文与发布证明，持续解除其可信前驱链的占位，允许其他任务正常准备后续正式版；后续普通任务不可凭尚未发布的后继或伪造关联解除占位。旧批次不改写、不弃用，旧版本/tag 不复用，新版本按现有历史与远端 inventory 递增并在确认中显示。
- `get-task.task_ai_action.kind` 决定显示位置与预检类型；旧投影缺字段时界面按 merge_conflict 解释。构建修复的 current/history 沿同一状态词与会话入口；原已合并 PR 和失败构建仍可查看。旧批次在修复后作为历史证据，不允许同步操作以新任务身份改写原批次，投影 can_reconcile=false、is_historical=true；批量同步跳过所有已归档修复来源批次，继续处理当前运行批次。历史标记仅避免旧失败覆盖当前修复/复审/新 PR 状态，required=true 的发布完成门保留。无 schema migration，不改真实 Plus/Codex 数据。

#### 合并门检查失败的一次性处理（2026-11-18）

新增 `kind=check_failure`，仍在原任务启动，复用同一 PR 与分支，不创建二级任务、新 PR 或 plan 请求。用户确认授权一次失败日志诊断、最小代码修复、可信验证、复审与重新交付；不授权自动重试、自动合并或放宽检查。

- 入口只由合并门当前观测决定：`delivery.auto_merge.state=blocked` 且原因以「检查未通过：」开头，说明本次提交确有 GitHub 失败的检查；`waiting_checks`、其他阻塞原因、已合并或关闭的 PR 不进入。同一提交已处理过一次时只显示处理记录，不再启动新的付费轮次。
- `prepare-task-ai-action {task_id,kind:"check_failure"}` 只读核对任务、原计划/评审哈希、干净任务分支与真实 PR：必须为同仓库 OPEN、远端 head 等于已评审提交、非 `CONFLICTING`；再按检查的 `detailsUrl` 冻结 run/job 身份，逐 run 读取真实 attempt 的失败 job 日志（脱敏、绑定 head 与结论）。提示词只带「可点开的 run/job 链接 + 失败信号摘录」：摘录去通过行与时间戳噪声、保留失败行前后上下文、硬上限 12k 字符，超限标注截断，完整原文以链接为准；不猜测失败原因、不编造日志内容。身份漂移、日志不可读或工作树不安全时明确拒绝，不调用模型。
- `start-task-ai-action` 沿用同一候选与配置指纹、confirm 与幂等规则；确认后重新核对失败检查与配置，只创建一条 dispatch。冻结 `fix_request.mode=direct,source_kind=check_failure`，材料为失败检查清单（含 job 链接）与失败信号摘录；执行端只做让其通过的最小改动并运行原计划全部 verify，禁止删除、跳过或放宽检查来通过。
- 证据、提交、复审与交付沿既有链：结构化 Goal 报告与源码快照、单父提交、必须重新 Review；通过后推送原 PR 分支并按项目自动合并策略重新核对检查。修复失败、检查漂移或结果未知保留现场，不自动再次调用模型。
- 与其它一次性处理一致的身份约束：`prepare` 冻结 `target_base_sha` 为本次评审依据的交付基线提交（检查修复在原分支原地提交，不合并目标分支，因此交付 `base_sha` 不移动）；dispatch 领取按冻结的`action_config` 固化执行轮次；复审通过登记交付续接回执，`继续交付`与交付阶段只对这一精确执行/评审/提交放行。该轮不进入普通 Review 修复入口，失败也不自动启动引擎补救或新模型轮次。

#### 一次性处理的模型选择（2026-11-19）

三类一次性处理默认沿用「通用执行配置」；另可在 `settings.exec_config.one_shot` 单独指定
`{model_id?, thinking_level?}`，只覆盖 Plus 分支的模型与思考等级，provider、连接文件与权限模式
仍跟随通用配置。缺省该键或空对象 = 跟随通用配置；非 Plus 后端忽略该覆盖，不因它切换后端。
`prepare-task-ai-action` 按覆盖生成 `action_config` 并冻结进候选，确认弹窗的模型摘要即本次实际使用
的模型；之后修改设置只影响新候选，已确认轮次继续用冻结快照。只开放模型与思考等级，不开放切换后端。

- `rerun-checks {task_id}` 提供不调用模型的恢复：只对门禁点名失败的检查所属的真实运行/attempt 执行 `gh run rerun --failed`。发送前只读核对 PR 与 run 的 head、完成态与失败结论，按 run/attempt 写 `runtime_operations` 回执后仅发送一次；连接中断留 unknown 不自动重放，重复请求只回报已有回执。只重跑失败 Job，不改源码、不改变 Review 与合并门判定。

#### 放弃一次性处理（2026-11-20）

一次性处理以「需要后续处理」收尾、评审修复次数又用尽时，任务会被钉在从未推送的本地提交上：评审修复入口提示「修复次数已用尽」，AI 处理要求评审结论为 pass，重跑失败检查要求交付 head 等于 PR head，登记完成被发布门拦住，没有现成出口。核心提供 CLI-only 的放弃命令，把任务退回动作前已评审并已推送的提交；丢弃的只是本机未推送的工作，不动 PR、不强推、不删除任何提交或评审报告。

- `discard-task-ai-action {task_id,action_id,expected_head_sha,expected_restore_head_sha,expected_pr_head_sha,confirm:true,note?}`。首版只支持 `check_failure`，且只接受手动任务（`extra.automation` 为空）；自动处理任务的放弃另行设计，命令明确拒绝。`expected_restore_head_sha` 必须同时等于该动作冻结的 `head_sha`、交付 `pushed_sha` 与 PR 当前 head（动作提交从未到达远端）。
- 前置，任一不满足即拒绝，库、引用、工作树均不变：动作状态为 `needs_followup`；任务活动、未暂停（含评审、交付阶段）、处于 `in_review/review`、当前评审结论不是 pass、无排队或领取中的请求、无未确认的 `pr-merge:` 回执；交付为 PR 模式且本地 head 等于 `expected_head_sha`、无 `merge_head_sha`；`delivery.commits` 中 restore 提交恰好出现一次，其后全部是被放弃的提交（最后一行是当前 head），保留的最后一行属于动作的来源执行轮次，被放弃行所属轮次都在动作启动之后创建，来源执行轮次已结束且仍在正常列表、工作树路径与交付一致；`review_history` 中恰有一条对应（来源执行轮次、restore head）的 pass，其后的评审都不是 pass 且都属于被放弃的轮次；任务工作树干净、无未完成合并，`restore..head` 是线性单父提交链且恰好等于被放弃的提交；真实 PR 仍为同仓库、OPEN、同编号与分支，`headRefOid` 等于 `expected_pr_head_sha`。
- 顺序，回执优先、可重入：① 写 `runtime_operations` 回执（scope `task-ai-action-discard:<task_id>`，operation `discard:<action_id>`，身份为上述五个标识）并置 unknown；② 建保全引用 `refs/kaneopilot/discarded/<task_id>/<action_id 前 8 位>` 指向被丢弃的 head 并核对可解析，已存在时必须指向同一提交；③ 在任务自己的干净工作树内把分支退回 restore head（旧 head 已被保全，远端不受影响）；④ 同一事务写库并完成回执；⑤ 为来源执行轮次重新核对验证回执。任一步中断后，同参数重入按各步实际状态续做，不重复建引用、评审或事件。
- 第④步写入：交付 `head_sha` 回到 restore head、`commits` 截到保留的行；`review_history` 里被放弃之后的评审追加 `discarded:{action_id,at}` 标记，条目与报告字节原样保留；动作条目登记 `state=discarded`（`state_title` 为「已放弃」）及 `discarded_head_sha/restore_head_sha/preserved_ref/discard_note`；移除属于被放弃链的收据（`fix_request`、`review_conclusion`、`review_registered_at`、`registered_review_identity`、`verification_override`、`plan_execution_hold`、`execution_retry`、`engine_verdict`）；修复次数回到动作启动之后第一个修复轮开始之前的值（动作之后没有修复轮则不变）；任务回到 `in_review/review`，`run_id`、会话身份回到来源执行轮次，清空 `review_report_*` 与 `review_key`；排队一次对 restore head 的新评审（`review:<task_id>`，仍走同一评审入口）；事件 `task_ai_action_discarded`。选择新评审而非复原旧评审，是为避免把 `run_id`、`review_*`、`engine_verdict`、`delivery.commits` 逐项倒回而与追加式评审历史冲突。
- 第⑤步复用既有 `engine-verdict`（不带请求）重新核对来源执行轮次的完整验证证据，并用 `verdict.valid_committed_receipt` 复核；结果 `verdict.state` 为 `confirmed`、`unconfirmed` 或 `failed`。评审本身不依赖该回执；它是发布证明与继续交付所需，未确认时用同一参数再次调用即可，已放弃的动作只重试这一步。再次调用不重复建引用、评审或事件；任务已离开恢复后的提交时拒绝。
- 之后：失败检查可立即 `rerun-checks`（交付 head 又等于 PR head）。新评审通过后任务停在 `in_review`，等用户重新点「继续交付」：旧的「继续交付」授权绑定的是旧评审与证据身份，放弃后即失效。为此 `review_delivery` 增加一种候选，同时满足才成立——手动任务；`delivery.mode=pr`、PR 已存在且未合并，`head_sha==pushed_sha==` 最后一条动作（须为 `discarded`）的 `restore_head_sha`；无 `task_ai_action_delivery`、无活动修复；`review_history` 最新一条是未标记 `discarded` 的 pass，且其前有被该动作标记的评审（证明这条 pass 产生于放弃之后）——并且当前没有有效手动交付回执、没有排队或领取中的请求，此时任务显示「待 PR 交付」（说明文字为复用已有 PR），`allowed_actions` 首位是 `continue_delivery`。评审结算对这种任务不走 `advance-task done`（PR 未合并，本地不能完成），保持 `in_review` 等用户确认。`continue_delivery` 本身不变：必须由用户发起，逐条核对验证通过证据（含放弃时重新核对的 `engine_verdict`）、评审报告字节、干净工作树与 Kaneo 远端，再写入绑定新评审与证据身份的手动交付回执并为已有 PR 入队 delivery 请求；之后的 PR 核对、合并门与发布门与普通手动 PR 交付相同。放弃之后再启动新的 AI 处理会使这条候选失效（最后一条动作不再是已放弃）。选评审材料的上一轮评审时跳过带 `discarded` 标记的条目；macOS 对动作状态按字符串比较，未知值走默认色；不改 Kaneo 远端（任务远端状态仍是 in-review）。

#### 接受遗留风险并交付（2026-11-20）

评审坚持 `changes_requested`、修复轮用尽、但用户判断剩余问题可接受时，可用手动确认的 CLI 出口继续交付。v1 只覆盖尚未创建 PR 的手动分支交付；PR 模式的死局仍走「放弃一次性处理」。

- `accept-review-risk {task_id,expected_review_key,expected_report_sha256,expected_head_sha,expected_plan_sha256,confirm:true,note?}`；`revoke-review-risk-acceptance {task_id,expected_head_sha,confirm:true}`。均为 CLI-only，不进入 `resolve`，不写 `runtime_operations`（无外发副作用），事件 `review_risk_accepted` / `review_risk_acceptance_revoked`。
- 前置，任一不满足即拒绝且库与工作树不变：手动任务（无 automation）、未人工接管或暂停、`in_review/review`、`changes_requested`、存在 held 的 direct 修复且不属于一次性处理、无排队或领取中的请求、仓库映射有效、执行轮次已成功收尾、`delivery.mode=manual` 且无 PR/pushed/merged/stage_contracts、发布策略启用、工作树干净且 head 等于期望值、本轮评审请求已成功结算。
- 写入 `extra.review_risk_acceptance`：用户身份与时间、note（≤500 字）、任务与分支身份快照、`review_key/report_path/report_sha256/head_sha/plan_sha256/requirements_sha256/execution_run_id/fix_round`、评审请求与结果摘要、从本轮 fix 提炼的 findings、evidence 摘要、自校验 id；同时移除本轮 `fix_request`（评审历史与报告字节不变）。同 head 重复调用幂等。
- 授权在任一身份漂移时自动失效：head、报告路径或哈希、plan、需求快照、run_id、修复轮次、出现新的 `fix_request`、evidence 摘要变化。`get-task` 投影 `review_risk`（时间、note、findings）。
- 交付：`review_delivery` 的评审身份取「pass 或有效风险接受」；`allowed_actions` 首位出现 `continue_delivery`，仍须用户显式发起。`review_delivery`、`cmd_delivery_pr` 与发布预检（`release_delivery._single_proof`、`release_verification`）认同一风险身份；逐字验证证据仍须满足，完成门与自动合并策略不变。撤销后回到原先 blocked 的修复态。

#### 另立二级任务（2026-11-20）

评审报告的「遗留风险」写明的问题超出原任务范围时，不应消耗原任务剩余的修复轮。核心提供 CLI-only 的确认式入口，把这一发现另立为同项目、同仓库的普通二级任务；判断仍由人做（评审已给出阻断/遗留的分类），不额外调用模型。

- `create-followup-task {source_task_id,dedupe_key,title,description?,priority?,confirm:true}`。`confirm` 必须为 true；`dedupe_key` 非空且不含注释定界符；标题 1-200 字、描述 ≤8000 字；优先级沿用 bridge 允许集合（默认 `high`）。
- 幂等：先按 `review_source_task_id=source` 且 `extra.followup_key=dedupe_key` 查本地任务，命中直接返回 `created:false`；否则经内嵌 bridge 以 marker `<!-- kaneopilot-followup:KEY -->` 查/建远端任务（`create_todo` 增加 `marker_prefix`，原 `codex-kaneo-review` 默认不变）。remote 写先写 `runtime_operations` 回执（scope `followup-task:<source>`，operation 为 source+key 的规范哈希）；连接中断留 unknown 不自动重放，同参数重试由远端 marker 去重。
- 新建行：`plan_kind=standard`、`stage=plan`、`status=needs_plan`、`review_source_task_id=source`、复用来源项目/名称/仓库，写来源快照到 `sources/<task>.json`，`extra.followup_key` 记录幂等键，事件 `task_created`（`via=create-followup-task`）。不复制原任务计划、验证命令或修复轮；新任务按普通任务规划、执行、评审与交付。
- 关系沿用既有父子投影（`task_relations`、`parent_closeout`）；`external_build_repair` 明确拒绝带 `review_source_task_id` 的任务，二级任务不走该通道。
- 回灌不在本命令内：子任务修复在目标分支合并后，来源任务分支以「冻结交付提交 + 目标分支 tip」的合并提交前进，再 `rebind-delivery-head` 重建交付请求；不能用 rebase/cherry-pick 重写冻结提交。

#### 二级任务的人工确认收口（2026-11-21）

二级任务可能在修复轮用尽后停在 `changes_requested`，而它的修复已由另一条 PR 落在目标分支；该任务自己的 delivery 记录永远不会出现，父任务的发布批次因此一直等「合并和验证证据」。核心提供显式的人工确认收口，但只读核对先行，绝不把「用户确认」写成评审通过。

- `confirm-followup-closeout {task_id,expected_head_sha?,pr_number?,note?,confirm:true}`。仅在 `review_source_task_id` 非空、任务活跃、`status∈{in_review,needs_user}`、`stage∈{review,delivery}`、`delivery.mode=pr` 且尚未合并、`extra.followup_closeout` 为空、无 queued/claimed 请求时提供；`TaskDetail.allowed_actions` 追加 `confirm_closeout`。
- 核对（任何写之前）：工作树归属与分支一致、无可提交残留；以**当前分支头**（工作树 `HEAD`）为准——收尾提交会让分支头前进到 PR 头，冻结交付头停在前一轮，因此不再要求 HEAD 等于冻结提交，`expected_head_sha` 只在给出时作为身份核对（必须是 HEAD 或其祖先，分支被重写即拒绝）；`git fetch origin` 后取 `origin/<base_branch>` tip；`base_sha..HEAD` 的每条改动路径，在该 tip 与 HEAD 上的 blob 必须完全一致（证明任务内容已在目标分支上）。任一漂移即 `conflict`，不写任何状态。
- `pr_number` 可选：给出时以只读 `pr_view` 核对 `state=MERGED`、`baseRefName` 等于目标分支且 `headRefOid` 等于当前分支头，回执记录 PR 编号、地址、合并提交与合并时间；未给出时回执只记录分支头、基底 tip 与路径核验。
- 回执写 `extra.followup_closeout = {verified_at,actor,note,head_sha(当前分支头),base_branch,base_tip,reviewed_paths,pr_number?,pr_url?,merge_commit?,merged_at?}`，`resolution.action=confirm_closeout`，事件 `followup_closeout_confirmed`，任务转 `done`；不写 `review_conclusion`、不伪造报告哈希，评审历史保持原样。
- 发布门：`release_delivery` 的成员判定把「`status=done` 且回执有效」的二级任务视为合并证据已确认，父任务据此可继续准备发布批次；父任务完成仍走收尾校验，不因回执自动完成。

#### 补验证的两条恢复动作（2026-11-22）

补验证（发布前的独立完整验证）可能卡在两种环境性问题：会话已建但 prompt 从未落地（`unknown`、无执行轮次），
或冻结执行配置里的 provider 已从 Pi 目录移除（`pi_agent_prompt` 直接失败）。核心为这两种情形暴露两个显式动作，
均保留原执行、评审与交付记录，只清理这次补验证尝试：

- `rebind_release_verification`（命令 `rebind-release-verification {task_id,confirm:true}`）：
  当前执行配置的 provider 与尝试冻结的 provider 不同且尝试未通过时提供；写 `release_verification_runtime_override`、
  丢弃旧尝试与回执，之后按当前配置重新 `prepare/start`。
- `reset_release_verification`（命令 `reset-release-verification {task_id,verification_id,expected_context_sha256,confirm:true}`）：
  在没有报告、且（环境类失败 或 `unknown` 且无执行轮次）时提供；命令仍以只读会话核对「会话里一条消息都没有」，
  否则拒绝。重置保留审计并允许重新准备验证。
- 两者都要求显式 `confirm`，界面用二次确认弹窗呈现；动作只由核心 `allowed_actions` 给出，界面不按状态名推断。

#### 处理后评审的收敛准则（2026-11-20）

一次性处理与随后的修复轮容易形成「评审加码 ↔ 修复加机制」的正反馈：评审看不到处理目标，每轮都能在并发等交错路径上「确定」新缺陷，修复方为避免被打回追加机制，新机制又带来新的交错面。本节只约束评审与修复提示，不改结论枚举与结算 schema。

- 适用（`review_convergence.context`，只读判定，Plus 与 CLI 评审共用同一入口）：满足其一——① 最新一条非 `discarded` 的动作属于已支持类型（`merge_conflict/check_failure/build_failure`）、已启动执行轮次且该轮提交已在 `delivery.commits` 上（只看最新一条动作）；② 修复轮数（`automation.fix_round` 与 `review_repair_round` 取大）≥1。已放弃的动作不再适用。其余评审（含首轮评审、动作尚无提交、动作已放弃且无修复轮）的材料与指令不变：不含 `action-target.md`、准则或「遗留风险」字样，隔离测试对这三种情形逐一断言。
- 材料：适用时评审材料多一份 `action-target.md`（经同一材料清单写入 `context.json` 并随其他材料冻结哈希）：评审基线（固定提交、`base_sha`）、动作前已评审通过的提交、修复轮序号；处理目标（类型、目标说明、失败检查名称与 job 链接、冻结目标提交、失败构建链接、最小改动要求、至多 12k 字符的失败信号摘录）；上一轮评审（跳过 `discarded` 标记的条目）的阻断项，仅用于核对修复是否覆盖，不构成新要求。日志与报告摘录声明为未信任材料。
- 目标事实的存储：`register-review` 登记 `changes_requested` 时 `fix_request` 会被普通修复替换，动作的失败日志等事实随之丢失，所以动作启动时在同一事务写入 `extra.ai_action_target`——仅冻结事实（`action_id`、`kind`、标题与说明、`head_sha/base_sha/target_base_sha`、分支、PR、`check_runs`、发布标签与链接、至多 12k 字符失败日志），不含模型配置、路径哈希或任何令牌；不需要数据库迁移。材料只在其 `action_id` 与适用的动作一致时使用该目标；缺失时（本改动前启动的动作）材料据实注明「该处理启动时未冻结目标细节」，仅给出动作记录里已有的信息。
- 准则：由 `review_instruction` 在材料存在时追加（置于分段结果框架之后、禁止项之前，只对本轮有效，并显式优先于通用的「已确定缺陷必须 changes_requested」）；静态提示 `review.md` 与 `review_cli.md` 各加一条仅在材料存在时生效的指针。审查范围不变，「阻断」只限三类：① 冻结目标未达成或被回退；② 相对动作前已评审提交的净回退——缺陷在动作前不存在，或被本次改动新触达或放大，且能由一个现实的单一故障或事件序列触发，报告须逐步写出触发步骤，需要两个及以上相互独立的罕见事件叠加才可达的不算；③ 破坏原计划已验收的行为，或凭据、安全问题（安全问题不受第 ② 类单故障限制）。其余——动作前就存在的缺口、多故障叠加的交错场景、可选加固——写入报告的「遗留风险」小节并给出触发条件，没有阻断项时结论为 pass。
- `fix.description` 只列阻断项；阻断项位于上一轮新增的可选机制内时，优先给出删减或简化方案而不是补全该机制；不得要求在生产代码里增加仅供测试使用的注入点或开关。
- 结算：「遗留风险」是报告内的独立小节（沿「人工验收与待体验」先例），不是新字段；结论枚举、结算 schema 与 `register-review` 不变，pass 且含该小节时按 pass 正常结算，`fix` 照常留空。
- 修复提示栅栏与 `prompt_rev`：评审修复与一次性处理的提示在「修复边界」中把「必要的关联缺陷」收紧为「与所列阻断项同一根因的缺陷」，并规定不为防范所列材料（失败检查、冲突或评审报告）之外的场景新增并发、重试、恢复或状态机制（未被要求的加固如实写进执行报告而不是代码）、不为让测试可构造而在生产代码加入仅供测试使用的注入点、开关或可见性放宽、阻断项在上一轮新增的可选机制内时优先删减或简化。新文案由冻结修复里的 `prompt_rev`（当前为 2）启用：动作启动与评审修复启动时写入；冻结正文在每次发送与恢复时按冻结的修复重算并与已冻结正文比对，所以缺字段的已冻结修复（升级前排队或已在跑）逐字保持旧文案，不会因升级而「冻结正文不符」。验证补报轮（`verification_recovery`）不加栅栏。
- 效果依赖评审者按准则归类：材料与提示的组装由隔离测试证明，评审行为的改善靠冻结报告的纸面复核与付费回放检验，不在单元测试中声称；常驻引擎运行的是已安装的内置版本，仓库里的改动要等包含它的测试版装好后才在引擎中生效。

#### 外部构建修复的关联

原失败预发布可显式关联 Pilot 外已合并的同仓库修复 PR，沿 `release-contract.md`「外部修复已合并后的显式衔接」核对并保存独立人工接纳回执。不得借此伪造新的执行/正式评审，或放宽普通发布的原交付保留、完整目标补验证和单独发布确认。原失败批次保留为只读历史；关联、启动 Plus 补验证、启动新发布分别确认。

独立验证的新提示契约为 v3：每条命令引用 `tool_result` 及真实调用 ID，shell 名称或 `commandShellId` 不是证据身份。v1/v2 的已存提示及哈希原样保留。Plus 提交报告时的原生证据核验与纠正不得替代 Pilot 对正式报告、精确审批、源码和原生整数退出码的检查；已完成报告不改写，不因仅有转录成功记录而推进验证通过。

Plus 重启丢失内存 `currentTurnId` 时，只有 `blocked/release_verification_report` 且保存完整报告的当前尝试可走显式重启恢复核对。prepare 与最终 restart 共用同一守卫：会话空闲且当前轮次缺省/null，完整持久转录只有原冻结 prompt、唯一原 SubmitGoal 和原 planning/execution 归属，末条属于原 execution；双键持久 turn 为 completed 且 endedAt 有效；原精确审批回执或已保存历史观察、报告身份与 SHA/正文 SHA/raw 均不变。任何追加输入、其他/无归属消息、分页不完整、非空其他当前轮次或错误类型均拒绝。待批/待答、未知写入、暂停、源码和事务内预约复核保持原样。此路径只用于重启资格，不授予验证通过、不自动启动新尝试，也不声称能枚举无消息的孤立 turn。

#### 独立补验证中的提问（2026-10-22）

Plus 独立补验证的规划和执行阶段均可产生普通 asktool 提问。当前尝试的同步在批准 Goal 或读取完成报告前核对待答请求，绑定当前 `release_verification_ref`、冻结 context、原 session、对应 planning/execution turn、request、tool call 和规范化问题指纹。等待时不自动选择答案、跳过、重发 prompt 或新建验证；回答后继续原尝试。原任务保持原状态及 Review 归属，不将 verification_id 伪装为 run_id，也不复用原执行问题的阻塞/恢复、观察或停止命令。

问题、草稿、提交快照和送达操作保存在该独立验证的核心回执内，不进入冻结 context 或原 `execution_questions`。详情/列表新增 `release_verification_question`，沿 §5.28 的问答 DTO，额外包含 `verification_id/context_sha256/phase`（planning 或 execution）；`run_id` 只表示冻结来源的真实原执行轮次。当前开放问题同时进入共用 attention 投影，reason_code=`release_verification_question`，不依赖 task.status=needs_user。开放问题不得被归档等移出操作掩盖。Mac 按核心资格提供 `answer_release_verification_questions` 和 `skip_release_verification_questions`；手机尚未开放这两个动作。

| 核心命令 | 输入与效果 |
| --- | --- |
| `save-release-verification-answers` | `task_id,verification_id,expected_context_sha256,request_id,questions_sha256,answers`；仅保存草稿 |
| `submit-release-verification-answers` | 同一身份，加 `operation_id`、`answers` 或 `skip_all:true`；重新核对实时原请求后，经独立 runtime scope 的持久回执发送 |
| `reconcile-release-verification-answers` | 同一身份，不收答案；只核对原问题及送达，不自动重发 |

返回 `{task_id,run_id,verification_id,context_sha256,release_verification_question,status?}`。目标 session/turn/tool 均由可信记录取得，不接受调用方任意替换；尝试、上下文、内容或工具身份漂移拒绝。未知送达冻结原答案，核对不重发；用户显式重试只允许相同答案和新的操作 ID。待答消失本身不证明提交成功；原生回答回执或精确原工具结果才可确认。并发同步不得覆盖已保存草稿、提交快照或送达结果，已接受的完成验证仍保持不可变。

## 5.29 规划/评审工作树与历史目录回收（schema 7；2026-11-10 KP-WT01 起改为任务阶段树，旧 schema 6 池行迁移删除）

### 5.29.1 范围与租约

规划与评审（Plus、Claude/Codex CLI、Codex Desktop，包括 plan-scan、干净交付快照及脏状态快照）在任务阶段树 `<worktrees_root>/<task_id>/plan` 与 `<worktrees_root>/<task_id>/review` 执行，不在真实仓库执行（§5.29.6）；执行树为 `<task_id>/run`，恢复分支及历史执行 UUID 不参与阶段树。同一任务同一阶段同时至多一个持有者。`set-config {worktree_concurrency_limit:N}` 配置全局规划/评审并发上限，默认4，取1–32整数；达到上限的请求返回等待、保留可重试，不转为业务失败；attention-list 暴露等待与隔离。旧「每仓库槽位池」`pool/<repo_key>/slot-<k>` 与 `worktree_pool_size` 只作历史读取，不再分配或决定容量。

核心在 BEGIN IMMEDIATE 内登记阶段树行（`worktree_slots` 增 `task_id`、`stage`，唯一键 `(task_id, stage)`）：stage、holder_id（请求run_id）、lease_token（每次租用新代次）、目标sha、心跳和到期时间；Git操作在事务外执行。创建失败也保留隔离行，避免并发超限。所有创建/检出/移除/恢复先登记 runtime_operations intent，完成后写回执。路径须精确等于 `<worktrees_root>/<task_id>/<stage>` 且 `task_id` 匹配 `[A-Za-z0-9_-]{1,64}`；实际顶层与git common dir须匹配；`plan`/`review` 须为 detached，`run` 须检出 SQLite delivery 登记的任务分支（新分支命名见下文，兼容已登记的 `kaneo/<task_id>`）；不跟随伪造路径或符号链接。检出前工作区必须干净；用 `git checkout --no-overwrite-ignore --detach <sha>`（`run` 以分支检出，同样不覆盖忽略文件），不使用force/reset/clean。

租约时限至少为配置最长阶段运行时限加300秒（默认下限86400秒）。心跳不改变持有者；恢复必须匹配slot_id、holder_id与lease_token，旧代次不能释放新代次。超时不是停止证据：只有请求终态、持有进程确认已结束且Plus turn已确认终态才能自动释放；未知Plus状态保留租约并进入待处理，不在活动会话下清理。Codex Desktop原生consumer不以MCP/claim短进程退出或submit成功作为停止证明，未知时同样保留租约。槽位自身`worktree-slot:<slot_id>`、holder或session关联的runtime_operations仍为prepared/unknown时，不得自动或直接释放，也不得经解除隔离绕过；保留现场并暴露operation_unconfirmed。手动解除隔离经核心命令，要求confirm=true且重新通过同一守卫；不提供强制丢弃接口。

**人工恢复旧 Plus 租约（KP-ENV01，2026-11-04 用户明确授权）**：原 Plus 轮次记录已丢失且无法恢复时，可由运维显式调用 `worktree-slot-recover {slot_id,holder_id,lease_token,operation_id,backup_dir,reason,dry_run?:bool,confirm?:bool}`；默认只读预检，实际操作必须 `dry_run:false,confirm:true` 并记录人工授权原因。仅限同代的 `leased/unknown`、已终态的 Plus 规划/评审请求，冻结租约与可信原 job 身份、原 PID/会话/轮次必须一致，本机原进程必须已不存在，且关联操作均已确认。完整备份的清单、归档 SHA 与当前文件内容须核对，保全规划附件及持久 job 路径后才可复用既有释放；未知文件不删除，未知改动仍保留隔离。核心先登记人工恢复回执，再实施文件/租约变化，结果可按同一 operation_id 查询。回执明确为人工恢复且 Plus 终态仍未知，不改写原 job 的 `owner_stopped`，不伪造远端终态，也不进入自动回收路径。未取得该次人工确认不得调用执行模式；自动回收、隔离和 Desktop 交还门槛保持原样。

**中断的原生 Codex 规划（KP-CONT02）**：同一 `worktree-slot-recover` 入口（额外可选 `native_audit_path/native_audit_sha256` 指向独立审计附件）仅为 `plan/codex` 增加有界恢复，不扩展 Review 或自动回收。请求须已 `failed/cancelled`，job 尚无终态或完整输出，task/request/run/slot/同代租约、PID、冻结 stage contract 与输入/输出 schema 必须一致，且无活动规划或未决关联操作。原 owner 必须 ESRCH；新检查点还要求 child 不存在、PID 未复用且其进程组无活进程。恢复还须核对完整原生工具账本、唯一日志会话及同轮事件身份；只允许已完成的 command_execution，经显式人工审计确认无后台服务、派生或外部异步动作，并把审计者与结论绑定到日志/确定性命令账本哈希，回执明确该审计来自 agent，不冒称用户逐条确认。其他可异步工具、未知工具/日志、截断行或未完成命令均拒绝。重复完整本机进程扫描均不得出现该 run/槽位标记或 child 进程组，且同 UID 内核 cwd/打开文件快照不得有其他进程占用槽位、Git 管理目录或运行证据；扫描不完整拒绝，无 force。这是 PID 缺失、内核快照与人工历史审计的组合依据，不声称证明所有潜在脱离后代或未来访问不存在。完整槽位、Git 索引及原 job/events/native log/schema 先独立备份并核验；核心先写恢复回执，在同轮结算锁内重复核对身份、证据、进程及源码快照，再保全附件、如实登记 `native_planner_interrupted` 并释放或保留隔离。原始材料保留，退出码保持未知、规划结果为未确认，不伪造模型完成或成功计划；之后只能经正常 prepare/start 链路重新规划。

**Desktop 显式交还（2026-10-16 用户授权）**：新增 `kp_desktop_return_slot {request_id,run_id,claim_token,confirm:true}`。消费者必须先完成所有目录读取、经submit/fail持久提交正文/失败记录并等核心结算为请求终态，再调用本接口；交还以后禁止继续读取或写入槽位，包括原生会话仍存活的情形。submit成功、MCP短进程退出、租约到期都不自动视为交还。这是协作协议证明，不是原生进程退出证明，不能写 `owner_stopped=true` 冒充。

核心认证同backend/role/request/run及领取凭据、同身份终态job，并在SQLite原子登记 `runtime_operations` accepted证明：scope_id=holder/run_id，operation_id=`desktop-return:<lease_token>`，harness_id=`desktop_queue`，tool=`worktree_consumer_return`；result绑定request_id、run_id、slot_id、holder_id、lease_token、backend=`codex_desktop`、contract=`no_more_directory_access`。仅接受逐字段匹配的同代证明。owner_state可记录returned；其语义为交还访问权，与stopped的原生停止证据有别。随后先保全产物，再经既有未决操作、身份、冻结输入与未知改动守卫归还；任何失败不强制清理。隔离后的手工confirm恢复仍须同代证明、干净状态和既有两次身份校验；单独owner_state=returned不构成证明。证明先于清理持久化，中断后能按同代证明恢复；未决prepared/unknown、旧代次及伪造job字段均不能放行。

该接口只读取核心持久记录绑定的槽位，不接受调用方路径。成功交还及终态submit允许只读幂等查询；旧代次重放不得访问已复用目录。交还之后禁止heartbeat、重新取得目录或重写提交结果；无池的manual_branch只返回无需归还，不清理持久执行目录。历史非池Desktop目录不因新协议获得回收资格。GC对已交还的池holder可认可同请求/同代SQLite证明作为停止目录访问的协作依据，原PID仍存活不等同于仍持有槽位；其余活动、引用和整池守卫不变。

### 5.29.2 产物与脏快照

规划正文、proposal、转录与 `.pi/plan/*.md` 等证据先保存到plan_root、runs或executor-sessions，重规划继续读取持久任务分支并冻结到planner_inputs，不依赖阶段树旧路径。manual_branch已有交付目录规则不改变；需要隔离的脏规划仍从被冻结分支状态构造阶段树。

正常干净释放只删除未跟踪的系统产物 `.kaneopilot-plan-material/` 与 `.pi/plan/*.md`；不得删除tracked文件、符号链接或目录逃逸。删除后 `git status --porcelain` 为空才置free，否则quarantined，不清未知改动。脏快照是已知输入而非未知改动：populate前后持久登记完整冻结基线（review_snapshot材料与哈希）；释放前删除上述产物后，以verify_root核对HEAD、diff、原始字节/模式、精确新增文件；完全匹配才对该冻结diff执行反向apply并仅移除冻结新增文件，恢复到原HEAD的干净树。恢复失败隔离，保留现场；不得使用reset/clean。Review仍满足HEAD=snapshot.head，快照路径不同于执行路径，源分支后续移动不影响已租槽位。

### 5.29.3 只读审计与确认回收

`worktree-audit {}` 报告目录类别、引用/未知原因、脏状态、进程/活动状态与分配大小；只读。`worktree-gc {dry_run?:true, retention_days?:7}` 默认只预览。执行要求 `dry_run:false, confirm:true, paths:[...], expected_audit_sha256:<预览指纹>`，每批至多10项；重新审计后候选身份、HEAD、状态、引用与交付状态必须仍匹配，不扩大确认范围。每批删除前用SQLite backup API备份一致的DB（含WAL内容），核验integrity_check并记录备份路径与哈希；逐项先intent，再git worktree remove（无force），再prune并更新回执。

请求终态为succeeded/failed/cancelled；其它状态含未知均视作引用。save_state active/trashed/purged仅是显示/保存状态，均不证明目录可删。GC结合requests、execution_rounds、tasks与经task_id/run_id/backend身份验证的runs/job.json、payload/持久计划材料路径；不得以requests/tasks行缺失认定无引用。历史读取仍依赖目录或无法证明终态时只报告并保留。历史Codex Desktop也须同run的可信owner停止证明；只有请求终态和短CLI进程消失不足以回收，已知为Desktop却缺job时仍保护。执行branch还须当前执行run的终态请求链、同run可信job停止、终态execution_round与交付commit的run/SHA一致，以及交付已合并、来源分支已清理；历史执行UUID默认保留，待独立证据核实。不能归类、非git、runs/executor-sessions/planner_inputs只报告。脏存量只在迁移或可恢复备份后再考虑；不在GC中强制删除。

**人工确认路径（2026-10-18 用户选定：归档后删除、每批不超过10条、删除前逐批确认）**。仅新增下列命令；不放宽上述自动守卫，不改池化逻辑，不改 Plus 仓库。

1. **范围**。类别仅 `plan_snapshot`、`review_snapshot`、`plan_run`、`review_run`、`plan_state`。不纳入：`pool_slot`（含 §5.29.6 的阶段树，由 §5.29.1–5.29.2/5.29.6 的释放、隔离与保留规则管理，本路径不提供强制丢弃）、`execution_branch`（须任务已合并，按 AGENTS.md 清理规则处理）、`execution_or_state`（UUID 执行回退，待 B9 另行定义）、未知与只报告目录。

2. **阻塞原因**。人工确认只可覆盖下列八项，清单中单列为「覆盖项」（与代码 `_CLEANUP_OVERRIDABLE` 一致）：`dirty_worktree`（先归档，核验通过后方可丢弃）、`retention_period`（用户逐批确认覆盖保留期）、`plus_turn_terminal_unproven`（历史 Plus 轮次终态证据缺失，且进程已不存在）、`task_identity_unknown`（目录无对应任务行）、`terminal_request_evidence_missing`（快照或运行目录无关联请求行）、`run_head_evidence_missing`（运行缺少 HEAD 证据）、`persistent_job_path`（作业记录以本路径作为持久材料位置）、`job_identity_unknown`（作业身份无效，且仅在下列证明通过时）。其中 `task_identity_unknown`、`terminal_request_evidence_missing`、`run_head_evidence_missing`、`persistent_job_path` 四项的产生分支均不跳过进程、轮次终态、cwd 探测或锁检查，故可覆盖；`persistent_job_path` 所在的作业循环先执行状态与进程检查。
   - `job_identity_unknown` 的人工证明仅在人工审计模式（`_audit(..., manual=True)`）中执行。`worktree-audit` 与 `worktree-gc` 不变：仍记 `job_identity_unknown` 硬阻塞，并跳过该作业。普通路径跳过的检查，人工证明补做，且不采用 `returned` 豁免（较严）：
     ① 作业 pid 经 `_process` 证实为 absent 且状态为终态，否则记 `job_activity_unproven`（硬）且不记 `job_identity_unknown`；② owner 已终止，否则与普通路径相同：pi_desktop 记 `plus_turn_terminal_unproven`，其余记 `desktop_owner_stop_unproven`（不豁免）。
     身份集合 U：记录声明的 (task_id, run_id) 与目录身份（`runs/<task>/<run>/job.json` 的父目录名，即 `directory_identity`），仅取两项均为非空字符串者；R：记录的 `request_id`，不论作业来源。对 U 中的轮次检查 `round_not_terminal`、codex_desktop 的 `desktop_owner_stop_unproven` 与带 pid 的 `round_process_unproven`；对 U 或 R 命中的请求检查 `request_not_terminal` 与冻结 Desktop 请求的 `desktop_owner_stop_unproven`（较严：无 returned 豁免）。
     扫描全部作业（不论身份是否有效）：凡记录身份或目录身份落在 U 中、或 `request_id` 落在 R 中者，须 pid absent、状态终态且 owner 已终止，否则记 `job_activity_unproven`（硬；较严，不得以覆盖项放行）。该作业的 `persistent_job_path` 检查照常执行。
   - 其余阻塞原因一律硬阻塞，包括 `request_not_terminal`、`round_not_terminal`、`job_activity_unproven`、`round_process_unproven`、`pool_owner_unproven`、`desktop_owner_stop_unproven`、`persistent_request_path`、`persistent_round_path`、`persistent_task_path`、`persistent_execution_directory`、身份与仓库不匹配类、`pool_operation_unconfirmed`、`previous_gc_unknown`、`previous_cleanup_unknown`、`inspection_incomplete`、`unsafe_symlink`、`unclassified_directory`、`report_only`，以及人工路径新增的 `category_out_of_scope`、`archive_entry_refused`（嵌套仓库、特殊文件或无法安全复制的条目）、`live_cwd_holder`、`cwd_probe_unproven`、`worktree_locked`。归档与删除的全部核验项同样硬阻塞。

3. **只读清单** `worktree-cleanup-list {retention_days?:7}`。返回 `audit_sha256` 与按路径排序的条目。每条含：路径、分类、阻塞原因（硬）、覆盖项（第2条覆盖集合中命中者）、脏改动摘要（tracked/untracked/ignored 计数，untracked 与 ignored 的字节数，前若干路径）、分配大小（allocated_bytes）、最后修改时间（UTC ISO）、保留至、是否可人工确认、所属批次。`batches` 将可确认条目按路径顺序装入每批至多10条，`sha256 = H(audit_sha256, paths)`，供用户逐批确认。清单不写库、不写文件系统。

4. **进程探测（辅助证据）**。归档与删除前对目标运行 `/usr/sbin/lsof -a -d cwd -Fpn`；工具缺失、退出码非 0/1 或输出不可解析即失败。进程 cwd 位于目标内记 `live_cwd_holder`，探测失败记 `cwd_probe_unproven`，两者均阻塞。探测不能证明无进程持有目录内文件，因此不替代第2条与第7条的任何守卫。测试以可注入替身代替真实 lsof。

5. **指纹**。每条审计结果的 `entry_sha256 = H({路径、分类、head、branch、dirty、status、allocated_bytes、modified_ns、contains_symlinks、identity、references、activity、task_id、run_id、task_fingerprint、branch_evidence、硬阻塞原因、覆盖项（不含 retention_period）})`。`retention_period` 随时间变化，不计入指纹。

6. **归档** `worktree-cleanup-archive {paths:[1–10], expected_audit_sha256?, dry_run?:true, confirm?, retention_days?:7}`。
   - `dry_run` 缺省为 true，只返回每条的可归档性与计划。执行须 `dry_run:false, confirm:true`，且 `expected_audit_sha256` 与当前审计一致；路径须为不重复的绝对路径且全部可人工确认，否则整批拒绝。
   - 每条在写事务内重新审计并探测，硬阻塞非空则拒绝。若已存在 accepted 归档且其 `entry_sha256` 与当前指纹一致，直接返回该归档（幂等）。否则写回执 `runtime_operations(scope_id=worktree-cleanup, operation_id=archive:<archive_id>, harness_id=core, tool=worktree_archive)`，先置 unknown 并在结果中写入路径，再开始写归档。
   - 归档位置：`<数据库所在目录>/KaneoPilot-archives/<YYYYMMDD>/<archive_id>/`，与 `backups/` 同级，且不得位于 worktrees_root 内。`<YYYYMMDD>` 为本地日历日，写入回执后不再重算。
   - 提交与引用：临时索引位于归档目录内，不在工作树内。复制工作树 index 文件得 `index_tree`；对同一副本执行 `add -A` 得 `work_tree`。`index_tree` 与 HEAD 树不同时先建 index 提交（父为 HEAD）；`work_tree` 与当前父树不同时再建工作树提交（父为上一步），否则直接指向父。提交使用固定的 GIT_AUTHOR_*/GIT_COMMITTER_* 身份并带 `--no-gpg-sign`。引用 `refs/archive/worktree-cleanup/<YYYYMMDD>/<archive_id>` 以 `update-ref <ref> <commit> ""` 创建，不得覆盖。
   - 文件：未跟踪（`ls-files --others --exclude-standard`）与被忽略（`ls-files --others --ignored --exclude-standard`）文件逐个复制到 `files/<相对路径>`，经 O_NOFOLLOW 读取并计算 SHA256；复制前后 lstat（设备、inode、大小、mtime、模式）不一致即失败。符号链接以链接保存并记录目标。以 `/` 结尾的目录条目（嵌套仓库）与非普通文件、非链接的特殊文件一律拒绝。
   - 清单：`manifest.json`（schema、archive_id、日期、worktree_path、head、branch、ref、commit、index_tree、work_tree、entry_sha256、tracked_changes、files 逐项的 source/kind/size/mode/mtime_ns/sha256/target）与 `SHA256SUMS`（普通文件，每行 `<sha256>  files/<路径>`）。`manifest.json` 字节的 SHA256 写入回执 `manifest_sha256`。
   - 核验：清单哈希；每个副本的 SHA256 或链接目标；`<ref>^{commit}` 指向 commit 且 `commit^{tree}` 等于 work_tree；未跟踪普通文件在树中的 blob 等于副本经 `hash-object --path` 的结果，符号链接的 blob 等于目标字节的哈希；归档前后 HEAD、branch、工作树 index 字节与 `git status` 一致。任一失败回执为 rejected。
   - 归档不删除任何工作树文件。rejected 或 unknown 后残留的目录与引用不被任何回执引用，不参与删除。
   - 回执结果含 path、archive_id、date、ref、commit、head、index_tree、work_tree、archive_dir、manifest_sha256、entry_sha256、file_count、bytes。
   - 完成前复核：写事务内重新审计时排除本归档自身的 unknown 回执（不计入 `previous_cleanup_unknown`，其余阻塞与指纹照常比较）；`entry_sha256` 与意图时不一致则回执为 rejected。

7. **删除** `worktree-cleanup-remove {paths:[1–10], archives:[{path, archive_id, manifest_sha256}], dry_run?:true, confirm?}`（第二次确认）。
   - `archives` 与 `paths` 一一对应，即用户看过归档结果后的再次确认凭据。`dry_run` 缺省为 true，只返回核验结果，不写回执、不改文件与引用。执行须 `dry_run:false, confirm:true`。
   - 执行前先对全部条目完成只读预检：a 与 b 两项（读盘并哈希，在写事务之外执行，不持写锁），另检查目录未被 `git worktree lock` 锁定（否则为 `worktree_locked`），再对当前审计复核指纹、硬阻塞与探测。每条执行时同样先做 a、b 与锁定检查，再进入写事务做 c。任一条失败则整批拒绝，不做任何改动。预检通过后对本批调用一次 `_backup(ctx)`（SQLite backup API，integrity_check，记录路径与哈希），与自动路径一致。
   - 每条按序执行：
     a. 归档核验：回执 `archive:<archive_id>` 为 accepted，路径与 manifest_sha256 一致，且第6条的全部核验通过。
     b. 内容证明：临时索引重算 index_tree 与 work_tree，须等于回执；当前未跟踪与被忽略文件集合须等于清单；逐个 lstat 与 SHA256（或链接目标）须与清单一致。
     c. 写事务内复核：重新审计，`entry_sha256` 须等于回执，硬阻塞为空，探测无命中，且不存在既有 `remove:<archive_id>` 回执。随后写回执 `remove:<archive_id>`（tool=worktree_remove）为 unknown，并在结果中写入路径。
     d. 丢弃前先再次执行 b（紧邻丢弃，缩小 b 与还原之间的窗口；失败同样记 unknown）。丢弃只允许三种动作：① 按清单逐个 unlink 未跟踪与被忽略文件，unlink 前复核 lstat（类型、大小、mtime、模式）；② 仅对已变空的目录 rmdir，失败即跳过，绝不强删；③ `git restore --source=HEAD --staged --worktree -- .` 还原已跟踪改动（内容已在归档提交中）。随后 `git status --porcelain=v1 --untracked-files=all --ignored=matching` 必须为空。
     e. `git worktree remove <path>`（不加 `--force`），随后 `git worktree prune`。
     f. 双向核对：路径不在 `git worktree list --porcelain -z` 中且磁盘上不存在；列表中位于 worktrees_root 下的每个已登记路径目录都存在。
     g. 回执置 accepted。
   - d 起任何失败：回执保持 unknown，停止本批，归档保留为恢复来源。不自动重试；同一 archive_id 的再次删除被拒绝。该路径因 unknown 回执被 `previous_gc_unknown` 阻塞，待人工处理。
   - 预检与执行之间的变化由指纹、内容证明与逐文件 lstat 复核拦截；服务端无 CAS，本地锁不阻止外部进程写入。

8. **审计补充**。`_audit` 新增：tool 为 `worktree_archive`、status 为 prepared/unknown 且结果引用本路径的回执，记 `previous_cleanup_unknown`（硬阻塞）。该补充只收紧，不放宽。

9. **硬约束**。人工路径的所有 git 调用参数不含 `--force` 或 `-f`，不使用 `reset`、`clean` 或 `checkout -f`；`worktree remove` 不加 `--force`。dry-run 不写 DB、引用或归档目录（可能产生未被引用的 git 对象，无害）。被拒绝的请求不写回执。

10. **测试**。`core/tests/test_worktree_cleanup.py` 仅使用临时 KANPILOT_DB 与 KANPILOT_APP_SUPPORT，覆盖：归档成功且脏改动可由引用取回，归档前后 HEAD、branch、index 字节与 status 不变；缺确认、未归档、归档被篡改、归档后目录变化时均拒绝删除且目录完整；排除类别、硬阻塞、超过10条与重复路径被拒；覆盖项放行；探测命中或失败即阻塞；所有 git 调用参数无 `--force`；unknown 不重发；删除后双向一致；写事务之后、丢弃之前的已跟踪改动被拦截且未丢弃任何文件。自动路径测试保持不变。
   - 补充（人工证明）：孤立目录经确认后归档并删除（干净与脏两种）；`job_identity_unknown` 仅在作业 pid 不存在时放行，存活 pid 拒绝；扫描到同身份的存活作业拒绝；声明对、目录对与 request_id 命中的非终态轮次或请求均拒绝；活动进程、cwd 命中与锁定仍拒绝；清单的 overridden 与 eligible 正确；自动审计对同一作业仍为硬阻塞。

### 5.29.4 项目记忆登记（M4）

核心仅写SQLite，`<app_support>/worktree-slots.json` 是派生只读投影，以临时文件+原子替换在状态变化后重建，失败明确报告且不回滚伪造成功。格式：`{schema_version:1,updated_at,worktrees_root,slots:[{slot_id,path,repository,git_common_dir,repo_key,state}]}`。repository为该common-dir所属真实主仓库根；登记路径须为 §5.29.6 的阶段树精确路径（历史池路径只读，不再登记）。Plus另案读取此投影，验证实际Git common-dir一致后，仅解析记忆owner到真实项目，保持执行cwd与工作范围在阶段树；启动与每轮刷新一致，plan/goal禁止记忆写入。不能把真实主根作为槽位会话额外工作根注入提示词。KaneoPilot不写Plus SQLite、不改分组、不调用projects.remove。Plus实现/重装与真实模型验证另行关卡，不因生成投影声称记忆已接通。


### 5.29.5 离线迁移 worktree 管理根

`worktree-relocate {source_root,destination_root,backup_dir,operation_id,dry_run?:true,confirm?:false,expected_audit_sha256?}` 是整体迁移管理根的本地维护命令；不领取、发送、恢复或重新执行任务，不合并或删除工作树。预览返回实际 Git 登记、内容/索引身份、当前槽位及其必要定位 DTO 的指纹。执行要求 `dry_run:false,confirm:true` 和匹配的预览指纹；这是调用凭据，不要求已授权迁移逐批重新请示。

源须为当前配置的真实目录，目标为同卷不存在的真实路径，不能互相嵌套、覆盖或通过不可信链接逃逸。迁移前确认无实际进程占用、存活 owner 或运行引擎；旧的 `owner_state=unknown` 不推导为已停止或交还。临时暂停调度并保留原暂停值。使用 SQLite backup API 和原始文件/索引/路径登记保存可恢复备份；文件系统副作用先登记 runtime_operations 意图。整体 rename 保留包含未跟踪和忽略文件的全部内容，Git 登记通过 `git worktree repair` 指向新真实路径；不使用 reset、clean、force 或 stash。失败须恢复本次变更的路径、登记及状态，并保留失败证据，不覆盖并发新增成果。

`paused_global` 不能阻止全部已安装核心写入口。离线迁移在持久化意图后，以同一连接的 SQLite `BEGIN IMMEDIATE` 写保留锁覆盖二次核对、目录改名、Git repair、定位文件更新、状态更新及派生投影，完成回执与原暂停值最后一并提交，排除所有其它 SQLite 写者。失败时在写保留期内补偿本次文件变化，再回滚未提交状态并记录失败；未知文件变化不覆盖。该维护命令是 Git 不在普通业务事务中运行的明确例外；正常池分配、释放与调度仍遵守 §5.29.1，不依赖新标记或外部写者未实现的文件锁。

成功后 `settings.worktrees_root` 及各槽位 `path/worktrees_root` 使用新 canonical 根，旧根仅保留历史访问别名。阶段树校验只能使用新根中的真实路径（`<新根>/<task_id>/<stage>`）；别名不作为阶段树登记或新建工作树根，历史 `pool/**` 与 `<task>/branch` 只经别名只读，不重写。既有 `tasks.extra_json`、`execution_rounds`、冻结合同、验证回执、spec、manifest、事件和历史操作结果不改写，旧路径访问经别名继续有效，delivery 与轮次身份仍一致。

唯一定位 DTO 迁移例外为当前 leased 代次：其 request 与唯一同身份终态 job 的 `pool_lease.path/worktrees_root` 同步新位置；job 的 `material_dir/managed_material_paths` 若位于旧根也按精确前缀同步，避免产物保全的相对路径校验失败。须保存原始字节、前后哈希和映射；其余结构化字段完全不变，尤其 slot/holder/token、状态、owner、reason、`stage_contract/stage_result` 及合同哈希。拒绝未知身份、重复作业、非终态作业或缺少必需证据，不批量替换历史租约或正文字符串。重建派生槽位投影，并核对 Git 身份、索引、内容及旧证据可读；同 operation 的成功重放只核验并返回已有结果。

该维护入口不放宽 §5.29.1–5.29.3 的停止证明、归档或清理条件。任务完成后必须按 AGENTS.md 在同一任务收尾中清理符合安全条件的临时工作树；不能用迁移或别名宣称仍被引用的目录已经可删。

### 5.29.6 任务级工作树布局（KP-WT01，2026-11-10）

**目录规范**：

```text
<worktrees_root>/
  .archives/
  <task_id>/
    meta.json
    run/        # SQLite delivery 登记的任务分支
    plan/       # detached 冻结 sha
    review/     # detached 快照 sha
    artifacts/  # plan/<run_id>/、review/<run_id>/，只读镜像
```

- `meta.json` 由核心写：`task_id`、`title`、`project`、`repository`、`branch`、`created_at`、`last_used_at`、`task_status`、`stages.{run,plan,review}.{state,run_id,sha,updated_at}`、`retention_days`；App 只读。
- `artifacts/` 是对外可读副本（计划正文、评审报告），不是证据源；删除不影响审计，事实源仍是 `plan_root`、`runs`、`executor-sessions` 与评审报告目录。
- 目录名只用 `task_id`；标题、分支等可读信息写在 `meta.json`，路径不随分支改名变化。

**阶段状态**（沿用 §5.29.1 的 free/leased/quarantined 词义）：`free` 可领取；`leased` 持有租约；`quarantined` 校验失败保留现场。目录缺失不是记录状态，而是 `free` 判定失败：

- `plan`/`review` 缺失：在无活动租约、无未决 `runtime_operations`、无未归档产物的前提下，按本轮冻结输入重建（`git worktree add --detach <sha>`，需要时重新 populate 快照材料），写 `worktree_stage_rebuilt` 事件；重建不得覆盖既有产物或未确认改动。
- `run` 缺失：一律不重建，转 `needs_user`，给出路径与最后已知 sha（可能含未推送提交）。

**配置**：`set-config {worktree_concurrency_limit?:N, worktree_retention_days?:D}`；N 取 1–32，默认 4；D 取 1–90，默认 7。`worktrees_root` 只能经 §5.29.5 的 relocate 迁移，`set-config` 只接受与当前 canonical 根相同的值。新增只读 `worktree-config {}` → `{worktrees_root, concurrency_limit, retention_days, tasks:[{task_id, stages:{…}, allocated_bytes, retention_until}]}`，供设置页展示占用与保留状态。

**并发与串行**：全库统计 `leased` 的 `plan`+`review` 阶段树；达到 `worktree_concurrency_limit` 时新请求转 `worktree_pool_waiting`（保留可重试，claim 返回 `claimed:false`），不转业务失败。同一任务同一阶段的树仍被前一持有者持有时，新代次同样等待（不新建第二棵树、不报错），直到前一持有者释放或交还；`quarantined` 的树拒绝领取，需人工解除。消息与 `attention-list` 的等待项沿用既有措辞。

**项目计划与工作树收尾（KP-WS03 / KP-WS04）**。统一目录中的新任务使用 `Project Worktree/<项目标识>/managed-worktrees/<task_id>/{plan,run,review}`，发布补验证使用 `Project Worktree/<项目标识>/release-verify-<task_id>-<verification_id>`。`<项目标识>` 按项目仓库 `AGENTS.md` 的 `Project-ID` 解析，未声明时对 `Personal Project` / `Fork Project` 下的仓库分别映射为 `personal-<slug>` / `fork-<slug>`，否则回退为仓库目录名。原已登记或已固化路径的任务固定在原根（包括此前按 `<仓库名>` 登记的历史任务）；显式配置的独立管理根继续生效。Plus 以阶段树为工作目录、使用任务项目名。Git 仓库保留冻结计划原文；任务分支中的文档在发布计划时写入，重新规划的已冻结工作区延至执行前写入。交付核对文档字节与登记哈希，执行产生的代码和计划走同一条 PR。

新确认合并的标准任务分支登记本地收尾。引擎在维护周期内核实任务完成、关联发布门已通过且没有活动请求，再逐项核对本地 Git 登记、工作目录占用和文件。已知运行材料、构建产物及 Git 忽略的文件逐文件归档核验；遇到独有改动或身份不符时保留现场并记录原因。移除标准阶段树和已用完的发布验证树之后，仅删除与已合并提交一致的本地任务分支。远端分支由仓库维护者管理。历史任务可用 `close-merged-worktrees {task_id,expected_head_sha,confirm?}` 单项预览；确认时重读 GitHub 同仓 PR、验证合并提交包含本地来源提交，随后使用相同的归档及删除流程。

**保留与回收**：任务终态满 `worktree_retention_days` 后，把阶段树打包到 `<worktrees_root>/.archives/<task_id>-<YYYYMMDD>.tar.gz`，再删除 `plan/`、`review/`；`run/` 仅按任务已合并、来源分支已清理的既有规则处理。`meta.json` 与 `artifacts/<stage>/<run_id>/` 保留并可重建；删除前逐项复核工作树身份与干净状态，脏树转为隔离而不删除。命令 `worktree-retention {days?,dry_run?:true,confirm?}` 默认只预览，执行要求 `dry_run:false,confirm:true`；回执 scope `worktree-retention`，同操作重放返回 `deduplicated`。引擎在 live tick 中每小时自动执行一次，间隔由 `last_worktree_retention_at` 约束；归档失败或拦截项不中断引擎。

**迁移** `worktree-layout-migrate {backup_dir, operation_id, dry_run?:true, confirm?:false, expected_audit_sha256?}`：

- 前置：无活动引擎实例、无 `leased` 阶段树、无 `queued`/`claimed` 请求、无与工作树相关的 `prepared`/`unknown` 操作、备份目录可写、预览指纹未变。
- 步骤：审计 `<task>/branch`、`pool/**`、`worktree_slots` 与引用计数；`git worktree move <task>/branch → <task>/run`，只更新仍指向旧路径的 active delivery 记录（不改历史请求 payload、合同、回执与历史租约）；`pool/**` 归档为 `.archives/pool-legacy-<YYYYMMDD>.tar.gz` 后删除；删除全部旧池行（含隔离行）并写事件；重建投影；逐项写回执。
- 预览返回 `audit_sha256` 与阻断原因；`backup_dir` 保存 `audit.json`、`tasks.json`、`worktree_slots.json` 快照；回执 scope 为 `worktree-layout-migrate`，同操作重放要求参数一致且已完成，成功重放返回 `replayed`。
- 失败：停止并写 `unknown` 回执，不回滚已完成的 `git worktree move`（Git 已登记），人工按 `operation_id` 核对。

**数据结构**：`worktree_slots` 升到 schema 7，新增 `task_id`、`stage`（`plan`/`review`/`run`），唯一索引为 `(task_id, stage)`（仅 `task_id IS NOT NULL`）；`path` 仍唯一。为保留 schema 6 旧池行为只读，两列可空；旧行不参与分配、并发计数与 doctor 统计，由迁移命令归档后删除。显式 `migrate` 先备份，不隐式升级 live 库；不预创建阶段树行。

**兼容与检查**：旧 `pool/**`、`<task>/branch` 与历史 `pool_lease` 只读；释放或恢复路径不在新布局时跳过并记事件，不修订历史。doctor 的 `worktree_pool` 检查改为按阶段树统计，detail 仍为 `free: F, leased: L, quarantined: Q, unconfirmed: U, waiting: W`（`free` 为可领取阶段树数），未通过判定仍是 `quarantined > 0` 或 `unconfirmed > 0`；Swift 端译文（ui-spec §4.15）不变。

## Qoder CLI 规划与 Review（2026-10-20）

规划与 Review 后端词表新增 `qoder`；任务执行仍沿用既有 Plus Goal 报告与验证契约。`planner_config.qoder`、`review_config.qoder` 均为 `{model, reasoning_effort}`，默认 `{model:"auto", reasoning_effort:"inherit"}`。模型为非空、无控制字符且不以 `-` 开头的标识；`inherit` 不向 CLI 传思考等级，其余接受官方等级 `disabled/off/none/low/medium/high/xhigh/max`，实际模型支持由 CLI 报告，不静默换模型或等级。各后端配置共存，离线可保存，只影响新建请求；规划请求固化为既有 `model_config {planner_model, reasoning_effort}`，claim、job、会话索引均保留 `backend=qoder` 与本轮模型。仅支持 `builtin`，`spec_plan` 明确拒绝。

Qoder 只读运行在核心准备的规划/Review 快照中，沿用请求身份、心跳、超时终止进程组、工作树归还与 Review 统一结算规则。只允许 Read/Grep/Glob，禁用其他工具、MCP、hooks 与项目设置；显式设置 `skills.enabled=false`、`skills.loadFromAgentsDirectory=false`，关闭 CLI 默认内置及目录技能，init.skills 仍要求为空。非交互权限不得自动扩大。未知安全能力或无合规终态结果均明确失败。Qoder 没有已确认的 JSON Schema 输出开关，schema 作为纯文本输出约束传入，终态文本严格解析为单个 JSON 对象，再经既有规划/Review 校验；退出 0 或普通回答不视为完成。

自定义模型必须显式使用完整 `<provider_id>/<upstream_model_id>`（只按第一个 `/` 分隔，保留 upstream 自带的 `/`），不猜测短名、不改用默认或其他模型。本次支持 `openai-compatible / openai / bearer` 连接；其他类型明确失败。运行时仅从本机 Qoder 用户设置读取该 provider，并投影连接类型、协议、认证类型、端点与目标模型的已知元数据；只保留目标 `models[]` 项，provider 默认模型同步固定为目标 upstream ID。不导入其他 provider、routing、MCP、插件、skills、hooks 或项目设置；仍使用空 `setting-sources` 和显式 `--model`。缺失 provider/型号、无效设置或认证引用无法解析时，模型请求前明确失败。离线保存不读取凭据。

所选 provider 的 API key 仅在启动时从本机配置或其环境变量引用解析，放入该次子进程的专用环境变量；`--settings` 中只放环境引用，实际凭据不得进入 argv、请求快照、job、日志或 Pilot 创建的文件。Qoder 自身可能把内联 settings 写成临时文件，该文件只能包含认证引用；返回文本和事件按实际选中凭据脱敏。加载既有配置不修改原 Qoder 设置。模型身份由完整 ID 确定，是否免费由用户选择与上游实际计费决定，未知美元费用仍为 `null`。

本机可执行文件由 `KANPILOT_QODER_BIN` 覆盖，缺省按 PATH 发现 `qoder`（兼容历史独立 CLI 名 `qodercli`）；Finder 启动时 PATH 可能不含用户安装目录，再依次检查可执行文件 `~/.qoder/entry/qoder` 与 `~/.local/bin/qodercli`。不得将 Qoder IDE 主程序当作 headless CLI。能力查询只做本地版本/帮助参数探测，不发模型请求、不安装、不登录；就绪仅表示 CLI 接口可用，认证与模型未实测。每次运行记录 `source=qoder` 的费用回执；CLI 未提供可核对美元费用时记录 `null`，不得填 0 冒充免费。中断无已保存结果不重发，保留现有身份与结算守卫。

`qoder-model-catalog {}` 是由设置页「模型列表」显式触发的只读目录命令，返回 `{models:[{id,name,billing_type,credit_multiplier,original_credit_multiplier}],multiplier_source:"qoder_cli_live"}`，供规划与 Review 共用。内置候选经本机 CLI SDK 的 stream-json 控制协议读取：仅发送 `initialize` 与 `get_models {fetchStrategy:"live"}`，要求匹配 request_id 的成功响应，30 秒有界，不发送 user/query/prompt，不调用模型。关闭 hooks、MCP、skills、项目设置、自动更新、会话持久化与全部工具，固定在系统临时目录查询；读取后关闭 stdin 并有界等待退出，异常清理进程组。CLI `--list-models` 丢失倍率、会截断自定义标识，不再作为完整目录来源。内置候选继续使用 CLI 接受的 `displayName` 作为 `id` 与 `name`，保留既有已存名称及手动输入的兼容性。

内置 `billing_type="qoder_credits"`，只投影 CLI `priceFactor` 为 Credits 消耗参考倍率 `credit_multiplier`；仅接受有限非负数字（拒绝布尔、字符串、负数及非有限数），包括明确的 `0`，缺失/非法为 `null`，不按 `isFree` 或旧文档猜测。`original_credit_multiplier` 优先取 active promotion 的 `before_promotion_price_factor`，否则取 `originalPriceFactor`；仅在当前倍率有效且原倍率有效、大于当前时提供，否则为 `null`。`promotion.discount_factor` 是折扣比率，不当作消耗倍率。倍率随账号、时段、优惠变化，仅表示本次读取结果，不折算美元，不写入费用回执或冻结运行配置；未知美元费用仍为 `null`。

自定义候选只投影 Qoder 用户设置中 `providers.<provider_id>.models[]` 的 `model` 和 `displayName`，`id` 为完整 `<provider_id>/<model>`，保留 upstream ID 自带的 `/`；`billing_type="external"`、两个倍率均为 `null`，表示按供应商规则计费、不适用 Qoder Credits 倍率，不冒称免费。查询不解析认证引用，不返回端点、凭据或完整设置，不安装或登录，不修改 Pilot/Qoder 配置；Qoder 自身可能刷新认证、目录缓存或日志。CLI 缺失、失败、超时、控制协议不符或设置无效时返回明确错误，不退回旧缓存/硬编码倍率或仅自定义目录伪造成功；空目录返回 `models:[]`。目录不证明模型认证、远端可用性或思考等级；已有手动填写、离线保存与执行前校验规则保留。

macOS 上，进程退出至僵尸态与组信号之间的竞态可能返回 EPERM。Qoder 清理仅在有界等待回收 leader 后重新发组信号、确认进程组不存在时，将其视为已经退出；leader 已退出不代表后代已停止，持续权限错误必须明确失败，不得忽略仍存活的进程组。

## 5.30 跨 Harness 阶段契约（2026-10-20）

完整冻结字段与证据边界见 [harness-contract.md](harness-contract.md)。核心统一维护任务、请求、运行、工作树、输入指纹、验收命令和状态推进；适配器翻译原生会话、终态、结果及证据。`kp-stage-v1` 与结果信封绑定同一阶段/任务/请求/运行/harness/契约 SHA256，格式通过后仍须通过该阶段现有业务门。未知版本、错身份、非法 JSON、未知字段或缺必要证据均拒绝；每个契约/结果最多 2 MiB、深度 64、节点 100000，inputs/config 不保存凭据值。

- plan：分流前核对完整输入 manifest，真实槽位准备后、发送前冻结实际工作树及配置；Plus、Codex、Claude 共用严格结果格式。恢复核对父轮契约、实际槽位及配置；已完成新记录缺包不能补造成功。
- execution：新 spec/job 绑定计划、需求、源码起点、配置、指令/实际正文及完整 prompt 摘要、修复来源与原文验收命令。开始前复核，核证时再次核对真实 dispatch request。执行端运行验证；Pilot 核对报告及当前源码，既有 live/shadow/手动入口不在本地代跑 verify。
- 历史 execution 工作目录别名（KP-UI08）：只读核证时，冻结 workspace 与 `spec.cwd` 可在严格解析为同一存在目录、并核实 Git toplevel、所属仓库 common-dir 与冻结执行 spec 的 `delivery_branch` 分支（旧 spec 缺字段时为 `kaneo/<task_id>`）后兼容根目录迁移留下的符号链接。旧 spec/job/合同及指纹不改写，其他冻结字段仍逐项校验。新执行启动继续要求原 canonical workspace 和初始源码指纹一致；不同任务/仓库、缺失目录、损坏合同或 job 不一致均拒绝。
- review：材料冻结后、发送前建契约，结算及恢复时核对结果、正文、当前源码、请求与租约。信封不绕过既有修复权限或结论规则。
- delivery：publish/sync 独立建契约，核心按真实远端观察构造信封，runner 核验后才推进。push/创建 PR/评论先记 `runtime_operations`；unknown 跨领取只读对账，明确未写入的拒绝按既有重试策略保留旧回执、登记新尝试。写入成功后的读取失败仍不能作为未写入证明。

`kp-harness-v1` 按语义能力描述 `supported/unsupported/unknown` 和保证来源，不用工具名作为核心业务条件。Plus 与 Codex CLI 分别按其真实执行机制接入；Claude CLI 仅提供现有规划/评审能力。既有 MCP runtime scope 仅授权 Plus，调用参数不能切换 harness 或提升权限。Codex CLI 受核心本机进程与运行目录控制，不借用 Plus scope。Plus checks 转换后仍为 `model_declared`，不冒充宿主独立采集。

真正无契约的历史记录按原规则读取；已有或标记必需契约的记录损坏时不得回退。契约复用既有 spec/job 与交付 JSON，SQLite 仍是状态写入源，无新 schema。外部操作的先意图后发送、同参数幂等及 unknown 不重发规则继续生效；无服务端 CAS 时本地锁不消除远端竞争。

## 安卓远程控制台（2026-10-21）

版本化 HTTPS 接口、受限设备权限、本机 CLI、配对与回执按 [安卓控制台契约 v1](mobile-console-contract.md) 冻结。每次网络请求通过 stdin JSON 启动单独核心 worker，核心复核设备授权、现有任务守卫与身份，不把现有 MCP 暴露到局域网。全局 set-paused 可选 expected_paused 在同一写事务内比较；旧调用兼容。

## 5.31 Codex CLI 执行适配（2026-10-21）

`exec_config.backend` 新增 `codex`，独立配置块 `codex:{model,reasoning_effort,sandbox}`。`sandbox` 由设置→运行端→执行的“执行权限”选择：`workspace-write`（受限沙箱，缺字段时的默认值）或 `danger-full-access`（无沙箱）。保存后仅影响新轮次；轮次冻结为 `{backend:"codex",model,reasoning_effort,sandbox,execution_question_max_wait_seconds}`。保留其他后端字段，不修改 Codex 全局配置、不内置或替换系统 CLI，也不改变既有轮次。模型与思考等级沿规划配置目录校验；本地就绪探测不调用模型，不承诺账户可用性。新请求配置不完整或不可用时明确拒绝，不改用其他后端。

核心先登记启动操作回执，复用隔离工作树、计划哈希、`execution_contract`、App worker 归属和请求心跳，再拉起 `codex_worker`。CLI 首次执行和 resume 都使用本轮冻结的权限、无交互审批、JSONL 及 JSON Schema；服务商解析沿 `codex_provider`，凭据只在内存/子进程环境传递。首个 session 事件须由真实 `thread.started` 与成功核心心跳共同证明。CLI 未暴露原生 turn ID 时，采用明确标注的适配器单调代次，不冒充原生身份。

KP-C02：新执行从冻结 verify 的直接 Flutter 调用静态定位 SDK，将规范化后仍位于该 SDK 下的现存 `bin/cache` 作为 `sandbox_writable_roots` 写入 spec 和阶段契约；启动时重新核对。新 Flutter spec 同时冻结 `tool_environment`（`v:1`）：`XDG_CONFIG_HOME`、`TMPDIR` 分别指向工作区 `.pi/kanpilot/codex/<run_id>/config`、`tmp`，`FLUTTER_SUPPRESS_ANALYTICS="true"`。通过每轮独立命名的权限 profile 保持全盘只读、工作区和冻结 SDK 缓存可写，显式保护 `.git`、`.codex`、`.agents`；不开放整个 SDK 或用户主目录。profile 名由新轮次 UUID 与工作区路径的哈希派生，避免复用已有静态 profile 的递归合并规则，resume 使用同名策略。启用受限网络代理，允许本地绑定和回环通信，固定 `mode="limited"`、`allow_upstream_proxy=false`、空 `domains`，限制非回环流量。空表本身不清除已有 profile 的域名规则。底层允许通配 bind，不承诺 `bind(0.0.0.0)` 失败。

`codex_environment` 负责环境冻结、校验和无模型预检。首次模型启动及每次显式 resume 前重新核对 spec/阶段契约、SDK 缓存及环境目录；用不跟随符号链接的目录描述符准备本轮目录，以同一权限运行 `codex sandbox`，确认配置/临时文件可写、IPv4/IPv6 回环收发、公网直连和代理请求均被拒绝。成功回执保存为 `codex-environment-<代次>.json`，失败持久化原因且不启动模型。工具状态位于已有源码快照排除的 `.pi/**`。历史 spec 缺少 `tool_environment` 时沿用原 `workspace-write` / `--add-dir` 与环境，不隐式扩权；其他工具的环境缺失继续如实失败。Codex 指令仅要求下述最终 JSON，不要求 Plus 的 SubmitGoalReport。已结束的 failed/aborted 观察结果继续核对终态并转 needs_user/execution_failed，保留实际失败原因，不归入 observation_blocked，也不隐式续发模型。

2026-11-06 起，选择受限沙箱的新 Flutter 轮次冻结 `tool_environment.v=2`，既有 v1 字段与权限不变。v2 增加 `BOT="true"`，避免空 tool_state 下的云主机 metadata 探测；不是全局开启 CI。Dart 分析器通过官方 `ANALYZER_STATE_LOCATION_OVERRIDE` 定向本轮 `.pi/kanpilot/codex/<run_id>/analyzer`，同样按描述符创建、拒绝符号链接并核对可写；不开放宿主 `~/.dartServer`。只从冻结 verify 的直接、字面 Flutter `build macos/apk/appbundle` 命令识别原生平台能力，其他命令不因此获得平台目录。所有能力、来源、构建设置及写根一起绑定原阶段契约，首次和 resume 重新核对。

原生轮次将 `PUB_CACHE` 定向本轮 `pub-cache`，Android 将 `GRADLE_USER_HOME` 定向本轮 `gradle`；均位于已有 `.pi/kanpilot/codex/<run_id>`。`codex_tool_setup` 仅从锁文件选择宿主已缓存的 hosted/Git 依赖，元数据与必要 Git 对象为私有副本；不复制凭据、hooks 或任意 Git 配置。Gradle 仅复制 wrapper 配置指向的现成分发运行文件并新建私有锁，不复制宿主 properties/init.d；宿主依赖缓存存在时，`GRADLE_RO_DEP_CACHE` 指向 `caches`，由 Gradle 追加 `modules-2`，不得重复追加。保留宿主 Flutter 的必要路径/功能白名单（JDK、Android SDK/Studio、macOS/SPM 开关）为冻结的私有 `<XDG_CONFIG_HOME>/settings`，不复制认证/analytics。旧式 `.flutter_settings` / `.flutter_tool_state` 分别优先于 XDG；v2/v3 状态预检及原生设置准备检测到对应旧式文件时明确拒绝并要求迁移，不假称已被重定向。

macOS 原生能力额外冻结 `~/Library/Developer/Xcode/DerivedData`、Darwin `confstr(_CS_DARWIN_USER_TEMP_DIR)` 与 `~/Library/Caches/org.swift.swiftpm/manifests` 三个规范写根。Xcode 的 SPM 预取与 `-list` 没有 scheme，不能统一注入 `-derivedDataPath`；Foundation 的临时目录也不保证遵循 TMPDIR。因此第二根是明确的**宿主共享临时目录能力**，与本轮私有 TMPDIR 分别记录。第三根对应真实受限构建中 SwiftPM manifest 编译的 `.dia`、`manifest.db` 与其伴随文件，不扩大为整个 SwiftPM 缓存、HOME、Library、系统用户缓存或 SwiftPM 信任/配置目录；路径含符号链接时拒绝。

macOS v2 另冻结 `XCODE_USER_DEFAULTS_FILE=<本轮根>/config/xcode-user-defaults.plist`，内容仅为 Boolean `IDEPackageSupportDisableManifestSandbox=true`，避免 SwiftPM manifest 的内层 Seatbelt 与 Codex 外层沙箱冲突。该项是 Xcode 实现配置，不是公开稳定 API；云端固定 Xcode 16.4，检查实现入口并运行原文构建，工具版本变化必须重新验证。文件以 NOFOLLOW/独占创建，仅接受不超过 64 KiB 的普通 plist 与精确键值类型，首次与 resume 都复核；沙箱显式将该文件设为只读，其他外层权限与公网限制继续生效，不写宿主 Xcode defaults。

macOS v2 在模型调用前以同一受限 profile 查询 workspace UTI，要求首选扩展标识为 `com.apple.dt.document.workspace` 且继承 `com.apple.package`。Codex CLI 0.164.0 的基础沙箱拒绝该系统类型查询时，明确返回 `codex_environment_unavailable`，提示在设置中选择无沙箱并创建新轮次；不自动扩大权限。探针按实际能力判断，不按 CLI 版本号硬拒；v1 不新增此检查。查询源 `MACOS_WORKSPACE_UTI_PROBE` 由核心与云端夹具共用。

Android v2 冻结 `JDK_JAVA_OPTIONS=-Djava.net.preferIPv4Stack=true`，使 Java 的 Gradle 本地监听使用 IPv4 socket，避免默认双栈路径被受限网络策略拒绝。宿主该变量为空或已是同一精确值才允许冻结与启动，其他非空值明确报环境冲突且不输出原值；`_JAVA_OPTIONS` 在 OpenJDK 17 中后于命令行解析，显式同名属性非 true 时同样拒绝。其余 JVM 参数、`JAVA_TOOL_OPTIONS` 和项目 Gradle 设置保留，不把全部参数持久化到 spec。云端同一 profile 对照 Java 默认/IPv4 回环收发，并以原 APK 命令验收，不能用独立 Python 回环检查代替。

Android v2 仅追加 Flutter SDK 插件的 `packages/flutter_tools/gradle/.gradle` 与 `build` 两个生成写根，解决 included build 不继承主工程 `project-cache-dir` 的限制。目录按既有 NOFOLLOW 流程创建和预检，拒绝符号链接；插件 `src`、Gradle 构建脚本及父目录继续只读。双平台轮次合并两端所需根，不相互覆盖。

Gradle 9.0.0 起严格要求每个项目根可写，与 SDK 插件项目根只读的受限模式存在已证实的冲突。v2 在模型前，对确认使用 Flutter SDK included build 的标准设置，从本轮实际选中的缓存分发 `lib/gradle-base-services-*.jar` 读取 `org/gradle/build-receipt.properties` 的真实版本，再以同一受限 profile 检查该项目目录及 `os.access(path, os.W_OK)`。只有稳定版本 ≥9 且目录存在但不可写时，返回 `codex_environment_unavailable`，说明 Gradle/SDK 根的限制，提示设置选择无沙箱并创建新轮次；不放开 SDK 项目根。Gradle 8 只警告，不能按此拒绝；未识别的自定义 included-build 布局或版本不能冒充已证实的不兼容。v1 不新增此门禁。已有 `android/local.properties` 时，在私有缓存准备后提前检查；全新工作树缺此生成文件时，锁定离线平台准备成功、源码快照不变后再次检查，避免首次执行绕过模型前阻断。该检查不启动 Java、编译或调用模型。

基础安全预检成功后，执行端用**同一冻结沙箱、无模型**运行 `flutter pub get --offline --enforce-lockfile` 作为平台准备；它不是业务 verify 回执。准备前后源码快照必须一致，锁定依赖不能变；项目引用 FlutterGeneratedPluginSwiftPackage 时核对 Package.swift 已生成。缺失 wrapper/依赖、准备非零退出、平台生成物仍缺失均给出具体错误并在模型前终止，不静默允许公网下载。成功环境回执分开记录基础检查、实际写根及准备命令/退出码/缓存种子计数；准备不替代随后每条原文 verify 的原生命令退出码。

用户明确保存无沙箱时，新 Flutter 轮次冻结 `tool_environment.v=3`、`isolation="none"`、`network={mode:"unrestricted"}` 与空额外写根。CLI 的 exec/resume 均显式使用 `-s danger-full-access`、`sandbox_mode="danger-full-access"`、`approval_policy="never"`；不注入受限 profile、网络代理、`--add-dir`、Xcode 内层沙箱兼容 plist 或 Java IPv4 覆盖，保留宿主代理/JVM 环境。v3 仍保留 BOT、私有分析器/Pub/Gradle、必要 Flutter 设置白名单和锁定离线准备；预检直接检查私有目录，准备由受管子进程直接运行。该模式使用当前账户的文件与网络权限，不承诺宿主路径只读或禁公网；源码快照、进程清理、结构化报告与原生命令退出码门禁仍相同。v1/v2 与无沙箱配置不匹配时拒绝，设置保存不能扩大历史轮次权限。

failed 最终 JSON 仍按既有身份、终态、原生证据和源码快照门禁核对。核对后将脱敏、限长的 summary（4096 字符）与最多 20 条非零 checks（每命令 1024 字符，保留整数退出码及省略数）记入 job.failure_report；终态说明上限 8192 字符。不生成成功专属 codex-report.json、不自动重试。monitor 在判定完整原始失败标记后去重和限长，避免重复通用文字或截断削弱失败门禁。

最终结构为 `{status:"completed|needs_input|failed",summary,checks:[{command,exit_code}],questions:[{title,options}]}`。模型声明与 CLI 命令事件分别保存；每条冻结 verify 必须在报告中通过，且有原文匹配的 `command_execution` 完成事件、独立整数退出码0和同一最终源码快照。禁止用自然语言、退出0、turn.completed、模型自报或旧代次结果独立推进。日志截断、缺报告、错身份、布尔退出码、重复矛盾记录、验证后源码变化均不放行。Pilot 不运行任务 verify。

**模型前失败后的显式新轮次（KP-C02）**：Codex 已领取派发但在环境预检失败时，任务可能仍为 `needs_user / dispatch / dispatch_failed / send_state=unknown`；这不等于模型已经收到输入。核心只对同当前 run、同 request/spec/job 哈希、冻结配置/计划/工作树身份一致，且 job 为持久 failed 非零退出、`send_state=not_sent`、session/turn 为空、`turns=[]`、精确 worker 出生身份确认已退出的情况提供 `resume`。界面复用“重新执行（沿用计划）”，提交 `resolve {action:"resume",expected_execution_run_id}`，不按失败文案推断安全性。用户确认才核对远端需求与状态、计划内容和原工作树快照；事务内重验原派发和证据，保留旧 run/成果，登记来源类型明确的 `execution_retry`，清空当前派发身份并重新排队。新领取使用新 UUID 和当前执行配置，历史权限不修改；晚到旧启动及重复确认不得生成第二次模型调用。普通 review 修复仍须冻结身份核验及 queued/running 转移；特殊 merge_conflict/build_failure 的既有恢复规则不由此放宽。一般 unknown、活动 worker、出现过 CLI turn、证据或材料变化均拒绝该入口，不自动重发、不调用模型补证。确认弹窗说明当前设置生效于新轮次、保留改动并会再次调用模型；取消不写请求。

`needs_input` 用于需要用户补充材料、设备、权限/授权测试会话、人工操作/验收或作出决定的情形；问题须写明具体缺口、可执行下一步及解除条件。命令检查全部通过但真实验收尚缺上述条件时仍是等待输入，不得因此宣称 `completed` 或笼统报告 `failed`。明确的执行/检查失败继续如实 `failed`；不以摘要关键词或 checks 全为 0 自动猜测分类。该要求同时用于首次执行与回答后的续接。

`needs_input` 经已有执行问题命令与 UI 持久化。答案经核心操作回执和同问题 mailbox 传递；worker 先登记消费再显式 resume 原线程。用户提交答案授权该次继续；状态读取与 round-observe 只读，不能隐式 resume。未知投递不自动重发，崩溃保留现场并通过已有显式新轮次重试恢复。

**App 关闭导致的执行中断（KP-C04）**：Codex worker 仅在确认原 App 实例为 `stopped` 时记录结构化 `termination_reason="app_closed"`；身份不符、缺失实例、登记/读取失败等错误不得按正常关闭降级。原 job 保持 `aborted`、非零退出和 CLI 停止证明。核心在既有 `round-observe`、`reconcile-execution-question` 与 monitor 链路中核对同 run/spec/job/会话/配置身份及精确进程出生与退出证据后，将当前任务记为 `needs_user / monitor / execution_interrupted`，派生 `manual_block / severity=blocked`、标签“执行已中断”。原始 job/events 不改；轮次索引以既有 `failed` 表达已结束，不能继续显示 running，也不新增公共 run_status。App 重开后的既有观察循环应及时收尾，不等待用户再次提交答案；观察只做确定性核对，不重新启动 CLI。

中断时，未完成问题使用既有 `stopped` 并记录 `termination_reason="app_closed"`，保留问题、草稿、原提交和操作回执；只在同问题/同操作/同答案的持久消费证据成立时标为 answered，未确认消费不得伪造已接收或重发。真实等待超时仍为 expired，真正失败与用户主动停止保留原规则。兼容旧版本时，仅对 `aborted`、已核验结束、原 spec 所属 App stopped 且 worker 归属匹配、终止 detail 精确等于“App 实例已关闭，停止本机观察”的记录识别同类中断；不做摘要关键词匹配。新 App 登记时保留仍被当前活跃任务/run 引用的 stopped worker 身份记录，供升级后的严格核对；这不改变实例活性，原 run 被替换或任务终结后可按原规则剪枝。当前轮次已经 expired / execution_failed 的同类问题可由显式或既有观察触发的核对修正为 stopped / execution_interrupted，保留原关闭时间，追加分类更正审计并保持幂等；证据不足不改类。恢复使用既有显式 `resolve resume` 的当前 run、终态、冻结计划、原工作树与远端需求守卫，新轮次再次调用模型；不自动补救、不复活旧等待者、不批量更正历史。

旧 expired 问题在上述严格核对中取得完整消费证明时，更正为 `answered / termination_reason=app_closed`，保留已接收事实及原关闭时间；当前开放问题已消费后中断也保留该标记。`execution_interruption_classified` 审计包含被纠正的原问题状态/投递和证据指纹，重复核对不重复更正；该标记不代表原执行恢复，也不允许迟到的旧 expired 回执覆盖消费事实。

**已结束报告的显式分类更正（KP-C03）**：`resolve {action:"await_input",task_id,expected_execution_run_id,expected_job_sha256,note,actor?:"user"}` 只接受用户明确指出缺材料或决定的当前活跃任务。任务须为 `needs_user / monitor / execution_failed`、发送已确认、精确 Codex 轮次已结束且无活动请求/开放问题；核心核对原 job/spec/轮次/会话身份、进程出生与退出证明、所选 job 指纹，以及 failed 最终报告内每条冻结检查的整数退出码 0 和匹配的末次原生命令证据（同调用开始/结束、整数退出码 0、原报告最终源码快照）。允许原轮次修复后的重复检查；此项只核对分类依据，不替代成功 verdict 对完整验证窗口和后续工具事件的更严格要求。`note` 为 1–4096 字符的具体缺口及下一步。读证据后在事务内再核任务、轮次、请求、进程与文件指纹。成功只将当前任务原因改为 `execution_followup_required`、说明改为 note，保持 `needs_user / monitor`，派生 `manual_block / severity=blocked`，标签“待补充材料或决定”；保留旧失败详情与原证据指纹的审计，同参数重放幂等。原 job、报告、事件流和执行轮次索引不改，不伪造开放问题/等待者，不创建请求、模型调用、验证通过或成功报告。补齐后 `resume` 继续适用既有新轮次的终态、远端需求、计划/工作树核验及显式授权门禁。真正失败不自动改类，分类更正不代表验收完成。

停止先持久记录，再核对受管进程出生身份与实际停止结果。取消/App 关闭须处理 CLI 子进程，不遗留可写孤儿。缺少停止证明时保留 unknown。所有新 Codex 执行无论项目引擎模式均走结构化 verdict，回执同时绑定报告/原生命令事件/spec/job/计划和当前源码；提交后恢复仍复核原证据。交付与远端副作用继续由核心命令完成。

## 5.32 观测复盘投影（2026-10-22 草案，2026-10-23 冻结）

本节 2026-10-23 冻结：字段、判定、阈值与验收以本节为准。核心投影与两端界面按 `docs/plans/观测台施工计划_20261023.plan.md` 实施；实现合入并通过验收前，不得宣称复盘数字可用。桌面口径见 ui-spec §4.18，安卓口径见 mobile-console-contract 的「观测台界面增补（2026-10-22）」。

### 5.32.1 范围与边界

- `get-task` 的 `TaskDetail` 增加只读可选字段 `retrospective`，仅在 `cmd_get_task` 命令边界附加；`derive.task_detail` 的其他调用方（归档、放弃等返回体）不附加。`TaskSummary` 与 `list-tasks` 不变。
- 字段名不用 `review_summary`：该名已是 `TaskSummary` 的评审结论摘要（§2、§5.2）。
- 派生只读：不写 SQLite、不写 `runtime_operations`、不调用引擎与远端、不读写工作树。数据直接读取任务扩展字段、本任务事件、全局暂停事件、执行轮次与验证回执，不经 `list-events`，因此不受其 200 条上限影响。
- 不新增命令，不改变既有字段含义，不做 schema 升级。`purged` 任务返回 `retrospective: null`。

### 5.32.2 周期、时间基准与分段重放

- **周期起点**：最近一次 `requirements_changed` 之后（无则自任务创建起算）的首个 `enqueued` 事件时刻，不论 `kind`（规划请求也计入）；仍无则 `retrospective: null`。`requirements_changed` 由同步在 Kaneo 需求指纹变化时写入（`cmd_queue.py`）；`requirements_accepted` 是处置步骤，不作锚点。规划排队期间 `status` 仍为 `needs_plan`，计入「其他」。
- **周期止点**：`status` 为 `done` 时取最近一次进入 `done` 的 `status_change` 时刻；周期内无此登记时（迁移导入的历史 done 任务），取任务 `updated_at` 限制在 `[周期起点, as_of]` 内，并视为近似。其余情况为 `as_of`。
- `as_of`：本次查询的核心时间（UTC ISO 8601）。开放区间统一计算到 `as_of`。时间点先向下取整到秒再分段，保证各泳道秒数合计等于 `elapsed_seconds`。
- 分段由一次按事件 id 升序的重放得到，只读取以下事件：`status_change`（`detail.from/to`）、`enqueued`（仅 `detail.kind=dispatch` 参与 `dispatch_queued` 标志）、`dispatch_sent`、`dispatch_failed`、`request_cancelled`、`review_registered`、`requirements_changed`，以及全局暂停事件（`paused` / `unpaused`，`task_id` 为空，见 §5.32.3）。不读取 `heartbeat` 等高频事件。周期起点的状态取周期内首个 `status_change.from`；周期内无状态变化时取当前 `status`。
- **直接写状态的登记**（§5.32.8 第 1 项）：凡改变泳道判定的状态变化都须有 `status_change`。claim 回滚（`task_workspace.py`，`planning → needs_plan`）与重新规划的 reconnect（`cmd_archive.py`，改为 `needs_plan`）须补登记。派发准备与开始发送（`cmd_dispatch.py` 的 `dispatching → prepared → submitting`）属派发泳道内转移，不影响判定，不登记。迁移导入（`cmd_migrate.py`，`actor=migration`）不在本版保证范围内。
- 重放维护三个派生标志，周期起点清零：
  - `dispatch_queued`：遇 `enqueued(dispatch)` 置位并记下其 `request_id`；遇 `dispatch_sent`、`dispatch_failed`，或 `request_cancelled`（其 `request_id` 与最近一次派发入队相同）清零。
  - `review_pending`：进入 `in_review` 置位；遇 `review_registered` 清零。
  - `repair_window`：遇 `review_registered` 且 `conclusion=changes_requested` 置位；进入 `running` 清零。

### 5.32.3 泳道判定

在 `[周期起点, 周期止点)` 上，每一时刻恰好归属一条泳道。判定顺序如下：

1. **等你处理（waiting）**：位于等待区间并集内（§5.32.5）。门控关闭时本步不生效。
2. **修复（repair）**：`repair_window` 为真。
3. 否则按状态：
   - `planning` → 规划（plan）；
   - `dispatching`、`prepared`、`submitting` → 派发（dispatch）；
   - `ready` 且 `dispatch_queued` → 派发（dispatch）；
   - `running` → 执行（execute）；
   - `in_review` 且 `review_pending` → 评审（review）；
   - 其余（`ready` 无排队请求或处于计划确认、`needs_user` 非等待、`in_review` 已登记结论后的交付或合并等待、`needs_plan`）→ 其他（other）。
4. **暂停改写**：第 3 步得到派发（dispatch）且时刻落在暂停窗口内，改为其他（other）。
   - 全局窗口：`paused`（`task_id` 为空、`detail.stage` 为空）开始，至下一个同类 `unpaused` 结束。
   - 派发窗口：`paused` / `unpaused` 且 `detail.stage=dispatch` 的一对事件界定。
   - 开放窗口计算到 `as_of`。其他阶段的暂停不改变判定。暂停不改变状态，只改变该段的归类（§5.32.8 第 2 项）。

约定：

- 执行段自派发确认（`status` 进入 `running`，即 `dispatch_sent` 之后）开始；排队与领取不计入执行，保持「已排队 ≠ 已开始」。
- 相邻同泳道时段合并为一段。`idle` 为真的段：泳道为派发或其他，且时长 ≥ 120 秒。

### 5.32.4 DTO

```json
"retrospective": {
  "as_of": "2026-10-22T10:42:00Z",
  "cycle_started_at": "2026-10-22T07:40:00Z",
  "ended_at": null,
  "state": "running|finished",
  "elapsed_seconds": 0,
  "exec_seconds": null,
  "waiting": null,
  "distribution": [{"lane": "plan", "seconds": 0, "percent": 0}, {"lane": "waiting", "seconds": null, "percent": null}],
  "segments": {
    "items": [{"lane": "execute", "round": 1, "started_at": "…", "ended_at": null, "seconds": 0, "idle": false}],
    "truncated": false
  },
  "highlights": [{"kind": "repair_exhausted", "label": "修复轮已用完", "lane": "repair", "at": null, "seconds": null}],
  "verify": {"total": 3, "passed": 3, "failed": 0, "unconfirmed": 0, "current": true, "evidence_source": "goal_report"},
  "verify_runs": {"runs": 3, "failed": 0, "timed_out": 0, "command_not_found": 0}
}
```

- `distribution` 固定 7 项，顺序为 plan、dispatch、execute、waiting、repair、review、other。门控关闭时 `waiting` 项的 `seconds` 与 `percent` 为 `null`，其余六项的秒数合计等于 `elapsed_seconds`（等待时段仍计入其所在泳道）；百分比用最大余数法取整，合计 100（`elapsed_seconds` 为 0 时全为 0）。门控开启时七项全部计算，合计等于 `elapsed_seconds`。
- `exec_seconds`：门控关闭时为 `null`；开启时等于执行泳道秒数（等待区间已在第 1 步归入等你处理，不重复扣除）。
- `state`：`finished`（周期止点为 `done`，含回退取值）；门控开启且存在开放等待区间时为 `waiting`；其余为 `running`。阻塞与失败不在此重复，由 `display_status`、`board_column`、`exception` 表达。
- `segments.items` 最多 200 段；超出时保留最近 200 段并置 `truncated: true`。`distribution`、`waiting`、`highlights`、`exec_seconds` 始终基于全部段计算。开放段的 `ended_at` 为 `null`。
- `segments.items[].round`：同一任务 `execution_rounds` 按 `started_at` 升序的 1 起序号，取段起点时已开始的最近一轮；无则 `null`。
- `verify` 与 `verify_runs` 在 `plan_verify` 缺失或含 `error` 时均为 `null`。

### 5.32.5 等你处理与门控

- 数据源：`task.extra.execution_input_wait_intervals`，每项为 `{run_id, start, end}`，`end` 为空表示开放（§5.28.5 的区间语义）。写入点已存在于 `execution_questions._store`，但 §5.28 整体仍在实现中，故以门控关闭。
- **未汇总门控**：核心常量 `WAIT_SOURCE_READY`，2026-10-23 为 `false`，仅在 §5.28 验收通过后翻转为 `true`。门控关闭时：`waiting` 为 `null`；`exec_seconds` 为 `null`；时间轴不出现等你处理段；`distribution` 中 `waiting` 项为 `null`（§5.32.4）；`state` 不为 `waiting`；`highlights` 不出现 `long_wait`；时段仍按状态归入执行或派发等泳道。客户端显示「未汇总」。
- 门控开启时：按周期裁剪后取并集。`count` 为并集的连通分量数，`total_seconds` 为并集总长，`longest_seconds` 为最长分量，`open_since` 为开放区间的起点（无则 `null`）。重叠区间不相加。
- 规划澄清（`plan_clarification`）目前只有 `saved_at`、`blocked_at` 等字段，没有等待起止时间：本版不计入等你处理（§5.32.8 第 3 项）。

### 5.32.6 验证与验证执行统计

- 冻结命令：`task.extra.plan_verify.commands`（发布计划时固化）。`total = len(commands)`。
- 当前回执：`task.extra.engine_verdict`。`current` 为真，当且仅当同时满足：
  - `evidence_source` ∈ {`goal_report`, `codex_report`}；
  - `binding.plan_sha256` 等于 `task.plan_sha256`；
  - `binding.commands_sha256` 与冻结命令的规范化摘要相等（与 `engine/verdict.binding` 同口径）；
  - `binding.execution_run_id` 等于 `task.run_id`。

  此处只做身份比对，不读取工作树或源码指纹；源码身份由 `engine-verdict` 写入回执时核验（§5.18.6）。`plus_tool_results` 与旧 `verification_checks` 只用于历史审计，不计入。
- 计数（仅 `current` 为真时），按回执来源分别定义：
  - `goal_report`（Plus）：`passed = len(goal_check_coverage.matched)`；`failed` 为不在 `matched` 中、且存在 `exit_code` 为非零整数检查记录的冻结命令数。Goal 结构化报告是唯一结果来源（§5.18.6）。
  - `codex_report`：只计 `provenance = harness_observed` 的原生检查记录（§5.31），`model_declared` 不计。`passed` 为存在原生、`exit_code = 0` 检查记录的冻结命令数；`failed` 为其余存在原生、非零整数 `exit_code` 记录的冻结命令数。不以 `goal_check_coverage.matched` 计数，因双通道覆盖选择可能回落到模型通道（§5.32.8 第 6 项）。
  - `unconfirmed = total − passed − failed`，即其余冻结命令。
- 非 `current` 时：`passed = 0`、`failed = 0`、`unconfirmed = total`，`verify_runs` 为 `null`，避免旧回执显示为通过。
- `verify_runs`（仅 `current` 为真）：`runs = len(checks)`，`failed` 为 `exit_code≠0` 的记录数，`timed_out` 与 `command_not_found` 为对应标记数。不含耗时，不解析测试框架输出；用例数不在本版范围。

### 5.32.7 输出约束、阈值与重点

- 输出只含计数、枚举、核心时间与固定中文模板。不得包含 `worktree_path`、源码指纹、`binding` 原文、`output_tail`、命令原文或任何本机路径。
- 字段名须通过手机投影的私有键规则（`mobile_access.project`：子串 token、password、secret、credential、private_key、apikey、api_key、access_key、environment、config；后缀 `_path`、`_root`、`_file`、`_dir`、`_json`；精确键 `raw`、`spec`、`runtime`、`payload`、`repository` 等）。实现须以测试断言手机 `get-task` 响应保留 `retrospective`。
- 阈值（2026-10-23 已确认）：空闲段 120 秒；等你处理较久为单个等待分量 ≥ 600 秒；执行过长为单段执行 ≥ 3600 秒。
- `highlights` 最多 3 条，按 `repair_exhausted` > `review_not_passed` > `long_wait` > `long_execute` 排序，同类按时间倒序：
  - `repair_exhausted`：`automation.fix_round ≥ automation.max_fix_rounds`，上限取项目策略，不写死；标签「修复轮已用完」；
  - `review_not_passed`：周期内最近一次 `review_registered` 的 `conclusion ≠ pass`；标签「评审未通过」；
  - `long_wait`：仅门控开启时产生，标签「等你处理较久」；
  - `long_execute`：单段执行 ≥ 3600 秒（开放段计算到 `as_of`），标签「单段执行过长」，`at` 为该段开始时刻。

  `at` 为触发事件时刻，无明确时刻时为 `null`；`label` 由核心按固定模板生成。

### 5.32.8 决定与依赖（2026-10-23 冻结）

1. **直接写状态的登记**：claim 回滚（`task_workspace.py`）与 reconnect（`cmd_archive.py`）补登记 `status_change`（§5.32.2），并以测试覆盖。派发准备与发送的泳道内转移不登记。迁移导入不在本版范围。
2. **暂停**：全局与派发阶段的 `paused` / `unpaused` 窗口内，派发泳道改归其他（§5.32.3）。查询经 `task_id IS NULL` 条件读取，不读取心跳。
3. **规划澄清**：本版不新增 `plan_input_wait_intervals`，规划澄清不计入等你处理。
4. **耗时**：回执与 `verify_runs` 不含耗时，界面不显示耗时，本版不改引擎。若日后需要，须在检查记录新增 `duration_ms` 并由引擎写入，另立计划。
5. **§5.28 依赖**：投影读取 §5.28 的等待区间。门控关闭期间，等你处理、执行用时与「等你处理较久」重点不生效，界面显示「未汇总」。§5.28 验收后翻转门控，并同步验收等待统计。
6. **Codex 双通道**：回执保持现状，只保留模型行；原生通过而模型未通过时，原生通过计为未核验。不改 `codex_execution.py` 的覆盖选择。投影按 §5.32.6 只计 `harness_observed` 的原生记录。
7. **修复窗口**：另起修复任务（`fix_task_id`）时父任务不进入 `running`，`repair_window` 保持到 `done` 前，其间时段计入修复。v1 保持现状；界面修复泳道的说明文字须写明此口径。
8. **「已运行」→「已用时」**：`elapsed_seconds` 以 `as_of` 为终点，不随本机时钟走。标签改为「已用时」。界面仅在打开页面与手动刷新时请求，刷新前不增长，不做本地计时器。

### 5.32.9 验收（实现前的隔离测试清单）

- 等待区间：门控关闭时 `waiting`、`exec_seconds` 为 `null`，且不读取等待区间字段；门控开启时重叠区间按并集计，不相加；开放区间计算到 `as_of`；按周期裁剪。
- 分布守恒：`distribution` 中六个计算泳道（门控关闭）或七个泳道（门控开启）的秒数合计等于 `elapsed_seconds`；百分比合计为 100。
- 状态分段：答复后回到 `running` 时执行段恢复；等待期间不计入执行（门控开启时）。
- 状态登记：每条改变泳道判定的 `status` 写入路径都产生 `status_change`，含 claim 回滚与 reconnect；派发准备与发送的泳道内转移不要求登记，但不得改变判定。
- 暂停：全局暂停窗口内的派发段改归其他；派发阶段窗口同理；其他阶段暂停不改变判定；开放窗口计算到 `as_of`。
- 查询计划：全局暂停事件查询经 `EXPLAIN QUERY PLAN` 使用 `events_task` 索引（`task_id IS NULL` 条件）；心跳行不返回应用层。
- 事件量：同一任务注入 ≥ 5000 条 `heartbeat` 事件，结果与无心跳时一致。
- 截断：段数超过 200 时 `truncated: true`，合计与重点不变。
- 回执身份：`plan_sha256`、`commands_sha256`、`execution_run_id` 任一不符，或来源为 `plus_tool_results` → `current: false`；Codex 的 `model_declared` 不计为通过。
- 完成回退：`status=done` 且周期内无 done 登记时，`state=finished`，`ended_at` 取限制后的 `updated_at`。
- 只读：投影期间不产生写事务，不写 `runtime_operations`。
- 隐私：输出不含路径、哈希与命令原文；手机 `get-task` 保留该字段，键名不触发私有键规则。

## 5.33 Magpie 接管规划/评审模型入口（2026-11-22，kp-mag01）

### 5.33.1 范围与边界

- 接管对象只有规划端与评审端：规划端 = Codex CLI、Claude CLI、Pi-Desktop（Plus）；评审端 = Codex CLI、Pi-Desktop。执行端只保留 Pi-Desktop，其服务商由 Magpie 的 Pi-Desktop 插件维护，KaneoPilot 不注入任何 provider。
- Qoder 与 pi 后端不在接管范围，读不到 `agent.json` 时行为与 §5.22/§5.23 完全一致。
- KaneoPilot 不再保存 Magpie 时代之前那份服务商 base URL / key：接管生效即忽略 `~/.codex/config.toml` 的服务商段与 Claude 用户 `settings.json` 的 base/token 组合。

### 5.33.2 文件契约

文件：`~/Library/Application Support/KaneoPilot/agent.json`（`KANPILOT_MAGPIE_AGENT` 可覆盖，供隔离测试与自建目录）。

```json
{"baseURL": "http://127.0.0.1:3425/v1",
 "apiKey": "<magpie 为 KaneoPilot 单发的网关 key，可缺省>",
 "model": "opencode-go/deepseek-v4.1-flash"}
```

写入方是 Magpie 的 Agent 插件（`magpie-agent-kaneopilot`），KaneoPilot 只读。

### 5.33.3 裁决（冻结）

1. 文件不存在 → 未接管；`status()["reason"]` 说明「未接管：默认位置没有 agent.json」。
2. 缺 `baseURL` 或 `model`、`baseURL` 不是本机回环地址（127.0.0.1 / localhost / ::1）、JSON 损坏 → 一律未接管，并给出原因；**不得**用半份配置发请求。
3. `apiKey` 可缺省（回环网关默认不校验）；缺省时 `has_key=false`，子进程不带 Authorization。
4. key 值只允许出现在子进程环境里：不进 argv、不进 `config_args`、不进 SQLite、不进日志；命令与快照只暴露 `has_key`。

### 5.33.4 各端注入

- **Codex CLI（规划 + 评审修复）**：接管时忽略用户 `config.toml`，以合成服务商
  `model_provider="magpie"` + `model_providers.magpie.{name,base_url,wire_api="responses",requires_openai_auth=false}`
  经 `-c` 传给 `codex exec`；有 key 时追加 `env_key="KANPILOT_CODEX_PROVIDER_KEY"` 并把 key 放进子进程环境。模型取 `agent.json.model`，`model_config.model_source = "magpie"`。
- **Claude CLI（规划）**：接管时子进程设 `ANTHROPIC_BASE_URL`（`/v1` 去掉后的网关根）与 `ANTHROPIC_AUTH_TOKEN`（有 key 时），并移除同进程的 `ANTHROPIC_API_KEY`（不并存两种认证头）；模型同样取 `agent.json.model`。
- **Pi-Desktop（规划 + 评审 + 执行）**：不读 `agent.json`。KaneoPilot 该分支应保存
  `model_source="inherit"`，由 §5.23.3 的目录探针解析 Pi-Desktop 当前默认服务商；
  Magpie 接管后该默认即插件服务商 `plugin:local.magpie-piplus:magpie` + 别名
  `piplus-selected`，换模型不必改 KaneoPilot 配置。`custom` 五字段保留给显式钉住；
  钉住的 provider 被停用时仍按既有目录校验报错（不静默换服务商）。
  **inherit 语义（kp-mag06）**：接管前后留下的 `provider_id`/`model_id`/`thinking_level`
  属于残留，读配置即丢弃、探针与 `pi-desktop-catalog` 都不再使用；保存 inherit 只写
  `connection_file`/`permission_mode`。因此「`model_source=inherit` 却仍带旧 UUID」的块
  按纯 inherit 处理，不再报「provider 已禁用」。面板两种模式：**跟随 Plus 当前模型**
  （由 Magpie Agents 页决定）与**临时指定模型**（`custom`，只对该角色生效，从 Plus
  本地缓存目录选 provider/model/thinking）。

### 5.33.5 命令

`magpie-agent {path?}` → `{active, present, path, source, base_url, model, has_key, wire_api, reason}`，只读、脱敏；不含 key 与文件全文。

### 5.33.6 验收

- 无 `agent.json` 时，既有规划/评审测试全绿，`resolve_provider` 仍按 `config.toml` 解析。
- 有效 `agent.json`：Codex 解析出 `provider_id=magpie`，`config_args` 含 base_url / wire_api / env_key；key 只出现在 `env`。
- 无 key 时不产生 `env_key` 项、`env` 为空。
- Claude 子进程环境含网关根与 token；规划模型被替换为 `agent.json.model`，且 `model_source="magpie"`。
- 非回环地址 / 缺字段 / 坏 JSON：`active=false` 且带原因，规划链路行为不变。
- `KANPILOT_MAGPIE_AGENT` 指向任意临时文件即可复现上述分支，测试不连网关、不调用模型。


### 软件创建任务分支的命名（KP-BR01）

新建分支统一 `<type>/<YYYYMMDD>-<task_id>-<slug>`。日期取首次准备分支时的台北日期并在 Git 操作前冻结，重试、标题修改、重新规划不重新命名。保留完整任务 ID（标准名转小写），避免截断造成碰撞；不从标题中猜测另一个任务编号。类型支持 feat/fix/refactor/docs/chore/test：独立评审修复、评审成果恢复、构建修复为 fix；其他任务识别标题中的 conventional 前缀，无前缀默认 feat。slug 从标题提取小写 ASCII 字母数字并以连字符分隔，最长 48 字符；没有可用内容时用 task，不调用模型翻译或产生费用。构建修复用 build-<action_id前16位> 区分同任务的独立修复。

手动规划和自动接收共用核心 setting `task_branch_name:<task_id>`，在准备 Git 工作区前登记仓库和分支，跨入口接续沿用同一名称。手动准备还将工作区身份保存在既有 `task_workspace_preparing` intent 中。构建修复预览保持只读，候选名称纳入已有确认上下文，跨日未确认须重新准备，确认后沿既有 action/runtime_operations 冻结名称；评审恢复沿既有 review_repair_preparing intent。已登记的 delivery.branch、旧准备 intent、PR 与执行冻结材料保持原值，不自动重命名或重写。新执行 spec 将 delivery_branch 纳入阶段输入哈希；旧 spec 不新增字段。run 工作树必须严格匹配 SQLite 登记分支；历史未登记场景只兼容原精确旧名。

## 5.35 手动轨工作区（2026-12-19，KP-DT03）

编号说明：§5.34 留给在途的 KP-QC01（质量通道），本节从 §5.35 起，两者合入顺序不影响编号。

### 5.35.1 范围与边界

- 手动开发——任务记录、设计包、计划表、工作树与分支——由核心只读采集，投影成「工作区」快照。判断全部在核心，Swift 与 Android 只渲染投影。
- **只读**：不写任何登记仓库、任务记录、设计包或技能目录。git 一律带 `--no-optional-locks -c core.quotePath=false`，只用读命令（`worktree list`、`for-each-ref`、`status`、`log`、`diff`、`cherry`、`rev-list`、`rev-parse`），不 fetch、不联网。改记录、签字、合入、清理都由会话里的执行方做，Pilot 只给提示词。
- **和自动任务的关系**：独立包 `core/kanpilot/workspace/`，不导入引擎内部模块，只在 `attention-list` 汇合（§5.35.5）。不建 Kaneo 任务，不进调度，不计费，不写 `runtime_operations`。
- **规则来源**：判断规则逐条移植自 flow-board（`lib/collect.mjs`、`lib/rules.mjs`、`lib/qoder-progress.mjs`，冻结在本机 git 标签 `pre-pilot-migration` 之后只修 bug）。规范关、设计复核轮次、账本进度和技能提示词不另写判断，经技能桥接（§5.35.8）调用技能自己的函数。移植是否走样由对照工具（§5.35.7）判定，差异为零才算完成。
- **公开源码**：源码、夹具与文档示例不出现用户的项目名、路径、包名；这些只存在于用户数据（`settings` 与用户自己的文件）。

### 5.35.2 配置与快照（settings 键）

- `workspace_config`（JSON，经 `set-workspace-config` 写入）：
  - `links_file`：过渡期只读 flow-board 的 `links.json`（字段 `designRoot`、`registry`、`skill`、`repoRoots`、`packages`、`roadmaps`、`promptModels`、`onlyDesignProjects` 的语义同 flow-board；缺 `packages` 视为空表，flow-board 此时会报错）；缺省为空，工作区显示「未配置」。KP-DT04 再把对应关系迁进核心。
  - `node_path`：技能桥接用的 node；缺省按 `PATH` 查找 `node`（Mac 启动核心时已在 `PATH` 前补 `~/.npm-global/bin`、`/usr/local/bin`、`/opt/homebrew/bin`）。
  - `visible`：按项目开关，`{<project_id>: bool}`。没列出的项目取默认值：`links.json` 的 `onlyDesignProjects` 为真或缺省时，只打开仓库路径与某个设计包 `repo` 字面相同（规范化后比较，不解析软链接）的登记项目；为假时全部打开（DT00 D8）。缺省视为真是 Pilot 的取舍：flow-board 缺省为假，现用的 `links.json` 明写为真，所以两边显示一致。
- `workspace_snapshot`（JSON，只由扫描写：`workspace-scan` 与引擎刷新 §5.35.6）：最近一次扫描的投影（§5.35.4），外加 `core_version`（工作区代码 `core/kanpilot/workspace/*.py` 与桥接脚本的 SHA-256 前 12 位，换了判断代码旧快照即过期）、`links_file`（扫描用的文件）、`error` 与 `error_at`。快照不是状态源，删除后下一次扫描重建；读命令从不现扫。

### 5.35.3 命令

```json
workspace-view {project_id?: string}
workspace-scan {}
set-workspace-config {links_file?: string|null, node_path?: string|null, visible?: {<project_id>: bool|null}}
```

- `workspace-view`（只读，`query_only` 连接）：返回 `{configured, config, snapshot, scanned_at, age_seconds, stale, error}`。`config` 是当前配置（与 `set-workspace-config` 的返回同形，供设置页显示），`snapshot` 去掉 `core_version`、`links_file`、`error`、`error_at` 四个内部键。`stale` 为快照超过 180 秒或 `core_version` 与当前代码不同；快照的 `links_file` 与当前配置不同时按没有快照处理（`snapshot: null`、`stale: true`）。给了 `project_id` 时，`snapshot` 只保留带该 `project_id` 的记录、待体验、记录卫生、没收好的分支、设计包、计划表和计划项（`waiting` 随设计包过滤，`drafts`、`unregistered` 清空，`new_design.bases` 只留该项目仓库里的包）；项目不在 `visibility` 里返回 `not_found`。
- `workspace-scan`：扫描一次并写 `workspace_snapshot`，返回 `{configured, scanned_at, took_ms, counts, error, stored}`，`counts` 含 `waiting`、`planned`、`trials`、`open`、`signed`、`leftovers`、`drafts`、`hygiene`。未配置时返回 `configured: false` 与 `error`，不写快照。只写这一个键；同时有两次扫描时，`scanned_at` 较新的结果留下，输的一方返回 `stored: false`；扫描期间 `links_file` 被换掉或清空时，这次结果作废，同样返回 `stored: false`。扫描在子进程 `python -m kanpilot.workspace.worker` 里执行并自成进程组，超过 60 秒连同它起的 git、node 一起终止；失败（超时、links.json 读不了或不是 JSON、采集出错）时 `error` 写明原因，快照保留上次的投影，只更新 `error` 与 `error_at`。
- `set-workspace-config`：合并写 `workspace_config`。`links_file`、`node_path` 必须是存在的绝对路径（node 还要可执行），传 `null` 清除；`visible` 的值为 `null` 时删除该项覆盖、回到默认。返回写入后的完整配置。

### 5.35.4 投影

- **形状**：flow-board `--json` 第 2 版的结构，键名逐级由 camelCase 转为 snake_case（大写字母前加下划线再转小写，例如 `activityDays` → `activity_days`），值、顺序和数组成员不变；时间是毫秒时间戳。顶层：`version`（沿用 2）、`scanned_at`、`took_ms`、`waiting`、`planned`、`trials`、`open`、`signed`、`roadmaps`、`leftovers`、`drafts`、`projects`、`hidden`、`missing`、`no_records`、`unregistered`、`skill_error`、`new_design`。
- **Pilot 增量**（不参与对照）：
  - 每条任务记录（`projects[].items[]`、`trials[]`）加 `lane`（`strict`|`lean`|`null`）、`lane_basis`、`plan_tier`（`full`|`light`|`null`），取记录前 60 行里第一处「质量通道：」「计划档：」（统一开发流程 §1「分流」）：严格质量 → `strict`、最小修复 → `lean`，`lane_basis` 取行尾「（依据：…）」；完整档 → `full`、轻量档 → `light`。缺行或写的不是这些词为 `null`，界面显示「未分流」；Pilot 不推断。
  - 顶层 `hygiene`：可见项目里没有状态行的记录（状态 `unknown`），`[{project, rel, path, title, prompt}]`，`prompt` 是一段补状态行的提示词；Pilot 不猜状态（KP-DT03 D10）。
  - 顶层 `visibility`：`{<project_id>: {name, path, visible, default, has_design}}`，含全部登记项目。
  - `project_id`：设计包（`open[]`、`signed[]`）按 `repo` 归属，没收好的分支（`leftovers[]`）按另加的 `repo_path` 归属（它的 `repo` 只是文件夹名），计划表（`roadmaps[]`）与计划项（`planned[]`，另加 `roadmap_id`）按父设计包归属，待体验（`trials[]`）与记录卫生按所在项目归属；仓库没登记的为 `null`（这样的仓库已列在 `unregistered`）。

### 5.35.5 attention-list 汇合

- `attention-list` 响应新增顶层字段 `manual`，总是存在；原有 `items` 及其余字段逐字段不变（§5.27.3 A15 契约），旧客户端忽略 `manual`。`overview`、`list-tasks`、`desktop-status` 的 `attention` 段同源，同样带 `manual`。只读快照，从不现扫。
- `manual`：`{configured, scanned_at, stale, error, items: [...], counts: {...}}`，前四个字段的含义同 `workspace-view`。未配置时 `configured: false`、`items: []`、计数全为 0。快照不是当前代码能读的形状时 `items: []`、`stale: true`，`error` 写明原因，收件箱其余部分照常。
- `manual.items[]`：`{manual_id, kind, label, project_id, project_name, title, stage, who, next, since, days, recent, prompt, model, path, rel, branch, lane, plan_tier}`，每条都带全部字段，不适用的为 `null`。标签、句子和顺序沿用 flow-board 页面的「等你处理」，客户端只渲染，不再拼接或判断。
  - `package`（`waiting` 里的设计包），`label`：阶段 `land` →「收尾」；`who` 不是 `decide` →「派活」；阶段 `gate` →「定稿」；其余等用户判断的，验收记录多于一份 →「结论」，否则「签字」。
  - `planned`（`planned`），`label`：没有执行状态 →「下一步」；`doing`/`review`/`reviewing`/`accepting`/`accept`/`land` →「已开工」「待复核」「独立复核」「独立验收」「待体验」「收尾」。
  - `plan_done`（`roadmaps` 里 `end` 为 `finished` 的计划表），`label`「排计划」。
  - `trial`（`trials`），`label`「待体验」；`recent` 表示 14 天以内（`days <= 14`），条数在 `counts.trials_recent`，供折叠标题写「近 14 天 M 条」；折叠里全部列出，新的在前。
  - `leftover`（`leftovers`），`label`「没收好」，`title` 为分支名，`next` 写还差什么。
  - `next` 是整句：设计包拼上 `detail` 与「开工要等…签字」。`prompt` 只在有活可派时给，等用户判断的设计包为 `null`。
  - 顺序：计划下一项 → 做完的计划表 → 设计包（`waiting` 顺序，计划项的「收尾」插在只差清理的设计包之前）→ 待体验（新的在前）→ 没收好的分支（快照顺序）。
  - `manual_id` 为 `man_<kind>_<sha1(稳定键) 前 12 位>`，稳定键依次为：包编号；`计划表编号\0计划项编号`；计划表编号；记录路径；`仓库路径\0分支\0`，没推送的那条再加 `push`（主分支可以既没提交又没推送，是两条）。
- `manual.counts`：`{todo, waiting, planned, plan_done, trials, trials_recent, leftovers, leftovers_dirty, total}`。`todo` 是前三类之和，即 flow-board「等你处理」的数字；待体验和没收好分开计。`leftovers_dirty` 只数主分支以外、工作树里还有没提交文件的。
- 只读，没有 `allowed_actions`；客户端只提供「复制提示词」。手动事项不改变 `items` 的计数与角标口径，客户端分开显示。

### 5.35.6 刷新

- 引擎（`live`）每 60 秒刷新一次快照：仅在 `workspace_config.links_file` 已配置时；与 `workspace-scan` 共用同一个子进程入口和写入规则（§5.35.3），超时 60 秒，同一时刻至多一个，在后台线程里跑，不阻塞调度轮次；失败写进快照的 `error` 和引擎日志，不影响自动任务。引擎退出时终止还没跑完的扫描，不记为失败。`shadow` 诊断不扫描。
- `doctor` 的 `workspace` 检查项（离线，不扫描）：未配置时通过。已配置时 detail 写多少秒前扫描、是否过期、用哪个 node；`links.json` 不在、最近一次扫描失败或技能读不了时不通过，原因写在最前。`links.json` 没写 `skill` 只作说明。
- Mac 打开「需要你」时可以调用一次 `workspace-scan`；手机只读快照。

### 5.35.7 对照工具

- `python3 -m kanpilot.workspace.parity --links <links.json> --board <flow-board 目录> [--now <毫秒>]`：用同一个 `now` 分别调用 flow-board `lib/collect.mjs` 的 `collect(config, now)`（node 子进程）和核心 `collect`，比较投影之前的采集结果（camelCase，Pilot 增量都在投影里加，不进对照），去掉 `scannedAt`、`tookMs` 后逐字段比较；`null` 与缺省等同，NaN 与 ±Infinity 按 JSON 记为 `null`。无差异退出 0，有差异列出路径与两边的值并退出 1，只读核对没过或运行不了退出 2。
- 对照只读：运行前后所有登记仓库和链接仓库每个工作树的 `git status --porcelain --untracked-files=all`、设计目录逐文件 SHA-256 不变，通过时打印核对了多少工作树和文件。

### 5.35.8 技能桥接

- 核心用 `node` 运行随包的只读桥接脚本 `core/kanpilot/workspace/skill_bridge.mjs`，请求经 stdin 传入：`{skill: <技能目录>, ops: [{op: "gate", dir} | {op: "resume", dir} | {op: "prompt", name, args}]}`，按序返回结果。
- 只调用技能导出的 `gateState`、`designReviews`、`workflow.resume` 与 `prompts.<name>`（与 flow-board 调用的同一组）；不运行 `gate.mjs` 的命令行主流程，因为它在规范关打开时会顺手补记账本。
- 单次调用超时 30 秒。找不到 node、技能目录缺失或模块加载失败时，投影的 `skill_error` 写「技能读不了：<首行原因>」（与 flow-board 同文），设计包没有「规范」那一格，其余照常。
