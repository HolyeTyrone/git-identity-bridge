# Git Identity Bridge 前端重构设计（1.5.0）

- 日期：2026-12-02
- 状态：已确认，已实现
- 原型：[`2026-12-02-ui-redesign-prototype.html`](2026-12-02-ui-redesign-prototype.html)（原型 v3，可点击，含「功能对照」页）
- 依据：`AGENTS.md`、`DESIGN.md`、`DEVELOPMENT_PLAN.md`。安全规则以 AGENTS.md 为准；界面以本文和原型为准。

## 1. 背景与目的

用户的实际用法（已确认）：

- A 电脑是主力机，只有 A 运行本工具。一个项目包含多个 Git 仓库，每个仓库绑定 A 的云端 remote，作者是 A 身份。
- 切到 B 电脑前，在 A 上用本工具把项目里每个仓库改写成 B 的作者和邮箱，推到 B 专用的云端地址（与 A 不同）。同一项目里不同仓库在 B 上可能用不同身份。
- B 上用普通 git clone / pull / push，不装本工具。
- 回到 A：本工具从 B 云端取回新提交，还原成 A 的作者和邮箱，合进 A 的本地仓库；之后用户照常 push 到 A 云端（本工具不参与）。
- 两边本地文件夹看到的作者、邮箱、remote 始终不变。

现有界面的问题：

- 按「仓库 → 目标 → 分支」组织，取回、推送都要逐个分支操作；项目有多个仓库时，一次完整的「从远端同步到本地」步骤繁多。
- 合入只能针对当前检出的分支，其他分支要先手动切换。
- 前置条件（本机身份、首次发布）要点下去才报错。
- 彩色字母方块图标、副标题和说明文字过多，观感差。

目的：以「项目 × 另一台电脑」为单位，日常只用两个按钮——**交给 B**、**从 B 取回**，各一页确认；界面原生、简洁。

## 2. 目标、非目标、反目标

**目标**

1. 从 B 取回：点一次 → 自动只读检查与隔离预演 → 一页汇总 → 确认一次 → 全部合入。覆盖项目内所有仓库、所有交接分支，以及 B 上新建的分支。
2. 交给 B：一页确认，推送后逐个核对远端。
3. 一页「交接设置」完成项目 × 电脑的配置：默认值首次从电脑档案复制，之后属于这个项目；可逐仓库覆盖地址、分支、作者规则、协作者规则、SSH。
4. 原界面的全部功能都有位置（原型「功能对照」页逐项列出），不丢能力。
5. 原生 macOS 外观：SF Symbols 线性图标、单行侧栏、没有彩色字母方块、尽量少的副标题和说明文字。

**非目标**

- B 电脑上运行本工具。
- 由本工具推送源仓库自己的 remote（A 云端）。
- 通过 GitHub / GitLab API 创建远端仓库（违背「不把内容交给额外服务」）。
- 内置三方冲突编辑器（仍然是打开隔离副本处理）。
- 修改 AGENTS.md 的任何安全规则。

**反目标**（即使功能可用也算失败）

- 任何未经确认的源文件夹写入或远端写入；任何自动 stash / commit / reset / clean；裸 force push。
- 隐藏被阻断的仓库，或静默跳过（跳过必须是用户点「本次跳过」）。
- 日常路径退回到逐分支操作。
- 界面出现大段说明、副标题堆叠、彩色字母方块。

## 3. 约束

- AGENTS.md 全部规则，尤其：
  - 远端写入前展示目标 URL、分支、身份规则、SSH profile 和影响范围。
  - 本次操作范围内任一工作区有 staged / unstaged / 未忽略 untracked / 进行中的 Git 操作 → 整批阻断并列出原因。
  - 源仓库只在「合入本机」和「修改源 remote」两个独立功能里被写入，均先展示计划。
  - 替换已有远端历史 = 迁移计划 + 明确 expected OID 的 lease。
  - 核心 Git 回归测试使用真实仓库、真实对象和真实合并。
- macOS 14+ arm64，Swift 6，SwiftUI + AppKit，不加第三方依赖。
- SQLite 保持 schema 2（理由见 §7.7）。
- 已有数据（项目、仓库、发布目标、map、checkpoint、计划、备份）必须原样可用。

## 4. 实现方案

| 方案 | 做法 | 取舍 |
|---|---|---|
| **A. 重写 App 层，Core 增加薄的「交接」层（采用）** | 删掉 `App/` 现有视图与 `AppModel`，按原型重写；Core 新增电脑档案、交接绑定、项目级状态检查、批量取回 / 交出、未检出分支合入 | 结构与新信息架构一致；新规则在 Core 里，可用真实仓库测试；代价是 UI tests 全部重写、一次性工作量大，用「功能对照」做完整性清单 |
| B. 在现有界面上逐步改造 | 保留 AppModel 和页签结构，逐块换皮、改路由 | 每一步都能发布；但旧的「仓库 → 页签 → 分支」结构和新的「项目 × 电脑」冲突，胶水代码多，现有代码质量问题保留 |
| C. 只重写 UI，批量逻辑放 ViewModel | Core 只加未检出分支合入 | Core 改动最少；但整批阻断、批量调度这些业务规则进了 UI 层，违反「ViewModels 不承担 Git 算法和数据库事务」，只能靠 UI 测试覆盖 |

