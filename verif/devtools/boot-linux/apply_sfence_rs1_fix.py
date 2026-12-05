from pathlib import Path
p=Path('build-platform/workspace/hyp/hyp_redesign_core_8fo4/core/g6lc_decode_s3.sv')
s=p.read_text()
old="""    ill_rs1rd = sys_f000 && (instr.itype.rs1 != '0 || instr.itype.rd != '0) &&
                !(G6LCCfg.RVH && v_i);
    v_rs1rd   = sys_f000 && (instr.itype.rs1 != '0 || instr.itype.rd != '0) &&
                G6LCCfg.RVH && v_i;
"""
new="""    ill_rs1rd = sys_f000 && (((instr.itype.rs1 != '0) && !(c_sf || c_hvv || c_hgv)) ||
                (instr.itype.rd != '0)) && !(G6LCCfg.RVH && v_i);
    v_rs1rd   = sys_f000 && (((instr.itype.rs1 != '0) && !(c_sf || c_hvv || c_hgv)) ||
                (instr.itype.rd != '0)) && G6LCCfg.RVH && v_i;
"""
if old not in s: raise SystemExit('pattern missing')
p.write_text(s.replace(old,new))
print('patched')
