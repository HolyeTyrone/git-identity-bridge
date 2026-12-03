# Git Identity Bridge：需求与设计方案

设计日期：2026-11-08（Asia/Shanghai）  
目标：macOS 14.0+，Apple Silicon arm64  
主语言：Swift；UI：SwiftUI

## 1. 产品目标与默认范围

以项目分组管理多个本机 Git 工作区，读取现有 remote、有效身份配置、历史 Author/Committer/Co-Author 和 SSH 候选身份。用户按仓库、按发布目标配置身份规则与认证方式，在独立副本中重写历史并推送。其他电脑从这些远端开发后，本机可拉回新增提交、恢复身份、预演合并，再将可用结果应用到原工作区。

每个仓库可有多个发布目标，每个目标有自己的 URL、分支映射、SSH profile、导出身份、导入身份与独立同步基线。三个仓库各有两个发布目标时，通常配置六个仓库 URL；两个 Git 服务地址本身不足以标识六个项目。

V1 默认管理已经有提交的普通、完整 Git 工作区。空仓库可以展示信息，需产生首个提交才能执行历史发布。非 Git 目录不自动初始化。以显式分支为同步单位，UI 可勾选全部当前本机分支或部分分支，支持 merge commit；不自动推送全部 refs。

本程序不是只有“改名字 + git push”的封装。双向开发必须维护提交对象映射，否则远端改写后的历史不能可靠接回原仓库。

## 2. 原工作区保护边界

| 操作 | 原工作文件、index、分支 | 原 remote 与身份配置 | 外部状态 |
|---|---|---|---|
| 添加、扫描、查看历史、配置待执行规则 | 读取 | 读取 | 不连接远端 |
| 检查 SSH / 远端访问 | 读取 | 读取 | 只读探测；首次信任主机时单独确认指纹 |
| 改写历史、push | 保持原状态 | 保持原状态 | 写用户指定的发布目标 |
| 拉回、恢复、合并预演 | 保持原状态 | 保持原状态 | 拉取目标，结果保存到应用管理目录 |
| 应用合并结果 | 更新用户选择的分支及工作文件 | 保留原 remote 与身份配置 | 不自动继续 push |
| 修改源仓库 remote | 工作文件和提交保持原状态 | 只修改预览中列出的 remote 项 | 不自动 push |

“应用合并”本身会更新原文件夹，这是用户要获得新开发内容的动作。保护承诺是：分析、改写、推送、拉回和预演均在原文件夹之外进行；只有最终应用计划才更新源工作区。

## 3. 技术选择与运行方式

| 层 | 技术 | 选择理由 |
|---|---|---|
| UI | SwiftUI + AppKit | 原生多窗口、Table、目录选择、键盘操作、深浅色 |
| 业务与调度 | Swift 6、actor、async/await | 同一仓库串行、取消和持久任务状态清晰 |
| Git 引擎 | Git CLI，二进制对象接口 | 使用 Git 本身的对象与 merge 规则，无需自实现合并 |
| 子进程 | Foundation、Darwin / posix_spawn | 参数数组、双流读取、进程组取消、稳定退出状态 |
| SSH | OpenSSH、ssh-agent、macOS Keychain | 复用本机配置和 key，分别绑定发布目标 |
| 状态与映射 | SQLite3 | 可事务提交映射、checkpoint、任务状态，支持大量历史 |
| 日志 | 本地结构化日志 | 分任务实时展示、脱敏、保留失败上下文 |

应用直接分发，V1 不启用 App Sandbox，因为需访问用户选中的任意 Git 工作区、SSH 配置，并调用 Git/SSH。运行仍受 macOS 文件权限与 TCC 约束；访问受保护目录时由系统授权处理。使用 `NSOpenPanel` 和路径 bookmark 记住目录，处理移动、删除和 bookmark 失效。

开发和测试使用已检测到的 `/usr/bin/git`，设置中允许选择兼容的其他 Git。启动检测 Git 是否可用、是否需要 Command Line Tools；不能假定每台 Mac 出厂就有可运行的 Git。第一版以 2.39+ 为基线并在最低版本验证，不能只看版本号，要检查实际所需命令能力。正式面向没有开发工具的 Mac 分发时，可增加随应用捆绑的 arm64 Git，届时处理依赖与许可证。

## 4. 界面设计

1.5.0 起界面按「项目 × 另一台电脑」组织：日常操作是「从 B 取回」和「交给 B」，各一次确认。完整设计与每个页面的状态见 [`docs/superpowers/specs/2026-12-02-ui-redesign-design.md`](docs/superpowers/specs/2026-12-02-ui-redesign-design.md) §6，原型及「功能对照」见同目录 HTML。

### 4.1 主窗口

