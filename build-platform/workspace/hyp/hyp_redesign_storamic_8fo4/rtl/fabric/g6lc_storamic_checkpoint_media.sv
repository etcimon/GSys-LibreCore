// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial

// SRAM-backed media model's record/backup owner, not a physical flash driver.
// The caller seals/drains all writers and arbitrates the existing command
// seams exclusively. Records are rediscovered from committed media on reset.
//
// hyp8 FO4-optimized (Rank-0, ALGORITHMS-EXPERTS A38/A134/A140/Part XII #4):
//   - Precomputes best_next_gen_q (A134) whenever best_q updates, removing
//     the 64-bit +1 adder from EIdle publish validation (L250).
//   - Parallel 16-bit chunk equality trees for 160-bit module_id and 64-bit
//     generation comparisons.
//   - Splits the monolithic ~1500-bit control_t into independent always_ff
//     domains (p_fsm, p_ctx, p_records, p_crc_data) so abort/CRC never fan
//     through the 1024-bit record/best structs.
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

  // Domain 1: narrow FSM control registers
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

  // Domain 2: context & generation registers
  logic [159:0] context_module_q;
  logic [31:0]  context_map_q, context_reset_q;
  logic [63:0]  foreign_generation_q, best_next_gen_q;

  // Domain 3: heavy record / best structs
  checkpoint_record_t record_q, best_q;

  // Domain 4: CRC & streaming word registers
  logic [63:0] shift_q, data_q;
  logic [31:0] crc_q;

  logic io_command, io_ready, io_ram, io_flush, io_write;
  logic [63:0] io_addr, io_write_data, io_data;
  logic io_response, io_error, context_matches, running;
  logic [63:0] record_base, image_base;

  assign record_base = image_bank_q ? Layout.record1 : Layout.record0;
  assign image_base  = image_bank_q ? Layout.image1  : Layout.image0;

  // Parallel 16-bit chunk equality trees for 160-bit module_id & 64-bit generation
  logic [9:0] ctx_mod_eq_v, pub_mod_eq_v;
  for (genvar gc = 0; gc < 10; gc++) begin : gen_mod_eq
    assign ctx_mod_eq_v[gc] = (context_module_q[gc*16 +: 16] == module_id_i[gc*16 +: 16]);
    assign pub_mod_eq_v[gc] = (publish_module_id_i[gc*16 +: 16] == module_id_i[gc*16 +: 16]);
  end
  wire ctx_map_eq = (context_map_q[15:0]  == mapping_generation_i[15:0]) &&
                    (context_map_q[31:16] == mapping_generation_i[31:16]);
  wire ctx_rst_eq = (context_reset_q[15:0]  == reset_generation_i[15:0]) &&
                    (context_reset_q[31:16] == reset_generation_i[31:16]);
  wire pub_map_eq = (publish_mapping_generation_i[15:0]  == mapping_generation_i[15:0]) &&
                    (publish_mapping_generation_i[31:16] == mapping_generation_i[31:16]);
  wire pub_gen_eq = (publish_generation_i[15:0]  == best_next_gen_q[15:0])  &&
                    (publish_generation_i[31:16] == best_next_gen_q[31:16]) &&
                    (publish_generation_i[47:32] == best_next_gen_q[47:32]) &&
                    (publish_generation_i[63:48] == best_next_gen_q[63:48]);

  assign context_matches = available_i && (&ctx_mod_eq_v) && ctx_map_eq && ctx_rst_eq;
  assign idle_o = (state_q == EIdle) && io_ready;
  assign recovered_o = recovered_q && context_matches;
  assign metadata_ok_o = ok_q && recovered_o;
  assign checkpoint_valid_o = best_valid_q && metadata_ok_o;
  assign checkpoint_bank_o = best_valid_q && best_q.generation[0];
  assign checkpoint_generation_o = best_valid_q ? best_q.generation : 64'd0;
  assign layout_legal_o = Layout.legal;
  assign user_capacity_bytes_o = Layout.user_bytes;
  assign reserved_bytes_o = Layout.reserved_bytes;
  assign maintenance_o = (mode_q != MRecover) && (state_q != EIdle);
  assign media_owned_o = ((state_q != EIdle) && (state_q != ERecoveryStart)) || !io_ready;
  assign restore_busy_o = (mode_q == MRestore) && (state_q != EIdle);
  assign degraded_o = degraded_q;
  assign publish_ack_o = pub_ack_q;
  assign publish_error_o = pub_error_q;
  assign restore_done_o = restore_done_q;
  assign restore_error_o = restore_error_q;
  assign error_event_o = error_event_q;
  assign phase_o = state_q;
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

  // Standalone combinational predicates (A38)
  wire abort_trig = running && (power_cut_i || !context_matches || !exclusive_i ||
      ((mode_q != MRecover) && abort_i) ||
      ((mode_q == MPublish) && (!protection_ok_i || !publish_req_i)));
  wire pub_req_bad = !metadata_ok_o || !exclusive_i || !protection_ok_i || degraded_q ||
      tag_exhausted_o || abort_i || restore_i || !(&pub_mod_eq_v) || !pub_map_eq ||
      (publish_bank_i != publish_generation_i[0]) ||
      (best_valid_q && (&best_q.generation)) || !pub_gen_eq;
  wire rst_req_bad = !checkpoint_valid_o || !exclusive_i || tag_exhausted_o || abort_i;
  wire hdr_valid_w = record_header_valid(record_q, slot_q, ~crc_q);
  wire hdr_match_w = record_matches(record_q, context_module_q, context_map_q, ImageBytes);
  wire idx_last_w  = (64'(index_q) == (ImageWords - 64'd1));
  wire crc_match_w = (~crc_q == record_q.image_crc);
  wire io_data_blank = (io_data == BlankWord);
  wire pub_done_err_w = error_q || power_cut_i || abort_i || !publish_req_i ||
                        !context_matches || !exclusive_i || !protection_ok_i;
  wire rst_done_err_w = error_q || power_cut_i || abort_i || !context_matches || !exclusive_i;
  wire rec_gt_for_w  = !foreign_seen_q || (record_q.generation > foreign_generation_q);
  wire rec_gt_best_w = !best_valid_q   || (record_q.generation > best_q.generation);
  wire best_gt_for_w = best_valid_q    && (best_q.generation > foreign_generation_q);

  // Separate domain write-enable strobes (decoded from state_q only)
  wire ev_rec_start  = !abort_trig && (state_q == ERecoveryStart) &&
                       io_ready && available_i && exclusive_i && !power_cut_i && store_idle_i;
  wire ev_hdr_wait   = !abort_trig && (state_q == EHeaderWait) && io_response && !io_error;
  wire ev_chk_for    = !abort_trig && (state_q == ECheckHeader) && hdr_valid_w && !hdr_match_w;
  wire ev_vfy_best   = !abort_trig && (state_q == EVerifyData) && crc_match_w && (purpose_q == PRecovery) && rec_gt_best_w;
  wire ev_next_slot0 = !abort_trig && (state_q == ENextSlot) && !slot_q;
  wire ev_idle_pub   = !abort_trig && (state_q == EIdle) && context_matches && !power_cut_i && publish_req_i;
  wire ev_idle_rst   = !abort_trig && (state_q == EIdle) && context_matches && !power_cut_i && !publish_req_i && restore_i;
  wire ev_pub_commit = !abort_trig && (state_q == EPubDone) && !pub_done_err_w;

  always_comb begin : p_fsm_next
    state_d        = state_q;
    crc_return_d   = crc_return_q;
    mode_d         = mode_q;
    purpose_d      = purpose_q;
    best_valid_d   = best_valid_q;
    recovered_d    = recovered_q;
    ok_d           = ok_q;
    degraded_d     = degraded_q;
    saw_nonblank_d = saw_nonblank_q;
    foreign_seen_d = foreign_seen_q;
    error_d        = error_q;
    needs_rescan_d = needs_rescan_q;
    slot_d         = slot_q;
    image_bank_d   = image_bank_q;
    slot_blank_d   = slot_blank_q;
    crc_step_d     = crc_step_q;
    word_index_d   = word_index_q;
    index_d        = index_q;
    pub_ack_d      = 1'b0;
    pub_error_d    = 1'b0;
    restore_done_d = 1'b0;
    restore_error_d= 1'b0;
    error_event_d  = 1'b0;

    io_command = 1'b0; io_ram = 1'b0; io_flush = 1'b0; io_write = 1'b0;
    io_addr = 64'h0; io_write_data = 64'h0;

    unique case (state_q)
      ERecoveryStart: if (io_ready && available_i && exclusive_i && !power_cut_i && store_idle_i) begin
        mode_d = MRecover;
        recovered_d = 1'b0; ok_d = 1'b0; best_valid_d = 1'b0;
        slot_d = 1'b0; image_bank_d = 1'b0; word_index_d = 3'd0;
        slot_blank_d = 1'b1; saw_nonblank_d = 1'b0; foreign_seen_d = 1'b0;
        error_d = 1'b0; needs_rescan_d = 1'b0;
        state_d = Layout.legal ? ERecoveryFlush : ERecoveryFinish;
      end
      ERecoveryFlush: if (io_ready) begin
        io_command = 1'b1; io_flush = 1'b1; state_d = ERecoveryFlushWait;
      end
      ERecoveryFlushWait: if (io_response && !io_error) state_d = EHeaderRead;
      EHeaderRead: if (io_ready) begin
        io_command = 1'b1; io_addr = record_base + {58'h0, word_index_q, 3'b000};
        state_d = EHeaderWait;
      end
      EHeaderWait: if (io_response && !io_error) begin
        saw_nonblank_d = saw_nonblank_q || !io_data_blank;
        slot_blank_d   = slot_blank_q && io_data_blank;
        if (word_index_q == 3'd7) state_d = ECheckHeader;
        else begin
          crc_step_d = 5'd0; crc_return_d = ENextHeaderWord; state_d = ECrc;
        end
      end
      ENextHeaderWord: begin word_index_d = word_index_q + 3'd1; state_d = EHeaderRead; end
      ECheckHeader: begin
        state_d = ENextSlot;
        if (hdr_valid_w) begin
          if (!hdr_match_w) begin
            foreign_seen_d = 1'b1;
          end else begin
            index_d = '0; purpose_d = PRecovery; state_d = EDataRead;
          end
        end else if (!slot_blank_q && (record_q.marker != 64'h0)) begin
          degraded_d = 1'b1; error_event_d = 1'b1;
        end
      end
      EDataRead: if (io_ready) begin
        io_command = 1'b1; io_addr = image_base + (64'(index_q) << 3); state_d = EDataWait;
      end
      EDataWait: if (io_response && !io_error) begin
        crc_step_d = 5'd0;
        crc_return_d = (purpose_q == PCopyRestore) ? EWriteRam : EDataNext;
        state_d = ECrc;
      end
      EDataNext: if (idx_last_w) state_d = EVerifyData;
                 else begin index_d = index_q + 1'b1; state_d = EDataRead; end
      EVerifyData: begin
        if (!crc_match_w) begin
          degraded_d = 1'b1; error_event_d = 1'b1;
          if (mode_q == MRecover) state_d = ENextSlot;
          else begin error_d = 1'b1; needs_rescan_d = 1'b1; state_d = ERestoreDone; end
        end else if (purpose_q == PRecovery) begin
          if (rec_gt_best_w) best_valid_d = 1'b1;
          state_d = ENextSlot;
        end else begin
          purpose_d = PCopyRestore; index_d = '0; state_d = EDataRead;
        end
      end
      ENextSlot: if (!slot_q) begin
        slot_d = 1'b1; image_bank_d = 1'b1; word_index_d = 3'd0;
        slot_blank_d = 1'b1; state_d = EHeaderRead;
      end else state_d = ERecoveryFinish;
      ERecoveryFinish: begin
        recovered_d = 1'b1;
        ok_d = Layout.legal && (best_valid_q || !saw_nonblank_q) &&
               (!foreign_seen_q || best_gt_for_w);
        state_d = EIdle;
      end
      EIdle: begin
        if (!context_matches || power_cut_i) begin
          recovered_d = 1'b0; mode_d = MRecover; state_d = ERecoveryStart;
        end else if (publish_req_i) begin
          mode_d = MPublish; error_d = pub_req_bad; needs_rescan_d = 1'b0;
          image_bank_d = publish_bank_i;
          state_d = pub_req_bad ? EPubDone : EInvalidate;
        end else if (restore_i) begin
          mode_d = MRestore; error_d = rst_req_bad; needs_rescan_d = 1'b0;
          image_bank_d = best_q.generation[0];
          index_d = '0; purpose_d = PVerifyRestore;
          state_d = rst_req_bad ? ERestoreDone : EDataRead;
        end
      end
      EInvalidate: if (io_ready) begin
        io_command = 1'b1; io_write = 1'b1; io_addr = record_base + 64'd56;
        state_d = EInvalidateWait;
      end
      EInvalidateWait: if (io_response && !io_error) state_d = EInvalidateFlush;
      EInvalidateFlush, ECopyFlush, EBodyFlush, ECommitFlush: if (io_ready) begin
        io_command = 1'b1; io_flush = 1'b1;
        unique case (state_q)
          EInvalidateFlush: state_d = EInvalidateFlushWait;
          ECopyFlush:       state_d = ECopyFlushWait;
          EBodyFlush:       state_d = EBodyFlushWait;
          default:          state_d = ECommitFlushWait;
        endcase
      end
      EInvalidateFlushWait: if (io_response && !io_error) begin
        index_d = '0; state_d = ECopyRamRead;
      end
      ECopyRamRead: if (io_ready) begin
        io_command = 1'b1; io_ram = 1'b1;
        io_addr = RamBaseOffset + (64'(index_q) << 3); state_d = ECopyRamWait;
      end
      ECopyRamWait: if (io_response && !io_error) begin
        crc_step_d = 5'd0; crc_return_d = ECopyNvmWrite; state_d = ECrc;
      end
      ECopyNvmWrite: if (io_ready) begin
        io_command = 1'b1; io_write = 1'b1;
        io_addr = image_base + (64'(index_q) << 3); io_write_data = data_q;
        state_d = ECopyNvmWait;
      end
      ECopyNvmWait: if (io_response && !io_error) begin
        if (idx_last_w) state_d = ECopyFlush;
        else begin index_d = index_q + 1'b1; state_d = ECopyRamRead; end
      end
      ECopyFlushWait: if (io_response && !io_error) begin
        word_index_d = 3'd0; state_d = EBuildCrc;
      end
      EBuildCrc: begin
        crc_step_d = 5'd0; crc_return_d = EBuildCrcNext; state_d = ECrc;
      end
      EBuildCrcNext: if (word_index_q == 3'd6) state_d = EBuildMarker;
                     else begin word_index_d = word_index_q + 3'd1; state_d = EBuildCrc; end
      EBuildMarker: begin
        word_index_d = 3'd0; state_d = EWriteBody;
      end
      EWriteBody: if (io_ready) begin
        io_command = 1'b1; io_write = 1'b1; io_addr = record_base + {58'h0, word_index_q, 3'b000};
        io_write_data = record_word(record_q, word_index_q); state_d = EWriteBodyWait;
      end
      EWriteBodyWait: if (io_response && !io_error) begin
        if (word_index_q == 3'd6) state_d = EBodyFlush;
        else begin word_index_d = word_index_q + 3'd1; state_d = EWriteBody; end
      end
      EBodyFlushWait: if (io_response && !io_error) state_d = ECommit;
      ECommit: if (io_ready) begin
        io_command = 1'b1; io_write = 1'b1; io_addr = record_base + 64'd56;
        io_write_data = record_q.marker; state_d = ECommitWait;
      end
      ECommitWait: if (io_response && !io_error) state_d = ECommitFlush;
      ECommitFlushWait: if (io_response && !io_error) state_d = EPubDone;
      EWriteRam: if (io_ready) begin
        io_command = 1'b1; io_ram = 1'b1; io_write = 1'b1;
        io_addr = RamBaseOffset + (64'(index_q) << 3); io_write_data = data_q;
        state_d = EWriteRamWait;
      end
      EWriteRamWait: if (io_response && !io_error) begin
        if (idx_last_w) begin
          if (!crc_match_w) begin
            error_d = 1'b1; needs_rescan_d = 1'b1; degraded_d = 1'b1; error_event_d = 1'b1;
          end
          state_d = ERestoreDone;
        end else begin index_d = index_q + 1'b1; state_d = EDataRead; end
      end
      ECrc: begin
        if (crc_step_q == 5'd31) state_d = crc_return_q;
        else crc_step_d = crc_step_q + 5'd1;
      end
      EAbort: if (io_ready && available_i && !power_cut_i) begin
        if (mode_q == MPublish) state_d = EPubDone;
        else if (mode_q == MRestore) state_d = ERestoreDone;
        else begin recovered_d = 1'b0; state_d = ERecoveryStart; end
      end
      EPubDone: begin
        pub_ack_d   = 1'b1;
        pub_error_d = pub_done_err_w;
        if (pub_done_err_w) begin
          error_event_d = 1'b1;
          if (power_cut_i || abort_i || !context_matches || !exclusive_i || !protection_ok_i)
            needs_rescan_d = 1'b1;
        end else begin
          best_valid_d = 1'b1; recovered_d = 1'b1; ok_d = 1'b1;
        end
        state_d = EWaitPubDrop;
      end
      EWaitPubDrop: if (!publish_req_i) begin
        if (needs_rescan_q) begin
          recovered_d = 1'b0; mode_d = MRecover; state_d = ERecoveryStart;
        end else state_d = EIdle;
      end
      ERestoreDone: begin
        restore_done_d  = 1'b1;
        restore_error_d = rst_done_err_w;
        if (rst_done_err_w) begin error_event_d = 1'b1; state_d = ERestoreDefer; end
        else state_d = EIdle;
      end
      ERestoreDefer: begin
        recovered_d = 1'b0; mode_d = MRecover; state_d = ERecoveryStart;
      end
      default: begin error_d = 1'b1; needs_rescan_d = 1'b1; state_d = EAbort; end
    endcase

    if (io_response && io_error && (state_q != EAbort)) begin
      if (!error_q && !power_cut_i && !abort_i && !tag_exhausted_o) degraded_d = 1'b1;
      error_event_d = 1'b1;
      if (state_q == ERecoveryFlushWait) begin
        recovered_d = 1'b1; ok_d = 1'b0; state_d = EIdle;
      end else if (mode_q == MRecover) begin saw_nonblank_d = 1'b1; state_d = ENextSlot; end
      else begin error_d = 1'b1; needs_rescan_d = 1'b1; state_d = EAbort; end
    end

    if (abort_trig) begin
      io_command = 1'b0; error_d = 1'b1; needs_rescan_d = 1'b1; state_d = EAbort;
    end
  end

  // Domain 1: narrow FSM control registers
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_fsm
    if (!rst_ni) begin
      state_q        <= ERecoveryStart;
      crc_return_q   <= ERecoveryStart;
      mode_q         <= MRecover;
      purpose_q      <= PRecovery;
      best_valid_q   <= 1'b0;
      recovered_q    <= 1'b0;
      ok_q           <= 1'b0;
      degraded_q     <= 1'b0;
      saw_nonblank_q <= 1'b0;
      foreign_seen_q <= 1'b0;
      error_q        <= 1'b0;
      needs_rescan_q <= 1'b0;
      slot_q         <= 1'b0;
      image_bank_q   <= 1'b0;
      slot_blank_q   <= 1'b0;
      crc_step_q     <= 5'd0;
      word_index_q   <= 3'd0;
      index_q        <= '0;
      pub_ack_q      <= 1'b0;
      pub_error_q    <= 1'b0;
      restore_done_q <= 1'b0;
      restore_error_q<= 1'b0;
      error_event_q  <= 1'b0;
    end else begin
      state_q        <= state_d;
      crc_return_q   <= crc_return_d;
      mode_q         <= mode_d;
      purpose_q      <= purpose_d;
      best_valid_q   <= best_valid_d;
      recovered_q    <= recovered_d;
      ok_q           <= ok_d;
      degraded_q     <= degraded_d;
      saw_nonblank_q <= saw_nonblank_d;
      foreign_seen_q <= foreign_seen_d;
      error_q        <= error_d;
      needs_rescan_q <= needs_rescan_d;
      slot_q         <= slot_d;
      image_bank_q   <= image_bank_d;
      slot_blank_q   <= slot_blank_d;
      crc_step_q     <= crc_step_d;
      word_index_q   <= word_index_d;
      index_q        <= index_d;
      pub_ack_q      <= pub_ack_d;
      pub_error_q    <= pub_error_d;
      restore_done_q <= restore_done_d;
      restore_error_q<= restore_error_d;
      error_event_q  <= error_event_d;
    end
  end

  // Domain 2: context & generation registers (H-PT1/H-PT4 split)
  wire [63:0] rec_gen_plus1_w = record_q.generation + 64'd1;
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_ctx
    if (!rst_ni) begin
      context_module_q     <= '0;
      context_map_q        <= 32'h0;
      context_reset_q      <= 32'h0;
      foreign_generation_q <= 64'h0;
    end else begin
      if (ev_rec_start) begin
        context_module_q     <= module_id_i;
        context_map_q        <= mapping_generation_i;
        context_reset_q      <= reset_generation_i;
        foreign_generation_q <= 64'h0;
      end else begin
        if (ev_chk_for && rec_gt_for_w)
          foreign_generation_q <= record_q.generation;
        if (ev_idle_pub)
          context_reset_q <= reset_generation_i;
      end
    end
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_best_gen
    if (!rst_ni)            best_next_gen_q <= 64'd1;
    else if (ev_rec_start)  best_next_gen_q <= 64'd1;
    else if (ev_vfy_best || ev_pub_commit)
                            best_next_gen_q <= rec_gen_plus1_w;
  end

  // Domain 3: heavy 512-bit record_q & best_q structs (isolated from abort/CRC)
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_records
    if (!rst_ni) begin
      record_q <= '0;
      best_q   <= '0;
    end else begin
      if (ev_rec_start) begin
        record_q <= '0;
        best_q   <= '0;
      end else if (ev_hdr_wait) begin
        record_q <= decode_word(record_q, word_index_q, io_data);
      end else if (ev_vfy_best) begin
        best_q <= record_q;
      end else if (ev_next_slot0) begin
        record_q <= '0;
      end else if (ev_idle_pub) begin
        record_q                    <= '0;
        record_q.magic              <= RecordMagic;
        record_q.module_id          <= publish_module_id_i;
        record_q.mapping_generation <= publish_mapping_generation_i;
        record_q.generation         <= publish_generation_i;
        record_q.image_bytes        <= ImageBytes;
      end else if (ev_idle_rst) begin
        record_q <= best_q;
      end else if (!abort_trig && (state_q == ECopyNvmWait) && io_response && !io_error && idx_last_w) begin
        record_q.image_crc <= ~crc_q;
      end else if (!abort_trig && (state_q == EBuildCrcNext) && (word_index_q == 3'd6)) begin
        record_q.record_crc <= ~crc_q;
      end else if (!abort_trig && (state_q == EBuildMarker)) begin
        record_q.marker <= commit_marker(record_q);
      end else if (ev_pub_commit) begin
        best_q <= record_q;
      end
    end
  end

  // Domain 4a/4b: separate crc_q and shift_q/data_q always_ff blocks (A38)
  wire [31:0] crc_next_w    = crc2(crc_q, shift_q[1:0]);
  wire [63:0] rec_crc_word  = record_crc_word(record_q, word_index_q);
  wire        crc_init_one  = !abort_trig && (
      ev_rec_start ||
      ((state_q == ECheckHeader) && hdr_valid_w && hdr_match_w) ||
      ((state_q == EVerifyData) && crc_match_w && (purpose_q != PRecovery)) ||
      ev_next_slot0 || ev_idle_rst ||
      ((state_q == EInvalidateFlushWait) && io_response && !io_error) ||
      ((state_q == ECopyFlushWait) && io_response && !io_error));
  wire        crc_step_en   = !abort_trig && (state_q == ECrc);
  wire        data_cap_en   = !abort_trig && io_response && !io_error &&
                              ((state_q == EDataWait) || (state_q == ECopyRamWait));
  wire        hdr_shift_en  = !abort_trig && (state_q == EHeaderWait) &&
                              io_response && !io_error && (word_index_q != 3'd7);
  wire        bld_shift_en  = !abort_trig && (state_q == EBuildCrc);

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_crc_reg
    if (!rst_ni)          crc_q <= 32'h0;
    else if (crc_init_one) crc_q <= '1;
    else if (crc_step_en)  crc_q <= crc_next_w;
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_shift_data
    if (!rst_ni) begin
      shift_q <= 64'h0;
      data_q  <= 64'h0;
    end else begin
      if (data_cap_en) begin
        data_q  <= io_data;
        shift_q <= io_data;
      end else if (hdr_shift_en) begin
        shift_q <= (word_index_q == 3'd6) ? {32'd0, io_data[63:32]} : io_data;
      end else if (bld_shift_en) begin
        shift_q <= rec_crc_word;
      end else if (crc_step_en) begin
        shift_q <= shift_q >> 2;
      end
    end
  end
  // pragma translate_off
  // Whitebox compatibility view for tb_g6lc_storamic_checkpoint_media probes.
  struct packed {
    logic [2:0]    word_index;
    logic [IW-1:0] index;
  } q;
  assign q.word_index = word_index_q;
  assign q.index      = index_q;
  // pragma translate_on
endmodule
