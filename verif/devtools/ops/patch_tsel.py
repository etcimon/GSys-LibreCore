from pathlib import Path
H = 'build-platform/workspace/hyp/hyp_redesign_core_8fo4/core/smt/g6lc_thread_select.sv'
N = 'core/smt/g6lc_thread_select.sv'
NOTE = (
"      // I4bg: after lui/addi t0, suppress *quantum/starve* only so one more\n"
"      // fetch can take the cave tail. Miss-switch still fires (I4bh\n"
"      // also-miss lost the nat cookie).\n"
"      // The deferral is one fetch, once: t0_imm_i re-arms t0_extra_q on every\n"
"      // `li t0` issue, and a resident loop that opens with one (OpenSBI\n"
"      // _wait_for_boot_hart: li t0,2 ... div x3 ... bne) has it set at every\n"
"      // fetch_fire, the only cycle the quantum predicate is evaluated. Unbounded,\n"
"      // the quantum switch was suppressed forever and the boot hart never ran\n"
"      // again (fw_payload: hart 0 frozen at 6333 retired from cycle ~32k).\n"
"      // t0_defer_q records the deferral already granted to this resident; a\n"
"      // switch taken with t0_extra_q set banks smt_t0_next (I4bi), as the\n"
"      // miss-switch always has.\n")
for f, sw, rq, rs in ((H, 'do_g1', 'rq_g1', 'rs_g1'), (N, 'do_switch', 'reason_quantum', 'reason_starve')):
    p = Path(f); raw = p.read_bytes(); crlf = b'\r\n' in raw
    s = raw.decode('utf-8').replace('\r\n', '\n')
    def rep(a, b, n=1):
        global s
        assert s.count(a) == n, (f, a, s.count(a))
        s = s.replace(a, b)
    rep("    logic       t0_extra_q, t0_extra_d;\n",
        "    logic       t0_extra_q, t0_extra_d;\n"
        "    logic       t0_defer_q, t0_defer_d;\n")
    old_hdr = ("      // I4bg: after lui/addi t0, suppress *quantum/starve* only so one more\n"
               "      // fetch can take the cave tail. Miss-switch still fires (I4bh\n"
               "      // also-miss lost the nat cookie).\n")
    cond = f"      if (t0_extra_q && {sw} && ({rq} || {rs})) begin\n"
    i = s.index(cond); j = s.index("      end\n", i) + len("      end\n")
    body = s[i:j]
    assert s.count(old_hdr) == 1 and s.index(old_hdr) + len(old_hdr) == i, f
    new_body = (
        "      t0_defer_d = t0_defer_q;\n"
        "`ifdef G6LC_MUT_SMT_T0_DEFER_UNBOUNDED\n"
        "      // Leaf-bench mutation (tb_g6lc_thread_select_t0): the pre-fix gate.\n"
        + cond +
        "`else\n"
        + cond.replace(")) begin\n", ") && !t0_defer_q) begin\n") +
        "`endif\n"
        + body[len(cond):-len("      end\n")] +
        "        t0_defer_d = 1'b1;\n"
        "      end\n")
    s = s[:s.index(old_hdr)] + NOTE + new_body + s[j:]
    # state: reset, update (cleared when the resident changes or is held)
    rep("        t0_extra_q       <= 1'b0;\n        t0_bank_q        <= 1'b0;\n",
        "        t0_extra_q       <= 1'b0;\n        t0_defer_q       <= 1'b0;\n        t0_bank_q        <= 1'b0;\n")
    rep("        t0_extra_q       <= t0_extra_d;\n",
        "        t0_extra_q       <= t0_extra_d;\n"
        "        t0_defer_q       <= (do_switch || hold_i) ? 1'b0 : t0_defer_d;\n")
    p.write_bytes((s.replace('\n', '\r\n') if crlf else s).encode('utf-8'))
    print('patched', f)
