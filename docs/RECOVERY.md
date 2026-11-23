# Commit map、checkpoint 与恢复

## 状态布局与精确锚点

默认目录：`~/Library/Application Support/GitIdentityBridge/`。设置展示实际目录，测试可用 `GIB_DATA_ROOT` 指定新建临时状态。

```text
state.sqlite                              SQLite schema 2，WAL / FULL
repositories/<repo-id>/source.git          独立 canonical 对象副本
repositories/<repo-id>/targets/<target-id>/<epoch-id>/publish.git
staging/<sync-plan-id>/merge/              三方候选或冲突
checkpoints/<task-id>/                     bundle 与恢复记录
ssh-profiles/                             独立 profile、公钥引用
known_hosts                              明确确认的主机公钥
logs/<task-id>.jsonl                       脱敏事件
app.lock                                 状态目录跨进程锁
```

对象副本不使用 source 的硬链接或 alternates 作为持久依赖。规则、计划、任务和 map 以 SQLite transaction 保存；epoch 不可变，每个 epoch 约束 repo、target、URL、ref 与规则版本。

1.1.0 起为多分支目标增加可选 `groupID` 展示字段。每个分支仍使用独立 target UUID、epoch、map 与 checkpoint；批量分支配置在一个 SQLite transaction 中保存。旧 target/plan JSON 缺少 `groupID` 时按原 target UUID 展示。扩展已有目标的分支不会重建其既有 map；取消分支仅停用，保留恢复依据。

1.2.0 使用 schema 2，从旧 schema 0/1 自动迁移，增加 `projects` 与 `project_repositories`，保存项目名称、展开状态和仓库归属。名称与批量归属在同一 transaction 保存；移动、移除项目或隐藏后重新添加仓库均保留目标、epoch、map 和 checkpoint。完整备份同时保存这些项目记录。App 名称改为带空格的「Git Identity Bridge」，bundle ID、状态目录与现有用户配置继续复用。

新版发布/拉回计划保存实际逐身份预览、提交摘要和文件变化，旧计划缺少这些可选字段时仍可读取，界面提示重新生成预览；无需删除旧 map 或同步基线。

1.2.1 继续使用 schema 2。修改导入规则会使用独立 epoch，只从上次已确认远端 head 的真实祖先继承映射，并逐项核对本机祖先、两侧 tree 和 parents。旧预演的未应用映射不继承，新增远端节点按当前导入身份重新生成；旧 epoch、map 和计划保持不可变。仅修改导入规则不需要远端历史替换；完成应用、无变化核验或经核验的增量发布后，checkpoint 才切换到相应版本。

同时改变导出与导入规则时，先创建“已确认导出历史 + 当前导入规则”的独立版本供拉回使用，待新增内容受控接入后再单独确认导出历史迁移。重启和完整备份均保留此版本。旧版曾保存“当前目标配置 + 旧导入规则”的预演会被拒绝应用，需重新分析；已经真实应用的历史仍保留，不自动重写。

从旧版升级无需删除 map、checkpoint 或目标。先核对当前导入规则，再点击拉回卡片顶部“重新分析此分支”，检查实际 Author/Committer/Co-Author 前后对照和文件变化。新的候选仍在隔离副本中；只有明确确认应用并通过复核后才更新源文件夹与基线。升级前元数据快照仅用于排查；需要恢复全部状态时使用下方完整备份流程，不能单独覆盖 SQLite 而遗漏对象库。

1.3.0 仍使用 schema 2。导出和导入 Co-Author 规则纳入 epoch 比较：仅导入变更重建未应用节点，导出变更要求明确 lease 历史迁移。同时改两侧规则时，拉回版本保留已确认的导出 Co-Author 设置。旧 JSON 缺少新字段默认保留，保留模式不写新增字段，旧 fingerprint 保持。移除预览可以保存空的原/新身份，旧 Author/Committer 预览正常解码；Co-Author 规则和对象、map、checkpoint 一并备份与重启恢复，详见 [CO_AUTHOR.md](CO_AUTHOR.md)。

主页面按 target UUID 只展示最新预演，不删除历史记录；不同目标即使分支同名，也不会合并其 map 或 checkpoint。

