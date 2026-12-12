package controller

import (
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"os"
	"path/filepath"
	"slices"
	"sort"
	"strings"
	"sync"

	"github.com/prometheus/client_golang/prometheus"

	"github.com/dzaczek/phoneborg/controller/gateway"
	"github.com/dzaczek/phoneborg/controller/models"
	"github.com/dzaczek/phoneborg/proto"
)

// Virtual models, pools and node aliases (ADR-014).

// Pool routing values.
const (
	RoutingSpread   = "spread"   // least in-flight, then fastest; no session pinning
	RoutingAffinity = "affinity" // the gateway's normal policy
	// RoutingSuperborg makes the pool a Super Borg pool (ADR-022): an
	// orchestrator member delegates subtasks to the other members.
	RoutingSuperborg = gateway.KindSuperborg
)

// Pool statuses (ADR-027).
const (
	PoolReady       = "ready"
	PoolNoReadyNode = "no ready node"
	PoolDisabled    = "disabled"
)

// Eligibility reasons of pool members.
const (
	ReasonNotMember   = "not a member"
	ReasonClass       = "class not allowed"
	ReasonDrained     = "drained"
	ReasonHot         = "hot"
	ReasonSwitching   = "switching"
	ReasonNotReady    = "not ready"
	ReasonModel       = "model not allowed"
	ReasonBelowMinTPS = "below min_gen_tps"
	// ReasonOrchestratorOnly: an external orchestrator (ADR-029) is never a
	// pool member; a Super Borg pool uses it by naming it as orchestrator.
	ReasonOrchestratorOnly = "orchestrator only"
	poolPrefix             = gateway.KindPool + "/"
	nodePrefix             = gateway.KindNode + "/"
	routingFileVersion     = 1
)

// Pool is a named set of nodes that clients address as "pool/<name>".
type Pool struct {
	Name        string   `json:"name"`
	Description string   `json:"description"`
	Models      []string `json:"models"`      // allowed served models; empty = any
	Nodes       []string `json:"nodes"`       // aliases or node ids; empty = any
	Classes     []string `json:"classes"`     // device classes; empty = any
	MinGenTPS   float64  `json:"min_gen_tps"` // self-test generation tok/s; 0 = no limit
	Routing     string   `json:"routing"`     // RoutingSpread (default), RoutingAffinity, RoutingSuperborg or RoutingBigBrain
	// Orchestrator (alias or node id; "" = the member serving the largest
	// model) and Thinking configure a Super Borg pool; ignored otherwise.
	Orchestrator string `json:"orchestrator,omitempty"`
	Thinking     bool   `json:"thinking,omitempty"`
	// Model (a catalog id) and CtxSize (0 = 4096) configure a Big Brain
	// pool (ADR-034): the model split across Nodes; ignored otherwise.
	Model   string `json:"model,omitempty"`
	CtxSize int    `json:"ctx_size,omitempty"`
	// Backend runs the model across the nodes: BackendRPC (default, "") or
	// BackendPrima (ADR-037). Big Brain pools only.
	Backend string `json:"backend,omitempty"`
	// Spec turns on speculative decoding in the head (ADR-036): SpecOff
	// (default, ""), SpecDraft (Draft, a smaller catalog model run on the
	// host CPU) or SpecNgram (no model). SpecMax is the most tokens drafted
	// per round, 0 = 8. Big Brain pools only.
	Spec    string `json:"spec,omitempty"`
	Draft   string `json:"draft,omitempty"`
	SpecMax int    `json:"spec_max,omitempty"`
	// Disabled pools keep their settings but are not listed in /v1/models
	// and refuse requests (ADR-027).
	Disabled bool `json:"disabled,omitempty"`
	// ActiveOrchestrator is computed in responses for Super Borg pools: the
	// node that orchestrates now, "" when no member is ready.
	ActiveOrchestrator string `json:"active_orchestrator,omitempty"`
	// Status and StatusReason are computed in responses: PoolReady,
	// PoolNoReadyNode (with the reason) or PoolDisabled.
	Status       string `json:"status,omitempty"`
	StatusReason string `json:"status_reason,omitempty"`
	// Members is computed in responses and ignored in requests.
	Members []PoolMember `json:"members,omitempty"`
	// BigBrain is computed in responses for Big Brain pools.
	BigBrain *BigBrainStatus `json:"big_brain,omitempty"`
}

