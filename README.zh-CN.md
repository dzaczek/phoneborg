<p align="center">
  <img src="assets/diagrams/wordmark.png" alt="PhoneBorg 横幅：「抵抗是徒劳的。你的 Android 将被同化。」四部屏幕上显示着集体网格的手机，以及第五部仍在被同化的手机，挂在一条 USB 总线上，连接到一个标有「the collective: host, one endpoint」的立方体。一台电视盒子通过一条标有「network adb」的虚线加入立方体，远处角落里一台若隐若现的厨房电器上标着「scanning…」" width="820">
</p>

<p align="center"><a href="README.md">English</a> · <a href="README.ja.md">日本語</a> · <b>简体中文</b> · <a href="README.pl.md">Polski</a></p>

<p align="center">
  <a href="https://github.com/dzaczek/phoneborg/actions/workflows/ci.yml"><img src="https://github.com/dzaczek/phoneborg/actions/workflows/ci.yml/badge.svg" alt="CI"></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-Apache%202.0-blue" alt="许可证：Apache 2.0"></a>
  <img src="https://img.shields.io/badge/go-1.25-00ADD8" alt="Go 1.25">
  <img src="https://img.shields.io/badge/status-proof%20of%20concept-orange" alt="状态：概念验证">
  <a href="docs/BENCHMARKS.md"><img src="https://img.shields.io/badge/benchmarks-measured%20on%20real%20phones-3C8D5A" alt="基准测试"></a>
</p>

<p align="center">
  <img src="assets/demo.gif" alt="终端演示：pbctl nodes 列出五部处于 ACTIVE 状态的手机及其模型和 tok/s，一部手机响应一次流式聊天补全请求，pbctl pools 列出 spread、affinity、Super Borg 和 Big Brain 池" width="820">
</p>

> 本中文版仅供参考，内容以英文版 [README.md](README.md) 为准。docs/ 中的详细文档仅有英文版。

**把抽屉里一堆旧 Android 手机和电视盒子，变成一个 AI 推理集群。**

> *我们是 PhoneBorg。你的手机将被纳入集体。它们的
> token 将成为我们的一部分。*

## 概述

