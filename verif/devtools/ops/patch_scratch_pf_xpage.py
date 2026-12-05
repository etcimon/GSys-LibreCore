from pathlib import Path
p=Path('.devin-tmp/coh-l2-test/hyp_apu/l2_cache/g6lc_l2_pf.sv')
s=p.read_text()
# Add xcont signals.
old="""  logic [NR_STREAMS-1:0]     train_match;
  logic [NR_STREAMS-1:0]     alloc_oh;"""
new="""  logic [NR_STREAMS-1:0]     train_match;
  logic [NR_STREAMS-1:0]     train_xcont;
  logic [NR_STREAMS-1:0]     alloc_oh;"""
assert old in s
s=s.replace(old,new,1)
# Broaden train match with an experimental adjacent/continuation-page stride-1 carry.
old="""  always_comb begin : p_train_match
    for (int unsigned s = 0; s < NR_STREAMS; s++) begin
      train_match[s] = st_q[s].valid && (st_q[s].page == page_of(train_line));
    end
    train_hit = |train_match;
  end"""
new="""  always_comb begin : p_train_match
    for (int unsigned s = 0; s < NR_STREAMS; s++) begin
      logic [LINE_BITS-1:0] xdelta_s;
      xdelta_s = train_line - st_q[s].last;
`ifdef G6LC_PF_XPAGE_CONTINUE
      // Experimental leaf hook: a confirmed stride-1 stream may continue into
      // the next physical page. Demand hits do not retrain `last`, so accept a
      // small positive line gap (<= PF_DISTANCE+4) rather than only last+1.
      train_xcont[s] = st_q[s].valid && (st_q[s].conf >= 2'd2) &&
                       (st_q[s].stride == DLT_W'(1)) &&
                       (page_of(train_line) != st_q[s].page) &&
                       (xdelta_s != '0) && !xdelta_s[LINE_BITS-1] &&
                       (xdelta_s <= LINE_BITS'(PF_DISTANCE + 4));
`else
      train_xcont[s] = 1'b0;
`endif
      train_match[s] = st_q[s].valid &&
                       ((st_q[s].page == page_of(train_line)) || train_xcont[s]);
    end
    train_hit = |train_match;
  end"""
assert old in s
s=s.replace(old,new,1)
# Preserve stride and treat continuation as confirmed.
old="""      tr_d_s[s]       = d_s;
      tr_str_s[s]     = str_s;"""
new="""      tr_d_s[s]       = d_s;
      tr_str_s[s]     = train_xcont[s] ? st_q[s].stride : str_s;"""
assert old in s
s=s.replace(old,new,1)
old="""      tr_confirm_s[s] = st_q[s].seen && (d_s == st_q[s].stride);"""
new="""      tr_confirm_s[s] = train_xcont[s] ||
                        (st_q[s].seen && (d_s == st_q[s].stride));"""
assert old in s
s=s.replace(old,new,1)
# Move stream page forward on continuation.
old="""      if (train_i && train_match[s]) begin
        st_d[s].last = train_line;"""
new="""      if (train_i && train_match[s]) begin
        st_d[s].last = train_line;
        if (train_xcont[s]) st_d[s].page = page_of(train_line);"""
assert old in s
s=s.replace(old,new,1)
p.write_text(s)
print('scratch pf xpage hook installed')