```text
┌ 侧栏                    ┬ 工具栏：项目名 · 交接对象 ▾ · 上次检查 · ⚙ · 交给 B · 从 B 取回 · N · ⋯ ┐
│ 项目                    │ 提示条（仅有待处理任务时）                                         │
│   项目甲      ↓2 ↑1     │ 仓库 | 本机（分支 / 未提交 / 进行中操作） | B 电脑（↓ N / 需合并 / 已同步…） | 作者 | › │
│ 未分组                  │ …                                                                  │
│ 另一台电脑              │ 最近交接：时间 · 方向 · 仓库数                                     │
│   B 电脑 · 添加电脑     │                                                                    │
│ 任务与恢复  1 · 设置    │                                                                    │
└─────────────────────────┴────────────────────────────────────────────────────────────────────┘
```

- 侧栏：项目（行尾蓝色「↓ N」待取回、橙色「↑ N」待交出）、未分组、另一台电脑（末尾「添加电脑」）、底部「任务与恢复」（行尾是需要处理的数量）和「设置」。仓库按 realpath 与 git common directory 去重，路径支持中文、空格和符号；移除管理记录不删除源文件夹。
- 主界面只读检查时机：启动、切换项目、⌘R、点击上次检查时间。哪个方向有内容，哪个按钮是主按钮。点击仓库行进入仓库详情。

### 4.2 交接设置与电脑档案

电脑档案保存 B 的作者 / 提交者、地址模板（`{repoName}`，界面显示为 `{仓库名}`）和 SSH profile。交接设置按「范围（项目或未分组仓库）× 电脑」保存默认值，每个仓库一行：地址、分支、B 上的作者、取回时还原为；高级面板提供精确映射表、远端分支改名、Co-Author 规则和单独 SSH key。保存时落地为发布目标组；已推送分支的导出规则变化只标记为下次需要覆盖确认，不写远端。

### 4.3 交给 B 与从 B 取回

两者都是 sheet：检查（可取消）→ 整批阻断或汇总 → 一次确认 → 进度 → 结果。

- 交给 B：每个仓库一张卡片，显示地址、分支路线、认证方式、提交数（新建 / 复用）、作者前后对照；「首次推送」「先从 B 取回」等状态逐分支标出。覆盖远端历史需要逐分支确认，使用 explicit lease，并先备份旧远端。
- 从 B 取回：只列出有新内容的仓库；每个分支一张卡片，显示结论、新提交、作者还原、文件变化和「查看差异」窗口。冲突只发生在隔离副本。确认后逐仓库备份，再 ff-only 推进或用带旧值的 `update-ref` 更新未检出的分支。

### 4.4 仓库详情

工作区状态与技术详情、生效的 Author / Committer 及来源、本机默认身份（只存在应用里，不改 git config）、源仓库 remote 的配置值与生效值、与当前电脑的交接分支状态、历史身份统计（默认最近 1000 个提交，完整扫描可取消）、未归类的旧发布目标。修改源 remote 是独立的两步操作：先预览旧值、新值和影响范围，确认后才写入，处理多个 URL 和显式 pushurl。

### 4.5 任务与恢复、设置

- 任务与恢复：推送、合入、修改源 remote 的任务表，可按「全部 / 需要处理 / 进行中」和项目筛选。详情按类型提供「重新核验」「核验当前状态」「重新打开」「丢弃」「固定」、日志和刷新命令；底部是最近 200 条实时事件。
- 设置窗口（⌘,）：通用（Git 路径与能力、OpenSSH 版本、数据目录）、身份预设、备份与恢复（恢复到数据目录旁的新目录后切换）、空间（占用统计、保留策略、固定、清理预览、对象库压缩）。
- 从 1.4.x 升级后首次启动，旧发布目标组弹出一次归类：归到电脑、用这一组新建电脑或暂不归类。归类只写绑定，不改 epoch 和远端。

## 5. 未提交文件与执行前检查

读取 `git status --porcelain=v2 -z --untracked-files=all --ignore-submodules=none`，解析 NUL 边界，处理换行文件名、rename、中文和空格。拒绝 staged、unstaged、未忽略 untracked、冲突及 dirty submodule。Git 已忽略的构建产物不算未提交文件。

额外检查当前工作区的 MERGE_HEAD、rebase、CHERRY_PICK_HEAD、REVERT_HEAD、sequencer 和已有锁，路径通过 Git 查询以支持 worktree。当前 branch、HEAD 和 index 也纳入计划快照。

任一被选中的目录不合格，整批改写、push、拉回同步或源配置更新操作均停在执行前。列出每个问题目录、文件和原因，用户自行处理或取消选择后重新检查。只读查看和编辑尚未应用的规则仍可进行。

检查需要在计划创建、任务启动和最终应用前重复。应用锁只能约束本程序，无法锁住 IDE 或其他 Git 客户端；检查后出现外部变化时计划失效，重新分析。

## 6. SSH key 管理

### 6.1 能读取本机什么

可以枚举标准 `.pub` 文件、读取公钥指纹、算法、路径、权限信息，读取 SSH 配置引用的 key 路径，并使用 `ssh-add -l` 查询 agent 中的身份。非标准位置可由用户选择；agent-only、Keychain 和安全硬件身份不一定存在普通私钥文件。

