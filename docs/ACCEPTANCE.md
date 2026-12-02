# 实现验收记录

版本：1.5.0 / build 10。日期：2026-12-02，Asia/Shanghai。环境：macOS 15.7.4 arm64、Swift 6.2.4、Xcode 26.3、Git 2.50.1、OpenSSH 9.9p2。

所有自动化 Git 验证使用新建临时工作区、真实对象与本地 bare remote，Git 写入限于这些临时目录。实际业务仓库只作只读检查，没有对正式远端 Push / force push，也没有读取或复制 SSH 私钥正文。

## 1.5.0 自动化证据

| 项目 | 结果 |
|---|---|
| Core（`swift test --package-path Packages/GitBridgeCore`） | 195 个测试，0 failures（含 Workflow 界面状态层；最终审查补的 2 条回归先失败后通过） |
| UI tests（14 条，见 [`BUILD.md`](BUILD.md)） | Release 全量 14 条通过，`** TEST SUCCEEDED **`，用时 247 秒 |
| Release 打包（`Scripts/package-app.sh Release`） | 通过：1.5.0 / build 10，arm64，最低 macOS 14.0，ad-hoc 签名校验通过，生成 `dist/GitIdentityBridge-arm64.zip` 与 `SHA256SUMS.txt` |
| 安全检查：`grep -rn "reset --hard\|stash\|clean -\|--force[^-]" App Packages/GitBridgeCore/Sources/GitBridgeWorkflow` | 0 处命中 |

## 1.5.0 功能对照

原界面的每项功能在新界面的位置和验证方式（对应原型「功能对照」页）。「UI」指 `UITests/` 中的用例，「Core」指 `Packages/GitBridgeCore/Tests` 中的真实仓库回归；「手动」项没有自动化覆盖。

