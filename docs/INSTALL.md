# Install: a permanent cluster with the web panel, step by step

This guide installs PhoneBorg as a service on a Linux host (a small PC, a
NUC or a VM with USB passthrough), from an empty Debian or Ubuntu system to
a cluster that starts at boot, provisions phones as they are plugged in and
is managed from the web panel, with Grafana dashboards inside the panel.
Every step ends with a check. It follows the reference deployment
([ARCHITECTURE.md](ARCHITECTURE.md#production-deployment)) and takes about
an hour, most of it downloads and builds.

**The fast way:** the [installer](#installer) runs steps 1 to 12 for you
with one command, as systemd services or in [Docker](#docker). Read on to
see what it does, or to do it by hand. For a quick try on a laptop without
services, use [QUICKSTART.md](QUICKSTART.md).

```mermaid
flowchart LR
  s1["1. Packages"] --> s2["2. Go"] --> s3["3. Folders"] --> s4["4. Build"] --> s5["5. llama.cpp<br>for phones"] --> s6["6. Model<br>and token"]
  s6 --> s7["7. Controller<br>service"] --> s8["8. Phones<br>and adb"] --> s9["9. Provisioner<br>service"] --> s10["10. Panel"] --> s11["11. Models,<br>pools, router"] --> s12["12. Grafana"]
```

What you end up with:

| Piece | Where |
|---|---|
| OpenAI-compatible endpoint | `http://<host>:18080/v1` (Ollama API on `:11434`) |
| Web panel | `http://<host>:18080/ui/` |
| Services | `phoneborg-controller`, `phoneborg-pcprov` (systemd), Prometheus, Grafana |
| Files | `/srv/phoneborg/app` (code and binaries), `/srv/phoneborg/state` (models, settings), `/srv/phoneborg/admin-token` |
| Config templates | [`deploy/host/`](../deploy/host/) in this repository |

## What you need

| | Minimum | Notes |
|---|---|---|
| Host | Debian 12/13 or Ubuntu 22.04/24.04, x86-64 or arm64, 2 CPU, 4 GB RAM | the reference host is a Debian 13 VM with 4 vCPU, 3.8 GB RAM |
| Disk | 50 GB free for `/srv/phoneborg` | models are 0.5–5 GB each; a separate volume is best |
| Phones | ARM64 Android, USB debugging, 4 GB RAM or more | see [REAL_PHONES.md](REAL_PHONES.md) for which phones and models fit |
| USB | data cables and a powered hub (2–3 A per port) | VM: pass USB through by host port, not by vendor:product id |
| Internet | for packages, Go, models from Hugging Face | |

In the commands below, `$USER` is the account that runs the services and
owns the phones' adb key; use one normal user (not root) throughout.

## 1. System packages

```sh
sudo apt update
sudo apt install -y git make curl ca-certificates openssl adb rsync
sudo usermod -aG plugdev "$USER"     # USB access to phones (log out and in afterwards)
```

The `adb` package brings the udev rules for Android devices. On Ubuntu
the package is also called `adb`; `android-sdk-platform-tools` works too.

**Check:** `adb version` prints a version; `groups` lists `plugdev` after
you log in again.

## 2. Go

PhoneBorg needs Go 1.25 or newer; Debian 13 and Ubuntu 24.04 ship older
versions, so install it from go.dev:

```sh
GO_VERSION=1.27.1
ARCH=$(dpkg --print-architecture)          # amd64 or arm64
sudo rm -rf /usr/local/go
curl -fsSL "https://go.dev/dl/go${GO_VERSION}.linux-${ARCH}.tar.gz" | sudo tar -C /usr/local -xz
echo 'export PATH=$PATH:/usr/local/go/bin' >> ~/.profile
export PATH=$PATH:/usr/local/go/bin
```

**Check:** `go version` prints `go1.27.1` (or the version you chose).

## 3. Folders

Everything lives under `/srv/phoneborg`. Mount a separate disk or volume
there first if you have one.

```sh
sudo mkdir -p /srv/phoneborg/state/models
sudo chown -R "$USER": /srv/phoneborg
```

**Check:** `touch /srv/phoneborg/x && rm /srv/phoneborg/x` works without
sudo.

## 4. Get the code and build

```sh
git clone https://github.com/dzaczek/phoneborg /srv/phoneborg/app
cd /srv/phoneborg/app
make agent pcprov controller pbctl   # bin/controller, bin/pcprov, bin/pbctl and the phone agent (make all also runs the tests)
```

**Check:** `ls bin/` shows `controller`, `pcprov`, `pbctl` and
`node-agent-android-arm64`.

## 5. llama.cpp for the phones

The phones run llama.cpp built as static arm64 binaries in three CPU
variants. Build them with Docker, on this host or on another machine.

**Option A: on this host.** Install Docker from Docker's repository (it
includes the `buildx` plugin the build needs):

```sh
sudo install -m 0755 -d /etc/apt/keyrings
. /etc/os-release                                     # sets ID (debian/ubuntu) and VERSION_CODENAME
sudo curl -fsSL "https://download.docker.com/linux/${ID}/gpg" -o /etc/apt/keyrings/docker.asc
echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/${ID} ${VERSION_CODENAME} stable" \
  | sudo tee /etc/apt/sources.list.d/docker.list
sudo apt update
sudo apt install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin
sudo usermod -aG docker "$USER"                       # log out and in afterwards
```

On an **x86-64** host the arm64 build runs under QEMU; register it once
(an arm64 host skips this):

```sh
docker run --privileged --rm tonistiigi/binfmt --install arm64
```

Then build (10–20 minutes natively, about an hour under QEMU):

```sh
cd /srv/phoneborg/app
make llama-all
```

**Option B: on another machine** (a Mac with Apple Silicon, or any arm64
Linux box with Docker and buildx), then copy the result:

```sh
make llama-all                                         # on that machine, in a clone of the repository
rsync -a bin/llama/ <user>@<host>:/srv/phoneborg/app/bin/llama/
```

**Check:** `file /srv/phoneborg/app/bin/llama/*/llama-server` reports
`ARM aarch64, statically linked` for all three directories
(`armv8.2-a+dotprod+fp16`, `armv8.2-a+fp16`, `armv8-a`).

## 6. Bootstrap model and admin token

The provisioner pushes one small model with the agent, so a new phone
serves something within minutes; later you give each phone a better model
from the panel.

```sh
curl -fL -o /srv/phoneborg/state/models/qwen2.5-0.5b-instruct-q4_k_m.gguf \
  https://huggingface.co/Qwen/Qwen2.5-0.5B-Instruct-GGUF/resolve/main/qwen2.5-0.5b-instruct-q4_k_m.gguf
(umask 077; openssl rand -hex 32 > /srv/phoneborg/admin-token)
```

The admin token signs you in to the panel and `pbctl`. Keep it secret;
`cat /srv/phoneborg/admin-token` shows it when you need it.

**Check:** the model is about 490 MB; `ls -l /srv/phoneborg/admin-token`
shows `-rw-------`.

## 7. Controller service

```sh
cd /srv/phoneborg/app
sed "s/__USER__/$USER/" deploy/host/phoneborg-controller.service \
  | sudo tee /etc/systemd/system/phoneborg-controller.service
sudo systemctl daemon-reload
sudo systemctl enable --now phoneborg-controller
```

Before or after starting it, look at the flags in
`/etc/systemd/system/phoneborg-controller.service`:

| Flag | Default in the template | Change it when |
|---|---|---|
| `-trusted-cidrs` | `127.0.0.0/8,::1/128` | other machines on your LAN should use the endpoint without an API key: add the LAN, e.g. `127.0.0.0/8,::1/128,192.168.1.0/24` |
| `-gateway-access` | `local` | `keys` requires an API key from everyone; see [OPERATIONS.md](OPERATIONS.md#access-control) |
| `-grafana-url` | `http://127.0.0.1:3000` | remove it if you skip step 12 |
| `-firmware-check` | on | remove it if the host has no internet |
| `-upstream-timeout` | `600s` | rarely; see [OPERATIONS.md](OPERATIONS.md#gateway-settings) |

After editing: `sudo systemctl daemon-reload && sudo systemctl restart phoneborg-controller`.
All flags: `bin/controller -h` and [OPERATIONS.md](OPERATIONS.md#starting-the-controller).

**Check:**

```sh
systemctl is-active phoneborg-controller      # active
curl -s http://127.0.0.1:18080/healthz        # ok
journalctl -u phoneborg-controller -n 20      # JSON log lines, no errors
```

If a firewall is on, open the controller port to your LAN, e.g. with ufw:
`sudo ufw allow from 192.168.1.0/24 to any port 18080 proto tcp`.

## 8. Phones and adb

For each phone (details and vendor quirks in [REAL_PHONES.md](REAL_PHONES.md#1-prepare-the-phone-once-per-phone)):

1. Settings → About phone → tap **Build number** 7 times.
2. Developer options → **USB debugging** on (Xiaomi, Redmi, POCO: also
   **USB debugging (Security settings)**).
3. Take it out of its case, plug it in, unlock it.
4. As `$USER` (the account in the service files, not root), run
   `adb devices`, then tap **Allow** on the phone with **Always allow from
   this computer** ticked.

**Check:** `adb devices -l` lists every phone as `device`, not
`unauthorized` or `no permissions` (that one means the udev rules or the
`plugdev` group are missing: log in again or replug).

## 9. Provisioner service

```sh
cd /srv/phoneborg/app
sed "s/__USER__/$USER/" deploy/host/phoneborg-pcprov.service \
  | sudo tee /etc/systemd/system/phoneborg-pcprov.service
sudo systemctl daemon-reload
sudo systemctl enable --now phoneborg-pcprov
```

It installs the agent, the right llama.cpp variant and the bootstrap
model on every phone that is plugged in, now and later, and repairs the
USB links when a phone drops off.

**Check** (within one or two minutes):

```sh
export PHONEBORG_ADMIN_TOKEN=$(cat /srv/phoneborg/admin-token)
/srv/phoneborg/app/bin/pbctl nodes            # BENCHMARKING, then ACTIVE with a TOK/S value
curl -s http://127.0.0.1:18080/v1/chat/completions \
  -d '{"model":"auto","messages":[{"role":"user","content":"Hello from a phone cluster!"}]}'
```

`journalctl -u phoneborg-pcprov -f` shows the provisioning as it happens.
Keep phones awake on USB: `adb -s <serial> shell svc power stayon usb`.

Tip: put `export PHONEBORG_ADMIN_TOKEN=$(cat /srv/phoneborg/admin-token)`
and `export PATH=$PATH:/srv/phoneborg/app/bin` in `~/.profile`, so `pbctl`
works in every shell.

### Adding TV boxes (optional)

Android TV boxes without a USB device port join over network adb (ADR-035).
Put them on their own VLAN first: network adb is not encrypted. On each box,
turn on network debugging. Then add the box subnet to the provisioner's
`ExecStart` in `/etc/systemd/system/phoneborg-pcprov.service`, right after
`watch`:

```text
ExecStart=/srv/phoneborg/app/bin/pcprov watch -scan 192.168.50.0/24 -model ...
```

`-scan` takes an IP, a CIDR, a range or `IP:port`, and can be repeated. Then
`sudo systemctl daemon-reload && sudo systemctl restart phoneborg-pcprov`.
The scan repeats every 2 minutes. When the box shows "Allow network
debugging", accept it with the remote. The box is then provisioned like a
phone and listed by `pbctl nodes` as kind `phone`. A box that is also on USB
appears twice; use one path per box. Details and the measured Shield TV are in
[TVBOXES.md](TVBOXES.md#network-discovery).

## 10. The web panel

Open `http://<host>:18080/ui/` from any machine that reaches the host and
sign in with the admin token. The token stays in that browser tab only.

| View | What you do there |
|---|---|
| Overview | cluster health at a glance |
| Nodes | phones, their state, temperature, speed; drain, alias, details |
| Devices | USB devices seen by the provisioner; auto-provision on/off |
| Models, Placement | add models from Hugging Face, choose defaults; which phone serves what |
| Pools | groups of phones for agents, Super Borg pools |
| Jobs | long Super Borg jobs |
| Proxy | gateway settings, the semantic router and its classes, API key enforcement |
| API keys, Usage | keys for clients; usage per key and phone |
| Chat | talk to a model, a pool or one phone |
| Dashboards, Tokens | Grafana inside the panel (after step 12), token counts per model |

**Check:** Nodes lists your phones as ACTIVE; Chat answers.

## 11. Models, pools and the router

The bootstrap model only proves the setup. Give the phones real models
(from the panel's **Models** view or with `pbctl`):

```sh
# phones with 4–6 GB RAM
pbctl models add hf://Qwen/Qwen2.5-1.5B-Instruct-GGUF/qwen2.5-1.5b-instruct-q4_k_m.gguf
# 8 GB and more: better answers and reliable tool calling
pbctl models add hf://unsloth/Qwen3-4B-Instruct-2507-GGUF/Qwen3-4B-Instruct-2507-Q4_K_M.gguf -tag general,tools
pbctl models default qwen3-4b-instruct-2507-q4_k_m
pbctl placement          # each phone: downloading → loading → serving
```

The controller sizes each model to each phone's RAM; phones that cannot
hold the default keep a smaller one. Then, as needed:

- **Aliases:** `pbctl nodes alias <id> pixel` so a phone is `node/pixel`.
- **Pools:** groups of phones for agents and Super Borg
  ([OPERATIONS.md](OPERATIONS.md#virtual-models-pools-and-aliases)).
- **Semantic router:** send each `auto` request to the right pool by its
  kind, from the panel's **Proxy** view or `pbctl gateway set router=on
  router_classifier=node/<a Qwen3 phone>` and `pbctl router class set …`
  ([OPERATIONS.md](OPERATIONS.md#semantic-router-experimental)).

**Check:** `pbctl placement` shows every phone `serving` its planned model.

## 12. Monitoring: Prometheus and Grafana (optional)

Grafana's dashboards appear inside the panel (**Dashboards**, **Tokens**,
per-node charts); the controller serves Grafana under `/grafana/`, so no
second port or login is needed.

Prometheus from the distribution, Grafana from Grafana's repository:

```sh
sudo apt install -y prometheus gpg
sudo mkdir -p /etc/apt/keyrings
curl -fsSL https://apt.grafana.com/gpg.key | gpg --dearmor | sudo tee /etc/apt/keyrings/grafana.gpg > /dev/null
echo "deb [signed-by=/etc/apt/keyrings/grafana.gpg] https://apt.grafana.com stable main" \
  | sudo tee /etc/apt/sources.list.d/grafana.list
sudo apt update && sudo apt install -y grafana
```

Configure them with the templates (replace `<controller-ip>` with the
address you open the panel at, e.g. `192.168.1.20`):

```sh
cd /srv/phoneborg/app
sudo cp deploy/host/prometheus.yml /etc/prometheus/prometheus.yml
# Count the first request of each new counter series (see OPERATIONS.md):
sudo sed -i 's|^ARGS="|ARGS="--enable-feature=created-timestamp-zero-ingestion |' /etc/default/prometheus
sudo cp deploy/host/grafana-datasource.yml /etc/grafana/provisioning/datasources/phoneborg.yml
sudo cp deploy/host/grafana-dashboards.yml /etc/grafana/provisioning/dashboards/phoneborg.yml
sudo mkdir -p /etc/systemd/system/grafana-server.service.d
sed "s/__HOST__/<controller-ip>/" deploy/host/grafana-phoneborg.conf \
  | sudo tee /etc/systemd/system/grafana-server.service.d/phoneborg.conf
sudo systemctl daemon-reload
sudo systemctl restart prometheus
sudo systemctl enable --now grafana-server
```

Change Grafana's admin password (default `admin`/`admin`) the first time
you open **Open in Grafana**, or right away:
`sudo grafana cli admin reset-admin-password '<a new password>'`.

**Check:**

```sh
curl -s http://127.0.0.1:9090/api/v1/targets | grep -o '"health":"[a-z]*"'   # "health":"up"
systemctl is-active grafana-server                                            # active
```

In the panel, **Dashboards** shows the PhoneBorg dashboard with live data.

## Configuration files

| File | What it configures | Template |
|---|---|---|
| `/etc/systemd/system/phoneborg-controller.service` | controller flags: ports, access, state, Grafana | [`deploy/host/phoneborg-controller.service`](../deploy/host/phoneborg-controller.service) |
| `/etc/systemd/system/phoneborg-pcprov.service` | provisioner: bootstrap model, agent arguments | [`deploy/host/phoneborg-pcprov.service`](../deploy/host/phoneborg-pcprov.service) |
| `/srv/phoneborg/admin-token` | the admin token (0600) | step 6 |
| `/srv/phoneborg/compose.env` | Docker install only: your user and groups, the panel address, trusted networks, Grafana on or off | written once by the [installer](#docker) |
| `/srv/phoneborg/state/` | everything changed at runtime: `routing.json` (aliases, pools, semantic router), `models.json`, `placement.json`, `external.json`, `devices.json`, `usage.json`, `models/`, `jobs/` | written by the controller |
| `/etc/prometheus/prometheus.yml` | scrape the controller every 5 s | [`deploy/host/prometheus.yml`](../deploy/host/prometheus.yml) |
| `/etc/default/prometheus` | `ARGS` with `--enable-feature=created-timestamp-zero-ingestion` | step above |
| `/etc/grafana/provisioning/datasources/phoneborg.yml` | Prometheus as Grafana's data source | [`deploy/host/grafana-datasource.yml`](../deploy/host/grafana-datasource.yml) |
| `/etc/grafana/provisioning/dashboards/phoneborg.yml` | the PhoneBorg dashboards from the repository | [`deploy/host/grafana-dashboards.yml`](../deploy/host/grafana-dashboards.yml) |
| `/etc/systemd/system/grafana-server.service.d/phoneborg.conf` | Grafana under `/grafana/`, embedding, read-only anonymous view | [`deploy/host/grafana-phoneborg.conf`](../deploy/host/grafana-phoneborg.conf) |

Settings made in the panel or with `pbctl` (models, pools, aliases, the
router, keys) are stored in `/srv/phoneborg/state` and survive restarts.
The gateway settings on the **Proxy** form (policy, spill, timeouts,
thermal limit) are not: after a restart the controller uses its flags
again, so set lasting values with `-upstream-timeout`,
`-first-token-timeout` and `-thermal-limit-c` in the service file.

## Updating

```sh
cd /srv/phoneborg/app
git pull
make controller pbctl pcprov agent
sudo systemctl restart phoneborg-controller phoneborg-pcprov
```

Or run the [installer](#installer) again, which does the same. Phones
re-register within seconds; some reload for a minute or two, then serve
their models again. Rebuild
llama.cpp (`make llama-all`) only when `LLAMA_TAG` in the Makefile
changes. Do not restart while a phone is downloading a model
(`pbctl placement`).

## Backup

Back up `/srv/phoneborg/state` without `models/` (models can be
downloaded again) and `/srv/phoneborg/admin-token`:

```sh
tar -C /srv/phoneborg --exclude=state/models -czf phoneborg-backup.tgz state admin-token
```

## Uninstall

```sh
sudo systemctl disable --now phoneborg-pcprov phoneborg-controller
sudo rm /etc/systemd/system/phoneborg-{controller,pcprov}.service
sudo systemctl daemon-reload
# on each phone: remove the agent and its files
adb -s <serial> shell rm -rf /data/local/tmp/phoneborg
sudo rm -rf /srv/phoneborg            # everything, models included
```

## If something is off

| Symptom | Look at | Usual fix |
|---|---|---|
| `adb devices` shows `no permissions` | udev rules, `plugdev` group | log out and in, replug; check `ls -l /dev/bus/usb/*/*` |
| `no permissions` right after a reboot | the adb server started before the udev rules | `adb kill-server`, replug the phone (or unplug the hub once) |
| `make llama-all`: `exec format error` | x86-64 host | register QEMU: `docker run --privileged --rm tonistiigi/binfmt --install arm64` |
| `adb devices` shows `unauthorized` | the phone's screen | unlock, tap Allow as `$USER`; revoke and re-allow USB debugging if no prompt |
| `pbctl nodes` is empty | `journalctl -u phoneborg-pcprov -f` | phone not `device` in adb; pcprov service not running |
| pcprov: `serving file missing (make llama)` | `ls bin/llama/*/` | step 5 not done, or built for x86-64 (check with `file`) |
| node stays `BENCHMARKING` or turns `SUSPECT` | `pbctl nodes`, the phone's `runtime.log` | see [REAL_PHONES.md](REAL_PHONES.md#troubleshooting) |
| gateway answers 403 `remote_requires_api_key` | the client's address | add its network to `-trusted-cidrs` or give it an API key |
| panel Dashboards: 401 or empty | `-grafana-url`, step 12, `GF_SERVER_ROOT_URL` | the controller flag and Grafana's root URL must match the address in the browser |
| anything else | `journalctl -u phoneborg-controller` | [OPERATIONS.md](OPERATIONS.md#troubleshooting) |

## Installer

[`deploy/install.sh`](../deploy/install.sh) does steps 1 to 12 in one go
on Debian or Ubuntu, on a PC, a NUC or a VM with USB passthrough. It also
installs on [macOS](#macos); [`deploy/doctor.sh`](#doctor) checks any
system. Run it as the normal user whose adb key the phones
accept, not as root; it asks for sudo where it needs it:

```sh
curl -fsSL https://raw.githubusercontent.com/dzaczek/phoneborg/main/deploy/install.sh | bash -s -- host
```

or, in a clone: `deploy/install.sh host`. With `docker` instead of `host`
you get the same cluster in containers, see [Docker](#docker).

It takes 10–15 minutes plus the llama.cpp build: 10–20 minutes on an arm64
host, about an hour on x86-64 (under QEMU). At the end it prints the
panel's address and what to do next. Then plug in the phones (step 8).

Settings, as environment variables before `bash` or the script:

| Variable | Default | Use |
|---|---|---|
| `LAN` | none | networks that may use the endpoint without an API key, e.g. `LAN=192.168.1.0/24` (comma separated) |
| `HOST_IP` | the host's first address | the address you open the panel at (for Grafana's links) |
| `GRAFANA=0` | Grafana on | skip Prometheus and Grafana |
| `LLAMA_FROM` | build with Docker | a `bin/llama` directory built elsewhere, local or `user@host:path` (rsync), e.g. from a Mac: skips Docker and QEMU |
| `PHONEBORG_DIR` | see [macOS](#macos) | macOS: the checkout to build and run from |
| `AUTOSTART=0` | on | macOS: the agents run now but do not start at login or restart when they stop, see [macOS](#macos) |
| `BRANCH` | `main` | the branch to clone and to take `doctor.sh` from, e.g. to try a pull request's branch before it is merged |

Through `curl`, the variables go before `bash`, which is what reads them;
take the script itself from the same branch:

```sh
curl -fsSL https://raw.githubusercontent.com/dzaczek/phoneborg/<branch>/deploy/install.sh | BRANCH=<branch> bash -s -- host
```

Example for a VM on an x86-64 server, with llama.cpp built on a Mac:

```sh
# on the Mac, in a clone: make llama-all, then on the VM:
LAN=192.168.1.0/24 LLAMA_FROM=me@mac.local:phoneborg/bin/llama bash deploy/install.sh host
```

What it does, in order: packages and the `plugdev` group, `/srv/phoneborg`,
the code (cloned, or pulled if the checkout has no local changes), Go,
the build, llama.cpp, the bootstrap model and admin token, the services,
a `pbctl` command that already knows the admin token, and Prometheus with
Grafana. Then it checks that the controller answers.

**Running it again is safe, and is how you update.** It keeps what exists:
the admin token, models, the service files, Prometheus and Grafana config
and `compose.env`, so your edits stay. It pulls, rebuilds and restarts.
It does not upgrade installed packages; `apt upgrade` does that.

Afterwards:

```sh
pbctl nodes                          # no token or PATH setup needed
journalctl -u phoneborg-pcprov -f    # provisioning as phones are plugged in
```

### macOS

On a Mac (Apple Silicon or Intel) the same command installs with
[Homebrew](https://brew.sh) and runs the cluster as your user:

```sh
curl -fsSL https://raw.githubusercontent.com/dzaczek/phoneborg/main/deploy/install.sh | bash -s -- host
```

It needs Homebrew and the Xcode command line tools (`xcode-select
--install`), and stops with the command to install them if they are
missing. Then it:

- installs `go` and `android-platform-tools` with Homebrew, if missing or
  too old;
- uses the checkout the script is in (and leaves its git state alone), or
  else clones to `~/phoneborg` and pulls it on later runs; `PHONEBORG_DIR`
  picks another;
- builds llama.cpp with Docker, unless `bin/llama` is there or
  `LLAMA_FROM` is set. It uses the Docker that runs (Docker Desktop or
  colima), starts colima if it is stopped, or installs colima (with
  podman installed but not reachable by `docker`, it stops instead and
  prints how to point `docker` at podman). Homebrew's
  `docker-buildx` and `docker-compose` are not found by the `docker` CLI
  on their own: it links them into `~/.docker/cli-plugins/`, and installs
  `docker-credential-helper` if `~/.docker/config.json` asks for
  `osxkeychain`. On Intel it registers QEMU for the arm64 build;
- builds the binaries in the checkout (`make agent pcprov controller
  pbctl`, without the tests), downloads the bootstrap model to `state/models/`
  and writes the admin token to `~/.config/phoneborg/admin-token`;
- runs the controller and the provisioner as launchd agents,
  `~/Library/LaunchAgents/phoneborg.controller.plist` and
  `phoneborg.pcprov.plist`: they start at login and restart if they stop,
  like the systemd services on Linux (with `AUTOSTART=0`: they run now,
  but not after the next login, and are not restarted). Logs are in
  `~/Library/Logs/phoneborg/`. There is no Grafana and no `docker` mode
  on macOS: Docker on a Mac cannot pass USB phones to containers.

Nothing it does on a Mac asks for a password, so it also runs over ssh
without a terminal. `brew install` runs Homebrew's own auto-update and,
now and then, `brew cleanup`; to skip both, put
`HOMEBREW_NO_AUTO_UPDATE=1 HOMEBREW_NO_INSTALL_CLEANUP=1` before `bash`.

The controller listens on all interfaces: `:18080` (panel and API) and
`:11434` (the Ollama-compatible API), so the panel is reachable from the
LAN; the API asks networks outside `LAN` for an API key. With the macOS
firewall on, macOS may ask once, on the Mac's screen, whether
`controller` may accept incoming connections (it is not signed with a
Developer ID); connections from the Mac itself work either way.

To change later whether the agents start at login, without reinstalling:

```sh
deploy/install.sh autostart off   # run now, but not at login, not restarted
deploy/install.sh autostart on    # start at login and restart if they stop
```

It sets `RunAtLoad` and `KeepAlive` in both plists and reloads the agents
(a short restart); running agents keep running. A later install keeps
the setting unless you give `AUTOSTART` again.

Running it again rebuilds and restarts the agents and keeps the token,
the model and the plist files. After editing a plist, reload it:

```sh
launchctl bootout gui/$(id -u)/phoneborg.pcprov
launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/phoneborg.pcprov.plist
```

`pbctl` needs the token: `bin/pbctl -token-file ~/.config/phoneborg/admin-token nodes`.
To stop and remove:

```sh
launchctl bootout gui/$(id -u)/phoneborg.pcprov
launchctl bootout gui/$(id -u)/phoneborg.controller
rm ~/Library/LaunchAgents/phoneborg.{controller,pcprov}.plist
```

### Other Linux distributions

On a system without `apt-get` (Fedora, Arch, openSUSE, ...), `host` and
`docker` stop and print the packages to install with that system's
package manager. Then do the steps above from step 3 by hand: the service
files in [`deploy/host/`](../deploy/host/) and
[`docker-compose.linux.yml`](../deploy/docker-compose.linux.yml) are the
same on any systemd distribution. `deploy/doctor.sh` works everywhere.

### Doctor

```sh
deploy/doctor.sh
curl -fsSL https://raw.githubusercontent.com/dzaczek/phoneborg/main/deploy/doctor.sh | bash
```

`deploy/install.sh doctor` does the same. It checks what the cluster
needs and prints one line per check, `OK`, `WARN` or `FAIL`, with the
command that fixes it. It changes nothing: it does not start or stop
Docker, colima, containers or services. It exits with 1 if a check
fails, so it also works in scripts. The installer runs it at the end,
from the checkout it installed.

It checks one of two layouts and names it on its first line:

| Layout | When | Where it looks |
|---|---|---|
| `installer` | Linux: the checkout is `/srv/phoneborg/app`. macOS: the launchd agents run this checkout | Linux: `/srv/phoneborg` (models in `state/models/`, `admin-token`), the systemd services or containers. macOS: `state/models/` in the checkout, `~/.config/phoneborg/admin-token`, the agents |
| `clone` | any other checkout, as in [QUICKSTART.md](QUICKSTART.md) | `bin/` and `models/` in the clone, `~/.config/phoneborg/admin-token`; the controller started by hand |

The checkout is `PHONEBORG_DIR` if set, else the one the script is in,
else the current directory if it is a checkout (so the `curl` line works
from inside a clone), else `/srv/phoneborg/app` on Linux, else
`~/phoneborg`. `DEV=1` also checks the emulated phones
([DEV_EMULATION.md](DEV_EMULATION.md)).

| Check | What it looks at |
|---|---|
| `system` | OS and CPU architecture |
| `go` | `go` against the version in `go.mod` |
| `adb` | `adb` installed |
| `docker`, `colima`, `buildx`, `compose` | the Docker daemon answers; colima runs (macOS); the buildx and compose plugins work. A FAIL only where they are needed: llama.cpp not built yet, the Docker install, the emulated phones |
| `docker-creds` | macOS: `~/.docker/config.json` names a credential helper that is not installed |
| `qemu` | x86-64 only, while llama.cpp is not built: arm64 emulation registered |
| `code`, `binaries`, `llama` | the checkout, `bin/`, the three arm64 variants in `bin/llama/` |
| `model`, `token` | the bootstrap model; the admin token, and that only you can read it |
| services | `installer` layout: systemd services (host install), containers (Docker install) or launchd agents (macOS, and whether they start at login); that pcprov runs with `-admin-token-file`, without which the panel's Devices view stays empty |
| `dev ...`, `binder` | with `DEV=1` or when the emulated phones' containers exist: `phone-low`, `phone-mid`, `controller`, and the binder module |
| `healthz` | the controller answers on `127.0.0.1:18080` |
| `phone` | every device `adb devices` lists: `device`, `unauthorized`, `offline` or `no permissions` |

With the Docker install it asks the adb server in the pcprov container,
never a host one, which would take the phones from the container.
Elsewhere it runs `adb devices`; if no adb server was running, it stops
the one that started again.

## Docker

`deploy/install.sh docker` runs the cluster in Docker containers instead
of systemd services, from
[`deploy/docker-compose.linux.yml`](../deploy/docker-compose.linux.yml):
the controller, the provisioner with adb, Prometheus and Grafana. It uses
the same layout as the systemd install (code, models, settings and token
under `/srv/phoneborg`), so you can switch between the two. It installs
Docker from Docker's repository if it is missing.

- **Host networking.** The provisioner's adb server opens the forwards to
  the phones on the host's `127.0.0.1`, where the controller reaches them.
  This needs Linux; Docker Desktop on macOS cannot pass USB phones.
- **USB.** The provisioner container is privileged and sees
  `/dev/bus/usb`, so phones plugged in later work too. adb runs as your
  user, with the `plugdev` group and your key from `~/.android`, so phones
  that already allowed this host keep working.
- **One adb server.** The host must not run its own (`adb kill-server`;
  the installer does that). List phones with
  `sudo docker compose --env-file /srv/phoneborg/compose.env -f /srv/phoneborg/app/deploy/docker-compose.linux.yml exec pcprov adb devices -l`.
- **Settings** are in `/srv/phoneborg/compose.env` (written once from
  `LAN`, `HOST_IP` and `GRAFANA`). After editing, run the installer again.
- **pbctl** runs inside the controller container; the installer puts a
  `pbctl` command on the host that does that for you.
- **Grafana** needs about two minutes on its first start before the
  panel's Dashboards view works.
- **Not in Docker:** Big Brain pools ([ADR-034](DECISIONS.md#adr-034-big-brain-pools)), which need
  `llama-server` built for the host (`make llama-head`). Use the systemd
  install for them.

Only one of the two installs may run at a time. To switch from Docker to
systemd:

```sh
sudo docker compose --env-file /srv/phoneborg/compose.env -f /srv/phoneborg/app/deploy/docker-compose.linux.yml --profile monitoring down
deploy/install.sh host
```

and from systemd to Docker:

```sh
sudo systemctl disable --now phoneborg-pcprov phoneborg-controller prometheus grafana-server
deploy/install.sh docker
```
