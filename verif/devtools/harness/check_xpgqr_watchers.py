import os
os.system("pgrep -af 'mc-directed-l3pf4xpgqr|auto.*xpgqr|hyp8-witness-l3pf4xpgqr' | head -20")
print('auto_xpgqr_log')
try: print(open('/opt/testharness/runs/nonexistent').read())
except: pass
