#!/usr/bin/env bash
set -euo pipefail
mkdir -p /opt/testharness/runs/mc-valid-hitmaxl2es-t1/output
cd /opt/testharness/runs/mc-valid-hitmaxl2es-t1/output
export TH_OUT_DIR=/opt/testharness/runs/mc-valid-hitmaxl2es-t1/output
export TH_DATA_DIR=/opt/testharness/src/closure-mc-hitmaxl2es-l2pfevict-l3d8q0/verif/tests/custom
export HYP8_INT_TAG=hyp8-witness-hitmaxl2es-l2pfevict-l3d8q0
export HYP8_MC_TESTS="mc_store_load_new_line mc_shared_line_resident mc_shared_line_quiet mc_multi_writer_line mc_l3_evict_inclusion mc_cas_lock_handoff mc_amo_ld_order mc_two_inval_backpressure mc_zicclsm_ooo_overlap mini_wt_delay_ld"
export HYP8_MAX_CYCLES=2000000
export HYP8_PLUSARGS="+stall_census"
export HYP8_TEST_DEFINES="NHARTS=8"
python3 -u /opt/testharness/runs/mc-valid-hitmaxl2es-t1/scripts/run_hyp8_mc_directed.py > /opt/testharness/runs/mc-valid-hitmaxl2es-t1/output/driver.log 2>&1
echo $? > /opt/testharness/runs/mc-valid-hitmaxl2es-t1/output/rc
