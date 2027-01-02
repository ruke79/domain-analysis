"""負荷をかけたままスキーマを変え、利用者の待ち時間がどれだけ延びるかを測る。

使い方: python3 operations/online_ddl.py [読み取りの件数(既定 2,000,000)]
宅配の receive_scans() を一定の間隔(毎秒200回)で呼び続け、その間に DDL を流す。
待ち時間は「呼ぶ予定だった時刻」から数えるので、止まっている間にたまった分も入る。
"""
import glob
import subprocess
import sys
import tempfile
import threading
import time

from pg import Cluster, SqlError

DB, RATE, LEAD = "parcel", 200, 1.0                 # 負荷をかけ始めて LEAD 秒たってから DDL を始める
SLOW = ("行ごとに違う既定値", "3秒の集計", "lock_timeout")    # 負荷を長めにかける項目
LOAD = """\\set p random(1, 100000)
SELECT receive_scans(jsonb_build_array(jsonb_build_object('device_id', :client_id + 1, 'device_seq', nextval('load_seq'), 'tracking_no', lpad(:p::text, 12, '0'), 'kind', 'ARRIVED', 'occurred_at', now())));
"""


def setup(c, rows):
    c.load(DB, "parcel-delivery")
    c.sql(DB, f"""INSERT INTO terms_version (valid,unattended_ok,max_compensation,notice_days) VALUES ('[2020-01-01,)',true,300000,14);
INSERT INTO device (name) SELECT 'd'||g FROM generate_series(1,16) g; INSERT INTO depot (name) VALUES ('拠点');
INSERT INTO parcel (tracking_no,contracted_on,declared_value) SELECT lpad(g::text,12,'0'),'2026-01-01',0 FROM generate_series(1,100000) g;
CREATE SEQUENCE load_seq START 100000000;
SET session_replication_role = replica;          -- 大量に入れる間だけ、外部キーの確認と状態の更新を省く
INSERT INTO scan_event (device_id,device_seq,parcel_id,kind,depot_id,occurred_at,received_at) SELECT 1+g%16, g, 1+g%100000, 'ARRIVED', 1, '2026-01-01'::timestamptz + g*interval '1 second', '2026-01-01'::timestamptz + g*interval '1 second' FROM generate_series(1,{rows}) g;
SET session_replication_role = origin;
INSERT INTO parcel_status (parcel_id,kind,depot_id,occurred_at,device_id,device_seq)
SELECT DISTINCT ON (parcel_id) parcel_id,kind,depot_id,occurred_at,device_id,device_seq FROM scan_event ORDER BY parcel_id,occurred_at DESC,device_id DESC,device_seq DESC;
CREATE TABLE reason (reason_id int PRIMARY KEY); INSERT INTO reason VALUES (1);""")
    if c.sql(DB, "SELECT count(*) FROM status_mismatch") != "0":
        raise RuntimeError("準備の時点で、状態が食い違っている")
    c.sql(DB, "VACUUM ANALYZE")
    c.sql(DB, "CHECKPOINT")


def measure(c, steps, span):
    """steps は SQL の並び、または関数。(DDL の秒数, 最大の待ち ms, 100ms を超えた割合, 失敗) を返す。"""
    with tempfile.TemporaryDirectory() as d:
        open(f"{d}/load.sql", "w").write(LOAD)
        took, error = [], []

        def ddl():
            time.sleep(LEAD)
            t = time.time()
            try:
                steps(c) if callable(steps) else [c.sql(DB, s) for s in steps]
            except SqlError as e:
                error.append(e)
            took.append(time.time() - t)

        bench = subprocess.Popen(["pgbench", "-n", "-c", "16", "-j", "2", "-R", str(RATE), "-T", str(span), "-f", f"{d}/load.sql", "-l", "--log-prefix", f"{d}/log", DB],
                                 env=c.env, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True)
        th = threading.Thread(target=ddl)
        th.start()
        err = bench.communicate()[1]
        th.join()
        if error:
            raise error[0]
        if bench.returncode or "ERROR" in err:
            raise RuntimeError(err)
        if took[0] > span - LEAD - 0.5:
            raise RuntimeError(f"DDL が負荷より長くかかった({took[0]:.1f}秒)。件数を減らすか SLOW に足す")
        ms = [int(line.split()[2]) / 1000 for f in glob.glob(f"{d}/log.*") for line in open(f)]
        if len(ms) < RATE * span / 2:
            raise RuntimeError(f"負荷がかかっていない: {len(ms)}件 {err}")
        return took[0], max(ms), sum(x > 100 for x in ms) / len(ms)


