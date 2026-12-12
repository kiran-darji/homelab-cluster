# docker-stack

A k3s (lightweight Kubernetes) deployment of a set of official, publicly available container images, managed together and pushed to Git. Currently includes Grafana, InfluxDB, Telegraf, node-exporter, and Mosquitto; more services can be added over time, and more physical devices can be added to the cluster over time too — see [Adding a new device](#adding-a-new-device).

> Migrated from a single-host `docker-compose.yml` to k3s.

**Contents:** [Services](#services) · [Requirements](#requirements) · [Installing k3s](#installing-k3s) ([label a storage node](#label-a-node-for-stateful-storage)) · [Configuration](#configuration) ([firewall](#required-host-level-setup-firewall)) · [Usage](#usage) ([accessing the services](#accessing-grafana-influxdb-and-mosquitto), [MQTT test topics](#mqtt-test-topics)) · [Adding a new device](#adding-a-new-device) ([Alpine/postmarketOS](#alpine-and-postmarketos-devices), [moving storage](#moving-storage-to-a-dedicated-node)) · [Troubleshooting](#troubleshooting) · [Adding another service](#adding-another-service)

## Services

- **Grafana** (`grafana/grafana`) — dashboards, backed by InfluxDB. Ships with five dashboards provisioned as code (`grafana/provisioning/dashboards/`), auto-loaded into a "Docker Stack" folder on startup: **Cluster Overview** (the cluster as a whole: total nodes/pods/cores/memory/storage, cluster-wide CPU/memory/storage use, a summary row per node, and every pod with its node and resource use), **Node Overview** (one node in detail, picked at the top: CPU per core, memory, temperature, load, network, disk I/O, filesystems, and the pods running on it), **Pod / Container Overview** (per-pod/per-container cpu/mem/net and which node each pod runs on, filterable by node, namespace and pod), **Stack Health** (nodes reporting, plus Telegraf/Grafana/InfluxDB/Mosquitto self-monitoring), and **MQTT Test Messages** (the raw messages from the [test topics](#mqtt-test-topics), newest first, filterable by topic). Node metrics are tagged with the node name by each node's `telegraf-kubelet` pod, which scrapes its own node's node-exporter. Add new dashboards by dropping another JSON file in that directory, then `just reload` — no UI import needed. Dashboards are read-only in the UI (`allowUiUpdates: false`); edit the JSON and reload.
- **InfluxDB** (`influxdb:2`) — metrics store. Its PVC is capped at 10Gi (`k8s/20-influxdb.yaml`) and no bucket retention period is set, so — unlike the old compose volume, which just grew unbounded on whatever host disk space existed — data written after the volume fills will start failing. Worth setting a retention policy (`influx bucket update`) or bumping the PVC size before leaving this running unattended long-term
- **Telegraf** — two workloads, split by scope:
  - a single central `telegraf` Deployment: writes to InfluxDB, self-monitoring, subscribes to Mosquitto's `$SYS` topics, and scrapes Grafana's/InfluxDB's `/metrics` plus every node-exporter pod on the cluster (auto-discovered via the Kubernetes API — no static target list, so newly-joined devices need no config change)
  - a `telegraf-kubelet` DaemonSet, one pod per node: polls that node's own kubelet for per-pod/per-container resource stats — the Kubernetes-native replacement for the old Docker-socket-based per-container metrics (there's no Docker socket in a k3s/containerd cluster)
- **node-exporter** (`prom/node-exporter`) — a DaemonSet, one pod per node, `hostNetwork: true` for accurate host-level network-interface numbers. Runs on every node automatically, present or future
- **Mosquitto** (`eclipse-mosquitto:2`) — MQTT broker on port `1883`, for external pub/sub clients (e.g. IoT/home-automation devices) independent of the metrics pipeline above. Requires username/password auth (no anonymous connections) via a generated password file — see [Configuration](#configuration). Telegraf uses the same credentials to subscribe to its `$SYS` topics for broker health metrics, and to the `test/#` topics — see [MQTT test topics](#mqtt-test-topics)

Grafana admin credentials, InfluxDB init credentials, and Mosquitto credentials come from `.env`, which is gitignored and must be created per machine — see [Configuration](#configuration). They're loaded into the cluster as a Kubernetes `Secret`, not read from `.env` directly by the running pods.

## Requirements

- [k3s](https://docs.k3s.io/) — a lightweight, single-binary Kubernetes distribution. Ships with a container runtime (containerd), an ingress controller (Traefik), a `LoadBalancer` implementation (ServiceLB/"Klipper"), and a default storage class (`local-path`) out of the box — nothing extra to install for this stack to work
- `kubectl` (k3s installs its own; see below)
- [just](https://github.com/casey/just) command runner
- [Docker](https://docs.docker.com/get-docker/) — not used to run the stack itself, only as a one-off local utility to generate Mosquitto's password file (see [Configuration](#configuration))
- `ufw` (`sudo apt install ufw`) — for the required firewall rules on every node (see [Required host-level setup](#required-host-level-setup-firewall)); swap in your distro's firewall tool if it isn't Debian/Ubuntu-based

## Installing k3s

Setting up your **first** device (the control-plane/server) is a sequence spanning the next few sections — unlike [Adding a new device](#adding-a-new-device), which is one self-contained numbered list, this one is broken across sections because each step is reused elsewhere (labeling, configuration). The full order:

1. Install k3s (this section, right below)
2. [Label this node for storage](#label-a-node-for-stateful-storage)
3. [Set up `.env`/`mosquitto/passwd` and generate Secrets](#configuration)
4. [Set up the required firewall rules](#required-host-level-setup-firewall)
5. `just up`, then `just bucket test 7d` — see [Usage](#usage)
6. If anything doesn't come up clean, see [Troubleshooting](#troubleshooting)

On the machine that will be your cluster's control-plane node (today: your only node):

**(Raspberry Pi OS only) Enable cgroup memory accounting first, before installing k3s.** k3s needs `cgroup_memory=1 cgroup_enable=memory` on the kernel command line, which Raspberry Pi OS doesn't turn on by default. Without it, the k3s service installs and *appears* to succeed, but actually fails to start (`journalctl -xeu k3s` shows `Error: failed to find memory cgroup (v2)`, and `systemctl status k3s` sits in `activating (auto-restart)` forever). Fixing this after the fact needs a reboot anyway, so do it first:
```sh
sudo sed -i 's/$/ cgroup_memory=1 cgroup_enable=memory/' /boot/firmware/cmdline.txt   # or /boot/cmdline.txt on older Raspberry Pi OS releases
sudo reboot
```
After reboot, confirm it took — the output should include `memory`:
```sh
cat /sys/fs/cgroup/cgroup.controllers
```
Skip this entirely on non-Pi devices (most other distros, e.g. Ubuntu Server, already ship with this on).

```sh
curl -sfL https://get.k3s.io | sh -
```

This installs k3s as a systemd service and writes a kubeconfig to `/etc/rancher/k3s/k3s.yaml`, readable only by root (if this machine runs Alpine Linux or postmarketOS instead, the same caveats in [Alpine and postmarketOS devices](#alpine-and-postmarketos-devices) apply here too — that section is written for agent nodes, but the OpenRC/cgroup/package differences are identical for a server install).

Point `kubectl` at it. This needs **both** steps below, not just one — copying the file alone isn't enough: the `kubectl` the installer just symlinked to `/usr/local/bin/kubectl` is k3s's own bundled build, and unlike a standalone `kubectl` it does *not* fall back to the conventional `~/.kube/config` location on its own — it defaults straight to the root-owned `/etc/rancher/k3s/k3s.yaml` regardless, unless `KUBECONFIG` is explicitly set to override that:

```sh
mkdir -p ~/.kube
sudo cp /etc/rancher/k3s/k3s.yaml ~/.kube/config
sudo chown $(id -u):$(id -g) ~/.kube/config
echo 'export KUBECONFIG=~/.kube/config' >> ~/.bashrc   # zsh: ~/.zshrc instead
export KUBECONFIG=~/.kube/config                       # for the current shell too
kubectl get nodes   # should show your one node, Ready
```

`just` shells out to `kubectl`, so as long as `kubectl` is configured, the `just` recipes below work unchanged regardless of how many nodes the cluster has.

### Label a node for stateful storage

Grafana, InfluxDB, and Mosquitto persist data via k3s's built-in `local-path` storage class, which ties a volume to whichever node it first binds on. Rather than pin these to "whichever node happens to be the control plane," the manifests target any node labeled `role=storage`:

```sh
kubectl label node <node-name> role=storage
```

Verify it took: `kubectl get nodes -l role=storage` should list that node.

Find `<node-name>` with `kubectl get nodes`. **For now, label your only (control-plane) node this way** — the stack won't schedule until some node carries this label. The plan is to move this label to a dedicated worker node with more storage once it joins the cluster; see [Moving storage to a dedicated node](#moving-storage-to-a-dedicated-node) for how to do that without losing data.

## Configuration

`.env` is not committed to this repo (even though it's private) — create it yourself on every machine that runs this stack, using this template. It's copy-paste ready as written — deliberately no inline `# comments` on any `KEY=VALUE` line, since `kubectl create secret --from-env-file` (what `just secrets` uses) only recognizes a `#` as a comment when it's the first character of its own line, not a trailing annotation; an inline comment would silently become part of the secret value if pasted as-is:

```sh
GRAFANA_ADMIN_USER=admin
GRAFANA_ADMIN_PASSWORD=changeme

INFLUXDB_INIT_USERNAME=admin
# INFLUXDB_INIT_PASSWORD: minimum 8 characters
INFLUXDB_INIT_PASSWORD=changeme
INFLUXDB_INIT_ORG=docker-stack
INFLUXDB_INIT_BUCKET=metrics
# INFLUXDB_INIT_ADMIN_TOKEN is used by both Telegraf (write) and Grafana (query)
INFLUXDB_INIT_ADMIN_TOKEN=changeme

MOSQUITTO_USERNAME=changeme
MOSQUITTO_PASSWORD=changeme
```

Set real, unique values for every `changeme` (e.g. `openssl rand -base64 24` for passwords, `openssl rand -base64 32` for the token) and store them in your password manager.

Mosquitto can't read credentials from `.env` directly — the official image doesn't do env-var substitution into `mosquitto.conf`. Instead, generate its password file *from* the values you just set in `.env`, once (and again any time those values change):

```sh
set -a; source .env; set +a
docker run --rm --user "$(id -u):$(id -g)" \
  -e MOSQUITTO_USERNAME -e MOSQUITTO_PASSWORD \
  -v "$(pwd)/mosquitto:/mosquitto/config" eclipse-mosquitto:2 sh -c \
  'mosquitto_passwd -b -c /mosquitto/config/passwd "$MOSQUITTO_USERNAME" "$MOSQUITTO_PASSWORD"'
```

Verify: `cut -d: -f1 mosquitto/passwd` should print your `MOSQUITTO_USERNAME`. If Docker reports `permission denied` on `/var/run/docker.sock`, run the `docker` line as `sudo -E docker run ...` — the `-E` matters, since plain `sudo` drops the variables `-e` passes through. If `mosquitto/passwd` already exists from the old compose setup, it's owned by UID `1883` and can't be overwritten as your user, so `sudo rm mosquitto/passwd` first.

This is a one-off local utility invocation via plain `docker run` — it has nothing to do with the cluster's own container runtime, it just needs *a* Docker install somewhere convenient to run `mosquitto_passwd`. `--user "$(id -u):$(id -g)"` makes the resulting file owned by you rather than root (the container's default), so the next step — reading it into a Secret — doesn't depend on whatever permissions `mosquitto_passwd` happens to default to; this differs from the old compose version, which needed the file readable by an in-container `mosquitto` process and so chowned/chmodded it for that — moot now, since the Secret's `fsGroup`/`defaultMode` (in `k8s/30-mosquitto.yaml`) control in-pod permissions independently of this local file's own. This writes `mosquitto/passwd`, which is gitignored like `.env`.

Once `.env` and `mosquitto/passwd` both exist, load them into the cluster as Kubernetes Secrets:

```sh
just secrets
```

Verify: `kubectl get secrets -n docker-stack` should list `stack-secrets` and `mosquitto-passwd`.

`.env` and `mosquitto/passwd` stay the single source of truth for these credentials — `just secrets` (re)creates the `stack-secrets` and `mosquitto-passwd` Secret objects from them; it's also run automatically as part of `just up`. Note that `just secrets` alone doesn't reach already-running pods — env vars sourced from a Secret are only read at container start, not live-reloaded — so after changing `.env`/`mosquitto/passwd` on a stack that's already up, use `just reload` instead (or `just secrets && just restart`).

MQTT on port `1883` has no TLS, so credentials and payloads travel in cleartext; if a node is reachable beyond a trusted LAN, restrict `1883` the same way as the port below.

### Required host-level setup (firewall)

**On every node**, before or as part of enabling a firewall — this is easy to under-scope, since enabling a firewall without every one of these open doesn't error clearly, it just silently breaks something (cluster networking, monitoring, or reaching a UI) depending on which port got missed. If you're using `ufw`, note its default policy is *deny incoming* the moment you `ufw enable`, so every rule below has to exist first (or in the same breath). **That includes SSH** — leave out `22` and `ufw enable` won't drop the session you ran it from, but every *new* SSH connection will silently time out, locking you out until you get console access (see [Troubleshooting](#troubleshooting)):

| Port | Protocol | Purpose | Why it needs to be here |
|---|---|---|---|
| `22` | TCP | SSH | so you can still log in after `ufw enable` — the one rule that locks you out if it's missing |
| `6443` | TCP | Kubernetes API | agents register and stay connected through this — strictly only needed on the server, but see below for why this repo opens it everywhere |
| `8472` | UDP | Flannel VXLAN | pod-to-pod traffic across nodes |
| `10250` | TCP | Kubelet API | `kubectl logs`/`exec`, and `telegraf-kubelet` polling its own node's stats |
| `9100` | TCP | node-exporter `/metrics` | `hostNetwork: true` binds this to every real interface, and it has no auth — this one needs a `deny`-the-rest rule too, not just `allow` (see below) |
| `3000` | TCP | Grafana UI | so you can actually open it in a browser |
| `8086` | TCP | InfluxDB UI/API | ditto |
| `1883` | TCP | Mosquitto MQTT | cleartext, no TLS — see the note in [Configuration](#configuration) |
| all | all | from k3s's pod (`10.42.0.0/16`) and service (`10.43.0.0/16`) ranges | pods reaching the node itself arrive from these addresses, not the LAN — without this they can lose the Kubernetes API and `9100` scrapes |

```sh
sudo ufw allow from <your-lan-or-node-subnet> to any port 22 proto tcp
sudo ufw allow from <your-lan-or-node-subnet> to any port 6443 proto tcp
sudo ufw allow from <your-lan-or-node-subnet> to any port 8472 proto udp
sudo ufw allow from <your-lan-or-node-subnet> to any port 10250 proto tcp
sudo ufw allow from <your-lan-or-node-subnet> to any port 3000 proto tcp
sudo ufw allow from <your-lan-or-node-subnet> to any port 8086 proto tcp
sudo ufw allow from <your-lan-or-node-subnet> to any port 1883 proto tcp
sudo ufw allow from 10.42.0.0/16
sudo ufw allow from 10.43.0.0/16
sudo ufw allow from 127.0.0.1 to any port 9100
sudo ufw allow from <your-lan-or-node-subnet> to any port 9100
sudo ufw deny 9100
sudo ufw enable
```

Verify: `sudo ufw status verbose` should list every rule above (`Status: active` at the top), and `9100`'s `DENY` line should appear *after* its `ALLOW` lines and the two `10.4x` lines.

Adjust `<your-lan-or-node-subnet>` to whatever range your k3s nodes' (and your own laptop/phone's, for reaching the UIs) real IPs fall in — typically your home LAN's subnet. Order matters here — `ufw` matches top-to-bottom, so the `allow` rules that cover `9100` must come before its `deny` rule, which is why `9100` alone (unlike everything else here) gets an explicit `deny` rather than just being left unmentioned by any rule. If `deny 9100` is already in place, add the two `10.4x` rules with `sudo ufw insert 1 allow from 10.42.0.0/16` (and the same for `10.43.0.0/16`) so they land above it.

**Special case — reaching the UIs over Tailscale.** If this node also runs `tailscaled`, the LAN-subnet rules above don't cover a device that's only on your tailnet and not on the LAN — Tailscale traffic arrives over the `tailscale0` interface from the `100.64.0.0/10` CGNAT range, not your LAN's subnet. Add rules scoped to the interface rather than widening `<your-lan-or-node-subnet>` to include that whole CGNAT range:

```sh
sudo ufw allow in on tailscale0 to any port 3000 proto tcp
sudo ufw allow in on tailscale0 to any port 8086 proto tcp
```

Scoping to `in on tailscale0` trusts only traffic that actually arrived over the tunnel — tighter than `allow from 100.64.0.0/10`, since a regular network interface can have its source IP spoofed but only Tailscale itself can deliver packets on `tailscale0`. These two lines don't need `<your-lan-or-node-subnet>` filled in anywhere; the interface is the whole scope. Verify: `sudo ufw status verbose` should show both `ALLOW IN` on `tailscale0`. If you SSH into this node over Tailscale rather than the LAN, also add `sudo ufw allow in on tailscale0 to any port 22 proto tcp` — the LAN-scoped `22` rule above doesn't cover tailnet traffic either.

Leave `6443`/`8472`/`10250`/`9100` out of this — those are k3s-internal/node-to-node ports, not ones you'd want reachable from an arbitrary tailnet device unless that device is itself about to join the cluster. If you *do* want a new node to join over Tailscale rather than the LAN, repeat the full rule set above with `in on tailscale0` in place of `from <your-lan-or-node-subnet>` for every port, then use that node's Tailscale IP (`tailscale ip -4`) as `<server-ip>` in step 5 of [Adding a new device](#adding-a-new-device).

**Same rules on every node, not just the server or the `role=storage` one** — that's simpler than tracking exactly which node needs which port, and it's cheap since every rule above is already scoped to your trusted subnet, not the open internet:
- `6443`/`8472`/`10250` are k3s's own requirements; without them a joining node can't reach the server or the cluster network at all
- `9100`/`telegraf-kubelet`'s use of `10250` both work the same way regardless of which node they're on, because Kubernetes masquerades pod-originated traffic onto the node's real IP before it leaves the node — so the *subnet*-based rules above cover it even though the traffic technically starts from a pod, not the node itself
- `3000`/`8086`/`1883` only have a real backend on the node(s) labeled `role=storage`, but k3s's bundled ServiceLB (Klipper) opens the port on *every* node regardless — each one runs a small proxy that forwards to wherever the actual pod is — so `kubectl get svc -n docker-stack` will show every node's IP as reachable, and every node needs the port open for that to actually work

Official reference for k3s's own three ports, in case they change in a future release: [k3s networking requirements](https://docs.k3s.io/installation/requirements#networking).

### Optional host-level setup: fewer SD card writes

The stack already keeps writes down: every Telegraf buffers in RAM and writes to InfluxDB once a minute (`flush_interval = "60s"`), only metrics a dashboard actually uses are kept (`namepass` lists in `telegraf/*.conf`), and every service logs warnings and errors only. Two sources sit outside this repo and need setting up once per Pi:

1. **systemd journal in RAM.** k3s, the kubelet and containerd log to the journal, by default on disk. This keeps it in memory, capped at 32 MB; the trade-off is that logs from before a reboot are gone after one, so `journalctl -b -1` stops working:
   ```sh
   sudo mkdir -p /etc/systemd/journald.conf.d
   printf '[Journal]\nStorage=volatile\nRuntimeMaxUse=32M\n' | sudo tee /etc/systemd/journald.conf.d/volatile.conf
   sudo systemctl restart systemd-journald
   ```
   Verify: `journalctl --header | grep 'File path'` shows a path under `/run/log/journal`, not `/var/log/journal`.

2. **Smaller container log files.** Container stdout is written by the kubelet to `/var/log/pods` on disk. The log-level changes above already cut most of it; capping the file size limits what's left. Add this to `/etc/rancher/k3s/config.yaml` (create it if missing), then `sudo systemctl restart k3s` on the server or `sudo systemctl restart k3s-agent` on an agent:
   ```yaml
   kubelet-arg:
     - "container-log-max-size=1Mi"
     - "container-log-max-files=2"
   ```

Raspberry Pi OS already mounts the root filesystem `noatime`, so file reads don't cause writes; check with `findmnt -no OPTIONS /`.

## Usage

```sh
just up          # apply Secrets, ConfigMaps, and all manifests
just ps           # check pod status
just where        # show each Service's EXTERNAL-IP and ports
just logs         # tail all logs
just logs-for grafana
just reload       # re-sync Secrets/ConfigMaps from disk and restart everything (after editing .env, mosquitto/passwd, a *.conf file, or a dashboard)
just restart
just update       # re-pull images and restart
just down         # stop workloads, keep Secrets/ConfigMaps/PVC data
just clean        # stop everything AND wipe volumes/data (deletes the whole namespace)
just bucket test 7d   # create an InfluxDB bucket (name, retention; 0 = forever) — here the MQTT test-topic bucket, once after the first `just up`
just test-pub test/hello "hi"   # publish a test MQTT message
```

### Accessing Grafana, InfluxDB, and Mosquitto

Once `just ps` shows everything `Running`, find where to actually reach them:

```sh
just where
```

Each of `grafana`, `influxdb`, and `mosquitto` is a `type: LoadBalancer` Service — k3s's bundled ServiceLB fills in an `EXTERNAL-IP` (any cluster node's real IP works, not just the one actually running the pod). Grafana's at `http://<EXTERNAL-IP>:3000` (log in with `GRAFANA_ADMIN_USER`/`GRAFANA_ADMIN_PASSWORD` from `.env`; dashboards are pre-loaded under the "Docker Stack" folder), InfluxDB's UI/API at `http://<EXTERNAL-IP>:8086`, and Mosquitto takes MQTT connections on `<EXTERNAL-IP>:1883`. If `EXTERNAL-IP` stays `<pending>` or the ports don't respond, see [Troubleshooting](#troubleshooting).

### MQTT test topics

Anything published under `test/` (e.g. `test/esp32/temp`, `test/hello`) is recorded by Telegraf and shown on the **MQTT Test Messages** dashboard. Use these for experimenting with a new device so that nothing lands on the real topics you're recording. The setup:

- Payloads are stored exactly as received, as a string (`value` field of the `mqtt_test` measurement, tagged with `topic`), so JSON, numbers and plain text all work without any parsing config. Binary payloads will come out mangled.
- They go to a separate InfluxDB bucket, `test`, with 7-day retention, not the main metrics bucket. Old test data ages out on its own and never mixes with real data. To wipe it early: `kubectl exec -n docker-stack deploy/influxdb -- influx bucket delete --name test --org "$INFLUXDB_INIT_ORG" --token "$INFLUXDB_INIT_ADMIN_TOKEN"`, then `just bucket test 7d` again.
- Test messages are flushed to InfluxDB every 5s (vs. 60s for everything else), so the dashboard, which refreshes every 5s, shows them within a few seconds.
- Devices connect with the same `MOSQUITTO_USERNAME`/`MOSQUITTO_PASSWORD` as everything else. The `test/` prefix is a convention, not enforced.

**One-time setup:** the `test` bucket has to exist before Telegraf can write to it. On a running stack, run `just bucket test 7d` once (safe to re-run). Until it exists, Telegraf logs write errors for the test output, but the main metrics output keeps working. Then send a message to check the whole path end to end:

```sh
just test-pub test/hello "hi"
```

It should show up on **MQTT Test Messages** within a few seconds. From another machine: `mosquitto_pub -h <EXTERNAL-IP> -u <user> -P <pass> -t test/hello -m hi`.

## Adding a new device

This is the payoff of the k3s migration: joining a new physical device to the cluster gets it monitored automatically — no manifest edits, no `telegraf.conf` changes. node-exporter and `telegraf-kubelet` are both DaemonSets, so Kubernetes schedules a copy onto the new node the moment it joins; the central Telegraf's node-exporter scraping is discovery-based, not a static URL list.

The steps below assume the device is **freshly flashed and otherwise untouched** — a base OS image (e.g. Raspberry Pi OS Lite, Ubuntu Server) booted for the first time, reachable over SSH/the network, nothing else installed. None of this repo's [Requirements](#requirements) (`kubectl`, `just`, Docker, `ufw`) need to be pre-installed on it — a k3s *agent* only needs the OS and the one install script below. `kubectl`/`just` stay on whichever machine you administer the cluster from (typically still the server); the new device never needs them.

They also assume a Debian/Ubuntu-family OS (Raspberry Pi OS, Ubuntu Server) — **if the device runs Alpine Linux or postmarketOS, several of these steps need substituting; see [Alpine and postmarketOS devices](#alpine-and-postmarketos-devices) below before starting.**

1. **Give it a unique hostname**, if it hasn't got one already. k3s registers a node under its hostname by default, so two devices flashed from the same SD card image (a common way to end up with several boards all named e.g. `raspberrypi`) will collide:
   ```sh
   sudo hostnamectl set-hostname <unique-name>
   ```
   Verify: `hostname` should print `<unique-name>`. (Alpine/postmarketOS: no `hostnamectl` — see the dedicated section below.)

2. **(Raspberry Pi OS only) Enable cgroup memory accounting.** k3s needs `cgroup_memory=1 cgroup_enable=memory` on the kernel command line, which Raspberry Pi OS doesn't turn on by default (most other distros, e.g. Ubuntu Server, already ship with this on). Skip this step entirely on non-Pi devices.
   ```sh
   sudo sed -i 's/$/ cgroup_memory=1 cgroup_enable=memory/' /boot/firmware/cmdline.txt   # or /boot/cmdline.txt on older Raspberry Pi OS releases
   sudo reboot
   ```
   After reboot, confirm it took — the output should include `memory`:
   ```sh
   cat /sys/fs/cgroup/cgroup.controllers
   ```

3. **Install and configure the firewall before k3s ever runs**, so nothing is briefly open to the whole LAN. All the same rules as [Required host-level setup](#required-host-level-setup-firewall) — repeated in full here since this is a bare device with no firewall configured yet, and `ufw enable` defaults to deny-incoming, so skipping any of these silently breaks something rather than erroring:
   ```sh
   sudo apt update && sudo apt install -y ufw
   sudo ufw allow from <your-lan-or-node-subnet> to any port 22 proto tcp   # SSH — miss this and you're locked out
   sudo ufw allow from <your-lan-or-node-subnet> to any port 6443 proto tcp
   sudo ufw allow from <your-lan-or-node-subnet> to any port 8472 proto udp
   sudo ufw allow from <your-lan-or-node-subnet> to any port 10250 proto tcp
   sudo ufw allow from <your-lan-or-node-subnet> to any port 3000 proto tcp
   sudo ufw allow from <your-lan-or-node-subnet> to any port 8086 proto tcp
   sudo ufw allow from <your-lan-or-node-subnet> to any port 1883 proto tcp
   sudo ufw allow from 10.42.0.0/16   # k3s pods — must stay above the 9100 deny
   sudo ufw allow from 10.43.0.0/16   # k3s services
   sudo ufw allow from 127.0.0.1 to any port 9100
   sudo ufw allow from <your-lan-or-node-subnet> to any port 9100
   sudo ufw deny 9100
   sudo ufw enable
   ```
   Verify: `sudo ufw status verbose` — `Status: active` and every rule above listed. (Alpine/postmarketOS: no `ufw` — see the dedicated section below for an `iptables` equivalent.)

   If this device also runs `tailscaled` and you want to reach Grafana/InfluxDB from a device that's only on your tailnet, add the `tailscale0`-scoped rules from the [Tailscale special case](#required-host-level-setup-firewall) above as well.

4. **Get the join token**, on the existing k3s server:
   ```sh
   just join-token
   ```
   (or manually: `sudo cat /var/lib/rancher/k3s/server/node-token`)

5. **On the new device**, install k3s as an *agent* pointed at the server (replace `<server-ip>` and `<token>`):
   ```sh
   curl -sfL https://get.k3s.io | K3S_URL=https://<server-ip>:6443 K3S_TOKEN=<token> sh -
   ```
   Verify the agent process itself is up on *this* device before checking the join from the server: `sudo systemctl status k3s-agent --no-pager` should show `active (running)` (Alpine/postmarketOS: `rc-service k3s-agent status`). If it's not, check `sudo journalctl -u k3s-agent -n 50` before moving on — that's a faster feedback loop than waiting to see if it shows up on the server.

6. **Verify it joined**, back on the server:
   ```sh
   kubectl get nodes
   ```
   The new node should appear `Ready` within a minute or two, and `just ps` should show new `node-exporter` and `telegraf-kubelet` pods scheduled on it.

7. Host and pod/container metrics from the new device now show up in the Cluster Overview, Node Overview and Pod / Container Overview dashboards without any further steps — it appears in each dashboard's node picker within a minute or so, and Stack Health's "Nodes" counts go up by one. If this device is meant to host the stack's storage going forward (rather than just extending monitoring coverage), see the next section.

### Alpine and postmarketOS devices

postmarketOS is Alpine Linux underneath, so both are covered here. Alpine differs from the Debian/Ubuntu/Raspberry Pi OS assumptions in the numbered steps above in ways that need substituting, not just adapting:

- **Hostname** (step 1): no `hostnamectl` (that's a systemd tool; Alpine uses OpenRC). Instead:
  ```sh
  echo "<unique-name>" > /etc/hostname
  hostname -F /etc/hostname
  ```
  or, if the `alpine-conf` package is installed, `setup-hostname <unique-name>`.

- **Base packages**: Alpine's minimal images ship without several things k3s needs. Before running the install script:
  ```sh
  apk add curl iptables ip6tables
  ```

- **Kernel modules and cgroups**: the same underlying issue as the Raspberry Pi OS cgroup note in step 2 — Alpine doesn't enable everything Kubernetes needs out of the box. It needs the `overlay` and `br_netfilter` kernel modules loaded, and cgroups mounted at boot:
  ```sh
  printf "overlay\nbr_netfilter\n" >> /etc/modules
  modprobe overlay
  modprobe br_netfilter
  rc-update add cgroups boot
  ```
  Verify: `lsmod | grep -E 'overlay|br_netfilter'` should list both.

  **This is the step most likely to need device-specific troubleshooting on postmarketOS.** Unlike mainline Alpine on a generic x86/ARM board, postmarketOS runs a per-device, often vendor-derived phone kernel — these aren't guaranteed to be built with full cgroup v1/v2 or netfilter support the way a mainline distro kernel is, and that varies device to device in ways this README can't predict. If `modprobe` fails, or the k3s service crash-loops after install, treat it as "check this specific device's kernel config" rather than a k3s configuration problem — cross-reference against [k3s's own Alpine Linux requirements](https://docs.k3s.io/advanced#alpine-linux-setup).

- **Service management**: k3s's install script auto-detects OpenRC and sets up an OpenRC service instead of a systemd unit. Use `rc-service k3s-agent status` / `rc-service k3s-agent restart`, and `rc-update add k3s-agent default` to survive reboots — not `systemctl`.

- **Firewall** (step 3): Alpine doesn't package `ufw`. The `iptables` equivalent of the full port table in [Required host-level setup](#required-host-level-setup-firewall):
  ```sh
  iptables -A INPUT -s <your-lan-or-node-subnet> -p tcp --dport 6443 -j ACCEPT
  iptables -A INPUT -s <your-lan-or-node-subnet> -p udp --dport 8472 -j ACCEPT
  iptables -A INPUT -s <your-lan-or-node-subnet> -p tcp --dport 10250 -j ACCEPT
  iptables -A INPUT -s <your-lan-or-node-subnet> -p tcp --dport 3000 -j ACCEPT
  iptables -A INPUT -s <your-lan-or-node-subnet> -p tcp --dport 8086 -j ACCEPT
  iptables -A INPUT -s <your-lan-or-node-subnet> -p tcp --dport 1883 -j ACCEPT
  iptables -A INPUT -s 10.42.0.0/16 -j ACCEPT
  iptables -A INPUT -s 10.43.0.0/16 -j ACCEPT
  iptables -A INPUT -s 127.0.0.1 -p tcp --dport 9100 -j ACCEPT
  iptables -A INPUT -s <your-lan-or-node-subnet> -p tcp --dport 9100 -j ACCEPT
  iptables -A INPUT -p tcp --dport 9100 -j DROP
  ```
  Verify: `iptables -L INPUT -n` should list every rule above, in the same order. These rules don't persist across reboot by default on Alpine — either `apk add iptables-openrc && rc-update add iptables && /etc/init.d/iptables save`, or manage them with Alpine's own declarative firewall tool, `awall`, if you prefer that over raw rules.

  **Tailscale special case:** the `iptables` equivalent of the `ufw` rules in the [Tailscale special case](#required-host-level-setup-firewall) above — scope by interface instead of widening `<your-lan-or-node-subnet>` to cover Tailscale's CGNAT range:
  ```sh
  iptables -A INPUT -i tailscale0 -p tcp --dport 3000 -j ACCEPT
  iptables -A INPUT -i tailscale0 -p tcp --dport 8086 -j ACCEPT
  ```
  Insert these before the final catch-all `DROP`/`REJECT` rule, if this ruleset has one, and re-save with whichever method you chose above.

- **`sudo` may not exist.** Some Alpine/postmarketOS images use `doas` instead, or expect you to already be root — drop `sudo` from the commands above (or `apk add sudo`) depending on what the device actually has.

- **CPU architecture**: confirm with `uname -m` before joining. Most current postmarketOS-supported phones are `aarch64`, but some older/lower-end supported devices are `armv7`. `prom/node-exporter` and `telegraf` (the two images that will actually run on this node, via the DaemonSets) both publish multi-arch images, but it's worth a quick `docker manifest inspect prom/node-exporter:latest` / `docker manifest inspect telegraf:latest` from another machine to confirm your specific architecture is covered — not every official image publishes every architecture (as an illustrative precedent, `influxdb:2` — a different service in this stack, not one that runs on an agent node — only ever published `linux/amd64` and `linux/arm64/v8`, never `arm/v7`), so don't assume 32-bit support without checking.

### Moving storage to a dedicated node

Once a worker node with more storage has joined the cluster and you want Grafana/InfluxDB/Mosquitto to live there instead of the original node, their data needs to move too — `local-path` volumes don't follow a pod across nodes on their own. **The destination directory's name can't be known or pre-staged in advance** — `local-path` auto-generates it fresh only once a new PVC actually binds — so this needs a "create the empty target first, discover its real path, *then* copy data in" order, not a straight rsync-and-swap onto a guessed path.

1. **Stop the stateful deployments and wait for full termination**, so nothing on the old node is still writing:
   ```sh
   kubectl scale deployment grafana influxdb mosquitto -n docker-stack --replicas=0
   kubectl wait --for=delete pod -n docker-stack -l app=grafana --timeout=60s
   kubectl wait --for=delete pod -n docker-stack -l app=influxdb --timeout=60s
   kubectl wait --for=delete pod -n docker-stack -l app=mosquitto --timeout=60s
   ```

2. **Find the old PVs' on-disk paths, and copy that data off the old node to a staging directory on the new node** — anywhere is fine, it's just a temporary holding spot, not the final location. Run this *on the new node*, pulling from the old one (a single remote source keeps this working regardless of `rsync` version — syncing directly between two remote hosts in one command needs a newer `rsync` than every device here is guaranteed to have):
   ```sh
   kubectl get pv -o jsonpath='{range .items[*]}{.spec.claimRef.name}{"\t"}{.spec.hostPath.path}{"\n"}{end}' | grep -E 'grafana-data|influxdb-data|mosquitto-data'
   # on the new node:
   rsync -a <old-node>:<old-grafana-path>/ /tmp/migrate-grafana/
   ls -la /tmp/migrate-grafana   # verify: should be non-empty, not just an empty dir
   # repeat for influxdb-data and mosquitto-data
   ```

3. **Move the label**, so `local-path` schedules storage-backed pods onto the new node instead:
   ```sh
   kubectl label node <old-node> role-
   kubectl label node <new-node> role=storage
   ```
   Verify: `kubectl get nodes -l role=storage` should list only `<new-node>`.

4. **Delete the old PVCs and let fresh ones bind on the new node.** ⚠️ Deleting a PVC on the `local-path` storage class deletes its underlying directory too — default `reclaimPolicy: Delete`, the same mechanism `just clean` uses on purpose to wipe data. Only do this once step 2's copy is confirmed safely sitting on the new node:
   ```sh
   kubectl delete pvc grafana-data influxdb-data mosquitto-data -n docker-stack
   just up
   ```
   `just up` recreates the PVCs; with `role=storage` now on the new node, `local-path` (via `WaitForFirstConsumer` binding) creates fresh, empty PVs there once the pods get scheduled.

5. **Stop the fresh pods and wait for termination again**, same as step 1 — the new PVs now exist, but empty:
   ```sh
   kubectl scale deployment grafana influxdb mosquitto -n docker-stack --replicas=0
   kubectl wait --for=delete pod -n docker-stack -l app=grafana --timeout=60s
   kubectl wait --for=delete pod -n docker-stack -l app=influxdb --timeout=60s
   kubectl wait --for=delete pod -n docker-stack -l app=mosquitto --timeout=60s
   ```

6. **Find the new PVs' on-disk paths — freshly auto-generated, different from the old ones — and copy the staged data in**:
   ```sh
   kubectl get pv -o jsonpath='{range .items[*]}{.spec.claimRef.name}{"\t"}{.spec.hostPath.path}{"\n"}{end}' | grep -E 'grafana-data|influxdb-data|mosquitto-data'
   # on the new node:
   sudo rm -rf <new-grafana-path>/*
   sudo cp -a /tmp/migrate-grafana/. <new-grafana-path>/
   ls -la <new-grafana-path>   # verify: should now hold the staged data, not be empty
   # repeat for influxdb-data and mosquitto-data
   ```

7. **Scale back up, and wait for them to actually become ready**:
   ```sh
   kubectl scale deployment grafana influxdb mosquitto -n docker-stack --replicas=1
   kubectl rollout status deployment/grafana -n docker-stack --timeout=120s
   kubectl rollout status deployment/influxdb -n docker-stack --timeout=120s
   kubectl rollout status deployment/mosquitto -n docker-stack --timeout=120s
   ```
   Then verify the move actually worked: `just ps` shows all three `Running` and, per `kubectl get pods -n docker-stack -o wide`, scheduled on `<new-node>`; Grafana/InfluxDB/Mosquitto still show the pre-move data (dashboards populated, old history present) rather than looking freshly initialized.

This is manual because the stack intentionally avoids a distributed storage layer (e.g. Longhorn) to stay simple for a small home cluster — worth reconsidering if stateful services need to move between nodes often.

## Troubleshooting

Start here regardless of the symptom:

```sh
just ps                                  # pod status/restart counts across the stack
just logs-for <app>                      # logs for one app: grafana, influxdb, mosquitto, telegraf, telegraf-kubelet, node-exporter
kubectl describe pod <pod> -n docker-stack   # the Events section at the bottom is usually the fastest way to see *why*
kubectl get events -n docker-stack --sort-by=.lastTimestamp
```

**`kubectl` fails with `open /etc/rancher/k3s/k3s.yaml: permission denied`, even after copying it to `~/.kube/config`.** `KUBECONFIG` wasn't actually exported (or not in *this* shell — it doesn't retroactively apply to already-open terminals/SSH sessions). Run `export KUBECONFIG=~/.kube/config` in the current shell, and confirm `echo 'export KUBECONFIG=~/.kube/config' >> ~/.bashrc` from [Installing k3s](#installing-k3s) actually landed in your shell's profile so future sessions don't hit this too.

**Pods stuck `Pending`.** Almost always the `role=storage` label missing from every node — Grafana/InfluxDB/Mosquitto's `nodeSelector` can't be satisfied. `kubectl describe pod` Events will say `0/N nodes are available: ... didn't match Pod's node affinity/selector`. Fix: `kubectl get nodes --show-labels`, then `kubectl label node <name> role=storage`. Separately, a PVC sitting `Pending` in `kubectl get pvc -n docker-stack` on its own (with no pod referencing it yet) is normal for the `local-path` storage class — it uses `WaitForFirstConsumer` binding, so it only binds once a pod needs it.

**`ImagePullBackOff` / `ErrImagePull`.** Either no internet access on this node, or — especially on ARM/Alpine/postmarketOS devices — the image doesn't publish a build for this architecture. `kubectl describe pod` Events has the exact error; cross-check `uname -m` on the node against `docker manifest inspect <image>` from another machine (see the CPU architecture note in [Alpine and postmarketOS devices](#alpine-and-postmarketos-devices)).

**`CrashLoopBackOff`.** `just logs-for <app>` first, then narrow by service:
- `telegraf` / `telegraf-kubelet`: confirm `stack-secrets` actually has the expected keys — `kubectl get secret stack-secrets -n docker-stack -o yaml`. A missing/renamed key in `.env` shows up as a silently empty env var, not a clear error.
- `telegraf-kubelet` specifically: a permission/RBAC error names the missing verb directly in the log line — recheck `kubectl auth can-i get nodes/stats --as=system:serviceaccount:docker-stack:telegraf-kubelet-sa` returns `yes`, and that `k8s/01-rbac.yaml` was actually applied (`kubectl get clusterrolebinding telegraf-kubelet-stats-reader`). A TLS/certificate error is more likely a kubelet-specific quirk on that particular node — `telegraf-kubelet.conf` already sets `insecure_skip_verify = true`, so a TLS failure despite that setting means the connection isn't reaching the kubelet's HTTPS port at all (check `10250` is actually open per [Required host-level setup](#required-host-level-setup-firewall)) rather than a cert-trust problem.
- `mosquitto`: "unable to open password file" almost always means the Secret-mounted `passwd` file's permissions didn't come out right — `kubectl exec` in and `ls -l /mosquitto/config/passwd`; it needs to be group `1883` (from the pod's `fsGroup`) and not world-readable.

**SSH to a node times out after enabling `ufw`.** The `22` rule from [Required host-level setup](#required-host-level-setup-firewall) is missing (or scoped to a subnet/interface you're not connecting from — e.g. you SSH over Tailscale but only allowed the LAN). A timeout rather than "connection refused" is the tell: `ufw` silently drops the packets. The session you ran `ufw enable` from survives, so this usually surfaces on the *next* login. If that session is still open, add the rule there; otherwise get on the node with a keyboard and monitor and run `sudo ufw allow from <your-lan-or-node-subnet> to any port 22 proto tcp`. With only the SD card, set `ENABLED=no` in `/etc/ufw/ufw.conf` on its root partition, boot, SSH in, and add the rule properly before re-enabling. Confirm with `sudo ufw status verbose`.

**`k3s.service` (or `k3s-agent.service`) never actually starts — `systemctl status` sits in `activating (auto-restart)` indefinitely, or the install script itself reports `Job for k3s.service failed`.** On Raspberry Pi OS, this is almost always the cgroup issue — `journalctl -xeu k3s` (or `k3s-agent`) will show `Error: failed to find memory cgroup (v2)`. Fix per the cgroup step in [Installing k3s](#installing-k3s) (server) or [Adding a new device](#adding-a-new-device) (agent) and reboot — this one doesn't resolve itself by restarting the service, the kernel command line has to actually change and take effect.

**A node shows `NotReady` after joining.** Almost always the firewall — see [Required host-level setup](#required-host-level-setup-firewall); `6443`/`8472`/`10250` need to be open *before* k3s can function, not just `9100`. On Raspberry Pi OS/Alpine, also check cgroups are actually enabled (the relevant step in [Adding a new device](#adding-a-new-device) / [Alpine and postmarketOS devices](#alpine-and-postmarketos-devices)). Check the service directly on that node: `sudo journalctl -u k3s-agent -f` (systemd) or `rc-service k3s-agent status` (OpenRC/Alpine).

**Grafana shows a "datasource provisioning error" and crash-loops.** This happens if `grafana-data` already contains a datasource row with a different `uid` than the one pinned in `grafana/provisioning/datasources/influxdb.yml` — Grafana refuses to start rather than silently duplicating it. Fix by either removing the conflicting datasource from Grafana's own sqlite DB, or — if it's a fresh volume you don't need — wiping the `grafana-data` PVC and letting it reprovision cleanly.

**A dashboard panel shows "No data."** If it's a panel you just added, check its measurement is in the relevant `namepass` list in `telegraf/telegraf.conf` or `telegraf/telegraf-kubelet.conf`: Telegraf only writes metrics named there, to save SD card writes. Also expect new data up to a minute late, since Telegraf only writes once a minute. Check the underlying measurement actually exists before assuming the panel's query is wrong — `just logs-for telegraf` (or `telegraf-kubelet` for Pod / Container Overview panels) for write errors, and the Stack Health dashboard's own "Write Errors" panel. The field names in `pod-containers.json` (`kubernetes_pod_container`, `kubernetes_pod_network`, etc. — Telegraf's `inputs.kubernetes` plugin) were written against documented schema, not confirmed against a live cluster — a "No data" panel there specifically is the most likely place to find a wrong field name; cross-check against the real schema in Grafana's Explore view and fix the query in the dashboard JSON directly. If it's specifically Node Overview that's empty for a *newly-joined* device while other nodes show data fine, compare Stack Health's two "Nodes" counts: if "Nodes: kubelet" includes it but "Nodes: node-exporter" doesn't, that node's `telegraf-kubelet` pod can't scrape node-exporter on `<node-ip>:9100` — check `kubectl get pods -n docker-stack -o wide` shows a `node-exporter` pod Running on that node, then `kubectl logs -n docker-stack <telegraf-kubelet-pod-on-that-node>` for scrape errors (usually the 9100 firewall rule: it must allow `10.42.0.0/16`). Node Overview and Cluster Overview only show data written after the node_name tagging was deployed; older host data has no `node_name` tag, so it won't appear.

**A `LoadBalancer` Service stays stuck on `<pending>` EXTERNAL-IP.** Check k3s's bundled ServiceLB (Klipper) is actually running: `kubectl get pods -n kube-system | grep svclb` should show one `svclb-*` pod per Service per node. Can happen if `--disable servicelb` was ever passed to the k3s install, or if the port's already bound by something else on the node.

**`EXTERNAL-IP` shows an address but the browser/MQTT client just times out.** Almost always the firewall — this is the single most common "I followed the whole guide and it still doesn't work" case. Confirm `3000`/`8086`/`1883` are actually allowed on whichever node's IP you're connecting to: `sudo ufw status numbered`, cross-check against the table in [Required host-level setup](#required-host-level-setup-firewall). It's easy to open the cluster-networking ports and node-exporter's port while forgetting these three, since they're easy to assume "just work" once the pod is `Running`.

**After a data migration, the app comes up looking freshly initialized instead of showing the old data.** The copy landed in the wrong place, or didn't happen before the pod started. Re-verify the exact `hostPath` from `kubectl get pv -o jsonpath=...` matches where you actually copied to — this exact mistake (guessing a path instead of confirming it) is why [Moving storage to a dedicated node](#moving-storage-to-a-dedicated-node) discovers the real path *after* the PVC exists rather than before.

## Adding another service

Add a new manifest to `k8s/` (Deployment/DaemonSet + Service as needed), label its pods `stack: docker-stack` (so it shows up in `just logs`/`just down`) and `app: <name>` (so `just logs-for <name>` works), and wire up any persistent state as a PVC using the `local-path` storage class — pin it to `nodeSelector: {role: storage}` if it needs to live alongside Grafana/InfluxDB/Mosquitto. If it needs its own config file or credentials, add a `just configs`/`just secrets` entry for it the same way the existing services do.
