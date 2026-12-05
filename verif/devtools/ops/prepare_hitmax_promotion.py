"""Prepare the evidence-gated hitmax promotion patch.

Not run automatically: apply only after mc-directed-hitmax-t1 SQL evidence
shows the warm-evict/deep-L3 combination is a hit-ratio win.
"""
from pathlib import Path

PAIRS = [
    ('core/include/config_pkg.sv', 'build-platform/workspace/hyp/hyp_redesign_core_8fo4/core/include/config_pkg.sv'),
    ('core/include/build_config_pkg.sv', 'build-platform/workspace/hyp/hyp_redesign_core_8fo4/core/include/build_config_pkg.sv'),
    ('corev_apu/src/g6lc_cluster.sv', 'build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/src/g6lc_cluster.sv'),
]

def patch_config(s):
    old = """    int unsigned L2PfQuiet;           // no PF offer within N cycles of a
                                      // demand miss commit (0→8)
    bit          L3PrefetchEn;        // same engine at the L3 level; shares
                                      // the L2Pf* geometry fields (default 0)
"""
    new = """    int unsigned L2PfQuiet;           // no PF offer within N cycles of a
                                      // demand miss commit (0→8)
    bit          L2PfEvictEn;         // allow PF to replace valid non-pending
                                      // L2 ways; legal only below a
                                      // non-inclusive L3
    bit          L3PfGeometryEn;      // use independent L3 timing geometry;
                                      // 0 = inherit the L2Pf timing fields
    int unsigned L3PfDistance;        // L3 look-ahead in lines (0→inherit)
    int unsigned L3PfMaxOutstanding;  // L3 armed candidates/stream (0→inherit)
    int unsigned L3PfQuiet;           // exact L3 quiet cycles when
                                      // L3PfGeometryEn=1 (0 is aggressive)
    bit          L3PrefetchEn;        // same engine at the L3 level; shares
                                      // the L2Pf* geometry fields (default 0)
"""
    if old not in s: raise SystemExit('user config pattern missing')
    s = s.replace(old, new, 1)
    old = """    int unsigned L2PfMaxOutstanding;
    int unsigned L2PfQuiet;
    bit          L3PrefetchEn;
"""
    new = """    int unsigned L2PfMaxOutstanding;
    int unsigned L2PfQuiet;
    bit          L2PfEvictEn;
    bit          L3PfGeometryEn;
    int unsigned L3PfDistance;
    int unsigned L3PfMaxOutstanding;
    int unsigned L3PfQuiet;
    bit          L3PrefetchEn;
"""
    if old not in s: raise SystemExit('derived config pattern missing')
    s = s.replace(old, new, 1)
    old = """    assert (!(Cfg.L2PrefetchEn && Cfg.L2PfMaxOutstanding == 0));
    assert (!(Cfg.L3PrefetchEn && Cfg.L2PfMaxOutstanding == 0));
"""
    new = """    assert (!(Cfg.L2PrefetchEn && Cfg.L2PfMaxOutstanding == 0));
    assert (!(Cfg.L3PrefetchEn && Cfg.L3PfMaxOutstanding == 0));
    // Warm prefetch eviction is safe in the hyp memory hierarchy only when a
    // non-inclusive L3 is present; otherwise the L2 victim notification is an
    // inclusion contract and prefetch may not bypass it.
    assert (!(Cfg.L2PfEvictEn && !(Cfg.L3En && !Cfg.L3InclusiveEn)));
"""
    if old not in s: raise SystemExit('assert pattern missing')
    s = s.replace(old, new, 1)
    return s

def patch_build_config(s):
    cfgname = 'G6LCCfg' if 'cfg.L2PfQuiet    = (G6LCCfg.L2PfQuiet' in s else 'CVA6Cfg'
    old = f"""    cfg.L2PfQuiet    = ({cfgname}.L2PfQuiet != 0) ? {cfgname}.L2PfQuiet : 8;
    cfg.L3PrefetchEn   = {cfgname}.L3PrefetchEn;
"""
    new = f"""    cfg.L2PfQuiet    = ({cfgname}.L2PfQuiet != 0) ? {cfgname}.L2PfQuiet : 8;
    cfg.L2PfEvictEn  = {cfgname}.L2PfEvictEn;
    // L3 prefetch lookahead is independent only when requested. Zero-valued
    // distance/max-outstanding fields inherit the legacy shared geometry;
    // L3PfGeometryEn makes L3PfQuiet exact so zero is representable there.
    cfg.L3PfGeometryEn = {cfgname}.L3PfGeometryEn;
    cfg.L3PfDistance   = ({cfgname}.L3PfDistance != 0)
                         ? {cfgname}.L3PfDistance : cfg.L2PfDistance;
    cfg.L3PfMaxOutstanding = ({cfgname}.L3PfMaxOutstanding != 0)
                             ? {cfgname}.L3PfMaxOutstanding : cfg.L2PfMaxOutstanding;
    cfg.L3PfQuiet      = {cfgname}.L3PfGeometryEn
                         ? {cfgname}.L3PfQuiet : cfg.L2PfQuiet;
    cfg.L3PrefetchEn   = {cfgname}.L3PrefetchEn;
"""
    if old not in s: raise SystemExit('build config pattern missing')
    return s.replace(old, new, 1)

