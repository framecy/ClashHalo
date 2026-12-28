#!/bin/bash
# Design-token drift scan. Fails on raw color literals in UI code outside the
# design system source, withAnimation/.animation bypassing DS.Motion.resolve,
# repeatForever loops, legacy Palette.cardBg references, deprecated
# single-parameter onChange closures, static JSONDecoder caches, and
# concurrency invariants in KernelManager / TunnelDNSLedger.
#
# 内嵌 Python 做 Swift 词法过滤：忽略注释、字符串字面量与原生正则字面量
# （/.../、#/.../#，保留字符串插值中的代码），支持嵌套块注释、raw/multiline
# string 与多行闭包，避免正则误报/漏报。GitHub 托管 macOS runner 没有
# ripgrep，也不依赖它。
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
if command -v python3 >/dev/null 2>&1; then
    PYTHON="$(command -v python3)"
elif [ -x /usr/bin/python3 ]; then
    PYTHON="/usr/bin/python3"
else
    echo "FAIL: design-audit requires python3" >&2
    exit 2
fi
exec "$PYTHON" - "$ROOT" <<'PY'
import re
import sys
from pathlib import Path

ROOT = Path(sys.argv[1]).resolve() if len(sys.argv) > 1 else Path.cwd()
fail = 0

class AuditError(Exception):
    pass


def rel(path):
    return path.relative_to(ROOT).as_posix()