| 原功能 | 新位置 | 验证 |
|---|---|---|
| 新建 / 编辑项目，勾选仓库，可建空项目 | 侧栏项目右键「编辑项目…」、主界面 ⋯ 菜单、首次使用页「新建项目」 | UI `SendUITests.testFirstUseCreatesProjectPeerSettingsAndFirstSend`、`LibraryUITests.testSidebarProjectEditMoveAndRemoveGroupKeepsTargets` |
| 添加 Git 文件夹（多选、拖入、⇧⌘O） | ⋯ › 添加仓库…；拖进窗口；快捷键保留 | Core `WorkflowLibraryTests`；拖入为手动 |
| 移到项目 / 未分组，移除项目分组 | 仓库行右键「移到项目」；侧栏项目右键「移除项目分组…」 | UI `LibraryUITests.testSidebarProjectEditMoveAndRemoveGroupKeepsTargets` |
| 重新定位、移除管理记录 | 仓库行右键、仓库详情 ⋯ 菜单 | Core 重新定位 / 移除回归；界面入口手动 |
| 侧栏筛选 | 侧栏搜索框 | 手动 |
| 批量勾选与范围 | 以项目为批，取回 / 交出只包含有内容的仓库，确认页可「本次跳过」 | UI `SendUITests.testDirtyRepositoryBlocksSendAndSkipContinues` |
| 工作区状态、锁、能力限制 | 主界面「本机」列；仓库详情「工作区」 | UI `LibraryUITests.testOverviewShowsIncomingOutgoingAndRechecks`；Core inspector 回归 |
| 有效 Author / Committer 及来源 | 仓库详情「作者身份」 | Core inspector 回归；界面手动 |
| 源 remote 的配置值与生效值 | 仓库详情「源仓库远端」 | UI `RepositoryDetailUITests.testDetailEditsLocalIdentityAndSourceRemoteInTwoSteps` |
| 独立修改源 remote（先看计划） | 仓库详情「源仓库远端 › 修改…」，两步确认 | 同上（预览阶段核对源配置未变） |
| 历史身份统计、扫描完整历史 | 仓库详情「历史中的身份」 | UI `RepositoryDetailUITests.testLargeHistoryScanShowsProgressAndCancels`（24,001 个提交，取消后源与远端不变） |
| Git 目录详情、打开目录、刷新 | 仓库详情顶部按钮与「技术详情」 | 手动 |
| 本机默认身份 | 仓库详情「作者身份 › 本机默认身份」；交接设置「取回时还原为」默认取它 | UI `RepositoryDetailUITests.testDetailEditsLocalIdentityAndSourceRemoteInTwoSteps`（导入规则跟随、导出规则不变） |
| 目标 URL、从源 remote 填入、本地 bare | 交接设置地址列（模板生成，可单独改，菜单保留两项） | UI `SendUITests.testFirstUseCreatesProjectPeerSettingsAndFirstSend` |
| 勾选分支、远端分支改名 | 交接设置「分支」列 → 高级面板 | Core 交接设置落地回归 |
| 导出身份：统一 / 保留 / 精确映射，批量填充后逐项改 | 电脑档案作者（统一）；高级面板映射表 | UI `HandoffSetupUITests.testHandoffSettingsOverrideShowsMigrationNotice`；Core 映射回归 |
| Committer 跟随 Author | 交接设置、电脑档案「提交者同作者」 | Core 电脑档案回归 |
| 导入身份策略 | 交接设置「取回时还原为」；取回卡片「作者还原 · 修改」 | UI `ReceiveUITests.testReceiveFastForwardNewBranchAndMergeRestoresAuthor`；Core 还原规则回归 |
| Co-Author 导出 / 导入规则 | 高级面板「协作者署名」 | Core Co-Author 回归 |
| 批量规则、URL 模板 | 电脑档案 + 交接设置默认值 | UI `HandoffSetupUITests.testPeerPageEditAppliesToFollowingScopesOnlyWhenChecked` |
| 身份预设 | 设置 › 身份预设 | 手动 |
| 多个目标 | 侧栏「另一台电脑」可加多台；主界面「交接对象」切换 | Core 多电脑绑定回归 |
| SSH profile、指纹、覆盖项 | 电脑档案「SSH」；高级面板单独 key | Core SSH profile 回归 |
| 公钥 / agent 候选 | 电脑档案 SSH 候选 | Core SSH 回归 |
| 只读认证 / ref 检查 | 交接设置「检查连接」 | Core 状态检查回归（源仓库指纹不变） |
| 新主机指纹信任 | 检查连接或首次推送时的「信任」确认 | Core known_hosts 回归；真实 SSH 服务器为外部条件 |
| 整批预检 | 交给 B「需要先处理」，可「本次跳过」 | UI `SendUITests.testDirtyRepositoryBlocksSendAndSkipContinues` |
| 推送预览（地址、分支、认证、提交数、身份对照、签名移除） | 交给 B 每个仓库一张卡片 | UI `SendUITests.testFirstUseCreatesProjectPeerSettingsAndFirstSend` |
| 新建发布 | 卡片「首次推送」 | 同上 |
| 远端领先时先拉回 | 卡片「先从 B 取回」 | Core 批量交出结构化失败回归 |
| 覆盖远端历史（逐分支 lease、旧远端备份） | 卡片「覆盖远端历史…」与单独确认面板 | UI `SendUITests.testOverrideRemoteHistoryNeedsPerBranchConfirmation` |
| 重新生成计划 | 确认页「重新检查」 | UI `SendUITests.testDirtyRepositoryBlocksSendAndSkipContinues` |
| 实时进度、取消、远端复核、结果待核验 | 推送进度面板；不确定结果进入任务与恢复 | UI `RecoveryUITests.testInterruptedPushVerifiedFromTaskCenter` |
| 历史替换后的刷新命令与复制 | 推送完成面板（只在覆盖过历史时） | UI `SendUITests.testOverrideRemoteHistoryNeedsPerBranchConfirmation` |
| 逐分支拉回分析 | 一次「从 B 取回」覆盖项目全部仓库与分支 | UI `ReceiveUITests.testReceiveFastForwardNewBranchAndMergeRestoresAuthor` |
| 远端新分支 | 取回确认页的新分支卡片，可改名或忽略 | 同上；Core 忽略分支回归 |
| 新增提交、文件变化、身份还原预览 | 取回卡片 | 同上 |
| 结论：无变化 / 已包含 / 快进 / 合并 / 冲突 | 卡片状态标签；无内容的仓库收成一行 | 同上 |
| 合并提交使用的本机身份 | 合并后的提交作者为本机身份 | 同上（核对 HEAD 与 `HEAD^2` 作者） |
| 冲突：隔离副本、人工解决 | 卡片「打开隔离副本」「我已解决」 | UI `ReceiveUITests.testReceiveConflictResolvedInIsolatedCopy` |
| 查看 diff | 卡片「查看差异」打开独立窗口 | 手动 |
| 修改导入身份后重新分析，过期结果不能应用 | 卡片「作者还原 · 修改」，保存后只重新检查该仓库 | Core 批量取回回归；界面手动 |
| 备份并 ff-only 应用 | 确认页「合入本机」 | UI `ReceiveUITests` 两条 |
| 未检出的分支 | 直接用带旧值的 `update-ref` 更新，不碰工作区 | Core 未检出分支合入回归 |
| 任务列表 | 侧栏「任务与恢复」，可按「需要处理」筛选 | UI `RecoveryUITests.testInterruptedPushVerifiedFromTaskCenter` |
| 核验待核验推送、中断的合入 | 任务详情「重新核验」「核验当前状态」 | 同上（推送）；Core 中断合入核验回归 |
| 重新打开计划、日志、实时事件 | 任务详情按钮；底部「实时事件」 | 手动 |
| 进度、取消、待核验数量提醒 | 各确认面板进度；侧栏徽标与主界面提示条 | UI `RecoveryUITests.testInterruptedPushVerifiedFromTaskCenter`、`RepositoryDetailUITests.testLargeHistoryScanShowsProgressAndCancels` |
| 选择 Git、Git / OpenSSH 信息、状态目录 | 设置 › 通用 | 手动 |
| 完整备份、校验并恢复到新目录 | 设置 › 备份与恢复 | UI `SettingsUITests.testSettingsBackupAndRestoreToNewDirectory` |
| 空间统计、保留、自动清理、固定、清理预览、压缩 | 设置 › 空间 | Core 空间管理回归；界面手动 |
| 首次启动欢迎页、Git 检测 | 首次使用页 | UI `SendUITests.testFirstUseCreatesProjectPeerSettingsAndFirstSend` |
| 菜单与快捷键，退出前取消 | 保留（⇧⌘O、⌘R、⌘,） | 手动 |
| 错误弹窗里的「跳过待处理工作区」 | 确认页「本次跳过」 | UI `SendUITests.testDirtyRepositoryBlocksSendAndSkipContinues` |
| 旧版本发布目标（新增） | 首次启动「归类旧的发布目标」 | UI `RecoveryUITests.testLegacyGroupsClassifiedOnFirstLaunch` |

