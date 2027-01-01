// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial

// ST-009A per-slot discovery and lifecycle machine.
module g6lc_storamic_discovery #(
  parameter int unsigned DebounceCycles = 4,
  parameter int unsigned PowerTimeout = 64,
  parameter int unsigned DescTimeout = 64,
  parameter int unsigned InitTimeout = 256,
  parameter int unsigned DescMaxWords = 32,
  parameter logic [63:0] MaxRamBytes = 64'hFFFF_FFFF_FFFF_FFFF,
  parameter logic [63:0] MaxFlashBytes = 64'hFFFF_FFFF_FFFF_FFFF,
  parameter logic [3:0] SupportedProfile = 4'h0
) (
  input logic clk_i,
  input logic rst_ni,
  input logic testmode_i,
  input logic presence_i,
  input logic [3:0] profile_strap_i,
  input logic power_good_i,
  output logic power_en_o,
  output logic desc_req_o,
  output logic [7:0] desc_addr_o,
  input logic desc_valid_i,
  input logic [31:0] desc_data_i,
  input logic desc_error_i,
  output logic init_req_o,
  input logic init_done_i,
  input logic init_error_i,
  input logic quiesce_req_i,
  input logic drain_i,
  input logic fault_clear_i,
  output g6lc_storamic_discovery_pkg::state_t state_o,
  output g6lc_storamic_discovery_pkg::fault_t fault_o,
  output g6lc_storamic_region_pkg::slot_desc_t slot_desc_o,
  output logic ram_ready_o,
  output logic flash_ready_o,
  output logic persist_ready_o,
  output logic persist_cap_o,
  output logic [63:0] flash_bytes_o,
  output logic [31:0] erase_bytes_o,
  output logic fault_event_o,
  output logic ready_event_o
);
  import g6lc_storamic_discovery_pkg::*;

  // pragma translate_off
  initial begin
    if (DebounceCycles < 1) $fatal(1, "STORAMIC_DISC_PARAM_DEBOUNCE");
    if (PowerTimeout < 1) $fatal(1, "STORAMIC_DISC_PARAM_POWER_TIMEOUT");
    if (DescTimeout < 1) $fatal(1, "STORAMIC_DISC_PARAM_DESC_TIMEOUT");
    if (InitTimeout < 1) $fatal(1, "STORAMIC_DISC_PARAM_INIT_TIMEOUT");
    if (DescMaxWords < DescMinWords || DescMaxWords > 256)
      $fatal(1, "STORAMIC_DISC_PARAM_DESC_MAX_WORDS");
  end
  // pragma translate_on

  logic [4:0] async_in, sync_out;
  logic power_good_sync;
  assign async_in = {presence_i, profile_strap_i};
  g6lc_storamic_sync #(.Width(5)) i_pres_strap (
    .clk_i, .rst_ni, .testmode_i, .in_i(async_in), .out_o(sync_out)
  );
  g6lc_storamic_sync #(.Width(1)) i_power_good (
    .clk_i, .rst_ni, .testmode_i, .in_i(power_good_i), .out_o(power_good_sync)
  );
  logic pres_sync;
  logic [3:0] strap_sync;
  assign {pres_sync, strap_sync} = sync_out;

  localparam int unsigned DEB_W = (DebounceCycles > 1) ? $clog2(DebounceCycles + 1) : 1;
  localparam int unsigned MAX_TMO = (InitTimeout > PowerTimeout ?
                                    (InitTimeout > DescTimeout ? InitTimeout : DescTimeout) :
                                    (PowerTimeout > DescTimeout ? PowerTimeout : DescTimeout));
  localparam int unsigned TMR_W = (MAX_TMO > 1) ? $clog2(MAX_TMO + 1) : 1;

  logic             pres_db;
  logic [DEB_W-1:0] deb_cnt;
  wire              deb_done    = (DebounceCycles <= 1) ? 1'b1 : (deb_cnt >= DEB_W'(DebounceCycles - 1));
  wire              pres_commit = (pres_sync != pres_db) && deb_done;
  wire              pres_eff    = pres_commit ? pres_sync : pres_db;

  state_t      state_q;
  fault_t      fault_q;
  logic        state_is_ready_q;
  logic [3:0]  strap_q;
  logic [TMR_W-1:0] timer_q;
  logic [7:0]  idx_q;
  logic [15:0] len_q, len_m1_q;
  logic [31:0] sum_q;
  logic magic_bad_q, ver_bad_q, len_bad_q, sum_bad_q;
  logic ident_bad_q, flags_bad_q, resv_bad_q;
  logic [31:0] ident_q, flags_q;
  logic [63:0] ram_q, res_q, flash_q;
  logic [31:0] erase_q;
  g6lc_storamic_region_pkg::slot_desc_t slot_desc_q;

  wire ram_z   = (ram_q[31:0] == 32'd0)   && (ram_q[63:32] == 32'd0);
  wire flash_z = (flash_q[31:0] == 32'd0) && (flash_q[63:32] == 32'd0);
  wire erase_z = (erase_q[15:0] == 16'd0) && (erase_q[31:16] == 16'd0);
  wire erase_pow2 = !erase_z && ((erase_q & (erase_q - 32'd1)) == 32'd0);

  wire ram_over, flash_over;
  if (MaxRamBytes == '1) assign ram_over = 1'b0;
  else assign ram_over = ram_q > MaxRamBytes;
  if (MaxFlashBytes == '1) assign flash_over = 1'b0;
  else assign flash_over = flash_q > MaxFlashBytes;
  wire capacity_bad = ram_over || (res_q > ram_q) || flash_over ||
                      (flags_q[0] ^ !ram_z) || (flags_q[1] ^ !flash_z);
  wire geometry_bad = (!erase_z && !erase_pow2) || (flags_q[1] ^ !erase_z);

  // Flat one-hot priority encode for Validate (eliminates 10-deep else-if chain).
  wire [8:0] val_bad_v = {resv_bad_q, geometry_bad, capacity_bad, flags_bad_q,
                          ident_bad_q, sum_bad_q, len_bad_q, ver_bad_q, magic_bad_q};
  wire val_any_bad = |val_bad_v;
  wire vb0 = val_bad_v[0];
  wire vb1 = !vb0 && val_bad_v[1];
  wire vb2 = !(|val_bad_v[1:0]) && val_bad_v[2];
  wire vb3 = !(|val_bad_v[2:0]) && val_bad_v[3];
  wire vb4 = !(|val_bad_v[3:0]) && val_bad_v[4];
  wire vb5 = !(|val_bad_v[4:0]) && val_bad_v[5];
  wire vb6 = !(|val_bad_v[5:0]) && val_bad_v[6];
  wire vb7 = !(|val_bad_v[6:0]) && val_bad_v[7];
  wire vb8 = !(|val_bad_v[7:0]) && val_bad_v[8];
  wire [3:0] val_fault_w =
      ({4{vb0}} & FaultMagic)    | ({4{vb1}} & FaultVersion)  | ({4{vb2}} & FaultLength) |
      ({4{vb3}} & FaultChecksum) | ({4{vb4}} & FaultIdentity) | ({4{vb5}} & FaultFlags)  |
      ({4{vb6}} & FaultCapacity) | ({4{vb7}} & FaultGeometry) | ({4{vb8}} & FaultReserved);

  wire pwr_tmo  = (timer_q >= TMR_W'(PowerTimeout - 1));
  wire dsc_tmo  = (timer_q >= TMR_W'(DescTimeout  - 1));
  wire ini_tmo  = (timer_q >= TMR_W'(InitTimeout  - 1));
  wire desc_hit = (state_q == Identify) && pres_eff && !desc_error_i && desc_valid_i;

  // H-PT1 Domain 1: Debounce & phase timer
  wire tmr_clr = ((state_q == Absent)     && pres_eff) ||
                 ((state_q == PowerCheck) && pres_eff && (strap_sync == SupportedProfile)) ||
                 ((state_q == PowerWait)  && pres_eff && power_good_sync) ||
                 desc_hit ||
                 ((state_q == Validate)   && pres_eff && !val_any_bad) ||
                 ((state_q == Initialize) && pres_eff && !init_error_i && init_done_i) ||
                 ((state_q == Ready)      && pres_eff && quiesce_req_i);

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_deb_tmr
    if (!rst_ni) begin
      pres_db <= 1'b0;
      deb_cnt <= '0;
      timer_q <= '0;
    end else begin
      if (pres_sync != pres_db) begin
        if (deb_done) begin
          pres_db <= pres_sync;
          deb_cnt <= '0;
        end else deb_cnt <= deb_cnt + 1'b1;
      end else deb_cnt <= '0;

      if (tmr_clr)                 timer_q <= '0;
      else if (timer_q != '1)      timer_q <= timer_q + 1'b1;
    end
  end

  // H-PT1 Domain 2: Descriptor capture, running checksum & validation flags
  wire id_enter = (state_q == PowerWait) && pres_eff && power_good_sync;
  wire [31:0] sum_next = sum_q + desc_data_i;
  wire sum_nz = (sum_next[15:0] != 16'd0) || (sum_next[31:16] != 16'd0);
  wire d_is_zero = (desc_data_i[15:0] == 16'd0) && (desc_data_i[31:16] == 16'd0);
  wire d_magic_bad = (desc_data_i[15:0] != DescMagic[15:0]) || (desc_data_i[31:16] != DescMagic[31:16]);
  wire d_ver_bad   = (desc_data_i[31:16] != DescVersion);
  wire d_len_bad   = (desc_data_i[15:0] < 16'(DescMinWords)) || (desc_data_i[15:0] > 16'(DescMaxWords));
  wire idx_is_last = ({8'h0, idx_q} == len_m1_q) && (len_q != 16'd0);
  wire idx_lt_last = ({8'h0, idx_q} <  len_m1_q);

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_desc_chk
    if (!rst_ni) begin
      strap_q     <= '0;
      idx_q       <= '0;
      len_q       <= '0;
      len_m1_q    <= '0;
      sum_q       <= '0;
      magic_bad_q <= 1'b0;
      ver_bad_q   <= 1'b0;
      len_bad_q   <= 1'b0;
      sum_bad_q   <= 1'b0;
      ident_bad_q <= 1'b0;
      flags_bad_q <= 1'b0;
      resv_bad_q  <= 1'b0;
    end else begin
      if (state_q == PowerCheck) strap_q <= strap_sync;
      if (id_enter) begin
        idx_q <= '0; sum_q <= '0;
        magic_bad_q <= 1'b0; ver_bad_q <= 1'b0; len_bad_q <= 1'b0; sum_bad_q <= 1'b0;
        ident_bad_q <= 1'b0; flags_bad_q <= 1'b0; resv_bad_q <= 1'b0;
      end else if (desc_hit) begin
        sum_q <= sum_next;
        case (idx_q)
          8'd0: begin
            magic_bad_q <= d_magic_bad;
            if (!d_magic_bad && !idx_is_last) idx_q <= idx_q + 8'd1;
          end
          8'd1: begin
            ver_bad_q <= d_ver_bad;
            len_bad_q <= d_len_bad;
            len_q     <= desc_data_i[15:0];
            len_m1_q  <= desc_data_i[15:0] - 16'd1;
            if (!(d_ver_bad || d_len_bad) && !idx_is_last) idx_q <= idx_q + 8'd1;
          end
          8'd2: begin
            ident_bad_q <= d_is_zero;
            if (!idx_is_last) idx_q <= idx_q + 8'd1;
          end
          8'd3: begin
            flags_bad_q <= ((desc_data_i & ~DescFlagsKnown) != 32'd0) ||
                           !(desc_data_i[0] || desc_data_i[1]) ||
                           (desc_data_i[11:8] != strap_q);
            if (!idx_is_last) idx_q <= idx_q + 8'd1;
          end
          8'd4, 8'd5, 8'd6, 8'd7, 8'd8, 8'd9, 8'd10: begin
            if (!idx_is_last) idx_q <= idx_q + 8'd1;
          end
          default: begin
            if (idx_lt_last && !d_is_zero) resv_bad_q <= 1'b1;
            if (!idx_is_last) idx_q <= idx_q + 8'd1;
          end
        endcase
        if (idx_is_last) sum_bad_q <= sum_nz;
      end
    end
  end

  // H-PT1 Domain 3: Cold descriptor words & published slot_desc_q
  wire rdy_enter = (state_q == Initialize) && pres_eff && !init_error_i && init_done_i;
  wire rdy_drop  = ((state_q == Ready) && !pres_eff) ||
                   ((state_q == Quiesce) && (!pres_eff || drain_i));

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_desc_words
    if (!rst_ni) begin
      ident_q <= '0; flags_q <= '0; ram_q <= '0; res_q <= '0;
      flash_q <= '0; erase_q <= '0; slot_desc_q <= '0;
    end else begin
      if (desc_hit) begin
        case (idx_q)
          8'd2:  ident_q       <= desc_data_i;
          8'd3:  flags_q       <= desc_data_i;
          8'd4:  ram_q[31:0]   <= desc_data_i;
          8'd5:  ram_q[63:32]  <= desc_data_i;
          8'd6:  res_q[31:0]   <= desc_data_i;
          8'd7:  res_q[63:32]  <= desc_data_i;
          8'd8:  flash_q[31:0] <= desc_data_i;
          8'd9:  flash_q[63:32]<= desc_data_i;
          8'd10: erase_q       <= desc_data_i;
          default: ;
        endcase
      end
      if (rdy_enter) begin
        slot_desc_q <= '{present: 1'b1, identity: ident_q, ram_bytes: ram_q, reserved_bytes: res_q};
      end else if (rdy_drop) begin
        slot_desc_q <= '0;
      end
    end
  end

  // H-PT1 Domain 4: Narrow lifecycle FSM
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_fsm
    if (!rst_ni) begin
      state_q          <= Absent;
      state_is_ready_q <= 1'b0;
      fault_q          <= FaultNone;
      fault_event_o    <= 1'b0;
      ready_event_o    <= 1'b0;
    end else begin
      fault_event_o <= 1'b0;
      ready_event_o <= 1'b0;
      unique case (state_q)
        Absent: begin
          fault_q <= FaultNone;
          if (pres_eff) state_q <= Present;
        end
        Present: state_q <= pres_eff ? PowerCheck : Absent;
        PowerCheck: begin
          if (!pres_eff) state_q <= Absent;
          else if (strap_sync == SupportedProfile) state_q <= PowerWait;
          else begin state_q <= Fault; fault_q <= FaultProfile; fault_event_o <= 1'b1; end
        end
        PowerWait: begin
          if (!pres_eff) begin state_q <= Fault; fault_q <= FaultRemoved; fault_event_o <= 1'b1; end
          else if (power_good_sync) state_q <= Identify;
          else if (pwr_tmo) begin state_q <= Fault; fault_q <= FaultPowerTimeout; fault_event_o <= 1'b1; end
        end
        Identify: begin
          if (!pres_eff) begin state_q <= Fault; fault_q <= FaultRemoved; fault_event_o <= 1'b1; end
          else if (desc_error_i) begin state_q <= Fault; fault_q <= FaultDescRead; fault_event_o <= 1'b1; end
          else if (desc_valid_i) begin
            if (((idx_q == 8'd0) && d_magic_bad) ||
                ((idx_q == 8'd1) && (d_ver_bad || d_len_bad)) ||
                idx_is_last) state_q <= Validate;
          end else if (dsc_tmo) begin state_q <= Fault; fault_q <= FaultDescTimeout; fault_event_o <= 1'b1; end
        end
        Validate: begin
          if (!pres_eff) begin state_q <= Fault; fault_q <= FaultRemoved; fault_event_o <= 1'b1; end
          else if (val_any_bad) begin state_q <= Fault; fault_q <= fault_t'(val_fault_w); fault_event_o <= 1'b1; end
          else state_q <= Initialize;
        end
        Initialize: begin
          if (!pres_eff) begin state_q <= Fault; fault_q <= FaultRemoved; fault_event_o <= 1'b1; end
          else if (init_error_i) begin state_q <= Fault; fault_q <= FaultInit; fault_event_o <= 1'b1; end
          else if (init_done_i) begin
            state_q <= Ready; state_is_ready_q <= 1'b1; ready_event_o <= 1'b1;
          end else if (ini_tmo) begin state_q <= Fault; fault_q <= FaultInit; fault_event_o <= 1'b1; end
        end
        Ready: begin
          if (!pres_eff) begin
            state_q <= Fault; state_is_ready_q <= 1'b0; fault_q <= FaultRemoved; fault_event_o <= 1'b1;
          end else if (quiesce_req_i) begin
            state_q <= Quiesce; state_is_ready_q <= 1'b0;
          end
        end
        Quiesce: begin
          if (!pres_eff) begin state_q <= Fault; fault_q <= FaultRemoved; fault_event_o <= 1'b1; end
          else if (drain_i) state_q <= Quiesced;
        end
        Quiesced: if (!pres_eff) state_q <= Absent;
        Fault: if (!pres_eff && fault_clear_i) begin state_q <= Absent; fault_q <= FaultNone; end
        default: begin state_q <= Fault; state_is_ready_q <= 1'b0; end
      endcase
    end
  end

  assign power_en_o = (state_q == PowerWait) || (state_q == Identify) || (state_q == Validate) ||
                      (state_q == Initialize) || state_is_ready_q || (state_q == Quiesce);
  assign desc_req_o = (state_q == Identify);
  assign desc_addr_o = idx_q;
  assign init_req_o = (state_q == Initialize);
  assign state_o    = state_q;
  assign fault_o    = fault_q;

  // A134 + A146: `state_is_ready_q` 0-FO4 flop + byte-sliced output gates (<4 FO4!)
  for (genvar b = 0; b < 8; b++) begin : gen_disc_wide_lane
    logic rdy_b;
    assign rdy_b = state_is_ready_q;
    assign flash_bytes_o[b*8 +: 8]              = rdy_b ? flash_q[b*8 +: 8]                   : 8'h00;
    assign slot_desc_o.ram_bytes[b*8 +: 8]      = rdy_b ? slot_desc_q.ram_bytes[b*8 +: 8]     : 8'h00;
    assign slot_desc_o.reserved_bytes[b*8 +: 8] = rdy_b ? slot_desc_q.reserved_bytes[b*8 +: 8]: 8'h00;
  end
  for (genvar b = 0; b < 4; b++) begin : gen_disc_id_lane
    logic rdy_b;
    assign rdy_b = state_is_ready_q;
    assign erase_bytes_o[b*8 +: 8]         = rdy_b ? erase_q[b*8 +: 8]                : 8'h00;
    assign slot_desc_o.identity[b*8 +: 8]  = rdy_b ? slot_desc_q.identity[b*8 +: 8]   : 8'h00;
  end
  assign slot_desc_o.present = state_is_ready_q ? slot_desc_q.present : 1'b0;
  assign ram_ready_o         = state_is_ready_q && flags_q[0];
  assign flash_ready_o       = state_is_ready_q && flags_q[1];
  assign persist_ready_o     = 1'b0;
  assign persist_cap_o       = state_is_ready_q && flags_q[2];
endmodule
