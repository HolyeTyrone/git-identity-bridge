# 后续维护 session 指令

在本项目根目录新开 Codex session，将下段作为第一条消息：

---

请在当前目录维护和继续开发 Git Identity Bridge，面向 macOS 14.0+ arm64，主语言 Swift，UI 使用 SwiftUI。先阅读 `AGENTS.md`、`DESIGN.md`、`DEVELOPMENT_PLAN.md`、`README.md`、`docs/ACCEPTANCE.md` 和 `docs/RECOVERY.md`，以已有设计为默认决策推进，不需要重复让我做例行技术选型。M0→M5 核心与桌面流程已实现，先核对当前文件及验收状态，再完成本次明确要求的修复或扩展。

目标是一款真实可运行的 Git 桌面程序：

1. 添加一个或多个本机 Git 文件夹，展示现有 fetch/push remote、有效 Author/Committer、历史姓名邮箱和 SSH 候选/绑定身份
2. 每个仓库配置多个发布目标，按目标批量改写历史 Author/Committer 和管理 URL，所有改写/push 都在隔离仓库进行
3. 任一选中源工作区有未提交文件或进行中的 Git 操作，整批拦截并列出原因
4. 复用本机 OpenSSH、ssh-agent、Keychain，允许每个目标独立绑定 key；配置候选与服务器实际接受身份分开展示
5. push 实时进度、取消、结果核验与逐目标 checkpoint
6. 从其他电脑开发过的发布远端拉回新增内容，按保存的导入身份恢复，利用原→发布 commit map 接回原历史
7. 检查从上次同步后本机和远端各自变化，在隔离 staging 中预演 FF/三方 merge，冲突保持在隔离副本中
8. 展示结果后受控应用到源文件夹；应用前复核状态并保存恢复信息；原 remote/identity 配置默认保留
9. app 重启后 map/checkpoint 可恢复，两个目标不会混用身份或基线

保持现有 Swift Core、binary 对象、精确 map/GitRunner 与真实仓库 tests 的边界。修改算法或恢复路径时先用真实临时仓库复现与验证，再迭代 UI。完整双向流程不能退化为静态页面或只支持单向 push。

开发验证全部使用临时工作区与本地 bare remote，不向真实业务仓库写入或对真实远端 force push。实际 SSH 认证与正式远端联调等需要外部条件的项目单独记录。最终交付 arm64 `.app`、源代码、构建方法、验收结果和映射/备份恢复说明。

---

当前基线 1.2.0：52 个 Core tests、5 个真实桌面 tests，0 failures；CLI 六组双向验收通过。支持项目分组/重启恢复、目标内分支勾选、完整历史身份映射表、批量填充后逐项覆盖、首次 Push 引导、居中占位及真实身份/文件图形预览。数据库为 schema 2，兼容旧 schema 0/1；App 名称为带空格的「Git Identity Bridge」。交付包位于 `dist/`，机器可读证据位于 `docs/evidence/verification.json`。

正式 SSH/HTTPS 权限、Keychain/passphrase/硬件、branch protection/真实断网、macOS 14 与 Git 2.39 实机、Developer ID/notarization 仍需外部条件，不以现有本地验收冒充正式通过。构建与恢复方法见 `docs/BUILD.md`、`docs/RECOVERY.md`。
