# Development notes

These notes cover how the charts map upstream openBalena onto Kubernetes, the pitfalls found along the way, and how
to update and verify the charts. For usage, see [README.md](README.md).

## How upstream works and what replaces it

Upstream openBalena is `docker-compose.yml` + `Makefile` in
[balena-io/open-balena](https://github.com/balena-io/open-balena). The components rely on a few Docker-specific
mechanisms:

| Upstream (compose) | Here (Kubernetes) | Where |
|---|---|---|
| Named volumes `certs-data` (`/certs`) and `resin-data` (`/balena`) shared by most services | One PVC `openbalena-shared`, mounted with `subPath: certs` / `subPath: balena` | `_helpers.tpl` |
| `haproxy-sidecar` uses the docker socket to attach network aliases (`api.<tld>`, `s3.<tld>`, …) to haproxy, so in-stack services reach the public hostnames | Fixed ClusterIP for the haproxy Service, plus `hostAliases` for every public hostname in each pod | `ob.hostAliases`, `haproxyClusterIP` |
| haproxy resolves backends via Docker DNS `127.0.0.11` and short names | `resolvers cluster-dns` with `parse-resolv-conf`, FQDN backends `<svc>.<ns>.svc.cluster.local` | `files/haproxy.cfg` (rendered with `tpl`) |
| `depends_on` start order | Init container `wait-for-certs` blocks until cert-manager has written `/certs` | `ob.waitForCerts` |
| `configure-balena.sh` (open-balena-base) generates `TOKENS_CONFIG` secrets at runtime into `/balena/<tld>.env` | Helm-generated Secret `openbalena-secrets` (via `lookup`, stable across upgrades, `resource-policy: keep`). Env vars take precedence in `configure-balena.sh` | `templates/secret.yaml` |
| vpn gets `API_HOST` from the shared env file that the api writes first (race) | `API_HOST` set explicitly on the vpn | `core.yaml` |
| `src/cert-manager` image = upstream image + `COPY certs.json keys.json` | Stock `balena/cert-manager` image with both files from a ConfigMap at `/opt/*.json` | `pki.yaml` |
| `src/haproxy` image = upstream image + `COPY haproxy.cfg` | Stock `balena/open-balena-haproxy` image with the config from a ConfigMap | `haproxy.yaml` |
| haproxy publishes 80/443/1936 on the host | Service `ClusterIP` + `edge/compose.yaml` (socat) on the host (reason below) | `edge/` |
| `cap_add: SYS_ADMIN, SYS_RESOURCE`, apparmor unconfined on api/registry/s3/haproxy | Dropped. These are leftovers from the systemd-in-container era; the s6-overlay images run fine without them | |
| vpn: `NET_ADMIN` + `devices: /dev/net/tun` | `privileged: true` (Kubernetes has no `devices:`) | `vpn.privileged` |
| `BALENA_DEVICE_UUID` used as haproxy stats password | Separate generated `HAPROXY_STATS_PASSWORD` (setting `BALENA_DEVICE_UUID` would change the TLD in `configure-balena.sh`) | `haproxy.cfg` |

Additions to `haproxy.cfg`: a route `admin.` / `dashboard.` → Service `ui` (503 until the dashboard chart is
installed).

### Why port 443 needs L4

The `tcp-router` frontend in `haproxy.cfg` inspects the first bytes of each connection:

- TLS with SNI `tunnel.*` → TLS termination → vpn CONNECT proxy `:3128`
- other TLS → HTTPS frontend, routed by Host header (api, registry2, s3, ca, ocsp, minio, admin)
- no TLS → OpenVPN on the vpn pod (`:443`, PROXY protocol v2)

An HTTP ingress controller cannot do this, so haproxy itself is the entry point.

## Pitfalls (each one bit us)

- **Image `VOLUME`s must be mounted exactly.** `balena/open-balena-db` declares `VOLUME /var/lib/postgresql/data`.
  Mounting the PVC at the parent `/var/lib/postgresql` made Docker create an *anonymous* volume for the real data dir,
  and all data was lost on the next container restart. Check with
  `docker image inspect <img> --format '{{json .Config.Volumes}}'`. Declared volumes: db
  `/var/lib/postgresql/data`, s3 `/export`, ca `/pki`, haproxy `/certs`, cert-manager `/etc/letsencrypt`
  (`/var/lib/letsencrypt` is scratch). `PGDATA` points to a subdirectory so `initdb` never sees `lost+found`.
- **PostgREST caches an empty schema.** If it connects while the db is still starting (e.g. after a Docker Desktop
  restart), it loads 0 relations and answers 404 for every table. The ui then fails with
  `Bootstrap lookup failed (404)`. The fix is an exec probe on PostgREST's internal port: 401 means healthy (anon),
  404 means broken, so the pod is restarted.
- **Start-up after a Docker Desktop restart.** All pods start at once. vpn, registry, s3 and ui exit once or twice
  until api/db/s3 are up, then Kubernetes restarts them. Everything is green after ~1–2 minutes. The api briefly
  returns 500 after a db pod restart while its pool reconnects.
- **cert-manager tries AWS PCA first** (`Unable to locate credentials`, `aws sts get-caller-identity`) for every
  certificate before it falls back to the internal cfssl CA. This is harmless but adds ~1–2 min to the first start.
  `/certs/.ready` appears when it is done.
- **Docker Desktop LoadBalancer = localhost only.** k8s `LoadBalancer` Services are published on `localhost`, not on
  the LAN IP. Plain `docker run -p` ports are published on all interfaces, which is why the edge forwarder exists. It
  relays to the haproxy ClusterIP, which is routable from containers in the Docker Desktop VM.
- **Privileged ports from the LAN.** Without Docker Desktop's "Allow privileged port forwarding to external machines",
  connections to ports < 1024 on the LAN IP are reset. Ports ≥ 1024 and localhost still work, which makes this
  confusing to debug.
- **nip.io and DNS rebinding.** Many routers return empty answers for public names that resolve to private IPs.
  `dig @1.1.1.1` works but the system resolver does not. Use `/etc/resolver/nip.io` on macOS.
- **macOS trust.** `security add-trusted-cert` imports only the **first** certificate of a PEM file. `ca-bundle.pem`
  starts with the intermediate "Server CA", which macOS does not accept as a trust anchor. Import `root-ca.pem`.
  Check with
  `security verify-cert -c leaf.pem -p ssl -s admin.<tld>`.
- **Docker daemon trust.** Docker Desktop reads `~/.docker/certs.d/<registry>/ca.crt` only when it starts, so restart
  it after `make docker-ca`. Before that, `balena deploy` builds and creates the release, then fails the push with
  `x509: certificate signed by unknown authority`.
- **Dashboard images are amd64-only upstream** (`obcommunity/*`). They run under emulation at best, so we build them
  from the tagged sources (`make ui-images`). Docker Desktop's Kubernetes uses the local image store, so no registry
  is needed (`imagePullPolicy: IfNotPresent`).
- **Corrupted image layer after a Kubernetes reset.** coredns crashed with `exec format error` because its binary was
  0 bytes in the local layer store (`docker save` reported a checksum failure). A plain re-pull reused the broken
  layer. The fix was to scale coredns to 0, `docker rmi`, pull again, and scale back. Until coredns runs, Docker
  Desktop also does not install its storage-provisioner/vpnkit-controller, so every PVC stays `Pending`.
- **Worker count = node CPU count.** open-balena-api forks `NUM_WORKERS` node.js workers (~220 MiB each), and the
  default is `os.cpus().length` of the **node**. Its confd template sets `NUM_WORKERS=` (empty) in production mode,
  and `entry.sh` re-exports `config/env`, so the env var from compose/k8s is silently ignored. On a 10-core machine
  that meant 12 node processes and 1.5 GiB for the api (3.4 GiB peak). The chart overrides the container command:
  `sed` patches that template line to `{{getenv "NUM_WORKERS"}}`, then it `exec`s the image's original
  ENTRYPOINT+CMD. Since api 53 that CMD loads `config/env` (`/command/envfile /usr/src/app/config/env …/entry.sh`),
  before it `entry.sh` did; the chart handles both, so a rollback works. Re-check this after api upgrades. The
  vpn behaves the same way (`VPN_INSTANCE_COUNT` defaults to the core count), but its template honours the env var.
  With 2 workers and 2 instances: api ~480 MiB, vpn ~420 MiB.
- **The api's environment changed with v53.** Up to v52 the api process got only the variables of its confd template,
  which hardcoded `DB_POOL_SIZE=60` and did not pass on `RATE_LIMIT_FACTOR`: `db.poolSize` had no effect, and an api
  behind a database role with a connection limit answered 401/500 ("too many connections") under load. v53 passes the
  whole container environment. The chart now sets the pool size for both and no longer sets `RATE_LIMIT_FACTOR` (it
  was 1000 and would have raised the login limit from 10 to 10,000 tries).
- **LimitRange on target clusters.** Some clusters enforce `maxLimitRequestRatio.memory: 2` and default to a 256Mi
  limit for containers without resources, which would OOM api/vpn. All containers, including init containers and the
  hook job, therefore set explicit resources with a ratio of exactly 2. Test procedure: copy the LimitRange into a
  scratch namespace, turn every rendered pod template into a `Pod`, and `kubectl apply --dry-run=server` them. The
  LimitRanger admission runs on dry-run. A pod with ratio 3 was rejected as a control.
- **Built-in browser panes of some tools block the dashboard's JS** (`ERR_BLOCKED_BY_CLIENT`). Test in a normal
  browser.
- **`balenaRootCA` with the intermediate first (`api.rootCaOnly`).** The api returns the file from
  `NODE_EXTRA_CA_CERTS` (`/etc/ssl/certs/balenaRootCA.pem`) as `balenaRootCA`. Upstream's `configure-balena.sh` fills
  it from `ca-bundle.pem` (Server CA, then Root CA) unless `ROOT_CA` is set. `os-config` (1.2.11 on balenaOS 7.4)
  builds its TLS client from the first certificate only, so `os-config join`/`update` failed with
  `unable to get issuer certificate` against `/os/v1/config`. The api container now exports `ROOT_CA` from
  `root-ca.pem` before `s6-init` (private certs only), which takes upstream's legacy `ROOT_CA` path. Root only is
  enough everywhere because haproxy serves the full chain.
- **haproxy never reloads certificates (upstream image).** `/monitor_certs.sh` runs as user `haproxy` and sends
  SIGUSR2 to the PID of `sudo` (root), which fails with `can't kill pid ...: Operation not permitted`. Certificate
  changes only take effect after a restart. The `publicTls` wrapper runs as root and signals the haproxy master
  (`pgrep -o -x haproxy`) itself. Tested: replacing the Secret was served after about 120 s (kubelet secret sync plus
  the 60 s loop).
- **`publicTls` SNI selection.** `crt "${CERT_CHAIN_PATH}" crt /certs/public/` on the https frontend: the private
  chain stays the default certificate, and haproxy prefers the exact SAN match of the public certificate over the
  private wildcard. `/certs/public` is an emptyDir (memory), so the key never lands on the shared volume.
  - **Key type matters.** haproxy first looks for an exact SNI match, but if that certificate is RSA and the client
    supports ECDSA, it takes an ECDSA wildcard instead. openBalena's own certificates are ECDSA, so an RSA
    Let's Encrypt certificate was only served to RSA-only clients (`openssl s_client -sigalgs RSA+SHA256`) and
    browsers kept getting the private one. The Certificate requests an ECDSA P-256 key.
  - **The emptyDir is sticky (1777).** On nodes with `fs.protected_regular` (not Docker Desktop), root may not
    write a file owned by another user there. The first version chowned the PEM to `haproxy`, and the restarted
    container crashed with "Permission denied" plus "no start line". The PEM stays root-owned, mode 640, group
    `haproxy`.

## Migrating a device from balenaCloud (notes from the first one, 2026-11-29)

- `os-config join` strips only the keys listed in the device's `/etc/os-config.json` (`applicationId`, `deviceType`,
  `appUpdatePollInterval`, `listenPort`, `apiEndpoint`, `registryEndpoint`, `deltaEndpoint`, `mixpanelToken`,
  `apiKey`, `version`, `deviceApiKey`, `registered_at`, `deviceId`, `balenaRootCA`) and then shallow-merges the
  passed JSON. `uuid`, `userId`, `vpnEndpoint`, `logsEndpoint` and `os` survive unless passed explicitly; `os` is
  replaced as a whole. It fetches `/os/v1/config` before writing anything, so a TLS or API error leaves the device
  untouched.
