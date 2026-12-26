# BloomingEdge Run Books

## Distributed Poller Group Assignment

Purpose: prevent device status flapping between Triad and edge pollers.

### Group Policy

Use non-zero groups for edge sites.

* `0` = Triad/core only
* `1` = LOM edge site
* `2` = LOU edge site
* `3` = next edge site (choose and document site code)

Do not leave edge-only devices in group `0`.

### Configure Groups In Triad Console

Use the AWS Triad LibreNMS GUI to enforce single ownership per site/subnet.

1. Create site poller groups in the console:
	1) `1 = LOM`
	2) `2 = LOU`
	3) `3 = next site`
2. Keep `0` for Triad/core devices only.
3. For each edge device, open device edit settings and set `Poller Group` to the site's non-zero group.
4. Ensure the edge poller container at that site is deployed with the same group value (`SIDECAR_GROUP`).
5. Re-check that no edge subnet devices remain in group `0`.

Result: Triad and edge do not both ping/poll the same edge devices, which prevents status bouncing.

### Deploy Poller With Group

Before opening the main menu or running `poller-deploy`, securely back up the repository `.env` and review it
afterward: legacy startup synchronization replaces every matching local value with the `env_example.txt` entry,
even when the template has not changed. Direct `app-gateway` and `app-gateway-dashboard` commands bypass it.

Menu wizard:

1. Run `bash scripts/edge-node-ops.sh`
2. Open `2) LibreNMS Poller Agent`
3. Select `2) Deploy/Re-Deploy Poller Agent`
4. Set `Poller group` to the site value (for example `1` for LOM)

Direct CLI:

```bash
bash scripts/edge-node-ops.sh poller-deploy --poller-group 1
```

Short form:

```bash
bash scripts/edge-node-ops.sh poller-deploy -g 2
```

Both commands still prompt for deployment details. Enter the intended value at the **Poller group** prompt:
leaving it blank uses `LIBRENMS_POLLER_GROUP` from the invoking environment (default `1`), even if `-g 2` was
supplied. Verify `SIDECAR_GROUP` after deployment. The operations script does not source repository `.env` values.
Likewise, a blank Redis host uses its configured default, not a different DB host entered at the prompt; enter the
Redis host explicitly when needed. The DB and Redis port prompt defaults are `3306` and `6379`; the corresponding
`LIBRENMS_POLLER_*_PORT` entries in the template do not change these prompt defaults.

### Verify Poller Group In Container

```bash
docker exec -it librenms-dispatcher-agent env | grep -E '^SIDECAR_GROUP='
```

Expected output example:

```text
SIDECAR_GROUP=1
```

### Validate Device Assignment On Triad DB

Run on Triad host:

```bash
docker exec -it triad-mariadb sh -lc 'ROOTPW="${MYSQL_ROOT_PASSWORD:-$MARIADB_ROOT_PASSWORD}"; mariadb -uroot -p"$ROOTPW" librenms -e "SELECT device_id,hostname,poller_group,status,last_polled,last_ping FROM devices WHERE hostname=0x31302E302E31302E3331;"'
```

Replace the hostname hex value for other devices as needed.

### Troubleshooting: Up/Down Flapping

Symptom:

* Device status alternates Up/Down with different poller names in eventlog.

Cause:

* Device is in group `0` or overlapping group scope, and Triad plus edge pollers both write status.

Fix:

1. Move device to correct non-zero edge group.
2. Redeploy the edge poller and explicitly enter the matching group at the prompt.
3. Ensure Triad poller scope excludes that edge group.
4. Confirm eventlog shows checks from the site poller only (no alternating Triad poller name).

## Internal Apps Gateway

### Purpose and boundaries

The optional Caddy Layer 4 gateway gives an approved LAN endpoint a TCP path to selected AWS-hosted applications
without installing NetBird on that endpoint. The firewall answers local split-horizon DNS queries; it is not an
inline HTTPS proxy. The client connects to the edge node, which routes a separate upstream TCP connection through
the edge node's existing NetBird agent to `100.115.206.224:443`. The original TLS stream passes through unchanged,
and the existing AWS Caddy remains the TLS termination point.

```mermaid
flowchart LR
  Client["Client without NetBird"] -->|"DNS query for approved FQDN"| DNS["Existing site firewall DNS"]
  DNS -->|"Site-local edge IP answer"| Client
  Client -->|"HTTPS over TCP/443, original SNI"| Gateway["Caddy L4 on edge LAN IP"]
  Gateway -->|"Fixed upstream TCP/443"| HostNB["Existing host NetBird agent"]
  HostNB -->|"Encrypted existing overlay"| AWS["AWS ingress 100.115.206.224:443"]
  AWS -->|TLS termination and host routing| Apps["Internal applications"]
  NBClient["Existing NetBird client"] -->|"Existing direct path; unchanged"| AWS
  Client -.->|"Ordinary LAN/WAN traffic; unchanged"| Firewall["Site firewall"]
```

The gateway uses its own `edge-app-gateway` Compose project and `bcl-app-gateway` container. It uses host networking
but binds only to the configured site LAN IPv4 address. It has no published Docker ports, DNS listener, HTTP server,
or TLS certificate store. A fixed upstream prevents client-controlled destination selection. Unmatched, malformed,
plaintext, and missing-SNI connections are routed to a close handler.

An SNI allowlist is not a full authorization boundary. HTTP Host/authority values can differ from TLS SNI; HTTP/2
connection coalescing, Encrypted ClientHello, clients with no SNI, and HTTP/3/QUIC can affect behavior. AWS ingress
and applications must continue enforcing host routing, authentication, authorization, and production/test
separation. AWS normally sees the gateway's NetBird source address, not the original LAN client address. Do not add
PROXY protocol without a separately approved compatible AWS change. caddy-l4 is experimental and can introduce
breaking changes.

### Commands and configuration

Run gateway commands directly to avoid the legacy `.env` synchronization path:

```bash
bash scripts/edge-node-ops.sh app-gateway status
bash scripts/edge-node-ops.sh app-gateway catalog
bash scripts/app-gateway-ops.sh status
```

The gateway helper does not source shell configuration or the LibreNMS `.env`. Compose receives only
`app-gateway/gateway.env` through an explicit `--env-file`; ambient `APP_GATEWAY_*` and `COMPOSE_*` variables are
cleared for gateway Compose operations. Site configuration lives outside `env_example.txt` and is not changed by
bootstrap or repair. The interactive edge-node menu and other legacy direct commands retain startup `.env`
synchronization; use the direct gateway or dashboard commands when you need to avoid that side effect.

Initialize only after confirming the target host:

```bash
# Louisville
bash scripts/edge-node-ops.sh app-gateway init --site LOU

# Lombard (run instead of the Louisville command)
bash scripts/edge-node-ops.sh app-gateway init --site LOM
```

Initialization creates a mode-`600` `app-gateway/gateway.env`, defaults to disabled, selects no apps, builds no
image, and starts no container. It fails instead of replacing existing settings. Configuration edits create
mode-`600` backups. The approved hostname inventory is in `app-gateway/applications.conf`; its six entries are
inventory only, and applications must be enabled explicitly.

For interactive selection, run `bash scripts/edge-node-ops.sh app-gateway menu` and select **5) Enable application**
or **6) Disable application**. Choose a numbered catalog entry; test applications are explicitly identified.
Confirm the configuration change, then separately choose whether to deploy the gateway. Deployment interrupts
active connections; declining leaves the saved configuration pending. An enabled gateway must retain at least
one application. After deploying a hostname change, review dashboard health overrides for removed apps and
redeploy the dashboard separately so its inventory matches the gateway.

Example (select only hostnames already approved for the pilot):

```bash
bash scripts/edge-node-ops.sh app-gateway enable robin.internal-apps.aws.internal.bloomingcolor.com
# Test application requires both an explicit test opt-in and confirmation:
bash scripts/edge-node-ops.sh app-gateway enable robin-test.internal-apps.aws.internal.bloomingcolor.com --allow-test
bash scripts/edge-node-ops.sh app-gateway enable-gateway
bash scripts/edge-node-ops.sh app-gateway validate
```

