#!/bin/bash
# Build snap_probe against a --savable g6lc_testharness model obj_dir.
#
# Usage: build_probe.sh MODEL_DIR SRC_ROOT [OUT] [EXTRA_CXXFLAGS]
#   MODEL_DIR  Verilated obj_dir containing Vg6lc_testharness__ALL.a,
#              the verilated*.o runtime objects and the DPI helper objects
#              (SimDTM.o SimJTAG.o msim_helper.o remote_bitbang.o).
#   SRC_ROOT   Repository/source root that provided the model (used for the
#              DPI include path and g6lc_native_isa.h when SNAP_TB_GLUE=1).
#   OUT        Output binary name (default: snap_probe, written to MODEL_DIR).
#
# Environment overrides:
#   VERILATOR_ROOT  Verilator install prefix (default: g6lc-clkskip toolchain)
#   SPIKE_ROOT      riscv-isa-sim/fesvr install prefix
#   CXX             C++ compiler (default: g++)
#   SNAP_TB_GLUE=1  Also compile hyp8_tb.cpp with main renamed and link it
#                   (provides g6lc_console_*/g6lc_dram_peek64); then build the
#                   probe with -DSNAP_PROVIDE_DPI_GLUE=0 to avoid duplicates.
set -euo pipefail

MODEL_DIR=${1:?usage: build_probe.sh MODEL_DIR SRC_ROOT [OUT] [EXTRA_CXXFLAGS]}
SRC_ROOT=${2:?usage: build_probe.sh MODEL_DIR SRC_ROOT [OUT] [EXTRA_CXXFLAGS]}
OUT=${3:-snap_probe}
EXTRA=${4:-}
HERE=$(cd "$(dirname "$0")" && pwd)

VL=${VERILATOR_ROOT:-/opt/testharness/toolchains/verilator-v5.008-g6lc-clkskip}
SPIKE=${SPIKE_ROOT:-/opt/testharness/toolchains/spike}
RISCVC=${RISCVC_ROOT:-/opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3}
CXX=${CXX:-g++}

cd "$MODEL_DIR"

CXXFLAGS="-std=gnu++17 -O1 -g -I. -I$VL/share/verilator/include -I$VL/share/verilator/include/vltstd"
DPI_FLAGS="-DVL_DEBUG -I$SPIKE -I$SPIKE/include -I$SRC_ROOT/corev_apu/tb -I$SRC_ROOT/corev_apu/tb/dpi"
USER_CFLAGS="$DPI_FLAGS -DG6LC_SIM_SNAPSHOT -march=native -DVL_SIMD_PREFER_512 $EXTRA"
# When the TB glue object is linked it already provides the console/peek DPI
# symbols; tell snap_probe.cpp not to define its own copies.
if [[ ${SNAP_TB_GLUE:-0} == "1" && "$EXTRA" != *SNAP_PROVIDE_DPI_GLUE* ]]; then
  USER_CFLAGS="$USER_CFLAGS -DSNAP_PROVIDE_DPI_GLUE=0"
fi

echo "== compile snap_probe.o =="
$CXX $CXXFLAGS $USER_CFLAGS -c "$HERE/snap_probe.cpp" -o snap_probe.o

TB_GLUE_OBJ=""
if [[ ${SNAP_TB_GLUE:-0} == "1" ]]; then
  echo "== compile hyp8_tb glue (main renamed) =="
  $CXX $CXXFLAGS $USER_CFLAGS \
    -DG6LC_TB_BANKED -DG6LC_TB_OOO -DG6LC_TB_NCORES=${SNAP_TB_NCORES:-4} \
    -Dmain=g6lc_snap_probe_unused_main \
    -include "$SRC_ROOT/verif/regress/remote/hyp8/g6lc_native_isa.h" \
    -c "$SRC_ROOT/verif/regress/remote/hyp8/hyp8_tb.cpp" -o hyp8_tb_probe.o
  TB_GLUE_OBJ="hyp8_tb_probe.o"
fi

echo "== link $OUT =="
$CXX -no-pie -o "$OUT" \
  snap_probe.o $TB_GLUE_OBJ \
  SimDTM.o SimJTAG.o msim_helper.o remote_bitbang.o \
  Vg6lc_testharness__ALL.a \
  verilated.o verilated_dpi.o verilated_save.o verilated_threads.o verilated_vpi.o \
  -L"$RISCVC/lib" -L"$SPIKE/lib" \
  -Wl,-rpath,"$RISCVC/lib" -Wl,-rpath,"$SPIKE/lib" \
  -lfesvr -lriscv -ldisasm -lyaml-cpp -lpthread

echo "== done: $MODEL_DIR/$OUT =="
ls -la "$OUT"