- The SSH session through balenaCloud drops when `os-config` restarts openvpn. A delayed `reboot` scheduled in the
  same command fired before `extract-balena-ca`'s `update-ca-certificates` finished: `/etc/ssl/certs` had 91 of ~257
  entries and no `ca-certificates.crt`, and balenaEngine failed with `x509: certificate signed by unknown authority`.
  The script then reports "already installed" forever. Fix: `update-ca-certificates --fresh` and a reboot.
- State report 401: `state-patch-v3` loads every reported release by commit (any app) and throws `UnauthorizedError`
  if one is missing. Supervisor 18 reports the host OS release and its own release with balenaCloud's app UUIDs.
  The dashboard's OS sync keeps balenaCloud's UUIDs and commits, so syncing those exact versions fixes it. The
  Supervisor app is only synced by `POST /device-supervisor-target` (device page), not by the catalog sync.
  Leftover old app containers or images cause the same 401 until removed.
- The Supervisor removed the old app's volume when switching to the new fleet. The application regenerated its key
  material. Back up `/var/lib/docker/volumes/<appId>_<volume>/_data` before the join.
- The CLI's `balena config generate --device` prints the full config (including `deviceApiKey`) even with
  `--output`.

## Host OS / Supervisor updates on openBalena (notes from 2026-11-30)

