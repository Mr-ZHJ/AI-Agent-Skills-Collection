---
name: lumen-arxiv-personal-digest
description: arXiv 文章私人定制推荐。给定任意研究主题（如 "LLM推理优化"、"红队攻防"、"RAG 检索增强"），通过 arXiv 官方 API 多路抓取相关论文（相关度/最新提交/最近更新），叠加 Hacker News 社区热度信号（HN 热议论文自动回捞入池），按三维透明评分（相关度/新鲜度/HN 热度）排序，生成带推荐理由、摘要提炼与阅读优先级的定制化推荐报告。Use when 用户想"找/推荐/追踪某主题的 arXiv 论文"、"最近有什么 XX 方向的新论文"、"帮我调研 XX 领域的研究进展"、"跟踪 XX 主题的热点论文"。零第三方依赖，无需 API Key，脚本可无交互运行，兼容每日订阅。
name_cn: Lumen-arxiv文章私人定制
description_cn: 选定感兴趣的主题，自动抓取 arXiv 相关论文并叠加 Hacker News 社区热度信号，按相关度、新鲜度、热度三维评分排序，生成带推荐理由的定制化论文推荐报告。
---

# Lumen-arXiv 文章私人定制

数据流：`用户主题 → 搜索词扩展+分类建议 → fetch_papers.py 多路抓取+HN热度+评分(JSON) → Agent 复核定制 → 推荐报告(落盘+展示)`

## Step 1 主题解析与搜索词扩展

把用户主题转成 **1-3 个核心搜索词**（arXiv 多词为 AND 语义，词越多越严；多词 0 命中时脚本自动降词，优先保留英文词）：

- **中文主题必须译为英文核心词**（arXiv 英文生态；中文词检索覆盖极弱）。
- 术语用 arXiv 通用写法，如 "红队攻防" → `"red team, llm security"`。
- **分类自动建议 + 用户确认**：从下表给出建议分类让用户确认后传 `--cat`；用户未确认时不传（全库检索）：

| 主题信号 | 建议 --cat |
|---|---|
| LLM / NLP / 对话 / 提示工程 | cs.CL |
| 安全 / 密码学 / 红队 / 漏洞 | cs.CR |
| 机器学习 / 深度学习通用 | cs.LG |
| 计算机视觉 / 图像生成 | cs.CV |
| Agent / 多智能体 | cs.AI |
| 信息检索 / RAG | cs.IR |
| 推理系统 / 性能 / 调度 | cs.DC |

用户偏好到参数映射：追最新动态→`--preset fresh`；找经典/有影响力的→`--preset classic`（建议配 `--hn-window 730`）；默认→balanced；只要近期→`--days 30`；不限时间→`--days 0`。

## Step 2 运行脚本

```bash
python <skill_dir>/scripts/fetch_papers.py --topic "llm, inference" --cat cs.CL --top 10 --out <工作目录>/reports/result.json
```

| 参数 | 默认 | 说明 |
|---|---|---|
| `--topic` | 必填 | 逗号分隔 1-3 个核心词 |
| `--cat` | 无 | arXiv 分类过滤，如 cs.CL |
| `--days` | 90 | 时间窗：仅保留最近 N 天提交的论文，0=不限 |
| `--limit` | 25 | 每路抓取数量 |
| `--top` | 10 | 最终推荐数量 |
| `--preset` | balanced | balanced / fresh / classic 三档权重 |
| `--no-hn` | 关 | 关闭 HN 热度路线（默认开启） |
| `--hn-window` | 180 | HN 检索回看天数；classic 场景建议 730 |
| `--out` | stdout | JSON 落盘路径（utf-8 无 BOM） |

- 检索路线：arXiv 官方 API 3 路（相关度排序 / 最新提交 / 最近更新）+ HN 热度路（Algolia 检索近 N 天 story 中指向 arXiv 的讨论）+ HN 独有热点论文 id_list 回捞。
- arXiv 官方礼貌要求 3 秒请求间隔，脚本自动控制；单次任务约 4-5 个 arXiv 请求，耗时 15-20 秒，无需 API Key、无配额限制。
- stdout 输出纯净 JSON，进度日志走 stderr，以 stdout JSON 为准。

## Step 3 结果复核与定制化加工

解析 JSON 后**必须**：

