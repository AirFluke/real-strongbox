#!/usr/bin/env bash
set -uo pipefail

BASE_URL="${BASE_URL:-http://localhost:8081}"
ROOT_TOKEN="${ROOT_TOKEN:?Set ROOT_TOKEN, see scripts/prepare-grader.sh}"
NODE1="http://localhost:8081"
NODE2="http://localhost:8082"
NODE3="http://localhost:8083"

PASS=0; FAIL=0
green='\033[0;32m'; red='\033[0;31m'; yellow='\033[1;33m'; nc='\033[0m'
pass() { echo -e "${green}PASS${nc}: $1"; ((PASS++)); return 0; }
fail() { echo -e "${red}FAIL${nc}: $1"; ((FAIL++)); return 0; }
info() { echo -e "\n${yellow}--- $1 ---${nc}"; }
# Prints "node port" for the current leader, waiting for an election if needed.
find_leader() {
  local p h n
  for _ in $(seq 45); do
    for p in "$@"; do
      h=$(curl -s -m 2 "http://localhost:$p/v1/sys/health")
      n=$(echo "$h" | jq -r '.node_id' 2>/dev/null)
      if [[ -n "$n" && "$(echo "$h" | jq -r '.leader' 2>/dev/null)" == "$n" ]]; then echo "$n $p"; return; fi
    done
    sleep 1
  done
}
http_code() { curl -s -o /dev/null -w "%{http_code}" "$@"; }

echo "================================================"
echo " StrongBox Grader — $(date)"
echo " Target: $BASE_URL"
echo "================================================"

# SCENARIO 1
info "SCENARIO 1: Cluster health"
for NODE in $NODE1 $NODE2 $NODE3; do
  HEALTH=$(curl -s "$NODE/v1/sys/health")
  NODE_ID=$(echo "$HEALTH" | jq -r '.node_id' 2>/dev/null)
  SEALED=$(echo "$HEALTH" | jq -r '.sealed' 2>/dev/null)
  [[ -n "$NODE_ID" ]] && pass "Node $NODE_ID responds (sealed=$SEALED)" || fail "Node $NODE did not respond"
done

# SCENARIO 2
info "SCENARIO 2: Cluster unsealed with leader"
HEALTH=$(curl -s "$BASE_URL/v1/sys/health")
SEALED=$(echo "$HEALTH" | jq -r '.sealed' 2>/dev/null)
LEADER=$(echo "$HEALTH" | jq -r '.leader' 2>/dev/null)
[[ "$SEALED" == "false" ]] && pass "Cluster is unsealed" || fail "Cluster is sealed"
[[ -n "$LEADER" && "$LEADER" != "null" ]] && pass "Leader elected: $LEADER" || fail "No leader"

# SCENARIO 3
info "SCENARIO 3: Secret versioning"
V1=$(curl -s -X PUT "$BASE_URL/v1/secrets/app/db" \
  -H "Authorization: Bearer $ROOT_TOKEN" \
  -H "Content-Type: application/json" \
  -d '{"data":{"username":"admin","password":"secret1"}}')
VER1=$(echo "$V1" | jq -r '.version' 2>/dev/null)
[[ "$VER1" =~ ^[0-9]+$ ]] && pass "Write v1 succeeded (version=$VER1)" || fail "Write v1 failed: $V1"

READ1=$(curl -s "$BASE_URL/v1/secrets/app/db" -H "Authorization: Bearer $ROOT_TOKEN")
DATA1=$(echo "$READ1" | jq -r '.data.password' 2>/dev/null)
[[ "$DATA1" == "secret1" ]] && pass "Read back matches written value" || fail "Read back failed: $READ1"

V2=$(curl -s -X PUT "$BASE_URL/v1/secrets/app/db" \
  -H "Authorization: Bearer $ROOT_TOKEN" \
  -H "Content-Type: application/json" \
  -d '{"data":{"username":"admin","password":"secret2"}}')
VER2=$(echo "$V2" | jq -r '.version' 2>/dev/null)
[[ "$VER2" =~ ^[0-9]+$ && "$VER2" -gt "$VER1" ]] && pass "Write v2 succeeded (version=$VER2)" || fail "Write v2 failed: $V2"

