#!/usr/bin/env bash
# 3scale kind lab, step 1 of 2: everything the 3scale operator needs, but not 3scale itself.
#
#   ./01-dependencies.sh
#
#  1. preflight: OS, Docker, CPU, memory, disk, host commands
#  2. pinned CLI tools (kind, kubectl, helm, jq) into ./bin, SHA-256 verified
#  3. generated lab passwords in the state directory (mode 600)
#  4. kind cluster
#  5. Argo CD, External Secrets Operator, Vault (dev mode) + ClusterSecretStore "vault"
#  6. Gitea container (admin user, API token, sample repository registered in Argo CD)
#  7. 3scale dependencies: MySQL 8, backend Redis, system Redis, MinIO (S3), their Secrets
#  8. OpenShift stand-ins: Route CRD, stub CRDs, route-admitter, lab-router, CoreDNS rewrite
#  9. Keycloak (namespace keycloak, http://keycloak.<domain>): OIDC issuer for APIcast, target of zync
#
# Idempotent: run it again to repair; on a healthy lab it changes nothing. Configuration: config.env.
set -Eeuo pipefail
# shellcheck source=lib/common.sh
. "$(cd "$(dirname "$0")" && pwd)/lib/common.sh"

if [ "${1:-}" = -h ] || [ "${1:-}" = --help ]; then sed -n '2,16p' "$0"; exit 0; fi
start_log 01-dependencies
CACHE=$LAB_STATE_DIR/cache
mkdir -p "$CACHE"

# ==================================================================================================
step "1/9 preflight"
fail_or_warn() { if [ "$SKIP_PREFLIGHT" = 1 ]; then warn "$* (SKIP_PREFLIGHT=1: continuing)"; else die "$* (set SKIP_PREFLIGHT=1 to continue anyway)"; fi; }
[ "${BASH_VERSINFO[0]}" -ge 4 ] || die "bash 4 or newer is required (found $BASH_VERSION)"
OS=$(lab_os) ARCH=$(lab_arch)
case "$OS" in
  linux)  if is_wsl; then ok "OS: Linux on WSL2 ($(uname -r))"; else ok "OS: Linux ($(uname -r))"; fi ;;
  darwin) warn "OS: macOS: not tested; needs Docker Desktop (or similar) and bash 4+ (Homebrew)" ;;
  *)      die "unsupported OS $(uname -s): use Linux or Windows with WSL2" ;;
esac
[ "$ARCH" = amd64 ] || { [ "$ARCH" = arm64 ] && [ "${ALLOW_ARM64:-0}" = 1 ]; } \
  || die "CPU architecture $(uname -m): the 3scale 2.16 images are published for x86_64 (amd64) only (ALLOW_ARM64=1 to try emulation)"
