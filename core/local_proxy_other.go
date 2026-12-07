//go:build !unix

package core

func cleanupLocalProxyUnixSocket(homeDir string) {}

func reconcileLocalProxyUnixListener(enable bool) {}

func stopLocalProxyUnixListener() {}
