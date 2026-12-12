// Package controller holds node membership state and the HTTP API.
package controller

import (
	"errors"
	"log/slog"
	"maps"
	"regexp"
	"slices"
	"sort"
	"strings"
	"sync"
	"time"

	"github.com/dzaczek/phoneborg/proto"
)

var ErrUnknownNode = errors.New("unknown node")

// Registry is the in-memory source of truth for node membership. A single
// controller is assumed; consensus is deliberately out of scope for now.
type Registry struct {
	mu           sync.Mutex
	nodes        map[string]*proto.Node
	drained      map[string]bool   // by node id; survives re-registration and Forget
	aliases      map[string]string // node id -> alias; survives re-registration and Forget
	accel        map[string]string // node id -> GPU/NPU mode (ADR-038); survives like aliases
	now          func() time.Time
	suspectAfter time.Duration
	offlineAfter time.Duration
	onTransition func(id string, from, to proto.NodeState)
	log          *slog.Logger
}

func NewRegistry(suspectAfter, offlineAfter time.Duration, log *slog.Logger) *Registry {
	return &Registry{
		nodes:        map[string]*proto.Node{},
		drained:      map[string]bool{},
		aliases:      map[string]string{},
		accel:        map[string]string{},
		now:          time.Now,
		suspectAfter: suspectAfter,
		offlineAfter: offlineAfter,
		onTransition: func(string, proto.NodeState, proto.NodeState) {},
		log:          log,
	}
}

// setState must be called with mu held.
func (r *Registry) setState(n *proto.Node, to proto.NodeState, reason string) {
	from := n.State
	if from == to {
		return
	}
	n.State = to
	r.log.Info("node state transition", "node_id", n.ID, "from", from, "to", to, "reason", reason)
	r.onTransition(n.ID, from, to)
}

// Register adds a node or re-admits a known one. A re-registration resets the
// benchmark, since the node restarted and will benchmark again.
func (r *Registry) Register(req proto.RegisterRequest, remoteAddr string) *proto.Node {
	r.mu.Lock()
	defer r.mu.Unlock()
	now := r.now()
	n, ok := r.nodes[req.NodeID]
	if !ok {
		n = &proto.Node{ID: req.NodeID, RegisteredAt: now}
		r.nodes[req.NodeID] = n
	}
	n.Inventory = req.Inventory
	n.RemoteAddr = remoteAddr
	n.Benchmark = nil
	n.LastSeen = now
	r.setState(n, proto.StateBenchmarking, "register")
	return n
}

func (r *Registry) ReportBenchmark(rep proto.BenchmarkReport) error {
	r.mu.Lock()
	defer r.mu.Unlock()
	n, ok := r.nodes[rep.NodeID]
	if !ok {
		return ErrUnknownNode
	}
	b := rep.Benchmark
	n.Benchmark = &b
	n.LastSeen = r.now()
	r.setState(n, proto.StateActive, "benchmark complete")
	return nil
}

// Heartbeat returns ErrUnknownNode when the controller has no record of the
// node (e.g. after a controller restart); the agent then re-registers.
func (r *Registry) Heartbeat(hb proto.Heartbeat) error {
	r.mu.Lock()
	defer r.mu.Unlock()
	n, ok := r.nodes[hb.NodeID]
	if !ok {
		return ErrUnknownNode
	}
	n.LastHeartbeat = &hb
	n.LastSeen = r.now()
	if n.State == proto.StateSuspect || n.State == proto.StateOffline {
		if n.Benchmark != nil {
			r.setState(n, proto.StateActive, "heartbeat resumed")
		} else {
			r.setState(n, proto.StateBenchmarking, "heartbeat resumed")
		}
	}
	return nil
}

// Sweep demotes nodes whose heartbeats stopped. Call it periodically.
func (r *Registry) Sweep() {
	r.mu.Lock()
	defer r.mu.Unlock()
	now := r.now()
	for _, n := range r.nodes {
		age := now.Sub(n.LastSeen)
		switch {
		case age >= r.offlineAfter:
			r.setState(n, proto.StateOffline, "no heartbeat for "+age.Round(time.Second).String())
		case age >= r.suspectAfter && n.State != proto.StateOffline:
			r.setState(n, proto.StateSuspect, "no heartbeat for "+age.Round(time.Second).String())
		}
	}
}

// Snapshot returns copies sorted by ID, safe to use without the lock.
func (r *Registry) Snapshot() []proto.Node {
	r.mu.Lock()
	defer r.mu.Unlock()
	return r.snapshot()
}

// snapshot must be called with mu held.
func (r *Registry) snapshot() []proto.Node {
	out := make([]proto.Node, 0, len(r.nodes))
	for _, n := range r.nodes {
		c := *n
		c.Alias = r.aliases[n.ID]
		out = append(out, c)
	}
	sort.Slice(out, func(i, j int) bool { return out[i].ID < out[j].ID })
	return out
}

// View returns Snapshot and the drained node ids, read under one lock.
func (r *Registry) View() ([]proto.Node, map[string]bool) {
	r.mu.Lock()
	defer r.mu.Unlock()
	nodes := r.snapshot()
	drained := make(map[string]bool, len(r.drained))
	for id := range r.drained {
		drained[id] = true
	}
	return nodes, drained
}

