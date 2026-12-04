# KP-WS04 统一项目工作树目录标识（Project-ID）

- 状态：待体验
- 创建日期（Asia/Taipei）：2026-12-02
- 分支：`fix/20261202-kp-ws04-unified-project-worktree-root`
- Worktree：`/Users/sakurasep/Documents/Code/Project/Project Worktree/personal-kaneopilot/20261202-fix-kp-ws04-unified-project-worktree-root`
- 基线：`origin/dev` (`9bd8dc7`)；合入目标：`dev`

## 目标与范围

统一 `Project Worktree` 下的项目级容器目录命名，消除手工/Agent 工作树使用 `personal-*` / `fork-*` 而 KaneoPilot 自动化使用原始仓库目录名（如 `Music`）的双轨现象：

1. 在 `core/kanpilot/constants.py` 新增 `project_dir_name(repository)`：
   - 优先读取 `<repository>/AGENTS.md`（非符号链接普通文件）中的 `Project-ID: <id>`（优先解析 `development-workflow` 受管块，并校验小写字母/数字/单连字符格式）；
   - 未声明时按父目录自动映射：`Personal Project` → `personal-<slug>`、`Fork Project` → `fork-<slug>`；
   - 均不命中时回退为仓库目录名（保持独立目录或测试夹具兼容）。
2. `core/kanpilot/worktree_pool.py` 的 `project_root()` 使用 `constants.project_dir_name()` 计算新任务 `Project Worktree/<项目标识>/managed-worktrees`，同时对仍登记在旧全局根或旧 `<仓库名>/managed-worktrees` 的历史任务（`delivery`、`pending`、`worktree_slots`）保持原根固定。
3. `core/kanpilot/release_verification.py` 的 `_worktree_path()` 同步使用 `constants.project_dir_name()`（与 `docs/release-contract.md` 的 `<项目标识>` 约定一致），已固化 `worktree_path` 的历史验证记录保持不变。
4. 同步更新 `docs/protocol.md` 中 KP-WS03/KP-WS04 段落。

## 边界与不动项

- 不修改分支命名规则（沿用 KP-BR01），不移动已有任务目录或修改运行中 `kanpilot.db`。
- 不运行 Xcode/Gradle 编译，只跑本地隔离 Python 测试套件。

## 验证记录（2026-12-02）

- `git diff --check` 与 `python3 -m compileall -q core/kanpilot`：通过。
- 本机 19 个仓库实测 `constants.project_dir_name()`：`Personal Project/*`（16 个）均解析为 `personal-*`，`Fork Project/*`（3 个）均解析为 `fork-*`。
- 核心工作树与补验证隔离套件（`cd core && python3 -m pytest tests/test_project_plan_lifecycle.py tests/test_worktree_pool.py tests/test_release_verification.py tests/test_worktree_retention.py tests/test_worktree_layout_migration.py tests/test_worktree_status.py -q`）：`129 passed, 36 subtests passed`。
- 集成流水线套件（`python3 -m pytest tests/test_auto_pipeline.py -q`）：`12 passed, 4 subtests passed`。
- 未验证项：云端 `Packages` 完整分片与打包构建、更新安装后的真实调度任务运行。

## 2026-12-04 开发版与收尾

- [PR #39](https://github.com/SakuraLoveSmile/KaneoPilot/pull/39) 合入 `dev@83f9ecd`。合并后的工作树、补验证和自动流水线隔离套件在 Python 3.11 下通过 141 项测试、40 个子测试。
- [Packages #544](https://github.com/SakuraLoveSmile/KaneoPilot/actions/runs/47253856241) 已发布[开发版 v0.6.2-dev.544](https://github.com/SakuraLoveSmile/KaneoPilot/releases/tag/v0.6.2-dev.544)。17 个作业成功，可选全文探针按条件跳过。注释标签指向合并提交。四项公开资产均已下载，GitHub digest、安装包大小与清单校验通过。
- 只读挂载 DMG 并验证签名。随包解释器与核心在临时 SQLite 中验证了显式项目标识、Fork 目录回退、历史准备中的执行路径、新补验证路径和已登记补验证路径。已安装客户端操作与真实调度任务尚待体验。
- 已核对远端、本地和实际目录，原 WS04 任务分支和工作树均已清理。
