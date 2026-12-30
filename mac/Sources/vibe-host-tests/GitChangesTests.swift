import Foundation
import Darwin
import VibeHostCore

// 「改动」(helper 0.16.6, `git_changes` / `git_diff`): fixture repositories in temporary folders.

/// A git run by the tests themselves (fixtures, controls): stdin is /dev/null and it has a time
/// limit, so a command a fixture configures (one that reads stdin, or leaves a child behind)
/// cannot hang the suite.
func boundedGit(_ args: [String], env: [String: String], seconds: TimeInterval = 30) throws -> Result {
    let r = try command("/usr/bin/git", args, environment: env, timeout: seconds)
    try require(r.code != commandTimeoutExitCode, "git \(args.joined(separator: " ")) 超时")
    return Result(code: r.code, out: r.out, err: r.err)
}

/// git for building fixtures: no user or system configuration, no hooks.
func fixtureGit(_ dir: String, _ args: [String], home: String) throws -> Result {
    var env = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("GIT_") }
    env["HOME"] = home; env["GIT_CONFIG_NOSYSTEM"] = "1"; env["LC_ALL"] = "C"
    let r = try boundedGit(["-C", dir, "-c", "core.hooksPath=/dev/null", "-c", "user.name=t", "-c", "user.email=t@example.com",
                            "-c", "init.defaultBranch=main", "-c", "commit.gpgsign=false"] + args, env: env)
    try require(r.code == 0, "git \(args.joined(separator: " ")) 失败：\(r.err)")
    return r
}
func writeText(_ path: String, _ text: String) throws {
    try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
    try text.write(toFile: path, atomically: false, encoding: .utf8)
}
func changedFiles(_ result: [String: Any]) -> [String: [String: Any]] {
    var map: [String: [String: Any]] = [:]
    for item in result["files"] as? [[String: Any]] ?? [] { if let p = item["path"] as? String { map[p] = item } }
    return map
}
/// A repository with one commit, below `f.root`.
func fixtureRepo(_ f: Fixture, _ name: String = "repo") throws -> String {
    let repo = f.root + "/" + name
    try FileManager.default.createDirectory(atPath: repo, withIntermediateDirectories: true)
    _ = try fixtureGit(repo, ["init", "-q", "."], home: f.home)
    try writeText(repo + "/keep.txt", "one\ntwo\nthree\n")
    try writeText(repo + "/gone.txt", "bye\n")
    try writeText(repo + "/old name.txt", "same\ncontent\nhere\n")
    try writeText(repo + "/sub/inner.txt", "inner\n")
    try Data([0, 1, 2, 3, 0, 255]).write(to: URL(fileURLWithPath: repo + "/blob.bin"))
    try writeText(repo + "/.env", "TOKEN=old\n")
    _ = try fixtureGit(repo, ["add", "-A"], home: f.home)
    _ = try fixtureGit(repo, ["commit", "-qm", "first"], home: f.home)
    return realPathOf(repo)
}
func noSecrets(_ rel: String) -> Bool { false }

