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
* File:   axi_riscv_debug_module.sv
* Author: Florian Zaruba <zarubaf@iis.ee.ethz.ch>
* Date:   19.7.2018
*
* Description: JTAG DMI (debug module interface)
*
*/

module dmi_jtag #(
  parameter logic [31:0] IdcodeValue = 32'h00000001
) (
  input  logic         clk_i,      // DMI Clock
  input  logic         rst_ni,     // Asynchronous reset active low
  input  logic         testmode_i,

  output logic         dmi_rst_no, // hard reset
  output dm::dmi_req_t dmi_req_o,
  output logic         dmi_req_valid_o,
  input  logic         dmi_req_ready_i,

  input dm::dmi_resp_t dmi_resp_i,
  output logic         dmi_resp_ready_o,
  input  logic         dmi_resp_valid_i,

  input  logic         tck_i,    // JTAG test clock pad
  input  logic         tms_i,    // JTAG test mode select pad
  input  logic         trst_ni,  // JTAG test reset pad
  input  logic         td_i,     // JTAG test data input pad
  output logic         td_o,     // JTAG test data output pad
  output logic         tdo_oe_o  // Data out output enable
);
  

  // BEGIN sv-timing auto-correct (balance_mux rewrite)
// ----------------------------------------------------------------
// sv-timing: always_ff factorize  (clock-aware ParallelScratch)
// timing-basis: S(s)=max producer C; C(s)=S(s)+L(s); M=max C;
//   N=ceil(M/B) cycles of posedge tck_i  period_ns=0.200000  B=8.000 FO4
// module=dmi_jtag  region=5741  makespan=3.500 FO4  cycle_count=1  deps=0  procedural_ok=true
// OpenSTA (review-only seeds — not set_max_delay):
//   create_clock -name tck_i -period 0.200000 [get_ports tck_i]
// order expect: address_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from tck_i -to address_q
// order expect: data_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from tck_i -to data_q
// order expect: dr_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from tck_i -to dr_q
// order expect: error_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from tck_i -to error_q
// order expect: state_q  ready_cycle=1  ready_fo4=3.500  OpenSTA: report_timing -from tck_i -to state_q
// --- factor stage 1/1  capture on posedge tck_i ---
// always_ff @(posedge tck_i or negedge trst_ni) begin
//   if (!trst_ni) begin /* reset */ end else begin
//     address_q <= …; // sv-timing: cycle 1/1 on tck_i
//     data_q <= …; // sv-timing: cycle 1/1 on tck_i
//     dr_q <= …; // sv-timing: cycle 1/1 on tck_i
//     error_q <= …; // sv-timing: cycle 1/1 on tck_i
//     state_q <= …; // sv-timing: cycle 1/1 on tck_i
//     /* node20790 c=3.50 slack=0.00 */
//     /* node20791 c=3.50 slack=0.00 */
//     /* node20792 c=3.50 slack=0.00 */
//     /* node20793 c=3.50 slack=0.00 */
//     /* node20794 c=3.50 slack=0.00 */
//     /* node20795 c=3.50 slack=0.00 */
//     /* node20796 c=3.50 slack=0.00 */
//     /* node20797 c=3.50 slack=0.00 */
//     /* node20798 c=3.50 slack=0.00 */
//     /* node20799 c=3.50 slack=0.00 */
//   end
// end
// ----------------------------------------------------------------
  // END sv-timing auto-correct (balance_mux rewrite)
