#!/usr/bin/env bash
# 3scale kind lab, step 2 of 2: the real upstream 3scale operator 2.16 and an APIManager, then checks.
#
#   ./02-deploy-3scale.sh                     # deploy (or repair) and validate
#   SKIP_VALIDATION=1 ./02-deploy-3scale.sh   # deploy only
#   REBUILD_OPERATOR=1 ./02-deploy-3scale.sh  # rebuild the operator image from source
#
#  1. operator image: source of the release tag (commit verified), docker build, kind load
#  2. 3scale CRDs from the tag, operator (cluster scoped, no OLM) with its RBAC
#  3. APIManager (system, backend, zync, APIcast staging + production); waits for Available
#  4. threescale-provider-account Secret in every CR_NAMESPACES namespace, Argo CD health checks
#  5. validation: Admin API, sample capability CRs, traffic through APIcast staging and production,
#     Keycloak + zync + APIcast OIDC (realm lab, Product echo-oidc; KEYCLOAK=1),
#     Vault -> External Secrets, Gitea -> Argo CD -> cluster; results in the state directory
#
# Needs ./01-dependencies.sh first. Idempotent: run it again to repair or re-validate.
set -Eeuo pipefail
# shellcheck source=lib/common.sh
. "$(cd "$(dirname "$0")" && pwd)/lib/common.sh"

if [ "${1:-}" = -h ] || [ "${1:-}" = --help ]; then sed -n '2,18p' "$0"; exit 0; fi
start_log 02-deploy-3scale
NS=$NS_3SCALE

# ==================================================================================================
step "1/6 preflight"
for t in kind kubectl helm jq; do [ -x "$LAB_BIN_DIR/$t" ] || die "$LAB_BIN_DIR/$t missing: run ./01-dependencies.sh first"; done
need_cmds docker git curl openssl
load_secrets
cluster_exists || die "kind cluster $CLUSTER_NAME not found: run ./01-dependencies.sh first"
[ -s "$KUBECONFIG" ] || die "$KUBECONFIG missing: run ./01-dependencies.sh first"
cluster_reachable || die "the API server of $CLUSTER_NAME does not answer (stopped? docker start $KIND_NODE, then ./01-dependencies.sh)"
kubectl get crd routes.route.openshift.io >/dev/null 2>&1 || die "Route CRD missing: run ./01-dependencies.sh first"
for d in system-mysql system-redis backend-redis minio lab-router route-admitter; do
  [ "$(kubectl -n "$NS" get deploy "$d" -o jsonpath='{.status.readyReplicas}' 2>/dev/null)" = 1 ] \
    || die "$NS/$d is not ready: run ./01-dependencies.sh (it repairs)"
done
ok "cluster $CLUSTER_NAME and dependencies ready"

# ==================================================================================================
step "2/6 operator image $THREESCALE_OPERATOR_IMAGE from $THREESCALE_OPERATOR_TAG"
SRC=$LAB_STATE_DIR/src/3scale-operator-$THREESCALE_OPERATOR_TAG
if [ ! -d "$SRC/.git" ] || [ "$(git -C "$SRC" rev-parse HEAD 2>/dev/null)" != "$THREESCALE_OPERATOR_COMMIT" ]; then
  rm -rf "$SRC"; mkdir -p "$(dirname "$SRC")"
  quiet "git clone $THREESCALE_OPERATOR_TAG" git -c advice.detachedHead=false clone -q --depth 1 \
    --branch "$THREESCALE_OPERATOR_TAG" "$THREESCALE_OPERATOR_REPO" "$SRC"
fi
[ "$(git -C "$SRC" rev-parse HEAD)" = "$THREESCALE_OPERATOR_COMMIT" ] \
  || die "tag $THREESCALE_OPERATOR_TAG is commit $(git -C "$SRC" rev-parse HEAD), expected $THREESCALE_OPERATOR_COMMIT"