def patch_cluster(s, cfgname):
    old = f"""        .PF_MAX_OUT     ({cfgname}.L2PfMaxOutstanding != 0 ? {cfgname}.L2PfMaxOutstanding : 32'd1),
        .PF_QUIET       ({cfgname}.L2PfQuiet != 0 ? {cfgname}.L2PfQuiet : 32'd8),
        .AXI_ADDR_WIDTH (AXI_ADDR_WIDTH),
"""
    new = f"""        .PF_MAX_OUT     ({cfgname}.L2PfMaxOutstanding != 0 ? {cfgname}.L2PfMaxOutstanding : 32'd1),
        .PF_QUIET       ({cfgname}.L2PfQuiet != 0 ? {cfgname}.L2PfQuiet : 32'd8),
        .PF_EVICT_OK    ({cfgname}.L2PfEvictEn && {cfgname}.L3En && !{cfgname}.L3InclusiveEn),
        .AXI_ADDR_WIDTH (AXI_ADDR_WIDTH),
"""
    if old not in s: raise SystemExit('L2 cluster pattern missing')
    s = s.replace(old, new, 1)
    old = f"""        .PF_DISTANCE    ({cfgname}.L2PfDistance != 0 ? {cfgname}.L2PfDistance : 32'd2),
        .PF_STRIDE      ({cfgname}.L2PfStrideEn),
        .PF_MSHR_RESERVE({cfgname}.L2PfMshrReserve != 0 ? {cfgname}.L2PfMshrReserve : 32'd1),
        .PF_MAX_OUT     ({cfgname}.L2PfMaxOutstanding != 0 ? {cfgname}.L2PfMaxOutstanding : 32'd1),
        .PF_QUIET       ({cfgname}.L2PfQuiet != 0 ? {cfgname}.L2PfQuiet : 32'd8),
        .PF_EVICT_OK    (!{cfgname}.L3InclusiveEn),
"""
    new = f"""        .PF_DISTANCE    ({cfgname}.L3PfDistance != 0 ? {cfgname}.L3PfDistance :
                          ({cfgname}.L2PfDistance != 0 ? {cfgname}.L2PfDistance : 32'd2)),
        .PF_STRIDE      ({cfgname}.L2PfStrideEn),
        .PF_MSHR_RESERVE({cfgname}.L2PfMshrReserve != 0 ? {cfgname}.L2PfMshrReserve : 32'd1),
        .PF_MAX_OUT     ({cfgname}.L3PfMaxOutstanding != 0 ? {cfgname}.L3PfMaxOutstanding :
                          ({cfgname}.L2PfMaxOutstanding != 0 ? {cfgname}.L2PfMaxOutstanding : 32'd1)),
        .PF_QUIET       ({cfgname}.L3PfGeometryEn ? {cfgname}.L3PfQuiet :
                          ({cfgname}.L2PfQuiet != 0 ? {cfgname}.L2PfQuiet : 32'd8)),
        .PF_EVICT_OK    (!{cfgname}.L3InclusiveEn),
"""
    # Replace only the L3 occurrence: after the L2 edit, the remaining exact
    # six-line PF_EVICT_OK sequence is unique to L3.
    if old not in s: raise SystemExit('L3 cluster pattern missing')
    s = s.replace(old, new, 1)
    return s


def patch_hyp_mc_config(s):
    """Bind the evidence-backed hyp8-mc hitmax operating point after plumbing."""
    if "L2PrefetchEn: bit'(0)" not in s: raise SystemExit('hyp L2PrefetchEn pattern missing')
    s=s.replace("L2PrefetchEn: bit'(0)","L2PrefetchEn: bit'(1)",1)
    if "L2MshrDepth: unsigned'(2)" not in s: raise SystemExit('hyp L2MshrDepth pattern missing')
    s=s.replace("L2MshrDepth: unsigned'(2)","L2MshrDepth: unsigned'(4)",1)
    old="""      L2PfQuiet: unsigned'(2),
      L3PrefetchEn: bit'(1),
"""
    new="""      L2PfQuiet: unsigned'(2),
      L2PfEvictEn: bit'(1),
      L3PfGeometryEn: bit'(1),
      L3PfDistance: unsigned'(8),
      L3PfMaxOutstanding: unsigned'(8),
      L3PfQuiet: unsigned'(0),
      L3PrefetchEn: bit'(1),
"""
    if old not in s: raise SystemExit('hyp pf geometry pattern missing')
    return s.replace(old,new,1)


