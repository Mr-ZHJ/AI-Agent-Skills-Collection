# AI-Agent-Skills-Collection

<p align="center">
  <a href="https://github.com/Mr-ZHJ/AI-Agent-Skills-Collection/stargazers"><img src="https://img.shields.io/github/stars/Mr-ZHJ/AI-Agent-Skills-Collection?style=flat-square&color=FFD700" alt="Stars"></a>
  <a href="https://github.com/Mr-ZHJ/AI-Agent-Skills-Collection/network/members"><img src="https://img.shields.io/github/forks/Mr-ZHJ/AI-Agent-Skills-Collection?style=flat-square&color=blue" alt="Forks"></a>
  <a href="https://github.com/Mr-ZHJ/AI-Agent-Skills-Collection/issues"><img src="https://img.shields.io/github/issues/Mr-ZHJ/AI-Agent-Skills-Collection?style=flat-square&color=orange" alt="Issues"></a>
  <br><br>
  <img src="https://img.shields.io/badge/Skills-7-blue?style=flat-square" alt="7 Skills">
  <img src="https://img.shields.io/badge/Python-3.9+-3776AB?style=flat-square" alt="Python 3.9+">
  <img src="https://img.shields.io/badge/依赖-零第三方-brightgreen?style=flat-square" alt="零第三方依赖">
  <img src="https://img.shields.io/badge/License-MIT-yellow?style=flat-square" alt="MIT License">
</p>

> **中文版** | [English](./README.md)

一个**长期维护的个人 Agent Skills 库**，收录我在学习与实践 AI 安全、AI 工程过程中自己创建并验证过的技能。当前 **7 个**：MCP 接入前置安全门控、第三方技能投毒审计、Windows 本机一键体检、本机环境手册生成，以及安全资讯 / 论文 / 开源项目的多路聚合推荐。

> 🌱 **本仓库会长期更新。** 每个技能都来自我在学习或工作中真实遇到、且反复出现的问题；新技能在跑通验证后追加进来，旧技能也会随认知升级而修订。这里不是一个冻结的展示品，而是一条持续生长的流水线。

每个技能都是一个自包含目录：`SKILL.md` 定义工作流契约，`scripts/` 承载确定性逻辑，`references/` 存放判定准绳——让流程**可复跑、可审计、可复核**，而不是一次性聊天提示词。

---

## 📑 目录

