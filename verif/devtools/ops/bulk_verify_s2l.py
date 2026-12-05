"""Store-to-load self-consistency: track last stored value per byte-address;
every byte load must read the most recent stored byte (or initial memory).
Read-write region only (stack/state), where payload ground truth is unavailable.
Mismatch = memory ordering / store forwarding corruption."""
TRACE = '/opt/testharness/runs/hyp8-bootwitness-rvfi/output/trace_rvfi_hart_00.dasm'

mem = {}
checked = 0
mismatch = 0
samples = []
stores = 0
loads = 0
with open(TRACE) as t:
    for line in t:
        if not line.startswith('3 0x'):
            continue
        if ' mem ' not in line:
            continue
        parts = line.split()
        try:
            mi = parts.index('mem')
        except ValueError:
            continue
        try:
            pc = int(parts[1], 16)
            instr = int(parts[2].strip('()'), 16)
        except Exception:
            continue
        opcode = instr & 0x7f
        funct3 = (instr >> 12) & 7
        addr = int(parts[mi+1], 16)
        has_xval = None
        for j, p in enumerate(parts):
            if p.startswith('x') and len(p) <= 3 and j+1 < len(parts) and parts[j+1].startswith('0x'):
                has_xval = int(parts[j+1], 16)
        # store: opcode 0x23, mem line has trailing value
        if opcode == 0x23:
            if len(parts) > mi+2:
                val = int(parts[mi+2], 16)
                width = {0:1, 1:2, 2:4, 3:8}.get(funct3, 0)
                for b in range(width):
                    mem[addr+b] = (val >> (8*b)) & 0xff
                stores += 1
        elif opcode == 0x03:
            width = {0:1, 1:2, 2:4, 3:8, 4:1, 5:2, 6:4}.get(funct3, 0)
            if width and has_xval is not None and addr in mem:
                # verify low byte (little-endian first byte)
                exp = mem.get(addr)
                if exp is not None:
                    checked += 1
                    loads += 1
                    if (has_xval & 0xff) != exp:
                        mismatch += 1
                        if len(samples) < 10:
                            samples.append((hex(pc), hex(addr), hex(has_xval & 0xff), hex(exp), hex(instr)))

print(f'S2L_VERIFY stores={stores} checked_loads={checked} mismatch={mismatch}')
for s in samples:
    print('MISMATCH pc=%s addr=%s got=%s exp=%s instr=%s' % s)
