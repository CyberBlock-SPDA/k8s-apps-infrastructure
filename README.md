# k8s-apps-infrastructure

This repository deploys tenant application resources into `team-1`. The
`k8s-platform-root` repository owns the cluster, Flux and Agones controllers,
Agones CRDs, namespaces, tenant bootstrap, and namespace RBAC. The tenant
Flux `Kustomization` reconciles `deploy/prod`, which declares one OCI chart
source and one `apps-infra` HelmRelease, along with image automation.

The current platform bootstrap names its Flux resources `k8s-apps-infrastructure`
(GitRepository) and `team-1-infra` (Kustomization), rather than using the same
name for both. It targets `./deploy/prod` in namespace `team-1` and uses the
`team-1-deployer` ServiceAccount.

## Helm chart

`chart/` is the published umbrella chart. It contains the backend and client
web templates and has a local `game-streamer-fleet` subchart dependency aliased
as `gameStreamerFleet`. Flux continues to manage the entire umbrella chart
through the existing `apps-infra` HelmRelease; the subchart is not a separate
OCI artifact or HelmRelease.

Helm manages the Agones `Fleet` resource. Agones creates and manages the
individual GameServer pods; this chart does not create a Kubernetes Deployment
or Service for `game-streamer`.

The Fleet starts with one replica and uses the image
`ghcr.io/cyberblock-spda/game-streamer:main-N`. Its numerical Flux ImagePolicy
accepts only tags matching `main-<digits>` and ignores `sha-*` tags. The
existing backend and client-web image policies remain semver-based. The
ImageUpdateAutomation keeps using its existing `Setters` strategy to update
values under `deploy/prod`.

The game-streamer container's standalone defaults are TCP 7000 (signaling)
and UDP 8000 (WebRTC). In Agones mode its SDK reads the dynamically assigned
ports from GameServer status and binds the listeners to those port numbers.
Accordingly, the Fleet uses Agones `Passthrough` ports named `signaling` and
`webrtc`: Agones allocates the host and container ports dynamically so the
application binds the same ports clients reach. This is required by the
current game-streamer SDK integration; fixed `containerPort` values combined
with `Dynamic` would make the application listen on the wrong container port.
The demo-only TCP 7070 port is not exposed by the Fleet. The agent reports
readiness through the Agones SDK and sends health heartbeats every two seconds;
the Fleet health grace period is set to 65 seconds for application startup.
No Kubernetes HTTP probe replaces the SDK health lifecycle.

## Namespace prerequisites

Create these resources in `team-1` outside this repository. Never commit
credential-bearing Secret manifests.

* `ghcr-read` — Docker registry Secret for pulling the private GHCR image and
  reading the private OCI chart.
* `game-streamer-auth` with key `public-key-base64` — the session JWT
  verification public key.
* `game-streamer-tls` with `tls.crt` and `tls.key` — signaling TLS material.
* `game-streamer-web` ConfigMap with key `origin` — the allowed browser origin.
* `apps-infra-git-write` — SSH write credentials used by ImageUpdateAutomation.

For example, provision credentials out of band using approved secret storage:

```sh
kubectl -n team-1 create secret docker-registry ghcr-read \
  --docker-server=ghcr.io \
  --docker-username="$GHCR_USERNAME" \
  --docker-password="$GHCR_TOKEN"

kubectl -n team-1 create secret generic game-streamer-auth \
  --from-literal=public-key-base64="$SESSION_PUBLIC_KEY"
kubectl -n team-1 create secret tls game-streamer-tls \
  --cert="$GAME_STREAMER_TLS_CERT" \
  --key="$GAME_STREAMER_TLS_KEY"
kubectl -n team-1 create configmap game-streamer-web \
  --from-literal=origin="$GAME_STREAMER_ORIGIN"

kubectl -n team-1 create secret generic apps-infra-git-write \
  --from-file=identity="$FLUX_GIT_WRITE_KEY" \
  --from-file=known_hosts="$FLUX_GIT_KNOWN_HOSTS"
```

The write key must be restricted to this repository and its `main` branch
policy approved by the repository administrator. The HelmRelease continues to
use `team-1-deployer`; cluster-scoped permissions and Agones installation are
not managed here.

## Package and publish

The OCI chart source remains
`oci://ghcr.io/cyberblock-spda/k8s-apps-infrastructure`. Publish the umbrella
chart after changing its templates or values:

```sh
helm dependency update chart
helm lint chart
helm template apps-infra chart
helm package chart
helm push k8s-apps-infrastructure-0.2.0.tgz \
  oci://ghcr.io/cyberblock-spda
```

The chart version is `0.2.0`; it is independent of the application image tag.
The existing OCIRepository selects chart versions in `>=0.1.0 <2.0.0`.

## Verify reconciliation

```sh
kustomize build deploy/prod
flux get sources oci -n team-1
flux get helmreleases -n team-1
flux get image repository -n team-1
flux get image policy -n team-1
flux get image update -n team-1
kubectl -n team-1 get fleets.agones.dev
kubectl -n team-1 describe fleet doom-fleet
```

Use `helm template apps-infra chart` to inspect rendered resources locally.
Cluster deployment and runtime networking must be verified against the
installed Agones version and the target cluster.
