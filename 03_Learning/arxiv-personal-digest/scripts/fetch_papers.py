#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""fetch_papers.py — arXiv 文章私人定制：多路抓取 + HN 热度 + 三维评分

用法示例:
    python fetch_papers.py --topic "llm, inference"
    python fetch_papers.py --topic "speculative decoding" --cat cs.CL --days 30 --preset fresh
    python fetch_papers.py --topic "红队, llm" --top 5 --out result.json

设计要点:
- 零第三方依赖（Python 标准库 urllib + xml.etree）
- arXiv 官方 API 3 路检索（相关度/最新提交/最近更新）+ HN Algolia 热度路（默认启用）
- HN 独有热点论文用 id_list 批量回捞详情，标记 hn-boost 路线
- arXiv 官方礼貌要求: 请求间隔 >=3 秒（脚本自动控制）
- 三维评分(100分制): 相关度 + 新鲜度 + HN 热度（加成制, 未上 HN 不扣分）
- stdout 输出纯净 JSON(utf-8); 进度日志走 stderr

退出码: 0=成功(含降级结果)  1=参数或致命错误/0 结果
"""

import argparse
import json
import math
import re
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
import xml.etree.ElementTree as ET
from datetime import datetime, timedelta, timezone

ARXIV_API = "https://export.arxiv.org/api/query"
HN_API = "https://hn.algolia.com/api/v1/search_by_date"
USER_AGENT = "arxiv-personal-digest-skill/1.0"
ARXIV_MIN_INTERVAL = 3.0  # 官方礼貌要求: 请求间隔秒数

NS_ATOM = "{http://www.w3.org/2005/Atom}"
NS_ARXIV = "{http://arxiv.org/schemas/atom}"

# 评分权重预设: (relevance, freshness, hn_heat)
PRESETS = {
    "balanced": (45, 30, 25),
    "fresh":    (40, 45, 15),
    "classic":  (50, 10, 40),
}

LOG_PREFIX = "[fetch_papers]"
_last_arxiv_ts = 0.0
MAX_KEYWORDS = 3


def log(msg):
    sys.stderr.write(f"{LOG_PREFIX} {msg}\n")


def split_keywords(topic):
    """解析主题词: 逗号/分号/顿号为硬分隔, 单词内的空格也视为多词(AND 语义)。

    仅按逗号切分时, "llm security" 会被当成一个整短语, 相关性打分按整短语做子串匹配
    几乎必然 0 命中 -> 排序退化为只看新鲜度。这里把空格也切一次, 保证自然输入可用。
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


def http_get(url, timeout=25):
    """GET 返回文本。网络错误重试一次。返回 (text|None)。"""
    req = urllib.request.Request(url, headers={"User-Agent": USER_AGENT})
    for attempt in (1, 2):
        try:
            with urllib.request.urlopen(req, timeout=timeout) as resp:
                return resp.read().decode("utf-8", errors="replace")
        except urllib.error.HTTPError as e:
            log(f"HTTP {e.code}: {e.reason} (尝试 {attempt}/2)")
        except (urllib.error.URLError, TimeoutError) as e:
            log(f"网络错误: {e} (尝试 {attempt}/2)")
        if attempt == 1:
            time.sleep(2)
    return None


def arxiv_get(url):
    """arXiv 请求: 强制 >=3 秒礼貌间隔。返回文本或 None。"""
    global _last_arxiv_ts
    wait = ARXIV_MIN_INTERVAL - (time.time() - _last_arxiv_ts)
    if wait > 0 and _last_arxiv_ts > 0:
        time.sleep(wait)
    _last_arxiv_ts = time.time()
    return http_get(url)


def clean_text(s):
    return re.sub(r"\s+", " ", (s or "").strip())


ARXIV_ID_RE = re.compile(r"arxiv\.org/(?:abs|pdf|html)/([^#/?]+)", re.I)
VERSION_RE = re.compile(r"v\d+$")


