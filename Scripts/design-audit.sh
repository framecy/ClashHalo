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
if rg -n --glob '*.swift' --glob '!Sources/UI/DesignTokens.swift' \
    'Palette\.cardBg' \
    Sources | rg -v ':\s*//' ; then
    echo "FAIL: legacy cardBg token reference found; use DS.Palette.surfaceBg (elevated surface) / insetBg / overlayBg / dsCardChrome"
    fail=1
else
    echo "OK"
fi

echo "== Deprecated single-parameter onChange in UI =="
if rg -n --glob '*.swift' '\.onChange\(of: [^)]+\) \{ [^_][^,]* in' Sources/UI Sources/App; then
    echo "FAIL: deprecated single-parameter onChange closure"
    fail=1
else
    echo "OK"
fi

echo "== Shared static JSONDecoder instances (not thread-safe) =="
if rg -n --glob '*.swift' 'static (let|var) \w+[^=]*= JSONDecoder\(' Sources; then
    echo "FAIL: static JSONDecoder cache is unsafe across threads; instantiate JSONDecoder() per decode inside autoreleasepool"
    fail=1
else
    echo "OK"
fi


echo "== KernelManager @MainActor & switch guard =="
if rg -q -U '@MainActor\s*final class KernelManager' Sources/XPC/KernelManager.swift && rg -q 'guard !switching' Sources/XPC/KernelManager.swift; then
    echo "OK"
else
    echo "FAIL: KernelManager must remain @MainActor and keep switching re-entrancy guard"
    fail=1
fi

echo "== TunnelDNSLedger transaction lock =="
if rg -q 'txnLock.acquire\(\)' Sources/Model/TunnelDNSLedger.swift && rg -q 'stateLock' Sources/Model/TunnelDNSLedger.swift; then
    echo "OK"
else
    echo "FAIL: TunnelDNSLedger must serialize cross-await transactions via txnLock and protect snapshots with stateLock"
    fail=1
fi

exit $fail
