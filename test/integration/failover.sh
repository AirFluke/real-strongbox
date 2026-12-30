#!/usr/bin/env bash
# Real failover test: cuts off and kills leaders in a three-node cluster.
# It never sets the leader by hand. Also checks unsealing, node authentication
# and that secrets survive each failure. Needs Docker Compose.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/../.."

export STRONGBOX_CLUSTER_KEY="${STRONGBOX_CLUSTER_KEY:-$(openssl rand -hex 32)}"
FAILS=0
ok() { echo "ok - $1"; }
bad() { echo "not ok - $1"; FAILS=$((FAILS + 1)); }
check() { if [[ "$2" == *"$3"* ]]; then ok "$1"; else bad "$1 (got: ${2:-nothing})"; fi; }
field() { sed -n "s/.*\"$1\":\"\{0,1\}\([^\",}]*\).*/\1/p"; }
# Runs inside the node, so it still works when the node is cut off.
api() { docker exec "strongbox-$1-1" /app/bin/strongbox route "$2" "$3" "${4:-}" "Bearer ${ROOT:-}" 2>/dev/null; }
leader_of() { api "$1" GET /v1/sys/health | field leader; }
read_secret() { api "$1" GET "/v1/secrets/test/$2"; }
write() { api "$1" PUT /v1/secrets/test/failover '{"data":{"from":"'"$1"'"}}'; }
# Waits until every listed node names the same leader, and that leader is one of them.
agree() {
  local first node same
  for _ in $(seq 45); do
    first="$(leader_of "$1")"; same=1
    for node in "$@"; do [[ "$(leader_of "$node")" == "$first" ]] || same=0; done
    if [[ $same == 1 && " $* " == *" $first "* ]]; then echo "$first"; return; fi
    sleep 1
  done
}

cleanup() { docker compose down -v --remove-orphans >/dev/null 2>&1; }
trap cleanup EXIT
docker compose up -d --build node1 node2 node3 nginx >/dev/null 2>&1 || { echo "cluster did not start"; exit 1; }
for _ in $(seq 30); do curl -sf localhost:8081/v1/sys/health >/dev/null && curl -sf localhost:8083/v1/sys/health >/dev/null && break; sleep 1; done

INIT="$(curl -s -X POST localhost:8081/v1/sys/init)"
ROOT="$(printf '%s' "$INIT" | field root_token)"
IFS=' ' read -r S1 S2 _ <<<"$(printf '%s' "$INIT" | sed 's/.*"shares":\["\([^]]*\)"\].*/\1/; s/","/ /g')"
unseal() { curl -s -X POST "localhost:$1/v1/sys/unseal" -d "{\"share\":\"$2\"}"; }
sealed() { curl -s "localhost:$1/v1/sys/health" | field sealed; }

unseal 8081 "1-$(printf '7,%.0s' $(seq 31))7" >/dev/null
check "made-up shares do not unseal" "$(unseal 8081 "2-$(printf '9,%.0s' $(seq 31))9")" '"error":"shares do not match"'
for path in /v1/sys/unseal-internal /v1/sys/init-internal /v1/internal/unseal /v1/internal/replicate; do
  curl -s -X POST "localhost:8082$path" -d '{"kek":"x","root_token":"x"}' >/dev/null
  curl -s -X POST "localhost:8082$path" -H "Authorization: Cluster $(date +%s):$(printf 'a%.0s' $(seq 64))" -d '{"kek":"x"}' >/dev/null
done
check "unsigned and wrongly signed node messages are refused" "$(curl -s -X POST localhost:8082/v1/internal/vote -d '{"term":9}')$(sealed 8082)" '"error":"forbidden"}true'
unseal 8081 "$S1" >/dev/null
check "real shares unseal" "$(unseal 8081 "$S2")" '"sealed":false'
check "the other nodes unseal too" "$(sealed 8082) $(sealed 8083)" "false false"
check "init cannot be repeated" "$(curl -s -X POST localhost:8083/v1/sys/init)" "already initialized"

api node1 PUT /v1/secrets/test/kept '{"data":{"value":"survives"}}' >/dev/null
check "a secret can be read from another node" "$(read_secret node3 kept)" '"value":"survives"'
check "leader accepts a write" "$(write node1)" '"version":'
check "follower refuses a write and names the leader" "$(write node2)" '"leader":"node1"'

NET="$(docker inspect -f '{{range $k, $v := .NetworkSettings.Networks}}{{$k}}{{end}}' strongbox-node1-1)"
docker network disconnect "$NET" strongbox-node1-1
check "cut-off leader refuses a write straight away" "$(write node1)" '"error":"no quorum"'