程序保存 key 引用与公钥信息，私钥的实际使用交给 OpenSSH。不能把“某个公钥文件存在”显示成“该 key 能访问远端”。

本机本次只读检查结果：一个可解析指纹的顶层公钥文件；agent 无身份；`~/.ssh/config` 不存在。匹配私钥、passphrase 和远端账户授权尚未验证。

### 6.2 当前使用的 key 不是总能离线确定

实际认证由 URL 中的 host/user/port、Host 别名、Include、Match、IdentityFile、IdentityAgent、agent 和 Git 的 SSH 覆盖项共同决定。

UI 区分：

- 已配置的候选身份
- 此目标明确绑定的身份
- 连接诊断中服务器实际接受的公钥指纹
- 尚未验证的状态

使用 `ssh -G` 查询有效配置，不手写一个简化 parser 冒充完整 OpenSSH 解析器。该命令不进行 SSH 连接，但用户配置中的 `Match exec` 可以运行本地命令，应按已有本机配置处理并在高级配置视图显示这一事实。

### 6.3 每个目标独立绑定 SSH profile

自动模式遵循用户现有 SSH 配置和 agent；固定模式选择一个 key 或 agent 公钥身份，并生成应用自己的隔离 SSH profile。同一个 Git host 的两个账号也可分别绑定身份，不需要改写用户的全局 SSH 配置。

**不能只加 `-i key -o IdentitiesOnly=yes` 就宣称只用这一把 key。** OpenSSH 的多个 IdentityFile 是累加的，原配置里的其他 key 仍可能参与。固定模式使用隔离配置，只列出选定身份，并明确保留 HostName、User、Port 和必要连接项。

自定义 ProxyJump、ProxyCommand、证书、硬件 key 或复杂 Match 不能静默丢失：解析后显示保留项；无法等价转换时要求用户选择自动 profile 或补全目标 profile。复杂跳板配置的完整支持列入扩展范围，V1 要检测并明确说明。

所有网络 Git 操作在应用管理的仓库中进行，使用一个随应用构建的 SSH helper。通过 `GIT_SSH` 和 `GIT_SSH_VARIANT=ssh` 传入 helper 路径，helper 以参数数组调用 OpenSSH。子进程使用受控 Git 配置，避免 global `core.sshCommand` 或环境 `GIT_SSH_COMMAND` 意外覆盖 profile；自动模式需要的源配置经过显式解析和选择后继承。

主机指纹沿用正常 known_hosts 校验。未知主机通过专门的首次连接流程展示指纹并由用户确认；不自动关闭校验。加密 key 优先交给 macOS Keychain / ssh-agent；若需要 passphrase，使用专用 askpass 通道与安全输入框，不将值放进参数或任务日志。

### 6.4 认证检查与 HTTPS

使用目标相同的 SSH profile 执行 `git ls-remote`，诊断真实 Git 访问权限，而非只看 `ssh -T` 的退出码。能读取并不证明可以写入或通过 branch protection；push 的实际结果才能确认。

HTTPS URL 也可展示和配置，使用 Git 的 macOS credential helper / Keychain；不为 HTTPS 目标显示 SSH key。V1 先支持已配置凭证和安全的凭证输入，身份改写与认证协议保持独立。

## 7. 关键数据结构

SQLite 采用 schema migration、外键和事务；状态写入按任务与目标提交。

| 实体 | 关键内容 |
|---|---|
| Project / ProjectRepository | 项目 UUID、名称、展开状态；仓库唯一归属，transaction 批量移动，不影响同步基线 |
| Repository | UUID、realpath、git dir/common dir、工作区路径、当前选中分支、身份快照 |
| PublishTarget | URL、认证 profile、source→target ref 映射、启用状态 |
| IdentityRuleSet | 版本、Author/Committer 映射、独立 Co-Author 保留/移除/映射/统一规则、导入恢复身份 |
| MappingEpoch | repo + target + 规则版本 + 分支范围，状态和创建时间 |
| CommitMap | canonical 本机 OID、published/observed 远端 OID、tree、父关系、方向与 provenance |
| SyncCheckpoint | 已确认的本机 head、远端 head、tree、规则版本、上次 push/import/apply 时间 |
| Task / Plan | 操作范围、预期 heads、步骤、结果、失败、取消和结果未知状态 |
| RefSnapshot | 选中 refs、预计旧值、新值和恢复信息 |

Author 与 Committer 的本机默认身份分别保存，不假定两者一定相同。默认从当前有效配置建议填入，若缺失则要求用户在 UI 配置，不能猜测历史最常见作者就是本人。

缓存布局：

```text
~/Library/Application Support/GitIdentityBridge/
  state.sqlite
  repositories/<repo-id>/source.git
  repositories/<repo-id>/targets/<target-id>/<epoch-id>/publish.git
  staging/<task-id>/merge/
  checkpoints/<checkpoint-id>/
  ssh-profiles/<profile-id>/
  logs/<task-id>.jsonl
```

