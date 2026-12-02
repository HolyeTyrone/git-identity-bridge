# Git Identity Bridge 1.5.0 界面重写 Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** 按已确认的设计重写 App 层：以「项目 × 另一台电脑」为单位，日常只用「交给 B」「从 B 取回」，原界面全部功能都有位置。

**Architecture:** 新增本地模块 `GitBridgeWorkflow`（同一个 Package，不是第三方依赖），放 `@MainActor @Observable` 的 `TaskCenter`、`LibraryStore`、`HandoffController`、`HandoffSettingsForm`、`ReceiveFlow`、`SendFlow`、`AppState` 和纯函数 `Presentation`；它们只调用 Core public API，用 `GitFixture` 真实仓库测试。`App/` 只剩 SwiftUI / AppKit 视图。Core 只补两个接口。

**Tech Stack:** Swift 6 strict concurrency、SwiftUI + AppKit、Observation、XCTest / XCUITest、GitBridgeCore。

**Spec:** `docs/superpowers/specs/2026-12-02-ui-redesign-design.md`；视觉以同目录原型 v3 为准，原型「功能对照」页是完整性清单。Core 部分已按 `docs/superpowers/plans/2026-12-02-core-handoff-layer.md` 完成。

## Global Constraints

- AGENTS.md 全部规则。尤其：远端写入只来自 UI 中明确的操作，执行前展示目标 URL、分支、身份规则、SSH profile 和影响范围；范围内任一工作区不干净则整批阻断并列出原因；不自动 stash / commit / reset / clean / rebase；源仓库只在「合入本机」「修改源 remote」两个独立功能里写入；替换远端历史 = 迁移计划 + 明确 expected OID 的 lease；私钥、密码、token 不进日志；不加 telemetry。
- 「macOS 14+ arm64，Swift 6，SwiftUI + AppKit，不加第三方依赖。」「SQLite 保持 schema 2。」「已有数据（项目、仓库、发布目标、map、checkpoint、计划、备份）必须原样可用。」
- 「`NavigationSplitView`：侧栏 + 内容，最小 1060×700。」默认 1280×840。
- 视觉（§6.12）：系统语义色、跟随系统强调色；只用 SF Symbols 线性图标，不用彩色字母方块或渐变图块；侧栏一律单行；工具栏和 sheet 只放标题，不加副标题；文字只保留数据和操作，必要说明压缩成一句，长解释放 `.help()`；安全提示统一为「盾牌图标 + 短语」；状态用小号着色胶囊，计数用纯文字。
- 界面里的 B 一律显示为当前交接对象的名称，例如「交给 \(peer.name)」「从 \(peer.name) 取回 · N」。
- 地址模板界面显示 `{仓库名}`，存储为 `{repoName}`。
- 保留：⌘, 设置；⇧⌘O 添加仓库；⌘R 重新检查当前范围；有任务运行时退出先取消再退出。
- 保留数据键：UserDefaults `GitExecutable`、`DataRoot`、`GitIdentityBridge.IdentityPresets.v1`；环境变量 `GIB_DATA_ROOT`、`GIB_GIT_PATH`。设置了 `GIB_DATA_ROOT` 时，恢复备份不写 `DataRoot`，避免测试改动用户偏好。
- 同一时间只有一个写流程（`TaskCenter.perform`）；只读状态检查可以和浏览并行。
- `App/*.swift`、`UITests/*.swift` 保持平铺（生成器只收顶层文件）；增删文件后运行 `python3 Scripts/generate-project.py`。
- UI tests：「Release 构建、真实 Git，重写 `UITests/`，不少于 12 条」。accessibility identifier 用 kebab-case，逐项控件后缀 `-<仓库名>` 或 `-<仓库名>-<短分支名>`。
- 版本 1.5.0 / build 10。

## Review Focus

1. 范围里还没有电脑或没有绑定时点「交给 B」：先进入添加电脑或交接设置，保存后直接进入交给 B，不能报错卡住。→ Task 4 `testStartSendWithoutPeerOrBindingRoutesToSetup`
2. 配置改动后仍沿用旧的检查结果：保存交接设置、电脑档案、本机身份后状态视为过期，打开范围时自动重新检查。→ Task 3 `testCheckStoresStatusCountsAndStaleness`
3. 选中的项目、仓库或电脑被删除或移走：选择回落到仍存在的项，不崩溃、不留空白页。→ Task 4 `testSelectionFallsBackWhenItemDisappears`
4. 仓库名含中文或空格，模板展开出无效地址（https 含空格）：只有这一行显示带仓库名的错误并阻止保存，其他行不受影响。→ Task 3 `testSettingsFormFlagsInvalidURLAndMissingLocalIdentity`
5. 取回确认之后、合入之前源仓库又有新提交：只有这个仓库失败并显示原因，其他仓库照常合入，源仓库不被改动。→ Task 4 `testApplyAfterSourceChangedFailsOnlyThatRepository`

## File Structure

`Packages/GitBridgeCore/Sources/GitBridgeWorkflow/`
- `TaskCenter.swift`：写操作槽位、取消、进度事件缓冲（100ms）、任务列表按 revision 刷新。
- `LibraryStore.swift`：项目、仓库、电脑、目标、checkpoint、状态、未归类目标组的缓存，以及薄的写入封装。
- `Presentation.swift`：状态、结论、方式、失败原因到胶囊文字的纯函数；模板显示转换。
- `HandoffController.swift`：只读状态检查、过期判断、最近交接。
- `HandoffSettingsForm.swift`：交接设置页的数据、校验、保存、检查连接。
- `ReceiveFlow.swift`、`SendFlow.swift`：取回、交出 sheet 的状态机。
- `AppState.swift`：侧栏选择、sheet 路由、每个范围的交接对象、启动流程。

`App/`（全部 SwiftUI / AppKit）
- `GitIdentityBridgeApp.swift`（重写）、`AppActions.swift`（engine 创建、面板、Finder）、`Components.swift`（胶囊、盾牌提示、卡片、进度面板、阻断卡片）
- `RootView.swift`、`SidebarView.swift`、`WelcomeView.swift`、`ProjectSheets.swift`、`OverviewView.swift`
- `PeerViews.swift`、`HandoffSettingsSheet.swift`、`HandoffAdvancedPanel.swift`
- `SendSheet.swift`、`ReceiveSheet.swift`、`DiffWindow.swift`
- `RepositoryDetailView.swift`、`RemoteEditSheet.swift`
- `TaskCenterView.swift`、`SettingsView.swift`、`LegacySheet.swift`
- 保留并迁移：`IdentityPresets.swift`（原 DesignSystem.swift 的 `IdentityPreset` / `IdentityPresetStore`）、`IdentityEditors.swift`（原 Editors.swift 的 `TransformEditor` / `IdentityMappingRow`）、`TargetDrafts.swift`（只留 `IdentityCandidate`、`IdentityMappingDraft`、`TransformDraft`）。
- 删除：`AppModel.swift`、`WorkspaceView.swift`、`PlanViews.swift`、`PresentationViews.swift`、`ProjectViews.swift`、`PublishResultViews.swift`、`TargetViews.swift`、`StorageViews.swift`、`DesignSystem.swift`、`Editors.swift`。

`UITests/`：`UITestSupport.swift`、`LibraryUITests.swift`、`HandoffSetupUITests.swift`、`SendUITests.swift`、`ReceiveUITests.swift`、`RepositoryDetailUITests.swift`、`RecoveryUITests.swift`、`SettingsUITests.swift`；删除 `GitBridgeUITests.swift`。

## Commands

- 模块与 Core：`swift test --package-path Packages/GitBridgeCore --filter <Class>`；全量去掉 `--filter`（约 10 分钟）。
- App 构建：`python3 Scripts/generate-project.py && xcodebuild -project GitIdentityBridge.xcodeproj -scheme GitIdentityBridge -configuration Debug -destination 'platform=macOS,arch=arm64' -derivedDataPath build/DerivedData build`，期望 `** BUILD SUCCEEDED **`。
- 单条 UI test：`xcodebuild -project GitIdentityBridge.xcodeproj -scheme GitIdentityBridge -configuration Release -destination 'platform=macOS,arch=arm64' -derivedDataPath build/DerivedData -parallel-testing-enabled NO -only-testing:GitIdentityBridgeUITests/<Class>/<test> -resultBundlePath build/ui-$(date +%s).xcresult test`，期望 `** TEST SUCCEEDED **`。

---