// PoolMember is one node's eligibility for a pool.
type PoolMember struct {
	NodeID   string `json:"node_id"`
	Alias    string `json:"alias"`
	Model    string `json:"model"`
	Eligible bool   `json:"eligible"`
	Reason   string `json:"reason"`
}

// Pools is the response of GET /admin/pools.
type Pools struct {
	Pools []Pool `json:"pools"`
}

// AliasUpdate is the body of PATCH /admin/nodes/{id}.
type AliasUpdate struct {
	Alias *string `json:"alias"`
}

// PrewarmRequest is the body of POST /admin/prewarm.
type PrewarmRequest struct {
	Target   string            `json:"target"`
	Messages []json.RawMessage `json:"messages"`
	Tools    json.RawMessage   `json:"tools,omitempty"`
}

// PrewarmResponse is the response of POST /admin/prewarm.
type PrewarmResponse struct {
	Results []gateway.PrewarmResult `json:"results"`
}

// RoutingState is what the routing file persists: node aliases by node id,
// pools, and each node's last known-good measured bandwidth (ADR-015).
type RoutingState struct {
	Aliases     map[string]string      `json:"aliases"`
	Pools       []Pool                 `json:"pools"`
	Performance map[string]models.Perf `json:"performance,omitempty"`
	// Accel is each node's GPU/NPU mode by node id (ADR-038); absent = CPU.
	Accel map[string]string `json:"accel,omitempty"`
	// Router is the semantic router with its classes (ADR-033); nil = the
	// defaults (off).
	Router *RouterSettings `json:"router,omitempty"`
	// Superborg is the cluster-wide Super Borg mode of ADR-020, read only to
	// migrate it into a "superborg" pool (ADR-022) and never written.
	Superborg *legacySuperborg `json:"superborg,omitempty"`
}

// legacySuperborg is the old cluster-wide Super Borg setting (ADR-020).
type legacySuperborg struct {
	Enabled      bool   `json:"enabled"`
	Orchestrator string `json:"orchestrator"`
	Thinking     bool   `json:"thinking"`
}

// migrateSuperborg turns the old cluster-wide Super Borg setting into a
// "superborg" pool over every node, unless a pool of that name exists. It
// reports whether it added the pool.
func migrateSuperborg(st RoutingState, pools map[string]Pool) bool {
	if st.Superborg == nil {
		return false
	}
	if _, ok := pools[RoutingSuperborg]; ok {
		return false
	}
	pools[RoutingSuperborg] = Pool{Name: RoutingSuperborg, Routing: RoutingSuperborg,
		Description:  "Super Borg: an orchestrator phone delegating to the others (migrated from the cluster-wide mode)",
		Orchestrator: st.Superborg.Orchestrator, Thinking: st.Superborg.Thinking,
		Models: []string{}, Nodes: []string{}, Classes: []string{}}
	return true
}

// RoutingOptions configures aliases and pools.
type RoutingOptions struct {
	File  string       // persists aliases and pools; "" = memory only
	State RoutingState // initial state (see LoadRouting)
}

type routingFile struct {
	Version int `json:"version"`
	RoutingState
}

// LoadRouting reads a routing file; a missing file is an empty state.
func LoadRouting(path string) (RoutingState, error) {
	data, err := os.ReadFile(path)
	if errors.Is(err, os.ErrNotExist) {
		return RoutingState{}, nil
	}
	if err != nil {
		return RoutingState{}, err
	}
	var f routingFile
	if err := json.Unmarshal(data, &f); err != nil {
		return RoutingState{}, fmt.Errorf("%s: %w (move it away to start without aliases and pools)", path, err)
	}
	if f.Version != routingFileVersion {
		return RoutingState{}, fmt.Errorf("%s: unsupported version %d", path, f.Version)
	}
	for i, p := range f.Pools {
		if f.Pools[i], err = normPool(p); err != nil {
			return RoutingState{}, fmt.Errorf("%s: pool %q: %w", path, p.Name, err)
		}
	}
	return f.RoutingState, nil
}

