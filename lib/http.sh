#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
. "$SCRIPT_DIR/storage.sh"
. "$SCRIPT_DIR/crypto.sh"
. "$SCRIPT_DIR/auth.sh"
. "$SCRIPT_DIR/lease.sh"
. "$SCRIPT_DIR/dynamic.sh"
. "$SCRIPT_DIR/consensus.sh"
. "$SCRIPT_DIR/audit.sh"

: "${STRONGBOX_THRESHOLD:=2}"
: "${STRONGBOX_SHARES:=3}"

json_field() {
  local json="$1" key="$2"
  local val
  val="$(printf '%s' "$json" | sed -n "s/.*\"${key}\"[[:space:]]*:[[:space:]]*\"\\([^\"]*\\)\".*/\\1/p")"
  if [[ -z "$val" ]]; then
    val="$(printf '%s' "$json" | sed -n "s/.*\"${key}\"[[:space:]]*:[[:space:]]*\\([^,}]*\\).*/\\1/p" | tr -d '[:space:]')"
  fi
  printf '%s' "$val"
}

json_data_object() {
  printf '%s' "$1" | sed -n 's/.*"data"[[:space:]]*:[[:space:]]*//p' | sed 's/}}$/}/'
}

# The key that encrypts secrets (the KEK) is stored only in wrapped form, locked
# with the master key that the Shamir shares rebuild. While a node is unsealed,
# the open KEK is held in its in-memory data directory. Sealing deletes it.
kek_file() { printf '%s/seal/kek' "$STRONGBOX_DATA_DIR"; }
shares_file() { printf '%s/seal/submitted_shares' "$STRONGBOX_DATA_DIR"; }

is_sealed() { [[ ! -s "$(kek_file)" ]]; }
is_initialized() { storage_exists vault wrapped_kek; }
current_kek() { cat "$(kek_file)"; }

require_unsealed() {
  if is_sealed; then
    printf '{"error":"sealed"}'
    return 1
  fi
}

# Runs inside cluster_change, so every node receives the wrapped key.
_init_vault() {
  local master_hex kek wrapped shares root_token
  is_initialized && { printf '{"error":"already initialized"}'; return 1; }
  master_hex="$(openssl rand -hex 32)" || return 1
  kek="$(random_b64 32)" || return 1
  wrapped="$(wrap_key "$master_hex" "$kek")" || return 1
  shares="$("$SCRIPT_DIR/shamir.py" split "$master_hex" "$STRONGBOX_THRESHOLD" "$STRONGBOX_SHARES")" || return 1
  printf '%s\n' "$wrapped" | storage_put vault wrapped_kek
  policy_put root '*|read,write,delete'
  root_token="$(token_create root 315360000)" || return 1
  printf '{"shares":["%s"],"root_token":"%s"}' "${shares//$'\n'/\",\"}" "$root_token"
}

sys_init() {
  local result
  is_initialized && { printf '{"error":"already initialized"}'; return 1; }
  result="$(cluster_change _init_vault)" || { printf '%s' "$result"; return 1; }
  audit_append root init /v1/sys/init 201
  printf '%s' "$result"
}

sys_unseal() {
  local share progress master_hex kek
  is_initialized || { printf '{"error":"not initialized"}'; return 1; }
  if ! is_sealed; then
    printf '{"sealed":false}'
    return 0
  fi
  share="$(json_field "$1" share | tr -d '[:space:]')"
  [[ "$share" =~ ^[0-9]+-[0-9]+(,[0-9]+){31}$ ]] || { printf '{"error":"invalid share"}'; return 1; }
  grep -qxF "$share" "$(shares_file)" 2>/dev/null || printf '%s\n' "$share" >>"$(shares_file)"
  progress="$(wc -l <"$(shares_file)" | tr -d ' ')"
  if ((progress < STRONGBOX_THRESHOLD)); then
    audit_append anonymous unseal /v1/sys/unseal 202
    printf '{"sealed":true,"progress":"%s/%s"}' "$progress" "$STRONGBOX_THRESHOLD"
    return 0
  fi
  # Wrong shares rebuild a wrong master key, which cannot open the wrapped KEK.
  if ! master_hex="$("$SCRIPT_DIR/shamir.py" recover $(head -n "$STRONGBOX_THRESHOLD" "$(shares_file)") 2>/dev/null)" ||
    ! kek="$(unwrap_key "$master_hex" "$(storage_get vault wrapped_kek)" 2>/dev/null)"; then
    : >"$(shares_file)"
    audit_append anonymous unseal /v1/sys/unseal 403
    printf '{"error":"shares do not match"}'
    return 1
  fi
  : >"$(shares_file)"
  master_hex="$(printf '%064d' 0)"
  _store_kek "$kek"
  audit_append anonymous unseal /v1/sys/unseal 200
  # Peers get the KEK encrypted with the cluster key.
  if [[ -n "$STRONGBOX_PEERS" ]]; then
    cluster_ask_peers /v1/internal/unseal "{\"kek\":\"$(wrap_key "$STRONGBOX_CLUSTER_KEY" "$kek")\"}" >/dev/null
  fi
  printf '{"sealed":false,"progress":"%s/%s"}' "$STRONGBOX_THRESHOLD" "$STRONGBOX_THRESHOLD"
}

