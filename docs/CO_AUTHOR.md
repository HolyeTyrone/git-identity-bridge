# Co-Author 协作者规则

1.3.0 起支持独立处理提交说明中的 `Co-authored-by: 姓名 <邮箱>`，大小写不敏感。例如参考中的 `Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>`。

## 配置与操作

在“发布目标与 SSH → 编辑分支与身份…”中，分别设置“导出 Co-Author 协作者”和“新增远端节点的导入 Co-Author”：

| 模式 | 结果 |
|---|---|
| 保留（默认） | 保留原协作署名，与 Author/Committer 独立 |
| 移除协作者 | 移除范围内的所有 Co-Author trailer 及其 continuation lines |
| 指定映射 | 精确匹配原姓名和邮箱，分别填写新姓名和邮箱；未命中或未修改的行保留 |
| 统一身份 | 将已有协作者署名统一为指定姓名/邮箱；没有署名的提交不新增署名 |

勾选分支后，发布映射表展示完整可达历史的协作者姓名、邮箱和提交数。共同祖先只计一次，同一提交重复出现同一协作者也只计一次。多人署名的顺序及重复字段保留。

“指定映射”的批量新姓名、批量新邮箱可分别留空。只批量填新邮箱时原姓名保持，只填新姓名时原邮箱保持。“填充所有行”之后仍可逐项修改。要把 Opus 换成自己的署名，在 `Claude Opus 5.5 / noreply@anthropic.com` 一行填写新值；要去掉全部协作者，直接选“移除协作者”。

保存后点击“预览并推送此目标…”。Co-Author 区域显示原姓名/邮箱 → 发布姓名/邮箱，移除显示为“移除协作者署名”。核对后确认 Push，源文件夹的原 commit 和提交说明保持原样。

“批量规则”提供“同时修改选中目标的 Co-Author 发布规则”开关，未开启时保留各目标的设置。各目标的导入规则和 SSH profile 独立保存。

## 从远端拉回

先进行“拉回分析与预演”。远端新增列表显示原协作者，身份恢复区域显示实际导入结果。点击卡片顶部“编辑导入身份…”，修改“导入 Co-Author”。候选包括按发布规则生成的身份及已分析的远端协作者；新身份也可手动添加。编辑设置时不连接远端，尚未扫描的身份需先拉回分析。

保存后旧预演立即过期。点击“重新分析此分支”，新增提交在隔离副本中按新规则重建，再查看应用计划并确认应用。已同步节点复用原 canonical 对象，不会按新规则重写本机旧历史。拉回及应用不改写远端，远端原署名仍保留。

再次向同一目标发布，已导入提交复用保存的 observed remote OID，因此预览可能显示原远端署名，而不是重新执行导出规则。要改变已发布历史署名，需更改导出规则创建新 epoch，先接回远端新增内容，再单独确认历史迁移。

## 对象与恢复边界

- Co-Author 是 message trailer，不是 Author/Committer header，也不是 SSH/HTTPS 登录账号，三种角色分别配置。
- 只处理以空行分隔的末尾规范 trailer 区域；存在 `---` patch divider 时，在 divider 前识别，patch 字节保留。正文中的例子、`Signed-off-by`、`Reviewed-by`、源码和 `.mailmap` 保持。
- 支持 UTF-8 姓名邮箱、大小写混合、多人、重复行、LF/CRLF 和 folded continuation，非 UTF-8 正文按 Data 保留。
- 映射或统一遇到无法解析的 Co-Author 姓名/邮箱时停止并给出原因。保留模式维持原字段；移除模式可以移除该规范 trailer 字段及其 continuation，预览标为“格式无法解析的协作者字段”。
- 改写或移除改变 commit OID，后代按新 parent 映射；tree、时间和 timezone 保持。对象改变时移除失效的 `gpgsig`、`gpgsig-sha256`、`mergetag`，原对象保留。
- 多对一 OID 或 parent 折叠仍阻断发布和恢复，移除协作者不能绕过歧义检查。
- 每个目标、分支、规则版本的 Co-Author 规则、map、checkpoint 和预览进入完整备份，重启后恢复。

旧规则 JSON 没有 Co-Author 字段时默认保留。保留模式编码省略新字段，使旧目标和持久计划的 fingerprint 保持。SQLite 仍为 schema 2，无需删除目标、map 或 checkpoint。完整备份步骤见 [RECOVERY.md](RECOVERY.md)。

## 验证范围

验证仅使用新建临时工作区、本地 bare remote 和临时协作者 clone。参考业务仓库只读检查格式，没有用于改写、Push 或应用。Core tests 覆盖二进制对象、签名、扫描、双目标、FF、三方 merge、规则变更、round-trip、lease 迁移、备份和重启；桌面 tests 覆盖批量映射、逐行修改、发布/导入移除、预览、迁移确认和实际应用。