- **Supervisor auth to foreign registries.** `fetchImageWithProgress` in the Supervisor always passes
  `authconfig: {username: d_<uuid>, password: deviceApiKey, serverAddress: <registry of the image>}`. balenaCloud's
  registry rejects openBalena's device keys -> `unauthorized` for every balena_os image, although they are public
  (an anonymous token works). Fix: image locations on `registry2.<dnsTld>` plus the pull-through cache. The api
  grants pull tokens by `is_stored_at__image_location $endswith v2/<hash>`, so device credentials work once the
  record exists; public balena_os apps even get anonymous pull tokens.
- **Cache wiring.** Upstream's registry image has a proxy mode (`REGISTRY2_PROXY_ENABLED`, drops token auth). haproxy
  `registry-backend`: `balance first`, `option redispatch`, `retry-on 404`, `retries 1`, both servers with a huge
  `maxconn` so normal traffic always hits the real registry. Verified: manifest and blobs by digest, digests unchanged,
  second hit served from cache (0.05 s vs 0.8 s); own releases still come from the normal registry.
- **State report vs. image names.** `state-patch-v3` matches reported service images by exact
  `is_stored_at__image_location` (and content hash). After moving balena_os images to `registry2.<dnsTld>`, devices
  that run the same digest under the balenaCloud name are rejected (401) until the name changes: the host updater
  (via `supervisorReleaseCompat`) for the legacy Supervisor, container recreation for Supervisor 19+ services.
  Pulling the new name only adds a tag; the Supervisor does not recreate containers for an unchanged image ID.
