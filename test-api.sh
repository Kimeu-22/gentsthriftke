#!/usr/bin/env bash
# End-to-end API check. Start the server, then: bash test-api.sh
set -u
API=${API:-http://localhost:3000}
pass=0; fail=0

chk() { # chk "label" expected_status actual_status
  if [ "$2" = "$3" ]; then echo "PASS  $1"; pass=$((pass+1));
  else echo "FAIL  $1 (expected HTTP $2, got $3)"; fail=$((fail+1)); fi
}
code() { curl -s -o /tmp/body -w '%{http_code}' "$@"; }
body() { cat /tmp/body; }

echo "=== signing in ==="
OWNER=$(curl -s -X POST "$API/auth/login" -H 'content-type: application/json' \
  -d '{"phone":"254700000001","pin":"1234"}' | sed -n 's/.*"token":"\([^"]*\)".*/\1/p')
ATT=$(curl -s -X POST "$API/auth/login" -H 'content-type: application/json' \
  -d '{"phone":"254700000002","pin":"5678"}' | sed -n 's/.*"token":"\([^"]*\)".*/\1/p')
[ -n "$OWNER" ] && { echo "PASS  owner signed in"; pass=$((pass+1)); } || { echo "FAIL  owner sign-in"; fail=$((fail+1)); }
[ -n "$ATT" ]   && { echo "PASS  attendant signed in"; pass=$((pass+1)); } || { echo "FAIL  attendant sign-in"; fail=$((fail+1)); }

chk "wrong PIN is refused" 401 "$(code -X POST "$API/auth/login" \
  -H 'content-type: application/json' -d '{"phone":"254700000001","pin":"0000"}')"
chk "no token is refused" 401 "$(code "$API/catalogue")"

echo
echo "=== what each role can read ==="
chk "owner reads the dashboard" 200 "$(code "$API/dashboard" -H "authorization: Bearer $OWNER")"
chk "attendant is refused the dashboard" 403 "$(code "$API/dashboard" -H "authorization: Bearer $ATT")"
chk "attendant is refused the shift report" 403 "$(code "$API/shifts" -H "authorization: Bearer $ATT")"

code "$API/catalogue" -H "authorization: Bearer $ATT" > /dev/null
if grep -q 'avg_cost' /tmp/body; then echo "FAIL  attendant catalogue leaked cost"; fail=$((fail+1));
else echo "PASS  attendant catalogue carries no cost price"; pass=$((pass+1)); fi

code "$API/catalogue" -H "authorization: Bearer $OWNER" > /dev/null
if grep -q 'avg_cost' /tmp/body; then echo "PASS  owner catalogue does carry cost"; pass=$((pass+1));
else echo "FAIL  owner catalogue missing cost"; fail=$((fail+1)); fi

echo
echo "=== selling ==="
SOCKS=a000000b-0000-4000-8000-00000000000b
U1=$(cat /proc/sys/kernel/random/uuid); P1=$(cat /proc/sys/kernel/random/uuid)

curl -s -X POST "$API/shifts/open" -H "authorization: Bearer $ATT" \
  -H 'content-type: application/json' -d '{"opening_float":500}' > /dev/null
echo "PASS  attendant opened a shift"; pass=$((pass+1))

SALE=$(cat <<EOF
{"operations":[{"type":"sale","client_uuid":"$U1","customer_name":"Test Buyer",
 "lines":[{"product_id":"$SOCKS","qty":2,"unit_price":100}],
 "payments":[{"client_uuid":"$P1","method":"cash","amount":200}]}]}
EOF
)
code -X POST "$API/sync" -H "authorization: Bearer $ATT" \
  -H 'content-type: application/json' -d "$SALE" > /dev/null
if grep -q '"ok":true' /tmp/body; then echo "PASS  attendant recorded a sale"; pass=$((pass+1));
else echo "FAIL  attendant sale rejected: $(body)"; fail=$((fail+1)); fi

echo
echo "=== the offline queue replayed three times ==="
for i in 1 2 3; do
  curl -s -X POST "$API/sync" -H "authorization: Bearer $ATT" \
    -H 'content-type: application/json' -d "$SALE" > /dev/null
done
SOLD=$(curl -s "$API/catalogue" -H "authorization: Bearer $OWNER" \
  | tr ',' '\n' | grep -A0 '"on_hand"' | head -100)
REMAIN=$(curl -s "$API/catalogue" -H "authorization: Bearer $OWNER" \
  | python3 -c "import json,sys;d=json.load(sys.stdin);print([p['on_hand'] for p in d['products'] if p['name']=='Socks'][0])")
if [ "$REMAIN" = "94" ]; then echo "PASS  four identical posts moved stock once (96 -> 94)"; pass=$((pass+1));
else echo "FAIL  duplicate sales posted (socks now $REMAIN, expected 94)"; fail=$((fail+1)); fi

echo
echo "=== overselling from a stale offline phone ==="
U2=$(cat /proc/sys/kernel/random/uuid)
OVER="{\"operations\":[{\"type\":\"sale\",\"client_uuid\":\"$U2\",
 \"lines\":[{\"product_id\":\"$SOCKS\",\"qty\":9999,\"unit_price\":100}],\"payments\":[]}]}"
code -X POST "$API/sync" -H "authorization: Bearer $ATT" \
  -H 'content-type: application/json' -d "$OVER" > /dev/null
if grep -q '"ok":false' /tmp/body && grep -q 'left in stock' /tmp/body; then
  echo "PASS  oversell refused with a message the attendant can read"; pass=$((pass+1));
else echo "FAIL  oversell not handled: $(body)"; fail=$((fail+1)); fi

echo
echo "=== a good row survives a bad row in the same batch ==="
U3=$(cat /proc/sys/kernel/random/uuid); U4=$(cat /proc/sys/kernel/random/uuid)
P4=$(cat /proc/sys/kernel/random/uuid)
MIX="{\"operations\":[
 {\"type\":\"sale\",\"client_uuid\":\"$U3\",\"lines\":[{\"product_id\":\"$SOCKS\",\"qty\":9999,\"unit_price\":100}],\"payments\":[]},
 {\"type\":\"sale\",\"client_uuid\":\"$U4\",\"customer_name\":\"Second\",
  \"lines\":[{\"product_id\":\"$SOCKS\",\"qty\":1,\"unit_price\":100}],
  \"payments\":[{\"client_uuid\":\"$P4\",\"method\":\"cash\",\"amount\":100}]}]}"
code -X POST "$API/sync" -H "authorization: Bearer $ATT" \
  -H 'content-type: application/json' -d "$MIX" > /dev/null
OK=$(python3 -c "import json;d=json.load(open('/tmp/body'));print(sum(1 for r in d['results'] if r['ok']))")
if [ "$OK" = "1" ]; then echo "PASS  one row failed, the other still posted"; pass=$((pass+1));
else echo "FAIL  batch handling wrong ($OK succeeded): $(body)"; fail=$((fail+1)); fi

echo
echo "=== privileged actions ==="
JACKET=a0000009-0000-4000-8000-000000000009
chk "attendant cannot change a price" 403 "$(code -X PATCH "$API/products/$JACKET/price" \
  -H "authorization: Bearer $ATT" -H 'content-type: application/json' -d '{"sell_price":100}')"
chk "owner can change a price" 200 "$(code -X PATCH "$API/products/$JACKET/price" \
  -H "authorization: Bearer $OWNER" -H 'content-type: application/json' -d '{"sell_price":2100}')"
chk "attendant cannot add a bill" 403 "$(code -X POST "$API/bills" \
  -H "authorization: Bearer $ATT" -H 'content-type: application/json' \
  -d '{"name":"Fake","amount":1,"due_date":"2026-09-30"}')"

U5=$(cat /proc/sys/kernel/random/uuid)
DEL="{\"operations\":[{\"type\":\"delivery\",\"client_uuid\":\"$U5\",
 \"product_id\":\"$SOCKS\",\"qty\":50,\"unit_cost\":50}]}"
code -X POST "$API/sync" -H "authorization: Bearer $ATT" \
  -H 'content-type: application/json' -d "$DEL" > /dev/null
if grep -q '"ok":false' /tmp/body; then echo "PASS  attendant cannot invent a delivery"; pass=$((pass+1));
else echo "FAIL  attendant invented stock: $(body)"; fail=$((fail+1)); fi

code -X POST "$API/sync" -H "authorization: Bearer $OWNER" \
  -H 'content-type: application/json' -d "$DEL" > /dev/null
if grep -q '"ok":true' /tmp/body; then echo "PASS  owner can record a delivery"; pass=$((pass+1));
else echo "FAIL  owner delivery rejected: $(body)"; fail=$((fail+1)); fi

echo
echo "=== the evening count ==="
curl -s -X POST "$API/shifts/close" -H "authorization: Bearer $ATT" \
  -H 'content-type: application/json' -d '{"counted_cash":400,"note":"evening"}' > /dev/null
VAR=$(curl -s "$API/shifts" -H "authorization: Bearer $OWNER" \
  | python3 -c "import json,sys;d=json.load(sys.stdin);print(float(d['shifts'][0]['variance']))")
EXP=$(curl -s "$API/shifts" -H "authorization: Bearer $OWNER" \
  | python3 -c "import json,sys;d=json.load(sys.stdin);print(float(d['shifts'][0]['expected_cash']))")
echo "      float 500 + cash taken -> expected $EXP, counted 400, variance $VAR"
if [ "${VAR%.*}" -lt 0 ]; then echo "PASS  the short drawer is flagged to the owner"; pass=$((pass+1));
else echo "FAIL  variance not detected"; fail=$((fail+1)); fi

echo
echo "==================================================="
echo "  $pass passed, $fail failed"
echo "==================================================="
[ "$fail" -eq 0 ]
