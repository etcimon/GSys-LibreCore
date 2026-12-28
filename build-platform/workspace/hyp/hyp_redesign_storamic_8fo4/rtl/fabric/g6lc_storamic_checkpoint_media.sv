// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial

// SRAM-backed media model's record/backup owner, not a physical flash driver.
module g6lc_storamic_checkpoint_media #(
  parameter logic [63:0] RawFlashBytes = 1024,
  parameter logic [63:0] ImageBytes = 64,
  parameter logic [63:0] RamBaseOffset = 0,
  parameter logic [63:0] ExtraReservedBytes = 0,
  parameter bit AllowNoBlock = 1'b0,
  parameter logic [63:0] BlankWord = 0,
  parameter logic [7:0] Source = 8'hFE,
  parameter int unsigned SeqWidth = 32,
  parameter int unsigned EpochWidth = 8
) (
  input logic clk_i, rst_ni,
  input logic available_i, protection_ok_i, power_cut_i,
  input logic exclusive_i,
  input logic [159:0] module_id_i,
  input logic [31:0] mapping_generation_i, reset_generation_i,
  input logic publish_req_i,
  output logic publish_ack_o, publish_error_o,
  input logic [159:0] publish_module_id_i,
  input logic [31:0] publish_mapping_generation_i,
  input logic [63:0] publish_generation_i,
  input logic publish_bank_i,
  input logic abort_i,
  input logic restore_i,
  output logic restore_done_o, restore_error_o, restore_busy_o,
  output logic idle_o, recovered_o, metadata_ok_o,
  output logic checkpoint_valid_o, checkpoint_bank_o,
  output logic [63:0] checkpoint_generation_o,
  output logic layout_legal_o,
  output logic [63:0] user_capacity_bytes_o, reserved_bytes_o,
  output logic maintenance_o, media_owned_o, degraded_o, tag_exhausted_o, stale_event_o,
  output logic error_event_o,
  output logic [5:0] phase_o,
  input logic store_idle_i,
  output logic mem_req_o,
  input logic mem_gnt_i,
  output logic mem_we_o,
  output logic [63:0] mem_addr_o, mem_wdata_o,
  output logic [7:0] mem_be_o,
  output g6lc_storamic_pkg::txn_id_t mem_tag_o,
  input logic mem_rvalid_i,
  input logic [63:0] mem_rdata_i,
  input logic mem_error_i,
  input g6lc_storamic_pkg::txn_id_t mem_tag_i,
  output logic st_req_o,
  input logic st_gnt_i,
  output logic st_we_o,
  output logic [63:0] st_addr_o, st_wdata_o,
  output logic [7:0] st_be_o,
  input logic st_rvalid_i,
  input logic [63:0] st_rdata_i,
  input logic st_error_i,
  output logic st_flush_req_o,
  input logic st_flush_ack_i, st_flush_error_i
);
  import g6lc_storamic_checkpoint_pkg::*;
  localparam checkpoint_layout_t Layout =
      checkpoint_layout(RawFlashBytes, ImageBytes, ExtraReservedBytes, AllowNoBlock);
  localparam logic [63:0] ImageWords = ImageBytes >> 3;
  localparam int unsigned IW = ImageWords > 1 ? $clog2(ImageWords) : 1;
  typedef enum logic [5:0] {
    ERecoveryStart, EHeaderRead, EHeaderWait, ENextHeaderWord, ECheckHeader,
    EDataRead, EDataWait, EDataNext, EVerifyData, ENextSlot, ERecoveryFinish,
    EIdle, EInvalidate, EInvalidateWait, EInvalidateFlush, EInvalidateFlushWait,
    ECopyRamRead, ECopyRamWait, ECopyNvmWrite, ECopyNvmWait, ECopyFlush, ECopyFlushWait,
    EBuildCrc, EBuildCrcNext, EBuildMarker, EWriteBody, EWriteBodyWait,
    EBodyFlush, EBodyFlushWait, ECommit, ECommitWait, ECommitFlush, ECommitFlushWait,
    EWriteRam, EWriteRamWait, ECrc, EAbort, EPubDone, EWaitPubDrop,
    ERestoreDone, ERestoreDefer, ERecoveryFlush, ERecoveryFlushWait
  } state_e;
  typedef enum logic [1:0] {MRecover, MPublish, MRestore} mode_e;
  typedef enum logic [1:0] {PRecovery, PVerifyRestore, PCopyRestore} purpose_e;

  state_e   state_q, state_d, crc_return_q, crc_return_d;
  mode_e    mode_q, mode_d;
  purpose_e purpose_q, purpose_d;
  logic best_valid_q, best_valid_d, recovered_q, recovered_d, ok_q, ok_d;
  logic degraded_q, degraded_d, saw_nonblank_q, saw_nonblank_d, foreign_seen_q, foreign_seen_d;
  logic error_q, error_d, needs_rescan_q, needs_rescan_d;
  logic slot_q, slot_d, image_bank_q, image_bank_d, slot_blank_q, slot_blank_d;
  logic [4:0] crc_step_q, crc_step_d;
  logic [2:0] word_index_q, word_index_d;
  logic [IW-1:0] index_q, index_d;
  logic pub_ack_q, pub_ack_d, pub_error_q, pub_error_d;
  logic restore_done_q, restore_done_d, restore_error_q, restore_error_d;
  logic error_event_q, error_event_d;

  logic [159:0] context_module_q;
  logic [31:0]  context_map_q, context_reset_q;
  logic [63:0]  foreign_generation_q, best_next_gen_q;

  checkpoint_record_t record_q, best_q;
  logic [63:0] shift_q, data_q;
  logic [31:0] crc_q;

  logic io_command, io_ready, io_ram, io_flush, io_write;
  logic [63:0] io_addr, io_write_data, io_data;
  logic io_response, io_error, context_matches, running;

  function automatic logic eq64_c(input logic [63:0] x, input logic [63:0] y);
    return (x[15:0]  == y[15:0])  && (x[31:16] == y[31:16]) &&
           (x[47:32] == y[47:32]) && (x[63:48] == y[63:48]);
  endfunction
  function automatic logic eq32_c(input logic [31:0] x, input logic [31:0] y);
    return (x[15:0] == y[15:0]) && (x[31:16] == y[31:16]);
  endfunction

  // H-PT3 parallel 16-bit chunk equality trees for all 160b / 64b / 32b compares!
  logic [9:0] ctx_mod_eq_v, pub_mod_eq_v, rec_mod_eq_v;
  for (genvar gc = 0; gc < 10; gc++) begin : gen_mod_eq
    assign ctx_mod_eq_v[gc] = (context_module_q[gc*16 +: 16] == module_id_i[gc*16 +: 16]);
    assign pub_mod_eq_v[gc] = (publish_module_id_i[gc*16 +: 16] == module_id_i[gc*16 +: 16]);
    assign rec_mod_eq_v[gc] = (record_q.module_id[gc*16 +: 16] == context_module_q[gc*16 +: 16]);
  end
  wire ctx_map_eq = eq32_c(context_map_q, mapping_generation_i);
  wire ctx_rst_eq = eq32_c(context_reset_q, reset_generation_i);
  wire pub_map_eq = eq32_c(publish_mapping_generation_i, mapping_generation_i);
  wire pub_gen_eq = eq64_c(publish_generation_i, best_next_gen_q);

  assign context_matches         = available_i && (&ctx_mod_eq_v) && ctx_map_eq && ctx_rst_eq;
  assign idle_o                  = (state_q == EIdle) && io_ready;
  assign recovered_o             = recovered_q && context_matches;
  assign metadata_ok_o           = ok_q && recovered_o;
  assign checkpoint_valid_o      = best_valid_q && metadata_ok_o;
  assign checkpoint_bank_o       = best_valid_q && best_q.generation[0];
  for (genvar b = 0; b < 8; b++) begin : gen_ckgen_out
    logic bv_b;
    assign bv_b = best_valid_q;
    assign checkpoint_generation_o[b*8 +: 8] = bv_b ? best_q.generation[b*8 +: 8] : 8'h00;
  end
  assign layout_legal_o          = Layout.legal;
  assign user_capacity_bytes_o   = Layout.user_bytes;
  assign reserved_bytes_o        = Layout.reserved_bytes;
  assign maintenance_o           = (mode_q != MRecover) && (state_q != EIdle);
  assign media_owned_o           = ((state_q != EIdle) && (state_q != ERecoveryStart)) || !io_ready;
  assign restore_busy_o          = (mode_q == MRestore) && (state_q != EIdle);
  assign degraded_o              = degraded_q;
  assign publish_ack_o           = pub_ack_q;
  assign publish_error_o         = pub_error_q;
  assign restore_done_o          = restore_done_q;
  assign restore_error_o         = restore_error_q;
  assign error_event_o           = error_event_q;
  assign phase_o                 = state_q;
  assign running = (state_q != EIdle) && (state_q != ERecoveryStart) &&
      (state_q != EAbort) && (state_q != EPubDone) && (state_q != EWaitPubDrop) &&
      (state_q != ERestoreDone) && (state_q != ERestoreDefer);

  g6lc_storamic_checkpoint_io #(
    .Source(Source), .SeqWidth(SeqWidth), .EpochWidth(EpochWidth)
  ) i_io (
    .clk_i, .rst_ni, .reset_generation_i, .command_i(io_command), .ready_o(io_ready),
    .ram_i(io_ram), .flush_i(io_flush), .write_i(io_write), .addr_i(io_addr),
    .data_i(io_write_data), .response_o(io_response), .response_ready_i(1'b1),
    .data_o(io_data), .error_o(io_error), .exhausted_o(tag_exhausted_o), .stale_event_o,
    .mem_req_o, .mem_gnt_i, .mem_we_o, .mem_addr_o, .mem_wdata_o, .mem_be_o, .mem_tag_o,
    .mem_rvalid_i, .mem_rdata_i, .mem_error_i, .mem_tag_i,
    .st_req_o, .st_gnt_i, .st_we_o, .st_addr_o, .st_wdata_o, .st_be_o,
    .st_rvalid_i, .st_rdata_i, .st_error_i, .st_flush_req_o, .st_flush_ack_i, .st_flush_error_i
  );

  // pragma translate_off
  initial begin
    if (!Layout.legal || (BlankWord != '0 && BlankWord != '1) || RamBaseOffset[2:0] != 0 ||
        ({1'b0, RamBaseOffset} + {1'b0, ImageBytes}) > 65'h1_0000_0000_0000_0000)
      $fatal(1, "STORAMIC_CHECKPOINT_MEDIA_PARAM");
  end
  // pragma translate_on

  // Inline chunked header validation & matching (replaces 160b/64b package functions!).
  wire [63:0] exp_marker_w = commit_marker(record_q);
  wire rec_gen_nz  = (|record_q.generation[31:0]) || (|record_q.generation[63:32]);
  wire rec_img_ge8 = (|record_q.image_bytes[63:3]);
  wire hdr_valid_w = eq64_c(record_q.magic, RecordMagic) && rec_gen_nz &&
                     (record_q.generation[0] == slot_q) && rec_img_ge8 &&
                     (record_q.image_bytes[2:0] == 3'b000) &&
                     eq32_c(record_q.record_crc, ~crc_q) &&
                     eq64_c(record_q.marker, exp_marker_w);
  wire hdr_match_w = (&rec_mod_eq_v) && eq32_c(record_q.mapping_generation, context_map_q) &&
                     eq64_c(record_q.image_bytes, ImageBytes);
  wire rec_marker_nz = (|record_q.marker[31:0]) || (|record_q.marker[63:32]);

  wire abort_raw = running && (power_cut_i || !context_matches || !exclusive_i ||
      ((mode_q != MRecover) && abort_i) ||
      ((mode_q == MPublish) && (!protection_ok_i || !publish_req_i)));
  wire abort_fsm_w = abort_raw;
  wire abort_io_w  = abort_raw;
  wire abort_rec_w = abort_raw;

  wire best_gen_all1 = (&best_q.generation[15:0])  && (&best_q.generation[31:16]) &&
                       (&best_q.generation[47:32]) && (&best_q.generation[63:48]);
  wire pub_req_bad = !metadata_ok_o || !exclusive_i || !protection_ok_i || degraded_q ||
      tag_exhausted_o || abort_i || restore_i || !(&pub_mod_eq_v) || !pub_map_eq ||
      (publish_bank_i != publish_generation_i[0]) ||
      (best_valid_q && best_gen_all1) || !pub_gen_eq;
  wire rst_req_bad   = !checkpoint_valid_o || !exclusive_i || tag_exhausted_o || abort_i;
  wire idx_last_w    = (index_q == IW'(ImageWords - 64'd1));
  wire crc_match_w   = eq32_c(~crc_q, record_q.image_crc);
  wire io_data_blank = eq64_c(io_data, BlankWord);
  wire pub_done_err_w = error_q || power_cut_i || abort_i || !publish_req_i ||
                        !context_matches || !exclusive_i || !protection_ok_i;
  wire rst_done_err_w = error_q || power_cut_i || abort_i || !context_matches || !exclusive_i;
  // H-PT3 32-bit chunked 64-bit magnitude compares + low-fanout `io_rsp_ok`!
  function automatic logic gt64_c(input logic [63:0] a, input logic [63:0] b);
    return (a[63:32] > b[63:32]) || ((a[63:32] == b[63:32]) && (a[31:0] > b[31:0]));
  endfunction
  wire rec_gt_for_w   = !foreign_seen_q || gt64_c(record_q.generation, foreign_generation_q);
  wire rec_gt_best_w  = !best_valid_q   || gt64_c(record_q.generation, best_q.generation);
  wire best_gt_for_w  = best_valid_q    && gt64_c(best_q.generation, foreign_generation_q);
  wire io_rsp_ok      = io_response && !io_error;

  // Standalone IO command interface (completely decoupled from p_fsm_step!):
  wire st_is_flush_cmd = (state_q == ERecoveryFlush) || (state_q == EInvalidateFlush) ||
                         (state_q == ECopyFlush)     || (state_q == EBodyFlush)       ||
                         (state_q == ECommitFlush);
  wire st_is_ram_cmd   = (state_q == ECopyRamRead) || (state_q == EWriteRam);
  wire st_is_wr_cmd    = (state_q == EInvalidate)  || (state_q == ECopyNvmWrite) ||
                         (state_q == EWriteBody)   || (state_q == ECommit)       ||
                         (state_q == EWriteRam);
  wire st_is_rd_cmd    = (state_q == EHeaderRead)  || (state_q == EDataRead) ||
                         (state_q == ECopyRamRead);
  wire io_err_trig     = io_response && io_error && (state_q != EAbort);

  assign io_command = !abort_io_w && !io_err_trig && io_ready &&
                      (st_is_flush_cmd || st_is_wr_cmd || st_is_rd_cmd);
  assign io_ram     = st_is_ram_cmd;
  assign io_flush   = st_is_flush_cmd;
  assign io_write   = st_is_wr_cmd;

  // A118 PushSelect: precompute candidate IO addresses directly off flops!
  wire [63:0] record_base  = image_bank_q ? Layout.record1 : Layout.record0;
  wire [63:0] addr_rec_w   = {record_base[63:6], word_index_q, 3'b000};
  wire [63:0] addr_rec_inv = {record_base[63:6], 6'd56};
  wire [63:0] addr_img0_w  = Layout.image0 + (64'(index_q) << 3);
  wire [63:0] addr_img1_w  = Layout.image1 + (64'(index_q) << 3);
  wire [63:0] addr_ram_w   = RamBaseOffset + (64'(index_q) << 3);

  wire use_rec_w   = (state_q == EHeaderRead) || (state_q == EWriteBody);
  wire use_rec_inv = (state_q == EInvalidate) || (state_q == ECommit);
  wire use_img_w   = (state_q == EDataRead)   || (state_q == ECopyNvmWrite);
  wire use_ram_w   = st_is_ram_cmd;

  wire [63:0] rec_wdata_mux = record_word(record_q, word_index_q);
  wire use_wd_data = (state_q == ECopyNvmWrite) || (state_q == EWriteRam);
  wire use_wd_body = (state_q == EWriteBody);
  wire use_wd_mark = (state_q == ECommit);

  for (genvar b = 0; b < 8; b++) begin : gen_io_pay_b
    logic ur, ui, ug0, ug1, um;
    logic wd_d, wd_b, wd_m;
    assign ur  = use_rec_w;
    assign ui  = use_rec_inv;
    assign ug0 = use_img_w && !image_bank_q;
    assign ug1 = use_img_w &&  image_bank_q;
    assign um  = use_ram_w;
    assign io_addr[b*8 +: 8] =
        ({8{ur}}  & addr_rec_w[b*8 +: 8])   |
        ({8{ui}}  & addr_rec_inv[b*8 +: 8]) |
        ({8{ug0}} & addr_img0_w[b*8 +: 8])  |
        ({8{ug1}} & addr_img1_w[b*8 +: 8])  |
        ({8{um}}  & addr_ram_w[b*8 +: 8]);

    assign wd_d = use_wd_data;
    assign wd_b = use_wd_body;
    assign wd_m = use_wd_mark;
    assign io_write_data[b*8 +: 8] =
        ({8{wd_d}} & data_q[b*8 +: 8])        |
        ({8{wd_b}} & rec_wdata_mux[b*8 +: 8]) |
        ({8{wd_m}} & record_q.marker[b*8 +: 8]);
  end

  // Separate domain write-enable strobes
  wire ev_rec_start  = !abort_rec_w && (state_q == ERecoveryStart) &&
                       io_ready && available_i && exclusive_i && !power_cut_i && store_idle_i;
  wire ev_hdr_wait   = !abort_rec_w && (state_q == EHeaderWait) && io_response && !io_error;
  wire ev_chk_for    = !abort_rec_w && (state_q == ECheckHeader) && hdr_valid_w && !hdr_match_w;
  wire ev_vfy_best   = !abort_rec_w && (state_q == EVerifyData) && crc_match_w && (purpose_q == PRecovery) && rec_gt_best_w;
  wire ev_next_slot0 = !abort_rec_w && (state_q == ENextSlot) && !slot_q;
  wire ev_idle_pub   = !abort_rec_w && (state_q == EIdle) && context_matches && !power_cut_i && publish_req_i;
  wire ev_idle_rst   = !abort_rec_w && (state_q == EIdle) && context_matches && !power_cut_i && !publish_req_i && restore_i;
  wire ev_pub_commit = !abort_rec_w && (state_q == EPubDone) && !pub_done_err_w;

  // Separate pure `unique case (state_q)` step from late `io_err_trig` & `abort_fsm_w` overrides!
  state_e state_step;
  logic best_valid_s, recovered_s, ok_s, degraded_s, saw_nonblank_s, foreign_seen_s;
  logic error_s, needs_rescan_s, error_event_s;

  always_comb begin : p_fsm_step
    state_step      = state_q;
    crc_return_d    = crc_return_q;
    mode_d          = mode_q;
    purpose_d       = purpose_q;
    best_valid_s    = best_valid_q;
    recovered_s     = recovered_q;
    ok_s            = ok_q;
    degraded_s      = degraded_q;
    saw_nonblank_s  = saw_nonblank_q;
    foreign_seen_s  = foreign_seen_q;
    error_s         = error_q;
    needs_rescan_s  = needs_rescan_q;
    slot_d          = slot_q;
    image_bank_d    = image_bank_q;
    slot_blank_d    = slot_blank_q;
    crc_step_d      = crc_step_q;
    word_index_d    = word_index_q;
    index_d         = index_q;
    pub_ack_d       = 1'b0;
    pub_error_d     = 1'b0;
    restore_done_d  = 1'b0;
    restore_error_d = 1'b0;
    error_event_s   = 1'b0;

    unique case (state_q)
      ERecoveryStart: if (io_ready && available_i && exclusive_i && !power_cut_i && store_idle_i) begin
        mode_d = MRecover;
        recovered_s = 1'b0; ok_s = 1'b0; best_valid_s = 1'b0;
        slot_d = 1'b0; image_bank_d = 1'b0; word_index_d = 3'd0;
        slot_blank_d = 1'b1; saw_nonblank_s = 1'b0; foreign_seen_s = 1'b0;
        error_s = 1'b0; needs_rescan_s = 1'b0;
        state_step = Layout.legal ? ERecoveryFlush : ERecoveryFinish;
      end
      ERecoveryFlush:     if (io_ready) state_step = ERecoveryFlushWait;
      ERecoveryFlushWait: if (io_rsp_ok) state_step = EHeaderRead;
      EHeaderRead:        if (io_ready) state_step = EHeaderWait;
      EHeaderWait: if (io_rsp_ok) begin
        saw_nonblank_s = saw_nonblank_q || !io_data_blank;
        slot_blank_d   = slot_blank_q && io_data_blank;
        if (word_index_q == 3'd7) state_step = ECheckHeader;
        else begin
          crc_step_d = 5'd0; crc_return_d = ENextHeaderWord; state_step = ECrc;
        end
      end
      ENextHeaderWord: begin word_index_d = word_index_q + 3'd1; state_step = EHeaderRead; end
      ECheckHeader: begin
        state_step = ENextSlot;
        if (hdr_valid_w) begin
          if (!hdr_match_w) foreign_seen_s = 1'b1;
          else begin index_d = '0; purpose_d = PRecovery; state_step = EDataRead; end
        end else if (!slot_blank_q && rec_marker_nz) begin
          degraded_s = 1'b1; error_event_s = 1'b1;
        end
      end
      EDataRead: if (io_ready) state_step = EDataWait;
      EDataWait: if (io_rsp_ok) begin
        crc_step_d   = 5'd0;
        crc_return_d = (purpose_q == PCopyRestore) ? EWriteRam : EDataNext;
        state_step   = ECrc;
      end
      EDataNext: if (idx_last_w) state_step = EVerifyData;
                 else begin index_d = index_q + 1'b1; state_step = EDataRead; end
      EVerifyData: begin
        if (!crc_match_w) begin
          degraded_s = 1'b1; error_event_s = 1'b1;
          if (mode_q == MRecover) state_step = ENextSlot;
          else begin error_s = 1'b1; needs_rescan_s = 1'b1; state_step = ERestoreDone; end
        end else if (purpose_q == PRecovery) begin
          if (rec_gt_best_w) best_valid_s = 1'b1;
          state_step = ENextSlot;
        end else begin
          purpose_d = PCopyRestore; index_d = '0; state_step = EDataRead;
        end
      end
      ENextSlot: if (!slot_q) begin
        slot_d = 1'b1; image_bank_d = 1'b1; word_index_d = 3'd0;
        slot_blank_d = 1'b1; state_step = EHeaderRead;
      end else state_step = ERecoveryFinish;
      ERecoveryFinish: begin
        recovered_s = 1'b1;
        ok_s = Layout.legal && (best_valid_q || !saw_nonblank_q) && (!foreign_seen_q || best_gt_for_w);
        state_step = EIdle;
      end
      EIdle: begin
        if (!context_matches || power_cut_i) begin
          recovered_s = 1'b0; mode_d = MRecover; state_step = ERecoveryStart;
        end else if (publish_req_i) begin
          mode_d = MPublish; error_s = pub_req_bad; needs_rescan_s = 1'b0;
          image_bank_d = publish_bank_i;
          state_step = pub_req_bad ? EPubDone : EInvalidate;
        end else if (restore_i) begin
          mode_d = MRestore; error_s = rst_req_bad; needs_rescan_s = 1'b0;
          image_bank_d = best_q.generation[0];
          index_d = '0; purpose_d = PVerifyRestore;
          state_step = rst_req_bad ? ERestoreDone : EDataRead;
        end
      end
      EInvalidate:         if (io_ready) state_step = EInvalidateWait;
      EInvalidateWait:     if (io_rsp_ok) state_step = EInvalidateFlush;
      EInvalidateFlush:    if (io_ready) state_step = EInvalidateFlushWait;
      ECopyFlush:          if (io_ready) state_step = ECopyFlushWait;
      EBodyFlush:          if (io_ready) state_step = EBodyFlushWait;
      ECommitFlush:        if (io_ready) state_step = ECommitFlushWait;
      EInvalidateFlushWait:if (io_rsp_ok) begin index_d = '0; state_step = ECopyRamRead; end
      ECopyRamRead:        if (io_ready) state_step = ECopyRamWait;
      ECopyRamWait:        if (io_rsp_ok) begin
        crc_step_d = 5'd0; crc_return_d = ECopyNvmWrite; state_step = ECrc;
      end
      ECopyNvmWrite:       if (io_ready) state_step = ECopyNvmWait;
      ECopyNvmWait:        if (io_rsp_ok) begin
        if (idx_last_w) state_step = ECopyFlush;
        else begin index_d = index_q + 1'b1; state_step = ECopyRamRead; end
      end
      ECopyFlushWait:      if (io_rsp_ok) begin word_index_d = 3'd0; state_step = EBuildCrc; end
      EBuildCrc:           begin crc_step_d = 5'd0; crc_return_d = EBuildCrcNext; state_step = ECrc; end
      EBuildCrcNext:       if (word_index_q == 3'd6) state_step = EBuildMarker;
                           else begin word_index_d = word_index_q + 3'd1; state_step = EBuildCrc; end
      EBuildMarker:        begin word_index_d = 3'd0; state_step = EWriteBody; end
      EWriteBody:          if (io_ready) state_step = EWriteBodyWait;
      EWriteBodyWait:      if (io_rsp_ok) begin
        if (word_index_q == 3'd6) state_step = EBodyFlush;
        else begin word_index_d = word_index_q + 3'd1; state_step = EWriteBody; end
      end
      EBodyFlushWait:      if (io_rsp_ok) state_step = ECommit;
      ECommit:             if (io_ready) state_step = ECommitWait;
      ECommitWait:         if (io_rsp_ok) state_step = ECommitFlush;
      ECommitFlushWait:    if (io_rsp_ok) state_step = EPubDone;
      EWriteRam:           if (io_ready) state_step = EWriteRamWait;
      EWriteRamWait:       if (io_rsp_ok) begin
        if (idx_last_w) begin
          if (!crc_match_w) begin
            error_s = 1'b1; needs_rescan_s = 1'b1; degraded_s = 1'b1; error_event_s = 1'b1;
          end
          state_step = ERestoreDone;
        end else begin index_d = index_q + 1'b1; state_step = EDataRead; end
      end
      ECrc: begin
        if (crc_step_q == 5'd31) state_step = crc_return_q;
        else crc_step_d = crc_step_q + 5'd1;
      end
      EAbort: if (io_ready && available_i && !power_cut_i) begin
        if (mode_q == MPublish) state_step = EPubDone;
        else if (mode_q == MRestore) state_step = ERestoreDone;
        else begin recovered_s = 1'b0; state_step = ERecoveryStart; end
      end
      EPubDone: begin
        pub_ack_d   = 1'b1;
        pub_error_d = pub_done_err_w;
        if (pub_done_err_w) begin
          error_event_s = 1'b1;
          if (power_cut_i || abort_i || !context_matches || !exclusive_i || !protection_ok_i)
            needs_rescan_s = 1'b1;
        end else begin
          best_valid_s = 1'b1; recovered_s = 1'b1; ok_s = 1'b1;
        end
        state_step = EWaitPubDrop;
      end
      EWaitPubDrop: if (!publish_req_i) begin
        if (needs_rescan_q) begin
          recovered_s = 1'b0; mode_d = MRecover; state_step = ERecoveryStart;
        end else state_step = EIdle;
      end
      ERestoreDone: begin
        restore_done_d  = 1'b1;
        restore_error_d = rst_done_err_w;
        if (rst_done_err_w) begin error_event_s = 1'b1; state_step = ERestoreDefer; end
        else state_step = EIdle;
      end
      ERestoreDefer: begin
        recovered_s = 1'b0; mode_d = MRecover; state_step = ERecoveryStart;
      end
      default: begin error_s = 1'b1; needs_rescan_s = 1'b1; state_step = EAbort; end
    endcase
  end

  // Flat 2-level late override wires (eliminates post-case multi-write chaining!).
  wire state_e io_err_state =
      (state_q == ERecoveryFlushWait) ? EIdle :
      (mode_q  == MRecover)           ? ENextSlot : EAbort;
  assign state_d        = abort_fsm_w ? EAbort       : (io_err_trig ? io_err_state : state_step);
  assign best_valid_d   = best_valid_s;
  assign foreign_seen_d = foreign_seen_s;
  assign recovered_d    = (io_err_trig && (state_q == ERecoveryFlushWait)) ? 1'b1 : recovered_s;
  assign ok_d           = (io_err_trig && (state_q == ERecoveryFlushWait)) ? 1'b0 : ok_s;
  assign degraded_d     = (io_err_trig && !error_q && !power_cut_i && !abort_i && !tag_exhausted_o) ? 1'b1 : degraded_s;
  assign saw_nonblank_d = (io_err_trig && (state_q != ERecoveryFlushWait) && (mode_q == MRecover)) ? 1'b1 : saw_nonblank_s;
  assign error_d        = abort_fsm_w ? 1'b1 : ((io_err_trig && (state_q != ERecoveryFlushWait) && (mode_q != MRecover)) ? 1'b1 : error_s);
  assign needs_rescan_d = abort_fsm_w ? 1'b1 : ((io_err_trig && (state_q != ERecoveryFlushWait) && (mode_q != MRecover)) ? 1'b1 : needs_rescan_s);
  assign error_event_d  = io_err_trig ? 1'b1 : error_event_s;

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_fsm
    if (!rst_ni) begin
      state_q <= ERecoveryStart; crc_return_q <= ERecoveryStart;
      mode_q <= MRecover; purpose_q <= PRecovery;
      best_valid_q <= 1'b0; recovered_q <= 1'b0; ok_q <= 1'b0;
      degraded_q <= 1'b0; saw_nonblank_q <= 1'b0; foreign_seen_q <= 1'b0;
      error_q <= 1'b0; needs_rescan_q <= 1'b0;
      slot_q <= 1'b0; image_bank_q <= 1'b0; slot_blank_q <= 1'b0;
      crc_step_q <= 5'd0; word_index_q <= 3'd0; index_q <= '0;
      pub_ack_q <= 1'b0; pub_error_q <= 1'b0;
      restore_done_q <= 1'b0; restore_error_q <= 1'b0; error_event_q <= 1'b0;
    end else begin
      state_q <= state_d; crc_return_q <= crc_return_d;
      mode_q <= mode_d; purpose_q <= purpose_d;
      best_valid_q <= best_valid_d; recovered_q <= recovered_d; ok_q <= ok_d;
      degraded_q <= degraded_d; saw_nonblank_q <= saw_nonblank_d; foreign_seen_q <= foreign_seen_d;
      error_q <= error_d; needs_rescan_q <= needs_rescan_d;
      slot_q <= slot_d; image_bank_q <= image_bank_d; slot_blank_q <= slot_blank_d;
      crc_step_q <= crc_step_d; word_index_q <= word_index_d; index_q <= index_d;
      pub_ack_q <= pub_ack_d; pub_error_q <= pub_error_d;
      restore_done_q <= restore_done_d; restore_error_q <= restore_error_d; error_event_q <= error_event_d;
    end
  end

  // A146 byte-sliced `context_module_q` (160b) & `foreign_generation_q` (64b)
  wire [63:0] rec_gen_plus1_w = record_q.generation + 64'd1;
  wire for_gen_we = !ev_rec_start && ev_chk_for && rec_gt_for_w;
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_ctx_map_rst
    if (!rst_ni) begin
      context_map_q   <= 32'h0;
      context_reset_q <= 32'h0;
    end else if (ev_rec_start) begin
      context_map_q   <= mapping_generation_i;
      context_reset_q <= reset_generation_i;
    end else if (ev_idle_pub) begin
      context_reset_q <= reset_generation_i;
    end
  end
  for (genvar b = 0; b < 20; b++) begin : gen_ctx_mod_b
    logic rs_b;
    assign rs_b = ev_rec_start;
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_cm_b
      if (!rst_ni)   context_module_q[b*8 +: 8] <= '0;
      else if (rs_b) context_module_q[b*8 +: 8] <= module_id_i[b*8 +: 8];
    end
  end
  for (genvar b = 0; b < 8; b++) begin : gen_for_gen_b
    logic rs_b, fg_b;
    assign rs_b = ev_rec_start;
    assign fg_b = for_gen_we;
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_fg_b
      if (!rst_ni)   foreign_generation_q[b*8 +: 8] <= '0;
      else if (rs_b) foreign_generation_q[b*8 +: 8] <= '0;
      else if (fg_b) foreign_generation_q[b*8 +: 8] <= record_q.generation[b*8 +: 8];
    end
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_best_gen
    if (!rst_ni)            best_next_gen_q <= 64'd1;
    else if (ev_rec_start)  best_next_gen_q <= 64'd1;
    else if (ev_vfy_best || ev_pub_commit)
                            best_next_gen_q <= rec_gen_plus1_w;
  end

  // H-PT2 static per-word / per-field updates for `record_q` and `best_q`
  // (eliminates 512-bit `decode_word()` dynamic struct mux!).
  wire ev_clr_rec = ev_rec_start || (!ev_rec_start && !ev_hdr_wait && !ev_vfy_best && ev_next_slot0);
  wire ev_set_icrc= !abort_rec_w && (state_q == ECopyNvmWait)  && io_response && !io_error && idx_last_w;
  wire ev_set_rcrc= !abort_rec_w && (state_q == EBuildCrcNext) && (word_index_q == 3'd6);
  wire ev_set_mark= !abort_rec_w && (state_q == EBuildMarker);

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_rec_fields
    if (!rst_ni) begin
      record_q <= '0;
    end else if (ev_clr_rec) begin
      record_q <= '0;
    end else if (ev_idle_pub) begin
      record_q.magic              <= RecordMagic;
      record_q.module_id          <= publish_module_id_i;
      record_q.mapping_generation <= publish_mapping_generation_i;
      record_q.generation         <= publish_generation_i;
      record_q.image_bytes        <= ImageBytes;
      record_q.image_crc          <= '0;
      record_q.record_crc         <= '0;
      record_q.marker             <= '0;
    end else if (ev_idle_rst) begin
      record_q <= best_q;
    end else begin
      if (ev_hdr_wait) begin
        unique case (word_index_q)
          3'd0: record_q.magic <= io_data;
          3'd1: record_q.module_id[63:0] <= io_data;
          3'd2: record_q.module_id[127:64] <= io_data;
          3'd3: begin record_q.mapping_generation <= io_data[63:32]; record_q.module_id[159:128] <= io_data[31:0]; end
          3'd4: record_q.generation <= io_data;
          3'd5: record_q.image_bytes <= io_data;
          3'd6: begin record_q.image_crc <= io_data[63:32]; record_q.record_crc <= io_data[31:0]; end
          3'd7: record_q.marker <= io_data;
        endcase
      end
      if (ev_set_icrc) record_q.image_crc  <= ~crc_q;
      if (ev_set_rcrc) record_q.record_crc <= ~crc_q;
      if (ev_set_mark) record_q.marker     <= exp_marker_w;
    end
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_best_rec
    if (!rst_ni)                          best_q <= '0;
    else if (ev_rec_start)                best_q <= '0;
    else if (ev_vfy_best || ev_pub_commit) best_q <= record_q;
  end

  wire [31:0] crc_next_w   = crc2(crc_q, shift_q[1:0]);
  wire [63:0] rec_crc_word = (word_index_q == 3'd6) ? {32'd0, record_q.image_crc} : rec_wdata_mux;
  wire        crc_init_one = !abort_rec_w && (
      ev_rec_start ||
      ((state_q == ECheckHeader) && hdr_valid_w && hdr_match_w) ||
      ((state_q == EVerifyData) && crc_match_w && (purpose_q != PRecovery)) ||
      ev_next_slot0 || ev_idle_rst ||
      ((state_q == EInvalidateFlushWait) && io_response && !io_error) ||
      ((state_q == ECopyFlushWait) && io_response && !io_error));
  wire crc_step_en  = !abort_rec_w && (state_q == ECrc);
  wire data_cap_en  = !abort_rec_w && io_response && !io_error &&
                      ((state_q == EDataWait) || (state_q == ECopyRamWait));
  wire hdr_shift_en = !abort_rec_w && (state_q == EHeaderWait) &&
                      io_response && !io_error && (word_index_q != 3'd7);
  wire bld_shift_en = !abort_rec_w && (state_q == EBuildCrc);

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_crc_reg
    if (!rst_ni)           crc_q <= 32'h0;
    else if (crc_init_one) crc_q <= '1;
    else if (crc_step_en)  crc_q <= crc_next_w;
  end

  for (genvar b = 0; b < 8; b++) begin : gen_sh_data_b
    logic dc_b, hs_b, bs_b, cs_b;
    assign dc_b = data_cap_en;
    assign hs_b = hdr_shift_en;
    assign bs_b = bld_shift_en;
    assign cs_b = crc_step_en;
    localparam int H_HI = (b < 4) ? (32 + b*8) : (b*8);
    localparam int S_LO = (b == 7) ? 58 : (b*8 + 2);
    localparam int S_W  = (b == 7) ? 6  : 8;
    wire [7:0] hdr_sh_byte = (word_index_q == 3'd6)
                           ? ((b < 4) ? io_data[H_HI +: 8] : 8'h00)
                           : io_data[b*8 +: 8];
    wire [7:0] shr2_byte   = (b == 7) ? {2'b00, shift_q[63:58]}
                                      : 8'(shift_q[S_LO +: S_W]);
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_dat_b
      if (!rst_ni)   data_q[b*8 +: 8] <= '0;
      else if (dc_b) data_q[b*8 +: 8] <= io_data[b*8 +: 8];
    end
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_shf_b
      if (!rst_ni)   shift_q[b*8 +: 8] <= '0;
      else if (dc_b) shift_q[b*8 +: 8] <= io_data[b*8 +: 8];
      else if (hs_b) shift_q[b*8 +: 8] <= hdr_sh_byte;
      else if (bs_b) shift_q[b*8 +: 8] <= rec_crc_word[b*8 +: 8];
      else if (cs_b) shift_q[b*8 +: 8] <= shr2_byte;
    end
  end

  // pragma translate_off
  struct packed {
    logic [2:0]    word_index;
    logic [IW-1:0] index;
  } q;
  assign q.word_index = word_index_q;
  assign q.index      = index_q;
  // pragma translate_on
endmodule