In noninteractive use, add `--yes` to each mutating command; test hostname enablement also requires
`--allow-test`. To use port `8443` during an isolated pilot:

```bash
bash scripts/edge-node-ops.sh app-gateway set-port 8443 --yes
```

The production listener defaults to TCP/443. Do not select an app or enable the gateway until approvals are
recorded. `disable-gateway` stops the gateway container and marks desired state disabled. `stop` stops only the
current container but leaves desired state enabled. A configuration edit does not affect the running Caddy process
until `apply`/`deploy` is explicitly run.

### Preflight, baseline, build, and pilot

Do not run the general bootstrap or repair mode as part of this procedure. They can change packages, NetBird,
Portainer, UFW, and other existing edge services.

1. Confirm the node/site and approved hostname/source scope. For LOU the listener is `10.130.10.101`; for LOM it
   is `192.9.200.249`. Confirm the configured address is assigned on the host.
2. Read-only preflight and baseline:

   ```bash
   bash scripts/edge-node-ops.sh app-gateway validate
   bash scripts/edge-node-ops.sh app-gateway preflight
   bash scripts/edge-node-ops.sh app-gateway baseline
   ip route get 100.115.206.224
   ```

   Preflight does not install tools, change routes, restart NetBird/Docker, or edit firewall rules. It requires the
   AWS route to use the host NetBird `wt*` interface and probes TCP/443 with a five-second timeout. Stop if route
   selection is not the expected overlay path, the listener is occupied, or required services are unhealthy.
   The UFW status check uses `sudo -A` when run by a non-root user. In an interactive terminal it uses
   `systemd-ask-password` if `SUDO_ASKPASS` is unset; otherwise it uses the configured sudo askpass helper.
   An unavailable helper or denied authorization remains a warning, not a firewall change.
   Run the CLI as the configured audit-directory owner rather than running the entire CLI as root.
   Baseline files are written under `diagnostics/` with mode `600`; they include internal network and container
   state and must not be committed or shared outside approved channels.
   Gateway menu item 19 (or `bash scripts/edge-node-ops.sh app-gateway allow-ports`) checks UFW and can add
   interface-scoped TCP/443 and TCP/8443 rules for the interface owning the configured listener IP. It requires
   sudo authorization, does not enable an inactive firewall, and does not remove or narrow existing rules.
   Confirm the LAN interface and approved client scope before adding rules; the rules apply to any source arriving
   on that interface unless UFW policy elsewhere restricts it.
3. Build the image on a development workstation or an approved build window:

   ```bash
   bash scripts/edge-node-ops.sh app-gateway build
   bash scripts/edge-node-ops.sh app-gateway validate
   ```

   The build uses Caddy `2.11.9`, official amd64 image manifests pinned by digest, and caddy-l4 commit
   `83261eddca6a4a20bcdb8790f6393d9e6f140abf`. It verifies the plugin modules. A build does not start or restart the
   gateway. If connection logging is enabled, this action also builds the audit collector. Check CPU, memory,
   and disk and schedule the build. Do not build automatically during unrelated CLI actions.
4. On the edge node, explicitly enable the approved hostnames and gateway, then run `preflight` and capture baseline
   immediately before the pilot. Only use test hostnames with explicit app-owner approval.
5. Start with `APP_GATEWAY_LISTEN_PORT=8443` where possible. After validating the config and preflight, deploy:

   ```bash
   bash scripts/edge-node-ops.sh app-gateway deploy
   bash scripts/edge-node-ops.sh app-gateway status
   ```

   To run from automation, use `deploy --yes`. The command does not build, uses only the isolated Compose project
   and `--no-deps`, checks the listener before starting, validates the candidate Caddy config, and creates a
   gateway-scoped rollback snapshot. It force-recreates the gateway service so a new bind-mounted config is
   loaded; active gateway sessions will be interrupted. With connection logging enabled, it also attempts to start
   the audit collector; collector startup failure is reported but does not block gateway traffic. It waits for Caddy
   to own the configured listener with the expected effective capabilities, and stops a failed or restarting gateway
   instead of reporting success. It never uses `edge-node` Compose or `--remove-orphans`. Review and approve the
   UID-0 tradeoff below before deployment.
6. From a test client that can reach the edge node, verify passthrough with a certificate-validating client:

   ```bash
   curl -v --connect-timeout 5 --max-time 20 \
     --connect-to robin-test.internal-apps.aws.internal.bloomingcolor.com:443:10.130.10.101:8443 \
     https://robin-test.internal-apps.aws.internal.bloomingcolor.com/ask
   ```

   Replace the host/listener for the approved pilot and site. Do not use `-k`/`--insecure`. The CLI `test` command
   probes each enabled hostname with TLS verification and checks unauthorized/missing-SNI rejection. Confirm the
   upstream certificate and application/authentication response, static assets, API calls, redirects, WebSockets
   where applicable, and ordinary Internet/LAN behavior from a client without NetBird.
7. After an approved 8443 pilot, verify that TCP/443 is available. Set port 443 and apply explicitly. Capture
   continuity state after activation:

   ```bash
   bash scripts/edge-node-ops.sh app-gateway set-port 443 --yes
   bash scripts/edge-node-ops.sh app-gateway deploy --yes
   bash scripts/edge-node-ops.sh app-gateway test
   bash scripts/edge-node-ops.sh app-gateway verify
   ```

   Review every `PASS`/`FAIL` and compare the saved NetBird peer details manually; the helper does not parse peer
   identity across NetBird CLI versions. A nonzero verify result or unexplained infrastructure change blocks DNS
   rollout. Verify from a true clientless endpoint, not only an administrator workstation with NetBird enabled.
8. No local DNS or DHCP change is part of gateway deployment. Keep the approved existing URL, and only proceed with
   firewall DNS changes after gateway and clientless tests pass and DNS/DHCP owners authorize the change.

### Privileged listener and `bind: permission denied`

The host `net.ipv4.ip_unprivileged_port_start` normally equals `1024`, so port `8443` does not need
`NET_BIND_SERVICE`, while port `443` does. The original image starts as non-root `caddy`; Docker's configured
`cap_add` can place that capability only in the non-root process's bounding set, not in its effective or permitted
sets. The pinned image replaces the base Caddy binary with a custom binary. Even if that binary has a file
capability, `no-new-privileges` prevents it from acquiring a capability that the process did not already possess.
The separately built pinned test image had no file capability on `/usr/bin/caddy`; inspect the deployed image if its
provenance differs.
The deployment evidence shows a privileged-bind permission failure; verify the precise process capability sets on
the target rather than assuming all Docker and OCI runtime versions behave identically.

The Compose service explicitly uses UID/GID `0:0`, drops `ALL`, adds only `NET_BIND_SERVICE`, and keeps
`no-new-privileges`. This avoids a privileged launcher and works with the restricted runtime tested in development.
It preserves the read-only root filesystem, read-only configuration, host networking, resource limits, and existing
mounts. UID 0 increases residual risk versus a properly functioning non-root process, including file ownership and
other UID-based access checks; it is not equivalent to unrestricted root, but requires explicit security/operator
approval before production deployment. Do not add `NET_ADMIN`, `SYS_ADMIN`, or privileged mode, and do not change
the host sysctl. With host networking, the single capability applies within the host network namespace.

An image rebuild is **not** required for this Compose-only change when the pinned gateway image is already present;
recreate the gateway container. If connection logging is enabled, deployment also attempts to start its collector.
An image build is required if the approved pinned image is absent or its
Dockerfile changed. Switching between 8443 and 443 requires a configuration change and deployment, not a rebuild.
Preflight checks the host threshold, local address, listener availability, and normalized Compose settings; these
static checks alone do not prove a successful bind. Deployment additionally checks the running Caddy process and
its actual listener. The isolated development test `tests/test-app-gateway-privileged.sh --yes` requires an
explicit test-image name in `APP_GATEWAY_TEST_IMAGE`; it enforces threshold 1024 in a separate container network
namespace and does not bind host port 443.

### Lombard TCP/443 acceptance and targeted recovery

