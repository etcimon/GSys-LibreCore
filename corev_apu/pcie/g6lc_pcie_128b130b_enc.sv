// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// PCIe Gen3/4 128b/130b block encoder leaf. Per the PCIe Base Specification
// each 128-bit block carries a 2-bit sync header: 01 marks a data block,
// 10 marks an ordered-set (control) block; the sync bits bypass the
// scrambler and do not advance its state. The leaf prepends the header for
// a presented payload and serializes the 130 bits LSB-first onto the wire
// seam, mirroring the bit ordering conventions validated in the USB coding
// leaves. Framing/token placement (STP/SDP/EDS boundaries inside data
// blocks) is link-composition level, not this leaf.

module g6lc_pcie_128b130b_enc (
    input  logic         clk_i,
    input  logic         rst_ni,
    input  logic         test_en_i,

    input  logic [127:0] payload_i,
    input  logic         is_control_i,  // 1 = ordered-set block, 0 = data block
    input  logic         load_i,        // capture and start serializing
    output logic         busy_o,

    output logic         bit_o,
    output logic         valid_o,
    input  logic         ready_i
);

  logic [129:0] frame_q;
  logic [7:0]   cnt_q;
  logic         run_q;

  assign busy_o = run_q;
  assign valid_o = run_q;
  assign bit_o = frame_q[0];

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      frame_q <= 130'd0;
      cnt_q <= 8'd0;
      run_q <= 1'b0;
    end else begin
      if (load_i && !run_q) begin
        // sync header is the first two bits on the wire; payload follows
        frame_q <= {payload_i, is_control_i, ~is_control_i};
        cnt_q <= 8'd0;
        run_q <= 1'b1;
      end else if (run_q && ready_i) begin
        frame_q <= {1'b0, frame_q[129:1]};
        if (cnt_q == 8'd129) begin
          run_q <= 1'b0;
        end
        cnt_q <= cnt_q + 8'd1;
      end
    end
  end

  logic unused_test_en;
  assign unused_test_en = test_en_i;

endmodule
