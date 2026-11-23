# 使用 Git Identity Bridge

## 添加与检查

打开「Git Identity Bridge」，点击“添加 Git 文件夹”或拖入目录，可一次添加多个。侧栏 checkbox 决定整批执行范围，当前高亮决定正在查看的仓库。扫描只读，不初始化非 Git 目录，也不修改 source remote、identity、index 或历史。

“新建项目”可一次勾选多个已有仓库。侧栏点击项目箭头展开或折叠，项目菜单可选择全部项目仓库、添加目录、编辑归属与名称。侧栏底部“编辑项目与仓库…”也可直接选择任一项目，包括空项目。仓库右键“移动到项目”可重新归属；每个仓库属于一个项目或“未分组”。归属与展开状态保存到应用数据库，重启后保留。移除项目分组会将仓库归回未分组，源目录、发布目标、身份规则、map 和 checkpoint 保留。

“概览与作者”显示分支、工作区问题、能力限制、现有 remote 的 configured/effective fetch/push URL，以及实际 Author/Committer 和可展开的配置来源。历史按真实姓名邮箱聚合，Author、Committer 和 Co-Author 三种角色分开；首次聚合最近 1000 个 commits，可后台扫描完整历史。“等待扫描”和“尚未分析”在内容区域中央显示，操作按钮保留在页面上方。

未提交文件、未忽略 untracked、Git 操作/锁或未支持能力会列出原因。任一勾选工作区不合格，整批计划停止；处理文件或取消勾选后重新检查。程序不会自动 stash、commit、clean 或 reset。

## 配置发布目标

切换到“发布目标与 SSH”，每个源可添加多个目标：

- Git URL：SSH、HTTPS、绝对本机 bare remote 路径或本机 `file://` URL。
- 本机分支：直接勾选“全部分支”、仅当前分支或任意几个分支。默认远端同名；打开“设置不同的远端分支名”可逐项调整。
- 导出 Author/Committer：统一身份、按精确“姓名 + 邮箱”映射或保留。
- 新增远端节点的导入 Author/Committer：设置尚未接入本机的远端提交身份；已同步节点保留原身份。
- 导出及导入 Co-Author：独立保留、移除所有协作者、统一或指定映射。
- SSH profile：系统自动模式，或目标专属的固定 key/agent 公钥。

“全部分支”选择当前本机 `refs/heads/` 列表，不包含 tags、remote-tracking refs，也不会自动加入以后新建的分支。同一目标在界面上合并展示；每个分支有独立 epoch、commit map 和 checkpoint，结果按分支核验。取消某个已发布分支只停用其发布配置，旧 map 与基线保留。

勾选分支后后台扫描完整可达历史，共同祖先只计一次。“指定映射”直接显示原姓名、邮箱与提交数，右侧分别填写新姓名和邮箱。“填充所有行”先填写批量值，留空的一列保持每行原值；填充后可逐项调整。导入表的候选来自当前导出规则和最近分析发现的远端身份，其他电脑的新身份也可手动补充。Co-Author 同样支持只填姓名或邮箱，批量填充后逐行覆盖，具体见 [CO_AUTHOR.md](CO_AUTHOR.md)。

目标和批量规则表单关闭系统自动纠错，姓名、邮箱、URL 与分支名按用户输入保存。

目标 URL 只写应用配置。“批量规则”可对勾选仓库的多个目标设置 export identity 和 `{repoName}` 模板，展开后逐项展示 URL/ref 并检查重复目的地。

“本机身份与分支”保存本机 merge 默认 Author/Committer，不改源 Git 配置。新目标从这些值建议导入规则，已有目标保留自己的 import rules。

修改导入 Author/Committer/Co-Author 后，重新拉回分析即可使用当前设置，无需先 Push 或迁移远端历史。新的映射版本只继承已确认历史；之前尚未应用的预演不会锁定新增提交的身份，旧预演与 map 保留供恢复。已经应用的旧提交保持原身份。

