//go:build android

package core

import (
	"testing"

	"github.com/metacubex/mihomo/adapter"
	"github.com/metacubex/mihomo/adapter/outbound"
	"github.com/metacubex/mihomo/constant"
	"github.com/metacubex/mihomo/tunnel"
)

func TestStopTunClosesWireGuardBindSynchronously(t *testing.T) {
	direct := outbound.NewDirect()
	wgAdapter := &fakeWireGuardLifecycleAdapter{ProxyAdapter: direct, name: "WG-Android"}
	wrapped := outbound.NewAutoCloseProxyAdapter(wgAdapter)
	t.Cleanup(func() { _ = wrapped.Close() })

	tunnel.UpdateProxies(map[string]constant.Proxy{
		"WG-Android": adapter.NewProxy(wrapped),
	}, nil)
	t.Cleanup(func() { tunnel.UpdateProxies(nil, nil) })

	StopTun()

	// Must run synchronously inside StopTun() before returning so zero sockets
	// remain open while stopped and no async goroutine races with StartTun().
	if got := wgAdapter.losses.Load(); got != 1 {
		t.Fatalf("StopTun OnNetworkLost count = %d, want 1", got)
	}
	if got := wgAdapter.resets.Load(); got != 0 {
		t.Fatalf("StopTun ResetNetwork count = %d, want 0", got)
	}
}

func TestStartTunInvalidFdDoesNotResetOutbounds(t *testing.T) {
	direct := outbound.NewDirect()
	wgAdapter := &fakeWireGuardLifecycleAdapter{ProxyAdapter: direct, name: "WG-Android"}
	wrapped := outbound.NewAutoCloseProxyAdapter(wgAdapter)
	t.Cleanup(func() { _ = wrapped.Close() })

	tunnel.UpdateProxies(map[string]constant.Proxy{
		"WG-Android": adapter.NewProxy(wrapped),
	}, nil)
	t.Cleanup(func() { tunnel.UpdateProxies(nil, nil) })

	if ok := StartTun(nil, 0, "gvisor", "172.19.0.1/30", "172.19.0.2", "{}"); ok {
		t.Fatal("StartTun(fd=0) unexpectedly succeeded")
	}
	if got := wgAdapter.resets.Load(); got != 0 {
		t.Fatalf("StartTun(fd=0) ResetNetwork count = %d, want 0", got)
	}
}

func TestNetworkEventsSkipSupersededAndStoppedResets(t *testing.T) {
	direct := outbound.NewDirect()
	wgAdapter := &fakeWireGuardLifecycleAdapter{ProxyAdapter: direct, name: "WG-Serialized"}
	wrapped := outbound.NewAutoCloseProxyAdapter(wgAdapter)
	t.Cleanup(func() { _ = wrapped.Close() })

	tunnel.UpdateProxies(map[string]constant.Proxy{
		"WG-Serialized": adapter.NewProxy(wrapped),
	}, nil)
	t.Cleanup(func() {
		tunRunning.Store(false)
		setRunning(false)
		tunnel.UpdateProxies(nil, nil)
	})

	// 1. Offline -> Online reordering: newer ResetNetwork runs first; stale
	// NetworkLost with older seq MUST be skipped so active streams are not blackholed.
	tunRunning.Store(true)
	setRunning(true)
	staleLostSeq := networkEventSeq.Add(1)
	newerResetSeq := networkEventSeq.Add(1)

	runNetworkReset(newerResetSeq)
	runNetworkLost(staleLostSeq)
	if got := wgAdapter.resets.Load(); got != 1 {
		t.Fatalf("newerReset ResetNetwork count = %d, want 1", got)
	}
	if got := wgAdapter.losses.Load(); got != 0 {
		t.Fatalf("superseded NetworkLost still ran (losses=%d, want 0)", got)
	}

	// 2. Roam -> StopTun inversion: StopTun bumps seq, marks stopped, and runs
	// OnNetworkLost synchronously; stale in-flight ResetNetwork MUST be skipped
	// so no unprotected socket reopens while VPN is stopped.
	inFlightResetSeq := networkEventSeq.Add(1)
	StopTun()
	runNetworkReset(inFlightResetSeq)
	if got := wgAdapter.resets.Load(); got != 1 {
		t.Fatalf("stale ResetNetwork after StopTun reopened bind (resets=%d, want 1)", got)
	}
	if got := wgAdapter.losses.Load(); got != 1 {
		t.Fatalf("StopTun OnNetworkLost count = %d, want 1", got)
	}

	// 3. Even a freshly sequenced ResetNetwork while VPN/listener are stopped
	// MUST be rejected.
	stoppedResetSeq := networkEventSeq.Add(1)
	runNetworkReset(stoppedResetSeq)
	if got := wgAdapter.resets.Load(); got != 1 {
		t.Fatalf("ResetNetwork while stopped ran (resets=%d, want 1)", got)
	}
}
