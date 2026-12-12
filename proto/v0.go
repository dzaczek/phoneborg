// Package proto defines the controller <-> node wire types.
//
// v0 is JSON over HTTP (see docs/DECISIONS.md ADR-002). The field set is kept
// protobuf-friendly (flat, explicit units) so it can move to Protobuf/gRPC
// with mTLS without changing semantics.
package proto

import "time"

const (
	PathRegister  = "/v1/register"
	PathBenchmark = "/v1/benchmark"
	PathHeartbeat = "/v1/heartbeat"
	PathNodes     = "/v1/nodes"
)

// Inventory is discovered on the device at runtime. Nothing here is hard-coded
// per phone model.
type Inventory struct {
	Manufacturer     string `json:"manufacturer"`
	Model            string `json:"model"`
	SoC              string `json:"soc"`
	ABI              string `json:"abi"`
	AndroidRelease   string `json:"android_release"`
	SDK              int    `json:"sdk"`
	CPUCores         int    `json:"cpu_cores"`       // effective cores, respects cgroup cpu.max
	RAMTotalBytes    uint64 `json:"ram_total_bytes"` // min(MemTotal, cgroup memory.max)
	StorageFreeBytes uint64 `json:"storage_free_bytes"`
	AgentVersion     string `json:"agent_version"`

	// Firmware, from getprop (ADR-030); empty when unknown.
	Brand            string `json:"brand,omitempty"`             // ro.product.brand
	Device           string `json:"device,omitempty"`            // ro.product.device, the codename (e.g. "dipper")
	BuildID          string `json:"build_id,omitempty"`          // ro.build.id
	BuildDisplay     string `json:"build_display,omitempty"`     // ro.build.display.id
	BuildIncremental string `json:"build_incremental,omitempty"` // ro.build.version.incremental (Xiaomi: the MIUI/HyperOS version)
	SecurityPatch    string `json:"security_patch,omitempty"`    // ro.build.version.security_patch, YYYY-MM-DD
	LineageVersion   string `json:"lineage_version,omitempty"`   // ro.lineage.version, set on LineageOS
	Bootloader       string `json:"bootloader,omitempty"`        // "locked", "unlocked" or "" (unknown)

	// Accel lists the GPU/NPU modes this node's Snapdragon llama-server
	// supports ("gpu", "npu", "gpu+npu"), from its --list-devices (ADR-038).
	// Empty = CPU only.
	Accel []string `json:"accel,omitempty"`
}

// Benchmark is a self-reported capability score. Kind identifies the method so
// scores from different methods are never compared directly.
type Benchmark struct {
	Kind             string  `json:"kind"`
	CPUGFLOPS        float64 `json:"cpu_gflops"`
	MemBandwidthGBps float64 `json:"mem_bandwidth_gbps"`
	DurationMs       int64   `json:"duration_ms"`
}

type RegisterRequest struct {
	NodeID    string    `json:"node_id"`
	Inventory Inventory `json:"inventory"`
}

type RegisterResponse struct {
	NodeID               string `json:"node_id"`
	HeartbeatIntervalSec int    `json:"heartbeat_interval_sec"`
}

type BenchmarkReport struct {
	NodeID    string    `json:"node_id"`
	Benchmark Benchmark `json:"benchmark"`
}

// Heartbeat carries fast-changing runtime state. Pointer fields are nil when
// the device does not expose the value (e.g. no readable thermal zones).
type Heartbeat struct {
	NodeID        string   `json:"node_id"`
	RAMAvailBytes uint64   `json:"ram_avail_bytes"`
	Load1         float64  `json:"load1"`
	TemperatureC  *float64 `json:"temperature_c,omitempty"`
	BatteryLevel  *int     `json:"battery_level,omitempty"`
	UptimeSec     int64    `json:"uptime_sec"`
	// Runtime is nil when the node serves no model.
	Runtime *RuntimeStatus `json:"runtime,omitempty"`
}

// HeartbeatResponse is the body of a 200 reply to POST /v1/heartbeat. A
// controller may still answer 204 (no desired state); agents must accept
// both (see ADR-012).
type HeartbeatResponse struct {
	Desired *DesiredRuntime `json:"desired,omitempty"` // nil = keep current runtime
}

// DesiredRuntime is what the controller wants the node to serve.
type DesiredRuntime struct {
	ModelID   string `json:"model_id"` // catalog id; also the served model name (llama-server -a)
	URL       string `json:"url"`      // path on the controller, e.g. "/v1/model-files/<model_id>"
	SHA256    string `json:"sha256"`
	SizeBytes int64  `json:"size_bytes"`
	// ResidentBytes is the weights actually kept resident, excluding tensors
	// llama.cpp reads sparsely (e.g. Gemma 3n's per-layer embeddings), from
	// the catalog's GGUF metadata (docs/DECISIONS.md ADR-012 addendum). 0 =
	// unknown, the agent uses SizeBytes.
	ResidentBytes int64  `json:"resident_bytes,omitempty"`
	CtxSize       int    `json:"ctx_size"` // requested context per slot; agent may lower it to fit RAM
	Slots         int    `json:"slots"`    // requested parallel slots (llama-server -np)
	KVType        string `json:"kv_type"`  // "f16" | "q8_0" | "auto" (auto: agent picks)
	Layers        int    `json:"layers"`   // GGUF metadata for the RAM estimate
	KVHeads       int    `json:"kv_heads"`
	HeadDim       int    `json:"head_dim"`
	// Mode ModeRPC lends the node's RAM to a Big Brain pool (ADR-034): the
	// agent stops llama-server and runs ggml-rpc-server on its serving port;
	// the other fields are unused. "" = serve ModelID.
	Mode string `json:"mode,omitempty"`
	// Prima is the node's place in a prima.cpp ring for Mode ModePrima
	// (ADR-037); the model fields above are the file to download. A value,
	// not a pointer, so DesiredRuntime stays comparable with ==.
	Prima PrimaRank `json:"prima,omitzero"`
	// Accel is the node's GPU/NPU mode (ADR-038): "gpu", "npu", "gpu+npu";
	// "" or "cpu" = the CPU build. The agent falls back to CPU if it fails.
	Accel string `json:"accel,omitempty"`
}

// ModePrima is DesiredRuntime.Mode for a Big Brain member of a prima.cpp
// pool (ADR-037), and RuntimeStatus.State while its worker listens.
const ModePrima = "prima"

// PrimaRank is a prima.cpp worker's place in the ring. Rank 0 is the
// controller's head, so workers are 1..World-1. Epoch identifies one start
// of the whole ring: a worker restarts when it changes, because a ring
// whose member restarted hangs.
type PrimaRank struct {
	World   int   `json:"world"`
	Rank    int   `json:"rank"`
	Epoch   int64 `json:"epoch"`
	CtxSize int   `json:"ctx_size"`
}

// ModeRPC is DesiredRuntime.Mode for a Big Brain member (ADR-034), and
// RuntimeStatus.State while its ggml-rpc-server listens.
const ModeRPC = "rpc"

// RuntimeStatus describes the node's inference server. The controller reaches
// it at AdvertiseHost:AdvertisePort; an empty host means "the controller's
// configured backend host" (the machine running adb, see ADR-003/ADR-006).
type RuntimeStatus struct {
	Engine        string `json:"engine"`
	Model         string `json:"model"`
	Ready         bool   `json:"ready"`
	AdvertiseHost string `json:"advertise_host,omitempty"`
	AdvertisePort int    `json:"advertise_port"`
	Restarts      int64  `json:"restarts"`
	Threads       int    `json:"threads"`
	CtxSize       int    `json:"ctx_size,omitempty"` // llama-server context window in tokens
	// GenTPS and PromptTPS come from a self-test the agent runs against its
	// own llama-server once it becomes ready (and again after each restart):
	// a fixed prompt, read from the response's `timings`. Zero means the
	// self-test has not completed yet or failed (see ADR-010). Unlike
	// Benchmark.CPUGFLOPS (a synthetic score measured before llama-server
	// starts), these are real llama.cpp tokens/s.
	GenTPS           float64   `json:"gen_tps,omitempty"`
	PromptTPS        float64   `json:"prompt_tps,omitempty"`
	SelfTestAt       time.Time `json:"self_test_at,omitempty"`
	ModelID          string    `json:"model_id,omitempty"`
	State            string    `json:"state,omitempty"`    // "serving" | "downloading" | "loading" | "error" | "idle" | "rpc"
	Progress         float64   `json:"progress,omitempty"` // 0..1 while downloading
	Error            string    `json:"error,omitempty"`
	Slots            int       `json:"slots,omitempty"`
	KVType           string    `json:"kv_type,omitempty"`
	RAMEstimateBytes int64     `json:"ram_estimate_bytes,omitempty"`
	// BudgetBytes is the agent's current memory budget (ADR-012's
	// MemoryBudget): what PlanMemory would have available if it switched
	// models right now. Reported every heartbeat whenever the agent has a
	// runtime configured, even before it serves a model, so the placement
	// planner can check fit against a node's real headroom instead of the
	// class heuristic.
	BudgetBytes int64 `json:"budget_bytes,omitempty"`
	// ModelBytes is the size of the file currently served, reported by the
	// agent from the file itself (not the catalog), so static-provisioned
	// nodes (pcprov -model, no controller catalog entry) also report it.
	// Combined with GenTPS/PromptTPS this gives the controller a node's
	// measured memory bandwidth (ADR-015): gen_tok_s x model_file_bytes is
	// roughly constant per phone.
	ModelBytes int64 `json:"model_bytes,omitempty"`
	// ResidentBytes is the served model's resident bytes (the last applied
	// DesiredRuntime.ResidentBytes, ADR-012 addendum): ModelBytes minus any
	// sparsely-accessed tensors. 0 = unknown (static mode, or an older
	// controller), in which case the controller's bandwidth estimate falls
	// back to ModelBytes.
	ResidentBytes int64 `json:"resident_bytes,omitempty"`
	// PrimaEpoch is the DesiredRuntime.Prima.Epoch the worker runs with,
	// reported with State ModePrima once it listens (ADR-037).
	PrimaEpoch int64 `json:"prima_epoch,omitempty"`
	// AccelError says why the desired GPU/NPU mode is not running (the node
	// fell back to CPU, ADR-038); "" = it runs, or none was asked for.
	AccelError string `json:"accel_error,omitempty"`
}

type NodeState string

const (
	StateBenchmarking NodeState = "BENCHMARKING"
	StateActive       NodeState = "ACTIVE"
	StateSuspect      NodeState = "SUSPECT" // missed heartbeats
	StateOffline      NodeState = "OFFLINE"
)

var AllStates = []NodeState{StateBenchmarking, StateActive, StateSuspect, StateOffline}

// Node is the controller's view of a node.
type Node struct {
	ID            string     `json:"id"`
	Alias         string     `json:"alias"` // operator-chosen name, "" = none; set by the controller (ADR-014)
	State         NodeState  `json:"state"`
	RemoteAddr    string     `json:"remote_addr"`
	Inventory     Inventory  `json:"inventory"`
	Benchmark     *Benchmark `json:"benchmark,omitempty"`
	LastHeartbeat *Heartbeat `json:"last_heartbeat,omitempty"`
	RegisteredAt  time.Time  `json:"registered_at"`
	LastSeen      time.Time  `json:"last_seen"`
}
