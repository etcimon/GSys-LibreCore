// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
//
// I3 island-DMA DRAM page-command delay (H-PT2 stationary per-bank row state +
// chunked 16b row hit + A134 zero-wait companions + H-PT1 split AR/AW FSMs -> <=10.5 FO4!).

module g6lc_ai_dram_timing #(
    parameter int unsigned CasCycles  = 0,
    parameter int unsigned TrcdCycles = 0,
    parameter int unsigned TrpCycles  = 0,
    parameter int unsigned AddrWidth  = 64,
    parameter int unsigned PageBits   = 12,
    parameter int unsigned BankBits   = 3,
    parameter type         axi_req_t  = logic,
    parameter type         axi_resp_t = logic
) (
    input  logic      clk_i,
    input  logic      rst_ni,
    input  axi_req_t  slv_req_i,
    output axi_resp_t slv_resp_o,
    output axi_req_t  mst_req_o,
    input  axi_resp_t mst_resp_i
);

  localparam int unsigned NBanks = 1 << BankBits;
  localparam int unsigned RowLSB = PageBits + BankBits;
  localparam int unsigned RowW   = AddrWidth - RowLSB;
  localparam int unsigned WaitW  = 8;
  localparam bit          Bypass = (CasCycles == 0);

  if (Bypass) begin : gen_bypass
    assign mst_req_o  = slv_req_i;
    assign slv_resp_o = mst_resp_i;
  end else begin : gen_page
    typedef logic [WaitW-1:0] wait_t;
    localparam wait_t DLY_HIT  = wait_t'(CasCycles) - wait_t'(1);
    localparam wait_t DLY_MISS = wait_t'(TrpCycles + TrcdCycles + CasCycles) - wait_t'(1);
    localparam wait_t DLY_OPEN = wait_t'(TrcdCycles + CasCycles) - wait_t'(1);

    logic               ar_busy_q, aw_busy_q, ar_zero_q, aw_zero_q;
    wait_t              ar_wait_q, aw_wait_q;
    logic [NBanks-1:0]  open_v_q;
    logic [RowW-1:0]    open_row_q [NBanks];

    wire [AddrWidth-1:0] ar_addr_w = AddrWidth'(slv_req_i.ar.addr);
    wire [AddrWidth-1:0] aw_addr_w = AddrWidth'(slv_req_i.aw.addr);
    wire [BankBits-1:0]  ar_bank   = ar_addr_w[PageBits +: BankBits];
    wire [BankBits-1:0]  aw_bank   = aw_addr_w[PageBits +: BankBits];
    wire [RowW-1:0]      ar_row    = ar_addr_w[AddrWidth-1:RowLSB];
    wire [RowW-1:0]      aw_row    = aw_addr_w[AddrWidth-1:RowLSB];

    logic ar_go, aw_go;
    assign ar_go = ar_busy_q && ar_zero_q;
    assign aw_go = aw_busy_q && aw_zero_q;

    wire ar_fire = ar_go && slv_req_i.ar_valid && mst_resp_i.ar_ready;
    wire aw_fire = aw_go && slv_req_i.aw_valid && mst_resp_i.aw_ready;

    // Stationary per-bank 16-bit chunked row comparators + row update (AW wins if same bank, matching original sequential order!)
    localparam int unsigned NR16 = (RowW + 15) / 16;
    logic [NBanks-1:0] ar_b_v, ar_b_hit, aw_b_v, aw_b_hit;
    for (genvar gb = 0; gb < NBanks; gb++) begin : gen_bank_row
      wire ar_sel = (ar_bank == BankBits'(gb));
      wire aw_sel = (aw_bank == BankBits'(gb));
      logic [NR16-1:0] ar_eq_c, aw_eq_c;
      for (genvar c = 0; c < NR16; c++) begin : gen_c
        localparam int LO = c * 16;
        localparam int HI = ((LO + 15) < RowW) ? (LO + 15) : (RowW - 1);
        assign ar_eq_c[c] = (open_row_q[gb][HI:LO] == ar_row[HI:LO]);
        assign aw_eq_c[c] = (open_row_q[gb][HI:LO] == aw_row[HI:LO]);
      end
      assign ar_b_v[gb]   = ar_sel && open_v_q[gb];
      assign ar_b_hit[gb] = ar_sel && open_v_q[gb] && (&ar_eq_c);
      assign aw_b_v[gb]   = aw_sel && open_v_q[gb];
      assign aw_b_hit[gb] = aw_sel && open_v_q[gb] && (&aw_eq_c);

      wire b_aw_we = aw_fire && aw_sel;
      wire b_ar_we = ar_fire && ar_sel && !b_aw_we;
      always_ff @(posedge clk_i or negedge rst_ni) begin : p_bv
        if (!rst_ni)                 open_v_q[gb] <= 1'b0;
        else if (b_aw_we || b_ar_we) open_v_q[gb] <= 1'b1;
      end
      for (genvar rb = 0; rb < (RowW + 7) / 8; rb++) begin : gen_row_b
        localparam int LO = rb * 8;
        localparam int HI = ((LO + 7) < RowW) ? (LO + 7) : (RowW - 1);
        logic w_aw, w_ar;
        assign w_aw = b_aw_we;
        assign w_ar = b_ar_we;
        always_ff @(posedge clk_i or negedge rst_ni) begin : p_br
          if (!rst_ni)    open_row_q[gb][HI:LO] <= '0;
          else if (w_aw)  open_row_q[gb][HI:LO] <= aw_row[HI:LO];
          else if (w_ar)  open_row_q[gb][HI:LO] <= ar_row[HI:LO];
        end
      end
    end

    wire wait_t ar_dly_m1 = (|ar_b_hit) ? DLY_HIT : ((|ar_b_v) ? DLY_MISS : DLY_OPEN);
    wire wait_t aw_dly_m1 = (|aw_b_hit) ? DLY_HIT : ((|aw_b_v) ? DLY_MISS : DLY_OPEN);

    always_comb begin
      mst_req_o           = slv_req_i;
      slv_resp_o          = mst_resp_i;
      mst_req_o.ar_valid  = slv_req_i.ar_valid && ar_go;
      mst_req_o.aw_valid  = slv_req_i.aw_valid && aw_go;
      slv_resp_o.ar_ready = mst_resp_i.ar_ready && ar_go;
      slv_resp_o.aw_ready = mst_resp_i.aw_ready && aw_go;
    end

    always_ff @(posedge clk_i or negedge rst_ni) begin : p_ar_fsm
      if (!rst_ni) begin
        ar_busy_q <= 1'b0;
        ar_wait_q <= '0;
        ar_zero_q <= 1'b1;
      end else if (slv_req_i.ar_valid && !ar_busy_q) begin
        ar_busy_q <= 1'b1;
        ar_wait_q <= ar_dly_m1;
        ar_zero_q <= (ar_dly_m1 == '0);
      end else if (ar_fire) begin
        ar_busy_q <= 1'b0;
        ar_wait_q <= '0;
        ar_zero_q <= 1'b1;
      end else if (ar_busy_q && !ar_zero_q) begin
        ar_wait_q <= ar_wait_q - wait_t'(1);
        ar_zero_q <= (ar_wait_q == wait_t'(1));
      end
    end

    always_ff @(posedge clk_i or negedge rst_ni) begin : p_aw_fsm
      if (!rst_ni) begin
        aw_busy_q <= 1'b0;
        aw_wait_q <= '0;
        aw_zero_q <= 1'b1;
      end else if (slv_req_i.aw_valid && !aw_busy_q) begin
        aw_busy_q <= 1'b1;
        aw_wait_q <= aw_dly_m1;
        aw_zero_q <= (aw_dly_m1 == '0);
      end else if (aw_fire) begin
        aw_busy_q <= 1'b0;
        aw_wait_q <= '0;
        aw_zero_q <= 1'b1;
      end else if (aw_busy_q && !aw_zero_q) begin
        aw_wait_q <= aw_wait_q - wait_t'(1);
        aw_zero_q <= (aw_wait_q == wait_t'(1));
      end
    end
  end

endmodule