def base_arxiv_id(s):
    """从 arXiv URL 提取基础 id(去版本号), 如 2610.29520v1 -> 2610.29520。
    非 arxiv 链接返回空串(严禁 fallback 成原 URL, 否则博客/GitHub 链接会被误当论文 id)。"""
    m = ARXIV_ID_RE.search(s or "")
    if not m:
        return ""
    raw = m.group(1)
    if raw.lower().endswith(".pdf"):
        raw = raw[:-4]
    raw = raw.strip()
    return VERSION_RE.sub("", raw)


def build_query(keywords, cat):
    """构造 arXiv search_query: 多词 AND 连接, 可选分类。时间窗在拉回后统一过滤。"""
    parts = [f'all:"{k}"' if " " in k else f"all:{k}" for k in keywords[:3]]
    if cat:
        parts.append(f"cat:{cat}")
    return " AND ".join(parts)


def parse_entries(xml_text):
    """解析 arXiv Atom 响应为论文 dict 列表。解析失败返回 None。"""
    try:
        root = ET.fromstring(xml_text)
    except ET.ParseError as e:
        log(f"XML 解析失败: {e}")
        return None
    papers = []
    for entry in root.iter(f"{NS_ATOM}entry"):
        def first(path):
            el = entry.find(path)
            return el.text if el is not None and el.text else ""
        arxiv_url = first(f"{NS_ATOM}id")
        pid = base_arxiv_id(arxiv_url)
        if not pid:
            continue
        cats = [c.get("term", "") for c in entry.findall(f"{NS_ATOM}category") if c.get("term")]
        pdf_url = ""
        for link in entry.findall(f"{NS_ATOM}link"):
            href = link.get("href", "")
            if href.endswith(".pdf") or link.get("type") == "application/pdf":
                pdf_url = href
                break
        comment_el = entry.find(f"{NS_ARXIV}comment")
        authors = [n.text.strip() for n in entry.findall(f"{NS_ATOM}author/{NS_ATOM}name") if n.text]
        papers.append({
            "arxiv_id": pid,
            "url_abs": f"https://arxiv.org/abs/{pid}",
            "url_pdf": pdf_url or f"https://arxiv.org/pdf/{pid}",
            "title": clean_text(first(f"{NS_ATOM}title")),
            "summary": clean_text(first(f"{NS_ATOM}summary")),
            "authors": authors,
            "published": first(f"{NS_ATOM}published"),
            "updated": first(f"{NS_ATOM}updated"),
            "categories": cats,
            "comment": clean_text(comment_el.text if comment_el is not None and comment_el.text else ""),
        })
    return papers


def arxiv_route(label, params, keywords, cat, warnings, stats):
    """执行一条 arXiv 检索路线(含 0 命中自动降词)。返回论文列表。"""
    q = build_query(keywords, cat)
    url = f"{ARXIV_API}?search_query={urllib.parse.quote(q)}&start=0&max_results={params['max_results']}&sortBy={params['sortBy']}&sortOrder=descending"
    text = arxiv_get(url)
    stats["arxiv_requests"] += 1
    if text is None:
        warnings.append(f"路线 {label} 网络失败, 已跳过")
        return []
    papers = parse_entries(text)
    if papers is None:
        warnings.append(f"路线 {label} 响应解析失败, 已跳过")
        return []
    if not papers and len(keywords) > 1:
        # 多词 AND 0 命中 -> 自动降词: 优先含拉丁字母的英文词(arXiv 英文生态), 全中文时回退第一个词
        en_kws = [k for k in keywords if re.search(r"[a-z]", k)]
        fb_kw = en_kws[:1] or keywords[:1]
        log(f"路线 {label} 多词组合 0 命中, 自动降词重试: {fb_kw[0]}")
        q = build_query(fb_kw, cat)
        url = f"{ARXIV_API}?search_query={urllib.parse.quote(q)}&start=0&max_results={params['max_results']}&sortBy={params['sortBy']}&sortOrder=descending"
        text = arxiv_get(url)
        stats["arxiv_requests"] += 1
        if text is None:
            warnings.append(f"路线 {label} 降词重试失败, 已跳过")
            return []
        papers = parse_entries(text)
        if not papers:
            warnings.append(f"路线 {label} 多词 AND 组合 0 命中, 降词重试({fb_kw[0]})仍 0 命中")
            return []
        warnings.append(f"路线 {label} 多词 AND 组合 0 命中, 已自动降词重试({fb_kw[0]})")
    log(f"路线 {label}: 命中 {len(papers) or 0} 篇")
    return papers or []