采用 A（我的决定，请确认）：符合 AGENTS.md「先证明算法和恢复路径，再完善 UI」。实现顺序：先 Core（§7，带真实仓库测试），再 App（§8）。

## 5. 概念模型

| 界面概念 | Core 表示 |
|---|---|
| 项目 | `ProjectRecord`（已有） |
| 仓库 | `RepositoryRecord`（已有） |
| 未分组 | 不属于任何项目的仓库（已有） |
| 另一台电脑（电脑档案） | 新增 `PeerProfile`，存在 `plans` 表，kind `peer-profile`。它只是**新交接范围的初始值**和身份预设 |
| 交接范围 | 一个项目，或一个未分组的仓库（§6.13）。代码里叫 `HandoffScope`：`.project(UUID)` / `.repository(UUID)` |
| 交接默认值（范围 × 电脑） | 新增 `HandoffDefaults`，存在 `plans` 表，kind `handoff-defaults`：B 上的作者、取回还原方式、地址模板、SSH。首次建立时从电脑档案复制 |
| 某仓库交给某电脑 | 一个发布目标组：同一 `groupID`（`presentationID`）下的若干 `PublishTarget`，每个分支一个；再加 `PeerProfile.bindings` 里的一条 `HandoffBinding` |
| 交接设置页（范围 × 电脑） | `HandoffDefaults` + 范围内各仓库的绑定 |
| 一次「从 B 取回」 | 新增 `ReceiveBatch`，存在 `plans` 表，kind `receive-batch`，引用各分支的 `SyncPlan` |
| 一次「交给 B」 | 已有 `PublishBatch` |

规则：

- 每个（仓库，电脑）最多一个绑定，即一个 B 云端仓库；一个目标组只属于一台电脑。
- 绑定记录：哪个目标组属于哪台电脑；地址、作者、SSH、取回还原这几项各自是「跟随默认」还是「单独设置」；分支模式（全部 / 选择）；被忽略的 B 分支。实际的 URL、规则、SSH、分支仍全部在 `PublishTarget` 里，epoch / map / checkpoint 的语义不变。
- 「跟随默认」跟随的是本范围的 `HandoffDefaults`，不是电脑档案。修改电脑档案默认只影响以后新建的交接范围；保存时可以勾选「同时更新 N 个范围中跟随默认的仓库」（列出受影响的仓库，可能产生历史迁移）。这样改一个项目，不会意外让其他项目变成迁移。

## 6. 界面

视觉以原型 v3 为准。下面列出每个页面必须有的内容和状态，排版细节参照原型。

### 6.1 窗口与侧栏

- `NavigationSplitView`：侧栏 + 内容，最小 1060×700。
- 侧栏分组，全部单行，线性 SF Symbol，用强调色着色：
  - 项目（`square.3.layers.3d`）：行尾在 B 有待取回时显示蓝色「↓ N」，有待交出时显示橙色「↑ N」，已同步不显示。
  - 未分组（`folder`）：不属于项目的仓库。
  - 另一台电脑（`laptopcomputer`），末尾「添加电脑」。
  - 底部固定：「任务与恢复」（`list.bullet`，行尾显示需要处理的数量），「设置」（`gearshape`，打开设置窗口）。
- 支持搜索筛选；拖入文件夹即添加到当前项目；右键菜单见 §6.11。

### 6.2 主界面（项目总览）

**工具栏**：项目名；「交接对象」下拉（一个项目可交给多台电脑，按项目记住选择）；上次检查时间（点击即重新检查）；交接设置（图标按钮）；「交给 B」；「从 B 取回 · N」；「⋯」菜单。哪个方向有内容，哪个按钮是主按钮。

**内容**

- 提示条：仅在有需要处理的任务时出现，例如「api-server 有 1 个推送结果待核验 · 去核验」。
- 仓库表（仓库 | 本机 | B 电脑 | 作者 | ›）：
  - 本机：当前分支 + 干净的状态点，或「N 个未提交」「进行中：rebase」等。
  - B 电脑：汇总各交接分支——「↓ N 个新提交」「新分支 x」「需合并 · B n / 本机 m」「已同步」「未交给过 B」「远端历史已变化」「B 上已删除 x」「本机已删除 x」「连接失败」「未设置交接」。被忽略的 B 分支和已停用的分支不计入，也不影响主按钮。
  - 作者：「A 名 → B 名」，单独设置的显示为紫色。
  - 点击行进入仓库详情。
- 最近交接：最近两次批次（时间 · 方向 · 仓库数），「全部」跳到任务与恢复。

**只读检查时机**：启动后检查当前项目；切换项目；⌘R；点击上次检查时间。其他项目的侧栏计数用上次检查的结果（持久化，见 §7.3）。

### 6.3 从 B 取回（sheet）

流程：点击 → 检查中（逐仓库进度，可取消）→ 汇总 → 「合入本机 · N 个仓库」→ 合入进度 → 完成。

