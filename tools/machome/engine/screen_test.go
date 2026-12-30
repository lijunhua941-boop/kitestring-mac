package main

import (
	"fmt"
	"os"
	"strings"
	"sync"
	"testing"
)

func fleet(size int) ([]Node, map[string]screenState) {
	var list []Node
	states := map[string]screenState{}
	for i := 0; i < size; i++ {
		id := string(rune('A' + i))
		n := Node{ID: id, Alias: id, Name: "Mac", Host: fmt.Sprintf("192.168.0.%d", i+1), Online: true, Screen: true}
		list = append(list, n)
		states[id] = screenState{ID: id, IPs: []string{n.Host, fmt.Sprintf("100.77.0.%d", i+1)}}
	}
	return list, states
}
func TestScreenGraph(t *testing.T) {
	l, s := fleet(10)
	want := func(a, b int, code, path string) {
		t.Helper()
		r := screenPlan(l[a], l[b], l, s, false)
		if r.Code != code || strings.Join(r.Cycle, "") != path || r.Allowed != (code == "ready") {
			t.Fatalf("%d→%d %+v", a, b, r)
		}
	}
	want(0, 0, "self", "")
	want(0, 1, "ready", "")
	for i, n := range l[:9] {
		state := s[n.ID]
		if i%3 == 0 {
			state.Pending = []string{l[i+1].ID}
		} else {
			state.Outgoing = []string{s[l[i+1].ID].IPs[i%2]}
		}
		s[n.ID] = state
	}
	want(1, 0, "cycle", "BAB")
	want(2, 0, "cycle", "CABC")
	want(9, 0, "cycle", "JABCDEFGHIJ")
	want(0, 1, "existing", "")
	want(0, 9, "ready", "")
	state := s["A"]
	state.Pending = nil
	s["A"] = state
	want(9, 0, "ready", "")
	delete(s, "D")
	want(9, 1, "unknown", "")
	want(9, 0, "ready", "")
	state = s["C"]
	state.Outgoing = []string{"100.99.8.7"}
	s["C"] = state
	want(0, 1, "unknown", "")
}
func TestScreenSocketTable(t *testing.T) {
	out, in, e := parseScreens("Proto  Local Address Foreign Address\n" + `
tcp4 0 0 192.168.0.2.55555 192.168.0.1.5900 ESTABLISHED
tcp4 0 0 192.168.0.2.5900 100.77.0.3.43210 ESTABLISHED
tcp4 0 0 *.5900 *.* LISTEN
tcp6 0 0 fe80::1%en0.23455 fe80::2%en0.5900 SYN_SENT
tcp4 0 0 127.0.0.1.54444 127.0.0.1.5900 ESTABLISHED
tcp4 0 0 192.168.0.1.5900 192.168.0.2.3000 TIME_WAIT
tcp4 0 0 192.168.0.1.5200 192.168.0.3.49371 ESTABLISHED`)
	if e != nil || strings.Join(out, ",") != "192.168.0.1,fe80::2" || strings.Join(in, ",") != "100.77.0.3" {
		t.Fatal(out, in, e)
	}
	if _, _, e := parseScreens(""); e == nil {
		t.Fatal("missing table accepted")
	}
}
func TestScreenReverseFromServer(t *testing.T) {
	l, s := fleet(3)
	a := s["A"]
	a.Incoming = []string{"100.77.0.3"}
	s["A"] = a
	b := s["B"]
	b.Outgoing = []string{s["C"].IPs[0]}
	s["B"] = b
	if r := screenPlan(l[0], l[1], l, s, false); strings.Join(r.Cycle, "") != "ABCA" {
		t.Fatal(r)
	}
}
func TestScreenConcurrent(t *testing.T) {
	for _, count := range []int{2, 3, 10} {
		for round := 0; round < 50; round++ {
			l, _ := fleet(count)
			v := make([]openings, count)
			wg := sync.WaitGroup{}
			for i := range l {
				wg.Go(func() {
					next := (i + 1) % count
					target := l[next].ID
					if !v[i].begin(target) {
						t.Error("initial reservation")
					}
					if v[i].begin(target) {
						t.Error("duplicate")
					}
					_, states := fleet(count)
					for j, n := range l {
						state := states[n.ID]
						state.Pending = v[j].list()
						states[n.ID] = state
					}
					if !screenPlan(l[i], l[next], l, states, true).Allowed {
						v[i].end(target)
					}
				})
			}
			wg.Wait()
			open := 0
			for i := range v {
				open += len(v[i].list())
			}
			if open >= count {
				t.Fatal("simultaneous launches created a loop")
			}
		}
	}
}
func TestFilesAndAliases(t *testing.T) {
	l, _ := fleet(2)
	l[0].Route = "本机"
	dst, e := selectNodes(l, "b,A")
	if e != nil || dst[0].ID != "B" || len(dst) != 2 {
		t.Fatal(dst, e)
	}
	d := t.TempDir()
	n := l[0]
	n.Volumes = map[string]string{"个人目录": d}
	os.WriteFile(d+"/文件 1", []byte("ok"), 0600)
	os.Symlink("/etc", d+"/outside")
	for _, q := range []string{"../file", "/etc", "outside/passwd"} {
		if files(n, "", q).Error == "" {
			t.Fatal(q)
		}
	}
	if r := files(n, "", "文件 1"); r.Files == nil || r.Files.Bytes != 2 {
		t.Fatal(r)
	}
	for i := 0; i < 105; i++ {
		os.WriteFile(fmt.Sprintf("%s/test%d", d, i), nil, 0600)
	}
	if r := files(n, "", ""); r.Files == nil || len(r.Files.Entries) != 100 || !r.Files.More {
		t.Fatal(r)
	}
}
func TestMacSocketFallback(t *testing.T) {
	data := "p101\nn*:49371\nTST=LISTEN\nn100.77.0.1:55555->100.77.0.2:5900\nn[fe80::1%en0]:2123->[fe80::2%en0]:5900\nn100.77.0.1:5900->100.77.0.3:50231\n"
	v, e := viewerSockets(data)
	if e != nil || strings.Join(v, ",") != "100.77.0.2,fe80::2" {
		t.Fatal(v, e)
	}
	if _, e := viewerSockets(""); e == nil {
		t.Fatal("missing visibility")
	}
}
func TestTwoSitesSameLAN(t *testing.T) {
	l, s := fleet(4)
	// A,B share a site. C,D share another identical subnet.
	for i := 2; i < 4; i++ {
		id := l[i].ID
		v := s[id]
		v.IPs[0] = s[l[i-2].ID].IPs[0]
		l[i].Host = v.IPs[1]
		s[id] = v
	}
	a, b, c := s["A"], s["B"], s["C"]
	a.Routes = map[string]string{"192.168.0.2": "B"}
	a.Outgoing = []string{"192.168.0.2"}
	b.Outgoing = []string{c.IPs[1]}
	c.Routes = map[string]string{"192.168.0.2": "D"}
	c.Outgoing = []string{"192.168.0.2"}
	s["A"], s["B"], s["C"] = a, b, c
	r := screenPlan(l[3], l[0], l, s, false)
	if strings.Join(r.Cycle, "") != "DABCD" {
		t.Fatal(r)
	}
	if r = screenPlan(l[0], l[2], l, s, false); !r.Allowed {
		t.Fatal(r)
	}
}

func TestNoOpenViewer(t *testing.T) {
	out, e := viewerSockets("p101\nf6\nn*:49371\nTST=LISTEN\n")
	if e != nil || len(out) != 0 {
		t.Fatal(out, e)
	}
	l, s := fleet(3)
	for i, n := range l {
		for j, m := range l {
			if i != j && !screenPlan(n, m, l, s, false).Allowed {
				t.Fatal(n.ID, m.ID)
			}
		}
	}
}

func TestScreenURL(t *testing.T) {
	for user, want := range map[string]string{"demo": "demo@", "testoperator": "testoperator@", "a@b": "a%40b@", "a b": "a%20b@", "": "", "bad:pass": ""} {
		if got := screenURL(Node{Host: "100.64.0.9", User: user}); got != "vnc://"+want+"100.64.0.9" {
			t.Errorf("%q: %s", user, got)
		}
	}
}
