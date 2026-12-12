// Command controller runs the PhoneBorg control plane (milestone 1:
// registration, inventory, benchmarks, heartbeats, metrics, dashboard).
package main

import (
	"context"
	"errors"
	"flag"
	"log/slog"
	"net/http"
	"os"
	"os/signal"
	"path/filepath"
	"syscall"
	"time"

	"github.com/dzaczek/phoneborg/controller"
	"github.com/dzaczek/phoneborg/controller/gateway"
	"github.com/dzaczek/phoneborg/controller/models"
)

const (
	usageFlushInterval = 30 * time.Second
	replanInterval     = 10 * time.Second // placement is also re-planned on every change (ADR-011)
	shutdownGrace      = 10 * time.Second // in-flight requests get this long on SIGINT/SIGTERM
)

func main() {
	addr := flag.String("listen", ":18080", "HTTP listen address")
	hb := flag.Duration("heartbeat-interval", 5*time.Second, "heartbeat interval requested from nodes")
	suspect := flag.Int("suspect-after-missed", 3, "missed heartbeats before a node is SUSPECT")
	offline := flag.Int("offline-after-missed", 6, "missed heartbeats before a node is OFFLINE")
	debug := flag.Bool("debug", false, "debug logging (logs every heartbeat)")
	bigBrainHead := flag.String("bigbrain-head", "", "llama-server built with RPC for this host (make llama-head); enables Big Brain pools (ADR-034)")
	bigBrainPrimaHead := flag.String("bigbrain-prima-head", "", "llama-server built from prima.cpp for this host (make prima-head); enables Big Brain pools with backend=prima (ADR-037)")
	bigBrainPort := flag.Int("bigbrain-port", 18200, "first 127.0.0.1 port for Big Brain heads, one per pool")
	backendHost := flag.String("backend-host", "127.0.0.1", "host where nodes' advertised ports (adb forwards) are reachable")
	keysFile := flag.String("api-keys-file", "", "API keys file (\"<name> sha256:<hex>\" or legacy \"<name> <key>\" lines), reloaded on SIGHUP; empty = no auth (dev only)")
	adminTokenFile := flag.String("admin-token-file", "", "file with the admin API bearer token (named \"admin\"); empty = admin API disabled")
	adminTokensFile := flag.String("admin-tokens-file", "", "file of named admin tokens, one per operator or device, managed with pbctl admin-tokens (ADR-026); default <state-dir>/admin-tokens, or memory only without -state-dir")
	stateDir := flag.String("state-dir", "", "directory for persistent state (usage.json, models.json, placement.json, routing.json, external.json, devices.json, jobs/, mmb/); empty = keep it in memory only")
	modelsDir := flag.String("models-dir", "", "directory for model files served to nodes; default <state-dir>/models, or a temporary directory without -state-dir")
	upstreamTimeout := flag.Duration("upstream-timeout", 120*time.Second, "longest silence from a node once its response has started (between streamed chunks); ADR-024")
	firstTokenTimeout := flag.Duration("first-token-timeout", 30*time.Minute, "longest wait for a node's first response byte, i.e. prompt processing (slow on phones for 10k-token agent prompts); 0 = -upstream-timeout; ADR-024")
	thermalLimit := flag.Float64("thermal-limit-c", 75, "temperature (Celsius) at or above which a node is \"hot\" and gets no new sessions; 0 disables thermal-aware routing")
	minPredictedTokS := flag.Float64("min-predicted-tok-s", 3, "minimum predicted generation tok/s (ADR-015) below which the planner will not place a model on a node; a policy's own min_tok_s overrides it; unknown predictions never exclude")
	gatewayAccess := flag.String("gateway-access", gateway.AccessLocal, "who may use the inference/listing endpoints (/v1/chat/completions, /v1/completions, /v1/models, /api/*) without an API key: \"local\" (trusted peers only), \"keys\" (nobody, same as enforced keys) or \"open\" (anyone, today's behaviour); ADR-017")
	trustedCIDRs := flag.String("trusted-cidrs", "127.0.0.0/8,::1/128", "comma-separated CIDRs served without an API key in \"local\" access mode")
	trustedProxies := flag.String("trusted-proxies", "", "comma-separated CIDRs of reverse proxies whose X-Forwarded-For is trusted to name the real client address; empty = never trust it")
	ollamaListen := flag.String("ollama-listen", "", "optional second HTTP listen address serving only the Ollama-compatible API (e.g. \":11434\"); empty = off (it is also served on -listen)")
	firmwareCheck := flag.Bool("firmware-check", false, "check online, once a day, whether newer firmware or a LineageOS build exists for each phone (sends device codenames to Google, LineageOS and GitHub; ADR-030)")
	grafanaURL := flag.String("grafana-url", "", "Grafana to serve under /grafana/ for the panel's Dashboards view, e.g. http://127.0.0.1:3000; Grafana needs serve_from_sub_path and a root_url ending in /grafana/ (ADR-031); empty = off")
	flag.Parse()

	level := slog.LevelInfo
	if *debug {
		level = slog.LevelDebug
	}
	log := slog.New(slog.NewJSONHandler(os.Stdout, &slog.HandlerOptions{Level: level}))
	fatal := func(msg string, args ...any) {
		log.Error(msg, args...)
		os.Exit(1)
	}

	keys := gateway.NewStaticKeys("")
	if *keysFile != "" {
		var err error
		if keys, err = gateway.LoadKeysFile(*keysFile); err != nil {
			fatal("loading API keys", "err", err)
		}
		warnIfShared(log, *keysFile)
		if len(keys.List()) == 0 {
			log.Warn("API keys file has no keys; every gateway request is rejected until one is created", "file", *keysFile)
		}
	} else if *gatewayAccess == gateway.AccessLocal {
		// The default for a first install: not a problem, just how it works.
		log.Info("no -api-keys-file: only trusted peers (localhost and -trusted-cidrs) can use the gateway")
	} else {
		log.Warn("API authentication disabled; set -api-keys-file outside development")
	}

	switch *gatewayAccess {
	case gateway.AccessLocal, gateway.AccessKeys:
	case gateway.AccessOpen:
		log.Warn("-gateway-access=open: the inference and listing endpoints accept anyone who can reach this port, with no API key")
	default:
		fatal("invalid -gateway-access", "value", *gatewayAccess, "want", "local, keys or open")
	}
	trustedCIDRList, err := gateway.ParseCIDRList(*trustedCIDRs)
	if err != nil {
		fatal("invalid -trusted-cidrs", "err", err)
	}
	trustedProxyList, err := gateway.ParseCIDRList(*trustedProxies)
	if err != nil {
		fatal("invalid -trusted-proxies", "err", err)
	}

	var admin controller.AdminOptions
	if *adminTokenFile != "" {
		tok, err := controller.LoadAdminToken(*adminTokenFile)
		if err != nil {
			fatal("loading admin token", "err", err)
		}
		warnIfShared(log, *adminTokenFile)
		admin.Token = tok
		admin.TokensFile = *adminTokensFile
		if admin.TokensFile == "" && *stateDir != "" {
			admin.TokensFile = filepath.Join(*stateDir, "admin-tokens")
		}
		if admin.Tokens, err = controller.LoadAdminTokens(admin.TokensFile); err != nil {
			fatal("loading named admin tokens", "err", err)
		}
	} else {
		log.Info("admin API disabled; set -admin-token-file to enable it")
	}

	usage, err := controller.NewUsage(*stateDir)
	if err != nil {
		fatal("loading usage state", "err", err)
	}

	modelOpts, err := loadModels(*stateDir, *modelsDir, log)
	if err != nil {
		fatal("loading model catalog", "err", err)
	}
	defer modelOpts.Catalog.Close()
	modelOpts.MinPredictedTokS = *minPredictedTokS

	var routing controller.RoutingOptions
	if *stateDir != "" {
		routing.File = filepath.Join(*stateDir, "routing.json") // node aliases and pools (ADR-014)
		if routing.State, err = controller.LoadRouting(routing.File); err != nil {
			fatal("loading node aliases and pools", "err", err)
		}
	}

	var jobs controller.JobsOptions
	if *stateDir != "" {
		jobs.Dir = filepath.Join(*stateDir, "jobs") // Super Borg jobs, one file each (ADR-021)
		if jobs.State, err = gateway.LoadJobs(jobs.Dir); err != nil {
			fatal("loading Super Borg jobs", "err", err)
		}
	}

	mmbDir := ""
	if *stateDir != "" {
		mmbDir = filepath.Join(*stateDir, "mmb") // multi-model benchmark runs (ADR-028)
	}

	var external controller.ExternalOptions
	if *stateDir != "" {
		external.File = filepath.Join(*stateDir, "external.json") // external engine nodes with their API keys (ADR-016)
		if external.State, err = controller.LoadExternal(external.File); err != nil {
			fatal("loading external nodes", "err", err)
		}
	}

	devicesOpts := controller.DeviceOptions{AutoProvision: true} // default: auto-provision new USB devices (ADR-019)
	if *stateDir != "" {
		devicesOpts.File = filepath.Join(*stateDir, "devices.json")
		if devicesOpts.AutoProvision, err = controller.LoadDeviceSettings(devicesOpts.File); err != nil {
			fatal("loading device settings", "err", err)
		}
	}

	reg := controller.NewRegistry(time.Duration(*suspect)**hb, time.Duration(*offline)**hb, log)
	bigBrainOpts := controller.BigBrainOptions{HeadBin: *bigBrainHead, PrimaHeadBin: *bigBrainPrimaHead, BasePort: *bigBrainPort}
	if *stateDir != "" {
		bigBrainOpts.LogDir = filepath.Join(*stateDir, "bigbrain") // head logs, one per pool (ADR-034)
	}
	srv := controller.NewServer(reg, *hb, controller.GatewayOptions{
		Keys:           keys,
		Usage:          usage,
		BackendHost:    *backendHost,
		ThermalLimitC:  *thermalLimit,
		Models:         modelOpts,
		Routing:        routing,
		External:       external,
		Jobs:           jobs,
		MMB:            controller.MMBOptions{Dir: mmbDir},
		Firmware:       controller.FirmwareOptions{Online: *firmwareCheck},
		BigBrain:       bigBrainOpts,
		GrafanaURL:     *grafanaURL,
		Devices:        devicesOpts,
		AccessMode:     *gatewayAccess,
		TrustedCIDRs:   trustedCIDRList,
		TrustedProxies: trustedProxyList,
		Config:         gateway.Config{UpstreamTimeout: *upstreamTimeout, FirstTokenTimeout: *firstTokenTimeout, MaxAttempts: 2, Cooldown: 30 * time.Second},
	}, admin, log)

	go func() {
		for range time.Tick(time.Second) {
			reg.Sweep()
			srv.ReapGateway()
		}
	}()
	go func() {
		for range time.Tick(replanInterval) {
			srv.Replan()
		}
	}()
	go func() {
		for range time.Tick(usageFlushInterval) {
			if err := usage.Flush(); err != nil {
				log.Error("saving usage", "err", err)
			}
		}
	}()
	go func() {
		hup := make(chan os.Signal, 1)
		signal.Notify(hup, syscall.SIGHUP)
		for range hup {
			if err := keys.Reload(); err != nil {
				log.Error("reloading API keys; keeping the current ones", "err", err)
				continue
			}
			log.Info("API keys reloaded", "file", keys.Path(), "keys", len(keys.List()))
		}
	}()

	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()
	go srv.RunExternals(ctx)
	go srv.RunBigBrain(ctx)
	go srv.RunJobs(ctx)
	go srv.RunFirmware(ctx)
	hs := &http.Server{Addr: *addr, Handler: srv.Handler()}
	errc := make(chan error, 1)
	go func() { errc <- hs.ListenAndServe() }()
	log.Info("controller listening", "addr", *addr, "heartbeat_interval", hb.String(),
		"admin_api", admin.Token != "", "state_dir", *stateDir, "models_dir", modelOpts.Catalog.Dir(),
		"gateway_access", *gatewayAccess)

	// Optional second listener for the Ollama-compatible API only, so Ollama
	// clients can use their default port (ADR-017).
	var ollamaHS *http.Server
	if *ollamaListen != "" {
		ollamaHS = &http.Server{Addr: *ollamaListen, Handler: srv.OllamaHandler()}
		go func() {
			if err := ollamaHS.ListenAndServe(); err != nil && !errors.Is(err, http.ErrServerClosed) {
				errc <- err
			}
		}()
		log.Info("ollama-compatible API also listening", "addr", *ollamaListen)
	}

	select {
	case err := <-errc:
		fatal("listen failed", "err", err)
	case <-ctx.Done():
	}
	log.Info("shutting down", "grace", shutdownGrace.String())
	sctx, cancel := context.WithTimeout(context.Background(), shutdownGrace)
	defer cancel()
	if err := hs.Shutdown(sctx); err != nil && !errors.Is(err, context.DeadlineExceeded) {
		log.Error("shutdown", "err", err)
	}
	_ = hs.Close() // cut requests still running after the grace period
	if ollamaHS != nil {
		if err := ollamaHS.Shutdown(sctx); err != nil && !errors.Is(err, context.DeadlineExceeded) {
			log.Error("ollama listener shutdown", "err", err)
		}
		_ = ollamaHS.Close()
	}
	if err := usage.Flush(); err != nil {
		log.Error("saving usage", "err", err)
	}
	log.Info("stopped")
}

