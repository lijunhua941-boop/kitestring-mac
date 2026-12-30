package main

import (
	"bufio"
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"golang.org/x/net/webdav"
	"math/big"
	"net"
	"net/http"
	"net/http/httputil"
	"os"
	"path"
	"strings"
	"sync"
	"syscall"
	"time"
)

type staged struct {
	*os.File
	root      *os.Root
	tmp, dest string
	failed    bool
}

func (s *staged) Abort() { s.failed = true }
func (s *staged) Close() error {
	e := s.File.Close()
	if !s.failed && e == nil {
		e = s.root.Rename(s.tmp, s.dest)
		if e == nil {
			return nil
		}
	}
	s.root.Remove(s.tmp)
	if e == nil {
		return os.ErrInvalid
	}
	return e
}

type FS struct{ *os.Root }

func (f FS) Space(i int) string {
	var st syscall.Statfs_t
	syscall.Statfs(f.Name(), &st)
	b := uint64(st.Bsize)
	return fmt.Sprint([]uint64{st.Bavail * b, (st.Blocks - st.Bfree) * b, st.Blocks * b / 512, (st.Blocks - st.Bfree) * b / 512}[i])
}
func (f FS) blocked(s string) bool {
	n := strings.ToLower("/" + rel(s) + "/")
	return strings.Contains(n, "/library/application support/machome/") || (f.Name() == "/System/Volumes/Data" && strings.HasPrefix(n, "/volumes/"))
}

func rel(s string) string { return strings.TrimPrefix(path.Clean("/"+s), "/") }
func file(s string) string {
	if rel(s) == "" {
		return "."
	}
	return rel(s)
}
func (f FS) Mkdir(_ context.Context, s string, m os.FileMode) error {
	if f.blocked(s) {
		return os.ErrPermission
	}
	return f.Root.Mkdir(file(s), 0700)
}
func (f FS) OpenFile(_ context.Context, s string, i int, m os.FileMode) (webdav.File, error) {
	if f.blocked(s) {
		return nil, os.ErrPermission
	}
	if v, e := f.Root.Stat(file(s)); e == nil && !v.IsDir() && !v.Mode().IsRegular() {
		return nil, os.ErrPermission
	}
	if i&os.O_TRUNC != 0 {
		dest := file(s)
		if dest == "." {
			return nil, os.ErrPermission
		}
		mode := os.FileMode(0600)
		if v, e := f.Root.Lstat(dest); e == nil {
			mode = v.Mode().Perm()
			if !v.Mode().IsRegular() || mode&0222 == 0 {
				return nil, os.ErrPermission
			}
		}
		tmp := path.Join(path.Dir(dest), ".machome-"+rand.Text())
		fp, e := f.Root.OpenFile(tmp, i|os.O_EXCL, mode)
		if e != nil {
			return nil, e
		}
		return &staged{fp, f.Root, tmp, dest, false}, nil
	}
	return f.Root.OpenFile(file(s), i, 0600)
}
func (f FS) RemoveAll(_ context.Context, s string) error {
	if f.blocked(s) || file(s) == "." {
		return os.ErrPermission
	}
	return f.Root.RemoveAll(file(s))
}
func (f FS) Rename(_ context.Context, a, b string) error {
	if f.blocked(a) || f.blocked(b) || file(a) == "." || file(b) == "." {
		return os.ErrPermission
	}
	return f.Root.Rename(file(a), file(b))
}
func (f FS) Stat(_ context.Context, s string) (os.FileInfo, error) {
	if f.blocked(s) {
		return nil, os.ErrPermission
	}
	return f.Root.Stat(file(s))
}

type Share struct {
	ID, Name, Path, Link string
	Device, Free         int64
}
type Peer struct {
	Login                 bool
	ProtectedFolders      string
	User, Arch, OS        string
	Deploy, SSH, Screen   bool
	ID, Name, Route, Host string
	Local                 []string
	MS                    int
	Shares                []Share
}
type Config struct {
	Login         bool
	User          string
	Deploy        bool
	Mounts        map[string]string
	Key, ID, Name string
	Shares        []Share
	LAN, Tail     []string
}
type Report struct {
	Peers []Peer
	Error string
}
type exported struct {
	Share
	locks webdav.LockSystem
}

var mu sync.RWMutex
var me Peer
var shares = map[string]exported{}