def strip_swift(src):
    out = list(src)
    n = len(src)
    expr_keywords = {
        'return', 'throw', 'try', 'await', 'in', 'case', 'let', 'var',
        'if', 'while', 'guard', 'switch', 'for', 'where', 'else', 'do',
        'catch', 'repeat', 'defer', 'yield', 'consume', 'copy', 'borrow',
        'each', 'is', 'as', 'some', 'any',
    }
    operator_chars = set('/=+-!*%<>&|^~?')

    def blank(a, b):
        for k in range(a, b):
            if out[k] != '\n':
                out[k] = ' '

    def skip_line_comment(i):
        j = src.find('\n', i)
        if j == -1:
            j = n
        blank(i, j)
        return j

    def skip_block_comment(i):
        depth = 1
        j = i + 2
        while j < n and depth > 0:
            if src.startswith('/*', j):
                depth += 1
                j += 2
            elif src.startswith('*/', j):
                depth -= 1
                j += 2
            else:
                j += 1
        blank(i, j)
        return j

    def skip_extended_regex(i, hashes):
        j = i + hashes + 1
        closing = '/' + '#' * hashes
        while j < n:
            if src[j] == '\\':
                if j + 1 < n:
                    j += 2
                    continue
                return None
            if src.startswith(closing, j):
                end = j + len(closing)
                blank(i, end)
                return end
            j += 1
        return None

    def find_bare_regex_end(i):
        if i + 1 >= n:
            return None
        nxt = src[i + 1]
        if nxt in ' \t\r\n/*':
            return None
        j = i + 1
        while j < n:
            ch = src[j]
            if ch == '\\':
                if j + 1 < n and src[j + 1] != '\n':
                    j += 2
                    continue
                return None
            if ch == '/':
                if j + 1 < n and src[j + 1] == '/':
                    return None
                return j + 1
            if ch == '\n':
                return None
            j += 1
        return None

    def new_state():
        return {
            'expr_expected': True,
            'prev_kind': 'start',
            'prev_was_op': False,
            'op_run_text': '',
            'op_run_expr_before': True,
            'op_run_adjacent': False,
        }

    def state_ws(st, newline=False):
        st['prev_kind'] = 'ws'
        st['prev_was_op'] = False
        st['op_run_text'] = ''
        if newline:
            st['expr_expected'] = True

    def state_punct(st):
        st['prev_kind'] = 'punct'
        st['prev_was_op'] = False
        st['op_run_text'] = ''
        st['expr_expected'] = True

    def state_operand(st, expects_expr=False):
        st['prev_kind'] = 'operand'
        st['prev_was_op'] = False
        st['op_run_text'] = ''
        st['expr_expected'] = expects_expr

    def state_operator(st, ch):
        if st['prev_was_op']:
            st['op_run_text'] += ch
        else:
            st['op_run_expr_before'] = st['expr_expected']
            st['op_run_adjacent'] = (not st['expr_expected']) and st['prev_kind'] == 'operand'
            st['op_run_text'] = ch
            st['prev_was_op'] = True
        st['prev_kind'] = 'operator'
        if ch not in ('!', '?'):
            st['expr_expected'] = True

    def can_start_bare_regex(st):
        if st['prev_was_op']:
            if st['op_run_adjacent']:
                return False
            if st['op_run_text'] == '=':
                return False
            if st['op_run_text'] == '?' and not st['op_run_expr_before']:
                return False
            return True
        if st['prev_kind'] in ('start', 'ws', 'punct'):
            return True
        return st['expr_expected']

    def consume_code_token(i, st):
        ch = src[i]
        if ch in ' \t\r':
            state_ws(st, False)
            return i + 1
        if ch == '\n':
            state_ws(st, True)
            return i + 1
        if ch == '`':
            j = i + 1
            while j < n and src[j] != '`' and src[j] != '\n':
                j += 1
            if j < n and src[j] == '`':
                j += 1
            state_operand(st, False)
            return j
        if ch == '$':
            j = i + 1
            while j < n and (src[j].isalnum() or src[j] == '_'):
                j += 1
            if j > i + 1:
                state_operand(st, False)
                return j
            state_punct(st)
            return i + 1
        if ch.isdigit():
            j = i + 1
            while j < n and (src[j].isalnum() or src[j] in '_.'):
                j += 1
            state_operand(st, False)
            return j
        if ch.isalpha() or ch == '_':
            j = i + 1
            while j < n and (src[j].isalnum() or src[j] == '_'):
                j += 1
            state_operand(st, src[i:j] in expr_keywords)
            return j
        if ch in ')]}':
            state_operand(st, False)
            return i + 1
        if ch in operator_chars:
            state_operator(st, ch)
            return i + 1
        if ch in '([{,;:':
            state_punct(st)
            return i + 1
        state_punct(st)
        return i + 1

    def strip_interpolation(j):
        depth = 1
        st = new_state()
        while j < n and depth > 0:
            if src.startswith('//', j):
                j = skip_line_comment(j)
                state_ws(st, False)
            elif src.startswith('/*', j):
                start = j
                j = skip_block_comment(j)
                state_ws(st, '\n' in src[start:j])
            elif src[j] == '"':
                j = skip_string(j)
                state_operand(st, False)
            elif src[j] == '#':
                k = j
                while k < n and src[k] == '#':
                    k += 1
                if k < n and src[k] == '"':
                    j = skip_string(j)
                    state_operand(st, False)
                elif k < n and src[k] == '/':
                    end = skip_extended_regex(j, k - j)
                    if end is not None:
                        j = end
                        state_operand(st, False)
                    else:
                        j += 1
                        state_punct(st)
                else:
                    j += 1
                    state_punct(st)
            elif src[j] == '/':
                if src.startswith('//', j):
                    j = skip_line_comment(j)
                    state_ws(st, False)
                    continue
                if can_start_bare_regex(st):
                    end = find_bare_regex_end(j)
                    if end is not None:
                        blank(j, end)
                        j = end
                        state_operand(st, False)
                        continue
                state_operator(st, '/')
                j += 1
            elif src[j] == '(':
                depth += 1
                j += 1
                state_punct(st)
            elif src[j] == ')':
                depth -= 1
                if depth == 0:
                    out[j] = ' '
                    return j + 1
                j += 1
                state_operand(st, False)
            else:
                j = consume_code_token(j, st)
        return j

    def skip_string(i):
        start = i
        j = i
        hashes = 0
        while j < n and src[j] == '#':
            hashes += 1
            j += 1
        if j >= n or src[j] != '"':
            return i
        if src.startswith('"""', j):
            j += 3
            blank(start, j)
            closing = '"""' + '#' * hashes
            esc = '\\' + '#' * hashes
            seg_start = j
            while j < n:
                if src.startswith(esc, j):
                    after = j + len(esc)
                    if after < n and src[after] == '(':
                        blank(seg_start, after + 1)
                        j = strip_interpolation(after + 1)
                        seg_start = j
                        continue
                    j = after + 1
                    continue
                if src.startswith(closing, j):
                    end = j + len(closing)
                    blank(seg_start, end)
                    return end
                j += 1
            blank(seg_start, n)
            return n
        j += 1
        blank(start, j)
        closing = '"' + '#' * hashes
        esc = '\\' + '#' * hashes
        seg_start = j
        while j < n:
            if src.startswith(esc, j):
                after = j + len(esc)
                if after < n and src[after] == '(':
                    blank(seg_start, after + 1)
                    j = strip_interpolation(after + 1)
                    seg_start = j
                    continue
                j = after + 1
                continue
            if src.startswith(closing, j):
                end = j + len(closing)
                blank(seg_start, end)
                return end
            if src[j] == '\n':
                blank(seg_start, j)
                return j
            j += 1
        blank(seg_start, n)
        return n

    i = 0
    st = new_state()
    while i < n:
        if src.startswith('//', i):
            i = skip_line_comment(i)
            state_ws(st, False)
        elif src.startswith('/*', i):
            start = i
            i = skip_block_comment(i)
            state_ws(st, '\n' in src[start:i])
        elif src[i] == '"':
            i = skip_string(i)
            state_operand(st, False)
        elif src[i] == '#':
            k = i
            while k < n and src[k] == '#':
                k += 1
            if k < n and src[k] == '"':
                i = skip_string(i)
                state_operand(st, False)
            elif k < n and src[k] == '/':
                end = skip_extended_regex(i, k - i)
                if end is not None:
                    i = end
                    state_operand(st, False)
                else:
                    i += 1
                    state_punct(st)
            else:
                i += 1
                state_punct(st)
        elif src[i] == '/':
            if src.startswith('//', i):
                i = skip_line_comment(i)
                state_ws(st, False)
                continue
            if can_start_bare_regex(st):
                end = find_bare_regex_end(i)
                if end is not None:
                    blank(i, end)
                    i = end
                    state_operand(st, False)
                    continue
            state_operator(st, '/')
            i += 1
        else:
            i = consume_code_token(i, st)
    return ''.join(out)


