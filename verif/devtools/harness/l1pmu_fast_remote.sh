#!/usr/bin/env bash
cd /opt/testharness/runs/mc-l1pmu-fast-hitmaxl2es-t1
export TH_OUT_DIR=/opt/testharness/runs/mc-l1pmu-fast-hitmaxl2es-t1/output
export TH_DATA_DIR=/opt/testharness/runs/mc-l1pmu-fast-hitmaxl2es-t1/data
export HYP8_INT_TAG=hyp8-witness-hitmaxl2es-l2pfevict-l3d8q0
export HYP8_MC_TESTS="mc_l2_write_read"
export HYP8_TEST_DEFINES="NHARTS=8 PMU_L1"
export HYP8_PLUSARGS="+stall_census"
export HYP8_MAX_CYCLES=700000
python3 -u /opt/testharness/runs/mc-l1pmu-fast-hitmaxl2es-t1/scripts/run_hyp8_mc_directed.py > /opt/testharness/runs/mc-l1pmu-fast-hitmaxl2es-t1/output/driver.log 2>&1
echo $? > /opt/testharness/runs/mc-l1pmu-fast-hitmaxl2es-t1/output/rc
