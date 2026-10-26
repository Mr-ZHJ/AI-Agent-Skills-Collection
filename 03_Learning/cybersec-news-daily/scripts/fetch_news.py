#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""fetch_news.py — 网络安全热点每日推送：多源 RSS 聚合 + 去重聚类 + 四维评分

用法示例:
    python fetch_news.py                          # 默认: 6 源, 近48小时, TOP10, brief 预设
    python fetch_news.py --preset hotspot         # 热点导向(热点词权重高)
    python fetch_news.py --lang cn                # 仅中文源内容
    python fetch_news.py --sources freebuf,anquanke,cisa   # 自定义源(可含可选源 cisa)
    python fetch_news.py --keywords "反诈, 基站" --out daily.json

设计要点:
- 零第三方依赖(urllib + xml.etree + difflib 均为标准库), 无需 API Key
- 单源失败不阻断: 跳过并记入 warnings; 全部失败退出码 1
- 跨源同题聚类(difflib 标题相似度): 去重 + 多源覆盖加分(交叉验证信号)
- 每源配额(默认每源最多占 TOP 的 1/3), 保证来源多样性
- 时间窗不足时自动放宽(如实记录 meta.auto_extended), 保证凑满 TOP N
- stdout 输出纯净 JSON(utf-8); 进度日志走 stderr

