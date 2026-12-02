# 构建、测试与打包

## 环境

App deployment target 为 macOS 14.0，唯一构建架构为 arm64。核心 Package 使用 Swift tools 6.0；本次实际构建使用 Swift 6.2.3、Xcode 26.2、macOS 15.7.1。运行依赖本机兼容 Git 与系统 `/usr/bin/ssh`，不需要下载第三方 Swift Package。

`/usr/bin/git` 在未安装开发工具的 Mac 上可能需要 Command Line Tools。应用设置允许选择其他绝对 Git executable；启动检测版本和 binary objects、status、refs、fetch/clone、FF、push porcelain/lease 的实际能力。

## 核心 Package

```sh
swift test --package-path Packages/GitBridgeCore
swift run --package-path Packages/GitBridgeCore GitBridgeAcceptance --verify
```

`--verify` 新建临时 source、两个 bare target 与协作者 clone，完成独立身份发布、双向三方 merge、受控应用、FF round-trip、冲突隔离和备份校验。通过后自动清理，失败时保留排查目录。

`--demo` 生成可供桌面操作的新建临时仓库，保留并输出 source、两个 bare remote 和 state 路径：

```sh
swift run --package-path Packages/GitBridgeCore GitBridgeAcceptance --demo
```

启动 App 时将输出的 state 路径作为 `GIB_DATA_ROOT`，即可在隔离演示环境操作：

```sh
GIB_DATA_ROOT='/输出的/state/绝对路径' \
  'build/DerivedData/Build/Products/Debug/Git Identity Bridge.app/Contents/MacOS/GitIdentityBridge'
```

## App 与 helper

```sh
Scripts/build-arm64.sh Debug
Scripts/build-arm64.sh Release
```

脚本重新生成 `GitIdentityBridge.xcodeproj` 和 shared scheme，以 local Swift Package 连接 Core。`Scripts/embed-helpers.sh` 分别构建并嵌入 arm64 `GitBridgeSSH`、`GitBridgeAskpass`，再对 helper 和 App 使用 ad-hoc 本地签名。图标由 `Scripts/make-icon.swift` 原生绘制，保存为 `App/Resources/AppIcon.icns`。

直接使用 Xcode：

```sh
python3 Scripts/generate-project.py
open GitIdentityBridge.xcodeproj
```

选择 shared scheme `GitIdentityBridge`。App 默认不启用 App Sandbox，仍受 macOS 文件权限与 TCC 约束。

## 真实桌面验收

```sh
python3 Scripts/generate-project.py
xcodebuild -project GitIdentityBridge.xcodeproj \
  -scheme GitIdentityBridge -configuration Release \
  -destination 'platform=macOS,arch=arm64' \
  -derivedDataPath build/DerivedData \
  -parallel-testing-enabled NO \
  -resultBundlePath build/UIAcceptance.xcresult test
```

`resultBundlePath` 必须尚不存在；重复运行可使用新名字。UITests 自己新建临时工作区和 bare remote，从界面完成交给 B、从 B 取回、冲突处理、覆盖远端历史、核验与恢复，再用真实 Git 核对源仓库、远端和作者。

1.5.0 的 14 条 UI tests：

| 类 | 用例 |
|---|---|
| `LibraryUITests` | 侧栏项目编辑、移动与移除分组；主界面待取回 / 待交出与重新检查 |
| `HandoffSetupUITests` | 交接设置的覆盖提示；电脑档案修改只在勾选时更新跟随默认的范围 |
| `SendUITests` | 首次使用全流程；脏仓库阻断与本次跳过；覆盖远端历史的逐分支确认 |
| `ReceiveUITests` | 快进 + 新分支 + 合并并还原作者；隔离副本中解决冲突 |
| `RepositoryDetailUITests` | 本机默认身份与两步修改源 remote；24,001 个提交的完整扫描与取消 |
| `RecoveryUITests` | 推送中断后在任务与恢复中核验；旧发布目标首次启动归类 |
| `SettingsUITests` | 设置中备份并恢复到新目录 |

UI tests 需要 macOS Automation Mode。未开启时，第一次运行会弹出系统授权框，批准后才能控制 App；不想每次授权，可由用户本人执行下面的命令（属于系统安全设置，需要管理员权限）。运行期间不要操作键盘和鼠标，否则输入会被打断。

```sh
automationmodetool                                               # 查看当前状态
sudo automationmodetool enable-automationmode-without-authentication
```

只运行一条用例时加 `-only-testing:GitIdentityBridgeUITests/<类>/<用例>`；只检查能否编译用 `build-for-testing` 代替 `test`。

