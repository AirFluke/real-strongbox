#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
. "$SCRIPT_DIR/storage.sh"

: "${STRONGBOX_CLUSTER_NODES:=node1,node2,node3}"
: "${STRONGBOX_NODE_ID:=node1}"
: "${STRONGBOX_PEERS:=}" # Comma separated list of peer URLs
: "${STRONGBOX_LEADER_ID:=node1}"

cluster_majority() {
  local count
  IFS=',' read -ra nodes <<<"$STRONGBOX_CLUSTER_NODES"
  count="${#nodes[@]}"
  echo "$((count / 2 + 1))"
}

cluster_bootstrap() {
  storage_init
  [[ -f "$STRONGBOX_DATA_DIR/cluster/term" ]] || echo 1 >"$STRONGBOX_DATA_DIR/cluster/term"
  [[ -f "$STRONGBOX_DATA_DIR/cluster/voted_for" ]] || echo "none" >"$STRONGBOX_DATA_DIR/cluster/voted_for"
  [[ -f "$STRONGBOX_DATA_DIR/cluster/leader" ]] || echo "$STRONGBOX_LEADER_ID" >"$STRONGBOX_DATA_DIR/cluster/leader"
  if [[ ! -f "$STRONGBOX_DATA_DIR/cluster/role" ]]; then
    if [[ "$STRONGBOX_NODE_ID" == "$STRONGBOX_LEADER_ID" ]]; then
      echo "leader" >"$STRONGBOX_DATA_DIR/cluster/role"
    else
      echo "follower" >"$STRONGBOX_DATA_DIR/cluster/role"
    fi
  fi
}

cluster_term() {
  cluster_bootstrap
  cat "$STRONGBOX_DATA_DIR/cluster/term"
}

cluster_set_term() {
  echo "$1" >"$STRONGBOX_DATA_DIR/cluster/term"
}

cluster_role() {
  cluster_bootstrap
  cat "$STRONGBOX_DATA_DIR/cluster/role"
}

cluster_set_role() {
  echo "$1" >"$STRONGBOX_DATA_DIR/cluster/role"
}

cluster_voted_for() {
  cluster_bootstrap
  cat "$STRONGBOX_DATA_DIR/cluster/voted_for"
}

cluster_set_voted_for() {
  echo "$1" >"$STRONGBOX_DATA_DIR/cluster/voted_for"
}

cluster_leader() {
  cluster_bootstrap
  cat "$STRONGBOX_DATA_DIR/cluster/leader" 2>/dev/null || echo "none"
}

cluster_set_leader() {
  echo "$1" >"$STRONGBOX_DATA_DIR/cluster/leader"
}

cluster_is_leader() {
  [[ "$(cluster_role)" == "leader" || "$(cluster_leader)" == "$STRONGBOX_NODE_ID" ]]
}

cluster_require_leader() {
  if cluster_is_leader; then
    return 0
  fi
  printf '{"error":"not leader","leader":"%s"}' "$(cluster_leader)"
  return 1
}

# --- Consensus RPCs ---

# Handle RequestVote
consensus_handle_request_vote() {
  local term candidate_id
  term="$(json_field "$1" term)"
  candidate_id="$(json_field "$1" candidate_id)"

  local current_term
  current_term=$(cluster_term)

  if (( term > current_term )); then
    cluster_set_term "$term"
    cluster_set_role "follower"
    cluster_set_voted_for "none"
  fi

  local voted_for
  voted_for=$(cluster_voted_for)

  if (( term == current_term )) && { [[ "$voted_for" == "none" ]] || [[ "$voted_for" == "$candidate_id" ]]; }; then
    cluster_set_voted_for "$candidate_id"
    printf '{"term":%s,"vote_granted":true}' "$current_term"
  else
    printf '{"term":%s,"vote_granted":false}' "$current_term"
  fi
}

# Handle Heartbeat (AppendEntries)
consensus_handle_heartbeat() {
  local term leader_id
  term="$(json_field "$1" term)"
  leader_id="$(json_field "$1" leader_id)"

  local current_term
  current_term=$(cluster_term)

  if (( term > current_term )); then
    cluster_set_term "$term"
    cluster_set_role "follower"
    cluster_set_voted_for "none"
  fi

  if (( term >= current_term )); then
    cluster_set_role "follower"
    cluster_set_leader "$leader_id"
    # Reset election timeout
    echo "$(date +%s)" >"$STRONGBOX_DATA_DIR/cluster/last_heartbeat"
    printf '{"term":%s,"success":true}' "$current_term"
  else
    printf '{"term":%s,"success":false}' "$current_term"
  fi
}

# --- Consensus Loop ---

consensus_run() {
  local port="${1:-8080}"
  local election_timeout=$(( (RANDOM % 5) + 10 )) # 10-15s
  local heartbeat_interval=3

  cluster_bootstrap
  if [[ "$STRONGBOX_NODE_ID" == "$STRONGBOX_LEADER_ID" ]]; then
    cluster_set_role "leader"
    cluster_set_leader "$STRONGBOX_NODE_ID"
  else
    cluster_set_role "follower"
    cluster_set_leader "$STRONGBOX_LEADER_ID"
  fi
  echo "$(date +%s)" >"$STRONGBOX_DATA_DIR/cluster/last_heartbeat"

  while true; do
    local role
    role=$(cluster_role)

    if [[ "$role" == "follower" ]]; then
      local now last_hb
      now=$(date +%s)
      last_hb=$(cat "$STRONGBOX_DATA_DIR/cluster/last_heartbeat" 2>/dev/null || echo 0)
      if (( now - last_hb > election_timeout )); then
        echo "Election timeout! Starting election..." >&2
        cluster_set_role "candidate"
      fi
    elif [[ "$role" == "candidate" ]]; then
      local term votes
      term=$(($(cluster_term) + 1))
      cluster_set_term "$term"
      cluster_set_voted_for "$STRONGBOX_NODE_ID"
      votes=1

      for peer in ${STRONGBOX_PEERS//,/ }; do
        local resp
        resp=$(curl -s -X POST "$peer/v1/sys/consensus/request-vote" \
          -d "{\"term\":$term,\"candidate_id\":\"$STRONGBOX_NODE_ID\"}" || true)
        if [[ "$(json_field "$resp" vote_granted)" == "true" ]]; then
          votes=$((votes + 1))
        fi
      done

      if (( votes >= $(cluster_majority) )); then
        echo "Became leader for term $term" >&2
        cluster_set_role "leader"
        cluster_set_leader "$STRONGBOX_NODE_ID"
      else
        echo "Election failed, returning to follower" >&2
        cluster_set_role "follower"
        echo "$(date +%s)" >"$STRONGBOX_DATA_DIR/cluster/last_heartbeat"
      fi
    elif [[ "$role" == "leader" ]]; then
      local term
      term=$(cluster_term)
      for peer in ${STRONGBOX_PEERS//,/ }; do
        curl -s -X POST "$peer/v1/sys/consensus/heartbeat" \
          -d "{\"term\":$term,\"leader_id\":\"$STRONGBOX_NODE_ID\"}" >/dev/null || true
      done
    fi

    sleep "$heartbeat_interval"
  done
}