source.git 是独立对象副本，不使用原工作区 objects 的硬链接或 alternates 作为持久依赖。只复制所选 refs 的可达对象；不自动复制源 repo 的 config、hooks 和凭证。

提供同步状态备份/恢复，包含映射、规则、ref 快照和必要 Git bundle。缓存与 SQLite 必须可一致恢复。不同远端的基线相互独立；成功目标更新 checkpoint，失败目标保留原 checkpoint。

1.4.0 的空间管理通过现有 plans 表保存保留策略、清理/压缩计划和逐项结果，schema 继续为 2。成功应用前 bundle/index 默认按 repository + source ref 保留最近 3 份，固定、失败、待核验、未完成和远端迁移备份保留。自动清理默认关闭；用户启用后在后续成功应用、发布或启动时轮转，保存策略本身不删除已有文件。手动预览后复核固定/任务/文件 fingerprint，清理释放文件但保留恢复记录；中断后按实际文件核对，剩余备份需重新手动预览。

对象库压缩先核对全部 epoch map、checkpoint、历史计划和 recovery 引用的 commit/tree/parents，再建立精确保护 refs，使用保留不可达对象的 repack 并复查对象。对象缺失在任何压缩写入前阻断，不删除旧 epoch，不 prune。完整备份 format 2 保存全部空目录以支持 packed refs 恢复，旧 format 1 仍可恢复。操作边界见 [docs/STORAGE.md](docs/STORAGE.md)。

1.5.0 的「交接」数据都存于 `plans` 表，不升级 schema：`peer-profile`（另一台电脑：名称、新交接范围的初始默认值、身份预设，以及 `HandoffBinding` 列表——哪个发布目标组交给这台电脑、地址 / 身份 / SSH / 取回还原各自是否跟随默认、分支模式、被忽略的远端分支）；`handoff-defaults`（交接范围 × 电脑的默认值，范围是项目或一个未分组仓库，行 id 由 SHA-256 派生）；`handoff-status`（最近一次只读状态检查）；`receive-batch`（一次批量取回）。实际的 URL、规则、SSH 和分支仍全部在 `PublishTarget` 中，epoch / map / checkpoint 语义不变。

## 8. 历史改写引擎

### 8.1 原理

commit 对象包含 tree、parents、Author、Committer、时间、附加 header 和 message。姓名、邮箱或父节点改变都会改变 OID。原文件内容可以直接复用 Git tree/blob。

V1 使用 Git 对象接口实现 Swift 引擎：

1. 将所选 source refs 的对象导入应用管理的 bare 仓库
2. 按拓扑顺序从父到子遍历 commits
3. 已存在有效映射的 canonical commit 直接复用 published OID
4. 新节点保留 tree、身份时间及 timezone，按各角色规则替换姓名/邮箱；message 只按独立 Co-Author 规则改写相应 trailer，其余字节保持
5. 每个 parent 按原顺序替换为目标侧对应 parent
6. 使用 `git hash-object -t commit -w --stdin` 写新对象，记录映射，再更新隔离 refs
7. 验证对象、父关系、tree 等价及目标范围

对象输入输出使用 Data 和字节长度，不把 message / blob 当作一定是 UTF-8 的逐行文本。使用 `cat-file --batch` 等长连接降低大型历史的进程数量。

### 8.2 确定性与映射

同一 epoch 规则不变，对同一新增 canonical 节点应产生相同结果。保留原时间，不用任务执行时间重写已有提交；保留 merge parent 顺序。

每个目标有自己的映射。已推送节点不反复重写。更改导出身份必须创建新的 epoch，并先同步处理远端新增内容，再生成历史迁移计划；不能清空缓存后以当前规则覆盖远端。

统一身份可能使两个原本仅 identity 不同的 commits 变成同一个对象。检测多对一、父节点折叠或反向查找歧义，V1 阻断自动发布/恢复并解释原因；不靠修改 message 或猜测来掩盖歧义。

### 8.3 签名与其他身份位置

修改身份、Co-Author trailer 或 parent 后原 commit 签名失效。导出对象显式移除失效的 gpgsig / gpgsig-sha256 等签名内容；mergetag 内嵌原 parent/签名需解析并按策略移除，不可盲目保留。源对象完整保留。

轻量 tag 可按 commit map 对齐。Annotated tag 包含 tagger、对象引用和可能的签名，需要独立改写与展示，V1 不默认推送 tags。

1.3.0 支持独立 Co-Author 规则：默认保留，也可移除所有协作者、统一或精确映射姓名邮箱，发布和拉回分别配置。按规范末尾 trailer 解析，大小写不敏感，支持多人、continuation 和 LF/CRLF；仅更改命中字段，正文和其他 trailer 字节保持。映射/统一无法解析的身份时停止，移除模式明确预览格式无法解析的字段。历史扫描、实际逐身份预览、epoch、map/checkpoint 和完整备份均包含此角色。

