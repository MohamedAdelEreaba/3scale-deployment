# shellcheck shell=bash
# Shared helpers for the lab scripts. Sourced, not executed.
# shellcheck disable=SC2034  # variables used by the sourcing scripts

LAB_ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
# shellcheck source=versions.env
. "$LAB_ROOT/versions.env"
# shellcheck source=config.env
. "$LAB_ROOT/config.env"

NS_OPERATOR=3scale-operator
NS_3SCALE=threescale
KIND_NODE=$CLUSTER_NAME-control-plane
export KUBECONFIG=$LAB_STATE_DIR/kubeconfig
export PATH="$LAB_BIN_DIR:$PATH"
LAB_LABEL=app.kubernetes.io/part-of=3scale-kind-lab

# --- output ---------------------------------------------------------------------------------------
if [ -t 1 ] && [ -z "${NO_COLOR:-}" ]; then
  C_B=$'\033[1m' C_G=$'\033[32m' C_Y=$'\033[33m' C_R=$'\033[31m' C_0=$'\033[0m'
else
  C_B='' C_G='' C_Y='' C_R='' C_0=''
fi
step() { printf '\n%s[%s] == %s%s\n' "$C_B" "$(date +%T)" "$*" "$C_0"; }
info() { printf '   %s\n' "$*"; }
ok()   { printf '   %sok%s    %s\n' "$C_G" "$C_0" "$*"; }
warn() { printf '   %swarn%s  %s\n' "$C_Y" "$C_0" "$*" >&2; }
die()  { printf '\n%sERROR%s %s\n' "$C_R" "$C_0" "$*" >&2; [ -n "${LOG_FILE:-}" ] && printf 'Log: %s\n' "$LOG_FILE" >&2; exit 1; }

# start_log NAME: create the state directory and copy all output to $LAB_STATE_DIR/logs/NAME-<time>.log
start_log() {
  ensure_state_dir
  mkdir -p "$LAB_STATE_DIR/logs"
  LOG_FILE=$LAB_STATE_DIR/logs/$1-$(date +%Y%m%d-%H%M%S).log
  : > "$LOG_FILE"; chmod 600 "$LOG_FILE"
  exec > >(tee -a "$LOG_FILE") 2>&1
  trap 'on_err $? "$LINENO" "$BASH_COMMAND"' ERR
  START_SECONDS=$SECONDS
  printf '%s %s (cluster %s, state %s)\n' "$(date '+%F %T')" "$1" "$CLUSTER_NAME" "$LAB_STATE_DIR"
}
on_err() {
  trap - ERR
  printf '\n%sERROR%s exit %s at line %s: %s\nLog: %s\n' "$C_R" "$C_0" "$1" "$2" "$3" "${LOG_FILE:-}" >&2
  exit "$1"
}
elapsed() { local s=$((SECONDS - ${START_SECONDS:-0})); printf '%dm%02ds' $((s / 60)) $((s % 60)); }

# quiet DESCRIPTION CMD...: run CMD with its output going to the log only; on failure show the tail
quiet() {
  local desc=$1; shift
  local out; out=$(mktemp "$LAB_STATE_DIR/tmp.XXXXXX")
  if "$@" >"$out" 2>&1; then
    [ -n "${LOG_FILE:-}" ] && cat "$out" >>"$LOG_FILE"
    rm -f "$out"
  else
    local rc=$?
    [ -n "${LOG_FILE:-}" ] && cat "$out" >>"$LOG_FILE"
    tail -n 25 "$out" >&2; rm -f "$out"
    die "$desc failed (exit $rc)"
  fi
}

ensure_state_dir() {
  mkdir -p "$LAB_STATE_DIR"
  chmod 700 "$LAB_STATE_DIR"
}

# --- platform -------------------------------------------------------------------------------------
lab_os() { case "$(uname -s)" in Linux) echo linux ;; Darwin) echo darwin ;; *) echo unsupported ;; esac; }
lab_arch() { case "$(uname -m)" in x86_64|amd64) echo amd64 ;; aarch64|arm64) echo arm64 ;; *) echo unsupported ;; esac; }
is_wsl() { grep -qi microsoft /proc/version 2>/dev/null; }
sha256_file() {
  if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | awk '{print $1}'
  else shasum -a 256 "$1" | awk '{print $1}'; fi
}
sha256_str() { printf '%s' "$1" | { if command -v sha256sum >/dev/null 2>&1; then sha256sum; else shasum -a 256; fi; } | awk '{print $1}'; }
b64d() { base64 -d 2>/dev/null || base64 -D; }
port_in_use() { (exec 3<>"/dev/tcp/127.0.0.1/$1") 2>/dev/null; }
rand_hex() { openssl rand -hex "${1:-16}"; }

