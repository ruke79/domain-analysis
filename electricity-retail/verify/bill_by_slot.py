"""料金計算(issue_bill)を、1コマずつ積み上げる別の実装と照合する。

使い方: schema.sql を流した空の DB に対して python3 verify/bill_by_slot.py <DB名> [件数]
接続先は PGHOST などの環境変数で指定する。1つのトランザクションで実行し、最後に取り消すので DB には残らない。

1件ごとに、訂正が届く前と後の2回請求し、費目ごとの金額・合計・差額を比べる。
プランは 通常 / 市場連動 × 段階1〜3 × 時間帯1〜3 × 期間中の単価改定0〜2回 の組み合わせ。
"""
import json
import random
import subprocess
import sys
from collections import defaultdict
from datetime import date, timedelta
from fractions import Fraction as F

DAY = timedelta(1)
FIRST, LAST = date(2026, 3, 1), date(2026, 8, 31)
T0, T1, T2, T3 = (f"2026-09-{d:02d} 00:00+09" for d in (1, 2, 3, 4))   # 初回の受信 < 1回目の請求 < 訂正の受信 < 2回目の請求


def days(a, b):
    return [a + DAY * i for i in range((b - a).days)]


def round2(x: F) -> F:
    """0.005 は絶対値の大きい方へ丸める(PostgreSQL の round と同じ)。"""
    n = int(abs(x) * 100 + F(1, 2))
    return F(n if x >= 0 else -n, 100)


def make_case(rng, n):
    month = rng.randint(4, 8)                                      # 何月分か。検針期間は前月の途中から
    start = date(2026, month - 1, rng.randint(2, 28))
    end = date(2026, month, min(start.day + rng.randint(-1, 1), 28))
    cycle = days(start, end)
    a, b = 0, len(cycle)
    if rng.random() < 0.3:
        a = rng.randint(1, 20)
    if rng.random() < 0.3:
        b = rng.randint(a + 1, len(cycle))
    cuts = sorted(rng.sample(range(1, len(cycle)), rng.randint(0, 2)))
    edges = [date(2026, 1, 1)] + [cycle[c] for c in cuts] + [date(2027, 1, 1)]
    versions = []
    for lo, hi in zip(edges, edges[1:]):
        marks = [1] + sorted(rng.sample(range(2, 48), rng.randint(0, 2))) + [49]
        bands = []
        for s, e in zip(marks, marks[1:]):
            steps = [0] + sorted(rng.sample(range(20, 400, 5), rng.randint(0, 2))) + [None]
            bands += [(s, e, x, y, F(rng.randint(500, 4500), 100)) for x, y in zip(steps, steps[1:])]
        versions.append((lo, hi, F(rng.randint(0, 200000), 100), bands))
    use = cycle[a:b]
    scale = rng.choice([100, 400, 1200])
    first = {d: [F(rng.randint(0, scale), 1000) for _ in range(48)] for d in use}
    fixed = {d: [F(rng.randint(0, scale), 1000) for _ in range(48)] for d in use if rng.random() < 0.1}
    return dict(no=n, month=date(2026, month, 1), cycle=cycle, use=use, versions=versions, market=rng.random() < 0.4,
                first=first, fixed=fixed)


def by_slot(case, kwh, prices, rates):
    """コマを時刻順に1つずつ処理し、その版・時間帯でそれまでに使った量から、かかる段階を決める。"""
    base, energy, used, total = F(0), defaultdict(F), defaultdict(F), F(0)
    for lo, hi, fee, bands in case["versions"]:
        mine = [d for d in case["use"] if lo <= d < hi]
        ratio = F(len(mine), len(case["cycle"]))
        base += round2(fee * ratio)
        for d in mine:
            for no, v in enumerate(kwh[d], 1):
                total += v
                for s, e, x, y, price in bands:
                    if not s <= no < e:
                        continue
                    before = used[lo, s]
                    top = before + v if y is None else min(before + v, y * ratio)
                    part = max(top - max(before, x * ratio), F(0))
                    energy[lo, s, x] += part * price
                    # 市場価格は段階によらず、使った量に1回だけかける。明細は最初の段階にまとめる
                    if case["market"] and x == 0:
                        energy[lo, s, x] += v * prices[d][no - 1]
                used[lo, next(s for s, e, *_ in bands if s <= no < e)] += v
    return {"BASE": base, "ENERGY": energy, "FUEL": round2(total * rates["FUEL"]), "LEVY": F(int(total * rates["LEVY"]))}


def num(x: F) -> str:
    return f"{float(x):.3f}"


def arr(v) -> str:
    return "'{" + ",".join(num(x) for x in v) + "}'"


