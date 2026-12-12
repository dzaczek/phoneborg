# Adding real Android phones

This guide takes a phone from the drawer to an `ACTIVE` node serving a model.
Every command below was checked against Android 12. `<SERIAL>` is the first
column of `adb devices`. Measurements referred to here are collected in
[BENCHMARKS.md](BENCHMARKS.md); day-to-day operation is in
[OPERATIONS.md](OPERATIONS.md).

## 0. Choosing phones

Any ARM64 Android phone with USB debugging can join. What makes one useful:

| Criterion | Why | How to check |
|---|---|---|
| **RAM** | decides which models fit (class `xs` < 3 GiB … `xl` 10 GiB+). Android and its apps take ~0.65 GiB on a bare emulator and ~2.4 GiB on a real Mi 8. | `MemTotal` / `MemAvailable` (step 3) |
| **Memory bandwidth (SoC)** | generation speed is bandwidth bound; it sets the performance tier (`t1`..`t4`). A Snapdragon 845 measures ~7 GB/s (`t2`). Newer flagship SoCs should do better (not yet measured). | `ro.soc.model`; after joining, `pbctl nodes` shows the tier |
| **dotprod / i8mm** | pcprov picks the fastest llama.cpp build the CPU supports: dotprod+fp16 (Snapdragon 855 and newer), fp16 only (e.g. Snapdragon 845), or plain ARMv8. i8mm makes prompt processing much faster. | `asimddp`, `asimdhp`, `i8mm` in `/proc/cpuinfo` |
| **GPU / NPU (optional)** | only Snapdragon phones can offload: the GPU on 8 Gen 1 and newer, the NPU on 8 Gen 2 and newer. MediaTek, Tensor and Exynos phones run on the CPU. | [GPU and NPU: which phones](#gpu-and-npu-which-phones) |
| **Thermals** | a hot phone throttles; the controller stops sending new sessions at 75 °C by default | battery temperature under load (step 3) |
| **Battery care** | a phone on USB 24/7 sits at 100% and can swell | charge limit in the ROM (step 4) |
| **USB-C and a powered hub** | 2–3 A per port for several phones | – |

Preferred first-generation node: Snapdragon 865-class SoC, 8–12 GB RAM,
USB-C (e.g. OnePlus 8 / 8 Pro, Xiaomi Mi 10, Snapdragon Galaxy S20). These
have not been tested yet; the only real phone measured so far is a Xiaomi
Mi 8.

## 1. Prepare the phone (once per phone)

1. **Enable developer options:** Settings → About phone → tap **Build number**
   7 times.
2. **Enable USB debugging:** Settings → System → Developer options → **USB
   debugging**. On Xiaomi/Redmi/Poco also enable **USB debugging (Security
   settings)**. This needs a SIM card and a Mi account.
3. **Close apps and free storage.** The model needs its file size plus about
   100 MB in `/data`. Remove the case: the phone will run hot.
4. **Use a data-capable cable** and, for more than one phone, a powered USB hub
   (2–3 A per port).

The screen is not needed after this, so phones with a cracked screen are fine
as long as touch works once.

## 2. Connect and authorize

```sh
adb devices -l
```

| State | Meaning | Fix |
|---|---|---|
| `device` | ready | – |
| `unauthorized` | the phone has not accepted this computer | unlock the phone, tap **Allow**, tick **Always allow from this computer** |
| `offline` | adb connection is stale | `adb kill-server && adb start-server`, replug the cable |
| *(not listed)* | charge-only cable, or USB debugging off | try another cable or port; check step 1.2 |

Revoked a key by mistake? Developer options → **Revoke USB debugging
authorizations**, then replug.

## 3. Preflight checks

Run these before provisioning. `pcprov` checks the ABI itself and picks the
fastest llama.cpp build the phone's CPU supports automatically (see
ADR-007, requires `make llama-all`); `tests/e2e/llm_smoke.sh` checks RAM. The
commands below let you judge a phone before you use it.