_store_kek() { (umask 077; printf '%s' "$1" >"$(kek_file).new") && mv "$(kek_file).new" "$(kek_file)"; }

sys_unseal_internal() {
  local kek
  kek="$(unwrap_key "$STRONGBOX_CLUSTER_KEY" "$(json_field "$1" kek)" 2>/dev/null)" || { printf '{"error":"bad request"}'; return 1; }
  _store_kek "$kek"
  printf '{"sealed":false}'
}

sys_seal() {
  local token="$1"
  auth_check "$token" /v1/sys/seal write || { printf '{"error":"forbidden"}'; return 1; }
  rm -f "$(kek_file)"
  : >"$(shares_file)"
  audit_append "$(token_hash "$token")" seal /v1/sys/seal 204
}

secret_latest_version() {
  local path="$1" p
  p="$(storage_path secrets "$path")"
  [[ -f "$p" ]] || { echo 0; return; }
  awk -F'|' 'END{print $1}' "$p"
}

_secret_append() {
  local path="$1" data="$2" kek="$3" version blob
  version="$(($(secret_latest_version "$path") + 1))"
  blob="$(encrypt_value "$data" "$kek")" || return 1
  printf '%s|%s\n' "$version" "$blob" >>"$(storage_path secrets "$path")"
  printf '{"version":%s}' "$version"
}

secret_write() {
  local token="$1" path="$2" body="$3" data result
  require_unsealed || return 1
  auth_check "$token" "secret/${path}" write || { printf '{"error":"forbidden"}'; return 1; }
  data="$(json_data_object "$body")"
  [[ -n "$data" ]] || data="$body"
  result="$(cluster_change _secret_append "$path" "$data" "$(current_kek)")" || { printf '%s' "$result"; return 1; }
  audit_append "$(token_hash "$token")" write "secret/${path}" 201
  printf '%s' "$result"
}

secret_delete() {
  local token="$1" path="$2"
  require_unsealed || return 1
  auth_check "$token" "secret/${path}" delete || { printf '{"error":"forbidden"}'; return 1; }
  cluster_change storage_delete secrets "$path" || return 1
  audit_append "$(token_hash "$token")" delete "secret/${path}" 204
}

login() {
  local username="$1" password="$2" policies token
  policies="$(user_verify "$username" "$password")" || { printf '{"error":"unauthorized"}'; return 1; }
  token="$(cluster_change token_create "$policies" 3600)" || { printf '%s' "$token"; return 1; }
  printf '{"token":"%s","policies":"%s"}' "$token" "$policies"
}

internal_request() {
  local path="$1" body="$2" auth="$3"
  cluster_authentic "$path" "$body" "$auth" || { printf '{"error":"forbidden"}'; return 1; }
  case "$path" in
    /v1/internal/vote) consensus_handle_request_vote "$body" ;;
    /v1/internal/heartbeat) consensus_handle_heartbeat "$body" ;;
    /v1/internal/replicate) consensus_handle_replicate "$body" ;;
    /v1/internal/unseal) sys_unseal_internal "$body" ;;
    *) printf '{"error":"not found"}'; return 1 ;;
  esac
}