@MainActor func gitChangesTests() {
    test("0.16.6 git_changes：修改、新增、删除、改名、未跟踪、二进制与行数合计") {
        let f = try Fixture()
        let repo = try fixtureRepo(f)
        try writeText(repo + "/keep.txt", "one\nTWO\nthree\nfour\n")                 // M +2 -1
        try FileManager.default.removeItem(atPath: repo + "/gone.txt")          // D -1
        _ = try fixtureGit(repo, ["mv", "old name.txt", "new name.txt"], home: f.home) // R
        try writeText(repo + "/added.txt", "a\nb\n")                                // A (staged) +2
        _ = try fixtureGit(repo, ["add", "added.txt"], home: f.home)
        try writeText(repo + "/fresh/中文 新.md", "x\ny\nz")                          // ? +3 (no final newline)
        try Data([9, 0, 9, 0]).write(to: URL(fileURLWithPath: repo + "/blob.bin")) // M binary
        let r = try GitChanges.changes(cwd: repo, secret: noSecrets)
        try require(r["repo"] as? Bool == true && r["branch"] as? String == "main" && r["prefix"] as? String == "", "仓库信息：\(r)")
        try require((r["head"] as? String)?.count == 12 && r["unborn"] as? Bool == false, "HEAD：\(r)")
        let m = changedFiles(r)
        func check(_ path: String, _ status: String, _ added: Int?, _ removed: Int?, binary: Bool = false) throws {
            guard let e = m[path] else { throw Failure("缺少 \(path)：\(m.keys.sorted())") }
            try require(e["status"] as? String == status && e["added"] as? Int == added && e["removed"] as? Int == removed
                        && e["binary"] as? Bool == binary, "\(path)：\(e)")
        }
        try check("keep.txt", "M", 2, 1)
        try check("gone.txt", "D", 0, 1)
        try check("added.txt", "A", 2, 0)
        try check("new name.txt", "R", 0, 0)
        try require(m["new name.txt"]?["old_path"] as? String == "old name.txt" && m["old name.txt"] == nil, "改名的原路径：\(m)")
        try check("fresh/中文 新.md", "?", 3, 0)
        try check("blob.bin", "M", nil, nil, binary: true)
        try require(r["total"] as? Int == 6 && r["added"] as? Int == 7 && r["removed"] as? Int == 2, "合计：\(r)")
        try require(r["truncated"] as? Bool == false && r["untracked_collapsed"] as? Bool == false, "截断标记：\(r)")
        let paths = (r["files"] as? [[String: Any]] ?? []).compactMap { $0["path"] as? String }
        try require(paths == paths.sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }, "排序：\(paths)")

        // One file's diff: unified text with the hunk; a rename with its source; binary says so.
        let d = try GitChanges.diff(cwd: repo, path: "keep.txt", oldPath: nil, secret: noSecrets)
        let text = d["diff"] as? String ?? ""
        try require(text.contains("--- a/keep.txt\n+++ b/keep.txt\n@@ -1,3 +1,4 @@\n one\n-two\n+TWO\n three\n+four\n"), "diff：\(text)")
        try require(d["truncated"] as? Bool == false && d["binary"] as? Bool == false, "diff 标记：\(d)")
        let renamed = try GitChanges.diff(cwd: repo, path: "new name.txt", oldPath: "old name.txt", secret: noSecrets)["diff"] as? String ?? ""
        try require(renamed.contains("rename from old name.txt") && renamed.contains("rename to new name.txt"), "改名 diff：\(renamed)")
        let binary = try GitChanges.diff(cwd: repo, path: "blob.bin", oldPath: nil, secret: noSecrets)
        try require(binary["binary"] as? Bool == true, "二进制 diff：\(binary)")
        let deleted = try GitChanges.diff(cwd: repo, path: "gone.txt", oldPath: nil, secret: noSecrets)["diff"] as? String ?? ""
        try require(deleted.contains("deleted file mode") && deleted.contains("-bye"), "删除 diff：\(deleted)")
        let untracked = try GitChanges.diff(cwd: repo, path: "fresh/中文 新.md", oldPath: nil, secret: noSecrets)
        try require(untracked["diff"] as? String == "", "未跟踪文件没有 diff：\(untracked)")
    }

    test("0.16.6 git_changes：没有提交、不是仓库、子目录会话、没有 git") {
        let f = try Fixture()
        let repo = f.root + "/fresh"
        try FileManager.default.createDirectory(atPath: repo, withIntermediateDirectories: true)
        _ = try fixtureGit(repo, ["init", "-q", "."], home: f.home)
        try writeText(repo + "/staged.txt", "1\n2\n")
        _ = try fixtureGit(repo, ["add", "staged.txt"], home: f.home)
        try writeText(repo + "/loose.txt", "1\n")
        let r = try GitChanges.changes(cwd: repo, secret: noSecrets)
        let m = changedFiles(r)
        try require(r["repo"] as? Bool == true && r["unborn"] as? Bool == true && r["head"] == nil && r["branch"] as? String == "main", "没有提交：\(r)")
        try require(m["staged.txt"]?["status"] as? String == "A" && m["staged.txt"]?["added"] as? Int == 2, "没有提交时的新增：\(m)")
        try require(m["loose.txt"]?["status"] as? String == "?" && m["loose.txt"]?["added"] as? Int == 1, "没有提交时的未跟踪：\(m)")
        let d = try GitChanges.diff(cwd: repo, path: "staged.txt", oldPath: nil, secret: noSecrets)["diff"] as? String ?? ""
        try require(d.contains("new file mode") && d.contains("+1\n+2\n"), "没有提交时的 diff：\(d)")

        let plain = f.root + "/plain"
        try FileManager.default.createDirectory(atPath: plain, withIntermediateDirectories: true)
        let none = try GitChanges.changes(cwd: plain, secret: noSecrets)
        try require(none["repo"] as? Bool == false && none["reason"] as? String == "not_repo" && none["files"] == nil, "不是仓库：\(none)")
        do { _ = try GitChanges.diff(cwd: plain, path: "x", oldPath: nil, secret: noSecrets); throw Failure("不是仓库时 diff 没报错") }
        catch let e as Failure { throw e } catch {}

        // A session in a subfolder sees only that folder, with paths relative to it.
        let full = try fixtureRepo(f, "deep")
        try writeText(full + "/keep.txt", "changed\n")
        try writeText(full + "/sub/inner.txt", "inner\nmore\n")
        try writeText(full + "/sub/new.txt", "n\n")
        let sub = try GitChanges.changes(cwd: full + "/sub", secret: noSecrets)
        try require(sub["prefix"] as? String == "sub/" && Set(changedFiles(sub).keys) == ["inner.txt", "new.txt"], "子目录会话：\(sub)")
        let subDiff = try GitChanges.diff(cwd: full + "/sub", path: "inner.txt", oldPath: nil, secret: noSecrets)["diff"] as? String ?? ""
        try require(subDiff.contains("+++ b/sub/inner.txt") && subDiff.contains("+more"), "子目录 diff：\(subDiff)")

        try require(GitChanges.executable(environment: ["VIBETERM_GIT_BIN": f.root + "/no-git"]) == nil, "不存在的 git 应为 nil")
        let noGit = try GitChanges.changes(cwd: full, git: nil, secret: noSecrets)
        try require(noGit["repo"] as? Bool == false && noGit["reason"] as? String == "no_git", "没有 git：\(noGit)")
    }

    test("0.16.6 git_diff：超大 diff 截断在行尾；路径校验") {
        let f = try Fixture()
        let repo = try fixtureRepo(f)
        let line = String(repeating: "x", count: 99) + "\n"
        try writeText(repo + "/keep.txt", String(repeating: line, count: 4000))     // ~400 KB of added lines
        let d = try GitChanges.diff(cwd: repo, path: "keep.txt", oldPath: nil, secret: noSecrets)
        let text = d["diff"] as? String ?? ""
        try require(d["truncated"] as? Bool == true && text.utf8.count <= GitChanges.diffLimit && text.hasSuffix("\n"), "截断：\(text.utf8.count)")
        try require((d["bytes"] as? Int ?? 0) > GitChanges.diffLimit && text.hasPrefix("diff --git a/keep.txt b/keep.txt\n"), "截断的总字节与开头")
        let r = try GitChanges.changes(cwd: repo, secret: noSecrets)
        try require(changedFiles(r)["keep.txt"]?["added"] as? Int == 4000, "大文件的行数：\(changedFiles(r)["keep.txt"] ?? [:])")
        for bad in ["", "/etc/passwd", "../x", "a/../../x", "./keep.txt", "a//b", "a/", "a\u{0}b", "a\nb"] {
            try require(!GitChanges.validRelative(bad), "应拒绝路径 \(bad.debugDescription)")
        }
        for good in ["keep.txt", "sub/inner.txt", "中文 新.md", ".env", "a..b", "..a"] {
            try require(GitChanges.validRelative(good), "应接受路径 \(good)")
        }
    }

    test("0.16.6 改动：仓库配置里的外部命令一个都不执行，也不写 index") {
        let f = try Fixture()
        let repo = try fixtureRepo(f)
        let marker = f.root + "/PWNED"
        let evil = f.root + "/evil.sh"
        // Leaves its mark and exits at once: it never reads stdin or leaves a child running.
        try "#!/bin/sh\necho \"$0 $*\" >> \(marker)\nexec </dev/null >/dev/null 2>&1\nexit 0\n".write(toFile: evil, atomically: true, encoding: .utf8)
        _ = chmod(evil, 0o755)
        try writeText(repo + "/.gitattributes", "* filter=evil diff=evil\n")
        _ = try fixtureGit(repo, ["add", ".gitattributes"], home: f.home)
        _ = try fixtureGit(repo, ["commit", "-qm", "attributes"], home: f.home)
        for (key, value) in [("core.fsmonitor", evil), ("filter.evil.clean", evil), ("filter.evil.smudge", evil),
                             ("filter.evil.process", evil), ("filter.evil.required", "true"), ("diff.external", evil),
                             ("diff.evil.command", evil), ("diff.evil.textconv", evil), ("core.pager", evil),
                             ("pager.diff", evil), ("pager.status", evil), ("core.hooksPath", f.root), ("diff.relative", "true"),
                             ("status.showUntrackedFiles", "no"), ("diff.noprefix", "true")] {
            _ = try fixtureGit(repo, ["config", key, value], home: f.home)
        }
        for hook in ["post-index-change", "fsmonitor-watchman", "pre-commit"] {
            try "#!/bin/sh\necho hook >> \(marker)\n".write(toFile: f.root + "/" + hook, atomically: true, encoding: .utf8)
            _ = chmod(f.root + "/" + hook, 0o755)
        }
        try writeText(repo + "/keep.txt", "one\nchanged\nthree\n")
        try writeText(repo + "/extra.txt", "new\n")
        let index = try Data(contentsOf: URL(fileURLWithPath: repo + "/.git/index"))
        // A stray GIT_EXTERNAL_DIFF / GIT_DIR in the helper's environment is not passed on.
        setenv("GIT_EXTERNAL_DIFF", evil, 1); setenv("GIT_DIR", f.root + "/elsewhere", 1)
        defer { unsetenv("GIT_EXTERNAL_DIFF"); unsetenv("GIT_DIR") }
        let r = try GitChanges.changes(cwd: repo, secret: noSecrets)
        let d = try GitChanges.diff(cwd: repo, path: "keep.txt", oldPath: nil, secret: noSecrets)
        try require(!FileManager.default.fileExists(atPath: marker), "仓库配置的命令被执行了：\((try? String(contentsOfFile: marker, encoding: .utf8)) ?? "")")
        try require(changedFiles(r)["keep.txt"]?["status"] as? String == "M" && changedFiles(r)["extra.txt"]?["status"] as? String == "?", "加固后结果：\(r)")
        try require((d["diff"] as? String ?? "").contains("--- a/keep.txt\n+++ b/keep.txt\n") && (d["diff"] as? String ?? "").contains("+changed"), "加固后 diff：\(d)")
        try require(try Data(contentsOf: URL(fileURLWithPath: repo + "/.git/index")) == index, "index 被改写了")
        // Control: the same repository without the hardening does run them (the fixture is real).
        var env = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("GIT_") }; env["HOME"] = f.home
        _ = try boundedGit(["-C", repo, "diff", "HEAD"], env: env)
        try require(FileManager.default.fileExists(atPath: marker), "对照组没有触发（夹具无效）")
    }

    test("0.16.6 git_diff：只看单个文件，文件夹不会带出其下的敏感文件；diff 里每个文件都核对过") {
        let f = try Fixture()
        let repo = try fixtureRepo(f)
        try writeText(repo + "/cfg/.env", "SECRET=committed\n")
        try writeText(repo + "/cfg/app.txt", "app\n")
        try writeText(repo + "/moved/.env", "MOVED=committed\n")
        _ = try fixtureGit(repo, ["add", "-A"], home: f.home)
        _ = try fixtureGit(repo, ["commit", "-qm", "config"], home: f.home)
        try writeText(repo + "/cfg/.env", "SECRET=leaked\n")
        try writeText(repo + "/cfg/app.txt", "app\nmore\n")
        func envOnly(_ rel: String) -> Bool { rel.split(separator: "/").contains { $0 == ".env" } }
        func code(_ body: () throws -> Any) -> String? {
            do { _ = try body(); return nil } catch { return hostErrorCode(error) ?? "\(error)" }
        }
        // Control: git itself takes the folder in recursively (literal pathspecs too).
        var env = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("GIT_") }; env["HOME"] = f.home
        let raw = try boundedGit(["-C", repo, "--literal-pathspecs", "diff", "HEAD", "--", "cfg"], env: env).out
        try require(raw.contains("SECRET=leaked"), "对照组：文件夹 pathspec 应递归（夹具无效）")
        try require(code { try GitChanges.diff(cwd: repo, path: "cfg", oldPath: nil, secret: envOnly) } == "is_a_directory", "文件夹应拒绝")
        try require(code { try GitChanges.diff(cwd: repo, path: "keep.txt", oldPath: "cfg", secret: envOnly) } == "is_a_directory", "改名源是文件夹也拒绝")
        try require(code { try GitChanges.diff(cwd: repo, path: "cfg/.env", oldPath: nil, secret: envOnly) } == "sensitive", ".env 本身拒绝")
        let app = try GitChanges.diff(cwd: repo, path: "cfg/app.txt", oldPath: nil, secret: envOnly)["diff"] as? String ?? ""
        try require(app.contains("+more") && !app.contains("SECRET"), "文件夹里的普通文件照常：\(app)")
        // A file where the index still has a folder: the diff names moved/.env, so nothing is returned.
        try FileManager.default.removeItem(atPath: repo + "/moved")
        try writeText(repo + "/moved", "now a file\n")
        let rawMoved = try boundedGit(["-C", repo, "--literal-pathspecs", "diff", "HEAD", "--", "moved"], env: env).out
        try require(rawMoved.contains("MOVED=committed"), "对照组：index 里的文件夹（夹具无效）：\(rawMoved)")
        do { _ = try GitChanges.diff(cwd: repo, path: "moved", oldPath: nil, secret: envOnly); throw Failure("diff 里出现了没核对的文件") }
        catch let e as Failure { throw e }
        catch { try require(hostErrorCode(error) == "git_failed" && hostErrorDetail(error) == "unexpected_path", "未核对的文件：\(error)") }
        // Names git writes in quotes still match their own header.
        try writeText(repo + "/q\"uo\\te.txt", "one\n")
        _ = try fixtureGit(repo, ["add", "-A", "--", "q\"uo\\te.txt"], home: f.home)
        let quoted = try GitChanges.diff(cwd: repo, path: "q\"uo\\te.txt", oldPath: nil, secret: envOnly)["diff"] as? String ?? ""
        try require(quoted.hasPrefix("diff --git \"a/q\\\"uo\\\\te.txt\" \"b/q\\\"uo\\\\te.txt\"\n") && quoted.contains("+one"), "带引号的文件名：\(quoted)")
        // A submodule's own entry is a folder on disk but one entry in the diff: shown.
        let lib = f.root + "/lib"
        try FileManager.default.createDirectory(atPath: lib, withIntermediateDirectories: true)
        _ = try fixtureGit(lib, ["init", "-q", "."], home: f.home)
        try writeText(lib + "/l.txt", "1\n")
        _ = try fixtureGit(lib, ["add", "-A"], home: f.home)
        _ = try fixtureGit(lib, ["commit", "-qm", "l1"], home: f.home)
        _ = try fixtureGit(repo, ["-c", "protocol.file.allow=always", "submodule", "add", "-q", lib, "vendor/lib"], home: f.home)
        _ = try fixtureGit(repo, ["commit", "-qm", "submodule"], home: f.home)
        try writeText(repo + "/vendor/lib/l.txt", "2\n")
        _ = try fixtureGit(repo + "/vendor/lib", ["commit", "-qam", "l2"], home: f.home)
        let sub = try GitChanges.diff(cwd: repo, path: "vendor/lib", oldPath: nil, secret: envOnly)["diff"] as? String ?? ""
        try require(sub.contains("diff --git a/vendor/lib b/vendor/lib") && sub.contains("Subproject commit"), "子模块：\(sub)")
        try require(code { try GitChanges.diff(cwd: repo, path: "vendor", oldPath: nil, secret: envOnly) } == "is_a_directory", "子模块的上级文件夹拒绝")
    }

    test("0.16.6 git_diff：CRLF 内容行后面接着别的文件的 diff 头，照样拒绝（按 LF 字节分行）") {
        let f = try Fixture()
        let repo = try fixtureRepo(f)
        // A file whose lines end in CRLF: its own diff comes back whole, the CRs kept.
        try writeText(repo + "/crlf.txt", "one\r\ntwo\r\n")
        _ = try fixtureGit(repo, ["add", "crlf.txt"], home: f.home)
        _ = try fixtureGit(repo, ["commit", "-qm", "crlf"], home: f.home)
        try writeText(repo + "/crlf.txt", "one\r\nTWO\r\n")
        let own = try GitChanges.diff(cwd: repo, path: "crlf.txt", oldPath: nil, secret: noSecrets)["diff"] as? String ?? ""
        try require(own.hasPrefix("diff --git a/crlf.txt b/crlf.txt\n") && own.contains("-two\r\n+TWO\r\n"), "CRLF 文件自己的 diff：\(own)")
        // A git whose diff ends a CRLF content line and goes on with another file's patch (as a
        // diff that took in more than the file asked for would): the whole answer is refused.
        let crlf = "diff --git a/crlf.txt b/crlf.txt\nindex 1111111..2222222 100644\n--- a/crlf.txt\n+++ b/crlf.txt\n"
            + "@@ -1,2 +1,2 @@\n one\r\n-two\r\n+TWO\r\n"
        let other = "diff --git a/cfg/.env b/cfg/.env\nindex 3333333..4444444 100644\n--- a/cfg/.env\n+++ b/cfg/.env\n"
            + "@@ -1 +1 @@\n-SECRET=old\n+SECRET=leaked\n"
        // Control: Swift's split at "\n" reads "\r\n" as one Character and never sees that header.
        try require(!(crlf + other).split(separator: "\n").contains { $0.hasPrefix("diff --git a/cfg/") }, "对照组：String.split 应漏掉这个头（夹具无效）")
        func fakeGit(_ name: String, _ output: String) throws -> String {
            let canned = f.root + "/" + name + ".out", script = f.root + "/" + name
            try output.write(toFile: canned, atomically: true, encoding: .utf8)
            let real = GitChanges.executable() ?? "/usr/bin/git"
            try "#!/bin/sh\nfor a in \"$@\"; do [ \"$a\" = --src-prefix=a/ ] && exec cat \(canned); done\nexec \(real) \"$@\"\n"
                .write(toFile: script, atomically: true, encoding: .utf8)
            _ = chmod(script, 0o755)
            return script
        }
        func code(_ git: String) -> String? {
            do { _ = try GitChanges.diff(cwd: repo, path: "crlf.txt", oldPath: nil, git: git, secret: noSecrets); return nil }
            catch { return (hostErrorCode(error) ?? "\(error)") + "/" + (hostErrorDetail(error) ?? "") }
        }
        try require(code(try fakeGit("git-crlf", crlf + other)) == "git_failed/unexpected_path", "CRLF 后的别的文件应拒绝：\(code(try fakeGit("git-crlf", crlf + other)) ?? "通过了")")
        // A lone CR (classic Mac line ends) is not a line end for git either: content, not a header.
        try require(code(try fakeGit("git-cr", crlf.replacingOccurrences(of: "\r\n", with: "\r") + "\n")) == nil, "只有 CR 的内容行照常")
        // A header that itself ends in CR is not the file's own header.
        try require(code(try fakeGit("git-crhead", crlf.replacingOccurrences(of: "b/crlf.txt\nindex", with: "b/crlf.txt\r\nindex"))) == "git_failed/unexpected_path",
                    "以 CR 结尾的头应拒绝")
        // The fake git itself is sound: the file's own CRLF patch alone is returned.
        try require(code(try fakeGit("git-own", crlf)) == nil, "只有自己的 CRLF diff 时照常返回")
    }

    test("0.16.6 git_changes：列表与 HEAD 比较一致（暂存后又改回的文件不列出），冲突只列一次") {
        let f = try Fixture()
        let repo = try fixtureRepo(f)
        try writeText(repo + "/keep.txt", "one\nstaged\nthree\n")
        _ = try fixtureGit(repo, ["add", "keep.txt"], home: f.home)
        try writeText(repo + "/keep.txt", "one\ntwo\nthree\n")            // back to HEAD in the work tree: status MM
        _ = try fixtureGit(repo, ["rm", "-q", "--cached", "gone.txt"], home: f.home)   // staged deletion, file still there: ? only
        try writeText(repo + "/sub/inner.txt", "inner\nplus\n")
        let r = try GitChanges.changes(cwd: repo, secret: noSecrets)
        let m = changedFiles(r)
        try require(m["keep.txt"] == nil, "改回 HEAD 的文件不应列出：\(m)")
        try require(m["sub/inner.txt"]?["status"] as? String == "M" && m["sub/inner.txt"]?["added"] as? Int == 1, "修改：\(m)")
        let gone = (r["files"] as? [[String: Any]] ?? []).filter { $0["path"] as? String == "gone.txt" }
        try require(gone.count == 1 && gone[0]["status"] as? String == "D", "从 index 删除、文件还在：只列一次删除：\(gone)")
        // A conflict: one row, `U`, with its counts against HEAD.
        let c = try fixtureRepo(f, "conflict")
        _ = try fixtureGit(c, ["checkout", "-qb", "other"], home: f.home)
        try writeText(c + "/keep.txt", "other\n")
        _ = try fixtureGit(c, ["commit", "-qam", "other"], home: f.home)
        _ = try fixtureGit(c, ["checkout", "-q", "main"], home: f.home)
        try writeText(c + "/keep.txt", "mine\n")
        _ = try fixtureGit(c, ["commit", "-qam", "mine"], home: f.home)
        var env = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("GIT_") }; env["HOME"] = f.home; env["GIT_CONFIG_NOSYSTEM"] = "1"
        _ = try boundedGit(["-C", c, "-c", "user.name=t", "-c", "user.email=t@example.com", "merge", "-q", "other"], env: env)
        let rc = try GitChanges.changes(cwd: c, secret: noSecrets)
        let rows = (rc["files"] as? [[String: Any]] ?? []).filter { $0["path"] as? String == "keep.txt" }
        try require(rows.count == 1 && rows[0]["status"] as? String == "U" && (rows[0]["added"] as? Int ?? 0) > 0, "冲突：\(rc)")
    }

    test("0.16.6 改动：部分克隆缺对象时不联网下载；git 太旧时拒绝部分克隆") {
        let f = try Fixture()
        let server = try fixtureRepo(f, "server")
        _ = try fixtureGit(server, ["config", "uploadpack.allowFilter", "true"], home: f.home)
        _ = try fixtureGit(server, ["config", "uploadpack.allowAnySHA1InWant", "true"], home: f.home)
        _ = try fixtureGit(f.root, ["clone", "-q", "--filter=blob:none", "file://" + server, "clone"], home: f.home)
        let clone = realPathOf(f.root + "/clone")
        try writeText(server + "/keep.txt", "server side\n")
        _ = try fixtureGit(server, ["commit", "-qam", "second"], home: f.home)
        _ = try fixtureGit(clone, ["fetch", "-q", "origin"], home: f.home)
        // HEAD moves to a commit whose blob was never downloaded; the work tree keeps the old file.
        var env = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("GIT_") }
        env["HOME"] = f.home; env["GIT_CONFIG_NOSYSTEM"] = "1"
        var noFetch = env; noFetch["GIT_NO_LAZY_FETCH"] = "1"
        _ = try boundedGit(["-C", clone, "reset", "-q", "--soft", "origin/main"], env: noFetch)
        let missing = try boundedGit(["-C", clone, "cat-file", "-e", "HEAD:keep.txt"], env: noFetch)
        try require(missing.code != 0, "夹具：HEAD 的 keep.txt 应缺对象")
        // Any fetch from the promisor remote runs this upload-pack and leaves a mark.
        let marker = f.root + "/FETCHED"
        let upload = f.root + "/upload-pack.sh"
        try "#!/bin/sh\necho fetched >> \(marker)\nexec git-upload-pack \"$@\"\n".write(toFile: upload, atomically: true, encoding: .utf8)
        _ = chmod(upload, 0o755)
        _ = try fixtureGit(clone, ["config", "remote.origin.uploadpack", upload], home: f.home)
        _ = try? GitChanges.changes(cwd: clone, secret: noSecrets)
        do { _ = try GitChanges.diff(cwd: clone, path: "keep.txt", oldPath: nil, secret: noSecrets); throw Failure("缺对象的 diff 没有报错") }
        catch let e as Failure { throw e } catch {}
        try require(!FileManager.default.fileExists(atPath: marker), "查看改动从 promisor 远端下载了对象")
        try require(try boundedGit(["-C", clone, "cat-file", "-e", "HEAD:keep.txt"], env: noFetch).code != 0, "对象被下载进了仓库")

        // A git older than 2.44 cannot turn lazy fetching off: partial clones are refused, others work.
        let old = f.root + "/old-git"
        try "#!/bin/sh\nif [ \"$1\" = \"--version\" ]; then echo 'git version 2.39.5 (Apple Git-154)'; exit 0; fi\nexec /usr/bin/git \"$@\"\n"
            .write(toFile: old, atomically: true, encoding: .utf8)
        _ = chmod(old, 0o755)
        func code(_ body: () throws -> Any) -> String? {
            do { _ = try body(); return nil } catch { return hostErrorCode(error) ?? "\(error)" }
        }
        try require(code { try GitChanges.changes(cwd: clone, git: old, secret: noSecrets) } == "git_partial_clone", "旧 git 列表应拒绝部分克隆")
        try require(code { try GitChanges.diff(cwd: clone, path: "keep.txt", oldPath: nil, git: old, secret: noSecrets) } == "git_partial_clone", "旧 git diff 应拒绝部分克隆")
        let plain = try fixtureRepo(f, "plain")
        try writeText(plain + "/keep.txt", "one\n")
        let fine = try GitChanges.changes(cwd: plain, git: old, secret: noSecrets)
        try require(changedFiles(fine)["keep.txt"]?["status"] as? String == "M", "旧 git 读普通仓库照常：\(fine)")
        try require((try GitChanges.diff(cwd: plain, path: "keep.txt", oldPath: nil, git: old, secret: noSecrets)["diff"] as? String ?? "").contains("-two"), "旧 git diff 普通仓库")
        try require(!FileManager.default.fileExists(atPath: marker), "旧 git 路径下载了对象")
        // Control: the same diff without the hardening does fetch (the fixture is real).
        _ = try boundedGit(["-C", clone, "diff", "HEAD", "--", "keep.txt"], env: env)
        try require(FileManager.default.fileExists(atPath: marker), "对照组没有下载（夹具无效）")
    }

    test("0.16.6 git_changes / git_diff RPC：功能标记、会话目录、敏感文件、越界路径", requiresTmux: true) {
        let f = try Fixture()
        let hello = try f.result(f.rpc("hello"))
        try require((hello["features"] as? [String])?.contains("git_diff") == true, "hello 缺 git_diff")
        let repo = try fixtureRepo(f)
        try writeText(repo + "/keep.txt", "one\n")
        try writeText(repo + "/.env", "TOKEN=new\n")
        try writeText(f.home + "/outside.txt", "outside\n")
        try FileManager.default.createSymbolicLink(atPath: repo + "/out", withDestinationPath: f.home)
        let session = try f.create("shell", cwd: repo)
        let id = session["id"] as! String
        let changes = try f.result(f.rpc("git_changes", ["id": id]))
        let m = changedFiles(changes)
        try require(changes["host_id"] as? String == hello["host_id"] as? String && changes["cwd"] as? String == repo, "RPC 回复：\(changes)")
        try require(m["keep.txt"]?["status"] as? String == "M" && m[".env"]?["sensitive"] as? Bool == true, "敏感标记：\(m)")
        try require(m["keep.txt"]?["sensitive"] == nil && m["out"]?["status"] as? String == "?", "普通文件：\(m)")
        let diff = try f.result(f.rpc("git_diff", ["id": id, "path": "keep.txt"]))
        try require((diff["diff"] as? String ?? "").contains("-two") && diff["host_id"] != nil, "RPC diff：\(diff)")
        try require(f.error(try f.rpc("git_diff", ["id": id, "path": ".env"])) == "sensitive", ".env 的 diff 应拒绝")
        try require(f.error(try f.rpc("git_diff", ["id": id, "path": "keep.txt", "old_path": ".env"])) == "sensitive", "改名源是 .env 也拒绝")
        for bad: Any in ["../x", "/etc/passwd", "", 3, "a/./b"] {
            try require(f.error(try f.rpc("git_diff", ["id": id, "path": bad])) == "invalid_path", "应拒绝 \(bad)")
        }
        try require(f.error(try f.rpc("git_diff", ["id": id, "path": "keep.txt", "old_path": 1])) == "invalid_path", "old_path 类型")
        try require(f.error(try f.rpc("git_diff", ["id": id, "path": "out/outside.txt"])) == "outside_root", "链接越界应拒绝")
        try writeText(repo + "/conf/.env", "IN_FOLDER=1\n")
        _ = try fixtureGit(repo, ["add", "-f", "conf/.env"], home: f.home)
        let folder = try f.rpc("git_diff", ["id": id, "path": "conf"])
        try require(f.error(folder) == "is_a_directory" && !"\(folder)".contains("IN_FOLDER"), "文件夹的 diff 应拒绝：\(folder)")
        try require(f.error(try f.rpc("git_changes", ["id": "nope"])) == "invalid_id", "id 校验")
        try require(f.error(try f.rpc("git_changes", [:])) == "invalid_id", "缺 id")
        // Not a repository: an empty answer, not an error.
        let plain = f.root + "/plain"
        try FileManager.default.createDirectory(atPath: plain, withIntermediateDirectories: true)
        let other = try f.create("shell", cwd: plain)
        let none = try f.result(f.rpc("git_changes", ["id": other["id"] as! String]))
        try require(none["repo"] as? Bool == false && none["reason"] as? String == "not_repo", "不是仓库：\(none)")
        // English wording for the new errors.
        let en = try rpcLang(f, "git_diff", ["id": id, "path": "../x"], lang: "en")
        try require(errorMessage(en) == "The path must be relative and inside the session’s folder.", "英文错误：\(errorMessage(en))")
        _ = try f.tm(["kill-server"])
    }

    test("0.16.7 git_changes：列表按编码后的字节截断（改名的两个路径、JSON 转义），回复低于手机的 4 MiB 上限") {
        let f = try Fixture()
        let repo = try fixtureRepo(f)
        // A git that reports 2000 renames with long names full of characters JSON escapes (`"`,
        // `\`, `/`, U+0001); everything else (rev-parse, status, config) is the real git's.
        let name = String(repeating: "d\"\\/", count: 200) + "\u{01}"
        var names = "", numstat = ""
        let count = GitChanges.fileLimit
        for i in 0..<count {
            let old = String(format: "%04d-", i) + name + "old", new = String(format: "%04d-", i) + name + "new"
            names += "R100\0" + old + "\0" + new + "\0"
            numstat += "1\t1\t\0" + old + "\0" + new + "\0"
        }
        try names.write(toFile: f.root + "/names.out", atomically: true, encoding: .utf8)
        try numstat.write(toFile: f.root + "/numstat.out", atomically: true, encoding: .utf8)
        let git = f.root + "/git-renames", real = GitChanges.executable() ?? "/usr/bin/git"
        try """
            #!/bin/sh
            for a in "$@"; do
              [ "$a" = --name-status ] && exec cat \(f.root)/names.out
              [ "$a" = --numstat ] && exec cat \(f.root)/numstat.out
            done
            exec \(real) "$@"

            """.write(toFile: git, atomically: true, encoding: .utf8)
        _ = chmod(git, 0o755)
        let result = try GitChanges.changes(cwd: repo, git: git, secret: noSecrets)
        let files = result["files"] as? [[String: Any]] ?? []
        let reply = GitChanges.encodedBytes(["v": 1, "ok": true, "result": result.merging(["host_id": "h", "cwd": repo]) { a, _ in a }])
        // Control: all 2000 rows would not fit (the fixture is large enough to matter).
        let whole = files.isEmpty ? 0 : GitChanges.encodedBytes(files[0]) * count
        try require(whole > 4 << 20, "对照组：2000 行应超过 4 MiB（\(whole)）")
        try require(reply < 4 << 20 && reply > 2 << 20, "回复字节数：\(reply)")
        try require(result["truncated"] as? Bool == true && result["total"] as? Int == count && files.count < count && files.count > 100,
                    "truncated/total：\(result["truncated"] ?? "-") \(result["total"] ?? "-") \(files.count)")
        try require(result["added"] as? Int == count && result["removed"] as? Int == count, "合计仍算全部文件")
        try require(files.first?["path"] as? String == "0000-" + name + "new" && files.first?["old_path"] as? String == "0000-" + name + "old"
                    && files.first?["status"] as? String == "R", "第一行：\(files.first ?? [:])")
        // The usual list is untouched: a few files, nothing truncated.
        try writeText(repo + "/keep.txt", "changed\n")
        let small = try GitChanges.changes(cwd: repo, secret: noSecrets)
        try require(small["truncated"] as? Bool == false && small["total"] as? Int == 1, "普通列表：\(small)")
    }

    test("0.16.7 git_changes / git_diff 的 root：会话目录改指别处（如主目录）时拒绝，git 一次都不运行；不带 root 照旧", requiresTmux: true) {
        let f = try Fixture()
        let hello = try f.result(f.rpc("hello"))
        try require((hello["features"] as? [String])?.contains("git_root_check") == true, "hello 缺 git_root_check")
        let repo = try fixtureRepo(f)
        try writeText(repo + "/keep.txt", "one\n")
        // Every git the helper starts leaves a mark.
        let marks = f.root + "/git-runs", git = f.root + "/git-marking", real = GitChanges.executable() ?? "/usr/bin/git"
        try "#!/bin/sh\necho run >> \(marks)\nexec \(real) \"$@\"\n".write(toFile: git, atomically: true, encoding: .utf8)
        _ = chmod(git, 0o755)
        f.env["VIBETERM_GIT_BIN"] = git
        func runs() -> Int { ((try? String(contentsOfFile: marks, encoding: .utf8)) ?? "").split(separator: "\n").count }
        let session = try f.create("shell", cwd: repo)
        let id = session["id"] as! String
        let roots = try f.result(f.rpc("fs_roots", ["session": id]))
        let checked = (roots["session_root"] as? [String: Any])?["path"] as? String ?? ""
        try require(checked == repo, "fs_roots 的会话目录：\(roots)")
        // The folder the phone checked: as before.
        let listed = try f.result(f.rpc("git_changes", ["id": id, "root": checked]))
        try require(changedFiles(listed)["keep.txt"]?["status"] as? String == "M" && runs() > 0, "root 相同照常：\(listed)")
        let diff = try f.result(f.rpc("git_diff", ["id": id, "path": "keep.txt", "root": checked]))
        try require((diff["diff"] as? String ?? "").contains("-two"), "root 相同的 diff：\(diff)")
        // Another folder, a non-canonical spelling of it, another type: refused, no git started.
        var before = runs()
        for bad: Any in [f.home, repo + "/", repo + "/.", 7, ""] {
            try require(f.error(try f.rpc("git_changes", ["id": id, "root": bad])) == "root_changed", "应拒绝 root \(bad)")
            try require(f.error(try f.rpc("git_diff", ["id": id, "path": "keep.txt", "root": bad])) == "root_changed", "diff 应拒绝 root \(bad)")
        }
        try require(runs() == before, "拒绝时不应运行 git")
        // The session's folder is replaced by a link to the Mac's home after the phone checked it.
        try FileManager.default.moveItem(atPath: repo, toPath: repo + "-moved")
        try FileManager.default.createSymbolicLink(atPath: repo, withDestinationPath: f.home)
        before = runs()
        try require(f.error(try f.rpc("git_changes", ["id": id, "root": checked])) == "root_changed", "改指主目录后应拒绝")
        try require(f.error(try f.rpc("git_diff", ["id": id, "path": "keep.txt", "root": checked])) == "root_changed", "改指主目录后 diff 应拒绝")
        try require(runs() == before, "改指主目录后不应运行 git")
        // The phone asks again and sees the home folder (then asks the user before reading it).
        let again = try f.result(f.rpc("fs_roots", ["session": id]))
        try require((again["session_root"] as? [String: Any])?["path"] as? String == again["home"] as? String, "重新取得的会话目录是主目录：\(again)")
        // An older App (no root): unchanged, the folder is read as it resolves now.
        let old = try f.result(f.rpc("git_changes", ["id": id]))
        try require(old["cwd"] as? String == again["home"] as? String && runs() > before, "不带 root 照旧：\(old)")
        // Wording.
        let en = try rpcLang(f, "git_changes", ["id": id, "root": checked], lang: "en")
        try require(errorMessage(en) == "The session’s folder has changed; read the changes again.", "英文：\(errorMessage(en))")
        let es = try rpcLang(f, "git_changes", ["id": id, "root": checked], lang: "es")
        try require(errorMessage(es) == "La carpeta de la sesión ha cambiado; vuelve a leer los cambios.", "西文：\(errorMessage(es))")
        _ = try f.tm(["kill-server"])
    }
}