1. **如实转达 `meta.warnings` 与 `meta.degraded`**——降词重试（标注了降到的词）、HN 失败（"本次无热度信号"）都要向用户说明。
2. **相关度复核**：`score_breakdown.relevance.raw` 偏低（<0.3）且摘要与主题不符的，报告中标注"弱相关"并后置或剔除。
3. **HN 热点突出**：`hn` 非空的项目要显示 HN 讨论数与讨论链接（社区已验证的信号）。
4. **摘要提炼**：`summary` 是论文原文摘要（英文），为用户提炼 2-3 句中文要点，禁止整段直译。
5. **定制联结点**：结合用户背景（长期记忆中的职业/学习方向）标注"与你场景的联结点"；无相关背景时省略。
6. **数字纪律**：分数、天数、HN 讨论数必须引用 JSON 原值。

## Step 4 生成推荐报告

报告结构（Markdown）：

```markdown
# arXiv 论文推荐：<主题>
> 检索策略：<关键词> | 分类：<cat> | 时间窗 <days> 天 | 预设：<preset> | 候选 <candidates> 篇 | <正常/降级说明>

## TOP <N> 推荐
### 1. [论文标题](abs链接) `arxiv_id` 🔥HN:<points>分/<comments>评
作者：<前3位 et al.> | 发表：<日期>（<N>天前）| 分类：<categories> | <comment 页数信息>
**中文摘要要点**：<2-3 句提炼>
- **评分 <score>**：相关度 x + 新鲜度 x + HN 热度 x
- **推荐理由**：<基于评分分解与论文价值的 1-2 句>
- **与你场景的联结点**：<结合用户背景>
- **行动建议**：精读 PDF(<pdf链接>) / 关注作者后续 / 仅摘要速览

## 附：检索统计
arXiv 请求 <arxiv_requests> 次 | HN 请求 <hn_requests> 次 | HN 命中 <hn_matched> + 回捞 <hn_boost_added> | 生成时间 <generated_at>
```

- **双落盘**：报告存 `<工作目录>/reports/arxiv推荐_<主题slug>_<YYYYMMDD_HHMM>.md`，脚本原始 JSON 存同名 `.json`。
- 报告全文在对话中同步展示；结尾提供跟进选项（深读某篇 / 配合 PDF 解析技能精读 / 换词重找 / 调整时间窗）。

## 异常处理速查

| 情形 | 处理 |
|---|---|
| 退出码 1 + 0 候选 | 说明全部路线 0 命中（含降词重试）；换更泛/更准的英文词重跑一次 |
| 降词重试告警 | 报告中说明实际生效的检索词（优先英文词），并提示用户确认是否需要换词 |
| HN 失败告警 | 说明本次无热度信号、不影响 arXiv 主结果 |
| 弱相关结果偏多 | 换更精确术语（如 "red team, llm security" 而非泛词）或加 `--cat` 收窄 |
| 候选被时间窗大量过滤 | `meta.candidates` 与 `scored` 差距大时，提示用户可 `--days` 放宽或 `--limit` 加大 |

## 每日订阅复用

arXiv 每日更新，天然适合订阅场景。脚本无交互可运行，配合 scheduler 技能：

1. 定时任务执行 `python <skill_dir>/scripts/fetch_papers.py --topic "..." --days 1 --top 10 --out <路径>/daily-<主题>.json`（`--days 1` 即"当日新论文"）
2. 新 JSON 与历史 JSON 对比生成增量摘要（新上榜 / 热度变化）
3. 每日报告可叠加当日 HN 高热论文（`--preset fresh`）

## References 按需加载

- **评分规则或调权**：用户问"为什么排第一"、需解释或调整评分时 → 读 [references/scoring.md](references/scoring.md)
- **检索语法/API 细节**：构造高级查询、HN 匹配规则、礼貌速率说明时 → 读 [references/arxiv-api.md](references/arxiv-api.md)

## 跨 agent 适配性（2026-12-02 重构评估）

| 层 | 依赖 | 跨 agent 可用性 |
|---|---|---|
| 方法论（主题扩展/三维评分/复核定制） | 无 | 任何 LLM agent 通用 |
| scripts/fetch_papers.py | Python 3 标准库（urllib/xml）+ arXiv/HN 公开 API | 跨平台零安装直接跑 |
| 报告落盘 | 路径以参数传入 | 通用 |

结论：约 98% 跨 agent 可用——纯 HTTP API 调用与本地文件输出，无平台绑定。
其余平台：脚本可直接被 Claude Code / Codex / Pi / OpenClaw 等 agent 以命令行方式调用，不依赖任何平台工具。
