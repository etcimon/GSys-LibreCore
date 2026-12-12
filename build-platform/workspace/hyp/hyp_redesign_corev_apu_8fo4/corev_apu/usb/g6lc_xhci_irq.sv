// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// xHCI interrupter leaf (hyp8 8-FO4 redesign: Rank-0 cycle-exact).
// Eliminates the 64-bit 3-operand wrap comparator
// (ptr_q >= erst_base_i + {erst_size_i, 4'd0} - 16) by tracking a 32-bit TRB
// index idx_q (wrap when idx_q + 1 >= erst_size_i), plus isolated domains
// (H-RL3 / H-PT1 / A134).

module g6lc_xhci_irq (
    input  logic         clk_i,
    input  logic         rst_ni,
    input  logic         test_en_i,

    input  logic [63:0]  erst_base_i,
    input  logic [31:0]  erst_size_i,
    input  logic         erst_valid_i,
    input  logic         irq_enable_i,
    input  logic         clear_ip_i,

    input  logic         evt_post_i,
    input  logic [127:0] evt_trb_i,

    output logic [63:0]  mem_addr_o,
    output logic [127:0] mem_data_o,
    output logic         mem_we_o,
    input  logic         mem_ack_i,

    output logic         irq_pending_o,
    output logic         pcs_o,
    output logic [63:0]  enq_ptr_o
);

  logic [63:0] ptr_q;
  logic [31:0] idx_q;
  logic        ptr_init_q;  // 0 while ptr_q == 0 (A134 companion flag)
  logic        pcs_q;
  logic        ip_q;
  logic        busy_q;

  assign pcs_o         = pcs_q;
  assign enq_ptr_o     = ptr_q;
  assign irq_pending_o = ip_q;
  assign mem_addr_o    = ptr_q;
  assign mem_data_o    = {evt_trb_i[127:97], pcs_q, evt_trb_i[95:0]};

  wire ev_start = evt_post_i && !busy_q && erst_valid_i;
  wire ev_ack   = busy_q && mem_ack_i;
  wire ev_seed  = !busy_q && !ptr_init_q && (|erst_base_i);

  wire [31:0] idx_p1    = idx_q + 32'd1;
  wire        wrap_now  = (idx_p1 >= erst_size_i);

  // Domain 1: Request handshake state
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_busy
    if (!rst_ni) begin
      busy_q   <= 1'b0;
      mem_we_o <= 1'b0;
    end else if (ev_start) begin
      busy_q   <= 1'b1;
      mem_we_o <= 1'b1;
    end else if (ev_ack) begin
      busy_q   <= 1'b0;
      mem_we_o <= 1'b0;
    end
  end

  // Domain 2: Enqueue pointer, slot index & producer cycle state
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_ptr
    if (!rst_ni) begin
      ptr_q      <= 64'd0;
      idx_q      <= 32'd0;
      ptr_init_q <= 1'b0;
      pcs_q      <= 1'b1;
    end else if (ev_ack) begin
      if (wrap_now) begin
        ptr_q      <= erst_base_i;
        idx_q      <= 32'd0;
        ptr_init_q <= |erst_base_i;
        pcs_q      <= ~pcs_q;
      end else begin
        ptr_q      <= ptr_q + 64'd16;
        idx_q      <= idx_p1;
        ptr_init_q <= 1'b1;
      end
    end else if (ev_seed) begin
      ptr_q      <= erst_base_i;
      idx_q      <= 32'd0;
      ptr_init_q <= 1'b1;
    end
  end

  // Domain 3: Interrupt pending latch
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_ip
    if (!rst_ni)                   ip_q <= 1'b0;
    else if (ev_ack && irq_enable_i) ip_q <= 1'b1;
    else if (clear_ip_i)           ip_q <= 1'b0;
  end

  logic unused_test_en;
  assign unused_test_en = test_en_i;

endmodule
