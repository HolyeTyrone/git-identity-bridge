# Git Identity Bridge 1.5.0 · Core 交接层 Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** 在 GitBridgeCore 里实现「项目 × 另一台电脑」交接层：电脑档案、交接设置落地为发布目标、只读状态检查、批量取回、批量交出，以及未检出分支的合入。全部用真实仓库测试证明，不改 App 层。

**Architecture:** 新数据都存成 `plans` 表里的新 kind，schema 保持 2。交接设置只负责生成 `PublishTarget` 组：URL、规则、SSH、分支仍保存在 target 里，epoch、map、checkpoint 的语义不变。批量取回和批量交出只是编排现有的 `analyzeSync`、`analyzeRemoteBranch`、`applySync`、`preparePublish`。Core 行为只有两处变化：未检出的分支改用带旧值校验的 `update-ref` 合入；`PlanningFailure` 增加结构化原因。

**Tech Stack:** Swift 6（tools 6.0）、XCTest（async）、SQLite（CSQLite）、Git CLI 2.39+；不加依赖。

**Spec:** `docs/superpowers/specs/2026-12-02-ui-redesign-design.md`（Core 部分：§5、§6.13、§7、§9 第 1–6 条）。

本计划是两份中的第一份。第二份计划在这份合入之后、按实际的 Core API 编写，内容为：重写 App 层、重写 UITests、更新 README / USAGE / ACCEPTANCE、版本号 1.5.0 / build 10。

## Global Constraints

- 只支持 macOS 14+ arm64；Swift 6；不新增第三方依赖。
- SQLite 保持 `user_version = 2`。新数据只用 `plans` 表的 kind：`peer-profile`、`handoff-defaults`、`handoff-status`、`receive-batch`。
- 不改 `PublishTarget`、`MappingEpoch`、`CommitMapping`、`SyncCheckpoint` 的字段和指纹。新增的可选 JSON 字段在值为 nil 时省略（旧 JSON 解码为 nil）。
- 由（scope、peer）派生的 plan 行 id 一律用 `Codec.derivedUUID("<kind>:<scope.key>:<peerID>")`（SHA-256，version 5）。`PeerProfile` 行直接用它自己的新 UUID。
- 源仓库只在合入时写入，方式限于 `merge --ff-only`、带旧值的 `update-ref`、`git branch`。状态检查、准备、预演都不得改变源仓库（测试里用指纹核对）。
- 写配置时持有 `"configuration"` 锁加相关仓库的 common dir 锁。锁一律通过 `withLocks` 获取，不要嵌套 `withLocks`：已经持锁的代码只调用不加锁的内部函数。
- 地址模板的占位符存储为 `{repoName}`。
- Git 进程一律传参数数组，不拼 shell 字符串。错误信息用简短中文，并写出涉及的仓库名或分支名。
- 测试使用 XCTest：`final class X: XCTestCase, @unchecked Sendable`，配合 `GitFixture` 的真实临时仓库和本地 bare remote。
- 运行单个测试类：`swift test --package-path Packages/GitBridgeCore --filter <Class>`；运行全量：`swift test --package-path Packages/GitBridgeCore`（约 7 分钟）。
- 提交信息用 `feat:`、`fix:`、`test:`、`docs:` 前缀，每个任务结束时提交一次。分支为 `feat/ui-redesign-and-remote-branches`。

## Review Focus

1. **仓库名带空格或中文时的模板展开**（fixture 仓库就叫「源 工作区」）：本地路径能正常展开；展开出无效 URL（如 https 模板里带空格）时，要在保存交接设置时报错并写出仓库名，而不是等到推送才失败。→ Task 4 `testTemplateExpansionWithSpacesAndInvalidURLs`
2. **源仓库处于 detached HEAD**：状态检查正常；取回时所有分支都按「未检出」处理，走 `update-ref` 合入；HEAD 保持原样。→ Task 7 `testDetachedHeadStatus`、Task 8 `testDetachedHeadReceivesThroughUpdateRef`
3. **旧版遗留的 `RepositoryRecord.sourceRef` 指向已删除的分支**：新界面里不显示这个字段。它不能让状态检查、取回、交出被整批阻断。→ Task 8、Task 9 `testStaleRecordSourceRefDoesNotBlock…`
4. **两台电脑各自建了同名分支**（都还没有基线）：只能作为「取回 / 合并」出现，不能变成首次推送或静默覆盖。→ Task 7 `testSameNameBranchOnBothSidesIsIncoming`、Task 8 `testSameNameBranchOnBothSidesIsMerged`
5. **看过汇总后、点合入前，某个仓库又被改了**：只有这个仓库失败，提示重新取回，且不写入它；其他仓库照常合入。→ Task 8 `testRepositoryChangedAfterSummaryFailsAlone`

## 文件结构

| 文件（`Packages/GitBridgeCore/`） | 职责 |
|---|---|
| `Sources/GitBridgeCore/HandoffModels.swift`（新） | 交接相关的值类型与校验，规则展开（`HandoffRules`），落地计算（`HandoffLanding`，纯函数） |
| `Sources/GitBridgeCore/HandoffConfiguration.swift`（新） | 电脑档案、范围默认值、`saveHandoff`、重新落地、旧组归类 |
| `Sources/GitBridgeCore/HandoffStatus.swift`（新） | 只读状态检查与持久化 |
| `Sources/GitBridgeCore/HandoffReceive.swift`（新） | 批量取回：准备、单仓库重新检查、合入、忽略分支 |
| `Sources/GitBridgeCore/HandoffSend.swift`（新） | 批量交出、停止交接 |
| `ApplyRecovery.swift` | 未检出分支合入（§7.5） |
| `Publishing.swift` | `PlanningFailureKind`；内部 `preparePublish(records:…)` |
| `SyncAnalysis.swift` | 内部 `analyzeBranchForBatch`；派生 id 改用 `Codec.derivedUUID` |
| `BridgeEngine.swift` | `saveTargets` 拆成 `validateTargetDrafts` + `resolveTargets`；`saveRepository` 触发重新落地 |
| `Persistence.swift` | `StoredPlan`、`saveConfiguration`、`deletePlans`；项目归属写入可以附带 plan 行 |
| `Projects.swift` | 仓库换范围时调整「跟随默认」标记 |
| `Models.swift` | `Codec.derivedUUID` |
| `Tests/GitBridgeCoreTests/GitFixture.swift`、`GitFixture+Handoff.swift`（新） | 测试夹具 |
| `Tests/GitBridgeCoreTests/` 下 6 个新测试文件 | 见各任务 |

设计文档写的是只新增一个 `Handoff.swift`。拆成 5 个文件是我的决定：各文件职责单一，评审时也能逐个看。

---

### Task 0: 落地前置工作

**Files:**
- Modify: `.gitignore`
- Commit: 工作区里已有的 5 个 Core 源文件、`RemoteBranchSyncRegressionTests.swift`、`docs/superpowers/`

- [ ] **Step 1: 确认临时 agent worktree 里没有主工作区之外的内容**

Run:
```bash
diff <(git -C .claude/worktrees/agent-ad5609436ad159547 diff) <(git diff) && cmp .claude/worktrees/agent-ad5609436ad159547/Packages/GitBridgeCore/Tests/GitBridgeCoreTests/RemoteBranchSyncRegressionTests.swift Packages/GitBridgeCore/Tests/GitBridgeCoreTests/RemoteBranchSyncRegressionTests.swift && git log --oneline -1 worktree-agent-ad5609436ad159547
```
Expected：两个比较都没有输出；分支仍停在 `bb736c2`。有任何差异就停下来报告，不要删除。

- [ ] **Step 2: 删除 worktree 和它的分支**

```bash
git worktree remove --force .claude/worktrees/agent-ad5609436ad159547 && git branch -D worktree-agent-ad5609436ad159547
```

- [ ] **Step 3: 在 `.gitignore` 末尾追加**

```
# Local agent and brainstorming scratch
.claude/
.superpowers/
```

- [ ] **Step 4: 全量测试**

Run: `swift test --package-path Packages/GitBridgeCore`
Expected: `Executed 108 tests, with 0 failures`

- [ ] **Step 5: 提交**

```bash
git add Packages/GitBridgeCore && git commit -m "fix: harden remote-branch pull analysis, activation and apply checks"
git add .gitignore docs/superpowers && git commit -m "docs: add 1.5.0 redesign spec, prototype and Core handoff plan"
```

---

### Task 1: 合入未检出的分支（§7.5）

**Files:**
- Modify: `Sources/GitBridgeCore/ApplyRecovery.swift:43-166`（`applySyncLocked`）
- Modify: `Tests/GitBridgeCoreTests/GitFixture.swift`
- Create: `Tests/GitBridgeCoreTests/ApplyNonCheckedOutBranchTests.swift`
- Modify: `DESIGN.md` §11

