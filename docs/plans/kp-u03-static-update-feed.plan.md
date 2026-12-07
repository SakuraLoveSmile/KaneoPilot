# KP-U03：软件更新静态索引与限流恢复施工方案

## 概要

让 Mac 客户端在共享代理出口的 GitHub 匿名 API 额度耗尽时，仍能正常发现正式版和开发版。正常检查改读本仓库的静态更新索引；索引不可用时有限回退既有 API；两个入口都失败时说明原因、恢复时间与上次成功检查时间。下载、校验、安装确认和用户数据边界沿用现有流程。

- 项目：`personal-kaneopilot`；任务：`KP-U03`；创建日期：2026-12-07（Asia/Taipei）。
- 实施状态：**待体验（浅色外观未在共享桌面核验；其余验证通过；仅合 dev，main 未包含）**。T1–T5 已执行：T4 preview run `47777294313` 全部必需 job 通过，A6–A10 584 assertions 通过，A11 五场景在 1180×760/900×600 深色通过；T5 已合入 `dev`、初始化 `updates` 索引并发布开发版 `v0.6.2-dev.561`，A12 只读探针通过。用户明确确认前不得写“已验收”。
- 权威交接件：本文件。执行记录继续写在本文件末尾，不复制到其他平台维护另一套规则。
- 已确认方向：用户同意采用“静态更新索引 + 错误分类与退避”，并要求在独立任务 worktree 实施。本文件最初是交接方案；现已按实施指令完成 T1–T5（合入 dev、初始化索引、发布开发版），正式稳定版与 main 回合仍未执行。
- 本轮覆盖：Mac 更新器、Packages 发布与索引恢复入口、对应文档和验证。Android 客户端保持原更新方式与正式版规则；索引保留两平台资产信息，方便以后独立接入。
- 不增加服务端、域名、付费服务、客户端 Token、第三方依赖或 SQLite 迁移。不改变版本排序、通道默认值、自动下载偏好、安装确认、安装助手及安全退出规则。

### 接手起点与可移植执行方式

调查基线为 `dev` 的 `7c4b2d344e46e6306589e3e625d6750eb2fa764d`，已与当时远端核对。主检出 `main` 为 `0393fd865484f375ab859122ef91a284ea71a134`，尚不含完整开发版通道实现，**不能直接从该旧 main 实现本任务**。执行时重新核对远端 `dev`，从包含上述基线的最新 dev 建任务分支；若目标行为已变化，先修订受影响条目。

- 调查主仓库：`/Users/sakurasep/Documents/Code/Project/Personal Project/KaneoPilot`，当时有多个其他任务的未跟踪文档和 `.archify/`，全部保留；`KP-QC01` 的其他工作树也不属于本任务。
- 计划原始交接工作树（历史）：`/Users/sakurasep/.codex/worktrees/kp-u03-static-update-feed/KaneoPilot`；分支 `docs/20261207-kp-u03-static-update-feed`；基线为上述 dev。该位置遵循此前 Harness 的上级工作树约束；计划现已转入项目约定 worktree 并提交，旧树不迁移、不自动删除。
- 其他机器用其真实检出根作为 `<repo>`，所有源码路径均相对 `<repo>`。不要求复用本机绝对路径、Codex MCP、聊天记录、特定模型、技能安装目录或子智能体 API。
- 开工前在实际执行目录运行 `git status --short`、`git branch --show-current`、`git rev-parse HEAD`、`git worktree list --porcelain`，再核对远端 dev。项目只读 snapshot 脚本存在时可用，但不是可移植前置条件。
- 新工作树服从执行环境生效的上级约束；没有覆盖时遵守项目 AGENTS.md 的中央目录与分支命名。不要迁移已有工作树。可在本交接树继续实施，但应先记录新基线及文档归属，避免计划遗漏。
- 核心能力需求：读写仓库、Git、Python 3.9+、GitHub Actions；GitHub 操作示例使用 `gh`，无 `gh` 时可用等价官方 REST/网页操作，语义、权限和验证不能改变。凭据走现有环境，不粘进命令、文件或日志。
- 一个执行者可按 T1→T2→T3→T4→T5 串行完成。具备符合项目白名单的子智能体时，T2 与 T3 可在 T1 冻结后并行，文件归属见各步骤；不要求并行，不递归分派。规划阶段子智能体调用因模型配置错误失败，本文件的调查结论均由主执行者亲自核对，未冒称独立专家审查通过。

### 已核实的事实

| 证据 | 本轮结论与限制 |
| --- | --- |
| 已安装 App 的 Info.plist | `0.6.2-dev.551`，构建 551；该标签源码提交为 `669082bf66ee59a6bafd8df2adbcf89bd2a89e82`。 |
| 沿系统代理 `127.0.0.1:7890` 访问更新 API | `/releases/latest` 与 `/releases?per_page=100` 均复现 HTTP 403，`X-RateLimit-Limit: 60`、`Remaining: 0`，正文为 `API rate limit exceeded`。这是同机同代理的诊断响应，未抓取 App 原始响应。 |
| 当时 Raw 连通性 | `https://raw.githubusercontent.com/SakuraLoveSmile/KaneoPilot/dev/scripts/tests/fixtures/update-version-vectors.json` 返回 200。只证明该时点该路径可用，不承诺 Raw 或资产下载永不受限。 |
| `SoftwareUpdate.swift` 的 `newestRelease`、传输配置及 `checkResponse` | 正式通道一次 API，开发通道两次；匿名、ephemeral、忽略本地响应缓存；错误只显示状态码，未使用限流原因与时间。 |
| `SoftwareUpdateManager.checkIfDue/check` | 正常周期为 6 小时，失败也更新 `lastAttemptAt`；手动入口没有冷却。失败恢复先前 phase，可能留下“尚未检查”或旧“当前最新版”状态，需明确标注本次失败。 |
| `release_bundle.py` 的 `prepare/publish` 与 Packages `publish` job | 有冻结清单、资产哈希校验、annotated tag 身份检查、draft→公开流程与共享发布锁；可以在其后接索引生成。已发布 Release 的重跑保持只读。 |
| 鉴权读取当前正式版及 updates ref | 当时 `/releases/latest` 为 `v0.6.0`，四项资产含 SHA-256 digest；`refs/heads/updates` 为 404。不把历史文档提到的 `0.6.1` 当成当前 latest；实施时重新读取。 |

## 交付物

| 文件或资源 | 用途与唯一写入归属 |
| --- | --- |
| 新增 `scripts/update_feed.py`、`scripts/tests/test_update_feed.py`、`scripts/tests/fixtures/update-feed-v1.json` | T2 发布负责人：生成、验证、原子提交索引；Python 隔离测试与 Python/Swift 共用的有效契约样例。 |
| `.github/workflows/packages.yml` | T2 发布负责人：发布后刷新、单独刷新模式、权限与并发接入。 |
| `scripts/release_bundle.py` 与现有发布测试 | T2 仅在复用纯版本/身份校验函数或必要接入时修改；不得改变不可变 Release 的既有语义。 |
| `macos/KaneoPilot/Core/SoftwareUpdate.swift`、`SoftwareUpdateManager.swift` | T3 Mac 负责人：读索引、保留原校验、回退、结构化错误与检查调度。 |
| `macos/KaneoPilot/Views/SoftwareUpdateSection.swift`、`macos/tests/software_update_main.swift`、`software_update_ui_main.swift`、`run-software-update-fixtures.sh` | T3 Mac 负责人：错误与等待状态、隔离业务、只读公网探针及其云端身份信息、原生 UI 核验场景。 |
| `docs/build-release.md`、`docs/protocol.md` 更新器入口、`docs/ui-spec.md` 受影响说明 | 主控/T1、T4：把本文件冻结规则落实为发布/更新规范，替换原有 API 请求数等过时描述，不复制互相冲突的规则。 |
| 远端 `updates` 分支的根文件 `channels.json` | T5 才创建/更新；只保存公开发行信息，不混入 app 源码、令牌、本机路径、调度数据或私人日志。 |

## 功能与交互

基线是用户截图中的设置→软件更新卡片，以及 `SoftwareUpdateSection`。保留版本、构建、检查/下载/安装操作、发布说明、最近成功时间、安装结果、更新偏好及两档通道的现有顺序。只在现有状态/错误区域增加必要文案，检查按钮增加冷却语义；不改布局、组件库、颜色体系和全局 token。

