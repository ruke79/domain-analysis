"""荷物の順に並べて記録する receive_scans() と、端末が読み取った順のまま記録する版を、同時に実行して比べる。

使い方: schema.sql を流した空の DB に対して python3 verify/deadlock.py <DB名> [秒数] [接続数]
接続先は PGHOST などの環境変数で指定する。pgbench(PostgreSQL 15 以降)を使う。
試験用のデータと関数を DB に残すので、使い捨ての DB で実行すること。

採用した版でデッドロックが起きるか、どちらかの版で状態の食い違いが出れば失敗とする。
"""
import re
import subprocess
import sys
import tempfile

SETUP = r"""
INSERT INTO terms_version (valid,unattended_ok,max_compensation,notice_days) VALUES ('[2020-01-01,)',true,300000,14);
INSERT INTO device (name) SELECT 't'||g FROM generate_series(1,200) g;
INSERT INTO parcel (tracking_no,contracted_on,declared_value) SELECT lpad(g::text,12,'0'),'2026-01-01',0 FROM generate_series(1,200) g;
CREATE SEQUENCE test_seq;
-- 採用した関数の定義から、記録する順だけを変えた版を作る。
-- ORDER BY を消すだけでは足りない。実行計画が荷物の表を端から読むと、偶然に順序がそろう
DO $do$
DECLARE v_src text := pg_get_functiondef('receive_scans(jsonb)'::regprocedure); v_old text := 'ORDER BY p.parcel_id, e.occurred_at';
BEGIN
  IF position(v_old IN v_src) = 0 THEN RAISE EXCEPTION '並べ替えの箇所が見つからない'; END IF;
  EXECUTE replace(replace(v_src, v_old, 'ORDER BY e.device_seq'), 'receive_scans(', 'receive_scans_by_seq(');
END $do$;
-- 200個の荷物から無作為に20個を選び、無作為な順で送る
CREATE FUNCTION test_batch(p_client int) RETURNS jsonb LANGUAGE sql VOLATILE AS $$
  SELECT jsonb_agg(jsonb_build_object('device_id', p_client + 1, 'device_seq', nextval('test_seq'), 'tracking_no', tracking_no,
                                      'kind', 'ARRIVED', 'occurred_at', now() - random() * interval '1 day'))
  FROM (SELECT tracking_no FROM parcel ORDER BY random() LIMIT 20) x
$$;
"""


def psql(db, sql):
    out = subprocess.run(["psql", "-XAtq", "-v", "ON_ERROR_STOP=1", "-d", db], input=sql, text=True, capture_output=True)
    if out.returncode:
        sys.exit(out.stderr)
    return out.stdout.strip()


def run(db, func, seconds, clients):
    with tempfile.NamedTemporaryFile("w", suffix=".pgbench") as f:
        f.write(f"SELECT {func}(test_batch(:client_id));\n")
        f.flush()
        out = subprocess.run(["pgbench", "-n", "-d", db, "-f", f.name, "-c", str(clients), "-j", "4", "-T", str(seconds),
                              "--max-tries=1", "--failures-detailed"], text=True, capture_output=True)
    if out.returncode:
        sys.exit(out.stderr)
    done = int(re.search(r"actually processed: (\d+)", out.stdout)[1])
    dead = int(re.search(r"deadlock failures: (\d+)", out.stdout)[1])
    return done, dead, int(psql(db, "SELECT count(*) FROM status_mismatch"))


def main():
    db = sys.argv[1]
    seconds = int(sys.argv[2]) if len(sys.argv) > 2 else 8
    clients = int(sys.argv[3]) if len(sys.argv) > 3 else 16
    psql(db, SETUP)
    ok = True
    for label, func in (("荷物の順(採用)", "receive_scans"), ("読み取った順のまま", "receive_scans_by_seq")):
        done, dead, mismatch = run(db, func, seconds, clients)
        print(f"{label}: 処理できた {done}件({done / seconds:.0f}件/秒)、デッドロック {dead}件、状態の食い違い {mismatch}件")
        ok &= mismatch == 0 and (func != "receive_scans" or dead == 0)
    sys.exit(not ok)


main()
