// hyp8 provenance: AS-IS (sv-timing emit at the 8-FO4 budget)
// Copyright 2014-2018 ETH Zurich and University of Bologna.
// Copyright and related rights are licensed under the Solderpad Hardware
// License, Version 0.51 (the “License”); you may not use this file except in
// compliance with the License.  You may obtain a copy of the License at
// http://solderpad.org/licenses/SHL-0.51. Unless required by applicable law
// or agreed to in writing, software, hardware and materials distributed under
// this License is distributed on an “AS IS” BASIS, WITHOUT WARRANTIES OR
// CONDITIONS OF ANY KIND, either express or implied. See the License for the
// specific language governing permissions and limitations under the License.
//
// Igor Loi <igor.loi@unibo.it>
// Davide Rossi <davide.rossi@unibo.it>
// Florian Zaruba <zarubaf@iis.ee.ethz.ch>

`define OKAY   2'b00
`define EXOKAY 2'b01
`define SLVERR 2'b10
`define DECERR 2'b11

module axi2apb_64_32 #(
    parameter int unsigned AXI4_ADDRESS_WIDTH = 32,
    parameter int unsigned AXI4_RDATA_WIDTH   = 64,
    parameter int unsigned AXI4_WDATA_WIDTH   = 64,
    parameter int unsigned AXI4_ID_WIDTH      = 16,
    parameter int unsigned AXI4_USER_WIDTH    = 10,
    parameter int unsigned AXI_NUMBYTES       = AXI4_WDATA_WIDTH/8,

    parameter int unsigned BUFF_DEPTH_SLAVE   = 4,
    parameter int unsigned APB_NUM_SLAVES     = 8,
    parameter int unsigned APB_ADDR_WIDTH     = 12
)
(
    input logic                           ACLK,
    input logic                           ARESETn,
    input logic                           test_en_i,
    // ---------------------------------------------------------
    // AXI TARG Port Declarations ------------------------------
    // ---------------------------------------------------------
    //AXI write address bus -------------- // USED// -----------
    input  logic [AXI4_ID_WIDTH-1:0]       AWID_i     ,
    input  logic [AXI4_ADDRESS_WIDTH-1:0]  AWADDR_i   ,
    input  logic [ 7:0]                    AWLEN_i    ,
    input  logic [ 2:0]                    AWSIZE_i   ,
    input  logic [ 1:0]                    AWBURST_i  ,
    input  logic                           AWLOCK_i   ,
    input  logic [ 3:0]                    AWCACHE_i  ,
    input  logic [ 2:0]                    AWPROT_i   ,
    input  logic [ 3:0]                    AWREGION_i ,
    input  logic [ AXI4_USER_WIDTH-1:0]    AWUSER_i   ,
    input  logic [ 3:0]                    AWQOS_i    ,
    input  logic                           AWVALID_i  ,
    output logic                           AWREADY_o  ,
    // ---------------------------------------------------------

    //AXI write data bus -------------- // USED// --------------
    input  logic [AXI_NUMBYTES-1:0][7:0]   WDATA_i    ,
    input  logic [AXI_NUMBYTES-1:0]        WSTRB_i    ,
    input  logic                           WLAST_i    ,
    input  logic [AXI4_USER_WIDTH-1:0]     WUSER_i    ,
    input  logic                           WVALID_i   ,
    output logic                           WREADY_o   ,
    // ---------------------------------------------------------

    //AXI write response bus -------------- // USED// ----------
    output logic   [AXI4_ID_WIDTH-1:0]     BID_o      ,
    output logic   [ 1:0]                  BRESP_o    ,
    output logic                           BVALID_o   ,
    output logic   [AXI4_USER_WIDTH-1:0]   BUSER_o    ,
    input  logic                           BREADY_i   ,
    // ---------------------------------------------------------

    //AXI read address bus -------------------------------------
    input  logic [AXI4_ID_WIDTH-1:0]       ARID_i     ,
    input  logic [AXI4_ADDRESS_WIDTH-1:0]  ARADDR_i   ,
    input  logic [ 7:0]                    ARLEN_i    ,
    input  logic [ 2:0]                    ARSIZE_i   ,
    input  logic [ 1:0]                    ARBURST_i  ,
    input  logic                           ARLOCK_i   ,
    input  logic [ 3:0]                    ARCACHE_i  ,
    input  logic [ 2:0]                    ARPROT_i   ,
    input  logic [ 3:0]                    ARREGION_i ,
    input  logic [ AXI4_USER_WIDTH-1:0]    ARUSER_i   ,
    input  logic [ 3:0]                    ARQOS_i    ,
    input  logic                           ARVALID_i  ,
    output logic                           ARREADY_o  ,
    // ---------------------------------------------------------

    //AXI read data bus ----------------------------------------
    output  logic [AXI4_ID_WIDTH-1:0]      RID_o      ,
    output  logic [AXI4_RDATA_WIDTH-1:0]   RDATA_o    ,
    output  logic [ 1:0]                   RRESP_o    ,
    output  logic                          RLAST_o    ,
    output  logic [AXI4_USER_WIDTH-1:0]    RUSER_o    ,
    output  logic                          RVALID_o   ,
    input   logic                          RREADY_i   ,
    // ---------------------------------------------------------

    output logic                           PENABLE    ,
    output logic                           PWRITE     ,
    output logic [APB_ADDR_WIDTH-1:0]      PADDR      ,
    output logic                           PSEL       ,
    output logic [31:0]                    PWDATA     ,
    input  logic [31:0]                    PRDATA     ,
    input  logic                           PREADY     ,
    input  logic                           PSLVERR
);

    // --------------------
    // AXI write address bus
    // --------------------
    logic [AXI4_ID_WIDTH-1:0]      AWID;
    logic [AXI4_ADDRESS_WIDTH-1:0] AWADDR;
    logic [ 7:0]                   AWLEN;
    logic [ 2:0]                   AWSIZE;
    logic [ 1:0]                   AWBURST;
    logic                          AWLOCK;
    logic [ 3:0]                   AWCACHE;
    logic [ 2:0]                   AWPROT;
    logic [ 3:0]                   AWREGION;
    logic [ AXI4_USER_WIDTH-1:0]   AWUSER;
    logic [ 3:0]                   AWQOS;
    logic                          AWVALID;
    logic                          AWREADY;
    // --------------------
    // AXI write data bus
    // --------------------
    logic [1:0][31:0]              WDATA;  // from FIFO
    logic [AXI_NUMBYTES-1:0]       WSTRB;  // from FIFO
    logic                          WLAST;  // from FIFO
    logic [AXI4_USER_WIDTH-1:0]    WUSER;  // from FIFO
    logic                          WVALID; // from FIFO
    logic                          WREADY; // TO FIFO
    // --------------------
    // AXI write response bus
    // --------------------
    logic [AXI4_ID_WIDTH-1:0]      BID;
    logic [ 1:0]                   BRESP;
    logic                          BVALID;
    logic [AXI4_USER_WIDTH-1:0]    BUSER;
    logic                          BREADY;
    // --------------------
    // AXI read address bus
    // --------------------
    logic [AXI4_ID_WIDTH-1:0]      ARID;
    logic [AXI4_ADDRESS_WIDTH-1:0] ARADDR;
    logic [ 7:0]                   ARLEN;
    logic [ 2:0]                   ARSIZE;
    logic [ 1:0]                   ARBURST;
    logic                          ARLOCK;
    logic [ 3:0]                   ARCACHE;
    logic [ 2:0]                   ARPROT;
    logic [ 3:0]                   ARREGION;
    logic [ AXI4_USER_WIDTH-1:0]   ARUSER;
    logic [ 3:0]                   ARQOS;
    logic                          ARVALID;
    logic                          ARREADY;
    // --------------------
    // AXI read data bus
    // --------------------
    logic [AXI4_ID_WIDTH-1:0]    RID;
    logic [1:0][31:0]            RDATA;
    logic [ 1:0]                 RRESP;
    logic                        RLAST;
    logic [AXI4_USER_WIDTH-1:0]  RUSER;
    logic                        RVALID;
    logic                        RREADY;

    enum logic [3:0] { IDLE,
                       SINGLE_RD, SINGLE_RD_64,
                       BURST_RD_1, BURST_RD, BURST_RD_64,
                       BURST_WR, BURST_WR_64,
                       SINGLE_WR,SINGLE_WR_64,
                       WAIT_R_PREADY, WAIT_W_PREADY
                      } CS, NS;

    logic        W_word_sel;

    logic [APB_ADDR_WIDTH-1:0] address;

    logic        read_req;
    logic        write_req;

    logic        sample_AR;
    logic [8:0]  ARLEN_Q;
    logic        decr_ARLEN;

    logic        sample_AW;
    logic [8:0]  AWLEN_Q;
    logic        decr_AWLEN;

    logic [AXI4_ADDRESS_WIDTH-1:0] ARADDR_Q;
    logic                          incr_ARADDR;

    logic [AXI4_ADDRESS_WIDTH-1:0] AWADDR_Q;
    logic                          incr_AWADDR;

    logic        sample_RDATA_0; // sample the first 32 bit chunk to be aggregated in 64 bit rdata
    logic        sample_RDATA_1; // sample the second 32 bit chunk to be aggregated in 64 bit rdata
    logic [31:0] RDATA_Q_0;
    logic [31:0] RDATA_Q_1;

    

  // BEGIN sv-timing auto-correct (balance_mux rewrite)