// pools holds the pool definitions.
type pools struct {
	path string

	mu     sync.Mutex // also serialises saves
	byName map[string]Pool
}

// normPool validates a pool definition and fills defaults. Members are dropped.
func normPool(p Pool) (Pool, error) {
	p.Members, p.ActiveOrchestrator, p.Status, p.StatusReason, p.BigBrain = nil, "", "", "", nil
	p.Orchestrator = strings.TrimSpace(p.Orchestrator)
	if !nameRE.MatchString(p.Name) {
		return p, errors.New("pool name must match ^[a-z0-9][a-z0-9-]{0,31}$")
	}
	clean := func(field string, vs []string) ([]string, error) {
		out := []string{}
		for _, v := range vs {
			v = strings.TrimSpace(v)
			if v == "" {
				return nil, fmt.Errorf("%s: empty entry", field)
			}
			if !slices.Contains(out, v) {
				out = append(out, v)
			}
		}
		return out, nil
	}
	var err error
	if p.Models, err = clean("models", p.Models); err != nil {
		return p, err
	}
	if p.Nodes, err = clean("nodes", p.Nodes); err != nil {
		return p, err
	}
	if p.Classes, err = clean("classes", p.Classes); err != nil {
		return p, err
	}
	for _, c := range p.Classes {
		if !models.IsClass(c) {
			return p, fmt.Errorf("unknown device class %q", c)
		}
	}
	if p.MinGenTPS < 0 {
		return p, errors.New("min_gen_tps must not be negative")
	}
	if p.Spec == "off" {
		p.Spec = SpecOff
	}
	if p.Routing != RoutingBigBrain && (p.Spec != "" || p.Draft != "" || p.SpecMax != 0 || p.Backend != "") {
		return p, errors.New("backend, spec, draft and spec_max apply to Big Brain pools only")
	}
	if p.Backend == BackendRPC {
		p.Backend = ""
	}
	switch p.Routing {
	case "":
		p.Routing = RoutingSpread
	case RoutingSpread, RoutingAffinity, RoutingSuperborg:
	case RoutingBigBrain:
		p.Model = strings.TrimSpace(p.Model)
		switch {
		case p.Model == "":
			return p, errors.New("a Big Brain pool needs a model (a catalog id)")
		case len(p.Nodes) < 2:
			return p, errors.New("a Big Brain pool needs at least 2 nodes")
		case len(p.Models) > 0 || len(p.Classes) > 0 || p.MinGenTPS > 0:
			return p, errors.New("a Big Brain pool serves its model on its nodes: models, classes and min_gen_tps do not apply")
		case p.CtxSize != 0 && (p.CtxSize < 512 || p.CtxSize > 131072):
			return p, errors.New("ctx_size must be 0 (4096) or 512..131072")
		case p.SpecMax < 0 || p.SpecMax > 64:
			return p, errors.New("spec_max must be 0 (4) or 1..64")
		}
		p.Draft = strings.TrimSpace(p.Draft)
		switch p.Backend {
		case "":
		case BackendPrima:
			if p.Spec != SpecOff || p.Draft != "" || p.SpecMax != 0 {
				return p, errors.New("speculative decoding (spec, draft, spec_max) is not supported on the prima backend")
			}
		default:
			return p, fmt.Errorf("backend must be %s or %s", BackendRPC, BackendPrima)
		}
		switch p.Spec {
		case SpecOff, SpecNgram:
		case SpecDraft:
			if p.Draft == "" {
				return p, errors.New("spec=draft needs a draft model (a catalog id)")
			}
			if p.Draft == p.Model {
				return p, errors.New("draft must not be the pool's own model")
			}
		default:
			return p, fmt.Errorf("spec must be off, %s or %s", SpecDraft, SpecNgram)
		}
	default:
		return p, fmt.Errorf("routing must be %q, %q, %q or %q", RoutingSpread, RoutingAffinity, RoutingSuperborg, RoutingBigBrain)
	}
	return p, nil
}