- **`/v6/supervisor_release`.** Not part of openBalena's v6 translation (401 for an unknown resource). The compat
  sidecar queries `/v7/device` with the caller's (device) key through haproxy (`https://api.<dnsTld>`, CA from
  `/certs`): calling `http://127.0.0.1` gets a 301 because the api does not trust that hop as a proxy.
- **Supervisor 20 layout.** Release with services `core` (the classic Supervisor, run by the host as
  `balena_supervisor` from `/etc/balena-supervisor/supervisor.conf`), `core-next` (Rust) and `service-relay`. The
  classic Supervisor gets its target through `core-next` (`/mnt/root/tmp/helios.sock`): removing `core-next`
  deadlocks it ("Target state poll failed ... helios.sock"). Recovery: put the 18.x image back into
  `supervisor.conf` and restart; 18.x recreates the services from the api target and hands over again.
- **Host OS update.** core-next runs balenahup's `upgrade-2.x.sh` (errexit, `curl --fail`) with `--no-reboot`. It asks
  `deltaEndpoint` first, so a 404 there aborted the update (hence `delta.stub`). During the long install core-next
  retried in parallel ("os-update.service was already loaded"), counted each as a failed install and stopped at
  `install_attempts: 3` ("too many failed installs, check device") without rebooting, although the new partition
  was complete. Counter: `23_state` volume, `contents/0/host/releases/<commit>/hostapp`.