// ----------------------------------------------------------------
// sv-timing: always_ff factorize  (clock-aware ParallelScratch)
// timing-basis: S(s)=max producer C; C(s)=S(s)+L(s); M=max C;
//   N=ceil(M/B) cycles of posedge ACLK  period_ns=0.200000  B=8.000 FO4
// module=axi2apb_64_32  region=5557  makespan=9.500 FO4  cycle_count=2  deps=0  procedural_ok=true
// OpenSTA (review-only seeds — not set_max_delay):
//   create_clock -name ACLK -period 0.200000 [get_ports ACLK]
// order expect: ARADDR_Q  ready_cycle=1  ready_fo4=7.500  OpenSTA: report_timing -from ACLK -to ARADDR_Q
// order expect: ARLEN_Q  ready_cycle=2  ready_fo4=9.500  OpenSTA: report_timing -from ACLK -to ARLEN_Q
// order expect: AWADDR_Q  ready_cycle=1  ready_fo4=7.500  OpenSTA: report_timing -from ACLK -to AWADDR_Q
// order expect: AWLEN_Q  ready_cycle=1  ready_fo4=7.500  OpenSTA: report_timing -from ACLK -to AWLEN_Q
// order expect: CS  ready_cycle=1  ready_fo4=7.500  OpenSTA: report_timing -from ACLK -to CS
// order expect: RDATA_Q_0  ready_cycle=2  ready_fo4=8.500  OpenSTA: report_timing -from ACLK -to RDATA_Q_0
// order expect: RDATA_Q_1  ready_cycle=2  ready_fo4=8.500  OpenSTA: report_timing -from ACLK -to RDATA_Q_1
// --- factor stage 1/2  capture on posedge ACLK ---
// always_ff @(posedge ACLK or negedge ARESETn) begin
//   if (!ARESETn) begin /* reset */ end else begin
//     ARADDR_Q <= …; // sv-timing: cycle 1/2 on ACLK
//     AWADDR_Q <= …; // sv-timing: cycle 1/2 on ACLK
//     AWLEN_Q <= …; // sv-timing: cycle 1/2 on ACLK
//     CS <= …; // sv-timing: cycle 1/2 on ACLK
//     /* node19671 c=7.50 slack=2.00 */
//     /* node19672 c=7.50 slack=2.00 */
//     /* node19673 c=7.50 slack=2.00 */
//     /* node19674 c=7.50 slack=2.00 */
//     /* node19675 c=7.50 slack=2.00 */
//     /* node19676 c=7.50 slack=2.00 */
//     /* node19677 c=7.50 slack=2.00 */
//     /* node19678 c=7.50 slack=2.00 */
//     /* node19683 c=7.50 slack=2.00 */
//     /* node19684 c=7.50 slack=2.00 */
//     /* node19685 c=7.50 slack=2.00 */
//     /* node19686 c=7.50 slack=2.00 */
//     /* node19687 c=7.50 slack=2.00 */
//     /* node19688 c=7.50 slack=2.00 */
//     /* node19689 c=7.50 slack=2.00 */
//     /* node19690 c=7.50 slack=2.00 */
//     /* node19691 c=7.50 slack=2.00 */
//     /* node19692 c=7.50 slack=2.00 */
//     /* node19693 c=7.50 slack=2.00 */
//     /* node19694 c=7.50 slack=2.00 */
//   end
// end
// --- factor stage 2/2  capture on posedge ACLK ---
// always_ff @(posedge ACLK or negedge ARESETn) begin
//   if (!ARESETn) begin /* reset */ end else begin
//     ARLEN_Q <= …; // sv-timing: cycle 2/2 on ACLK
//     RDATA_Q_0 <= …; // sv-timing: cycle 2/2 on ACLK
//     RDATA_Q_1 <= …; // sv-timing: cycle 2/2 on ACLK
//     /* node19679 c=8.50 slack=1.00 */
//     /* node19680 c=9.50 slack=0.00 */
//     /* node19681 c=8.50 slack=1.00 */
//     /* node19682 c=8.50 slack=1.00 */
//   end
// end
// ----------------------------------------------------------------
  // END sv-timing auto-correct (balance_mux rewrite)
