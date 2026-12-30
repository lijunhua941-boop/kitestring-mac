import CoreImage
import CryptoKit
import Darwin
import Foundation

/// QR pairing. `vibeterm pair` authorizes a throw-away ed25519 key that sshd only lets run
/// `pair-redeem` and refuses after ten minutes, and shows everything the phone needs — Tailscale IP,
/// port, user, the Mac's host key (so the phone pins it without a fingerprint check) and that key's
/// private half — as a `vibeterm://pair` QR code. The phone logs in with it once and hands over its
/// own public key; redeeming deletes the pairing key.
struct PairingState: Codable {
    var keyBase64: String
    var expires: Double
    var redeemed: Bool
    /// The phone's name on the tailnet, when the redeem could tell (helper 0.11.0+).
    var device: String? = nil
}

func base64URL(_ data: Data) -> String {
    data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
        .replacingOccurrences(of: "=", with: "")
}

func sshEd25519Blob(_ raw: Data) -> Data { Data([0,0,0,11]) + Data("ssh-ed25519".utf8) + Data([0,0,0,32]) + raw }

/// Terminal rendering: two QR rows per text line with half blocks, black on a forced white
/// background so it scans in dark themes too.
func renderQR(_ text: String) -> String? {
    guard let filter = CIFilter(name: "CIQRCodeGenerator") else { return nil }
    filter.setValue(Data(text.utf8), forKey: "inputMessage")
    filter.setValue("M", forKey: "inputCorrectionLevel")
    guard let image = filter.outputImage else { return nil }
    let size = Int(image.extent.width)
    guard size > 0, let cg = CIContext().createCGImage(image, from: image.extent) else { return nil }
    var pixels = [UInt8](repeating: 255, count: size * size)
    guard let ctx = CGContext(data: &pixels, width: size, height: size, bitsPerComponent: 8, bytesPerRow: size,
                              space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return nil }
    ctx.draw(cg, in: CGRect(x: 0, y: 0, width: size, height: size))
    let quiet = 2, total = size + quiet * 2
    func dark(_ x: Int, _ y: Int) -> Bool {
        let (px, py) = (x - quiet, y - quiet)
        guard px >= 0, py >= 0, px < size, py < size else { return false }
        return pixels[py * size + px] < 128
    }
    var out = ""
    var y = 0
    while y < total {
        out += "\u{1b}[30;47m"
        for x in 0..<total {
            switch (dark(x, y), dark(x, y + 1)) {
            case (true, true): out += "█"
            case (true, false): out += "▀"
            case (false, true): out += "▄"
            case (false, false): out += " "
            }
        }
        out += "\u{1b}[0m\n"
        y += 2
    }
    return out
}

/// A large PNG of the same code: the terminal rendering is ~32 lines tall, more than a default
/// Terminal window shows without scrolling.
func writeQRPNG(_ text: String, to path: String) -> Bool {
    guard let filter = CIFilter(name: "CIQRCodeGenerator") else { return false }
    filter.setValue(Data(text.utf8), forKey: "inputMessage")
    filter.setValue("M", forKey: "inputCorrectionLevel")
    guard let image = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: 12, y: 12)) else { return false }
    let padded = image.transformed(by: CGAffineTransform(translationX: 48, y: 48))
        .composited(over: CIImage(color: .white).cropped(to: image.extent.insetBy(dx: -48, dy: -48).offsetBy(dx: 48, dy: 48)))
    let ctx = CIContext()
    guard let space = CGColorSpace(name: CGColorSpace.sRGB) else { return false }
    return (try? ctx.writePNGRepresentation(of: padded, to: URL(fileURLWithPath: path), format: .RGBA8, colorSpace: space)) != nil
}

extension HostService {
    var pairingStatePath: String { paths.state + "/pairing.json" }