ok "source $SRC (commit ${THREESCALE_OPERATOR_COMMIT:0:12} verified)"
have_commit=$(docker image inspect -f '{{index .Config.Labels "3scale-kind-lab.commit"}}' "$THREESCALE_OPERATOR_IMAGE" 2>/dev/null || true)
if [ "${REBUILD_OPERATOR:-0}" = 1 ] || [ "$have_commit" != "$THREESCALE_OPERATOR_COMMIT" ]; then
  info "building with the repository's Dockerfile (Go toolchain inside Docker; about 5-10 min on a cold cache)"
  info "build log: $LAB_STATE_DIR/logs/operator-build.log"
  if ! docker build --label "3scale-kind-lab.commit=$THREESCALE_OPERATOR_COMMIT" -t "$THREESCALE_OPERATOR_IMAGE" "$SRC" \
       > "$LAB_STATE_DIR/logs/operator-build.log" 2>&1; then
    tail -n 30 "$LAB_STATE_DIR/logs/operator-build.log" >&2
    die "operator image build failed"
  fi
  ok "image built"
else
  ok "image present (built from ${THREESCALE_OPERATOR_COMMIT:0:12})"
fi
quiet "kind load" kind load docker-image "$THREESCALE_OPERATOR_IMAGE" --name "$CLUSTER_NAME"
ok "image available on the kind node"

# ==================================================================================================
step "3/6 3scale CRDs and operator (namespace $NS_OPERATOR, all namespaces watched, no OLM)"
crds=()
for f in "$SRC"/bundle/manifests/apps.3scale.net_*.yaml "$SRC"/bundle/manifests/capabilities.3scale.net_*.yaml; do
  crds+=(-f "$f")
done
quiet "apply 3scale CRDs" kubectl apply --server-side --force-conflicts --field-manager=3scale-kind-lab "${crds[@]}"
mapfile -t crd_names < <(kubectl get crd -o name | grep '\.3scale\.net$')
quiet "3scale CRDs Established" kubectl wait --for=condition=Established --timeout=120s "${crd_names[@]}"
ok "${#crd_names[@]} 3scale CRDs established"
apply "$LAB_ROOT/manifests/threescale/namespaces.yaml" "$LAB_ROOT/manifests/operator/rbac.yaml" "$LAB_ROOT/manifests/operator/operator.yaml"
rollout "$NS_OPERATOR" deploy/threescale-operator-controller-manager-v2

# ==================================================================================================
step "4/6 APIManager (wildcard domain $WILDCARD_DOMAIN)"
apply "$LAB_ROOT/manifests/threescale/apimanager.yaml"
apim_available() { [ "$(cond "$NS" apimanager/apimanager Available)" = True ]; }
if ! apim_available; then
  info "waiting for Available (first start: image pulls and database seeding, typically 10-20 min)"
  end=$((SECONDS + TIMEOUT_APIMANAGER)) next=$SECONDS
  until apim_available; do
    [ $SECONDS -ge $end ] && { kubectl -n "$NS" get pods >&2; die "APIManager not Available after ${TIMEOUT_APIMANAGER}s (see: kubectl -n $NS describe apimanager apimanager)"; }
    if [ $SECONDS -ge $next ]; then
      info "$(date +%T) pods ready: $(kubectl -n "$NS" get pods --no-headers 2>/dev/null | awk '{split($2,a,"/"); if (a[1]==a[2] && $3=="Running") r++} END {print r+0 "/" NR}')"
      next=$((SECONDS + 60))
    fi
    sleep 10
  done
fi
for d in $(kubectl -n "$NS" get deploy -o name); do
  quiet "rollout $d" kubectl -n "$NS" rollout status "$d" --timeout="${TIMEOUT_ROLLOUT}s"
done
ok "APIManager Available, $(kubectl -n "$NS" get deploy --no-headers | wc -l | tr -d ' ') deployments ready"
apply "$LAB_ROOT/manifests/threescale/toolbox.yaml"
rollout "$NS" deploy/lab-toolbox

