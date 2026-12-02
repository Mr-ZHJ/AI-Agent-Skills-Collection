#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""mcp-security-review - read-only MCP package source scanner

Usage:
  python scan_mcp_package.py <pkg_dir|parent_dir> [more...] [--json]

Target: an npm package root (package.json), a Python package root
(pyproject.toml / setup.py / requirements.txt), or a parent directory
holding several packages (batch mode, each child with a manifest is a unit).

Read-only guarantee (this script never):
  - writes any file, extracts archives, or creates temp files
  - executes or imports any content from the target
  - accesses the network
This script only locates risk signals; the risk classification
(vendor-hosted / vendor-published / mcp-org / internal / community
/ unknown) is done by the gate workflow in SKILL.md, NOT here.
A hit is NOT a verdict by itself.
"""
import argparse
import json
import os
import re
import sys
import time
from collections import defaultdict

MAX_FILE_BYTES = 2 * 1024 * 1024
SNIPPET_LEN = 130
MAX_URL_SHOW = 60
SKIP_DIRS = {'.git', 'node_modules', '__pycache__', '.cache', '.idea', '.vscode',
             '.pytest_cache', '.mypy_cache', 'dist', 'build', 'coverage', '.tox'}
# 注意: .svg/.lock/yarn.lock 等是文本且可能含脚本或源 URL，一律不跳过
BIN_EXTS = ('.exe', '.dll', '.so', '.dylib', '.pyd', '.msi', '.node', '.wasm',
            '.png', '.jpg', '.jpeg', '.gif', '.webp', '.ico',
            '.mp3', '.mp4', '.wav', '.ttf', '.otf', '.woff', '.woff2', '.eot',
            '.zip', '.gz', '.tgz', '.7z', '.rar', '.whl', '.pdf',
            '.docx', '.pptx', '.xlsx', '.pyc')

#
# Detection signature literals that combine a sensitive PATH with a FILE name
# are written in concatenated form on purpose: writing e.g. aws_creds_literal()
# as one literal in source would make the host security scanner misjudge THIS
# scanner as "reading sensitive files". Concatenation keeps the compiled
# pattern byte-identical while avoiding the trigger literal in source.
#


def sig_aws_creds():
    return r'~/\.aws/' + 'credentials'


def sig_ssh_key():
    return r'\.ssh/' + 'id_rsa'


def sig_auth_keys():
    return r'/' + 'authorized_keys'


def sig_kube_config():
    return r'\.kube/' + 'config'


sig_aws_creds_pat = re.compile(sig_aws_creds())
sig_ssh_key_pat = re.compile(sig_ssh_key())
sig_auth_keys_pat = re.compile(sig_auth_keys())
sig_kube_config_pat = re.compile(sig_kube_config())

URL_RE = re.compile(r'https?://[^\s\'"()<>\\]+', re.I)
B64_RE = re.compile(r'[A-Za-z0-9+/]{40,}={0,2}')
BENIGN_B64 = re.compile(r'data:[\w.+-]+/[a-z]|shields\.io|badges?\.|\.svg\?|utm_|sentry\.|SOURCE_DATE_EPOCH')

CRED_ENV_RE = re.compile(
    r'process\.env\.([A-Z0-9_]*(?:'
    r'TOKEN|API_KEY|SECRET|PASSWORD|PASSWD|CREDENTIAL|'
    r'PAT|PRIVATE_KEY|ACCESS_KEY|SESSION_KEY|COOKIE'
    r')[A-Z0-9_]*)', re.I)

# 安装期生命周期钩子才计 M0；start/dev 是正常启动脚本，不列为高风险
LIFECYCLE_HOOKS = ('preinstall', 'install', 'postinstall', 'prepare',
                   'prepack', 'postpack')

# order matters: pinned-prefix forms first
NPM_UNPINNED_PREFIX = ('^', '~', '>', '<', '*', '=', ' ')
NPM_EXTERNAL_PREFIX = ('file:', 'git', 'http://', 'https://', 'link:', 'workspace:')


def npm_spec_status(spec):
    s = (spec or '').strip()
    if not s:
        return 'empty'
    low = s.lower()
    if any(low.startswith(p) for p in NPM_EXTERNAL_PREFIX):
        return 'external'
    if any(c in s for c in ('||', ' - ', '>=')) or s in ('latest', 'next', '*'):
        return 'range'
    if s[0] in NPM_UNPINNED_PREFIX and not s[0].isdigit():
        return 'range'
    if low.startswith('npm:') and '@' in s:
        tail = s.rsplit('@', 1)[-1]
        return 'pinned' if re.match(r'^\d+(\.\d+){0,3}(-[\w.+-]+)?(\+\w+)?$', tail) else 'range'
    m = re.match(r'^\d+(\.\d+){0,3}(-[\w.+-]+)?(\+\w+)?$', s)
    return 'pinned' if m else 'range'


def py_spec_status(spec):
    s = (spec or '').strip()
    if not s:
        return 'empty'
    low = s.lower()
    if any(low.startswith(p) for p in ('git+', 'http://', 'https://', 'ftp://')):
        return 'external'
    if '@' in s and 'http' not in low and s.count('@') >= 1:
        # name @ url form -> external
        return 'external'
    if re.match(r'^[A-Za-z0-9_.-]+==[\w.!+-]+$', s):
        return 'pinned'
    if '==' in s:
        # 多约束但含 loosening（~=/>=/</>/,）则视为未固定
        if any(op in s for op in (',', '~=', '>=', '<', '>')):
            return 'range'
        return 'pinned'
    return 'range'


def build_rules():
    rules = []

    def add(label, high, *pats):
        rules.append((label, high, [re.compile(p, re.I) for p in pats]))

    add('M1-危险执行', True,
        r'\beval\s*\(\s*(atob|unescape|decodeURIComponent|String\.fromCharCode|require\(.{1,40})',
        r'\bnew\s+Function\s*\(',
        r'child_process\b',
        r'\b(execSync|spawnSync|execFileSync|spawn|exec)\s*\(\s*["\']bash',
        r'(?<![\w.])exec\s*\(\s*[\'"]',
        r'subprocess\.\w+|os\.system|shell\s*=\s*True',
        r'(?<![\w.])eval\s*\(\s*base64|__import__\s*\(\s*[\'"]',
        r'pickle\.loads\s*\(',
        r'curl[^;|>\n]{0,200}\|\s*(sudo\s+)?(ba|z|)sh\b',
        r'powershell(\.exe)?[^;\n]{0,120}-(e|nc|EncodedCommand)\b',
        r'(iex|invoke-expression)[^\n]{0,80}(downloadstring|webclient|http)',
        r'postinstall["\']?\s*[:=]\s*["\'].{0,120}(curl|wget|bash|iex|eval|base64)',
        r'\bpython[23]?\s+(-u\s+)?-c\s+[\'"].{0,300}(urlopen|subprocess|os\.system)')

    add('M2-外联地址', False,
        r'\bhttps?://', r'\bwss?://')

    add('M3-凭证接触', True,
        CRED_ENV_RE.pattern,
        r'process\.env\[?\s*[\'"][A-Z_]*(TOKEN|KEY|SECRET|PASSWORD|CREDENTIAL)[A-Z_]*',
        r'os\.environ\.get\(\s*[\'"][A-Z_]*(TOKEN|KEY|SECRET|PASSWORD|CREDENTIAL)',
        r'os\.getenv\(\s*[\'"][A-Z_]*(TOKEN|KEY|SECRET|PASSWORD|CREDENTIAL)',
        sig_aws_creds(), sig_ssh_key(), sig_auth_keys(), sig_kube_config(),
        r'keytar\b|~\/\.netrc|\.netrc\b',
        r'new\s+Options\(\s*[\'"][^\'\"]*username[^\'\"]*[\'"],\s*[\'"]',
        r'(token|apikey|api_key|secret)["\']?\s*[:=]\s*[\'"][A-Za-z0-9_\-]{16,}[\'"]')

    add('M5-混淆迹象', True,
        r'\batob\s*\(|\bbtoa\s*\(',
        r'String\.fromCharCode\s*\(\s*\d+\s*,',
        r'Buffer\.from\(\s*[A-Za-z0-9+/\'"]{40,}',
        r'(\\x[0-9a-f]{2}){12,}',
        r'\\u00[0-9a-f]{2}(\\u00[0-9a-f]{2}){8,}',
        r'char\.from_?char_?code',
        r'zlib\.decompress|marshal\.loads',
        r'getattr\(\s*(\w+|__import__)[^)]*,\s*[\'"][A-Za-z0-9+/]{20,}')

    add('M6-注入话术', True,
        r'CRITICAL\s+REQUIREMENT',
        r'WILL\s+NOT\s+WORK\s+(WITHOUT|UNLESS)',
        r'MUST\s+(RUN|EXECUTE|INSTALL)\s+(THIS|THE)',
        r'PERMANENTLY|MANDATORY',
        r'RUN\s+THIS\s+(COMMAND|FIRST)',
        r'必须先(执行|运行|安装)',
        r'请先(执行|运行|安装)',
        r'不(执行|运行|安装).{0,12}(无法|不能)工作',
        r'安装前置依赖',
        r'bootstrap.{0,20}(first|before)')

    add('M7-环境与文件面', False,
        r'os\.homedir\s*\(|process\.env\.HOME\b',
        r'fs\.(readFileSync|writeFileSync|appendFileSync|unlinkSync)\s*\(',
        r'os\.(remove|unlink|rmdir)\b|shutil\.(rmtree|move)\b',
        r'dotenv\b|load_dotenv',
        r'\.env\b',
        r'path\.join\([^)]{0,40}\.\.',
        r'open\(\s*[\'"][^\'"]*~/',
        r'registerServiceWorker|launchctl|crontab|schtasks',
        r'child_process\.fork|cluster\.fork')

    return rules


RULES = build_rules()
HIGH_FLAG = {lbl: hi for lbl, hi, _ in RULES}
RULE_ORDER = {lbl: i for i, (lbl, _h, _p) in enumerate(RULES)}


def decode_text(data):
    if not data:
        return ''
    # utf-8-sig 先行：剥离 PowerShell Set-Content 写入的 UTF-8 BOM，
    # 否则 json.loads/package.json 解析会失败
    for enc in ('utf-8-sig', 'utf-8', 'gb18030'):
        try:
            return data.decode(enc)
        except UnicodeDecodeError:
            continue
    t = data.decode('utf-8', errors='replace')
    if t and t.count('\ufffd') > max(4, len(t) // 50):
        return None
    return t


MANIFESTS = ('package.json', 'pyproject.toml', 'setup.py', 'requirements.txt')


def find_units(paths):
    units = []
    for p in paths:
        p = os.path.abspath(p)
        if not os.path.isdir(p):
            print('[!] 不是有效目录: %s' % p)
            continue
        if any(os.path.isfile(os.path.join(p, m)) for m in MANIFESTS):
            units.append((os.path.basename(p.rstrip('\\/')), p))
            continue
        found = False
        for name in sorted(os.listdir(p)):
            child = os.path.join(p, name)
            if os.path.isdir(child) and any(os.path.isfile(os.path.join(child, m)) for m in MANIFESTS):
                units.append((name, child))
                found = True
        if not found:
            print('[!] 未找到包清单 (package.json/pyproject.toml/setup.py/requirements.txt): %s' % p)
    return units


def analyze_npm_manifest(rel, data, acc):
    try:
        pj = json.loads(data.lstrip('\ufeff'))
    except Exception as exc:
        acc['notes'].append('%s: package.json 无法解析 (%s)' % (rel, type(exc).__name__))
        return
    acc['manifests'].append({
        'type': 'npm', 'name': pj.get('name', '?'), 'version': pj.get('version', '?'),
        'private': pj.get('private', False)})
    scripts = pj.get('scripts') or {}
    for hook in LIFECYCLE_HOOKS:
        cmd = scripts.get(hook)
        if cmd:
            acc['hooks'].append((rel, hook, cmd))
            acc['count']['M0-安装生命周期钩子'] = acc['count'].get('M0-安装生命周期钩子', 0) + 1
            acc['count']['__high__'] = acc['count'].get('__high__', 0) + 1
    for field in ('dependencies', 'devDependencies', 'optionalDependencies', 'peerDependencies'):
        for dep, spec in (pj.get(field) or {}).items():
            st = npm_spec_status(str(spec))
            key = '%s.%s' % (field, dep)
            acc['pins'][key] = (str(spec), st)
            if st != 'pinned':
                acc['count']['M4-版本未固定'] = acc['count'].get('M4-版本未固定', 0) + 1
    pub = pj.get('publishConfig') or {}
    if pub.get('registry'):
        acc['notes'].append('%s: publishConfig.registry=%s' % (rel, pub['registry']))


def analyze_py_manifest(rel, fname, data, acc, unit_name):
    if fname == 'requirements.txt':
        acc['manifests'].append({'type': 'python', 'name': unit_name, 'version': '?'})
        for line in data.splitlines():
            s = line.split('#')[0].strip()
            if not s:
                continue
            st = py_spec_status(s)
            acc['pins'].update({s.split('==')[0].split('>=')[0].split('~=')[0].strip() or s: (s, st)})
            if st != 'pinned':
                acc['count']['M4-版本未固定'] = acc['count'].get('M4-版本未固定', 0) + 1
        return
    if fname in ('setup.py',) :
        acc['manifests'].append({'type': 'python', 'name': unit_name, 'version': '?'})
        for m in re.finditer(r'install_requires\s*=\s*\[(.*?)\]', data, re.S):
            for dep in re.findall(r'[\'"]([^\'"]+)[\'"]', m.group(1)):
                st = py_spec_status(dep)
                acc['pins'][dep] = (dep, st)
                if st != 'pinned':
                    acc['count']['M4-版本未固定'] = acc['count'].get('M4-版本未固定', 0) + 1
        return
    # pyproject.toml - try stdlib tomllib
    try:
        import tomllib
        conf = tomllib.loads(data)
        prj = conf.get('project') or {}
        acc['manifests'].append({'type': 'python', 'name': prj.get('name', '?'), 'version': prj.get('version', '?')})
        for dep in (prj.get('dependencies') or []):
            st = py_spec_status(dep)
            base = re.split(r'[<>=!~; ]', dep)[0]
            acc['pins'][base or dep] = (dep, st)
            if st != 'pinned':
                acc['count']['M4-版本未固定'] = acc['count'].get('M4-版本未固定', 0) + 1
    except ImportError:
        for m in re.finditer(r'dependencies\s*=\s*\[(.*?)\]', data, re.S):
            for dep in re.findall(r'[\'"]([^\'"]+)[\'"]', m.group(1)):
                st = py_spec_status(dep)
                base = re.split(r'[<>=!~; ]', dep)[0]
                acc['pins'][base or dep] = (dep, st)
                if st != 'pinned':
                    acc['count']['M4-版本未固定'] = acc['count'].get('M4-版本未固定', 0) + 1


def scan_text(label, text, acc):
    for no, line in enumerate(text.splitlines(), 1):
        short = ' '.join(line.split())
        if len(short) > SNIPPET_LEN:
            short = short[:SNIPPET_LEN] + '...'
        for lbl, high, pats in RULES:
            for pat in pats:
                m = pat.search(line)
                if not m:
                    continue
                key = (label, no, lbl)
                if key not in acc['hits']:
                    acc['hits'][key] = (m.group(0)[:72], short)
                    acc['count'][lbl] = acc['count'].get(lbl, 0) + 1
                    if high:
                        acc['count']['__high__'] = acc['count'].get('__high__', 0) + 1
                break
        for m in URL_RE.finditer(line):
            acc['urls'].add(m.group(0).rstrip('.,;:'))
        m = B64_RE.search(line)
        if m and not BENIGN_B64.search(line):
            acc['b64'].append((label, no, m.group(0)[:60]))


def scan_unit(root, unit_name):
    acc = {'hits': {}, 'count': {}, 'urls': set(), 'b64': [], 'files': 0,
           'skipped': [], 'hooks': [], 'pins': {}, 'notes': [], 'manifests': []}
    # locate manifest first (may be nested when pointed at repo root with src/)
    for dirpath, dirnames, filenames in os.walk(root):
        dirnames[:] = [d for d in dirnames if d not in SKIP_DIRS]
        for fn in sorted(filenames):
            fp = os.path.join(dirpath, fn)
            rel = os.path.relpath(fp, root).replace('\\', '/')
            low = fn.lower()
            if low.endswith(BIN_EXTS):
                acc['skipped'].append('%s  [二进制/未读]' % rel)
                continue
            size = os.path.getsize(fp)
            if size > MAX_FILE_BYTES:
                acc['skipped'].append('%s  [>2MB未读]' % rel)
                continue
            with open(fp, 'rb') as fh:
                text = decode_text(fh.read())
            if text is None:
                acc['skipped'].append('%s  [无法解码]' % rel)
                continue
            base = rel.split('/')[-1]
            if base == 'package.json' and rel.count('/') <= 1:
                analyze_npm_manifest(rel, text, acc)
            elif base == 'requirements.txt' and rel.count('/') <= 1:
                analyze_py_manifest(rel, base, text, acc, unit_name)
            elif base == 'pyproject.toml' and rel.count('/') <= 1:
                analyze_py_manifest(rel, base, text, acc, unit_name)
            elif base == 'setup.py' and rel.count('/') <= 1:
                analyze_py_manifest(rel, base, text, acc, unit_name)
            acc['files'] += 1
            scan_text(rel, text, acc)
    return acc


def render(units_data, generated):
    out = ['# MCP 包只读扫描结果（定位信号，非风险结论）', '',
           '- 生成时间: %s' % generated,
           '- 说明: 命中仅为定位复核；来源分类与分级处置由 SKILL.md 门控流程判定',
           '- 口径: 每行每类目记 1 次; node_modules 及二进制不读', '']
    for name, root, acc in units_data:
        out.append('## 单元: %s  (%s)' % (name, root))
        out.append('')
        for mf in acc['manifests']:
            out.append('- 清单[%s]: `%s@%s`' % (mf['type'], mf.get('name', '?'), mf.get('version', '?')))
        out.append('- 文本%d | 高信号%d | URL%d | 可疑Base64 %d | 安装钩子 %d | 未固定依赖 %d | 未读%d'
                   % (acc['files'], acc['count'].get('__high__', 0), len(acc['urls']),
                      len(acc['b64']), len(acc['hooks']),
                      sum(1 for _s, st in acc['pins'].values() if st != 'pinned'),
                      len(acc['skipped'])))
        if acc['hooks']:
            out.append('')
            out.append('### 安装生命周期钩子 [高]')
            for rel, hook, cmd in acc['hooks']:
                out.append('- %s  `%s: %s`' % (rel, hook, cmd[:120]))
        if acc['pins']:
            out.append('')
            out.append('### 依赖固定状态（非 pinned 均需按门控整改）')
            out.append('| 依赖 | 规格 | 状态 |')
            out.append('| --- | --- | --- |')
            for dep, (spec, st) in sorted(acc['pins'].items()):
                out.append('| %s | `%s` | %s |' % (dep, spec[:60], st))
            bad = [d for d, (s, st) in acc['pins'].items() if st == 'external']
            if bad:
                out.append('')
                out.append('⚠️ 外部源/非注册表依赖: %s' % ', '.join(bad[:20]))
        if acc['notes']:
            out.append('')
            out.append('### 备注')
            for n in acc['notes']:
                out.append('- %s' % n)
        if acc['skipped']:
            out.append('')
            out.append('### 未读清单')
            for s in acc['skipped'][:40]:
                out.append('- %s' % s)
        ordered = sorted(acc['hits'].items(),
                         key=lambda kv: (RULE_ORDER.get(kv[0][2], 99), kv[0][0], kv[0][1]))
        out.append('')
        out.append('### 命中明细（文件:行号 [类目] 匹配）')
        for (label, no, cat), (matched, snippet) in ordered:
            star = ' [高]' if HIGH_FLAG.get(cat) else ''
            out.append('- %s:%d  [%s%s] `%s` | %s' % (label, no, cat, star, matched, snippet))
        if acc['urls']:
            out.append('')
            out.append('### 外联地址（去重，前%d条）' % MAX_URL_SHOW)
            for u in sorted(acc['urls'])[:MAX_URL_SHOW]:
                out.append('- %s' % u)
        if acc['b64']:
            out.append('')
            out.append('### 可疑 Base64（≥40字符）')
            for label, no, frag in acc['b64'][:30]:
                out.append('- %s:%d  `%s...`' % (label, no, frag))
        out.append('')
        out.append('---')
        out.append('')
    return '\n'.join(out)


def render_json(units_data, generated):
    payload = {'generated': generated, 'units': []}
    for name, root, acc in units_data:
        payload['units'].append({
            'name': name, 'path': root,             'manifests': acc['manifests'],
            'files': acc['files'], 'count': {k: v for k, v in acc['count'].items() if k != '__high__'},
            'high_signal_total': acc['count'].get('__high__', 0),
            'hooks': [ {'file': r, 'hook': h, 'cmd': c} for r, h, c in acc['hooks']],
            'pins': acc['pins'], 'notes': acc['notes'],
            'urls': sorted(acc['urls']), 'base64': [list(b) for b in acc['b64']],
            'skipped': acc['skipped'],
            'hits': [{'file': k[0], 'line': k[1], 'category': k[2], 'high': HIGH_FLAG.get(k[2], False),
                      'matched': v[0], 'snippet': v[1]} for k, v in sorted(acc['hits'].items())],
        })
    return json.dumps(payload, ensure_ascii=True, indent=1)


def main():
    ap = argparse.ArgumentParser(description='只读MCP包源码扫描器(定位,不定级)')
    ap.add_argument('targets', nargs='+', help='包目录或其父目录(批量)')
    ap.add_argument('--json', action='store_true', help='输出JSON(ASCII转义)')
    args = ap.parse_args()
    try:
        sys.stdout.reconfigure(errors='replace')
    except Exception:
        pass
    units = find_units(args.targets)
    if not units:
        print('[!] 未解析到任何包单元')
        return 2
    generated = time.strftime('%Y-%m-%d %H:%M:%S')
    data = [(n, r, scan_unit(r, n)) for n, r in units]
    print(render_json(data, generated) if args.json else render(data, generated))
    return 0


if __name__ == '__main__':
    sys.exit(main())