1.3.1 发布与拉回从持久 canonical 对象库检查本机基线，创建新 epoch 时先读取旧 epoch 的精确发布对象再比较远端。源分支不包含上次同步历史时，在认证和远端访问之前给出恢复说明；本机对象库或旧发布对象缺失时明确要求完整备份恢复，避免裸露 `Not a valid commit name`。源历史变化、对象缺失和远端重写分别处理，既有 map/checkpoint 保留。处理步骤见 [PUBLISH_BASELINE.md](PUBLISH_BASELINE.md)。

1.4.1 在同一目标增加“用当前本机历史覆盖远端”预览。普通发布仍检查连续性；用户明确选择覆盖时，新建待确认 epoch，保留旧 map，不推测新旧历史的对应关系。预览、取消及失败不修改目标当前 epoch/checkpoint；远端 ref 核验成功后，目标版本与 checkpoint 在同一 SQLite transaction 切换。旧配置和旧 checkpoint 保存于不可变发布计划的 `historyReplacement.previousTarget`、`expectedCheckpoint`，旧远端历史保存在 `oldRemoteBackup` 对应的 `before-remote.bundle`；所有旧 epoch/map/对象仍保留。plan/batch 的新字段均可选，schema 继续为 2，旧计划仍可读取。

本次覆盖的 bundle 在预览时校验并记录 SHA256，执行前再次核对；缺失或改变时拒绝覆盖，需重新预览。Push 后中断通过实际远端 ref 核验恢复；只有当前配置/基线仍等于计划旧值才启用新版本，不覆盖后续配置。覆盖后的增量、身份恢复、FF/三方 merge 和源应用按新 checkpoint 继续。远端 branch protection 拒绝不是 map 故障，删除状态不能解决服务器限制。

核对覆盖前的远端内容时，在新建空 bare 目录用 Git 读取 `before-remote.bundle`，其中的 ref 名为 `refs/bridge/before-migration/<task-id>`，完整 bundle 路径可在该发布计划的“技术详情”查看。这一步只在新目录恢复，不改写源或线上。若要将线上回退到旧历史，需再次在 UI 生成明确目标/分支/身份的迁移计划并核对实际远端；恢复状态文件本身不会回退线上。

```text
原历史：    L0 ── L1（本机开发） ── M（隔离三方 merge）
            │                       ╱
导出 map：  L0 ↔ R0        I1 ── I2
            │              │     │
发布历史：  R0 ─────────── R1 ── R2（其他电脑开发）
导入 map：                 I1↔R1  I2↔R2
```

CommitMap 保存 `canonical ↔ published/observed`、tree、两侧 parents、方向和 provenance。两个目标即使使用相同 source，也拥有独立 epoch/map。

SyncCheckpoint 的 `canonicalAnchor ↔ remoteHead` 必须有精确映射，tree 必须一致。`localHeadAtSync` 是最后观察/应用的本机 head，可能为尚未发布的 M，不能假定它映射到 `remoteHead`。程序不靠提交数量、日期、tree 或相同 patch 猜测祖先。

恢复后向同一目标发布，复用导入时保存的远端 OID。协作者身份偏离 export 规则时显示偏差并保留观察节点；重新统一全部身份需要新 epoch 与明确迁移。

回退到 1.2.1 或更早版本时，旧 App 不理解新增 Co-Author 规则，应使用升级前的完整状态备份恢复到新目录并核对实际远端。只备份 App 或 SQLite 的排查快照不包含全部对象/恢复信息，不能代替完整备份。

## 完整状态备份

在“设置与恢复 → 创建完整备份”选择应用目录外的新目录。程序锁住相关 common directory 和配置，用 SQLite backup API 获取一致数据库，再复制 managed Git 对象、staging、profile、恢复 bundle 和日志。`manifest.json` 记录文件 SHA256、repo/target 数量与格式版本。

1.4.0 新建完整备份使用 format 2，额外记录全部目录，包括压缩 Git 对象库所需的空 `refs/`、`objects/` 目录，并校验目录清单。1.4.0 仍支持旧 format 1 的校验和恢复，恢复时为旧 Git 对象库补齐必需空目录。format 2 请使用 1.4.0 或更新版本恢复；旧 App 会拒绝该格式。SQLite schema 继续为 2。

备份包含 Git 对象和代码，私钥不复制。Keychain、agent、系统 SSH 配置与原 source 文件夹不属于 App 状态备份。

