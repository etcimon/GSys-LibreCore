OUT=/opt/testharness/runs/hyp8-storamic-axi-memval/output
printf 'rc='; cat "$OUT/rc" 2>/dev/null || echo running
printf 'lines='; wc -l < "$OUT/run.log" 2>/dev/null || true
printf 'counts '; for x in '\[sto-axi\] .* AW' '\[sto-axi\] .* AR' '\[sto-axi\] .* B ' '\[sto-axi\] .* R ' '\[sto-mem\]'; do printf '%s=' "$x"; grep -c "$x" "$OUT/run.log" 2>/dev/null || printf 0; printf ' '; done; echo
echo FIRST_AXI; grep '\[sto-axi\]' "$OUT/run.log" 2>/dev/null | head -24
echo LAST_AXI; grep '\[sto-axi\]' "$OUT/run.log" 2>/dev/null | tail -20
echo ERRORS; grep -E 'resp=[12]|err=1|STORAMIC.*(ERROR|FAIL)|%Error|fatal' "$OUT/run.log" 2>/dev/null | head -30 || true
echo PRELOAD; grep -E 'preload|STORAMIC_CKPT_STATE' "$OUT/run.log" 2>/dev/null | head -20 || true
echo TAIL; tail -12 "$OUT/run.log" 2>/dev/null || true
