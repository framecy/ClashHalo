#!/usr/bin/env python3
import os
import random
import re
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
AUDIT = ROOT / 'Scripts' / 'design-audit.sh'

BASE_FILES = {
    'Sources/UI/DesignTokens.swift': 'let tokenColor = NSColor(srgbRed: 1, green: 0, blue: 0, alpha: 1)\n',
    'Sources/UI/Good.swift': 'import SwiftUI\nstruct Good: View { var body: some View { Text("ok").foregroundColor(.secondary) } }\n',
    'Sources/XPC/KernelManager.swift': '@MainActor\nfinal class KernelManager {\n    func f() { guard !switching else { return } }\n}\n',
    'Sources/Model/TunnelDNSLedger.swift': 'final class TunnelDNSLedger {\n    func a() { txnLock.acquire() }\n    let s = stateLock\n}\n',
}

CARD_BG = 'legacy cardBg token reference found'
RAW_COLOR = 'raw color literal found'
MOTION = 'withAnimation bypasses DS.Motion.resolve'
ONCHANGE = 'deprecated single-parameter onChange closure'
JSONDECODER = 'static JSONDecoder cache is unsafe'
GRAPHIC_TEXT = 'Text/Label uses a graphic DS.Palette token'

REGEX_LINE_RE = re.compile(r'regex_literal_expr[^\n]*?text="((?:\\.|[^"\\])*)"')
MARK_NUM_RE = re.compile(r'MARK(\d+)')

FUZZ_OPERANDS = ['a', '10', 'a[0]', '(a)', 'foo()', '$0', '`return`', '变量', 'a!', 'a?', 'Array<Int>', 'g<Int>', 'true', '"txt"']
FUZZ_OPS = ['=', '+', '-', '==', '>=', '>', '!', '?', '??', '&&', '||', '>>', '~', '*', '%', '+=', '!=']

