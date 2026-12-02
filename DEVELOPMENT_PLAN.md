# Git Identity Bridge：开发与验收计划

日期：2026-11-08  
技术：Swift 6 + SwiftUI + Git/OpenSSH CLI + SQLite3  
交付：macOS 14.0+ arm64 `.app`

## 1. 开发原则

先用真实临时仓库证明映射与双向合并，再构建完整 UI。每一阶段都产生可运行结果和对应验收记录。所有自动验证使用本地 bare remote；真正的账号/SSH 联调在用户选定目标后进行。

方案阶段的六项离线验证作为实现用例起点，已由 Swift Core 与完整双向流程重新验证。当前 M0→M5 的实现与验收状态见第 7 节及 [`docs/ACCEPTANCE.md`](docs/ACCEPTANCE.md)；外部账号、最低版本实机与正式签名仍单独记录。

## 2. 项目结构

```text
git-identity-bridge/
  GitIdentityBridge.xcodeproj/
  App/
    AppActions.swift
    Components.swift
    DiffWindow.swift
    GitIdentityBridgeApp.swift
    HandoffAdvancedPanel.swift
    HandoffSettingsSheet.swift
    IdentityEditors.swift
    IdentityPresets.swift
    LegacySheet.swift
    OverviewView.swift
    PeerViews.swift
    ProjectSheets.swift
    ReceiveSheet.swift
    RemoteEditSheet.swift
    RepositoryDetailView.swift
    RootView.swift
    SendSheet.swift
    SettingsView.swift
    SidebarView.swift
    TargetDrafts.swift
    TaskCenterView.swift
    WelcomeView.swift
    Resources/
  Packages/GitBridgeCore/
    Package.swift
    Sources/
      GitBridgeCore/
        Models.swift
        BridgeEngine.swift
        GitRunner.swift
        GitInstallation.swift
        GitObjects.swift
        RepositoryInspector.swift
        HistoryCapabilities.swift
        HistoryRewrite.swift
        Persistence.swift
        SSHProfiles.swift
        Publishing.swift
        SyncAnalysis.swift
        ApplyRecovery.swift
        StorageManagement.swift
        StorageCompaction.swift
        PublishingGuidance.swift
        RemoteManagement.swift
        DirectoryLease.swift
        FileSystem.swift
      GitBridgeWorkflow/
        AppState.swift
        HandoffController.swift
        HandoffSettingsForm.swift
        LibraryStore.swift
        Presentation.swift
        ReceiveFlow.swift
        SendFlow.swift
        TaskCenter.swift
      CSQLite/
      CProcessSupport/
      GitBridgeSSH/
      GitBridgeAskpass/
      GitBridgeAcceptance/
    Tests/GitBridgeCoreTests/
  UITests/
  Scripts/
    generate-project.py
    embed-helpers.sh
    make-icon.swift
    build-arm64.sh
    package-app.sh
    archive-source.py
  docs/
    STORAGE.md
    BUILD.md
    USAGE.md
    ACCEPTANCE.md
    RECOVERY.md
    evidence/
  AGENTS.md
  DESIGN.md
  DEVELOPMENT_PLAN.md
  SESSION_START.md
```

业务核心为本地 Swift Package，UI 为 Xcode macOS App target。helper 同为 Swift 可执行目标；正式签名时作为嵌入可执行文件一起签名。

以上为当前实际目录。逻辑职责按下表划分；相关流程使用 `BridgeEngine` 的扩展文件组织，避免建立没有实现的空模块。

## 3. 模块职责

| 模块 | 职责与重要约束 |
|---|---|
| RepositoryInspector | 真实 git dir/common dir、status、refs、effective config、历史身份聚合、能力扫描 |
| GitRunner | 参数数组、受控环境、stdout/stderr 双流、二进制输入、进程组、取消、退出与结果未知 |
| IdentityRuleEngine | Author/Committer 与 Co-Author 独立规则、移除/映射/统一、命中预览、版本与导入身份 |
| HistoryRewriteEngine | 真实对象、拓扑改写、父顺序、时间与 message 字节保留、签名策略 |
| CommitMapStore | 原与发布节点映射、远端观察节点、provenance、歧义检查、按 epoch 持久化 |
| SSHProfileService | 候选身份、有效配置、固定 profile、helper、Keychain/agent、访问诊断 |
| PublishCoordinator | preflight、目标 refs、计划、普通 push / 显式 lease、成功核验、逐目标 checkpoint |
| SyncAnalyzer | 基线连续性、本机/远端变化、已有节点识别、未知 parent/rewrite 状态 |
| MergePlanner | 远端新增身份恢复、隔离 merge、diff/冲突、候选对象 |
| ApplyCoordinator | 二次状态检查、备份、受控导入、ff-only 应用、结果核验 |
| RecoveryStore | app 重启、断线后 ref 核验、映射/对象一致恢复、缓存清理保护 |
| ViewModels | MainActor UI 状态；不承担 Git 算法和数据库事务 |