Xcode 的 macOS UI test runner 自身采用 App Sandbox，不能使用 `/usr/bin/git` 的 xcrun wrapper。工程生成器在测试 scheme 内填写 `xcrun --find git` 的实际 binary 路径，fixture 与 App 均使用此路径。正式 App 的 Git 默认仍是 `/usr/bin/git`。

## Release 打包

```sh
Scripts/package-app.sh Release
python3 Scripts/archive-source.py
```

产物为 `dist/Git Identity Bridge.app`、`dist/GitIdentityBridge-arm64.zip`、`dist/GitIdentityBridge-source.zip` 和 `dist/SHA256SUMS.txt`。App 文件名、`CFBundleName`、`CFBundleDisplayName` 均保留空格；内部 executable 为 `GitIdentityBridge`，bundle ID 为 `dev.gitidentitybridge.app`，现有状态目录与配置继续复用。包含空格的路径需加引号。构建脚本核对主 executable 与两个 helper 的实际 arm64 架构、Mach-O 最低系统版本及 `codesign --verify --deep --strict`。

```sh
cd dist
shasum -a 256 -c SHA256SUMS.txt
```

helper 位于 `.app/Contents/Helpers/`，通过 App bundle 内路径定位；独立移动 `.app` 后不依赖构建源码目录。Git、SSH、公钥与 agent 仍来自本机。

源码归档排除 build、dist、SPM cache、IDE 用户数据、Serena 状态与日志。正式签名需要 Developer ID Application 证书：先签嵌入 executable，再签 App，提交 notarization 并 staple。当前交付是可本地运行的 ad-hoc 版本。

## 1.4.2 本轮构建验收

94 条 Core、12 条 Release UI 和 CLI 六组双向流程全部通过。本轮文件保存在 `build/PerformanceOptimization-1.4.2/`：Core 全量 `core-final.log`，Release UI 全量 `ui-full.log` / `UIFull.xcresult`，CLI `cli-acceptance.json`，标准打包 `package-release.log`。性能计时与实际 Git 跟踪分开，结果见 [PERFORMANCE.md](PERFORMANCE.md)。

1.4.2 / build 9 的源码 ZIP 已解压到新建临时目录，直接执行归档中的 `Scripts/package-app.sh Release` 独立构建成功。66 个构建输入与当前 App/Core/tests/scripts/project 逐文件一致，脚本执行权限保持。核对三个 executable 的 arm64/minOS 14.0、deep/strict ad-hoc 签名，以及源码目录外使用 `/dev/null` 配置执行内嵌 SSH helper 的 `-G`；没有网络连接。临时构建目录已清理。记录为 `build/PerformanceOptimization-1.4.2/source-archive-verification.json`，构建日志为 `source-rebuild.log`，机器摘要见 [evidence/verification.json](evidence/verification.json)，最终 ZIP SHA256 见 `dist/SHA256SUMS.txt`。

## 1.4.1 历史构建验收

1.4.1 / build 8 的源码 ZIP 已解压到新建临时目录，直接执行归档中的 `Scripts/package-app.sh Release` 构建成功；脚本执行权限保持。核对版本、三个 executable 的 arm64/minOS 14.0、deep/strict 签名，以及内嵌 SSH helper 从源码目录外使用 `/dev/null` 配置执行 `-G`，不连接网络。临时构建已清理，归档的 65 个构建输入与已验证源码逐文件一致。日志为 `build/source-rebuild-1.4.1.log`，结果为 `build/source-archive-verification-1.4.1.json`；该版本机器摘要见 [evidence/verification-1.4.1.json](evidence/verification-1.4.1.json)。

本轮 Core 全量 90 条、Release UI 全量 11 条、CLI 六组均通过。日志分别为 `build/replacement-core-full.log`、`build/replacement-ui-full.log` 和 `build/replacement-cli-acceptance.log`，桌面结果包为 `build/UIHistoryReplacement-1.4.1-2.xcresult`；标准 Release 打包日志为 `build/replacement-release-build.log`。运行明细和首次定向调试记录见 [ACCEPTANCE.md](ACCEPTANCE.md)。

历史 1.4.0 独立构建记录保留为 `build/source-archive-verification-1.4.0.json`、`build/source-rebuild-1.4.0.log`，该版本机器记录为 [evidence/verification-1.4.0.json](evidence/verification-1.4.0.json)。

历史 1.3.1 独立构建记录保留为 `build/source-archive-verification-1.3.1.json`、`build/logs/source-rebuild-1.3.1.log`，该版本机器记录为 [evidence/verification-1.3.1.json](evidence/verification-1.3.1.json)。