| 情况 | 可观察结果 |
| --- | --- |
| 索引有效、无更高候选 | 正常显示已是最新；最近成功时间更新；匿名 GitHub API 请求数为 0。 |
| 索引有效、有更高候选 | 校验固定版本清单后提供候选；是否自动下载继续按原偏好；安装仍须确认。 |
| 索引暂不可用、API 成功 | 完整按原通道规则检查后成功，不展示过期索引候选；可在诊断中记录使用兼容来源。 |
| 索引不可用且 API 额度耗尽 | “检查更新失败：GitHub 请求额度已用完，预计 HH:mm 后恢复。上次检查结果尚未刷新。”有有效恢复时间才显示时间；没有则显示“稍后重试”。 |
| 非限流 403 | “更新来源拒绝访问（HTTP 403），请检查网络或代理后重试。”不得一律解释为额度耗尽。 |
| 检查失败但此前显示已是最新 | 状态改为“本次检查失败，上次成功检查：…”；保留原成功时间，不称本次成功。 |
| 已有候选/已校验下载包，之后检查失败 | 保留可恢复成果并注明“上次检查发现的版本”；不得重新触发自动下载、把旧候选当本次发现，或删除安装备份。已有完整校验包仍沿原规则提供安装。 |
| 手动冷却或自动等待中 | 提示下一次可检查时间；等待不持续占用 busy phase。发布说明可打开；API 冷却不阻止后续独立检查静态源。 |

复用 `.kpSmall`、`.kpBody`、原错误红色和现有间距。长错误允许换行，时间使用当前用户时区和本地化格式。900×600 和 1180×760、浅深色均应可读；只验证受影响区块。规划阶段使用现有截图和源码，尚未对新实现做原生界面实测。

## 关键设计决策

### 1. 固定来源与 v1 索引契约

固定公开入口为：

```text
https://raw.githubusercontent.com/SakuraLoveSmile/KaneoPilot/updates/channels.json
```

新增传输白名单只允许该 HTTPS host、仓库、分支和精确路径；禁止 userinfo、查询串、非 443 端口及任意 Raw/仓库路径。重定向继续校验每一跳，跨源不携带 Authorization/Cookie，不能因增加来源放宽现有资产白名单。该固定 Raw URL 应直接响应；异常跳转到未授权路径按来源校验失败处理。

顶层必填 `schema_version`（整数，恰为 1）、`repository`（恰为 `SakuraLoveSmile/KaneoPilot`）、`generated_at`（UTC RFC3339）、`channels`。`channels` 必须同时有 `stable` 与 `dev` 两个键，每个值为下列 entry 或 null；两者都 null 为无效索引。只有发布端已确认对应通道确实无公开版本时才可写 null，接口错误不能当成“没有版本”。

每个 entry 的形状：

```text
entry = {
  source_sha: 40 位小写十六进制字符串,
  build_number: 正整数,
  manifest_sha256: 64 位小写十六进制字符串,
  release: {
    tag_name: 合规的 vX.Y.Z 或 vX.Y.Z-dev.B,
    html_url: 本仓库该标签的固定发布页,
    draft: false,
    prerelease: stable 为 false / dev 为 true,
    body: 公开说明文本，最多 16384 UTF-8 字节且不截断编码,
    assets: [{ name: 字符串, browser_download_url: 固定版本资产 URL, size: 正整数 }]
  }
}
```

`release` 采用现有 `GitHubSoftwareRelease` 可解码的最小形状，便于复用原解析器；它是发布流程验证后生成的快照，不冒称客户端本次调用了 GitHub API。`assets` 恰含该版本 APK、arm64 DMG、`manifest.json`、`SHA256SUMS` 四个唯一条目，名字与 URL 必须由标签按既有规则推导，不接受索引任意指定的下载来源。两平台元数据均保留，当前仅 Mac 消费。

HTTP 响应限制为 512 KiB（流式读取时也检查），数值拒绝布尔值、负数、浮点、溢出；必填字段、类型、重复身份、通道和来源均严格校验。同一 schema 中无关新增字段可忽略，不据此改变既有规则；未知 schema 明确报“不支持的更新索引格式”，不能回退掩盖。`generated_at` 表示索引生成时刻，不能拿它代替本机成功检查时间，也不能仅因长时间没有发布而认定索引过期。

共享 JSON 夹具必须是可解析、完整且内部一致的模拟版本/资产/清单样例，明确标注测试来源；无效变体由测试构造。Python 与 Swift 读取同一份夹具，路径按脚本/仓库根解析，不能依赖某 Harness 的当前目录。schema 说明正式落入 `docs/build-release.md` 后，以该节为权威，本计划引用其落地修订。

### 2. 候选选择与校验责任

1. 正式通道只读 stable 候选；开发通道在 stable 和 dev 中按既有 `SoftwareVersion` 取更高者；两档均拒绝 `-test.N`。通道默认值、旧偏好迁移和安装版本/构建号递增规则不变。
2. 先完整验证索引及各 entry 的身份形状。候选不高于已装版本时，沿现有 `latestUpdate` 行为返回无更新，不下载该候选 manifest；不要使历史低版本包形态影响当前版本检查。
3. 胜出且更高时，从标签推导的不可变 URL 取 manifest，核对 `manifest.json` 资产大小、`manifest_sha256`、`source_sha` 与 `build_number`，然后交原 `SoftwareReleaseParser` 核对版本、通道、分支、macOS 架构、资产身份等。新增检查不能替代现有 `validate/verifyPackage` 和安装助手校验。
4. 任何索引/胜出清单的结构、身份、大小、哈希、来源或通道校验失败，整次检查失败；不得换较旧候选、换 API 或使用旧缓存声明成功。已选定候选的 manifest 网络失败同样报告该候选不可验证，不降为其他版本。
5. 安装包仍从本仓库固定标签资产下载，继续做包大小、SHA256、签名指纹及安装时身份检查。索引哈希是同一 GitHub 信任边界内的完整性绑定，不宣称增加了独立数字签名或离线发布者认证。

### 3. 回退、错误分类与调度

每次检查最多读取索引一次；本次不做立即重试。索引阶段遇到 DNS/连接失败、超时，或 HTTP 403、404、408、410、429、5xx 时，允许尝试一次原 API 检查；正式通道最多一次 API、开发通道最多两次 API。两个元数据来源不混合，不用索引的 stable 搭配 API 的 dev。取消、证书校验失败、非法重定向、响应超限、JSON/身份/哈希/通道或 schema 错误不允许回退。选定候选后的 manifest 失败不触发来源回退。

回退 API 使用原候选算法与大小限制。本任务不增加匿名分页扫描；发布端索引生成需完整分页，但兼容回退保留旧 API 前 100 项的能力边界。若 API 冷却尚未结束，跳过整个 API 回退，不发一次请求探测；保留静态源原错误并说明兼容接口的可恢复时间。双来源失败应保留两段简短来源诊断，不用后一个错误覆盖前一个；不原样显示任意服务端 HTML/JSON。

传输错误应携带来源（index/api/manifest/package）、HTTP 状态、经过筛选的限流字段及计算后的可恢复时间。错误正文最多读取 4 KiB，仅用于识别 GitHub 明确的 rate-limit 信息；UI 使用固定中文模板，不显示出口 IP 或整段原文。日志不写请求认证头、签名下载 URL 查询串或任何 Token。

| 响应 | 分类与重试时间 |
| --- | --- |
| API 403 且 `X-RateLimit-Remaining=0`，或 GitHub JSON 明确 `API rate limit exceeded` | 主额度耗尽；用有效 `X-RateLimit-Reset` 计算恢复时间。 |
| API 403 且 GitHub 明确 secondary rate limit；或 HTTP 429 | 限流；优先有效 `Retry-After`（秒数或 HTTP-date），缺失时等待 15 分钟。 |
| 其他 403 | 访问拒绝；不能归类为额度耗尽，也不能推断 Token 失效。 |
| 其他暂时网络/5xx 错误 | 来源暂不可用；不在同次检查中循环重试。 |

有多个有效服务端限制时间时取较晚者，加 5 秒余量。尽量用响应 `Date` 与本机接收时间的差校正服务端绝对时间；时间无效、已过期或缺失时用 15 分钟。持久化等待至少 60 秒、最长 24 小时，异常值不能永久锁住更新。所有时间计算要能注入时钟测试，不能在测试中真等到重置。

