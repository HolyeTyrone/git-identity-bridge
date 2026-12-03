# Git Identity Bridge

面向 macOS 14.0+、Apple Silicon arm64 的原生 Git 桌面程序，使用 Swift 6、SwiftUI/AppKit、Git/OpenSSH CLI 和 SQLite3。没有第三方 Package 依赖，也没有 telemetry。

按项目管理多个本机 Git 工作区，为每个发布目标保存独立的 Author/Committer、Co-Author 规则、分支、URL 与 SSH profile。在应用自己的对象库中改写并发布历史；拉回其他电脑的新增提交后，利用持久 commit map 接回原本机历史，在隔离 staging 中预演 FF 或三方 merge，再由用户确认应用。

## 运行与交付

Git 仓库只包含源码、必要资源、工程、测试、脚本和文档。`build/`、`dist/`、`docs/evidence/` 均为本地生成内容，不随源码提交；下列发布物路径需先执行构建和打包脚本生成。

- 本地发布物：[`dist/Git Identity Bridge.app`](<dist/Git Identity Bridge.app>)；压缩包：[`dist/GitIdentityBridge-arm64.zip`](dist/GitIdentityBridge-arm64.zip)。App 文件名、Finder/Dock 和应用菜单统一为「Git Identity Bridge」。
- 源代码：`App/`、`Packages/GitBridgeCore/`、`UITests/`；Xcode 工程：`GitIdentityBridge.xcodeproj/`；完整源码包：[`dist/GitIdentityBridge-source.zip`](dist/GitIdentityBridge-source.zip)。
- ZIP 校验：[`dist/SHA256SUMS.txt`](dist/SHA256SUMS.txt)，在 `dist/` 执行 `shasum -a 256 -c SHA256SUMS.txt`。
- 需要可执行的 Git 2.39+，默认 `/usr/bin/git`，可在「设置 › 通用」选择其他 Git。启动会在新建临时仓库中检测实际命令能力。
- 此版本使用 ad-hoc 本地签名；正式 Developer ID 签名与 notarization 需要相应证书和账号。

```sh
open 'dist/Git Identity Bridge.app'
```

完整说明：[`docs/USAGE.md`](docs/USAGE.md)、[`docs/STORAGE.md`](docs/STORAGE.md)、[`docs/CO_AUTHOR.md`](docs/CO_AUTHOR.md)、[`docs/BUILD.md`](docs/BUILD.md)、[`docs/ACCEPTANCE.md`](docs/ACCEPTANCE.md)、[`docs/RECOVERY.md`](docs/RECOVERY.md)。原始设计与约束见 `AGENTS.md`、`DESIGN.md`、`DEVELOPMENT_PLAN.md`。

## 已实现的流程

1.5.0 按「项目 × 另一台电脑」组织界面：A 电脑是主力机，把项目交给 B 时改写为 B 的作者并推送到 B 专用地址；B 的新提交取回后还原为 A 的身份再合入。没有异常时，日常取回是「点 1 次 → 确认 1 次」。

1. **新建项目、添加电脑**：项目包含多个仓库（也可放在「未分组」）。电脑档案保存 B 的作者 / 提交者、地址模板 `{仓库名}` 和 SSH profile，可添加多台。
2. **交接设置**：按「范围 × 电脑」保存默认值，每个仓库一行（地址、分支、B 上的作者、取回时还原为）；高级面板有精确映射表、远端分支改名、Co-Author 规则和单独 SSH key。「检查连接」一次只读检查全部仓库。
3. **交给 B**：整批预检（任一仓库有未提交改动或进行中操作就停下，可「本次跳过」），每个仓库一张卡片显示地址、分支、提交数和作者对照，确认后推送并复查远端 ref。覆盖远端历史需逐分支确认 explicit lease，并先备份旧远端；完成后提供其他电脑的刷新命令。
4. **从 B 取回**：只列出有新内容的仓库；快进、新分支、合并、冲突逐分支显示，带作者还原预览和差异窗口。冲突只在隔离副本中处理。确认后逐仓库备份，再 ff-only 推进或用带旧值的 `update-ref` 更新未检出的分支。
5. **仓库详情**：工作区、有效身份及来源、本机默认身份、源 remote（两步修改）、交接分支状态、历史身份统计（完整扫描可取消）、未归类的旧目标。
6. **任务与恢复**：核验结果未知的推送和中断的合入、重新打开或丢弃未执行的计划、固定恢复备份、实时事件与日志。
7. **设置（⌘,）**：Git 与 OpenSSH、身份预设、完整备份及校验后恢复到新目录、空间统计与清理 / 压缩。
8. **升级**：1.4.x 的发布目标组在首次启动时归类到电脑，只写绑定，不改远端和历史版本。