退出码: 0=成功(含降级)  1=全部源失败或无任何条目
"""

import argparse
import difflib
import html
import json
import re
import sys
import time
import urllib.request
from datetime import datetime, timedelta, timezone
from email.utils import parsedate_to_datetime
import xml.etree.ElementTree as ET

LOG_PREFIX = "[fetch_news]"
UA = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0 Safari/537.36"
SRC_TIMEOUT = 15

# ---------------- 数据源注册表 ----------------
# (id, 显示名, url, 语言, 源权重 0-1, 默认启用)
SOURCES = [
    # 2026-10 实测: freebuf RSS 被阿里云 WAF 拦截(返回 HTML 挑战页而非 XML), 默认关闭;
    # 站点恢复后把末尾 True 改回即可, 也可临时用 --sources freebuf 手动启用。
    ("freebuf",     "FreeBuf",              "https://www.freebuf.com/feed",                 "cn", 0.55, False),
    ("anquanke",    "安全客",               "https://api.anquanke.com/data/v1/rss",         "cn", 0.55, True),
    ("xz",          "先知社区",             "https://xz.aliyun.com/feed",                   "cn", 0.40, True),
    ("nsfocus",     "绿盟博客",             "https://blog.nsfocus.net/feed/",               "cn", 0.45, True),
    ("sans",        "SANS ISC",             "https://isc.sans.edu/rssfeed.xml",             "en", 0.50, True),
    ("darkreading", "DarkReading",          "https://www.darkreading.com/rss.xml",          "en", 0.50, True),
    ("hnrss",       "HackerNews-Security",  "https://hnrss.org/newest?q=security",          "en", 0.60, True),
    # 可选源(默认关闭): CISA 官方公告, 权威但单次约 5.7MB, 拉取较慢
    ("cisa",        "CISA Advisories",      "https://www.cisa.gov/cybersecurity-advisories/all.xml", "en", 0.70, False),
]
SOURCE_MAP = {s[0]: s for s in SOURCES}
DEFAULT_IDS = [s[0] for s in SOURCES if s[5]]

# 热点关键词表: (词, 权重)  严重词 2 分, 一般词 1 分; 中英等效
HOT_KEYWORDS = [
    ("勒索", 2), ("ransomware", 2), ("数据泄露", 2), ("breach", 2),
    ("零日", 2), ("zero-day", 2), ("0day", 2), ("在野", 2), ("actively exploited", 2),
    ("supply chain", 2), ("供应链", 2), ("apt", 2), ("国家级", 2), ("nation-state", 2),
    ("cve-", 2), ("远程代码执行", 2), ("rce", 2), ("critical vuln", 2),
    ("诈骗", 1), ("fraud", 1), ("phishing", 1), ("钓鱼", 1),
    ("后门", 1), ("backdoor", 1), ("botnet", 1), ("僵尸网络", 1), ("ddos", 1),
    ("恶意软件", 1), ("malware", 1), ("木马", 1), ("漏洞", 1), ("vulnerab", 1),
    ("exploit", 1), ("攻击", 1), ("attack", 1), ("关键信息基础设施", 1),
    ("预警", 1), ("advisory", 1), ("unauth", 1), ("未授权", 1), ("勒索软件", 2),
]

# 评分权重预设: (keyword, freshness, coverage, source_w)
PRESETS = {
    "brief":   (30, 35, 20, 15),   # 要闻导向: 多源交叉验证 + 源权威度优先
    "hotspot": (45, 30, 15, 10),   # 热点导向: 热点关键词优先
}

TAG_RE = re.compile(r"<[^>]+>")
WS_RE = re.compile(r"\s+")
NORM_RE = re.compile(r"[^\w\u4e00-\u9fff]+")


def log(msg):
    sys.stderr.write(f"{LOG_PREFIX} {msg}\n")


def http_get(url, timeout=SRC_TIMEOUT):
    """GET 返回文本; 失败重试一次(间隔 2s), 两次均失败返回 None。"""
    req = urllib.request.Request(url, headers={"User-Agent": UA})
    for attempt in (1, 2):
        try:
            with urllib.request.urlopen(req, timeout=timeout) as resp:
                return resp.read().decode("utf-8", errors="replace")
        except Exception as e:  # 网络/HTTP/解码任何错误统一重试
            log(f"获取失败({attempt}/2) {url[:60]}...: {type(e).__name__}")
            if attempt == 1:
                time.sleep(2)
    return None


def clean_text(s):
    """去标签 + HTML 实体解码(两次: 部分源存在双重转义) + 空白归一。"""
    txt = TAG_RE.sub(" ", s or "")
    return WS_RE.sub(" ", html.unescape(html.unescape(txt))).strip()


def parse_date(s):
    """尽力解析 RFC822 / ISO8601 日期, 失败返回 None。"""
    if not s:
        return None
    s = s.strip()
    try:
        return parsedate_to_datetime(s).astimezone(timezone.utc)  # RFC822 (RSS)
    except (TypeError, ValueError):
        pass
    for fmt in ("%Y-%m-%dT%H:%M:%S%z", "%Y-%m-%dT%H:%M:%SZ", "%Y-%m-%dT%H:%M:%S+08:00",
                "%Y-%m-%dT%H:%M:%S+00:00", "%Y-%m-%dT%H:%M:%S.%fZ"):
        try:
            dt = datetime.strptime(s[:26], fmt)
            if dt.tzinfo is None:
                dt = dt.replace(tzinfo=timezone.utc)
            return dt.astimezone(timezone.utc)
        except ValueError:
            continue
    return None


def parse_feed(xml_text, max_items=30):
    """解析 RSS 2.0 / Atom / RDF, 统一返回条目列表。解析失败返回 None。"""
    try:
        root = ET.fromstring(xml_text)
    except ET.ParseError as e:
        log(f"XML 解析失败: {e}")
        return None
    items = []

    def pick(parent, path):
        el = parent.find(path)
        return el.text if el is not None and el.text else ""

    ns = ""
    if root.tag.startswith("{"):  # Atom: {http://www.w3.org/2005/Atom}feed
        ns = root.tag.split("}")[0] + "}"
    # RSS 2.0: channel/item
    for it in root.iter("item"):
        d = parse_date(pick(it, "pubDate") or pick(it, "date"))
        desc = pick(it, "description")
        items.append({"title": clean_text(pick(it, "title")),
                      "link": pick(it, "link").strip(),
                      "summary": clean_text(desc)[:600],
                      "published": d})
        if len(items) >= max_items:
            return items
    # Atom: entry
    for it in root.iter(f"{ns}entry"):
        link = ""
        for l in it.findall(f"{ns}link"):
            if l.get("href"):
                link = l.get("href").strip()
                break
        if not link:
            link = pick(it, f"{ns}link")
        d = parse_date(pick(it, f"{ns}published") or pick(it, f"{ns}updated"))
        items.append({"title": clean_text(pick(it, f"{ns}title")),
                      "link": link,
                      "summary": clean_text(pick(it, f"{ns}summary")
                                            or pick(it, f"{ns}content"))[:600],
                      "published": d})
        if len(items) >= max_items:
            return items
    # RDF (RSS1.0): rdf:RDF 下的 item 已被上面 root.iter("item") 捕获
    return items


def norm_title(t):
    """标题归一化(去标点/空白, 小写)用于相似度聚类。"""
    return NORM_RE.sub("", (t or "").lower())


def title_similar(a, b):
    """同题判定: 归一化子串包含 / 序列相似度 / 词集合 Jaccard 三择一命中。"""
    na, nb = norm_title(a), norm_title(b)
    if not na or not nb:
        return False
    short, long_ = (na, nb) if len(na) <= len(nb) else (nb, na)
    if len(short) >= 12 and short in long_:  # 短标题被含于长标题
        return True
    if difflib.SequenceMatcher(None, na, nb).ratio() >= 0.62:
        return True
    # 词级 Jaccard: 应对同词不同序(英文标题调序/重写), 中文整串连贯对其无效
    wa, wb = set(re.findall(r"[a-z0-9]+", a.lower())), set(re.findall(r"[a-z0-9]+", b.lower()))
    if len(wa) >= 3 and len(wb) >= 3:
        if len(wa & wb) / len(wa | wb) >= 0.5:
            return True
    return False


def keyword_score(title, extra_keywords):
    """热点词命中分: 严重词2/一般词1, 4 分封顶归一。"""
    t = title.lower()
    hits = 0
    for kw, w in HOT_KEYWORDS:
        if kw in t:
            hits += w
    for kw in extra_keywords:
        if kw and kw.lower() in t:
            hits += 2
    return min(1.0, hits / 4.0), hits


def freshness_score(age_hours):
    """新鲜度: 6h 内满分, 48h 线性衰减, 无日期记 0.5(中性)。"""
    if age_hours is None:
        return 0.5
    if age_hours <= 6:
        return 1.0
    if age_hours <= 48:
        return 1.0 - 0.42 * (age_hours - 6) / 42.0
    if age_hours <= 96:
        return max(0.15, 0.58 - 0.43 * (age_hours - 48) / 48.0)
    return 0.15


def main():
    if hasattr(sys.stdout, "reconfigure"):
        sys.stdout.reconfigure(encoding="utf-8")
        sys.stderr.reconfigure(encoding="utf-8")

    p = argparse.ArgumentParser(description="网络安全热点每日推送: 多源RSS聚合+去重聚类+四维评分")
    p.add_argument("--hours", type=int, default=48, help="时间窗: 仅保留最近 N 小时(默认 48, 不足自动放宽)")
    p.add_argument("--top", type=int, default=10, help="最终推送条数(默认 10)")
    p.add_argument("--preset", choices=list(PRESETS.keys()), default="brief",
                   help="评分预设: brief 要闻导向(默认) / hotspot 热点导向")
    p.add_argument("--lang", choices=["all", "cn", "en"], default="all", help="内容语言过滤(默认 all)")
    p.add_argument("--sources", default="",
                   help="自定义源 id 列表(逗号分隔), 如 \"freebuf,anquanke,cisa\"; 缺省用 6 个默认源")
    p.add_argument("--keywords", default="", help="额外关注词(逗号分隔), 命中按严重词计分, 如 \"反诈, 基站\"")
    p.add_argument("--quota", type=int, default=3, help="每源最多占 TOP 的条数(默认 3, 保多样性)")
    p.add_argument("--out", default="", help="结果 JSON 落盘路径(默认仅 stdout)")
    args = p.parse_args()

    # 解析源列表
    if args.sources:
        ids = [s.strip() for s in args.sources.split(",") if s.strip()]
        unknown = [i for i in ids if i not in SOURCE_MAP]
        if unknown:
            log(f"错误: 未知的源 id: {unknown}; 可用: {list(SOURCE_MAP.keys())}")
            sys.exit(1)
        sel = [SOURCE_MAP[i] for i in ids]
    else:
        sel = [SOURCE_MAP[i] for i in DEFAULT_IDS]
    extra_kws = [k.strip() for k in args.keywords.split(",") if k.strip()]
    weights = PRESETS[args.preset]
    now = datetime.now(timezone.utc)

    log(f"源 {len(sel)} 个: {[s[1] for s in sel]} | 时间窗 {args.hours}h | 预设 {args.preset} | "
        f"语言 {args.lang} | 额外关注词: {extra_kws or '无'}")

    # ---- 抓取全部源 ----
    all_items = []
    online, failed = [], []
    for sid, name, url, lang, sw, _ in sel:
        t0 = time.time()
        text = http_get(url)
        if text is None:
            failed.append(name)
            continue
        items = parse_feed(text)
        if items is None:
            failed.append(name)
            continue
        for it in items:
            it["source_id"], it["source"], it["lang"], it["source_w"] = sid, name, lang, sw
        all_items.extend(items)
        online.append(name)
        log(f"源 {name}: {len(items)} 条 ({time.time()-t0:.1f}s)")

    if not all_items:
        log("全部源失败或无条目")
        result = {"meta": {"generated_at": now.strftime("%Y-%m-%dT%H:%M:%SZ"),
                           "sources_online": online, "sources_failed": failed,
                           "items": 0, "clusters": 0, "auto_extended": False,
                           "preset": args.preset, "hours": args.hours,
                           "weights": dict(zip(["keyword", "freshness", "coverage", "source_w"], weights)),
                           "degraded": True,
                           "warnings": [f"源 {n} 获取/解析失败" for n in failed] or ["无可用条目"]},
                  "results": []}
        emit(result, args.out)
        sys.exit(1)

    # ---- 语言过滤 ----
    if args.lang != "all":
        all_items = [i for i in all_items if i["lang"] == args.lang]

    # ---- 标题相似度聚类(跨源去重 + 覆盖统计) ----
    clusters = []  # 每簇: {"items": [...], "sources": set}
    for it in all_items:
        placed = False
        for cl in clusters:
            if title_similar(it["title"], cl["items"][0]["title"]):
                cl["items"].append(it)
                placed = True
                break
        if not placed:
            clusters.append({"items": [it]})
    log(f"条目 {len(all_items)} 条聚为 {len(clusters)} 簇")

    # ---- 时间窗过滤(簇内全部超窗才剔除; 不足自动放宽) ----
    def in_window(cl):
        return any(i["published"] and (now - i["published"]) <= timedelta(hours=args.hours) for i in cl["items"])

    def newest_age(cl):
        ages = [(now - i["published"]).total_seconds() for i in cl["items"] if i["published"]]
        return min(ages) if ages else 9e15

    fresh_clusters = [c for c in clusters if in_window(c)]
    auto_extended = False
    if len(fresh_clusters) < args.top * 2:  # 整体候选不足时放宽, 保证凑满 TOP N
        rest = [c for c in clusters if c not in fresh_clusters]
        rest.sort(key=newest_age)
        keep = [c for c in rest if newest_age(c) < 9e15][: max(0, args.top * 2 - len(fresh_clusters))]
        if keep:
            fresh_clusters.extend(keep)
            auto_extended = True
            log(f"时间窗内簇不足({len(fresh_clusters)-len(keep)}), 已自动放宽补充 {len(keep)} 簇")

    # 每源保底: 窗口内无代表条目的在线源, 从窗口外取最近 2 簇补入
    # (保证每源至少有代表进池; 保底条目新鲜度低分数靠后, 仅多样性需要时入选)
    in_pool_srcs = set()
    for cl in fresh_clusters:
        in_pool_srcs |= {i["source"] for i in cl["items"]}
    rest = [c for c in clusters if c not in fresh_clusters]
    floor_sources = []
    online_names = [s[1] for s in sel if s[1] in online]
    for name in online_names:
        if name in in_pool_srcs:
            continue
        src_rest = [c for c in rest if any(i["source"] == name for i in c["items"])]
        src_rest.sort(key=newest_age)
        take = [c for c in src_rest if newest_age(c) < 9e15][:2]
        if take:
            fresh_clusters.extend(take)
            in_pool_srcs.add(name)
            floor_sources.append(name)
            log(f"源 {name} 窗口内无条目, 已取最近 {len(take)} 簇保底入池")
    pool = fresh_clusters if fresh_clusters else clusters

    # ---- 逐簇评分 ----
    scored = []
    for cl in pool:
        # 代表条目: 源权重最高优先, 平手取中文(阅读友好), 再平手取报道时间最近
        def rep_key(i):
            age = (now - i["published"]).total_seconds() if i["published"] else 9e15
            return (-i["source_w"], 0 if i["lang"] == "cn" else 1, age)
        rep = sorted(cl["items"], key=rep_key)[0]
        ages = [(now - i["published"]).total_seconds() / 3600 for i in cl["items"] if i["published"]]
        age_h = min(ages) if ages else None  # 簇内最近一次被报道的时间
        src_count = len({i["source"] for i in cl["items"]})
        cov = min(1.0, (src_count - 1) * 0.5) if src_count > 1 else 0.0  # 双源0.5/三源1.0
        kw_raw, kw_hits = keyword_score(rep["title"], extra_kws)
        fr = freshness_score(age_h)
        sw = rep["source_w"]
        breakdown = {
            "keyword":  {"raw": round(kw_raw, 3), "weighted": round(kw_raw * weights[0], 1)},
            "freshness": {"raw": round(fr, 3), "weighted": round(fr * weights[1], 1)},
            "coverage": {"raw": round(cov, 3), "weighted": round(cov * weights[2], 1)},
            "source_w": {"raw": round(sw, 3), "weighted": round(sw * weights[3], 1)},
        }
        total = round(sum(v["weighted"] for v in breakdown.values()), 1)
        scored.append({
            "title": rep["title"], "link": rep["link"],
            "source": rep["source"], "source_id": rep["source_id"],
            "lang": rep["lang"],
            "published": rep["published"].strftime("%Y-%m-%dT%H:%M:%SZ") if rep["published"] else "",
            "age_hours": round(age_h, 1) if age_h is not None else None,
            "summary": rep["summary"],
            "covered_by": sorted({i["source"] for i in cl["items"]}),
            "keyword_hits": kw_hits,
            "score": total, "score_breakdown": breakdown,
        })

    scored.sort(key=lambda x: (-x["score"], x["age_hours"] if x["age_hours"] is not None else 9e9))

    # ---- 每源配额(TOP N 优先于多样性: 配额用尽后回填凑满) ----
    final, used, quota_relaxed = [], {}, False
    for s in scored:
        if len(final) >= args.top:
            break
        if used.get(s["source"], 0) >= args.quota:
            continue
        used[s["source"]] = used.get(s["source"], 0) + 1
        final.append(s)
    if len(final) < args.top:  # 配额阻断或候选不足导致不满额: 回填("未出现源优先于已出现源", 保多样性)
        before = len(final)
        seen_sources = {s["source"] for s in final}
        remaining = [s for s in scored if s not in final]
        unseen = [s for s in remaining if s["source"] not in seen_sources]
        blocked = [s for s in remaining if s["source"] in seen_sources]
        for s in unseen + blocked:
            if len(final) >= args.top:
                break
            final.append(s)
        quota_relaxed = len(final) > before  # 仅当回填确实补入新条目才标记
        if quota_relaxed:
            log(f"配额/候选不足, 已回填 {len(final) - before} 条至 {len(final)} 条(新源优先)")
    final.sort(key=lambda x: -x["score"])
    for i, item in enumerate(final, 1):
        item["rank"] = i

    result = {"meta": {"generated_at": now.strftime("%Y-%m-%dT%H:%M:%SZ"),
                       "sources_online": online, "sources_failed": failed,
                       "items": len(all_items), "clusters": len(clusters),
                       "pool": len(pool), "auto_extended": auto_extended,
                       "preset": args.preset, "hours": args.hours, "lang": args.lang,
                       "weights": dict(zip(["keyword", "freshness", "coverage", "source_w"], weights)),
                       "degraded": bool(failed), "quota_relaxed": quota_relaxed,
                       "floor_sources": floor_sources,
                       "warnings": ([f"源 {n} 获取/解析失败, 已跳过" for n in failed]
                                    + (["时间窗内条目不足, 已自动放宽补充旧新闻"] if auto_extended else [])
                                    + ([f"源 {n} 时间窗内无条目, 已保底取最近旧闻入池" for n in floor_sources])
                                    + (["单源候选过多触发配额回填, 本次来源多样性受限"] if quota_relaxed else []))},
              "results": final}
    emit(result, args.out)
    if failed:
        log(f"注意: {len(failed)} 个源失败: {failed}")
    log(f"完成: 池 {len(pool)} 簇 -> TOP {len(final)} 条")
    sys.exit(0)


def emit(result, out_path):
    text = json.dumps(result, ensure_ascii=False, indent=2)
    if out_path:
        with open(out_path, "w", encoding="utf-8") as f:
            f.write(text)
        log(f"结果已写入: {out_path}")
    sys.stdout.write(text + "\n")


if __name__ == "__main__":
    main()
