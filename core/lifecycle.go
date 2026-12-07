package core

import (
	"runtime"
	"runtime/debug"
	"sync"
	"sync/atomic"
	"time"

	"github.com/metacubex/mihomo/adapter/inbound"
	"github.com/metacubex/mihomo/component/resolver"
	"github.com/metacubex/mihomo/component/updater"
	"github.com/metacubex/mihomo/config"
	"github.com/metacubex/mihomo/constant"
	"github.com/metacubex/mihomo/constant/features"
	"github.com/metacubex/mihomo/dns"
	"github.com/metacubex/mihomo/hub/executor"
	"github.com/metacubex/mihomo/listener"
	LC "github.com/metacubex/mihomo/listener/config"
	"github.com/metacubex/mihomo/tunnel"
	"github.com/metacubex/mihomo/tunnel/statistic"
)

var (
	isInit     atomic.Bool
	isRunning  atomic.Bool
	sdkVersion atomic.Int32
)

func handleInit(params *InitParams) error {
	configMu.Lock()
	defer configMu.Unlock()
	sdkVersion.Store(int32(params.Version))
	constant.SetHomeDir(params.HomeDir)
	initOwnership(params.HomeDir)
	clearSpilledResponses()
	cleanupLocalProxyUnixSocket(params.HomeDir)
	isInit.Store(true)
	return nil
}

func handleInitialized() bool {
	return isInit.Load()
}

func setRunning(running bool) {
	isRunning.Store(running)
}

type tunOutboundAction int

const (
	tunOutboundNone tunOutboundAction = iota
	tunOutboundSync
	tunOutboundStop
)

type tunUpdateResult struct {
	action  tunOutboundAction
	bumpSeq bool
}

var (
	outboundLifecycleMu  sync.Mutex
	outboundLifecycleSeq atomic.Uint64

	desktopTunStatus = func() (any, bool) {
		l, hasDefaultIface := listener.TunStatus()
		if l == nil {
			return nil, false
		}
		return l, hasDefaultIface
	}
)

func runOutboundLifecycleAction(seq uint64, action tunOutboundAction) {
	if action == tunOutboundNone {
		return
	}
	outboundLifecycleMu.Lock()
	defer outboundLifecycleMu.Unlock()
	if seq != outboundLifecycleSeq.Load() {
		return
	}
	switch action {
	case tunOutboundStop:
		handleNetworkLost()
	case tunOutboundSync:
		// Re-read LIVE TUN + default interface status under outboundLifecycleMu
		// (order: outboundLifecycleMu -> listener.tunMux, cycle-free) so a newer
		// sing_tun online/offline transition is never overwritten by a stale
		// pre-unlock snapshot.
		curTun, hasDefaultIface := desktopTunStatus()
		if curTun == nil {
			return
		}
		if hasDefaultIface {
			tunnel.ResetOutboundsNetwork()
		} else {
			handleNetworkLost()
		}
	}
}

func handleStartListener() {
	configMu.Lock()
	setRunning(true)
	res := updateListeners(currentConfig)
	resolver.ResetConnection()
	// A probe already out left before the TUN routes and over the DNS
	// connections just dropped, so its answer must not stand for this route.
	bumpRouteEpoch()
	// Always bump outboundLifecycleSeq inside configMu so any preempted
	// handleStopListener() cannot fire handleNetworkLost() after Start.
	seq := outboundLifecycleSeq.Add(1)
	configMu.Unlock()
	// Reconcile stateful outbounds outside configMu only when Desktop TUN was
	// created/recreated; safeMode / disabled TUN stays lazy via ensureBindOpen().
	runOutboundLifecycleAction(seq, res.action)
}

func handleStopListener() {
	configMu.Lock()
	setRunning(false)
	stopLocalProxyUnixListener()
	dns.ReCreateServer("", nil, nil)
	listener.StopListener()
	resolver.ResetConnection()
	bumpRouteEpoch()
	seq := outboundLifecycleSeq.Add(1)
	configMu.Unlock()
	// Bring stateful outbounds (WireGuard/AmneziaWG) down outside configMu so
	// stopping VPN on Desktop leaves zero open UDP sockets or keepalive timers
	// and never holds configMu across WireGuard.rebindMu.
	runOutboundLifecycleAction(seq, tunOutboundStop)
}

