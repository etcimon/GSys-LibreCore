// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: MIT
`timescale 1ns/1ps
// Reusable apu_mp slave model for the 3c-i gate benches.  Backs both
// address domains with word arrays the parent TB pokes hierarchically
// (i_mem.gmem / i_mem.apm): dom=0 -> gmem (guest), dom=1 -> apm
// (aperture).  One in-flight request per port; per-port ready dice and
// response latency are plusarg-controlled:
//   +mp_lat_min=<n>   (default 1)
//   +mp_lat_max=<n>   (default 1)
//   +mp_ready_pct=<n> (default 100 — percentage of cycles ready is up)
// Ready is combinational; a request accepted at cycle T responds at
// T+lat (writes commit at response time — matching the apmem "B beat"
// ordering).  The model never answers twice and never errs; address
// classification/bounds checking is apmem's job upstream.
module tb_apu_mp_mem
  import g6lc_apu_mp_pkg::*;
#(
  parameter int unsigned N   = 3,
  parameter int unsigned GMW = 32'h40000,   // guest words (1 MiB)
  parameter int unsigned APW = 32'h40000,   // aperture words (1 MiB)
  // §12.3 F5: the aperture word range [PWB, PWB+PPW) is the
  // device-private arena; the dense model covers [0,APW) plus that
  // range, addressed through the compressed apix() view
  parameter int unsigned PWB = 0,
  parameter int unsigned PPW = 0,
  // §5a-ii: the aperture-write allow-list polices guest-visible
  // traffic only; a requester whose port carries internal
  // infrastructure writes (ObjMem's entry/directory/payload traffic
  // into the static carve) is exempt via its bit here
  parameter logic [N-1:0]    GUARD_SKIP = '0
) (
  input  logic               clk_i,
  input  logic               rst_ni,
  input  logic [N-1:0]       req_valid_i,
  output logic [N-1:0]       req_ready_o,
  input  apu_mp_req_t [N-1:0] req_i,
  output logic [N-1:0]       rsp_valid_o,
  output apu_mp_rsp_t [N-1:0] rsp_o
);
  // backing stores, 32-bit words; the parent TB reads/writes these
  // directly for tape loads and result checks
  logic [31:0] gmem [GMW];
  logic [31:0] apm  [APW + PPW];

  // compressed aperture index: [0,APW) is the dense low window and
  // [APW,APW+PPW) maps the device-private arena [PWB,PWB+PPW)
  function automatic int unsigned apix(input int unsigned w);
    if (APW != 0 && w < APW) return w;
    if (w >= PWB && w < PWB + PPW) return APW + (w - PWB);
    $fatal(1, "aperture word %0d past dense model", w);
    return 0;
  endfunction

  // OOB predicate mirroring apix, for diagnostic $display tags (the
  // $fatal inside apix still fires on the first bad access).
  function automatic logic apix_oob(input int unsigned w);
    apix_oob = !((APW != 0 && w < APW) || (w >= PWB && w < PWB + PPW));
  endfunction

  int unsigned lat_min, lat_max, rdy_pct;

  // §12.3 5b-r2 C: optional aperture-write allow-list.  The parent TB
  // arms it through the TP_APGUARD tape op (guard_on + ranges, aperture
  // byte offsets); every dom=1 write outside a listed range is fatal.
  // Peers that bypass this model (the vgtop xfer slave) read the same
  // fields hierarchically.
  localparam int unsigned GUARD_MAX = 16;
  logic        guard_on;
  int unsigned guard_n;
  logic [63:0] guard_lo [GUARD_MAX];
  logic [63:0] guard_hi [GUARD_MAX];

  function automatic logic guard_ok(input logic [63:0] byt);
    if (!guard_on) return 1'b1;
    for (int gi = 0; gi < guard_n; gi++)
      if (byt >= guard_lo[gi] && byt < guard_hi[gi]) return 1'b1;
    return 1'b0;
  endfunction

  initial begin
    lat_min = 1; lat_max = 1; rdy_pct = 100;
    guard_on = 1'b0; guard_n = 0;
    for (int gi = 0; gi < GUARD_MAX; gi++) begin
      guard_lo[gi] = '0; guard_hi[gi] = '0;
    end
    void'($value$plusargs("mp_lat_min=%d", lat_min));
    void'($value$plusargs("mp_lat_max=%d", lat_max));
    void'($value$plusargs("mp_ready_pct=%d", rdy_pct));
    if (lat_min == 0) lat_min = 1;
    if (lat_max < lat_min) lat_max = lat_min;
    for (int i = 0; i < GMW; i++) gmem[i] = '0;
    for (int i = 0; i < APW + PPW; i++) apm[i] = '0;
  end

  // per-port state: one outstanding per requester.  §14.1 bursts: a read
  // burst (we=0, beats>=2) returns beats rsp pulses — beat i carries the
  // 8-byte word at addr+i*8, last=1 on the final beat.  A write burst
  // (we=1, beats>=2) is captured beat-by-beat: req_ready stays high while
  // beats remain and each accept commits one 8-byte beat at
  // addr+beat*8 (matching apmem's AXI auto-increment), then a single
  // write response returns after the latency.  wcap_q marks the capture
  // window so the response phase cannot emit early.
  logic [N-1:0]  pend_q;
  int unsigned   cnt_q  [N];
  int unsigned   nb_q   [N];   // total beats in the outstanding burst
  int unsigned   bc_q   [N];   // next beat index to respond
  apu_mp_req_t   rq_q   [N];
  int unsigned   dice_q [N];
  logic [N-1:0]  wcap_q;       // write-burst capture in progress
  int unsigned   wcap_n_q [N]; // write-burst beats captured so far

  // combinational ready; the dice register rotates every cycle so a
  // low duty cycle still passes eventually.  During a write-burst
  // capture req_ready is the per-beat accept strobe — high while beats
  // remain, independent of the response latency dice.
  always_comb begin
    req_ready_o = '0;
    for (int p = 0; p < N; p++)
      req_ready_o[p] = (!pend_q[p] &&
                       (rdy_pct >= 100 || dice_q[p] < rdy_pct)) ||
                      (wcap_q[p] && (wcap_n_q[p] < nb_q[p]));
  end

  // commit one 8-byte write beat (wstrb byte-enables) into the dense
  // guest/aperture arrays.  Shared by single-beat writes (at response
  // time, matching the B-beat ordering) and write-burst beats (at each
  // capture accept).  `a` is the byte address of the 8-byte word.
  task automatic t_wr_beat(input int unsigned   p,
                           input logic [63:0]   a,
                           input logic [63:0]   wd,
                           input logic [7:0]    ws,
                           input logic          dm);
    automatic logic [63:0] aa = a & ~64'h7;
    for (int b = 0; b < 8; b++) begin
      automatic int unsigned byt = int'(aa) + b;
      if (ws[b]) begin
        if (dm) begin
          // dense arrays are smaller than the real windows;
          // first-fit keeps every session low — a genuine
          // over-run is a tape/model bug, never wrap it
          if (!GUARD_SKIP[p] && !guard_ok(64'(byt)))
            $fatal(1, "APGUARD: aperture write outside allow-list off=%0x d=%02x",
                   byt, wd[b*8 +: 8]);
          if (apix_oob(byt >> 2))
            $display("MP_WR_OOB p=%0d byt=%h beatbase=%h", p, byt, aa);
          apm[apix(byt >> 2)][8*(byt[1:0]) +: 8] = wd[b*8 +: 8];
        end else begin
          if ((byt >> 2) >= GMW)
            $fatal(1, "guest word %0d past dense model", byt >> 2);
          gmem[byt >> 2][8*(byt[1:0]) +: 8] = wd[b*8 +: 8];
        end
      end
    end
  endtask

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      pend_q      <= '0;
      wcap_q      <= '0;
      rsp_valid_o <= '0;
      rsp_o       <= '{default: '0};
      for (int p = 0; p < N; p++) begin
        cnt_q[p]    = 0;
        nb_q[p]     = 0;
        bc_q[p]     = 0;
        dice_q[p]   = 0;
        wcap_n_q[p] = 0;
        rq_q[p]     = '0;
      end
    end else begin
      rsp_valid_o <= '0;
      for (int p = 0; p < N; p++) begin
        // BLKLOOPINIT: NBAs to an unpacked array inside a for loop
        // are unsupported once a parent pokes the array
        // hierarchically; these writes have no same-eval readers, so
        // blocking is equivalent
        dice_q[p] = $urandom_range(99);
        if (req_valid_i[p] && req_ready_o[p]) begin
          if (!pend_q[p]) begin
            // fresh request: beat 0 of a burst, or a whole single
            rq_q[p] = req_i[p];
            nb_q[p] = (req_i[p].beats < 4'd2) ? 1 : int'(req_i[p].beats);
            bc_q[p] = 0;
            if (req_i[p].we && req_i[p].beats >= 4'd2) begin
              // WRITE BURST: capture mode — beat 0 is on the bus now;
              // beats 1..N-1 stream in on later req_ready strobes and
              // each commits at addr+beat*8 (apmem's AXI auto-increment).
              wcap_q[p]   <= 1'b1;
              wcap_n_q[p] = 1;
              pend_q[p]   <= 1'b1;
              cnt_q[p]    = 0;   // response latency arms at capture end
              t_wr_beat(p, req_i[p].addr, req_i[p].wdata,
                        req_i[p].wstrb, req_i[p].dom);
            end else begin
              // read or single-beat write: unchanged response path
              wcap_q[p]   <= 1'b0;
              wcap_n_q[p] = 0;
              pend_q[p]   <= 1'b1;
              cnt_q[p]    = lat_min +
                             ((lat_max > lat_min)
                              ? $urandom_range(lat_max - lat_min) : 0);
            end
          end else if (wcap_q[p]) begin
            // mid-burst beat accept: commit at base + captured*8; the
            // requester's per-beat wdata/wstrb are on the bus now.
            automatic int unsigned bn = wcap_n_q[p];
            t_wr_beat(p, rq_q[p].addr + 64'(bn) * 64'd8,
                      req_i[p].wdata, req_i[p].wstrb, rq_q[p].dom);
            if (bn + 1 >= nb_q[p]) begin
              // last beat captured -> arm the single write response
              wcap_q[p]   <= 1'b0;
              wcap_n_q[p] = 0;
              cnt_q[p]    = lat_min +
                             ((lat_max > lat_min)
                              ? $urandom_range(lat_max - lat_min) : 0);
            end else
              wcap_n_q[p] = bn + 1;
          end
        end else if (pend_q[p] && !wcap_q[p]) begin
          if (cnt_q[p] <= 1) begin
            // response cycle: emit the next burst beat.  curt indexes the
            // 8-byte word (addr + curt*8); last flags the final beat.
            automatic int unsigned curt = bc_q[p];
            automatic logic [63:0]   a    = (rq_q[p].addr + 64'(curt) * 64'd8)
                                              & ~64'h7;
            rsp_valid_o[p] <= 1'b1;
            rsp_o[p].err   <= 1'b0;
            if (rq_q[p].we) begin
              // WRITE: exactly one response (the B beat).  Single-beat
              // writes commit here; burst beats already committed during
              // capture, so nb_q>1 skips the commit entirely.
              rsp_o[p].rdata <= '0;
              rsp_o[p].last  <= 1'b1;
              if (nb_q[p] == 1)
                t_wr_beat(p, a, rq_q[p].wdata, rq_q[p].wstrb, rq_q[p].dom);
              pend_q[p] <= 1'b0;
              bc_q[p]   = 0;
            end else begin
              automatic logic [63:0] d = '0;
              for (int b = 0; b < 8; b++) begin
                automatic int unsigned byt = int'(a) + b;
                if (rq_q[p].dom) begin
                  if (apix_oob(byt >> 2))
                    $display("MP_RD_OOB p=%0d byt=%h beatbase=%h", p, byt, a);
                  d[b*8 +: 8] = apm[apix(byt >> 2)][8*(byt[1:0]) +: 8];
                end else begin
                  if ((byt >> 2) >= GMW)
                    $fatal(1, "guest word %0d past dense model",
                           byt >> 2);
                  d[b*8 +: 8] = gmem[byt >> 2][8*(byt[1:0]) +: 8];
                end
              end
              rsp_o[p].rdata <= d;
              rsp_o[p].last  <= (curt == nb_q[p] - 1);
              if (curt == nb_q[p] - 1) begin
                pend_q[p] <= 1'b0;
                bc_q[p]   = 0;
              end else begin
                bc_q[p]   = curt + 1;
                cnt_q[p]  = 1;   // stay in response mode: next beat next cycle
              end
            end
          end else
            cnt_q[p] = cnt_q[p] - 1;
        end
      end
    end
  end
endmodule
