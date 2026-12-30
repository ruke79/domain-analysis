"""抵触日の計算(limit_streaks)を、1日ずつ数える別の実装と照合する。

使い方: schema.sql を流した DB に対して python3 verify/limit_date.py <DB名> [件数]
接続先は PGHOST などの環境変数で指定する。DB には何も書き込まない。
"""
import calendar
import random
import subprocess
import sys
from datetime import date, timedelta

DAY = timedelta(1)


def add_months(d: date, n: int) -> date:
    """暦の月を足す。同じ日がなければ月末(PostgreSQL の interval と同じ)。"""
    y, m = divmod(d.year * 12 + d.month - 1 + n, 12)
    return date(y, m + 1, min(d.day, calendar.monthrange(y, m + 1)[1]))


def by_day(terms):
    """派遣した日の集合を1日ずつたどる。最後の派遣日の翌日から3か月を超えて空いたら、数え直す。"""
    worked = {s + DAY * i for s, e in terms for i in range((e - s).days)}
    streaks = []
    for d in sorted(worked):
        if not streaks or d > add_months(streaks[-1][1] + DAY, 3):
            streaks.append([d, d])
        streaks[-1][1] = d
    return [(first, last + DAY, add_months(first, 36)) for first, last in streaks]


def make_case(rng):
    base, terms = date(2020, 1, 1) + DAY * rng.randint(0, 1500), []
    for _ in range(rng.randint(1, 5)):
        if terms and rng.random() < 0.6:      # 空白がちょうど3か月になる日の前後を多くする
            start = add_months(rng.choice(terms)[1], 3) + DAY * rng.choice([-1, 0, 1, 2])
        else:
            start = base + DAY * rng.randint(0, 900)
        terms.append((start, start + DAY * rng.randint(1, 300)))
    rng.shuffle(terms)
    return terms


def main():
    db, n = sys.argv[1], int(sys.argv[2]) if len(sys.argv) > 2 else 4000
    rng = random.Random(1)
    cases = [make_case(rng) for _ in range(n)]
    rows = ",".join("(%d,ARRAY[%s]::daterange[])" % (i, ",".join(f"'[{s},{e})'" for s, e in c)) for i, c in enumerate(cases))
    sql = f"""SELECT string_agg(l.started_on||' '||l.ends_on||' '||l.limit_date, ',' ORDER BY l.started_on)
              FROM (VALUES {rows}) v(i, t), LATERAL limit_streaks(v.t) l GROUP BY i ORDER BY i"""
    out = subprocess.run(["psql", "-XAtq", "-v", "ON_ERROR_STOP=1", "-d", db], input=sql, text=True, capture_output=True)
    if out.returncode:
        sys.exit(out.stderr)
    got = out.stdout.splitlines()
    assert len(got) == n
    want = [",".join(" ".join(map(str, s)) for s in by_day(c)) for c in cases]
    bad = [i for i in range(n) if got[i] != want[i]]
    print(f"{n}件(うち数え直しを含むもの {sum(',' in w for w in want)}件)、不一致 {len(bad)}件")
    for i in bad[:3]:
        print("  期間:", cases[i], "\n  SQL:", got[i], "\n  Python:", want[i])
    sys.exit(bool(bad))


main()