- 成功后的自动检查仍为 6 小时；完整失败后下次自动尝试为 15 分钟，取消不当成网络失败。失败不能再因 `lastAttemptAt` 被动等满 6 小时。
- 任意两次实际手动检查至少间隔 60 秒，冷却持久化以防重启绕过；忙碌期间继续禁止重复检查。自动触发同样遵守最小间隔。
- 检查按钮只受 busy 和 60 秒最小间隔约束；15 分钟自动重试、6 小时正常周期与 API 冷却不额外禁用该按钮。用户修改网络后，最小间隔到期即可手动重新读取静态源。
- API 的 `apiNotBefore` 单独保存，只约束 api.github.com 的兼容检查；静态源每到正常/失败调度时仍可尝试。切换通道不清除 API 冷却。不要直接在传输层共享一把“所有 GitHub 域名都禁用”的锁。
- 沿用 `softwareUpdate.lastCheckedAt/lastAttemptAt` 语义；新增 `softwareUpdate.nextAutomaticCheckAt`、`softwareUpdate.nextManualCheckAt`、`softwareUpdate.apiNotBefore` 仅为本地偏好，不进 SQLite。旧安装无新键时沿旧值计算首次是否到期，已经到期允许检查，不凭缺键启动连续检查。
- `SoftwareUpdateServing` 的检查输入需含通道、已装版本和 API 冷却截止；成功结果需含 `candidate`（可空）和 `source`（index/api）。内部 Swift 命名可按现有风格确定，T3 一人同步所有调用点与假服务；不维护两套候选算法。API 成功时可清除其冷却；静态成功不提前清除尚有效的 API 冷却。
- 继续使用 `channelEpoch`、下载 generation 和取消传播，旧请求晚返回不得覆盖当前通道的候选、错误、下一次检查时间或缓存。仅 transport 已确认的 host 限流信息可记为共享 API 冷却。

本轮不新增完整索引磁盘缓存或 ETag 框架：复用既有候选、下载包与最近成功时间；60 秒手动冷却和正常周期已控制重复请求。Raw/CDN 仍可能短暂缓存旧索引，不能保证即时可见；发送合适的重新验证请求头并保留已安装版本的防降级判断，不用随机查询串改变白名单。

### 4. 发布端生成、原子更新与恢复

新脚本提供 `python3 scripts/update_feed.py reconcile --dry-run`（只读生成差异）与 `python3 scripts/update_feed.py reconcile`（实际更新）。只读模式可本地运行；写模式仅允许 GitHub-hosted Actions，沿用现有 Actions 环境守卫。测试调用纯逻辑和假 API，不伪造 Actions 环境执行真实写操作。实际仓库、分支和路径固定为上述来源，写操作使用 job 的 `contents: write` Token，客户端不接触它。

生成步骤固定如下：

1. 使用鉴权 API 读 `/releases/latest` 作为 stable，保留 GitHub 当前 latest 的业务语义；不能以扫描到的最高稳定标签擅自替代。完整分页读取公开 Releases 后，对合规 `-dev.N` 自排序取最高 dev，忽略 draft 和历史 test。无法获取完整分页、latest 身份无效或选中候选不完整时失败，不能写 null 或降级到次新候选。
2. 对选中的至多两个候选，验证 annotated tag 直接指向 manifest 的源码 SHA；检查公开/draft/预发布标志、固定资产名、完整资产分页、大小、清单字段、构建号、两平台签名指纹及架构。dev 的 manifest 必须 `channel=dev`、`branch=dev`、B 等于构建号；stable 保持既有无 channel 形状。`target_commitish` 仅作辅助，不作为源码身份依据。
3. 读取并计算 manifest 与 SHA256SUMS；两份包的名称、大小、SHA256 要与其条目一致。包资产有 GitHub `sha256:…` digest 时比较该 digest；缺失 digest 时通过受限流式读取计算哈希，并严格检查声明大小及现有 1 GiB 包上限。不能把缺 digest 当成通过，也不安装或执行下载包。仅验证最终两个候选，避免下载所有历史资产。
4. 构造 v1 内容并本地再次验证。已有索引时，任一通道版本不得倒退，已有非 null 通道不得静默消失；同一标签的源码、构建号、manifest 哈希、资产身份变化必须失败。仅正文等允许的显示字段变化可更新；内容无变化时不因 `generated_at` 不同制造提交。若远端删除/撤回版本导致冲突，报告并等待明确的撤回决定，不自动改写发布历史。
5. 读取 updates 分支头 H；写 blob、基于原 tree 写 `channels.json`（保留其他文件），创建 parent 为 H 的 commit，再以 `force:false` 更新该 ref。GitHub 的非快进检查拒绝竞争写入；不能只靠 Actions 的锁声称绝无远端竞争。竞争时重新读取来源和分支并重算，最多再尝试一次，仍冲突则明确失败；不能强推旧内容。
6. 首次 ref 不存在时，基于生成内容创建无 parent 的初始 commit，再创建 `refs/heads/updates`；创建竞争同样重新读取合并判断。不要把整个 dev 源码复制到 updates 分支。已有分支存在但无文件可补文件；已有文件格式/身份异常时停止，不自动覆盖修复。
7. 成功后通过 API 按新 commit SHA 读回文件，核对完整字节哈希，并输出 ref/commit/通道标签与更新状态。Raw 发布入口在 T5 单独核验；CDN 尚未可见时记录“索引 ref 已更新、公开入口未确认”，不能谎报端到端发布就绪。

API 与 Release 不是跨资源事务：Release 公开之后索引可能更新失败。失败必须让对应 job/run 可见失败，保留已公开 Release，打印“Release 已公开，索引未刷新”及恢复入口；不能删 Release、移动标签、覆盖资产或重新打包补偿。正常发布重跑可先只读验证已公开 Release，再幂等更新索引。

### 5. Packages 接入与旧发布过渡

在现有 `packages.yml` 增加 `operation` 输入：`build`（默认）和 `refresh-update-index`。默认缺省/普通 push/PR/tag 保持原构建路径。新增只读的路由/参数校验，明确区分两种 operation，不能在调用 `release_bundle identity` 前误把刷新当成预览构建。

- 正常发布：在现有 `publish` job 内，所有资产校验并成功公开/确认已有 Release 之后执行 reconcile；继续置于 `kaneopilot-stable-release` 锁内。预览与 PR 构建不更新索引，原所有必需发布门禁不减少。
- 独立刷新：仅 `workflow_dispatch` 且 ref 为 `dev` 或已包含本任务的 `main` 时允许；要求 `channel=preview`、`base_version/notes` 为空、会话探针关闭。参数不符明确失败。该分支只走路由和 `refresh-update-index` job；identity、测试、两端编译、codex-platforms、包发布全部跳过。job 单独获取 `contents: write`、使用同一发布锁，从所选受信分支的该次固定 SHA 运行新脚本，不运行 PR 或任意输入脚本。
- 并发锁不构成可靠队列，等待 job 被后续 job 替换/取消必须按实际 run 结果报告；原子 ref 更新和版本比较仍为必需保障。
- 首次公开新客户端前，先以独立刷新初始化当前 stable/dev，再发包含修复的 dev 版，发布步骤将索引前进到该版。既有 manifest、旧 Release、旧标签和 Android 无需改写。
- `workflow_dispatch` 示例复用已经存在于默认分支的 Packages 工作流，执行端需验证所选 dev 版本确实接受新输入；无需增加依赖默认分支注册的新 workflow 文件。若 GitHub 实际拒绝该 ref 的输入，记录原始错误，在不触发构建的前提下修正入口并重试；两种有依据的方法仍失败则报告阻塞，不能偷偷改用本地写入或绕过构建守卫。
- 历史标签上的 workflow 没有新 hook，重跑它不会刷新索引。恢复时应在当前受信 dev/main 调用独立刷新；后续正式标签必须指向已包含本任务的 main。未满足时记录正式发布流程尚未接入，不能宣称所有稳定发布已自动更新。
- 551 及更老客户端不认识静态索引。过渡发布说明要提供修复版固定标签链接、校验及手动安装步骤，或说明等 API 额度恢复后正常升级。不能承诺旧客户端无需升级便自动摆脱本次限制；不能为验证强制覆盖用户 `/Applications/KaneoPilot.app`。

## 实现步骤

### Step 1（T1）：确认基线并冻结共享契约

**负责人：主控，亲自完成。** 核对实际 dev、AGENTS.md、已有任务与未提交成果，保留本计划；从正确基线创建/接续独立任务树。必读 `docs/build-release.md` 的版本/发布/更新章节、`docs/protocol.md` 更新器入口、上述三份 Mac 实现和 `scripts/release_bundle.py`，不要依据旧 main 的测试版开关施工。

将本文件“关键设计决策”落到 `docs/build-release.md`，同步 protocol 的静态源→固定版本清单→资产数据流，形成唯一共享定义。生成完整共享 JSON 样例的文件规格交给 T2；Mac 解码、字段和错误规则以该契约为输入。局部方法命名可自主处理，字段、来源、失败分支、通道与校验不可各自重设计。

