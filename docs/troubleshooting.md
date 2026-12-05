# Troubleshooting and known limitations

Every script logs to `$LAB_STATE_DIR/logs/` (default `~/.local/state/3scale-kind-lab/3scale-lab/logs/`).
Most problems are fixed by running the failed script again: both scripts repair what is missing.

```bash
eval "$(./access.sh env)"            # KUBECONFIG + pinned kubectl on PATH
kubectl get pods -A | grep -v Running
kubectl -n threescale get apimanager apimanager -o jsonpath='{.status.conditions}' | jq
kubectl -n 3scale-operator logs deploy/threescale-operator-controller-manager-v2 --tail=100
cat ~/.local/state/3scale-kind-lab/3scale-lab/validation-results.txt
```

## Common problems

| Symptom | Cause and fix |
|---|---|
| `cannot talk to Docker` | Docker is not running, or your user is not in the `docker` group: `sudo usermod -aG docker $USER`, then log out and in (WSL: `wsl --terminate <distro>`). Docker Desktop: enable *WSL integration* for your distribution. |
| `only N GiB memory available` | Give WSL more memory (`%UserProfile%\.wslconfig`: `[wsl2]` / `memory=12GB`, then `wsl --shutdown`), or stop other kind clusters. `SKIP_PREFLIGHT=1` continues anyway (expect evictions/OOM). |
| `scripts have Windows (CRLF) line endings` | The repository was cloned on Windows with `core.autocrlf=true`. Clone inside WSL, or `git config --global core.autocrlf input` and clone again. |
| `port ... is in use` | Change `GITEA_HTTP_PORT` / `PORT_*` (environment or `config.env`) and use the same values for every script. |
| Operator image build fails | Needs internet access to `mirror.gcr.io` (Go base image), `proxy.golang.org` and `gcr.io` (distroless). Behind a proxy, configure Docker's proxy settings. See `logs/operator-build.log`. |
| `pinned image digests no longer exist upstream` (01 preflight), or `ErrImagePull ... not found` | The registry deleted a pinned digest when its moving tag moved (happened to `searchd:latest`). Look up the tag's current digest, e.g. `docker buildx imagetools inspect quay.io/3scale/searchd:latest` or `curl -s 'https://quay.io/api/v1/repository/3scale/searchd/tag/?specificTag=latest' \| jq -r '.tags[0].manifest_digest'`, set it in `versions.env` (or export `IMG_SEARCHD=...`), and run the scripts again. |
| `ImagePullBackOff` | Registry or rate-limit problem (Docker Hub: MinIO, Gitea, Vault images). Wait and run the script again; check `kubectl describe pod`. |
| APIManager not Available after 30 min | Look at pods in `threescale`: `system-app` waits for MySQL and `system-app-pre` (database seeding); `zync-que` creates the Routes. `TIMEOUT_APIMANAGER=3600` for slow machines. |
| `too many open files` in pod logs | Raise inotify limits: `sudo sysctl fs.inotify.max_user_watches=524288 fs.inotify.max_user_instances=512` (persist in `/etc/sysctl.d/`). |
| Vault / ExternalSecret check fails after a restart | Vault runs in dev mode (in memory). After the pod restarts its data and configuration are gone: run `./01-dependencies.sh` again (reconfigures it) and write your secrets again. |
| Browser: 3scale name does not resolve | The browser does not use the hosts entry / resolver rule: see README "Browser access". `curl -k --resolve 3scale-admin.3scale.lab.local:9443:127.0.0.1 https://3scale-admin.3scale.lab.local:9443/p/login` tests the forward without the browser. |
| Browser: certificate warning | Expected: the lab-router certificate is self-signed (`$LAB_STATE_DIR/router-tls/tls.crt`). Accept it, or import it as trusted in the dedicated browser profile. Always use `https://` for the 3scale names: porta forces https and sends HSTS. |
| Portal redirects lose the port | Use the host names (not `127.0.0.1`) so the lab-router can route; it forwards `Host:port`, and porta builds its redirects from it (verified: login redirects to `https://3scale-admin.<domain>:<port>/p/admin`). |
| `Could not resolve host` / `answer with no data` from time to time in a pod, for a name that resolves the next time | The search-list variant of the name went to the host's resolver, which answered without data (see docs/openshift-adaptations.md, CoreDNS). `./01-dependencies.sh` installs the CoreDNS rule that answers those variants itself; check `kubectl -n kube-system get cm coredns -o yaml` for the `template` block between the `# 3scale-kind-lab` markers. In your own scripts a trailing dot (`keycloak.keycloak.svc.cluster.local.`) skips the search list. |
| Port-forward stops | `./access.sh status`, then `./access.sh start` (it restarts stopped forwards). The forwards restart themselves after a pod restart; they end when WSL shuts down. |
| `Failed` / `system_name has already been taken` on a Backend or Product | 3scale soft-deletes and keeps the system name reserved for a while; use a new `systemName` or wait (see docs/openshift-adaptations.md). |
| Production APIcast still returns 404/403 after a promote | Production reloads its configuration every 5 minutes. |
| OIDC Product: every call `403 Authentication failed`, even with a fresh token | Most often the token has no `aud` claim: APIcast 2.16 requires one, and zync's clients (`fullScopeAllowed: false`) do not get Keycloak's usual `aud: account`. `keycloak_realm <realm> <zync secret>` adds the `3scale-audience` scope (also to clients that exist). To see the reason: `kubectl -n threescale patch apimanager apimanager --type merge -p '{"spec":{"apicast":{"stagingSpec":{"logLevel":"debug"}}}}'`, call staging again and look for `failed verification for token` in `kubectl -n threescale logs deploy/apicast-staging`; remove the setting afterwards. |
| OIDC: the application has no client in Keycloak | zync creates it asynchronously, usually within seconds. Check the issuer Secret (`http://3scale-zync:<secret>@keycloak.<domain>/realms/<realm>`), that the realm's `3scale-zync` client has a service account with `realm-management` `manage-clients`, and `kubectl -n threescale logs deploy/zync-que | grep -i keycloak`. The `PATCH .../routes` errors in that log are about OpenShift Routes and unrelated. |
| Keycloak: `admin API refuses user admin` | The bootstrap admin is created only when the database is empty. If `keycloak/keycloak-data` was created with another password: `kubectl -n keycloak delete deploy keycloak; kubectl -n keycloak delete pvc keycloak-data`, then `./01-dependencies.sh` (realms are lost; `02-deploy-3scale.sh` recreates `lab`). |
| Keycloak admin console redirects to a wrong address | Open it as `http://127.0.0.1:8180/admin/` after `./access.sh start` (that address is configured as the admin host name); the issuer of tokens stays `http://keycloak.<domain>`. |

