---
name: lumen-host-dev-healthcheck
description: 本机系统与开发环境一键体检（Windows）。只读采集机器基线、分区、事件日志、驱动、账户、安全软件与编程环境，按三档（故障/观察项/噪音）判读输出分级 Markdown 报告和清理候选清单，支持历史对比与观察项跨次跟踪。当用户说"体检"、"系统体检"、"环境体检"、"健康检查"、"health check"、"一键体检"、"检查本机健康状况"、"排查开机/关机异常"时使用。
name_cn: Lumen-主机开发环境体检
description_cn: Windows 一键体检：只读采集系统与开发环境十大维度，三档判读输出报告与清理候选，支持历史对比与观察项跟踪。
---

# Lumen-主机开发环境体检（lumen-host-dev-healthcheck）

把「一次系统体检」固化成可重跑流程：**只读采集 → 分级判读 → 报告落盘 → 清理候选待确认**。
不擅自清理，只把事实摆清楚，并把「该不该动、动了怎么回退」讲明白。

## 1. 参数与输出

| 参数 | 行为 | 默认 |
|---|---|---|
| 全量 | 采集 A–J 全部维度 | ✅ |
| `-Quick` | 仅 baseline / disk / events / boot 四块 | 关 |
| `-Sections <名>` | 指定章节：baseline,disk,events,boot,drivers,accounts,av,clean,dev,observe | 全部 |
| `-ExtraChecks <json>` | 外置扩展清单（自定义事件/清理候选/扫描根，见下） | 无 |
| `-ScanRoots <路径>` | 编程环境磁盘热点扫描根（数组） | 当前目录 |
| `-OutFile <json>` | collect 的 JSON 输出路径 | stdout |

render 参数：`-InputFile`（必填）、`-OutFile`（默认 `~/.healthcheck/reports/<编号>-HealthCheck.md`）、`-Compare`（与最近快照对比）。