**完成检查：** 当前基线含 dev 两档通道；schema、成功/失败/回退及恢复模式均无空缺；本计划与规范没有重复且矛盾的权威描述。T1 文档由主控唯一写入，不再拆分。

### Step 2（T2）：生成索引并接入发布、初始化和修复入口

**负责人：发布实现者，可由主控兼任。** 输入为 T1 冻结契约及当前发布脚本；独占交付物表中的 Python/工作流/共享样例文件。复用 `parse_version`、`verify_remote_tag`、固定包名与已有 GitHub 封装，补必要的分页、受限流式哈希和非强推 ref 更新能力；不新建通用发布框架。

按关键决策 4、5 实现 reconcile、dry-run、原子更新、模式分流和错误恢复。保持 `publish` 本身对已公开 Release 的只读契约，让更新索引成为后置步骤，不让既有“重跑只读”测试错误地包含新分支资源写入。原测试预期只有在明确新增行为的边界处调整，并说明新增索引写与 Release 不变的区别；不得删断言降门禁。

**分派方式：** 亲自完成代码与工作流接入，不拆同一脚本。若有允许的只读验证者，可独立核查假 API 的竞争/失败断言，不给其源文件写权限。T3 可在契约冻结后并行开发，但正式联调等待共享夹具落地。

**完成检查：** 下表 A1–A5 的 Python 隔离断言通过；模式刷新没有启动任何编译或创建 Release；dry-run 不产生远端写。此时不执行真实初始化。

### Step 3（T3）：接入 Mac 静态源、结构化错误及调度状态

**负责人：Mac 实现者，可由主控兼任。** 独占交付物表中的 Mac 文件，输入为 T1 契约和 T2 共享样例。修改 `SoftwareUpdateSource/Transport/ReleaseParser/Service`，将快照转换为现有解析器输入，校验 manifest 摘要与身份；增加允许的来源回退和受限错误正文解析。

修改 Manager 的检查上下文、服务返回值、时间键迁移、独立 API 冷却、失败自动重试和手动间隔，保留 `channelEpoch` 与下载 generation。将状态文案与原 phase 操作解耦，避免失败后显示本次已确认最新；保持 ready 包、安装回执、上次成功时间和原通道清理规则。

同步 `software_update_main.swift` 内所有 `SoftwareUpdateServing` 假服务与 transport；新增共享夹具读取、可控时钟及请求记录断言。测试需要传入 HTTP 头/状态时，复用/扩展现有 transport 注入点，不依赖真实被耗尽的代理出口。UI 夹具新增 `check-rate-limit`、`check-access-denied`、`check-network-failure`、`check-stale-result` 场景，复用生产错误分类/展示逻辑；夹具不连接生产 core、实际网络或真实安装。

复用同一 `software_update_main.swift` 已有显式 `--live-download <绝对缓存目录>` 分支，另加 `--live-check <stable|dev> <绝对证据目录>`：调用真实 service，使用 `0.0.0` 作为只读候选比较起点，不启动 Manager、自动下载、安装或调度；默认无参数仍只运行隔离夹具。给真实 transport 增加只读请求观测点，输出 `live-check.json`，至少含候选标签/源码、检查来源、请求 host/HTTP 状态、匿名 API 请求计数和实际失败原因。不得记录认证头或签名 URL 查询串；没有响应的请求记录网络错误而非伪造状态码。

`run-software-update-fixtures.sh` 在云端为隔离测试设置共享 feed 夹具的绝对路径，并把已有 `software-update-fixture` 可执行文件及新增 `software-update-fixture-source.json` 放到现有 artifact 目录。sidecar 绑定源码 SHA、run/attempt、可执行文件 SHA256 与输入文件哈希。Packages 默认不调用任何 live 模式；T5 从云端产物运行该可执行文件即可验证公网，不需要临时设计另一个探针或本地编译。

**分派方式：** 核心与 UI 共用 Manager 状态，由同一负责人串行接入，不让不同 agent 同时写这些文件。关键安全/回退判断亲自核验。

**完成检查：** A6–A10 有断言，现有低版本、通道收窄、取消、旧进度回调、安装退出和包校验断言保留。Swift 编译/执行只交云端，不在本地执行 fixture 编译脚本或 Xcode。

### Step 4（T4）：核验集成版本与真实原生界面

**负责人：主控，亲自负责组合态；有允许的只读验证者时可让其跑隔离检查。** 输入为 T2、T3 接入后的同一 SHA。核对索引样例与生产解析器一致，完成下方验收表；更新 UI 规格中受影响的更新错误/等待描述，保留其他设计。

先跑必要 Python 检查，再推送任务分支、创建/复用草稿 PR（按项目既有授权），运行 Packages 默认 preview。检查所有必需 job 结论并绑定源码 SHA，不能只取单个平台绿灯。下载 `macos-update-fixture-<run>`，核对 `fixture-source.json` 和 archive 哈希后，在 Mac 打开云端生成的独立签名 UI App 核验 A11；不本地编译、不改生产 App 身份或数据。

若执行 Harness 没有 Mac GUI，Python、云端及公网只读验证仍继续；把 A11 作为明确的交接操作给具备 Mac 的验证者，附 run、资产、源码身份、场景与预期，状态保持“实现中”，不能将未做 GUI 核验写成“待体验”。不因为缺 Codex 专用工具阻塞其余已授权工作。

**完成检查：** 受影响代码在同一 SHA 通过必要检查；原生错误/冷却显示实测可读；未验证项逐条列出。主控保留最终联合验证，不把他人自报拼成通过。

### Step 5（T5）：初始化、发布开发版、过渡验证与收尾

**负责人：主控。** 只在接手者已得到实施授权，且 T4 必要验证通过后进行。按项目约定合入并推送 dev，再使用新模式初始化索引；核对 API 读回和固定 Raw URL。然后发开发版；不自行确定正式版版本号或创建稳定标签。

工作目录均为 `<repo>`，以下是新模式实施后的命令，不是本轮已执行结果：

```sh
gh workflow run packages.yml --ref dev -f operation=refresh-update-index
gh run watch <refresh-run-id> --exit-status
gh workflow run packages.yml --ref dev -f channel=dev -f base_version=0.6.2 -f notes='<公开说明：用户变化、旧版过渡与恢复方式>'
gh run watch <release-run-id> --exit-status
gh release view <vX.Y.Z-dev.N> --json tagName,isPrerelease,publishedAt,assets,url
curl --fail --show-error --silent --max-time 30 https://raw.githubusercontent.com/SakuraLoveSmile/KaneoPilot/updates/channels.json
```

较长发布说明用 UTF-8 文件经标准输入/结构化 JSON 传给 gh，不把正文插值到 shell；`base_version=0.6.2` 是当前项目约定，执行前核对它仍高于 stable 且符合现有发布门，不自行降级或猜正式版本。按 run 的事件、ref、head_sha 和输入定位 run-id，不能盲取“最近一次”。无 gh 时可执行等价官方接口操作。

发布只读验证使用 T3 在云端生成并绑定身份的 `software-update-fixture --live-check stable <绝对证据目录>` 与 `--live-check dev <另一绝对证据目录>`，读取生产固定源并核对解析结果。检查对应 artifact sidecar 的源码 SHA 和二进制哈希后再运行。A12 要证明真实生产 service 走静态源且未调用匿名 API；核对 `live-check.json`，不以 curl 200 代替客户端成功。探针不下载包、不安装、不触发生产调度；若另行运行既有 live-download，只写独立缓存并记录，不能通过实际消耗 60 次 API 来制造限流。

所有适用验证通过后标“待体验”，用户明确确认才“已验收”。记录 PR、提交、开发版标签、run、实际公开索引 commit、GUI 与公网证据。main 未回合时明确写“仅合 dev，main 未包含，正式发布路径尚未接入”，依项目体验/集成约定处理，不能虚称全部合入。代码与计划已在约定目标安全保存后，在工作树外清理本任务临时树和已合并本地任务分支；先核对独有/忽略成果与活动进程。远端分支不自动删除。

## 验证清单与命令

表中全是**实施时必须执行的验证**，本轮尚未运行。边界变体合并为有意义用例，不按数量凑测试。