## 1.4.2 及以前

### 阶段结果

| 阶段 | 已实现行为 |
|---|---|
| M0 | Swift Core、binary GitRunner、process group 取消/超时、SQLite migration/transaction、对象改写与准确 anchor |
| M1 | 多目录/worktree、NUL status、整批拦截、有效身份/URL、历史聚合、独立/批量规则、parent/签名策略 |
| M2 | 自动/固定 SSH、公钥/agent、helper/askpass、HTTPS Keychain 接口、URL 模板、lease、Push/ref/checkpoint |
| M3 | 新增恢复、observed map、round-trip OID、双目标隔离、当前导入身份与确认基线继承、rewrite 阻断 |
| M4 | FF/三方 staging、隔离冲突/人工解决、复核、bundle/index/refs、ff-only 应用、I/O 失败/中断核验 |
| M5 | SwiftUI 配置/计划/任务/恢复、进程锁、重启恢复、备份/清理、arm64 Debug/Release 与打包 |

正式账号认证、正式签名和最低系统实机验证需要外部条件，见本页末尾。

### 1.4.2 自动化证据

**94 个 Core tests、12 个 Release 桌面回归用例全量通过；CLI 六组完整双向流程通过。** 本轮文件保存在 `build/PerformanceOptimization-1.4.2/`：Core 全量 `core-final.log`，Release 桌面全量 `ui-full.log` / `UIFull.xcresult`，CLI `cli-acceptance.json`。逐用例结果和 SHA256 见 [`evidence/verification.json`](evidence/verification.json)。

新增 4 条 Core 回归验证：同一 HEAD 缓存后仍阻断 dirty、MERGE_HEAD 和配置变化；HEAD 改变后检测已从当前树移除的历史 LFS pointer；复用 10 个真实映射提交只执行 2 次 cat-file，保持 HEAD/身份预览并拒绝错误 parents；任务 revision 仅写入后变化，重启后仍能读出持久任务。

新增 Release UI 用例创建 24,001 个真实提交，启动后推进临时 source 使缓存失效；扫描期间显示阶段和用时，3 秒内切换任务页，取消后 10 秒内恢复就绪。源 HEAD、index、配置和文件，以及本地 bare remote 保持。它与原有 11 项桌面流程在同一次最终全量运行中通过。

首轮 Core 全量 94 条中有 1 条失败：replace / merge driver 已阻断仓库时，当前树的 filter 提示被重复扫描优化漏掉。补回仅在跳过全历史时执行的当前树检查，定向和最终全量均通过；初次 `core-full.log` 与 `core-regression-retry.log` 保留。定向 UI 初次因 XCTest 环境拒绝执行临时包装脚本失败（`UIFocused.xcresult`、`UIFocusedRetry.xcresult`）；改用真实大历史后，首次误用空 Table 的 Accessibility 类型（`UIRealHistory.xcresult`），修正为检查任务页标题。`UIRealHistoryRetry.xcresult` 和最终 `UIFull.xcresult` 全部通过。调试失败记录未作为通过证据。

同一组三个临时仓库的三次配对测量：两轮检查中位数 2.910 → 1.519 秒，完全复用 710 个提交的导出中位数 14.389 → 0.360 秒。实际 Git 调用分别 298 → 164、1,436 → 23；跟踪与计时分开。方法、分项、范围和截图见 [`PERFORMANCE.md`](PERFORMANCE.md)。

1.4.2 / build 9 已更新到 `/Applications/Git Identity Bridge.app`；三个 executable 的 SHA256 与交付 bundle 一致，arm64、minOS 14.0 和 deep/strict ad-hoc 签名通过。安装时旧版未运行，旧 App 与 dist 保存在 `PreviousRelease/`。额外 native UI 检查因 Computer Use 未获准访问 Git Identity Bridge 而不可用；Release UI 行为以临时环境的 12 项全量测试为证据。

安装前后只读核对三个业务源的 HEAD、全部 refs、status、index、local config、文件列表和 5,668 个工作文件/符号链接摘要，应用对象库、备份与 staging 的 1,717 个文件摘要全部保持。9 张业务表原有行保持，包括 2,487 条 map、17 个 epoch 和 4 个 checkpoint；schema 2，integrity 为 `ok`。私有比较与 SQLite 排查快照保存在本轮 build 目录，未纳入源码 ZIP；SQLite 排查快照不能代替完整状态备份。

源码 ZIP 已解压到独立临时目录，运行归档中的 `Scripts/package-app.sh Release` 构建成功；核对版本 1.4.2 / build 9、三个 arm64/minOS 14.0 executable、deep/strict 签名和源码目录外的 SSH helper 离线运行。66 个构建输入逐文件与当前源码一致，脚本权限保持，临时构建目录已清理。记录为本轮 `source-archive-verification.json` / `source-rebuild.log`，最终 ZIP 校验见 `dist/SHA256SUMS.txt`。

## 1.4.1 历史验收

以下记录对应 2026-11-11 的 1.4.1 / build 8；机器证据保存在 [`evidence/verification-1.4.1.json`](evidence/verification-1.4.1.json)。

**90 个 Core tests、11 个 Release 桌面回归用例全量通过；CLI 六组完整双向流程通过。** Core 日志为 `build/replacement-core-full.log`；Release 桌面日志为 `build/replacement-ui-full.log`，结果包为 `build/UIHistoryReplacement-1.4.1-2.xcresult`；CLI 日志为 `build/replacement-cli-acceptance.log`。逐用例结果、日志摘要与产物核验见 [`evidence/verification-1.4.1.json`](evidence/verification-1.4.1.json)。

