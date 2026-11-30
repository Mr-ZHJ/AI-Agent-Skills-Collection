#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""find_repos.py — GitHub 项目定制化推荐：多路抓取 + 四维评分

用法示例:
    python find_repos.py --topic "llm, inference"
    python find_repos.py --topic "red team, penetration testing" --preset fresh --lang python
    python find_repos.py --topic "反诈骗, sms" --top 5 --out result.json

设计要点:
- 零第三方依赖（仅 Python 标准库），脚本可无交互运行（兼容定时任务）
- 配额自适应: 匿名 3 路检索 / 携带 Token 4 路; 任一路触发限流即停止后续路线,
  用已获取的候选池输出降级结果（meta.degraded=true）
- 四维评分(100分制): 相关度 + 热度 + 活跃度 + 成熟度, 权重按 balanced/fresh/stable 预设
- stdout 输出纯净 JSON(utf-8); 进度与告警日志走 stderr, 便于管道与 Agent 解析

退出码: 0=成功(含降级结果)  1=参数或致命错误  2=配额耗尽且无任何结果
"""

import argparse
import json
import math
import os
import re
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
from datetime import datetime, timedelta, timezone

API = "https://api.github.com/search/repositories"
GITRANK_URL = "https://gitrank.cc/zh/hot/today/"
GSTAR_URL = "https://git-star-ranking.com/repositories"
USER_AGENT = "github-project-recommender-skill/1.0"

# 评分权重预设: (relevance, heat, activity, maturity)
PRESETS = {
    "balanced": (40, 25, 20, 15),
    "fresh":    (40, 15, 30, 15),
    "stable":   (40, 20, 10, 30),
}

LOG_PREFIX = "[find_repos]"


def split_keywords(topic):
    """拆分主题搜索词: 逗号/分号/顿号/空白均视为分隔符, 最多取 3 个核心词。

    修复: 用户输入带空格短语(如 "prompt injection")原先被当作单一子串参与
    相关度评分(该整串命中率极低, 相关度恒 0); 现拆为独立词逐词匹配。
    """
    parts = re.split(r"[,，;；、\u3001\s]+", topic or "")
    kws = [w.strip().lower() for w in parts if w.strip()]
    if len(kws) > 3:
        log(f"主题词 {len(kws)} 个超过 3 个上限, 仅使用前 3 个核心词: {kws[:3]}")
        kws = kws[:3]
    return kws


def log(msg):
    """进度/告警日志走 stderr, 保证 stdout 纯净 JSON."""
    sys.stderr.write(f"{LOG_PREFIX} {msg}\n")


def parse_iso(s):
    """解析 GitHub API 的 ISO8601 时间 (如 2026-07-14T12:58:31Z)."""
    if not s:
        return None
    try:
        return datetime.strptime(s, "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=timezone.utc)
    except ValueError:
        return None


def days_between(now, t):
    if t is None:
        return None
    return max(0, (now - t).days)


def gh_search(params, token, timeout=20):
    """调用 GitHub Search API. 返回 (items, remaining, status).

    status: ok | rate_limited | invalid | error
    """
    qs = urllib.parse.urlencode(params)
    headers = {
        "User-Agent": USER_AGENT,
        "Accept": "application/vnd.github+json",
    }
    if token:
        headers["Authorization"] = "Bearer " + token
    req = urllib.request.Request(f"{API}?{qs}", headers=headers)

    for attempt in (1, 2):  # 网络级错误重试一次
        try:
            with urllib.request.urlopen(req, timeout=timeout) as resp:
                data = json.loads(resp.read().decode("utf-8"))
                remaining = resp.headers.get("X-RateLimit-Remaining")
                return data.get("items", []), remaining, "ok"
        except urllib.error.HTTPError as e:
            remaining = e.headers.get("X-RateLimit-Remaining") if e.headers else None
            if e.code == 403 and remaining == "0":
                reset = e.headers.get("X-RateLimit-Reset") if e.headers else None
                wait_min = "?"
                if reset:
                    try:
                        wait_min = max(0, int((int(reset) - time.time()) / 60))
                    except ValueError:
                        pass
                log(f"触发限流(403): 匿名或 Token 配额已耗尽, 约 {wait_min} 分钟后恢复")
                return [], remaining, "rate_limited"
            if e.code == 422:
                log(f"查询语法被拒绝(422): {params.get('q', '')}")
                return [], remaining, "invalid"
            log(f"HTTP {e.code}: {e.reason} (尝试 {attempt}/2)")
        except (urllib.error.URLError, TimeoutError, json.JSONDecodeError) as e:
            log(f"网络错误: {e} (尝试 {attempt}/2)")
        if attempt == 1:
            time.sleep(2)
    return [], None, "error"


# ---------------- HTML 榜单源 (gitrank / gstar, 不消耗 GitHub API 配额) ----------------

def http_fetch(url, timeout=20):
    """GET 页面文本; 网络级错误重试一次(间隔 2s), 两次均失败返回 None."""
    req = urllib.request.Request(url, headers={
        "User-Agent": USER_AGENT,
        "Accept-Language": "zh-CN,zh;q=0.9,en;q=0.8",
    })
    for attempt in (1, 2):
        try:
            with urllib.request.urlopen(req, timeout=timeout) as resp:
                return resp.read().decode("utf-8", errors="replace")
        except Exception as e:
            log(f"页面获取失败({attempt}/2) {url[:70]}: {type(e).__name__}")
            if attempt == 1:
                time.sleep(2)
    return None


def parse_count(s):
    """解析榜单缩写数字: '74k'->74000, '2.7k'->2700, '985'->985, '564,954'->564954."""
    if not s:
        return None
    s = s.strip().replace(",", "").replace("+", "").lower()
    m = re.fullmatch(r"([\d.]+)(k?)", s)
    if not m:
        try:
            return int(float(s))
        except ValueError:
            return None
    v = float(m.group(1))
    return int(v * 1000) if m.group(2) else int(v)


def strip_tags(s):
    """去标签 + 压缩空白, 用于提取 td/span 内的纯文本."""
    return re.sub(r"\s+", " ", re.sub(r"<[^>]+>", " ", s or "")).strip()


def parse_gitrank(html, keywords, limit):
    """解析 GitRank 今日飙升榜(/zh/hot/today/, 100 个监测项目, 每 6 小时更新).

    榜单与主题无关, 故仅保留 full_name/description 命中任一关键词的条目。
    提取字段: full_name(aria-label) / description(line-clamp-2 段落) / language(色点 span)
              star(amber star svg 后值) / forks(其后最近数值) / gain(+Nk 增速, 活跃度信号)。
    """
    out = []
    for art in re.findall(r'<article data-repo-card="true".*?</article>', html, re.S):
        m = re.search(r'aria-label="([\w.\-/]+)"', art)
        if not m:
            continue
        full = m.group(1)
        dm = re.search(r'line-clamp-2[^>]*>([^<]+)<', art)
        desc = dm.group(1).strip() if dm else ""
        hay = (full + " " + desc).lower()
        if keywords and not any(kw in hay for kw in keywords):
            continue
        lang_m = re.search(r'background-color:#[0-9a-f]{3,8}"></span>([^<]+)</span>', art)
        star_m = re.search(r'fill-amber[^>]*>.*?</svg>\s*([^<]+?)</span>', art, re.S)
        stars = parse_count(star_m.group(1)) if star_m else None
        forks = None
        if star_m:
            fm = re.search(r'</svg>\s*([^<]+?)</span>', art[star_m.end():])
            forks = parse_count(fm.group(1)) if fm else None
        gain_m = re.search(r'\+(?:<!--[^>]*>)?\s*([\d.]+k?)\s*</span>', art)
        gain = parse_count(gain_m.group(1)) if gain_m else None
        out.append({
            "full_name": full,
            "html_url": "https://github.com/" + full,
            "name": full.split("/")[-1],
            "description": desc,
            "language": (lang_m.group(1).strip() if lang_m else ""),
            "stargazers_count": stars or 0,
            "forks_count": forks or 0,
            "_gitrank_gain": gain,
            "_routes": ["gitrank"],
        })
        if len(out) >= limit:
            break
    return out


def parse_gstar(html, keywords, limit):
    """解析 git-star-ranking.com 仓库总 star 榜(首页 50 条, 支持 ?language= 过滤).

    该站无主题检索能力(仅账号/仓库名搜索), 只能靠描述关键词过滤榜单条目,
    定位为'语言经典项目全景'的补充源, 默认关闭(--sources gstar 启用)。
    """
    out = []
    for row in re.findall(r"<tr[^>]*>.*?</tr>", html, re.S):
        m = re.search(r'href="/([\w.\-]+/[\w.\-]+)"', row)
        if not m:
            continue
        full = m.group(1)
        dm = re.search(r'class="description[^"]*">([^<]+)<', row)
        desc = dm.group(1).strip() if dm else ""
        hay = (full + " " + desc).lower()
        if keywords and not any(kw in hay for kw in keywords):
            continue
        lm = re.search(r'class="language[^"]*">(.*?)</td>', row, re.S)
        lang = strip_tags(lm.group(1)) if lm else ""
        sm = re.search(r'class="star[^"]*".*?</svg>(.*?)</td>', row, re.S)
        stars = parse_count(strip_tags(sm.group(1))) if sm else 0
        out.append({
            "full_name": full,
            "html_url": "https://github.com/" + full,
            "name": full.split("/")[-1],
            "description": desc,
            "language": lang,
            "stargazers_count": stars or 0,
            "forks_count": 0,
            "_routes": ["gstar"],
        })
        if len(out) >= limit:
            break
    return out


def slugify(word):
    """将搜索词转为 GitHub topic slug: 小写, 空格转连字符."""
    return word.strip().lower().replace(" ", "-")


def build_routes(keywords, lang, active_window, has_token):
    """构造检索路线. 返回 (label, params, fallback_params) 三元组列表.

    GitHub 搜索多词为 AND 语义, 词越多越严, 故每路准备一个单词 fallback:
    多词组合 0 命中时自动降级重试(仅用第一个核心词), 避免整次推荐空手而归。
    """
    words = " ".join(keywords[:3])
    first = keywords[0]
    since = (datetime.now(timezone.utc) - timedelta(days=active_window)).strftime("%Y-%m-%d")
    lang_qual = f" language:{lang}" if lang else ""

    routes = [
        ("best-match",
         {"q": words + lang_qual, "order": "desc"},
         {"q": first + lang_qual, "order": "desc"}),
        ("stars-classic",
         {"q": words + lang_qual, "sort": "stars", "order": "desc"},
         {"q": first + lang_qual, "sort": "stars", "order": "desc"}),
        ("recent-active",
         {"q": words + lang_qual + f" pushed:>{since}", "sort": "stars", "order": "desc"},
         {"q": first + lang_qual + f" pushed:>{since}", "sort": "stars", "order": "desc"}),
    ]
    if has_token and keywords:
        routes.append(("topic-precise",
                       {"q": f"topic:{slugify(keywords[0])}" + lang_qual, "sort": "stars", "order": "desc"},
                       None))  # topic 路本身就是单词精确匹配, 无 fallback
    return routes


# ---------------- 评分四维 ----------------

def score_relevance(repo, keywords):
    """相关度: 词命中 name(3) / 官方 topics(3) / description(2), 归一到 0-1."""
    name = (repo.get("name") or "").lower()
    desc = (repo.get("description") or "").lower()
    topics = [t.lower() for t in (repo.get("topics") or [])]
    total = 0.0
    for kw in keywords:
        if kw in name:
            total += 3
        elif any(kw == t or kw in t for t in topics):
            total += 3
        elif kw in desc:
            total += 2
    return min(1.0, total / (len(keywords) * 3)) if keywords else 0.0


def _count(repo, *keys):
    """兼容 API 原生字段与落盘展平字段(历史 JSON 复用), 如 stargazers_count/stars."""
    for k in keys:
        v = repo.get(k)
        if v:
            return v
    return 0


def score_heat(repo):
    """热度: log10(stars) 归一化, 20 万星封顶."""
    stars = _count(repo, "stargazers_count", "stars")
    return min(1.0, math.log10(stars + 1) / math.log10(200000))


def score_activity(days_since_push, gitrank_gain=None):
    """活跃度: 按 pushed_at 距今天数分段线性衰减, 2 年未更新归零.

    HTML 榜单源条目无 pushed_at; GitRank 来源携带今日净增 star(_gitrank_gain)
    作为活跃度证据: 日增 3000 star 记满分(与 30 天内推送 = 1.0 量级对齐)。
    """
    if days_since_push is not None:
        if days_since_push <= 30:
            return 1.0
        if days_since_push <= 90:
            return 1.0 - 0.4 * (days_since_push - 30) / 60.0
        if days_since_push <= 365:
            return 0.6 - 0.3 * (days_since_push - 90) / 275.0
        if days_since_push <= 730:
            return 0.3 - 0.3 * (days_since_push - 365) / 365.0
        return 0.0
    if gitrank_gain:
        return min(1.0, math.log10(gitrank_gain + 1) / math.log10(3000))
    return 0.0


def _license_id(repo):
    """兼容两种 license 形态: API 原生 dict 或已展平的字符串(历史 JSON 复用)."""
    lic = repo.get("license")
    if isinstance(lic, dict):
        return lic.get("spdx_id")
    return lic or None


def score_maturity(repo, days_since_created):
    """成熟度: license(0.4) + forks 热度(0.3) + 项目年龄健康度(0.3)."""
    s = 0.0
    lic = _license_id(repo)
    if lic and lic != "NOASSERTION":
        s += 0.4
    forks = _count(repo, "forks_count", "forks")
    s += 0.3 * min(1.0, math.log10(forks + 1) / math.log10(5000))
    if days_since_created is not None:
        s += 0.3 if days_since_created >= 90 else 0.15
    return min(1.0, s)


def score_repo(repo, keywords, preset_weights, now):
    """综合评分, 返回 (总分, 分解字典)."""
    w_rel, w_hot, w_act, w_mat = preset_weights
    pushed = parse_iso(repo.get("pushed_at"))
    created = parse_iso(repo.get("created_at"))
    d_push = days_between(now, pushed)
    d_create = days_between(now, created)

    rel = score_relevance(repo, keywords)
    # 多路命中(>=2 路)是强相关性信号, 相关度加成 15%
    if len(repo.get("_routes", [])) >= 2:
        rel = min(1.0, rel * 1.15)
    hot = score_heat(repo)
    act = score_activity(d_push, repo.get("_gitrank_gain"))
    mat = score_maturity(repo, d_create)

    breakdown = {
        "relevance": {"raw": round(rel, 3), "weighted": round(rel * w_rel, 1)},
        "heat":      {"raw": round(hot, 3), "weighted": round(hot * w_hot, 1)},
        "activity":  {"raw": round(act, 3), "weighted": round(act * w_act, 1)},
        "maturity":  {"raw": round(mat, 3), "weighted": round(mat * w_mat, 1)},
    }
    total = sum(v["weighted"] for v in breakdown.values())
    return round(total, 1), breakdown, d_push


def main():
    if hasattr(sys.stdout, "reconfigure"):
        sys.stdout.reconfigure(encoding="utf-8")  # Windows 控制台中文安全
        sys.stderr.reconfigure(encoding="utf-8")

    p = argparse.ArgumentParser(description="GitHub 项目定制化推荐: 多路抓取 + 四维评分")
    p.add_argument("--topic", required=True,
                   help="主题搜索词, 逗号分隔 1-3 个核心词 (AND 语义), 如 \"llm, inference\"")
    p.add_argument("--lang", default="", help="主语言过滤, 如 python / go / rust (可选)")
    p.add_argument("--sources", default="gh,gitrank",
                   help="检索源组合(逗号分隔): gh=GitHub API 多路检索 / gitrank=GitRank 今日飙升榜"
                        "(增速信号, 默认开启, 不消耗 API 配额) / gstar=git-star-ranking 仓库总 star 榜"
                        "(默认关闭; 该站无主题检索, 靠描述关键词过滤, 建议配 --lang 使用)")
    p.add_argument("--limit", type=int, default=30, help="每路抓取候选数 (默认 30, 上限 100)")
    p.add_argument("--top", type=int, default=10, help="最终推荐数量 (默认 10)")
    p.add_argument("--min-stars", type=int, default=0, help="最低 star 数过滤 (默认 0)")
    p.add_argument("--pushed-within", type=int, default=0,
                   help="仅保留最近 N 天内有推送的项目, 0=不过滤 (默认 0)")
    p.add_argument("--active-window", type=int, default=180,
                   help="recent-active 路线的回看窗口天数 (默认 180)")
    p.add_argument("--preset", choices=list(PRESETS.keys()), default="balanced",
                   help="评分权重预设: balanced 均衡 / fresh 求新 / stable 求稳 (默认 balanced)")
    p.add_argument("--keep-archived", action="store_true",
                   help="保留已归档项目 (默认剔除)")
    p.add_argument("--token", default="",
                   help="GitHub Token (可选; 缺省时自动读环境变量 GITHUB_TOKEN)")
    p.add_argument("--out", default="",
                   help="结果 JSON 落盘路径 (可选; 缺省仅输出 stdout)")
    args = p.parse_args()

    token = args.token if args.token else os.environ.get("GITHUB_TOKEN", "")
    has_token = bool(token)

    keywords = split_keywords(args.topic)
    if not keywords:
        log("错误: --topic 未提供有效搜索词")
        sys.exit(1)
    args.limit = max(1, min(args.limit, 100))

    sources = [s.strip().lower() for s in args.sources.split(",") if s.strip()]
    unknown_src = [s for s in sources if s not in ("gh", "gitrank", "gstar")]
    if unknown_src:
        log(f"错误: 未知检索源 {unknown_src}; 可用: gh / gitrank / gstar")
        sys.exit(1)

    now = datetime.now(timezone.utc)
    routes = build_routes(keywords, args.lang.strip(), args.active_window, has_token) if "gh" in sources else []
    weights = PRESETS[args.preset]
    log(f"主题词: {keywords} | 预设: {args.preset} | 检索源: {sources} | GitHub API 路线数: {len(routes)} "
        f"({'Token' if has_token else '匿名'}) | 提示: 第一个词应为主题最核心词, 降词重试时将仅保留它")

    pool = {}          # full_name -> repo dict (含 _routes)
    warnings = []
    requests_used = 0
    rate_remaining = None
    degraded = False
    quota_exhausted = False
    pages_fetched = 0
    src_stats = {}     # HTML 榜单源命中统计

    for label, params, fallback in routes:
        params["per_page"] = args.limit
        items, remaining, status = gh_search(params, token)
        requests_used += 1
        if remaining is not None:
            rate_remaining = remaining
        if status == "rate_limited":
            quota_exhausted = True
            degraded = True
            warnings.append(f"路线 {label} 触发限流, 已停止后续检索; 约 60 分钟后配额恢复")
            break
        if status == "invalid":
            # 422 降级: 剔除 qualifier, 仅保留裸搜索词重试一次
            stripped = " ".join(keywords[:3])
            params2 = {"q": stripped, "per_page": args.limit, "order": "desc"}
            items, remaining, status = gh_search(params2, token)
            requests_used += 1
            if remaining is not None:
                rate_remaining = remaining
            if status != "ok":
                warnings.append(f"路线 {label} 查询语法降级后仍失败, 已跳过")
                if status == "rate_limited":
                    quota_exhausted = True
                    degraded = True
                    break
                continue
            warnings.append(f"路线 {label} qualifier 语法被拒, 已降级为裸词查询")
        if status == "ok" and not items and fallback and len(keywords) > 1:
            # 多词组合 0 命中 → 自动降词: 仅用第一个核心词重试一次
            log(f"路线 {label} 多词组合 0 命中, 自动降词重试: {fallback['q']}")
            fallback["per_page"] = args.limit
            items, remaining, status = gh_search(fallback, token)
            requests_used += 1
            if remaining is not None:
                rate_remaining = remaining
            if status == "rate_limited":
                quota_exhausted = True
                degraded = True
                warnings.append(f"路线 {label} 降词重试时触发限流, 已停止后续检索")
                break
            if status != "ok":
                warnings.append(f"路线 {label} 降词重试失败, 已跳过")
                continue
            warnings.append(f"路线 {label} 多词 AND 组合 0 命中, 已自动降词重试(第一个核心词)")
        if status == "error":
            warnings.append(f"路线 {label} 网络失败, 已跳过")
            continue

        log(f"路线 {label}: 命中 {len(items)} 个候选")
        for it in items:
            fn = it.get("full_name")
            if not fn:
                continue
            if fn in pool:
                pool[fn]["_routes"].append(label)
            else:
                it["_routes"] = [label]
                pool[fn] = it

    # ---- HTML 榜单源 (不消耗 GitHub API 配额; 与 API 条目在 pool 内按 full_name 去重) ----
    if "gitrank" in sources:
        log("路线 gitrank: 抓取 GitRank 今日飙升榜 ...")
        html = http_fetch(GITRANK_URL)
        pages_fetched += 1
        if html is None:
            warnings.append("路线 gitrank 页面获取失败, 已跳过")
            degraded = True
        else:
            items = parse_gitrank(html, keywords, args.limit)
            src_stats["gitrank_matched"] = len(items)
            log(f"路线 gitrank: 榜单内命中关键词 {len(items)} 个候选")
            for it in items:
                fn = it["full_name"]
                if fn in pool:
                    pool[fn]["_routes"].append("gitrank")
                    if it.get("_gitrank_gain") and not pool[fn].get("_gitrank_gain"):
                        pool[fn]["_gitrank_gain"] = it["_gitrank_gain"]
                else:
                    pool[fn] = it
    if "gstar" in sources:
        url = GSTAR_URL
        if args.lang:
            url = GSTAR_URL + "?language=" + urllib.parse.quote(args.lang.strip().lower())
        log(f"路线 gstar: 抓取 git-star-ranking 仓库总榜 ({url}) ...")
        html = http_fetch(url)
        pages_fetched += 1
        if html is None:
            warnings.append("路线 gstar 页面获取失败, 已跳过")
            degraded = True
        else:
            items = parse_gstar(html, keywords, args.limit)
            src_stats["gstar_matched"] = len(items)
            log(f"路线 gstar: 榜单内命中关键词 {len(items)} 个候选")
            for it in items:
                fn = it["full_name"]
                if fn in pool:
                    pool[fn]["_routes"].append("gstar")
                else:
                    pool[fn] = it

    if not pool:
        log("未获取到任何候选项目" + (" (配额耗尽)" if quota_exhausted else ""))
        result = {
            "meta": {
                "topic": args.topic, "keywords": keywords, "preset": args.preset,
                "lang": args.lang, "generated_at": now.strftime("%Y-%m-%dT%H:%M:%SZ"),
                "quota_mode": "token" if has_token else "anonymous",
                "sources": sources, "pages_fetched": pages_fetched, **src_stats,
                "requests_used": requests_used, "rate_limit_remaining": rate_remaining,
                "degraded": degraded, "warnings": warnings, "candidates": 0, "scored": 0,
                "weights": dict(zip(["relevance", "heat", "activity", "maturity"], weights)),
            },
            "results": [],
        }
        emit(result, args.out)
        sys.exit(2 if quota_exhausted else 1)

    # ---- 过滤 + 评分 ----
    scored = []
    for repo in pool.values():
        if repo.get("archived") and not args.keep_archived:
            continue
        stars = repo.get("stargazers_count") or 0
        if stars < args.min_stars:
            continue
        total, breakdown, d_push = score_repo(repo, keywords, weights, now)
        if args.pushed_within > 0 and (d_push is None or d_push > args.pushed_within):
            continue
        scored.append({
            "full_name": repo.get("full_name"),
            "url": repo.get("html_url"),
            "description": repo.get("description") or "",
            "stars": stars,
            "forks": repo.get("forks_count") or 0,
            "language": repo.get("language") or "",
            "topics": repo.get("topics") or [],
            "license": (repo.get("license") or {}).get("spdx_id") or "",
            "created_at": repo.get("created_at"),
            "pushed_at": repo.get("pushed_at"),
            "days_since_push": d_push,
            "archived": bool(repo.get("archived")),
            "homepage": repo.get("homepage") or "",
            "matched_routes": repo["_routes"],
            "gitrank_gain": repo.get("_gitrank_gain"),
            "score": total,
            "score_breakdown": breakdown,
        })

    scored.sort(key=lambda x: (-x["score"], -(x["stars"])))
    for i, item in enumerate(scored[:args.top], 1):
        item["rank"] = i

    filtered_note = len(pool) - len(scored)
    if filtered_note > 0:
        log(f"过滤剔除 {filtered_note} 个候选 (归档/星级/推送时间), 进入评分 {len(scored)} 个")

    result = {
        "meta": {
            "topic": args.topic, "keywords": keywords, "preset": args.preset,
            "lang": args.lang, "generated_at": now.strftime("%Y-%m-%dT%H:%M:%SZ"),
            "quota_mode": "token" if has_token else "anonymous",
            "sources": sources, "pages_fetched": pages_fetched, **src_stats,
            "requests_used": requests_used, "rate_limit_remaining": rate_remaining,
            "degraded": degraded, "warnings": warnings,
            "candidates": len(pool), "scored": len(scored),
            "weights": dict(zip(["relevance", "heat", "activity", "maturity"], weights)),
        },
        "results": scored[:args.top],
    }
    emit(result, args.out)
    if degraded:
        log("注意: 本次为降级结果(部分路线未完成), 结果完整性受限")
    sys.exit(0)


def emit(result, out_path):
    text = json.dumps(result, ensure_ascii=False, indent=2)
    if out_path:
        with open(out_path, "w", encoding="utf-8") as f:  # utf-8 无 BOM
            f.write(text)
        log(f"结果已写入: {out_path}")
    sys.stdout.write(text + "\n")


if __name__ == "__main__":
    main()