| 编号 | 场景、环境与操作 | 通过标准 |
| --- | --- | --- |
| A1 | Python 假 API：首次无 updates ref，stable/dev 均已有公开版本；多页列表 | 选 latest 稳定版与最高 dev，验证两份 manifest/资产后建唯一索引；忽略 draft/test；无其他分支、标签、Release 写入。 |
| A2 | Python 假 API：发布后 reconcile 重跑、旧 run 重跑、相同身份但时间不同、没有新版本 | 无内容变化零写入，旧任务不倒退通道，所有已公开 Release/资产保持不变。 |
| A3 | Python 假 API：并发改 ref、首次创建竞争、写后读回不符、持续冲突 | 非强推、重新读取重算一次；仍冲突明确失败；不丢其他 tree 文件，不覆盖较新索引。 |
| A4 | Python 假 API：最高候选缺资产/摘要不符、缺 digest、标签移动、分页失败、已存在索引损坏 | 错误在 ref 写入前停止；缺 digest 走受限流式哈希并验证；不能跳到次新/写 null；dry-run 永不写。 |
| A5 | Python 工作流/CLI 检查与云端 refresh 模式 | 默认构建/发布语义保持；刷新只在受信分支接受，坏参数拒绝，构建与包发布 job 均跳过；CLI 本地/自托管真实写入被守卫阻止。 |
| A6 | 云端 Swift 夹具：共享 v1、stable/dev/null、旧安装版本和高低排序、旧 test 候选 | 两通道选择正确，索引成功时 API 计数为 0，无更新时不读 manifest；版本、通道及构建号规则未放宽。 |
| A7 | 云端 Swift 夹具：索引超时/404/403/429/5xx 后 API 成功；两来源都失败 | 仅允许的错误回退一次，API 最多原 1/2 次，不混来源；两源诊断可追踪；取消不会启动回退。 |
| A8 | 云端 Swift 夹具：超限、坏 JSON、未知 schema、越界 URL、证书/重定向、manifest 摘要/通道不符 | 失败时没有回退、旧候选替换或自动下载；原固定来源与安装包校验断言保持。 |
| A9 | 云端 Swift 夹具：403 Remaining=0、secondary、普通403、429、缺失/错误时间、重启加载 | 错误分类准确，恢复时间校正/边界正确，手动60秒/失败15分钟/成功6小时符合决策；API 冷却中仍可成功检查静态源。 |
| A10 | 云端 Swift 夹具：上次current/available/ready后失败；迟到结果、取消、通道切换、下载回调 | 成功时间不被失败覆盖，陈旧结果标识明确，已校验包保留，旧通道不能回写新状态；不删除安装结果/备份。 |
| A11 | Mac 实际运行云端原生 UI 夹具：四个新增场景及成功恢复，900×600/1180×760、浅深色 | 原卡片布局不变，错误/时间换行可读，检查冷却可见且到期可用，发布说明可操作；截图及 state/actions 与同一源码身份匹配。 |
| A12 | 初始化与发布后公网只读 + 独立生产 service 探针 | Raw 的 v1 解析成功，标签与真实 Release/manifest 匹配，正常检查零匿名 API；包获取/校验按实际覆盖记录，未安装如实写明；失败恢复模式只改索引。 |

本地可在 `<repo>` 执行的针对性检查：

```sh
python3 -m pytest scripts/tests/test_update_feed.py scripts/tests/test_release_bundle.py scripts/tests/test_channel_publish.py scripts/tests/test_channel_identity.py scripts/tests/test_update_version_vectors.py scripts/tests/test_build_identity.py -q
git diff --check
```

`test_update_feed.py` 为 T2 新建；本地缺 pytest 时使用项目已有受控测试环境，或运行其 unittest 入口，不新增产品依赖。Swift 与两平台编译均只走云端 Packages，保留既有必需 job。`run-software-update-fixtures.sh`、UI/termination/AppKit fixture 脚本均会编译，不能在本地运行；不要引用历史计划里的本地编译“已通过”作为本任务证据。

UI 夹具沿现有 `--scenario <name> --fixture-root <独立绝对目录>` 启动。下载的独立 App 路径由实际 artifact 解包结果确定，不猜生产 `/Applications` 路径。无 GUI 能力时按 T4 交接操作，不伪造截图。`--live-check` 的可执行文件从现有 `macos-update-fixture-<run>` artifact 获取，只在 Mac 运行云端产物；无 Mac 的 Harness 可将该确切操作连同 A11 一并交接，不能改用 Python 模拟 Swift 生产 service。

## 风险、恢复与执行约定

| 风险 | 已选措施 |
| --- | --- |
| Raw 不通或 CDN 短暂提供旧文件 | 限次原 API 回退、保留失败原因/成功时间、安装版本防降级；不承诺静态源消灭所有 HTTP 403 或实时可见。 |
| Release 已公开但索引失败 | 明确区分两个事实，保留 Release；独立 refresh 模式重建并读回；不重新编译/覆盖资产。 |
| 稳定标签仍使用旧 workflow | 发布前检查 main 已包含任务；历史重跑通过受信当前分支独立 refresh 补索引，绝不移动旧标签。 |
| 新文件缺失导致旧客户端收不到修复 | 先初始化，发布说明提供旧版的一次升级路径；不自动更改系统代理或安装生产 App。 |
| 执行环境与本机不同 | 相对源码路径、能力和官方命令表达交接；没有多 agent、Mac GUI 或特定连接器时有明确串行/验证交接路径，不降低验收。 |

普通内部命名和局部实现自主决定；更换来源/字段、取消校验、改通道/版本规则、数据/费用/正式发布等范围变化先说明影响。已经获得的实施与开发版发布授权不逐批重复请求。一次阻塞用两种有依据的方法仍未解决时，报告预期、实际、尝试、证据及所需决定，只暂停依赖部分。

不得把更改测试预期、删用例、跳过门禁当成通过；不得输出/持久化 Token。所有测试使用隔离偏好、缓存和数据，禁止指向运行中的调度 DB、真实付费执行端；不修改用户未提交文件、既有安装包/备份或其他任务进程。

本任务无 DB 迁移。代码故障采用前滚修复并发布新的 dev 版；保留旧 Release/标签和安装助手既有恢复机制，不通过回退索引向用户推送降级。索引修复仅重新验证已有公开成果；版本撤回、远端分支删除或数据恢复另取明确授权。

### 执行记录（接手者追加）

- 当前进度：T1–T5 已执行；T4 preview run 47777294313 通过（A6–A10 584 assertions；A11 五场景双尺寸深色通过，浅色外观未验证）；T5 已合入 dev、初始化索引、发布 v0.6.2-dev.561 并通过 A12；状态“待体验”。
- 当前运行资源：无本任务后台服务、端口或生产数据。任务 worktree、本地任务分支与远端任务分支均已清理；旧 Codex 交接 worktree/docs 分支已清理（未跟踪计划已备份并包含在 git 历史）；仅主检出与 KP-QC01 工作树保留；`updates` 分支与开发版 Release 保留。
- 后续每条记录填写：日期、代码 SHA/差异、环境/运行对象、实际命令或操作、结果与证据路径、未验证项。
- 集成/发布记录填写：任务分支、PR、dev/main 各自包含关系、开发版标签与 run、索引 commit、GUI/公网结果、工作树清理核对结果。用户明确确认前不得填“已验收”。
- 2026-12-07 T1+T2 实施（本阶段；worktree `/Users/sakurasep/Documents/Code/Project/Project Worktree/personal-kaneopilot/20261207-feat-kp-u03-static-update-feed`，分支 `feat/20261207-kp-u03-static-update-feed`，基线 `origin/dev` `7c4b2d344e46e6306589e3e625d6750eb2fa764d`）：
  - 交付差异：`docs/build-release.md` 新增权威章节「软件更新静态索引（v1）」（固定入口与传输白名单、v1 schema、通道选择与校验责任、受限 API 回退与错误分类/恢复时间、发布端生成与原子更新、refresh-update-index 模式、Release 已公开但索引失败的恢复、旧客户端过渡），并替换“每次检查的 API 请求：正式版通道 1 次，开发版通道 2 次”等过时描述为“索引成功 0 次匿名 API；仅允许回退时正式 1/开发 2 次上限”；`docs/protocol.md` 第 21 行更新为「静态索引 → 固定版本 manifest → 固定标签资产」数据流；新增 `scripts/update_feed.py`、`scripts/tests/test_update_feed.py`、`scripts/tests/fixtures/update-feed-v1.json`（stable/dev 两个 entry、四资产、测试专用精确 manifest 字节）；`scripts/release_bundle.py` 仅新增只读 `GitHub.stream` 供缺 digest 时的受限流式哈希；`.github/workflows/packages.yml` 增加 `operation` 输入、只读 `route` job、独立 `refresh-update-index` job 与 publish 成功公开后的 reconcile 步骤；`scripts/tests/test_packages_workflow.py` 仅在新增行为边界调整（输入集合、两个写者共享锁、受约束 choice 输入）。
  - 环境：macOS arm64 本机，Python 3.13.18（项目要求 3.9+，脚本仅标准库）；无网络写操作，全部使用假 API 与夹具。
  - 实际命令与结果：`python3 -m unittest discover -s scripts/tests -v` → 290 个通过、0 失败（基线 253 + 本任务新增 37）；`python3 -m unittest discover -s scripts/tests -p 'test_update_feed.py' -v` → 37 个通过；`python3 -m py_compile scripts/update_feed.py` → 通过；`git diff --check` → 通过（无输出）。假 API dry-run 演示：首次输出 `stable: null -> v0.6.0；dev: null -> v0.6.2-dev.551` 且 writes 为空；内存 reconcile 后再 dry-run 输出“无需变化”且 writes 为空。
  - A1–A5 对应用例：A1 `FirstRunTests`（首次建 ref、多页 102 条列表、忽略 draft/test）；A2 `RepeatRunTests`（重跑零写入、正文更新、倒退拒绝、同标签身份不可变）；A3 `ConflictTests`（并发重读一次并保留其他文件、首次创建竞争、持续冲突不强推、写后读回不符、已有分支补文件）；A4 `FailureTests`（最高候选缺资产/摘要不符/缺 digest 流式哈希/流式字节不足/标签移动/分页失败/已有索引损坏/未知 schema/撤回不写 null/dry-run 永不写/latest 身份无效）；A5 `WorkflowTests` 与 `CommandLineTests`（默认 build、刷新仅 dev/main、坏参数拒绝、构建与发布 job 跳过、refresh 独立持写锁、publish 后置 reconcile 与恢复提示、CLI 本地/自托管写被守卫阻止、dry-run 仅要求 Token）。
  - 未验证/未执行：未推送任何分支；未运行 `gh workflow` 或 Actions；未创建/更新远端 `updates` 分支；未创建 Release；未核验 Raw/CDN 公开可见性；未做 T3 Mac 客户端静态源接入、A6–A12 云端/原生验证与 T4/T5 联调发布。
  - 提交：本记录与 docs 契约随第一个提交保存；实现/工作流与夹具随第二个提交保存（提交 SHA 见本分支 `git log`，不在提交前伪造）。
