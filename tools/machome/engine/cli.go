package main

import (
	"context"
	"encoding/json"
	"fmt"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"strings"
	"sync"
	"time"
)

const usage = `Mac Home 1.2
  machome list                                    设备、线路、服务、挂载路径
  machome version Kitestring.app --to all         查询安装版本
  machome deploy /path/Kitestring.app --to all    并行安装或更新
  machome rollback Kitestring.app --to ID         恢复上一个版本
  machome files [相对路径] --to ID [--volume 卷名]    列出挂载目录或返回文件路径
  machome screen-check --to ID                    只检查当前连接和闭环
  machome screen --to ID                          用系统屏幕共享打开一台 Mac
  machome ssh-setup --to ID                       用户在终端首次配置 SSH
  machome run --to ID,ID -- /usr/bin/uname -m     通过系统 SSH 并行运行命令
  machome connect-ai                              注册本机 Codex 和 Claude Code 的 MCP 服务
  machome history                                 本机操作记录，JSON Lines
  --to 使用 list 中的设备 ID、唯一前缀（至少 6 位）、名称、别名、local 或 all（包含本机）。
  命令输出 JSON。任一设备失败或离线均返回非零退出码。`

func output(r Response) int {
	enc := json.NewEncoder(os.Stdout)
	enc.SetIndent("", "  ")
	enc.Encode(r)
	if r.Error != "" {
		return 2
	}
	for _, v := range r.Results {
		if !v.OK {
			return 1
		}
	}
	return 0
}
func failure(msg string) int { return output(Response{Error: msg}) }
func keyFile() string        { return filepath.Join(support, "SSH", "mac_home_ed25519") }
func hostOptions(n Node) []string {
	return []string{"-o", "HostKeyAlias=machome-" + strings.ToLower(n.ID), "-o", "UseKeychain=yes", "-o", "ConnectTimeout=8", "-o", "ForwardAgent=no"}
}
func safeNode(n Node) bool {
	return net.ParseIP(n.Host) != nil && regexp.MustCompile("^[a-zA-Z0-9_-]+$").MatchString(n.ID) && regexp.MustCompile("^[a-zA-Z0-9_][a-zA-Z0-9_.-]*$").MatchString(n.User)
}
func interactive(program string, args ...string) error {
	p := exec.Command(program, args...)
	p.Stdin = os.Stdin
	p.Stdout = os.Stdout
	p.Stderr = os.Stderr
	return p.Run()
}
func setup(n Node) int {
	if !safeNode(n) || !n.Online || n.Route == "本机" {
		return failure("请选择一台在线的远端 Mac")
	}
	if !n.SSH {
		return failure("请先在目标 Mac 打开系统设置 → 通用 → 共享 → 远程登录")
	}
	k := keyFile()
	if err := os.MkdirAll(filepath.Dir(k), 0700); err != nil {
		return failure(err.Error())
	}
	if _, e := os.Stat(k); os.IsNotExist(e) {
		fmt.Println("首次创建本机专用 SSH 密钥，请设置密钥口令。下一步由 macOS 钥匙串记住。")
		if err := interactive("/usr/bin/ssh-keygen", "-t", "ed25519", "-C", "Mac Home", "-f", k); err != nil {
			return failure("未创建密钥")
		}
		if err := interactive("/usr/bin/ssh-add", "--apple-use-keychain", k); err != nil {
			return failure("无法将密钥加入钥匙串，请在系统终端操作")
		}
	}
	fmt.Printf("将本机公钥添加到 %s (%s@%s)，首次连接请核对主机指纹。\n", n.Name, n.User, n.Host)
	args := append([]string{"-i", k + ".pub"}, hostOptions(n)...)
	if e := interactive("/usr/bin/ssh-copy-id", append(args, n.User+"@"+n.Host)...); e != nil {
		return failure("未完成 SSH 配对")
	}
	return output(Response{Results: []Result{runNode(n, []string{"/usr/bin/whoami"})}})
}
func quoted(s string) string { return "'" + strings.ReplaceAll(s, "'", "'\\''") + "'" }

