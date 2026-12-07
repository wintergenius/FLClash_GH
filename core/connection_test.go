package core

import (
	"encoding/base64"
	"io"
	"net"
	"sync/atomic"
	"testing"

	"github.com/metacubex/mihomo/adapter"
	"github.com/metacubex/mihomo/adapter/outbound"
	"github.com/metacubex/mihomo/adapter/provider"
	"github.com/metacubex/mihomo/config"
	"github.com/metacubex/mihomo/constant"
	"github.com/metacubex/mihomo/constant/features"
	cp "github.com/metacubex/mihomo/constant/provider"
	"github.com/metacubex/mihomo/tunnel"
	"github.com/metacubex/mihomo/tunnel/statistic"
)

func TestProxyOnlyTrafficLeavesOutADirectProxyOfAnyName(t *testing.T) {
	direct := outbound.NewDirectWithOption(outbound.DirectOption{Name: "直连"})
	reject := outbound.NewRejectWithOption(outbound.RejectOption{Name: "HK"})
	tunnel.UpdateProxies(map[string]constant.Proxy{
		"直连": adapter.NewProxy(direct),
		"HK": adapter.NewProxy(reject),
	}, nil)
	t.Cleanup(func() { tunnel.UpdateProxies(nil, nil) })

	for _, test := range []struct {
		outbound constant.ProxyAdapter
		proxied  int64
	}{
		{direct, 0},
		{reject, 5},
	} {
		statistic.DefaultManager.ResetStatistic()
		local, remote := net.Pipe()
		go func() { _, _ = io.Copy(io.Discard, remote) }()
		tracker := statistic.NewTCPTracker(
			outbound.NewConn(local, test.outbound),
			statistic.DefaultManager,
			&constant.Metadata{},
			nil,
			0,
			0,
			true,
		)

		if _, err := tracker.Write([]byte("hello")); err != nil {
			t.Fatalf("write through %s: %v", test.outbound.Name(), err)
		}
		_ = tracker.Close()
		_ = remote.Close()

		all, _ := statistic.DefaultManager.TotalTraffic(false)
		proxied, _ := statistic.DefaultManager.TotalTraffic(true)
		if all != 5 || proxied != test.proxied {
			t.Errorf("%s: total %d, proxied %d; want 5 and %d", test.outbound.Name(), all, proxied, test.proxied)
		}
	}
	statistic.DefaultManager.ResetStatistic()
}

type fakeWireGuardLifecycleAdapter struct {
	outbound.ProxyAdapter
	name        string
	dialerProxy string
	resets      atomic.Int32
	losses      atomic.Int32
	onReset     func()
}

func (f *fakeWireGuardLifecycleAdapter) Name() string               { return f.name }
func (f *fakeWireGuardLifecycleAdapter) Type() constant.AdapterType { return constant.WireGuard }
func (f *fakeWireGuardLifecycleAdapter) ProxyInfo() constant.ProxyInfo {
	info := f.ProxyAdapter.ProxyInfo()
	info.DialerProxy = f.dialerProxy
	return info
}
func (f *fakeWireGuardLifecycleAdapter) ResetNetwork() {
	f.resets.Add(1)
	if f.onReset != nil {
		f.onReset()
	}
}
func (f *fakeWireGuardLifecycleAdapter) OnNetworkLost() { f.losses.Add(1) }

