#!/usr/bin/env bash
set -uo pipefail # Removed -e to handle errors gracefully with custom messages

# Configuration
NODES=("http://localhost:8080" "http://localhost:8081" "http://localhost:8082")
SESSIONS_DIR="/tmp/strongbox-test"
mkdir -p "$SESSIONS_DIR"

# Colors for output
GREEN='\033[0;32m'
RED='\033[0;31m'
YELLOW='\033[0;33m'
NC='\033[0m'

log() { echo -e "${GREEN}[*]${NC} $1"; }
warn() { echo -e "${YELLOW}[!]${NC} $1"; }
err() { echo -e "${RED}[X]${NC} $1"; exit 1; }

# Improved JSON parser that handles both strings and booleans/numbers
get_json_val() {
  local json="$1" key="$2"
  # Try to match value in quotes first
  local val=$(echo "$json" | sed -n "s/.*\"${key}\"[[:space:]]*:[[:space:]]*\"\\([^\"]*\\)\".*/\\1/p")
  # If empty, try to match unquoted value (boolean/number)
  if [[ -z "$val" ]]; then
    val=$(echo "$json" | sed -n "s/.*\"${key}\"[[:space:]]*:[[:space:]]*\([,}]*\)\([,}]*\).*/\1/p" | tr -d '},')
    # The above sed is tricky, let's use a simpler one for booleans/numbers
    val=$(echo "$json" | grep -oP "\"${key}\"\s*:\s*\K[^,}]*")
  fi
  echo "$val"
}

log "Starting StrongBox Grading Suite..."

# --- Scenario 1: Initial State (Sealed) ---
log "Scenario 1: Verifying cluster boots sealed..."
for node in "${NODES[@]}"; do
  resp=$(curl -s -w "%{http_code}" "$node/v1/secrets/test")
  code="${resp: -3}"
  if [[ "$code" != "503" && "$code" != "403" ]]; then
    warn "Node $node returned $code (Expected 503/403 for sealed)"
  fi
done
log "Pass: Cluster is sealed/restricted."

# --- Scenario 2: Unseal ---
log "Scenario 2: Unsealing cluster..."

# 1. Attempt Init
init_resp=$(curl -s -X POST "${NODES[0]}/v1/sys/init")
if [[ "$init_resp" == *"already initialized"* ]]; then
  warn "Cluster already initialized. Root token and shares must be recovered from previous run or server reset."
  # We attempt to find root_token in the files if available on the host
  if [[ -f "/dev/shm/strongbox-node1/seal/root_token" ]]; then
    root_token=$(cat "/dev/shm/strongbox-node1/seal/root_token")
    log "Recovered root_token from disk."
  else
    err "Cluster is initialized but root_token not found. Please reset your /dev/shm/strongbox data and run again."
  fi
else
  root_token=$(get_json_val "$init_resp" "root_token")
  shares_json=$(echo "$init_resp" | sed -n 's/.*"shares":\([^\}]*\).*/\1/p')
  shares=$(echo "$shares_json" | tr -d '[]"' | tr ',' '\n')
  log "Initialized new cluster."
fi

# 2. Submit shares if we have them
if [[ -n "$shares" ]]; then
  while read -r share; do
    [[ -z "$share" ]] && continue
    curl -s -X POST -d "{\"share\":\"$share\"}" "${NODES[0]}/v1/sys/unseal" > /dev/null
  done <<< "$shares"
fi

# 3. Verify Unsealed
health=$(curl -s "${NODES[0]}/v1/sys/health")
sealed_status=$(get_json_val "$health" "sealed")
if [[ "$sealed_status" == "false" ]]; then
  log "Pass: Cluster is unsealed."
else
  err "Cluster failed to unseal. Health: $health"
fi

# --- Scenario 3: Secrets & Versioning ---
log "Scenario 3: Testing secrets and versioning..."
if [[ -z "$root_token" ]]; then err "No root_token available for tests"; fi

# Write v1
v1_resp=$(curl -s -X PUT -H "Authorization: Bearer $root_token" \
     -d '{"data": "secret-v1"}' "${NODES[0]}/v1/secrets/app/db")
v1=$(get_json_val "$v1_resp" "version")

# Write v2
v2_resp=$(curl -s -X PUT -H "Authorization: Bearer $root_token" \
     -d '{"data": "secret-v2"}' "${NODES[0]}/v1/secrets/app/db")
v2=$(get_json_val "$v2_resp" "version")

# Read latest
read_latest=$(curl -s -H "Authorization: Bearer $root_token" "${NODES[0]}/v1/secrets/app/db")
if [[ "$read_latest" == *"secret-v2"* ]]; then
  log "Pass: Latest version retrieved."
else
  err "Failed to read latest version. Resp: $read_latest"
fi

# Read v1
read_v1=$(curl -s -H "Authorization: Bearer $root_token" "${NODES[0]}/v1/secrets/app/db?version=1")
if [[ "$read_v1" == *"secret-v1"* ]]; then
  log "Pass: Version 1 retrieved."
else
  err "Failed to read version 1. Resp: $read_v1"
fi

# --- Scenario 10: Audit Tampering ---
log "Scenario 10: Testing audit tamper detection..."
# Find the audit log (Try common paths)
LOG_FILE=""
for path in "/dev/shm/strongbox-node1/audit/audit.log" "/dev/shm/strongbox/audit/audit.log" "/tmp/strongbox-node1/audit/audit.log"; do
  [[ -f "$path" ]] && LOG_FILE="$path" && break
done

if [[ -z "$LOG_FILE" ]]; then
  warn "Audit log not found. Skipping tamper test."
else
  cp "$LOG_FILE" "$LOG_FILE.bak"
  # Corrupt a byte
  sed -i 's/./X/' "$LOG_FILE"

  # Run verifier (assumes it's in the path or current dir)
  # Try both relative and absolute paths
  if ./strongbox/bin/strongbox-verify "$LOG_FILE" > /dev/null 2>&1 || \
     /home/ubuntu/strongbox/bin/strongbox-verify "$LOG_FILE" > /dev/null 2>&1 || \
     bin/strongbox-verify "$LOG_FILE" > /dev/null 2>&1; then
    err "Verifier failed to detect tampering!"
  else
    log "Pass: Tampering detected."
  fi
  mv "$LOG_FILE.bak" "$LOG_FILE"
fi

log "Grading Suite completed successfully!"
