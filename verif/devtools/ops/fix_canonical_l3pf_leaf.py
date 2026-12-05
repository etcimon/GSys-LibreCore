from pathlib import Path
p=Path('verif/tb/l2/tb_g6lc_l3_pf_ewt_hyp8.sv')
b=p.read_bytes()
nl=b'\r\n' if b.count(b'\r\n') > b.count(b'\n')//2 else b'\n'
def nb(s):
    return s.replace('\n', nl.decode()).encode()
# Add exact handshake counters/monitors.
old=nb('''  int unsigned hits = 0, iss_n = 0, use_n = 0, drp_n = 0;
  always @(posedge clk) if (rst_n) begin
    if (l3_hit) hits  <= hits + 1;
    if (pf_iss) iss_n <= iss_n + 1;
    if (pf_use) use_n <= use_n + 1;
    if (pf_drp) drp_n <= drp_n + 1;
  end''')
new=nb('''  int unsigned hits = 0, iss_n = 0, use_n = 0, drp_n = 0;
  int unsigned ar_fire_n = 0, r_fire_n = 0;
  logic [63:0] last_rdata = '0;
  always @(posedge clk) if (rst_n) begin
    if (l3_hit) hits  <= hits + 1;
    if (pf_iss) iss_n <= iss_n + 1;
    if (pf_use) use_n <= use_n + 1;
    if (pf_drp) drp_n <= drp_n + 1;
    if (slv_req.ar_valid && slv_resp.ar_ready) ar_fire_n <= ar_fire_n + 1;
    if (slv_resp.r_valid && slv_req.r_ready) begin
      r_fire_n <= r_fire_n + 1;
      last_rdata <= slv_resp.r.data;
    end
  end''')
if old not in b:
    raise SystemExit('counter block pattern not found')
b=b.replace(old,new,1)
old=nb('''    while (!slv_resp.ar_ready) tick();
    tick();
    slv_req.ar_valid = 1'b0;
    while (!slv_resp.r_valid) tick();
    rdata   = slv_resp.r.data;
    was_hit = (hits > h0);
    tick();''')
new=nb('''    begin
      int unsigned af0, rf0;
      af0 = ar_fire_n; rf0 = r_fire_n;
      while (ar_fire_n == af0) tick();
      slv_req.ar_valid = 1'b0;
      while (r_fire_n == rf0) tick();
      rdata   = last_rdata;
      was_hit = (hits > h0);
      tick();
    end''')
if old not in b:
    raise SystemExit('handshake pattern not found')
b=b.replace(old,new,1)
old=nb('''    // 1. Warm EVERY set/way of the 16-way L3 (8 sets x 16 ways = 128 lines)
    //    Use separate 4KiB pages per line (stride 4096+64) so warmup fills all
    //    sets/ways completely without creating a false page stream.
    for (int s = 0; s < NUM_SETS; s++) begin
      for (int w = 0; w < SET_ASSOC; w++) begin
        do_read(64'h8000_0000 + (64'(w) << 12) + (64'(s) << 6), d, h);
      end
    end''')
new=nb('''    // 1. Warm EVERY set/way of the 16-way L3 (8 sets x 16 ways = 128 lines).
    //    Use one line in each of 128 distinct 4 KiB pages so warmup cannot
    //    train the page-keyed stride prefetcher; choose the in-page offset to
    //    cover all 8 sets and the page number to provide 16 distinct ways.
    for (int s = 0; s < NUM_SETS; s++) begin
      for (int w = 0; w < SET_ASSOC; w++) begin
        do_read(64'h8000_0000 + (64'(w * NUM_SETS + s) << 12) + (64'(s) << 6), d, h);
      end
    end''')
if old not in b:
    raise SystemExit('warmup pattern not found')
b=b.replace(old,new,1)
p.write_bytes(b)
print('canonical leaf handshake+warmup fixed, newline', 'CRLF' if nl==b'\r\n' else 'LF')