**Interfaces:**
- Consumes：`analyzeSync(targetID:selectedRepositoryIDs:progress:)`、`applySync(planID:progress:)`（签名不变）。
- Produces：
  - `applySync` 可以合入 `target.sourceRef` 未检出的计划，返回值语义不变。
  - 分支被 linked worktree 检出时，在备份之前抛出 `BridgeError.blocked([PreflightIssue])`。
  - 夹具新增：`GitFixture.target(remote:name:author:committer:branch:)`（新增 `branch: String = "main"`，sourceRef 与 targetRef 都是 `refs/heads/<branch>`）；`pushCollaborator(_:remote:branch:)`（新增 `branch: String = "main"`）；`worktreeFingerprint(_ directory: URL) async throws -> String`（摘要包含 `symbolic-ref -q HEAD`、`rev-parse HEAD`、`.git/index` 字节、`.git` 以外所有普通文件的路径和内容，不包含 refs）。

- [ ] **Step 1: 写失败测试**

公共准备函数 `developFixture()`：`main` 保持检出；在 main 上建 `develop`；`develop` 目标发布到 remoteA；协作者 clone 后在 `develop` 上提交，以 `branch: "develop"` 推送。

```swift
func testFastForwardsBranchThatIsNotCheckedOut() async throws {
    let (f, develop) = try await developFixture()
    let before = try await f.worktreeFingerprint(f.source)
    let plan = try await f.engine.analyzeSync(targetID: develop.id)
    XCTAssertEqual(plan.outcome, .fastForward)
    XCTAssertEqual(plan.sourceSnapshot.branch, "refs/heads/main")
    let result = try await f.engine.applySync(planID: plan.id)
    XCTAssertEqual(result.task.state, .succeeded)
    let developOID = try await f.git(f.source).oid("refs/heads/develop")
    XCTAssertEqual(developOID, plan.candidateHead)
    let worktreeAfter = try await f.worktreeFingerprint(f.source)
    XCTAssertEqual(worktreeAfter, before, "HEAD、index、工作文件都不变")
    let checkpoint = try await f.engine.store.checkpoint(develop.id)
    XCTAssertEqual(checkpoint?.localHeadAtSync, plan.candidateHead)
    let author = try await f.git(f.source).text(["log", "-1", "--format=%an <%ae>", "refs/heads/develop"])
    XCTAssertEqual(author, f.localAuthor.display)
}
func testAppliesMergeCandidateToBranchThatIsNotCheckedOut() async throws
    // 本机：switch develop → 提交 → switch main；B 也在 develop 提交
    // XCTAssertEqual(plan.outcome, .mergeReady)
    // applySync 成功后：develop == plan.candidateHead
    // develop 的 parents == [本机原 develop tip, plan.restoredHead]
    // worktreeFingerprint 不变
func testBlocksWhenBranchIsCheckedOutInLinkedWorktree() async throws
    // 在 analyzeSync 之后执行 `git worktree add <root>/wt develop`
    // applySync 抛出 BridgeError.blocked，且 issues[0].reason 包含 "develop"
    // develop OID 不变；store.plans(RecoveryRecord.self, kind: "recovery") 为空
func testRejectsWhenBranchMovedAfterPlanning() async throws
    // 在 analyzeSync 之后执行 `git branch -f develop main`
    // applySync 抛出 BridgeError.stale
    // develop 仍指向 main 的 tip；worktreeFingerprint 不变
```

- [ ] **Step 2: 运行，确认失败**

Run: `swift test --package-path Packages/GitBridgeCore --filter ApplyNonCheckedOutBranchTests`
Expected：前两个测试失败，信息为「应用需要源工作区当前 checkout 的分支与计划 source ref 一致」；worktree 测试失败，因为没有抛出 `blocked`。

- [ ] **Step 3: 修改 `applySyncLocked`**

- `let updatesCheckedOutBranch = plan.sourceSnapshot.branch == plan.target.sourceRef`。
  - 检出分支：保留现有校验 `head == selectedOID` 和 `merge --ff-only` 路径。
  - 非 createBranch 且未检出：要求 `plan.sourceSnapshot.selectedOID != nil`，作为计划时的本机 OID。
- 新增 `func requireBranchNotCheckedOutElsewhere(_ ref: String, in original: GitClient, repositoryPath: String) async throws`。解析 `git worktree list --porcelain -z` 的 `branch <ref>` 记录；ref 被检出时抛出 `.blocked([PreflightIssue(path: repositoryPath, reason: "分支 <name> 已在另一个工作树检出：<path>")])`。调用两次：备份之前一次；`mutated = true` 之前再一次。
- 未检出的分支在导入临时 ref 之后执行：
  ```
  update-ref -m "git-identity-bridge apply <planID>" <sourceRef> <candidate> <plannedOID>
  ```
  然后核验：分支 OID == candidate；`candidate^{tree}` == object.tree；inspection 的 issues 为空；`snapshot.branch`、`head`、`indexDigest`、`configDigest` 与 `plan.sourceSnapshot` 相同。checkpoint 的写法与 ff 路径一致（operation `"apply"`，未启用目标同样走 `activateImportedBranchTarget`）。
- 任务说明和恢复记录的文字写成「已更新未检出分支 <name>；当前分支与工作文件未改动」。
- 失败处理沿用现有的 `mutated` 和 not-applied / needs-review 逻辑，不自动回滚。

- [ ] **Step 4: 运行通过，并回归相关测试**

Run: `swift test --package-path Packages/GitBridgeCore --filter "ApplyNonCheckedOutBranchTests|ProtectionRecoveryTests|RemoteBranchSync"`
Expected：0 failures。

- [ ] **Step 5: 更新 DESIGN.md §11**

在「应用前再次核对…」这一段后面补一段：未检出的分支在导入候选之后，先确认它没有被任何 linked worktree 检出，再用 `git update-ref refs/heads/<branch> <candidate> <计划时 OID>` 带旧值原子更新；核验分支 OID、HEAD、index、config、工作区状态都没有变化。当前检出的分支仍然用 `merge --ff-only`。

- [ ] **Step 6: 提交**

```bash
git add Packages/GitBridgeCore DESIGN.md && git commit -m "feat: apply sync results to branches that are not checked out"
```

---

### Task 2: 结构化的发布失败原因（§7.6）

**Files:**
- Modify: `Sources/GitBridgeCore/Publishing.swift:26-32, 66-167`
- Create: `Tests/GitBridgeCoreTests/PlanningFailureKindTests.swift`

**Interfaces:**
- Produces：
  ```swift
  public enum PlanningFailureKind: String, Codable, Sendable {
      case remoteAhead, localHistoryChanged, remoteHistoryChanged, baselineMissing, authentication, other
  }
  // PlanningFailure 新增：
  public var kind: PlanningFailureKind? = nil
  ```

- [ ] **Step 1: 写失败测试**

```swift
func testDivergedRemoteIsRemoteAhead() async throws
    // 发布 → 协作者推送 main → 本机提交 → preparePublish
    // XCTAssertEqual(batch.failures.first?.kind, .remoteAhead)
    // XCTAssertEqual(batch.failures.first?.canReplaceHistory, true)
func testLocalResetIsLocalHistoryChanged() async throws
    // 至少有 2 个提交时发布 → 本机 reset --hard HEAD~1 → 再提交 → kind == .localHistoryChanged
func testRemoteForcePushIsRemoteHistoryChanged() async throws
    // 协作者 commit --amend 后 push --force → kind == .remoteHistoryChanged
func testUnreadableRemoteIsAuthentication() async throws
    // 发布后把 remoteA 目录移走 → kind == .authentication
func testKindIsOmittedFromJSONWhenNil() throws {
    let failure = PlanningFailure(id: UUID(), targetID: UUID(), targetName: "t", reason: "r")
    XCTAssertFalse(String(decoding: try Codec.encode(failure), as: UTF8.self).contains("\"kind\""))
    let legacy = #"{"id":"\#(UUID().uuidString)","targetID":"\#(UUID().uuidString)","targetName":"t","reason":"r"}"#
    XCTAssertNil(try Codec.decode(PlanningFailure.self, Data(legacy.utf8)).kind)
}
```

- [ ] **Step 2: 运行，确认失败**（编译错误：`PlanningFailure` 没有 `kind`）

- [ ] **Step 3: 实现**

在 `preparePublishLocked` 的每轮循环里声明 `var kind: PlanningFailureKind?`，在已有的抛错位置之前赋值：
- `validateCanonicalContinuity`：`.stale` 对应 `.localHistoryChanged`，`.mapping` 对应 `.baselineMissing`。
- 「已确认发布提交的对象库丢失」对应 `.baselineMissing`。
- `observed != checkpoint.remoteHead`：observed 是 checkpoint 的后代时为 `.remoteAhead`，否则为 `.remoteHistoryChanged`。
- `ssh.prepare` 和第一次 `remoteHead` 调用各自用 `do/catch` 包一层，失败时为 `.authentication`。
- catch 里构造失败记录时使用 `kind ?? .other`。

`kind` 靠 Codable 合成的 `encodeIfPresent` 在 nil 时省略。

- [ ] **Step 4: 运行通过**

Run: `swift test --package-path Packages/GitBridgeCore --filter "PlanningFailureKindTests|HistoryReplacementTests|BridgeFlowTests"`，0 failures。

- [ ] **Step 5: 提交** `git commit -m "feat: classify publish planning failures"`

---

### Task 3: 交接模型、规则展开、电脑档案与默认值（§7.1）