## After a reboot or `wsl --shutdown`

The kind node and Gitea containers restart with Docker (Gitea has `--restart unless-stopped`; kind
nodes normally restart too). If not: `docker start 3scale-lab-control-plane 3scale-lab-gitea`. Then
run `./01-dependencies.sh` (reconfigures the in-memory Vault) and `./access.sh start`. 3scale keeps
its data (MySQL, Redis and MinIO use persistent volumes on the node).

## Known limitations

- **Lab only.** Vault runs in dev mode (in memory, root token, no TLS); Gitea and the Argo CD
  repository connection use plain HTTP; certificates are self-signed; nothing is highly available;
  resource requests are off. Do not put real secrets in it.
- **x86_64 only.** The 3scale 2.16 images (porta, apisonator, APIcast, zync) are published for amd64
  only. Apple-silicon / ARM machines would need emulation (`ALLOW_ARM64=1`, untested, slow).
- **macOS is not tested.** The scripts are written to be portable (bash 4+, `shasum` fallback,
  no `setsid` needed), but only Linux/WSL2 was validated.
- **Moving upstream tags.** The 3scale component images only have moving tags (`3scale-2.16-stable`,
  `searchd:latest`); the lab pins the digests it was validated with. If an upstream digest is
  garbage-collected (quay.io deletes the previous `searchd:latest` digest as soon as the tag moves),
  `01-dependencies.sh` stops in its preflight; update the `IMG_*` values in `versions.env`. The operator's Dockerfile uses
  base images by tag (`golang:1.22.8`, `distroless/static:nonroot`).
- **Bitnami legacy MinIO image.** MinIO no longer publishes container images; the lab uses the frozen
  `bitnamilegacy/minio` build. Any S3-compatible store works (Secret `s3-filestorage`).
- **No OpenShift features**: no Routes served by a real router (the lab-router is a host-based nginx
  proxy), no OLM, no monitoring (Prometheus/Grafana CRs are disabled), no `oc`.
- **The 3scale names only resolve inside the cluster** (CoreDNS) and on the laptop through the
  browser setup or hosts entries; there is no wildcard DNS for the laptop.
- **Keycloak over http, in dev mode.** zync cannot be made to trust the self-signed certificate (no CA
  setting in the operator 2.16, and it reverts volumes added to `zync-que`), so the issuer is
  `http://keycloak.<domain>`. Dev mode keeps its data in an H2 file on a volume; one replica.
- **APIManagerBackup/Restore** and the operator's OpenShift-only features were not exercised.
- **One tenant.** The lab uses the default tenant (`3scale`); more tenants can be created with the
  `Tenant` CR, their admin hosts `<tenant>-admin.<domain>` are routed by the lab-router as well.