# ==================================================================================================
step "5/6 provider account Secret, Argo CD health checks"
case " $CR_NAMESPACES " in *" $DEMO_NAMESPACE "*) ;; *) CR_NAMESPACES="$CR_NAMESPACES $DEMO_NAMESPACE" ;; esac
for ns in $CR_NAMESPACES; do
  kubectl create namespace "$ns" --dry-run=client -o yaml | quiet "namespace $ns" kubectl apply -f -
  kubectl -n "$NS" get secret system-seed -o json \
    | jq --arg ns "$ns" --arg url "http://3scale-admin.$WILDCARD_DOMAIN" '
        {apiVersion:"v1", kind:"Secret",
         metadata:{name:"threescale-provider-account", namespace:$ns, labels:{"app.kubernetes.io/part-of":"3scale-kind-lab"}},
         data:{adminURL:($url|@base64), token:.data.ADMIN_ACCESS_TOKEN}}' \
    | quiet "provider Secret in $ns" kubectl apply -f -
  ok "$ns/threescale-provider-account (adminURL http://3scale-admin.$WILDCARD_DOMAIN, token of the default tenant)"
done
if [ "$ARGOCD_3SCALE_HEALTH_CHECKS" = 1 ]; then
  rv=$(kubectl -n argocd get configmap argocd-cm -o jsonpath='{.metadata.resourceVersion}')
  quiet "Argo CD health checks" kubectl -n argocd patch configmap argocd-cm --type merge --patch-file "$LAB_ROOT/extras/argocd-3scale-health-checks.yaml"
  if [ "$rv" = "$(kubectl -n argocd get configmap argocd-cm -o jsonpath='{.metadata.resourceVersion}')" ]; then
    ok "Argo CD health checks for capabilities.3scale.net already installed"
  else
    ok "Argo CD health checks for capabilities.3scale.net installed (argocd-cm)"
  fi
fi

# ==================================================================================================
if [ "${SKIP_VALIDATION:-0}" = 1 ]; then
  step "6/6 validation skipped (SKIP_VALIDATION=1)"
else
step "6/6 validation"
RESULTS=$LAB_STATE_DIR/validation-results.txt
: > "$RESULTS"
FAILS=0
pass() { printf '   %sPASS%s  %s\n' "$C_G" "$C_0" "$*"; printf 'PASS  %s\n' "$*" >> "$RESULTS"; }
fail() { printf '   %sFAIL%s  %s\n' "$C_R" "$C_0" "$*"; printf 'FAIL  %s\n' "$*" >> "$RESULTS"; FAILS=$((FAILS + 1)); }
check() { local d=$1; shift; if "$@"; then pass "$d"; else fail "$d"; fi; }
tb() { kubectl -n "$NS" exec deploy/lab-toolbox -- "$@"; }
http_code() { tb curl -sk -o /dev/null -m 20 -w '%{http_code}' "$@" 2>/dev/null || true; }
expect_code() { # WANT TIMEOUT CURL-ARGS...: poll until the status code is WANT
  local want=$1 end=$((SECONDS + $2)) code; shift 2
  while :; do
    code=$(http_code "$@"); [ "$code" = "$want" ] && return 0
    [ $SECONDS -ge $end ] && { info "got $code"; return 1; }
    sleep 5
  done
}

info "-- 3scale Admin API and portals (in-cluster, by hostname through lab-router)"
admin_code() { admin_api GET "/admin/api/accounts.json?per_page=1" -o /dev/null -w '%{http_code}'; }
admin_ok() { [ "$(admin_code)" = 200 ]; }
check "Admin API http://3scale-admin.$WILDCARD_DOMAIN/admin/api -> 200" retry 180 5 admin_ok
check "Admin portal https://3scale-admin.$WILDCARD_DOMAIN/p/login -> 200" expect_code 200 60 "https://3scale-admin.$WILDCARD_DOMAIN/p/login"
check "Master portal https://master.$WILDCARD_DOMAIN/p/login -> 200" expect_code 200 60 "https://master.$WILDCARD_DOMAIN/p/login"
check "Developer portal https://3scale.$WILDCARD_DOMAIN/ -> 200" expect_code 200 60 -L "https://3scale.$WILDCARD_DOMAIN/"