- 2026-12-07 T3 实施（本阶段；同一 worktree/分支，基线 HEAD `90a0eeb` 含 T1/T2）：
  - 交付差异：`macos/KaneoPilot/Core/SoftwareUpdate.swift` 新增固定索引来源与传输白名单、严格 v1 解码/校验、索引 entry 复用 `SoftwareReleaseParser`、结构化检查失败与来源回退、真实 transport 的受限错误正文/响应观测；`SoftwareUpdateManager.swift` 改为 `SoftwareUpdateServing.check(channel/installed/apiNotBefore)`，新增 `nextAutomaticCheckAt`/`nextManualCheckAt`/`apiNotBefore`、失败 15 分钟、手动 60 秒、失败保留上次成功/候选/包与旧通道防回写；`SoftwareUpdateSection.swift` 只扩展错误/冷却/诊断区域与按钮门控；`software_update_main.swift` 迁移全部假服务到 `check()` 并新增 A6–A10、共享夹具读取、可控时钟、`--live-check` 只读探针；`software_update_ui_main.swift` 新增五个错误/恢复场景与 `check_source` 等证据字段；`run-software-update-fixtures.sh` 导出 `KANPILOT_UPDATE_FEED` 并写 `software-update-fixture-source.json`（源码 SHA、run/attempt、可执行文件与输入哈希）。
  - 环境：macOS arm64 本机，Python 3.13.18；本阶段未在本地运行 Xcode、swiftc、fixture/UI 脚本或任何编译。
  - 实际命令与结果：`python3 -m unittest discover -s scripts/tests` → 290 个通过（共享夹具未变，Python 契约仍自洽）；`bash -n macos/tests/run-software-update-fixtures.sh` → 通过；`git diff --check` → 通过；文本核对：生产代码与测试假服务均已改用 `check(_:)`，无遗留 `latest(channel:)` 生产调用，六个改动文件均在允许范围内。
  - A6–A10 对应用例（均在 `software_update_main.swift`）：A6 `FeedFixture`/`staticIndexServiceChecks`（共享 v1、stable/dev/null、排序、无更新不读 manifest、API 0 次、-test 拒绝、未知字段忽略）；A7 `staticIndexFailureChecks` 的 timeout/404/403/429/5xx 回退、dev 两次 API、双源诊断、取消不回退、API 冷却跳过；A8 同函数的坏 JSON/未知 schema/超级/错仓库/坏时间/通道形态/draft/预发布/page/body/资产重复/URL/大小/越界、证书/重定向/超限不回退、manifest 大小/摘要/通道/源码/构建号失败与失败后不自动下载；A9 `staticIndexSchedulingChecks`（403 Remaining=0、secondary、普通 403、429、Retry-After 秒/日期、Date 校正、较晚者、60s/24h 限制、失败 15 分钟、成功 6 小时、手动 60 秒、重启加载、API 冷却中静态成功、API 成功清冷却）；A10 `staticIndexStateChecks`（current/available/ready 后失败、取消）与既有迟到结果/通道切换/下载回调断言保留。UI 场景 `check-rate-limit`、`check-access-denied`、`check-network-failure`、`check-stale-result`、`check-recovery` 复用生产 Manager/View。
  - 未验证：Swift 未编译；隔离夹具未运行；原生 UI 未实测；真实 Raw/API 未请求；T4 云端 Packages 与 A11/A12 待执行。
  - 提交：本阶段 Mac 实现与测试为 `909d39e`，随后两个实现加固提交为 `19ac4da`、`50084c7`；本记录为 `615aeb1`。


- 2026-12-07 T4 前评审修复轮（基线 HEAD `c310ba4`；初版提交 `568a3c0`）：
  - 该轮实际完成且复评确认有效的修复：Python `schema_version` 真实非 bool 整数、`generated_at` 日历校验、tree `truncated` 拒绝、同长度篡改流哈希用例、`_clip_body` 非字符串拒绝、moved-tag/page-failure 改 `FeedError`、启动冷却重钳制、UI 场景改为 0.1.0、自动重试显示、A9 的仅正文限流/408/410/冷却+索引/钳制/迁移、文档初版与 live-check 加锁。
  - 复评发现未达成/失实（该轮不得记为完成）：Blocker `data(from:)` 在响应来源 guard 后硬编码 `responseError(..., redirectRejected: true)`，使任何 200/403/500 都在读取正文前被误判为“重定向不符合白名单”，生产检查完全不可用；Major `statusText` 的 `default: return "本次检查失败"` 覆盖 `.downloading/.preparing/.waitingForExit`；Major Swift `schema float one` 用例经 `JSONSerialization` 序列化 Double 1.0 很可能输出 `1`，未真正构造 JSON 1.0；Minor 发布端未包装 `urllib.error.URLError`、UI state 缺 `automatic_retry_at`、无候选收窄未清失败、传输/资产白名单文档未分开、坏日期证书映射未覆盖。

- 2026-12-07 T4 前复评修复轮（基线 HEAD `eada57c`；修复提交 `ad3b008`）：
  - Blocker：删除 `data(from:)` 中失效的通用重定向预检查；改为 `delegate.wasRejected` 直接判断（外部跳转即 invalid），非 200 先读最多 4 KiB 正文、过滤限流头后再以 `responseError(redirectRejected: false)` 分类，200 正常流不再经过重定向错误。新增真实 200 成功、403 正文/头过滤、200 超限、拒绝重定向、非拒绝 302 普通分类用例。
  - Major：`statusText` `default` 改为 `break`，下载/准备/退出的正常文案恢复；`download()` 与 `installAndRestart()` 开始时清除 `checkFailed/checkDiagnostics`（保留候选与包）；新增失败保留候选后下载/准备/退出状态测试。Swift `schema float one` 改为对夹具原始字节把 `"schema_version": 1` 替换为 `1.0`，先断言 payload 含 `1.0` 再验证拒绝。计划记录按本节重写，上一轮不再按“全部修复”表述。
  - Minor：发布端捕获 `urllib.error.URLError`（含 HTTPError）并包装为可读 `FeedError`（read_sources/write_branch/verify_written/main），新增缺 digest 流式 404 可读失败用例；UI state 增加 `automatic_retry_at`；通道收窄即使无 prerelease 候选也统一清除旧失败/诊断/错误（新增测试）；build-release 分开表述传输白名单与资产解析白名单；ui-spec 改为“正式版最多 1 次、开发版最多 2 次 API 请求”；证书映射补充 `.serverCertificateHasBadDate`。
  - 环境：macOS arm64 本机，Python 3.13.18；未运行 swiftc/Xcode/fixture/UI。
  - 实际命令与结果：`python3 -m unittest discover -s scripts/tests -v` → 297 个通过；`python3 -m unittest discover -s scripts/tests -p 'test_update_feed.py'` → 44 个通过；`python3 -m py_compile scripts/update_feed.py` → 通过；`bash -n macos/tests/run-software-update-fixtures.sh` → 通过；`git diff --check` → 通过。
  - 未验证：Swift 未编译；transport 的 URLProtocol 会话/重定向、真实 TLS 证书、真实 4 KiB 头过滤行为、A6–A10 全部 Swift 断言与 UI 五场景待云端 T4；真实网络未请求。
  - 提交：复评修复为 `ad3b008`；本记录随后单独提交。

