package main

import (
	"archive/tar"
	"crypto/sha256"
	"debug/macho"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"runtime"
	"strings"
	"sync"
	"time"
)

const maxPackage = int64(12 << 30)

var installer sync.Mutex
var userHome, _ = os.UserHomeDir()
var support = filepath.Join(userHome, "Library/Application Support/MacHome")
var appDir = filepath.Join(userHome, "Applications")
var systemDir = "/Applications"
var team = signingTeam()

type AppInfo struct {
	Name, ID, Version, Build, Team, Hash, Path string
}
type Result struct {
	VerifiedSHA256                   string `json:",omitempty"`
	VerifiedBytes                    int64  `json:",omitempty"`
	ID, Name, Route, Action, Message string
	OK                               bool
	App                              *AppInfo `json:",omitempty"`
	Backup                           string   `json:",omitempty"`
}

func validApp(n string) bool {
	return filepath.Base(n) == n && len(n) > 4 && strings.HasSuffix(n, ".app") && !strings.HasPrefix(n, ".") && !strings.ContainsAny(n, "\x00\n\r:\\") && n != "Mac Home.app"
}
func line(data []byte, key string) string {
	for _, v := range strings.Split(string(data), "\n") {
		if strings.HasPrefix(v, key+"=") {
			return strings.TrimPrefix(v, key+"=")
		}
	}
	return ""
}
func signingTeam() string {
	exe, e := os.Executable()
	if e != nil {
		return ""
	}
	d, _ := exec.Command("/usr/bin/codesign", "-dv", "--verbose=2", exe).CombinedOutput()
	return line(d, "TeamIdentifier")
}
func inspect(dir string, verify bool) (*AppInfo, error) {
	v, e := os.Lstat(dir)
	if e != nil {
		return nil, e
	}
	if !v.IsDir() || !validApp(filepath.Base(dir)) {
		return nil, errors.New("请选择独立 .app 应用，Mac Home 自身需单独更新")
	}
	if verify {
		if !regexp.MustCompile("^[A-Z0-9]{10}$").MatchString(team) {
			return nil, errors.New("Mac Home 缺少可信开发团队签名")
		}
		req := "anchor apple generic and certificate leaf[subject.OU] = \"" + team + "\""
		if e := exec.Command("/usr/bin/codesign", "--verify", "--deep", "--strict", "-R="+req, dir).Run(); e != nil && exec.Command("/usr/sbin/spctl", "--assess", "--type", "execute", dir).Run() != nil {
			return nil, errors.New("应用未通过系统验证，开发中的构建请用团队签名 " + team)
		}
	}
	d, e := exec.Command("/usr/bin/codesign", "-dv", "--verbose=3", dir).CombinedOutput()
	if e != nil {
		return nil, errors.New("无法读取应用签名")
	}
	prop := func(k string) string {
		x, _ := exec.Command("/usr/bin/plutil", "-extract", k, "raw", "-o", "-", filepath.Join(dir, "Contents/Info.plist")).Output()
		return strings.TrimSpace(string(x))
	}
	a := &AppInfo{filepath.Base(dir), line(d, "Identifier"), prop("CFBundleShortVersionString"), prop("CFBundleVersion"), line(d, "TeamIdentifier"), line(d, "CDHash"), dir}
	if a.ID == "" || a.ID != prop("CFBundleIdentifier") || a.ID == "org.kitestring.MacHome" || a.Hash == "" {
		return nil, errors.New("应用标识不匹配或不支持自更新")
	}
	if verify && (a.Team == "" || a.Team == "not set") {
		return nil, errors.New("开发团队不匹配")
	}
	if verify {
		exe := prop("CFBundleExecutable")
		if exe == "" || filepath.Base(exe) != exe {
			return nil, errors.New("主程序路径无效")
		}
		bin := filepath.Join(dir, "Contents/MacOS", exe)
		cpu := macho.CpuArm64
		if runtime.GOARCH == "amd64" {
			cpu = macho.CpuAmd64
		}
		native := false
		if file, err := macho.OpenFat(bin); err == nil {
			for _, a := range file.Arches {
				if a.Cpu == cpu {
					native = true
				}
			}
			file.Close()
		} else if single, err := macho.Open(bin); err == nil {
			native = single.Cpu == cpu
			single.Close()
		}
		if !native {
			return nil, errors.New("缺少目标 Mac 的原生架构或无法检查架构")
		}
	}
	return a, nil
}

