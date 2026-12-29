#!/bin/bash
# Offline tests for firmware-analysis/kiyo-flash.py flash-normal. The camera is simulated and the images are
# synthetic: no USB access, no vendor firmware. Pins: the header CRC, 0x00 = burned, 0x82 = burn failed, and that
# an image the camera would reject is never sent, nor is the ROM-boot reset; an image that overwrites the backup says so.
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PYTHONDONTWRITEBYTECODE=1 python3 - "$ROOT/firmware-analysis/kiyo-flash.py" <<'PY'
import argparse, contextlib, importlib.util, io, os, struct, sys, tempfile

spec = importlib.util.spec_from_file_location("kiyo_flash", sys.argv[1])
k = importlib.util.module_from_spec(spec)
spec.loader.exec_module(k)
k.time.sleep = lambda s: None
fail = 0


def check(name, good):
    global fail
    print(f"  [{'ok' if good else 'FAIL'}]   {name}")
    fail += not good


def quiet(fn, *args):
    out = io.StringIO()
    with contextlib.redirect_stdout(out):
        result = fn(*args)
    return result, out.getvalue()


def image(payload, crc, parts=(7,)):
    head = struct.pack("<HHH", 0xB0, 32, len(parts)) + struct.pack(f"<{len(parts)}H", *parts)
    return head.ljust(16, b"\0") + struct.pack("<IIHHI", len(payload), 1, crc, 0, 0) + payload


class Camera:
    """Fake XU6: after the 'done' command, sel=5 returns `statuses` in order, then repeats the last."""
    statuses, sent = [0x00], []

    def __init__(self, *args):
        self.done, self.i = False, 0

    def set_cur(self, unit, sel, data):
        Camera.sent.append((sel, bytes(data)))
        if sel == 4 and data[1] == 1:
            self.done = True

    def get_cur(self, unit, sel, size):
        if sel != 5 or not self.done:
            return bytes(size)
        status = Camera.statuses[min(self.i, len(Camera.statuses) - 1)]
        self.i += 1
        return bytes([status]) + bytes(size - 1)

    def close(self):
        pass


k.RawUsbXu = Camera
k.find_kiyo_usb_path = lambda: ("simulated", 0)


def burn(*statuses):
    Camera.statuses, Camera.sent = list(statuses), []
    return quiet(k._flash_image, "simulated", 0, bytes(64))[0]


def flash(img, force=True):
    Camera.statuses, Camera.sent = [0x81, 0x00], []
    with tempfile.TemporaryDirectory() as tmp:
        path = os.path.join(tmp, "image.bin")
        with open(path, "wb") as f:
            f.write(img)
        return quiet(k.cmd_flash_normal, argparse.Namespace(firmware=path, iqfile=None, force=force))


print("F1 header CRC (0x6F91 is the published CRC-16/MCRF4XX check value for '123456789')")
good = image(b"123456789", 0x6F91)
check("matching CRC accepted", quiet(k.image_crc_ok, good, "x")[0])
check("changed payload byte rejected", not quiet(k.image_crc_ok, good[:-1] + b"8", "x")[0])
check("truncated image rejected", not quiet(k.image_crc_ok, good[:-1], "x")[0])
check("too-short image rejected", not quiet(k.image_crc_ok, good[:31], "x")[0])

print("F2 burn status")
check("0x81 then 0x00 = success", burn(*[0x81] * 300, 0x00))
check("0x00 straight away = success", burn(0x00))
check("0x81 then 0x82 = failure", not burn(*[0x81] * 14, 0x82))
check("0x00 on the first poll, then 0x82 = failure", not burn(0x00, 0x81, 0x82))
check("0x80 (idle or refused) = failure", not burn(0x80))
check("stuck at 0x81 = failure", not burn(0x81))

print("F3 flash-normal")
rc, _ = flash(good)
check("good image: exit 0", rc == 0)
check("good image: whole image sent", b"".join(d for s, d in Camera.sent if s == 3)[:len(good)] == good)
check("good image: no ROM-boot reset", not any(s == 14 or (s == 4 and d[0] == 0x16) for s, d in Camera.sent))
rc, _ = flash(good[:-1] + b"8")
check("bad CRC: exit 1, nothing sent", rc == 1 and not Camera.sent)

k.input = lambda *a: "n"
_, out = flash(good, force=False)
check("main only: no backup note; answering n sends nothing", "backup firmware" not in out and not Camera.sent)
_, out = flash(image(b"123456789", 0x6F91, parts=(7, 8)), force=False)
check("main + backup: warns before asking", "overwrites the backup firmware" in out and not Camera.sent)

print("ok: kiyo-flash tests pass" if not fail else f"FAILED: {fail}")
sys.exit(1 if fail else 0)
PY
