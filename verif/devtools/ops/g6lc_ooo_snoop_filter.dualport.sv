// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
// Experimental dual-port variant prepared for the sigwait bottleneck review.
// Source base: corev_apu/coherence/g6lc_ooo_snoop_filter.sv.
module g6lc_ooo_snoop_filter #(
    parameter int unsigned NR_CORES = 2,
    parameter int unsigned NR_ENTRIES = 128,
    parameter int unsigned LINE_BYTES = 16,
    parameter int unsigned ADDR_WIDTH = 64,
    parameter int unsigned CID_W = NR_CORES <= 1 ? 1 : $clog2(NR_CORES),
    parameter int unsigned IDX_W = NR_ENTRIES <= 1 ? 1 : $clog2(NR_ENTRIES)
) (
    input logic clk_i,
    input logic rst_ni,
    input logic alloc_valid_i,
    input logic [ADDR_WIDTH-1:0] alloc_addr_i,
    input logic [CID_W-1:0] alloc_core_i,
    output logic alloc_ready_o,
    input logic lookup_valid_i,
    input logic [ADDR_WIDTH-1:0] lookup_addr_i,
    output logic lookup_ready_o,
    output logic result_valid_o,
    output logic [NR_CORES-1:0] present_o,
    output logic ready_o
);
  localparam int unsigned OFF = $clog2(LINE_BYTES);
  localparam int unsigned STORAGE_WIDTH = 32 * ((NR_CORES + 3) / 4);
  logic initialized_q;
  logic [IDX_W-1:0] init_index_q;
  logic [1:0] request, write_enable;
  logic [1:0][IDX_W-1:0] address;
  logic [1:0][STORAGE_WIDTH-1:0] write_data, read_data;
  logic [1:0][STORAGE_WIDTH/8-1:0] byte_enable;
  logic fwd_valid_q;
  logic [CID_W-1:0] fwd_core_q;
  logic alloc_lookup_collision;

  // Port 0 is the lookup/init read-write port; port 1 is the allocation port.
  // A full second port lets the hub start the next write's lookup in the same
  // cycle that the preceding AR/AW fire allocates its presence bit. Allocation
  // no longer has to lose arbitration to a lookup.
  assign ready_o = initialized_q;
  assign lookup_ready_o = initialized_q;
  assign alloc_ready_o = initialized_q;

  // tc_sram reads the old array contents on a same-cycle write. Forward the
  // allocating core conservatively when the simultaneous allocation aliases
  // the lookup signature index; this preserves the serialized single-port
  // ordering contract that a fire before the next lookup is visible to it.
  assign alloc_lookup_collision = initialized_q && lookup_valid_i && alloc_valid_i &&
                                  (sf_idx(alloc_addr_i) == sf_idx(lookup_addr_i));
  for (genvar c = 0; c < NR_CORES; c++) begin : gen_present
    assign present_o[c] = result_valid_o ?
        (read_data[0][8*c] | (fwd_valid_q && (fwd_core_q == CID_W'(c)))) : 1'b1;
  end

  function automatic logic [IDX_W-1:0] sf_idx(input logic [ADDR_WIDTH-1:0] a);
    if (NR_ENTRIES <= 1) return '0;
`ifndef G6LC_MUT_SF_NO_PAGE_XOR
    else if (OFF + 2 * IDX_W <= ADDR_WIDTH)
      return a[OFF +: IDX_W] ^ a[OFF + IDX_W +: IDX_W];
`endif
    else
      return a[OFF +: IDX_W];
  endfunction

  always_comb begin
    request = '0;
    write_enable = '0;
    for (int unsigned p = 0; p < 2; p++) begin
      address[p] = '0;
      write_data[p] = '1;
      byte_enable[p] = '0;
    end
    if (!initialized_q) begin
      request[0] = rst_ni;
      write_enable[0] = 1'b1;
      address[0] = init_index_q;
      write_data[0] = '0;
      byte_enable[0] = '1;
    end else begin
      if (lookup_valid_i) begin
        request[0] = 1'b1;
        address[0] = sf_idx(lookup_addr_i);
      end
      if (alloc_valid_i) begin
        request[1] = 1'b1;
        write_enable[1] = 1'b1;
        address[1] = sf_idx(alloc_addr_i);
        byte_enable[1][alloc_core_i] = 1'b1;
      end
    end
  end

  tc_sram #(
      .NumWords(NR_ENTRIES), .DataWidth(STORAGE_WIDTH), .ByteWidth(8),
      .NumPorts(2), .Latency(1), .SimInit("none"), .ImplKey("g6lc_coh_signature")
  ) i_presence (
      .clk_i, .rst_ni, .req_i(request), .we_i(write_enable),
      .addr_i(address), .wdata_i(write_data), .be_i(byte_enable), .rdata_o(read_data)
  );

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      initialized_q <= 1'b0;
      init_index_q <= '0;
      result_valid_o <= 1'b0;
      fwd_valid_q <= 1'b0;
      fwd_core_q <= '0;
    end else begin
      result_valid_o <= lookup_valid_i && lookup_ready_o;
      fwd_valid_q <= alloc_lookup_collision;
      if (alloc_lookup_collision) fwd_core_q <= alloc_core_i;
      if (!initialized_q) begin
        if (init_index_q == IDX_W'(NR_ENTRIES - 1)) initialized_q <= 1'b1;
        else init_index_q <= init_index_q + 1'b1;
      end
    end
  end

  if (NR_CORES < 1 || NR_ENTRIES < 1 || LINE_BYTES < 1 ||
      (NR_ENTRIES & (NR_ENTRIES - 1)) != 0 ||
      (LINE_BYTES & (LINE_BYTES - 1)) != 0 || OFF + IDX_W > ADDR_WIDTH) begin : gen_bad_geometry
    $error("invalid OoO snoop-signature geometry");
  end
endmodule
