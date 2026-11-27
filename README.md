# k8s-apps-infrastructure

This repository deploys the Cloud Gaming application and its namespace-scoped
observability stack into `team-1`. The platform repository owns Flux, Agones,
Traefik, cluster-scoped resources and tenant bootstrap. This repository does
not install cluster controllers or create cluster-scoped resources.

## Architecture

The app umbrella chart deploys the `client-web` Nginx frontend, the
`matchmaking-service` backend, the `doom-fleet` Agones Fleet, and the internal
Ingress. The browser uses the same origin for both frontend and API requests:

* `/api` is routed to `backend-service:8080` without a rewrite. Backend routes
  include the `/api` prefix.
* `/healthz` is routed to the backend for the frontend's API availability
  check.
* `/` is routed to `client-web:80`.

The browser connects directly to the allocated GameServer address for WSS and
UDP WebRTC. WSS does not pass through Traefik or this Ingress. When direct
browser-to-GameServer UDP is blocked, the browser uses the namespace-deployed
coturn relay over TLS/TCP; the game agent still uses its Agones-assigned UDP
port.
The Fleet retains Agones `Passthrough` ports: TCP `signaling` and UDP `webrtc`.
Agones allocates and reports the listener ports.

The separate SRE chart deploys VictoriaMetrics Single, Loki single-binary,
Grafana and Alloy. Alloy uses the Kubernetes API to read logs only from
`team-1`; it does not mount host paths or watch other namespaces. Grafana is a
ClusterIP service and has no Ingress. VictoriaMetrics is not configured to
scrape application metrics: the applications do not expose `/metrics`.
VictoriaMetrics and Loki each use one 5Gi PVC (10Gi total) on the cluster's
local storage; this is not HA storage and is bounded by the `team-1` quota.
The production Fleet is configured for two concurrent game sessions. The
namespace has 3 CPU and 5Gi memory limits: app and SRE workloads use 1 CPU and
2176Mi, while each GameServer is limited to 950m CPU and 896Mi including its
Agones sidecar. The platform chart sets the sidecar limit explicitly; otherwise
the namespace LimitRange defaults it to 1 CPU and 1Gi, preventing even one
replacement GameServer from fitting during teardown.
GameStreamer keeps an unallocated Ready server for up to 24 hours
(`IDLE_TIMEOUT`). The upstream 2-minute default caused Fleet slots to expire
repeatedly; replacements could then exceed the tight CPU quota while old pods
were terminating.
The backend Deployment uses `maxSurge: 0` and `maxUnavailable: 1`, so an image
update frees its current Pod's quota before creating the replacement. This
causes a short API interruption during backend releases instead of leaving the
old image running indefinitely because a surge Pod cannot fit.
The single-replica frontend uses the same quota-aware rollout strategy: its old
Pod is removed before the replacement is created. Frontend releases can briefly
interrupt page loads, but do not require surge CPU beyond the namespace quota.

## Prerequisites and secrets

Before reconciling workloads, provision the following objects out of band in
the listed namespaces using the approved secret-management process. Do not
commit credentials, private keys, or Secret data to Git or Helm values. The
repositories and GHCR packages are public, so workloads and Flux read
images/charts without a registry credential.

| Object | Type / keys | Use |
|---|---|---|
| `team-1/cloudgaming-frontend-tls` | TLS keys `tls.crt`, `tls.key` | Frontend Ingress certificate |
| `kube-system/cloudgaming-traefik-default-tls` | Same TLS certificate and keys | Traefik default certificate for IP-literal clients |
| `matchmaking-jwt` | Opaque key `private.pem` | Backend Ed25519 JWT signing key |
| `matchmaking-admin` | Opaque key `token` | Bearer credential for session termination endpoint |
| `game-streamer-auth` | Opaque key `public-key-base64` | GameStreamer JWT verification key |
| `game-streamer-tls` | TLS keys `tls.crt`, `tls.key` | Direct GameStreamer WSS listener |
| `turn-auth` | Opaque key `static-auth-secret` | Shared secret for coturn REST credentials and backend credential signing |
| `game-streamer-web` | ConfigMap key `origin` | Exact browser origin allowed by GameStreamer |
| `grafana-admin` | Opaque key `admin-password` | Grafana administrator password |
| `apps-infra-git-write` | SSH identity and known_hosts | Flux ImageUpdateAutomation write access |

