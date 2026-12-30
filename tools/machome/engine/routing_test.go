package main

import (
	"crypto/tls"
	"encoding/json"
	"net"
	"net/http"
	"strings"
	"testing"
	"time"
)

func TestLANFirst(t *testing.T) {
	if len(localIPs()) == 0 {
		t.Skip("no private LAN")
	}
	var lan string
	for ip := range localIPs() {
		lan = ip
		break
	}
	// Same host simulates a remote LAN endpoint. Supply a different client address.
	mock := map[string]*net.IPNet{"simulated-client": localIPs()[lan]}
	networks = func() map[string]*net.IPNet { return mock }
	defer func() { networks = localIPs }()
	key := strings.Repeat("14", 32)
	defer func() { learned = nil }()
	tr = &http.Transport{TLSClientConfig: identity(key), DisableKeepAlives: true}
	peers := func(host string, delay time.Duration) *http.Server {
		l, e := tls.Listen("tcp4", net.JoinHostPort(host, "49371"), identity(key))
		if e != nil {
			t.Skip(e)
		}
		s := &http.Server{Handler: http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			time.Sleep(delay)
			json.NewEncoder(w).Encode(Peer{ID: "other", Name: "Test", Local: []string{lan}, Shares: []Share{}})
		})}
		go s.Serve(l)
		return s
	}
	ts := peers("127.0.0.1", 0)
	defer ts.Close()
	local := peers(lan, 20*time.Millisecond)
	defer local.Close()
	run := func(expected string) {
		r := update(Config{ID: "test", Tail: []string{"127.0.0.1"}})
		if len(r.Peers) != 1 || r.Peers[0].Route != expected {
			t.Fatal(r)
		}
		t.Log(expected, r.Peers[0].MS)
	}
	run("局域网")
	local.Close()
	run("Tailscale")
	local = peers(lan, 10*time.Millisecond)
	defer local.Close()
	run("局域网")
}
func TestStrictLocalPreference(t *testing.T) {
	if !preferRoute("局域网", time.Second, "Tailscale", time.Millisecond) || preferRoute("Tailscale", time.Millisecond, "局域网", time.Second) || !preferRoute("局域网", time.Millisecond, "局域网", time.Second) {
		t.Fatal("LAN priority")
	}
}
