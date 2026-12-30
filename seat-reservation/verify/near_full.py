"""満席に近い列車で予約と取消を同時に続け、デッドロックが起きないことを確かめる。

使い方: schema.sql を流した空の DB に対して python3 verify/near_full.py <DB名> [秒数] [接続数]
接続先は PGHOST などの環境変数で指定する。pgbench(PostgreSQL 15 以降)を使う。
試験用のデータと関数を DB に残すので、使い捨ての DB で実行すること。

席に余裕がある測定(sql/bench.pgbench)では見えない。探した席をロックしたら既に売れていた、という場面が
続くときに、前の席のロックを持ったまま次の席を待つ実装だと、互いに待ち合ってデッドロックになる。
"""
import re
import subprocess
import sys
import tempfile

SETUP = """
INSERT INTO station SELECT g, 'S'||g FROM generate_series(1,10) g;
INSERT INTO train_run (train_name, service_date) VALUES ('T','2030-01-01');
INSERT INTO train_stop SELECT 1, g, g, '2030-01-01 10:00+09'::timestamptz + g*interval '10 min' FROM generate_series(1,10) g;
INSERT INTO run_seat SELECT 1, to_char(g,'FM000'), 'ORDINARY' FROM generate_series(1,20) g;
-- 満席は正常な結果なので、数えずに終える
CREATE FUNCTION test_hold(p_from int, p_len int) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  PERFORM hold_seat(gen_random_uuid()::text, 1, p_from, least(10, p_from + p_len), 'ORDINARY', '2029-12-20');
EXCEPTION WHEN no_data_found THEN NULL;
END $$;
CREATE FUNCTION test_cancel() RETURNS void LANGUAGE plpgsql AS $$
DECLARE v_id bigint;
BEGIN
  SELECT reservation_id INTO v_id FROM reservation WHERE status = 'HELD' ORDER BY random() LIMIT 1 FOR UPDATE SKIP LOCKED;
  IF FOUND THEN PERFORM cancel_reservation(v_id, '2029-12-20'); END IF;
END $$;
"""
SCRIPT = "\\set f random(1, 9)\n\\set l random(1, 9)\nSELECT test_hold(:f, :l);\n\\if :f < 7\nSELECT test_cancel();\n\\endif\n"
CHECK = """
SELECT (SELECT count(*) FROM seat_allocation a JOIN seat_allocation b ON a.seat_no = b.seat_no AND a.allocation_id < b.allocation_id AND a.segment && b.segment
        WHERE a.released_at IS NULL AND b.released_at IS NULL),
       (SELECT count(*) FROM reservation)
"""


def psql(db, sql):
    out = subprocess.run(["psql", "-XAtq", "-v", "ON_ERROR_STOP=1", "-d", db], input=sql, text=True, capture_output=True)
    if out.returncode:
        sys.exit(out.stderr)
    return out.stdout.strip()


def main():
    db = sys.argv[1]
    seconds = int(sys.argv[2]) if len(sys.argv) > 2 else 10
    clients = int(sys.argv[3]) if len(sys.argv) > 3 else 16
    psql(db, SETUP)
    with tempfile.NamedTemporaryFile("w", suffix=".pgbench") as f:
        f.write(SCRIPT)
        f.flush()
        out = subprocess.run(["pgbench", "-n", "-d", db, "-f", f.name, "-c", str(clients), "-j", "4", "-T", str(seconds),
                              "--max-tries=1", "--failures-detailed"], text=True, capture_output=True)
    if out.returncode:
        sys.exit(out.stderr)
    done = int(re.search(r"actually processed: (\d+)", out.stdout)[1])
    dead = int(re.search(r"deadlock failures: (\d+)", out.stdout)[1])
    failed = int(re.search(r"number of failed transactions: (\d+)", out.stdout)[1])
    overlap, held = map(int, psql(db, CHECK).split("|"))
    print(f"処理 {done}件({done / seconds:.0f}件/秒)、予約できた {held}件、デッドロック {dead}件、その他の失敗 {failed - dead}件、二重販売 {overlap}件")
    sys.exit(bool(failed or overlap or not held))


main()