`matchmaking-jwt` must contain the Ed25519 private key as PEM. The matching
public key is provided to GameStreamer in `game-streamer-auth`. The TLS
certificates must be issued by the university CA or an internal CA trusted by
all client devices. Public ACME is not used.
The `matchmaking-admin` token must contain at least 32 bytes and have no
whitespace or trailing newline: the backend compares the exact Bearer value.

The TLS endpoints use distinct Secrets and can have independent renewal:

1. `cloudgaming-frontend-tls`: type `kubernetes.io/tls`, keys `tls.crt` and
   `tls.key`. For IP-based access, its certificate must contain the actual
   Traefik LAN address as an IP SAN. `ingress.hostname` can remain empty; the
   resulting Ingress matches requests without a hostname. Because connecting
   by IP provides no DNS SNI, copy the same leaf certificate to
   `kube-system/cloudgaming-traefik-default-tls`; the platform-managed default
   Traefik TLSStore uses this copy for the TLS handshake.
2. `game-streamer-tls`: type `kubernetes.io/tls`, keys `tls.crt` and `tls.key`.
   Its certificate must contain an IP SAN matching the IPv4 address returned
   by the allocated GameServer (or a DNS SAN only if the allocation contract
   is intentionally changed to return that matching DNS name). Production
   currently also uses this certificate for TURN/TLS; it must additionally
   contain the TURN node IP SAN. Keep TURN and GameStreamer certificate
   lifecycles independent when separate certificates are issued.

No internal DNS is required. The browser uses
`https://10.93.26.212/`; WSS and WebRTC still connect directly to the
address and ports returned by Agones. Do not publish the enabled production
Ingress until the actual Traefik and GameServer LAN addresses are known,
certificates are installed, and reachability is confirmed to be limited to the
university network. The default TLSStore changes only Traefik's fallback
certificate; SNI-matched Ingresses continue using their own certificates.
Install the CA root certificate into client-device trust stores.
Traefik observes updates to its TLS Secret; GameStreamer reads its certificate
at process startup, so renewals require replacing/restarting Fleet pods. Plan
that restart around active sessions. Never disable browser certificate checks.

If the university CA cannot issue these certificates, use an internal CA
operated outside Kubernetes and Git. Keep its private key offline or in the
organization's approved secrets system, restrict access, and install only its
root certificate on client devices. Issue separate leaf certificates with IP
SANs for the Traefik address and GameServer address; do not generate or commit
placeholder certificates.

Create or rotate both copies of the frontend TLS Secret, and the independent
GameStreamer Secret, from the issued leaf files:

```sh
kubectl -n team-1 create secret tls cloudgaming-frontend-tls \
  --cert=frontend.crt --key=frontend.key \
  --dry-run=client -o yaml | kubectl apply -f -
kubectl -n kube-system create secret tls cloudgaming-traefik-default-tls \
  --cert=frontend.crt --key=frontend.key \
  --dry-run=client -o yaml | kubectl apply -f -
kubectl -n team-1 create secret tls game-streamer-tls \
  --cert=game-streamer.crt --key=game-streamer.key \
  --dry-run=client -o yaml | kubectl apply -f -
```

The file paths are local examples, not repository files. Verify certificate
identity before installing it with `openssl x509 -in <cert> -noout -text` and
confirm each SAN matches the corresponding live IP.

The internal CA root certificate is provisioned out of band and is not in this
repository. On the admin workstation it is stored at
`~/.local/share/cyberblock-pki/root-ca.crt`; copy that public root certificate
to client devices and install it into their OS/browser trust store. Private
browsing does not bypass certificate validation. Do not copy or distribute
`root-ca.key`.

Example checks with the actual production addresses:

```sh
CA_CERT="$HOME/.local/share/cyberblock-pki/root-ca.crt"
curl --cacert "$CA_CERT" https://10.93.26.212/healthz
openssl s_client -connect 10.93.26.212:443 -CAfile "$CA_CERT" \
  -verify_ip 10.93.26.212 -verify_return_error
openssl s_client -connect 10.93.26.213:<allocated-signaling-port> \
  -CAfile "$CA_CERT" -verify_ip 10.93.26.213 -verify_return_error
```

