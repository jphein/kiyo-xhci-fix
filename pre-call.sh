#!/bin/bash
# pre-call.sh — pre-call stability ritual for the Razer Kiyo Pro
#
# Born 2026-06-10: the first clean v8.1 real-world call (61-min Brave/Meet,
# crash-evidence/2026-06-10-v8.1-clean-call/) started from a fresh enumeration
# minutes earlier; both prior v8.1 failures (05-30, 06-06) had long-lived
# camera state. Until we know whether v8.1 or fresh firmware state deserves
# the credit, run this before every call:
#
#   1. Verify the v8.1 DKMS module is the loaded uvcvideo (srcversion match)
#   2. Verify the usb-watchdog user service is running
#   3. Refuse to cycle while something holds the camera's video nodes
#   4. Link-level port cycle → fresh enumeration (fresh firmware state)
#   5. Detect USB2 fallback (SS link doesn't always retrain — observed
#      2026-06-10) and fix it by cycling the HS-side port
#   6. Verify final state: SuperSpeed (5000), autosuspend pinned off,
#      no precursors fired during the dance
#
#   ./pre-call.sh              the ritual (cycles the camera's port)
#   ./pre-call.sh --dry-run    every check, NO port cycle and no sudo: steps 4-5 say what they would do, 6 reads the
#                              current state (no intentional change to the host; reads only)
#   ./pre-call.sh --json       one JSON document on stdout instead of the lines (combines with --dry-run; a usage
#                              error is a {"tool","error"} document)
# Exit 0 = green light, join the call. 1 = read the output. 2 = usage.
# The held-camera check (step 3) is best effort: fuser sees the holders at that moment, so a program that opens
# the camera after it, or a holder fuser cannot see, is not stopped. Close the call app before running this.
# --dry-run and --json: lexicon#54 interfaces (#20). For tests, KIYO_SYSFS (default /sys) and PRECALL_MODULES
# (default /lib/modules) point at a fixture; sudo, systemctl, fuser, journalctl, uname and modinfo resolve through
# PATH (modinfo via PRECALL_MODINFO, default /usr/sbin/modinfo: tried without sudo first).
set -u
# shellcheck source=lib/kiyo-json.sh
. "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/lib/kiyo-json.sh"

KIYO_VID=1532
KIYO_PID=0e05
SYSFS=${KIYO_SYSFS:-/sys}
MODULES=${PRECALL_MODULES:-/lib/modules}
MODINFO=${PRECALL_MODINFO:-/usr/sbin/modinfo}
FAIL=0; DRY=0; JSON=0
USAGE="usage: pre-call.sh [--dry-run] [--json]"
BAD=""
for a in "$@"; do
    case "$a" in
        --dry-run) DRY=1 ;;
        --json) JSON=1 ;;
        *) BAD=${BAD:-$a} ;;   # -h/--help included: usage, exit 2
    esac
done
if [ -n "$BAD" ]; then
    if [ "$JSON" = 1 ]; then json_error pre-call "$USAGE"; else echo "$USAGE" >&2; fi
    exit 2
fi

S_STATUS=(); S_MSG=()
rec()  { S_STATUS+=("$1"); S_MSG+=("$2"); }
say()  { rec info "$1"; [ "$JSON" = 1 ] || echo "  $1"; }
ok()   { rec ok "$1";   [ "$JSON" = 1 ] || echo "  [ok]   $1"; }
warn() { rec warn "$1"; [ "$JSON" = 1 ] || echo "  [WARN] $1"; }
bad()  { rec fail "$1"; [ "$JSON" = 1 ] || echo "  [FAIL] $1"; FAIL=1; }
finish() {   # the verdict (text or JSON), then exit with FAIL
    local i sep=""
    if [ "$JSON" = 1 ]; then
        printf '{"tool":"pre-call","mode":"%s","verdict":"%s","port":%s,"speed":%s,"steps":[' \
            "$([ "$DRY" = 1 ] && echo dry-run || echo run)" "$([ "$FAIL" = 0 ] && echo green || echo not_green)" \
            "$(json_str "${PORT:-}")" "$(json_str "$( [ -n "${PORT:-}" ] && kiyo_speed "$PORT")")"
        for i in "${!S_STATUS[@]}"; do
            printf '%s{"status":"%s","msg":%s}' "$sep" "${S_STATUS[$i]}" "$(json_str "${S_MSG[$i]}")"; sep=","
        done
        printf ']}\n'
    else
        echo
        if [ "$FAIL" -eq 0 ] && [ "$DRY" = 1 ]; then
            echo "DRY RUN GREEN — the checks pass; nothing was cycled. Run without --dry-run before the call."
        elif [ "$FAIL" -eq 0 ]; then
            echo "GREEN LIGHT — join the call. (Optional: run call-watch.sh for usbmon auto-capture.)"
        else
            echo "NOT GREEN — fix the [FAIL] items above before joining."
        fi
    fi
    exit "$FAIL"
}

