from pathlib import Path

def wcrlf(p,s): p.write_bytes(s.replace('\r\n','\n').replace('\n','\r\n').encode())
for f in ['corev_apu/net/g6lc_net_dma_axi.sv','build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/net/g6lc_net_dma_axi.sv']:
 p=Path(f); s=p.read_text()
 s=s.replace('// serialized through AW/W/B and the device-write cache-invalidation sideband. A write is\n// accepted only after all previously accepted reads have returned, and no read\n// is accepted while a write is active; this preserves the stronger ordering\n// contract of the original serialized network DMA path without sacrificing read\n// throughput within a read run.\n','// queued contiguous writes are coalesced into fixed-ID INCR bursts of up to\n// four naturally aligned beats. Write bursts are still serialized through\n// AW/W/B and the device-write cache-invalidation sideband; coalescing never\n// crosses a cache line, so one invalidation covers each burst. A write is\n// accepted only after previously accepted reads have returned, and no read is\n// accepted while queued writes or a write burst are active. This preserves the\n// read/write ordering contract while allowing write acceptance and response\n// completion to pipeline.\n')
 s=s.replace('  logic werr_q;\n\n  logic [63:0] rd_addr_q [ReadDepth];','  logic werr_q;\n\n  logic [63:0] wrq_addr_q [ReadDepth];\n  logic [63:0] wrq_data_q [ReadDepth];\n  logic [7:0] wrq_be_q [ReadDepth];\n  logic wrq_contig_q [ReadDepth];\n  logic [63:0] wrq_last_addr_q;\n  logic [PtrW-1:0] wrq_wptr_q, wrq_rptr_q;\n  logic [PtrW:0] wrq_count_q;\n  logic [1:0] wr_issue_delay_q;\n  logic [3:0] wburst_len_q, wbeat_idx_q, wrsp_left_q;\n\n  logic [63:0] rd_addr_q [ReadDepth];')
 s=s.replace('  logic write_active, read_full, write_fire, read_fire;\n  logic ar_hs, r_hs;\n','  logic [3:0] wburst_len;\n  logic [3:0] wcontiguous_len;\n  logic [3:0] wline_len;\n  logic [9:0] wboundary_len;\n  logic write_window_done;\n  logic [63:0] wrq_head0;\n  logic wrq_contig1, wrq_contig2, wrq_contig3;\n\n  logic write_active, write_busy, write_full, write_fire, read_fire;\n  logic ar_hs, r_hs, aw_hs, w_hs;\n')
 s=s.replace('  assign write_active = wphase_q != WIdle;\n','  assign write_active = wphase_q != WIdle;\n  assign write_busy = write_active || (wrq_count_q != 0);\n  assign write_full = wrq_count_q == ReadDepthCount;\n')
 s=s.replace('''  assign dma_gnt_o = dma_we_i ?
                     (!write_active && (rd_count_q == 0) && (rd_out_q == 0)) :
                     (!write_active && !read_full);
''','''  assign dma_gnt_o = dma_we_i ?
                     ((rd_count_q == 0) && (rd_out_q == 0) && !write_full) :
                     (!write_busy && !read_full);
''')
 s=s.replace('  assign ar_hs = mst_req_o.ar_valid && mst_resp_i.ar_ready;\n  assign r_hs = mst_resp_i.r_valid;\n','  assign ar_hs = mst_req_o.ar_valid && mst_resp_i.ar_ready;\n  assign r_hs = mst_resp_i.r_valid;\n  assign aw_hs = mst_req_o.aw_valid && mst_resp_i.aw_ready;\n  assign w_hs = mst_req_o.w_valid && mst_resp_i.w_ready;\n')
 insert='''\n  assign wrq_head0 = wrq_addr_q[wrq_rptr_q];\n  assign wrq_contig1 = wrq_contig_q[ptr_add(wrq_rptr_q, 1)];\n  assign wrq_contig2 = wrq_contig_q[ptr_add(wrq_rptr_q, 2)];\n  assign wrq_contig3 = wrq_contig_q[ptr_add(wrq_rptr_q, 3)];\n\n  // Queued writes use the same contiguous-run accumulation policy as reads.\n  // They are additionally capped within one 64-byte cache line so the existing\n  // single invalidation sideband covers every byte in the burst. Requests are\n  // aligned eight-byte beats, so the line and 4 KiB limits are small constants\n  // derived from the head address rather than long address arithmetic.\n  always_comb begin\n    wcontiguous_len = 4'd1;\n    if ((BurstBeats >= 2) && (wrq_count_q >= 2) &&\n        wrq_contig1) wcontiguous_len = 4'd2;\n    if ((BurstBeats >= 3) && (wrq_count_q >= 3) && (wcontiguous_len == 4'd2) &&\n        (wrq_contig1 && wrq_contig2)) wcontiguous_len = 4'd3;\n    if ((BurstBeats >= 4) && (wrq_count_q >= 4) && (wcontiguous_len == 4'd3) &&\n        (wrq_contig1 && wrq_contig2 && wrq_contig3)) wcontiguous_len = 4'd4;\n    if (wcontiguous_len > BurstBeatsCount) wcontiguous_len = BurstBeatsCount;\n\n    wline_len = 4'd8 - {1'b0, wrq_head0[5:3]};\n    wboundary_len = 10'd512 - {1'b0, wrq_head0[11:3]};\n    wburst_len = wcontiguous_len;\n    if (wline_len < wburst_len) wburst_len = wline_len;\n    if ({22'h0, wboundary_len} < {28'h0, wburst_len}) wburst_len = wboundary_len[3:0];\n  end\n\n  assign write_window_done = (wrq_count_q >= (PtrW+1)'(BurstBeats)) ||\n                             (wr_issue_delay_q >= BurstWaitCount);\n'''
 marker='  assign issue_window_done = (rd_count_q >= (PtrW+1)\'(BurstBeats)) ||\n                             (issue_delay_q >= BurstWaitCount);\n'
 assert marker in s, f+' read window marker'
 s=s.replace(marker,marker+insert,1)
 s=s.replace('    mst_req_o.aw.len = 8\'d0;\n','    mst_req_o.aw.len = {4\'h0, wburst_len_q} - 8\'d1;\n')
 s=s.replace('    mst_req_o.w.data = wdata_q;\n    mst_req_o.w.strb = wbe_q;\n    mst_req_o.w.last = 1\'b1;\n    mst_req_o.w_valid = (wphase_q == WAddr) && !w_done_q;\n','    mst_req_o.w.data = wrq_data_q[wrq_rptr_q];\n    mst_req_o.w.strb = wrq_be_q[wrq_rptr_q];\n    mst_req_o.w.last = (wbeat_idx_q == (wburst_len_q - 4\'d1));\n    mst_req_o.w_valid = (wphase_q == WAddr) && !w_done_q;\n')
 s=s.replace('  assign dma_rvalid_o = r_hs || (wphase_q == WDone);\n','  assign dma_rvalid_o = r_hs || (wphase_q == WDone);\n')
 s=s.replace('  assign inflight_o = rst_ni && (write_active || (rd_count_q != 0) || (rd_out_q != 0));\n','  assign inflight_o = rst_ni && (write_busy || (rd_count_q != 0) || (rd_out_q != 0));\n')
 s=s.replace('''      werr_q <= 1'b0;
      rd_wptr_q <= '0;
''','''      werr_q <= 1'b0;
      wrq_wptr_q <= '0;
      wrq_rptr_q <= '0;
      wrq_count_q <= '0;
      wrq_last_addr_q <= '0;
      wr_issue_delay_q <= '0;
      wburst_len_q <= '0;
      wbeat_idx_q <= '0;
      wrsp_left_q <= '0;
      rd_wptr_q <= '0;
''')
 # insert write queue fifo update before write FSM comment/case
 marker2='''      unique case (wphase_q)
'''
 fifo='''      if (write_fire) begin
        wrq_addr_q[wrq_wptr_q] <= dma_addr_i;
        wrq_data_q[wrq_wptr_q] <= dma_wdata_i;
        wrq_be_q[wrq_wptr_q] <= dma_be_i;
        wrq_contig_q[wrq_wptr_q] <= (wrq_count_q != 0) &&
                                    (dma_addr_i == (wrq_last_addr_q + 64'd8));
        wrq_last_addr_q <= dma_addr_i;
        wrq_wptr_q <= ptr_next(wrq_wptr_q);
      end
      if (w_hs) wrq_rptr_q <= ptr_next(wrq_rptr_q);
      unique case ({write_fire, w_hs})
        2'b10: wrq_count_q <= wrq_count_q + 1'b1;
        2'b01: wrq_count_q <= wrq_count_q - 1'b1;
        default: wrq_count_q <= wrq_count_q;
      endcase
      if ((wphase_q != WIdle) || (wrq_count_q == 0) ||
          ((wrq_count_q != 0) && write_window_done)) wr_issue_delay_q <= '0;
      else if (wr_issue_delay_q < BurstWaitCount) wr_issue_delay_q <= wr_issue_delay_q + 1'b1;

'''
 assert marker2 in s, f+' case marker'
 s=s.replace(marker2,fifo+marker2,1)
 old='''        WIdle: begin
          aw_done_q <= 1'b0;
          w_done_q <= 1'b0;
          if (write_fire) begin
            waddr_q <= dma_addr_i;
            wdata_q <= dma_wdata_i;
            wbe_q <= dma_be_i;
            werr_q <= 1'b0;
            wphase_q <= WAddr;
          end
        end
        WAddr: begin
          if (mst_req_o.aw_valid && mst_resp_i.aw_ready) aw_done_q <= 1'b1;
          if (mst_req_o.w_valid && mst_resp_i.w_ready) w_done_q <= 1'b1;
          if ((aw_done_q || mst_resp_i.aw_ready) && (w_done_q || mst_resp_i.w_ready))
            wphase_q <= WWait;
        end
        WWait: begin
          if (mst_resp_i.b_valid) begin
            werr_q <= mst_resp_i.b.resp[1];
            wphase_q <= InvalEn ? WInv : WDone;
          end
        end
        WInv: begin
          if (inval_ready_i) wphase_q <= inval_done_i ? WDone : WInvWait;
        end
        WInvWait: begin
          if (inval_done_i) wphase_q <= WDone;
        end
        WDone: wphase_q <= WIdle;
'''
 new='''        WIdle: begin
          aw_done_q <= 1'b0;
          w_done_q <= 1'b0;
          wbeat_idx_q <= '0;
          if ((wrq_count_q != 0) && write_window_done) begin
            waddr_q <= wrq_head0;
            wburst_len_q <= wburst_len;
            werr_q <= 1'b0;
            wphase_q <= WAddr;
          end
        end
        WAddr: begin
          if (aw_hs) aw_done_q <= 1'b1;
          if (w_hs) begin
            wbeat_idx_q <= wbeat_idx_q + 1'b1;
            if (wbeat_idx_q == (wburst_len_q - 4'd1)) w_done_q <= 1'b1;
          end
          if ((aw_done_q || aw_hs) &&
              (w_done_q || (w_hs && (wbeat_idx_q == (wburst_len_q - 4'd1)))))
            wphase_q <= WWait;
        end
        WWait: begin
          if (mst_resp_i.b_valid) begin
            werr_q <= mst_resp_i.b.resp[1];
            wphase_q <= InvalEn ? WInv : WDone;
            wrsp_left_q <= wburst_len_q;
          end
        end
        WInv: begin
          if (inval_ready_i) begin
            if (inval_done_i) begin
              wphase_q <= WDone;
              wrsp_left_q <= wburst_len_q;
            end else begin
              wphase_q <= WInvWait;
            end
          end
        end
        WInvWait: begin
          if (inval_done_i) begin
            wphase_q <= WDone;
            wrsp_left_q <= wburst_len_q;
          end
        end
        WDone: begin
          if (wrsp_left_q <= 4'd1) wphase_q <= WIdle;
          else wrsp_left_q <= wrsp_left_q - 1'b1;
        end
'''
 assert old in s, f+' wfsm old'
 s=s.replace(old,new,1)
 wcrlf(p,s); print('updated',f)
