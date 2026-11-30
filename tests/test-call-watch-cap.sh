#!/bin/bash
# Offline test for kernel-patches/call-watch.sh's capture cap (2026-11-30): a capture that reaches
# CALL_WATCH_CAP_BYTES (default 2 GiB) or CALL_WATCH_CAP_SECS (default 4 h) is stopped and classified
# through stop_and_classify, the same path as a call end (kept gzipped if the kernel log shows a crash,
# deleted if clean), and the loop then starts a fresh segment. Before this, a "call" that never ended
# (11-17 → 11-30 on katana) grew one usbmon file to 94 GB.
# No sysfs, no sudo, no usbmon: sudo and journalctl are shell stubs, the capture is a sleep process.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
pass=0; fail=0
ok()  { echo "  [ok]   $1"; pass=$((pass+1)); }
bad() { echo "  [FAIL] $1"; fail=$((fail+1)); }

tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT

# run_case <name> <capture bytes> <capture age s> <journal text> [env...] — prints the case's results as k=v lines
run_case() {
    local name="$1" bytes="$2" age="$3" journal="$4"; shift 4
    local d="$tmp/$name"; mkdir -p "$d/auto" "$d/cap"
    env "$@" CALL_WATCH_SOURCE_ONLY=1 CALL_WATCH_AUTO_DIR="$d/auto" CALL_WATCH_CAPTURE_DIR="$d/cap" \
        KIYO_STATE_ROOT="$d/state" JOURNAL="$journal" BYTES="$bytes" AGE="$age" D="$d" \
        bash -c '
        sudo() { [ "${1:-}" = -n ] && shift; "$@"; }
        journalctl() { [ -n "$JOURNAL" ] && printf "%s\n" "$JOURNAL"; return 0; }
        . "$0" || { echo "sourced=no"; exit 0; }
        echo "sourced=yes"
        echo "cap_bytes=${CAP_BYTES:-unset} cap_secs=${CAP_SECS:-unset}"
        sleep 300 & CAPTURE_PID=$!
        CAPTURE_FILE="$D/cap/auto-usbmon-test.txt"; head -c "$BYTES" /dev/zero > "$CAPTURE_FILE"
        CAPTURE_START_EPOCH=$(( $(date +%s) - AGE ))
        CALL_START_LOCAL=$(date -d "@$CAPTURE_START_EPOCH" "+%Y-%m-%d %H:%M:%S"); CALL_PROV=test
        pid=$CAPTURE_PID
        if type rotate_if_capped >/dev/null 2>&1; then
            out=$(rotate_if_capped); rc=$?
        else
            out="no rotate_if_capped"; rc=99
        fi
        echo "rc=$rc"
        printf "out=%s\n" "$out" | tr "\n" " "; echo
        kill -0 "$pid" 2>/dev/null && echo "capture=alive" || echo "capture=stopped"
        [ -e "$D/cap/auto-usbmon-test.txt" ] && echo "file=present" || echo "file=gone"
        echo "kept=$(ls "$D/auto" | grep -c "^CRASH-.*\.txt\.gz$")"
        kill "$pid" 2>/dev/null; true
        ' "$ROOT/kernel-patches/call-watch.sh" 2>&1
}
has() { grep -qF -- "$2" <<<"$1"; }

echo "T1 under both caps: nothing happens"
r=$(run_case t1 2000 60 "" CALL_WATCH_CAP_BYTES=10000)
has "$r" "sourced=yes" && ok "sources in test mode" || bad "does not source: $r"
has "$r" "rc=1" && ok "rotate_if_capped returns 1" || bad "rc: $(grep -o 'rc=[0-9]*' <<<"$r")"
has "$r" "capture=alive" && has "$r" "file=present" && ok "capture keeps running, file kept" || bad "capture touched: $r"

echo "T2 size cap reached, clean journal: classified CLEAN and deleted"
r=$(run_case t2 2000 60 "" CALL_WATCH_CAP_BYTES=1000)
has "$r" "rc=0" && ok "rotate_if_capped returns 0" || bad "rc: $(grep -o 'rc=[0-9]*' <<<"$r")"
has "$r" "CAPTURE CAP — size" && ok "logs the size cap" || bad "no size-cap line: $r"
has "$r" "CALL END — CLEAN" && ok "went through stop_and_classify (CLEAN)" || bad "not classified: $r"
has "$r" "capture=stopped" && has "$r" "file=gone" && ok "capture stopped, file deleted" || bad "not stopped/deleted: $r"

echo "T3 time cap reached (default 4 h), small file: rotated"
r=$(run_case t3 10 14401 "")
has "$r" "rc=0" && has "$r" "CAPTURE CAP — time" && ok "time cap fires at 4 h by default" || bad "time cap: $r"
r=$(run_case t3b 10 14000 "")
has "$r" "rc=1" && ok "no rotation before 4 h" || bad "rotated early: $r"

echo "T4 size cap with a crash in the kernel log: kept, gzipped"
r=$(run_case t4 2000 60 "xhci_hcd 0000:00:14.0: HC died; cleaning up" CALL_WATCH_CAP_BYTES=1000)
has "$r" "CRASH EVENT" && has "$r" "kept=1" && has "$r" "file=gone" && ok "crash segment preserved as CRASH-*.txt.gz" || bad "crash path: $r"

echo "T5 defaults: 2 GiB, 4 h"
r=$(run_case t5 10 60 "")
has "$r" "cap_bytes=2147483648 cap_secs=14400" && ok "defaults 2147483648 B / 14400 s" || bad "defaults: $(grep cap_bytes <<<"$r")"

echo "T6 the poll loop rotates a capped capture and starts a fresh segment"
src="$ROOT/kernel-patches/call-watch.sh"
grep -qE '^[[:space:]]+elif \[\[ "\$state" == ACTIVE:\* \]\] && rotate_if_capped; then$' "$src" \
    && ok "loop calls rotate_if_capped while ACTIVE" || bad "loop never calls rotate_if_capped"
grep -qE '^[[:space:]]+state="IDLE"[[:space:]]+# next poll' "$src" \
    && ok "after a rotation the next ACTIVE poll starts a new capture" || bad "no fresh-segment hand-off"
grep -q 'CAPTURE_START_EPOCH=$(date +%s)' "$src" && ok "capture start time recorded" || bad "CAPTURE_START_EPOCH never set at call start"

echo
echo "call-watch cap: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