**Files:**
- Create: `Sources/GitBridgeCore/HandoffModels.swift`、`Sources/GitBridgeCore/HandoffConfiguration.swift`
- Modify: `Sources/GitBridgeCore/Models.swift`（`Codec.derivedUUID`）、`Sources/GitBridgeCore/SyncAnalysis.swift:138-144`
- Modify: `Sources/GitBridgeCore/Persistence.swift`（新增 `deletePlans(ids:)`）
- Create: `Tests/GitBridgeCoreTests/HandoffModelTests.swift`

**Interfaces:**
- Produces（全部 `public`，`Codable, Hashable, Sendable`）：
  ```swift
  public enum HandoffScope { case project(UUID), repository(UUID); public var key: String }  // "project:<UUID>" / "repository:<UUID>"
  public enum RestoreMode {
      case localDefault, reverseMapping, preserve, identity(Identity)
      case explicit(author: IdentityTransform, committer: IdentityTransform)  // 旧组归类：原样保留导入规则
  }
  public enum BranchMode: String { case all, selected }
  public struct HandoffSettings {
      public var author: Identity; public var committer: Identity?   // nil = 同作者
      public var restore: RestoreMode; public var urlTemplate: String; public var ssh: SSHProfile
      public static let repositoryNamePlaceholder = "{repoName}"
      public func validate() throws
      public func expandURL(repositoryName: String) -> String?      // 模板为空时返回 nil
  }
  public struct PeerProfile: Identifiable {
      public var id: UUID; public var name: String; public var initial: HandoffSettings
      public var extraIdentities: [Identity]; public var bindings: [HandoffBinding]
      public init(id: UUID = UUID(), name: String, initial: HandoffSettings, extraIdentities: [Identity] = [], bindings: [HandoffBinding] = [])
      public func validate() throws
      public func binding(for repositoryID: UUID) -> HandoffBinding?
  }
  public struct HandoffDefaults { public var scope: HandoffScope; public var peerID: UUID; public var settings: HandoffSettings }
  public struct HandoffBinding {
      public var groupID: UUID; public var repositoryID: UUID
      public var urlFollowsDefault: Bool; public var identityFollowsDefault: Bool; public var sshFollowsDefault: Bool
      public var restore: RestoreMode?            // nil = 跟随默认
      public var branchMode: BranchMode; public var ignoredRemoteBranches: [String]
  }
  public struct HandoffExportRules {
      public var author: IdentityTransform; public var committer: IdentityTransform; public var coAuthors: CoAuthorTransform
      public init(author: IdentityTransform, committer: IdentityTransform, coAuthors: CoAuthorTransform = .preserve)
      public init(_ rules: IdentityRules)
  }
  public struct HandoffRepositoryDraft {
      public var repositoryID: UUID; public var participates: Bool; public var branchMode: BranchMode
      public var selectedBranches: [String]           // 只在 .selected 时使用
      public var remoteBranchNames: [String: String]  // sourceRef → targetRef，只记录与原名不同的分支
      public var url: String?; public var exportRules: HandoffExportRules?; public var restore: RestoreMode?
      public var importCoAuthors: CoAuthorTransform; public var ssh: SSHProfile?; public var ignoredRemoteBranches: [String]
      // init 中除 repositoryID 外都有默认值：participates true、.selected、[]、[:]、nil、nil、nil、.preserve、nil、[]
  }
  // 内部：
  extension Codec { static func derivedUUID(_ text: String) -> UUID }   // 与现有 remoteBranchDiscoveryPlanID 的字节算法相同
  extension IdentityTransform { func reversed() throws -> IdentityTransform }
  enum HandoffRules { static func make(defaults: HandoffSettings, draft: HandoffRepositoryDraft, repository: RepositoryRecord) throws -> IdentityRules }
  extension BridgeStore { func deletePlans(ids: [UUID]) throws }
  // BridgeEngine（public）：
  func peers() async throws -> [PeerProfile]                         // 按名称排序
  func savePeer(_ peer: PeerProfile) async throws -> PeerProfile
  func deletePeer(_ id: UUID) async throws
  func handoffDefaults(scope: HandoffScope, peerID: UUID) async throws -> HandoffDefaults
  func repositories(in scope: HandoffScope) async throws -> [RepositoryRecord]   // 按名称排序
  func handoffScope(of repositoryID: UUID) async throws -> HandoffScope
  ```

- [ ] **Step 1: 写失败测试**（纯规则测试不需要 Git；电脑档案测试使用 `GitFixture.make()`）

```swift
func testDerivedUUIDMatchesDiscoveryIDsAndIsVersion5() {
    let g = UUID()
    XCTAssertEqual(Codec.derivedUUID("remote-branch-discovery:\(g.uuidString)"), BridgeEngine.remoteBranchDiscoveryPlanID(g))
    XCTAssertEqual(Array(Codec.derivedUUID("x").uuidString)[14], "5")
}
func testRestoreModesExpandToImportRules() throws {
    // repo：localAuthor = L，localCommitter = C；defaults：author = B
    // .localDefault → importAuthor .unify(L)，importCommitter .unify(C)
    // .preserve → 两项都是 .preserve
    // .identity(X) → 两项都是 .unify(X)
    // .explicit(a, c) → a, c
    // 导出 mapping [P→Q] 下的 .reverseMapping → importAuthor .mapping([Q→P])
    // 跟随默认的导出 → author .unify(B)，committer .unify(defaults.committer ?? B)，coAuthors .preserve
    // XCTAssertThrows：导出为 .unify 时选 .reverseMapping；两个身份映射到同一个目标时反向；
    //                  localAuthor 为 nil 时选 .localDefault
}
func testSettingsValidation() throws
    // 以下情况都抛错：作者为空；restore 为 .reverseMapping；
    // 模板展开结果被 TargetURL.parse 拒绝（如 "ext::sh {repoName}"、"relative/{repoName}"）；
    // ssh 为 .fixed 但没有 keyPath。
    // 空模板合法，expandURL 返回 nil。
func testPeerNamesAreUniqueAndBindingsArePreservedOnSave() async throws
    // savePeer 拒绝与已有名称大小写不同的重名
    // savePeer 传入的 bindings 被忽略，以存储为准（防止旧副本覆盖新绑定）
func testDefaultsAreCopiedFromPeerUntilSaved() async throws
    // handoffDefaults(.repository(f.repository.id), peer.id).settings == peer.initial
    // 且 store.plans(HandoffDefaults.self, kind: "handoff-defaults") 为空
func testRepositoryScope() async throws
    // 未分组仓库：handoffScope(of:) == .repository(id)，repositories(in:) == [repo]
    // 加入项目后：handoffScope(of:) == .project(pid)，repositories(in: .repository(id)) 抛出 invalid
func testDeletePeerRefusesWhileBound() async throws   // 通过 store 直接写入一个带 binding 的 PeerProfile
```

- [ ] **Step 2: 运行，确认失败**（编译错误：缺少这些类型）

- [ ] **Step 3: 实现**

- `HandoffSettings.validate()`：作者用 `Identity.validate`；`committer?.validate()`；`restore != .reverseMapping`；`.identity` / `.explicit` 内部身份逐个校验；模板非空时，展开 `"repo"` 后交给 `TargetURL.parse`；`.fixed` 模式要求 `keyPath != nil`。
- `PeerProfile.validate()`：名称 trim 后 1–120 个字符，不含控制字符；`initial.validate()`；`extraIdentities` 逐个校验；bindings 中 repositoryID 和 groupID 都不重复。
- `IdentityTransform.reversed()`：`.preserve` 原样返回；`.mapping` 交换 from 和 to，要求 to 唯一；`.unify` 抛出 invalid。
- 存储：
  - 电脑档案为 kind `"peer-profile"`，id = `peer.id`。
  - 默认值为 kind `"handoff-defaults"`，id = `Codec.derivedUUID("handoff-defaults:\(scope.key):\(peerID)")`。
- `savePeer` 持 `"configuration"` 锁：先 validate，再检查名称唯一（不分大小写）；bindings 取已存储的值（新电脑为空），然后保存。
- `deletePeer` 在 bindings 非空时抛出 invalid；否则删除电脑行，以及 peerID 相同的全部 `handoff-defaults` 行（解码后筛选）。
- `remoteBranchDiscoveryPlanID` 改为调用 `Codec.derivedUUID`，输出不变。

- [ ] **Step 4: 运行通过**

Run: `--filter "HandoffModelTests|RemoteBranchSyncRegressionTests"`，0 failures。

- [ ] **Step 5: DESIGN.md §7（关键数据结构）补一段**：PeerProfile、HandoffDefaults、HandoffBinding 的含义及对应的 plans kind。

- [ ] **Step 6: 提交** `git commit -m "feat: add handoff models, restore rules and peer profiles"`

---

### Task 4: 交接设置落地为发布目标（§7.2）

**Files:**
- Modify: `Sources/GitBridgeCore/HandoffModels.swift`（`HandoffLanding`）、`Sources/GitBridgeCore/HandoffConfiguration.swift`
- Modify: `Sources/GitBridgeCore/BridgeEngine.swift:68-110`（拆分 `saveTargets`）
- Modify: `Sources/GitBridgeCore/Persistence.swift`（`StoredPlan`、`saveConfiguration`）
- Create: `Tests/GitBridgeCoreTests/GitFixture+Handoff.swift`、`Tests/GitBridgeCoreTests/HandoffConfigurationTests.swift`

