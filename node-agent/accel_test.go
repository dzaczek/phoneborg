package nodeagent

import (
	"context"
	"net/http"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"testing"
	"time"

	"github.com/dzaczek/phoneborg/proto"
)

func TestParseAccelDevices(t *testing.T) {
	for _, tc := range []struct {
		name, out string
		want      []string
	}{
		{"none", "Available devices:\n  (none)\n", nil},
		{"gpu only (Adreno 7xx, Hexagon below v73)", "ggml_opencl: device: 'QUALCOMM Adreno(TM) 730'\nAvailable devices:\n  GPUOpenCL: QUALCOMM Adreno(TM) 730 (3742 MiB, 3742 MiB free)\n",
			[]string{AccelGPU}},
		{"gpu and npu (8 Gen 2+)", "Available devices:\n  HTP0: Hexagon (2048 MiB, 2048 MiB free)\n  GPUOpenCL: QUALCOMM Adreno(TM) 740 (5000 MiB, 5000 MiB free)\n",
			[]string{AccelGPU, AccelNPU, AccelGPUNPU}},
		{"npu below v73 is not offered", "ggml-hex: Hexagon arch v69 is under supported range, capping at v73\nAvailable devices:\n  HTP0: Hexagon (2048 MiB, 2048 MiB free)\n  GPUOpenCL: QUALCOMM Adreno(TM) 730 (3742 MiB, 3742 MiB free)\n",
			[]string{AccelGPU}},
		{"Adreno 6xx driver without OpenCL 3.0", "CANNOT LINK EXECUTABLE \"llama-server\": cannot locate symbol \"clCreateBufferWithProperties\" referenced by \"libggml-opencl.so\"...\n", nil},
	} {
		t.Run(tc.name, func(t *testing.T) {
			if got := ParseAccelDevices(tc.out); !reflect.DeepEqual(got, tc.want) {
				t.Fatalf("got %v, want %v", got, tc.want)
			}
		})
	}
}

func TestServerArgs(t *testing.T) {
	base := RuntimeConfig{ModelPath: "models/m.gguf", Threads: 4, CtxSize: 2048, Slots: 2, Port: 18090}
	want := "-m models/m.gguf -a m -t 4 -c 4096 -np 2 --host 127.0.0.1 --port 18090"
	if got := strings.Join(serverArgs(base), " "); got != want {
		t.Fatalf("cpu: got %q, want %q", got, want)
	}
	for accel, suffix := range map[string]string{
		"":          "",
		AccelCPU:    "",
		AccelGPU:    " -ngl 99 --device GPUOpenCL --load-mode none",
		AccelNPU:    " -ngl 99 --device HTP0 --load-mode none",
		AccelGPUNPU: " -ngl 99 --device HTP0,GPUOpenCL --load-mode none",
	} {
		cfg := base
		cfg.Accel, cfg.KVType = accel, "q8_0"
		if got, w := strings.Join(serverArgs(cfg), " "), want+" -ctk q8_0 -ctv q8_0 -fa on"+suffix; got != w {
			t.Errorf("accel %q: got %q, want %q", accel, got, w)
		}
	}
}

// fakeLlamaServer stands in for llama-server: it answers /health on --port.
// Mode "noaccel" exits at once when asked for a GPU/NPU device, like a
// backend that fails to load.
func fakeLlamaServer(mode string) {
	port := ""
	for i, a := range os.Args {
		if a == "--port" && i+1 < len(os.Args) {
			port = os.Args[i+1]
		}
		if a == "--device" && mode == "noaccel" {
			os.Exit(1)
		}
	}
	http.HandleFunc("/health", func(http.ResponseWriter, *http.Request) {})
	_ = http.ListenAndServe("127.0.0.1:"+port, nil)
	os.Exit(1)
}