- **范围**：只包含有待取回内容的仓库（B 有新提交或新分支）；其余收成一行「x、y 无新内容」。
- **整批阻断**：范围内任一仓库预检不通过（未提交改动、进行中操作、锁、能力限制），就不出汇总，而是显示阻断卡片：仓库、原因、文件列表，以及「在 Finder 中打开」「本次跳过」「重新检查」。「本次跳过」把该仓库移出本批并重新检查。
- **每个分支一张卡片**（仓库只有一个交接分支时，卡片即代表仓库）：
  - 勾选（默认选中）、仓库名、结论标签（快进 / 合并·无冲突 / 冲突 / 新分支 / 已包含 / 远端历史已变化）、分支、提交数。
  - B 的新提交：显示前 2 条标题和时间，「还有 n 个」可展开。
  - 作者还原：「B 身份 → 本机身份」。「修改」打开还原身份面板（本机默认 / 指定 / 保留 B 原样），保存后只重新检查这个仓库。
  - 文件：修改 n · 新增 n · 删除 n · 重命名 n · +x −y。「查看差异」打开差异窗口（左侧文件列表，右侧 diff）。
  - 新分支子行：勾选、分支名、提交数；⋯ 菜单：改本机分支名（默认与远端同名）、忽略这个分支。取消勾选只表示「这次不取」，下次还会出现；「忽略这个分支」写入绑定，之后不再提示、不计数，可在交接设置的高级面板里取消忽略。
  - B 上删除了已交接的分支：灰色一行「B 上已删除 develop」，按钮「停止交接」（停用该分支目标，保留 map / checkpoint）。不需要取回，不阻断其他仓库。
  - 分支未检出时显示一行「develop 未检出，只更新分支」。
  - 冲突：列出冲突文件，按钮「打开隔离副本」「我已解决」（验证人工解决）「本次跳过」。
  - 无法自动处理的情况（远端 force push、本机 reset、基线对象缺失）：红色卡片，一句原因，「查看恢复记录」。
- **底部**：盾牌图标 +「合入前自动备份」；「取消」；「合入本机 · N 个仓库」（N = 已勾选且可应用的数量）。
- **完成**：逐项结果（快进 / 新建分支 / 合并）。失败或需检查的项显示原因，并链接到任务与恢复。

### 6.4 交给 B（sheet）

流程：检查并在隔离副本中改写 → 汇总 → 「推送到 B · N 个仓库」→ 推送进度（Git 真实阶段、百分比、速率）→ 完成。

- **范围**：有待交出内容的仓库（本机有新提交，或从未交给过 B）；其余收成一行「x 无新提交」。整批阻断规则同 §6.3。
- **每个仓库一张卡片**：
  - 勾选、仓库名、方式标签（追加 / 首次推送 / 覆盖历史）、分支、提交数。
  - 地址与目标分支。
  - 逐个身份的变化（原 → B，附提交数），协作者的移除单独一行。
  - 移除的失效签名数。
  - 认证方式：SSH key、HTTPS 凭证或本机 bare。
- **分支的增减**：
  - 本机新建的分支：分支模式为「全部」时，作为「首次推送」子行出现，默认勾选；模式为「选择」时不出现。取消勾选只表示「这次不推」。
  - 本机删除了已交接的分支：灰色一行「本机已删除 x」，按钮「停止交接」。它不参与本次推送，也不阻断其他仓库（这不是工作区状态问题，不适用整批阻断）。
  - B 上删除了已交接的分支：该分支默认不勾选，显示「B 上已删除」，按钮「停止交接」或「重新推送到 B…」。后者走覆盖确认（空 expected 的 lease），不会自动执行。
- **不能直接推送的情况**：
  - B 上有未取回的提交：橙色「需先取回」，主按钮「先从 B 取回」，次要按钮「覆盖远端历史…」。
  - 本机历史不连续：红色「历史不连续」，「覆盖远端历史…」「查看恢复记录」。
- **覆盖远端历史**（单独的 sheet，每个分支分别确认）：显示 B 上会丢失的提交数、新推送的提交数、变化的文件、旧远端的备份状态。勾选「确认覆盖 \<分支\>」后才能点红色的「覆盖」。执行时使用 `--force-with-lease=<ref>:<expected>`。
- **底部**：盾牌图标 +「推送后逐个核对远端」；「取消」；「推送到 B · N 个仓库」。
- **完成**：逐个仓库显示「已确认」。首次推送的仓库给出在 B 上 clone 的命令（可复制）；覆盖过历史的给出 B 上强制更新的命令（可复制，附一句后果说明）。结果待核验的项进入任务与恢复。

### 6.5 交接设置（sheet，范围 × 电脑）

**顶部默认值**（属于本范围 × 电脑，即 `HandoffDefaults`；第一次打开时从电脑档案复制）。在这里改，只影响本范围里跟随默认的仓库：

- B 上的作者：姓名、邮箱、预设菜单、「提交者同作者」开关。
- 取回时还原为：本机默认 / 指定 / 保留 B 原样。
- 地址模板：界面显示 `{仓库名}`，存储为 `{repoName}`。
- SSH：选择 key，并显示指纹。

**仓库表**：参与 | 仓库 | B 上的地址 | 分支 | B 上的作者 | 连接 | 高级…

