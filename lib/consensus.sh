#!/usr/bin/env bash
# Leader election and the write gate.
#
# Two rules keep a cut-off leader from accepting writes:
#   1. Before every write, the leader must get a fresh reply from a majority.
#   2. A node that heard from a leader recently refuses to vote for another, so
#      no rival can win in the moment between that reply and the write.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
. "$SCRIPT_DIR/storage.sh"

: "${STRONGBOX_NODE_ID:=node1}"
: "${STRONGBOX_PEERS:=}" # Comma separated list of peer URLs
: "${STRONGBOX_LEADER_ID:=node1}"
: "${STRONGBOX_HEARTBEAT_INTERVAL:=3}"
: "${STRONGBOX_ELECTION_TIMEOUT:=10}" # Seconds; up to 5 more are added at random

# --- State. Each value is one small file, replaced atomically. ---

cluster_get() { cat "$STRONGBOX_DATA_DIR/cluster/$1"; }
cluster_set() { printf '%s\n' "$2" | storage_put cluster "$1"; }

cluster_term() { cluster_get term; }
cluster_role() { cluster_get role; }
cluster_leader() { cluster_get leader; }

# Runs a command while holding this node's state lock. Requests are handled by
# separate processes, so without it a node could vote twice in one term.
# Never call peers while holding the lock.
cluster_locked() {
  ( flock 9; "$@" ) 9>"$STRONGBOX_DATA_DIR/cluster.lock"
}

_cluster_init_state() {
  [[ -f "$STRONGBOX_DATA_DIR/cluster/role" ]] && return 0
  cluster_set term 1
  cluster_set voted_for none
  cluster_set leader "$STRONGBOX_LEADER_ID"
  cluster_set last_heartbeat "$(date +%s)"
  if [[ "$STRONGBOX_NODE_ID" == "$STRONGBOX_LEADER_ID" ]]; then
    cluster_set role leader
  else
    cluster_set role follower
  fi
}

cluster_bootstrap() {
  [[ -f "$STRONGBOX_DATA_DIR/cluster/role" ]] && return 0
  storage_init
  cluster_locked _cluster_init_state
}

cluster_majority() {
  local peers
  IFS=',' read -ra peers <<<"$STRONGBOX_PEERS"
  echo "$(((${#peers[@]} + 1) / 2 + 1))"
}

cluster_heartbeat_age() { echo "$(($(date +%s) - $(cluster_get last_heartbeat)))"; }

# --- State changes. Call these through cluster_locked. ---

_step_down() {
  cluster_set role follower
  if [[ "$(cluster_leader)" == "$STRONGBOX_NODE_ID" ]]; then
    cluster_set leader none
  fi
}

_adopt_term() {
  local term="$1"
  if ((term > $(cluster_term))); then
    cluster_set term "$term"
    cluster_set voted_for none
    _step_down
  fi
}

_quorum_reached() {
  local term="$1"
  [[ "$(cluster_role)" == leader && "$(cluster_term)" == "$term" ]] || return 1
  cluster_set last_heartbeat "$(date +%s)"
}

_start_election() {
  local term
  term="$(($(cluster_term) + 1))"
  cluster_set term "$term"
  cluster_set voted_for "$STRONGBOX_NODE_ID"
  cluster_set role candidate
  cluster_set leader none
  echo "$term"
}

_finish_election() {
  local term="$1" votes="$2"
  [[ "$(cluster_role)" == candidate && "$(cluster_term)" == "$term" ]] || return 0
  cluster_set last_heartbeat "$(date +%s)"
  if ((votes >= $(cluster_majority))); then
    cluster_set role leader
    cluster_set leader "$STRONGBOX_NODE_ID"
    echo "Became leader for term $term" >&2
  else
    cluster_set role follower
    echo "Election for term $term failed with $votes vote(s)" >&2
  fi
}

_answer_vote_request() {
  local term="$1" candidate="$2" voted_for
  if (($(cluster_heartbeat_age) < STRONGBOX_ELECTION_TIMEOUT)); then
    printf '{"term":%s,"vote_granted":false}' "$(cluster_term)"
    return 0
  fi
  _adopt_term "$term"
  voted_for="$(cluster_get voted_for)"
  if [[ "$term" == "$(cluster_term)" && ("$voted_for" == none || "$voted_for" == "$candidate") ]]; then
    cluster_set voted_for "$candidate"
    cluster_set last_heartbeat "$(date +%s)" # Give the candidate time to win
    printf '{"term":%s,"vote_granted":true}' "$term"
  else
    printf '{"term":%s,"vote_granted":false}' "$(cluster_term)"
  fi
}