    func loadPairing() -> PairingState? {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: pairingStatePath)) else { return nil }
        return try? JSONDecoder().decode(PairingState.self, from: data)
    }
    func savePairing(_ state: PairingState) throws {
        try makeDir(paths.state)
        try atomicWrite(try JSONEncoder().encode(state), to: pairingStatePath)
    }

    func tailscaleIPv4() -> String? {
        if let forced = ProcessInfo.processInfo.environment["VIBETERM_PAIR_IP"] { return forced }
        guard let ts = tailscaleExecutable(), let r = try? command(ts, ["ip", "-4"], timeout: 5), r.code == 0 else { return nil }
        return r.out.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.first { $0.hasPrefix("100.") }
    }
    /// Remote Login as the system has it (D1 应修 6), not merely "something answers on
    /// 127.0.0.1:22": sshd is loaded in launchd (`launchctl print system/com.openssh.sshd`, works
    /// unprivileged), and when "Allow access for: Only these users" is chosen the user is in
    /// com.apple.access_ssh (`dseditgroup -o checkmember`; no such group = all users). A port 22
    /// that answers without sshd loaded is another program. sshd bound only to the tailnet does not
    /// answer on 127.0.0.1 and still counts as on.
    func remoteLoginStatus() -> RemoteLoginStatus {
        if ProcessInfo.processInfo.environment["VIBETERM_PAIR_SKIP_SSH_CHECK"] == "1" { return .on }
        var env = ProcessInfo.processInfo.environment
        env["LC_ALL"] = "C"
        let loaded = try? command("/bin/launchctl", ["print", "system/com.openssh.sshd"], environment: env, timeout: 5)
        let member = loaded?.code == 0 ? try? command("/usr/sbin/dseditgroup",
            ["-o", "checkmember", "-m", NSUserName(), "com.apple.access_ssh"], environment: env, timeout: 5) : nil
        let port = loaded?.code == 113 ? try? command("/usr/bin/nc", ["-G", "2", "-z", "127.0.0.1", "22"], timeout: 5) : nil
        return Self.remoteLoginStatus(loaded: loaded, member: member, port: port)
    }

    static func remoteLoginStatus(loaded: CommandResult?, member: CommandResult?, port: CommandResult?) -> RemoteLoginStatus {
        guard let loaded else { return .unconfirmed }
        if loaded.code == 113 {
            guard let port, [0, 1].contains(port.code) else { return .unconfirmed }
            return port.code == 0 ? .portInUse : .off
        }
        guard loaded.code == 0, let member else { return .unconfirmed }
        let message = (member.out + member.err).trimmingCharacters(in: .whitespacesAndNewlines)
        if member.code == 0 && message.hasPrefix("yes ") { return .on }
        if member.code == 64 && message == "Group not found." { return .on } // "All users" has no allow-list.
        if member.code != 0 && message.contains("NOT a member") { return .notAllowed }
        return .unconfirmed
    }
    func hostKeyLine() throws -> String {
        let path = ProcessInfo.processInfo.environment["VIBETERM_PAIR_HOSTKEY"] ?? "/etc/ssh/ssh_host_ed25519_key.pub"
        let words = ((try? String(contentsOfFile: path, encoding: .utf8)) ?? "").split(whereSeparator: \.isWhitespace)
        guard words.count >= 2, words[0] == "ssh-ed25519" else { throw HostError("internal", "读不到本机 SSH 主机密钥（\(path)）") }
        return "ssh-ed25519 " + words[1]
    }

    /// `copy` (`vibeterm pair --copy`, S-2): also put the link on the clipboard. It holds the
    /// pairing key's private half, so it is off by default and, when used, cleared again when
    /// the pairing ends (redeemed, expired or cancelled) unless something else was copied since.
    func pair(copy: Bool = false) throws -> Int32 {
        let l = HostLanguage.current
        let installation = Installer(home: paths.home).installationStamp
        stdout(CLIText.Pair.checking(l))
        guard let ip = tailscaleIPv4() else {
            throw HostError("tailscale", "没有读到本机 Tailscale IP：请打开 Mac 上的 Tailscale 并登录，然后重新运行 vibeterm pair")
        }
        stdout(CLIText.Pair.tailscale(ip, l))
        if case let status = remoteLoginStatus(), status != .on {
            stdout(CLIText.Pair.openedSharing(CLIText.Pair.remoteLoginReason(status, l), l))
            let open = Process()
            open.executableURL = URL(fileURLWithPath: "/usr/bin/open")
            open.arguments = ["x-apple.systempreferences:com.apple.Sharing-Settings.extension"]
            try? open.run()
            let deadline = DispatchTime.now() + 180
            var current = status
            while current != .on {
                guard DispatchTime.now() < deadline else { throw current.pairingError }
                sleep(2)
                current = remoteLoginStatus()
            }
        }
        stdout(CLIText.Pair.remoteLoginOn(l))
        let session = try PairingSession(host: self, address: ip, installation: installation, startServer: true)
        stdout(CLIText.Pair.serviceRunning(l))
        let url = session.offer.link, expiry = session.offer.expiry, pubBase64 = session.ownKey
        if ProcessInfo.processInfo.environment["VIBETERM_PAIR_NOWAIT"] == "1" { emitJSON(["link": url]); return 0 }

        // Only on request: Universal Clipboard lets the phone paste it instead of scanning.
        let clipboard = copy ? PairingClipboard.copy(url) : nil
        defer { clipboard?.clear() }

        // Holds the pairing private key: removed on every exit path. Its name is Preview's window
        // title, so it is in the person's language; one left by a killed run in another is removed.
        let names = ["配对二维码.png", "Pairing QR Code.png", "Código QR de vinculación.png"]
        for name in names { try? FileManager.default.removeItem(atPath: paths.state + "/" + name) }
        let png = paths.state + "/" + l.pick(names[0], names[1], names[2])
        // VIBETERM_PAIR_NO_PREVIEW: tests run the whole wait without opening Preview on the screen.
        if writeQRPNG(url, to: png), ProcessInfo.processInfo.environment["VIBETERM_PAIR_NO_PREVIEW"] != "1" {
            let preview = Process()
            preview.executableURL = URL(fileURLWithPath: "/usr/bin/open")
            preview.arguments = ["-a", "Preview", png]
            try? preview.run()
        }
        defer { try? FileManager.default.removeItem(atPath: png) }
        stdout("")
        stdout(CLIText.Pair.previewOpened(l))
        stdout(renderQR(url) ?? CLIText.Pair.noQR(l))
        stdout(CLIText.Pair.scan(l))
        stdout(clipboard != nil ? CLIText.Pair.copied(l) : CLIText.Pair.copyHint(l))

        // Ctrl-C, closing the Terminal window (SIGHUP) and SIGTERM all void the code and remove the
        // QR image; `exit` skips `defer`, so the handler cleans up itself.
        var sources: [DispatchSourceSignal] = []
        let canceled = CLIText.Pair.canceled(l)
        for sig in [SIGINT, SIGHUP, SIGTERM] {
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .global())
            source.setEventHandler { [self] in
                cleanupPairing(ownKey: pubBase64); try? FileManager.default.removeItem(atPath: png); clipboard?.clear()
                if sig == SIGINT { stderr(canceled) }
                exit(128 + sig)
            }
            source.resume()
            sources.append(source)
        }
        defer { sources.forEach { $0.cancel() } }
        while true {
            switch session.poll() {
            case .waiting: usleep(500_000)
            case .redeemed(let device):
                stdout(CLIText.Pair.paired(device, l))
                return 0
            case .expired, .cancelled:
                stderr(CLIText.Pair.expired(l))
                return 1
            }
        }
    }

    /// Voids this run's pairing key and state, unless a newer pairing already replaced them.
    func cleanupPairing(ownKey: String) {
        _ = try? withKeysLock {
            guard loadPairing()?.keyBase64 == ownKey else { return }
            try? deauthorizeUnlocked(label: "pairing")
            try? FileManager.default.removeItem(atPath: pairingStatePath)
        }
    }

    /// Forced command of the pairing key. stdin: the phone's own `ssh-ed25519` public key line.
    func pairRedeem() -> Int32 {
        do {
            let input = FileHandle.standardInput.readData(ofLength: 4096)
            let line = String(decoding: input, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            // Before the lock (tailscale may take a moment): what the tailnet calls the phone.
            let device = tailnetDeviceName()
            // Check, authorize and void under one lock: two concurrent redeems (a double scan) or the
            // Mac-side cleanup can otherwise interleave, authorize twice or drop the new key.
            try withKeysLock {
                guard var state = loadPairing(), !state.redeemed else { throw HostError("pairing_invalid", "配对码已用过或已作废，请在 Mac 上重新运行 vibeterm pair") }
                guard Date().timeIntervalSince1970 < state.expires else { throw HostError("pairing_expired", "配对码已过期，请在 Mac 上重新运行 vibeterm pair") }
                try authorizeUnlocked(line, label: "iphone", tailnetOnly: true)
                state.redeemed = true
                state.device = device
                try savePairing(state)
                if let key = line.split(whereSeparator: \.isWhitespace).dropFirst().first { DeviceNames(paths: paths).record(key: String(key), name: device) }
                try deauthorizeUnlocked(label: "pairing")
            }
            emitJSON(["v": 1, "ok": true, "result": ["user": NSUserName(), "hostname": ProcessInfo.processInfo.hostName]])
            return 0
        } catch {
            let e = error as? HostError ?? HostError("internal", "\(error)")
            // stdin is only the key line, so no language from the phone: the message stays as it
            // was (Chinese); the App words pairing_invalid / pairing_expired / lock_timeout itself
            // and hides any other Chinese message on an English or Spanish screen.
            emitJSON(["v": 1, "ok": false, "error": ["code": e.code, "message": e.message, "layer": "host"]])
            return 1
        }
    }
}