- 单独设置的值显示为紫色。
- 地址框菜单：使用地址模板 / 从源 remote 填入 / 选择本机 bare 仓库。

**高级面板**（每个仓库）：

- 分支：全部 / 选择；可设置在 B 上使用不同的分支名。分支模式是持续生效的规则：「全部」= 现在和以后的本机分支都交接（新分支在「交给 B」时作为首次推送出现）；「选择」= 只交接勾选的分支。「当前分支」只是快捷按钮，效果是只勾选当前分支的「选择」模式。
- 被忽略的 B 分支列表，可取消忽略。
- B 上的地址。
- SSH：单独指定 key。
- 协作者署名：推送、取回各自设置，可选保留 / 移除 / 统一 / 映射。
- 推送时的作者：统一 / 逐个映射 / 保留。逐个映射时，映射表列出完整历史中的身份和提交数，支持批量填充、恢复原身份、添加身份；「提交者同规则」开关。
- 取回时还原为：跟随默认 / 本机默认 / 按映射反向 / 保留 / 指定。存的是方式而不是展开后的值：选「本机默认」时，之后在仓库详情里改了本机默认身份，还原规则会跟着更新；选「按映射反向」时，跟着导出映射更新。
- 协作者规则默认都是保留，只在高级面板里改。

**检查连接**：逐个仓库做只读 `ls-remote`，显示服务器接受的 key 或错误信息；遇到未知主机时弹出「核对主机指纹」。

**前置条件**：仓库缺少本机默认身份、而还原规则又依赖它时，表格行直接标红并给出「设置本机身份」，不能保存。

**保存**：只改本工具的配置。改了导出作者或地址的仓库，下次交给 B 会成为历史迁移（需要覆盖确认），保存时用一行提示列出受影响的仓库。

首次「交给 B」而本范围还没有该电脑的绑定时，先打开本页，保存后直接进入 §6.4。

### 6.6 仓库详情（从主界面点击行进入，可返回）

卡片：

- 工作区：位置、当前分支、HEAD、进行中的操作、能力检查；技术详情折叠。
- 作者身份：当前生效的 Author / Committer，来源折叠；本机默认身份 +「修改」。
- 源仓库远端：fetch / push，生效地址折叠。「修改…」分两步：编辑 → 前后对照后确认。
- 与当前交接对象：各分支的同步时间和状态、新分支、地址。
- 历史中的身份：默认统计最近 1000 个提交，可扫描完整历史。
- 未归类的发布目标（§6.10）：「归类到电脑…」。

⋯ 菜单：扫描完整历史、交接设置、覆盖 B 上的历史…、移到项目、重新定位…、移除管理记录…

### 6.7 电脑档案（侧栏选中某台电脑）

- 这一页的值是新交接范围的初始值，不随时联动已有项目。保存时如果有范围在跟随这些值，提供可选勾选「同时更新 N 个范围中跟随默认的仓库」，并列出受影响的仓库。
- 默认作者：姓名、邮箱、提交者同作者、其他身份预设。
- 云端地址模板，并预览展开结果。
- SSH：自动或固定 key。key 从本机候选中选（`~/.ssh`、ssh config 引用、ssh-agent），显示指纹，以及服务器最近一次接受的指纹。
- 使用这台电脑的项目列表，带计数，可跳转。

⋯ 菜单：检查全部连接、核对主机指纹、删除（仅在没有绑定时可用）。

「添加电脑」sheet：名称、作者、地址模板、SSH。

### 6.8 任务与恢复

- 分段筛选：全部 / 需要处理 / 进行中；按项目筛选；刷新。
- 表格：状态图标、时间、项目 · 仓库、操作、状态标签。
- 选中后显示详情：
  - 待核验的推送：计划推送的 OID、推送前的远端；「重新核验」「日志」。
  - 需检查的合入：合入前 HEAD、目标结果、备份路径；「核验当前状态」「显示备份」「日志」。
  - 未执行的推送计划：「重新打开」「丢弃」。
  - 已完成的合入：恢复记录、备份；「固定」。
  - 成功的历史替换：强制更新命令 + 复制。
- 底部：实时事件（当前会话；完整的脱敏日志按任务保存）。

### 6.9 设置窗口（⌘,）

四个页签：

- 通用：Git 路径、版本与能力检测、选择 Git；OpenSSH 版本；数据目录。
- 身份预设：名称、身份、可选的 key。
- 备份与恢复：创建完整备份；从备份恢复到新目录。
- 空间：占用统计、保留份数、自动清理开关、合入前备份列表（可固定）、预览清理、检查压缩、最近结果。

### 6.10 首次使用与旧数据归类

**欢迎页**（还没有项目时）：

- 线性插画（`desktopcomputer` ⇄ `laptopcomputer`）和一句标题。
- 三步：新建项目 / 添加电脑 / 交给它，回来取回。
- 两个按钮：新建项目、添加电脑。
- Git / OpenSSH 状态；缺失时给出安装命令行工具或选择 Git 的入口。

**新建项目 sheet**：名称；拖入或选择文件夹（可多选）；逐个显示识别结果（分支、未提交改动、不是 Git 仓库）。

