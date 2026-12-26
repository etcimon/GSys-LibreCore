#!/usr/bin/env python3
# Dump exact fp32 for BC2 blocks across all codes -> fit interpolation.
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
    img = (bytes([0xFF]*8) + bc1) + b'\x00' * (64 - 16)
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
    return [w[i*4+c] for c in range(3)]   # RGB only

def e5(v): return ((v<<3)|(v>>2))&0xFF
def e6(v): return ((v<<2)|(v>>4))&0xFF
def fields(c):
    return ((c>>11)&0x1F, (c>>5)&0x3F, c&0x1F)

for (c0,c1,tag) in ((0xF41E,0x5288,'A'), (0x2de6,0x545e,'B')):
    print('=== %s c0=%04x c1=%04x ==='%(tag,c0,c1))
    f0=fields(c0); f1=fields(c1)
    print('  c0 fields R%d G%d B%d ; c1 R%d G%d B%d'%(f0+f1))
    for code in (2,3):
        ws = run(c0,c1,code,'%s%d'%(tag,code))
        # expanded endpoints
        ep0=[e5(f0[0]),e6(f0[1]),e5(f0[2])]; ep1=[e5(f1[0]),e6(f1[1]),e5(f1[2])]
        print('  code%d ep0=%s ep1=%s'%(code,ep0,ep1))
        for ch in range(3):
            w=ws[ch]; f=struct.unpack('<f',struct.pack('<I',w))[0]
            n = (2*ep0[ch]+ep1[ch]) if code==2 else (ep0[ch]+2*ep1[ch])
            print('    ch%d n=%d n/3=%.4f orc=%08x %.6f *255=%.4f'%(
                ch,n,n/3.0,w,f,f*255))