// list returns the pools sorted by name, without members.
func (ps *pools) list() []Pool {
	ps.mu.Lock()
	defer ps.mu.Unlock()
	out := make([]Pool, 0, len(ps.byName))
	for _, p := range ps.byName {
		out = append(out, p)
	}
	sort.Slice(out, func(i, j int) bool { return out[i].Name < out[j].Name })
	return out
}

func (ps *pools) get(name string) (Pool, bool) {
	ps.mu.Lock()
	defer ps.mu.Unlock()
	p, ok := ps.byName[name]
	return p, ok
}

// saveRouting writes aliases and pools to the routing file, if any.
func (s *Server) saveRouting() error {
	ps := s.pools
	if ps.path == "" {
		return nil
	}
	ps.mu.Lock()
	defer ps.mu.Unlock()
	st := RoutingState{Aliases: s.reg.Aliases(), Pools: []Pool{}, Performance: s.perf.snapshot(), Accel: s.reg.Accels()}
	if s.routerStored.Load() {
		router := routerSettings(s.gw.Router())
		st.Router = &router
	}
	for _, p := range ps.byName {
		st.Pools = append(st.Pools, p)
	}
	sort.Slice(st.Pools, func(i, j int) bool { return st.Pools[i].Name < st.Pools[j].Name })
	data, err := json.MarshalIndent(routingFile{Version: routingFileVersion, RoutingState: st}, "", " ")
	if err != nil {
		return err
	}
	if err := os.MkdirAll(filepath.Dir(ps.path), 0o700); err != nil {
		return err
	}
	return gateway.WriteFileAtomic(ps.path, data, 0o600)
}

// nodeReason is why a node cannot take new pool requests right now, or ""
// if it can. It mirrors Backends plus drain and the thermal limit.
func nodeReason(n proto.Node, drained bool, thermalLimitC float64) string {
	hb := n.LastHeartbeat
	switch {
	case drained:
		return ReasonDrained
	case hb != nil && hb.Runtime != nil && switching(hb.Runtime):
		return ReasonSwitching
	case n.State != proto.StateActive || hb == nil || hb.Runtime == nil || !hb.Runtime.Ready || hb.Runtime.AdvertisePort == 0:
		return ReasonNotReady
	case thermalLimitC > 0 && hb.TemperatureC != nil && *hb.TemperatureC >= thermalLimitC:
		return ReasonHot
	}
	return ""
}

// poolMembers computes every node's eligibility for p.
func poolMembers(p Pool, nodes []proto.Node, drained map[string]bool, thermalLimitC float64) []PoolMember {
	out := []PoolMember{}
	for _, n := range nodes {
		m := PoolMember{NodeID: n.ID, Alias: n.Alias}
		var rt *proto.RuntimeStatus
		if n.LastHeartbeat != nil {
			rt = n.LastHeartbeat.Runtime
		}
		if rt != nil {
			m.Model = rt.Model
		}
		switch {
		case len(p.Nodes) > 0 && !slices.Contains(p.Nodes, n.ID) && (n.Alias == "" || !slices.Contains(p.Nodes, n.Alias)):
			m.Reason = ReasonNotMember
		case len(p.Classes) > 0 && !slices.Contains(p.Classes, models.ClassOf(n.Inventory.RAMTotalBytes)):
			m.Reason = ReasonClass
		default:
			m.Reason = nodeReason(n, drained[n.ID], thermalLimitC)
		}
		if m.Reason == "" && len(p.Models) > 0 && !slices.Contains(p.Models, rt.Model) {
			m.Reason = ReasonModel
		}
		if m.Reason == "" && p.MinGenTPS > 0 && rt.GenTPS < p.MinGenTPS {
			m.Reason = ReasonBelowMinTPS
		}
		m.Eligible = m.Reason == ""
		out = append(out, m)
	}
	return out
}

