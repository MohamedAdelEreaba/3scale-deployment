#!/usr/bin/env bash
# Access to the lab from the laptop: port-forwards, URLs, credentials.
#
#   ./access.sh start    start the port-forwards (127.0.0.1 only; they restart themselves if a pod restarts)
#   ./access.sh stop     stop them
#   ./access.sh status   show them
#   ./access.sh info     URLs, hostnames, kubeconfig, browser setup (no secrets)
#   ./access.sh creds    print the credentials (secrets!) to your terminal
#   ./access.sh env      shell exports: eval "$(./access.sh env)"
#
# On Windows with WSL2 the ports are reachable from the Windows browser as 127.0.0.1:<port>.
set -Eeuo pipefail
# shellcheck source=lib/common.sh
. "$(cd "$(dirname "$0")" && pwd)/lib/common.sh"

PF_DIR=$LAB_STATE_DIR/port-forwards
# name namespace target local-port remote-port
FORWARDS=(
  "3scale $NS_3SCALE svc/lab-router $PORT_3SCALE_HTTPS 443"
  "argocd argocd svc/argocd-server $PORT_ARGOCD 443"
  "vault vault svc/vault $PORT_VAULT 8200"
)
if [ "$KEYCLOAK" = 1 ]; then FORWARDS+=("keycloak $NS_KEYCLOAK svc/keycloak $PORT_KEYCLOAK 8080"); fi
port_suffix() { [ "$PORT_3SCALE_HTTPS" = 443 ] || printf ':%s' "$PORT_3SCALE_HTTPS"; }
pf_pid() { cat "$PF_DIR/$1.pid" 2>/dev/null || true; }
pf_running() { local p; p=$(pf_pid "$1"); [ -n "$p" ] && kill -0 "$p" 2>/dev/null; }

start() {
  if ! { [ -s "$KUBECONFIG" ] && cluster_reachable; }; then die "cluster $CLUSTER_NAME is not reachable (KUBECONFIG=$KUBECONFIG); is it running?"; fi
  mkdir -p "$PF_DIR"; chmod 700 "$PF_DIR"
  local f name ns target lport rport launcher=()
  command -v setsid >/dev/null 2>&1 && launcher=(setsid)
  for f in "${FORWARDS[@]}"; do
    read -r name ns target lport rport <<<"$f"
    if pf_running "$name"; then info "running  $name  127.0.0.1:$lport"; continue; fi
    if port_in_use "$lport"; then warn "port $lport is used by another program: $name not started (change PORT_* in config.env)"; continue; fi
    # a loop, so the forward comes back after a pod restart; its own session, so it survives this shell
    # shellcheck disable=SC2016
    "${launcher[@]}" nohup bash -c 'while :; do kubectl --kubeconfig "$1" -n "$2" port-forward --address 127.0.0.1 "$3" "$4:$5"; sleep 2; done' \
      pf "$KUBECONFIG" "$ns" "$target" "$lport" "$rport" </dev/null >"$PF_DIR/$name.log" 2>&1 &
    echo $! > "$PF_DIR/$name.pid"
    info "started  $name  127.0.0.1:$lport -> $ns/$target:$rport"
  done
  for f in "${FORWARDS[@]}"; do
    read -r name ns target lport rport <<<"$f"
    retry 20 1 port_in_use "$lport" || warn "$name: 127.0.0.1:$lport does not answer yet (log: $PF_DIR/$name.log)"
  done
  sleep 1   # WSL: give the forwards a moment before this session ends
  echo
  urls
}

stop() {
  local f name p n=0
  for f in "${FORWARDS[@]}"; do
    read -r name _ <<<"$f"
    p=$(pf_pid "$name")
    if [ -n "$p" ] && kill -0 "$p" 2>/dev/null; then
      kill -- "-$p" 2>/dev/null || { pkill -P "$p" 2>/dev/null || true; kill "$p" 2>/dev/null || true; }
      n=$((n + 1))
    fi
    rm -f "$PF_DIR/$name.pid"
  done
  info "stopped $n port-forward(s)"
}