SQLite 由专门 actor 管理，采用 migration、transaction 和唯一/外键约束。UI 只接收摘要和事件，不持有所有 commit 对象。

## 4. 依赖阶段与验收

### M0：工程、GitRunner 和可执行算法证明

- 创建 App 工程与核心 Package，声明 macOS 14 和 arm64
- GitRunner 可运行 Git、流式读取双流、执行二进制输入、正确取消整个进程组
- SQLite schema、版本迁移、基础 repo/target/epoch/map/checkpoint 事务
- 临时 source + 两个 bare target + 协作者 clone fixture
- 对象改写最小实现和准确 anchor 恢复

完成标准：核心 Package 的真实仓库测试跑通；应用启动并显示任务日志；上述六项验证在 Swift 实现中重现；证明恢复后再次导出不会破坏远端连续性。

### M1：仓库扫描与批量身份配置

- 多目录选择/拖入、去重、路径与 worktree 检测
- status 的 staged/unstaged/untracked/submodule/进行中操作检测
- 有效 remote、fetch/pushurl、identity 来源、历史 Author/Committer/Co-Author 聚合
- 批量规则与独立目标配置、命中预览、epoch 版本管理
- 完整对象改写，含多作者、merge parent 顺序、签名策略、映射歧义识别

完成标准：任一选中目录脏时整批阻断；规则预览与实际改写一致；源文件、index、HEAD、配置与 refs 在扫描/改写后无变化；大历史扫描不会卡 UI。

### M2：SSH profile、目标管理和实时 push

- 本机公钥、agent、有效 SSH 配置展示，候选/绑定/实际接受指纹分开
- 自动 profile 与固定 key profile，隔离配置防止多个 IdentityFile 干扰
- SSH helper、安全 askpass / Keychain 集成，未知主机指纹处理
- HTTPS 已有 credential helper 支持和脱敏
- 目标 URL 与分支映射批量管理；源 remote 更新为独立入口
- 初始发布、普通增量、历史迁移计划与显式 lease
- 真实 push 阶段进度、结果核验、每目标 checkpoint 和部分成功

完成标准：两个本地目标生成不同 identity 历史且代码相同；可以读取 key 并明确显示未验证状态；经专门授权的 SSH 联调中两种身份选取准确；并发改变目标 ref 时旧计划被拒绝；断线不会误报成功。

### M3：拉回、身份恢复和连续性检查

- fetch 到隔离目标对象库，读取新增节点与 unknown parents
- 基于原 map 复用既有 canonical commits，只恢复新增节点
- 导入身份映射与本机默认身份，保持时间/message/tree
- 导入规则修改后重建未应用节点，仅继承已确认映射；导入变更不要求远端历史替换
- I↔R 映射持久化；相同目标再次导出复用既有远端节点
- 各目标独立同步基线，识别本机/远端 rewrite 与配置迁移
- 拉回分析页显示 commits、文件变动、原→新 identity

完成标准：其他电脑克隆目标、提交、推送后，程序准确恢复作者并接回原本机历史；重启后映射仍可用；双目标不同身份不会混用 map；checkpoint 缺失/歧义不能自动猜测。

### M4：隔离 merge 与源工作区应用

- 只读判定 no-op / FF / local-only / diverged / rewritten / blocked
- staging 三方 merge，生成无冲突候选或冲突文件报告
- 应用前复核源 HEAD/branch/status/index/config 的计划约束
- 外部 bundle 与 ref 快照，临时导入 ref，受控 ff-only 应用
- 应用后 HEAD/tree/index/status 核验，checkpoint 与恢复记录
- 外部写入、磁盘失败、取消时保留信息并进入待处理状态

完成标准：双方独立开发能够合并；同内容冲突在 staging 中出现，源目录仍干净；源在计划后新增提交/未提交文件会使应用计划失效；app 不会对源运行有冲突 merge、rebase 或 reset --hard。