_cache = {}

def load_swift(path):
    key = str(path)
    if key not in _cache:
        try:
            orig = path.read_text(encoding='utf-8')
        except OSError as e:
            raise AuditError(f'无法读取 {rel(path)}: {e}')
        _cache[key] = (orig, strip_swift(orig))
    return _cache[key]


def swift_files(*dirs):
    found = []
    for d in dirs:
        base = ROOT / d
        if not base.is_dir():
            raise AuditError(f'路径不存在：{d}')
        for p in base.rglob('*.swift'):
            if p.is_file():
                found.append(p)
    return sorted(set(found), key=lambda p: rel(p))


def line_of(code, pos):
    return code.count('\n', 0, pos) + 1


def find_regex_matches(paths, pattern, exclude=(), allow_marker=None):
    hits = []
    seen = set()
    for path in paths:
        relp = rel(path)
        if relp in exclude:
            continue
        orig, code = load_swift(path)
        lines = orig.splitlines()
        for m in pattern.finditer(code):
            lineno = line_of(code, m.start())
            key = (relp, lineno)
            if key in seen:
                continue
            seen.add(key)
            line = lines[lineno - 1].strip() if lineno - 1 < len(lines) else ''
            if allow_marker and (allow_marker in line or (lineno >= 2 and allow_marker in lines[lineno - 2])):
                continue
            hits.append((relp, lineno, line))
    return hits


def run_section(title, fail_msg, scan_fn):
    global fail
    print(f'== {title} ==')
    try:
        hits = scan_fn()
    except Exception as e:
        print(f'FAIL: {e}')
        fail = 1
        return
    if hits:
        for relp, lineno, line in hits:
            print(f'{relp}:{lineno}:{line}')
        print(f'FAIL: {fail_msg}')
        fail = 1
    else:
        print('OK')


def run_bool_section(title, fail_msg, check_fn):
    global fail
    print(f'== {title} ==')
    try:
        ok = check_fn()
    except Exception as e:
        print(f'FAIL: {e}')
        fail = 1
        return
    if ok:
        print('OK')
    else:
        print(f'FAIL: {fail_msg}')
        fail = 1


RAW_NAMED = r'(?:red|blue|green|orange|yellow|purple|pink|gray|grey|black|white|brown|indigo|teal|mint|cyan)'
RAW_COLOR_RE = re.compile(
    r'(?:\b(?:Color|NSColor|UIColor)\s*(?:\.\s*init)?\s*\([^()]*?'
    r'(?:red|Red|hex|Hex|white|White|hue|Hue|cyan|Cyan|magenta|Magenta)\s*:'
    r'|#colorLiteral\s*\('
    r'|\b(?:Color|NSColor|UIColor)\s*\.\s*' + RAW_NAMED + r'\b'
    r'|\.(?:foregroundColor|foregroundStyle|background|fill|stroke|tint)\s*\(\s*\.' + RAW_NAMED + r'\b)'
)

