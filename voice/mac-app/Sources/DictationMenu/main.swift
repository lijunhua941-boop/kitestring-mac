import AppKit

let args = CommandLine.arguments

func argument(after flag: String) -> String? {
    guard let i = args.firstIndex(of: flag), i + 1 < args.count else { return nil }
    return args[i + 1]
}

if args.contains("--check") {
    CLI.check()
}
if args.contains("--selftest") {
    guard let path = argument(after: "--selftest") else {
        FileHandle.standardError.write(Data("usage: DictationMenu --selftest <audio file> [--lang zh|auto|en|es] [--no-polish]\n".utf8))
        exit(2)
    }
    CLI.selftest(path: path, lang: argument(after: "--lang") ?? "zh", polish: !args.contains("--no-polish"))
}
if args.contains("--context-probe") {
    // `--context-probe [seconds]`: after a delay, print what would be captured
    // from the frontmost app (for testing context capture without dictating).
    Thread.sleep(forTimeInterval: Double(argument(after: "--context-probe") ?? "3") ?? 3)
    let t0 = Date()
    let c = ContextCapture.capture(app: NSWorkspace.shared.frontmostApplication)
    CLI.printJSON(["ms": Int(Date().timeIntervalSince(t0) * 1000), "context": c.json])
    exit(0)
}
if args.contains("--hud-demo") {
    // `--hud-demo` plays the states on screen; `--hud-demo <dir>` writes each state as a PNG instead.
    let dir = argument(after: "--hud-demo").flatMap { $0.hasPrefix("--") ? nil : $0 }
    CLI.hudDemo(snapshotDir: dir)
}
if args.contains("--write-launch-agent") {
    do {
        try LaunchAgent.write(executable: argument(after: "--write-launch-agent") ?? LaunchAgent.installedExecutable)
        print(LaunchAgent.plistURL.path)
        exit(0)
    } catch {
        FileHandle.standardError.write(Data("error: \(error)\n".utf8))
        exit(1)
    }
}

// Menu bar app. Only one instance at a time: the younger one yields (two starting together, e.g.
// launchd and a login item, must not both quit; equal launch times go by pid).
let mine = NSRunningApplication.current
let older = NSRunningApplication.runningApplications(withBundleIdentifier: "org.kitestring.dictationmenu")
    .filter { $0.processIdentifier != getpid() }
    .filter { other in
        if let theirs = other.launchDate, let ours = mine.launchDate, theirs != ours { return theirs < ours }
        return other.processIdentifier < getpid()
    }
if !older.isEmpty {
    log("another DictationMenu is already running (pid \(older.map(\.processIdentifier))); exiting")
    exit(0)
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let controller = AppController()
    app.delegate = controller
    app.setActivationPolicy(.accessory)
    withExtendedLifetime(controller) { app.run() }
}