need_cmds() {
  local missing=() c
  for c in "$@"; do command -v "$c" >/dev/null 2>&1 || missing+=("$c"); done
  [ ${#missing[@]} -eq 0 ] || die "missing host commands: ${missing[*]} (install them with your package manager)"
}

# --- secrets in the state directory ---------------------------------------------------------------
SECRETS_FILE=$LAB_STATE_DIR/secrets.env
# ensure_secret NAME [BYTES]: generate a random hex value for NAME once (kept in secrets.env, mode 600)
ensure_secret() {
  ensure_state_dir
  [ -f "$SECRETS_FILE" ] || (umask 077; : > "$SECRETS_FILE")
  chmod 600 "$SECRETS_FILE"
  grep -q "^$1=" "$SECRETS_FILE" || (umask 077; printf '%s=%s\n' "$1" "$(rand_hex "${2:-16}")" >> "$SECRETS_FILE")
}
load_secrets() {
  [ -f "$SECRETS_FILE" ] || die "no $SECRETS_FILE: run ./01-dependencies.sh first"
  set -a
  # shellcheck disable=SC1090
  . "$SECRETS_FILE"
  set +a
}

# --- kubernetes -----------------------------------------------------------------------------------
cluster_exists() { kind get clusters 2>/dev/null | grep -qx "$CLUSTER_NAME"; }
cluster_reachable() { kubectl get --raw /readyz >/dev/null 2>&1; }

# render FILE: print FILE with every __NAME__ replaced by the value of variable NAME (must be set)
render() {
  local f=$1 content tok name val
  content=$(<"$f")
  while read -r tok; do
    [ -n "$tok" ] || continue
    name=${tok#__}; name=${name%__}
    [ -n "${!name+x}" ] || die "render $f: variable $name is not set"
    val=${!name}
    content=${content//"$tok"/"$val"}
  done < <({ grep -o '__[A-Z][A-Z0-9_]*[A-Z0-9]__' "$f" || true; } | sort -u)
  printf '%s\n' "$content"
}
# apply FILE...: render and kubectl apply (server-side), output to the log only
apply() {
  local f
  for f in "$@"; do
    render "$f" | quiet "apply ${f#"$LAB_ROOT"/}" kubectl apply --server-side --force-conflicts --field-manager=3scale-kind-lab -f -
  done
}
# secret_from NAMESPACE NAME KEY=VALUE...: create or update a generic Secret without putting the
# values on a command line
secret_from() {
  local ns=$1 name=$2 f; shift 2
  f=$(umask 077; mktemp "$LAB_STATE_DIR/tmp.XXXXXX")
  printf '%s\n' "$@" > "$f"
  kubectl -n "$ns" create secret generic "$name" --from-env-file="$f" --dry-run=client -o json \
    | jq --arg l "${LAB_LABEL%%=*}" --arg v "${LAB_LABEL#*=}" '.metadata.labels[$l] = $v' \
    | quiet "secret $ns/$name" kubectl apply -f -
  rm -f "$f"
}
rollout() { # NAMESPACE KIND/NAME...
  local ns=$1 r; shift
  for r in "$@"; do
    quiet "rollout of $ns/$r" kubectl -n "$ns" rollout status "$r" --timeout="${TIMEOUT_ROLLOUT}s"
  done
  ok "$ns: $* ready"
}
cond() { # NAMESPACE KIND/NAME TYPE -> status of the condition
  kubectl -n "$1" get "$2" -o jsonpath="{.status.conditions[?(@.type==\"$3\")].status}" 2>/dev/null
}
# wait_cond NAMESPACE KIND/NAME TYPE TIMEOUT
wait_cond() {
  local end=$((SECONDS + $4))
  until [ "$(cond "$1" "$2" "$3")" = True ]; do
    [ $SECONDS -ge $end ] && return 1
    sleep 5
  done
}
# --- platform components --------------------------------------------------------------------------
GITEA_URL=http://127.0.0.1:$GITEA_HTTP_PORT
GITEA_IN_CLUSTER=http://$GITEA_CONTAINER:3000
GITEA_TOKEN_FILE=$LAB_STATE_DIR/gitea-token
# vault_cli ARGS...: the vault CLI in the vault-0 pod; the root token goes through stdin, never argv
vault_cli() {
  # shellcheck disable=SC2016
  printf '%s\n' "$VAULT_ROOT_TOKEN" | kubectl -n vault exec -i vault-0 -- sh -c 'read -r VAULT_TOKEN; export VAULT_TOKEN; exec vault "$@"' vault "$@"
}
gitea_cli() { docker exec -u git "$GITEA_CONTAINER" gitea "$@"; }
# gitea_api METHOD PATH [JSON]: Gitea API with the lab token (passed through curl's stdin config)
gitea_api() {
  printf 'header = "Authorization: token %s"\n' "$(cat "$GITEA_TOKEN_FILE" 2>/dev/null)" \
    | curl -fsS -K - -X "$1" -H 'Content-Type: application/json' ${3:+--data "$3"} "$GITEA_URL/api/v1$2"
}
# admin_api METHOD PATH [CURL ARGS]: 3scale Admin API of the default tenant, called from the
# lab-toolbox pod with the token mounted there (it never leaves the cluster)
admin_api() {
  # shellcheck disable=SC2016
  kubectl -n "$NS_3SCALE" exec deploy/lab-toolbox -- sh -c '
    d=$1 m=$2 p=$3; shift 3; case $p in *\?*) s="&" ;; *) s="?" ;; esac
    curl -s -X "$m" "http://3scale-admin.$d$p${s}access_token=$(cat /seed/ADMIN_ACCESS_TOKEN)" "$@"' sh "$WILDCARD_DOMAIN" "$@"
}

# retry TIMEOUT INTERVAL CMD...: run CMD until it succeeds
retry() {
  local end=$((SECONDS + $1)) iv=$2; shift 2
  until "$@" >/dev/null 2>&1; do
    [ $SECONDS -ge $end ] && return 1
    sleep "$iv"
  done
}