MOTION_START_RE = re.compile(r'(?:\bwithAnimation|\.\s*animation)\s*\(')
MOTION_ALLOWED_ARG_RE = re.compile(r'^(?:DS\s*\.\s*Motion\s*\.\s*resolve\b|nil\b)')

REPEAT_FOREVER_RE = re.compile(r'\brepeatForever\s*\(')

CARD_BG_RE = re.compile(r'(?<![A-Za-z0-9_])Palette\s*\.\s*cardBg(?![A-Za-z0-9_])')

ONCHANGE_START_RE = re.compile(r'\.\s*onChange\s*\(')

STATIC_JSONDECODER_RE = re.compile(
    r'\bstatic\s+(?:let|var)\s+[A-Za-z_][A-Za-z0-9_]*\b'
    r'(?:(?!\bstatic\b)[^=])*?=\s*'
    r'(?:try\s*[!?]?\s*)?'
    r'(?:'
    r'(?:[A-Za-z_][A-Za-z0-9_]*\s*\.\s*)*\bJSONDecoder\s*(?:\.\s*init\s*)?\('
    r'|\[\s*(?:[A-Za-z_][A-Za-z0-9_]*\s*\.\s*)*\bJSONDecoder\s*(?:\.\s*init\s*)?\('
    r')',
    re.S
)
STATIC_JSONDECODER_INIT_RE = re.compile(
    r'\bstatic\s+(?:let|var)\s+[A-Za-z_][A-Za-z0-9_]*\s*:\s*'
    r'(?:[A-Za-z_][A-Za-z0-9_]*\s*\.\s*)*\bJSONDecoder\??\s*=\s*\.\s*init\s*\(',
    re.S
)

KM_ANNOTATED_RE = re.compile(
    r'@MainActor\b(?:\s*\([^)]*\))?'
    r'(?:\s*(?:@[A-Za-z_][A-Za-z0-9_]*(?:\s*\([^)]*\))?'
    r'|(?:public|internal|private|fileprivate|open|package|final|nonisolated)\b))*'
    r'\s*final\s+class\s+KernelManager\b'
)
KM_GUARD_RE = re.compile(r'\bguard\s+!\s*switching\b')

TXN_LOCK_RE = re.compile(r'\btxnLock\s*\.\s*acquire\s*\(\s*\)')
STATE_LOCK_RE = re.compile(r'\bstateLock\b')


def find_matching(code, start, open_ch, close_ch):
    depth = 0
    for i in range(start, len(code)):
        if code[i] == open_ch:
            depth += 1
        elif code[i] == close_ch:
            depth -= 1
            if depth == 0:
                return i
    return None


def is_single_closure_param(header):
    h = header.strip()
    if not h:
        return False
    if h.startswith('(') and h.endswith(')'):
        h = h[1:-1].strip()
        if not h:
            return False
    depth = 0
    for ch in h:
        if ch in '([{<':
            depth += 1
        elif ch in ')]}>':
            depth = max(0, depth - 1)
        elif ch == ',' and depth == 0:
            return False
    first = h.split()[0] if h.split() else ''
    if first in ('for', 'if', 'let', 'var', 'guard', 'switch', 'while', 'return', 'do', 'defer', 'repeat', 'case'):
        return False
    if re.match(r'^[A-Za-z_][A-Za-z0-9_]*$', h):
        return True
    if re.match(r'^[A-Za-z_][A-Za-z0-9_]*\s*:\s*.+$', h):
        return True
    return False


def closure_header_single_param(code, brace_pos):
    k = brace_pos + 1
    while k < len(code) and code[k].isspace():
        k += 1
    if k < len(code) and code[k] == '[':
        end_b = find_matching(code, k, '[', ']')
        if end_b is None:
            return False
        k = end_b + 1
        while k < len(code) and code[k].isspace():
            k += 1
    header = []
    depth_paren = 0
    found_in = False
    while k < len(code):
        ch = code[k]
        if ch == '(':
            depth_paren += 1
            header.append(ch)
            k += 1
        elif ch == ')':
            depth_paren = max(0, depth_paren - 1)
            header.append(ch)
            k += 1
        elif ch in '{};' and depth_paren == 0:
            break
        elif ch.isspace():
            m_in = re.match(r'\s+in\b', code[k:])
            if depth_paren == 0 and m_in:
                found_in = True
                k += m_in.end()
                break
            header.append(' ')
            k += 1
        else:
            m_word = re.match(r'[A-Za-z_][A-Za-z0-9_]*', code[k:])
            if m_word:
                word = m_word.group(0)
                if depth_paren == 0 and word == 'in' and header:
                    found_in = True
                    k += m_word.end()
                    break
                header.append(word)
                k += m_word.end()
            else:
                header.append(ch)
                k += 1
    if not found_in:
        return False
    header_str = ''.join(header).strip()
    if '->' in header_str:
        header_str = header_str.split('->', 1)[0].strip()
    return is_single_closure_param(header_str)


