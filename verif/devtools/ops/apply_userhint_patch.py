from pathlib import Path

def conv(s, nl):
    return s.replace('\n', nl).encode()

def patch(path):
    p=Path(path)
    b=p.read_bytes()
    nl='\r\n' if b.count(b'\r\n')>0 else '\n'
    def rep(old,new,expect=1):
        nonlocal b
        ob=conv(old,nl); nb=conv(new,nl)
        n=b.count(ob)
        if n!=expect:
            raise SystemExit(f'{path}: expected {expect} got {n} for {old[:80]!r}')
        b=b.replace(ob,nb)
    # Capture the request user field; user bit 0 is the cache-local prefetch hint.
    rep('''  logic [2:0]                prot_q, prot_d;
''','''  logic [2:0]                prot_q, prot_d;
  logic [AXI_USER_WIDTH-1:0] user_q, user_d;
''')
    rep('''  logic [MSHR_DEPTH-1:0]         fill_pf_q, fill_pf_d;
''','''  logic [MSHR_DEPTH-1:0]         fill_pf_q, fill_pf_d;
  // Hop-by-hop prefetch provenance for the fill outstanding at each MSHR
  // entry: set either for a locally generated prefetch fill or for a demand
  // fill whose upstream request already carried the hint. The bit is emitted
  // on the downstream fill AR so lower prefetchers do not train on traffic
  // that was itself prefetch-generated.
  logic [MSHR_DEPTH-1:0]         fill_hint_q, fill_hint_d;
''')
    rep('''  logic                          pf_mshr_reserve_full, pf_retry_mshr;
''','''  logic                          pf_mshr_reserve_full, pf_retry_mshr;
  logic                          pf_hint_in;
''')
    rep('''  assign pf_train_miss   = PF_EN && mshr_alloc && (state_q == S_TAG);
''','''  // AXI user bit 0 is reserved inside the cache hierarchy as a prefetch
  // provenance hint. Demand requests must drive it low; a hinted fill is
  // still cached and served normally, but it must not train a downstream
  // stream prefetcher. This prevents L2 prefetch lookahead from recursively
  // amplifying L3 lookahead while preserving training from true demand.
  assign pf_hint_in     = user_q[0];
  assign pf_train_miss  = PF_EN && mshr_alloc && (state_q == S_TAG) && !pf_hint_in;
''')
    rep('''                                     (PF_EVICT_OK && l2_pf_useful_o));
''','''                                     (PF_EVICT_OK && l2_pf_useful_o && !pf_hint_in));
''')
    rep('''    prot_d      = prot_q;
''','''    prot_d      = prot_q;
    user_d      = user_q;
''')
    rep('''          prot_d      = slv_req_i.ar.prot;
''','''          prot_d      = slv_req_i.ar.prot;
          user_d      = slv_req_i.ar.user;
''')
    rep('''          prot_d      = slv_req_i.aw.prot;
''','''          prot_d      = slv_req_i.aw.prot;
          user_d      = slv_req_i.aw.user;
''')
    rep('''    fill_pf_d     = fill_pf_q;
''','''    fill_pf_d     = fill_pf_q;
    fill_hint_d   = fill_hint_q;
''')
    rep('''                fill_pf_d[mshr_alloc_idx]    = 1'b0;
''','''                fill_pf_d[mshr_alloc_idx]    = 1'b0;
                fill_hint_d[mshr_alloc_idx]  = pf_hint_in;
''')
    rep('''        fill_pf_d[mshr_alloc_idx]    = 1'b1;
''','''        fill_pf_d[mshr_alloc_idx]    = 1'b1;
        fill_hint_d[mshr_alloc_idx]  = 1'b1;
''')
    rep('''      mst_req_o.ar.prot  = 3'b000;
''','''      mst_req_o.ar.prot  = 3'b000;
      mst_req_o.ar.user  = '0;
      mst_req_o.ar.user[0] = fill_hint_q[issue_idx];
''')
    rep('''      prot_q      <= '0;
''','''      prot_q      <= '0;
      user_q      <= '0;
''')
    rep('''      fill_pf_q   <= '0;
''','''      fill_pf_q   <= '0;
      fill_hint_q <= '0;
''')
    rep('''      prot_q      <= prot_d;
''','''      prot_q      <= prot_d;
      user_q      <= user_d;
''')
    rep('''      fill_pf_q   <= fill_pf_d;
''','''      fill_pf_q   <= fill_pf_d;
      fill_hint_q <= fill_hint_d;
''')
    p.write_bytes(b)
    print('PATCHED',path)

for f in ['build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/l2_cache/g6lc_l2_top.sv',
          'corev_apu/l2_cache/g6lc_l2_top.sv']:
    patch(f)