def blocked_add(timeout):
    """長い集計が表を読んでいる間に、列を1つ足す。"""
    def go(c):
        reader = threading.Thread(target=c.sql, args=(DB, "BEGIN; SELECT count(*) FROM (SELECT 1 FROM scan_event LIMIT 1) x; SELECT pg_sleep(3); COMMIT;"))
        reader.start()
        time.sleep(0.3)
        for _ in range(100):
            try:
                c.sql(DB, (f"SET lock_timeout = '{timeout}'; " if timeout else "") + "ALTER TABLE scan_event ADD COLUMN memo text;")
                break
            except SqlError as e:
                if "lock timeout" not in str(e):
                    raise
                time.sleep(0.3)
        else:
            raise RuntimeError("列を足せなかった")
        reader.join()
    return go


CASES = [
    ("変更なし", ["SELECT pg_sleep(1)"], []),
    ("列を足す: 定数の既定値", ["ALTER TABLE scan_event ADD COLUMN x int NOT NULL DEFAULT 0"], ["ALTER TABLE scan_event DROP COLUMN x"]),
    ("列を足す: 行ごとに違う既定値", ["ALTER TABLE scan_event ADD COLUMN x uuid DEFAULT gen_random_uuid()"], ["ALTER TABLE scan_event DROP COLUMN x"]),
    ("  同じことを、列と既定値に分ける", ["ALTER TABLE scan_event ADD COLUMN x uuid", "ALTER TABLE scan_event ALTER COLUMN x SET DEFAULT gen_random_uuid()"], ["ALTER TABLE scan_event DROP COLUMN x"]),
    ("CHECK を足す", ["ALTER TABLE scan_event ADD CONSTRAINT x CHECK (occurred_at > '2000-01-01')"], ["ALTER TABLE scan_event DROP CONSTRAINT x"]),
    ("  NOT VALID で足してから検証", ["ALTER TABLE scan_event ADD CONSTRAINT x CHECK (occurred_at > '2000-01-01') NOT VALID", "ALTER TABLE scan_event VALIDATE CONSTRAINT x"], ["ALTER TABLE scan_event DROP CONSTRAINT x"]),
    ("NOT NULL にする", ["ALTER TABLE scan_event ALTER COLUMN clock_offset SET NOT NULL"], ["ALTER TABLE scan_event ALTER COLUMN clock_offset DROP NOT NULL"]),
    ("  検証済みの CHECK を使う", ["ALTER TABLE scan_event ADD CONSTRAINT x CHECK (clock_offset IS NOT NULL) NOT VALID", "ALTER TABLE scan_event VALIDATE CONSTRAINT x",
                          "ALTER TABLE scan_event ALTER COLUMN clock_offset SET NOT NULL", "ALTER TABLE scan_event DROP CONSTRAINT x"], []),
    ("索引を作る", ["CREATE INDEX x ON scan_event (received_at)"], ["DROP INDEX x"]),
    ("  CONCURRENTLY で作る", ["CREATE INDEX CONCURRENTLY x ON scan_event (received_at)"], ["DROP INDEX x"]),
    ("外部キーを足す", ["ALTER TABLE scan_event ADD CONSTRAINT x FOREIGN KEY (reason_id) REFERENCES reason"], ["ALTER TABLE scan_event DROP CONSTRAINT x"]),
    ("  NOT VALID で足してから検証", ["ALTER TABLE scan_event ADD CONSTRAINT x FOREIGN KEY (reason_id) REFERENCES reason NOT VALID", "ALTER TABLE scan_event VALIDATE CONSTRAINT x"], ["ALTER TABLE scan_event DROP CONSTRAINT x"]),
    ("3秒の集計の最中に列を足す", blocked_add(None), ["ALTER TABLE scan_event DROP COLUMN memo"]),
    ("  lock_timeout 50ms で再試行", blocked_add("50ms"), ["ALTER TABLE scan_event DROP COLUMN memo"]),
]


def main():
    rows = int(sys.argv[1]) if len(sys.argv) > 1 else 2_000_000
    with Cluster(shared_buffers="'256MB'", max_wal_size="'4GB'", checkpoint_timeout="'30min'") as c:
        setup(c, rows)
        c.sql(DB, "ALTER TABLE scan_event ALTER COLUMN clock_offset DROP NOT NULL; ALTER TABLE scan_event ADD COLUMN reason_id int DEFAULT 1")
        print(f"scan_event {rows:,}件、{c.sql(DB, 'SELECT pg_size_pretty(pg_total_relation_size($$scan_event$$))')}、毎秒{RATE}回")
        for title, steps, undo in CASES:
            took, top, slow = measure(c, steps, 8 if any(w in title for w in SLOW) else 3)
            print(f"{title}: DDL {took:.2f}秒、最大の待ち {top:,.0f}ms、100ms超 {slow:.1%}", flush=True)
            for s in undo:
                c.sql(DB, s)
        if c.sql(DB, "SELECT count(*) FROM status_mismatch") != "0":
            sys.exit("変更の間に、状態が食い違った")


main()
