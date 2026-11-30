# 配额耗尽降级路径：仓库页面直抓核实

> 适用：`find_repos.py` 退出码 2（配额耗尽、零候选）且用户不想等约 60 分钟配额恢复。
> **第一优先降级（先试这个）**：`--sources gitrank` 单跑 GitRank 增速榜——它是 HTML 榜单源，**不消耗 GitHub API 配额**，API 限流时仍可正常出结果（榜单靠关键词过滤入池）；gitrank 路线本身失败或用户需要更全数据时，再走本文的「领域头部项目清单 × 仓库 HTML 页面直抓」路径。
> 解析点实测时间：2026-11-11（gitrank/gstar 源实测 2026-11-24，详见 sources.md）。GitHub 页面会改版，正则失效时按文末方法重新探测。
> **降级之前先试「代理重跑」**（见下节）：有本地代理时换出口 IP 即获一份新配额，可完整重跑 API 三路检索，无需降级。

## 代理重跑完整检索（有代理时优先于一切降级路径）

匿名配额按**出口 IP** 独立计算：本机直连配额耗尽后，本地代理（端口按用户环境调整，Clash 默认为 7890）的出口 IP 是一份全新配额。设代理环境变量后照常运行脚本，即可完整重跑三路检索，结果质量等同正常路径（2026-11-28 实测：三个此前降级主题经代理重跑全部零降级跑通）：

```powershell
# 先探代理侧剩余配额（rate_limit 端点不计入核心配额）
curl.exe -s -x http://127.0.0.1:7890 -m 15 https://api.github.com/rate_limit
# 设代理环境变量后照常跑脚本
$env:HTTP_PROXY='http://127.0.0.1:7890'; $env:HTTPS_PROXY='http://127.0.0.1:7890'
python <skill_dir>/scripts/find_repos.py --topic "..." --top 10 --out <路径>/result.json
```

**多主题配额预算**：匿名模式每主题消耗 3 次 API 请求（三路检索）。多主题必须**串行**跑，每跑完一个主题读输出中的 `rate_limit_remaining` 预算后续主题数（剩 6 ≈ 还能跑 2 个主题），将尽即停——勿并发或盲目续跑，避免再次触发限流降级。代理侧配额也耗尽时，再走下方降级路径。

**重检历史降级报告**（用户说"挂了代理，重新检索一遍"时）：

1. 先读旧报告/旧 JSON，找出当时 `meta.degraded=true` 或报告头"降级说明"标注的主题，**只重跑这些降级主题**，未降级的不必重跑；
2. 新结果与旧基线对比，报告明确标出"上次降级漏掉的增量"：新发现项目、star 变化（如某项目一个月 18.2k→23.6k）、上次未跑成的路线这次是否跑通；
3. 报告头声明本次零降级与配额消耗（如"9 次请求恰好用尽 remaining=0"）；旧 JSON 同目录留存，可直接 diff 复用。

## 何时走本路径

- 脚本 `meta.degraded=true`、`results=[]`、warnings 含"配额耗尽"
- 本机直连与代理出口 IP 的匿名配额可能**分别**耗尽，都要查（`rate_limit` 端点本身不计入核心配额）：
  `curl.exe -s -x http://127.0.0.1:7890 -m 15 https://api.github.com/rate_limit`
- 用户需求可由领域知名项目满足（超分、TTS、笔记等成熟领域的头部项目稳定存在）；要发现新秀项目时仍应等配额恢复后跑脚本做全库检索

## 抓取通道

国内直连 github.com 常超时，webfetch 工具同样可能失败。用 PowerShell 走本地代理最稳（端口按用户环境调整，Clash 默认为 7890）：

```powershell
# 必须写 curl.exe：PowerShell 5.1 中裸 curl 是 Invoke-WebRequest 的别名
$raw  = curl.exe -sL -x http://127.0.0.1:7890 -m 25 "https://github.com/<owner>/<repo>" 2>$null
$html = $raw -join "`n"   # 关键坑：curl.exe 输出是行数组，直接 -match 不填充 $Matches，必须先 join 成单字符串
```

## 稳定解析点（2026-11 页面结构）

旧选择子 `repo-stars-counter-star`、`itemprop="programmingLanguage"`、`<relative-time`、`datetime=` 均已从 HTML 消失（页面 React 化）。当前稳定点为页面内嵌 JSON 与 meta 标签：

| 字段 | 正则 |
|---|---|
| star 数 | `"stargazerCount":(\d+)` |
| fork 数 | `"forksCount":(\d+)` |
| 许可证 | `"license":\{"spdxId":"([^"]+)"` |
| 仓库描述 | `property="og:description" content="([^"]+)"` |
| 404 判定 | `<title>` 为 `Page not found · GitHub`，或 og:description 是首页通用文案（"GitHub is where people build software..."） |

```powershell
$star = if ($html -match '"stargazerCount":(\d+)') { [int]$Matches[1] } else { -1 }
$fork = if ($html -match '"forksCount":(\d+)') { [int]$Matches[1] } else { -1 }
$lic  = if ($html -match '"license":\{"spdxId":"([^"]+)"') { $Matches[1] } else { '未标注' }
$desc = if ($html -match 'property="og:description" content="([^"]+)"') { $Matches[1] } else { '' }
```

- 语言、最新提交时间当前 HTML 中拿不到（客户端渲染），报告如实标"未核实"，**禁止凭记忆填**
- 仓库 404 ≠ 项目死亡：用 online_search 确认项目现状（实例：K4YT3C/video2x 已 404，但 Video2X 6.4.0 仍活跃、主仓库迁移）
- 解析点失效时重探：抓一个已知仓库页面，用 `[regex]::Matches($html, '.{80}关键词.{200}')` 打印上下文找新结构

## 报告纪律

- star/fork/许可证只写页面真实抓取值，标注抓取日期
- 不套用脚本评分公式（缺完整评分输入），改为基于核实数据的定性分层推荐
- 报告须声明为降级路径、覆盖面窄于全库 API 检索；配额恢复后可重跑脚本补充
- 落盘 JSON（核实数据）+ 推荐 MD，格式与脚本路径产物对齐，便于跨会话对比
