from pathlib import Path
for f in ['corev_apu/net/g6lc_net_txq.sv','build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/net/g6lc_net_txq.sv']:
 p=Path(f); s=p.read_bytes().decode().replace('\r\n','\n')
 def rep(a,b,n):
  global s
  if a not in s: raise SystemExit(f+' missing '+n)
  s=s.replace(a,b,1)
 rep('''    S_DADDR_REQ, S_DADDR_WAIT, S_DMETA_REQ, S_DMETA_WAIT,
    S_PAYLOAD_RUN, S_CHAIN,''','''    S_DADDR_REQ, S_DADDR_WAIT, S_DMETA_REQ, S_DMETA_WAIT,
    S_HDR0_REQ, S_HDR0_WAIT, S_HDR1_REQ, S_HDR1_WAIT,
    S_PAYLOAD_RUN, S_CHAIN,''','states')
 rep('''  logic [15:0] pkt_len_q, emit_pos_q;
  logic fault_q, drop_q;
''','''  logic [15:0] pkt_len_q, emit_pos_q;
  logic fault_q, drop_q;
  logic [7:0]  virtio_flags_q, virtio_gso_q;
  logic [15:0] csum_start_q, csum_offset_q;
  logic        csum_started_q;
''','decls')
 rep('''      S_PAYLOAD_RUN: begin
        mem_req_valid_o = !drop_q && !pl_full && (payload_left_q != 0);''','''      S_HDR0_REQ: begin
        mem_req_valid_o = 1'b1;
        mem_addr_o = desc_addr_q;
        mem_len_o = 3'd0; // virtio header bytes 0..7
      end
      S_HDR1_REQ: begin
        mem_req_valid_o = 1'b1;
        mem_addr_o = desc_addr_q + 64'd8;
        mem_len_o = 3'd2; // csum_offset bytes 8..9
      end
      S_PAYLOAD_RUN: begin
        mem_req_valid_o = !drop_q && !pl_full && (payload_left_q != 0);''','memreq')
 p.write_bytes(s.replace('\n','\r\n').encode())
 print('stageA',f)
