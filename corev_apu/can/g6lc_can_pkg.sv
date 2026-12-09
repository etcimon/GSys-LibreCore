// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// Shared types for the g6lc CAN 2.0B controller. The controller is
// decomposed into leaf modules mirroring the hyp8 network subsystem
// layout: a bit-timing leaf produces a slot stream (one strobe per bit
// time carrying the sampled bus value), independent transmit and
// receive bit-stream machines consume the slots, an error-confinement
// leaf aggregates their error events and sequences error signaling,
// and the register core ties frame FIFOs, acceptance filtering and
// interrupt aggregation to the slot machines. All inter-module
// contracts are registered at the consuming edge; the only
// combinational path that crosses the bus wire is broken by the
// bit-timing sample register.

package g6lc_can_pkg;

  // a frame object as carried in the controller FIFOs: 109 bits
  typedef struct packed {
    logic [28:0] id;    // standard ids in [10:0], extended in [28:0]
    logic        ide;
    logic        rtr;
    logic [3:0]  dlc;
    logic [63:0] data;  // byte 0 in [63:56], wire order MSB first
  } can_frame_t;

  localparam int CAN_FRAME_BITS = 29 + 1 + 1 + 4 + 64;

  // number of data bits in a frame
  function automatic logic [6:0] can_databits(input logic [3:0] dlc, input logic rtr);
    if (rtr) return 7'd0;
    if (dlc > 4'd8) return 7'd64;
    return {3'b0, dlc} * 7'd8;
  endfunction

  // one step of the CRC15 LFSR (polynomial 0x4599, MSB-first, init 0,
  // no final complement). Exposed as a pure function so the slot
  // machines control their own feed timing exactly; the g6lc_can_crc
  // leaf wraps the same function for standalone use and unit tests.
  function automatic logic [14:0] can_crc15_next(input logic [14:0] crc, input logic b);
    logic fb;
    begin
      fb = b ^ crc[14];
      return {crc[13] ^ fb, crc[12], crc[11], crc[10],
              crc[9] ^ fb, crc[8], crc[7] ^ fb, crc[6] ^ fb,
              crc[5], crc[4], crc[3] ^ fb, crc[2] ^ fb,
              crc[1], crc[0], fb};
    end
  endfunction

endpackage
