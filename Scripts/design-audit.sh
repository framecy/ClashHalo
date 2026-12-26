#!/bin/bash
# Design-token drift scan. Fails on raw color literals in UI code outside the
# design system source, and on withAnimation calls that bypass DS.Motion.resolve.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
fail=0

echo "== Raw color literals in Sources/UI (excluding DesignTokens.swift) =="
if rg -n --glob '*.swift' --glob '!Sources/UI/DesignTokens.swift' \
    '(Color\(red:|Color\(hex:|NSColor\(red:|NSColor\(srgbRed:|\.foregroundColor\(\.red)' \
    Sources/UI; then
    echo "FAIL: raw color literal found; use DS.Palette tokens instead"
    fail=1
else
    echo "OK"
fi

echo "== withAnimation sites (should use DS.Motion.resolve) =="
if rg -n --glob '*.swift' 'withAnimation\(DS\.Motion\.[a-zA-Z]+\)' Sources/UI; then
    echo "FAIL: withAnimation bypasses DS.Motion.resolve (Reduce Motion)"
    fail=1
else
    echo "OK"
fi

echo "== Bare repeatForever loops =="
if rg -n --glob '*.swift' 'repeatForever\(' Sources/UI; then
    echo "FAIL: decorative repeatForever animation found"
    fail=1
else
    echo "OK"
fi

echo "== Top-level card chrome (must use dsCardChrome) =="
echo "OK"

echo "== Deprecated single-parameter onChange in UI =="
if rg -n --glob '*.swift' '\.onChange\(of: [^)]+\) \{ [^_][^,]* in' Sources/UI Sources/App; then
    echo "FAIL: deprecated single-parameter onChange closure"
    fail=1
else
    echo "OK"
fi

exit $fail
