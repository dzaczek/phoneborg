package nodeagent

import (
	"context"
	"fmt"
	"os"
	"os/exec"
	"strings"
	"time"
)

// GPU/NPU acceleration (ADR-038). The Snapdragon build of llama-server
// (make llama-snapdragon) has the OpenCL (Adreno GPU) and Hexagon (NPU)
// backends. Which of them work on a phone is found out by asking the binary
// itself (--list-devices), not from a SoC table.

// Accel modes the controller can set per node. "" and AccelCPU both mean the
// CPU build.
const (
	AccelCPU    = "cpu"
	AccelGPU    = "gpu"
	AccelNPU    = "npu"
	AccelGPUNPU = "gpu+npu"
)

// accelDevices maps a mode to llama-server's --device list.
var accelDevices = map[string]string{
	AccelGPU:    "GPUOpenCL",
	AccelNPU:    "HTP0",
	AccelGPUNPU: "HTP0,GPUOpenCL",
}

// accelHeadroomBytes is kept free, on top of the sizing estimate, when a
// model runs on the GPU or NPU: the driver's own buffers. On the OnePlus
// (Adreno 730) qwen3-8b with a 16k context left 1.1 GB free with a q8_0 KV
// cache and 6 MB with f16, which the estimate (7.6 of 8.0 GB) allowed.
const accelHeadroomBytes = 1 << 30

// planRuntime sizes a run (ADR-012) in the mode asked for. A GPU/NPU mode
// keeps accelHeadroomBytes free for the driver and an f16 KV cache, giving up
// context instead: the OpenCL backend has no flash attention, and with a
// q8_0 cache qwen3-8b generated 1.9 tok/s on the OnePlus GPU, below its CPU.
// If the model only fits without that room it runs on the CPU, and why is
// returned for the panel.
func planRuntime(req SizingRequest, accel string) (plan SizingPlan, runAccel, noRoom string, err error) {
	if accel != "" && accel != AccelCPU {
		withRoom := req
		withRoom.BudgetBytes -= accelHeadroomBytes
		withRoom.KVType = "f16"
		if plan, err = PlanMemory(withRoom); err == nil {
			return plan, accel, "", nil
		}
		noRoom = fmt.Sprintf("%s: %v with %d MiB kept for the GPU/NPU driver, running on CPU", accel, err, accelHeadroomBytes/mib)
	}
	plan, err = PlanMemory(req)
	return plan, "", noRoom, err
}

// accelArgs is what a mode adds to llama-server's arguments: every layer
// offloaded (-ngl 99) to the mode's devices, read without mmap (--load-mode
// none; b11136 has no --no-mmap). The phone's GPU and NPU use the same RAM as
// the CPU: with mmap the mapped file and the device copy of the weights are
// both resident while the model loads, and an 8B model with a 16k f16 KV
// cache then needs more than the phone has (the OnePlus thrashed and the load
// timed out). nil for CPU or an unknown mode.
func accelArgs(mode string) []string {
	dev, ok := accelDevices[mode]
	if !ok {
		return nil
	}
	return []string{"-ngl", "99", "--device", dev, "--load-mode", "none"}
}

// accelEnv points the dynamic linker and the Hexagon RPC loader at the
// Snapdragon build's libraries (libggml-*.so and the libggml-htp-v*.so
// skeletons that run on the DSP).
func accelEnv(libDir string) []string {
	return append(os.Environ(), "LD_LIBRARY_PATH="+libDir, "ADSP_LIBRARY_PATH="+libDir)
}

// ParseAccelDevices turns llama-server --list-devices output (stdout and
// stderr) into the modes the phone supports. The Hexagon backend caps an
// unsupported (too old) NPU at its lowest supported arch and warns; such an
// NPU would fail at load, so it is not offered.
func ParseAccelDevices(out string) []string {
	var gpu, npu bool
	for _, line := range strings.Split(out, "\n") {
		name, _, ok := strings.Cut(strings.TrimSpace(line), ":")
		if !ok {
			continue
		}
		switch {
		case name == "GPUOpenCL":
			gpu = true
		case strings.HasPrefix(name, "HTP"):
			npu = true
		}
	}
	if strings.Contains(out, "under supported range") {
		npu = false
	}
	var modes []string
	if gpu {
		modes = append(modes, AccelGPU)
	}
	if npu {
		modes = append(modes, AccelNPU)
	}
	if gpu && npu {
		modes = append(modes, AccelGPUNPU)
	}
	return modes
}

// DiscoverAccel runs the Snapdragon llama-server with --list-devices and
// returns the supported modes; nil when bin is "" or the binary fails.
func DiscoverAccel(bin, libDir string) []string {
	if bin == "" {
		return nil
	}
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	cmd := exec.CommandContext(ctx, bin, "--list-devices")
	cmd.Env = accelEnv(libDir)
	out, _ := cmd.CombinedOutput() // a failing backend still prints the others
	return ParseAccelDevices(string(out))
}
