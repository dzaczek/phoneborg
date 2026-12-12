# Benchmarks

Every measurement PhoneBorg has published, in one place. Most numbers were
taken in 2026-09 on the development setup below; the
[multi-model benchmark](#multi-model-benchmark-four-phones) and the
[Super Borg timings](#super-borg-and-jobs-observed-timings) come from the
four-phone production cluster in 2026-10.

| Name used below | Hardware |
|---|---|
| **Mi 8** | Xiaomi Mi 8, Snapdragon 845 (4 big + 4 little Kryo 385 cores, FP16, no dotprod), 5.5 GiB RAM reported, LineageOS 22.2, USB 2.0 to the host. llama.cpp build `armv8.2-a+fp16`. |
| **phone-low** | redroid container on an Apple M2 host (colima), 2 CPUs, 2 GiB (`deploy/docker-compose.yml`) |
| **phone-mid** | the same, 4 CPUs, 3 GiB |

Emulated phones run on the host's M2 cores and memory. Their speed says
nothing about real phones; they are here to test the software path. See
[DEV_EMULATION.md](DEV_EMULATION.md#what-emulation-does-not-tell-you).

Unless stated otherwise, models are Q4_K_M GGUF files and tok/s figures come
from llama.cpp's own `timings` (prompt = prompt processing, generation =
token generation).

## Contents

- [Emulator vs Mi 8 baseline](#emulator-vs-mi-8-baseline)
- [Models on the Mi 8](#models-on-the-mi-8)
- [Threads on big.LITTLE](#threads-on-biglittle)
- [Screen-off endurance](#screen-off-endurance)
- [Failover under load](#failover-under-load)
- [Session affinity and the prompt cache](#session-affinity-and-the-prompt-cache)
- [OpenCode prompt sizes](#opencode-prompt-sizes)
- [Parallel agents: pool vs single node](#parallel-agents-pool-vs-single-node)
- [Effective bandwidth and performance tiers](#effective-bandwidth-and-performance-tiers)
- [Multi-model benchmark, four phones](#multi-model-benchmark-four-phones)
- [Super Borg and jobs: observed timings](#super-borg-and-jobs-observed-timings)
- [Semantic router classifier](#semantic-router-classifier)
- [Big Brain: one model across phones](#big-brain-one-model-across-phones)
- [prima.cpp vs RPC](#primacpp-vs-rpc)
- [GPU and NPU (Snapdragon build)](#gpu-and-npu-snapdragon-build)
- [Memory: what Android leaves free](#memory-what-android-leaves-free)
- [Other small measurements](#other-small-measurements)

## Emulator vs Mi 8 baseline

Qwen2.5-0.5B-Instruct Q4_K_M (468 MiB).

| | Mi 8 | phone-low (2 CPUs / 2 GiB) | phone-mid (4 CPUs / 3 GiB) |
|---|---|---|---|
| Threads | 6 | 2 | 4 |
| Prompt tok/s | ~23–37 | 108 | 204 |
| Generation tok/s | ~12–15 | 74 | 132 |

- **Mi 8:** the range covers the separate runs below (thread study: 23.8 /
  ~12 at 6 threads; model table: 36.2 / 14.8 at 8k context; endurance run:
  ~17 tok/s generation through the gateway).
- **Emulated:** `make llm-smoke` (llama-bench, then one chat completion
  through `adb forward`).

Reproduce:

```sh
make llama-all llm-smoke                        # every adb device
bash tests/e2e/llm_smoke.sh <SERIAL>            # one device, port 18091, does not disturb the agent
```

## Models on the Mi 8

**Setup.** Mi 8, `armv8.2-a+fp16` build, 6 threads, llama-server with an 8k
context, a ~300-token prompt and 64 generated tokens. With no model loaded,
3.1 GiB was available. RSS is llama-server's resident set size.

| Model (Q4_K_M) | File | RSS | Prompt tok/s | Gen tok/s | Verdict |
|---|---|---|---|---|---|
| Qwen2.5-0.5B-Instruct | 468 MiB | 632 MiB | 36.2 | 14.8 | fast, weak answers |
| Gemma 3 1B it | 768 MiB | 926 MiB | 16.7 | 7.3 | good |
| Llama 3.2 1B Instruct | 770 MiB | 1120 MiB | 15.8 | 8.4 | good |
| Qwen2.5-1.5B-Instruct | 1065 MiB | 1375 MiB | 11.4 | 6.8 | **best balance on this phone** |
| DeepSeek-R1-Distill-Qwen-1.5B | 1065 MiB | 1373 MiB | 9.3 | 6.0 | reasons step by step, so answers take long |
| Qwen3-1.7B | 1056 MiB | 2029 MiB | 8.8 | 4.5 | large KV cache per token |
| SmolLM3-3B | 1826 MiB | 2541 MiB | 4.3 | 2.9 | slow |
| Llama 3.2 3B Instruct | 1925 MiB | 2911 MiB | 4.2 | 2.6 | slow |
| Gemma 3 4B it | 2374 MiB | 2839 MiB | 3.8 | 2.4 | fits, too slow for chat |
| Qwen3-4B | 2381 MiB | 3248 MiB | 3.3 | 0.3 | memory pressure; unusable |
| Phi-4-mini (3.8B) | 2376 MiB | 3445 MiB | 3.4 | 0.6 | memory pressure |
| **Gemma 3n E2B it** | 2886 MiB | **1774 MiB** | 5.8 | 3.7 | **uses less RAM than its file; best 2–4B option** |
| Gemma 3n E4B it | 4328 MiB | 3032 MiB | 2.8 | 1.9 | fits a 5.5 GiB phone, slow |

**Gemma 3n E2B, later run.** After the resident-bytes change (ADR-012
update), the node was assigned the model by the controller and served it
through the gateway at a 16k context with a q8_0 KV cache, at 4.7 tok/s
generation. 1440 MiB of its 2886 MiB file is a per-layer embedding table
(`per_layer_token_embd.weight`) that llama.cpp reads only a few rows of per
token through mmap, which is why RSS stays at 1774 MiB.

**What the table shows.**

- Generation is bound by memory bandwidth: tok/s falls roughly in
  proportion to the resident model size (see
  [Effective bandwidth](#effective-bandwidth-and-performance-tiers)).
- Leave ~1 GiB of free memory unused. Qwen3-4B and Phi-4-mini fit on paper,
  but Android started evicting their pages and speed collapsed.
- KV cache size differs by architecture: Qwen3-1.7B needs ~4× more memory
  per context token than Qwen2.5-1.5B.
- `MemAvailable` barely moves when a model loads, because llama-server maps
  the weights from the file: no model 3156 MiB, Qwen2.5-0.5B 2984 MiB,
  Qwen2.5-1.5B 2970 MiB. Judge fit by RSS, not `MemAvailable`. The agent's
  sizing therefore counts only llama-server's `RssAnon` (ADR-012).

There is no script for this table; it was run by hand with the checks in
[REAL_PHONES.md](REAL_PHONES.md#6-verify) (`runtime.log` "prompt eval time"
lines, `top`).

## Threads on big.LITTLE

**Setup (ADR-009).** Mi 8, Qwen2.5-0.5B Q4, real agent + llama-server,
297-token prompt, 64 generated tokens, two interleaved series. Android
places the agent in the `foreground` cpuset (cores 0–3 little, 6–7 big), so
6 cores are usable.

| Threads | Prompt tok/s | Gen tok/s |
|---|---|---|
| 2 (= `-threads-policy big` here) | 13.4 | 8.8 |
| 4 | 19.0 | 9.3 |
| 6 (= `-threads-policy all`, the default) | 23.8 | ~12 |

**Traps.**

- Qualcomm `core_ctl` keeps only 2 of the 4 big cores online when idle.
  Benchmarks that pin threads with `taskset` stall on offline cores
  (0.1–0.5 tok/s) and do not reflect the unpinned server.
- More threads than usable cores is catastrophic.

Hence: benchmark through llama-server, not with pinned `llama-bench` runs.
Reproduce by provisioning with `-agent-args "-threads N"` and reading the
self-test in `pbctl nodes` (`TOK/S`) or `runtime.log`.

## Screen-off endurance

**Setup.** Mi 8 on USB power, screen off, "stay awake" disabled, 40 minutes.

**Result.** The node stayed `ACTIVE` the whole time. 40/40 requests were
served at ~17 tok/s, and no heartbeat was older than 5 s. On LineageOS
keeping the phone awake is therefore optional; vendor ROMs (MIUI, One UI)
may differ. Reproduce: turn the screen off and watch `pbctl nodes`.

## Failover under load

**Setup.** phone-low and phone-mid serving Qwen2.5-0.5B under load from
`tests/load/chat_load.py`, then phone-low is frozen with
`docker compose pause` (it goes `SUSPECT`, then `OFFLINE`).

**Result.**

- 0 failed requests out of 1138 while a phone was frozen. Load: 5 minutes of
  `tests/load/chat_load.py -d 300 -c 3 --stream 0.4` (3 concurrent clients,
  40% streaming); phone-low was paused for 30 s about 90 s into the run.
- In the e2e test (2 concurrent clients) the one request in flight on the
  frozen phone was cancelled when the node turned `SUSPECT` and retried on
  the other phone: 14 s instead of the 120 s upstream timeout.

Reproduce: `make e2e` (step "heartbeat loss under load").

## Session affinity and the prompt cache

**Setup.** opencode against phone-mid (4 cores), Qwen2.5-0.5B,
`-ctx-size 16384`, default build agent (~11.7k-token prompt).

| Turn | Time | Why |
|---|---|---|
| First turn of a new session | ~115 s | prompt processing of ~11.7k tokens |
| Later turns | ~3 s | session affinity keeps the session on one phone; 99.9% of the prompt comes from llama-server's cache |

On the Mi 8 the same cold prompt takes around 15 minutes (ADR-014). Grafana
shows the effect under "Prompt cache hit ratio" and "Routing decisions
(session affinity)".

## OpenCode prompt sizes

Measured with opencode 1.18.30.

| Agent | Prompt tokens |
|---|---|
| Default build agent | ~11.7k: ~4.2k system prompt, ~5.1k built-in tool definitions, ~2.1k MCP filesystem tools |
| Tool-less custom agent (`pbctl opencode` default) | ~182 |
| Same, with `-read-tools` (read, grep, glob) | about 1k more per call |

This gap is why `pbctl opencode` generates tool-less agents and why pools
default to `spread` routing (ADR-014).

## Parallel agents: pool vs single node

**Setup.** Mi 8 serving Qwen2.5-1.5B plus phone-low and phone-mid serving
Qwen2.5-0.5B. Three tool-less OpenCode agent tasks run in parallel.

| Target | Wall time | Correct answers |
|---|---|---|
| `pool/fast` (spread over 3 phones) | 9.9 s | 1 of 3 (the 0.5B phones got 2 wrong) |
| `node/mi8` (queued on one phone) | 23.8 s | 3 of 3 |

Spreading gives parallelism; pool membership decides quality. Use a pool
restricted to stronger models for tasks where correctness matters.

## Effective bandwidth and performance tiers

Generation streams the resident weights once per token, so
`gen_tok_s × resident_bytes` is roughly constant per phone. The controller
computes this "effective bandwidth" from each node's self-test and sorts
nodes into tiers (ADR-015): `t1` < 4, `t2` 4–10, `t3` 10–25, `t4` ≥ 25 GB/s.

| Phone | Model | Gen tok/s | Effective bandwidth | Tier |
|---|---|---|---|---|
| Mi 8 | Qwen2.5-0.5B (468 MiB) | 14.8 | 7.3 GB/s | t2 |
| Mi 8 | Qwen2.5-1.5B (1065 MiB) | 6.8 | 7.6 GB/s | t2 |
| phone-mid | Qwen2.5-0.5B | ~120 | ~56 GB/s | t4 |

Prompt processing scales the same way, more noisily (Mi 8: 17.8 and
12.7 GB/s for the two models).

ADR-015 first quoted 6.9 and 7.2 GB/s for the Mi 8, reading MiB as 10^6 bytes;
the values above use bytes, as the code does (`controller/models/perf_test.go`
checks 7.59 GB/s for the 1.5B case). Both are `t2`.

**Predicted vs measured on the Mi 8** (bandwidth 7.3–7.6 GB/s; predictions
are `bandwidth / resident_bytes`, computed from the numbers above):

| Model | Resident | Predicted | Measured |
|---|---|---|---|
| Gemma 3 4B it | 2374 MiB | 2.9–3.0 tok/s | 2.4 tok/s |
| Gemma 3n E2B it | 1446 MiB (file 2886 MiB) | 4.8–5.0 tok/s (2.4–2.5 if the file size were used) | 3.7 tok/s (benchmark), 4.7 tok/s (later run) |

The model ignores sliding-window attention and compute buffers, so it runs
a little optimistic. It is good enough to keep a phone from being given a
model that is categorically too slow (`-min-predicted-tok-s`, default 3).
See the `PRED TOK/S` column of `pbctl placement`.

## Multi-model benchmark, four phones

Measured on 2026-10-04 with MMB (ADR-028, `pbctl mmb run nodes=pixel,mi8,oneplus,poco`,
one phone after the other) on the production cluster:

| Name | Hardware | Android | RAM / budget for the model |
|---|---|---|---|
| **oneplus** | OnePlus 10 Pro (NE2213), Snapdragon 8 Gen 1 (SM8450) | 16 | 11.0 GiB / ~7 GiB |
| **poco** | POCO F3 (M2012K11AG), Snapdragon 870 (SM8250) | 13 | 7.3 GiB / ~4.4 GiB |
| **pixel** | Google Pixel 8 Pro, Tensor G3 | 17 | 11.3 GiB / ~6–7 GiB |
| **mi8** | Xiaomi Mi 8, Snapdragon 845 | 15 (LineageOS) | 5.5 GiB / ~2.6 GiB |

**Method.** For every ready catalog model that fits a phone (RAM class and
budget), the phone is drained, the model is forced onto it, and three
requests are timed: a ~500-token prompt with an empty cache (*cold*), the
same prefix with another question (*warm*: the answer after the first
prompt), and a one-line question. Generation is a fixed 128 tokens
(`ignore_eos`), temperature 0, thinking off. Speeds are llama.cpp's own
timings; times are measured by the controller. `n/f` = does not fit the
phone. 65 results, 11 skipped, no failures. Context 16k for all; the POCO
used a q8_0 KV cache for the 4B models, the others f16.

**Generation, tok/s (128 tokens)**

| Model | Size | oneplus | poco | pixel | mi8 |
|---|---|---|---|---|---|
| qwen2.5-0.5b-instruct-q4_k_m | 0.5 GiB | 29.0 | 25.3 | 28.3 | 14.6 |
| gemma-3-1b-it-q4_k_m | 0.8 GiB | 17.0 | 14.2 | 15.2 | 7.0 |
| llama-3.2-1b-instruct-q4_k_m | 0.8 GiB | 17.2 | 16.6 | 15.9 | 7.2 |
| qwen3-1.7b-q4_k_m | 1.0 GiB | 11.6 | 9.4 | 11.6 | 4.9 |
| qwen2.5-1.5b-instruct-q4_k_m | 1.0 GiB | 13.3 | 12.8 | 13.5 | 5.7 |
| deepseek-r1-distill-qwen-1.5b-q4_k_m | 1.0 GiB | 13.5 | 12.7 | 13.5 | 5.7 |
| lfm2-2.6b-q4_k_m | 1.5 GiB | 10.0 | 9.8 | 8.8 | 3.8 |
| gemma-2-2b-it-abliterated-q4_k_m | 1.6 GiB | 6.6 | 6.2 | 6.2 | 3.0 |
| huggingfacetb_smollm3-3b-q4_k_m | 1.8 GiB | 7.1 | 7.0 | 6.4 | n/f |
| granite-4.0-h-micro-q4_k_m | 1.8 GiB | 6.7 | 6.7 | 3.1 | n/f |
| llama-3.2-3b-instruct-q4_k_m | 1.9 GiB | 6.4 | 6.0 | 6.0 | n/f |
| dolphin3.0-llama3.2-3b-q4_k_m | 1.9 GiB | 6.4 | 6.3 | 5.9 | n/f |
| gemma-3-4b-it-abliterated.q4_k_m | 2.3 GiB | 5.0 | 5.2 | 3.5 | n/f |
| gemma-3-4b-it-q4_k_m | 2.3 GiB | 5.1 | 5.4 | 4.6 | n/f |
| phi-4-mini-instruct-q4_k_m | 2.3 GiB | 5.1 | 5.7 | 2.6 | n/f |
| qwen3-4b-abliterated.q4_k_m | 2.3 GiB | 4.8 | 5.0 | 2.8 | n/f |
| qwen3-4b-instruct-2507-q4_k_m | 2.3 GiB | 4.6 | 5.0 | 4.5 | n/f |
| gemma-3n-e2b-it-q4_k_m | 2.8 GiB | 6.1 | 7.0 | 5.8 | 3.2 |
| qwen3-8b-q4_k_m | 4.7 GiB | 2.9 | n/f | 1.8 | n/f |

**Prompt processing, tok/s (~500-token prompt)**

| Model | Size | oneplus | poco | pixel | mi8 |
|---|---|---|---|---|---|
| qwen2.5-0.5b-instruct-q4_k_m | 0.5 GiB | 89.2 | 88.0 | 123.5 | 36.6 |
| gemma-3-1b-it-q4_k_m | 0.8 GiB | 44.5 | 45.2 | 62.5 | 15.1 |
| llama-3.2-1b-instruct-q4_k_m | 0.8 GiB | 59.2 | 59.0 | 98.4 | 13.0 |
| qwen3-1.7b-q4_k_m | 1.0 GiB | 47.9 | 39.3 | 59.5 | 8.4 |
| qwen2.5-1.5b-instruct-q4_k_m | 1.0 GiB | 51.9 | 42.3 | 67.8 | 8.9 |
| deepseek-r1-distill-qwen-1.5b-q4_k_m | 1.0 GiB | 47.3 | 42.0 | 67.5 | 8.9 |
| lfm2-2.6b-q4_k_m | 1.5 GiB | 23.6 | 23.6 | 28.3 | 4.9 |
| gemma-2-2b-it-abliterated-q4_k_m | 1.6 GiB | 24.2 | 26.4 | 30.7 | 5.8 |
| huggingfacetb_smollm3-3b-q4_k_m | 1.8 GiB | 17.0 | 19.7 | 19.7 | n/f |
| granite-4.0-h-micro-q4_k_m | 1.8 GiB | 13.8 | 16.5 | 21.9 | n/f |
| llama-3.2-3b-instruct-q4_k_m | 1.9 GiB | 16.3 | 19.5 | 24.0 | n/f |
| dolphin3.0-llama3.2-3b-q4_k_m | 1.9 GiB | 15.9 | 19.8 | 19.1 | n/f |
| gemma-3-4b-it-abliterated.q4_k_m | 2.3 GiB | 13.4 | 16.2 | 17.3 | n/f |
| gemma-3-4b-it-q4_k_m | 2.3 GiB | 13.7 | 16.1 | 14.8 | n/f |
| phi-4-mini-instruct-q4_k_m | 2.3 GiB | 14.3 | 15.9 | 18.2 | n/f |
| qwen3-4b-abliterated.q4_k_m | 2.3 GiB | 12.1 | 13.9 | 16.2 | n/f |
| qwen3-4b-instruct-2507-q4_k_m | 2.3 GiB | 11.7 | 12.6 | 12.9 | n/f |
| gemma-3n-e2b-it-q4_k_m | 2.8 GiB | 19.2 | 24.2 | 21.5 | 5.9 |
| qwen3-8b-q4_k_m | 4.7 GiB | 6.1 | n/f | 6.9 | n/f |

**Time to first token: cold → warm (same ~500-token prefix again), s**

| Model | Size | oneplus | poco | pixel | mi8 |
|---|---|---|---|---|---|
| qwen2.5-0.5b-instruct-q4_k_m | 0.5 GiB | 4.3 → 0.3 | 4.4 → 0.3 | 3.2 → 0.5 | 13.2 → 0.5 |
| gemma-3-1b-it-q4_k_m | 0.8 GiB | 10.2 → 8.9 | 8.3 → 8.6 | 6.1 → 9.1 | 29.6 → 25.3 |
| llama-3.2-1b-instruct-q4_k_m | 0.8 GiB | 6.5 → 0.4 | 7.7 → 0.4 | 4.0 → 1.7 | 33.2 → 1.3 |
| qwen3-1.7b-q4_k_m | 1.0 GiB | 8.1 → 0.6 | 10.0 → 0.8 | 8.8 → 0.8 | 55.7 → 2.6 |
| qwen2.5-1.5b-instruct-q4_k_m | 1.0 GiB | 7.4 → 0.5 | 9.1 → 0.5 | 5.8 → 4.4 | 56.0 → 1.8 |
| deepseek-r1-distill-qwen-1.5b-q4_k_m | 1.0 GiB | 8.1 → 0.4 | 9.1 → 0.4 | 5.7 → 3.3 | 52.3 → 1.6 |
| lfm2-2.6b-q4_k_m | 1.5 GiB | 17.7 → 19.9 | 18.9 → 16.8 | 17.6 → 17.4 | 104.5 → 80.8 |
| gemma-2-2b-it-abliterated-q4_k_m | 1.6 GiB | 16.4 → 16.3 | 18.6 → 14.3 | 16.5 → 16.2 | 86.6 → 64.2 |
| huggingfacetb_smollm3-3b-q4_k_m | 1.8 GiB | 43.9 → 1.3 | 37.2 → 1.2 | 31.3 → 1.5 | n/f |
| granite-4.0-h-micro-q4_k_m | 1.8 GiB | 35.8 → 28.9 | 29.8 → 23.5 | 23.3 → 27.2 | n/f |
| llama-3.2-3b-instruct-q4_k_m | 1.9 GiB | 29.5 → 1.1 | 25.2 → 1.1 | 22.9 → 1.3 | n/f |
| dolphin3.0-llama3.2-3b-q4_k_m | 1.9 GiB | 28.2 → 1.2 | 26.3 → 1.0 | 54.7 → 1.3 | n/f |
| gemma-3-4b-it-abliterated.q4_k_m | 2.3 GiB | 36.3 → 28.2 | 30.1 → 24.5 | 83.3 → 27.2 | n/f |
| gemma-3-4b-it-q4_k_m | 2.3 GiB | 38.5 → 28.1 | 33.6 → 23.0 | 58.2 → 28.5 | n/f |
| phi-4-mini-instruct-q4_k_m | 2.3 GiB | 32.7 → 1.1 | 31.7 → 1.0 | 28.8 → 1.1 | n/f |
| qwen3-4b-abliterated.q4_k_m | 2.3 GiB | 43.2 → 1.8 | 37.3 → 2.3 | 27.0 → 1.9 | n/f |
| qwen3-4b-instruct-2507-q4_k_m | 2.3 GiB | 43.2 → 1.5 | 38.0 → 1.8 | 40.1 → 9.0 | n/f |
| gemma-3n-e2b-it-q4_k_m | 2.8 GiB | 23.7 → 19.9 | 19.7 → 15.9 | 32.0 → 19.8 | 83.8 → 66.6 |
| qwen3-8b-q4_k_m | 4.7 GiB | 82.9 → 3.4 | n/f | 100.0 → 3.3 | n/f |

**Load time (first load includes the download to the phone), s**

| Model | Size | oneplus | poco | pixel | mi8 |
|---|---|---|---|---|---|
| qwen2.5-0.5b-instruct-q4_k_m | 0.5 GiB | 8 | 8 | 6 | 6 |
| gemma-3-1b-it-q4_k_m | 0.8 GiB | 6 | 34 | 32 | 12 |
| llama-3.2-1b-instruct-q4_k_m | 0.8 GiB | 36 | 34 | 32 | 36 |
| qwen3-1.7b-q4_k_m | 1.0 GiB | 42 | 46 | 42 | 42 |
| qwen2.5-1.5b-instruct-q4_k_m | 1.0 GiB | 44 | 42 | 42 | 12 |
| deepseek-r1-distill-qwen-1.5b-q4_k_m | 1.0 GiB | 12 | 44 | 42 | 44 |
| lfm2-2.6b-q4_k_m | 1.5 GiB | 60 | 60 | 60 | 52 |
| gemma-2-2b-it-abliterated-q4_k_m | 1.6 GiB | 66 | 62 | 64 | 58 |
| huggingfacetb_smollm3-3b-q4_k_m | 1.8 GiB | 66 | 74 | 68 | n/f |
| granite-4.0-h-micro-q4_k_m | 1.8 GiB | 66 | 74 | 68 | n/f |
| llama-3.2-3b-instruct-q4_k_m | 1.9 GiB | 74 | 80 | 66 | n/f |
| dolphin3.0-llama3.2-3b-q4_k_m | 1.9 GiB | 18 | 76 | 72 | n/f |
| gemma-3-4b-it-abliterated.q4_k_m | 2.3 GiB | 20 | 26 | 88 | n/f |
| gemma-3-4b-it-q4_k_m | 2.3 GiB | 82 | 88 | 84 | n/f |
| phi-4-mini-instruct-q4_k_m | 2.3 GiB | 86 | 88 | 82 | n/f |
| qwen3-4b-abliterated.q4_k_m | 2.3 GiB | 84 | 24 | 90 | n/f |
| qwen3-4b-instruct-2507-q4_k_m | 2.3 GiB | 20 | 26 | 28 | n/f |
| gemma-3n-e2b-it-q4_k_m | 2.8 GiB | 20 | 102 | 114 | 30 |
| qwen3-8b-q4_k_m | 4.7 GiB | 38 | n/f | 182 | n/f |

**What the numbers say**

- **Phones.** On the same model, the OnePlus, POCO and Pixel are close
  (within ~10 %); the Mi 8 is about half as fast. Only the OnePlus and the
  Pixel can hold the 8B model. The Pixel has the fastest prompt processing
  on small models (123 tok/s on the 0.5B).
- **The Pixel's numbers for 3B+ models are low and inconsistent**: two 4B
  models of the same size gave 4.5 and 2.8 tok/s, and the Qwen3-4B-Instruct
  measured 4.9 tok/s in a short benchmark the day before. It ran first and
  loaded models for over an hour; Tensor G3 is known to throttle. Treat its
  large-model figures as a lower bound and re-measure after it cools down.
- **Prompt cache by architecture.** The warm request should only process the
  new question. That works for Qwen, Llama, Phi, SmolLM and DeepSeek-R1
  (warm TTFT 0.3–1.8 s on the OnePlus). It does **not** work for Gemma 2/3,
  Gemma 3n, LFM2 and Granite 4.0-H: their warm TTFT is close to the cold one
  (Gemma 3n on the Mi 8: 84 s cold, 67 s warm). These use sliding-window
  attention or hybrid recurrent layers, for which llama.cpp re-processes the
  prompt; `--swa-full` may restore reuse for Gemma at a memory cost (not
  tested yet). In conversations and agent sessions these models are much
  slower than their tok/s suggest.
- **Size vs speed.** Generation speed falls roughly with the resident size
  (bandwidth-bound, see [effective bandwidth](#effective-bandwidth-and-performance-tiers)):
  ~25–29 tok/s for 0.5B, ~13–17 for 1–1.5B, ~6–7 for 3B, ~5 for 4B, ~3 for
  8B on the faster phones.
- **The 8B model is slow to read.** Qwen3-8B on the OnePlus processes
  prompts at 6.1 tok/s: 500 tokens take 83 s, an opencode build-agent prompt
  (~11.7k tokens) would take about half an hour. This is what makes a phone
  a slow Super Borg orchestrator.
- **DeepSeek-R1-Distill 1.5B returned empty answers** to the one-line
  question: it reasons even with thinking off and spends the token budget
  before answering. It is unsuitable for short answers and as a worker.
- **Load time** is dominated by the first download (2–3 min for 2–5 GB over
  USB 2.0); a model already on the phone loads in 6–40 s.
- Best picks from this run: **Llama 3.2 1B** for fast small tasks (16–17
  tok/s, warm 0.4 s), **Qwen3-1.7B** for a small model with tools on the
  Mi 8, **Qwen3-4B-Instruct** and **Phi-4-mini** for 4B work with a working
  cache, **Qwen3-8B** only as an orchestrator on the OnePlus.

## Super Borg and jobs: observed timings

Not a controlled benchmark: timings seen while building and using Super
Borg (ADR-020..022) on the four phones, useful to set expectations.

| What | Setup | Time |
|---|---|---|
| Chat, three-part request ("poem, translation, three facts") | orchestrator Qwen3-4B on the POCO, two workers | ~2 min |
| Same request | orchestrator Qwen3-8B on the OnePlus, three workers | ~6 min (most of it the orchestrator writing the answer) |
| Same request with thinking on | Qwen3-8B on the OnePlus | over 10 min; cut at the old 600 s total limit, which led to the first-token/idle limits of ADR-024 |
| One job step (orchestrator call) | Qwen3-8B on the OnePlus, prompt ~2–3k tokens | 5–10 min |
| A chapter written one at a time | worker gemma-3n on the Mi 8 | ~15 min per chapter (step + writing) |
| A 12-document story (plan, outline, chapters) | gateway assigns workers, three phones in parallel | ~70 min, 4 documents per phone |

Most of the time goes to the orchestrator reading its prompt on a phone.
An external orchestrator (ADR-029) removes that part; the writing time on
the phones stays.

## Semantic router classifier

One-token classification of `auto` requests (ADR-033), llama.cpp b11136,
measured with `TestRouterLive` (12 requests, 2 per default class, none of
them among the prompt's examples) and with the earlier two-class
easy/hard prompt (7 requests).

| Classifier | Prompt | Right | Per decision, prompt cached | First decision |
|---|---|---|---|---|
| Pixel 8 Pro, Qwen3-4B-Instruct-2507 | 6 default classes | 11 of 12 | 1.7–2.7 s | 17 s |
| Pixel 8 Pro, Qwen3-4B-Instruct-2507 | easy/hard | 7 of 7 | 1.4–1.8 s | 9 s |
| Mi 8, Gemma 3n E2B | easy/hard | 7 of 7 | 30–41 s | 30 s |
| Mac (Metal), Gemma 3 1B / Gemma 3n E2B / Llama 3.2 3B | easy/hard | 7 of 7 each | 0.05–0.25 s | |
| Mac (Metal), Llama 3.2 1B | easy/hard | 3–4 of 7 | 0.02 s | |

- The miss with six classes: "Plan a migration of our monolith to
  microservices, with rollback steps" (hard_reasoning) went to
  hard_writing with p = 0.70.
- Gemma 3/3n never reuse the cached prompt here: they use sliding-window
  attention, and llama-server can only roll back to a context checkpoint
  near the end of the previous prompt, which a different request
  invalidates (log: `erased invalidated context checkpoint`), so the Mi 8
  reprocesses ~250 tokens at ~6 tok/s every time. The same prefix with a
  different 5–9-token tail is reused (about 1 s), which is why it is not
  obvious in a quick test.
- Llama 3.2 1B often starts doing the request (first token a code fence)
  instead of answering a letter; the gateway treats answers with less
  than 0.5 on the class letters as a fallback.
- End to end on the cluster (classifier `node/pixel`, 2026-10-10): six
  requests, one per class, all classified right (p = 1.0) and served by
  their targets (Mi 8, `pool/translate`, `pool/writer`, `pool/fast`,
  `pool/code`, `pool/think`); 17.5 s for the first, 1.8–2.2 s for the
  rest.

## Big Brain: one model across phones

Measured on 2026-10-16 through Big Brain pools (ADR-034) on the production
cluster, llama.cpp b11136: the phones of the
[four-phone table](#multi-model-benchmark-four-phones) plus **mi9**
(Xiaomi MI 9, Snapdragon 855, MIUI 12.5 / Android 11, 5.4 GiB).
The head runs on the controller's VM; the phones are reached over USB 2.0
(`adb forward`, round trip p50 2.6 ms, p90 3.1 ms).

**Method.** A script sets the pool through the admin API
(`PUT /admin/pools/brain`), waits for `ready`, then sends straight to the
head two requests with a 34–38-token prompt and 128 generated tokens, one
with a ~455-token prompt and 32 tokens (prompt speed), and one 32-token
request through the gateway as `pool/brain` (served by `bb:brain`, same
speed in every run). `cache_prompt` off, temperature 0.7, thinking off,
context 4096, q8_0 KV cache, flash attention. Speeds are llama.cpp's
`timings`; **load** is head start to `/health` 200. Threads per phone come
from the agent's `rpc` policy (every core but the little cluster: pixel 5,
oneplus 4, poco 4, mi9 4, mi8 4); `-ts` follows each phone's free RAM minus
900 MiB. Raw records: one JSON line per run (script and data in the PR).

| Model | File | Phones | Load | Generation tok/s | Prompt tok/s (short / 455 tokens) | RAM left free per phone, GB |
|---|---|---|---|---|---|---|
| Qwen3-30B-A3B-Instruct-2507 UD-Q3_K_XL (MoE, 3B active) | 13.8 GB | pixel, oneplus | 6.6 min | **2.57** | 10.6 / 10.8 | 1.5, 1.3 |
| ″ | ″ | pixel, oneplus, poco | 4.0 min ¹ | 2.24 | 10.2 / 10.6 | 3.1, 2.9, 2.1 |
| ″ | ″ | pixel, oneplus, mi8 | 4.6 min ¹ | 2.09 | 9.3 / 9.6 | 2.5, 2.6, 1.5 |
| ″ | ″ | pixel, oneplus, poco, mi9 | 3.7 min ¹ | 1.96 | 9.9 / 10.4 | 3.6, 3.8, 2.2, 2.1 |
| ″ | ″ | all five | 10.7 min | 1.66 | 8.6 / 9.5 | 4.1, 4.0, 2.9, 2.0, 2.1 |
| Qwen3-32B Q4_K_M (dense) | 19.8 GB | pixel, oneplus, poco, mi9 | 11.8 min | 0.89, then 0.29–0.32 ² | 1.6 / 1.3 | 1.4, 2.1, 1.2, **1.0** |
| ″ | ″ | all five | 11.8 min | **0.75** | 1.45 / 1.16 | 2.3, 2.6, 1.6, 1.3, 1.3 |
| Llama-3.3-70B-Instruct UD-IQ2_XXS (dense, 2-bit) | 19.4 GB | all five | 11.8 min | 0.21–0.30 | 0.30–0.34 / — ³ | 2.1, 2.2, 1.5, 1.2, **0.8** ⁴ |
| gpt-oss-20b MXFP4 (MoE, 32 experts of 2.4B, OpenAI) | 12.1 GB | pixel, oneplus | 9.2 min | **2.60–2.80** | 10.9–11.6 / 12.2 ⁵ | 2.6, 2.5 |
| Mistral-Small-3.2-24B-Instruct-2506 Q4_K_M (dense) | 14.3 GB | pixel, oneplus, poco | 16.0 min | 0.46–1.15 ⁶ | 1.9–2.0 / 1.8 ⁷ | 2.5, 2.9, 1.7 |
| Gemma-3-27B-it Q4_K_M (dense) | 16.5 GB | pixel, oneplus, poco | 10.5 min | 0.27–1.01 ⁶ | 1.0–1.7 / 1.5 | 1.9, 1.9, **0.7** |

¹ The phones kept the tensors of the previous run in their RPC cache
(`rpc-cache/`), so only the moved share crossed USB.
² The first 128-token run gave 0.89 tok/s; the next ones 0.29–0.32. The
MI 9 was left with under 1 GB free, and Android reclaiming memory on it is
the likely cause: one slow phone slows every token.
³ The ~470-token prompt did not finish within the script's 30 min limit
(about 26 min of prompt processing alone); speeds from the head's log.
⁴ Measured at the end of the series; the Mi 8 had no swap left.
⁵ The last three rows were measured the same evening with the same
script, after the series above (`tests/bigbrain/series.sh`, second part).
The long prompt is 513 tokens with gpt-oss's template.
⁶ Range over the self-test, the two 128-token runs, the long run and the
gateway run, which varied from run to run. At the end the OnePlus was at
80 °C and the OnePlus and POCO were flagged HOT (thermal throttling); with
Gemma the POCO also had only 0.7 GB free.
⁷ This GGUF's chat template adds a long default system prompt: the short
question became 582 tokens and the long one 1003, so every request spent
about 5 min on its prompt before the first token.

Before ADR-034, by hand (same model and phones, 2026-10-15): generation
1.8 tok/s with every core on both phones against 2.5 tok/s with the big
cores only (the reason for the `rpc` thread policy); first load 8 min 22 s,
a reload from the RPC cache 2 min 25 s; the head used 31 MB of RAM.

**What it shows**

- **A model no phone can hold runs.** 12–20 GB models on phones with 5–12
  GB of RAM each, served as one OpenAI model through `pool/<name>`.
- **Any architecture.** Qwen3, Qwen3 MoE, Llama, gpt-oss, Mistral and
  Gemma 3 all ran through RPC without changes. gpt-oss-20b is the fastest
  large model measured: 2.6–2.8 tok/s on two phones, steady in every run.
- **More phones do not make it faster.** Generation visits the phones one
  after the other for every token, so each phone adds its compute time and
  a USB round trip, and the slowest phone sets the pace: the same 30B model
  drops from 2.57 tok/s on two phones to 2.24 on three, 1.96 on four and
  1.66 on five, and a slow third phone costs more than a fast one (2.09
  tok/s with the Mi 8 against 2.24 with the POCO). Add phones only to fit
  a bigger model, and prefer few, large phones.
- **Active parameters set the speed.** The 30B mixture-of-experts model
  (3B active per token) is 2–3× faster than the dense 32B on the same
  phones, and the dense 70B at 2 bits crawls at 0.2–0.3 tok/s. Prompt
  processing differs even more (~10 tok/s MoE, ~1.3 dense 32B, ~0.3 70B):
  a dense model on phones is for short prompts only, and a 70B is a
  demonstration that it runs, not a tool.
- **Loading is bound by USB 2.0 through one host**: 7–12 min for 14–20 GB.
  The RPC cache on each phone's flash cuts reloads of the same model.
- **Memory**: the fit rule (model × 1.05 within free RAM minus 900 MiB per
  phone) never let Android kill anything, but on the 5–6 GiB phones (MI 9,
  Mi 8) it left about 1 GB free, and a phone that short of memory slowed
  the whole model (note ²). A larger reserve for small phones, or a share
  capped by their total RAM, is the next improvement.
- **Bugs found by running it** (fixed in the same branch): probing
  ggml-rpc-server on every heartbeat blocked heartbeats once the head was
  connected (it serves one client at a time); loading delays heartbeats so
  much that phones turn SUSPECT, which must not stop a running head; and on
  MIUI 12.5 pcprov recorded setsid's pid instead of the agent's and kept
  starting new agents.

## Speculative decoding

Speculative decoding lets a cheap drafter propose several tokens that the
big model checks in one forward pass; the output is the same as without it
(greedy) or has the same distribution (sampling) [1][2]. The drafter is a
small model with the same tokenizer [1][2], or n-grams taken from the
context, as in prompt lookup decoding [3]. llama.cpp implements both in
`llama-server` (`--spec-type`) [4]. ADR-036 has the design.

Setup: llama.cpp b11136, temperature 0 unless noted, 256 tokens, prompt
cache off, Qwen3 thinking off. Prompts: write a Python function (code), a
JSON object (structured), a paragraph of prose, an English to Polish
translation (translation), and a Go function with one change asked for
(edit). Speed is the median generation tok/s. Raw data:
`~/spec/*.jsonl` on the stage host.

### On one phone: a draft model costs more than it saves

Pixel 8 Pro, qwen3-4b-instruct-2507 Q4_K_M, 9 threads, 2026-11-21.

| Drafter | Code tok/s | Accepted | vs no draft | RAM (RssAnon) |
|---|---|---|---|---|
| none | 4.92 | – | 1.00x | 1.2 GB |
| qwen3-0.6b, up to 4 tokens | 2.20 | 61% | 0.45x | 2.2 GB |
| qwen3-0.6b, up to 8 tokens, 3 threads | 2.14 | 49% | 0.43x | 2.2 GB |
| qwen3-0.6b, up to 4 tokens, p-min 0.6 | 2.07 | 78% | 0.42x | 2.2 GB |

Without a draft the other prompts ran at 5.03 (structured), 4.22 (prose)
and 3.21 tok/s (translation). Most drafted tokens are accepted, yet speed
halves: on a phone the drafter and the big model share the same few fast
cores and the memory bandwidth, so drafting is not cheap relative to
verifying. The draft also costs about 1 GB of RAM.

### On one phone: n-gram drafting does not help cold requests

Same phone and model, 2026-11-22. The first number is the median of three
identical requests; in brackets the first, cold one.

| Mode | Edit | Code | Structured | Translation |
|---|---|---|---|---|
| none | 3.24 | 3.16 | 2.68 | 3.05 |
| `ngram-mod` | 7.34 [3.44], 91% | 8.03 [3.10], 99% | 3.20, 40% | 3.41, 50% |
| `ngram-mod`, n-min 8, n-max 16, n-match 12 | 4.60 [3.51], 78% | 5.11 [2.57], 68% | 3.55 [2.57], 49% | – |
| `ngram-simple` | 3.17, 41% | 2.74, 38% | 2.43, 5% | 2.64, no drafts |
| `ngram-map-k` | 3.09, 50% | 2.91, 38% | 2.38, 4% | 2.71, no drafts |

`ngram-mod` keeps its hash pool between requests [4], so the second and
third identical request replay the first one's output: those 2.3–2.5x are
an artefact of repeating the prompt. The cold requests run at the
baseline speed. `ngram-simple` and `ngram-map-k` are 5–13% slower
everywhere. The phone stayed at 39–41 °C, but even so the baseline
drifted from 3.9 to 2.4 tok/s over the run, so compare within a row.

Conclusion for phones: no speculative decoding on a single phone. ADR-036
therefore runs the drafter on the Big Brain head, on the host's CPU, where
it does not compete with the phones.

### Big Brain: draft on the host

qwen3-30b-a3b-2507 UD-Q3_K_XL on Pixel 8 Pro, OnePlus 10 Pro and POCO F3,
head on the stage VM (4 x86 cores), draft qwen3-0.6b Q4_K_M on 2 host
threads, 2026-11-22. One run per cell, each with its own prompt variant (an
n-gram pool cannot replay an earlier answer); every run logs each phone's
swap-ins. Speed in tok/s, acceptance in brackets, speed-up below.

| Mode | Code t0 | Code t0.7 | JSON t0 | JSON t0.7 | Prose t0 | Prose t0.7 | Translation t0 | Translation t0.7 |
|---|---|---|---|---|---|---|---|---|
| off | 2.16 | 2.15 | 2.17 | 2.15 | 2.10 | 2.12 | 2.13 | 2.12 |
| draft, `spec_max` 4 | 3.02 (64%) **1.40x** | 2.55 (50%) **1.19x** | 3.28 (70%) **1.51x** | 3.69 (82%) **1.72x** | 1.50 (19%) 0.71x | 0.82 (19%) 0.39x | 0.42 (24%) 0.20x | 0.44 (25%) 0.21x |
| draft, `spec_max` 8 | 2.63 (47%) 1.22x | 1.92 (31%) 0.89x | 2.98 (55%) 1.37x | 3.58 (67%) 1.67x | 1.02 (10%) 0.49x | 0.95 (9%) 0.45x | 0.41 (14%) 0.19x | 0.35 (11%) 0.17x |
| draft, `spec_max` 16 | 1.96 (31%) 0.91x | 0.79 (16%) 0.37x | 1.22 (45%) 0.56x | 1.46 (51%) 0.68x | 0.28 (5%) 0.13x | 0.26 (4%) 0.12x | 0.31 (7%) 0.15x | 0.28 (5%) 0.13x |
| `ngram-mod`, 8 | 2.13 | 2.13 | 2.12 | 2.13 | 2.10 | 2.08 | 2.08 | 2.10 |

| Mode | Head RSS on the host |
|---|---|
| off | ~40 MB |
| ngram | ~54 MB |
| draft | ~1.15 GB |

- Code and JSON gain 1.2–1.7x at `spec_max` 4, which became the default.
  Larger windows lose: more drafted tokens are rejected.
- Prose and translation lose 2.5–5x. A rejected draft is much more
  expensive here than a dense model would suggest. Our reading, not
  tested: a verify batch of several tokens routes to many more experts of
  this MoE model than one token does, so the phones read far more weights
  per round.
- `ngram-mod` drafted almost nothing on these fresh prompts and ran at the
  baseline.
- qwen3-32b Q4_K_M did not fit the three phones (20.8 GB needed, 19.3 GB
  free), so there is no dense-model row.

Speculation therefore stays off by default (ADR-036); turn it on for a
pool that serves code or structured output.

**At the memory limit.** The same model on only the Pixel and the OnePlus
first fits (14.5 GB needed, 15.1 GB free), but the OnePlus then swaps 1–2.5
GB of its ggml-rpc-server's weights. A request starts at 2.4 tok/s and
drops to 0.26 tok/s, ten times slower, as soon as pages are swapped back in
(up to 245 swap-ins per second). Every draft/ngram number from that setup
was noise, so the series above uses three phones; the two-phone runs are
kept in `~/spec/bigbrain-spec-2026-11-22.2phone-atlimit.jsonl`.

Sources:
1. Y. Leviathan, M. Kalman, Y. Matias, *Fast Inference from Transformers
   via Speculative Decoding*, ICML 2023,
   [arXiv:2211.17192](https://arxiv.org/abs/2211.17192).
2. C. Chen et al., *Accelerating Large Language Model Decoding with
   Speculative Sampling*, 2023,
   [arXiv:2302.01318](https://arxiv.org/abs/2302.01318).
3. A. Saxena, *Prompt Lookup Decoding*, 2023,
   [github.com/apoorvumang/prompt-lookup-decoding](https://github.com/apoorvumang/prompt-lookup-decoding).
4. llama.cpp, *Speculative decoding* (b11136),
   [docs/speculative.md](https://github.com/ggml-org/llama.cpp/blob/b11136/docs/speculative.md).

## prima.cpp vs RPC

The same Big Brain pool on both backends (ADR-037). qwen2.5-14b-instruct
Q4_K_M (dense, 48 layers, 9.0 GB), head on the stage VM. Phones: Pixel 8 Pro
and OnePlus 10 Pro, then POCO F3 as a third. 2026-11-22. One streamed
request per cell, 256 tokens at most, each prompt at temperature 0 and then
0.7. The second request hits the prompt cache, so only the t0 runs show a
cold prefill. Raw data is in `~/spec/prima-vs-rpc-2026-11-22.jsonl` on the
stage VM.

Generation speed, tok/s:

| Backend, phones | Code t0 | Code t0.7 | JSON t0 | JSON t0.7 | Prose t0 | Prose t0.7 | Translation t0 | Translation t0.7 |
|---|---|---|---|---|---|---|---|---|
| RPC, 2 | 0.36 | 0.40 | 0.36 | 0.41 | 0.41 | 0.37 | 0.39 | 0.36 |
| prima, 2 | 0.88 | 0.97 | 1.06 | 0.92 | 1.06 | 0.98 | 1.03 | 1.07 |
| RPC, 3 | 1.47¹ | 0.62 | 0.43 | 0.42 | 0.43 | 0.45 | 0.45 | 0.44 |
| prima, 3 | 0.90 | 1.13 | 1.22 | 1.27 | 1.24 | 1.29 | 1.21 | 1.34 |
| prima, 3, loopback build | 1.37 | 1.29 | 1.37 | 1.32 | 1.31 | 1.36 | 1.21 | 1.22 |

¹ An outlier we cannot explain; the other seven RPC runs on 3 phones
stay between 0.42 and 0.62.

Time to first token, cold (t0), s:

| Backend, phones | Code | JSON | Prose | Translation |
|---|---|---|---|---|
| RPC, 2 | 56.9 | 22.2 | 15.0 | 17.9 |
| prima, 2 | 9.0 | 11.4 | 7.4 | 12.4 |
| RPC, 3 | 18.8 | 14.4 | 11.5 | 16.1 |
| prima, 3 | 13.8 | 10.0 | 8.1 | 12.6 |

With the prompt cached (t0.7), prima answers in 2.2–2.7 s and RPC in
3.9–7.7 s.

Memory at the end of each series (GB; `/proc` of the worker process and
`MemAvailable` of the phone; nothing swapped in any run):

| Backend, phones | Phone | RssAnon | RssFile | MemAvailable | Head RSS |
|---|---|---|---|---|---|
| RPC, 2 | Pixel / OnePlus | 4.40 / 4.39 | 0 / 0 | 3.93 / 3.50 | 0.48 |
| prima, 2 | Pixel / OnePlus | 0.47 / 0.45 | 3.86 / 3.69 | 8.13 / 7.49 | 0.98 |
| RPC, 3 | Pixel / OnePlus / POCO | 3.40 / 3.19 / 2.21 | 0 / 0 / 0 | 4.92 / 4.74 / 2.61 | 0.40 |
| prima, 3 | Pixel / OnePlus / POCO | 0.39 / 0.37 / 0.23 | 3.07 / 2.84 / 1.65 | 8.23 / 7.47 / 4.68 | 0.94 |

Time until the pool reported ready:

| Change | s |
|---|---|
| prima, 3 phones, POCO downloading the whole GGUF first | 525 |
| prima, 3 phones, file already on every phone | 15 |
| RPC, 3 phones (head pushes each phone's tensors) | 1038 |
| prima → RPC switch, same phones | 150 |

- prima.cpp generated 2.5–3x faster than RPC on this dense model and
  started cold prefills sooner. In RPC the head drives every phone call by
  call, one after another. In the prima ring each phone runs its own layers
  and passes only the activations on.
- On a phone, prima keeps its weights as mmapped file pages, not anonymous
  memory, so Android can drop and re-read them instead of swapping. It
  reports about twice the `MemAvailable` of RPC. The cost is flash: every
  phone stores the whole 9 GB file.
- The prima head uses about 1 GB of host RAM against 0.4–0.5 GB for RPC.
- A third phone helps prima (1.0 → 1.3 tok/s) and barely changes RPC.
- With the 127.0.0.1-only build the ring is as fast as before, and
  switching prima → RPC works without restarting the controller. The
  first, unpatched attempt failed: llama-server could not bind a port the
  killed prima head left in TIME_WAIT. The controller now skips such ports.
- prima.cpp runs only `llama` and `qwen2` models, and its server returns no
  `timings`. For Qwen3 MoE and gpt-oss, RPC stays the only backend. Use
  `backend=prima` for dense Qwen2.5 and Llama models.

## GPU and NPU (Snapdragon build)

2026-12-12, ADR-038. Build `make llama-snapdragon` at llama.cpp b11136
(`armv8.2-a+fp16`), model Llama-3.2-1B-Instruct Q4_0, `-t 4 -c 2048 -np 1`,
a 500-token prompt and 64 generated tokens, second of two runs. CPU is the
cluster's musl build (best variant per phone). The phones kept serving
their own model meanwhile, so absolute numbers are lower than on idle
phones; compare within a row.

| Phone | SoC / GPU / Hexagon | `--list-devices` | CPU prompt / gen tok/s | GPU prompt / gen tok/s |
|---|---|---|---|---|
| OnePlus 10T (NE2213) | SM8450 / Adreno 730 / v69 | GPUOpenCL; HTP "v69 under supported range" | 106.6 / 13.7 | 107.1 / 14.7 |
| POCO F3 | SM8250 / Adreno 650 / v66 | does not start: driver lacks `clCreateBufferWithProperties` (OpenCL 3.0) | – | – |
| MI 9 | SM8150 / Adreno 640 / v66 | same | – | – |
| MI 8 | SDM845 / Adreno 630 / v65 | same | – | – |
| Pixel 8 Pro | Tensor G3 / Mali-G715 / – | no devices (llama.cpp OpenCL supports Adreno and Intel only) | – | – |

The same OnePlus serving its production model, qwen3-8b Q4_K_M, switched
with `pbctl accel b82175b7 gpu|cpu` on a cleaned cluster (no stray servers
on the phone, nothing else in flight; SoC 46-48 °C). Three requests through
the gateway to `node/oneplus`, each a 697-token prompt and 128 generated
tokens; the three runs agree within 2% except where a range is given. The
agent sizes the run itself (ADR-012), so the context and KV cache differ:

| qwen3-8b Q4_K_M on the 8 Gen 1 | context, KV cache | prompt tok/s | gen tok/s |
|---|---|---|---|
| CPU (musl, armv8.2-a+dotprod+fp16) | 16k, q8_0 + flash attention | 6.8-7.8 | 3.4 |
| GPU, before the fixes below | 16k, q8_0 (flash attention unsupported, off) | 15.5 | 1.9 |
| GPU (`--load-mode none`, f16 KV, 1 GiB headroom) | 8k, f16 | 10.2 | 2.8 |

The first measurement in this section, from the agent's 92-token self-test
(CPU 8.50 / 3.41, GPU 23.16 / 4.78 tok/s), did not hold up with a longer
prompt and is replaced by the table above.

Conclusions: in this cluster only the 8 Gen 1 can use the GPU, and it is
not a clear win. With a 1B Q4_0 model it is about as fast as its CPU; with
qwen3-8b Q4_K_M it processes prompts about 1.4x faster but generates about
17% slower, so for chat the CPU stays the better choice (the OnePlus runs
on the CPU). The GPU also needs more RAM than the CPU for the same model:
three problems found while measuring were fixed in the agent:

- After a switch to the GPU the agent could not size any other run of the
  model (the CPU included): the weights sit in driver buffers that neither
  the server's RssAnon nor MemAvailable shows. It now counts the planned
  estimate for a GPU/NPU server.
- With mmap the mapped file and the GPU copy of the weights are both
  resident while the model loads; an 8B model with a 16k f16 cache thrashed
  the phone and timed out. GPU/NPU runs now load with `--load-mode none`.
- The estimate left nothing for the driver (6 MB free with a 16k f16
  cache), and a q8_0 cache is slow on the GPU without flash attention.
  GPU/NPU runs now keep 1 GiB free and an f16 cache, giving up context.

The Adreno 6xx phones' vendor OpenCL is too old for llama.cpp's OpenCL
backend, so the agent offers them "CPU only". The NPU needs Hexagon v73+
(8 Gen 2 and newer); none of these phones has it, so the NPU path is
untested here.

## Memory: what Android leaves free

| Phone | Used by Android and apps | Source |
|---|---|---|
| phone-low (2 GiB) | ~0.65 GiB, leaving ~1.35 GiB for inference | emulator run; the agent's `MemoryBudget` (ADR-011/012) |
| phone-mid (3 GiB) | ~0.65 GiB | agent's `MemoryBudget` |
| Mi 8 (5.5 GiB) | ~2.4 GiB | agent's `MemoryBudget` |

The catalog's class heuristic assumes a flat 2 GiB; placement uses the
node's reported budget once it has one (ADR-011 update).

On phone-low a 0.5B Q4 model fits and 1.5B Q4 is tight.

## Other small measurements

| What | Result |
|---|---|
| Synthetic CPU benchmark (`synthetic-go-v0`) | Mi 8 7.4 GFLOPS vs phone-low 8.6, although the Mi 8 generates ~12 tok/s against 74. This is why routing uses the llama.cpp self-test (ADR-010). |
| First push of a 0.5 GB model over USB 2.0 | ~30 s; later runs skip it when the file size matches |
| e2e test duration | ~1–2 min (`make e2e`) |