**Interfaces:**
- Consumes：Task 3 的全部类型、`HandoffRules.make`、`peers()`、`handoffDefaults`、`repositories(in:)`。
- Produces：
  ```swift
  public struct HandoffSaveResult: Codable, Sendable { public var targets: [PublishTarget]; public var migrationRepositoryIDs: [UUID] }
  // BridgeEngine（public）：
  func saveHandoff(scope: HandoffScope, peerID: UUID, defaults: HandoffDefaults, repositories: [HandoffRepositoryDraft]) async throws -> HandoffSaveResult
  func handoffDraft(repositoryID: UUID, peerID: UUID) async throws -> HandoffRepositoryDraft
  // 内部：
  func validateTargetDrafts(_ proposed: [PublishTarget]) async throws     // saveTargets 加锁之前的校验
  func resolveTargets(_ proposed: [PublishTarget]) async throws -> [PublishTarget]   // saveTargets 锁内的计算，不写入
  enum HandoffLanding {
      struct Result { var binding: HandoffBinding?; var targets: [PublishTarget] }
      static func make(repository: RepositoryRecord, peer: PeerProfile, defaults: HandoffSettings, draft: HandoffRepositoryDraft,
                       enabledSourceRefs: Set<String>, existing: [PublishTarget]) throws -> Result
  }
  struct StoredPlan: Sendable { let id: UUID; let kind: String; let json: Data; init<T: Encodable>(_ value: T, id: UUID, kind: String) throws }
  extension BridgeStore { func saveConfiguration(repository: RepositoryRecord? = nil, targets: [PublishTarget], plans: [StoredPlan]) throws }  // 单个事务
  // 测试夹具（GitFixture+Handoff.swift）：
  var bAuthor: Identity                        // Identity(name: "B Dev", email: "dev@b.test")
  func addSource(_ name: String) async throws -> RepositoryRecord   // init、身份配置与 make() 相同、一个提交、addRepository
  func bTemplate() -> String                   // "\(root.path)/B/{repoName}.git"
  func bRemote(_ repository: RepositoryRecord) async throws -> URL  // 按需创建 bare 仓库 "<root>/B/<name>.git"
  func makePeer(name: String = "B 电脑") async throws -> PeerProfile // author bAuthor、restore .localDefault、bTemplate()
  func handedOffProject(extra: [String] = [], branches: [String] = ["refs/heads/main"], publish: Bool = true) async throws
      -> (project: ProjectRecord, peer: PeerProfile, repositories: [RepositoryRecord])
      // 项目包含 fixture 仓库和 extra；每个仓库创建 bRemote；按 .selected branches 调用 saveHandoff；
      // publish 为 true 时，用 preparePublish + executePublish 断言全部成功
  func collaboratorCommit(_ repository: RepositoryRecord, branch: String = "main", file: String, content: String) async throws -> String
      // clone B，切换或新建分支，以 bAuthor 身份提交，推送 HEAD:refs/heads/<branch>，返回 B 上的 OID
  func fingerprint(_ directory: URL) async throws -> String
      // sourceFingerprint() 的通用版本：refs、local config、index、工作文件；sourceFingerprint() 改为调用它
  ```

- [ ] **Step 1: 写失败测试**

```swift
func testSaveHandoffLandsOneGroupPerRepositoryWithExpandedRules() async throws {
    let (project, peer, repos) = try await f.handedOffProject(extra: ["前端 仓库"], publish: false)
    for repo in repos {
        let targets = try await f.engine.store.targets(repositoryID: repo.id)
        XCTAssertEqual(targets.count, 1); let t = targets[0]
        XCTAssertEqual(t.url, try await f.bRemote(repo).path)
        XCTAssertEqual(t.rules.author, .unify(f.bAuthor)); XCTAssertEqual(t.rules.committer, .unify(f.bAuthor))
        XCTAssertEqual(t.rules.importAuthor, .unify(f.localAuthor)); XCTAssertEqual(t.rules.importCommitter, .unify(f.localCommitter))
        XCTAssertEqual(t.name, peer.name); XCTAssertTrue(t.enabled)
        let binding = try XCTUnwrap(try await f.engine.peers()[0].binding(for: repo.id))
        XCTAssertEqual(binding.groupID, t.groupID)
        XCTAssertTrue(binding.urlFollowsDefault && binding.identityFollowsDefault && binding.sshFollowsDefault && binding.restore == nil)
    }
    XCTAssertEqual(try await f.engine.store.plans(HandoffDefaults.self, kind: "handoff-defaults").map(\.scope), [.project(project.id)])
}
func testConflictingDestinationsWriteNothing() async throws
    // 两个仓库都用 url 覆盖，指向同一个 bare 仓库 → BridgeError.invalid
    // 检查之后没有写入：targets 为空、bindings 为空、没有 defaults 行
    // 再测一次：与另一个项目里已有的启用目标冲突 → 同样抛错
func testBranchModesAndRenames() async throws
    // 仓库有 main 和 develop。
    // .all 且 remoteBranchNames [develop → dev] → 两个启用目标，develop 的 targetRef 为 refs/heads/dev
    // 改成 .selected [main] → develop 目标 enabled == false，且 epochID 不变
    // .selected 里包含不存在的分支 → invalid
func testUnchangedSaveKeepsEpochsAndReportsMigrations() async throws
    // 已发布后用同样的草稿再保存一次：每个 target 的 epochID 都不变，migrationRepositoryIDs 为空
    // 改 defaults.author 后保存：epochID 改变，migrationRepositoryIDs == 全部仓库
func testOverridesAreKeptWhenDefaultsChange() async throws
    // 仓库 2 设了 exportRules 覆盖；改 defaults.author 后保存：仓库 2 的 author 不变，仓库 1 改变；
    // binding.identityFollowsDefault 分别为 true / false
func testNonParticipatingRepositoryDisablesItsTargetsButKeepsBaseline() async throws
    // 发布后设 participates false：targets 全部禁用；checkpoint 和 mappings 不变；binding 仍在
func testTemplateExpansionWithSpacesAndInvalidURLs() async throws   // Review Focus 1
    // fixture 仓库「源 工作区」使用本地模板 → url 以 "/B/源 工作区.git" 结尾
    // 模板 "https://b.example/team/{repoName}.git" → saveHandoff 抛错，信息包含 "源 工作区"，且没有写入
func testHandoffDraftReflectsStoredState() async throws
    // 没有 binding：participates、.selected、selectedBranches == [当前检出分支]
    // 保存后读回的 draft 与保存时的草稿逐字段相同
```

- [ ] **Step 2: 运行，确认失败**

- [ ] **Step 3: 实现**

- **拆分 `saveTargets`**：把锁外的循环提取为 `validateTargetDrafts`，把锁内除写入以外的部分（补 fingerprint、bump epoch、合并后的同组检查）提取为 `resolveTargets`。`saveTargets` 改为：`validateTargetDrafts` → `withLocks { resolveTargets → store.saveTargets }`，行为不变。
- **`BridgeStore.saveConfiguration`**：在一个事务里依次写入可选的 repository、targets（每个 target 连同 `MappingEpoch(target:)`，复用 `saveTargets` 的单行写法，提取为不开事务的 `writeTargetRows`），以及 `plans` 行。
- **`HandoffLanding.make`**：
  ```
  binding = peer.binding(for: repo.id)
  groupID = binding?.groupID ?? UUID()
  participates == false:
      没有 binding → (nil, [])
      有 binding → (binding, existing 全部 enabled = false)
  enabledSourceRefs 为空 → invalid("请为 <仓库> 至少选择一个分支")
  url   = draft.url ?? defaults.expandURL(repo.name) ?? invalid("请填写 <仓库> 在 B 上的地址")
          TargetURL.parse 失败时错误前缀为仓库名
  rules = HandoffRules.make(...)
  ssh   = draft.ssh ?? defaults.ssh
  existing 中的每个成员：
      name = peer.name；url、ssh、groupID 赋新值
      rules 赋新值，但 rules.version 保持成员原来的值（否则版本号不同就会误触发 epoch bump）
      sourceRef ∈ enabledSourceRefs → enabled = true，targetRef = remoteBranchNames[sourceRef] ?? sourceRef
      否则 → enabled = false，targetRef 不变
  enabledSourceRefs 中没有成员的分支 → 新建 PublishTarget(enabled: true, groupID: groupID)
  binding = HandoffBinding(groupID, repo.id,
                           urlFollowsDefault: draft.url == nil,
                           identityFollowsDefault: draft.exportRules == nil,
                           sshFollowsDefault: draft.ssh == nil,
                           restore: draft.restore, branchMode: draft.branchMode,
                           ignoredRemoteBranches: draft.ignoredRemoteBranches)
  ```