// withMembers returns p with its members computed from the registry and
// the external nodes.
func (s *Server) withMembers(p Pool) Pool {
	if p.Routing == RoutingBigBrain {
		p.Members = s.bigBrainPoolMembers(p)
		st := s.bb.status(p.Name)
		if p.Disabled {
			st = BigBrainStatus{State: BigBrainStopped}
		}
		st.Backend = bigBrainBackend(p)
		p.BigBrain = &st
		p.Status, p.StatusReason = bigBrainPoolStatus(p)
		return p
	}
	nodes, drained := s.reg.View()
	p.Members = append(poolMembers(p, nodes, drained, s.ThermalLimitC()), externalMembers(p, s.ext.list(nil, nil))...)
	if p.Routing == RoutingSuperborg && !p.Disabled {
		if orch, _, ok := s.gw.SuperborgPlanFor(poolTarget(p)); ok {
			p.ActiveOrchestrator = orch.NodeID
		}
	}
	p.Status, p.StatusReason = poolStatus(p)
	return p
}

// poolStatus summarises a pool with computed members: ready (how many
// nodes), disabled, or no ready node and the most common reason.
func poolStatus(p Pool) (string, string) {
	if p.Disabled {
		return PoolDisabled, ""
	}
	if n := eligible(p.Members); n > 0 {
		return PoolReady, fmt.Sprintf("%d node(s)", n)
	}
	count := map[string]int{}
	for _, m := range p.Members {
		count[m.Reason]++
	}
	best := ""
	for r, n := range count {
		if best == "" || n > count[best] || (n == count[best] && r < best) {
			best = r
		}
	}
	switch best {
	case "":
		return PoolNoReadyNode, "no nodes"
	case ReasonModel:
		return PoolNoReadyNode, "no node serves an allowed model (" + strings.Join(p.Models, ", ") + ")"
	case ReasonNotMember:
		return PoolNoReadyNode, "none of its nodes is connected"
	}
	return PoolNoReadyNode, "nodes are " + best
}

// bigBrainPoolStatus summarises a Big Brain pool with computed members and
// head state: ready only while its head serves.
func bigBrainPoolStatus(p Pool) (string, string) {
	switch {
	case p.Disabled:
		return PoolDisabled, ""
	case p.BigBrain.State == BigBrainReady:
		return PoolReady, fmt.Sprintf("%d phone(s)", len(p.Members))
	case p.BigBrain.Reason != "":
		return PoolNoReadyNode, p.BigBrain.State + ": " + p.BigBrain.Reason
	}
	return PoolNoReadyNode, p.BigBrain.State
}

// poolConflict reports why p cannot be enabled next to the other enabled
// pools, or "": a node named in two enabled pools must be able to serve
// both, so their model lists (when both are restricted) must share a model.
// A node serves one model at a time (ADR-027). Pools that take any node do
// not claim nodes and never conflict.
func (s *Server) poolConflict(p Pool, others []Pool) string {
	id := func(n string) string {
		if v, ok := s.reg.Lookup(n); ok {
			return v
		}
		return n
	}
	// A phone lends its RAM to one Big Brain at a time (ADR-034).
	if p.Routing == RoutingBigBrain && !p.Disabled {
		for _, o := range others {
			if o.Name == p.Name || o.Routing != RoutingBigBrain || o.Disabled {
				continue
			}
			for _, n := range o.Nodes {
				if slices.ContainsFunc(p.Nodes, func(m string) bool { return id(m) == id(n) }) {
					return fmt.Sprintf("pool/%s and pool/%s are both Big Brain pools with node %s; a phone joins one at a time: drop it from one pool or disable one",
						p.Name, o.Name, n)
				}
			}
		}
		return ""
	}
	if p.Disabled || len(p.Nodes) == 0 || len(p.Models) == 0 {
		return ""
	}
	mine := map[string]string{}
	for _, n := range p.Nodes {
		mine[id(n)] = n
	}
	for _, o := range others {
		if o.Name == p.Name || o.Disabled || len(o.Nodes) == 0 || len(o.Models) == 0 ||
			slices.ContainsFunc(o.Models, func(m string) bool { return slices.Contains(p.Models, m) }) {
			continue
		}
		for _, n := range o.Nodes {
			if name, ok := mine[id(n)]; ok {
				return fmt.Sprintf("pool/%s and pool/%s both claim node %s but allow no common model (%s: %s; %s: %s); "+
					"a node serves one model at a time: share a model, drop the node from one pool, or disable one",
					p.Name, o.Name, name, p.Name, strings.Join(p.Models, ", "), o.Name, strings.Join(o.Models, ", "))
			}
		}
	}
	return ""
}

