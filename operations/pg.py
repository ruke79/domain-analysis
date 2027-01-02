"""operations/ の試験で共通に使う部品。使い捨てのクラスターと、psql の接続。

PostgreSQL 16 の initdb・pg_ctl・psql・pgbench が PATH か /usr/lib/postgresql/16/bin にあればよい。root では動かない。
"""
import os
import pathlib
import queue
import shutil
import subprocess
import tempfile
import threading

ROOT = pathlib.Path(os.environ.get("SCHEMA_ROOT", pathlib.Path(__file__).resolve().parent.parent))   # 別の版のスキーマを試すときに変える
os.environ["PATH"] += ":/usr/lib/postgresql/16/bin"


class SqlError(Exception):
    pass


class Disconnected(Exception):
    pass


class Cluster:
    """一時フォルダに作る PostgreSQL。with を抜けると消える。既存のサーバーには触れない。"""

    def __init__(self, **settings):
        self.dir = tempfile.mkdtemp(prefix="pgtest-")
        self.env = {**os.environ, "PGHOST": self.dir, "PGPORT": "5599", "PGUSER": "postgres", "PGOPTIONS": "-c client_min_messages=warning"}
        self.env.pop("PGPASSWORD", None)
        self._run("initdb", "-D", f"{self.dir}/data", "-U", "postgres", "-A", "trust", "--locale=C.UTF-8")
        conf = {"listen_addresses": "''", "unix_socket_directories": f"'{self.dir}'", "port": 5599, "max_connections": 200, "timezone": "'Asia/Tokyo'", **settings}
        with open(f"{self.dir}/data/postgresql.conf", "a") as f:
            f.writelines(f"{k} = {v}\n" for k, v in conf.items())

    def _run(self, *cmd):
        out = subprocess.run(cmd, env=self.env, text=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        if out.returncode:
            raise RuntimeError(out.stdout)

    def start(self):
        self._run("pg_ctl", "-D", f"{self.dir}/data", "-l", f"{self.dir}/log", "-w", "start")

    def stop(self, mode="fast"):
        self._run("pg_ctl", "-D", f"{self.dir}/data", "-m", mode, "-w", "stop")

    def __enter__(self):
        self.start()
        return self

    def __exit__(self, *_):
        try:
            self.stop("immediate")
        finally:
            shutil.rmtree(self.dir)

    def load(self, db, industry):
        """業種の schema.sql を流した DB を作る。"""
        self._run("createdb", db)
        self._run("psql", "-Xq", "-v", "ON_ERROR_STOP=1", "-d", db, "-f", str(ROOT / industry / "sql/schema.sql"))

    def sql(self, db, text):
        out = subprocess.run(["psql", "-XAtq", "-v", "ON_ERROR_STOP=1", "-d", db], input=text, env=self.env, text=True, capture_output=True)
        if out.returncode:
            raise SqlError(out.stderr.strip())
        return out.stdout.strip()


class Session:
    """開いたままの psql。send() で送り、result() で待つ。送ってから待つまでの間に、別の接続を動かせる。"""

    def __init__(self, cluster, db):
        self.p = subprocess.Popen(["psql", "-XAtq", "-d", db], env=cluster.env, text=True, bufsize=1,
                                  stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        self.lines = queue.Queue()
        threading.Thread(target=self._read, daemon=True).start()

    def _read(self):
        for line in self.p.stdout:
            self.lines.put(line.rstrip("\n"))
        self.lines.put(None)

    def send(self, text):
        try:
            self.p.stdin.write(f"{text}\n\\echo <end>\n")
            self.p.stdin.flush()
        except (BrokenPipeError, ValueError):
            raise Disconnected

    def result(self, timeout=30):
        out = []
        while (line := self.lines.get(timeout=timeout)) != "<end>":
            if line is None:
                raise Disconnected
            out.append(line)
        text = "\n".join(out)
        if any(w in text for w in ("server closed the connection", "connection to server", "terminating connection")):
            raise Disconnected
        if "ERROR:" in text:
            raise SqlError(text)
        return text

    def do(self, text):
        self.send(text)
        return self.result()

    def kill(self):
        self.p.kill()
        self.p.wait()
