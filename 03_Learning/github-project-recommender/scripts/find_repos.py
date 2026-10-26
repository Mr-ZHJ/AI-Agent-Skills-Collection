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
USER_AGENT = "github-project-recommender-skill/1.0"

# 评分权重预设: (relevance, heat, activity, maturity)
PRESETS = {
    "balanced": (40, 25, 20, 15),
    "fresh":    (40, 15, 30, 15),
    "stable":   (40, 20, 10, 30),
}

LOG_PREFIX = "[find_repos]"
MAX_KEYWORDS = 3


def log(msg):
    """进度/告警日志走 stderr, 保证 stdout 纯净 JSON."""
    sys.stderr.write(f"{LOG_PREFIX} {msg}\n")


def split_keywords(topic):
    """解析主题词: 逗号/分号/顿号为硬分隔, 单词内的空格也视为多词(AND 语义)。

    仅按逗号切分时, "ai security" 会被当成一个整短语, 相关性打分按整短语做子串匹配
    几乎必然 0 命中 -> 排序退化为只看热度。这里把空格也切一次, 保证自然输入可用。
    """
    parts = [w.strip().lower() for w in re.split(r"[,，;；、]+", topic) if w.strip()]
    kws = []
    for part in parts:
        words = part.split()
        kws.extend(words) if len(words) > 1 else kws.append(part)
    if len(kws) > MAX_KEYWORDS:
        log(f"提示: 主题词超过 {MAX_KEYWORDS} 个, 仅取前 {MAX_KEYWORDS} 个参与检索与打分")
        kws = kws[:MAX_KEYWORDS]
    return kws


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


def score_activity(days_since_push):
    """活跃度: 按 pushed_at 距今天数分段线性衰减, 2 年未更新归零."""
    if days_since_push is None:
        return 0.0
    if days_since_push <= 30:
        return 1.0
    if days_since_push <= 90:
        return 1.0 - 0.4 * (days_since_push - 30) / 60.0
    if days_since_push <= 365:
        return 0.6 - 0.3 * (days_since_push - 90) / 275.0
    if days_since_push <= 730:
        return 0.3 - 0.3 * (days_since_push - 365) / 365.0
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
    act = score_activity(d_push)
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

    now = datetime.now(timezone.utc)
    routes = build_routes(keywords, args.lang.strip(), args.active_window, has_token)
    weights = PRESETS[args.preset]
    log(f"主题词: {keywords} | 预设: {args.preset} | 路线数: {len(routes)} "
        f"({'Token' if has_token else '匿名'}) | 提示: 第一个词应为主题最核心词, 降词重试时将仅保留它")

    pool = {}          # full_name -> repo dict (含 _routes)
    warnings = []
    requests_used = 0
    rate_remaining = None
    degraded = False
    quota_exhausted = False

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

    if not pool:
        log("未获取到任何候选项目" + (" (配额耗尽)" if quota_exhausted else ""))
        result = {
            "meta": {
                "topic": args.topic, "keywords": keywords, "preset": args.preset,
                "lang": args.lang, "generated_at": now.strftime("%Y-%m-%dT%H:%M:%SZ"),
                "quota_mode": "token" if has_token else "anonymous",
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