After operator approval, run from the repository on `bcl-edge-lom-01`. Review the repository update through your
normal Git workflow; do not overwrite local edits. Record the path of a known-good prechange snapshot (including
its `was-running`, `gateway.env`, `Caddyfile`, and image tag) for rollback; snapshots restore gateway files and
image tags, **not** repository/Compose revisions. Capture a baseline before changing anything:

```bash
git status --short
git fetch
git --no-pager log --oneline HEAD..@{u}
git --no-pager diff HEAD...@{u} -- docker-compose.app-gateway.yml scripts/app-gateway-ops.sh README.md RUNBOOKS.md tests/
```

After reviewing the complete update and resolving any local changes through your normal workflow:

```bash
git pull --ff-only
git --no-pager log -1 --oneline
git --no-pager diff -- docker-compose.app-gateway.yml scripts/app-gateway-ops.sh
bash scripts/edge-node-ops.sh app-gateway status
bash scripts/edge-node-ops.sh app-gateway baseline
```

Confirm the site is LOM, listener IP is `192.9.200.249`, upstream is `100.115.206.224:443`, and application
selection and firewall source scope are approved. Preserve the existing mode-600 site configuration backup using
the CLI `set-port` action; its output gives the backup path. If already set to 443, it still saves a backup:

```bash
bash scripts/edge-node-ops.sh app-gateway set-port 443
bash scripts/edge-node-ops.sh app-gateway validate
bash scripts/edge-node-ops.sh app-gateway preflight
```

Stop on failed validation/preflight. Preflight cannot prove that the process will bind. If the pinned image is
absent or its Dockerfile changed, explicitly run `bash scripts/edge-node-ops.sh app-gateway build` during an
approved build window, then rerun `validate`. If connection logging is enabled, ensure its collector image is also
built. Otherwise no rebuild is needed. Deploy the gateway (and, when enabled, its audit collector) and record the
snapshot path printed by deployment:

```bash
bash scripts/edge-node-ops.sh app-gateway deploy
bash scripts/edge-node-ops.sh app-gateway status
bash scripts/edge-node-ops.sh app-gateway test
sudo -A docker ps --filter name=bcl-app-gateway
sudo -A docker logs --tail 50 bcl-app-gateway
sudo -A ss -lntp 'sport = :443'
sudo -A docker exec bcl-app-gateway cat /proc/1/status
```

Verify the listener is `192.9.200.249:443`; `Uid` is 0, `CapPrm`, `CapEff`, and `CapBnd` are each
`0000000000000400`, `CapInh` and `CapAmb` are zero, and `NoNewPrivs` is 1. Bit `0x400` is
`CAP_NET_BIND_SERVICE`; no `NET_ADMIN` or `SYS_ADMIN` capability should be present. Docker's `CapAdd` inspection
alone is not evidence that the Caddy process can bind. Confirm TCP/443 readiness and test from a Windows LAN
client without NetBird:

```powershell
Test-NetConnection 192.9.200.249 -Port 443
curl.exe -v --noproxy "*" `
  --connect-timeout 5 `
  --max-time 20 `
  --resolve "ai-gateway.internal-apps.aws.internal.bloomingcolor.com:443:192.9.200.249" `
  "https://ai-gateway.internal-apps.aws.internal.bloomingcolor.com/"
```

Do not disable TLS verification. Run `bash scripts/edge-node-ops.sh app-gateway verify` against the saved baseline
and check ordinary LAN, public DNS, Internet, NetBird, LibreNMS, and management services. If binding succeeds but
the client cannot connect, inspect existing host firewall rules and seek approval for a narrowly scoped change;
deployment and preflight do not modify firewall rules.

If startup fails, deployment prints the last gateway logs, stops the failed container, and leaves its snapshot for
review. If stopping fails, stop it manually with `bash scripts/edge-node-ops.sh app-gateway stop`. To restore a
specific known-good snapshot (replace the placeholder with the recorded path under `app-gateway/backups`):

```bash
bash scripts/edge-node-ops.sh app-gateway rollback /absolute/path/to/app-gateway/backups/prechange-SNAPSHOT
bash scripts/edge-node-ops.sh app-gateway status
```

Rollback restores the snapshot's configuration and image; it starts the gateway only if the snapshot recorded it
as running, and checks readiness. Snapshot `gateway.env` records the desired configuration at snapshot time, which
can differ from the saved active Caddyfile. Review both before choosing a snapshot. To return to the 8443 pilot
instead, explicitly set port 8443 and deploy after approval. Review any code/Compose rollback separately: snapshots
do not preserve Compose settings. Apply this same capability review and isolated 8443-to-443 sequence at Louisville,
using listener `10.130.10.101` and the same fixed upstream.

### Host firewall and NetBird prerequisites

Preflight and deployment do not modify the host firewall or NetBird. The separate `allow-ports` action can change
UFW only when explicitly selected and confirmed. Review actual UFW and underlying firewall state. If UFW is
already enabled, an example narrowly scoped inbound rule (not an instruction to apply without approval) is:

```bash
sudo ufw allow in from 10.140.10.0/24 to 10.130.10.101 port 443 proto tcp
```

For Louisville, candidate sources for review are `10.130.10.0/24` and `10.140.10.0/24`; prefer a test endpoint
address during pilot. For Lombard, `192.9.200.0/24` is a candidate source, but same-subnet traffic may bypass the
SonicWall, making host filtering especially important. A LAN-address bind is not itself an access-control rule.
Do not enable UFW, change its default policy, flush rules, or add broad forwarding.

The recommended separately reviewed NetBird policy is:

```text
Policy: BCL-Edge-to-AWS-Internal-Apps-HTTPS
Source group: BCL-EDGE-APP-GATEWAYS
Destination group: BCL-AWS-INTERNAL-APPS
Protocol/port: TCP/443
Initiation: Edge to AWS
```

Do not add this automatically, and do not remove or narrow existing policies that may support unrelated production
traffic. The helper never restarts/re-enrolls NetBird or changes routes, DNS, interface addresses, firewall policy,
or Docker daemon settings.

### Split-horizon DNS rollout

Keep DNS and DHCP changes separate from gateway activation. Preserve the existing public records, NetBird DNS zone,
ACME delegation, and Triad namespace. Add only explicit approved application records; do not override the whole
`internal.bloomingcolor.com` namespace, create wildcard records, or distribute new DHCP settings during the pilot.
Check encrypted DNS and browser-specific resolver settings on actual clients; DHCP DNS settings alone do not prove
the browser uses that resolver.

**Louisville / FortiGate 400E**

Proposed local records (TTL 300), only for apps enabled and approved for the pilot:

| Record | Local answer |
| --- | --- |
| `operationsos.internal-apps.aws.internal.bloomingcolor.com` | `10.130.10.101` |
| `robin.internal-apps.aws.internal.bloomingcolor.com` | `10.130.10.101` |
| `ai-gateway.internal-apps.aws.internal.bloomingcolor.com` | `10.130.10.101` |
| `operationsos-test.internal-apps.aws.internal.bloomingcolor.com` | `10.130.10.101` |
| `robin-test.internal-apps.aws.internal.bloomingcolor.com` | `10.130.10.101` |
| `ai-gateway-test.internal-apps.aws.internal.bloomingcolor.com` | `10.130.10.101` |

Investigate the installed FortiOS release's DNS Database and recursive/conditional behavior before creating a
shadow zone for `internal-apps.aws.internal.bloomingcolor.com`. Ensure the local zone does not break other names in
that namespace or public/NetBird resolution. Existing resolver interfaces are `10.130.10.1` and `10.140.10.1`.
Query each approved resolver directly, verify ordinary public and existing internal names, then test one approved
client before any DHCP distribution. Confirm required inter-VLAN HTTPS policy and exclude guest Wi-Fi.

**Lombard / SonicWall TZ500**

Candidate local answers for approved FQDNs point to `192.9.200.249`; `192.9.200.1` is the resolver candidate.
First verify the installed TZ500 SonicOS firmware supports DNS Proxy/static DNS entries and appropriate split
resolution. That capability is not assumed by this runbook. If unavailable, stop and obtain an approved network
design; do not deploy an improvised DNS container. Document migration of any approved records to the planned
FortiGate 120G.

