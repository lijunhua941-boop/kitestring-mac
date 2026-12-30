import Foundation
import Darwin

extension HostService {
    func probeAgentAuth(_ agent: String) -> Bool? {
        guard ["claude", "codex"].contains(agent), serverRunning() else { return nil }
        let environment = ProcessInfo.processInfo.environment
        let shell = environment["VIBETERM_AUTH_PROBE_SHELL"] ??
            (getpwuid(getuid())?.pointee.pw_shell.flatMap { String(cString: $0) } ?? "/bin/zsh")
        guard shell.range(of: #"^/[A-Za-z0-9/_.-]+$"#, options: .regularExpression) != nil,
              access(shell, X_OK) == 0 else { return nil }
        var template = Array("/tmp/vt-auth.XXXXXX".utf8CString)
        guard let directoryPointer = mkdtemp(&template) else { return nil }
        let directory = String(cString: directoryPointer)
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let filename = "result.txt"
        let path = directory + "/" + filename
        let fd = open(path, O_CREAT | O_EXCL | O_WRONLY, 0o600)
        guard fd >= 0 else { return nil }
        _ = close(fd)
        // The same PATH, startup files and interactive mode as a new session. A tool
        // available only through .zshrc is not a signed-out tool. Never write raw
        // auth output (which may include account data) to disk or a pane.
        let cliCommand = agent == "claude" ? "exec claude auth status --json" : "exec codex login status"
        // Only the actual tool inherits the status pipe (fd 3). Discard startup
        // banners, prompts and stderr from the interactive login shell.
        let redirect = agent == "claude" ? ">&3 2>/dev/null" : ">&3 2>&1"
        let line: String
        if environment["VIBETERM_AUTH_PROBE_SHELL"] == nil {
            let launch = businessShellLaunch(cliCommand + " " + redirect, shell: shell)
            line = ([launch.executable] + launch.arguments).map(shellQuoted).joined(separator: " ") + " 3>&1 >/dev/null 2>&1"
        } else {
            line = shell + " -l -c " + shellQuoted(cliCommand) + (agent == "claude" ? " 2>/dev/null" : " 2>&1")
        }
        // A wrapper can spawn a child which keeps the pipe open after the tmux
        // client times out. Bound only this probe's new process group.
        let supervisor = """
        use POSIX (); my $p = fork(); exit 125 unless defined $p;
        if (!$p) { POSIX::setpgid(0,0) == 0 or exit 125; exec @ARGV; exit 127 }
        $SIG{ALRM} = sub { kill 9, -$p; kill 9, $p; waitpid($p,0); exit 124 };
        alarm 7; waitpid($p,0); my $r=$?; alarm 0; exit(($r & 127) ? 125 : $r >> 8)
        """.replacingOccurrences(of: "\n", with: " ")
        let bounded = access("/usr/bin/perl", X_OK) == 0 ? "/usr/bin/perl -e " + shellQuoted(supervisor) + " -- " + line : line
        let filter = agent == "claude"
            ? "/usr/bin/head -c 65537 | /usr/bin/plutil -extract loggedIn raw -expect bool -o - - 2>/dev/null | /usr/bin/grep -xE 'true|false'"
            : #"/usr/bin/head -c 65537 | /usr/bin/awk '{s=tolower($0); if (s ~ /^not logged in[.]?[[:space:]]*$/) n=1; if (s ~ /^logged in([[:space:]]|$)/) y=1} END {if(y && !n) print "true"; if(n && !y) print "false"}'"#
        let script = "umask 077; ( \(bounded) </dev/null; printf '%s' \"$?\" > exit.txt ) | \(filter) > \(filename); :"
        guard let result = try? tmux.run(["run-shell", "-c", directory, script], timeout: 9), result.code == 0,
              let data = BriefStore.readFile(path, limit: 8),
              let code = BriefStore.readFile(directory + "/exit.txt", limit: 3) else { return nil }
        let value = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        switch (value, String(decoding: code, as: UTF8.self)) {
        case ("true", "0"): return true
        case ("false", "0"), ("false", "1"): return false
        default: return nil
        }
    }
}
