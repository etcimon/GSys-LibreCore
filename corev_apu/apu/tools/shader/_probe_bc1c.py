#!/usr/bin/env python3
# Probe c0<c1 (3-colour) and the exact failing endpoints, all codes.
import os, sys, struct, json, subprocess, tempfile
HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import shader_vectors as sv
OUT = tempfile.mkdtemp(prefix='bc1p_')
ORACLE = os.environ.get('ORACLE', '/home/etcim/g6lc-vk-oracle')
SPV = '/home/etcim/dbg_bc1_opt.spv'
VKF = sv.IMG_VKFMT

def run(c0, c1, code, tag, fmt=46):
    idx = (code * 0x55555555) & 0xFFFFFFFF
    blk = bytes([c0 & 0xFF, c0 >> 8, c1 & 0xFF, c1 >> 8,
                 idx & 0xFF, (idx >> 8) & 0xFF, (idx >> 16) & 0xFF,
                 (idx >> 24) & 0xFF])
    img = blk + b'\x00' * (64 - 8)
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
    r = subprocess.run([ORACLE, SPV, dj, op], env=env, capture_output=True, text=True)
    if r.returncode != 0:
        print(tag, 'FAIL', r.stderr[-200:]); return None
    w = struct.unpack('<%dI' % (os.path.getsize(op)//4), open(op,'rb').read())
    i = 5
    return [round(struct.unpack('<f', struct.pack('<I', w[i*4+c]))[0]*255,4)
            for c in range(4)]

def e5(v): return ((v<<3)|(v>>2))&0xFF
def e6(v): return ((v<<2)|(v>>4))&0xFF

# failing block endpoints
c0, c1 = 0x2de6, 0x545e
print('c0=%04x c1=%04x  c0>c1=%s  (3-colour case)' % (c0,c1,c0>c1))
# expand endpoints
for nm,c in (('c0',c0),('c1',c1)):
    r=(c>>11)&0x1F; g=(c>>5)&0x3F; b=c&0x1F
    print('  %s: R5=%d G6=%d B5=%d -> exp (%d,%d,%d)'%(nm,r,g,b,e5(r),e6(g),e5(b)))
for code in range(4):
    print('code%d ->' % code, run(c0, c1, code, 'x%d' % code))