### M5：完整桌面交互、恢复与 arm64 打包

- 侧栏多选、分页、全部配置页、任务队列、真实进度与取消
- 同 common dir 串行，多个独立仓库受控并发
- 任务/计划重启恢复，结果未知后的自动只读核验与人工重试入口
- 映射/规则/对象备份恢复，缓存清理只清可安全删除的状态
- Accessibility、中文长路径、深浅色、键盘操作与窗口尺寸
- arm64 Debug/Release `.app` 与打包脚本

完成标准：普通完整仓库上的用户核心流程全部走通；自动化测试通过；UI 和真实 Git 行为一致；安装后可选择 Git，缺少 Git 显示明确解决入口；有实际凭证时可认证推送；发布物和构建方法可复现。

### 后续扩展

Git LFS 对象迁移、复杂 SSH 跳板/证书硬件 key、annotated tags/notes、内置三方冲突编辑器、已验证的自定义 merge driver/filter、捆绑 Git。先有能力检测，扩展完成后再启用，避免对未支持仓库给出完整同步承诺。

## 5. 核心验收矩阵

| 编号 | 场景 | 必须结果 |
|---|---|---|
| T01 | 多仓库，其中一项有未提交文件 | 整批停止；所有源/目标 refs 保持原状 |
| T02 | Author 与 Committer 不同且历史多人 | 发布按规则；源身份与原 commit 保留 |
| T03 | 同一源发布两个不同身份目标 | 两端 SHA 可不同，tree 相同，map 独立 |
| T04 | 第二次发布只有本机追加 | 正常增量，不每次 force rewrite |
| T05 | 远端新增，本机未新增 | 恢复后 fast-forward 接回原锚点 |
| T06 | 双方修改不同文件 | 隔离合并通过，应用后含双方内容 |
| T07 | 双方修改同一内容 | 冲突列在 staging，源保持原状态 |
| T08 | 远端恢复后再 push | 复用远端既有节点，避免重新生成整套历史 |
| T09 | 远端在计划后推进 | 覆盖 lease 拒绝；正常 push 不覆盖新提交 |
| T10 | 远端或本机 rebase/reset | 识别历史变化，停止自动合并 |
| T11 | 一个目标成功，一个目标失败 | 成功者 checkpoint 更新，失败者保留旧值 |
| T12 | 取消/断网时远端已接收 | 显示结果待核验，查询 ref 后恢复状态 |
| T13 | app 重启，只有持久 map 可用 | 正确恢复同步关系 |
| T14 | 身份规则变更 | 导出变更新 epoch 与显式迁移；导入变更重新分析未应用节点，保留已同步历史和旧 map |
| T15 | 两个源会写同一 target ref | 计划阶段发现冲突 |
| T16 | 空格、中文、换行文件名、二进制 message | 参数与对象解析不损坏内容 |
| T17 | 路径/URL 含 shell 特殊字符 | 无命令注入；不靠禁止正常空格解决 |
| T18 | 固定 key 遇到原 SSH 配置多个 key | 仅按 profile 选定身份认证，未静默加入其他 key |
| T19 | 密钥/passphrase/token 和服务器诊断 | 普通日志/SQLite/导出不出现秘密 |
| T20 | 检查后源被 IDE 修改 | 应用停止重新分析，不覆盖外部改动 |
| T21 | merge commit、多父节点、失效签名 | 父顺序/tree 保持；签名按策略处理 |
| T22 | shallow、LFS、replace 或复杂 driver | 扫描显示能力限制，不假装发布完整 |
| T23 | 源 remote 配置编辑 | 只改明确选定项，多 fetch/pushurl 保持语义 |
| T24 | map 多对一/丢失/对象不完整 | 阻断自动恢复并保留排查信息 |

## 6. 构建和交付

核心：`swift test --package-path Packages/GitBridgeCore`。

App：使用 `xcodebuild -project GitIdentityBridge.xcodeproj -scheme GitIdentityBridge -configuration Debug -destination 'platform=macOS,arch=arm64' build`，Release 同理。

构建脚本核对实际可执行文件架构、最低系统版本和 helper 路径；已从源码目录外启动 Release `.app` 并执行内嵌 SSH helper。正式分发在提供 Developer ID 后完成签名/notarization；当前交付使用 ad-hoc 本地签名。

交付包含：源代码、arm64 `.app`、构建/打包脚本、完整测试结果、使用步骤、支持范围、映射备份恢复方法。无真实账号或签名证书的环节明确记录待联调，不以离线测试冒充远端授权或 notarization 成功。