For either site, test resolver answers directly, ordinary public and existing internal resolution, HTTPS using the
approved URL, existing NetBird-connected client behavior, and browser behavior. Only after approval should the
owner distribute resolver settings to the intended DHCP scope. Preserve the old DHCP/DNS configuration; do not
force site-wide lease renewal.

### Fire TV and client acceptance

Use the existing application URL, e.g. `https://robin.internal-apps.aws.internal.bloomingcolor.com/ask`, from an
Amazon Fire TV with no NetBird client. Verify local DNS answer, certificate trust without a warning, authentication,
dashboard content, APIs/static assets, WebSockets if used, refresh, Internet access, and recovery after client reboot,
gateway restart, and a temporary upstream outage. Identify and approve any additional application hostnames required
for dashboard assets. Do not automatically expose AI Gateway or test apps to signage devices.

### Status, monitoring, upgrade, and rollback

`quick-health` includes only a lightweight gateway config/container summary; it does not start or repair the service
or perform TLS probes. Use `status`, `preflight`, and `test` for deeper checks. Docker logs are bounded to 3 files of
10 MiB each. Monitor container state, listener availability, NetBird/upstream reachability, certificate validation,
connection errors, memory/CPU, process count, and log storage using existing Portainer/LibreNMS/NinjaOne processes.
An upstream outage is not a reason to restart NetBird or other platform services.

Before build/deploy, the helper preserves gateway-only configuration, generated Caddy config, and the previous image
when available under `app-gateway/backups/`. Review snapshot names from command output. To roll back, first restore
any local DNS/DHCP changes if rollout has progressed, then stop or restore only the gateway:

```bash
bash scripts/edge-node-ops.sh app-gateway rollback
# Or select a printed prechange snapshot:
bash scripts/edge-node-ops.sh app-gateway rollback app-gateway/backups/prechange-YYYYmmdd-HHMMSS-XXXXXX
```

Noninteractive rollback requires `--yes`. A restart/replacement interrupts active gateway TLS sessions; zero downtime
is not promised. `remove --yes` removes only the gateway container and preserves its image/configuration. Before
DNS rollout, stopping or removing the gateway affects only new clientless app access. After DNS rollout,
restore the prior local DNS/DHCP settings, account for caches and leases, and verify original NetBird access. Never
use `docker compose down`, prune operations, general bootstrap, or broad network repair as gateway rollback.

### Operational risk register

| Risk (likelihood / impact) | Preventive controls | Detection | Recovery | Residual risk | Approval |
| --- | --- | --- | --- | --- | --- |
| Legacy `.env` synchronization (medium / high) | Back up `.env`; direct gateway/dashboard dispatch bypasses sync | Review `.env` after legacy commands | Restore intended values from a protected backup | Interactive menu, bootstrap, and other direct commands overwrite template-matched values | Platform owner for any legacy sync change |
| Bootstrap/repair side effects (low / high) | Gateway is not in either workflow | Review commands and runbooks | Do not run bootstrap for gateway | Operators can still invoke legacy repair independently | Platform owner |
| Listener conflict or exposure (medium / high) | LAN-IP-only TCP bind, no published ports, preflight | `ss`, container status, source-device test | Stop only the gateway | Same-LAN clients require host firewall controls | Host firewall owner |
| Build resource exhaustion (medium / medium) | Explicit build, CPU/memory/PID caps, bounded logs | Host resource and Docker metrics | Stop/cancel build | Go build may temporarily use substantial memory/disk | Maintenance-window owner |
| NetBird route/service disruption (low / high) | Host NetBird is dependency only; no route/service calls | `netbird status`, route query, baseline verification | Targeted gateway rollback | AWS reachability still depends on peer/policy health | NetBird policy owner |
| Host firewall mismatch (medium / high) | No automatic rule changes; source-specific review | UFW/firewall review and source tests | Remove only the approved gateway rule | Host rules may differ by site or VLAN | Firewall owner |
| DNS shadow-zone or DHCP regression (medium / high) | Staged explicit records; no wildcard or broad zone takeover | Direct resolver queries and existing-name checks | Restore previous DNS/DHCP state | Resolver caches and encrypted DNS can delay/avoid overrides | DNS/DHCP owner |
| Wrong hostname/test exposure (medium / high) | Catalog allowlist, no default apps, explicit `--allow-test` | Caddy config audit and negative SNI tests | Disable app and explicitly apply | SNI does not constrain HTTP authority or user authorization | Application owner |
| Proxy loop/arbitrary target (low / high) | Fixed IP `100.115.206.224:443`; no client-selected upstream | Caddy adapted JSON audit and route test | Restore previous gateway snapshot | Fixed ingress remains an external dependency | Platform owner |
| ECH/no-SNI/HTTP3 incompatibility (medium / medium) | TCP-only TLS-SNI route; explicit limitations | Real client/browser pilot | Use supported TCP/SNI client or retain direct path | Some clients may not use this TCP/SNI path | Endpoint/application owner |
| Upstream outage (medium / medium) | No restart loop or automatic repairs | Separate TCP and HTTPS checks | Preserve service state | Clientless app access is unavailable until AWS/NetBird recovers | AWS/NetBird owner |
| Credential or diagnostic disclosure (low / high) | `.env`/gateway state ignored; config mode 600; no secrets in container | Git status, permissions, review logs | Rotate exposed credentials if any | Existing tracked diagnostics may disclose internal topology | Security/repository owner |
| caddy-l4 breaking change (medium / medium) | Immutable revision, pinned Caddy/base digests, tests | Image build, `caddy adapt`/`validate` | Retain previous image/config | Plugin remains experimental; compatibility must be rechecked | Dependency/platform owner |

### Changes requiring separate approval

Repository implementation and local tests do not authorize production deployment. Obtain approvals for: actual
hostname selection; test-app use; client/source endpoints and networks; host firewall rules; any NetBird policy;
FortiGate/SonicWall DNS behavior and records; DHCP distribution; production port 443; application owner validation;
Fire TV acceptance; and production rollout. Confirm firmware/API limitations on each firewall before planning DNS
steps. Repository implementation and local tests alone do not establish the current deployment state; verify it on
the target node and with the relevant infrastructure owners.

## Optional gateway monitoring dashboard

The dashboard is a separate Compose project and is **not deployed by default**. Normal dashboard operations do not
configure or restart the gateway, NetBird, DNS, or the firewall, and the dashboard does not mount the Docker socket.
The optional guided connection logging setup is an exception: with confirmation, it configures and redeploys the
gateway and collector as well as the dashboard. The dashboard binds HTTPS to explicitly selected
host IPv4 addresses on an unprivileged port. The backend has no TCP listener: a private Unix socket connects it to
the authenticated Caddy proxy. Both containers run as the specified non-root host UID/GID, with capabilities
dropped, read-only root filesystems, and resource limits. They use host networking so metrics can see the host's
IPv4 sockets and interface counters. Host root and processes running as the same UID can access the private
socket and files; use a dedicated account and restrict Docker access.

### Interactive deployment wizard

Use an approved maintenance window, a unique internal DNS name, an available TCP port above 1024, and assigned
LAN and NetBird IPv4 addresses. Do not reuse the application gateway's hostname. DNS, certificate distribution,
NetBird policy, and any source-restricted firewall rule are separate approvals; the commands below do not change
them. The dashboard directory must be on the local Docker host and Docker must map the chosen UID/GID to the file
owner (user namespace remapping or rootless Docker may require additional configuration).

Run the CLI as the dedicated non-root dashboard owner, choose **Gateway Monitoring Dashboard** in the main menu
(item 12) or gateway submenu (item 20), then choose **Deploy/redeploy dashboard** (item 3). The wizard:

1. Reviews any existing configuration and offers to keep it unchanged or replace it. When replacing settings,
   recognizable existing values are offered as defaults. Replacement overwrites custom Caddyfile directives.