func updateListeners(cfg *config.Config) tunUpdateResult {
	if cfg == nil || cfg.General == nil || !isRunning.Load() {
		return tunUpdateResult{}
	}
	general := cfg.General
	if androidPlatform {
		listener.PatchInboundListeners(nil, tunnel.Tunnel, true)
		listener.PatchTunnel(nil, tunnel.Tunnel)
		dns.ReCreateServer("", nil, nil)

		listener.SetAllowLan(general.AllowLan)
		inbound.SetSkipAuthPrefixes(general.SkipAuthPrefixes)
		inbound.SetAllowedIPs(general.LanAllowedIPs)
		inbound.SetDisAllowedIPs(general.LanDisAllowedIPs)
		listener.SetBindAddress(general.BindAddress)

		listener.ReCreateHTTP(0, tunnel.Tunnel)
		listener.ReCreateSocks(0, tunnel.Tunnel)
		listener.ReCreateRedir(0, tunnel.Tunnel)
		listener.ReCreateTProxy(0, tunnel.Tunnel)
		listener.ReCreateShadowSocks("", tunnel.Tunnel)
		listener.ReCreateVmess("", tunnel.Tunnel)
		listener.ReCreateTuic(LC.TuicServer{Enable: false}, tunnel.Tunnel)

		effectiveMixedPort := general.MixedPort
		if !general.AllowLan {
			effectiveMixedPort = 0
		}
		listener.ReCreateMixed(effectiveMixedPort, tunnel.Tunnel)
		reconcileLocalProxyUnixListener(effectiveMixedPort == 0 && !general.AllowLan)
		return tunUpdateResult{}
	}

	reconcileLocalProxyUnixListener(false)
	listener.PatchInboundListeners(cfg.Listeners, tunnel.Tunnel, true)
	listener.PatchTunnel(cfg.Tunnels, tunnel.Tunnel)

	listener.SetAllowLan(general.AllowLan)
	inbound.SetSkipAuthPrefixes(general.SkipAuthPrefixes)
	inbound.SetAllowedIPs(general.LanAllowedIPs)
	inbound.SetDisAllowedIPs(general.LanDisAllowedIPs)

	listener.SetBindAddress(general.BindAddress)
	listener.ReCreateHTTP(general.Port, tunnel.Tunnel)
	listener.ReCreateSocks(general.SocksPort, tunnel.Tunnel)
	listener.ReCreateRedir(general.RedirPort, tunnel.Tunnel)
	listener.ReCreateTProxy(general.TProxyPort, tunnel.Tunnel)
	listener.ReCreateMixed(general.MixedPort, tunnel.Tunnel)
	listener.ReCreateShadowSocks(general.ShadowSocksConfig, tunnel.Tunnel)
	listener.ReCreateVmess(general.VmessConfig, tunnel.Tunnel)
	listener.ReCreateTuic(general.TuicServer, tunnel.Tunnel)
	if cfg.DNS != nil && cfg.DNS.Enable && cfg.DNS.Listen != "" && resolver.DefaultService != nil {
		lc := inbound.NewListenConfig()
		lc.SetRouteMark(cfg.DNS.ListenRoutingMark)
		dns.ReCreateServer(cfg.DNS.Listen, lc, resolver.DefaultService)
	} else {
		dns.ReCreateServer("", nil, nil)
	}
	if !features.Android {
		prevTun, _ := desktopTunStatus()
		listener.ReCreateTun(general.Tun, tunnel.Tunnel)
		afterTun, _ := desktopTunStatus()
		if afterTun != nil && afterTun != prevTun {
			return tunUpdateResult{action: tunOutboundSync, bumpSeq: true}
		}
		if prevTun != nil && afterTun == nil {
			// TUN was torn down (disabled or ReCreateTun failed): bump seq so
			// any preempted tunOutboundSync cannot run after DefaultInterfaceFinder
			// is cleared (while leaving prevTun == afterTun unbumped).
			return tunUpdateResult{bumpSeq: true}
		}
	}
	return tunUpdateResult{}
}

func handleShutdown() {
	handleStopLog()
	stopRouteWatch()

	configMu.Lock()
	setRunning(false)
	stopLocalProxyUnixListener()
	dns.ReCreateServer("", nil, nil)
	listener.StopListener()
	updater.StopGeoUpdater()
	executor.Shutdown()
	currentConfig = nil
	isInit.Store(false)
	seq := outboundLifecycleSeq.Add(1)
	configMu.Unlock()

	runOutboundLifecycleAction(seq, tunOutboundStop)
	handleForceGC()
}

func handleForceGC() {
	tunnel.InvalidateAllProxies()
	debug.FreeOSMemory()
}

// mihomo loads providers without waiting for them, so its own GC misses their decode buffers.
var (
	loadReleaseDelay  = 2 * time.Second
	releaseLoadMemory = debug.FreeOSMemory

	loadReleaseMu    sync.Mutex
	loadReleaseTimer *time.Timer
)

func scheduleLoadMemoryRelease() {
	loadReleaseMu.Lock()
	defer loadReleaseMu.Unlock()
	if loadReleaseTimer == nil {
		loadReleaseTimer = time.AfterFunc(loadReleaseDelay, func() { releaseLoadMemory() })
		return
	}
	loadReleaseTimer.Reset(loadReleaseDelay)
}

// HeapIdle still counts spans the runtime has already handed back to the OS,
// so the retained-but-unused figure subtracts HeapReleased.
func handleGetMemoryStats() MemoryStats {
	var stats runtime.MemStats
	runtime.ReadMemStats(&stats)
	return MemoryStats{
		Rss:          statistic.DefaultManager.Memory(),
		HeapInuse:    stats.HeapInuse,
		HeapIdle:     stats.HeapIdle - stats.HeapReleased,
		StackInuse:   stats.StackInuse,
		RuntimeOther: stats.MSpanInuse + stats.MCacheInuse + stats.BuckHashSys + stats.GCSys + stats.OtherSys,
	}
}
