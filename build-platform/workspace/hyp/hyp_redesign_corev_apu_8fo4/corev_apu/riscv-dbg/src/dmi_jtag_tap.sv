// hyp8 provenance: AS-IS (sv-timing emit at the 8-FO4 budget)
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
 * File:   dmi_jtag_tap.sv
 * Author: Florian Zaruba <zarubaf@iis.ee.ethz.ch>
 * Date:   19.7.2018
 *
 * Description: JTAG TAP for DMI (according to debug spec 0.13)
 *
 */

module dmi_jtag_tap #(
  parameter int unsigned IrLength = 5,
  // JTAG IDCODE Value
  parameter logic [31:0] IdcodeValue = 32'h00000001
  // xxxx             version
  // xxxxxxxxxxxxxxxx part number
  // xxxxxxxxxxx      manufacturer id
  // 1                required by standard
) (
  input  logic        tck_i,    // JTAG test clock pad
  input  logic        tms_i,    // JTAG test mode select pad
  input  logic        trst_ni,  // JTAG test reset pad
  input  logic        td_i,     // JTAG test data input pad
  output logic        td_o,     // JTAG test data output pad
  output logic        tdo_oe_o, // Data out output enable
  input  logic        testmode_i,
  output logic        test_logic_reset_o,
  output logic        shift_dr_o,
  output logic        update_dr_o,
  output logic        capture_dr_o,

  // we want to access DMI register
  output logic        dmi_access_o,
  // JTAG is interested in writing the DTM CSR register
  output logic        dtmcs_select_o,
  // clear error state
  output logic        dmi_reset_o,
  input  logic [1:0]  dmi_error_i,
  // test data to submodule
  output logic        dmi_tdi_o,
  // test data in from submodule
  input  logic        dmi_tdo_i
);

  // to submodule
  

  // BEGIN sv-timing auto-correct (balance_mux rewrite)
// ----------------------------------------------------------------
// sv-timing: always_ff factorize  (clock-aware ParallelScratch)
// timing-basis: S(s)=max producer C; C(s)=S(s)+L(s); M=max C;
//   N=ceil(M/B) cycles of posedge tck_i  period_ns=0.200000  B=8.000 FO4
// module=dmi_jtag_tap  region=5744  makespan=3.500 FO4  cycle_count=1  deps=0  procedural_ok=true
// OpenSTA (review-only seeds — not set_max_delay):
//   create_clock -name tck_i -period 0.200000 [get_ports tck_i]
// order expect: jtag_ir_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from tck_i -to jtag_ir_q
// order expect: jtag_ir_shift_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from tck_i -to jtag_ir_shift_q
// --- factor stage 1/1  capture on posedge tck_i ---
// always_ff @(posedge tck_i or negedge trst_ni) begin
//   if (!trst_ni) begin /* reset */ end else begin
//     jtag_ir_q <= …; // sv-timing: cycle 1/1 on tck_i
//     jtag_ir_shift_q <= …; // sv-timing: cycle 1/1 on tck_i
//     /* node20808 c=3.50 slack=0.00 */
//     /* node20809 c=3.50 slack=0.00 */
//     /* node20810 c=3.50 slack=0.00 */
//     /* node20811 c=3.50 slack=0.00 */
//   end
// end
// ----------------------------------------------------------------
// ----------------------------------------------------------------
// sv-timing: always_ff factorize  (clock-aware ParallelScratch)
// timing-basis: S(s)=max producer C; C(s)=S(s)+L(s); M=max C;
//   N=ceil(M/B) cycles of posedge tck_n  period_ns=0.200000  B=8.000 FO4
// module=dmi_jtag_tap  region=5749  makespan=3.500 FO4  cycle_count=1  deps=0  procedural_ok=true
// OpenSTA (review-only seeds — not set_max_delay):
//   create_clock -name tck_n -period 0.200000 [get_ports tck_n]
// order expect: td_o  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from tck_n -to td_o
// order expect: tdo_oe_o  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from tck_n -to tdo_oe_o
// --- factor stage 1/1  capture on posedge tck_n ---
// always_ff @(posedge tck_n or negedge trst_ni) begin
//   if (!trst_ni) begin /* reset */ end else begin
//     td_o <= …; // sv-timing: cycle 1/1 on tck_n
//     tdo_oe_o <= …; // sv-timing: cycle 1/1 on tck_n
//     /* node20839 c=3.50 slack=0.00 */
//     /* node20840 c=3.50 slack=0.00 */
//     /* node20841 c=3.50 slack=0.00 */
//     /* node20842 c=3.50 slack=0.00 */
//   end
// end
// ----------------------------------------------------------------
// ----------------------------------------------------------------
// sv-timing: always_ff factorize  (clock-aware ParallelScratch)
// timing-basis: S(s)=max producer C; C(s)=S(s)+L(s); M=max C;
//   N=ceil(M/B) cycles of posedge tck_i  period_ns=0.200000  B=8.000 FO4
// module=dmi_jtag_tap  region=5751  makespan=3.500 FO4  cycle_count=1  deps=0  procedural_ok=true
// OpenSTA (review-only seeds — not set_max_delay):
//   create_clock -name tck_i -period 0.200000 [get_ports tck_i]
// order expect: bypass_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from tck_i -to bypass_q
// order expect: dtmcs_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from tck_i -to dtmcs_q
// order expect: idcode_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from tck_i -to idcode_q
// order expect: tap_state_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from tck_i -to tap_state_q
// --- factor stage 1/1  capture on posedge tck_i ---
// always_ff @(posedge tck_i or negedge trst_ni) begin
//   if (!trst_ni) begin /* reset */ end else begin
//     bypass_q <= …; // sv-timing: cycle 1/1 on tck_i
//     dtmcs_q <= …; // sv-timing: cycle 1/1 on tck_i
//     idcode_q <= …; // sv-timing: cycle 1/1 on tck_i
//     tap_state_q <= …; // sv-timing: cycle 1/1 on tck_i
//     /* node20873 c=3.50 slack=0.00 */
//     /* node20874 c=3.50 slack=0.00 */
//     /* node20875 c=3.50 slack=0.00 */
//     /* node20876 c=3.50 slack=0.00 */
//     /* node20877 c=3.50 slack=0.00 */
//     /* node20878 c=3.50 slack=0.00 */
//     /* node20879 c=3.50 slack=0.00 */
//     /* node20880 c=3.50 slack=0.00 */
//   end
// end
// ----------------------------------------------------------------
  // END sv-timing auto-correct (balance_mux rewrite)
