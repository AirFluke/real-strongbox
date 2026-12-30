#!/usr/bin/env bash
# Real failover test: cuts off and kills leaders in a three-node cluster.
# It never sets the leader by hand. Needs Docker Compose.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/../.."

FAILS=0
ok() { echo "ok - $1"; }
bad() { echo "not ok - $1"; FAILS=$((FAILS + 1)); }
check() { if [[ "$2" == *"$3"* ]]; then ok "$1"; else bad "$1 (got: ${2:-nothing})"; fi; }
field() { sed -n "s/.*\"$1\":\"\{0,1\}\([^\",}]*\).*/\1/p"; }
# Runs inside the node, so it still works when the node is cut off.
api() { docker exec "strongbox-$1-1" /app/bin/strongbox route "$2" "$3" "${4:-}" "Bearer ${ROOT:-}" 2>/dev/null; }
leader_of() { api "$1" GET /v1/sys/health | field leader; }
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
docker compose up -d --build node1 node2 node3 >/dev/null 2>&1 || { echo "cluster did not start"; exit 1; }
for _ in $(seq 30); do curl -sf localhost:8081/v1/sys/health >/dev/null && curl -sf localhost:8083/v1/sys/health >/dev/null && break; sleep 1; done

INIT="$(curl -s -X POST localhost:8081/v1/sys/init)"
ROOT="$(printf '%s' "$INIT" | field root_token)"
for share in $(printf '%s' "$INIT" | sed 's/.*"shares":\[\([^]]*\)\].*/\1/' | tr -d '"' | tr ',' ' ' | cut -d' ' -f1,2); do
  curl -s -X POST localhost:8081/v1/sys/unseal -d "{\"share\":\"$share\"}" >/dev/null
done

check "leader accepts a write" "$(write node1)" '"version":'
check "follower refuses a write and names the leader" "$(write node2)" '"leader":"node1"'

NET="$(docker inspect -f '{{range $k, $v := .NetworkSettings.Networks}}{{$k}}{{end}}' strongbox-node1-1)"
docker network disconnect "$NET" strongbox-node1-1
check "cut-off leader refuses a write straight away" "$(write node1)" '"error":"no quorum"'

NEW="$(agree node2 node3)"
if [[ -n "$NEW" ]]; then
  ok "majority side elects a new leader ($NEW)"
  check "new leader accepts a write" "$(write "$NEW")" '"version":'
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
  docker kill "strongbox-$BACK-1" >/dev/null
  LEFT=(); for n in node1 node2 node3; do [[ $n == "$BACK" ]] || LEFT+=("$n"); done
  NEXT="$(agree "${LEFT[@]}")"
  if [[ -n "$NEXT" ]]; then
    ok "remaining nodes replace a killed leader ($NEXT)"
    check "replacement accepts a write" "$(write "$NEXT")" '"version":'
    for n in "${LEFT[@]}"; do [[ $n == "$NEXT" ]] || docker kill "strongbox-$n-1" >/dev/null; done
    check "last node standing refuses a write" "$(write "$NEXT")" '"error":"no quorum"'
  else
    bad "remaining nodes replace a killed leader"
  fi
fi

echo "failures: $FAILS"
[[ $FAILS == 0 ]]
