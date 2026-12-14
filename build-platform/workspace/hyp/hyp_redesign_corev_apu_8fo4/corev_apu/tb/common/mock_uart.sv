// Copyright 2018 ETH Zurich and University of Bologna.
// Copyright and related rights are licensed under the Solderpad Hardware
// License, Version 0.51 (the "License"); you may not use this file except in
// compliance with the License.  You may obtain a copy of the License at
// http://solderpad.org/licenses/SHL-0.51. Unless required by applicable law
// or agreed to in writing, software, hardware and materials distributed under
// this License is distributed on an "AS IS" BASIS, WITHOUT WARRANTIES OR
// CONDITIONS OF ANY KIND, either express or implied. See the License for the
// specific language governing permissions and limitations under the License.
//
// Author: Florian Zaruba, ETH Zurich
// Date: 28/09/2018
// Description: Mock replacement for UART in testbench (not synthesizable!)
// Modified 2026 Etienne Cimon: opt-in Hyp8 snapshot console.

module mock_uart (
`ifdef G6LC_SIM_SNAPSHOT
    output logic          rx_irq_o,
`endif
    input  logic          clk_i,
    input  logic          rst_ni,
    input  logic          penable_i,
    input  logic          pwrite_i,
    input  logic [31:0]   paddr_i,
    input  logic          psel_i,
    input  logic [31:0]   pwdata_i,
    output logic [31:0]   prdata_o,
    output logic          pready_o,
    output logic          pslverr_o
);
    localparam RBR = 0;
    localparam THR = 0;
    localparam IER = 1;
    localparam IIR = 2;
    localparam FCR = 2;
    localparam LCR = 3;
    localparam MCR = 4;
    localparam LSR = 5;
    localparam MSR = 6;
    localparam SCR = 7;
    localparam DLL = 0;
    localparam DLM = 1;

    localparam THRE = 5; // transmit holding register empty
    localparam TEMT = 6; // transmit holding register empty

    byte lcr;
    byte dlm;
    byte dll;
    byte mcr;
    byte lsr;
    byte ier;
    byte msr;
    byte scr;
    logic fifo_enabled;

    assign pready_o = 1'b1;
    assign pslverr_o = 1'b0;

`ifdef G6LC_SIM_SNAPSHOT
    //pragma translate_off
    import "DPI-C" function int g6lc_console_read();
    import "DPI-C" function void g6lc_console_write(input byte ch);
    logic [7:0] poll_q, rx_q;
    logic rx_valid_q, thre_pending_q;
    wire rx_pending = rx_valid_q && ier[0];
    assign rx_irq_o = rx_pending || (thre_pending_q && ier[1]);
    // Empty transmitter: signal once on enable and after each THR write.
    always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni) thre_pending_q <= 1'b0;
        else if (psel_i && penable_i) begin
            if (pwrite_i && !lcr[7] && paddr_i[4:2] == 1 && !ier[1])
                thre_pending_q <= pwdata_i[1];
            if (pwrite_i && !lcr[7] && paddr_i[4:2] == 0)
                thre_pending_q <= 1'b1;
            if (!pwrite_i && paddr_i[4:2] == 2 && !rx_pending)
                thre_pending_q <= 1'b0;
        end
    end
    always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni) begin
            poll_q <= '0;
            rx_valid_q <= 1'b0;
            rx_q <= '0;
        end else if (rx_valid_q) begin
            if (psel_i && penable_i &&
                ((!pwrite_i && !lcr[7] && paddr_i[4:2] == 0) ||
                 (pwrite_i && paddr_i[4:2] == 2 && pwdata_i[1])))
                rx_valid_q <= 1'b0;
        end else begin
            poll_q <= poll_q + 1'b1;
            if (&poll_q) begin
                int ch;
                ch = g6lc_console_read();
                rx_valid_q <= ch >= 0;
                rx_q <= ch[7:0];
            end
        end
    end
    //pragma translate_on
`endif

    function void uart_tx(byte ch);
`ifdef G6LC_SIM_SNAPSHOT
        g6lc_console_write(ch);
`else
        $write("%c", ch);
`endif
    endfunction : uart_tx

/* verilator lint_off WIDTHTRUNC */
/* verilator lint_off WIDTHEXPAND */
/* verilator lint_off WIDTHCONCAT */

    always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni) begin
            lcr <= 0;
            dlm <= 0;
            dll <= 0;
            mcr <= 0;
            lsr <= 0;
            ier <= 0;
            msr <= 0;
            scr <= 0;
            fifo_enabled <= 1'b0;
        end else begin
            if (psel_i & penable_i & pwrite_i) begin
                case ((paddr_i >> 'h2) & 'h7)
                    THR: begin
                        if (lcr & 'h80) dll <= byte'(pwdata_i[7:0]);
                        else uart_tx(byte'(pwdata_i[7:0]));
                    end
                    IER: begin
                        if (lcr & 'h80) dlm <= byte'(pwdata_i[7:0]);
                        else ier <= byte'(pwdata_i[7:0] & 'hF);
                    end
                    FCR: begin
                        if (pwdata_i[0]) fifo_enabled <= 1'b1;
                        else fifo_enabled <= 1'b0;
                    end
                    LCR: lcr <= byte'(pwdata_i[7:0]);
                    MCR: mcr <= byte'(pwdata_i[7:0] & 'h1F);
                    LSR: lsr <= byte'(pwdata_i[7:0]);
                    MSR: msr <= byte'(pwdata_i[7:0]);
                    SCR: scr <= byte'(pwdata_i[7:0]);
                    default:;
                endcase
            end
        end
    end

    always_comb begin
        prdata_o = '0;
        if (psel_i & penable_i & ~pwrite_i) begin
            case ((paddr_i >> 'h2) & 'h7)
                THR: begin
                    if (lcr & 'h80) prdata_o = {24'b0, dll};
`ifdef G6LC_SIM_SNAPSHOT
                    else if (rx_valid_q) prdata_o[7:0] = rx_q;
`endif
                end
                IER: begin
                    if (lcr & 'h80) prdata_o = {24'b0, dlm};
                    else prdata_o = {24'b0, ier};
                end
                IIR: begin
                    if (fifo_enabled) prdata_o = {24'b0, 8'hc0};
                    else prdata_o = {24'b0, 8'b0};
`ifdef G6LC_SIM_SNAPSHOT
                    prdata_o[3:0] = rx_pending ? 4'h4 : (rx_irq_o ? 4'h2 : 4'h1);
`endif
                end
                LCR: prdata_o = {24'b0, lcr};
                MCR: prdata_o = {24'b0, mcr};
                LSR: prdata_o = {24'b0, (lsr | (1 << THRE) | (1 << TEMT))};
                MSR: prdata_o = {24'b0, msr};
                SCR: prdata_o = {24'b0, scr};
                default:;
            endcase
`ifdef G6LC_SIM_SNAPSHOT
            if (paddr_i[4:2] == 5) prdata_o[0] = rx_valid_q;
`endif
        end
    end

/* verilator lint_on WIDTHTRUNC */
/* verilator lint_on WIDTHEXPAND */
/* verilator lint_on WIDTHCONCAT */

endmodule
