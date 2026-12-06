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
  logic [63:0] tx_bytes_q [0:NumPorts-1];
  logic [63:0] rx_bytes_q [0:NumPorts-1];
  logic [31:0] tx_used_events_q [0:NumPorts-1];
  logic [31:0] rx_used_events_q [0:NumPorts-1];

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

  assign in_window = (addr_i[15:12] == 4'hf);
  assign offset = addr_i[11:0];
  assign port_offset = {offset[11:8] - 4'h1, offset[7:0]};
  assign port_idx_full = {offset[11:8] - 4'h1, offset[7:5]};
  assign counter_range = (offset[11:8] != 4'h0) &&
                         ({25'h0, port_idx_full} < 32'(NumPorts));
  assign counter_port = PortIdxBits'(port_idx_full);
  assign counter_reg = offset[4:0];
  assign comp_off = offset[6:0] - 7'h30;
  assign comp_idx_full = comp_off[6:3];
  assign completion_port = PortIdxBits'(comp_idx_full);
  // Replace dynamic PortSpeedMbps[counter_port*32 +: 32] slice with an 8:1
  // constant-offset case mux to eliminate dynamic bit-multiply FO4 billing.
  always_comb begin
    unique case (port_idx_full[2:0])
      3'd0: counter_speed = PortSpeedMbps[31:0];
      3'd1: counter_speed = PortSpeedMbps[63:32];
      3'd2: counter_speed = PortSpeedMbps[95:64];
      3'd3: counter_speed = PortSpeedMbps[127:96];
      3'd4: counter_speed = PortSpeedMbps[159:128];
      3'd5: counter_speed = PortSpeedMbps[191:160];
      3'd6: counter_speed = PortSpeedMbps[223:192];
      default: counter_speed = PortSpeedMbps[255:224];
    endcase
  end
  assign completion_range = (offset[11:7] == 5'h0) &&
                            (offset[6:4] >= 3'h3) && (offset[6:4] < 3'h7) &&
                            ({28'h0, comp_idx_full} < 32'(NumPorts)) &&
                            (offset[1:0] == 2'b00);
  assign ctrl_write = req_i && we_i && in_window && (offset == 12'h028);
  assign counter_clear = ctrl_write && wstrb_i[0] && wdata_i[0];

  function automatic logic [31:0] capabilities();
    begin
      capabilities = 32'h0;
      capabilities[0] = 1'b1;                 // stock virtio-mmio/net
      capabilities[1] = 1'b1;                 // legacy aperture personality reserved
      capabilities[2] = (DataWidth == 64);    // aligned wide wire stream
      capabilities[3] = CacheInvalEn;         // device-write invalidation sideband
      capabilities[4] = (PhyMode == 3 || PhyMode == 4); // scrambled 64B/66B PCS
      capabilities[5] = (PhyMode == 4);       // SerDes-facing PMA16 gearbox
      capabilities[6] = 1'b1;                 // native wire statistics/control
      capabilities[7] = (DataWidth == 64);    // DMA-visible used-completion counters
    end
  endfunction

  always_comb begin
    rdata_o = 32'h0;
    error_o = 1'b0;

    if (req_i && (!in_window || (we_i && !(in_window && offset == 12'h028)))) begin
      error_o = 1'b1;
    end else if (req_i) begin
      if (offset < 12'(PortStatusBase)) begin
        unique case (offset[7:0])
          8'h00: rdata_o = NativeMagic;
          8'h04: rdata_o = {8'(PhyMode), 8'(DataWidth), 8'(NumPorts), 8'h01};
          8'h08: rdata_o = capabilities();
          8'h0c: rdata_o = 32'(link_up_i);
          8'h10: rdata_o = 32'(SpeedMbps);
          8'h14: rdata_o = {16'(Mtu), 16'(QueueDepth)};
          8'h18: rdata_o = DeviceFeatures[31:0];
          8'h1c: rdata_o = DeviceFeatures[63:32];
          8'h20: rdata_o = MacBase[31:0];
          8'h24: rdata_o = {16'h0200, 16'(MacBase[47:32])};
          default: begin
            if (completion_range) begin
              rdata_o = offset[2] ? rx_used_events_q[completion_port] :
                                    tx_used_events_q[completion_port];
            end else begin
              rdata_o = 32'h0;
            end
          end
        endcase
      end else if (counter_range) begin
        unique case (counter_reg)
          5'h00: rdata_o = tx_frames_q[counter_port];
          5'h04: rdata_o = rx_frames_q[counter_port];
          5'h08: rdata_o = tx_bytes_q[counter_port][31:0];
          5'h0c: rdata_o = tx_bytes_q[counter_port][63:32];
          5'h10: rdata_o = rx_bytes_q[counter_port][31:0];
          5'h14: rdata_o = rx_bytes_q[counter_port][63:32];
          5'h18: rdata_o = {25'h0, pma_rx_cc_underflow_i[counter_port],
                              pma_rx_block_overflow_i[counter_port], pma_rx_bit_overflow_i[counter_port], pma_tx_underflow_i[counter_port],
                              pma_tx_overflow_i[counter_port], pcs_hi_ber_i[counter_port],
                              link_up_i[counter_port]};
          5'h1c: rdata_o = (counter_speed == 32'd0) ? 32'(SpeedMbps) : counter_speed;
          default: rdata_o = 32'h0;
        endcase
      end else begin
        error_o = 1'b1;
      end
    end
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      for (int p = 0; p < NumPorts; p++) begin
        tx_frames_q[p] <= '0;
        rx_frames_q[p] <= '0;
        tx_bytes_q[p] <= '0;
        rx_bytes_q[p] <= '0;
        tx_used_events_q[p] <= '0;
        rx_used_events_q[p] <= '0;
      end
    end else if (counter_clear) begin
      for (int p = 0; p < NumPorts; p++) begin
        tx_frames_q[p] <= '0;
        rx_frames_q[p] <= '0;
        tx_bytes_q[p] <= '0;
        rx_bytes_q[p] <= '0;
        tx_used_events_q[p] <= '0;
        rx_used_events_q[p] <= '0;
      end
    end else begin
      for (int p = 0; p < NumPorts; p++) begin
        if (tx_beat_valid_i[p]) begin
          tx_bytes_q[p] <= tx_bytes_q[p] + 64'(tx_beat_bytes_i[p*4 +: 4]);
        end
        if (tx_frame_valid_i[p]) tx_frames_q[p] <= tx_frames_q[p] + 32'd1;
        if (rx_beat_valid_i[p]) begin
          rx_bytes_q[p] <= rx_bytes_q[p] + 64'(rx_beat_bytes_i[p*4 +: 4]);
        end
        if (rx_frame_valid_i[p]) rx_frames_q[p] <= rx_frames_q[p] + 32'd1;
        if (tx_used_event_i[p]) tx_used_events_q[p] <= tx_used_events_q[p] + 32'd1;
        if (rx_used_event_i[p]) rx_used_events_q[p] <= rx_used_events_q[p] + 32'd1;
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
