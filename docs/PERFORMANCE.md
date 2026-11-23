# Git Identity Bridge 1.4.2 性能优化验证

日期：2026-11-16（Asia/Shanghai）。对比版本：1.4.1 / build 8 → 1.4.2 / build 9。环境：macOS 15.7.1 arm64、Swift 6.2.3、Xcode 26.2、Git 2.50.1。

本次减少已确认的重复完整历史扫描和逐提交 Git 子进程启动，并为任务提供阶段、用时、可浏览的任务记录和取消。缓存后仍检查源状态，映射复用仍核对真实对象。

## 对比结果

使用同一组新建临时仓库和本地 bare remote，分别包含 200、330、180 个提交。下表耗时取三次完整运行总耗时的中位数；Git 调用次数来自独立的跟踪运行，跟踪开销不进入耗时结果。

| 操作 | 优化前 | 优化后 | 耗时减少 | 实际 Git 调用 |
|---|---:|---:|---:|---:|
| 三个仓库连续两轮检查 | 2.910 s | 1.519 s | 47.8% | 298 → 164 |
| 710 个已映射提交的导出 | 14.389 s | 0.360 s | 97.5% | 1,436 → 23 |

检查第 2 轮的三个仓库均没有再执行 `rev-list --objects` 或 `cat-file`，即时状态和配置仍重新读取。映射导出共复用 710 个提交，新增提交为 0；HEAD 和身份预览保持，真实 tree 与 parents 继续校验。

### 检查分项

接口为 `RepositoryInspector.inspect(includeHistory: false)`；保留默认的展示数据读取。同一 inspector 在一个进程内连续检查两轮。preflight 还省去了展示数据读取，但未将它的耗时混入此表。

| 临时仓库 | 提交数 | 第 1 轮耗时 | 第 2 轮耗时 | 第 1 轮 Git 调用 | 第 2 轮 Git 调用 |
|---|---:|---:|---:|---:|---:|
| source-0 | 200 | 0.428 → 0.322 s | 0.478 → 0.239 s | 49 → 31 | 49 → 23 |
| source-1 | 330 | 0.463 → 0.293 s | 0.514 → 0.223 s | 51 → 33 | 51 → 23 |
| source-2 | 180 | 0.467 → 0.286 s | 0.430 → 0.200 s | 49 → 31 | 49 → 23 |

### 已映射导出分项

接口为 `HistoryRewriteEngine.export`；两版使用相同的已保存规则、map 和 canonical / published 对象。每个仓库在计时前取得 canonical HEAD，该次查询不计入下表的调用次数。

| 临时仓库 | 复用提交 | 优化前 | 优化后 | 实际 Git 调用 |
|---|---:|---:|---:|---:|
| source-0 | 200 | 3.867 s | 0.106 s | 405 → 7 |
| source-1 | 330 | 6.931 s | 0.149 s | 666 → 9 |
| source-2 | 180 | 3.587 s | 0.106 s | 365 → 7 |

分项耗时分别取中位数，因此逐行相加可能与“完整运行总耗时中位数”略有不同。原 2026-11-12/13 诊断中的业务仓库、7.079 秒扫描和 468 次调用属于另一组数据，本次没有重测这些业务仓库，也没有将其作为上表基准。

## 具体改动

- 完整历史能力结果由 inspector actor 按 common directory / 精确 HEAD 缓存。首次扫描、HEAD 改变、失败或取消后的未完成扫描仍需实际读取对象；工作区、Git 操作和锁、HEAD、index、身份与配置每次复核。
- 合并目录定位和 Git 路径查询。preflight 不再取得仅用于页面展示的 remote、配置来源、分支列表和提交数。其他能力已阻断仓库时，保留当前树 attributes / gitlink 提示。
- 导出和导入每批读取最多 128 个 canonical / published commit。复用节点核对对象类型、tree 和 parent 顺序，保留身份预览、target/epoch 隔离与同步基线。
- 常规进度进入线程安全缓冲，每 100ms 合并发布到独立 ObservableObject，结束前刷新剩余事件。任务表按写入 revision 重读，内容相同不重新发布。footer 显示阶段、消息、用时和取消，执行中可切换任务记录、打开 Finder。

没有新增依赖、数据库 schema 或持久缓存格式。新进程重新建立历史能力缓存。

## 实际回归

94 项 Core、12 项 Release UI、CLI 六组双向流程全部通过。新增 Core 用例验证缓存后的 dirty / MERGE_HEAD / 配置变化拦截、HEAD 变化后已删除 LFS pointer 的历史检测、批量映射复用的真实对象和错误 parents 拒绝、任务 revision 与重启持久化。

新增桌面用例在启动后将临时 source 推进到 24,001 个真实提交，扫描 72,003 个可达对象；检查阶段和用时，3 秒内进入任务页，取消后 10 秒内恢复就绪。核对源 HEAD、index、配置和工作文件，以及空 bare remote 的 ref 保持。该流程在最终 12 项全量 Release UI 中通过。

![真实大历史的扫描阶段与用时](evidence/history-scan-progress.png)

![取消后恢复就绪并继续浏览任务](evidence/history-scan-cancelled.png)

## 证据与范围

机器摘要见 [performance-1.4.2.json](evidence/performance-1.4.2.json)，完整验收见 [ACCEPTANCE.md](ACCEPTANCE.md)。原始文件保留在本地 `build/PerformanceOptimization-1.4.2/`：`Benchmark.swift`、`compare-benchmarks.py`、`before-native-1..3.jsonl`、`after-native-1..3.jsonl`、两版实际 Git 跟踪和 `performance-summary.json`。源码归档包含报告与机器摘要，原始日志、临时仓库和 benchmark executable 不纳入源码 ZIP。

计时直接调用 `/usr/bin/git`，三次配对交替运行两版；跟踪 wrapper 只记录参数并执行真实 Git。三个临时 source 的 84 个工作文件及 Git 元数据摘要全部保持。所有自动化 Git 写入均限于新建临时工作区和本地 bare remote。

此处衡量本地检查与完全复用映射的导出，不包含远端网络、认证、服务器处理或整个 sync 的端到端耗时。本轮没有采到生产繁忙线程或内存峰值，不能据此排除所有偶发卡顿；已确认的重复工作和桌面取消路径已修复并验证。