## Dashboard notes

- Only [ob-community/open-balena-ui](https://github.com/ob-community/open-balena-ui) is maintained. The other
  community dashboard, [Razikus/open-balena-dashboard](https://github.com/Razikus/open-balena-dashboard), has had no
  commits since 2021 and does not support the current API, so it is not included. There is no official balena
  dashboard for openBalena.
- The old [ob-community/open-balena-helm](https://github.com/ob-community/open-balena-helm) chart (api v35,
  systemd-era, last change 2025) is useful only as a reference.
- The ui injects its `REACT_APP_*` config at **runtime** into the HTML, so one image works for any domain.
- `REACT_APP_OPEN_BALENA_API_VERSION` must be the exact api version. The Makefile derives it from `images.api`.
- The ui's support for api v47+ is not explicitly listed upstream, but it worked against v52.2.3 (login, fleets).
- Remote SSH in the browser uses the vpn's CONNECT proxy on `vpn:3128` (no PROXY protocol). It has not been tested
  with a device yet.
- `open-balena-helper` (provisioning image downloads, the `/v6/supervisor_release` rewrite for legacy Supervisor
  clients) and `open-balena-remote` (legacy) are not deployed. The native Host OS / Supervisor target flow of the
  dashboard does not need the helper.

### Host OS / Supervisor updates

- The dashboard syncs metadata from `api.balena-cloud.com` into a local application/release graph in the `balena_os`
  organization. On API ≥ v46.1 it also stores `device-type.json` documents in a **private** bucket
  (`balena-os-metadata`) and serves them at `GET /balena-os/device-types/...` on the ui. open-balena-api reads them
  from there through `OPEN_BALENA_OS_METADATA_URL`. We point that URL at the cluster-internal
  `http://ui.<ns>.svc.cluster.local`, so stored references survive domain changes.
- The `balena_os` organization cannot be created via the API. `openbalena-ui/templates/bootstrap-org.yaml` is an
  idempotent Helm hook Job that inserts the organization and the membership with `psql` once the API has migrated the
  schema and created the user.
- MinIO creates buckets from `BUCKETS` (`s3.buckets` in the core chart) as private on every start, so adding the
  bucket to an existing install only needs the s3 pod to restart.
- Server routes, useful for testing without a browser (Bearer token from `POST https://api.<tld>/login_`):
  `GET /balena-os/catalog`, `POST /balena-os/sync` with `{"mode": "latest-and-in-use" | "single" | ...}`,
  `GET /balena-os/status`.
- `CONTRACT_ALLOWLIST` (`contractAllowlist` in both charts, `CONTRACT_ALLOWLIST=` in the Makefile) restricts device
  types. **The sync needs it at the moment.** Without it, the sync covers all ~147 device types and aborts within a
  second with `Catalog release 2.38.3+rev10.prod requires unavailable non-invalidated revision 0.` The cause is
  `expandBalenaOsRevisionChain` in open-balena-ui `server/balenaOsSync.ts`, which demands every earlier `+revN` of a
  selected release. Legacy device types (e.g. `aio-3288c`) don't have them in balenaCloud's catalog. This is worth
  reporting upstream.
- **`WEBRESOURCES_S3_*` breaks the metadata read-back.** Upstream compose configures the API's S3 WebResource handler.
  It returns every WebResource as a presigned `https://s3.<tld>/web-resources/...` URL instead of the stored href. The
  sync then fails with `Device-type metadata reference for <slug>, release <id>, failed OData read-back.` We therefore
  don't set `WEBRESOURCES_S3_BUCKET`/`_REGION` on the api (`api.webResourcesS3: false`). Pine's `optionalVar` treats the
  empty values from confd as unset, so the handler is not registered. The trade-off is that multipart file uploads
  through the API (release assets) are unavailable.
- Verified on 2026-11-16 with a 7-type allowlist (raspberrypi3, raspberrypi3-64, raspberrypi0-2w-64,
  raspberrypi4-64, raspberrypi5, generic-aarch64, generic-amd64). The sync completed with 111/111 records, and
  `/device-types/v1/<slug>` serves the synced build. The first sync also left one asset that the next sync repaired
  (idempotent).
- Because the superuser is a member of `balena_os`, `balena fleet list` also shows the Host OS apps
  (`balena_os/raspberrypi3`, `balena_os/balenahup`, …). This is expected, so don't deploy to them.
- `CONTRACT_ALLOWLIST` on the API limits which device types the API offers (`balena device-type list`). Existing fleets
  keep working.

## Production options (implementation notes)

- **Co-location** (`storage.colocateSharedPods` / ui `colocateSharedPods`) uses a required `podAffinity` on the
  component labels of all pods that mount the shared volume. The first pod schedules because Kubernetes accepts a pod
  that matches its own affinity term when no other pod matches. This was verified in an empty namespace. The
  component list exists twice, in `ob.sharedComponents` (core) and `obui.podScheduling` (ui). Keep the two in sync.
- **ACME** only passes `ACME_EMAIL` and `CLOUDFLARE_API_TOKEN`/`GANDI_API_TOKEN` to the stock balena cert-manager.
  certbot then issues `*.<tld>` via DNS-01, and `/certs/export/chain.pem` switches to `public/`. Internal certs (api
  token signing, vpn) still come from the private CA. This is untested against a real domain.
- **`existingSecret`** skips the generated Secret completely. `scripts/generate-secret.sh` must produce the same keys
  as `templates/secret.yaml`. This was checked by diffing its key set against a chart-generated Secret.
- With default values the new templates render byte-identical pod specs. `make install install-ui` replaced no pods on
  the existing install.

### Static NFS volumes (`storage.nfs`)

- Each claim gets a PV `<namespace>-<name>` with `claimRef` and the PVC gets `volumeName` and `storageClassName: ""`,
  so nothing else can grab it. The PV advertises RWO+RWX and the claim picks one, with `sharedAccessMode` for the
  shared volume. `Retain` plus `helm.sh/resource-policy: keep` means uninstall never deletes data.
- Verified on Docker Desktop: all six claims became `Bound` to the right PV and path. Binding does not need a
  reachable NFS server, only mounting does. A trailing `/` in `basePath` is trimmed.
- Not verified: mounting against a real NFS export, in particular `root_squash`. `open-balena-db` (Postgres) and
  `open-balena-s3` (MinIO) chown their data dirs as root on first start.

### External database (`db.external`)

- The api builds `DATABASE_URL` in its confd template from `DB_USER`/`DB_PASSWORD`/`DB_HOST`/`DB_PORT`/`DB_NAME`.
  Connection options can only be passed by appending them to `DB_NAME`. For TLS without verification the chart uses
  `?sslmode=no-verify`, because node-postgres treats `require` as verify-full. libpq clients (PostgREST, psql in the
  bootstrap job) get `sslmode=require`.
- The schema is fixed to `public` (`PG_SCHEMA=public` in the api's env template), so use a dedicated database.
- Tested on 2026-11-18 against a separate `postgres:18` with `ssl=on` and a self-signed cert. The user was a
  **non-superuser** owning its database. Results: 54 tables migrated, `admin` and `balena_os` organizations,
  `global-admin` role, all api and PostgREST connections `ssl = t`, fleet create, `balena deploy`, and an OS sync of
  125/125. Switching back to the bundled db reattached the kept PVC with the old data.
- The CLI token from another database is invalid after switching. Run `make login` again.
- **`CONTRACT_ALLOWLIST` pitfall, found with the fresh database:** the allowlist is applied per contract type
  (`arch.sw`, `hw.device-family`, `hw.device-manufacturer`, `hw.device-type`). With only `hw.device-type/...` entries,
  arch, family and manufacturer are reduced to 0, and every device type fails with `Failed to synchronize <slug>`.
  On an existing database this goes unnoticed, because the device types are already there.
- **PostgreSQL 15 (`db.external.pg15Compat`), found on 2026-11-28 with a provider's managed PG 15.15.**
  `balena-init.sql` creates `scheduled_job_run_start_timestamp_idx` on
  `DATE_TRUNC('milliseconds', "start timestamp", 'UTC')`. The 3-argument `date_trunc(text, timestamptz, text)` only
  became IMMUTABLE in PG16, so the whole init transaction fails on 15. Concurrent workers can also hit a deadlock or
  duplicate-key error, which is only noise. The workaround has two parts:
  - The init container `pg15-compat` creates an IMMUTABLE SQL wrapper `public.date_trunc` with the same signature and
    runs `ALTER ROLE CURRENT_USER SET search_path = public, pg_catalog`. pg_catalog is only searched first when it is
    not listed explicitly, so this lets the wrapper win.
  - pinejs runs `SET search_path TO "$PG_SCHEMA"` on every new connection, which would undo the role setting
    (implicit pg_catalog first again). With the option enabled, the api command deletes the `PG_SCHEMA=` line from the
    confd template, so pinejs skips that statement.
  - With a fixed `'UTC'` zone the result is deterministic, which is why PG16 marks the function immutable. The index
    then references `public.date_trunc` and survives a later dump/restore to PG16+ together with the function.
  - Verified locally against `postgres:15` (TLS, non-superuser):
    - Fresh database: 54 tables. `contractSync` scheduled job runs succeed and the 7 allowlisted device types are
      synced.
    - Database left half-initialized by a failed start (16 tables): after enabling the option it also reaches 54
      tables and the api becomes ready.

### Traefik passthrough (`haproxy.traefikPassthrough`)

Tested on 2026-11-16 on Docker Desktop with the Traefik Helm chart 42.3.0 (Traefik v3.7.17), chart defaults, the same
as on a stock k3s:

- A normal Ingress on `websecure` is still terminated by Traefik (default cert, `X-Forwarded-Proto: https`). Unknown
  SNI also stays with Traefik.
- `api.`, `registry2.`, `admin.`, `s3.` are passed through. The presented cert is openBalena's and verifies against
  its private CA (`ssl_verify_result=0`).
- `tunnel.` returns `407` without auth. With auth, `CONNECT <uuid>.balena:22222` returns `200 Connection Established`
  plus the banner from the test device.
- A real OpenVPN client (alpine `openvpn`, device credentials from `balena config generate`) connected through the
  non-TLS `HostSNI(*)` catch-all and stayed connected for over 3 minutes. Traefik's 60 s entrypoint `readTimeout`
  does **not** cut these TCP connections, so no Traefik change is needed.
- **Test-client pitfall:** the server runs `compress lzo`. A client without `compress lzo` gets
  `Bad LZO decompression header byte` on the server. Its keepalive pings are then dropped, and the server's
  `ping-exit 60` disconnects it every 60 s. That looks exactly like a proxy timeout, but isn't one. balenaOS clients
  are configured correctly.
- `--reuse-values` from older releases leaves `traefikPassthrough.entryPoints` null. The template falls back to
  `[websecure]`.

## Updating versions

1. Look up the pinned versions in upstream `docker-compose.yml` for the new openBalena release and update
   `images.*` in `helmcharts/openbalena/values.yaml` and `appVersion` in `Chart.yaml`.
2. Diff upstream `src/haproxy/haproxy.cfg` and `src/cert-manager/certs.json` against `helmcharts/openbalena/files/`.
   Re-apply the k8s changes: the resolver, FQDN backends, stats password, and the ui route.
3. Diff the env/`HOSTS_CONFIG`/`TOKENS_CONFIG` of each service. New `:hex` tokens must be added to
   `templates/secret.yaml`.
4. Dashboard: bump `UI_VERSION` / `POSTGREST_VERSION` in the Makefile and the image tags in
   `helmcharts/openbalena-ui/values.yaml` (upstream tags) and `helmcharts/values.localdev.yaml` (`local/*` tags),
   then run `make ui-images install-ui`.
5. Run the verification checklist below.

## Verification checklist

```bash
cd helmcharts
make status                                         # all pods 1/1
curl -s https://api.<tld>/ping                      # OK (after trusting the CA)
eval "$(make cli-env)"; make login; balena whoami
balena fleet create t --type raspberrypi4-64 --organization admin
(cd some-app && balena deploy admin/t --build)      # release status "success"
kubectl --context docker-desktop -n openbalena delete pod -l app.kubernetes.io/component=db
balena fleet list                                   # fleet still there (persistence)
# restart Docker Desktop -> all pods recover on their own within ~2 min
# browser: https://admin.<tld> -> login with `make showpass`
```

Last full run: 2026-11-16, Docker Desktop on Apple Silicon, Kubernetes v1.36.1. All steps passed, but no physical
device was connected.
