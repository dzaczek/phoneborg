<p align="center">
  <img src="assets/diagrams/wordmark.png" alt="PhoneBorg のバナー：「抵抗は無意味だ。お前の Android は同化される。」集合体のグリッドを画面に映した 4 台のスマートフォンと、同化中の 5 台目が USB バスにぶら下がり、「the collective: host, one endpoint」と書かれたキューブにつながっている。TV ボックスは破線の「network adb」の線でキューブに加わり、奥の隅にうっすら見えるキッチン家電には「scanning…」の印が付いている" width="820">
</p>

<p align="center"><a href="README.md">English</a> · <b>日本語</b> · <a href="README.zh-CN.md">简体中文</a> · <a href="README.pl.md">Polski</a></p>

<p align="center">
  <a href="https://github.com/dzaczek/phoneborg/actions/workflows/ci.yml"><img src="https://github.com/dzaczek/phoneborg/actions/workflows/ci.yml/badge.svg" alt="CI"></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-Apache%202.0-blue" alt="ライセンス：Apache 2.0"></a>
  <img src="https://img.shields.io/badge/go-1.25-00ADD8" alt="Go 1.25">
  <img src="https://img.shields.io/badge/status-proof%20of%20concept-orange" alt="ステータス：概念実証">
  <a href="docs/BENCHMARKS.md"><img src="https://img.shields.io/badge/benchmarks-measured%20on%20real%20phones-3C8D5A" alt="ベンチマーク"></a>
</p>

<p align="center">
  <img src="assets/demo.gif" alt="ターミナルのデモ：pbctl nodes が ACTIVE 状態の 5 台のスマートフォンをモデルと tok/s 付きで一覧表示し、ストリーミングのチャット補完に 1 台のスマートフォンが応答し、pbctl pools が spread、affinity、Super Borg、Big Brain の各プールを一覧表示する" width="820">
</p>

> この日本語版は参考訳です。正式な内容は英語版の [README.md](README.md) を参照してください。docs/ 内の詳細なドキュメントは英語のみです。

**引き出しいっぱいの古い Android スマートフォンと TV ボックスを、AI 推論クラスターに変えましょう。**

> *我々は PhoneBorg だ。お前のスマートフォンは集合体に加えられる。その
> トークンは我々のものとなる。*

## 概要