status() {
  local f name ns target lport rport state
  for f in "${FORWARDS[@]}"; do
    read -r name ns target lport rport <<<"$f"
    if pf_running "$name"; then
      if port_in_use "$lport"; then state="running, answering"; else state="running, not answering yet"; fi
    else state=stopped; fi
    printf '   %-8s 127.0.0.1:%-6s -> %s/%s:%s  %s\n' "$name" "$lport" "$ns" "$target" "$rport" "$state"
  done
  if docker inspect -f '{{.State.Running}}' "$GITEA_CONTAINER" 2>/dev/null | grep -q true; then
    printf '   %-8s 127.0.0.1:%-6s -> container %s (published by Docker)  running\n' gitea "$GITEA_HTTP_PORT" "$GITEA_CONTAINER"
  else
    printf '   %-8s 127.0.0.1:%-6s -> container %s  not running\n' gitea "$GITEA_HTTP_PORT" "$GITEA_CONTAINER"
  fi
}

urls() {
  local s; s=$(port_suffix)
  cat <<EOF
   3scale admin portal   https://3scale-admin.$WILDCARD_DOMAIN$s   (Admin API: same host, /admin/api/...)
   3scale master portal  https://master.$WILDCARD_DOMAIN$s
   Developer portal      https://3scale.$WILDCARD_DOMAIN$s
   Sample API (staging)  https://echo-api-3scale-apicast-staging.$WILDCARD_DOMAIN$s/echo?msg=hi&user_key=<key>
   Sample API (prod)     https://echo-api-3scale-apicast-production.$WILDCARD_DOMAIN$s/echo?msg=hi&user_key=<key>
   Argo CD               https://127.0.0.1:$PORT_ARGOCD   (user admin)
   Vault                 http://127.0.0.1:$PORT_VAULT    (token login)
   Gitea                 http://127.0.0.1:$GITEA_HTTP_PORT    (user $GITEA_ADMIN_USER, repo $GITEA_SAMPLE_REPO)
EOF
  if [ "$KEYCLOAK" = 1 ]; then cat <<EOF
   Keycloak admin        http://127.0.0.1:$PORT_KEYCLOAK/admin/   (user admin; realm lab holds the OIDC sample)
   Keycloak issuer       $KEYCLOAK_URL/realms/<realm>   (in the cluster only; tokens carry this iss)
EOF
  fi
  cat <<EOF
   The 3scale names need a browser setup (./access.sh info). Self-signed certificates. Secrets: ./access.sh creds
EOF
}

info_cmd() {
  local s; s=$(port_suffix)
  cat <<EOF
   Cluster      kind-$CLUSTER_NAME   ($(cluster_exists && echo exists || echo "not created"))
   Kubeconfig   export KUBECONFIG=$KUBECONFIG
                (or: eval "\$(./access.sh env)" for KUBECONFIG and the pinned tools on PATH)
   State        $LAB_STATE_DIR   (passwords, certificates, logs; mode 700)
   Namespaces   threescale (APIManager), 3scale-operator, argocd, vault, external-secrets, keycloak,
                $CR_NAMESPACES (capability CRs, Secret threescale-provider-account)

   URLs after "./access.sh start":
EOF
  urls
  cat <<EOF

   Browser setup for *.$WILDCARD_DOMAIN (pick one):
   a) No hosts file edit, no admin rights: a separate Edge/Chrome profile that maps the names to 127.0.0.1
      (close all windows of that profile before running it again; README "Access from the laptop")
      Windows (PowerShell), Edge:
        & "\${env:ProgramFiles(x86)}\\Microsoft\\Edge\\Application\\msedge.exe" --user-data-dir="\$env:LOCALAPPDATA\\3scale-lab-browser" --host-resolver-rules="MAP *.$WILDCARD_DOMAIN 127.0.0.1" https://3scale-admin.$WILDCARD_DOMAIN$s
      Windows (PowerShell), Chrome:
        & "\$env:ProgramFiles\\Google\\Chrome\\Application\\chrome.exe" --user-data-dir="\$env:LOCALAPPDATA\\3scale-lab-browser-chrome" --host-resolver-rules="MAP *.$WILDCARD_DOMAIN 127.0.0.1" https://3scale-admin.$WILDCARD_DOMAIN$s
      Linux:   google-chrome --user-data-dir="\$HOME/.3scale-lab-browser" --host-resolver-rules="MAP *.$WILDCARD_DOMAIN 127.0.0.1" https://3scale-admin.$WILDCARD_DOMAIN$s
      macOS:   open -na "Google Chrome" --args --user-data-dir="\$HOME/.3scale-lab-browser" --host-resolver-rules="MAP *.$WILDCARD_DOMAIN 127.0.0.1" https://3scale-admin.$WILDCARD_DOMAIN$s
   b) Admin rights: add to the hosts file (Windows: C:\\Windows\\System32\\drivers\\etc\\hosts, Linux/macOS: /etc/hosts)
        127.0.0.1 3scale-admin.$WILDCARD_DOMAIN master.$WILDCARD_DOMAIN 3scale.$WILDCARD_DOMAIN echo-api-3scale-apicast-staging.$WILDCARD_DOMAIN echo-api-3scale-apicast-production.$WILDCARD_DOMAIN
   c) curl: curl -k --resolve 3scale-admin.$WILDCARD_DOMAIN:$PORT_3SCALE_HTTPS:127.0.0.1 https://3scale-admin.$WILDCARD_DOMAIN$s/p/login
