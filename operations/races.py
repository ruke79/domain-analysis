"""時間の境目での競合。二つの接続を決まった順で動かし、片方が確定する前にもう片方を走らせる。

使い方: python3 operations/races.py
待ち時間に頼らず、後の処理が本当にロックで止まったことを pg_blocking_pids で確かめてから先へ進む。
"""
import sys
import time

from pg import Cluster, Session, SqlError

CASES = []


def case(industry, title):
    return lambda f: CASES.append((industry, title, f))


def overlap(c, db, first, second, level, first_level=None):
    """first を実行して確定しないまま second を送り、first を確定させる。それぞれの結果(失敗ならエラー文)と、待ったかを返す。"""
    a, b = Session(c, db), Session(c, db)
    try:
        for s, lv in ((a, first_level or level), (b, level)):
            s.do(f"BEGIN ISOLATION LEVEL {lv}; SELECT 1;")          # REPEATABLE READ ではここで見える範囲が決まる
        pid = b.do("SELECT pg_backend_pid();")
        try:
            r1 = a.do(first)
        except SqlError as e:
            r1 = e
        b.send(second)
        waited = False
        for _ in range(100):
            state = c.sql(db, f"SELECT cardinality(pg_blocking_pids({pid})) > 0, state LIKE 'idle%' FROM pg_stat_activity WHERE pid = {pid}")
            waited = state.startswith("t")
            if waited or state.endswith("|t"):
                break
            time.sleep(0.02)
        a.do("COMMIT;")
        try:
            r2 = b.result()
        except SqlError as e:
            r2 = e
        b.do("COMMIT;")
        return r1, r2, waited
    finally:
        a.kill()
        b.kill()


def retryable(r):
    return isinstance(r, SqlError) and "could not serialize" in str(r)


def check(ok, why):
    if not ok:
        raise AssertionError(why)


# --- 損害保険 ---------------------------------------------------------


def insurance_claim(c, db):
    """査定 1,000円の請求を1件作る。契約の計算は試験に関係しないので、版を参照しない査定にはできる範囲で最小限を入れる。"""
    c.sql(db, f"\\set QUIET on\n\\cd {c.root}/insurance/sql\n\\i sample_rates.sql\n" + """
INSERT INTO party (name_kanji,name_kana) VALUES ('見本','ミホン'); INSERT INTO agency (agency_code,name) VALUES ('A','見本');
SELECT issue_policy('P-1',1,1,'2026-04-01 16:00',20,0,'MONTHLY',1,'{"registration_no":"見本","driver_age_cond":26,"usage_type":"LEISURE","vehicle_insured":1500000,"vehicle_deductible":50000}','a',p_recorded_at=>'2026-03-20');
INSERT INTO accident (accident_no,policy_id,occurred_at,reported_at) VALUES ('C-1',1,'2026-06-18','2026-06-19');
INSERT INTO claim (accident_id,coverage_code,claimant_id,docs_completed_at,due_date) VALUES (1,'VEHICLE',1,'2026-06-20','2026-07-19');
INSERT INTO assessment (claim_id,applied_version_id,known_at,decision,amount,assessed_by,approved_by) VALUES (1,1,'2026-06-22','PAY',1000,'x','y');
""")


@case("insurance", "計上の途中で月次締めを始める")
def _(c, db, level):
    insurance_claim(c, db)
    r1, r2, waited = overlap(c, db, "INSERT INTO reserve_movement (claim_id,delta,reason,moved_at,booking_month) VALUES (1,700,'OPEN',now(),'2026-06-01');",
                             "SELECT reserve FROM close_month('2026-06-01');", level)
    if level == "REPEATABLE READ":
        check(isinstance(r2, SqlError), "REPEATABLE READ の締めは拒否する約束")
    else:
        check(waited and r2 == "700", f"締めの集計に、確定を待った計上が入っていない: {r2}")


