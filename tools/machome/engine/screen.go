package main

import (
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/netip"
	"net/url"
	"os/exec"
	"sort"
	"strings"
	"sync"
	"time"
)

// A viewer points at a desktop. Publish the proposed edge *before* sampling
// peers. In concurrent attempts at least the last writer sees the other
// reservations. Reservations never require holding a mutex over the network.
type openings struct {
	sync.Mutex
	targets map[string]bool
}

func (o *openings) begin(id string) bool {
	o.Lock()
	defer o.Unlock()
	if o.targets == nil {
		o.targets = map[string]bool{}
	}
	if o.targets[id] {
		return false
	}
	o.targets[id] = true
	return true
}
func (o *openings) end(id string) { o.Lock(); delete(o.targets, id); o.Unlock() }
func (o *openings) list() []string {
	o.Lock()
	defer o.Unlock()
	result := []string{}
	for id := range o.targets {
		result = append(result, id)
	}
	sort.Strings(result)
	return result
}

var viewers openings

type screenState struct {
	Routes                           map[string]string
	ID                               string
	IPs, Outgoing, Incoming, Pending []string
}

func ipKey(s string) string {
	a, e := netip.ParseAddr(s)
	if e != nil || a.IsLoopback() || a.IsUnspecified() {
		return ""
	}
	return a.Unmap().WithZone("").String()
}
func parseScreens(lines string) (out, in []string, err error) {
	if !strings.Contains(lines, "Foreign Address") {
		return nil, nil, fmt.Errorf("无法读取系统连接表")
	}
	for _, line := range strings.Split(lines, "\n") {
		f := strings.Fields(line)
		if len(f) < 6 || !strings.HasPrefix(f[0], "tcp") {
			continue
		}
		switch f[5] {
		case "ESTABLISHED", "SYN_SENT", "SYN_RECEIVED":
		default:
			continue
		}
		local, remote := strings.HasSuffix(f[3], ".5900"), strings.HasSuffix(f[4], ".5900")
		if !local && !remote {
			continue
		}
		k := strings.LastIndexByte(f[4], '.')
		if k < 0 {
			return nil, nil, fmt.Errorf("无法识别屏幕连接")
		}
		s := f[4][:k]
		a, e := netip.ParseAddr(s)
		if e != nil {
			return nil, nil, fmt.Errorf("无法识别屏幕地址")
		}
		if a.Unmap().IsLoopback() {
			continue
		}
		if remote {
			out = append(out, ipKey(s))
		}
		if local {
			in = append(in, ipKey(s))
		}
	}
	return
}

// Some macOS builds omit the TCP table for a child of a signed app.
// Require proof that lsof can see this bridge's own listener before
// accepting an empty list of client sockets.
func viewerSockets(data string) ([]string, error) {
	visible := false
	out := []string{}
	for _, line := range strings.Split(data, "\n") {
		if line == "n*:49371" {
			visible = true
		}
		if !strings.HasPrefix(line, "n") {
			continue
		}
		_, dst, ok := strings.Cut(line, "->")
		if !ok || !strings.HasSuffix(dst, ":5900") {
			continue
		}
		ip, _, e := net.SplitHostPort(dst)
		if e != nil {
			return nil, e
		}
		if k := ipKey(ip); k != "" {
			out = append(out, k)
		}
	}
	if !visible {
		return nil, fmt.Errorf("未能确认本地连接状态")
	}
	return out, nil
}
func localScreenState(ctx context.Context, id string) (screenState, error) {
	v := screenState{ID: id, Pending: viewers.list(), Routes: map[string]string{}}
	mu.RLock()
	for _, n := range nodes {
		if n.Online && n.Route != "本机" {
			v.Routes[n.Host] = n.ID
		}
	}
	mu.RUnlock()
	addrs, e := net.InterfaceAddrs()
	if e != nil {
		return v, e
	}
	for _, a := range addrs {
		if n, ok := a.(*net.IPNet); ok {
			if k := ipKey(n.IP.String()); k != "" {
				v.IPs = append(v.IPs, k)
			}
		}
	}
	d, e := exec.CommandContext(ctx, "/usr/sbin/netstat", "-anW", "-p", "tcp").Output()
	if e == nil {
		v.Outgoing, v.Incoming, e = parseScreens(string(d))
		if e == nil {
			return v, nil
		}
	}
	d, e = exec.CommandContext(ctx, "/usr/sbin/lsof", "-nwP", "-iTCP:5900,49371", "-FpnT").Output()
	if e != nil {
		return v, e
	}
	v.Outgoing, e = viewerSockets(string(d))
	return v, e
}
func serveScreens(w http.ResponseWriter, r *http.Request) {
	mu.RLock()
	id := me.ID
	mu.RUnlock()
	if r.Method != "GET" || id == "" || r.Header.Get("X-MacHome-Target") != id {
		http.NotFound(w, r)
		return
	}
	ctx, cancel := context.WithTimeout(r.Context(), 2*time.Second)
	defer cancel()
	s, e := localScreenState(ctx, id)
	if e != nil {
		http.Error(w, "screen state unavailable", 503)
		return
	}
	w.Header().Set("Cache-Control", "no-store")
	json.NewEncoder(w).Encode(s)
}
func readScreens(ctx context.Context, n Node) (screenState, error) {
	if n.Route == "本机" {
		return localScreenState(ctx, n.ID)
	}
	var v screenState
	if !safeNode(n) {
		return v, fmt.Errorf("设备地址无效")
	}
	req, e := http.NewRequestWithContext(ctx, "GET", "https://"+net.JoinHostPort(n.Host, "49371")+"/screen-state", nil)
	if e != nil {
		return v, e
	}
	req.Header.Set("X-MacHome-Target", n.ID)
	client := http.Client{Transport: tr, CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }}
	resp, e := client.Do(req)
	if e != nil {
		return v, e
	}
	defer resp.Body.Close()
	if resp.StatusCode != 200 || json.NewDecoder(io.LimitReader(resp.Body, 128<<10)).Decode(&v) != nil || v.ID != n.ID || len(v.IPs) == 0 {
		return v, fmt.Errorf("未能确认设备状态，请升级 Mac Home")
	}
	return v, nil
}

