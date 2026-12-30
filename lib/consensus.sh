#!/usr/bin/env bash
# Leader election and replication, following Raft's rules with one difference:
# instead of a log of changes, the leader sends its whole shared state.
#
#   - A change succeeds only once a majority of nodes have stored it.
#   - Each state has a version, "<term> <index>". Nodes only vote for a candidate
#     whose version is at least as new as theirs, so a new leader always has
#     every change that was reported as successful.
#   - A node that heard from a leader recently refuses to vote for another.
#   - Data is kept in memory, so a restarted node comes back empty. It neither
#     votes nor stands for election until it has been given a copy.
#   - Every message between nodes is signed with STRONGBOX_CLUSTER_KEY.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
. "$SCRIPT_DIR/storage.sh"

: "${STRONGBOX_NODE_ID:=node1}"
: "${STRONGBOX_PEERS:=}" # Comma separated list of peer URLs
: "${STRONGBOX_LEADER_ID:=node1}"
: "${STRONGBOX_CLUSTER_KEY:=}" # Shared by all nodes; required when there are peers
: "${STRONGBOX_HEARTBEAT_INTERVAL:=3}"
: "${STRONGBOX_ELECTION_TIMEOUT:=10}" # Seconds; up to 5 more are added at random

# --- State. Each value is one small file, replaced atomically. ---

cluster_get() { cat "$STRONGBOX_DATA_DIR/cluster/$1"; }
cluster_set() { printf '%s\n' "$2" | storage_put cluster "$1"; }

cluster_term() { cluster_get term; }
cluster_role() { cluster_get role; }
cluster_leader() { cluster_get leader; }
cluster_version() { cat "$STRONGBOX_DATA_DIR/state/version"; }

# Is version $1 newer than version $2?
version_newer() {
  local t1 i1 t2 i2
  read -r t1 i1 <<<"$1"
  read -r t2 i2 <<<"$2"
  ((t1 > t2 || (t1 == t2 && i1 > i2)))
}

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
  _leader_seen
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

# Two timers. last_heartbeat decides when to stand for election, and also restarts
# after a vote or a lost election. last_leader changes only on real contact with a
# leader. Refusing votes based on the first one would let two nodes that keep
# losing elections refuse each other in turn.
cluster_heartbeat_age() { echo "$(($(date +%s) - $(cluster_get last_heartbeat)))"; }
cluster_leader_age() { echo "$(($(date +%s) - $(cluster_get last_leader)))"; }
_leader_seen() {
  cluster_set last_heartbeat "$(date +%s)"
  cluster_set last_leader "$(date +%s)"
}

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
  _leader_seen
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
  local term="$1" votes="$2" new index
  [[ "$(cluster_role)" == candidate && "$(cluster_term)" == "$term" ]] || return 0
  cluster_set last_heartbeat "$(date +%s)"
  if ((votes >= $(cluster_majority))); then
    # A new version marks the start of this term, and outranks any change an
    # earlier leader made without reaching a majority.
    new="$(storage_copy_state)" || return 1
    read -r _ index <"$new/version"
    echo "$term $((index + 1))" >"$new/version"
    storage_use_state "$new" || return 1
    cluster_set role leader
    cluster_set leader "$STRONGBOX_NODE_ID"
    _leader_seen
    echo "Became leader for term $term" >&2
  else
    cluster_set role follower
    echo "Election for term $term failed with $votes vote(s)" >&2
  fi
}

_answer_vote_request() {
  local term="$1" candidate="$2" version="$3" mine voted_for
  mine="$(cluster_version)"
  # Shorter than the election timeout, so the first node to stand is not refused
  # just because this node heard the last heartbeat a moment later.
  if (($(cluster_leader_age) < STRONGBOX_ELECTION_TIMEOUT - STRONGBOX_HEARTBEAT_INTERVAL)); then
    printf '{"term":%s,"vote_granted":false}' "$(cluster_term)"
    return 0
  fi
  _adopt_term "$term"
  voted_for="$(cluster_get voted_for)"
  if [[ "$mine" != "0 0" && "$term" == "$(cluster_term)" ]] && ! version_newer "$mine" "$version" &&
    [[ "$voted_for" == none || "$voted_for" == "$candidate" ]]; then
    cluster_set voted_for "$candidate"
    cluster_set last_heartbeat "$(date +%s)" # Give the candidate time to win
    printf '{"term":%s,"vote_granted":true}' "$term"
  else
    printf '{"term":%s,"vote_granted":false}' "$(cluster_term)"
  fi
}

