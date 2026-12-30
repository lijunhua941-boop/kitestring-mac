package main

import (
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
)

func TestRealDeploy(t *testing.T) {
	source := os.Getenv("TEST_MAC_APP")
	if source == "" {
		t.Skip("set TEST_MAC_APP to a signed app")
	}
	name := filepath.Base(source)
	if _, err := os.Stat(filepath.Join("/Applications", name)); !os.IsNotExist(err) {
		t.Fatal("need a test app with a distinct name")
	}
	fake, e := os.MkdirTemp("/tmp", "mh-e2e-")
	if e != nil {
		t.Fatal(e)
	}
	defer os.RemoveAll(fake)
	previous := support
	defer func() { support = previous }()
	support = filepath.Join(fake, "control")
	os.Mkdir(support, 0700)
	binary := "../Mac Home.app/Contents/MacOS/HomeBridge"
	proc := exec.Command(binary)
	proc.Env = append(os.Environ(), "HOME="+fake)
	input, _ := proc.StdinPipe()
	output, _ := proc.StdoutPipe()
	proc.Stderr = os.Stderr
	if err := proc.Start(); err != nil {
		t.Fatal(err)
	}
	defer func() { input.Close(); proc.Wait() }()
	k := make([]byte, 32)
	rand.Read(k)
	key := hex.EncodeToString(k)
	config := Config{ID: "test-device-001", Name: "Test", User: "test", Deploy: true, Key: key}
	encoder, decoder := json.NewEncoder(input), json.NewDecoder(output)
	send := func() {
		encoder.Encode(config)
		var report Report
		if e := decoder.Decode(&report); e != nil || report.Error != "" {
			t.Fatal(e, report)
		}
	}
	send()
	command := func(args ...string) Response {
		c := exec.Command(binary, args...)
		c.Env = proc.Env
		d, e := c.CombinedOutput()
		var v Response
		if e != nil || json.Unmarshal(d, &v) != nil || v.Error != "" {
			t.Fatal(args, e, string(d))
		}
		t.Log(args[0], string(d))
		return v
	}
	r := command("list")
	if len(r.Nodes) != 1 || !r.Nodes[0].Deploy {
		t.Fatal(r)
	}
	command("run", "--to", "local", "--", "/usr/bin/uname", "-m")
	v := command("version", name, "--to", "all")
	if v.Results[0].App != nil {
		t.Fatal("unexpected installed app")
	}
	tr = &http.Transport{TLSClientConfig: identity(key)}
	n := Node{ID: config.ID, Name: config.Name, Host: "127.0.0.1", Online: true, Deploy: true, Route: "Tailscale"}
	a, d, e := pack(source)
	if e != nil {
		t.Fatal(e)
	}
	defer os.Remove(a)
	bad := doOne(n, "deploy", name, strings.Repeat("0", 64), a)
	if bad.OK || !strings.Contains(bad.Message, "校验失败") {
		t.Fatal("bad digest", bad)
	}
	x := doOne(n, "deploy", name, d, a)
	if !x.OK || x.App == nil || !strings.HasPrefix(x.App.Path, fake) {
		t.Fatal("deployment", x)
	}
	t.Log("remote verified", x.App.Version)
	v = command("deploy", source, "--to", "all")
	if v.Results[0].Message != "已是相同构建" {
		t.Fatal(v)
	}
	v = command("version", name, "--to", "all")
	if v.Results[0].App.Hash != x.App.Hash {
		t.Fatal("wrong version")
	}
	config.Deploy = false
	send()
	v2 := doOne(n, "rollback", name, "", "")
	if v2.OK || !strings.Contains(v2.Message, "未开启") {
		t.Fatal("disabled", v2)
	}
	config.Deploy = true
	send()
	if second := os.Getenv("TEST_MAC_APP_NEXT"); second != "" {
		v = command("deploy", second, "--to", "all")
		if v.Results[0].Backup == "" {
			t.Fatal("no backup")
		}
		v = command("rollback", name, "--to", "all")
		if v.Results[0].App.Hash != x.App.Hash {
			t.Fatal("rollback")
		}
	}
	c := exec.Command(binary, "history")
	c.Env = proc.Env
	if d, e := c.Output(); e != nil || len(d) == 0 {
		t.Fatal(e)
	}
}
func TestGuards(t *testing.T) {
	previous := support
	defer func() { support = previous }()
	support = t.TempDir()
	if safeLink("contents/a", "../../../out") || safeLink("contents/link", "/etc") {
		t.Fatal("unsafe path")
	}
	if !safeLink("Contents/Resources", "Versions/Current") {
		t.Fatal("symlink")
	}
	if validApp("../app.app") || validApp("Mac Home.app") {
		t.Fatal("invalid")
	}
	if _, e := selectNodes([]Node{{ID: "abcdefa"}, {ID: "abcdefb"}}, "abcdef"); e == nil {
		t.Fatal("ambiguous")
	}
	out := doOne(Node{}, "version", "test.app", "", "")
	if out.OK {
		t.Fatal("offline")
	}
	if quoted("hello'you") != "'hello'\\''you'" {
		t.Fatal("quote")
	}
}
