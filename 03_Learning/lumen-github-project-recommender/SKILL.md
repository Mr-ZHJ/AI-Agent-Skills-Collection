---
name: lumen-github-project-recommender
description: 定制化 GitHub 开源项目发现与推荐。给定任意主题（如 "LLM推理优化"、"红队工具"、"反诈短信治理"），通过 GitHub 官方 Search API 多路检索 + GitRank 今日飙升榜（真实 star 增速信号，默认开启、不消耗 API 配额）多源抓取相关项目，捕捉正在飙升爆发的新星，按四维透明评分（主题相关度/热度/活跃度/成熟度）排序，生成带推荐理由与行动建议的 TOP N 报告。Use when 用户想"找/推荐/调研某主题的 GitHub 开源项目"、"有没有好用的 XX 开源工具"、"帮我找 XX 领域的仓库"、"追踪 XX 主题的新项目"。支持匿名访问（配额受限自动降级）与可选 GITHUB_TOKEN 增强；零第三方依赖，脚本可无交互运行，兼容定时巡查。
name_cn: Lumen-github项目定制化推荐
description_cn: 选定主题，多源抓取 GitHub 相关开源项目（Search API 多路检索 + GitRank 飙升榜增速信号），按相关度、热度、活跃度、成熟度四维评分排序，生成带推荐理由的定制化推荐报告。
---

# Lumen-GitHub 项目定制化推荐

数据流：`用户主题 → 搜索词扩展 → find_repos.py 多路抓取+评分(JSON) → Agent 复核定制 → 推荐报告(落盘+展示)`

## Step 1 主题解析与搜索词扩展

把用户主题转成 **1-3 个核心搜索词**（GitHub 搜索多词为 AND 语义，词越多越严）：

- **第一个词必须是主题最核心词**——多词组合 0 命中时脚本将自动降级为仅保留它重试。
- **中文主题优先译为英文**（GitHub 英文生态为主；中文词仅作补充——README 中文内容可被搜索索引）。
- 模糊或复合主题（含多个不相关子方向）先向用户确认聚焦点，或拆成两次运行。

| 用户主题 | --topic 取值 | 说明 |
|---|---|---|
| "LLM推理优化" | `"llm, inference"` | 2 词足够，第 3 词易导致 0 命中 |
| "反诈短信治理" | `"anti-fraud, sms"` | 中文译英文核心词 |
| "红队工具" | `"red team, security"` | 复合概念取主干词 |
| "找几个新出的 Agent 框架" | `"agent, framework"` + `--preset fresh` | "新出"映射 fresh 预设 |

用户偏好到参数的映射：求新→`--preset fresh`；求稳/生产可用→`--preset stable`；默认→balanced；指定语言→`--lang python`；只要近期活跃→`--pushed-within 90`。

## Step 2 运行脚本

```bash
python <skill_dir>/scripts/find_repos.py --topic "llm, inference" --top 10 --out <工作目录>/reports/result.json
```

| 参数 | 默认 | 说明 |
|---|---|---|
| `--topic` | 必填 | 逗号分隔 1-3 个核心词 |
| `--top` | 10 | 最终推荐数量 |
| `--limit` | 30 | 每路抓取候选数（上限 100） |
| `--preset` | balanced | balanced / fresh / stable 三档权重 |
| `--lang` | 无 | 主语言过滤，如 python |
| `--sources` | gh,gitrank | 检索源组合（逗号分隔）：**gh**=GitHub API 多路检索 / **gitrank**=GitRank 今日飙升榜（增速信号，默认开启，不消耗 API 配额）/ **gstar**=git-star-ranking 仓库总 star 榜（默认关闭；该站无主题检索，靠描述关键词过滤，建议配 `--lang` 使用） |
| `--min-stars` | 0 | 最低 star 数 |
| `--pushed-within` | 0 | 仅保留最近 N 天有推送的项目 |
| `--keep-archived` | 关 | 默认剔除已归档项目 |
| `--out` | stdout | JSON 落盘路径（utf-8 无 BOM） |
| `--token` | 环境变量 | GitHub Token，缺省读 `GITHUB_TOKEN` |

- stdout 输出纯净 JSON，进度日志走 stderr；进度日志可忽略，以 stdout JSON 为准。
- 默认源组合 gh+gitrank：GitHub API 匿名 3 路检索（最佳匹配/经典高星/近期活跃，有 Token 时自动增加第 4 路 topic 精确检索）+ GitRank 今日飙升榜（100 个监测项目按真实 star 增速排名，捕捉 API 搜索覆盖不到的"正在爆发"新星；与 API 条目按 full_name 去重，同仓库多路命中时相关度加成）。
- Token 仅需 public repo 只读权限，无需任何写权限。
- 各检索源定位、实测数据与 HTML 解析锚点见 [references/sources.md](references/sources.md)。

## Step 3 结果复核与定制化加工

解析 JSON 后**必须**：

1. **如实转达 `meta.warnings` 与 `meta.degraded`**——降词重试、限流降级都要向用户说明，不得隐瞒结果完整性受限。
2. **相关度复核**：`description` 与主题明显不符的评分假阳性项目，报告中标注"弱相关"并后置或剔除。
3. **增速信号突出**：带 `gitrank_gain`（GitRank 今日净增 star）的条目是"正在爆发"的强信号，报告中可标注"🚀 今日 +N"；`matched_routes` 含 gitrank 说明同时被飙升榜与 GitHub 搜索命中，值得显著提示。
4. **定制联结点**：结合用户背景（长期记忆中的职业/学习方向）为每个推荐项目标注"与你场景的联结点"；无相关背景时省略此栏。
5. **数字纪律**：stars、分数、天数、gitrank_gain 必须引用 JSON 原值，禁止估算或四舍五入失真。
6. **措辞规范**：引用项目描述数据涉及地区表述时，按"中国台湾/中国香港/中国澳门"规范转写。
7. **热度与成绩甄别**：star 异常偏高（新仓库数十万星）而 fork / issue 规模不匹配时标注「star 存疑」；项目自报基准分数一律标 `self_reported`。README 深挖抓取与甄别细节见 [references/readme-deep-dive.md](references/readme-deep-dive.md)。