- 2026-12-07 T4 云端默认 preview（worktree `/Users/sakurasep/Documents/Code/Project/Project Worktree/personal-kaneopilot/20261207-feat-kp-u03-static-update-feed`；分支 `feat/20261207-kp-u03-static-update-feed`；PR [#45](https://github.com/SakuraLoveSmile/KaneoPilot/pull/45) draft→dev；head `070ec22c933b320abe9ed4b499df12c326c26594`；run `47770472419` / `#552` / `pull_request` / https://github.com/SakuraLoveSmile/KaneoPilot/actions/runs/47770472419）：
  - 预检与推送：本地 `git status --short` 为空；`python3 -m unittest discover -s scripts/tests -v` 297 通过；`git push origin feat/20261207-kp-u03-static-update-feed` 成功，`git ls-remote` 远端 SHA 与本地 HEAD 一致；PR #45 为 draft、base `dev`；`refs/heads/updates` 不存在，未触碰。
  - Packages 默认 preview：`route`/`identity`/`checks`（10 个矩阵 job）/`android`/`macos-package`/`macos-fixtures (b)`/`codex-platforms` 均 success；`macos-fixtures (a, ...)` failure；`publish`、`refresh-update-index`、`macos-session-fulltext-probe` skipped；run overall failure。
  - 失败：`macos-fixtures (a)` 的 `Affected desktop fixtures` 步骤中 `run-software-update-fixtures` 报 `FAIL: 403 with Retry-After is a secondary limit`。断言在 `macos/tests/software_update_main.swift:2291-2294`，期望 `moment + 35`；生产 `SoftwareUpdate.swift:1251-1252` 对恢复时间施加 60 秒下限（`docs/build-release.md:269` 规定持久化等待至少 60 秒），实际为 `moment + 60`。A6–A8 在此之前未触发失败；A9 该断言后 fixture 立即退出，A10 及后续未执行。该失败属于测试期望与 60 秒下限契约不一致；本阶段按授权未改代码。
  - artifact/证据：`macos-check-reports-552-fixtures-a`（7,347 B，API digest `sha256:430287e8…`）已下载到 `/tmp/kp-u03-t4-47770472419/reports-a`；`macos-update-fixture-552` 不存在（上传条件为 fixture step success），因此无 fixture sidecar 可核。`macos-update-ui-552`（GitHub artifact 35,003,746 B）已下载到 `/tmp/kp-u03-t4-47770472419/ui`：`KaneoPilot-update-ui.zip` 35,918,385 B、SHA-256 `589e8223…` 与 `ui-metadata.json` 的 `sha256/size` 一致，`build_number=552`、`bundle_identifier=local.kaneopilot.software-update-check`；但其 `source_sha=e8920bc6…` 是 PR merge commit（`Merge 070ec22… into 7c4b2d3…`），不等于 run head `070ec22…`。按 T4 第 3 步身份不符即停止，未解包/启动 UI，未做 codesign/A11 核验。`macos-arm64-local-signed-552` 39,174,991 B 存在但未使用。
  - A11：未执行（五个 UI 场景、900×600/1180×760、浅深色均无实测）；A12/T5 未执行；未运行 `--live-check`，未创建/更新 updates 分支或 Release，未下载/安装更新包。
  - T4 结论：**未通过**，阻塞在 `run-software-update-fixtures` 的 A9 断言与 UI artifact 的 `source_sha` 身份不符（PR merge commit `e8920bc6…` ≠ run head `070ec22…`）；需后续修复测试期望/明确契约，并明确 PR merge commit 构建的验收口径或改用 head 绑定的运行方式后重跑 Packages。不得写“已验收”。

- 2026-12-07 T4 重跑（代码 head `0c94b349fc10fdfb897c1dd8a1a0cb6c0ba4babb`；PR [#45](https://github.com/SakuraLoveSmile/KaneoPilot/pull/45) draft→dev；run `47774186153` / `#556` / `pull_request` / https://github.com/SakuraLoveSmile/KaneoPilot/actions/runs/47774186153）：
  - 修正核验：`0c94b34` 仅改 `macos/tests/software_update_main.swift` 2 行（`35`→`60` 与说明）；本地 `python3 -m unittest discover -s scripts/tests` 297 通过；`git diff --check` 通过；推送后远端 head `0c94b34` 与本地一致。PR merge built SHA `4292ad003939fccfe503cdcea632db8b5af3ea1d`；其 tree `3828969e…` 与本地 head `0c94b34` tree 完全相等，parents 为 `7c4b2d3…` 与 `0c94b34…`。
  - Packages 默认 preview：`route`/`identity`/`checks`（10 个矩阵 job）/`android`/`macos-package`/`macos-fixtures (b)`/`codex-platforms` success；`macos-fixtures (a)` failure；`publish`/`refresh-update-index`/`macos-session-fulltext-probe` skipped；overall failure。
  - 失败：A9 的 `403 Retry-After` 60 秒用例已通过；新失败在 `staticIndexSchedulingChecks` 的 `an index success is allowed during the API cooldown and keeps it`（`macos/tests/software_update_main.swift:2402`）。`restarted` 未设置 `automaticallyDownloads = false`；重启后默认自动下载开启，成功检查后进入 `.ready`，测试却期望 `.available`（自动下载分支见 `SoftwareUpdateManager.swift:523`）。A6–A9 在该断言前未失败；A10 及后续未执行。仍是测试夹具/期望问题，非生产行为失败；本阶段未改代码。
  - artifact：`macos-check-reports-556-fixtures-a`（7,355 B，digest `sha256:f3b142…`）已下载到 `/tmp/kp-u03-t4-r2-47774186153/reports-a`；`macos-update-fixture-556` 不存在（fixture step 失败，上传条件不满足），无 fixture sidecar。`macos-update-ui-556`（GitHub artifact 35,004,048 B，digest `sha256:978bff…`）已下载到 `/tmp/kp-u03-t4-r2-47774186153/ui`：`KaneoPilot-update-ui.zip` 35,918,391 B、SHA-256 `36fb6bae…` 与 `ui-metadata.json` 一致，`build_number=556`、`bundle_identifier=local.kaneopilot.software-update-check`、`source_sha=4292ad00…`；解包 `codesign --verify --deep --strict` 通过，但按 fixture 失败停止，未启动 UI。`macos-arm64-local-signed-556` 38,268,253 B 存在但未使用。
  - A11：未执行（五个 UI 场景、900×600/1180×760、浅深色均无实测）；A12/T5 未执行；未运行 `--live-check`，未创建/更新 updates 分支或 Release，未下载/安装更新包。
  - T4 结论：**仍未通过**，阻塞在 A10 测试夹具的自动下载期望；修复后需再次重跑 Packages。不得写“已验收”。

- 2026-12-07 T4 第三次（代码 head `b39d34b376b29cb22fc2225dfbc6d5b2cdfc2c17`；PR [#45](https://github.com/SakuraLoveSmile/KaneoPilot/pull/45) draft→dev；run `47777294313` / `#557` / `pull_request` / https://github.com/SakuraLoveSmile/KaneoPilot/actions/runs/47777294313）：
  - 修正与推送：`b39d34b` 仅改 `macos/tests/software_update_main.swift` 2 行（注释 + `restarted.automaticallyDownloads = false`）；本地 297 Python 通过；`git diff --check` 通过；推送后远端 head `b39d34b` 与本地一致（同时推送本地 T4 记录 `32e53ac`）。
  - Packages 默认 preview：`route`/`identity`/`checks`（10 个矩阵 job）/`android`/`macos-fixtures (a)`/`macos-fixtures (b)`/`macos-package`/`codex-platforms` 全部 success；`publish`/`refresh-update-index`/`macos-session-fulltext-probe` skipped；overall success。
  - 身份：built SHA `6cf84f47ff54922d4af4c65cc4306cef55818846`，parents 为 `7c4b2d3…` 与 `b39d34b…`；`git rev-parse <built>^{tree}` 与本地 head `b39d34b^{tree}` 均为 `2ed7cca9…`，tree 相等。fixture sidecar/UI fixture sidecar 的 `source_sha` 均为该 built SHA，`run_id=47777294313`、`run_attempt=1`；fixture 可执行文件 SHA-256 `59451e4c…`、UI fixture zip SHA-256 `c5044553…`、输入与 UI 源文件哈希均与 worktree 一致；`macos-update-ui` 的 `ui-metadata` zip SHA-256 `b5faf39f…`/size 35,918,383 与实际一致。
  - artifact：`macos-update-fixture-557` 1,349,956 B（digest `sha256:530f1145…`），含 `software-update-fixture`、fixture sidecar、`software-update-ui-fixture.zip` 与 UI fixture sidecar；`macos-update-ui-557` 35,004,129 B（digest `sha256:36553e54…`）是生产 preview app（bundle id `local.kaneopilot.software-update-check`，版本 0.0.0/557，无 `--scenario` 支持）；A11 改用 fixture artifact 内实际 UI fixture（bundle id `local.kaneopilot.software-update-ui-check`，codesign 通过），该 artifact 命名/场景入口差异需在流程文档明确。
  - A6–A10：运行云端 `software-update-fixture`，设置共享 feed/version vectors 与 `KANPILOT_PYTHON`，退出码 0，输出 `software update fixtures: 584 assertions passed`；未运行 `--live-check`，未下载/安装包。
  - A11：五个场景均生成 `state.json`/`actions.jsonl`；`ui-capture/<scenario>/check.json` 全部 `errors: []`。rate-limit（phase idle、check_failed、额度已用完+恢复时间、api_not_before/next_manual/automatic_retry 有值）；access-denied（普通 403、无 api_not_before）；network-failure（暂不可用、不冒充额度耗尽）；stale-result（phase ready、check_failed、release 0.2.0、上次检查发现的版本、can_install）；recovery（phase ready、check_failed false、check_source index、release 0.2.0、已下载并校验）。窗口 bounds JSON 为 1180×760 与 900×600；深色截图在 `/tmp/kp-u03-t4-r3-47777294313/ui-capture/<scenario>/window-{1180x760,900x600}.png`。浅色未验证：以 `-AppleInterfaceStyle Light` 启动仍为深色，且未修改系统全局外观。
  - A12/T5 未执行；未创建/更新 updates 分支或 Release；未运行 `--live-check`；未下载/安装更新包。
  - T4 结论：A6–A10 通过，A11 五场景双尺寸深色通过，浅色外观未验证；不得写“已验收”；T5 由主控处理。

- 2026-12-07 T5 合入、索引初始化与开发版发布（主控执行；任务分支 `feat/20261207-kp-u03-static-update-feed`，最终任务提交 `6ed4dbf986f949215fe21460204ed143e61a6b0c`）：
  - 合入：PR [#45](https://github.com/SakuraLoveSmile/KaneoPilot/pull/45) 标记 ready 后以 merge commit `065ab6e73dea391adeced6ba214caa00061bc314` 合入 `dev`；`065ab6e^{tree}` 与 `6ed4dbf^{tree}` 均为 `11dee869…`，tree 相等；`dev` push run `#559` / `47780843247` 全部必需 job success。任务分支远端保留，未删除。
  - 初始化索引：`gh workflow run packages.yml --ref dev -f operation=refresh-update-index` → run `#560` / `47780888701` success（仅 refresh job；identity/checks/android/macos/codex/publish 跳过）。首次 `updates` commit `9efdb354a91113c4e92011b52e353e931eaccf5b`；`channels.json` stable `v0.6.0`、dev `v0.6.2-dev.551`；固定 Raw 200 且内容一致。
  - 发布开发版：以结构化 JSON 派发 `channel=dev`、`base_version=0.6.2`、notes 1547 UTF-8 bytes → run `#561` / `47781069253`。attempt 1 在 `android` 的 `Android unit and lint checks` 失败：Maven Central/Google 对 Kotlin/Gradle 依赖返回 HTTP 429；同一代码的 PR #557 与 dev push #559 Android 均 success。按恢复约定 `gh run rerun 47781069253 --failed`；attempt 2 全部必需 job success，`publish` success；未新建版本/标签。
  - 发布身份：`v0.6.2-dev.561`，draft false、prerelease true、未成为 latest（latest 仍 `v0.6.0`）；四项资产 `KaneoPilot-0.6.2-dev.561-android.apk`（8,557,692 B）、`KaneoPilot-0.6.2-dev.561-macos-arm64.dmg`（50,328,754 B）、`manifest.json`（1,402 B）、`SHA256SUMS`（290 B）。manifest：version/tag `0.6.2-dev.561`、source_sha `065ab6e…`、build_number 561、channel dev、base_version 0.6.2、branch dev；manifest SHA-256 `e0c3f1ab…`；SHA256SUMS 与资产一致。
  - 索引前进：publish 后置 reconcile 成功；`updates` 新 commit `0bbeca18e5dc5f25572699fbffc1dc653fc37803`；`channels.json` stable `v0.6.0`、dev `v0.6.2-dev.561`，dev entry source_sha `065ab6e…`、build_number 561、manifest_sha256 `e0c3f1ab…`（与下载 manifest 精确字节一致）；固定 Raw 返回同一内容。
  - A12 公网只读探针：使用 run #557 的 `software-update-fixture`（built SHA `6cf84f47…`，tree 与 `b39d34b` 相等；`b39d34b..065ab6e` 非 docs 差异为空），在 `/tmp/kp-u03-t5-a12/{stable,dev}` 运行 `--live-check`。stable：source=index、candidate `v0.6.0`（build 460、source `bc842adf…`）、api_requests=0；dev：source=index、candidate `v0.6.2-dev.561`（build 561、source `065ab6e…`）、api_requests=0；请求仅为 Raw 索引与固定版本 manifest（HTTP 200），未调用匿名 API，未下载/安装包。
  - A11 补充：深色 1180×760/900×600 通过；浅色外观未验证（共享桌面不改全局外观；`-AppleInterfaceStyle Light` 未生效）。UI 实际夹具入口为 `macos-update-fixture-<run>` 内的 `software-update-ui-fixture.zip`（bundle `local.kaneopilot.software-update-ui-check`），不是 `macos-update-ui-<run>` 的生产 preview App；后续流程文档应按实际入口描述。
  - 状态：**待体验**。T1–T5 已执行；功能、云端夹具、深色 UI、索引与公网探针通过；浅色外观待用户在本机确认。`main` 未包含本任务，正式发布路径尚未接入；未创建稳定标签。用户明确确认前不得写“已验收”。
  - 收尾：任务 worktree、本地/远端任务分支与旧 Codex 交接 worktree/docs 分支均已清理；未跟踪计划已备份并包含在 git；仅主检出与 KP-QC01 工作树保留；`updates` 分支与开发版 Release 保留。
  - 证据：本地 `/tmp/kp-u03-t4-r3-47777294313/ui-capture/`（UI 截图/state/actions）、`/tmp/kp-u03-t5-a12/`（live-check.json）、`/tmp/kp-u03-t5-release/`（manifest/SHA256SUMS）；远端 PR #45、run #560/#561、release `v0.6.2-dev.561`、updates commit `0bbeca18…`。

- 2026-12-07 收尾清理（用户确认任务分支与 worktree 已合并，可清理）：
  - 远端任务分支 `feat/20261207-kp-u03-static-update-feed` 已用 `git push origin --delete` 删除（删除前远端 `6ed4dbf`；PR #45 已 merged，merge commit `065ab6e` 保留）。
  - 旧 Codex 交接 worktree `/Users/sakurasep/.codex/worktrees/kp-u03-static-update-feed/KaneoPilot` 与本地分支 `docs/20261207-kp-u03-static-update-feed` 已清理；其未跟踪计划先备份到 `/tmp/kp-u03-old-handoff-plan.md`（SHA-256 `4673723b…`），内容已包含在 `docs/plans/kp-u03-static-update-feed.plan.md` 的提交历史中；docs 分支 tip `7c4b2d3` 为 `origin/dev` 祖先。
  - 最终 `git worktree list` 仅保留主检出与 KP-QC01 工作树；本地/远端均无 `*kp-u03*` 分支。`updates` 分支与开发版 Release 保留。
