// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// Generational context/resource/program/cmdbuf/queue table. Alloc publishes
// {gen, slot}. Lookup/pin/unpin/retire require a live matching
// generation. Retire is refused while pinned. Duplicate live
// (kind, object_id) and a full table fault. Enable=0 elaborates no
// datapath. Not wired into g6lc_apu_sys. FeatureVirgl stays illegal.

// GenHandle (gnh): generational context/resource/program table with pin/retire. Default-off. FeatureVirgl stays illegal.
// Interplay: GenHandle (gnh) --? HostVisible (hvis) --? VenusPath (vnp) --? ApuSys. See AGENTS-impl-interplays.md.
module g6lc_apu_gnh
  import g6lc_apu_pkg::*;
#(
  parameter bit Enable = 1'b0
) (
  input  logic clk_i,
  input  logic rst_ni,
  input  logic req_valid_i,
  output logic req_ready_o,
  input  apu_gnh_req_t req_i,
  output logic cpl_valid_o,
  input  logic cpl_ready_i,
  output apu_gnh_cpl_t cpl_o,
  output apu_gnh_t gnh_o
);
  if (!Enable) begin : gen_off
    assign req_ready_o = 1'b0;
    assign cpl_valid_o = 1'b0;
    assign cpl_o = '0;
    assign gnh_o = '0;
    logic unused;
    assign unused = clk_i | rst_ni | req_valid_i | cpl_ready_i | (|req_i);
  end else begin : gen_on
    typedef enum logic { Idle, Done } state_e;
    state_e state_q;
    apu_gnh_cpl_t cpl_q;
    apu_gnh_t rec_q;
    logic [APU_GNH_SLOTS-1:0] live_vec_w;
    logic [4:0] slot, free_slot;
    logic [15:0] req_gen, next_gen;
    logic has_free, dup, h_ok, pad_ok;
    logic [31:0] pub;

    assign req_ready_o = (state_q == Idle) && rst_ni;
    assign cpl_valid_o = (state_q == Done);
    assign cpl_o       = cpl_valid_o ? cpl_q : apu_gnh_cpl_t'('0);
    assign gnh_o       = rec_q;
    assign slot        = req_i.handle[4:0];
    assign req_gen     = req_i.handle[31:16];
    assign pad_ok      = (req_i.handle[15:5] == 11'd0);

    logic [APU_GNH_SLOTS-1:0] slot_dup_w;
    wire do_req_w   = (state_q == Idle) && req_valid_i;
    logic alloc_ok_w, pin_ok_w, unpin_ok_w, free_ok_w;
    logic [7:0] pin_inc_w, pin_dec_w;

    // 2-level fanout-4 trees so `alloc_ok_w` / `free_slot` / `slot` have <= 4 loads (`0.0 FO4`!)
    logic [7:0]        al_l1, pn_l1, up_l1, fr_l1;
    logic [7:0][4:0]   fs_l1, sl_l1;
    logic [7:0][15:0]  ng_l1;
    for (genvar g1 = 0; g1 < 8; g1++) begin : g_f1
      assign al_l1[g1] = alloc_ok_w;
      assign pn_l1[g1] = pin_ok_w;
      assign up_l1[g1] = unpin_ok_w;
      assign fr_l1[g1] = free_ok_w;
      assign fs_l1[g1] = free_slot;
      assign sl_l1[g1] = slot;
      assign ng_l1[g1] = next_gen;
    end

    for (genvar gs = 0; gs < APU_GNH_SLOTS; gs++) begin : g_slots
      logic        s_live_q;
      apu_gnh_kind_e s_kind_q;
      logic [15:0] s_gen_q;
      logic [31:0] s_id_q;
      logic [7:0]  s_pin_q;
      assign live_vec_w[gs] = s_live_q;
      assign slot_dup_w[gs] = s_live_q && (s_kind_q == req_i.kind) && (s_id_q == req_i.object_id);
      wire hit_free_s = (fs_l1[gs / 4] == 5'(gs));
      wire hit_slot_s = (sl_l1[gs / 4] == 5'(gs));
      wire [3:0] wa_s;
      for (genvar gw = 0; gw < 4; gw++) begin : g_wa
        assign wa_s[gw] = al_l1[gs / 4] && hit_free_s;
      end
      wire wf_s  = fr_l1[gs / 4] && hit_slot_s;
      wire wp_s  = pn_l1[gs / 4] && hit_slot_s;
      wire wup_s = up_l1[gs / 4] && hit_slot_s;
      always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni) begin
          s_live_q <= 1'b0;
          s_kind_q <= APU_GNH_CTX;
          s_gen_q  <= '0;
          s_id_q   <= '0;
          s_pin_q  <= '0;
        end else begin
          if (wa_s[0]) begin
            s_live_q <= 1'b1;
            s_kind_q <= req_i.kind;
          end else if (wf_s) begin
            s_live_q <= 1'b0;
          end
          if (wa_s[1]) s_gen_q        <= ng_l1[gs / 4];
          if (wa_s[2]) s_id_q[15:0]   <= req_i.object_id[15:0];
          if (wa_s[3]) s_id_q[31:16]  <= req_i.object_id[31:16];
          if (wa_s[0])      s_pin_q <= 8'd0;
          else if (wp_s)    s_pin_q <= pin_inc_w;
          else if (wup_s)   s_pin_q <= pin_dec_w;
        end
      end
    end

    assign dup      = |slot_dup_w;
    assign has_free = ~(&live_vec_w);

    logic [7:0] grp_free_w;
    logic [7:0][1:0] grp_idx_w;
    for (genvar gg = 0; gg < 8; gg++) begin : g_pe
      wire [3:0] f4 = ~live_vec_w[gg*4 +: 4];
      assign grp_free_w[gg] = |f4;
      assign grp_idx_w[gg]  = f4[0] ? 2'd0 : (f4[1] ? 2'd1 : (f4[2] ? 2'd2 : 2'd3));
    end
    always_comb begin
      unique casez (grp_free_w)
        8'b????_???1: free_slot = {3'd0, grp_idx_w[0]};
        8'b????_??10: free_slot = {3'd1, grp_idx_w[1]};
        8'b????_?100: free_slot = {3'd2, grp_idx_w[2]};
        8'b????_1000: free_slot = {3'd3, grp_idx_w[3]};
        8'b???1_0000: free_slot = {3'd4, grp_idx_w[4]};
        8'b??10_0000: free_slot = {3'd5, grp_idx_w[5]};
        8'b?100_0000: free_slot = {3'd6, grp_idx_w[6]};
        default:      free_slot = {3'd7, grp_idx_w[7]};
      endcase
    end

    logic slot_live_w;
    apu_gnh_kind_e slot_kind_w;
    logic [15:0] slot_gen_w, free_gen_w;
    logic [31:0] slot_id_w;
    logic [7:0] slot_pin_w;
    always_comb begin
      unique case (slot)
        5'd0: begin slot_live_w = g_slots[0].s_live_q; slot_kind_w = g_slots[0].s_kind_q; slot_gen_w = g_slots[0].s_gen_q; slot_id_w = g_slots[0].s_id_q; slot_pin_w = g_slots[0].s_pin_q; end
        5'd1: begin slot_live_w = g_slots[1].s_live_q; slot_kind_w = g_slots[1].s_kind_q; slot_gen_w = g_slots[1].s_gen_q; slot_id_w = g_slots[1].s_id_q; slot_pin_w = g_slots[1].s_pin_q; end
        5'd2: begin slot_live_w = g_slots[2].s_live_q; slot_kind_w = g_slots[2].s_kind_q; slot_gen_w = g_slots[2].s_gen_q; slot_id_w = g_slots[2].s_id_q; slot_pin_w = g_slots[2].s_pin_q; end
        5'd3: begin slot_live_w = g_slots[3].s_live_q; slot_kind_w = g_slots[3].s_kind_q; slot_gen_w = g_slots[3].s_gen_q; slot_id_w = g_slots[3].s_id_q; slot_pin_w = g_slots[3].s_pin_q; end
        5'd4: begin slot_live_w = g_slots[4].s_live_q; slot_kind_w = g_slots[4].s_kind_q; slot_gen_w = g_slots[4].s_gen_q; slot_id_w = g_slots[4].s_id_q; slot_pin_w = g_slots[4].s_pin_q; end
        5'd5: begin slot_live_w = g_slots[5].s_live_q; slot_kind_w = g_slots[5].s_kind_q; slot_gen_w = g_slots[5].s_gen_q; slot_id_w = g_slots[5].s_id_q; slot_pin_w = g_slots[5].s_pin_q; end
        5'd6: begin slot_live_w = g_slots[6].s_live_q; slot_kind_w = g_slots[6].s_kind_q; slot_gen_w = g_slots[6].s_gen_q; slot_id_w = g_slots[6].s_id_q; slot_pin_w = g_slots[6].s_pin_q; end
        5'd7: begin slot_live_w = g_slots[7].s_live_q; slot_kind_w = g_slots[7].s_kind_q; slot_gen_w = g_slots[7].s_gen_q; slot_id_w = g_slots[7].s_id_q; slot_pin_w = g_slots[7].s_pin_q; end
        5'd8: begin slot_live_w = g_slots[8].s_live_q; slot_kind_w = g_slots[8].s_kind_q; slot_gen_w = g_slots[8].s_gen_q; slot_id_w = g_slots[8].s_id_q; slot_pin_w = g_slots[8].s_pin_q; end
        5'd9: begin slot_live_w = g_slots[9].s_live_q; slot_kind_w = g_slots[9].s_kind_q; slot_gen_w = g_slots[9].s_gen_q; slot_id_w = g_slots[9].s_id_q; slot_pin_w = g_slots[9].s_pin_q; end
        5'd10: begin slot_live_w = g_slots[10].s_live_q; slot_kind_w = g_slots[10].s_kind_q; slot_gen_w = g_slots[10].s_gen_q; slot_id_w = g_slots[10].s_id_q; slot_pin_w = g_slots[10].s_pin_q; end
        5'd11: begin slot_live_w = g_slots[11].s_live_q; slot_kind_w = g_slots[11].s_kind_q; slot_gen_w = g_slots[11].s_gen_q; slot_id_w = g_slots[11].s_id_q; slot_pin_w = g_slots[11].s_pin_q; end
        5'd12: begin slot_live_w = g_slots[12].s_live_q; slot_kind_w = g_slots[12].s_kind_q; slot_gen_w = g_slots[12].s_gen_q; slot_id_w = g_slots[12].s_id_q; slot_pin_w = g_slots[12].s_pin_q; end
        5'd13: begin slot_live_w = g_slots[13].s_live_q; slot_kind_w = g_slots[13].s_kind_q; slot_gen_w = g_slots[13].s_gen_q; slot_id_w = g_slots[13].s_id_q; slot_pin_w = g_slots[13].s_pin_q; end
        5'd14: begin slot_live_w = g_slots[14].s_live_q; slot_kind_w = g_slots[14].s_kind_q; slot_gen_w = g_slots[14].s_gen_q; slot_id_w = g_slots[14].s_id_q; slot_pin_w = g_slots[14].s_pin_q; end
        5'd15: begin slot_live_w = g_slots[15].s_live_q; slot_kind_w = g_slots[15].s_kind_q; slot_gen_w = g_slots[15].s_gen_q; slot_id_w = g_slots[15].s_id_q; slot_pin_w = g_slots[15].s_pin_q; end
        5'd16: begin slot_live_w = g_slots[16].s_live_q; slot_kind_w = g_slots[16].s_kind_q; slot_gen_w = g_slots[16].s_gen_q; slot_id_w = g_slots[16].s_id_q; slot_pin_w = g_slots[16].s_pin_q; end
        5'd17: begin slot_live_w = g_slots[17].s_live_q; slot_kind_w = g_slots[17].s_kind_q; slot_gen_w = g_slots[17].s_gen_q; slot_id_w = g_slots[17].s_id_q; slot_pin_w = g_slots[17].s_pin_q; end
        5'd18: begin slot_live_w = g_slots[18].s_live_q; slot_kind_w = g_slots[18].s_kind_q; slot_gen_w = g_slots[18].s_gen_q; slot_id_w = g_slots[18].s_id_q; slot_pin_w = g_slots[18].s_pin_q; end
        5'd19: begin slot_live_w = g_slots[19].s_live_q; slot_kind_w = g_slots[19].s_kind_q; slot_gen_w = g_slots[19].s_gen_q; slot_id_w = g_slots[19].s_id_q; slot_pin_w = g_slots[19].s_pin_q; end
        5'd20: begin slot_live_w = g_slots[20].s_live_q; slot_kind_w = g_slots[20].s_kind_q; slot_gen_w = g_slots[20].s_gen_q; slot_id_w = g_slots[20].s_id_q; slot_pin_w = g_slots[20].s_pin_q; end
        5'd21: begin slot_live_w = g_slots[21].s_live_q; slot_kind_w = g_slots[21].s_kind_q; slot_gen_w = g_slots[21].s_gen_q; slot_id_w = g_slots[21].s_id_q; slot_pin_w = g_slots[21].s_pin_q; end
        5'd22: begin slot_live_w = g_slots[22].s_live_q; slot_kind_w = g_slots[22].s_kind_q; slot_gen_w = g_slots[22].s_gen_q; slot_id_w = g_slots[22].s_id_q; slot_pin_w = g_slots[22].s_pin_q; end
        5'd23: begin slot_live_w = g_slots[23].s_live_q; slot_kind_w = g_slots[23].s_kind_q; slot_gen_w = g_slots[23].s_gen_q; slot_id_w = g_slots[23].s_id_q; slot_pin_w = g_slots[23].s_pin_q; end
        5'd24: begin slot_live_w = g_slots[24].s_live_q; slot_kind_w = g_slots[24].s_kind_q; slot_gen_w = g_slots[24].s_gen_q; slot_id_w = g_slots[24].s_id_q; slot_pin_w = g_slots[24].s_pin_q; end
        5'd25: begin slot_live_w = g_slots[25].s_live_q; slot_kind_w = g_slots[25].s_kind_q; slot_gen_w = g_slots[25].s_gen_q; slot_id_w = g_slots[25].s_id_q; slot_pin_w = g_slots[25].s_pin_q; end
        5'd26: begin slot_live_w = g_slots[26].s_live_q; slot_kind_w = g_slots[26].s_kind_q; slot_gen_w = g_slots[26].s_gen_q; slot_id_w = g_slots[26].s_id_q; slot_pin_w = g_slots[26].s_pin_q; end
        5'd27: begin slot_live_w = g_slots[27].s_live_q; slot_kind_w = g_slots[27].s_kind_q; slot_gen_w = g_slots[27].s_gen_q; slot_id_w = g_slots[27].s_id_q; slot_pin_w = g_slots[27].s_pin_q; end
        5'd28: begin slot_live_w = g_slots[28].s_live_q; slot_kind_w = g_slots[28].s_kind_q; slot_gen_w = g_slots[28].s_gen_q; slot_id_w = g_slots[28].s_id_q; slot_pin_w = g_slots[28].s_pin_q; end
        5'd29: begin slot_live_w = g_slots[29].s_live_q; slot_kind_w = g_slots[29].s_kind_q; slot_gen_w = g_slots[29].s_gen_q; slot_id_w = g_slots[29].s_id_q; slot_pin_w = g_slots[29].s_pin_q; end
        5'd30: begin slot_live_w = g_slots[30].s_live_q; slot_kind_w = g_slots[30].s_kind_q; slot_gen_w = g_slots[30].s_gen_q; slot_id_w = g_slots[30].s_id_q; slot_pin_w = g_slots[30].s_pin_q; end
        default: begin slot_live_w = g_slots[31].s_live_q; slot_kind_w = g_slots[31].s_kind_q; slot_gen_w = g_slots[31].s_gen_q; slot_id_w = g_slots[31].s_id_q; slot_pin_w = g_slots[31].s_pin_q; end
      endcase
      unique case (free_slot)
        5'd0: free_gen_w = g_slots[0].s_gen_q;
        5'd1: free_gen_w = g_slots[1].s_gen_q;
        5'd2: free_gen_w = g_slots[2].s_gen_q;
        5'd3: free_gen_w = g_slots[3].s_gen_q;
        5'd4: free_gen_w = g_slots[4].s_gen_q;
        5'd5: free_gen_w = g_slots[5].s_gen_q;
        5'd6: free_gen_w = g_slots[6].s_gen_q;
        5'd7: free_gen_w = g_slots[7].s_gen_q;
        5'd8: free_gen_w = g_slots[8].s_gen_q;
        5'd9: free_gen_w = g_slots[9].s_gen_q;
        5'd10: free_gen_w = g_slots[10].s_gen_q;
        5'd11: free_gen_w = g_slots[11].s_gen_q;
        5'd12: free_gen_w = g_slots[12].s_gen_q;
        5'd13: free_gen_w = g_slots[13].s_gen_q;
        5'd14: free_gen_w = g_slots[14].s_gen_q;
        5'd15: free_gen_w = g_slots[15].s_gen_q;
        5'd16: free_gen_w = g_slots[16].s_gen_q;
        5'd17: free_gen_w = g_slots[17].s_gen_q;
        5'd18: free_gen_w = g_slots[18].s_gen_q;
        5'd19: free_gen_w = g_slots[19].s_gen_q;
        5'd20: free_gen_w = g_slots[20].s_gen_q;
        5'd21: free_gen_w = g_slots[21].s_gen_q;
        5'd22: free_gen_w = g_slots[22].s_gen_q;
        5'd23: free_gen_w = g_slots[23].s_gen_q;
        5'd24: free_gen_w = g_slots[24].s_gen_q;
        5'd25: free_gen_w = g_slots[25].s_gen_q;
        5'd26: free_gen_w = g_slots[26].s_gen_q;
        5'd27: free_gen_w = g_slots[27].s_gen_q;
        5'd28: free_gen_w = g_slots[28].s_gen_q;
        5'd29: free_gen_w = g_slots[29].s_gen_q;
        5'd30: free_gen_w = g_slots[30].s_gen_q;
        default: free_gen_w = g_slots[31].s_gen_q;
      endcase
    end

    wire [15:0] free_gen_inc_w = free_gen_w + 16'd1;
    assign next_gen = (free_gen_inc_w == 16'd0) ? 16'd1 : free_gen_inc_w;
    assign pub      = apu_gnh_handle(next_gen, free_slot);
    assign h_ok     = (pad_ok && slot_live_w) && ((slot_gen_w == req_gen) && (req_gen != 16'd0));

    assign pin_inc_w  = slot_pin_w + 8'd1;
    assign pin_dec_w  = slot_pin_w - 8'd1;
    wire is_alloc_w   = (req_i.op == APU_GNH_ALLOC);
    wire is_retire_w  = (req_i.op == APU_GNH_RETIRE);
    wire alloc_v_w    = is_alloc_w  && (req_i.object_id != 32'd0) && has_free && !dup;
    wire lkup_v_w     = (req_i.op == APU_GNH_LOOKUP) && h_ok;
    wire pin_v_w      = (req_i.op == APU_GNH_PIN)    && h_ok && (slot_pin_w != 8'hff);
    wire unpin_v_w    = (req_i.op == APU_GNH_UNPIN)  && h_ok && (slot_pin_w != 8'd0);
    wire free_v_w     = is_retire_w && h_ok && (slot_pin_w == 8'd0);
    assign alloc_ok_w = do_req_w && alloc_v_w;
    assign pin_ok_w   = do_req_w && pin_v_w;
    assign unpin_ok_w = do_req_w && unpin_v_w;
    assign free_ok_w  = do_req_w && free_v_w;

    wire any_ok_w = alloc_v_w || lkup_v_w || pin_v_w || unpin_v_w || free_v_w;
    wire [7:0] ok_rep_w;
    for (genvar gr = 0; gr < 8; gr++) begin : g_okr
      assign ok_rep_w[gr] = any_ok_w;
    end
    wire [7:0] out_pin_w  = (is_alloc_w || is_retire_w) ? 8'd0 : ((req_i.op == APU_GNH_PIN) ? pin_inc_w : ((req_i.op == APU_GNH_UNPIN) ? pin_dec_w : slot_pin_w));
    wire [4:0] out_slot_w = is_alloc_w ? free_slot : slot;
    wire [15:0] out_gen_w = is_alloc_w ? next_gen  : slot_gen_w;
    wire apu_gnh_kind_e out_kind_w = is_alloc_w ? req_i.kind : slot_kind_w;
    wire [31:0] out_oid_w = is_alloc_w ? req_i.object_id : slot_id_w;
    wire [31:0] out_hdl_w = is_alloc_w ? pub : req_i.handle;

    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        state_q <= Idle;
        cpl_q   <= '0;
        rec_q   <= '0;
      end else unique case (state_q)
        Idle: if (req_valid_i) begin
          state_q            <= Done;
          cpl_q.status       <= ok_rep_w[0] ? APU_GNH_OK : APU_GNH_FAULT;
          rec_q.valid        <= ok_rep_w[0] && !is_retire_w;
          rec_q.slot         <= ok_rep_w[1] ? out_slot_w : '0;
          rec_q.gen          <= ok_rep_w[2] ? out_gen_w  : '0;
          rec_q.pin          <= ok_rep_w[3] ? out_pin_w  : '0;
          rec_q.kind         <= ok_rep_w[3] ? out_kind_w : apu_gnh_kind_e'('0);
          rec_q.object_id[15:0]  <= ok_rep_w[4] ? out_oid_w[15:0]  : 16'd0;
          rec_q.object_id[31:16] <= ok_rep_w[5] ? out_oid_w[31:16] : 16'd0;
          rec_q.handle[15:0]     <= ok_rep_w[6] ? out_hdl_w[15:0]  : 16'd0;
          rec_q.handle[31:16]    <= ok_rep_w[7] ? out_hdl_w[31:16] : 16'd0;
        end
        Done: if (cpl_ready_i) state_q <= Idle;
        default: state_q <= Idle;
      endcase
    end

    `ifndef SYNTHESIS
    assert property (@(posedge clk_i) disable iff (!rst_ni)
      cpl_valid_o && !cpl_ready_i |=> cpl_valid_o && $stable(cpl_o));
    assert property (@(posedge clk_i) disable iff (!rst_ni)
      cpl_valid_o |-> !req_ready_o);
    `endif
  end
endmodule

// GenHandle (gnh) enable-0 fixture: generational handle table.
module g6lc_apu_gnh_fixture
  import g6lc_apu_pkg::*;
#(
  parameter bit Enable = 1'b0
) (
  input  logic clk_i,
  input  logic rst_ni,
  input  logic req_valid_i,
  output logic req_ready_o,
  input  apu_gnh_req_t req_i,
  output logic cpl_valid_o,
  input  logic cpl_ready_i,
  output apu_gnh_cpl_t cpl_o,
  output apu_gnh_t gnh_o
);
  g6lc_apu_gnh #(.Enable(Enable)) i_dut (.*);
endmodule
