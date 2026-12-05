#!/usr/bin/env bash
set -euo pipefail
cd /mnt/e/cva6/verif/regress/remote/hyp8
mkdir -p /tmp/hyp8dtb
for base in g6lc-hyp8-linux g6lc-hyp8-smt2-linux g6lc-hyp8-mc-linux g6lc-hyp8-smt2 g6lc-hyp8-mc; do
  dtc -I dts -O dtb -i . -o "/tmp/hyp8dtb/$base.dtb" "$base.dts"
  printf '%s.dtb ' "$base"
  sha256sum "/tmp/hyp8dtb/$base.dtb" | awk '{print $1}'
done
