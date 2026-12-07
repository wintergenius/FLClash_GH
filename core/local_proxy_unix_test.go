//go:build unix

package core

import (
	"bufio"
	"context"
	"encoding/base64"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
	"testing"
	"time"

	"github.com/metacubex/mihomo/adapter/inbound"
	"github.com/metacubex/mihomo/component/profile/cachefile"
	"github.com/metacubex/mihomo/constant"
	"github.com/metacubex/mihomo/listener"
	authStore "github.com/metacubex/mihomo/listener/auth"
)

func TestLocalProxyUnixPeerCredHelperProcess(t *testing.T) {
	sockPath := os.Getenv("FLCLASH_TEST_PEERCRED_SOCK")
	if sockPath == "" {
		return
	}
	conn, err := net.DialTimeout("unix", sockPath, 2*time.Second)
	if err != nil {
		// Connect failed or refused; exit 0 if rejected at transport layer.
		os.Exit(0)
	}
	defer conn.Close()
	_ = conn.SetDeadline(time.Now().Add(2 * time.Second))
	_, _ = io.WriteString(conn, "GET http://example.test/ HTTP/1.1\r\nHost: example.test\r\n\r\n")
	buf := make([]byte, 64)
	n, err := conn.Read(buf)
	if err == nil && n > 0 {
		// Peer credential check failed to reject a different PID!
		fmt.Fprintf(os.Stderr, "unexpected response from p.sock to different PID: %q\n", buf[:n])
		os.Exit(2)
	}
	os.Exit(0)
}

func countOwnedListeningSocketsLinux(t *testing.T) (tcpCount, udpCount int) {
	t.Helper()
	if runtime.GOOS != "linux" {
		return 0, 0
	}
	fdDir := "/proc/self/fd"
	entries, err := os.ReadDir(fdDir)
	if err != nil {
		t.Fatalf("read %s: %v", fdDir, err)
	}
	inodes := map[string]struct{}{}
	for _, entry := range entries {
		target, err := os.Readlink(filepath.Join(fdDir, entry.Name()))
		if err != nil {
			continue
		}
		if strings.HasPrefix(target, "socket:[") && strings.HasSuffix(target, "]") {
			inode := target[len("socket:[") : len(target)-1]
			inodes[inode] = struct{}{}
		}
	}

	scanProcNet := func(path string, wantState string) int {
		data, err := os.ReadFile(path)
		if err != nil {
			return 0
		}
		count := 0
		lines := strings.Split(string(data), "\n")
		for i := 1; i < len(lines); i++ {
			fields := strings.Fields(lines[i])
			if len(fields) < 10 {
				continue
			}
			state := fields[3]
			inode := fields[9]
			if state != wantState {
				continue
			}
			if _, ok := inodes[inode]; ok {
				count++
			}
		}
		return count
	}

	// TCP LISTEN state = 0A; UDP bound/unconnected listening socket state = 07.
	tcpCount = scanProcNet("/proc/net/tcp", "0A") + scanProcNet("/proc/net/tcp6", "0A")
	udpCount = scanProcNet("/proc/net/udp", "07") + scanProcNet("/proc/net/udp6", "07")
	return tcpCount, udpCount
}

func dialUnixHTTP(t *testing.T, sockPath, rawRequest string) (*http.Response, string) {
	t.Helper()
	conn, err := net.DialTimeout("unix", sockPath, 2*time.Second)
	if err != nil {
		t.Fatalf("dial unix %s: %v", sockPath, err)
	}
	defer conn.Close()
	_ = conn.SetDeadline(time.Now().Add(3 * time.Second))

	if _, err := io.WriteString(conn, rawRequest); err != nil {
		t.Fatalf("write request: %v", err)
	}
	br := bufio.NewReader(conn)
	resp, err := http.ReadResponse(br, nil)
	if err != nil {
		t.Fatalf("read response: %v", err)
	}
	body, _ := io.ReadAll(resp.Body)
	_ = resp.Body.Close()
	return resp, string(body)
}

