# 检索源清单（gh / gitrank / gstar）

`find_repos.py --sources` 支持三个检索源，逗号分隔组合，默认 `gh,gitrank`。

## 源总览

| 源 id | 类型 | 定位 | API 配额消耗 | 默认 |
|---|---|---|---|---|
| **gh** | GitHub Search API 多路 | 主题相关检索主力：最佳匹配 / 经典高星 / 近期活跃（+Token 时 topic 精确路） | 每路 1 次请求（匿名 10 次/分钟） | 开 |
| **gitrank** | HTML 榜单（gitrank.cc） | **增速信号源**：今日飙升榜 100 个监测项目，捕捉 API 搜索覆盖不到的"正在爆发"新星 | **0**（页面直抓，与 API 配额无关） | 开 |
| **gstar** | HTML 榜单（git-star-ranking.com） | 语言经典总榜（Top 10k by stars）补充，无主题检索能力，靠描述关键词过滤 | **0** | 关 |

## gitrank：GitRank 今日飙升榜

- URL：`https://gitrank.cc/zh/hot/today/`（另有 /hot/week/、/hot/month/、/hot/year/ 与分类榜 /zh/{ai|skills|dev|tools|infra|media|learn|fun}/today/，当前只用 today）
- 数据特性：收录约 58,000 个监测项目中的每日飙升 Top 100，每 6 小时更新，主打"真实 Star 增速与工程健康度，反刷榜"（站点自述有反刷榜评分方法 /zh/methodology/）
- 榜单与主题无关，脚本按 `full_name + description` 命中任一关键词过滤后入池（实测 "ai, video" 命中 30/100）
- **产出字段**：full_name、description、language、stars、forks、`_gitrank_gain`（今日净增 star）
- **评分适配**：榜单条目无 pushed_at；活跃度用 gain 近似——`log10(gain+1)/log10(3000)`，日增 3000 star 记满活跃分；license/created_at 缺失使成熟度偏保守（仅 forks 份额），属已知设计
- **HTML 解析锚点**（2026-11 实测，Svelte SSR，服务端渲染可直接抓）：
  - 条目容器：`<article data-repo-card="true">…</article>`（100 个）
  - full_name：`aria-label="owner/repo"`
  - 描述：`line-clamp-2[^>]*>([^<]+)<` 段落
  - 语言：`background-color:#[0-9a-f]{3,8}"></span>([^<]+)</span>`（色点 span）
  - star：`fill-amber[^>]*>.*?</svg>\s*([^<]+?)</span>`（amber 星形 svg 后值，如 "74k"）
  - forks：star 匹配位置之后最近的 `</svg>\s*([^<]+?)</span>`
  - **gain 坑**：`+` 与数字被 Svelte 注释拆分为 `+<!-- -->2.7k`，正则须 `\+(?:<!--[^>]*>)?\s*([\d.]+k?)\s*</span>`——朴素 `>\+Nk</span>` 匹配不到（实测踩坑已修）
- meta 统计：`gitrank_matched`（榜单内命中关键词的条数）；结果条目带 `gitrank_gain` 字段

## gstar：git-star-ranking 仓库总榜

- URL：`https://git-star-ranking.com/repositories`（支持 `?language=python` 过滤，脚本在 `--lang` 时自动联动；首页 50 条/页）
- 数据特性：GitHub 仓库总 star 榜 Top 10k（非官方，数据来自 GitHub public API），另有用户榜/组织榜
- **局限（默认关闭的原因）**：无主题检索能力（站内搜索仅支持账号/仓库名），榜单是 build-your-own-x/awesome 一类万年总榜；与主题的相关性完全靠描述关键词过滤，50 条中通常仅命中个位数；定位是"某语言经典项目全景"的补充源，建议配合 `--lang` 与 stable 预设使用
- **评分适配**：无 pushed_at/gain → 活跃度 0；无 license/created → 成熟度仅靠 star 间接体现（forks 未知记 0）；相关度命中 + 热度是它进榜的主要依仗，balanced 下通常排在 gh/gitrank 条目之后
- **HTML 解析锚点**（2026-11 实测，Svelte SSR 表格）：
  - 表行：`<tr class="…">…</tr>`；full_name：`href="/owner/repo"`
  - 描述：`class="description[^"]*">([^<]+)<`
  - 语言：`class="language[^"]*">(.*?)</td>` 剥标签
  - **star 坑**：`</svg><!----> 564,954</td>`——svg 后有 `<!---->` 注释，须 `class="star[^"]*".*?</svg>(.*?)</td>` 捕获后 strip_tags 提数，朴素 `</svg>\s*([\d,]+)` 匹配不到（实测踩坑已修）

## 源间协同

- **去重**：三源条目按 full_name 在候选池合并；同仓库多路命中时 `_routes` 追加，相关度自动 +15% 加成（同 gh 多路规则）
- **互补价值实证**（2026-11-24 实测，topic "ai, video"）：heygen-com/hyperframes 被 gh 双路 + gitrank 同时命中（今日 +505 飙升）——正是 API 相关度/星数排序容易漏掉的"正在爆发"项目，三路信号使其进入 TOP3
- **配额耗尽场景**：gitrank/gstar 不消耗 API 配额；API 限流时 `--sources gitrank` 可单独出结果（首推降级路径，见 quota-exhausted-fallback.md）

## 新增源准入清单

1. 先 `curl` 实测：返回 HTML 且条目数 > 0；记录页面体积与更新频率
2. 写解析函数：定位唯一锚点（aria-label/特定 class/svg 特征），注意 Svelte `<!-- -->` 注释拆分文本的坑
3. 主题无关的榜单源必须做关键词过滤入池，避免污染候选池
4. 字段适配评分模型：缺 pushed_at 时需提供活跃度替代信号（如 gain），否则该源条目活跃度恒 0
5. 在本文件登记实测数据与锚点，便于后续会话复用
