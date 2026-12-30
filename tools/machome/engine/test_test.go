package main

import (
	"crypto/tls"
	"fmt"
	"io"
	"net/http"
	"os"
	"strings"
	"testing"
	"time"
)

func TestLoop(t *testing.T) {
	cfg := identity(strings.Repeat("af", 32))
	tr = &http.Transport{TLSClientConfig: cfg}
	l, e := tls.Listen("tcp4", "127.0.0.1:0", cfg)
	if e != nil {
		t.Fatal(e)
	}
	defer l.Close()
	go http.Serve(l, http.HandlerFunc(serve))
	update(Config{ID: "a", Shares: []Share{{ID: "s", Path: t.TempDir()}}})
	url := link("a", "s", l.Addr().String())
	req, _ := http.NewRequest("PUT", url+"test.txt", strings.NewReader("hello"))
	r, e := http.DefaultClient.Do(req)
	if e != nil || r.StatusCode > 299 {
		t.Fatal(e, r)
	}
	r, e = http.Get(url + "test.txt")
	if e != nil {
		t.Fatal(e)
	}
	v, _ := io.ReadAll(r.Body)
	if string(v) != "hello" {
		t.Fatal(string(v))
	}
	fmt.Println("passed")
	if os.Getenv("MOUNT") != "" {
		os.WriteFile("../url", []byte(url), 0600)
		time.Sleep(150 * time.Second)
	}
}
