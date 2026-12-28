// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
// Table-driven Venus reply builder: executes the generated
// APU_VN_REPLY_ROM micro-program for a decoded apu_vn_op_t and writes
// the reply words into a caller-provided word-addressed window
// (rep_base_i .. rep_base_i+rep_len_i).  Semantics mirror the Python
// golden sim (vn_golden.py ReplySim):
//
//   ROM word {op[47:40], a[39:32], b[31:0]}:
//     RTYPE         : emit op.cmd_type
//     RRESULT       : emit result_i (VkResult from the sequencer)
//     RU32/RU64 a b : emit 1/2 words from src a:
//                     IMM -> op.imm[b], Q -> op.q[b], CNT -> op.cnt[b],
//                     CONST -> APU_VN_CONST[b] (u64 zero-extends),
//                     EXEC -> exec_w_i[] at a sequential cursor
//     RHANDLE a     : emit op.q[a] as u64
//     RPTR a b      : emit u64(pres[a]); absent -> mpc += b (skip the
//                     pointee program)
//     RCONST b={idx,cnt} : emit APU_VN_PROFILE[idx..idx+cnt)
//     RCHAIN b=tbl  : replay op.chain[] (absolute APU_VN_CHAIN indices):
//                     each recorded node's sType is looked up in the
//                     0-terminated reply table at b; a match emits
//                     {u64(1), sType} then the reply body at the
//                     entry's mpc runs; non-members (request-side
//                     chain nodes recorded by earlier PNEXT ops) are
//                     skipped.  Bodies nest (their own RCHAIN
//                     continues the same cursor) so headers come out
//                     forward and bodies in reverse; u64(0)
//                     terminates when no member node remains.
//     RBLOB a       : emit the recorded u64 element/byte count (CS
//                     words at off-2/off-1) then op.blob[a].words CS
//                     payload words, one per cycle through the CS read
//                     port
//     REXBUF a b    : emit u64(count) taken from exec_w_i, then
//                     ceil(count*b/4) exec words
//     REXEC b       : emit b exec words
//     RRET          : pop the return stack (chain body end)
//     REND          : program end
//
//   GENERATE_REPLY (op.cmd_flags[0]) clear, a faulted decode, or
//   reply_prog == 0 -> done immediately with rep_words_o = 0 and no
//   writes.  Overrun of rep_len_i, an exec buffer read past exec_n_i,
//   a bad chain index, a return-stack overflow, or an mpc out of ROM
//   bounds -> fault_o; the builder stops and reports rep_words_o so
//   the caller can discard the window.  No write is ever issued at or
//   past rep_len_i.
//
// Timing impact: all table lookups are combinational localparam muxes
// (REPLY_ROM 316x48, CHAIN 132x48, CONST 67x32, PROFILE 400x32); the
// per-cycle work is one word write plus one micro-op decision.  The
// widest cones are the reply-ROM word mux, the PROFILE copy mux and
// the exec-word select.  One CS read per cycle for RBLOB.
//
// Review checklist: async active-low reset; no latches; single
// always_ff plus combinational port steering; Enable=0 elaborates no
// datapath; done_o is a one-cycle pulse; rep_words_o held until the
// next start_i.

module g6lc_apu_vnrep
  import g6lc_apu_vn_pkg::*;