info "-- laptop path: kubectl port-forward to lab-router, request by hostname"
laptop_ok() {
  local pf_log pid port code=
  pf_log=$(mktemp "$LAB_STATE_DIR/tmp.XXXXXX")
  kubectl -n "$NS" port-forward --address 127.0.0.1 svc/lab-router :443 > "$pf_log" 2>&1 &
  pid=$!
  for _ in $(seq 1 20); do grep -q 'Forwarding from' "$pf_log" && break; sleep 0.5; done
  port=$(sed -n 's/^Forwarding from 127\.0\.0\.1:\([0-9]*\) .*/\1/p' "$pf_log" | head -n 1)
  [ -n "$port" ] && code=$(curl -sk -o /dev/null -m 20 -w '%{http_code}' \
    --resolve "3scale-admin.$WILDCARD_DOMAIN:$port:127.0.0.1" "https://3scale-admin.$WILDCARD_DOMAIN:$port/p/login" || true)
  kill "$pid" 2>/dev/null || true; wait "$pid" 2>/dev/null || true; rm -f "$pf_log"
  [ "$code" = 200 ]
}
check "https://3scale-admin.$WILDCARD_DOMAIN:<local port>/p/login from this machine -> 200" laptop_ok

info "-- sample capability CRs in namespace $DEMO_NAMESPACE (manifests/samples)"
D=$DEMO_NAMESPACE
kubectl -n "$D" get secret echo-api-dev-password >/dev/null 2>&1 || secret_from "$D" echo-api-dev-password "password=$(rand_hex 12)"
kubectl -n "$D" get secret echo-api-app-keys >/dev/null 2>&1 || secret_from "$D" echo-api-app-keys "UserKey=$(rand_hex 16)" ApplicationKey=
USER_KEY=$(kubectl -n "$D" get secret echo-api-app-keys -o jsonpath='{.data.UserKey}' | b64d)
apply "$LAB_ROOT/manifests/samples/echo-api.yaml"
rollout "$D" deploy/echo-api
# Kinds are fully qualified: "application" alone would mean Argo CD's Application.
G=capabilities.3scale.net
for c in backend/echo-backend:Synced product/echo-api:Synced developeraccount/demo-developer:Ready \
         developeruser/demo-developer-admin:Ready application/echo-api-demo-app:Ready; do
  r=${c%%:*}
  check "$r ${c##*:}=True" wait_cond "$D" "${r%%/*}.$G/${r#*/}" "${c##*:}" 300
done
apply "$LAB_ROOT/manifests/samples/application-auth.yaml"
check "applicationauth/echo-api-demo-app-auth Ready=True" wait_cond "$D" "applicationauth.$G/echo-api-demo-app-auth" Ready 300
apply "$LAB_ROOT/manifests/samples/promote.yaml"
check "proxyconfigpromote/echo-api-promote Ready=True" wait_cond "$D" "proxyconfigpromote.$G/echo-api-promote" Ready 300

info "-- the same objects in 3scale (Admin API)"
admin_jq() { admin_api GET "$1" | jq -r "$2" 2>/dev/null || true; } # PATH JQ-FILTER
SID=$(admin_jq /admin/api/services.json '[.services[].service | select(.system_name=="echo_api") | .id][0] // empty')
check "product echo_api exists (service id ${SID:-?})" test -n "$SID"
check "backend echo_backend exists" test "$(admin_jq /admin/api/backend_apis.json '[.backend_apis[].backend_api | select(.system_name=="echo_backend")] | length')" = 1
if [ -n "$SID" ]; then
  check "application plan basic exists" test "$(admin_jq "/admin/api/services/$SID/application_plans.json" '[.plans[].application_plan | select(.system_name=="basic")] | length')" = 1
  check "mapping rule GET /echo exists" test "$(admin_jq "/admin/api/services/$SID/proxy/mapping_rules.json" '[.mapping_rules[].mapping_rule | select(.pattern=="/echo" and .http_method=="GET")] | length')" = 1
  STG_V=$(admin_jq "/admin/api/services/$SID/proxy/configs/sandbox/latest.json" '.proxy_config.version // empty')
  PRD_V=$(admin_jq "/admin/api/services/$SID/proxy/configs/production/latest.json" '.proxy_config.version // empty')
  promoted() { [ -n "$PRD_V" ] && [ "$STG_V" = "$PRD_V" ]; }
  check "configuration promoted: staging v${STG_V:-?} = production v${PRD_V:-?}" promoted
  STG_HOST=$(admin_jq "/admin/api/services/$SID/proxy.json" '.proxy.sandbox_endpoint // empty' | sed -e 's|^.*://||' -e 's|[:/].*$||')
  PRD_HOST=$(admin_jq "/admin/api/services/$SID/proxy.json" '.proxy.endpoint // empty' | sed -e 's|^.*://||' -e 's|[:/].*$||')