// eligible counts the nodes with at least one eligible member entry (an
// external node has one per model).
func eligible(members []PoolMember) int {
	ids := map[string]bool{}
	for _, m := range members {
		if m.Eligible {
			ids[m.NodeID] = true
		}
	}
	return len(ids)
}

// poolTarget is the gateway target of a pool with computed members.
func poolTarget(p Pool) gateway.Target {
	tgt := gateway.Target{Label: poolPrefix + p.Name, Nodes: map[string]bool{}, Models: map[string]bool{}}
	for _, m := range p.Members {
		if m.Eligible {
			tgt.Nodes[m.NodeID] = true
			tgt.Models[m.Model] = true // external nodes serve several models
		}
	}
	if p.Routing == RoutingSuperborg {
		tgt.Superborg = &gateway.Superborg{Orchestrator: p.Orchestrator, Thinking: p.Thinking}
	}
	if p.Routing == RoutingBigBrain {
		// Only the head serves; the phones are its RPC servers.
		tgt.Nodes, tgt.Models = map[string]bool{bigBrainNodeID(p.Name): p.BigBrain != nil && p.BigBrain.State == BigBrainReady}, nil
	}
	return tgt
}

// serverTargets resolves pools and node aliases for the gateway.
type serverTargets struct{ s *Server }

func (t serverTargets) Resolve(name string) (gateway.Target, bool) {
	s := t.s
	if pn, ok := strings.CutPrefix(name, poolPrefix); ok {
		p, ok := s.pools.get(pn)
		if !ok {
			return gateway.Target{}, false
		}
		if p.Disabled {
			return gateway.Target{Label: name, Disabled: true}, true
		}
		tgt := poolTarget(s.withMembers(p))
		if p.Routing == RoutingSpread {
			tgt.Picker = s.spread
		}
		return tgt, true
	}
	if nn, ok := strings.CutPrefix(name, nodePrefix); ok {
		if ext := strings.TrimPrefix(nn, ExternalPrefix); s.ext.has(ext) {
			return gateway.Target{Label: name, Node: ExternalPrefix + ext}, true
		}
		if id, ok := s.reg.Lookup(nn); ok {
			return gateway.Target{Label: name, Node: id}, true
		}
	}
	return gateway.Target{}, false
}

func (t serverTargets) Models() []gateway.ModelEntry {
	s := t.s
	nodes, drained := s.reg.View()
	limit := s.ThermalLimitC()
	exts := s.ext.list(nil, nil)
	var out []gateway.ModelEntry
	for _, p := range s.pools.list() {
		if p.Disabled {
			continue
		}
		n := 0
		if p.Routing == RoutingBigBrain {
			if s.bb.status(p.Name).State == BigBrainReady {
				n = 1
			}
		} else {
			n = eligible(append(poolMembers(p, nodes, drained, limit), externalMembers(p, exts)...))
		}
		out = append(out, gateway.ModelEntry{ID: poolPrefix + p.Name, Object: "model", OwnedBy: "phoneborg", Kind: gateway.KindPool,
			Nodes: n, Description: p.Description})
	}
	for _, n := range nodes {
		if n.Alias == "" {
			continue
		}
		e := gateway.ModelEntry{ID: nodePrefix + n.Alias, Object: "model", OwnedBy: "phoneborg", Kind: gateway.KindNode, Nodes: 1}
		if n.LastHeartbeat != nil && n.LastHeartbeat.Runtime != nil {
			e.Model = n.LastHeartbeat.Runtime.Model
		}
		reason := nodeReason(n, drained[n.ID], limit)
		ready := reason == "" || reason == ReasonHot // a hot node still serves explicit requests
		e.Ready = &ready
		out = append(out, e)
	}
	for _, x := range exts {
		e := gateway.ModelEntry{ID: nodePrefix + x.Name, Object: "model", OwnedBy: "phoneborg", Kind: gateway.KindNode, Nodes: 1, External: true}
		if len(x.DiscoveredModels) > 0 {
			e.Model = x.DiscoveredModels[0] // what node/<name> is sent to
		}
		ready := x.State == ExternalActive && !x.Drained && e.Model != ""
		e.Ready = &ready
		out = append(out, e)
	}
	return out
}

