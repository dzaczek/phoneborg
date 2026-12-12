package controller

import (
	"net/http"
	"path/filepath"
	"slices"
	"testing"

	"github.com/dzaczek/phoneborg/controller/models"
	"github.com/dzaczek/phoneborg/proto"
)

func TestAdminSetAccel(t *testing.T) {
	file := filepath.Join(t.TempDir(), "routing.json")
	e := newRoutingEnv(t, file, "a", "b")
	// "a" has a Snapdragon build that found the GPU; "b" is CPU only.
	e.reg.Register(proto.RegisterRequest{NodeID: "a", Inventory: proto.Inventory{RAMTotalBytes: 4 * models.GiB, Accel: []string{"gpu"}}}, "x")

	var n AdminNode
	e.admin(http.MethodPost, "/admin/nodes/a/accel", `{"accel":"gpu"}`, 200, &n)
	if n.Accel != "gpu" || !slices.Equal(n.AccelSupported, []string{"cpu", "gpu"}) {
		t.Fatalf("node a: accel %q, supported %v", n.Accel, n.AccelSupported)
	}
	e.admin(http.MethodPost, "/admin/nodes/a/accel", `{"accel":"npu"}`, 400, nil)
	e.admin(http.MethodPost, "/admin/nodes/b/accel", `{"accel":"gpu"}`, 400, nil)
	e.admin(http.MethodPost, "/admin/nodes/a/accel", `{}`, 400, nil)
	e.admin(http.MethodPost, "/admin/nodes/zz/accel", `{"accel":"cpu"}`, 404, nil)
	if got := e.reg.Accel("a"); got != "gpu" {
		t.Fatalf("registry accel %q after rejected changes", got)
	}
	if st, err := LoadRouting(file); err != nil || st.Accel["a"] != "gpu" {
		t.Fatalf("persisted accel %v, err %v", st.Accel, err)
	}

	// The agent reports a failed mode; the panel shows it.
	_ = e.reg.Heartbeat(proto.Heartbeat{NodeID: "a", Runtime: &proto.RuntimeStatus{Model: "m", AccelError: "gpu: crashed, running on CPU"}})
	var nodes []AdminNode
	e.admin(http.MethodGet, "/admin/nodes", "", 200, &nodes)
	for _, n := range nodes {
		want := map[string]string{"a": "gpu: crashed, running on CPU", "b": ""}[n.ID]
		if n.AccelError != want || (n.ID == "b" && n.Accel != "cpu") {
			t.Errorf("node %s: accel %q, accel_error %q", n.ID, n.Accel, n.AccelError)
		}
	}

	e.admin(http.MethodPost, "/admin/nodes/a/accel", `{"accel":"cpu"}`, 200, &n)
	if n.Accel != "cpu" || e.reg.Accel("a") != "" {
		t.Fatalf("cpu did not clear: %q", n.Accel)
	}
}