新增 9 条 Core 回归覆盖：同一目标发布并拉回应用后，本机 amend 再显式覆盖；预览和未经批准的执行不切换基线；旧远端 bundle 在另一个新建 bare 中恢复出精确原 ref；旧 map 保留与另一目标身份/基线不变；重启后增量、导入身份恢复、隔离三方合并、应用和 round-trip；远端并发、dirty 整批、源与配置变化、损坏备份拦截；Push 中断后的核验原子启用待确认 epoch；后续用户配置保护；两个独立目标同时覆盖及重启恢复批次；远端分支已删除时使用明确空 expected lease；远端独有文件的删除预览，以及旧 JSON 和批次 fingerprint 兼容。

首次定向 Core 运行 6 条中 5 条通过，1 条测试断言比较了临时路径的 `/var` 与 canonical `/private/var`；改为使用已解析的 `repository.path` 后，9 条新增回归均在最终全量运行通过。初次日志为 `build/replacement-core-targeted.log`，不作为最终通过证据。Release 定向覆盖成功流程先通过 1 条，日志为 `build/replacement-ui-targeted.log`，随后全部 11 条通过；未在最终结果中合并或省略失败用例。

Release 桌面流程直接从原目标的普通发布拦截卡进入“用当前本机历史覆盖远端…”，重新生成预览、核对并逐分支批准、Push 本地 bare remote、复查实际 ref，重启后展示成功记录和其他电脑的命令。另一流程从目标卡直接打开覆盖预览并取消，核对原 target/checkpoint、源和远端保持。该流程不再通过新建目标绕过原目标的连续性检查。

1.4.1 已安装到 `/Applications/Git Identity Bridge.app`，文件名、bundle/display name 保留空格；三个 executable 与交付 bundle 的 SHA256 一致，arm64、minOS 14.0 和 deep/strict ad-hoc 签名通过。重启安装版后，native UI 的“发布目标与 SSH”页面已显示“覆盖远端历史…”按钮；页面留给用户执行，没有点击实际覆盖或 Push。

升级前后 9 张业务表的全部行保持：1 个项目、3 个仓库、4 个目标、13 个 epoch、1,681 条 map、4 个 checkpoint、48 个计划、39 个任务、3 条项目归属；schema 2，integrity 为 `ok`。三个业务源的 HEAD、全部 refs、status、index、local config、文件列表及 5,435 个文件/符号链接摘要保持，其中参考仓库为 1,171 个文件；应用对象库、恢复备份和 staging 的 1,144 个文件摘要保持。旧版 App/dist、SQLite 排查快照和私有比较报告位于 `build/ExplicitReplacement-1.4.0/`，SQLite 排查快照不能代替完整状态备份。

源码 ZIP 在独立临时目录 Release 构建成功，核对 1.4.1/build 8、arm64/minOS、签名和源码目录外 SSH helper 离线执行。最终归档的 65 个构建输入与已独立构建源码逐文件一致。构建日志为 `build/source-rebuild-1.4.1.log`，记录为 `build/source-archive-verification-1.4.1.json`；原始日志不纳入源码包，ZIP SHA256 见 `dist/SHA256SUMS.txt`。

以下截图来自 1.4.1 Release 桌面验收，仅使用临时仓库与本地 bare remote：

![原目标独立覆盖预览、远端提交替换数与文件删除](evidence/publish-current-history-preview.png)

![原目标覆盖成功、重启恢复和其他电脑更新命令](evidence/publish-existing-target-success.png)

## 1.4.0 历史验收

下述记录及截图对应 1.4.0/build 7；该版本机器记录保存在 [`evidence/verification-1.4.0.json`](evidence/verification-1.4.0.json)。

**81 个 Core tests、11 个 Release 桌面回归用例通过；CLI 六组完整双向流程通过。** Core 全量日志为 `build/storage-core-tests-final.log`；补齐迁移备份分项统计后，8 条空间管理回归再次通过，日志为 `build/storage-tests-final-verification.log`。CLI 日志为 `build/storage-acceptance-final.log`。

Release 全量运行 `build/UIStorageAcceptance-1.4.0-2.xcresult` 中原有 9 条及空间管理流程通过，共 10 条；新增命令用例初次误读 macOS 可选择文本的 Accessibility `label`，改为核对实际 `value`，并固定命令框高度以完整展示三行。最终针对两条新增用例重新构建并运行 `build/UIStorageAcceptance-1.4.0-3.xcresult`，日志为 `build/storage-ui-final-verification.log`。逐用例合并结果为 11 条通过；首次调试结果包保留，未当作通过证据。机器记录见 [`evidence/verification-1.4.0.json`](evidence/verification-1.4.0.json)。

8 条新增 Core 回归覆盖：真实连续四次拉回应用后保留最近三份、固定及失败保护；启用自动轮转并重启继续 round-trip；已应用三方 staging 的外部改动阻止清理；固定/符号链接/计划篡改阻断；真实 bundle unlink 后中断并重启核对；双目标旧 epoch、不可达 binary 对象保护、压缩及 format 1/2 备份恢复后再次发布；精确映射对象缺失在压缩写入前停止；实际执行带空格、单引号和 shell 特殊字符 URL 的其他电脑更新命令，并确认 fetch 失败不 reset。

