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
| `commands` | 建议 | 命令候选数组（依次尝试 `Get-Command` 命中） |
| `version_command` | 否 | 取版本的完整命令数组；占位符 `{selected_executable}` 会被替换为实际命中的可执行文件路径；缺省为 `<exe> --version` |
| `version_regex` | 否 | 单捕获组正则；从版本命令输出中提取版本；缺省取首行输出 |

示例（探测 ffmpeg 与自定义 JDK）：

```json
{
  "tools": [
    {
      "id": "ffmpeg",
      "label": "ffmpeg",
      "commands": ["ffmpeg"],
      "version_command": ["{selected_executable}", "-version"],
      "version_regex": "ffmpeg version\\s+([^\\s]+)"
    },
    {
      "id": "java",
      "label": "Java",
      "commands": ["java"],
      "version_command": ["{selection_placeholder}"],
      "version_regex": "version \"?([\\w.+]+)\"?"
    }
  ]
}
```

> 上例 `java` 的 `version_command` 写法是故意演示错误占位符的情况：占位符不匹配时不会产生替换，请始终使用 `{selected_executable}`，例如 `["{selected_executable}", "-version"]`。

## checks 字段（自定义检查，常用于服务/端口/残留）

| 字段 | 必填 | 说明 |
|---|---|---|
| `id` | 是 | 稳定标识 |
| `label` | 否 | 文档显示名，缺省用 `id` |
| `command` | 是 | 命令数组，首元素为可执行文件，其余为参数 |
| `success_patterns` | 否 | 正则数组；全部命中输出才算通过；缺省时按退出码 0 判定 |

结果状态：`通过` / `未通过` / `待人工确认`（命令异常时）。

### 示例：Windows 服务与端口（PowerShell）

```json
{
  "checks": [
    {
      "id": "hindsight-port",
      "label": "Hindsight 残留端口 9077",
      "command": ["powershell", "-NoProfile", "-Command",
        "if (Get-NetTCPConnection -State Listen -LocalPort 9077 -ErrorAction SilentlyContinue) { 'listening' } else { 'free' }"],
      "success_patterns": ["free"]
    },
    {
      "id": "postgres-service",
      "label": "PostgreSQL 服务",
      "command": ["sc.exe", "query", "postgresql-x64-16"],
      "success_patterns": ["RUNNING"]
    },
    {
      "id": "redis-port",
      "label": "Redis 端口 6379",
      "command": ["powershell", "-NoProfile", "-Command",
        "if (Get-NetTCPConnection -State Listen -LocalPort 6379 -ErrorAction SilentlyContinue) { 'listening' } else { 'free' }"],
      "success_patterns": ["listening"]
    }
  ]
}
```

### 示例：macOS / Linux 服务（供跨平台参考）

```json
{
  "checks": [
    {
      "id": "docker-service",
      "label": "Docker systemd 服务",
      "command": ["systemctl", "is-active", "docker"],
      "success_patterns": ["active"]
    }
  ]
}
```

### 示例：残留目录检查

```json
{
  "checks": [
    {
      "id": "hindsight-dir",
      "label": "~/.hindsight 残留目录",
      "command": ["powershell", "-NoProfile", "-Command",
        "if (Test-Path \"$env:USERPROFILE\\.hindsight\") { 'exists' } else { 'clean' }"],
      "success_patterns": ["clean"]
    }
  ]
}
```

## 编写注意

1. `command` 中的引号、反斜杠遵循 JSON 转义规则；PowerShell `-Command` 字符串里出现的 `$env:` 等照常书写。
2. 检查命令会被真实执行，**只写只读探测命令**，不要写入任何安装、删除或修改动作。
3. `success_patterns` 描述“期望的正常状态”（例如希望端口空闲则匹配 `free`）；这样“未通过”才代表出现了需要关注的问题并自动进待办。
4. 私密信息（key/token）不要写进探查文件；探查输出会被截断到 200 字符并做 `sk-` 脱敏，但请从源头避免。

