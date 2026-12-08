---
name: lumen-local-env-handbook
description: 当用户要求生成或更新本机环境文档、给新 agent 一份环境说明、或新 agent 首次接入本机时，使用此技能。技能会探查本机的工具链、Python 环境（多套解释器）、网络与 pip 配置、各 Agent 供应商状态，然后生成结构化的 AGENT.md（人读契约文档）与 env-baseline.json（机器读环境基准）双文档，供多 agent 协作时共用。触发语句：生成环境文档、更新 AGENT.md、给新 agent 看本机环境、刷新环境说明。
name_cn: Lumen-本地环境手册生成
description_cn: 探查本机工具链、Python、pip 与代理、各 Agent 供应商状态，一键生成 AGENT.md + env-baseline.json 双文档，供多 agent 协作共用。
---

# Lumen-本地环境手册生成（lumen-local-env-handbook）

目标：让任意 agent 在几分钟内产出一份准确、可复核的本机环境文档，供后续所有 agent 会话开始时读取，避免重复摸索与踩坑。

## 核心约束（不可违反）

1. **只读探查，不改环境。** 本技能只生成/刷新文档，绝不安装、卸载、升级或修改任何环境配置（PATH、pip.ini、conda、供应商配置均不动）。若任务需要改环境，停下来先向用户说明并获得明确批准。
2. **不把易变事实写死在技能正文。** 版本号、路径、端口、进程数一律由 `scripts/collect.ps1` 现场采集；机器特有检查（服务、端口、残留组件）通过 `-ProbeFile` 外置传入，不硬编码进脚本。
3. **探查幂等可重跑。** 每次重新采集事实并整体重渲染，除“已知非故障”区间与时间戳外不追加历史内容；同一环境连跑两次结果应一致。
4. **输出区分“事实”与“约定”。** 事实 = 工具版本、安装路径、端口、配置位置（会变，需定期刷新）；约定 = 该用什么、不该用什么、为什么（给 agent 的红线，见“固化约定区”）。
5. **绝不写入任何 API key / token。** 采集只取 `base_url`、模型名、provider 名；发现明文 key 只标注“存在明文 key 于 `<文件路径>`”。渲染后对两个输出文件统一执行脱敏兜底（形如 `sk-` 的密钥串替换为 `<redacted>`）。
6. **覆盖前必须备份。** 目标文件已存在时，先复制到 `%USERPROFILE%\.dsh\env-backups\` 下（文件名.时间戳.bak）。
7. **“已知非故障”章节跨次保留。** 用 HTML 注释标记区间；重跑时原样搬移，不要重新生成，否则每次都要重新判断哪些告警可接受。
8. **双输出同步生成。** AGENT.md 与 env-baseline.json 由同一次探查渲染，两者描述同一份事实，不允许只更新其中一个。
9. **工具路径必须区分类别。** PATH 直连 / `.cmd`/`.bat`/`.ps1` shim 启动器 / WindowsApps 商店存根，三者不可混为一谈——agent 依据路径类别决定能否直接调用。
10. **`scripts/collect.ps1` 必须是 UTF-8 with BOM。** Windows PowerShell 5.1 会把无 BOM 的脚本按 ANSI 解析，中文注释与字符串直接导致语法错误。修改脚本后先跑语法复检：

    ```powershell
    $e=$null; $null=[System.Management.Automation.Language.Parser]::ParseFile(
      '<skill目录>\scripts\collect.ps1',[ref]$null,[ref]$e); $e
    ```

## 探查清单（跑什么、为什么）

按组执行；任何一组失败只记为“待人工确认”，不中断整体流程。

| 组 | 探查内容 | 为什么查它 |
|---|---|---|
| 系统与工作区 | 系统版本、用户、当前工作区、各文件系统盘剩余空间 | 文档头部信息；判断是否换机/换盘 |
| PATH 健康 | Machine/User PATH 条数、重复组、失效项、危险项（如 `miniconda\Library\bin`） | PATH 错乱是多 agent 环境最常见故障；`Library\bin` 引发 DLL 冲突 |
| 工具版本 | node/npm/pnpm/bun/python/conda/git/claude/codex/uv 的版本与可执行文件位置（区分类别） | 填充“工具链速查”表；版本漂移影响插件兼容性；shim/存根会误导调用 |
| Python 解析 | 裸 `python` 指向、`python3` 存在性、conda 环境列表与各环境 Python 版本（读 conda-meta，不逐个 `conda run`） | 区分多套解释器；确认 `python3` 商店存根是否复活；快速取全量环境版本 |
| pip | `pip config list` | 确认主源/备用源/是否误设常驻 proxy |
| 网络与代理 | 常见代理端口监听状态（默认 7897/7890/10809，可用 `-ProxyPorts` 覆盖）、注册表系统代理开关 | 判断代理是否在线、端口是否变更；pip 回退策略依赖它 |
| DSH profile | `%USERPROFILE%\.dsh\profiles\desktop\package.json` 的 bundles 与 dependencies、DSH 进程数 | 确认实际加载的插件集合；判断是否出现常驻记忆组件 |
| 记忆类残留 | profile 中 `hindsight`、`~/.hindsight` 目录、9077 端口 | 防止“已移除但被重新引入”或进程残留 |
| Claude / cc-switch | `~/.claude/settings.json` 的 `env.ANTHROPIC_BASE_URL` 与模型名（**不取 token**）；cc-switch.db 的 providers 列表（只读，只取名称与是否当前） | 确认当前供应商链路；避免 agent 误判“应该用哪个模型” |
| Codex | `~/.codex/config.toml` 的 `model`、`model_provider`、`base_url`（**屏蔽 bearer token**） | 与 cc-switch 记录比对，发现配置漂移 |
| git | `git config --global user.name/user.email` | 缺少身份会让 agent 提交失败 |
| 扩展探查 | `-ProbeFile` JSON 中声明的自定义工具与检查 | 机器特有组件（服务/端口/残留）外置化，见下方“扩展探查” |

## 双输出文件

| 文件 | 角色 | 消费者 |
|---|---|---|
| `AGENT.md` | 人读契约：事实章节（可重跑刷新）+ 约定章节（红线）+ 已知非故障 + 待办 | 所有 agent 会话开始时阅读 |
| `env-baseline.json` | 机器读基准：`schema_version`、`collected_at`、`machine`、`path_health`、`tools`（含 `kind`/`origin` 字段）、`python`、`providers`、`custom_checks`、`todo` | 程序与其他 agent 可直接解析消费 |

两者由 `collect.ps1` 同一次探查渲染；`facts` 一致，仅形态不同。

## 扩展探查（ProbeFile）

机器特有检查不硬编码进脚本。需要探测默认清单之外的工具（如 ffmpeg）、服务端口、残留组件时，编写一个 JSON 探查文件并通过 `-ProbeFile` 传入：

- 字段规范、写法示例（含 Windows 服务端口检查、Linux 服务检查）见 [probe-file.md](./references/probe-file.md)。仅在需要添加自定义检查时读取该文件。
- 探查结果：自定义工具并入 AGENT.md 第 2 章“工具链速查”（标注来源为“扩展”）；自定义检查进入第 8 章“扩展探查”，未通过的项自动追加到“待办”。

## 文档骨架（每章填什么、数据从哪来）

| 章节 | 写什么 | 取数来源 |
|---|---|---|
| 1. 机器与工作区 | 系统版本、用户、工作区、磁盘、代理状态 | 探查组“系统与工作区”“网络与代理” |
| 2. 工具链速查 | 工具/版本/路径/路径类别四列表（内置 + ProbeFile 扩展） | 探查组“工具版本”“PATH 健康” |
| 3. Python / conda 规则 | 每套解释器的用途与调用方式（**用途是约定，版本是事实**） | 探查组“Python 解析” |
| 4. 网络与 pip | 主源、备用源、代理端口、回退方式 | 探查组“pip”“网络与代理” |
| 5. DSH | profile 路径、当前 bundles、插件增删的正确方式 | 探查组“DSH profile” |
| 6. 各 Agent 供应商 | Claude/Codex 当前指向与切换入口、记忆组件状态 | 探查组“Claude / cc-switch”“Codex”“记忆类残留” |
| 7. 已知非故障 | 原样保留上一版区间内容 | 旧文档标记区间 |
| 8. 扩展探查 | ProbeFile 自定义检查结果（未使用则标注“本次未使用”） | 探查组“扩展探查” |
| 9. 行为约定 | 固化红线（见“固化约定区”） | 静态内容，不采集 |
| 10. 自检 | 可粘贴的最小检查命令 | 静态内容 |
| 11. 待办 | 由本次探查自动推导的异常项 | 探查结果的条件判断 |

`AGENT.md` 中“已知非故障”必须用以下标记包裹，供脚本识别搬移：

```markdown
<!-- KNOWN-ISSUES:BEGIN -->
（表格内容）
<!-- KNOWN-ISSUES:END -->
```

## 固化约定区（红线，必须原样写入输出文档）

| 红线 | 理由 |
|---|---|
| 用 `conda run -n <env>` 或显式解释器路径，**不要依赖裸 `python`** | 机器上常有多套 Python（系统/conda base/业务 env），裸 `python` 命中的通常不是目标环境 |
| **不要用 `python3`** | Windows 商店别名是 0 字节存根，会弹商店或直接失败 |
| **安装 Python 包用 `python -m pip install`，不用裸 `pip`** | 裸 `pip` 与 `python` 可能指向不同解释器——裸 pip 装完后目标解释器里仍 import 不到（2026-12 实测）；`python -m pip` 保证装进即将运行代码的那个解释器 |
| **PowerShell 中含 f-string/列表推导/嵌套引号的 Python 代码不要用 `python -c "..."` 内联执行，改写临时 `.py` 文件运行** | PowerShell 对内嵌双引号的解析会切碎复杂 `-c` 代码，报 ParserError 且整条命令不执行（2026-12 实测两次）；落文件零转义问题，用完即删 |
| **判断外部命令成败看退出码与实际产物，勿把红色 NativeCommandError 当失败** | pip/npm 等把进度与提示写 stderr，PowerShell 5.1 以红色显示为"错误"，实际操作常已成功；先验证产物（`python -m pip show <pkg>`、`npm ls -g`）再下结论 |
| **`pip.ini` 不要常驻 `proxy`** | 常驻代理会让国内镜像也走代理，代理软件关闭时连镜像都装不了；需要时单次 `--proxy` |
| **Claude/Codex 供应商切换只走 cc-switch** | cc-switch 会整体重写 `settings.json` 的 `env`，手改会被覆盖且造成 provider 与实际请求不一致 |
| **不要执行 `npm i -g @anthropic-ai/claude-code` 或 `npm i -g @deepseek-ai/dsh`** | 前者被包装层遮蔽、装了也不生效；后者与桌面版争 profile |
| **不要填写 `~/.clawgod/provider.json` 的 apiKey** | 一旦非空会覆盖 cc-switch 写入的 `ANTHROPIC_*`，切换失效 |
| **不要重新引入 Hindsight 或同类常驻记忆 daemon** | 历史教训：空闲约 1 GB RSS + 约 5 GB 运行时缓存，且会在会话开始自动拉起 |
| **删除/覆盖配置前先备份到 `%USERPROFILE%\.dsh\env-backups\`** | 无版本控制的环境文件只能靠备份回滚 |
| **文档内不写 API key/token**，只写“存在明文 key 于 X” | 文档会被多次读取、可能被复制外传 |
| **不要依据本文档版本号直接发起安装/升级**，环境变更需用户批准 | 文档是快照，环境可能已变化；本技能不负责改环境 |

> 注：固化约定随环境演进。若某条约定因环境变化不再成立（例如换了包管理器），应修改本表并说明原因，而不是静默删除。

## 更新流程

**何时重跑：** 更换或升级工具链；新增/移除 agent 插件或 profile bundles 变化；切换供应商、改模型、换代理端口；新 agent 首次接入；用户要求“刷新环境说明”。

**怎么跑**（`<skill>` = 本技能安装目录；Windows PowerShell 5.1）：

```powershell
# 1) 预览（只打印 AGENT.md，不写任何文件）
powershell -NoProfile -File <skill>\scripts\collect.ps1 -PrintOnly