新增 Release 桌面流程从 UI 固定旧备份、预览、取消固定、确认清理、压缩和重启，再核对真实文件、源 refs/index/config、map 与 checkpoint；历史覆盖流程先在临时源真实 amend 历史、停用旧目标、新建独立目标，从 UI 确认 explicit lease 并 Push 本地 bare remote，核验成功卡的实际 URL/分支命令、复制入口和重启恢复，以及旧目标 checkpoint 和源内容保持。

1.4.0 已安装到 `/Applications/Git Identity Bridge.app`，文件名、bundle/display name 保留空格；三个 executable 与交付 bundle 的 SHA256 一致，arm64、minOS 14.0 和 deep/strict ad-hoc 签名通过。原样安装后从源码目录外启动，用 native UI 打开“空间与备份管理”，确认默认保留 3 份、自动清理关闭，现有 7 份备份正常显示，没有启用或执行实际状态的清理/压缩。

升级前后 9 张业务表的全部行内容一致：1 个项目、3 个仓库、4 个目标、13 个 epoch、1,681 条 map、4 个 checkpoint、46 个计划、37 个任务、3 条项目归属；schema 2，integrity 为 `ok`。三个源仓库的 HEAD、全部 refs、status、index、local config、文件列表及 5,435 个文件/符号链接摘要保持，其中参考仓库为 1,171 个文件；应用对象库、恢复备份和 staging 的 1,144 个文件摘要均保持。旧版 App/dist、SQLite 排查快照和私有比较报告在 `build/StorageFeature-1.3.1/`，排查快照不能代替完整状态备份。

源码 ZIP 在独立临时目录 Release 构建成功，核对版本、arm64/minOS、签名及 SSH helper 离线执行，最终归档的 64 个构建输入与已验证源码一致。第一次构建后的输入比较将本机 `.DS_Store` / Python cache 也计入，修正清单过滤后逐文件核验通过；未重复编译或把检查失败隐藏为构建通过。日志为 `build/source-rebuild-1.4.0.log`，结果为 `build/source-archive-verification-1.4.0.json`。

以下截图来自 1.4.0 Release 桌面验收，仅使用临时仓库与本地 bare remote：

![空间清理预览、固定与恢复能力说明](evidence/storage-cleanup-preview.png)

![清理与压缩结果保留记录](evidence/storage-management-result.png)

![历史替换成功与其他电脑更新命令](evidence/publish-replacement-success.png)

## 1.3.1 历史验收

**73 个 Core tests、9 个 Release 桌面回归用例均通过；CLI 六组完整双向流程通过。** 该版本数量、测试名、运行结果与产物校验见 [`evidence/verification-1.3.1.json`](evidence/verification-1.3.1.json)。历史日志为 `build/logs/core-tests-1.3.1.log`、`ui-tests-1.3.1-2.log`、`acceptance-1.3.1.log` 和 `release-build-1.3.1.log`；原始日志不纳入源码包。历史桌面结果包为 `build/UIBaselineAcceptance-1.3.1-2.xcresult`，可用 Xcode 打开。首次桌面 runner 在进入用例前发生 automation mode 初始化超时；使用已构建的 Release 重试后9项全部通过，初次环境日志另保存在 `build/logs/ui-tests-1.3.1.log`。

1.3.1 新增两个 Core 回归，先在旧实现中复现 Git 128，再验证本机与远端历史变化分别给出明确说明。场景包含拉回并应用新增提交后，将源路径替换为旧历史的新克隆、创建移除协作者的新 epoch，原 canonical 基线只保存在应用对象库；本机不连续即使目标不可访问也先给出恢复说明，canonical 缓存丢失则要求完整备份。另验证新 epoch 下远端孤立重写不因缺少旧发布 OID 而误报 Git 128。源 fingerprint、远端 ref、旧映射与 checkpoint 保持；正常 Co-Author迁移、丢失发布对象库、增量、双目标和双向流程回归均通过。

新增 Release 桌面用例 `testNewEpochAfterSourceReplacementShowsRecoveryGuidanceAndDisablesPush` 完成真实本地发布、协作者新增、拉回应用、替换源克隆，再从 UI 生成新 epoch 的失败预览。页面显示恢复说明，Push 禁用，源 refs/index/config、远端 ref、checkpoint 和旧 map 保留。原有8条桌面流程在同一次 Release 运行中全部通过。

1.3.1 / build 6 已安装到 `/Applications/Git Identity Bridge.app`，三个 executable 与交付 Release bundle 的 SHA256 一致，arm64/minOS 14.0 和 deep/strict ad-hoc 签名核验通过。实际失败目标的页面重新生成隔离预览后显示本机历史变化与恢复说明，Push 禁用，未执行认证、远端 Git 访问或源应用。旧 App、升级前 SQLite 排查快照和比较报告保存在 `build/PublishBaselineIssue-1.3.0/`。

升级后既有全部数据库行内容保持：1 个项目、3 个仓库、4 个目标、13 个 epoch、1,681 条 map、4 个 checkpoint、44 个原计划、35 个原任务及3条项目归属；实际失败预览只新增1个诊断任务和1个批量计划。schema 2，integrity 为 `ok`。三个业务源仓库的 HEAD、全部 refs、status、index、local config、文件列表与5,435 个文件/符号链接摘要全部保持，其中参考仓库的1,171 个文件全部保持。原始私有比较报告不纳入源码包；完整状态备份步骤见 [RECOVERY.md](RECOVERY.md)。

