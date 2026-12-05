from pathlib import Path
src=Path('build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/l2_cache/g6lc_l2_top.sv')
out=Path('.devin-tmp/g6lc_l2_top.earlyserve2.sv')
s=src.read_text()
old="""  logic [MSHR_DEPTH-1:0]         fill_hint_q, fill_hint_d;
  logic                          head_pf, pf_retire;
"""
new="""  logic [MSHR_DEPTH-1:0]         fill_hint_q, fill_hint_d;
  // Experimental early-serve bookkeeping: set once a demand fill's primary
  // burst has been forwarded before whole-line retirement. Prototype only.
  logic [MSHR_DEPTH-1:0]         fill_eserved_q, fill_eserved_d;
  logic                          serve_early_q, serve_early_d;
  logic                          early_pend;
  logic [BEAT_IDX_W:0]           early_base, early_need;
  logic                          head_pf, pf_retire;
"""
assert s.count(old)==1; s=s.replace(old,new)
old="""  assign serve_pend     = (fifo_cnt_q != '0) &&
                          (head_state == F_READY) &&
                          !(head_pf && !mshr_waiter_valid);
  assign pf_retire      = (fifo_cnt_q != '0) &&
                          (head_state == F_READY) &&
                          head_pf && !mshr_waiter_valid &&
                          (state_q != S_SERVE) && (state_q != S_SERVE_POP);
"""
new="""  assign serve_pend     = (fifo_cnt_q != '0) &&
                          (head_state == F_READY) &&
                          !((head_pf || fill_eserved_q[head_idx]) && !mshr_waiter_valid);
  assign pf_retire      = (fifo_cnt_q != '0) &&
                          (head_state == F_READY) &&
                          (head_pf || fill_eserved_q[head_idx]) && !mshr_waiter_valid &&
                          (state_q != S_SERVE) && (state_q != S_SERVE_POP);
  // Experimental: once every beat needed by the primary burst has been
  // collected, forward that burst without waiting for the rest of the line.
  // Restricted to an in-line demand burst; wrap/cross-line shapes keep the
  // conservative whole-fill path. fill_bcnt is a count of contiguous line
  // beats because FILL_ID bursts return in issue order.
  assign early_base = {1'b0, head_addr[OFF_BITS-1:BEAT_ADDR_LSB]};
  assign early_need = early_base + (BEAT_IDX_W + 1)'(head_len) + 1'b1;
  assign early_pend = (fifo_cnt_q != '0) &&
                      (head_state == F_FILLING) && collect_active &&
                      (collect_idx == head_idx) &&
                      !head_pf_bit && !fill_eserved_q[head_idx] &&
                      !fill_kill_q[head_idx] &&
                      (fill_ferr_q[head_idx] == axi_pkg::RESP_OKAY) &&
                      (head_len < 8'(BEATS)) &&
                      (early_need <= (BEAT_IDX_W + 1)'(BEATS)) &&
                      (fill_bcnt_q[head_idx] >= early_need);
"""
assert s.count(old)==1; s=s.replace(old,new)
old="""  assign fsm_wants_r = (state_q == S_HIT_WAIT) || (state_q == S_SERVE_POP) ||
                       (serve_pend && ((state_q == S_IDLE) ||
                                       (state_q == S_TAG) ||
                                       (state_q == S_BYPASS_AR)));
"""
new="""  assign fsm_wants_r = (state_q == S_HIT_WAIT) || (state_q == S_SERVE_POP) ||
                       (early_pend && (state_q == S_IDLE)) ||
                       (serve_pend && ((state_q == S_IDLE) ||
                                       (state_q == S_TAG) ||
                                       (state_q == S_BYPASS_AR)));
"""
assert s.count(old)==1; s=s.replace(old,new)
old="""    fill_pf_d     = fill_pf_q;
    fill_hint_d   = fill_hint_q;
    pf_probe_d    = pf_probe_q;
"""
new="""    fill_pf_d     = fill_pf_q;
    fill_hint_d   = fill_hint_q;
    fill_eserved_d = fill_eserved_q;
    serve_early_d = serve_early_q;
    pf_probe_d    = pf_probe_q;
"""
assert s.count(old)==1; s=s.replace(old,new)
old="""        end else if (!slv_accept_block && slv_req_i.ar_valid && (serve_turn_q || !serve_pend) && !prefer_write) begin
          // Prefer reads (MLP); accept write when no AR
"""
new="""        end else if (early_pend && !prefer_write && r_fsm_start_ok &&
                     !rdtrk_probe_match[1]) begin
          // Experimental critical-word forwarding: the head demand fill is
          // still collecting, but every beat of its primary burst is already
          // in the fill buffer. Serve just that burst; the entry remains
          // allocated until the whole fill retires.
          serve_idx_d   = head_idx;
          serve_addr_d  = head_addr;
          serve_id_d    = mshr_complete_id;
          serve_len_d   = head_len;
          serve_beat_d  = '0;
          serve_intr_d  = 1'b0;
          serve_early_d = 1'b1;
          state_d       = S_SERVE;
        end else if (!slv_accept_block && slv_req_i.ar_valid && (serve_turn_q || !serve_pend) && !prefer_write) begin
          // Prefer reads (MLP); accept write when no AR
"""
assert s.count(old)==1; s=s.replace(old,new)
old="""          serve_beat_d = '0;
          serve_intr_d = 1'b0;
          // A pf fill has no primary burst: waitered pf heads start at the
          // waiter pop; the waitless case is retired inline (pf_retire).
          state_d      = head_pf ? S_SERVE_POP : S_SERVE;
"""
new="""          serve_beat_d = '0;
          serve_intr_d = 1'b0;
          serve_early_d = 1'b0;
          // A pf fill has no primary burst: waitered pf heads start at the
          // waiter pop; the waitless case is retired inline (pf_retire).
          state_d      = (head_pf || fill_eserved_q[head_idx]) ? S_SERVE_POP : S_SERVE;
"""
assert s.count(old)==1; s=s.replace(old,new)
s=s.replace("""          serve_intr_d = 1'b1;
          state_d      = head_pf ? S_SERVE_POP : S_SERVE;
""","""          serve_intr_d = 1'b1;
          serve_early_d = 1'b0;
          state_d      = (head_pf || fill_eserved_q[head_idx]) ? S_SERVE_POP : S_SERVE;
""")
s=s.replace("""          serve_intr_d=1'b1;
          state_d=head_pf ? S_SERVE_POP : S_SERVE;
""","""          serve_intr_d=1'b1;
          serve_early_d=1'b0;
          state_d=(head_pf || fill_eserved_q[head_idx]) ? S_SERVE_POP : S_SERVE;
""")
old="""        if (slv_req_i.r_ready) begin
          if (serve_beat_q == serve_len_q) begin
            serve_beat_d = '0;
            // Serve any same-line reader that attached before retiring the
            // MSHR entry; the entry must stay valid until then.
            if (mshr_waiter_valid) begin
              state_d = S_SERVE_POP;
            end else begin
"""
new="""        if (slv_req_i.r_ready) begin
          if (serve_beat_q == serve_len_q) begin
            serve_beat_d = '0;
            if (serve_early_q) begin
              // Primary burst is complete, but the fill entry stays live
              // until the whole line is collected/installed. Waiters, if
              // any, are served only after the conservative F_READY point.
              fill_eserved_d[serve_idx_q] = 1'b1;
              serve_early_d = 1'b0;
              serve_intr_d  = 1'b0;
              state_d       = S_IDLE;
            // Serve any same-line reader that attached before retiring the
            // MSHR entry; the entry must stay valid until then.
            end else if (mshr_waiter_valid) begin
              state_d = S_SERVE_POP;
            end else begin
"""
assert s.count(old)==1; s=s.replace(old,new)
old="""                fill_pf_d[mshr_alloc_idx]    = 1'b0;
                fill_hint_d[mshr_alloc_idx]  = pf_hint_in;
"""
new="""                fill_pf_d[mshr_alloc_idx]    = 1'b0;
                fill_hint_d[mshr_alloc_idx]  = pf_hint_in;
                fill_eserved_d[mshr_alloc_idx] = 1'b0;
"""
assert s.count(old)==1; s=s.replace(old,new)
old="""        fill_pf_d[mshr_alloc_idx]    = 1'b1;
        fill_hint_d[mshr_alloc_idx]  = 1'b1;
"""
new="""        fill_pf_d[mshr_alloc_idx]    = 1'b1;
        fill_hint_d[mshr_alloc_idx]  = 1'b1;
        fill_eserved_d[mshr_alloc_idx] = 1'b0;
"""
if s.count(old)==1:
    s=s.replace(old,new)
else:
    print('warn pf alloc pattern count',s.count(old))
old="""      fill_pf_q   <= '0;
      fill_hint_q <= '0;
      pf_probe_q  <= 1'b0;
"""
new="""      fill_pf_q   <= '0;
      fill_hint_q <= '0;
      fill_eserved_q <= '0;
      serve_early_q <= 1'b0;
      pf_probe_q  <= 1'b0;
"""
assert s.count(old)==1; s=s.replace(old,new)
old="""      fill_pf_q   <= fill_pf_d;
      fill_hint_q <= fill_hint_d;
      pf_probe_q  <= pf_probe_d;
"""
new="""      fill_pf_q   <= fill_pf_d;
      fill_hint_q <= fill_hint_d;
      fill_eserved_q <= fill_eserved_d;
      serve_early_q <= serve_early_d;
      pf_probe_q  <= pf_probe_d;
"""
assert s.count(old)==1; s=s.replace(old,new)
out.write_text(s)
print('written',out,'early_pend',s.count('early_pend'),'eserved',s.count('fill_eserved'),'serve_early',s.count('serve_early'))
