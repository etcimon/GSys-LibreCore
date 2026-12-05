from pathlib import Path
p=Path('verif/regress/remote/run_mc_int2_review.py')
s=p.read_text()
s=s.replace('l3_pf_cand/l3_pf_wait/l3_pf_noport/l3_pf_probebusy starvation levels.',
            'l3_pf_cand/l3_pf_wait/l3_pf_noport/l3_pf_probebusy starvation levels, followed by the one-hot l3_pf_dtag/l3_pf_dinflt/l3_pf_dwtrk/l3_pf_dway/l3_pf_dmshr drop-cause pulses.',1)
old="""                      r'(?: l3_pf_cand=(\\d+) l3_pf_wait=(\\d+)'
                      r' l3_pf_noport=(\\d+) l3_pf_probebusy=(\\d+))?', text)"""
new="""                      r'(?: l3_pf_cand=(\\d+) l3_pf_wait=(\\d+)'
                      r' l3_pf_noport=(\\d+) l3_pf_probebusy=(\\d+))?'
                      r'(?: l3_pf_dtag=(\\d+) l3_pf_dinflt=(\\d+)'
                      r' l3_pf_dwtrk=(\\d+) l3_pf_dway=(\\d+)'
                      r' l3_pf_dmshr=(\\d+))?', text)"""
assert old in s
s=s.replace(old,new,1)
old="""            'l3_pf_probebusy': int(match.group(31)) if match.group(31) else None}"""
new="""            'l3_pf_probebusy': int(match.group(31)) if match.group(31) else None,
            'l3_pf_dtag': int(match.group(32)) if match.group(32) else None,
            'l3_pf_dinflt': int(match.group(33)) if match.group(33) else None,
            'l3_pf_dwtrk': int(match.group(34)) if match.group(34) else None,
            'l3_pf_dway': int(match.group(35)) if match.group(35) else None,
            'l3_pf_dmshr': int(match.group(36)) if match.group(36) else None}"""
assert old in s
s=s.replace(old,new,1)
p.write_text(s)
print('parser drop-cause fields installed')
