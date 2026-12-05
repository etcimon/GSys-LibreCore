import sys, random
sys.path.insert(0, '/mnt/e/cva6/corev_apu/apu/tools')
sys.path.insert(0, '/mnt/e/cva6/corev_apu/apu/tools/shader')
import vn_golden as V
import gen_vn_tables as G
import vkxml

profile = V.tomllib.loads((G.TOOLS / 'vn_device_profile.toml').read_text(encoding='utf-8'))
model = G.Model(profile)
names = model.read_command_set(G.TOOLS / 'vn_command_set.txt')
model.run(names)
model, asm = V.build_assembly(model)
sim = V.Sim(model, asm)
enc = V.Enc(model)
gen = V.ArgGen(model, random.Random(1))
supported = {t.name: t for t in
             model.gen.supported_types[vkxml.VkType.COMMAND]}

def st(tyname, **kw):
    a = gen.gen_struct(model.reg.type_table[tyname])
    a.update(kw)
    return a

CB = 0x400000001001
SRCBUF = 0x500000001002
DSTBUF = 0x500000001001
IMGA = 0x700000001001
IMGB = 0x700000001002

def show(name, args):
    ty = supported[name]
    words = enc.command(ty, args)
    rec = sim.run(words)
    print('=====', name, 'words', len(words), 'consumed', rec['words'])
    print(' type', rec['type'], 'fault', rec['fault'],
          'fw', rec['fault_word'], 'fv', hex(rec['fault_val']))
    for k in sorted(rec):
        v = rec[k]
        if isinstance(v, list):
            print(' ', k, [hex(x) if isinstance(x, int) else x for x in v])
        else:
            print(' ', k, hex(v) if isinstance(v, int) else v)
    print('  words:', ' '.join('%08x' % w for w in words))

regs = [st('VkBufferCopy', srcOffset=4, dstOffset=12, size=32),
        st('VkBufferCopy', srcOffset=68, dstOffset=76, size=16)]
regs2 = [st('VkBufferCopy2', srcOffset=4, dstOffset=12, size=32),
         st('VkBufferCopy2', srcOffset=68, dstOffset=76, size=16)]
show('vkCmdCopyBuffer', dict(commandBuffer=CB, srcBuffer=SRCBUF,
     dstBuffer=DSTBUF, regionCount=2, pRegions=regs))
show('vkCmdCopyBuffer2', dict(commandBuffer=CB,
     pCopyBufferInfo=st('VkCopyBufferInfo2', srcBuffer=SRCBUF,
                        dstBuffer=DSTBUF, regionCount=2, pRegions=regs2)))
