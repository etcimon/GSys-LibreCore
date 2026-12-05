from pathlib import Path
D = 'build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/src/g6lc_axi_lrsc.sv'
for f in ('corev_apu/src/g6lc_axi_lrsc.sv', D):
    p = Path(f)
    raw = p.read_bytes()
    crlf = b'\r\n' in raw
    s = raw.decode('utf-8').replace('\r\n', '\n')

    def rep(a, b):
        global s
        assert s.count(a) == 1, (f, a)
        s = s.replace(a, b)

    rep("  logic [OW-1:0] nar, naw, nwl;\n",
        "  logic [OW-1:0] naw, nwl;\n"
        "  // Reads owed to the slave port: forwarded ARs plus R-producing atomics\n"
        "  // (AWATOP[5]: AtomicLoad/Swap/Compare). The AMO adapter below this monitor\n"
        "  // answers those with an injected single-beat R and no AR ever crosses\n"
        "  // here, so counting ARs alone let each such R pop an entry that was never\n"
        "  // pushed: nar wrapped below zero and, eight atomics later, sat on MaxOut\n"
        "  // with nothing outstanding -- ar_room low forever, every DRAM read of the\n"
        "  // SoC refused (mc_cas_lock_handoff / zacas_amocas_d wedge). One bit wider\n"
        "  // than naw: an AR and an atomic AW may both handshake at MaxOut-1.\n"
        "  logic [OW:0]   nar;\n")
    rep("  wire ar_room  = nar != OW'(MaxOut);\n",
        "  wire ar_room  = nar < (OW+1)'(MaxOut);\n"
        "  // An atomic that returns read data needs a read slot as well as a write\n"
        "  // slot (same rule as the xbar demux, which injects it into its AR counter).\n"
        "  wire aw_atop_r = slv.aw_atop[5];\n")
    rep("  wire aw_fwd   = !aw_drop && aw_room && !sc_drop && !inj_b;\n",
        "  wire aw_fwd   = !aw_drop && aw_room && !sc_drop && !inj_b &&\n"
        "                  (!aw_atop_r || ar_room);\n")
    rep("  wire aw_fwd_hs = aw_hs && !aw_drop;\n",
        "  wire aw_fwd_hs = aw_hs && !aw_drop;\n"
        "  wire atop_r_hs = aw_fwd_hs && aw_atop_r;\n")
    rep("      unique case ({ar_hs, r_hs})\n"
        "        2'b10: nar <= nar + OW'(1);\n"
        "        2'b01: nar <= nar - OW'(1);\n"
        "        default: ;\n"
        "      endcase\n",
        "      nar <= nar + (OW+1)'(ar_hs) + (OW+1)'(atop_r_hs) - (OW+1)'(r_hs);\n")
    rep("  // pragma translate_off\n"
        "  // The table must never hold two entries for one address:",
        "  // pragma translate_off\n"
        "  // Every R-last answers a counted AR or a counted R-producing atomic.\n"
        "  always_ff @(posedge clk_i) begin\n"
        "    if (rst_ni && r_hs)\n"
        "      g6lc_axi_lrsc_r_owed: assert (nar != '0)\n"
        "        else $error(\"g6lc_axi_lrsc: R-last id=%0d with no read outstanding\", slv.r_id);\n"
        "  end\n"
        "  // The table must never hold two entries for one address:")
    if crlf:
        s = s.replace('\n', '\r\n')
    p.write_bytes(s.encode('utf-8'))
    print('patched', f, 'crlf' if crlf else 'lf')