assign       dmi_rst_no = rst_ni;

  logic        test_logic_reset;
  logic        shift_dr;
  logic        update_dr;
  logic        capture_dr;
  logic        dmi_access;
  logic        dtmcs_select;
  logic        dmi_reset;
  logic        dmi_tdi;
  logic        dmi_tdo;

  dm::dmi_req_t  dmi_req;
  logic          dmi_req_ready;
  logic          dmi_req_valid;

  dm::dmi_resp_t dmi_resp;
  logic          dmi_resp_valid;
  logic          dmi_resp_ready;

  typedef struct packed {
    logic [6:0]  address;
    logic [31:0] data;
    logic [1:0]  op;
  } dmi_t;

  typedef enum logic [1:0] {
    DMINoError = 2'h0, DMIReservedError = 2'h1,
    DMIOPFailed = 2'h2, DMIBusy = 2'h3
  } dmi_error_e;

  typedef enum logic [2:0] { Idle, Read, WaitReadValid, Write, WaitWriteValid } state_e;
  state_e state_d, state_q;

  logic [$bits(dmi_t)-1:0] dr_d, dr_q;
  logic [6:0] address_d, address_q;
  logic [31:0] data_d, data_q;

  dmi_t  dmi;
  assign dmi          = dmi_t'(dr_q);
  assign dmi_req.addr = address_q;
  assign dmi_req.data = data_q;
  assign dmi_req.op   = (state_q == Write) ? dm::DTM_WRITE : dm::DTM_READ;
  // we'will always be ready to accept the data we requested
  assign dmi_resp_ready = 1'b1;

  logic error_dmi_busy;
  dmi_error_e error_d, error_q;

  wire idle_take = (state_q == Idle) && dmi_access && update_dr && (error_q == DMINoError);
  wire rvalid_take = (state_q == WaitReadValid) && dmi_resp_valid;

  assign address_d     = idle_take ? dmi.address : address_q;
  assign dmi_req_valid = (state_q == Read) || (state_q == Write);

  for (genvar gb = 0; gb < 4; gb++) begin : gen_data_slices
    logic it_b, rv_b;
    assign it_b = idle_take;
    assign rv_b = rvalid_take;
    assign data_d[8*gb +: 8] = it_b ? dmi.data[8*gb +: 8] :
                               rv_b ? dmi_resp.data[8*gb +: 8] :
                                      data_q[8*gb +: 8];
  end

  always_comb begin : p_fsm
    state_d = state_q;
    unique case (state_q)
      Idle: begin
        if (idle_take) begin
          if (dm::dtm_op_e'(dmi.op) == dm::DTM_READ)       state_d = Read;
          else if (dm::dtm_op_e'(dmi.op) == dm::DTM_WRITE) state_d = Write;
        end
      end
      Read:           if (dmi_req_ready)  state_d = WaitReadValid;
      WaitReadValid:  if (dmi_resp_valid) state_d = Idle;
      Write:          if (dmi_req_ready)  state_d = WaitWriteValid;
      WaitWriteValid: if (dmi_resp_valid) state_d = Idle;
      default:        if (dmi_resp_valid) state_d = Idle;
    endcase
  end

  assign error_dmi_busy = (update_dr && (state_q != Idle)) ||
                          (capture_dr && (state_q inside {Read, WaitReadValid}));
  always_comb begin : p_err
    error_d = error_q;
    if (error_dmi_busy)                        error_d = DMIBusy;
    if (update_dr && dmi_reset && dtmcs_select) error_d = DMINoError;
  end

  // shift register
  assign dmi_tdo = dr_q[0];

  wire dr_cap_noerr = capture_dr && dmi_access && !shift_dr && !test_logic_reset &&
                      (error_q == DMINoError) && !error_dmi_busy;
  wire dr_cap_busy  = capture_dr && dmi_access && !shift_dr && !test_logic_reset &&
                      ((error_q == DMIBusy) || error_dmi_busy);
  wire dr_do_shift  = shift_dr && dmi_access && !test_logic_reset;
  wire [$bits(dmi_t)-1:0] dr_cap_val_ok   = {address_q, data_q, DMINoError};
  wire [$bits(dmi_t)-1:0] dr_cap_val_busy = {address_q, data_q, DMIBusy};
  wire [$bits(dmi_t)-1:0] dr_shift_val    = {dmi_tdi, dr_q[$bits(dr_q)-1:1]};

  for (genvar gc = 0; gc < ($bits(dmi_t) + 7) / 8; gc++) begin : gen_dr_slices
    localparam int unsigned LO = gc * 8;
    localparam int unsigned HI = ((LO + 7) < $bits(dmi_t)) ? (LO + 7) : ($bits(dmi_t) - 1);
    logic rst_b, sh_b, co_b, cb_b;
    assign rst_b = test_logic_reset;
    assign sh_b  = dr_do_shift;
    assign co_b  = dr_cap_noerr;
    assign cb_b  = dr_cap_busy;
    assign dr_d[HI:LO] = rst_b ? '0 :
                         sh_b  ? dr_shift_val[HI:LO] :
                         co_b  ? dr_cap_val_ok[HI:LO] :
                         cb_b  ? dr_cap_val_busy[HI:LO] :
                                 dr_q[HI:LO];
  end

  always_ff @(posedge tck_i or negedge trst_ni) begin : p_ctrl_regs
    if (!trst_ni) begin
      state_q   <= Idle;
      address_q <= '0;
      error_q   <= DMINoError;
    end else begin
      state_q   <= state_d;
      address_q <= address_d;
      error_q   <= error_d;
    end
  end

  always_ff @(posedge tck_i or negedge trst_ni) begin : p_data_regs
    if (!trst_ni) data_q <= '0;
    else          data_q <= data_d;
  end

  always_ff @(posedge tck_i or negedge trst_ni) begin : p_dr_regs
    if (!trst_ni) dr_q <= '0;
    else          dr_q <= dr_d;
  end

  // ---------
  // TAP
  // ---------
  dmi_jtag_tap #(
    .IrLength (5),
    .IdcodeValue(IdcodeValue)
  ) i_dmi_jtag_tap (
    .tck_i,
    .tms_i,
    .trst_ni,
    .td_i,
    .td_o,
    .tdo_oe_o,
    .testmode_i,
    .test_logic_reset_o ( test_logic_reset ),
    .shift_dr_o         ( shift_dr         ),
    .update_dr_o        ( update_dr        ),
    .capture_dr_o       ( capture_dr       ),
    .dmi_access_o       ( dmi_access       ),
    .dtmcs_select_o     ( dtmcs_select     ),
    .dmi_reset_o        ( dmi_reset        ),
    .dmi_error_i        ( error_q          ),
    .dmi_tdi_o          ( dmi_tdi          ),
    .dmi_tdo_i          ( dmi_tdo          )
  );

  // ---------
  // CDC
  // ---------
  dmi_cdc i_dmi_cdc (
    // JTAG side (master side)
    .tck_i,
    .trst_ni,
    .jtag_dmi_req_i    ( dmi_req          ),
    .jtag_dmi_ready_o  ( dmi_req_ready    ),
    .jtag_dmi_valid_i  ( dmi_req_valid    ),
    .jtag_dmi_resp_o   ( dmi_resp         ),
    .jtag_dmi_valid_o  ( dmi_resp_valid   ),
    .jtag_dmi_ready_i  ( dmi_resp_ready   ),
    // core side
    .clk_i,
    .rst_ni,
    .core_dmi_req_o    ( dmi_req_o        ),
    .core_dmi_valid_o  ( dmi_req_valid_o  ),
    .core_dmi_ready_i  ( dmi_req_ready_i  ),
    .core_dmi_resp_i   ( dmi_resp_i       ),
    .core_dmi_ready_o  ( dmi_resp_ready_o ),
    .core_dmi_valid_i  ( dmi_resp_valid_i )
  );

endmodule : dmi_jtag