2. Requests the gateway listener IPv4 and port, throughput interface, dashboard DNS hostname, HTTPS port, LAN
   and NetBird bind IPv4 addresses, and local username. The current account's non-root UID/GID is used for both
   containers. Addresses must be assigned to this host; the operator must verify the intended interfaces and
   approved source networks. Port 9443 is suggested; the wizard rejects a conflicting gateway listener.
3. Prompts without terminal echo for a 12–72 byte local password and confirmation, or offers to retain a
   recognizable existing bcrypt hash. It creates a bcrypt hash using the pinned, network-disabled Caddy container.
   The password is not placed in command arguments or configuration.
4. Keeps an existing certificate matching the selected hostname unless replacement is requested. Otherwise it
   creates a self-signed certificate locally. OpenSSL may print key-generation progress. A new certificate must be
   trusted by authorized clients.
5. Offers to enable gateway connection logging if it is not already enabled. This is opt-in; leaving it disabled
   preserves the dashboard-only workflow. Enabling it requires an enabled gateway and the dashboard owner's
   non-root UID and primary GID, builds the gateway and collector, and interrupts gateway connections on redeploy.
6. Shows the selected endpoints and asks for confirmation before generating or changing files or starting
   containers. It validates the generated Caddy configuration and certificate, saves protected backups under
   `app-gateway/dashboard-private/backup.*`, and then builds and recreates the two dashboard containers. If logging
   was selected, it also preflights, configures, builds, validates, and deploys the gateway and collector first.

On dashboard deployment, the CLI reads `APP_GATEWAY_SITE_CODE` and non-sensitive desired gateway settings from
`app-gateway/gateway.env` and passes them to the metrics container without mounting the file. The header identifies
`LOM` as Lombard and `LOU` as Louisville; other valid codes appear as codes. A missing, invalid, or duplicate site
code produces a warning and **Site unavailable**. Redeploy the dashboard after changing these gateway settings;
start or restart alone does not refresh them.

For the default self-signed certificate, the wizard prints its SHA-256 fingerprint and path. Securely distribute **only** `cert.pem` to
authorized clients, verify its fingerprint through an independent channel, and install it in the appropriate
client/browser trust store. The browser URL must use the chosen hostname and port, and DNS must resolve that
hostname to the appropriate LAN or NetBird address. Do not bypass TLS verification. A replacement certificate
requires clients to trust the new certificate. Plan renewal before the certificate's 365-day expiration.
If the dashboard has been switched to the local CA below, the wizard preserves that CA and Caddy manages the
dashboard server certificate instead.

If deployment fails after the configuration is saved, the files remain in place and the CLI reports the backup
location. Inspect dashboard status and logs; restore the needed files from that protected backup and explicitly
redeploy if necessary. A failed Compose deployment can leave dashboard containers in a partial state; it does not
roll back automatically. If logging setup fails, gateway configuration or images may also have changed; check the
reported gateway backup and status. If the gateway was already redeployed, logging may be active even if dashboard
deployment failed. Do not assume either project was rolled back.

### Local dashboard CA and client trust

The existing self-signed setup remains unchanged until an operator chooses **Enable local dashboard CA** (item 11)
in the dashboard menu. As the configured non-root dashboard owner, choose that action and confirm. It validates
the new configuration, creates a separate local CA, backs up the old configuration, and recreates only the
dashboard web container. Existing connections to that container are interrupted. The previous self-signed
certificate remains in the protected TLS directory. This does not change DNS, NetBird, firewall rules, the gateway,
or workstation trust. A custom Caddyfile that does not contain the standard file-based TLS directive is rejected
instead of being silently rewritten. Direct interactive command:

```bash
bash scripts/edge-node-ops.sh app-gateway-dashboard enable-local-ca
```

Menu item 12, or `bash scripts/edge-node-ops.sh app-gateway-dashboard show-local-ca`, displays the public root
certificate path, SHA-256 fingerprint, and expiration. Securely transfer **only** `root.crt` to each authorized
workstation; never transfer `root.key`, the Caddy data directory, or the private configuration. Verify the
fingerprint through an independent trusted channel. On each Ubuntu workstation, using a trusted copy of this
repository and the workstation user account, open the dashboard menu and select **Trust a dashboard CA on this
workstation** (item 13). This action does not require the dashboard to be deployed on the workstation. Or run:

```bash
bash scripts/edge-node-ops.sh app-gateway-dashboard trust-local-ca /path/to/received/root.crt
```

The script requires `openssl`, `sudo`, `update-ca-certificates`, and `certutil` (`libnss3-tools`); install missing
packages separately. It requires the independently verified fingerprint and confirmation before installing the CA
into the system store and the user's standard and existing Snap Chromium NSS locations. Fully quit and restart
Chromium, then connect using the configured dashboard hostname and port. Browser or enterprise policies may
override these trust stores; verify HTTPS and login on each client. The script does not configure DNS or NetBird.
If a later NSS operation fails, system trust may already have changed; the error identifies this partial state.

Trusting a CA permits it to issue certificates for other hostnames, not just this dashboard. Protect
`app-gateway/dashboard-private/caddy-data` and its backups as signing-key material; use a different CA for each
gateway. Caddy automatically renews the short-lived server and intermediate certificates while running. The root
is pinned and is **not** automatically replaced: monitor its displayed expiration and plan a deliberate CA
rotation and client reinstallation. Back up the entire private Caddy data directory and fingerprint file securely.
The CLI refuses to start, restart, or redeploy if its root or matching key is missing or its fingerprint changes;
the pinned Caddy configuration also fails rather than silently creating a new root. External Docker operations
and filesystem changes bypass CLI checks. If a CA is compromised, remove its trust from every client and replace it.

If migration reports a failure after saving configuration, it reports the protected backup directory. Inspect
dashboard status and logs; restore `dashboard.env` and `Caddyfile` from that backup and explicitly redeploy if
necessary. The new CA data may remain for investigation, and must be resolved before retrying migration. No
automatic rollback is claimed.

### Manual preparation (optional)

For manual or noninteractive deployment, from the repository root as the dedicated non-root dashboard owner:

```bash
umask 077
install -d -m 700 app-gateway/dashboard-private/tls app-gateway/dashboard-private/socket
cp -n app-gateway/dashboard.env.example app-gateway/dashboard.env
cp -n app-gateway/Caddyfile.dashboard.example app-gateway/dashboard-private/Caddyfile
chmod 600 app-gateway/dashboard.env app-gateway/dashboard-private/Caddyfile
id -u
id -g
```

Edit `app-gateway/dashboard.env`: set `DASHBOARD_UID` and `DASHBOARD_GID` to the two `id` results, and set
`GATEWAY_LISTEN_IP` and `GATEWAY_LISTEN_PORT` to the **running gateway's** IPv4 listener. Set
`GATEWAY_INTERFACE` to the host interface to monitor, e.g. `wt0` for NetBird traffic. These settings are
independent of `gateway.env`; update and reapply the dashboard if the gateway listener or interface changes.
The interface counters include all traffic on that interface, not just gateway traffic.
The dashboard CLI obtains the site code separately as described above. If invoking Docker Compose directly
instead of the CLI, set `DASHBOARD_SITE_CODE` in `dashboard.env` to the gateway's site code before recreating the
dashboard; leave it unset to display **Site unavailable**. The CLI ignores this setting in favor of `gateway.env`.

Edit `app-gateway/dashboard-private/Caddyfile`: replace the example hostname and port, and replace **both**
example addresses after `bind` with this node's assigned LAN and NetBird IPv4 addresses. Never use `0.0.0.0` or
a public address unless separately approved. The selected hostname must resolve to the appropriate LAN or NetBird
address on each client. Review every field; example addresses are placeholders, not Lombard defaults.

Generate a strong, unique password hash interactively. This command prompts inside an ephemeral, network-disabled
container; do not put the password on a command line or in an environment file:

```bash
docker run --rm -it --network none --entrypoint caddy \
  caddy:2.11.9-alpine@sha256:003a97808e781aa9f7e75cc2f43d34d461099031faf5e20faefb9f61126836f0 hash-password --bcrypt-cost 10
```

