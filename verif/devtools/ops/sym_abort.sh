python3 - <<'PYEOF'
try:
 from elftools.elf.elffile import ELFFile
except Exception as e:
 print('no pyelftools',e); raise SystemExit
p='/opt/testharness/runs/fw1cpu-openwrt-blshzmini64safe/output/fw_payload.elf'
pc=0xffffffff80037730
with open(p,'rb') as f:
 e=ELFFile(f)
 print('machine',e['e_machine'],'entry',hex(e['e_entry']))
 syms=[]
 for sec in e.iter_sections():
  if sec['sh_type'] in ('SHT_SYMTAB','SHT_DYNSYM'):
   for s in sec.iter_symbols():
    v=s['st_value']; sz=s['st_size']; name=s.name
    if v and v<=pc and (not sz or pc<v+sz): syms.append((v,sz,name))
 print('matches')
 for x in sorted(syms,reverse=True)[:10]:print(hex(x[0]),x[1],x[2])
 print('nearest')
 alls=[]
 for sec in e.iter_sections():
  if sec['sh_type'] in ('SHT_SYMTAB','SHT_DYNSYM'):
   for s in sec.iter_symbols():
    if s['st_value'] and s['st_value']<=pc:alls.append((s['st_value'],s.name,s['st_size']))
 for x in sorted(alls,reverse=True)[:10]:print(hex(x[0]),x[1],x[2])

PYEOF