## 7. M0→M5 实现与验收状态

2026-11-08 完成普通完整 Git 工作区上的核心流程与 SwiftUI 桌面交互；2026-12-02 迭代至 1.5.0 / build 10。当前验证为 **195 个 Core tests、14 个 Release 桌面回归用例全量通过**；1.4.2 时另有 CLI 六组双向流程验收通过。验证使用新建临时仓库及本地 bare remote，具体运行记录见验收文档。

1.4.2 根据重复扫描与逐提交 Git 调用的性能诊断优化核心路径：inspector 按 common directory / 精确 HEAD 缓存成功的完整历史能力结果，状态、锁、index 和配置每次复核；目录与 Git 路径查询合批，preflight 去掉展示数据读取。导出和导入按 128 个提交批量读取真实映射对象，保留 tree/parents 和身份预览。UI 将进度合并到独立状态，每 100ms 更新；任务表按写入 revision 重读，阶段、用时、任务导航和 Finder 可在执行中使用。新增 4 条 Core 和 1 条 Release UI 回归，大历史用例使用 24,001 个真实提交，取消后核对源状态与空 bare remote。测量方法和结果见 [`docs/PERFORMANCE.md`](docs/PERFORMANCE.md)。

1.4.1 修复主动改写本机历史后无法进入覆盖确认的流程。目标卡与普通发布失败卡均可预览“用当前本机历史覆盖远端”，不要求停用或重建目标。待确认 epoch 独立于当前基线，展示远端提交替换数及文件变化，保存并校验旧远端 bundle，逐分支批准 explicit lease。远端核验成功后以 transaction 切换目标 epoch/checkpoint；预览、取消、失败保留旧状态，旧 map 与恢复记录持续保留。新增 9 条真实 Git Core 回归，覆盖同目标拉回应用后 amend、远端并发、dirty batch、备份损坏、双目标、空 lease、中断核验与完整双向 round-trip；两条现有 Release UI 流程更新为从原目标直接预览、取消或覆盖成功并重启。使用步骤见 [`docs/PUBLISH_BASELINE.md`](docs/PUBLISH_BASELINE.md)。

1.4.0 增加空间与备份管理：按仓库/目标统计占用，成功应用前 bundle/index 默认按仓库分支保留最近 3 份；自动清理默认关闭，支持固定、清理预览、逐项结果与中断恢复。失败/待核验/未完成和远端迁移备份保留。对象库压缩建立精确保护 refs，保留全部 epoch/map/checkpoint 与不可达对象，核验 commit/tree/parents。完整备份 format 2 记录空目录，兼容恢复旧 format 1。历史替换成功结果提供其他电脑的实际 URL/分支更新命令、覆盖后果与复制按钮，可重启恢复。新增 8 条 Core、2 条 Release UI 回归，使用和恢复见 [`docs/STORAGE.md`](docs/STORAGE.md)、[`docs/PUBLISH_BASELINE.md`](docs/PUBLISH_BASELINE.md)。

1.3.1 修复新 epoch 缺少 checkpoint 对象导致发布预览暴露 `Not a valid commit name`。发布与拉回在持久 canonical 对象库检查本机连续性；远端比较先读取旧 epoch 的精确发布对象。本机历史变化在认证与远端访问之前停止，缺失对象明确指向完整备份恢复，既有 map/checkpoint 保留。新增两个真实 Git Core 回归覆盖拉回应用后替换源克隆、canonical 缓存丢失、远端 rewrite；新增 Release 桌面回归确认恢复说明和 Push 禁用。原有8条桌面流程均在 Release 复跑通过。处理方法见 [`docs/PUBLISH_BASELINE.md`](docs/PUBLISH_BASELINE.md)。

1.3.0 增加 Co-Author 独立发布与拉回规则：默认保留，也可移除全部协作者、统一或精确映射姓名邮箱；完整历史和已分析的远端身份进入候选，批量填充后逐项覆盖。Data parser 支持大小写、多人/重复、continuation、LF/CRLF 和非 UTF-8 正文，只改末尾规范 trailer，其他内容保留。规则纳入 epoch/map/checkpoint 比较，导入变更重建未应用节点，导出变更要求 explicit lease 迁移，复用节点展示真实署名。旧 JSON/fingerprint 和 schema 2 保持兼容。新增 11 个 Core tests、2 条桌面流程，并验证 Release 实际发布/移除；参考仓库仅只读检查。使用与恢复见 [`docs/CO_AUTHOR.md`](docs/CO_AUTHOR.md)。

