import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
q="select r.tag,e.etype,e.pc,e.cycle,count(*),max(a.since_ack),max(a.series_max_ack) from event_analysis a join event e on e.id=a.event_id join run r on r.id=a.run_id where a.bucket='primary-candidate' group by r.tag,e.etype,e.pc,e.cycle order by count(*) desc,max(a.series_max_ack) desc limit 80"
cmd="sqlite3 -header -column /opt/testharness/tracedb/hyp8-trace.sqlite '"+q+"'"
r=th.Remote(th.HOST); r.start_master()
p=r.run(cmd,check=False,capture=True,timeout=30)
print(p.stdout); print(p.stderr,file=sys.stderr)
r.close()
