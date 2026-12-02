# KP-DH01 修复无共同祖先的 PR 交付

目标是让新手动发布任务避开已被远端替换的旧历史，在创建 PR 前识别不兼容的既有任务。线上案例为 Sakura-Music 任务 `kdwzz9mnon5yrvboan1qedmv`。原任务基线 `3f70500`，远端 main 为 `a6c21a5`。

任务分支 `fix/20261202-kp-dh01-pr-base-history`，工作树 `personal-kaneopilot/20261202-fix-kp-dh01-pr-base-history`。用户确认合入 dev 后发布开发版。规格见 `docs/release-contract.md`。沿用固定 CLI、SQLite 结构和评审身份。

验证覆盖首次手动规划、原工作区脏文件保全、真实 Git 裸仓库、GitHub 只读对比、PR 写回执与重复交付。真实 Music 恢复分支从当前 main 迁移两次提交，修复补丁一致。恢复 PR 为 [Sakura-Music #38](https://github.com/SakuraLoveSmile/Sakura-Music/pull/38)，两个触发事件共八项检查通过。旧任务、分支和评审记录保留。

状态为待体验。[KaneoPilot PR #35](https://github.com/SakuraLoveSmile/KaneoPilot/pull/35) 已合入 dev。实现提交为 `f16c3b1`，开发版构建提交为 `2288e7e`，两者文件树一致。

- 在 dev 基线上运行规划、GitHub 适配、交付、评审、构建修复和端到端演练的隔离套件，182 项通过；演练类按既有规则跳过 6 个继承的重复用例。
- [Packages #520](https://github.com/SakuraLoveSmile/KaneoPilot/actions/runs/46788304479) 的 17 个必需作业全部成功，可选会话探针未启用。PR 检查中的 Android 下载曾遇到 Maven Central 429，单独重跑后通过。
- [开发版 v0.6.2-dev.520](https://github.com/SakuraLoveSmile/KaneoPilot/releases/tag/v0.6.2-dev.520) 的注释标签、manifest 源码和 dev 构建提交一致。下载的四项资产均与 GitHub 摘要一致，两个安装包及 manifest 通过 SHA256SUMS 校验。
- 在 Mac 只读挂载发布 DMG，签名和版本核验通过。使用包内 Python 与核心只读核对真实 Music 仓库，新任务选中 `a6c21a5`，旧头 `394ce81` 报无共同祖先，恢复头 `c91a764` 通过。宿主 App 保留原版本，新版桌面安装体验和手机耗电实测待验。
- 本任务的 KaneoPilot 开发工作树在合入、发版及包核验后按约定收回。Music 的恢复 PR 等待合并，其工作树保留供评审。旧 Pilot 卡片仍绑定旧提交和评审。
