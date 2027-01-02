"""処理の途中で接続やサーバーを落とし、同じ番号で再送しても、ちょうど1回だけ記録されることを確かめる。

使い方: python3 operations/crash.py [秒数]
  - 接続の切断: 送信した直後に、無作為に psql を強制終了する(確定したかどうかを、送った側は知らない)
  - サーバーの停止: 負荷をかけたまま pg_ctl stop -m immediate(共有メモリを書き出さずに止める)と再起動を繰り返す

最後に、全ての番号が1回ずつ記録されたか、応答を受け取った処理が失われていないかを調べる。
OS やディスクの故障は再現していない。OS が書き込みを受け取った後の停電などは、この試験では分からない。
"""
import random
import sys
import threading
import time

from pg import ROOT, Cluster, Disconnected, Session, SqlError

SEAT = """
INSERT INTO station VALUES (1,'甲'),(2,'乙'); INSERT INTO train_run (train_name,service_date) SELECT '試験'||g,'2026-07-10' FROM generate_series(1,40) g;
INSERT INTO train_stop SELECT run_id,s,s,'2026-07-10 08:00+09'::timestamptz+s*interval '1 hour' FROM train_run,generate_series(1,2) s;
INSERT INTO run_seat (run_id,seat_no,seat_class) SELECT run_id,lpad(n::text,4,'0'),'ORDINARY' FROM train_run,generate_series(1,1000) n;
"""
INSURANCE = f"\\set QUIET on\n\\cd {ROOT}/insurance/sql\n\\i sample_rates.sql\n" + """
INSERT INTO party (name_kanji,name_kana) VALUES ('見本','ミホン'); INSERT INTO agency (agency_code,name) VALUES ('A','見本');
SELECT issue_policy('P-1',1,1,'2026-04-01 16:00',20,0,'MONTHLY',1,'{"registration_no":"見本","driver_age_cond":26,"usage_type":"LEISURE","vehicle_insured":1500000,"vehicle_deductible":50000}','a',p_recorded_at=>'2026-03-20');
INSERT INTO accident (accident_no,policy_id,occurred_at,reported_at) VALUES ('C-1',1,'2026-06-18','2026-06-19');
INSERT INTO claim (accident_id,coverage_code,claimant_id,docs_completed_at,due_date) VALUES (1,'VEHICLE',1,'2026-06-20','2026-07-19');
INSERT INTO assessment (claim_id,applied_version_id,known_at,decision,amount,assessed_by,approved_by) VALUES (1,1,'2026-06-22','PAY',1000000,'x','y');
"""
PARCEL = """
INSERT INTO terms_version (valid,unattended_ok,max_compensation,notice_days) VALUES ('[2020-01-01,)',true,300000,14);
INSERT INTO device (name) SELECT 'd'||g FROM generate_series(1,8) g; INSERT INTO parcel (tracking_no,contracted_on,declared_value) SELECT lpad(g::text,12,'0'),'2026-01-01',0 FROM generate_series(1,500) g;
"""
STAFF = "INSERT INTO client (name) VALUES ('見本'); INSERT INTO workplace (client_id,name) SELECT 1,'w'||g FROM generate_series(1,8) g;"

# 業種: (準備, 番号 w(接続)・n(連番) の処理を作る関数, 記録された番号と回数を返すSQL, 壊れていれば1以上になるSQL)
JOBS = {
    "seat-reservation": (SEAT, lambda w, n: f"SELECT hold_seat('{w}-{n}',{n % 40 + 1},1,2,'ORDINARY','2026-07-01 12:00+09');",
                         "SELECT request_id, count(*) FROM reservation JOIN seat_allocation USING (reservation_id) GROUP BY 1",
                         "SELECT count(*) FROM reservation r WHERE NOT EXISTS (SELECT 1 FROM seat_allocation a WHERE a.reservation_id = r.reservation_id)"),
    "insurance": (INSURANCE, lambda w, n: f"INSERT INTO claim_payment (assessment_id,request_id,amount,paid_at,booking_month) VALUES (1,'{w}-{n}',1,'2026-06-23','2026-06-01') ON CONFLICT DO NOTHING;",
                  "SELECT request_id, count(*) FROM claim_payment GROUP BY 1",
                  "SELECT (SELECT coalesce(sum(amount),0) <> count(*) FROM claim_payment)::int"),
    "parcel-delivery": (PARCEL, lambda w, n: "SELECT receive_scans('[" + ",".join(
        f'{{"device_id":{w + 1},"device_seq":{n * 3 + i},"tracking_no":"{(n * 7 + i * 101 + w) % 500 + 1:012d}","kind":"ARRIVED","occurred_at":"2026-04-01T10:{n // 60 % 60:02d}:{n % 60:02d}+09"}}' for i in range(3)) + "]');",
                        # 3件で1組。欠けていれば割り切れず、1にならない
                        "SELECT (device_id-1)||'-'||device_seq/3, count(*)/3.0 = 1 FROM scan_event GROUP BY 1", "SELECT count(*) FROM status_mismatch"),
    "staffing": (STAFF, lambda w, n: f"SELECT conclude_contract('{w}-{n}',{w + 1},'2032-01-01','2023-12-01','2023-12-02');",
                 "SELECT contract_no, count(*) FROM individual_contract GROUP BY 1",
                 "SELECT (SELECT count(*) FROM limit_notice) - (SELECT count(*) FROM individual_contract)"),
}
WORKERS = 2                                             # 業種ごとの接続数


