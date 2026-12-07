# KaneoPilot 云端构建与 Release

本文管理 KaneoPilot 自身的 Android / macOS 安装包。Pilot 为其他项目调度发布的业务契约仍见 [release-contract.md](release-contract.md)。

## 构建入口

编译、签名、打包与 Swift/Android 编译检查统一使用仓库的 [Packages Actions](https://github.com/SakuraLoveSmile/KaneoPilot/actions/workflows/packages.yml)，沿维护者当前约定不在本地执行。本地只运行无需编译的 Python 隔离检查、包核验，以及下载云端独立身份 App 后的隔离界面测试。

Android、DMG 与发布入口在启动编译器、JVM 或创建构建目录之前核对 `GITHUB_ACTIONS=true` 和 `RUNNER_ENVIRONMENT=github-hosted`。macOS App、运行时准备与总览隔离预览另有显式本地入口；不用伪造 Actions 环境。这是执行约定，不是凭据或安全隔离边界。

### 本地 macOS 开发（历史入口）

以下保留已有脚本的使用说明；当前云端流程不执行这些本地编译/签名入口。界面核验复用 Packages 生成的 `macos-update-ui-<run>` 独立签名 App，并以 FakeCore 和独立数据目录启动，无须本地编译或重签名。

需要完整 Xcode（含 macOS SDK，完成首次启动组件安装）和 Python 3.9+；工程已包含共享 Scheme，无须 xcodegen。选择开发目录后先运行 `xcodebuild -runFirstLaunch` 完成缺失组件，再执行：

```sh
bash scripts/build_local_macos.sh --check
bash scripts/build_local_macos.sh
bash scripts/build_local_macos.sh --preview 1180x760 dark
```

默认产物与 DerivedData 在当前工作区的 `build/local-macos/`；可用 `LOCAL_BUILD_ROOT` 指定独立目录。首次下载约 25.3 MB 的锁定 CPython 运行时，大小与 SHA-256 均核验；复用缓存也核验锁与归档。完整 App 继续执行云端同源的运行时裁剪、许可拷贝、后端源码哈希与签名检查，输出 `macos-build/KaneoPilot.app`。

`--preview` 使用 FakeCore、独立 bundle ID 与数据目录，不连接真实 Kaneo 或启动真实调度；支持 900×600、1180×760、1440×900 以及 light/dark。预览有自己的解释器路径，不能因为未复制内置 Python 而回落到正式核心。退出预览后可重新运行，不覆盖 `/Applications/KaneoPilot.app`。本地产物不代表已发布，也不替代正式发布前的云端检查。

`KANPILOT_MACOS_SDK` 可指定已注册的 SDK 名或绝对路径，环境检查核对的就是该 SDK。对照旧版系统外观时，可在 SDK 26 构建中加 `KANPILOT_COMPATIBILITY_UI=1`（只向本地 App 的 Info.plist 写入 Boolean `UIDesignRequiresCompatibility`）；SDK 27 起系统忽略该键，须另做原生外观核验，不能把它当作通用的旧外观开关。本机 KP-UI05 对照命令为 `KANPILOT_MACOS_SDK=macosx26.5 KANPILOT_COMPATIBILITY_UI=1 bash scripts/build_local_macos.sh --preview 1180x760 dark`。

| 触发方式 | 检查与产物 | 发布行为 |
| --- | --- | --- |
| 推送到 `dev` 或 `main`，或创建、重新打开、更新 PR | 运行 Python 隔离检查和平台检查，生成 Debug APK、Apple Silicon（arm64）DMG | 不创建 Release |
| Actions → Packages → Run workflow，选择分支（`channel=preview`，默认） | 与分支构建相同；版本为 `0.0.0`，build 为 run number | 不创建 Release；手动选择标签会被拒绝 |
| Actions → Packages → Run workflow，`operation=refresh-update-index`，选择 `dev` 或已包含本任务的 `main` | 只读复核已公开 Release 与资产，刷新 `updates` 分支的静态更新索引；不编译、不创建标签或 Release | 仅更新静态索引，见[软件更新静态索引（v1）](#软件更新静态索引v1) |
| Actions → Packages → Run workflow，选择 `dev` 分支，`channel=dev` | 固定密钥签名 APK、arm64 DMG，版本为 `X.Y.Z-dev.<run number>` | 全部必需 job 成功后创建注释标签并发布 **GitHub 预发布**（开发版），不会成为 latest；客户端把更新通道切到「开发版」才会收到，见[开发版通道](#开发版通道) |
| 推送合规的 annotated `vX.Y.Z` 标签 | 固定密钥签名 APK、arm64 DMG，版本由标签注入 | 全部必需 job 成功后发布正式 Release |

任务分支通过 PR 自动验证。开 PR 前需要预览包时，可在 Actions 中手动选择该分支。推送到 `dev` 或 `main` 时，只改 `docs/plans/**` 会跳过构建。同一分支或同一 PR 的新运行会取消对应的旧运行。手动构建与标签发布独立运行。

也可使用 GitHub CLI 请求分支构建：

```sh
gh workflow run packages.yml --ref main
gh run list --workflow packages.yml --event workflow_dispatch --limit 5
gh run watch <run-id> --exit-status
gh run download <run-id> --dir /path/to/downloads
```

先核对 run 的分支、源码 SHA 和结论再取包。手动构建入口需要这份工作流已在默认分支。普通构建产物和诊断报告保留 14 天。检查失败会保留报告，但不继续生成该平台安装包；不能用失败 run 的零散报告宣称通过。

## 正式版本规则

1. 发布源码必须是远端 `main` 已包含的完整提交。先审查并合并变更，确认该提交的云端检查通过；不从本地脏目录或未合并分支发布。
2. 版本使用严格稳定格式 `vMAJOR.MINOR.PATCH`，各段无多余前导零；正式流程不支持 RC、beta 等预发布标签，唯一的预发布形态是下文的测试版，且只能由手动构建创建。版本号由维护者明确决定，不自动猜测下一版。
3. 使用直接指向该提交的 **annotated tag**。轻量标签、嵌套标签、空注释均拒绝；标签注释就是该版本的发布说明，写明用户可见变化、修复和升级注意事项。
4. 标签和已发布安装包均不可覆盖。标签创建后不得移动或复用；需要改变源码或安装包时创建新版本。稳定版本一次发布一个，等前一版本完成后再推下一个标签。

例如，在确认版本、提交和发布授权后，准备 UTF-8 发布说明文件，再执行（替换示例版本和提交）：

```sh
git fetch origin main --tags
git merge-base --is-ancestor <release-sha> origin/main
git tag -a v1.2.3 <release-sha> -F /path/to/release-notes.md
git push origin refs/tags/v1.2.3
```

推送标签会触发正式发布，不是预览。普通分支推送及手动预览构建不会发布版本。

App 只跟随两条线：`main` 的正式版，和 `dev` 的开发版。任务分支的 `-test.N` 预发布不再对外发布，也不再被任何客户端通道接收；历史上已发布的测试预发布与标签保留在 Release 页面，仅供人工查阅。开发版是 GitHub **预发布**，不会成为 latest，只有把更新通道切到「开发版」才会被提供。

开发版让 `dev` 分支的构建能在 App 内更新，不再手动下载 Actions 产物。它不是正式版：不会成为 latest，只请求 latest 的客户端看不到它；只有把更新通道切到「开发版」才会被提供。Android 目前只有正式版通道。

### 版本与排序规范（唯一规范）

```text
版本   := 稳定 | 测试 | 开发
稳定   := N "." N "." N           N := 0 | [1-9][0-9]{0,8}      每段至多 9 位
测试   := 稳定 "-test." B          B := [1-9][0-9]{0,8}          B 就是该次 Actions run number
开发   := 稳定 "-dev." B           B := [1-9][0-9]{0,8}
tag    := "v" 版本
排序键 := (major, minor, patch, 稳定 ? 2 : 测试 ? 1 : 0, B)      元组逐项按数值比较
```

- 其它形式一律无效：`-rc.N`、`-beta.N`、缺 B 的 `-test`/`-dev`、`-test.0`、`-dev.0`、前导零、`+build`、空白、非 ASCII 数字、超过 9 位的数字段。排序例：`0.2.0 < 0.2.1-dev.9 < 0.2.1-dev.70 < 0.2.1-test.1 < 0.2.1-test.70 < 0.2.1 < 0.3.0-test.1 < 0.3.0`（B 按数值比较，不是字符串）。开发版永远排在同一个基础版的测试版之下。「每段至多 9 位」是对旧 Kotlin 端宽松解析的有意收紧：三端一致，且 B 必须放得进 `versionCode`。
- 提供更新当且仅当候选排序键严格大于已装版本。候选或已装任一方是测试版时，另要求构建号严格增大（Android 是 `versionCode`，Mac 是 `CFBundleVersion`，必须是整数），防止「基础版更高但源码更旧」的测试构建被装上去。两个正式版之间只比版本，同版本不因 build 变化更新。
- 测试版的 B 等于 `build_number`、Android `versionCode`、Mac `CFBundleVersion`。每次构建有自己的 B，所以同一源码重复发布也是不同的测试版。
- **SemVer 陷阱**：`X.Y.Z-任何后缀` 都小于 `X.Y.Z`。基础版若不高于最新正式版，该版本的用户永远收不到，所以发布时强制基础版严格高于最新正式版。
- 共享向量文件 `scripts/tests/fixtures/update-version-vectors.json`（有效/无效字符串、升序序列和更新判定）由 Python 测试、macOS 夹具、Android 单测共同读取；开发版的向量在独立的 `dev` 段，由 Python 测试与 macOS 夹具读取，Android 在出现开发版通道之前按「无效候选」忽略 `-dev.N`。规则变化先改这里和本节，不得实现各改各的。

### 发布开发版

开发版与测试版同一条发布路径，只是 `channel=dev`、从常驻的 `dev` 分支构建、版本为 `<base>-dev.<run number>`：

```sh
git push origin dev
gh workflow run packages.yml --ref dev -f channel=dev -f base_version=0.2.1 -f notes="本次开发版要点"
```

- `dev` 是累积未发布改动的集成分支；任务分支先合入 `dev`，验证通过后再回 `main`。开发版不要求提交已合入 `main`。开发版的基础版从 `0.6.2` 起：首次发布显式传 `base_version=0.6.2`（高于当前稳定版 0.6.1，也高于历史测试版的 0.6.1 基础版），之后的 dev 发布沿用这条线往上递增。
- tag 为 `v<base>-dev.<run number>`，注释标签由发布 job 创建，标注 `Channel: dev`；不要手推 `-dev.` 标签。
- manifest 的 `channel` 为 `"dev"`，其余字段与测试版相同；资产命名为 `KaneoPilot-X.Y.Z-dev.B-android.apk` / `KaneoPilot-X.Y.Z-dev.B-macos-arm64.dmg`。
- Android 目前没有开发版通道：它的解析器把 `-dev.N` 当成无效候选忽略，所以开发版实际上只有 Mac 客户端会收到。

发布 job 与正式版共用并发锁，一次只有一个发布 job 写 Release。它依次：复核产物与 manifest（含 B 等于 `build_number`）；幂等创建注释标签（已存在则必须是指向构建提交的注释标签，否则用 API 创建标签对象与引用）；查找或创建自己的 draft 预发布（正文带 `kaneopilot-ci:<sha>:<run>` 标记）；逐个核验或上传四个资产并读回哈希；最后 `PATCH {draft:false, prerelease:true}` 公开。不带 `make_latest`，也不读取 latest。他人的 draft、同名异包、被移动的标签、轻量或嵌套标签、空说明都在任何写入前中止；已公开的预发布缺资产不静默修补。公开/确认已有 Release 之后，同一 job 仍在 `kaneopilot-stable-release` 锁内运行 `scripts/update_feed.py reconcile` 刷新静态更新索引；索引失败使该 job 失败，但保留已公开 Release。

保留策略：测试预发布与标签全部保留，不自动删除；清理须单独授权。

### 离开预发布通道与数据

- 测试版若升级 SQLite schema，旧正式版核心会 fail closed 拒绝新库（`migration_needed`）。核心在每个升级步骤前自动整库备份到 `~/Library/Application Support/KaneoPilot/backups/schema-<UTC>-vN-to-vN+1/`。
- App 内不提供降级。离开测试通道有两条路：等更高的正式版（App 内更新）；或手动安装旧包，并在 App 与 Plus 会话全部退出后，先另存当前 `kanpilot.db`（及 `-wal`、`-shm`），再把备份目录里的同名文件复制回 `~/Library/Application Support/KaneoPilot/`。发布测试版的说明里应人工标注是否含 schema 变更。

## 签名、产物与发布门

Android 固定使用 JDK 17、SDK / Build Tools 36、仓库校验过的 Gradle wrapper。正式 APK 永久复用既有签名证书，缺少签名配置直接失败；Debug APK 的证书与正式版不同（云端每次 run 的 Debug 证书也互不相同），不能用于验证正式版覆盖升级。测试版 APK 同样用该证书和同一包名，因此测试版与正式版之间可原位互相覆盖，并保留配对与数据。`versionCode` 使用递增的工作流 run number。

仓库发布 Secrets：`ANDROID_KEYSTORE_BASE64`、`ANDROID_KEYSTORE_PASSWORD`、`ANDROID_KEY_ALIAS`、`ANDROID_KEY_PASSWORD`。密钥保存在可恢复的离线保管库；不能提交到 Git、参数或日志。Runner 结束时删除临时 keystore。

macOS 使用 GitHub 托管 macOS runner（Apple Silicon）构建仅含 arm64 的 DMG，最低 macOS 14，不再提供 Intel / Universal 包。App 内置固定版本的 Python 运行时，见[内置 Python 运行时与架构](#内置-python-运行时与架构)。App 和 DMG 为 ad-hoc 签名，**未公证**；Git 和执行后端仍由用户配置。云端构建不等于 Apple Developer ID 签名或公证。

正式 Release 包含以下四项：

- `KaneoPilot-X.Y.Z-android.apk`
- `KaneoPilot-X.Y.Z-macos-arm64.dmg`
- `manifest.json`：版本、源码 SHA、构建编号、架构、大小、SHA256 和签名指纹
- `SHA256SUMS`：两个安装包与 manifest 的完整性校验

只有发布 job 获得 `contents: write`。发布前再次核对远端 annotated tag 的提交和注释，以固定构建身份创建或继续自己的 draft；已有文件必须逐一哈希相同，缺失文件上传后读回验证，全部完成才去掉 draft。发布正文保留版本说明和真实安装要求。

`codex-platforms` 是 Packages 的必需发布门禁：在固定工具版本的 GitHub-hosted macOS arm64 runner 上，用专用含 SwiftPM 插件的 Flutter 工程分别验证用户可选择的两种权限。默认受限模式覆盖冷配置下的 analyze/test、锁定离线依赖准备、只读及禁公网反例和 resume；macOS 以共享 UTI 探针核对模型前阻断与设置指引，Android 则以实际 Gradle 版本和同沙箱的 SDK 项目根可写探针核对模型前兼容限制。受限原生不兼容时记录 blocked 与零模型调用；实际支持时对应原文构建必须退出 0，不自动降级。显式无沙箱模式冻结 v3，核对真实 exec/resume 启动参数，并直接运行原文 analyze/test/macOS/APK 四条命令，要求全部退出 0、两端产物完整及源码指纹不变；`codex sandbox` 不能模拟无沙箱。两模式均检查缺缓存准确失败。该夹具不调用模型或生产 DB；其通过证明所列工具/夹具范围，不能代替用户业务任务或实体设备验收。日志、冻结 spec、原生命令退出码和产物指纹作为 `codex-platforms-<run>-<attempt>` artifact 保留；失败阻止 Release，不以 KaneoPilot 自身打包通过代替。

BOT 正反对照直接调用固定 SDK 的真实检测器，分别使用全新 XDG 目录及默认状态构造，核对实际 `tool_state` 路径和落盘结果。负向证据必须包含真实 metadata 请求的拒绝：操作系统权限错误码，或 Codex 代理在上游连接前返回的 HTTP 403、专用 `x-proxy-error: blocked-by-allowlist` 响应头与目标、原因、决策、策略来源均精确匹配的拒绝 JSON。普通网络故障、普通 403 或其他 HTTP 响应一律拒绝。固定 Flutter SDK 会将任何完成的 HTTP 响应判为 bot，故代理拒绝分支核对真实的 `true` 持久状态，系统权限错误分支核对 `false`；不伪造 SDK 结果。响应正文在真实 getter 完成后另行有限读取，不改变 SDK 的请求路径。正常 Flutter 命令的冻结 XDG 状态也单独保存；诊断探针不替代业务 verify。

本工作流中最终 `publish` 与独立 `refresh-update-index` job 使用同一把 `kaneopilot-stable-release` 共享并发锁，避免两次发布或发布与索引刷新同时修改 latest 或 `updates` 分支；检查和构建仍按各自标签运行。GitHub concurrency 不是可靠队列，新的等待 job 可能替换原等待 job，因此仍须遵守一次发布一个版本；索引写本身另以非强推 ref 更新和版本比较兜底。只有比当前 latest 稳定版本更高的版本才设为 latest；补发旧版本不会将稳定下载入口降级。无法识别当前 latest 版本时明确受阻，需维护者核对，不能猜测。

### 内置 Python 运行时与架构

Mac 只发布和更新 Apple Silicon（arm64）。`v0.4.0` 是最后一个 Universal 正式包，旧包仍留在发布页；Intel Mac 不再有新版本。App 自带固定版本的 CPython，不再依赖机器上的 `python3`：Homebrew、pyenv、python.org 以及 Xcode 命令行工具的占位程序都不会被用到。

- **包与清单**：文件名 `KaneoPilot-X.Y.Z[-test.B]-macos-arm64.dmg`，清单里 macOS 条目的 `architectures` 恰为 `["arm64"]`。Mac 更新器、安装助手与发布脚本只接受这个名字和这组架构，不接受 Universal 包名，也不接受 `arm64` 之外的任何架构集合；稳定通道和测试通道都要求精确包名。预览构建的 DMG 为 `KaneoPilot-ci-<run>-macos-arm64-local-signed.dmg`，artifact 为 `macos-arm64-local-signed-<run>`。
- **锁定**：`scripts/python-runtime.lock.json` 记录 python-build-standalone 的发布标签、归档名（`aarch64-apple-darwin`、`install_only_stripped`、GIL 版）、下载 URL、字节数、SHA-256、`archs=["arm64"]`、允许的最高 `minos`，以及许可文本来自的发布（`licenses_release`）。仓库不提交解释器二进制。它是构建输入，不是 Python 包依赖；Python 包依赖仍只允许 vendored（`core/_vendor`）。
- **下载与校验**：`scripts/fetch_python_runtime.py` 只在云端运行（同样先过 `require_actions.sh` 的守卫），只允许锁定的 HTTPS 主机与路径；字节数或 SHA-256 任一不符就删除并失败，解包拒绝绝对路径、`..` 和越界符号链接。不静默换版本；上游发布被撤下时构建失败，是否镜像由维护者决定。
- **布局**：`KaneoPilot.app/Contents/Resources/python/`，入口 `bin/python3`，保持归档里的相对符号链接。不放在 `Resources/core` 下（构建脚本会清理那里的 `__pycache__`）。Python 与静态链接库的许可文本随包放在 `Contents/Resources/licenses/python/`。
- **裁剪**：App 只以子进程方式运行 `bin/python3`，从不链接 libpython，因此归档里有约 20 MB 是用不到的东西。`scripts/build_app.sh` 在运行时拷入 `Contents/Resources/python/` 后、交给 `prepare_python_runtime.py` 之前删掉四项，任一项缺失即构建失败：`lib/libpython3.13.dylib`（`otool -L bin/python3.13` 不引用它，运行时 9 个 Mach-O 里只有它自己引用自己）、`include/`（C 头文件）、`lib/python3.13/config-3.13-darwin`（构建期配置与 `python.o`）、`lib/python3.13/_pyrepl`（交互式 REPL）。每一项都经过「移除后导入云端冒烟集与全部 95 个核心模块」的验证；云端实测（run 41449845868）运行时 80.8 MB → 60.6 MB（`bin/` 17.6 MB、`lib/` 42.9 MB），DMG 55 MiB → 40 MiB。**清单里只能放不损失能力的条目**：`pip`/`ensurepip`、Tcl/Tk、`tkinter`、`idlelib`、`pydoc_data` 都会改变内置解释器的能力，属于另一项决定；`scripts/tests/test_bundled_runtime_trim.py` 用白名单把清单限制在无损集合内。
- **许可文本**：运行时静态链接 OpenSSL、SQLite、libffi、expat、mpdecimal、bzip2、xz（liblzma）、ncurses、readline（libedit 实现）、libuuid 与 Tcl/Tk，公开发布必须随包附上它们的声明。`install_only_stripped` 归档只带 PSF 的 `LICENSE.txt`，因此其余文本一次性取自**同一个发布**的 `full` 归档（`cpython-<版本>+<标签>-aarch64-apple-darwin-pgo+lto-full.tar.zst` 或 `debug-full`；两者的 `python/licenses/` 内容一致，解包需要本机有 `zstd`）里的 `python/licenses/` 目录，检入 `scripts/licenses/python/`，由 `scripts/build_app.sh` 复制进包；目录为空或缺失会让构建失败。链接库清单以该发布 `PYTHON.json` 的 `python_config_vars.MODLIBS` 加 `tcl_library_paths` 为准，`scripts/tests/test_bundled_python_licenses.py` 逐个核对每个链接库都有对应文本。**升级运行时版本时必须重新取一遍**：只改 `release_tag` 等字段而留着旧的 `licenses_release`，会被 `LOCK_FIELDS` 的字段校验和该测试同时拒绝。
- 核心源码拷入 `Contents/Resources/core/` 并清除旧缓存后，`scripts/build_app.sh` 在签名前用内置解释器生成 unchecked-hash 字节码。云端冒烟从只读挂载的 DMG 核对代表模块的字节码格式、版本标记和源码哈希，再用内置解释器运行 `doctor`。
- **DMG 压缩**：`scripts/build_dmg.sh` 用 `hdiutil create -format UDZO -imagekey zlib-level=9`。`man hdiutil` 写明 UDZO 默认级别是 1（最快），而内置运行时约 81 MB、以字节码和文本为主，级别 9 对每次在线更新的下载量影响明显。
- **签名与校验**：先对运行时里每个 Mach-O 由内向外逐个 ad-hoc 签名，再对整个 App 签名；以 `codesign --verify --deep --strict` 为准，不依赖 `--deep` 自动覆盖 `Resources`。云端核验 App 内**每个** Mach-O 的架构恰为 `arm64`、`minos` 不高于 14.0，`otool -L` 只引用 `@rpath`、`@executable_path`、`@loader_path`、`/usr/lib`、`/System/Library`。标准库字节码必须有效，运行时不得向 App 包写文件。
- **云端冒烟**：`macos-package` 在生成的 DMG 的挂载副本上，用清空环境（`env -i`）的内置解释器导入 `ssl`、`sqlite3`、`ctypes`、`plistlib`、`fcntl`、`zlib`、`bz2`、`lzma`、`hashlib`、`http.server`、`urllib.request`，打印 `ssl.get_default_verify_paths()` 并要求证书文件存在，向 `https://api.github.com/` 发一次真实 HTTPS 请求（任何 HTTP 状态都说明握手与证书校验通过），再用临时数据库跑 `kanpilot.py doctor`。
- **运行**：App 拉起的所有 Python 进程（核心命令、引擎、执行端调度、手机服务、MCP 服务、更新助手）都直接执行内置解释器，不经 shell 脚本中转，不查 `PATH`；找不到时给出明确错误，不回退到系统 `python3`。唯一的覆盖是环境变量 `KANPILOT_PYTHON`（须存在且可执行，供夹具与开发使用）。子进程环境清除继承的 `PYTHONHOME`、`PYTHONPATH`、`PYTHONSTARTUP`、`PYTHONUSERBASE`，设置 `PYTHONNOUSERSITE=1` 与 `PYTHONDONTWRITEBYTECODE=1`。核心源码继续保持 Python 3.9+ 兼容，并在 3.11 与 3.13 上都通过检查；开发 CLI 和宿主里手工登记的 MCP 服务仍可使用外部 Python。目标项目的 verify 命令由执行端自己的环境解释，不用内置解释器。
- **TLS**：内置解释器使用系统证书文件（macOS 的 `/private/etc/ssl/cert.pem`），不内置 CA 包；`doctor` 的 `python_runtime` 项报告其可用性，包内运行时找不到证书时失败。
- **更新助手**：助手会原子交换新旧 App 目录，所以不能让正在运行的解释器位于被换走的目录里。`prepare` 在当前解释器位于目标 App 的 `Contents/Resources/python/` 之内时，把整个内置运行时用 `/bin/cp -c -p -R` 克隆到更新任务目录的 `runtime/`（APFS 上是写时复制；目标卷不支持克隆时 `cp` 自己退回普通复制，不另设 `ditto` 分支），再用克隆出的解释器做一次导入自检（`ctypes`、`fcntl`、`plistlib` 等与 `renamex_np`）。克隆或自检失败则 `prepare` 失败、清掉暂存包，更新不会开始：问题在 App 仍完整可用时就以明确错误暴露。第二道关是 `launch` 的 10 秒握手——助手 10 秒内没有写出 `waiting_for_exit` 就取消退出，旧 App 继续运行。解释器不在目标 App 内（开发、夹具、云端检查）时原样使用。`prepare` 在结果里返回 `python_path`；`launch` 用这个解释器运行助手，助手在 `result.json` 的每次写入里记录自己的 `sys.executable`（`python` 字段），真机验收据此确认助手确实跑在克隆上。已经执行过的旧任务（`launch_requested`、`launch_unconfirmed`、`recovery_required`、`failed`）的 `runtime/` 在下一次 `prepare` 时删除，只删克隆，不删任务记录。交换前助手最多等待 20 秒，直到没有任何可执行文件位于目标 App 包内的进程（助手自身除外；按 `ps` 的 `comm` 取包路径前缀匹配）。到期仍有则以 `update_busy` 拒绝并给出进程号；此时若没有 App 主程序在运行，重新打开旧版 App，避免用户什么都不剩。
- **从通用包迁移**：旧 Universal 版本（包括 `v0.4.0`、`v0.2.0` 和 `0.3.0-test.75` 及更早的测试包）的更新器只认通用包名和 `["arm64","x86_64"]`，看不到 arm64 包。首次迁移到 arm64 + 内置 Python 的正式版或测试版需要手动安装一次：退出 App，把新的 `KaneoPilot.app` 换进 `/Applications`，浏览器下载的 DMG 再执行 `xattr -dr com.apple.quarantine /Applications/KaneoPilot.app`；之后使用应用内更新。

## 失败与恢复

- 检查或打包失败：查看同一 run 上传的 `isolated-check-reports-*`、`android-check-reports-*`、`macos-check-reports-*`（macOS 分 `-fixtures` 夹具日志与 `-package` 打包日志）；修复源码后走新提交和新版本。
- 上传中断且已有自己的 draft：优先重跑原 run 的失败发布 job，复用原 run 的产物。只补缺失资产，禁止覆盖已有异包。
- 如果发布 job 因并发等待被取消，等当前发布结束后重跑原 run 中被取消的 job，复用原产物；不要为恢复另推标签或创建新 run。
- 不要为同一个标签手动创建新 run：新的构建编号与旧 Release 身份不同。也不要删除标签、Release 或资产来绕过身份检查。
- 若原产物已过期，或重建后的字节不同，保留原现场并发布新版本；不要声称重复构建一定产生逐字节相同的 DMG。
- 已发布版本再次核对保持只读；缺失或内容冲突明确失败，不悄悄修补。
- Release 已公开但静态索引刷新失败：保留已公开 Release，job/run 显示失败并给出恢复入口（受信 dev/main 上 `gh workflow run packages.yml --ref dev -f operation=refresh-update-index`）；重跑原发布 job 也应先只读验证 Release 再幂等刷新索引。不要删除 Release、移动标签、覆盖资产或重新打包补偿。
- 测试版发布失败或被取消：draft 对客户端不可见。重跑原 run 中失败或被取消的发布 job，复用原产物；原产物已过期或字节不同，就前滚发布新的测试版（新的 run number）。不要为同一个 run 另建标签，也不要删除标签、Release 或资产来绕过身份检查。

下载正式包后，在下载目录运行 `shasum -a 256 -c SHA256SUMS`，并对照 `manifest.json` 的源码 SHA、版本和签名身份。构建成功、安装验证、真机验收和正式发布分别记录。

## App 内获取更新

macOS「设置 → 高级 → 软件更新」与 Android「连接 → 软件更新」使用固定公开仓库 `SakuraLoveSmile/KaneoPilot` 的更新元数据与 GitHub Release，不需要 GitHub、Kaneo 或手机配对凭据。正常检查先读本仓库的静态更新索引，只有索引暂不可用时才有限回退固定 GitHub API；索引契约与发布端流程见[软件更新静态索引（v1）](#软件更新静态索引v1)。更新偏好和安装包缓存属于各平台 App，不写调度 SQLite，也不改变任务协议。两端默认启用自动检查和自动下载；Mac 在 App 运行期间、Android 在前台每 6 小时检查，重新进入前台会补做已到期检查。关闭自动检查仍可手动检查；关闭自动下载仍可手动下载。Android 自动下载仅在非计费网络进行，手动下载可使用当前网络。

共享获取规则：

- 正式版通道只接受固定仓库最新的非 draft、非 prerelease 的严格 `vMAJOR.MINOR.PATCH` 正式版（正常检查来自静态索引的 `stable` entry，回退时来自 `/releases/latest`），按三段整数比较；版本相同或较旧不升级。同版本不因 build 变化更新。开发版通道的规则见下文「开发版通道（客户端）」。版本为 `0.0.0` 的云端开发包以及 Android Debug 包可以手动查看正式版，但不会自动检查、下载或安装，以免把候选源码换回旧正式版或让自动测试访问真实网络。
- **先比版本，再读清单**：检查先用索引/Release 的 tag 版本与已装版本比较，候选不高于已装版本就直接显示「已是最新」，不读取 `manifest.json`，也不校验包身份。这与「候选严格更高才提供」等价，不会放过任何本来会提示的更新；好处是不符合当前包契约的旧发布（例如通用的 `v0.2.0`）只要不会被提供，就不会让检查报错。启动时恢复上次保存的候选走同一规则：不高于已装版本，或不满足当前包契约，一律静默丢弃候选和对应的缓存包。候选更高却校验失败，仍然是错误。
- 一次检查冻结候选的 tag、发布页、资产名和下载 URL（静态索引即该快照）。`manifest.json` 来自该候选的唯一同名资产；目标包名固定为 `KaneoPilot-X.Y.Z-macos-arm64.dmg` / `KaneoPilot-X.Y.Z-android.apk`。下载不能重新走 latest 别名。所有元数据 URL 和初始下载 URL 均须是固定仓库的 HTTPS URL；索引 URL 另受[静态索引传输白名单](#软件更新静态索引v1)约束，资产下载仅允许重定向至 GitHub 的 HTTPS 资产 CDN，不发送凭据。
- manifest 顶层 `version/tag/source_sha/build_number` 与目标 artifact 的同名身份一致；目标平台唯一、文件名一致、SHA256 为 64 位十六进制、大小为正整数且不超过 1 GiB，源码为 40 位十六进制，build 为正整数。元数据读取最多 2 MiB。包实际字节数和 SHA256 均通过后才进入可安装状态；中断、超长、哈希不符或网络失败给出明确重试入口，不把部分文件当完整包。重复点击不创建并发的检查/下载/安装。
- macOS `signature_type=codedirectory-sha256` 是 **DMG** 的 CodeDirectory 指纹；Android `certificate-sha256` 是 APK 证书指纹。SHA256 与这些发布元数据来自同一个 HTTPS 发布来源，不代表独立签名认证；macOS 仍为 ad-hoc、未公证。

Mac 点击「安装并重新启动」后先复核包及 DMG 签名、只读挂载、校验内部 App 的签名、bundle ID、版本和构建号，将新版暂存到安装目标的同一卷。仅支持可写且非符号链接的现有 `local.kaneopilot` App；只读卷、权限不足或开发预览给出原因与发布页入口。退出沿现有草稿保存、引擎、手机服务和 MCP 所有权清理流程；任何一步失败都取消安装。退出请求必须由主线程的 run-loop 回调发起，不能从 GCD 主队列回调（Swift 并发主 actor 任务）里同步调用 AppKit `terminate`：`.terminateLater` 的清理与回复是主 actor 任务，主队列回调中的嵌套退出等待不会排空 GCD 主队列，会永久停在等待退出；等待超过 `SoftwareUpdateManager.defaultExitHandshakeTimeout` 时取消安装并显示超时。旧进程成功退出后独立安装助手才原子交换 App，并请求重新启动；旧 App 以独立备份保留。替换失败或确定新版尚未运行的启动失败恢复旧 App；启动超时/状态未知时保留现场和备份，不能回滚可能已运行的新版。启动请求成功后的回执写入失败也不反向交换 App。助手不读取或迁移用户 DB、任务数据和凭据，不停止外部 Plus 会话。

安装助手按规范化安装目标共享一把非阻塞文件锁：父进程退出且安装确认匹配后、目标快照检查前取得，持续覆盖交换、启动和失败恢复。不同 job 争用同一目标时，后到者报告更新忙碌，不替换或额外启动 App；锁释放后，旧 job 仍须重新通过目标身份检查。锁文件位于 App 之外并保留，避免删除后出现不同锁 inode。

Android 下载后先核对 APK 包名、版本、`versionCode`、发布证书指纹以及当前安装包签名；版本号须更高，`versionCode` 须递增，签名须一致。Debug 包不支持覆盖正式签名包，明确报告原因，不通过卸载绕过。安装仅在用户点击后请求「允许安装此来源」并交给 Android 系统安装器确认，使用只读 FileProvider URI，保留配对、Keystore 和应用数据。取消安装后仍可再次安装，返回 App 时重新核对已安装版本。

### 开发版通道（客户端）

- Mac 的更新通道是两档选择（正式版 / 开发版），保存在 `softwareUpdate.channel`。旧版本的三档记录里 `test` 与 `dev` 都落到「开发版」，布尔开关 `softwareUpdate.receivesTestBuilds` 按其值迁移（true→开发版，false→正式版）；没有任何记录的新安装默认「开发版」。
- 通道决定接受哪些版本形态：正式版只收 `X.Y.Z`；开发版收 `X.Y.Z` 与 `-dev.N`。任务分支的 `-test.N` 无论哪个通道都不再被接收。
- 开发版候选：正常检查在索引的 `dev` 与 `stable` 两个 entry 中按共享排序取更高者；只有索引暂不可用并回退 API 时，才使用 `GET /repos/SakuraLoveSmile/KaneoPilot/releases?per_page=100`，只保留 `prerelease=true`、`-dev.N` 形态的条目，并自行排序（GitHub 列表按提交日期排序且只取前 100 条）。胜出候选的 manifest 必须 `channel` 为 `dev`、`build_number` 等于 B、`base_version` 与 `branch` 合规。胜出候选校验失败就是错误，不退回另一个。
- 正常检查只读静态索引，匿名 GitHub API 请求数为 **0**；索引成功时不得再请求 API。仅索引遇到[允许回退的暂不可用错误](#索引不可用时的回退错误分类与恢复时间)时，才回退原 API 一次：正式版通道最多 1 次、开发版通道最多 2 次（上限，不是固定请求数）。索引/清单结构、身份、哈希、通道、schema 或证书错误不回退，也不换较旧候选。
- 把通道收窄到「正式版」时，待安装的开发版候选、缓存包、进行中的下载和持久化记录一并清除；已装开发版保持不动，等待更高版本。
- 传输白名单放行固定索引 URL（`https://raw.githubusercontent.com/SakuraLoveSmile/KaneoPilot/updates/channels.json`，仅此一条 Raw 路径）、latest、上述列表 URL，以及 `…/releases/download/<合规标签>/<manifest.json 或对应安装包>`；历史 `-test.N` 标签仍在传输白名单内，但两档客户端通道都不提供测试版。目标包名 `KaneoPilot-X.Y.Z[-dev.B]-macos-arm64.dmg`。
- 资产解析白名单同样保留历史 `-test.N` 形态，只为读取旧记录；通道过滤独立保证测试版不会被提供给用户。
- 自动下载仅在「开发版通道 + 自动下载开启」时进行；安装前仍需用户确认，界面显示「开发版」标记与来源分支。
- 开发版 Mac App 的 `CFBundleShortVersionString` 是 `X.Y.Z-dev.B`、`CFBundleVersion` 是 B；安装助手按同一排序规范只安装更高的版本，涉及预发布时构建号也须更高。
- 旧测试版构建（`X.Y.Z-test.B`）会被识别为预发布，但两条通道都不再提供它：要回到开发版线，需手动安装一次开发版安装包。

## 软件更新静态索引（v1）

本节是软件更新元数据来源的权威定义。正常检查先读本仓库 `updates` 分支根目录的静态索引；索引成功时**不再**请求匿名 GitHub API。只有索引遇到本节允许的暂不可用错误时，才回退一次固定 API。索引只保存已经公开的发布信息，不包含源码、令牌、本机路径、调度数据或私人日志。

固定入口（客户端唯一允许的索引地址）：

```text
https://raw.githubusercontent.com/SakuraLoveSmile/KaneoPilot/updates/channels.json
```

- 传输白名单只放行该 HTTPS URL：主机 `raw.githubusercontent.com`、仓库 `SakuraLoveSmile/KaneoPilot`、分支 `updates`、精确路径 `channels.json`；禁止 userinfo、查询串（包括防缓存随机参数）、非 443 端口，以及任何其他 Raw 或仓库路径。重定向逐跳校验，任一跳不满足同一规则即失败；跨源跳转不携带 Authorization/Cookie。该来源不改变安装包与 Release 资产既有的传输白名单。
- 响应上限 512 KiB，流式读取也检查；超限、证书校验失败、非法重定向或非 200 都按失败处理，不显示部分内容。
- `generated_at` 是发布端生成时刻，不能代替本机成功检查时间；长时间没有发布不等于索引过期。

### v1 数据形状

```json
{
  "schema_version": 1,
  "repository": "SakuraLoveSmile/KaneoPilot",
  "generated_at": "2026-12-07T02:30:00Z",
  "channels": {
    "stable": null,
    "dev": {
      "source_sha": "40 位小写十六进制",
      "build_number": 551,
      "manifest_sha256": "64 位小写十六进制",
      "release": {
        "tag_name": "v0.6.2-dev.551",
        "html_url": "https://github.com/SakuraLoveSmile/KaneoPilot/releases/tag/v0.6.2-dev.551",
        "draft": false,
        "prerelease": true,
        "body": "公开说明（不超过 16384 UTF-8 字节）",
        "assets": [
          {"name": "KaneoPilot-0.6.2-dev.551-android.apk",
           "browser_download_url": "https://github.com/SakuraLoveSmile/KaneoPilot/releases/download/v0.6.2-dev.551/KaneoPilot-0.6.2-dev.551-android.apk",
           "size": 18742016},
          {"name": "KaneoPilot-0.6.2-dev.551-macos-arm64.dmg",
           "browser_download_url": "https://github.com/SakuraLoveSmile/KaneoPilot/releases/download/v0.6.2-dev.551/KaneoPilot-0.6.2-dev.551-macos-arm64.dmg",
           "size": 47251712},
          {"name": "manifest.json",
           "browser_download_url": "https://github.com/SakuraLoveSmile/KaneoPilot/releases/download/v0.6.2-dev.551/manifest.json",
           "size": 2048},
          {"name": "SHA256SUMS",
           "browser_download_url": "https://github.com/SakuraLoveSmile/KaneoPilot/releases/download/v0.6.2-dev.551/SHA256SUMS",
           "size": 512}
        ]
      }
    }
  }
}
```

- 顶层必填：`schema_version`（整数，恰为 1）、`repository`（恰为 `SakuraLoveSmile/KaneoPilot`）、`generated_at`（UTC RFC3339 `YYYY-MM-DDTHH:MM:SSZ`）、`channels`（恰含 `stable` 与 `dev`）。两者都写 `null` 是无效索引；只有发布端确认对应通道确实没有公开版本时才能写 `null`，接口错误不能当成「没有版本」。
- `entry`：`source_sha` 为 40 位小写十六进制；`build_number` 为正整数；`manifest_sha256` 是 `manifest.json` 精确字节的 SHA-256（64 位小写十六进制）。`release` 是现有 `GitHubSoftwareRelease` 解析器可解码的最小快照：`tag_name` 为合规 `vX.Y.Z` 或 `vX.Y.Z-dev.B`，`html_url` 是本仓库该标签的固定发布页，`draft` 为 false，`prerelease` 与通道一致（stable 为 false、dev 为 true），`body` 为公开说明且不超过 16384 UTF-8 字节（不截断编码），`assets` 恰含该标签的 APK、arm64 DMG、`manifest.json`、`SHA256SUMS` 四个唯一资产；名称与 `browser_download_url` 必须由标签按既有规则推导，`size` 为正整数。索引是发布流程验证后的快照，不代表客户端本次调用了 GitHub API。
- 同一 schema 下未知新增字段可忽略；未知 `schema_version` 明确报「不支持的更新索引格式」，不得回退掩盖。数值拒绝布尔、负数和浮点；必填、类型、重复身份、通道与来源均严格校验。
- 共享样例 `scripts/tests/fixtures/update-feed-v1.json` 同时供 Python 与 macOS 夹具读取；其中测试专用的 `_fixture.test_manifests` 保存对应 `manifest.json` 的精确字节并标注用途，用于核对 `manifest_sha256`。生产 schema 不因这些测试字段改变。

### 通道选择与校验责任

1. 正式版通道只读 `stable` entry；开发版通道在 `stable` 与 `dev` 两个 entry 中按共享版本排序取更高者。两档都拒绝 `-test.N`。
2. 先完整校验索引与 entry 身份。候选不高于已装版本时按无更新处理，不读取其 manifest。胜出且更高时，从标签推导的不可变 URL 读取 `manifest.json`，核对资产大小、`manifest_sha256`、`source_sha` 与 `build_number`，再交给原 `SoftwareReleaseParser` 校验版本、通道、分支、macOS 架构与资产身份；既有包校验与安装确认不放宽。
3. 任一索引/胜出清单的结构、身份、大小、哈希、来源或通道校验失败，整次检查失败：不换较旧候选、不换 API、不用旧缓存声称成功。已选定候选的 manifest 网络失败同样只报告该候选不可验证。
4. 安装包仍从本仓库固定标签资产下载，继续校验大小、SHA256、签名指纹和安装时身份。索引哈希是同一 GitHub 信任边界内的完整性绑定，不是独立数字签名或离线发布者认证。

### 索引不可用时的回退、错误分类与恢复时间

- 每次检查最多读一次索引，同次不立即重试。仅 DNS/连接失败、超时，或 HTTP 403、404、408、410、429、5xx 时允许回退一次原 API：正式版最多 1 次匿名 API，开发版最多 2 次（latest + 列表）。两个来源不混合。取消、证书校验失败、非法重定向、响应超限、JSON/身份/哈希/通道/schema 错误不允许回退；候选清单失败也不触发来源回退。
- 回退 API 使用原候选算法与大小限制，保留前 100 项的能力边界，不新增匿名分页扫描。API 冷却未结束时跳过整个 API 回退，不发探测请求，保留静态源原错误并说明兼容接口的恢复时间。
- 双来源失败保留两段简短来源诊断，不用后一个错误覆盖前一个；界面用固定中文模板，不显示出口 IP 或服务端原文。错误正文最多读 4 KiB，仅用于识别 GitHub 明确的限流信息；日志不写认证头、签名下载 URL 查询串或任何 Token。
- 分类：API 403 且 `X-RateLimit-Remaining=0`（或 GitHub JSON 明确 `API rate limit exceeded`）为主额度耗尽，用有效 `X-RateLimit-Reset` 计算恢复时间；403 secondary rate limit 或 429 为限流，优先有效 `Retry-After`（秒数或 HTTP-date），缺失按 15 分钟；其他 403 为访问拒绝，不能归类为额度耗尽；其他暂时网络/5xx 为来源暂不可用，不在同次循环重试。
- 多个有效服务端时间取较晚者并加 5 秒余量；用响应 `Date` 与接收时间校正服务端绝对时间；时间无效、已过期或缺失按 15 分钟。持久化等待至少 60 秒、最长 24 小时，异常值不能永久锁住更新。
- 成功后自动检查仍为 6 小时；完整失败后 15 分钟再试；任意两次手动检查至少间隔 60 秒并持久化。API 冷却单独保存且只约束 `api.github.com`，静态源仍按正常/失败调度尝试；切换通道不清除 API 冷却。

### 发布端生成与原子更新

`python3 scripts/update_feed.py reconcile --dry-run` 只读生成差异，可在本地运行，但仍需要 `GITHUB_TOKEN` 读取 GitHub API（无 Token 会在联网前退出）；`python3 scripts/update_feed.py reconcile` 实际写入，只允许 GitHub-hosted Actions（先过 `scripts/require_actions.sh` 的同一守卫）。实际仓库、分支和路径固定为上述来源，写操作使用 job 的 `contents: write` Token，客户端不接触它。

1. 正式版只用鉴权 `GET /releases/latest` 的业务语义，不能以扫描到的最高稳定标签替代。开发版完整分页读取公开 Releases，按共享排序取最高合规 `-dev.N`，忽略 draft 与历史 `-test.N`。任一分页失败、latest 身份无效或选中候选不完整即失败：不写 `null`、不降级到次新候选。
2. 对选中的至多两个候选：验证 annotated tag 直接指向 manifest 的 `source_sha`；核对公开/draft/预发布标志、固定资产名、完整资产分页、大小、清单字段、构建号、两平台签名指纹与架构。dev 的 manifest 必须 `channel=dev`、`branch=dev`、B 等于 `build_number`；stable 保持既有的无 `channel` 形状。`target_commitish` 只作辅助，不作为源码身份依据。
3. 读取 `manifest.json` 与 `SHA256SUMS`；两份包名称、大小、SHA256 必须一致。包资产有 GitHub `sha256:…` digest 时比较 digest；缺 digest 时才以受限流式读取计算哈希，严格检查声明大小与 1 GiB 包上限。不下载安装或执行包。
4. 已有索引时：任一通道版本不得倒退，已有非 `null` 通道不得静默消失；同一标签的源码、构建号、manifest 哈希或资产身份变化必须失败；仅正文等允许显示字段可更新。内容无变化时不为 `generated_at` 制造提交。远端撤回导致冲突时报告并等待明确决定，不自动改写历史。
5. 原子写：读 `updates` 分支头 H；写 blob，基于原 tree 只替换 `channels.json`（保留其他文件），创建 parent 为 H 的 commit，再以 `force: false` 更新 ref。GitHub 的非快进检查拒绝竞争写入；冲突时重读来源与分支并重算，最多再试一次，仍冲突明确失败，不强推。
6. 首次无 ref 时创建无 parent 的初始 commit 再建 `refs/heads/updates`，不复制 dev 源码；创建竞争同样重读判断。已有分支存在但无文件可补文件；已有索引格式或身份异常时停止，不自动覆盖修复。
7. 成功后按新 commit SHA 经 API 读回 `channels.json`，核对完整字节哈希与 ref 指向，输出 ref/commit、通道标签与更新状态；不谎报 Raw/CDN 已可见。

### refresh-update-index 模式

Packages 的 `workflow_dispatch` 提供 `operation` 输入：`build`（默认）与 `refresh-update-index`；普通 push/PR/tag 完全保持原构建路径。`refresh-update-index` 仅允许 `workflow_dispatch` 且 ref 为 `dev` 或已包含本任务的 `main`，要求 `channel=preview`、`base_version`/`notes` 为空、`probe_session_fulltext=false`；参数不符明确失败，且不会在路由前把刷新当成预览构建。该模式只执行只读路由校验与独立刷新 job：identity、测试、两端编译、codex-platforms 与包发布全部跳过。刷新 job 单独获得 `contents: write`、使用与 publish 相同的 `kaneopilot-stable-release` 锁，从所选受信分支的本次固定 SHA 运行 `scripts/update_feed.py reconcile`，不运行 PR 或任意输入脚本；只重新验证已有公开成果，不安装、不执行下载包。

### Release 已公开但索引失败

Release 与索引不是跨资源事务。正常发布 job 在资产校验并成功公开/确认已有 Release 之后、仍在发布锁内执行 reconcile；失败时 job/run 必须显示失败，保留已公开 Release，并打印「Release 已公开，索引未刷新」及恢复入口（受信 dev/main 上 `gh workflow run packages.yml --ref dev -f operation=refresh-update-index`）。不得删除 Release、移动标签、覆盖资产或重新打包补偿；重跑正常发布 job 应先只读验证已公开 Release，再幂等刷新索引。

### 旧客户端过渡

0.6.2（含构建 551）及更老的客户端不认识静态索引，仍按原 API 规则检查。过渡发布说明要给出修复版固定标签链接、校验值与手动安装步骤，或说明等 API 额度恢复后正常升级；不能承诺旧客户端无需升级便自动摆脱限流，也不能为验证覆盖用户的 `/Applications/KaneoPilot.app`。Android 目前不读索引，继续使用原正式版 API 规则；索引仍保留两平台资产信息，供以后独立接入。

## 缓存清理

GitHub 托管 runner 使用临时工作区；当前流程不持久化 Xcode DerivedData 或 Gradle 构建输出缓存。App/DMG 默认输出和 DerivedData 放在 `RUNNER_TEMP`，本机不再生成 `build/DerivedData` 或 `dist`。

本地只清理确认可再生成且没有活动引用的 DerivedData、项目 Gradle 缓存、Python / pytest 缓存。`build/` 内可能包含验证证据、数据库、安装备份和嵌套 Git 仓库，不能整目录删除；`dist/` 中已有安装包和恢复材料保留。全局缓存、已安装软件及用户数据库不随项目清理。
