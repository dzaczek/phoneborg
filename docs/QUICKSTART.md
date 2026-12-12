# Quick start: a test cluster with one or two phones

This is the shortest path from a phone in a drawer to a working
OpenAI-compatible endpoint, a web panel and, with a second phone, a pool
and a Super Borg job. It takes about 30–45 minutes, most of it builds and
downloads. Details for every step are in [REAL_PHONES.md](REAL_PHONES.md)
and [OPERATIONS.md](OPERATIONS.md).

You install nothing on the phone by hand. You only turn on USB debugging;
`pcprov` then pushes the phone agent, llama.cpp and a model over USB.

On Debian or Ubuntu, the installer does all of this in one command and
sets the cluster up as services that start at boot:
[INSTALL.md](INSTALL.md#installer).

```mermaid
flowchart LR
  a["1. Build"] --> b["2. Prepare<br>the phone"] --> c["3. Start the<br>controller"] --> d["4. Plug in,<br>provision"] --> e["5. First<br>request"] --> f["6. A better<br>model"] --> g["7. Second phone:<br>pools, Super Borg"]
```

## What you need

| | Minimum | Notes |
|---|---|---|
| Host | Linux or macOS with Go 1.25+, `adb` (Android platform-tools), Docker | Docker only builds llama.cpp for the phones |
| Phone | ARM64 Android with USB debugging, 4 GB RAM or more | 6–8 GB fits 1.5–4B models; a cracked screen is fine |
| Cable | a USB data cable (not charge-only) | two phones: a powered hub, 2–3 A per port |

## 0. Tools on the host

**Debian or Ubuntu:**

```sh
sudo apt update
sudo apt install -y git make curl ca-certificates openssl adb docker.io docker-buildx
sudo usermod -aG plugdev,docker "$USER"       # USB access to phones, Docker without sudo
```

Log out and in once, so the new groups apply. Go 1.25 or newer: Debian 13
and Ubuntu 24.04 ship older versions, so take it from go.dev:

```sh
curl -fsSL "https://go.dev/dl/go1.27.1.linux-$(dpkg --print-architecture).tar.gz" | sudo tar -C /usr/local -xz
echo 'export PATH=$PATH:/usr/local/go/bin' >> ~/.profile && export PATH=$PATH:/usr/local/go/bin
```

On an **x86-64** PC the llama.cpp build for the phones (arm64) runs under
QEMU. Register it once, or `make llama-all` fails with `exec format error`:

```sh
docker run --privileged --rm tonistiigi/binfmt --install arm64
```

**macOS:** `brew install go android-platform-tools` and Docker Desktop;
nothing else. With colima instead of Docker Desktop, the Docker CLI also
needs the buildx and compose plugins:

```sh
brew install colima docker docker-buildx docker-compose
# tell the Docker CLI where Homebrew put the plugins, in ~/.docker/config.json:
#   "cliPluginsExtraDirs": ["/opt/homebrew/lib/docker/cli-plugins"]
```

**Check:** `go version` shows 1.25 or newer, `adb version` and
`docker buildx version` work.

## 1. Build

```sh
git clone https://github.com/dzaczek/phoneborg && cd phoneborg
make agent pcprov controller pbctl               # bin/controller, bin/pcprov, bin/pbctl, the phone agent (seconds)
make llama-all                                   # llama.cpp for phones, 3 CPU variants (Docker, ~10–20 min; ~1 h under QEMU)
make models/qwen2.5-0.5b-instruct-q4_k_m.gguf   # small bootstrap model (~0.5 GB)
```

## 2. Prepare the phone

1. Settings → About phone → tap **Build number** 7 times.
2. Settings → System → Developer options → **USB debugging** on. On
   Xiaomi, Redmi and POCO also **USB debugging (Security settings)**.
3. Plug it in, unlock it, tap **Allow** and tick **Always allow from this
   computer**.
4. Check:

```sh
adb devices -l      # the phone must show "device", not "unauthorized"
```

Take the phone out of its case: it will run warm.

## 3. Start the controller

The admin token protects the admin API and the web panel. Keep it in a
file that only you can read.

```sh
mkdir -p ~/.config/phoneborg state
(umask 077; openssl rand -hex 32 > ~/.config/phoneborg/admin-token)

bin/controller -admin-token-file ~/.config/phoneborg/admin-token -state-dir state
```

Leave it running and use a second terminal for the next steps:

```sh
export PHONEBORG_ADMIN_TOKEN=$(cat ~/.config/phoneborg/admin-token)
```

## 4. Provision the phone

```sh
bin/pcprov watch -model models/qwen2.5-0.5b-instruct-q4_k_m.gguf -agent-args "-ctx-size 16384" \
  -admin-token-file ~/.config/phoneborg/admin-token
```

`watch` installs the agent, llama.cpp and the model on every phone that
is plugged in, and repairs the USB links if a phone drops off. Leave it
running too. In a third terminal:

```sh
bin/pbctl nodes          # BENCHMARKING, then ACTIVE with a tok/s value, within a minute or two
```

Keep the phone awake on USB (vendor ROMs may sleep with the screen off):

```sh
adb shell svc power stayon usb
```

### A TV box instead of a phone

A TV box has no USB device port, so it joins over the network. These steps
replace steps 2 and 4; steps 0, 1 and 3 are the same as for a phone:

1. On the box, open **Settings → Device Preferences → About** (the menu
   may differ) and tap **Build** 7 times to unlock Developer options.
2. Settings → Developer options → turn on **Network debugging**. Note the
   box's IP address (Settings → Network).
3. Run `watch` with `-scan`, giving the box's IP or its subnet:

```sh
bin/pcprov watch -model models/qwen2.5-0.5b-instruct-q4_k_m.gguf -agent-args "-ctx-size 16384" -scan 192.168.1.50 \
  -admin-token-file ~/.config/phoneborg/admin-token
```

4. On the TV, accept **Allow network debugging?** with the remote. Within
   about a minute `bin/pbctl nodes` shows the box as ACTIVE.

Keep boxes on their own VLAN. Network adb is unencrypted, so never let
port 5555 reach other networks. Details, scan options and measurements:
[TVBOXES.md](TVBOXES.md#network-discovery).

## 5. First request

```sh
curl http://127.0.0.1:18080/v1/chat/completions \
  -d '{"model":"auto","messages":[{"role":"user","content":"Hello from a phone cluster!"}]}'
```

Open the web panel at <http://127.0.0.1:18080/ui/> and sign in with the
admin token: **Nodes** shows the phone, **Chat** talks to it.

## 6. A better model

The bootstrap model only proves the setup. Give the phone a real one; the
controller downloads it once and the phone fetches it over USB:

Pick **one** of the two, by the phone's RAM:

```sh
# 4–6 GB RAM
bin/pbctl models add hf://Qwen/Qwen2.5-1.5B-Instruct-GGUF/qwen2.5-1.5b-instruct-q4_k_m.gguf
bin/pbctl models default qwen2.5-1.5b-instruct-q4_k_m
```

```sh
# 8 GB RAM or more: better answers and reliable tool calling
bin/pbctl models add hf://unsloth/Qwen3-4B-Instruct-2507-GGUF/Qwen3-4B-Instruct-2507-Q4_K_M.gguf -tag general,tools
bin/pbctl models default qwen3-4b-instruct-2507-q4_k_m
```

Then follow it:

```sh
bin/pbctl placement      # the plan and each phone's state: downloading → loading → serving
```

The phone keeps serving the old model until the new one is loaded. Do not
restart the controller while a phone is downloading.

## 7. A second phone

Prepare it as in step 2 and plug it in; the running `watch` provisions it.
Then name both phones, so they are easy to address:

```sh
bin/pbctl nodes                          # note the node ids
bin/pbctl nodes alias <id-1> big         # the phone with more RAM
bin/pbctl nodes alias <id-2> small
```

Now try what more than one phone gives you:

```sh
# A pool: requests spread over both phones
bin/pbctl pools set duo routing=spread
curl http://127.0.0.1:18080/v1/chat/completions \
  -d '{"model":"pool/duo","messages":[{"role":"user","content":"Name three uses for an old phone."}]}'

# One phone directly
curl http://127.0.0.1:18080/v1/chat/completions \
  -d '{"model":"node/small","messages":[{"role":"user","content":"Hi!"}]}'

# Super Borg: "big" plans and delegates, "small" works
bin/pbctl pools set borg routing=superborg nodes=big,small orchestrator=big
curl http://127.0.0.1:18080/v1/chat/completions \
  -d '{"model":"pool/borg","messages":[{"role":"user","content":"Compare tea and coffee: health, cost and taste. Delegate one part per worker."}]}'

# A background job on the Super Borg pool; follow it in the panel's Jobs view
bin/pbctl jobs new pool=borg "Write a short story in three chapters about a robot that repairs phones."
bin/pbctl jobs
```

With two phones a Super Borg pool has one worker, so it shows the idea
rather than a speed-up. The orchestrator works best with a model tagged
`tools` (Qwen3). See [CONCEPTS.md](CONCEPTS.md) for what each way of using
the cluster is good for.

Two pools that both name a phone must allow the same model for it, or the
second one is refused. Switch one off with
`bin/pbctl pools set duo enabled=off`.

## 8. Use it from your tools

| Client | Setting |
|---|---|
| any OpenAI SDK or app | base URL `http://127.0.0.1:18080/v1`, model `auto`, `pool/<name>` or `node/<alias>`, any API key |
| Ollama clients | `http://127.0.0.1:18080` (or start the controller with `-ollama-listen :11434`) |
| opencode | `bin/pbctl opencode init` in your project: provider, one subagent per phone, the MCP tools |

Only this machine may use the gateway without a key. For other computers
on your network, either create a key (`bin/pbctl keys create laptop`) or
trust your subnet with `-trusted-cidrs 127.0.0.0/8,::1/128,192.168.1.0/24`
on the controller.

## 9. Stop and clean up

```sh
# Ctrl-C pcprov watch and the controller, then for each phone:
bin/pcprov stop -serial <SERIAL>
adb -s <SERIAL> shell rm -rf /data/local/tmp/phoneborg
adb -s <SERIAL> shell settings put global stay_on_while_plugged_in 0
```

`state/` keeps the catalog, downloaded models, pools and aliases for the
next start.

## If something is off

| Symptom | Fix |
|---|---|
| `adb devices` shows `unauthorized` | unlock the phone and accept the prompt; replug. A TV box: accept "Allow network debugging" on the TV |
| `adb devices` shows `no permissions` (Linux) | you are not in `plugdev` yet: log out and in; after a reboot, `adb kill-server`, then replug |
| `make llama-all`: `exec format error` | x86-64 host without QEMU: run the `binfmt` command from step 0 |
| the phone is not listed at all | a charge-only cable or USB debugging off |
| the node goes `SUSPECT` when the screen turns off | `adb shell svc power stayon usb` |
| `pbctl placement` shows an error like "model needs X MiB, budget Y MiB" | the model is too big for the phone: use a smaller one |
| answers slow down after a few minutes | the phone is hot: take it out of its case, cool it |
| `pbctl: no admin token` | `export PHONEBORG_ADMIN_TOKEN=$(cat ~/.config/phoneborg/admin-token)` |

More: [REAL_PHONES.md](REAL_PHONES.md#troubleshooting) and
[OPERATIONS.md](OPERATIONS.md#troubleshooting).

**Next:** day-to-day work with `pbctl` (models, pools, keys, jobs, Big Brain)
is in the [pbctl guides](PBCTL.md#guides).
