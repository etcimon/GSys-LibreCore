pid=1569250
awk '$1~/-/{split($1,a,"-"); sz=strtonum("0x" a[2])-strtonum("0x" a[1]); if(sz>8*1024*1024) printf "%s size=%.1fMB %s\n",$1,sz/1048576,$6}' /proc/$pid/maps | head -80