_answer_heartbeat() {
  local term="$1" leader="$2"
  if ((term < $(cluster_term))); then
    printf '{"term":%s,"success":false}' "$(cluster_term)"
    return 0
  fi
  _adopt_term "$term"
  cluster_set role follower
  cluster_set leader "$leader"
  cluster_set last_heartbeat "$(date +%s)"
  printf '{"term":%s,"success":true}' "$term"
}

# --- Peer calls ---

# Posts to every peer at once and prints one response per line.
cluster_ask_peers() {
  local path="$1" body="$2" peer
  for peer in ${STRONGBOX_PEERS//,/ }; do
    {
      reply="$(curl -s -m 2 -X POST "$peer$path" -d "$body" || true)"
      printf '%s\n' "$reply"
    } &
  done
  wait
}

# Prints how many peers answered true for a field, and adopts any newer term seen.
cluster_count_yes() {
  local field="$1" replies="$2" reply term yes=0
  while IFS= read -r reply; do
    if [[ "$(json_field "$reply" "$field")" == true ]]; then
      yes=$((yes + 1))
    else
      term="$(json_field "$reply" term)"
      if [[ "$term" =~ ^[0-9]+$ ]]; then
        cluster_locked _adopt_term "$term"
      fi
    fi
  done <<<"$replies"
  echo "$yes"
}

# Succeeds only if this node leads and a majority confirms it right now.
cluster_confirm_quorum() {
  local term replies acks
  term="$(cluster_term)"
  [[ "$(cluster_role)" == leader ]] || return 1
  replies="$(cluster_ask_peers /v1/sys/consensus/heartbeat "{\"term\":$term,\"leader_id\":\"$STRONGBOX_NODE_ID\"}")"
  acks="$((1 + $(cluster_count_yes success "$replies")))"
  ((acks >= $(cluster_majority))) || return 1
  cluster_locked _quorum_reached "$term"
}

# The write gate. Prints the reason when it refuses.
cluster_require_leader() {
  if [[ "$(cluster_role)" != leader ]]; then
    printf '{"error":"not leader","leader":"%s"}' "$(cluster_leader)"
    return 1
  fi
  if ! cluster_confirm_quorum; then
    printf '{"error":"no quorum"}'
    return 1
  fi
}

# --- Request handlers ---

consensus_handle_request_vote() {
  local term candidate
  term="$(json_field "$1" term)"
  candidate="$(json_field "$1" candidate_id)"
  [[ "$term" =~ ^[0-9]+$ && -n "$candidate" ]] || { printf '{"error":"bad request"}'; return 1; }
  cluster_locked _answer_vote_request "$term" "$candidate"
}

consensus_handle_heartbeat() {
  local term leader
  term="$(json_field "$1" term)"
  leader="$(json_field "$1" leader_id)"
  [[ "$term" =~ ^[0-9]+$ && -n "$leader" ]] || { printf '{"error":"bad request"}'; return 1; }
  cluster_locked _answer_heartbeat "$term" "$leader"
}

# --- Background loop ---

consensus_elect() {
  local term replies votes
  term="$(cluster_locked _start_election)"
  replies="$(cluster_ask_peers /v1/sys/consensus/request-vote "{\"term\":$term,\"candidate_id\":\"$STRONGBOX_NODE_ID\"}")"
  votes="$((1 + $(cluster_count_yes vote_granted "$replies")))"
  cluster_locked _finish_election "$term" "$votes"
}

consensus_run() {
  local timeout
  cluster_bootstrap
  timeout="$((STRONGBOX_ELECTION_TIMEOUT + RANDOM % 6))"
  while true; do
    if [[ "$(cluster_role)" == leader ]]; then
      if ! cluster_confirm_quorum && (($(cluster_heartbeat_age) >= STRONGBOX_ELECTION_TIMEOUT)); then
        echo "Lost contact with the majority, stepping down" >&2
        cluster_locked _step_down
      fi
      sleep "$STRONGBOX_HEARTBEAT_INTERVAL"
    else
      if (($(cluster_heartbeat_age) >= timeout)); then
        consensus_elect
        timeout="$((STRONGBOX_ELECTION_TIMEOUT + RANDOM % 6))" # A new wait avoids repeated ties
      else
        sleep 1
      fi
    fi
  done
}
