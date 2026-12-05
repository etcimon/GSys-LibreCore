#!/usr/bin/env bash
set -u
export PATH=/usr/local/bin:$PATH
cd /mnt/e/cva6
rm -rf obj_dir_pma16
verilator --binary --timing --assert --Mdir obj_dir_pma16 -Wno-fatal -Wno-WIDTH -Wno-UNOPTFLAT \
  -o tb_pma16_serdes_verilator \
  corev_apu/net/g6lc_net_pma16_serializer.sv \
  corev_apu/net/g6lc_net_pma16_deserializer.sv \
  verif/tb/net/tb_g6lc_net_pma16_serdes.sv >/dev/null 2>.devin-tmp/pma16-verilator.log
rc=$?
echo compile_rc=$rc
if [ $rc -eq 0 ]; then timeout 10 ./obj_dir_pma16/tb_pma16_serdes_verilator 2>&1 | tail -7; echo run_rc=${PIPESTATUS[0]}; fi
if [ -s .devin-tmp/pma16-verilator.log ]; then head -12 .devin-tmp/pma16-verilator.log; fi
