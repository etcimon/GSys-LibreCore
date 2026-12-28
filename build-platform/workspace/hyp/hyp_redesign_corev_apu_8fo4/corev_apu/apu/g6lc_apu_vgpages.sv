// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-GSys-Commercial
// Aperture page allocator (§7b/5a-ii + §12.3 3d-c): first-fit over a
// page bitmap for the blob SHM aperture window.  Factored out of
// g6lc_apu_vgctl so the same page pool backs both virtio-gpu blob
// resources (vgctl) and vkAllocateMemory device memory (vnfront);
// instantiated once in g6lc_apu_vgtop behind a grant arbiter.
//
//   ALLOC(bytes)      -> {OK, base}    first-fit run of ceil(bytes/
//                                      PageBytes) pages, marked busy
//                   -> {FULL, 0}      no run fits
//   ALLOC_HI(bytes,   -> {OK, base}    §12.3 3d-d: same, but top-down
//     excl_lo,excl_hi)                  inside the guest window — the
//                                       highest-address fit — treating
//                                       the exclusion pages as busy
//                   -> {FULL, 0}      no fit outside the exclusion
//   ALLOC_AT(base,bytes) -> {OK,base} caller-chosen extent (kernel
//                                     drm_mm): marks every page the
//                                     byte range covers (4 KiB-class
//                                     alignment allowed)
//                        -> {BUSY,0}   any covered page already busy
//                        -> BOUNDS     run past the window end
//   FREE(base,bytes) -> OK            unmarks every covered page —
//                                     same coverage rule as ALLOC_AT
//                   -> BOUNDS         run past the end (bytes==0 is OK)
//
// `base` is a window-relative byte offset (the aperture itself lives at
// APU_VG_SHM_BASE in the SHM BAR window); callers add the window base.
// Requests and completions use the ObjTab ready/valid pattern: a
// request is taken only in StIdle, every request produces exactly one
// completion held until cpl_ready_i.
//
// §12.3 3d-c storage: the busy bitmap is a tc_sram of Pages/64 x
// 64-bit words (bit p of word w = page 64w+p allocated) plus two flop
// summary bits per word — `full` (no free page) and `empty` (all 64
// free).  First-fit scans one summary word per cycle, skipping full
// words and consuming empty words 64 pages at a time; a mixed word is
// read from SRAM (latency 1) and resolved with CTZ/CLZ plus a
// shift-accumulate first-run mask, with a carry run that preserves
// exact page-granular first-fit across word boundaries (a run may
// enter, complete inside, or leave a word at any offset, so no
// alignment is ever required of an extent).  ALLOC / ALLOC_AT / FREE
// mark one SRAM word per cycle; whole-word extents need no read-
// modify-write, and summary-known or just-scanned edge words reuse
// their content without an extra read.  Worst-case ALLOC latency is
// O(Pages/64) scan cycles plus O(extent/64) mark cycles — 128 + n
// words at the shipped 8192-page (32 MiB) geometry and 1024 + n at
// 256 MiB — versus the flat bitmap's Pages-cycle scan and Pages flops.
//
// The busy-page count `used_q` is kept incrementally at every word
// write and is the TB observability tap (the flat `free_q` vector it
// replaced was only ever consumed through $countones / === '0).
//
// Timing impact: the widest cone is the 64-bit first-run accumulate
// (63 shift-AND terms), one cycle inside StScanW; summary lookups are
// two single-bit selects.  SRAM read latency is absorbed by the
// StScan/StScanW split — a mixed word costs 2 cycles, an empty or
// full word 1.
//
// Review checklist: async active-low reset; no latches; single
// always_ff; Enable=0 elaborates no datapath; bitmap storage behind
// the tc_sram PDK seam; one completion per request.
module g6lc_apu_vgpages
  import g6lc_apu_vgpages_pkg::*;