改 URL、ref 或导出身份会创建新 epoch，并保留旧 map/checkpoint。导出规则迁移前需先拉回已有远端新增内容，再核对历史迁移计划和 lease；同时修改导入身份时，拉回会使用当前导入设置，远端历史仍待单独确认迁移。

## SSH 与 HTTPS

“读取公钥 / agent 候选”枚举 `.pub` 和 `ssh-add -l`，读取指纹及 key 引用。agent-only 绑定只保存公钥引用。非标准公钥可在编辑目标时选择。

固定模式使用应用自己的 `-F` 配置，只列一个 `IdentityFile`，保留可验证的 HostName/User/Port 和连接项。复杂 ProxyJump、ProxyCommand、certificate 或 provider 不会静默丢失；无法等价转换时停止计划，可选择系统自动 profile。

配置候选、固定绑定与服务器接受指纹分开展示。“只读认证 / ref 检查”执行相同 profile 的 `git ls-remote`。读权限不代表写权限或 branch protection 允许，实际 Push/ref 复查确认写入。

“首次主机指纹”获取候选，核对后明确确认保存到应用 known_hosts；连接使用正常 StrictHostKeyChecking。系统 SSH 配置可能含 `Match exec`，`ssh -G` 按本机配置执行，诊断展示这一点。

HTTPS 使用选定 Git 的标准 `osxkeychain` helper；自定义 helper command、绝对路径或参数明确阻断，避免将配置作为 shell command 执行。需要输入时出现独立安全 askpass 窗口。App 只保存 key 路径、公钥指纹和 profile，不读取私钥正文，不将 passphrase/password/token 写入普通日志、SQLite 或备份。

## 发布

保存目标后，目标页会显示“下一步：预览并推送”。点击“预览并推送…”可预览当前工作区的启用目标；每张目标卡的“预览并推送此目标…”只选择此目标的勾选分支。顶部“预览并推送”用于所有勾选工作区的启用目标。无论选择哪个入口，所有勾选工作区都会整批检查。

历史拓扑改写在独立 bare 对象库完成，源对象保持原样。发布预览两端卡片显示源目录及原 remote 地址 → 发布副本使用的 URL，并显示分支路线、认证方式、提交数量和每个 Author/Committer/Co-Author 的原姓名邮箱 → 发布姓名邮箱；Co-Author 移除显示“移除协作者署名”。源 remote 地址标为保留。完整 OID、epoch、规则和认证诊断收在“技术详情”，可按需展开。空远端显示“新建发布”，核对后点击底部“确认 Push · N 个分支”；成功后在“任务与恢复”查看逐分支核验结果。首次发布前，“拉回分析与预演”按钮保持不可用。

空目标发布与已映射历史增量使用普通非 force Push。已有无关历史或 epoch 更换形成迁移计划，先保存旧远端 bundle，再由用户对该目标单独确认 `--force-with-lease=<ref>:<expected OID>`。并发变化会拒绝旧计划。

历史替换经远端 ref 核验成功后，“任务与恢复”的成功结果卡显示其他电脑的强制更新提示和“复制命令”。命令使用此次目标的实际 URL 和分支，按顺序切换本地分支、fetch 该线上分支、再 `reset --hard FETCH_HEAD`；前一步失败会停止。运行会丢弃该分支本地提交和已跟踪文件改动，也可能覆盖挡路的未跟踪文件，需要先保存要保留的本地内容。App 只展示供复制的命令，不会在本机执行。重启后选中对应成功任务仍可查看。普通增量发布不显示强制更新提示。

源历史已改写而需要将新历史覆盖线上时，1.4.1 起可直接点击失败预览中的“用当前本机历史覆盖远端…”，或目标卡上的“覆盖远端历史…”。预览显示将失去的远端提交和文件变化，逐分支明确确认后执行带 expected OID 的 lease。无需新建目标。预览不切换基线；只有远端核验成功后才启用新的独立映射版本，旧映射与旧基线保留在恢复记录中。覆盖后可继续普通增量发布及双向同步。具体步骤见 [PUBLISH_BASELINE.md](PUBLISH_BASELINE.md)。

