"""バックアップからの復旧。誤操作の直前に戻せるか、サーバーを丸ごと失ったとき何件消えるかを調べる。

使い方: python3 operations/pitr.py
  1. 負荷をかけたままバックアップを取り、支払を全て消す誤操作を起こす。時刻で指定した復旧と、取引番号で指定した復旧を比べる。
     復旧したサーバーから消えた行を本番へ戻し、誤操作の後の支払も残っていることを確かめる
  2. 保管した WAL が途中で1つ欠けているとき、復旧が気づけるか
  3. サーバーを丸ごと失ったとき、成功と応答した支払が何件消えるか(WAL の送り方を4通り)

本番と復旧先は同じ機械の別のフォルダである。機械やディスクの故障、別の場所への転送の速さは再現していない。
"""
import os
import pathlib
import re
import shutil
import signal
import subprocess
import sys
import threading
import time
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime, timezone

from crash import INSURANCE
from pg import Cluster, Disconnected, Session, SqlError

DB = "insurance"


class Primary(Cluster):
    """WAL を archive フォルダに保管するサーバー。本番の代わり。"""

    def __init__(self, archive=True, **settings):
        if archive:
            # 同じ名前で中身の違う WAL を上書きしない。書きかけを正しい名前で見せない
            settings = {"archive_mode": "on", "archive_command": "'test ! -f ../archive/%f && cp %p ../archive/%f.tmp && mv ../archive/%f.tmp ../archive/%f'", **settings}
        super().__init__(max_wal_size="'4GB'", **settings)
        self.archive = pathlib.Path(self.dir, "archive")
        self.archive.mkdir()

    def backup(self):
        self._run("pg_basebackup", "-D", f"{self.dir}/base", "-c", "fast", "-X", "stream")
        self._run("pg_verifybackup", f"{self.dir}/base")

    def restore(self, name, target=None, archive=None):
        """バックアップと保管した WAL から、別のサーバーを起こす。(サーバー, 秒数) を返す。起動に失敗すれば RuntimeError。"""
        t = time.time()
        r = Restored(self, name)
        shutil.copytree(f"{self.dir}/base", f"{r.dir}/data")
        a = archive or self.archive
        conf = {"unix_socket_directories": f"'{r.dir}'", "archive_mode": "off", "synchronous_standby_names": "''", "recovery_target_action": "'promote'",
                "restore_command": f"'cp {a}/%f %p 2>/dev/null || cp {a}/%f.partial %p'", **(target or {})}
        with open(f"{r.dir}/data/postgresql.auto.conf", "a") as f:
            f.writelines(f"{k} = {v}\n" for k, v in conf.items())
        pathlib.Path(r.dir, "data/recovery.signal").touch()
        try:
            r.start()
        except RuntimeError:
            raise RuntimeError(open(f"{r.dir}/log").read())
        for _ in range(1200):
            try:
                if r.sql(DB, "SELECT pg_is_in_recovery()") == "f":
                    return r, time.time() - t
            except SqlError:
                if subprocess.run(["pg_ctl", "-D", f"{r.dir}/data", "status"], env=r.env, capture_output=True).returncode:
                    raise RuntimeError(open(f"{r.dir}/log").read())
            time.sleep(0.05)
        raise RuntimeError("復旧が終わらない")


class Restored(Cluster):
    """復旧先。フォルダは本番の一時フォルダの中に作るので、本番と一緒に消える。"""

    def __init__(self, primary, name):
        self.dir = f"{primary.dir}/{name}"
        os.mkdir(self.dir)
        self.env = {**primary.env, "PGHOST": self.dir}


class Payments:
    """支払を記録し続け、成功と応答があったものだけを (番号, 応答の時刻) で控える。"""

    def __init__(self, c, workers=4, pause=0.005):
        self.c, self.pause, self.stop, self.acked, self.error = c, pause, threading.Event(), {}, None
        self.threads = [threading.Thread(target=self._run, args=(w,), daemon=True) for w in range(workers)]
        for t in self.threads:
            t.start()

    def _run(self, w):
        s, n = Session(self.c, DB), 0
        try:
            while not self.stop.is_set():
                s.do(f"INSERT INTO claim_payment (assessment_id,request_id,amount,paid_at,booking_month) VALUES (1,'{w}-{n}',1,now(),'2026-06-01');")
                self.acked[f"{w}-{n}"] = time.time()
                n += 1
                time.sleep(self.pause)
        except Disconnected:
            pass                                          # サーバーを失った
        except Exception as e:
            self.error = e
        finally:
            s.kill()

    def finish(self):
        self.stop.set()
        for t in self.threads:
            t.join(30)
        if self.error or any(t.is_alive() for t in self.threads):
            raise RuntimeError(f"負荷が途中で止まった: {self.error!r}")
        return self.acked