NEW="$(agree node2 node3)"
if [[ -n "$NEW" ]]; then
  ok "majority side elects a new leader ($NEW)"
  check "new leader has the old secret" "$(read_secret "$NEW" kept)" '"value":"survives"'
  check "new leader continues the version numbers" "$(write "$NEW")" '"version":2'
else
  bad "majority side elects a new leader (none after 45 s)"
fi
check "cut-off leader still refuses writes once replaced" "$(write node1)" '"error":"no'
# It re-checks every few seconds, so stepping down can lag behind the election.
for _ in $(seq 20); do [[ "$(leader_of node1)" != node1 ]] && break; sleep 1; done
if [[ "$(leader_of node1)" != node1 ]]; then ok "cut-off leader steps down"; else bad "cut-off leader steps down"; fi

docker network connect --alias node1 "$NET" strongbox-node1-1
BACK="$(agree node1 node2 node3)"
if [[ -n "$BACK" ]]; then ok "all nodes agree after reconnecting ($BACK)"; else bad "all nodes agree after reconnecting"; fi

if [[ -n "$BACK" ]]; then
  for _ in $(seq 10); do [[ "$(read_secret node1 failover)" == *'"version":2'* ]] && break; sleep 1; done
  check "reconnected node receives the write it missed" "$(read_secret node1 failover)" '"version":2'
  # Kill the leader while writes are streaming in, and note which were confirmed.
  CONFIRMED="$(mktemp)" WRITING="$(mktemp)"
  for w in 1 2 3; do
    (
      n=0
      while [[ -e "$WRITING" ]]; do
        n=$((n + 1))
        reply="$(curl -s -m 10 -X PUT "localhost:8080/v1/secrets/stream/$w-$n" -H "Authorization: Bearer $ROOT" -d "{\"data\":{\"n\":\"$w-$n\"}}")"
        [[ "$reply" == *'"version":'* ]] && echo "$w-$n" >>"$CONFIRMED"
      done
    ) &
  done
  sleep 4
  BEFORE="$(wc -l <"$CONFIRMED")"
  docker kill "strongbox-$BACK-1" >/dev/null
  LEFT=(); for n in node1 node2 node3; do [[ $n == "$BACK" ]] || LEFT+=("$n"); done
  NEXT="$(agree "${LEFT[@]}")"
  if [[ -n "$NEXT" ]]; then
    ok "remaining nodes replace a killed leader ($NEXT)"
    sleep 3
    rm -f "$WRITING"; wait
    TOTAL=0 LOST=0
    while read -r key; do
      TOTAL=$((TOTAL + 1))
      [[ "$(curl -s "localhost:808${NEXT#node}/v1/secrets/stream/$key" -H "Authorization: Bearer $ROOT")" == *"\"n\":\"$key\""* ]] || LOST=$((LOST + 1))
    done <"$CONFIRMED"
    if ((BEFORE > 0 && TOTAL > BEFORE && LOST == 0)); then
      ok "no confirmed write is lost when the leader dies mid-stream ($BEFORE confirmed before, $((TOTAL - BEFORE)) after)"
    else
      bad "confirmed writes lost: $LOST of $TOTAL ($BEFORE before the kill)"
    fi
    check "replacement accepts a write" "$(write "$NEXT")" '"version":3'
    # nginx takes the nodes in turn, so three writes start at the dead node at least once.
    VIA_NGINX=""
    for _ in 1 2 3; do
      VIA_NGINX+="$(curl -s -X PUT localhost:8080/v1/secrets/test/nginx -H "Authorization: Bearer $ROOT" -d '{"data":{"a":"b"}}' | field version) "
    done
    check "writes through nginx skip the dead node and find the new leader" "$VIA_NGINX" "1 2 3 "

    docker start "strongbox-$BACK-1" >/dev/null
    PORT="808${BACK#node}"
    for _ in $(seq 20); do [[ "$(unseal "$PORT" "$S1")" == *progress* ]] && break; sleep 1; done
    check "restarted node comes back sealed" "$(sealed "$PORT")" "true"
    unseal "$PORT" "$S2" >/dev/null
    check "restarted node gets every secret back" "$(read_secret "$BACK" kept)$(read_secret "$BACK" failover)" '"version":3'
    check "restarted node keeps the older secret" "$(read_secret "$BACK" kept)" '"value":"survives"'

    for n in node1 node2 node3; do [[ $n == "$NEXT" ]] || docker kill "strongbox-$n-1" >/dev/null; done
    check "last node standing refuses a write" "$(write "$NEXT")" '"error":"no quorum"'
  else
    rm -f "$WRITING"; wait
    bad "remaining nodes replace a killed leader"
  fi
fi

echo "failures: $FAILS"
[[ $FAILS == 0 ]]