Replace `monitor` with the desired local username and replace the entire placeholder hash in the Caddyfile with
the resulting bcrypt hash. Paste it literally, including every `$`; the Caddyfile is mounted as a file, not passed
through Compose variable interpolation. Treat the hash as sensitive and keep the Caddyfile mode `600`. This account
is independent of application and operating-system accounts.

Create a self-signed dashboard certificate. Replace the example hostname in both places with the exact chosen
dashboard DNS name:

```bash
openssl req -x509 -newkey rsa:3072 -sha256 -nodes -days 365 \
  -keyout app-gateway/dashboard-private/tls/key.pem \
  -out app-gateway/dashboard-private/tls/cert.pem \
  -subj '/CN=gateway-monitor.example.internal' \
  -addext 'subjectAltName=DNS:gateway-monitor.example.internal' \
  -addext 'basicConstraints=critical,CA:FALSE' \
  -addext 'keyUsage=critical,digitalSignature,keyEncipherment' \
  -addext 'extendedKeyUsage=serverAuth'
chmod 600 app-gateway/dashboard-private/tls/key.pem
```

Protect and back up the private key appropriately; never commit it, the password hash, or the private directory.
The certificate's hostname must match the browser URL. Securely distribute **only** `cert.pem` to authorized
clients, verify its fingerprint through an independent channel, and install it in the appropriate client/browser
trust store. Certificate trust is required on each client; do not bypass TLS verification. Plan certificate renewal
and re-distribution before expiration.

### Start, verify, and stop

After review and explicit authorization, use **Gateway Monitoring Dashboard** from the main menu (item 12) or
the gateway submenu (item 20). Its actions provide status, configuration checks, deploy/redeploy, start, stop,
restart, logs, and container removal. Mutating actions prompt for confirmation. Direct commands bypass the
legacy main menu's `.env` synchronization:

```bash
bash scripts/edge-node-ops.sh app-gateway-dashboard validate
bash scripts/edge-node-ops.sh app-gateway-dashboard deploy
bash scripts/edge-node-ops.sh app-gateway-dashboard status
bash scripts/edge-node-ops.sh app-gateway-dashboard logs
```

For noninteractive mutations, pass `--yes`. Passing `--yes` also skips the interactive wizard, so manually prepare
the configuration and credentials first. Deploy/redeploy builds and recreates both dashboard containers;
it can consume build resources and resets in-memory history. `validate` checks required files, example placeholders,
and Compose syntax, not certificate trust, Caddyfile correctness, bind availability, or client access.
Status reports container state, not application or HTTPS health.
The dashboard menu also shows a brief, read-only summary of dashboard container names and status,
including stopped containers. The summary uses the current user's Docker access without prompting for sudo;
if unavailable, use the dashboard **Status** action for a privileged check.
The dashboard's Light mode toggle saves the preference locally in that browser; dark mode is the default.

Use `https://<dashboard-hostname>:<port>/` from an authorized LAN client and an authorized NetBird client.
Confirm the trusted certificate, a login prompt, rejection of wrong credentials, and the correct listener and
interface. Verify that disallowed networks cannot connect. The listener indicator reflects a socket at the
configured IPv4 address and port, not the owning process or end-to-end TLS/SNI health; continue using the gateway
CLI status and TLS/SNI tests. Metrics errors and stale samples are displayed rather than treated as zero.

After configuration, credential, or certificate changes, explicitly recreate the dashboard containers so Caddy
reloads the mounted files:

```bash
bash scripts/edge-node-ops.sh app-gateway-dashboard redeploy
```

`start` and `restart` operate on existing containers without applying edited configuration. Use `redeploy` to
apply changes. To stop only the dashboard and later start its existing containers:

```bash
bash scripts/edge-node-ops.sh app-gateway-dashboard stop
bash scripts/edge-node-ops.sh app-gateway-dashboard start
```

`remove` stops and removes only dashboard containers, preserving configuration and images; use `deploy` to
recreate them. All dashboard actions target the independent `edge-app-gateway-dashboard` Compose project.

There is no automatic firewall management or login rate limiting. Restrict access to approved management clients
at the network/firewall layer, use a strong unique password, and rotate it if exposed. HTTP Basic credentials are
reused by browsers for the session; close the browser on shared devices. The dashboard collects 5-second metric
samples with at most 30 minutes retained in memory; those samples disappear when it restarts. Health changes,
alerts, and optional connection events are stored separately and survive dashboard restarts. It does not reveal
per-application requests and is not a replacement for existing service monitoring.

#### Gateway throughput and bottleneck observations

Interface RX/TX graphs are retained. Separate gateway-only upload/download and NetBird tunnel-interface graphs
use the same time axis; their vertical scales are independent. Select **Overlay gateway rates** to compare
dashed gateway traces with interface RX/TX on the same scale. Gateway metrics require the optional connection
logging setup below. Rebuild/redeploy the gateway and collector, then redeploy the dashboard after updating this
code; an old gateway image reports no throughput snapshots. Schedule the gateway interruption explicitly.

Gateway counters include active approved TLS streams, including handshake bytes, measured once at the
client-facing socket: upload is client → AWS, download is AWS → client. They exclude rejected streams and
NetBird overhead, and do not represent decrypted HTTP payload or per-app requests. Cumulative snapshots recover
from lost datagrams; client-facing bytes do not guarantee successful upstream delivery. Rates use the producer's
elapsed time. Caddy restart resets totals and rate baselines.
Missing, stale, and reset sources produce unavailable rates/gaps rather than false zeroes.

Set `NETBIRD_INTERFACE` in `app-gateway/dashboard.env` if the tunnel interface is not `wt0`; redeploy the dashboard
to apply it. This is independent of `GATEWAY_INTERFACE`. Both interface graphs include unrelated traffic; if both
settings are `wt0`, the interface graphs intentionally match. Interface RX/TX can include both proxy legs and is
not expected to equal gateway upload/download.

Gateway-container CPU usage and throttling come from Caddy's own cgroup v2 `cpu.stat`, without a Docker socket
or added host mounts/capabilities. CPU 100% is one core, not percent of the configured quota. Throttling is summed
CPU seconds per elapsed second (it can exceed 1 with multiple CPUs), plus throttled periods in the snapshot
interval. Unsupported/missing cgroup counters are explicitly unavailable. Sustained throttling can suggest a
CPU quota constraint; tunnel saturation or throughput differences are clues, not proof of a NetBird or Caddy
bottleneck. Check client/upstream health, RTT, retransmissions, and other workloads separately.

Offline tests: `python3 -m unittest discover -s tests -p test_gateway_dashboard.py -v`. An optional integration
test starts a temporary Compose project bound only to a dynamically selected loopback port and builds a temporary
image; it requires Docker, Compose, OpenSSL, and permission to use those local resources:

```bash
python3 -m unittest discover -s tests -p test_gateway_dashboard_integration.py -v
```

The CLI's mocked Docker and menu regression test is `bash tests/test-app-gateway-dashboard-ops.sh`.
The GUI opens on **Overview** (metrics/graphs), with separate **App Health**, **Alerts**, **Connections**, and
**Deployment** tabs. The header, site badge, theme control, and global metric errors are shared across tabs.
Background polling continues while panels are hidden; switching does not clear connection filters or pagination.
Left/Right arrows wrap between tabs, Home/End select the first/last tab, and Tab enters the active panel. Charts
redraw when returning to Overview; the sticky tab bar wraps on small screens.
Deployment workflows, including **10) Update gateway + dashboard**, finish with a brief dashboard container
`name: status` listing filtered to the dashboard Compose project. Use **1) Status** for the detailed Compose listing.

#### Per-app health checks and deployment information

Health checks are **off by default**. As the configured non-root dashboard owner, open the dashboard menu and
select **14) Enable per-app health checks**, then confirm. This preserves credentials and existing probe overrides,
saves a configuration backup, and rebuilds/recreates only the dashboard containers. It does not restart the
gateway. The normal redeployment wizard also preserves these probe settings.

