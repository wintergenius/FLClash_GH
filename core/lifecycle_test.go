package core

import (
	"fmt"
	"net"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"testing"
	"time"

	"github.com/metacubex/mihomo/component/profile/cachefile"
	"github.com/metacubex/mihomo/constant"
	"github.com/metacubex/mihomo/listener"
)

func reserveFreePort(t *testing.T) int {
	t.Helper()
	var lastErr error
	for i := 0; i < 64; i++ {
		pc, err := net.ListenPacket("udp", "127.0.0.1:0")
		if err != nil {
			lastErr = err
			continue
		}
		addr := pc.LocalAddr().(*net.UDPAddr)
		ln, tcpErr := net.Listen("tcp", addr.String())
		_ = pc.Close()
		if tcpErr != nil {
			lastErr = tcpErr
			continue
		}
		_ = ln.Close()
		return addr.Port
	}
	t.Fatalf("could not reserve free TCP+UDP port: %v", lastErr)
	return 0
}

func assertLoopbackPortFree(t *testing.T, network string, port int) {
	t.Helper()
	addr := net.JoinHostPort("127.0.0.1", strconv.Itoa(port))
	deadline := time.Now().Add(2 * time.Second)
	for {
		var err error
		if network == "tcp" {
			var ln net.Listener
			ln, err = net.Listen("tcp", addr)
			if err == nil {
				_ = ln.Close()
				return
			}
		} else {
			var pc net.PacketConn
			pc, err = net.ListenPacket("udp", addr)
			if err == nil {
				_ = pc.Close()
				return
			}
		}
		if time.Now().After(deadline) {
			t.Fatalf("%s port %s unexpectedly bound: %v", network, addr, err)
		}
		time.Sleep(15 * time.Millisecond)
	}
}

func assertLoopbackPortBound(t *testing.T, network string, port int) {
	t.Helper()
	addr := net.JoinHostPort("127.0.0.1", strconv.Itoa(port))
	deadline := time.Now().Add(2 * time.Second)
	for {
		if network == "tcp" {
			ln, err := net.Listen("tcp", addr)
			if err != nil {
				return
			}
			_ = ln.Close()
		} else {
			pc, err := net.ListenPacket("udp", addr)
			if err != nil {
				return
			}
			_ = pc.Close()
		}
		if time.Now().After(deadline) {
			t.Fatalf("%s port %s was not bound", network, addr)
		}
		time.Sleep(20 * time.Millisecond)
	}
}

func withTempHomeDir(t *testing.T) string {
	t.Helper()
	home := t.TempDir()
	prev := constant.Path.HomeDir()
	constant.SetHomeDir(home)
	t.Cleanup(func() {
		handleStopListener()
		if c := cachefile.Cache(); c != nil && c.DB != nil && strings.HasPrefix(c.DB.Path(), home) {
			_ = c.Close()
		}
		constant.SetHomeDir(prev)
	})
	return home
}

