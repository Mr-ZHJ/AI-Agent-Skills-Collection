# ExtraChecks（外置扩展探查清单）

机器特有的检查项不进脚本。需要自定义事件、清理候选或热点扫描根时，编写 JSON 清单并用 `-ExtraChecks` 传入。

## 使用方式

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File <skill>\scripts\collect.ps1 `
  -ExtraChecks .\my-checks.json -OutFile "$env:TEMP\hc.json"
```

- 事件（`events`）：并入 C 节事件采集（近 7 天明细 + 近 30 天计数）与 J 节观察项；判定按清单给的 `verdict` 分档。key 自动加 `x-` 前缀防冲突。
- 清理候选（`cleanCandidates`）：并入 H 节，来源列标 `ExtraChecks`。
- 扫描根（`scanRoots`）：追加编程环境磁盘热点的扫描根（与 `-ScanRoots` 合并去重）。
- 文件建议保存为 UTF-8（带不带 BOM 均可，脚本自动剥离）。**只描述「要查什么」，不要写任何执行动作**——本技能全程只读。

## 顶层字段

```json
{
  "events": [ ... ],
  "cleanCandidates": [ ... ],
  "scanRoots": [ ... ]
}
```

三个字段均可选；至少提供一个。

## events 字段（自定义事件）

| 字段 | 必填 | 说明 |
|---|---|---|
| `key` | 建议 | 稳定标识（报告与 observe.json 状态累计用） |
| `log` | 否 | 事件日志名，缺省 `System` |
| `id` | 是 | 事件 ID |
| `provider` | 建议 | ProviderName；强烈建议提供（同 Id 不同来源含义不同） |
| `label` | 否 | 显示名 |
| `verdict` | 否 | `fault` / `observation`（默认）/ `noise` |

示例：

```json
{
  "events": [
    {
      "key": "my-app-crash",
      "log": "Application",
      "id": 1000,
      "provider": "Windows Error Reporting",
      "label": "我的应用崩溃",
      "verdict": "observation"
    },
    {
      "key": "raid-degraded",
      "log": "System",
      "id": 31,
      "provider": "iaStorAC",
      "label": "RAID 降级告警",
      "verdict": "fault"
    }
  ]
}
```

## cleanCandidates 字段（自定义清理候选）

| 字段 | 必填 | 说明 |
|---|---|---|
| `path` | 是 | 目录/文件绝对路径 |
| `tier` | 是 | `safe`（可安全删除）/ `confirm`（需确认） |
| `reason` | 建议 | 判定依据（显示在报告里，供用户决策） |

示例（厂商 PE 目录这类危险项，永远标 `confirm` 并在 reason 写清前置条件）：

```json
{
  "cleanCandidates": [
    {
      "path": "<盘符>:\\<应用>\\Cache",
      "tier": "safe",
      "reason": "应用下载缓存，可在应用设置里一键清理"
    },
    {
      "path": "<系统盘>\\Aomei",
      "tier": "confirm",
      "reason": "厂商 PE 镜像；删除前必须先用 bcdedit 移除对应 BCD 启动条目"
    }
  ]
}
```

## scanRoots 字段（追加热点扫描根）

```json
{
  "scanRoots": ["<数据盘>\\code", "<盘符>\\projects"]
}
```

扫描该根目录下（深度 4）的 `node_modules` / `.venv` / `target` / `build` / `.gradle` / `.cargo` / `dist`，取体积 Top10。深层/全盘遍历受 5 分钟全局时间预算限制，超时截断的结果是下限。

## 编写注意

1. `verdict` 与 `tier` 只接受枚举值，其它值会被归为默认档（observation / confirm）——宁可保守。
2. 提供自定义事件的 Provider 出现拼写不符时，脚本会输出「同 Id 另有 N 条其它来源事件」的 note；此时先改对 Provider，不要下结论。
3. 路径遵循 JSON 转义（`\\`）。
4. 私密信息不要写进清单；候选执行前必须逐项人工确认（技能纪律第 2 条）。
