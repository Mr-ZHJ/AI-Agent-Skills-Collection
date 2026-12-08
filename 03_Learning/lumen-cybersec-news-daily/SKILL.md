---
name: lumen-cybersec-news-daily
description: 网络安全热点每日推送。聚合 6 个中英文安全资讯源（安全客/先知社区/绿盟博客/SANS ISC/DarkReading/Hacker News），可选 FreeBuf/CISA 官方公告，跨源同题聚类去重，按四维透明评分（热点词+新鲜度+多源覆盖+源权威度）精选 TOP 10 条生成每日安全早报；每源配额保多样性，单源失败自动降级。Use when 用户想"每日/定时推送网络安全新闻"、"今天有什么安全热点"、"安全资讯早报"、"安全新闻汇总"、"帮我订阅安全资讯"。零第三方依赖、无需 API Key、脚本无交互可定时。支持语言过滤（cn/en）、热点词加权（hotspot）、每源配额与保底机制。
name_cn: Lumen-网络安全热点每日推送
description_cn: 每日聚合 6 个中英文安全资讯源（可加 FreeBuf/CISA 可选源），聚类去重后按热点词、新鲜度、多源覆盖、源可信度四维评分精选 TOP 10 条，生成网络安全每日早报。
---

# Lumen-网络安全热点每日推送

数据流：`定时触发(或按需) → fetch_news.py 多源聚合+聚类去重+评分(JSON) → Agent 复核提炼 → 安全早报(落盘+展示)`

## Step 1 需求解析与参数映射

| 用户表达 | 参数 |
|---|---|
| "每日安全早报 / 今天的网络安全热点" | 默认：6 源、48h 窗、TOP10、brief 预设 |
| "追热点 / 重大事件优先" | `--preset hotspot`（热点词权重 45） |
| "只要中文 / 国内资讯" | `--lang cn`；英文同理 `--lang en` |
| "重点看 XX"（如反诈、勒索、运营商） | `--keywords "反诈, 基站"`（命中按严重词计分） |
| "只看最近一天" | `--hours 24`；候选不足时 `--hours 72` 放宽 |
| "换源 / 加 FreeBuf 或 CISA 官方公告" | `--sources freebuf,anquanke,cisa`（源清单见 references/sources.md） |

## Step 2 运行脚本

```bash
python <skill_dir>/scripts/fetch_news.py --out <工作目录>/reports/news-daily.json
```

| 参数 | 默认 | 说明 |
|---|---|---|
| `--hours` | 48 | 时间窗（条目发布时间在 N 小时内；不足时逐源保底入池） |
| `--top` | 10 | 最终推送条数 |
| `--preset` | brief | brief 要闻导向 / hotspot 热点导向 |
| `--lang` | all | all / cn / en |
| `--sources` | 6 默认源 | 逗号分隔源 id，可含可选源 freebuf / cisa |
| `--keywords` | 无 | 额外关注词（逗号分隔，命中按严重词计分） |
| `--quota` | 3 | 每源最多占 TOP 的条数（保多样性） |
| `--out` | stdout | JSON 落盘路径（utf-8 无 BOM） |

- 单次任务 6-7 个 HTTP 请求（单源超 15s 记失败重试一次），总耗时约 10-40 秒。
- stdout 输出纯净 JSON，进度日志走 stderr，以 stdout JSON 为准。

## Step 3 结果复核与定制化加工

解析 JSON 后**必须**：

1. **如实转达 `meta.warnings`**：源失败（常见为源站限流/WAF 拦截）、时间窗不足自动放宽（含 `floor_sources` 保底源）、配额回填（`quota_relaxed=true` 时多样性受限），都要在早报头部一句话说明。
2. **英文条目中文提炼**：`summary` 为原文摘要，为用户提炼 1-2 句中文要点，禁止整段直译；中文条目直接精炼。
3. **多源覆盖强调**：`covered_by` 含 2 个以上源的条目是"多源交叉验证"的大事件，报告显著标注。
4. **用户场景标注**：结合用户背景（反诈/运营商/攻防方向）为相关条目标注"与你相关"亮点，无相关背景时省略。
5. **数字纪律**：条数、小时数、评分必须引用 JSON 原值。

## Step 4 生成每日早报

```markdown
# 网络安全每日早报 <YYYY-MM-DD>
> 数据源：在线 X / 失败 Y（<失败源名>）| 时间窗 48h | 预设 <preset> | 聚合 <items> 条 → <clusters> 簇 → TOP <N>
> <降级/保底/回填说明，无则省略>

## 今日 TOP 10
### 1. [标题](link) 🔄多源:FreeBuf/安全客
来源：<source> | <N> 小时前 | 评分 <score>（热点词 x + 新鲜度 x + 覆盖 x + 源权重 x）
**要点**：<中文提炼 1-2 句>
**与你相关**：<结合用户背景，可选>

## 附：统计
生成时间 | 源状态明细 | 检索建议（候选不足时提示 --hours 72）
```

- **双落盘**：早报存 `<工作目录>/reports/安全早报_<YYYYMMDD>.md`，原始 JSON 存同名 `.json`，按日期沉淀可实现隔日对比。
- 报告全文在对话中同步展示；结尾提供跟进选项（深读某条 / 换预设重跑 / 调整源）。

## 异常处理速查

| 情形 | 处理 |
|---|---|
| 退出码 1 + 空结果 | 全部源失败（多为网络/代理问题）→ 检查代理后重试 |
| 某源失败 warning | 单源瞬时限流或 WAF 拦截，重试机制已内建；重跑即可恢复；FreeBuf 默认已关闭（WAF 拦截风险），需手动 `--sources freebuf` 启用 |
| `floor_sources` 非空 | 该源窗口内无新文，已取最近旧闻保底 → 属正常；要纯新文可 `--hours 72` 拉宽 |
| 结果不足 10 条 | 候选不足（常见于周末/节假日），如实呈现 + 建议 `--hours 72` 或加英文源 |
| `quota_relaxed=true` | 单源候选过多触发配额回填，来源多样性受限 → 建议加源或调 `--quota 2` |

## 每日定时推送

脚本无交互可运行，配合 scheduler 技能实现"每日推送"：

1. 建议定时：每个工作日早 08:30（源已更新、上班前可读）
2. 任务命令：`python <skill_dir>/scripts/fetch_news.py --out <固定路径>/reports/daily/news-<日期>.json`
3. 每日跑完后 Agent 自动生成早报 md 落盘并推送给用户；隔日 JSON 对比可发现热点延续/跟踪事件
4. 提示：定时任务用带日期的 `--out` 文件名便于沉淀；若网络环境有代理，注意代理全局模式对部分国内源访问的影响

## References 按需加载

- **评分/聚类/配额机制或调参** → 读 [references/scoring.md](references/scoring.md)
- **源清单/添加自定义源/源可用性现实（哪些被墙）** → 读 [references/sources.md](references/sources.md)

## 跨 agent 适配性（2026-12-02 重构评估）

| 层 | 依赖 | 跨 agent 可用性 |
|---|---|---|
| 方法论（多源聚合/聚类去重/四维评分/配额保底） | 无 | 任何 LLM agent 通用 |
| scripts/fetch_news.py | Python 3 标准库（difflib/email/xml）+ 公开资讯源 | 跨平台零安装直接跑 |
| 报告落盘 | 路径以参数传入 | 通用 |

结论：约 98% 跨 agent 可用——单文件零依赖，适合任何平台的定时任务。
其余平台：脚本可直接被 Claude Code / Codex / Pi / OpenClaw 等 agent 以命令行方式调用，不依赖任何平台工具。