## Step 4 生成推荐报告

报告结构（Markdown）：

```markdown
# GitHub 项目推荐：<主题>
> 检索策略：<关键词> | 预设：<preset> | 候选池 <candidates> 个 | <正常/降级说明>

## TOP <N> 推荐
### 1. [owner/repo](url)  ⭐ <stars> | <language> | <license>
<一句人话简介>
- **评分 <score>**：相关度 x + 热度 x + 活跃度 x（<N> 天前有推送 / GitRank 源：今日 +<gain>）+ 成熟度 x
- **推荐理由**：<基于评分分解与项目特点的 1-2 句说明>
- **与你场景的联结点**：<结合用户背景>
- **行动建议**：<clone / 深读 README / 学习路径 / 评估引入>

## 附：检索统计
配额消耗 <requests_used> 次 | 剩余额度 <rate_limit_remaining> | 生成时间 <generated_at>
```

- **双落盘**：报告存 `<工作目录>/reports/github推荐_<主题slug>_<YYYYMMDD_HHMM>.md`，脚本原始 JSON 存同名 `.json`，便于跨会话复用与增量对比。
- 报告全文在对话中同步展示；结尾提供跟进选项（深挖某项目 / 换词重找 / 调整预设）。

## 异常处理速查

| 情形 | 处理 |
|---|---|
| 退出码 2（配额耗尽无结果） | 告知用户匿名配额约 60 分钟恢复；建议配置 `GITHUB_TOKEN`（见 references/github-api.md）或稍后再试。**本机有代理时优先换 IP 重跑**：匿名配额按出口 IP 计，设 `HTTP_PROXY`/`HTTPS_PROXY` 走本地代理即获一份新配额，可完整重跑三路检索（见 references/quota-exhausted-fallback.md「代理重跑完整检索」）。无代理再降级：`--sources gitrank` 单跑 GitRank 增速榜（不消耗 API 配额，榜单靠关键词过滤仍可出结果）；用户需要更全时再走仓库页面直抓核实路径（见 references/quota-exhausted-fallback.md） |
| `degraded=true` | 如实说明部分路线未完成、结果完整性受限；可提示用户挂代理后**重检降级主题**——只重跑当时降级的主题并与旧报告对比增量（见 references/quota-exhausted-fallback.md「重检历史降级报告」） |
| 全部 0 命中 | 换更泛的词（减少词数或换上位词）重跑一次 |
| 弱相关结果偏多 | 换更精确的词组合重跑 |

## 定时巡查复用

脚本可无交互运行，配合 scheduler 技能实现周期巡查（如每周自动找某主题新项目）：

1. 定时任务执行 `python <skill_dir>/scripts/find_repos.py --topic "..." --out <路径>/weekly-<主题>.json`
2. 新 JSON 与历史 JSON 对比（字段已兼容历史数据重算），生成增量推荐（新上榜 / 排名变化 / 星级增长）
3. 巡查发现重大项目变化时在报告中突出提示

## References 按需加载

- **评分规则或调权**：用户问"为什么它排第一"、需要解释或调整评分模型时 → 读 [references/scoring.md](references/scoring.md)
- **配额/Token/语法细节**：配额排查、Token 配置、qualifier 语法、限流原理时 → 读 [references/github-api.md](references/github-api.md)
- **配额耗尽降级路径**：API 配额耗尽且用户不想等恢复时 → 读 [references/quota-exhausted-fallback.md](references/quota-exhausted-fallback.md)（代理换 IP 重跑优先 / gitrank 单源 / 仓库页面直抓核实：代理通道、稳定解析点、PowerShell 坑 / 重检历史降级报告）
- **检索源清单/新增源**：想了解或调整 gh / gitrank / gstar 各源定位、实测数据、HTML 解析锚点时 → 读 [references/sources.md](references/sources.md)
- **README 深挖与热度甄别**：复核阶段要抓候选仓库 README 核实细节，或对 star 数 / 自报基准成绩存疑时 → 读 [references/readme-deep-dive.md](references/readme-deep-dive.md)（raw 代理抓取 / 上下文纪律 / 防刷星 / self_reported / 基准时效 / PowerShell 编码坑）

## 跨 agent 适配性（2026-12-02 重构评估）

| 层 | 依赖 | 跨 agent 可用性 |
|---|---|---|
| 方法论（搜索词扩展/四维评分/降级链路） | 无 | 任何 LLM agent 通用 |
| scripts/find_repos.py | Python 3 标准库 + GitHub 公开 API（可选 GITHUB_TOKEN 环境变量）+ GitRank 公开榜 | 跨平台零安装直接跑 |
| 报告落盘 | 路径以参数传入 | 通用 |

结论：约 98% 跨 agent 可用——配额受限自动降级逻辑内置，无平台绑定。
其余平台：脚本可直接被 Claude Code / Codex / Pi / OpenClaw 等 agent 以命令行方式调用，不依赖任何平台工具。
