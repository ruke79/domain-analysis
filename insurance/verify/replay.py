"""二つの時間軸と保険料の精算を、処理を最初から積み直す別の実装と照合する。

使い方: schema.sql を流した空の DB に対して python3 verify/replay.py <DB名> [契約数]
接続先は PGHOST などの環境変数で指定する。契約を DB に残すので、使い捨ての DB で実行すること。

SQL は版の境目ごとに未経過割合の差を足す。こちらは版を持たず、次のように求める。
  ある時点の内容: その時までに記録された処理のうち、その時点に効くものを順に重ねる
  日割: 1日ずつ、その日の終わりの内容の年間保険料 ÷ 日数を足す
  月割: 12か月の各月を、その月の初日の終わりの内容で1か月分ずつ足す
  短期率の解約: 最後の内容だけ、始まりから解約までを短期率で数える
"""
import calendar
import json
import pathlib
import random
import subprocess
import sys
from datetime import date, datetime, time, timedelta
from fractions import Fraction

DAY = timedelta(1)
LAST = time(23, 59, 59)


def psql(db, sql):
    out = subprocess.run(["psql", "-XAtq", "-v", "ON_ERROR_STOP=1", "-d", db], input="SET timezone='Asia/Tokyo';" + sql, text=True, capture_output=True)
    if out.returncode:
        sys.exit(out.stderr)
    return out.stdout.splitlines()


def add_months(d, n):
    y, m = divmod(d.year * 12 + d.month - 1 + n, 12)
    return date(y, m + 1, min(d.day, calendar.monthrange(y, m + 1)[1]))