### Task 1: Core — 只执行勾选的推送、丢弃未执行的推送计划

**Files:**
- Modify: `Packages/GitBridgeCore/Sources/GitBridgeCore/Publishing.swift`
- Test: `Packages/GitBridgeCore/Tests/GitBridgeCoreTests/PublishSelectionTests.swift`

**Interfaces:**
- Produces:
  - `executePublish(_ batch: PublishBatch, approvedMigrations: Set<UUID> = [], only: Set<UUID>? = nil, progress: ProgressSink? = nil) async throws -> [BridgeTask]`。`only` 是 target id，nil = 全部；非 nil 时必须非空，且是 `batch.plans` target id 的子集，否则抛 `BridgeError.invalid("所选分支不在本次推送计划中")`。目标、checkpoint 校验和迁移批准只针对选中的计划；未选中计划的任务保持 `.prepared`，同一批次之后还能再执行。返回值只含执行过的任务。
  - `discardPreparedPublish(taskID: UUID) async throws`：只接受 kind `push` 且 `.prepared` 的任务，否则抛 `BridgeError.invalid("只能丢弃未执行的推送计划")`；把状态改为 `.cancelled`，detail 为 `已丢弃未执行的推送计划`。

- [ ] **Step 1: 写失败测试**（`GitFixture.handedOffProject(extra:)` + `prepareSend`）
  - `testOnlyExecutesSelectedTargetsAndLeavesOthersPrepared`：两个仓库各有一个本机新提交 → `executePublish(publish, only: [t0])` 返回 `[.succeeded]`；仓库 1 在 B 上的 `refs/heads/main` 不变；`store.task(plan1.id).state == .prepared`；再执行 `only: [t1]` 返回 `[.succeeded]`。
  - `testOnlyRejectsEmptyOrForeignSelection`：`only: []`、`only: [UUID()]` 都抛 `BridgeError.invalid`，两个 B 远端都不变。
  - `testUnselectedMigrationNeedsNoApproval`：仓库 0 diverged 并作为 `replacementTargetIDs` 生成迁移计划，仓库 1 普通追加；`only: [t1]`、不批准 → 成功；`only: [t0]`、不批准 → `BridgeError.invalid`。
  - `testDiscardPreparedPublish`：未执行计划丢弃后为 `.cancelled`；对已成功的任务调用抛 `BridgeError.invalid`。
- [ ] **Step 2:** `swift test --package-path Packages/GitBridgeCore --filter PublishSelectionTests`，期望编译失败（`only` 参数不存在）。
- [ ] **Step 3:** 实现：`executePublishLocked` 的校验与执行循环都只遍历选中的计划。
- [ ] **Step 4:** 运行 `--filter "PublishSelectionTests|HandoffSendTests|Publish"`，期望全部通过。
- [ ] **Step 5:** Commit `feat: execute selected publish plans and discard unexecuted ones`。

### Task 2: 模块骨架 — TaskCenter、LibraryStore、Presentation

**Files:**
- Modify: `Packages/GitBridgeCore/Package.swift`：新增 product `.library(name: "GitBridgeWorkflow", targets: ["GitBridgeWorkflow"])`、target `.target(name: "GitBridgeWorkflow", dependencies: ["GitBridgeCore"])`；测试 target 依赖改为 `["GitBridgeCore", "GitBridgeWorkflow"]`。
- Modify: `Scripts/generate-project.py`：App target 同时链接 product `GitBridgeWorkflow`（新增一个 `XCSwiftPackageProductDependency`，加进 `app_frameworks` 和 `packageProductDependencies`）。
- Create: `Sources/GitBridgeWorkflow/TaskCenter.swift`、`LibraryStore.swift`、`Presentation.swift`
- Test: `Tests/GitBridgeCoreTests/WorkflowLibraryTests.swift`（测试类标 `@MainActor`）

**Interfaces:**
- Produces（全部 `public`，类为 `@MainActor @Observable public final class`）：
  - `TaskCenter(engine: BridgeEngine)`；`tasks: [BridgeTask]`（新到旧）；`events: [ProgressEvent]`（最多 2000 条，只保留本次会话）；`activeTitle: String?`；`activeStarted: Date?`；`isBusy: Bool`；`lastError: String?`；`nonisolated var progressSink: ProgressSink`；`@discardableResult func perform(_ title: String, _ operation: @escaping @MainActor () async throws -> Void) async -> Bool`；`cancel()`；`waitForIdle() async`；`refresh() async`；`clearError()`；`needsAttention: [BridgeTask]`（状态为 `.unknown` / `.needsRecovery`）；`latestEvent(repositoryID: UUID) -> ProgressEvent?`。
  - `LibraryStore(engine: BridgeEngine)`；`engine`；`projects`、`repositories`、`peers`（按 `localizedStandardCompare` 排序）；`memberships: [UUID: UUID]`；`targets: [PublishTarget]`；`checkpoints: [UUID: SyncCheckpoint]`；`statuses: [HandoffStatus]`；`unboundGroups: [LegacyTargetGroup]`；`inspections: [UUID: RepositoryInspection]`；`configurationChanged: Date`；`reload() async throws`；`ungrouped() -> [RepositoryRecord]`；`repositories(in: HandoffScope) -> [RepositoryRecord]`；`scope(of: UUID) -> HandoffScope`；`status(_ scope: HandoffScope, peerID: UUID) -> HandoffStatus?`；`record(_ status: HandoffStatus)`；`inspect(_ id: UUID, full: Bool = false, progress: ProgressSink? = nil) async throws`（full=false 时 `historyLimit: 1000`）。
  - 写入封装（都会 `reload()`；改配置的会更新 `configurationChanged`）：`addRepositories(_ urls: [URL], to projectID: UUID?) async throws -> [RepositoryRecord]`、`saveProject(_:repositoryIDs:) async throws -> ProjectRecord`、`move(_ ids: Set<UUID>, to projectID: UUID?) async throws`、`removeProject(_:)`、`removeRepository(_:)`、`relocate(_ id: UUID, to url: URL) async throws`、`saveRepository(_:)`、`savePeer(_ peer: PeerProfile, applyTo scopes: Set<HandoffScope> = []) async throws -> HandoffSaveResult?`、`deletePeer(_:)`、`saveHandoff(scope:peerID:defaults:repositories:) async throws -> HandoffSaveResult`、`bind(groupID: UUID, to peerID: UUID) async throws`、`createPeer(from group: LegacyTargetGroup) async throws -> PeerProfile`（名称 = 组名，重名时加「 2」「 3」；作者 = 组导出规则中的统一身份，没有则用仓库本机身份；模板为空；随后绑定该组）。
  - `public enum Tone { case neutral, incoming, outgoing, warning, danger, success, override }`、`public struct Pill: Hashable, Sendable { text: String; tone: Tone }`。
  - `enum Presentation`：
    - `local(_ status: RepositoryHandoffStatus?) -> Pill`：没有问题时显示短分支名或「分离 HEAD」（success）；问题全部带 `file` 时为「N 个未提交」，否则为第一条原因（warning）。
    - `peer(_ status: RepositoryHandoffStatus?, peerName: String) -> [Pill]`：
      - 没有绑定时为「未设置交接」；有 `connectionError` 时为「连接失败」。
      - 其余按顺序累加：「↓ N 个新提交」incoming；「需合并 · \(peerName) n / 本机 m」warning；「↑ N 个待交出」outgoing；「未交给过 \(peerName)」outgoing；「远端历史已变化」danger；「本机历史不连续」danger；「\(peerName) 上已删除 x」neutral；「本机已删除 x」neutral；「检查失败」danger；「新分支 x、y」incoming（新远端分支）；「本机新分支 x」outgoing。
      - 什么都没有时为「已同步」success。
    - `outcome(_ plan: SyncPlan) -> Pill`：快进 / 合并 · 无冲突 / 冲突 / 新分支 / 已包含 / 无新内容。
    - `mode(_ plan: PublishPlan) -> Pill`：追加 / 首次推送 / 覆盖历史(danger)。
    - `failure(_ kind: PlanningFailureKind?) -> Pill`：需先取回(warning) / 历史不连续 / 远端历史已变化 / 缺少同步基线 / 认证失败 / 无法推送。
    - `restore(_ mode: RestoreMode?) -> String`：跟随默认 / 本机默认 / 按映射反向 / 保留原样 / 指定：姓名 / 单独设置。
    - `displayTemplate(_:)`、`storedTemplate(_:)`：`{repoName}` 与 `{仓库名}` 互转。
    - `branch(_ ref: String) -> String`：去掉 `refs/heads/`。
    - `author(local: Identity?, target: PublishTarget?) -> String`：返回「A 名 → B 名」，不是统一身份时显示「映射」「保留」。

