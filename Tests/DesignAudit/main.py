#!/usr/bin/env python3
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
AUDIT = ROOT / 'Scripts' / 'design-audit.sh'

BASE_FILES = {
    'Sources/UI/DesignTokens.swift': 'let token = NSColor(srgbRed: 1, green: 0, blue: 0, alpha: 1)\n',
    'Sources/UI/Good.swift': 'import SwiftUI\nstruct Good: View { var body: some View { Text("ok").foregroundColor(.secondary) } }\n',
    'Sources/XPC/KernelManager.swift': '@MainActor\nfinal class KernelManager {\n    func f() { guard !switching else { return } }\n}\n',
    'Sources/Model/TunnelDNSLedger.swift': 'final class TunnelDNSLedger {\n    func a() { txnLock.acquire() }\n    let s = stateLock\n}\n',
}

CARD_BG = 'legacy cardBg token reference found'
RAW_COLOR = 'raw color literal found'
MOTION = 'withAnimation bypasses DS.Motion.resolve'
ONCHANGE = 'deprecated single-parameter onChange closure'
JSONDECODER = 'static JSONDecoder cache is unsafe'

CASES = [
    ('baseline valid repo', {}, False, None),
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
    print(f'设计审计回归：{passed} 通过 / {failed} 失败')
    return 1 if failed else 0


if __name__ == '__main__':
    sys.exit(main())