def round10(x):
    """10円単位の四捨五入。分数のまま計算するので、ちょうど半分も正しく分かる。"""
    return int((abs(x) + 5) // 10 * 10) * (1 if x >= 0 else -1)


class Policy:
    def __init__(self, rng, rule):
        self.rule = rule
        d = rng.choice([date(2027, 1, 31), date(2028, 2, 29), date(2027, 8, 31), date(2026, 3, 1) + DAY * rng.randint(0, 2000)])
        self.start = datetime.combine(d, time(16))
        self.end = datetime.combine(add_months(d, 12), time(16))
        self.ops = [("NEW", self.start, self.end, self.start - DAY * 20, dict(
            registration_no="r0", driver_age_cond=rng.choice([0, 26, 35]), usage_type="LEISURE", vehicle_insured=rng.randint(0, 400) * 10000))]

    def moment(self, rng):
        """保険期間の中の時点。月の境目の前後と、他の処理と同じ日を多くする。"""
        near = [add_months(self.start.date(), rng.randint(0, 11)) + DAY * rng.choice([-1, 0, 1]), self.start.date() + DAY * rng.randint(0, 20),
                rng.choice(self.ops)[1].date(), self.start.date() + DAY * rng.randint(0, 364)]
        t = datetime.combine(rng.choice(near), rng.choice([time(0), time(9), time(16)]))
        return max(self.start, min(t, self.end - timedelta(hours=1)))

    def add_op(self, rng, n):
        kind = rng.choice(["ENDORSE", "ENDORSE", "CORRECT", "CANCEL"])
        at, until = self.moment(rng), self.end
        if kind == "CORRECT" and rng.random() < 0.5:
            until = self.moment(rng)
            if until <= at:
                return
        known = self.ops[-1][3] + timedelta(hours=rng.randint(1, 1500))
        # SQL が断る「有効な期間が残っていない処理」は出さない
        edges = [e for op in self.ops for e in op[1:3]] + [at]
        if all(self.content(e, known) is None for e in edges if at <= e < until):
            return
        changes = {} if kind == "CANCEL" else rng.choice([
            {"registration_no": f"r{n}", "vehicle_insured": rng.randint(0, 400) * 10000}, {"driver_age_cond": rng.choice([0, 26, 35])},
            {"usage_type": rng.choice(["LEISURE", "COMMUTE", "BUSINESS"])}])
        self.ops.append((kind, at, until, known, changes))

    def content(self, at, known):
        """at の時点の内容を、known の時点の記録で見る。無効なら None。"""
        now = None
        for kind, start, end, recorded, changes in self.ops:
            if recorded <= known and start <= at < end:
                if kind == "NEW":
                    now = dict(changes)
                elif kind == "CANCEL":
                    now = None
                elif now is not None:
                    now.update(changes)
        return now

    def due(self, known, annual, short_rates):
        """known の時点の記録で、受け取るべき保険料。"""
        first, last = self.start.date(), self.end.date()
        by_day = [self.content(datetime.combine(first + DAY * i, LAST), known) for i in range((last - first).days)]
        if self.rule == "DAILY":
            return round10(sum(Fraction(annual(c), len(by_day)) for c in by_day if c))
        months = [(add_months(first, n) - first).days for n in range(12)]
        if self.rule == "SHORT" and self.content(self.end - timedelta(seconds=1), known) is None:
            edges = sorted({op[i] for op in self.ops if op[3] <= known for i in (1, 2)})
            pieces = [(a, c) for a in edges if a < self.end and (c := self.content(a, known))]
            if not pieces:
                return 0
            begin, final = pieces[-1]                 # 最後の内容と、その始まり
            cancel = min(e for e in edges if e > begin and self.content(e, known) is None)
            days = (cancel.date() - first).days
            rate = min(r for max_days, max_months, r in short_rates
                       if (max_days is not None and days <= max_days) or (max_months is not None and cancel.date() <= add_months(first, max_months)))
            before = [m for m in months if first + DAY * m < begin.date()]
            return round10(sum(Fraction(annual(by_day[m]), 12) for m in before) + annual(final) * (rate - Fraction(len(before), 12)))
        return round10(sum(Fraction(annual(by_day[m]), 12) for m in months if by_day[m]))


def main():
    db, n = sys.argv[1], int(sys.argv[2]) if len(sys.argv) > 2 else 600
    rng = random.Random(1)
    rates = (pathlib.Path(__file__).parent.parent / "sql/sample_rates.sql").read_text(encoding="utf-8")
    psql(db, "INSERT INTO party (name_kanji, name_kana) VALUES ('見本','ミホン'); INSERT INTO agency (agency_code, name) VALUES ('A','見本');" + rates)
    factor = {(i, k): Fraction(f) for i, k, f in (r.split("|") for r in psql(db, "SELECT item, key, factor FROM tariff_factor WHERE tariff_id = 1"))}
    short_rates = [(int(d) if d else None, int(m) if m else None, Fraction(r)) for d, m, r in (x.split("|") for x in psql(db, "SELECT * FROM short_rate"))]

    def annual(c):
        return round10((100000 + Fraction(c["vehicle_insured"], 50)) * factor["GRADE", "20"] * factor["AGE", str(c["driver_age_cond"])] * factor["USAGE", c["usage_type"]])

    policies = [Policy(rng, ["DAILY", "MONTHLY", "SHORT"][i % 3]) for i in range(n)]
    sql = []
    for i, p in enumerate(policies, 1):
        for k in range(rng.randint(1, 6)):
            p.add_op(rng, k + 1)
        for kind, at, until, known, changes in p.ops:
            body = json.dumps(changes)
            if kind == "NEW":
                sql.append(f"SELECT issue_policy('P{i}',1,1,'{at}',20,0,'{p.rule}',1,'{body}','a','b',p_recorded_at=>'{known}');")
            else:
                to = "NULL" if until == p.end else f"'{until}'"
                sql.append(f"SELECT endorse_policy({i},'{kind}','{at}','{body}','x','a','b',{to},'{known}');")
    psql(db, "BEGIN;" + "".join(sql) + "COMMIT;")

    # 処理を1件終えるごとの、計上の累計
    booked = [int(x) for x in psql(db, """SELECT sum(coalesce(amount, 0)) OVER (PARTITION BY policy_id ORDER BY txn_id)
        FROM policy_transaction LEFT JOIN premium_entry USING (txn_id) ORDER BY policy_id, txn_id""")]
    steps = [(i, p, op[3]) for i, p in enumerate(policies, 1) for op in p.ops]
    assert len(booked) == len(steps)
    wrong = [(i, p.rule, known, got, want) for (i, p, known), got in zip(steps, booked) if got != (want := p.due(known, annual, short_rates))]

    # 無作為な「いつの内容を、いつの記録で見るか」
    asked = []
    for i, p in enumerate(policies, 1):
        for _ in range(20):
            known = rng.choice(p.ops)[3] + timedelta(hours=rng.choice([-1, 0, 1]))
            asked.append((i, p.moment(rng), known))
    values = ",".join(f"({j},{i},'{a}'::timestamptz,'{k}'::timestamptz)" for j, (i, a, k) in enumerate(asked))
    seen = psql(db, f"""SELECT coalesce(v.registration_no||' '||v.driver_age_cond||' '||v.usage_type||' '||v.vehicle_insured, '-')
        FROM (VALUES {values}) q(j, i, a, k) LEFT JOIN LATERAL policy_as_of(q.i, q.a, q.k) v ON true ORDER BY j""")
    assert len(seen) == len(asked)
    expect = [" ".join(str(c[f]) for f in ("registration_no", "driver_age_cond", "usage_type", "vehicle_insured")) if (c := policies[i - 1].content(a, k)) else "-"
              for i, a, k in asked]
    lost = [x for x in zip(asked, seen, expect) if x[1] != x[2]]

    print(f"保険料 {len(steps)}回(解約を含む契約 {sum(any(o[0] == 'CANCEL' for o in p.ops) for p in policies)}件)、不一致 {len(wrong)}件。"
          f"契約内容の照会 {len(asked)}回、不一致 {len(lost)}件")
    for w in wrong[:5]:
        print("  契約%d %s %s 時点: SQL %d円、積み直し %d円" % w)
    for w in lost[:5]:
        print("  照会", *w)
    sys.exit(bool(wrong or lost))


main()
