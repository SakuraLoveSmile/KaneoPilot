# KP-CI01 减少 PR 的重复构建

任务分支 `chore/20261202-kp-ci01-packages-triggers`，基线 `9bd8dc7`，目标 `dev`。工作树位于项目登记目录的 `20261202-chore-kp-ci01-packages-triggers/`。

PR #39 的分支推送和开 PR 分别触发了 Packages（运行 `46834579867`、`46834673022`）。将分支推送限定为 `dev`、`main`。任务分支由 PR 触发检查，开 PR 前可手动构建。发布标签、手动入口和检查项目沿用现有配置。

本地验证：新增触发规则测试在旧配置上失败，修改配置后 `python3 -B scripts/tests/test_packages_workflow.py` 全部 26 项通过。云端验收看同一任务提交是否只有一条 `pull_request` 运行，合入后再核对 `dev` 的 `push` 运行。