find_kiyo() {
    local d
    for d in "$SYSFS"/bus/usb/devices/*/; do
        [ "$(cat "$d/idVendor"  2>/dev/null)" = "$KIYO_VID" ] && \
        [ "$(cat "$d/idProduct" 2>/dev/null)" = "$KIYO_PID" ] && { basename "$d"; return 0; }
    done
    return 1
}

kiyo_speed() {
    local p="$1"
    cat "$SYSFS/bus/usb/devices/$p/speed" 2>/dev/null
}

kiyo_video_nodes() {
    # The camera's actual /dev/video* nodes — NOT hardcoded video0: after a
    # USB2 fallback the nodes shift (2026-07-10: camera was video1/video2 and
    # the old /dev/video0 check would have missed a live stream).
    local port="$1" v
    [ -z "$port" ] && return
    for v in "$SYSFS"/bus/usb/devices/"$port"/*/video4linux/video*; do
        [ -e "$v" ] && echo "/dev/$(basename "$v")"
    done
}

# Map "B-P" to the hub-port disable attribute (root ports only).
port_disable_path() {
    local bus="${1%%-*}" port="${1#*-}"
    echo "$SYSFS/bus/usb/devices/${bus}-0:1.0/usb${bus}-port${port}/disable"
}

cycle_port() {   # 0 only when the port really went off and on again (xreview r2 on #38: a failed or skipped
                 # cycle read as "fresh enumeration" and could end green)
    local dis
    dis=$(port_disable_path "$1")
    [ -e "$dis" ] || { bad "no disable attr at $dis: cannot cycle $1"; return 1; }
    if [ "$DRY" = 1 ]; then say "dry run: would cycle $1 (write 1, then 0, to $dis)"; return 0; fi
    if ! echo 1 | sudo -n tee "$dis" >/dev/null 2>&1; then
        bad "could not disable $1 ($dis): no cycle happened"; return 1
    fi
    sleep "${PRECALL_SLEEP_OFF:-3}"
    if ! echo 0 | sudo -n tee "$dis" >/dev/null 2>&1; then   # try once more: a port left disabled is a dead camera
        sleep 1
        echo 0 | sudo -n tee "$dis" >/dev/null 2>&1 \
            || { bad "could not RE-ENABLE $1: the port is left disabled; write 0 to $dis or replug the camera"; return 1; }
    fi
    sleep "${PRECALL_SLEEP_ON:-7}"
}

[ "$JSON" = 1 ] || echo "=== pre-call ritual ($(date '+%H:%M:%S'))$([ "$DRY" = 1 ] && echo ' — DRY RUN, nothing is cycled') ==="

# --- 1. patched module loaded? -------------------------------------------
DKMS_KO="$MODULES/$(uname -r)/updates/dkms/uvcvideo.ko.zst"
LOADED=$(cat "$SYSFS/module/uvcvideo/srcversion" 2>/dev/null)
ONDISK=$("$MODINFO" -F srcversion "$DKMS_KO" 2>/dev/null)   # a .ko is world-readable: no sudo needed to read it
if [ -z "$ONDISK" ] && [ -e "$DKMS_KO" ] && [ "$DRY" = 0 ]; then
    ONDISK=$(sudo -n "$MODINFO" -F srcversion "$DKMS_KO" 2>/dev/null)   # the old path, real runs only
fi
if [ -z "$LOADED" ]; then
    bad "uvcvideo not loaded at all"
elif [ ! -e "$DKMS_KO" ]; then
    warn "no DKMS uvcvideo for this kernel ($(uname -r)) — running STOCK uvcvideo (rebuild: dkms install uvcvideo-kiyo/1.0)"
elif [ "$LOADED" = "$ONDISK" ]; then
    ok "v8.1 DKMS uvcvideo loaded (srcversion $LOADED)"
else
    bad "loaded uvcvideo ($LOADED) != DKMS build ($ONDISK) — stale module, reload before the call"
fi

