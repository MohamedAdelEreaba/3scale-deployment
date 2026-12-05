# Running the 3scale operator 2.16 on plain Kubernetes

The 3scale operator and the APIManager are built for OpenShift and installed through OLM. This lab
runs the **unmodified upstream operator** (built from the release tag) on kind. This page lists what
is different from OpenShift, why, and what the lab puts in place instead. Everything here is lab
scaffolding: none of it is needed, or wanted, on a real OpenShift cluster.

## Adaptations

| On kind / plain Kubernetes | Why it matters | What the lab does | Where |
|---|---|---|---|
| No OLM | The operator normally waits for its OLM Subscription and a requirements ConfigMap before it reconciles | `PREFLIGHT_CHECKS_BYPASS=true` on the operator Deployment | `manifests/operator/operator.yaml` |
| No OLM-generated RBAC | OLM turns the CSV permissions into Roles/ClusterRoles | One ClusterRole generated from the tag's `config/rbac/role.yaml` (ClusterRole + namespaced Role) and `leader_election_role.yaml`, bound to the operator's ServiceAccount: what OLM does for an AllNamespaces install | `manifests/operator/rbac.yaml` |
| No published 2.16 operator image outside registry.redhat.io | quay.io/3scale only carries development builds of the operator | `docker build` of tag `3scale-2.16.4-GA` with the repository's own Dockerfile (Go toolchain inside Docker), commit verified, `kind load` | `02-deploy-3scale.sh` step 2 |
| CSV image defaults are `:latest` | Not reproducible | `RELATED_IMAGE_*` on the operator and the images in the APIManager spec are pinned by digest | `versions.env` |
| No `route.openshift.io` API | The APIManager and WebConsole controllers watch Routes; the operator creates the `backend` Route and zync creates the system and APIcast Routes | Route CRD vendored from openshift/api | `manifests/openshift/route.openshift.io_routes.crd.yaml` |
| No `apps.openshift.io` DeploymentConfig, `config.openshift.io` ClusterVersion, `image.openshift.io` ImageStream APIs | The 2.15 -> 2.16 DeploymentConfig migration, the OpenShift version lookup and the 2.14 ImageStream cleanup run on every reconcile; "no matches for kind" aborts the reconcile | Stub CRDs with no objects, so GETs return NotFound and LISTs return empty | `manifests/openshift/stub-crds.yaml` |
| No router admits Routes | The APIManager is only `Available` when its default Routes report `Admitted=True` | `route-admitter` sets the admitted status on every Route in `threescale` | `manifests/threescale/lab-router.yaml` |
| No router serves Routes | Porta (system) routes tenants by `Host`, APIcast routes products by `Host` | `lab-router` (nginx) proxies by host name to the right Service, and CoreDNS rewrites `*.<wildcard domain>` to it | `manifests/threescale/lab-router.yaml`, CoreDNS block `# 3scale-kind-lab` |
| Porta runs with `FORCE_SSL=true` | Without TLS termination, porta redirects every http request to https | `lab-router` terminates TLS (self-signed) and always sends `X-Forwarded-Proto: https`, like the OpenShift router for edge Routes; it also forwards the client's `Host:port` in `X-Forwarded-Host` so redirects work through a port-forward | same |
| 3scale 2.16 refuses internal databases | The system database, system Redis and backend Redis must be external | MySQL 8.0 and two Redis 7 Deployments; `externalComponents` all `true` | `manifests/threescale/dependencies.yaml` |
| No ReadWriteMany volumes | System file storage needs RWX or S3 | S3 file storage (`simpleStorageService`) on MinIO, path-style, http | same, Secret `s3-filestorage` |
| Default requests ~4.2 GiB, limits ~9.7 GiB | Too much for a laptop | `resourceRequirementsEnabled: false`, one replica of everything, monitoring and PodDisruptionBudgets off | `manifests/threescale/apimanager.yaml` |

The operator is **cluster scoped** (`WATCH_NAMESPACE=""`): it reconciles the APIManager in
`threescale` and capability CRs in any namespace. Capability CRs find their tenant through the
`threescale-provider-account` Secret in their namespace (created by `02-deploy-3scale.sh` for every
namespace in `CR_NAMESPACES`).

## How host names resolve

```
 pod / port-forward ──► lab-router (nginx, :80 and :443) ──► Service by Host
                         master.<domain>                ──► system-master:3000
                         backend-3scale.<domain>        ──► backend-listener:3000
                         *-apicast-staging.<domain>     ──► apicast-staging:8080
                         *-apicast-production.<domain>  ──► apicast-production:8080
                         keycloak.<domain>              ──► keycloak.keycloak:8080 (OIDC issuer)
                         *-admin.<domain>               ──► system-provider:3000
                         anything else                  ──► system-developer:3000
```

Inside the cluster CoreDNS answers every `*.<domain>` name with the lab-router Service address
(`rewrite ... answer auto`, so clients see the name they asked for). That is why the operator, Argo
CD hooks or any pod can use `http://3scale-admin.<domain>` (the `adminURL` of the provider Secret).
From the laptop, `./access.sh start` forwards a local port to lab-router; the browser needs the names
mapped to 127.0.0.1 (README, "Browser access").

