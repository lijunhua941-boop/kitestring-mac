package main

import (
	"context"
	"crypto/tls"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"net/http"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

// Each route reaches a separate loopback HTTP fixture. Production listeners
// and system routes are left alone. A lost address must not rebind the
// existing mount URL to a different machine with an overlapping subnet.
func TestHybridRouteRestoresLiveMount(t *testing.T) {
	beforeNet, beforeLearn, beforeTransport := networks, learned, tr
	defer func() { networks = beforeNet; learned = beforeLearn; tr = beforeTransport }()
	learned = nil
	_, sub, _ := net.ParseCIDR("192.168.55.1/24")
	networks = func() map[string]*net.IPNet { return map[string]*net.IPNet{"192.168.55.1": sub} }
	const localIP = "192.168.55.2"
	const localTail = "100.100.1.2"
	const remoteTail = "100.100.1.3"
	key := strings.Repeat("47", 32)
	var down atomic.Bool
	hosts := map[string]string{}
	mock := func(ip, id, route string) {
		l, e := tls.Listen("tcp4", "127.0.0.1:0", identity(key))
		if e != nil {
			t.Fatal(e)
		}
		hosts[net.JoinHostPort(ip, "49371")] = l.Addr().String()
		srv := &http.Server{Handler: http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			if ip == localIP {
				if down.Load() {
					http.Error(w, "LAN unavailable", 503)
					return
				}
				time.Sleep(15 * time.Millisecond)
			}
			if r.URL.Path == "/info" {
				json.NewEncoder(w).Encode(Peer{ID: id, User: "test", Local: []string{localIP}, Shares: []Share{{ID: "sample", Name: "Shared"}}})
				return
			}
			if r.Header.Get("X-MacHome-Target") != id || r.Header.Get("X-MacHome-Share") != "sample" {
				http.Error(w, "wrong device", 409)
				return
			}
			fmt.Fprint(w, id+" via "+route)
		})}
		go srv.Serve(l)
		t.Cleanup(func() { srv.Close() })
	}
	mock(localIP, "fixture-b", "LAN")
	mock(localTail, "fixture-b", "Tailscale")
	mock(remoteTail, "fixture-c", "Tailscale")
	tr = &http.Transport{TLSClientConfig: identity(key), DialContext: func(ctx context.Context, network, addr string) (net.Conn, error) {
		dst, ok := hosts[addr]
		if !ok {
			return nil, fmt.Errorf("unexpected route")
		}
		return (&net.Dialer{Timeout: time.Second}).DialContext(ctx, "tcp4", dst)
	}}
	defer tr.CloseIdleConnections()
	config := Config{ID: "fixture-a", User: "test", Tail: []string{localTail, remoteTail}}
	links := map[string]string{}
	defer func() {
		for _, id := range []string{"fixture-b/sample", "fixture-c/sample"} {
			if b := bridges[id]; b != nil {
				b.Close()
				delete(bridges, id)
			}
		}
	}()
	for _, lost := range []bool{false, true, false} {
		down.Store(lost)
		result := update(config)
		if len(result.Peers) != 2 {
			t.Fatal(result)
		}
		for _, p := range result.Peers {
			wantRoute, endpoint := "Tailscale", "Tailscale"
			if !lost && p.ID == "fixture-b" {
				wantRoute, endpoint = "局域网", "LAN"
			}
			if p.Route != wantRoute {
				t.Fatalf("wrong route for %s: %v", p.ID, p.Route)
			}
			if len(p.Shares) != 1 {
				t.Fatal(p)
			}
			u := p.Shares[0].Link
			if prev := links[p.ID]; prev != "" && u != prev {
				t.Fatal("mount address changed")
			}
			links[p.ID] = u
			res, e := http.Get(u + "sample.txt")
			if e != nil {
				t.Fatal(e)
			}
			data, e := io.ReadAll(res.Body)
			res.Body.Close()
			if e != nil || res.StatusCode != 200 || string(data) != p.ID+" via "+endpoint {
				t.Fatalf("bad read %v %s", e, data)
			}
			t.Log("LAN down", lost, string(data))
		}
	}
}
