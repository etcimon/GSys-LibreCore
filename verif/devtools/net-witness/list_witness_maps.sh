pid=1882621
echo mapslarge
awk '$1~/^7/{print}' /proc/$pid/maps 2>/dev/null | sort -k2 -r | head -15
echo largest_rw
python3 - <<'PY'
pid='1882621'
rows=[]
for l in open(f'/proc/{pid}/maps'):
 p=l.split()
 if len(p)<6 or 'rw' not in p[1]:continue
 a,b=[int(x,16) for x in p[0].split('-')]
 rows.append((b-a,a,b,p[-1]))
for sz,a,b,n in sorted(rows,reverse=True)[:12]:print(hex(a),hex(b),hex(sz),n)
PY