type limited struct {
	b         strings.Builder
	truncated bool
}

func (l *limited) Write(p []byte) (int, error) {
	n := len(p)
	if v := 4*1024*1024 - l.b.Len(); v < n {
		p = p[:v]
		l.truncated = true
	}
	l.b.Write(p)
	return n, nil
}
func runNode(n Node, args []string) Result {
	out := Result{Name: n.Name, ID: n.ID, Route: n.Route, Action: "run"}
	if !n.Online {
		out.Message = "设备离线"
		return out
	}
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Minute)
	defer cancel()
	var c *exec.Cmd
	if n.Route == "本机" {
		c = exec.CommandContext(ctx, args[0], args[1:]...)
	} else {
		if !safeNode(n) || !n.SSH {
			out.Message = "检查目标机远程登录与用户名"
			return out
		}
		a := append(hostOptions(n), "-o", "BatchMode=yes", "-o", "StrictHostKeyChecking=yes")
		if _, e := os.Stat(keyFile()); e == nil {
			a = append(a, "-i", keyFile())
		}
		q := make([]string, len(args))
		for i, v := range args {
			q[i] = quoted(v)
		}
		a = append(a, n.User+"@"+n.Host, strings.Join(q, " "))
		c = exec.CommandContext(ctx, "/usr/bin/ssh", a...)
	}
	var buf limited
	c.Stdout = &buf
	c.Stderr = &buf
	c.WaitDelay = 3 * time.Second
	e := c.Run()
	out.OK = e == nil
	out.Message = buf.b.String()
	if e != nil {
		out.Message += "\n" + e.Error()
	}
	if buf.truncated {
		out.Message += "\n[输出截断至 4 MiB]"
	}
	return out
}
func cli(args []string) int {
	action := args[0]
	if action == "mcp" {
		return mcp()
	}
	if action == "connect-ai" {
		return integrate()
	}
	if action == "--help" || action == "help" || action == "-h" {
		fmt.Println(usage)
		return 0
	}
	if action == "history" {
		b, e := os.ReadFile(filepath.Join(support, "events.jsonl"))
		if os.IsNotExist(e) {
			return 0
		}
		if e != nil {
			return failure(e.Error())
		}
		os.Stdout.Write(b)
		return 0
	}
	c := Command{Action: action}
	var command []string

	for i := 1; i < len(args); i++ {
		if args[i] == "--" {
			command = args[i+1:]
			break
		}
		if action == "files" && args[i] == "--volume" && i+1 < len(args) {
			c.Volume = args[i+1]
			i++
			continue
		}
		if args[i] == "--to" && i+1 < len(args) {
			c.To = args[i+1]
			i++
			continue
		}
		if c.Arg != "" {
			return failure(usage)
		}
		c.Arg = args[i]
	}
	if action == "list" {
		return output(call(c))
	}
	if c.To == "" {
		return failure("请明确指定 --to 目标。" + usage)
	}
	switch action {
	case "deploy", "version", "rollback":
		if action == "deploy" {
			if c.Arg == "" {
				return failure(usage)
			}
			path, e := filepath.Abs(c.Arg)
			if e != nil {
				return failure(e.Error())
			}
			c.Arg = path
		}
		return output(call(c))
	case "screen", "screen-check", "files":
		return output(call(c))
	case "run", "ssh-setup":
		r := call(Command{Action: "list"})
		if r.Error != "" {
			return output(r)
		}
		ns, e := selectNodes(r.Nodes, c.To)
		if e != nil {
			return failure(e.Error())
		}
		if action == "run" {
			if len(command) == 0 {
				return failure(usage)
			}
			var wg sync.WaitGroup
			res := make([]Result, len(ns))
			for i, n := range ns {
				wg.Go(func() { res[i] = runNode(n, command) })
			}
			wg.Wait()
			return output(Response{Results: res})
		}
		if len(ns) != 1 {
			return failure("请指定一台设备")
		}
		n := ns[0]

		return setup(n)
	default:
		return failure(usage)
	}
}
