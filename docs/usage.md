# Using the lab

All examples assume the default `config.env` and a shell prepared with:

```bash
cd 3scale-kind-lab
eval "$(./access.sh env)"     # KUBECONFIG of the lab + pinned kubectl/helm/jq/kind on PATH
./access.sh start             # port-forwards for the browser
```

## 1. 3scale through its capability CRDs

The operator watches **all namespaces**. A capability CR (Backend, Product, DeveloperAccount,
DeveloperUser, Application, ApplicationAuth, ProxyConfigPromote, ActiveDoc, OpenAPI,
CustomPolicyDefinition, Tenant) is reconciled against the tenant named in the
`threescale-provider-account` Secret of its namespace.

- `demo` already has that Secret and the validated sample. Its manifests are in
  [`manifests/samples/`](../manifests/samples/) and make a good template:

  ```bash
  kubectl -n demo get backends,products,developeraccounts,developerusers,applicationauths,proxyconfigpromotes
  kubectl -n demo get applications.capabilities.3scale.net
  ```

  **Name clash:** Argo CD also defines a kind `Application`. With Argo CD installed, `kubectl get
  application` means Argo CD's; for the 3scale kind write `applications.capabilities.3scale.net`
  (in manifests `apiVersion: capabilities.3scale.net/v1beta1` already disambiguates).
- For another namespace, let script 2 create the Secret (on a running lab this takes about a minute;
  `SKIP_VALIDATION=1` skips the checks):

  ```bash
  CR_NAMESPACES="demo team-a" SKIP_VALIDATION=1 ./02-deploy-3scale.sh
  kubectl apply -f examples/product-in-own-namespace.yaml
  kubectl -n team-a get backends,products
  ```

  The Secret holds `adminURL=http://3scale-admin.<domain>` (resolved in the cluster by the CoreDNS
  rewrite) and `token` = the default tenant's admin access token (`threescale/system-seed`,
  `ADMIN_ACCESS_TOKEN`).
- Check the result in the admin portal (`https://3scale-admin.3scale.lab.local:9443`, credentials:
  `./access.sh creds`) or through the Admin API:

  ```bash
  TOKEN=$(kubectl -n threescale get secret system-seed -o jsonpath='{.data.ADMIN_ACCESS_TOKEN}' | base64 -d)
  curl -sk --resolve 3scale-admin.3scale.lab.local:9443:127.0.0.1 \
    "https://3scale-admin.3scale.lab.local:9443/admin/api/services.json?access_token=$TOKEN" | jq '.services[].service.system_name'
  ```
- Call a product through APIcast: staging host `<product-system-name with - instead of _>-3scale-apicast-staging.<domain>`,
  production `...-apicast-production...` (after a ProxyConfigPromote; production reloads every 5 min):

  ```bash
  KEY=$(kubectl -n demo get secret echo-api-app-keys -o jsonpath='{.data.UserKey}' | base64 -d)
  curl -sk --resolve echo-api-3scale-apicast-staging.3scale.lab.local:9443:127.0.0.1 \
    "https://echo-api-3scale-apicast-staging.3scale.lab.local:9443/echo?msg=hello&user_key=$KEY"
  ```