func TestResetNetworkClosesNonRoamingButPreservesDirectWireGuardStreams(t *testing.T) {
	direct := outbound.NewDirect()
	key := base64.StdEncoding.EncodeToString(make([]byte, 32))
	parsedWG, err := adapter.ParseProxy(map[string]any{
		"name":        "WG-DE",
		"type":        "wireguard",
		"server":      "198.51.100.2",
		"port":        51820,
		"ip":          "10.10.0.2/32",
		"private-key": key,
		"public-key":  key,
		"udp":         true,
	})
	if err != nil {
		t.Fatalf("ParseProxy wireguard: %v", err)
	}
	t.Cleanup(func() { _ = parsedWG.Close() })

	directWG := &fakeWireGuardLifecycleAdapter{ProxyAdapter: direct, name: "WG-NL"}
	wrappedDirectWG := outbound.NewAutoCloseProxyAdapter(directWG)
	t.Cleanup(func() { _ = wrappedDirectWG.Close() })
	directWGProxy := adapter.NewProxy(wrappedDirectWG)

	chainedWG := &fakeWireGuardLifecycleAdapter{ProxyAdapter: direct, name: "WG-Chained", dialerProxy: "Upstream"}
	wrappedChainedWG := outbound.NewAutoCloseProxyAdapter(chainedWG)
	t.Cleanup(func() { _ = wrappedChainedWG.Close() })
	chainedWGProxy := adapter.NewProxy(wrappedChainedWG)

	tunnel.UpdateProxies(map[string]constant.Proxy{
		"DIRECT":     adapter.NewProxy(direct),
		"WG-NL":      directWGProxy,
		"WG-Chained": chainedWGProxy,
		"WG-DE":      parsedWG,
	}, nil)
	t.Cleanup(func() { tunnel.UpdateProxies(nil, nil) })

	directLocal, directRemote := net.Pipe()
	t.Cleanup(func() { _ = directRemote.Close() })
	directTracker := statistic.NewTCPTracker(
		outbound.NewConn(directLocal, direct),
		statistic.DefaultManager,
		&constant.Metadata{},
		nil,
		0,
		0,
		false,
	)

	chainedLocal, chainedRemote := net.Pipe()
	t.Cleanup(func() { _ = chainedRemote.Close() })
	chainedTracker := statistic.NewTCPTracker(
		outbound.NewConn(chainedLocal, chainedWGProxy),
		statistic.DefaultManager,
		&constant.Metadata{},
		nil,
		0,
		0,
		false,
	)

	wgLocal, wgRemote := net.Pipe()
	t.Cleanup(func() {
		_ = wgLocal.Close()
		_ = wgRemote.Close()
	})
	wgConn := outbound.NewConn(wgLocal, directWGProxy)
	wgConn.AppendToChains(
		adapter.NewProxy(outbound.NewRejectWithOption(outbound.RejectOption{Name: "⚡ Авто"})),
	)
	wgTracker := statistic.NewTCPTracker(
		wgConn,
		statistic.DefaultManager,
		&constant.Metadata{},
		nil,
		0,
		0,
		false,
	)

	// Desktop handleNetworkChanged() must NOT reset outbounds (single source of truth in sing_tun).
	handleNetworkChanged()
	if got := directWG.resets.Load(); got != 0 {
		t.Fatalf("handleNetworkChanged unexpectedly reset WireGuard %d times, want 0", got)
	}

	// Android handleResetNetwork() closes DIRECT + chained WG, keeps direct WG, and resets outbounds.
	handleResetNetwork()

	if statistic.DefaultManager.Get(directTracker.ID()) != nil {
		t.Fatalf("expected DIRECT tracker to be closed on network reset")
	}
	if statistic.DefaultManager.Get(chainedTracker.ID()) != nil {
		t.Fatalf("expected chained WireGuard tracker (DialerProxy != \"\") to be closed on network reset")
	}
	if statistic.DefaultManager.Get(wgTracker.ID()) == nil {
		t.Fatalf("expected direct WireGuard tracker to stay open across network reset")
	}
	if got := directWG.resets.Load(); got != 1 {
		t.Fatalf("expected direct WireGuard ResetNetwork() once, got %d", got)
	}
	if got := chainedWG.resets.Load(); got != 1 {
		t.Fatalf("expected chained WireGuard ResetNetwork() once, got %d", got)
	}

	// handleNetworkLost() propagates OnNetworkLost() through wrappers.
	handleNetworkLost()
	if got := directWG.losses.Load(); got != 1 {
		t.Fatalf("expected direct WireGuard OnNetworkLost() once, got %d", got)
	}
	if got := chainedWG.losses.Load(); got != 1 {
		t.Fatalf("expected chained WireGuard OnNetworkLost() once, got %d", got)
	}

	_ = wgTracker.Close()
}