- [ ] **Step 1: 写失败测试**
  - `testReloadGroupsRepositoriesByScope`：项目含 2 个仓库，另 1 个未分组 → `repositories(in: .project)` 2 个；`ungrouped()` 等于第三个；`scope(of:)` 正确。
  - `testPerformSerializesCancelsAndRedactsErrors`：一个挂起的操作运行时，第二次 `perform` 返回 false，`lastError` 含「已有操作在进行」；抛错后 `lastError` 为脱敏后的文字；`cancel()` 后 `lastError == "已取消"`、`isBusy == false`。
  - `testPresentationPills`：表驱动，覆盖 `peer` 的每种状态（含新分支、连接失败、未绑定、全部同步）、`outcome`、`mode`、`failure`。
  - `testTemplateDisplayRoundTrip`。
  - `testCreatePeerFromLegacyGroupPrefillsAuthorAndBinds`：旧目标组导出规则为 `.unify(X)` → 新电脑作者为 X，绑定写入，目标 epoch 不变。
- [ ] **Step 2:** 运行 `--filter WorkflowLibraryTests`，期望编译失败。
- [ ] **Step 3:** 实现。`ProgressBuffer`（合并同一 task / stage / stream 的进度事件，上限 2000）从旧 `AppModel.swift` 迁移过来。`perform` 把操作放进可取消的子 Task；每 100ms 取出缓冲事件，并调用 `engine.store.changedTasks(since:)`；结束时刷新任务列表。
- [ ] **Step 4:** 运行通过；App 构建命令 `** BUILD SUCCEEDED **`（旧界面仍在，确认链接新 product 不出错）。
- [ ] **Step 5:** Commit `feat: workflow module with task center, library store and presentation`。

### Task 3: HandoffController 与 HandoffSettingsForm

**Files:**
- Create: `Sources/GitBridgeWorkflow/HandoffController.swift`、`HandoffSettingsForm.swift`
- Test: `Tests/GitBridgeCoreTests/WorkflowStateTests.swift`

**Interfaces:**
- Consumes: Task 2 的 `LibraryStore`、`TaskCenter`。
- Produces:
  - `HandoffController(library:tasks:)`：
    - 属性：`checking: Set<HandoffScope>`、`checkError: String?`。
    - `check(_ scope: HandoffScope, peerID: UUID) async`：调用 `engine.handoffStatus`，进度送入 `tasks.progressSink`；不占写操作槽位；结果交给 `library.record`。
    - `isStale(_ scope:peerID:) -> Bool`：没有结果，或 `status.checkedAt < library.configurationChanged` 时为 true。
    - `recent(_ scope:peerID:limit: Int = 2) async -> [RecentHandoff]`。
  - `public struct RecentHandoff: Identifiable, Hashable, Sendable { id: UUID; date: Date; incoming: Bool; repositoryCount: Int }`。数据来源：
    - kind `receive-batch` 中范围和电脑都匹配、且 `results != nil` 的批次，算作取回。
    - kind `publish-batch` 中计划目标属于该电脑在本范围的绑定组、且至少有一个任务不是 `.prepared` / `.cancelled` 的批次，算作交出。
    - 按时间倒序。
  - `public struct HandoffRow: Identifiable, Hashable`：
    - 字段：`repository: RepositoryRecord`、`draft: HandoffRepositoryDraft`、`localBranches: [String]`、`currentBranch: String?`、`sourceRemoteURLs: [String]`。
    - `id` 取 `repository.id`。
  - `HandoffSettingsForm(scope:peerID:library:)`：
    - 属性：`peer: PeerProfile?`、`defaults: HandoffDefaults?`、`rows: [HandoffRow]`、`diagnostics: [UUID: SSHDiagnostic]`、`connectionErrors: [UUID: String]`。
    - `load() async throws`：数据来自 `handoffDefaults`、`handoffDraft` 和 `engine.inspector.inspect(record, includeHistory: false)`。
    - `effectiveURL(_ row: HandoffRow) -> String?`：取 `draft.url`，没有时按默认模板展开。
    - `problems: [UUID: String]`，只看参与的行：
      - 「至少选择一个分支」
      - 「缺少地址」
      - 「地址无效：…」：经 `TargetURL.parse` 校验，且 https 地址不能含空格；文字带仓库名。
      - 「缺少本机身份」：生效的还原方式为 `.localDefault`，而仓库没有本机作者或提交者。
    - `canSave: Bool`：`problems` 为空，且 `defaults.settings.validate()` 不抛错。
    - `hasUnsavedChanges: Bool`。
    - `save() async throws -> [RepositoryRecord]`：返回 `migrationRepositoryIDs` 对应的仓库。
    - `setLocalIdentity(repositoryID: UUID, author: Identity, committer: Identity) async throws`。
    - `checkConnections() async`：对每个参与仓库已保存的启用主目标调用 `engine.diagnostic(targetID:)`；有未保存修改时什么都不做。

- [ ] **Step 1: 写失败测试**
  - `testCheckStoresStatusCountsAndStaleness`（Review Focus 2）：已交接项目，协作者在 B 上提交 → `check` 后 `incomingCount == 1`、`isStale == false`；表单改一个仓库地址并保存 → `isStale == true`；再次 `check` → false。
  - `testSettingsFormFirstOpenCopiesPeerDefaultsAndSaves`：两个未绑定仓库 → `load` 后 `defaults.settings == peer.initial`，每行参与、选中当前分支，`effectiveURL` 等于模板展开结果 → `save` 返回空数组，每个仓库有一个启用目标，url 为展开值。
  - `testSettingsFormFlagsInvalidURLAndMissingLocalIdentity`（Review Focus 4）：仓库「前端 仓库」配 https 模板 → 该行 problem 含「地址无效」和「前端 仓库」，另一行没有 problem，`canSave == false`；给该行填有效的 `draft.url` 后 problem 消失；本机身份为空的仓库显示「缺少本机身份」，`setLocalIdentity` 后消失。
  - `testSettingsFormReportsMigrationForChangedAddress`：已交接仓库改 `draft.url` 后保存，返回值包含它。
  - `testRecentHandoffsListsSendThenReceive`：交出后 `recent` 第一条为交出、1 个仓库；经 engine 取回并 `applyReceive` 后，第一条为取回。
- [ ] **Step 2:** 运行 `--filter WorkflowStateTests`，期望编译失败。
- [ ] **Step 3:** 实现。
- [ ] **Step 4:** 运行通过。
- [ ] **Step 5:** Commit `feat: handoff status controller and settings form`。

### Task 4: ReceiveFlow、SendFlow、AppState

**Files:**
- Create: `Sources/GitBridgeWorkflow/ReceiveFlow.swift`、`SendFlow.swift`、`AppState.swift`
- Test: `Tests/GitBridgeCoreTests/WorkflowFlowTests.swift`

