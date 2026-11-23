# Git Identity Bridge

面向 macOS 14.0+、Apple Silicon arm64 的原生 Git 桌面程序，使用 Swift 6、SwiftUI/AppKit、Git/OpenSSH CLI 和 SQLite3。没有第三方 Package 依赖，也没有 telemetry。

按项目管理多个本机 Git 工作区，为每个发布目标保存独立的 Author/Committer、Co-Author 规则、分支、URL 与 SSH profile。在应用自己的对象库中改写并发布历史；拉回其他电脑的新增提交后，利用持久 commit map 接回原本机历史，在隔离 staging 中预演 FF 或三方 merge，再由用户确认应用。

## 运行与交付

Git 仓库只包含源码、必要资源、工程、测试、脚本和文档。`build/`、`dist/`、`docs/evidence/` 均为本地生成内容，不随源码提交；下列发布物路径需先执行构建和打包脚本生成。

- 本地发布物：[`dist/Git Identity Bridge.app`](<dist/Git Identity Bridge.app>)；压缩包：[`dist/GitIdentityBridge-arm64.zip`](dist/GitIdentityBridge-arm64.zip)。App 文件名、Finder/Dock 和应用菜单统一为「Git Identity Bridge」。
- 源代码：`App/`、`Packages/GitBridgeCore/`、`UITests/`；Xcode 工程：`GitIdentityBridge.xcodeproj/`；完整源码包：[`dist/GitIdentityBridge-source.zip`](dist/GitIdentityBridge-source.zip)。
- ZIP 校验：[`dist/SHA256SUMS.txt`](dist/SHA256SUMS.txt)，在 `dist/` 执行 `shasum -a 256 -c SHA256SUMS.txt`。
- 需要可执行的 Git 2.39+，默认 `/usr/bin/git`，可在“设置与恢复”选择其他 Git。启动会在新建临时仓库中检测实际命令能力。
- 此版本使用 ad-hoc 本地签名；正式 Developer ID 签名与 notarization 需要相应证书和账号。

```sh
open 'dist/Git Identity Bridge.app'
```

完整说明：[`docs/USAGE.md`](docs/USAGE.md)、[`docs/STORAGE.md`](docs/STORAGE.md)、[`docs/CO_AUTHOR.md`](docs/CO_AUTHOR.md)、[`docs/BUILD.md`](docs/BUILD.md)、[`docs/ACCEPTANCE.md`](docs/ACCEPTANCE.md)、[`docs/RECOVERY.md`](docs/RECOVERY.md)。原始设计与约束见 `AGENTS.md`、`DESIGN.md`、`DEVELOPMENT_PLAN.md`。

## 已实现的流程

1. 创建项目并勾选所属仓库，侧栏展开项目查看和选择多个 Git 文件夹；归属移动和折叠状态可重启恢复。查看 fetch/push remote、有效身份及配置来源、真实历史 Author/Committer/Co-Author、公钥与 agent 候选。
2. 每个工作区配置多个目标；勾选全部本机分支或部分分支，默认发布到远端同名分支，也可逐项改名。历史姓名、邮箱与提交数直接列成 export/import 映射表，支持批量填充后逐项修改。Co-Author 可独立保留、移除、统一或映射；SSH profile 按目标独立绑定。
3. 保存目标后，在目标页点击“预览并推送”；空远端显示“新建发布”。任何勾选工作区有 staged、unstaged、未忽略 untracked、冲突、进行中的 Git 操作或未支持能力，都会阻断整批。
4. 用两端卡片查看源原 URL → 发布 URL、分支以及每个 Author/Committer/Co-Author 的姓名邮箱变化或协作者移除，再明确执行 Push。OID、规则版本和核验信息默认折叠；历史替换仍需单独确认 explicit lease 与旧远端 bundle。
5. 显示扫描、远端读取、身份恢复、合并预演和最终复核的阶段与用时；执行期间可查看任务记录和打开 Finder。通过真实 Git 输出显示进度、取消进程组、复查远端 ref、逐目标保存 checkpoint。取消或断线后的结果可重新核验。
6. 从目标拉回其他电脑的开发内容，只恢复新增节点的身份；已知节点直接复用原 canonical 对象。
7. 在隔离副本中展示远端新增提交、增改删与重命名文件、实际身份恢复和应用后的本机文件变化，以及无变化、待发布、FF、三方候选或冲突结论。人工解决冲突也只操作 staging。
8. 查看应用计划、再次复核源状态并保存恢复 bundle，再用 `merge --ff-only` 推进源分支。原 remote 与 identity 配置默认保留。
9. 重启恢复任务、规则、每个目标的 map 与基线；支持完整状态备份、校验恢复到新目录、源路径重新定位及安全 staging 清理。
10. 在“设置与恢复 → 打开空间与备份管理…”统计空间、固定备份、预览清理及压缩对象库。成功应用备份默认每个仓库分支保留最近 3 份，自动清理默认关闭；固定、失败、待核验与旧远端迁移备份保留，map/checkpoint 和旧版本不会被清理。
11. 历史替换核验成功后，在成功结果卡复制供其他电脑使用的更新命令，按实际 URL/分支生成；同时明确说明本地提交与文件改动的覆盖后果。命令提示和成功记录可重启恢复。

