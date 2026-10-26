# GitHub API 配额与语法参考（github-api.md）

> 本文覆盖配额规则、Token 配置、搜索 qualifier 语法、错误与退出码语义。

## 目录

1. 配额规则
2. Token 配置
3. 搜索语义与 qualifier 速查
4. 错误处理与退出码
5. 已知特性

## 1. 配额规则

| 模式 | 额度 | 说明 |
|---|---|---|
| 匿名 | 60 次/小时（Search API 独立计） | **按出口 IP 共享**——公司/代理网络下实际可用额度可能远低于 60，且逐分钟滚动恢复 |
| Token | 5000 次/小时 | 按账号计，稳定可靠 |

脚本行为：
- 正常一次推荐消耗 3 个请求（匿名 3 路）；多词 0 命中触发降词重试时最多翻倍至 6 个。
- 有 Token 时增加 topic 精确路，最多 4-8 个请求。
- 响应中的 `X-RateLimit-Remaining` 被记录到 `meta.rate_limit_remaining`，可判断余量。

## 2. Token 配置

两种方式任选：

1. 环境变量 `GITHUB_TOKEN`（推荐）：脚本自动读取，无需传参。
2. 命令行 `--token <值>`：仅适合一次性使用；注意避免 Token 进入历史命令或日志。

获取方式：GitHub → Settings → Developer settings → Personal access tokens (fine-grained) → 只勾选 **Public repositories (read-only)** 权限即可，本技能不需要任何写权限。Token 属敏感凭据，报告与日志中不得出现原文。

## 3. 搜索语义与 qualifier 速查

- **多词 = AND 语义**：`llm inference` 要求 README/描述/名字同时含两词；不支持 OR。词越多命中越严，主题词宁少勿多。
- 脚本三路固定策略：最佳匹配（无 sort）、经典高星（`sort=stars`）、近期活跃（`pushed:><180天前日期>` + `sort=stars`）；Token 模式追加 `topic:<slug>` 精确路。
- 常用 qualifier（构造高级查询时可参考）：

| qualifier | 示例 | 说明 |
|---|---|---|
| `language:` | `language:python` | 主语言过滤 |
| `pushed:>` | `pushed:>2026-04-25` | 最近推送日期下限 |
| `topic:` | `topic:llm` | 官方 topics 精确匹配（slug：小写+连字符） |
| `stars:>` | `stars:>1000` | 星级下限 |
| `created:>` | `created:>2026-01-01` | 创建日期下限（找新项目） |

## 4. 错误处理与退出码

| 现象 | 脚本行为 | Agent 应对 |
|---|---|---|
| HTTP 403 且剩余额度 0 | 停止后续路线，输出已获取部分（`degraded=true`），warnings 提示恢复时间 | 如实告知用户；建议配 Token 或约 60 分钟后重试 |
| HTTP 422 查询语法拒绝 | 剔除 qualifier 降级为裸词重试一次 | 检查主题词是否含特殊字符 |
| 多词组合 0 命中 | 自动降词：仅用第一个核心词重试一次，warnings 记录 | 报告中说明；必要时换词重跑 |
| 网络错误/5xx | 重试一次（间隔 2 秒） | 仍失败则如实报告 |
| 退出码 0 | 成功（含降级部分结果） | 正常生成报告 |
| 退出码 1 | 参数错误或 0 结果 | 换更泛的词重跑 |
| 退出码 2 | 配额耗尽且无任何结果 | 告知配额恢复时间，建议 Token |

## 5. 已知特性

- **搜索索引含 README 全文**：中文词也可命中中文 README 项目，但覆盖弱于英文；中文主题优先译英文。
- **结果稳定性**：Search API 返回有轻微随机性（分片），同一查询两次结果可能略有差异；多路合并与评分排序能收敛大部分抖动。
- **Influence of fork**：搜索结果默认排除纯 fork（GitHub 行为），无需处理。
- **匿名配额恢复**：按分钟滚动恢复（60/小时），非整点重置；`rate_limit_remaining` 为最近一次响应的余量。
- **`--out` 落盘为 utf-8 无 BOM**：后续程序 `json.loads` 可直接解析（若外部工具曾以 BOM 方式改写过该文件，读取方需先剥 BOM）。