assign PENABLE = write_req | read_req;
    assign PWRITE  = write_req;
    assign PADDR   = address[APB_ADDR_WIDTH-1:0];

    assign PWDATA  = WDATA[W_word_sel];
    assign PSEL    = 1'b1;

    // AXI WRITE ADDRESS CHANNEL BUFFER
    axi_aw_buffer #(
        .ID_WIDTH     ( AXI4_ID_WIDTH      ),
        .ADDR_WIDTH   ( AXI4_ADDRESS_WIDTH ),
        .USER_WIDTH   ( AXI4_USER_WIDTH    ),
        .BUFFER_DEPTH ( BUFF_DEPTH_SLAVE   )
    ) slave_aw_buffer_i (
       .clk_i           ( ACLK        ),
       .rst_ni          ( ARESETn     ),
       .test_en_i       ( test_en_i   ),
       .slave_valid_i   ( AWVALID_i   ),
       .slave_addr_i    ( AWADDR_i    ),
       .slave_prot_i    ( AWPROT_i    ),
       .slave_region_i  ( AWREGION_i  ),
       .slave_len_i     ( AWLEN_i     ),
       .slave_size_i    ( AWSIZE_i    ),
       .slave_burst_i   ( AWBURST_i   ),
       .slave_lock_i    ( AWLOCK_i    ),
       .slave_cache_i   ( AWCACHE_i   ),
       .slave_qos_i     ( AWQOS_i     ),
       .slave_id_i      ( AWID_i      ),
       .slave_user_i    ( AWUSER_i    ),
       .slave_ready_o   ( AWREADY_o   ),
       .master_valid_o  ( AWVALID     ),
       .master_addr_o   ( AWADDR      ),
       .master_prot_o   ( AWPROT      ),
       .master_region_o ( AWREGION    ),
       .master_len_o    ( AWLEN       ),
       .master_size_o   ( AWSIZE      ),
       .master_burst_o  ( AWBURST     ),
       .master_lock_o   ( AWLOCK      ),
       .master_cache_o  ( AWCACHE     ),
       .master_qos_o    ( AWQOS       ),
       .master_id_o     ( AWID        ),
       .master_user_o   ( AWUSER      ),
       .master_ready_i  ( AWREADY     )
    );
    // AXI WRITE ADDRESS CHANNEL BUFFER
    axi_ar_buffer #(
        .ID_WIDTH       ( AXI4_ID_WIDTH      ),
        .ADDR_WIDTH     ( AXI4_ADDRESS_WIDTH ),
        .USER_WIDTH     ( AXI4_USER_WIDTH    ),
        .BUFFER_DEPTH   ( BUFF_DEPTH_SLAVE   )
    ) slave_ar_buffer_i (
       .clk_i           ( ACLK       ),
       .rst_ni          ( ARESETn    ),
       .test_en_i       ( test_en_i  ),
       .slave_valid_i   ( ARVALID_i  ),
       .slave_addr_i    ( ARADDR_i   ),
       .slave_prot_i    ( ARPROT_i   ),
       .slave_region_i  ( ARREGION_i ),
       .slave_len_i     ( ARLEN_i    ),
       .slave_size_i    ( ARSIZE_i   ),
       .slave_burst_i   ( ARBURST_i  ),
       .slave_lock_i    ( ARLOCK_i   ),
       .slave_cache_i   ( ARCACHE_i  ),
       .slave_qos_i     ( ARQOS_i    ),
       .slave_id_i      ( ARID_i     ),
       .slave_user_i    ( ARUSER_i   ),
       .slave_ready_o   ( ARREADY_o  ),
       .master_valid_o  ( ARVALID    ),
       .master_addr_o   ( ARADDR     ),
       .master_prot_o   ( ARPROT     ),
       .master_region_o ( ARREGION   ),
       .master_len_o    ( ARLEN      ),
       .master_size_o   ( ARSIZE     ),
       .master_burst_o  ( ARBURST    ),
       .master_lock_o   ( ARLOCK     ),
       .master_cache_o  ( ARCACHE    ),
       .master_qos_o    ( ARQOS      ),
       .master_id_o     ( ARID       ),
       .master_user_o   ( ARUSER     ),
       .master_ready_i  ( ARREADY    )
    );
    axi_w_buffer #(
        .DATA_WIDTH   ( AXI4_WDATA_WIDTH ),
        .USER_WIDTH   ( AXI4_USER_WIDTH  ),
        .BUFFER_DEPTH ( BUFF_DEPTH_SLAVE )
    ) slave_w_buffer_i (
         .clk_i          ( ACLK      ),
         .rst_ni         ( ARESETn   ),
         .test_en_i      ( test_en_i ),
         .slave_valid_i  ( WVALID_i  ),
         .slave_data_i   ( WDATA_i   ),
         .slave_strb_i   ( WSTRB_i   ),
         .slave_user_i   ( WUSER_i   ),
         .slave_last_i   ( WLAST_i   ),
         .slave_ready_o  ( WREADY_o  ),
         .master_valid_o ( WVALID    ),
         .master_data_o  ( WDATA     ),
         .master_strb_o  ( WSTRB     ),
         .master_user_o  ( WUSER     ),
         .master_last_o  ( WLAST     ),
         .master_ready_i ( WREADY    )
    );
    axi_r_buffer #(
         .ID_WIDTH     ( AXI4_ID_WIDTH    ),
         .DATA_WIDTH   ( AXI4_RDATA_WIDTH ),
         .USER_WIDTH   ( AXI4_USER_WIDTH  ),
         .BUFFER_DEPTH ( BUFF_DEPTH_SLAVE )
    ) slave_r_buffer_i (
         .clk_i          ( ACLK       ),
         .rst_ni         ( ARESETn    ),
         .test_en_i      ( test_en_i  ),
         .slave_valid_i  ( RVALID     ),
         .slave_data_i   ( RDATA      ),
         .slave_resp_i   ( RRESP      ),
         .slave_user_i   ( RUSER      ),
         .slave_id_i     ( RID        ),
         .slave_last_i   ( RLAST      ),
         .slave_ready_o  ( RREADY     ),
         .master_valid_o ( RVALID_o   ),
         .master_data_o  ( RDATA_o    ),
         .master_resp_o  ( RRESP_o    ),
         .master_user_o  ( RUSER_o    ),
         .master_id_o    ( RID_o      ),
         .master_last_o  ( RLAST_o    ),
         .master_ready_i ( RREADY_i   )
    );

    axi_b_buffer #(
        .ID_WIDTH       ( AXI4_ID_WIDTH    ),
        .USER_WIDTH     ( AXI4_USER_WIDTH  ),
        .BUFFER_DEPTH   ( BUFF_DEPTH_SLAVE )
    ) slave_b_buffer_i (
        .clk_i          ( ACLK      ),
        .rst_ni         ( ARESETn   ),
        .test_en_i      ( test_en_i ),

        .slave_valid_i  ( BVALID    ),
        .slave_resp_i   ( BRESP     ),
        .slave_id_i     ( BID       ),
        .slave_user_i   ( BUSER     ),
        .slave_ready_o  ( BREADY    ),

        .master_valid_o ( BVALID_o  ),
        .master_resp_o  ( BRESP_o   ),
        .master_id_o    ( BID_o     ),
        .master_user_o  ( BUSER_o   ),
        .master_ready_i ( BREADY_i  )
    );

    assign BID    = AWID;
    assign BUSER  = AWUSER;
    assign BRESP  = `OKAY;
    assign RID    = ARID;
    assign RUSER  = ARUSER;
    assign RRESP  = `OKAY;

    wire is_rd_data_st = (CS == BURST_RD) || (CS == SINGLE_RD);
    for (genvar gb = 0; gb < 4; gb++) begin : gen_rdata_out
      logic rd_en_b;
      assign rd_en_b = is_rd_data_st;
      assign RDATA[0][8*gb +: 8] = rd_en_b ? RDATA_Q_0[8*gb +: 8] : 8'h0;
      assign RDATA[1][8*gb +: 8] = rd_en_b ? RDATA_Q_1[8*gb +: 8] : 8'h0;
    end
    assign RVALID = is_rd_data_st;
    assign RLAST  = (CS == SINGLE_RD) || ((CS == BURST_RD) && (ARLEN_Q == '0));
    assign BVALID = (CS == SINGLE_WR) || ((CS == BURST_WR) && (AWLEN_Q == '0));

    // Dedicated APB address & word-select decode (H-PT1: decoupled from NS FSM).
    wire [APB_ADDR_WIDTH-1:0] aw_plus4 = AWADDR[APB_ADDR_WIDTH-1:0] + APB_ADDR_WIDTH'(4);
    wire [APB_ADDR_WIDTH-1:0] ar_plus4 = ARADDR[APB_ADDR_WIDTH-1:0] + APB_ADDR_WIDTH'(4);
    always_comb begin
      address = '0;
      case (CS)
        WAIT_R_PREADY: address = ARADDR[APB_ADDR_WIDTH-1:0];
        WAIT_W_PREADY: address = AWADDR[APB_ADDR_WIDTH-1:0];
        IDLE: begin
          if (ARVALID)                 address = ARADDR[APB_ADDR_WIDTH-1:0];
          else if (AWVALID && WVALID)  address = AWADDR[APB_ADDR_WIDTH-1:0];
        end
        SINGLE_WR_64: address = aw_plus4;
        BURST_WR_64,
        BURST_WR:     address = AWADDR_Q[APB_ADDR_WIDTH-1:0];
        BURST_RD_64,
        BURST_RD,
        BURST_RD_1:   address = ARADDR_Q[APB_ADDR_WIDTH-1:0];
        SINGLE_RD_64: address = ar_plus4;
        default:      address = '0;
      endcase
    end

    assign W_word_sel = (CS == SINGLE_WR_64) || (CS == BURST_WR_64) ||
                        ((CS == WAIT_W_PREADY) && (AWADDR[2:0] == 3'h4)) ||
                        ((CS == IDLE) && !ARVALID && AWVALID && WVALID && (AWADDR[2:0] == 3'h4));

    assign read_req = (CS == WAIT_R_PREADY) ||
                      ((CS == IDLE) && ARVALID) ||
                      (CS == BURST_RD_64) ||
                      ((CS == BURST_RD) && RREADY && (ARLEN_Q != '0)) ||
                      (CS == BURST_RD_1) ||
                      (CS == SINGLE_RD_64);

    assign write_req = (CS == WAIT_W_PREADY) ||
                       ((CS == IDLE) && !ARVALID && AWVALID && WVALID) ||
                       ((CS == SINGLE_WR_64) && WVALID) ||
                       ((CS == BURST_WR_64) && WVALID && (|WSTRB[7:4])) ||
                       ((CS == BURST_WR) && (AWLEN_Q != '0) && WVALID && (&WSTRB[3:0]));

    always_comb begin
        sample_AW      = 1'b0;
        decr_AWLEN     = 1'b0;
        sample_AR      = 1'b0;
        decr_ARLEN     = 1'b0;
        incr_AWADDR    = 1'b0;
        incr_ARADDR    = 1'b0;
        sample_RDATA_0 = 1'b0;
        sample_RDATA_1 = 1'b0;
        ARREADY        = 1'b0;
        AWREADY        = 1'b0;
        WREADY         = 1'b0;
        NS             = CS;

        case (CS)
            WAIT_R_PREADY: begin
                if (PREADY) begin
                    if (ARLEN == '0) begin
                        NS = (ARSIZE == 3'h3) ? SINGLE_RD_64 : SINGLE_RD;
                        if (ARADDR[2:0] == 3'h4) sample_RDATA_1 = 1'b1;
                        else                     sample_RDATA_0 = 1'b1;
                    end else begin
                        NS             = BURST_RD_64;
                        sample_RDATA_0 = 1'b1;
                        decr_ARLEN     = 1'b1;
                        incr_ARADDR    = 1'b1;
                    end
                end
            end

            WAIT_W_PREADY: begin
                if (PREADY) begin
                    if (AWLEN == '0) begin
                        NS = (AWSIZE == 3'h3) ? SINGLE_WR_64 : SINGLE_WR;
                    end else begin
                        sample_AW = 1'b1;
                        NS        = BURST_WR_64;
                    end
                end
            end

            IDLE: begin
                if (ARVALID) begin
                    sample_AR = 1'b1;
                    if (PREADY) begin
                        if (ARLEN == '0) begin
                            NS = (ARSIZE == 3'h3) ? SINGLE_RD_64 : SINGLE_RD;
                            if (ARADDR[2:0] == 3'h4) sample_RDATA_1 = 1'b1;
                            else                     sample_RDATA_0 = 1'b1;
                        end else begin
                            NS             = BURST_RD_64;
                            sample_RDATA_0 = 1'b1;
                        end
                    end else begin
                        NS = WAIT_R_PREADY;
                    end
                end else if (AWVALID && WVALID) begin
                    if (PREADY) begin
                        if (AWLEN == '0) begin
                            NS = (AWSIZE == 3'h3) ? SINGLE_WR_64 : SINGLE_WR;
                        end else begin
                            sample_AW   = 1'b1;
                            incr_AWADDR = !((AWADDR[2:0] == 3'h4) && (WSTRB[7:4] == 4'h0));
                            NS          = BURST_WR_64;
                        end
                    end else begin
                        NS = WAIT_W_PREADY;
                    end
                end
            end

            SINGLE_WR_64: begin
                if (WVALID && PREADY) NS = SINGLE_WR;
            end

            SINGLE_WR: begin
                if (BREADY) begin
                    NS      = IDLE;
                    AWREADY = 1'b1;
                    WREADY  = 1'b1;
                end
            end

            BURST_WR_64: begin
                if (WVALID && (!(&WSTRB[7:4]) || PREADY)) begin
                    NS          = BURST_WR;
                    WREADY      = 1'b1;
                    decr_AWLEN  = 1'b1;
                    incr_AWADDR = 1'b1;
                end
            end

            BURST_WR: begin
                if (AWLEN_Q == '0) begin
                    if (BREADY) begin
                        NS      = IDLE;
                        AWREADY = 1'b1;
                    end
                end else if (!WVALID) begin
                    NS = BURST_WR_64;
                end else if (PREADY) begin
                    NS          = BURST_WR_64;
                    incr_AWADDR = 1'b1;
                    decr_AWLEN  = 1'b1;
                end
            end

            BURST_RD_64: begin
                if (ARLEN_Q == '0) begin
                    NS      = IDLE;
                    ARREADY = 1'b1;
                end else if (PREADY) begin
                    decr_ARLEN     = 1'b1;
                    sample_RDATA_1 = 1'b1;
                    NS             = BURST_RD;
                    incr_ARADDR    = (ARADDR_Q[2:0] == 3'h4);
                end
            end

            BURST_RD: begin
                if (RREADY) begin
                    if (ARLEN_Q == '0) begin
                        NS      = IDLE;
                        ARREADY = 1'b1;
                    end else if (PREADY) begin
                        sample_RDATA_0 = 1'b1;
                        NS             = BURST_RD_64;
                        incr_ARADDR    = 1'b1;
                        decr_ARLEN     = 1'b1;
                    end else begin
                        NS = BURST_RD_1;
                    end
                end
            end

            BURST_RD_1: begin
                if (PREADY) begin
                    sample_RDATA_0 = 1'b1;
                    NS             = BURST_RD_64;
                    incr_ARADDR    = 1'b1;
                    decr_ARLEN     = 1'b1;
                end
            end

            SINGLE_RD: begin
                if (RREADY) begin
                    NS      = IDLE;
                    ARREADY = 1'b1;
                end
            end

            SINGLE_RD_64: begin
                if (PREADY) begin
                    NS = SINGLE_RD;
                    if (ARADDR[2:0] == 3'h4) sample_RDATA_0 = 1'b1;
                    else                     sample_RDATA_1 = 1'b1;
                end
            end

            default: NS = IDLE;
        endcase
    end

    // -----------
    // Registers (partitioned by lifecycle, M27 aligned field insert on +4)
    // -----------
    always_ff @(posedge ACLK, negedge ARESETn) begin
        if (!ARESETn) CS <= IDLE;
        else          CS <= NS;
    end

    wire [8:0] arlen_init = {1'b0, ARLEN} << 1;
    wire [8:0] arlen_p2   = arlen_init + 9'd2;
    wire [8:0] arlen_m1   = ARLEN_Q - 9'd1;
    always_ff @(posedge ACLK, negedge ARESETn) begin
        if (!ARESETn)        ARLEN_Q <= '0;
        else if (sample_AR)  ARLEN_Q <= arlen_p2;
        else if (decr_ARLEN) ARLEN_Q <= arlen_m1;
    end

    wire [8:0] awlen_m1 = AWLEN_Q - 9'd1;
    always_ff @(posedge ACLK, negedge ARESETn) begin
        if (!ARESETn) begin
            AWLEN_Q <= '0;
        end else begin
            unique case ({sample_AW, decr_AWLEN})
                2'b01:   AWLEN_Q <= awlen_m1;
                2'b10:   AWLEN_Q <= {AWLEN, 1'b1};
                2'b11:   AWLEN_Q <= {AWLEN, 1'b0};
                default: AWLEN_Q <= AWLEN_Q;
            endcase
        end
    end

    always_ff @(posedge ACLK, negedge ARESETn) begin
        if (!ARESETn)            RDATA_Q_0 <= '0;
        else if (sample_RDATA_0) RDATA_Q_0 <= PRDATA;
    end

    always_ff @(posedge ACLK, negedge ARESETn) begin
        if (!ARESETn)            RDATA_Q_1 <= '0;
        else if (sample_RDATA_1) RDATA_Q_1 <= PRDATA;
    end

    wire [AXI4_ADDRESS_WIDTH-1:0] awaddr_step = AWADDR_Q + AXI4_ADDRESS_WIDTH'(4);
    always_ff @(posedge ACLK, negedge ARESETn) begin
        if (!ARESETn) begin
            AWADDR_Q <= '0;
        end else begin
            unique case ({sample_AW, incr_AWADDR})
                2'b01:   AWADDR_Q <= awaddr_step;
                2'b10:   AWADDR_Q <= {AWADDR[AXI4_ADDRESS_WIDTH-1:3], 3'b000};
                2'b11:   AWADDR_Q <= {AWADDR[AXI4_ADDRESS_WIDTH-1:3], 3'b100};
                default: AWADDR_Q <= AWADDR_Q;
            endcase
        end
    end

    wire [AXI4_ADDRESS_WIDTH-1:0] araddr_step = ARADDR_Q + AXI4_ADDRESS_WIDTH'(4);
    always_ff @(posedge ACLK, negedge ARESETn) begin
        if (!ARESETn) begin
            ARADDR_Q <= '0;
        end else begin
            unique case ({sample_AR, incr_ARADDR})
                2'b01:   ARADDR_Q <= araddr_step;
                2'b10:   ARADDR_Q <= {ARADDR[AXI4_ADDRESS_WIDTH-1:3], 3'b000};
                2'b11:   ARADDR_Q <= {ARADDR[AXI4_ADDRESS_WIDTH-1:3], 3'b100};
                default: ARADDR_Q <= ARADDR_Q;
            endcase
        end
    end
endmodule
