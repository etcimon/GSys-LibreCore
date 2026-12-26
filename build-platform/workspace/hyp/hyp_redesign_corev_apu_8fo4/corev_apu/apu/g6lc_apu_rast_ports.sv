// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// Static stripes for shared-geometry clusters. Each requester uses exactly
// one aperture (no response reorder buffer). The extra FE shares stripe 0.
module g6lc_apu_rast_ports
  import g6lc_apu_mp_pkg::*;
#(
  parameter int unsigned Clients = 5,
  parameter int unsigned Ports = 2
) (
  input  logic clk_i, rst_ni,
  input  logic [Clients-1:0] valid_i,
  output logic [Clients-1:0] ready_o,
  input  apu_mp_req_t req_i [Clients],
  output logic [Clients-1:0] rsp_valid_o,
  output apu_mp_rsp_t rsp_o [Clients],
  output logic [Ports-1:0] mp_valid_o,
  input  logic [Ports-1:0] mp_ready_i,
  output apu_mp_req_t [Ports-1:0] mp_req_o,
  input  logic [Ports-1:0] mp_rsp_valid_i,
  input  apu_mp_rsp_t [Ports-1:0] mp_rsp_i
);
  for (genvar j = 0; j < Ports; j++) begin : g_port
    localparam int unsigned N = (Clients + Ports - 1 - j) / Ports;
    logic [N-1:0] valid, mask_q, owner_q;
    logic pending_q;
    wire [N-1:0] eligible = |(valid & mask_q) ? valid & mask_q : valid;
    wire [N-1:0] grant = eligible & (~eligible + N'(1));
    wire [N-1:0] sel = |owner_q ? owner_q : grant;
    assign mp_valid_o[j] = |(sel & valid);
    for (genvar k = 0; k < N; k++) begin : g_client
      localparam int unsigned P = j + k * Ports;
      assign valid[k] = valid_i[P];
      assign ready_o[P] = sel[k] && mp_ready_i[j];
      assign rsp_valid_o[P] = pending_q && owner_q[k] && mp_rsp_valid_i[j];
      assign rsp_o[P] = rsp_valid_o[P] ? mp_rsp_i[j] : '0;
    end
    always_comb begin
      mp_req_o[j] = '0;
      for (int k = 0; k < N; k++)
        if (sel[k]) mp_req_o[j] = req_i[j + k * Ports];
    end

    // Hold a stalled offer, then keep ownership through write continuation
    // beats and the last response. Only an accepted header advances RR.
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        owner_q <= '0;
        pending_q <= 1'b0;
        mask_q <= '1;
      end else if (pending_q) begin
        if (mp_rsp_valid_i[j] && mp_rsp_i[j].last) begin
          owner_q <= '0;
          pending_q <= 1'b0;
        end
      end else if (mp_valid_o[j]) begin
        owner_q <= sel;
        if (mp_ready_i[j]) begin
          pending_q <= 1'b1;
          for (int k = 0; k < N; k++) mask_q[k] <= |(sel & ((N'(1) << k) - N'(1)));
        end
      end
    end
    // pragma translate_off
    assert property (@(posedge clk_i) disable iff (!rst_ni) $onehot0(sel));
    assert property (@(posedge clk_i) disable iff (!rst_ni) mp_rsp_valid_i[j] |-> pending_q);
    // pragma translate_on
  end
endmodule
