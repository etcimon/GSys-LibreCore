// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial

// ST-010A control/status register block on the standalone AXI-Lite ctrl seam.
// Off/refuse profiles map only ID/VERSION/CONFIG/STATUS/CAPS; all else SLVERR.
// Model/mapped profiles map everything except REGION[] (ST-010B): a MAP_CTRL
// commit request returns SLVERR, and MAP_CTRL reads committed+MapOk only in
// ProfileMapped (the boot map is an elaboration-time parameter). Counters are
// 32-bit wrapping; internal accept/retire totals are 33-bit for the drain
// snapshot. irq_o is the registered level of IRQ_PENDING & IRQ_ENABLE; events
// win over a same-cycle W1C. AW and W may arrive in either order; responses
// are held stable until ready.
module g6lc_storamic_regs #(
  parameter g6lc_storamic_cfg_pkg::storamic_cfg_t Cfg =
      g6lc_storamic_cfg_pkg::StoramicOff,
  parameter int unsigned Slots = 1,
  parameter int unsigned Regions = 1,
  parameter int unsigned DataWidth = 64,
  // ST-010B: in the mapped profile with BootMapEn=0 the staged REGION[]
  // window is writable and MAP_CTRL runs a sequential commit validator.
  parameter bit BootMapEn = 1'b1
) (
  input logic clk_i,
  input logic rst_ni,
  input logic testmode_i,
  input g6lc_storamic_pkg::axil_req_t ctrl_req_i,
  output g6lc_storamic_pkg::axil_resp_t ctrl_resp_o,
  input logic service_ready_i,
  input logic model_ready_i,
  input logic sequence_exhausted_i,
  input logic [2:0] faults_i,
  input logic stray_i,
  input logic [1:0] txn_accept_i,
  input logic [1:0] txn_refuse_i,
  input logic [1:0] txn_retire_i,
  input logic [1:0] txn_error_i,
  input logic inflight_i,
  input logic [Slots-1:0][3:0] slot_state_i,
  input logic [Slots-1:0][3:0] slot_fault_i,
  input logic [Slots-1:0] slot_dup_i,
  input g6lc_storamic_region_pkg::slot_map_t slot_map_i,
  input logic [Slots-1:0] slot_fault_event_i,
  input logic [Slots-1:0] slot_ready_event_i,
  output logic [Slots-1:0] slot_quiesce_o,
  output logic [Slots-1:0] slot_fault_clear_o,
  output logic irq_o,
  // ST-010B committed runtime map (ProfileMapped && !BootMapEn only).
  output logic map_valid_o,
  output g6lc_storamic_region_pkg::slot_map_t slot_map_o,
  output g6lc_storamic_region_pkg::region_map_t region_map_o
);
  localparam bit Full = Cfg.Profile == g6lc_storamic_cfg_pkg::ProfileModel ||
                        Cfg.Profile == g6lc_storamic_cfg_pkg::ProfileMapped;
  localparam bit Mapped = Cfg.Profile == g6lc_storamic_cfg_pkg::ProfileMapped;
  localparam int unsigned MaxSticks = Cfg.MaxSticks;
  localparam int unsigned Log2Bytes =
      DataWidth > 8 ? $clog2(DataWidth / 8) : 0;

  logic [5:0] faults_q;
  logic [3:0] irq_enable_q, irq_pending_q;
  logic [31:0] drain_token_q, drain_done_q;
  logic drain_pending_q;
  logic [32:0] accept_total, retire_total;
  logic [32:0] snapshot_q;
  logic [31:0] refuse_total, complete_total, error_total;

  // AXI-Lite channel state.
  logic aw_v, w_v, r_v, b_v;
  logic [11:0] aw_a;
  logic [31:0] w_d;
  logic [3:0] w_s;
  logic [1:0] b_resp, r_resp;
  logic [31:0] r_data;

  wire aw_fire = ctrl_req_i.aw_valid && ctrl_resp_o.aw_ready;
  wire w_fire = ctrl_req_i.w_valid && ctrl_resp_o.w_ready;
  wire ar_fire = ctrl_req_i.ar_valid && ctrl_resp_o.ar_ready;
  wire b_fire = b_v && ctrl_req_i.b_ready;
  wire r_fire = r_v && ctrl_req_i.r_ready;

  logic [11:0] wr_addr;
  logic [31:0] wr_data;
  logic [3:0] wr_strb;
  logic wr_go; // both sides latched or arriving this cycle
  // Split wr_addr / wr_data / wr_strb / wr_go into independent assigns and
  // compute s_mask per byte off dedicated `w_v` copies (eliminates shared
  // 48-bit select-broadcast load on w_v -> wr_strb -> s_mask).
  assign wr_addr = aw_v ? aw_a : ctrl_req_i.aw.addr[11:0];
  assign wr_data = w_v  ? w_d  : ctrl_req_i.w.data;
  assign wr_strb = w_v  ? w_s  : ctrl_req_i.w.strb;
  assign wr_go   = (aw_v || ctrl_req_i.aw_valid) && (w_v || ctrl_req_i.w_valid) && !b_v;

  logic [31:0] s_mask;
  for (genvar sb = 0; sb < 4; sb++) begin : gen_smask
    logic strb_sb;
    assign strb_sb = w_v ? w_s[sb] : ctrl_req_i.w.strb[sb];
    assign s_mask[sb*8 +: 8] = {8{strb_sb}};
  end
  logic [5:0] fault_set;
  logic [3:0] pend_set;
  logic drain_done_ev;
  logic [5:0] fault_new;
  logic commit_err_ev;
  assign fault_set = {commit_err_ev, |slot_fault_event_i, stray_i,
                      faults_i};
  assign fault_new = fault_set & ~faults_q;
  // ST-010B staged + committed runtime map. ~2x16 entries of ~230 bits of
  // flops each: acceptable for the model profile; a production build would
  // move staging to tc_sram (recorded limitation).
  localparam bit RuntimeMap = Full && Mapped && !BootMapEn;
  g6lc_storamic_region_pkg::region_map_t staged_q, committed_map_q;
  g6lc_storamic_region_pkg::slot_map_t snap_q, committed_slots_q;
  logic committed_q, commit_evt_q, commit_err_q;
  logic [2:0] vstate; // 0 idle, 1 pre, 2 slots, 3 regions, 4 pairs, 5 commit
  logic busy_q;
  assign busy_q = (vstate != 3'd0);
  g6lc_storamic_region_pkg::map_status_t status_q;
  logic [4:0] vi, vj;
  logic vsub;
  logic [4:0] nreg_q;
  // Pipelined 65-bit validator registers (sever add->compare in vstate 3/4)
  logic [64:0] v_base_end_q, prev_base_end_q, v_off_end_q, v_slot_av_q;
  logic [63:0] v_off_end_j_q;
  logic        v_slot_ok_q, v_slot_pres_q;
  logic map_committed;
  assign map_committed = Mapped ? (BootMapEn ? 1'b1 : committed_q) : 1'b0;
  assign map_valid_o = committed_q;
  assign slot_map_o = committed_slots_q;
  assign region_map_o = committed_map_q;
  // A140 flat genvar leading-valid count (replaces 120.0-FO4 serial
  // n_regions_of() early-return function loop; 100% bit-exact).
  localparam int unsigned MR = g6lc_storamic_region_pkg::MaxRegions;
  logic [MR-1:0] reg_inv, reg_first_inv;
  logic [4:0]    nreg_enc;
  for (genvar i = 0; i < MR; i++) begin : gen_nreg_inv
    assign reg_inv[i] = (i < int'(Regions)) ? !staged_q[i].valid : 1'b1;
    if (i == 0) begin : gen_ri0
      assign reg_first_inv[0] = reg_inv[0];
    end else begin : gen_rin
      assign reg_first_inv[i] = reg_inv[i] && !(|reg_inv[i-1:0]);
    end
  end
  for (genvar b = 0; b < 5; b++) begin : gen_nreg_enc
    logic [MR-1:0] bm;
    for (genvar i = 0; i < MR; i++) begin : gen_bm
      assign bm[i] = ((i >> b) & 1) ? reg_first_inv[i] : 1'b0;
    end
    assign nreg_enc[b] = |bm;
  end
  logic [4:0] nreg_c;
  assign nreg_c = (|reg_inv) ? nreg_enc : 5'(Regions);
  // Region index helpers for the 0x400 window.
  int unsigned w_region, r_region;
  logic commit_done_ev;
  assign commit_done_ev = commit_evt_q;
  assign commit_err_ev = commit_evt_q & commit_err_q;
  assign pend_set = {|drain_done_ev, commit_done_ev, |slot_ready_event_i,
                     |fault_new};
  assign drain_done_ev = drain_pending_q && !inflight_i &&
                         retire_total >= snapshot_q;

  // Read decode of the incoming AR address (H-PT3 parallel global/slot/region
  // sub-muxes + bit-slice indices, zero 12-bit subtractors).
  wire [11:0] ar_a12    = ctrl_req_i.ar.addr[11:0];
  wire rd_in_global     = (ar_a12[11:8] == 4'h0);
  wire rd_in_slot       = (ar_a12[11:10] == 2'b00) && (ar_a12[9:8] != 2'b00);
  wire rd_in_reg        = (ar_a12[11:10] != 2'b00);
  wire [4:0] r_slot_idx = {(ar_a12[9:8] - 2'd1), ar_a12[7:5]};
  wire [6:0] r_reg_idx  = {(ar_a12[11:10] - 2'd1), ar_a12[9:5]};
  wire r_slot_ok        = rd_in_slot && ({27'd0, r_slot_idx} < MaxSticks) && (ar_a12[1:0] == 2'b00);
  wire r_reg_ok         = RuntimeMap && rd_in_reg && ({25'd0, r_reg_idx} < Regions) && (ar_a12[1:0] == 2'b00);

  logic [31:0] rd_glob_d, rd_slot_d, rd_reg_d;
  logic rd_glob_e, rd_slot_e, rd_reg_e;
  always_comb begin : p_rd_glob
    rd_glob_d = 32'h0;
    rd_glob_e = 1'b0;
    case (ar_a12[7:0])
      8'h00: rd_glob_d = 32'h5354_524D;
      8'h04: rd_glob_d = 32'(g6lc_storamic_cfg_pkg::ContractVersion);
      8'h08: rd_glob_d = {8'h0, 8'(Log2Bytes), 3'h0, 5'(Regions),
                          4'(MaxSticks), 2'h0, 2'(Cfg.Profile)};
      8'h0C: rd_glob_d = {27'h0, drain_pending_q, sequence_exhausted_i,
                          Full ? map_committed : 1'b0, model_ready_i, service_ready_i};
      8'h10: rd_glob_d = g6lc_storamic_cfg_pkg::ImplementedMediaCaps;
      8'h14: if (Full) rd_glob_d = {26'h0, faults_q}; else rd_glob_e = 1'b1;
      8'h18: if (Full) rd_glob_d = {28'h0, irq_enable_q}; else rd_glob_e = 1'b1;
      8'h1C: if (Full) rd_glob_d = {28'h0, irq_pending_q}; else rd_glob_e = 1'b1;
      8'h20: if (Full) rd_glob_d = {19'h0, 5'(status_q), 5'h0, map_committed, busy_q, 1'b0}; else rd_glob_e = 1'b1;
      8'h24: if (Full) rd_glob_d = drain_token_q; else rd_glob_e = 1'b1;
      8'h28: if (Full) rd_glob_d = drain_done_q; else rd_glob_e = 1'b1;
      8'h2C: if (Full) rd_glob_d = accept_total[31:0]; else rd_glob_e = 1'b1;
      8'h30: if (Full) rd_glob_d = refuse_total; else rd_glob_e = 1'b1;
      8'h34: if (Full) rd_glob_d = complete_total; else rd_glob_e = 1'b1;
      8'h38: if (Full) rd_glob_d = error_total; else rd_glob_e = 1'b1;
      default: rd_glob_e = 1'b1;
    endcase
  end

  always_comb begin : p_rd_slot
    rd_slot_d = 32'h0;
    rd_slot_e = 1'b0;
    case (ar_a12[4:0])
      5'h00: rd_slot_d = {15'h0, slot_dup_i[r_slot_idx], 4'h0,
                          slot_fault_i[r_slot_idx], 4'h0,
                          slot_state_i[r_slot_idx]};
      5'h04: rd_slot_d = slot_map_i[r_slot_idx].identity;
      5'h08: rd_slot_d = slot_map_i[r_slot_idx].ram_bytes[31:0];
      5'h0C: rd_slot_d = slot_map_i[r_slot_idx].ram_bytes[63:32];
      5'h10: rd_slot_d = slot_map_i[r_slot_idx].reserved_bytes[31:0];
      5'h14: rd_slot_d = slot_map_i[r_slot_idx].reserved_bytes[63:32];
      default: rd_slot_e = 1'b1;
    endcase
  end

  always_comb begin : p_rd_reg
    rd_reg_d = 32'h0;
    rd_reg_e = 1'b0;
    case (ar_a12[4:0])
      5'h00: rd_reg_d = staged_q[r_reg_idx].base[31:0];
      5'h04: rd_reg_d = staged_q[r_reg_idx].base[63:32];
      5'h08: rd_reg_d = staged_q[r_reg_idx].bytes[31:0];
      5'h0C: rd_reg_d = staged_q[r_reg_idx].bytes[63:32];
      5'h10: rd_reg_d = staged_q[r_reg_idx].offset[31:0];
      5'h14: rd_reg_d = staged_q[r_reg_idx].offset[63:32];
      5'h18: rd_reg_d = {24'h0, staged_q[r_reg_idx].slot};
      5'h1C: rd_reg_d = {29'h0, staged_q[r_reg_idx].write,
                         staged_q[r_reg_idx].read, staged_q[r_reg_idx].valid};
      default: rd_reg_e = 1'b1;
    endcase
  end

  logic [31:0] rd_data;
  logic rd_err;
  assign rd_data = rd_in_global            ? rd_glob_d :
                   (Full && r_slot_ok)     ? rd_slot_d :
                   (Full && r_reg_ok)      ? rd_reg_d  : 32'h0;
  assign rd_err  = rd_in_global            ? rd_glob_e :
                   (Full && r_slot_ok)     ? rd_slot_e :
                   (Full && r_reg_ok)      ? rd_reg_e  : 1'b1;

  // Write decode (H-PT3 parallel global/slot/region legality, zero 12-bit sub).
  logic wr_err;
  int unsigned w_slot;
  wire wr_in_global = (wr_addr[11:8] == 4'h0);
  wire wr_in_slot   = (wr_addr[11:10] == 2'b00) && (wr_addr[9:8] != 2'b00);
  wire wr_in_reg    = (wr_addr[11:10] != 2'b00);
  wire [4:0] w_slot_idx = {(wr_addr[9:8] - 2'd1), wr_addr[7:5]};
  wire [6:0] w_reg_idx  = {(wr_addr[11:10] - 2'd1), wr_addr[9:5]};
  assign w_slot   = int'(w_slot_idx);
  assign w_region = int'(w_reg_idx);

  wire wr_glob_ok = wr_in_global && (
      (wr_addr[7:0] == 8'h14) || (wr_addr[7:0] == 8'h18) ||
      (wr_addr[7:0] == 8'h1C) || (wr_addr[7:0] == 8'h24) ||
      ((wr_addr[7:0] == 8'h20) && RuntimeMap && wr_strb[0] && wr_data[0] &&
       !committed_q && !busy_q));
  wire wr_slot_ok = wr_in_slot && ({27'd0, w_slot_idx} < MaxSticks) && (wr_addr[4:0] == 5'h18);
  wire wr_reg_off_ok = (wr_addr[4:0] == 5'h00) || (wr_addr[4:0] == 5'h04) ||
                       (wr_addr[4:0] == 5'h08) || (wr_addr[4:0] == 5'h0C) ||
                       (wr_addr[4:0] == 5'h10) || (wr_addr[4:0] == 5'h14) ||
                       (wr_addr[4:0] == 5'h18) ||
                       ((wr_addr[4:0] == 5'h1C) && (wr_data[31:8] == 24'h0));
  wire wr_reg_ok  = RuntimeMap && wr_in_reg && ({25'd0, w_reg_idx} < Regions) &&
                    !committed_q && !busy_q && wr_reg_off_ok;
  assign wr_err = (wr_addr[1:0] != 2'b00) || !Full || !(wr_glob_ok || wr_slot_ok || wr_reg_ok);

  wire wr_valid_ev  = wr_go && !wr_err;
  wire wr_commit_ev = wr_valid_ev && (wr_addr == 12'h020);
  wire wr_staged_ev = wr_valid_ev && RuntimeMap && wr_in_reg && (w_region < int'(Regions));

  // H-PT1 Domain 1: AXI-Lite handshake & response skid registers
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_axi_ctrl
    if (!rst_ni) begin
      aw_v <= 1'b0; w_v <= 1'b0; r_v <= 1'b0; b_v <= 1'b0;
      aw_a <= '0; w_d <= '0; w_s <= '0;
      b_resp <= '0; r_resp <= '0; r_data <= '0;
      irq_o <= 1'b0;
    end else begin
      irq_o <= |(irq_pending_q & irq_enable_q);
      if (b_fire) b_v <= 1'b0;
      if (wr_go) begin
        b_v <= 1'b1;
        b_resp <= wr_err ? 2'b10 : 2'b00;
        aw_v <= 1'b0;
        w_v <= 1'b0;
      end else begin
        if (ctrl_req_i.aw_valid && !aw_v) begin
          aw_v <= 1'b1;
          aw_a <= ctrl_req_i.aw.addr[11:0];
        end
        if (ctrl_req_i.w_valid && !w_v) begin
          w_v <= 1'b1;
          w_d <= ctrl_req_i.w.data;
          w_s <= ctrl_req_i.w.strb;
        end
      end
      if (r_fire) r_v <= 1'b0;
      else if (ar_fire) begin
        r_v <= 1'b1;
        r_resp <= (ctrl_req_i.ar.addr[1:0] != 0 || rd_err) ? 2'b10 : 2'b00;
        r_data <= rd_err ? '0 : rd_data;
      end
    end
  end

  // H-PT1 Domain 2: counters, faults, IRQ pending/enable, drain & slot pulses
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_counters_irq
    if (!rst_ni) begin
      faults_q <= '0;
      irq_enable_q <= '0;
      irq_pending_q <= '0;
      drain_token_q <= '0;
      drain_done_q <= '0;
      drain_pending_q <= 1'b0;
      accept_total <= '0;
      retire_total <= '0;
      snapshot_q <= '0;
      refuse_total <= '0;
      complete_total <= '0;
      error_total <= '0;
      slot_quiesce_o <= '0;
      slot_fault_clear_o <= '0;
    end else begin
      accept_total <= accept_total + 33'(txn_accept_i);
      retire_total <= retire_total + 33'(txn_retire_i);
      refuse_total <= refuse_total + 32'(txn_refuse_i);
      complete_total <= complete_total + 32'(txn_retire_i);
      error_total <= error_total + 32'(txn_error_i);
      faults_q <= (faults_q & ~(6'(wr_valid_ev &&
                    wr_addr == 12'h014 ? wr_data[5:0] & s_mask[5:0] : 6'h0)))
                  | fault_set;
      irq_pending_q <= (irq_pending_q & ~(4'(wr_valid_ev &&
                         wr_addr == 12'h01C ? wr_data[3:0] & s_mask[3:0]
                                            : 4'h0))) | pend_set;
      if (wr_valid_ev && wr_addr == 12'h018)
        irq_enable_q <= 4'((irq_enable_q & ~s_mask[3:0]) |
                           (wr_data[3:0] & s_mask[3:0]));
      if (drain_done_ev) begin
        drain_done_q <= drain_token_q;
        drain_pending_q <= 1'b0;
      end
      if (wr_valid_ev && wr_addr == 12'h024) begin
        drain_token_q <= (drain_token_q & ~s_mask) | (wr_data & s_mask);
        drain_pending_q <= 1'b1;
        snapshot_q <= accept_total + 33'(txn_accept_i);
      end
      slot_quiesce_o <= '0;
      slot_fault_clear_o <= '0;
      if (wr_valid_ev && wr_in_slot &&
          wr_addr[4:0] == 5'h18 && w_slot < MaxSticks) begin
        if (s_mask[0] && wr_data[0]) slot_quiesce_o[w_slot] <= 1'b1;
        if (s_mask[0] && wr_data[1]) slot_fault_clear_o[w_slot] <= 1'b1;
      end
    end
  end

  // H-PT1 Domain 3: ~3700-flop staged region table (decoupled from validator FSM)
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_staged_map
    if (!rst_ni) begin
      staged_q <= '0;
    end else if (wr_staged_ev) begin
      case (wr_addr[4:0])
        5'h00: staged_q[w_region].base[31:0] <=
          (staged_q[w_region].base[31:0] & ~s_mask) | (wr_data & s_mask);
        5'h04: staged_q[w_region].base[63:32] <=
          (staged_q[w_region].base[63:32] & ~s_mask) | (wr_data & s_mask);
        5'h08: staged_q[w_region].bytes[31:0] <=
          (staged_q[w_region].bytes[31:0] & ~s_mask) | (wr_data & s_mask);
        5'h0C: staged_q[w_region].bytes[63:32] <=
          (staged_q[w_region].bytes[63:32] & ~s_mask) | (wr_data & s_mask);
        5'h10: staged_q[w_region].offset[31:0] <=
          (staged_q[w_region].offset[31:0] & ~s_mask) | (wr_data & s_mask);
        5'h14: staged_q[w_region].offset[63:32] <=
          (staged_q[w_region].offset[63:32] & ~s_mask) | (wr_data & s_mask);
        5'h18: staged_q[w_region].slot <=
          (staged_q[w_region].slot & ~s_mask[7:0]) | (wr_data[7:0] & s_mask[7:0]);
        5'h1C: if (s_mask[0]) begin
          staged_q[w_region].valid <= wr_data[0];
          staged_q[w_region].read  <= wr_data[1];
          staged_q[w_region].write <= wr_data[2];
        end
        default: ;
      endcase
    end
  end

  // H-PT1 Domain 4: sequential map validator & committed map
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_validator
    if (!rst_ni) begin
      committed_map_q <= '0;
      snap_q <= '0; committed_slots_q <= '0;
      committed_q <= 0; commit_evt_q <= 0; commit_err_q <= 0;
      status_q <= g6lc_storamic_region_pkg::MapOk;
      vstate <= '0; vi <= '0; vj <= '0; vsub <= '0; nreg_q <= '0;
      v_base_end_q <= '0; prev_base_end_q <= '0; v_off_end_q <= '0;
      v_slot_av_q <= '0; v_off_end_j_q <= '0;
      v_slot_ok_q <= 1'b0; v_slot_pres_q <= 1'b0;
    end else begin
      commit_evt_q <= 1'b0;
      commit_err_q <= 1'b0;
      if (wr_commit_ev) begin
        snap_q <= slot_map_i;
        nreg_q <= nreg_c;
        vstate <= 3'd1; vi <= '0; vj <= '0; vsub <= '0;
      end
      // Sequential map validator: one slot, region or pair check per cycle,
      // in map_check's exact priority order. SlotCount/WordBytes are
      // statically legal here (MaxSticks is cfg_legal-bounded, Bytes a power
      // of two) so the pre-step only enforces MapRegionCount.
      case (vstate)
        3'd0: ; // idle
        3'd1: begin // pre: n_regions
          if (nreg_q == 0) begin
            status_q <= g6lc_storamic_region_pkg::MapRegionCount;
            commit_evt_q <= 1; commit_err_q <= 1; vstate <= '0;
          end else begin
            vstate <= 3'd2; vi <= '0; vsub <= '0; vj <= '0;
          end
        end
        3'd2: begin // slot field + duplicate checks (slot vi, dup index vj)
          if (!snap_q[vi].present) begin
            if (5'(vi + 1) == 5'(MaxSticks)) begin
              vstate <= 3'd3; vi <= '0;
            end else vi <= vi + 1;
            vsub <= '0; vj <= '0;
          end else if (!vsub) begin
            if (snap_q[vi].reserved_bytes > snap_q[vi].ram_bytes) begin
              status_q <= g6lc_storamic_region_pkg::MapReservation;
              commit_evt_q <= 1; commit_err_q <= 1; vstate <= '0;
            end else if (snap_q[vi].identity == '0) begin
              status_q <= g6lc_storamic_region_pkg::MapIdentityZero;
              commit_evt_q <= 1; commit_err_q <= 1; vstate <= '0;
            end else if (vi == 0) begin
              if (5'(MaxSticks) == 5'd1) begin
                vstate <= 3'd3; vi <= '0;
              end else vi <= vi + 1;
            end else begin
              vsub <= 1'b1; vj <= '0;
            end
          end else begin
            if (snap_q[vj].present &&
                snap_q[vj].identity == snap_q[vi].identity) begin
              status_q <= g6lc_storamic_region_pkg::MapIdentityDuplicate;
              commit_evt_q <= 1; commit_err_q <= 1; vstate <= '0;
            end else if (5'(vj + 1) == vi) begin
              if (5'(vi + 1) == 5'(MaxSticks)) begin
                vstate <= 3'd3; vi <= '0;
              end else vi <= vi + 1;
              vsub <= '0; vj <= '0;
            end else vj <= vj + 1;
          end
        end
        3'd3: begin // single-region checks for staged_q[vi], 2-substep pipelined in exact doc order
          if (!vsub) begin
            if (!staged_q[vi].valid) begin
              status_q <= g6lc_storamic_region_pkg::MapRegionInvalid;
              commit_evt_q <= 1; commit_err_q <= 1; vstate <= '0;
            end else if (staged_q[vi].bytes == '0) begin
              status_q <= g6lc_storamic_region_pkg::MapRegionEmpty;
              commit_evt_q <= 1; commit_err_q <= 1; vstate <= '0;
            end else if (((staged_q[vi].base | staged_q[vi].bytes |
                           staged_q[vi].offset) &
                          64'((DataWidth / 8) - 1)) != 0) begin
              status_q <= g6lc_storamic_region_pkg::MapRegionAlign;
              commit_evt_q <= 1; commit_err_q <= 1; vstate <= '0;
            end else begin
              v_base_end_q  <= {1'b0, staged_q[vi].base} + {1'b0, staged_q[vi].bytes};
              v_off_end_q   <= {1'b0, staged_q[vi].offset} + {1'b0, staged_q[vi].bytes};
              v_slot_ok_q   <= (int'(staged_q[vi].slot) < int'(MaxSticks));
              v_slot_pres_q <= (int'(staged_q[vi].slot) < int'(MaxSticks)) ?
                               snap_q[staged_q[vi].slot].present : 1'b0;
              v_slot_av_q   <= (int'(staged_q[vi].slot) < int'(MaxSticks)) ?
                               ({1'b0, snap_q[staged_q[vi].slot].ram_bytes} -
                                {1'b0, snap_q[staged_q[vi].slot].reserved_bytes}) : 65'h0;
              vsub <= 1'b1;
            end
          end else begin
            if (v_base_end_q[64] && (|v_base_end_q[63:0])) begin
              status_q <= g6lc_storamic_region_pkg::MapRegionOverflow;
              commit_evt_q <= 1; commit_err_q <= 1; vstate <= '0;
            end else if ((vi != 0) && ({1'b0, staged_q[vi].base} < prev_base_end_q)) begin
              status_q <= g6lc_storamic_region_pkg::MapRegionOrder;
              commit_evt_q <= 1; commit_err_q <= 1; vstate <= '0;
            end else if (!v_slot_ok_q) begin
              status_q <= g6lc_storamic_region_pkg::MapSlotIndex;
              commit_evt_q <= 1; commit_err_q <= 1; vstate <= '0;
            end else if (!v_slot_pres_q) begin
              status_q <= g6lc_storamic_region_pkg::MapSlotAbsent;
              commit_evt_q <= 1; commit_err_q <= 1; vstate <= '0;
            end else if (!staged_q[vi].read && !staged_q[vi].write) begin
              status_q <= g6lc_storamic_region_pkg::MapPermission;
              commit_evt_q <= 1; commit_err_q <= 1; vstate <= '0;
            end else if (v_off_end_q > v_slot_av_q) begin
              status_q <= g6lc_storamic_region_pkg::MapBackingExtent;
              commit_evt_q <= 1; commit_err_q <= 1; vstate <= '0;
            end else begin
              prev_base_end_q <= v_base_end_q;
              vsub <= 1'b0;
              if (5'(vi + 1) == nreg_q) begin
                vstate <= (nreg_q == 5'd1) ? 3'd5 : 3'd4; vi <= '0; vj <= 5'd1;
              end else vi <= vi + 1;
            end
          end
        end
        3'd4: begin // region pair alias checks (vi, vj), 2-substep pipelined
          if (!vsub) begin
            v_off_end_q   <= {1'b0, staged_q[vi].offset + staged_q[vi].bytes};
            v_off_end_j_q <= staged_q[vj].offset + staged_q[vj].bytes;
            vsub <= 1'b1;
          end else begin
            if (staged_q[vi].slot == staged_q[vj].slot &&
                staged_q[vi].offset < v_off_end_j_q &&
                staged_q[vj].offset < v_off_end_q[63:0]) begin
              status_q <= g6lc_storamic_region_pkg::MapBackingAlias;
              commit_evt_q <= 1; commit_err_q <= 1; vstate <= '0;
            end else begin
              vsub <= 1'b0;
              if (5'(vj + 1) == nreg_q) begin
                if (5'(vi + 2) == nreg_q) vstate <= 3'd5;
                else begin
                  vi <= vi + 1; vj <= vi + 5'd2;
                end
              end else vj <= vj + 1;
            end
          end
        end
        3'd5: begin // commit MapOk with snapshot identities
          status_q <= g6lc_storamic_region_pkg::MapOk;
          commit_evt_q <= 1; commit_err_q <= 0;
          committed_q <= 1; committed_slots_q <= snap_q;
          for (int k = 0; k < g6lc_storamic_region_pkg::MaxRegions; k++) begin
            committed_map_q[k] <= (k < int'(nreg_q)) ? staged_q[k] : '0;
            if (k < int'(nreg_q))
              committed_map_q[k].slot_identity <=
                  snap_q[staged_q[k].slot].identity;
          end
          vstate <= '0;
        end
        default: vstate <= '0;
      endcase
    end
  end

  assign ctrl_resp_o.aw_ready = !aw_v && !b_v;
  assign ctrl_resp_o.w_ready = !w_v && !b_v;
  assign ctrl_resp_o.b.resp = b_resp;
  assign ctrl_resp_o.b_valid = b_v;
  assign ctrl_resp_o.ar_ready = !r_v;
  assign ctrl_resp_o.r.data = r_data;
  assign ctrl_resp_o.r.resp = r_resp;
  assign ctrl_resp_o.r_valid = r_v;
endmodule