The same block makes CoreDNS answer **NXDOMAIN itself** for `<name>.cluster.local.<anything>` and
`<name>.<domain>.<anything>` (a `template` rule). Pods resolve with `ndots:5`, so a name such as
`keycloak.3scale.lab.local` is first tried with every search domain, the last one being the host's
(`<name>.<host search domain>`), which CoreDNS forwards to the host resolver. A corporate resolver sometimes
answers such a name NOERROR without an address; the musl resolver of alpine images then stops and reports
the real name as unresolvable (`curl: (6) Could not resolve host ... answer with no data`). Observed in the
lab as about 1 failed lookup in 50 at times, in the toolbox pod and the route-admitter. On OpenShift the
nodes' search domains differ; nothing of this is needed there.

## Operator behaviours worth knowing

Found while building this lab against the real 2.16.4 operator:

- **ApplicationAuth must not be applied before its Application has a 3scale ID.** Applied together,
  the ApplicationAuth can reconcile first, skip the key update (application ID not yet known), still
  report `Ready=True`, and never run again (it is one-shot): 3scale keeps its own generated key. The
  validation applies it after the Application is Ready; with Argo CD use a later sync wave plus the
  health checks in `extras/`.
- **ApplicationAuth is one-shot.** Changing the key in its Secret later does not change 3scale.
  After it runs, the operator writes `ApplicationID` and `ApplicationKey` back into the Secret (empty
  for a user_key product without `generateSecret`).
- **ProxyConfigPromote is one-shot.** A second promote without a Product change ends `Failed`
  ("cannot promote to production as no product changes detected") with equal
  `latestStagingVersion`/`latestProductionVersion`; the Argo CD health check treats that as Healthy.
- **A policy's `configurationRef` Secret is read when the Product reconciles**; changing only the
  Secret does not update 3scale until the Product changes.
- **Deleting a Product or Backend CR deletes it in 3scale, but 3scale only soft-deletes it** and keeps
  the system name reserved for a while (minutes to half an hour, until a background job purges it).
  Re-creating one with the same `systemName` in that window fails with `system_name has already been
  taken`; the operator retries.
- **An admin DeveloperUser cannot be deleted on its own** (3scale: "Can't delete last admin"); delete it
  together with its DeveloperAccount.
- Deleting an ActiveDoc CR leaves the ActiveDoc in 3scale. ActiveDoc `systemName` must match
  `^[a-z0-9]+$`. Two ActiveDoc CRs with the same `systemName` share one 3scale ActiveDoc.
- APIcast **production** loads its configuration at start and then every 300 s
  (`APICAST_CONFIGURATION_CACHE`, set by the operator); staging loads it on every request. A
  promotion therefore reaches production within about 5 minutes.
- Creating a DeveloperAccount through the CR also runs 3scale's default signup, which may create an
  extra application on the seeded default product for the new account.
- **Every Application gets an ownerReference to its DeveloperAccount** (the DeveloperUser too). Argo CD
  prunes only objects without owners, so an Application removed from Git stays in the cluster and in
  3scale; deleting the DeveloperAccount takes its Applications with it (garbage collection).
- **OIDC: zync creates one Keycloak client per application** (client ID and secret = the application's),
  with `fullScopeAllowed: false`, using the client in the Product's issuer endpoint
  (`<client>:<secret>@<host>/realms/<realm>`, needs `realm-management` `manage-clients`). zync checks TLS
  against its image's CA bundle; the operator 2.16 has no setting for another CA and reverts volumes
  added to `zync-que`. Keycloak 17+ paths (`/realms/...`, no `/auth`) work.
- **APIcast 2.16 requires an `aud` claim** in OIDC tokens and answers `403 Authentication failed`
  without one (the reason is logged only at debug level). With zync's `fullScopeAllowed: false` clients,
  Keycloak's usual `aud: account` is missing: add an Audience mapper as a realm default client scope
  (`keycloak_realm` in `lib/common.sh` does). APIcast takes the client ID from `azp`
  (`jwtClaimWithClientID`), so the `aud` value itself is not checked.

## Updating the operator version

1. Set `THREESCALE_OPERATOR_TAG` and `THREESCALE_OPERATOR_COMMIT` (`git ls-remote
   https://github.com/3scale/3scale-operator refs/tags/<tag>`) in `versions.env`.
2. Regenerate `manifests/operator/rbac.yaml` from the new tag's `config/rbac/role.yaml` and
   `config/rbac/leader_election_role.yaml` (all `rules` of the ClusterRole and Roles in one
   ClusterRole).
3. Check the component images (`RELATED_IMAGE_*` in the tag's `bundle/manifests/*.clusterserviceversion.yaml`)
   and update the `IMG_*` digests.
4. Check that no new OpenShift API is read unconditionally (operator log: `no matches for kind`).
