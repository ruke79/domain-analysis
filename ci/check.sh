#!/usr/bin/env bash
# 1業種のスキーマ・シナリオ・照合スクリプトを、使い捨ての DB で実行する。1つでも失敗すれば 0 以外で終わる。
# 使い方: ci/check.sh <業種のフォルダ名>    接続先は PGHOST などの環境変数で指定する(PostgreSQL 16、Python 3.9 以降)
set -euo pipefail
cd "$(dirname "$0")/.."
dir=${1:?業種のフォルダ名を指定する}
db="check_${dir//-/_}"
log=$(mktemp)
trap 'rm -f "$log"; dropdb --if-exists "$db" 2>/dev/null || true' EXIT

# 空の DB を作ってから SQL ファイルを流す。出力は失敗したときだけ表示する
fresh() {
  dropdb --if-exists "$db" 2>/dev/null
  createdb "$db"
  for f in "$@"; do
    psql -X -v ON_ERROR_STOP=1 -d "$db" -f "$f" >"$log" 2>&1 || { tail -n 30 "$log"; echo "失敗: $f"; exit 1; }
  done
}

fresh "$dir/sql/schema.sql" "$dir/sql/scenario.sql"
echo "成功: $dir/sql/scenario.sql"
for script in "$dir"/verify/*.py; do
  [ -e "$script" ] || continue          # 照合スクリプトのない業種もある
  fresh "$dir/sql/schema.sql"
  python3 "$script" "$db" || { echo "失敗: $script"; exit 1; }
  echo "成功: $script"
done
