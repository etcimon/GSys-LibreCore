#!/usr/bin/env python3
# Exact fp32 bits of BC2 interpolated texels -> determine quantization.
import os, sys, struct, json, subprocess, tempfile
HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import shader_vectors as sv
OUT = tempfile.mkdtemp(prefix='bc2p_')
ORACLE = os.environ.get('ORACLE', '/home/etcim/g6lc-vk-oracle')
SPV = '/home/etcim/dbg_bc1_opt.spv'
VKF = sv.IMG_VKFMT

def run(c0, c1, code, tag, fmt=48):
    idx = (code * 0x55555555) & 0xFFFFFFFF
    bc1 = bytes([c0 & 0xFF, c0 >> 8, c1 & 0xFF, c1 >> 8,
                 idx & 0xFF, (idx >> 8) & 0xFF, (idx >> 16) & 0xFF,
                 (idx >> 24) & 0xFF])
    img = bytes([0xFF]*8) + bc1
    img = img + b'\x00' * (64 - 16)
    ip = OUT + '/i%s.bin' % tag; open(ip, 'wb').write(img)
    op = OUT + '/o%s.bin' % tag; open(op, 'wb').write(b'\x00' * 256)
    descj = {'gx': 1, 'gy': 1, 'gz': 1, 'bindings': [
        {'set': 0, 'binding': 0, 'size': 64, 'init': ip, 'idx': 0,
         'dyn': 0, 'kind': 1, 'img': 1, 'imgfmt': VKF[fmt], 'imgw': 4,
         'imgh': 4, 'imgmips': 1, 'imglayers': 1, 'imgarr': 0,
         'swz0': 0, 'swz1': 0, 'swz2': 0, 'swz3': 0,
         'smpmag': 0, 'smpmin': 0, 'smpmm': 0, 'smpau': 2, 'smpav': 2,
         'smpaw': 0, 'smpbc': 0, 'smpminl': 0, 'smpmaxl': 0, 'smpbias': 0},
        {'set': 0, 'binding': 1, 'size': 256, 'init': op, 'idx': 0,
         'dyn': 0, 'kind': 7}]}
    dj = OUT + '/d%s.json' % tag; open(dj, 'w').write(json.dumps(descj))
    env = dict(os.environ); env['VK_DRIVER_FILES'] = '/usr/share/vulkan/icd.d/lvp_icd.json'
    subprocess.run([ORACLE, SPV, dj, op], env=env, capture_output=True, text=True)
    w = struct.unpack('<%dI' % (os.path.getsize(op)//4), open(op,'rb').read())
    i = 5
    return [w[i*4+c] for c in range(4)]

c0, c1 = 0x2de6, 0x545e
print('code -> fp32 hex + value + *255')
for code in range(4):
    ws = run(c0, c1, code, 'b%d' % code)
    vals = []
    for w in ws:
        f = struct.unpack('<f', struct.pack('<I', w))[0]
        vals.append('%08x %.6f (%.3f)' % (w, f, f*255))
    print('code%d:' % code, vals)