assign dmi_tdi_o = td_i;

  typedef enum logic [3:0] {
    TestLogicReset, RunTestIdle, SelectDrScan,
    CaptureDr, ShiftDr, Exit1Dr, PauseDr, Exit2Dr,
    UpdateDr, SelectIrScan, CaptureIr, ShiftIr,
    Exit1Ir, PauseIr, Exit2Ir, UpdateIr
  } tap_state_e;

  tap_state_e tap_state_q, tap_state_d;

  typedef enum logic [IrLength-1:0] {
    BYPASS0   = 'h0,
    IDCODE    = 'h1,
    DTMCSR    = 'h10,
    DMIACCESS = 'h11,
    BYPASS1   = 'h1f
  } ir_reg_e;

  typedef struct packed {
    logic [31:18] zero1;
    logic         dmihardreset;
    logic         dmireset;
    logic         zero0;
    logic [14:12] idle;
    logic [11:10] dmistat;
    logic [9:4]   abits;
    logic [3:0]   version;
  } dtmcs_t;

  // ----------------
  // IR logic
  // ----------------

  // shift register
  logic [IrLength-1:0]  jtag_ir_shift_d, jtag_ir_shift_q;
  // IR register -> this gets captured from shift register upon update_ir
  ir_reg_e              jtag_ir_d, jtag_ir_q;
  logic capture_ir, shift_ir, update_ir; // pause_ir

  always_comb begin : p_jtag
    jtag_ir_shift_d = jtag_ir_shift_q;
    jtag_ir_d       = jtag_ir_q;

    // IR shift register
    if (shift_ir) begin
      jtag_ir_shift_d = {td_i, jtag_ir_shift_q[IrLength-1:1]};
    end

    // capture IR register
    if (capture_ir) begin
      jtag_ir_shift_d =  IrLength'(4'b0101);
    end

    // update IR register
    if (update_ir) begin
      jtag_ir_d = ir_reg_e'(jtag_ir_shift_q);
    end

    // synchronous test-logic reset
    if (test_logic_reset_o) begin
      jtag_ir_shift_d = '0;
      jtag_ir_d       = IDCODE;
    end
  end

  always_ff @(posedge tck_i, negedge trst_ni) begin : p_jtag_ir_reg
    if (!trst_ni) begin
      jtag_ir_shift_q <= '0;
      jtag_ir_q       <= IDCODE;
    end else begin
      jtag_ir_shift_q <= jtag_ir_shift_d;
      jtag_ir_q       <= jtag_ir_d;
    end
  end

  // ----------------
  // TAP DR Regs
  // ----------------
  // - Bypass
  // - IDCODE
  // - DTM CS
  logic [31:0] idcode_d, idcode_q;
  logic        idcode_select;
  logic        bypass_select;
  dtmcs_t      dtmcs_d, dtmcs_q;
  logic        bypass_d, bypass_q;  // this is a 1-bit register

  assign dmi_reset_o = dtmcs_q.dmireset;

  // ----------------
  // Data reg select (standalone 1-bit decodes avoid procedural bundle broadcast)
  // ----------------
  assign idcode_select  = (jtag_ir_q == IDCODE);
  assign dtmcs_select_o = (jtag_ir_q == DTMCSR);
  assign dmi_access_o   = (jtag_ir_q == DMIACCESS);
  assign bypass_select  = !(jtag_ir_q inside {IDCODE, DTMCSR, DMIACCESS});

  wire [31:0] idcode_shr = {td_i, 31'(idcode_q >> 1)};
  wire [31:0] dtmcs_shr  = {td_i, 31'(dtmcs_q >> 1)};
  wire dtmcs_t dtmcs_cap = '{
      zero1        : '0,
      dmihardreset : 1'b0,
      dmireset     : 1'b0,
      zero0        : '0,
      idle         : 3'd1,
      dmistat      : dmi_error_i,
      abits        : 6'd7,
      version      : 4'd1
  };
  wire [31:0] dtmcs_cap_bits = dtmcs_cap;
  logic [31:0] dtmcs_next_bits;

  for (genvar gb = 0; gb < 4; gb++) begin : gen_tap_dr_slices
    logic id_cap_b, id_shf_b, dtm_cap_b, dtm_shf_b;
    assign id_cap_b  = test_logic_reset_o || (capture_dr_o && idcode_select);
    assign id_shf_b  = !test_logic_reset_o && shift_dr_o && idcode_select;
    assign dtm_cap_b = capture_dr_o && !shift_dr_o && dtmcs_select_o;
    assign dtm_shf_b = shift_dr_o && dtmcs_select_o;
    assign idcode_d[8*gb +: 8] = id_cap_b ? IdcodeValue[8*gb +: 8] :
                                 id_shf_b ? idcode_shr[8*gb +: 8]  :
                                            idcode_q[8*gb +: 8];
    assign dtmcs_next_bits[8*gb +: 8] = dtm_shf_b ? dtmcs_shr[8*gb +: 8] :
                                        dtm_cap_b ? dtmcs_cap_bits[8*gb +: 8] :
                                                    dtmcs_q[8*gb +: 8];
  end
  assign dtmcs_d = dtmcs_t'(dtmcs_next_bits);

  always_comb begin
    bypass_d = bypass_q;
    if (capture_dr_o && bypass_select) bypass_d = 1'b0;
    if (shift_dr_o && bypass_select)   bypass_d = td_i;
    if (test_logic_reset_o)            bypass_d = 1'b0;
  end

  // ----------------
  // Output select
  // ----------------
  logic tdo_mux;

  always_comb begin : p_out_sel
    // we are shifting out the IR register
    if (shift_ir) begin
      tdo_mux = jtag_ir_shift_q[0];
    // here we are shifting the DR register
    end else begin
      unique case (jtag_ir_q)
        IDCODE:         tdo_mux = idcode_q[0];     // Reading ID code
        DTMCSR:         tdo_mux = dtmcs_q.version[0];
        DMIACCESS:      tdo_mux = dmi_tdo_i;       // Read from DMI TDO
        default:        tdo_mux = bypass_q;      // BYPASS instruction
      endcase
    end
  end

  // ----------------
  // DFT
  // ----------------
  logic tck_n, tck_ni;

  cluster_clock_inverter i_tck_inv (
    .clk_i ( tck_i  ),
    .clk_o ( tck_ni )
  );

  pulp_clock_mux2 i_dft_tck_mux (
    .clk0_i    ( tck_ni     ),
    .clk1_i    ( tck_i      ), // bypass the inverted clock for testing
    .clk_sel_i ( testmode_i ),
    .clk_o     ( tck_n      )
  );

  // TDO changes state at negative edge of TCK
  always_ff @(posedge tck_n, negedge trst_ni) begin : p_tdo_regs
    if (!trst_ni) begin
      td_o     <= 1'b0;
      tdo_oe_o <= 1'b0;
    end else begin
      td_o     <= tdo_mux;
      tdo_oe_o <= (shift_ir | shift_dr_o);
    end
  end
  // ----------------
  // TAP FSM
  // ----------------
  // Determination of next state; purely combinatorial
  always_comb begin : p_tap_fsm

    test_logic_reset_o = 1'b0;

    capture_dr_o       = 1'b0;
    shift_dr_o         = 1'b0;
    update_dr_o        = 1'b0;

    capture_ir         = 1'b0;
    shift_ir           = 1'b0;
    // pause_ir           = 1'b0; unused
    update_ir          = 1'b0;

    unique case (tap_state_q)
      TestLogicReset: begin
        tap_state_d = (tms_i) ? TestLogicReset : RunTestIdle;
        test_logic_reset_o = 1'b1;
      end
      RunTestIdle: begin
        tap_state_d = (tms_i) ? SelectDrScan : RunTestIdle;
      end
      // DR Path
      SelectDrScan: begin
        tap_state_d = (tms_i) ? SelectIrScan : CaptureDr;
      end
      CaptureDr: begin
        capture_dr_o = 1'b1;
        tap_state_d = (tms_i) ? Exit1Dr : ShiftDr;
      end
      ShiftDr: begin
        shift_dr_o = 1'b1;
        tap_state_d = (tms_i) ? Exit1Dr : ShiftDr;
      end
      Exit1Dr: begin
        tap_state_d = (tms_i) ? UpdateDr : PauseDr;
      end
      PauseDr: begin
        tap_state_d = (tms_i) ? Exit2Dr : PauseDr;
      end
      Exit2Dr: begin
        tap_state_d = (tms_i) ? UpdateDr : ShiftDr;
      end
      UpdateDr: begin
        update_dr_o = 1'b1;
        tap_state_d = (tms_i) ? SelectDrScan : RunTestIdle;
      end
      // IR Path
      SelectIrScan: begin
        tap_state_d = (tms_i) ? TestLogicReset : CaptureIr;
      end
      // In this controller state, the shift register bank in the
      // Instruction Register parallel loads a pattern of fixed values on
      // the rising edge of TCK. The last two significant bits must always
      // be "01".
      CaptureIr: begin
        capture_ir = 1'b1;
        tap_state_d = (tms_i) ? Exit1Ir : ShiftIr;
      end
      // In this controller state, the instruction register gets connected
      // between TDI and TDO, and the captured pattern gets shifted on
      // each rising edge of TCK. The instruction available on the TDI
      // pin is also shifted in to the instruction register.
      ShiftIr: begin
        shift_ir = 1'b1;
        tap_state_d = (tms_i) ? Exit1Ir : ShiftIr;
      end
      Exit1Ir: begin
        tap_state_d = (tms_i) ? UpdateIr : PauseIr;
      end
      PauseIr: begin
        // pause_ir = 1'b1; // unused
        tap_state_d = (tms_i) ? Exit2Ir : PauseIr;
      end
      Exit2Ir: begin
        tap_state_d = (tms_i) ? UpdateIr : ShiftIr;
      end
      // In this controller state, the instruction in the instruction
      // shift register is latched to the latch bank of the Instruction
      // Register on every falling edge of TCK. This instruction becomes
      // the current instruction once it is latched.
      UpdateIr: begin
        update_ir = 1'b1;
        tap_state_d = (tms_i) ? SelectDrScan : RunTestIdle;
      end
      default: ; // can't actually happen since case is full
    endcase
  end

  always_ff @(posedge tck_i or negedge trst_ni) begin : p_tap_state_ff
    if (!trst_ni) tap_state_q <= RunTestIdle;
    else          tap_state_q <= tap_state_d;
  end
  always_ff @(posedge tck_i or negedge trst_ni) begin : p_idcode_ff
    if (!trst_ni) idcode_q <= IdcodeValue;
    else          idcode_q <= idcode_d;
  end
  always_ff @(posedge tck_i or negedge trst_ni) begin : p_bypass_ff
    if (!trst_ni) bypass_q <= 1'b0;
    else          bypass_q <= bypass_d;
  end
  always_ff @(posedge tck_i or negedge trst_ni) begin : p_dtmcs_ff
    if (!trst_ni) dtmcs_q <= '0;
    else          dtmcs_q <= dtmcs_d;
  end

endmodule : dmi_jtag_tap
