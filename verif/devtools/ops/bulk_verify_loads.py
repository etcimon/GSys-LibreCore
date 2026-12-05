"""Bulk-verify every scan-window load from the read-only payload region against
ground-truth payload bytes. Any mismatch is a functional memory-system corruption.
Low-byte rule: for ANY little-endian load, regval&0xff must equal mem[addr]."""
import struct

TRACE = '/opt/testharness/runs/hyp8-bootwitness-rvfi/output/trace_rvfi_hart_00.dasm'
PAYLO = '/opt/testharness/runs/localmc-stage/output/fw_payload.elf'

f = open(PAYLO, 'rb').read()
e_phoff = struct.unpack('<Q', f[0x20:0x28])[0]
e_phentsize = struct.unpack('<H', f[0x36:0x38])[0]
e_phnum = struct.unpack('<H', f[0x38:0x3a])[0]
segs = []
for i in range(e_phnum):
    off = e_phoff + i * e_phentsize
    p_offset, p_vaddr, p_paddr, p_filesz = struct.unpack('<QQQQ', f[off+8:off+40])
    segs.append((p_paddr, p_offset, p_filesz))

def payload_byte(addr):
    for p_paddr, p_offset, p_filesz in segs:
        if p_paddr <= addr < p_paddr + p_filesz:
            return f[p_offset + (addr - p_paddr)]
    return None

# scan window: pcs in the fdt scan region 0x800125xx-0x80013fxx execute loads.
# restrict verification to read-only region < 0x80041000 (bss/scratch is above)
checked = 0
mismatch = 0
samples = []
widths = {}
with open(TRACE) as t:
    for line in t:
        if not line.startswith('3 0x'):
            continue
        if ' mem ' not in line or ' x' not in line:
            continue
        parts = line.split()
        # format: 3 0xPC (0xINSTR) xNN 0xVAL mem 0xADDR [0xWVAL]
        try:
            pc = int(parts[1], 16)
        except Exception:
            continue
        if not (0x80012400 <= pc <= 0x80014100):
            continue
        try:
            mi = parts.index('mem')
        except ValueError:
            continue
        # register write precedes mem: find 'xNN' token
        xval = None
        for j, p in enumerate(parts):
            if p.startswith('x') and len(p) <= 3 and j + 1 < len(parts) and parts[j+1].startswith('0x'):
                xval = int(parts[j+1], 16)
        if xval is None:
            continue
        addr = int(parts[mi+1], 16)
        if not (0x80000000 <= addr < 0x80041000):
            continue
        instr = int(parts[2].strip('()'), 16)
        opcode = instr & 0x7f
        funct3 = (instr >> 12) & 7
        if opcode != 0x03:  # not a load
            continue
        exp = payload_byte(addr)
        if exp is None:
            continue
        checked += 1
        widths[funct3] = widths.get(funct3, 0) + 1
        if (xval & 0xff) != exp:
            mismatch += 1
            if len(samples) < 12:
                samples.append((hex(pc), hex(addr), hex(xval & 0xff), hex(exp), hex(instr)))

print(f'BULK_VERIFY checked={checked} mismatch={mismatch} widths={widths}')
for s in samples:
    print('MISMATCH pc=%s addr=%s got_low=%s exp=%s instr=%s' % s)
