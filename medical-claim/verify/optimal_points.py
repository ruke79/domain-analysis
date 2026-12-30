"""算定(calculate_claim)の結果を、全ての組み合わせを試した最大の点数と比べる。

使い方: schema.sql を流した DB に対して python3 verify/optimal_points.py <DB名> [件数]
接続先は PGHOST などの環境変数で指定する。1つのトランザクションで実行し、最後に取り消すので DB には残らない。

貪欲法が最大に届かないことは想定どおりなので、失敗にはしない。次のどれかがあれば失敗とする。
  - 背反か回数の上限に違反している / 明細が実施と合わない / 計算し直すと変わる
  - 除外した分を、ほかを変えずに足せる(除外する理由がない)
  - 全数探索の最大を上回る
"""
import itertools
import json
import random
import subprocess
import sys

MONTH = "2026-07"


def make_case(rng):
    items = {k: rng.randint(5, 60) * 10 for k in range(rng.randint(4, 6))}
    pairs = [(a, b, rng.choice(["DAY", "MONTH"])) for a, b in itertools.combinations(items, 2) if rng.random() < 0.4]
    limits = [(k, rng.choice(["DAY", "MONTH"]), rng.randint(1, 2)) for k in items if rng.random() < 0.3]
    acts = [(rng.choice(list(items)), rng.randint(1, 3), rng.randint(1, 2)) for _ in range(rng.randint(4, 8))]  # 項目, 日, 数量
    return items, pairs, limits, acts


def violates(case, qty):
    """数量 qty の組み合わせが、背反か回数の上限に違反していれば True。"""
    _, pairs, limits, acts = case
    used = [(item, day, q) for (item, day, _), q in zip(acts, qty) if q]
    for a, b, scope in pairs:
        if any({x[0], y[0]} == {a, b} and (scope == "MONTH" or x[1] == y[1]) for x, y in itertools.combinations(used, 2)):
            return True
    for item, unit, most in limits:
        days = {}
        for i, day, q in used:
            if i == item:
                key = day if unit == "DAY" else 0
                days[key] = days.get(key, 0) + q
        if any(v > most for v in days.values()):
            return True
    return False


def points(case, qty):
    return sum(case[0][item] * q for (item, _, _), q in zip(case[3], qty))


def best(case):
    """数量を1件ずつ決め、違反した時点でその先を打ち切る全数探索。"""
    acts, top = case[3], 0

    def go(done):
        nonlocal top
        if violates(case, done):
            return
        if len(done) == len(acts):
            top = max(top, points(case, done))
            return
        for q in range(acts[len(done)][2], -1, -1):
            go(done + [q])

    go([])
    return top


def build_sql(cases):
    L = ["BEGIN;"]
    for n, (items, pairs, limits, acts) in enumerate(cases):
        code = lambda k: f"'T{n:04d}-{k}'"
        L.append("INSERT INTO item VALUES " + ",".join(f"({code(k)},'SI','試験')" for k in items) + ";")
        L.append("INSERT INTO item_version (item_code,valid,points) VALUES " + ",".join(f"({code(k)},'[2026-01-01,)',{p})" for k, p in items.items()) + ";")
        if pairs:
            L.append("INSERT INTO exclusive_rule (item_a,item_b,scope,valid) VALUES " + ",".join(f"({code(a)},{code(b)},'{s}','[2026-01-01,)')" for a, b, s in pairs) + ";")
        if limits:
            L.append("INSERT INTO frequency_rule (item_code,unit,max_count,valid) VALUES " + ",".join(f"({code(k)},'{u}',{m},'[2026-01-01,)')" for k, u, m in limits) + ";")
        L.append("INSERT INTO patient (birth_date) VALUES ('1980-01-01') RETURNING patient_id AS p \\gset")
        L.append("INSERT INTO coverage (patient_id,insurer_no,share_pct,valid) VALUES (:p,'T',30,'[2026-01-01,)') RETURNING coverage_id AS g \\gset")
        for k, day, q in acts:
            L.append(f"INSERT INTO act (patient_id,performed_on,item_code,qty) VALUES (:p,'{MONTH}-{day:02d}',{code(k)},{q});")
        L.append(f"SELECT open_claim(:p,:g,'{MONTH}-01') AS c \\gset")
        lines = "(SELECT json_agg(json_build_array(claimed_qty,dropped_qty) ORDER BY act_id) FROM claim_line WHERE claim_id=:c)"
        L.append("SELECT calculate_claim(:c) AS t1 \\gset")
        L.append(f"SELECT {lines} AS l1 \\gset")
        L.append("SELECT calculate_claim(:c) AS t2 \\gset")
        L.append(f"SELECT json_build_array(:t1, :'l1'::json, :t2, {lines});")
    return "\n".join(L + ["ROLLBACK;"])


def main():
    db, n = sys.argv[1], int(sys.argv[2]) if len(sys.argv) > 2 else 300
    rng = random.Random(1)
    cases = [make_case(rng) for _ in range(n)]
    out = subprocess.run(["psql", "-XAtq", "-v", "ON_ERROR_STOP=1", "-d", db], input=build_sql(cases), text=True, capture_output=True)
    if out.returncode:
        sys.exit(out.stderr)
    results = [json.loads(x) for x in out.stdout.splitlines()]
    assert len(results) == n
    errors, lower, got_sum, best_sum = [], 0, 0, 0
    for i, (case, (total, lines, again, lines_again)) in enumerate(zip(cases, results)):
        qty, top = [q for q, _ in lines], best(case)
        if violates(case, qty):
            errors.append((i, "ルール違反"))
        if [a + b for a, b in lines] != [q for _, _, q in case[3]] or total != points(case, qty):
            errors.append((i, "明細が実施と合わない"))
        if (total, lines) != (again, lines_again):
            errors.append((i, "計算し直すと変わる"))
        if any(d and not violates(case, qty[:k] + [qty[k] + 1] + qty[k + 1:]) for k, (_, d) in enumerate(lines)):
            errors.append((i, "除外する理由がない"))
        if total > top:
            errors.append((i, "全数探索の最大を上回る"))
        lower, got_sum, best_sum = lower + (total < top), got_sum + total, best_sum + top
    print(f"{n}件: 最大より低い {lower}件({lower / n:.0%})、点数の差(全体) {1 - got_sum / best_sum:.1%}、誤り {len(errors)}件")
    for i, why in errors[:5]:
        print("  ", why, cases[i], results[i])
    sys.exit(bool(errors))


main()