1.3.1源码 ZIP 已解压到新建临时目录，以归档中的 `Scripts/package-app.sh Release` 独立构建通过，核验版本1.3.1/build 6、三个 executable 的arm64/minOS 14.0、deep/strict 签名及 SSH helper 的离线运行。脚本权限保持，临时构建目录已清理；最终归档的58个构建输入与已验证源码逐文件一致。记录为 `build/source-archive-verification-1.3.1.json`、`build/logs/source-rebuild-1.3.1.log`；最终 ZIP SHA256 见 `dist/SHA256SUMS.txt`。

![源历史变化的恢复说明及禁用的 Push](evidence/publish-baseline-recovery.png)

下方1.3.0及更早版本记录和截图保留为历史证据；当前测试结果以上方1.3.1日志为准，旧机器记录见 [`evidence/verification-1.3.0.json`](evidence/verification-1.3.0.json)。

1.3.0 新增 11 项 Co-Author Core 回归：参考大小写格式、多协作者/重复行、只改姓名或邮箱、非 UTF-8 正文及 CRLF/continuation/其他 trailer 保持，Co-Author 单独改写导致签名移除，完整分支历史计数，双目标移除/映射隔离，FF 与 observed OID round-trip，导入规则修改后重建 pending 节点/旧预演拦截/已应用节点保留，完整备份及重启，导出与导入同时修改时保留已确认的 Co-Author 发布基线，explicit lease 历史迁移，三方合并应用及 Co-Author 移除导致多对一时阻断，均通过。

新增桌面流程实际完成协作者批量姓名填充、单行姓名/邮箱覆盖、发布预览及 Push，再移除已发布署名并明确确认 lease 迁移；导入流程从本机没有的远端协作者生成候选，批量只填邮箱，逐项改姓名，重新分析、重启、应用，再对下一次新增署名执行移除并应用。源配置保持，未应用前源 HEAD/index/文件保持，已同步节点保留。原有 6 条桌面回归在新版复跑通过。Release 版本另实际执行发布/移除流程。结果包分别为 `build/UICoAuthorReleaseAcceptance-1.3.0-5.xcresult`、`build/UICoAuthorImportAcceptance-1.3.0-3.xcresult`、`build/UIExistingAcceptance-1.3.0-4.xcresult`；可用 Xcode 打开。

1.3.0 / build 5 已安装到 `/Applications/Git Identity Bridge.app`，三个 executable 与交付 Release bundle 的 SHA256 一致，均为 arm64、minOS 14.0，deep/strict ad-hoc 签名核验通过；内嵌 SSH helper 在源码目录外通过 `-G` 执行，只使用 `/dev/null` 配置，不连接网络。实际页面识别参考仓库中的 Opus Co-Author，共 2 个提交；查看映射候选后取消弹窗，未保存用户规则。

安装前后 SQLite 全部 9 张业务表的行数与逐行内容摘要完全一致：1 个项目、3 个仓库、4 个目标、12 个 epoch、1,681 条 map、4 个 checkpoint、42 个计划、33 个任务及3 条项目归属；schema 2，integrity 为 `ok`。参考仓库的 HEAD、全部 refs、status、index、local config、文件列表及1,171 个文件/符号链接摘要全部保持。升级前 App、SQLite 排查快照和只读比较报告保存在 `build/CoAuthorFeature-1.2.1/`，不纳入源码包；该 SQLite 快照不代替完整状态备份，恢复方法见 [RECOVERY.md](RECOVERY.md)。

1.3.0 源码 ZIP 解压到新建临时目录，使用归档中的 `Scripts/package-app.sh Release` 独立构建通过，核验版本1.3.0/build 5、三个 executable 的 arm64/minOS 14.0、deep/strict 签名，以及内嵌 SSH helper 的离线执行。脚本权限在解压后保持，临时构建目录已清理。记录为 `build/source-archive-verification-1.3.0.json`、`build/logs/source-rebuild-1.3.0.log`；最终归档的 App/Core/UI/tests/scripts/project 构建输入与已验证的源码内容逐文件一致，ZIP SHA256 见 `dist/SHA256SUMS.txt`。

以下前三张截图来自 1.3.0 Release 桌面验收，导入截图来自 1.3.0 Debug 桌面验收，均使用新建临时仓库与本地 bare remote。

![Co-Author 发布映射与独立导入移除](evidence/coauthor-editor.png)

![Co-Author 姓名与邮箱的实际发布预览](evidence/coauthor-publish-preview.png)

![移除已有发布署名的迁移确认](evidence/coauthor-removal-migration.png)

![远端新增协作者与实际导入恢复](evidence/coauthor-import-preview.png)

以下记录为 1.1.0–1.2.1 历史验收及1.2.0 演示截图；对应的旧版本机器记录保存在 [`evidence/verification-1.2.1.json`](evidence/verification-1.2.1.json)。本版复跑结果以上方 1.3.0 日志和结果包为准。

1.2.1 新增 8 项 Core 回归：编辑导入规则后重建未应用的多个节点，保留原 tree/message/时间和原 parent；已应用节点保持原 canonical 身份；指定映射、未命中保留与完整备份重启；导入单独变更后增量发布和 observed OID 复用；导入/导出同时变更时使用当前导入规则，远端导出迁移仍要求明确 lease；旧规则预演拒绝应用；9 份历史预演只显示两个目标各自最新的 main，map/checkpoint 不串用；无变化核验与双方新增后的三方 merge、再次正常发布均通过。

