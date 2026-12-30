package main

import (
	"bufio"
	"encoding/json"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
)

type object = map[string]any

func toolsList() []object {
	var out []object
	for _, t := range []struct {
		name, desc string
		read       bool
		fields     []string
	}{
		{"devices", "List Mac Home members, Alias, and local mount paths for files. Check online, routes, SSH and Screen listener status and deployment preferences. Local paths are usable with the client's existing file tools.", true, nil},
		{"app_version", "Check an app's installed version, signing team, path and build on selected Macs. A missing app is returned as not installed.", true, []string{"to", "app"}},
		{"deploy_app", "Install or update a signed macOS application in parallel on chosen Macs. Use the absolute path to one local .app, not a DMG. Inspect each result. Never launch or close running apps.", false, []string{"to", "path"}},
		{"rollback_app", "Restore the previous backup of a specific .app on chosen Macs. Use only for an explicitly requested rollback.", false, []string{"to", "app"}},
		{"files", "Read-only. List up to 100 entries in a folder, or resolve one file to a usable full local path on the mounted Mac. Default volume is 个人目录. Use devices for volume names. No screen session needed.", true, []string{"to", "volume", "path"}},
		{"screen_check", "Read-only live check for opening a desktop from this Mac. Returns Allowed, Code, Cycle and Connections. A socket alone does not prove login. Never bypass a blocked path with raw VNC.", true, []string{"to"}},
		{"screen", "Open one Apple Screen Sharing window on this Mac after the mandatory cycle check. For code and file tasks prefer run and files. Do not retry a blocked cycle via shell. Opening does not confirm login.", false, []string{"to"}},
		{"run", "Run an explicitly requested development command on selected Macs through system SSH, or locally for local targets. Pass an argv array. Requires SSH pairing. Do not include credentials. Check per-device results.", false, []string{"to", "argv"}},
	} {
		props := object{}
		for _, field := range t.fields {
			switch field {
			case "to":
				props[field] = object{"type": "string", "description": "Device ID(s) or configured aliases (e.g. A or B) from devices, comma-separated. Use all only if explicitly requested, as it includes this Mac."}
			case "app":
				props[field] = object{"type": "string", "description": "Exact app name, for example Kitestring.app."}
			case "volume":
				props[field] = object{"type": "string", "description": "Optional mounted volume name from devices"}
			case "path":
				if t.name == "files" {
					props[field] = object{"type": "string", "description": "Optional path relative to the selected volume, e.g. Documents"}
					continue
				}
				props[field] = object{"type": "string", "description": "Absolute path of a signed .app on the source Mac."}
			case "argv":
				props[field] = object{"type": "array", "items": object{"type": "string"}, "minItems": 1, "description": "Executable followed by its individual arguments. No implicit shell expansion."}
			}
		}
		schema := object{"type": "object", "properties": props, "additionalProperties": false}
		if len(t.fields) > 0 {
			schema["required"] = t.fields
			if t.name == "files" {
				schema["required"] = []string{"to"}
			}
		}
		out = append(out, object{"name": t.name, "description": t.desc, "inputSchema": schema, "annotations": object{"readOnlyHint": t.read, "destructiveHint": !t.read, "openWorldHint": true}})
	}
	return out
}

type input struct {
	ID     json.RawMessage `json:"id"`
	Method string
	Params struct {
		Name, ProtocolVersion string
		Arguments             struct {
			To, App, Path, Volume string
			Argv                  []string
		}
	}
}

