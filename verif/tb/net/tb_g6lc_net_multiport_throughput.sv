// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: MIT
// Integrated multi-port / multi-speed / pipelined-write-ordering & burst
// throughput bench for the 64-bit G6LC virtio-net controller:
//   1) Verifies 8-port virtio-mmio decode (slots 0..7) and native-regs bounds.
//   2) Exercises 4 concurrent ports (1G / 2.5G / 5G / 10G) through
//      virtio_switch64 -> port_mem_arb -> dma64 -> pipelined-latency memory
//      with per-port loopback64.
//   3) Strictly verifies IRQ-after-used->idx write completion ordering (no
//      early used_event_o while writes are still in flight!).
//   4) Measures contiguous burst ratio and aggregate throughput across all 4
//      simultaneous ports.
`timescale 1ns/1ps

module tb_g6lc_net_multiport_throughput;
  localparam int NP = 4;
  localparam [255:0] SPEEDS_4P = {128'h0, 32'd10000, 32'd5000, 32'd2500, 32'd1000};
  localparam [255:0] SPEEDS_8P = {32'd10000, 32'd5000, 32'd2500, 32'd1000,
                                  32'd10000, 32'd5000, 32'd2500, 32'd1000};

  logic clk = 1'b0;
  logic rst_n = 1'b0;
  always #5 clk = ~clk;

  // --- Sub-test A: 8-port switch decode + native-regs range guard ---
  logic req8 = 1'b0, we8 = 1'b0, rv8, err8;
  logic [15:0] addr8 = 16'h0;
  logic [31:0] wd8 = 32'h0, rd8;
  logic [7:0] irq8, mv8, mw8, txv8, txs8, txe8, rxr8;
  logic [511:0] ma8, mwd8, txd8;
  logic [23:0] ml8;
  logic [63:0] mws8;
  logic [31:0] txln8;
  g6lc_net_virtio_switch64 #(
    .NumPorts(8), .QueueDepth(8), .MacBase(48'h02_00_00_00_00_10),
    .SpeedMbps(1000), .PortSpeedMbps(SPEEDS_8P)
  ) dut_sw8 (
    .clk_i(clk), .rst_ni(rst_n), .testmode_i(1'b0), .link_up_i(8'hff),
    .req_i(req8), .we_i(we8), .addr_i(addr8), .wdata_i(wd8), .wstrb_i(4'hf),
    .rdata_o(rd8), .rvalid_o(rv8), .error_o(err8), .irq_o(irq8),
    .rx_used_event_o(), .tx_used_event_o(),
    .mem_req_valid_o(mv8), .mem_req_ready_i(8'h0), .mem_req_write_o(mw8),
    .mem_addr_o(ma8), .mem_len_o(ml8), .mem_wdata_o(mwd8), .mem_wstrb_o(mws8),
    .mem_rsp_valid_i(8'h0), .mem_rdata_i(512'h0),
    .eth_tx_valid_o(txv8), .eth_tx_ready_i(8'hff), .eth_tx_data_o(txd8),
    .eth_tx_len_o(txln8), .eth_tx_sof_o(txs8), .eth_tx_eof_o(txe8),
    .eth_rx_valid_i(8'h0), .eth_rx_ready_o(rxr8), .eth_rx_data_i(512'h0),
    .eth_rx_len_i(32'h0), .eth_rx_sof_i(8'h0), .eth_rx_eof_i(8'h0)
  );

  logic nr_req = 1'b0, nr_err;
  logic [15:0] nr_addr = 16'h0;
  logic [31:0] nr_rd;
  g6lc_net_native_regs #(
    .NumPorts(4), .DataWidth(64), .PhyMode(4), .QueueDepth(256),
    .SpeedMbps(1000), .PortSpeedMbps(SPEEDS_4P)
  ) dut_nr4 (
    .clk_i(clk), .rst_ni(rst_n), .testmode_i(1'b0),
    .req_i(nr_req), .we_i(1'b0), .addr_i(nr_addr), .wdata_i(32'h0), .wstrb_i(4'h0),
    .rdata_o(nr_rd), .error_o(nr_err),
    .link_up_i(4'hf), .pcs_hi_ber_i(4'h0), .pma_tx_overflow_i(4'h0),
    .pma_tx_underflow_i(4'h0), .pma_rx_bit_overflow_i(4'h0),
    .pma_rx_block_overflow_i(4'h0), .pma_rx_cc_underflow_i(4'h0),
    .tx_beat_valid_i(4'h0), .tx_beat_bytes_i(16'h0), .tx_frame_valid_i(4'h0),
    .rx_beat_valid_i(4'h0), .rx_beat_bytes_i(16'h0), .rx_frame_valid_i(4'h0),
    .tx_used_event_i(4'h0), .rx_used_event_i(4'h0)
  );

  // --- Sub-test B: 4-port concurrent loopback through port_mem_arb -> dma64 ---
  logic req4 = 1'b0, we4 = 1'b0, rv4, err4;
  logic [15:0] addr4 = 16'h0;
  logic [31:0] wd4 = 32'h0, rd4;
  logic [NP-1:0] irq4, rx_ue4, tx_ue4;
  logic [NP-1:0] p_mrv, p_mrr, p_mrw, p_msrv;
  logic [NP*64-1:0] p_ma, p_mwd, p_mrd;
  logic [NP*3-1:0]  p_ml;
  logic [NP*8-1:0]  p_mws;
  logic [NP-1:0] txv, txr, txs, txe, rxv, rxr, rxs, rxe;
  logic [NP*64-1:0] txd, rxd;
  logic [NP*4-1:0]  txlen, rxlen;

  g6lc_net_virtio_switch64 #(
    .NumPorts(NP), .QueueDepth(16), .MacBase(48'h02_00_00_00_00_01),
    .SpeedMbps(1000), .PortSpeedMbps(SPEEDS_4P)
  ) dut_sw4 (
    .clk_i(clk), .rst_ni(rst_n), .testmode_i(1'b0), .link_up_i({NP{1'b1}}),
    .req_i(req4), .we_i(we4), .addr_i(addr4), .wdata_i(wd4), .wstrb_i(4'hf),
    .rdata_o(rd4), .rvalid_o(rv4), .error_o(err4), .irq_o(irq4),
    .rx_used_event_o(rx_ue4), .tx_used_event_o(tx_ue4),
    .mem_req_valid_o(p_mrv), .mem_req_ready_i(p_mrr), .mem_req_write_o(p_mrw),
    .mem_addr_o(p_ma), .mem_len_o(p_ml), .mem_wdata_o(p_mwd), .mem_wstrb_o(p_mws),
    .mem_rsp_valid_i(p_msrv), .mem_rdata_i(p_mrd),
    .eth_tx_valid_o(txv), .eth_tx_ready_i(txr), .eth_tx_data_o(txd),
    .eth_tx_len_o(txlen), .eth_tx_sof_o(txs), .eth_tx_eof_o(txe),
    .eth_rx_valid_i(rxv), .eth_rx_ready_o(rxr), .eth_rx_data_i(rxd),
    .eth_rx_len_i(rxlen), .eth_rx_sof_i(rxs), .eth_rx_eof_i(rxe)
  );

  for (genvar p = 0; p < NP; p++) begin : gen_lb
    g6lc_net_loopback64 #(.DepthBeats(256)) i_lb (
      .clk_i(clk), .rst_ni(rst_n),
      .tx_valid_i(txv[p]), .tx_ready_o(txr[p]),
      .tx_data_i(txd[p*64 +: 64]), .tx_len_i(txlen[p*4 +: 4]),
      .tx_sof_i(txs[p]), .tx_eof_i(txe[p]),
      .rx_valid_o(rxv[p]), .rx_ready_i(rxr[p]),
      .rx_data_o(rxd[p*64 +: 64]), .rx_len_o(rxlen[p*4 +: 4]),
      .rx_sof_o(rxs[p]), .rx_eof_o(rxe[p])
    );
  end

  logic arb_mrv, arb_mrr, arb_mrw, arb_msrv;
  logic [63:0] arb_ma, arb_mwd, arb_mrd;
  logic [2:0]  arb_ml;
  logic [7:0]  arb_mws;

  g6lc_net_port_mem_arb #(.NumPorts(NP), .ReadDepth(8), .BurstHold(4)) i_arb (
    .clk_i(clk), .rst_ni(rst_n),
    .req_valid_i(p_mrv), .req_ready_o(p_mrr), .req_write_i(p_mrw),
    .addr_i(p_ma), .len_i(p_ml), .wdata_i(p_mwd), .wstrb_i(p_mws),
    .rsp_valid_o(p_msrv), .rsp_data_o(p_mrd),
    .mem_req_valid_o(arb_mrv), .mem_req_ready_i(arb_mrr), .mem_req_write_o(arb_mrw),
    .mem_addr_o(arb_ma), .mem_len_o(arb_ml), .mem_wdata_o(arb_mwd), .mem_wstrb_o(arb_mws),
    .mem_rsp_valid_i(arb_msrv), .mem_rdata_i(arb_mrd)
  );

  logic dma_req, dma_gnt, dma_we, dma_rvalid;
  logic [63:0] dma_addr, dma_wdata, dma_rdata;
  logic [7:0]  dma_be;

  g6lc_net_dma64 #(.ReadDepth(8)) i_dma64 (
    .clk_i(clk), .rst_ni(rst_n),
    .mem_req_valid_i(arb_mrv), .mem_req_ready_o(arb_mrr),
    .mem_req_write_i(arb_mrw), .mem_addr_i(arb_ma), .mem_len_i(arb_ml),
    .mem_wdata_i(arb_mwd), .mem_wstrb_i(arb_mws),
    .mem_rsp_valid_o(arb_msrv), .mem_rdata_o(arb_mrd),
    .dma_req_o(dma_req), .dma_gnt_i(dma_gnt), .dma_we_o(dma_we),
    .dma_addr_o(dma_addr), .dma_wdata_o(dma_wdata), .dma_be_o(dma_be),
    .dma_rvalid_i(dma_rvalid), .dma_rdata_i(dma_rdata), .dma_err_i(1'b0)
  );

  // Pipelined 4-cycle latency memory model enforcing the same R/W barrier as
  // g6lc_net_dma_axi so both writes and reads pipeline up to 4 deep and write
  // data only becomes visible in memory when the 4-cycle pipeline commits!
  // This catches any early-IRQ bug where used_event_o fires before S_PUB_IDX
  // reaches memory!
  localparam int PORT_STRIDE = 49152; // 48 KiB per port, starting at 0x10000
  localparam int MEM_BYTES = 262144;  // 256 KiB total (covers 0x10000..0x3ffff)
  logic [7:0] mem [0:MEM_BYTES-1];

  logic [3:0] rd_v = 4'h0;
  logic [63:0] rd_d [0:3];
  logic [3:0] wr_v = 4'h0;
  logic [63:0] wr_a [0:3];
  logic [63:0] wr_d [0:3];
  logic [7:0]  wr_b [0:3];

  wire rd_busy = |rd_v;
  wire wr_busy = |wr_v;
  assign dma_gnt = dma_we ? !rd_busy : !wr_busy;
  wire dma_rd_fire = dma_req && dma_gnt && !dma_we;
  wire dma_wr_fire = dma_req && dma_gnt && dma_we;

  int total_dma_beats = 0;
  int contig_dma_beats = 0;
  int rw_switches = 0;
  logic last_dma_we = 1'b0;
  logic [63:0] last_dma_addr = 64'h0;
  logic last_dma_valid = 1'b0;

  int errors = 0;
  int rx_done_cnt [0:NP-1];
  int tx_done_cnt [0:NP-1];

  function automatic logic [15:0] rd16(input int a);
    return {mem[a+1], mem[a]};
  endfunction
  function automatic logic [31:0] rd32(input int a);
    return {mem[a+3], mem[a+2], mem[a+1], mem[a]};
  endfunction

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      rd_v <= 4'h0;
      wr_v <= 4'h0;
      dma_rvalid <= 1'b0;
      dma_rdata <= 64'h0;
      last_dma_valid <= 1'b0;
    end else begin
      if (dma_rd_fire || dma_wr_fire) begin
        total_dma_beats <= total_dma_beats + 1;
        if (last_dma_valid) begin
          if (dma_we == last_dma_we && dma_addr == (last_dma_addr + 64'd8))
            contig_dma_beats <= contig_dma_beats + 1;
          if (dma_we != last_dma_we)
            rw_switches <= rw_switches + 1;
        end
        last_dma_valid <= 1'b1;
        last_dma_we <= dma_we;
        last_dma_addr <= dma_addr;
      end

      // Commit write at stage 3 (4 cycles after acceptance!)
      if (wr_v[3]) begin
        for (int b = 0; b < 8; b++) begin
          if (wr_b[3][b]) mem[wr_a[3][17:0] + b] <= wr_d[3][b*8 +: 8];
        end
      end

      dma_rvalid <= rd_v[3] || wr_v[3];
      dma_rdata <= wr_v[3] ? 64'h0 : rd_d[3];

      rd_v <= {rd_v[2:0], dma_rd_fire};
      rd_d[3] <= rd_d[2]; rd_d[2] <= rd_d[1]; rd_d[1] <= rd_d[0];
      for (int b = 0; b < 8; b++) rd_d[0][b*8 +: 8] <= mem[dma_addr[17:0] + b];

      wr_v <= {wr_v[2:0], dma_wr_fire};
      wr_a[3] <= wr_a[2]; wr_a[2] <= wr_a[1]; wr_a[1] <= wr_a[0]; wr_a[0] <= dma_addr;
      wr_d[3] <= wr_d[2]; wr_d[2] <= wr_d[1]; wr_d[1] <= wr_d[0]; wr_d[0] <= dma_wdata;
      wr_b[3] <= wr_b[2]; wr_b[2] <= wr_b[1]; wr_b[1] <= wr_b[0]; wr_b[0] <= dma_be;
    end
  end

  // Strict ordering monitor: whenever rx_used_event_o or tx_used_event_o fires,
  // the corresponding used->idx in memory MUST already equal the new count!
  always @(posedge clk) begin
    if (rst_n) begin
      for (int p = 0; p < NP; p++) begin
        if (rx_ue4[p]) begin
          int base;
          logic [15:0] uidx;
          base = 'h10000 + p * PORT_STRIDE;
          rx_done_cnt[p] = rx_done_cnt[p] + 1;
          uidx = rd16(base + 'h2002);
          if (uidx !== rx_done_cnt[p][15:0]) begin
            $display("FAIL early RX IRQ ordering port=%0d mem_used_idx=%0d expect=%0d", p, uidx, rx_done_cnt[p]);
            errors = errors + 1;
          end
        end
        if (tx_ue4[p]) begin
          int base;
          logic [15:0] uidx;
          base = 'h10000 + p * PORT_STRIDE;
          tx_done_cnt[p] = tx_done_cnt[p] + 1;
          uidx = rd16(base + 'h5002);
          if (uidx !== tx_done_cnt[p][15:0]) begin
            $display("FAIL early TX IRQ ordering port=%0d mem_used_idx=%0d expect=%0d", p, uidx, tx_done_cnt[p]);
            errors = errors + 1;
          end
        end
      end
    end
  end

  task automatic put16(input int a, input logic [15:0] v);
    begin mem[a] = v[7:0]; mem[a+1] = v[15:8]; end
  endtask
  task automatic put32(input int a, input logic [31:0] v);
    begin for (int b = 0; b < 4; b++) mem[a+b] = v[b*8 +: 8]; end
  endtask
  task automatic put64(input int a, input logic [63:0] v);
    begin for (int b = 0; b < 8; b++) mem[a+b] = v[b*8 +: 8]; end
  endtask

  task automatic mmio4_wr(input int port, input logic [15:0] off, input logic [31:0] v);
    begin
      @(negedge clk);
      addr4 = 16'h8000 + (port * 16'h200) + off;
      wd4 = v; we4 = 1'b1; req4 = 1'b1;
      @(posedge clk); #1;
      if (err4) begin $display("FAIL mmio4_wr err port=%0d off=%h", port, off); errors++; end
      @(negedge clk); req4 = 1'b0; we4 = 1'b0;
    end
  endtask

  task automatic mmio4_rd(input int port, input logic [15:0] off, output logic [31:0] v);
    begin
      @(negedge clk);
      addr4 = 16'h8000 + (port * 16'h200) + off;
      we4 = 1'b0; req4 = 1'b1; #1;
      v = rd4;
      if (err4) begin $display("FAIL mmio4_rd err port=%0d off=%h", port, off); errors++; end
      @(negedge clk); req4 = 1'b0;
    end
  endtask

  task automatic init_port(input int port, input int n_pkts, input int pkt_len);
    int base, q, k, i;
    int tx_buf, rx_buf;
    begin
      base = 'h10000 + port * PORT_STRIDE;
      // Memory layout per port (48 KiB):
      //   RXQ: desc=0x0000, avail=0x1000, used=0x2000
      //   TXQ: desc=0x3000, avail=0x4000, used=0x5000
      //   TX bufs: 0x6000 + k*0x800  (12B virtio hdr + pkt_len payload)
      //   RX bufs: 0x8000 + k*0x800
      put16(base + 'h1000, 16'h0);
      put16(base + 'h1002, n_pkts[15:0]);
      put16(base + 'h2000, 16'h0);
      put16(base + 'h2002, 16'h0);
      put16(base + 'h4000, 16'h0);
      put16(base + 'h4002, n_pkts[15:0]);
      put16(base + 'h5000, 16'h0);
      put16(base + 'h5002, 16'h0);

      for (k = 0; k < n_pkts; k++) begin
        tx_buf = base + 'h6000 + k * 'h800;
        rx_buf = base + 'h8000 + k * 'h800;
        // RX descriptor k (device writable, 2048B)
        put64(base + 'h0000 + k*16, 64'(rx_buf));
        put32(base + 'h0008 + k*16, 32'd2048);
        put16(base + 'h000c + k*16, 16'h0002);
        put16(base + 'h000e + k*16, 16'h0);
        put16(base + 'h1004 + k*2, k[15:0]);
        // TX descriptor k (device readable, 12 + pkt_len)
        put64(base + 'h3000 + k*16, 64'(tx_buf));
        put32(base + 'h3008 + k*16, 32'(12 + pkt_len));
        put16(base + 'h300c + k*16, 16'h0000);
        put16(base + 'h300e + k*16, 16'h0);
        put16(base + 'h4004 + k*2, k[15:0]);
        // 12B zero virtio header + deterministic port/pkt-tagged payload
        for (i = 0; i < 12; i++) mem[tx_buf + i] = 8'h00;
        for (i = 0; i < pkt_len; i++)
          mem[tx_buf + 12 + i] = 8'((port * 53) + (k * 17) + i);
        for (i = 0; i < 12 + pkt_len; i++) mem[rx_buf + i] = 8'hee;
      end

      // Modern virtio-mmio init sequence
      mmio4_wr(port, 16'h070, 32'h0); // reset
      mmio4_wr(port, 16'h070, 32'h1); // ACK
      mmio4_wr(port, 16'h070, 32'h3); // DRIVER
      mmio4_wr(port, 16'h024, 32'h0);
      mmio4_wr(port, 16'h020, 32'h0001_0028); // MAC|MTU|STATUS
      mmio4_wr(port, 16'h024, 32'h1);
      mmio4_wr(port, 16'h020, 32'h8000_0001); // VERSION_1|SPEED_DUPLEX
      mmio4_wr(port, 16'h070, 32'h0b); // FEATURES_OK

      for (q = 0; q < 2; q++) begin
        int qoff = q * 'h3000;
        mmio4_wr(port, 16'h030, q);
        mmio4_wr(port, 16'h038, 32'd16);
        mmio4_wr(port, 16'h080, 32'(base + qoff + 'h0000));
        mmio4_wr(port, 16'h084, 32'h0);
        mmio4_wr(port, 16'h090, 32'(base + qoff + 'h1000));
        mmio4_wr(port, 16'h094, 32'h0);
        mmio4_wr(port, 16'h0a0, 32'(base + qoff + 'h2000));
        mmio4_wr(port, 16'h0a4, 32'h0);
        mmio4_wr(port, 16'h044, 32'd1);
      end
      mmio4_wr(port, 16'h070, 32'h0f); // DRIVER_OK
    end
  endtask

  initial begin
    logic [31:0] tmp;
    int p, k, i, cyc;
    int exp_speeds [0:3];
    int pkt_len = 512;
    int n_pkts = 3;
    int start_cyc, end_cyc, all_done;

    exp_speeds[0] = 1000; exp_speeds[1] = 2500; exp_speeds[2] = 5000; exp_speeds[3] = 10000;
    for (i = 0; i < MEM_BYTES; i++) mem[i] = 8'h00;
    for (p = 0; p < NP; p++) begin rx_done_cnt[p] = 0; tx_done_cnt[p] = 0; end

    repeat(4) @(negedge clk);
    rst_n = 1'b1;
    repeat(2) @(negedge clk);

    // 1. Verify 8-port switch decode across ALL 8 slots (0..7) + out-of-range
    for (p = 0; p < 8; p++) begin
      @(negedge clk);
      addr8 = 16'h8000 + (p * 16'h200);
      req8 = 1'b1; we8 = 1'b0; #1;
      if (err8 || rd8 !== 32'h7472_6976) begin
        $display("FAIL sw8 port=%0d magic=%h err=%b", p, rd8, err8); errors++;
      end
      addr8 = 16'h8000 + (p * 16'h200) + 16'h10c; #1;
      if (err8 || rd8 !== exp_speeds[p % 4]) begin
        $display("FAIL sw8 port=%0d speed=%0d exp=%0d", p, rd8, exp_speeds[p % 4]); errors++;
      end
      @(negedge clk); req8 = 1'b0;
    end
    @(negedge clk);
    addr8 = 16'h9000; req8 = 1'b1; we8 = 1'b0; #1;
    if (!err8) begin $display("FAIL sw8 slot8 should error"); errors++; end
    @(negedge clk); req8 = 1'b0;

    // 2. Verify native_regs out-of-range port index returns error instead of wrapping
    @(negedge clk);
    nr_addr = 16'hf100 + (4 * 16'h20); nr_req = 1'b1; #1;
    if (!nr_err) begin $display("FAIL native_regs port4 did not error on NumPorts=4"); errors++; end
    nr_addr = 16'hf100 + (3 * 16'h20) + 16'h1c; #1;
    if (nr_err || nr_rd !== 32'd10000) begin
      $display("FAIL native_regs port3 speed=%0d err=%b", nr_rd, nr_err); errors++;
    end
    @(negedge clk); nr_req = 1'b0;

    // 3. Verify 4-port multi-speed config space + simultaneous loopback traffic
    for (p = 0; p < NP; p++) begin
      mmio4_rd(p, 16'h10c, tmp);
      if (tmp !== exp_speeds[p]) begin
        $display("FAIL port%0d speed=%0d exp=%0d", p, tmp, exp_speeds[p]); errors++;
      end
      init_port(p, n_pkts, pkt_len);
    end

    // Kick ALL 4 ports back-to-back to force maximum multi-port contention!
    start_cyc = 0;
    for (p = 0; p < NP; p++) mmio4_wr(p, 16'h050, 32'd1); // TX notify
    for (p = 0; p < NP; p++) mmio4_wr(p, 16'h050, 32'd0); // RX notify

    all_done = 0;
    for (cyc = 0; cyc < 25000 && !all_done; cyc++) begin
      @(posedge clk);
      if (rx_done_cnt[0] == n_pkts && rx_done_cnt[1] == n_pkts &&
          rx_done_cnt[2] == n_pkts && rx_done_cnt[3] == n_pkts &&
          tx_done_cnt[0] == n_pkts && tx_done_cnt[1] == n_pkts &&
          tx_done_cnt[2] == n_pkts && tx_done_cnt[3] == n_pkts) begin
        end_cyc = cyc;
        all_done = 1;
      end
    end
    if (!all_done) begin
      $display("FAIL timeout rx=(%0d,%0d,%0d,%0d) tx=(%0d,%0d,%0d,%0d)",
               rx_done_cnt[0], rx_done_cnt[1], rx_done_cnt[2], rx_done_cnt[3],
               tx_done_cnt[0], tx_done_cnt[1], tx_done_cnt[2], tx_done_cnt[3]);
      errors++;
    end

    // 4. Verify byte-for-byte payload integrity across all 4 ports x 3 packets
    for (p = 0; p < NP; p++) begin
      int base;
      base = 'h10000 + p * PORT_STRIDE;
      if (irq4[p] !== 1'b1) begin $display("FAIL port%0d irq not set", p); errors++; end
      for (k = 0; k < n_pkts; k++) begin
        int tx_buf, rx_buf, mismatch;
        logic [31:0] ulen;
        tx_buf = base + 'h6000 + k * 'h800;
        rx_buf = base + 'h8000 + k * 'h800;
        ulen = rd32(base + 'h2008 + k * 8);
        if (ulen !== 32'(12 + pkt_len)) begin
          $display("FAIL port%0d pkt%0d used_len=%0d exp=%0d", p, k, ulen, 12 + pkt_len);
          errors++;
        end
        mismatch = 0;
        for (i = 0; i < pkt_len && !mismatch; i++) begin
          if (mem[rx_buf + 12 + i] !== mem[tx_buf + 12 + i]) begin
            $display("FAIL payload mismatch port=%0d pkt=%0d off=%0d got=%02x exp=%02x",
                     p, k, i, mem[rx_buf + 12 + i], mem[tx_buf + 12 + i]);
            errors++;
            mismatch = 1;
          end
        end
      end
    end

    // 5. Verify burst-sticky arbiter preserved contiguity (>55% contiguous beats)
    $display("INFO multiport4 pkts=%0d bytes=%0d cycles=%0d dma_beats=%0d contig=%0d (%0d%%) rw_switches=%0d",
             NP * n_pkts, NP * n_pkts * pkt_len, end_cyc, total_dma_beats, contig_dma_beats,
             (total_dma_beats > 0) ? (contig_dma_beats * 100 / total_dma_beats) : 0, rw_switches);
    if (total_dma_beats == 0 || (contig_dma_beats * 100 / total_dma_beats) < 55) begin
      $display("FAIL poor burst contiguity (%0d/%0d)", contig_dma_beats, total_dma_beats);
      errors++;
    end

    if (errors == 0) $display("PASS tb_g6lc_net_multiport_throughput");
    else $fatal(1, "FAIL tb_g6lc_net_multiport_throughput errors=%0d", errors);
    $finish;
  end
endmodule
