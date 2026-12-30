#!/usr/bin/env bash
# Files on this node. Two kinds:
#   - Local buckets (leases, audit, cluster, dynamic, seal) stay on this node.
#   - Shared buckets (secrets, tokens, policies, users, vault) are copied to every
#     node. They live together in one versioned directory behind the `state`
#     symlink, so a new copy replaces the old one in a single step.
set -euo pipefail

: "${STRONGBOX_NODE_ID:=node1}"
: "${STRONGBOX_DATA_DIR:=/dev/shm/strongbox-${STRONGBOX_NODE_ID}}"

storage_init() {
  mkdir -p "$STRONGBOX_DATA_DIR"/{leases,audit,cluster,dynamic,seal,versions}
  [[ -L "$STRONGBOX_DATA_DIR/state" ]] && return 0
  (
    flock 7
    [[ -L "$STRONGBOX_DATA_DIR/state" ]] && exit 0
    first="$(storage_new_state)"
    mkdir -p "$first"/{secrets,tokens,policies,users,vault}
    echo "0 0" >"$first/version"
    storage_use_state "$first"
  ) 7>"$STRONGBOX_DATA_DIR/storage.lock"
}

storage_new_state() { mktemp -d "$STRONGBOX_DATA_DIR/versions/XXXXXX"; }

storage_copy_state() {
  local copy
  copy="$(storage_new_state)" && cp -a "$STRONGBOX_DATA_DIR/state/." "$copy" && echo "$copy"
}

# Points `state` at a prepared directory, then removes old ones. A few are kept
# so that reads already in progress can finish.
storage_use_state() {
  local dir="$1" link="$STRONGBOX_DATA_DIR/.state.$BASHPID" old
  touch "$dir"
  ln -s "$dir" "$link" && mv -T "$link" "$STRONGBOX_DATA_DIR/state" || return 1
  for old in $(ls -1dt "$STRONGBOX_DATA_DIR"/versions/* | tail -n +8); do
    [[ "$old" == "$dir" ]] || rm -rf "$old"
  done
}

# STATE_DIR is set while a change is being prepared (see cluster_change).
storage_dir() {
  case "$1" in
    secrets | tokens | policies | users | vault) printf '%s/%s' "${STATE_DIR:-$STRONGBOX_DATA_DIR/state}" "$1" ;;
    *) printf '%s/%s' "$STRONGBOX_DATA_DIR" "$1" ;;
  esac
}

storage_path() {
  local bucket="$1" key="${2:-}"
  key="${key#/}"
  key="${key//\//__}"
  printf '%s/%s' "$(storage_dir "$bucket")" "$key"
}

storage_put() {
  local bucket="$1" key="$2" tmp
  storage_init
  tmp="$(mktemp "${STRONGBOX_DATA_DIR}/.${bucket}.XXXXXX")"
  cat >"$tmp"
  mv "$tmp" "$(storage_path "$bucket" "$key")"
}

storage_get() {
  local bucket="$1" key="$2" p
  p="$(storage_path "$bucket" "$key")"
  [[ -f "$p" ]] || return 1
  cat "$p"
}

storage_exists() {
  [[ -f "$(storage_path "$1" "$2")" ]]
}

storage_delete() {
  rm -f "$(storage_path "$1" "$2")"
}

storage_list() {
  local bucket="$1"
  storage_init
  find "$(storage_dir "$bucket")/" -maxdepth 1 -type f -printf '%f\n' 2>/dev/null | sort
}
