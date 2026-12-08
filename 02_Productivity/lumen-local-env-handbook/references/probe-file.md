# Probe File（扩展探查清单）

当默认探查组不够用时（机器特有工具、本地服务端口、残留组件检查等），编写一个 JSON 探查清单并通过 `collect.ps1 -ProbeFile` 传入。**机器特有检查一律外置到这里，不要要求修改脚本。**

## 使用方式

```powershell
powershell -NoProfile -File <skill>\scripts\collect.ps1 -ProbeFile .\my-probes.json
```

- 自定义工具：探测结果并入 AGENT.md 第 2 章“工具链速查”（工具名带 * 标记）与 `env-baseline.json` 的 `tools`（`origin` = `probe`）。
- 自定义检查：结果进入 AGENT.md 第 8 章“扩展探查”；状态为“未通过”的项自动追加到第 11 章“待办”。
- 文件建议保存为 UTF-8（带不带 BOM 均可，脚本会自动剥离）。

## 顶层字段

```json
{
  "tools":  [ ... ],
  "checks": [ ... ]
}
```

两个字段均可选；至少提供一个。

## tools 字段（自定义工具版本探查）

| 字段 | 必填 | 说明 |
|---|---|---|
| `id` | 是 | 稳定标识，进入 JSON 基准 |
| `label` | 否 | 文档显示名，缺省用 `id` |
| `commands` | 建议 | 工具名候选数组（依次经 `Get-Command` 解析命中，只接受命令名而非路径） |
| `version_args` | 否 | 版本参数，**仅允许只读开关**：`--version` / `-version` / `-V` / `-v` / `V` / `ver`；缺省 `--version`。其余值会被拒绝并在结果中标注 |
| `version_regex` | 否 | 单捕获组正则；从版本命令输出中提取版本；缺省取首行输出 |

> 安全设计：不提供 `version_command` 之类的完整自定义命令字段——工具版本探查固定为“`Get-Command` 解析的可执行路径 + 只读版本开关”，ProbeFile 无法注入任意命令或参数。

示例（探测 ffmpeg 与自定义 JDK）：

```json
{
  "tools": [
    {
      "id": "ffmpeg",
      "label": "ffmpeg",
      "commands": ["ffmpeg"],
      "version_args": ["--version"],
      "version_regex": "ffmpeg version\\s+([^\\s]+)"
    },
    {
      "id": "java",
      "label": "Java",
      "commands": ["java"],
      "version_regex": "version \"?([\\w.+]+)\"?"
    }
  ]
}
```

## checks 字段（自定义检查，常用于服务/端口/残留）

**安全设计：本技能不执行 ProbeFile 里的任何外部命令。** 检查以声明式 `type` 表达"查什么"，由脚本内置的只读检查器执行（`Get-NetTCPConnection` / `Get-Service` / `Test-Path` / `Get-Process`），不存在由外部文件驱动命令执行的通道。

四类检查器：

| type | 含义 | 专属字段 | expect 缺省 |
|---|---|---|---|
| `port_listen` | 端口监听状态 | `port`（整数） | `free`（期望空闲；写 `listening` 期望在监听） |
| `service_status` | Windows 服务状态 | `service`（服务名） | `running`（写 `stopped` 期望已停止） |
| `path_exists` | 路径/文件存在性（支持 `%VAR%` 展开） | `path` | `absent`（期望不存在=检查残留；写 `exists` 期望存在） |
| `process_running` | 进程存在性 | `process`（进程名，不带 .exe） | `absent`（期望不在运行；写 `running` 期望在运行） |

公共字段：`id`（必填，稳定标识）、`label`（可选，显示名）、`type`（必填，上表四选一）、`expect`（可选，期望状态，见上表）。

结果状态：`通过`（实际 = 期望）/ `未通过`（实际 ≠ 期望，自动进待办）/ `待人工确认`（目标不存在等异常）。

### 示例：端口、服务、残留目录、进程

```json
{
  "checks": [
    {
      "id": "hindsight-port",
      "label": "Hindsight 残留端口 9077",
      "type": "port_listen",
      "port": 9077,
      "expect": "free"
    },
    {
      "id": "postgres-service",
      "label": "PostgreSQL 服务",
      "type": "service_status",
      "service": "postgresql-x64-16",
      "expect": "running"
    },
    {
      "id": "hindsight-dir",
      "label": "Hindsight 残留目录",
      "type": "path_exists",
      "path": "%USERPROFILE%\\.hindsight",
      "expect": "absent"
    },
    {
      "id": "no-stray-agent",
      "label": "无残留 agent 进程",
      "type": "process_running",
      "process": "hindsight",
      "expect": "absent"
    }
  ]
}
```

### 跨平台说明

`service_status` 仅适用于 Windows（`Get-Service`）；`port_listen` / `path_exists` / `process_running` 的语义可平移到 macOS/Linux（netstat/lsof、test -e、pgrep），本脚本面向 Windows 采集器实现。

## 编写注意

1. `path` 中的 `%VAR%` 环境变量会被展开（`%USERPROFILE%` 等）；反斜杠遵循 JSON 转义规则（`\\`）。
2. 所有检查器均为只读查询，不做任何安装/删除/修改动作；也**不提供**执行自定义命令的通道。
3. `expect` 描述"期望的正常状态"（例如残留目录期望 `absent`）；这样"未通过"才代表出现了需要关注的问题并自动进待办。
4. 私密信息（key/token）不要写进探查文件。
