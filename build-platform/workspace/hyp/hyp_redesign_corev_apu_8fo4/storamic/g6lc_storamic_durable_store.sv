// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial

// ST-018 slice: commit-boundary DURABLE-SEMANTICS model of a flash chip for
// the native virtio-blk store seam (st_*).
module g6lc_storamic_durable_store #(
  parameter int unsigned NumWords = 8192,       // 64 KiB = 128 sectors
  parameter int unsigned StageEntries = 8,
  parameter int unsigned RspCycles = 0,         // interface response stretch
  parameter int unsigned CommitCycles = 1       // media program time per entry
) (
  input logic clk_i,
  input logic rst_ni,
  input logic power_cut_i,
  output logic idle_o, drained_o,
  input logic st_req_i,
  output logic st_gnt_o,
  input logic st_we_i,
  input logic [63:0] st_addr_i,                 // byte offset, 8-aligned
  input logic [63:0] st_wdata_i,
  input logic [7:0] st_be_i,
  output logic st_rvalid_o,
  output logic [63:0] st_rdata_o,
  output logic st_err_o,
  input logic st_flush_req_i,
  output logic st_flush_ack_o,
  output logic st_flush_err_o,
  input logic save_i,
  output logic save_done_o,
  output logic [31:0] cut_count_o,
  output logic [31:0] commit_gen_o,
  output logic [31:0] journal_gen_o,
  output logic [31:0] journal_id_o,
  input  logic [31:0] unlock_key_i,
  input  logic        restore_i,
  output logic        restore_done_o
);
  localparam int unsigned AW = NumWords > 1 ? $clog2(NumWords) : 1;
  localparam int unsigned EW = StageEntries > 1 ? $clog2(StageEntries) : 1;

  // pragma translate_off
  initial begin
    if (NumWords == 0 || StageEntries == 0 ||
        CommitCycles == 0 || CommitCycles > 65536)
      $fatal(1, "STORAMIC_DSTORE_PARAM");
  end
  // pragma translate_on

  // H-RL3 power-of-two fast range check (zero 64-bit magnitude comparator for 2^k NumWords).
  localparam bit WordsPow2 = (NumWords & (NumWords - 1)) == 0;
  logic in_range;
  if (WordsPow2 && ((AW + 3) < 64)) begin : gen_inrange_pow2
    localparam int unsigned HI_W = 64 - (AW + 3);
    localparam int unsigned N_C  = (HI_W + 15) / 16;
    wire [N_C-1:0] hi_nz;
    for (genvar gc = 0; gc < N_C; gc++) begin : gen_hi_nz
      localparam int unsigned LO = (AW + 3) + gc * 16;
      localparam int unsigned HI = ((LO + 15) < 64) ? (LO + 15) : 63;
      assign hi_nz[gc] = |st_addr_i[HI:LO];
    end
    assign in_range = (st_addr_i[2:0] == 3'b000) && !(|hi_nz);
  end else begin : gen_inrange_gen
    assign in_range = (st_addr_i[2:0] == 3'b000) && ((st_addr_i >> 3) < 64'(NumWords));
  end

  logic [StageEntries-1:0] stage_v_q;
  logic [AW-1:0] stage_addr_q [StageEntries];
  logic [63:0]   stage_data_q [StageEntries];
  logic [7:0]    stage_be_q   [StageEntries];
  logic [EW-1:0] head_q, tail_q;
  logic [EW:0]   count_q;

  // H-PT2 direct one-hot CAM match + per-bit column OR gathers (eliminates
  // binary `merge_idx` encode-decode round-trip and wide dynamic `[head_q]` mux).
  logic [StageEntries-1:0] stg_match, head_oh, tail_oh;
  logic                    merge_hit, stage_rd_hit;
  logic [63:0]             stage_rd_data, head_data_w;
  logic [7:0]              stage_rd_be, head_be_w;
  logic [AW-1:0]           head_addr_w;

  for (genvar i = 0; i < StageEntries; i++) begin : gen_stg_oh
    assign stg_match[i] = stage_v_q[i] && (stage_addr_q[i] == st_addr_i[AW+2:3]);
    assign head_oh[i]   = (head_q == EW'(i));
    assign tail_oh[i]   = (tail_q == EW'(i));
  end
  assign merge_hit    = |stg_match;
  assign stage_rd_hit = merge_hit;

  for (genvar b = 0; b < 64; b++) begin : gen_col_d64
    logic [StageEntries-1:0] m_col, h_col;
    for (genvar i = 0; i < StageEntries; i++) begin : gen_e
      assign m_col[i] = stg_match[i] & stage_data_q[i][b];
      assign h_col[i] = head_oh[i]   & stage_data_q[i][b];
    end
    assign stage_rd_data[b] = |m_col;
    assign head_data_w[b]   = |h_col;
  end
  for (genvar b = 0; b < 8; b++) begin : gen_col_be8
    logic [StageEntries-1:0] m_col, h_col;
    for (genvar i = 0; i < StageEntries; i++) begin : gen_e
      assign m_col[i] = stg_match[i] & stage_be_q[i][b];
      assign h_col[i] = head_oh[i]   & stage_be_q[i][b];
    end
    assign stage_rd_be[b] = |m_col;
    assign head_be_w[b]   = |h_col;
  end
  for (genvar b = 0; b < AW; b++) begin : gen_col_ad
    logic [StageEntries-1:0] h_col;
    for (genvar i = 0; i < StageEntries; i++) begin : gen_e
      assign h_col[i] = head_oh[i] & stage_addr_q[i][b];
    end
    assign head_addr_w[b] = |h_col;
  end
  wire head_valid_w = |(head_oh & stage_v_q);

  typedef enum logic [0:0] {CIdle, CDrain} commit_t;
  commit_t commit_q;
  logic flush_q, flush_seen_q;
  logic [15:0] commit_cnt_q;
  logic jrnl_q, replay_q, save_q;
  logic unlocked;

  localparam logic [31:0] AbiKey = 32'h5354524D;
  assign unlocked = (unlock_key_i[15:0]  == AbiKey[15:0]) &&
                    (unlock_key_i[31:16] == AbiKey[31:16]);

  logic sram_write, sram_read;
  logic [63:0] sram_rdata;
  wire commit_cnt_z = (commit_cnt_q == 16'd0);
  assign sram_write = !power_cut_i && (commit_q == CDrain) && commit_cnt_z;

  logic [AW-1:0] sram_addr_w;
  for (genvar b = 0; b < AW; b++) begin : gen_sram_ad
    assign sram_addr_w[b] = sram_write ? head_addr_w[b] : st_addr_i[b+3];
  end

  tc_sram #(
    .NumWords(NumWords), .DataWidth(64), .ByteWidth(8), .NumPorts(1), .Latency(1)
  ) i_sram (
    .clk_i, .rst_ni,
    .req_i(sram_write || sram_read), .we_i(sram_write),
    .addr_i(sram_addr_w),
    .wdata_i(head_data_w), .be_i(head_be_w),
    .rdata_o(sram_rdata)
  );

  logic write_room, rsp_idle;
  wire count_z    = (count_q == '0);
  wire count_one  = (count_q == (EW+1)'(1));
  wire count_full = (count_q == (EW+1)'(StageEntries));
  assign write_room = merge_hit || !count_full;

  wire core_quiet = !power_cut_i && rsp_idle && (commit_q == CIdle) &&
                    !flush_q && !save_q && !replay_q && !st_flush_req_i && !(save_i && unlocked);
  assign idle_o    = core_quiet && !st_req_i;
  assign drained_o = rst_ni && idle_o && count_z;
  assign st_gnt_o  = st_req_i && core_quiet && (!in_range || !st_we_i || write_room);
  assign sram_read = st_gnt_o && in_range && !st_we_i;

  // Read/write response pipeline (A146 byte-sliced rd_stage_q / rd_data_q / st_rdata_o).
  logic rsp_pending_q, rd_capture_q;
  logic [63:0] rd_data_q, rd_stage_q, rd_merged;
  logic [7:0]  rd_be_q;
  logic err_q;
  localparam int unsigned RW = RspCycles > 0 ? $clog2(RspCycles + 1) : 1;
  logic [RW-1:0] rsp_cnt_q;
  assign rsp_idle = !rsp_pending_q && !st_rvalid_o;
  assign st_err_o = err_q;

  for (genvar b = 0; b < 8; b++) begin : gen_rd_lane
    assign rd_merged[b*8 +: 8] = rd_be_q[b] ? rd_stage_q[b*8 +: 8] : sram_rdata[b*8 +: 8];
    logic er_b, rc_b, gn_b;
    assign er_b = err_q;
    assign rc_b = rd_capture_q;
    assign gn_b = st_gnt_o;
    assign st_rdata_o[b*8 +: 8] = er_b ? 8'h00 : (rc_b ? rd_merged[b*8 +: 8] : rd_data_q[b*8 +: 8]);
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_rds_b
      if (!rst_ni)   rd_stage_q[b*8 +: 8] <= '0;
      else if (gn_b) rd_stage_q[b*8 +: 8] <= stage_rd_data[b*8 +: 8];
    end
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_rdd_b
      if (!rst_ni)   rd_data_q[b*8 +: 8] <= '0;
      else if (gn_b) rd_data_q[b*8 +: 8] <= '0;
      else if (rc_b) rd_data_q[b*8 +: 8] <= rd_merged[b*8 +: 8];
    end
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_rsp_ctrl
    if (!rst_ni) begin
      st_rvalid_o   <= 1'b0;
      rd_capture_q  <= 1'b0;
      rd_be_q       <= '0;
      err_q         <= 1'b0;
      rsp_pending_q <= 1'b0;
      rsp_cnt_q     <= '0;
    end else begin
      st_rvalid_o  <= 1'b0;
      rd_capture_q <= 1'b0;
      if (st_gnt_o) begin
        err_q        <= !in_range;
        rd_capture_q <= in_range && !st_we_i;
        rd_be_q      <= stage_rd_hit ? stage_rd_be : '0;
        if (RspCycles == 0) st_rvalid_o <= 1'b1;
        else begin
          rsp_pending_q <= 1'b1;
          rsp_cnt_q     <= RW'(RspCycles);
        end
      end
      if (rsp_pending_q) begin
        if (power_cut_i || (rsp_cnt_q == RW'(1))) begin
          st_rvalid_o   <= 1'b1;
          rsp_pending_q <= 1'b0;
          rsp_cnt_q     <= '0;
          if (power_cut_i) err_q <= 1'b1;
        end else rsp_cnt_q <= rsp_cnt_q - 1'b1;
      end
    end
  end

  logic need_spill, power_seen_q;
  logic [31:0] cut_count_q, commit_gen_q, journal_gen_q, journal_id_q;
  assign journal_gen_o  = journal_gen_q;
  assign journal_id_o   = journal_id_q;
  assign restore_done_o = 1'b0;
  assign cut_count_o    = cut_count_q;
  assign commit_gen_o   = commit_gen_q;
  assign save_done_o    = !power_cut_i && save_q && count_z && (commit_q == CIdle) && rsp_idle;
  assign need_spill     = count_full && !merge_hit && st_req_i && st_we_i && in_range && rsp_idle;

  wire st_wr_acc = !power_cut_i && st_gnt_o && in_range && st_we_i;
  wire st_wr_new = st_wr_acc && !merge_hit;
  wire drain_ret = !power_cut_i && (commit_q == CDrain) && commit_cnt_z;
  wire pcut_fall = power_cut_i && !power_seen_q;
  wire pcut_keep = head_valid_w && (jrnl_q || replay_q);

  // H-PT2 stationary per-entry staging flops (zero dynamic `stage_data_q[merge_idx]` mux!).
  for (genvar s = 0; s < StageEntries; s++) begin : gen_stg_row
    wire row_merge = st_wr_acc && merge_hit && stg_match[s];
    wire row_alloc = st_wr_new && tail_oh[s];
    wire row_pop   = drain_ret && head_oh[s];
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_row_v
      if (!rst_ni)        stage_v_q[s] <= 1'b0;
      else if (pcut_fall) stage_v_q[s] <= pcut_keep && head_oh[s];
      else if (row_alloc) stage_v_q[s] <= 1'b1;
      else if (row_pop)   stage_v_q[s] <= 1'b0;
    end
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_row_ad_be
      if (!rst_ni) begin
        stage_addr_q[s] <= '0;
        stage_be_q[s]   <= '0;
      end else if (row_alloc) begin
        stage_addr_q[s] <= st_addr_i[AW+2:3];
        stage_be_q[s]   <= st_be_i;
      end else if (row_merge) begin
        stage_be_q[s]   <= stage_be_q[s] | st_be_i;
      end
    end
    for (genvar b = 0; b < 8; b++) begin : gen_row_d_b
      logic ra_b, rm_b;
      assign ra_b = row_alloc;
      assign rm_b = row_merge && st_be_i[b];
      always_ff @(posedge clk_i or negedge rst_ni) begin : p_d_b
        if (!rst_ni)               stage_data_q[s][b*8 +: 8] <= '0;
        else if (ra_b || rm_b)     stage_data_q[s][b*8 +: 8] <= st_wdata_i[b*8 +: 8];
      end
    end
  end

  wire [EW-1:0] head_nxt = (head_q == EW'(StageEntries - 1)) ? '0 : (head_q + 1'b1);
  wire [EW-1:0] tail_nxt = (tail_q == EW'(StageEntries - 1)) ? '0 : (tail_q + 1'b1);

  wire start_drain_ev = !power_cut_i && (commit_q == CIdle) && rsp_idle &&
                        (flush_q || need_spill || replay_q || (save_q && !count_z));
  wire drain_done_ev  = drain_ret && (((flush_q || replay_q) && count_one) || !flush_q);

  // H-PT1 split: pointers/count vs 16-bit commit timer vs narrow flush/commit flags!
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_q_ptrs
    if (!rst_ni) begin
      head_q  <= '0;
      tail_q  <= '0;
      count_q <= '0;
    end else if (pcut_fall) begin
      if (pcut_keep) begin
        count_q <= (EW+1)'(1);
        tail_q  <= head_nxt;
      end else begin
        head_q  <= '0;
        tail_q  <= '0;
        count_q <= '0;
      end
    end else if (!power_cut_i) begin
      if (drain_ret) head_q <= head_nxt;
      if (st_wr_new) tail_q <= tail_nxt;
      unique case ({st_wr_new, drain_ret})
        2'b10: count_q <= count_q + 1'b1;
        2'b01: count_q <= count_q - 1'b1;
        default: ;
      endcase
    end
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_commit_tmr
    if (!rst_ni)                          commit_cnt_q <= '0;
    else if (power_cut_i)                 commit_cnt_q <= '0;
    else if (start_drain_ev || drain_ret) commit_cnt_q <= 16'(CommitCycles - 1);
    else if (commit_q == CDrain)          commit_cnt_q <= commit_cnt_q - 16'd1;
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_commit_fsm
    if (!rst_ni) begin
      commit_q       <= CIdle;
      flush_q        <= 1'b0;
      flush_seen_q   <= 1'b0;
      st_flush_ack_o <= 1'b0;
      st_flush_err_o <= 1'b0;
      jrnl_q         <= 1'b0;
      replay_q       <= 1'b0;
      save_q         <= 1'b0;
      power_seen_q   <= 1'b0;
    end else if (power_cut_i) begin
      flush_q        <= 1'b0;
      flush_seen_q   <= st_flush_req_i;
      st_flush_ack_o <= st_flush_req_i && !flush_seen_q;
      st_flush_err_o <= st_flush_req_i && !flush_seen_q;
      save_q         <= 1'b0;
      power_seen_q   <= 1'b1;
      if (!power_seen_q) begin
        replay_q <= pcut_keep;
        jrnl_q   <= 1'b0;
        commit_q <= CIdle;
      end
    end else begin
      st_flush_ack_o <= 1'b0;
      st_flush_err_o <= 1'b0;
      power_seen_q   <= 1'b0;
      if (save_i && unlocked) save_q <= 1'b1;
      if (save_q && count_z && (commit_q == CIdle) && rsp_idle) save_q <= 1'b0;
      if (!st_flush_req_i) flush_seen_q <= 1'b0;
      if (st_flush_req_i && !flush_seen_q && !count_z) flush_q <= 1'b1;
      if (st_flush_req_i && !flush_seen_q && count_z && !flush_q && rsp_idle) begin
        st_flush_ack_o <= 1'b1;
        flush_seen_q   <= 1'b1;
      end
      if (start_drain_ev) begin
        commit_q <= CDrain;
        jrnl_q   <= 1'b1;
      end else if (drain_ret) begin
        jrnl_q <= !drain_done_ev;
        if ((flush_q || replay_q) && count_one) begin
          commit_q <= CIdle;
          flush_q  <= 1'b0;
          replay_q <= 1'b0;
          if (st_flush_req_i && !flush_seen_q) begin
            st_flush_ack_o <= 1'b1;
            flush_seen_q   <= 1'b1;
          end
        end else if (!flush_q) begin
          commit_q <= CIdle;
        end
      end
    end
  end

  // H-PT1 isolated 32-bit telemetry counters (16-bit carry-segmented increments).
  wire flush_gen_inc = !power_cut_i && st_flush_req_i && !flush_seen_q && (
      (count_z && !flush_q && rsp_idle) ||
      ((commit_q == CDrain) && commit_cnt_z && (flush_q || replay_q) && count_one));
  wire [16:0] cut_lo = {1'b0, cut_count_q[15:0]} + 17'd1;
  wire [16:0] cgn_lo = {1'b0, commit_gen_q[15:0]} + 17'd1;

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_telemetry
    if (!rst_ni) begin
      cut_count_q   <= '0;
      commit_gen_q  <= '0;
      journal_gen_q <= '0;
      journal_id_q  <= '0;
    end else begin
      if (pcut_fall)     cut_count_q  <= {cut_count_q[31:16]  + 16'(cut_lo[16]), cut_lo[15:0]};
      if (flush_gen_inc) commit_gen_q <= {commit_gen_q[31:16] + 16'(cgn_lo[16]), cgn_lo[15:0]};
      if (drain_ret) begin
        journal_id_q  <= 32'(head_addr_w);
        journal_gen_q <= commit_gen_q;
      end
    end
  end
endmodule