class Worker(threading.Thread):
    def __init__(self, c, industry, w, stop, resend):
        super().__init__(daemon=True)
        self.c, self.db, self.make, self.w, self.stop, self.resend = c, industry.replace("-", "_"), JOBS[industry][1], w, stop, resend
        self.rng, self.acked, self.sent, self.cut, self.error = random.Random(f"{industry}{w}"), set(), 0, 0, None

    def run(self):
        s, n = None, 0
        try:
            while not self.stop.is_set():
                text, key = self.make(self.w, n), f"{self.w}-{n}"
                while True:
                    try:
                        s = s or Session(self.c, self.db)
                        self.sent += 1
                        s.send(text)
                        if self.rng.random() < 0.05:
                            time.sleep(self.rng.random() * 0.01)
                            raise Disconnected           # 応答を読まずに切る
                        s.result()
                        self.acked.add(key)
                        break
                    except Disconnected:
                        self.cut += 1
                        if s:
                            s.kill()
                        s = None
                        time.sleep(0.05)
                        if not self.resend:
                            break
                n += 1
        except Exception as e:                           # 想定外のエラーは試験の失敗にする
            self.error = e
        finally:
            self.total = n
            if s:
                s.kill()


def run(seconds, resend=True, **settings):
    with Cluster(**settings) as c:
        for industry, (setup, *_) in JOBS.items():
            db = industry.replace("-", "_")
            c.load(db, industry)
            c.sql(db, setup)
        stop = threading.Event()
        workers = [(i, Worker(c, i, w, stop, resend)) for i in JOBS for w in range(WORKERS)]
        for _, w in workers:
            w.start()
        for _ in range(4):
            time.sleep(seconds / 5)
            c.stop("immediate")
            c.start()
        time.sleep(seconds / 5)
        stop.set()
        for _, w in workers:
            w.join(30)
        result = {}
        for industry, (_, _, keys, broken) in JOBS.items():
            db, mine = industry.replace("-", "_"), [w for i, w in workers if i == industry]
            for w in mine:
                if w.error or w.is_alive():
                    raise RuntimeError(f"{industry}: {w.error!r}")
            found = dict(x.split("|") for x in c.sql(db, keys).splitlines())
            want = {f"{w.w}-{n}" for w in mine for n in range(w.total)}
            acked = set().union(*(w.acked for w in mine))
            result[industry] = dict(total=len(want), cut=sum(w.cut for w in mine), missing=len(want - found.keys()),
                                    twice=sum(v not in ("1", "t") for v in found.values()), lost=len(acked - found.keys()), broken=int(c.sql(db, broken)))
        return result


def main():
    seconds = int(sys.argv[1]) if len(sys.argv) > 1 else 20
    bad = 0
    print("再送あり(通常の設定)。サーバーを4回落とす")
    for industry, r in run(seconds).items():
        print(f"  {industry}: 処理 {r['total']}件、途中で切れた {r['cut']}回、記録なし {r['missing']}、二重 {r['twice']}、応答後に消えた {r['lost']}、不整合 {r['broken']}")
        bad += r["missing"] + r["twice"] + r["lost"] + r["broken"]
        bad += r["cut"] < 5                              # 切断が起きていなければ、試験になっていない
    print("synchronous_commit = off(比較のため。失敗には数えない)")
    for industry, r in run(seconds, resend=False, synchronous_commit="off", wal_writer_delay="'200ms'").items():
        print(f"  {industry}: 処理 {r['total']}件、応答後に消えた {r['lost']}、不整合 {r['broken']}")
        bad += r["broken"]                               # 失われることはあっても、壊れてはいけない
    sys.exit(bool(bad))


if __name__ == "__main__":
    main()
