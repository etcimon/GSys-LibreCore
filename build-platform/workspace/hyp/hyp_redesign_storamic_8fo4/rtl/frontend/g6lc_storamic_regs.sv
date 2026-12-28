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
    logic strb_a;
    assign strb_a = w_v ? w_s[sb] : ctrl_req_i.w.strb[sb];
    assign s_mask[sb*8 +: 8] = {8{strb_a}};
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
  assign rd_err = rd_in_global        ? rd_glob_e :
                  (Full && r_slot_ok) ? rd_slot_e :
                  (Full && r_reg_ok)  ? rd_reg_e  : 1'b1;
  for (genvar b = 0; b < 4; b++) begin : gen_rd_mux_b
    logic g_b, s_b, r_b;
    assign g_b = rd_in_global            && !rd_glob_e;
    assign s_b = !rd_in_global && Full && r_slot_ok && !rd_slot_e;
    assign r_b = !rd_in_global && !(Full && r_slot_ok) && Full && r_reg_ok && !rd_reg_e;
    assign rd_data[b*8 +: 8] = ({8{g_b}} & rd_glob_d[b*8 +: 8]) |
                               ({8{s_b}} & rd_slot_d[b*8 +: 8]) |
                               ({8{r_b}} & rd_reg_d[b*8 +: 8]);
  end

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

  // H-PT1 Domain 1: AXI-Lite handshake & response skid registers (byte-sliced r_data)
  wire rd_final_err = (ctrl_req_i.ar.addr[1:0] != 2'b00) || rd_err;
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_axi_ctrl
    if (!rst_ni) begin
      aw_v <= 1'b0; w_v <= 1'b0; r_v <= 1'b0; b_v <= 1'b0;
      aw_a <= '0; w_d <= '0; w_s <= '0;
      b_resp <= '0; r_resp <= '0;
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
        r_v    <= 1'b1;
        r_resp <= rd_final_err ? 2'b10 : 2'b00;
      end
    end
  end
  for (genvar b = 0; b < 4; b++) begin : gen_regs_rdata_b
    logic af_b, re_b;
    assign af_b = !r_fire && ar_fire;
    assign re_b = rd_err;
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_rd_b
      if (!rst_ni)   r_data[b*8 +: 8] <= '0;
      else if (af_b) r_data[b*8 +: 8] <= re_b ? 8'h00 : rd_data[b*8 +: 8];
    end
  end

  wire [32:0] accept_next_w = accept_total + 33'(txn_accept_i);
  for (genvar sb = 0; sb < 5; sb++) begin : gen_snap_b
    localparam int unsigned LO = sb * 8;
    localparam int unsigned HI = ((LO + 7) < 33) ? (LO + 7) : 32;
    logic sn_we_b;
    assign sn_we_b = wr_valid_ev && (wr_addr == 12'h024);
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_sn_b
      if (!rst_ni)      snapshot_q[HI:LO] <= '0;
      else if (sn_we_b) snapshot_q[HI:LO] <= accept_next_w[HI:LO];
    end
  end

  // H-PT1 Domain 2: counters, faults, IRQ pending/enable, drain & slot pulses
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_counters_irq
    if (!rst_ni) begin
      faults_q <= '0;
      irq_enable_q <= '0;
      irq_pending_q <= '0;
      drain_done_q <= '0;
      drain_pending_q <= 1'b0;
      accept_total <= '0;
      retire_total <= '0;
      refuse_total <= '0;
      complete_total <= '0;
      error_total <= '0;
      slot_quiesce_o <= '0;
      slot_fault_clear_o <= '0;
    end else begin
      accept_total <= accept_next_w;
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
        drain_pending_q <= 1'b1;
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

  // H-PT2 stationary per-region staged_q flops with per-row byte enables (`wr_strb`)!
  for (genvar ri = 0; ri < MR; ri++) begin : gen_staged_row
    if (ri < Regions) begin : gen_live_reg
      wire row_we = wr_staged_ev && (w_reg_idx == 7'(ri));
      for (genvar sb = 0; sb < 4; sb++) begin : gen_stg_b
        wire b_en = row_we && wr_strb[sb];
        always_ff @(posedge clk_i or negedge rst_ni) begin : p_stg_r_b
          if (!rst_ni) begin
            staged_q[ri].base[sb*8 +: 8]       <= '0;
            staged_q[ri].base[32 + sb*8 +: 8]  <= '0;
            staged_q[ri].bytes[sb*8 +: 8]      <= '0;
            staged_q[ri].bytes[32 + sb*8 +: 8] <= '0;
            staged_q[ri].offset[sb*8 +: 8]     <= '0;
            staged_q[ri].offset[32 + sb*8 +: 8]<= '0;
          end else if (b_en) begin
            case (wr_addr[4:0])
              5'h00: staged_q[ri].base[sb*8 +: 8]        <= wr_data[sb*8 +: 8];
              5'h04: staged_q[ri].base[32 + sb*8 +: 8]   <= wr_data[sb*8 +: 8];
              5'h08: staged_q[ri].bytes[sb*8 +: 8]       <= wr_data[sb*8 +: 8];
              5'h0C: staged_q[ri].bytes[32 + sb*8 +: 8]  <= wr_data[sb*8 +: 8];
              5'h10: staged_q[ri].offset[sb*8 +: 8]      <= wr_data[sb*8 +: 8];
              5'h14: staged_q[ri].offset[32 + sb*8 +: 8] <= wr_data[sb*8 +: 8];
              default: ;
            endcase
          end
        end
      end
      wire b0_en = row_we && wr_strb[0];
      always_ff @(posedge clk_i or negedge rst_ni) begin : p_stg_r_meta
        if (!rst_ni) begin
          staged_q[ri].slot          <= '0;
          staged_q[ri].slot_identity <= '0;
          staged_q[ri].valid         <= 1'b0;
          staged_q[ri].read          <= 1'b0;
          staged_q[ri].write         <= 1'b0;
        end else if (b0_en) begin
          if (wr_addr[4:0] == 5'h18) staged_q[ri].slot <= wr_data[7:0];
          if (wr_addr[4:0] == 5'h1C) begin
            staged_q[ri].valid <= wr_data[0];
            staged_q[ri].read  <= wr_data[1];
            staged_q[ri].write <= wr_data[2];
          end
        end
      end
    end else begin : gen_pad_reg
      always_ff @(posedge clk_i or negedge rst_ni) begin : p_stg_pad
        if (!rst_ni) staged_q[ri] <= '0;
      end
    end
  end

  localparam int unsigned MS_LIM = g6lc_storamic_cfg_pkg::MaxSupportedSticks;
  logic [64:0] snap_avail_q [MS_LIM];
  logic [MS_LIM-1:0] snap_id_z_q;
  for (genvar s = 0; s < MS_LIM; s++) begin : gen_snap_avail
    if (s < MaxSticks) begin : gen_sa_live
      always_ff @(posedge clk_i or negedge rst_ni) begin : p_sa
        if (!rst_ni) begin
          snap_avail_q[s] <= '0;
          snap_id_z_q[s]  <= 1'b1;
        end else if (wr_commit_ev) begin
          snap_avail_q[s] <= {1'b0, slot_map_i[s].ram_bytes} - {1'b0, slot_map_i[s].reserved_bytes};
          snap_id_z_q[s]  <= (slot_map_i[s].identity[15:0] == 16'h0) && (slot_map_i[s].identity[31:16] == 16'h0);
        end
      end
    end else begin : gen_sa_pad
      always_ff @(posedge clk_i or negedge rst_ni) begin : p_sa_pad
        if (!rst_ni) begin
          snap_avail_q[s] <= '0;
          snap_id_z_q[s]  <= 1'b1;
        end
      end
    end
  end

  // One-hot gathers for `vstate == 3'd2` slot checks (eliminates 1700-bit dynamic
  // `snap_q[vi]` / `snap_q[vj]` mux + 64-bit `reserved_bytes > ram_bytes` compare!).
  logic [MaxSticks-1:0] s2_vi_p, s2_vi_rb, s2_vi_iz, s2_vj_p;
  for (genvar s = 0; s < MaxSticks; s++) begin : gen_s2_flags
    assign s2_vi_p[s]  = (vi == 5'(s)) & snap_q[s].present;
    assign s2_vi_rb[s] = (vi == 5'(s)) & snap_avail_q[s][64];
    assign s2_vi_iz[s] = (vi == 5'(s)) & snap_id_z_q[s];
    assign s2_vj_p[s]  = (vj == 5'(s)) & snap_q[s].present;
  end
  wire s2_vi_pres   = |s2_vi_p;
  wire s2_vi_resbad = |s2_vi_rb;
  wire s2_vi_idzero = |s2_vi_iz;
  wire s2_vj_pres   = |s2_vj_p;

  logic [31:0] s2_vi_id, s2_vj_id;
  for (genvar b = 0; b < 32; b++) begin : gen_s2_id_col
    logic [MaxSticks-1:0] ic, jc;
    for (genvar s = 0; s < MaxSticks; s++) begin : gen_s
      assign ic[s] = (vi == 5'(s)) & snap_q[s].identity[b];
      assign jc[s] = (vj == 5'(s)) & snap_q[s].identity[b];
    end
    assign s2_vi_id[b] = |ic;
    assign s2_vj_id[b] = |jc;
  end
  wire s2_id_dup = s2_vj_pres && (s2_vj_id[15:0] == s2_vi_id[15:0]) && (s2_vj_id[31:16] == s2_vi_id[31:16]);

  // Per-field one-hot gathers (eliminates 235-bit whole-struct `stg_vi_bits` node!)
  logic [63:0] vi_base_w, vi_bytes_w, vi_off_w, vj_bytes_w, vj_off_w;
  logic [7:0]  vi_slot_w, vj_slot_w;
  logic        vi_val_w, vi_rd_w, vi_wr_w;

  for (genvar bg = 0; bg < 8; bg++) begin : gen_vi_f64
    logic [Regions-1:0] vi_oh_b, vj_oh_b;
    for (genvar ri = 0; ri < Regions; ri++) begin : gen_oh
      assign vi_oh_b[ri] = (vi == 5'(ri));
      assign vj_oh_b[ri] = (vj == 5'(ri));
    end
    for (genvar b = bg*8; b < bg*8 + 8; b++) begin : gen_b
      logic [Regions-1:0] ba_c, by_c, of_c, jby_c, jof_c;
      for (genvar ri = 0; ri < Regions; ri++) begin : gen_r
        assign ba_c[ri]  = vi_oh_b[ri] & staged_q[ri].base[b];
        assign by_c[ri]  = vi_oh_b[ri] & staged_q[ri].bytes[b];
        assign of_c[ri]  = vi_oh_b[ri] & staged_q[ri].offset[b];
        assign jby_c[ri] = vj_oh_b[ri] & staged_q[ri].bytes[b];
        assign jof_c[ri] = vj_oh_b[ri] & staged_q[ri].offset[b];
      end
      assign vi_base_w[b]  = |ba_c;
      assign vi_bytes_w[b] = |by_c;
      assign vi_off_w[b]   = |of_c;
      assign vj_bytes_w[b] = |jby_c;
      assign vj_off_w[b]   = |jof_c;
    end
  end
  for (genvar b = 0; b < 8; b++) begin : gen_vi_slot_b
    logic [Regions-1:0] ic, jc;
    for (genvar ri = 0; ri < Regions; ri++) begin : gen_r
      assign ic[ri] = (vi == 5'(ri)) & staged_q[ri].slot[b];
      assign jc[ri] = (vj == 5'(ri)) & staged_q[ri].slot[b];
    end
    assign vi_slot_w[b] = |ic;
    assign vj_slot_w[b] = |jc;
  end
  logic [Regions-1:0] vv_c, vr_c, vw_c;
  for (genvar ri = 0; ri < Regions; ri++) begin : gen_vi_fl
    assign vv_c[ri] = (vi == 5'(ri)) & staged_q[ri].valid;
    assign vr_c[ri] = (vi == 5'(ri)) & staged_q[ri].read;
    assign vw_c[ri] = (vi == 5'(ri)) & staged_q[ri].write;
  end
  assign vi_val_w = |vv_c;
  assign vi_rd_w  = |vr_c;
  assign vi_wr_w  = |vw_c;

  logic [MaxSticks-1:0] sl_pres_col;
  for (genvar s = 0; s < MaxSticks; s++) begin : gen_sl_pres
    assign sl_pres_col[s] = (vi_slot_w == 8'(s)) & snap_q[s].present;
  end
  wire vi_slot_pres_w = |sl_pres_col;
  logic [64:0] vi_slot_av_w;
  for (genvar bg = 0; bg < 9; bg++) begin : gen_slav_bg
    localparam int unsigned G_LO = bg * 8;
    localparam int unsigned G_HI = ((G_LO + 7) < 65) ? (G_LO + 7) : 64;
    logic [MaxSticks-1:0] sl_oh_g;
    for (genvar s = 0; s < MaxSticks; s++) begin : gen_soh
      assign sl_oh_g[s] = (vi_slot_w == 8'(s));
    end
    for (genvar b = G_LO; b <= G_HI; b++) begin : gen_b
      logic [MaxSticks-1:0] ac;
      for (genvar s = 0; s < MaxSticks; s++) begin : gen_s
        assign ac[s] = sl_oh_g[s] & snap_avail_q[s][b];
      end
      assign vi_slot_av_w[b] = |ac;
    end
  end

  // H-PT1 + A146: isolate 324-bit validator arithmetic flops (`v_base_end_q`,
  // `prev_base_end_q`, `v_off_end_q`, `v_slot_av_q`, `v_off_end_j_q`) into byte-sliced owners!
  wire vi_bytes_z    = (vi_bytes_w[31:0] == 32'd0) && (vi_bytes_w[63:32] == 32'd0);
  wire vi_align_bad  = (((vi_base_w[7:0] | vi_bytes_w[7:0] | vi_off_w[7:0]) &
                         8'((DataWidth / 8) - 1)) != 8'd0);
  wire v3_sub0_ok    = (vstate == 3'd3) && !vsub && vi_val_w && !vi_bytes_z && !vi_align_bad;
  wire v4_sub0_en    = (vstate == 3'd4) && !vsub;
  wire v3_sub1_ok    = (vstate == 3'd3) && vsub &&
                       !(v_base_end_q[64] && ((|v_base_end_q[31:0]) || (|v_base_end_q[63:32]))) &&
                       !((vi != 5'd0) && ({1'b0, vi_base_w} < prev_base_end_q)) &&
                       v_slot_ok_q && v_slot_pres_q && (vi_rd_w || vi_wr_w) &&
                       !(v_off_end_q > v_slot_av_q);
  wire [64:0] vi_base_end_c = {1'b0, vi_base_w} + {1'b0, vi_bytes_w};
  wire [64:0] vi_off_end_c  = {1'b0, vi_off_w}  + {1'b0, vi_bytes_w};
  wire [63:0] vj_off_end_c  = vj_off_w + vj_bytes_w;

  for (genvar bg = 0; bg < 9; bg++) begin : gen_val65_b
    localparam int unsigned LO = bg * 8;
    localparam int unsigned HI = ((LO + 7) < 65) ? (LO + 7) : 64;
    logic s30_b, s40_b, s31_b;
    assign s30_b = v3_sub0_ok;
    assign s40_b = v4_sub0_en;
    assign s31_b = v3_sub1_ok;
    wire [HI-LO:0] oe4_slice = (bg == 8) ? 1'b0 : vi_off_end_c[HI:LO];
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_v65_b
      if (!rst_ni) begin
        v_base_end_q[HI:LO]    <= '0;
        prev_base_end_q[HI:LO] <= '0;
        v_off_end_q[HI:LO]     <= '0;
        v_slot_av_q[HI:LO]     <= '0;
      end else begin
        if (s30_b) begin
          v_base_end_q[HI:LO] <= vi_base_end_c[HI:LO];
          v_off_end_q[HI:LO]  <= vi_off_end_c[HI:LO];
          v_slot_av_q[HI:LO]  <= vi_slot_av_w[HI:LO];
        end else if (s40_b) begin
          v_off_end_q[HI:LO]  <= oe4_slice;
        end
        if (s31_b) prev_base_end_q[HI:LO] <= v_base_end_q[HI:LO];
      end
    end
  end
  for (genvar bg = 0; bg < 8; bg++) begin : gen_val64_b
    logic s40_b;
    assign s40_b = v4_sub0_en;
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_vj_b
      if (!rst_ni)    v_off_end_j_q[bg*8 +: 8] <= '0;
      else if (s40_b) v_off_end_j_q[bg*8 +: 8] <= vj_off_end_c[bg*8 +: 8];
    end
  end

  // H-PT1 Domain 4a: isolated 5400-flop `snap_q`, `committed_slots_q`, `committed_map_q`
  // (removes 5400-flop broadcast from `p_validator`!)
  wire map_commit_ok_ev = (vstate == 3'd5);
  for (genvar s = 0; s < MS_LIM; s++) begin : gen_snap_commit_slots
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_sn_s
      if (!rst_ni) begin
        snap_q[s]            <= '0;
        committed_slots_q[s] <= '0;
      end else begin
        if (wr_commit_ev)     snap_q[s]            <= slot_map_i[s];
        if (map_commit_ok_ev) committed_slots_q[s] <= snap_q[s];
      end
    end
  end
  for (genvar k = 0; k < MR; k++) begin : gen_commit_map_row
    logic [31:0] k_slot_id;
    for (genvar b = 0; b < 32; b++) begin : gen_ksid_b
      logic [MaxSticks-1:0] ic;
      for (genvar s = 0; s < MaxSticks; s++) begin : gen_s
        assign ic[s] = (staged_q[k].slot == 8'(s)) & snap_q[s].identity[b];
      end
      assign k_slot_id[b] = |ic;
    end
    wire k_live = (5'(k) < nreg_q);
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_cm_k
      if (!rst_ni) begin
        committed_map_q[k] <= '0;
      end else if (map_commit_ok_ev) begin
        if (k_live) begin
          committed_map_q[k]               <= staged_q[k];
          committed_map_q[k].slot_identity <= k_slot_id;
        end else begin
          committed_map_q[k] <= '0;
        end
      end
    end
  end

  // H-PT1 Domain 4b: 3 direct `always_ff` owners (`p_val_fsm`, `p_val_idx`, `p_val_st`)
  // — zero `always_comb` intermediate `_d` bundle, <=17.5 FO4 on all paths!
  wire vi_last_stick = (5'(vi + 5'd1) == 5'(MaxSticks));
  wire vj_eq_vi_m1   = (5'(vj + 5'd1) == vi);
  wire vi_last_reg   = (5'(vi + 5'd1) == nreg_q);
  wire vj_last_reg   = (5'(vj + 5'd1) == nreg_q);
  wire vi_penult_reg = (5'(vi + 5'd2) == nreg_q);
  wire v3_ovf_bad    = v_base_end_q[64] && ((|v_base_end_q[31:0]) || (|v_base_end_q[63:32]));
  wire v3_ord_bad    = (vi != 5'd0) && ({1'b0, vi_base_w} < prev_base_end_q);
  wire v3_perm_bad   = !vi_rd_w && !vi_wr_w;
  wire v3_ext_bad    = (v_off_end_q > v_slot_av_q);
  wire v4_alias_bad  = (vi_slot_w == vj_slot_w) && (vi_off_w < v_off_end_j_q) && (vj_off_w < v_off_end_q[63:0]);

  wire v2_err_s0 = s2_vi_pres && !vsub && (s2_vi_resbad || s2_vi_idzero);
  wire v2_err_s1 = s2_vi_pres &&  vsub && s2_id_dup;
  wire v3_err_s0 = !vsub && (!vi_val_w || vi_bytes_z || vi_align_bad);
  wire v3_err_s1 =  vsub && (v3_ovf_bad || v3_ord_bad || !v_slot_ok_q || !v_slot_pres_q || v3_perm_bad || v3_ext_bad);
  wire v4_err_s1 =  vsub && v4_alias_bad;

  wire any_val_err = ((vstate == 3'd1) && (nreg_q == 5'd0)) ||
                     ((vstate == 3'd2) && (v2_err_s0 || v2_err_s1)) ||
                     ((vstate == 3'd3) && (v3_err_s0 || v3_err_s1)) ||
                     ((vstate == 3'd4) && v4_err_s1);

  wire v2_slot_done = !s2_vi_pres || (!vsub && (vi == 5'd0)) || (vsub && vj_eq_vi_m1);
  wire v2_to_s3     = !(v2_err_s0 || v2_err_s1) && v2_slot_done && vi_last_stick;
  wire v2_set_sub   = !(v2_err_s0 || v2_err_s1) && s2_vi_pres && !vsub && (vi != 5'd0);
  wire v2_clr_sub   = !(v2_err_s0 || v2_err_s1) && (!s2_vi_pres || (vsub && vj_eq_vi_m1));

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_val_fsm
    if (!rst_ni) begin
      vstate <= '0; vsub <= 1'b0; committed_q <= 1'b0;
      commit_evt_q <= 1'b0; commit_err_q <= 1'b0;
    end else begin
      commit_evt_q <= any_val_err || (vstate == 3'd5);
      commit_err_q <= any_val_err;
      if (vstate == 3'd5) committed_q <= 1'b1;

      if (wr_commit_ev && (vstate == 3'd0)) begin
        vstate <= 3'd1; vsub <= 1'b0;
      end else unique case (vstate)
        3'd0: ;
        3'd1: begin
          vsub   <= 1'b0;
          vstate <= (nreg_q == 5'd0) ? 3'd0 : 3'd2;
        end
        3'd2: begin
          if (v2_err_s0 || v2_err_s1) vstate <= 3'd0;
          else if (v2_to_s3)          vstate <= 3'd3;
          if (v2_set_sub)             vsub   <= 1'b1;
          else if (v2_clr_sub)        vsub   <= 1'b0;
        end
        3'd3: begin
          if (v3_err_s0 || v3_err_s1) vstate <= 3'd0;
          else if (!vsub) vsub <= 1'b1;
          else begin
            vsub <= 1'b0;
            if (vi_last_reg) vstate <= (nreg_q == 5'd1) ? 3'd5 : 3'd4;
          end
        end
        3'd4: begin
          if (v4_err_s1) vstate <= 3'd0;
          else if (!vsub) vsub <= 1'b1;
          else begin
            vsub <= 1'b0;
            if (vj_last_reg && vi_penult_reg) vstate <= 3'd5;
          end
        end
        3'd5: vstate <= 3'd0;
        default: vstate <= 3'd0;
      endcase
    end
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_val_idx
    if (!rst_ni) begin
      vi <= '0; vj <= '0; nreg_q <= '0;
    end else begin
      if (wr_commit_ev) begin
        nreg_q <= nreg_c; vi <= '0; vj <= '0;
      end else unique case (vstate)
        3'd1: if (nreg_q != 5'd0) begin vi <= '0; vj <= '0; end
        3'd2: begin
          if (!s2_vi_pres) begin
            vj <= '0;
            vi <= vi_last_stick ? '0 : (vi + 5'd1);
          end else if (!vsub && !(s2_vi_resbad || s2_vi_idzero)) begin
            if (vi == 5'd0) begin
              if (5'(MaxSticks) == 5'd1) vi <= '0;
              else                       vi <= vi + 5'd1;
            end else vj <= '0;
          end else if (vsub && !s2_id_dup) begin
            if (vj_eq_vi_m1) begin
              vj <= '0;
              vi <= vi_last_stick ? '0 : (vi + 5'd1);
            end else vj <= vj + 5'd1;
          end
        end
        3'd3: if (vsub && !v3_err_s1) begin
          if (vi_last_reg) begin vi <= '0; vj <= 5'd1; end
          else vi <= vi + 5'd1;
        end
        3'd4: if (vsub && !v4_alias_bad) begin
          if (vj_last_reg) begin
            if (!vi_penult_reg) begin vi <= vi + 5'd1; vj <= vi + 5'd2; end
          end else vj <= vj + 5'd1;
        end
        default: ;
      endcase
    end
  end

  // Flat one-hot status code per validator state (<12 FO4!)
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_val_st
    if (!rst_ni) begin
      status_q      <= g6lc_storamic_region_pkg::MapOk;
      v_slot_ok_q   <= 1'b0;
      v_slot_pres_q <= 1'b0;
    end else begin
      if (v3_sub0_ok) begin
        v_slot_ok_q   <= (int'(vi_slot_w) < int'(MaxSticks));
        v_slot_pres_q <= vi_slot_pres_w;
      end
      unique case (vstate)
        3'd1: if (nreg_q == 5'd0) status_q <= g6lc_storamic_region_pkg::MapRegionCount;
        3'd2: if (s2_vi_pres) begin
          if (!vsub) begin
            if (s2_vi_resbad)      status_q <= g6lc_storamic_region_pkg::MapReservation;
            else if (s2_vi_idzero) status_q <= g6lc_storamic_region_pkg::MapIdentityZero;
          end else if (s2_id_dup)  status_q <= g6lc_storamic_region_pkg::MapIdentityDuplicate;
        end
        3'd3: if (!vsub) begin
          if (!vi_val_w)          status_q <= g6lc_storamic_region_pkg::MapRegionInvalid;
          else if (vi_bytes_z)    status_q <= g6lc_storamic_region_pkg::MapRegionEmpty;
          else if (vi_align_bad)  status_q <= g6lc_storamic_region_pkg::MapRegionAlign;
        end else if (v3_err_s1) begin
          if (v3_ovf_bad)         status_q <= g6lc_storamic_region_pkg::MapRegionOverflow;
          else if (v3_ord_bad)    status_q <= g6lc_storamic_region_pkg::MapRegionOrder;
          else if (!v_slot_ok_q)  status_q <= g6lc_storamic_region_pkg::MapSlotIndex;
          else if (!v_slot_pres_q)status_q <= g6lc_storamic_region_pkg::MapSlotAbsent;
          else if (v3_perm_bad)   status_q <= g6lc_storamic_region_pkg::MapPermission;
          else                    status_q <= g6lc_storamic_region_pkg::MapBackingExtent;
        end
        3'd4: if (v4_err_s1) status_q <= g6lc_storamic_region_pkg::MapBackingAlias;
        3'd5:                status_q <= g6lc_storamic_region_pkg::MapOk;
        default: ;
      endcase
    end
  end

  for (genvar sb = 0; sb < 4; sb++) begin : gen_dtoken_b
    logic dt_we_b;
    assign dt_we_b = wr_valid_ev && (wr_addr == 12'h024) && wr_strb[sb];
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_dt_b
      if (!rst_ni)      drain_token_q[sb*8 +: 8] <= '0;
      else if (dt_we_b) drain_token_q[sb*8 +: 8] <= wr_data[sb*8 +: 8];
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