_answer_heartbeat() {
  local term="$1" leader="$2" version="$3" mine behind=false
  mine="$(cluster_version)"
  if ((term >= $(cluster_term))); then
    _adopt_term "$term"
  fi
  # A leader with older data than ours has restarted empty. Do not follow it.
  if ((term < $(cluster_term))) || version_newer "$mine" "$version"; then
    printf '{"term":%s,"success":false}' "$(cluster_term)"
    return 0
  fi
  cluster_set role follower
  cluster_set leader "$leader"
  cluster_set voted_for "$leader"
  _leader_seen
  [[ "$mine" == "$version" ]] || behind=true
  printf '{"term":%s,"success":true,"behind":%s}' "$term" "$behind"
}

# Stores a copy sent by the leader.
_install_replica() {
  local term="$1" leader="$2" dir="$3" version reply
  version="$(cat "$dir/version")"
  reply="$(_answer_heartbeat "$term" "$leader" "$version")"
  if [[ "$reply" != *'"success":true'* ]]; then
    rm -rf "$dir"
    printf '{"term":%s,"stored":false}' "$(cluster_term)"
    return 0
  fi
  if version_newer "$version" "$(cluster_version)"; then
    storage_use_state "$dir" || return 1
  else
    rm -rf "$dir" # Already have it
  fi
  printf '{"term":%s,"stored":true}' "$term"
}

# Makes a prepared change this leader's own state, unless it has lost its term.
_install_own() {
  local term="$1" dir="$2"
  [[ "$(cluster_role)" == leader && "$(cluster_term)" == "$term" ]] || return 1
  storage_use_state "$dir"
}

# --- Peer calls ---

cluster_sign() {
  local path="$1" time="$2" body="$3"
  printf '%s\n%s\n%s' "$path" "$time" "$body" | openssl dgst -sha256 -hmac "$STRONGBOX_CLUSTER_KEY" -r | cut -d' ' -f1
}

# Checks an "Authorization: Cluster <time>:<signature>" header from a peer.
cluster_authentic() {
  local path="$1" body="$2" auth="$3" time sign age
  [[ -n "$STRONGBOX_CLUSTER_KEY" && "$auth" =~ ^Cluster\ ([0-9]{1,12}):([0-9a-f]{64})$ ]] || return 1
  time="${BASH_REMATCH[1]}" sign="${BASH_REMATCH[2]}"
  age="$(($(date +%s) - time))"
  ((age >= -30 && age <= 30)) || return 1
  [[ "$sign" == "$(cluster_sign "$path" "$time" "$body")" ]]
}