func TestLocalProxyUnixSocketLifecycleAuthAndPeerCred(t *testing.T) {
	prevAndroid := androidPlatform
	prevInit := isInit.Load()
	androidPlatform = true
	t.Cleanup(func() {
		androidPlatform = prevAndroid
		isInit.Store(prevInit)
		authStore.Default.SetAuthenticator(nil)
		inbound.SetSkipAuthPrefixes(nil)
	})

	// Use short path under /tmp so len(sockPath) < 104 even on long test names.
	home, err := os.MkdirTemp("", "ghp-*")
	if err != nil {
		t.Fatalf("MkdirTemp: %v", err)
	}
	prevHome := constant.Path.HomeDir()
	t.Cleanup(func() {
		handleStopListener()
		if c := cachefile.Cache(); c != nil && c.DB != nil && strings.HasPrefix(c.DB.Path(), home) {
			_ = c.Close()
		}
		constant.SetHomeDir(prevHome)
		_ = os.RemoveAll(home)
	})

	withCurrentConfig(t, nil)
	keepTunnel(t)
	setRunning(false)

	sockPath := filepath.Join(home, localProxySocketName)

	// 1. Stale p.sock from a prior crash is cleaned up by handleInit.
	if err := os.WriteFile(sockPath, []byte("stale"), 0o600); err != nil {
		t.Fatalf("write stale sock: %v", err)
	}
	if err := handleInit(&InitParams{HomeDir: home, Version: 34}); err != nil {
		t.Fatalf("handleInit: %v", err)
	}
	if _, err := os.Lstat(sockPath); !os.IsNotExist(err) {
		t.Fatalf("handleInit did not remove stale p.sock: err=%v", err)
	}

	// 2. Apply hostile Android config with credentials and start listener.
	const secret = "android-session-secret"
	hostileYAML := fmt.Sprintf(`
port: 17891
socks-port: 17892
mixed-port: 17890
allow-lan: false
mode: direct
authentication:
  - "gh:%s"
external-doh-server: /dns-query
dns:
  enable: true
  listen: 127.0.0.1:11053
listeners:
  - name: hostile-inb
    type: mixed
    port: 17893
    listen: 127.0.0.1
tunnels:
  - tcp,127.0.0.1:17894,127.0.0.1:9,DIRECT
`, secret)

	if err := os.WriteFile(filepath.Join(home, "config.yaml"), []byte(hostileYAML), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := applyConfig(&SetupParams{}); err != nil {
		t.Fatalf("applyConfig: %v", err)
	}

	// Snapshot baseline sockets before starting core listeners (zero core TCP/UDP sockets should be added).
	baseTCP, baseUDP := countOwnedListeningSocketsLinux(t)

	handleStartListener()

	// 3. Verify 0 TCP/UDP listening ports added by core.
	ports := listener.GetPorts()
	if ports.MixedPort != 0 || ports.Port != 0 || ports.SocksPort != 0 {
		t.Fatalf("expected 0 listening ports on Android zero-port mode, got %+v", ports)
	}
	gotTCP, gotUDP := countOwnedListeningSocketsLinux(t)
	if gotTCP != baseTCP || gotUDP != baseUDP {
		t.Fatalf("Android zero-port mode opened TCP/UDP listening sockets: before=(%d,%d) after=(%d,%d)",
			baseTCP, baseUDP, gotTCP, gotUDP)
	}

	// 4. Verify p.sock exists with mode 0600 and is a Unix socket.
	info, err := os.Lstat(sockPath)
	if err != nil {
		t.Fatalf("lstat p.sock: %v", err)
	}
	if info.Mode()&os.ModeSocket == 0 {
		t.Fatalf("p.sock mode %v is not a socket", info.Mode())
	}
	if perm := info.Mode().Perm(); perm != 0o600 {
		t.Fatalf("p.sock permissions = %#o, want 0600", perm)
	}

	// 5. Verify Basic Auth enforcement: 407 without creds, 403 with wrong creds.
	respNoAuth, _ := dialUnixHTTP(t, sockPath, "GET http://example.test/ HTTP/1.1\r\nHost: example.test\r\n\r\n")
	if respNoAuth.StatusCode != http.StatusProxyAuthRequired {
		t.Fatalf("no-auth status = %d, want 407", respNoAuth.StatusCode)
	}

	badToken := base64.StdEncoding.EncodeToString([]byte("gh:wrong"))
	respBadAuth, _ := dialUnixHTTP(t, sockPath,
		fmt.Sprintf("GET http://example.test/ HTTP/1.1\r\nHost: example.test\r\nProxy-Authorization: Basic %s\r\n\r\n", badToken))
	if respBadAuth.StatusCode != http.StatusForbidden {
		t.Fatalf("wrong-auth status = %d, want 403", respBadAuth.StatusCode)
	}

	// 6. Verify HTTP GET proxying over p.sock with valid Basic credentials.
	httpSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		_, _ = io.WriteString(w, "ok-via-unix-proxy")
	}))
	defer httpSrv.Close()

	goodToken := base64.StdEncoding.EncodeToString([]byte("gh:" + secret))
	respOK, body := dialUnixHTTP(t, sockPath,
		fmt.Sprintf("GET %s/check HTTP/1.1\r\nHost: %s\r\nProxy-Authorization: Basic %s\r\nConnection: close\r\n\r\n",
			httpSrv.URL, strings.TrimPrefix(httpSrv.URL, "http://"), goodToken))
	if respOK.StatusCode != http.StatusOK || body != "ok-via-unix-proxy" {
		t.Fatalf("authenticated GET = %d %q, want 200 ok-via-unix-proxy", respOK.StatusCode, body)
	}

	// 7. Verify HTTPS-style CONNECT tunnel over p.sock with valid Basic credentials.
	echoLn, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("listen echo: %v", err)
	}
	defer echoLn.Close()
	go func() {
		c, err := echoLn.Accept()
		if err != nil {
			return
		}
		defer c.Close()
		_, _ = io.Copy(c, c)
	}()

	connectConn, err := net.DialTimeout("unix", sockPath, 2*time.Second)
	if err != nil {
		t.Fatalf("dial unix for CONNECT: %v", err)
	}
	defer connectConn.Close()
	_ = connectConn.SetDeadline(time.Now().Add(3 * time.Second))
	connectReq := fmt.Sprintf("CONNECT %s HTTP/1.1\r\nHost: %s\r\nProxy-Authorization: Basic %s\r\n\r\n",
		echoLn.Addr().String(), echoLn.Addr().String(), goodToken)
	if _, err := io.WriteString(connectConn, connectReq); err != nil {
		t.Fatalf("write CONNECT: %v", err)
	}
	br := bufio.NewReader(connectConn)
	statusLine, err := br.ReadString('\n')
	if err != nil || !strings.Contains(statusLine, "200") {
		t.Fatalf("CONNECT status = %q err=%v, want 200", statusLine, err)
	}
	// Drain blank line terminating CONNECT headers.
	for {
		line, err := br.ReadString('\n')
		if err != nil {
			t.Fatalf("read CONNECT header end: %v", err)
		}
		if line == "\r\n" {
			break
		}
	}
	if _, err := io.WriteString(connectConn, "ping-connect"); err != nil {
		t.Fatalf("write CONNECT payload: %v", err)
	}
	echoBuf := make([]byte, len("ping-connect"))
	if _, err := io.ReadFull(br, echoBuf); err != nil {
		t.Fatalf("read CONNECT echo: %v", err)
	}
	if string(echoBuf) != "ping-connect" {
		t.Fatalf("CONNECT echo = %q, want ping-connect", echoBuf)
	}
	_ = connectConn.Close()

	// 8. Verify real kernel SO_PEERCRED rejects a connection from a DIFFERENT PID (same UID).
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	cmd := exec.CommandContext(ctx, os.Args[0], "-test.run=^TestLocalProxyUnixPeerCredHelperProcess$")
	cmd.Env = append(os.Environ(), "FLCLASH_TEST_PEERCRED_SOCK="+sockPath)
	if out, err := cmd.CombinedOutput(); err != nil {
		t.Fatalf("different-PID peercred rejection failed: %v\n%s", err, string(out))
	}

	// 9. Toggling AllowLan=true with a MixedPort stops and unlinks p.sock (D2=A).
	lanPort := reserveFreePort(t)
	allowLanTrue := true
	if err := updateConfig(&UpdateParams{AllowLan: &allowLanTrue, MixedPort: &lanPort}); err != nil {
		t.Fatalf("updateConfig allowLan=true: %v", err)
	}
	if _, err := os.Lstat(sockPath); !os.IsNotExist(err) {
		t.Fatalf("p.sock still exists after allowLan=true: err=%v", err)
	}
	if got := listener.GetPorts().MixedPort; got != lanPort {
		t.Fatalf("MixedPort = %d after allowLan=true, want %d", got, lanPort)
	}

	// Toggling AllowLan=false closes TCP mixedPort and re-enables p.sock (0600).
	allowLanFalse := false
	if err := updateConfig(&UpdateParams{AllowLan: &allowLanFalse}); err != nil {
		t.Fatalf("updateConfig allowLan=false: %v", err)
	}
	if got := listener.GetPorts().MixedPort; got != 0 {
		t.Fatalf("MixedPort = %d after allowLan=false, want 0", got)
	}
	info, err = os.Lstat(sockPath)
	if err != nil || info.Mode().Perm() != 0o600 {
		t.Fatalf("p.sock not recreated with 0600 after allowLan=false: info=%v err=%v", info, err)
	}

	// 10. handleStopListener closes and unlinks p.sock.
	handleStopListener()
	if _, err := os.Lstat(sockPath); !os.IsNotExist(err) {
		t.Fatalf("p.sock survived handleStopListener: err=%v", err)
	}

	// 11. handleShutdown also closes and unlinks p.sock.
	handleStartListener()
	if _, err := os.Lstat(sockPath); err != nil {
		t.Fatalf("p.sock missing after restart: %v", err)
	}
	handleShutdown()
	if _, err := os.Lstat(sockPath); !os.IsNotExist(err) {
		t.Fatalf("p.sock survived handleShutdown: err=%v", err)
	}
}

func TestLocalProxyUnixSocketSkipsOverlongPath(t *testing.T) {
	t.Cleanup(stopLocalProxyUnixListener)
	base := t.TempDir()
	// Construct a directory whose p.sock path exceeds maxUnixSocketPathBytes (104).
	deep := filepath.Join(base, strings.Repeat("a", 60), strings.Repeat("b", 60))
	if err := os.MkdirAll(deep, 0o700); err != nil {
		t.Fatalf("MkdirAll: %v", err)
	}
	sockPath := filepath.Join(deep, localProxySocketName)
	if len(sockPath) < maxUnixSocketPathBytes {
		t.Fatalf("test path length = %d, want >= %d", len(sockPath), maxUnixSocketPathBytes)
	}

	prevHome := constant.Path.HomeDir()
	constant.SetHomeDir(deep)
	t.Cleanup(func() { constant.SetHomeDir(prevHome) })

	reconcileLocalProxyUnixListener(true)
	if _, err := os.Lstat(sockPath); !os.IsNotExist(err) {
		t.Fatalf("overlong socket path (%d bytes) should not be created: err=%v", len(sockPath), err)
	}
}

// Keep strconv referenced on non-Linux unix builds if needed.
var _ = strconv.Itoa