- **`saveHandoff`**：
  1. 校验 `defaults.scope == scope`、`defaults.peerID == peerID`、`defaults.settings.validate()`；草稿覆盖的仓库集合必须正好等于 `repositories(in: scope)`。
  2. 每个仓库只读执行 `localBranchHeads`，计算 enabledSourceRefs：`.all` 取全部本机分支；`.selected` 取 `selectedBranches`，其中每个分支要么在本机存在，要么已有成员。
  3. 调用 `HandoffLanding.make`，再对全部目标调用 `validateTargetDrafts`。
  4. `withLocks(范围内仓库的 common dir + "configuration")`：
     - 重新读取电脑档案，检查 groupID 没有被其他电脑绑定。
     - 启用目标的 `normalized(url)#targetRef` 必须在本批内唯一，也不能与本批以外的任何启用目标重复。
     - 调用 `resolveTargets`。
     - 计算 migrationRepositoryIDs：有 checkpoint 的成员中，导出身份、规范化 URL 或 targetRef 变化了的仓库。
     - 用 `saveConfiguration` 一次写入 targets、电脑档案行（替换范围内各仓库的 binding）、defaults 行。
- **`handoffDraft`**：
  - 有 binding：从组成员反推草稿。跟随默认的项填 nil；`selectedBranches` 取启用成员；`remoteBranchNames` 只取与原名不同的；`importCoAuthors` 取主成员的值。
  - 没有 binding：只读执行 `symbolic-ref -q HEAD` 得到当前分支作为默认选择。

- [ ] **Step 4: 运行通过并回归**

Run: `--filter "HandoffConfigurationTests|TargetConfigurationTests|BridgeFlowTests"`，0 failures。

- [ ] **Step 5: 提交** `git commit -m "feat: land handoff settings as publish target groups"`

---

### Task 5: 重新落地的触发与仓库换范围（§7.2、§6.13）

**Files:**
- Modify: `Sources/GitBridgeCore/HandoffConfiguration.swift`、`Sources/GitBridgeCore/BridgeEngine.swift:52-56`（`saveRepository`）、`Sources/GitBridgeCore/Projects.swift`、`Sources/GitBridgeCore/Persistence.swift:315-360`
- Modify: `Tests/GitBridgeCoreTests/HandoffConfigurationTests.swift`

**Interfaces:**
- Consumes：`HandoffLanding.make`、`handoffDraft`、`resolveTargets`、`saveConfiguration`。
- Produces：
  ```swift
  public struct HandoffScopeUsage: Codable, Hashable, Sendable {
      public var scope: HandoffScope; public var repositoryIDs: [UUID]; public var followingRepositoryIDs: [UUID]; public var hasStoredDefaults: Bool
  }
  // BridgeEngine（public）：
  func handoffScopes(peerID: UUID) async throws -> [HandoffScopeUsage]
  func applyPeerDefaults(peerID: UUID, to scopes: Set<HandoffScope>) async throws -> HandoffSaveResult
  // saveRepository、saveProject、assignRepositories、removeProject 的签名不变，行为扩展
  ```
  设计文档写的是 `savePeer(_:applyToFollowingScopes:)`。这里拆成 `savePeer` 和 `applyPeerDefaults` 两个调用（我的决定）：保存电脑档案只写一行；「同时更新」要重新落地并持有多个仓库锁，分开以后，失败不会影响电脑档案本身的保存。

- [ ] **Step 1: 写失败测试**

```swift
func testPeerChangesDoNotTouchExistingScopesUnlessApplied() async throws
    // 发布后 savePeer 改 initial.author：defaults 行和所有 target 都不变
    // handoffScopes(peerID:) 列出该项目，followingRepositoryIDs == 全部仓库
    // applyPeerDefaults(peerID:to: [.project]) 后：defaults.settings == 新的 initial，跟随的 target 改用新作者，
    // 返回的 migrationRepositoryIDs == 全部仓库
func testLocalIdentityChangeRelandsLocalDefaultRestoreAndNextSendStaysIncremental() async throws {
    // 交接并发布后：saveRepository(localAuthor = N, localCommitter = M)
    // target.rules.importAuthor == .unify(N)；epochID 改变；export 规则不变
    // 本机新提交 → preparePublish → plans[0].mode == .incremental
    // 协作者提交 → analyzeSync → 恢复后的作者 == N
}
func testClearingLocalIdentityIsRejectedWhileRestoreDependsOnIt() async throws
    // localAuthor 设为 nil → invalid；仓库记录和 targets 都不变
func testMovingRepositoryKeepsTargetsAndMarksDifferingValuesAsOverrides() async throws
    // P1 和 P2 两个项目的默认值作者不同、模板相同；把仓库从 P1 移到 P2
    // targets 的 semanticFingerprint 不变
    // binding：identityFollowsDefault false，urlFollowsDefault true
    // restore 方式不同时，binding.restore == P1 的方式
    // removeProject(P2) 后仓库变为未分组，同样按上述规则调整
```

- [ ] **Step 2: 运行，确认失败**

- [ ] **Step 3: 实现**

- **内部 `relandLocked(repositories:peer:defaults:) throws -> [PublishTarget]`**：调用方已持有锁。对每个有 binding 的仓库，以 `handoffDraft` 作为草稿，enabledSourceRefs 取当前启用成员，用新的 defaults 调用 `HandoffLanding.make`。这里不新增分支：「全部」模式的补建只在 `saveHandoff` 和 `prepareSend` 里做。
- **`applyPeerDefaults`**：在相关仓库加 `"configuration"` 锁下，每个 scope 的默认值改为 `HandoffDefaults(scope, peerID, peer.initial)`，然后调用 `relandLocked`、`resolveTargets`，最后用 `saveConfiguration` 写入 targets 和 defaults 行。
- **`saveRepository`**：锁改为 `[commonDirectory, "configuration"]`。只对有效还原方式（`binding.restore ?? defaults.restore`）为 `.localDefault` 的 binding 调用 `relandLocked`，传入新的 repository 记录。新身份为 nil 时，`HandoffRules` 抛出 invalid。最后用 `saveConfiguration(repository:targets:plans: [])` 一次写入。
- **换范围**：`saveProject`、`assignRepositories`、`removeProject` 在写入前计算每个仓库的旧范围和新范围。对每个范围变化的仓库、每台有 binding 的电脑：
  - 设 old = `handoffDefaults(旧范围)`，new = `handoffDefaults(新范围)`，primary 为组内第一个启用成员（没有就取第一个成员）。
  - URL：`new.expandURL(repo.name) != primary.url` 时，`urlFollowsDefault = false`。
  - 身份：`primary.rules.author != .unify(new.author)`，或 committer 不等于 `.unify(new.committer ?? new.author)` 时，`identityFollowsDefault = false`。
  - SSH：mode、keyPath、useSystemSSH 任一不同时，`sshFollowsDefault = false`。
  - 还原：`binding.restore == nil` 且 `old.restore != new.restore` 时，`binding.restore = old.restore`。

  修改后的电脑档案行与项目归属写在同一个事务里：给 `BridgeStore.saveProject`、`assignRepositories`、`removeProject` 增加带 `plans: [StoredPlan]` 的内部重载，原有 public 方法以 `plans: []` 调用它。target 不动，epoch 不变。
- **`handoffScopes`**：取「该电脑有 defaults 行的范围」与「它的 binding 所在仓库的范围」的并集。至少有一项跟随默认（三个 follows 标记任一为 true，或 `restore == nil`）的仓库，计入 followingRepositoryIDs。

- [ ] **Step 4: 运行通过并回归**

Run: `--filter "HandoffConfigurationTests|ProjectPreviewTests|ImportIdentityTests"`，0 failures。

- [ ] **Step 5: 提交** `git commit -m "feat: re-land handoff targets on default and local identity changes"`

---

### Task 6: 旧数据归类（§6.10）

**Files:**
- Modify: `Sources/GitBridgeCore/HandoffConfiguration.swift`
- Create: `Tests/GitBridgeCoreTests/LegacyClassificationTests.swift`

**Interfaces:**
- Produces：
  ```swift
  public struct LegacyTargetGroup: Codable, Hashable, Identifiable, Sendable {
      public var groupID: UUID; public var repositoryID: UUID; public var name: String; public var url: String
      public var branchCount: Int; public var enabledBranches: [String]; public var lastSynced: Date?
      public var id: UUID { groupID }
  }
  // BridgeEngine（public）：
  func unboundTargetGroups() async throws -> [LegacyTargetGroup]   // 仅限可见仓库；至少一个启用目标；未被任何电脑绑定
  func bindTargetGroup(groupID: UUID, to peerID: UUID) async throws
  ```

- [ ] **Step 1: 写失败测试**

```swift
func testUnboundGroupsListOnlyEnabledUnclaimedGroups() async throws
    // 旧目标已发布 → 出现在列表里，lastSynced 等于 checkpoint.updated
    // 全部禁用的组不出现；已绑定的组不出现
func testBindTargetGroupWritesOnlyTheBinding() async throws {
    // 先记录 targets、epochs、checkpoint、mappings 的 Codec.encode 结果
    // 执行 bindTargetGroup
    // 以上各项逐字节相同
    // binding：三个 follows 都是 false，restore == .explicit(author: t.rules.importAuthor, committer: t.rules.importCommitter)，branchMode .selected
    // 再绑定到另一台电脑 → invalid；同一台电脑上同一仓库的第二个组 → invalid
    // 归类后 handoffDraft 能反映原有的 URL 和规则，用这个草稿 saveHandoff 后 epoch 不变
}
```

