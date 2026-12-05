# find the trap entry in the rvfi dasm: last instructions before pc hits m_trap (0x800003d0)
lines=open('/opt/testharness/runs/mc-directed-poshead-pt1-t1/output/trace_rvfi_hart_00.dasm',errors='replace').read().splitlines()
print('trace lines', len(lines))
# print the last 15 meaningful lines
for l in lines[-16:]:
    print(l[:150])