@case("insurance", "月次締めの途中で同じ月に計上する")
def _(c, db, level):
    insurance_claim(c, db)
    _, r2, waited = overlap(c, db, "SELECT close_month('2026-06-01');",
                            "INSERT INTO reserve_movement (claim_id,delta,reason,moved_at,booking_month) VALUES (1,700,'OPEN',now(),'2026-06-01');", level, "READ COMMITTED")
    check(waited and isinstance(r2, SqlError) and ("締め済み" in str(r2) or retryable(r2)), f"締めた月に計上できた: {r2}")
    check(c.sql(db, "SELECT count(*) FROM reserve_movement") == "0", "締めた月に計上が残った")


@case("insurance", "同じ支払依頼を同時に2回送る")
def _(c, db, level):
    insurance_claim(c, db)
    pay = "INSERT INTO claim_payment (assessment_id,request_id,amount,paid_at,booking_month) VALUES (1,'PAY-1',600,now(),'2026-06-01') ON CONFLICT DO NOTHING;"
    r1, r2, _ = overlap(c, db, pay, pay, level)
    check(not isinstance(r2, SqlError) or retryable(r2), r2)
    check(c.sql(db, "SELECT sum(amount) FROM claim_payment") == "600", "二重に支払った")


@case("insurance", "合わせると査定額を超える支払を同時に行う")
def _(c, db, level):
    insurance_claim(c, db)
    pay = "INSERT INTO claim_payment (assessment_id,request_id,amount,paid_at,booking_month) VALUES (1,'PAY-%d',600,now(),'2026-06-01');"
    overlap(c, db, pay % 1, pay % 2, level)
    check(c.sql(db, "SELECT sum(amount) FROM claim_payment") == "600", "査定額を超えて支払った")


# --- 座席予約 ---------------------------------------------------------
SEAT = """
INSERT INTO station VALUES (1,'甲'),(2,'乙'); INSERT INTO train_run (train_name,service_date) VALUES ('試験1号','2026-07-10');
INSERT INTO train_stop VALUES (1,1,1,'2026-07-10 08:00+09'),(1,2,2,'2026-07-10 10:00+09');
INSERT INTO run_seat (run_id,seat_no,seat_class) VALUES (1,'01A','ORDINARY'); INSERT INTO fare VALUES (1,2,'ORDINARY','[2026-01-01,)',5000);
SELECT hold_seat('A',1,1,2,'ORDINARY','2026-07-01 12:00+09');
"""
BUY = "SELECT purchase(1,'2026-07-01 12:09:59+09');"                       # 期限の1秒前
TAKE = "SELECT hold_seat('B',1,1,2,'ORDINARY','2026-07-01 12:10:01+09');"  # 期限の1秒後


def one_owner(c, db, want):
    n = c.sql(db, "SELECT count(*), count(*) FILTER (WHERE r.request_id='A' AND r.status='TICKETED') FROM seat_allocation a JOIN reservation r USING (reservation_id) WHERE a.released_at IS NULL")
    sales = c.sql(db, "SELECT count(*) FROM payment_entry")
    check(n == want, f"席の持ち主が違う: {n}")
    check(sales == n[2], f"売上と席の持ち主が合わない: 席 {n}、売上 {sales}件")


@case("seat-reservation", "期限の直前の購入が確定する前に、期限切れとみなした人が取りにくる")
def _(c, db, level):
    c.sql(db, SEAT)
    overlap(c, db, BUY, TAKE, level)
    one_owner(c, db, "1|1")          # 期限内に始めた購入が勝つ


@case("seat-reservation", "期限切れの席を取った処理が確定する前に、元の人が購入する")
def _(c, db, level):
    c.sql(db, SEAT)
    overlap(c, db, TAKE, BUY, level)
    one_owner(c, db, "1|0")          # 先に取った人が勝ち、元の人は購入できない


# --- 人材派遣 ---------------------------------------------------------
STAFF = """
INSERT INTO client (name) VALUES ('見本'); INSERT INTO workplace (client_id,name) VALUES (1,'本社'); INSERT INTO org_unit (workplace_id,name) VALUES (1,'経理課');
INSERT INTO worker (name,birth_date) VALUES ('見本','1990-01-01'); INSERT INTO employment (worker_id,term,indefinite) VALUES (1,'[2020-01-01,)',false);
"""