// SetDrained drains or undrains a node. A drained node gets no new inference
// requests. The flag is kept by node id, so it survives the node
// re-registering or being forgotten. Draining needs a known node (to catch
// typos); undraining also accepts an id that is only remembered as drained.
func (r *Registry) SetDrained(id string, drained bool) error {
	r.mu.Lock()
	defer r.mu.Unlock()
	if _, known := r.nodes[id]; !known && (drained || !r.drained[id]) {
		return ErrUnknownNode
	}
	if drained {
		r.drained[id] = true
	} else {
		delete(r.drained, id)
	}
	return nil
}

// Forget removes a node. If it is still alive, its next heartbeat gets
// ErrUnknownNode and it registers again.
func (r *Registry) Forget(id string) error {
	r.mu.Lock()
	defer r.mu.Unlock()
	if _, ok := r.nodes[id]; !ok {
		return ErrUnknownNode
	}
	delete(r.nodes, id)
	return nil
}

var (
	ErrAliasInvalid = errors.New(`alias must match ^[a-z0-9][a-z0-9-]{0,31}$, must not start with "pool" and must not be "auto"`)
	ErrAliasTaken   = errors.New("alias is used by another node (as its alias or id)")
)

// nameRE is the syntax of node aliases and pool names (ADR-014).
var nameRE = regexp.MustCompile(`^[a-z0-9][a-z0-9-]{0,31}$`)

// validAlias reports whether a is a usable node alias.
func validAlias(a string) bool {
	return nameRE.MatchString(a) && !strings.HasPrefix(a, "pool") && a != "auto"
}

// SetAlias names a node; "" clears the alias. Aliases are unique and never
// equal another node's id. Like drain flags they are kept by node id, so
// they survive re-registration and Forget. Setting needs a known node;
// clearing also accepts an id that is only remembered by its alias.
func (r *Registry) SetAlias(id, alias string) error {
	r.mu.Lock()
	defer r.mu.Unlock()
	if _, known := r.nodes[id]; !known && (alias != "" || r.aliases[id] == "") {
		return ErrUnknownNode
	}
	if alias == "" {
		delete(r.aliases, id)
		return nil
	}
	if !validAlias(alias) {
		return ErrAliasInvalid
	}
	if _, isNode := r.nodes[alias]; isNode && alias != id {
		return ErrAliasTaken
	}
	for other, a := range r.aliases {
		if a == alias && other != id {
			return ErrAliasTaken
		}
	}
	r.aliases[id] = alias
	return nil
}

// Aliases returns a copy of the aliases by node id.
func (r *Registry) Aliases() map[string]string {
	r.mu.Lock()
	defer r.mu.Unlock()
	out := make(map[string]string, len(r.aliases))
	for id, a := range r.aliases {
		out[id] = a
	}
	return out
}

// LoadAliases replaces the aliases, e.g. with the persisted ones at startup.
// Entries that are not valid aliases are dropped.
func (r *Registry) LoadAliases(aliases map[string]string) {
	r.mu.Lock()
	defer r.mu.Unlock()
	r.aliases = map[string]string{}
	for id, a := range aliases {
		if validAlias(a) {
			r.aliases[id] = a
		}
	}
}

// ErrAccelUnsupported: the node did not report the GPU/NPU mode (ADR-038).
var ErrAccelUnsupported = errors.New(`accel must be "cpu" or one of the modes the node reports (inventory.accel)`)

// SetAccel sets a node's GPU/NPU mode (ADR-038); "" or "cpu" clears it. A
// mode must be one the node's Snapdragon build reported at registration.
func (r *Registry) SetAccel(id, mode string) error {
	r.mu.Lock()
	defer r.mu.Unlock()
	n, known := r.nodes[id]
	if !known {
		return ErrUnknownNode
	}
	if mode == "" || mode == "cpu" {
		delete(r.accel, id)
		return nil
	}
	if !slices.Contains(n.Inventory.Accel, mode) {
		return ErrAccelUnsupported
	}
	r.accel[id] = mode
	return nil
}

// Accel returns a node's GPU/NPU mode; "" = CPU.
func (r *Registry) Accel(id string) string {
	r.mu.Lock()
	defer r.mu.Unlock()
	return r.accel[id]
}

// Accels returns a copy of the GPU/NPU modes by node id.
func (r *Registry) Accels() map[string]string {
	r.mu.Lock()
	defer r.mu.Unlock()
	return maps.Clone(r.accel)
}

// LoadAccels replaces the GPU/NPU modes, e.g. with the persisted ones at
// startup. They are checked against a node's modes when it is set, not here:
// nodes register after the controller starts.
func (r *Registry) LoadAccels(accel map[string]string) {
	r.mu.Lock()
	defer r.mu.Unlock()
	r.accel = maps.Clone(accel)
	if r.accel == nil {
		r.accel = map[string]string{}
	}
}

// Lookup finds a node id by alias, then by id. A forgotten node that still
// has an alias is found too.
func (r *Registry) Lookup(name string) (string, bool) {
	r.mu.Lock()
	defer r.mu.Unlock()
	for id, a := range r.aliases {
		if a == name {
			return id, true
		}
	}
	_, ok := r.nodes[name]
	return name, ok
}
