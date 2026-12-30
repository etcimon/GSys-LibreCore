// hyp8 provenance: ADAPTED (sv-timing emit at the 8-FO4 budget; slave
// request bundle registered one cycle — the window sits behind
// g6lc_axi2mem_reg RD_LAT=4 so the extra read latency is absorbed)
/* Copyright 2018 ETH Zurich and University of Bologna.
* Copyright and related rights are licensed under the Solderpad Hardware
* License, Version 0.51 (the “License”); you may not use this file except in
* compliance with the License.  You may obtain a copy of the License at
* http://solderpad.org/licenses/SHL-0.51. Unless required by applicable law
* or agreed to in writing, software, hardware and materials distributed under
* this License is distributed on an “AS IS” BASIS, WITHOUT WARRANTIES OR
* CONDITIONS OF ANY KIND, either express or implied. See the License for the
* specific language governing permissions and limitations under the License.
*
* File:   dm_mem.sv
* Author: Florian Zaruba <zarubaf@iis.ee.ethz.ch>
* Date:   11.7.2018
*
* Description: Memory module for execution-based debug clients
*
*/

module dm_mem #(
  parameter int unsigned        NrHarts          =  1,
  parameter int unsigned        BusWidth         = 32,
  parameter logic [NrHarts-1:0] SelectableHarts  = {NrHarts{1'b1}},
  parameter int unsigned        DmBaseAddress    = '0
) (
  input  logic                             clk_i,       // Clock
  input  logic                             rst_ni,      // debug module reset

  output logic [NrHarts-1:0]               debug_req_o,
  input  logic [19:0]                      hartsel_i,
  // from Ctrl and Status register
  input  logic [NrHarts-1:0]               haltreq_i,
  input  logic [NrHarts-1:0]               resumereq_i,
  input  logic                             clear_resumeack_i,

  // state bits
  output logic [NrHarts-1:0]               halted_o,    // hart acknowledge halt
  output logic [NrHarts-1:0]               resuming_o,  // hart is resuming

  input  logic [dm::ProgBufSize-1:0][31:0] progbuf_i,    // program buffer to expose

  input  logic [dm::DataCount-1:0][31:0]   data_i,       // data in
  output logic [dm::DataCount-1:0][31:0]   data_o,       // data out
  output logic                             data_valid_o, // data out is valid
  // abstract command interface
  input  logic                             cmd_valid_i,
  input  dm::command_t                     cmd_i,
  output logic                             cmderror_valid_o,
  output dm::cmderr_e                      cmderror_o,
  output logic                             cmdbusy_o,
  // data interface

  // SRAM interface
  input  logic                             req_i,
  input  logic                             we_i,
  input  logic [BusWidth-1:0]              addr_i,
  input  logic [BusWidth-1:0]              wdata_i,
  input  logic [BusWidth/8-1:0]            be_i,
  output logic [BusWidth-1:0]              rdata_o
);
  localparam int unsigned DbgAddressBits = 12;
  localparam int unsigned HartSelLen     = (NrHarts == 1) ? 1 : $clog2(NrHarts);
  localparam int unsigned NrHartsAligned = 2**HartSelLen;
  localparam int unsigned MaxAar         = (BusWidth == 64) ? 4 : 3;
  localparam bit          HasSndScratch  = (DmBaseAddress != 0);
  // Depending on whether we are at the zero page or not we either use `x0` or `x10/a0`
  localparam logic [4:0]  LoadBaseAddr   = (DmBaseAddress == 0) ? 5'd0 : 5'd10;

  localparam logic [DbgAddressBits-1:0] DataBaseAddr        = (dm::DataAddr);
  localparam logic [DbgAddressBits-1:0] DataEndAddr         = (dm::DataAddr + 4*dm::DataCount - 1);
  localparam logic [DbgAddressBits-1:0] ProgBufBaseAddr     = (dm::DataAddr - 4*dm::ProgBufSize);
  localparam logic [DbgAddressBits-1:0] ProgBufEndAddr      = (dm::DataAddr - 1);
  localparam logic [DbgAddressBits-1:0] AbstractCmdBaseAddr = (ProgBufBaseAddr - 4*10);
  localparam logic [DbgAddressBits-1:0] AbstractCmdEndAddr  = (ProgBufBaseAddr - 1);

  localparam logic [DbgAddressBits-1:0] WhereToAddr   = 'h300;
  localparam logic [DbgAddressBits-1:0] FlagsBaseAddr = 'h400;
  localparam logic [DbgAddressBits-1:0] FlagsEndAddr  = 'h7FF;

  localparam logic [DbgAddressBits-1:0] HaltedAddr    = 'h100;
  localparam logic [DbgAddressBits-1:0] GoingAddr     = 'h104;
  localparam logic [DbgAddressBits-1:0] ResumingAddr  = 'h108;
  localparam logic [DbgAddressBits-1:0] ExceptionAddr = 'h10C;

  logic [dm::ProgBufSize/2-1:0][63:0]   progbuf;
  logic [7:0][63:0]   abstract_cmd;
  logic [NrHarts-1:0] halted_d, halted_q;
  logic [NrHarts-1:0] resuming_d, resuming_q;
  logic               resume, go, going;

  logic exception;
  logic unsupported_command;

  logic [63:0] rom_rdata;
  logic [63:0] rdata_d, rdata_q;
  logic        word_enable32_q;

  // this is needed to avoid lint warnings related to array indexing
  // resize hartsel to valid range
  logic [HartSelLen-1:0] hartsel, wdata_hartsel;

  

  // BEGIN sv-timing auto-correct (balance_mux rewrite)
// ----------------------------------------------------------------
// sv-timing: always_ff factorize  (clock-aware ParallelScratch)
// timing-basis: S(s)=max producer C; C(s)=S(s)+L(s); M=max C;
//   N=ceil(M/B) cycles of posedge clk_i  period_ns=0.200000  B=8.000 FO4
// module=dm_mem  region=5714  makespan=3.500 FO4  cycle_count=1  deps=0  procedural_ok=true
// OpenSTA (review-only seeds — not set_max_delay):
//   create_clock -name clk_i -period 0.200000 [get_ports clk_i]
// order expect: fwd_rom_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to fwd_rom_q
// order expect: rdata_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to rdata_q
// order expect: state_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to state_q
// order expect: word_enable32_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to word_enable32_q
// --- factor stage 1/1  capture on posedge clk_i ---
// always_ff @(posedge clk_i or negedge rst_ni) begin
//   if (!rst_ni) begin /* reset */ end else begin
//     fwd_rom_q <= …; // sv-timing: cycle 1/1 on clk_i
//     rdata_q <= …; // sv-timing: cycle 1/1 on clk_i
//     state_q <= …; // sv-timing: cycle 1/1 on clk_i
//     word_enable32_q <= …; // sv-timing: cycle 1/1 on clk_i
//     /* node20691 c=3.50 slack=0.00 */
//     /* node20692 c=3.50 slack=0.00 */
//     /* node20693 c=3.50 slack=0.00 */
//     /* node20694 c=3.50 slack=0.00 */
//     /* node20695 c=3.50 slack=0.00 */
//     /* node20696 c=3.50 slack=0.00 */
//     /* node20697 c=3.50 slack=0.00 */
//     /* node20698 c=3.50 slack=0.00 */
//   end
// end
// ----------------------------------------------------------------
// ----------------------------------------------------------------
// sv-timing: always_ff factorize  (clock-aware ParallelScratch)
// timing-basis: S(s)=max producer C; C(s)=S(s)+L(s); M=max C;
//   N=ceil(M/B) cycles of posedge clk_i  period_ns=0.200000  B=8.000 FO4
// module=dm_mem  region=5715  makespan=3.500 FO4  cycle_count=1  deps=0  procedural_ok=true
// OpenSTA (review-only seeds — not set_max_delay):
//   create_clock -name clk_i -period 0.200000 [get_ports clk_i]
// order expect: halted_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to halted_q
// order expect: resuming_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from clk_i -to resuming_q
// --- factor stage 1/1  capture on posedge clk_i ---
// always_ff @(posedge clk_i or negedge rst_ni) begin
//   if (!rst_ni) begin /* reset */ end else begin
//     halted_q <= …; // sv-timing: cycle 1/1 on clk_i
//     resuming_q <= …; // sv-timing: cycle 1/1 on clk_i
//     /* node20699 c=3.50 slack=0.00 */
//     /* node20700 c=3.50 slack=0.00 */
//     /* node20701 c=3.50 slack=0.00 */
//     /* node20702 c=3.50 slack=0.00 */
//   end
// end
// ----------------------------------------------------------------
  // END sv-timing auto-correct (balance_mux rewrite)
assign hartsel       = hartsel_i[HartSelLen-1:0];
  assign wdata_hartsel = wdata_q[HartSelLen-1:0];

  logic [NrHartsAligned-1:0] resumereq_aligned, haltreq_aligned,
                             halted_d_aligned, halted_q_aligned,
                             halted_aligned, resumereq_wdata_aligned,
                             resuming_d_aligned, resuming_q_aligned;

  assign resumereq_aligned       = NrHartsAligned'(resumereq_i);
  assign haltreq_aligned         = NrHartsAligned'(haltreq_i);
  assign resumereq_wdata_aligned = NrHartsAligned'(resumereq_i);

  assign halted_q_aligned        = NrHartsAligned'(halted_q);
  assign halted_d                = NrHarts'(halted_d_aligned);
  assign resuming_q_aligned      = NrHartsAligned'(resuming_q);
  assign resuming_d              = NrHarts'(resuming_d_aligned);

  // distinguish whether we need to forward data from the ROM or the FSM
  // latch the address for this
  logic fwd_rom_d, fwd_rom_q;
  dm::ac_ar_cmd_t ac_ar;

  // Abstract Command Access Register
  assign ac_ar       = dm::ac_ar_cmd_t'(cmd_i.control);
  assign debug_req_o = haltreq_i;
  assign halted_o    = halted_q;
  assign resuming_o  = resuming_q;

  // reshape progbuf
  assign progbuf = progbuf_i;

  typedef enum logic [1:0] { Idle, Go, Resume, CmdExecuting } state_e;
  state_e state_d, state_q;

  // hart ctrl queue
  always_comb begin : p_hart_ctrl_queue
    cmderror_valid_o = 1'b0;
    cmderror_o       = dm::CmdErrNone;
    state_d          = state_q;
    go               = 1'b0;
    resume           = 1'b0;
    cmdbusy_o        = 1'b1;

    unique case (state_q)
      Idle: begin
        cmdbusy_o = 1'b0;
        if (cmd_valid_i && halted_q_aligned[hartsel] && !unsupported_command) begin
          // give the go signal
          state_d = Go;
        end else if (cmd_valid_i) begin
          // hart must be halted for all requests
          cmderror_valid_o = 1'b1;
          cmderror_o = dm::CmdErrorHaltResume;
        end
        // CSRs want to resume, the request is ignored when the hart is
        // requested to halt or it didn't clear the resuming_q bit before
        if (resumereq_aligned[hartsel] && !resuming_q_aligned[hartsel] &&
            !haltreq_aligned[hartsel] && halted_q_aligned[hartsel]) begin
          state_d = Resume;
        end
      end

      Go: begin
        // we are already busy here since we scheduled the execution of a program
        cmdbusy_o = 1'b1;
        go        = 1'b1;
        // the thread is now executing the command, track its state
        if (going) begin
            state_d = CmdExecuting;
        end
      end

      Resume: begin
        cmdbusy_o = 1'b1;
        resume = 1'b1;
        if (resuming_q_aligned[hartsel]) begin
          state_d = Idle;
        end
      end

      CmdExecuting: begin
        cmdbusy_o = 1'b1;
        go        = 1'b0;
        // wait until the hart has halted again
        if (halted_aligned[hartsel]) begin
          state_d = Idle;
        end
      end

      default: ;
    endcase

    // only signal once that cmd is unsupported so that we can clear cmderr
    // in subsequent writes to abstractcs
    if (unsupported_command && cmd_valid_i) begin
      cmderror_valid_o = 1'b1;
      cmderror_o = dm::CmdErrNotSupported;
    end

    if (exception) begin
      cmderror_valid_o = 1'b1;
      cmderror_o = dm::CmdErrorException;
    end
  end

  // word mux for 32bit and 64bit buses (byte-sliced to avoid 64b select broadcast)
  logic [63:0] word_mux;
  for (genvar gb = 0; gb < 8; gb++) begin : gen_word_mux_b
    logic fw_b;
    assign fw_b = fwd_rom_q;
    assign word_mux[8*gb +: 8] = fw_b ? rom_rdata[8*gb +: 8] : rdata_q[8*gb +: 8];
  end

  if (BusWidth == 64) begin : gen_word_mux64
    assign rdata_o = word_mux;
  end else begin : gen_word_mux32
    assign rdata_o = (word_enable32_q) ? word_mux[32 +: 32] : word_mux[0 +: 32];
  end

  // read/write logic
  logic [63:0] data_bits;
  logic [7:0][7:0] rdata;
  logic                req_q;
  logic                we_q;
  logic [BusWidth-1:0] addr_q;
  logic [BusWidth-1:0] wdata_q;
  logic [BusWidth/8-1:0] be_q;
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_req_ctrl_regs
    if (!rst_ni) begin
      req_q  <= 1'b0;
      we_q   <= 1'b0;
      addr_q <= '0;
      be_q   <= '0;
    end else begin
      req_q  <= req_i;
      we_q   <= we_i;
      addr_q <= addr_i;
      be_q   <= be_i;
    end
  end
  always_ff @(posedge clk_i or negedge rst_ni) begin : p_req_wdata_regs
    if (!rst_ni) wdata_q <= '0;
    else         wdata_q <= wdata_i;
  end

  // Isolated write-side decode & outputs (H-PT1: decoupled from 64b rdata_d mux).
  wire dm_wr_go = req_q && we_q;
  wire [DbgAddressBits-1:0] dbg_addr = addr_q[DbgAddressBits-1:0];
  wire wr_halted   = dm_wr_go && (dbg_addr == HaltedAddr);
  wire wr_going    = dm_wr_go && (dbg_addr == GoingAddr);
  wire wr_resuming = dm_wr_go && (dbg_addr == ResumingAddr);
  wire wr_exc      = dm_wr_go && (dbg_addr == ExceptionAddr);
  wire wr_data_win = dm_wr_go && (dbg_addr inside {[DataBaseAddr:DataEndAddr]});

  assign going        = wr_going;
  assign exception    = wr_exc;
  assign data_valid_o = wr_data_win;

  for (genvar gh = 0; gh < NrHartsAligned; gh++) begin : gen_hart_flags
    wire match_w = (wdata_hartsel == HartSelLen'(gh));
    wire match_s = (hartsel       == HartSelLen'(gh));
    assign halted_aligned[gh]   = wr_halted & match_w;
    assign halted_d_aligned[gh] = (wr_halted & match_w) ? 1'b1 :
                                  (wr_resuming & match_w) ? 1'b0 :
                                  ((gh < NrHarts) ? halted_q[gh] : 1'b0);
    wire clr_res = clear_resumeack_i & match_s;
    assign resuming_d_aligned[gh] = (wr_resuming & match_w) ? 1'b1 :
                                    clr_res                 ? 1'b0 :
                                    ((gh < NrHarts) ? resuming_q[gh] : 1'b0);
  end

  wire [63:0] data_i_64 = 64'(data_i);
  for (genvar gb = 0; gb < 8; gb++) begin : gen_data_out_b
    if (gb < $bits(be_q)) begin : gen_be
      wire b_we = wr_data_win & be_q[gb];
      assign data_bits[8*gb +: 8] = b_we ? wdata_q[8*gb +: 8] : data_i_64[8*gb +: 8];
    end else begin : gen_hi
      assign data_bits[8*gb +: 8] = data_i_64[8*gb +: 8];
    end
  end
  assign data_o = data_bits;

  // Isolated parallel one-hot read-side gathers (H-PT2: zero address subtractors,
  // zero dynamic array indexing).
  wire dm_rd_go = req_q && !we_q;
  wire [DbgAddressBits-4:0] dw_addr = dbg_addr[DbgAddressBits-1:3];

  localparam int unsigned DW_ADDR_W   = DbgAddressBits - 3;
  localparam int unsigned DATA_DWORDS = (dm::DataCount + 1) / 2;
  localparam int unsigned PBUF_DWORDS = dm::ProgBufSize / 2;

  wire rd_whereto = dm_rd_go && (dbg_addr == WhereToAddr);
  logic [DATA_DWORDS-1:0] rd_data_oh;
  logic [PBUF_DWORDS-1:0] rd_pbuf_oh;
  logic [7:0]             rd_acmd_oh;

  for (genvar gk = 0; gk < DATA_DWORDS; gk++) begin : gen_rd_data_oh
    localparam logic [DbgAddressBits-4:0] D_ADDR = DataBaseAddr[DbgAddressBits-1:3] + DW_ADDR_W'(gk);
    assign rd_data_oh[gk] = dm_rd_go && (dw_addr == D_ADDR);
  end
  for (genvar gk = 0; gk < PBUF_DWORDS; gk++) begin : gen_rd_pbuf_oh
    localparam logic [DbgAddressBits-4:0] P_ADDR = ProgBufBaseAddr[DbgAddressBits-1:3] + DW_ADDR_W'(gk);
    assign rd_pbuf_oh[gk] = dm_rd_go && (dw_addr == P_ADDR);
  end
  for (genvar gk = 0; gk < 8; gk++) begin : gen_rd_acmd_oh
    localparam logic [DbgAddressBits-4:0] A_ADDR = AbstractCmdBaseAddr[DbgAddressBits-1:3] + DW_ADDR_W'(gk);
    assign rd_acmd_oh[gk] = dm_rd_go && (dw_addr == A_ADDR) &&
                            (dbg_addr inside {[AbstractCmdBaseAddr:AbstractCmdEndAddr]});
  end

  // FlagsBaseAddr is 12'h400..12'h7FF: {dbg_addr[11:3],3'b0} - 12'h400 === {2'b00, dbg_addr[9:3], 3'b0}.
  wire rd_flags = dm_rd_go && (dbg_addr[11:10] == 2'b01);
  wire flags_word_match = (dbg_addr[9:3] == 7'(DbgAddressBits'(hartsel) >> 3));
  for (genvar gb = 0; gb < 8; gb++) begin : gen_flags_rdata
    wire lane_hit = flags_word_match && (3'(DbgAddressBits'(hartsel)) == 3'(gb));
    assign rdata[gb] = lane_hit ? {6'b0, resume, go} : 8'h0;
  end

  wire ac_shortcut = (cmd_i.cmdtype == dm::AccessRegister) && !ac_ar.transfer && ac_ar.postexec;
  wire [63:0] whereto_word = cmdbusy_o
      ? (ac_shortcut ? {32'b0, dm::jal('0, 21'(ProgBufBaseAddr) - 21'(WhereToAddr))}
                     : {32'b0, dm::jal('0, 21'(AbstractCmdBaseAddr) - 21'(WhereToAddr))})
      : (resumereq_wdata_aligned[wdata_hartsel]
            ? {32'b0, dm::jal('0, 21'(dm::ResumeAddress[11:0]) - 21'(WhereToAddr))}
            : rdata_q);

  wire rd_hit_any = rd_whereto | (|rd_data_oh) | (|rd_pbuf_oh) | (|rd_acmd_oh) | rd_flags;

  for (genvar gb = 0; gb < 8; gb++) begin : gen_rdata_d_byte
    logic [7:0] mux_b;
    for (genvar gbit = 0; gbit < 8; gbit++) begin : gen_bit
      localparam int unsigned BIT_IDX = 8 * gb + gbit;
      logic [DATA_DWORDS-1:0] d_terms;
      logic [PBUF_DWORDS-1:0] p_terms;
      logic [7:0]             a_terms;
      for (genvar gk = 0; gk < DATA_DWORDS; gk++) begin : gen_dt
        wire [63:0] dw = {((2*gk + 1) < dm::DataCount) ? data_i[2*gk + 1] : 32'h0, data_i[2*gk]};
        assign d_terms[gk] = rd_data_oh[gk] & dw[BIT_IDX];
      end
      for (genvar gk = 0; gk < PBUF_DWORDS; gk++) begin : gen_pt
        assign p_terms[gk] = rd_pbuf_oh[gk] & progbuf[gk][BIT_IDX];
      end
      for (genvar gk = 0; gk < 8; gk++) begin : gen_at
        assign a_terms[gk] = rd_acmd_oh[gk] & abstract_cmd[gk][BIT_IDX];
      end
      wire lo_or = (rd_whereto & whereto_word[BIT_IDX]) | (|d_terms) | (rd_flags & rdata[gb][gbit]);
      wire hi_or = (|p_terms) | (|a_terms);
      assign mux_b[gbit] = lo_or | hi_or;
    end
    logic hit_b;
    assign hit_b = rd_hit_any;
    assign rdata_d[8*gb +: 8] = hit_b ? mux_b : rdata_q[8*gb +: 8];
  end

  // Split abstract_cmd per word so ac_ar decode is narrow and parallel (H-PT1).
  wire is_acc_reg = (cmd_i.cmdtype == dm::AccessRegister);
  wire aar_lt_max = (32'(ac_ar.aarsize) < MaxAar);
  wire aar_bad    = !aar_lt_max || ac_ar.aarpostincrement;
  wire regno_rsvd = (ac_ar.regno[15:14] != '0);
  wire is_a0_gpr  = HasSndScratch && ac_ar.regno[12] && !ac_ar.regno[5] && (ac_ar.regno[4:0] == 5'd10);
  wire is_gpr_fpr = ac_ar.regno[12] && !is_a0_gpr;

  assign unsupported_command = !is_acc_reg ||
      (ac_ar.transfer ? (aar_lt_max ? regno_rsvd : 1'b1) : aar_bad);

  localparam logic [31:0] ACMD0_EBREAK  = dm::ebreak();
  localparam logic [31:0] ACMD0_ILLEGAL = dm::illegal();
  localparam logic [31:0] ACMD0_WR      = HasSndScratch ? dm::csrw(dm::CSR_DSCRATCH1, 5'd10) : dm::nop();
  localparam logic [31:0] ACMD0_RD      = HasSndScratch ? dm::csrw(dm::CSR_DSCRATCH1, LoadBaseAddr) : dm::nop();
  wire acmd0_sel_ebrk = !is_acc_reg || (ac_ar.transfer ? (!aar_lt_max || regno_rsvd) : aar_bad);
  wire acmd0_sel_wr   = is_acc_reg && aar_lt_max && ac_ar.transfer && !regno_rsvd && ac_ar.write;
  wire acmd0_sel_rd   = is_acc_reg && aar_lt_max && ac_ar.transfer && !regno_rsvd && !ac_ar.write;
  for (genvar gb = 0; gb < 4; gb++) begin : gen_acmd0_b
    logic se, sw, sr;
    assign se = acmd0_sel_ebrk;
    assign sw = acmd0_sel_wr;
    assign sr = acmd0_sel_rd;
    assign abstract_cmd[0][8*gb +: 8] = se ? ACMD0_EBREAK[8*gb +: 8] :
                                        sw ? ACMD0_WR[8*gb +: 8] :
                                        sr ? ACMD0_RD[8*gb +: 8] :
                                             ACMD0_ILLEGAL[8*gb +: 8];
  end
  assign abstract_cmd[0][63:32] = HasSndScratch ? dm::auipc(5'd10, '0) : dm::nop();
  assign abstract_cmd[1][31:0]  = HasSndScratch ? dm::srli(5'd10, 5'd10, 6'd12) : dm::nop();
  assign abstract_cmd[1][63:32] = HasSndScratch ? dm::slli(5'd10, 5'd10, 6'd12) : dm::nop();

  always_comb begin : p_acmd_w2
    abstract_cmd[2][31:0]  = dm::nop();
    abstract_cmd[2][63:32] = dm::nop();
    if (is_acc_reg && aar_lt_max && ac_ar.transfer && !regno_rsvd) begin
      if (ac_ar.write) begin
        if (is_gpr_fpr) begin
          abstract_cmd[2][31:0] = ac_ar.regno[5]
              ? dm::float_load(ac_ar.aarsize, ac_ar.regno[4:0], LoadBaseAddr, dm::DataAddr)
              : dm::load(ac_ar.aarsize, ac_ar.regno[4:0], LoadBaseAddr, dm::DataAddr);
        end else begin
          abstract_cmd[2][31:0]  = dm::csrw(dm::CSR_DSCRATCH0, 5'd8);
          abstract_cmd[2][63:32] = dm::load(ac_ar.aarsize, 5'd8, LoadBaseAddr, dm::DataAddr);
        end
      end else begin
        if (is_gpr_fpr) begin
          abstract_cmd[2][31:0] = ac_ar.regno[5]
              ? dm::float_store(ac_ar.aarsize, ac_ar.regno[4:0], LoadBaseAddr, dm::DataAddr)
              : dm::store(ac_ar.aarsize, ac_ar.regno[4:0], LoadBaseAddr, dm::DataAddr);
        end else begin
          abstract_cmd[2][31:0]  = dm::csrw(dm::CSR_DSCRATCH0, 5'd8);
          abstract_cmd[2][63:32] = is_a0_gpr
              ? dm::csrr(dm::CSR_DSCRATCH1, 5'd8)
              : dm::csrr(dm::csr_reg_t'(ac_ar.regno[11:0]), 5'd8);
        end
      end
    end
  end

  always_comb begin : p_acmd_w34
    abstract_cmd[3][31:0]  = dm::nop();
    abstract_cmd[3][63:32] = dm::nop();
    abstract_cmd[4][31:0]  = HasSndScratch ? dm::csrr(dm::CSR_DSCRATCH1, 5'd10) : dm::nop();
    abstract_cmd[4][63:32] = (is_acc_reg && ac_ar.postexec && !unsupported_command)
                             ? dm::nop() : dm::ebreak();
    abstract_cmd[7:5]      = '0;
    if (is_acc_reg && aar_lt_max && ac_ar.transfer && !regno_rsvd && !is_gpr_fpr) begin
      if (ac_ar.write) begin
        abstract_cmd[3][31:0]  = is_a0_gpr
            ? dm::csrw(dm::CSR_DSCRATCH1, 5'd8)
            : dm::csrw(dm::csr_reg_t'(ac_ar.regno[11:0]), 5'd8);
        abstract_cmd[3][63:32] = dm::csrr(dm::CSR_DSCRATCH0, 5'd8);
      end else begin
        abstract_cmd[3][31:0]  = dm::store(ac_ar.aarsize, 5'd8, LoadBaseAddr, dm::DataAddr);
        abstract_cmd[3][63:32] = dm::csrr(dm::CSR_DSCRATCH0, 5'd8);
      end
    end
  end

  logic [63:0] rom_addr;
  assign rom_addr = 64'(addr_q);

  // Depending on whether the debug module is located
  // at the zero page we can instantiate a simplified version
  // which only requires one scratch register per hart.
  // For all other cases we need to set aside
  // two registers per hart, hence we also need
  // two scratch registers.
  if (HasSndScratch) begin : gen_rom_snd_scratch
    debug_rom i_debug_rom (
      .clk_i,
      .req_i  ( req_q ),
      .addr_i  ( rom_addr  ),
      .rdata_o ( rom_rdata )
    );
  end else begin : gen_rom_one_scratch
    // It uses the zero register (`x0`) as the base
    // for its loads. The zero register does not need to
    // be saved.
    debug_rom_one_scratch i_debug_rom (
      .clk_i,
      .req_i  ( req_q ),
      .addr_i  ( rom_addr  ),
      .rdata_o ( rom_rdata )
    );
  end

  // ROM starts at the HaltAddress of the core e.g.: it immediately jumps to
  // the ROM base address
  assign fwd_rom_d = logic'(addr_q[DbgAddressBits-1:0] >= dm::HaltAddress[DbgAddressBits-1:0]);

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_ctrl_regs
    if (!rst_ni) begin
      fwd_rom_q       <= 1'b0;
      state_q         <= Idle;
      word_enable32_q <= 1'b0;
    end else begin
      fwd_rom_q       <= fwd_rom_d;
      state_q         <= state_d;
      word_enable32_q <= addr_q[2];
    end
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin : p_rdata_regs
    if (!rst_ni) rdata_q <= '0;
    else         rdata_q <= rdata_d;
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      halted_q   <= 1'b0;
      resuming_q <= 1'b0;
    end else begin
      halted_q   <= SelectableHarts & halted_d;
      resuming_q <= SelectableHarts & resuming_d;
    end
  end

endmodule : dm_mem