# Posts to every peer at once and prints one response per line.
cluster_ask_peers() {
  local path="$1" body="$2" peer time sign
  [[ -n "$STRONGBOX_PEERS" ]] || return 0
  time="$(date +%s)"
  sign="$(cluster_sign "$path" "$time" "$body")"
  for peer in ${STRONGBOX_PEERS//,/ }; do
    {
      reply="$(printf '%s' "$body" | curl -s -m 3 -X POST "$peer$path" -H "Authorization: Cluster $time:$sign" -H 'Expect:' --data-binary @- || true)"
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
# Sets PEER_BEHIND if any follower needs a fresh copy.
cluster_confirm_quorum() {
  local term log_term log_index replies acks
  PEER_BEHIND=0
  read -r log_term log_index <<<"$(cluster_version)"
  term="$(cluster_term)"
  [[ "$(cluster_role)" == leader ]] || return 1
  replies="$(cluster_ask_peers /v1/internal/heartbeat "{\"term\":$term,\"leader_id\":\"$STRONGBOX_NODE_ID\",\"log_term\":$log_term,\"log_index\":$log_index}")"
  acks="$((1 + $(cluster_count_yes success "$replies")))"
  ((acks >= $(cluster_majority))) || return 1
  [[ "$replies" == *'"behind":true'* ]] && PEER_BEHIND=1
  cluster_locked _quorum_reached "$term"
}

# Sends a state directory to every peer and prints how many stored it.
cluster_push_state() {
  local term="$1" dir="$2" body
  body="$term $STRONGBOX_NODE_ID"$'\n'"$(tar -C "$dir" -cf - . | gzip | base64 -w0)"
  cluster_count_yes stored "$(cluster_ask_peers /v1/internal/replicate "$body")"
}

# Runs a function that changes shared data, then copies the result to the other
# nodes. The function works on a private copy, so a failed change leaves nothing
# behind. Prints the function's output only once a majority have stored it.
# If that last step fails the outcome is unknown, as in any replicated system.
cluster_change() {
  cluster_require_leader || return 1
  (
    flock -w 5 8 || { printf '{"error":"busy"}'; exit 1; }
    term="$(cluster_term)"
    new="$(storage_copy_state)" || { printf '{"error":"storage failed"}'; exit 1; }
    output="$(STATE_DIR="$new"; "$@")" || { rm -rf "$new"; printf '%s' "$output"; exit 1; }
    read -r _ index <"$new/version"
    echo "$term $((index + 1))" >"$new/version"
    if ! cluster_locked _install_own "$term" "$new"; then
      rm -rf "$new"
      printf '{"error":"not leader","leader":"%s"}' "$(cluster_leader)"
      exit 1
    fi
    stored="$(cluster_push_state "$term" "$new")"
    if ((stored + 1 < $(cluster_majority))); then
      printf '{"error":"no quorum"}'
      exit 1
    fi
    printf '%s' "$output"
  ) 8>"$STRONGBOX_DATA_DIR/change.lock"
}

# Followers may answer reads only while they are in touch with a leader, which
# limits how long a revoked token or old secret can still be seen.
cluster_require_fresh() {
  [[ "$(cluster_role)" == leader ]] && return 0
  if [[ "$(cluster_leader)" == none ]] || (($(cluster_leader_age) >= STRONGBOX_ELECTION_TIMEOUT)); then
    printf '{"error":"no leader"}'
    return 1
  fi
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

# --- Request handlers. The router checks the signature first. ---

consensus_handle_request_vote() {
  local term candidate log_term log_index
  term="$(json_field "$1" term)"
  candidate="$(json_field "$1" candidate_id)"
  log_term="$(json_field "$1" log_term)"
  log_index="$(json_field "$1" log_index)"
  [[ "$term$log_term$log_index" =~ ^[0-9]+$ && -n "$log_term" && -n "$log_index" && -n "$candidate" ]] || { printf '{"error":"bad request"}'; return 1; }
  cluster_locked _answer_vote_request "$term" "$candidate" "$log_term $log_index"
}

consensus_handle_heartbeat() {
  local term leader log_term log_index
  term="$(json_field "$1" term)"
  leader="$(json_field "$1" leader_id)"
  log_term="$(json_field "$1" log_term)"
  log_index="$(json_field "$1" log_index)"
  [[ "$term$log_term$log_index" =~ ^[0-9]+$ && -n "$log_term" && -n "$log_index" && -n "$leader" ]] || { printf '{"error":"bad request"}'; return 1; }
  cluster_locked _answer_heartbeat "$term" "$leader" "$log_term $log_index"
}

# Body: "<term> <leader>" on the first line, then the state as base64.
consensus_handle_replicate() {
  local term leader dir
  read -r term leader <<<"${1%%$'\n'*}"
  dir="$(storage_new_state)"
  if ! printf '%s' "${1#*$'\n'}" | base64 -d | tar -xzf - --no-same-owner -C "$dir" || [[ ! "$(cat "$dir/version")" =~ ^[0-9]+\ [0-9]+$ ]]; then
    rm -rf "$dir"
    printf '{"error":"bad request"}'
    return 1
  fi
  cluster_locked _install_replica "$term" "$leader" "$dir"
}

# --- Background loop ---

consensus_elect() {
  local term log_term log_index replies votes
  term="$(cluster_locked _start_election)"
  read -r log_term log_index <<<"$(cluster_version)"
  replies="$(cluster_ask_peers /v1/internal/vote "{\"term\":$term,\"candidate_id\":\"$STRONGBOX_NODE_ID\",\"log_term\":$log_term,\"log_index\":$log_index}")"
  votes="$((1 + $(cluster_count_yes vote_granted "$replies")))"
  cluster_locked _finish_election "$term" "$votes"
}

consensus_run() {
  local timeout
  cluster_bootstrap
  timeout="$((STRONGBOX_ELECTION_TIMEOUT + RANDOM % 6))"
  while true; do
    if [[ "$(cluster_role)" == leader ]]; then
      timeout="$((STRONGBOX_ELECTION_TIMEOUT + RANDOM % 6))"
      if cluster_confirm_quorum; then
        if ((PEER_BEHIND)); then
          cluster_push_state "$(cluster_term)" "$(readlink "$STRONGBOX_DATA_DIR/state")" >/dev/null
        fi
      elif (($(cluster_leader_age) >= STRONGBOX_ELECTION_TIMEOUT)); then
        echo "Lost contact with the majority, stepping down" >&2
        cluster_locked _step_down
      fi
      sleep "$STRONGBOX_HEARTBEAT_INTERVAL"
    else
      if (($(cluster_leader_age) < 2)); then
        timeout="$((STRONGBOX_ELECTION_TIMEOUT + RANDOM % 6))" # A leader is back
      fi
      if (($(cluster_heartbeat_age) >= timeout)) && [[ "$(cluster_version)" != "0 0" ]]; then
        consensus_elect
        # After a tie, try again sooner, but leave time for a winner to announce itself.
        timeout="$((5 + RANDOM % 6))"
      else
        sleep "$((RANDOM % 2)).$((RANDOM % 9 + 1))" # Uneven steps keep nodes from standing together
      fi
    fi
  done
}