def build_sql(cases, prices, fixed_prices, rates):
    L = ["BEGIN;", "SELECT add_reading_partition(d::date) FROM generate_series('2026-03-01'::date,'2026-08-01','1 month') d \\g /dev/null"]
    for src, at in ((prices, T0), (fixed_prices, T2)):
        L.append("INSERT INTO market_price VALUES " + ",".join(f"('{d}','{at}',{arr(v)})" for d, v in src.items()) + ";")
    for m, r in rates.items():
        nxt = date(m.year, m.month + 1, 1)
        L.append("INSERT INTO monthly_rate VALUES " + ",".join(f"('{k}','[{m},{nxt})',{num(v)})" for k, v in r.items()) + ";")
    for c in cases:
        L.append(f"INSERT INTO supply_point (point_no) VALUES ('{c['no']:022d}') RETURNING point_id AS pt \\gset")
        L.append(f"INSERT INTO plan (name,market) VALUES ('試験',{c['market']}) RETURNING plan_id AS pl \\gset")
        for lo, hi, fee, bands in c["versions"]:
            L.append(f"INSERT INTO plan_version (plan_id,valid,base_fee) VALUES (:pl,'[{lo},{hi})',{num(fee)}) RETURNING plan_version_id AS pv \\gset")
            L.append("INSERT INTO price_band VALUES " + ",".join(f"(:pv,'[{s},{e})','[{x},{'' if y is None else y})',{num(p)})" for s, e, x, y, p in bands) + ";")
        u, cy = c["use"], c["cycle"]
        L.append(f"INSERT INTO contract (point_id,customer,plan_id,term) VALUES (:pt,'試験',:pl,'[{u[0]},{u[-1] + DAY})') RETURNING contract_id AS ct \\gset")
        L.append(f"INSERT INTO billing_period (contract_id,bill_month,cycle,period) VALUES (:ct,'{c['month']}','[{cy[0]},{cy[-1] + DAY})','[{u[0]},{u[-1] + DAY})') RETURNING period_id AS pr \\gset")
        rows = [f"(:pt,'{d}','CONFIRMED','{T0}',{arr(v)})" for d, v in c["first"].items()]
        rows += [f"(:pt,'{d}','CONFIRMED','{T2}',{arr(v)})" for d, v in c["fixed"].items()]
        rows += [f"(:pt,'{d}','PRELIMINARY','{T0}',{arr([F(9)] * 48)})" for d in u[:3]]      # 速報値は使われないはず
        L.append("INSERT INTO reading_day VALUES " + ",".join(rows) + ";")
        L.append(f"SELECT issue_bill(:pr,'{T1}') AS c1, issue_bill(:pr,'{T3}') AS c2 \\gset")
        L.append("""SELECT json_build_object('charges', json_build_array(:c1,:c2), 'versions', (SELECT json_agg(json_build_object('total',b.total::text,
          'kinds',(SELECT json_object_agg(kind,s) FROM (SELECT kind,sum(amount)::text s FROM bill_line l WHERE (l.period_id,l.version)=(b.period_id,b.version) GROUP BY kind) k)) ORDER BY version)
          FROM bill b WHERE period_id=:pr))::jsonb;""")
    return "\n".join(L + ["ROLLBACK;"])


def main():
    db, n = sys.argv[1], int(sys.argv[2]) if len(sys.argv) > 2 else 120
    rng = random.Random(1)
    prices = {d: [F(rng.randint(0, 4000), 100) for _ in range(48)] for d in days(FIRST, LAST + DAY)}
    fixed_prices = {d: [F(rng.randint(0, 4000), 100) for _ in range(48)] for d in prices if rng.random() < 0.05}
    rates = {date(2026, m, 1): {"LEVY": F(rng.randint(100, 500), 100), "FUEL": F(rng.randint(-800, 800), 100)} for m in range(4, 9)}
    cases = [make_case(rng, i) for i in range(n)]
    out = subprocess.run(["psql", "-XAtq", "-v", "ON_ERROR_STOP=1", "-d", db], input=build_sql(cases, prices, fixed_prices, rates), text=True, capture_output=True)
    if out.returncode:
        sys.exit(out.stderr)
    results = [json.loads(x) for x in out.stdout.splitlines()]
    assert len(results) == n
    bad = []
    for c, got in zip(cases, results):
        want, totals = [], []
        for kwh, price in ((c["first"], prices), (c["first"] | c["fixed"], prices | fixed_prices)):
            k = by_slot(c, kwh, price, rates[c["month"]])
            k["ENERGY"] = sum((round2(v) for v in k["ENERGY"].values()), F(0))
            totals.append(sum(k.values()) // 1)
            want.append({x: v for x, v in k.items()})
        # 確定値の訂正がなく合計も同じなら、2回目の版は作られない
        if len(got["versions"]) == 1 and not c["fixed"] and totals[0] == totals[1]:
            got["versions"] *= 2
        mine = [({x: F(v["kinds"].get(x, "0")) for x in want[0]}, F(v["total"])) for v in got["versions"]]
        if mine != list(zip(want, totals)) or got["charges"] != [totals[0], totals[1] - totals[0]]:
            bad.append((c, mine, list(zip(want, totals))))
    multi = lambda c: any(b[2] for v in c["versions"] for b in v[3])
    kinds = defaultdict(lambda: [0, 0])
    wrong = {c["no"] for c, *_ in bad}
    for c in cases:
        k = ("市場連動" if c["market"] else "通常") + ("・段階あり" if multi(c) else "・段階なし")
        kinds[k][0] += 1
        kinds[k][1] += c["no"] in wrong
    print(f"{n}件(請求 {2 * n}回)、不一致 {len(bad)}件 — " + "、".join(f"{k} {a}件中{b}件" for k, (a, b) in sorted(kinds.items())))
    show = lambda r: [{**{k: float(v) for k, v in a.items()}, "合計": int(t)} for a, t in r]
    for c, mine, want in bad[:2]:
        print("  SQL   :", show(mine), "\n  Python:", show(want))
    sys.exit(bool(bad))


main()