スマートフォンを USB で Linux または macOS のホストに接続します。USB デバイスポートを
持たない Android TV ボックスは、ネットワーク adb 経由で参加します（[新時代：TV ボックス](#a-new-era-tv-boxes)）。
PhoneBorg は adb で各スマートフォンに小さなノードエージェントをインストールします。スマートフォンは自分でベンチマークを行い、
クラスターに参加し、[llama.cpp](https://github.com/ggml-org/llama.cpp) で GGUF モデルを
提供します。クライアントは **1 つの OpenAI 互換エンドポイント** とだけ通信します。
コントローラーはどのスマートフォンがどのモデルを提供するかを決め、各リクエストを
スマートフォンに振り分け、1 台がフリーズすればフェイルオーバーし、すべてを
Prometheus と Grafana にエクスポートします。

[![PhoneBorg の全体像：API クライアントとオペレーターは :18080 のコントローラーを呼び出す（Ollama アプリは :11434）。コントローラーは 1 つの Go プロセスで、ゲートウェイ、レジストリ、カタログと配置、管理 API と Web パネル、Big Brain ヘッド、/metrics を含む。pcprov は USB のホットプラグを監視して LAN をスキャンし（pcprov -scan）、adb サーバーを通じてスマートフォンと TV ボックスをプロビジョニングする。リクエストは adb forward 経由で各スマートフォンの llama-server（:18090）に届き、スマートフォンは adb reverse :18080 経由で登録、ハートビート、モデルのダウンロードを行う。TV ボックスは LAN の :5555 でネットワーク adb 経由で参加する。Prometheus は 5 秒ごとに /metrics をスクレイプし、Grafana は 3 つのダッシュボードを表示する。](assets/diagrams/overview-pipeline.png)](assets/diagrams/src/overview-pipeline.svg)

> **ステータス：概念実証（proof of concept）。** 5 台のスマートフォンからなる本番クラスターと
> エミュレートしたスマートフォンの上で、エンドツーエンドで動作しています。API、メトリクス、
> ファイル構成は今後変わります。v0 では API の一部に認証がありません。信頼できない
> ネットワークには公開しないでください。

## 目次

- [クラスターモード](#cluster-modes)
- [1 リクエストに 1 台](#one-phone-per-request)
- [プールと Super Borg](#pools-and-super-borg)
- [ジョブとエージェント](#jobs-and-agents)
- [Big Brain](#big-brain)
- [新時代：TV ボックス](#a-new-era-tv-boxes)
- [モデルベンチマーク（MMB）](#model-benchmark-mmb)
- [プラットフォームの機能](#platform-features)
- [クイックスタート](#quick-start)
- [クラスターの管理](#managing-the-cluster)
- [ドキュメント](#documentation)
- [リポジトリ構成](#repository-layout)
- [関連研究](#related-work)

<a id="cluster-modes"></a>

## クラスターモード

[![クラスターモード：API クライアント、MCP 経由のエージェント、バックグラウンドジョブが 1 つのゲートウェイを呼び出す。各リクエストのモデル指定がモードを決める：1 台のスマートフォン（モデル ID、auto、node/alias）、セマンティックルーター（分類器スマートフォン付きの auto）、プール（pool/name、1 リクエストに 1 台、並列）、Super Borg（オーケストレーターのスマートフォンがワーカーに並列で委任）、Big Brain（ホスト上のヘッドが、それぞれレイヤーの一部を持つスマートフォンを動かす）。すべてのモードが同じ 5 台のスマートフォン群を共有する。](assets/diagrams/modes-map.png)](assets/diagrams/src/modes-map.svg)

同じスマートフォンが複数のモードで同時に動きます。あるものは `auto` を提供し、あるものは
プールを組み、また別のものは Super Borg や Big Brain になります。*emulated*（エミュレート）と
記したもの以外、数値はすべて実機で測定したものです。構成と測定方法は
[BENCHMARKS.md](docs/BENCHMARKS.md)（英語）に、長所と短所は
[CONCEPTS.md](docs/CONCEPTS.md#modes-at-a-glance) にあります。

| モード | リクエストの `model` | スマートフォンの役割 | 主な結果 |
|---|---|---|---|
| [1 リクエストに 1 台](docs/CONCEPTS.md#1-a-model-auto-or-a-phone) | モデル ID、`auto`、`node/<alias>` | ゲートウェイが 1 台を選ぶ | 29 tok/s（0.5B）、約 5 tok/s（4B） |
| [セマンティックルーター](docs/OPERATIONS.md#semantic-router-experimental) | `auto` | 1 台がリクエストをクラスに分類する | 12 件中 11 件を正しく分類、1 件あたり約 2 秒 |
| [プール](docs/CONCEPTS.md#2-pools) | `pool/<name>` | 多数のリクエストを同時に、1 件に 1 台ずつ | 3 タスクで 9.9 秒（1 台では 23.8 秒） |
| [Super Borg](docs/CONCEPTS.md#3-super-borg-pool-with-a-phone-as-orchestrator) | `pool/<name>`（`superborg`） | オーケストレーターが 1 つのリクエストを複数台に分割する | 3 部構成のリクエストで約 2 分 |
| [ジョブ](docs/CONCEPTS.md#5-jobs) | `pbctl jobs` | 長い多段階の作業をバックグラウンドで実行 | 3 台で 12 本の文書を約 70 分 |
| [エージェント + MCP](docs/CONCEPTS.md#6-an-agent-drives-the-cluster-opencode--mcp) | `pbctl mcp`、opencode | 強力なモデルが計画し、スマートフォンが各部分を処理する | プールやジョブと同等 |
| [モデルベンチマーク](docs/CONCEPTS.md#7-benchmarks-to-choose-models-and-phones) | `pbctl mmb` | 各スマートフォンが載るモデルをすべて測定する | 65 件の結果、19 モデル、4 台 |
| [Big Brain](docs/CONCEPTS.md#8-big-brain-one-large-model-across-phones) | `pool/<name>`（`bigbrain`） | どの 1 台にも載らない **1 つ** のモデルを複数台で保持する | gpt-oss-20b で 2.8 tok/s、30B MoE で 2.57 |

Big Brain 以外のモードはすべて、1 台に載るモデルでクラスターが **同時により多く** の
仕事をこなすためのものです。Big Brain は **より大きなモデル** を一度に 1 リクエストずつ
実行し、使うスマートフォンを他のモードから外します。

本番クラスター：Pixel 8 Pro（12 GB）、OnePlus 10 Pro（12 GB）、POCO F3（8 GB）、Xiaomi Mi 8（6 GB）、Xiaomi MI 9（6 GB）。

<a id="one-phone-per-request"></a>

## 1 リクエストに 1 台

[![リクエストの一生：認証で API キーまたはアクセスモードを確認し、auto、モデル ID、node/alias、pool/name からモデルを解決する。任意のセマンティックルーターが auto リクエストを分類する。候補は ACTIVE かつ準備完了でドレイン中でなく、コンテキストが収まるスマートフォン。ピッカーはセッションを同じスマートフォンに留め（アフィニティ、30 分固定）、処理中のリクエストが 2 件多くなると他へ溢れさせ、75 °C のスマートフォンを避ける。ゲートウェイが転送してストリーミングする。早期の拒否は 401/403、404、400。最初のバイトより前に失敗したスマートフォンは 30 秒クールダウンされ、リクエストは別の場所で 1 回だけ再試行される。それもだめなら 502 backends_failed または 503 busy。](assets/diagrams/gateway-routing.png)](assets/diagrams/src/gateway-routing.svg)

ゲートウェイは各リクエストを、最も空いていて最も温度の低いスマートフォンに送ります。
セッションはそのプロンプトキャッシュを持つスマートフォンに留まり、スマートフォンが
フリーズするとゲートウェイがフェイルオーバーします。[セマンティックルーター](docs/OPERATIONS.md#semantic-router-experimental)（英語）を
有効にすると、まず 1 台が各 `auto` リクエストをクラス（簡単な雑談、コーディング、
推論、…）に分類し、ゲートウェイはそのクラスのプールまたはスマートフォンに送ります。

| 測定項目 | 結果 |
|---|---|
| 生成速度、OnePlus 10 Pro：0.5B / 1.5B / 4B / 8B（Q4_K_M） | 29.0 / 13.3 / 4.6 / 2.9 tok/s |
| opencode、新規セッションと続きのターン（セッションアフィニティ、*emulated*） | 115 秒 vs 3 秒 |
| 負荷中にスマートフォンをフリーズさせる（*emulated*） | 1138 件中、失敗 0 件 |
| セマンティックルーター、Pixel 8 Pro、Qwen3-4B、6 クラス | 12 件中 11 件正解、1 判定あたり 1.7–2.7 秒 |

詳しくは：[Mi 8 上のモデル](docs/BENCHMARKS.md#models-on-the-mi-8)、
[フェイルオーバー](docs/BENCHMARKS.md#failover-under-load)、
[アフィニティとプロンプトキャッシュ](docs/BENCHMARKS.md#session-affinity-and-the-prompt-cache)、
[ルーターの分類器](docs/BENCHMARKS.md#semantic-router-classifier)。

<a id="pools-and-super-borg"></a>

## プールと Super Borg

[![Super Borg：クライアントが routing=superborg の pool/name に 1 つのチャットリクエストを送る。ゲートウェイはそれをオーケストレーターのスマートフォン（tools タグ付きのモデル、次にサイズ、次に速度で選ばれる）に渡し、オーケストレーターには delegate ツールが与えられる。委任されたタスクはワーカーのスマートフォンで並列に実行され（max_tokens 512、結果は最大 3000 バイト、1 回だけ再試行）、tool メッセージとして返る。最大 2 回の委任ラウンドの後、ツールなしの最終ラウンドで必ず回答する。進捗は reasoning_content としてストリーミングされる。外部のオーケストレーターがその役割を担うこともできる。](assets/diagrams/superborg-delegate.png)](assets/diagrams/src/superborg-delegate.svg)

**プール** は、エイリアス、モデル、クラス、速度で選んだスマートフォンに名前を付けた集合です。
`spread` ルーティングでは、並列のリクエストがそれぞれ専用のスマートフォンを得ます。
**Super Borg** プールは 1 つのモデルとして応答します。オーケストレーターがリクエストを
サブタスクに分割し、他のスマートフォンがそれらを並列に処理します。オーケストレーターは
スマートフォンでも、外部のデスクトップや API のモデルでも構いません。

```sh
pbctl pools set fast nodes=pixel,poco,mi8                          # pool/fast: one phone per request
pbctl pools set writer routing=superborg nodes=oneplus,poco,pixel   # pool/writer: one answer from many phones
```

| リクエスト | 構成 | 時間 |
|---|---|---|
| ツールなしのエージェントタスク 3 件を並列に | `pool/fast` vs `node/mi8` にキューイング | 9.9 秒 vs 23.8 秒 |
| 3 部構成のリクエスト（詩、翻訳、3 つの事実） | Super Borg、POCO 上の Qwen3-4B がオーケストレーター、ワーカー 2 台 | 約 2 分 |

詳細（英語）：[プール](docs/CONCEPTS.md#2-pools)、
[Super Borg](docs/CONCEPTS.md#3-super-borg-pool-with-a-phone-as-orchestrator)、
[外部オーケストレーター](docs/CONCEPTS.md#4-super-borg-pool-with-an-external-orchestrator)、
[所要時間](docs/BENCHMARKS.md#super-borg-and-jobs-observed-timings)。

<a id="jobs-and-agents"></a>

## ジョブとエージェント

[![Super Borg のジョブ：ジョブは pbctl jobs new、Super Borg チャット内の start_job ツール、または MCP の job_start から始まる。コントローラー上のキューが一度に 1 つのジョブを実行し、状態はディスクに保存される。各ステップでは簡潔なジョブビューを作り、ちょうど 1 つのツール（plan_tasks、delegate、write_doc、read_doc、ask_user、finish）を呼ばなければならないステートレスなオーケストレーター呼び出しを 1 回行い、結果を文書として保存する。delegate は 1.5B 以上のモデルを持つワーカーのスマートフォンでタスクを並列に実行する。ジョブは ask_user のとき、または 80 ステップ後に待機し、finish が 2 回呼ばれると終了し、5 ステップ連続で失敗すると失敗となる。](assets/diagrams/jobs-loop.png)](assets/diagrams/src/jobs-loop.svg)

**ジョブ** は、Super Borg プール上で行う長い多段階の作業で、コントローラーが保持する
タスクリストと文書を伴います。`pbctl mcp` を使えば、opencode のようなエージェントが
クラスターをツールとして使えます。質問する、タスクを並列にマップする、投票する、
ジョブを実行する、といったことです。強力なメインモデルが計画し、スマートフォンが各部分を実行します。

```sh
pbctl jobs new pool=writer "A 12-chapter story about a lighthouse keeper"
pbctl opencode init        # opencode agents + the pbctl mcp server entry
```

| 作業 | 時間 |
|---|---|
| 12 本の文書からなる物語（計画、アウトライン、各章）を 3 台で並列に | 約 70 分、1 台あたり 4 本 |
| オーケストレーターの 1 ステップ、OnePlus 上の Qwen3-8B、2–3k トークンのプロンプト | 5–10 分 |

詳細（英語）：[ジョブ](docs/CONCEPTS.md#5-jobs)、
[エージェント + MCP](docs/CONCEPTS.md#6-an-agent-drives-the-cluster-opencode--mcp)、
[MCP ツール](docs/OPERATIONS.md#the-cluster-as-mcp-tools)。

<a id="big-brain"></a>

## Big Brain

[![Big Brain：クライアントが pool/brain を呼び出す。ホスト上では、ゲートウェイが一度に 1 リクエストだけを通し、同時に来た 2 件目には 503 busy を返す。ヘッドは RPC 付きでビルドした llama-server（--rpc phone1,phone2 -ngl 99 -ts）で、127.0.0.1:18200+ で動作し、重みを持たず、ロード時にスマートフォンへ送り込む。USB と adb forward を介して、各スマートフォンは ggml-rpc-server を動かし、空き RAM から 900 MiB を引いた大きさのレイヤーの一部を保持する。各トークンは順番にそれぞれの部分を通過する。スーパーバイザーがプールを preparing、loading、ready へ進め、モデルが収まらない場合は error にする。](assets/diagrams/bigbrain-rpc.png)](assets/diagrams/src/bigbrain-rpc.svg)

Big Brain プールは、どの 1 台にも大きすぎるカタログモデルを 1 つ、llama.cpp RPC で
複数台の RAM に分割して実行します。パネルの **Pools → Add Big Brain**（モデルが
収まるかどうかを表示します）から作成するか、`pbctl` で作成します：

```sh
pbctl pools set brain routing=bigbrain model=qwen3-30b-a3b-2507-ud-q3_k_xl nodes=pixel,oneplus
```

| モデル | 台数 | 速度 | ロード |
|---|---|---|---|
| gpt-oss-20b MXFP4（12.1 GB、MoE） | 2 | **2.6–2.8** tok/s | 9 分 |
| Qwen3-30B-A3B Q3（13.8 GB、MoE） | 2 / 5 | **2.57** / 1.66 tok/s | 4–11 分 |
| Qwen3-32B Q4_K_M（19.8 GB、dense） | 4 / 5 | 0.89 / 0.75 tok/s | 12 分 |

スマートフォンを増やすとモデルは遅くなります。各トークンがスマートフォンを順番に
通過するためです。モデルが収まる範囲で、できるだけ少なく大きなスマートフォンを使い、
MoE モデルを選んでください。全結果（英語）：
[BENCHMARKS.md](docs/BENCHMARKS.md#big-brain-one-model-across-phones) と
[issue #6](https://github.com/dzaczek/phoneborg/issues/6)。

<a id="a-new-era-tv-boxes"></a>

## 新時代：TV ボックス

> *集合体はもはや引き出しに収まらない。Android TV ボックスは今やネットワーク越しに
> 同化される。キッチンの Thermomix は長距離スキャンの対象となっている。*

2026-11-21 から、PhoneBorg は Android TV ボックスも同化します。TV ボックスには USB
デバイスポートがなく、adb をネットワーク経由で動かします。`pcprov watch -scan` は IP、
範囲、サブネットを 2 分ごとに調べ、ネットワークデバッグが有効な新しいボックスがあれば
接続します。そこから先はスマートフォンと同じようにプロビジョニングされます：

```sh
pcprov watch -model models/qwen2.5-0.5b-instruct-q4_k_m.gguf -scan 192.168.50.0/24
```

最初のドローンである NVIDIA Shield TV（2017 年、3 GB）は、pcprov の起動から約 30 秒で
`ACTIVE` になりました。TV アプリにも対応した `pcprov slim` を使うと、LFM2-350M を
17.9 tok/s、Qwen2.5-0.5B を 10.3 tok/s で提供します。ボックスは専用のネットワークに
置いてください。そこで adb を開いているものは何でも接続されてしまいます。
詳細、購入のアドバイス、測定結果（英語）：[docs/TVBOXES.md](docs/TVBOXES.md)。

<a id="model-benchmark-mmb"></a>

## モデルベンチマーク（MMB）

MMB は選んだスマートフォンに載るモデルをすべてロードし、それぞれについてロード時間、
最初のトークンまでの時間、プロンプト処理速度、生成速度を測定します。4 台での実行では、
19 モデルが失敗なしで 65 件の結果を出しました
（[表](docs/BENCHMARKS.md#multi-model-benchmark-four-phones)、英語）。

![Web パネル：スマートフォン × モデルの表で示した MMB の結果](docs/images/panel-mmb.png)

<a id="platform-features"></a>

## プラットフォームの機能

| 機能 | 内容 |
|---|---|
| ゼロタッチプロビジョニング | `pcprov watch` は各スマートフォンを接続した時点でプロビジョニングし、その CPU が対応する最速の llama.cpp ビルドを選び、切れた adb 接続を復旧する |
| 実行時に検出するインベントリ | エージェントが SoC、コア、RAM、バッテリー、温度を実行時に読み取る。スマートフォンの機種ごとのハードコードは一切ない |
| ノードのライフサイクル | ハートビートによって各スマートフォンは `BENCHMARKING → ACTIVE → SUSPECT → OFFLINE` と遷移し、自動的に復帰する |
| 1 つの OpenAI 互換ゲートウェイ | ストリーミング対応のチャットと補完、セッションアフィニティ、フェイルオーバー、熱いスマートフォンや遅いスマートフォンを避けるルーティング。Ollama API にも対応 |
| モデルカタログと配置 | Hugging Face から GGUF を追加。スマートフォンは RAM に合ったものを USB 経由でダウンロードして切り替える |
| 性能ティア | 各スマートフォンの測定済み帯域幅から各モデルの速度を予測し、遅すぎる配置を避ける |
| 管理 | `pbctl` CLI と組み込みの Web パネル：ドレイン、エイリアス、プール、API キー（ハッシュ化して保存）、ゲートウェイ設定、キー別・ノード別の使用量 |
| 外部エンジンノード | LM Studio、oMLX、Ollama、llama-server を動かす Mac や PC が同じゲートウェイの背後に参加できる |
| 可観測性 | JSON ログ、`phoneborg_*` メトリクス、Grafana ダッシュボード（パネル内でも表示） |
| スマートフォンなしでのテスト | 本物の adb で操作する、エミュレートした Android スマートフォン（redroid） |

![PhoneBorg の Web パネル：概要](docs/images/panel-overview.png)

Web パネルと Grafana のスクリーンショットはこちら（英語）：[OPERATIONS.md](docs/OPERATIONS.md#screenshots)。

<a id="quick-start"></a>

## クイックスタート

[![1 つのコマンドから、モデルを提供するスマートフォンまで：install.sh host はコントローラーと pcprov の systemd ユニットを設定し、install.sh docker は同じサービスを docker compose で動かす。どちらもコントローラーを :18080 と :11434 で起動し、pcprov watch と、任意で Prometheus と Grafana を起動する。スマートフォン側では USB を接続し、USB デバッグを有効にして「許可」をタップする。続いて pcprov が check-abi、adb-reverse、push、push-runtime、restart-agent を実行し、node-agent が登録、自己ベンチマークを行って ACTIVE になる。](assets/diagrams/install-flow.png)](assets/diagrams/src/install-flow.svg)

**Debian または Ubuntu ならコマンド 1 つ**（PC、NUC、または USB パススルー付きの VM）。
すべてをインストールし、サービスを起動して、パネルのアドレスを表示します。root ではなく、
通常のユーザーで実行してください：

```sh
curl -fsSL https://raw.githubusercontent.com/dzaczek/phoneborg/main/deploy/install.sh | bash -s -- host
```

`host` の代わりに `docker` を使うと、同じクラスターを Docker コンテナで動かせます。
あとはスマートフォンで USB デバッグを有効にし、接続して **許可**（Allow）をタップするだけです。
スマートフォンに自分で何かをインストールする必要はありません。プロビジョナーがエージェント、
llama.cpp、最初のモデルを USB 経由で送り込みます。詳細（英語）：
[INSTALL.md](docs/INSTALL.md#installer)。手順を追って進めたい場合は：
[QUICKSTART.md](docs/QUICKSTART.md)（1〜2 台のスマートフォンでのテストクラスター）
または [INSTALL.md](docs/INSTALL.md)（サービスとしての恒久的なインストール）。
TV ボックスに USB は不要です。ネットワークデバッグを有効にして
[docs/TVBOXES.md](docs/TVBOXES.md#network-discovery) を参照してください。

対応スマートフォン：RAM 4 GB 以上の ARM64 Android。どのスマートフォンとモデルが合うかは
[REAL_PHONES.md](docs/REAL_PHONES.md) を参照。Prometheus と Grafana 付きの
**エミュレートしたスマートフォン**（[DEV_EMULATION.md](docs/DEV_EMULATION.md)）：

```sh
make agent pcprov cluster-up
make e2e                                      # provisioning, serving, failover, recovery
```

<a id="managing-the-cluster"></a>

## クラスターの管理

Web パネルでできることは、すべて `pbctl` でコンソールからできます。ホスト上で一度だけ
設定します：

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

[pbctl ガイド](docs/PBCTL.md)（英語）には、作業ごとの手順がまとめてあります：

| やりたいこと | ガイド |
|---|---|
| クラスターを確認し、スマートフォンに名前を付ける | [Check the cluster](docs/PBCTL.md#check-the-cluster-and-name-the-phones) |
| モデルを追加してスマートフォンに載せる | [Add a model](docs/PBCTL.md#add-a-model-and-put-it-on-phones) |
| プールで並列エージェントを動かす | [A pool for parallel agents](docs/PBCTL.md#a-pool-for-parallel-agents) |
| 多数のスマートフォンから 1 つの回答を得る、または長いジョブを実行する | [Super Borg and jobs](docs/PBCTL.md#one-answer-from-many-phones-and-long-jobs) |
| どのスマートフォンよりも大きなモデルを動かす | [Big Brain](docs/PBCTL.md#a-model-bigger-than-any-phone) |
| 他のマシンからゲートウェイを使えるようにする | [API keys](docs/PBCTL.md#let-other-machines-use-the-gateway) |
| メンテナンスのためにスマートフォンを外す | [Drain](docs/PBCTL.md#take-a-phone-out-for-maintenance) |
| `auto` を難易度でルーティングする | [Semantic router](docs/PBCTL.md#route-auto-by-difficulty) |
| スマートフォンごとに最適なモデルを選ぶ | [MMB](docs/PBCTL.md#pick-the-best-model-for-each-phone) |
| opencode からクラスターを使う | [opencode](docs/PBCTL.md#use-the-cluster-from-opencode) |

すべてのコマンドは [コマンドリファレンス](docs/PBCTL.md#command-reference) にあります。
ドローンに二度言う必要はありません。

<a id="documentation"></a>

## ドキュメント

以下のドキュメントはすべて英語です。

| ドキュメント | 内容 |
|---|---|
| [docs/README.md](docs/README.md) | 読者別・作業別の索引 |
| [docs/QUICKSTART.md](docs/QUICKSTART.md) | 最短コース：1〜2 台のスマートフォンでのテストクラスター |
| [docs/CONCEPTS.md](docs/CONCEPTS.md) | クラスターの使い方、それぞれの長所・短所と測定値 |
| [docs/REAL_PHONES.md](docs/REAL_PHONES.md) | 実機の選定、準備、プロビジョニング、トラブルシューティング |
| [docs/OPERATIONS.md](docs/OPERATIONS.md) | クラスターの運用：リクエスト、Web パネル、`pbctl`、モデル、プール、キー、監視 |
| [docs/PBCTL.md](docs/PBCTL.md) | すべての `pbctl` コマンドを作業別に、例付きで |
| [docs/DEV_EMULATION.md](docs/DEV_EMULATION.md) | エミュレートしたスマートフォンによる開発環境、e2e テストと負荷テスト |
| [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) | 仕組み：コンポーネント、ルーティング、配置、ポート、セキュリティ |
| [docs/BENCHMARKS.md](docs/BENCHMARKS.md) | すべての測定値と、その構成・方法 |
| [docs/TVBOXES.md](docs/TVBOXES.md) | Android TV ボックス：ネットワーク検出、購入のアドバイス、Shield の測定値 |
| [docs/DECISIONS.md](docs/DECISIONS.md) | アーキテクチャ決定記録（ADR-001..038） |

<a id="repository-layout"></a>

## リポジトリ構成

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

## 関連研究

- [AI models may be capable of self-replicating without access to a datacenter](https://www.anthropic.com/research/self-replicating-ai)
  （Anthropic Frontier Red Team、2026-10-12）。安価でセキュリティの甘いデバイスに
  モデルが広がっていく可能性を扱った安全性の研究です。そのデモでは 26B モデルを
  ノーブランドの Android TV ボックス 15 台（1 台約 $55）に分割しており、
  [Big Brain](#big-brain) と同じレイヤー分割の考え方です。PhoneBorg がスマートフォンを
  USB に繋ぎ、ゲートウェイをデフォルトでローカルに限定し、ネットワーク adb（TV ボックス）を
  オプトインかつ `-scan` に指定したサブネットのみに制限している理由を思い出させるものでもあります。
- [llama.cpp](https://github.com/ggml-org/llama.cpp)：すべてのスマートフォン上の推論エンジンであり、
  Big Brain を支える RPC バックエンドでもあります。

## ライセンス

[Apache License 2.0](LICENSE)。
