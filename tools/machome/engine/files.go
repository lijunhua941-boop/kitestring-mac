package main

import (
	"encoding/json"
	"io"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"syscall"
)

// These names are local preferences. Network peers cannot overwrite them.
func loadAliases() map[string]string {
	var a map[string]string
	b, e := os.ReadFile(filepath.Join(support, "aliases.json"))
	if e != nil || json.Unmarshal(b, &a) != nil {
		return nil
	}
	for id, name := range a {
		if name == "" || len(name) > 64 || strings.ContainsAny(name, ",/\r\n") || name == "local" || name == "all" || strings.HasPrefix(name, "-") {
			delete(a, id)
		}
	}
	return a
}

type FileEntry struct {
	Name               string
	Directory, Symlink bool
}
type FileReport struct {
	ID, Volume, Path string
	Directory        bool
	Bytes            int64
	Entries          []FileEntry `json:",omitempty"`
	More             bool        `json:",omitempty"`
}

func files(n Node, volume, rel string) Response {
	if !n.Online {
		return Response{Error: "目标离线"}
	}
	if volume == "" {
		volume = "Kitestring Shared"
		if n.Volumes[volume] == "" {
			volume = "个人目录"
		}
	}
	mount := n.Volumes[volume]
	if mount == "" || !filepath.IsAbs(mount) {
		return Response{Error: "该卷尚未挂载，请确认卷名并在 Mac Home 连接"}
	}
	if rel == "" {
		rel = "."
	}
	if !filepath.IsLocal(rel) {
		return Response{Error: "请选择卷内的相对路径"}
	}
	if n.Route != "本机" {
		var st syscall.Statfs_t
		if syscall.Statfs(mount, &st) != nil || st.Fstypename != [16]int8{'w', 'e', 'b', 'd', 'a', 'v'} {
			return Response{Error: "挂载已失效，请重新连接该卷"}
		}
	}
	root, e := os.OpenRoot(mount)
	if e != nil {
		return Response{Error: e.Error()}
	}
	defer root.Close()
	rel = filepath.Clean(rel)
	info, e := root.Stat(rel)
	if e != nil {
		return Response{Error: e.Error()}
	}
	r := &FileReport{ID: n.ID, Volume: volume, Path: filepath.Join(mount, rel), Directory: info.IsDir(), Bytes: info.Size()}
	if info.IsDir() {
		d, e := root.Open(rel)
		if e != nil {
			return Response{Error: e.Error()}
		}
		defer d.Close()
		rows, e := d.ReadDir(101)
		if e != nil && e != io.EOF {
			return Response{Error: e.Error()}
		}
		if len(rows) > 100 {
			rows = rows[:100]
			r.More = true
		}
		for _, x := range rows {
			r.Entries = append(r.Entries, FileEntry{x.Name(), x.IsDir(), x.Type()&os.ModeSymlink != 0})
		}
		sort.Slice(r.Entries, func(i, j int) bool { return r.Entries[i].Name < r.Entries[j].Name })
	}
	return Response{Files: r}
}
