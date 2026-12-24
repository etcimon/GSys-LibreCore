// Copyright 2026 Etienne Cimon
// SPDX-License-Identifier: MIT
// TP7 multi-core shader-cluster test: g6lc_apu_shcluster at
// ShaderCores = 1 / 2 / 4 (plus an Enable=0 tie-off) running a real
// vkCmdDispatch / vkCmdDispatchBase compute shader.  The vector
// wgid_probe_1 packs WorkGroupID.x, NumWorkGroups.x,
// LocalInvocationID.x and the GlobalInvocationID.x store index into one
// SSBO word, so an x-dimension striping or NumWorkgroups bug is
// bit-exactly visible in dst[].  The module is loaded through the
// production sm_req + ObjPay FILL path while a free-running
// multi-cycle op_req_ready_i=0 pattern is injected, proving the
// lockstep broadcast stays cycle-aligned across cores (Bug 2).
//   case1 vkCmdDispatch(gx=8)            -> bit-exact dst[] on every
//        config; SC2/SC4 finish in fewer cycles than SC1
//   case2 vkCmdDispatchBase(bx=3,gx=6)   -> remainder striping + bx
//   case3 vkCmdDispatch(gx=1) x4         -> non-striped round-robin,
//        every core returns APU_SH_DONE_OK
//   case4 unsupported ctype              -> APU_SH_DONE_UNSUPPORTED