#(
  parameter bit          Enable       = 1'b0,
  parameter int unsigned ShaderLanes  = 8
) (
  input  logic        clk_i,
  input  logic        rst_ni,
  input  logic        start_i,
  input  apu_vn_op_t  op_i,
  input  logic [31:0] result_i,
  input  logic [APU_VN_EXEC_WORDS*32-1:0] exec_w_i,
  input  logic [15:0] exec_n_i,
  // §7b/5a-ii: per-element null-echo mask for the RBLOB out-id echo
  // of a multi-create (vkCreateComputePipelines).  Element i masked
  // -> its two id payload words echo 0 (VK_NULL_HANDLE).  Driven by
  // vnfront; zero for every other command.
  input  logic [31:0] rep_null_mask_i,
  input  logic [15:0] rep_base_i,
  input  logic [15:0] rep_len_i,
  input  logic [15:0] cs_base_i,   // command base: blob.off is
                                  // command-relative, echo reads at
                                  // cs_base_i + off - 2
  output logic        cs_re_o,
  output logic [15:0] cs_addr_o,
  input  logic        cs_ready_i,
  input  logic        cs_rvalid_i,
  input  logic [31:0] cs_rdata_i,
  input  logic        cs_err_i,
  output logic        rep_we_o,
  output logic [15:0] rep_addr_o,
  output logic [31:0] rep_wdata_o,
  input  logic        rep_ready_i,
  input  logic        rep_done_i,
  input  logic        rep_err_i,
  output logic        busy_o,
  output logic        done_o,
  output logic [15:0] rep_words_o,
  output logic        fault_o
);
  if (!Enable) begin : gen_off
    assign cs_re_o     = 1'b0;
    assign cs_addr_o   = '0;
    assign rep_we_o    = 1'b0;
    assign rep_addr_o  = '0;
    assign rep_wdata_o = '0;
    assign busy_o      = 1'b0;
    assign done_o      = 1'b0;
    assign rep_words_o = '0;
    assign fault_o     = 1'b0;
    apu_vn_op_t unused_op;
    logic unused;
    assign unused_op = op_i;
    assign unused = clk_i | rst_ni | start_i | cs_rdata_i[0] |
                    cs_ready_i | cs_rvalid_i | cs_err_i |
                    rep_ready_i | rep_done_i | rep_err_i |
                    (|result_i) | (|exec_n_i) | (|exec_w_i) |
                    (|rep_null_mask_i) |
                    (|rep_base_i) | (|rep_len_i) | (|cs_rdata_i) |
                    (|cs_base_i);
  end else begin : gen_on
    // reply micro-op encodings (must match gen_vn_tables.py REP_OPS)
    localparam logic [7:0] R_RTYPE   = 8'd1;
    localparam logic [7:0] R_RRESULT = 8'd2;
    localparam logic [7:0] R_RU32    = 8'd3;
    localparam logic [7:0] R_RU64    = 8'd4;
    localparam logic [7:0] R_RHANDLE = 8'd5;
    localparam logic [7:0] R_RPTR    = 8'd6;
    localparam logic [7:0] R_RCONST  = 8'd7;
    localparam logic [7:0] R_RCHAIN  = 8'd8;
    localparam logic [7:0] R_RBLOB   = 8'd9;
    localparam logic [7:0] R_REXBUF  = 8'd10;
    localparam logic [7:0] R_REND    = 8'd11;
    localparam logic [7:0] R_RRET    = 8'd12;
    localparam logic [7:0] R_REXEC   = 8'd13;
    // SRC encodings (must match gen_vn_tables.py SRC)
    localparam logic [7:0] S_IMM   = 8'd0;
    localparam logic [7:0] S_Q     = 8'd1;
    localparam logic [7:0] S_CNT   = 8'd2;
    localparam logic [7:0] S_CONST = 8'd3;
    localparam logic [7:0] S_EXEC  = 8'd4;

    typedef enum logic [3:0] {
      StIdle, StIdleChk, StOpF, StOp, StEmit2, StEmit3,
      StConstCp, StBlob, StXbuf,
      StChainScanF, StChainScan, StChainFetch, StChkNext,
      StDone
    } state_e;

    state_e        state_q;
    apu_vn_op_t    op_q;
    logic [31:0]   result_q;
    logic [15:0]   rep_base_q, rep_len_q;
    logic [15:0]   mpc_q;
    logic [15:0]   wpos_q, wpos_sh_q; // words emitted + low-fanout shadow copy!
    logic [15:0]   ecur_q;        // exec_w cursor
    logic [3:0]    cpos_q;        // op.chain[] cursor
    logic [15:0]   cs_base_q;     // command base for RBLOB echo
    logic [31:0]   tmp_q;         // staged second/third emit word
    logic [15:0]   cnt_q;         // remaining loop count
    logic [15:0]   ridx_q;        // loop index (profile copy)
    logic [31:0]   xbuf_cnt_q;    // REXBUF exec count
    logic [15:0]   aux_q;         // RPTR skip / REXBUF element bytes
    logic [15:0]   blob_off_q;    // CS read address cursor
    logic          blob_first_q;  // StBlob read-ahead marker
    logic [15:0]   blob_em_q;     // emitted-word index in this blob
    logic [4:0]    blob_el;       // blob element index (emitted word/2)
                                  // (0 = count hi; payload starts at 1)
    logic [15:0]   ret_stk_q [8];
    logic [3:0]    ret_sp_q;
    logic          fault_q;
    logic [15:0]   done_words_q;
    logic [15:0]   tcur_q;        // RCHAIN reply-table scan cursor
    logic [31:0]   node_st_q;     // recorded node's sType
    logic [15:0]   chain_tgt_q;   // matched reply-body mpc
    // §6c Settled bullet 3: both ports are now handshake ports —
    // rep_we_o/cs_re_o hold until rep_ready_i/cs_ready_i and each
    // request completes with exactly one rep_done_i/cs_rvalid_i pulse
    // (err flagged on *_err_i).  At most one request outstanding on
    // each port, so a write state advances on rep_done_i and StBlob
    // alternates read (-> rd_data_q) and write (-> wpos_q) phases.
    logic          rd_pend_q;     // CS request accepted, rsp pending
    logic          wr_pend_q;     // rep request accepted, rsp pending
    logic          blob_ph_q;     // StBlob: 0 = read phase, 1 = write
    logic [31:0]   rd_data_q;     // CS word captured at cs_rvalid_i

    // H-RL4 registered ROM word (decouples APU_VN_REPLY_ROM from rep_wdata_o & decode!)
    logic [47:0]   rom_q;
    assign blob_el = 5'((blob_em_q >> 1) - 16'd1);
    logic [7:0]    rom_op;
    logic [7:0]    rom_a;
    logic [31:0]   rom_b;
    assign rom_op = rom_q[47:40];
    assign rom_a  = rom_q[39:32];
    assign rom_b  = rom_q[31:0];

    // recorded node entry + reply-table scan word + profile word (H-RL7 registered ROMs!)
    logic [47:0]   chain_w, chain_w_q, scan_w, scan_w_q;
    wire  [47:0]   chain_raw_w = (cpos_q < op_q.chain_n) &&
                                 (32'(op_q.chain[cpos_q[2:0]]) < APU_VN_CHAIN_WORDS)
                                 ? APU_VN_CHAIN[op_q.chain[cpos_q[2:0]]
                                                [APU_VN_CHAIN_AW-1:0]] : 48'h0;
    wire  [47:0]   scan_raw_w  = (32'(tcur_q) < APU_VN_CHAIN_WORDS)
                                 ? APU_VN_CHAIN[tcur_q[APU_VN_CHAIN_AW-1:0]] : 48'h0;
    assign chain_w = chain_w_q;
    assign scan_w  = scan_w_q;

    localparam apu_vn_profile_t Profile = apu_vn_profile(ShaderLanes);
    logic [31:0]   prof_w, prof_w_q;
    wire  [15:0]   ridx_p1_w = ridx_q + 16'd1;
    assign prof_w  = prof_w_q;

    // H-RL4: pre-registered exec_w pair + wpos_ok_q + exec_ok_q + emits_word_q + blob0_q
    logic [31:0]   exec_lo_q, exec_hi_q, src_lo_q, src_hi_q;
    logic          rc_bad_q, rc_z_q, rc_one_q, rex_z_q, rex_one_q;
    logic          wpos_ok_q, exec_ok_q, emits_word_q, chain_zero_q;
    logic [15:0]   rc_ridx_q, rc_cnt_q, blob_off0_q, blob_cnt0_q;
    wire  [47:0]   rom_nxt_w = (32'(mpc_q) < APU_VN_REPLY_ROM_WORDS)
                             ? APU_VN_REPLY_ROM[mpc_q[APU_VN_REPLY_MPC_AW-1:0]] : 48'h0;
    wire  [7:0]    rn_op_w   = rom_nxt_w[47:40];
    wire  [7:0]    rn_a_w    = rom_nxt_w[39:32];
    wire  [31:0]   rn_b_w    = rom_nxt_w[31:0];
    wire  [15:0]   ecur_p1_w = ecur_q + 16'd1;
    wire  [15:0]   ecur_p2_w = ecur_q + 16'd2;
    wire  [31:0]   exec_cur_raw_w = (ecur_q < exec_n_i)    ? exec_w_i[32*ecur_q    +: 32] : 32'h0;
    wire  [31:0]   exec_p1_raw_w  = (ecur_p1_w < exec_n_i) ? exec_w_i[32*ecur_p1_w +: 32] : 32'h0;
    wire  [31:0]   exec_p2_raw_w  = (ecur_p2_w < exec_n_i) ? exec_w_i[32*ecur_p2_w +: 32] : 32'h0;
    logic [31:0]   exec_w;
    assign exec_w = exec_lo_q;

    // Pre-computed RU32/RU64 source words & exec_need in StOpF (from rom_nxt_w)
    logic [31:0]   src_lo_nxt_w, src_hi_nxt_w, src_lo, src_hi;
    always_comb begin
      case (rn_a_w)
        S_IMM:   src_lo_nxt_w = op_q.imm[rn_b_w[3:0]];
        S_Q:     src_lo_nxt_w = op_q.q[rn_b_w[2:0]][31:0];
        S_CNT:   src_lo_nxt_w = op_q.cnt[rn_b_w[1:0]];
        S_CONST: src_lo_nxt_w = rn_b_w < APU_VN_CONST_WORDS
                                ? APU_VN_CONST[rn_b_w[APU_VN_CONST_AW-1:0]]
                                : 32'h0;
        default: src_lo_nxt_w = exec_cur_raw_w;
      endcase
    end
    always_comb begin
      case (rn_a_w)
        S_Q:     src_hi_nxt_w = op_q.q[rn_b_w[2:0]][63:32];
        default: src_hi_nxt_w = (rn_a_w == S_EXEC) ? exec_p1_raw_w : 32'h0;
      endcase
    end
    assign src_lo = src_lo_q;
    assign src_hi = src_hi_q;

    logic [7:0]    exec_need_nxt_w;
    always_comb begin
      exec_need_nxt_w = 8'd0;
      if (rn_op_w == R_RU32 && rn_a_w == S_EXEC)
        exec_need_nxt_w = 8'd1;
      else if (rn_op_w == R_RU64 && rn_a_w == S_EXEC)
        exec_need_nxt_w = 8'd2;
      else if (rn_op_w == R_REXBUF)
        exec_need_nxt_w = 8'd1;
      else if (rn_op_w == R_REXEC)
        exec_need_nxt_w = 8'(rn_b_w > 32'd64 ? 32'd64 : rn_b_w);
    end

    wire emits_word_nxt_w = rn_op_w != R_REND && rn_op_w != R_RRET &&
                            rn_op_w != 8'h0 &&
                            !(rn_op_w == R_REXEC && rn_b_w == 32'h0) &&
                            !(rn_op_w == R_RCONST && rn_b_w[31:16] == 16'h0) &&
                            !(rn_op_w == R_RCHAIN && cpos_q < op_q.chain_n);
    logic          emits_word;
    assign emits_word = emits_word_q;

    assign busy_o = state_q != StIdle;

    logic          wpos_ok;
    assign wpos_ok = wpos_ok_q;

    logic          want_wr, raw_want_wr;
    always_comb begin
      cs_re_o     = 1'b0;
      cs_addr_o   = blob_off_q;
      raw_want_wr = 1'b0;
      rep_addr_o  = rep_base_q + wpos_q;
      rep_wdata_o = 32'h0;
      unique case (state_q)
        StOp: begin
          case (rom_op)
            R_RTYPE:        begin raw_want_wr = 1'b1; rep_wdata_o = op_q.cmd_type; end
            R_RRESULT:      begin raw_want_wr = 1'b1; rep_wdata_o = result_q; end
            R_RU32, R_RU64: begin raw_want_wr = 1'b1; rep_wdata_o = src_lo; end
            R_RHANDLE:      begin raw_want_wr = 1'b1; rep_wdata_o = op_q.q[rom_a[2:0]][31:0]; end
            R_RPTR:         begin raw_want_wr = 1'b1; rep_wdata_o = {31'h0, op_q.pres[rom_a[2:0]]}; end
            R_RCONST:       begin raw_want_wr = (rom_b[31:16] != 16'h0); rep_wdata_o = prof_w; end
            R_RCHAIN:       begin raw_want_wr = (cpos_q >= op_q.chain_n); rep_wdata_o = 32'h0; end
            R_REXBUF:       begin raw_want_wr = 1'b1; rep_wdata_o = exec_w; end
            R_REXEC:        begin raw_want_wr = (rom_b != 32'h0); rep_wdata_o = exec_w; end
            default: ;
          endcase
        end
        StEmit2, StEmit3: begin
          raw_want_wr = 1'b1;
          rep_wdata_o = tmp_q;
        end
        StConstCp: begin
          raw_want_wr = 1'b1;
          rep_wdata_o = prof_w;
        end
        StBlob: begin
          cs_re_o     = !blob_ph_q && !rd_pend_q && cnt_q != 16'h0;
          cs_addr_o   = blob_off_q;
          raw_want_wr = blob_ph_q;
          rep_wdata_o = rd_data_q;
        end
        StChainScan: begin
          raw_want_wr = (scan_w != 48'h0) && (scan_w[31:0] == node_st_q);
          rep_wdata_o = 32'h1;
        end
        StChkNext: begin
          raw_want_wr = (cpos_q >= op_q.chain_n);
          rep_wdata_o = 32'h0;
        end
        StXbuf: begin
          raw_want_wr = 1'b1;
          rep_wdata_o = exec_w;
        end
        default: ;
      endcase
      want_wr = raw_want_wr && wpos_ok_q;
    end
    assign rep_we_o = want_wr && !wr_pend_q;
    logic wr_done_ok, wr_done_err;
    assign wr_done_ok  = rep_done_i && !rep_err_i;
    assign wr_done_err = rep_done_i && rep_err_i;

    assign done_o      = state_q == StDone;
    assign fault_o     = fault_q;
    assign rep_words_o = done_words_q;

    // Low-FO4 16-bit shift-add ceil(xbuf_cnt_q * aux_q / 4) (eliminates 34x34 Mul!)
    wire [33:0] xb_p0_w = (aux_q[0]  ? {2'b0, xbuf_cnt_q}       : 34'h0) + (aux_q[1]  ? {1'b0, xbuf_cnt_q, 1'b0} : 34'h0);
    wire [33:0] xb_p1_w = (aux_q[2]  ? (34'(xbuf_cnt_q) << 2)   : 34'h0) + (aux_q[3]  ? (34'(xbuf_cnt_q) << 3)  : 34'h0);
    wire [33:0] xb_p2_w = (aux_q[4]  ? (34'(xbuf_cnt_q) << 4)   : 34'h0) + (aux_q[5]  ? (34'(xbuf_cnt_q) << 5)  : 34'h0);
    wire [33:0] xb_p3_w = (aux_q[6]  ? (34'(xbuf_cnt_q) << 6)   : 34'h0) + (aux_q[7]  ? (34'(xbuf_cnt_q) << 7)  : 34'h0);
    wire [33:0] xb_p4_w = (aux_q[8]  ? (34'(xbuf_cnt_q) << 8)   : 34'h0) + (aux_q[9]  ? (34'(xbuf_cnt_q) << 9)  : 34'h0);
    wire [33:0] xb_p5_w = (aux_q[10] ? (34'(xbuf_cnt_q) << 10)  : 34'h0) + (aux_q[11] ? (34'(xbuf_cnt_q) << 11) : 34'h0);
    wire [33:0] xb_p6_w = (aux_q[12] ? (34'(xbuf_cnt_q) << 12)  : 34'h0) + (aux_q[13] ? (34'(xbuf_cnt_q) << 13) : 34'h0);
    wire [33:0] xb_p7_w = (aux_q[14] ? (34'(xbuf_cnt_q) << 14)  : 34'h0) + (aux_q[15] ? (34'(xbuf_cnt_q) << 15) : 34'h0);
    wire [33:0] xbuf_wn_w = (((((xb_p0_w + xb_p1_w) + (xb_p2_w + xb_p3_w)) +
                              ((xb_p4_w + xb_p5_w) + (xb_p6_w + xb_p7_w)))) + 34'd3) >> 2;

    // H-PT1 + H-PT2: isolated rd_data_q, prof_w_q, ret_stk_q & state_out_q shadow
    wire [15:0] blob_em_nxt_w = blob_em_q + 16'd1;
    logic       blob_null_q;
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        rd_data_q   <= '0;
        blob_null_q <= 1'b0;
      end else begin
        if (state_q == StOp && rom_op == R_RBLOB)
          blob_null_q <= 1'b0;
        else if (state_q == StBlob && blob_ph_q && wpos_ok_q && rep_done_i && !rep_err_i)
          blob_null_q <= (|blob_em_nxt_w[15:1]) && rep_null_mask_i[5'(blob_em_nxt_w[5:1] - 5'd1)];
        if (state_q == StBlob && !blob_ph_q && cs_rvalid_i && !cs_err_i)
          rd_data_q <= blob_null_q ? 32'h0 : cs_rdata_i;
      end
    end

    wire [15:0] prof_idx_d_w = (state_q == StOpF) ? rom_nxt_w[15:0]
                             : (state_q == StOp)  ? rc_ridx_q : ridx_p1_w;
    wire        prof_ld_w    = (state_q == StOpF) ||
                               (state_q == StOp && rom_op == R_RCONST) ||
                               (state_q == StConstCp && rep_done_i);
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        prof_w_q <= '0;
      end else if (prof_ld_w) begin
        prof_w_q <= (~(|prof_idx_d_w[15:APU_VN_PROFILE_AW]) &&
                     (prof_idx_d_w[APU_VN_PROFILE_AW-1:0] < APU_VN_PROFILE_AW'(APU_VN_PROFILE_WORDS)))
                    ? Profile[prof_idx_d_w[APU_VN_PROFILE_AW-1:0]] : 32'h0;
      end
    end

    wire emit3_push_w = (state_q == StEmit3) && wpos_ok_q && !ret_sp_q[3] &&
                        rep_done_i && !rep_err_i;
    for (genvar gr = 0; gr < 8; gr++) begin : g_rep_stk
      always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni) ret_stk_q[gr] <= '0;
        else if (emit3_push_w && (ret_sp_q[2:0] == 3'(gr)))
          ret_stk_q[gr] <= mpc_q + 16'd1;
      end
    end

    wire [15:0] wpos_p1_w    = wpos_q + 16'd1;
    wire        wpos_p1_ok_w = (wpos_p1_w < rep_len_q);
    wire [15:0] entry_mpc_w  = APU_VN_REPLY_ENTRY[op_q.reply_prog[6:0]];

    // H-PT1: isolate start_i record capture (~600 bits!) from main FSM
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        op_q       <= '{fault: APU_VN_FAULT_NONE, default: '0};
        result_q   <= '0;
        rep_base_q <= '0;
        rep_len_q  <= '0;
        cs_base_q  <= '0;
      end else if (state_q == StIdle && start_i) begin
        op_q       <= op_i;
        result_q   <= result_i;
        rep_base_q <= rep_base_i;
        rep_len_q  <= rep_len_i;
        cs_base_q  <= cs_base_i;
      end
    end

    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        state_q      <= StIdle;
        mpc_q        <= '0;
        rom_q        <= '0;
        chain_w_q    <= '0;
        scan_w_q     <= '0;
        src_lo_q     <= '0;
        src_hi_q     <= '0;
        wpos_q       <= '0;
        wpos_sh_q    <= '0;
        wpos_ok_q    <= 1'b0;
        exec_ok_q    <= 1'b0;
        emits_word_q <= 1'b0;
        chain_zero_q <= 1'b0;
        blob_off0_q  <= '0;
        blob_cnt0_q  <= '0;
        ecur_q       <= '0;
        cpos_q       <= '0;
        tmp_q        <= '0;
        cnt_q        <= '0;
        ridx_q       <= '0;
        xbuf_cnt_q   <= '0;
        aux_q        <= '0;
        blob_off_q   <= '0;
        blob_first_q <= 1'b0;
        blob_em_q    <= '0;
        ret_sp_q     <= '0;
        fault_q      <= 1'b0;
        done_words_q <= '0;
        tcur_q       <= '0;
        node_st_q    <= '0;
        chain_tgt_q  <= '0;
        rd_pend_q    <= 1'b0;
        wr_pend_q    <= 1'b0;
        blob_ph_q    <= 1'b0;
        exec_lo_q    <= '0;
        exec_hi_q    <= '0;
        rc_bad_q     <= 1'b0;
        rc_z_q       <= 1'b0;
        rc_one_q     <= 1'b0;
        rex_z_q      <= 1'b0;
        rex_one_q    <= 1'b0;
        rc_ridx_q    <= '0;
        rc_cnt_q     <= '0;
      end else begin
        if (cs_rvalid_i)      rd_pend_q <= 1'b0;
        else if (cs_re_o && cs_ready_i) begin
          rd_pend_q  <= 1'b1;
          blob_off_q <= blob_off_q + 16'd1;
          if (blob_first_q) blob_first_q <= 1'b0;
          else              cnt_q        <= cnt_q - 16'd1;
        end
        if (rep_done_i)       wr_pend_q <= 1'b0;
        else if (rep_we_o && rep_ready_i) wr_pend_q <= 1'b1;
        unique case (state_q)
          StIdle: begin
            fault_q <= 1'b0;
            if (start_i) begin
              wpos_q       <= '0;
              wpos_sh_q    <= '0;
              wpos_ok_q    <= (rep_len_i != 16'h0);
              ecur_q       <= '0;
              cpos_q       <= '0;
              ret_sp_q     <= '0;
              done_words_q <= '0;
              state_q      <= StIdleChk;
            end
          end

          StIdleChk: begin
            if (op_q.fault != APU_VN_FAULT_NONE ||
                op_q.reply_prog == 8'h0 ||
                !op_q.cmd_flags[0] ||
                !wpos_ok_q) begin
              state_q <= StDone;
            end else if (op_q.reply_prog > 8'(APU_VN_REPLY_PROG_MAX) ||
                         entry_mpc_w == 16'hFFFF ||
                         32'(entry_mpc_w) >= APU_VN_REPLY_ROM_WORDS) begin
              fault_q <= 1'b1;
              state_q <= StDone;
            end else begin
              mpc_q   <= entry_mpc_w;
              state_q <= StOpF;
            end
          end

          StOpF: begin
            rom_q        <= rom_nxt_w;
            chain_w_q    <= chain_raw_w;
            chain_zero_q <= (chain_raw_w == 48'h0);
            src_lo_q     <= src_lo_nxt_w;
            src_hi_q     <= src_hi_nxt_w;
            exec_ok_q    <= (({1'b0, ecur_q} + {9'b0, exec_need_nxt_w}) <= {1'b0, exec_n_i});
            emits_word_q <= emits_word_nxt_w;
            blob_off0_q  <= cs_base_q + op_q.blob[rn_a_w[0]].off - 16'd2;
            blob_cnt0_q  <= 16'(op_q.blob[rn_a_w[0]].words) + 16'd1;
            rc_bad_q     <= (({1'b0, rom_nxt_w[15:0]} + {1'b0, rom_nxt_w[31:16]}) > 17'(APU_VN_PROFILE_WORDS));
            rc_z_q       <= (rom_nxt_w[31:16] == 16'h0);
            rc_one_q     <= (rom_nxt_w[31:16] == 16'h1);
            rex_z_q      <= (rom_nxt_w[31:0] == 32'd0);
            rex_one_q    <= (rom_nxt_w[31:0] == 32'd1);
            rc_ridx_q    <= rom_nxt_w[15:0] + 16'd1;
            rc_cnt_q     <= rom_nxt_w[31:16] - 16'd1;
            exec_lo_q    <= exec_cur_raw_w;
            exec_hi_q    <= exec_p1_raw_w;
            state_q <= StOp;
          end

          StOp: begin
            if (32'(mpc_q) >= APU_VN_REPLY_ROM_WORDS) begin
              fault_q      <= 1'b1;
              done_words_q <= wpos_sh_q;
              state_q <= StDone;
            end else if (emits_word && !wpos_ok_q) begin
              fault_q      <= 1'b1;
              done_words_q <= wpos_sh_q;
              state_q <= StDone;
            end else if (!exec_ok_q) begin
              fault_q      <= 1'b1;
              done_words_q <= wpos_sh_q;
              state_q <= StDone;
            end else begin
              case (rom_op)
                R_RTYPE, R_RRESULT, R_RU32: begin
                  if (rep_done_i) begin
                    if (rep_err_i) begin
                      fault_q      <= 1'b1;
                      done_words_q <= wpos_sh_q;
                      state_q <= StDone;
                    end else begin
                      wpos_q <= wpos_p1_w; wpos_sh_q <= wpos_p1_w; wpos_ok_q <= wpos_p1_ok_w;
                      mpc_q <= mpc_q + 16'd1;
                      state_q <= StOpF;
                      if (rom_op == R_RU32 && rom_a == S_EXEC)
                        ecur_q <= ecur_q + 16'd1;
                    end
                  end
                end
                R_RU64: begin
                  if (rep_done_i) begin
                    if (rep_err_i) begin
                      fault_q      <= 1'b1;
                      done_words_q <= wpos_sh_q;
                      state_q <= StDone;
                    end else begin
                      wpos_q <= wpos_p1_w; wpos_sh_q <= wpos_p1_w; wpos_ok_q <= wpos_p1_ok_w;
                      tmp_q <= src_hi;
                      state_q <= StEmit2;
                      if (rom_a == S_EXEC)
                        ecur_q <= ecur_q + 16'd2;
                    end
                  end
                end
                R_RHANDLE: begin
                  if (rep_done_i) begin
                    if (rep_err_i) begin
                      fault_q      <= 1'b1;
                      done_words_q <= wpos_sh_q;
                      state_q <= StDone;
                    end else begin
                      wpos_q <= wpos_p1_w; wpos_sh_q <= wpos_p1_w; wpos_ok_q <= wpos_p1_ok_w;
                      tmp_q <= op_q.q[rom_a[2:0]][63:32];
                      state_q <= StEmit2;
                    end
                  end
                end
                R_RPTR: begin
                  if (rep_done_i) begin
                    if (rep_err_i) begin
                      fault_q      <= 1'b1;
                      done_words_q <= wpos_sh_q;
                      state_q <= StDone;
                    end else begin
                      wpos_q <= wpos_p1_w; wpos_sh_q <= wpos_p1_w; wpos_ok_q <= wpos_p1_ok_w;
                      tmp_q <= 32'h0;
                      aux_q <= rom_b[15:0];
                      state_q <= StEmit2;
                    end
                  end
                end
                R_RCONST: begin
                  if (rc_bad_q) begin
                    fault_q      <= 1'b1;
                    done_words_q <= wpos_p1_w;
                    state_q <= StDone;
                  end else if (rc_z_q) begin
                    mpc_q <= mpc_q + 16'd1;
                    state_q <= StOpF;
                  end else if (rep_done_i) begin
                    if (rep_err_i) begin
                      fault_q      <= 1'b1;
                      done_words_q <= wpos_sh_q;
                      state_q <= StDone;
                    end else if (rc_one_q) begin
                      wpos_q <= wpos_p1_w; wpos_sh_q <= wpos_p1_w; wpos_ok_q <= wpos_p1_ok_w;
                      mpc_q <= mpc_q + 16'd1;
                      state_q <= StOpF;
                    end else begin
                      wpos_q <= wpos_p1_w; wpos_sh_q <= wpos_p1_w; wpos_ok_q <= wpos_p1_ok_w;
                      ridx_q <= rc_ridx_q;
                      cnt_q  <= rc_cnt_q;
                      state_q <= StConstCp;
                    end
                  end
                end
                R_RCHAIN: begin
                  if (cpos_q >= op_q.chain_n) begin
                    if (rep_done_i) begin
                      if (rep_err_i) begin
                        fault_q      <= 1'b1;
                        done_words_q <= wpos_sh_q;
                        state_q <= StDone;
                      end else begin
                        wpos_q <= wpos_p1_w; wpos_sh_q <= wpos_p1_w; wpos_ok_q <= wpos_p1_ok_w;
                        tmp_q <= 32'h0;
                        state_q <= StEmit2;
                      end
                    end
                  end else if (chain_zero_q) begin
                    fault_q      <= 1'b1;
                    done_words_q <= wpos_sh_q;
                    state_q <= StDone;
                  end else begin
                    node_st_q <= chain_w[31:0];
                    tcur_q    <= 16'(rom_b);
                    state_q <= StChainScanF;
                  end
                end
                R_RBLOB: begin
                  blob_off_q   <= blob_off0_q;
                  cnt_q        <= blob_cnt0_q;
                  blob_first_q <= 1'b1;
                  blob_ph_q    <= 1'b0;
                  blob_em_q    <= '0;
                  state_q <= StBlob;
                end
                R_REXBUF: begin
                  if (rep_done_i) begin
                    if (rep_err_i) begin
                      fault_q      <= 1'b1;
                      done_words_q <= wpos_sh_q;
                      state_q <= StDone;
                    end else begin
                      tmp_q      <= 32'h0;
                      xbuf_cnt_q <= exec_w;
                      aux_q      <= rom_b[15:0];
                      wpos_q <= wpos_p1_w; wpos_sh_q <= wpos_p1_w; wpos_ok_q <= wpos_p1_ok_w;
                      ecur_q    <= ecur_q + 16'd1;
                      exec_lo_q <= exec_hi_q;
                      exec_hi_q <= exec_p2_raw_w;
                      state_q <= StEmit2;
                    end
                  end
                end
                R_REXEC: begin
                  if (rex_z_q) begin
                    mpc_q <= mpc_q + 16'd1;
                    state_q <= StOpF;
                  end else if (rep_done_i) begin
                    if (rep_err_i) begin
                      fault_q      <= 1'b1;
                      done_words_q <= wpos_sh_q;
                      state_q <= StDone;
                    end else if (rex_one_q) begin
                      wpos_q <= wpos_p1_w; wpos_sh_q <= wpos_p1_w; wpos_ok_q <= wpos_p1_ok_w;
                      ecur_q <= ecur_q + 16'd1;
                      mpc_q  <= mpc_q + 16'd1;
                      state_q <= StOpF;
                    end else begin
                      wpos_q <= wpos_p1_w; wpos_sh_q <= wpos_p1_w; wpos_ok_q <= wpos_p1_ok_w;
                      ecur_q    <= ecur_q + 16'd1;
                      exec_lo_q <= exec_hi_q;
                      exec_hi_q <= exec_p2_raw_w;
                      cnt_q     <= 16'(rom_b) - 16'd1;
                      state_q <= StXbuf;
                    end
                  end
                end
                R_REND: begin
                  done_words_q <= wpos_sh_q;
                  state_q <= StDone;
                end
                R_RRET: begin
                  if (ret_sp_q != 4'h0) begin
                    ret_sp_q <= ret_sp_q - 4'd1;
                    mpc_q    <= ret_stk_q[ret_sp_q[2:0] - 3'd1];
                    state_q <= StOpF;
                  end else begin
                    done_words_q <= wpos_sh_q;
                    state_q <= StDone;
                  end
                end
                default: begin
                  fault_q      <= 1'b1;
                  done_words_q <= wpos_sh_q;
                  state_q <= StDone;
                end
              endcase
            end
          end

          StEmit2: begin
            if (!wpos_ok_q) begin
              fault_q      <= 1'b1;
              done_words_q <= wpos_sh_q;
              state_q <= StDone;
            end else if (rep_done_i) begin
              if (rep_err_i) begin
                fault_q      <= 1'b1;
                done_words_q <= wpos_sh_q;
                state_q <= StDone;
              end else begin
                wpos_q <= wpos_p1_w; wpos_sh_q <= wpos_p1_w; wpos_ok_q <= wpos_p1_ok_w;
                case (rom_op)
                  R_RPTR: begin
                    if (!op_q.pres[rom_a[2:0]])
                      mpc_q <= mpc_q + 16'd1 + 16'(aux_q);
                    else
                      mpc_q <= mpc_q + 16'd1;
                    state_q <= StOpF;
                  end
                  R_RCHAIN: begin
                    if (cpos_q >= op_q.chain_n) begin
                      mpc_q <= mpc_q + 16'd1;
                      state_q <= StOpF;
                    end else if (chain_w == 48'h0) begin
                      fault_q      <= 1'b1;
                      done_words_q <= wpos_p1_w;
                      state_q <= StDone;
                    end else begin
                      tmp_q <= node_st_q;
                      state_q <= StEmit3;
                    end
                  end
                  R_REXBUF: begin
                    if (xbuf_wn_w == 34'd0) begin
                      mpc_q <= mpc_q + 16'd1;
                      state_q <= StOpF;
                    end else begin
                      cnt_q <= xbuf_wn_w[15:0];
                      state_q <= StXbuf;
                    end
                  end
                  default: begin
                    mpc_q <= mpc_q + 16'd1;
                    state_q <= StOpF;
                  end
                endcase
              end
            end
          end

          StEmit3: begin
            if (!wpos_ok_q || ret_sp_q[3]) begin
              fault_q      <= 1'b1;
              done_words_q <= wpos_sh_q;
              state_q <= StDone;
            end else if (rep_done_i) begin
              if (rep_err_i) begin
                fault_q      <= 1'b1;
                done_words_q <= wpos_sh_q;
                state_q <= StDone;
              end else begin
                wpos_q <= wpos_p1_w; wpos_sh_q <= wpos_p1_w; wpos_ok_q <= wpos_p1_ok_w;
                ret_sp_q <= ret_sp_q + 4'd1;
                mpc_q    <= chain_tgt_q;
                cpos_q   <= cpos_q + 4'd1;
                state_q <= StOpF;
              end
            end
          end

          StConstCp: begin
            if (!wpos_ok_q) begin
              fault_q      <= 1'b1;
              done_words_q <= wpos_sh_q;
              state_q <= StDone;
            end else if (rep_done_i) begin
              if (rep_err_i) begin
                fault_q      <= 1'b1;
                done_words_q <= wpos_sh_q;
                state_q <= StDone;
              end else begin
                wpos_q <= wpos_p1_w; wpos_sh_q <= wpos_p1_w; wpos_ok_q <= wpos_p1_ok_w;
                ridx_q <= ridx_p1_w;
                if (cnt_q == 16'd1) begin
                  mpc_q <= mpc_q + 16'd1;
                  state_q <= StOpF;
                end else begin
                  cnt_q <= cnt_q - 16'd1;
                end
              end
            end
          end

          StBlob: begin
            if (!blob_ph_q) begin
              if (cs_rvalid_i) begin
                if (cs_err_i) begin
                  fault_q      <= 1'b1;
                  done_words_q <= wpos_sh_q;
                  state_q <= StDone;
                end else begin
                  blob_ph_q <= 1'b1;
                end
              end
            end else if (!wpos_ok_q) begin
              fault_q      <= 1'b1;
              done_words_q <= wpos_sh_q;
              state_q <= StDone;
            end else if (rep_done_i) begin
              if (rep_err_i) begin
                fault_q      <= 1'b1;
                done_words_q <= wpos_sh_q;
                state_q <= StDone;
              end else begin
                wpos_q <= wpos_p1_w; wpos_sh_q <= wpos_p1_w; wpos_ok_q <= wpos_p1_ok_w;
                blob_ph_q <= 1'b0;
                if (blob_em_q ==
                    16'(op_q.blob[rom_a[0]].words) + 16'd1) begin
                  mpc_q <= mpc_q + 16'd1;
                  state_q <= StOpF;
                end else begin
                  blob_em_q <= blob_em_q + 16'd1;
                end
              end
            end
          end

          StXbuf: begin
            if (!wpos_ok_q || (ecur_q >= exec_n_i)) begin
              fault_q      <= 1'b1;
              done_words_q <= wpos_sh_q;
              state_q <= StDone;
            end else if (rep_done_i) begin
              if (rep_err_i) begin
                fault_q      <= 1'b1;
                done_words_q <= wpos_sh_q;
                state_q <= StDone;
              end else begin
                wpos_q <= wpos_p1_w; wpos_sh_q <= wpos_p1_w; wpos_ok_q <= wpos_p1_ok_w;
                ecur_q    <= ecur_q + 16'd1;
                exec_lo_q <= exec_hi_q;
                exec_hi_q <= exec_p2_raw_w;
                if (cnt_q <= 16'd1) begin
                  mpc_q <= mpc_q + 16'd1;
                  state_q <= StOpF;
                end else begin
                  cnt_q <= cnt_q - 16'd1;
                end
              end
            end
          end

          StChainScanF: begin
            scan_w_q <= scan_raw_w;
            state_q <= StChainScan;
          end

          StChainScan: begin
            if (32'(tcur_q) >= APU_VN_CHAIN_WORDS ||
                (scan_w != 48'h0 && scan_w[31:0] == node_st_q &&
                 !wpos_ok_q)) begin
              fault_q      <= 1'b1;
              done_words_q <= wpos_sh_q;
              state_q <= StDone;
            end else if (scan_w == 48'h0) begin
              cpos_q <= cpos_q + 4'd1;
              state_q <= StChainFetch;
            end else if (scan_w[31:0] == node_st_q) begin
              if (rep_done_i) begin
                if (rep_err_i) begin
                  fault_q      <= 1'b1;
                  done_words_q <= wpos_sh_q;
                  state_q <= StDone;
                end else begin
                  wpos_q <= wpos_p1_w; wpos_sh_q <= wpos_p1_w; wpos_ok_q <= wpos_p1_ok_w;
                  tmp_q       <= 32'h0;
                  chain_tgt_q <= scan_w[47:32];
                  state_q <= StEmit2;
                end
              end
            end else begin
              tcur_q <= tcur_q + 16'd1;
              state_q <= StChainScanF;
            end
          end

          StChainFetch: begin
            chain_w_q    <= chain_raw_w;
            chain_zero_q <= (chain_raw_w == 48'h0);
            state_q <= StChkNext;
          end

          StChkNext: begin
            if (cpos_q >= op_q.chain_n) begin
              if (!wpos_ok_q) begin
                fault_q      <= 1'b1;
                done_words_q <= wpos_sh_q;
                state_q <= StDone;
              end else if (rep_done_i) begin
                if (rep_err_i) begin
                  fault_q      <= 1'b1;
                  done_words_q <= wpos_sh_q;
                  state_q <= StDone;
                end else begin
                  wpos_q <= wpos_p1_w; wpos_sh_q <= wpos_p1_w; wpos_ok_q <= wpos_p1_ok_w;
                  tmp_q <= 32'h0;
                  state_q <= StEmit2;
                end
              end
            end else if (chain_zero_q) begin
              fault_q      <= 1'b1;
              done_words_q <= wpos_sh_q;
              state_q <= StDone;
            end else begin
              node_st_q <= chain_w[31:0];
              tcur_q    <= 16'(rom_b);
              state_q <= StChainScanF;
            end
          end

          default: state_q <= StIdle;
        endcase
      end
    end
  end
endmodule

// enable-0 fixture for the synthesis screen
module g6lc_apu_vnrep_fixture
  import g6lc_apu_vn_pkg::*;
#(parameter bit Enable = 1'b0) (
  input  logic        clk_i,
  input  logic        rst_ni,
  input  logic        start_i,
  input  apu_vn_op_t  op_i,
  input  logic [31:0] result_i,
  input  logic [APU_VN_EXEC_WORDS*32-1:0] exec_w_i,
  input  logic [15:0] exec_n_i,
  input  logic [31:0] rep_null_mask_i,
  input  logic [15:0] rep_base_i,
  input  logic [15:0] rep_len_i,
  input  logic [15:0] cs_base_i,
  output logic        cs_re_o,
  output logic [15:0] cs_addr_o,
  input  logic        cs_ready_i,
  input  logic        cs_rvalid_i,
  input  logic [31:0] cs_rdata_i,
  input  logic        cs_err_i,
  output logic        rep_we_o,
  output logic [15:0] rep_addr_o,
  output logic [31:0] rep_wdata_o,
  input  logic        rep_ready_i,
  input  logic        rep_done_i,
  input  logic        rep_err_i,
  output logic        busy_o,
  output logic        done_o,
  output logic [15:0] rep_words_o,
  output logic        fault_o
);
  g6lc_apu_vnrep #(.Enable(Enable)) i_dut (.*);
endmodule
