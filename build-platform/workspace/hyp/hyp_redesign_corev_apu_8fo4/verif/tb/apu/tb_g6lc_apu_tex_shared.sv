// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: MIT
//
// Directed bench for g6lc_apu_tex_shared — the Wave-28 cluster-shared
// texture unit: Clients shader cores arbitrate for ONE g6lc_apu_tex_unit
// through a transaction-locked round-robin arbiter.  This pins the
// contract g6lc_apu_shcluster relies on when TexUnitEn && EffTexUnits <
// ShaderCores (Perf 4c/2tu, Ultra 8c/4tu, Max 16c/8tu):
//   * reset -> every client port idle/quiet
//   * each client decodes bit-exact through the SHARED unit (BC1..BC7 vs
//     g6lc_apu_bc_dec + precomputed golden; RGBA8 vs the memory image)
//   * two clients firing CONCURRENT cold requests are serialized by the
//     lock-on-accept arbiter: both complete, each gets ONLY its own data
//     (no cross-talk), no deadlock
//   * a sibling client's inval_i coheres the shared cache (OR-ed)
//   * 128-bit line fills route to the owning client's fill port only
//   * Enable=0 tie-off: every client port stays 0
//
// The client tasks mirror the g6lc_apu_shwave tu_* protocol exactly:
// req_valid held until req_ready_o (W_TUQ), the quad response captured on
// rsp_valid_o (W_TUW), and each 128-bit line fill serviced through the
// owning client's fill_req_valid_o/fill_addr_o -> fill_rsp_valid_i/
// fill_rsp_data_i pair (W_TUF0/W_TUF1 -> fill_rsp).  fill_rdy_i is tied
// ready because the shwave holds tu_fready=(st_q==W_TUW) for the whole
// response wait.

