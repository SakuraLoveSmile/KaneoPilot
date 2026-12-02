# KP-DL01 检查重跑判定

从旧草稿 #27 移植检查轮次修复，使用现有「发布」页。目标 `dev`，分支 `fix/20261202-kp-dl01-check-rerun-identity`，工作树位于项目登记目录下的 `20261202-fix-kp-dl01-check-rerun-identity`。

在 PR 读入口核对重名 Actions 作业的 run、job ID 和尝试号，页面、合并、AI 修复和手动重跑共用结果。不同 run、同次尝试重名以及缺证场景均保留原检查。保留既有终态检查和发布操作。

本地在隔离环境验证了同一运行重跑通过、运行中、失败，独立运行同名，以及历史缺失或有歧义的场景。相关核心套件通过 260 项及 66 个子测试。旧页面测试改为要求缺少运行身份的记录各自可见、各自阻塞；同一运行可折叠的场景由带 GitHub 作业历史的读入口测试覆盖。

[PR #41](https://github.com/SakuraLoveSmile/KaneoPilot/pull/41) 的 `1ae36d0` 通过 [Packages 540](https://github.com/SakuraLoveSmile/KaneoPilot/actions/runs/46846225745)。首轮 Android 依赖下载收到 Maven Central HTTP 429，同一提交重跑失败作业后通过。PR 合入 `dev` 的提交为 `8e7e940`。[旧草稿 #27](https://github.com/SakuraLoveSmile/KaneoPilot/pull/27) 已关闭。

只读核对真实 Actions 运行 `45126293173` 的 macOS 打包历史，首次失败、重跑成功，代码选中成功作业并排除旧修复候选。#39 的两个独立 Android 作业分别保留。云端构建 540 的独立 macOS 客户端使用隔离夹具验证「发布」页，同名作业分列一项失败和一项通过，通过行标为「重跑 1」，两行各有日志入口。

状态：待体验。组合提交 `8e7e940` 通过 [dev 集成检查](https://github.com/SakuraLoveSmile/KaneoPilot/actions/runs/46851672485)，经 [Packages 542](https://github.com/SakuraLoveSmile/KaneoPilot/actions/runs/46851971482) 发布[开发版 v0.6.2-dev.542](https://github.com/SakuraLoveSmile/KaneoPilot/releases/tag/v0.6.2-dev.542)。注释标签与 manifest 指向同一源码。下载的 Android APK、macOS DMG、manifest 与 SHA256SUMS 已核对，正式版 latest 仍为 v0.6.0。
