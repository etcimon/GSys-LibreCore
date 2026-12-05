cd /mnt/e/cva6
B=build-platform/workspace/build/fixval-chain.sh
setsid nohup bash $B hyp8-lrscfix-aggregate-t1 \
  mc-lrscfix-cas-t1 300000 mc_cas_lock_handoff,zacas_amocas_d,zacas_amocas_w,mini_amocas_d \
  mc-lrscfix-amo-t1 300000 mini_amoadd_w_spin,mc_spo_cas_stream,mini_lrsc_d,mc_lrsc_set_zombie,mc_za64rs_independence \
  > /dev/null 2>&1 < /dev/null &
setsid nohup bash $B hyp8-smtt0fix-aggregate-t1 \
  mc-smtt0fix-smt-t1 600000 mc_smt_sibling_yield,mc_smt_sibling_both_present,mc_smt_sibling_ilp,mc_hart1_alive,mc_smt2_boot_release,mc_all_harts_present,mc_cas_lock_handoff,zacas_amocas_d \
  mc-smtt0fix-wall-t1 1500000 mc_shared_line_resident,mc_l2_write_read,mc_l3_stride_scan,mc_two_inval_backpressure \
  mc-smtt0fix-wall-t2 1500000 mc_chase,mc_branchy,mc_csr_prologue,mini_l2_hot_scan,mc_store_load_new_line,mini_csr_pmp_probe \
  > /dev/null 2>&1 < /dev/null &
sleep 2; pgrep -af fixval-chain | cut -c1-110