显示 Git counting/compressing/writing/remote 等真实进度；百分比属于当前阶段，网络/服务器等待使用不确定进度。各目标独立核验、保存 checkpoint，部分失败保留成功者基线。

“取消”停止整个 Git/SSH process group。服务器可能已经接受 ref，仍需复查；无法核验时显示“结果待核验”。重启后重新读取实际远端 ref，或在“任务与恢复”选择任务核验。

## 拉回、预演与应用

其他电脑 clone 发布目标、开发并 Push 后，选择目标“拉回分析与预演”。App 验证本机/远端仍包含保存锚点，基于 map 恢复新增身份，使用真实 Git 祖先与 merge 判断。

每个目标分支只显示最新预演和分析时间；重复分析不会增加同一分支的卡片，历史计划仍保留在“任务与恢复”。卡片顶部的“编辑导入身份…”可修改姓名邮箱，保存后点击旁边的“重新分析此分支”。设置或基线变化后，旧预演明确标为过期并禁止应用；已经应用的结果显示“已应用”。不同目标各自的 `main` 仍分别展示。

“拉回与合并”显示发布 URL → 本机目录、两端新增数量、远端新增提交的标题/作者/日期、远端新增/修改/删除/重命名文件，以及实际远端 Author/Committer/Co-Author → 本机导入姓名邮箱或协作者移除结果。文件清单分别说明远端变化、本机变化和应用后本机将修改的文件。尚未接入本机的新增提交按此目标当前保存的 import rules 恢复身份；已同步节点复用原 canonical 对象，保留原本多个作者，并通过持久 commit map 接回原历史。远端原提交保持原样。上次 anchor 和两端 OID 位于折叠的“技术详情”。远端 force push/rebase、本机 reset/rebase、丢失 map 或未知 parent 会停止自动同步。

FF 或无冲突三方 merge 生成候选，点击“查看应用计划”。核对 URL 流向、source path/branch、实际身份恢复和将写入本机的文件，再明确“备份并应用到源文件夹”；核验 OID 与备份细节可展开查看。App 二次检查整批状态、index/config、认证和远端 ref，保存恢复信息，导入临时 ref，再以 `merge --ff-only` 推进源。

源当前 checkout 的分支必须与计划 Source ref 一致。应用不会自动 Push，不改源 remote/identity；完成后重新创建发布计划即可发布双方内容。

## 人工解决隔离冲突

冲突只在 staging，source 保持干净。点击“打开隔离副本”，使用自己的 editor 解决列出的文件，然后在该 staging 内运行：

```sh
git -C '/界面展示的/staging/merge' add -- '已解决的文件'
```

点击“验证人工解决”，App 检查无 unmerged/unstaged/untracked、两个 parent 与计划状态，生成或验证 canonical merge 候选，再查看应用计划。不要在 source 中进行冲突 merge，也不要在 staging 重写 parent 或接入未知历史。

## Source remote、路径与恢复

概览的“独立修改源 remote”是单独功能。每行一个 fetch/push URL，下一步展示完整 old/new 数组，再明确执行。清空 pushurl 表示采用 fetch URL，不会 Push，不改其他配置、文件或 identity。

目录移动后通过“管理 → 重新定位（保留 map）”选择新位置，验证精确 canonical 基线后更新路径。移除管理记录只隐藏记录，源目录不删除。

“设置与恢复”可创建完整备份、校验恢复到新状态目录。“打开空间与备份管理…”提供各仓库/目标空间统计、成功应用备份保留数量（默认最近 3 份）、固定、清理预览及对象库压缩。自动清理默认关闭，升级不直接删除已有文件；主动启用后在后续成功应用、发布和重启时轮转。固定、失败、待核验和未完成记录以及旧远端迁移备份保留。

确认清理后会失去所选日期的应用前 bundle/index，恢复记录仍保留。map/checkpoint、全部版本与 Git 对象库继续保留，压缩也不 prune 对象。详细操作见 [STORAGE.md](STORAGE.md)，完整备份恢复见 [RECOVERY.md](RECOVERY.md)。