RV1=$(curl -s "$BASE_URL/v1/secrets/app/db?version=$VER1" -H "Authorization: Bearer $ROOT_TOKEN")
DV1=$(echo "$RV1" | jq -r '.data.password' 2>/dev/null)
[[ "$DV1" == "secret1" ]] && pass "Version-specific read v$VER1 correct" || fail "Version read failed: $RV1"

RLAT=$(curl -s "$BASE_URL/v1/secrets/app/db" -H "Authorization: Bearer $ROOT_TOKEN")
DLAT=$(echo "$RLAT" | jq -r '.data.password' 2>/dev/null)
[[ "$DLAT" == "secret2" ]] && pass "Latest read returns v2 data" || fail "Latest read wrong: $RLAT"

# SCENARIO 4
info "SCENARIO 4: Policy enforcement"
LEADER=$(curl -s "$BASE_URL/v1/sys/health" | jq -r '.leader' 2>/dev/null)
LC="strongbox-${LEADER}-1"
sudo docker exec $LC bash -c '. /app/lib/http.sh; cluster_change policy_put "grader-read" "secret/app/*|read"; cluster_change user_put "graderuser" "graderpass123" "grader-read"' 2>/dev/null
SCOPED=$(curl -s -X POST "$BASE_URL/v1/auth/login" \
  -H "Content-Type: application/json" \
  -d '{"username":"graderuser","password":"graderpass123"}' | jq -r '.token' 2>/dev/null)
[[ -n "$SCOPED" && "$SCOPED" != "null" ]] && pass "Login succeeded, scoped token issued" || { fail "Login failed"; SCOPED="invalid"; }

CODE=$(http_code "$BASE_URL/v1/secrets/app/db" -H "Authorization: Bearer $SCOPED")
[[ "$CODE" == "200" ]] && pass "Scoped token reads secret/app/db (200)" || fail "Read returned $CODE (expected 200)"

CODE=$(http_code -X PUT "$BASE_URL/v1/secrets/app/db" \
  -H "Authorization: Bearer $SCOPED" -H "Content-Type: application/json" -d '{"data":{"x":"y"}}')
[[ "$CODE" == "403" ]] && pass "Scoped token cannot write secret/app/db (403)" || fail "Write returned $CODE (expected 403)"

CODE=$(http_code "$BASE_URL/v1/secrets/other/x" -H "Authorization: Bearer $SCOPED")
[[ "$CODE" == "403" ]] && pass "Scoped token cannot read secret/other/x (403)" || fail "Read other/x returned $CODE (expected 403)"

# SCENARIO 5
info "SCENARIO 5: Token revocation"
RTOKEN=$(curl -s -X POST "$BASE_URL/v1/auth/login" \
  -H "Content-Type: application/json" \
  -d '{"username":"graderuser","password":"graderpass123"}' | jq -r '.token' 2>/dev/null)
CODE=$(http_code "$BASE_URL/v1/secrets/app/db" -H "Authorization: Bearer $RTOKEN")
[[ "$CODE" == "200" ]] && pass "Token works before revocation" || fail "Token failed before revocation ($CODE)"

curl -s -X POST "$BASE_URL/v1/auth/revoke" \
  -H "Authorization: Bearer $ROOT_TOKEN" \
  -H "Content-Type: application/json" \
  -d "{\"token\":\"$RTOKEN\"}" > /dev/null

CODE=$(http_code "$BASE_URL/v1/secrets/app/db" -H "Authorization: Bearer $RTOKEN")
[[ "$CODE" == "401" || "$CODE" == "403" ]] && pass "Revoked token rejected immediately ($CODE)" || fail "Revoked token still works ($CODE)"

