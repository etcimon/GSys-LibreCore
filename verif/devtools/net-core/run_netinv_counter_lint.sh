#!/bin/bash
cd /mnt/e/cva6
export CVA6_REPO_DIR=/mnt/e/cva6
exec verilator --lint-only --no-timing --assert -GNetDataWidth=64 -Wall -Werror-PINMISSING -Werror-IMPLICIT -Wno-fatal -Wno-PINCONNECTEMPTY -Wno-ASSIGNDLY -Wno-DECLFILENAME -Wno-UNUSED -Wno-UNOPTFLAT -Wno-BLKANDNBLK -Wno-style --top-module g6lc_testharness -f verif/regress/remote/hyp8/Flist.hyp8_sim verilator_config.vlt