func TestManagerAccelLoad(t *testing.T) {
	old := loadTimeout
	loadTimeout = 3 * time.Second
	t.Cleanup(func() { loadTimeout = old })
	dir := t.TempDir()
	t.Chdir(dir)
	model := filepath.Join(dir, "m.gguf")
	if err := os.WriteFile(model, []byte("gguf"), 0o644); err != nil {
		t.Fatal(err)
	}
	plan := SizingPlan{CtxSize: 512, Slots: 1}
	load := func(t *testing.T, cfg ManagerConfig, accel string) *proto.RuntimeStatus {
		t.Helper()
		cfg.Port, cfg.AdvertisePort, cfg.Threads = freePort(t), 40123, 1
		m := NewManager(cfg, discardLog())
		ctx, cancel := context.WithCancel(context.Background())
		t.Cleanup(func() {
			cancel()
			if m.done != nil {
				<-m.done
			}
		})
		if err := m.load(ctx, model, &proto.DesiredRuntime{ModelID: "m", Accel: accel}, plan); err != nil {
			t.Fatalf("load: %v", err)
		}
		return m.Status(ctx)
	}
	bin := os.Args[0]

	t.Run("accel runs on the Snapdragon build", func(t *testing.T) {
		t.Setenv("PHONEBORG_FAKE_LLAMA", "ok")
		st := load(t, ManagerConfig{ServerBin: bin, AccelServerBin: bin, AccelLib: "lib"}, AccelGPU)
		if st.Engine != "llama.cpp/snapdragon+gpu" || st.AccelError != "" {
			t.Fatalf("engine %q, accel_error %q", st.Engine, st.AccelError)
		}
	})
	t.Run("failing accel falls back to CPU", func(t *testing.T) {
		t.Setenv("PHONEBORG_FAKE_LLAMA", "noaccel")
		st := load(t, ManagerConfig{ServerBin: bin, AccelServerBin: bin, Variant: "armv8-a"}, AccelNPU)
		if st.Engine != "llama.cpp/armv8-a" || !strings.HasPrefix(st.AccelError, "npu: ") || !st.Ready {
			t.Fatalf("engine %q, accel_error %q, ready %v", st.Engine, st.AccelError, st.Ready)
		}
	})
	t.Run("no Snapdragon build", func(t *testing.T) {
		t.Setenv("PHONEBORG_FAKE_LLAMA", "ok")
		st := load(t, ManagerConfig{ServerBin: bin}, AccelGPU)
		if !strings.Contains(st.AccelError, "no Snapdragon build") {
			t.Fatalf("accel_error %q", st.AccelError)
		}
	})
	t.Run("cpu asks for nothing", func(t *testing.T) {
		t.Setenv("PHONEBORG_FAKE_LLAMA", "noaccel")
		st := load(t, ManagerConfig{ServerBin: bin, AccelServerBin: bin}, AccelCPU)
		if st.AccelError != "" || st.Engine != "llama.cpp" {
			t.Fatalf("engine %q, accel_error %q", st.Engine, st.AccelError)
		}
	})
}

// A GPU/NPU server keeps the weights in driver buffers, outside its RssAnon
// and MemAvailable: the memory budget must still count what stopping it frees,
// or no other setting of the same model (CPU included) ever fits again.
func TestStoppedServerBytesAccel(t *testing.T) {
	const planned = int64(1) << 40
	for _, tc := range []struct {
		accel string
		want  bool
	}{{AccelGPU, true}, {"", false}} {
		m := NewManager(ManagerConfig{}, discardLog())
		rt := &Runtime{cfg: RuntimeConfig{Accel: tc.accel}}
		rt.pid.Store(int32(os.Getpid()))
		m.runtime, m.ramBytes = rt, planned
		if got := m.stoppedServerBytes() == uint64(planned); got != tc.want {
			t.Errorf("accel %q: counts the planned bytes = %v, want %v", tc.accel, got, tc.want)
		}
	}
}

// A GPU/NPU run keeps room for the driver; a model that only fits without it
// runs on the CPU and says why.
func TestPlanRuntimeAccelHeadroom(t *testing.T) {
	req := SizingRequest{FileSizeBytes: 4 << 30, Shape: ModelShape{Layers: 36, KVHeads: 8, HeadDim: 128},
		CtxSize: 16384, Slots: 1, KVType: "f16"}
	need := func(budget int64, accel string) (SizingPlan, string, string, error) {
		r := req
		r.BudgetBytes = budget
		return planRuntime(r, accel)
	}
	// The smallest budget that fits on the CPU, found by halving.
	lo, hi := int64(0), int64(64)<<30
	for hi-lo > mib {
		mid := (lo + hi) / 2
		if _, _, _, err := need(mid, AccelCPU); err == nil {
			hi = mid
		} else {
			lo = mid
		}
	}
	if _, run, why, err := need(hi, AccelGPU); err != nil || run != "" || !strings.Contains(why, "running on CPU") {
		t.Fatalf("tight budget: run %q, why %q, err %v; want the CPU with a reason", run, why, err)
	}
	if _, run, why, err := need(hi+accelHeadroomBytes, AccelGPU); err != nil || run != AccelGPU || why != "" {
		t.Fatalf("budget with headroom: run %q, why %q, err %v; want the GPU", run, why, err)
	}
	if _, run, why, err := need(hi, AccelCPU); err != nil || run != "" || why != "" {
		t.Fatalf("cpu: run %q, why %q, err %v", run, why, err)
	}
}