/// The pairing link on the general pasteboard, and the pasteboard's change count right after it
/// was written: clearing only happens while that count is unchanged, so whatever the user copied
/// in the meantime stays (S-2).
struct PairingClipboard {
    let changeCount: Int
    static var tool: String { ProcessInfo.processInfo.environment["VIBETERM_PAIR_PASTEBOARD_TOOL"] ?? "" }
    static func copy(_ text: String) -> PairingClipboard? {
        guard pasteboard(["write"], input: text) != nil, let count = currentCount() else { return nil }
        return PairingClipboard(changeCount: count)
    }
    static func currentCount() -> Int? {
        pasteboard(["count"]).flatMap { Int($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
    }
    func clear() {
        guard Self.currentCount() == changeCount else { return }
        _ = Self.pasteboard(["clear"])
    }
    /// pbcopy writes; the change count and clearing go through a one-line JXA call, which keeps
    /// AppKit out of the helper's own launch. Tests substitute a fake tool
    /// (VIBETERM_PAIR_PASTEBOARD_TOOL, called with write | count | clear) and never touch the real one.
    static func pasteboard(_ action: [String], input: String? = nil) -> String? {
        let executable: String, args: [String]
        if !tool.isEmpty { executable = tool; args = action }
        else if action.first == "write" { executable = "/usr/bin/pbcopy"; args = [] }
        else {
            let clear = action.first == "clear" ? "$.NSPasteboard.generalPasteboard.clearContents; " : ""
            executable = "/usr/bin/osascript"
            args = ["-l", "JavaScript", "-e", "ObjC.import('AppKit'); \(clear)String($.NSPasteboard.generalPasteboard.changeCount)"]
        }
        let p = Process(), stdin = Pipe(), stdout = Pipe()
        p.executableURL = URL(fileURLWithPath: executable); p.arguments = args
        p.standardInput = stdin; p.standardOutput = stdout; p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return nil }
        if let input { stdin.fileHandleForWriting.write(Data(input.utf8)) }
        try? stdin.fileHandleForWriting.close()
        let out = stdout.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return p.terminationStatus == 0 ? String(decoding: out, as: UTF8.self) : nil
    }
}