def split_first_top_level_arg(text):
    depth = 0
    for i, ch in enumerate(text):
        if ch in '([{':
            depth += 1
        elif ch in ')]}':
            depth = max(0, depth - 1)
        elif ch == ',' and depth == 0:
            return text[:i]
    return text


def find_motion_bypasses(paths):
    hits = []
    seen = set()
    for path in paths:
        relp = rel(path)
        orig, code = load_swift(path)
        lines = orig.splitlines()
        for m in MOTION_START_RE.finditer(code):
            open_idx = code.find('(', m.start())
            if open_idx == -1:
                continue
            close_idx = find_matching(code, open_idx, '(', ')')
            if close_idx is None:
                continue
            first_arg = split_first_top_level_arg(code[open_idx + 1:close_idx]).strip()
            if MOTION_ALLOWED_ARG_RE.match(first_arg):
                continue
            lineno = line_of(code, m.start())
            key = (relp, lineno)
            if key in seen:
                continue
            seen.add(key)
            line = lines[lineno - 1].strip() if lineno - 1 < len(lines) else ''
            hits.append((relp, lineno, line))
    return hits


def find_deprecated_onchange(paths):
    hits = []
    seen = set()
    for path in paths:
        relp = rel(path)
        orig, code = load_swift(path)
        lines = orig.splitlines()
        for m in ONCHANGE_START_RE.finditer(code):
            open_idx = code.find('(', m.start())
            if open_idx == -1:
                continue
            close_idx = find_matching(code, open_idx, '(', ')')
            if close_idx is None:
                continue
            args = code[open_idx + 1:close_idx]
            if not re.match(r'\s*of\s*:', args):
                continue
            single = False
            j = close_idx + 1
            while j < len(code) and code[j].isspace():
                j += 1
            if j < len(code) and code[j] == '{':
                single = closure_header_single_param(code, j)
            if not single:
                m_perf = re.search(r'\bperform\s*:\s*\{', args)
                if m_perf:
                    brace = open_idx + 1 + m_perf.end() - 1
                    single = closure_header_single_param(code, brace)
            if single:
                lineno = line_of(code, m.start())
                key = (relp, lineno)
                if key in seen:
                    continue
                seen.add(key)
                line = lines[lineno - 1].strip() if lineno - 1 < len(lines) else ''
                hits.append((relp, lineno, line))
    return hits


def find_static_jsondecoder():
    files = swift_files('Sources')
    hits = find_regex_matches(files, STATIC_JSONDECODER_RE)
    seen = {(relp, lineno) for relp, lineno, _ in hits}
    for h in find_regex_matches(files, STATIC_JSONDECODER_INIT_RE):
        if (h[0], h[1]) not in seen:
            hits.append(h)
            seen.add((h[0], h[1]))
    return sorted(hits, key=lambda x: (x[0], x[1]))


def check_kernel_manager():
    path = ROOT / 'Sources/XPC/KernelManager.swift'
    if not path.is_file():
        raise AuditError('缺少 Sources/XPC/KernelManager.swift')
    _, code = load_swift(path)
    return bool(KM_ANNOTATED_RE.search(code) and KM_GUARD_RE.search(code))


def check_dns_ledger():
    path = ROOT / 'Sources/Model/TunnelDNSLedger.swift'
    if not path.is_file():
        raise AuditError('缺少 Sources/Model/TunnelDNSLedger.swift')
    _, code = load_swift(path)
    return bool(TXN_LOCK_RE.search(code) and STATE_LOCK_RE.search(code))


