#!/usr/bin/env bash
# 起動したアプリで、ログインから払戻しまでを一通り試す。期待と違えば 0 以外で終わる
# 使い方: ./demo.sh [URL]    curl と jq を使う
set -euo pipefail
base=${1:-http://localhost:8080}
key="demo-$(date +%s)-$$"

# call <期待する状態コード> <メソッド> <パス> [curl の引数...]
call() {
  local want=$1 method=$2 path=$3; shift 3
  local out; out=$(curl -sS -w '\n%{http_code}' -X "$method" "$base$path" -H 'Content-Type: application/json' "$@")
  body=${out%$'\n'*}
  echo "$method $path → ${out##*$'\n'} $body"
  [ "${out##*$'\n'}" = "$want" ] || { echo "期待は $want"; exit 1; }
}
login() { curl -sSf "$base/api/login" -H 'Content-Type: application/json' -d "{\"loginId\":\"$1\",\"password\":\"demo-password\"}" | jq -r .accessToken; }

taro="Authorization: Bearer $(login taro)"
hanako="Authorization: Bearer $(login hanako)"
trip='{"runId":1,"fromStation":1,"toStation":4,"seatClass":"ORDINARY"}'

echo '--- 仮押さえ。同じ依頼の再送では席が増えない'
call 201 POST /api/reservations -H "$taro" -H "Idempotency-Key: $key" -d "$trip"
id=$(jq -r .reservationId <<<"$body")
call 200 POST /api/reservations -H "$taro" -H "Idempotency-Key: $key" -d "$trip"

echo '--- 他人の予約は見つからない'
call 404 GET "/api/reservations/$id" -H "$hanako"

echo '--- 購入。断られた後、応答が届かない支払いを送り直しても、請求は1回'
call 402 POST "/api/reservations/$id/purchase" -H "$taro" -d '{"paymentToken":"tok_declined"}'
call 503 POST "/api/reservations/$id/purchase" -H "$taro" -d '{"paymentToken":"tok_timeout"}'
call 200 POST "/api/reservations/$id/purchase" -H "$taro" -d '{"paymentToken":"tok_timeout"}'

echo '--- 変更と払戻し'
call 200 POST "/api/reservations/$id/change" -H "$taro" -d "${trip/\"toStation\":4/\"toStation\":6}"
call 200 POST "/api/reservations/$id/cancel" -H "$taro"
echo '成功'
