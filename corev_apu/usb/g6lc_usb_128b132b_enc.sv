// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// USB 3.1 Gen2 128b/132b block framer (encode direction), implemented
// from the publicly documented framing: each block is a 4-bit block
// header plus a 128-bit payload; the header is 0011 for data blocks and
// 1100 for control blocks. block_o[3:0] is the header with bit 0 the
// first bit on the wire; block_o[131:4] is the payload LSB-first,
// matching the documented Gen2 serialization order. Scrambling is not
// this leaf's concern — it belongs to the Gen2 link layer, which owns
// the per-symbol scramble/bypass rules. Purely combinational: the link
// layer registers as needed.

module g6lc_usb_128b132b_enc (
    input  logic         en_i,
    input  logic [127:0] payload_i,
    input  logic         ctrl_i,     // 1 = control block, 0 = data block
    output logic [131:0] block_o,
    output logic         valid_o
);

  always_comb begin
    valid_o            = en_i;
    block_o[3:0]       = ctrl_i ? 4'b1100 : 4'b0011;
    block_o[131:4]     = payload_i;
  end

endmodule