CASES = [
    ('baseline valid repo', {}, False, None),
    ('text uses graphic accent on one line', {'Sources/UI/Bad.swift': 'Text("x").foregroundColor(DS.Palette.accent)\n'}, True, GRAPHIC_TEXT),
    ('text uses graphic error multiline modifier', {'Sources/UI/Bad.swift': 'Text(err)\n    .font(.dsBody)\n    .foregroundColor(\n        DS.Palette.error\n    )\n'}, True, GRAPHIC_TEXT),
    ('text ternary graphic warn', {'Sources/UI/Bad.swift': 'Text(ok ? "a" : "b").foregroundColor(ok ? DS.Palette.ok : DS.Palette.warn)\n'}, True, GRAPHIC_TEXT),
    ('Label uses graphic info', {'Sources/UI/Bad.swift': 'Label("网络", systemImage: "wifi").foregroundStyle(DS.Palette.info)\n'}, True, GRAPHIC_TEXT),
    ('text uses accentText okText allowed', {'Sources/UI/Good2.swift': 'Text("a").foregroundColor(DS.Palette.accentText)\nText("b").foregroundColor(DS.Palette.okText)\n'}, False, None),
    ('text uses accent.opacity for background only allowed', {'Sources/UI/Good2.swift': 'Text("a").foregroundColor(.primary).background(Capsule().fill(DS.Palette.accent.opacity(0.12)))\n'}, False, None),
    ('graphic token on Image allowed', {'Sources/UI/Good2.swift': 'Image(systemName: "star").foregroundColor(DS.Palette.warn)\n'}, False, None),
    ('graphic token in comment ignored', {'Sources/UI/Good2.swift': '// Text("x").foregroundColor(DS.Palette.accent)\nText("ok")\n'}, False, None),
    ('graphic token in bare regex ignored', {'Sources/UI/Good2.swift': 'let r = /DS.Palette.accent/\nText("ok")\n'}, False, None),
    ('dsSelectable wrapper with graphic inner fails', {'Sources/UI/Bad.swift': 'Text("x").foregroundColor(DS.Palette.accent.dsSelectable(sel))\n'}, True, GRAPHIC_TEXT),
    ('bare regex hides cardBg', {'Sources/UI/Bad.swift': 'let r = /Palette.cardBg/\n'}, False, None),
    ('bare regex hides raw color', {'Sources/UI/Bad.swift': 'let r = /Color(red: 1, green: 0, blue: 0)/\n'}, False, None),
    ('bare regex hides withAnimation', {'Sources/UI/Bad.swift': 'let r = /withAnimation(DS.Motion.micro)/\n'}, False, None),
    ('bare regex escaped slash', {'Sources/UI/Bad.swift': 'let r = /a\\/Palette.cardBg/\n'}, False, None),
    ('bare regex after return', {'Sources/UI/Bad.swift': 'func f() -> Regex<Substring> { return /Palette.cardBg/ }\n'}, False, None),
    ('bare regex after ternary', {'Sources/UI/Bad.swift': 'let r = c ? /Palette.cardBg/ : /x/\n'}, False, None),
    ('bare regex after prefix not', {'Sources/UI/Bad.swift': 'let b = !/Palette.cardBg/.isEmpty\n'}, False, None),
    ('bare regex after paren', {'Sources/UI/Bad.swift': 'foo(/Palette.cardBg/)\n'}, False, None),
    ('bare regex after case', {'Sources/UI/Bad.swift': 'switch s { case /Palette.cardBg/: break }\n'}, False, None),
    ('assign operator run is not regex', {'Sources/UI/Bad.swift': 'let r=/Palette.cardBg/\n'}, True, CARD_BG),
    ('bare regex starts with equals', {'Sources/UI/Bad.swift': 'let r = /=Palette.cardBg/\n'}, False, None),
    ('bare regex then cardBg code', {'Sources/UI/Bad.swift': 'let r = /x/; let c = DS.Palette.cardBg\n'}, True, CARD_BG),
    ('bare regex then raw color code', {'Sources/UI/Bad.swift': 'let r = /x/; let c = Color(red: 1, green: 0, blue: 0)\n'}, True, RAW_COLOR),
    ('division is not regex', {'Sources/UI/Bad.swift': 'let x = a / Palette.cardBg / b\n'}, True, CARD_BG),
    ('paren division is not regex', {'Sources/UI/Bad.swift': 'let x = (a) / Palette.cardBg / b\n'}, True, CARD_BG),
    ('subscript division is not regex', {'Sources/UI/Bad.swift': 'let x = a[0] / Palette.cardBg / b\n'}, True, CARD_BG),
    ('number division is not regex', {'Sources/UI/Bad.swift': 'let x = 1 / Palette.cardBg / 2\n'}, True, CARD_BG),
    ('force unwrap division is not regex', {'Sources/UI/Bad.swift': 'let x = a! / Palette.cardBg / b\n'}, True, CARD_BG),
    ('assign space before slash is not regex', {'Sources/UI/Bad.swift': 'let r =/Palette.cardBg/\n'}, True, CARD_BG),
    ('assign space after slash is regex', {'Sources/UI/Bad.swift': 'let r= /Palette.cardBg/\n'}, False, None),
    ('division no spaces', {'Sources/UI/Bad.swift': 'let x = a/Palette.cardBg/b\n'}, True, CARD_BG),
    ('division space before slash is regex', {'Sources/UI/Bad.swift': 'let x = a /Palette.cardBg/b\n'}, False, None),
    ('division no space before slash only', {'Sources/UI/Bad.swift': 'let x = a/ Palette.cardBg/b\n'}, True, CARD_BG),
    ('operator run plus nospace', {'Sources/UI/Bad.swift': 'let x = a+/Palette.cardBg/b\n'}, True, CARD_BG),
    ('operator run plus space before', {'Sources/UI/Bad.swift': 'let x = a +/Palette.cardBg/b\n'}, False, None),
    ('operator run minus nospace', {'Sources/UI/Bad.swift': 'let x = a-/Palette.cardBg/b\n'}, True, CARD_BG),
    ('operator run minus space before', {'Sources/UI/Bad.swift': 'let x = a -/Palette.cardBg/b\n'}, False, None),
    ('operator run eq nospace', {'Sources/UI/Bad.swift': 'let x = a=/Palette.cardBg/b\n'}, True, CARD_BG),
    ('operator run eq space before', {'Sources/UI/Bad.swift': 'let x = a =/Palette.cardBg/b\n'}, True, CARD_BG),
    ('operator run eqeq nospace', {'Sources/UI/Bad.swift': 'let x = a==/Palette.cardBg/b\n'}, True, CARD_BG),
    ('operator run eqeq space before', {'Sources/UI/Bad.swift': 'let x = a ==/Palette.cardBg/b\n'}, False, None),
    ('operator run ge nospace', {'Sources/UI/Bad.swift': 'let x = a>=/Palette.cardBg/b\n'}, True, CARD_BG),
    ('operator run ge space before', {'Sources/UI/Bad.swift': 'let x = a >=/Palette.cardBg/b\n'}, False, None),
    ('operator run gt nospace', {'Sources/UI/Bad.swift': 'let x = a>/Palette.cardBg/b\n'}, True, CARD_BG),
    ('operator run gt space before', {'Sources/UI/Bad.swift': 'let x = a >/Palette.cardBg/b\n'}, False, None),
    ('operator run shift nospace', {'Sources/UI/Bad.swift': 'let x = a>>/Palette.cardBg/b\n'}, True, CARD_BG),
    ('operator run shift space before', {'Sources/UI/Bad.swift': 'let x = a >>/Palette.cardBg/b\n'}, False, None),
    ('operator run bang nospace', {'Sources/UI/Bad.swift': 'let x = a!/Palette.cardBg/b\n'}, True, CARD_BG),
    ('operator run bang space before', {'Sources/UI/Bad.swift': 'let x = a !/Palette.cardBg/b\n'}, False, None),
    ('operator run question nospace', {'Sources/UI/Bad.swift': 'let x = a?/Palette.cardBg/b\n'}, True, CARD_BG),
    ('operator run question space before', {'Sources/UI/Bad.swift': 'let x = a ?/Palette.cardBg/b\n'}, True, CARD_BG),
    ('operator run nil coalesce nospace', {'Sources/UI/Bad.swift': 'let x = a??/Palette.cardBg/b\n'}, True, CARD_BG),
    ('operator run nil coalesce space before', {'Sources/UI/Bad.swift': 'let x = a ??/Palette.cardBg/b\n'}, False, None),
    ('operator run and nospace', {'Sources/UI/Bad.swift': 'let x = a&&/Palette.cardBg/b\n'}, True, CARD_BG),
    ('operator run and space before', {'Sources/UI/Bad.swift': 'let x = a &&/Palette.cardBg/b\n'}, False, None),
    ('operator run or nospace', {'Sources/UI/Bad.swift': 'let x = a||/Palette.cardBg/b\n'}, True, CARD_BG),
    ('operator run or space before', {'Sources/UI/Bad.swift': 'let x = a ||/Palette.cardBg/b\n'}, False, None),
    ('operator run tilde nospace', {'Sources/UI/Bad.swift': 'let x = a~/Palette.cardBg/b\n'}, True, CARD_BG),
    ('operator run tilde space before', {'Sources/UI/Bad.swift': 'let x = a ~/Palette.cardBg/b\n'}, False, None),
    ('prefix double bang regex', {'Sources/UI/Bad.swift': 'let b = !!/Palette.cardBg/.isEmpty\n'}, False, None),
    ('prefix double minus regex', {'Sources/UI/Bad.swift': 'let b = --/Palette.cardBg/\n'}, False, None),
    ('try question regex', {'Sources/UI/Bad.swift': 'func f() throws -> Bool { try?/Palette.cardBg/.isEmpty }\n'}, False, None),
    ('try bang regex', {'Sources/UI/Bad.swift': 'func f() throws -> Bool { try!/Palette.cardBg/.isEmpty }\n'}, False, None),
    ('as question regex', {'Sources/UI/Bad.swift': 'let x = a as?/Palette.cardBg/\n'}, False, None),
    ('bang space division', {'Sources/UI/Bad.swift': 'let x = a! / Palette.cardBg / b\n'}, True, CARD_BG),
    ('question space division', {'Sources/UI/Bad.swift': 'let x = a? / Palette.cardBg / b\n'}, True, CARD_BG),
    ('bang space regex', {'Sources/UI/Bad.swift': 'let x = a! /Palette.cardBg/\n'}, False, None),
    ('question space regex', {'Sources/UI/Bad.swift': 'let x = a? /Palette.cardBg/\n'}, False, None),
    ('generic close division nospace', {'Sources/UI/Bad.swift': 'func g<T>(_ x: T) -> Int { 0 }\nlet y = g<Int>/Palette.cardBg/b\n'}, True, CARD_BG),
    ('generic nested close division', {'Sources/UI/Bad.swift': 'func g<T>(_ x: T) -> Int { 0 }\nlet y = g<Array<Int>>/Palette.cardBg/b\n'}, True, CARD_BG),
    ('generic close space before slash', {'Sources/UI/Bad.swift': 'func g<T>(_ x: T) -> Int { 0 }\nlet y = g<Int> /Palette.cardBg/b\n'}, False, None),
    ('generic close spaced division', {'Sources/UI/Bad.swift': 'func g<T>(_ x: T) -> Int { 0 }\nlet y = g<Int> / Palette.cardBg / b\n'}, True, CARD_BG),
    ('generic optional close division', {'Sources/UI/Bad.swift': 'let y = Array<Int>?/Palette.cardBg/b\n'}, True, CARD_BG),
    ('generic force close division', {'Sources/UI/Bad.swift': 'let y = Array<Int>!/Palette.cardBg/b\n'}, True, CARD_BG),
    ('paren call division nospace', {'Sources/UI/Bad.swift': 'let x = foo()/Palette.cardBg/b\n'}, True, CARD_BG),
    ('subscript division nospace', {'Sources/UI/Bad.swift': 'let x = a[0]/Palette.cardBg/b\n'}, True, CARD_BG),
    ('paren newline regex', {'Sources/UI/Bad.swift': 'func f() {\n print(1)\n /Palette.cardBg/\n}\n'}, False, None),
    ('bracket newline regex', {'Sources/UI/Bad.swift': 'func f() {\n let a = [1]\n a[0]\n /Palette.cardBg/\n}\n'}, False, None),
    ('brace newline regex', {'Sources/UI/Bad.swift': 'func f() {\n if true { }\n /Palette.cardBg/\n}\n'}, False, None),
    ('newline space division', {'Sources/UI/Bad.swift': 'func f() -> Int { let a = 10, b = 2, c = 5\nreturn a\n / Palette.cardBg / c\n}\n'}, True, CARD_BG),
    ('block comment newline regex', {'Sources/UI/Bad.swift': 'let x = 1 /*\n*/ /Palette.cardBg/\n'}, False, None),
    ('block comment same line regex', {'Sources/UI/Bad.swift': 'let x = 1 /* c */ /Palette.cardBg/\n'}, False, None),
    ('line comment newline regex', {'Sources/UI/Bad.swift': 'let x = 1 // c\n/Palette.cardBg/\n'}, False, None),
    ('bare regex double slash falls back to division operand', {'Sources/UI/Bad.swift': 'let x = /Palette.cardBg//\n'}, True, CARD_BG),
    ('double slash before body falls back to line comment', {'Sources/UI/Bad.swift': 'let x = a //Palette.cardBg/ b\n'}, False, None),
    ('escaped slash pair in bare regex is valid', {'Sources/UI/Bad.swift': 'let r = /a\\/\\/Palette.cardBg/\n'}, False, None),
    ('double slash newline then slash is regex', {'Sources/UI/Bad.swift': 'let x = a // c\n/Palette.cardBg/\n'}, False, None),
    ('backtick division', {'Sources/UI/Bad.swift': 'let `return` = 10\nlet x = `return` / Palette.cardBg / b\n'}, True, CARD_BG),
    ('dollar shorthand division', {'Sources/UI/Bad.swift': 'let x = $0 / Palette.cardBg / 2\n'}, True, CARD_BG),
    ('unicode identifier division', {'Sources/UI/Bad.swift': 'let 变量 = 10\nlet x = 变量 / Palette.cardBg / b\n'}, True, CARD_BG),
    ('hex literal division', {'Sources/UI/Bad.swift': 'let x = 0x1F / Palette.cardBg / 2\n'}, True, CARD_BG),
    ('float literal division', {'Sources/UI/Bad.swift': 'let x = 1.0 / Palette.cardBg / 2\n'}, True, CARD_BG),
    ('ternary no spaces fail', {'Sources/UI/Bad.swift': 'let x = a ?/Palette.cardBg/ : /b/\n'}, True, CARD_BG),
    ('nil coalesce division', {'Sources/UI/Bad.swift': 'let x = a ?? b / Palette.cardBg / c\n'}, True, CARD_BG),
    ('comparison division', {'Sources/UI/Bad.swift': 'let x = a > b / Palette.cardBg / c\n'}, True, CARD_BG),
    ('shift division', {'Sources/UI/Bad.swift': 'let x = a >> b / Palette.cardBg / c\n'}, True, CARD_BG),
    ('extended regex hides cardBg', {'Sources/UI/Bad.swift': 'let r = #/Palette.cardBg/#\n'}, False, None),
    ('extended regex hides raw color', {'Sources/UI/Bad.swift': 'let r = #/Color(red: 1, green: 0, blue: 0)/#\n'}, False, None),
    ('extended regex hides withAnimation', {'Sources/UI/Bad.swift': 'let r = #/withAnimation(DS.Motion.micro)/#\n'}, False, None),
    ('extended regex multiline hides cardBg', {'Sources/UI/Bad.swift': 'let r = #/\nPalette.cardBg\n/#\n'}, False, None),
    ('extended regex multiline hides raw color', {'Sources/UI/Bad.swift': 'let r = #/\nColor(red: 1, green: 0, blue: 0)\n/#\n'}, False, None),
    ('extended regex multiline then code', {'Sources/UI/Bad.swift': 'let r = #/\nPalette.cardBg\n/#\nlet c = DS.Palette.cardBg\n'}, True, CARD_BG),
    ('extended double hash hides cardBg', {'Sources/UI/Bad.swift': 'let r = ##/Palette.cardBg/#still/##\n'}, False, None),
    ('extended escaped closing hides cardBg', {'Sources/UI/Bad.swift': 'let r = #/a\\/#Palette.cardBg/#\n'}, False, None),
    ('extended double slash then code', {'Sources/UI/Bad.swift': 'let r = #/a//Palette.cardBg/#; let c = DS.Palette.cardBg\n'}, True, CARD_BG),
    ('extended block comment then code', {'Sources/UI/Bad.swift': 'let r = #/a/*Palette.cardBg*/#; let c = DS.Palette.cardBg\n'}, True, CARD_BG),
    ('bare regex in interpolation', {'Sources/UI/Bad.swift': 'let s = "\\(/Palette.cardBg/)"\n'}, False, None),
    ('extended regex in interpolation then code', {'Sources/UI/Bad.swift': 'let s = "\\(#/Palette.cardBg/#)"\nlet c = DS.Palette.cardBg\n'}, True, CARD_BG),
    ('bare regex in string', {'Sources/UI/Bad.swift': 'let s = "/Palette.cardBg/"\n'}, False, None),
    ('extended regex in string', {'Sources/UI/Bad.swift': 'let s = "#/Palette.cardBg/#"\n'}, False, None),
    ('extended regex in multiline string', {'Sources/UI/Bad.swift': 'let s = """\n#/Palette.cardBg/#\n"""\n'}, False, None),
    ('extended regex in block comment', {'Sources/UI/Bad.swift': '/* #/Palette.cardBg/# */\n'}, False, None),
    ('line comment still comment', {'Sources/UI/Bad.swift': '// Palette.cardBg\n'}, False, None),
    ('raw color in interpolation', {'Sources/UI/Bad.swift': 'let s = "\\(Color(red: 1, green: 0, blue: 0))"\n'}, True, RAW_COLOR),
    ('withAnimation variable', {'Sources/UI/Bad.swift': 'withAnimation(anim) { x = 1 }\n'}, True, MOTION),
    ('onChange two param ok', {'Sources/UI/Bad.swift': '.onChange(of: x) { old, new in }\n'}, False, None),
    ('onChange single param', {'Sources/UI/Bad.swift': '.onChange(of: x) { newValue in }\n'}, True, ONCHANGE),
    ('static JSONDecoder Foundation', {'Sources/UI/Bad.swift': 'static let decoder = Foundation.JSONDecoder()\n'}, True, JSONDECODER),
]