def fetch_hn(keywords, hn_window, warnings, stats):
    """HN Algolia 检索: 返回 {arxiv_id: {points, comments, url, title}} 。
    HN query 为全词 AND 语义, 故最多取前 2 个词降低 0 命中风险。"""
    query = " ".join(keywords[:2])
    since = int((datetime.now(timezone.utc) - timedelta(days=hn_window)).timestamp())
    url = (f"{HN_API}?query={urllib.parse.quote(query)}&tags=story"
           f"&numericFilters=created_at_i%3E{since}&hitsPerPage=50")
    text = http_get(url)
    stats["hn_requests"] += 1
    if text is None:
        warnings.append("HN 热度路网络失败, 本次无热度信号(不影响 arXiv 主结果)")
        return {}
    try:
        data = json.loads(text)
    except json.JSONDecodeError:
        warnings.append("HN 热度路响应解析失败, 本次无热度信号")
        return {}
    hits = data.get("hits", [])
    log(f"路线 hn-heat: HN 检索命中 {len(hits)} 条 story")
    hn_map = {}
    for h in hits:
        u = h.get("url") or ""
        pid = base_arxiv_id(u)
        if not pid:
            continue
        cur = hn_map.get(pid)
        pts = h.get("points") or 0
        if cur is None or pts > cur["points"]:
            hn_map[pid] = {
                "points": pts,
                "comments": h.get("num_comments") or 0,
                "url": f"https://news.ycombinator.com/item?id={h.get('objectID', '')}",
                "story_title": clean_text(h.get("title") or ""),
            }
    log(f"路线 hn-heat: 其中 {len(hn_map)} 条指向 arXiv 论文")
    return hn_map


# ---------------- 评分三维 ----------------

def score_relevance(p, keywords):
    """相关度: 词命中 title(3)/categories(2)/abstract(2), 归一 0-1。"""
    title = p.get("title", "").lower()
    abstract = p.get("summary", "").lower()
    cats = " ".join(p.get("categories", [])).lower()
    total = 0.0
    for kw in keywords:
        if kw in title:
            total += 3
        elif kw in cats:
            total += 2
        elif kw in abstract:
            total += 2
    return min(1.0, total / (len(keywords) * 3)) if keywords else 0.0


def score_freshness(days_since_pub):
    """新鲜度: 按 published 距今天数分段线性衰减, 2 年以上归零。"""
    if days_since_pub is None:
        return 0.0
    if days_since_pub <= 7:
        return 1.0
    if days_since_pub <= 30:
        return 1.0 - 0.15 * (days_since_pub - 7) / 23.0
    if days_since_pub <= 90:
        return 0.85 - 0.25 * (days_since_pub - 30) / 60.0
    if days_since_pub <= 365:
        return 0.60 - 0.25 * (days_since_pub - 90) / 275.0
    if days_since_pub <= 730:
        return 0.35 - 0.35 * (days_since_pub - 365) / 365.0
    return 0.0


def score_hn_heat(hn):
    """HN 热度: 加成制。points 为主(0.7), 评论数为辅(0.3), 300 分封顶。"""
    if not hn:
        return 0.0
    pts = min(1.0, math.log10(hn["points"] + 1) / math.log10(300))
    cmts = min(1.0, math.log10(hn["comments"] + 1) / math.log10(150))
    return round(0.7 * pts + 0.3 * cmts, 3)