- [ ] **Step 2: 运行，确认失败** → **Step 3: 实现**：`bindTargetGroup` 持 `"configuration"` 锁，只写电脑档案行。→ **Step 4: 运行通过**

- [ ] **Step 5: 提交** `git commit -m "feat: classify legacy target groups to peers"`

---

### Task 7: 只读状态检查（§7.3）

**Files:**
- Create: `Sources/GitBridgeCore/HandoffStatus.swift`、`Tests/GitBridgeCoreTests/HandoffStatusTests.swift`
- Modify: `Sources/GitBridgeCore/HandoffConfiguration.swift`（`deletePeer` 同时删除状态行）

**Interfaces:**
- Produces：
  ```swift
  public enum BranchHandoffState: Codable, Hashable, Sendable {
      case synced, remoteAhead(Int), localAhead(Int), diverged(remote: Int, local: Int)
      case notPublished, remoteRewritten, localRewritten, remoteDeleted, localDeleted, error(String)
  }
  public struct BranchHandoffStatus: Codable, Hashable, Sendable { public var targetID: UUID; public var sourceRef: String; public var targetRef: String; public var state: BranchHandoffState }
  public struct RepositoryHandoffStatus: Codable, Hashable, Sendable, Identifiable {
      public var repositoryID: UUID; public var groupID: UUID?            // nil = 未设置交接
      public var currentBranch: String?; public var issues: [PreflightIssue]
      public var branches: [BranchHandoffStatus]; public var newRemoteBranches: [String]; public var newLocalBranches: [String]
      public var connectionError: String?
      public var hasIncoming: Bool    // 有分支为 remoteAhead 或 diverged，或 newRemoteBranches 非空
      public var hasOutgoing: Bool    // 有分支为 localAhead、notPublished 或 diverged，或 newLocalBranches 非空
      public var id: UUID { repositoryID }
  }
  public struct HandoffStatus: Codable, Hashable, Sendable {
      public var scope: HandoffScope; public var peerID: UUID; public var checkedAt: Date; public var repositories: [RepositoryHandoffStatus]
      public var incomingCount: Int; public var outgoingCount: Int   // hasIncoming / hasOutgoing 的仓库数
  }
  // BridgeEngine（public）：
  func handoffStatus(scope: HandoffScope, peerID: UUID, progress: ProgressSink? = nil) async throws -> HandoffStatus
  func savedHandoffStatus(scope: HandoffScope, peerID: UUID) async throws -> HandoffStatus?
  func savedHandoffStatuses() async throws -> [HandoffStatus]
  // 内部（Task 8、9 使用）：
  func repositoryStatus(_ repository: RepositoryRecord, peer: PeerProfile) async -> RepositoryHandoffStatus
  ```

- [ ] **Step 1: 写失败测试**

```swift
func testAheadDivergedAndNewBranchesWithoutTouchingSources() async throws {
    let (project, peer, repos) = try await f.handedOffProject(extra: ["前端 仓库"])
    let before = try await repos.asyncMap { try await f.fingerprint(URL(fileURLWithPath: $0.path)) }
    _ = try await f.collaboratorCommit(repos[0], file: "b1.txt", content: "1\n")
    _ = try await f.collaboratorCommit(repos[0], file: "b2.txt", content: "2\n")
    _ = try await f.commit(at: URL(fileURLWithPath: repos[1].path), file: "a.txt", content: "a\n")
    _ = try await f.collaboratorCommit(repos[1], branch: "feature", file: "f.txt", content: "f\n")
    let status = try await f.engine.handoffStatus(scope: .project(project.id), peerID: peer.id)
    let byID = Dictionary(uniqueKeysWithValues: status.repositories.map { ($0.repositoryID, $0) })
    XCTAssertEqual(byID[repos[0].id]?.branches.map(\.state), [.remoteAhead(2)])
    XCTAssertEqual(byID[repos[1].id]?.branches.map(\.state), [.localAhead(1)])
    XCTAssertEqual(byID[repos[1].id]?.newRemoteBranches, ["refs/heads/feature"])
    XCTAssertEqual(status.incomingCount, 2); XCTAssertEqual(status.outgoingCount, 1)
    let after = try await repos.asyncMap { try await f.fingerprint(URL(fileURLWithPath: $0.path)) }
    XCTAssertEqual(after, before)
    let saved = try await f.engine.savedHandoffStatus(scope: .project(project.id), peerID: peer.id)
    XCTAssertEqual(saved, status)
    // 在 repos[0] 本机再提交一次 → 该分支为 .diverged(remote: 2, local: 1)
}
func testRewrittenDeletedAndLocallyResetBranches() async throws
    // B 上 force push → .remoteRewritten；B 上删除分支 → .remoteDeleted
    // 本机删除未检出的已交接分支 → .localDeleted
    // 本机 reset 后再提交 → .localRewritten
func testUnreachableRemoteOnlyAffectsItsRepository() async throws
    // 移走一个仓库的 B 目录：该仓库 connectionError != nil，分支状态为 .error；另一个仓库正常
func testIgnoredAndStoppedBranchesAreNotCounted() async throws
    // 通过 saveHandoff 草稿设置 ignoredRemoteBranches → 该分支不出现在 newRemoteBranches
    // 用 saveTargets 停用一个有 checkpoint 的目标（等同于停止交接）→ 它不在 branches 里，B 上的更新也不计入
func testNotHandedOffRepositoryReportsLocalStateOnly() async throws
    // 没有 binding：groupID 为 nil，branches 为空，currentBranch 和 issues 照常（例如未提交文件）
func testSameNameBranchOnBothSidesIsIncoming() async throws          // Review Focus 4
    // .all 模式；A 本机新建 feature，B 也推了 feature（都没有基线）
    // newRemoteBranches 含 feature；newLocalBranches 不含；branches 里没有 feature 的 notPublished
func testDetachedHeadStatus() async throws                         // Review Focus 2
    // switch --detach → currentBranch == nil；分支状态照常计算（例如 B 新提交仍为 .remoteAhead(1)）
```

- [ ] **Step 2: 运行，确认失败**

- [ ] **Step 3: 实现**

- **仓库级**：`inspector.inspect(record, includeHistory: false, includeDetails: false)`。其中 record 的 `sourceRef` 换成当前检出分支；detached 时换成第一个在本机存在的启用目标分支。issues 取 inspection 的 issues 加上 capabilities 转成的 PreflightIssue。inspect 抛错时只记录一条 issue，分支为空。
- **远端**：每个组只执行一次 `remoteHeads(url:git:)`，git 为 `diagnostics/<groupID>-heads.git`，认证来自组内第一个启用成员的 `ssh.prepare`。失败时设置 `connectionError`，所有分支为 `.error(msg)`。
- **分支**（只看启用的成员），本机 tip 来自 `localBranchHeads`：
  ```
  无 checkpoint：B 上有同名 ref → 归入 newRemoteBranches（不进 branches）；否则 .notPublished
  本机没有 sourceRef → .localDeleted
  canonicalAnchor 或 localHeadAtSync 不是本机 tip 的祖先（isAncestor 抛错也算）→ .localRewritten
  local = rev-list --count <canonicalAnchor>..<tip>    // 从 anchor 算：合并产生的提交也算待交出
  B 上没有 targetRef → .remoteDeleted
  B 上 OID == checkpoint.remoteHead → remote = 0
  否则 → fetch 到 publishURL(target, epochID: checkpoint.epochID) 的 refs/bridge/status/<UUID>；
         不是后代 → .remoteRewritten；是后代 → remote = rev-list --count；用完 update-ref -d 删除临时 ref
  按 (remote, local) 分为 synced / remoteAhead / localAhead / diverged
  ```
- **newRemoteBranches**：B 上的 ref 满足以下条件即算新分支：没有被忽略；组内没有 targetRef 相同且带 checkpoint 的成员（停止交接的成员有 checkpoint，所以自然被排除）。
- **newLocalBranches**：仅限 `.all` 模式。本机分支满足以下条件即算新分支：组内没有 sourceRef 相同的成员；B 上没有同名 ref。
- 访问 publish.git 时，每个仓库持有自己的 `[commonDirectory]` 锁，按仓库名顺序逐个处理。每处理完一个仓库发出 `ProgressEvent(stage: "交接检查", message: repo.name, fraction: done/total)`。
- **持久化**：kind `"handoff-status"`，id = `Codec.derivedUUID("handoff-status:\(scope.key):\(peerID)")`。`deletePeer` 同时删除 peerID 相同的状态行。

- [ ] **Step 4: 运行通过** `--filter HandoffStatusTests`，0 failures。

- [ ] **Step 5: 提交** `git commit -m "feat: read-only handoff status per project and peer"`

---

### Task 8: 批量取回（§7.4）

**Files:**
- Create: `Sources/GitBridgeCore/HandoffReceive.swift`、`Tests/GitBridgeCoreTests/HandoffReceiveTests.swift`
- Modify: `Sources/GitBridgeCore/SyncAnalysis.swift`（`analyzeBranchForBatch`）、`DESIGN.md` §10

