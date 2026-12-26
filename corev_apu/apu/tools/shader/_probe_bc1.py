#!/usr/bin/env python3
# Controlled BC1 decode probe: one 4x4 block, texelFetch all 16 texels.
import os, sys, struct, json, subprocess, tempfile
HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import img_fmts, shader_vectors as sv
OUT = tempfile.mkdtemp(prefix='bc1probe_')
ORACLE = os.environ.get('ORACLE', '/home/etcim/g6lc-vk-oracle')
SPV = "/home/etcim/dbg_bc1_opt.spv"
VKF = sv.IMG_VKFMT

def run_block(c0, c1, idxfn, tag):
    idx = 0
    for p in range(16):
        idx |= (idxfn(p) & 3) << (p * 2)
    blk = bytes([c0 & 0xFF, c0 >> 8, c1 & 0xFF, c1 >> 8,
                 idx & 0xFF, (idx >> 8) & 0xFF, (idx >> 16) & 0xFF,
                 (idx >> 24) & 0xFF])
    img = blk + b'\x00' * (64 - 8)
    ip = OUT + '/img_%s.bin' % tag
    open(ip, 'wb').write(img)
    op = OUT + '/out_%s.bin' % tag
    open(op, 'wb').write(b'\x00' * 256)      # output init (zeros)
    descj = {'gx': 1, 'gy': 1, 'gz': 1, 'bindings': [
        {'set': 0, 'binding': 0, 'size': 64, 'init': ip,
         'idx': 0, 'dyn': 0, 'kind': 1, 'img': 1, 'imgfmt': VKF[46],
         'imgw': 4, 'imgh': 4, 'imgmips': 1, 'imglayers': 1, 'imgarr': 0,
         'swz0': 0, 'swz1': 0, 'swz2': 0, 'swz3': 0,
         'smpmag': 0, 'smpmin': 0, 'smpmm': 0, 'smpau': 2, 'smpav': 2,
         'smpaw': 0, 'smpbc': 0, 'smpminl': 0, 'smpmaxl': 0, 'smpbias': 0},
        {'set': 0, 'binding': 1, 'size': 256, 'init': op,
         'idx': 0, 'dyn': 0, 'kind': 7},
    ]}
    dj = OUT + '/d_%s.json' % tag
    open(dj, 'w').write(json.dumps(descj))
    env = dict(os.environ); env['VK_DRIVER_FILES'] = '/usr/share/vulkan/icd.d/lvp_icd.json'
    r = subprocess.run([ORACLE, SPV, dj, op], env=env,
                       capture_output=True, text=True)
    if r.returncode != 0:
        print(tag, 'ORACLE FAIL', r.stderr[-300:]); return None
    data = open(op, 'rb').read()
    w = struct.unpack('<%dI' % (len(data)//4), data)
    return [struct.unpack('<f', struct.pack('<I', w[i*4+c]))[0]
            for i in range(16) for c in range(4)]

c0 = (30 << 11) | (32 << 5) | 30     # R0=30,G0=32,B0=30
c1 = (10 << 11) | (20 << 5) | 8      # R1=10,G1=20,B1=8
print('=== blockA c0=%04x c1=%04x (c0>c1, 4-colour) ===' % (c0, c1))
res = run_block(c0, c1, lambda p: p // 4, 'A')
if res:
    for i in range(16):
        x, y = i & 3, i >> 2
        p = y * 4 + x
        code = p // 4
        o = res[i*4:i*4+4]
        print('texel i=%2d p=%2d code%d  oracle=%s' %
              (i, p, code, ['%.5f' % v for v in o]))