The client browser must show a trusted certificate chain for both HTTPS and
WSS. The GameStreamer test must use the exact allocated signaling port and
address.

## Release order

1. Confirm the production Flux path, `team-1-deployer` permissions, Traefik
   entrypoints, Agones allocation range and CNI behavior. The namespace must
   use the `student-team=team-1` node selector and matching worker toleration.
   Agones Passthrough requires hostPorts, which Pod Security baseline rejects;
   the platform therefore sets namespace enforcement to `privileged` while
   retaining `restricted` audit/warn labels. Treat this as a deliberate
   namespace-wide exception: keep application containers non-root, drop
   capabilities, and restrict who can deploy into `team-1`.
2. Confirm the Traefik LAN IP, the stable LAN address reported by GameServers,
   routing/firewall for the Agones port range, and access from client devices.
3. Issue certificates from the university/internal CA and install its root
   trust on client devices. Create the required Git-write, JWT, WSS TLS,
   frontend TLS and Traefik TLS-copy Secrets, GameStreamer-origin ConfigMap
   and Grafana admin credentials outside Git. Set `game-streamer-web` `origin`
   to the exact browser origin, `https://10.93.26.212` (the `:443` may be
   omitted).
4. Publish versioned backend/frontend images and confirm the public GHCR tags
   are readable. The backend/frontend workflows publish `vX.Y.Z`; the image
   policies track SemVer.
5. Bump chart SemVer when chart contents change. The chart workflow validates
   on pushes and pull requests; publishing is a manual `workflow_dispatch`
   operation because it allows Flux to install production workloads.
6. Only after the IP-SAN certificate and Secret are installed and LAN
   reachability is confirmed, publish the chart with the hostless Ingress
   enabled. Production NetworkPolicies allow the verified Traefik selector
   through the existing namespace ingress default-deny policy and allow direct
   TCP/UDP ingress on the live Agones allocation range for GameStreamer pods.
   Verify hostPort behavior and connectivity after the Fleet is healthy.
7. Allow the existing `team-1-infra` Flux Kustomization to reconcile both
   HelmReleases. Do not add a second Flux installation or Kustomization.
8. Verify Flux readiness, HTTPS/WSS trust, backend allocation, direct UDP
   WebRTC, Alloy logs, PVC consumption and quota headroom before announcing the
   release.

## Runtime configuration

The frontend image includes a harmless local default `public/config.js`.
`client-web` also loads `/config.js` before its app module. The app chart
provides a ConfigMap at that path through an Nginx alias, so
`runtimeConfig.apiBaseUrl` can be changed without rebuilding the image. Its
production value is `/api`. The frontend calls `/api/v1/sessions` and checks
backend health through `/healthz`; it contains no environment hostname, IP or
port.

The frontend Service and Nginx both use port 80. The backend listens on
`0.0.0.0:8080`. `backend-config` supplies non-secret settings; the JWT private
key is mounted only from `matchmaking-jwt`.

## Ingress, NetworkPolicy and Agones

The chart defines one `ingressClassName: traefik` Ingress and uses a separate
TLS Secret reference. In `deploy/prod/chart.yaml`, Ingress is intentionally
disabled until the real Traefik LAN IP and IP-SAN certificate exist. For
IP-based access set `ingress.enabled: true` and keep `ingress.hostname` empty;
this makes a hostless route for `/api`, `/healthz`, and `/`. Restrict network
access to the university LAN at the existing network boundary; do not expose
the Traefik LoadBalancer publicly.

Ingress routes preserve `/api`; no rewrite annotation is used. A separate
exact `/healthz` route supports the frontend's same-origin backend check.

Production enables namespace-scoped policies for frontend and backend ingress
from the Traefik namespace, plus direct GameStreamer ingress on the Agones
allocation range (`7000-8000` TCP/UDP). There is no namespace-wide default deny
or egress isolation. The GameStreamer policy allows the allocated UDP port at
the Pod boundary, but does not open university routers/firewalls. The
university network must permit inbound UDP `7000-8000` to worker
`10.93.26.213`; TCP signaling alone is not enough for WebRTC media/input.