**Interfaces:**
- Consumes: Task 1 `executePublish(..., only:)`、`discardPreparedPublish`；Task 2、3 的全部类型。
- Produces:
  - `public enum FlowPhase: Equatable, Sendable { case checking, blocked, review, running, done, failed(String) }`
  - `ReceiveFlow(scope:peerID:library:tasks:)`，`Identifiable`：
    - 属性：`phase`、`batch: ReceiveBatch?`、`plans: [UUID: SyncPlan]`、`selection: Set<UUID>`（item id）、`excluded: Set<UUID>`、`results: [ReceiveResult]`。
    - `start() async`：带 `excluded` 调用 `prepareReceive`；有 `blocked` 时进入 `.blocked`。
    - `skip(_ repositoryID:) async`：加入 `excluded` 后重新 `start`。
    - `rename(_ item: ReceiveItem, to branch: String) async`：存为 `refs/heads/<branch>`，然后 `reanalyzeReceive`。
    - `ignore(_ item:) async`：`setRemoteBranchIgnored(..., ignored: true)`，并从本地批次和选择中去掉。
    - `changeRestore(_ repositoryID: UUID, to mode: RestoreMode?) async`：`handoffDraft` → 设置 `restore` → `library.saveHandoff` 保存这一个仓库 → `reanalyzeReceive`。
    - `markResolved(_ item:) async`：`readResolvedConflict`，更新 plan 并选中。
    - `stopHandoff(_ targetID:) async`。
    - `isApplicable(_ item:) -> Bool`：`item.failure == nil` 且 `plan.canApply`。
    - `confirmCount: Int`：选中且可应用的项涉及的不同仓库数。
    - `apply() async`：`applyReceive(batchID:selection:)`，只传可应用的选中项；完成后 `library.reload()`，再刷新涉及仓库的 inspection。
    - 每次 `start` 或重新分析后，默认选中全部可应用项。
    - 所有调用都经过 `tasks.perform`；`start` 失败进入 `.failed(message)`。
  - `SendFlow(scope:peerID:library:tasks:replacing: Set<UUID> = [])` 与 `SendFlow(resuming: PublishBatch, scope:peerID:library:tasks:)`，`Identifiable`：
    - 属性：`phase`、`batch: SendBatch?`、`selection: Set<UUID>`（target id）、`excluded`、`replacements`、`approved`、`results: [BridgeTask]`。
    - `start() async`：调用 `prepareSend`，并带上 `excluding` 和 `replacementTargetIDs`。
    - `skip(_:) async`、`requestReplacement(_ targetID:) async`。
    - `approve(_ targetID:)`：只对迁移计划生效，同时把它加入选择。
    - `stopHandoff(_:) async`。
    - `isSelectable(_ plan: PublishPlan) -> Bool`：不是 `.migration`，或已在 `approved` 中。
    - `confirmCount: Int`。
    - `push() async`：`executePublish(publish, approvedMigrations: approved ∩ selection, only: selection)`，然后 `library.reload()`。
    - 每次 `start` 后，默认选中全部可选计划。
  - `public enum SidebarItem: Hashable, Sendable { case project(UUID), repository(UUID), peer(UUID), tasks }`
  - `public enum SheetRoute: Identifiable { case newProject, editProject(UUID), addPeer(then: HandoffScope?), handoffSettings(HandoffScope, peerID: UUID, thenSend: Bool), receive(ReceiveFlow), send(SendFlow), legacy }`
  - `AppState(engine: BridgeEngine, defaults: UserDefaults = .standard)`：
    - 属性：`library`、`tasks`、`handoff`、`selection: SidebarItem?`、`detailRepositoryID: UUID?`、`sheet: SheetRoute?`、`ready: Bool`、`rootPath: String`。
    - `bootstrap() async`：
      1. `engine.startup()`，然后 `reload`。
      2. 默认选中第一个项目，没有项目时选第一个未分组仓库。
      3. 逐个核验 `.unknown` 的 push 任务。
      4. 如果有未归类目标组，且 `LegacyClassificationPrompted.<rootPath>` 未设置，就打开 `.legacy` 并写入这个键。
      5. 检查当前范围。
    - `replaceEngine(_:) async`：重建 `library`、`tasks`、`handoff`，然后 `bootstrap`。
    - `currentScope: HandoffScope?`：选中项目时为 project；选中未分组仓库时为 repository。
    - `peerID(for:) -> UUID?`：
      1. 先取 UserDefaults `HandoffPeer.<scope.key>` 记住的电脑，前提是它仍然存在。
      2. 否则取范围内第一个有绑定的电脑。
      3. 再否则取第一个电脑。
    - `setPeer(_:for:)`。
    - `validateSelection()`：选中项不存在时回落到第一个项目、第一个未分组仓库，或 nil；同时清掉失效的 `detailRepositoryID`。
    - `startSend(replacing: Set<UUID> = [])`：没有电脑时打开 `.addPeer(then: scope)`；当前电脑在范围内没有绑定时打开 `.handoffSettings(scope, peer, thenSend: true)`；否则打开 `.send(flow)` 并 `start`。
    - `startReceive()`：路由规则同 `startSend`，`thenSend` 为 false。
    - `recheck() async`。

- [ ] **Step 1: 写失败测试**
  - `testReceiveAcrossRepositoriesFastForwardNewBranchAndMerge`：
    - 准备：仓库 0 的 main 在 B 上有 +1 提交，B 上还有新分支 `feature`；仓库 1 两边各有一个改不同文件的提交。
    - 默认选中 3 项，`confirmCount == 2`。
    - `apply` 后结果全部为 `.applied`；本机分支 `feature` 存在；仓库 0 main tip 的作者为本机作者。
  - `testReceiveBlockedByDirtyRepositoryThenSkip`：仓库 1 有未跟踪文件 → 进入 `.blocked`，问题里有该仓库 → `skip` 后进入 `.review`，只剩仓库 0 的项。
  - `testReceiveRenameAndIgnoreNewBranch`：`rename` 后该项的 `localRef == "refs/heads/b-feature"`；`ignore` 后该项消失；再次 `check` 后 `newRemoteBranches` 为空。
  - `testReceiveChangeRestoreReanalyzes`：`changeRestore(repo0, .preserve)` → 合入后本机提交作者为 B 的作者。
  - `testReceiveConflictMarkedResolvedThenApplies`：同一文件冲突 → 该项不在默认选择里 → 在 `engine.isolatedMergeDirectory(planID:)` 中写入解决内容并 `git add` → `markResolved` 后被选中 → 合入成功，源文件为解决后的内容。
  - `testApplyAfterSourceChangedFailsOnlyThatRepository`（Review Focus 5）：进入 review 后在仓库 1 的检出分支上新提交 → `apply` 后仓库 0 `.applied`，仓库 1 `.failed` 且 detail 非空；仓库 1 的 HEAD 仍是这个新提交。
  - `testSendPushesOnlySelectedRepositories`：两个仓库都有本机新提交，从 `selection` 中去掉仓库 1 → `push` 后只有仓库 0 的 B 远端更新。
  - `testSendOverrideNeedsApprovalPerBranch`：
    - 准备：仓库 diverged。
    - 失败原因为 `.remoteAhead`。
    - `requestReplacement` 后计划为 `.migration`，且不在 `selection` 中。
    - `approve` 后被选中。
    - `push` 后 B 的 head 等于 `plan.rewrite.head`。
  - `testSendRemoteDeletedRepushAndStop`：`develop` 在 B 上被删除 → 出现在 `remoteDeletedTargetIDs` → `requestReplacement` 后计划的 `expectedRemote == nil` → `approve` 并 `push` 后 B 上恢复 `develop`；另一个已删除分支 `stopHandoff` 后，目标为 `enabled == false`。
  - `testSendResumePreparedBatch`：`prepareSend` 后不执行 → `SendFlow(resuming:)` 再 `push` → 结果 `.succeeded`。
  - `testStartSendWithoutPeerOrBindingRoutesToSetup`（Review Focus 1）：没有电脑时 `sheet` 为 `.addPeer`；有电脑但没有绑定时为 `.handoffSettings(thenSend: true)`；有绑定时为 `.send`。
  - `testSelectionFallsBackWhenItemDisappears`（Review Focus 3）：选中项目后 `removeProject` → `validateSelection` 后选中第一个未分组仓库；`detailRepositoryID` 指向被移除的仓库时被清空。
  - `testPeerChoiceRememberedPerScope`：两个电脑、两个项目，各自记住的选择互不影响；删除被记住的电脑后回落。测试使用 `UserDefaults(suiteName: UUID().uuidString)`。
- [ ] **Step 2:** 运行 `--filter WorkflowFlowTests`，期望编译失败。
- [ ] **Step 3:** 实现。
- [ ] **Step 4:** 运行通过；再运行 `--filter Workflow` 确认三个测试类都通过。
- [ ] **Step 5:** Commit `feat: receive and send flows with app state routing`。

### Task 5: App 外壳 — 入口、侧栏、项目、欢迎页、项目总览

**Files:**
- Delete：File Structure 中列出的旧文件，以及 `UITests/GitBridgeUITests.swift`。
- Create:
  - `App/IdentityPresets.swift`：从 DesignSystem.swift 迁移，改为 `@Observable`，UserDefaults 键不变。
  - `App/IdentityEditors.swift`：从 Editors.swift 迁移，`SubtlePanel` 换成 `GroupBox`。
  - `App/AppActions.swift`、`App/Components.swift`、`App/RootView.swift`、`App/SidebarView.swift`、`App/WelcomeView.swift`、`App/ProjectSheets.swift`、`App/OverviewView.swift`。
- Modify: `App/TargetDrafts.swift`（删除 `TargetGroup`、`BranchChoice`）、`App/GitIdentityBridgeApp.swift`（重写）。
- Test: `UITests/UITestSupport.swift`、`UITests/LibraryUITests.swift`

