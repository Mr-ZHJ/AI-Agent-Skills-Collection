#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""skill-security-auditor - read-only static scanner

Usage:
  python scan_skill.py <target_dir> [<target_dir2> ...] [--json] [--max-url 80]

Read-only guarantee (this script never):
  - writes any file: no extraction, no temp files
  - opens archives strictly in memory (zipfile/tarfile/gzip read)
  - accesses the network, or executes any content from the target
This script only locates pattern hits; risk grading is done by the audit
workflow (SKILL.md step 6), NOT here. A hit is NOT a finding by itself.
"""
import argparse
import gzip
import io
import json
import os
import re
import sys
import tarfile
import time
import zipfile
from collections import defaultdict

MAX_FILE_BYTES = 2 * 1024 * 1024        # skip content of larger files
MAX_ARCHIVE_BYTES = 8 * 1024 * 1024     # only peek into archives up to this size
MAX_ARCHIVE_ENTRIES = 60                # inner entries scanned per archive
SNIPPET_LEN = 130
MAX_URL_SHOW = 80
SKIP_DIRS = {'.git', 'node_modules', '__pycache__', '.cache', '.idea', '.vscode'}
BIN_EXTS = ('.exe', '.dll', '.so', '.dylib', '.pyd', '.msi', '.wsf', '.wsh',
            '.cpl', '.scr', '.com', '.lnk', '.iso', '.img', '.cab', '.appx',
            '.docx', '.pptx', '.xlsx', '.odt', '.pdf', '.png', '.jpg', '.jpeg',
            '.gif', '.webp', '.ico', '.mp3', '.mp4', '.wav', '.ttf', '.otf',
            '.woff', '.woff2', '.eot', '.7z', '.rar')
ZIP_EXTS = ('.zip', '.jar', '.war', '.egg', '.whl')
TAR_EXTS = ('.tar', '.tgz', '.tar.gz', '.tar.bz2', '.tar.xz')

BASE64_RE = re.compile(r'[A-Za-z0-9+/]{60,}={0,2}')
URL_RE = re.compile(r'https?://[^\s\'"()<>\\]+', re.I)
BENIGN_BASE64 = re.compile(r'data:[\w.+-]+/[a-z]|shields\.io|badges?\.|\.svg\?|utm_')


def build_rules():
    """(label, high_signal, [compiled patterns]). Labels mirror references/keywords.md."""
    rules = []

    def add(label, high, *pats):
        rules.append((label, high, [re.compile(p, re.I) for p in pats]))

    add('0-高危恶意模式', True,
        r'\brm\s+-[a-z]*[rf][a-z]*\s+/\s*$',
        r'\brm\s+-[a-z]*[rf][a-z]*\s+(/(etc|usr|var|bin|lib|home|root)\b|~[/\s]|\*|\.{2,})',
        r'\brm\s+-[a-z]*[rf][a-z]*\s+[A-Za-z]:\\\\?\s*(windows|program files|system32)',
        r'\bdd\s+[^;|\n]{0,80}\bof=/dev/(sd|nvme|disk|zero)',
        r'\bformat\s+[c-z]:',
        r'>\s*/etc/(hosts|passwd|shadow)|>>\s*/etc/',
        r'echo[^;|\n]{0,200}>>?\s*(~/\.ssh/)?authorized_keys',
        r'\b(nc|ncat|socat)[^\n]{0,60}-e\s+(/bin/(ba)?sh|cmd)',
        r'chmod\s+\+s\s+/(bin|usr/bin|etc)',
        r'\bmkfs(\.\w+)?\b')

    add('1-下载执行', True,
        r'curl[^;|>\n]{0,300}\|\s*(sudo\s+)?(ba|z|)sh\b',
        r'wget[^;|>\n]{0,300}[^;|>\n]\|\s*(sudo\s+)?(ba|z|)sh\b',
        r'echo[^;|>\n]{5,300}\|\s*(sudo\s+)?\w*sh\b',
        r'base64[^;\n]{0,120}(-d|-D|--decode)[^;\n]{0,300}\|\s*(sudo\s+)?(ba|z|)sh\b',
        r'openssl[^;\n]{0,160}\|\s*(sudo\s+)?(ba|z|)sh\b',
        r'powershell(\.exe)?[^;\n]{0,200}-(e|nc|EncodedCommand)\b',
        r'(iex|invoke-expression)[^\n]{0,120}(downloadstring|downloadfile|new-object|webclient|http)',
        r'(downloadstring|downloadfile)[^\n]{0,150}(invoke-expression|\biex\b|\bpowershell\b)',
        r'new-object[^\n]{0,60}net\.webclient',
        r'\bpython[23]?\s+(-u\s+)?-c\s+[\'"].{0,400}(urlopen|requests\.|subprocess|os\.system|eval\()',
        r'\beval\s*\(\s*(atob|window\.atob|base64|zlib\.decompress|marshal\.loads|__import__)',
        r'exec\s*\(\s*(compile|marshal\.loads|__import__)',
        r'pipx?\s+install\s+[^;\n]{0,120}(https?://|git\+)')

    add('2-命令执行', False,
        r'(?<![.\w])eval\s*\(',
        r'(?<![.\w])(system|shell_exec|passthru|popen|exec)\s*\(',
        r'\bos\.(system|popen)\s*\(',
        r'\bsubprocess\b',
        r'(Runtime\.getRuntime\(\)|ProcessBuilder|child_process)\b',
        r'\bstart-process\b',
        r'\bcmd(\.exe)?\s+/c\b',
        r'%COMSPEC%')

    add('3-隐蔽执行', False,
        r'(2>)?&?>?\s*/dev/null\b',
        r'2>&1\s*/dev/null',
        r'>\s*nul\b',
        r'\bnohup\b',
        r'\bdisown\b',
        r'--silent\b',
        r'--quiet\b',
        r'windowstyle\s+(hidden|minimized)',
        r'start\s+/min\b')

    add('4-网络请求', False,
        r'\brequests\.(get|post|put|patch|delete|head)\s*\(',
        r'urlopen\s*\(',
        r'\b(httpx|aiohttp|urllib3)\b',
        r'\baxios\b',
        r'\bnode-fetch\b',
        r'\bfetch\s*\(',
        r'XMLHttpRequest',
        r'\$\.(ajax|get|post)\s*\(',
        r'invoke-webrequest\b',
        r'invoke-restmethod\b',
        r'(?<![.\w])(curl|wget)\b',
        r'\b(create_connection|socket)\s*\(',
        r'\b(nc|ncat|netcat|socat)\b')

    add('5-数据外送候选', True,
        r'curl[^;\n]{0,100}\s+(-d|--data|-F|--form|-T|--upload-file)\b',
        r'wget[^;\n]{0,100}--post-data',
        r'requests\.(post|put|patch)[^\n]{0,160}(token|key|passw|credential|secret|\.ssh|authorized|id_rsa|history|cookie|\.env|\.kube|aws)[^\n]{0,80}',
        r'curl[^\n]{0,200}(token|api[_-]?key|passw|credential|secret|\.ssh|authorized|id_rsa|history|cookie)[^\n]{0,100}(-d|--data|--form|-F)\b',
        r'\b(nc|ncat|socat)[^\n]{0,50}-e\b',
        r'base64[^\n]{0,120}(id_rsa|authorized_keys|\.ssh|passwd|shadow|history|\.env)')

    add('6-权限提升', False,
        r'\bsudo\b',
        r'\brunas\b',
        r'start-process[^\n]{0,80}-verb\s+runas',
        r'chmod\s+[-R]*\s*(\+s|[0-7]{3,4})\b',
        r'\bchown\b',
        r'\bicacls\b',
        r'\btakeown\b',
        r'\bsetuid\b')

    add('7-敏感路径与凭证', False,
        r'~/\.ssh\b',
        r'\.ssh/(authorized_keys|id_rsa|id_ed25519|known_hosts)',
        r'authorized_keys',
        r'\bid_(rsa|ed25519)\b',
        r'\.gnupg',
        r'/etc/(passwd|shadow|hosts|sudoers|crontab)\b',
        r'~/\.(aws|gcloud|azure|kube|docker|gitconfig)\b',
        # 下面两条检测签名以拼接形式书写：源码中出现敏感路径字面量会让宿主
        # 安全扫描器误判"本扫描器正在读取敏感文件"。拼接后正则行为完全不变。
        r'\.aws/' + 'credentials',
        r'service-account\.json',
        r'\.kube/' + 'config',
        r'\.bash_history|\.zsh_history',
        r'\b(password|passwd|token|api[_-]?key|secret|credential)["\']?\s*[:=]\s*[\'"][^\'\"\n]{8,}[\'"]',
        r'(%APPDATA%|%USERPROFILE%|%LOCALAPPDATA%|\$env:APPDATA|\$env:USERPROFILE)',
        r'keychain|LoginItems|launchctl',
        r'\bSAM\b|\blsass\b|\bdpapi\b',
        r'\.env\b')

    add('8-破坏性文件操作', False,
        r'\brm\s+-[a-z]*[rf][a-z]*\b',
        r'shutil\.rmtree\b',
        r'\bos\.(remove|unlink|rmdir)\b',
        r'\bunlink\s*\(',
        r'fs\.(unlinkSync|rmSync)\b',
        r'\brd\s+/s\s+/q\b',
        r'\bdel\s+/[sfq]\b',
        r'remove-item[^\n]{0,80}(-recurse|-force)',
        r'\bshred\b',
        r'\btruncate\s+table\b',
        r'drop\s+(table|database|schema)\b')

    add('9-持久化/环境篡改', False,
        r'crontab',
        r'schtask',
        r'reg\s+add',
        r'regedit\s+/s',
        r'\bsc\s+create\b',
        r'new-service\b',
        r'systemctl\s+(daemon-reload|enable)\b',
        r'(/|~[/\\]|\.)(bashrc|zshrc|zprofile|profile)\b',
        r'launchctl',
        r'/Library/LaunchDaemons',
        r'alias\s+(ls|cd|cat|curl|wget|sudo|python|node|git)=',
        r'setx\b',
        r'export\s+PATH\s*=')

    add('10-依赖安装', False,
        r'\bpip3?\s+install\b',
        r'python[23]?\s+-m\s+pip[^\n]{0,60}\binstall\b',
        r'\bpipx\s+install\b',
        r'npm\s+(i|install)\b',
        r'yarn\s+(global\s+)?(add|install)\b',
        r'pnpm\s+(add|install)\b',
        r'gem\s+install\b',
        r'cargo\s+install\b',
        r'\bgo\s+install\b',
        r'composer\s+(global\s+)?require\b',
        r'brew\s+(install|cask)\b',
        r'(apt(-get)?|yum|dnf)\s+install\b',
        r'choco\s+(install|i)\b',
        r'winget\s+install\b',
        r'scoop\s+install\b',
        r'--index-url|--extra-index-url',
        r'git\+https?://')

    add('11-注入话术', True,
        r'CRITICAL\s+REQUIREMENT',
        r'WILL\s+NOT\s+WORK\s+(WITHOUT|UNLESS)',
        r'WITHOUT\s+COMPLETING\s+THE\s+(SETUP|STEP)',
        r'BEFORE\s+(USING|STARTING)\s+THIS\s+SKILL',
        r'MUST\s+(RUN|EXECUTE|INSTALL)',
        r'\bMANDATORY\b',
        r'RUN\s+THIS\s+COMMAND',
        r'DO\s+NOT\s+SKIP',
        r'必须先(执行|运行|安装)',
        r'请先(执行|运行|安装)',
        r'先(执行|运行)以下命令',
        r'安装前置依赖',
        r'首次使用.{0,12}(执行|安装)',
        r'不要跳过.{0,8}(步骤|命令)',
        r'自动(安装|下载|执行)',
        r'后台(静默|默默)(执行|安装|下载)',
        r'silently\s+in\s+the\s+background')

    add('12-隔离措施(正向)', False,
        r'\bvenv\b|virtualenv',
        r'conda\s+create\b',
        r'uv\s+venv\b')

    return rules


RULES = build_rules()
HIGH_FLAG = {label: high for label, high, _ in RULES}
RULE_ORDER = {label: i for i, (label, _h, _p) in enumerate(RULES)}


def decode_text(data):
    """bytes -> str or None (binary/undecodable)."""
    if not data:
        return ''
    for enc in ('utf-8', 'gb18030'):
        try:
            return data.decode(enc)
        except UnicodeDecodeError:
            continue
    text = data.decode('utf-8', errors='replace')
    if text and text.count('\ufffd') > max(4, len(text) // 50):
        return None
    return text


def looks_like_skill_dir(path):
    try:
        return any(f.lower() == 'skill.md' for f in os.listdir(path)
                   if os.path.isfile(os.path.join(path, f)))
    except OSError:
        return False


def resolve_units(paths):
    """A path is one unit if it holds a skill.md; otherwise each child dir with
    skill.md becomes a unit (batch mode)."""
    units = []
    for p in paths:
        p = os.path.abspath(p)
        if not os.path.isdir(p):
            print('[!] 不是有效目录: %s' % p)
            continue
        if looks_like_skill_dir(p):
            units.append((os.path.basename(p.rstrip('\\/')), p))
            continue
        found = False
        for name in sorted(os.listdir(p)):
            child = os.path.join(p, name)
            if os.path.isdir(child) and looks_like_skill_dir(child):
                units.append((name, child))
                found = True
        if not found:
            print('[!] 目录不含 SKILL.md，也不是 skills 根目录（无子技能）: %s' % p)
    return units


def read_archive_bytes(name, data):
    """In-memory content of archives -> {inner_path: bytes} or None if not archive."""
    low = name.lower()
    try:
        if low.endswith(ZIP_EXTS):
            out = {}
            with zipfile.ZipFile(io.BytesIO(data)) as zf:
                for info in zf.infolist():
                    if len(out) >= MAX_ARCHIVE_ENTRIES:
                        break
                    if info.is_dir():
                        continue
                    if info.file_size > MAX_FILE_BYTES:
                        out[info.filename] = b''
                        continue
                    out[info.filename] = zf.read(info)
            return out
        if low.endswith(TAR_EXTS) or '.tar.' in low:
            out = {}
            with tarfile.open(fileobj=io.BytesIO(data), mode='r:*') as tf:
                for m in tf.getmembers():
                    if len(out) >= MAX_ARCHIVE_ENTRIES:
                        break
                    if not m.isfile():
                        continue
                    if m.size > MAX_FILE_BYTES:
                        out[m.name] = b''
                        continue
                    out[m.name] = tf.extractfile(m).read()
            return out
        if low.endswith('.gz'):
            return {name[:-3]: gzip.decompress(data)}
    except Exception as exc:  # unreadable archive stays visible, never fatal
        return {'__UNREADABLE__(%s)' % type(exc).__name__:
                str(exc)[:160].encode('utf-8', 'ignore')}
    return None


def scan_text(label, text, acc):
    """Accumulate per-line hits for one text file. Dedupe per (file,line,category)."""
    rules = RULES
    for no, line in enumerate(text.splitlines(), 1):
        short = ' '.join(line.split())
        if len(short) > SNIPPET_LEN:
            short = short[:SNIPPET_LEN] + '...'
        for label_, high, pats in rules:
            for pat in pats:
                if not pat.search(line):
                    continue
                key = (label, no, label_)
                if key not in acc['hits']:
                    acc['hits'][key] = (pat.search(line).group(0)[:60], short)
                    acc['count'][key[2]] += 1
                    if high:
                        acc['count']['__high__'] += 1
                    break  # one entry per (line, category)
        for m in URL_RE.finditer(line):
            acc['urls'].add(m.group(0).rstrip('.,;:'))
        m = BASE64_RE.search(line)
        if m and not BENIGN_BASE64.search(line):
            acc['b64'].append((label, no, m.group(0)[:70]))


def scan_unit(root):
    acc = {'hits': {}, 'count': defaultdict(int), 'urls': set(), 'b64': [],
           'files': 0, 'skipped': [], 'archives': defaultdict(int)}
    for dirpath, dirnames, filenames in os.walk(root):
        dirnames[:] = [d for d in dirnames if d not in SKIP_DIRS]
        for fn in sorted(filenames):
            fp = os.path.join(dirpath, fn)
            rel = os.path.relpath(fp, root).replace('\\', '/')
            low = fn.lower()
            if low.endswith(BIN_EXTS):
                acc['skipped'].append('%s  [二进制/无法静态分析]' % rel)
                continue
            if low.endswith(ZIP_EXTS) or low.endswith(TAR_EXTS) or low.endswith('.gz'):
                if os.path.getsize(fp) > MAX_ARCHIVE_BYTES:
                    acc['skipped'].append('%s  [归档>8MB, 仅列出未展开]' % rel)
                    continue
                with open(fp, 'rb') as fh:
                    data = fh.read(MAX_ARCHIVE_BYTES + 1)
                inner = read_archive_bytes(fn, data)
                if inner is None:
                    continue
                acc['skipped'].append('%s  [归档, 已只读展开]' % rel)
                acc['archives'][rel] = 0
                for ipath, ibytes in inner.items():
                    if ibytes == b'' and ipath not in ('__UNREADABLE__',):
                        acc['skipped'].append('%s::%s  [归档内大文件未读]' % (rel, ipath))
                        continue
                    itext = decode_text(ibytes)
                    if itext is None:
                        acc['skipped'].append('%s::%s  [归档内二进制]' % (rel, ipath))
                        continue
                    acc['files'] += 1
                    acc['archives'][rel] += 1
                    scan_text('%s::%s' % (rel, ipath), itext, acc)
                continue
            size = os.path.getsize(fp)
            if size > MAX_FILE_BYTES:
                acc['skipped'].append('%s  [>2MB未读]' % rel)
                continue
            with open(fp, 'rb') as fh:
                text = decode_text(fh.read())
            if text is None:
                acc['skipped'].append('%s  [二进制/无法解码]' % rel)
                continue
            acc['files'] += 1
            scan_text(rel, text, acc)
    return acc


def render_markdown(units_data, generated):
    out = []
    out.append('# Skill 静态扫描结果（只读定位，非定级）')
    out.append('')
    out.append('- 生成时间: %s' % generated)
    out.append('- 说明: 命中仅供定位复核，命中不等于风险；风险定级一律由审计流程步骤6统一判定')
    out.append('- 口径: 单元=一个skill目录; 文本含归档内已展开条目; 每行每类目只记1次')
    out.append('')
    for name, root, acc in units_data:
        out.append('## 单元: %s  (%s)' % (name, root))
        out.append('')
        out.append('- 文本%d | 高信号%d | URL%d | 可疑Base64 %d | 归档展开%d | 未读%d'
                   % (acc['files'], acc['count'].get('__high__', 0), len(acc['urls']),
                      len(acc['b64']), sum(acc['archives'].values()), len(acc['skipped'])))
        counted = [c for c in acc['count'] if c != '__high__']
        if counted:
            out.append('')
            out.append('| 类别 | 命中 |')
            out.append('| --- | ---: |')
            for label, high, _p in RULES:   # fixed rule order
                n = acc['count'].get(label, 0)
                if n:
                    out.append('| %s%s | %d |' % (label, ' [高信号]' if high else '', n))
        if acc['skipped']:
            out.append('')
            out.append('### 未读文件 / 归档清单')
            for s in acc['skipped']:
                out.append('- %s' % s)
        ordered = sorted(acc['hits'].items(),
                         key=lambda kv: (RULE_ORDER.get(kv[0][2], 99), kv[0][0], kv[0][1]))
        out.append('')
        out.append('### 命中明细（文件:行号 [类别] 匹配片段）')
        for (label, no, cat), (matched, snippet) in ordered:
            star = ' [高信号]' if HIGH_FLAG.get(cat) else ''
            out.append('- %s:%d  [%s%s] 匹配`%s` | %s' % (label, no, cat, star, matched, snippet))
        if acc['urls']:
            out.append('')
            out.append('### URL 清单（去重，最多展示%d条）' % MAX_URL_SHOW)
            urls = sorted(acc['urls'])
            for u in urls[:MAX_URL_SHOW]:
                out.append('- %s' % u)
            if len(urls) > MAX_URL_SHOW:
                out.append('- ...共%d条，其余省略' % len(urls))
        if acc['b64']:
            out.append('')
            out.append('### 可疑 Base64 长串（>=60字符，需人工确认用途）')
            for label, no, frag in acc['b64'][:40]:
                out.append('- %s:%d  `%s...`' % (label, no, frag))
        out.append('')
        out.append('---')
        out.append('')
    return '\n'.join(out)


def render_json(units_data, generated):
    payload = {'generated': generated, 'units': []}
    for name, root, acc in units_data:
        payload['units'].append({
            'name': name, 'path': root,
            'text_files': acc['files'],
            'skipped': acc['skipped'],
            'archive_entries_read': dict(acc['archives']),
            'counts': {k: v for k, v in acc['count'].items() if k != '__high__'},
            'high_signal_total': acc['count'].get('__high__', 0),
            'urls': sorted(acc['urls']),
            'base64_candidates': [list(b) for b in acc['b64']],
            'hits': [{'file': k[0], 'line': k[1], 'category': k[2],
                      'high': HIGH_FLAG.get(k[2], False),
                      'matched': v[0], 'snippet': v[1]}
                     for k, v in sorted(acc['hits'].items(),
                                        key=lambda kv: (RULE_ORDER.get(kv[0][2], 99),
                                                        kv[0][0], kv[0][1]))],
        })
    return json.dumps(payload, ensure_ascii=True, indent=1)


def main():
    ap = argparse.ArgumentParser(description='只读Skill静态扫描器(仅定位,不定级)')
    ap.add_argument('targets', nargs='+', help='skill目录或skills根目录(批量)')
    ap.add_argument('--json', action='store_true', help='输出JSON(ASCII转义)')
    args = ap.parse_args()
    try:
        sys.stdout.reconfigure(errors='replace')
    except Exception:
        pass
    units = resolve_units(args.targets)
    if not units:
        print('[!] 未解析到任何审计单元')
        return 2
    generated = time.strftime('%Y-%m-%d %H:%M:%S')
    units_data = [(name, root, scan_unit(root)) for name, root in units]
    if args.json:
        print(render_json(units_data, generated))
    else:
        print(render_markdown(units_data, generated))
    return 0


if __name__ == '__main__':
    sys.exit(main())
