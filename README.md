# BloomingEdge Node Build Guide

> **READ FIRST:** Read through the entire document before attempting any of the steps so you understand the full workflow, prerequisites, and manual follow-up items. This guide assumes you will use SSH for remote management after the initial OS installation.

> **Configuration warning:** Bootstrap, the operations menu, and legacy direct commands can overwrite matching
> values in the repository `.env` with template defaults, including credentials. Back up `.env` securely and review
> the [synchronization behavior](#repository-env-auto-initialization-and-sync) before running them.

Operational quick procedures are also maintained in [RUNBOOKS.md](RUNBOOKS.md).

## Zero-Trust VPN Routing + Remote Access + Cloud App Gateway + System Monitoring Platform

![BloomingEdge Network](img/BloomingEdge_Network.png)

Guide version: 0.9 (beta)
Target Hardware: HP EliteDesk 800 G4 SFF (or equivalent)
Target OS: Ubuntu Server 24.04 LTS
Purpose: Site Edge Infrastructure (Intersite Connectivity, Remote Access, Network Device Monitoring)

---

# 1. Overview

BloomingEdge Nodes are physical machines on-premises at Lombard and Louisville, providing localized edge
infrastructure for intersite connectivity, secure remote access, clientless LAN gateway to Internal Cloud Apps, and network device monitoring at each site.

Primary functions:

* NetBird Routing Peer (Primary)
* Site-to-Site Overlay Networking
* Remote User Access
* LibreNMS Distributed Poller
* Portainer Server
* Optional, independently managed Internal Apps Gateway for clientless, agentless access to AWS internal apps
  over the NetBird overlay
* Maintenance Automation
* Emergency GUI Administration

When the node is used as a LibreNMS poller, it should point `RRDCACHED` at the central Triad LibreNMS host so graph data is written to the shared RRD set rather than only to the edge node.

High Availability is provided by retaining existing NetBird Routing Peers as secondary routing peers.

## The BloomingEdge network

BloomingEdge reflects Blooming Color growing into more locations: a scalable, repeatable way to connect Lombard,
Louisville, and future physical sites to central monitoring and approved cloud services. NetBird's encrypted
overlay connects site networks and private AWS resources, extending access across locations without requiring
public application listeners. Routes, DNS, firewall rules, NetBird policies, and application authorization still
determine what can communicate.

![BloomingEdge network overview: physical sites connect through a NetBird overlay to private monitoring and application services in AWS](img/bloomingedge-network-infographic.svg)

[Open or download the network overview SVG](img/bloomingedge-network-infographic.svg). This conceptual overview
includes future sites and optional capabilities; it is not a live deployment inventory.

<img src="img/lombard-edge-node.jpg" alt="Lombard Edge Node" width="360">

*Lombard Edge Node*

## Edge node architecture

The diagram shows the documented node roles and their connections to the AWS Triad and Internal-Apps VPCs; it is
not a live service inventory. The poller, Portainer, gateway, and dashboard appear only when deployed, and host
services depend on node configuration. For the reported Lombard gateway and dashboard deployment, see the
[deployment snapshot](#internal-apps-gateway-optional).
The Caddy ingress and internal applications run as custom Docker Compose stacks. Internal applications can use the
internal AI Gateway to reach external AI provider APIs. In Triad, central LibreNMS, NetBox, and GLPI are part of a
custom Docker Compose stack.

![Edge node architecture: optional gateway, dashboard and alerts, monitoring, and management connections to AWS VPCs](img/edge-node-architecture.svg)

[Open or download the reusable SVG](img/edge-node-architecture.svg).

The gateway and dashboard use separate Compose projects. The dashboard observes host sockets and interface /
NetBird RX/TX counters. With connection logging enabled, the gateway also sends cumulative approved TLS
upload/download counters and gateway-container CPU/throttling observations to the audit collector; the dashboard
reads its logs and metric status read-only. Interface graphs remain alongside gateway-only graphs and an optional
overlay. Gateway counters include active streams and count each direction once, excluding rejected traffic and
tunnel overhead; CPU observations require cgroup v2. These are not per-application HTTP measurements or proof
of a bottleneck's cause. The optional `local-stack` Compose profile can also run a local
LibreNMS instance, dispatcher, MariaDB, and Redis; it is not shown as a running service in the diagram.
Connectivity depends on approved DNS, firewall rules, NetBird routes and policies, and application authorization.

---

# 2. Hardware Specification

Recommended:

## Base System

HP EliteDesk 800 G4 SFF

Minimum:

* Intel i7-8700
* 32GB DDR4 RAM
* 1TB NVMe SSD

## Add-on NIC

Recommended:

* Intel I350-T2
* Intel I350-T4

Temporary:

* Intel 82576 Dual Port Gigabit

---

# 3. BIOS Configuration

Update BIOS before installing Linux.

If this is a new or refurbished PC that shipped with Windows pre-installed, the easiest way to get the latest BIOS or firmware update is usually through Windows Update before you wipe the machine.

Firmware updates are recommended before installation, regardless of the system's prior operating system.

Recommended settings:

Security:

* Secure Boot → Disabled

Virtualization:

* VT-x → Enabled
* VT-d → Enabled

Power:

* Wake-on-LAN → Enabled
* Automatic Power Recovery → Enabled

Boot:

* UEFI → Enabled
* PXE → Disabled
* USB Boot → Enabled

Save and reboot.

---

# 4. Install Ubuntu Server

Create the installer USB on a Windows workstation:

1. Download the current Ubuntu Server 24.04.x ISO.
2. Insert a USB flash drive with at least 8GB capacity.
3. Open Rufus.
4. Select the USB device.
5. Select the Ubuntu Server 24.04.x ISO.
6. Accept the Rufus defaults for partition scheme and write options unless site policy requires otherwise.
7. Start the write process and wait for Rufus to complete.

Boot the edge node from the USB drive and start the Ubuntu Server 24.04.x LTS installer.

Installation choices:

Network:

* Configure initial networking; a site-approved static IP is recommended for reliable remote access

Storage:

* Use the guided installer defaults
* Accept the default partitioning layout for the target drive
* In most cases the target drive is the built-in 1TB SSD
* Only change this if your site has an explicit storage requirement

Packages:

* OpenSSH Server

Hostname examples:

bcl-edge-lom-01
bcl-edge-lou-01

Create administrator:

netadmin

Reboot.

> **IMPORTANT:** Prefer a site-approved static IP during OS installation. NetworkManager installation and
> configuration during bootstrap can restart the network interface; DHCP may assign a different address and
> interrupt remote access. Retain console access during networking changes.

After the initial installation, SSH is available for remote management and for copying and pasting the commands in this guide from another machine.

Connect from your management workstation:

1. ***While still at the edge node computer***, run this command in the local console to find the machine IP address:

```bash
ip a
```

2. ***At your remote admin workstation***, connect over SSH using that IP address (replace `<node-ip>`):

```bash
ssh netadmin@<node-ip>
```

3. On first connection, type `yes` to trust the host key, then enter the `netadmin` password.

4. Optional: copy your SSH public key so future logins do not require a password:

```bash
ssh-copy-id netadmin@<node-ip>
```

5. Verify remote access and host identity:

```bash
hostname
whoami
```

---

# 5. Clone the Repository

If `git` is not already installed:

```bash
sudo apt update
sudo apt install -y git
```

Clone the public repository:

```bash
git clone https://github.com/bloomingcolorinc/bcl-edge-node-build.git
cd bcl-edge-node-build
```

The repository is hosted in the `bloomingcolorinc` GitHub organization.

---

# 6. Bootstrap the Node

Use the BloomingEdge CLI menu as the primary bootstrap path after the operating system is installed and you can reach the node over SSH. The direct bootstrap command should be treated as the secondary path for external automation or orchestration systems such as n8n.

Whether you use the menu or the direct script, the bootstrap process handles the repeatable parts of the build:

* OS package refresh and base utility installation (`htop`, `iftop`, `btop`, and related tools)
* Docker installation and enablement
* NetBird package installation and enrollment when a setup key is provided
* NetBird routing-peer host preparation (persistent IPv4/IPv6 forwarding)
* XFCE, XRDP, and session configuration
* Portainer Server deployment
* SNMP daemon installation for host polling
* LibreNMS working directory creation
* UFW enablement and baseline SSH, XRDP, and Portainer rules unless disabled; review source restrictions separately

## Recommended: BloomingEdge CLI Menu

From the cloned repository, launch the menu:

```bash
bash scripts/edge-node-ops.sh
```

Use option `1) Run Bootstrap Wizard` for normal provisioning. Use option `6) Run Bootstrap in Repair Mode` when you need to re-apply desktop, XRDP, NetBird, or Portainer-related configuration.

The menu is the preferred path because it gives you a guided bootstrap workflow, shows node state, and provides
**5) Quick Health Check** for services, containers, and NetBird. It also includes poller, Portainer, NetBird,
diagnostics, repository update, gateway, and dashboard actions. By default, actions clear the screen and display
an action-specific header before prompts or output.

## Secondary: Direct Bootstrap Command

Before running the script, generate a NetBird one-off setup key in the NetBird management dashboard:

1. Sign in to the NetBird admin console.
2. Open Peers → Servers.
3. Select Add Peer or Generate Key.
4. Copy the generated one-off key.

> **READ FIRST:** NetBird one-off setup keys are shown only once when created. Copy and securely save the key before closing the dialog, or you will need to generate a new key.

If your organization manages keys from Settings → Setup Keys instead, create a new one-off key there and copy it immediately before you close the dialog.

Use the direct command only when you are driving provisioning from an external automation workflow, or when you explicitly need a fully non-interactive invocation.

Run the script from the cloned repository:

Because the bootstrap command is long, you may want to copy it into your text editor of choice, replace placeholder values (such as `<setup-key>` and hostname), then paste the final command into your SSH session.

```bash
sudo EDGE_ADMIN_USER=netadmin \
NETBIRD_SETUP_KEY=<setup-key> \
NETBIRD_HOSTNAME=bcl-edge-lom-01 \
bash scripts/bootstrap-edge-node.sh
```

`NETBIRD_SETUP_KEY` should contain that one-off key copied from the NetBird dashboard. Pass it in as an environment variable when you start the script; do not store it in the repository.

### Repository `.env` Auto-Initialization and Sync

Bootstrap, the interactive operations menu, and direct `edge-node-ops.sh` commands other than `app-gateway` and
`app-gateway-dashboard` synchronize the repository environment file before the requested action:

* If `.env` is missing and `env_example.txt` exists, `.env` is created from `env_example.txt`.
* If `.env` already exists, keys from `env_example.txt` are merged into `.env`.
* Every matching key in `.env` is replaced by the corresponding line from `env_example.txt`, even when the template
  has not changed. This includes locally configured credentials and site-specific values.
* New keys in `env_example.txt` are appended to `.env`.

> **WARNING:** Back up `.env` securely and review it after any of these commands. Matching local values are not
> preserved. The direct gateway and dashboard command paths bypass this synchronization; their interactive menus
> reached from the main menu do not. Do not rely on the automatic merge to preserve credentials.

Each bootstrap run now logs full output to:

* `edge-node-bootstrap.log` (latest run)
* `edge-node-bootstrap-YYYYmmdd-HHMMSS.log` (timestamped run record)

Both files are written to your current working directory by default.

To write logs somewhere else, set `BOOTSTRAP_LOG_DIR`. To force a single explicit log path, set `BOOTSTRAP_LOG_FILE`.

Directory example:

```bash
sudo BOOTSTRAP_LOG_DIR=/var/log \
EDGE_ADMIN_USER=netadmin \
NETBIRD_SETUP_KEY=<setup-key> \
NETBIRD_HOSTNAME=bcl-edge-lom-01 \
bash scripts/bootstrap-edge-node.sh
```

Single-file example:

```bash
sudo BOOTSTRAP_LOG_FILE=/var/log/edge-node-bootstrap.log \
EDGE_ADMIN_USER=netadmin \
NETBIRD_SETUP_KEY=<setup-key> \
NETBIRD_HOSTNAME=bcl-edge-lom-01 \
bash scripts/bootstrap-edge-node.sh
```

The bootstrap script is designed to be re-runnable (idempotent) for normal operations. In repair situations, you can force re-application of key components with repair flags.

Optional environment flags:

`INSTALL_BLOOMINGEDGE_WALLPAPER` defaults to `yes`.
NetBird routing-peer preparation is always enabled in both standard and repair modes.

```bash
sudo EDGE_ADMIN_USER=netadmin \
NETBIRD_SETUP_KEY=<setup-key> \
NETBIRD_HOSTNAME=bcl-edge-lom-01 \
INSTALL_DESKTOP=yes \
INSTALL_BLOOMINGEDGE_WALLPAPER=yes \
INSTALL_PORTAINER=yes \
CONFIGURE_UFW=yes \
REPAIR_MODE=no \
FORCE_NETBIRD_REENROLL=no \
FORCE_PORTAINER_REDEPLOY=no \
bash scripts/bootstrap-edge-node.sh
```

Repair-mode example (forces NetBird re-enrollment and Portainer redeploy):

```bash
sudo EDGE_ADMIN_USER=netadmin \
NETBIRD_SETUP_KEY=<setup-key> \
NETBIRD_HOSTNAME=bcl-edge-lom-01 \
REPAIR_MODE=yes \
bash scripts/bootstrap-edge-node.sh
```

Defaults:

* `EDGE_ADMIN_USER=${SUDO_USER:-netadmin}` when unset
* `NETBIRD_SETUP_KEY=<setup-key>` for unattended NetBird enrollment
* `NETBIRD_HOSTNAME` defaults to the current short hostname
* `INSTALL_DESKTOP=yes`
* `INSTALL_PORTAINER=yes`
* `CONFIGURE_UFW=yes`
* `ENABLE_FULL_UPGRADE=yes` (runs `apt-get upgrade` only within the current Ubuntu release; it does not perform `do-release-upgrade`)
* `REPAIR_MODE=no` (set to `yes` for emergency repair re-application)
* `FORCE_NETBIRD_REENROLL=no` (with a setup key, set to `yes` to run `netbird down` then `netbird up`)
* `FORCE_PORTAINER_REDEPLOY=no` (set to `yes` to recreate the standalone Portainer Server container)

## Tertiary: Direct CLI Commands

Beyond bootstrap provisioning, `scripts/edge-node-ops.sh` supports direct command invocation for monitoring and
troubleshooting. Some actions, including `poller-deploy`, still prompt for input. Direct commands other than gateway
and dashboard commands also perform the `.env` synchronization described above; account for this before using
them in automation or cron.

### Interactive Menu (Default)

Launch the full operations menu:

```bash
bash scripts/edge-node-ops.sh
```

or explicitly:

```bash
bash scripts/edge-node-ops.sh menu
```

### Health Check

Quick validation of all key services and container state:

```bash
bash scripts/edge-node-ops.sh quick-health
```

Aliases: `health`

Output includes:
* systemd service states (docker, netbird, chrony, snmpd, xrdp)
* Running Docker containers
* Portainer Server container status
* LibreNMS poller container status
* NetBird peer state

### Network Interface Report

Display comprehensive network configuration and interface details:

```bash
bash scripts/edge-node-ops.sh network-report
```

Aliases: `network`, `net`, `net-report`

Output includes:
* Interface state and traffic counters (RX/TX packets/bytes)
* IPv4 and IPv6 addresses per interface
* IPv4 and IPv6 routing tables
* Default routes
* DNS resolver configuration
* NetworkManager device connectivity state
* Per-interface hardware details (MAC, MTU, speed, duplex, driver, ethtool info)

Example for scripting:

```bash
# Capture network state for logging
bash scripts/edge-node-ops.sh net-report | tee network-check-$(date +%s).log
```

### Save Network Interface Report

Generate and save a full network report to timestamped diagnostics file:

```bash
bash scripts/edge-node-ops.sh network-report-save
```

Aliases: `network-save`, `net-save`, `net-report-save`

Report file location: `diagnostics/network-interface-report-YYYYmmdd-HHMMSS.log`

Useful for:
* Ticket attachments
* SLA documentation
* Baseline comparisons
* Automated troubleshooting workflows

Example for periodic diagnostics capture:

```bash
# Add to crontab: capture network state every 6 hours
0 */6 * * * cd /home/netadmin/Documents/bcl-edge-node-build && bash scripts/edge-node-ops.sh network-report-save
```

### Desktop and Chrome Diagnostics

Collect comprehensive XFCE desktop, Chrome, and display configuration diagnostics:

```bash
bash scripts/edge-node-ops.sh diagnostics
```

This action attempts to launch the default browser at `https://example.com` and Chrome at `about:blank`; it is not
passive. Run it only when those local browser launches are acceptable.

Aliases: `desktop-diagnostics`

Report file location: `diagnostics/desktop-chrome-diagnostics-YYYYmmdd-HHMMSS.log`

Captures:
* Browser default application registry
* Chrome launch tests and profile paths
* XFCE configuration and wallpaper settings
* Display settings and session logs
* Chrome debug logs (if available)
* Autostart entries and running display processes

Use when troubleshooting:
* Browser launch failures
* XRDP desktop not appearing
* Wallpaper or display issues
* Chrome sandbox or permission errors

### Poller Deploy (CLI)

Deploy or redeploy the distributed poller directly from CLI:

```bash
bash scripts/edge-node-ops.sh poller-deploy --poller-group 1
```

Aliases:
* `--poller-group <number>`
* `-g <number>`

This command still starts the interactive deployment prompts. Enter the desired group at the **Poller group**
prompt, even when passing `--poller-group`: if the prompt is left blank, the script uses `LIBRENMS_POLLER_GROUP`
from the invoking environment (default `1`), not necessarily the value passed on the command line.

### Internal Apps Gateway (optional)

The optional Internal Apps Gateway provides **clientless, agentless access** from the site LAN to specifically
enabled Blooming Color internal applications running in AWS. Users can access those applications with their normal
browser without installing a NetBird client or another gateway agent on their device. The edge node, not the client
device, connects to AWS over the NetBird overlay network.

The path is **LAN browser → site gateway → NetBird overlay → AWS ingress → internal application**. Caddy Layer 4
inspects TLS ClientHello SNI and forwards the unchanged TLS stream to the fixed AWS NetBird ingress
`100.115.206.224:443`; TLS is still terminated by the existing AWS Caddy instance. The gateway does not store
application certificates or application credentials. Appropriate DNS, network access, and application
authentication and authorization are still required.

![Clientless access to internal cloud apps: site DNS resolves the gateway and HTTPS passes through NetBird to the AWS ingress and internal apps](img/clientless-access-infographic.svg)

[Open or download the clientless access to internal cloud apps infographic](img/clientless-access-infographic.svg). Application names are
illustrative; access depends on the configured gateway allowlist and application authorization.

[View the private, clientless access example brochure](img/internal-apps-gateway-brochure.svg), including the edge node
as a NetBird Routing Peer.

The service is isolated in the `edge-app-gateway` Compose project and is disabled until explicitly configured and
deployed. It uses host networking so its connection to AWS follows the host's existing NetBird route. It binds only
to the configured site LAN address and TCP port; deployment does not publish ports, configure host routes, or manage
NetBird, Docker, the host firewall, DNS, DHCP, AWS, or the existing `edge-node` Compose project. The separate
`allow-ports` action can change UFW only when explicitly selected and confirmed.

Known listener addresses:

| Site | Host | LAN listener |
| --- | --- | --- |
| LOU | `bcl-edge-lou-01` | `10.130.10.101` |
| LOM | `bcl-edge-lom-01` | `192.9.200.249` |

**Lombard deployment snapshot (2026-12-24):** The gateway was reported working on `192.9.200.249:443`,
with TLS/SNI checks passing for the six configured production and test hostnames. The dashboard was configured
separately on TCP `19443` after TCP `9443` was found occupied; its two containers were reported up immediately
after redeployment. This is a point-in-time report, not a current health guarantee. Dashboard DNS resolution,
client certificate trust, authenticated access, and sustained readiness still require verification.

The version-controlled application inventory is in `app-gateway/applications.conf`. It lists three production and
three test hostnames. No application is enabled by default; enabling a test hostname requires `--allow-test`.
An SNI allowlist is not a substitute for AWS-side host routing, application authentication/authorization, or
production/test isolation. See [RUNBOOKS.md](RUNBOOKS.md#internal-apps-gateway) before piloting.

Gateway commands are handled by `scripts/app-gateway-ops.sh`. This direct command path bypasses the legacy
`check_required_files()` synchronization and does not create or rewrite the repository `.env`. The existing
interactive `edge-node-ops.sh` menu retains its legacy startup behavior, including `.env` synchronization; invoke
gateway commands directly when that side effect is not wanted. The general bootstrap and repair workflow do not
install or activate the gateway.

Example configuration and status commands:

```bash
bash scripts/edge-node-ops.sh app-gateway init --site LOU
bash scripts/edge-node-ops.sh app-gateway status
bash scripts/edge-node-ops.sh app-gateway catalog
bash scripts/edge-node-ops.sh app-gateway validate
bash scripts/edge-node-ops.sh app-gateway preflight
```

Initialization creates `app-gateway/gateway.env` with mode `600`, disabled and with no enabled hostnames. It refuses
to overwrite an existing file. Review and approve application selection before enabling it:
Gateway menu items **5** and **6** also offer numbered catalog selections without typing hostnames; applying the
saved gateway configuration requires a separate confirmation.

```bash
bash scripts/edge-node-ops.sh app-gateway enable robin.internal-apps.aws.internal.bloomingcolor.com
bash scripts/edge-node-ops.sh app-gateway enable robin-test.internal-apps.aws.internal.bloomingcolor.com --allow-test
bash scripts/edge-node-ops.sh app-gateway enable-gateway
bash scripts/edge-node-ops.sh app-gateway validate
bash scripts/edge-node-ops.sh app-gateway preflight
bash scripts/edge-node-ops.sh app-gateway baseline
bash scripts/edge-node-ops.sh app-gateway build
bash scripts/edge-node-ops.sh app-gateway deploy
```

Interactive mutations prompt for confirmation. Noninteractive mutations require `--yes`; enabling a test hostname
also requires `--allow-test`. Build and deployment are separate actions. Build only on a development workstation or
an approved maintenance window because compiling Caddy can consume substantial CPU, memory, bandwidth, and disk.
The deployment command never builds implicitly. Configuration edits do not restart a running gateway; use `deploy`
(or `apply`) explicitly to validate and apply them. `disable-gateway` explicitly stops the gateway container and
sets desired state disabled; `stop` leaves the desired configuration enabled for a later explicit start.

The image uses Caddy `2.11.9` and caddy-l4 commit
`83261eddca6a4a20bcdb8790f6393d9e6f140abf`, with amd64-pinned official Caddy base-image digests. caddy-l4 is an
experimental plugin whose API can change. Review its upstream compatibility and pin updates before rebuilding.

The Compose service runs Caddy as UID 0 with all capabilities dropped except `NET_BIND_SERVICE`, and keeps
`no-new-privileges`, a read-only root filesystem, and host networking. UID 0 is a security tradeoff: review and
approve it before production deployment. The image default remains non-root. Under Docker, a configured capability
may be present only in a non-root process's bounding set; with `no-new-privileges`, file capabilities cannot add
the missing privilege. Consequently TCP/8443 can work while TCP/443 fails with `bind: permission denied`.
Deployment checks the process's actual capabilities and Caddy-owned listener before reporting readiness; on failure
it stops the gateway and reports the gateway-only snapshot. See the [runbook](RUNBOOKS.md#internal-apps-gateway)
for verification, production acceptance, and rollback. This Compose-only change requires recreation, not an image
rebuild, if the current pinned gateway image is already built.

```bash
bash scripts/edge-node-ops.sh app-gateway test
bash scripts/edge-node-ops.sh app-gateway verify
bash scripts/edge-node-ops.sh app-gateway logs
bash scripts/edge-node-ops.sh app-gateway stop
bash scripts/edge-node-ops.sh app-gateway remove
```

`remove` removes only the gateway container; it preserves the image, site configuration, generated config, and
rollback snapshots. It does not remove volumes or alter other containers.

The repository includes an offline CLI/configuration regression test:

```bash
bash tests/test-app-gateway-ops.sh
```

On an approved isolated development Docker host, build a separately tagged image and run the restricted-port
integration test. It uses a private network namespace with privileged ports enforced and never binds host TCP/443:

```bash
docker build --platform linux/amd64 -t bcl-app-gateway-test:local -f Dockerfile.caddy .
APP_GATEWAY_TEST_IMAGE=bcl-app-gateway-test:local bash tests/test-app-gateway-privileged.sh --yes
```

An optional Docker integration test requires the locally built images, Docker Compose, OpenSSL, curl, and free
loopback TCP ports `18443`/`18444`. It starts a temporary TLS upstream and isolated test Compose project; run it
only when that local activity is acceptable. Build the collector test image separately:

```bash
docker build -t bcl-gateway-audit-test:local -f Dockerfile.gateway-audit .
APP_GATEWAY_TEST_IMAGE=bcl-app-gateway-test:local APP_GATEWAY_AUDIT_TEST_IMAGE=bcl-gateway-audit-test:local \
  bash tests/test-app-gateway-integration.sh --yes
```

No firewall, DNS, DHCP, or NetBird policy is changed automatically. Local DNS overrides, host firewall source
restrictions, and DHCP resolver distribution are separate, explicitly approved rollout stages. Do not run the
general bootstrap or repair mode as part of gateway deployment.

#### Optional gateway monitoring dashboard

A separate, opt-in HTTPS dashboard shows listener status, established IPv4 connections, and interface
traffic history. It runs in its own `edge-app-gateway-dashboard` Compose project, uses a local password and
certificate, and normally does not change or restart the gateway. The dark theme is the default; the light/dark switch
remembers the preference in the browser. Optional connection logging displays client endpoints, SNI
hostnames, and route outcomes with filters and indexed pagination in the authenticated dashboard. It is disabled by default and requires explicit
gateway and dashboard redeployment; see the [connection logging runbook](RUNBOOKS.md#optional-connection-logging).
Validate the new integration on an approved isolated host before production use.

Metric samples are taken every five seconds and kept in memory for up to 30 minutes; they reset when the dashboard
restarts. Health changes, alerts, and optional connection events are retained separately. Connection counts match
the configured local IPv4 address and port; interface traffic includes other workloads. Listener status does not
prove process identity or end-to-end application health, and TLS passthrough does not expose per-application HTTP
requests.
Opt-in per-app reachability checks send a verified HTTPS `GET /` through the configured gateway listener every
60 seconds, using each enabled hostname for SNI/Host. They do not follow redirects, send credentials, or test
authenticated functionality. The default expected responses are 2xx/3xx/401/403; per-app paths and statuses can
be overridden. Enable them with dashboard menu **14 — Enable per-app health checks**. System CAs are used by
default; an optional application CA bundle is mounted read-only. Probes contribute to gateway traffic and logs.
Dashboard menu **15 — Configure app health checks** selects enabled apps by number to edit or reset paths and
expected statuses; saving and dashboard deployment are separately confirmed.
The App Health tab highlights the verified leaf certificate expiring within 30 days in yellow and within 7 days in red.
Expired certificates fail TLS verification and are reported as such; unavailable or stale results are not treated
as healthy certificate dates.
The App Health tab retains 13 calendar months of status changes across dashboard redeployments, with paging and
application, change-type, and local date/time filters. Changes already deleted under the former 30-day policy
cannot be recovered by this update.
An outage is confirmed after two consecutive failures; recovery needs one successful probe. Durations are
probe-based estimates, and monitoring interruptions are marked unknown rather than counted as downtime.
The header and Alerts tab show confirmed probe outages; authenticated dashboard users can acknowledge them.
Acknowledgment is shared and does not resolve an outage or change gateway configuration. The dashboard does
not send external notifications. The Alerts tab separates the paginated active and unacknowledged queue (25 per page) from a pageable,
filterable history of recovered or interrupted alerts. Unacknowledged recovered or interrupted alerts appear
in both views. The header bell counts unacknowledged alerts and links to the active queue.
Deployment information distinguishes desired settings captured during dashboard deployment from fresh
gateway-reported Caddy version, build/Layer 4 revisions, uptime, and startup hostnames/upstream/resource limits.
Running information requires an updated audit-enabled gateway; it is explicitly unavailable otherwise.
See the [health-check and deployment runbook](RUNBOOKS.md#per-app-health-checks-and-deployment-information).
The existing interface RX/TX graphs remain available alongside gateway-only upload/download and NetBird
tunnel-interface graphs. Enable connection logging and rebuild/redeploy the gateway, collector, and dashboard
to obtain gateway counters; disabled, stale, and missing sources are explicitly labeled, not shown as zero.
Connection event retention targets 13 calendar months but may be shorter when storage or segment limits are reached;
the Connections tab shows event-segment usage against the 8 GiB cap. The gauge excludes the SQLite index,
backups, and other disk usage; monitor free disk separately. See the
[connection logging runbook](RUNBOOKS.md#optional-connection-logging).
Gateway totals include active approved TLS streams (including handshake bytes), count each direction once, and
reset on Caddy restart. Rejected streams and tunnel overhead are excluded. An optional dashed overlay compares
gateway rates with interface RX/TX on one scale; separate charts share time alignment but scale independently.
NetBird graphs show all traffic on `NETBIRD_INTERFACE` (default `wt0`), not just gateway traffic. Gateway-container
CPU and throttling indicators require cgroup v2; 100% CPU means one core. These observations help investigate
bottlenecks but cannot alone attribute them to Caddy, NetBird, clients, or AWS.
The header and footer remain visible while the dashboard content scrolls. The footer displays the dashboard
release version; update it in `app-gateway/dashboard/index.html` for each release and rebuild/redeploy the dashboard.
The dashboard opens on **Overview** and provides five tabs:

* **Overview:** listener, connection, interface, gateway, and NetBird observations.
* **App Health:** per-app probes, certificate-expiry warnings, and filterable health-change history.
* **Alerts:** the paginated active queue and filterable alert history, with shared acknowledgment.
* **Connections:** storage usage and filterable, paginated connection events.
* **Deployment:** desired settings alongside fresh gateway-reported build and startup information.

Background updates continue across tabs, and connection filters/pages are preserved while switching. Use
Left/Right arrows, Home, and End to navigate the tabs; the tab bar wraps on small screens.
The header identifies Lombard or Louisville from the configured gateway site code; other valid codes appear as
codes. Redeploy the dashboard after changing the site code; if it is unavailable or invalid, the dashboard displays
**Site unavailable**.

Open **Gateway Monitoring Dashboard** in the main menu (item 12), or the gateway menu (item 20), for status,
deploy/redeploy, start, stop, restart, logs, and removal. The deployment wizard prompts for the listener, interface,
dashboard hostname, unprivileged HTTPS port, bind addresses, credentials, and certificate; it asks for confirmation
before saving and recreating containers. DNS, client certificate trust, NetBird policy, and any firewall rules must
be arranged separately. See the [dashboard runbook](RUNBOOKS.md#optional-gateway-monitoring-dashboard) for
prerequisites, client trust, security considerations, and isolated lifecycle commands. The wizard can optionally
enable connection logging; dashboard menu item **10 — Update gateway + dashboard** rebuilds and redeploys the
gateway, collector, and dashboard, including when logging is already enabled.
Either path requires confirmation and builds and redeploys the gateway, briefly interrupting connections. Without
that selection, dashboard deployment remains separate.

For an existing dashboard, menu item 11 switches to a persistent local Caddy CA; item 12 shows its public
certificate and fingerprint. Menu item 13 installs trust on an Ubuntu/Chromium workstation. Repeat for each
authorized client as described in
the [dashboard runbook](RUNBOOKS.md#local-dashboard-ca-and-client-trust). No public DNS-01 setup is required.

The following screenshots use **illustrative sample data**, not live gateway metrics:

**Overview — dark theme**

![Gateway monitoring dashboard in dark theme with sample metrics](img/gateway-dashboard-dark.png)

**Overview — light theme**

![Gateway monitoring dashboard in light theme with sample metrics](img/gateway-dashboard-light.png)

<details>
<summary>More dashboard views</summary>

**Application health and recent changes**

![Application health probes, certificate expiry, and recent health changes](img/gateway-dashboard-health.png)

**Active alerts**

![Active application health alerts with acknowledgment actions](img/gateway-dashboard-active-alerts.png)

**Alert history**

![Alert history with filters and acknowledgment status](img/gateway-dashboard-alerts.png)

**Connection events and storage**

![Connection event storage gauge, filters, and event table](img/gateway-dashboard-connections.png)

**Deployment information**

![Desired and gateway-reported deployment information](img/gateway-dashboard-deployment.png)

</details>

---

# 7. Configure Networking

Identify interfaces:

```bash
ip a
```

Create Netplan:

```bash
sudo nano /etc/netplan/00-edge.yaml
```

Example:

```yaml
network:
 version: 2
 renderer: NetworkManager

 ethernets:
   eno1:
     dhcp4: false
     addresses:
       - 192.9.200.50/24

     routes:
       - to: default
         via: 192.9.200.1

     nameservers:
       addresses:
         - 192.9.200.10
         - 1.1.1.1
```

Apply:

```bash
sudo netplan apply
```

Note:
Desktop-enabled bootstrap runs now force NetworkManager ownership so interfaces are available in
`nmcli`, `nm-applet`, and `nm-connection-editor`.

---

# 8. Join NetBird

When the bootstrap script runs with `NETBIRD_SETUP_KEY`, the node enrolls as a NetBird peer during that same run. You do not need to run the bootstrap script again.

After the peer appears in the dashboard, create the network route or exit node that points at it and assign the appropriate distribution group or auto-apply setting. Use a network route for site-to-site access to private subnets, or an exit node if you want the peer to carry internet-bound traffic for connected clients. That dashboard step is what makes the peer act as the routing endpoint for your site network.

Verify:

```bash
netbird status
```

Configure as:

Primary Metric:
10

Existing peers:
100

---

# 9. GUI and XRDP

The bootstrap script installs XFCE, LightDM, XRDP, Google Chrome, GNOME keyring components needed by Chrome, sets the BloomingEdge wallpaper, configures the admin user's XFCE session, updates `/etc/xrdp/startwm.sh`, and enables the relevant services.

For existing nodes where desktop behavior needs to be corrected (for example local console input issues or wallpaper not applying), rerun bootstrap in repair mode:

```bash
sudo EDGE_ADMIN_USER=netadmin \
REPAIR_MODE=yes \
INSTALL_DESKTOP=yes \
INSTALL_BLOOMINGEDGE_WALLPAPER=yes \
bash scripts/bootstrap-edge-node.sh
```

If you skip desktop installation by setting `INSTALL_DESKTOP=no`, complete the GUI and XRDP setup manually before remote access testing.

The only reason to use the desktop is emergency or out-of-band administration. Normal day-to-day management should happen over SSH and NetBird.

Test:

Windows:

mstsc

Connect:

NetBird-IP

---

# 10. Portainer Server

The bootstrap script deploys a standalone Portainer CE server container by default so the node can be managed from Portainer without a separate install step.

Verify:

```bash
docker ps --filter name=portainer
```

---

# 11. SNMP Agent, Portainer, and LibreNMS Stack

The bootstrap script installs and starts the host SNMP daemon (`snmpd`). LibreNMS and other monitoring systems use that service to poll the node.

## Recommended Poller Deployment (CLI Menu)

Deploy the distributed LibreNMS poller agent from the CLI menu:

```bash
sudo bash scripts/edge-node-ops.sh
```

Menu path:

1. `2) LibreNMS Poller Agent`
2. `2) Deploy/Re-Deploy Poller Agent`

During deployment, provide the AWS Triad LibreNMS backend values:

* `DB_HOST` / `DB_PORT`
* `DB_NAME` / `DB_USER` / `DB_PASSWORD`
* `REDIS_HOST` / `REDIS_PORT` (a blank host uses the configured Redis default, not a separately entered `DB_HOST`)
* `RRDCACHED endpoint` (defaults to `<central-host>:42217`)
* `Poller group` (default `1`)

Environment defaults for deploy/redeploy must be exported by the invoking shell; the operations script does not
source the repository `.env`:

* `LIBRENMS_POLLER_CENTRAL_HOST` sets the shared central Triad hostname for DB/Redis defaults unless their specific
  host variables are set. If Redis is on the entered DB host, enter the same hostname at the Redis prompt.
* `LIBRENMS_POLLER_RRDCACHED_ENDPOINT` overrides the default RRDCACHED endpoint.
* `LIBRENMS_POLLER_GROUP` supplies the group used when the group prompt is left blank; the default is `1`.
* Despite the template entries, `LIBRENMS_POLLER_DB_PORT` and `LIBRENMS_POLLER_REDIS_PORT` do not set the
  interactive port defaults; enter non-default ports at the prompts.
* `LIBRENMS_RRDCACHED_ENDPOINT` is required by the optional local Compose stack. The operations script supplies a
  default for its own Compose calls, but direct `docker compose` commands must obtain it from `.env` or the environment.

The wizard builds the pinned local LibreNMS NRPE image (`bcl-librenms:26.3.1-nrpe` by default) and creates a poller
container (`librenms-dispatcher-agent` by default) with distributed dispatcher mode enabled. It may initialize
`/opt/librenms/.env` and replace an existing poller container after confirmation. The image is based on LibreNMS
`26.3.1` and includes `nrpe-plugin` `4.1.1-r0`. The wizard's text saying a blank Redis host reuses the entered
`DB_HOST` is inaccurate; check the Redis prompt value explicitly.

## Poller Group Assignment Standard

Use non-zero poller groups for edge nodes so Triad does not compete for the same device checks.

Recommended site mapping:

* `0` = Triad/core only (do not assign edge-only devices here)
* `1` = LOM edge site
* `2` = LOU edge site
* `3` = Next edge site (assign this to your next site code)

Operational rule:

* Devices on edge subnets should be assigned to that edge site's non-zero group.
* The edge poller container should run with the matching `SIDECAR_GROUP` value.
* Avoid leaving edge devices in poller group `0`, which can cause status flapping if Triad cannot reach the subnet.

### Triad Console Configuration (Required)

Configure poller groups in the AWS Triad LibreNMS web console so only one polling domain owns each edge subnet.

1. In Triad LibreNMS, create poller groups for each edge site (for example `1=LOM`, `2=LOU`, `3=<next-site>`).
2. Keep group `0` reserved for Triad/core-reachable devices only.
3. Edit each edge device and set `Poller Group` to the matching non-zero site group.
4. Confirm the edge poller at that site is deployed with the same group value (`SIDECAR_GROUP`).
5. Do not assign edge devices to group `0`, and do not mix the same edge subnet across multiple groups.

If menu names differ in your LibreNMS build, use the device edit page and poller-group fields as the source of truth.

## How It Talks to AWS Triad LibreNMS/SNMP

Communication flow:

1. NetBird provides the encrypted overlay path between this edge node and AWS Triad.
2. The edge poller agent establishes outbound connections to AWS Triad LibreNMS backend services (MariaDB and Redis) over NetBird.
3. AWS Triad LibreNMS scheduler/dispatcher coordination is exchanged through those DB/Redis channels.
4. The edge poller performs SNMP polling (`UDP/161`) against local site devices and edge infrastructure reachable from this node.
5. Polling results, discoveries, and state updates are written back to AWS Triad LibreNMS through the same NetBird-protected backend channels.
6. Separately, the local host `snmpd` service allows AWS Triad LibreNMS to poll this edge node itself (also over NetBird).

Operationally, this means AWS Triad remains the source of truth for monitoring data and alerting, while the edge poller executes SNMP collection close to site devices.

After the node is reachable over NetBird, edit the SNMP configuration and restrict access to your NetBird subnet.

```bash
sudo nano /etc/snmp/snmpd.conf
```

Set a read-only community string and permit only your management subnet. A simple starting point looks like this:

```conf
agentAddress udp:161
rocommunity <snmp-community> <netbird-subnet>
sysLocation Edge node
sysContact netadmin
```

Then restart the service and make sure it starts on boot:

```bash
sudo systemctl restart snmpd
sudo systemctl enable snmpd
```

If UFW is enabled, allow SNMP from the same subnet only:

```bash
sudo ufw allow from <netbird-subnet> to any port 161 proto udp
```

### Optional local LibreNMS stack

The repository includes a separate, optional `local-stack` Compose profile for:

* LibreNMS (`librenms`)
* LibreNMS dispatcher (`dispatcher`)
* MariaDB (`db`)
* Redis (`redis`)

This profile uses its own local database and Redis; it is not the recommended distributed poller deployment above.
Portainer Server is deployed separately by bootstrap, not by this Compose file. The local stack still requires a
central Triad `LIBRENMS_RRDCACHED_ENDPOINT`. Review the topology, credentials, exposed port, and available resources
before enabling it.

If `.env` does not exist, copy `env_example.txt` to `.env`, restrict its permissions, and set strong credentials and
the approved RRDCached endpoint. Bootstrap or a non-gateway operations command can later overwrite matching values,
as described in [Repository `.env` Auto-Initialization and Sync](#repository-env-auto-initialization-and-sync).

Then start the stack from the repository root:

```bash
sudo docker compose --profile local-stack up -d --build
```

Verify:

```bash
docker compose --profile local-stack ps
docker ps --filter name=portainer
systemctl status snmpd
```

Use LibreNMS to add this node as a polled device after SNMP is reachable over NetBird.

How this communicates with AWS Triad:

1. NetBird creates the encrypted overlay between this edge node and the AWS Triad environment.
2. The bootstrap-deployed standalone Portainer Server publishes ports `9000` and `9443` on this node. Authorized
   operators can reach its HTTPS UI over the LAN or NetBird, subject to site firewall and access policy.
3. If explicitly enabled, the optional local LibreNMS services (`librenms`, `dispatcher`, `db`, `redis`) run on
   this node. Their local database is separate from the distributed poller's central Triad backend.
4. The recommended distributed poller exchanges coordination and graph data with Triad services over NetBird.
5. Restrict operational access (SSH, Portainer, monitoring traffic) to approved management sources.

AWS Triad configuration steps:

1. In NetBird, place AWS management services (Portainer server, AWS LibreNMS, automation hosts) in a management group, and place BloomingEdge nodes in an edge group.
2. Create NetBird access policies that allow management-to-edge traffic only for required ports:
  * TCP 22 for SSH
  * TCP 9000 and 9443 for Portainer Server
  * UDP 161 for SNMP polling
  * Any additional monitoring ports used by your standards
3. Do not publish these management services to public internet paths; use NetBird overlay addressing as the primary path.

Access the standalone Portainer Server:

1. Open `https://<node-lan-or-netbird-ip>:9443` from an authorized management client.
2. Validate the server certificate and sign in; confirm the local container inventory is visible.
3. Restrict Portainer access and administrative permissions to approved operators. Port `9000` is also published by
   bootstrap; do not rely on it unless its use is explicitly approved.

The node runs Portainer Server, not a Portainer Agent. Its web UI port is not a Portainer Agent endpoint for
registering the node in another Portainer Server.

LibreNMS in AWS to BloomingEdge:

1. In AWS LibreNMS, add each BloomingEdge node as a device using its NetBird IP address and SNMP credentials.
2. Assign each node to site groups so alert routing and maintenance windows can be managed per location.
3. If you are using distributed pollers, map the correct poller group to each site and ensure NetBird policies allow poller-to-device SNMP paths.
  * In practice: Triad/core devices stay in group `0`; LOM devices use group `1`; LOU devices use group `2`; next site uses group `3`.
  * Verify each edge poller container uses the matching `SIDECAR_GROUP` value from its deployment wizard/CLI.
4. Add service checks for internal stack endpoints you want AWS to track (for example Portainer Server reachability or application health URLs on the edge host).
5. Validate by running discovery and polling, then confirm graphs and alerts populate for both the host and selected internal services.

---

# 12. Firewall

When `CONFIGURE_UFW=yes` (the default), bootstrap enables UFW and attempts to allow:

* SSH
* TCP 3389 for XRDP
* TCP 9000 and 9443 for Portainer

These are not source-restricted by the bootstrap rules. If either Portainer port already appears in UFW status,
the script skips adding both Portainer rules, so verify each rule and actual service reachability. Review existing
policy and obtain approval before narrowing access to authorized management sources. Docker-published ports can
bypass ordinary UFW filtering; verify the effective Docker and network firewall policy rather than relying on UFW
alone to restrict Portainer.

LAN or NetBird management access depends on the approved site policy.

If your site uses additional management services, add only the ports you actually need.

---

# 13. Validation

Verify:

```bash
docker ps
netbird status
systemctl status xrdp
systemctl status chrony
```

Test:

* Remote Desktop
* NetBird Routing
* SNMP Polling
* Portainer

## Operations CLI Menu

The repository includes an interactive operations menu script for day-2 node administration:

```bash
sudo bash scripts/edge-node-ops.sh
```

The menu provides high-level operations for:

* LibreNMS distributed poller deployment, status, logs, and removal
* Standalone Portainer container lifecycle and logs
* NetBird peer operations (`status`, `up` with setup key, `down`, and service restart)
* Quick node health checks for core services and containers
* Optional Internal Apps Gateway operations (independent Compose project)
* Optional gateway monitoring dashboard operations (separate Compose project)

---

# 14. Production Cutover

Add the node as a secondary routing peer first.

Validate that traffic flows correctly.

Promote the node by assigning it metric 10.

Keep legacy peers at metric 100 so they remain secondary.

Verify failover before you cut over production traffic.

---

# Final Architecture

The Lombard and Louisville nodes are separate site peers, not a chain. Each connects through NetBird to the AWS
Triad and Internal-Apps VPCs. Authorized administrators can reach host management over the LAN or NetBird, subject
to site policy. Backup routing peers and their priorities are site-specific and should be verified in NetBird.

See the [architecture diagram](#edge-node-architecture) for optional services and traffic paths.