1.2.1 修复重复分析出现多张同分支卡片，以及修改导入规则后复用旧身份的问题。每个目标分支仅展示最新预演；编辑和重新分析入口位于卡片顶部。新导入 epoch 只继承已确认远端祖先的精确映射，不继承未应用预演的映射；仅修改导入身份仍可正常增量发布。同时修改导入/导出时按旧导出基线和当前导入规则拉回，远端历史替换继续要求独立 lease 迁移。旧预演在 UI 和 Core 均拒绝应用，旧 epoch、map 和 checkpoint 保留。新增真实 Git 回归覆盖身份重建、FF/三方 merge、round-trip、指定映射、无变化核验、双目标隔离、备份及重启；桌面验证四次分析、编辑、重分析、重启和真实应用。

| 阶段 | 状态与证据 |
|---|---|
| M0 | 已实现；binary 对象、双流 GitRunner、进程组取消/超时、SQLite、准确 anchor 与 round-trip 回归通过 |
| M1 | 已实现；多目录/worktree、整批 dirty 拦截、真实 identity/URL、规则预览、parent/签名/歧义回归通过 |
| M2 | 已实现；双目标独立发布、普通增量、显式 lease、实时日志/ref 核验、部分成功 checkpoint、隔离 SSH/askpass；正式账号认证待联调 |
| M3 | 已实现；协作者新增接回 canonical 历史、observed map 复用、当前导入身份与确认基线继承、双目标隔离、重启恢复和 rewrite 拦截通过 |
| M4 | 已实现；FF/三方 merge、冲突隔离/人工解决、源状态复核、bundle/index/ref 备份、ff-only 应用与真实 I/O 失败恢复通过 |
| M5 | 已实现；完整桌面配置/计划/任务/恢复，arm64 Debug/Release、内嵌 helper、源码外独立运行和打包验证通过 |

1.2.0 增加 schema 2 项目与仓库归属、批量移动与折叠状态持久化；发布/拉回/应用保存并展示真实身份和文件变化，OID/epoch/基线默认折叠。新的 Core 回归验证旧数据库与计划兼容、事务回滚、备份恢复、重复分析后的真实身份复用，以及增改删/重命名的严格 NUL 解析。桌面回归验证项目编辑入口、分组移动、重启恢复、占位居中、完整预览和实际 FF 应用。App 外部名称统一为「Git Identity Bridge」。

1.1.0 Release 独立运行时通过 UI 向两个本地目标发布四个分支并复查 OID；每个目标分支的 tree 等于对应 source 分支，两个目标身份不同，四个 epoch/checkpoint 独立保存。source 全部 refs、index、工作文件、remote 和 identity 配置摘要保持。完整测试矩阵、限制与外部条件见 [`docs/ACCEPTANCE.md`](docs/ACCEPTANCE.md)，机器可读证据见 [`docs/evidence/verification.json`](docs/evidence/verification.json)。

1.5.0 / build 10（已实现）：Core 交接层加 App 层重写。Core 新增电脑档案、交接范围默认值与绑定（`plans` 新 kind，schema 仍为 2）、交接设置落地为发布目标组、跟随默认的重新落地、旧目标组归类、只读状态检查、批量取回（整批阻断、单分支失败隔离、固定合入顺序）、批量交出（结构化失败原因、「全部」模式补建目标、停止交接），以及未检出分支的带旧值 `update-ref` 合入。App 按 [`docs/superpowers/specs/2026-12-02-ui-redesign-design.md`](docs/superpowers/specs/2026-12-02-ui-redesign-design.md) 重写：`GitBridgeWorkflow` 模块承载可测试的界面状态（任务槽、资料库、交接流程），视图为侧栏 + 项目总览、交接设置、交给 B / 从 B 取回 sheet、差异窗口、仓库详情、任务与恢复、设置窗口和旧数据归类。验证：195 个 Core tests、14 个 Release UI tests 全部通过，Release 打包通过。

交付路径：`dist/Git Identity Bridge.app`、`dist/GitIdentityBridge-arm64.zip`、`dist/GitIdentityBridge-source.zip`。构建见 [`docs/BUILD.md`](docs/BUILD.md)，map/checkpoint 与备份恢复见 [`docs/RECOVERY.md`](docs/RECOVERY.md)。
