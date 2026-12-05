# 3scale kind lab

A complete **community (upstream) 3scale API Management 2.16** lab on your laptop, on
[kind](https://kind.sigs.k8s.io/), in two commands. It runs the real upstream 3scale operator (built
from the `3scale-2.16.4-GA` release tag, no OLM, nothing from registry.redhat.io), an APIManager with
both APIcast gateways, and a small GitOps platform around it: **Argo CD**, **HashiCorp Vault**,
**External Secrets Operator** and **Gitea**, plus **Keycloak** as the OIDC issuer for OIDC Products
(zync creates the clients of 3scale applications in it, APIcast validates its tokens).

```bash
./01-dependencies.sh     # tools, cluster, Argo CD, Vault, External Secrets, Gitea, 3scale dependencies, Keycloak
./02-deploy-3scale.sh    # 3scale operator + APIManager + APIcast, then validates everything
./access.sh start        # port-forwards; then open the URLs it prints
```

> **Lab only.** Vault runs in dev mode, everything is single-replica, certificates are self-signed and
> the passwords are generated for a disposable environment. Do not use it for production or real
> secrets.

## Contents

- [Architecture](#architecture)
- [Prerequisites and sizing](#prerequisites-and-sizing)
- [Quick start](#quick-start)
- [What the scripts do](#what-the-scripts-do)
- [Keycloak and OIDC Products](#keycloak-and-oidc-products)
- [Access from the laptop](#access-from-the-laptop) (including [3scale portals without editing the hosts file](#open-the-3scale-portals-without-editing-the-hosts-file-no-admin-rights-needed))
- [Credentials and information](#credentials-and-information)
- [Windows and WSL2 notes](#windows-and-wsl2-notes)
- [Configuration](#configuration)
- [Using the lab](#using-the-lab)
- [Versions](#versions)
- [Teardown](#teardown)
- [Project layout](#project-layout)
- [Versioning and branches](#versioning-and-branches)
- More: [docs/usage.md](docs/usage.md) · [docs/openshift-adaptations.md](docs/openshift-adaptations.md) · [docs/troubleshooting.md](docs/troubleshooting.md)

## Architecture

```mermaid
flowchart LR
  subgraph laptop["Laptop (Linux or Windows + WSL2)"]
    browser["Browser / curl"]
    pf["./access.sh port-forwards<br/>127.0.0.1:9443 / 8443 / 8200 / 8180"]
    gitea["Gitea container<br/>127.0.0.1:3000"]
    subgraph kind["kind cluster 3scale-lab (one node)"]
      subgraph platform["Platform"]
        argocd["Argo CD"]
        vault["Vault (dev mode)"]
        eso["External Secrets<br/>ClusterSecretStore vault"]
      end
      subgraph ts["namespace threescale"]
        router["lab-router (nginx)<br/>*.3scale.lab.local"]
        system["system (porta)<br/>master · admin · developer portals"]
        backend["backend (apisonator)"]
        zync["zync"]
        apicast["APIcast staging + production"]
        deps["MySQL 8 · Redis x2 · MinIO (S3)"]
      end
      op["3scale operator 2.16<br/>(namespace 3scale-operator)"]
      crs["capability CRs<br/>(namespace demo, ...)"]
      kc["Keycloak (namespace keycloak)<br/>keycloak.3scale.lab.local"]
    end
  end
  browser --> pf --> router
  browser --> gitea
  router --> system & backend & apicast & kc
  zync -->|clients of OIDC apps| kc
  apicast -->|OIDC discovery, JWKS| kc
  system --> deps
  backend --> deps
  op -->|reconciles| ts
  op -->|Admin API| router
  crs --> op
  argocd -->|git| gitea
  argocd -->|syncs| crs
  eso -->|reads| vault
  eso -->|Secrets| crs
```

Plain-text view:

```
 laptop ── ./access.sh (kubectl port-forward, 127.0.0.1 only) ──────────────┐
   │                                                                         ▼
   ├─ Gitea container (Docker network "kind", 127.0.0.1:3000) ◄── Argo CD   lab-router (nginx, *.3scale.lab.local)
   │                                                                  │       ├─ master./3scale-admin./3scale.  ─► system (porta)
   └─ kind cluster "3scale-lab" ──────────────────────────────────────┤       ├─ backend-3scale.               ─► backend
        argocd · vault (dev) · external-secrets (ClusterSecretStore)   │       ├─ *-apicast-staging/production. ─► APIcast
        keycloak (dev mode, http) ◄── zync, APIcast                    │       └─ keycloak.                     ─► Keycloak
        3scale-operator (cluster scoped) ── reconciles ──► threescale: APIManager + MySQL 8, Redis x2, MinIO
        demo: capability CRs (Backend, Product, Application, ...) + threescale-provider-account Secret
```

On OpenShift, the router, OLM and a few OpenShift APIs do part of the work. Here they are replaced by
small stand-ins (Route CRD, stub CRDs, route-admitter, lab-router, a CoreDNS rewrite). What and why:
[docs/openshift-adaptations.md](docs/openshift-adaptations.md).

## Prerequisites and sizing

| | Needed |
|---|---|
| OS | Linux, or Windows 10/11 with **WSL2** (Ubuntu 22.04/24.04 tested). macOS is not tested. |
| CPU architecture | **x86_64 / amd64** (the 3scale 2.16 images exist for amd64 only) |
| Docker | Docker Engine in Linux/WSL2, or Docker Desktop with WSL integration. Your user must be able to run `docker` (member of the `docker` group, or root). |
| Host commands | `bash` 4+, `curl`, `git`, `openssl`, `tar`, `awk`, `sed`, `grep`, `base64`, `sort` (present on standard Ubuntu). Everything else (kind, kubectl, helm, jq) is downloaded into `./bin`, checksum verified; no `sudo` needed. |
| Network | Internet access to github.com, dl.k8s.io, get.helm.sh, helm.releases.hashicorp.com, quay.io, docker.io, ghcr.io, registry.k8s.io, mirror.gcr.io, gcr.io, public.ecr.aws, proxy.golang.org |
| Memory | **about 6 GiB** used by the running lab, **about 7 GiB with Keycloak** (measured, see below). The preflight wants **8 GiB free** before creating the cluster. 16 GB laptops: give WSL2 at least 12 GB. |
| CPU | 4+ cores (peaks during the first start, idle afterwards) |
| Disk | about 13 GB (9.5 GB of images inside the node, the 0.9 GB node image, Docker build cache of the operator build); the preflight wants 20 GiB free |
| inotify limits | `fs.inotify.max_user_instances` **512** recommended (Ubuntu default 128). With more than one kind cluster on the machine, 128 makes pods fail with `too many open files` (seen while testing this lab next to two other clusters): `sudo sysctl fs.inotify.max_user_instances=512 fs.inotify.max_user_watches=524288`; persist it in `/etc/sysctl.d/99-kind.conf`. The preflight warns when the limits are low. |

Measured on a 14-CPU / 15.4 GiB WSL2 host (Ubuntu 24.04, Docker 28.3), after a complete run
(the first run includes pulling about 3 GB of images; times vary with the network):

| What | Memory |
|---|---|
| kind node container (`docker stats`, includes page cache) | 5.6-5.7 GiB |
| Gitea container | 170-180 MiB |
| Increase of "used" memory on the host (`free`) | 4.4 GiB |
| Keycloak pod (cgroup, includes page cache; part of the node's figure when `KEYCLOAK=1`) | about 0.95 GiB (measured 2 Dec 2026; the figures above were taken before Keycloak was added) |

| Step | Duration (first run) | Re-run on a healthy lab |
|---|---|---|
| `01-dependencies.sh` | 10.5-13 min | 46 s |
| `02-deploy-3scale.sh` (operator build, APIManager, validation) | 25-29 min | 81 s |

Inside script 2 on the first run: operator image build about 5 min on a cold Docker cache (seconds
when cached), APIManager `Available` after 15-19 min, validation 7-9 min (most of it waiting for
production APIcast's 5-minute configuration refresh).

**Tested with:** Windows 11 + WSL2 Ubuntu 24.04, Docker Engine 28.3 inside WSL, both as a non-root
user in the `docker` group and as root: fresh install, re-run (idempotent), access from the Windows
side, teardown. Not tested: macOS, Docker Desktop, native Linux desktops (expected to work like WSL).

## Quick start

```bash
git clone https://github.com/MohamedAdelEreaba/3scale-deployment.git 3scale-kind-lab   # in WSL: clone into your Linux home (~), not /mnt/c
cd 3scale-kind-lab
./01-dependencies.sh
./02-deploy-3scale.sh
./access.sh start
./access.sh info       # URLs and browser setup
./access.sh creds      # passwords and tokens (only when you ask)
```

To open the 3scale portals in a browser **without editing the hosts file** (no admin rights), see
[Open the 3scale portals without editing the hosts file](#open-the-3scale-portals-without-editing-the-hosts-file-no-admin-rights-needed).

If a script stops with an error, fix the cause it prints and run the same script again: both are
idempotent (a re-run repairs what is missing and changes nothing on a healthy lab). Logs:
`~/.local/state/3scale-kind-lab/3scale-lab/logs/`.

## What the scripts do

### `01-dependencies.sh`

1. **Preflight**: OS (Linux/WSL2), architecture, Docker reachable, CPUs, free memory, free disk,
   inotify limits, Gitea port free, Windows line endings.
2. **Tools**: kind, kubectl, helm, jq at pinned versions into `./bin`, each verified against a
   SHA-256 from `versions.env`. Your system's own tools are not touched.
3. **Passwords**: MySQL, MinIO, Vault root token and Gitea admin password generated once into
   `$LAB_STATE_DIR/secrets.env` (mode 600).
4. **kind cluster** `3scale-lab` (one node, pinned node image). Kubeconfig in the state directory;
   your `~/.kube/config` is not modified.
5. **Argo CD** (upstream install manifest, checksum verified), **External Secrets Operator** and
   **Vault** in dev mode (Helm charts, checksum verified). Vault gets KV v2 at `secret/`, the
   Kubernetes auth method and a read-only role for External Secrets; the `ClusterSecretStore` `vault`
   must become Ready.
6. **Gitea** container on the `kind` Docker network (`127.0.0.1:3000`), admin user `lab-admin`, an
   API token, the empty private repository `demo-gitops`, and the Argo CD credentials (`repo-creds`
   for all repositories of `lab-admin`, plus the sample repository).
7. **3scale dependencies** in namespace `threescale`: MySQL 8.0, backend Redis 7, system Redis 7,
   MinIO (S3 file storage) and the Secrets the APIManager expects.
8. **OpenShift stand-ins**: Route CRD, stub CRDs (DeploymentConfig, ClusterVersion, ImageStream),
   route-admitter, lab-router (self-signed `*.3scale.lab.local` certificate) and the CoreDNS rewrite (plus
   NXDOMAIN for the search-list variants of cluster and lab names, see docs/openshift-adaptations.md);
   checks that `http://<anything>.3scale.lab.local` reaches the lab-router inside the cluster.
9. **Keycloak** (`KEYCLOAK=1`, the default) in namespace `keycloak`: dev mode, data on a volume, admin
   user `admin` with a generated password; reachable in the cluster as `http://keycloak.3scale.lab.local`
   through the lab-router. Checks that OIDC discovery answers with that issuer and that the admin API
   accepts the lab admin. See [Keycloak and OIDC Products](#keycloak-and-oidc-products).

### `02-deploy-3scale.sh`

1. **Operator image**: shallow clone of tag `3scale-2.16.4-GA`, commit verified, `docker build` with
   the repository's own Dockerfile (the Go build runs inside Docker; no Go needed on the laptop),
   `kind load`. Rebuilt only when missing (`REBUILD_OPERATOR=1` forces it).
2. **CRDs and operator**: the 14 3scale CRDs from the tag, the operator in `3scale-operator`
   watching all namespaces, `PREFLIGHT_CHECKS_BYPASS=true`, RBAC generated from the tag.
3. **APIManager** `apimanager` in `threescale` (system, backend, zync, APIcast staging and production,
   images pinned by digest); waits until `Available` and every Deployment is rolled out.
4. **Provider Secret** `threescale-provider-account` in each namespace of `CR_NAMESPACES` (default
   `demo`), and the Argo CD health checks for the 3scale CRDs.
5. **Validation** (results in `$LAB_STATE_DIR/validation-results.txt`, exit code 1 on any failure):
   - Admin API, admin/master/developer portals by host name inside the cluster, and the admin portal
     through a port-forward from the laptop;
   - sample CRs in `demo` (`manifests/samples/`): Backend, Product (mapping rule, application plan),
     DeveloperAccount + DeveloperUser, Application, ApplicationAuth, ProxyConfigPromote: all reconciled,
     and the same objects present in 3scale (Admin API), with the application's key from the Secret;
   - traffic through **APIcast staging and production**: `200` with the key, `403` with a wrong key and
     without a key;
   - **Keycloak, zync and OIDC** (`KEYCLOAK=1`): realm `lab` with the client `3scale-zync`, the OIDC
     Product `echo-oidc` and its Application `echo-oidc-app` (`manifests/samples/echo-oidc.yaml`); zync
     creates the application's client in the realm; through APIcast staging a token of that client gets
     `200`, and no token, a forged signature, or a valid token of a client 3scale does not know get `403`;
   - **Vault -> External Secrets**: a fresh random value written to Vault appears in a Secret (compared
     by hash);
   - **Gitea -> Argo CD -> cluster**: a repository `lab-selfcheck` with a ConfigMap and a 3scale Backend,
     synced by the Argo CD Application `lab-selfcheck` (Synced/Healthy, Backend reconciled, health check
     active).
   - Finally it prints the summary below (`./access.sh info`).

The sample objects stay in place as a reference; a re-run re-validates them without creating new ones.

## Keycloak and OIDC Products

Keycloak is the issuer of OIDC Products (`authentication.oidc`, `issuerType: keycloak`). Three parties
use it, all inside the cluster and all by the name `keycloak.3scale.lab.local` (CoreDNS sends it to the
lab-router, which forwards it to Keycloak), so the issuer in every token is the URL 3scale is configured
with:

| Who | What it does with Keycloak |
|---|---|
| 3scale (porta) | stores the Product's **issuer endpoint** `http://3scale-zync:<secret>@keycloak.3scale.lab.local/realms/<realm>` (from the Secret named by `issuerEndpointRef`, key `issuerEndpoint`) |
| zync | logs in as the client `3scale-zync` and creates **one client per 3scale application** (client ID = the application's client ID, secret = its client secret, flows from the Product's `authenticationFlow`) |
| APIcast | reads the realm's OIDC discovery and keys, verifies each token's signature, issuer, expiry and `aud`, takes the client ID from `azp`, and asks 3scale whether that application may call |

**A realm for 3scale** needs the client `3scale-zync` (confidential, service account with
`realm-management` roles `manage-clients`, `view-clients`, `query-clients`) and an **audience** in access
tokens. `lib/common.sh` has a helper that sets up both:

```bash
. lib/common.sh; load_secrets
keycloak_realm my-realm "$(openssl rand -hex 16)"     # prints nothing; exit code 0 on success
# then the issuer endpoint for 3scale: http://3scale-zync:<that secret>@keycloak.3scale.lab.local/realms/my-realm
keycloak_api GET /realms/my-realm/clients | sed '$d' | jq -r '.[].clientId'   # admin REST API, last line = HTTP status
```

**Why the audience scope.** APIcast 2.16 refuses a token without an `aud` claim (`'aud' claim is
required`, visible only at log level debug; the caller just gets `403 Authentication failed`). Keycloak
usually puts `aud: account` in tokens through the default roles, but zync creates its clients with
`fullScopeAllowed: false`, so those roles, and the audience with them, are not in the token. The helper
adds the realm default client scope `3scale-audience` (an Audience mapper, `aud: apicast`); clients zync
creates later get it automatically. Any Keycloak used with zync and APIcast 2.16 needs an equivalent.

**Why http.** zync checks TLS certificates against its image's CA bundle, and the operator reverts any
volume added to `zync-que`, so zync cannot be made to trust the lab's self-signed certificate. On
OpenShift the issuer is `https://` with a trusted certificate; nothing else differs.

The validation sample (`02-deploy-3scale.sh`) does all of it once: realm `lab`, Secret
`demo/echo-oidc-issuer`, Product `echo-oidc`, Application `echo-oidc-app`. To try it by hand (from WSL):

```bash
. lib/common.sh; load_secrets
APP=$(admin_api GET "/admin/api/applications.json" | jq -c '.applications[].application | select(.name=="echo-oidc-app")')
TOKEN=$(printf 'user = "%s:%s"\n' "$(jq -r .client_id <<<"$APP")" "$(jq -r .client_secret <<<"$APP")" \
  | kubectl -n threescale exec -i deploy/lab-toolbox -- curl -s -K - -d grant_type=client_credentials \
      "$KEYCLOAK_URL/realms/lab/protocol/openid-connect/token" | jq -r .access_token)
printf 'header = "Authorization: Bearer %s"\n' "$TOKEN" | kubectl -n threescale exec -i deploy/lab-toolbox -- \
  curl -s -K - "http://echo-oidc-3scale-apicast-staging.$WILDCARD_DOMAIN/echo?msg=hi"     # -> hi
```

Admin console from the laptop: `./access.sh start`, then `http://127.0.0.1:8180/admin/` (user `admin`,
password from `./access.sh creds`). `KEYCLOAK=0` leaves Keycloak out (and skips its validation).

## Access from the laptop

`./access.sh start` starts these port-forwards, bound to **127.0.0.1 only** (they restart themselves
when a pod restarts, and keep running after the shell exits):

| What | URL | Notes |
|---|---|---|
| 3scale admin portal | `https://3scale-admin.3scale.lab.local:9443` | tenant `3scale`; Admin API on the same host (`/admin/api/...`) |
| 3scale master portal | `https://master.3scale.lab.local:9443` | |
| Developer portal | `https://3scale.3scale.lab.local:9443` | |
| Sample API, staging | `https://echo-api-3scale-apicast-staging.3scale.lab.local:9443/echo?msg=hi&user_key=<key>` | key: `./access.sh creds` |
| Sample API, production | `https://echo-api-3scale-apicast-production.3scale.lab.local:9443/echo?msg=hi&user_key=<key>` | |
| Argo CD | `https://127.0.0.1:8443` | user `admin` |
| Vault | `http://127.0.0.1:8200` | method *Token*, root token |
| Keycloak admin console | `http://127.0.0.1:8180/admin/` | user `admin`; the token issuer stays `http://keycloak.3scale.lab.local` |
| Gitea | `http://127.0.0.1:3000` | user `lab-admin`; published by Docker, no port-forward needed |

Argo CD, Vault, Keycloak and Gitea use `127.0.0.1` addresses and open in any browser. The 3scale portals and
APIcast are different: they all go through one port (the lab-router), which picks the portal or gateway
by **host name**, so the browser must send the real name (`3scale-admin.3scale.lab.local`, ...), and
that name must point to `127.0.0.1`. You do **not** need to edit the hosts file for this.

### Open the 3scale portals without editing the hosts file (no admin rights needed)

Edge and Chrome can map host names themselves with `--host-resolver-rules`. Start them with a
**separate profile** (`--user-data-dir`) that carries the rule; your normal browser, the hosts file and
the rest of the system are not touched, and no administrator rights are needed.

1. Start the port-forwards (in WSL / Linux): `./access.sh start`
2. Open the lab browser window.

   **Windows** (PowerShell, as your normal user):

   ```powershell
   # Microsoft Edge
   & "${env:ProgramFiles(x86)}\Microsoft\Edge\Application\msedge.exe" `
     --user-data-dir="$env:LOCALAPPDATA\3scale-lab-browser" `
     --host-resolver-rules="MAP *.3scale.lab.local 127.0.0.1" `
     https://3scale-admin.3scale.lab.local:9443

   # Google Chrome
   & "$env:ProgramFiles\Google\Chrome\Application\chrome.exe" `
     --user-data-dir="$env:LOCALAPPDATA\3scale-lab-browser-chrome" `
     --host-resolver-rules="MAP *.3scale.lab.local 127.0.0.1" `
     https://3scale-admin.3scale.lab.local:9443
   ```

   **Linux**:

   ```bash
   google-chrome --user-data-dir="$HOME/.3scale-lab-browser" \
     --host-resolver-rules="MAP *.3scale.lab.local 127.0.0.1" https://3scale-admin.3scale.lab.local:9443
   ```

   **macOS**:

   ```bash
   open -na "Google Chrome" --args --user-data-dir="$HOME/.3scale-lab-browser" \
     --host-resolver-rules="MAP *.3scale.lab.local 127.0.0.1" https://3scale-admin.3scale.lab.local:9443
   ```

3. Accept the certificate warning once per host name (self-signed): **Advanced** → **Continue to
   3scale-admin.3scale.lab.local (unsafe)**. Repeat for `master.` and the other names you open.
4. Log in with the users from `./access.sh creds`.

In that window every `*.3scale.lab.local` name works: the admin, master and developer portals and
the APIcast hosts of your products (`https://<product>-3scale-apicast-staging.3scale.lab.local:9443/...`).
Open Argo CD, Vault and Gitea in tabs of the same window if you like.

Good to know:

- **Close every window of that profile before starting it again.** If the profile is already open,
  the command only adds a window to it and the new arguments are ignored.
- **Desktop shortcut** (Windows): right-click the desktop → *New* → *Shortcut*, and use as target:

  ```
  "C:\Program Files (x86)\Microsoft\Edge\Application\msedge.exe" --user-data-dir="%LOCALAPPDATA%\3scale-lab-browser" --host-resolver-rules="MAP *.3scale.lab.local 127.0.0.1" https://3scale-admin.3scale.lab.local:9443
  ```

- If you changed `WILDCARD_DOMAIN` or `PORT_3SCALE_HTTPS` in `config.env`, use your values in the rule
  and the URL. `./access.sh info` prints the commands with the values of your lab.
- Firefox has no equivalent option; use Edge or Chrome for the 3scale portals.
- Delete the profile folder (`%LOCALAPPDATA%\3scale-lab-browser`) to forget the lab's cookies and
  accepted certificates.

### Other ways

**Hosts file** (needs administrator rights): `C:\Windows\System32\drivers\etc\hosts` on Windows,
`/etc/hosts` on Linux/macOS. Hosts files have no wildcards, so list every name you use, including each
product's APIcast hosts:

```
127.0.0.1 3scale-admin.3scale.lab.local master.3scale.lab.local 3scale.3scale.lab.local
127.0.0.1 echo-api-3scale-apicast-staging.3scale.lab.local echo-api-3scale-apicast-production.3scale.lab.local
```

**curl** needs neither, thanks to `--resolve`:

```bash
curl -k --resolve 3scale-admin.3scale.lab.local:9443:127.0.0.1 https://3scale-admin.3scale.lab.local:9443/p/login
# Windows PowerShell: curl.exe with the same arguments
```

Ports below 1024 (`PORT_3SCALE_HTTPS=443`, so the URLs need no port) only work as root or with a
lowered `net.ipv4.ip_unprivileged_port_start`.

## Credentials and information

Nothing secret is printed unless you ask for it:

```bash
./access.sh info     # URLs, host names, kubeconfig, browser setup: no secrets
./access.sh creds    # 3scale admin + master users and tokens, Argo CD admin, Vault root token,
                     # Gitea user/password/token, Keycloak admin, sample application key
./access.sh status   # port-forwards and Gitea
./access.sh stop     # stop the port-forwards
eval "$(./access.sh env)"   # KUBECONFIG and the pinned tools for this shell
```

Where things come from:

| Secret | Generated by | Stored in |
|---|---|---|
| 3scale admin/master users, passwords, access tokens | the 3scale operator | Secret `threescale/system-seed` |
| MySQL, MinIO, Vault root token, Gitea admin password, Keycloak admin password | `01-dependencies.sh` (`openssl rand`) | `$LAB_STATE_DIR/secrets.env` (600) and cluster Secrets |
| Secret of the client `3scale-zync` in realm `lab` | `02-deploy-3scale.sh` | `secrets.env` (`KEYCLOAK_LAB_ZYNC_SECRET`), Secret `demo/echo-oidc-issuer` |
| Gitea API token | `01-dependencies.sh` | `$LAB_STATE_DIR/gitea-token` (600), Secret `argocd/gitea-repo-creds` |
| Argo CD admin password | Argo CD | Secret `argocd/argocd-initial-admin-secret` |
| Sample application key, sample user password | `02-deploy-3scale.sh` | Secrets `demo/echo-api-app-keys`, `demo/echo-api-dev-password` |

`$LAB_STATE_DIR` defaults to `~/.local/state/3scale-kind-lab/<cluster name>` (mode 700). It also holds
the kubeconfig, the self-signed certificate, downloads, the operator source and the logs. The
repository never contains secrets (see `.gitignore`).

## Windows and WSL2 notes

- Run the scripts **inside WSL2** (Ubuntu), as a normal user who can use Docker (in the `docker` group;
  check with `docker ps`). Root also works. Docker can be Docker Engine installed in WSL or Docker
  Desktop with *Settings > Resources > WSL integration* enabled for your distribution.
- Clone the repository into the **Linux file system** (`~/3scale-kind-lab`), not under `/mnt/c`: it is
  faster, and file modes (the 600/700 of the state files) are enforced there. Keep LF line endings
  (`.gitattributes` does this; if a script complains about CRLF, set `git config --global core.autocrlf input` and clone again).
- **Memory**: WSL2 gets 50% of the RAM by default. On a 16 GB laptop set in `%UserProfile%\.wslconfig`:

  ```ini
  [wsl2]
  memory=12GB
  ```

  then `wsl --shutdown` and start WSL again.
- **Ports**: WSL2 forwards `127.0.0.1` ports to Windows (default `localhostForwarding=true`, also in
  mirrored networking mode), so `https://127.0.0.1:8443` etc. open in the Windows browser.
  The port-forwards keep running while the WSL VM runs; after `wsl --shutdown` run `./access.sh start` again.
- From PowerShell you can drive the lab without opening a WSL shell, for example
  `wsl -e bash -lc "cd ~/3scale-kind-lab && ./access.sh start"`, and test with
  `curl.exe -k --resolve 3scale-admin.3scale.lab.local:9443:127.0.0.1 https://3scale-admin.3scale.lab.local:9443/p/login`.
- Inotify: with several kind clusters raise the limits (`sudo sysctl fs.inotify.max_user_instances=512`).

## Configuration

Defaults live in [`config.env`](config.env); an environment variable with the same name wins. Use the
same values for all scripts of one lab.

| Variable | Default | Meaning |
|---|---|---|
| `CLUSTER_NAME` | `3scale-lab` | kind cluster (node container `<name>-control-plane`) |
| `WILDCARD_DOMAIN` | `3scale.lab.local` | APIManager wildcard domain |
| `LAB_STATE_DIR` | `~/.local/state/3scale-kind-lab/<cluster>` | state: kubeconfig, passwords, certificate, logs |
| `LAB_BIN_DIR` | `./bin` | pinned tools |
| `GITEA_CONTAINER` | `<cluster>-gitea` | Gitea container name (also its host name inside the cluster) |
| `GITEA_HTTP_PORT` | `3000` | Gitea on `127.0.0.1:<port>` |
| `GITEA_ADMIN_USER`, `GITEA_SAMPLE_REPO` | `lab-admin`, `demo-gitops` | Gitea user and sample repository |
| `PORT_3SCALE_HTTPS`, `PORT_ARGOCD`, `PORT_VAULT`, `PORT_KEYCLOAK` | `9443`, `8443`, `8200`, `8180` | local ports of `./access.sh start` |
| `KEYCLOAK` | `1` | deploy Keycloak and validate OIDC (`0`: leave it out) |
| `DEMO_NAMESPACE` | `demo` | namespace of the validation samples |
| `CR_NAMESPACES` | `demo` | namespaces that get `threescale-provider-account` |
| `ARGOCD_3SCALE_HEALTH_CHECKS` | `1` | install the Argo CD health checks |
| `MIN_FREE_MEMORY_GIB`, `MIN_CPUS`, `MIN_FREE_DISK_GIB`, `SKIP_PREFLIGHT` | `8`, `4`, `20`, `0` | preflight |
| `TIMEOUT_APIMANAGER`, `TIMEOUT_ROLLOUT` | `1800`, `600` | seconds |
| `SKIP_VALIDATION`, `REBUILD_OPERATOR` | `0` | script 2 switches |

Two labs side by side: `CLUSTER_NAME=lab2 GITEA_HTTP_PORT=3001 PORT_3SCALE_HTTPS=9444 PORT_ARGOCD=8444 PORT_VAULT=8201 ./01-dependencies.sh` (and the same variables for the other scripts).

## Using the lab

Short version (details and examples in [docs/usage.md](docs/usage.md)):

- **Your own 3scale objects**: apply capability CRs (Backend, Product, DeveloperAccount, Application,
  ...) in `demo`, or add a namespace with `CR_NAMESPACES="demo team-a" SKIP_VALIDATION=1 ./02-deploy-3scale.sh`.
  `manifests/samples/` and `examples/product-in-own-namespace.yaml` are templates.
- **GitOps**: push manifests to `http://127.0.0.1:3000/lab-admin/demo-gitops.git` and point an Argo CD
  Application at it (`examples/argocd-application.yaml`); inside the cluster the URL is
  `http://3scale-lab-gitea:3000/lab-admin/demo-gitops.git`.
- **Secrets**: write to Vault (`secret/...`) and read them with an ExternalSecret through the
  `ClusterSecretStore` `vault` (`examples/external-secret.yaml`).
- **Argo CD health checks** for the 3scale CRDs: `extras/argocd-3scale-health-checks.yaml`.

## Versions

All versions are pinned in [`versions.env`](versions.env) (tools with SHA-256 checksums, images by
digest where the upstream tag moves).

| Component | Version | Source / notes |
|---|---|---|
| kind | v0.33.0 | github.com/kubernetes-sigs/kind, sha256 verified |
| Kubernetes node | `kindest/node:v1.37.0` | by digest |
| kubectl | v1.37.3 | dl.k8s.io, sha256 verified |
| Helm | v4.3.2 | get.helm.sh, sha256 verified |
| jq | 1.8.2 | github.com/jqlang/jq, sha256 verified |
| Argo CD | v3.6.3 | upstream `manifests/install.yaml` (sha256 verified): `quay.io/argoproj/argocd:v3.6.3`, `redis:8.10.1-alpine`, `dex:v2.46.0` |
| External Secrets Operator | chart 2.13.0 (app v2.13.0) | chart sha256 verified, `ghcr.io/external-secrets/external-secrets` |
| Vault | chart 0.34.1, `hashicorp/vault:2.0.4` | chart sha256 verified; dev mode |
| Gitea | 1.24.7 | `docker.io/gitea/gitea:1.24.7`, by digest |
| Keycloak | 26.8.2 | `quay.io/keycloak/keycloak:26.8.2`, by digest; dev mode (`start-dev`, H2 on a volume) |
| 3scale operator | `3scale-2.16.4-GA` (commit `a588e8cd4f90`) | github.com/3scale/3scale-operator, built locally |
| system (porta) | `quay.io/3scale/porta:3scale-2.16-stable` | moving tag, pinned by digest `sha256:41047078b56c...` |
| backend (apisonator) | `quay.io/3scale/apisonator:3scale-2.16-stable` | moving tag, digest `sha256:4d17863a5bcc...` |
| APIcast | `quay.io/3scale/apicast:3scale-2.16-stable` | moving tag, digest `sha256:cdb86c626127...` |
| zync | `quay.io/3scale/zync:3scale-2.16.4-GA` | digest `sha256:d5c1fff1a3ff...` |
| searchd | `quay.io/3scale/searchd:latest` | moving tag (no 2.16 tag published), digest `sha256:31cad47ab79b...` (re-pinned 2026-12-05: quay.io deleted the previous digest when `latest` moved; `01-dependencies.sh` checks every pinned image) |
| memcached | `mirror.gcr.io/library/memcached:1.5` | operator default, by digest |
| zync database | `quay.io/sclorg/postgresql-15-c8s:20240731-b455357` | operator default, by digest |
| system database | `quay.io/sclorg/mysql-80-c9s:20260701` (MySQL 8.0) | by digest |
| backend / system Redis | `quay.io/fedora/redis-7:20250108` | by digest |
| S3 (MinIO) | `docker.io/bitnamilegacy/minio:2025.7.23-debian-12-r5` | frozen legacy build, by digest |
| lab-router | `mirror.gcr.io/library/nginx:1.29-alpine` | by digest |
| route-admitter, toolbox | `docker.io/alpine/k8s:1.37.3` | kubectl + jq + curl, by digest |
| sample upstream | `registry.k8s.io/e2e-test-images/agnhost:2.53` | `netexec`, by digest |
| Route CRD | openshift/api commit `a9b3f04d` | vendored, Apache-2.0 |

Operator build inputs not pinned by digest: the base images named in the upstream Dockerfile
(`mirror.gcr.io/library/golang:1.22.8`, `gcr.io/distroless/static:nonroot`) and Go modules
(pinned by the tag's `go.sum`).

## Teardown

```bash
./teardown.sh            # stops the port-forwards, deletes the kind cluster, the Gitea container
                         # and its data volume; keeps the state directory (passwords are reused)
PURGE=1 ./teardown.sh    # also removes the state directory, the operator image and ./bin
./teardown.sh -y         # no confirmation prompt
```

The shared Docker network `kind` is removed only when no container uses it any more. Docker's build
cache (Go base image, modules) is left alone: `docker builder prune` frees it.

## Project layout

```
01-dependencies.sh          step 1: tools, cluster, platform, 3scale dependencies, OpenShift stand-ins
02-deploy-3scale.sh         step 2: operator, APIManager, validation, summary
access.sh                   port-forwards, info, credentials (on request), shell env
teardown.sh                 remove the lab (PURGE=1: everything)
config.env                  settings (environment variables win)
versions.env                pinned versions, checksums, image digests
lib/common.sh               shared helpers (logging, rendering, secrets handling, keycloak_api, keycloak_realm)
manifests/platform/         ClusterSecretStore for Vault
manifests/keycloak/         Keycloak (namespace, volume, Deployment, Service)
manifests/openshift/        Route CRD (vendored), stub CRDs
manifests/threescale/       namespaces, databases + MinIO, lab-router + route-admitter, APIManager, toolbox
manifests/operator/         operator Deployment, RBAC generated from the release tag
manifests/samples/          validation samples: echo-api Backend/Product/Account/User/Application/Auth/Promote,
                            echo-oidc Product + Application (Keycloak)
manifests/selfcheck/        Vault/External Secrets and Gitea/Argo CD self-check
extras/                     Argo CD health checks for the 3scale capability CRDs
examples/                   generic examples (ExternalSecret, Argo CD Application, Product in another namespace)
docs/                       usage, OpenShift adaptations and operator behaviours, troubleshooting
VERSION, CHANGELOG.md       current release and release notes (see Versioning and branches)
```

## Versioning and branches

Releases follow [Semantic Versioning](https://semver.org/) (`MAJOR.MINOR.PATCH`): the current version is in
[`VERSION`](VERSION), and every release is an annotated tag `vX.Y.Z` with its notes in
[`CHANGELOG.md`](CHANGELOG.md) ([Keep a Changelog](https://keepachangelog.com/) format).

| Branch | Purpose |
|---|---|
| `main` | Released code only; every merge into it is tagged `vX.Y.Z` |
| `feature/<topic>` | New work, cut from `main` (for example `feature/keycloak-oidc`) |
| `fix/<topic>` | Bug fixes, cut from `main`; released as a patch version |
| `release/vX.Y.Z` | Cut from the finished feature or fix branch: bumps `VERSION`, adds the `CHANGELOG.md` entry, then merged into `main` with a merge commit and tagged |

Commit messages use [Conventional Commits](https://www.conventionalcommits.org/) (`feat:`, `fix:`,
`docs:`, `chore:`), which map to the changelog sections. A release is merged only after a fresh lab
(`PURGE=1 ./teardown.sh -y`, then `01` and `02`) passes all validation checks.

## License

Licensed under the [Apache License, Version 2.0](LICENSE).

Third-party content: the Route CRD (openshift/api) and the operator RBAC derived from
3scale-operator are Apache-2.0. Images and tools are pulled from their upstream projects under their
own licenses.