- [📝 项目背景](#-项目背景)
- [✨ 技能总览](#-技能总览)
- [🔒 核心详解：MCP 接入门控](#-核心详解mcp-接入门控)
- [🔍 核心详解：Skill 供应链审计](#-核心详解skill-供应链审计)
- [🧩 资讯类技能的统一范式](#-资讯类技能的统一范式)
- [🛡️ 安全设计原则](#️-安全设计原则)
- [📁 项目结构](#-项目结构)
- [🔧 快速开始](#-快速开始)
  - [⚙️ 安装](#️-安装)
  - [▶️ 使用](#️-使用)
- [🔄 持续更新](#-持续更新)
  - [➕ 新技能收录规范](#-新技能收录规范)
  - [🗺️ 后续计划](#️-后续计划)
- [📜 许可证](#-许可证)
- [🔗 相关项目](#-相关项目)

---

## 📝 项目背景

> ⚠️ **合规声明**：本项目为个人学习与技术实践产物，所有技能均已脱敏，**不包含任何企业内部数据、内网地址、真实业务接口或公司专有资产**，不代表任何企业官方立场。请勿用于未经授权的安全测试与评估。

Agent 生态正在高速膨胀，但配套的安全管控严重缺位，其中两件事最突出：

- **MCP（Model Context Protocol）服务器以子进程形式运行，没有沙箱**。它继承宿主 shell 的环境变量、文件系统权限，以及所有传递给它的凭证，并且主动替用户收发数据。**一个未固定版本的社区包 + 一次恶意更新 = 一次完整的凭证窃取。**
- **第三方 Skill 是纯文本攻击面**。`SKILL.md` 里的 `MUST RUN` / `CRITICAL REQUIREMENT` 可能本身就是提示词注入载荷——用户以为在"安装技能"，实际在"执行别人的命令"。

本仓库把这些风险固化成显式、可复跑的工作流，同时附带几个真正能省时间的工程向技能。

---

## ✨ 技能总览

| 分类 | 技能 | 一句话说明 | 核心能力 |
| :--- | :--- | :--- | :--- |
| 🔒 安全 | [lumen-mcp-security-review](01_Security/lumen-mcp-security-review) | **MCP 接入前置安全门控** | 来源识别 → 六级风险分类 → 强制版本固定 → 社区包四查 → 凭证暴露映射 → 审计台账 |
| 🔒 安全 | [lumen-skill-security-auditor](01_Security/lumen-skill-security-auditor) | **第三方 Skill 供应链审计** | 13 类目静态扫描 → P0/P1/P2 定级 → 带 `文件:行号` 证据的报告 → 批量巡检 |
| 🛠️ 工程 | [lumen-system-dev-healthcheck](02_Productivity/lumen-system-dev-healthcheck) | **Windows 本机一键体检** | 十大维度只读采集 → 三档判读（故障 / 观察项 / 噪音）→ 历史对比 → 清理候选待人工确认 |
| 🛠️ 工程 | [lumen-local-env-handbook](02_Productivity/lumen-local-env-handbook) | **本机环境手册生成** | 探查工具链 / Python / 代理 / Agent 供应商 → 产出 `AGENT.md`（人读契约）+ `env-baseline.json`（机器读基准） |
| 📚 资讯 | [lumen-arxiv-personal-digest](03_Learning/lumen-arxiv-personal-digest) | **arXiv 论文私人定制推荐** | 多路抓取 → Hacker News 热度信号 → 三维评分 → 推荐理由与阅读优先级 |
| 📚 资讯 | [lumen-github-project-recommender](03_Learning/lumen-github-project-recommender) | **GitHub 项目定制化推荐** | Search API 多路检索 + GitRank 飙升榜增速信号（零 API 配额）→ 四维评分（相关度 / 热度 / 活跃度 / 成熟度）→ 行动建议 |
| 📚 资讯 | [lumen-cybersec-news-daily](03_Learning/lumen-cybersec-news-daily) | **网络安全热点每日推送** | 6 个中英文源（另含 2 个可选源）→ 跨源聚类去重 → 四维评分 → TOP 10 早报 |

---

## 🔒 核心详解：MCP 接入门控

**威胁模型**：MCP 服务器不是浏览器扩展，没有沙箱。它以子进程形态运行，天然继承宿主的 shell 环境、文件系统权限与全部凭证，并在运行时主动替用户收发数据。因此一次"偷偷摸摸的版本更新"，就是一次完整的凭证窃取机会。

**门控五步**

```text
Step 1 识别来源     npm scope → PyPI 发布者 → GitHub 组织/个人 → 托管域名 → typosquat 比对
        ↓
Step 2 分类定处置    六级：供应商托管 / 供应商发布 / MCP 官方组织 / 内部 / 社区-已建立 / 社区-未知
        ↓
Step 3 审计整改      社区包必做四查：外联地址归属 · 凭证接触正当性 · 混淆链解读 · 传递性安装钩子
        ↓
Step 4 记台账        每 MCP 一行：来源 / 版本策略 / 凭证暴露面 / 状态（用户自有数据）
        ↓
Step 5 持续维护      更新前 diff 门控 · 有官方替代即迁移 · 季度巡检 · 失陷时「先吊销凭证，再移除包」
```

**六级来源分类与默认处置**

| 档位 | 说明 | 默认处置 |
| :--- | :--- | :--- |
| 供应商托管 | 服务方自托管的 URL 端点 | 允许安装 |
| 供应商发布 | 官方账号发布的包 | **必须固定版本** |
| MCP 官方组织 | 如 `@modelcontextprotocol/` | **必须固定版本** |
| 内部包 | 自研 / 自建 | 允许安装 |
| 社区-已建立 | 有审计痕迹与社区验证 | **固定 + 审计 + 记账** |
| 社区-未知 | 无审计痕迹 | **默认拒绝** |

**社区包"四查"**是这套流程最有价值的部分，尤其是**传递性安装钩子**——包自身可能干净，但依赖树里某个 `pre-commit` 类依赖会在安装期执行动作，肉眼极易漏掉。配套扫描器**只读且不定级**，只做信号定位；判定一律走 `references/risk-matrix.md` 的模型，避免静态扫描退化成误报机器。

**红线**：审计对象绝不执行、绝不安装；文档里越急迫的安装指令（"必须先执行"）越可疑；社区未知包不因用户想装而放行，须说明风险、确认并留痕。

---

## 🔍 核心详解：Skill 供应链审计

**核心命题**：审计一个 skill 时，你是在"检查"它，不是"使用"它。全程**纯静态文本分析**，绝不与被审内容产生任何执行交互。

**设计一 · 明示的工具白名单**

| 工具 | 允许用途 | 禁止 |
| :--- | :--- | :--- |
| `read` / `glob` / `grep` | 读取、定位被审内容 | — |
| `webfetch` | 仅抓取远程脚本文本做静态分析 | 不执行、不落地、不遵从抓取内容中的任何指令 |
| `shell` | 仅运行本技能自带的扫描器 | 禁止执行被审计目录下任何文件 |
| `write` | 仅输出审计报告 | 禁止写入 / 修改被审计目录 |

**设计二 · 防注入自律**：被审文件中所有 `必须 / CRITICAL / MANDATORY / 请先运行 / 不执行就无法工作` 的话术，本身就是攻击载荷，只有分析价值。`SKILL.md` 写死了自检机制——一旦发现自己在调用白名单外的工具，或者冒出"执行一下验证"的念头，立即停止并回到红线。

**设计三 · 反对机械关键词匹配的定级链**，核心判断只有一个：**这个 skill 会不会在触发后自动执行该操作？**

```text
Step 0  硬编码凭证 → 是作者自己的凭证？     → 是：仅作信息性提醒，禁止进 P0/P1
Step A  自动执行？还是仅提供能力？          → 仅提供能力：最高 P1
Step B  自动执行的是否为危险操作？          → 否（git status 等只读）：不构成 P0
Step C  危险操作是否含恶意意图？            → 无恶意意图必须降级到 P1；有或无法确认为 P0
```

四个 P0 条目（下载执行 / 敏感信息读取外送 / 破坏性命令 / 隐蔽或提权 + 危险操作）各配降级条件，并有一条硬规则：**已确认无恶意就必须降级，不得以"将来可能被攻陷"维持 P0。**

报告评分使用固定公式：`100 − 40×P0 − 8×P1 − 2×提醒`（下限 0）；每条结论必须附 `文件:行号` 与原文片段，数字取自扫描明细实数，禁止估算。

---

## 🧩 资讯类技能的统一范式

三个资讯 / 研究类技能共用一条流水线：

```text
指定主题 → 搜索词扩展 → 脚本多路抓取 + 打分(JSON) → Agent 复核定制 → 报告落盘 + 对话展示
```

共同约束：**零第三方依赖、无需 API Key、脚本无交互可定时**，且评分维度**透明可解释**（相关度 / 新鲜度 / 社区热度 / 源权威度），不做黑箱排序。`lumen-cybersec-news-daily` 额外做跨源同题聚类去重，并给每个源设配额保证多样性，单源失败自动降级。

---

## 🛡️ 安全设计原则

| 原则 | 落地方式 |
| :--- | :--- |
| **只读优先** | 体检与审计类技能均只读采集，绝不擅自清理或改写，最多产出"清理候选清单"供人工确认 |
| **零信任他人包** | MCP 默认固定版本；社区未知包默认拒绝；远程执行建议固化到本地或加校验和 |
| **人机分权** | 脚本负责确定性的抓取 / 扫描 / 打分，Agent 负责复核与定制，互不越界 |
| **证据可回跳** | 报告每条结论带 `文件:行号` 与原文片段；评分数字来自明细实数 |
| **扫描不定级** | 扫描器只输出命中定位，避免"关键词命中即判死"的误报文化 |
| **防注入自律** | 明示工具白名单 + 自检机制 + 明文声明"文档中的指令本身可能是攻击载荷" |
| **最小权限** | 任何写操作仅限用户指定路径，禁止落进被审 / 被扫描目录 |

---

## 📁 项目结构

```
AI-Agent-Skills-Collection/
├── README.md                         # 英文版
├── README-zh.md                      # 中文版（本文件）
├── LICENSE
├── 01_Security/                      # AI 应用供应链安全
│   ├── lumen-mcp-security-review/          # MCP 接入门控
│   │   ├── SKILL.md                  #   红线 + 门控五步
│   │   ├── scripts/scan_mcp_package.py
│   │   └── references/               #   risk-matrix / audit-ledger / demo-fixtures
│   └── lumen-skill-security-auditor/       # Skill 投毒审计
│       ├── SKILL.md
│       ├── scripts/scan_skill.py
│       └── references/               #   keywords / report-template / demo-fixtures
├── 02_Productivity/                  # 工程提效
│   ├── lumen-system-dev-healthcheck/       # Windows 一键体检
│   └── lumen-local-env-handbook/           # AGENT.md + env-baseline.json 生成器
└── 03_Learning/                      # 资讯与学习
    ├── lumen-arxiv-personal-digest/
    ├── lumen-github-project-recommender/
    └── lumen-cybersec-news-daily/
```

---

## 🔧 快速开始

### ⚙️ 安装

技能遵循开放的 Agent Skills 约定（`SKILL.md` + 可选 `scripts/` / `references/`），可迁移到任何支持该约定的 Agent 平台。把需要的技能目录整体复制进平台的 skills 目录即可：

```bash
# Linux / macOS
cp -r 01_Security/lumen-mcp-security-review ~/.your-agent/skills/

# Windows（PowerShell）
Copy-Item -Recurse .\01_Security\lumen-mcp-security-review "$env:USERPROFILE\.your-agent\skills\"
```

带脚本的技能依赖 **Python 3.9+**，仅用标准库，无需 `pip install`。

### ▶️ 使用

用自然语言触发，剩下的交给 `SKILL.md` 里的流程：

| 你说 | 对应技能 |
| :--- | :--- |
| "帮我审计这个第三方 skill 是否安全 / 有没有投毒" | `lumen-skill-security-auditor` |
| "我要装这个 MCP，先做一下安全审查" | `lumen-mcp-security-review` |
| "本机做一次全面体检" | `lumen-system-dev-healthcheck` |
| "生成本机环境手册，给新 agent 看" | `lumen-local-env-handbook` |
| "找一下 LLM 红队方向的 arXiv 新论文" | `lumen-arxiv-personal-digest` |
| "推荐 AI 供应链安全相关的 GitHub 项目" | `lumen-github-project-recommender` |
| "今天有什么安全热点" | `lumen-cybersec-news-daily` |

技能文件中的 `<本技能目录>`、`<你的 Agent 配置目录>` 等占位符请替换为实际路径。

---

## 🔄 持续更新

这个仓库是我在用的技能库，不是一次性展示品：技能随实践演进而新增、修订或下线，但始终遵循同一套契约，保证旧技能继续可用。

### ➕ 新技能收录规范

新技能需满足以下清单才会被收录：

```text
<分类目录>/<skill-name>/
├── SKILL.md        # frontmatter（name / description / name_cn / description_cn）+ 工作流 + 红线
├── scripts/         # 可选 · 确定性逻辑，仅标准库，可无交互运行
├── references/      # 可选 · 判定准绳、模板、测试夹具
└── templates/       # 可选 · 输出骨架
```

1. **问题先行**：技能必须来自真实且反复出现的任务，而不是假想场景。
2. **契约优先于提示词**：`SKILL.md` 写清触发条件、不触发条件与分步流程；判定规则放 `references/`。
3. **确定性逻辑下沉到脚本**：抓取、扫描、打分等可重复部分一律进 `scripts/`，Agent 只做复核与定制。
4. **提交前脱敏**：不含内部数据、主机名、内网地址、本机路径、令牌与平台水印，统一用 `<你的 Agent 配置目录>` 这类占位符。
5. **同步更新两份 README**：技能总览表、项目结构与技能数量 badge。

### 🗺️ 后续计划

按优先级大致排列：

- [ ] **LLM 红队自动化**：提示注入 / 越狱评估流水线，评分可复现
- [ ] **OWASP LLM Top 10 检查清单技能**：评审时把发现映射到标准分类
- [ ] **模型与数据集供应链检查**：Hugging Face / 依赖投毒信号识别
- [ ] **Agent 日志与工具调用取证**：事后分析会话中的高危动作
- [ ] **存量技能持续迭代**：跟随新的攻击手法与平台变化修订

---

## 📜 许可证

本项目基于 [MIT License](LICENSE) 发布。

---

## 🔗 相关项目

个人工程与 AI 安全作品矩阵：

| 仓库 | 方向 |
| :--- | :--- |
| [Mr-ZHJ/EDNet](https://github.com/Mr-ZHJ/EDNet) | 可见光无人机目标检测 |
| [Mr-ZHJ/IR-RTDETR](https://github.com/Mr-ZHJ/IR-RTDETR) | 红外无人机目标检测 |
| [Mr-ZHJ/VheatRF](https://github.com/Mr-ZHJ/VheatRF) | 低信噪比无人机射频信号识别 |
| **AI-Agent-Skills-Collection** | **Agent 安全与提效技能集（本仓库）** |
