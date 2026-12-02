# KP-DH01 修复无共同祖先的 PR 交付

目标是让新手动发布任务避开已被远端替换的旧历史，在创建 PR 前识别不兼容的既有任务。线上案例为 Sakura-Music 任务 `kdwzz9mnon5yrvboan1qedmv`。原任务基线 `3f70500`，远端 main 为 `a6c21a5`。

任务分支 `fix/20261202-kp-dh01-pr-base-history`，工作树 `personal-kaneopilot/20261202-fix-kp-dh01-pr-base-history`。用户确认合入 dev 后发布开发版。规格见 `docs/release-contract.md`。沿用固定 CLI、SQLite 结构和评审身份。

验证覆盖首次手动规划、原工作区脏文件保全、真实 Git 裸仓库、GitHub 只读对比、PR 写回执与重复交付。真实 Music 恢复分支从当前 main 迁移两次提交，修复补丁一致。恢复 PR 为 [Sakura-Music #38](https://github.com/SakuraLoveSmile/Sakura-Music/pull/38)，两个触发事件共八项检查通过。旧任务、分支和评审记录保留。

状态为实现中。合入与发行后核对来源提交、开发版标签、资产和工作树归属。
