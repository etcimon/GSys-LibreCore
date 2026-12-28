// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// Two RGB565 lines in front of g6lc_hdmi_scanout. One line is shown while
// the other is filled by a single 64-bit INCR burst (160 beats, stride
// 1280). Each beat writes four lanes, one address each, so a line is
// stored before the scanner needs the next one. The scanner is held until
// line 0 is in. HdmiEn=0 issues no AR. Not a shader, not ai_island, not a TMDS PHY.

module g6lc_hdmi_linebuf #(
  parameter bit          HdmiEn = 1'b0,
  parameter int unsigned HAct   = 640,
  parameter int unsigned VAct   = 480,
  parameter int unsigned Stride = 1280
) (
  input  logic        clk_i,
  input  logic        rst_ni,
  input  logic [31:0] base_i,
  output logic        run_o,
  input  logic        fb_re_i,
  input  logic [15:0] fb_x_i,
  input  logic [15:0] fb_y_i,
  output logic [15:0] fb_rdata_o,
  output logic        ar_valid_o,
  input  logic        ar_ready_i,
  output logic [31:0] ar_addr_o,
  output logic [7:0]  ar_len_o,
  output logic [2:0]  ar_size_o,
  output logic [1:0]  ar_burst_o,
  input  logic        r_valid_i,
  output logic        r_ready_o,
  input  logic [63:0] r_data_i,
  input  logic        r_last_i
);
  localparam int unsigned Beats = HAct / 4;

  if (!HdmiEn) begin : gen_off
    assign run_o      = 1'b0;
    assign fb_rdata_o = '0;
    assign ar_valid_o = 1'b0;
    assign ar_addr_o  = '0;
    assign ar_len_o   = '0;
    assign ar_size_o  = '0;
    assign ar_burst_o = '0;
    assign r_ready_o  = 1'b0;
    logic unused;
    assign unused = clk_i | rst_ni | (|base_i) | fb_re_i | (|fb_x_i) |
                    (|fb_y_i) | ar_ready_i | r_valid_i | (|r_data_i) | r_last_i;
  end else begin : gen_on
    // Lane k holds pixels x where x[1:0] == k. One write per lane per beat.
    // Depth is 256, not 160: a non-power-of-two array leaves the upper
    // read-mux addresses undriven, and check -assert rejects them. Beats
    // still occupy 0..159.
    localparam int unsigned LaneN = 256;
    logic [15:0] b0_0 [0:LaneN-1];
    logic [15:0] b0_1 [0:LaneN-1];
    logic [15:0] b0_2 [0:LaneN-1];
    logic [15:0] b0_3 [0:LaneN-1];
    logic [15:0] b1_0 [0:LaneN-1];
    logic [15:0] b1_1 [0:LaneN-1];
    logic [15:0] b1_2 [0:LaneN-1];
    logic [15:0] b1_3 [0:LaneN-1];
    logic        valid0_q, valid1_q;
    // Fetch policy is demand-driven in scan-position space. pos counts
    // active scan lines monotonically (pos % VAct = line, pos / VAct =
    // frame), so every frame's lines are refetched — required because the
    // scanout revisits lines 0..VAct-1 each frame and the two banks can
    // only hold the last two fetched. A bank is evictable once its pos
    // falls behind the displayed pos; hits match pos equality, which also
    // makes stale-frame content miss automatically.
    logic [31:0] tag0_q, tag1_q;       // scan pos held by each bank
    logic        fetch_q, armed_q, run_q, victim_q;
    logic [31:0] scan_pos_q;           // pos of the line being scanned
    logic [31:0] next_pos_q;           // next pos to fetch
    logic [31:0] fetch_tag_q;          // pos of the armed/in-flight fetch
    logic [15:0] prev_fby_q;
    logic [31:0] line_off_q;           // (pos % VAct) * Stride
    logic [7:0]  beat_q;
    logic [15:0] rdata_q;
    wire [7:0]  pixw   = fb_x_i[9:2];
    wire        r_beat = fetch_q && armed_q && r_valid_i;
    wire        r_end  = r_beat && r_last_i;

    // A new scan line starts when fb_y_i enters the active region with a
    // new value; blanking lines (fb_y_i >= VAct) do not advance pos.
    wire new_scan_line = (fb_y_i < 16'(VAct)) && (fb_y_i != prev_fby_q);
    // Fetch cursor target: never behind the next needed line. Before
    // run_q the current pos itself still needs fetching (pos0), so the
    // floor is scan_pos; afterwards it is scan_pos + 1.
    wire [31:0] min_pos_w  = scan_pos_q + {31'h0, run_q};
    wire [31:0] want_pos_w = (next_pos_q > min_pos_w) ? next_pos_q : min_pos_w;
    // Bank evictable when invalid or its pos was already displayed.
    wire evict0 = !valid0_q || (tag0_q < scan_pos_q);
    wire evict1 = !valid1_q || (tag1_q < scan_pos_q);
    // H-RL1 incremental `(pos % VAct) * Stride` recurrence (eliminates BOTH
    // the 32-bit `% VAct` divider AND the 32-bit `* Stride` multiplier at L120 -> <=9.5 FO4!)
    localparam logic [15:0] VActM1     = 16'(VAct - 1);
    localparam logic [31:0] Stride32   = 32'(Stride);
    localparam logic [31:0] LastLineOff= 32'(VAct - 1) * 32'(Stride);

    logic [31:0] scan_pos_p1_q;
    logic [15:0] scan_y_q, scan_p1_y_q, next_y_q, fetch_y_q;
    logic [31:0] scan_off_q, scan_p1_off_q, next_off_q;

    wire use_next_pos = (next_pos_q > min_pos_w);
    wire [15:0] min_y_w   = run_q ? scan_p1_y_q   : scan_y_q;
    wire [31:0] min_off_w = run_q ? scan_p1_off_q : scan_off_q;
    wire [15:0] want_y_w  = use_next_pos ? next_y_q   : min_y_w;
    wire [31:0] want_off_w= use_next_pos ? next_off_q : min_off_w;

    wire fetch_start = !fetch_q && !armed_q && (evict0 || evict1);

    assign run_o      = run_q;
    assign fb_rdata_o = rdata_q;
    assign ar_valid_o = fetch_q && !armed_q;
    assign ar_addr_o  = base_i + line_off_q;
    assign ar_len_o   = 8'(Beats - 1);
    assign ar_size_o  = 3'd3;
    assign ar_burst_o = 2'b01;
    assign r_ready_o  = fetch_q && armed_q;

    // H-PT1 Domain 1a: AXI fetch FSM + byte-sliced tag/offset registers
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_fetch_ctrl
      if (!rst_ni) begin
        valid0_q <= 1'b0; valid1_q <= 1'b0;
        fetch_q  <= 1'b0; armed_q  <= 1'b0;
        run_q    <= 1'b0; victim_q <= 1'b0;
        beat_q   <= '0;   fetch_y_q<= '0;
        next_y_q <= '0;
      end else begin
        if (fetch_start) begin
          fetch_q   <= 1'b1;
          fetch_y_q <= want_y_w;
          victim_q  <= (!valid0_q)       ? 1'b0 :
                       (!valid1_q)       ? 1'b1 :
                       (tag0_q < tag1_q) ? 1'b0 : 1'b1;
        end
        if (fetch_q && !armed_q && ar_ready_i) armed_q <= 1'b1;
        if (r_end) begin
          fetch_q  <= 1'b0;
          armed_q  <= 1'b0;
          beat_q   <= '0;
          if (victim_q) valid1_q <= 1'b1;
          else          valid0_q <= 1'b1;
          if ((fetch_tag_q[15:0] == 16'd0) && (fetch_tag_q[31:16] == 16'd0)) run_q <= 1'b1;
          next_y_q <= (fetch_y_q == VActM1) ? 16'd0 : (fetch_y_q + 16'd1);
        end else if (r_beat) begin
          beat_q <= beat_q + 8'd1;
        end
      end
    end

    wire [31:0] ftag_p1_w    = fetch_tag_q + 32'd1;
    wire [31:0] foff_step_w  = (fetch_y_q == VActM1) ? 32'd0 : (line_off_q + Stride32);
    for (genvar b = 0; b < 4; b++) begin : gen_lb_pos_b
      logic fs_b, re_b, t0_b, t1_b;
      assign fs_b = fetch_start;
      assign re_b = r_end;
      assign t0_b = r_end && !victim_q;
      assign t1_b = r_end &&  victim_q;
      always_ff @(posedge clk_i or negedge rst_ni) begin : p_ft_b
        if (!rst_ni)   begin fetch_tag_q[b*8 +: 8] <= '0; line_off_q[b*8 +: 8] <= '0; end
        else if (fs_b) begin fetch_tag_q[b*8 +: 8] <= want_pos_w[b*8 +: 8]; line_off_q[b*8 +: 8] <= want_off_w[b*8 +: 8]; end
      end
      always_ff @(posedge clk_i or negedge rst_ni) begin : p_nx_b
        if (!rst_ni)   begin next_pos_q[b*8 +: 8] <= '0; next_off_q[b*8 +: 8] <= '0; end
        else if (re_b) begin next_pos_q[b*8 +: 8] <= ftag_p1_w[b*8 +: 8]; next_off_q[b*8 +: 8] <= foff_step_w[b*8 +: 8]; end
      end
      always_ff @(posedge clk_i or negedge rst_ni) begin : p_tg_b
        if (!rst_ni) begin tag0_q[b*8 +: 8] <= '0; tag1_q[b*8 +: 8] <= '0; end
        else begin
          if (t0_b) tag0_q[b*8 +: 8] <= fetch_tag_q[b*8 +: 8];
          if (t1_b) tag1_q[b*8 +: 8] <= fetch_tag_q[b*8 +: 8];
        end
      end
    end

    // H-PT1 Domain 1b: Scan-line position + incremental `(scan_pos % VAct) * Stride`
    wire [31:0] sp1_off_nxt = (scan_p1_y_q == VActM1) ? 32'd0 : (scan_p1_off_q + Stride32);
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_scan_pos
      if (!rst_ni) begin
        prev_fby_q    <= '0;
        scan_pos_q    <= '0;
        scan_pos_p1_q <= 32'd1;
        scan_y_q      <= 16'd0;
        scan_p1_y_q   <= (VAct <= 1) ? 16'd0 : 16'd1;
        scan_off_q    <= 32'd0;
        scan_p1_off_q <= (VAct <= 1) ? 32'd0 : Stride32;
      end else begin
        prev_fby_q <= fb_y_i;
        if (new_scan_line) begin
          scan_pos_q    <= scan_pos_p1_q;
          scan_pos_p1_q <= scan_pos_p1_q + 32'd1;
          scan_y_q      <= scan_p1_y_q;
          scan_off_q    <= scan_p1_off_q;
          scan_p1_y_q   <= (scan_p1_y_q == VActM1) ? 16'd0 : (scan_p1_y_q + 16'd1);
          scan_p1_off_q <= sp1_off_nxt;
        end
      end
    end

    // H-PT1 Domain 2: pixel read-out mux (chunked 16b tag compare + mux <= 7.5 FO4)
    wire [31:0] cur_pos_w = new_scan_line ? scan_pos_p1_q : scan_pos_q;
    wire hit0 = valid0_q & (tag0_q[15:0] == cur_pos_w[15:0]) &
                           (tag0_q[31:16] == cur_pos_w[31:16]);
    wire hit1 = valid1_q & (tag1_q[15:0] == cur_pos_w[15:0]) &
                           (tag1_q[31:16] == cur_pos_w[31:16]);
    logic [15:0] lane0_rd, lane1_rd;
    always_comb begin
      unique case (fb_x_i[1:0])
        2'd0:    begin lane0_rd = b0_0[pixw]; lane1_rd = b1_0[pixw]; end
        2'd1:    begin lane0_rd = b0_1[pixw]; lane1_rd = b1_1[pixw]; end
        2'd2:    begin lane0_rd = b0_2[pixw]; lane1_rd = b1_2[pixw]; end
        default: begin lane0_rd = b0_3[pixw]; lane1_rd = b1_3[pixw]; end
      endcase
    end
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) rdata_q <= '0;
      else if (fb_re_i && (hit0 || hit1)) rdata_q <= hit0 ? lane0_rd : lane1_rd;
    end

    // H-PT1 Domain 3: 4-way split SRAM write banks (each bank <= 3 FO4!)
    wire w_b0 = r_beat && !victim_q;
    wire w_b1 = r_beat &&  victim_q;
    always_ff @(posedge clk_i) begin if (w_b0) b0_0[beat_q] <= r_data_i[15:0];  end
    always_ff @(posedge clk_i) begin if (w_b0) b0_1[beat_q] <= r_data_i[31:16]; end
    always_ff @(posedge clk_i) begin if (w_b0) b0_2[beat_q] <= r_data_i[47:32]; end
    always_ff @(posedge clk_i) begin if (w_b0) b0_3[beat_q] <= r_data_i[63:48]; end
    always_ff @(posedge clk_i) begin if (w_b1) b1_0[beat_q] <= r_data_i[15:0];  end
    always_ff @(posedge clk_i) begin if (w_b1) b1_1[beat_q] <= r_data_i[31:16]; end
    always_ff @(posedge clk_i) begin if (w_b1) b1_2[beat_q] <= r_data_i[47:32]; end
    always_ff @(posedge clk_i) begin if (w_b1) b1_3[beat_q] <= r_data_i[63:48]; end
  end
endmodule
