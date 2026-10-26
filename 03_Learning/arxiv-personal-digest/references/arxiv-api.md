# arXiv 与 HN API 参考（arxiv-api.md）

> 本文覆盖 arXiv 官方 API 检索语法、HN Algolia 匹配规则、礼貌速率与已知特性。

## 目录

1. arXiv API 端点与参数
2. search_query 语法速查
3. Atom 响应字段
4. HN Algolia API
5. 礼貌速率与错误处理
6. 已知特性

## 1. arXiv API 端点与参数

- 端点：`https://export.arxiv.org/api/query`（无需认证、无配额，仅礼貌速率要求）
- 常用参数：

| 参数 | 说明 |
|---|---|
| `search_query` | 检索表达式（见下节） |
| `id_list` | 逗号分隔的 arXiv id 批量查询（与 search_query 互斥） |
| `start` / `max_results` | 分页与每页数量 |
| `sortBy` | `relevance` / `submittedDate` / `lastUpdatedDate` |
| `sortOrder` | `ascending` / `descending` |

## 2. search_query 语法速查

| 前缀 | 含义 |
|---|---|
| `all:` | 全字段（标题+摘要+作者+分类等） |
| `ti:` | 标题 |
| `abs:` | 摘要 |
| `cat:` | 分类，如 `cat:cs.CL` |
| `au:` | 作者 |

- 组合：`AND` / `OR` / `ANDNOT`（大写，如 `all:"llm inference" AND cat:cs.CL`）。
- **多词短语用双引号**：`all:"speculative decoding"`；不带引号的多词为松散匹配。
- URL 编码由脚本自动处理（含 %2C 逗号、%22 引号）。
- 多词 AND 组合过严导致 0 命中时，脚本自动降词（优先英文词）重试一次。

## 3. Atom 响应字段

每篇 `entry`：`title`、`summary`（英文原摘要）、`author/name`、`published`、`updated`、`id`（abs 链接，含版本号）、`category[@term]`（第一个为主分类）、`arxiv:comment`（页数/会议信息）、`link`（PDF 链接）。脚本已统一解析为扁平 JSON 字段并剥离版本号得到基础 id。

## 4. HN Algolia API

- 端点：`https://hn.algolia.com/api/v1/search_by_date?query=<词>&tags=story&numericFilters=created_at_i><unix秒>&hitsPerPage=50`
- 免费、无需认证。`query` 为全词 AND 语义（脚本只取前 2 个主题词降低 0 命中风险）。
- **arXiv 匹配规则**：从 story 的 `url` 字段提取 `arxiv.org/(abs|pdf|html)/<id>`，剥离版本号后作为论文基础 id；**非 arXiv 链接（GitHub/博客等）一律不进热度池**——此处曾有 bug（任意 URL 被当作 id），已修复并实测。
- HN 命中记录：`points`、`num_comments`、story 链接（`news.ycombinator.com/item?id=<objectID>`）、story 标题。

## 5. 礼貌速率与错误处理

- **arXiv 官方要求请求间隔 ≥3 秒**，脚本通过全局时间戳自动控制，单次任务 4-5 请求约 15-20 秒。HN Algolia 无此限制。
- 网络错误/HTTP 错误：重试一次（间隔 2 秒）；失败路线跳过并记入 `meta.warnings`。
- XML 解析失败：该路跳过（记 warning），不影响其他路。
- 退出码：0=成功（含降级）；1=0 候选或参数错误。

## 6. 已知特性

- **中文检索极弱**：arXiv 以英文为主，中文词基本 0 命中。中文主题必须译英文；脚本降词机制也会优先保留英文词兜底。
- **时间窗过滤的权衡**：时间窗（`--days`）在拉回后执行而非写入查询，`relevance` 路可能拉回较多超窗老论文被剔除（`meta.candidates` 与 `scored` 之差即剔除量）；候选不足时加大 `--limit` 或放宽 `--days`。
- **新论文与 HN 时间差**：刚发布的论文通常还没上 HN（HN 讨论 180 天窗与 90 天新论文重叠有限），热度信号对 classic/长窗场景更有价值；追最新用 fresh 预设即可。
- **`--out` 落盘为 utf-8 无 BOM**：程序可直接 `json.loads`；若外部工具改写过（带 BOM），读取方需先剥 BOM。
- **id 版本号**：arXiv id 含版本（v1/v2），脚本统一剥离后作为唯一键去重；PDF 链接保留原始版本形态。

