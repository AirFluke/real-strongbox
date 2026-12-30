#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

BASE_URL="${BASE_URL:-http://localhost:8081}"

chmod +x bin/strongbox bin/strongbox-verify lib/shamir.py scripts/*.sh test/integration/*.sh 2>/dev/null || true

touch .env
grep -q '^STRONGBOX_CLUSTER_KEY=.' .env || echo "STRONGBOX_CLUSTER_KEY=$(openssl rand -hex 32)" >>.env

sudo docker compose down --remove-orphans >/dev/null 2>&1 || true
sudo docker compose up -d --build --force-recreate

echo "Waiting for node1..."
for _ in $(seq 1 30); do
  if curl -fsS "$BASE_URL/v1/sys/health" >/dev/null 2>&1; then
    break
  fi
  sleep 1
done

INIT="$(curl -fsS -X POST "$BASE_URL/v1/sys/init")"
ROOT_TOKEN="$(printf '%s' "$INIT" | jq -r '.root_token')"
SHARE_1="$(printf '%s' "$INIT" | jq -r '.shares[0]')"
SHARE_2="$(printf '%s' "$INIT" | jq -r '.shares[1]')"
SHARE_3="$(printf '%s' "$INIT" | jq -r '.shares[2]')"

curl -fsS -X POST "$BASE_URL/v1/sys/unseal" -H "Content-Type: application/json" -d "{\"share\":\"$SHARE_1\"}" >/dev/null
curl -fsS -X POST "$BASE_URL/v1/sys/unseal" -H "Content-Type: application/json" -d "{\"share\":\"$SHARE_2\"}" >/dev/null

cat > .cluster-state <<EOF
ROOT_TOKEN="$ROOT_TOKEN"
SHARE_1="$SHARE_1"
SHARE_2="$SHARE_2"
SHARE_3="$SHARE_3"
BASE_URL="$BASE_URL"
EOF

printf '%s\n' "$ROOT_TOKEN" > root-token.txt
chmod 600 root-token.txt .cluster-state

echo
echo "Cluster prepared for grader."
echo "Health:"
curl -s "$BASE_URL/v1/sys/health" | jq .
echo
echo "Run grader with:"
echo "ROOT_TOKEN='$ROOT_TOKEN' BASE_URL='$BASE_URL' bash test/integration/grader.sh"
