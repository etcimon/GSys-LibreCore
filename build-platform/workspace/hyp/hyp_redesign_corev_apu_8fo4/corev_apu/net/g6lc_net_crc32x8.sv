// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// Eight-lane Ethernet CRC32/FCS tracker. Lane 0 is the first wire octet.
// This is the correctness-first parallel CRC used by wide TX/RX datapaths;
// it is derived from the byte oracle and is intentionally a combinational
// 64-bit lane expansion in this leaf. Timing closure for high-speed ports
// pipelines or retimes the expansion without changing its semantics.

module g6lc_net_crc32x8 (
    input  logic        clk_i,
    input  logic        rst_ni,
    input  logic        start_i,
    input  logic        valid_i,
    input  logic [63:0] data_i,
    input  logic [3:0]  len_i,   // 1..8 valid low lanes; 0 is a no-op
    output logic [31:0] crc_o,
    output logic [31:0] crc_next_o,
    output logic [31:0] fcs_o
);

  function automatic logic [31:0] next_crc8(input logic [31:0] crc,
                                            input logic [7:0] data);
    logic [31:0] c;
    logic fb;
    begin
      c = crc;
      for (int i = 0; i < 8; i++) begin
        fb = c[0] ^ data[i];
        c  = {1'b0, c[31:1]};
        if (fb) c = c ^ 32'hEDB8_8320;
      end
      return c;
    end
  endfunction

  function automatic logic [31:0] next_crcx8(input logic [31:0] crc,
                                             input logic [63:0] data,
                                             input logic [3:0] len);
    logic [31:0] c;
    begin
      c = crc;
      for (int b = 0; b < 8; b++) begin
        if (b < len) c = next_crc8(c, data[b*8 +: 8]);
      end
      return c;
    end
  endfunction

  wire consume = valid_i && (len_i != 4'd0);

  always_comb begin
    if (start_i && consume) crc_next_o = next_crcx8(32'hFFFF_FFFF, data_i, len_i);
    else if (start_i)        crc_next_o = 32'hFFFF_FFFF;
    else if (consume)        crc_next_o = next_crcx8(crc_o, data_i, len_i);
    else                     crc_next_o = crc_o;
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) crc_o <= 32'hFFFF_FFFF;
    else         crc_o <= crc_next_o;
  end

  assign fcs_o = ~crc_o;

endmodule