Order matters for some kinds (see [openshift-adaptations.md](openshift-adaptations.md#operator-behaviours-worth-knowing)):
apply an ApplicationAuth only after its Application is Ready, and remember that ApplicationAuth and
ProxyConfigPromote are one-shot.

## 2. GitOps with Gitea and Argo CD

- Gitea runs at `http://127.0.0.1:3000` (user `lab-admin`, password: `./access.sh creds`). The empty
  private repository `lab-admin/demo-gitops` is registered in Argo CD; Argo CD has credentials for
  every repository of `lab-admin` (Secret `argocd/gitea-repo-creds`), so new repositories work
  without extra setup.
- Inside the cluster the repositories are `http://3scale-lab-gitea:3000/lab-admin/<repo>.git` (the
  container is on the `kind` Docker network); from the laptop `http://127.0.0.1:3000/lab-admin/<repo>.git`.

```bash
git clone http://127.0.0.1:3000/lab-admin/demo-gitops.git     # user lab-admin, password or API token from ./access.sh creds
cd demo-gitops && mkdir apps
cp ../3scale-kind-lab/examples/product-in-own-namespace.yaml apps/   # change namespace: team-a -> demo
git add apps && git commit -m "first product" && git push
kubectl apply -f ../3scale-kind-lab/examples/argocd-application.yaml
```

Argo CD UI: `https://127.0.0.1:8443` (user `admin`). The validation also created the Application
`lab-selfcheck` (repository `lab-admin/lab-selfcheck`), which syncs a ConfigMap and a Backend into
`demo`: a working reference.

**Health checks.** `extras/argocd-3scale-health-checks.yaml` (installed by script 2 unless
`ARGOCD_3SCALE_HEALTH_CHECKS=0`) makes Argo CD wait until the operator has really reconciled a 3scale
CR before it moves to the next sync wave, and holds the sync when a CR is Failed/Invalid/Orphan. Use
`argocd.argoproj.io/sync-wave` annotations, for example: Secrets/ExternalSecrets 0, Backends 1,
Products 2, DeveloperAccount/User 3, Application 4, ApplicationAuth 5, ProxyConfigPromote 6.

## 3. Secrets from Vault with External Secrets

- Vault (dev mode) at `http://127.0.0.1:8200`, root token from `./access.sh creds`. KV version 2 is
  mounted at `secret/`.
- External Secrets reads it through the `ClusterSecretStore` named `vault` (Kubernetes auth, role
  `external-secrets`, read-only on `secret/*`), usable from any namespace.
- Example: [`examples/external-secret.yaml`](../examples/external-secret.yaml) (write
  `secret/demo/echo-api`, get a Secret `demo/echo-api-credentials`).
- Typical 3scale use: keep an application's user key, a policy configuration (`configurationRef`) or a
  DeveloperUser password in Vault, and point the capability CR at the Secret that the ExternalSecret
  creates.

Vault dev mode keeps everything in memory: after the Vault pod restarts, run `./01-dependencies.sh`
again and rewrite your secrets.

## 4. OIDC Products with Keycloak

1. A realm with the zync client and the audience scope (README "Keycloak and OIDC Products" explains both):

   ```bash
   . lib/common.sh; load_secrets
   ZS=$(openssl rand -hex 16)
   keycloak_realm team-a "$ZS"
   secret_from demo team-a-issuer "issuerEndpoint=http://3scale-zync:$ZS@keycloak.$WILDCARD_DOMAIN/realms/team-a"
   unset ZS
   ```

2. A Product with `authentication.oidc` (`issuerType: keycloak`, `issuerEndpointRef: {name: team-a-issuer}`,
   `jwtClaimWithClientID: azp`, the flows its clients need) and an Application on it:
   `manifests/samples/echo-oidc.yaml` is a template (apicastHosted; apicastSelfManaged takes the same
   `authentication` block).
3. zync creates the application's client in the realm; the client ID and secret are the application's
   (`client_id`, `client_secret` in the Admin API). Get a token with the client credentials grant at
   `http://keycloak.<domain>/realms/team-a/protocol/openid-connect/token` (inside the cluster, e.g. from
   `deploy/lab-toolbox`) and call APIcast with `Authorization: Bearer <token>`.

## 5. Other useful commands

```bash
./access.sh info                         # URLs, host names, browser setup (no secrets)
./access.sh creds                        # all credentials (secrets: keep them to yourself)
kubectl -n threescale get routes         # the Routes zync created (hosts of portals and products)
kubectl -n threescale logs deploy/lab-router --tail=20   # requests by host name (no query strings)
docker exec -u git 3scale-lab-gitea gitea admin user list
```