```sh
S=<SERIAL>

# Identity and Android version
adb -s $S shell getprop ro.product.manufacturer
adb -s $S shell getprop ro.product.model
adb -s $S shell getprop ro.build.version.release    # Android version
adb -s $S shell getprop ro.soc.model                # SoC (Android 12+; else ro.board.platform)

# CPU: must list arm64-v8a
adb -s $S shell getprop ro.product.cpu.abilist
# dotprod/fp16 pick which llama.cpp build pcprov uses (ADR-007); i8mm makes prompts much faster
adb -s $S shell 'grep -m1 -o -w asimddp /proc/cpuinfo || echo "no dotprod: pcprov falls back to a slower build (needs make llama-all)"'
adb -s $S shell 'grep -m1 -i features /proc/cpuinfo'   # full flag list (fphp/asimdhp = FP16)
adb -s $S shell 'grep -m1 -o -w i8mm /proc/cpuinfo || echo "no i8mm (ok)"'
# Core clusters (big.LITTLE): count of cores per max frequency in kHz
adb -s $S shell 'cat /sys/devices/system/cpu/cpu*/cpufreq/cpuinfo_max_freq | sort | uniq -c'

# Memory and storage
adb -s $S shell 'grep -E "MemTotal|MemAvailable" /proc/meminfo'
adb -s $S shell 'df -h /data | tail -1'

# Battery and temperature (temperature is in tenths of °C)
adb -s $S shell 'dumpsys battery | grep -E "powered|level|temperature|health"'
```

Some models keep less resident than their file size (Gemma 3n: a per-layer
embedding table read sparsely through mmap). The controller sizes and
predicts speed from these resident bytes, not the file size (ADR-012 update).

Rules of thumb:
- **RAM:** `MemAvailable` should be at least 1.5× the model file.
- **Thermals:** a battery temperature above ~450 (45 °C) under load means the
  phone needs cooling.

## 4. Keep the phone awake while charging

A phone whose CPU sleeps stops sending heartbeats and drops to `SUSPECT`.