## 构建与验证

需要 Xcode 和 Swift 6 toolchain。开发验证环境：macOS 15.7.1 arm64、Swift 6.2.3、Xcode 26.2、Git 2.50.1、OpenSSH 9.9p2。

```sh
swift test --package-path Packages/GitBridgeCore
swift run --package-path Packages/GitBridgeCore GitBridgeAcceptance --verify
Scripts/build-arm64.sh Debug
Scripts/package-app.sh Release
```

所有自动化 Git 验证都创建临时工作区与本地 bare remote。桌面 tests 同样通过真实 Git 完成发布、协作者提交、拉回和应用，命令见 `docs/BUILD.md`。

当前版本 **1.4.2 / build 9**：**94 个 Core tests、12 个 Release 桌面回归用例全量通过**；CLI 六组完整双向验收通过。按精确 HEAD 复用完整历史能力扫描，批量核验已有映射的真实对象，并合并 UI 进度更新；工作区即时状态与执行前复核继续保留。新增真实 24,001 提交的桌面扫描、导航及取消验收。性能对比见 [`docs/PERFORMANCE.md`](docs/PERFORMANCE.md)。

保留原目标上的显式历史覆盖、空间统计、最近 3 份成功应用备份、手动固定、清理预览和保护全部映射版本的对象库压缩；自动清理默认关闭。历史替换成功后提供其他电脑的强制更新命令与复制按钮，重启后仍可查看。空间与恢复边界见 [`docs/STORAGE.md`](docs/STORAGE.md)。

保留准确的发布基线检查。1.4.1 起，主动改写本机历史后要覆盖线上时，可在原目标失败预览点击“用当前本机历史覆盖远端…”，或在目标卡点击“覆盖远端历史…”。先查看实际 URL/分支、身份、远端提交替换数与文件变化，再逐分支明确确认 lease。预览不切换基线，核验成功后原子启用新的独立 epoch/checkpoint，旧 map、旧基线和旧远端 bundle 保留，后续可继续增量发布与双向同步。步骤见 [`docs/PUBLISH_BASELINE.md`](docs/PUBLISH_BASELINE.md)。

Co-Author 支持独立发布/导入保留、移除、统一和指定映射，批量填写后可逐行修改姓名或邮箱；预览显示实际署名变化。回归覆盖 binary message、多个协作者、仅改一列、签名、规则变更、双目标、FF/三方 merge、round-trip、lease 迁移和备份重启。项目、分支勾选、Push、导入身份编辑及重复拉回回归保持通过。具体见 [`docs/CO_AUTHOR.md`](docs/CO_AUTHOR.md) 和 [`docs/ACCEPTANCE.md`](docs/ACCEPTANCE.md)。

需要外部条件的验收单独记录：正式 SSH/HTTPS 账号、passphrase/Keychain、branch protection、真实断网服务端、macOS 14 实机、Git 2.39 实机、Developer ID/notarization。当前自动化结果见 `docs/ACCEPTANCE.md`。

## 支持范围

V1 管理已经有提交的普通完整工作区，按显式分支同步，支持 merge commit、多个目标及 worktree 的 common directory 串行保护。改写保留 tree、时间和 parent 顺序；message 仅按独立 Co-Author 规则替换或移除相应 trailer，其余字节保持。改变对象时移除失效的 commit 签名及 mergetag。

检测并阻断 shallow/partial clone、历史 LFS/filter、gitlink/submodule、replace/graft、自定义 merge driver、未验证的 attributes 或 sparse checkout。固定 SSH 模式阻断无法等价保留的复杂跳板、证书和 provider 配置，可改用系统自动 profile。Tags、notes、其他 message trailers 与源代码内容不随 identity 规则自动改写。

程序保存 SSH key 路径和公钥指纹，私钥由 OpenSSH/agent 使用。默认状态目录为 `~/Library/Application Support/GitIdentityBridge/`，备份包含 SQLite、Git 对象、规则、map、checkpoint、恢复记录与脱敏日志；完整恢复方法见 `docs/RECOVERY.md`。