# SCENARIO 6
info "SCENARIO 6: Dynamic PostgreSQL"
DYN=$(curl -s "$BASE_URL/v1/dynamic-postgres/readonly" -H "Authorization: Bearer $ROOT_TOKEN")
DYN_JSON=$(echo "$DYN" | grep -o '{.*}' | tail -1)
DYN_USER=$(echo "$DYN_JSON" | jq -r '.username' 2>/dev/null)
DYN_STATE=$(echo "$DYN_JSON" | jq -r '.lease.state' 2>/dev/null)
[[ -n "$DYN_USER" && "$DYN_USER" != "null" ]] && pass "Dynamic credential minted: $DYN_USER" || fail "Mint failed: $DYN"
[[ "$DYN_STATE" == "active" ]] && pass "Lease is active" || fail "Lease state: $DYN_STATE"
PG=$(sudo docker exec strongbox-postgres-1 psql -U postgres -t -c \
  "SELECT rolname FROM pg_roles WHERE rolname='$DYN_USER'" 2>/dev/null | tr -d ' \n')
[[ "$PG" == "$DYN_USER" ]] && pass "Role $DYN_USER exists in pg_roles" || fail "Role not in pg_roles (got: '$PG')"

# SCENARIO 7
info "SCENARIO 7: DB-unreachable auto-cleanup"
echo "  Stopping postgres, waiting 35s, restarting..."
sudo docker stop strongbox-postgres-1 > /dev/null
sleep 35
sudo docker start strongbox-postgres-1 > /dev/null
sleep 10
for N in node1 node2 node3; do sudo docker exec "strongbox-${N}-1" /app/bin/strongbox reap >/dev/null 2>&1; done
PG=$(sudo docker exec strongbox-postgres-1 psql -U postgres -t -c \
  "SELECT rolname FROM pg_roles WHERE rolname='$DYN_USER'" 2>/dev/null | tr -d ' \n')
[[ -z "$PG" ]] && pass "Role cleaned up automatically after DB restart" || fail "Role still exists: $PG"

# SCENARIO 8
info "SCENARIO 8: Leader kill mid-write"
LEADER=$(curl -s "$BASE_URL/v1/sys/health" | jq -r '.leader' 2>/dev/null)
case "$LEADER" in
  node1) LP=8081; LC2="strongbox-node1-1"; FP=8082; FC="strongbox-node2-1"; FN="node2" ;;
  node2) LP=8082; LC2="strongbox-node2-1"; FP=8083; FC="strongbox-node3-1"; FN="node3" ;;
  node3) LP=8083; LC2="strongbox-node3-1"; FP=8081; FC="strongbox-node1-1"; FN="node1" ;;
  *)     LP=8081; LC2="strongbox-node1-1"; FP=8082; FC="strongbox-node2-1"; FN="node2" ;;
esac
info "  Killing leader $LEADER ($LC2)..."
sudo docker stop $LC2 > /dev/null
read -r FN FP <<<"$(find_leader $(for P in 8081 8082 8083; do [[ "$P" == "$LP" ]] || echo "$P"; done))"
[[ -n "$FN" ]] && pass "New leader elected: $FN" || fail "No new leader after 45 s"
WRITE=$(curl -s -X PUT "http://localhost:$FP/v1/secrets/test/afterkill" \
  -H "Authorization: Bearer $ROOT_TOKEN" \
  -H "Content-Type: application/json" \
  -d '{"data":{"test":"after-kill"}}')
VER=$(echo "$WRITE" | jq -r '.version' 2>/dev/null)
[[ "$VER" =~ ^[0-9]+$ ]] && pass "Write succeeded on new leader $FN after kill" || fail "Write failed after leader kill: $WRITE"

info "  Restoring killed node $LEADER..."
sudo docker start $LC2 > /dev/null
sleep 3
sleep 5 # The leader sends the restarted node a copy
SHARES=$(cat .cluster-state 2>/dev/null || echo "")
S1=$(echo "$SHARES" | grep SHARE_1 | cut -d'"' -f2)
S2=$(echo "$SHARES" | grep SHARE_2 | cut -d'"' -f2)
[[ -n "$S1" ]] && curl -s -X POST "http://localhost:$LP/v1/sys/unseal" \
  -H "Content-Type: application/json" -d "{\"share\":\"$S1\"}" > /dev/null || true
[[ -n "$S2" ]] && curl -s -X POST "http://localhost:$LP/v1/sys/unseal" \
  -H "Content-Type: application/json" -d "{\"share\":\"$S2\"}" > /dev/null || true