**Interfaces:**
- Consumes: Task 4 的 `AppState`、`SidebarItem`、`SheetRoute`，以及模块的全部类型。
- Produces：
  - `AppActions.makeEngine(rootOverride: URL? = nil) throws -> BridgeEngine`：沿用旧的 root、Git、helper 路径规则。
  - `AppActions.chooseFolders() -> [URL]`、`AppActions.reveal(_ url: URL)`。
  - Components：
    - `StatusCapsule(_ pill: Pill)`。
    - `ShieldNote(_ text: String)`。
    - `ProgressPanel(tasks: TaskCenter, repositoryID: UUID?)`：显示阶段、百分比、消息，以及取消按钮 `flow-cancel`。
    - `BlockedList(issues: [PreflightIssue], library:, onSkip: (UUID) -> Void, onRecheck: () -> Void)`：skip 按钮为 `blocked-skip-<仓库名>`，重新检查按钮为 `blocked-recheck`。
    - `Tone.color`：incoming 蓝、outgoing 橙、warning 橙、danger 红、success 绿、override 紫、neutral `.secondary`。
  - UITest 支持：
    - `struct UIWorkspace { root, state, bRoot: URL; sources: [String: URL]; gitPath: String }`。
    - XCTestCase 扩展：
      - 准备数据：`makeWorkspace(_ names: [String], branches: [String] = []) async throws -> UIWorkspace`。它在 `<root>/B/<名>.git` 建 bare 仓库，源仓库配置本机身份 `Local Author <a@local.test>` / `Local Committer <c@local.test>`。
      - 预置项目和电脑：
        - `seedProject(_:name:repositories:) async throws -> UUID`。
        - `seedPeer(_:name: String = "B 电脑") async throws -> UUID`：作者 `B Person <b@peer.test>`，模板 `<bRoot>/{repoName}.git`。
        - `seedHandoff(_:project:peer:publish: Bool = true) async throws`：经 engine 执行 `saveHandoff`，publish 为 true 时再 `prepareSend` 和 `executePublish`；结束前调用 `shutdown`。
      - 制造提交：`collaboratorCommit(_:repository:branch:file:content:) async throws`，以 `B Person` 身份 clone B 远端、提交并 push。
      - 启动与等待：
        - `launch(_:) -> XCUIApplication`：设置 `GIB_DATA_ROOT`、`GIB_GIT_PATH`，并等待 `sidebar` 出现。
        - `waitForText(_:in:timeout:) -> Bool`：沿用旧实现。
        - `waitIdle(_:)`：等 `busy-indicator` 消失。
      - 核对源仓库：`sourceFingerprint(_ url: URL) async throws -> String`，覆盖 HEAD、全部 refs、index 文件、`config --local` 和工作区状态。

**界面决定：**
- **入口**
  - `WindowGroup` 里放 `RootView`，`.frame(minWidth: 1060, minHeight: 700)`，`.defaultSize(1280, 840)`。
  - commands：「添加仓库…」⇧⌘O、「重新检查」⌘R。
  - engine 创建失败时显示错误和「选择 Git…」。
  - delegate 保留旧逻辑：忙时先 `tasks.cancel()`，再 `waitForIdle`，然后才退出。
- **RootView**
  - `NavigationSplitView`。内容区按选择切换：
    - 项目或未分组仓库：`detailRepositoryID` 为空时显示 `OverviewView`，否则显示仓库详情（Task 9 前为 `ContentUnavailableView`）。
    - 电脑：`PeerPage`（Task 6）。
    - 任务：`TaskCenterView`（Task 10）。
  - 没有任何项目和仓库时显示 `WelcomeView`。
  - 按 `sheet` 路由打开对应 sheet。
  - `tasks.lastError` 用 alert 显示。
  - 支持 `.dropDestination(for: URL.self)`：拖入的文件夹加入当前项目，没有当前项目时加入未分组。
  - 忙时工具栏显示 `ProgressView`（`busy-indicator`）、操作标题和取消按钮（`cancel-operation`）。
- **侧栏**（`sidebar`，`.searchable` 按名称筛选）
  - 「项目」：每行为 `square.3.layers.3d` + 项目名，标识 `sidebar-project-<名>`。
    - 行尾按该项目当前电脑的已保存状态显示 incoming「↓ N」或 outgoing「↑ N」。
    - 右键：编辑项目…、添加仓库…、新建项目…、移除项目分组…
  - 「未分组」：每个仓库一行 `folder`，标识 `sidebar-repository-<名>`。
    - 右键：移到项目 ▸、在 Finder 中打开、移除管理记录…
  - 「另一台电脑」：每行 `laptopcomputer`，标识 `sidebar-peer-<名>`；末尾「添加电脑」，标识 `sidebar-add-peer`。
  - 底部固定两项：
    - 「任务与恢复」`list.bullet`，行尾显示 `needsAttention.count`，标识 `sidebar-tasks`。
    - 「设置」`gearshape`，用 `SettingsLink`，标识 `sidebar-settings`。
- **新建项目 sheet**
  - 名称 `project-name`。
  - 未分组仓库复选框 `project-include-<名>`。
  - 「添加文件夹…」`project-add-folders`，选择后逐个显示识别结果：分支 /「N 个未提交」/「不是 Git 仓库」。识别使用 `engine.inspector.locate` 和 `inspect(includeHistory: false)`。
  - 「创建」`project-save`。
- **编辑项目 sheet**：内容相同，名称已填好，列出全部仓库；属于其他项目的仓库标出项目名，勾选即移入本项目。
- **移除项目分组**：确认对话框「仓库会移到未分组，交接配置不变。」，按钮 `confirm-remove-project`。
- **欢迎页**
  - 内容：`desktopcomputer ⇄ laptopcomputer` 线性插画、一句标题、三步说明。
  - 按钮：「新建项目」`welcome-new-project`、「添加电脑」`welcome-add-peer`。
  - 显示 Git 状态；Git 缺失时给出「安装命令行工具」`xcode-select --install` 的复制按钮，以及「选择 Git…」。
- **项目总览**（`OverviewView(scope:)`）
  - **工具栏**
    - 标题：项目名或仓库名。
    - 交接对象菜单 `peer-picker`：列出电脑，当前项带 ✓；末尾「添加电脑…」。
    - 上次检查 `recheck-button`：文字为「刚刚检查」/「N 分钟前检查」/「检查中…」。
    - 交接设置 `handoff-settings-button`（`slider.horizontal.3`）。
    - 「交给 \(peer)」`send-button`、「从 \(peer) 取回 · N」`receive-button`。有待取回时取回为主按钮；否则有待交出时交出为主按钮；都没有时两个都不突出。
    - 「⋯」`overview-more`：重新检查、添加仓库…、编辑项目…、在 Finder 中打开全部仓库、交接设置…、交接记录（跳到任务）、移除项目分组…
    - 没有任何电脑时，只显示「添加电脑」。
  - **提示条** `attention-banner`：只在范围内仓库有需处理任务时出现，例如「<仓库> 有 N 个任务需要处理 · 去处理」。
  - **仓库表**（`Table`）
    - 列：仓库 | 本机 | \(peer.name) | 作者 | ›，行标识 `repo-row-<名>`。
    - 排序：有待处理内容或有问题的排前面，其余按名称。
    - 作者列：绑定的 `identityFollowsDefault == false` 时显示为紫色。
    - 点击行进入仓库详情。
    - 右键：仓库详情、在 Finder 中打开、交接设置…、移到项目 ▸、重新定位…、移除管理记录…
  - **最近交接**：两行，格式为「时间 · ↓/↑ · N 个仓库」，另有「全部」。
  - **检查时机**：用 `.task(id:)` 监听范围和电脑，`isStale` 时检查；⌘R 也会检查。

- [ ] **Step 1: 写失败 UI tests**（`LibraryUITests`）
  - `testSidebarProjectEditMoveAndRemoveGroupKeepsTargets`：
    - 准备：「项目甲」含「应用 甲」「工具」，已交给「B 电脑」；「草稿」未分组。
    - 编辑项目，勾选 `project-include-草稿` → 表格出现 `repo-row-草稿`。
    - 移除项目分组 → 侧栏没有项目，未分组有 3 个仓库。
    - 退出后经 Core 核对：「应用 甲」的目标 id 和 epochID 都没变。
  - `testOverviewShowsIncomingOutgoingAndRechecks`：
    - 准备：「应用 甲」有协作者提交，「工具」有本机提交。
    - 启动后「应用 甲」行含「↓ 1 个新提交」，「工具」行含「↑ 1 个待交出」，侧栏显示「↓ 1」，`receive-button` 可用。
    - 协作者再提交一次，⌘R 后显示「↓ 2 个新提交」。
    - 两个源仓库的 `sourceFingerprint` 前后一致。