**旧数据归类**：升级后首次启动时，如果存在未绑定的启用目标组，就弹出一次（可以稍后再处理）。

- 列出每个目标组：仓库、目标名、URL、分支数、上次同步时间。
- 为每组选择「属于哪台电脑」：已有电脑 / 用这一组新建电脑（预填作者 = 该组导出规则中的统一身份，地址模板留空）/ 暂不归类。
- 只写绑定，不改目标本身，不 bump epoch；迁移过来的绑定各项标记为「单独设置」。
- 归类后的绑定：分支模式为「选择」，勾选的是该组当前启用的分支；取回还原方式标记为「单独设置」，并保留现有导入规则。
- 未归类的组不参与交接，在仓库详情的「未归类的发布目标」里可以随时归类。数据完整保留。

### 6.11 菜单与快捷键

- 工具栏 ⋯：重新检查 ⌘R、添加仓库… ⇧⌘O、编辑项目…、在 Finder 中打开全部仓库、交接设置…、交接记录、移除项目分组…
- 仓库行右键：仓库详情、在 Finder 中打开、交接设置…、移到项目 ▸、重新定位…、移除管理记录…
- 侧栏项目右键：编辑项目…、添加仓库…、新建项目…、移除项目分组…
- 交接对象菜单：电脑列表（当前项带 ✓）、添加电脑…
- 保留现有行为：⌘, 打开设置；退出时如有任务在运行，先取消再退出。

### 6.12 视觉与文字规范

- 使用系统语义色，自动适配深色模式；强调色跟随系统设置。
- 图标只用 SF Symbols 线性样式，不用彩色字母方块或渐变图块。
- 侧栏行一律单行；工具栏和 sheet 只放标题，不加副标题。
- 文字只保留数据和操作。确有必要的说明压缩成一句，放在相关控件旁；更长的解释放进 `.help()`。安全提示统一为「盾牌图标 + 短语」。
- 状态用小号着色胶囊（快进 / 合并 / 冲突 / 首次推送等），计数用纯文字。

### 6.13 未分组的仓库

- 未分组的仓库可以照常交接：侧栏点它，内容区显示与项目总览相同的页面，表格只有这一行，工具栏、交接设置、取回 / 交出都一样，范围就是这一个仓库（`HandoffScope.repository`）。
- 它的交接默认值按（仓库，电脑）单独保存，首次从电脑档案复制。
- 仓库在项目之间移动、或者在项目与未分组之间移动时，发布目标保持不变，不重新落地，也不 bump epoch。新范围的默认值与它当前的值不同时，它的「跟随默认」标记会改为「单独设置」，保留原值。

## 7. Core 改动

全部在 `Packages/GitBridgeCore`，新增 `Handoff.swift`（模型 + `BridgeEngine` extension）。每一项都先写真实仓库测试。

### 7.1 电脑档案与绑定

```swift
public enum HandoffScope: Codable, Hashable, Sendable { case project(UUID), repository(UUID) }

public enum RestoreMode: Codable, Hashable, Sendable {
    case localDefault            // 仓库的本机默认身份（随它变化重新落地）
    case reverseMapping          // 导出映射的反向（随导出映射变化重新落地）
    case preserve                // 保留 B 原样
    case identity(Identity)      // 指定身份
}

public struct HandoffSettings: Codable, Hashable, Sendable {   // 电脑档案与范围默认值共用
    public var author: Identity
    public var committer: Identity?      // nil = 同作者
    public var restore: RestoreMode      // 不允许 .reverseMapping
    public var urlTemplate: String       // 含 {repoName}；可为空
    public var ssh: SSHProfile
}

public struct PeerProfile: Codable, Hashable, Identifiable, Sendable {
    public var id: UUID
    public var name: String
    public var initial: HandoffSettings  // 新交接范围的初始值
    public var extraIdentities: [Identity]
    public var bindings: [HandoffBinding]
}

public struct HandoffDefaults: Codable, Hashable, Sendable {
    public var scope: HandoffScope
    public var peerID: UUID
    public var settings: HandoffSettings
}

public struct HandoffBinding: Codable, Hashable, Sendable {
    public var groupID: UUID                 // 目标组 presentationID
    public var repositoryID: UUID
    public var urlFollowsDefault: Bool
    public var identityFollowsDefault: Bool
    public var sshFollowsDefault: Bool
    public var restore: RestoreMode?         // nil = 跟随默认
    public var branchMode: BranchMode        // .all / .selected
    public var ignoredRemoteBranches: [String]   // refs/heads/...
}
```

- 存储：
  - `PeerProfile` 存在 `plans` 表，kind `peer-profile`，id = `PeerProfile.id`（新 UUID，不会和已有行冲突）。
  - `HandoffDefaults` 存在 kind `handoff-defaults`，id 由（scope, peerID）经 SHA-256 命名空间派生。
- API：
  - 电脑：`peers()`、`savePeer(_:applyToFollowingScopes:)`、`deletePeer(_:)`（有绑定时拒绝）。
  - 默认值：`handoffDefaults(scope:peerID:)`（不存在时返回从电脑档案复制的值）。
  - 归类：`bindTargetGroup(groupID:to:)`（旧数据归类，只写绑定）。