func serve(w http.ResponseWriter, r *http.Request) {
	mu.RLock()
	p := me
	s, ok := shares[r.Header.Get("X-MacHome-Share")]
	mu.RUnlock()
	if r.URL.Path == "/info" {
		json.NewEncoder(w).Encode(p)
		return
	}
	a := strings.SplitN(r.URL.Path, "/", 3)
	if !ok || len(a) < 3 || len(a[1]) != 32 {
		http.NotFound(w, r)
		return
	}
	root, e := os.OpenRoot(s.Path)
	if e != nil {
		http.Error(w, "Unavailable", 503)
		return
	}
	defer root.Close()
	if s.Device != 0 {
		v, e := root.Stat(".")
		if e != nil || int64(v.Sys().(*syscall.Stat_t).Dev) != s.Device {
			http.Error(w, "Disk changed", 503)
			return
		}
	}
	h := webdav.Handler{Prefix: "/" + a[1], FileSystem: FS{root}, LockSystem: s.locks}
	if r.Method == "PROPFIND" && r.Header.Get("Depth") != "0" {
		r.Header.Set("Depth", "1")
	}
	h.ServeHTTP(w, r)
}
func identity(key string) *tls.Config {
	seed, e := hex.DecodeString(key)
	if e != nil || len(seed) != 32 {
		panic("invalid code")
	}
	k := ed25519.NewKeyFromSeed(seed)
	t := &x509.Certificate{SerialNumber: big.NewInt(1), DNSNames: []string{"home.invalid"}, NotBefore: time.Unix(1577836800, 0), NotAfter: time.Unix(4102444800, 0), KeyUsage: x509.KeyUsageDigitalSignature | x509.KeyUsageCertSign, IsCA: true, BasicConstraintsValid: true}
	der, e := x509.CreateCertificate(rand.Reader, t, t, k.Public(), k)
	if e != nil {
		panic(e)
	}
	cert, _ := x509.ParseCertificate(der)
	pool := x509.NewCertPool()
	pool.AddCert(cert)
	return &tls.Config{Certificates: []tls.Certificate{{Certificate: [][]byte{der}, PrivateKey: k}}, MinVersion: tls.VersionTLS13, RootCAs: pool, ClientCAs: pool, ClientAuth: tls.RequireAndVerifyClientCert, ServerName: "home.invalid"}
}

var tr *http.Transport

type bridge struct {
	net.Listener
	addr, link string
}

var bridges = map[string]*bridge{}

func link(id, sid, addr string) string {
	key := id + "/" + sid
	b := bridges[key]
	if b == nil {
		l, e := net.Listen("tcp4", "127.0.0.1:0")
		if e != nil {
			return ""
		}
		var token [16]byte
		rand.Read(token[:])
		prefix := "/" + hex.EncodeToString(token[:]) + "/"
		b = &bridge{l, addr, "http://" + l.Addr().String() + prefix}
		bridges[key] = b
		proxy := httputil.ReverseProxy{Transport: tr, Rewrite: func(p *httputil.ProxyRequest) {
			mu.RLock()
			p.Out.URL.Host = b.addr
			mu.RUnlock()
			p.Out.URL.Scheme = "https"
			p.Out.Host = p.In.Host
			p.Out.Header.Set("X-MacHome-Share", sid)
			p.Out.Header.Set("X-MacHome-Target", id)
		}}
		srv := http.Server{ReadHeaderTimeout: 10 * time.Second, Handler: http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			if r.Host != l.Addr().String() || !strings.HasPrefix(r.URL.Path, prefix) {
				http.NotFound(w, r)
				return
			}
			proxy.ServeHTTP(w, r)
		})}
		go srv.Serve(l)
	}
	mu.Lock()
	b.addr = addr
	mu.Unlock()
	return b.link
}

var learned []string

func localIPs() map[string]*net.IPNet {
	out := map[string]*net.IPNet{}
	ifs, _ := net.Interfaces()
	for _, i := range ifs {
		if !strings.HasPrefix(i.Name, "en") || i.Flags&net.FlagUp == 0 {
			continue
		}
		addrs, _ := i.Addrs()
		for _, a := range addrs {
			if n, ok := a.(*net.IPNet); ok && n.IP.To4() != nil && n.IP.IsPrivate() {
				out[n.IP.String()] = n
			}
		}
	}
	return out
}

var networks = localIPs

