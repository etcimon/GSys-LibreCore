from pathlib import Path

def write_crlf(p,s):
    s=s.replace('\r\n','\n')
    p.write_bytes(s.replace('\n','\r\n').encode())

for f in ['corev_apu/net/g6lc_net_dma64.sv','build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/net/g6lc_net_dma64.sv']:
    p=Path(f); s=p.read_text()
    s=s.replace('// request order. Writes remain serialized until completion, preserving the\n// virtio used-ring publication and cache-invalidation ordering contract.\n','// request order. Write acceptance may pipeline while completion responses are\n// counted in order; the downstream AXI adapter remains the read/write ordering\n// barrier that preserves virtio publication and cache-invalidation ordering.\n')
    s=s.replace('  logic wr_active_q;\n  logic read_full, req_fire, read_fire, write_fire, read_rsp;\n','  logic [PtrW:0] wr_count_q;\n  logic read_full, write_full, req_fire, read_fire, write_fire, read_rsp, write_rsp;\n')
    s=s.replace('  assign read_full = rd_count_q == ReadDepthCount;\n','  assign read_full = rd_count_q == ReadDepthCount;\n  assign write_full = wr_count_q == ReadDepthCount;\n')
    s=s.replace('(!mem_req_write_i || (!wr_active_q && (rd_count_q == 0)))','(!mem_req_write_i || ((rd_count_q == 0) && !write_full))')
    s=s.replace('  assign read_rsp = dma_rvalid_i && !wr_active_q;\n','  assign write_rsp = dma_rvalid_i && (wr_count_q != 0);\n  assign read_rsp = dma_rvalid_i && (wr_count_q == 0);\n')
    s=s.replace("      wr_active_q <= 1'b0;\n","      wr_count_q <= '0;\n")
    old="""      if (write_fire) wr_active_q <= 1'b1;
      if (dma_rvalid_i && wr_active_q) begin
        wr_active_q <= 1'b0;
        mem_rsp_valid_o <= 1'b1;
        mem_rdata_o <= 64'h0;
      end
"""
    new="""      if (write_rsp) begin
        mem_rsp_valid_o <= 1'b1;
        mem_rdata_o <= 64'h0;
      end
"""
    if old not in s: raise SystemExit('write block missing '+f)
    s=s.replace(old,new,1)
    old2="""      unique case ({read_fire, read_rsp})
        2'b10: rd_count_q <= rd_count_q + 1'b1;
        2'b01: rd_count_q <= rd_count_q - 1'b1;
        default: rd_count_q <= rd_count_q;
      endcase
"""
    new2=old2+"""      unique case ({write_fire, write_rsp})
        2'b10: wr_count_q <= wr_count_q + 1'b1;
        2'b01: wr_count_q <= wr_count_q - 1'b1;
        default: wr_count_q <= wr_count_q;
      endcase
"""
    if old2 not in s: raise SystemExit('count block missing '+f)
    s=s.replace(old2,new2,1)
    write_crlf(p,s)
    print('updated',f)