// Write a single archive for the whole batch. The receiver only accepts
// directories, regular files, and relative links confined to the bundle.
func pack(dir string) (string, string, error) {
	f, e := os.CreateTemp("", "machome-*.tar")
	if e != nil {
		return "", "", e
	}
	h := sha256.New()
	w := tar.NewWriter(io.MultiWriter(f, h))
	var n int64
	e = filepath.Walk(dir, func(p string, v os.FileInfo, err error) error {
		if err != nil {
			return err
		}
		if p == dir {
			return nil
		}
		name, err := filepath.Rel(dir, p)
		if err != nil {
			return err
		}
		var target string
		if v.Mode()&os.ModeSymlink != 0 {
			target, err = os.Readlink(p)
			if err != nil {
				return err
			}
			if !safeLink(name, target) {
				return errors.New("应用包含指向包外的链接")
			}
		}
		if !v.IsDir() && !v.Mode().IsRegular() && target == "" {
			return errors.New("不支持的文件类型")
		}
		hdr, err := tar.FileInfoHeader(v, target)
		if err != nil {
			return err
		}
		hdr.Name = name
		hdr.Uid = 0
		hdr.Gid = 0
		hdr.Uname = ""
		hdr.Gname = ""
		if err = w.WriteHeader(hdr); err != nil {
			return err
		}
		if !v.Mode().IsRegular() {
			return nil
		}
		n += v.Size()
		if n > maxPackage {
			return errors.New("应用超过 12 GiB")
		}
		src, err := os.Open(p)
		if err != nil {
			return err
		}
		defer src.Close()
		_, err = io.Copy(w, src)
		return err
	})
	if err := w.Close(); e == nil {
		e = err
	}
	if err := f.Close(); e == nil {
		e = err
	}
	if e != nil {
		os.Remove(f.Name())
		return "", "", e
	}
	return f.Name(), fmt.Sprintf("%x", h.Sum(nil)), nil
}
func safeLink(name, target string) bool {
	return target != "" && !filepath.IsAbs(target) && filepath.IsLocal(filepath.Join(filepath.Dir(name), target))
}
func unpack(dst, digest string, r io.Reader) error {
	root, e := os.OpenRoot(dst)
	if e != nil {
		return e
	}
	defer root.Close()
	h := sha256.New()
	in := io.TeeReader(io.LimitReader(r, maxPackage+1), h)
	tr := tar.NewReader(in)
	links := map[string]string{}
	var size int64
	for i := 0; ; i++ {
		a, err := tr.Next()
		if err == io.EOF {
			break
		}
		if err != nil {
			return err
		}
		if i > 250000 || !filepath.IsLocal(a.Name) || filepath.Clean(a.Name) != a.Name || a.Name == "." {
			return errors.New("包内路径无效")
		}
		if a.Size < 0 || a.Size > maxPackage-size {
			return errors.New("应用过大")
		}
		size += a.Size
		switch a.Typeflag {
		case tar.TypeDir:
			err = root.Mkdir(a.Name, 0755)
		case tar.TypeReg:
			var f *os.File
			f, err = root.OpenFile(a.Name, os.O_CREATE|os.O_EXCL|os.O_WRONLY, os.FileMode(a.Mode)&0755|0600)
			if err == nil {
				_, err = io.Copy(f, tr)
				if ce := f.Close(); err == nil {
					err = ce
				}
			}
		case tar.TypeSymlink:
			if !safeLink(a.Name, a.Linkname) {
				return errors.New("链接超出应用")
			}
			links[a.Name] = a.Linkname
		default:
			return errors.New("不支持的包格式")
		}
		if err != nil {
			return err
		}
	}
	if _, e = io.Copy(io.Discard, in); e != nil {
		return e
	}
	if fmt.Sprintf("%x", h.Sum(nil)) != digest {
		return errors.New("传输校验失败")
	}
	for name, target := range links {
		if e = root.Symlink(target, name); e != nil {
			return e
		}
	}
	return nil
}
func destination(name string) (string, error) {
	p, q := filepath.Join(appDir, name), filepath.Join(systemDir, name)
	_, a := os.Lstat(p)
	_, b := os.Lstat(q)
	if a == nil && b == nil {
		return "", errors.New("用户与系统目录均已安装同名应用，请先消除重复")
	}
	if b == nil {
		return q, nil
	}
	if a != nil && !os.IsNotExist(a) {
		return "", a
	}
	return p, nil
}
func operate(action, name, digest string, body io.Reader) (out Result) {
	out.Action = action
	fail := func(e error) Result { out.Message = e.Error(); out.OK = false; return out }
	if !validApp(name) {
		return fail(errors.New("应用名称无效"))
	}
	installer.Lock()
	defer installer.Unlock()
	path, e := destination(name)
	if e != nil {
		return fail(e)
	}
	old, e := inspect(path, false)
	if e != nil && !os.IsNotExist(e) {
		return fail(e)
	}
	if action == "version" {
		out.App = old
		out.OK = true
		out.Message = "未安装"
		if old != nil {
			out.Message = "已安装 " + old.Version
		}
		return
	}
	if action != "deploy" && action != "rollback" {
		return fail(errors.New("不支持的操作"))
	}
	if e = os.MkdirAll(filepath.Dir(path), 0755); e != nil {
		return fail(e)
	}
	backups := filepath.Join(support, "Backups", name+".versions")
	var src string
	if action == "rollback" {
		entries, _ := os.ReadDir(backups)
		if len(entries) == 0 || old == nil {
			return fail(errors.New("没有可回滚版本"))
		}
		src = filepath.Join(backups, entries[len(entries)-1].Name(), name)
	} else {
		tmp, err := os.MkdirTemp(filepath.Dir(path), ".machome-stage-")
		if err != nil {
			return fail(err)
		}
		defer os.RemoveAll(tmp)
		src = filepath.Join(tmp, name)
		if err = os.Mkdir(src, 0755); err != nil {
			return fail(err)
		}
		if err = unpack(src, digest, body); err != nil {
			return fail(err)
		}
	}
	candidate, e := inspect(src, true)
	if e != nil {
		return fail(e)
	}
	if old != nil {
		if candidate.ID != old.ID || candidate.Team != old.Team {
			return fail(errors.New("拒绝覆盖不同标识或签名团队的应用"))
		}
		if old.Hash == candidate.Hash {
			if _, e = inspect(path, true); e == nil {
				out.App = old
				out.Message = "已是相同构建"
				out.OK = true
				return
			}
		}
		ps, err := exec.Command("/bin/ps", "-axo", "comm=").Output()
		if err != nil || strings.Contains(string(ps), path+"/Contents/") {
			return fail(errors.New("请先退出正在运行的 " + name + "，再重试"))
		}
		folder := filepath.Join(backups, time.Now().UTC().Format("20060102-150405.000000000"))
		if e = os.MkdirAll(folder, 0700); e != nil {
			return fail(e)
		}
		bak := filepath.Join(folder, name)
		if e = os.Rename(path, bak); e != nil {
			os.Remove(folder)
			return fail(e)
		}
		out.Backup = bak
	}
	if e = os.Rename(src, path); e != nil {
		if out.Backup != "" {
			if err := os.Rename(out.Backup, path); err != nil {
				return fail(fmt.Errorf("无法恢复旧版，备份位于 %s", out.Backup))
			}
			os.Remove(filepath.Dir(out.Backup))
			out.Backup = ""
		}
		return fail(e)
	}
	if action == "rollback" {
		os.Remove(filepath.Dir(src))
	}
	candidate.Path = path
	out.App = candidate
	out.OK = true
	out.Message = "安装成功 " + candidate.Version
	if action == "rollback" {
		out.Message = "已回滚至 " + candidate.Version
	}
	return
}
