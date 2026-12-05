import sqlite3
db = sqlite3.connect("/opt/testharness/tracedb/hyp8-trace.sqlite")
c = db.cursor()
tables = [r[0] for r in c.execute("select name from sqlite_master where type='table'")]
print("TABLES", tables[:14])