**调用方式**（本机执行策略可能为 AllSigned，必须带 Bypass）：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File <skill>\scripts\collect.ps1 -OutFile "$env:TEMP\hc.json"
powershell -NoProfile -ExecutionPolicy Bypass -File <skill>\scripts\render.ps1 -InputFile "$env:TEMP\hc.json" -Compare
```

终端同时打印三档统计与清理候选合计；报告归档在 `~/.healthcheck/reports/`（编号命名，只增不覆盖）。

## 2. 执行纪律（硬约束，违反即视为执行失败）

1. **默认只读。** 不写注册表、不删文件、不改服务、不启停进程。脚本允许的写操作仅三种：报告 .md、采集 JSON 快照、观察项状态 `observe.json`。
2. **先出候选，再执行。** 任何清理/修复先输出带编号的候选清单，用户逐项确认后才执行（执行阶段由 agent 按报告与用户交互完成，不在脚本内）；未确认项标注「待确认」。
3. **无法处理必须给系统层原因。** 权限拒绝 / ACL 限制 / 设计如此 / 统计假象，写清是哪一类；必要时附 ACL、注册表键或事件原始证据。不允许只写「删不掉」。
4. **不做清单外的顺手优化。**
5. **结论三档分类。** 每条必须标注 **故障 / 观察项 / 噪音**。
6. **不臆造数据。** 采集失败写「未采集」；不适用（如无 Docker）写「不适用」。
7. **执行后必须可回滚。** 每项变更记录操作前/后/空间变化/成败，按 ✅ 一键恢复 / ⚠️ 需重装 / ❌ 永久标注。

## 3. 体检维度（A–J）与采集口径速览

| 节 | 维度 | 主要采集源 |
|---|---|---|
| A | 机器基线 | `Win32_ComputerSystem/Product/BaseBoard/Processor/BIOS`、`Get-PhysicalDisk`；BIOS 日期 >3 年 → 观察项；磁盘 HealthStatus ≠ Healthy → 故障 |
| B | 分区与内存文件 | `Win32_LogicalDisk(DriveType=3)`、`Win32_PageFileSetting/Usage`、`hiberfil.sys`；分区剩余 <10% → 故障 |
| C | 事件日志（7 天 + 30 天） | `Get-WinEvent`，**必须带 ProviderName**（同 Id 不同来源含义完全不同）；含错误/严重事件按来源聚合 Top20 |
| D | 启动与电源 | 注册表 `HiberbootEnabled`、`powercfg /a`；快速启动故障链判定见第 4 节 |
| E | 驱动与设备 | 读 `%WINDIR%\INF\oem*.inf` 的 `[Version]` 段（不依赖 pnputil 提权）；可疑服务 = `Auto + Stopped + ExitCode 1066`；问题设备 = `ConfigManagerErrorCode ≠ 0` |
| F | 账户 | `Get-LocalUser`、`Win32_UserProfile`（无 profile 目录 = 从未登录）、`Administrators` 成员、疑似残留沙箱账户 |
| G | 安全软件 | `root\SecurityCenter2`、安全中心 Provider 注册（幽灵 AV 检测）、`Get-MpComputerStatus`、防火墙配置 |
| H | 清理候选 | 三档（可安全删除/需确认/明确不可删）；候选路径**按固定盘动态枚举**生成；必须先查 `User Shell Folders` 重定向保护 |
| I | 编程环境 | 运行时（含 shim/存根类别区分）、PATH 健康、端口占用、代理与镜像、包管理缓存体积、磁盘热点（限定根+深度+时限）、Run 自启项 |
| J | 观察项 | 30 天事件窗口 × 历史状态 `observe.json`；跨次累计 |

## 4. 判读规则表（核心判据）

| 事件组合 / 现象 | 根因假设 | 判定 |
|---|---|---|
| `Kernel-Boot 29` + `Kernel-Power 41` + `EventLog 6008` 成对 | `hiberfil.sys` 读写失败（0xC00000D4） | **故障**：快速启动故障链；最近一次早于本次开机则降为观察项 |
| `7024` + AUTO_START 服务 `Stopped` + `ExitCode = 1066` | 孤儿驱动包（无设备绑定） | **故障**：卸载该 inf 包 |
| `Ntfs 147/149` 时间戳集中于唤醒瞬间 | 跨挂起 IO 统计 | **噪音** |
| `WUDFRd 219` + 设备 ProblemCode = 0 | 用户态组件开机首试失败后系统自动重试成功（2026-12-02 实机确认为已知开机噪音，30 天 136 条同模式） | **噪音**（不进 observe 跟踪；设备出感叹号才升级） |
| `DPTF/ESIF ERROR` + 内核驱动 Running | 用户态日志噪音 | **观察项** |
| AV 注册指向的 exe 不存在 | 幽灵登记 + ACL 限制 | **判定不处理**（该键 ACL 只给 wscsvc） |
| 目录被 Shell Folders 指向 | 用户数据目录 | **明确不可删** |
| BIOS 日期 > 3 年 | 固件陈旧 | **观察项**（不建议贸然刷） |
| 固定 pagefile 且 PeakUsage = 0 | 预留但闲置 | **观察项**（配置类） |

事件「是否正在发生」的判定基准：**最近一次出现时间 vs 本次开机时间**——晚于开机 → 故障；早于 → 已修复仍在窗口内 → 观察项（注明需再观察 1–2 次关机开机）。

完整的 11 条误判实战记录（Shell Folders 重定向、BCD 启动项、InfName 映射假阳性、同 Id 统计放大、枚举被拒假性 0 体积等）见 [traps.md](./references/traps.md)——**判读前必读**。

## 5. 扩展探查（ExtraChecks）

机器特有的检查不进脚本，写入 JSON 清单用 `-ExtraChecks` 传入：

- 自定义事件（log/id/provider/label/判档）→ 并入 C 节采集与 J 节观察项
- 自定义清理候选（path/tier/reason）→ 并入 H 节，标注来源 external
- 追加磁盘热点扫描根

字段规范与示例见 [extra-checks.md](./references/extra-checks.md)。仅在需要自定义检查时读取。

## 6. 观察项状态与对比（observe.json）

- 路径：`~/.healthcheck/state/observe.json`；**由 render.ps1 在每次渲染后写入**（collect 只读合并）。
- 每项记录 `firstSeen / count / lastSeen / resolvedAt`：30 天窗口内计数 >0 → count+1 并刷新 lastSeen（firstSeen 保留最早）；归零 → 移出活跃集（记录 resolvedAt）。
- **连续 3 次仍报**（count ≥ 3）→ 报告中该观察项升级标注「建议处理」。
- 报告归档只增不覆盖；`-Compare` 读取 `~/.healthcheck/reports/` 最近一份 JSON 快照，输出分区剩余 Δ 与观察项 Δ。想重置基线，删除对应 `.json` 快照即可。

## 7. 工作流程

1. 解析参数（全量 / `-Quick` / `-Sections` / `-ExtraChecks` / `-ScanRoots`）
2. `collect.ps1 → JSON`（逐节容错，单项失败进 `meta.errors` 不中断；全局 5 分钟时间预算）
3. 阅读第 4 节判据 + traps.md，判读产出三档
4. `render.ps1` 套模板生成 Markdown + 更新 observe.json + 存 JSON 快照
5. 终端打印报告路径、三档统计、清理候选合计
6. **停止**，把报告要点向用户汇报；清理/修复候选逐项确认后才进入执行阶段（按第 2 节纪律记录）

## 8. 环境注意事项（Windows / PowerShell 5.1）

1. `.ps1` 一律 **UTF-8 with BOM**；**双引号字符串内禁止全角引号**（PS 5.1 会把 “ ” 当字符串定界符）；**双引号 here-string 内禁止 markdown 三连反引号**（` ``` ` 会触发 tokenizer Bug「missing terminator: "@」，含代码围栏的模板一律用单引号 here-string + 占位符 Replace）。改完跑语法复检：
   ```powershell
   $e=$null; $null=[System.Management.Automation.Language.Parser]::ParseFile(
     '<skill>\scripts\collect.ps1',[ref]$null,[ref]$e); $e
   ```
