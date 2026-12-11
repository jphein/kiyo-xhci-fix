#!/bin/bash
# Fix Razer Kiyo Pro USB crash cascade: the snd-usb-audio quirk, the avoid_reset_quirk udev rule (and the same
# attribute on a camera plugged in now), and a WirePlumber restart.
#   sudo ./fix-kiyo-pro.sh              apply
#   ./fix-kiyo-pro.sh --dry-run         preview: what each step WOULD do (new / changed / unchanged); writes nothing
#   ./fix-kiyo-pro.sh --json            apply, then one JSON document of what was done
#   ./fix-kiyo-pro.sh --dry-run --json  the preview as JSON
# Exit 0 done (or nothing to do), 1 a step failed, 2 usage or not root for a real apply.
# --dry-run and --json: lexicon#54 interfaces (a mutating tool previews; machine-readable output). For tests,
# FIX_ETC (default /etc) and KIYO_SYSFS (default /sys) point at a fixture; udevadm, sudo and systemctl resolve
# through PATH.
set -u
DRY=0; JSON=0
USAGE="usage: fix-kiyo-pro.sh [--dry-run] [--json]"
for a in "$@"; do
    case "$a" in
        --dry-run) DRY=1 ;;
        --json) JSON=1 ;;
        -h|--help) echo "$USAGE"; exit 2 ;;
        *) echo "$USAGE" >&2; exit 2 ;;
    esac
done
ETC=${FIX_ETC:-/etc}
SYSFS=${KIYO_SYSFS:-/sys}
KIYO_VID=1532; KIYO_PID=0e05
if [ "$DRY" = 0 ] && [ "$ETC" = /etc ] && [ "$(id -u)" != 0 ]; then
    echo "apply needs root: sudo $0 $*  (or preview with --dry-run)" >&2; exit 2
fi