- 校验：
  - 名称非空且唯一。
  - 身份用 `Identity.validate`。
  - 模板展开后用 `TargetURL.parse` 校验。
  - 每个（仓库，电脑）只有一个绑定；每个 groupID 只属于一台电脑。
- 锁：`configuration` + 相关仓库的 common dir，与 `saveTargets` 一致。

### 7.2 交接设置落地为发布目标

`saveHandoff(scope:peerID:defaults:repositories:)`，保存本范围的 `HandoffDefaults`；每个仓库一份草稿，包含：

- 是否参与；
- 分支模式与分支映射（sourceRef → targetRef 列表）；
- URL，或跟随模板；
- 导出的 Author / Committer / Co-Author 规则，或跟随默认；
- 取回还原方式，或跟随默认（Co-Author 导入规则单独设置）；
- SSH，或跟随默认；
- 被忽略的 B 分支。

落地方式：

- 在该仓库的目标组里，为每个选中的分支生成或更新一个 `PublishTarget`（groupID = 组 id）。
- 未选中的分支设为 `enabled = false`，保留 map / checkpoint；不参与的仓库所有分支设为 `enabled = false`。
- 统一调用现有 `saveTargets`，沿用它的 URL / ref / 规则校验、规则变更 bump epoch、同组冲突检测。
- 额外跨仓库检测规范化 URL + 目标 ref 的冲突（模板可能给不同项目中同名的文件夹生成相同地址）。
- 分支模式「全部」：为当前所有本机分支生成目标。之后新建的本机分支在 `prepareSend` 时补建目标（§7.6）。
- 规则展开：
  - 跟随默认的导出规则：Author = `.unify(defaults.author)`，Committer = `.unify(defaults.committer ?? defaults.author)`。
  - 还原方式：`.localDefault` → `.unify(repository.localAuthor)` / `.unify(repository.localCommitter)`，仓库缺少本机身份时拒绝保存；`.reverseMapping` → 导出映射的 to→from；`.preserve` → `.preserve`；`.identity(x)` → `.unify(x)`。
- 绑定、默认值与目标在同一组锁下保存；`saveTargets` 失败则都不写。
- **重新落地**（同样走 `saveTargets`；规则或 URL 改变会 bump epoch）只在下面几种情况发生：
  - 交接设置页修改了本范围默认值 → 本范围内跟随默认的仓库。
  - 仓库的本机默认身份改变（`saveRepository`）→ 还原方式为 `.localDefault` 的绑定（只改导入规则，按 DESIGN §10.2 不需要远端迁移）。
  - 导出映射改变 → 还原方式为 `.reverseMapping` 的同一绑定。
  - `savePeer(applyToFollowingScopes: true)` → 用户勾选的那些范围。
  - 导出规则或 URL 改变 → 下次交出成为迁移计划，必须走覆盖确认。返回受影响的仓库列表，供 UI 用一行提示。
- 仓库换范围（项目之间或进出未分组）**不**重新落地，规则见 §6.13。

### 7.3 只读状态检查

`handoffStatus(scope:peerID:) -> HandoffStatus`

- **每个仓库**：`inspect(includeHistory: false)` 得到当前分支和问题列表。不写源仓库（GitRunner 已设置 `GIT_OPTIONAL_LOCKS=0`）。
- **每个交接分支**：
  - 本机新提交数：在源仓库只读执行 `rev-list --count <checkpoint.localHeadAtSync>..<branch>`。
  - 远端：用 `ls-remote` 与 `checkpoint.remoteHead` 对比。不同时，fetch 到该分支基线 epoch 的 publish.git 中的临时 ref，计算 `rev-list --count`，并判断是否为后代（否则是远端 rewrite）。临时 ref 用后删除。
  - 结论：`synced / remoteAhead(n) / localAhead(n) / diverged(remote:n, local:m) / notPublished / remoteRewritten / localRewritten / remoteDeleted / localDeleted / error(String)`。
  - 只统计启用的目标；已停用的分支即使 B 上还有更新也忽略。
- **新分支**：
  - B 上的：沿用 `discoverRemoteBranches` 的逻辑，每个目标组 URL 执行一次 `ls-remote --heads`，去掉绑定里被忽略的和已停用目标对应的分支。
  - 本机的：分支模式为「全部」时，列出还没有目标的本机分支（算作待交出）。
- **持久化**：结果存为 `plans` kind `handoff-status`，id 由（scope, peerID）经 SHA-256 命名空间派生（与 discovery 修复的方式相同），供侧栏计数和「上次检查」时间使用。
- 单个仓库网络失败不影响其他仓库，该仓库显示「连接失败」。

### 7.4 批量取回

`prepareReceive(scope:peerID:excluding:localBranchNames:) -> ReceiveBatch`，以及 `applyReceive(batchID:selection:)`。

**prepareReceive**