新的桌面回归完成首次发布、协作者新增、连续四次分析、导入 Author/Committer 分别编辑、旧预演禁用、重新分析、数据库与真实身份对照、重启恢复及确认应用。最终 source commit 两种身份均等于修改后的设置，parent 精确接回原历史，源配置与远端 ref 保持；预演期间 source HEAD/index/文件保持。编辑和重新分析入口移至卡片顶部，长页面中的应用入口通过内容滚动验证可达。

- Core：`swift test --package-path Packages/GitBridgeCore`。
- CLI：`GitBridgeAcceptance --verify`，双目标、三方应用、FF round-trip、冲突与备份。
- UI：`GitBridgeUITests`，通过 UI 发布、协作者真实提交/push、拉回/预览/应用，检查 source 文件和配置；另验 dirty 拦截。
- 发布物：主 executable/helper 的 arm64/minOS、签名、独立启动与 ZIP SHA256。

1.1.0 新增验证：多个源分支发布到同一 bare remote，仅更新勾选 refs；分支新增可独立拉回/应用并保留其他分支 checkpoint；完整历史扫描覆盖其他分支作者且共同提交只计一次；批量配置校验/SQLite 失败整体回滚；旧 target JSON/fingerprint 兼容；UI 勾选全部后取消一个分支、批量姓名邮箱填充后覆盖单个作者、仅填邮箱保持逐行姓名、从目标页首次 Push，以及已有目标增加分支后基线/重启保留。

1.2.0 新增验证：两个仓库的项目归属/移动/改名/隐藏重加/折叠重启/备份恢复；非法项目和 SQLite 写入失败整体回滚；schema 1→2 保留既有 target/epoch/map/checkpoint。真实 Author 与 Committer 分开恢复并核对旧节点的实际 canonical 身份，重复分析保持同一预览；新增/修改/删除/重命名和换行路径采用严格 NUL 解析，截断拒绝，旧计划可解码。桌面验证从统一编辑入口移动仓库与重启恢复，空占位相对内容区域居中，发布/拉回/应用默认隐藏完整 OID；预览后的真实应用正确恢复两种身份、接回原 parent，并保留源 remote/identity 与真实 bare remote ref。

1.2.0 Release `.app` 原样复制到新建临时目录后直接运行，不修改 plist 或重新签名，也不依赖源码路径。通过 UI 向两个本地 bare remote 发布四个分支（A：main、feature/平板、release；B：main），全部核验 OID 与计划一致，并保存四个独立 epoch/checkpoint。A 的指定映射保留单行姓名覆盖，B 使用另一套统一身份；每个发布 tree 等于对应 source 分支。项目下的两个 source 全部 refs、index、工作文件、remote 与 identity 配置摘要均与操作前一致。

随后在临时协作者副本向 A 的 main 增加一个提交，分别产生新增、修改、删除和重命名文件；本机增加一个独立提交。Release UI 展示双方各一个新增提交、真实文件变化，以及 Author/Committer 各自恢复前后的姓名邮箱，在隔离 staging 得到三方候选。确认应用后核验两个 parent、恢复提交接回原 canonical parent、两侧文件及源配置；恢复 bundle 和应用前 index 备份均通过核验。B 与 A 的其他两个分支的 checkpoint 和远端 ref 保持不变。再次只发布 A 的 main，预览为“正常增量”，复用四个已知节点、创建两个新节点；真实发布 parent 保留协作者原远端 OID，tree 与本机一致，Push 不改变 source 快照。App 重启后项目、归属、target、epoch、map 和四个 checkpoint 的内容完全一致。

三个 executable 均为 arm64、Mach-O minOS 14.0，`codesign --verify --deep --strict` 通过，使用 ad-hoc 签名；内嵌 SSH helper 可独立执行且不连接网络。安装到 `/Applications/Git Identity Bridge.app` 后，文件名、bundle 名称、macOS 注册名称、窗口和菜单均保留空格；旧仓库、target、epoch、map、checkpoint 保留，schema 2 的 SQLite integrity 为 `ok`。实际业务工作区的全部 refs、index、local config 和 1148 个 tracked 文件摘要与升级前一致，正式远端没有执行 Push。旧版 App 与升级前 SQLite 元数据快照保存在 `build/`，不纳入源码包；完整状态备份方式见 `RECOVERY.md`。

1.2.1 原样更新 `/Applications/Git Identity Bridge.app`，文件名、窗口和菜单保留空格。旧版 App 备份位于 `build/PreviousApplication-1.2.0.app`，升级前 SQLite 排查快照位于 `build/ImportRuleIssue-1.2.0/before-state.sqlite`。实际页面只读重新分析后，四份旧预演及全部目标配置、8 个 epoch、715 条原映射与4 个 checkpoint 完整保留；当前导入版本增加确认祖先和新节点映射，checkpoint 在未应用前保持原值。页面只显示最新一个目标分支，真实恢复对象的 Author/Committer 与已保存规则一致，parent 精确接回原 canonical anchor。三个实际 source 的 HEAD、全部 refs、status、index、local config 与 5,253 个 tracked 文件摘要均保持。没有对实际 source 应用，也没有对正式远端 Push。

源码 ZIP 的 SHA256 见 `dist/SHA256SUMS.txt`；1.2.1 独立临时目录构建记录保存在 `build/source-archive-verification-1.2.1.json` 与 `build/logs/source-rebuild-1.2.1.log`，构建方法见 `BUILD.md`。