On a Xiaomi Mi 8 with LineageOS 22.2 the node stayed `ACTIVE` for 40 minutes
with the screen off and stay-awake disabled
([BENCHMARKS.md](BENCHMARKS.md#screen-off-endurance)), so on LineageOS this
step is optional. Vendor ROMs (MIUI, One UI) can behave
differently, so run the same check before relying on it: turn the screen off
and watch `pbctl nodes` for a while.

```sh
adb -s $S shell svc power stayon usb                       # stay awake while on USB
adb -s $S shell settings get global stay_on_while_plugged_in   # 2 = USB, 0 = off
adb -s $S shell settings put system screen_brightness 0    # reduce heat and burn-in
```

To undo: `adb -s $S shell settings put global stay_on_while_plugged_in 0`.

**Battery.** A phone on USB 24/7 sits at 100%, which wears the battery and can
make it swell. If the ROM offers a charge limit, enable it: LineageOS
Settings → Battery → Charging control (not every device supports it), or
Samsung "Protect battery". Check phones for a bulging back cover regularly.

## 5. Provision

Start the controller first: `make cluster-up` (Docker), or `bin/controller`
(native).

```sh
bin/pcprov devices                            # what pcprov sees

# Watch mode: provisions phones as they are plugged in, re-provisions after replug
bin/pcprov watch -serial $S \
  -model models/qwen2.5-0.5b-instruct-q4_k_m.gguf -agent-args "-ctx-size 16384"

# Or one-shot, for one phone or all ready devices
bin/pcprov provision -serial $S -model models/qwen2.5-0.5b-instruct-q4_k_m.gguf
bin/pcprov provision -all       -model models/qwen2.5-0.5b-instruct-q4_k_m.gguf
```

Notes:
- Without `-serial`, `watch` takes every device, emulated ones included.
- `-agent-args "-ctx-size 16384"` is only needed for a static `-model` used
  by agent clients such as opencode; models placed by the controller get a
  16k context when RAM allows (see
  [OPERATIONS.md](OPERATIONS.md#sending-requests)).
- The first push of a 0.5 GB model takes ~30 s over USB 2.0. Later runs skip
  it when the file size matches.
- `watch -controller-url ... -admin-token-file ...` also reports every
  attached device to the controller, so unauthorized, mid-provisioning and
  failed phones show up in the web panel's Devices view and `pbctl devices`,
  not only fully registered nodes; see
  [OPERATIONS.md](OPERATIONS.md#usb-device-detection-and-provisioning)
  (ADR-019). Reporting is off by default, so the commands above are
  unaffected.
- Only one `watch` or `provision` may drive a given adb server at a time; a
  second instance fails fast, naming the first one's PID.

## 6. Verify

```sh
# Agent process and its log
bin/pcprov status -serial $S

# The node in the controller (state, RAM, benchmark, model readiness)
curl -s http://127.0.0.1:18080/v1/nodes | python3 -m json.tool | less
curl -s http://127.0.0.1:18080/v1/models

# Port plumbing: reverse = phone -> controller, forward = controller -> llama-server
adb -s $S reverse --list        # expect: tcp:18080 tcp:18080
adb forward --list              # expect: <SERIAL> tcp:<host port> tcp:18090

# llama-server on the phone, through its forward
P=$(adb forward --list | awk -v s=$S '$1==s && $3=="tcp:18090" {sub("tcp:","",$2); print $2}')
curl -s http://127.0.0.1:$P/health               # {"status":"ok"} once the model is loaded

# Real tokens/s on this phone (uses port 18091, does not disturb the agent)
bash tests/e2e/llm_smoke.sh $S

# One request through the cluster gateway; the header shows which phone answered
curl -si http://127.0.0.1:18080/v1/chat/completions \
  -d '{"messages":[{"role":"user","content":"Hello!"}],"max_tokens":16}' | grep -iE '^x-phoneborg-node|content'
```

Dashboards: http://127.0.0.1:18080 (web panel; battery and temperature in
the Nodes view) and http://127.0.0.1:3000 (Grafana: temperature, tokens/s,
restarts).

## 7. Files and logs on the phone

Everything lives in `/data/local/tmp/phoneborg`:

```text
node-agent                 agent binary
agent.pid, agent.log       agent process and JSON log
bin/llama-server           inference server
models/*.gguf              models (models/<id>.gguf.part while downloading)
runtime.pid, runtime.log   llama-server process and log
slim.state                 packages disabled by pcprov slim
```

```sh
adb -s $S shell ls -la /data/local/tmp/phoneborg /data/local/tmp/phoneborg/models
adb -s $S shell tail -n 50 /data/local/tmp/phoneborg/agent.log
adb -s $S shell tail -n 50 /data/local/tmp/phoneborg/runtime.log
adb -s $S shell 'grep "prompt eval time" /data/local/tmp/phoneborg/runtime.log | tail -3'   # per-request speed
adb -s $S shell top -b -n 1 | head -15                                          # CPU/RAM of node-agent and llama-server
```

## 8. Stop and remove

```sh
bin/pcprov stop -serial $S                          # stops agent and llama-server
adb -s $S reverse --remove-all
adb forward --list | awk -v s=$S '$1==s {print $2}' | xargs -I{} adb -s $S forward --remove {}
adb -s $S shell rm -rf /data/local/tmp/phoneborg    # removes binaries and models
adb -s $S shell settings put global stay_on_while_plugged_in 0
```

## Free RAM on a dedicated phone (slim)

A phone that only serves the cluster does not need its camera, gallery,
browser or other apps sitting in memory. `pcprov slim` disables a
conservative, vendor-extensible allowlist of user-facing apps to free that
RAM for `llama-server`. `pcprov unslim` reverses it exactly.

```sh
bin/pcprov slim   -serial $S                        # disable non-essential apps
bin/pcprov slim   -serial $S -slim-telephony        # also disable dialer/contacts (off by default)
bin/pcprov slim   -all                              # every ready device
bin/pcprov unslim -serial $S                        # restore everything slim disabled

# Or slim right after provisioning:
bin/pcprov provision -serial $S -model models/qwen2.5-0.5b-instruct-q4_k_m.gguf -slim
bin/pcprov watch      -serial $S -model models/qwen2.5-0.5b-instruct-q4_k_m.gguf -slim
```

What `slim` disables, if installed (`pm disable-user --user 0`): camera
(org.lineageos.aperture, com.android.camera2, org.codeaurora.snapcam),
gallery (org.lineageos.glimpse, com.android.gallery3d), music
(org.lineageos.twelve, com.android.music), browser (org.lineageos.jelly,
com.android.browser), calendar (org.lineageos.etar, com.android.calendar),
clock (com.android.deskclock), recorder (org.lineageos.recorder), messaging
(com.android.messaging), email (com.android.email); with `-slim-telephony`,
also dialer/contacts (com.android.dialer, com.android.contacts). It also
finishes a pending setup wizard (`settings put secure user_setup_complete 1`,
`settings put global device_provisioned 1`, then `am force-stop` on the setup
wizard package — never disabled) and `am force-stop`s `com.android.settings`
(it restarts on demand, so this only frees memory, it does not remove it).

`slim` never disables system UI, the launcher, Settings, telephony services,
input methods, or anything with "provider", "permissioncontroller",
"packageinstaller", "shell", "networkstack", "bluetooth", "wifi", "nfc" or
"setupwizard" in its package name, even if the allowlist above is extended
for a new vendor.

It records exactly what it disabled in
`/data/local/tmp/phoneborg/slim.state` on the device (one package per line)
and logs `MemAvailable` (from `/proc/meminfo`) before and after, and the
freed MiB. Running it again is a no-op beyond newly-installed apps: it never
re-disables what is already off, and it merges into the same state file so
`unslim` still restores everything.

**Caution:** a slimmed phone becomes cluster-only — no camera, gallery,
browser, music, calendar, clock, recorder, messaging or email app until
`unslim` is run. Do not slim a phone still used for anything else.

## Model switching and storage (ADR-012)

When the controller assigns a node a model (`DesiredRuntime`, from the
placement planner), the agent downloads and serves it without needing a
replug or a new `pcprov provision`:

- Files are cached in `models/*.gguf` under
  `/data/local/tmp/phoneborg` (`models/<model_id>.gguf`), the same directory
  `pcprov -model` already pushes into. A download in progress is
  `models/<model_id>.gguf.part`; it resumes with an HTTP Range request if the
  agent restarts mid-download, and a file already on disk with the right
  SHA-256 is reused without downloading it again.
- Before downloading, the agent checks free storage with `statfs`. If short,
  it deletes other cached `.gguf` files, least-recently-used first, but never
  the model currently being served. If that is still not enough, the switch
  fails with a clear `error` instead of downloading a partial model.
- Context size, slot count and KV cache type (f16 or q8_0) are chosen
  automatically to fit available RAM: `-mem-reserve-mb` (default 600) is how
  much RAM the agent leaves for Android and itself; lower it on a phone that
  is otherwise idle, raise it if the node gets killed under memory pressure
  (pass it with `-agent-args "-mem-reserve-mb 800"`).
- If the requested settings do not fit but the same model is already
  running, the agent keeps it running. A failed switch is retried after
  30 s, backing off to 10 minutes, or sooner once the RAM budget grows by
  more than 10%.
- If a switch fails (bad download, out of RAM, llama-server crash-loops on
  the new model) and the previous model file is still on disk, the agent
  falls back to it, so the node keeps serving. `pbctl nodes` / `/v1/nodes`
  shows the failure in `runtime.state`/`runtime.error` either way.
- The static `-model` flag (pcprov) still works exactly as before: a node
  serves it until the controller sends a `DesiredRuntime`, which then takes
  over.

```sh
adb -s $S shell ls -la /data/local/tmp/phoneborg/models        # cached models
curl -s http://127.0.0.1:18080/v1/nodes | python3 -m json.tool | grep -A8 '"runtime"'
```

## Troubleshooting

Controller-side errors (`context_length_exceeded`, `node_unavailable`, ...)
are in [OPERATIONS.md](OPERATIONS.md#troubleshooting).

| Symptom | Likely cause | What to do |
|---|---|---|
| `pcprov` fails with "unsupported ABI" | 32-bit phone | not supported |
| `pcprov` fails with "no llama.cpp build matches this phone's CPU" | SoC lacks dotprod/fp16, and the fallback build was never made | `make llama-all` (builds every variant), then re-provision |
| `pcprov watch`/`provision` fails with "another pcprov (pid ...) is already watching/provisioning this adb server" | a second instance was started against the same adb server (ADR-019) | stop the other one, or confirm it should own provisioning; only `watch`/`provision` take this lock, `devices`/`status` do not |
| Devices view / `pbctl devices` shows a device `failed` with "another attached device reports this same serial" or "placeholder serial" | two devices share a serial, or a device reports a known junk serial (e.g. `0123456789ABCDEF`) | fix the serial (vendor tool) or unplug the duplicate; pcprov never provisions either |
| Devices view shows a phone `failed` repeatedly, retried less often over time | exponential backoff (30 s, doubling to 10 min) after each failure | fix the underlying issue, then **Retry** (panel) or `pbctl devices provision <serial>` to reset it immediately, or replug the phone |
| `agent.log` shows `signal: illegal instruction` | llama.cpp build too new for the CPU (only possible with an explicit `-llama-server` override) | drop the override and let pcprov choose the build |
| node goes `SUSPECT` when the screen turns off | CPU sleeps | step 4 |
| `phoneborg_node_runtime_restarts` keeps growing | llama-server is being killed (out of memory or vendor task killer) | smaller model or context; close apps; check `runtime.log` |
| tokens/s far below expectations | too many threads, or threads pinned to offline cores | keep the default (`-threads-policy all`); try `-agent-args "-threads 4"` and compare; see ADR-009 |
| tokens/s drops after a few minutes | thermal throttling | cooling, no case, lower brightness; watch temperature in Grafana |
| node `ACTIVE` but requests to it fail with "connection refused", or the agent logs "connection refused" to 127.0.0.1:18080 | the phone re-enumerated on USB (loose cable, hot phone) and adb dropped its forward/reverse rules | `bin/pcprov heal -serial $S`; keep `pcprov watch` running: it re-checks the links every 15 s |
| node `OFFLINE` after unplugging | expected: phones talk to the controller over USB | replug; `pcprov watch` re-provisions |
| agent missing after a phone reboot | processes started over adb do not survive a reboot | `pcprov watch` re-provisions when the phone is plugged in |
| model state stays `loading` | model still loading, or not enough RAM | `tail runtime.log`; compare `MemAvailable` with the model size |
| `runtime.error` "model needs X MiB, budget Y MiB" | the assigned model does not fit this phone's RAM budget | smaller model or placement with `classes=`; `pcprov slim`; lower `-mem-reserve-mb` on an otherwise idle phone |
| node stays at tier `?` | no self-test has completed yet (model not ready) | wait for `runtime.state` `serving`; check `runtime.log` |

## Wireless adb

Not supported yet. The phone must stay on the USB cable, because the
controller reaches it through `adb reverse` and `adb forward`, and the cable
also powers it. Wi-Fi nodes are on the roadmap. TV boxes are the exception,
see [TV boxes](#tv-boxes).

## TV boxes

Android TV boxes are nodes too, with one difference in the link: most have no
USB device port, so they join over network adb (ADR-035). The steps above
still apply (ABI or `uname -m`, RAM, preflight checks), with these changes:

- **Connect over the network**, not the cable: `pcprov watch -scan <subnet>`
  finds the box. Prefer it over `-connect <ip>:5555`: in `watch`,
  `-connect` limits pcprov to the named serials, so USB phones would no
  longer be provisioned. Keep the box
  on its own VLAN; legacy network adb is not encrypted.
- **Authorize on the TV**: the box asks for "Allow network debugging"; accept
  it with the remote. Until then it stays `unauthorized`.
- **Slim knows the TV apps**: `pcprov slim` also disables streaming, games,
  Live TV and the Assistant; launcher, keyboard, Play services and remote
  pairing stay, and `pcprov unslim` restores them.
- **RAM decides the role**: a 3 GB box is a fast small-model worker; 8–16 GB
  boxes are the Big Brain candidates.

Setup, measurements and the buying notes are in [TVBOXES.md](TVBOXES.md), with
the network setup in [TVBOXES.md](TVBOXES.md#network-discovery).

## Choosing a model per phone class

Derived from the Mi 8 measurements
([BENCHMARKS.md](BENCHMARKS.md#models-on-the-mi-8)). Class is RAM
(`xs` < 3 GiB, `s` 3–5, `m` 5–7, `l` 7–10, `xl` 10+), tier is measured
bandwidth (`t1` < 4, `t2` 4–10, `t3` 10–25, `t4` ≥ 25 GB/s). `pbctl nodes`
shows both as `m/t2`. Rows marked *untested* are extrapolations.

| Phone | Suggested models | Basis |
|---|---|---|
| `xs` (≤ 3 GiB) | Qwen2.5-0.5B | emulated 2 GiB phone: 0.5B fits, 1.5B is tight; *untested on a real xs phone* |
| `s` / `t2` (3–5 GiB) | Qwen2.5-0.5B, Gemma 3 1B, Llama 3.2 1B | their RSS (0.6–1.1 GiB) and Mi 8 speed (7–15 tok/s); *untested on a real s phone* |
| `m` / `t2` (5–7 GiB, e.g. Mi 8) | **Qwen2.5-1.5B** (6.8 tok/s) or **Gemma 3n E2B** (3.7–4.7 tok/s, 1.8 GiB RSS) | measured on the Mi 8; 3–4B models fit but run at ≤ 2.9 tok/s |
| `l` / `t3` (7–10 GiB) | Gemma 3n E4B, Llama 3.2 3B, Gemma 3 4B | *untested*: on the Mi 8 (`t2`) these ran at 1.9–2.6 tok/s, so they need more bandwidth |
| `xl` (12 GiB) / `t3`+ | 3–4B models, larger contexts | *untested* |
| `xl` (24 GB flagships) | 8B models, Qwen3-30B-A3B (MoE) | *untested*; the bandwidth model ignores MoE (ADR-015) |

Rules of thumb:
- Leave ~1 GiB of free memory unused: Qwen3-4B fit on paper but collapsed
  to 0.3 tok/s under memory pressure.
- Judge fit by llama-server RSS or the agent's budget, not `MemAvailable`,
  which barely moves when a model loads (weights are mmapped).
- Models with large KV caches per token (Qwen3) need a smaller context or
  q8_0 KV; the agent picks this automatically.
- The controller predicts each model's speed per phone and will not place a
  model predicted below 3 tok/s (`-min-predicted-tok-s`) unless pinned; see
  [OPERATIONS.md](OPERATIONS.md#performance-tiers-and-predicted-speed).

## GPU and NPU: which phones

By default every phone runs llama.cpp on its CPU. The opt-in Snapdragon build
(ADR-038, [OPERATIONS.md](OPERATIONS.md#gpu-and-npu-experimental)) can also
offload to the Adreno GPU (llama.cpp OpenCL backend) and the Hexagon NPU
(llama.cpp Hexagon/HTP backend). You do not need to look up your phone: the
agent runs `llama-server --list-devices` and offers only the modes that work
(`pbctl nodes`, column GPU/NPU in the panel). The tables below say what to
expect before you buy or plug in a phone.

**Measured** means tried on a phone in the reference cluster
([BENCHMARKS.md](BENCHMARKS.md#gpu-and-npu-snapdragon-build)); **expected**
follows from llama.cpp's documented support and has not been tried here.

### Snapdragon

The GPU needs an Adreno driver with OpenCL 3.0 symbols. The NPU needs Hexagon
v73 or newer: upstream llama.cpp builds HTP libraries for v73, v75, v79 and
v81 only, and reports older ones as "under supported range".

| SoC | Example phones | GPU (Adreno) | `gpu` | NPU (Hexagon) | `npu` |
|---|---|---|---|---|---|
| Snapdragon 845 (SDM845) | Xiaomi Mi 8, OnePlus 6, Pixel 3 | 630 | no, **measured** (Mi 8): driver lacks `clCreateBufferWithProperties` | v65 | no |
| Snapdragon 855/860 (SM8150) | Xiaomi Mi 9, OnePlus 7, POCO X3 Pro | 640 | no, **measured** (MI 9) | v66 | no |
| Snapdragon 865/870 (SM8250) | POCO F3, OnePlus 8, Mi 10 | 650 | no, **measured** (POCO F3) | v66 | no |
| Snapdragon 888 (SM8350) | OnePlus 9, Mi 11, Galaxy S21 (US) | 660 | expected no (Adreno 6xx driver) | v68 | no |
| Snapdragon 8 Gen 1 (SM8450) | OnePlus 10T, Galaxy S22 (US) | 730 | **yes, measured** (OnePlus 10T) | v69 | no, **measured**: "v69 under supported range" |
| Snapdragon 8+ Gen 1 (SM8475) | Xiaomi 12S, Galaxy Z Fold4 | 730 | expected yes (same GPU as 8 Gen 1) | v69 | no |
| Snapdragon 8 Gen 2 (SM8550) | Galaxy S23, OnePlus 11, Xiaomi 13 | 740 | expected yes | v73 | expected yes |
| Snapdragon 8s Gen 3 (SM8635) | Xiaomi 14 Civi, POCO F6 | 735 | expected yes | v73 | expected yes |
| Snapdragon 8 Gen 3 (SM8650) | Galaxy S24 (US), OnePlus 12, Xiaomi 14 | 750 | expected yes | v75 | expected yes |
| Snapdragon 8 Elite (SM8750) | Galaxy S25, OnePlus 13, Xiaomi 15 | 830 | expected yes | v79 | expected yes (upstream docs show runs on v79) |
| Snapdragon 8 Elite Gen 5 (SM8850) | 2025/26 flagships | 840 | expected yes | v81 | expected yes |
| Snapdragon 7-series, 6-series | mid-range phones | 6xx/7xx | Adreno 7xx: maybe; 6xx: no | varies | only if v73+; `--list-devices` decides |

### Other SoCs

| SoC family | GPU | `gpu` | NPU | `npu` |
|---|---|---|---|---|
| Google Tensor G1–G4 (Pixel 6–9) | Mali | no, **measured** (Pixel 8 Pro: no devices) | Google TPU | no: no llama.cpp backend |
| Google Tensor G5 (Pixel 10) | PowerVR | no | Google TPU | no |
| Samsung Exynos | Mali or Xclipse (AMD) | no | Samsung NPU | no: no llama.cpp backend |
| MediaTek Dimensity / Helio | Mali / Immortalis | no (see below) | MediaTek APU/NPU | no (see below) |
| Tegra TV boxes (Shield) | NVIDIA | no | – | no |

The OpenCL backend in this build is written for Adreno (and Intel); on other
GPUs it reports no device, so these phones show "CPU only" even if pcprov
pushed the Snapdragon build to them (it pushes it to any phone with
`/vendor/lib64/libOpenCL.so`).

### MediaTek: NPU in theory

MediaTek calls its NPU the APU (NPU since the Dimensity 8300/9400). llama.cpp
has **no MediaTek APU backend** (none upstream, no maintained fork found,
2026-12), so PhoneBorg cannot use it. The only route to the MediaTek NPU for
LLMs is MediaTek NeuroPilot through Google's LiteRT (LiteRT-LM), with models
compiled ahead of time for that SoC (not GGUF) and, for LLMs, early access.
Google lists these SoCs as supported:

| Dimensity | Chip | AI unit | LiteRT NeuroPilot | PhoneBorg `npu` |
|---|---|---|---|---|
| 7300 | MT6878 | APU | yes | no |
| 8300 | MT6897 | NPU 780 | yes | no |
| 9000 / 9000+ | MT6983 | APU 590 (5th gen) | yes | no |
| 9200 / 9200+ | MT6985 | APU 690 (6th gen) | yes | no |
| 9300 / 9300+ | MT6989 | APU 790 (7th gen) | yes | no |
| 9400 / 9400+ | MT6991 | NPU 890 (8th gen) | yes | no |
| 9500 | MT6993 | NPU 990 | yes | no |
| older Dimensity (700–8200, 1000–1200), Helio | – | older APU or none | no | no |

Supporting it would mean a second runtime next to llama-server (LiteRT-LM),
its own model format per SoC and a different API; that is not planned. The
Mali/Immortalis GPU could in principle run llama.cpp's Vulkan backend, but
reports on Android show it slower than the CPU or unstable, and this build
does not include Vulkan. On MediaTek phones use the CPU build; the
Dimensity 9xxx CPUs have i8mm and high memory bandwidth, which is what
matters for generation anyway.

### Which models to offload

| Model | Gain from `gpu` on the 8 Gen 1 | Advice |
|---|---|---|
| ~1B (Llama 3.2 1B Q4_0) | +0% prompt, +7% generation (**measured**) | stay on `cpu`: not worth it |
| 8B (qwen3-8b Q4_K_M) | 2.7x prompt, 1.4x generation (**measured**) | use `gpu` |
| 3–4B | *untested*; between the two | measure both, keep the faster |
| MoE (Qwen3-30B-A3B), Big Brain pools | – | always CPU (RPC/prima members use the CPU build) |

- Prefer **Q4_0** or **Q8_0** GGUFs: the Adreno OpenCL kernels are written for
  them; the Hexagon backend supports Q4_0, Q8_0, MXFP4 and F32. Other
  quantizations (Q4_K_M, …) run but partly fall back to the CPU, as in the
  8B row above.
- The GPU and NPU share the phone's RAM, so the same model fits as on the
  CPU; they do not make a larger model fit.
- Generation is limited by memory bandwidth, shared by CPU, GPU and NPU;
  expect the largest gain in prompt processing (long inputs, RAG, agents).
