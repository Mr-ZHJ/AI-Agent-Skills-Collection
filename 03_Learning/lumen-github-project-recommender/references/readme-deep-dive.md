# 复核深挖：README 批量抓取与热度甄别

> 适用：Step 3 复核阶段需要抓取候选仓库 README 核实架构 / 机制细节（含"深挖某项目"跟进选项），或对 star 数、自报基准成绩存疑时。
> 与 [references/quota-exhausted-fallback.md](quota-exhausted-fallback.md) 的分工：那份讲配额耗尽后抓仓库 HTML 页面核实元数据（star / fork / 许可证）；本文讲正常复核阶段的 README 内容深挖与热度甄别。
> 实测时间：2026-11-30（单轮批量抓取 25 个仓库 README 全部成功）。

## 一、README 抓取通道

- webfetch 不走系统代理，直连 GitHub 域名常超时（同 quota-exhausted-fallback.md「抓取通道」）；抓 raw README 用 PowerShell `Invoke-WebRequest` 经本地代理最稳（端口按用户环境调整，Clash 默认为 7890）：

```powershell
$ProgressPreference='SilentlyContinue'
$r = Invoke-WebRequest -Uri 'https://raw.githubusercontent.com/<owner>/<repo>/<branch>/README.md' -Proxy 'http://127.0.0.1:7890' -UseBasicParsing -TimeoutSec 30
$r.Content | Out-File -LiteralPath '<临时目录>/<owner>__<repo>.md' -Encoding utf8
```

- 分支 / 文件名不确定时按 `main` → `master`、`README.md` → `readme.md` 依次尝试，任一命中即止；全失败再走仓库 HTML 页面路径（见 quota-exhausted-fallback.md）。
- `api.github.com/repos/...` 匿名访问易 403 限流（走代理也一样）；`raw.githubusercontent.com` 一般不受影响——抓内容优先走 raw，不依赖 API。
- 批量抓取产物放**临时目录**（如 `<工作目录>/.temp/`），属中间产物：最终交付只保留检索 JSON 与报告，报告引用仓库给 URL 不给本地路径，收尾清理临时目录。

## 二、批量深挖的上下文纪律

- README 动辄数万字符，禁止整篇通读撑爆上下文。先按文件大小排序，再两步定位：
  1. 标题速览：`Select-String -Pattern '^#{1,3} '` 列出章节结构；
  2. 按行号区间精读目标章节（如 `## Architecture`、`## Benchmark`、`## Safety`）。
- 每仓库只提炼与用户主题相关的 2-4 个机制点（架构模式、验证方式、基准口径、许可证陷阱），不复制大段原文。

## 三、热度与成绩甄别（防刷星 / 防营销）

- **防刷星**：新仓库 star 异常偏高（如数十万）而 fork / issue / 贡献者规模明显不匹配时，按刷星或统计口径异常处理——保留条目但标注「star 存疑」，不作为质量或选型结论（实例：2026-11-30 "mcp, security" 主题检索中出现 48 万 / 31 万星级新仓库，与项目实际规模严重不符）。
- **自报成绩降权**：项目自报的基准分数（XBOW / CVE-Bench 等）一律标 `self_reported`，未独立复现不转述为事实。
- **基准时效**：XBOW validation-benchmarks 官方 README 已声明该套件截至 2026 年中饱和（行业水平约 100%、底层漏洞已被训练进模型）；渗透 Agent 类项目自报的 XBOW 高分不再具区分度，复核时按过时营销话术降权，改看新一代基准或实测记录。
- **数字纪律不变**：stars / 分数 / 增速仍必须引用 JSON 或页面原值；「存疑」是标注，不是改数。

## 四、PowerShell 编码与转义坑

- PowerShell 5.1 的 `Get-Content` 默认按 ANSI 读**无 BOM** 的 UTF-8 文件，中文全变乱码；内容校验（行数、标题、表格列数一致性）改用 Python `open(p, encoding='utf-8')`。
- PowerShell 内联 Python 代码里的反引号会被 PowerShell 当转义符吃掉（如 `startswith('```')` 判代码围栏会失真）；复杂校验写成临时 .py 文件执行更稳。
