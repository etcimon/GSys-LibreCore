// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// Native G6LC network capability, status and diagnostic register window.
// The window occupies aperture offsets 0xf000..0xffff. Stock virtio operation
// never depends on these registers; they expose geometry, negotiated feature
// capability, link state and non-invasive wire counters for system software,
// factory test and board bring-up.

module g6lc_net_native_regs #(
  parameter integer NumPorts = 1,
  parameter integer DataWidth = 64,
  parameter integer PhyMode = 0,
  parameter integer QueueDepth = 256,
  parameter integer SpeedMbps = 1000,
  // Packed per-port Mbit/s table; entry zero inherits scalar SpeedMbps.
  parameter [255:0] PortSpeedMbps = 256'h0,
  parameter integer Mtu = 1500,
  parameter bit CacheInvalEn = 1'b1,
  parameter [47:0] MacBase = 48'h02_00_00_00_00_01,
  parameter [63:0] DeviceFeatures = 64'h8000_0101_0001_002b
) (
  input  logic        clk_i,
  input  logic        rst_ni,
  input  logic        testmode_i,

  input  logic        req_i,
  input  logic        we_i,
  input  logic [15:0] addr_i,
  input  logic [31:0] wdata_i,
  input  logic [3:0]  wstrb_i,
  output logic [31:0] rdata_o,
  output logic        error_o,

  input  logic [NumPorts-1:0] link_up_i,
  input  logic [NumPorts-1:0] pcs_hi_ber_i,
  input  logic [NumPorts-1:0] pma_tx_overflow_i,
  input  logic [NumPorts-1:0] pma_tx_underflow_i,
  input  logic [NumPorts-1:0] pma_rx_bit_overflow_i,
  input  logic [NumPorts-1:0] pma_rx_block_overflow_i,
  input  logic [NumPorts-1:0] pma_rx_cc_underflow_i,

  // Wire-beat accounting in the controller clock domain. Beat byte counts
  // are valid on every beat event; frame events mark the corresponding EOF.
  input  logic [NumPorts-1:0]   tx_beat_valid_i,
  input  logic [NumPorts*4-1:0] tx_beat_bytes_i,
  input  logic [NumPorts-1:0]   tx_frame_valid_i,
  input  logic [NumPorts-1:0]   rx_beat_valid_i,
  input  logic [NumPorts*4-1:0] rx_beat_bytes_i,
  input  logic [NumPorts-1:0]   rx_frame_valid_i,

  input  logic [NumPorts-1:0]   tx_used_event_i,
  input  logic [NumPorts-1:0]   rx_used_event_i
);

  localparam logic [15:0] NativeBase = 16'hf000;
  localparam logic [31:0] NativeMagic = 32'h4736_4e54; // "G6NT"
  localparam logic [11:0] PortStatusBase = 12'h100;
  localparam logic [11:0] PortStatusStride = 12'h20;
  localparam integer PortIdxBits = (NumPorts > 1) ? $clog2(NumPorts) : 1;

  logic [31:0] tx_frames_q [0:NumPorts-1];
  logic [31:0] rx_frames_q [0:NumPorts-1];
  logic [31:0] tx_bytes_lo_q [0:NumPorts-1], tx_bytes_hi_q [0:NumPorts-1];
  logic [31:0] rx_bytes_lo_q [0:NumPorts-1], rx_bytes_hi_q [0:NumPorts-1];
  logic [31:0] tx_used_events_q [0:NumPorts-1];
  logic [31:0] rx_used_events_q [0:NumPorts-1];

  localparam logic [31:0] CAPABILITIES = {
    24'h0,
    (DataWidth == 64),
    1'b1,
    (PhyMode == 4),
    (PhyMode == 3 || PhyMode == 4),
    CacheInvalEn,
    (DataWidth == 64),
    1'b1,
    1'b1
  };

  logic        in_window;
  logic [11:0] offset;
  logic [11:0] port_offset;
  logic [PortIdxBits-1:0] counter_port;
  logic [4:0]             counter_reg;
  logic                   counter_range;
  logic                   completion_range;
  logic [31:0]            counter_speed;
  logic [PortIdxBits-1:0] completion_port;
  logic        ctrl_write;
  logic        counter_clear;

  // NativeBase=0xf000, PortStatusBase=0x100 (stride 0x20): bit-slice decode
  // eliminates 16-bit and 12-bit subtractors on the MMIO read path.
  logic [6:0]  port_idx_full;
  logic [3:0]  comp_idx_full;
  logic [6:0]  comp_off;

  // H-PT1/H-PT3/H-RL3: split into 3 parallel read sub-muxes (global, completion,
  // per-port counters) + subtractor-free completion LUT + fast-path port index.
  assign in_window = (addr_i[15:12] == 4'hf);
  assign offset = addr_i[11:0];
  assign port_offset = {offset[11:8] - 4'h1, offset[7:0]};
  assign port_idx_full = (offset[11:8] == 4'h1) ? {4'h0, offset[7:5]} :
                                                  {offset[11:8] - 4'h1, offset[7:5]};
  assign counter_range = (offset[11:8] != 4'h0) &&
                         (port_idx_full < 7'(NumPorts));
  assign counter_port = PortIdxBits'(port_idx_full);
  assign counter_reg = offset[4:0];

  // Subtractor-free completion slot decode for 0x030..0x06f (slots 0..7)
  logic comp_in_span;
  always_comb begin : p_comp_dec
    comp_in_span  = 1'b0;
    comp_idx_full = 4'd0;
    unique case (offset[6:3])
      4'h6: begin comp_in_span = 1'b1; comp_idx_full = 4'd0; end
      4'h7: begin comp_in_span = 1'b1; comp_idx_full = 4'd1; end
      4'h8: begin comp_in_span = 1'b1; comp_idx_full = 4'd2; end
      4'h9: begin comp_in_span = 1'b1; comp_idx_full = 4'd3; end
      4'ha: begin comp_in_span = 1'b1; comp_idx_full = 4'd4; end
      4'hb: begin comp_in_span = 1'b1; comp_idx_full = 4'd5; end
      4'hc: begin comp_in_span = 1'b1; comp_idx_full = 4'd6; end
      4'hd: begin comp_in_span = 1'b1; comp_idx_full = 4'd7; end
      default: ;
    endcase
  end
  assign comp_off = {comp_idx_full, offset[2:0]};
  assign completion_port = PortIdxBits'(comp_idx_full);
  assign completion_range = (offset[11:7] == 5'h0) && comp_in_span &&
                            (comp_idx_full < 4'(NumPorts)) &&
                            (offset[1:0] == 2'b00);

  // Pre-resolve default speed per port at elaboration (zero runtime == 0 mux)
  wire [31:0] port_speed_lut [0:7];
  for (genvar gs = 0; gs < 8; gs++) begin : gen_spd_lut
    localparam logic [31:0] RAW_SPD = PortSpeedMbps[gs*32 +: 32];
    assign port_speed_lut[gs] = (RAW_SPD == 32'd0) ? 32'(SpeedMbps) : RAW_SPD;
  end
  assign counter_speed = port_speed_lut[port_idx_full[2:0]];

  assign ctrl_write = req_i && we_i && in_window && (offset == 12'h028);
  assign counter_clear = ctrl_write && wstrb_i[0] && wdata_i[0];

  // Sub-mux 1: global config registers (0x000..0x024)
  logic [31:0] global_rdata;
  always_comb begin : p_global_rd
    unique case (offset[7:0])
      8'h00: global_rdata = NativeMagic;
      8'h04: global_rdata = {8'(PhyMode), 8'(DataWidth), 8'(NumPorts), 8'h01};
      8'h08: global_rdata = CAPABILITIES;
      8'h0c: global_rdata = 32'(link_up_i);
      8'h10: global_rdata = 32'(SpeedMbps);
      8'h14: global_rdata = {16'(Mtu), 16'(QueueDepth)};
      8'h18: global_rdata = DeviceFeatures[31:0];
      8'h1c: global_rdata = DeviceFeatures[63:32];
      8'h20: global_rdata = MacBase[31:0];
      8'h24: global_rdata = {16'h0200, 16'(MacBase[47:32])};
      default: global_rdata = 32'h0;
    endcase
  end

  // Sub-mux 2: completion counters (0x030..0x06f)
  wire [31:0] comp_rdata = offset[2] ? rx_used_events_q[completion_port] :
                                       tx_used_events_q[completion_port];

  // Sub-mux 3: per-port wire counters & status (0x100+)
  logic [31:0] port_rdata;
  always_comb begin : p_port_rd
    unique case (counter_reg)
      5'h00: port_rdata = tx_frames_q[counter_port];
      5'h04: port_rdata = rx_frames_q[counter_port];
      5'h08: port_rdata = tx_bytes_lo_q[counter_port];
      5'h0c: port_rdata = tx_bytes_hi_q[counter_port];
      5'h10: port_rdata = rx_bytes_lo_q[counter_port];
      5'h14: port_rdata = rx_bytes_hi_q[counter_port];
      5'h18: port_rdata = {25'h0, pma_rx_cc_underflow_i[counter_port],
                           pma_rx_block_overflow_i[counter_port], pma_rx_bit_overflow_i[counter_port],
                           pma_tx_underflow_i[counter_port], pma_tx_overflow_i[counter_port],
                           pcs_hi_ber_i[counter_port], link_up_i[counter_port]};
      5'h1c: port_rdata = counter_speed;
      default: port_rdata = 32'h0;
    endcase
  end

  wire is_global_win = (offset[11:8] == 4'h0);
  wire wr_illegal    = we_i && !(in_window && (offset == 12'h028));
  wire rd_illegal    = !we_i && !is_global_win && !counter_range;
  assign error_o = req_i && (!in_window || wr_illegal || rd_illegal);
  assign rdata_o = (!req_i || error_o) ? 32'h0 :
                   is_global_win       ? (completion_range ? comp_rdata : global_rdata) :
                   port_rdata;

  // Parallel per-port 32-bit low/high byte counters (genvar avoids procedural
  // loop serialization; hi+1 runs in parallel with lo+bytes, continuation ¶15).
  for (genvar gp = 0; gp < NumPorts; gp++) begin : gen_port_ctrs
    wire [32:0] tx_lo_next = {1'b0, tx_bytes_lo_q[gp]} + {29'h0, tx_beat_bytes_i[gp*4 +: 4]};
    wire [31:0] tx_hi_p1   = tx_bytes_hi_q[gp] + 32'd1;
    wire [32:0] rx_lo_next = {1'b0, rx_bytes_lo_q[gp]} + {29'h0, rx_beat_bytes_i[gp*4 +: 4]};
    wire [31:0] rx_hi_p1   = rx_bytes_hi_q[gp] + 32'd1;

    always_ff @(posedge clk_i or negedge rst_ni) begin : p_port_ctr
      if (!rst_ni) begin
        tx_frames_q[gp]      <= 32'h0;
        rx_frames_q[gp]      <= 32'h0;
        tx_bytes_lo_q[gp]    <= 32'h0;
        tx_bytes_hi_q[gp]    <= 32'h0;
        rx_bytes_lo_q[gp]    <= 32'h0;
        rx_bytes_hi_q[gp]    <= 32'h0;
        tx_used_events_q[gp] <= 32'h0;
        rx_used_events_q[gp] <= 32'h0;
      end else if (counter_clear) begin
        tx_frames_q[gp]      <= 32'h0;
        rx_frames_q[gp]      <= 32'h0;
        tx_bytes_lo_q[gp]    <= 32'h0;
        tx_bytes_hi_q[gp]    <= 32'h0;
        rx_bytes_lo_q[gp]    <= 32'h0;
        rx_bytes_hi_q[gp]    <= 32'h0;
        tx_used_events_q[gp] <= 32'h0;
        rx_used_events_q[gp] <= 32'h0;
      end else begin
        if (tx_beat_valid_i[gp]) begin
          tx_bytes_lo_q[gp] <= tx_lo_next[31:0];
          if (tx_lo_next[32]) tx_bytes_hi_q[gp] <= tx_hi_p1;
        end
        if (tx_frame_valid_i[gp]) tx_frames_q[gp] <= tx_frames_q[gp] + 32'd1;
        if (rx_beat_valid_i[gp]) begin
          rx_bytes_lo_q[gp] <= rx_lo_next[31:0];
          if (rx_lo_next[32]) rx_bytes_hi_q[gp] <= rx_hi_p1;
        end
        if (rx_frame_valid_i[gp]) rx_frames_q[gp] <= rx_frames_q[gp] + 32'd1;
        if (tx_used_event_i[gp])  tx_used_events_q[gp] <= tx_used_events_q[gp] + 32'd1;
        if (rx_used_event_i[gp])  rx_used_events_q[gp] <= rx_used_events_q[gp] + 32'd1;
      end
    end
  end

  logic unused;
  assign unused = |{testmode_i, wdata_i, wstrb_i, offset[11:8]};

  initial begin
    if (NumPorts < 1 || NumPorts > 8 || (DataWidth != 8 && DataWidth != 64)) begin
      $fatal(1, "g6lc_net_native_regs: invalid geometry");
    end
  end

endmodule