**Interfaces:**
- Consumes：`repositoryStatus`、`analyzeRemoteBranch(donorTargetID:remoteRef:localRef:selectedRepositoryIDs:progress:)`、`applySync`、`readResolvedConflict(planID:)`、`isolatedMergeDirectory(planID:)`。
- Produces：
  ```swift
  public struct ReceiveBranchKey: Codable, Hashable, Sendable { public var repositoryID: UUID; public var remoteRef: String }
  public struct ReceiveItem: Codable, Hashable, Sendable, Identifiable {
      public var id: UUID                 // 分析成功时等于 planID
      public var repositoryID: UUID; public var targetID: UUID?
      public var remoteRef: String; public var localRef: String; public var isNewBranch: Bool
      public var planID: UUID?; public var failure: String?   // 有 planID 就没有 failure，反之亦然
  }
  public struct ReceiveResult: Codable, Hashable, Sendable, Identifiable {
      public enum State: String, Codable, Sendable { case applied, failed, needsRecovery, skipped }
      public var id: UUID; public var repositoryID: UUID; public var localRef: String
      public var state: State; public var detail: String; public var recoveryID: UUID?
  }
  public struct ReceiveBatch: Codable, Sendable, Identifiable {
      public var id: UUID; public var scope: HandoffScope; public var peerID: UUID; public var created: Date
      public var excluded: [UUID]; public var blocked: [PreflightIssue]     // 非空 = 整批阻断，items 为空
      public var items: [ReceiveItem]                                       // 已按合入顺序排列
      public var remoteDeletedTargetIDs: [UUID]; public var unchangedRepositoryIDs: [UUID]
      public var results: [ReceiveResult]? = nil
  }
  // BridgeEngine（public）：
  func prepareReceive(scope: HandoffScope, peerID: UUID, excluding: Set<UUID> = [], localBranchNames: [ReceiveBranchKey: String] = [:], progress: ProgressSink? = nil) async throws -> ReceiveBatch
  func reanalyzeReceive(batchID: UUID, repositoryID: UUID, localBranchNames: [ReceiveBranchKey: String] = [:], progress: ProgressSink? = nil) async throws -> ReceiveBatch
  func applyReceive(batchID: UUID, selection: Set<UUID>, progress: ProgressSink? = nil) async throws -> [ReceiveResult]
  func setRemoteBranchIgnored(repositoryID: UUID, peerID: UUID, remoteRef: String, ignored: Bool) async throws
  // 内部：
  func analyzeBranchForBatch(targetID: UUID, progress: ProgressSink?) async throws -> SyncPlan
  ```

**为什么要有 `analyzeBranchForBatch` 和固定的合入顺序：** `applySync` 合入前要用计划里记录的 `snapshots` 复核，而公开的 `analyzeSync` 会把仓库记录里的 `sourceRef` 分支也记进快照。这样一来，同一仓库先合入一个分支，后面分支的计划就会因快照过期被拒绝。为此：

- `analyzeBranchForBatch` 的预检范围只有 `[record(sourceRef: target.sourceRef)]`，其余逻辑与 `analyzeSync` 相同（共用锁与 `analyzeSyncLocked`）。
- 同一仓库内的合入顺序：rank 0 为新分支（`isNewBranch`）且未检出；rank 1 为已有分支且未检出；rank 2 为当前检出的分支（`plan.sourceSnapshot.branch == plan.target.sourceRef`）；rank 3 为没有计划的项。
- 新分支的分析把源仓库的现有分支作为基准记入快照。按这个顺序，它会在这些分支被推进之前先合入。

- [ ] **Step 1: 写失败测试**

```swift
func testFastForwardMergeAndNewBranchAcrossRepositoriesInOneBatch() async throws {
    // repos[0]：已交接 main 和 develop。B 在 main 上提交 → 快进；
    //           本机在 develop 提交、B 也在 develop 提交 → 合并（develop 未检出）
    // repos[1]：B 新建 feature → 新建分支
    let batch = try await f.engine.prepareReceive(scope: .project(project.id), peerID: peer.id)
    XCTAssertTrue(batch.blocked.isEmpty)
    XCTAssertEqual(batch.items.filter { $0.repositoryID == repos[0].id }.map(\.localRef), ["refs/heads/develop", "refs/heads/main"])
    let results = try await f.engine.applyReceive(batchID: batch.id, selection: Set(batch.items.map(\.id)))
    XCTAssertEqual(results.map(\.state), [.applied, .applied, .applied])
    // repos[0]：HEAD 在 main 上前进；develop 是两个 parent 的合并提交
    // repos[1]：feature 已存在，且其目标已启用并有 checkpoint
    // 各分支新提交的作者都是 f.localAuthor
}
func testDirtyRepositoryBlocksWholeBatchAndSkippingItLetsOthersApply() async throws
    // repos[1] 有未跟踪文件 → batch.blocked 中各项的 path == repos[1].path；items 为空
    // kind == "sync" 的任务数量不增加（说明没有做任何分析）
    // 用 excluding: [repos[1].id] 再准备 → 只剩 repos[0] 的项；合入成功；repos[1] 指纹不变
func testRewrittenBranchFailsAloneWhileOthersApply() async throws
    // repos[0] 的 main 在 B 上被 force push → 该项 failure != nil，planID == nil；repos[1] 照常合入
func testConflictMustBeResolvedBeforeApply() async throws
    // 本机和 B 修改同一文件 → outcome .conflicts
    // 选中该项时 applyReceive 抛出 invalid，且其他仓库都没有被合入
    // 在 isolatedMergeDirectory 写入解决结果并 git add → readResolvedConflict → 再合入即成功
func testBatchAndResultsSurviveRestart() async throws
    // 合入 → shutdown → 新建 BridgeEngine(root: f.state)
    // store.plan(ReceiveBatch.self, id:).results?.count == 已选数量
func testIgnoredRemoteBranchIsHiddenUntilUnignored() async throws
    // setRemoteBranchIgnored(..., ignored: true) → 没有对应的项；设回 false 后再准备 → 出现
func testCustomLocalNameForNewRemoteBranch() async throws
    // localBranchNames[(repo, refs/heads/feature)] = "refs/heads/b-feature"
    // 合入后本机有 b-feature，没有 feature
func testReanalyzeReplacesOnlyThatRepository() async throws
    // 用 saveHandoff 把 repos[0] 的 restore 改为 .identity(X)，然后 reanalyzeReceive(repos[0])
    // repos[0] 的项 planID 改变，repos[1] 的 planID 不变
    // 合入后 repos[0] 新提交的作者为 X
func testRemoteDeletedBranchIsListedNotAnalyzed() async throws
    // B 删除 develop → remoteDeletedTargetIDs == [developTarget.id]，items 里没有 develop
func testDetachedHeadReceivesThroughUpdateRef() async throws          // Review Focus 2
    // switch --detach 后取回 main 和 develop → 都是 .applied；HEAD 仍是 detached 且 OID 不变
func testStaleRecordSourceRefDoesNotBlockReceive() async throws      // Review Focus 3
    // saveRepository(sourceRef = tmp)，然后删除 tmp 分支 → prepareReceive 的 blocked 为空
func testSameNameBranchOnBothSidesIsMerged() async throws             // Review Focus 4
    // .all 模式，两台电脑都有 feature → 该项 localRef == feature、outcome 为 .mergeReady 或 .fastForward
    // 合入后 feature 目标已启用、有 checkpoint；再查状态，feature 不在 newRemoteBranches 里
func testRepositoryChangedAfterSummaryFailsAlone() async throws       // Review Focus 5
    // 准备之后在 repos[1] 的 main 上提交（工作区仍干净）
    // repos[1] 的结果为 .failed，detail 含「重新」；repos[0] 为 .applied；repos[1] 的 main 仍是用户刚提交的那个
```

- [ ] **Step 2: 运行，确认失败**

- [ ] **Step 3: 实现**

- **`prepareReceive`**：
  1. 逐个仓库调用 `repositoryStatus`，并持久化一次状态。
  2. 候选 = `hasIncoming` 的仓库减去 excluding；`unchanged` = 已绑定但没有内容可取回的仓库。
  3. 整批预检：`withLocks` 下调用 `inspector.preflight`，record 的 sourceRef 规则与 Task 7 相同。捕获到 `.blocked(issues)` 时，保存 `blocked` 并返回。
  4. 每个仓库（内部函数 `receiveItems(status:peer:localBranchNames:progress:)`）：
     - `remoteAhead` 或 `diverged` → `analyzeBranchForBatch`。
     - 新远端分支 → `analyzeRemoteBranch`：donor 取 checkpoint 最新的启用成员；localRef 依次取 `localBranchNames[key]`、组内同 targetRef 且无 checkpoint 成员的 sourceRef、remoteRef。
     - `remoteRewritten` 或 `localRewritten` → 只生成带 failure 文字的项，不做分析。
     - `remoteDeleted` → 记入 `remoteDeletedTargetIDs`。
     - 单个分析抛出 `.blocked` → 整批阻断；抛出取消 → 向上抛；其他错误 → 写入该项的 failure。
  5. 按仓库顺序和 rank 排序；保存为 kind `"receive-batch"`，id 为 batch.id。
