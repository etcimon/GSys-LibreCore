// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// xHCI host controller composition top. Wires the leaf inventory into a
// single controller: the register file (capability/operational/runtime/
// doorbell geometry per the public xHCI spec), the command-ring walker and
// executor, the slot array, the interrupter with its event ring, and the
// per-port link state machines. External seams follow the net-subsystem
// template: one synchronous register slave window, one DMA master port for
// host-memory ring/TRB access, one level interrupt line, and the per-port
// USB PHY seam (digital line state at this milestone).
//
// Composition simplifications at this milestone (documented in
// architecture/uncore/g6lc-usb-subsystem.md): the command-ring base is
// shadowed at CRCR-write time rather than read back through the register
// leaf; the transfer path (doorbell-driven endpoint rings) shares the
// command walker; PORTSC per-port control is register-decoded but the
// reset handshake is a direct wiring seam.

module g6lc_xhci #(
    parameter integer MAX_SLOTS = 8,
    parameter integer MAX_PORTS = 4,
    parameter integer MAX_INTRS = 4
) (
    input  logic        clk_i,
    input  logic        rst_ni,
    input  logic        test_en_i,

    // register window slave (single beat, 32-bit)
    input  logic        req_i,
    input  logic        we_i,
    input  logic [13:0] addr_i,
    input  logic [31:0] wdata_i,
    output logic [31:0] rdata_o,
    output logic        rvalid_o,

    // DMA master port toward host memory (ring/TRB/event access)
    output logic        mem_req_valid_o,
    input  logic        mem_req_ready_i,
    output logic        mem_req_write_o,
    output logic [63:0] mem_addr_o,
    output logic [127:0] mem_wdata_o,
    input  logic        mem_rsp_valid_i,
    input  logic [127:0] mem_rdata_i,

    output logic        irq_o,

    // per-port PHY seam (digital at this milestone)
    input  logic [MAX_PORTS-1:0]  port_connected_i,
    input  logic [MAX_PORTS-1:0]  port_ls_mode_i,
    output logic [MAX_PORTS-1:0]  port_reset_o,
    output logic [MAX_PORTS-1:0]  port_enabled_o
);

  // ---------------- register file ----------------
  logic        run_stop, hc_reset, irq_enable;
  logic [7:0]  max_slots_en;
  logic        cmd_ccs;
  logic [MAX_SLOTS+MAX_PORTS-1:0] db_pulse;
  logic [7:0]  db_target;
  logic        irq_line;
  logic        event_pending;
  logic        iman_ip_clr;

  g6lc_xhci_regs #(
    .MAX_SLOTS(MAX_SLOTS), .MAX_PORTS(MAX_PORTS), .MAX_INTRS(MAX_INTRS)
  ) regs (
    .clk_i(clk_i), .rst_ni(rst_ni), .test_en_i(test_en_i),
    .reg_addr_i(addr_i), .reg_wdata_i(wdata_i), .reg_we_i(we_i),
    .reg_valid_i(req_i), .reg_rdata_o(regs_rdata),
    .run_stop_o(run_stop), .hc_reset_pulse_o(hc_reset), .irq_enable_o(irq_enable),
    .max_slots_en_o(max_slots_en), .cmd_ring_ccs_o(cmd_ccs),
    .halt_i(1'b1), .event_irq_i(event_pending), .irq_line_o(irq_line),
    .iman_ip_clr_o(iman_ip_clr),
    .doorbell_pulse_o(db_pulse), .doorbell_target_o(db_target)
  );
  logic [31:0] regs_rdata;

  // ---------------- command ring walker ----------------
  logic        walk_start, walk_advance;
  logic [63:0] walk_mem_addr;
  logic        walk_mem_req;
  logic        walk_trb_valid, walk_is_link, walk_link_tc;
  logic [3:0]  walk_trb_type;
  logic [127:0] walk_trb_data;
  logic [63:0] walk_dq;
  logic        walk_ccs, walk_stopped;
  logic        walk_mem_rsp;

  g6lc_xhci_ring_walk #(.TRB_COUNT(16)) cmd_walk (
    .clk_i(clk_i), .rst_ni(rst_ni), .test_en_i(test_en_i),
    .ring_base_i(cmd_ring_base), .start_i(walk_start), .advance_i(walk_advance),
    .mem_addr_o(walk_mem_addr), .mem_req_o(walk_mem_req),
    .mem_data_i(mem_rdata_i), .mem_valid_i(walk_mem_rsp),
    .trb_valid_o(walk_trb_valid), .trb_type_o(walk_trb_type),
    .trb_cycle_o(), .trb_is_link_o(walk_is_link), .trb_link_tc_o(walk_link_tc),
    .trb_data_o(walk_trb_data), .dq_ptr_o(walk_dq), .ccs_o(walk_ccs),
    .stopped_o(walk_stopped)
  );

  // ---------------- command executor ----------------
  logic        cmd_slot_en, cmd_slot_dis, cmd_slot_addr, cmd_slot_cfg;
  logic [7:0]  cmd_slot_id;
  logic        cmd_evt_post;
  logic [127:0] cmd_evt_trb;
  logic        evt_ready;

  g6lc_xhci_cmd cmd (
    .clk_i(clk_i), .rst_ni(rst_ni), .test_en_i(test_en_i),
    .slots_enabled_i(slot_en_vec),
    .trb_valid_i(walk_trb_valid), .trb_type_i(walk_trb_type),
    .trb_data_i(walk_trb_data), .trb_ptr_i(walk_dq), .trb_advance_o(walk_advance),
    .slot_enable_o(cmd_slot_en), .slot_disable_o(cmd_slot_dis),
    .slot_address_o(cmd_slot_addr), .slot_config_o(cmd_slot_cfg),
    .slot_id_o(cmd_slot_id),
    .evt_post_o(cmd_evt_post), .evt_trb_o(cmd_evt_trb), .evt_ready_i(evt_ready),
    .run_i(run_stop)
  );

  // ---------------- slot array ----------------
  logic [MAX_SLOTS-1:0] slot_en_vec, slot_addr_vec;
  genvar gs;
  generate
    for (gs = 0; gs < MAX_SLOTS; gs++) begin : g_slots
      g6lc_xhci_slot slot (
        .clk_i(clk_i), .rst_ni(rst_ni), .test_en_i(test_en_i),
        .enable_cmd_i(cmd_slot_en && cmd_slot_id == gs[7:0]),
        .address_cmd_i(cmd_slot_addr && cmd_slot_id == gs[7:0]),
        .config_cmd_i(cmd_slot_cfg && cmd_slot_id == gs[7:0]),
        .disable_cmd_i(cmd_slot_dis && cmd_slot_id == gs[7:0]),
        .enabled_o(slot_en_vec[gs]), .addressed_o(slot_addr_vec[gs]),
        .configured_o(), .state_o()
      );
    end
  endgenerate

  // ---------------- interrupter ----------------
  logic [63:0] evt_mem_addr;
  logic [127:0] evt_mem_data;
  logic        evt_mem_we;
  logic        evt_mem_ack;

  g6lc_xhci_irq irq (
    .clk_i(clk_i), .rst_ni(rst_ni), .test_en_i(test_en_i),
    .erst_base_i(erst_seg_base_q), .erst_size_i(erst_seg_size_q), .erst_valid_i(erst_valid_q),
    .irq_enable_i(irq_enable), .clear_ip_i(iman_ip_clr),
    .evt_post_i(cmd_evt_post), .evt_trb_i(cmd_evt_trb),
    .mem_addr_o(evt_mem_addr), .mem_data_o(evt_mem_data), .mem_we_o(evt_mem_we),
    .mem_ack_i(evt_mem_ack),
    .irq_pending_o(event_pending), .pcs_o(), .enq_ptr_o()
  );
  assign evt_ready = 1'b1;

  // ERST shadowing and segment-table fetch. Spec 5.5.2.3: ERSTBA points to
  // the event ring segment *table*; entry 0's first qword is the ring segment
  // base and its second dword the segment size in TRBs. The table entry is
  // fetched once per (re)programming of ERSTBA-lo through the DMA read
  // channel; event posting is gated until the fetch completes.
  logic [63:0] erst_base_shadow;
  logic [31:0] erstsz_shadow;
  logic        erst_fetch_start;
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      erst_base_shadow <= 64'h5000;
      erstsz_shadow <= 32'd0;
      erst_fetch_start <= 1'b0;
    end else begin
      erst_fetch_start <= 1'b0;
      if (req_i && we_i && addr_i == 14'h1028)
        erstsz_shadow <= wdata_i;
      else if (req_i && we_i && addr_i == 14'h1030) begin
        erst_base_shadow[31:0] <= wdata_i & 32'hFFFF_FFC0;
        if (erstsz_shadow != 32'd0) erst_fetch_start <= 1'b1;
      end else if (req_i && we_i && addr_i == 14'h1034)
        erst_base_shadow[63:32] <= wdata_i;
    end
  end

  // fetch client: single 128-bit read at the table base; entry0 layout is
  // seg_base[63:0], seg_size[95:64] (16 bits used), rsvd[127:96].
  logic        erst_req_q;
  logic [63:0] erst_seg_base_q;
  logic [31:0] erst_seg_size_q;
  logic        erst_valid_q;
  logic        erst_rsp;
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      erst_req_q <= 1'b0;
      erst_seg_base_q <= 64'd0;
      erst_seg_size_q <= 32'd0;
      erst_valid_q <= 1'b0;
    end else begin
      if (erst_fetch_start) begin
        erst_req_q <= 1'b1;
        erst_valid_q <= 1'b0;
      end else if (erst_rsp) begin
        erst_req_q <= 1'b0;
        erst_seg_base_q <= mem_rdata_i[63:0] & 64'hFFFF_FFFF_FFFF_FFC0;
        erst_seg_size_q <= {16'd0, mem_rdata_i[79:64]};
        erst_valid_q <= 1'b1;
      end
    end
  end

  // ---------------- port link FSMs ----------------
  logic [MAX_PORTS-1:0] port_reset_cmd;
  assign port_reset_cmd = '0;  // PORTSC reset seam: leaf-level composition
  assign port_reset_o = port_reset_cmd;

  genvar gp;
  generate
    for (gp = 0; gp < MAX_PORTS; gp++) begin : g_ports
      logic port_chg;
      logic link_en;
      g6lc_usb2_link #(
        .RESET_BITS(32'd50000), .DEBOUNCE_BITS(32'd10000)
      ) link (
        .clk_i(clk_i), .rst_ni(rst_ni), .test_en_i(test_en_i),
        .connected_i(port_connected_i[gp]), .ls_mode_i(port_ls_mode_i[gp]),
        .port_reset_i(port_reset_cmd[gp]), .port_enable_i(1'b1),
        .suspend_i(1'b0), .resume_i(1'b0),
        .connected_o(), .enabled_o(link_en), .reset_active_o(),
        .suspended_o(), .ls_o(), .state_change_o(port_chg)
      );
      assign port_enabled_o[gp] = link_en;
      logic unused_chg;
      assign unused_chg = port_chg;
    end
  endgenerate

  // ---------------- DMA arbitration ----------------
  // leaf-level: interrupter writes win (rare), walker reads otherwise
  // Serialized ownership arbitration: exactly one transaction in flight on
  // the shared DMA port. Responses route to the owning initiator rather than
  // to whoever is asserting at response time; both initiators hold their
  // request until served, so a simple capture-at-fire owner register suffices.
  // Event-ring writes win ties (they are on the posting latency path).
  logic [1:0] own_q;  // 0=idle, 1=walker, 2=interrupter, 3=erst-fetch
  logic       sel_irq, sel_erst;
  logic       mem_fire;

  assign sel_irq = (own_q == 2'd2) | ((own_q == 2'd0) & evt_mem_we);
  assign sel_erst = (own_q == 2'd3) | ((own_q == 2'd0) & ~evt_mem_we & erst_req_q);
  assign mem_req_valid_o = (own_q == 2'd1) ? walk_mem_req :
                           (own_q == 2'd2) ? evt_mem_we :
                           (own_q == 2'd3) ? erst_req_q :
                           (evt_mem_we | erst_req_q | walk_mem_req);
  assign mem_req_write_o = sel_irq;
  assign mem_addr_o = sel_irq ? evt_mem_addr :
                      sel_erst ? erst_base_shadow : walk_mem_addr;
  assign mem_wdata_o = evt_mem_data;
  assign mem_fire = mem_req_valid_o & mem_req_ready_i;
  assign walk_mem_rsp = mem_rsp_valid_i & (own_q == 2'd1);
  assign evt_mem_ack = mem_rsp_valid_i & (own_q == 2'd2);
  assign erst_rsp = mem_rsp_valid_i & (own_q == 2'd3);

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      own_q <= 2'd0;
    end else begin
      if ((own_q == 2'd0) && mem_fire)
        own_q <= sel_irq ? 2'd2 : (sel_erst ? 2'd3 : 2'd1);
      else if ((own_q != 2'd0) && mem_rsp_valid_i)
        own_q <= 2'd0;
    end
  end

  // ---------------- register read return ----------------
  logic [31:0] rdata_q;
  logic        rvalid_q;
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      rdata_q <= 32'd0;
      rvalid_q <= 1'b0;
    end else begin
      rvalid_q <= 1'b0;
      if (req_i && !we_i) begin
        rdata_q <= regs_rdata;
        rvalid_q <= 1'b1;
      end
    end
  end
  // The integration bridge transport is single-cycle (net_axi_slave32
  // samples same-cycle); expose the combinational register-file read
  // directly. The registered rvalid pipeline remains for leaf benches.
  assign rdata_o = (req_i && !we_i) ? regs_rdata : rdata_q;
  assign rvalid_o = rvalid_q;

  // ---------------- command ring base shadow + walker start -------------
  logic [63:0] crcr_shadow;
  logic        crcr_written;
  logic [63:0] cmd_ring_base;
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      crcr_shadow <= 64'd0;
      crcr_written <= 1'b0;
    end else begin
      if (req_i && we_i && addr_i == 14'h038) begin
        crcr_shadow[31:0] <= wdata_i & 32'hFFFF_FFC0;
        crcr_written <= 1'b1;
      end
      if (req_i && we_i && addr_i == 14'h03C) begin
        crcr_shadow[63:32] <= wdata_i;
      end
    end
  end
  assign cmd_ring_base = crcr_shadow;

  logic running_started;
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      walk_start <= 1'b0;
      running_started <= 1'b0;
    end else begin
      walk_start <= 1'b0;
      if (run_stop && crcr_written && !running_started) begin
        walk_start <= 1'b1;
        running_started <= 1'b1;
      end else if (db_pulse[0] && walk_stopped) begin
        walk_start <= 1'b1;
      end
      if (!run_stop) running_started <= 1'b0;
    end
  end

  assign irq_o = irq_line;

  logic unused;
  assign unused = hc_reset & cmd_ccs & walk_is_link & walk_link_tc & ^walk_dq & ^slot_en_vec & ^slot_addr_vec & mem_req_ready_i & ^max_slots_en;

endmodule
