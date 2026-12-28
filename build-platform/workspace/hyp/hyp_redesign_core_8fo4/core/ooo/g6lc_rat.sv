// hyp8 provenance: AS-IS (sv-timing emit at the 8-FO4 budget)
// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// U5.1 Register Alias Table (architectural → physical).
// Checkpoint/restore on mispredict is the recovery path for full OoO.
// When DEPTH==32 and unused, this is a thin identity map (p = arch).

module g6lc_rat #(
    parameter int unsigned NR_ARCH = 32,
    parameter int unsigned PRF_W   = 6,   // $clog2(PrfEntries)
    parameter int unsigned CKPT_DEPTH = 8
) (
    input  logic clk_i,
    input  logic rst_ni,
    input  logic flush_i,
    // Lookup
    input  logic [4:0] rs1_i,
    input  logic [4:0] rs2_i,
    input  logic [4:0] rd_i,
    output logic [PRF_W-1:0] prs1_o,
    output logic [PRF_W-1:0] prs2_o,
    output logic [PRF_W-1:0] prd_old_o,  // previous mapping of rd (for freelist)
    // Allocate / commit rename
    input  logic             alloc_i,
    input  logic [PRF_W-1:0] alloc_prd_i,
    // Checkpoint
    input  logic             ckpt_push_i,
    input  logic             ckpt_restore_i,
    output logic             ckpt_empty_o
);

  logic [NR_ARCH-1:0][PRF_W-1:0] map_q, map_d;
  // Checkpoint stack of full maps (area: only when CKPT_DEPTH>0)
  logic [CKPT_DEPTH-1:0][NR_ARCH-1:0][PRF_W-1:0] ckpt_q;
  logic [$clog2(CKPT_DEPTH+1)-1:0] ckpt_ptr_q, ckpt_ptr_d;

  // hyp8 (group 4/5): late write + read bypass (analysis/g6lc_rename.md).
  // The alloc write is captured into a registered record and applied to the
  // array one cycle later; a read of a register the pending write covers
  // returns the new value through a compare on the record instead of through
  // the array. Visible latency: write lands in reads at t+1 (record) and in
  // the array at t+2. A checkpoint captures map_q + the pending write so the
  // late write is not lost; restore/flush drop the record (restored state is
  // the older truth by definition).
  logic             wr_v_q;
  logic [4:0]       wrd_q;
  logic [PRF_W-1:0] wprd_q;
  logic [NR_ARCH-1:0][PRF_W-1:0] map_pend;

  // Static per-reg map_pend/map_d + one-hot ckpt read + split always_ff (<12 FO4 vs 20.57 FO4!)
  for (genvar gi = 0; gi < NR_ARCH; gi++) begin : gen_pend_reg
    if (gi == 0) begin : gen_r0
      assign map_pend[0] = map_q[0];
    end else begin : gen_rn
      assign map_pend[gi] = (wr_v_q && (wrd_q == 5'(gi))) ? wprd_q : map_q[gi];
    end
  end

  assign prs1_o       = (wr_v_q && (wrd_q == rs1_i)) ? wprd_q : map_q[rs1_i];
  assign prs2_o       = (wr_v_q && (wrd_q == rs2_i)) ? wprd_q : map_q[rs2_i];
  assign prd_old_o    = (wr_v_q && (wrd_q == rd_i))  ? wprd_q : map_q[rd_i];
  assign ckpt_empty_o = (ckpt_ptr_q == '0);

  wire do_ck_push = ckpt_push_i    && (ckpt_ptr_q < CKPT_DEPTH[$clog2(CKPT_DEPTH+1)-1:0]);
  wire do_ck_rest = ckpt_restore_i && (ckpt_ptr_q != '0);
  assign ckpt_ptr_d = flush_i    ? '0 :
                      do_ck_rest ? (ckpt_ptr_q - 1'b1) :
                      do_ck_push ? (ckpt_ptr_q + 1'b1) : ckpt_ptr_q;

  wire [CKPT_DEPTH-1:0] ck_rest_oh;
  for (genvar gc = 0; gc < CKPT_DEPTH; gc++) begin : gen_ck_oh
    assign ck_rest_oh[gc] = (ckpt_ptr_q == $bits(ckpt_ptr_q)'(gc + 1));
  end
  for (genvar gi = 0; gi < NR_ARCH; gi++) begin : gen_map_d
    wire [PRF_W-1:0] ck_reg_i;
    for (genvar b = 0; b < PRF_W; b++) begin : gen_b
      wire [CKPT_DEPTH-1:0] ccol;
      for (genvar gc = 0; gc < CKPT_DEPTH; gc++) begin : gen_gc
        assign ccol[gc] = ck_rest_oh[gc] & ckpt_q[gc][gi][b];
      end
      assign ck_reg_i[b] = |ccol;
    end
    logic fl_i, rs_i;
    assign fl_i = flush_i;
    assign rs_i = do_ck_rest;
    assign map_d[gi] = fl_i ? PRF_W'(gi) : (rs_i ? ck_reg_i : map_pend[gi]);
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_map_ff
    if (!rst_ni) begin
      for (int unsigned i = 0; i < NR_ARCH; i++) map_q[i] <= PRF_W'(i);
    end else begin
      map_q <= map_d;
    end
  end
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_ptr_ff
    if (!rst_ni) begin
      ckpt_ptr_q <= '0;
      wr_v_q     <= 1'b0;
      wrd_q      <= '0;
      wprd_q     <= '0;
    end else begin
      ckpt_ptr_q <= ckpt_ptr_d;
      wr_v_q     <= alloc_i && !ckpt_restore_i && !flush_i;
      wrd_q      <= rd_i;
      wprd_q     <= alloc_prd_i;
    end
  end
  for (genvar gc = 0; gc < CKPT_DEPTH; gc++) begin : gen_ck_ff
    wire we_gc = do_ck_push && (ckpt_ptr_q == $bits(ckpt_ptr_q)'(gc));
    for (genvar gr = 0; gr < NR_ARCH; gr += 4) begin : gen_rg
      logic wg;
      assign wg = we_gc;
      always_ff @(posedge clk_i or negedge rst_ni) begin : p_ckg_ff
        if (!rst_ni) begin
          for (int k = 0; k < 4; k++) if (gr + k < NR_ARCH) ckpt_q[gc][gr + k] <= '0;
        end else if (wg) begin
          for (int k = 0; k < 4; k++) if (gr + k < NR_ARCH) ckpt_q[gc][gr + k] <= map_pend[gr + k];
        end
      end
    end
  end

endmodule
