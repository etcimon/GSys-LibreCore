#!/usr/bin/env bash
# Auto-retry apu-leaf CTS launch until no manifest-surface file changes
# during the ~116 s remote push. Git on /mnt/e is too slow to poll, so
# stability is detected with `find -newermt` over the directories where
# concurrent work is actually happening (hyp8 L2/L3 + APU surfaces).
set -u
cd /mnt/e/cva6
HOLD="${1:-300}"
ATTEMPTS="${2:-14}"
HOT_DIRS=(verif/tb/l2 corev_apu/l2_cache verif/regress/remote verif/tb/apu corev_apu/apu)

hot() { find "${HOT_DIRS[@]}" -type f -newermt "@$(( $(date +%s) - HOLD ))" 2>/dev/null | head -1; }

for att in $(seq 1 "$ATTEMPTS"); do
  frozen=0
  while [ "$frozen" -lt "$HOLD" ]; do
    if [ -n "$(hot)" ]; then
      frozen=0
    else
      frozen=$((frozen + 15))
    fi
    echo "[watch $att] frozen=${frozen}s/$HOLD $(hot | head -1)"
    sleep 15
  done
  echo "[launch $att] surfaces quiet ${HOLD}s — pushing snapshot"
  out=$(python3 verif/regress/remote/testharness_proxy.py apu-leaf . \
    --stages guest \
    --env G6LC_QEMU=/opt/testharness/cache/qemu-stream8/qemu-system-riscv64 \
    --env G6LC_QLIB=/opt/testharness/cache/qemu-stream8/share/qemu \
    --env G6LC_GUEST_CACHE=/opt/testharness/cache/apu-guest-cts2 \
    --env G6LC_CTSDATA=/opt/testharness/cache/cts/ctsdata.img \
    --env G6LC_CTS=1 --env G6LC_ONLY=cts --env G6LC_VENUS_ONLY=1 \
    --env G6LC_CTS_CASELIST_HOST=cts-xfer2-copy-commands2.txt \
    --env G6LC_SKIP_APT=1 --suite-timeout 14400 --detach 2>&1)
  echo "$out" | tail -8
  if echo "$out" | grep -q "isolated APU leaf"; then
    tag=$(echo "$out" | grep -oE 'apu-leaf-[0-9T]+-[0-9a-f]+' | head -1)
    echo "LAUNCH_OK tag=$tag"
    exit 0
  fi
  echo "[launch $att] failed — re-watching"
  sleep 10
done
echo "EXHAUSTED attempts"
exit 1
