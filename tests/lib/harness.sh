#!/usr/bin/env bash
# Minimal bash test harness for arta-gateway (no bats dependency).
# Usage: source tests/lib/harness.sh; t_begin "name"; t_assert_eq ...; t_report

T_PASS=0
T_FAIL=0
T_NAME="?"

t_begin() {
    T_NAME="$1"
    printf '\n== %s ==\n' "$T_NAME"
}

t_ok() {
    T_PASS=$((T_PASS + 1))
    printf '  ok   %s\n' "$1"
}

t_fail() {
    T_FAIL=$((T_FAIL + 1))
    printf '  FAIL %s\n' "$1" >&2
}

t_assert_eq() {
    local expected="$1" actual="$2" msg="${3:-values differ}"
    if [[ "$expected" == "$actual" ]]; then t_ok "$msg"; else t_fail "$msg (expected [$expected], got [$actual])"; fi
}

t_assert_ne() {
    local a="$1" b="$2" msg="${3:-values equal}"
    if [[ "$a" != "$b" ]]; then t_ok "$msg"; else t_fail "$msg (both [$a])"; fi
}

t_assert_ok() {
    local msg="${1:-command succeeds}"; shift || true
    if "$@" >/dev/null 2>&1; then t_ok "$msg"; else t_fail "$msg (command failed: $*)"; fi
}

t_assert_fail() {
    local msg="${1:-command fails}"; shift || true
    if "$@" >/dev/null 2>&1; then t_fail "$msg (unexpected success: $*)"; else t_ok "$msg"; fi
}

t_assert_contains() {
    local haystack="$1" needle="$2" msg="${3:-contains}"
    if [[ "$haystack" == *"$needle"* ]]; then t_ok "$msg"; else t_fail "$msg (missing [$needle])"; fi
}

t_assert_match() {
    local haystack="$1" regex="$2" msg="${3:-matches}"
    if [[ "$haystack" =~ $regex ]]; then t_ok "$msg"; else t_fail "$msg (no match [$regex])"; fi
}

t_assert_file() {
    local f="$1" msg="${2:-file exists}"
    if [[ -f "$f" ]]; then t_ok "$msg"; else t_fail "$msg ($f missing)"; fi
}

t_assert_mode() {
    local f="$1" want="$2" msg="${3:-file mode}"
    local got
    got="$(stat -c %a "$f" 2>/dev/null || stat -f %Lp "$f" 2>/dev/null)"
    if [[ "$got" == "$want" ]]; then t_ok "$msg"; else t_fail "$msg (mode $got != $want)"; fi
}

t_skip() { printf '  skip %s\n' "$1"; }

t_report() {
    printf '\n-- %s: %d passed, %d failed --\n' "${T_NAME}" "$T_PASS" "$T_FAIL"
    (( T_FAIL == 0 ))
}

# Prepare an isolated runtime for module tests.
t_setup_env() {
    T_TMP="$(mktemp -d)"
    export ARTA_ETC="$T_TMP/etc"
    export ARTA_STATE="$T_TMP/state"
    export ARTA_RUN="$T_TMP/run"
    export ARTA_ROOT="$T_TMP/root"
    export ARTA_LOG="$T_TMP/arta.log"
    export ARTA_NONINTERACTIVE=1
    export ARTA_QUIET=1
    mkdir -p "$ARTA_ETC" "$ARTA_STATE" "$ARTA_RUN"
}

t_cleanup_env() {
    [[ -n "${T_TMP:-}" && -d "$T_TMP" ]] && rm -rf "$T_TMP"
}

# Source the whole library set (module tests).
t_source_all() {
    local dir="${1:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)}"
    source "$dir/lib/common.sh"
    source "$dir/lib/config.sh"
    source "$dir/lib/ui.sh"
    local f
    for f in detect xray tunnel routing firewall firewall_nft firewall_ipt exclusions \
             safeapply mikrotik diagnostics monitor backup service; do
        [[ -f "$dir/lib/$f.sh" ]] && source "$dir/lib/$f.sh"
    done
    arta_config_load
}

:
