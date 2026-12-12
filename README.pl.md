<p align="center">
  <img src="assets/diagrams/wordmark.png" alt="Baner PhoneBorg: „Opór jest daremny. Twój Android zostanie zasymilowany.” Cztery telefony z siatką kolektywu na ekranach i piąty, wciąż w trakcie asymilacji, wiszą na magistrali USB podłączonej do sześcianu z napisem „the collective: host, one endpoint”. Przystawka TV dołącza do sześcianu przerywaną linią „network adb”, a ledwo widoczne urządzenie kuchenne w dalekim rogu jest oznaczone jako „scanning…”" width="820">
</p>

<p align="center"><a href="README.md">English</a> · <a href="README.ja.md">日本語</a> · <a href="README.zh-CN.md">简体中文</a> · <b>Polski</b></p>

<p align="center">
  <a href="https://github.com/dzaczek/phoneborg/actions/workflows/ci.yml"><img src="https://github.com/dzaczek/phoneborg/actions/workflows/ci.yml/badge.svg" alt="CI"></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-Apache%202.0-blue" alt="Licencja: Apache 2.0"></a>
  <img src="https://img.shields.io/badge/go-1.25-00ADD8" alt="Go 1.25">
  <img src="https://img.shields.io/badge/status-proof%20of%20concept-orange" alt="Status: proof of concept">
  <a href="docs/BENCHMARKS.md"><img src="https://img.shields.io/badge/benchmarks-measured%20on%20real%20phones-3C8D5A" alt="Benchmarki"></a>
</p>

<p align="center">
  <img src="assets/demo.gif" alt="Demo w terminalu: pbctl nodes wyświetla pięć telefonów w stanie ACTIVE z ich modelami i tok/s, na strumieniowane zapytanie czatu odpowiada jeden telefon, a pbctl pools wyświetla pule spread, affinity, Super Borg i Big Brain" width="820">
</p>

> To tłumaczenie ma charakter pomocniczy; wiążąca jest angielska wersja [README.md](README.md). Szczegółowa dokumentacja w docs/ jest dostępna tylko po angielsku.

**Zamień szufladę pełną starych telefonów z Androidem i przystawek TV w klaster do inferencji AI.**

> *Jesteśmy PhoneBorg. Twoje telefony zostaną włączone do kolektywu. Ich
> tokeny staną się naszymi.*

## Przegląd

Telefony podłączasz przez USB do hosta z Linuksem lub macOS. Przystawki Android TV,
które nie mają portu USB w trybie urządzenia, dołączają przez sieciowe adb ([Nowa era: przystawki TV](#a-new-era-tv-boxes)).
PhoneBorg instaluje przez adb na każdym telefonie małego agenta; telefon sam robi sobie benchmark, dołącza do
klastra i serwuje model GGUF za pomocą
[llama.cpp](https://github.com/ggml-org/llama.cpp). Klienci rozmawiają z **jednym
endpointem zgodnym z OpenAI**. Kontroler decyduje, który telefon serwuje który
model, kieruje każde żądanie do konkretnego telefonu, przełącza ruch na inny, gdy któryś się zawiesi,
i eksportuje wszystko do Prometheusa i Grafany.

[![PhoneBorg w pigułce: klienci API i operatorzy wywołują kontroler na :18080 (a aplikacje Ollama na :11434). Kontroler to jeden proces w Go z gatewayem, rejestrem, katalogiem i rozmieszczaniem modeli, API administracyjnym i panelem WWW, headem Big Brain oraz /metrics. pcprov obserwuje podłączanie urządzeń USB w locie i skanuje sieć LAN (pcprov -scan), a telefony i przystawki TV provisionuje przez serwer adb. Żądania docierają do llama-server na każdym telefonie przez adb forward na :18090; telefony rejestrują się, wysyłają heartbeaty i pobierają modele przez adb reverse :18080. Przystawki TV dołączają przez sieciowe adb na porcie :5555 w LAN. Prometheus odpytuje /metrics co 5 s, a Grafana pokazuje trzy dashboardy.](assets/diagrams/overview-pipeline.png)](assets/diagrams/src/overview-pipeline.svg)

> **Status: proof of concept.** Całość działa end to end na produkcyjnym klastrze
> pięciu telefonów i na emulowanych telefonach. API, metryki i układ plików
> będą się zmieniać. W v0 część API nie wymaga uwierzytelniania: nie wystawiaj go
> do niezaufanych sieci.

## Spis treści

- [Tryby pracy klastra](#cluster-modes)
- [Jeden telefon na żądanie](#one-phone-per-request)
- [Pule i Super Borg](#pools-and-super-borg)
- [Joby i agenci](#jobs-and-agents)
- [Big Brain](#big-brain)
- [Nowa era: przystawki TV](#a-new-era-tv-boxes)
- [Benchmark modeli (MMB)](#model-benchmark-mmb)
- [Funkcje platformy](#platform-features)
- [Szybki start](#quick-start)
- [Zarządzanie klastrem](#managing-the-cluster)
- [Dokumentacja](#documentation)
- [Struktura repozytorium](#repository-layout)
- [Powiązane prace](#related-work)

<a id="cluster-modes"></a>

## Tryby pracy klastra

[![Tryby pracy klastra: klienci API, agent przez MCP i joby w tle wywołują jeden gateway. Tryb wybiera pole model w żądaniu: jeden telefon (id modelu, auto, node/alias), router semantyczny (auto z telefonem-klasyfikatorem), pule (pool/name, jeden telefon na żądanie, równolegle), Super Borg (telefon-orkiestrator równolegle zleca zadania workerom) i Big Brain (head na hoście steruje telefonami, z których każdy trzyma część warstw). Wszystkie tryby korzystają z tej samej floty pięciu telefonów.](assets/diagrams/modes-map.png)](assets/diagrams/src/modes-map.svg)

Te same telefony pracują jednocześnie w kilku trybach: część obsługuje `auto`, część
tworzy pule, a inne stają się Super Borgiem albo Big Brainem. Wszystkie liczby zmierzono
na prawdziwym sprzęcie, chyba że oznaczono je jako *emulated*; konfiguracje i metodyka są w
[BENCHMARKS.md](docs/BENCHMARKS.md) (po angielsku), zalety i wady w
[CONCEPTS.md](docs/CONCEPTS.md#modes-at-a-glance).

| Tryb | `model` w żądaniu | Co robią telefony | Najważniejszy wynik |
|---|---|---|---|
| [Jeden telefon na żądanie](docs/CONCEPTS.md#1-a-model-auto-or-a-phone) | id modelu, `auto`, `node/<alias>` | gateway wybiera jeden telefon | 29 tok/s (0.5B), ~5 tok/s (4B) |
| [Router semantyczny](docs/OPERATIONS.md#semantic-router-experimental) | `auto` | jeden telefon przypisuje żądanie do klasy | 11 z 12 sklasyfikowanych poprawnie, ~2 s każde |
| [Pule](docs/CONCEPTS.md#2-pools) | `pool/<name>` | wiele żądań naraz, każde na osobnym telefonie | 3 zadania w 9.9 s zamiast 23.8 s na jednym telefonie |
| [Super Borg](docs/CONCEPTS.md#3-super-borg-pool-with-a-phone-as-orchestrator) | `pool/<name>` (`superborg`) | orkiestrator dzieli jedno żądanie między telefony | ~2 min na żądanie z trzech części |
| [Joby](docs/CONCEPTS.md#5-jobs) | `pbctl jobs` | długa, wieloetapowa praca w tle | 12 dokumentów w ~70 min na 3 telefonach |
| [Agent + MCP](docs/CONCEPTS.md#6-an-agent-drives-the-cluster-opencode--mcp) | `pbctl mcp`, opencode | mocny model planuje, telefony wykonują poszczególne kawałki | jak w pulach i jobach |
| [Benchmark modeli](docs/CONCEPTS.md#7-benchmarks-to-choose-models-and-phones) | `pbctl mmb` | każdy telefon mierzy każdy model, który się na nim mieści | 65 wyników, 19 modeli, 4 telefony |
| [Big Brain](docs/CONCEPTS.md#8-big-brain-one-large-model-across-phones) | `pool/<name>` (`bigbrain`) | telefony wspólnie trzymają **jeden** model, za duży dla każdego z osobna | gpt-oss-20b z prędkością 2.8 tok/s, 30B MoE: 2.57 |

Wszystkie tryby poza Big Brain sprawiają, że klaster robi **więcej naraz** modelami,
które mieszczą się na jednym telefonie. Big Brain uruchamia **większy model**, obsługuje jedno żądanie
naraz i zabiera swoje telefony z pozostałych trybów.

Klaster produkcyjny: Pixel 8 Pro (12 GB), OnePlus 10 Pro (12 GB), POCO F3 (8 GB), Xiaomi Mi 8 (6 GB), Xiaomi MI 9 (6 GB).

<a id="one-phone-per-request"></a>

## Jeden telefon na żądanie

[![Droga żądania: uwierzytelnianie sprawdza klucz API lub tryb dostępu; model jest ustalany z auto, id modelu, node/alias lub pool/name; opcjonalny router semantyczny klasyfikuje żądania auto; kandydatami są telefony w stanie ACTIVE, gotowe, nie w trakcie drain, w których mieści się kontekst; picker trzyma sesję na tym samym telefonie (affinity, przypięcie na 30 min), przelewa ruch dalej przy 2 dodatkowych żądaniach w toku i omija telefony rozgrzane do 75 °C; gateway przekazuje żądanie i strumieniuje odpowiedź. Wczesne odrzucenia to 401/403, 404 i 400. Telefon, który zawiedzie przed pierwszym bajtem, idzie na 30 s do schłodzenia, a żądanie jest raz ponawiane gdzie indziej; w przeciwnym razie 502 backends_failed lub 503 busy.](assets/diagrams/gateway-routing.png)](assets/diagrams/src/gateway-routing.svg)

Gateway wysyła każde żądanie do najmniej obciążonego i najchłodniejszego telefonu. Sesja
zostaje na telefonie, który trzyma jej prompt cache, a gdy telefon się zawiesi, gateway
przełącza ruch na inny. Gdy włączony jest [router semantyczny](docs/OPERATIONS.md#semantic-router-experimental) (po angielsku),
jeden telefon najpierw przypisuje każde żądanie `auto` do klasy (prosty czat,
programowanie, rozumowanie, …), a gateway kieruje je do puli lub telefonu tej klasy.

| Pomiar | Wynik |
|---|---|
| Generowanie, OnePlus 10 Pro: 0.5B / 1.5B / 4B / 8B (Q4_K_M) | 29.0 / 13.3 / 4.6 / 2.9 tok/s |
| opencode, nowa sesja vs kolejna tura (session affinity, *emulated*) | 115 s vs 3 s |
| Zamrożenie telefonu pod obciążeniem (*emulated*) | 0 nieudanych żądań na 1138 |
| Router semantyczny, Pixel 8 Pro, Qwen3-4B, 6 klas | 11 z 12 poprawnie, 1.7–2.7 s na decyzję |

Więcej: [modele na Mi 8](docs/BENCHMARKS.md#models-on-the-mi-8),
[failover](docs/BENCHMARKS.md#failover-under-load),
[affinity i prompt cache](docs/BENCHMARKS.md#session-affinity-and-the-prompt-cache),
[klasyfikator routera](docs/BENCHMARKS.md#semantic-router-classifier).

<a id="pools-and-super-borg"></a>

## Pule i Super Borg

[![Super Borg: klient wysyła jedno żądanie czatu do pool/name z routing=superborg. Gateway przekazuje je telefonowi-orkiestratorowi, wybranemu najpierw według modelu z tagiem tools, potem rozmiaru, potem szybkości, który dostaje narzędzie delegate. Zlecone zadania wykonują się równolegle na telefonach-workerach (max_tokens 512, wynik do 3000 bajtów, jedno ponowienie) i wracają jako wiadomości tool. Po maksymalnie dwóch rundach delegowania ostatnia runda, już bez narzędzi, musi udzielić odpowiedzi; postęp jest strumieniowany jako reasoning_content. Rolę orkiestratora może przejąć zewnętrzny orkiestrator.](assets/diagrams/superborg-delegate.png)](assets/diagrams/src/superborg-delegate.svg)

**Pula** to nazwany zestaw telefonów, wybranych według aliasu, modelu, klasy lub szybkości.
Przy routingu `spread` każde z równoległych żądań dostaje własny telefon. Pula
**Super Borg** odpowiada jak pojedynczy model: jej orkiestrator dzieli
żądanie na podzadania, a pozostałe telefony równolegle nad nimi pracują.
Orkiestratorem może być telefon albo zewnętrzny model na desktopie lub w API.

```sh
pbctl pools set fast nodes=pixel,poco,mi8                          # pool/fast: one phone per request
pbctl pools set writer routing=superborg nodes=oneplus,poco,pixel   # pool/writer: one answer from many phones
```

| Żądanie | Konfiguracja | Czas |
|---|---|---|
| Trzy zadania agenta bez narzędzi, równolegle | `pool/fast` vs kolejka na `node/mi8` | 9.9 s vs 23.8 s |
| Żądanie z trzech części (wiersz, tłumaczenie, trzy fakty) | Super Borg, orkiestrator Qwen3-4B na POCO, 2 workery | ~2 min |

Szczegóły (po angielsku): [pule](docs/CONCEPTS.md#2-pools),
[Super Borg](docs/CONCEPTS.md#3-super-borg-pool-with-a-phone-as-orchestrator),
[zewnętrzny orkiestrator](docs/CONCEPTS.md#4-super-borg-pool-with-an-external-orchestrator),
[czasy](docs/BENCHMARKS.md#super-borg-and-jobs-observed-timings).

<a id="jobs-and-agents"></a>

## Joby i agenci

[![Joby Super Borg: job startuje z pbctl jobs new, z narzędzia start_job w czacie Super Borg albo z job_start w MCP. Kolejka w kontrolerze wykonuje jeden job naraz, a jego stan trzyma na dysku. Każdy krok buduje zwięzły widok joba, wykonuje jedno bezstanowe wywołanie orkiestratora, które musi wywołać dokładnie jedno narzędzie (plan_tasks, delegate, write_doc, read_doc, ask_user, finish), i zapisuje wyniki jako dokumenty. delegate uruchamia zadania równolegle na telefonach-workerach z modelami od 1.5B wzwyż. Job czeka przy ask_user albo po 80 krokach, kończy się po dwukrotnym wywołaniu finish i kończy błędem po 5 nieudanych krokach z rzędu.](assets/diagrams/jobs-loop.png)](assets/diagrams/src/jobs-loop.svg)

**Job** to długa, wieloetapowa praca na puli Super Borg, z listą zadań i
dokumentami, które przechowuje kontroler. Dzięki `pbctl mcp` agent taki jak
opencode używa klastra jako zestawu narzędzi: zadaje pytanie, rozdziela zadania równolegle,
głosuje i uruchamia joby. Mocny model główny planuje, a telefony wykonują poszczególne kawałki.

```sh
pbctl jobs new pool=writer "A 12-chapter story about a lighthouse keeper"
pbctl opencode init        # opencode agents + the pbctl mcp server entry
```

| Praca | Czas |
|---|---|
| Opowiadanie z 12 dokumentów (plan, konspekt, rozdziały) na 3 telefonach równolegle | ~70 min, 4 dokumenty na telefon |
| Jeden krok orkiestratora, Qwen3-8B na OnePlusie, prompt 2–3k tokenów | 5–10 min |

Szczegóły (po angielsku): [joby](docs/CONCEPTS.md#5-jobs),
[agent + MCP](docs/CONCEPTS.md#6-an-agent-drives-the-cluster-opencode--mcp),
[narzędzia MCP](docs/OPERATIONS.md#the-cluster-as-mcp-tools).

<a id="big-brain"></a>

## Big Brain

[![Big Brain: klient wywołuje pool/brain. Na hoście gateway wpuszcza jedno żądanie naraz, a drugiemu, równoczesnemu, odpowiada 503 busy. Head, czyli llama-server zbudowany z obsługą RPC (--rpc phone1,phone2 -ngl 99 -ts), działa na 127.0.0.1:18200+, nie trzyma żadnych wag i przy ładowaniu wypycha je na telefony. Przez USB i adb forward każdy telefon uruchamia ggml-rpc-server i trzyma część warstw o rozmiarze równym wolnej pamięci RAM minus 900 MiB; każdy token przechodzi kolejno przez wszystkie części. Supervisor przeprowadza pulę przez stany preparing, loading i ready albo error, gdy model się nie mieści.](assets/diagrams/bigbrain-rpc.png)](assets/diagrams/src/bigbrain-rpc.svg)

Pula Big Brain uruchamia jeden model z katalogu, który jest za duży dla każdego
pojedynczego telefonu, rozkładając go na pamięć RAM kilku telefonów przez llama.cpp RPC. Taką pulę tworzysz
w panelu przez **Pools → Add Big Brain**, który pokazuje, czy model się
zmieści, albo za pomocą `pbctl`:

```sh
pbctl pools set brain routing=bigbrain model=qwen3-30b-a3b-2507-ud-q3_k_xl nodes=pixel,oneplus
```

| Model | Telefony | Prędkość | Ładowanie |
|---|---|---|---|
| gpt-oss-20b MXFP4 (12.1 GB, MoE) | 2 | **2.6–2.8** tok/s | 9 min |
| Qwen3-30B-A3B Q3 (13.8 GB, MoE) | 2 / 5 | **2.57** / 1.66 tok/s | 4–11 min |
| Qwen3-32B Q4_K_M (19.8 GB, dense) | 4 / 5 | 0.89 / 0.75 tok/s | 12 min |

Dokładanie telefonów spowalnia model, bo każdy token przechodzi przez
telefony po kolei: używaj jak najmniejszej liczby jak największych telefonów, na których model się mieści,
i wybieraj modele MoE. Pełne wyniki (po angielsku):
[BENCHMARKS.md](docs/BENCHMARKS.md#big-brain-one-model-across-phones) oraz
[issue #6](https://github.com/dzaczek/phoneborg/issues/6).

<a id="a-new-era-tv-boxes"></a>

## Nowa era: przystawki TV

> *Kolektyw wyrósł z szuflady. Przystawki Android TV są teraz
> asymilowane przez sieć. Thermomix w kuchni jest objęty
> skanowaniem dalekiego zasięgu.*

Od 2026-11-21 PhoneBorg asymiluje także przystawki Android TV, które nie mają
portu USB w trybie urządzenia i obsługują adb przez sieć. `pcprov watch -scan` co dwie minuty sprawdza
adres IP, zakres lub podsieć i łączy się z każdą nową przystawką z włączonym debugowaniem
sieciowym; od tego momentu jest ona provisionowana tak samo jak telefon:

```sh
pcprov watch -model models/qwen2.5-0.5b-instruct-q4_k_m.gguf -scan 192.168.50.0/24
```

Pierwszy dron, NVIDIA Shield TV (2017, 3 GB), osiągnął stan `ACTIVE` mniej więcej
30 s po starcie pcprov. Z `pcprov slim`, które zna już aplikacje telewizyjne,
serwuje LFM2-350M z prędkością 17.9 tok/s, a Qwen2.5-0.5B z prędkością 10.3 tok/s. Trzymaj
przystawki w osobnej sieci: wszystko, co ma tam otwarte adb, zostanie podłączone.
Szczegóły, porady zakupowe i pomiary (po angielsku): [docs/TVBOXES.md](docs/TVBOXES.md).

<a id="model-benchmark-mmb"></a>

## Benchmark modeli (MMB)

MMB ładuje każdy model, który mieści się na wybranych telefonach, i na każdym z nich mierzy czas ładowania,
czas do pierwszego tokena oraz szybkość przetwarzania promptu i generowania. W przebiegu na 4 telefonach
19 modeli dało 65 wyników bez ani jednego błędu
([tabele](docs/BENCHMARKS.md#multi-model-benchmark-four-phones), po angielsku).

![Panel WWW: wyniki MMB jako tabela telefony × modele](docs/images/panel-mmb.png)

<a id="platform-features"></a>

## Funkcje platformy

| Funkcja | Co robi |
|---|---|
| Zero-touch provisioning | `pcprov watch` provisionuje każdy telefon zaraz po podłączeniu, wybiera najszybszy build llama.cpp obsługiwany przez jego CPU i przywraca zerwane połączenia adb |
| Inwentarz wykrywany w trakcie działania | agent odczytuje SoC, rdzenie, RAM, baterię i temperaturę w czasie działania; nic nie jest zaszyte na sztywno dla konkretnego modelu telefonu |
| Cykl życia node'a | heartbeaty przeprowadzają każdy telefon przez `BENCHMARKING → ACTIVE → SUSPECT → OFFLINE`, a telefon wraca do pracy automatycznie |
| Jeden gateway zgodny z OpenAI | czat i completions ze strumieniowaniem, session affinity, failover i routing omijający gorące i wolne telefony; do tego API Ollamy |
| Katalog i rozmieszczanie modeli | dodawanie plików GGUF z Hugging Face; telefony pobierają je przez USB i przełączają się na nie, z doborem do ilości RAM |
| Poziomy wydajności | zmierzona przepustowość pamięci każdego telefonu pozwala przewidzieć szybkość każdego modelu i nie dopuszcza zbyt wolnych przydziałów |
| Zarządzanie | CLI `pbctl` i wbudowany panel WWW: drain, aliasy, pule, klucze API (przechowywane jako hashe), ustawienia gatewaya, zużycie per klucz i per node |
| Zewnętrzne silniki jako node'y | Mac lub PC z LM Studio, oMLX, Ollamą albo llama-server dołącza za tym samym gatewayem |
| Obserwowalność | logi w JSON, metryki `phoneborg_*` i dashboardy Grafany, dostępne także w panelu |
| Testy bez telefonów | emulowane telefony z Androidem (redroid) sterowane przez prawdziwe adb |

![Panel WWW PhoneBorg: przegląd](docs/images/panel-overview.png)

Więcej zrzutów ekranu panelu WWW i Grafany (po angielsku): [OPERATIONS.md](docs/OPERATIONS.md#screenshots).

<a id="quick-start"></a>

## Szybki start

[![Od jednego polecenia do telefonu serwującego model: install.sh host konfiguruje jednostki systemd dla kontrolera i pcprov, a install.sh docker uruchamia te same usługi w docker compose; w obu przypadkach startuje kontroler na :18080 i :11434, pcprov watch oraz opcjonalnie Prometheus i Grafana. Na telefonie podłączasz kabel USB, włączasz debugowanie USB i stukasz Zezwól. Następnie pcprov wykonuje check-abi, adb-reverse, push, push-runtime i restart-agent, a node-agent rejestruje się, robi sobie benchmark i przechodzi w stan ACTIVE.](assets/diagrams/install-flow.png)](assets/diagrams/src/install-flow.svg)

**Jedno polecenie na Debianie lub Ubuntu** (PC, NUC albo maszyna wirtualna z przekazaniem
USB). Instaluje wszystko, uruchamia usługi i wypisuje
adres panelu. Uruchom je jako zwykły użytkownik, nie jako root:

```sh
curl -fsSL https://raw.githubusercontent.com/dzaczek/phoneborg/main/deploy/install.sh | bash -s -- host
```

Użyj `docker` zamiast `host`, aby uruchomić ten sam klaster w kontenerach Dockera.
Potem włącz debugowanie USB na telefonie, podłącz go i stuknij **Zezwól** (Allow). Na telefonie
niczego nie instalujesz sam: provisioner wgrywa przez USB agenta,
llama.cpp i pierwszy model. Szczegóły (po angielsku):
[INSTALL.md](docs/INSTALL.md#installer). Jeśli wolisz krok po kroku:
[QUICKSTART.md](docs/QUICKSTART.md) (klaster testowy z jednym lub dwoma telefonami)
albo [INSTALL.md](docs/INSTALL.md) (stała instalacja jako usługi).
Przystawka TV nie potrzebuje USB: włącz na niej debugowanie sieciowe i zajrzyj do
[docs/TVBOXES.md](docs/TVBOXES.md#network-discovery).

Telefony: ARM64 z Androidem i co najmniej 4 GB RAM; które telefony i modele pasują:
[REAL_PHONES.md](docs/REAL_PHONES.md). **Emulowane telefony** z Prometheusem
i Grafaną ([DEV_EMULATION.md](docs/DEV_EMULATION.md)):

```sh
make agent pcprov cluster-up
make e2e                                      # provisioning, serving, failover, recovery
```

<a id="managing-the-cluster"></a>

## Zarządzanie klastrem

Wszystko, co robi panel WWW, `pbctl` robi z konsoli. Skonfiguruj go raz
na hoście:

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

[Przewodnik po pbctl](docs/PBCTL.md) (po angielsku) zawiera przepisy krok po kroku dla każdego zadania:

| Chcę… | Przewodnik |
|---|---|
| sprawdzić klaster i nazwać telefony | [Check the cluster](docs/PBCTL.md#check-the-cluster-and-name-the-phones) |
| dodać model i rozmieścić go na telefonach | [Add a model](docs/PBCTL.md#add-a-model-and-put-it-on-phones) |
| uruchomić równoległych agentów na puli | [A pool for parallel agents](docs/PBCTL.md#a-pool-for-parallel-agents) |
| dostać jedną odpowiedź z wielu telefonów albo uruchomić długi job | [Super Borg and jobs](docs/PBCTL.md#one-answer-from-many-phones-and-long-jobs) |
| uruchomić model większy niż którykolwiek telefon | [Big Brain](docs/PBCTL.md#a-model-bigger-than-any-phone) |
| udostępnić gateway innym maszynom | [API keys](docs/PBCTL.md#let-other-machines-use-the-gateway) |
| wyłączyć telefon na czas konserwacji | [Drain](docs/PBCTL.md#take-a-phone-out-for-maintenance) |
| kierować `auto` według trudności | [Semantic router](docs/PBCTL.md#route-auto-by-difficulty) |
| dobrać najlepszy model dla każdego telefonu | [MMB](docs/PBCTL.md#pick-the-best-model-for-each-phone) |
| korzystać z klastra w opencode | [opencode](docs/PBCTL.md#use-the-cluster-from-opencode) |

Wszystkie polecenia są w [dokumentacji poleceń](docs/PBCTL.md#command-reference).
Dronów nie trzeba prosić dwa razy.

<a id="documentation"></a>

## Dokumentacja

Wszystkie poniższe dokumenty są po angielsku.

| Dokument | Do czego |
|---|---|
| [docs/README.md](docs/README.md) | indeks według odbiorców i zadań |
| [docs/QUICKSTART.md](docs/QUICKSTART.md) | szybka ścieżka: klaster testowy z jednym lub dwoma telefonami |
| [docs/CONCEPTS.md](docs/CONCEPTS.md) | sposoby korzystania z klastra, z zaletami, wadami i zmierzonymi wynikami |
| [docs/REAL_PHONES.md](docs/REAL_PHONES.md) | wybór, przygotowanie, provisioning i rozwiązywanie problemów z prawdziwymi telefonami |
| [docs/OPERATIONS.md](docs/OPERATIONS.md) | utrzymanie klastra: żądania, panel WWW, `pbctl`, modele, pule, klucze, monitoring |
| [docs/PBCTL.md](docs/PBCTL.md) | wszystkie polecenia `pbctl`, pogrupowane według zadań, z przykładami |
| [docs/DEV_EMULATION.md](docs/DEV_EMULATION.md) | środowisko deweloperskie z emulowanymi telefonami, testy e2e i obciążeniowe |
| [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) | jak to działa: komponenty, routing, rozmieszczanie modeli, porty, bezpieczeństwo |
| [docs/BENCHMARKS.md](docs/BENCHMARKS.md) | wszystkie pomiary, z konfiguracją i metodyką |
| [docs/TVBOXES.md](docs/TVBOXES.md) | przystawki Android TV: wykrywanie w sieci, porady zakupowe, pomiary Shielda |
| [docs/DECISIONS.md](docs/DECISIONS.md) | rejestr decyzji architektonicznych (ADR-001..038) |

<a id="repository-layout"></a>

## Struktura repozytorium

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

## Powiązane prace

- [AI models may be capable of self-replicating without access to a datacenter](https://www.anthropic.com/research/self-replicating-ai)
  (Anthropic Frontier Red Team, 2026-10-12). Badanie bezpieczeństwa dotyczące modeli
  rozprzestrzeniających się po tanich, słabo zabezpieczonych urządzeniach. W ich demo model 26B
  jest rozłożony na 15 noname'owych przystawek Android TV (po ~$55 sztuka), według tego samego pomysłu dzielenia warstw
  co w [Big Brain](#big-brain). To także przypomnienie, dlaczego PhoneBorg trzyma
  telefony na USB, gateway domyślnie lokalnie, a sieciowe adb (przystawki TV)
  tylko na wyraźne życzenie i wyłącznie w podsieciach podanych w `-scan`.
- [llama.cpp](https://github.com/ggml-org/llama.cpp): silnik inferencji na
  każdym telefonie, a jego backend RPC napędza Big Brain.

## Licencja

[Apache License 2.0](LICENSE).