secret_read() {
  local token="$1" path="$2" version="${3:-}" rec blob lease_id
  require_unsealed || return 1
  cluster_require_fresh || return 1
  auth_check "$token" "secret/${path}" read || { printf '{"error":"forbidden"}'; return 1; }
  if [[ -n "$version" ]]; then
    rec="$(awk -F'|' -v v="$version" '$1==v {print; exit}' "$(storage_path secrets "$path")")"
  else
    rec="$(tail -n 1 "$(storage_path secrets "$path")")"
  fi
  [[ -n "$rec" ]] || { printf '{"error":"not found"}'; return 1; }
  version="${rec%%|*}"
  blob="${rec#*|}"
  lease_id="$(lease_create "secret/${path}")"
  audit_append "$(token_hash "$token")" read "secret/${path}" 200
  printf '{"data":%s,"version":%s,"lease":%s}' "$(decrypt_value "$blob" "$(current_kek)")" "$version" "$(lease_json "$lease_id")"
}

route_request() {
  local method="$1" raw_path="$2" body="${3:-}" auth="${4:-}" token path query version role name lease_id
  storage_init
  cluster_bootstrap
  token="${auth#Bearer }"
  path="${raw_path%%\?*}"
  query=""
  [[ "$raw_path" == *\?* ]] && query="${raw_path#*\?}"
  case "${method} ${path}" in
    "POST /v1/sys/init") sys_init ;;
    "POST /v1/sys/unseal") sys_unseal "$body" ;;
    "POST /v1/sys/seal") sys_seal "$token" ;;
    "GET /v1/sys/health") printf '{"sealed":%s,"leader":"%s","term":%s,"index":%s,"node_id":"%s"}' "$(is_sealed && echo true || echo false)" "$(cluster_leader)" "$(cluster_term)" "$(cluster_version | cut -d' ' -f2)" "$STRONGBOX_NODE_ID" ;;
    POST\ /v1/internal/*) internal_request "$path" "$body" "$auth" ;;
    PUT\ /v1/secrets/*) secret_write "$token" "${path#/v1/secrets/}" "$body" ;;
    GET\ /v1/secrets/*) version="$(printf '%s' "$query" | sed -n 's/^version=\([0-9][0-9]*\)$/\1/p')"; secret_read "$token" "${path#/v1/secrets/}" "$version" ;;
    DELETE\ /v1/secrets/*) secret_delete "$token" "${path#/v1/secrets/}" ;;
    GET\ /v1/dynamic-postgres/*) require_unsealed && auth_check "$token" "dynamic-postgres/${path#/v1/dynamic-postgres/}" read && dynamic_pg_read "${path#/v1/dynamic-postgres/}" ;;
    "POST /v1/auth/revoke") auth_check "$token" /v1/auth/revoke write || { printf '{"error":"forbidden"}'; return 1; }; cluster_change token_revoke "$(json_field "$body" token)" || return 1; audit_append "$(token_hash "$token")" revoke /v1/auth/revoke 204 ;;
    "POST /v1/auth/login") login "$(json_field "$body" username)" "$(json_field "$body" password)" ;;
    "GET /v1/auth/self") auth_check "$token" /v1/auth/self read || { printf '{"error":"unauthorized"}'; return 1; }; printf '{"token_id":"%s","policies":"%s","ttl":3600}' "$(token_hash "$token")" "$(token_policies "$token")" ;;
    PUT\ /v1/policies/*) name="${path#/v1/policies/}"; auth_check "$token" "policy/${name}" write || { printf '{"error":"forbidden"}'; return 1; }; cluster_change policy_put "$name" "$(json_field "$body" rules)" || return 1; printf '{"created":true}' ;;
    GET\ /v1/policies/*) name="${path#/v1/policies/}"; auth_check "$token" "policy/${name}" read || { printf '{"error":"forbidden"}'; return 1; }; printf '{"rules":"%s"}' "$(policy_get "$name")" ;;
    POST\ /v1/leases/*/renew) lease_id="${path#/v1/leases/}"; lease_id="${lease_id%/renew}"; auth_check "$token" "lease/${lease_id}" write || { printf '{"error":"forbidden"}'; return 1; }; lease_renew "$lease_id" ;;
    POST\ /v1/leases/*/revoke) lease_id="${path#/v1/leases/}"; lease_id="${lease_id%/revoke}"; auth_check "$token" "lease/${lease_id}" write || { printf '{"error":"forbidden"}'; return 1; }; lease_revoke "$lease_id" ;;
    "GET /v1/audit") auth_check "$token" /v1/audit read || { printf '{"error":"forbidden"}'; return 1; }; audit_query_json "$(printf '%s' "$query" | sed -n 's/^token=\(.*\)$/\1/p')" ;;
    *) printf '{"error":"not found","path":"%s"}' "$raw_path"; return 1 ;;
  esac
}