def prepare_repo():
    root = Path(tempfile.mkdtemp(prefix='design-audit-test-'))
    for d in ['Scripts', 'Sources/UI', 'Sources/App', 'Sources/XPC', 'Sources/Model']:
        (root / d).mkdir(parents=True, exist_ok=True)
    shutil.copy2(AUDIT, root / 'Scripts' / 'design-audit.sh')
    for rel, content in BASE_FILES.items():
        path = root / rel
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(content, encoding='utf-8')
    return root


def extract_strip_swift():
    script = AUDIT.read_text(encoding='utf-8')
    body = script.split("<<'PY'\n", 1)[1].rsplit('\nPY\n', 1)[0]
    ns = {'__name__': 'design_audit_embedded'}
    exec(body, ns)
    return ns['strip_swift']


def gen_fuzz_cases(rng, total):
    out = []
    mid = 0
    for _ in range(total):
        mode = rng.randrange(14)

        def mk_body():
            nonlocal mid
            extra = rng.choice(['', 'abc', 'Palette\\.cardBg', 'x\\/y', '[a-z]+', '=z', '.*+', '\\n', 'a\\\\b', '\\/'])
            s = f'MARK{mid}{extra}'
            mid += 1
            return s

        rb = mk_body()
        if mode == 0:
            op = rng.choice(FUZZ_OPS)
            ws_b = rng.choice(['', ' ', '\n', '\t'])
            ws_a = rng.choice(['', ' ', '\n', '\t'])
            src = f'let x = {rng.choice(FUZZ_OPERANDS)}{ws_b}{op}/{rb}/{ws_a}b\n'
        elif mode == 1:
            ws_b = rng.choice(['', ' ', '\n', '  ', '\t'])
            ws_a = rng.choice(['', ' ', '\n'])
            src = f'let x = {rng.choice(FUZZ_OPERANDS)}{ws_b}/{rb}/{ws_a}b\n'
        elif mode == 2:
            ws = rng.choice(['\n', '\n ', '\n  ', '; ', '\n/*c*/\n', '\n//c\n', '\r\n', '\n//comment\n'])
            tail = rng.choice(['let y = 1\n', '', ' / b\n', '\n/other/\n'])
            src = f'func f() {{\nlet a = 10{ws}/{rb}/{tail}}}\n'
        elif mode == 3:
            gen = rng.choice(['g<Int>', 'g<Array<Int>>', 'Array<Int>?', 'Array<Int>!', 'g< Int >', 'g<A, B>', 'foo() as? Array<Int>', 'Array<Dictionary<String, Int>>'])
            ws_b = rng.choice(['', ' ', '\n'])
            ws_a = rng.choice(['', ' '])
            tail = rng.choice(['b', '/b', 'b / c', 'b / 2'])
            src = f'let x = {gen}{ws_b}/{rb}/{ws_a}{tail}\n'
        elif mode == 4:
            post = rng.choice(['!', '?', '!!', '??', '!?', '?!', '!\n'])
            ws_b = rng.choice(['', ' ', '\n'])
            ws_a = rng.choice(['', ' '])
            src = f'let x = {rng.choice(FUZZ_OPERANDS)}{post}{ws_b}/{rb}/{ws_a}b\n'
        elif mode == 5:
            pre = rng.choice(['!!', '!-', '-!', 'try!', 'try?', '!~', '-', '+', '!', 'try', 'await', 'return'])
            ws = rng.choice(['', ' ', '\n'])
            src = f'let x = {pre}{ws}/{rb}/\n'
        elif mode == 6:
            tern = rng.choice(['? /', '?/', '?  /', '\n?\n/', '??/', '?? /'])
            tail = rng.choice([' : /z/', '', '/z/'])
            src = f'let x = cond {tern} {rb}/ {tail}\n'
        elif mode == 7:
            kw = rng.choice(['return', 'in', 'case', 'throw', 'try', 'await', 'else', 'let', 'var', 'as', 'is'])
            ws = rng.choice(['', ' ', '\n'])
            src = f'let x = {kw}{ws}/{rb}/\n'
        elif mode == 8:
            hashes = rng.choice(['#', '##', '###'])
            close = '/' + hashes
            inner = rng.choice([rb, f'{rb}//', f'{rb}/*c*/', f'//{rb}', f'{rb}/'])
            ws = rng.choice([' ', '\n', ''])
            src = f'let x = {rng.choice(FUZZ_OPERANDS)}{ws}{hashes}/{inner}{close}\n'
        elif mode == 9:
            src = rng.choice([
                f'let s = "\\( /{rb}/ + 2 )"\n',
                f'let s = "\\( #/{rb}/# )"\n',
                f'let s = "\\( /{rb}/ )"\n',
            ])
        elif mode == 10:
            pre_c = rng.choice(['/*c*/', '/* c\n d */', '// comment\n', '/**/'])
            src = f'let x = a {pre_c}/{rb}/\n'
        elif mode == 11:
            src = rng.choice([
                f'let r = /{rb}//\n',
                f'let r = a /{rb}// b\n',
                f'let r = /{rb}/ // comment\n',
                f'let r = a // comment\n /{rb}/\n',
            ])
        elif mode == 12:
            parts = [rng.choice(['/', '+', '-', '*', '==', '?', ':']) for _ in range(rng.randint(2, 5))]
            ws1 = rng.choice(['', ' '])
            ws2 = rng.choice(['', ' '])
            s = 'let x = a'
            for op in parts:
                operand = rng.choice(['a', 'b', '/' + rb + '/'])
                ws2_use = ' ' if (ws2 == '' and operand.startswith('/') and op.endswith('/')) else ws2
                s += f'{ws1}{op}{ws2_use}{operand}'
            src = s + '\n'
        else:
            src = rng.choice([
                f'func f() -> Regex<Substring> {{ return /{rb}/ }}\n',
                f'let f = {{ (x: Int) in /{rb}/ }}\n',
                f'if true {{ }} else {{ }}\n/{rb}/\n',
                f'let arr = [{rng.choice(FUZZ_OPERANDS)}]\n/{rb}/\n',
            ])
        out.append(src)
    return out