The dashboard probes the enabled hostnames from the gateway's desired configuration captured at dashboard
deployment. It connects directly to `GATEWAY_LISTEN_IP:GATEWAY_LISTEN_PORT`, uses each application hostname for
TLS SNI and HTTP Host, and validates the certificate against system CAs. This tests the local gateway → NetBird →
AWS ingress → app path, **not site DNS resolution or reachability from a user's device**. A verified `GET /` runs
approximately every 60 seconds per app; there are at most four concurrent probes, a three-second total network
deadline, and a 16 KiB response-header limit. Redirects are not followed; response bodies are not processed or retained. Probes send no
credentials/cookies and contribute to gateway counters and connection logs.

2xx, 3xx, 401, and 403 are expected by default. “Reachable” means an expected HTTP response with a verified
certificate, not authenticated app functionality; a redirect's destination is not checked. The table shows HTTP
status, latency, last check, certificate expiry, and explicit TLS/network/status failures or stale results.
For fresh verified results, the peer leaf certificate's expiry within 30 days is yellow and within 7 days is red;
labels also convey the warning without relying on color. Other chain certificates do not get advance expiry
warnings. Expired certificates fail TLS verification and are reported in red as an
expired certificate in the chain, without an unverified follow-up connection. If the certificate date cannot be
obtained or the result is stale, its expiry is unavailable rather than treated as healthy. Thresholds use the
viewing device's clock, which must be accurate.
The latest probe result can show a failure immediately; history confirms an outage only after two consecutive
failed probes, beginning at the first failure. One successful probe records recovery. Recent health changes
include probe-based outage durations and can be filtered by application, change type, and local date/time range.
Choose 25, 50, or 100 rows per page; **Latest** returns to the newest changes with the current filters, while
**Clear** resets the filters. Page one refreshes approximately once a minute; older pages remain anchored against
new changes, though retention can remove old rows while browsing.
Restart, probe gaps, and path changes interrupt the observed interval and are marked unknown at the last
check; time without monitoring is never included in the duration. Actual start and recovery times can differ
from probe timestamps. A single failure followed by a success does not create an outage.

History is stored in `app-gateway/dashboard-private/socket/health-history.sqlite3` on the existing private
dashboard socket mount and survives dashboard restarts and redeployments. It contains hostnames, probe paths,
timestamps, and failure details; protect and back it up accordingly, and monitor disk usage as longer retention
requires more space. SQLite may reuse deleted space without returning it to the filesystem. Entries older than
13 calendar months are removed when the dashboard starts or during its approximately minute-by-minute history
maintenance, even when probes are disabled. The cutoff is calculated in UTC at the current time of day; if the
target month lacks that day, it is clamped to the last day of the month. Changes previously deleted under the
30-day policy cannot be restored by this update. The first startup after this update migrates the existing event
table transactionally; ensure sufficient free disk space for a temporary copy. Storage errors appear in the App
Health tab and dashboard logs while current probes continue.

The header links to **Alerts** and shows the number and a brief description of unacknowledged alerts. Its bell
is red and rings while alerts are unacknowledged; reduced-motion settings disable the animation. A confirmed
two-probe failure creates one alert for that observed outage; a successful probe marks it recovered, and a later
confirmed outage creates a new alert. Unacknowledged alerts remain visible after recovery. An acknowledged active
alert remains visible until recovery or a monitoring interruption. Restart, probe gaps, and path changes mark the
previous alert unknown rather than recovered; an unacknowledged unknown alert remains visible until acknowledged.
An outage already confirmed when this feature is first deployed is recorded as unknown at restart. Subsequent
failures must be confirmed again, so a continuing outage can produce a new alert after an interruption.

Within **Alerts**, **Active alerts** includes ongoing failures and every unacknowledged alert, even after recovery
or interruption. Its queue is paginated at 25 rows per page; **Latest** returns to the newest alerts.
**Alert history** includes all recovered and interrupted alerts, both acknowledged and
unacknowledged; an unacknowledged history item therefore appears in both views and can be acknowledged in either.
History can be filtered by application, condition, acknowledgment, and first-failure date/time (local time,
through-time inclusive to the selected second). Choose 25, 50, or 100 rows per page; **Latest** returns to the
newest matching alerts and **Clear** resets the filters. New recoveries, acknowledgments, or retention cleanup
can change the contents of history pages while browsing.

Any authenticated dashboard user can acknowledge an alert. The acknowledgment is shared across browsers and
dashboard restarts, does not resolve the condition, and does not identify an individual when a shared dashboard
login is used. It is the dashboard's only state-changing operation and uses a same-origin HTTPS request; it does
not alter gateway configuration. Alert records use the same private SQLite database as health history. Active
or unacknowledged alerts are retained until they are no longer active and have been acknowledged; acknowledged
non-active records are removed after 13 calendar months from their latest acknowledgment or interruption/recovery.
Monitor disk usage and protect backups accordingly. If alert storage or retrieval fails, the header and Alerts tab
report it as unavailable rather than showing zero alerts. These are dashboard-only alerts; no external
notifications are sent.

To configure safe app-specific probe paths and expected statuses without typing FQDNs, run
`bash scripts/edge-node-ops.sh app-gateway-dashboard menu` as the dashboard owner and select
**15) Configure app health checks**. Select an enabled desired gateway app by number, then set its GET path or
comma-separated exact expected HTTP codes. Enter `/` to reset the path, `default` to reset statuses, or reset all
overrides for that app. Select `s` to review and confirm saving, or `q` to cancel. A protected configuration
backup is created; a separate confirmation offers to rebuild/recreate only the dashboard. Saving does not enable
probes; use **14) Enable per-app health checks** if needed. If an app was removed from the desired gateway
configuration, its existing override is listed as not enabled and must be reset before saving. Changing a probe
path does not redirect users or change the gateway's routing.

Alternatively, edit `app-gateway/dashboard.env` directly:

```dotenv
DASHBOARD_HEALTH_CHECKS_ENABLED=true
DASHBOARD_HEALTH_CHECKS_JSON='{"robin.internal-apps.aws.internal.bloomingcolor.com":{"path":"/health","statuses":[200]}}'
```

The path above is illustrative: use a real, safe endpoint supported by the app. Overrides may only reference enabled
hostnames. Paths must start with `/` and contain no query, fragment, whitespace, or backslash; never embed secrets.
Invalid configuration is a startup error, not a fallback to defaults. To disable probes, set
`DASHBOARD_HEALTH_CHECKS_ENABLED=false` and redeploy the dashboard.

For a private application CA, set an absolute, readable regular PEM file path (not a symlink):

```dotenv
DASHBOARD_HEALTH_CA_BUNDLE=/home/netadmin/app-ca.pem
```

The CLI includes `docker-compose.gateway-dashboard-health-ca.yml`, mounting that file read-only at
`/etc/dashboard/app-ca.pem`. The bundle must be readable by the metrics container UID; it replaces the system
trust set for these probes, so include all required application roots. The dashboard's own HTTPS CA is separate.
With direct Docker Compose, include this override file explicitly when using a custom application CA.

CLI dashboard deployment copies only non-sensitive gateway desired settings into the container environment;
the gateway environment file and Docker socket are not mounted. With direct Docker Compose, set
`DASHBOARD_GATEWAY_HOSTNAMES` (comma-separated enabled names), `DASHBOARD_GATEWAY_UPSTREAM`,
`DASHBOARD_GATEWAY_CPU_LIMIT`, `DASHBOARD_GATEWAY_MEMORY_LIMIT`, and `DASHBOARD_GATEWAY_PIDS_LIMIT` explicitly
alongside the existing listener/site settings. Refresh these values when recreating the dashboard.

Deployment information labels desired settings separately from fresh gateway-reported facts. Rebuild/redeploy
the gateway and collector, then the dashboard to obtain Caddy version, build revision, pinned Layer 4 revision,
uptime, and startup hostnames/upstream/resource limits from audit heartbeats. Use the existing gateway build/apply
menu actions, or dashboard **10) Update gateway + dashboard** to rebuild/redeploy all three; schedule its
gateway interruption. Missing/stale producer information is unavailable, never inferred from desired settings.
Startup values describe the container configuration, not independent proof of current routing or end-to-end health.
Differences from dashboard desired settings are flagged.