type ScreenEdge struct{ From, To, State string }
type ScreenReport struct {
	From, To, Code, Message string
	Allowed                 bool
	Cycle                   []string `json:",omitempty"`
	Connections             []ScreenEdge
}

func label(n Node) string {
	if n.Alias != "" {
		return n.Alias
	}
	if n.Name != "" {
		return n.Name + " · " + n.ID[:min(6, len(n.ID))]
	}
	return n.ID
}
func screenPlan(src, dst Node, roster []Node, states map[string]screenState, trying bool) ScreenReport {
	names := map[string]string{}
	owners := map[string]string{}
	ambiguous := map[string]bool{}
	unknown := map[string]bool{}
	for _, n := range roster {
		names[n.ID] = label(n)
		s, ok := states[n.ID]
		if !ok {
			unknown[n.ID] = true
			continue
		}
		for _, ip := range append([]string{n.Host}, s.IPs...) {
			k := ipKey(ip)
			if k == "" {
				continue
			}
			if prev := owners[k]; prev != "" && prev != n.ID {
				ambiguous[k] = true
			}
			owners[k] = n.ID
		}
	}
	g := map[string]map[string]string{}
	add := func(from, to, kind string) {
		if g[from] == nil {
			g[from] = map[string]string{}
		}
		if g[from][to] != "socket" {
			g[from][to] = kind
		}
	}
	// Different sites can reuse 192.168.x.y. Prefer each observer's
	// own authenticated routing table over a global IP match.
	resolve := func(s screenState, k string) string {
		if id := s.Routes[k]; id != "" {
			if _, ok := states[id]; ok {
				return id
			}
			return ""
		}
		if ambiguous[k] {
			return ""
		}
		return owners[k]
	}
	for id, s := range states {
		for _, target := range s.Pending {
			if trying && id == src.ID && target == dst.ID {
				continue
			}
			add(id, target, "reserved")
			if _, ok := states[target]; !ok {
				unknown[target] = true
			}
		}
		for _, ip := range s.Outgoing {
			k := ipKey(ip)
			to := resolve(s, k)
			if to == "" {
				unknown[id] = true
				continue
			}
			add(id, to, "socket")
		}
		for _, ip := range s.Incoming {
			k := ipKey(ip)
			if from := resolve(s, k); from != "" {
				add(from, id, "socket")
			}
		}
	}
	r := ScreenReport{From: label(src), To: label(dst), Connections: []ScreenEdge{}}
	for from, m := range g {
		for to, kind := range m {
			r.Connections = append(r.Connections, ScreenEdge{names[from], names[to], kind})
		}
	}
	sort.Slice(r.Connections, func(i, j int) bool {
		a, b := r.Connections[i], r.Connections[j]
		if a.From != b.From {
			return a.From < b.From
		}
		return a.To < b.To
	})
	deny := func(code, msg string) ScreenReport { r.Code = code; r.Message = msg; return r }
	if src.ID == dst.ID {
		return deny("self", "不能控制本机屏幕")
	}
	if !dst.Online {
		return deny("offline", "目标设备离线")
	}
	// Search from the proposed destination back to the viewer. Reconstruct
	// the actual shortest return path for people and MCP clients.
	queue := []string{dst.ID}
	parent := map[string]string{dst.ID: ""}
	incomplete := ""
	for len(queue) > 0 {
		u := queue[0]
		queue = queue[1:]
		if u == src.ID {
			for x := u; x != ""; x = parent[x] {
				r.Cycle = append(r.Cycle, names[x])
			}
			for i, j := 0, len(r.Cycle)-1; i < j; i, j = i+1, j-1 {
				r.Cycle[i], r.Cycle[j] = r.Cycle[j], r.Cycle[i]
			}
			r.Cycle = append([]string{label(src)}, r.Cycle...)
			return deny("cycle", "已阻止屏幕循环："+strings.Join(r.Cycle, " → ")+"。请先退出现有链路中的一个屏幕共享客户端或登录窗口，再重试。文件和远程命令仍可用。")
		}
		if unknown[u] {
			incomplete = names[u]
			if incomplete == "" {
				incomplete = u
			}
		}
		for v := range g[u] {
			if _, ok := parent[v]; !ok {
				parent[v] = u
				queue = append(queue, v)
			}
		}
	}
	if _, ok := states[src.ID]; !ok {
		return deny("unknown", "本机无法核实屏幕连接，请稍后重试")
	}
	if incomplete != "" {
		return deny("unknown", "无法核实 "+incomplete+" 的屏幕连接。请确认链路中的 Mac 均在线并已更新，或先退出未识别的屏幕共享窗口。")
	}
	if g[src.ID][dst.ID] != "" {
		return deny("existing", "已有连接或正在登录，请使用已打开的屏幕共享窗口。若已断开，请退出该屏幕共享客户端后重试。")
	}
	if !dst.Screen {
		return deny("disabled", "目标机未开启屏幕共享")
	}
	r.Code = "ready"
	r.Allowed = true
	r.Message = "当前可发起屏幕共享，未发现闭环。"
	return r
}

