import Foundation
import Darwin

enum TCCProbeResult: String {
    case accessible = "true"
    case inaccessible = "false"
    case timeout
}

extension HostService {
    private func tccProbeDirectories() -> [String] {
        let defaults = ["Documents", "Desktop", "Downloads"].map { paths.home + "/" + $0 }
        #if DEBUG
        if let raw = ProcessInfo.processInfo.environment["VIBETERM_TCC_PROBE_DIRS"],
           let data = raw.data(using: .utf8),
           let dirs = try? JSONSerialization.jsonObject(with: data) as? [String],
           dirs.count == 3, dirs.allSatisfy({ $0.hasPrefix("/") && !$0.contains("\n") }) {
            return dirs
        }
        #endif
        return defaults
    }

    private func probeTCCDirectory(_ target: String) -> TCCProbeResult {
        var template = Array("/tmp/vt-tcc.XXXXXX".utf8CString)
        guard let pointer = mkdtemp(&template) else { return .timeout }
        let directory = String(cString: pointer)
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let targetFile = directory + "/target"
        guard let data = (target + "\n").data(using: .utf8),
              (try? data.write(to: URL(fileURLWithPath: targetFile), options: .atomic)) != nil else { return .timeout }
        _ = chmod(targetFile, 0o600)

        // The target is read from a private file, never interpolated into tmux's shell command.
        // A FIFO is accepted only through the debug override to exercise the timeout path.
        let script = """
        umask 077
        printf '%s' "$$" > shell.pid
        IFS= read -r target < target
        if [ -p "$target" ]; then /bin/cat "$target" >/dev/null 2>&1 &
        else /bin/ls -A "$target" >/dev/null 2>&1 & fi
        child=$!
        printf '%s' "$child" > child.pid
        wait "$child"
        if [ "$?" -eq 0 ]; then printf true > result; else printf false > result; fi
        """
        func terminateProbe() {
            for name in ["child.pid", "shell.pid"] {
                if let raw = try? String(contentsOfFile: directory + "/" + name, encoding: .utf8),
                   let pid = Int32(raw), pid > 0 { _ = kill(pid, SIGKILL) }
            }
        }
        let deadline = Date().addingTimeInterval(3)
        guard let launch = try? tmux.run(["run-shell", "-b", "-c", directory, script], timeout: 3),
              launch.code == 0 else { terminateProbe(); return .timeout }
        let resultFile = directory + "/result"
        repeat {
            if let value = try? String(contentsOfFile: resultFile, encoding: .utf8) {
                if value == "true" { return .accessible }
                if value == "false" { return .inaccessible }
            }
            usleep(25_000)
        } while Date() < deadline
        terminateProbe()
        return .timeout
    }

    func tccProbe() -> [String: TCCProbeResult] {
        let names = ["Documents", "Desktop", "Downloads"]
        let dirs = tccProbeDirectories()
        var results: [String: TCCProbeResult] = [:]
        for (name, directory) in zip(names, dirs) { results[name] = probeTCCDirectory(directory) }
        return results
    }
}