def paid(c):
    return set(c.sql(DB, "SELECT request_id FROM claim_payment").splitlines())


def check(ok, why):
    if not ok:
        raise AssertionError(why)


def find_xid(c):
    """保管した WAL を読み、支払の表から行を消した取引の番号を探す。"""
    path = c.sql(DB, "SELECT pg_relation_filepath('claim_payment')").split("/")
    wal = sorted(f.name for f in c.archive.iterdir() if re.fullmatch("[0-9A-F]{24}", f.name))
    out = subprocess.run(["pg_waldump", "-p", str(c.archive), "--rmgr=Heap", "--relation", f"1663/{path[1]}/{path[2]}", wal[0], wal[-1]], env=c.env, text=True, capture_output=True)
    xids = set(re.findall(r"tx:\s+(\d+),.*desc: DELETE", out.stdout))
    check(len(xids) == 1, f"消した取引が1つに決まらない: {xids} {out.stderr}")
    return xids.pop()


def mistake():
    with Primary() as c:
        c.load(DB, "insurance")
        c.sql(DB, INSURANCE)
        c._run("createdb", "bench")                       # 再生する WAL を増やすための、関係のない負荷
        c._run("pgbench", "-i", "-q", "-s", "10", "bench")
        load = Payments(c)
        bench = subprocess.Popen(["pgbench", "-n", "-c", "2", "-T", "12", "bench"], env=c.env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        time.sleep(1)
        c.backup()
        time.sleep(8)
        # 追記のみの保護を外して消す、データ修正の手順の誤り
        before = time.time()
        c.sql(DB, """BEGIN; ALTER TABLE claim_payment DISABLE TRIGGER append_only; DELETE FROM claim_payment;
                     ALTER TABLE claim_payment ENABLE TRIGGER append_only; COMMIT;""")
        survived = len(paid(c))
        time.sleep(2)
        acked = load.finish()
        bench.wait()
        lost = acked.keys() - paid(c)
        check(lost, "誤操作が起きていない")
        c.sql(DB, "SELECT pg_switch_wal()")
        last = c.sql(DB, "SELECT pg_walfile_name(pg_current_wal_lsn() - 1)")
        for _ in range(300):
            if c.sql(DB, f"SELECT last_archived_wal >= '{last}' FROM pg_stat_archiver") == "t":
                break
            time.sleep(0.1)
        else:
            raise RuntimeError("WAL の保管が終わらない")
        wal = sum(f.stat().st_size for f in c.archive.iterdir()) / 2**20
        print(f"1. 誤操作: 支払 {len(acked)}件のうち {len(lost)}件が消えた。保管した WAL {wal:,.0f}MB")

        # 操作した人の記憶は「だいたいの時刻」なので、1秒の余裕を見る
        # 時差を必ず付ける。付けないとサーバーの timezone で読まれ、9時間ずれた時点を指すことがある
        at = datetime.fromtimestamp(before - 1, timezone.utc).isoformat()
        r, sec = c.restore("by_time", {"recovery_target_time": f"'{at}'"})
        by_time = paid(r)
        print(f"   時刻で指定(1秒前): {sec:.1f}秒で復旧。消えた支払のうち {len(lost - by_time)}件は戻らない")
        check(all(t > before - 1.1 for k, t in acked.items() if k in lost - by_time), "指定した時刻より前の支払が戻っていない")
        r.stop("immediate")

        xid = find_xid(c)
        r, sec = c.restore("by_xid", {"recovery_target_xid": f"'{xid}'", "recovery_target_inclusive": "off"})
        by_xid = paid(r)
        print(f"   取引番号で指定: {sec:.1f}秒で復旧。消えた支払のうち {len(lost - by_xid)}件は戻らない")
        check(not lost - by_xid, "誤操作の直前の支払が戻っていない")

        # 本番を巻き戻すと、誤操作の後の支払が消える。復旧先から、消えた行だけを本番へ戻す
        rows = r.sql(DB, "COPY claim_payment TO STDOUT")
        c.sql(DB, "BEGIN;\nCREATE TEMP TABLE back (LIKE claim_payment);\nCOPY back FROM STDIN;\n" + rows + "\n\\.\n"
              "INSERT INTO claim_payment OVERRIDING SYSTEM VALUE SELECT * FROM back ON CONFLICT (request_id) DO NOTHING;\nCOMMIT;")
        after = acked.keys() - lost
        now = c.sql(DB, "SELECT count(*), count(DISTINCT request_id), sum(amount) FROM claim_payment")
        print(f"   本番へ戻した後: {now}(件数|番号の数|合計)。誤操作の後の支払 {len(after)}件も残った")
        check(acked.keys() <= paid(c) and len(set(now.split("|"))) == 1, "戻した後の支払が合わない")
        r.stop("immediate")

        gap(c, xid, by_xid)


def gap(c, xid, full):
    """保管した WAL の途中の1つを失わせる。"""
    holed = pathlib.Path(c.dir, "holed")
    shutil.copytree(c.archive, holed)
    start = re.search(r"file (\w{24})", open(f"{c.dir}/base/backup_label").read())[1]
    wal = sorted(f.name for f in holed.iterdir() if re.fullmatch("[0-9A-F]{24}", f.name) and f.name > start)
    check(len(wal) >= 4, f"WAL が少なすぎる: {len(wal)}")
    (holed / wal[len(wal) // 2]).unlink()
    try:
        c.restore("gap_target", {"recovery_target_xid": f"'{xid}'", "recovery_target_inclusive": "off"}, holed)
        raise AssertionError("WAL が欠けているのに、指定した時点まで戻ったことになった")
    except RuntimeError as e:
        check("recovery ended before configured recovery target was reached" in str(e), str(e))
        print("2. WAL が1つ欠けている: 時点を指定した復旧は、エラーで止まる")
    r, _ = c.restore("gap_open", None, holed)
    print(f"   時点を指定しない復旧は、何も言わずに起動した。支払 {len(full - paid(r))}件が足りない")
    check(full - paid(r), "欠けた後の支払まで戻っている")
    r.stop("immediate")


def disaster(title, settings, receiver):
    """バックアップの後にサーバーとそのディスクを丸ごと失う。残るのは archive フォルダだけとする。"""
    with Primary(archive=not receiver, **settings) as c:
        c.load(DB, "insurance")
        c.sql(DB, INSURANCE)
        recv, stalled = None, None
        if receiver:
            sync = receiver == "sync"
            recv = subprocess.Popen(["pg_receivewal", "-D", str(c.archive), "--no-loop"] + ["--synchronous"] * sync, env=c.env, stderr=subprocess.DEVNULL)
            for _ in range(200):
                if c.sql("postgres", "SELECT count(*) FROM pg_stat_replication") == "1":
                    break
                time.sleep(0.05)
            if sync:
                c.sql("postgres", "ALTER SYSTEM SET synchronous_standby_names = 'pg_receivewal'")
                c.sql("postgres", "SELECT pg_reload_conf()")
        c.backup()
        load = Payments(c, pause=0.05)
        time.sleep(12)
        if receiver == "sync":                           # 受け取る側が2秒止まると、本番はどうなるか
            recv.send_signal(signal.SIGSTOP)
            t = time.time()
            time.sleep(2)
            stalled = sum(t + 0.2 < x for x in load.acked.values())
            recv.send_signal(signal.SIGCONT)
            time.sleep(1)
        end = time.time()
        c.stop("immediate")
        acked = load.finish()
        if recv:
            recv.wait(10)
        shutil.rmtree(f"{c.dir}/data")
        r, _ = c.restore("new")
        lost = acked.keys() - paid(r)
        r.stop("immediate")
        window = end - min((acked[k] for k in lost), default=end)
        c.stop = lambda *_: None                          # もう存在しない
        return title, len(acked), len(lost), window, stalled


def main():
    mistake()
    print("3. サーバーを丸ごと失う(毎秒およそ70件の支払を12秒以上続けた後)")
    cases = [("16MB たまるごとに保管", {}, None), ("5秒ごとに保管(archive_timeout)", {"archive_timeout": "'5s'"}, None),
             ("送り続ける(pg_receivewal)", {}, "async"), ("送り終えてから応答する(同期)", {}, "sync")]
    with ThreadPoolExecutor(4) as pool:
        results = list(pool.map(lambda x: disaster(*x), cases))
    for title, total, lost, window, stalled in results:
        print(f"   {title}: 応答した {total}件のうち {lost}件が消えた(最後の {window:.1f}秒)" + ("" if stalled is None else f"。受け取る側が止まった2秒間に応答した支払 {stalled}件"))
    check(results[0][2] > results[1][2], "保管の間隔と、消えた件数の関係がおかしい")
    check(results[3][2] == 0 and results[3][4] == 0, "同期なのに支払が消えたか、送らずに応答した")


if __name__ == "__main__":
    try:
        main()
    except AssertionError as e:
        sys.exit(f"失敗: {e}")