def score_paper(p, keywords, weights, routes_hit):
    """综合评分, 返回 (总分, 分解)。多路命中加成相关度 15%。"""
    w_rel, w_fr, w_hn = weights
    rel = score_relevance(p, keywords)
    if len(routes_hit) >= 2:
        rel = min(1.0, rel * 1.15)
    fr = score_freshness(p.get("_days_pub"))
    hn_raw = score_hn_heat(p.get("hn"))
    breakdown = {
        "relevance":  {"raw": round(rel, 3), "weighted": round(rel * w_rel, 1)},
        "freshness":  {"raw": round(fr, 3), "weighted": round(fr * w_fr, 1)},
        "hn_heat":    {"raw": hn_raw, "weighted": round(hn_raw * w_hn, 1)},
    }
    return round(sum(v["weighted"] for v in breakdown.values()), 1), breakdown


def parse_iso(s):
    if not s:
        return None
    try:
        return datetime.strptime(s[:19], "%Y-%m-%dT%H:%M:%S").replace(tzinfo=timezone.utc)
    except ValueError:
        return None


def main():
    if hasattr(sys.stdout, "reconfigure"):
        sys.stdout.reconfigure(encoding="utf-8")
        sys.stderr.reconfigure(encoding="utf-8")

    p = argparse.ArgumentParser(description="arXiv 文章私人定制: 多路抓取 + HN 热度 + 三维评分")
    p.add_argument("--topic", required=True, help="主题搜索词, 逗号分隔 1-3 个核心词, 如 \"llm, inference\"")
    p.add_argument("--cat", default="", help="arXiv 分类过滤, 如 cs.CL / cs.CR (可选)")
    p.add_argument("--days", type=int, default=90, help="时间窗: 仅保留最近 N 天提交的论文, 0=不限 (默认 90)")
    p.add_argument("--limit", type=int, default=25, help="每路抓取数量 (默认 25)")
    p.add_argument("--top", type=int, default=10, help="最终推荐数量 (默认 10)")
    p.add_argument("--preset", choices=list(PRESETS.keys()), default="balanced",
                   help="评分权重预设: balanced 均衡 / fresh 追新 / classic 经典影响力 (默认 balanced)")
    p.add_argument("--no-hn", action="store_true", help="关闭 Hacker News 热度路线")
    p.add_argument("--hn-window", type=int, default=180,
                   help="HN 检索回看天数 (默认 180; classic 场景建议 730)")
    p.add_argument("--out", default="", help="结果 JSON 落盘路径 (可选; 缺省仅输出 stdout)")
    args = p.parse_args()

    keywords = split_keywords(args.topic)
    if not keywords:
        log("错误: --topic 未提供有效搜索词")
        sys.exit(1)
    cat = args.cat.strip()
    args.limit = max(1, min(args.limit, 100))
    weights = PRESETS[args.preset]

    now = datetime.now(timezone.utc)
    hn_enabled = not args.no_hn

    log(f"主题词: {keywords} | 分类: {cat or '不限'} | 时间窗: "
        f"{'不限' if args.days == 0 else str(args.days) + ' 天'} | 预设: {args.preset} | HN 热度路: {'开' if hn_enabled else '关'}")

    warnings = []
    stats = {"arxiv_requests": 0, "hn_requests": 0, "hn_matched": 0, "hn_boost_added": 0}
    pool = {}  # arxiv_id -> paper dict (附 _routes / hn)
    routes = [
        ("relevance", {"max_results": args.limit, "sortBy": "relevance"}),
        ("latest-submit", {"max_results": args.limit, "sortBy": "submittedDate"}),
        ("recent-update", {"max_results": args.limit, "sortBy": "lastUpdatedDate"}),
    ]
    for label, params in routes:
        for paper in arxiv_route(label, params, keywords, cat, warnings, stats):
            pid = paper["arxiv_id"]
            if pid in pool:
                pool[pid]["_routes"].append(label)
            else:
                paper["_routes"] = [label]
                pool[pid] = paper

    # ---- HN 热度路 ----
    hn_map = {}
    if hn_enabled:
        hn_map = fetch_hn(keywords, args.hn_window, warnings, stats)
        matched = 0
        for pid, h in hn_map.items():
            if pid in pool:
                pool[pid]["hn"] = h
                pool[pid]["_routes"].append("hn-heat")
                matched += 1
        stats["hn_matched"] = matched
        # HN 独有热点论文: 按 points 取前 10 篇, id_list 批量回捞
        boost_ids = [pid for pid in hn_map if pid not in pool]
        boost_ids.sort(key=lambda x: -hn_map[x]["points"])
        boost_ids = boost_ids[:10]
        if boost_ids:
            url = f"{ARXIV_API}?id_list={urllib.parse.quote(','.join(boost_ids))}&max_results=20"
            text = arxiv_get(url)
            stats["arxiv_requests"] += 1
            if text:
                papers = parse_entries(text)
                added = 0
                for paper in (papers or []):
                    pid = paper["arxiv_id"]
                    if pid in hn_map and pid not in pool:
                        paper["_routes"] = ["hn-boost"]
                        paper["hn"] = hn_map[pid]
                        pool[pid] = paper
                        added += 1
                stats["hn_boost_added"] = added
                log(f"路线 hn-boost: HN 独有热点回捞 {added} 篇加入候选池")

    if not pool:
        log("未获取到任何论文")
        result = {
            "meta": {"topic": args.topic, "keywords": keywords, "cat": cat, "preset": args.preset,
                     "days": args.days, "hn_enabled": hn_enabled, "generated_at": now.strftime("%Y-%m-%dT%H:%M:%SZ"),
                     **stats, "degraded": bool(warnings), "warnings": warnings,
                     "candidates": 0, "scored": 0,
                     "weights": dict(zip(["relevance", "freshness", "hn_heat"], weights))},
            "results": [],
        }
        emit(result, args.out)
        sys.exit(1)

    # ---- 时间窗过滤 + 评分 ----
    scored = []
    for paper in pool.values():
        pub = parse_iso(paper.get("published"))
        d_pub = max(0, (now - pub).days) if pub else None
        paper["_days_pub"] = d_pub
        if args.days > 0 and (d_pub is None or d_pub > args.days):
            continue
        total, breakdown = score_paper(paper, keywords, weights, paper["_routes"])
        hn = paper.get("hn")
        scored.append({
            "arxiv_id": paper["arxiv_id"],
            "title": paper["title"],
            "url": paper["url_abs"],
            "url_pdf": paper["url_pdf"],
            "summary": paper["summary"],
            "authors": paper["authors"],
            "published": paper["published"],
            "updated": paper["updated"],
            "days_since_published": d_pub,
            "categories": paper["categories"],
            "comment": paper["comment"],
            "hn": hn,
            "matched_routes": paper["_routes"],
            "score": total,
            "score_breakdown": breakdown,
        })

    scored.sort(key=lambda x: (-x["score"], -(x["hn"]["points"] if x["hn"] else 0),
                               -(x["days_since_published"] if x["days_since_published"] is not None else 99999)))
    for i, item in enumerate(scored[:args.top], 1):
        item["rank"] = i

    filtered_note = len(pool) - len(scored)
    if filtered_note > 0:
        log(f"时间窗过滤剔除 {filtered_note} 篇, 进入评分 {len(scored)} 篇")

    result = {
        "meta": {"topic": args.topic, "keywords": keywords, "cat": cat, "preset": args.preset,
                 "days": args.days, "hn_enabled": hn_enabled, "generated_at": now.strftime("%Y-%m-%dT%H:%M:%SZ"),
                 **stats, "degraded": bool(warnings), "warnings": warnings,
                 "candidates": len(pool), "scored": len(scored),
                 "weights": dict(zip(["relevance", "freshness", "hn_heat"], weights))},
        "results": scored[:args.top],
    }
    emit(result, args.out)
    if warnings:
        log(f"注意: 本次含 {len(warnings)} 条告警, 见 meta.warnings")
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