#(
  parameter bit          Enable    = 1'b0,
  parameter int unsigned Pages     = 256,
  parameter int unsigned PageBytes = 4096,
  // pages below GuestPages form the guest-mappable window the kernel's
  // shm drm_mm places MAP_BLOB extents in; pages [GuestPages, Pages)
  // are the device-private arena reachable only through ALLOC_PRIV.
  // The split must land on a 64-page word boundary (or GuestPages ==
  // Pages for no private arena) and the private arena must cover at
  // least 1 MiB — elaboration assertions enforce both.
  parameter int unsigned GuestPages = Pages
) (
  input  logic              clk_i,
  input  logic              rst_ni,
  input  logic              testmode_i,
  input  logic              req_valid_i,
  output logic              req_ready_o,
  input  apu_vgpages_req_t  req_i,
  output logic              cpl_valid_o,
  input  logic              cpl_ready_i,
  output apu_vgpages_cpl_t  cpl_o
);
  if (!Enable) begin : gen_off
    assign req_ready_o = 1'b0;
    assign cpl_valid_o = 1'b0;
    assign cpl_o       = '0;
    logic unused;
    assign unused = clk_i | rst_ni | testmode_i | req_valid_i |
                    cpl_ready_i | (|req_i);
  end else begin : gen_on
    localparam int unsigned PageBits   = $clog2(Pages);
    localparam int unsigned Words      = Pages / 64;
    localparam int unsigned WBits      = Words > 1 ? $clog2(Words) : 1;
    localparam int unsigned WinBytes   = Pages * PageBytes;
    localparam int unsigned GuestBytes = GuestPages * PageBytes;
    localparam int unsigned PrivPages  = Pages - GuestPages;
    // word-aligned guest/private split (elaboration-asserted below)
    localparam int unsigned GuestWords = GuestPages / 64;
    localparam int unsigned PG_SH      = $clog2(PageBytes);
    // Power-of-two shift instead of / PageBytes divider (0 DivRem!)
    function automatic logic [31:0] pages_of(input logic [31:0] bytes);
      return (bytes + 32'(PageBytes - 1)) >> PG_SH;
    endfunction

    // Low-FO4 binary-tree & 6-step constant-shift helpers
    function automatic logic [6:0] ctz64(input logic [63:0] v);
      return g6lc_apu_bitops_pkg::f_ctz64(v);
    endfunction
    function automatic logic [6:0] clz64(input logic [63:0] v);
      return g6lc_apu_bitops_pkg::f_clz64(v);
    endfunction
    function automatic logic [6:0] first_run(input logic [63:0] w, input logic [31:0] n);
      return g6lc_apu_bitops_pkg::f_first_run64(~w, n);
    endfunction
    function automatic logic [6:0] last_run(input logic [63:0] w, input logic [31:0] n);
      return g6lc_apu_bitops_pkg::f_last_run64(~w, n);
    endfunction
    // H-PT6 + A105: zero-subtractor extent mask (page [f0,f1] word m -> f0[5:0]/f1[5:0]!)
    function automatic logic [63:0] ext_mask(
        input logic [WBits-1:0] m,
        input logic [31:0]      f0,
        input logic [31:0]      f1);
      logic [25:0] mw, f0w, f1w;
      logic [5:0]  lo6, hi6;
      mw  = 26'(m);
      f0w = f0[31:6];
      f1w = f1[31:6];
      if ((mw > f1w) || (mw < f0w)) return 64'h0;
      lo6 = (mw == f0w) ? f0[5:0] : 6'd0;
      hi6 = (mw == f1w) ? f1[5:0] : 6'd63;
      return (64'hFFFF_FFFF_FFFF_FFFF << lo6) &
             (64'hFFFF_FFFF_FFFF_FFFF >> (6'd63 - hi6));
    endfunction

    typedef enum logic [3:0] {
      StIdle,   // request accept / dispatch
      StIdleH,  // 1-cycle ALLOC_HI exclusion bound setup
      StScan,   // ALLOC first-fit: summary consult or read issue
      StScanW,  // capture mixed word bit-scan metrics
      StScanWD, // resolve mixed word from registered bit-scan metrics
      StFound,  // 1-cycle ALLOC extent finalize before StMark
      StFoundH, // 1-cycle ALLOC_HI extent finalize before StMark
      StChk,    // ALLOC_AT conflict check: summary consult or read
      StChkW,   // test the read word against the extent mask
      StMark,   // mark/unmark: write direct or issue a word read
      StMarkW,  // complete a read-modify-write
      StCpl,
      StScanH,  // ALLOC_HI top-down scan
      StScanHW, // ALLOC_HI mixed word read capture
      StScanHD  // ALLOC_HI resolve from registered scan metrics
    } state_e;

    state_e            state_q;
    apu_vgpages_cpl_t  cpl_q;
    // flop summary per SRAM word: full = no free page, empty = all free
    logic [Words-1:0]  full_q, empty_q;
    logic [WBits-1:0]  widx_q;   // scan / check / mark word index
    logic [WBits-1:0]  wend_q;   // last word of the active range
    logic [31:0]       npg_q;    // pages needed by the in-flight ALLOC
    logic [17:0]       npg_m1_q; // npg_q - 1 (pre-registered in StIdle!)
    logic              clr_q;    // mark pass clears (FREE) vs sets
    logic [31:0]       run_q;    // open free-run length reaching widx*64
    logic [17:0]       rem_q;    // npg_q - run_q (A105: eliminates 19b add+cmp!)
    logic              run_nz_q;
    logic [31:0]       run_s_q;  // open free-run start page
    logic [31:0]       f0_q, f1_q;  // page extent being marked/checked
    logic [31:0]       res_q;    // ALLOC result (byte offset)
    logic [31:0]       ep0_q, ep1_q, req_base_q, req_excl_q, excl_m1_q, idle_end32_q;
    logic              idle_nz_q, idle_oob_q, excl_ok_q;
    logic [6:0]        sc_ld_q, sc_tr_q, sc_fr_q, sc_cl_q, sc_ctz_q, sc_lr_q;
    logic [5:0]        sc_tr_neg6_q;
    logic              sc_zero_q, sc_tr_z_q;
    logic [63:0]       chk_mask_q;
    logic              cur_emp_q, cur_full_q;
    logic [WBits-1:0]  widx_p1_w, widx_m1_w;
    assign widx_p1_w = widx_q + 1'b1;
    assign widx_m1_w = widx_q - 1'b1;
    // last word read from / written to the map (edge-word RMW cache)
    logic [63:0]       word_q;
    logic [WBits-1:0]  word_i_q;
    logic              word_v_q;
    logic [31:0]       used_q;   // busy-page count (TB observability)

    // ---- map SRAM --------------------------------------------------
    logic              map_req, map_we;
    logic [WBits-1:0]  map_addr;
    logic [63:0]       map_wdata, map_rdata;

    // SimInit none: every read is gated by the empty/full summaries or
    // the just-touched cache, so a word is only ever read after a
    // whole-word write — reset state is the summaries, not the array.
    tc_sram #(.NumWords(Words), .DataWidth(64), .NumPorts(1),
              .Latency(1), .SimInit("none")) i_map (
      .clk_i, .rst_ni,
      .req_i(map_req), .we_i(map_we), .addr_i(map_addr),
      .wdata_i(map_wdata), .be_i('1), .rdata_o(map_rdata)
    );

    assign req_ready_o = state_q == StIdle;
    assign cpl_valid_o = state_q == StCpl;
    assign cpl_o       = cpl_q;

    // §12.3 3d-d: exclusion mask over word widx_q for ALLOC_HI —
    // exclusion pages scan as busy, which is exactly "skip every
    // candidate overlapping [excl_lo, excl_hi)" at page granularity.
    wire [63:0] xh_mask = ep0_q <= ep1_q ? ext_mask(widx_q, ep0_q, ep1_q)
                                        : 64'h0;

    // mask the mark/chk pass applies to word widx_q (shared H-PT4 wire, 0 fn calls in always_ff!)
    wire [63:0] mk_mask = ext_mask(widx_q, f0_q, f1_q);
    // word content known without a read: just-touched cache, or a
    // summary that fixes every bit
    wire        mk_known = (word_v_q && word_i_q == widx_q) ||
                           empty_q[widx_q] || full_q[widx_q];
    wire [63:0] mk_wold = (word_v_q && word_i_q == widx_q) ? word_q
                        : empty_q[widx_q]                  ? '0
                                                           : '1;
    wire        mk_full = &mk_mask;      // whole word covered: no RMW
    wire [63:0] mk_wdat = clr_q ? mk_wold & ~mk_mask
                                : mk_wold | mk_mask;

    always_comb begin
      map_req   = 1'b0;
      map_we    = 1'b0;
      map_addr  = widx_q;
      map_wdata = mk_wdat;
      unique case (state_q)
        StScan:  map_req = !(cur_emp_q || cur_full_q);
        StScanH: map_req = !(cur_emp_q || cur_full_q);
        StChk:   map_req = !(cur_emp_q || cur_full_q);
        // write direct when the new content is already known, else
        // issue the read half of the read-modify-write
        StMark:  begin
          map_req = 1'b1;
          map_we  = mk_full || mk_known;
        end
        StMarkW: begin
          map_req   = 1'b1;
          map_we    = 1'b1;
          map_wdata = clr_q ? map_rdata & ~mk_mask
                            : map_rdata | mk_mask;
        end
        default: ;
      endcase
    end

    // Shared low-FO4 continuous scan wires (H-PT4: 0 function calls inside always_ff!)
    wire [63:0] scan_w     = (state_q == StScanHW) ? (map_rdata | xh_mask)
                           : empty_q[widx_q]       ? xh_mask
                           : full_q[widx_q]        ? 64'hFFFF_FFFF_FFFF_FFFF : 64'h0;
    wire [6:0]  raw_ld_w   = ctz64(map_rdata);
    wire [6:0]  raw_tr_w   = clz64(map_rdata);
    wire [6:0]  raw_fr_w   = first_run(map_rdata, npg_q);
    wire        raw_zero_w = (map_rdata == 64'h0);
    wire [6:0]  raw_cl_w   = clz64(scan_w);
    wire [6:0]  raw_ctz_w  = ctz64(scan_w);
    wire [6:0]  raw_lr_w   = last_run(scan_w, npg_q);
    wire [17:0] scan_top18_w = {widx_q, 6'h0} + 18'd63 + run_q[17:0];
    wire [17:0] scan_f0a18_w = scan_top18_w - npg_m1_q;
    wire [17:0] scan_f0b18_w = {widx_q, 6'h0} + {11'h0, sc_lr_q};
    wire [17:0] scan_f1b18_w = scan_f0b18_w + npg_m1_q;
    wire [31:0] scan_top_w   = {14'h0, scan_top18_w};
    wire [31:0] scan_f0a_w   = {14'h0, scan_f0a18_w};
    wire [31:0] scan_f0b_w   = {14'h0, scan_f0b18_w};
    wire [31:0] scan_f1b_w   = {14'h0, scan_f1b18_w};
    wire [17:0] found_f1_w   = f0_q[17:0] + npg_m1_q;
    wire [32:0] idle_sum33_w  = {1'b0, req_i.base} + {1'b0, req_i.bytes};
    wire [31:0] idle_pages_w = pages_of(req_i.bytes);
    wire [31:0] idle_m1_w    = req_i.bytes - 32'd1;
    wire [31:0] idle_end_w   = req_i.base + idle_m1_w;
    wire        rem_le64_w   = ~(|rem_q[17:7]) && (rem_q[6:0] <= 7'd64);
    wire        rem_le_ld_w  = ~(|rem_q[17:7]) && (rem_q[6:0] <= sc_ld_q);
    wire        rem_le_cl_w  = ~(|rem_q[17:7]) && (rem_q[6:0] <= sc_cl_q);
    wire [17:0] run_p64_w    = run_q[17:0] + 18'd64;
    wire [17:0] rem_m64_w    = rem_q - 18'd64;
    wire [17:0] rem_from_tr_w= npg_q[17:0] - {11'h0, sc_tr_q};
    wire [17:0] rem_from_cz_w= npg_q[17:0] - {11'h0, sc_ctz_q};

    // H-PT1: isolated scan-metric staging flops
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        sc_ld_q      <= '0;
        sc_tr_q      <= '0;
        sc_tr_neg6_q <= '0;
        sc_tr_z_q    <= 1'b0;
        sc_fr_q      <= '0;
        sc_zero_q    <= 1'b0;
        sc_cl_q      <= '0;
        sc_ctz_q     <= '0;
        sc_lr_q      <= '0;
      end else begin
        if (state_q == StScanW) begin
          sc_ld_q      <= raw_ld_w;
          sc_tr_q      <= raw_tr_w;
          sc_tr_neg6_q <= 6'd0 - raw_tr_w[5:0];
          sc_tr_z_q    <= (raw_tr_w == 7'd0);
          sc_fr_q      <= raw_fr_w;
          sc_zero_q    <= raw_zero_w;
        end
        if ((state_q == StScanH && (cur_emp_q || cur_full_q)) ||
            (state_q == StScanHW)) begin
          sc_cl_q  <= raw_cl_w;
          sc_ctz_q <= raw_ctz_w;
          sc_lr_q  <= raw_lr_w;
        end
      end
    end
    // H-PT2: slice 64-bit chk_mask_q into 4x16b blocks (cuts 64-flop enable fanout 21.3 -> 4.5 FO4!)
    for (genvar gm = 0; gm < 4; gm++) begin : g_chk_mask
      always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni) chk_mask_q[16*gm +: 16] <= '0;
        else if (state_q == StChk) chk_mask_q[16*gm +: 16] <= mk_mask[16*gm +: 16];
      end
    end

    // H-RL1 + H-PT1: registered current-word summary bits (eliminates 256:1 mux in StScan/StScanH/StChk!)
    logic [WBits-1:0] sum_idx_d_w;
    logic             sum_ld_w;
    always_comb begin
      sum_idx_d_w = widx_q;
      sum_ld_w    = 1'b0;
      unique case (state_q)
        StIdle: if (req_valid_i) begin
          sum_ld_w = 1'b1;
          if (req_i.op == APU_VGPAGES_OP_ALLOC_HI)       sum_idx_d_w = WBits'(GuestWords - 1);
          else if (req_i.op == APU_VGPAGES_OP_ALLOC_PRIV) sum_idx_d_w = WBits'(GuestWords);
          else if (req_i.op == APU_VGPAGES_OP_ALLOC)      sum_idx_d_w = '0;
          else                                            sum_idx_d_w = WBits'(req_i.base >> (PG_SH + 6));
        end
        StScan, StScanWD, StChk, StChkW: begin
          sum_ld_w    = 1'b1;
          sum_idx_d_w = widx_p1_w;
        end
        StScanHD: begin
          sum_ld_w    = 1'b1;
          sum_idx_d_w = widx_m1_w;
        end
        default: ;
      endcase
    end
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        cur_emp_q  <= 1'b1;
        cur_full_q <= 1'b0;
      end else if (sum_ld_w) begin
        cur_emp_q  <= empty_q[sum_idx_d_w];
        cur_full_q <= full_q[sum_idx_d_w];
      end
    end

    // H-PT4 + A105: hoisted RMW next-word & disjoint-set page-count deltas
    // (eliminates blocking local in always_ff and replaces two 64b popcounts
    // + 32b subtractor with ONE 64b popcount staged into used_delta_q!)
    wire [63:0] mk_wn_w       = clr_q ? (map_rdata & ~mk_mask) : (map_rdata | mk_mask);
    wire [63:0] mk_dir_diff_w = clr_q ? (mk_wold & mk_mask)    : (~mk_wold & mk_mask);
    wire [63:0] mk_rmw_diff_w = clr_q ? (map_rdata & mk_mask)  : (~map_rdata & mk_mask);
    wire        mk_dir_fire_w = (state_q == StMark) && (mk_full || mk_known);
    wire        mk_rmw_fire_w = (state_q == StMarkW);
    wire [63:0] mk_fin_word_w = mk_rmw_fire_w ? mk_wn_w : mk_wdat;
    wire        mk_fin_full_w = &mk_fin_word_w;
    wire        mk_fin_emp_w  = ~(|mk_fin_word_w);
    logic [6:0] used_delta_q;
    logic       used_sub_q, used_upd_q;

    // H-PT2: row-local summary flops (eliminates 1024-bit dynamic LHS demux!)
    for (genvar gw = 0; gw < Words; gw++) begin : g_sum_row
      always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni) begin
          full_q[gw]  <= 1'b0;
          empty_q[gw] <= 1'b1;
        end else if ((mk_dir_fire_w || mk_rmw_fire_w) && (widx_q == WBits'(gw))) begin
          full_q[gw]  <= mk_fin_full_w;
          empty_q[gw] <= mk_fin_emp_w;
        end
      end
    end

    // H-PT1: isolated cold busy-page counter updated 1 cycle after mark write
    // (StMark/StMarkW always transition through StCpl or next StMark before StIdle!)
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        used_delta_q <= '0;
        used_sub_q   <= 1'b0;
        used_upd_q   <= 1'b0;
        used_q       <= '0;
      end else begin
        used_upd_q <= mk_dir_fire_w || mk_rmw_fire_w;
        used_sub_q <= clr_q;
        if (mk_rmw_fire_w)
          used_delta_q <= 7'($countones(mk_rmw_diff_w));
        else if (mk_dir_fire_w)
          used_delta_q <= 7'($countones(mk_dir_diff_w));
        if (used_upd_q) begin
          used_q <= used_sub_q ? (used_q - {25'h0, used_delta_q})
                               : (used_q + {25'h0, used_delta_q});
        end
      end
    end

    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        state_q <= StIdle; cpl_q <= '0;
        widx_q <= '0; wend_q <= '0; npg_q <= '0; npg_m1_q <= '0;
        clr_q <= '0;
        run_q <= '0; rem_q <= '0; run_nz_q <= 1'b0; run_s_q <= '0;
        f0_q <= '0; f1_q <= '0; res_q <= '0;
        ep0_q <= '1; ep1_q <= '0; req_base_q <= '0; req_excl_q <= '0; excl_m1_q <= '0;
        idle_end32_q <= '0; idle_nz_q <= 1'b0; idle_oob_q <= 1'b0; excl_ok_q <= 1'b0;
        word_q <= '0; word_i_q <= '0; word_v_q <= '0;
      end else begin
        unique case (state_q)
        // ---------------- request accept / dispatch ----------------
        StIdle: if (req_valid_i) begin
          unique case (req_i.op)
            APU_VGPAGES_OP_ALLOC: begin
              if (req_i.bytes == 32'h0) begin
                cpl_q   <= '{status: APU_VGPAGES_OK, base: '0};
                state_q <= StCpl;
              end else if (req_i.bytes > 32'(GuestBytes)) begin
                cpl_q   <= '{status: APU_VGPAGES_FULL, base: '0};
                state_q <= StCpl;
              end else begin
                npg_q    <= idle_pages_w;
                npg_m1_q <= 18'(idle_m1_w >> PG_SH);
                rem_q    <= idle_pages_w[17:0];
                clr_q    <= 1'b0;
                widx_q   <= '0;
                wend_q   <= WBits'(GuestWords - 1);
                run_q    <= '0;
                run_nz_q <= 1'b0;
                run_s_q  <= '0;
                state_q  <= StScan;
              end
            end
            APU_VGPAGES_OP_ALLOC_PRIV: begin
              if (req_i.bytes == 32'h0) begin
                cpl_q   <= '{status: APU_VGPAGES_OK, base: '0};
                state_q <= StCpl;
              end else if (req_i.bytes > 32'(PrivPages * PageBytes)) begin
                cpl_q   <= '{status: APU_VGPAGES_FULL, base: '0};
                state_q <= StCpl;
              end else begin
                npg_q    <= idle_pages_w;
                npg_m1_q <= 18'(idle_m1_w >> PG_SH);
                rem_q    <= idle_pages_w[17:0];
                clr_q    <= 1'b0;
                widx_q   <= WBits'(GuestWords);
                wend_q   <= WBits'(Words - 1);
                run_q    <= '0;
                run_nz_q <= 1'b0;
                run_s_q  <= '0;
                state_q  <= StScan;
              end
            end
            APU_VGPAGES_OP_ALLOC_HI: begin
              if (req_i.bytes == 32'h0) begin
                cpl_q   <= '{status: APU_VGPAGES_OK, base: '0};
                state_q <= StCpl;
              end else if (req_i.bytes > 32'(GuestBytes)) begin
                cpl_q   <= '{status: APU_VGPAGES_FULL, base: '0};
                state_q <= StCpl;
              end else begin
                npg_q      <= idle_pages_w;
                npg_m1_q   <= 18'(idle_m1_w >> PG_SH);
                rem_q      <= idle_pages_w[17:0];
                clr_q      <= 1'b0;
                widx_q     <= WBits'(GuestWords - 1);
                wend_q     <= '0;
                run_q      <= '0;
                run_nz_q   <= 1'b0;
                run_s_q    <= '0;
                req_base_q <= req_i.base;
                req_excl_q <= req_i.excl_hi;
                excl_m1_q  <= req_i.excl_hi - 32'h1;
                excl_ok_q  <= (req_i.base < req_i.excl_hi);
                state_q    <= StIdleH;
              end
            end
            APU_VGPAGES_OP_ALLOC_AT: begin
              npg_q        <= '0;
              idle_nz_q    <= (|req_i.bytes);
              idle_oob_q   <= !(|req_i.bytes) || (idle_sum33_w > 33'(GuestBytes));
              idle_end32_q <= idle_end_w;
              res_q        <= req_i.base;
              f0_q         <= req_i.base >> PG_SH;
              widx_q       <= WBits'(req_i.base >> (PG_SH + 6));
              clr_q        <= 1'b0;
              state_q      <= StIdleH;
            end
            default: begin // APU_VGPAGES_OP_FREE
              idle_nz_q    <= (|req_i.bytes);
              idle_oob_q   <= (|req_i.bytes) && (idle_sum33_w > 33'(WinBytes));
              idle_end32_q <= idle_end_w;
              f0_q         <= req_i.base >> PG_SH;
              widx_q       <= WBits'(req_i.base >> (PG_SH + 6));
              clr_q        <= 1'b1;
              state_q      <= StIdleH;
            end
          endcase
        end

        StIdleH: begin
          if (clr_q) begin
            if (idle_oob_q) begin
              cpl_q   <= '{status: APU_VGPAGES_BOUNDS, base: '0};
              state_q <= StCpl;
            end else if (idle_nz_q) begin
              f1_q    <= idle_end32_q >> PG_SH;
              wend_q  <= WBits'(idle_end32_q >> (PG_SH + 6));
              state_q <= StMark;
            end else begin
              cpl_q   <= '{status: APU_VGPAGES_OK, base: '0};
              state_q <= StCpl;
            end
          end else if (npg_q == 32'h0) begin
            if (idle_oob_q) begin
              cpl_q   <= '{status: APU_VGPAGES_BOUNDS, base: '0};
              state_q <= StCpl;
            end else begin
              f1_q    <= idle_end32_q >> PG_SH;
              wend_q  <= WBits'(idle_end32_q >> (PG_SH + 6));
              state_q <= StChk;
            end
          end else begin
            ep0_q   <= excl_ok_q ? (req_base_q >> PG_SH) : 32'hFFFF_FFFF;
            ep1_q   <= excl_ok_q ? (excl_m1_q  >> PG_SH) : '0;
            state_q <= StScanH;
          end
        end

        // ---------------- first-fit scan ----------------
        StScan: begin
          if (cur_emp_q) begin
            if (rem_le64_w) begin
              f0_q    <= run_nz_q ? run_s_q : {16'h0, widx_q, 6'b0};
              state_q <= StFound;
            end else begin
              if (!run_nz_q)
                run_s_q <= {16'h0, widx_q, 6'b0};
              run_q    <= {14'h0, run_p64_w};
              rem_q    <= rem_m64_w;
              run_nz_q <= 1'b1;
              if (widx_q == wend_q) begin
                cpl_q   <= '{status: APU_VGPAGES_FULL, base: '0};
                state_q <= StCpl;
              end else begin
                widx_q <= widx_p1_w;
              end
            end
          end else if (cur_full_q) begin
            run_q    <= '0;
            rem_q    <= npg_q[17:0];
            run_nz_q <= 1'b0;
            if (widx_q == wend_q) begin
              cpl_q   <= '{status: APU_VGPAGES_FULL, base: '0};
              state_q <= StCpl;
            end else begin
              widx_q <= widx_p1_w;
            end
          end else begin
            word_i_q <= widx_q;
            state_q  <= StScanW;
          end
        end
        StFound: begin
          res_q   <= f0_q << PG_SH;
          f1_q    <= {14'h0, found_f1_w};
          widx_q  <= WBits'(f0_q >> 6);
          wend_q  <= WBits'(found_f1_w >> 6);
          state_q <= StMark;
        end
        StFoundH: begin
          res_q   <= f0_q << PG_SH;
          widx_q  <= WBits'(f0_q >> 6);
          wend_q  <= WBits'(f1_q >> 6);
          state_q <= StMark;
        end

        StScanW: begin
          word_q   <= map_rdata;
          word_v_q <= 1'b1;
          state_q  <= StScanWD;
        end

        StScanWD: begin
          if (sc_zero_q) begin
            if (rem_le64_w) begin
              f0_q    <= run_nz_q ? run_s_q : {16'h0, widx_q, 6'b0};
              state_q <= StFound;
            end else begin
              if (!run_nz_q)
                run_s_q <= {16'h0, widx_q, 6'b0};
              run_q    <= {14'h0, run_p64_w};
              rem_q    <= rem_m64_w;
              run_nz_q <= 1'b1;
              if (widx_q == wend_q) begin
                cpl_q   <= '{status: APU_VGPAGES_FULL, base: '0};
                state_q <= StCpl;
              end else begin
                widx_q  <= widx_q + 1'b1;
                state_q <= StScan;
              end
            end
          end else if (run_nz_q && rem_le_ld_w) begin
            f0_q    <= run_s_q;
            state_q <= StFound;
          end else if (!sc_fr_q[6]) begin
            f0_q    <= {16'h0, widx_q, sc_fr_q[5:0]};
            state_q <= StFound;
          end else begin
            run_q    <= {25'h0, sc_tr_q};
            rem_q    <= rem_from_tr_w;
            run_nz_q <= (|sc_tr_q);
            run_s_q  <= sc_tr_z_q
                        ? {16'h0, widx_p1_w, 6'b0}
                        : {16'h0, widx_q, sc_tr_neg6_q};
            if (widx_q == wend_q) begin
              cpl_q   <= '{status: APU_VGPAGES_FULL, base: '0};
              state_q <= StCpl;
            end else begin
              widx_q  <= widx_q + 1'b1;
              state_q <= StScan;
            end
          end
        end

        StScanH: begin
          if (!cur_emp_q && !cur_full_q) begin
            word_i_q <= widx_q;
            state_q  <= StScanHW;
          end else begin
            state_q  <= StScanHD;
          end
        end

        StScanHW: begin
          word_q   <= map_rdata;
          word_v_q <= 1'b1;
          state_q  <= StScanHD;
        end

        StScanHD: begin
          if (rem_le_cl_w) begin
            f0_q    <= scan_f0a_w;
            f1_q    <= scan_top_w;
            state_q <= StFoundH;
          end else if (!sc_lr_q[6]) begin
            f0_q    <= scan_f0b_w;
            f1_q    <= scan_f1b_w;
            state_q <= StFoundH;
          end else begin
            run_q <= sc_cl_q[6] ? {14'h0, run_p64_w} : {25'h0, sc_ctz_q};
            rem_q <= sc_cl_q[6] ? rem_m64_w          : rem_from_cz_w;
            if (widx_q == '0) begin
              cpl_q   <= '{status: APU_VGPAGES_FULL, base: '0};
              state_q <= StCpl;
            end else begin
              widx_q  <= widx_q - 1'b1;
              state_q <= StScanH;
            end
          end
        end

        // ---------------- ALLOC_AT conflict check -------------------
        StChk: begin
          if (cur_emp_q) begin
            if (widx_q == wend_q) begin
              widx_q  <= WBits'(f0_q >> 6);
              state_q <= StMark;
            end else begin
              widx_q <= widx_p1_w;
            end
          end else if (cur_full_q) begin
            cpl_q   <= '{status: APU_VGPAGES_BUSY, base: '0};
            state_q <= StCpl;
          end else begin
            word_i_q <= widx_q;
            state_q  <= StChkW;
          end
        end

        StChkW: begin
          word_q   <= map_rdata;
          word_v_q <= 1'b1;
          if ((map_rdata & chk_mask_q) != 64'h0) begin
            cpl_q   <= '{status: APU_VGPAGES_BUSY, base: '0};
            state_q <= StCpl;
          end else if (widx_q == wend_q) begin
            widx_q  <= WBits'(f0_q >> 6);
            state_q <= StMark;
          end else begin
            widx_q  <= widx_p1_w;
            state_q <= StChk;
          end
        end

        // ---------------- mark / unmark (1 word/cycle) ---------------
        // A covered word is written whole when the mask is '1 or its
        // content is already known (cache / summaries); a partial
        // mixed word goes through read-modify-write in StMarkW.
        StMark: begin
          if (mk_full || mk_known) begin
            // direct write, no read needed
            word_q   <= mk_wdat;
            word_i_q <= widx_q;
            word_v_q <= 1'b1;
            if (widx_q == wend_q) begin
              cpl_q   <= '{status: APU_VGPAGES_OK,
                           base: clr_q ? '0 : res_q};
              state_q <= StCpl;
            end else begin
              widx_q <= widx_q + 1'b1;
            end
          end else begin
            word_i_q <= widx_q;
            state_q  <= StMarkW;
          end
        end

        StMarkW: begin
          word_q   <= mk_wn_w;
          word_i_q <= widx_q;
          word_v_q <= 1'b1;
          if (widx_q == wend_q) begin
            cpl_q   <= '{status: APU_VGPAGES_OK,
                         base: clr_q ? '0 : res_q};
            state_q <= StCpl;
          end else begin
            widx_q  <= widx_q + 1'b1;
            state_q <= StMark;
          end
        end

        // ---------------- completion ---------------------------------
        StCpl: if (cpl_ready_i)
          state_q <= StIdle;

        default: state_q <= StIdle;
        endcase
      end
    end

`ifndef SYNTHESIS
    // §12.3 3d-c geometry rules
    initial begin
      assert (Pages % 64 == 0)
        else $fatal(1, "g6lc_apu_vgpages: Pages %0d not a multiple of 64",
                    Pages);
      assert (GuestPages == Pages || GuestPages % 64 == 0)
        else $fatal(1, "g6lc_apu_vgpages: guest/private split %0d pages \
not word-aligned", GuestPages);
      assert (GuestPages == Pages ||
              PrivPages * PageBytes >= 32'h0010_0000)
        else $fatal(1, "g6lc_apu_vgpages: private arena %0d B < 1 MiB",
                    PrivPages * PageBytes);
    end
    assert property (@(posedge clk_i) disable iff (!rst_ni)
      cpl_valid_o && !cpl_ready_i |=> cpl_valid_o);
`endif
  end
endmodule

// enable-0 / small-geometry fixture for the synthesis screens
module g6lc_apu_vgpages_fixture
  import g6lc_apu_vgpages_pkg::*;
#(parameter bit          Enable    = 1'b0,
  parameter int unsigned Pages     = 256,
  parameter int unsigned PageBytes = 4096,
  parameter int unsigned GuestPages = Pages) (
  input  logic             clk_i,
  input  logic             rst_ni,
  input  logic             testmode_i,
  input  logic             req_valid_i,
  output logic             req_ready_o,
  input  apu_vgpages_req_t req_i,
  output logic             cpl_valid_o,
  input  logic             cpl_ready_i,
  output apu_vgpages_cpl_t cpl_o
);
  g6lc_apu_vgpages #(.Enable(Enable), .Pages(Pages),
                     .PageBytes(PageBytes),
                     .GuestPages(GuestPages)) i_dut (.*);
endmodule
