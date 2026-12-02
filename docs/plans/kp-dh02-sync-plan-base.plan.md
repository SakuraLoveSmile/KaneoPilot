# KP-DH02 规划前同步目标分支

状态：待体验。目标分支 `dev`，交付渠道为开发版。

- 任务分支 `fix/20261202-kp-dh02-sync-plan-base`，工作树位于统一根目录 `personal-kaneopilot/20261202-fix-kp-dh02-sync-plan-base`。起点 `6267912`。
- 首次开始规划时，手动发布任务与自动 PR 任务读取远端目标提交。如本地有同历史的未推送提交，或远端不可用但存在已知目标的本地版本，由用户在规划面板选定本次任务基线。既有工作树继续使用已登记的 SHA。旧 Music 分支和 PR 不在此任务范围。
- 验收覆盖落后、分叉、换根、离线、候选变化、自动任务恢复、独立评审修复以及主工作区内容保护。以隔离裸仓库及假 Kaneo 运行核心测试；Swift 编译、打包走云端，使用隔离客户端核对按钮和所提交的 SHA。

## 实测

- [PR #36](https://github.com/SakuraLoveSmile/KaneoPilot/pull/36) 已合入 `dev`，合并提交 `38770379be7a416d5b0702e2e45ed352df48fb41`。该提交的本地 Python 3.11 隔离回归通过 288 项及 18 个子测试。云端 [分支检查 #523](https://github.com/SakuraLoveSmile/KaneoPilot/actions/runs/46802320633) 和 [PR 检查 #524](https://github.com/SakuraLoveSmile/KaneoPilot/actions/runs/46802323562) 通过。PR 首次 Android 下载依赖遭 Maven HTTP 429，重跑通过。
- 在 Mac 上运行云端签名预览包，以临时 Git 仓库、隔离数据库和模拟 Kaneo 任务调用实际规划核心。选择远端后，排队请求冻结 `8a5310de`；两个任务断线时都展示本地 `77721a97`，点击其中一项只提交这一项。另一项恢复连接后点击「重试同步」成功。核对了每次请求及主工作区未提交文件。未启动付费规划或执行，未操作真实 Music 任务。
- [开发版 v0.6.2-dev.526](https://github.com/SakuraLoveSmile/KaneoPilot/releases/tag/v0.6.2-dev.526) 已发布。[Packages #526](https://github.com/SakuraLoveSmile/KaneoPilot/actions/runs/46805343070) 在合并提交上完成。已下载 DMG、APK、manifest 和 SHA256SUMS，核对发布资产摘要、版本、分支、来源提交和包体大小；只读挂载 DMG，验证 App 签名和包内四个受影响的核心源码。Android 未做真机安装，日常使用的 Mac 客户端未替换。开发版通道可获取本次更新。
