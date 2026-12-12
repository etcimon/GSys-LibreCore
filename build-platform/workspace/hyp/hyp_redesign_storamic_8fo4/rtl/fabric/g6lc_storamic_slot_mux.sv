// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial

// ST-008B per-beat slot router. Completions are only routed when they arrive
// at least one cycle after the command grant.
// Forwards at most one memory command in flight
// to the slot named by the frontend's validated slot index; accepts the
// completion only from the latched slot and pulses stray_o on any other
// rvalid. No data storage, one registered in-flight selector.
module g6lc_storamic_slot_mux #(
  parameter int unsigned Slots = 1,
  parameter int unsigned DataWidth = 64,
  parameter g6lc_storamic_region_pkg::slot_map_t SlotMap = '0
) (
  input logic clk_i,
  input logic rst_ni,
  input logic testmode_i,
  output logic mem_ready_o,
  input logic mem_req_i,
  input logic [7:0] mem_slot_i,
  output logic mem_gnt_o,
  input logic mem_we_i,
  input logic [63:0] mem_addr_i,
  input logic [DataWidth-1:0] mem_wdata_i,
  input logic [(DataWidth >= 8 ? DataWidth/8 : 1)-1:0] mem_be_i,
  input g6lc_storamic_pkg::txn_id_t mem_tag_i,
  output logic mem_rvalid_o,
  output logic [DataWidth-1:0] mem_rdata_o,
  output logic mem_error_o,
  output g6lc_storamic_pkg::txn_id_t mem_tag_o,
  input logic [Slots-1:0] slot_ready_i,
  output logic [Slots-1:0] slot_req_o,
  input logic [Slots-1:0] slot_gnt_i,
  output logic slot_we_o,
  output logic [63:0] slot_addr_o,
  output logic [DataWidth-1:0] slot_wdata_o,
  output logic [(DataWidth >= 8 ? DataWidth/8 : 1)-1:0] slot_be_o,
  output g6lc_storamic_pkg::txn_id_t slot_tag_o,
  input logic [Slots-1:0] slot_rvalid_i,
  input logic [Slots-1:0][DataWidth-1:0] slot_rdata_i,
  input logic [Slots-1:0] slot_error_i,
  input g6lc_storamic_pkg::txn_id_t [Slots-1:0] slot_tag_i,
  output logic stray_o
);
  logic [Slots-1:0] present;
  // A134/H-PT2: register one-hot inflight_oh_q directly at grant edge (0 when
  // idle) so expected, stray_d, mem_rvalid_o, and response muxes start at
  // 0-FO4 flops with zero 32-bit int'() casts or dynamic array indexing.
  logic [Slots-1:0] inflight_oh_q, inflight_oh_d;
  logic [Slots-1:0] slot_req_oh;
  logic stray_q, stray_d;

  for (genvar i = 0; i < Slots; i++) begin : gen_present
    assign present[i] = SlotMap[i].present;
    assign slot_req_oh[i] = (mem_slot_i == 8'(i));
    assign slot_req_o[i]  = mem_req_i && slot_req_oh[i];
  end

  assign mem_ready_o = &(slot_ready_i | ~present);
  assign mem_gnt_o   = |(slot_req_oh & slot_gnt_i);
  // pragma translate_off
  always @(posedge clk_i)
    if (rst_ni && mem_req_i && (mem_slot_i >= 8'(Slots)))
      $fatal(1, "STORAMIC_MUX_SLOT_RANGE");
  // pragma translate_on

  assign slot_we_o = mem_we_i;
  assign slot_addr_o = mem_addr_i;
  assign slot_wdata_o = mem_wdata_i;
  assign slot_be_o = mem_be_i;
  assign slot_tag_o = mem_tag_i;

  wire rsp_hit = |(slot_rvalid_i & inflight_oh_q);
  wire cmd_gnt = mem_req_i && mem_gnt_o;

  assign stray_d       = |(slot_rvalid_i & ~inflight_oh_q);
  assign inflight_oh_d = rsp_hit ? '0 : (cmd_gnt ? slot_req_oh : inflight_oh_q);
  assign mem_rvalid_o  = rsp_hit;
  assign mem_error_o   = |(slot_error_i & inflight_oh_q);
  assign stray_o       = stray_q;

  // One-hot masked OR-reduction for mem_rdata_o and mem_tag_o (H-PT2).
  always_comb begin : p_rsp_mux
    mem_rdata_o = '0;
    mem_tag_o   = '0;
    for (int i = 0; i < Slots; i++) begin
      if (inflight_oh_q[i]) begin
        mem_rdata_o = mem_rdata_o | slot_rdata_i[i];
        mem_tag_o   = mem_tag_o   | slot_tag_i[i];
      end
    end
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      inflight_oh_q <= '0;
      stray_q <= 1'b0;
    end else begin
      inflight_oh_q <= inflight_oh_d;
      stray_q <= stray_d;
    end
  end
endmodule
