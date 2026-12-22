#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Remote Vulkan 1.4 3D environment screenshot test on ovh_calltorch.
#
# Launches an apu-leaf guest run on the remote testharness that:
#   1. Verilates g6lc_apu_sys (ApuVenus) with verilator-v5.008-g6lc.
#   2. Boots the stock Ubuntu 24.04.5 riscv64 guest under g6lc_qemu
#      (g6lc-g6lc64_stream8) wired to the live RTL bridge.
#   3. Compiles and runs vkscene3d.c (vs_scene3d.spv + fs_scene3d.spv)
#      on the Venus Vulkan 1.4 device, saving scene3d.ppm to the run
#      output directory.
#
# Usage:
#   run-scene3d-remote.sh [--detach] [extra testharness_proxy args...]
#   run-scene3d-remote.sh --collect <apu-leaf-tag>
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../../../.." && pwd)"
BRIDGE="$ROOT/verif/tb/apu/bridge"
PROXY="$ROOT/verif/regress/remote/testharness_proxy.py"

ppm_to_png() {
  local ppm="$1" png="$2"
  python3 - "$ppm" "$png" <<PY
import struct, sys, zlib
ppm_path, png_path = sys.argv[1], sys.argv[2]
data = open(ppm_path, "rb").read()
i = 0
tokens = []
while len(tokens) < 4:
    while i < len(data) and data[i] in b" \t\r\n":
        i += 1
    if i < len(data) and data[i] == ord("#"):
        while i < len(data) and data[i] != ord("\n"):
            i += 1
        continue
    j = i
    while j < len(data) and data[j] not in b" \t\r\n":
        j += 1
    tokens.append(data[i:j].decode("ascii"))
    i = j
assert tokens[0] == "P6", f"expected P6 PPM, got {tokens[0]}"
w, h, maxv = int(tokens[1]), int(tokens[2]), int(tokens[3])
assert maxv == 255
i += 1
rgb = data[i:i + w * h * 3]
assert len(rgb) == w * h * 3, f"short PPM body: {len(rgb)} != {w*h*3}"
raw = b"".join(b"\x00" + rgb[y*w*3:(y+1)*w*3] for y in range(h))
def chunk(tag, body):
    return struct.pack(">I", len(body)) + tag + body + struct.pack(">I", zlib.crc32(tag + body) & 0xffffffff)
ihdr = struct.pack(">IIBBBBB", w, h, 8, 2, 0, 0, 0)
png = b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", ihdr) + chunk(b"IDAT", zlib.compress(raw, 6)) + chunk(b"IEND", b"")
open(png_path, "wb").write(png)
print(f"[scene3d] converted {ppm_path} ({w}x{h}) -> {png_path} ({len(png)} bytes)")
PY
}

if [ "${1:-}" = "--collect" ]; then
  [ $# -ge 2 ] || { echo "usage: $0 --collect <apu-leaf-tag>" >&2; exit 2; }
  tag="$2"
  python3 "$PROXY" apu-leaf-collect "$tag"
  # testharness_proxy collects leaf output under <repo>/remote-runs/<tag>
  run_dir="$ROOT/remote-runs/$tag"
  ppm="$(find "$run_dir" -name scene3d.ppm -print -quit 2>/dev/null || true)"
  if [ -n "$ppm" ]; then
    png="${ppm%.ppm}.png"
    ppm_to_png "$ppm" "$png"
  else
    echo "[scene3d] WARN: scene3d.ppm not found under $run_dir" >&2
  fi
  exit 0
fi

export G6LC_ONLY=vkscene3d
export G6LC_SKIP_APT="${G6LC_SKIP_APT:-1}"
# Optional HiDPI/ultrawide overrides for the guest vkscene3d render.
# run-guest-remote.sh forwards these to the remote drive_guest.py.
for key in G6LC_SCENE_W G6LC_SCENE_H G6LC_SCENE_SSAA; do
  if [ -n "${!key:-}" ]; then export "$key"; fi
done
exec "$BRIDGE/run-guest-remote.sh" "$@"
