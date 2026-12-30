// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// One avail-ring slot and the descriptor it names. The driver may publish
// only the next index. A walk reads that one ring entry, checks the
// descriptor, and returns its 40-byte command. NEXT, WRITE, and INDIRECT
// are faults and do not consume the slot. Queue length is 8. This does
// not follow a chain and does not read guest memory.

// AvailDescriptor (avail): One avail-ring descriptor. Default-off. Not a descriptor chain.
// Interplay: AvailDescriptor (avail) --? SceneChain (chn) --? GuestNextWalk (gnw). NEXT is a fault. See AGENTS-impl-interplays.md.
module g6lc_apu_vgpu_avail
  import g6lc_apu_pkg::*;
#(
  parameter bit Enable = 1'b0
) (
  input  logic clk_i,
  input  logic rst_ni,
  input  logic req_valid_i,
  output logic req_ready_o,
  input  apu_vgpu_avail_req_t req_i,
  output logic cpl_valid_o,
  input  logic cpl_ready_i,
  output apu_vgpu_avail_cpl_t cpl_o,
  output logic [15:0] avail_idx_o,
  output logic [15:0] device_idx_o
);
  if (!Enable) begin : gen_off
    assign req_ready_o = 1'b0;
    assign cpl_valid_o = 1'b0;
    assign cpl_o = '0;
    assign avail_idx_o = '0;
    assign device_idx_o = '0;
    logic unused_req;
    assign unused_req = clk_i | rst_ni | req_valid_i | cpl_ready_i | (|req_i);
  end else begin : gen_on
    typedef enum logic { Idle, Done } state_e;
    state_e state_q;
    apu_vgpu_avail_cpl_t cpl_q;
    logic [15:0] avail_q, dev_q, ring_q [0:APU_VGPU_USED_NUM-1];
    logic [15:0] flag_q [0:APU_VGPU_USED_NUM-1];
    logic [31:0] len_q [0:APU_VGPU_USED_NUM-1];
    logic [319:0] cmd_q [0:APU_VGPU_USED_NUM-1];
    logic armed_q;
    logic [2:0] ring_slot, desc_slot;
    logic [15:0] ring_id, slot_flag_w;
    logic [31:0] slot_len_w;
    logic [319:0] slot_cmd_w;
    logic bad_desc;

    assign ring_slot = dev_q[2:0];
    always_comb begin
      unique case (ring_slot)
        3'd0: ring_id = ring_q[0];
        3'd1: ring_id = ring_q[1];
        3'd2: ring_id = ring_q[2];
        3'd3: ring_id = ring_q[3];
        3'd4: ring_id = ring_q[4];
        3'd5: ring_id = ring_q[5];
        3'd6: ring_id = ring_q[6];
        default: ring_id = ring_q[7];
      endcase
    end
    assign desc_slot = ring_id[2:0];
    always_comb begin
      unique case (desc_slot)
        3'd0: begin slot_flag_w = flag_q[0]; slot_len_w = len_q[0]; end
        3'd1: begin slot_flag_w = flag_q[1]; slot_len_w = len_q[1]; end
        3'd2: begin slot_flag_w = flag_q[2]; slot_len_w = len_q[2]; end
        3'd3: begin slot_flag_w = flag_q[3]; slot_len_w = len_q[3]; end
        3'd4: begin slot_flag_w = flag_q[4]; slot_len_w = len_q[4]; end
        3'd5: begin slot_flag_w = flag_q[5]; slot_len_w = len_q[5]; end
        3'd6: begin slot_flag_w = flag_q[6]; slot_len_w = len_q[6]; end
        default: begin slot_flag_w = flag_q[7]; slot_len_w = len_q[7]; end
      endcase
    end

    wire post_op_w  = (req_i.op == APU_VGPU_AVAIL_POST);
    wire post_bad_w = (req_i.avail_idx != (avail_q + 16'd1)) || (req_i.desc_id >= APU_VGPU_USED_NUM);
    wire post_ok_w  = post_op_w && !post_bad_w;
    assign bad_desc = (ring_id >= APU_VGPU_USED_NUM) || (slot_len_w != VGPU_CMD_BYTES) ||
                      (|(slot_flag_w & (VIRTQ_DESC_F_NEXT | VIRTQ_DESC_F_WRITE | VIRTQ_DESC_F_INDIRECT)));
    wire pop_ok_w   = !post_op_w && (dev_q != avail_q) && !bad_desc;

    wire [19:0] pop_ok_rep_w;
    for (genvar gc = 0; gc < 20; gc++) begin : g_cmux
      wire [2:0] dsel = desc_slot;
      assign pop_ok_rep_w[gc] = pop_ok_w;
      always_comb begin
        unique case (dsel)
          3'd0: slot_cmd_w[gc*16 +: 16] = cmd_q[0][gc*16 +: 16];
          3'd1: slot_cmd_w[gc*16 +: 16] = cmd_q[1][gc*16 +: 16];
          3'd2: slot_cmd_w[gc*16 +: 16] = cmd_q[2][gc*16 +: 16];
          3'd3: slot_cmd_w[gc*16 +: 16] = cmd_q[3][gc*16 +: 16];
          3'd4: slot_cmd_w[gc*16 +: 16] = cmd_q[4][gc*16 +: 16];
          3'd5: slot_cmd_w[gc*16 +: 16] = cmd_q[5][gc*16 +: 16];
          3'd6: slot_cmd_w[gc*16 +: 16] = cmd_q[6][gc*16 +: 16];
          default: slot_cmd_w[gc*16 +: 16] = cmd_q[7][gc*16 +: 16];
        endcase
      end
    end

    assign avail_idx_o  = avail_q;
    assign device_idx_o = dev_q;
    assign req_ready_o  = (state_q == Idle) && rst_ni;
    assign cpl_valid_o  = (state_q == Done);
    assign cpl_o        = cpl_valid_o ? cpl_q : apu_vgpu_avail_cpl_t'('0);

    wire do_req_w = (state_q == Idle) && req_valid_i;
    for (genvar gi = 0; gi < APU_VGPU_USED_NUM; gi++) begin : g_ring
      wire wr_ring_i = do_req_w && post_ok_w && (avail_q[2:0] == 3'(gi));
      wire wr_desc_i = do_req_w && post_ok_w && (req_i.desc_id[2:0] == 3'(gi));
      wire [19:0] wr_cmd_en;
      for (genvar gs = 0; gs < 20; gs++) begin : g_wc
        assign wr_cmd_en[gs] = wr_desc_i;
      end
      always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni) begin
          ring_q[gi] <= '0;
          flag_q[gi] <= '0;
          len_q[gi]  <= '0;
          cmd_q[gi]  <= '0;
        end else begin
          if (wr_ring_i) ring_q[gi] <= req_i.desc_id;
          if (wr_desc_i) begin
            flag_q[gi] <= req_i.flags;
            len_q[gi]  <= req_i.len;
          end
          for (int b = 0; b < 20; b++) begin
            if (wr_cmd_en[b]) cmd_q[gi][b*16 +: 16] <= req_i.cmd[b*16 +: 16];
          end
        end
      end
    end

    wire apu_vgpu_avail_status_e st_w = post_op_w ? (post_bad_w ? APU_VGPU_AVAIL_FAULT : APU_VGPU_AVAIL_OK) :
                                        ((dev_q == avail_q) ? APU_VGPU_AVAIL_EMPTY :
                                         (bad_desc ? APU_VGPU_AVAIL_FAULT : APU_VGPU_AVAIL_OK));

    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        state_q <= Idle;
        cpl_q   <= '0;
        avail_q <= '0;
        dev_q   <= '0;
        armed_q <= 1'b0;
      end else unique case (state_q)
        Idle: if (req_valid_i) begin
          if (post_ok_w) avail_q <= req_i.avail_idx;
          if (pop_ok_w)  dev_q   <= dev_q + 16'd1;
          cpl_q.status     <= st_w;
          cpl_q.desc_id    <= pop_ok_w ? ring_id : '0;
          cpl_q.device_idx <= pop_ok_w ? (dev_q + 16'd1) : dev_q;
          for (int b = 0; b < 20; b++) begin
            cpl_q.cmd[b*16 +: 16] <= pop_ok_rep_w[b] ? slot_cmd_w[b*16 +: 16] : 16'd0;
          end
          state_q <= Done;
        end
        Done: begin
          if (!armed_q) armed_q <= 1'b1;
          else if (cpl_ready_i) begin
            armed_q <= 1'b0;
            state_q <= Idle;
          end
        end
        default: state_q <= Idle;
      endcase
    end

    `ifndef SYNTHESIS
    assert property (@(posedge clk_i) disable iff (!rst_ni)
      cpl_valid_o && !cpl_ready_i |=> cpl_valid_o && $stable(cpl_o));
    assert property (@(posedge clk_i) disable iff (!rst_ni)
      cpl_valid_o |-> !req_ready_o);
    assert property (@(posedge clk_i) disable iff (!rst_ni)
      cpl_valid_o && cpl_o.status != APU_VGPU_AVAIL_OK |-> cpl_o.cmd == '0);
    `endif
  end
endmodule

// AvailDescriptor (avail) enable-0 fixture: One avail-ring descriptor. Default-off. Not a descriptor chain.
module g6lc_apu_vgpu_avail_fixture
  import g6lc_apu_pkg::*;
#(
  parameter bit Enable = 1'b0
) (
  input  logic clk_i,
  input  logic rst_ni,
  input  logic req_valid_i,
  output logic req_ready_o,
  input  apu_vgpu_avail_req_t req_i,
  output logic cpl_valid_o,
  input  logic cpl_ready_i,
  output apu_vgpu_avail_cpl_t cpl_o,
  output logic [15:0] avail_idx_o,
  output logic [15:0] device_idx_o
);
  g6lc_apu_vgpu_avail #(.Enable(Enable)) i_dut (.*);
endmodule