type resettableOutbound struct {
	outbound.ProxyAdapter
	resets atomic.Int32
	losses atomic.Int32
}

func (o *resettableOutbound) ResetNetwork()  { o.resets.Add(1) }
func (o *resettableOutbound) OnNetworkLost() { o.losses.Add(1) }

func TestResetNetworkResetsOutboundsThatShareAConnection(t *testing.T) {
	shared := &resettableOutbound{ProxyAdapter: outbound.NewRejectWithOption(outbound.RejectOption{Name: "WG"})}
	wrapped := outbound.NewAutoCloseProxyAdapter(shared)
	t.Cleanup(func() { _ = wrapped.Close() })
	tunnel.UpdateProxies(map[string]constant.Proxy{
		"WG":     adapter.NewProxy(wrapped),
		"DIRECT": adapter.NewProxy(outbound.NewDirect()),
	}, nil)
	t.Cleanup(func() { tunnel.UpdateProxies(nil, nil) })

	handleResetNetwork()

	if got := shared.resets.Load(); got != 1 {
		t.Fatalf("ResetNetwork ran %d times, want 1", got)
	}
}

func TestResetNetworkResetsEveryProvidersNodeOfOneName(t *testing.T) {
	first := &resettableOutbound{ProxyAdapter: outbound.NewRejectWithOption(outbound.RejectOption{Name: "WG"})}
	second := &resettableOutbound{ProxyAdapter: outbound.NewRejectWithOption(outbound.RejectOption{Name: "WG"})}
	providerOf := func(name string, target *resettableOutbound) cp.ProxyProvider {
		wrapped := outbound.NewAutoCloseProxyAdapter(target)
		t.Cleanup(func() { _ = wrapped.Close() })
		proxies := []constant.Proxy{adapter.NewProxy(wrapped)}
		pd, err := provider.NewCompatibleProvider(name, proxies, provider.NewHealthCheck(proxies, "", 0, 0, true, nil))
		if err != nil {
			t.Fatal(err)
		}
		return pd
	}
	tunnel.UpdateProxies(map[string]constant.Proxy{}, map[string]cp.ProxyProvider{
		"A": providerOf("A", first),
		"B": providerOf("B", second),
	})
	t.Cleanup(func() { tunnel.UpdateProxies(nil, nil) })

	handleResetNetwork()
	handleNetworkLost()

	if first.resets.Load() != 1 || second.resets.Load() != 1 {
		t.Fatalf("ResetNetwork ran %d and %d times, want 1 each", first.resets.Load(), second.resets.Load())
	}
	if first.losses.Load() != 1 || second.losses.Load() != 1 {
		t.Fatalf("OnNetworkLost ran %d and %d times, want 1 each", first.losses.Load(), second.losses.Load())
	}
}

