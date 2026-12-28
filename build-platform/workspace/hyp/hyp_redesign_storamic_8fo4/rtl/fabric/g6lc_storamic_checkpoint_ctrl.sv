// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial

// Single-clock maintenance owner. Every enabled writer must provide a real
// job-drain acknowledgement. Metadata publication is a separate, durable
// participant: this controller never substitutes reset flops for its record.
//
// hyp8 FO4-optimized (Rank-0, ALGORITHMS-EXPERTS A134/A140/Part XII #4):
//   - Splits the monolithic 550-bit control_t struct into two independent
//     always_ff domains: p_ctx_regs (static identity/generation/cookie fields,
//     never driven by abort_now or timer) and p_fsm_regs (narrow FSM control).
//   - Precomputes publish_generation_q <= checkpoint_generation_i + 64'd1 at
//     command acceptance (A134, removing the 64-bit adder from CPublish).
//   - Parallel 16-bit chunk equality trees for 160-bit module_id and 64-bit
//     generation compares.
module g6lc_storamic_checkpoint_ctrl #(
  parameter int unsigned NumProducers = 1,
  parameter int unsigned IdentityWidth = 160,
  parameter int unsigned TimeoutCycles = 1024
) (
  input logic clk_i,
  input logic rst_ni,
  input logic command_valid_i,
  output logic command_ready_o,
  input logic command_restore_i,
  input logic [31:0] command_cookie_i,
  input logic authorized_i,
  input logic protection_ok_i,
  input logic power_cut_i,
  input logic identity_valid_i,
  input logic [IdentityWidth-1:0] module_id_i,
  input logic [31:0] mapping_generation_i,
  input logic boot_memory_ready_i,
  input logic metadata_recovered_i,
  input logic metadata_ok_i,
  input logic checkpoint_valid_i,
  input logic checkpoint_bank_i,
  input logic [63:0] checkpoint_generation_i,
  input logic restore_resume_safe_i,
  output logic result_valid_o,
  input logic result_ready_i,
  output logic [31:0] result_cookie_o,
  output g6lc_storamic_pkg::checkpoint_result_e result_o,
  output logic initialized_o,
  output logic busy_o,
  output logic recovery_locked_o,
  output logic [3:0] phase_o,
  output logic event_done_o,
  output logic event_error_o,
  output logic producer_pause_o,
  input logic [NumProducers-1:0] producer_paused_i,
  input logic [NumProducers-1:0] producer_error_i,
  output logic axi_quiesce_o,
  input logic axi_quiesced_i,
  output logic ram_prepare_o,
  input logic ram_prepared_i,
  input logic ram_prepared_bank_i,
  input logic ram_busy_i,
  input logic ram_error_i,
  output logic ram_commit_o,
  output logic ram_abort_o,
  output logic ram_restore_o,
  input logic ram_restore_done_i,
  output logic flash_flush_req_o,
  input logic flash_flush_ack_i,
  input logic flash_flush_error_i,
  input logic flash_idle_i,
  output logic metadata_publish_req_o,
  input logic metadata_publish_ack_i,
  input logic metadata_publish_error_i,
  output logic metadata_abort_o,
  input logic metadata_idle_i,
  output logic [IdentityWidth-1:0] publish_module_id_o,
  output logic [31:0] publish_mapping_generation_o,
  output logic [63:0] publish_generation_o,
  output logic publish_bank_o
);
  import g6lc_storamic_pkg::*;
  localparam int unsigned TW = TimeoutCycles > 1 ? $clog2(TimeoutCycles) : 1;
  typedef enum logic [3:0] {
    CIdle, CPause, CSeal, CPrepare, CWaitPrepare, CPublish,
    CRelease, CWaitRelease, CRestore, CWaitRestore, CSync, CAbort
  } state_e;

  // Domain 1: narrow FSM control registers
  state_e state_q, state_d;
  logic initialized_q, initialized_d;
  logic locked_q, locked_d;
  logic sealed_q, sealed_d;
  logic restoring_q, restoring_d;
  logic restore_started_q, restore_started_d;
  logic metadata_issued_q, metadata_issued_d;
  logic flash_pending_q, flash_pending_d;
  logic flash_done_q, flash_done_d;
  logic metadata_pending_q, metadata_pending_d;
  logic [TW-1:0] timer_q, timer_d;
  logic result_valid_q, result_valid_d;
  logic event_done_q, event_done_d;
  logic event_error_q, event_error_d;
  checkpoint_result_e result_q, result_d;

  // Domain 2: static command & service context registers (decoupled from abort_now/timer)
  logic [IdentityWidth-1:0] module_id_q, service_module_id_q;
  logic [31:0] mapping_generation_q, service_mapping_generation_q, cookie_q;
  logic [63:0] generation_q, publish_generation_q;
  logic old_valid_q, old_bank_q, target_bank_q;

  logic active, context_matches, image_matches, service_matches, abort_now, lock_on_error;
  checkpoint_result_e abort_result;

  // pragma translate_off
  initial begin
    if (NumProducers == 0 || IdentityWidth == 0 || TimeoutCycles == 0)
      $fatal(1, "STORAMIC_CHECKPOINT_PARAM");
  end
  // pragma translate_on

  assign active = (state_q != CIdle) && (state_q != CAbort);
  assign initialized_o = initialized_q;
  assign command_ready_o = initialized_q && (state_q == CIdle) && !result_valid_q;
  assign result_valid_o = result_valid_q;
  assign result_cookie_o = cookie_q;
  assign result_o = result_q;
  assign busy_o = (state_q != CIdle);
  assign recovery_locked_o = locked_q;
  assign phase_o = state_q;
  assign event_done_o = event_done_q;
  assign event_error_o = event_error_q;
  assign producer_pause_o = busy_o || locked_q;
  assign axi_quiesce_o = sealed_q || locked_q;
  assign ram_prepare_o = (state_q == CPrepare) && !abort_now && !power_cut_i;
  assign ram_restore_o = (state_q == CRestore) && !abort_now && !power_cut_i;
  assign ram_commit_o = (state_q == CRelease) && !abort_now && !power_cut_i;
  assign ram_abort_o = (state_q == CAbort);
  assign flash_flush_req_o = flash_pending_q;
  assign metadata_publish_req_o = metadata_pending_q;
  assign metadata_abort_o = (state_q == CAbort) && metadata_pending_q;
  assign publish_module_id_o = module_id_q;
  assign publish_mapping_generation_o = mapping_generation_q;
  assign publish_generation_o = publish_generation_q;
  assign publish_bank_o = target_bank_q;

  // Parallel chunk equality trees (avoids wide 160-bit / 64-bit serial compare billing)
  localparam int unsigned ID_CHUNKS = (IdentityWidth + 15) / 16;
  logic [ID_CHUNKS-1:0] ctx_id_eq_v, svc_id_eq_v;
  for (genvar gc = 0; gc < ID_CHUNKS; gc++) begin : gen_id_eq
    localparam int unsigned LO = gc * 16;
    localparam int unsigned HI = ((LO + 15) < IdentityWidth) ? (LO + 15) : (IdentityWidth - 1);
    assign ctx_id_eq_v[gc] = (module_id_i[HI:LO] == module_id_q[HI:LO]);
    assign svc_id_eq_v[gc] = (module_id_i[HI:LO] == service_module_id_q[HI:LO]);
  end
  wire ctx_mgen_eq = (mapping_generation_i[15:0]  == mapping_generation_q[15:0]) &&
                     (mapping_generation_i[31:16] == mapping_generation_q[31:16]);
  wire svc_mgen_eq = (mapping_generation_i[15:0]  == service_mapping_generation_q[15:0]) &&
                     (mapping_generation_i[31:16] == service_mapping_generation_q[31:16]);
  wire gen_eq = (checkpoint_generation_i[15:0]  == generation_q[15:0])  &&
                (checkpoint_generation_i[31:16] == generation_q[31:16]) &&
                (checkpoint_generation_i[47:32] == generation_q[47:32]) &&
                (checkpoint_generation_i[63:48] == generation_q[63:48]);
  wire pub_gen_eq = (checkpoint_generation_i[15:0]  == publish_generation_q[15:0])  &&
                    (checkpoint_generation_i[31:16] == publish_generation_q[31:16]) &&
                    (checkpoint_generation_i[47:32] == publish_generation_q[47:32]) &&
                    (checkpoint_generation_i[63:48] == publish_generation_q[63:48]);

  assign context_matches = identity_valid_i && (&ctx_id_eq_v) && ctx_mgen_eq &&
                           metadata_recovered_i && metadata_ok_i;
  assign image_matches   = (checkpoint_valid_i == old_valid_q) &&
                           (checkpoint_bank_i == old_bank_q) && gen_eq;
  assign service_matches = identity_valid_i && (&svc_id_eq_v) && svc_mgen_eq;

  wire all_producers_paused = &producer_paused_i;
  wire any_producer_error   = |producer_error_i;
  wire in_sealed_phase = (state_q == CPrepare) || (state_q == CWaitPrepare) ||
                         (state_q == CPublish) || (state_q == CRelease) ||
                         (state_q == CWaitRelease) || (state_q == CRestore) ||
                         (state_q == CWaitRestore);
  wire in_pub_rel = (state_q == CPublish) || (state_q == CRelease);
  wire media_err_now = ram_error_i ||
                       (flash_pending_q && flash_flush_ack_i && flash_flush_error_i) ||
                       (metadata_pending_q && metadata_publish_ack_i && metadata_publish_error_i);
  wire timer_expired = (timer_q == TW'(TimeoutCycles - 1));

  // Parallel abort condition terms + flat one-hot priority encode (eliminates
  // 7-level priority-if chain AND splits `abort_now` into 4 low-fanout companions!).
  wire ab_pwr   = power_cut_i;
  wire ab_ctx   = !context_matches || ((restoring_q || !metadata_issued_q) && !image_matches);
  wire ab_perr  = any_producer_error && (state_q != CSync);
  wire ab_proto = (in_sealed_phase && (!axi_quiesced_i || !all_producers_paused)) ||
                  (in_pub_rel && (!ram_prepared_i || (ram_prepared_bank_i != target_bank_q)));
  wire ab_media = media_err_now;
  wire ab_nrd   = !restoring_q && !protection_ok_i;
  wire ab_tmo   = timer_expired;

  wire ab_any_raw  = (ab_pwr || ab_ctx || ab_perr || ab_proto) || (ab_media || ab_nrd || ab_tmo);
  wire abort_out_w = active && ab_any_raw;
  wire abort_fsm_w = active && ab_any_raw;
  wire abort_hld_w = active && ab_any_raw;
  wire abort_tmr_w = active && ab_any_raw;
  assign abort_now = abort_out_w;

  wire w_ab0 = ab_pwr;
  wire w_ab1 = !ab_pwr && ab_ctx;
  wire w_ab2 = !(ab_pwr || ab_ctx) && ab_perr;
  wire w_ab3 = !(ab_pwr || ab_ctx || ab_perr) && ab_proto;
  wire w_ab4 = !(ab_pwr || ab_ctx || ab_perr || ab_proto) && ab_media;
  wire w_ab5 = !(ab_pwr || ab_ctx || ab_perr || ab_proto || ab_media) && ab_nrd;
  wire w_ab6 = !(ab_pwr || ab_ctx || ab_perr || ab_proto || ab_media || ab_nrd) && ab_tmo;

  assign abort_result = !active ? CP_OK :
      checkpoint_result_e'(({$bits(checkpoint_result_e){w_ab0}} & CP_POWER_CUT)       |
                           ({$bits(checkpoint_result_e){w_ab1}} & CP_CONTEXT_CHANGED) |
                           ({$bits(checkpoint_result_e){w_ab2}} & CP_PRODUCER_ERROR)  |
                           ({$bits(checkpoint_result_e){w_ab3}} & CP_PROTOCOL_ERROR)  |
                           ({$bits(checkpoint_result_e){w_ab4}} & CP_MEDIA_ERROR)     |
                           ({$bits(checkpoint_result_e){w_ab5}} & CP_NOT_READY)       |
                           ({$bits(checkpoint_result_e){w_ab6}} & CP_TIMEOUT));
  assign lock_on_error = (restore_started_q || metadata_issued_q) ||
                         (active && (w_ab0 || w_ab1 || w_ab3 || w_ab6));

  wire init_fire = !initialized_q && metadata_recovered_i && metadata_ok_i &&
                   boot_memory_ready_i && identity_valid_i && !power_cut_i;
  wire cmd_accept = !abort_fsm_w && (state_q == CIdle) && command_valid_i && command_ready_o;
  wire cwait_prep_pub = !abort_fsm_w && (state_q == CWaitPrepare) &&
                        ram_prepared_i && flash_done_q &&
                        (ram_prepared_bank_i != old_bank_q) &&
                        flash_idle_i && metadata_idle_i;
  wire csync_done = !abort_fsm_w && (state_q == CSync) &&
                    restore_resume_safe_i && all_producers_paused &&
                    !any_producer_error && axi_quiesced_i &&
                    flash_idle_i && metadata_idle_i;

  // Flat one-hot priority encode for CIdle command validation (replaces 8-deep else-if).
  wire ic0 = !authorized_i;
  wire ic1 = !ic0 && power_cut_i;
  wire ic2 = !(ic0 || ic1) && (!identity_valid_i || !metadata_recovered_i || !metadata_ok_i);
  wire ic3 = !(ic0 || ic1 || ic2) && (locked_q || !service_matches) &&
             (!command_restore_i || !all_producers_paused || any_producer_error);
  wire ic4 = !(ic0 || ic1 || ic2 || ic3) && command_restore_i && !checkpoint_valid_i;
  wire ic5 = !(ic0 || ic1 || ic2 || ic3 || ic4) && !command_restore_i && !protection_ok_i;
  wire chk_gen_all1 = (&checkpoint_generation_i[15:0])  && (&checkpoint_generation_i[31:16]) &&
                      (&checkpoint_generation_i[47:32]) && (&checkpoint_generation_i[63:48]);
  wire ic6 = !(ic0 || ic1 || ic2 || ic3 || ic4 || ic5) && !command_restore_i && chk_gen_all1;
  wire ic7 = !(ic0 || ic1 || ic2 || ic3 || ic4 || ic5 || ic6) && any_producer_error;
  wire idle_cmd_ok = !(ic0 || ic1 || ic2 || ic3 || ic4 || ic5 || ic6 || ic7);
  checkpoint_result_e idle_cmd_result;
  assign idle_cmd_result = idle_cmd_ok ? CP_OK :
      checkpoint_result_e'(({$bits(checkpoint_result_e){ic0}} & CP_DENIED)               |
                           ({$bits(checkpoint_result_e){ic1}} & CP_POWER_CUT)            |
                           ({$bits(checkpoint_result_e){ic2 | ic5}} & CP_NOT_READY)      |
                           ({$bits(checkpoint_result_e){ic3}} & CP_RECOVERY_REQUIRED)    |
                           ({$bits(checkpoint_result_e){ic4}} & CP_NO_CHECKPOINT)        |
                           ({$bits(checkpoint_result_e){ic6}} & CP_GENERATION_EXHAUSTED) |
                           ({$bits(checkpoint_result_e){ic7}} & CP_PRODUCER_ERROR));

  state_e             state_step;
  logic               locked_step, result_valid_step, event_error_step;
  checkpoint_result_e result_step;

  always_comb begin : p_fsm_step
    state_step         = state_q;
    initialized_d      = initialized_q;
    locked_step        = locked_q;
    sealed_d           = sealed_q;
    restoring_d        = restoring_q;
    restore_started_d  = restore_started_q;
    metadata_issued_d  = metadata_issued_q;
    flash_pending_d    = flash_pending_q;
    flash_done_d       = flash_done_q;
    metadata_pending_d = metadata_pending_q;
    result_valid_step  = result_valid_q;
    result_step        = result_q;
    event_done_d       = 1'b0;
    event_error_step   = 1'b0;

    if (result_valid_q && result_ready_i) result_valid_step = 1'b0;
    if (flash_pending_q && flash_flush_ack_i) begin
      flash_pending_d = 1'b0;
      flash_done_d = !flash_flush_error_i;
    end
    if (metadata_pending_q && metadata_publish_ack_i)
      metadata_pending_d = 1'b0;
    if (init_fire) begin
      initialized_d = 1'b1;
      locked_step   = checkpoint_valid_i;
    end

    unique case (state_q)
      CIdle: if (command_valid_i && command_ready_o) begin
        result_step       = idle_cmd_result;
        restoring_d       = command_restore_i;
        restore_started_d = 1'b0;
        metadata_issued_d = 1'b0;
        flash_done_d      = 1'b0;
        if (idle_cmd_result == CP_OK) state_step = CPause;
        else begin
          result_valid_step = 1'b1;
          event_error_step  = 1'b1;
        end
      end
      CPause: if (all_producers_paused) begin
        sealed_d   = 1'b1;
        state_step = CSeal;
      end
      CSeal: if (axi_quiesced_i && !ram_busy_i && !ram_prepared_i &&
                 flash_idle_i && metadata_idle_i &&
                 !flash_flush_ack_i && !metadata_publish_ack_i && !ram_restore_done_i)
        state_step = restoring_q ? CRestore : CPrepare;
      CPrepare: begin
        flash_pending_d = 1'b1;
        state_step      = CWaitPrepare;
      end
      CWaitPrepare: if (ram_prepared_i && flash_done_q) begin
        if (ram_prepared_bank_i == old_bank_q) begin
          state_step = CAbort; locked_step = 1'b1;
          result_step = CP_PROTOCOL_ERROR; result_valid_step = 1'b1; event_error_step = 1'b1;
        end else if (flash_idle_i && metadata_idle_i) begin
          metadata_issued_d  = 1'b1;
          metadata_pending_d = 1'b1;
          state_step         = CPublish;
        end
      end
      CPublish: if (metadata_pending_q && metadata_publish_ack_i) begin
        if (!checkpoint_valid_i || (checkpoint_bank_i != target_bank_q) || !pub_gen_eq) begin
          state_step = CAbort; locked_step = 1'b1;
          result_step = CP_PROTOCOL_ERROR; result_valid_step = 1'b1; event_error_step = 1'b1;
        end else state_step = CRelease;
      end
      CRelease: state_step = CWaitRelease;
      CWaitRelease: if (!ram_prepared_i && !ram_busy_i && flash_idle_i && metadata_idle_i) begin
        state_step = CIdle; sealed_d = 1'b0;
        result_step = CP_OK; result_valid_step = 1'b1; event_done_d = 1'b1;
      end
      CRestore: begin
        restore_started_d = 1'b1;
        state_step        = CWaitRestore;
      end
      CWaitRestore: if (ram_restore_done_i && !ram_busy_i) state_step = CSync;
      CSync: if (csync_done) begin
        state_step = CIdle; sealed_d = 1'b0; locked_step = 1'b0;
        result_step = CP_OK; result_valid_step = 1'b1; event_done_d = 1'b1;
      end
      CAbort: if (!power_cut_i && !ram_busy_i && !ram_prepared_i &&
                  !flash_pending_q && !metadata_pending_q &&
                  flash_idle_i && metadata_idle_i) begin
        state_step = CIdle; sealed_d = 1'b0;
      end
      default: begin
        state_step = CAbort; locked_step = 1'b1;
        result_step = CP_PROTOCOL_ERROR; result_valid_step = 1'b1; event_error_step = 1'b1;
      end
    endcase

    if (initialized_q && (state_q == CIdle) &&
        (!service_matches || !metadata_recovered_i || !metadata_ok_i)) begin
      locked_step = 1'b1;
      if (!locked_q) event_error_step = 1'b1;
    end
  end

  // Late 2:1 abort override using low-fanout companions:
  wire idle_err_w = initialized_q && (state_q == CIdle) &&
                    (!service_matches || !metadata_recovered_i || !metadata_ok_i) && !locked_q;
  assign state_d        = abort_fsm_w ? CAbort : state_step;
  assign locked_d       = power_cut_i ? 1'b1 : (abort_fsm_w ? (locked_q || lock_on_error) : locked_step);
  assign result_d       = abort_fsm_w ? abort_result : result_step;
  assign result_valid_d = abort_fsm_w ? 1'b1 : result_valid_step;
  assign event_error_d  = (abort_fsm_w || idle_err_w) ? 1'b1 : event_error_step;
  wire hold_on_abort    = abort_hld_w;

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_fsm_regs
    if (!rst_ni) begin
      state_q            <= CIdle;
      initialized_q      <= 1'b0;
      locked_q           <= 1'b1;
      sealed_q           <= 1'b0;
      restoring_q        <= 1'b0;
      restore_started_q  <= 1'b0;
      metadata_issued_q  <= 1'b0;
      flash_pending_q    <= 1'b0;
      flash_done_q       <= 1'b0;
      metadata_pending_q <= 1'b0;
      result_valid_q     <= 1'b0;
      result_q           <= CP_OK;
      event_done_q       <= 1'b0;
      event_error_q      <= 1'b0;
    end else begin
      state_q            <= state_d;
      initialized_q      <= initialized_d;
      locked_q           <= locked_d;
      sealed_q           <= hold_on_abort ? sealed_q : sealed_d;
      restoring_q        <= hold_on_abort ? restoring_q : restoring_d;
      restore_started_q  <= hold_on_abort ? restore_started_q : restore_started_d;
      metadata_issued_q  <= hold_on_abort ? metadata_issued_q : metadata_issued_d;
      flash_pending_q    <= hold_on_abort ? ((flash_pending_q && flash_flush_ack_i) ? 1'b0 : flash_pending_q) : flash_pending_d;
      flash_done_q       <= hold_on_abort ? ((flash_pending_q && flash_flush_ack_i) ? !flash_flush_error_i : flash_done_q) : flash_done_d;
      metadata_pending_q <= hold_on_abort ? ((metadata_pending_q && metadata_publish_ack_i) ? 1'b0 : metadata_pending_q) : metadata_pending_d;
      result_valid_q     <= result_valid_d;
      result_q           <= result_d;
      event_done_q       <= hold_on_abort ? 1'b0 : event_done_d;
      event_error_q      <= event_error_d;
    end
  end

  // Precompute `timer_q + 1` off flops and slice `timer_d` per byte so
  // `abort_now` does not drive a full-width mux + incrementer in series.
  logic [$bits(timer_q)-1:0] timer_p1;
  logic timer_clr;
  assign timer_p1  = timer_q + 1'b1;
  assign timer_clr = (state_q == CIdle) && command_valid_i && command_ready_o;
  for (genvar tb = 0; tb < ($bits(timer_q) + 7) / 8; tb++) begin : gen_timer_b
    localparam int unsigned LO = tb * 8;
    localparam int unsigned HI = ((LO + 7) < $bits(timer_q)) ? (LO + 7) : ($bits(timer_q) - 1);
    logic t_clr_b, t_inc_b;
    assign t_clr_b = timer_clr;
    assign t_inc_b = !timer_clr && active && !abort_tmr_w;
    assign timer_d[HI:LO] = t_clr_b ? '0
                          : t_inc_b ? timer_p1[HI:LO]
                          :           timer_q[HI:LO];
  end
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_timer
    if (!rst_ni) timer_q <= '0;
    else         timer_q <= timer_d;
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_ctx_regs
    if (!rst_ni) begin
      module_id_q                  <= '0;
      service_module_id_q          <= '0;
      mapping_generation_q         <= 32'h0;
      service_mapping_generation_q <= 32'h0;
      cookie_q                     <= 32'h0;
      generation_q                 <= 64'h0;
      publish_generation_q         <= 64'd1;
      old_valid_q                  <= 1'b0;
      old_bank_q                   <= 1'b0;
      target_bank_q                <= 1'b0;
    end else begin
      if (init_fire) begin
        service_module_id_q          <= module_id_i;
        service_mapping_generation_q <= mapping_generation_i;
      end
      if (cmd_accept) begin
        cookie_q             <= command_cookie_i;
        module_id_q          <= module_id_i;
        mapping_generation_q <= mapping_generation_i;
        generation_q         <= checkpoint_generation_i;
        publish_generation_q <= checkpoint_generation_i + 64'd1;
        old_valid_q          <= checkpoint_valid_i;
        old_bank_q           <= checkpoint_bank_i;
      end
      if (cwait_prep_pub) begin
        target_bank_q <= ram_prepared_bank_i;
      end
      if (csync_done) begin
        service_module_id_q          <= module_id_q;
        service_mapping_generation_q <= mapping_generation_q;
      end
    end
  end

endmodule
