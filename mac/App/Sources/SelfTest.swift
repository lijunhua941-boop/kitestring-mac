import Foundation
import VibeHostCore

/// `Kitestring.app/Contents/MacOS/Kitestring --kite-selftest <out.json>`: the clean-account proxy
/// of docs/MAC_APP.md, run by scripts/test_mac_app.sh with a temporary HOME and a PATH without
/// Homebrew. In this process, as the App does it: install from this bundle → start the session
/// service → one shell session (through the installed `vibeterm`) → keychain probe inside the
/// service → pairing payload → close → uninstall. Writes what happened to <out.json>; exit 0 when
/// every step passed. Never meant for a real HOME (it uninstalls at the end), so it refuses one
/// without VIBETERM_SELFTEST=1.
enum SelfTest {
    static func run(output: String) -> Int32 {
        var steps: [[String: Any]] = []
        var ok = true
        func step(_ name: String, _ passed: Bool, _ detail: Any = "") {
            steps.append(["step": name, "ok": passed, "detail": detail]); if !passed { ok = false }
        }
        let env = ProcessInfo.processInfo.environment
        let realHome = getpwuid(getuid())?.pointee.pw_dir.map { String(cString: $0) } ?? ""
        guard env["VIBETERM_SELFTEST"] == "1", let home = env["HOME"], home != realHome, home.hasPrefix("/") else {
            FileHandle.standardError.write(Data("selftest needs VIBETERM_SELFTEST=1 and a temporary HOME\n".utf8))
            return 2
        }
        let installer = Installer()
        step("status_before", installer.status().state == .none, installer.status().state.rawValue)
        do {
            let report = try installer.install(from: InstallSource.bundle(Bundle.main.bundlePath))
            step("install_from_bundle", report.installedVersion == KiteHelper.version, report.installedVersion ?? "nil")
        } catch { step("install_from_bundle", false, hostErrorMessage(error)) }
        let status = installer.status()
        step("status_after", status.adoptable && status.hasBundledTmux, ["state": status.state.rawValue, "version": status.version ?? "nil"])
        // As the App does after installing: this build's iPhone scheme for the pairing link.
        let plistScheme = (Bundle.main.object(forInfoDictionaryKey: "KiteURLScheme") as? String ?? "").trimmingCharacters(in: .whitespaces)
        let scheme = PairScheme.valid(plistScheme) ? plistScheme : PairScheme.fallback
        do { try KiteHelper.setPairScheme(scheme) } catch { step("pair_scheme", false, hostErrorMessage(error)) }
        do { try KiteHelper.startServer() } catch { step("start_server", false, hostErrorMessage(error)) }
        let server = KiteHelper.server()
        step("start_server", server.running && server.startedByApp, ["tmux": server.tmuxVersion ?? "nil", "started_by_app": server.startedByApp])
        let vibeterm = home + "/.local/bin/vibeterm"
        let created = try? command(vibeterm, ["shell", "--detach", "--cwd", home, "--title", "selftest"], timeout: 30)
        let sessions = (try? KiteHelper.sessions()) ?? []
        step("create_session", created?.code == 0 && sessions.contains { $0.title == "selftest" && $0.state == "running" },
             created.map { $0.out.trimmingCharacters(in: .whitespacesAndNewlines) + $0.err } ?? "spawn failed")
        let probe = KiteHelper.keychainProbe()
        step("keychain_probe", probe.keychainOK != nil, ["login_keychain_readable": probe.keychainOK.map { $0 as Any } ?? NSNull(),
                                                          "claude_logged_in": probe.claudeLoggedIn.map { $0 as Any } ?? NSNull()])
        do {
            let pairing = try PairingSession(startServer: false)
            // The link holds the single-use key: only its shape goes into the report.
            step("pairing_payload", pairing.offer.link.hasPrefix(scheme + "://pair?") && pairing.offer.expiry > Date(),
                 ["address": pairing.offer.address, "seconds": Int(pairing.offer.expiry.timeIntervalSinceNow), "scheme": scheme])
            pairing.cancel()
        } catch { step("pairing_payload", false, hostErrorMessage(error)) }
        for s in sessions where s.title == "selftest" {
            let request = "{\"v\":1,\"op\":\"close\",\"params\":{\"id\":\"\(s.id)\",\"confirm_number\":\(s.number)}}"
            let closed = runWithInput(vibeterm, ["rpc"], input: request)
            step("close_session", closed.contains("\"ok\":true"), closed.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        do {
            let report = try installer.uninstall()
            step("uninstall", report.keysRemoved && installer.status().state == .none && !FileManager.default.fileExists(atPath: installer.helperPath))
        } catch { step("uninstall", false, hostErrorMessage(error)) }
        let result: [String: Any] = ["ok": ok, "app": Bundle.main.bundlePath, "helper": KiteHelper.version, "steps": steps]
        if let data = try? JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys]) {
            FileManager.default.createFile(atPath: output, contents: data)
        }
        return ok ? 0 : 1
    }

