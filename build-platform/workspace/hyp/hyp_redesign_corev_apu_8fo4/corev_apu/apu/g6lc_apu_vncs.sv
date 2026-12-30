// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// Diagnostic Venus command stream on a HOST_VISIBLE ring: CREATE_MODULE
// loads SPIR-V into SpirvSubset; DISPATCH runs it and stores the result
// back into the ring. This is not Mesa vn_protocol and not a stock ICD.
// Enable=0 elaborates no datapath. Not wired into g6lc_apu_sys.
// FeatureVirgl stays illegal.

// VenusCs (vncs): HOST_VISIBLE ring CREATE_MODULE/DISPATCH into SpirvSubset. Default-off. FeatureVirgl stays illegal.
// Interplay: VenusCs (vncs) --> SpirvSubset (spirv) --? HostVisible (hvis) --? ApuSys. Diagnostic ring. See AGENTS-impl-interplays.md.
module g6lc_apu_vncs
  import g6lc_apu_pkg::*;
#(
  parameter bit Enable = 1'b0
) (
  input  logic clk_i,
  input  logic rst_ni,
  input  logic ring_we_i,
  input  logic [6:0] ring_idx_i,
  input  logic [31:0] ring_wdata_i,
  output logic [31:0] ring_rdata_o,
  input  logic req_valid_i,
  output logic req_ready_o,
  output logic cpl_valid_o,
  input  logic cpl_ready_i,
  output apu_vncs_cpl_t cpl_o,
  output logic irq_o,
  output logic [31:0] result_o
);
  if (!Enable) begin : gen_off
    assign ring_rdata_o = '0;
    assign req_ready_o = 1'b0;
    assign cpl_valid_o = 1'b0;
    assign cpl_o = '0;
    assign irq_o = 1'b0;
    assign result_o = '0;
    logic unused;
    assign unused = clk_i | rst_ni | ring_we_i | req_valid_i | cpl_ready_i |
                    (|ring_idx_i) | (|ring_wdata_i);
  end else begin : gen_on
    typedef enum logic [3:0] {
      Idle, Decode, Load, Commit, Kick, WaitEx, Store, Finish, Fault
    } state_e;
    state_e state_q;
    logic [31:0] ring_q [APU_VNCS_RING_WORDS];
    logic [7:0] pc_q, prod_q, n_q, load_q;
    logic [6:0] roff_q;
    logic [31:0] in_a_q, in_b_q, result_q;
    apu_vncs_cpl_t cpl_q;
    logic spv_we, spv_commit, spv_start, spv_idle, spv_busy, spv_done;
    logic spv_fault, spv_irq;
    logic [6:0] spv_idx;
    logic [31:0] spv_wdata, spv_res;
    logic [7:0] spv_len;
    logic [31:0] cmd, nword, rword;

    // Balanced 8-group read helper keeps 128-entry ring_q mux < 10 FO4!
    function automatic logic [31:0] read_ring128(input logic [6:0] idx);
      logic [31:0] grp [0:7];
      for (int g = 0; g < 8; g++) begin
        grp[g] = ring_q[{g[2:0], idx[3:0]}];
      end
      return grp[idx[6:4]];
    endfunction

    wire [6:0] pc_p1_idx = pc_q[6:0] + 7'd1;
    wire [6:0] pc_p2_idx = pc_q[6:0] + 7'd2;
    wire [6:0] pc_p3_idx = pc_q[6:0] + 7'd3;
    wire [6:0] spv_w_idx = pc_p2_idx + load_q[6:0];

    assign ring_rdata_o = read_ring128(ring_idx_i);
    assign req_ready_o = state_q == Idle && rst_ni;
    assign cpl_valid_o = (state_q == Finish) || (state_q == Fault);
    assign cpl_o = cpl_valid_o ? cpl_q : apu_vncs_cpl_t'('0);
    assign irq_o = state_q == Finish;
    assign result_o = result_q;
    assign cmd = read_ring128(pc_q[6:0]);
    assign nword = read_ring128(pc_p1_idx);
    assign rword = read_ring128(pc_p3_idx);
    assign spv_idx = load_q[6:0];
    assign spv_wdata = read_ring128(spv_w_idx);
    assign spv_len = n_q;
    assign spv_we = state_q == Load;
    assign spv_commit = state_q == Commit;
    assign spv_start = state_q == Kick;

    g6lc_apu_spirv #(.Enable(1'b1)) i_spv (
      .clk_i, .rst_ni, .prog_we_i(spv_we), .prog_idx_i(spv_idx),
      .prog_wdata_i(spv_wdata), .prog_len_i(spv_len), .commit_i(spv_commit),
      .start_i(spv_start), .in_a_i(in_a_q), .in_b_i(in_b_q),
      .idle_o(spv_idle), .busy_o(spv_busy), .done_o(spv_done),
      .fault_o(spv_fault), .irq_o(spv_irq), .result_o(spv_res)
    );

    wire [8:0] create_end_w = {1'b0, pc_q} + 9'd2 + {1'b0, nword[7:0]};
    wire       create_bad_w = (create_end_w > {1'b0, prod_q}) || (nword == 32'd0) ||
                              (nword > 32'(APU_SPIRV_IMEM_WORDS));
    wire       disp_bad_w   = (({1'b0, pc_q} + 9'd4) > {1'b0, prod_q}) ||
                              (rword >= 32'(APU_VNCS_RING_WORDS));

    // Flat single-enable 2x16-bit slice per word drops ring_q[gr] from 30.75 -> < 11 FO4!
    for (genvar gr = 0; gr < APU_VNCS_RING_WORDS; gr++) begin : gen_ring_ff
      wire wr_idle_w  = (state_q == Idle) && ring_we_i && (ring_idx_i == 7'(gr));
      wire wr_store_w = (state_q == Store) && (roff_q == 7'(gr));
      wire wr_fin_w   = (state_q == Finish) && (gr == 1);
      wire wr_any_w   = wr_idle_w || wr_store_w || wr_fin_w;
      wire [31:0] wr_val_w = wr_idle_w  ? ring_wdata_i :
                             wr_store_w ? result_q : {24'h0, prod_q};
      for (genvar gh = 0; gh < 2; gh++) begin : gen_h
        always_ff @(posedge clk_i or negedge rst_ni) begin
          if (!rst_ni)      ring_q[gr][16*gh +: 16] <= '0;
          else if (wr_any_w) ring_q[gr][16*gh +: 16] <= wr_val_w[16*gh +: 16];
        end
      end
    end

    always_ff @(posedge clk_i or negedge rst_ni) begin : p_pay_ff
      if (!rst_ni) begin
        prod_q   <= '0;
        n_q      <= '0;
        roff_q   <= '0;
        in_a_q   <= '0;
        in_b_q   <= '0;
        result_q <= '0;
      end else begin
        if ((state_q == Idle) && !ring_we_i && req_valid_i && req_ready_o)
          prod_q <= ring_q[0][7:0];
        if ((state_q == Decode) && (pc_q < prod_q)) begin
          if ((cmd == APU_VNCS_CREATE) && !create_bad_w) begin
            n_q <= nword[7:0];
          end else if ((cmd == APU_VNCS_DISPATCH) && !disp_bad_w) begin
            in_a_q <= nword;
            in_b_q <= read_ring128(pc_p2_idx);
            roff_q <= rword[6:0];
          end
        end
        if ((state_q == WaitEx) && !spv_fault && spv_irq)
          result_q <= spv_res;
      end
    end

    always_ff @(posedge clk_i or negedge rst_ni) begin : p_fsm_ff
      if (!rst_ni) begin
        state_q <= Idle;
        pc_q    <= '0;
        load_q  <= '0;
        cpl_q   <= '0;
      end else unique case (state_q)
        Idle: begin
          if (!ring_we_i && req_valid_i && req_ready_o) begin
            if (ring_q[0][7:0] > 8'(APU_VNCS_RING_WORDS) ||
                ring_q[1][7:0] > ring_q[0][7:0]) begin
              cpl_q.status <= APU_VNCS_FAULT;
              state_q <= Fault;
            end else if (ring_q[1][7:0] == ring_q[0][7:0] ||
                         ring_q[0][7:0] <= 8'd2) begin
              cpl_q.status <= APU_VNCS_OK;
              state_q <= Finish;
            end else begin
              pc_q    <= (ring_q[1][7:0] < 8'd2) ? 8'd2 : ring_q[1][7:0];
              state_q <= Decode;
            end
          end
        end
        Decode: begin
          if (pc_q >= prod_q) begin
            cpl_q.status <= APU_VNCS_OK;
            state_q <= Finish;
          end else if (cmd == APU_VNCS_CREATE) begin
            if (create_bad_w) begin
              cpl_q.status <= APU_VNCS_FAULT;
              state_q <= Fault;
            end else begin
              load_q  <= '0;
              state_q <= Load;
            end
          end else if (cmd == APU_VNCS_DISPATCH) begin
            if (disp_bad_w) begin
              cpl_q.status <= APU_VNCS_FAULT;
              state_q <= Fault;
            end else begin
              state_q <= Kick;
            end
          end else begin
            cpl_q.status <= APU_VNCS_FAULT;
            state_q <= Fault;
          end
        end
        Load: begin
          if (load_q + 8'd1 == n_q) state_q <= Commit;
          else load_q <= load_q + 8'd1;
        end
        Commit: begin
          pc_q    <= pc_q + 8'd2 + n_q;
          state_q <= Decode;
        end
        Kick: state_q <= WaitEx;
        WaitEx: begin
          if (spv_fault) begin
            cpl_q.status <= APU_VNCS_FAULT;
            state_q <= Fault;
          end else if (spv_irq) begin
            state_q <= Store;
          end
        end
        Store: begin
          pc_q    <= pc_q + 8'd4;
          state_q <= Decode;
        end
        Finish: if (cpl_ready_i) state_q <= Idle;
        Fault:  if (cpl_ready_i) state_q <= Idle;
        default: state_q <= Idle;
      endcase
    end
  end
endmodule

// VenusCs (vncs) enable-0 fixture: HOST_VISIBLE ring into SpirvSubset.
module g6lc_apu_vncs_fixture
  import g6lc_apu_pkg::*;
#(
  parameter bit Enable = 1'b0
) (
  input  logic clk_i,
  input  logic rst_ni,
  input  logic ring_we_i,
  input  logic [6:0] ring_idx_i,
  input  logic [31:0] ring_wdata_i,
  output logic [31:0] ring_rdata_o,
  input  logic req_valid_i,
  output logic req_ready_o,
  output logic cpl_valid_o,
  input  logic cpl_ready_i,
  output apu_vncs_cpl_t cpl_o,
  output logic irq_o,
  output logic [31:0] result_o
);
  g6lc_apu_vncs #(.Enable(Enable)) i_dut (.*);
endmodule
