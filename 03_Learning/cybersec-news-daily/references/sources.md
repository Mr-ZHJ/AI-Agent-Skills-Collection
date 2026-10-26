# 数据源清单与扩展指南（sources.md）

> 本文覆盖内置源清单、各源特点与可用性现实、添加自定义源的方法。

## 目录

1. 内置源清单
2. 默认未启用的源与被排除的源（含原因）
3. 添加自定义源
4. 运维提示

## 1. 内置源清单（默认 6 源 + 可选 2 源）

| id | 名称 | 语言 | 权重 | 特点 |
|---|---|---|---|
| anquanke | 安全客 | 中文 | 0.55 | 360 旗下，新闻+漏洞+事件响应 |
| xz | 先知社区 | 中文 | 0.40 | 阿里技术社区，攻防技术向深文（产文低频） |
| nsfocus | 绿盟博客 | 中文 | 0.45 | 大厂威胁分析与事件复盘 |
| sans | SANS ISC | 英文 | 0.50 | 互联网风暴中心日记，每日技术简报 |
| darkreading | DarkReading | 英文 | 0.50 | 老牌英文安全媒体 |
| hnrss | HackerNews-Security | 英文 | 0.60 | HN 安全讨论流（hnrss.org 过滤 security），天然社区热度 |
| cisa（可选） | CISA Advisories | 英文 | 0.70 | 美官方安全公告，权威；单次约 5.7MB 拉取较慢，默认不启用，`--sources ...,cisa` 开启 |
| freebuf（可选） | FreeBuf | 中文 | 0.55 | 国内最大安全媒体，资讯快、覆盖广；**2026-10 起 RSS 被阿里云 WAF 拦截**（返回 HTML 挑战页而非 XML），已默认关闭，恢复后把 `SOURCES` 中该项末位改回 `True` 即可 |

## 2. 被排除的源（2026-10 实测，国内网络不可达或已停服）

| 源 | 状态 | 说明 |
|---|---|---|
| The Hacker News (feedburner) | 超时 | feedburner 域名被墙 |
| BleepingComputer / SecurityWeek / The Record | 403 | Cloudflare 反爬，脚本 UA 被拒 |
| Seebug / NOSEC / SecWiki / 微步 ThreatBook | 404 / DNS 失败 | RSS 端点已下线 |
| 360 CERT | 超时 | 端点不稳定 |
| 腾讯玄武实验室 | 返回 HTML | 站点无 RSS 输出 |

注意：源可用性随时间变化。若某默认源持续失败，建议改为默认关闭或换源，重跑验证；`meta.sources_failed` 会记录本次失败的源。

## 3. 添加自定义源

编辑 `scripts/fetch_news.py` 顶部 `SOURCES` 列表，追加一行元组：

```python
("myid", "显示名", "https://example.com/feed", "cn", 0.5, True)
#       (id,  名称,      RSS/Atom URL,        语言, 权重, 默认启用)
```

要求与验证：

1. **必须是标准 RSS 2.0 / Atom / RDF 输出**（HTML 页面无法解析）。
2. 添加后先真跑验证：`python fetch_news.py --sources myid --top 5`，确认条目数 > 0、标题/日期正常。
3. 权重参考：官方/权威机构 0.6-0.7，主流媒体 0.5，技术社区 0.35-0.45。
4. 更新本文件的源清单表格，保持文档与代码同步。

## 4. 运维提示

- **代理环境**：全局代理模式可能影响国内源直连（或反之）。脚本不加代理参数，遵循系统环境配置；运行异常时先排查代理。
- **请求频率**：单次任务每源仅 1 个请求（失败重试 +1），远低于各源容忍度，可安全每日定时。
- **HN Points 数据**：hnrss 摘要自带 `Points: N` 字段，未来若要把 HN 讨论热作为第五维评分，可从 summary 正则提取（当前以 source_w 0.6 体现源权重，未单独建模热度）。
- **源内容差异**：先知/玄武类技术社区是"深文"（分析报告），媒体类是"快讯"（新闻）。用户要"热点新闻"时以媒体源为主；要"技术深度"时可 `--sources xz,nsfocus` 单独取技术源。