func preferRoute(route string, elapsed time.Duration, previous string, cost time.Duration) bool {
	if route != previous {
		return route == "局域网"
	}
	return elapsed < cost
}
func update(c Config) Report { return probe(c, true) }
func probe(c Config, first bool) Report {
	out := Report{Peers: []Peer{}}
	mu.Lock()
	me = Peer{ID: c.ID, Name: c.Name, Shares: []Share{}}
	localInfo(&me, c)
	local := networks()
	for ip := range local {
		me.Local = append(me.Local, ip)
	}
	known := map[string]bool{}
	for _, ip := range append(c.LAN, learned...) {
		for _, sub := range local {
			if sub.Contains(net.ParseIP(ip)) && local[ip] == nil {
				known[ip] = true
			}
		}
	}
	c.LAN = nil
	learned = nil
	for ip := range known {
		c.LAN = append(c.LAN, ip)
	}
	next := map[string]exported{}
	for _, s := range c.Shares {
		root, e := os.OpenRoot(s.Path)
		if e != nil {
			out.Error = "无法访问 " + s.Name
			continue
		}
		root.Close()
		locks := shares[s.ID].locks
		if locks == nil {
			locks = webdav.NewMemLS()
		}
		next[s.ID] = exported{s, locks}
		var info syscall.Statfs_t
		if syscall.Statfs(s.Path, &info) == nil {
			s.Free = int64(info.Bavail) * int64(info.Bsize)
		}
		s.Path = ""
		s.Device = 0
		me.Shares = append(me.Shares, s)
	}
	shares = next
	mu.Unlock()
	type hit struct {
		Peer
		addr string
		cost time.Duration
	}
	best := map[string]hit{}
	var wg sync.WaitGroup
	var m sync.Mutex
	for i, hosts := range [][]string{c.LAN, c.Tail} {
		for _, ip := range hosts {
			v := net.ParseIP(ip)
			if v == nil || v.To4() == nil || v.IsMulticast() || v.IsUnspecified() {
				continue
			}
			wg.Go(func() {
				addr := net.JoinHostPort(ip, "49371")
				start := time.Now()
				client := http.Client{Timeout: 2500 * time.Millisecond, Transport: tr, CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }}
				res, e := client.Get("https://" + addr + "/info")
				if e != nil {
					return
				}
				defer res.Body.Close()
				var p Peer
				if json.NewDecoder(res.Body).Decode(&p) != nil || p.ID == c.ID || p.ID == "" {
					return
				}
				d := time.Since(start)
				p.Host = ip
				p.MS = int(d.Milliseconds())
				p.Route = "局域网"
				if i == 1 {
					p.Route = "Tailscale"
					// Priority is independent of transient latency.
				}
				m.Lock()
				defer m.Unlock()
				if old, ok := best[p.ID]; !ok || preferRoute(p.Route, d, old.Route, old.cost) {
					best[p.ID] = hit{p, addr, d}
				}
			})
		}
	}
	wg.Wait()
	retry := false
	for _, h := range best {
		learned = append(learned, h.Local...)
		if h.Route == "Tailscale" {
			for _, ip := range h.Local {
				for _, sub := range local {
					if !known[ip] && local[ip] == nil && sub.Contains(net.ParseIP(ip)) {
						retry = true
					}
				}
			}
		}
	}
	if retry && first && len(c.LAN) < 128 {
		c.LAN = append(c.LAN, learned...)
		return probe(c, false)
	}
	for _, h := range best {
		for j, s := range h.Shares {
			h.Shares[j].Link = link(h.ID, s.ID, h.addr)
		}
		out.Peers = append(out.Peers, h.Peer)
	}
	return out
}
func main() {
	if len(os.Args) > 1 {
		os.Exit(cli(os.Args[1:]))
	}
	scan := bufio.NewScanner(os.Stdin)
	enc := json.NewEncoder(os.Stdout)
	for scan.Scan() {
		var c Config
		if json.Unmarshal(scan.Bytes(), &c) != nil {
			continue
		}
		if tr == nil {
			cfg := identity(c.Key)
			tr = &http.Transport{TLSClientConfig: cfg, MaxIdleConnsPerHost: 8, IdleConnTimeout: 60 * time.Second, DisableCompression: true, DialContext: (&net.Dialer{Timeout: 4 * time.Second}).DialContext}
			l, e := tls.Listen("tcp4", ":49371", cfg)
			if e != nil {
				enc.Encode(Report{Peers: []Peer{}, Error: fmt.Sprint(e)})
				return
			}
			if e := controls(); e != nil {
				enc.Encode(Report{Peers: []Peer{}, Error: fmt.Sprint(e)})
				return
			}
			srv := http.Server{ReadHeaderTimeout: 8 * time.Second, IdleTimeout: 60 * time.Second, Handler: http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				if r.URL.Path != "/info" && r.Header.Get("X-MacHome-Target") != c.ID {
					http.NotFound(w, r)
					return
				}
				if r.URL.Path == "/screen-state" {
					serveScreens(w, r)
					return
				}
				if r.URL.Path == "/ops" {
					handleRemote(w, r)
					return
				}
				serve(w, r)
			})}
			go srv.Serve(l)
		}
		r := update(c)
		record(c, r)
		enc.Encode(r)
	}
}
