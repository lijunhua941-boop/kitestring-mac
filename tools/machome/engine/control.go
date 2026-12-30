package main

import (
	"context"

	"encoding/json"

	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"sort"
	"strings"
	"sync"
	"time"
)

type Node struct {
	Alias                                 string `json:",omitempty"`
	Login                                 bool
	ProtectedFolders                      string
	ID, Name, User, Host, Route, Arch, OS string
	Online, Deploy, SSH, Screen           bool
	MS                                    int
	Volumes                               map[string]string
}
type Command struct{ Action, Arg, To, Volume string }
type Response struct {
	Screen  *ScreenReport `json:",omitempty"`
	Files   *FileReport   `json:",omitempty"`
	Error   string        `json:",omitempty"`
	Nodes   []Node        `json:",omitempty"`
	Results []Result      `json:",omitempty"`
}

var nodes []Node
var remembered = map[string]string{}
var osver = func() string {
	d, _ := exec.Command("/usr/bin/sw_vers", "-productVersion").Output()
	return strings.TrimSpace(string(d))
}()
var journal sync.Mutex

func logEvent(result Result) {
	journal.Lock()
	defer journal.Unlock()
	f, e := os.OpenFile(filepath.Join(support, "events.jsonl"), os.O_WRONLY|os.O_APPEND|os.O_CREATE, 0600)
	if e != nil {
		return
	}
	defer f.Close()
	json.NewEncoder(f).Encode(struct {
		Time time.Time
		Result
	}{time.Now(), result})
}
func available(port string) bool {
	conn, e := net.DialTimeout("tcp4", "127.0.0.1:"+port, 150*time.Millisecond)
	if e != nil {
		return false
	}
	conn.Close()
	return true
}
func record(c Config, r Report) {
	if remembered == nil {
		remembered = map[string]string{}
	}
	toNode := func(p Peer) Node {
		n := Node{Login: p.Login, ProtectedFolders: p.ProtectedFolders, ID: p.ID, Name: p.Name, User: p.User, Host: p.Host, Route: p.Route, Arch: p.Arch, OS: p.OS, Online: true, Deploy: p.Deploy, SSH: p.SSH, Screen: p.Screen, MS: p.MS, Volumes: map[string]string{}}
		for _, s := range p.Shares {
			if v := c.Mounts[s.Link]; v != "" {
				n.Volumes[s.Name] = v
			}
		}
		return n
	}
	mu.RLock()
	self := toNode(me)
	mu.RUnlock()
	self.Route = "本机"
	self.Host = "127.0.0.1"
	for _, s := range c.Shares {
		self.Volumes[s.Name] = s.Path
	}
	list := []Node{self}
	known := map[string]bool{self.ID: true}
	changed := false
	for _, p := range r.Peers {
		if p.ID == "" || known[p.ID] {
			continue
		}
		known[p.ID] = true
		list = append(list, toNode(p))
		if remembered[p.ID] != p.Name {
			remembered[p.ID] = p.Name
			changed = true
		}
	}
	for id, name := range remembered {
		if !known[id] {
			list = append(list, Node{ID: id, Name: name, Route: "离线"})
		}
	}
	if changed {
		d, _ := json.Marshal(remembered)
		tmp := filepath.Join(support, "members.tmp")
		if os.WriteFile(tmp, d, 0600) == nil {
			os.Rename(tmp, filepath.Join(support, "members.json"))
		}
	}
	aliases := loadAliases()
	for i := range list {
		list[i].Alias = aliases[list[i].ID]
	}
	sort.Slice(list[1:], func(i, j int) bool { return list[i+1].ID < list[j+1].ID })
	mu.Lock()
	nodes = list
	mu.Unlock()
}
func selectNodes(list []Node, to string) ([]Node, error) {
	if to == "all" {
		return list, nil
	}
	var chosen []Node
	seen := map[string]bool{}
	for _, s := range strings.Split(to, ",") {
		var hits []Node
		for _, n := range list {
			if (s == "local" && n.Route == "本机") || strings.EqualFold(s, n.ID) || (len(s) >= 6 && strings.HasPrefix(strings.ToLower(n.ID), strings.ToLower(s))) || s == n.Name || (n.Alias != "" && strings.EqualFold(n.Alias, s)) {
				hits = append(hits, n)
			}
		}
		if len(hits) != 1 {
			return nil, fmt.Errorf("目标 %q 不存在或不唯一，请使用 list 中的设备 ID", s)
		}
		if !seen[hits[0].ID] {
			chosen = append(chosen, hits[0])
			seen[hits[0].ID] = true
		}
	}
	return chosen, nil
}
func handleRemote(w http.ResponseWriter, r *http.Request) {
	mu.RLock()
	p := me
	mu.RUnlock()
	if r.Method != "POST" || r.Header.Get("X-MacHome-Target") != p.ID {
		http.NotFound(w, r)
		return
	}
	q := r.URL.Query()
	action, name := q.Get("action"), q.Get("name")
	if !p.Deploy && action != "version" {
		json.NewEncoder(w).Encode(Result{Message: "目标机未开启应用部署"})
		return
	}
	r.Body = http.MaxBytesReader(w, r.Body, maxPackage)
	out := operate(action, name, q.Get("digest"), r.Body)
	if out.OK && action == "deploy" {
		out.VerifiedSHA256 = q.Get("digest")
		out.VerifiedBytes = r.ContentLength
	}
	out.Name = p.Name
	out.ID = p.ID
	out.Route = r.RemoteAddr
	logEvent(out)
	json.NewEncoder(w).Encode(out)
}
func doOne(n Node, action, name, digest, archive string) (out Result) {
	defer func() { out.ID = n.ID; out.Name = n.Name; out.Route = n.Route; out.Action = action; logEvent(out) }()
	fail := func(e string) Result { return Result{Message: e} }
	if !n.Online {
		return fail("设备离线，未执行")
	}
	if !n.Deploy && action != "version" {
		return fail("设备未授权应用部署")
	}
	var body io.Reader
	var size int64
	if archive != "" {
		f, e := os.Open(archive)
		if e != nil {
			return fail(e.Error())
		}
		defer f.Close()
		body = f
		v, e := f.Stat()
		if e != nil {
			return fail(e.Error())
		}
		size = v.Size()
	}
	if n.Route == "本机" {
		out = operate(action, name, digest, body)
		if out.OK && action == "deploy" {
			out.VerifiedSHA256 = digest
			out.VerifiedBytes = size
		}
		return out
	}
	q := url.Values{"name": {name}, "action": {action}, "digest": {digest}}
	req, e := http.NewRequest("POST", "https://"+net.JoinHostPort(n.Host, "49371")+"/ops?"+q.Encode(), body)
	if e != nil {
		return fail(e.Error())
	}
	req.Header.Set("X-MacHome-Target", n.ID)
	req.ContentLength = size
	client := http.Client{Transport: tr, Timeout: 30 * time.Minute, CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }}
	resp, e := client.Do(req)
	if e != nil {
		return fail(e.Error())
	}
	defer resp.Body.Close()
	if resp.StatusCode != 200 {
		return fail(resp.Status)
	}
	if e = json.NewDecoder(io.LimitReader(resp.Body, 65536)).Decode(&out); e != nil {
		return fail(e.Error())
	}
	return out
}
func batch(c Command) Response {
	mu.RLock()
	list := nodes
	mu.RUnlock()
	if len(list) == 0 {
		return Response{Error: "正在发现设备，请稍后重试"}
	}
	if c.Action == "list" {
		return Response{Nodes: list}
	}
	selected, e := selectNodes(list, c.To)
	if e != nil {
		return Response{Error: e.Error()}
	}
	if c.Action == "files" {
		if len(selected) != 1 {
			return Response{Error: "请选择一个设备的卷"}
		}
		return files(selected[0], c.Volume, c.Arg)
	}
	if c.Action == "screen" || c.Action == "screen-check" {
		if len(selected) != 1 {
			return Response{Error: "请只选择一台目标 Mac"}
		}
		return screenCommand(list, selected[0], c.Action == "screen")
	}
	if c.Action != "deploy" && c.Action != "version" && c.Action != "rollback" {
		return Response{Error: "未知指令"}
	}
	name := filepath.Base(c.Arg)
	if !validApp(name) {
		return Response{Error: "需要应用名或完整路径，例如 Kitestring.app"}
	}
	var archive, digest string
	if c.Action == "deploy" {
		if !filepath.IsAbs(c.Arg) {
			return Response{Error: "需要绝对路径"}
		}
		if _, e = inspect(c.Arg, true); e != nil {
			return Response{Error: e.Error()}
		}
		archive, digest, e = pack(c.Arg)
		if e != nil {
			return Response{Error: e.Error()}
		}
		defer os.Remove(archive)
	}
	res := Response{Results: make([]Result, len(selected))}
	var wg sync.WaitGroup
	for i, n := range selected {
		wg.Go(func() { res.Results[i] = doOne(n, c.Action, name, digest, archive) })
	}
	wg.Wait()
	return res
}
func socket() string { return filepath.Join(support, "control.sock") }
func controls() error {
	if e := os.MkdirAll(support, 0700); e != nil {
		return e
	}
	os.Remove(socket())
	l, e := net.Listen("unix", socket())
	if e != nil {
		return e
	}
	if e = os.Chmod(socket(), 0600); e != nil {
		l.Close()
		return e
	}
	if d, e := os.ReadFile(filepath.Join(support, "members.json")); e == nil {
		json.Unmarshal(d, &remembered)
	}
	srv := http.Server{ReadHeaderTimeout: 5 * time.Second, Handler: http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var c Command
		if r.Method != "POST" || r.URL.Path != "/v1" || json.NewDecoder(io.LimitReader(r.Body, 16384)).Decode(&c) != nil {
			http.Error(w, "bad request", 400)
			return
		}
		w.Header().Set("Content-Type", "application/json")
		json.NewEncoder(w).Encode(batch(c))
	})}
	go srv.Serve(l)
	return nil
}
func call(c Command) Response {
	t := &http.Transport{DialContext: func(ctx context.Context, _, _ string) (net.Conn, error) {
		return (&net.Dialer{}).DialContext(ctx, "unix", socket())
	}}
	defer t.CloseIdleConnections()
	b, _ := json.Marshal(c)
	resp, e := (&http.Client{Transport: t, Timeout: 35 * time.Minute}).Post("http://local/v1", "application/json", strings.NewReader(string(b)))
	if e != nil {
		return Response{Error: "请先在 Mac Home 加入家庭并开启共享。" + e.Error()}
	}
	defer resp.Body.Close()
	var v Response
	if e = json.NewDecoder(resp.Body).Decode(&v); e != nil {
		v.Error = e.Error()
	}
	return v
}
func localInfo(p *Peer, c Config) {
	p.Login = c.Login
	p.ProtectedFolders = "未检查"
	p.OS = osver
	p.Arch = runtime.GOARCH
	p.User = c.User
	p.Deploy = c.Deploy
	p.SSH = available("22")
	p.Screen = available("5900")
}
