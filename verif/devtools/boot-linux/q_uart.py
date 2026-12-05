import sqlite3, sys
db = sqlite3.connect('/opt/testharness/tracedb/hyp8-trace.sqlite')
c = db.cursor()
# tables
tabs = [r[0] for r in c.execute("select name from sqlite_master where type='table'")]
print('TABLES', ','.join(tabs[:12]))
# find the fast-openwrt run
for r in c.execute("select id, tag from runs where tag like '%fast-openwrt%' limit 3"):
    print('RUN', r)