- 范围：状态为 remoteAhead / diverged / 有（未忽略的）B 新分支 的仓库，减去 excluding。remoteDeleted 的分支不分析，只在汇总中显示「停止交接」。
- 先对范围内仓库整体做 `preflight`。有阻断 → 返回 `ReceiveBatch(blocked:)`，带每个仓库的 `PreflightIssue`，不做后续分析。
- 逐个分支分析：
  - 有 checkpoint → `analyzeSync`；
  - B 上的新分支 → `analyzeRemoteBranch`（本机分支名默认同名，可通过 localBranchNames 指定）。
  - 单个分支分析失败（如远端 rewrite）只记录在该分支上，不影响其他分支。
- `ReceiveBatch` 存在 `plans` kind `receive-batch`，包含各 `SyncPlan` id、阻断和失败信息、范围。

**applyReceive**

- 按仓库顺序、仓库内按分支顺序调用 `applySync`。
- 某仓库有一个分支未成功（failed / needsRecovery）→ 跳过该仓库剩余的分支，继续处理其他仓库；返回逐项结果。

「本次跳过」= UI 把该仓库加入 excluding，重新调用 `prepareReceive`。

### 7.5 合入未检出的分支

扩展 `applySyncLocked`。当 `plan.target.sourceRef` 不是当前检出的分支时（快进和合并候选都适用，因为候选总是包含本机 tip）：

1. 与现有流程一样先复核、备份（bundle 该分支）、把候选导入临时 ref。
2. 检查该分支没有被任何 linked worktree 检出（`git worktree list --porcelain`），否则阻断。
3. 执行 `git update-ref refs/heads/<branch> <candidate> <计划时的本机 OID>`：带旧值校验，原子更新。
4. 核验：分支 OID == candidate；HEAD、index digest、config digest、工作区状态与计划时一致。
5. 写 checkpoint，删除临时 ref。失败时与现有逻辑一样进入 not-applied / needsRecovery，不自动回滚。

当前检出的分支仍走现有的 `merge --ff-only`。这项改动要同步更新 DESIGN.md §11。

### 7.6 批量交出与结构化失败原因

- `prepareSend(scope:peerID:excluding:replacementTargetIDs:)`：
  - 范围：状态为 localAhead / notPublished / diverged 的仓库，以及分支模式为「全部」且有新本机分支的仓库，减去 excluding。diverged 在计划阶段会得到「需先取回」。
  - 分支模式为「全部」时，先为新本机分支补建启用的目标（同组、目标分支默认同名，走 `saveTargets`）。这只写本工具配置；补建失败（如目标分支已被其他目标占用）记录为该分支的失败，不影响其他分支。
  - localDeleted 的分支不进入计划（不能交给 preflight，否则会整批报「分支无 commit」），汇总里显示「停止交接」。remoteDeleted 的分支默认不进入计划；用户选择「重新推送到 B…」时作为 replacementTargetIDs 传入，走覆盖确认。
  - 调用现有 `preparePublish(repositoryIDs:targetIDs:replacementTargetIDs:)`，targetIDs = 该电脑绑定的启用目标去掉上面排除的分支。
- `stopHandoff(targetID:)`：「停止交接」= 停用该分支目标（`enabled = false`），保留 map / checkpoint。
- `PlanningFailure` 新增可选字段 `kind: PlanningFailureKind?`：
  - 取值：`remoteAhead / localHistoryChanged / remoteHistoryChanged / baselineMissing / authentication / other`。
  - 在 `preparePublishLocked` 现有抛错的位置赋值。
  - 旧 JSON 解码为 nil，UI 按 other 处理。
- 执行仍然是 `executePublish`，不变。

### 7.7 兼容性

- **不升级 schema**：
  - 新数据都是 `plans` 表里的新 kind：`peer-profile`、`handoff-defaults`、`handoff-status`、`receive-batch`（先例：1.4.0 的 `storage-policy`）。
  - `PlanningFailure.kind` 是可选字段，nil 时 JSON 中省略。
  - 旧版本 App 打开新数据库时会忽略这些行和未知字段，可以回退版本。
  - 备份 / 恢复格式不变。
- **plans 行 id 不能冲突**：PeerProfile 用新 UUID；按组或项目派生的 id 一律用 SHA-256 命名空间派生。
- 不改动 `PublishTarget`、`MappingEpoch`、`CommitMapping`、`SyncCheckpoint` 的字段与指纹。

## 8. App 架构

删除 `App/` 下现有视图和 `AppModel`，新建以下几个对象（`@MainActor` + Observation 框架的 `@Observable`）：

- **`AppState`**：当前选择（项目 / 未分组仓库 / 仓库详情 / 电脑 / 任务页），每个交接范围的当前交接对象（UserDefaults），sheet 路由。
- **`LibraryStore`**：缓存并刷新项目、仓库、电脑、绑定、目标，只调用 Core 的 public API。
- **`HandoffController`**：状态检查；取回 / 交出流程的状态机（idle → checking → review / blocked → applying → done）；把进度事件按 task 归并到仓库。
- **`TaskCenter`**：任务列表，按 revision 刷新；实时事件，保留现有的 100ms 节流。

其他：

- 所有写操作经过 Core 的锁。UI 保证同一时间只有一个写流程（与现在相同）；只读检查可以和浏览并行。
- 不新增依赖。Helper（SSH / askpass）的嵌入方式和打包脚本不变。

## 9. 测试与验收

