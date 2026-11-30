#!/bin/bash
# Offline test for kernel-patches/call-watch.sh's capture cap (2026-11-30): a capture that reaches
# CALL_WATCH_CAP_BYTES (default 2 GiB) or CALL_WATCH_CAP_SECS (default 4 h) is stopped and classified
# through stop_and_classify, the same path as a call end (kept gzipped if the kernel log shows a crash
# in that segment's window, deleted if clean), and the next poll starts a fresh segment. Before this,
# a "call" that never ended (11-17 → 11-30 on katana) grew one usbmon file to 94 GB, and classifying
# it at stop outran the unit's 90 s TimeoutStopSec, so systemd SIGKILLed the trap.
# No sysfs, no sudo, no usbmon: sudo, journalctl, kiyo_port and state_describe are shell stubs, and
# a capture is a sleep process. The journalctl stub honours --since: its lines carry an epoch.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
pass=0; fail=0
ok()  { echo "  [ok]   $1"; pass=$((pass+1)); }
bad() { echo "  [FAIL] $1"; fail=$((fail+1)); }
has() { grep -qF -- "$2" <<<"$1"; }

tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT

# Stubs shared by every case. Defined before sourcing (sudo, journalctl: the script defines neither)
# and re-defined after it where the script has its own (kiyo_port, state_describe).
STUBS='
sudo() {
    [ "${1:-}" = -n ] && shift
    if [ "${1:-}" = dd ]; then          # a capture: create its file, then run until killed
        local a of=""; for a in "$@"; do case "$a" in of=*) of=${a#of=} ;; esac; done
        : > "$of"; exec sleep 300
    fi
    "$@"
}
# JOURNAL holds "<epoch>|<kernel line>" entries; print the ones at or after --since, like journalctl -k
journalctl() {
    local since="" l s
    while [ $# -gt 0 ]; do [ "$1" = --since ] && { since="$2"; shift; }; shift; done
    s=$(date -d "$since" +%s)
    while IFS= read -r l; do
        [ -n "$l" ] && [ "${l%%|*}" -ge "$s" ] && printf "%s\n" "${l#*|}"
    done <<<"${JOURNAL:-}"
    return 0
}
'

# run_case <name> <capture bytes> <segment age s> <journal entries "<age s>|<line>"> [env...]
run_case() {
    local name="$1" bytes="$2" age="$3" journal="$4"; shift 4
    local d="$tmp/$name"; mkdir -p "$d/auto" "$d/cap"
    env "$@" CALL_WATCH_SOURCE_ONLY=1 CALL_WATCH_AUTO_DIR="$d/auto" CALL_WATCH_CAPTURE_DIR="$d/cap" \
        KIYO_STATE_ROOT="$d/state" JAGES="$journal" BYTES="$bytes" AGE="$age" D="$d" STUBS="$STUBS" \
        bash -c '
        eval "$STUBS"
        now=$(date +%s); JOURNAL=""
        while IFS= read -r l; do [ -n "$l" ] && JOURNAL+="$(( now - ${l%%|*} ))|${l#*|}"$'"'"'\n'"'"'; done <<<"$JAGES"
        . "$0" || { echo "sourced=no"; exit 0; }
        echo "sourced=yes"
        echo "cap_bytes=${CAP_BYTES:-unset} cap_secs=${CAP_SECS:-unset}"
        sleep 300 & CAPTURE_PID=$!
        CAPTURE_FILE="$D/cap/auto-usbmon-test.txt"; head -c "$BYTES" /dev/zero > "$CAPTURE_FILE"
        CAPTURE_START_EPOCH=$(( now - AGE ))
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

echo "T4 size cap, crash inside the segment's window: kept, gzipped"
r=$(run_case t4 2000 60 "30|xhci_hcd 0000:00:14.0: HC died; cleaning up" CALL_WATCH_CAP_BYTES=1000)
has "$r" "CRASH EVENT" && has "$r" "kept=1" && has "$r" "file=gone" && ok "crash segment preserved as CRASH-*.txt.gz" || bad "crash path: $r"
r=$(run_case t4b 2000 60 "120|xhci_hcd 0000:00:14.0: HC died; cleaning up" CALL_WATCH_CAP_BYTES=1000)
has "$r" "CALL END — CLEAN" && has "$r" "kept=0" && ok "a crash before the segment started is not this segment's (stub honours --since)" || bad "window: $r"

echo "T5 defaults: 2 GiB, 4 h"
r=$(run_case t5 10 60 "")
has "$r" "cap_bytes=2147483648 cap_secs=14400" && ok "defaults 2147483648 B / 14400 s" || bad "defaults: $(grep cap_bytes <<<"$r")"

echo "T6 a real rollover through poll_once, in the parent shell: two segments, each with its own window"
d="$tmp/t6"; mkdir -p "$d/auto" "$d/cap"
r=$(CALL_WATCH_SOURCE_ONLY=1 CALL_WATCH_AUTO_DIR="$d/auto" CALL_WATCH_CAPTURE_DIR="$d/cap" KIYO_STATE_ROOT="$d/state" \
    CALL_WATCH_CAP_BYTES=1000 D_AUTO="$d/auto" STUBS="$STUBS" bash -c '
    eval "$STUBS"; JOURNAL=""
    . "$0" || { echo "sourced=no"; exit 0; }
    type poll_once >/dev/null 2>&1 || { echo "no poll_once"; exit 0; }
    kiyo_port() { echo 2-1; }
    state_describe() { echo "ACTIVE:python"; }
    poll_once >/dev/null                                  # poll 1: call start, segment A
    a_file=$CAPTURE_FILE a_pid=$CAPTURE_PID a_start=$CAPTURE_START_EPOCH a_win=$CALL_START_LOCAL
    sleep 2; JOURNAL="$(date +%s)|usb 2-1: HC died"$'"'"'\n'"'"'; sleep 2   # a crash during A
    head -c 2000 /dev/zero >> "$a_file"
    poll_once >/dev/null                                  # poll 2: A at the cap → classified, state cleared
    echo "after_rotate pid=[${CAPTURE_PID}] file=[${CAPTURE_FILE}] start=[${CAPTURE_START_EPOCH}] win=[${CALL_START_LOCAL}] last=[$LAST_STATE]"
    kill -0 "$a_pid" 2>/dev/null && echo "a_capture=alive" || echo "a_capture=stopped"
    poll_once >/dev/null                                  # poll 3: still ACTIVE → segment B
    b_file=$CAPTURE_FILE b_pid=$CAPTURE_PID b_start=$CAPTURE_START_EPOCH b_win=$CALL_START_LOCAL
    [ -n "$b_pid" ] && kill -0 "$b_pid" 2>/dev/null && echo "b_capture=alive" || echo "b_capture=missing"
    [ "$b_file" != "$a_file" ] && [ -e "$b_file" ] && echo "b_file=new" || echo "b_file=same-or-missing a=$a_file b=$b_file"
    [ "$b_start" -gt "$a_start" ] && [ "$b_win" != "$a_win" ] && echo "b_window=own" || echo "b_window=shared a=$a_win b=$b_win"
    head -c 2000 /dev/zero >> "$b_file"
    poll_once >/dev/null                                  # poll 4: B at the cap; the crash predates B
    [ -e "$b_file" ] && echo "b_after=present" || echo "b_after=gone"
    echo "kept=$(ls "$D_AUTO" | grep -c "^CRASH-.*\.txt\.gz$")"
    kill "$b_pid" 2>/dev/null; true
    ' "$ROOT/kernel-patches/call-watch.sh" 2>&1)
has "$r" "no poll_once" && bad "no poll_once: the loop body cannot be driven" || {
    has "$r" "after_rotate pid=[] file=[] start=[] win=[] last=[IDLE]" && ok "rotation clears the capture state" || bad "state after rotate: $(grep after_rotate <<<"$r")"
    has "$r" "a_capture=stopped" && ok "segment A's capture stopped" || bad "A still capturing"
    has "$r" "b_capture=alive" && has "$r" "b_file=new" && ok "segment B started with its own file" || bad "segment B: $(grep -E 'b_capture|b_file' <<<"$r")"
    has "$r" "b_window=own" && ok "segment B has its own start time and kernel-log window" || bad "window: $(grep b_window <<<"$r")"
    has "$r" "b_after=gone" && ok "B is classified CLEAN: A's crash is outside B's window" || bad "B kept: $r"
}
n=$(find "$d/auto" -maxdepth 1 -name 'CRASH-*.txt.gz' 2>/dev/null | wc -l)
[ "$n" = 1 ] && ok "exactly one CRASH-*.txt.gz (segment A's)" || bad "kept $n CRASH files"

echo "T7 the stop path fits the unit's stop timeout"
unit="$ROOT/call-watch.service"
t=$(sed -n 's/^TimeoutStopSec=\([0-9]*\)$/\1/p' "$unit")
[ -n "$t" ] && [ "$t" -ge 120 ] && ok "call-watch.service TimeoutStopSec=$t (≥ 120; measured worst case ~10 s for 2 GiB)" || bad "TimeoutStopSec '${t}' in $unit"
grep -qE '^[[:space:]]+gzip -1 ' "$ROOT/kernel-patches/call-watch.sh" && ! grep -qE 'gzip -9' "$ROOT/kernel-patches/call-watch.sh" \
    && ok "crash segments use gzip -1 (7 s for 2 GiB on katana; -9 took 46 s)" || bad "gzip level"

echo
echo "call-watch cap: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
