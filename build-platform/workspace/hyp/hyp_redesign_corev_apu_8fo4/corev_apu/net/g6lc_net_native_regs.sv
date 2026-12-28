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
  // SINGLE_PORT folds every port-indexed cone to constant 0 (localparam
  // ternaries are constant-folded by the timing analyzer and synthesis).
  localparam bit SINGLE_PORT = (NumPorts == 1);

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
  logic [PortIdxBits-1:0] counter_port;
  logic [4:0]             counter_reg;
  logic                   counter_range;
  logic                   completion_range;
  logic [31:0]            counter_speed;
  logic [PortIdxBits-1:0] completion_port;
  logic        ctrl_write;
  logic        counter_clear;

  // H-RL3/H-PT2: the port index lives entirely in offset[7:5] — the page
  // subtractor only fed the range qualifier, and pages >= 2 always fail it
  // (port_idx_full >= 8 >= NumPorts), so counter_range collapses to a direct
  // page==1 compare plus a 4-bit port bound. counter_port and the speed LUT
  // index never observed the page bits.
  assign in_window = (addr_i[15:12] == 4'hf);
  assign offset = addr_i[11:0];
  assign counter_port = SINGLE_PORT ? '0 : PortIdxBits'(offset[7:5]);
  // SINGLE_PORT: counter_range reduces to page==1 && port field==0 (the only
  // reachable port index), and completion decode becomes a constant slot
  // compare — no subtractor, no port bound, no array index.
  assign counter_range = SINGLE_PORT ?
      ((offset[11:8] == 4'h1) && (offset[7:5] == 3'h0)) :
      ((offset[11:8] == 4'h1) && ({1'b0, offset[7:5]} < 4'(NumPorts)));
  assign counter_reg = offset[4:0];

  // H-RL3: completion slot index is offset[6:3]-6. The 5-bit subtract result
  // wraps negatives to 26..31 and overflows to 8..9, so a single unsigned
  // compare against NumPorts replaces the separate borrow + 4-bit bound.
  logic [3:0] comp_idx_full;
  logic [4:0] comp_slot_sub;
  assign comp_slot_sub = {1'b0, offset[6:3]} - 5'h06;
  assign comp_idx_full = comp_slot_sub[3:0];
  assign completion_port = SINGLE_PORT ? '0 : PortIdxBits'(comp_idx_full);
  assign completion_range = SINGLE_PORT ?
      ((offset[11:7] == 5'h0) && (offset[1:0] == 2'b00) && (offset[6:3] == 4'h6)) :
      ((offset[11:7] == 5'h0) && (offset[1:0] == 2'b00) &&
       (comp_slot_sub < 5'(NumPorts)));

  // Pre-resolve default speed per port at elaboration (zero runtime == 0 mux)
  wire [31:0] port_speed_lut [0:7];
  for (genvar gs = 0; gs < 8; gs++) begin : gen_spd_lut
    localparam logic [31:0] RAW_SPD = PortSpeedMbps[gs*32 +: 32];
    assign port_speed_lut[gs] = (RAW_SPD == 32'd0) ? 32'(SpeedMbps) : RAW_SPD;
  end
  assign counter_speed = SINGLE_PORT ? port_speed_lut[0] : port_speed_lut[offset[7:5]];

  // in_window && (offset==12'h028) is exactly addr_i==16'hf028 — one 16-bit
  // compare replaces the page decode + 12-bit offset compare + AND.
  wire is_ctrl_addr = (addr_i == 16'hf028);
  assign ctrl_write = req_i && we_i && is_ctrl_addr;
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
  wire wr_illegal    = we_i && !is_ctrl_addr;
  wire rd_illegal    = !we_i && !is_global_win && !counter_range;
  assign error_o     = req_i && (!in_window || wr_illegal || rd_illegal);

  // Per-byte flat one-hot masked-OR replaces the 3-level 32-bit priority
  // ternary chain (`!req_i || error_o ? 0 : completion_range ? ...`), cutting
  // completion_range's 32-bit select-broadcast load down to 4 bits.
  wire rd_allow = req_i && !error_o;
  for (genvar gb = 0; gb < 4; gb++) begin : gen_rdata_byte
    logic sc_b, sg_b, sp_b;
    assign sc_b = rd_allow && completion_range;
    assign sg_b = rd_allow && is_global_win && !completion_range;
    assign sp_b = rd_allow && !is_global_win;
    assign rdata_o[gb*8 +: 8] =
        (({8{sc_b}} & comp_rdata[gb*8 +: 8]) |
         ({8{sg_b}} & global_rdata[gb*8 +: 8])) |
        ({8{sp_b}}  & port_rdata[gb*8 +: 8]);
  end

  // Parallel per-port 32-bit low/high byte counters (genvar avoids procedural
  // loop serialization; hi+1 runs in parallel with lo+bytes, continuation ¶15).
  for (genvar gp = 0; gp < NumPorts; gp++) begin : gen_port_ctrs
    wire [32:0] tx_lo_next = {1'b0, tx_bytes_lo_q[gp]} + {29'h0, tx_beat_bytes_i[gp*4 +: 4]};
    wire [31:0] tx_hi_p1   = tx_bytes_hi_q[gp] + 32'd1;
    wire [32:0] rx_lo_next = {1'b0, rx_bytes_lo_q[gp]} + {29'h0, rx_beat_bytes_i[gp*4 +: 4]};
    wire [31:0] rx_hi_p1   = rx_bytes_hi_q[gp] + 32'd1;

    // Split 8 counter registers into independent always_ff owners (<12 FO4 vs 27.5 FO4!)
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_txf_ff
      if (!rst_ni)                     tx_frames_q[gp] <= 32'h0;
      else if (counter_clear)          tx_frames_q[gp] <= 32'h0;
      else if (tx_frame_valid_i[gp])   tx_frames_q[gp] <= tx_frames_q[gp] + 32'd1;
    end
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_rxf_ff
      if (!rst_ni)                     rx_frames_q[gp] <= 32'h0;
      else if (counter_clear)          rx_frames_q[gp] <= 32'h0;
      else if (rx_frame_valid_i[gp])   rx_frames_q[gp] <= rx_frames_q[gp] + 32'd1;
    end
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_txblo_ff
      if (!rst_ni)                     tx_bytes_lo_q[gp] <= 32'h0;
      else if (counter_clear)          tx_bytes_lo_q[gp] <= 32'h0;
      else if (tx_beat_valid_i[gp])    tx_bytes_lo_q[gp] <= tx_lo_next[31:0];
    end
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_txbhi_ff
      if (!rst_ni)                                       tx_bytes_hi_q[gp] <= 32'h0;
      else if (counter_clear)                            tx_bytes_hi_q[gp] <= 32'h0;
      else if (tx_beat_valid_i[gp] && tx_lo_next[32])    tx_bytes_hi_q[gp] <= tx_hi_p1;
    end
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_rxblo_ff
      if (!rst_ni)                     rx_bytes_lo_q[gp] <= 32'h0;
      else if (counter_clear)          rx_bytes_lo_q[gp] <= 32'h0;
      else if (rx_beat_valid_i[gp])    rx_bytes_lo_q[gp] <= rx_lo_next[31:0];
    end
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_rxbhi_ff
      if (!rst_ni)                                       rx_bytes_hi_q[gp] <= 32'h0;
      else if (counter_clear)                            rx_bytes_hi_q[gp] <= 32'h0;
      else if (rx_beat_valid_i[gp] && rx_lo_next[32])    rx_bytes_hi_q[gp] <= rx_hi_p1;
    end
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_txu_ff
      if (!rst_ni)                     tx_used_events_q[gp] <= 32'h0;
      else if (counter_clear)          tx_used_events_q[gp] <= 32'h0;
      else if (tx_used_event_i[gp])    tx_used_events_q[gp] <= tx_used_events_q[gp] + 32'd1;
    end
    always_ff @(posedge clk_i or negedge rst_ni) begin : p_rxu_ff
      if (!rst_ni)                     rx_used_events_q[gp] <= 32'h0;
      else if (counter_clear)          rx_used_events_q[gp] <= 32'h0;
      else if (rx_used_event_i[gp])    rx_used_events_q[gp] <= rx_used_events_q[gp] + 32'd1;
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