@case("staffing", "つなげると3年を超える2件の派遣を同時に登録する")
def _(c, db, level):
    c.sql(db, STAFF + "SELECT conclude_contract('K-1',1,'2032-01-01','2023-12-01','2023-12-02');")
    put = "SELECT assign_worker(1,1,1,'%s',2500,1700);"
    overlap(c, db, put % "[2024-01-01,2026-01-01)", put % "[2026-02-01,2028-01-01)", level)
    check(c.sql(db, "SELECT count(*) FROM assignment") == "1" and c.sql(db, "SELECT count(*) FROM limit_violation") == "0", "3年を超える派遣が登録された")


@case("staffing", "同じ番号の契約を同時に2回送る")
def _(c, db, level):
    c.sql(db, STAFF)
    put = "SELECT conclude_contract('K-1',1,'2032-01-01','2023-12-01','2023-12-02');"
    r1, r2, _ = overlap(c, db, put, put, level)
    check(r1 == r2 or retryable(r2), f"再送の結果が違う: {r1} / {r2}")
    check(c.sql(db, "SELECT (SELECT count(*) FROM individual_contract), (SELECT count(*) FROM limit_notice)") == "1|1", "契約か通知が増えた")


# --- 診療報酬 ---------------------------------------------------------
MEDICAL = """
INSERT INTO item VALUES ('A','SI','見本'),('B','SI','見本'); INSERT INTO item_version (item_code,valid,points) VALUES ('A','[2024-01-01,)',100),('B','[2024-01-01,)',50);
INSERT INTO patient (birth_date) VALUES ('1980-01-01');
"""


@case("medical-claim", "一生に1回の項目を含む2か月分を同時に算定する")
def _(c, db, level):
    c.sql(db, MEDICAL + """INSERT INTO frequency_rule (item_code,unit,max_count,valid) VALUES ('A','LIFETIME',1,'[2024-01-01,)');
      INSERT INTO coverage (patient_id,insurer_no,share_pct,valid) VALUES (1,'I',30,'[2024-01-01,)');
      INSERT INTO act (patient_id,performed_on,item_code,qty) VALUES (1,'2026-05-10','A',1),(1,'2026-06-10','A',1);""")
    overlap(c, db, "SELECT open_claim(1,1,'2026-05-01');", "SELECT open_claim(1,1,'2026-06-01');", level)
    check(c.sql(db, "SELECT sum(claimed_qty) FROM claim_line") == "1", "二度算定した")


@case("medical-claim", "保険が変わった月の、背反する項目を含む2件の請求を同時に作る")
def _(c, db, level):
    c.sql(db, MEDICAL + """INSERT INTO exclusive_rule (item_a,item_b,scope,valid) VALUES ('A','B','MONTH','[2024-01-01,)');
      INSERT INTO coverage (patient_id,insurer_no,share_pct,valid) VALUES (1,'I',30,'[2024-01-01,2026-07-16)'),(1,'J',30,'[2026-07-16,)');
      INSERT INTO act (patient_id,performed_on,item_code,qty) VALUES (1,'2026-07-05','A',1),(1,'2026-07-20','B',1);""")
    overlap(c, db, "SELECT open_claim(1,1,'2026-07-01');", "SELECT open_claim(1,2,'2026-07-01');", level)
    check(c.sql(db, "SELECT sum(claimed_qty) FROM claim_line") == "1", "背反する項目を両方算定した")


# --- 電力 -------------------------------------------------------------
POWER = """
SELECT add_reading_partition('2026-04-01'); INSERT INTO supply_point (point_no) VALUES ('0300000000000000000001');
INSERT INTO plan (name,market) VALUES ('見本',false); INSERT INTO plan_version (plan_id,valid,base_fee) VALUES (1,'[2025-01-01,)',0); INSERT INTO price_band VALUES (1,'[1,49)','[0,)',30);
INSERT INTO monthly_rate VALUES ('LEVY','[2026-01-01,)',0),('FUEL','[2026-01-01,)',0);
"""


