#!/bin/bash
# Design-token drift scan. Fails on raw color literals in UI code outside the
# design system source, and on withAnimation calls that bypass DS.Motion.resolve.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
fail=0

# GitHub 托管 macOS runner 默认没有 ripgrep；有 rg 时用 rg，没有时回退到系统 grep。
if command -v rg >/dev/null 2>&1; then
    HAVE_RG=1
else
    HAVE_RG=0
fi

scan_swift() {
    local pattern="$1"; shift
    if [ "$HAVE_RG" = 1 ]; then
        rg -n --glob '*.swift' -- "$pattern" "$@"
    else
        grep -R -n -E --include='*.swift' -- "$pattern" "$@"
    fi
}

scan_swift_excluding_tokens() {
    local pattern="$1"; shift
    if [ "$HAVE_RG" = 1 ]; then
        rg -n --glob '*.swift' --glob '!Sources/UI/DesignTokens.swift' -- "$pattern" "$@"
    else
        grep -R -n -E --include='*.swift' --exclude='DesignTokens.swift' -- "$pattern" "$@"
    fi
}

has_match() {
    local pattern="$1"
    local file="$2"
    if [ "$HAVE_RG" = 1 ]; then
        rg -q -- "$pattern" "$file"
    else
        grep -q -E -- "$pattern" "$file"
    fi
}

echo "== Raw color literals in Sources/UI (excluding DesignTokens.swift) =="
if scan_swift_excluding_tokens \
    '(Color\(red:|Color\(hex:|NSColor\(red:|NSColor\(srgbRed:|\.foregroundColor\(\.red)' \
    Sources/UI; then
    echo "FAIL: raw color literal found; use DS.Palette tokens instead"
    fail=1
else
    echo "OK"
fi

echo "== withAnimation sites (should use DS.Motion.resolve) =="
if scan_swift 'withAnimation\(DS\.Motion\.[a-zA-Z]+\)' Sources/UI; then
    echo "FAIL: withAnimation bypasses DS.Motion.resolve (Reduce Motion)"
    fail=1
else
    echo "OK"
fi

echo "== Bare repeatForever loops =="
if scan_swift 'repeatForever\(' Sources/UI; then
    echo "FAIL: decorative repeatForever animation found"
    fail=1
else
    echo "OK"
fi

echo "== Top-level card chrome (must use dsCardChrome) =="
if scan_swift_excluding_tokens 'Palette\.cardBg' Sources \
    | grep -v -E ':[[:space:]]*//' ; then
    echo "FAIL: legacy cardBg token reference found; use DS.Palette.surfaceBg (elevated surface) / insetBg / overlayBg / dsCardChrome"
    fail=1
else
    echo "OK"
fi

echo "== Deprecated single-parameter onChange in UI =="
if scan_swift '\.onChange\(of: [^)]+\) \{ [^_][^,]* in' Sources/UI Sources/App; then
    echo "FAIL: deprecated single-parameter onChange closure"
    fail=1
else
    echo "OK"
fi

echo "== Shared static JSONDecoder instances (not thread-safe) =="
if scan_swift 'static (let|var) [A-Za-z0-9_]+[^=]*= JSONDecoder\(' Sources; then
    echo "FAIL: static JSONDecoder cache is unsafe across threads; instantiate JSONDecoder() per decode inside autoreleasepool"
    fail=1
else
    echo "OK"
fi


echo "== KernelManager @MainActor & switch guard =="
if tr '\n' ' ' < Sources/XPC/KernelManager.swift \
    | grep -q -E '@MainActor[[:space:]]+final class KernelManager' \
    && has_match 'guard !switching' Sources/XPC/KernelManager.swift; then
    echo "OK"
else
    echo "FAIL: KernelManager must remain @MainActor and keep switching re-entrancy guard"
    fail=1
fi

echo "== TunnelDNSLedger transaction lock =="
if has_match 'txnLock\.acquire\(\)' Sources/Model/TunnelDNSLedger.swift \
    && has_match 'stateLock' Sources/Model/TunnelDNSLedger.swift; then
    echo "OK"
else
    echo "FAIL: TunnelDNSLedger must serialize cross-await transactions via txnLock and protect snapshots with stateLock"
    fail=1
fi

exit $fail