Co-Author 与真正的 Author/Committer header、Signed-off-by、源码和 `.mailmap` 是不同位置。其他位置不随规则改写，不宣称擦除全部历史文本身份。具体操作见 [`docs/CO_AUTHOR.md`](docs/CO_AUTHOR.md)。

## 9. 发布流程

1. 整批源工作区预检，生成固定 HEAD/ref/规则/profile 快照
2. 查询目标 refs，显示“新建发布”“增量追加”“需先拉回”“历史迁移”之一
3. 生成隔离发布 refs，验证映射与对象
4. 展示仓库、目标 URL、目标分支、身份、SSH profile 和是否覆盖历史
5. 执行 push，流式展示阶段与日志
6. 成功后重新读取目标 ref，核对目标 OID 再写 checkpoint

空目标可首次发布。目标是同一映射历史时正常 fast-forward。目标领先时要求先拉回分析，不能覆盖其他电脑的新工作。非空且历史无关时不自动替换；确需替换必须生成迁移计划，保留可恢复的旧 refs/bundle。

首次覆盖或 epoch 迁移使用显式 `--force-with-lease=<ref>:<expected-oid>`；expected OID 来自本次计划，不能依赖可能被后台 fetch 改动的 tracking ref。正常追加优先普通 push，并在发布前后复查 heads。

1.4.1 支持现有目标直接选择“用当前本机历史覆盖远端”，用于用户主动 amend/rebase/reset 或明确舍弃远端变化的情况。普通增量仍检查连续性；独立覆盖预览使用新的待确认 epoch，不继承旧 map，展示 URL/ref、身份、认证、远端提交替换数和文件变化。预览及失败不切换当前目标/基线；远端 ref 核验成功后，在同一 SQLite transaction 启用新 epoch 与 checkpoint，随后沿新基线继续双向同步。旧 map/对象保持，计划保存旧配置/checkpoint，旧远端 bundle 校验 SHA256 后才可执行。每个分支须单独批准 lease；空远端使用明确空 expected 值。普通失败预览和目标卡均提供入口，重新生成计划保留覆盖意图但清除确认。

V1 按“仓库 × 目标 × 分支”建立独立任务。同一仓库串行，互不相关仓库可有限并发。多个远端不能组成分布式事务：A 成功、B 失败必须分别记录，不以回滚 A 的远端写入伪装整批原子成功。

1.4.0 在历史替换核验成功后的结果卡提供其他电脑的强制更新提示与复制命令，使用该计划的实际 URL/目标分支及 shell quoting。命令依次 switch、fetch、reset，以 `&&` 阻止失败后继续；说明会丢弃该分支本地提交与已跟踪改动，也可能覆盖挡路的未跟踪文件。App 只生成提示，不执行 reset。失败/待核验与普通增量不显示这项指引，重启后可由成功任务和持久计划重建。

不执行 `push --mirror`，不自动删除远端多出来的分支或 tags。若之后提供同一远端多分支原子发布，使用服务器支持的 atomic push，并明确不支持时的处理。

### 批量交出（1.5.0）

「交给 B」以「项目（或未分组仓库）× 另一台电脑」为单位：先做只读状态检查，范围是本机有新提交、从未交给过 B、双方分叉或历史不连续的分支所在仓库；范围内任一工作区不干净就整批阻断，可本次跳过。分支模式为「全部」时，本机新建且 B 上没有同名分支的分支会先补建发布目标（只写本工具配置），作为首次推送出现；B 上已有同名分支的交给「取回」处理。本机删除的已交接分支不进入计划，可「停止交接」（停用目标，保留 map / checkpoint）；B 上删除的分支默认不推，选择「重新推送」时作为历史替换处理，使用空 expected 的 lease，并需逐分支明确批准。计划失败带结构化原因（需先取回、本机历史不连续、远端历史变化、基线缺失、连接 / 认证、其他），界面据此给出对应操作。

## 10. 拉回、恢复与双向合并算法

### 10.1 保存上次同步锚点

每个目标/分支保存精确锚点：

```text
本机 L0 ── 导出映射 ──> 远端 R0
本机新增：L0 → L1
远端新增：R0 → R1 → R2
恢复新增：L0 → I1 → I2
预演合并：merge(L1, I2)，共同祖先必须能追溯到 L0
```

不是把整个远端历史再统一改成一个“本机名字”。已知 R0 直接映射回原始 L0，旧历史的多个原作者、签名和 SHA 均复用原对象。

### 10.2 新远端提交如何恢复身份

R1/R2 没有原始本机作者可供“找回”。应用按用户保存的导入规则生成 canonical I1/I2：可统一成这个仓库的本机身份，也可按远端作者身份逐项映射。

