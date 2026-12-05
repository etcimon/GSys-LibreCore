from pathlib import Path
p=Path('.devin-tmp/coh-l2-test/tb/tb_g6lc_l3_pf_spacing_hyp8.sv')
s=p.read_text()
s=s.replace('  int unsigned ar_fire_n = 0, r_fire_n = 0;','  int unsigned ar_fire_n = 0, r_fire_n = 0;\n  logic [63:0] last_rdata = \'0;')
s=s.replace('    if (slv_resp.r_valid && slv_req.r_ready) r_fire_n <= r_fire_n + 1;','    if (slv_resp.r_valid && slv_req.r_ready) begin\n      r_fire_n <= r_fire_n + 1;\n      last_rdata <= slv_resp.r.data;\n    end')
old='''    while (!slv_resp.ar_ready) tick();
    tick();
    slv_req.ar_valid = 1'b0;
    while (!slv_resp.r_valid) tick();
    rdata   = slv_resp.r.data;
    was_hit = (hits > h0);
    tick();'''
new='''    begin
      int unsigned af0, rf0;
      af0 = ar_fire_n; rf0 = r_fire_n;
      while (ar_fire_n == af0) tick();
      slv_req.ar_valid = 1'b0;
      while (r_fire_n == rf0) tick();
      rdata   = last_rdata;
      was_hit = (hits > h0);
      tick();
    end'''
if old not in s:
    raise SystemExit('old handshake pattern not found')
s=s.replace(old,new)
p.write_text(s)
print('robust handshake fixed')