A_ACTION=(); A_TARGET=(); A_STATE=(); RC=0
note() {   # note <action> <target> <state> <text line>
    A_ACTION+=("$1"); A_TARGET+=("$2"); A_STATE+=("$3")
    [ "$JSON" = 1 ] || echo "  $4"
}
say() { [ "$JSON" = 1 ] || echo "$@"; }
json_str() {
    local s=$1
    s=${s//\\/\\\\}; s=${s//\"/\\\"}; s=${s//$'\t'/\\t}; s=${s//$'\n'/\\n}; s=${s//$'\r'/\\r}
    printf '"%s"' "$s"
}

write_file() {   # write_file <path> <content>: new / changed / unchanged, written unless --dry-run
    local p=$1 c=$2 state
    if [ ! -e "$p" ]; then state=new; elif [ "$(cat "$p")" = "$c" ]; then state=unchanged; else state=changed; fi
    if [ "$DRY" = 1 ]; then note write "$p" "$state" "would write $p ($state)"; return 0; fi
    if [ "$state" = unchanged ]; then note write "$p" unchanged "$p already in place"; return 0; fi
    if mkdir -p "$(dirname "$p")" && printf '%s\n' "$c" > "$p"; then
        note write "$p" "$state" "wrote $p ($state)"
    else
        note write "$p" failed "FAILED to write $p"; RC=1
    fi
}

say "=== Razer Kiyo Pro USB Crash Fix$([ "$DRY" = 1 ] && echo ' (dry run: nothing is changed)') ==="

# Layer 1: snd-usb-audio quirk: bit 0 skips the GET_CUR sample-rate readback (16 kHz vs 48 kHz mismatch),
# bit 26 defers interface setup at probe (the audio endpoint stays closed until needed)
say "[1/4] snd-usb-audio quirk for the Kiyo Pro"
write_file "$ETC/modprobe.d/razer-kiyo-pro.conf" "# Razer Kiyo Pro (1532:0e05) — skip rate readback + defer iface setup
# Prevents 16kHz/48kHz rate mismatch that destabilizes UVC firmware
options snd-usb-audio vid=0x1532 pid=0x0e05 quirk_flags=0x4000001"

# Layer 2: keep Kiyo USB errors from cascading to the xHCI controller
say "[2/4] udev rule (avoid_reset_quirk)"
write_file "$ETC/udev/rules.d/99-kiyo-pro-no-cascade.rules" "# Prevent Razer Kiyo Pro USB errors from cascading to xHCI controller
ACTION==\"add\", SUBSYSTEM==\"usb\", ATTR{idVendor}==\"1532\", ATTR{idProduct}==\"0e05\", ATTR{avoid_reset_quirk}=\"1\""
if [ "$DRY" = 1 ]; then
    note reload udev-rules would "would run: udevadm control --reload-rules"
elif udevadm control --reload-rules; then
    note reload udev-rules done "reloaded udev rules"
else
    note reload udev-rules failed "FAILED: udevadm control --reload-rules"; RC=1
fi

# Layer 3: the same attribute on a camera plugged in now (no reboot needed)
say "[3/4] avoid_reset_quirk on a connected Kiyo Pro"
found=0
for dev in "$SYSFS"/bus/usb/devices/*/; do
    [ -f "$dev/idVendor" ] || continue
    [ "$(cat "$dev/idVendor" 2>/dev/null)" = "$KIYO_VID" ] && [ "$(cat "$dev/idProduct" 2>/dev/null)" = "$KIYO_PID" ] || continue
    found=1; port=$(basename "$dev"); cur=$(cat "$dev/avoid_reset_quirk" 2>/dev/null || echo "?")
    if [ "$cur" = 1 ]; then
        note sysfs "$port" unchanged "avoid_reset_quirk already 1 on $port"
    elif [ "$DRY" = 1 ]; then
        note sysfs "$port" would "would set avoid_reset_quirk=1 on $port (now $cur)"
    elif echo 1 > "$dev/avoid_reset_quirk"; then
        note sysfs "$port" done "set avoid_reset_quirk=1 on $port"
    else
        note sysfs "$port" failed "FAILED to set avoid_reset_quirk on $port"; RC=1
    fi
done
[ "$found" = 0 ] && note sysfs none absent "Kiyo Pro not connected now; the udev rule applies it at the next plug-in"

# Layer 4: WirePlumber picks up the 48 kHz-only rule
say "[4/4] WirePlumber restart (48 kHz audio rule)"
if [ "$DRY" = 1 ]; then
    note restart wireplumber would "would restart jp's wireplumber (systemctl --user restart wireplumber)"
elif sudo -u jp XDG_RUNTIME_DIR="/run/user/$(id -u jp)" systemctl --user restart wireplumber 2>/dev/null; then
    note restart wireplumber done "restarted wireplumber"
else
    note restart wireplumber failed "wireplumber restart failed (not fatal: it reloads at the next login)"
fi

if [ "$JSON" = 1 ]; then
    sep=""
    printf '{"tool":"fix-kiyo-pro","mode":"%s","ok":%s,"actions":[' "$([ "$DRY" = 1 ] && echo dry-run || echo apply)" \
        "$([ "$RC" = 0 ] && echo true || echo false)"
    for i in "${!A_ACTION[@]}"; do
        printf '%s{"action":"%s","target":%s,"state":"%s"}' "$sep" "${A_ACTION[$i]}" "$(json_str "${A_TARGET[$i]}")" "${A_STATE[$i]}"
        sep=","
    done
    printf ']}\n'
else
    echo ""
    if [ "$DRY" = 1 ]; then
        echo "=== Dry run: nothing was changed. Apply with: sudo $0 ==="
    else
        echo "=== $([ "$RC" = 0 ] && echo 'All fixes applied' || echo 'A step FAILED: see above') ==="
        echo "NOTE: the kernel quirk takes full effect after a reboot (or: sudo modprobe -r snd-usb-audio && sudo modprobe snd-usb-audio)"
    fi
fi
exit "$RC"