fi
AID=$(admin_jq "/admin/api/accounts/find.json?username=demo-dev" '.account.id // empty')
check "developer account 'Demo Developer' with user demo-dev (id ${AID:-?})" test -n "$AID"
APP_KEY_MATCH=no
if [ -n "$AID" ]; then
  k=$(admin_jq "/admin/api/accounts/$AID/applications.json" '[.applications[].application | select(.name=="echo-api-demo-app") | .user_key][0] // empty')
  [ -n "$k" ] && [ "$k" = "$USER_KEY" ] && APP_KEY_MATCH=yes
  unset k
fi
check "application echo-api-demo-app has the user key from Secret echo-api-app-keys" test "$APP_KEY_MATCH" = yes

if [ -n "${STG_HOST:-}" ]; then
  info "-- traffic through APIcast staging ($STG_HOST)"
  check "staging: GET /echo with the user key -> 200" expect_code 200 180 "http://$STG_HOST/echo?msg=lab&user_key=$USER_KEY"
  check "staging: wrong user key -> 403" expect_code 403 30 "http://$STG_HOST/echo?msg=lab&user_key=wrong-key"
  check "staging: no user key -> 403" expect_code 403 30 "http://$STG_HOST/echo?msg=lab"
fi

if [ "$KEYCLOAK" = 1 ]; then
  info "-- Keycloak, zync and APIcast OIDC (realm lab, Product echo-oidc: manifests/samples/echo-oidc.yaml)"
  ensure_secret KEYCLOAK_LAB_ZYNC_SECRET; load_secrets
  check "Keycloak realm lab with client 3scale-zync and the 3scale-audience scope" keycloak_realm lab "$KEYCLOAK_LAB_ZYNC_SECRET"
  secret_from "$D" echo-oidc-issuer "issuerEndpoint=http://3scale-zync:$KEYCLOAK_LAB_ZYNC_SECRET@keycloak.$WILDCARD_DOMAIN/realms/lab"
  apply "$LAB_ROOT/manifests/samples/echo-oidc.yaml"
  check "product/echo-oidc Synced=True" wait_cond "$D" "product.$G/echo-oidc" Synced 300
  check "application/echo-oidc-app Ready=True" wait_cond "$D" "application.$G/echo-oidc-app" Ready 300
  OIDC_APP=$( [ -n "$AID" ] && admin_api GET "/admin/api/accounts/$AID/applications.json" \
    | jq -c '[.applications[].application | select(.name == "echo-oidc-app")][0] // empty' 2>/dev/null || true)
  OIDC_CID=$(jq -r '.client_id // empty' <<<"$OIDC_APP" 2>/dev/null || true)
  check "3scale gave echo-oidc-app a client ID and secret" test -n "$OIDC_CID"
  zync_client_ok() { [ "$(keycloak_api GET "/realms/lab/clients?clientId=$OIDC_CID" | sed '$d' | jq 'length' 2>/dev/null)" = 1 ]; }
  check "zync created client $OIDC_CID in Keycloak realm lab" retry 180 5 zync_client_ok
  # token and calls from the toolbox; client secret and token go through curl's config on stdin
  tbi() { kubectl -n "$NS" exec -i deploy/lab-toolbox -- "$@"; }
  kc_token() { printf 'user = "%s:%s"\n' "$1" "$2" | tbi curl -s -m 20 -K - -d grant_type=client_credentials \
    "$KEYCLOAK_URL/realms/lab/protocol/openid-connect/token" | jq -r '.access_token // empty' 2>/dev/null; }
  OIDC_STG="echo-oidc-3scale-apicast-staging.$WILDCARD_DOMAIN"
  bearer_code() { printf 'header = "Authorization: Bearer %s"\n' "$1" | tbi curl -s -o /dev/null -m 20 -w '%{http_code}' -K - "http://$OIDC_STG/echo?msg=lab"; }
  oidc_ok() { [ "$(bearer_code "$(kc_token "$OIDC_CID" "$(jq -r .client_secret <<<"$OIDC_APP")")")" = 200 ]; }
  check "staging: GET /echo with a Keycloak token of echo-oidc-app -> 200" retry 180 5 oidc_ok
  check "staging: no token -> 403" expect_code 403 30 "http://$OIDC_STG/echo?msg=lab"
  forged_ok() { local t; t=$(kc_token "$OIDC_CID" "$(jq -r .client_secret <<<"$OIDC_APP")"); [ "$(bearer_code "${t%.*}.AAAA")" = 403 ]; }
  check "staging: token with a forged signature -> 403" forged_ok
  unknown_ok() { [ "$(bearer_code "$(kc_token 3scale-zync "$KEYCLOAK_LAB_ZYNC_SECRET")")" = 403 ]; }
  check "staging: valid token of a client 3scale does not know (3scale-zync) -> 403" unknown_ok
  unset OIDC_APP