以下截图记录 1.2.0 Release App 的完整双向流程，仅显示新建的演示仓库与本地目标；1.2.1 导入规则修复的实际操作另保存在上述 XCTest 结果包：

![项目与仓库层级，以及居中的拉回占位](evidence/project-sidebar.jpg)

![分支勾选与历史身份映射表](evidence/branch-identity-editor.jpg)

![导入身份候选与批量填充](evidence/import-identity-editor.jpg)

![发布 URL、分支与姓名邮箱的图形预览](evidence/publish-visual-preview.jpg)

![目标内多个分支与独立同步依据](evidence/release-targets.jpg)

![四个分支的 Push 核验结果与真实 Git 日志](evidence/release-tasks.jpg)

![远端新增内容与三方合并候选](evidence/sync-visual-preview.jpg)

![真实 Author 与 Committer 的导入恢复对照](evidence/import-identity-preview.jpg)

![应用文件变化、本机合并身份与恢复信息说明](evidence/apply-files-preview.jpg)

![发布、拉回、应用和再次增量发布的核验结果](evidence/round-trip-tasks.jpg)

## 核心验收矩阵

| 设计编号 | 测试证据 |
|---|---|
| T01 | `testDirtySelectedWorkspaceBlocksEntireBatchIncludingUntargetedRepo`、UI dirty |
| T02 | `testPublishRestoreFastForwardAndRoundTripReuse`、binary parent/签名 |
| T03 | `testTwoTargetsIndependentPartialSuccessAndRestart`、跨 target checkpoint |
| T04 | `testIncrementalPublishReusesExistingMapping` |
| T05 | `testPublishRestoreFastForwardAndRoundTripReuse`、完整 UI |
| T06 | `testBothSidesDifferentFilesMergeAndPreserveRemoteOID`、CLI merge/apply |
| T07 | `testConflictsStayIsolatedThenManualResolutionCanApply`、CLI conflicts |
| T08 | 三方 merge 保留远端 OID、FF round-trip |
| T09 | `testRemoteMovesAfterPublishPlanDoesNotOverwrite` |
| T10 | `testLocalAndRemoteRewriteDetectedWithRealObjects` |
| T11 | `testTwoTargetsIndependentPartialSuccessAndRestart` |
| T12 | `testCancelAfterServerAcceptedRefStillVerifiesSuccess`、中断 Push 重启 |
| T13 | 双目标重启、backup/restore、中断 apply 核验 |
| T14 | 新 epoch/lease、`testRuleMigrationMustImportNewRemoteUsingOldEpochFirst` |
| T15 | `testDuplicateDestinationDetectedBeforeAnyPush` |
| T16 | non-UTF8 message、中文/空格/换行/rename、真实 parents；NUL commit 明确拒绝 |
| T17 | `testShellCharactersArePassedAsDataAndNormalSpacesAccepted` |
| T18 | fixed profile 单 key/alias port；实际服务器选择待联调 |
| T19 | 日志/SQLite/Authorization 脱敏；askpass/Keychain 账号待联调 |
| T20 | `testDirtyOrAdvancedSourceInvalidatesApply` |
| T21 | binary parent 顺序/签名、真实三方 merge |
| T22 | shallow/LFS/replace/driver、历史已删除 LFS 检测 |
| T23 | 多 fetch/push URL 独立计划、source hooks 禁用 |
| T24 | collision、丢失对象、跨目标 epoch/checkpoint、备份新增文件/symlink 拒绝 |

补充恢复：真实文件系统备份错误保持 source fingerprint 不变；只读工作区目录触发 checkout 写入失败，保留 old HEAD、bundle 和旧 checkpoint。另验证只伪造 Git version、输出被截断均不能作为完整有效结果继续处理。

## 实现边界

重写作用于 commit identity、独立 Co-Author trailer 规则和必要 parents，保留时间/timezone、tree 与 parent 顺序。message 仅替换或移除该 trailer，其余字节保持。NUL commit 不符合 Git fsck，拒绝；合法 non-UTF8 保留字节。改变对象时移除失效 gpgsig/gpgsig-sha256/mergetag，源对象保留。

V1 阻断 LFS、gitlink、partial/shallow、replace/graft、未验证 filter/driver/attributes/sparse checkout。Tags/notes 不自动发布，其他 trailers/源码/`.mailmap` 不随 identity 改写。大历史后台处理，UI 展示聚合和有限示例；单对象小于 120 MiB，单次 stdout/stderr 各 128 MiB 缓冲，超限明确停止。

## 外部条件

| 项目 | 当前证据与条件 |
|---|---|
| 正式 SSH/HTTPS 权限 | profile/helper 已实现，离线 tests 通过；需账号/目标，实际 ref/接受指纹核验 |
| 加密 key、Keychain、agent-only、硬件 | 公钥/agent/askpass 已实现；需对应凭证或硬件实测 |
| Branch protection、服务器拒绝/断网 | 本地 bare/hook/取消/并发回归；需真实服务端与网络 |
| macOS 14 runtime | deployment target/Mach-O minOS 14.0；本次实机/UITests 为 15.7.1 |
| Git 2.39 最低版本 | 启动有命令能力检测；本次实际 Git 2.50.1，2.39 未实机验证 |
| Developer ID/notarization | 当前 ad-hoc 本地可运行；需证书和 Apple 账号 |

未以离线测试或版本声明冒充这些项目正式通过。
