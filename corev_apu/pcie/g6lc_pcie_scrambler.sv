// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// PCIe scrambler leaf covering both coding generations. Gen1/2 (8b/10b
// links) use the additive LFSR G(X) = X^16 + X^5 + X^4 + X^3 + 1 advanced
// per scrambled byte; ordered-set rules (SKP not scrambled, COM resets)
// are composition-level decisions, the leaf exposes apply/bypass/advance.
// Gen3/4 (128b/130b links) use the x^23 + x^21 + x^16 + x^8 + x^5 + x^2 + 1
// scrambler shared with USB 3.1; sync-header bits are unscrambled and do
// not advance state (handled by the bypass input). Fidelity note: exact
// per-lane seed values and the additive-vs-self-synchronizing distinction
// per generation are documented at composition level; this leaf implements
// the LFSR recurrence step functions and byte application.

module g6lc_pcie_scrambler (
    input  logic        clk_i,
    input  logic        rst_ni,
    input  logic        test_en_i,
    input  logic        gen12_i,     // 1 = Gen1/2 LFSR16, 0 = Gen3/4 LFSR23
    input  logic        init_i,
    input  logic        advance_i,
    input  logic [7:0]  data_i,
    input  logic        bypass_i,    // pass through without advancing
    output logic [7:0]  data_o
);

  logic [15:0] lfsr16_q;
  logic [22:0] lfsr23_q;

  // 8-bit parallel step of the x^16+x^5+x^4+x^3+1 LFSR (serial reference:
  // output bit is the MSB, shift left, feedback XOR taps at bits 5,4,3,0).
  function automatic logic [15:0] adv16(input logic [15:0] s);
    logic [15:0] r;
    begin
      r = s;
      for (int i = 0; i < 8; i++) begin
        if (r[15]) r = (r << 1) ^ 16'h0039;
        else r = r << 1;
      end
      return r;
    end
  endfunction

  function automatic logic [7:0] scr16(input logic [15:0] s, input logic [7:0] d);
    logic [15:0] r;
    logic [7:0] o;
    begin
      r = s;
      for (int i = 0; i < 8; i++) begin
        o[i] = d[i] ^ r[15];
        if (r[15]) r = (r << 1) ^ 16'h0039;
        else r = r << 1;
      end
      return o;
    end
  endfunction

  // x^23+x^21+x^16+x^8+x^5+x^2+1: feedback XOR taps at bits 21,16,8,5,2,0
  localparam logic [22:0] P23 = 23'b0100001000000100100101;  // bits 21,16,8,5,2,0

  function automatic logic [22:0] adv23(input logic [22:0] s);
    logic [22:0] r;
    begin
      r = s;
      for (int i = 0; i < 8; i++) begin
        if (r[22]) r = (r << 1) ^ P23;
        else r = r << 1;
      end
      return r;
    end
  endfunction

  function automatic logic [7:0] scr23(input logic [22:0] s, input logic [7:0] d);
    logic [22:0] r;
    logic [7:0] o;
    begin
      r = s;
      for (int i = 0; i < 8; i++) begin
        o[i] = d[i] ^ r[22];
        if (r[22]) r = (r << 1) ^ P23;
        else r = r << 1;
      end
      return o;
    end
  endfunction

  wire [7:0] scr_out = gen12_i ? scr16(lfsr16_q, data_i) : scr23(lfsr23_q, data_i);
  assign data_o = bypass_i ? data_i : scr_out;

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      lfsr16_q <= 16'hFFFF;
      lfsr23_q <= 23'h1DBFBC;
    end else if (init_i) begin
      lfsr16_q <= 16'hFFFF;
      lfsr23_q <= 23'h1DBFBC;
    end else if (advance_i && !bypass_i) begin
      lfsr16_q <= adv16(lfsr16_q);
      lfsr23_q <= adv23(lfsr23_q);
    end
  end

  logic unused_test_en;
  assign unused_test_en = test_en_i;

endmodule