    /// Install and start the service in the given temporary HOME, then exit: the service must
    /// outlive the App (the caller checks it and stops it).
    static func startOnly(output: String) -> Int32 {
        let env = ProcessInfo.processInfo.environment
        let realHome = getpwuid(getuid())?.pointee.pw_dir.map { String(cString: $0) } ?? ""
        guard env["VIBETERM_SELFTEST"] == "1", let home = env["HOME"], home != realHome, home.hasPrefix("/") else { return 2 }
        var result: [String: Any] = ["ok": false]
        do {
            _ = try Installer().install(from: InstallSource.bundle(Bundle.main.bundlePath))
            try KiteHelper.startServer()
            let server = KiteHelper.server()
            result = ["ok": server.running && server.startedByApp, "app_pid": Int(getpid())]
        } catch { result["error"] = hostErrorMessage(error) }
        if let data = try? JSONSerialization.data(withJSONObject: result, options: [.sortedKeys]) {
            FileManager.default.createFile(atPath: output, contents: data)
        }
        return result["ok"] as? Bool == true ? 0 : 1
    }

    /// The App's launch step (HelperLaunch: take over, update an older helper, scheme, service)
    /// in the given temporary HOME, then exit; `KITE_SELFTEST_AT_LOGIN=1` runs it as a login
    /// launch. The caller compares the files and the service before and after.
    static func adoptOnly(output: String) -> Int32 {
        let env = ProcessInfo.processInfo.environment
        let realHome = getpwuid(getuid())?.pointee.pw_dir.map { String(cString: $0) } ?? ""
        guard env["VIBETERM_SELFTEST"] == "1", let home = env["HOME"], home != realHome, home.hasPrefix("/") else { return 2 }
        let plistScheme = (Bundle.main.object(forInfoDictionaryKey: "KiteURLScheme") as? String ?? "").trimmingCharacters(in: .whitespaces)
        let options = HelperLaunch.Options(bundlePath: Bundle.main.bundlePath,
                                           urlScheme: PairScheme.valid(plistScheme) ? plistScheme : PairScheme.fallback,
                                           atLogin: env["KITE_SELFTEST_AT_LOGIN"] == "1")
        let report = HelperLaunch(options: options).run()
        let result: [String: Any] = [
            "state_before": report.statusBefore.state.rawValue, "version_before": report.statusBefore.version.map { $0 as Any } ?? NSNull(),
            "updated": report.update != nil, "previous_version": (report.update?.previousVersion).map { $0 as Any } ?? NSNull(),
            "steps": report.update.map { $0.steps.map { "\($0)" } } ?? [],
            "notices": report.update.map { $0.notices.map { "\($0)" } } ?? [],
            "update_error": report.updateError.map { hostErrorMessage($0) as Any } ?? NSNull(),
            "started": report.started, "deferred": report.deferred,
            "start_error": report.startError.map { hostErrorMessage($0) as Any } ?? NSNull(),
            "version_after": Installer().status().version.map { $0 as Any } ?? NSNull(),
        ]
        if let data = try? JSONSerialization.data(withJSONObject: result, options: [.sortedKeys, .prettyPrinted]) {
            FileManager.default.createFile(atPath: output, contents: data)
        }
        return report.updateError == nil && report.startError == nil ? 0 : 1
    }

    static func runWithInput(_ executable: String, _ args: [String], input: String) -> String {
        let p = Process(), stdin = Pipe(), stdout = Pipe()
        p.executableURL = URL(fileURLWithPath: executable); p.arguments = args
        p.standardInput = stdin; p.standardOutput = stdout; p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return "" }
        stdin.fileHandleForWriting.write(Data(input.utf8)); try? stdin.fileHandleForWriting.close()
        let out = stdout.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return String(decoding: out, as: UTF8.self)
    }
}