The platform repository declares the Agones port range, but this repository
does not assume it is the live range. Verify the installed Agones allocation
range, node LAN address, `GameServer.status.address`, allocated ports and
university-network firewall before release.

### TURN relay for blocked direct UDP

The production prototype pins one coturn instance to `worker-1` and serves
`turns:10.93.26.213:5349?transport=tcp`. The browser obtains short-lived
credentials from `GET /api/v1/ice-credentials`; the backend signs them using
the external `turn-auth` Secret and coturn's shared-secret REST authentication.
Credentials expire after ten minutes and are returned with `Cache-Control:
no-store`. The production browser uses `iceTransportPolicy: "relay"` so this
test exercises the relay rather than silently falling back to direct UDP.

The coturn pod uses host networking on `worker-1`, a dedicated TLS listener,
and UDP relay ports `49160-49200`; it does not create a Kubernetes Service or
Ingress. Before it can relay sessions, the university LAN firewall must allow
client TCP `5349` to `10.93.26.213` and UDP `49160-49200` between coturn and
GameStreamer on that node. The server-side GameStreamer UDP range remains
`7000-8000`. Do not expose these ports outside the university network.
The deployment uses a low resource limit to fit the namespace quota; monitor
coturn restarts and relay capacity during concurrent sessions.

Create the shared secret out of band (32+ random bytes, no newline) and install
it in `team-1`; never put its value in Git or Helm values:

```sh
umask 077
secret_file=$(mktemp)
trap 'rm -f "$secret_file"' EXIT
openssl rand -hex 32 | tr -d '\n' > "$secret_file"
kubectl -n team-1 create secret generic turn-auth \
  --from-file=static-auth-secret="$secret_file" \
  --dry-run=client -o yaml | kubectl apply -f -
```

Confirm TCP 5349 presents a certificate trusted by client devices and with
IP SAN `10.93.26.213`. The current chart reuses `game-streamer-tls` only because
its deployed certificate has the required IP SAN; rotate to a dedicated
`turn-tls` Secret when independent renewal is available. If clients still
cannot establish ICE after relay rollout, capture both client and node sides
for one attempt and verify the TURN TCP connection plus the relay UDP range;
do not reopen direct GameServer traffic as a workaround.

## Flux deployment and RBAC

The existing platform Flux Kustomization `team-1-infra` reconciles
`deploy/prod`. That directory declares two same-namespace OCI sources and
HelmReleases:

* `apps-infra` for the application umbrella chart and Fleet subchart;
* `team-1-sre` for the independent SRE chart lifecycle.

Both use `team-1-deployer` and target `team-1`. They read public OCI charts and use no registry credential. No Flux controllers
or cluster-side Kustomization are created here.
The prod Helm Controller is configured in `k8s-platform-root` with
`--no-cross-namespace-refs=true`; references in these releases stay in
`team-1`. Helm stores release revisions in Secrets, so the deployer has
namespace-scoped `get/list/create/update/delete` access to Secrets for Helm
storage. Kubernetes RBAC cannot restrict the `list` verb by Helm's label
selector; read-only ReplicaSet access is also required for Helm rollout
readiness checks. Do not attach `team-1-deployer` to application Pods. Backend
and Alloy use separate ServiceAccounts.

Backend RBAC is owned by the app chart. The backend's Agones allocator makes
one namespaced `Create` request for `allocation.agones.dev/gameserverallocations`;
the admin termination endpoint lists GameServers in the `doom-fleet` and
deletes only the GameServer whose Agones allocation annotation matches the
requested session ID. Its Role grants only those exact namespaced resources
and verbs. It does not maintain a session registry. Protect the endpoint with
the separately provisioned `matchmaking-admin` Bearer token; never put the
token in Git, Helm values or frontend configuration. Alloy has a separate
ServiceAccount and Role limited to `get/list/watch pods` and `get pods/log` in
`team-1`.

The platform repository grants `team-1-deployer` namespace-scoped workload
permissions in `platform/rbac/tenant-workloads.yaml`. Role delegation is
limited to the chart-owned `backend-agones-allocator` and `alloy-log-reader`
Roles. Live authorization checks confirmed the deployer can create the chart's
resources and bind/escalate only those two named Roles.
Backend allocator permissions are not granted to `team-1-deployer`.