def patch_target_config_literals(path, hyp_mc=False):
    """Insert disabled defaults in every concrete target config literal.

    SystemVerilog assignment patterns reject omitted struct members, so adding
    cva6_cfg_t fields requires a mechanical default in every target package.
    Symlinked compatibility aliases are skipped; their physical targets are
    patched directly.
    """
    p = Path(path)
    try:
        s = p.read_text(encoding='utf-8')
    except OSError:
        return 'skip-unreadable'
    if 'L2PfEvictEn:' in s:
        return 'already'
    lines = s.splitlines(True)
    out = []
    done = False
    for line in lines:
        out.append(line)
        if (not done) and ('L2PfQuiet: unsigned' in line):
            indent = line[:len(line) - len(line.lstrip())]
            out.extend([
                f"{indent}L2PfEvictEn: bit'(0),\n",
                f"{indent}L3PfGeometryEn: bit'(0),\n",
                f"{indent}L3PfDistance: unsigned'(0),\n",
                f"{indent}L3PfMaxOutstanding: unsigned'(0),\n",
                f"{indent}L3PfQuiet: unsigned'(0),\n",
            ])
            done = True
    if not done:
        return 'no-literal'
    s = ''.join(out)
    if hyp_mc:
        replacements = [
            ("L2PfEvictEn: bit'(0)", "L2PfEvictEn: bit'(1)"),
            ("L3PfGeometryEn: bit'(0)", "L3PfGeometryEn: bit'(1)"),
            ("L3PfDistance: unsigned'(0)", "L3PfDistance: unsigned'(8)"),
            ("L3PfMaxOutstanding: unsigned'(0)", "L3PfMaxOutstanding: unsigned'(8)"),
        ]
        for old, new in replacements:
            if old not in s: raise SystemExit(f'hyp mc override pattern missing: {old}')
            s = s.replace(old, new, 1)
    p.write_text(s, encoding='utf-8')
    return 'patched'


def patch_all_target_configs():
    roots = [
        Path('core/include'),
        Path('build-platform/workspace/hyp/hyp_redesign_core_8fo4/core/include'),
    ]
    counts = {}
    for root in roots:
        for p in sorted(root.glob('*config_pkg.sv')):
            if p.name in ('config_pkg.sv', 'build_config_pkg.sv'):
                continue
            result = patch_target_config_literals(p, hyp_mc=(p.name == 'g6lc64_hyp8_mc_config_pkg.sv'))
            counts[result] = counts.get(result, 0) + 1
            if result == 'patched':
                print('patched target config', p)
    print('target config results', counts)


def apply():
    for main, hyp in PAIRS[:2]:
        for fn in [main, hyp]:
            p=Path(fn); s=p.read_text(encoding="utf-8")
            s = patch_config(s) if 'config_pkg.sv' in fn and 'build_config' not in fn else patch_build_config(s)
            p.write_text(s,encoding="utf-8")
            print('patched',fn)
    for fn,cfg in [('corev_apu/src/g6lc_cluster.sv','CVA6Cfg'),
                   ('build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/src/g6lc_cluster.sv','G6LCCfg')]:
        p=Path(fn); s=p.read_text(encoding="utf-8")
        p.write_text(patch_cluster(s,cfg),encoding="utf-8"); print('patched',fn)
    hp=Path('build-platform/workspace/hyp/hyp_redesign_core_8fo4/core/include/g6lc64_hyp8_mc_config_pkg.sv')
    hs=hp.read_text(encoding='utf-8')
    if "L2PrefetchEn: bit'(0)" not in hs: raise SystemExit('hyp L2PrefetchEn pattern missing')
    hs=hs.replace("L2PrefetchEn: bit'(0)","L2PrefetchEn: bit'(1)",1)
    if "L2MshrDepth: unsigned'(2)" not in hs: raise SystemExit('hyp L2MshrDepth pattern missing')
    hs=hs.replace("L2MshrDepth: unsigned'(2)","L2MshrDepth: unsigned'(4)",1)
    hp.write_text(hs,encoding='utf-8')
    print('patched hyp mc prefetch enable/MSHR',hp)
    patch_all_target_configs()

if __name__ == '__main__':
    apply()
