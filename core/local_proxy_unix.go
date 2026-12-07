//go:build unix

package core

import (
	"errors"
	"net"
	"os"
	"path/filepath"
	"strconv"
	"sync"
	"sync/atomic"
	"time"

	"github.com/metacubex/mihomo/adapter/inbound"
	"github.com/metacubex/mihomo/constant"
	authStore "github.com/metacubex/mihomo/listener/auth"
	"github.com/metacubex/mihomo/listener/http"
	"github.com/metacubex/mihomo/log"
	"github.com/metacubex/mihomo/tunnel"
	"github.com/tailscale/peercred"
)

const (
	localProxySocketName   = "p.sock"
	maxUnixSocketPathBytes = 104
)

var (
	localProxyMu     sync.Mutex
	localProxyLn     net.Listener
	localProxyPath   string
	localProxyClosed *atomic.Bool
	localProxyDone   chan struct{}

	localProxyConnsMu sync.Mutex
	localProxyConns   = map[net.Conn]struct{}{}

	localProxyPeerVerifier = verifyLocalPeerCred
)

type localLoopbackConn struct {
	net.Conn
	onCloseOnce sync.Once
	onClose     func()
}

func (c *localLoopbackConn) LocalAddr() net.Addr {
	return &net.TCPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 0}
}

func (c *localLoopbackConn) RemoteAddr() net.Addr {
	return &net.TCPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 0}
}

func (c *localLoopbackConn) Close() error {
	c.onCloseOnce.Do(func() {
		if c.onClose != nil {
			c.onClose()
		}
	})
	return c.Conn.Close()
}

func registerLocalProxyConn(conn net.Conn) {
	localProxyConnsMu.Lock()
	localProxyConns[conn] = struct{}{}
	localProxyConnsMu.Unlock()
}

func unregisterLocalProxyConn(conn net.Conn) {
	localProxyConnsMu.Lock()
	delete(localProxyConns, conn)
	localProxyConnsMu.Unlock()
}

func closeActiveLocalProxyConns() {
	localProxyConnsMu.Lock()
	conns := make([]net.Conn, 0, len(localProxyConns))
	for conn := range localProxyConns {
		conns = append(conns, conn)
	}
	clear(localProxyConns)
	localProxyConnsMu.Unlock()

	for _, conn := range conns {
		_ = conn.Close()
	}
}

func verifyLocalPeerCred(conn net.Conn) bool {
	creds, err := peercred.Get(conn)
	if err != nil {
		return false
	}
	uid, uidOK := creds.UserID()
	pid, pidOK := creds.PID()
	if !uidOK || !pidOK {
		return false
	}
	return uid == strconv.Itoa(os.Getuid()) && pid == os.Getpid()
}

func cleanupLocalProxyUnixSocket(homeDir string) {
	stopLocalProxyUnixListener()
	if homeDir == "" {
		return
	}
	_ = os.Remove(filepath.Join(homeDir, localProxySocketName))
}

func stopLocalProxyUnixListener() {
	localProxyMu.Lock()
	defer localProxyMu.Unlock()
	stopLocalProxyUnixListenerLocked()
}

func stopLocalProxyUnixListenerLocked() {
	if localProxyClosed != nil {
		localProxyClosed.Store(true)
		localProxyClosed = nil
	}
	if localProxyLn != nil {
		_ = localProxyLn.Close()
		localProxyLn = nil
	}
	if localProxyDone != nil {
		<-localProxyDone
		localProxyDone = nil
	}
	if localProxyPath != "" {
		_ = os.Remove(localProxyPath)
		localProxyPath = ""
	}
	closeActiveLocalProxyConns()
}

func reconcileLocalProxyUnixListener(enable bool) {
	localProxyMu.Lock()
	defer localProxyMu.Unlock()

	if !enable {
		stopLocalProxyUnixListenerLocked()
		return
	}

	homeDir := constant.Path.HomeDir()
	if homeDir == "" {
		stopLocalProxyUnixListenerLocked()
		return
	}
	sockPath := filepath.Join(homeDir, localProxySocketName)
	if localProxyLn != nil && localProxyPath == sockPath {
		return
	}

	stopLocalProxyUnixListenerLocked()

	if len(sockPath) >= maxUnixSocketPathBytes {
		log.Warnln("Android local unix proxy skipped: path length %d >= %d", len(sockPath), maxUnixSocketPathBytes)
		return
	}

	_ = os.Remove(sockPath)
	ln, err := net.Listen("unix", sockPath)
	if err != nil {
		log.Errorln("Start Android local unix proxy error: %s", err.Error())
		return
	}
	if err := os.Chmod(sockPath, 0o600); err != nil {
		_ = ln.Close()
		_ = os.Remove(sockPath)
		log.Errorln("Chmod Android local unix proxy error: %s", err.Error())
		return
	}

	closed := &atomic.Bool{}
	done := make(chan struct{})
	verifyPeer := localProxyPeerVerifier

	localProxyLn = ln
	localProxyPath = sockPath
	localProxyClosed = closed
	localProxyDone = done

	log.Infoln("Android local unix proxy listening at: %s", sockPath)

	go func(listener net.Listener, isClosed *atomic.Bool, loopDone chan struct{}, verify func(net.Conn) bool) {
		defer close(loopDone)
		for {
			conn, err := listener.Accept()
			if err != nil {
				if isClosed.Load() || errors.Is(err, net.ErrClosed) {
					return
				}
				time.Sleep(10 * time.Millisecond)
				continue
			}
			if !verify(conn) {
				_ = conn.Close()
				continue
			}
			var wrapped *localLoopbackConn
			wrapped = &localLoopbackConn{
				Conn: conn,
				onClose: func() {
					unregisterLocalProxyConn(wrapped)
				},
			}
			registerLocalProxyConn(wrapped)
			go http.HandleConn(
				wrapped,
				tunnel.Tunnel,
				authStore.Default,
				inbound.WithInName("ANDROID-LOCAL"),
				inbound.WithSpecialRules(""),
			)
		}
	}(ln, closed, done, verifyPeer)
}