- [ ] **Step 2:** 构建并运行这两条，期望失败（旧标识不存在）。
- [ ] **Step 3:** 删除旧文件，实现上述视图，运行 `generate-project.py`。
- [ ] **Step 4:** Debug 构建成功；两条 UI test 通过。
- [ ] **Step 5:** Commit `feat: new app shell with sidebar, projects and overview`。

### Task 6: 电脑档案、添加电脑、交接设置

**Files:**
- Create: `App/PeerViews.swift`（`PeerPage`、`AddPeerSheet`、`SSHKeyPicker`、`HostTrustSheet`）、`App/HandoffSettingsSheet.swift`、`App/HandoffAdvancedPanel.swift`
- Test: `UITests/HandoffSetupUITests.swift`

**Interfaces:**
- Consumes: `HandoffSettingsForm`、`LibraryStore.savePeer(_:applyTo:)`、`engine.handoffScopes(peerID:)`、`engine.ssh.candidates()`、`materializeAgentPublicKey`、`scanHost`、`trustHost`、`diagnostic`、`IdentityPresetStore`、`TransformEditor`。
- Produces: `SSHKeyPicker(profile: Binding<SSHProfile>, engine: BridgeEngine)`，供交接设置和电脑档案复用。

**界面决定：**
- **添加电脑 sheet**
  - 字段：名称 `peer-name`；作者姓名 `peer-author-name`、邮箱 `peer-author-email`，带预设菜单；「提交者同作者」`peer-committer-same`。
  - 地址模板 `peer-url-template`，界面显示 `{仓库名}`，下方给出「示例：…」预览。
  - SSH 用 `SSHKeyPicker`；还原方式默认 `.localDefault`。
  - 「添加」`peer-save`。路由为 `.addPeer(then: scope)` 时，保存后为该范围选中这台电脑，并打开 `.handoffSettings(scope, peer, thenSend: true)`。
- **SSHKeyPicker**
  - 分段控件 `ssh-mode`：自动 / 固定 key。
  - 固定 key 时，从候选菜单 `ssh-key` 选择，并显示指纹；只在 agent 里的 key 先 materialize。
  - 显示最近一次服务器接受的指纹，取自 `SSHDiagnostic.acceptedFingerprints`。
- **电脑档案页**
  - 字段同添加电脑，另有「其他身份预设」列表。
  - 「使用这台电脑的项目」：每行「名称 · N 个仓库」，点击跳到该范围。
  - 保存 `peer-page-save`。如果有范围在跟随默认，显示勾选项「同时更新 N 个范围中跟随默认的仓库」`peer-apply-following`，并列出受影响的仓库。保存后若有需要迁移的仓库，显示一行 `migration-notice`：「下次交给 \(peer) 需要覆盖确认：x、y」。
  - 「⋯」`peer-more`：检查全部连接、核对主机指纹、删除（有绑定时禁用，需二次确认）。
- **交接设置 sheet**
  - **顶部默认值**：作者 `defaults-author-name` / `defaults-author-email`，带预设菜单；提交者同作者；取回还原 `defaults-restore`（本机默认 / 指定 / 保留原样）；模板 `defaults-url-template`；SSH。
  - **仓库表**，每行包含：
    - 参与 `handoff-participate-<名>`。
    - 地址 `handoff-url-<名>`：占位为模板展开结果，输入即单独设置。菜单项：使用地址模板、从源 remote 填入 ▸、选择本机 bare 仓库…
    - 分支摘要：「main」/「全部」/「N 个分支」。
    - B 上的作者：单独设置时为紫色。
    - 连接结果。
    - 「高级…」`handoff-advanced-<名>`。
    - 有 problem 的行显示红色文字。缺少本机身份时附「设置本机身份」按钮，打开内嵌 popover 填姓名和邮箱，保存走 `setLocalIdentity`。
  - **底部按钮**：
    - 「检查连接」`handoff-check-connection`：有未保存修改时禁用，`.help("先保存再检查")`。
    - 「取消」。
    - 「保存」`handoff-save`：`canSave` 为 false 时禁用。
  - **保存后**：有需要迁移的仓库时显示 `migration-notice`，sheet 保留，按钮变为「完成」。`thenSend` 为 true 时关闭 sheet 并调用 `app.startSend()`。
  - **主机指纹**：检查失败且地址为 SSH 时，行内出现「核对主机指纹…」，经 `scanHost` 打开 `HostTrustSheet`，确认后 `trustHost`。
- **高级面板**（sheet，编辑 `form.rows[i].draft`）
  - 分支：全部 / 选择。选择模式下，本机分支逐个勾选，每个可填「B 上的分支名」；「仅当前分支」作为快捷按钮。
  - 被忽略的 B 分支：列表，可「取消忽略」。
  - 地址、SSH：跟随默认，或单独指定。
  - 推送时的作者：跟随默认 / 统一 / 逐个映射 / 保留，用 `TransformEditor`。候选身份来自 `inspections` 的 history，可「扫描完整历史」。另有「提交者同规则」开关。
  - 协作者署名：推送、取回分开设置，用 `TransformEditor(isCoAuthor: true)`。
  - 取回时还原为：跟随默认 / 本机默认 / 按映射反向 / 保留 / 指定。

- [ ] **Step 1: 写失败 UI tests**
  - `testHandoffSettingsOverrideShowsMigrationNotice`：
    - 准备：已交接项目；测试先建一个新 bare `<bRoot>/工具-新.git`。
    - 打开 `handoff-settings-button`，把 `handoff-url-工具` 改为新地址，保存。
    - `migration-notice` 含「工具」。
    - 退出后经 Core 核对：「工具」的绑定 `urlFollowsDefault == false`，目标 url 为新地址。
  - `testPeerPageEditAppliesToFollowingScopesOnlyWhenChecked`：
    - 准备：两个项目都交给「B 电脑」。
    - 第一次改作者邮箱，不勾 `peer-apply-following`，保存 → 两个项目的 `handoffDefaults` 不变。
    - 第二次改邮箱并勾选，保存 → 两个项目的默认值和目标导出作者都变为新邮箱。
- [ ] **Step 2:** 运行，期望失败。
- [ ] **Step 3:** 实现。
- [ ] **Step 4:** 两条通过；`LibraryUITests` 仍通过。
- [ ] **Step 5:** Commit `feat: peer profiles and handoff settings sheet`。

### Task 7: 交给 B

**Files:**
- Create: `App/SendSheet.swift`（`SendSheet`、`SendRepositoryCard`、`OverrideSheet`、`SendResultView`）
- Test: `UITests/SendUITests.swift`

**Interfaces:**
- Consumes: `SendFlow`、`Presentation.mode` / `failure`、`PublishPlan.remoteRefreshGuidance`、`ProgressPanel`、`BlockedList`、`ShieldNote`。

**界面决定：**
- **按阶段显示**：
  - `checking` / `running`：`ProgressPanel`。
  - `blocked`：`BlockedList`。
  - `review`：卡片列表；没有新提交的仓库收成一行「x、y 无新提交」。
  - `done`：结果。
  - `failed`：一句原因加「重新检查」。
- **每个仓库一张卡片**：
  - 每个计划一个勾选框 `send-select-<名>-<分支>`。
  - 方式胶囊；分支路线「main → main」。
  - 「N 个提交（新建 n · 复用 m）」，取自 `rewrite.total` / `created` / `reused`。
  - 地址。
  - 身份变化：逐行显示 `rewrite.identityExamples`。
  - 「移除 n 个失效签名」。
  - 认证方式：SSH key 指纹 / HTTPS 凭证 / 本机 bare。
- **卡片里的子行**：
  - 新建目标：「首次推送」，默认勾选。
  - `localDeletedTargetIDs`：灰色「本机已删除 x」，附「停止交接」。
  - `remoteDeletedTargetIDs`：「\(peer) 上已删除 x」，附「停止交接」和「重新推送到 \(peer)…」（`requestReplacement`）。
  - 失败项（`publish.failures`、`branchFailures`）：用失败胶囊。
    - `.remoteAhead`：「先从 \(peer) 取回」（关闭后 `app.startReceive()`）和「覆盖远端历史…」。
    - `.localHistoryChanged`：「覆盖远端历史…」和「查看恢复记录」（跳到任务）。