保留远端新增节点的 tree、作者与提交时间及拓扑关系；message 仅按当前独立 Co-Author 规则替换或移除该 trailer，其余字节保持。只替换配置要求的身份与必要 parent，处理失效签名。若 parent 是已知远端节点，复用原 canonical；若是新节点，先恢复其 parent。

同时保存 `I1 ↔ R1`、`I2 ↔ R2`。再次向同一远端发布时复用已经存在的远端节点，避免拉回后立即因身份恢复又制造一套历史。

修改导入规则后，尚未应用的新增节点按当前设置重新生成。新 epoch 只继承上次已确认远端 head 的真实祖先映射，并验证这些 canonical 节点已在本机历史中；旧预演的 pending import map 不继承，也不覆盖。已同步节点继续复用，原有 epoch/map 保留。仅导入规则变更不要求远端历史迁移。

若导出规则也改变，拉回先使用“旧导出规则 + 当前导入规则”的独立 epoch，保存对象与映射；导出历史替换仍是后续明确批准的迁移操作。

若协作者提交的远端身份不符合导出 profile，UI 标出偏差：保持远端既有节点可继续正常同步；若用户要求全部统一，创建新的规范化 epoch 和迁移计划。为了持续保持统一的远端作者，其他电脑应设置对应的 Author/Committer 身份。不能同时承诺“无条件保留协作者 OID”和“任何时候统一重写其身份”。

### 10.3 验证历史连续性

先确认远端当前 tip 是上次 R0 的后代，本机 tip 是预期 L0 的后代，并使用已有 mapping 判断节点是否已在本机或目标存在。遇到未知 parent、丢失对象、映射歧义或 rewrite 不能猜测。

远端 force push/rebase、本机历史 reset/rebase、目标 URL 指向另一套历史、checkpoint 丢失分别显示状态和差异，停止自动合并。导出规则变化要求后续历史迁移；导入规则变化按新版本分析未应用节点，旧规则预演不得继续应用。

不能只靠 tree 相同、patch 相同、提交数量或最近时间判定“同一个提交”。必要的跨目标去重只使用可验证的对象与映射关系。

1.3.1 的连续性检查先在持久 canonical 对象库中核对 checkpoint 的两个本机锚点，再判断其是否属于当前源分支。新 epoch 仅复制当前分支可达对象时可能没有旧锚点，不能直接在新发布对象库执行本机祖先检查。远端比较先读取旧 epoch 保存的精确发布对象；源分支历史变化、基线对象缺失和远端 rewrite 分别给出原因。本机不连续在认证与远端访问之前停止，现有 map/checkpoint 保留，恢复步骤见 [docs/PUBLISH_BASELINE.md](docs/PUBLISH_BASELINE.md)。

### 10.4 判定表

| 条件 | 结论 | 行为 |
|---|---|---|
| 工作区脏或有进行中操作 | 不能执行 | 阻断整批，显示文件与原因 |
| 本机与远端都无新节点 | 无需同步 | 更新检查时间 |
| 本机已包含恢复后的远端 tip | 无需重复合并 | 核对并更新 checkpoint |
| 本机没有新增节点、远端有新节点 | 可 fast-forward | 显示 diff 和身份恢复预览 |
| 本机新增、远端没有新增 | 有待发布的本机提交 | 保留本机，提供 push 计划 |
| 双方都有新增、隔离 merge 成功 | 可三方合并 | 创建包含本机当前 tip 的合并候选 |
| 双方都有新增、隔离 merge 冲突 | 需要人工处理 | 展示冲突；原目录保持原状态 |
| 任一方 rewrite 或祖先/映射异常 | 需重新建立同步关系 | 展示差异，禁止自动套用 |

“自动可合并”表示 Git 能无冲突合并，不代表程序业务行为正确。默认提供结果预览；用户可配置在隔离副本执行项目校验命令，V1 不自动运行未知项目脚本。

### 10.5 批量取回（1.5.0）

「从 B 取回」以「项目（或未分组仓库）× 另一台电脑」为单位：先做只读状态检查（`ls-remote` 与 checkpoint 比较；远端有变化时只 fetch 到隔离 publish 仓库），范围是有 B 新提交、双方分叉或 B 上新分支（未忽略）的仓库。范围内任一工作区预检不通过就整批阻断、不做任何分析，用户可以本次跳过该仓库后重新检查。每个分支独立分析：B 上历史被改写、本机历史不连续或分析失败只记录在该分支上，不影响其他分支；B 上删除的分支只提供「停止交接」。

合入时先对全部所选工作区再做一次整批预检，然后按仓库逐个调用应用：仓库内先建 B 的新分支，再更新未检出的分支，最后更新当前检出的分支；批量分析的计划只记录本分支的快照，因此前一个分支的合入不会让后面的计划失效。某仓库一个分支未成功就跳过该仓库其余分支，其他仓库继续；逐项结果与批次一起保存。