func TestStopRoamStartLifecycleClosesAndRebindsWireGuard(t *testing.T) {
	direct := outbound.NewDirect()
	wgTop := &fakeWireGuardLifecycleAdapter{ProxyAdapter: direct, name: "WG-Top"}
	wgProv := &fakeWireGuardLifecycleAdapter{ProxyAdapter: direct, name: "WG-Prov"}

	wrappedTop := outbound.NewAutoCloseProxyAdapter(wgTop)
	wrappedProv := outbound.NewAutoCloseProxyAdapter(wgProv)
	t.Cleanup(func() {
		_ = wrappedTop.Close()
		_ = wrappedProv.Close()
	})

	proxies := []constant.Proxy{adapter.NewProxy(wrappedProv)}
	pd, err := provider.NewCompatibleProvider("auto_pool", proxies, provider.NewHealthCheck(proxies, "", 0, 0, true, nil))
	if err != nil {
		t.Fatal(err)
	}
	tunnel.UpdateProxies(
		map[string]constant.Proxy{"WG-Top": adapter.NewProxy(wrappedTop)},
		map[string]cp.ProxyProvider{"auto_pool": pd},
	)
	t.Cleanup(func() { tunnel.UpdateProxies(nil, nil) })

	// StopTun closes binds synchronously (0 open sockets while stopped).
	handleNetworkLost()
	if wgTop.losses.Load() != 1 || wgProv.losses.Load() != 1 {
		t.Fatalf("StopTun bind close counts got top=%d prov=%d, want 1 each", wgTop.losses.Load(), wgProv.losses.Load())
	}

	// StartTun rebinds initialized outbounds under active socketProtection hook.
	tunnel.ResetOutboundsNetwork()
	if wgTop.resets.Load() != 1 || wgProv.resets.Load() != 1 {
		t.Fatalf("StartTun bind reset counts got top=%d prov=%d, want 1 each", wgTop.resets.Load(), wgProv.resets.Load())
	}
}

func TestHandleStopListenerNotifiesOutboundsNetworkLost(t *testing.T) {
	direct := outbound.NewDirect()
	wgTop := &fakeWireGuardLifecycleAdapter{ProxyAdapter: direct, name: "WG-Desktop-Top"}
	wgProv := &fakeWireGuardLifecycleAdapter{ProxyAdapter: direct, name: "WG-Desktop-Prov"}

	wrappedTop := outbound.NewAutoCloseProxyAdapter(wgTop)
	wrappedProv := outbound.NewAutoCloseProxyAdapter(wgProv)
	t.Cleanup(func() {
		_ = wrappedTop.Close()
		_ = wrappedProv.Close()
	})

	proxies := []constant.Proxy{adapter.NewProxy(wrappedProv)}
	pd, err := provider.NewCompatibleProvider("desktop_pool", proxies, provider.NewHealthCheck(proxies, "", 0, 0, true, nil))
	if err != nil {
		t.Fatal(err)
	}
	tunnel.UpdateProxies(
		map[string]constant.Proxy{"WG-Desktop-Top": adapter.NewProxy(wrappedTop)},
		map[string]cp.ProxyProvider{"desktop_pool": pd},
	)
	t.Cleanup(func() {
		setRunning(false)
		tunnel.UpdateProxies(nil, nil)
	})

	setRunning(true)
	handleStopListener()

	if isRunning.Load() {
		t.Fatal("expected isRunning=false after handleStopListener")
	}
	if wgTop.losses.Load() != 1 || wgProv.losses.Load() != 1 {
		t.Fatalf("handleStopListener OnNetworkLost counts got top=%d prov=%d, want 1 each", wgTop.losses.Load(), wgProv.losses.Load())
	}
	if wgTop.resets.Load() != 0 || wgProv.resets.Load() != 0 {
		t.Fatalf("handleStopListener ResetNetwork counts got top=%d prov=%d, want 0 each", wgTop.resets.Load(), wgProv.resets.Load())
	}
}