fi

info "-- Vault -> External Secrets"
SELFCHECK_VALUE=$(rand_hex 16)
if quiet "vault kv put" vault_cli kv put secret/lab-selfcheck "value=$SELFCHECK_VALUE"; then pass "Vault: wrote secret/lab-selfcheck"
else fail "Vault: could not write secret/lab-selfcheck (dev-mode Vault restarted? run ./01-dependencies.sh)"; fi
apply "$LAB_ROOT/manifests/selfcheck/external-secret.yaml"
quiet "force ExternalSecret sync" kubectl -n "$D" annotate externalsecret lab-selfcheck force-sync="$(date +%s)" --overwrite
es_ok() {
  local v
  v=$(kubectl -n "$D" get secret lab-selfcheck -o jsonpath='{.data.value}' 2>/dev/null | b64d) || return 1
  [ "$(sha256_str "$v")" = "$(sha256_str "$SELFCHECK_VALUE")" ]
}
check "ExternalSecret $D/lab-selfcheck materialised the value from Vault (compared by hash)" retry 120 5 es_ok

info "-- Gitea -> Argo CD -> cluster"
check "Gitea API healthy" retry 30 2 curl -fsS "$GITEA_URL/api/healthz"
sample_repo_ok() { gitea_api GET "/repos/$GITEA_ADMIN_USER/$GITEA_SAMPLE_REPO" >/dev/null; }
check "Gitea repository $GITEA_ADMIN_USER/$GITEA_SAMPLE_REPO exists" sample_repo_ok
gitea_api GET "/repos/$GITEA_ADMIN_USER/lab-selfcheck" >/dev/null 2>&1 \
  || gitea_api POST /user/repos '{"name":"lab-selfcheck","private":true,"auto_init":true,"default_branch":"main","readme":"Default","description":"Argo CD self-check of the 3scale kind lab"}' >/dev/null