**跨分支复用（1.5.0 修订）**：B 把一个已交接的分支合进另一个分支（或从它拉出新分支）时，目标分支的远端新增里会出现兄弟分支已经发布过的提交。恢复这些提交前先查同一仓库、同一目标 URL、同一导出身份的兄弟目标：发布 OID 在兄弟目标已确认的远端历史上、对应的本机提交仍在兄弟分支的本机历史中、tree 与 parents 一致时，直接复用那个本机原提交，不再按导入规则重写身份——否则会生成作者不同的孪生提交，之后多个分支的映射也会对不上。远端新分支只继承与已确认分支共有的祖先映射。共有历史存在冲突映射或涉及不同的导出身份规则时，停止该分支的自动预演，让用户选定已确认的本机基线后重新预览。与所选基线冲突或导出规则不兼容的分支映射整组跳过；剩余映射仍有冲突时继续阻断。预览完成后由用户另行确认合入。

**远端读取次数**：状态检查已把有变化的分支 fetch 进对应的隔离 publish 仓库，批量取回的分析直接使用这次检查看到的远端 OID 与本地对象，不再重复 `ls-remote` / `fetch`，结束时也不再复核远端（计划即这次检查的快照，B 之后的新提交下次取回）。B 上的新分支只 fetch 一次。各仓库的检查与分析并行（最多 4 个），同一仓库内仍按 common directory 串行。

## 11. 应用结果与恢复

所有普通 merge 先在独立 staging 工作区完成。双方都有提交时生成一个 canonical merge commit，Author/Committer 使用该源仓库配置的本机身份，parents 保留双方 tip。

应用前再次核对源 path、branch、HEAD、工作区状态和计划版本，保存外部 bundle、ref 和配置快照。将候选对象导入原仓库的临时应用 ref，再使用 Git 的 `merge --ff-only` 将原当前分支推进到已经预演好的候选。候选必须包含计划时的本机 tip，不能在原仓库直接进行有冲突风险的 merge/rebase。

未检出的分支（包括 detached HEAD 时的所有分支）不经过工作区：候选导入临时 ref 后，先确认该分支没有被任何 linked worktree 检出，再用 `git update-ref refs/heads/<branch> <candidate> <计划时 OID>` 带旧值原子更新；随后核验分支 OID、HEAD、index、config 与工作区状态均未变化。当前检出的分支仍使用 `merge --ff-only`。

应用命令不执行未纳入计划的项目 hooks；需要自定义 merge driver、filters、LFS 或 checkout 行为时必须先识别并验证配置等价。不能预演用一套规则、应用再用另一套规则而声称结果一致。

成功后核对源 HEAD、tree、index、文件状态和 checkpoint，保留恢复记录；后续推送是另一个明确动作。

Git 的工作区文件更新不是跨全部文件的绝对原子事务。本程序锁无法阻止外部写入；应用期间的 I/O 错误、外部修改或中断发生时保留日志和恢复信息，重新读取实际状态，禁止盲目 `reset --hard` 回滚覆盖新文件。

## 12. 实时进度、取消与任务恢复

Git push 使用 `--progress --porcelain`：stdout 读取机器结果，stderr 读取 counting/compressing/writing/remote 等进度。解析 carriage return、分块 UTF-8、换行和服务端附加消息，持续 drain 双流避免 pipe 卡死。

展示当前阶段的真实百分比和可用的对象数、字节数、速率；服务器处理或网络等待阶段用不确定进度，不伪造整体百分比。只有退出结果与远端 ref 核验完成才显示发布成功。

GitRunner 以参数数组启动，使用独立 process group。取消先向整组发送中断，必要时升级终止并回收子进程，不能只停止 UI Task 留下 ssh/git 工作。app 重启后恢复未完任务的检查状态。

网络断开、取消或进程被杀时，服务器可能已经更新 ref，任务状态为“结果待核验”，重新读 refs 确认后再决定重试。映射和 checkpoint 不能先于远端核验提交成成功状态。

1.4.2 将完整历史能力结果按 git common directory 和选中分支的精确 HEAD 缓存在 inspector actor 内；失败和取消不写入缓存，HEAD 变化重新扫描。工作区状态、进行中的操作和锁、HEAD、index、有效身份与配置仍每次读取并复核。目录定位和 Git 路径查询合并调用；preflight 不读取仅用于展示的 remote、配置来源、分支列表和提交数量。已被其他能力阻断而跳过完整历史时，仍检查当前树的 attributes 与 gitlink，保留原有提示。

导出与导入按每批最多 128 个提交读取真实 canonical / published 对象，复用映射前核对 commit 类型、tree 和 parent 顺序。取消逐个启动对象读取进程，既有 target/epoch 隔离、身份命中预览、映射和 checkpoint 语义保持。