# 2) 正式生成（自动备份旧文件；输出 AGENT.md + env-baseline.json）
powershell -NoProfile -File <skill>\scripts\collect.ps1

# 3) 指定输出与备份目录、代理端口、扩展探查
powershell -NoProfile -File <skill>\scripts\collect.ps1 `
  -Output .\AGENT.md -JsonOutput .\env-baseline.json `
  -BackupDir "$env:USERPROFILE\.dsh\env-backups" `
  -ProxyPorts 7897,7890 -ProbeFile .\my-probes.json
```

- 脚本逐组采集，单项失败打印“待人工确认”，退出码仍为 0；
- 生成后人工复核：**事实**是否与当前机器一致，**约定**是否仍然成立；
- 机器特有检查（服务/端口/残留组件）放入自己的 ProbeFile 常备使用，不要要求修改脚本。

**如何 diff：**

```powershell
$bak = Get-ChildItem "$env:USERPROFILE\.dsh\env-backups\AGENT.md.*.bak" |
       Sort-Object LastWriteTime -Descending | Select-Object -First 1
Compare-Object (Get-Content $bak.FullName) (Get-Content .\AGENT.md)
```

预期差异只应出现在“事实”章节；若“约定”章节出现差异，说明有人改了红线，必须人工确认。

## 验收标准

