package main

import (
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func TestApp(t *testing.T) {
	if os.Getenv("SMOKE") == "" {
		t.Skip()
	}
	root := t.TempDir()
	mount := filepath.Join(t.TempDir(), "Mac Home · 家庭卷")
	if err := os.Mkdir(mount, 0500); err != nil {
		t.Fatal(err)
	}
	k := make([]byte, 32)
	rand.Read(k)
	key := hex.EncodeToString(k)
	p := exec.Command("../Mac Home.app/Contents/MacOS/HomeBridge")
	fake, e := os.MkdirTemp("/tmp", "mh-go-")
	if e != nil {
		t.Fatal(e)
	}
	defer os.RemoveAll(fake)
	p.Env = append(os.Environ(), "HOME="+fake)
	input, _ := p.StdinPipe()
	output, _ := p.StdoutPipe()
	p.Stderr = os.Stderr
	if err := p.Start(); err != nil {
		t.Fatal(err)
	}
	defer func() { input.Close(); p.Wait() }()
	json.NewEncoder(input).Encode(Config{ID: "one", Key: key, Shares: []Share{{ID: "disk", Path: root, Name: "test"}}})
	var r Report
	if e := json.NewDecoder(output).Decode(&r); e != nil || r.Error != "" {
		t.Fatal(e, r)
	}
	tr = &http.Transport{TLSClientConfig: identity(key)}
	report := update(Config{ID: "two", Tail: []string{"127.0.0.1"}})
	if len(report.Peers) != 1 {
		t.Fatal("discovery", report)
	}
	u := report.Peers[0].Shares[0].Link
	if o, e := exec.Command("/sbin/mount_webdav", "-S", "-v", "Mac Home 文件测试", u, mount).CombinedOutput(); e != nil {
		t.Fatal(e, string(o))
	}
	defer func() {
		if err := exec.Command("/sbin/umount", mount).Run(); err != nil {
			t.Error(err)
		}
	}()
	data := strings.Repeat("Mac Home", 1024*1024)
	file := filepath.Join(mount, "测试文件.bin")
	start := time.Now()
	if e := os.WriteFile(file, []byte(data), 0600); e != nil {
		t.Fatal(e)
	}
	if v, e := os.ReadFile(filepath.Join(root, "测试文件.bin")); e != nil || string(v) != data {
		t.Fatal("write", e, len(v))
	}
	fmt.Println("8 MiB verified", time.Since(start))
	if e := os.Rename(file, file+"2"); e != nil {
		t.Fatal(e)
	}
	if v, e := os.ReadFile(file + "2"); e != nil || string(v) != data {
		t.Fatal("read", e, len(v))
	}
	if e := os.Remove(file + "2"); e != nil {
		t.Fatal(e)
	}
	o, _ := exec.Command("df", "-h", mount).Output()
	fmt.Println(string(o))
}
