package main

import (
	"crypto/tls"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"os"
	"strings"
	"testing"
	"time"
)

func TestReal(t *testing.T) {
	dir := t.TempDir()
	os.WriteFile(dir+"/你好.txt", []byte("123"), 0600)
	os.Symlink("/etc", dir+"/outside")
	key := strings.Repeat("ba", 32)
	tr = &http.Transport{TLSClientConfig: identity(key)}
	l, e := tls.Listen("tcp4", "127.0.0.1:0", identity(key))
	if e != nil {
		t.Fatal(e)
	}
	defer l.Close()
	go http.Serve(l, http.HandlerFunc(serve))
	update(Config{ID: "server", Shares: []Share{{ID: "test", Name: "文件", Path: dir}}})
	linkURL := link("server", "test", l.Addr().String())
	req := func(method, n, content string) int {
		if method != "PUT" {
			content = ""
		}
		r, _ := http.NewRequest(method, linkURL+url.PathEscape(n), strings.NewReader(content))
		r.Header.Set("Depth", "1")
		v, e := http.DefaultClient.Do(r)
		if e != nil {
			t.Fatal(e)
		}
		io.Copy(io.Discard, v.Body)
		v.Body.Close()
		return v.StatusCode
	}
	for _, a := range [][3]string{{"PROPFIND", "", "207"}, {"PUT", "写入", "201"}, {"GET", "写入", "200"}, {"DELETE", "写入", "204"}} {
		if status := req(a[0], a[1], "test"); fmt.Sprint(status) != a[2] {
			t.Fatal(a, status)
		}
	}
	if req("GET", "outside", "") < 400 {
		t.Fatal("escaped")
	}
	failconn, e := tls.Dial("tcp4", l.Addr().String(), identity(strings.Repeat("ca", 32)))
	if e == nil {
		failconn.Close()
		t.Fatal("wrong code accepted")
	}
	c, e := net.Dial("tcp", strings.Split(linkURL, "/")[2])
	if e != nil {
		t.Fatal(e)
	}
	fmt.Fprintf(c, "PUT %s HTTP/1.1\r\nHost: %s\r\nContent-Length: 10000\r\n\r\nbroken", linkURL+url.PathEscape("你好.txt"), strings.Split(linkURL, "/")[2])
	c.Close()
	time.Sleep(time.Second / 3)
	v, _ := os.ReadFile(dir + "/你好.txt")
	if string(v) != "123" {
		t.Fatal("interrupted write corrupted file")
	}
}
