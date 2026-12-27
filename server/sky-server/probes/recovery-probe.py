"""Offline transaction/fencing probe, synthetic data only. Run with Python 3."""
import os, sqlite3, subprocess, sys, tempfile
from pathlib import Path

def connect(path):
    db = sqlite3.connect(path)
    db.execute("PRAGMA journal_mode=WAL")
    db.execute("PRAGMA synchronous=FULL")
    return db

if len(sys.argv)>1:
    db=connect(sys.argv[1])
    with db:
        db.execute("CREATE TABLE job(id TEXT PRIMARY KEY, rev INT, epoch INT, expires INT, step INT, state TEXT)")
        db.execute("CREATE TABLE outbox(id TEXT PRIMARY KEY, step INT)")
        db.execute("INSERT INTO job VALUES('J1',1,1,30,3,'running')")
        db.execute("INSERT INTO outbox VALUES('J1-1-3',3)")
    db.execute("UPDATE job SET step=4")
    db.execute("INSERT INTO outbox VALUES('J1-1-4',4)")
    os._exit(23)

with tempfile.TemporaryDirectory() as folder:
    path=str(Path(folder)/'probe.db')
    assert subprocess.run([sys.executable,__file__,path]).returncode==23
    db=connect(path)
    assert db.execute('SELECT step FROM job').fetchone()==(3,)
    assert db.execute('SELECT step FROM outbox').fetchall()==[(3,)]
    with db:
        assert db.execute("UPDATE job SET epoch=epoch+1,expires=61 WHERE expires<31 AND state='running'").rowcount==1
        assert db.execute("UPDATE job SET step=4 WHERE rev=1 AND epoch=1").rowcount==0
        assert db.execute("UPDATE job SET step=4 WHERE rev=1 AND epoch=2 AND step=3").rowcount==1
        db.execute("INSERT INTO outbox VALUES('J1-1-4',4)")
        db.execute("INSERT OR IGNORE INTO outbox VALUES('J1-1-4',4)")
    assert db.execute('SELECT step FROM outbox ORDER BY step').fetchall()==[(3,),(4,)]
    print('PASS crash after checkpoint 3, uncommitted 4 rolled back, simulated lease takeover, stale writer rejected, outbox unique')
    db.close()
