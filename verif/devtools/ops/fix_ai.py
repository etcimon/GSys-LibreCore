p='/mnt/e/cva6/build-platform/workspace/build/autoingest.sh'
s=open(p).read()
old='    ls "$d"/run-hyp8.log "$d"/smokes-results.json "$d"/mc-directed-results.json >/dev/null 2>&1 || continue\n'
new='''    have=0
    for f in run-hyp8.log smokes-results.json mc-directed-results.json; do
      [ -e "$d/$f" ] && have=1
    done
    [ "$have" = 1 ] || continue
'''
assert s.count(old)==1; open(p,'w').write(s.replace(old,new)); print('patched')
