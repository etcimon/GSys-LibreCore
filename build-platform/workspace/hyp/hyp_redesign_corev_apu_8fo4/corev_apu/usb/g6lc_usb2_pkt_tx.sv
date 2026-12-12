// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// USB 2.0 packet transmitter (hyp8 8-FO4 redesign v2: Rank-0 cycle-exact).
// Adds A134 last_byte_q companion flag (0-FO4 flop updated at byte refill)
// and splits crcreg_q / crcbits_q domains (eliminating 10b cmp on hot bit step).

module g6lc_usb2_pkt_tx (
    input  logic        clk_i,
    input  logic        rst_ni,
    input  logic        test_en_i,

    input  logic        start_i,
    input  logic [3:0]  pid_i,
    input  logic [10:0] field_i,
    input  logic [9:0]  plen_i,

    input  logic [7:0]  pdata_i,
    input  logic        pvalid_i,
    output logic        pready_o,

    output logic        obit_o,
    output logic        ovalid_o,
    input  logic        oready_i,

    output logic        eop_o,
    output logic        busy_o
);

  typedef enum logic [3:0] {
    TX_IDLE, TX_SYNC, TX_PID, TX_FIELD, TX_CRC5, TX_DATA, TX_CRC16, TX_DONE
  } tx_state_e;

  tx_state_e   state_q;
  logic [3:0]  bitpos_q;
  logic [7:0]  pid_sh_q;
  logic [10:0] field_sh_q;
  logic        is_token_q, is_data_q, is_handshake_q;
  logic [9:0]  plen_q;
  logic        plen_zero_q;
  logic [9:0]  datacnt_q;
  logic        last_byte_q;  // A134: 1 once datacnt_q == plen_q
  logic [7:0]  data_sh_q;
  logic        bufvalid_q;
  logic [15:0] crc16_q;
  logic [4:0]  crc5_q;
  logic [15:0] crcreg_q;
  logic [4:0]  crcbits_q;

  assign busy_o = (state_q != TX_IDLE);

  wire start_tok = (pid_i == 4'h1) || (pid_i == 4'h9) || (pid_i == 4'hD) ||
                   (pid_i == 4'h5) || (pid_i == 4'h4);
  wire start_dat = (pid_i == 4'h3) || (pid_i == 4'hB) || (pid_i == 4'h7) || (pid_i == 4'hF);
  wire start_hsk = !start_tok && !start_dat;

  logic cur_bit, emitting;
  always_comb begin
    cur_bit  = 1'b0;
    emitting = 1'b0;
    case (state_q)
      TX_SYNC:  begin cur_bit = (bitpos_q == 4'd7); emitting = 1'b1; end
      TX_PID:   begin cur_bit = pid_sh_q[0];        emitting = 1'b1; end
      TX_FIELD: begin cur_bit = field_sh_q[0];      emitting = 1'b1; end
      TX_CRC5:  begin cur_bit = crcreg_q[4];        emitting = 1'b1; end
      TX_DATA:  begin cur_bit = data_sh_q[0];       emitting = bufvalid_q; end
      TX_CRC16: begin cur_bit = crcreg_q[15];       emitting = 1'b1; end
      default:  emitting = 1'b0;
    endcase
  end

  assign ovalid_o = emitting;
  assign obit_o   = cur_bit;
  wire step = emitting && oready_i;

  wire        c5_fb    = crc5_q[4] ^ cur_bit;
  wire [4:0]  c5_next  = {crc5_q[3], crc5_q[2], crc5_q[1] ^ c5_fb, crc5_q[0], c5_fb};
  wire        c16_fb   = crc16_q[15] ^ cur_bit;
  wire [15:0] c16_next = {crc16_q[14] ^ c16_fb, crc16_q[13:2],
                          crc16_q[1]  ^ c16_fb, crc16_q[0], c16_fb};

  wire need_byte = (state_q != TX_IDLE) && (state_q != TX_DONE) && is_data_q &&
                   !bufvalid_q && !last_byte_q;
  assign pready_o = need_byte;
  wire buf_fill   = need_byte && pvalid_i;

  wire ev_start   = (state_q == TX_IDLE)  && start_i;
  wire ev_pid     = (state_q == TX_PID)   && step;
  wire ev_field   = (state_q == TX_FIELD) && step;
  wire ev_crc5    = (state_q == TX_CRC5)  && step;
  wire ev_data    = (state_q == TX_DATA)  && step;
  wire ev_crc16   = (state_q == TX_CRC16) && step;
  wire ev_done    = (state_q == TX_DONE);
  wire bp_eq7     = (bitpos_q == 4'd7);
  wire bp_eq10    = (bitpos_q == 4'd10);
  wire data_last  = ev_data && bp_eq7 && last_byte_q;
  wire pid_zdata  = ev_pid && bp_eq7 && is_data_q && plen_zero_q;
  wire fld_last   = ev_field && bp_eq10;

  // Domain 1: FSM state & bitpos_q & eop_o
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_fsm
    if (!rst_ni) begin
      state_q  <= TX_IDLE;
      bitpos_q <= 4'd0;
      eop_o    <= 1'b0;
    end else begin
      eop_o <= ev_done;
      unique case (state_q)
        TX_IDLE: if (start_i) begin
          state_q  <= TX_SYNC;
          bitpos_q <= 4'd0;
        end
        TX_SYNC: if (step) begin
          if (bp_eq7) begin bitpos_q <= 4'd0; state_q <= TX_PID; end
          else              bitpos_q <= bitpos_q + 4'd1;
        end
        TX_PID: if (step) begin
          if (bp_eq7) begin
            bitpos_q <= 4'd0;
            if (is_handshake_q)   state_q <= TX_DONE;
            else if (is_token_q)  state_q <= TX_FIELD;
            else if (plen_zero_q) state_q <= TX_CRC16;
            else                  state_q <= TX_DATA;
          end else begin
            bitpos_q <= bitpos_q + 4'd1;
          end
        end
        TX_FIELD: if (step) begin
          if (bp_eq10) begin bitpos_q <= 4'd0; state_q <= TX_CRC5; end
          else               bitpos_q <= bitpos_q + 4'd1;
        end
        TX_CRC5:  if (step && (crcbits_q == 5'd1)) state_q <= TX_DONE;
        TX_DATA: if (step) begin
          if (bp_eq7) begin
            bitpos_q <= 4'd0;
            if (last_byte_q) state_q <= TX_CRC16;
          end else begin
            bitpos_q <= bitpos_q + 4'd1;
          end
        end
        TX_CRC16: if (step && (crcbits_q == 5'd1)) state_q <= TX_DONE;
        TX_DONE:  state_q <= TX_IDLE;
        default:  state_q <= TX_IDLE;
      endcase
    end
  end

  // Domain 2: Packet metadata & header shift registers
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_hdr
    if (!rst_ni) begin
      pid_sh_q       <= 8'd0;
      field_sh_q     <= 11'd0;
      is_token_q     <= 1'b0;
      is_data_q      <= 1'b0;
      is_handshake_q <= 1'b0;
      plen_q         <= 10'd0;
      plen_zero_q    <= 1'b1;
    end else if (ev_start) begin
      pid_sh_q       <= {~pid_i, pid_i};
      field_sh_q     <= field_i;
      is_token_q     <= start_tok;
      is_data_q      <= start_dat;
      is_handshake_q <= start_hsk;
      plen_q         <= plen_i;
      plen_zero_q    <= (plen_i == 10'd0);
    end else begin
      if (ev_pid)   pid_sh_q   <= {1'b0, pid_sh_q[7:1]};
      if (ev_field) field_sh_q <= {1'b0, field_sh_q[10:1]};
    end
  end

  // Domain 3: Payload skid buffer & byte counter + A134 last_byte_q
  wire [9:0] datacnt_p1 = datacnt_q + 10'd1;
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_skid
    if (!rst_ni) begin
      data_sh_q   <= 8'd0;
      bufvalid_q  <= 1'b0;
      datacnt_q   <= 10'd0;
      last_byte_q <= 1'b1;
    end else if (ev_start) begin
      bufvalid_q  <= 1'b0;
      datacnt_q   <= 10'd0;
      last_byte_q <= (plen_i == 10'd0);
    end else if (buf_fill) begin
      data_sh_q   <= pdata_i;
      bufvalid_q  <= 1'b1;
      datacnt_q   <= datacnt_p1;
      last_byte_q <= (datacnt_p1 == plen_q);
    end else if (ev_data) begin
      if (bp_eq7) bufvalid_q <= 1'b0;
      else        data_sh_q  <= {1'b0, data_sh_q[7:1]};
    end
  end

  // Domain 4: CRC5 & CRC16 accumulators
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_crc_acc
    if (!rst_ni) begin
      crc5_q  <= 5'h1F;
      crc16_q <= 16'hFFFF;
    end else if (ev_start) begin
      crc5_q  <= 5'h1F;
      crc16_q <= 16'hFFFF;
    end else begin
      if (ev_field) crc5_q  <= c5_next;
      if (ev_data)  crc16_q <= c16_next;
    end
  end

  // Domain 5a: CRC output shift register
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_crcreg
    if (!rst_ni)        crcreg_q <= 16'h0;
    else if (pid_zdata) crcreg_q <= ~crc16_q;
    else if (fld_last)  crcreg_q <= {11'h0, ~c5_next};
    else if (data_last) crcreg_q <= ~c16_next;
    else if (ev_crc5)   crcreg_q[4:0] <= {crcreg_q[3:0], 1'b0};
    else if (ev_crc16)  crcreg_q <= {crcreg_q[14:0], 1'b0};
  end

  // Domain 5b: CRC bit countdown
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_crcbits
    if (!rst_ni)                    crcbits_q <= 5'd0;
    else if (pid_zdata || data_last) crcbits_q <= 5'd16;
    else if (fld_last)              crcbits_q <= 5'd5;
    else if (ev_crc5 || ev_crc16)   crcbits_q <= crcbits_q - 5'd1;
  end

  logic unused_test_en;
  assign unused_test_en = test_en_i;

endmodule