GRAPHIC_TOKENS = (
    'accent', 'ok', 'warn', 'error', 'info', 'upload', 'download',
    'rolePhysical', 'roleTailscale', 'roleZerotier', 'roleOray', 'roleOther',
)
# A graphic token reference not followed by `.opacity` (tints are used for fills).
GRAPHIC_TOKEN_RE = re.compile(
    r'\bDS\s*\.\s*Palette\s*\.\s*(' + '|'.join(GRAPHIC_TOKENS) + r')\b(?!\s*\.\s*(?:opacity|cgColor))'
)


def find_text_graphic_colors(paths):
    """Fail on Text(...) views whose foregroundColor/foregroundStyle modifier uses a
    graphic palette token (accent / status / role graphic colors), including inside
    ternary or closure expressions, or Label(text).foregroundColor(graphic)."""
    hits = []
    for path in paths:
        orig, code = load_swift(path)
        lines = orig.splitlines()
        # Match Text(...) and Label("...", systemImage:...) initializer calls.
        for m in re.finditer(r'\b(?:Text|Label)\s*\(', code):
            close_init = find_matching(code, m.end() - 1, '(', ')')
            if close_init is None:
                continue
            pos = close_init + 1
            while True:
                j = pos
                while j < len(code) and code[j].isspace():
                    j += 1
                if j >= len(code) or code[j] != '.':
                    break
                k = j + 1
                while k < len(code) and (code[k].isalnum() or code[k] == '_'):
                    k += 1
                method = code[j + 1:k]
                p = k
                while p < len(code) and code[p].isspace():
                    p += 1
                if p >= len(code) or code[p] != '(':
                    break
                close_mod = find_matching(code, p, '(', ')')
                if close_mod is None:
                    break
                if method in ('foregroundColor', 'foregroundStyle'):
                    arg = code[p + 1:close_mod]
                    if GRAPHIC_TOKEN_RE.search(arg):
                        lineno = line_of(code, m.start())
                        line = lines[lineno - 1].strip() if lineno - 1 < len(lines) else ''
                        # Allow wrapping in DS.Motion/other expressions? Never allow graphic tokens on text.
                        hits.append((rel(path), lineno, line))
                        break
                pos = close_mod + 1
    return hits


def main():
    run_section(
        'Raw color literals in Sources/UI (excluding DesignTokens.swift)',
        'raw color literal found; use DS.Palette tokens instead',
        lambda: find_regex_matches(
            swift_files('Sources/UI'), RAW_COLOR_RE,
            exclude=('Sources/UI/DesignTokens.swift',),
            allow_marker='design-audit-allow: raw-color',
        ),
    )
    run_section(
        'withAnimation sites (should use DS.Motion.resolve)',
        'withAnimation bypasses DS.Motion.resolve (Reduce Motion)',
        lambda: find_motion_bypasses(swift_files('Sources/UI')),
    )
    run_section(
        'Bare repeatForever loops',
        'decorative repeatForever animation found',
        lambda: find_regex_matches(swift_files('Sources/UI'), REPEAT_FOREVER_RE),
    )
    run_section(
        'Top-level card chrome (must use dsCardChrome)',
        'legacy cardBg token reference found; use DS.Palette.surfaceBg (elevated surface) / insetBg / overlayBg / dsCardChrome',
        lambda: find_regex_matches(
            swift_files('Sources'), CARD_BG_RE,
            exclude=('Sources/UI/DesignTokens.swift',),
        ),
    )
    run_section(
        'Deprecated single-parameter onChange in UI',
        'deprecated single-parameter onChange closure',
        lambda: find_deprecated_onchange(swift_files('Sources/UI', 'Sources/App')),
    )
    run_section(
        'Shared static JSONDecoder instances (not thread-safe)',
        'static JSONDecoder cache is unsafe across threads; instantiate JSONDecoder() per decode inside autoreleasepool',
        find_static_jsondecoder,
    )
    run_section(
        'Text colors must use text-safe *Text tokens (not graphic palette colors)',
        'Text/Label uses a graphic DS.Palette token (accent/status/role); use *Text / accentText / dsSelectable',
        lambda: find_text_graphic_colors(swift_files('Sources/UI', 'Sources/App')),
    )
    run_bool_section(
        'KernelManager @MainActor & switch guard',
        'KernelManager must remain @MainActor and keep switching re-entrancy guard',
        check_kernel_manager,
    )
    run_bool_section(
        'TunnelDNSLedger transaction lock',
        'TunnelDNSLedger must serialize cross-await transactions via txnLock and protect snapshots with stateLock',
        check_dns_ledger,
    )
    return 1 if fail else 0


if __name__ == '__main__':
    sys.exit(main())
PY