2. 脚本内中文路径用字符码拼：`'C:\' + [char]0x8FC5 + [char]0x96F7 + [char]0x4E0B + [char]0x8F7D`（拼出 C 盘的迅雷下载目录名）。
3. 部分采集需管理员（`pnputil /enum-drivers`、`vssadmin`、`bcdedit`、SMART 计数）；非管理员**不报错中断**，字段写「需管理员」。严格孤儿驱动判定受限时用 `ExitCode 1066` 等价信号并标注 `limited`。
4. 全盘递归统计体积必须限定根目录与深度，单次采集控制在 5 分钟内（脚本内有 `Test-Budget` 时间预算兜底）。

## 9. 扩展检查项的两种方法

**方法一（外置，推荐）**：ExtraChecks JSON（第 5 节），不改代码。
**方法二（函数）**：`collect.ps1` 新增 `function Get-<维度>`（只用只读 cmdlet）→ `$result.<键>`；`templates/report.md` 加 `{{占位符}}`；`render.ps1` 的 `$map` 补渲染逻辑；本文件第 3 节补口径、第 4 节补判据；用 `-Sections <新键>` 单独验证再全量回归。

## Resources

### `scripts/collect.ps1`
只读采集器：A–J 十节 → JSON；动态枚举固定盘生成清理候选；ExtraChecks 合并；5 分钟时间预算；逐节容错。

### `scripts/render.ps1`
判读渲染器：套判读规则产出三档 + 报告 Markdown 落盘；**写入 observe.json 观察项状态**（连续 3 次升级建议处理）；`-Compare` 历史对比；存 JSON 快照。

### `templates/report.md`
报告骨架（10 章 11 个占位符）。

### `references/traps.md`
11 条误判实战记录 + 实现限制说明。判读前必读。

### `references/extra-checks.md`
ExtraChecks 外置扩展清单的 JSON 字段规范与示例。

## 跨 agent 适配性（2026-12-02 重构评估）

| 层 | 依赖 | 跨 agent 可用性 |
|---|---|---|
| 方法论（十大维度采集 + 三档判读 + 11 条误判对照） | 无 | 任何 LLM agent 通用 |
| scripts/collect.ps1 / render.ps1 | PowerShell 5.1+ | Windows 下任何 agent（采集目标是 Windows，PowerShell 是系统要求而非 agent 绑定） |
| 报告模板与观察项跨次跟踪 | 纯 Markdown/JSON | 通用 |

结论：面向 Windows 主机的体检流程，agent 无关——任何 agent 按同一脚本与判读规则使用，约 95% 可用（Windows 平台前提）。
其余平台：脚本可直接被 Claude Code / Codex / Pi / OpenClaw 等 agent 以命令行方式调用，不依赖任何平台工具。
