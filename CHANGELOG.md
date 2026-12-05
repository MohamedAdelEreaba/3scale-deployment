# Changelog

All notable changes to this project are documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

## [1.1.0] - 2026-12-05

Keycloak joins the stack: OIDC Products work end to end on the lab (3scale, zync, APIcast, Keycloak).

### Added

- **Keycloak 26.8.2** (step 9/9 of `01-dependencies.sh`): dev mode with its data on a PVC, namespace
  `keycloak`, reachable in the cluster as `http://keycloak.3scale.lab.local` through the lab-router.
  `KEYCLOAK` (default `1`) and `PORT_KEYCLOAK` (default `8180`) in `config.env`; image pinned in
  `versions.env`. 01 checks OIDC discovery through the lab-router and the admin API.
- **`lib/common.sh` helpers**: `keycloak_api` (Keycloak admin REST from inside the cluster, password and
  bodies on stdin) and `keycloak_realm REALM ZYNC_SECRET` (a realm with the confidential client
  `3scale-zync` that zync uses, and the default client scope `3scale-audience`).
- **OIDC validation in `02-deploy-3scale.sh`** with the sample Product `echo-oidc`
  (`manifests/samples/echo-oidc.yaml`): zync creates the Keycloak client of the application; on the
  staging gateway a Keycloak token of the application is accepted (200), while no token, a forged
  signature and a valid token of a client 3scale does not know are refused (403).
- **`access.sh`**: Keycloak port-forward (`http://127.0.0.1:8180/admin/`), URLs, and the Keycloak
  credentials in `./access.sh creds`.
- **Image preflight**: `01-dependencies.sh` checks that every pinned image digest (and the kind node
  image) still resolves in its registry, and stops with a pointer to `versions.env` if one is gone.
- **Docs**: README section "Keycloak and OIDC Products" (roles, the audience scope, why http,
  hand-test commands), OIDC in `docs/usage.md`, Keycloak rows in `docs/troubleshooting.md`, zync and
  APIcast OIDC behaviours in `docs/openshift-adaptations.md`.
- This changelog, `VERSION`, and the "Versioning and branches" section of the README.

### Changed

- `01-dependencies.sh` has 9 steps (was 8); `02-deploy-3scale.sh` validates OIDC when `KEYCLOAK=1`.
- Memory: the lab needs about 7 GiB with Keycloak (the Keycloak pod uses about 0.95 GiB).
- searchd image re-pinned to the current `quay.io/3scale/searchd:latest` digest
  (`sha256:31cad47ab79b...`).

### Fixed

- **CoreDNS search-list lookups**: pods resolve with `ndots:5`, so `<name>.svc.cluster.local` was also
  tried as `<name>.svc.cluster.local.<host search domain>` and forwarded to the host resolver. A
  corporate resolver sometimes answered those without data, and musl (alpine) resolvers then gave up
  on the real name (`Could not resolve host ... answer with no data`, about 1 lookup in 50 at times).
  CoreDNS now answers those variants NXDOMAIN itself.
- **Fresh installs failed on searchd** (`ErrImagePull ... not found`, APIManager never Available):
  quay.io deleted the previously pinned `searchd:latest` digest when the tag moved on 2026-12-03.

### Findings on real 3scale 2.16

- APIcast 2.16 refuses JWTs without an `aud` claim (403; the reason, `'aud' claim is required`, is
  logged only at debug level). The clients zync creates have `fullScopeAllowed: false`, so Keycloak
  adds no `aud`; the realm's default client scope `3scale-audience` (Audience mapper, `aud: apicast`)
  fixes it. APIcast identifies the client through `azp`; the value of `aud` is not checked.
- zync verifies the issuer's TLS certificate against its image's CA bundle, and the operator offers no
  option to add a CA, so the lab's Keycloak is served over http.
- Suspending an application in 3scale makes zync disable its Keycloak client: earlier tokens are
  refused by the gateway, and Keycloak issues no new token (`invalid_client`).

### Tested

On a fresh WSL2 kind cluster (all clusters deleted, `PURGE=1 ./teardown.sh`, clean clone), 2026-12-05:

- `01-dependencies.sh`: all steps ok, pinned images resolve.
- `02-deploy-3scale.sh`: all 44 checks passed (3scale CRs, APIcast, Vault and External Secrets,
  Argo CD from Gitea, and the new Keycloak / zync / APIcast OIDC checks).
- The `threescale-crs` Helm chart's end-to-end suite on this lab (real 3scale 2.16, operator 2.16.4,
  Argo CD, External Secrets, Keycloak): **11 of 11 scenarios passed** in 28 minutes
  (greenfield sync of 149 CRs in 320 s with the 5 OIDC Products on their Keycloak realms; re-sync; key
  rotation with 0 of 63 calls rejected; fail-closed on a missing Vault entry; operator down; 3scale
  unreachable; ActiveDoc edit; API removal; Argo CD Application deleted and re-created; operator
  check; and OIDC end to end: zync created the Keycloak clients in 1 s, each in its own realm, the
  application's token accepted, other tokens refused, and after a suspend from Git the tokens were
  refused within 1 s and Keycloak issued no new token).

## [1.0.0] - 2026-12-01

First release: a complete community 3scale API Management 2.16 lab on kind, in two commands.

### Added

- `01-dependencies.sh`: pinned CLI tools, the kind cluster, Argo CD, HashiCorp Vault (dev mode) with
  External Secrets Operator, Gitea, the 3scale dependencies (MySQL 8, Redis, MinIO) and OpenShift
  stand-ins (Route CRD, stub CRDs, route-admitter, lab-router, CoreDNS rewrite for `*.3scale.lab.local`).
- `02-deploy-3scale.sh`: the upstream 3scale operator built from the `3scale-2.16.4-GA` tag (no OLM),
  an APIManager with both APIcast gateways, sample CRs, and an end-to-end validation (3scale CRs,
  APIcast calls, Vault to External Secrets, Argo CD from Gitea).
- `access.sh` (port-forwards, URLs, credentials, browser access without editing the hosts file) and
  `teardown.sh` (`PURGE=1` removes everything).
- Documentation: README, usage, troubleshooting, OpenShift adaptations; Apache-2.0 license.

[Unreleased]: https://github.com/MohamedAdelEreaba/3scale-deployment/compare/v1.1.0...HEAD
[1.1.0]: https://github.com/MohamedAdelEreaba/3scale-deployment/compare/v1.0.0...v1.1.0
[1.0.0]: https://github.com/MohamedAdelEreaba/3scale-deployment/releases/tag/v1.0.0