def parse_frontend_batch(paths, timeout=20):
    cmd = ['xcrun', 'swift-frontend', '-dump-parse', '-enable-bare-slash-regex']
    for p in paths:
        cmd += ['-primary-file', str(p)]
    r = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout)
    out = {}
    matches = list(re.finditer(r'\(source_file "([^"]+)"', r.stdout))
    for idx, m in enumerate(matches):
        end = matches[idx + 1].start() if idx + 1 < len(matches) else len(r.stdout)
        block = r.stdout[m.end():end]
        fn = Path(m.group(1)).name
        markers = set()
        for line in block.splitlines():
            if 'regex_literal_expr' in line:
                markers.update(MARK_NUM_RE.findall(line))
        err = any(f'{fn}:' in line and ': error:' in line for line in r.stderr.splitlines())
        out[fn] = None if err else markers
    return out


def run_compiler_fuzz():
    if sys.platform != 'darwin' or shutil.which('xcrun') is None:
        print('✓ 编译器 fuzz（非 macOS 或缺 xcrun，跳过编译器对拍）')
        return True
    strip_swift = extract_strip_swift()
    total = int(os.environ.get('DESIGN_AUDIT_FUZZ_COUNT', '4000'))
    seed = int(os.environ.get('DESIGN_AUDIT_FUZZ_SEED', '20261228'))
    rng = random.Random(seed)
    cases = gen_fuzz_cases(rng, total)
    tmp = Path(tempfile.mkdtemp(prefix='design-audit-fuzz-'))
    valid = 0
    mismatches = []
    try:
        for start in range(0, len(cases), 200):
            batch = cases[start:start + 200]
            paths = []
            for i, src in enumerate(batch):
                p = tmp / f'f{i}.swift'
                p.write_text(src, encoding='utf-8')
                paths.append(p)
            try:
                parsed = parse_frontend_batch(paths)
            except subprocess.TimeoutExpired:
                mismatches.append(('BATCH TIMEOUT', set(), set(), ''))
                continue
            for src, p in zip(batch, paths):
                comp = parsed.get(p.name)
                if comp is None:
                    continue
                valid += 1
                markers_all = set(MARK_NUM_RE.findall(src))
                stripped = strip_swift(src)
                ours = markers_all - set(MARK_NUM_RE.findall(stripped))
                if comp != ours:
                    mismatches.append((src, comp, ours, stripped))
        if not mismatches and valid > 0:
            print(f'✓ 编译器随机 fuzz 对拍（生成 {len(cases)} 条 / 语法合法 {valid} 条 / seed={seed}）')
            return True
        print(f'✗ 编译器随机 fuzz 对拍失败：生成 {len(cases)} 条，合法 {valid} 条，不一致 {len(mismatches)} 条（seed={seed}）')
        for src, comp, ours, stripped in mismatches[:10]:
            print(f'    compiler={comp} ours={ours}\n    src={src!r}\n    stripped={stripped!r}')
        return False
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