// poolCollector exports each pool's eligible member count at scrape time.
type poolCollector struct{ s *Server }

var descPoolMembers = prometheus.NewDesc("phoneborg_pool_members", "Eligible members of each pool (ADR-014).", []string{"pool"}, nil)

func (c *poolCollector) Describe(ch chan<- *prometheus.Desc) { ch <- descPoolMembers }

func (c *poolCollector) Collect(ch chan<- prometheus.Metric) {
	nodes, drained := c.s.reg.View()
	limit := c.s.ThermalLimitC()
	exts := c.s.ext.list(nil, nil)
	for _, p := range c.s.pools.list() {
		ch <- prometheus.MustNewConstMetric(descPoolMembers, prometheus.GaugeValue,
			float64(eligible(append(poolMembers(p, nodes, drained, limit), externalMembers(p, exts)...))), p.Name)
	}
}

// Admin handlers.

func (s *Server) registerPoolAdmin(add func(pattern, action string, fn http.HandlerFunc)) {
	add("PATCH /admin/nodes/{id}", "node_alias", s.adminSetAlias)
	add("GET /admin/pools", "pools_list", s.adminPools)
	add("PUT /admin/pools/{name}", "pool_set", s.adminSetPool)
	add("DELETE /admin/pools/{name}", "pool_delete", s.adminDeletePool)
	add("POST /admin/prewarm", "prewarm", s.adminPrewarm)
}

func (s *Server) adminSetAlias(w http.ResponseWriter, r *http.Request) {
	id := r.PathValue("id")
	var u AliasUpdate
	if !decodeStrict(w, r, &u) {
		return
	}
	if u.Alias == nil {
		httpError(w, http.StatusBadRequest, `body must be {"alias": "<alias>"} ("" clears it)`)
		return
	}
	var err error
	if *u.Alias != "" && s.ext.has(*u.Alias) {
		err = ErrAliasTaken // external node names share the namespace (ADR-016)
	} else {
		err = s.reg.SetAlias(id, *u.Alias)
	}
	if err == nil {
		err = s.saveRouting()
	}
	s.audit(r, "node_alias", err, "node_id", id, "alias", *u.Alias)
	switch {
	case errors.Is(err, ErrAliasInvalid):
		httpError(w, http.StatusBadRequest, err.Error())
		return
	case errors.Is(err, ErrAliasTaken):
		httpError(w, http.StatusConflict, err.Error())
		return
	case err != nil:
		notFoundOr500(w, err)
		return
	}
	for _, n := range s.adminNodeList() {
		if n.ID == id {
			writeJSON(w, http.StatusOK, n)
			return
		}
	}
	writeJSON(w, http.StatusOK, AdminNode{Node: proto.Node{ID: id}}) // forgotten node, alias cleared
}

func (s *Server) adminPools(w http.ResponseWriter, r *http.Request) {
	out := Pools{Pools: []Pool{}}
	for _, p := range s.pools.list() {
		out.Pools = append(out.Pools, s.withMembers(p))
	}
	writeJSON(w, http.StatusOK, out)
}