# --- 2. watchdog alive? ----------------------------------------------------
if systemctl --user is-active --quiet usb-watchdog.service; then
    ok "usb-watchdog active (Level 0 early intervention armed)"
else
    bad "usb-watchdog NOT running — start it: systemctl --user start usb-watchdog"
fi

# --- 3. camera present and idle? -------------------------------------------
PORT=$(find_kiyo) || { PORT=""; bad "Kiyo not found on any USB port — plug it in / run revive-kiyo.sh"; finish; }
NODES=$(kiyo_video_nodes "$PORT")
if [ -n "$NODES" ] && fuser $NODES >/dev/null 2>&1; then
    bad "something is holding the camera ($(echo $NODES | tr '\n' ' ')) — close it first, then re-run (cycling a held camera kills its stream)"
    finish
fi
say "Kiyo at $PORT speed=$(kiyo_speed "$PORT") — $([ "$DRY" = 1 ] && echo 'dry run: would cycle' || echo cycling) for fresh enumeration..."

# --- 4. fresh enumeration ---------------------------------------------------
CYCLE_T0=$(date '+%Y-%m-%d %H:%M:%S')
cycle_port "$PORT" || finish
PORT=$(find_kiyo) || { PORT=""; bad "Kiyo did not re-enumerate — physically replug it"; finish; }

# --- 5. USB2 fallback? (observed 2026-06-10: SS link may not retrain) ------
if [ "$(kiyo_speed "$PORT")" != "5000" ]; then
    warn "$([ "$DRY" = 1 ] && echo 'is' || echo 'came back') at $PORT speed=$(kiyo_speed "$PORT") (USB2 fallback) — $([ "$DRY" = 1 ] && echo 'would cycle' || echo cycling) the HS-side port to retrain SuperSpeed"
    cycle_port "$PORT" || finish
    PORT=$(find_kiyo) || { PORT=""; bad "Kiyo did not re-enumerate after retrain — physically replug it"; finish; }
fi

# --- 6. final verification ---------------------------------------------------
SPEED=$(kiyo_speed "$PORT")
if [ "$SPEED" = "5000" ]; then
    ok "$([ "$DRY" = 1 ] && echo 'current enumeration' || echo 'fresh enumeration') at $PORT, SuperSpeed (5000)"
else
    bad "still at speed=$SPEED — SS link won't retrain; physically replug the camera"
fi

PWR=$(cat "$SYSFS/bus/usb/devices/$PORT/power/control" 2>/dev/null)
if [ "$PWR" = "on" ]; then
    ok "autosuspend pinned off (udev rule applied)"
else
    warn "power/control=$PWR — udev rule didn't apply? (expected 'on')"
fi

# Precursors during the dance? (probe-control -32 is a benign per-enumeration
# artifact and deliberately NOT matched — see 2026-06-10 RESULTS.md)
# journalctl, NOT dmesg (2026-08-19): the ~3600-line kernel ring buffer can be
# fully evicted in ~20s by a chatty device (a Scarlett URB-retry storm did
# exactly that at ~188 lines/sec), which would silently score 0 precursors.
if [ "$DRY" = 1 ]; then
    say "dry run: no cycle, so no precursor window to read"
else
    # the journal read is checked on its own: a failed read is "unknown", never "no precursors" (xreview r2 on #38)
    # and an empty window only counts when the kernel journal is visible at all (positive control: this boot's
    # newest kernel line; a user who cannot read the system journal gets exit 0 and nothing — xreview r3 on #38)
    JOURNAL=$(journalctl -k --since "$CYCLE_T0" -q 2>/dev/null); jrc=$?
    KVISIBLE=$(journalctl -k -b -n 1 -q 2>/dev/null)
    PRECURSORS=$(printf '%s\n' "$JOURNAL" \
        | grep -cE "timeout: still [0-9]+ active urbs|Failed to set UVC commit control|HC died" || true)
    if [ "$jrc" -ne 0 ]; then
        bad "could not read the kernel journal (journalctl exit $jrc): precursors unknown — check dmesg before joining"
    elif [ -z "$KVISIBLE" ]; then
        bad "the kernel journal is not visible to $(id -un) (no kernel line at all this boot): precursors unknown — check dmesg before joining"
    elif [ "${PRECURSORS:-0}" -eq 0 ]; then
        ok "no precursors during re-enumeration"
    else
        bad "$PRECURSORS precursor line(s) fired during the cycle — check dmesg before joining"
    fi
fi

finish
