set -u
RUN=/opt/testharness/runs/hyp8-storamic-axi-memval
OUT=$RUN/output
mkdir -p "$OUT"
MODEL=/opt/testharness/runs/hyp8-integ-poshead-camref2-storamic-bopt/output/model/Variane_testharness
FW=/opt/testharness/runs/fw1cpu-stage/output/fw_payload.elf
if [ ! -x "$MODEL" ] || [ ! -f "$FW" ]; then echo missing-input; exit 2; fi
rm -f "$OUT/run.log" "$OUT/rc"
( G6LC_SIM_THREADS=2 timeout 120s taskset -c 8-9 stdbuf -oL "$MODEL" \
  +tohost_addr=0x80041730 +debug_disable +max-cycles=60000 +time_out=60000 \
  +rvfi_notrace +core_notrace +g6lc_storamic_mem_trace \
  +storamic_ckpt_trace +storamic_ckpt_report "$FW" > "$OUT/run.log" 2>&1; echo $? > "$OUT/rc" ) &
echo $! > "$OUT/pid"
echo launched $(cat "$OUT/pid")
