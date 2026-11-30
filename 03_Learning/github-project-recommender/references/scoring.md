# 评分模型详解（scoring.md）

> 本文回答"分数怎么来的、为什么这样排序、如何调整"。总分 = 四维加权分之和，满分 100。

## 目录

1. 四维权重预设表
2. 各维度计算公式
3. 排序与并列规则
4. 调整方法

## 1. 四维权重预设表

总分 = relevance + heat + activity + maturity（各维 = 归一化 raw × 权重）。

| 维度 | balanced（默认） | fresh（求新） | stable（求稳） | 归一化范围 |
|---|---|---|---|---|
| 主题相关度 relevance | 40 | 40 | 40 | 0-1 |
| 热度 heat | 25 | 15 | 20 | 0-1 |
| 活跃度 activity | 20 | 30 | 10 | 0-1 |
| 成熟度 maturity | 15 | 15 | 30 | 0-1 |

选择逻辑：fresh 适合"追踪新动向/新框架"；stable 适合"找生产可用/长期维护的项目"；balanced 兼顾。

## 2. 各维度计算公式

### relevance（相关度）

对每个搜索词（共 n 个）独立计分后求平均：

| 命中位置 | 得分 |
|---|---|
| 仓库名 name 包含该词 | 3 |
| 官方 topics 含该词（含子串，如 `llm` 命中 `llm-serving`） | 3 |
| 描述 description 包含该词 | 2 |
| 未命中（仅在 README 命中，GitHub 索引含 README） | 0 |

`raw = Σ词分 / (3n)`，上限 1.0。
**多路命中加成**：同一仓库被 ≥2 条检索路线命中，说明是强相关信号，raw × 1.15（上限仍 1.0）。

> 注意：GitHub 搜索索引包含 README 全文，所以 name/topics/description 未命中的词可能是 README 命中——这正是相关度分能区分"名字直接相关"与"仅文档提及"的原因。

### heat（热度）

`raw = min(1.0, log10(stars+1) / log10(200000))`——20 万星封顶；log 归一避免头部项目垄断（1 万星与 5 万星的差距被压缩到合理区间）。

### activity（活跃度）

按 pushed_at 距今天数分段线性衰减：

| 距今 | raw |
|---|---|
| ≤30 天 | 1.0 |
| 31-90 天 | 1.0 → 0.6 线性 |
| 91-365 天 | 0.6 → 0.3 线性 |
| 366-730 天 | 0.3 → 0 线性 |
| >730 天 | 0 |

**GitRank 来源的活跃度替代**：HTML 榜单条目无 pushed_at，但 GitRank 路线携带今日净增 star（`_gitrank_gain`）；当 pushed_at 缺失且 gain 存在时，`raw = min(1.0, log10(gain+1)/log10(3000))`——日增 3000 star 记满活跃分（与"30 天内有推送 = 1.0"量级对齐；实测 +2700 → 0.97，+400 → 0.78）。gstar 路线既无 pushed_at 也无 gain，活跃度恒 0，属已知保守设计。

### maturity（成熟度）

| 构成 | 分值 | 条件 |
|---|---|---|
| license | 0.4 | 有明确 SPDX license（NOASSERTION 不计） |
| forks 热度 | 0.3 | `min(1, log10(forks+1)/log10(5000))` |
| 年龄健康度 | 0.3 | 创建 ≥90 天；<90 天（新项目风险）记 0.15 |

已归档（archived）项目默认在评分前剔除，`--keep-archived` 可保留。

## 3. 排序与并列规则

- 主排序：score 降序。
- 并列时：stars 高者在前。

## 4. 调整方法

权重与公式集中在 `scripts/find_repos.py` 顶部 `PRESETS` 字典与 `score_*` 函数：

```python
PRESETS = {
    "balanced": (40, 25, 20, 15),
    "fresh":    (40, 15, 30, 15),
    "stable":   (40, 20, 10, 30),
}
```

- **微调现有预设**：直接改元组数值（四项之和保持 100 便于直观比较）。
- **新增预设**：加一个键即可，同步把 `--preset` 的 choices 与 SKILL.md 预设表更新。
- **改衰减曲线/封顶值**：动 `score_activity` / `score_heat` 内常数，改后必须用历史 JSON 重算验证（脚本字段已兼容落盘数据，可直接对旧 `results` 里的条目调用 `score_repo` 复算）。

调整后验证：取一份历史 `result.json`，重跑对比排名变化是否符合预期意图，再交付。