EOF
}

creds() {
  if ! { [ -s "$KUBECONFIG" ] && cluster_reachable; }; then die "cluster $CLUSTER_NAME is not reachable"; fi
  load_secrets
  seed() { kubectl -n "$NS_3SCALE" get secret system-seed -o jsonpath="{.data.$1}" 2>/dev/null | b64d; }
  printf '%s\n' "   *** Secrets of the lab follow. Do not paste them into tickets, chats or commits. ***"
  printf '   %-24s user %s  password %s\n' "3scale admin portal" "$(seed ADMIN_USER)" "$(seed ADMIN_PASSWORD)"
  printf '   %-24s %s\n' "3scale Admin API token" "$(seed ADMIN_ACCESS_TOKEN)"
  printf '   %-24s user %s  password %s\n' "3scale master portal" "$(seed MASTER_USER)" "$(seed MASTER_PASSWORD)"
  printf '   %-24s %s\n' "3scale Master API token" "$(seed MASTER_ACCESS_TOKEN)"
  printf '   %-24s user admin  password %s\n' "Argo CD" "$(kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' 2>/dev/null | b64d)"
  printf '   %-24s %s\n' "Vault root token" "$VAULT_ROOT_TOKEN"
  printf '   %-24s user %s  password %s\n' "Gitea" "$GITEA_ADMIN_USER" "$GITEA_ADMIN_PASSWORD"
  printf '   %-24s %s\n' "Gitea API token" "$(cat "$GITEA_TOKEN_FILE" 2>/dev/null)"
  if [ "$KEYCLOAK" = 1 ]; then
    printf '   %-24s user admin  password %s\n' "Keycloak (master realm)" "${KEYCLOAK_ADMIN_PASSWORD:-}"
    printf '   %-24s %s\n' "Keycloak lab 3scale-zync" "${KEYCLOAK_LAB_ZYNC_SECRET:-(set by 02-deploy-3scale.sh)}"
  fi
  printf '   %-24s %s\n' "Sample app user_key" "$(kubectl -n "$DEMO_NAMESPACE" get secret echo-api-app-keys -o jsonpath='{.data.UserKey}' 2>/dev/null | b64d)"
  printf '   %-24s %s\n' "MySQL / MinIO" "see $SECRETS_FILE"
}

print_env() {
  # shellcheck disable=SC2016  # $PATH is meant literally
  printf 'export KUBECONFIG=%q\nexport PATH=%q:"$PATH"\n' "$KUBECONFIG" "$LAB_BIN_DIR"
}

case "${1:-}" in
  start)  start ;;
  stop)   stop ;;
  status) status ;;
  info)   info_cmd ;;
  creds)  creds ;;
  env)    print_env ;;
  *)      sed -n '2,11p' "$0"; exit 2 ;;
esac