“校验并恢复备份”检查完整清单、SHA256、无符号链接和合法相对路径；缺失、篡改或新增未校验文件均拒绝。恢复到新状态目录后切换应用，旧状态保留，source 和远端不因恢复而改变。

换电脑或目录变动后，先重新定位 source 并核对 canonical 基线，再重新绑定本机 key/agent 公钥并诊断目标。source/key 路径是本机绝对路径，备份不复制外部 key。旧任务计划仍需重新检查 source、目标 ref、规则与认证。

## 中断 Push

每目标先保存 old/new OID、认证摘要和期望 checkpoint，再执行，最后只读查询实际 ref：

- 计划新 OID：核对 map 后保存/恢复 checkpoint。
- 计划旧 OID：没有确认本次更新，可重新生成计划。
- 其他值或查询失败：结果待核验，保留较新 checkpoint，先拉回分析。

取消和超时不能证明服务器没有写入。重启将未完成 Push 标为待核验，启动尝试只读核验，“任务与恢复”也可显式核验。不会自动再次 Push 或 force 覆盖。

## 应用恢复信息与 I/O 失败

每次应用先建立 `checkpoints/<apply-task-id>/`：

| 文件/字段 | 内容 |
|---|---|
| `before-source.bundle` | 应用前选定 source 分支全部可达对象 |
| `before.index` | 当前 worktree 的 index 字节 |
| `recovery.json` | old snapshot、candidate HEAD/tree、临时 ref、refs 列表、脱敏配置摘要和任务状态 |
| SQLite recovery plan | 相同记录及关联 SyncPlan/Task |

bundle 是选定分支恢复副本，不是全部 source 分支或任意未提交文件的整机备份。应用只允许干净工作区。

备份失败在 source 变更前停止。导入/checkout 失败保留 bundle、实际文件和临时 ref，进入“检查恢复记录”。程序不会自动 `reset --hard`、清理文件或复制旧 index 覆盖当前状态。

先点击“核验 / 恢复说明”，读取实际 branch/HEAD、tree、状态、配置及候选祖先关系。source 分支确实包含完整候选且状态可核验时恢复任务/checkpoint；已有更晚基线则保留它，否则继续保留恢复信息，用户处理实际状态后重新分析。

## 查看旧内容

将 bundle clone 到新目录，查看应用前内容，不直接覆盖 source。例如记录中的分支是 `main`：

```sh
git clone --branch main -- \
  '/实际状态目录/checkpoints/<apply-task-id>/before-source.bundle' \
  '/新建的恢复检查目录'
git -C '/新建的恢复检查目录' log --oneline --decorate
```

需要返回旧代码时，先在新目录核对差异，结合 source 后续提交选择受控新 commit 或独立分支，不自动抹去新内容。残留 `refs/git-identity-bridge/apply/<id>` 核对后才单独清理。

迁移旧远端保存为 `checkpoints/<publish-task-id>/before-remote.bundle`。可以 clone 到新检查目录；真正恢复远端历史应重新生成明确迁移计划，针对当前实际远端 OID 使用 explicit lease。

## 清理边界

1.4.0 的“设置与恢复 → 打开空间与备份管理…”展示实际占用、保留策略、固定状态、清理预览与对象库压缩。成功应用备份默认每个仓库分支保留最近 3 份，自动清理默认关闭，升级不会直接删除旧文件。固定、失败、待核验、未完成记录与历史替换的 `before-remote.bundle` 继续保留。

用户确认清理或主动启用轮转后，可释放超过保留数量的成功应用 `before-source.bundle` / `before.index`，以及已经成功应用、当前仍干净且候选不变的 staging。恢复记录与释放时间保留；已释放的应用前文件不能再由该记录恢复。中断删除在重启后核对实际文件，剩余内容需重新手动预览。

对象库压缩先保护所有版本精确提交，再打包并核验 tree/parents，保留不可达对象，不执行 prune。map、checkpoint、旧 epoch、源目录和未解决冲突不进入清理范围。删除管理记录也不会删除 source 或同步依据。详见 [STORAGE.md](STORAGE.md)。

map 或对应对象缺失时停止自动同步，使用完整备份恢复。两侧 tree 相同不能据此重建原始 Author/Committer、多作者、签名和精确 parent 映射。
