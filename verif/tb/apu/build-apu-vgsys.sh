#!/usr/bin/env bash
# Copyright 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
# Build twin of run-apu-vgsys.sh; default PGO setup includes bounded training.
# Run one session: (cd verif/tb/apu && $OUT/sim/tb_g6lc_apu_vgsys +vec=<session>)
# §6c-i Venus system test (g6lc_apu_vgsys: vqwalk + vgtop + apmem on one
# AXI4 master) — Verilator sim replaying the generated guest-script
# tapes through real split virtqueues, plus the §6c negative arms;
# VGSYS_SYNTH=1 adds the yosys Enable=0/1 screens.
# Vectors are generated — regenerate after a model/contract change with
#   bash verif/tb/apu/vn_vectors/regen_vectors.sh   (WSL python3)
set -euo pipefail
# VGSYS_SPLIT=1 puts neg_worksink0 in sim-ws0; VGSYS_NONEG=1 omits it.
exec bash "$(dirname "$0")/run-apu-vgsys.sh" --build-only
