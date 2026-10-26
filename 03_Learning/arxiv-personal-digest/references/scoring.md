# 评分模型详解（scoring.md）

> 本文回答"分数怎么来的、为什么这样排序、如何调整"。总分 = 三维加权分之和，满分 100。

## 目录

1. 三维权重预设表
2. 各维度计算公式
3. hn-boost 回捞机制
4. 排序与并列规则
5. 调整方法

## 1. 三维权重预设表

| 维度 | balanced（默认） | fresh（追新） | classic（经典影响力） |
|---|---|---|---|
| 主题相关度 relevance | 45 | 40 | 50 |
| 新鲜度 freshness | 30 | 45 | 10 |
| HN 社区热度 hn_heat | 25 | 15 | 40 |

选择逻辑：fresh 适合"追前沿动态"（当天论文升位明显）；classic 适合"找已被社区验证的工作"（HN 热度权重翻倍，老论文持续被讨论是影响力信号，建议配 `--hn-window 730`）。

## 2. 各维度计算公式

### relevance（相关度）

对每个搜索词（共 n 个）独立计分求平均：

| 命中位置 | 得分 |
|---|---|
| 标题 title 含该词 | 3 |
| 分类 categories 含该词 | 2 |
| 摘要 abstract 含该词 | 2 |
| 未命中 | 0 |

`raw = Σ词分 / (3n)`，上限 1.0。
**多路命中加成**：被 ≥2 条检索路线命中的论文，raw × 1.15（上限 1.0）——多路命中是强相关信号。

### freshness（新鲜度）

按 `published` 距今天数分段线性衰减（论文以首发时间论新旧，`updated` 修订不参与）：

| 距今 | raw |
|---|---|
| ≤7 天 | 1.0 |
| 8-30 天 | 1.0 → 0.85 |
| 31-90 天 | 0.85 → 0.60 |
| 91-365 天 | 0.60 → 0.35 |
| 366-730 天 | 0.35 → 0 |
| >730 天 | 0 |

### hn_heat（HN 社区热度）—— 加成制

未上 HN 的论文该项为 **0 分但不倒扣**（避免惩罚冷门好论文）：

`raw = 0.7 × points分 + 0.3 × comments分`
- points 分 = `min(1, log10(points+1)/log10(300))`（300 分封顶）
- comments 分 = `min(1, log10(comments+1)/log10(150))`

同一论文多条 story 时取 points 最高的那条。

## 3. hn-boost 回捞机制

HN 检索命中的 arXiv 论文分两类处理：

1. **已在 arXiv 候选池**：直接合并 HN 数据（points/comments/讨论链接），`matched_routes` 追加 `hn-heat`。
2. **池外独有热点**（常因分类过滤或标题措辞差异未被三路检索覆盖）：按 points 排序取前 10 篇，用 arXiv `id_list` 批量回捞详情加入候选池，`matched_routes` 标记 `hn-boost`。

实测案例：`--cat cs.CL` 过滤掉了主分类为 cs.DC/cs.PL 的 Vosti 论文（确定性 LLM 推理），但它是 HN 讨论热点，hn-boost 机制把它救回并使其进入 TOP2——这正是该机制的设计意图：**热点论文不应被单一检索视角漏掉**。

## 4. 排序与并列规则

主排序 score 降序；并列时 HN points 高者在前；仍并列则更新近者在前。

## 5. 调整方法

权重集中在 `scripts/fetch_papers.py` 顶部 `PRESETS` 字典：

```python
PRESETS = {
    "balanced": (45, 30, 25),
    "fresh":    (40, 45, 15),
    "classic":  (50, 10, 40),
}
```

- 微调现有预设：直接改元组（三项之和保持 100 便于直观比较），同步更新 `--preset` choices 与 SKILL.md。
- 改衰减曲线/封顶值：动 `score_freshness` / `score_hn_heat` 内常数；改后用历史 JSON 重算验证排名变化符合预期意图（字段已兼容落盘数据）。
- 若未来接入引用数（如 Semantic Scholar），建议作为第四维或并入 hn_heat，务必保持"加成制"原则（缺数据不惩罚）。