- **迁移计划**：显示「覆盖历史」胶囊和「确认覆盖…」`send-override-<名>-<分支>`，打开 `OverrideSheet`：
  - 显示：\(peer) 上会丢失的提交数 `removedCommitCount`、新推送 `addedCommitCount`、文件变化 `fileChanges`、旧远端备份状态。
  - 勾选「确认覆盖 <分支>」`override-confirm` 后，红色「覆盖」`override-approve` 才可用，点击后调用 `flow.approve`。
- **底部**：`ShieldNote("推送后逐个核对远端")`、「取消」、「推送到 \(peer) · N 个仓库」`send-confirm`（N 为 `confirmCount`，0 时禁用）。sheet 设 `.interactiveDismissDisabled()`。
- **完成页**：
  - 每个仓库显示「已确认」或状态。
  - 首次推送：给出 `git clone -- '<url>' '<仓库名>'` 和复制按钮 `copy-clone-<名>`。
  - 迁移：给出 guidance 命令、复制按钮，以及一句后果说明。
  - `.unknown`：「结果待核验 · 去任务与恢复」。
  - 「完成」`send-done`。

- [ ] **Step 1: 写失败 UI tests**
  - `testFirstUseCreatesProjectPeerSettingsAndFirstSend`：
    - 准备：只有未分组的「应用 甲」「工具」。
    - 欢迎页 → `welcome-new-project`，名称「项目甲」，勾选两个仓库 → 创建。
    - 工具栏「添加电脑」→ 添加「B 电脑」：`B Person` / `b@peer.test`，模板 `<bRoot>/{仓库名}.git`。
    - 交接设置自动打开 → 保存。
    - 交出 review 出现两个「首次推送」→ `send-confirm` → 出现 `send-done`。
    - 两个 B 远端的 main 作者都是 `B Person <b@peer.test>`；源仓库指纹前后一致。
  - `testDirtyRepositoryBlocksSendAndSkipContinues`：
    - 准备：两个仓库都有本机提交，「工具」有未跟踪文件 `草稿.txt`。
    - 阻断列表出现「工具」和「草稿.txt」→ `blocked-skip-工具`。
    - review 只剩「应用 甲」→ 确认。
    - 只有「应用 甲」的远端更新。
  - `testOverrideRemoteHistoryNeedsPerBranchConfirmation`：
    - 准备：「应用 甲」diverged。
    - 卡片显示「需先取回」→「覆盖远端历史…」→ 出现「覆盖历史」，`send-confirm` 显示 0 个仓库且禁用。
    - `send-override-应用 甲-main` → 未勾选时 `override-approve` 禁用 → 勾选 `override-confirm` → 覆盖 → 确认。
    - 完成页含「git reset --hard FETCH_HEAD」。
    - B 上 main 不是协作者提交的后代。
- [ ] **Step 2:** 运行，期望失败。
- [ ] **Step 3:** 实现。
- [ ] **Step 4:** 三条通过。
- [ ] **Step 5:** Commit `feat: send to peer sheet with override confirmation`。

### Task 8: 从 B 取回

**Files:**
- Create: `App/ReceiveSheet.swift`（`ReceiveSheet`、`ReceiveItemCard`、`RestorePanel`、`ReceiveResultView`）、`App/DiffWindow.swift`
- Modify: `App/GitIdentityBridgeApp.swift`：新增 `WindowGroup("差异", for: UUID.self) { DiffWindow(planID:) }`
- Test: `UITests/ReceiveUITests.swift`

**Interfaces:**
- Consumes: `ReceiveFlow`、`Presentation.outcome`、`SyncPlan.restore.commitPreviews`、`remoteChanges`、`conflicts`、`engine.readSyncDiff(planID:file:)`、`engine.isolatedMergeDirectory(planID:)`。

**界面决定：**
- **范围**：没有新内容的仓库收成一行「x、y 无新内容」。
- **每个分支一张卡片**：
  - 勾选 `receive-select-<名>-<分支>`，只有可应用的项能勾。
  - 仓库名、结论胶囊、分支、「N 个新提交」。
  - 新提交：显示前 2 条标题和时间，「还有 n 个」可展开。
  - 作者还原：「B 身份 → 本机身份」，附「修改」`receive-restore-<名>`，打开 `RestorePanel`（本机默认 / 指定 / 保留原样），保存后调用 `changeRestore`。
  - 文件：「修改 n · 新增 n · 删除 n · 重命名 n」，附「查看差异」（`openWindow(value: planID)`）。
- **卡片里的特殊情况**：
  - 新分支子行：「⋯」里有「改本机分支名…」（输入框，调用 `rename`）和「忽略这个分支」（调用 `ignore`）。
  - 分支未检出且不是新建分支：多一行「x 未检出，只更新分支」。
  - 冲突：
    - 列出冲突文件，并显示隔离副本路径（文本标识 `receive-isolated-path-<名>`）。
    - 按钮：「打开隔离副本」、「我已解决」`receive-resolved-<名>`、「本次跳过」（取消选择）。
  - `item.failure`：红色卡片，一句原因，附「查看恢复记录」。
  - `remoteDeletedTargetIDs`：灰色行「\(peer) 上已删除 x」，附「停止交接」。
- **底部**：`ShieldNote("合入前自动备份")`、「取消」、「合入本机 · N 个仓库」`receive-confirm`。
- **完成页**：每项显示「快进 / 新建分支 / 合并」或失败原因，附「去任务与恢复」；「完成」`receive-done`。
- **DiffWindow**：左侧文件列表，右侧等宽字体显示 diff，全部只读。

- [ ] **Step 1: 写失败 UI tests**
  - `testReceiveFastForwardNewBranchAndMergeRestoresAuthor`：
    - 准备：「应用 甲」的 main 在 B 上 +1 提交，B 上还有新分支 `feature`；「工具」两边各改不同文件。
    - review 中依次出现「快进」「新分支」「合并 · 无冲突」→ `receive-confirm` → 出现 `receive-done`。
    - 「应用 甲」main tip 作者为 `Local Author <a@local.test>`；本机有 `feature` 分支。
    - 「工具」HEAD 是合并提交，作者为本机身份；工作区干净。
  - `testReceiveConflictResolvedInIsolatedCopy`：
    - 准备：同一文件两边冲突。
    - 卡片显示「冲突」，`receive-confirm` 禁用。
    - 测试读出 `receive-isolated-path-应用 甲` 的路径，在那里写入解决内容并 `git add`。
    - `receive-resolved-应用 甲` → 卡片变为「合并 · 无冲突」→ 确认。
    - 源文件内容为解决后的内容。
- [ ] **Step 2:** 运行，期望失败。
- [ ] **Step 3:** 实现。
- [ ] **Step 4:** 两条通过。
- [ ] **Step 5:** Commit `feat: receive from peer sheet and diff window`。

### Task 9: 仓库详情

**Files:**
- Create: `App/RepositoryDetailView.swift`、`App/RemoteEditSheet.swift`
- Modify: `App/RootView.swift`（接入详情页）
- Test: `UITests/RepositoryDetailUITests.swift`

**Interfaces:**
- Consumes: `LibraryStore.inspect(_:full:)`、`saveRepository`、`move`、`relocate`、`removeRepository`、`bind`、`createPeer(from:)`、`engine.prepareRemoteEdit` / `applyRemoteEdit`、`AppState.startSend(replacing:)`。

**界面决定：**
- 工具栏「返回」`detail-back`。
- **卡片**
  - 工作区：位置、当前分支、短 HEAD、问题、能力限制；「技术详情」折叠 gitDirectory、commonDirectory、digests；按钮「在 Finder 中打开」「刷新」。
  - 作者身份：生效的 Author / Committer，「来源」折叠 `identitySources`；本机默认身份附「修改」`detail-local-identity-edit`（作者、提交者各一组姓名邮箱），保存后调用 `library.saveRepository`。
  - 源仓库远端：每个 remote 显示 fetch / push 配置值，「生效地址」折叠；「修改…」`detail-remote-edit` 打开 `RemoteEditSheet`。
    - 第一步编辑地址列表。
    - 第二步展示 `RemoteEditPlan` 的旧值与新值，然后「应用」`remote-apply`。
  - 与 \(peer)：每个分支显示 source → target、状态胶囊、上次同步时间 `checkpoint.updated`；另列新分支和地址。
  - 历史中的身份：身份与提交数，默认统计最近 1000 个提交；「扫描完整历史」`detail-scan-history`。
  - 未归类的发布目标：组名、地址、分支数；「归类到电脑…」菜单列出各电脑，另有「用这一组新建电脑」。
