import subprocess, os
M = "/opt/testharness/runs/hyp8-ptwtrace-aggregate-t1/output/model"
S = "/opt/testharness/runs/hyp8-ptwtrace-aggregate-t1/output/source"
V = "/opt/testharness/toolchains/verilator-v5.008-g6lc-6fa24f6f-pgo/runtime"
GXX = "/opt/testharness/toolchains/gcc-16.2.0-znver4/bin/g++"
compile_cmd = [
    "ccache", GXX, "-I.", "-MMD",
    "-I"+V+"/include", "-I"+V+"/include/vltstd",
    "-DVM_COVERAGE=0","-DVM_SC=0","-DVM_TRACE=0","-DVM_TRACE_FST=0","-DVM_TRACE_VCD=0",
    "-faligned-new","-fcf-protection=none","-Wno-bool-operation","-Wno-sign-compare",
    "-Wno-uninitialized","-Wno-unused-but-set-variable","-Wno-unused-parameter",
    "-Wno-unused-variable","-Wno-shadow",
    "-DVL_DEBUG","-I/opt/testharness/toolchains/spike","-I/opt/testharness/toolchains/spike/include",
    "-I"+S+"/corev_apu/tb","-I"+S+"/corev_apu/tb/dpi",
    "-DG6LC_TB_BANKED","-DG6LC_TB_OOO","-DG6LC_TB_NCORES=4",
    "-march=x86-64-v4","-mavx512vbmi2","-DVL_SIMD_PREFER_512","-O2",
    "-c","-o","hyp8_tb.o", S+"/verif/regress/remote/hyp8/hyp8_tb.cpp"]
link_cmd = [
    GXX,
    "SimDTM.o","SimJTAG.o","msim_helper.o","remote_bitbang.o","hyp8_tb.o",
    "verilated.o","verilated_dpi.o","verilated_vpi.o","verilated_threads.o",
    "Vg6lc_testharness__ALL.a",
    "-L/opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3/lib",
    "-L/opt/testharness/toolchains/spike/lib",
    "-Wl,-rpath,/opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3/lib",
    "-Wl,-rpath,/opt/testharness/toolchains/spike/lib",
    "-lfesvr","-lriscv","-ldisasm","-lyaml-cpp","-lpthread",
    "-pthread","-lpthread","-latomic","-o","Variane_testharness"]
os.chdir(M)
r = subprocess.run(compile_cmd, capture_output=True, text=True)
print("COMPILE rc=", r.returncode)
print(r.stdout[-3000:]); print(r.stderr[-3000:])
if r.returncode != 0:
    raise SystemExit(1)
r = subprocess.run(link_cmd, capture_output=True, text=True)
print("LINK rc=", r.returncode)
print(r.stdout[-3000:]); print(r.stderr[-3000:])
if r.returncode != 0:
    raise SystemExit(1)
print("DONE", os.path.getsize("Variane_testharness"))