The gateway CLI records the Git commit in the built image, with `-dirty` when the checkout has changes. Builds
outside a Git checkout report `unknown`. For a manual Docker build, pass `--build-arg GATEWAY_BUILD_REVISION=<revision>`
to `Dockerfile.caddy` explicitly; rebuilding is required to change image metadata.

### Optional connection logging

Connection logging is **off by default**, including for existing configurations. Before production use, build and
run the isolated tests below on an approved development host, then schedule an approved maintenance window. This
feature adds a collector to the gateway Compose project and a read-only event view to the authenticated dashboard.
It does not mount the Docker socket in either dashboard container.

The collector runs as the same dedicated non-root UID/GID as the dashboard. The gateway gets only a separate Unix
datagram socket mount and supplementary socket group; the dashboard mounts only the log directory, read-only.
Logs include client IP addresses and ports, timestamps, requested SNI hostnames, and route decisions. They do not
include HTTP requests, URLs, credentials, or decrypted TLS contents. A source may represent an upstream proxy or
NAT rather than an individual device. Restrict dashboard access, host access, and backups according to your
organization's privacy and retention policy; the local files are not encrypted by this feature.

#### Guided setup

With an enabled gateway and configured dashboard, run as the dashboard's dedicated non-root owner:

```bash
bash scripts/edge-node-ops.sh app-gateway-dashboard menu
```

Choose **10) Update gateway + dashboard**. This action also applies repository updates when logging is already enabled.
It checks the dashboard identity, asks for confirmation,
preflights the gateway, saves a gateway configuration backup if settings change, builds the gateway and collector,
validates the gateway, and redeploys the gateway and dashboard. It does not change firewall, DNS, or NetBird settings.
Gateway connections are interrupted and in-memory metric history is reset. Persisted health changes, alerts, and
connection events remain subject to their retention policies. A failure stops subsequent steps but does not
automatically roll back earlier changes; review the reported backups and service state.

The interactive dashboard deploy/redeploy wizard also offers to enable logging, including when keeping existing
dashboard settings. If logging is already enabled, it remains enabled; declining the offer does not disable it.
`deploy --yes` skips the wizard and does not opt in. Direct dashboard commands bypass the legacy main menu's
repository `.env` synchronization.

#### Manual setup

1. Configure the dashboard first. As its dedicated non-root owner, obtain the `DASHBOARD_UID` and `DASHBOARD_GID`
   from `app-gateway/dashboard.env`. Edit `app-gateway/gateway.env` and add or change these entries to match:

   ```dotenv
   APP_GATEWAY_AUDIT_ENABLED=true
   APP_GATEWAY_AUDIT_UID=<dashboard-uid>
   APP_GATEWAY_AUDIT_GID=<dashboard-gid>
   ```

   Replace the placeholders with numeric non-root IDs. Existing configurations without these settings remain
   unchanged. The configured user must own the audit directories; run the gateway deployment as that same account
   so it can create them. Docker must map these IDs to the host account.
2. In an approved window, build the gateway and collector, validate and deploy the gateway, then recreate the
   dashboard to apply its read-only log mount:

   ```bash
   bash scripts/edge-node-ops.sh app-gateway build
   bash scripts/edge-node-ops.sh app-gateway validate
   bash scripts/edge-node-ops.sh app-gateway preflight
   bash scripts/edge-node-ops.sh app-gateway deploy
   bash scripts/edge-node-ops.sh app-gateway-dashboard redeploy
   ```

   Gateway deployment recreates the gateway and briefly interrupts connections. A collector startup or storage
   failure must not block gateway traffic; inspect the dashboard logging warning and gateway logs if it occurs.
   The collector's own bounded diagnostics are available through
   `bash scripts/edge-node-ops.sh app-gateway audit-logs` (add `--follow` for live output).
3. From an authorized client, verify a permitted hostname, an unauthorized hostname, the displayed source
   endpoint and SNI, and the dashboard's warnings. An `accepted` event means the SNI route was selected, not that
   the upstream connection or TLS handshake succeeded. `rejected` means a non-allowlisted SNI reached the close
   route. Missing or malformed SNI is reported as `incomplete`, not attributed to an application.

Events are best effort: the bounded in-memory queue, Unix datagrams, collector restarts, storage errors, and
overload can lose events without blocking traffic. The dashboard reports stale producer/collector status and
known drops, but cannot prove completeness. Producer and collector drop counters reset when their respective
processes restart; an unreported crash can lose events. The dashboard provides 25, 50, or 100 rows per page,
numbered navigation, and case-insensitive substring filters for client endpoint and target SNI. From/through
date-times use the browser's local time and include the entire selected through-second. **Latest** refreshes the snapshot; subsequent pages
remain anchored to it, although retention can remove older entries while browsing.

The collector targets 13 calendar months of connection events, deleting segments when their last write is older
than that cutoff. Segments rotate after 24 hours or 16 MiB, so some older events may remain until their entire
segment expires. Retention is best effort: the **8 GiB event-storage cap** and 8,192-segment limit can cause
oldest segments to be deleted sooner. Previously deleted events cannot be recovered. The cap reserves space for
status files but does not include Docker container logs, backups, filesystem overhead, or copies outside this
directory. Monitor free disk separately. Logs are stored under the
git-ignored `app-gateway/audit-private/`; gateway or dashboard removal does not delete them.

The collector also maintains a separate SQLite index under `app-gateway/audit-private/data/index/`. It backfills
existing segments in the background after upgrading; indexed results appear after the initial pass completes.
The index database is limited to 3 GiB, leaving 1 GiB of the additional 4 GiB index budget for its rollback
journal. This is separate from the 8 GiB event-storage cap; monitor free disk for both. The index contains the
same sensitive endpoint and hostname data as the logs. Expired segments are removed from the index, and SQLite
secure deletion is enabled. Index errors, including a full index, are reported by the collector and dashboard;
logging continues independently. After upgrading, rebuild and redeploy both the gateway collector and dashboard
using the commands in the manual setup above. Gateway redeployment interrupts connections.
The Connections tab's storage gauge reports event-segment bytes against the event-storage cap; it excludes the
index, backups, and other filesystem usage. An unavailable or stale collector does not show a usage value.
Before rolling back to a collector version without indexing, stop the collector and move the `index` directory
outside the audit data directory; older collectors reject unexpected entries there. Protect or securely dispose
of the moved index according to the same retention policy as the connection logs.

To disable logging, set `APP_GATEWAY_AUDIT_ENABLED=false`, deploy the gateway, and redeploy the dashboard. The
collector remains running to maintain retention even if the gateway is stopped or removed. To stop it explicitly
after disabling logging, retain the UID/GID settings and run from the repository root (use `sudo -A` before `env`
if Docker access requires it):

```bash
env -u APP_GATEWAY_AUDIT_UID -u APP_GATEWAY_AUDIT_GID -u COMPOSE_FILE -u COMPOSE_PROJECT_NAME \
  -u COMPOSE_ENV_FILES -u COMPOSE_PROFILES \
  docker compose --project-name edge-app-gateway --project-directory "$PWD" \
  --env-file app-gateway/gateway.env --file docker-compose.app-gateway.yml \
  --file docker-compose.gateway-audit.yml stop audit-collector
```

Stopping the collector also stops automatic retention until it is started again. Existing logs remain on disk.
Use gateway snapshots and the gateway rollback command if activation fails; review the restored logging setting
and redeploy the dashboard accordingly.

Focused offline checks:

```bash
python3 -m unittest discover -s tests -p test_gateway_audit.py -v
python3 -m unittest discover -s tests -p test_gateway_dashboard.py -v
bash tests/test-app-gateway-ops.sh
bash tests/test-app-gateway-dashboard-ops.sh
```

For end-to-end TLS passthrough, rejection, socket permissions, collector outage, and recovery, use the separately
tagged image and isolated loopback integration test described in the gateway section. It starts temporary
containers and local listeners and must only be run with permission on a suitable host.