func TestHandleStartListenerRebindsOutboundsOutsideConfigMu(t *testing.T) {
	direct := outbound.NewDirect()
	var configMuFree atomic.Bool
	wgTop := &fakeWireGuardLifecycleAdapter{
		ProxyAdapter: direct,
		name:         "WG-Desktop-Start",
		onReset: func() {
			if configMu.TryLock() {
				configMuFree.Store(true)
				configMu.Unlock()
			}
		},
	}
	wrappedTop := outbound.NewAutoCloseProxyAdapter(wgTop)
	t.Cleanup(func() { _ = wrappedTop.Close() })

	tunnel.UpdateProxies(
		map[string]constant.Proxy{"WG-Desktop-Start": adapter.NewProxy(wrappedTop)},
		nil,
	)
	cfg, err := config.ParseRawConfig(config.DefaultRawConfig())
	if err != nil {
		t.Fatalf("ParseRawConfig: %v", err)
	}
	prevCfg := currentConfig
	prevStatus := desktopTunStatus
	currentConfig = cfg
	t.Cleanup(func() {
		desktopTunStatus = prevStatus
		currentConfig = prevCfg
		setRunning(false)
		tunnel.UpdateProxies(nil, nil)
	})

	// 1. Desktop online TUN created (nil -> token, hasDefaultIface=true): rebinds outside configMu.
	var statusCalls atomic.Int32
	onlineToken := new(int)
	desktopTunStatus = func() (any, bool) {
		if statusCalls.Add(1) == 1 {
			return nil, false
		}
		return onlineToken, true
	}
	handleStartListener()

	if !isRunning.Load() {
		t.Fatal("expected isRunning=true after handleStartListener")
	}
	wantResets := int32(1)
	if features.Android {
		wantResets = 0
	}
	if got := wgTop.resets.Load(); got != wantResets {
		t.Fatalf("online TUN handleStartListener ResetNetwork count = %d, want %d", got, wantResets)
	}
	if !features.Android && !configMuFree.Load() {
		t.Fatal("configMu was still held during ResetOutboundsNetwork() in handleStartListener()")
	}

	// 2. Desktop offline TUN created (nil -> token, hasDefaultIface=false): calls NotifyOutboundsNetworkLost (0 Hz).
	statusCalls.Store(0)
	offlineToken := new(int)
	desktopTunStatus = func() (any, bool) {
		if statusCalls.Add(1) == 1 {
			return nil, false
		}
		return offlineToken, false
	}
	handleStartListener()
	wantLosses := int32(1)
	if features.Android {
		wantLosses = 0
	}
	if got := wgTop.losses.Load(); got != wantLosses {
		t.Fatalf("offline TUN handleStartListener OnNetworkLost count = %d, want %d", got, wantLosses)
	}
	if got := wgTop.resets.Load(); got != wantResets {
		t.Fatalf("offline TUN handleStartListener unexpectedly called ResetNetwork (got %d, want %d)", got, wantResets)
	}

	// 3. Desktop !tunRecreated (safeMode / TUN disabled / sing_tun.New failed -> nil): skips eager reset.
	desktopTunStatus = func() (any, bool) { return nil, false }
	handleStartListener()
	if got := wgTop.resets.Load(); got != wantResets || wgTop.losses.Load() != wantLosses {
		t.Fatalf("!tunRecreated handleStartListener mutated outbounds: resets=%d losses=%d, want %d/%d",
			wgTop.resets.Load(), wgTop.losses.Load(), wantResets, wantLosses)
	}

	// 4. Stale Desktop outboundLifecycleSeq suppression: preempted Start/reload
	//    cannot revive WireGuard after a newer Stop (and vice-versa).
	desktopTunStatus = func() (any, bool) { return onlineToken, true }
	staleStartSeq := outboundLifecycleSeq.Add(1)
	newerStopSeq := outboundLifecycleSeq.Add(1)
	runOutboundLifecycleAction(newerStopSeq, tunOutboundStop)
	runOutboundLifecycleAction(staleStartSeq, tunOutboundSync)
	if got := wgTop.losses.Load(); got != wantLosses+1 {
		t.Fatalf("newerStop OnNetworkLost count = %d, want %d", got, wantLosses+1)
	}
	if got := wgTop.resets.Load(); got != wantResets {
		t.Fatalf("stale Start ResetNetwork ran after newer Stop (resets=%d, want %d)", got, wantResets)
	}

	staleStopSeq := outboundLifecycleSeq.Add(1)
	newerStartSeq := outboundLifecycleSeq.Add(1)
	runOutboundLifecycleAction(newerStartSeq, tunOutboundSync)
	runOutboundLifecycleAction(staleStopSeq, tunOutboundStop)
	if got := wgTop.resets.Load(); got != wantResets+1 {
		t.Fatalf("newerStart ResetNetwork count = %d, want %d", got, wantResets+1)
	}
	if got := wgTop.losses.Load(); got != wantLosses+1 {
		t.Fatalf("stale Stop OnNetworkLost ran after newer Start (losses=%d, want %d)", got, wantLosses+1)
	}

	// 5. Live desktopTunStatus() reconciliation inside runOutboundLifecycleAction:
	//    if NIC dropped (or TUN closed) between configMu.Unlock() and runOutboundLifecycleAction,
	//    live status wins over stale pre-unlock snapshot.
	liveOfflineSeq := outboundLifecycleSeq.Add(1)
	desktopTunStatus = func() (any, bool) { return onlineToken, false }
	runOutboundLifecycleAction(liveOfflineSeq, tunOutboundSync)
	if got := wgTop.losses.Load(); got != wantLosses+2 {
		t.Fatalf("live offline reconciliation OnNetworkLost count = %d, want %d", got, wantLosses+2)
	}
	if got := wgTop.resets.Load(); got != wantResets+1 {
		t.Fatalf("live offline reconciliation unexpectedly reset outbounds (got %d, want %d)", got, wantResets+1)
	}

	liveClosedSeq := outboundLifecycleSeq.Add(1)
	desktopTunStatus = func() (any, bool) { return nil, false }
	runOutboundLifecycleAction(liveClosedSeq, tunOutboundSync)
	if got := wgTop.resets.Load(); got != wantResets+1 || wgTop.losses.Load() != wantLosses+2 {
		t.Fatalf("live nil-TUN reconciliation mutated outbounds: resets=%d losses=%d", wgTop.resets.Load(), wgTop.losses.Load())
	}

	// 6. TUN teardown (prevTun != nil -> afterTun == nil) bumps seq via updateListeners
	//    without firing an outbound action (while prevTun == afterTun leaves seq unbumped).
	if !features.Android {
		setRunning(true)
		var tearCalls atomic.Int32
		desktopTunStatus = func() (any, bool) {
			if tearCalls.Add(1) == 1 {
				return onlineToken, true
			}
			return nil, false
		}
		resTear := updateListeners(cfg)
		if !resTear.bumpSeq || resTear.action != tunOutboundNone {
			t.Fatalf("prevTun!=nil -> afterTun==nil got %+v, want {action:None bumpSeq:true}", resTear)
		}

		desktopTunStatus = func() (any, bool) { return nil, false }
		resSame := updateListeners(cfg)
		if resSame.bumpSeq || resSame.action != tunOutboundNone {
			t.Fatalf("prevTun==nil -> afterTun==nil got %+v, want {action:None bumpSeq:false}", resSame)
		}
	}

	// 7. handleShutdown() bumps outboundLifecycleSeq inside configMu and stops outbounds,
	//    suppressing any preempted tunOutboundSync.
	desktopTunStatus = func() (any, bool) { return onlineToken, true }
	preShutdownSeq := outboundLifecycleSeq.Add(1)
	lossesBeforeShutdown := wgTop.losses.Load()
	resetsBeforeShutdown := wgTop.resets.Load()
	handleShutdown()
	runOutboundLifecycleAction(preShutdownSeq, tunOutboundSync)
	if got := wgTop.losses.Load(); got != lossesBeforeShutdown+1 {
		t.Fatalf("handleShutdown OnNetworkLost count = %d, want %d", got, lossesBeforeShutdown+1)
	}
	if got := wgTop.resets.Load(); got != resetsBeforeShutdown {
		t.Fatalf("preempted tunOutboundSync ran after handleShutdown (resets=%d, want %d)", got, resetsBeforeShutdown)
	}
}
