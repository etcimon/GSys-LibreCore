cd /mnt/e/cva6
B=build-platform/workspace/build/fixval-chain.sh
setsid nohup bash $B hyp8-casack-aggregate-t1 \
  mc-casack-cas-t1 300000 zacas_amocas_d,zacas_amocas_w,mini_amocas_d,mc_cas_lock_handoff,mc_spo_cas_stream \
  mc-casack-amo-t1 300000 mini_amoadd_w_spin,mini_lrsc_d,mc_lrsc_set_zombie,mc_za64rs_independence \
  > /dev/null 2>&1 < /dev/null &
FIXVAL_PLUSARGS="+rvfi_cycle_stamp +hang_dump=8000 +stall_census +smt_stats +smt_progress +smt_cyc_progress=50000" \
setsid nohup bash $B hyp8-casack-aggregate-t1 mc-casack-l2hot-t1 3000000 mini_l2_hot_scan > /dev/null 2>&1 < /dev/null &
sleep 2; pgrep -af fixval-chain | cut -c1-120
