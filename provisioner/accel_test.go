package provisioner

import (
	"context"
	"io"
	"log/slog"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

// fakeAccelADB writes an adb stand-in that logs its arguments and answers the
// vendor library check with vendorLibs.
func fakeAccelADB(t *testing.T, vendorLibs string) (bin, logFile string) {
	t.Helper()
	dir := t.TempDir()
	logFile = filepath.Join(dir, "adb.log")
	bin = filepath.Join(dir, "adb")
	script := "#!/bin/sh\necho \"$@\" >> " + logFile + "\ncase \"$*\" in *libOpenCL*) printf '%s' '" + vendorLibs + "';; esac\n"
	if err := os.WriteFile(bin, []byte(script), 0o755); err != nil {
		t.Fatal(err)
	}
	return bin, logFile
}

func TestPushAccel(t *testing.T) {
	accelDir := t.TempDir()
	if err := os.MkdirAll(filepath.Join(accelDir, "lib"), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(accelDir, "llama-server"), nil, 0o755); err != nil {
		t.Fatal(err)
	}
	log := slog.New(slog.NewTextHandler(io.Discard, nil))
	for _, tc := range []struct {
		name, dir, vendorLibs, wantArgs string
		pushes                          int
	}{
		{"snapdragon phone", accelDir, "/vendor/lib64/libOpenCL.so\n", " --accel-server accel/llama-server --accel-lib accel/lib", 2},
		{"no vendor libraries", accelDir, "", "", 0},
		{"no build", filepath.Join(accelDir, "missing"), "/vendor/lib64/libOpenCL.so\n", "", 0},
		{"disabled", "", "/vendor/lib64/libOpenCL.so\n", "", 0},
	} {
		t.Run(tc.name, func(t *testing.T) {
			bin, logFile := fakeAccelADB(t, tc.vendorLibs)
			p := &Provisioner{ADB: ADB{Bin: bin, Timeout: 10 * time.Second}, Log: log, Opts: Options{AccelDir: tc.dir}}
			got, err := p.pushAccel(context.Background(), "s1")
			if err != nil || got != tc.wantArgs {
				t.Fatalf("got %q, %v; want %q", got, err, tc.wantArgs)
			}
			calls, _ := os.ReadFile(logFile)
			if n := strings.Count(string(calls), " push "); n != tc.pushes {
				t.Fatalf("%d pushes, want %d:\n%s", n, tc.pushes, calls)
			}
		})
	}
}
