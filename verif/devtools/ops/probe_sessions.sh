#!/usr/bin/env bash
# probe cycle counts + wall for candidate ue_* sessions on the IMPROVED build
cd /mnt/e/cva6/verif/tb/apu || exit 2
SIM=/home/etcim/apu-out/vgtop-impr/sim/tb_g6lc_apu_vgtop
for V in ue_cpos_vec4arith_1 ue_cpos_bufcopy_1 ue_cpos_math450_1 \
         ue_cpos_barrier_reduce_1 ue_cpos_descarr_1 ue_cpos_composite_1 \
         ue_cpos_multiset_1 ue_cpos_localsize128_1 ue_cpos_intmix_1 \
         ue_cpos_compare_1 ue_cpos_loopfor_1; do
  out=$(/usr/bin/time -f '%e' "$SIM" +vec="$V" +xf_ok 2>&1)
  c=$(printf '%s\n' "$out" | grep -oE 'cycles=[0-9]+' | tail -1 | cut -d= -f2)
  t=$(printf '%s\n' "$out" | grep -oE '^[0-9]+\.[0-9]+$' | tail -1)
  ok=$(printf '%s\n' "$out" | grep -c '^PASS tb_g6lc_apu_vgtop')
  printf '%-32s pass=%s cycles=%-9s wall=%ss\n' "$V" "$ok" "${c:-?}" "${t:-?}"
done