@case("electricity-retail", "訂正の受信が確定する前に請求を計算する")
def _(c, db, level):
    c.sql(db, POWER + """INSERT INTO contract (point_id,customer,plan_id,term) VALUES (1,'見本',1,'[2026-04-01,)');
      INSERT INTO billing_period (contract_id,bill_month,cycle,period) VALUES (1,'2026-04-01','[2026-04-01,2026-04-11)','[2026-04-01,2026-04-11)');
      INSERT INTO reading_day SELECT 1,d,'CONFIRMED','2026-04-12',array_fill(1::numeric,ARRAY[48]) FROM generate_series('2026-04-01'::date,'2026-04-10','1 day') d;""")
    # 訂正は 10:00 に届いたが、確定する前に 10:01 時点の請求を計算した
    _, r2, _ = overlap(c, db, "INSERT INTO reading_day VALUES (1,'2026-04-05','CONFIRMED','2026-04-13 10:00',array_fill(0::numeric,ARRAY[48]));",
                       "SELECT issue_bill(1,'2026-04-13 10:01');", level)
    check(r2 == "14400", f"最初の請求額が違う: {r2}")
    check(c.sql(db, "SELECT count(*) FROM rebill_needed") == "1", "確定が遅れた訂正が、再計算の対象に挙がらない")
    check(c.sql(db, "SELECT issue_bill(1,'2026-04-14')") == "-1440", "差額が違う")


@case("electricity-retail", "供給開始の通知を同時に2回受ける")
def _(c, db, level):
    c.sql(db, POWER + """INSERT INTO switch_request (request_id,point_id,customer,plan_id,start_on) VALUES ('SW-1',1,'見本',1,'2026-04-01');
      UPDATE switch_request SET status='MATCHING';""")
    go = "SELECT activate_switch('SW-1');"
    r1, r2, _ = overlap(c, db, go, go, level)
    check(r1 == r2 or retryable(r2), f"再送の結果が違う: {r1} / {r2}")
    check(c.sql(db, "SELECT count(*) FROM contract") == "1", "契約が増えた")


# --- 宅配 -------------------------------------------------------------
@case("parcel-delivery", "端末が同じ読み取りを同時に2回送る")
def _(c, db, level):
    c.sql(db, """INSERT INTO terms_version (valid,unattended_ok,max_compensation,notice_days) VALUES ('[2020-01-01,)',true,300000,14);
      INSERT INTO device (name) VALUES ('端末'); INSERT INTO parcel (tracking_no,contracted_on,declared_value) VALUES ('000000000001','2026-01-01',0);""")
    put = """SELECT receive_scans('[{"device_id":1,"device_seq":1,"tracking_no":"000000000001","kind":"ARRIVED","occurred_at":"2026-04-01T10:00+09"}]');"""
    _, r2, _ = overlap(c, db, put, put, level)
    check(r2 == "0" or retryable(r2), f"再送が失敗した: {r2}")
    check(c.sql(db, "SELECT (SELECT count(*) FROM scan_event), (SELECT count(*) FROM status_mismatch)") == "1|0", "記録が増えたか、状態が食い違った")


def main():
    from pg import ROOT
    failed = 0
    with Cluster(fsync="off") as c:
        c.root = ROOT
        for industry in dict.fromkeys(i for i, _, _ in CASES):
            c.load("t_" + industry.replace("-", "_"), industry)
        for industry, title, f in CASES:
            for level in ("READ COMMITTED", "REPEATABLE READ"):
                c._run("createdb", "-T", "t_" + industry.replace("-", "_"), "work")
                try:
                    f(c, "work", level)
                    mark = "成功"
                except (AssertionError, SqlError) as e:
                    mark, failed = f"失敗: {e}", failed + 1
                print(f"{industry} / {title} / {level}: {mark}")
                c._run("dropdb", "--force", "work")
    print(f"{len(CASES) * 2}件中 失敗 {failed}件")
    sys.exit(bool(failed))


main()