// Use the account advertised by the destination. Never send a password.
func screenURL(dst Node) string {
	u := url.URL{Scheme: "vnc", Host: dst.Host}
	if name := strings.TrimSpace(dst.User); name != "" && !strings.ContainsAny(name, ":\r\n\x00") {
		u.User = url.User(name)
	}
	return u.String()
}

func screenCommand(roster []Node, dst Node, open bool) Response {
	src := roster[0]
	if src.Route != "本机" || src.ID == "" || dst.ID == "" {
		return Response{Error: "无法确认本机身份"}
	}
	action := "screen-check"
	finish := func(r ScreenReport) Response {
		result := Result{ID: dst.ID, Name: dst.Name, Route: dst.Route, Action: action, OK: !open || r.Code == "requested", Message: r.Message}
		if open {
			logEvent(result)
		}
		return Response{Results: []Result{result}, Screen: &r}
	}
	if open {
		action = "screen"
		if !viewers.begin(dst.ID) {
			return finish(ScreenReport{From: label(src), To: label(dst), Code: "existing", Message: "该屏幕共享窗口已经打开或正在连接。请先退出对应的屏幕共享客户端。"})
		}
	}
	keep := false
	defer func() {
		if open && !keep {
			viewers.end(dst.ID)
		}
	}()
	ctx, cancel := context.WithTimeout(context.Background(), 3500*time.Millisecond)
	defer cancel()
	states := map[string]screenState{}
	var m sync.Mutex
	var wg sync.WaitGroup
	for _, n := range roster {
		if n.Online {
			wg.Go(func() {
				if s, e := readScreens(ctx, n); e == nil {
					m.Lock()
					states[n.ID] = s
					m.Unlock()
				}
			})
		}
	}
	wg.Wait()
	plan := screenPlan(src, dst, roster, states, open)
	if !open || !plan.Allowed {
		return finish(plan)
	}
	// A fresh instance isolates the lifetime of this request. Keep the
	// reservation across login sheets, socket loss and native auto-reconnect.
	cmd := exec.Command("/usr/bin/open", "-n", "-W", "-b", "com.apple.ScreenSharing", screenURL(dst))
	fail := func(e error) Response {
		plan.Code = "launch_failed"
		plan.Allowed = false
		plan.Message = "无法打开屏幕共享：" + e.Error()
		return finish(plan)
	}
	if e := cmd.Start(); e != nil {
		return fail(e)
	}
	done := make(chan error, 1)
	keep = true
	go func() { err := cmd.Wait(); viewers.end(dst.ID); done <- err }()
	select {
	case e := <-done:
		if e != nil {
			return fail(e)
		}
	case <-time.After(500 * time.Millisecond):
	}
	plan.Code = "requested"
	plan.Message = "已请求打开屏幕共享。请在系统窗口确认登录，结束时用 ⌘Q 退出该屏幕共享客户端。"
	return finish(plan)
}