ok "architecture: $(uname -m)"
if grep -l $'\r' "$LAB_ROOT"/*.sh "$LAB_ROOT"/lib/*.sh "$LAB_ROOT"/*.env >/dev/null 2>&1; then
  die "the scripts have Windows (CRLF) line endings. Clone inside WSL, or: git config --global core.autocrlf input, then clone again"
fi
need_cmds docker curl git openssl tar awk sed grep base64 mktemp sort
docker info >/dev/null 2>&1 || die "cannot talk to Docker. Is it running? As a non-root user you must be in the docker group (sudo usermod -aG docker \$USER, then log in again)"
ok "Docker $(docker version --format '{{.Server.Version}}' 2>/dev/null) reachable as $(id -un)"
case "$LAB_STATE_DIR" in /mnt/[a-z]/*) is_wsl && warn "LAB_STATE_DIR is on a Windows drive: file modes (600/700) are not enforced there" ;; esac

read -r D_CPUS D_MEM D_ROOT < <(docker info --format '{{.NCPU}} {{.MemTotal}} {{.DockerRootDir}}')
if [ "$D_CPUS" -ge "$MIN_CPUS" ]; then ok "CPUs available to Docker: $D_CPUS"
else fail_or_warn "Docker has $D_CPUS CPUs, at least $MIN_CPUS are needed"; fi
info "memory available to Docker: $((D_MEM / 1024 / 1024 / 1024)) GiB total"
if cluster_exists; then
  ok "cluster $CLUSTER_NAME exists: free memory check skipped"
else
  if [ "$OS" = linux ]; then
    free_kib=$(awk '/^MemAvailable:/ {print $2}' /proc/meminfo)
  else
    free_kib=$((D_MEM / 1024))
  fi
  free_gib=$((free_kib / 1024 / 1024))
  if [ "$free_gib" -ge "$MIN_FREE_MEMORY_GIB" ]; then ok "free memory: $free_gib GiB"
  else fail_or_warn "only $free_gib GiB memory available, the lab needs about $MIN_FREE_MEMORY_GIB GiB (WSL2: raise memory= in %UserProfile%\\.wslconfig; stop other clusters)"; fi
fi
disk_kib=$(df -Pk "$D_ROOT" 2>/dev/null | awk 'NR==2 {print $4}' || true)
[ -n "$disk_kib" ] || disk_kib=$(df -Pk "$HOME" | awk 'NR==2 {print $4}')
if [ "$OS" = darwin ]; then info "disk: check Docker Desktop's disk limit (needs about ${MIN_FREE_DISK_GIB} GiB free)"
elif [ $((disk_kib / 1024 / 1024)) -ge "$MIN_FREE_DISK_GIB" ]; then ok "free disk for Docker: $((disk_kib / 1024 / 1024)) GiB"
else fail_or_warn "only $((disk_kib / 1024 / 1024)) GiB free for Docker ($D_ROOT), about $MIN_FREE_DISK_GIB GiB are needed"; fi
# pinned images: a registry can delete a digest when its moving tag moves (quay.io/3scale/searchd:latest did);
# found here, not 30 minutes later as an APIManager that never becomes Available
img_missing=()
for v in KIND_NODE_IMAGE $(compgen -v IMG_); do
  img_err=$(timeout 60 docker manifest inspect "${!v}" 2>&1 >/dev/null) && continue
  case "$img_err" in
    *"no such manifest"*|*"manifest unknown"*|*"not found"*) img_missing+=("$v=${!v}") ;;
    *) warn "could not check $v in its registry (${img_err:0:100})" ;;
  esac
done
if [ ${#img_missing[@]} = 0 ]; then ok "pinned images resolve in their registries"
else fail_or_warn "pinned image digests no longer exist upstream: ${img_missing[*]} (update versions.env: docs/troubleshooting.md)"; fi
if [ "$OS" = linux ]; then
  w=$(cat /proc/sys/fs/inotify/max_user_watches 2>/dev/null || echo 0)
  n=$(cat /proc/sys/fs/inotify/max_user_instances 2>/dev/null || echo 0)
  if [ "$w" -lt 524288 ] || [ "$n" -lt 512 ]; then
    warn "inotify limits are low (max_user_watches=$w, max_user_instances=$n); with several kind clusters pods may fail with 'too many open files'. Fix: sudo sysctl fs.inotify.max_user_watches=524288 fs.inotify.max_user_instances=512"
  fi
fi
if docker inspect "$GITEA_CONTAINER" >/dev/null 2>&1; then :
elif port_in_use "$GITEA_HTTP_PORT"; then die "port $GITEA_HTTP_PORT (GITEA_HTTP_PORT) is in use by another program"; fi
ok "preflight passed"

# ==================================================================================================
step "2/9 CLI tools into $LAB_BIN_DIR"
mkdir -p "$LAB_BIN_DIR"
install_tool() { # NAME VERSION URL SHA256 [tgz:PATH-IN-ARCHIVE]
  local name=$1 ver=$2 url=$3 sum=$4 member=${5:-} stamp="$LAB_BIN_DIR/.$1.version" tmp
  if [ -x "$LAB_BIN_DIR/$name" ] && [ "$(cat "$stamp" 2>/dev/null)" = "$ver $sum" ]; then ok "$name $ver"; return; fi
  [ -n "$sum" ] || die "no pinned checksum for $name on $OS/$ARCH in versions.env"
  tmp=$(mktemp -d "$LAB_BIN_DIR/.download.XXXXXX")   # same filesystem as the target
  curl -fsSL --retry 3 -o "$tmp/download" "$url" || die "download failed: $url"
  [ "$(sha256_file "$tmp/download")" = "$sum" ] || die "checksum mismatch for $url"
  if [ -n "$member" ]; then tar -xzf "$tmp/download" -C "$tmp" "${member#tgz:}"; mv "$tmp/${member#tgz:}" "$tmp/$name"
  else mv "$tmp/download" "$tmp/$name"; fi
  chmod 755 "$tmp/$name"
  mv -f "$tmp/$name" "$LAB_BIN_DIR/$name"
  printf '%s %s\n' "$ver" "$sum" > "$stamp"
  rm -rf "$tmp"
  ok "$name $ver installed (sha256 verified)"
}
pin() { local v="SHA_$1_${OS}_${ARCH}"; printf '%s' "${!v:-}"; }
install_tool kind    "$KIND_VERSION"    "https://github.com/kubernetes-sigs/kind/releases/download/$KIND_VERSION/kind-$OS-$ARCH" "$(pin KIND)"
install_tool kubectl "$KUBECTL_VERSION" "https://dl.k8s.io/release/$KUBECTL_VERSION/bin/$OS/$ARCH/kubectl" "$(pin KUBECTL)"
install_tool helm    "$HELM_VERSION"    "https://get.helm.sh/helm-$HELM_VERSION-$OS-$ARCH.tar.gz" "$(pin HELM)" "tgz:$OS-$ARCH/helm"
jq_os=$OS; [ "$OS" = darwin ] && jq_os=macos
install_tool jq      "$JQ_VERSION"      "https://github.com/jqlang/jq/releases/download/jq-$JQ_VERSION/jq-$jq_os-$ARCH" "$(pin JQ)"
[ "$(command -v kind)" = "$LAB_BIN_DIR/kind" ] || die "PATH problem: $LAB_BIN_DIR/kind is not the first kind on PATH"

# download URL SHA256 FILE: cached, verified download
download() {
  local url=$1 sum=$2 out=$CACHE/$3
  if [ -s "$out" ] && [ "$(sha256_file "$out")" = "$sum" ]; then return; fi
  curl -fsSL --retry 3 -o "$out.part" "$url" || die "download failed: $url"
  [ "$(sha256_file "$out.part")" = "$sum" ] || { rm -f "$out.part"; die "checksum mismatch for $url"; }
  mv -f "$out.part" "$out"
}

# ==================================================================================================
step "3/9 lab passwords ($SECRETS_FILE, mode 600)"
for s in MYSQL_ROOT_PASSWORD MYSQL_PASSWORD MINIO_ROOT_PASSWORD VAULT_ROOT_TOKEN GITEA_ADMIN_PASSWORD KEYCLOAK_ADMIN_PASSWORD; do ensure_secret "$s"; done
load_secrets
ok "present: $(cut -d= -f1 "$SECRETS_FILE" | tr '\n' ' ')"

# ==================================================================================================
step "4/9 kind cluster $CLUSTER_NAME"
if cluster_exists; then
  if [ "$(docker inspect -f '{{.State.Running}}' "$KIND_NODE" 2>/dev/null)" != true ]; then
    info "node container $KIND_NODE is stopped: starting it"
    docker start "$KIND_NODE" >/dev/null
  fi
  (umask 077; kind get kubeconfig --name "$CLUSTER_NAME" > "$KUBECONFIG")
  retry 180 3 cluster_reachable || die "cluster $CLUSTER_NAME exists but its API server does not answer"
  ok "cluster exists"
else
  (umask 077; quiet "kind create cluster" kind create cluster --name "$CLUSTER_NAME" --image "$KIND_NODE_IMAGE" --kubeconfig "$KUBECONFIG" --wait 180s)
  ok "cluster created ($KIND_NODE_IMAGE)"
fi
chmod 600 "$KUBECONFIG"
quiet "nodes Ready" kubectl wait --for=condition=Ready node --all --timeout=300s
ok "node Ready, Kubernetes $(kubectl version -o json | jq -r .serverVersion.gitVersion), KUBECONFIG=$KUBECONFIG"

# ==================================================================================================
step "5/9 Argo CD $ARGOCD_VERSION, External Secrets $ESO_CHART_VERSION, Vault chart $VAULT_CHART_VERSION"
kubectl create namespace argocd --dry-run=client -o yaml | quiet "namespace argocd" kubectl apply -f -
download "https://raw.githubusercontent.com/argoproj/argo-cd/$ARGOCD_VERSION/manifests/install.yaml" "$ARGOCD_INSTALL_SHA256" "argocd-install-$ARGOCD_VERSION.yaml"
quiet "Argo CD install" kubectl apply --server-side --force-conflicts -n argocd -f "$CACHE/argocd-install-$ARGOCD_VERSION.yaml"
rollout argocd deploy/argocd-redis deploy/argocd-repo-server deploy/argocd-server sts/argocd-application-controller

# helm_release RELEASE NAMESPACE CHART_FILE VALUES_FILE: install or upgrade only when chart or values changed
helm_release() {
  local rel=$1 ns=$2 chart=$3 values=$4 want have st
  want=$(sha256_str "$(sha256_file "$chart") $(sha256_file "$values")")
  have=$(cat "$LAB_STATE_DIR/helm-$rel.hash" 2>/dev/null || true)
  st=$(helm status "$rel" -n "$ns" -o json 2>/dev/null | jq -r '.info.status' || true)
  if [ "$st" = deployed ] && [ "$want" = "$have" ]; then ok "helm release $rel unchanged"; return; fi
  quiet "helm upgrade --install $rel" helm upgrade --install "$rel" "$chart" -n "$ns" --create-namespace \
    -f "$values" --wait --timeout 10m
  printf '%s\n' "$want" > "$LAB_STATE_DIR/helm-$rel.hash"
  ok "helm release $rel deployed"
}
download "https://github.com/external-secrets/external-secrets/releases/download/helm-chart-$ESO_CHART_VERSION/external-secrets-$ESO_CHART_VERSION.tgz" \
  "$ESO_CHART_SHA256" "external-secrets-$ESO_CHART_VERSION.tgz"
printf 'installCRDs: true\n' > "$LAB_STATE_DIR/eso-values.yaml"
helm_release external-secrets external-secrets "$CACHE/external-secrets-$ESO_CHART_VERSION.tgz" "$LAB_STATE_DIR/eso-values.yaml"
rollout external-secrets deploy/external-secrets deploy/external-secrets-webhook deploy/external-secrets-cert-controller

download "https://helm.releases.hashicorp.com/vault-$VAULT_CHART_VERSION.tgz" "$VAULT_CHART_SHA256" "vault-$VAULT_CHART_VERSION.tgz"
(umask 077; cat > "$LAB_STATE_DIR/vault-values.yaml" <<EOF
# Vault in dev mode: in memory, unsealed, root token below. Lab only. Data is lost when the pod restarts.
server:
  dev:
    enabled: true
    devRootToken: "$VAULT_ROOT_TOKEN"
injector:
  enabled: false
ui:
  enabled: true
EOF
)
helm_release vault vault "$CACHE/vault-$VAULT_CHART_VERSION.tgz" "$LAB_STATE_DIR/vault-values.yaml"
quiet "vault-0 Ready" kubectl -n vault wait --for=condition=Ready pod/vault-0 --timeout=300s
vault_cli secrets list -format=json | jq -e '."secret/".options.version == "2"' >/dev/null \
  || quiet "vault kv-v2 at secret/" vault_cli secrets enable -path=secret -version=2 kv
vault_cli auth list -format=json | jq -e 'has("kubernetes/")' >/dev/null \
  || quiet "vault auth enable kubernetes" vault_cli auth enable kubernetes
quiet "vault kubernetes auth config" vault_cli write auth/kubernetes/config kubernetes_host=https://kubernetes.default.svc
printf '%s\n' "$VAULT_ROOT_TOKEN" | quiet "vault policy" kubectl -n vault exec -i vault-0 -- sh -c '
  read -r VAULT_TOKEN; export VAULT_TOKEN
  printf "%s\n" "path \"secret/data/*\" { capabilities = [\"read\"] }" "path \"secret/metadata/*\" { capabilities = [\"read\", \"list\"] }" > /tmp/eso-policy.hcl
  vault policy write external-secrets-read /tmp/eso-policy.hcl'
quiet "vault role external-secrets" vault_cli write auth/kubernetes/role/external-secrets \
  bound_service_account_names=external-secrets bound_service_account_namespaces=external-secrets \
  policies=external-secrets-read audience=vault ttl=15m
ok "Vault: KV v2 at secret/, Kubernetes auth role external-secrets (read-only on secret/*)"
apply "$LAB_ROOT/manifests/platform/cluster-secret-store.yaml"
wait_cond default clustersecretstore/vault Ready 120 || die "ClusterSecretStore vault not Ready: $(kubectl get clustersecretstore vault -o jsonpath='{.status.conditions}')"
ok "ClusterSecretStore vault Ready"

# ==================================================================================================
step "6/9 Gitea $GITEA_CONTAINER on 127.0.0.1:$GITEA_HTTP_PORT (Docker network kind)"
gitea_create() {
  docker run -d --name "$GITEA_CONTAINER" --restart unless-stopped --network kind \
    --label "3scale-kind-lab.cluster=$CLUSTER_NAME" \
    -p "127.0.0.1:$GITEA_HTTP_PORT:3000" -v "$GITEA_CONTAINER-data:/data" \
    -e GITEA__security__INSTALL_LOCK=true \
    -e GITEA__server__ROOT_URL="http://127.0.0.1:$GITEA_HTTP_PORT/" \
    -e GITEA__service__DISABLE_REGISTRATION=true \
    -e GITEA__server__OFFLINE_MODE=true \
    "$GITEA_IMAGE" >/dev/null
}
if docker inspect "$GITEA_CONTAINER" >/dev/null 2>&1; then
  img=$(docker inspect -f '{{.Config.Image}}' "$GITEA_CONTAINER")
  hp=$(docker inspect -f '{{range $p, $b := .HostConfig.PortBindings}}{{range $b}}{{.HostPort}}{{end}}{{end}}' "$GITEA_CONTAINER")
  if [ "$img" != "$GITEA_IMAGE" ] || [ "$hp" != "$GITEA_HTTP_PORT" ]; then
    info "container differs (image or port): recreating it, data volume $GITEA_CONTAINER-data is kept"
    docker rm -f "$GITEA_CONTAINER" >/dev/null
    gitea_create
  elif [ "$(docker inspect -f '{{.State.Running}}' "$GITEA_CONTAINER")" != true ]; then
    docker start "$GITEA_CONTAINER" >/dev/null
  fi
else
  gitea_create
fi
docker inspect -f '{{json .NetworkSettings.Networks}}' "$GITEA_CONTAINER" | jq -e 'has("kind")' >/dev/null \
  || docker network connect kind "$GITEA_CONTAINER"
retry 120 2 curl -fsS "$GITEA_URL/api/healthz" || die "Gitea does not answer on $GITEA_URL"
ok "Gitea up ($GITEA_IMAGE)"

gitea_basic_ok() { printf 'user = "%s:%s"\n' "$GITEA_ADMIN_USER" "$GITEA_ADMIN_PASSWORD" | curl -fsS -K - -o /dev/null "$GITEA_URL/api/v1/user"; }
if ! gitea_cli admin user list --admin 2>/dev/null | awk 'NR>1 {print $2}' | grep -qx "$GITEA_ADMIN_USER"; then
  quiet "gitea admin user" gitea_cli admin user create --username "$GITEA_ADMIN_USER" --password "$GITEA_ADMIN_PASSWORD" \
    --email "$GITEA_ADMIN_USER@example.com" --admin --must-change-password=false
  ok "admin user $GITEA_ADMIN_USER created"
elif ! gitea_basic_ok 2>/dev/null; then
  quiet "gitea admin password" gitea_cli admin user change-password --username "$GITEA_ADMIN_USER" \
    --password "$GITEA_ADMIN_PASSWORD" --must-change-password=false
  ok "admin user $GITEA_ADMIN_USER: password reset to the one in the state directory"
else
  ok "admin user $GITEA_ADMIN_USER"
fi
if ! gitea_api GET /user >/dev/null 2>&1; then
  (umask 077; gitea_cli admin user generate-access-token --username "$GITEA_ADMIN_USER" \
    --token-name "lab-$(date +%Y%m%d%H%M%S)" --scopes all --raw > "$GITEA_TOKEN_FILE")
  gitea_api GET /user >/dev/null || die "the new Gitea token does not work"
  ok "API token created ($GITEA_TOKEN_FILE)"
else
  ok "API token valid"
fi
chmod 600 "$GITEA_TOKEN_FILE"
if gitea_api GET "/repos/$GITEA_ADMIN_USER/$GITEA_SAMPLE_REPO" >/dev/null 2>&1; then
  ok "repository $GITEA_ADMIN_USER/$GITEA_SAMPLE_REPO"
else
  gitea_api POST /user/repos "$(jq -cn --arg n "$GITEA_SAMPLE_REPO" \
    '{name:$n, private:true, auto_init:true, default_branch:"main", readme:"Default", description:"Sample GitOps repository of the 3scale kind lab"}')" >/dev/null
  ok "repository $GITEA_ADMIN_USER/$GITEA_SAMPLE_REPO created (private, README only)"
fi
# Argo CD: credentials for every repository of the lab user (repo-creds) + the sample repository
jq -n --arg url "$GITEA_IN_CLUSTER/$GITEA_ADMIN_USER/" --arg user "$GITEA_ADMIN_USER" --rawfile pw "$GITEA_TOKEN_FILE" '
  {apiVersion:"v1", kind:"Secret",
   metadata:{name:"gitea-repo-creds", namespace:"argocd",
             labels:{"argocd.argoproj.io/secret-type":"repo-creds","app.kubernetes.io/part-of":"3scale-kind-lab"}},
   stringData:{type:"git", url:$url, username:$user, password:($pw|rtrimstr("\n"))}}' \
  | quiet "Argo CD repo-creds" kubectl apply -f -
jq -n --arg url "$GITEA_IN_CLUSTER/$GITEA_ADMIN_USER/$GITEA_SAMPLE_REPO.git" --arg name "$GITEA_SAMPLE_REPO" '
  {apiVersion:"v1", kind:"Secret",
   metadata:{name:("repo-" + $name), namespace:"argocd",
             labels:{"argocd.argoproj.io/secret-type":"repository","app.kubernetes.io/part-of":"3scale-kind-lab"}},
   stringData:{type:"git", name:$name, url:$url}}' \
  | quiet "Argo CD repository" kubectl apply -f -
ok "Argo CD knows $GITEA_IN_CLUSTER/$GITEA_ADMIN_USER/$GITEA_SAMPLE_REPO.git (credentials: Secret argocd/gitea-repo-creds)"

# ==================================================================================================
step "7/9 3scale dependencies (namespace $NS_3SCALE): MySQL 8, backend Redis, system Redis, MinIO"
apply "$LAB_ROOT/manifests/threescale/namespaces.yaml"
NS=$NS_3SCALE
secret_from "$NS" lab-db-credentials "MYSQL_ROOT_PASSWORD=$MYSQL_ROOT_PASSWORD" MYSQL_USER=system \
  "MYSQL_PASSWORD=$MYSQL_PASSWORD" MINIO_ROOT_USER=threescale-minio "MINIO_ROOT_PASSWORD=$MINIO_ROOT_PASSWORD"
secret_from "$NS" system-database "URL=mysql2://root:$MYSQL_ROOT_PASSWORD@system-mysql.$NS.svc.cluster.local/system" \
  DB_USER=root "DB_PASSWORD=$MYSQL_ROOT_PASSWORD"
secret_from "$NS" system-redis "URL=redis://system-redis.$NS.svc.cluster.local:6379/1" SENTINEL_HOSTS= SENTINEL_ROLE=
secret_from "$NS" backend-redis "REDIS_STORAGE_URL=redis://backend-redis.$NS.svc.cluster.local:6379/0" \
  "REDIS_QUEUES_URL=redis://backend-redis.$NS.svc.cluster.local:6379/1" \
  REDIS_STORAGE_SENTINEL_HOSTS= REDIS_STORAGE_SENTINEL_ROLE= REDIS_QUEUES_SENTINEL_HOSTS= REDIS_QUEUES_SENTINEL_ROLE=
secret_from "$NS" s3-filestorage AWS_ACCESS_KEY_ID=threescale-minio "AWS_SECRET_ACCESS_KEY=$MINIO_ROOT_PASSWORD" \
  AWS_BUCKET=3scale-system AWS_REGION=us-east-1 "AWS_HOSTNAME=minio.$NS.svc.cluster.local" AWS_PROTOCOL=http AWS_PATH_STYLE=true
ok "Secrets lab-db-credentials, system-database, system-redis, backend-redis, s3-filestorage"
apply "$LAB_ROOT/manifests/threescale/dependencies.yaml"
rollout "$NS" deploy/system-mysql deploy/system-redis deploy/backend-redis deploy/minio

# ==================================================================================================
step "8/9 OpenShift stand-ins: Route CRD, stub CRDs, route-admitter, lab-router, CoreDNS"
apply "$LAB_ROOT/manifests/openshift/route.openshift.io_routes.crd.yaml" "$LAB_ROOT/manifests/openshift/stub-crds.yaml"
quiet "CRDs Established" kubectl wait --for=condition=Established --timeout=120s crd/routes.route.openshift.io \
  crd/deploymentconfigs.apps.openshift.io crd/clusterversions.config.openshift.io crd/imagestreams.image.openshift.io
ok "CRDs: routes.route.openshift.io + stubs for DeploymentConfig, ClusterVersion, ImageStream"

TLS=$LAB_STATE_DIR/router-tls
mkdir -p "$TLS"; chmod 700 "$TLS"
if [ ! -s "$TLS/tls.crt" ] || ! openssl x509 -in "$TLS/tls.crt" -noout -subject 2>/dev/null | grep -q "\*\.$WILDCARD_DOMAIN"; then
  (umask 077; openssl req -x509 -newkey rsa:2048 -nodes -days 825 -subj "/CN=*.$WILDCARD_DOMAIN" \
    -addext "subjectAltName=DNS:*.$WILDCARD_DOMAIN,DNS:$WILDCARD_DOMAIN" \
    -keyout "$TLS/tls.key" -out "$TLS/tls.crt" 2>/dev/null)
  ok "self-signed certificate for *.$WILDCARD_DOMAIN generated ($TLS/tls.crt)"
fi
kubectl -n "$NS" create secret tls lab-router-tls --cert="$TLS/tls.crt" --key="$TLS/tls.key" --dry-run=client -o yaml \
  | quiet "Secret lab-router-tls" kubectl apply -f -
ROUTER_CONFIG_HASH=
ROUTER_CONFIG_HASH=$(sha256_str "$(render "$LAB_ROOT/manifests/threescale/lab-router.yaml")$(cat "$TLS/tls.crt")")
export ROUTER_CONFIG_HASH
apply "$LAB_ROOT/manifests/threescale/lab-router.yaml"
rollout "$NS" deploy/route-admitter deploy/lab-router

# CoreDNS: *.<wildcard domain> -> the lab-router Service (block between "# 3scale-kind-lab" markers)
corefile=$(kubectl -n kube-system get configmap coredns -o jsonpath='{.data.Corefile}')
# and NXDOMAIN, answered here, for the search-list variants of cluster and lab names
# (<name>.svc.cluster.local.<host search domain>): forwarded upstream, a corporate resolver
# sometimes answers them NOERROR without data, which makes musl (alpine) resolvers give up
# on the real name ("Could not resolve host ... answer with no data").
WD_RE=${WILDCARD_DOMAIN//./\\.}
RULE="rewrite stop name regex ^(.+)\\.$WD_RE\\.\$ lab-router.$NS.svc.cluster.local. answer auto
template ANY ANY {
    match ^.+\\.(cluster\\.local|$WD_RE)\\.[^.].*\$
    rcode NXDOMAIN
    fallthrough
}"
new_corefile=$(printf '%s\n' "$corefile" | RULE=$RULE awk '
  /# 3scale-kind-lab begin/ {skip = 1; next}
  /# 3scale-kind-lab end/   {skip = 0; next}
  skip {next}
  {print}
  /^[ \t]*ready[ \t]*$/ && !done {
    print "    # 3scale-kind-lab begin"; n = split(ENVIRON["RULE"], r, "\n"); for (i = 1; i <= n; i++) print "    " r[i]
    print "    # 3scale-kind-lab end"; done = 1}')
grep -q '3scale-kind-lab begin' <<<"$new_corefile" || die "could not find the 'ready' line in the CoreDNS Corefile"
if [ "$new_corefile" != "$corefile" ]; then
  printf '%s\n' "$new_corefile" > "$LAB_STATE_DIR/Corefile"
  quiet "patch CoreDNS" kubectl -n kube-system patch configmap coredns --type merge \
    -p "$(jq -cn --rawfile c "$LAB_STATE_DIR/Corefile" '{data:{Corefile:$c}}')"
  quiet "restart CoreDNS" kubectl -n kube-system rollout restart deploy/coredns
  rollout kube-system deploy/coredns
  ok "CoreDNS: *.$WILDCARD_DOMAIN -> lab-router.$NS.svc.cluster.local; search-list variants answered NXDOMAIN"
else
  ok "CoreDNS already rewrites *.$WILDCARD_DOMAIN"
fi
dns_ok() { [ "$(kubectl -n "$NS" exec deploy/route-admitter -- curl -s -m 5 "http://lab-check.$WILDCARD_DOMAIN/lab-router/healthz")" = ok ]; }
retry 90 5 dns_ok || die "lab-check.$WILDCARD_DOMAIN does not reach the lab-router from inside the cluster"
ok "in-cluster: http://<anything>.$WILDCARD_DOMAIN reaches lab-router"

# ==================================================================================================
step "9/9 Keycloak (namespace $NS_KEYCLOAK, $KEYCLOAK_URL)"
if [ "$KEYCLOAK" = 1 ]; then
  kubectl create namespace "$NS_KEYCLOAK" --dry-run=client -o yaml | quiet "namespace $NS_KEYCLOAK" kubectl apply -f -
  secret_from "$NS_KEYCLOAK" keycloak-admin "password=$KEYCLOAK_ADMIN_PASSWORD"
  apply "$LAB_ROOT/manifests/keycloak/keycloak.yaml"
  rollout "$NS_KEYCLOAK" deploy/keycloak
  # through the lab-router by name, as APIcast and zync reach it; the issuer must be that same URL
  kc_issuer_ok() {
    local d
    d=$(kubectl -n "$NS" exec deploy/route-admitter -- curl -s -m 10 "$KEYCLOAK_URL/realms/master/.well-known/openid-configuration")
    [ "$(jq -r .issuer <<<"$d" 2>/dev/null)" = "$KEYCLOAK_URL/realms/master" ]
  }
  retry 180 5 kc_issuer_ok || die "$KEYCLOAK_URL/realms/master/.well-known/openid-configuration does not answer with that issuer"
  ok "OIDC discovery through lab-router: issuer $KEYCLOAK_URL/realms/master"
  kc_admin_ok() { [ "$(keycloak_api GET /realms/master | tail -n 1)" = 200 ]; }
  retry 60 5 kc_admin_ok || die "the Keycloak admin API refuses user admin (keycloak-data was created with another password? delete the PVC keycloak/keycloak-data and run again)"
  ok "admin API answers for user admin (password KEYCLOAK_ADMIN_PASSWORD in $SECRETS_FILE)"
else
  ok "skipped (KEYCLOAK=0)"
fi

# ==================================================================================================
step "dependencies ready ($(elapsed))"
# pods of Jobs are left out: a failed attempt stays listed after a successful retry
not_ready=$(kubectl get pods -A -o json | jq -r '.items[]
  | select(([.metadata.ownerReferences[]?.kind] | index("Job")) | not)
  | select(.status.phase != "Running" or ([.status.containerStatuses[]?.ready] | all | not))
  | "\(.metadata.namespace)/\(.metadata.name) \(.status.phase)"' || true)
[ -z "$not_ready" ] || warn "pods not ready yet: $not_ready"
cat <<EOF
   Cluster      kind-$CLUSTER_NAME   KUBECONFIG=$KUBECONFIG
   Argo CD      namespace argocd       (port-forward: ./access.sh start)
   Vault        namespace vault        dev mode, KV v2 at secret/, ClusterSecretStore "vault"
   Gitea        $GITEA_URL   user $GITEA_ADMIN_USER, repository $GITEA_SAMPLE_REPO
   3scale deps  namespace $NS_3SCALE: system-mysql, system-redis, backend-redis, minio, lab-router
   Keycloak     namespace $NS_KEYCLOAK   $KEYCLOAK_URL in the cluster (KEYCLOAK=$KEYCLOAK)
   State        $LAB_STATE_DIR   Log: $LOG_FILE

   Next: ./02-deploy-3scale.sh
EOF
