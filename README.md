# openBalena on Kubernetes

Helm charts that run a complete, self-hosted [openBalena](https://github.com/balena-io/open-balena) stack on
Kubernetes, including the community web dashboard
[open-balena-ui](https://github.com/ob-community/open-balena-ui). The primary target is the Kubernetes cluster that
ships with **Docker Desktop**, on Apple Silicon (arm64) or x86.

openBalena only ships a docker-compose setup upstream. These charts run the **official, unmodified component images**
(api, registry, vpn, db, s3, redis, haproxy, private CA). Only the glue that compose and Docker provided is replaced
with Kubernetes equivalents. [DEVELOPMENT.md](DEVELOPMENT.md) lists every deviation from upstream.

| Component | Version |
|---|---|
| openBalena | 5.0.1, with newer api 53.2.29, vpn 12.8.7, registry 3.2.23, s3 3.0.100 |
| open-balena-ui | 0.10.3 ([eFriends fork](https://github.com/efriends-at/open-balena-ui) of ob-community/open-balena-ui) |
| open-balena-postgrest | 0.1.5 |

```
helmcharts/
  openbalena/      core: api, registry, vpn, db, redis, s3, balena-ca, cert-manager, haproxy
  openbalena-ui/   dashboard: ui + postgrest (same namespace as the core)
  edge/            tiny TCP forwarder that exposes 80/443/1936 to the LAN (docker compose)
  Makefile         `make help`
```

## Requirements

- Docker Desktop with **Kubernetes enabled**. The Makefile uses the `docker-desktop` context. Override it with
  `KUBE_CONTEXT=...`.
- `kubectl`, `helm` (v3 or v4), `git`, `make`
- [balena CLI](https://github.com/balena-io/balena-cli) to deploy apps and provision devices
- Ports 80, 443 and 1936 free on the host
- About 3 GB of free RAM in the Docker VM: the memory requests add up to ~2.7 GB, actual idle use is ~2 GB

## Quick start

```bash
git clone <this repo> && cd <repo>/helmcharts
make up          # core chart, LAN forwarder, dashboard images (built locally), dashboard chart
make showpass    # superuser e-mail + generated password
```

The first start takes about 3–5 minutes: the CA bootstrap, DH parameters and database migrations run first.

By default the domain is `openbalena.<your-LAN-IP>.nip.io`. [nip.io](https://nip.io) resolves any name that contains
an IP to that IP, so you need no DNS setup. `make help` shows the domain in use. To choose your own, run
`make up DNS_TLD=...`.

- API: `https://api.<domain>`
- Dashboard: `https://admin.<domain>`
- Registry: `https://registry2.<domain>`

## One-time host setup

Some steps depend on your machine and network. You need them only for the parts you use.

1. **DNS rebinding protection.** Many home and office routers drop DNS answers that point to private IPs, and that
   breaks nip.io. Check with `dig +short api.<domain>`. If you get no answer, send only `nip.io` to a public resolver
   (macOS):
   ```bash
   sudo mkdir -p /etc/resolver && echo "nameserver 1.1.1.1" | sudo tee /etc/resolver/nip.io
   ```
   Devices in your LAN have the same problem. Add a rebind exception for `nip.io` in the router, or set `dnsServers`
   in the device's `config.json`.
2. **LAN access (Docker Desktop).** Ports below 1024 are only reachable from other machines if this setting is on:
   the Docker Desktop setting *"Allow privileged port forwarding to external machines"*. Without it everything
   still works from the host itself.
3. **Trust the private CA.** openBalena issues its own certificates.
   ```bash
   make ca          # writes root-ca.pem and ca-bundle.pem, prints the macOS keychain command
   make docker-ca   # lets the Docker daemon push to the registry; restart Docker Desktop once afterwards
   ```
   - Browser: trust **`root-ca.pem`**, not the bundle. `make ca` prints the command.
   - balena CLI: `eval "$(make cli-env)"` sets `NODE_EXTRA_CA_CERTS` and `BALENARC_BALENA_URL`.

## Usage

```bash
eval "$(make cli-env)"
make login                                              # balena CLI as superuser
balena fleet create myfleet --type raspberrypi4-64 --organization admin
cd my-app && balena deploy admin/myfleet --build        # build locally, push to the openBalena registry
# provisioning a device (not yet tested with these charts):
balena os download raspberrypi4-64 -o balena.img
balena os configure balena.img --fleet admin/myfleet
```

Then open the dashboard and log in with the credentials from `make showpass`. The superuser becomes the first
`global-admin`.

Other targets: `make status`, `make edge-down` / `make edge-up`, `make uninstall` (keeps data), `make purge` (deletes
everything).

## Host OS and Supervisor updates

openBalena itself has no remote Host OS updates; they are still on its roadmap. The dashboard adds them. Under
**Services → BalenaOS** you sync release metadata from balenaCloud's public catalog. You can then assign a target
Host OS or Supervisor version to a device, and the device updates itself.

The charts wire this up out of the box (`osUpdates.*` in `openbalena-ui/values.yaml`):

- a private MinIO bucket `balena-os-metadata` for device-type metadata
- the `balena_os` organization with the superuser as a member, created by a post-install job (openBalena's API cannot
  create organizations)
- the dashboard settings `OPEN_BALENA_OS_METADATA_BUCKET`, `OPEN_BALENA_OS_REGISTRY_HOST` and
  `OPEN_BALENA_OS_METADATA_URL`

**Limit the device types** you sync. The current dashboard aborts the sync on legacy device types whose catalog has
gaps in its revision history:

```bash
make install install-ui CONTRACT_ALLOWLIST='hw.device-type/raspberrypi4-64;hw.device-type/generic-amd64;arch.sw/aarch64;arch.sw/amd64;hw.device-family/raspberrypi-broadcom;hw.device-family/generic-x86;hw.device-manufacturer/raspberrypi;hw.device-manufacturer/generic'
```

The allowlist filters **every** contract type, so besides the device types it must also list what they reference:
the CPU architecture (`arch.sw/<arch>`), the device family (`hw.device-family/<family>`) and the manufacturer
(`hw.device-manufacturer/<maker>`). Look these up in the device type's `contract.json` in
[balena-io/contracts](https://github.com/balena-io/contracts/tree/master/contracts/hw.device-type) (`data.arch`,
`data.family`) and in the family's contract (`data.manufacturedBy`). If one is missing, the device types are not
created on a fresh database (`Failed to synchronize <slug>` in the api log).

The allowlist goes to both the API and the dashboard, which is what the dashboard docs require. The Makefile keeps the
installed value on later runs. The API then offers only these device types (`balena device-type list`). Synced Host OS apps
appear as `balena_os/<device-type>` fleets for the superuser. Don't deploy to them.

To support this, the API's S3 file-upload handler is **off** (`api.webResourcesS3: false` in the core values). When it
is on, it rewrites the stored metadata links and the sync fails. Turn it on only if you need file uploads through the
API (release assets) and do not use OS updates.

Only metadata is synced. The images themselves stay on balenaCloud's public registry, and the charts make devices
fetch them **through openBalena**:

- **Pull-through cache (`osImageCache`, core chart, default on).** The Supervisor sends its openBalena credentials to
  every registry, so a direct pull from `registry2.balena-cloud.com` fails with `unauthorized`. The dashboard
  therefore writes `registry2.<dnsTld>` into synced image locations (`osUpdates.registryHost`, default). haproxy
  retries a registry `404` once against a second registry in proxy mode, which fetches the image anonymously from
  balenaCloud and keeps it (same digests). Only pulled images are stored. The cluster needs outbound access to
  `registry2.balena-cloud.com` and `api.balena-cloud.com`.
- **`/v6/supervisor_release` (`supervisorReleaseCompat`, default on).** balenaOS' host updater for the Supervisor
  still asks this legacy endpoint, which openBalena no longer has. A sidecar in the api pod answers it from the
  device's Supervisor target, so Supervisors switch to new images (including 18 → 19+).
- **Delta endpoint (`delta.stub`, default on).** haproxy answers `delta.<dnsTld>` with "no delta". Otherwise the host
  OS updater aborts on the 404 instead of falling back to a regular pull. For real deltas see
  [Delta updates](#delta-updates).

The dashboard can only queue Host OS updates for **Supervisor 19+**. For older Supervisors, first set a Supervisor
target ≥ 19 on the device. See [OS_AND_SUPERVISOR_UPDATES.md](https://github.com/ob-community/open-balena-ui/blob/main/OS_AND_SUPERVISOR_UPDATES.md)
for the dashboard side.

**Raspberry Pi 3 and Zero 2 W from 32 to 64-bit (experimental).** A Host OS update cannot change the architecture.
`helmcharts/scripts/migrate-rpi3-to-64.sh` does it in place on the device (`check` / `prepare` / `commit`: checks the
real hardware, writes the root partition of the official image for it, `raspberrypi3-64` or `raspberrypi0-2w-64`, to
the inactive slot and its boot files, pauses Supervisor 20's own OS updater until the reboot,
keeps balenaOS' health rollback), `helmcharts/scripts/rpi3-to-64-api.sh` switches device type, Supervisor and OS
release in one API call. Usage and order: the scripts' headers. No remote recovery if the new OS does not boot.

### An OS update does not start

- **Supervisor 18 does not update the host OS.** Only Supervisor 20 (its `core-next` service) installs the target OS
  release. On balenaCloud a separate service does this for older Supervisors; openBalena has none. Set the device's
  Supervisor target to 20.x first.
- **After three failed attempts the Supervisor stops trying.** The attempt is counted when it starts, so a reboot in
  the middle (e.g. a changed `RESIN_HOST_CONFIG_*` variable, also one of the fleet) counts too. The counter survives
  reboots and nothing resets it over time. The dashboard only shows "Idle"; the log of `core-next`
  (`balena-engine logs <core-next container>` on the host) says `too many failed installs, check device`. The logs of
  the attempts are in `/mnt/data/balenahup`.

  To start again, set the OS target to the version the device **runs**, wait until the device has applied it (one or
  two minutes), then set the wanted version again. The Supervisor drops the release's record with its counter and
  creates a new one. An empty target does not help, it is ignored. (From the source of
  [balena-io/helios](https://github.com/balena-io/helios); worked on a Raspberry Pi Zero 2 W with Supervisor 20.1.2:
  the update started seconds after the second change.)

  The same by hand, on the host: stop the `core-next` container, set `"install_attempts": 0` in
  `/mnt/data/docker/volumes/<app id>_state/_data/contents/0/host/releases/<release commit>/hostapp`, start it again.
- Do not change configuration variables while an update runs. On devices with 512 MB RAM (Raspberry Pi Zero 2 W) the
  swap was nearly full during an update and one attempt ended in an unexplained reboot; the Supervisor's own retry
  then succeeded.

## Configuration

Defaults for every environment are in [`helmcharts/openbalena/values.yaml`](helmcharts/openbalena/values.yaml) and
[`helmcharts/openbalena-ui/values.yaml`](helmcharts/openbalena-ui/values.yaml). Environment-specific settings go into one
file shared by both charts: [`helmcharts/values.localdev.yaml`](helmcharts/values.localdev.yaml) for Docker Desktop
(used by the Makefile) and `helmcharts/values.prod.yaml` for production (gitignored, see below). The main settings:

- **Domain:** `dnsTld`
- **Image versions:** `images.*`
- **Storage sizes and class:** `storage.*`
- **HTTP/2 (`haproxy.http2`, default off):** the haproxy image is still HAProxy 2.9 (end of life), which can be
  crashed remotely over HTTP/2 (CVE-2026-145758, CVE-2026-145759). Turn it on only with a fixed haproxy image.
- **haproxy exposure:** `haproxy.service.type`
- **Resources:** `resources.*` in both charts. Every container, including init containers and the bootstrap job, has
  CPU and memory requests and a memory limit of exactly 2× the request. That satisfies LimitRanges with
  `maxLimitRequestRatio.memory: 2`. There are no CPU limits. The API runs `api.workers: 2` node.js workers and the VPN
  runs `vpn.instances: 2` OpenVPN instances. Upstream starts one per **CPU core of the node**, so memory would grow
  with node size.
- **Fixed haproxy ClusterIP:** `haproxyClusterIP`. It must lie inside your service CIDR. The default `10.96.200.200`
  fits Docker Desktop and kubeadm defaults.

Secrets (JWT secret, API keys, S3 keys, superuser password) are **generated at install time** and stored in the
`openbalena-secrets` Secret. They are kept across upgrades and uninstalls. Nothing secret lives in this repository.

## Deploying to a production cluster

The Makefile targets Docker Desktop (`helmcharts/values.localdev.yaml`). On any other cluster, use `helm` directly
with your own values file: copy [`helmcharts/values.prod.example.yaml`](helmcharts/values.prod.example.yaml) to
`helmcharts/values.prod.yaml` (gitignored) or keep it in your own config repo. `dnsTld` and `haproxyClusterIP` are
required; the charts fail without them.

```yaml
# values.prod.yaml - shared by both charts
dnsTld: balena.example.com            # wildcard DNS *.balena.example.com -> the LoadBalancer IP
haproxyClusterIP: 10.43.200.200       # a FREE IP inside YOUR service CIDR (kubeadm 10.96.0.0/12, k3s 10.43.0.0/16)
haproxy:
  service:
    type: LoadBalancer                # plain L4/TCP: openBalena multiplexes HTTPS + OpenVPN on 443, no HTTP ingress
contractAllowlist: "hw.device-type/raspberrypi4-64;hw.device-type/generic-amd64;arch.sw/aarch64;arch.sw/amd64;hw.device-family/raspberrypi-broadcom;hw.device-family/generic-x86;hw.device-manufacturer/raspberrypi;hw.device-manufacturer/generic"  # see "Host OS and Supervisor updates"

# shared /certs + /balena volume (mounted by 8 pods), pick ONE:
storage:
  sharedAccessMode: ReadWriteMany     # a) RWX storage (NFS, CephFS, Longhorn RWX, ...)
  sharedStorageClass: nfs
  # colocateSharedPods: true          # b) keep ReadWriteOnce, schedule those pods onto one node
# colocateSharedPods: true            #    (b, dashboard chart)

# public certificates (domain at Cloudflare or Gandi), instead of the private CA
acme:
  enabled: true
  email: ops@example.com
  provider: cloudflare
  existingSecret: cloudflare-token    # Secret with key "token" (or set existingSecretKey)

# GitOps (Argo CD / Flux): bring your own Secret, see below
existingSecret: openbalena-secrets
secretName: openbalena-secrets        # dashboard chart

# optional (resources have sensible defaults, memory limit = 2x request)
nodeSelector: {kubernetes.io/arch: amd64}

# dashboard images: upstream images are amd64-only; on arm64 nodes push your `make ui-images` builds
images:
  ui: ghcr.io/efriends-at/open-balena-ui:0.10.3
  postgrest: obcommunity/open-balena-postgrest:0.1.5
apiVersion: v53.2.29                  # dashboard: must equal the core chart's api image tag
```

```bash
kubectl create namespace openbalena
# the vpn pod is privileged and the upstream images run as root: clusters that default to "restricted"
# reject every pod otherwise (check: kubectl apply --dry-run=server of the rendered pods)
kubectl label namespace openbalena pod-security.kubernetes.io/enforce=privileged \
  pod-security.kubernetes.io/warn=privileged pod-security.kubernetes.io/audit=privileged
helm upgrade --install openbalena    oci://ghcr.io/efriends-at/charts/openbalena    --version <x.y.z> -n openbalena -f values.prod.yaml
helm upgrade --install openbalena-ui oci://ghcr.io/efriends-at/charts/openbalena-ui --version <x.y.z> -n openbalena -f values.prod.yaml
```

The charts are published as OCI artifacts on every chart version bump (see [Releases](#releases)). From a checkout,
use `./helmcharts/openbalena` and `./helmcharts/openbalena-ui` instead.

Both charts ignore the keys of the other chart, so one values file works for both.

**Managed PostgreSQL instead of the bundled database.** This is required on NFS exports with `all_squash`/`root_squash`,
because Postgres must own its data directory:

```yaml
db:
  external:
    enabled: true
    host: pg.example.com
    port: 5432
    name: openbalena          # any name; the schema inside is always "public" (fixed upstream)
    user: openbalena          # dedicated user, needs to create tables (the api runs its own migrations)
    sslmode: require          # TLS without certificate verification (self-signed server certs)
  poolSize: 20                # connections per api worker (2 workers)
# password: --set db.external.password=... (URL-safe), key DB_PASSWORD in your existingSecret,
# or an existing Secret, e.g. one your DB provider created:
#   db.external.passwordSecret: {name: db-credentials, key: password}
```

- Use a dedicated database and user. The dashboard's PostgREST connects with that user and gets all of its
  privileges.
- Tested against Postgres 18 with a non-superuser that owns its database and TLS from a self-signed cert: migrations,
  login, fleet, deploy, dashboard bootstrap and OS sync all worked.
- **PostgreSQL 16 or newer.** On PostgreSQL 15 the first start fails with
  `functions in index expression must be marked IMMUTABLE`. If you are stuck on 15, set `db.external.pg15Compat: true`.
  An init container then creates an IMMUTABLE `public.date_trunc(text, timestamptz, text)` wrapper and sets the DB
  user's `search_path` to `public, pg_catalog`. It runs as the DB user (no superuser needed) and is idempotent. A
  database left half-initialized by the failed attempt recovers on its own.

**No dynamic StorageClass (static NFS).** The chart can create the PersistentVolumes itself:

```yaml
storage:
  sharedAccessMode: ReadWriteMany     # NFS supports RWX
  nfs:
    enabled: true
    server: nfs.example.com
    basePath: /exports/openbalena     # needs subdirectories shared, db, s3, redis, pki, cert-manager
```

- PVs are named `<namespace>-<name>`, use reclaim policy `Retain` and are bound to their claims through `volumeName`.
- If the PVCs already exist (for example created by your hosting provider), let the charts use them instead:
  `storage.existingClaims: {shared: shared, s3: s3, redis: redis, pki: pki, cert-manager: cert-manager}`. The
  dashboard chart needs the same `storage.existingClaims.shared`.
- Postgres and MinIO change the ownership of their data directories as root, so the export needs `no_root_squash`,
  or set the ownership in advance.

**Single public IP already used by Traefik (e.g. k3s).** Instead of a dedicated LoadBalancer, openBalena can share
Traefik's 443 entrypoint:

```yaml
haproxy:
  service:
    type: ClusterIP
  traefikPassthrough:
    enabled: true             # creates two IngressRouteTCPs on entrypoint "websecure"
```

- TLS connections for `*.<dnsTld>` are passed through by SNI to openBalena's haproxy, which terminates TLS itself.
- All **non-TLS** connections on the entrypoint go to openBalena. That is the devices' OpenVPN traffic.
- Every other hostname stays with Traefik's normal routers. Only one non-TLS catch-all can exist per entrypoint, and
  openBalena sees Traefik as the client IP, unless `traefikPassthrough.proxyProtocol` is on (below).
- No Traefik configuration change is needed. Verified with the Traefik chart 42.3.0 (Traefik v3.7) defaults: a real
  OpenVPN client stayed connected for minutes, and the tunnel → VPN → device path for remote SSH worked.

**Secrets.** By default the chart generates all secrets once and keeps them across upgrades through Helm `lookup`.
GitOps tools render without cluster access, so they would regenerate the secrets on every sync and break the
installation. For those tools, create the Secret yourself and set `existingSecret`:

```bash
helmcharts/scripts/generate-secret.sh openbalena-secrets openbalena > secret.yaml   # then encrypt (SOPS / kubeseal)
```

**Backups.** Back up the PVCs `openbalena-db`, `-s3`, `-pki` and `-shared`. If the private CA in `pki`/`shared` is
lost, existing devices can no longer connect, even with public ACME certificates, because the VPN and API token
signing still use the private CA.

**Not covered by the charts:** NetworkPolicies (Postgres uses upstream's fixed `docker`/`docker` credentials), high
availability (every component runs as a single replica; upstream openBalena is not built for HA either), and
monitoring.

**Public certificate for the dashboard (`publicTls`).** With the private CA every admin PC must trust
`root-ca.pem`, for `admin.` and for `api.` (the dashboard calls the api from the browser). If the cluster runs
cert-manager, `publicTls.enabled: true` requests a certificate for `admin.<dnsTld>` and `api.<dnsTld>` from an
existing issuer (default `ClusterIssuer/letsencrypt`) and haproxy serves it for those names. All other names keep the
private CA, and devices keep working (balenaOS trusts public CAs). Renewals are picked up within about two minutes,
without a restart. For HTTP-01, port 80 of those names must reach the issuer's solver (e.g. Traefik's `web`
entrypoint), not openBalena.

```yaml
publicTls:
  enabled: true
  issuerRef: {name: letsencrypt, kind: ClusterIssuer}
haproxy:
  traefikPassthrough:
    dashboardSourceRanges: [203.0.113.10/32]   # dashboard only from your VPN; the api stays public
```

`dashboardSourceRanges` adds a Traefik TCP IP allowlist for `admin.`/`dashboard.`. Traefik must see real client IPs on
that entrypoint (PROXY protocol from the load balancer).

**Device public IPs (`traefikPassthrough.proxyProtocol`, `api.publicAddress`).** With `proxyProtocol: true` Traefik
sends the PROXY protocol (v2, `ServersTransportTCP`) to a second haproxy port (`haproxy.service.proxyProtocolPort`,
default 8443). The vpn then sees the devices' real IPs, and so does the api (`X-Forwarded-For`), which also rate
limits per device instead of per Traefik pod. In-cluster clients keep using port 443 without the PROXY protocol.
Traefik must see the real IPs itself (PROXY protocol from the load balancer on the entrypoint). The open source api
works each device's IP out on every state poll but never stores it; `api.publicAddress` (default on) loads a small
listener into the api that writes public (unicast) addresses to the device's `public address`, shown in the
dashboard, only when they change. Proxy addresses are never written.

**Dashboard SSH / terminal.** The dashboard pins device SSH host keys and refuses devices without a pin
("No SSH host-key pin is configured"). Pin per device with `remoteAccess.sshHostKeys`
(`<uuid>=SHA256:...,...`), or set `remoteAccess.allowUnverifiedHostKeys: true` to accept unpinned devices. The
connection still runs only through the authenticated openBalena tunnel. Container terminals open `bash` when the
container has it, like balenaCloud (`remoteAccess.preferBash`, default `true`; the dashboard itself hardcodes
`/bin/sh`, the chart patches that command at startup and keeps `sh` if a newer dashboard changes it).

**Public device URLs (`devicePublicUrls`).** openBalena has no public device URL service. The core chart adds a small
proxy for `https://devices.<dnsTld>/<uuid>/...`. It forwards to port 80 of the device through the VPN tunnel, and only
for devices with the tag `public-url=true` (`balena tag set public-url true --device <uuid>`, or as fleet tag for all
devices; a device tag wins). openBalena itself has no public URL flag: `balena device public-url --enable` fails
there. Using one host name (path instead
of `<uuid>.devices.<dnsTld>`) means a normal Let's Encrypt certificate works: add `devices` to `publicTls.hosts`.
`/<uuid>` is stripped before forwarding (`X-Forwarded-Prefix`). For apps with absolute paths, visiting `/<uuid>/`
sets a cookie that routes later requests without a uuid to the same device. Redirects are rewritten into the prefix,
and WebSockets pass through. The VPN tunnel needs an api key that may access the devices: create a named key as an
admin and store it in a Secret:

```bash
balena api-key generate public-device-urls        # as an admin, against your openBalena
kubectl -n openbalena create secret generic openbalena-device-proxy --from-literal=apiKey=<key>
```

```yaml
devicePublicUrls:
  enabled: true
  apiKeySecret: {name: openbalena-device-proxy, key: apiKey}
publicTls:
  hosts: [admin, api, devices]
```

**Rollouts (`rollouts`, ui chart).** The fleet page of the dashboard fork can update the devices of a fleet to a release
a few at a time (tab "Rollouts"). The dashboard server does this on its own, also while nobody is signed in, so it needs
an api key of an admin, as for `devicePublicUrls`:

```yaml
rollouts:
  apiKeySecret: {name: openbalena-device-proxy, key: apiKey}
```

The state is kept in the bucket `osUpdates.metadataBucket`: a rollout goes on after a restart of the pod. Run only one
replica of the ui.

**Device webhook (`deviceWebhook`).** openBalena has no hook for devices that go offline. The core chart can run a small
service that reads the state of all devices from the api every minute and POSTs an event to `deviceWebhook.url`:

| Event | When (times: `afterSeconds`) |
|---|---|
| `device.disconnected` | neither VPN nor heartbeat for 15 minutes |
| `device.reconnected` | back for 2 minutes, only after a reported `device.disconnected` |
| `device.degraded` | reachable in part for 30 minutes: only the VPN or only the heartbeat works |
| `device.update_failed` | release update aborted or rejected for 15 minutes |
| `device.recovered` | end of a reported `degraded` or `update_failed` (see `condition`) |
| `outage.started`, `outage.ended` | many devices at once (`outage`): probably the server or the network, so one event instead of one per device. Devices still affected at the end are then reported one by one |

```yaml
deviceWebhook:
  enabled: true
  url: https://backend.example.com/balena/status
  apiKeySecret: {name: openbalena-device-proxy, key: apiKey}      # an admin's api key, as for devicePublicUrls
  signingSecret: {name: openbalena-device-webhook, key: secret}   # optional
  excludeFleets: [retired]
```

```json
{
  "id": "5f0c…", "type": "device.reconnected", "condition": "disconnected",
  "since": "2026-12-23T12:01:00.000Z", "until": "2026-12-23T13:01:00.000Z", "durationSeconds": 3600,
  "device": {
    "id": 12, "uuid": "7d1f…", "name": "device-12", "fleet": {"id": 10, "name": "fleet-a", "slug": "org/fleet-a"},
    "status": "operational", "vpnConnected": true, "heartbeat": "online", "updateStatus": "done"
  }
}
```

| Field | |
|---|---|
| `id` | the same when an event is sent again |
| `type` | the event, see above |
| `condition` | `disconnected`, `degraded` or `update_failed`: what began or ended |
| `since` | when the condition began (UTC) |
| `until`, `durationSeconds` | only in events that end something (`reconnected`, `recovered`, `outage.ended`) |
| `device` | not in `outage.*`. The state at the time of the event: `status` is the api's `overall_status` (`operational`, `disconnected`, `reduced-functionality`, ...), `heartbeat` is `online`, `timeout`, `offline` or `unknown`, `updateStatus` can be null |
| `devices` | only in `outage.*`: number of devices affected, in `outage.ended` those still affected |

```json
{"id": "a41b…", "type": "outage.started", "condition": "disconnected", "since": "2026-12-23T12:01:00.000Z", "devices": 42}
```

The request is a POST with `content-type: application/json` and `x-openbalena-timestamp` (Unix seconds). With
`signingSecret`, `x-openbalena-signature` is `sha256=` and the hex HMAC-SHA256 of `<x-openbalena-timestamp>.<body>`.
2xx means delivered, 404 is ignored, everything else is sent again with every check. An event can arrive twice in
rare cases, with the same `id`. What was reported is kept in Redis; on the very first start, devices that are offline
already are not reported.

The settings, and the environment variables the chart passes to the service (`files/device-webhook.js`):

| `deviceWebhook.` | Default | Variable |
|---|---|---|
| `url` | required | `WEBHOOK_URL` |
| `apiKeySecret` `{name, key}` | required, key `apiKey` | `API_KEY` |
| `signingSecret` `{name, key}` | none, key `secret` | `WEBHOOK_SECRET` |
| `events` | all | `EVENTS` (comma-separated) |
| `fleets` | all | `FLEETS` (names or slugs, comma-separated) |
| `excludeFleets` | none | `EXCLUDE_FLEETS` (same) |
| `intervalSeconds` | 60 (at least 10) | `INTERVAL_SECONDS` |
| `afterSeconds.disconnected` | 900 | `DISCONNECTED_AFTER_SECONDS` |
| `afterSeconds.degraded` | 1800 | `DEGRADED_AFTER_SECONDS` |
| `afterSeconds.updateFailed` | 900 | `UPDATE_FAILED_AFTER_SECONDS` |
| `afterSeconds.recovered` | 120 | `RECOVERED_AFTER_SECONDS` |
| `outage.minDevices` | 10 | `OUTAGE_MIN_DEVICES` |
| `outage.minPercent` | 20 | `OUTAGE_MIN_PERCENT` |
| `outage.windowSeconds` | 600 | `OUTAGE_WINDOW_SECONDS` |

The chart sets `API_URL`, `REDIS_HOST`, `REDIS_PORT` and `NODE_EXTRA_CA_CERTS` itself. `PORT` (8093, health check) has a
default in the service.

## Many devices (thousands)

The defaults fit a few hundred devices. For more, scale the parts that hold one connection per device:

```yaml
api:
  replicas: 2          # stateless; heartbeats, log subscriptions and queues live in redis
  workers: 3
  maxOldSpaceMb: 1024  # heap per worker; workers x (heap + 200) + 100 must fit the memory limit below
db:
  poolSize: 6          # per api worker: replicas x workers x poolSize connections
  connectionLimit: 55  # optional: the DB user's limit; rendering fails if the api could exceed it
vpn:
  replicas: 2          # tunnels to a device on the other pod are forwarded between the pods
  instances: 4         # one CPU core per OpenVPN process, roughly 1000 devices each
haproxy:
  replicas: 2
redis:
  maxmemory: 2gb       # device logs: 1000 lines per device, ~0.3 MB; evicted first when full
  persistence: false   # no snapshot forks of a large, constantly changing dataset
resources:             # raise the memory limits to match (redis: maxmemory + ~50 %)
  api:   {requests: {cpu: 500m, memory: 2Gi},    limits: {cpu: "3", memory: 4Gi}}
  vpn:   {requests: {cpu: 500m, memory: 1Gi},    limits: {cpu: "4", memory: 2Gi}}
  redis: {requests: {cpu: 100m, memory: 1536Mi}, limits: {cpu: "1", memory: 3Gi}}
```

With several replicas, api and vpn are replaced one pod at a time (no surge pod, so the DB connection budget
holds), and only the devices of the replaced vpn pod reconnect. On SIGTERM the vpn drains its clients over 120 s
(`vpn.terminationGracePeriodSeconds`, 150) instead of dropping them all at once. The values above are sized for
about 4000 devices and still need a load test to confirm.

## Delta updates

openBalena has no delta server: devices download every changed image completely. `delta.server.enabled` adds one
(`images/delta`, image `ghcr.io/efriends-at/open-balena-delta`) that makes balena-engine (v3) deltas like balenaCloud:

```yaml
delta:
  server:
    enabled: true
```

Then enable deltas for a fleet (or single devices; migrated devices often bring their own override):

```bash
balena env set BALENA_SUPERVISOR_DELTA 1 --fleet <org>/<fleet>
balena env set BALENA_SUPERVISOR_DELTA_VERSION 3 --fleet <org>/<fleet>
```

How it works:

- The Supervisor asks `delta.<dnsTld>/api/v3/delta?src=<running image>&dest=<target image>` with its registry token.
  The server checks the token (signature with the api's key, pull access to both repositories).
- If the delta does not exist yet, it is generated in the background and the Supervisor gets `504`; it retries
  until the delta is ready, then downloads only the delta. The first device of a release waits for the generation,
  all others get it at once. Deltas are stored in the registry as `<dest repository>:delta-<hash>`.
- Generation pulls both images from the registry as `builder`, runs balena-engine's `/images/delta` and pushes the
  result, one build at a time, then removes the images again (no local cache). Images of a few hundred MB take
  seconds to a few minutes.
- A failed or timed-out generation (`buildTimeoutSeconds`) answers `400`, so the Supervisor falls back to a regular
  pull; the pair is retried after `failureTtlSeconds`.
- Only the Supervisor (User-Agent `Supervisor/…`) gets `504`/`4xx`. Everything else, i.e. balenaOS' host OS updater
  (`curl --fail` under errexit), always gets `200`: the delta if it exists, otherwise an empty name (regular pull).
- Only v3 deltas. `BALENA_SUPERVISOR_DELTA_VERSION=2` (rsync) is answered with `400` and is not supported.

Requirements and limits:

- The pod runs **privileged** (balena-engine daemon inside) and uses an `emptyDir` (`storageLimit`, default 40Gi) as
  engine storage, which must be on a local filesystem (overlay2, not NFS). It needs about twice the size of the
  largest image during a build.
- With `osImageCache`, pushes would fail on haproxy's registry `404` retry (registry-cache answers `500`); haproxy
  therefore sends push checks (`HEAD /v2/…/blobs/…`) to the registry only. This also applies to `balena deploy`.
- As in balenaCloud, a moved base image tag (e.g. `balenalib/…:bookworm` rebuilt upstream) makes deltas nearly as big
  as the image. Pin base images by digest to keep deltas small.

## Migrating devices from balenaCloud

Devices can be moved without reflashing, keeping their UUID. Tested with a Raspberry Pi Zero 2 W on balenaOS 7.4.0 /
Supervisor 18.2.2.

[`helmcharts/scripts/migrate-device.sh`](helmcharts/scripts/migrate-device.sh) automates the steps below. For step 2
it copies the release the device runs on balenaCloud (needs [crane](https://github.com/google/go-containerregistry/tree/main/cmd/crane)):

```bash
helmcharts/scripts/login-cloud.sh                    # once, balenaCloud (~/.balena-cloud)
helmcharts/scripts/login-openbalena.sh <dnsTld>      # once, openBalena (~/.balena-<dnsTld>; CA: --ca or helmcharts/ca-bundle-<dnsTld>.pem)
# optional, for plain `balena`: login-openbalena.sh <dnsTld> --default (back: login-cloud.sh --default)
helmcharts/scripts/migrate-fleets.sh plan --target <dnsTld> --ca <ca> [--cloud-org <handle>]   # read-only
helmcharts/scripts/migrate-fleets.sh sync --target <dnsTld> --ca <ca> [--cloud-org <handle>]   # repeatable
helmcharts/scripts/migrate-device.sh plan    <uuid> --target <dnsTld> --ca <ca>   # read-only
helmcharts/scripts/migrate-device.sh prepare <uuid> --target <dnsTld> --ca <ca>   # fleet, vars, tags, release copy, OS/Supervisor releases
helmcharts/scripts/migrate-device.sh run     <uuid> --target <dnsTld> --ca <ca> [--ssh-key ~/.ssh/id_rsa.pub]
# prepare every device of a fleet (openBalena side only)
helmcharts/scripts/migrate-fleets.sh plan-devices    --fleet <name> --target <dnsTld> --ca <ca>   # read-only
helmcharts/scripts/migrate-fleets.sh prepare-devices --fleet <name> --target <dnsTld> --ca <ca> [--limit 10] [--jobs 4]
```

`migrate-fleets.sh sync` prepares whole fleets and can be run again at any time while devices are moved: it creates
missing fleets, copies every release a device of the fleet runs or is pinned to (plus the newest and the target
release; already copied ones are skipped) and creates missing fleet variables, configuration variables, services,
service variables and tags. It never changes the release target of a fleet that already has one, and it keeps
values that differ on openBalena (listed; `--overwrite` replaces them) and deletes nothing. Releases that balenaCloud
has deleted cannot be copied; `plan` counts the devices that still run them (they get the fleet's release).
`migrate-device.sh prepare` does the same per device (its fleet's settings, its release) plus the device itself.

`migrate-fleets.sh prepare-devices` runs `sync` for one fleet and then prepares all its devices, `--jobs` at a time
(default 4). The devices stay on balenaCloud until `migrate-device.sh run <uuid>`, which is still per device. It skips
devices that are already on openBalena, prepared before (`--refresh` prepares them again), registered in another fleet
there, or that never reported an OS or Supervisor version. Failed devices are listed; run it again to continue with
what is missing. Settings added on balenaCloud after the preparation arrive with `run`; values changed since then are
kept as prepared unless `--overwrite` is given.

Before anything changes, `run` checks the device's storage: errors in the kernel log, and whether the system files the
join needs can be read. If not, it stops with `storage check: ...`. Replace the SD card first: an unreadable sector under
`openssl` can go unnoticed for years, but breaks the join halfway and leaves the device without a CA bundle.

Then `run` checks the device's CA bundle, and that the device trusts and reaches the new API and
registry with it; otherwise it stops and the device stays on balenaCloud. The join adds `balenaRootCA`, which makes
balenaOS rewrite the whole bundle. If that breaks it, the script puts the checked bundle back.

`run` backs up config.json and the app's volumes to `/mnt/data/ob-migration` on the device, joins it, rolls back to
balenaCloud if the new API stays unreachable for 10 minutes, switches the Supervisor image name, and moves the
backup into the new fleet's volumes. Once the balenaCloud app's containers are gone, the device reboots once: until
then openBalena rejects the Supervisor's first state report (it still lists the balenaCloud app), so the dashboard
shows no OS version and Reboot/Restart fail with 502. Before that reboot it removes the balenaCloud registry's image
names and the Supervisor's image rows for them (the layers stay): apps with the same uuid and release on both sides,
such as the Supervisor's own core-next/service-relay from Supervisor 20 on, kept running and were reported under the
balenaCloud names, and openBalena rejected every state report (401). The script waits until the device is online on openBalena and
runs its release. Progress on the device: `/mnt/data/ob-migration/{status,post-join.log}`. The balenaCloud record is left
alone apart from the device tag `migrated-to-openbalena` = `<UTC time> <dnsTld>` (key: `MIGRATION_TAG`), set
once the device is online on openBalena. Used on several real devices (32- and 64-bit Raspberry Pi, balenaOS 6.7.7 and
newer).

- **Device name and note** are copied. openBalena has no custom location fields, so a custom location is lost.
- **The volume backup runs as its own systemd unit** (`ob-migration-backup-<timestamp>`, output in
  `/mnt/data/ob-migration/backup.log`): balenaCloud's SSH proxy closes sessions after about a minute without output,
  which used to abort the backup of larger volumes and left the app stopped. The SSH session only waits and prints a
  line every 10 s.
- **The volumes are moved back, not copied** (a rename through `/mnt/data/docker`; `mv` to its bind mount
  `/var/lib/docker` would copy), and the backup is written in small
  portions. Copying several hundred MB back made devices reset themselves half way, probably through the 10 s hardware
  watchdog: the volume stayed incomplete and openBalena rejected the state reports. After the move the device
  therefore keeps no second copy of the volumes.
- **The old image names go only once the new app's container exists** (up to 60 min, else they stay). On a slow line the
  Supervisor had not taken the images over yet; removing their only name deleted the layers and the device downloaded
  the whole app again.
- **Files not worth moving** (old request logs etc.): `--clean-dir <dir> --clean-match <regex>` deletes the files in that
  directory of the volumes whose content matches, before the backup and while the app still runs. All others stay.
- **A volume directory with far too many files** (over 45000, counted after that cleaning) stops `run` before the
  app is stopped: copying them takes long (the app is down meanwhile), and from about 150000 files on ext4 with small
  blocks cannot create the copy at all (`No space left on device` with free space left).
  Clean it up first.
- **Old Supervisor networks** (`<app uuid>_default`) are removed before the reboot. The host OS and Supervisor apps
  have the same uuid on both sides but another app id, which the network carries as a label. With the old id the
  Supervisor repeats `Trying to create network with name: default, but a network with that name and a different
  configuration already exists` every second. Until that reboot the message is expected; a single one right after it
  is harmless. By hand, on the host:

  ```bash
  balena-engine network ls -q --filter label=io.balena.supervised | xargs balena-engine network inspect -f '{{.Name}} {{index .Labels "io.balena.app-id"}}'
  balena-engine network rm <name>   # each one whose app id is not from openBalena
  ```

Steps, in order:

1. Create the fleet on openBalena (same name and device type) and copy fleet variables, configuration variables,
   service variables and tags. Services can be created before the first deploy, so service variables can be set
   early.
2. **Copy the release the device runs from balenaCloud** instead of building it again. A new build has new layer
   digests, so every device downloads the whole app again (e.g. 137 MiB compressed per device for a 392 MiB app).
   `migrate-device.sh` creates the release (same commit), its services and images through the api, as `balena deploy`
   does, and copies each image with `crane copy registry2.balena-cloud.com/v2/<hash>@<digest>
   registry2.<dnsTld>/v2/<new hash>` (registry tokens from `/auth/v1/token` of both apis). crane copies manifest and
   blobs byte for byte, so the digests stay the same. On the device, balenaEngine pulls the new name by digest, finds
   the image ID (config digest) locally and downloads no layer, even if the device got the image as a delta and has
   another repo digest for it; the Supervisor only recreates the containers. Tested with a Raspberry Pi Zero 2 W
   (Supervisor 18.2.2, deltas on): no download, service running 9 s after the Supervisor started on openBalena.
   The copy never moves a fleet that already has a release: if the device's release is not the fleet's target, the
   device is pinned to its release (`balena device track-fleet <uuid>` later). Without copying (`--no-release-copy`),
   deploy with `balena deploy <org>/<fleet> --build` (openBalena has no cloud builder; `balena push` only works
   against balenaCloud).
3. Register the device with its existing UUID (`balena device register <org>/<fleet> --uuid <uuid> --deviceType
   <slug>`), copy device variables and tags, and create its config with `balena config generate --device <uuid>`.
4. **Make every balenaOS and Supervisor release the device reports exist on openBalena.** The api rejects the whole
   device state report (`PATCH /device/v3/state` -> 401) if it mentions a release it does not know, including the
   host OS release (`balena_os/<device-type>`) and the Supervisor release (`balena_os/<arch>-supervisor`). In the
   dashboard: BalenaOS sync with "Only versions in use" creates the host OS releases. Setting the device's Supervisor
   target to the version it already runs creates the Supervisor release.
5. **Back up the application's data volumes.** The Supervisor deletes the volumes of the old (balenaCloud) app as soon
   as it applies the new fleet. Restore them into the new app's volumes afterwards.
6. **Set the device's Supervisor target to the version it already runs** (dashboard, device page). Devices from
   balenaCloud run their Supervisor under a `registry2.balena-cloud.com` image name, while openBalena's records point
   at `registry2.<dnsTld>` (see "Host OS and Supervisor updates"). The api rejects state reports whose image names do
   not match (401). With a Supervisor target, the host updater (`update-balena-supervisor`, 15 min after boot, then
   daily) gets the same image under the openBalena name from `/v6/supervisor_release`, pulls only the manifest and
   restarts the Supervisor with it. Supervisor 19+ services (`core-next`, `service-relay`) keep the old name until they
   are recreated. Do **not** remove `core-next`: the legacy Supervisor gets its target through it. The recovery is to
   start the 18.x image again via `supervisor.conf`; it recreates the services and hands over again.
7. On the device (host OS shell), run `os-config join '<json>'` with the generated config. Add `logsEndpoint` (and keep
   `vpnEndpoint`), since `os-config` does not replace them. Once the new release runs and the balenaCloud app is gone,
   reboot (or restart `balena-supervisor`) so the Supervisor reports OS version and API port again. If the
   Supervisor's state reports keep failing with 401, remove the images' `registry2.balena-cloud.com/...` names and the
   Supervisor's `image` rows with those names (Supervisor stopped), as `migrate-device.sh` does before its reboot. Keep a copy of the old `/mnt/boot/config.json` and,
   ideally, an SSH key in `os.sshKeys` for LAN access if something goes wrong. Do not reboot right after the join:
   `update-ca-certificates` must finish first, otherwise `/etc/ssl/certs` stays incomplete and the engine cannot pull.
   Never run a second `update-ca-certificates` while `extract-balena-ca` still runs: two writers splice certificates
   into each other in `ca-certificates.crt`. Every file in `/etc/ssl/certs` is still there, but every `curl` on the
   host fails (error 77): `update-balena-supervisor` cannot reach the API (Supervisor updates stall; with a Supervisor
   20 target, core-next loops on its takeover of the legacy 18.x Supervisor) and host SSH fails ("All configured
   authentication methods failed", the device never fetches `/auth/v1/public-keys`). A spliced bundle may even parse
   and only miss roots (curl error 60). Check on the host with `curl -sS -o /dev/null https://api.<domain>/ping` (60
   or 77 = bad bundle) and by comparing `grep -c 'BEGIN CERTIFICATE'` with the certificates `openssl crl2pkcs7
   -nocrl -certfile ... | openssl pkcs7 -print_certs -noout` can read; repair with `update-ca-certificates --fresh`. `migrate-device.sh` serializes its own runs and verifies the bundle before its
   reboot (status `done-ca-broken` if it could not repair it).

`api.rootCaOnly` (default `true`) makes generated configs carry only the private root CA in `balenaRootCA`.
balenaOS' `os-config` trusts only the first certificate there, and upstream's bundle starts with the intermediate CA.
For configs generated before this option existed, replace `balenaRootCA` with the base64 of `root-ca.pem`.

## Load test

[`helmcharts/scripts/loadtest.sh`](helmcharts/scripts/loadtest.sh) starts simulated devices
([`images/loadtest-device`](images/loadtest-device), ~4 MiB each). Every device registers with a provisioning key,
fetches its OpenVPN config from `/os/v1/config` like os-config and keeps a real tunnel, serves a hello-world page on
port 80 (its public device URL, `devicePublicUrls`) and talks to the API like a Supervisor: target state polls
with ETag, state reports, log batches. Each log line starts with the device's short UUID.

```bash
helmcharts/scripts/loadtest.sh prepare --target <dnsTld> --ca <ca>    # fleet "loadtest", tag public-url=true, provisioning key
helmcharts/scripts/loadtest.sh up 50   --target <dnsTld> --ca <ca>    # Docker on this machine (NET_ADMIN + /dev/net/tun)
helmcharts/scripts/loadtest.sh logs    --target <dnsTld>              # live log of 20 devices
helmcharts/scripts/loadtest.sh status  --target <dnsTld> --ca <ca>    # online / on the VPN, per vpn pod
helmcharts/scripts/loadtest.sh check   --target <dnsTld> --ca <ca>    # GET every public URL: codes + latency
helmcharts/scripts/loadtest.sh down    --target <dnsTld> --ca <ca>    # containers + ALL devices of the fleet
helmcharts/scripts/loadtest.sh k8s 1000 --target <dnsTld> --ca <ca> | kubectl --context <other cluster> apply -f -
```

`k8s` puts 50 devices into one pod (`--per-pod`), each in its own network namespace with its own `eth0`, tunnel
and port 80, bridged and NATed to the pod's network: a node allows about 110 pods, so 1000 devices are 20 pods
(requests 100m CPU / 266Mi each). `up --per-pod <k>` does the same with Docker. Such containers run privileged;
`SIM_SUBNET` (default `10.254`, a /16) must not contain the API's or the DNS server's address.

Intervals default to the Supervisor's (poll 10 min, report 5 min, logs every minute); `POLL_INTERVAL`,
`REPORT_INTERVAL`, `LOG_INTERVAL`, `LOG_LINES` and `START_JITTER` in the environment of `up`/`k8s` change them. The
devices report `balenaOS 9.1.2` (`OS_VERSION`): the api refuses a Supervisor version without an OS version. Run
large tests from a cluster other than the one hosting openBalena; from a single machine, all tunnels share one
source IP.

## Limitations

- Tested on a single node: Docker Desktop on arm64 with Kubernetes 1.36, volumes are `hostpath`. The production
  options (RWX, co-location, ACME, `existingSecret`) are render-tested only. ACME has not been tested against a real
  domain.
- The Postgres credentials are upstream's hardcoded `docker`/`docker` (open-balena-db). The database is only
  reachable inside the cluster. Do not expose it.
- The VPN pod runs `privileged` because OpenVPN needs `/dev/net/tun` and iptables.
- Behind the edge forwarder, all clients appear with the forwarder's IP.
- There is no cloud builder. As with openBalena itself, you build locally and push with `balena deploy`. Delta
  updates need the optional delta server ([Delta updates](#delta-updates)).
- The dashboard needs direct database access through PostgREST. That is upstream's design, see
  [DIRECT_DB_ACCESS.md](https://github.com/ob-community/open-balena-ui/blob/main/DIRECT_DB_ACCESS.md). Keep it
  cluster-internal.
- Host OS / Supervisor updates: tested with one device (balenaOS 7.4.0 → 7.4.0+rev10, Supervisor 18.2.2 → 20.0.11).
  balenaOS' own updater counted parallel retries as failed installs and refused to reboot after a successful install
  (`install_attempts` in core-next's state); a manual reboot finished it. See also
  [An OS update does not start](#an-os-update-does-not-start).
- Verified end-to-end with one physical device migrated from balenaCloud (VPN, state reports, release download and
  start, device variables). Freshly provisioned images have not been tested yet.

## Releases

Each chart is versioned by `version` in its `Chart.yaml`. A push to `main` that raises it publishes the chart to
`oci://ghcr.io/efriends-at/charts/<chart>:<version>` and tags the commit `<chart>-<version>`; versions that already
exist are skipped. Pull requests run `helm lint` and render both charts.

The delta server image is versioned by `images/delta/VERSION`: a push that raises it publishes
`ghcr.io/efriends-at/open-balena-delta:<version>` (amd64 + arm64) and tags `delta-<version>`.

## License

This repository is licensed under the [GNU Affero General Public License v3.0](LICENSE), the same license as
openBalena itself.

## Credits & licenses

- [openBalena](https://github.com/balena-io/open-balena) by balena.io, AGPL-3.0.
  [`helmcharts/openbalena/files/`](helmcharts/openbalena/files) contains `haproxy.cfg` and `certs.json` adapted from
  that repository.
- [open-balena-ui](https://github.com/ob-community/open-balena-ui) and
  [open-balena-postgrest](https://github.com/ob-community/open-balena-postgrest) by the ob-community, MIT. They are
  cloned and built locally by `make ui-images`, not vendored.