- **`applyReceive`**：
  1. 要求 batch 没有阻断，且 selection 是「有 planID 的项」的子集。
  2. 逐项读取 SyncPlan，`canApply` 为 false 的项抛出 invalid（例如「<仓库> <分支> 还有未解决的冲突」），这一步发生在任何写入之前。
  3. 用各计划的 `records(for: snapshots)` 去重后做一次整批预检，`.blocked` 直接抛出。
  4. 按排好的顺序逐项调用 `applySync(planID:)`：task 为 succeeded 记 applied；为 failed 或抛错记 failed；为 needsRecovery 记 needsRecovery。同一仓库中某项未成功，该仓库剩下的项都记 `skipped`（detail「同仓库前一分支未成功」）。每项之前检查 `Task.isCancelled`，已取消时剩余项记 skipped（「已取消」）。
  5. 把结果写回 batch 再返回。
- **`reanalyzeReceive`**：只对该仓库重做「状态、预检、`receiveItems`」三步，替换 batch 中这个仓库的项，然后重新排序并保存。预检被阻断时设置 `batch.blocked` 后返回。
- **`setRemoteBranchIgnored`**：持 `"configuration"` 锁，更新该 binding 的 `ignoredRemoteBranches`（去重、排序）。

- [ ] **Step 4: 运行通过并回归** `--filter "HandoffReceiveTests|ApplyNonCheckedOutBranchTests|RemoteBranchSync"`，0 failures。

- [ ] **Step 5: DESIGN.md §10 补一节「批量取回」**：范围规则、整批阻断、单分支失败互不影响、合入顺序及原因。

- [ ] **Step 6: 提交** `git commit -m "feat: batch receive across repositories and branches"`

---

### Task 9: 批量交出与停止交接（§7.6）

**Files:**
- Create: `Sources/GitBridgeCore/HandoffSend.swift`、`Tests/GitBridgeCoreTests/HandoffSendTests.swift`
- Modify: `Sources/GitBridgeCore/Publishing.swift:42-50`（内部 `preparePublish(records:…)`）、`DESIGN.md` §9

**Interfaces:**
- Consumes：`repositoryStatus`、`resolveTargets`、`requireUniqueEnabledDestination`、`executePublish`（不变）、`PlanningFailureKind`。
- Produces：
  ```swift
  public struct SendBranchFailure: Codable, Hashable, Sendable { public var repositoryID: UUID; public var sourceRef: String; public var reason: String; public var kind: PlanningFailureKind }
  public struct SendBatch: Codable, Sendable, Identifiable {     // 不持久化；发布计划本身仍保存为 publish-batch
      public var id: UUID; public var scope: HandoffScope; public var peerID: UUID; public var created: Date
      public var blocked: [PreflightIssue]; public var publish: PublishBatch?
      public var createdTargetIDs: [UUID]; public var branchFailures: [SendBranchFailure]
      public var localDeletedTargetIDs: [UUID]; public var remoteDeletedTargetIDs: [UUID]; public var unchangedRepositoryIDs: [UUID]
  }
  // BridgeEngine（public）：
  func prepareSend(scope: HandoffScope, peerID: UUID, excluding: Set<UUID> = [], replacementTargetIDs: Set<UUID> = [], progress: ProgressSink? = nil) async throws -> SendBatch
  func stopHandoff(targetID: UUID) async throws
  // 内部：
  func preparePublish(records: [RepositoryRecord], targetIDs: Set<UUID>, replacementTargetIDs: Set<UUID>, progress: ProgressSink?) async throws -> PublishBatch
  ```

- [ ] **Step 1: 写失败测试**

```swift
func testScopeIsLocalChangesAndNeverPublished() async throws
    // r1 本机有新提交，r2 已同步，r3 已落地但从未发布
    // publish.plans 涉及的仓库 == {r1, r3}；r3 的 mode == .initial；unchangedRepositoryIDs == [r2]
func testDivergedFailsAsRemoteAheadAndReplacementNeedsApproval() async throws {
    // diverged → publish.failures[0].kind == .remoteAhead
    // 以 replacementTargetIDs: [t.id] 重新准备 → 该计划 mode == .migration，historyReplacement != nil
    // executePublish(batch) 不带批准 → 抛错；带 approvedMigrations: [t.id] → 成功，且 B 上的 ref == rewrite.head
}
func testAllModeCreatesTargetsForNewLocalBranches() async throws
    // .all 模式，本机新建 feature → createdTargetIDs 有一项，其计划 mode == .initial；执行后 B 上有 feature
    // B 上已有同名分支时（Review Focus 4）既不补建也不进计划；这种分支由「取回」处理
func testUngroupedRepositoryHandsOffEndToEnd() async throws
    // 未分组仓库：saveHandoff(scope: .repository(id)) → prepareSend → executePublish 成功
    // 协作者提交 → prepareReceive(scope: .repository(id)) → applyReceive 为 .applied，作者被还原
func testLocalDeletedBranchDoesNotBlockAndStopHandoffKeepsBaseline() async throws
    // 本机删除 develop → localDeletedTargetIDs == [develop]，main 照常规划
    // stopHandoff 后：develop 目标 enabled == false；checkpoint 和 mappings 的 Codec.encode 逐字节不变
    // 再查状态，branches 里没有 develop
func testRemoteDeletedIsSkippedAndRepushUsesEmptyLease() async throws
    // B 删除 develop → remoteDeletedTargetIDs 含 develop，计划里没有 develop
    // 用 replacementTargetIDs: [develop] 重新准备 → 该计划 expectedRemote == nil，mode == .migration
    // 带批准执行 → B 上重新出现 develop
func testDirtyRepositoryBlocksSendAndExcludingSkipsIt() async throws
func testStaleRecordSourceRefDoesNotBlockSend() async throws          // Review Focus 3
```

- [ ] **Step 2: 运行，确认失败**

- [ ] **Step 3: 实现**

- **`preparePublish(records:…)`**：把现有 public 版本的主体搬过来。public 版本改为加载 store 中的 records 后调用它，行为不变。新版本让调用方自己决定预检用哪个 record：record 的 sourceRef 取本次计划中、该仓库第一个在本机存在的分支，这样旧记录里已删除的分支不会被预检。
- **`prepareSend`**：
  1. 逐个仓库调用 `repositoryStatus`。
  2. 每个已绑定的仓库（减去 excluding）：
     - 状态为 localAhead、notPublished、diverged、localRewritten、remoteRewritten 的启用目标 → 放入 targetIDs。
     - replacementTargetIDs 中属于这个仓库的目标 → 也放入 targetIDs。
     - `.localDeleted` → localDeletedTargetIDs；不在替换集里的 `.remoteDeleted` → remoteDeletedTargetIDs。
     - `.all` 模式下，`newLocalBranches` 逐个补建：复制组内主成员的 url、rules、ssh、name，`targetRef = sourceRef`，`enabled = true`。补建流程为：`validateTargetDrafts` → `withLocks([commonDir, "configuration"]) { requireUniqueEnabledDestination; resolveTargets; store.saveTargets }`。补建失败（例如目标分支已被其他目标占用）时记入 branchFailures，kind 为 `.other`，成功后加入 targetIDs 和 createdTargetIDs。B 上已有同名分支的本机分支不在 `newLocalBranches` 里，所以不会补建。
  3. targetIDs 为空时返回 `publish == nil`；其余已绑定的仓库记入 unchanged。
  4. 调用 `preparePublish(records:…)`，捕获 `.blocked` 写入 `blocked`。
- **`stopHandoff`**：用 `saveTargets` 把该目标设为 `enabled = false`。URL、规则、ref 都不变，所以不 bump epoch；map 和 checkpoint 保留。

- [ ] **Step 4: 运行通过并回归** `--filter "HandoffSendTests|HistoryReplacementTests|BridgeFlowTests|PlanningFailureKindTests"`，0 failures。

- [ ] **Step 5: DESIGN.md §9 补一节「批量交出」**：范围规则、结构化失败原因、「全部」模式下补建目标、停止交接、B 上删除的分支默认不推，以及「重新推送」使用空 expected 的 lease。

- [ ] **Step 6: 提交** `git commit -m "feat: batch send to a peer and stop handoff"`

---

### Task 10: 全量验证与状态记录

**Files:**
- Modify: `DEVELOPMENT_PLAN.md` §7

- [ ] **Step 1: 全量测试**

Run: `swift test --package-path Packages/GitBridgeCore`
Expected：`Executed N tests, with 0 failures`，N ≥ 108 + 本计划新增的测试数。

- [ ] **Step 2: 安全复查**

确认没有违反 Global Constraints：
- `rg -n '"(reset|stash|clean|rebase)"' Packages/GitBridgeCore/Sources/GitBridgeCore/Handoff*.swift` 没有匹配。
- 写源仓库的调用只有 `ApplyRecovery.swift` 里的 `merge --ff-only`、`update-ref`、`branch`。
- 新增的 plans kind 只有 `peer-profile`、`handoff-defaults`、`handoff-status`、`receive-batch` 四个。

- [ ] **Step 3: 在 DEVELOPMENT_PLAN.md §7 补一条 1.5.0 Core 交接层的状态**：新增 API、测试数、尚未开始的 App 计划。

- [ ] **Step 4: 提交** `git commit -m "docs: record 1.5.0 Core handoff layer status"`