// loadModels opens the model catalog and placement (ADR-011). Without a
// state directory both live in memory, and model files go to -models-dir or
// a temporary directory created on the first download.
func loadModels(stateDir, modelsDir string, log *slog.Logger) (controller.ModelOptions, error) {
	opts := models.CatalogOptions{Dir: modelsDir, Log: log}
	var o controller.ModelOptions
	if stateDir != "" {
		if opts.Dir == "" {
			opts.Dir = filepath.Join(stateDir, "models")
		}
		opts.StateFile = filepath.Join(stateDir, "models.json")
		o.PlacementFile = filepath.Join(stateDir, "placement.json")
		spec, err := controller.LoadPlacement(o.PlacementFile)
		if err != nil {
			return o, err
		}
		o.Placement = spec
	} else {
		log.Warn("no -state-dir: the model catalog and placement are kept in memory only")
	}
	c, err := models.NewCatalog(opts)
	o.Catalog = c
	return o, err
}

// warnIfShared warns when a secrets file is readable by group or others.
func warnIfShared(log *slog.Logger, path string) {
	if st, err := os.Stat(path); err == nil && st.Mode().Perm()&0o077 != 0 {
		log.Warn("secrets file is readable by other users; chmod 600 it", "file", path, "mode", st.Mode().Perm().String())
	}
}