module tb_g6lc_apu_shcluster;
  import g6lc_apu_vn_pkg::*;
  import g6lc_apu_objtab_pkg::*;
  import g6lc_apu_objpay_pkg::*;
  import g6lc_apu_sh_pkg::*;

  localparam int unsigned NCONF = 4;   // 0=SC1 1=SC2 2=SC4 3=Enable0
  localparam int unsigned NEN   = 3;   // enabled configs are 0..2
  localparam int unsigned MEMW  = 131072;
  localparam int unsigned MAXW  = 262144;
  localparam int unsigned DSTW  = 128; // dst[] capacity in words (512 B)
  localparam logic [63:0] DST_AD = 64'h8000;
  localparam int unsigned DST_W0 = 4096; // DST_AD >> 3 (64-bit mem word)

  string  shv;
  int     checks, cases, fails;
  longint cyc;

  logic clk = 0, rst_n = 0;
  always #5 clk = ~clk;
  always_ff @(posedge clk) cyc <= cyc + 1;

  // ---- shared broadcast inputs (identical stimulus to every config) --
  logic         wr_en;  logic [2:0]  wr_slot;  logic [15:0] wr_addr;
  logic [31:0]  wr_data;
  logic         commit; apu_sh_commit_t commit_pl;
  logic         retire; logic [2:0]  retire_slot;
  logic         sm_req; apu_sh_sm_req_t sm_pl;
  logic         work;   logic [31:0]  work_ctype;
  logic [8*32-1:0] work_imm;
  logic [2:0]   disp_slot;
  apu_sh_desc_t desc;
  apu_sh_pdsc_wr_t pdsc_wr;
  logic         pdsc_clr;
  logic [6:0]   push_n;
  logic [2047:0] push;
  // Wave-8B tagged multi-inflight graphics dispatch: work_tag_i tags each
  // accepted graphics wave; done_tag_o returns the completing wave's tag.
  // 4 bits since Wave 35: the raster cluster's GeomFeEn engine set tags
  // waves with engine indices 0..8.
  logic [3:0]   work_tag;
  logic [3:0]   done_tag_a [NCONF];

  // ---- per-config DUT pins -------------------------------------------
  // outputs
  logic         c_busy_a [NCONF], c_done_a [NCONF];
  apu_sh_cpl_t  c_pl_a   [NCONF];
  logic         sm_cpl_a [NCONF];
  apu_sh_sm_cpl_t sm_pl_a[NCONF];
  logic         wrdy_a   [NCONF], busy_a [NCONF], drain_a [NCONF];
  logic         done_a   [NCONF], smb_a [NCONF];
  apu_sh_done_t dpl_a    [NCONF];
  logic         m_re_a   [NCONF], m_we_a [NCONF];
  logic [63:0]  m_addr_a [NCONF], m_wdata_a [NCONF];
  logic [7:0]   m_wstrb_a[NCONF];
  logic         ot_v_a   [NCONF], ot_rdy_o_a [NCONF];
  apu_objtab_req_t ot_req_a [NCONF];
  logic         op_v_a   [NCONF];
  apu_objpay_req_t op_req_a[NCONF];
  // inputs driven by the TB
  logic         m_rv_a   [NCONF];
  logic [63:0]  m_rdata_a[NCONF];
  logic         ot_cv_a  [NCONF];
  apu_objtab_cpl_t ot_cpl_a[NCONF];
  logic         op_cv_a  [NCONF];
  apu_objpay_cpl_t op_cpl_a[NCONF];

  // ObjPay backpressure: 4-cycle stall every 32 cycles — multi-cycle
  // op_req_ready_i=0 stress for the lockstep FILL broadcast.
  wire sop_rdy = (cyc[4:0] >= 5'd4);

  // ---- behavioural memories -------------------------------------------
  // per-config guest memory (each cluster owns an independent aperture)
  logic [63:0] mems [NCONF] [0:MEMW-1];
  // staging scratch used only by stage() (descriptor records + init)
  logic [63:0] mem  [0:MEMW-1];
  // ObjPay parked module images (read-only module stream)
  logic [31:0] paymem [65536];

  logic [31:0] wbuf [MAXW];
  logic [31:0] ebuf [MAXW];

  // ---------------------------------------------------------------------
  for (genvar g = 0; g < NCONF; g++) begin : gen_dut
    localparam int unsigned SC = (g == 1) ? 2 : (g == 2) ? 4 : 1;
    localparam bit          EN = (g == 3) ? 1'b0 : 1'b1;
    g6lc_apu_shcluster #(.Enable(EN), .ShaderCores(SC)) dut (
      .clk_i(clk), .rst_ni(rst_n), .testmode_i(1'b0),
      .wr_en_i(wr_en), .wr_slot_i(wr_slot), .wr_addr_i(wr_addr),
      .wr_data_i(wr_data),
      .commit_i(commit), .commit_pl_i(commit_pl),
      .c_busy_o(c_busy_a[g]), .c_done_o(c_done_a[g]),
      .c_done_pl_o(c_pl_a[g]),
      .retire_i(retire), .retire_slot_i(retire_slot),
      .sm_req_i(sm_req), .sm_req_pl_i(sm_pl),
      .sm_cpl_o(sm_cpl_a[g]), .sm_cpl_pl_o(sm_pl_a[g]),
      .work_i(work), .work_ready_o(wrdy_a[g]),
      .work_ctype_i(work_ctype), .work_imm_i(work_imm),
      .disp_slot_i(disp_slot), .desc_i(desc),
      .pdsc_wr_i(pdsc_wr), .pdsc_clr_i(pdsc_clr),
      .push_n_i(push_n), .push_i(push),
      .work_tag_i(work_tag), .done_tag_o(done_tag_a[g]),
      .busy_o(busy_a[g]), .mem_drain_o(drain_a[g]),
      .done_o(done_a[g]), .done_pl_o(dpl_a[g]),
      .mem_re_o(m_re_a[g]), .mem_we_o(m_we_a[g]),
      .mem_addr_o(m_addr_a[g]), .mem_wdata_o(m_wdata_a[g]),
      .mem_wstrb_o(m_wstrb_a[g]),
      .mem_ready_i(1'b1), .mem_rvalid_i(m_rv_a[g]),
      .mem_rdata_i(m_rdata_a[g]), .mem_err_i(1'b0),
      .ot_req_valid_o(ot_v_a[g]), .ot_req_ready_i(1'b1),
      .ot_req_o(ot_req_a[g]),
      .ot_cpl_valid_i(ot_cv_a[g]), .ot_cpl_ready_o(ot_rdy_o_a[g]),
      .ot_cpl_i(ot_cpl_a[g]),
      .op_req_valid_o(op_v_a[g]), .op_req_ready_i(sop_rdy),
      .op_req_o(op_req_a[g]),
      .op_cpl_valid_i(op_cv_a[g]), .op_cpl_i(op_cpl_a[g]),
      .sm_busy_o(smb_a[g])
    );
  end

  // ---------------------------------------------------------------------
  // guest memory model: handshake port per config (ready=1, rvalid next
  // cycle) — same model as the shcore TB, fanned over NCONF apertures.
  always_ff @(posedge clk or negedge rst_n) begin
    logic [63:0] wm;
    if (!rst_n) begin
      for (int g = 0; g < NCONF; g++) begin
        m_rv_a[g]    <= 1'b0;
        m_rdata_a[g] <= '0;
      end
    end else begin
      for (int g = 0; g < NCONF; g++) begin
        wm        = '0;
        m_rv_a[g] <= 1'b0;
        if (m_we_a[g]) begin
          wm = mems[g][m_addr_a[g][19:3]];
          for (int b = 0; b < 8; b++)
            if (m_wstrb_a[g][b]) wm[8*b +: 8] = m_wdata_a[g][8*b +: 8];
          mems[g][m_addr_a[g][19:3]] <= wm;
          m_rv_a[g] <= 1'b1;
        end
        if (m_re_a[g]) begin
          m_rdata_a[g] <= mems[g][m_addr_a[g][19:3]];
          m_rv_a[g]    <= 1'b1;
        end
      end
    end
  end

  // ObjTab READSLOT responder: DEVICE_MEMORY base 0 -> resolved base is
  // the record's +28 offset (the .hex binding address, e.g. 0x8000).
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      for (int g = 0; g < NCONF; g++) begin
        ot_cv_a[g]  <= 1'b0;
        ot_cpl_a[g] <= '0;
      end
    end else begin
      for (int g = 0; g < NCONF; g++) begin
        ot_cv_a[g] <= 1'b0;
        if (ot_v_a[g]) begin
          ot_cv_a[g] <= 1'b1;
          ot_cpl_a[g] <= '{status: APU_OBJTAB_OK,
                          entry: '{live: 1'b1,
                                   kind: 6'(APU_VN_KIND_VK_DEVICE_MEMORY),
                                   gen: 16'd1,
                                   aux: {32'h0, 32'(APU_MEM_DEVBACKED)},
                                   size: '1,
                                   default: '0},
                          default: '0};
        end
      end
    end
  end

  // ObjPay responder: only answer on an ACCEPTED request
  // (op_req_valid && op_req_ready) so injected backpressure cannot drop
  // a completion.  READ returns the parked module word.
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      for (int g = 0; g < NCONF; g++) begin
        op_cv_a[g]  <= 1'b0;
        op_cpl_a[g] <= '0;
      end
    end else begin
      for (int g = 0; g < NCONF; g++) begin
        op_cv_a[g] <= 1'b0;
        if (op_v_a[g] && sop_rdy) begin
          op_cv_a[g] <= 1'b1;
          op_cpl_a[g] <= '{status: APU_OBJPAY_OK,
                          rdata: op_req_a[g].op == APU_OBJPAY_OP_READ
                                  ? paymem[op_req_a[g].addr[15:0]]
                                  : 32'h0,
                          default: '0};
        end
      end
    end
  end

  // Enable=0 quiet monitor on config 3 — sticky flag counted at end.
  logic off_bad;
  wire off_act = c_busy_a[3] | c_done_a[3] | (|c_pl_a[3]) |
                 sm_cpl_a[3] | (|sm_pl_a[3]) |
                 wrdy_a[3] | busy_a[3] | drain_a[3] | done_a[3] |
                 (|dpl_a[3]) | m_re_a[3] | m_we_a[3] | (|m_addr_a[3]) |
                 (|m_wdata_a[3]) | (|m_wstrb_a[3]) |
                 ot_v_a[3] | ot_rdy_o_a[3] | (|ot_req_a[3]) |
                 op_v_a[3] | (|op_req_a[3]) | smb_a[3];
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) off_bad <= 1'b0;
    else if (!off_bad && off_act) begin
      off_bad <= 1'b1;
      $display("FAIL Enable=0 activity at cycle %0d", cyc);
    end
  end

  // heartbeat: liveness marker every 2^18 cycles so a stall is visible
  always @(posedge clk) if (cyc != 0 && cyc[17:0] == 18'h0)
    $display("TB heartbeat cyc=%0d", cyc);

  // ---------------------------------------------------------------------
  task automatic cmp(input string nm, input logic [31:0] got,
                     input logic [31:0] exp);
    checks++;
    if (got !== exp) begin
      fails++;
      $display("FAIL %s got=%08x exp=%08x", nm, got, exp);
    end
  endtask

  // read a 32-bit guest word at byte address ba from config g's aperture
  function automatic logic [31:0] rd32(input int g, input longint ba);
    longint mi;
    mi = ba >> 3;
    return (ba & 7) ? mems[g][mi][63:32] : mems[g][mi][31:0];
  endfunction

  // park a vector module image in the behavioural ObjPay —
  // {file}.hex carries the module words at wbuf[8 .. 8+n)
  task automatic park(input string file, input int chunk,
                      output int nwords);
    $readmemh({shv, "/", file, ".hex"}, wbuf);
    nwords = wbuf[0];
    for (int i = 0; i < nwords; i++)
      paymem[(chunk << 6) + i] = wbuf[8 + i];
  endtask

  // stage vector file + bindings + buffers (writes the descriptor
  // records + init image into the `mem` staging scratch; the caller
  // then replicates it into every config's aperture)
  task automatic stage(input string file, input int slot,
                       output int n, output int nb, output int np,
                       output int gx, output int gy, output int gz);
    int base;
    $readmemh({shv, "/", file, ".hex"}, wbuf);
    $readmemh({shv, "/", file, ".exp"}, ebuf);
    n  = wbuf[0]; nb = wbuf[1]; np = wbuf[2];
    gx = wbuf[3]; gy = wbuf[4]; gz = wbuf[5];
    base = 8 + n;
    desc = '{default: '0};
    begin
      int ecnt [4];
      int dord [4];
      int nrow [4];
      int row_of [32];
      int row_cnt [4][16];
      int row_off [4][16];
      int row_dynb [4][16];
      logic [7:0] row_bd [4][16];
      bit row_dyn [4][16];
      int dirw [4];
      for (int i = 0; i < 4; i++) begin
        ecnt[i] = 0; dord[i] = 0; nrow[i] = 0;
        desc.set_base[i] = 32'hF0000 + 32'(i) * 32'd2048;
        for (int r = 0; r < 16; r++) begin
          row_cnt[i][r] = 0; row_off[i][r] = 0;
          row_dynb[i][r] = 0; row_dyn[i][r] = 0;
          row_bd[i][r] = 8'h0;
        end
      end
      for (int b = 0; b < nb; b++) begin
        logic [7:0] st, bd;
        st = wbuf[base + b*5 + 0][7:0];
        bd = wbuf[base + b*5 + 1][7:0];
        row_of[b] = -1;
        for (int c = 0; c < b; c++)
          if (wbuf[base + c*5 + 0][7:0] == st &&
              wbuf[base + c*5 + 1][7:0] == bd)
            row_of[b] = row_of[c];
        if (row_of[b] < 0 && st < 4 && nrow[st] < 16) begin
          row_of[b] = nrow[st];
          row_off[st][nrow[st]] = ecnt[st];
          row_dyn[st][nrow[st]] = wbuf[base + b*5 + 4][8];
          row_dynb[st][nrow[st]] = dord[st];
          row_bd[st][nrow[st]] = bd;
          nrow[st]++;
        end
        if (row_of[b] >= 0) begin
          int r = row_of[b];
          int i2 = wbuf[base + b*5 + 4][7:0];
          row_cnt[st][r] = (i2 + 1 > row_cnt[st][r])
                           ? i2 + 1 : row_cnt[st][r];
          ecnt[st] = row_off[st][r] + row_cnt[st][r] > ecnt[st]
                     ? row_off[st][r] + row_cnt[st][r] : ecnt[st];
          if (row_dyn[st][r])
            dord[st] = (row_dynb[st][r] + i2 + 1 > dord[st])
                       ? row_dynb[st][r] + i2 + 1 : dord[st];
        end
      end
      for (int i = 0; i < 4; i++) begin
        dirw[i] = (nrow[i] + 3) >> 2;
        desc.dir_cnt[i] = 16'(nrow[i]);
        for (int r = 0; r < nrow[i]; r++)
          mem[(64'(desc.set_base[i]) + 64'(r) * 8) >> 3] =
              {7'h0, 16'(row_bd[i][r]), 16'(row_cnt[i][r]),
               20'(dirw[i] + row_off[i][r]), row_dyn[i][r],
               4'(row_dynb[i][r])};
      end
      for (int b = 0; b < nb; b++) begin
        logic [7:0] st, bd, kind;
        logic [31:0] sz;
        logic [63:0] ad;
        int        i2, r;
        longint    ra;
        st   = wbuf[base + b*5 + 0][7:0];
        bd   = wbuf[base + b*5 + 1][7:0];
        sz   = wbuf[base + b*5 + 2];
        ad   = {32'h0, wbuf[base + b*5 + 3]};
        i2   = wbuf[base + b*5 + 4][7:0];
        kind = wbuf[base + b*5 + 4][23:16];
        if (kind == 8'h00) kind = 8'h06;
        if (row_of[b] >= 0) begin
          r  = row_of[b];
          ra = 64'(desc.set_base[st[1:0]]) +
               64'(dirw[st[1:0]] + row_off[st][r] + i2) * 32;
          mem[ra >> 3]       = {sz, 32'h0001_0001};
          mem[(ra + 8) >> 3] = {48'h0, 8'h01, kind};
          mem[(ra + 24) >> 3] = {ad[31:0], 32'h0};
        end
      end
    end
    base += nb * 5;
    push_n = np[6:0];
    push = '0;
    for (int i = 0; i < np && i < 64; i++)
      push[i*32 +: 32] = wbuf[base + i];
    base += np;
    begin
      int nd = int'(wbuf[base]);
      base += 1;
      for (int d = 0; d < nd; d++) begin
        desc.dyn_off[wbuf[base + d*3 + 0][1:0]]
                    [wbuf[base + d*3 + 1][3:0]] =
            wbuf[base + d*3 + 2];
      end
      base += nd * 3;
    end
    for (int b = 0; b < nb; b++) begin
      logic [31:0] sz;
      logic [63:0] ad;
      sz = wbuf[8 + n + b*5 + 2];
      ad = {32'h0, wbuf[8 + n + b*5 + 3]};
      for (int w2 = 0; w2 < sz/4; w2++) begin
        if ((ad + w2*4) & 7)
          mem[(ad + w2*4) >> 3][63:32] = wbuf[base + w2];
        else
          mem[(ad + w2*4) >> 3][31:0] = wbuf[base + w2];
      end
      base += sz/4;
    end
  endtask

  // replicate the staged aperture image into every enabled config
  task automatic spread_mem();
    for (int g = 0; g < NEN; g++)
      for (int i = 0; i < MEMW; i++)
        mems[g][i] = mem[i];
  endtask

  // clear the dst[] window (128 words at DST_AD) in every enabled
  // config so each case starts from a known-zero image
  task automatic clear_dst();
    @(negedge clk);
    for (int g = 0; g < NEN; g++)
      for (int i = 0; i < DSTW/2; i++)
        mems[g][DST_W0 + i] = '0;
  endtask

  // one residency-manager request broadcast to every config — wait for
  // all enabled managers to go idle, pulse the request, then wait out
  // every completion and confirm they agree on the resident slot.
  task automatic sm_op_all(input apu_sh_sm_req_t req,
                           output logic [2:0] slot);
    int nslot [NEN];
    int wt;
    @(negedge clk);
    sm_req = 1; sm_pl = req;
    @(negedge clk); sm_req = 0;
    wt = 0;
    do begin @(negedge clk); wt = wt + 1; end
      while ((smb_a[0] | smb_a[1] | smb_a[2]) && (wt < 60000));
    slot = '0;
    if (smb_a[0] | smb_a[1] | smb_a[2]) begin
      fails++;
      $display("FAIL sm.timeout cyc=%0d smb=%b%b%b", cyc,
               smb_a[0], smb_a[1], smb_a[2]);
    end else begin
    @(negedge clk);
    for (int g = 0; g < NEN; g++) begin
      nslot[g] = sm_pl_a[g].slot;
      cmp($sformatf("sm.ok%0d", g),  {8'h0, sm_pl_a[g].ok},   1);
      cmp($sformatf("sm.busy%0d", g),{8'h0, sm_pl_a[g].busy},0);
      if (g > 0)
        cmp($sformatf("sm.slot%0d", g), {29'h0, nslot[g]}, {29'h0, nslot[0]});
    end
    slot = nslot[0][2:0];
    end
  endtask

  // present a work record to every enabled config and hold it until all
  // are ready, then wait for every done.  Results land in res_dpl /
  // res_done / res_acc (indexed by config).
  apu_sh_done_t res_dpl [NCONF];
  longint       res_acc [NCONF], res_done [NCONF];
  task automatic do_work_all(input logic [31:0] ctype,
                              input int gx, input int gy, input int gz,
                              input int slot,
                              input bit   is_base,
                              input int   bx, input int by, input int bz);
    int wt;
    work_ctype = ctype;
    work_imm   = '0;
    disp_slot  = slot[2:0];
    if (is_base) begin
      work_imm[15:0]    = bx[15:0];
      work_imm[47:32]   = by[15:0];
      work_imm[79:64]   = bz[15:0];
      work_imm[111:96]  = gx[15:0];
      work_imm[143:128] = gy[15:0];
      work_imm[175:160] = gz[15:0];
    end else begin
      work_imm[15:0]  = gx[15:0];
      work_imm[47:32] = gy[15:0];
      work_imm[79:64] = gz[15:0];
    end
    work = 0;
    // all enabled clusters idle -> one posedge accepts on every core
    wt = 0;
    do begin @(negedge clk); wt = wt + 1; end
      while (!(wrdy_a[0] && wrdy_a[1] && wrdy_a[2]) && (wt < 60000));
    if (!(wrdy_a[0] && wrdy_a[1] && wrdy_a[2])) begin
      fails++;
      $display("FAIL work.wrdy.timeout cyc=%0d wrdy=%b%b%b", cyc,
               wrdy_a[0], wrdy_a[1], wrdy_a[2]);
      return;
    end
    @(negedge clk);
    $display("TB work-present ctype=%0d cyc=%0d", ctype, cyc);
    work = 1;
    // done_o can pulse ~1 cycle after accept for instant completions
    // (unsupported ctype) — inside the work=1 window — so watch for it on
    // every negedge from the first one, not only after work drops.
    begin
      bit [NCONF-1:0] dseen;
      dseen = '0;
      for (int t = 0; t < 60000 && !(dseen[0] && dseen[1] && dseen[2]); t++) begin
        @(negedge clk);
        if (t == 1) begin
          for (int g = 0; g < NEN; g++) res_acc[g] = cyc;
          work = 0;
        end
        for (int g = 0; g < NEN; g++)
          if (!dseen[g] && done_a[g]) begin
            dseen[g]   = 1'b1;
            res_dpl[g] = dpl_a[g];
            res_done[g] = cyc;
          end
      end
      for (int g = 0; g < NEN; g++)
        if (!dseen[g]) begin
          fails++; $display("FAIL work timeout cfg=%0d ctype=%0d", g, ctype);
        end
    end
    $display("TB work-done cyc=%0d ctype=%0d sc=%0d/%0d/%0d",
             cyc, ctype, res_done[0], res_done[1], res_done[2]);
  endtask

  // Wave-8B: issue one graphics (VS/FS pseudo-ctype) wave to every enabled
  // config — same lockstep work-port discipline as do_work_all — but the
  // sideband carries the graphics record immediates and a work_tag.  The
  // per-config done payload + done_tag are captured into pl_out/tg_out.
  task automatic do_gfx_all(input int ctype, input int cnt,
                            input int inb, input int outb, input int vb,
                            input int inst, input int slot, input int tg,
                            output apu_sh_done_t pl_out [NCONF],
                            output int tg_out [NCONF]);
    int wt;
    work_ctype = 32'(ctype);
    work_imm   = '0;
    work_imm[31:0]    = cnt[31:0];     // record/lane count
    work_imm[63:32]   = inb[31:0];     // input-record base (B)
    work_imm[95:64]   = outb[31:0];    // output-record base (B)
    work_imm[127:96]  = vb[31:0];      // vertex-buffer base (B)
    work_imm[159:128] = inst[31:0];    // instance count
    disp_slot  = slot[2:0];
    work_tag   = tg[3:0];
    work = 0;
    wt = 0;
    do begin @(negedge clk); wt = wt + 1; end
      while (!(wrdy_a[0] && wrdy_a[1] && wrdy_a[2]) && (wt < 60000));
    if (!(wrdy_a[0] && wrdy_a[1] && wrdy_a[2])) begin
      fails++;
      $display("FAIL gfx.wrdy.timeout cyc=%0d wrdy=%b%b%b", cyc,
               wrdy_a[0], wrdy_a[1], wrdy_a[2]);
      return;
    end
    @(negedge clk);
    work = 1;
    begin
      bit [NCONF-1:0] dseen;
      dseen = '0;
      for (int t = 0; t < 60000 && !(dseen[0] && dseen[1] && dseen[2]); t++) begin
        @(negedge clk);
        if (t == 1) work = 0;
        for (int g = 0; g < NEN; g++)
          if (!dseen[g] && done_a[g]) begin
            dseen[g]    = 1'b1;
            pl_out[g]   = dpl_a[g];
            tg_out[g]   = done_tag_a[g];
          end
      end
      for (int g = 0; g < NEN; g++)
        if (!dseen[g]) begin
          fails++; $display("FAIL gfx timeout cfg=%0d ctype=%0d", g, ctype);
        end
    end
  endtask

  // Wave-8B directed concurrent test: blast `nw` tagged graphics waves at
  // the SC=4 config (gen_dut[2]) back-to-back, gating each accept only on
  // ITS work_ready so up to ShaderCores waves stay in flight at once.  The
  // SC=1/SC=2 configs see the same broadcast work but are not checked —
  // they may drop or serialise the waves harmlessly.  Every done_o pulse on
  // cfg 2 must carry the tag of a distinct in-flight wave; coincident or
  // out-of-order finishes must all drain through done_tag_o exactly once.
  task automatic do_gfx_concurrent(input int ctype, input int nw,
                                   input int inb, input int outb0,
                                   input int vb, input int inst,
                                   input int slot);
    bit [3:0] seen;
    int ndone, wt;
    seen = '0; ndone = 0;
    work_ctype = 32'(ctype);
    work_imm   = '0;
    work_imm[31:0]    = 4;                 // lane/record count
    work_imm[63:32]   = inb[31:0];         // shared read-only input base
    work_imm[127:96]  = vb[31:0];          // shared vertex-buffer base
    work_imm[159:128] = inst[31:0];        // instance count
    disp_slot = slot[2:0];
    work = 0;
    // ---- issue nw tagged waves, gated only on the SC=4 config ready ----
    for (int k = 0; k < nw; k++) begin
      work_imm[95:64] = 32'(outb0 + k*4096);    // disjoint out per wave
      work_tag = k[3:0];
      wt = 0;
      do begin @(negedge clk); wt = wt + 1; end
        while (!wrdy_a[2] && (wt < 60000));
      if (!wrdy_a[2]) begin
        fails++; $display("FAIL gfxc.wrdy k=%0d cyc=%0d", k, cyc); return;
      end
      @(negedge clk);
      work = 1;
      @(negedge clk);
      work = 0;
    end
    // after nw accepts on 4 cores, no idle core should remain -> the SC=4
    // config must report not-ready until the first wave retires.
    begin
      int gw = 0;
      do begin @(negedge clk); gw = gw + 1; end while (wrdy_a[2] && gw < 8);
      cmp($sformatf("gfxc.saturated"), wrdy_a[2], 1'b0);
    end
    // ---- drain nw completions on the SC=4 config ----------------------
    wt = 0;
    while (ndone < nw && (wt < 200000)) begin
      @(negedge clk); wt = wt + 1;
      if (done_a[2]) begin
        automatic int tg = done_tag_a[2];
        automatic int cd = dpl_a[2].code;
        $display("TB gfxc done tag=%0d code=%0d wid=%08x cyc=%0d",
                 tg, cd, dpl_a[2].work_id, cyc);
        if ((tg >= 0) && (tg < nw) && !seen[tg]) begin
          seen[tg] = 1'b1; ndone++;
        end else begin
          fails++; $display("FAIL gfxc dup/bad tag=%0d cyc=%0d", tg, cyc);
        end
        cmp($sformatf("gfxc.code%0d", tg), {24'h0, cd}, APU_SH_DONE_OK);
      end
    end
    if (ndone < nw) begin
      fails++;
      $display("FAIL gfxc timeout ndone=%0d/%0d cyc=%0d", ndone, nw, cyc);
    end else begin
      for (int k = 0; k < nw; k++)
        cmp($sformatf("gfxc.seen%0d", k), seen[k], 1'b1);
      $display("TB gfxc concurrent nw=%0d seen=%b%b%b%b ndone=%0d cyc=%0d",
               nw, seen[3], seen[2], seen[1], seen[0], ndone, cyc);
    end
  endtask

  // verify dst[lo..hi) of config g encodes (WorkGroupId.x<<16)|
  // (NumWorkGroups.x<<8)|LocalInvocationId.x — gid>>3 = wgx, gid&7 = lidx
  task automatic check_dst(input int g, input int lo, input int hi,
                           input int nwgx);
    for (int gid = lo; gid < hi; gid++) begin
      logic [31:0] exp, got;
      // gid = WorkGroupId.x*8 + LocalInvocationId.x  =>  gid>>3 = wgx,
      // gid&7 = lidx.x ; NumWorkGroups.x is the striped-global count.
      exp = (32'(gid >> 3) << 16) | (32'(nwgx) << 8) | 32'(gid & 7);
      got = rd32(g, DST_AD + 32'(gid) * 4);
      checks++;
      if (got !== exp) begin
        fails++;
        $display("FAIL dst cfg=%0d gid=%0d got=%08x exp=%08x", g, gid, got, exp);
      end
    end
  endtask

  // ---------------------------------------------------------------------
  initial begin
    int n, nb, np, gx, gy, gz, nw;
    logic [2:0] slot;
    apu_sh_sm_cpl_t spl;
    checks = 0; cases = 0; fails = 0; cyc = 0;
    if (!$value$plusargs("shv=%s", shv)) shv = "verif/tb/apu/sh_vectors";
    wr_en = 0; wr_slot = '0; wr_addr = '0; wr_data = '0;
    commit = 0; commit_pl = '0; retire = 0; retire_slot = '0;
    sm_req = 0; work = 0; work_ctype = 0;
    sm_pl = '0; work_imm = '0; disp_slot = 0; desc = '{default: '0};
    push_n = 0; push = '0; pdsc_wr = '{default: '0}; pdsc_clr = 0;
    for (int g = 0; g < NCONF; g++) begin
      for (int i = 0; i < MEMW; i++) mems[g][i] = '0;
      for (int i = 0; i < MEMW; i++) mem[i]  = '0;
      for (int i = 0; i < 65536; i++) paymem[i] = '0;
    end
    for (int i = 0; i < NCONF; i++) begin
      ot_cv_a[i] = 0; ot_cpl_a[i] = '0;
      op_cv_a[i] = 0; op_cpl_a[i] = '0;
      m_rv_a[i]  = 0; m_rdata_a[i] = '0;
    end
    repeat (8) @(negedge clk); rst_n = 1;
    repeat (4) @(negedge clk);

    // ---- load wgid_probe_1 through the production FILL path ------------
    cases++;
    stage("wgid_probe_1", 0, n, nb, np, gx, gy, gz);
    spread_mem();
    park("wgid_probe_1", 4, nw);
    // ObjPay backpressure (sop_rdy pattern) is live during this FILL —
    // every core must stay lockstep or the module stream corrupts.
    sm_op_all('{spec: '0, op: APU_SH_SM_FILL, pin: 1'b1, slot: '0,
               handle: 32'h0001_0042, chunk: 16'd4,
               words: nw[15:0]}, slot);
    $display("TB FILL slot=%0d cyc=%0d", slot, cyc);

    // ================= case 1: vkCmdDispatch gx=8 =======================
    cases++;
    clear_dst();
    do_work_all(32'(APU_VN_TYPE_VK_CMD_DISPATCH_EXT), 8, 1, 1, slot,
                1'b0, 0, 0, 0);
    for (int g = 0; g < NEN; g++)
      cmp($sformatf("c1.done%0d", g), {24'h0, res_dpl[g].code}, APU_SH_DONE_OK);
    // 8 workgroups x 8 local-x invocations = dst[0..64)
    for (int g = 0; g < NEN; g++) check_dst(g, 0, 64, 8);
    // multi-core must finish strictly faster than single-core
    if (!(res_done[2] < res_done[0] && res_done[1] < res_done[0])) begin
      fails++;
      $display("FAIL c1 cycles sc1=%0d sc2=%0d sc4=%0d (want sc4<sc2<sc1)",
               res_done[0], res_done[1], res_done[2]);
    end

    // ============ case 2: vkCmdDispatchBase bx=3 gx=6 ==================
    cases++;
    clear_dst();
    do_work_all(32'(APU_VN_TYPE_VK_CMD_DISPATCH_BASE_EXT), 6, 1, 1, slot,
                1'b1, 3, 0, 0);
    for (int g = 0; g < NEN; g++)
      cmp($sformatf("c2.done%0d", g), {24'h0, res_dpl[g].code}, APU_SH_DONE_OK);
    // wgx in [3,9) -> GID.x in [24,72); NumWorkgroups.x must be 6
    for (int g = 0; g < NEN; g++) check_dst(g, 24, 72, 6);

    // ============ case 3: vkCmdDispatch gx=1 (round-robin) =============
    // four single-workgroup dispatches rotate rr_q across every core;
    // each must return DONE_OK (SC4 hits cores 0..3, SC2 hits 0..1).
    cases++;
    for (int k = 0; k < 4; k++) begin
      do_work_all(32'(APU_VN_TYPE_VK_CMD_DISPATCH_EXT), 1, 1, 1, slot,
                  1'b0, 0, 0, 0);
      for (int g = 0; g < NEN; g++)
        cmp($sformatf("c3.done%0d.%0d", g, k),
            {24'h0, res_dpl[g].code}, APU_SH_DONE_OK);
    end
    // gx=1 -> wgx=0, NumWG.x=1 -> dst[0..8) = 0x100|lidx
    for (int g = 0; g < NEN; g++) check_dst(g, 0, 8, 1);

    // ============ case 4: unsupported ctype =============================
    cases++;
    do_work_all(32'd999, 0, 0, 0, slot, 1'b0, 0, 0, 0);
    for (int g = 0; g < NEN; g++)
      cmp($sformatf("c4.unsup%0d", g), {24'h0, res_dpl[g].code},
          APU_SH_DONE_UNSUPPORTED);

    // ======== case 5: single tagged graphics (VS) wave — probe =========
    // Exercises the Wave-8B work_tag_i/done_tag_o path on the real
    // shcluster: a VS pseudo-ctype wave must complete and return its tag.
    cases++;
    begin
      apu_sh_done_t gpl [NCONF];
      int          gtg [NCONF];
      do_gfx_all(APU_SH_WORK_VS, 4, 32'h40000, 32'h50000, 32'h0, 1,
                 slot, 4'd1, gpl, gtg);
      for (int g = 0; g < NEN; g++) begin
        $display("TB gfx c5 cfg=%0d code=%0d tag=%0d work_id=%08x",
                 g, gpl[g].code, gtg[g], gpl[g].work_id);
        cmp($sformatf("c5.tag%0d", g), gtg[g], 1);
        cmp($sformatf("c5.wid%0d", g), {24'h0, gpl[g].work_id[7:0]},
            8'h01);
      end
    end

    // ======== case 6: 4 concurrent tagged graphics waves (SC=4) =========
    // The Wave-8B headline: four VS waves with tags 0..3 must be accepted
    // into four idle shader cores at once and each retire through
    // done_tag_o with its own tag — proving multi-inflight tagged
    // graphics dispatch (and the coincident/out-of-order drain).
    cases++;
    do_gfx_concurrent(APU_SH_WORK_VS, 4, 32'h40000, 32'h54000, 32'h0, 1,
                      slot);

    // ---- summary -------------------------------------------------------
    checks++;
    if (off_bad) begin
      fails++; $display("FAIL Enable=0 not quiet");
    end
    if (fails) begin
      $display("FAIL tb_g6lc_apu_shcluster cases=%0d checks=%0d fails=%0d",
               cases, checks, fails);
      $fatal(1);
    end
    $display("PASS tb_g6lc_apu_shcluster cases=%0d checks=%0d cycles=%0d",
             cases, checks, cyc);
    $finish;
  end
endmodule