gitea_put() { # REPO_PATH LOCAL_FILE: create or update a file on main
  local path=$1 content cur sha
  content=$(render "$2" | base64 | tr -d '\n')
  cur=$(gitea_api GET "/repos/$GITEA_ADMIN_USER/lab-selfcheck/contents/$path?ref=main" 2>/dev/null || true)
  if [ -z "$cur" ]; then
    gitea_api POST "/repos/$GITEA_ADMIN_USER/lab-selfcheck/contents/$path" \
      "$(jq -cn --arg c "$content" '{content:$c, message:"lab self-check", branch:"main"}')" >/dev/null
  elif [ "$(jq -r '.content' <<<"$cur" | tr -d '\n')" != "$content" ]; then
    sha=$(jq -r '.sha' <<<"$cur")
    gitea_api PUT "/repos/$GITEA_ADMIN_USER/lab-selfcheck/contents/$path" \
      "$(jq -cn --arg c "$content" --arg s "$sha" '{content:$c, sha:$s, message:"lab self-check", branch:"main"}')" >/dev/null
  fi
}
gitea_put manifests/configmap.yaml "$LAB_ROOT/manifests/selfcheck/repo-configmap.yaml"
gitea_put manifests/backend.yaml "$LAB_ROOT/manifests/selfcheck/repo-backend.yaml"
pass "Gitea: repository $GITEA_ADMIN_USER/lab-selfcheck has the self-check manifests"
apply "$LAB_ROOT/manifests/selfcheck/argocd-application.yaml"
ARGO_APP=applications.argoproj.io/lab-selfcheck
quiet "Argo CD refresh" kubectl -n argocd annotate "$ARGO_APP" argocd.argoproj.io/refresh=hard --overwrite
argo_ok() { [ "$(kubectl -n argocd get "$ARGO_APP" -o jsonpath='{.status.sync.status}/{.status.health.status}')" = Synced/Healthy ]; }
if retry 300 5 argo_ok; then pass "Argo CD application lab-selfcheck Synced/Healthy"
else fail "Argo CD application lab-selfcheck: $(kubectl -n argocd get "$ARGO_APP" -o jsonpath='{.status.sync.status}/{.status.health.status} {.status.conditions}')"; fi
cm_ok() { kubectl -n "$D" get configmap lab-selfcheck >/dev/null 2>&1; }
check "ConfigMap $D/lab-selfcheck created by Argo CD" cm_ok
check "Backend $D/selfcheck-backend (from Git) Synced=True" wait_cond "$D" "backend.$G/selfcheck-backend" Synced 180
if [ "$ARGOCD_3SCALE_HEALTH_CHECKS" = 1 ]; then
  # Argo CD 3.x keeps per-resource health out of the Application status, so evaluate the configured
  # Lua checks directly with Argo CD's own tool, inside the argocd-server pod
  argo_health() { # KIND/NAME -> "STATUS MESSAGE" as computed by argocd-cm's health customizations
    # shellcheck disable=SC2016
    kubectl -n "$D" get "$1" -o yaml | kubectl -n argocd exec -i deploy/argocd-server -- sh -c \
      'f=$(mktemp); cat > "$f"; argocd admin settings resource-overrides health "$f" --namespace argocd --load-cluster-settings 2>/dev/null; rm -f "$f"' \
      | awk '/^STATUS:/ {s=$2} /^MESSAGE:/ {sub(/^MESSAGE: */, ""); m=$0} END {print s " " m}'
  }
  hb=$(argo_health "backend.$G/selfcheck-backend" || true)
  check "Argo CD health check (Lua) for Backend: '$hb'" test "$hb" = "Healthy Synced"
  hp=$(argo_health "proxyconfigpromote.$G/echo-api-promote" || true)
  check "Argo CD health check (Lua) for ProxyConfigPromote: '$hp'" test "${hp%% *}" = Healthy
fi

if [ -n "${PRD_HOST:-}" ]; then
  info "-- traffic through APIcast production ($PRD_HOST; it reloads its configuration every 5 min)"
  check "production: GET /echo with the user key -> 200" expect_code 200 420 "http://$PRD_HOST/echo?msg=lab&user_key=$USER_KEY"
  check "production: wrong user key -> 403" expect_code 403 30 "http://$PRD_HOST/echo?msg=lab&user_key=wrong-key"
  check "production: no user key -> 403" expect_code 403 30 "http://$PRD_HOST/echo?msg=lab"
fi
unset USER_KEY SELFCHECK_VALUE
fi

# ==================================================================================================
step "summary ($(elapsed))"
"$LAB_ROOT/access.sh" info
if [ "${SKIP_VALIDATION:-0}" != 1 ]; then
  echo
  if [ "$FAILS" = 0 ]; then
    printf '   %sAll %s checks passed%s (%s)\n' "$C_G" "$(grep -c '^PASS' "$RESULTS")" "$C_0" "$RESULTS"
  else
    printf '   %s%s check(s) failed%s: see %s and %s\n' "$C_R" "$FAILS" "$C_0" "$RESULTS" "$LOG_FILE"
    exit 1
  fi
fi