func TestApplyConfigWhileStoppedOpensZeroPorts(t *testing.T) {
	prevAndroid := androidPlatform
	androidPlatform = false
	t.Cleanup(func() { androidPlatform = prevAndroid })

	home := withTempHomeDir(t)
	withCurrentConfig(t, nil)
	keepTunnel(t)
	setRunning(false)

	mixedPort := reserveFreePort(t)
	dnsPort := reserveFreePort(t)
	tunnelPort := reserveFreePort(t)
	inboundPort := reserveFreePort(t)

	cfgYAML := fmt.Sprintf(`
mixed-port: %d
allow-lan: false
mode: direct
dns:
  enable: true
  listen: 127.0.0.1:%d
  nameserver:
    - 1.1.1.1
listeners:
  - name: stopped-inbound
    type: mixed
    port: %d
    listen: 127.0.0.1
tunnels:
  - tcp,127.0.0.1:%d,127.0.0.1:9,DIRECT
  - udp,127.0.0.1:%d,127.0.0.1:9,DIRECT
`, mixedPort, dnsPort, inboundPort, tunnelPort, tunnelPort)

	if err := os.WriteFile(filepath.Join(home, "config.yaml"), []byte(cfgYAML), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := applyConfig(&SetupParams{}); err != nil {
		t.Fatalf("applyConfig: %v", err)
	}

	ports := listener.GetPorts()
	if ports.MixedPort != 0 {
		t.Fatalf("MixedPort = %d while stopped, want 0", ports.MixedPort)
	}
	assertLoopbackPortFree(t, "tcp", mixedPort)
	assertLoopbackPortFree(t, "tcp", dnsPort)
	assertLoopbackPortFree(t, "udp", dnsPort)
	assertLoopbackPortFree(t, "tcp", tunnelPort)
	assertLoopbackPortFree(t, "udp", tunnelPort)
	assertLoopbackPortFree(t, "tcp", inboundPort)
}

func TestDesktopLifecycleStartsAndStopsDNSAndTunnels(t *testing.T) {
	prevAndroid := androidPlatform
	androidPlatform = false
	t.Cleanup(func() { androidPlatform = prevAndroid })

	home := withTempHomeDir(t)
	withCurrentConfig(t, nil)
	keepTunnel(t)
	setRunning(false)

	mixedPort := reserveFreePort(t)
	dnsPort := reserveFreePort(t)
	tunnelPort := reserveFreePort(t)

	cfgYAML := fmt.Sprintf(`
mixed-port: %d
allow-lan: false
mode: direct
dns:
  enable: true
  listen: 127.0.0.1:%d
  nameserver:
    - 1.1.1.1
tunnels:
  - tcp,127.0.0.1:%d,127.0.0.1:9,DIRECT
`, mixedPort, dnsPort, tunnelPort)

	if err := os.WriteFile(filepath.Join(home, "config.yaml"), []byte(cfgYAML), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := applyConfig(&SetupParams{}); err != nil {
		t.Fatalf("applyConfig: %v", err)
	}

	handleStartListener()

	assertLoopbackPortBound(t, "tcp", mixedPort)
	assertLoopbackPortFree(t, "udp", mixedPort) // RFC 1928: no static UDP on mixed-port
	assertLoopbackPortBound(t, "tcp", dnsPort)
	assertLoopbackPortBound(t, "udp", dnsPort)
	assertLoopbackPortBound(t, "tcp", tunnelPort)

	handleStopListener()

	assertLoopbackPortFree(t, "tcp", mixedPort)
	assertLoopbackPortFree(t, "tcp", dnsPort)
	assertLoopbackPortFree(t, "udp", dnsPort)
	assertLoopbackPortFree(t, "tcp", tunnelPort)
}

func TestAndroidZeroPortModeBindsZeroTCPAndUDPPorts(t *testing.T) {
	prevAndroid := androidPlatform
	androidPlatform = true
	t.Cleanup(func() { androidPlatform = prevAndroid })

	home := withTempHomeDir(t)
	withCurrentConfig(t, nil)
	keepTunnel(t)
	setRunning(false)

	mixedPort := reserveFreePort(t)
	httpPort := reserveFreePort(t)
	socksPort := reserveFreePort(t)
	dnsPort := reserveFreePort(t)
	tunnelPort := reserveFreePort(t)
	inboundPort := reserveFreePort(t)

	hostileYAML := fmt.Sprintf(`
port: %d
socks-port: %d
mixed-port: %d
allow-lan: false
mode: direct
external-doh-server: /dns-query
dns:
  enable: true
  listen: 127.0.0.1:%d
  nameserver:
    - 1.1.1.1
listeners:
  - name: hostile-inbound
    type: mixed
    port: %d
    listen: 127.0.0.1
tunnels:
  - tcp,127.0.0.1:%d,127.0.0.1:9,DIRECT
  - udp,127.0.0.1:%d,127.0.0.1:9,DIRECT
`, httpPort, socksPort, mixedPort, dnsPort, inboundPort, tunnelPort, tunnelPort)

	if err := os.WriteFile(filepath.Join(home, "config.yaml"), []byte(hostileYAML), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := applyConfig(&SetupParams{}); err != nil {
		t.Fatalf("applyConfig: %v", err)
	}

	handleStartListener()

	ports := listener.GetPorts()
	if ports.Port != 0 || ports.SocksPort != 0 || ports.MixedPort != 0 ||
		ports.RedirPort != 0 || ports.TProxyPort != 0 ||
		ports.ShadowSocksConfig != "" || ports.VmessConfig != "" {
		t.Fatalf("Android zero-port mode opened ports: %+v", ports)
	}
	for _, p := range []int{httpPort, socksPort, mixedPort, dnsPort, tunnelPort, inboundPort} {
		assertLoopbackPortFree(t, "tcp", p)
		assertLoopbackPortFree(t, "udp", p)
	}

	handleStopListener()
}