进度进入独立 ObservableObject；线程安全缓冲合并连续的百分比事件，每 100ms 发布一次，任务结束前刷新剩余事件并停止监视。SQLite 任务表以写入 revision 判断是否需要重读，内容相同不重新发布。阶段、消息和当前任务用时由独立 footer 展示；执行期间可切换任务记录和打开 Finder，修改与执行入口继续受任务状态控制。缓存仅存在于当前进程，不增加持久状态格式或数据库迁移。实测与回归见 [`docs/PERFORMANCE.md`](docs/PERFORMANCE.md)。

## 13. 边界与扩展能力

| 情况 | V1 处理 |
|---|---|
| 普通完整工作区、线性与 merge 历史 | 完整核心支持 |
| 多 remote、多目标、多个显式分支 | 独立配置和基线，明确任务范围 |
| worktree | 正确识别路径/common dir 和 branch 占用；同 common dir 串行 |
| shallow / partial clone | 扫描可展示，完整历史操作前提示补齐，不能悄悄导出缺失历史 |
| Git LFS | 检测并阻断未验证的数据迁移；后续增加 LFS fetch/push 与凭证、完整性支持 |
| submodule | 识别 dirty；含 gitlink 的发布/同步需显示其独立仓库和远端依赖，V1 不宣称已发布子仓库 |
| 自定义 merge driver / 外部 filters | 先识别，只有配置与预演/应用一致且可验证时启用 |
| GPG/SSH commit signature | 源签名保留，改写副本失效签名明确移除 |
| annotated tags / notes | 不默认发布，后续按对象类型单独处理 |
| Git replace / graft | 检测，使用真实对象语义或阻断，不能依赖本机虚拟历史误判 |
| bare 源仓库 | 可扩展为只读发布源，V1 以有工作区的目录为主 |
| HTTPS、agent-only 身份、复杂跳板 | 分认证类型显示能力，缺失条件明确报出 |

这些情况需要扫描时就显示能力状态，不能等到部分 push 成功后才发现遗漏重要对象或依赖。

## 14. 验证与证据

### 14.1 方案阶段的离线可行性验证

2026-11-08，在自动清理的临时目录中创建 source、bare 发布副本和协作者克隆，使用真实 Git 命令验证：

1. 历史身份改写改变 commit SHA
2. 恢复后的新提交准确指向保存的原本机基线
3. 新提交恢复身份后按一致导出身份重新生成，得到原远端 SHA
4. 本机没有新增提交时可 fast-forward
5. 双方修改不同文件时 Git 可以无冲突三方合并
6. 双方修改同一内容时正确列出冲突文件

上述验证是实现前的方案可行性证据，当时尚未建立完整 Swift 引擎与 UI。随后按 M0→M5 完成 Core 与桌面实现，并用真实临时仓库与本地 bare remote 重新验收；没有向正式业务远端写入。

当前 1.4.2 实现验收：94 个 Core tests、12 个 Release 桌面 tests 全量通过，CLI 六组完整双向流程通过；新增缓存后状态/配置复核、HEAD 变化后历史 LFS 检测、真实映射对象批量校验、任务 revision 持久恢复，以及 24,001 提交扫描中的阶段、导航和取消。原目标显式覆盖、预览/取消不切换基线、远端备份恢复、并发与 lease 保护、重启后增量及双向同步继续通过。项目归属、多分支目标、独立 Co-Author、空间保留/固定/清理与压缩和旧格式备份恢复保持。Release `.app` 与两个 helper 均为 arm64、Mach-O minOS 14.0。详见 [`docs/ACCEPTANCE.md`](docs/ACCEPTANCE.md) 和 [`docs/evidence/verification.json`](docs/evidence/verification.json)。

### 14.2 实现验收范围

除了上述场景，覆盖多历史作者、Author/Committer 不同、merge parent 顺序、映射持久化后重启、两个目标不同身份、A 成功 B 失败、远端并发变化、远端 rewrite、本机 rewrite、dirty batch、SSH key 绑定、passphrase、日志脱敏、取消后服务器已接收、磁盘失败、非 ASCII 文件名与二进制 commit message。

本地自动化证据与仍需外部条件的项目在验收记录中分开列出。正式 SSH/HTTPS 账号、Keychain/passphrase/硬件、branch protection/真实断网、macOS 14 与 Git 2.39 实机、Developer ID/notarization 尚待专门联调。

### 14.3 官方参考

- Git commit identity：https://git-scm.com/docs/git-commit
- Git 对象读取与写入：https://git-scm.com/docs/git-cat-file 、https://git-scm.com/docs/git-hash-object
- Git ancestry 与合并：https://git-scm.com/docs/git-merge-base 、https://git-scm.com/docs/git-merge
- Git push 与 lease：https://git-scm.com/docs/git-push
- OpenSSH 配置：https://man.openbsd.org/ssh_config
- OpenSSH 运行与诊断：https://man.openbsd.org/ssh
- Apple Process：https://developer.apple.com/documentation/foundation/process

上述 commit identity、OID 随内容变化、对象/merge/lease、SSH IdentityFile 累加语义和 Process 的参数调用方式已通过本次 Context7 文档查询核对。