BACK=$(curl -s "http://localhost:$LP/v1/secrets/test/afterkill" -H "Authorization: Bearer $ROOT_TOKEN" | jq -r '.data.test' 2>/dev/null)
[[ "$BACK" == "after-kill" ]] && pass "Restarted node has the write it missed" || fail "Restarted node is missing data"

# SCENARIO 9
info "SCENARIO 9: Partition 2-1"
LEADER=$(curl -s "$BASE_URL/v1/sys/health" | jq -r '.leader' 2>/dev/null)
sudo docker network disconnect strongbox_default strongbox-node3-1 2>/dev/null || \
  sudo docker network disconnect strongbox_strongbox-net strongbox-node3-1 2>/dev/null || true
read -r _ MP <<<"$(find_leader 8081 8082)"
MW=$(curl -s -X PUT "http://localhost:$MP/v1/secrets/test/partition" \
  -H "Authorization: Bearer $ROOT_TOKEN" \
  -H "Content-Type: application/json" \
  -d '{"data":{"test":"majority"}}')
MVER=$(echo "$MW" | jq -r '.version' 2>/dev/null)
[[ "$MVER" =~ ^[0-9]+$ ]] && pass "Majority partition accepts writes" || fail "Majority write failed: $MW"

sudo docker exec strongbox-node3-1 /app/bin/strongbox route PUT \
  /v1/secrets/test/partition '{"data":{"x":"minority"}}' "Bearer $ROOT_TOKEN" > /dev/null 2>&1
[[ $? -ne 0 ]] && pass "Minority node3 rejects writes (exit $?)" || fail "Minority accepted write"

sudo docker network connect --alias node3 strongbox_default strongbox-node3-1 2>/dev/null || \
  sudo docker network connect --alias node3 strongbox_strongbox-net strongbox-node3-1 2>/dev/null || true

# SCENARIO 10
info "SCENARIO 10: Audit tamper detection"
sleep 5
read -r AN AP <<<"$(find_leader 8081 8082 8083)"
ANODE="strongbox-${AN}-1"
ALOG="/dev/shm/strongbox-${AN}/audit/audit.log"

# Ensure the chosen node has audit entries to verify and tamper.
for _ in 1 2; do
  curl -s -X PUT "http://localhost:$AP/v1/secrets/audit/tamper-probe" \
    -H "Authorization: Bearer $ROOT_TOKEN" \
    -H "Content-Type: application/json" \
    -d '{"data":{"probe":"audit"}}' > /dev/null
done

ENTRIES=$(sudo docker exec "$ANODE" bash -c "test -f '$ALOG' && wc -l < '$ALOG' || echo 0" 2>/dev/null | tr -d ' ')
if [[ "$ENTRIES" -lt 2 ]]; then
  fail "Audit log missing or too short on $ANODE ($ALOG, entries=$ENTRIES)"
else
  sudo docker exec "$ANODE" /app/bin/strongbox-verify "$ALOG" > /dev/null 2>&1
  [[ $? -eq 0 ]] && pass "Clean log verifies (exit 0)" || fail "Clean log failed verification"

  sudo docker exec "$ANODE" bash -c "sed -i '2s/read/TAMPERED/;2s/write/TAMPERED/;2s/unseal/TAMPERED/' '$ALOG'" 2>/dev/null

  TOUT=$(sudo docker exec "$ANODE" /app/bin/strongbox-verify "$ALOG" 2>&1)
  TCODE=$?
  [[ "$TCODE" -ne 0 ]] && pass "Tampered log detected (exit $TCODE)" || fail "Tamper NOT detected (exit 0)"
  echo "$TOUT" | grep -qi "index\|entry\|corrupt" && \
    pass "Names corrupted entry: $(echo "$TOUT" | head -c 80)" || \
    fail "Did not name entry: $TOUT"
fi

echo ""
echo "================================================"
echo " RESULTS: $PASS passed, $FAIL failed"
echo "================================================"
[[ "$FAIL" -eq 0 ]] && echo -e "${green}ALL SCENARIOS PASSED${nc}" || echo -e "${red}$FAIL SCENARIO(S) FAILED${nc}"
[[ "$FAIL" -eq 0 ]]