func (s *Server) adminSetPool(w http.ResponseWriter, r *http.Request) {
	var p Pool
	if !decodeStrict(w, r, &p) {
		return
	}
	p.Name = r.PathValue("name")
	p, err := normPool(p)
	if err == nil && p.Routing == RoutingBigBrain {
		if m, ok := s.catalog.Get(p.Model); !ok {
			err = fmt.Errorf("model %q is not in the catalog", p.Model)
		} else if p.Backend == BackendPrima {
			if s.bb.opts.PrimaHeadBin == "" {
				err = errors.New("the prima backend needs the controller started with -bigbrain-prima-head (make prima-head)")
			} else {
				err = checkPrimaModel(m)
			}
		} else if p.Spec == SpecDraft {
			err = s.checkDraft(p)
		}
	}
	if err != nil {
		s.audit(r, "pool_set", err, "pool", p.Name)
		httpError(w, http.StatusBadRequest, err.Error())
		return
	}
	s.pools.mu.Lock()
	others := make([]Pool, 0, len(s.pools.byName))
	for _, o := range s.pools.byName {
		others = append(others, o)
	}
	if conflict := s.poolConflict(p, others); conflict != "" {
		s.pools.mu.Unlock()
		err := errors.New(conflict)
		s.audit(r, "pool_set", err, "pool", p.Name)
		httpError(w, http.StatusConflict, conflict)
		return
	}
	old := s.pools.byName[p.Name]
	s.pools.byName[p.Name] = p
	s.pools.mu.Unlock()
	if p.Routing == RoutingBigBrain || old.Routing == RoutingBigBrain {
		s.Replan() // members leave or rejoin the planner
	}
	err = s.saveRouting()
	s.audit(r, "pool_set", err, "pool", p.Name, "routing", p.Routing, "disabled", p.Disabled)
	if err != nil {
		httpError(w, http.StatusInternalServerError, "cannot store pools: "+err.Error())
		return
	}
	writeJSON(w, http.StatusOK, s.withMembers(p))
}

func (s *Server) adminDeletePool(w http.ResponseWriter, r *http.Request) {
	name := r.PathValue("name")
	s.pools.mu.Lock()
	old, ok := s.pools.byName[name]
	delete(s.pools.byName, name)
	s.pools.mu.Unlock()
	if old.Routing == RoutingBigBrain {
		s.Replan()
	}
	var err error
	if !ok {
		err = errors.New("unknown pool")
	} else {
		err = s.saveRouting()
	}
	s.audit(r, "pool_delete", err, "pool", name)
	switch {
	case !ok:
		httpError(w, http.StatusNotFound, "unknown pool "+name)
	case err != nil:
		httpError(w, http.StatusInternalServerError, "cannot store pools: "+err.Error())
	default:
		w.WriteHeader(http.StatusNoContent)
	}
}

func (s *Server) adminPrewarm(w http.ResponseWriter, r *http.Request) {
	var req PrewarmRequest
	d := json.NewDecoder(http.MaxBytesReader(w, r.Body, 4<<20)) // prompts with tool definitions are large
	d.DisallowUnknownFields()
	if err := d.Decode(&req); err != nil {
		httpError(w, http.StatusBadRequest, "invalid JSON: "+err.Error())
		return
	}
	if req.Target == "" || len(req.Messages) == 0 {
		httpError(w, http.StatusBadRequest, "target and messages are required")
		return
	}
	results, err := s.gw.Prewarm(r.Context(), req.Target, req.Messages, req.Tools)
	ok := 0
	for _, res := range results {
		if res.OK {
			ok++
		}
	}
	s.audit(r, "prewarm", err, "target", req.Target, "nodes", len(results), "ok", ok)
	switch {
	case errors.Is(err, gateway.ErrUnknownTarget):
		httpError(w, http.StatusNotFound, "no pool or node "+req.Target)
	case errors.Is(err, gateway.ErrNodeUnavailable):
		httpError(w, http.StatusServiceUnavailable, req.Target+" is not ready")
	case err != nil:
		httpError(w, http.StatusInternalServerError, err.Error())
	default:
		if results == nil {
			results = []gateway.PrewarmResult{}
		}
		writeJSON(w, http.StatusOK, PrewarmResponse{Results: results})
	}
}