func mcpResult(text string, bad bool) object {
	return object{"content": []object{{"type": "text", "text": text}}, "isError": bad}
}
func tool(q input) object {
	a := q.Params.Arguments
	var args []string
	if q.Params.Name != "devices" && (a.To == "" || strings.HasPrefix(a.To, "-")) {
		return mcpResult("Missing target.", true)
	}
	switch q.Params.Name {
	case "devices":
		args = []string{"list"}
	case "app_version", "rollback_app":
		if !validApp(a.App) {
			return mcpResult("Expected app name.", true)
		}
		cmd := "version"
		if q.Params.Name == "rollback_app" {
			cmd = "rollback"
		}
		args = []string{cmd, a.App, "--to", a.To}
	case "deploy_app":
		if !filepath.IsAbs(a.Path) {
			return mcpResult("Expected absolute path.", true)
		}
		args = []string{"deploy", a.Path, "--to", a.To}
	case "screen_check":
		args = []string{"screen-check", "--to", a.To}
	case "files":
		args = []string{"files", "--to", a.To}
		if a.Volume != "" {
			args = append(args, "--volume", a.Volume)
		}
		if a.Path != "" {
			args = append(args, "./"+a.Path)
			if filepath.IsAbs(a.Path) {
				return mcpResult("Use a relative path.", true)
			}
		}
	case "screen":
		args = []string{"screen", "--to", a.To}
	case "run":
		if len(a.Argv) == 0 {
			return mcpResult("Missing argv.", true)
		}
		args = append([]string{"run", "--to", a.To, "--"}, a.Argv...)
	default:
		return mcpResult("Unknown tool", true)
	}
	exe, e := os.Executable()
	if e != nil {
		return mcpResult(e.Error(), true)
	}
	d, e := exec.Command(exe, args...).Output()
	if len(d) == 0 && e != nil {
		return mcpResult(e.Error(), true)
	}
	return mcpResult(string(d), e != nil)
}
func mcp() int {
	s := bufio.NewScanner(os.Stdin)
	s.Buffer(make([]byte, 4096), 4<<20)
	encoder := json.NewEncoder(os.Stdout)
	for s.Scan() {
		var q input
		if json.Unmarshal(s.Bytes(), &q) != nil {
			encoder.Encode(object{"jsonrpc": "2.0", "id": nil, "error": object{"code": -32700, "message": "Parse error"}})
			continue
		}
		if len(q.ID) == 0 {
			continue
		}
		answer := object{"jsonrpc": "2.0", "id": q.ID}
		switch q.Method {
		case "initialize":
			v := q.Params.ProtocolVersion
			switch v {
			case "2024-11-05", "2025-03-26", "2025-06-18", "2025-11-25":
			default:
				v = "2025-06-18"
			}
			answer["result"] = object{"protocolVersion": v, "capabilities": object{"tools": object{}}, "serverInfo": object{"name": "mac-home", "version": "1.2.4"}}
		case "ping":
			answer["result"] = object{}
		case "tools/list":
			answer["result"] = object{"tools": toolsList()}
		case "tools/call":
			answer["result"] = tool(q)
		default:
			answer["error"] = object{"code": -32601, "message": "Method not found"}
		}
		if encoder.Encode(answer) != nil {
			return 1
		}
	}
	return 0
}
func integrate() int {
	exe, err := os.Executable()
	if err != nil {
		return failure(err.Error())
	}
	for _, client := range []string{"codex", "claude"} {
		path, e := exec.LookPath(client)
		if e != nil {
			for _, dir := range []string{filepath.Join(userHome, ".local/bin"), "/usr/local/bin", "/opt/homebrew/bin", "/Applications/Codex.app/Contents/Resources"} {
				p := filepath.Join(dir, client)
				if v, e := os.Stat(p); e == nil && v.Mode()&0111 != 0 {
					path = p
					break
				}
			}
		}
		if path == "" {
			fmt.Println(client, "未找到命令行客户端")
			continue
		}
		if b, e := exec.Command(path, "mcp", "get", "mac-home").CombinedOutput(); e == nil {
			if strings.Contains(string(b), exe) {
				fmt.Println(client, "已配置")
			} else {
				fmt.Println(client, "已有同名配置，未覆盖")
			}
			continue
		}
		args := []string{"mcp", "add"}
		if client == "claude" {
			args = append(args, "--scope", "user")
		}
		args = append(args, "mac-home", "--", exe, "mcp")
		if e := exec.Command(path, args...).Run(); e != nil {
			fmt.Println(client, "注册失败，请检查客户端版本")
		} else {
			fmt.Println(client, "已注册，重新打开客户端后生效")
		}
	}
	return 0
}