def main():
    if not AUDIT.is_file():
        print(f'✗ 缺少扫描脚本：{AUDIT}')
        return 1
    passed = 0
    failed = 0
    for name, files, expect_fail, needle in CASES:
        root = prepare_repo()
        try:
            for rel, content in files.items():
                path = root / rel
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_text(content, encoding='utf-8')
            proc = subprocess.run(
                ['/bin/bash', str(root / 'Scripts' / 'design-audit.sh')],
                cwd=root,
                capture_output=True,
                text=True,
                timeout=30,
            )
            output = proc.stdout + proc.stderr
            failed_as_expected = proc.returncode != 0
            ok = failed_as_expected == expect_fail
            if ok and expect_fail and needle:
                ok = needle in output
            if ok and not expect_fail:
                ok = 'FAIL:' not in output
            if ok:
                passed += 1
                print(f'✓ {name}')
            else:
                failed += 1
                detail = next((line for line in output.splitlines() if 'FAIL:' in line), '')
                print(f'✗ {name}（rc={proc.returncode}，期望失败={expect_fail}）{detail}')
        finally:
            shutil.rmtree(root, ignore_errors=True)
    if not run_compiler_fuzz():
        failed += 1
    else:
        passed += 1
    print(f'设计审计回归：{passed} 通过 / {failed} 失败')
    return 1 if failed else 0


if __name__ == '__main__':
    sys.exit(main())