## 构建与验证

需要 Xcode 和 Swift 6 toolchain。开发验证环境：macOS 15.7.1 arm64、Swift 6.2.3、Xcode 26.2、Git 2.50.1、OpenSSH 9.9p2。

```sh
swift test --package-path Packages/GitBridgeCore
swift run --package-path Packages/GitBridgeCore GitBridgeAcceptance --verify
Scripts/build-arm64.sh Debug
Scripts/package-app.sh Release
```

所有自动化 Git 验证都创建临时工作区与本地 bare remote。桌面 tests 同样通过真实 Git 完成发布、协作者提交、拉回和应用，命令见 `docs/BUILD.md`。

当前版本 **1.5.0 / build 10**：**199 个 Core tests、14 个 Release 桌面回归用例全量通过**。桌面用例需要 macOS Automation Mode，见 [`docs/BUILD.md`](docs/BUILD.md)。性能对比见 [`docs/PERFORMANCE.md`](docs/PERFORMANCE.md)。

保留原目标上的显式历史覆盖、空间统计、最近 3 份成功应用备份、手动固定、清理预览和保护全部映射版本的对象库压缩；自动清理默认关闭。历史替换成功后提供其他电脑的强制更新命令与复制按钮，重启后仍可查看。空间与恢复边界见 [`docs/STORAGE.md`](docs/STORAGE.md)。

保留准确的发布基线检查。1.4.1 起，主动改写本机历史后要覆盖线上时，可在原目标失败预览点击“用当前本机历史覆盖远端…”，或在目标卡点击“覆盖远端历史…”。先查看实际 URL/分支、身份、远端提交替换数与文件变化，再逐分支明确确认 lease。预览不切换基线，核验成功后原子启用新的独立 epoch/checkpoint，旧 map、旧基线和旧远端 bundle 保留，后续可继续增量发布与双向同步。步骤见 [`docs/PUBLISH_BASELINE.md`](docs/PUBLISH_BASELINE.md)。

Co-Author 支持独立发布/导入保留、移除、统一和指定映射，批量填写后可逐行修改姓名或邮箱；预览显示实际署名变化。回归覆盖 binary message、多个协作者、仅改一列、签名、规则变更、双目标、FF/三方 merge、round-trip、lease 迁移和备份重启。项目、分支勾选、Push、导入身份编辑及重复拉回回归保持通过。具体见 [`docs/CO_AUTHOR.md`](docs/CO_AUTHOR.md) 和 [`docs/ACCEPTANCE.md`](docs/ACCEPTANCE.md)。

需要外部条件的验收单独记录：正式 SSH/HTTPS 账号、passphrase/Keychain、branch protection、真实断网服务端、macOS 14 实机、Git 2.39 实机、Developer ID/notarization。当前自动化结果见 `docs/ACCEPTANCE.md`。

## 支持范围

V1 管理已经有提交的普通完整工作区，按显式分支同步，支持 merge commit、多个目标及 worktree 的 common directory 串行保护。改写保留 tree、时间和 parent 顺序；message 仅按独立 Co-Author 规则替换或移除相应 trailer，其余字节保持。改变对象时移除失效的 commit 签名及 mergetag。

检测并阻断 shallow/partial clone、历史 LFS/filter、gitlink/submodule、replace/graft、自定义 merge driver、未验证的 attributes 或 sparse checkout。固定 SSH 模式阻断无法等价保留的复杂跳板、证书和 provider 配置，可改用系统自动 profile。Tags、notes、其他 message trailers 与源代码内容不随 identity 规则自动改写。

程序保存 SSH key 路径和公钥指纹，私钥由 OpenSSH/agent 使用。默认状态目录为 `~/Library/Application Support/GitIdentityBridge/`，备份包含 SQLite、Git 对象、规则、map、checkpoint、恢复记录与脱敏日志；完整恢复方法见 `docs/RECOVERY.md`。
