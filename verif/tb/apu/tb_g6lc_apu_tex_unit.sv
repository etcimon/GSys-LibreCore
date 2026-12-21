// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: MIT
//
// Directed bench for g6lc_apu_tex_unit — quad-parallel anisotropic sampler
// + decode-on-miss BC1..BC7 cache (NR6 / FP9).  A 128-bit-line memory model
// answers fill_req; the bench pins the contract the shwave texture path
// relies on:
//   * reset -> idle, all outputs quiet
//   * uncompressed RGBA8 cold miss fills once then warm quad is all-hit
//   * all 11 BC1..BC7 codecs decode bit-exact vs g6lc_apu_bc_dec + constants
//   * adversarial 4-lane same-set 2-way thrash completes (no livelock!)
//   * inval_i coherence: mutated memory is re-fetched after invalidation
//   * anisotropic tap stepping honours taps and clamps to MaxAniso
//   * Enable=0 tie-off: every output stays 0

`timescale 1ns/1ps

module tb_g6lc_apu_tex_unit;
  localparam int unsigned CSETS = 32;
  localparam int unsigned MEMW  = 4096;   // 4096 x 128-bit lines = 64 KiB

  logic        clk = 0, rst_ni = 0;
  logic        inval = 0;
  logic        req_valid = 0, req_ready;
  logic [3:0]  lane_mask = 0;
  logic        is_bc = 0;
  logic [3:0]  bc_fmt = 0;
  logic [4:0]  aniso_taps = 0;
  logic [3:0][63:0] blk_addr = '0;
  logic [3:0][1:0]  tx = '0, ty = '0;
  logic        rsp_valid, rsp_fp16;
  logic [3:0][3:0][15:0] rsp_rgba;
  logic        fill_req_valid, fill_ready = 1;
  logic [63:0] fill_addr;
  logic        fill_rsp_valid;
  logic [127:0] fill_rsp_data;
  logic [31:0] perf_hits, perf_misses;

  // 128-bit line memory (byte address [15:4] indexes a 16B line)
  logic [127:0] mem [0:MEMW-1];

  int errors = 0, checks = 0, cases = 0;
  logic [3:0][3:0][15:0] cap_rgba;
  logic cap_fp16;
  int   cap_cyc;

  g6lc_apu_tex_unit #(.Enable(1'b1), .CacheSets(CSETS), .MaxAniso(16)) dut (
    .clk_i(clk), .rst_ni(rst_ni), .inval_i(inval),
    .req_valid_i(req_valid), .req_ready_o(req_ready),
    .lane_mask_i(lane_mask), .is_bc_i(is_bc), .bc_fmt_i(bc_fmt),
    .aniso_taps_i(aniso_taps), .blk_addr_i(blk_addr),
    .tx_i(tx), .ty_i(ty),
    .rsp_valid_o(rsp_valid), .rsp_rgba_o(rsp_rgba),
    .rsp_is_fp16_o(rsp_fp16),
    .fill_req_valid_o(fill_req_valid), .fill_req_ready_i(fill_ready),
    .fill_addr_o(fill_addr),
    .fill_rsp_valid_i(fill_rsp_valid), .fill_rsp_data_i(fill_rsp_data),
    .perf_hits_o(perf_hits), .perf_misses_o(perf_misses)
  );

  // Enable=0 tie-off instance (case 6)
  logic        o_req_ready, o_rsp_valid, o_rsp_fp16, o_fill_valid;
  logic [63:0] o_fill_addr;
  logic [3:0][3:0][15:0] o_rsp_rgba;
  logic [31:0] o_hits, o_misses;
  g6lc_apu_tex_unit #(.Enable(1'b0), .CacheSets(CSETS), .MaxAniso(16)) dut_off (
    .clk_i(clk), .rst_ni(rst_ni), .inval_i(1'b0),
    .req_valid_i(req_valid), .req_ready_o(o_req_ready),
    .lane_mask_i(lane_mask), .is_bc_i(is_bc), .bc_fmt_i(bc_fmt),
    .aniso_taps_i(aniso_taps), .blk_addr_i(blk_addr),
    .tx_i(tx), .ty_i(ty),
    .rsp_valid_o(o_rsp_valid), .rsp_rgba_o(o_rsp_rgba),
    .rsp_is_fp16_o(o_rsp_fp16),
    .fill_req_valid_o(o_fill_valid), .fill_req_ready_i(1'b0),
    .fill_addr_o(o_fill_addr),
    .fill_rsp_valid_i(1'b0), .fill_rsp_data_i('0),
    .perf_hits_o(o_hits), .perf_misses_o(o_misses)
  );

  // golden BC decoder reference (combinational) for the case-2 cross-check
  logic [3:0]       ref_fmt;
  logic [127:0]     ref_blk;
  logic [1:0]       ref_tx, ref_ty;
  logic [3:0][15:0] ref_rgba;
  logic             ref_fp16;
  g6lc_apu_bc_dec #(.Enable(1'b1)) ref_bc (
    .fmt_i(ref_fmt), .blk_i(ref_blk), .tx_i(ref_tx), .ty_i(ref_ty),
    .rgba_o(ref_rgba), .is_fp16_o(ref_fp16)
  );

  always #5 clk = ~clk;

  // ---- fill responder: registered 1-cycle line read -----------------------
  always_ff @(posedge clk) begin
    if (!rst_ni) begin
      fill_rsp_valid <= 1'b0;
      fill_rsp_data  <= '0;
    end else if (fill_req_valid && fill_ready) begin
      fill_rsp_data  <= mem[int'(fill_addr[15:4]) & (MEMW-1)];
      fill_rsp_valid <= 1'b1;
    end else begin
      fill_rsp_valid <= 1'b0;
    end
  end

  task automatic chk(input bit cond, input string msg);
    checks++;
    if (!cond) begin
      errors++;
      $display("FAIL %s", msg);
    end
  endtask

  // pack RGBA channels into one lane's [3:0][15:0] (idx0=R,1=G,2=B,3=A)
  function automatic logic [3:0][15:0] lane_px(
    input logic [15:0] r, input logic [15:0] g,
    input logic [15:0] b, input logic [15:0] a);
    return {a, b, g, r};
  endfunction
  function automatic logic [15:0] u8(input logic [7:0] v);
    return {8'h0, v};
  endfunction

  // Drive one quad request, wait for rsp_valid, return latency in cycles.
  // Snapshots rsp_rgba/rsp_is_fp16 into cap_rgba/cap_fp16.
  task automatic send_req(
    input  logic [3:0]        mask,
    input  logic              bc,
    input  logic [3:0]        fmt,
    input  logic [4:0]        taps,
    input  logic [3:0][63:0]  a,
    input  logic [3:0][1:0]   txv,
    input  logic [3:0][1:0]   tyv,
    output int                cyc
  );
    int t = 0, c = 0;
    // wait for the sampler to be idle (previous quad fully retired)
    forever begin
      @(negedge clk);
      if (req_ready) break;
      t++;
      if (t > 5000) begin
        $display("FAIL send_req: idle timeout"); errors++; cyc = 0; return;
      end
    end
    lane_mask = mask; is_bc = bc; bc_fmt = fmt; aniso_taps = taps;
    blk_addr = a; tx = txv; ty = tyv; req_valid = 1;
    @(posedge clk);              // accept edge: req_acc (FSM was IDLE)
    @(negedge clk);               // hold req_valid through the edge, then
    req_valid = 0;                // deassert mid-cycle (no same-edge race)
    // wait for the registered response (stable mid-cycle at negedge)
    forever begin
      @(negedge clk); c++;
      if (rsp_valid) begin
        cap_rgba  = rsp_rgba;
        cap_fp16  = rsp_fp16;
        cyc       = c;
        break;
      end
      if (c > 6000) begin
        $display("FAIL send_req: rsp timeout mask=%b bc=%b fmt=%0d",
                 mask, bc, fmt); errors++; cyc = c; return;
      end
    end
    repeat (4) @(negedge clk);   // drain FSM back to TX_IDLE
  endtask

  task automatic check_lane(input int ln, input logic [3:0][15:0] exp,
                            input string tag);
    checks++;
    if (cap_rgba[ln] !== exp) begin
      errors++;
      $display("FAIL %s lane%0d got=%p exp=%p", tag, ln, cap_rgba[ln], exp);
    end
  endtask

  // ---- case-2 golden vectors (tools/shader/bc_dec.py @ tx=1,ty=2 -> p=9) --
  localparam logic [127:0] BLK [0:10] = '{
    {32'h00000000,32'h00000000,32'h9E370000,32'h001FF800}, // 0 BC1_RGB
    {32'h00000000,32'h00000001,32'h3C6E0000,32'h001FF800}, // 1 BC1_RGBA
    {32'h00000000,32'h001FF800,32'hDAA66D2C,32'h7DDF743F}, // 2 BC2
    {32'h00000000,32'h001FF800,32'h78DDE6E5,32'hFD29F054}, // 3 BC3
    {32'h00000000,32'h00000003,32'h1715609F,32'h7C7400E0}, // 4 BC4_UNORM
    {32'h00000000,32'h00000003,32'hB54CDA58,32'hFBBE00E0}, // 5 BC4_SNORM
    {32'h00000000,32'h000000C0,32'h53845412,32'h7B0900E0}, // 6 BC5_UNORM
    {32'h00000000,32'h000000C0,32'hF1BBCDCB,32'hFA5300E0}, // 7 BC5_SNORM
    {32'h00000000,32'h00000005,32'h8FF34785,32'h799E5CBD}, // 8 BC6H_U
    {32'h00000000,32'h00000006,32'h2E2AC13E,32'hF8E8D8D2}, // 9 BC6H_S
    {32'h00000000,32'h00000006,32'hCC623AF8,32'h783354E7}  // 10 BC7
  };
  // expected lane0 [3:0][15:0] packed {A,B,G,R};  BC6H gives raw fp16.
  localparam logic [3:0][15:0] EXP [0:10] = '{
    64'h00FF00FF00000000, // 0  r=0000 g=0000 b=00FF a=00FF
    64'h00FF00AA00000055, // 1  r=0055 g=0000 b=00AA a=00FF
    64'h00220000000000FF, // 2  r=00FF g=0000 b=0000 a=0022
    64'h00B20000000000FF, // 3  r=00FF g=0000 b=0000 a=00B2
    64'h00FF000000000080, // 4  r=0080 g=0000 b=0000 a=00FF
    64'h00FF0000000000ED, // 5  r=00ED g=0000 b=0000 a=00FF
    64'h00FF000000C000C0, // 6  r=00C0 g=00C0 b=0000 a=00FF
    64'h00FF000000C00000, // 7  r=0000 g=00C0 b=0000 a=00FF
    64'h3C00578067805CA0, // 8  fp16 r=5CA0 g=6780 b=5780 a=3C00
    64'h3C00EF803A20D8C0, // 9  fp16 r=D8C0 g=3A20 b=EF80 a=3C00
    64'h00EF00360071004F  // 10 r=004F g=0071 b=0036 a=00EF
  };
  localparam bit FP16 [0:10] = '{0,0,0,0,0,0,0,0,1,1,0};

  // ======================================================================
  initial begin
    // deterministic memory image (overwritten per-case where needed)
    for (int i = 0; i < MEMW; i++)
      mem[i] = {i[31:0], i[31:0] ^ 32'hA5A5_5A5A, i[31:0], i[31:0] + 32'h1};
    repeat (4) @(negedge clk);
    rst_ni = 1;
    repeat (2) @(negedge clk);

    // ---- reset-state outputs quiet -------------------------------------
    chk(req_ready === 1'b1, "sampler not idle-ready after reset");
    chk(rsp_valid === 1'b0 && fill_req_valid === 1'b0 &&
        perf_hits === 32'h0 && perf_misses === 32'h0,
        "outputs not quiet after reset");
    chk(o_req_ready === 1'b0 && o_rsp_valid === 1'b0 && o_fill_valid === 1'b0 &&
        o_hits === 32'h0 && o_misses === 32'h0,
        "Enable=0 outputs not tied off");
    cases++;

    // ================= CASE 1: RGBA8 cold miss -> warm hit =================
    begin : c1
      int c1c, c2c, m0, h0;
      mem[0] = {32'hC0D0E0F0, 32'h04030201, 32'hDDCCBBAA, 32'h44332211};
      // all lanes -> addr 0x0000; lane l -> word l via tx=l
      tx = {2'd3, 2'd2, 2'd1, 2'd0};              // tx[0]=0..tx[3]=3
      ty = '0;
      lane_mask = 4'b1111; is_bc = 1'b0; bc_fmt = 0; aniso_taps = 1;
      m0 = perf_misses; h0 = perf_hits;
      send_req(4'b1111, 1'b0, 4'd0, 5'd1, '0, tx, ty, c1c);
      chk(c1c < 40, "case1 cold request too slow (livelock?)");
      check_lane(0, lane_px(u8(8'h11),u8(8'h22),u8(8'h33),u8(8'h44)), "case1 t0");
      check_lane(1, lane_px(u8(8'hAA),u8(8'hBB),u8(8'hCC),u8(8'hDD)), "case1 t1");
      check_lane(2, lane_px(u8(8'h01),u8(8'h02),u8(8'h03),u8(8'h04)), "case1 t2");
      check_lane(3, lane_px(u8(8'hF0),u8(8'hE0),u8(8'hD0),u8(8'hC0)), "case1 t3");
      chk(cap_fp16 === 1'b0, "case1 fp16 flag set on UNORM8");
      chk(perf_misses - m0 == 1, "case1 cold quad did not miss exactly once");
      // identical quad again -> fully warm, 0 new misses, +hits
      send_req(4'b1111, 1'b0, 4'd0, 5'd1, '0, tx, ty, c2c);
      chk(perf_misses - m0 == 1, "case1 warm quad caused a new miss");
      chk(perf_hits - h0 >= 2, "case1 perf_hits did not increment on hits");
      cases++;
    end

    // ================= CASE 2: all 11 BC codecs ===========================
    begin : c2
      logic [63:0] addr;
      int ln;
      // lane0 only; in-block texel tx=1,ty=2 -> p=(2<<2)|1=9
      tx = {2'd0,2'd0,2'd0,2'd1};                  // tx[0]=1
      ty = {2'd0,2'd0,2'd0,2'd2};                  // ty[0]=2
      for (int codec = 0; codec < 11; codec++) begin
        addr = 64'h2000 + codec * 64'h0200;        // unique tag per codec
        mem[int'(addr[15:4])] = BLK[codec];
        ref_fmt = codec[3:0]; ref_blk = BLK[codec];
        ref_tx = 2'd1; ref_ty = 2'd2;
        inval = 1; @(negedge clk); inval = 0;     // cold cache per codec
        send_req(4'b0001, 1'b1, codec[3:0], 5'd1,
                 {64'h0,64'h0,64'h0,addr}, tx, ty, ln);
        chk(ln < 60, "case2 codec too slow");
        check_lane(0, EXP[codec], "case2 codec");
        chk(cap_rgba[0] === ref_rgba, "case2 codec vs bc_dec golden");
        chk(cap_fp16 === ref_fp16 && cap_fp16 === FP16[codec],
            "case2 fp16 flag wrong");
        $display("CASE2 codec=%0d cycles=%0d", codec, ln);
      end
      cases++;
    end

    // ============ CASE 3: 4-lane same-set thrash (livelock regression) =====
    begin : c3
      int c3c;
      // 4 distinct lines all mapping to set 0 (stride 0x200 = 32 sets*16B)
      mem[int'(64'h0000 >> 4)] = {32'h11111111,32'h22222222,32'h33333333,32'h44332211};
      mem[int'(64'h0200 >> 4)] = {32'h55555555,32'h66666666,32'h77777777,32'h8899AABB};
      mem[int'(64'h0400 >> 4)] = {32'h0F0F0F0F,32'h1E1E1E1E,32'h2D2D2D2D,32'h11223344};
      mem[int'(64'h0600 >> 4)] = {32'h99AABBCC,32'hDDEEFF00,32'h12345678,32'hA1B2C3D4};
      tx = '0; ty = '0;                     // every lane reads word0
      inval = 1; @(negedge clk); inval = 0; // cold cache -> real contention
      send_req(4'b1111, 1'b0, 4'd0, 5'd1,
               {64'h0600, 64'h0400, 64'h0200, 64'h0000}, tx, ty, c3c);
      chk(c3c < 40, "case3 same-set quad livelocked (>=40 cycles)");
      // word0 of each line -> R=px[7:0],G=[15:8],B=[23:16],A=[31:24]
      check_lane(0, lane_px(u8(8'h11),u8(8'h22),u8(8'h33),u8(8'h44)), "case3 l0");
      check_lane(1, lane_px(u8(8'hBB),u8(8'hAA),u8(8'h99),u8(8'h88)), "case3 l1");
      check_lane(2, lane_px(u8(8'h44),u8(8'h33),u8(8'h22),u8(8'h11)), "case3 l2");
      check_lane(3, lane_px(u8(8'hD4),u8(8'hC3),u8(8'hB2),u8(8'hA1)), "case3 l3");
      $display("CASE3 same-set cycles=%0d (thrash-fixed)", c3c);
      cases++;
    end

    // ================= CASE 4: inval_i coherence ==========================
    begin : c4
      int c4a, c4b, mB;
      mem[int'(64'h0800 >> 4)] = {32'h0,32'h0,32'h0,32'h44332211}; // V1
      tx = '0; ty = '0;
      send_req(4'b0001, 1'b0, 4'd0, 5'd1,
               {64'h0800,64'h0800,64'h0800,64'h0800}, tx, ty, c4a);   // cold -> V1
      check_lane(0, lane_px(u8(8'h11),u8(8'h22),u8(8'h33),u8(8'h44)), "case4 v1");
      // mutate memory then invalidate -> must re-fetch NEW contents
      mem[int'(64'h0800 >> 4)] = {32'h0,32'h0,32'h0,32'hDEADBEEF}; // V2
      inval = 1; @(negedge clk); inval = 0;
      mB = perf_misses;
      send_req(4'b0001, 1'b0, 4'd0, 5'd1,
               {64'h0800,64'h0800,64'h0800,64'h0800}, tx, ty, c4b);   // -> V2
      chk(perf_misses - mB == 1, "case4 post-inval request did not miss");
      check_lane(0, lane_px(u8(8'hEF),u8(8'hBE),u8(8'hAD),u8(8'hDE)), "case4 v2");
      cases++;
    end

    // ============ CASE 5: anisotropic tap stepping =========================
    begin : c5
      int c5c, hit_cyc;
      mem[int'(64'h1000 >> 4)] = {32'h0,32'h0,32'h0,32'h10203040};
      tx = '0; ty = '0;
      // warm the line once (taps=1) so subsequent taps are pure hits
      send_req(4'b0001, 1'b0, 4'd0, 5'd1,
               {64'h1000,64'h1000,64'h1000,64'h1000}, tx, ty, c5c);
      // taps=4 -> 4 hit cycles (probe st_q==TX_CHECK && all_hit)
      hit_cyc = 0;
      fork
        begin send_req(4'b0001, 1'b0, 4'd0, 5'd4,
                       {64'h1000,64'h1000,64'h1000,64'h1000}, tx, ty, c5c); end
        begin
          @(negedge clk);
          while (!rsp_valid) begin
            @(negedge clk);
            if (dut.gen_on.st_q == 2'd1 && dut.gen_on.all_hit) hit_cyc++;
          end
        end
      join
      chk(hit_cyc == 4, "case5 aniso taps=4 hit-cycle count wrong");
      // taps=16 -> 16 hit cycles
      hit_cyc = 0;
      fork
        begin send_req(4'b0001, 1'b0, 4'd0, 5'd16,
                       {64'h1000,64'h1000,64'h1000,64'h1000}, tx, ty, c5c); end
        begin
          @(negedge clk);
          while (!rsp_valid) begin
            @(negedge clk);
            if (dut.gen_on.st_q == 2'd1 && dut.gen_on.all_hit) hit_cyc++;
          end
        end
      join
      chk(hit_cyc == 16, "case5 aniso taps=16 hit-cycle count wrong");
      // taps=31 -> clamps to MaxAniso=16 -> still 16 hit cycles
      hit_cyc = 0;
      fork
        begin send_req(4'b0001, 1'b0, 4'd0, 5'd31,
                       {64'h1000,64'h1000,64'h1000,64'h1000}, tx, ty, c5c); end
        begin
          @(negedge clk);
          while (!rsp_valid) begin
            @(negedge clk);
            if (dut.gen_on.st_q == 2'd1 && dut.gen_on.all_hit) hit_cyc++;
          end
        end
      join
      chk(hit_cyc == 16, "case5 aniso taps=31 did not clamp to 16");
      chk(cap_fp16 === 1'b0, "case5 fp16 flag set on UNORM8");
      cases++;
    end

    // ================= CASE 6: Enable=0 tie-off ============================
    begin : c6
      @(negedge clk);
      lane_mask = 4'b1111; is_bc = 1'b0; bc_fmt = 0; aniso_taps = 5'd4;
      blk_addr = '0; tx = '0; ty = '0;
      req_valid = 1;
      repeat (8) @(negedge clk);
      req_valid = 0;
      repeat (8) @(negedge clk);
      chk(o_req_ready === 1'b0 && o_rsp_valid === 1'b0 &&
          o_fill_valid === 1'b0 && o_fill_addr === 64'h0 &&
          o_rsp_rgba === '0 && o_rsp_fp16 === 1'b0 &&
          o_hits === 32'h0 && o_misses === 32'h0,
          "Enable=0 instance outputs not tied off under request");
      cases++;
    end

    if (errors == 0)
      $display("PASS tb_g6lc_apu_tex_unit cases=%0d checks=%0d", cases, checks);
    else
      $display("FAIL tb_g6lc_apu_tex_unit cases=%0d checks=%0d errors=%0d",
               cases, checks, errors);
    $finish;
  end

  // watchdog
  initial begin
    #20_000_000;
    $display("FAIL tb_g6lc_apu_tex_unit watchdog");
    $finish;
  end
endmodule