**Core**（真实临时仓库 + 本地 bare remote，使用 `GitFixture`）：

1. 电脑档案与绑定：
   - 唯一性、校验；旧组归类只写绑定、不 bump epoch；跨仓库地址冲突。
   - 「跟随默认」的重新落地及其 epoch 行为。
   - 修改电脑档案不影响已有范围，除非勾选同时更新。
   - 本机默认身份变化后，`.localDefault` 的还原规则跟着更新，且之后仍是普通增量推送。
   - 仓库换范围不改目标。
   - 未分组仓库可完整交接。
2. 状态检查：覆盖 synced / ahead / diverged / rewrite / 新分支 / 连接失败；检查前后源仓库指纹（refs、index、config、工作文件）不变。
3. 批量取回：
   - 多仓库的快进、合并、新分支一次完成；
   - 一个仓库脏 → 整批阻断；跳过它之后其余完成；
   - 一个分支 rewrite 不影响其他分支；
   - 重启后 batch 仍可读取。
4. 合入未检出的分支：
   - 快进和合并候选都能合入；
   - 分支被 linked worktree 检出时阻断；
   - 计划后分支被移动 → 旧值校验失败，源仓库不变；
   - HEAD、index、工作文件不变。
5. 批量交出：
   - 范围正确；结构化失败原因（需先取回 / 历史不连续）正确；覆盖确认仍然要求逐分支 lease。
   - 「全部」模式下，新本机分支作为首次推送出现并能推送。
   - 本机删除的分支不阻断整批，「停止交接」后保留 map / checkpoint。
   - B 上删除的分支默认不推；「重新推送」走空 expected 的 lease。
   - 忽略的 B 分支不再计数，取消忽略后恢复。
6. 现有 108 个 Core tests 全部通过。

**UI**（Release 构建、真实 Git，重写 `UITests/`，不少于 12 条）：

- 首次使用全流程：新建项目 → 添加电脑 → 交接设置 → 首次交出。
- 协作者在 B 上提交后取回（快进 + 新分支 + 合并），并核对作者。
- 冲突处理。
- 脏仓库阻断与跳过。
- 覆盖远端历史。
- 推送中断后核验。
- 旧数据归类。
- 设置中的备份与恢复。
- 24,001 个提交的仓库上的检查与取消。

**验收标准**

- 原型「功能对照」里的每一项都能在新界面完成。
- 没有异常时，日常取回是「点 1 次 → 确认 1 次」。
- 源仓库只在确认合入或修改源 remote 时发生变化。

## 10. 交付

- 版本 1.5.0 / build 10。
- 更新 README、DESIGN.md（§4 界面；§9、§10、§11 批量操作与未检出分支合入）、USAGE.md、ACCEPTANCE.md，以及 DEVELOPMENT_PLAN.md 的状态。
- arm64 Release `.app` 和打包脚本照旧。

## 11. 留给实现者

- SwiftUI 视图怎么拆分、间距、动画，以及具体文案（遵守 §6.12）。
- 进度在 sheet 内的具体呈现方式。
- 仓库较多时表格的排序与分组（默认把有待处理内容的排在前面）。
- 状态检查的并发度（建议同一项目内按仓库并行，最多 4 个）。

## 12. 已完成的前置工作

2026-12-02 已修复上一个提交（远端新分支拉回）中的 9 个 Core 问题：

- 改动的源文件：`SyncAnalysis.swift`、`HistoryRewrite.swift`、`Persistence.swift`、`BridgeEngine.swift`、`ApplyRecovery.swift`。
- 新增测试：`RemoteBranchSyncRegressionTests.swift`，共 12 个回归测试。
- 在独立副本中跑过：108 tests，0 failures。
- 这批改动在工作区里，尚未提交。开始实现本设计前，应先提交这批修复。

## 13. 待你核对的决定

下面是写文档时我替你定下的，读的时候请重点看：

1. **实现方案 A**（§4）：重写 App 层，批量规则放进 Core。
2. **默认值归属**（§5、§6.5、§6.7）：交接默认值属于「项目 × 电脑」，首次从电脑档案复制；改电脑档案不会自动改已有项目，除非保存时勾选「同时更新」。
3. **分支模式持续生效**（§6.5、§7.6）：选「全部」时，以后新建的本机分支在「交给 B」时自动作为首次推送出现（默认勾选，推之前能看到）。这与旧版「全部分支只包含当时的分支」不同。
4. **分支被删除**（§6.3、§6.4、§7.6）：本机或 B 上删除了已交接的分支，不阻断整批，显示「停止交接」；B 上删除的分支默认不重新推。
5. **忽略 B 分支**（§6.3）：取消勾选只算这次；「忽略这个分支」才会长期记住。
6. **还原方式存方式而不是值**（§6.5、§7.2）：选「本机默认」时，本机身份改了，还原规则跟着改。
7. **未分组仓库也能交接**（§6.13）：单个仓库作为一个交接范围；仓库换项目不改它的发布目标。
8. **旧数据归类**（§6.10）：只写归属，不改目标，未归类的不参与交接。
9. **不升级数据库结构**（§7.7），版本号定为 1.5.0（§10）。