1. 跑一遍脚本，产出 AGENT.md 与 env-baseline.json，结构完整，事实项无“待人工确认”（除非该工具确实不存在）。
2. 故意变更一个环境事实（如新增一个环境变量），重跑后两个文件都能反映变化，且值一致。
3. 连续跑两次，除时间戳外输出一致（幂等）。
4. 输出中不含任何 `sk-` 开头的字符串（脱敏生效）。
5. 传入含自定义检查的 ProbeFile 后，第 8 章出现结果且未通过项出现在待办；不传时标注“本次未使用”。

## Resources

### `scripts/collect.ps1`

Windows PowerShell 5.1 单脚本：只读探查本机 11 组事实 → 渲染 AGENT.md + env-baseline.json；支持 `-PrintOnly` 预览、`-ProbeFile` 扩展、`-ProxyPorts` 自定义端口；覆盖前自动备份；保留 KNOWN-ISSUES 区间；输出 UTF-8 无 BOM。

### `references/probe-file.md`

扩展探查清单（ProbeFile）的 JSON 字段规范与平台示例。仅在需要添加机器特有检查时读取。

## 跨 agent 适配性（2026-12-02 重构评估）

| 层 | 依赖 | 跨 agent 可用性 |
|---|---|---|
| 方法论（探查清单/双文档契约结构） | 无 | 任何 LLM agent 通用 |
| scripts/collect.ps1 | PowerShell 5.1+（Windows） | Windows 下任何 agent；macOS/Linux 需换 shell 采集 |
| AGENT.md 读取方 | 项目根说明文件（CLAUDE.md/AGENT.md 等）是 Claude Code、Codex、Pi、OpenClaw 共认的行业惯例 | 天然多 agent |

结论：设计目标即多 agent 协作（AGENT.md/env-baseline.json 供所有 agent 共读），Windows 环境约 95% 跨 agent 可用。
其余平台：脚本可直接被 Claude Code / Codex / Pi / OpenClaw 等 agent 以命令行方式调用，不依赖任何平台工具。