## Build, publish and update charts

Chart versions are independent: `chart/Chart.yaml` controls the app umbrella
release and `sre-chart/Chart.yaml` controls the SRE release. The GitHub Actions
workflow lints and renders both on pushes and pull requests. Publishing is a
manual `workflow_dispatch` action because publishing a new OCI version triggers
Flux reconciliation; dispatch it only after the external Secrets, IP-SAN TLS
certificates, LAN reachability, quota and RBAC are verified. Bump a chart's
SemVer version when changing it; Flux selects
`>=0.1.0 <2.0.0` for apps and `>=0.1.0 <1.0.0` for SRE.

For local checks/package:

```sh
helm dependency build chart
helm lint chart
helm template apps-infra chart --set ingress.enabled=false
helm lint sre-chart
helm template team-1-sre sre-chart
helm package chart
helm package sre-chart
```

Backend and frontend publish versioned GHCR images on `vX.Y.Z` Git tags; their
ImagePolicies select SemVer tags below `2.0.0`. GameStreamer retains its
numerical `main-<revision>` publishing convention and matching numerical Flux
policy. ImageUpdateAutomation writes app image changes to `deploy/prod` on
`main`.

## Validation and release gates

```sh
kubectl kustomize deploy/prod
helm template apps-infra chart --set ingress.enabled=false
helm template team-1-sre sre-chart
flux get sources oci -n team-1
flux get helmreleases -n team-1
flux get image repository -n team-1
flux get image policy -n team-1
flux get image update -n team-1
kubectl -n team-1 get deploy,svc,ingress,networkpolicy,pvc,fleets.agones.dev
kubectl -n team-1 auth can-i create gameserverallocations.allocation.agones.dev \
  --as=system:serviceaccount:team-1:backend-service
kubectl -n team-1 auth can-i list gameservers.agones.dev \
  --as=system:serviceaccount:team-1:backend-service
kubectl -n team-1 auth can-i delete gameservers.agones.dev \
  --as=system:serviceaccount:team-1:backend-service
```

## Ending a session administratively

The backend remains stateless. The session ID is already copied by Agones onto
the allocated GameServer as `cloudgaming.spda/session-id`; the protected admin
endpoint finds that GameServer and requests its deletion. Agones removes its
Pod and the Fleet creates a replacement. The player connection is terminated
immediately; the replacement takes a short time to become Ready.

Provision `matchmaking-admin` outside Git with a long random token under key
`token`. Keep a local copy in a permission-restricted file. To terminate the
session, use the `sessionId` returned when it was created. With the current
production CA and address:

```sh
CA_CERT="$HOME/.local/share/cyberblock-pki/root-ca.crt"
ADMIN_TOKEN_FILE="$HOME/.local/share/cyberblock-pki/matchmaking-admin-token"
printf 'header = "Authorization: Bearer %s"\n' "$(cat "$ADMIN_TOKEN_FILE")" |
curl --config - --cacert "$CA_CERT" \
  -X POST \
  "https://10.93.26.212/api/v1/admin/sessions/<session-id>/terminate"
```

The endpoint returns `202` when termination is requested, `404` when that
session no longer has a GameServer, and `409` if it is no longer allocated.
The replacement takes time to become Ready; allow up to a minute before retrying
if capacity is full.

To restart the entire Fleet from a terminal, run the guarded helper below. It
disconnects all active players, deletes only GameServers belonging to
`doom-fleet`, and waits for both slots to become Ready. It needs `kubectl`
access to the cluster; no CA file or admin token is involved:

```sh
KUBECONFIG=/path/to/agones-installer.kubeconfig \
  ./scripts/restart-game-servers.sh
```

The helper displays the selected GameServers and requires typing `RESTART`
before deleting them. For the same operation without the helper, the equivalent
command is
`kubectl -n team-1 delete gameservers -l agones.dev/fleet=doom-fleet`.

Before production reconcile, confirm the Traefik and GameServer LAN IPs, CA
trust, both TLS Secrets, all required Secret/ConfigMap objects, image tags,
platform RBAC, Traefik, CNI, Agones port range and ResourceQuota headroom.