`timescale 1ns/1ps

module tb_g6lc_apu_tex_shared;
  localparam int unsigned CLIENTS = 2;
  localparam int unsigned MEMW    = 4096;    // 4096 x 128-bit lines = 64 KiB
  localparam int unsigned WATCH   = 400000;  // cycle watchdog

  logic        clk = 0, rst_ni = 0;
  always #5 clk = ~clk;

  // ---- per-client request bundle, stored PACKED so each client's slice
  // connects straight to the DUT's packed port (X_v[c] == client c).  Using
  // packed vectors (not unpacked arrays) is required: Verilator 5.020 does not
  // propagate continuous-assign/port reads of unpacked-array elements.  Each
  // client task writes only its own slice X_v[c], so concurrent send_req
  // calls touch disjoint bits.
  logic [CLIENTS-1:0]                 rv_v;
  logic [CLIENTS-1:0][3:0]            lm_v;
  logic [CLIENTS-1:0]                 ib_v;
  logic [CLIENTS-1:0][3:0]            bf_v;
  logic [CLIENTS-1:0][4:0]            an_v;
  logic [CLIENTS-1:0][3:0][63:0]      ba_v;
  logic [CLIENTS-1:0][3:0][1:0]       tx_v, ty_v;
  logic [CLIENTS-1:0]                 iv_v;

  // ---- client fill-return bundle (TB fill service -> DUT fill_rsp_*_i) --
  logic [CLIENTS-1:0]                 fill_rsp_valid;
  logic [CLIENTS-1:0][127:0]          fill_rsp_data;
  // ---- DUT -> client response bundle -----------------------------------
  wire  [CLIENTS-1:0]                 req_ready, rsp_valid, rsp_f16;
  wire  [CLIENTS-1:0][3:0][3:0][15:0] rsp_rgba;
  wire  [CLIENTS-1:0]                 fill_req_valid;
  wire  [CLIENTS-1:0][63:0]           fill_addr;
  wire  [31:0]                        perf_hits, perf_misses;

  // 128-bit line memory (byte address [15:4] indexes a 16B line)
  logic [127:0] mem [0:MEMW-1];

  g6lc_apu_tex_shared #(
    .Enable(1'b1), .CacheSets(32), .MaxAniso(16), .Clients(CLIENTS)
  ) dut (
    .clk_i(clk), .rst_ni(rst_ni),
    .req_valid_i(rv_v), .lane_mask_i(lm_v), .is_bc_i(ib_v),
    .bc_fmt_i(bf_v), .aniso_taps_i(an_v), .blk_addr_i(ba_v),
    .tx_i(tx_v), .ty_i(ty_v), .inval_i(iv_v),
    .fill_rdy_i({CLIENTS{1'b1}}),
    .fill_rsp_valid_i(fill_rsp_valid), .fill_rsp_data_i(fill_rsp_data),
    .req_ready_o(req_ready), .rsp_valid_o(rsp_valid),
    .rsp_rgba_o(rsp_rgba), .rsp_is_fp16_o(rsp_f16),
    .fill_req_valid_o(fill_req_valid), .fill_addr_o(fill_addr),
    .perf_hits_o(perf_hits), .perf_misses_o(perf_misses)
  );

  // Enable=0 tie-off instance
  wire  [CLIENTS-1:0]                 o_req_ready, o_rsp_valid, o_rsp_f16;
  wire  [CLIENTS-1:0][3:0][3:0][15:0] o_rsp_rgba;
  wire  [CLIENTS-1:0]                 o_fill_req_valid;
  wire  [CLIENTS-1:0][63:0]           o_fill_addr;
  wire  [31:0]                        o_hits, o_misses;
  g6lc_apu_tex_shared #(
    .Enable(1'b0), .CacheSets(32), .MaxAniso(16), .Clients(CLIENTS)
  ) dut_off (
    .clk_i(clk), .rst_ni(rst_ni),
    .req_valid_i(rv_v), .lane_mask_i(lm_v), .is_bc_i(ib_v),
    .bc_fmt_i(bf_v), .aniso_taps_i(an_v), .blk_addr_i(ba_v),
    .tx_i(tx_v), .ty_i(ty_v), .inval_i(iv_v),
    .fill_rdy_i({CLIENTS{1'b1}}),
    .fill_rsp_valid_i(fill_rsp_valid), .fill_rsp_data_i(fill_rsp_data),
    .req_ready_o(o_req_ready), .rsp_valid_o(o_rsp_valid),
    .rsp_rgba_o(o_rsp_rgba), .rsp_is_fp16_o(o_rsp_f16),
    .fill_req_valid_o(o_fill_req_valid), .fill_addr_o(o_fill_addr),
    .perf_hits_o(o_hits), .perf_misses_o(o_misses)
  );

  // golden BC decoder reference (combinational) for cross-checks
  logic [3:0]       ref_fmt;
  logic [127:0]     ref_blk;
  logic [1:0]       ref_tx, ref_ty;
  logic [3:0][15:0] ref_rgba;
  logic             ref_fp16;
  g6lc_apu_bc_dec #(.Enable(1'b1)) ref_bc (
    .fmt_i(ref_fmt), .blk_i(ref_blk), .tx_i(ref_tx), .ty_i(ref_ty),
    .rgba_o(ref_rgba), .is_fp16_o(ref_fp16)
  );

  int errors = 0, checks = 0, cases = 0;

  // captured per-client response
  logic [3:0][3:0][15:0] cap_rgba [CLIENTS];
  logic                 cap_fp16 [CLIENTS];
  int                   cap_cyc  [CLIENTS];

  task automatic chk(input bit cond, input string msg);
    checks++;
    if (!cond) begin
      errors++;
      $display("FAIL %s", msg);
    end
  endtask

  function automatic logic [3:0][15:0] lane_px(
    input logic [15:0] r, input logic [15:0] g,
    input logic [15:0] b, input logic [15:0] a);
    return {a, b, g, r};
  endfunction
  function automatic logic [15:0] u8(input logic [7:0] v);
    return {8'h0, v};
  endfunction

  // ---- per-client fill service ------------------------------------------
  // fs_st[c]: 0 = watch fill_req, 1 = present the captured line next cycle.
  // fill_req_valid_o[c] is only ever high for the transaction owner, so a
  // sibling can never inject a fill; fill_addr_o is captured while the
  // unit sits in TX_FILL_REQ and the 128-bit line is returned while it
  // sits in TX_FILL_WAIT — exactly the shwave W_TUF0/W_TUF1 -> fill_rsp
  // timing (one bubble cycle of mem latency is fine).
  logic [CLIENTS-1:0]       fs_st;
  logic [63:0]              fs_addr [CLIENTS];
  always_ff @(posedge clk) begin
    if (!rst_ni) begin
      fs_st         <= '0;
      fill_rsp_valid <= '0;
      fill_rsp_data  <= '0;
      for (int c = 0; c < CLIENTS; c++) fs_addr[c] <= '0;
    end else begin
      for (int c = 0; c < CLIENTS; c++) begin
        if (fs_st[c] == 1'b0) begin
          fill_rsp_valid[c] <= 1'b0;
          fill_rsp_data [c] <= '0;
          if (fill_req_valid[c]) begin
            fs_addr[c] <= fill_addr[c];
            fs_st[c]   <= 1'b1;
          end
        end else begin
          fill_rsp_valid[c] <= 1'b1;
          fill_rsp_data [c] <= mem[int'(fs_addr[c][15:4]) & (MEMW-1)];
          fs_st[c] <= 1'b0;
        end
      end
    end
  end

  // ---- client request task: faithful shwave tu_* handshake --------------
  // Holds req_valid until req_ready_o[c] accepts (W_TUQ), drops it, then
  // waits for rsp_valid_o[c] (W_TUW) and captures rgba/fp16.  Concurrent
  // invocations on different c run truly in parallel (fork/join or
  // separate initials); each writes only its own *_v[c] slice / cap_*[c].
  task automatic send_req(
    input int                    c,
    input logic [3:0]            mask,
    input logic                  bc,
    input logic [3:0]            fmt,
    input logic [4:0]            taps,
    input logic [3:0][63:0]      a,
    input logic [3:0][1:0]       txv,
    input logic [3:0][1:0]       tyv,
    output int                   cyc
  );
    int t = 0;
    @(negedge clk);
    lm_v[c]=mask; ib_v[c]=bc; bf_v[c]=fmt; an_v[c]=taps;
    ba_v[c]=a; tx_v[c]=txv; ty_v[c]=tyv; rv_v[c]=1'b1;
    // W_TUQ: hold req_valid until the arbiter grants + unit is ready
    forever begin
      @(posedge clk); t++;
      if (req_ready[c]) begin
        @(negedge clk); rv_v[c]=1'b0;   // accept consumed; drop valid
        break;
      end
      if (t > WATCH) begin
        $display("FAIL c%0d req_ready timeout", c); errors++; cyc=0; return;
      end
    end
    // W_TUW: wait the quad response (fills are serviced by fs_st above)
    t = 0;
    forever begin
      @(negedge clk); t++;
      if (rsp_valid[c]) begin
        cap_rgba[c] = rsp_rgba[c];
        cap_fp16[c] = rsp_f16[c];
        cap_cyc[c]  = t;
        cyc         = t;
        break;
      end
      if (t > WATCH) begin
        $display("FAIL c%0d rsp_valid timeout", c); errors++; cap_cyc[c]=0; cyc=0; return;
      end
    end
    repeat (4) @(negedge clk);         // drain FSM-equivalent idle gap
  endtask

  // ======================================================================
  initial begin
    // deterministic memory image (overwritten per-case where needed)
    for (int i = 0; i < MEMW; i++)
      mem[i] = {i[31:0], i[31:0] ^ 32'hA5A5_5A5A, i[31:0], i[31:0] + 32'h1};
    for (int c = 0; c < CLIENTS; c++) begin
      rv_v[c]=0; lm_v[c]=0; ib_v[c]=0; bf_v[c]=0; an_v[c]=0;
      ba_v[c]='0; tx_v[c]='0; ty_v[c]='0; iv_v[c]=0;
      cap_rgba[c]='0; cap_fp16[c]=0; cap_cyc[c]=0;
    end
    repeat (4) @(negedge clk);
    rst_ni = 1;
    repeat (2) @(negedge clk);

    // ---- reset-state outputs quiet -------------------------------------
    // The arbiter grants at most ONE client at a time, so req_ready_o can
    // never have two bits set (that would be a multi-grant bug).  Idle with
    // no requests the RR default grants client0 -> req_ready == 2'b01.
    chk(req_ready inside {2'b00, 2'b01, 2'b10},
        "req_ready multi-grant after reset");
    chk(rsp_valid === '0 && fill_req_valid === '0 &&
        perf_hits === 32'h0 && perf_misses === 32'h0,
        "DUT outputs not quiet after reset");
    chk(o_req_ready === '0 && o_rsp_valid === '0 && o_fill_req_valid === '0 &&
        o_rsp_rgba === '0 && o_rsp_f16 === '0 &&
        o_fill_addr === '0 && o_hits === 32'h0 && o_misses === 32'h0,
        "Enable=0 client ports not tied off");
    cases++;

    // ================= CASE 1: per-client BC decode (sequential) =========
    // client0 runs all 11 BC codecs lane0-only; client1 re-runs a subset
    // at DIFFERENT addresses -> proves each client decodes bit-exact
    // through the one shared unit and cache tags do not alias.
    begin : c1
      localparam logic [127:0] BLK [0:10] = '{
        {32'h00000000,32'h00000000,32'h9E370000,32'h001FF800},
        {32'h00000000,32'h00000001,32'h3C6E0000,32'h001FF800},
        {32'h00000000,32'h001FF800,32'hDAA66D2C,32'h7DDF743F},
        {32'h00000000,32'h001FF800,32'h78DDE6E5,32'hFD29F054},
        {32'h00000000,32'h00000003,32'h1715609F,32'h7C7400E0},
        {32'h00000000,32'h00000003,32'hB54CDA58,32'hFBBE00E0},
        {32'h00000000,32'h000000C0,32'h53845412,32'h7B0900E0},
        {32'h00000000,32'h000000C0,32'hF1BBCDCB,32'hFA5300E0},
        {32'h00000000,32'h00000005,32'h8FF34785,32'h799E5CBD},
        {32'h00000000,32'h00000006,32'h2E2AC13E,32'hF8E8D8D2},
        {32'h00000000,32'h00000006,32'hCC623AF8,32'h783354E7}
      };
      localparam logic [3:0][15:0] EXP [0:10] = '{
        64'h00FF00FF00000000, 64'h00FF00A900000055, 64'h00220000000000FF,
        64'h00B20000000000FF, 64'h00FF000000000080, 64'h00FF0000000000ED,
        64'h00FF000000C000C0, 64'h00FF000000C00000,
        64'h3C0054D3645359CA, 64'h3C00A01770BDCC2B, 64'h00CC003A00780054
      };
      localparam bit FP16 [0:10] = '{0,0,0,0,0,0,0,0,1,1,0};
      int ln, m0, h0;
      // lane0 only; in-block texel tx=1,ty=2 -> p=(2<<2)|1=9
      tx_v[0] = {2'd0,2'd0,2'd0,2'd1}; ty_v[0] = {2'd0,2'd0,2'd0,2'd2};
      tx_v[1] = {2'd0,2'd0,2'd0,2'd1}; ty_v[1] = {2'd0,2'd0,2'd0,2'd2};
      m0 = perf_misses; h0 = perf_hits;
      // client0: all 11 codecs at base 0x2000
      for (int codec = 0; codec < 11; codec++) begin
        logic [63:0] addr = 64'h2000 + codec * 64'h0200;
        mem[int'(addr[15:4])] = BLK[codec];
        iv_v[0] = 1'b1; @(negedge clk); iv_v[0] = 1'b0;   // cold cache per codec
        send_req(0, 4'b0001, 1'b1, codec[3:0], 5'd1,
                 {64'h0,64'h0,64'h0,addr}, tx_v[0], ty_v[0], ln);
        chk(ln < 200, "c1 c0 codec too slow (livelock?)");
        chk(cap_rgba[0][0] === EXP[codec], "c1 c0 BC decode mismatch");
        // cross-check vs golden bc_dec
        ref_fmt = codec[3:0]; ref_blk = BLK[codec];
        ref_tx = 2'd1; ref_ty = 2'd2; #1;
        chk(cap_rgba[0][0] === ref_rgba, "c1 c0 BC vs bc_dec golden");
        chk(cap_fp16[0] === FP16[codec] && cap_fp16[0] === ref_fp16,
            "c1 c0 fp16 flag wrong");
      end
      // client1: codecs {10,4,8} at base 0x8000 (distinct tags/data)
      for (int k = 0; k < 3; k++) begin
        int codec = (k==0) ? 10 : (k==1) ? 4 : 8;
        logic [63:0] addr = 64'h8000 + codec * 64'h0200;
        mem[int'(addr[15:4])] = BLK[codec];
        iv_v[0] = 1'b1; @(negedge clk); iv_v[0] = 1'b0;
        send_req(1, 4'b0001, 1'b1, codec[3:0], 5'd1,
                 {64'h0,64'h0,64'h0,addr}, tx_v[1], ty_v[1], ln);
        chk(ln < 200, "c1 c1 codec too slow");
        chk(cap_rgba[1][0] === EXP[codec], "c1 c1 BC decode mismatch");
        ref_fmt = codec[3:0]; ref_blk = BLK[codec];
        ref_tx = 2'd1; ref_ty = 2'd2; #1;
        chk(cap_rgba[1][0] === ref_rgba, "c1 c1 BC vs bc_dec golden");
      end
      chk(perf_misses - m0 >= 11+3, "c1 expected cold misses");
      cases++;
      $display("CASE1 done cyc-ish misses=%0d hits=%0d", perf_misses-m0, perf_hits-h0);
    end

    // ============ CASE 2: CONCURRENT cold requests, no cross-talk ========
    // Both clients fire DIFFERENT cold BC requests on the same edge.  The
    // arbiter must serialize them (lock-on-accept), route each fill to the
    // owner, and return each quad to the right client — bit-exact.
    begin : c2
      int c0c, c1c;
      // distinct addrs + distinct codecs -> distinct expected outputs
      mem[int'(64'hA000 >> 4)] = {32'h00000000,32'h00000006,32'hCC623AF8,32'h783354E7}; // BC7
      mem[int'(64'hB000 >> 4)] = {32'h00000000,32'h00000000,32'h9E370000,32'h001FF800}; // BC1_RGB
      tx_v[0] = {2'd0,2'd0,2'd0,2'd1}; ty_v[0] = {2'd0,2'd0,2'd0,2'd2};
      tx_v[1] = {2'd0,2'd0,2'd0,2'd1}; ty_v[1] = {2'd0,2'd0,2'd0,2'd2};
      iv_v[0] = 1'b1; @(negedge clk); iv_v[0] = 1'b0;   // cold both
      fork
        send_req(0, 4'b0001, 1'b1, 4'd10, 5'd1,
                 {64'h0,64'h0,64'h0,64'hA000}, tx_v[0], ty_v[0], c0c);
        send_req(1, 4'b0001, 1'b1, 4'd0,  5'd1,
                 {64'h0,64'h0,64'h0,64'hB000}, tx_v[1], ty_v[1], c1c);
      join
      c0c = cap_cyc[0]; c1c = cap_cyc[1];
      chk(c0c > 0 && c1c > 0, "c2 concurrent request(s) timed out (deadlock)");
      // client0 -> BC7 EXP[10], client1 -> BC1_RGB EXP[0]; swapped = cross-talk
      chk(cap_rgba[0][0] === 64'h00CC003A00780054, "c2 c0 got wrong/crossed data");
      chk(cap_rgba[1][0] === 64'h00FF00FF00000000, "c2 c1 got wrong/crossed data");
      chk(cap_fp16[0] === 1'b0 && cap_fp16[1] === 1'b0, "c2 fp16 flags wrong");
      // non-owner must never see the other's response: after join both idle
      @(negedge clk);
      chk(rsp_valid === '0, "c2 stray rsp_valid after join");
      cases++;
      $display("CASE2 concurrent done c0=%0d c1=%0d", c0c, c1c);
    end

    // ============ CASE 3: quad (4-tap) RGBA8 decode, all 4 lanes =========
    // mask=1111: one request covers 4 gather taps; each lane reads a
    // different word of the 128-bit line -> verifies all four decoded
    // lanes are routed back intact (the "4-tap" datapath).
    begin : c3
      int c3c;
      mem[0] = {32'hC0D0E0F0, 32'h04030201, 32'hDDCCBBAA, 32'h44332211};
      iv_v[0] = 1'b1; @(negedge clk); iv_v[0] = 1'b0;
      // all lanes blk_addr=0; lane l -> word tx[l]
      tx_v[0] = {2'd3, 2'd2, 2'd1, 2'd0}; ty_v[0] = '0;
      tx_v[1] = '0; ty_v[1] = '0;
      send_req(0, 4'b1111, 1'b0, 4'd0, 5'd1,
               {64'h0,64'h0,64'h0,64'h0}, tx_v[0], ty_v[0], c3c);
      chk(c3c < 200, "c3 quad too slow");
      chk(cap_rgba[0][0] === lane_px(u8(8'h11),u8(8'h22),u8(8'h33),u8(8'h44)), "c3 l0");
      chk(cap_rgba[0][1] === lane_px(u8(8'hAA),u8(8'hBB),u8(8'hCC),u8(8'hDD)), "c3 l1");
      chk(cap_rgba[0][2] === lane_px(u8(8'h01),u8(8'h02),u8(8'h03),u8(8'h04)), "c3 l2");
      chk(cap_rgba[0][3] === lane_px(u8(8'hF0),u8(8'hE0),u8(8'hD0),u8(8'hC0)), "c3 l3");
      chk(cap_fp16[0] === 1'b0, "c3 fp16 flag set on UNORM8");
      cases++;
      $display("CASE3 quad done cyc=%0d", c3c);
    end

    // ============ CASE 4: coherence — sibling inval OR ===================
    // client0 warms addr 0x0800; memory is mutated; client1's OWN inval_i
    // (the sibling, NOT client0) must still invalidate the shared cache so
    // client0's next fetch re-reads the NEW contents.
    begin : c4
      int c4a, c4b, mB;
      mem[int'(64'h0800 >> 4)] = {32'h0,32'h0,32'h0,32'h44332211}; // V1
      tx_v[0] = '0; ty_v[0] = '0; tx_v[1] = '0; ty_v[1] = '0;
      send_req(0, 4'b0001, 1'b0, 4'd0, 5'd1,
               {64'h0800,64'h0800,64'h0800,64'h0800}, tx_v[0], ty_v[0], c4a);
      chk(cap_rgba[0][0] === lane_px(u8(8'h11),u8(8'h22),u8(8'h33),u8(8'h44)),
          "c4 warm V1 mismatch");
      // mutate + invalidate via the SIBLING client1's inval line
      mem[int'(64'h0800 >> 4)] = {32'h0,32'h0,32'h0,32'hDEADBEEF}; // V2
      iv_v[1] = 1'b1; @(negedge clk); iv_v[1] = 1'b0;
      mB = perf_misses;
      send_req(0, 4'b0001, 1'b0, 4'd0, 5'd1,
               {64'h0800,64'h0800,64'h0800,64'h0800}, tx_v[0], ty_v[0], c4b);
      chk(perf_misses - mB == 1, "c4 sibling-inval did not force a miss");
      chk(cap_rgba[0][0] === lane_px(u8(8'hEF),u8(8'hBE),u8(8'hAD),u8(8'hDE)),
          "c4 post-sibling-inval data stale (OR coherence broken)");
      cases++;
      $display("CASE4 coherence done");
    end

    // ============ CASE 5: Enable=0 under live request ====================
    begin : c5
      @(negedge clk);
      lm_v[0]=4'b1111; ib_v[0]=0; bf_v[0]=0; an_v[0]=5'd4;
      ba_v[0]='0; tx_v[0]='0; ty_v[0]='0; rv_v[0]=1'b1;
      repeat (8) @(negedge clk);
      rv_v[0]=1'b0;
      repeat (8) @(negedge clk);
      chk(o_req_ready === '0 && o_rsp_valid === '0 &&
          o_fill_req_valid === '0 && o_rsp_rgba === '0 &&
          o_rsp_f16 === '0 && o_fill_addr === '0 &&
          o_hits === 32'h0 && o_misses === 32'h0,
          "c5 Enable=0 outputs not tied off under request");
      cases++;
    end

    if (errors == 0)
      $display("PASS tb_g6lc_apu_tex_shared cases=%0d checks=%0d", cases, checks);
    else
      $display("FAIL tb_g6lc_apu_tex_shared cases=%0d checks=%0d errors=%0d",
               cases, checks, errors);
    $finish;
  end

  // watchdog
  initial begin
    #400_000_000;
    $display("FAIL tb_g6lc_apu_tex_shared watchdog");
    $finish;
  end
endmodule