通过 USB 把手机接到一台 Linux 或 macOS 主机上。Android 电视盒子没有 USB
设备端口，则通过网络 adb 加入（[新纪元：电视盒子](#a-new-era-tv-boxes)）。
PhoneBorg 通过 adb 在每部手机上安装一个小型节点代理；手机会自行跑基准测试、加入
集群，并用 [llama.cpp](https://github.com/ggml-org/llama.cpp) 提供 GGUF 模型服务。
客户端只需与**一个 OpenAI 兼容端点**通信。控制器决定哪部手机提供哪个模型，
把每个请求路由到某部手机，在某部手机卡死时进行故障转移，并把所有数据
导出到 Prometheus 和 Grafana。

[![PhoneBorg 概览：API 客户端和运维人员调用 :18080 上的控制器（Ollama 应用调用 :11434）。控制器是一个 Go 进程，包含网关、注册表、目录与放置、管理 API 和 Web 面板、Big Brain 头节点以及 /metrics。pcprov 监视 USB 热插拔并扫描局域网（pcprov -scan），通过 adb 服务器配置手机和电视盒子。请求经 adb forward 到达每部手机的 llama-server（:18090）；手机经 adb reverse :18080 注册、发送心跳并下载模型。电视盒子通过局域网 :5555 上的网络 adb 加入。Prometheus 每 5 秒抓取一次 /metrics，Grafana 展示三个仪表盘。](assets/diagrams/overview-pipeline.png)](assets/diagrams/src/overview-pipeline.svg)

> **状态：概念验证（proof of concept）。** 它已在一个由五部手机组成的生产集群
> 和模拟手机上端到端运行。API、指标和文件布局都还会变化。v0 中部分 API
> 没有身份验证：不要把它暴露给不受信任的网络。

## 目录

- [集群模式](#cluster-modes)
- [每个请求一部手机](#one-phone-per-request)
- [池与 Super Borg](#pools-and-super-borg)
- [作业与智能体](#jobs-and-agents)
- [Big Brain](#big-brain)
- [新纪元：电视盒子](#a-new-era-tv-boxes)
- [模型基准测试（MMB）](#model-benchmark-mmb)
- [平台功能](#platform-features)
- [快速开始](#quick-start)
- [管理集群](#managing-the-cluster)
- [文档](#documentation)
- [仓库结构](#repository-layout)
- [相关工作](#related-work)

<a id="cluster-modes"></a>

## 集群模式

[![集群模式：API 客户端、通过 MCP 接入的智能体和后台作业都调用同一个网关。每个请求中的模型选择器决定模式：单部手机（模型 ID、auto、node/alias）、语义路由器（带分类器手机的 auto）、池（pool/name，每个请求一部手机，并行）、Super Borg（一部编排器手机把任务并行委派给工作手机）和 Big Brain（主机上的头节点驱动多部手机，每部手机持有一部分层）。所有模式共享同一批五部手机。](assets/diagrams/modes-map.png)](assets/diagrams/src/modes-map.svg)

同一批手机可以同时以多种模式工作：有的提供 `auto` 服务，有的组成池，
还有的成为 Super Borg 或 Big Brain。除标注 *emulated*（模拟）的以外，所有数字都是
在真实硬件上测得的；测试环境和方法见
[BENCHMARKS.md](docs/BENCHMARKS.md)（英文），优缺点见
[CONCEPTS.md](docs/CONCEPTS.md#modes-at-a-glance)。

| 模式 | 请求中的 `model` | 手机做什么 | 主要结果 |
|---|---|---|---|
| [每个请求一部手机](docs/CONCEPTS.md#1-a-model-auto-or-a-phone) | 模型 ID、`auto`、`node/<alias>` | 网关挑选一部手机 | 29 tok/s（0.5B），约 5 tok/s（4B） |
| [语义路由器](docs/OPERATIONS.md#semantic-router-experimental) | `auto` | 一部手机把请求归入某个类别 | 12 次中 11 次分类正确，每次约 2 秒 |
| [池](docs/CONCEPTS.md#2-pools) | `pool/<name>` | 同时处理多个请求，每个请求一部手机 | 3 个任务 9.9 秒，单部手机需 23.8 秒 |
| [Super Borg](docs/CONCEPTS.md#3-super-borg-pool-with-a-phone-as-orchestrator) | `pool/<name>`（`superborg`） | 编排器把一个请求拆分到多部手机上 | 一个三部分的请求约 2 分钟 |
| [作业](docs/CONCEPTS.md#5-jobs) | `pbctl jobs` | 在后台执行长时间的多步骤工作 | 3 部手机约 70 分钟完成 12 份文档 |
| [智能体 + MCP](docs/CONCEPTS.md#6-an-agent-drives-the-cluster-opencode--mcp) | `pbctl mcp`、opencode | 强模型负责规划，手机处理各个部分 | 同池和作业 |
| [模型基准测试](docs/CONCEPTS.md#7-benchmarks-to-choose-models-and-phones) | `pbctl mmb` | 每部手机测量所有放得下的模型 | 65 个结果，19 个模型，4 部手机 |
| [Big Brain](docs/CONCEPTS.md#8-big-brain-one-large-model-across-phones) | `pool/<name>`（`bigbrain`） | 多部手机共同承载**一个**任何单部手机都放不下的模型 | gpt-oss-20b 达 2.8 tok/s，30B MoE 达 2.57 |

除 Big Brain 外，所有模式都是让集群用单部手机放得下的模型**同时做更多事**。
Big Brain 则运行**更大的模型**，一次只处理一个请求，并且会把它占用的手机
从其他模式中撤出。

生产集群：Pixel 8 Pro（12 GB）、OnePlus 10 Pro（12 GB）、POCO F3（8 GB）、Xiaomi Mi 8（6 GB）、Xiaomi MI 9（6 GB）。

<a id="one-phone-per-request"></a>

## 每个请求一部手机

[![一个请求的生命周期：auth 检查 API 密钥或访问模式；从 auto、模型 ID、node/alias 或 pool/name 解析出模型；可选的语义路由器对 auto 请求进行分类；候选者是处于 ACTIVE、已就绪、未被排空且上下文放得下的手机；选择器让同一会话留在同一部手机上（亲和性，固定 30 分钟），在进行中的请求多出 2 个时溢出到其他手机，并避开 75 °C 的手机；网关转发并流式返回。早期拒绝为 401/403、404 和 400。在首字节之前失败的手机会冷却 30 秒，请求在别处重试一次，否则返回 502 backends_failed 或 503 busy。](assets/diagrams/gateway-routing.png)](assets/diagrams/src/gateway-routing.svg)

网关把每个请求发给最空闲、温度最低的手机。一个会话会留在持有其提示缓存的
手机上，手机卡死时网关会进行故障转移。启用[语义路由器](docs/OPERATIONS.md#semantic-router-experimental)（英文）
后，会先由一部手机把每个 `auto` 请求归入某个类别（简单聊天、编程、推理……），
网关再把它发给该类别对应的池或手机。

| 测量项 | 结果 |
|---|---|
| 生成速度，OnePlus 10 Pro：0.5B / 1.5B / 4B / 8B（Q4_K_M） | 29.0 / 13.3 / 4.6 / 2.9 tok/s |
| opencode，新会话与后续轮次（会话亲和性，*emulated*） | 115 秒 vs 3 秒 |
| 负载下让一部手机卡死（*emulated*） | 1138 个请求中 0 个失败 |
| 语义路由器，Pixel 8 Pro，Qwen3-4B，6 个类别 | 12 次中 11 次正确，每次决策 1.7–2.7 秒 |

更多（英文）：[Mi 8 上的模型](docs/BENCHMARKS.md#models-on-the-mi-8)、
[故障转移](docs/BENCHMARKS.md#failover-under-load)、
[亲和性与提示缓存](docs/BENCHMARKS.md#session-affinity-and-the-prompt-cache)、
[路由分类器](docs/BENCHMARKS.md#semantic-router-classifier)。

<a id="pools-and-super-borg"></a>

## 池与 Super Borg

[![Super Borg：客户端向 pool/name 发送一个 routing=superborg 的聊天请求。网关把它交给一部编排器手机（依次按带 tools 标签的模型、模型大小、速度挑选），该手机获得一个 delegate 工具。被委派的任务在工作手机上并行运行（max_tokens 512，结果最多 3000 字节，重试一次），并以工具消息的形式返回。最多两轮委派之后，最后一轮不带工具，必须给出回答；进度以 reasoning_content 形式流式输出。外部编排器也可以担任编排器角色。](assets/diagrams/superborg-delegate.png)](assets/diagrams/src/superborg-delegate.svg)

**池**是一组有名字的手机，可按别名、模型、类别或速度选择。使用 `spread`
路由时，并行的请求各自获得一部手机。**Super Borg** 池则像单个模型一样作答：
它的编排器把请求拆分成子任务，其他手机并行处理这些子任务。编排器可以是一部手机，
也可以是外部的桌面机或 API 模型。

```sh
pbctl pools set fast nodes=pixel,poco,mi8                          # pool/fast: one phone per request
pbctl pools set writer routing=superborg nodes=oneplus,poco,pixel   # pool/writer: one answer from many phones
```

| 请求 | 配置 | 耗时 |
|---|---|---|
| 三个不使用工具的智能体任务并行 | `pool/fast` vs 在 `node/mi8` 上排队 | 9.9 秒 vs 23.8 秒 |
| 三部分请求（一首诗、一段翻译、三个事实） | Super Borg，POCO 上的 Qwen3-4B 作为编排器，2 个工作节点 | 约 2 分钟 |

详情（英文）：[池](docs/CONCEPTS.md#2-pools)、
[Super Borg](docs/CONCEPTS.md#3-super-borg-pool-with-a-phone-as-orchestrator)、
[外部编排器](docs/CONCEPTS.md#4-super-borg-pool-with-an-external-orchestrator)、
[耗时](docs/BENCHMARKS.md#super-borg-and-jobs-observed-timings)。

<a id="jobs-and-agents"></a>

## 作业与智能体

[![Super Borg 作业：作业可由 pbctl jobs new、Super Borg 聊天中的 start_job 工具或 MCP 的 job_start 启动。控制器上的队列一次运行一个作业，其状态保存在磁盘上。每一步都会构建一个精简的作业视图，进行一次无状态的编排器调用，该调用必须恰好调用一个工具（plan_tasks、delegate、write_doc、read_doc、ask_user、finish），并把结果存为文档。delegate 在使用 1.5B 及以上模型的工作手机上并行运行任务。作业在 ask_user 时或 80 步之后进入等待，finish 被调用两次后结束，连续 5 步失败则失败。](assets/diagrams/jobs-loop.png)](assets/diagrams/src/jobs-loop.svg)

**作业**是在 Super Borg 池上进行的长时间多步骤工作，带有由控制器保存的任务列表
和文档。借助 `pbctl mcp`，opencode 这样的智能体可以把集群当作工具使用：提问、
并行分派任务、投票以及运行作业。强大的主模型负责规划，手机执行各个部分。

```sh
pbctl jobs new pool=writer "A 12-chapter story about a lighthouse keeper"
pbctl opencode init        # opencode agents + the pbctl mcp server entry
```

| 工作 | 耗时 |
|---|---|
| 3 部手机并行完成一个 12 份文档的故事（计划、大纲、各章） | 约 70 分钟，每部手机 4 份文档 |
| 一次编排器步骤，OnePlus 上的 Qwen3-8B，2–3k token 的提示 | 5–10 分钟 |

详情（英文）：[作业](docs/CONCEPTS.md#5-jobs)、
[智能体 + MCP](docs/CONCEPTS.md#6-an-agent-drives-the-cluster-opencode--mcp)、
[MCP 工具](docs/OPERATIONS.md#the-cluster-as-mcp-tools)。

<a id="big-brain"></a>

## Big Brain

[![Big Brain：客户端调用 pool/brain。在主机上，网关一次只放行一个请求，并对同时到来的第二个请求返回 503 busy。头节点是带 RPC 构建的 llama-server（--rpc phone1,phone2 -ngl 99 -ts），运行在 127.0.0.1:18200+ 上，本身不持有权重，在加载时把权重推送到手机。通过 USB 和 adb forward，每部手机运行 ggml-rpc-server，持有一部分层，其大小按空闲内存减去 900 MiB 计算；每个 token 依次经过各个分片。一个监督器让池依次经历 preparing、loading 和 ready 状态，模型放不下时则进入 error。](assets/diagrams/bigbrain-rpc.png)](assets/diagrams/src/bigbrain-rpc.svg)

Big Brain 池运行一个任何单部手机都放不下的目录模型，通过 llama.cpp RPC
把它拆分到多部手机的内存上。可以在面板中通过 **Pools → Add Big Brain** 创建
（面板会显示模型是否放得下），也可以用 `pbctl` 创建：

```sh
pbctl pools set brain routing=bigbrain model=qwen3-30b-a3b-2507-ud-q3_k_xl nodes=pixel,oneplus
```

| 模型 | 手机数 | 速度 | 加载 |
|---|---|---|---|
| gpt-oss-20b MXFP4（12.1 GB，MoE） | 2 | **2.6–2.8** tok/s | 9 分钟 |
| Qwen3-30B-A3B Q3（13.8 GB，MoE） | 2 / 5 | **2.57** / 1.66 tok/s | 4–11 分钟 |
| Qwen3-32B Q4_K_M（19.8 GB，稠密） | 4 / 5 | 0.89 / 0.75 tok/s | 12 分钟 |

增加手机反而会让模型变慢，因为每个 token 都要依次流经各部手机：请使用
放得下模型的最少、最大的手机，并优先选择 MoE 模型。完整结果（英文）：
[BENCHMARKS.md](docs/BENCHMARKS.md#big-brain-one-model-across-phones) 和
[issue #6](https://github.com/dzaczek/phoneborg/issues/6)。

<a id="a-new-era-tv-boxes"></a>

## 新纪元：电视盒子

> *集体已经装不进抽屉了。Android 电视盒子如今通过网络被同化。
> 厨房里的一台美善品（Thermomix）正处于远程扫描之中。*

自 2026-11-21 起，PhoneBorg 也能同化 Android 电视盒子。这类设备没有 USB
设备端口，通过网络运行 adb。`pcprov watch -scan` 每两分钟探测一次某个 IP、
IP 范围或子网，并连接任何开启了网络调试的新盒子；之后它就像手机一样被配置：

```sh
pcprov watch -model models/qwen2.5-0.5b-instruct-q4_k_m.gguf -scan 192.168.50.0/24
```

第一架无人机是一台 NVIDIA Shield TV（2017 年款，3 GB），在 pcprov 启动约
30 秒后进入 `ACTIVE`。配合如今已认识电视类应用的 `pcprov slim`，它运行
LFM2-350M 达 17.9 tok/s，运行 Qwen2.5-0.5B 达 10.3 tok/s。请把这些盒子放在
单独的网络中：那里任何开着 adb 的设备都会被连接。
详情、选购建议和测量结果（英文）：[docs/TVBOXES.md](docs/TVBOXES.md)。

<a id="model-benchmark-mmb"></a>

## 模型基准测试（MMB）

MMB 会在选定的手机上加载每一个放得下的模型，并逐一测量加载时间、首 token 时间、
提示处理速度和生成速度。在 4 部手机的那次运行中，19 个模型产生了 65 个结果，
无一失败（[表格](docs/BENCHMARKS.md#multi-model-benchmark-four-phones)，英文）。

![Web 面板：以手机 × 模型表格呈现的 MMB 结果](docs/images/panel-mmb.png)

<a id="platform-features"></a>

## 平台功能

| 功能 | 作用 |
|---|---|
| 零接触配置 | `pcprov watch` 在每部手机插入时为其完成配置，挑选其 CPU 所支持的最快 llama.cpp 构建，并恢复断开的 adb 连接 |
| 运行时发现的设备清单 | 代理在运行时读取 SoC、核心数、内存、电池和温度；不针对任何手机型号硬编码 |
| 节点生命周期 | 心跳让每部手机经历 `BENCHMARKING → ACTIVE → SUSPECT → OFFLINE`，并能自动恢复 |
| 一个 OpenAI 兼容网关 | 支持流式输出的 chat 和 completions、会话亲和性、故障转移，以及避开过热和缓慢手机的路由；也支持 Ollama API |
| 模型目录与放置 | 从 Hugging Face 添加 GGUF；手机通过 USB 下载并切换模型，按其内存大小选择 |
| 性能分级 | 用每部手机实测的带宽预测各个模型的速度，避免过慢的放置 |
| 管理 | `pbctl` 命令行和内置 Web 面板：排空、别名、池、API 密钥（哈希存储）、网关设置、按密钥和节点统计的用量 |
| 外部引擎节点 | 运行 LM Studio、oMLX、Ollama 或 llama-server 的 Mac 或 PC 可以加入同一网关之后 |
| 可观测性 | JSON 日志、`phoneborg_*` 指标和 Grafana 仪表盘，面板中也能查看 |
| 无需手机即可测试 | 通过真实 adb 驱动的模拟 Android 手机（redroid） |

![PhoneBorg Web 面板：概览](docs/images/panel-overview.png)

更多 Web 面板和 Grafana 截图（英文）：[OPERATIONS.md](docs/OPERATIONS.md#screenshots)。

<a id="quick-start"></a>

## 快速开始

[![从一条命令到提供服务的手机：install.sh host 为控制器和 pcprov 设置 systemd 单元，install.sh docker 则在 docker compose 中运行相同的服务；两者都会启动监听 :18080 和 :11434 的控制器、pcprov watch 以及可选的 Prometheus 和 Grafana。在手机上，插入 USB、开启 USB 调试并点击「允许」。随后 pcprov 依次运行 check-abi、adb-reverse、push、push-runtime 和 restart-agent，node-agent 完成注册、自行跑基准测试并变为 ACTIVE。](assets/diagrams/install-flow.png)](assets/diagrams/src/install-flow.svg)

**在 Debian 或 Ubuntu 上只需一条命令**（一台 PC、一台 NUC 或一台开启 USB
直通的虚拟机）。它会安装所有组件、启动服务并打印面板地址。请以普通用户
而不是 root 运行：

```sh
curl -fsSL https://raw.githubusercontent.com/dzaczek/phoneborg/main/deploy/install.sh | bash -s -- host
```

把 `host` 换成 `docker`，即可在 Docker 容器中运行同样的集群。
然后在手机上开启 USB 调试，插上手机并点击 **Allow**（允许）。你不需要亲自在手机上
安装任何东西：配置程序会通过 USB 推送代理、llama.cpp 和第一个模型。详情（英文）：
[INSTALL.md](docs/INSTALL.md#installer)。如果想一步一步来：
[QUICKSTART.md](docs/QUICKSTART.md)（一两部手机的测试集群）
或 [INSTALL.md](docs/INSTALL.md)（作为服务的永久安装）。
电视盒子不需要 USB：在盒子上开启网络调试，并参阅
[docs/TVBOXES.md](docs/TVBOXES.md#network-discovery)。

手机要求：ARM64 Android，内存 4 GB 或以上；哪些手机和模型合适，见
[REAL_PHONES.md](docs/REAL_PHONES.md)。带 Prometheus 和 Grafana 的**模拟手机**
（[DEV_EMULATION.md](docs/DEV_EMULATION.md)）：

```sh
make agent pcprov cluster-up
make e2e                                      # provisioning, serving, failover, recovery
```

<a id="managing-the-cluster"></a>

## 管理集群

Web 面板能做的一切，`pbctl` 都能在控制台中完成。在主机上设置一次即可：

```sh
export PATH=$PATH:/srv/phoneborg/app/bin                        # deploy/install.sh; from a checkout: $PWD/bin
export PHONEBORG_ADMIN_TOKEN=$(cat /srv/phoneborg/admin-token)  # QUICKSTART: ~/.config/phoneborg/admin-token
```

```sh
pbctl nodes                                   # every phone: state, model, tok/s
pbctl nodes alias <id> pixel                  # address it as node/pixel
pbctl models add hf://Qwen/Qwen2.5-1.5B-Instruct-GGUF/qwen2.5-1.5b-instruct-q4_k_m.gguf
pbctl placement set qwen2.5-1.5b-instruct-q4_k_m replicas=2
pbctl pools set fast nodes=pixel,poco,mi8     # clients call model "pool/fast"
pbctl keys create laptop                      # an API key for a remote client
pbctl drain pixel                             # maintenance: finish, take nothing new
```

[pbctl 指南](docs/PBCTL.md)（英文）为每项任务提供了分步操作方法：

| 我想要…… | 指南 |
|---|---|
| 检查集群并给手机命名 | [Check the cluster](docs/PBCTL.md#check-the-cluster-and-name-the-phones) |
| 添加一个模型并把它部署到手机上 | [Add a model](docs/PBCTL.md#add-a-model-and-put-it-on-phones) |
| 在一个池上运行并行智能体 | [A pool for parallel agents](docs/PBCTL.md#a-pool-for-parallel-agents) |
| 从多部手机得到一个回答，或运行一个长作业 | [Super Borg and jobs](docs/PBCTL.md#one-answer-from-many-phones-and-long-jobs) |
| 运行一个比任何手机都大的模型 | [Big Brain](docs/PBCTL.md#a-model-bigger-than-any-phone) |
| 让其他机器使用网关 | [API keys](docs/PBCTL.md#let-other-machines-use-the-gateway) |
| 把一部手机撤下来维护 | [Drain](docs/PBCTL.md#take-a-phone-out-for-maintenance) |
| 按难度路由 `auto` | [Semantic router](docs/PBCTL.md#route-auto-by-difficulty) |
| 为每部手机挑选最佳模型 | [MMB](docs/PBCTL.md#pick-the-best-model-for-each-phone) |
| 在 opencode 中使用集群 | [opencode](docs/PBCTL.md#use-the-cluster-from-opencode) |

所有命令都在[命令参考](docs/PBCTL.md#command-reference)中。
无人机们从不需要你说第二遍。

<a id="documentation"></a>

## 文档

以下文档均为英文。

| 文档 | 用途 |
|---|---|
| [docs/README.md](docs/README.md) | 按读者和任务分类的索引 |
| [docs/QUICKSTART.md](docs/QUICKSTART.md) | 快速通道：一两部手机的测试集群 |
| [docs/CONCEPTS.md](docs/CONCEPTS.md) | 集群的各种用法，附优缺点和实测数据 |
| [docs/REAL_PHONES.md](docs/REAL_PHONES.md) | 真实手机的选择、准备、配置和故障排查 |
| [docs/OPERATIONS.md](docs/OPERATIONS.md) | 运行集群：请求、Web 面板、`pbctl`、模型、池、密钥、监控 |
| [docs/PBCTL.md](docs/PBCTL.md) | 每一条 `pbctl` 命令，按任务分组，附示例 |
| [docs/DEV_EMULATION.md](docs/DEV_EMULATION.md) | 使用模拟手机的开发环境、e2e 测试和负载测试 |
| [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) | 工作原理：组件、路由、放置、端口、安全 |
| [docs/BENCHMARKS.md](docs/BENCHMARKS.md) | 所有测量结果，附测试环境和方法 |
| [docs/TVBOXES.md](docs/TVBOXES.md) | Android 电视盒子：网络发现、选购建议、Shield 测量结果 |
| [docs/DECISIONS.md](docs/DECISIONS.md) | 架构决策记录（ADR-001..038） |

<a id="repository-layout"></a>

## 仓库结构

```text
controller/            control plane: registry, HTTP API, admin API, usage, metrics, placement
controller/gateway     OpenAI-compatible proxy: auth, targets, pickers, failover
controller/models      model catalog, GGUF metadata, planner, performance tiers
controller/ui          web panel (static files embedded in the controller)
controller/cmd/pbctl   admin CLI
node-agent/            on-phone agent: inventory, benchmark, heartbeats, runtime, model manager
provisioner/           pcprov: adb provisioning, hot-plug watch, heal, slim
internal/memplan       memory sizing shared by agent and planner
proto/                 controller <-> node wire types (JSON v0)
runtime/llama/         static arm64 llama.cpp build
deploy/                installer, systemd units, docker compose, Prometheus, Grafana
tests/                 end-to-end test, LLM smoke test, load generator
assets/                README diagrams (SVG sources in assets/diagrams/src) and the demo GIF
docs/                  guides, architecture, benchmarks, ADRs
```

<a id="related-work"></a>

## 相关工作

- [AI models may be capable of self-replicating without access to a datacenter](https://www.anthropic.com/research/self-replicating-ai)
  （Anthropic Frontier Red Team，2026-10-12）。一项关于模型在廉价、安全性差的设备上
  扩散的安全研究。其演示把一个 26B 模型拆分到 15 台杂牌 Android 电视盒子上
  （每台约 $55），与 [Big Brain](#big-brain) 是同样的按层拆分思路。它也提醒了我们，
  为什么 PhoneBorg 让手机走 USB、网关默认只在本地，而网络 adb（电视盒子）需要主动
  开启，并且仅限于传给 `-scan` 的子网。
- [llama.cpp](https://github.com/ggml-org/llama.cpp)：每部手机上的推理引擎，
  也是 Big Brain 背后的 RPC 后端。

## 许可证

[Apache License 2.0](LICENSE)。
