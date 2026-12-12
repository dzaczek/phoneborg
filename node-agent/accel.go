package nodeagent

import (
	"context"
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

// accelArgs is what a mode adds to llama-server's arguments: every layer
// offloaded (-ngl 99) to the mode's devices. nil for CPU or an unknown mode.
func accelArgs(mode string) []string {
	dev, ok := accelDevices[mode]
	if !ok {
		return nil
	}
	return []string{"-ngl", "99", "--device", dev}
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
