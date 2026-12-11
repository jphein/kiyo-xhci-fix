#!/bin/bash
# tests/test-interfaces.sh — the --dry-run and --json interfaces of fix-kiyo-pro.sh and pre-call.sh
# (jphein/kiyo-xhci-fix#20, lexicon#54). Fixture trees + command shims; nothing touches the host.
# The point of each --dry-run case: the tool reports what it WOULD do and the shims prove it did none of it.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
mkdir -p "$ROOT/tmp"
T="$(mktemp -d "$ROOT/tmp/interfaces-test.XXXXXX")"; trap 'rm -rf "$T"' EXIT
fail=0
ok()  { echo "  [ok]   $1"; }
bad() { echo "  [FAIL] $1"; fail=$((fail+1)); }
jq_py() { python3 -c "import json,sys; d=json.load(sys.stdin); $1"; }

# ---------- shims: every call is logged to $CALLS ----------
SHIM="$T/shim"; mkdir -p "$SHIM"
cat > "$SHIM/journalctl" <<'S'
#!/bin/bash
echo "journalctl $*" >> "$CALLS"
case " $* " in *" -n 1 "*) [ -z "${FX_JOURNAL_BLIND:-}" ] && echo "Dec 10 17:14:15 katana kernel: Linux version 7.0.0-38-generic" ;; esac
exit ${FX_JOURNAL_RC:-0}
S
printf '#!/bin/bash\necho "udevadm $*" >> "$CALLS"\necho "udevadm noise on stdout"\n' > "$SHIM/udevadm"
cat > "$SHIM/id" <<'S'
#!/bin/bash
[ "$*" = "-u" ] && [ -n "${FX_UID:-}" ] && { echo "$FX_UID"; exit 0; }
exec /usr/bin/id "$@"
S
cat > "$SHIM/sudo" <<'S'
#!/bin/bash
# sudo [-n] [-u user] [VAR=val ...] cmd ...: log, then run the command (tee writes into the fixture)
echo "sudo $*" >> "$CALLS"
while [ $# -gt 0 ]; do case "$1" in -n) shift ;; -u) shift 2 ;; *=*) shift ;; *) break ;; esac; done
if [ "$1" = tee ]; then
  v=$(cat); echo "tee-value $2 $v" >> "$CALLS"
  [ -n "${FX_TEE_FAIL_VALUE:-}" ] && [ "$v" = "$FX_TEE_FAIL_VALUE" ] && exit 1   # that write fails
  printf '%s\n' "$v" > "$2"; exit 0
fi
exec "$@"
S
cat > "$SHIM/systemctl" <<'S'
#!/bin/bash
echo "systemctl $*" >> "$CALLS"
[ "$*" = "--user restart wireplumber" ] && { echo "systemctl noise on stdout"; [ -n "${FX_WP_FAIL:-}" ] && exit 1; }
[ "$*" = "--user is-active --quiet usb-watchdog.service" ] && { [ -n "${FX_WATCHDOG_DOWN:-}" ] && exit 3; exit 0; }
exit 0
S
cat > "$SHIM/fuser" <<'S'
#!/bin/bash
echo "fuser $*" >> "$CALLS"; [ -n "${FX_HELD:-}" ]
S
cat > "$SHIM/modinfo" <<'S'
#!/bin/bash
[ "$1" = "-F" ] && [ "$2" = "srcversion" ] && [ -e "$3" ] && { echo E2EBD0A2BE4DB9E11A6893D; exit 0; }
exit 1
S
cat > "$SHIM/uname" <<'S'
#!/bin/bash
[ "${1:-}" = "-r" ] && { echo 7.0.0-38-generic; exit 0; }
exec /usr/bin/uname "$@"
S
chmod +x "$SHIM"/*

build() {   # build <dir>: a sysfs with the Kiyo at 2-1 (SS, autosuspend off), its root port's disable attr, the module
    local fx="$1" dev
    mkdir -p "$fx/etc" "$fx/sys/module/uvcvideo" "$fx/lib/modules/7.0.0-38-generic/updates/dkms" "$fx/sys/bus/usb/devices/2-0:1.0/usb2-port1"
    echo E2EBD0A2BE4DB9E11A6893D > "$fx/sys/module/uvcvideo/srcversion"
    : > "$fx/lib/modules/7.0.0-38-generic/updates/dkms/uvcvideo.ko.zst"
    echo 0 > "$fx/sys/bus/usb/devices/2-0:1.0/usb2-port1/disable"
    dev="$fx/sys/bus/usb/devices/2-1"; mkdir -p "$dev/power" "$dev/2-1:1.0/video4linux/video0"
    echo 1532 > "$dev/idVendor"; echo 0e05 > "$dev/idProduct"; echo 5000 > "$dev/speed"; echo on > "$dev/power/control"
    echo 0 > "$dev/avoid_reset_quirk"
}
fix() {   # fix <fixture> [args] -> OUT, RC; calls in $fx/calls
    local fx="$1"; shift; : > "$fx/calls"
    OUT=$(PATH="$SHIM:$PATH" CALLS="$fx/calls" FIX_ETC="$fx/etc" KIYO_SYSFS="$fx/sys" bash "$ROOT/fix-kiyo-pro.sh" "$@" 2>"$fx/err"); RC=$?   # stdout only: under --json, noise goes to stderr
}
pre() {   # pre <fixture> [args] -> OUT, RC
    local fx="$1"; shift; : > "$fx/calls"
    OUT=$(PATH="$SHIM:$PATH" CALLS="$fx/calls" KIYO_SYSFS="$fx/sys" PRECALL_MODULES="$fx/lib/modules" PRECALL_MODINFO=modinfo \
          PRECALL_SLEEP_OFF=0 PRECALL_SLEEP_ON=0 bash "$ROOT/pre-call.sh" "$@" 2>&1); RC=$?
}
tree_sum() { find "$1" -type f ! -name calls ! -name err -exec sha256sum {} + 2>/dev/null | sort | sha256sum; }

echo "F1 fix --dry-run on an empty /etc: says new for both files, writes NOTHING, runs nothing"
fx="$T/f1"; build "$fx"; before=$(tree_sum "$fx"); fix "$fx" --dry-run
[ "$RC" = 0 ] && ok "exit 0" || bad "exit $RC"
echo "$OUT" | grep -q "would write $fx/etc/modprobe.d/razer-kiyo-pro.conf (new)" && echo "$OUT" | grep -q "would write $fx/etc/udev/rules.d/99-kiyo-pro-no-cascade.rules (new)" \
    && ok "both files: would write (new)" || { bad "dry-run plan lines"; echo "$OUT" | sed 's/^/        /'; }
echo "$OUT" | grep -q "would set avoid_reset_quirk=1 on 2-1 (now 0)" && ok "the connected camera: would set the quirk" || bad "sysfs plan line"
[ "$(tree_sum "$fx")" = "$before" ] && ok "fixture unchanged (no file written, no sysfs write)" || bad "dry run CHANGED the fixture"
[ ! -s "$fx/calls" ] && ok "no udevadm, no sudo, no systemctl ran" || { bad "dry run ran commands:"; sed 's/^/        /' "$fx/calls"; }

echo "F2 fix apply on the fixture: both files written, quirk set, udev reloaded, wireplumber restarted"
fx="$T/f2"; build "$fx"; fix "$fx"
[ "$RC" = 0 ] && ok "exit 0" || { bad "exit $RC"; echo "$OUT" | sed 's/^/        /'; }
grep -q "quirk_flags=0x4000001" "$fx/etc/modprobe.d/razer-kiyo-pro.conf" && grep -q 'ATTR{avoid_reset_quirk}="1"' "$fx/etc/udev/rules.d/99-kiyo-pro-no-cascade.rules" \
    && ok "modprobe conf and udev rule written with their content" || bad "files missing or wrong"
[ "$(cat "$fx/sys/bus/usb/devices/2-1/avoid_reset_quirk")" = 1 ] && ok "avoid_reset_quirk=1 on 2-1" || bad "sysfs quirk not set"
grep -q "^udevadm control --reload-rules" "$fx/calls" && grep -q "systemctl --user restart wireplumber" "$fx/calls" \
    && ok "udevadm reload and the wireplumber restart ran" || { bad "apply commands:"; sed 's/^/        /' "$fx/calls"; }
fix "$fx" --dry-run
echo "$OUT" | grep -q "razer-kiyo-pro.conf (unchanged)" && echo "$OUT" | grep -q "avoid_reset_quirk already 1 on 2-1" \
    && ok "a second dry run says unchanged / already 1" || bad "idempotence lines"

echo "F3 fix --dry-run --json: one JSON document, mode dry-run, nothing ran"
fx="$T/f3"; build "$fx"; echo "old" > "$fx/etc/x"; mkdir -p "$fx/etc/modprobe.d"; echo "options other" > "$fx/etc/modprobe.d/razer-kiyo-pro.conf"; fix "$fx" --dry-run --json
echo "$OUT" | jq_py 'a={x["target"].rsplit("/",1)[-1]:x["state"] for x in d["actions"]}; assert d["tool"]=="fix-kiyo-pro" and d["mode"]=="dry-run" and d["ok"] is True and a["razer-kiyo-pro.conf"]=="changed" and a["99-kiyo-pro-no-cascade.rules"]=="new" and a["2-1"]=="would" and a["udev-rules"]=="would" and a["wireplumber"]=="would"' \
    && ok "JSON: changed / new / would for each action" || { bad "dry-run JSON"; echo "$OUT" | head -3; }
[ ! -s "$fx/calls" ] && [ "$(cat "$fx/etc/modprobe.d/razer-kiyo-pro.conf")" = "options other" ] && ok "and still nothing changed" || bad "--dry-run --json changed something"

echo "F4 fix --json apply, camera absent: JSON mode apply, the sysfs step says absent"
fx="$T/f4"; build "$fx"; rm -rf "$fx/sys/bus/usb/devices/2-1"; fix "$fx" --json
echo "$OUT" | jq_py 'assert d["mode"]=="apply" and d["ok"] is True and any(x["action"]=="sysfs" and x["state"]=="absent" for x in d["actions"])' \
    && ok "JSON apply; camera absent recorded" || { bad "apply JSON"; echo "$OUT" | head -3; }

echo "F5 fix: a real apply needs root; usage errors"
OUT=$(PATH="$SHIM:$PATH" CALLS=/dev/null FX_UID=1000 bash "$ROOT/fix-kiyo-pro.sh" 2>&1); RC=$?
[ "$RC" = 2 ] && echo "$OUT" | grep -q "apply needs root" && ok "non-root apply on /etc refused (exit 2; uid faked, so never the real apply)" || bad "non-root apply: exit $RC"
OUT=$(PATH="$SHIM:$PATH" CALLS=/dev/null FX_UID=1000 bash "$ROOT/fix-kiyo-pro.sh" --json 2>/dev/null); RC=$?
[ "$RC" = 2 ] && echo "$OUT" | jq_py 'assert d["tool"]=="fix-kiyo-pro" and "apply needs root" in d["error"]' && ok "the same under --json: one error document" || bad "non-root --json: exit $RC, $OUT"
fx="$T/f5"; build "$fx"; fix "$fx" --bogus; [ "$RC" = 2 ] && ok "bad flag → exit 2" || bad "bad flag: exit $RC"
fix "$fx" --json --bogus; [ "$RC" = 2 ] && echo "$OUT" | jq_py 'assert "usage" in d["error"]' && ok "bad flag under --json: an error document" || bad "bad flag --json: $OUT"

echo "F6 fix apply fails fast: an unwritable modprobe.d stops the run before udev, sysfs and wireplumber"
fx="$T/f6"; build "$fx"; : > "$fx/etc/modprobe.d"; fix "$fx" --json
[ "$RC" = 1 ] && echo "$OUT" | jq_py 'assert d["ok"] is False and d["actions"][-1]["state"]=="failed" and len(d["actions"])==1'     && ok "exit 1, ok false, the failed write is the last action" || { bad "fail-fast: exit $RC"; echo "$OUT" | head -2; }
! grep -q "udevadm\|systemctl" "$fx/calls" && [ "$(cat "$fx/sys/bus/usb/devices/2-1/avoid_reset_quirk")" = 0 ]     && ok "nothing after it ran: no udev reload, no sysfs write, no restart" || { bad "steps ran after a failure:"; sed 's/^/        /' "$fx/calls"; }

echo "F7 fix --json apply with noisy subcommands: stdout is still exactly one JSON document"
fx="$T/f7"; build "$fx"; OUT=$(PATH="$SHIM:$PATH" CALLS="$fx/calls" FIX_ETC="$fx/etc" KIYO_SYSFS="$fx/sys" bash "$ROOT/fix-kiyo-pro.sh" --json 2>/dev/null); RC=$?
[ "$RC" = 0 ] && [ "$(echo "$OUT" | wc -l)" = 1 ] && echo "$OUT" | jq_py 'assert d["ok"] is True' && ! echo "$OUT" | grep -q noise \
    && ok "one line, valid, no subcommand noise" || { bad "noisy --json apply: exit $RC"; echo "$OUT" | head -3; }

echo "F9 fix apply when wireplumber does not restart: exit 0 with an explicit WARNING (state, JSON flag, summary)"
fx="$T/f9"; build "$fx"; FX_WP_FAIL=1 fix "$fx" --json
[ "$RC" = 0 ] && echo "$OUT" | jq_py 'w=[x for x in d["actions"] if x["target"]=="wireplumber"]; assert d["ok"] is True and d["warning"] is True and w and w[0]["state"]=="warning"' \
    && ok "JSON: ok true, warning true, the wireplumber action is a warning" || { bad "wireplumber warning JSON: exit $RC"; echo "$OUT" | head -2; }
FX_WP_FAIL=1 fix "$fx"
echo "$OUT" | grep -q "Fixes applied, with a WARNING" && ! echo "$OUT" | grep -q "=== All fixes applied ===" \
    && ok "text: the summary says WARNING, not 'All fixes applied'" || { bad "wireplumber warning text"; echo "$OUT" | tail -3; }
fx="$T/f9b"; build "$fx"; fix "$fx" --json
echo "$OUT" | jq_py 'assert d["warning"] is False' && ok "a clean apply: warning false" || bad "clean apply warning flag"

echo "F8 control characters in a path: the JSON stays valid and the path round-trips"
fx="$T/f8"; build "$fx"; E="$fx/e"$'\001\014'"tc"; mkdir -p "$E"; : > "$fx/calls"
OUT=$(PATH="$SHIM:$PATH" CALLS="$fx/calls" FIX_ETC="$E" KIYO_SYSFS="$fx/sys" bash "$ROOT/fix-kiyo-pro.sh" --dry-run --json 2>/dev/null)
[ "$(echo "$OUT" | jq_py 'sys.stdout.write(d["actions"][0]["target"])')" = "$E/modprobe.d/razer-kiyo-pro.conf" ] \
    && ok "a \\001 and a form feed in the path survive" || { bad "control characters broke the JSON"; echo "$OUT" | head -2 | cat -v; }

echo "P1 pre-call --dry-run on a healthy fixture: green, the port is NOT cycled"
fx="$T/p1"; build "$fx"; before=$(tree_sum "$fx"); pre "$fx" --dry-run
[ "$RC" = 0 ] && ok "exit 0" || { bad "exit $RC"; echo "$OUT" | sed 's/^/        /'; }
echo "$OUT" | grep -q "would cycle 2-1" && echo "$OUT" | grep -q "DRY RUN GREEN" && ok "says it would cycle 2-1; DRY RUN GREEN" || bad "dry-run lines"
! grep -q "tee" "$fx/calls" && [ "$(cat "$fx/sys/bus/usb/devices/2-0:1.0/usb2-port1/disable")" = 0 ] \
    && ok "no tee to the disable attr; it still reads 0" || { bad "the port was touched:"; sed 's/^/        /' "$fx/calls"; }
! grep -q "^journalctl" "$fx/calls" && ok "no precursor read (no cycle, no window)" || bad "journalctl ran in a dry run"
[ "$(tree_sum "$fx")" = "$before" ] && ok "the whole fixture is unchanged" || bad "a dry run changed the fixture"
! grep -q "^sudo" "$fx/calls" && ok "no sudo at all in a dry run" || { bad "sudo ran in a dry run:"; grep "^sudo" "$fx/calls" | sed 's/^/        /'; }

echo "P2 pre-call (real mode) on the same fixture: the port IS cycled (1 then 0), journal read"
fx="$T/p2"; build "$fx"; pre "$fx"
[ "$RC" = 0 ] && ok "exit 0" || { bad "exit $RC"; echo "$OUT" | sed 's/^/        /'; }
[ "$(grep "^tee-value $fx/sys/bus/usb/devices/2-0:1.0/usb2-port1/disable" "$fx/calls" | awk '{print $3}' | tr '\n' ' ')" = "1 0 " ] && grep -q "^journalctl -k" "$fx/calls" \
    && ok "the disable attr got 1 then 0; journal read" || { bad "real mode calls:"; sed 's/^/        /' "$fx/calls"; }

echo "P3 pre-call --dry-run --json: green JSON, mode dry-run, the port and speed reported"
fx="$T/p3"; build "$fx"; pre "$fx" --dry-run --json
echo "$OUT" | jq_py 'assert d["tool"]=="pre-call" and d["mode"]=="dry-run" and d["verdict"]=="green" and d["port"]=="2-1" and d["speed"]=="5000" and any("would cycle 2-1" in s["msg"] for s in d["steps"])' \
    && ok "JSON verdict green, port 2-1, speed 5000" || { bad "dry-run JSON"; echo "$OUT" | head -3; }
[ "$(echo "$OUT" | wc -l)" = 1 ] && ok "only the JSON line on stdout" || bad "text mixed into --json"

echo "P4 pre-call --dry-run --json when the camera is held: not_green, exit 1, nothing cycled"
fx="$T/p4"; build "$fx"; FX_HELD=1 pre "$fx" --dry-run --json
[ "$RC" = 1 ] && echo "$OUT" | jq_py 'assert d["verdict"]=="not_green" and any(s["status"]=="fail" and "holding the camera" in s["msg"] for s in d["steps"])' \
    && ok "held camera: not_green, the fail named" || { bad "held camera: exit $RC"; echo "$OUT" | head -3; }
! grep -q "tee" "$fx/calls" && ok "nothing cycled" || bad "a held camera was cycled"

echo "P4b pre-call (real mode) when the camera is held: stops before the cycle (a held camera's stream would die)"
fx="$T/p4b"; build "$fx"; FX_HELD=1 pre "$fx"
[ "$RC" = 1 ] && ! grep -q "tee" "$fx/calls" && [ "$(cat "$fx/sys/bus/usb/devices/2-0:1.0/usb2-port1/disable")" = 0 ] \
    && ok "held: exit 1, the port never written" || { bad "held camera in real mode: exit $RC"; sed 's/^/        /' "$fx/calls"; }

echo "P5 pre-call --json, camera absent, watchdog down: not_green with both fails, port empty"
fx="$T/p5"; build "$fx"; rm -rf "$fx/sys/bus/usb/devices/2-1"; FX_WATCHDOG_DOWN=1 pre "$fx" --json
[ "$RC" = 1 ] && echo "$OUT" | jq_py 'f=[s["msg"] for s in d["steps"] if s["status"]=="fail"]; assert d["verdict"]=="not_green" and d["port"]=="" and any("usb-watchdog" in m for m in f) and any("not found" in m for m in f)' \
    && ok "two fails recorded, port empty" || { bad "absent camera JSON: exit $RC"; echo "$OUT" | head -3; }

echo "P6 pre-call --dry-run on a USB2-fallback camera: warns it would retrain, still never cycles"
fx="$T/p6"; build "$fx"; echo 480 > "$fx/sys/bus/usb/devices/2-1/speed"; pre "$fx" --dry-run
[ "$RC" = 1 ] && echo "$OUT" | grep -q "would cycle the HS-side port" && ! grep -q tee "$fx/calls" \
    && ok "USB2: the retrain is only described; exit 1 (speed 480 is a fail)" || { bad "USB2 dry run: exit $RC"; echo "$OUT" | sed 's/^/        /'; }

echo "P8 pre-call (real) with no disable attr: not green, exit 1, never \"fresh enumeration\""
fx="$T/p8"; build "$fx"; rm -rf "$fx/sys/bus/usb/devices/2-0:1.0"; pre "$fx" --json
[ "$RC" = 1 ] && echo "$OUT" | jq_py 'm=[s["msg"] for s in d["steps"]]; assert d["verdict"]=="not_green" and any("cannot cycle 2-1" in x for x in m) and not any("fresh enumeration at" in x for x in m)' \
    && ok "missing attr: not_green, no fresh-enumeration claim" || { bad "missing attr: exit $RC"; echo "$OUT" | head -3; }

echo "P9 pre-call (real) when the disable write fails: not green, and 0 is never written"
fx="$T/p9"; build "$fx"; FX_TEE_FAIL_VALUE=1 pre "$fx" --json
[ "$RC" = 1 ] && echo "$OUT" | jq_py 'assert d["verdict"]=="not_green" and any("could not disable 2-1" in s["msg"] for s in d["steps"])' \
    && ! grep -q "^tee-value .* 0$" "$fx/calls" && ok "failed disable: not_green, no re-enable attempted on a port never disabled" \
    || { bad "failed disable: exit $RC"; echo "$OUT" | head -3; sed 's/^/        /' "$fx/calls"; }

echo "P10 pre-call (real) when re-enable fails twice: not green, says the port is left disabled"
fx="$T/p10"; build "$fx"; FX_TEE_FAIL_VALUE=0 pre "$fx" --json
[ "$RC" = 1 ] && echo "$OUT" | jq_py 'assert d["verdict"]=="not_green" and any("RE-ENABLE 2-1" in s["msg"] for s in d["steps"])' \
    && [ "$(grep -c "^tee-value .* 0$" "$fx/calls")" = 2 ] && ok "failed re-enable: retried once, then not_green with the fix in the message" \
    || { bad "failed re-enable: exit $RC"; echo "$OUT" | head -3; sed 's/^/        /' "$fx/calls"; }

echo "P11 pre-call (real) when the journal cannot be read: not green, precursors unknown"
fx="$T/p11"; build "$fx"; FX_JOURNAL_RC=1 pre "$fx" --json
[ "$RC" = 1 ] && echo "$OUT" | jq_py 'm=[s["msg"] for s in d["steps"]]; assert d["verdict"]=="not_green" and any("precursors unknown" in x for x in m) and not any("no precursors" in x for x in m)' \
    && ok "failed journal read: not_green, never 'no precursors'" || { bad "failed journal: exit $RC"; echo "$OUT" | head -3; }

echo "P12 pre-call (real) when the kernel journal is invisible (exit 0, no kernel line): not green, unknown"
fx="$T/p12"; build "$fx"; FX_JOURNAL_BLIND=1 pre "$fx" --json
[ "$RC" = 1 ] && echo "$OUT" | jq_py 'm=[s["msg"] for s in d["steps"]]; assert d["verdict"]=="not_green" and any("not visible" in x and "precursors unknown" in x for x in m) and not any("no precursors" in x for x in m)' \
    && ok "a blind journal: not_green, never 'no precursors'" || { bad "blind journal: exit $RC"; echo "$OUT" | head -3; }

echo "P7 pre-call usage"
fx="$T/p7"; build "$fx"; pre "$fx" --bogus; [ "$RC" = 2 ] && ok "bad flag → exit 2" || bad "bad flag: exit $RC"
pre "$fx" --json --bogus; [ "$RC" = 2 ] && echo "$OUT" | jq_py 'assert d["tool"]=="pre-call" and "usage" in d["error"]' && ok "bad flag under --json: an error document" || bad "pre-call --json bad flag: $OUT"

echo; echo "fail=$fail"
[ "$fail" -eq 0 ]