- 「⋯」`detail-more`：扫描完整历史、交接设置…、覆盖 \(peer) 上的历史…（以该仓库启用目标为 `replacing` 调用 `startSend`）、移到项目 ▸、重新定位…、移除管理记录…（需确认）。

- [ ] **Step 1: 写失败 UI tests**
  - `testDetailEditsLocalIdentityAndSourceRemoteInTwoSteps`：
    - 准备：已交接，源仓库有 `origin = <root>/旧.git`。
    - 把本机身份改为 `New Local <new@local.test>` → 经 Core 核对：`repository.localAuthor` 已更新；目标导入规则为新身份，导出规则未变。
    - 把 origin 改为 `<root>/新.git` → review 同时显示旧值和新值 → `remote-apply` → `git config remote.origin.url` 为新值。
  - `testLargeHistoryScanShowsProgressAndCancels`：
    - 准备：fast-import 24,000 个提交，加上初始提交共 24,001 个。
    - 详情页 → `detail-scan-history` → `busy-indicator` 出现 → `cancel-operation`。
    - 10 秒内回到空闲，显示「已取消」。
    - HEAD、index、config 都不变，B 远端不变。
- [ ] **Step 2:** 运行，期望失败。
- [ ] **Step 3:** 实现。
- [ ] **Step 4:** 两条通过。
- [ ] **Step 5:** Commit `feat: repository detail with identity, remotes and history`。

### Task 10: 任务与恢复、设置窗口、旧数据归类

**Files:**
- Create: `App/TaskCenterView.swift`、`App/SettingsView.swift`（通用、身份预设、备份与恢复、空间）、`App/LegacySheet.swift`
- Modify: `App/GitIdentityBridgeApp.swift`（加 `Settings { SettingsView() }`）、`App/RootView.swift`（接入任务页和 `.legacy` 路由）
- Test: `UITests/RecoveryUITests.swift`、`UITests/SettingsUITests.swift`

**Interfaces:**
- Consumes: `TaskCenter`、`engine.verifyUnknownPush`、`verifyInterruptedApply`、`inspectRecovery`、`setRecoveryPinned`、`discardPreparedPublish`、`SendFlow(resuming:)`、`engine.backup(to:)`、`BridgeEngine.validateBackup`、`restoreBackup`、`AppState.replaceEngine`、`LibraryStore.bind` / `createPeer(from:)`，以及存储相关 API（`storageOverview`、`saveStoragePolicy`、`prepareStorageCleanup`、`executeStorageCleanup`、`prepareStorageCompaction`、`executeStorageCompaction`）。

**界面决定：**
- **任务与恢复**
  - 筛选：分段控件 `tasks-filter`（全部 / 需要处理 / 进行中），另按项目筛选，加「刷新」。
  - 任务表 `Table`：状态图标、时间、项目 · 仓库、操作（push 推送 / apply 合入 / remote-edit 修改源 remote）、状态胶囊。
  - 选中后，详情按任务类型显示：
    - 待核验推送：计划推送的 OID、推送前远端；按钮「重新核验」`task-verify`、「日志」。
    - 需检查的合入：恢复说明；按钮「核验当前状态」`task-verify`、「显示备份」、「日志」。
    - 未执行推送：按钮「重新打开」（找到所在 `PublishBatch`，打开 `.send(SendFlow(resuming:))`）、「丢弃」`task-discard`。
    - 已完成合入：恢复记录；「固定」开关。
    - 成功的迁移推送：guidance 命令和复制按钮。
  - 底部「实时事件」`task-events`：最近 200 条。
- **设置窗口**
  - 通用：
    - Git 路径和「选择 Git…」：先校验可执行文件和 `--version`，再写 `GitExecutable`，然后 `replaceEngine`。
    - 版本与能力：取自 `gitInstallation`。
    - OpenSSH：运行 `/usr/bin/ssh -V`，显示其 stderr 文字。
    - 数据目录，附「在 Finder 中显示」。
  - 身份预设：`IdentityPresetStore` 列表，可增删。
  - 备份与恢复（两个路径框都可以直接输入，旁边有「选择…」）：
    - 「备份到」`settings-backup-path`，按「创建备份」`settings-backup-create`，结果显示在 `settings-backup-result`。
    - 「从备份恢复」`settings-restore-path`，按「恢复」`settings-backup-restore`：校验备份后恢复到同级目录 `GitIdentityBridge-Restored-<8 位>`，然后 `replaceEngine`；没有设置 `GIB_DATA_ROOT` 时才写 `DataRoot`。
  - 空间：移植旧 `StorageManagementView` 的全部功能，改用 `TaskCenter`。
- **旧数据归类 sheet**
  - 每个旧目标组一行：仓库名、目标名、地址、分支数、上次同步时间。
  - 每行一个选择器 `legacy-choice-<仓库名>`：各电脑 / 用这一组新建电脑 / 暂不归类（默认）。
  - 按钮「稍后处理」`legacy-later`、「归类」`legacy-save`。

- [ ] **Step 1: 写失败 UI tests**
  - `testInterruptedPushVerifiedFromTaskCenter`：
    - 准备：已交接，本机新提交，经 engine `prepareSend` 和 `executePublish` 推送成功；再用 `store.saveTask` 把该任务改为 `.unknown`，模拟断线后结果未知。
    - 启动后出现 `attention-banner`，侧栏任务计数为 1。
    - 打开任务 → 选中该行 → `task-verify` → 状态变为成功，计数归零。
  - `testLegacyGroupsClassifiedOnFirstLaunch`：
    - 准备：一个旧目标组（无电脑，已推送）。
    - 启动后出现归类 sheet → `legacy-choice-应用 甲` 选「用这一组新建电脑」→ `legacy-save` → 侧栏出现该电脑。
    - 经 Core 核对：绑定存在，目标 epochID 不变。
    - 再次启动不再弹出。
  - `testSettingsBackupAndRestoreToNewDirectory`：
    - 准备：已交接项目。
    - ⌘, → 「备份与恢复」→ 在 `settings-backup-path` 输入 `<root>/备份` → 创建，`settings-backup-result` 含「备份完成」。
    - 在 `settings-restore-path` 输入同一路径 → 恢复 → 显示「已恢复到」。
    - 主窗口侧栏仍有「项目甲」；`<root>` 下存在 `GitIdentityBridge-Restored-*` 目录。
- [ ] **Step 2:** 运行，期望失败。
- [ ] **Step 3:** 实现。
- [ ] **Step 4:** 三条通过。
- [ ] **Step 5:** Commit `feat: task center, settings window and legacy classification`。

### Task 11: 文档、版本与完整验证

**Files:**
- Modify: `App/Resources/Info.plist`（`CFBundleShortVersionString` 1.5.0，`CFBundleVersion` 10）、`README.md`、`DESIGN.md`（§4 界面）、`docs/USAGE.md`、`docs/ACCEPTANCE.md`、`docs/BUILD.md`（UI tests 说明）、`DEVELOPMENT_PLAN.md`（1.5.0 状态）、spec 状态改为「已确认，已实现」

- [ ] **Step 1:** 更新文档。USAGE 按新流程写：新建项目 → 添加电脑 → 交接设置 → 交给 B → 从 B 取回。ACCEPTANCE 按原型「功能对照」逐项写出新位置和验证方式。
- [ ] **Step 2:** `swift test --package-path Packages/GitBridgeCore` 全量运行，期望 0 failures。
- [ ] **Step 3:** 完整 UI tests 运行（去掉 `-only-testing`），期望 `** TEST SUCCEEDED **`，共 14 条。
- [ ] **Step 4:** `Scripts/package-app.sh Release` 成功，脚本内架构、签名、最低系统版本检查全部通过。
- [ ] **Step 5:** 安全检查：`grep -rn "reset --hard\|stash\|clean -\|--force[^-]" App Packages/GitBridgeCore/Sources/GitBridgeWorkflow` 只能命中 guidance 文案。
- [ ] **Step 6:** Commit `docs: 1.5.0 handoff interface, usage and acceptance`。
