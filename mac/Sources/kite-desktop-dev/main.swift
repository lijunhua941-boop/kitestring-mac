// Desktop dev host (docs/DESKTOP.md §7). DEV ONLY: never shipped, never in a release script. The
// test harness for DesktopService while the real Kitestring for Mac cannot run beside the
// installed one. Built into its own bundle (mac/spikes/desktop/build_dev_app.sh, bundle id
// dev.kitestring.desktop-spike, signed with a stable identity) so macOS attributes Screen
// Recording / Accessibility to it, not to the terminal that started it. It runs the same
// DesktopHosting + DesktopSession as the App and opens two throwaway test windows:
//   "Desktop Spike · static": a page of text, one clock line that changes once a second;
//   "Desktop Spike · busy":   an animation that changes every frame (60 Hz).
// Each window has a counter button and a text field, the targets of the input checks.
//
// It touches ONLY these windows: input (postToPid; the Mac's cursor and front app are never
// touched), watching, thumbnails and "bring forward" (deminiaturize, kept behind) are refused or
// skipped for every other window; the window list itself is the real one, in memory. Without
// --sck it never calls ScreenCaptureKit (no permission prompt) and a watch renders its own window
// instead (source "dev_render"). Nothing is saved to disk.
//
// --selftest (needs both grants) also starts a second copy of itself as a throwaway target
// process (`--target`): the product's input, un-minimize, raise and resize paths act on another
// process's window, as on a real Mac (Accessibility calls into one's own process stall). The target
// shows its state in its title ("clicks=N text=M"), quits with its parent, and is quit at the end.
// The self-test activates the target (the activate-and-post path) and gives the front app and the
// cursor back afterwards; it also shows one harmless alert of its own and launches Calculator
// (only when not already running) and quits it.
//
//   kite-desktop-dev [--state DIR | --real-state] [--sck] [--request-permissions] [--selftest] [--ignore-lock] [--harness DIR]
//   kite-desktop-dev --target --parent PID
//   kite-desktop-dev --click-bench N     (build 108: the press path on two throwaway windows, ClickBench.swift)
//     serves DIR/desktop/desktop.sock (DesktopHosting: marker DIR/desktop/enabled). Without
//     --state it uses a state directory of its own (/tmp/kdesk-dev.XXXXXX, removed on exit), never
//     the helper's: only --real-state serves the real one (where `vibe-host desktop` looks), and it
//     refuses to start while a service already answers there. On exit, SIGINT and SIGTERM
//     included, it removes the socket and only a marker it created itself (build 95 feedback: a
//     marker left behind made the phone say "not running" while the App's setting was off).
//
// --harness DIR (build 98, scripts/test_desktop_e2e.sh): the end-to-end harness's Mac. The phone
// (the real iOS app in a simulator, `-UITestDesktopSocket`) is offered ONLY this host's own
// windows, through the real window inventory: a static text page, an animated one, a solid green
// one, a minimized solid orange one, and an untitled 500 × 500 window that is never shown (the
// ChatGPT helper-window case: it must not be offered, and a watch of it is refused). Their ids go
// to DIR/windows.json. Input to them never reaches macOS: clicks, keys and text are handed to the
// window's view in this process and written to DIR/events.log (no cursor, no front app, no HID);
// the Mac's real lock state is ignored and a fake one is read from DIR/locked (exists = locked).
// The views fill their whole window (transparent title bar), so a picture is the whole window as a
// capture would be, at the display's own scale.
// Build 99 (measurements, docs/DESKTOP.md §7): a sixth window, "flip", solid blue that turns
// yellow on a click and back on the next; events.log lines carry the host clock (`us=`, the same
// clock as the simulator's), and `flip_frame` says when the first picture with the new colour was
// made, so the harness measures tap → picture on the phone.
import AppKit
import CoreImage
import IOKit.pwr_mgt
import CoreVideo
import DesktopHostCore
import Foundation

setbuf(stdout, nil)
let args = CommandLine.arguments
func value(_ flag: String) -> String? { args.firstIndex(of: flag).flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil } }
/// The state directory this run serves, and the directory to remove on exit (its own only).
let (stateDir, ownStateRoot): (String, String?) = {
    if let explicit = value("--state") { return (explicit, nil) }
    if args.contains("--real-state") { return (DesktopHosting.defaultStateDirectory(), nil) }
    // The serving run makes its own; the throwaway target and the lock probe never serve.
    if args.contains("--target") || args.contains("--lock-probe") || args.contains("--click-bench") || args.contains("--list-windows") || args.contains("--overlay-child")
        || args.contains("--probe-focus") || args.contains("--enhanced-cost") || args.contains("--enhanced-restore") { return ("/nonexistent", nil) }
    var template = Array("/tmp/kdesk-dev.XXXXXX".utf8CString)
    guard let made = mkdtemp(&template) else { print("cannot make a state directory"); exit(2) }
    let root = String(cString: made)
    return (root + "/state", root)
}()
let useSCK = args.contains("--sck")
/// Dev only: report the Mac as unlocked whatever it is, so capture-only checks and the bench run
/// while the screen is locked (input and AX checks still need an unlocked session).
let ignoreLock = args.contains("--ignore-lock")
/// The end-to-end harness's directory (see the header); nil: not a harness run.
let harnessDir = value("--harness")
let harness = harnessDir != nil
/// Build 103 (P0-2, journeys): a throwaway process the caller started for this run (a Chrome with a
/// temporary profile and a local page): its windows are offered and watched (ScreenCaptureKit),
/// input goes to it by pid, AX is asked about it, and it may be closed or quit. Nothing else outside
/// this process ever is.
let foreignPID: pid_t? = harness ? value("--foreign-pid").flatMap { pid_t($0) } : nil
/// One line to DIR/events.log (harness only), any thread.
let harnessLog: (String) -> Void = {
    guard let dir = harnessDir else { return { _ in } }
    let path = dir + "/events.log"
    FileManager.default.createFile(atPath: path, contents: nil)
    let handle = FileHandle(forWritingAtPath: path)
    let lock = NSLock()
    return { line in lock.withLock { handle?.seekToEndOfFile(); handle?.write(Data((line + "\n").utf8)) } }
}()

/// Build 102 (journeys J2): where the harness's pointer is (global, top-left origin), any thread.
let harnessCursor = HarnessCursor()
final class HarnessCursor: @unchecked Sendable {
    private let lock = NSLock()
    private var point: CGPoint?
    func withLock<T>(_ body: (inout CGPoint?) -> T) -> T { lock.withLock { body(&point) } }
}

/// Build 101 (P0-A): the harness overlay process's pid (0: none), any thread.
final class OverlayPID: @unchecked Sendable {
    private let lock = NSLock()
    private var pid: pid_t = 0
    func set(_ p: pid_t) { lock.withLock { pid = p } }
    var value: pid_t { lock.withLock { pid } }
}
let overlay = OverlayPID()

/// Build 101 (P0-A): with the overlay up, whether the watched window takes a click at `point` by
/// the product's rules (`DesktopHitTest.topmost`), judged on the real window list: the overlay
/// process's windows (as WindowServer lists them: layer, alpha, frame) and the watched window.
/// Logged to events.log (how many overlay windows were listed, and the answer).
func overlayCheck(_ window: DesktopWindows.Info, at point: CGPoint) -> Bool {
    let o = overlay.value
    guard o != 0 else { return true }
    let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
    let relevant = list.compactMap { w -> DesktopHitTest.Window? in
        guard let id = (w[kCGWindowNumber as String] as? NSNumber)?.uint32Value,
              let pid = (w[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value, pid == o || id == window.id,
              let dict = w[kCGWindowBounds as String] as? NSDictionary, let bounds = CGRect(dictionaryRepresentation: dict) else { return nil }
        // The overlay process stands in for Notification Center (its window has the same shape).
        return DesktopHitTest.Window(id: id, pid: pid, layer: (w[kCGWindowLayer as String] as? NSNumber)?.intValue ?? 0,
                                     alpha: (w[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1, frame: bounds,
                                     bundleID: pid == o ? "com.apple.notificationcenterui" : NSRunningApplication(processIdentifier: pid)?.bundleIdentifier,
                                     ownerName: w[kCGWindowOwnerName as String] as? String)
    }
    var ids = [CGDirectDisplayID](repeating: 0, count: 16), n: UInt32 = 0
    let displays = CGGetActiveDisplayList(16, &ids, &n) == .success ? ids.prefix(Int(n)).map(CGDisplayBounds) : []
    let listed = relevant.filter { $0.pid == o }
    guard relevant.contains(where: { $0.id == window.id }) else { harnessLog("overlay_check listed=\(listed.count) absent us=\(desktopHostMicros())"); return true }
    let top = DesktopHitTest.topmost(at: point, in: relevant, displays: displays)
    // WindowServer's own answer at the point (the real routing): never the click-through overlay.
    let ws = DesktopHitTest.windowServer(at: point)
    let wsOverlay = ws.map { id in listed.contains { $0.id == id } } ?? false
    let ok = top?.id == window.id && !wsOverlay
    // What build 100's rule answered on the same list (only the Dock, Stage Manager and
    // WindowServer skipped above level 0): the overlay covered every point.
    let before = relevant.first { $0.layer >= 0 && $0.layer <= 105 && $0.alpha > 0.01 && $0.frame.contains(point)
        && !($0.layer > 0 && ($0.bundleID == "com.apple.dock" || $0.bundleID == "com.apple.WindowManager" || $0.ownerName == "Window Server")) }
    harnessLog("overlay_check listed=\(listed.count) layers=\(Set(listed.map(\.layer)).sorted()) \(ok ? "ok" : "covered") ws=\(ws == nil ? "none" : wsOverlay ? "overlay" : "below") b100=\(before?.id == window.id ? "ok" : "covered") us=\(desktopHostMicros())")
    return ok
}

/// The harness's fake lock: DIR/locked exists = the Mac is locked (screen_locked).
final class HarnessLock: @unchecked Sendable {
    private let lock = NSLock()
    private var locked = false
    private var observer: ((DesktopMacState?) -> Void)?
    var state: DesktopMacState { lock.withLock { locked ? DesktopMacState(locked: true, reason: "screen_locked") : .unlocked } }
    func observe(_ f: @escaping (DesktopMacState?) -> Void) { lock.withLock { observer = f } }
    /// Polled on the main thread.
    func poll() {
        guard let dir = harnessDir else { return }
        let now = FileManager.default.fileExists(atPath: dir + "/locked")
        let (changed, f) = lock.withLock { () -> (Bool, ((DesktopMacState?) -> Void)?) in
            guard now != locked else { return (false, nil) }
            locked = now
            return (true, observer)
        }
        guard changed else { return }
        harnessLog("mac_state locked=\(now)")
        f?(now ? DesktopMacState(locked: true, reason: "screen_locked") : .unlocked)
    }
}
let harnessLock = HarnessLock()

/// A view whose picture changes; `generation` counts the changes (what SCK would report as damage).
class TestView: NSView {
    var generation = 0
    var clicks = 0
    /// Harness: clicks anywhere in the view (the counter button's own are `clicks`).
    var taps = 0
    let counter = NSButton(title: "Clicks: 0", target: nil, action: nil)
    let field = NSTextField(string: "")
    override var isFlipped: Bool { true }
    override init(frame: NSRect) {
        super.init(frame: frame)
        counter.frame = NSRect(x: 20, y: 20, width: 220, height: 40)
        counter.bezelStyle = .rounded
        counter.target = self; counter.action = #selector(tapped)
        field.frame = NSRect(x: 260, y: 26, width: frame.width - 280, height: 28)
        field.placeholderString = "type here"
        field.target = self; field.action = #selector(edited)
        addSubview(counter); addSubview(field)
        NotificationCenter.default.addObserver(self, selector: #selector(edited), name: NSControl.textDidChangeNotification, object: field)
    }
    required init?(coder: NSCoder) { fatalError() }
    @objc func tapped() { clicks += 1; counter.title = "Clicks: \(clicks)"; changed() }
    /// The self-test's real posting checks (build 99, P0-2): scrolls and drags that reached the view.
    var scrolls = 0, drags = 0
    override func scrollWheel(with event: NSEvent) { scrolls += 1; changed() }
    override func mouseDown(with event: NSEvent) { window?.makeFirstResponder(self) }
    override func mouseDragged(with event: NSEvent) { drags += 1; changed() }
    override var acceptsFirstResponder: Bool { true }
    @objc func edited() { changed() }
    func changed() { generation += 1; needsDisplay = true }
}

/// Text attributes made once at start (CoreText once threw building them mid-draw while a second
/// copy of the app was launching).
let staticAttrs: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedSystemFont(ofSize: 13, weight: .regular), .foregroundColor: NSColor.black]
let busyAttrs: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedSystemFont(ofSize: 22, weight: .bold), .foregroundColor: NSColor.white]

final class StaticView: TestView {
    var clock = ""
    override func draw(_ dirty: NSRect) {
        NSColor.white.setFill(); bounds.fill()
        let attrs = staticAttrs
        let line = "The quick brown fox jumps over the lazy dog. 0123456789 — 一段中文文字，用来看小字是否清楚。"
        for i in 0..<36 { (String(format: "%02d  ", i) + line as NSString).draw(at: NSPoint(x: 20, y: 80 + CGFloat(i) * 17), withAttributes: attrs) }
        ("clock " + clock as NSString).draw(at: NSPoint(x: 20, y: bounds.height - 30), withAttributes: attrs)
    }
}

/// The self-test target's second window (review 2 proofs): solid blue, a small counter redrawn
/// ten times a second (so a capture of it keeps sending), and a text field of its own.
final class BlueView: TestView {
    var tick = 0
    override func draw(_ dirty: NSRect) {
        NSColor(red: 0, green: 0, blue: 1, alpha: 1).setFill(); bounds.fill()
        ("\(tick)" as NSString).draw(at: NSPoint(x: 4, y: bounds.height - 16), withAttributes: staticAttrs)
    }
}

/// Harness: one solid colour (and nothing else), so a picture of it is known pixel by pixel.
final class SolidView: TestView {
    let color: NSColor
    init(frame: NSRect, color: NSColor) {
        self.color = color
        super.init(frame: frame)
        counter.isHidden = true; field.isHidden = true
    }
    required init?(coder: NSCoder) { fatalError() }
    override func draw(_ dirty: NSRect) { color.setFill(); bounds.fill() }
}

/// Harness (build 99, P0-5): light blue with one wide text field across the middle (100…800 ×
/// 320…360 in a 900 × 700 window); a click on it focuses it, a click elsewhere takes the focus away.
final class TextPadView: TestView {
    override init(frame: NSRect) {
        super.init(frame: frame)
        counter.isHidden = true
        field.frame = NSRect(x: 100, y: 320, width: 700, height: 40)
        field.font = NSFont.systemFont(ofSize: 20)
    }
    required init?(coder: NSCoder) { fatalError() }
    override func draw(_ dirty: NSRect) { NSColor(srgbRed: 0.75, green: 0.87, blue: 1, alpha: 1).setFill(); bounds.fill() }
}

/// Harness (build 99): blue, yellow after a click, blue after the next; `flips` counts the clicks.
final class FlipView: TestView {
    var flips = 0
    override init(frame: NSRect) {
        super.init(frame: frame)
        counter.isHidden = true; field.isHidden = true
    }
    required init?(coder: NSCoder) { fatalError() }
    override func draw(_ dirty: NSRect) {
        (flips % 2 == 0 ? NSColor(srgbRed: 0, green: 0, blue: 1, alpha: 1) : NSColor(srgbRed: 1, green: 1, blue: 0, alpha: 1)).setFill()
        bounds.fill()
    }
}

final class BusyView: TestView {
    var phase = 0.0
    override func draw(_ dirty: NSRect) {
        NSColor.black.setFill(); bounds.fill()
        for i in 0..<24 {
            let x = (sin(phase + Double(i) * 0.4) * 0.5 + 0.5) * Double(bounds.width - 60)
            NSColor(hue: CGFloat(i) / 24, saturation: 0.8, brightness: 0.9, alpha: 1).setFill()
            NSRect(x: x, y: 80 + Double(i) * 24, width: 60, height: 20).fill()
        }
        let attrs = busyAttrs
        (String(format: "t = %.3f", phase) as NSString).draw(at: NSPoint(x: 20, y: bounds.height - 40), withAttributes: attrs)
    }
}

/// Build 104 (the isolation journey, `--harness DIR --noise` only): the heavy moving window, a
/// stand-in for a video or a fast-scrolling page: 8 × 8 point blocks of fresh noise every frame
/// (60 Hz), so the encoder spends its whole bitrate. Not offered without `--noise` (the journeys'
/// window lists stay as they are).
final class NoiseView: TestView {
    private var seed: UInt64 = 0x9E3779B97F4A7C15
    override func draw(_ dirty: NSRect) {
        let w = max(1, Int(bounds.width / 8)), h = max(1, Int(bounds.height / 8))
        var bytes = [UInt8](repeating: 255, count: w * h * 4)
        for i in 0..<(w * h) {
            seed ^= seed << 13; seed ^= seed >> 7; seed ^= seed << 17
            bytes[i * 4] = UInt8(truncatingIfNeeded: seed); bytes[i * 4 + 1] = UInt8(truncatingIfNeeded: seed >> 8); bytes[i * 4 + 2] = UInt8(truncatingIfNeeded: seed >> 16)
        }
        guard let provider = CGDataProvider(data: Data(bytes) as CFData),
              let image = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4, space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue), provider: provider, decode: nil,
                                  shouldInterpolate: false, intent: .defaultIntent),
              let cg = NSGraphicsContext.current?.cgContext else { return }
        cg.interpolationQuality = .none
        cg.draw(image, in: bounds)
    }
}

/// Stops the harness made slow (build 102), for the summary.
final class StallCount: @unchecked Sendable {
    private let lock = NSLock(); private var n = 0
    func add() { lock.withLock { n += 1 } }
    var count: Int { lock.withLock { n } }
}
let stopStalls = StallCount()

/// Renders one of our own windows into pixel buffers when its content changed: the stand-in for
/// ScreenCaptureKit without the grant (own windows only). Timestamps are taken when the picture
/// is ready, so the latency measured from there is encode + relay + SSH + decode.
final class OwnWindowSource: DesktopFrameSource {
    var onFrame: ((CVPixelBuffer, UInt64, DesktopTarget) -> Void)?
    /// The window it renders (its pictures are labelled with it).
    let target: DesktopTarget
    var onStopped: ((Error) -> Void)?
    let pixelSize: (width: Int, height: Int)
    /// A Retina-sized picture whatever display the window is on; the harness: the display's own
    /// scale, as a capture would be (a 1× display gives the window's point size).
    let scale: Double
    private let view: TestView
    private let fps: Int
    private var timer: Timer?
    private var lastGeneration = -1
    private var pool: CVPixelBufferPool?
    /// `size`: the view's size in points (read from the registry: no main-thread wait, review 2 B12).
    init(view: TestView, size: CGSize, target: DesktopTarget, box: (Int, Int), fps: Int, scale: Double = 2) {
        self.view = view; self.fps = fps; self.target = target; self.scale = scale
        pixelSize = desktopFit(width: size.width * scale, height: size.height * scale, boxWidth: box.0, boxHeight: box.1)
        let attrs: [CFString: Any] = [kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA, kCVPixelBufferWidthKey: pixelSize.width,
                                      kCVPixelBufferHeightKey: pixelSize.height, kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary]
        CVPixelBufferPoolCreate(nil, nil, attrs as CFDictionary, &pool)
    }
    func start() async throws {
        // Build 102 (journeys J4): DIR/start-fail makes the next start fail (taken when used).
        if let dir = harnessDir, (try? FileManager.default.removeItem(atPath: dir + "/start-fail")) != nil {
            harnessLog("start_fail window=\(target) us=\(desktopHostMicros())")
            throw NSError(domain: "SCStreamErrorDomain", code: -3802)
        }
        await MainActor.run {
            self.timer = Timer.scheduledTimer(withTimeInterval: 1.0 / Double(self.fps), repeats: true) { [weak self] _ in self?.tick() }
            RunLoop.main.add(self.timer!, forMode: .common)
        }
    }
    func stop() async {
        // Build 102 (P0-2): the harness can make a stop slow (`DIR/stop-stall-ms`, read at each
        // stop), as a capture whose teardown hangs: the next window's picture must not wait for it.
        if let dir = harnessDir, let text = try? String(contentsOfFile: dir + "/stop-stall-ms", encoding: .utf8),
           let ms = Int(text.trimmingCharacters(in: .whitespacesAndNewlines)), ms > 0 {
            stopStalls.add()
            try? await Task.sleep(for: .milliseconds(ms))
        }
        await MainActor.run { self.timer?.invalidate(); self.timer = nil }
    }
    func render() -> CVPixelBuffer? {
        guard let pool else { return nil }
        var out: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &out) == kCVReturnSuccess, let pixels = out else { return nil }
        CVPixelBufferLockBaseAddress(pixels, [])
        if let ctx = CGContext(data: CVPixelBufferGetBaseAddress(pixels), width: pixelSize.width, height: pixelSize.height, bitsPerComponent: 8,
                               bytesPerRow: CVPixelBufferGetBytesPerRow(pixels), space: CGColorSpaceCreateDeviceRGB(),
                               bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) {
            ctx.scaleBy(x: CGFloat(pixelSize.width) / view.bounds.width, y: CGFloat(pixelSize.height) / view.bounds.height)
            view.displayIgnoringOpacity(view.bounds, in: NSGraphicsContext(cgContext: ctx, flipped: false))
        }
        CVPixelBufferUnlockBaseAddress(pixels, [])
        return pixels
    }
    private var lastFlip = 0
    private func tick() {
        guard view.generation != lastGeneration else { return }
        lastGeneration = view.generation
        guard let pixels = render() else { return }
        let micros = desktopHostMicros()
        // Harness: the first picture made with the flip window's new colour (build 99).
        if let flip = view as? FlipView, flip.flips != lastFlip {
            lastFlip = flip.flips
            harnessLog("flip_frame n=\(flip.flips) us=\(micros)")
        }
        onFrame?(pixels, micros, target)
    }
}

/// The real Mac, confined to the dev host's own windows (see the header).
final class DevEnvironment: SystemDesktopEnvironment {
    weak var host: DevHost?
    let me = getpid()
    /// The self-test's throwaway target process (also only ever a window of this dev host's).
    var targetPID: pid_t = foreignPID ?? -1
    /// Never the Mac's real sound (Codex r1).
    override func makeAudio() -> DesktopAudioSource? { nil }
    override var offersAudio: Bool { false }
    private func mine(_ pid: pid_t) -> Bool { pid == me || pid == targetPID }
    private var foreign: (_ pid: pid_t) -> Bool { { foreignPID != nil && $0 == foreignPID } }
    /// The real Mac unlocked (never the harness's simulated lock), and the foreign window really
    /// the one the event reaches: the window server's window at the point, or its app in front.
    private func foreignSafe(_ window: DesktopWindows.Info, at point: CGPoint?, mouse: Bool) -> Bool {
        // Build 111: said in DIR/events.log, so a journey run on a locked Mac reports the Chrome
        // input as not testable instead of failed.
        guard !super.macState().locked else { harnessLog("foreign_refused locked us=\(desktopHostMicros())"); return false }
        if mouse, let point { return DesktopHitTest.windowServer(at: point) == window.id }
        // Keys (Astra r3 #9): that very window is its app's focused one, and the app is in front.
        return NSWorkspace.shared.frontmostApplication?.processIdentifier == window.pid && DesktopWindows.isFocused(window) == true
            && NSWorkspace.shared.frontmostApplication?.processIdentifier == window.pid
    }
    init() { super.init(forcedDelivery: .pid) }

    // Build 103 (P0-1): the ChatGPT stand-in (`chat`): its focus answers mimic what AX reports for
    // ChatGPT for Mac (measured 12-08, structure only): before the page is exposed, nested web
    // groups whose value and selection are settable and no focused element; after (a watch of the
    // app), the composer as a web AXTextArea. In this process (AX into one's own process stalls).
    var chatID: CGWindowID = 0
    /// Build 107 (R1-B): the remote-desktop client stand-in (harness).
    var remoteID: CGWindowID = 0
    private let chatLock = NSLock()
    private var chatExposed = false
    private func chatProbe(_ role: String, focused: Bool, settable: Bool = false) -> DesktopFocusProbe {
        var p = DesktopFocusProbe(role: role, subrole: nil, valueSettable: settable, selectionSettable: settable, web: true, caret: focused, focused: focused)
        p.exposure = chatLock.withLock { chatExposed } ? .enhanced : .none
        return p
    }
    override func focusProbe(_ window: DesktopWindows.Info) -> (rect: CGRect?, probe: DesktopFocusProbe?) {
        if harness, window.pid == me {
            guard window.id == chatID else { return (registry.focusRect(window.id), nil) }
            guard chatLock.withLock({ chatExposed }) else { return (nil, nil) }
            if let r = registry.focusRect(window.id) { return (r, chatProbe("AXTextArea", focused: true)) }
            return (nil, chatProbe("AXWebArea", focused: true))
        }
        return mine(window.pid) ? super.focusProbe(window) : (nil, nil)
    }
    override func textProbe(at point: CGPoint, in window: DesktopWindows.Info) -> (rect: CGRect?, probe: DesktopFocusProbe?) {
        if harness, window.pid == me {
            guard window.id == chatID else {
                // WebChatView hides the native field. Probe its actual two inputs independently
                // of focus, so a click on the page background is distinguishable from missing AX.
                if window.frame.contains(point), registry.webBackground(at: point, in: window.id) {
                    return (nil, DesktopFocusProbe(role: "AXGroup", subrole: nil, editable: false, web: true))
                }
                // The native test window has one field. Report its actual background
                // as non-editable. Missing AX evidence means unknown since build 107,
                // which must keep the keyboard up. Do not guess for other windows.
                if window.id != remoteID, let field = registry.fieldRect(window.id),
                   window.frame.contains(point), !field.contains(point) {
                    return (nil, DesktopFocusProbe(role: "AXGroup", subrole: nil, editable: false))
                }
                return (nil, nil)
            }
            let field = registry.fieldRect(window.id)
            if chatLock.withLock({ chatExposed }), let field, field.insetBy(dx: -2, dy: -2).contains(point) { return (field, chatProbe("AXTextArea", focused: false)) }
            return (nil, chatProbe("AXGroup", focused: false, settable: true))
        }
        return mine(window.pid) ? super.textProbe(at: point, in: window) : (nil, nil)
    }
    override func focusWatchBegan(_ window: DesktopWindows.Info) {
        if window.pid == me { if harness, window.id == chatID { chatLock.withLock { chatExposed = true }; harnessLog("expose window=\(window.id)") }; return }
        if mine(window.pid) { super.focusWatchBegan(window) }
    }
    override func focusWatchEnded(pid: pid_t) {
        if pid == me { chatLock.withLock { chatExposed = false }; return }
        if mine(pid) { super.focusWatchEnded(pid: pid) }
    }
    // Build 103 (P0-4): only this host's own windows (AppKit's close, as the red button) and the
    // foreign throwaway's (the product's AX close); only the throwaway is ever quit.
    override func closeWindow(_ window: DesktopWindows.Info, allowed: () -> Bool) -> DesktopCloseResult {
        if harness, window.pid == me, let w = registry.window(window.id) {
            guard allowed() else { return .blocked }
            DispatchQueue.main.async { harnessLog("close window=\(window.id) us=\(desktopHostMicros())"); w.close() }
            // `close()`, not `performClose`: the harness windows have no close button (the picture is
            // the whole window), and `performClose` only beeps then. The window object stays alive
            // (off screen in the window list), like apps that keep their closed windows.
            return .closed
        }
        return foreign(window.pid) ? super.closeWindow(window, allowed: allowed) : .failed
    }
    override func quitApp(pid: pid_t, allowed: () -> Bool) -> DesktopQuitResult {
        guard foreign(pid) else { return .refused }
        harnessLog("quit pid=foreign us=\(desktopHostMicros())")
        return super.quitApp(pid: pid, allowed: allowed)
    }

    /// Review 2 B12: this host's own windows, readable from any thread. A session's queue never
    /// waits for the main thread (the main thread stops the service, which waits for that queue).
    let registry = OwnWindows()
    private func ownView(_ id: CGWindowID) -> (TestView, CGSize)? { registry.view(id) }
    private func ownWindow(_ id: CGWindowID) -> NSWindow? { registry.window(id) }

    override func allowsInput(_ window: DesktopWindows.Info?) -> Bool { window.map { mine($0.pid) } ?? false }

    // MARK: the end-to-end harness (--harness): own windows only, input handed to the views
    /// The phone is offered this host's own windows only, through the real inventory.
    override func windows() -> [DesktopWindows.Info] {
        guard harness else { return super.windows() }
        let own = super.windows().filter { mine($0.pid) }
        // JM can opt into remembering phone layout between windows. J5 normally
        // exercises the unbundled case: fit and restore just this one window.
        guard let bundle = ProcessInfo.processInfo.environment["KITE_DEVHOST_BUNDLE"], !bundle.isEmpty else { return own }
        return own.map { w in
            var b = DesktopWindows.Info(id: w.id, pid: w.pid, app: w.app, bundleID: w.bundleID ?? bundle, title: w.title, frame: w.frame, onScreen: w.onScreen)
            b.minimized = w.minimized
            return b
        }
    }
    /// Rendering its own views and handing input to them needs no grant.
    override func permissions() -> DesktopPermissions {
        harness ? DesktopPermissions(screenRecording: true, accessibility: true, postEvents: true) : super.permissions()
    }
    // Astra b108 r1 #3: the two build 108 checks follow the harness like the rest: its permission
    // answer, and its own windows (kept behind the user's) take a press; a foreign throwaway's
    // press is still checked against the window server in `postChecked` (`foreignSafe`).
    override func canPostInput() -> Bool { harness ? permissions().canPostInput : super.canPostInput() }
    override func pressStillReceives(_ window: DesktopWindows.Info, at point: CGPoint, authorized: CGWindowID?) -> Bool {
        harness ? mine(window.pid) : super.pressStillReceives(window, at: point, authorized: authorized)
    }
    override func prepareInput(_ window: DesktopWindows.Info?, keyboard: Bool, delivery: DesktopInput.Delivery) -> Bool {
        harness ? window.map { mine($0.pid) } ?? false : super.prepareInput(window, keyboard: keyboard, delivery: delivery)
    }
    override func prepareInput(_ window: DesktopWindows.Info?, event: DesktopInputEvent, at point: CGPoint, delivery: DesktopInput.Delivery) -> Bool {
        guard harness else { return super.prepareInput(window, event: event, at: point, delivery: delivery) }
        guard let window, mine(window.pid) else { return false }
        // Build 101 (P0-A): a press is taken by the watched window under the click-through overlay.
        switch event {
        case .click, .clickPair, .down: return overlayCheck(window, at: point)
        default: return true
        }
    }
    override func motionReady(_ window: DesktopWindows.Info?, at point: CGPoint, delivery: DesktopInput.Delivery) -> Bool {
        harness ? window.map { mine($0.pid) } ?? false : super.motionReady(window, at: point, delivery: delivery)
    }
    override func isRecipient(_ window: DesktopWindows.Info?, delivery: DesktopInput.Delivery) -> Bool {
        harness ? window.map { mine($0.pid) } ?? false : super.isRecipient(window, delivery: delivery)
    }
    // Astra r4 #9: `post` goes through here too (SystemDesktopEnvironment.post): a refused press
    // says so, and the session never records it as posted (its release is not sent either).
    override func postChecked(_ event: DesktopInputEvent, at point: CGPoint, window: DesktopWindows.Info?, delivery: DesktopInput.Delivery) -> Bool {
        guard harness else { return super.postChecked(event, at: point, window: window, delivery: delivery) }
        guard let window else { return false }
        if foreign(window.pid) {
            // Astra r2 #9: the foreign throwaway (Chrome) gets the product's real events only when
            // the real Mac is unlocked and the window server routes the point to that window
            // (mouse events) or its app is in front (keys); anything covering it never gets one.
            // A release always goes (a press accepted before is let go, never left held).
            guard event.isRelease || foreignSafe(window, at: point, mouse: event.isMouse) else {
                harnessLog("foreign refused window=\(window.id) us=\(desktopHostMicros())"); return false
            }
            switch event {
            case .click: harnessLog("click window=\(window.id) foreign us=\(desktopHostMicros())")
            case .clickPair: harnessLog("click window=\(window.id) foreign pair us=\(desktopHostMicros())")
            default: break
            }
            return super.postChecked(event, at: point, window: window, delivery: delivery)
        }
        guard window.pid == me else { return false }
        if window.id == remoteID, case .key = event { return DesktopInput.post(event, at: point, window: window, delivery: .pid) }
        DispatchQueue.main.async { self.registry.hand(event, at: point, to: window.id) }
        return true
    }
    // Build 107 (Astra r12): secure keyboard entry is system-wide (on while the real Mac is locked:
    // the lock screen's password field); the harness says when it changes, so a journey expects
    // dots (the product's answer then) instead of the text.
    private let secureLock = NSLock()
    private var lastSecure: Bool?
    override func secureInputOn() -> Bool {
        let on = super.secureInputOn()
        if harness, secureLock.withLock({ () -> Bool in defer { lastSecure = on }; return lastSecure != on }) {
            harnessLog("secure_input on=\(on ? 1 : 0) us=\(desktopHostMicros())")
        }
        return on
    }
    override func text(_ text: String, window: DesktopWindows.Info?, delivery: DesktopInput.Delivery) -> Bool {
        guard harness else { return super.text(text, window: window, delivery: delivery) }
        guard let window else { return false }
        if foreign(window.pid) {
            guard foreignSafe(window, at: nil, mouse: false) else { harnessLog("foreign refused window=\(window.id) us=\(desktopHostMicros())"); return false }
            harnessLog("text window=\(window.id) foreign count=\(text.count) us=\(desktopHostMicros())")
            return super.text(text, window: window, delivery: delivery)
        }
        guard window.pid == me else { return false }
        DispatchQueue.main.async { self.registry.type(text, into: window.id) }
        return true
    }
    override func inputRefusal(_ window: DesktopWindows.Info?, keyboard: Bool, at point: CGPoint?, delivery: DesktopInput.Delivery) -> String {
        harness ? (window.map { mine($0.pid) } == true ? "ok_now" : "not_own_window") : super.inputRefusal(window, keyboard: keyboard, at: point, delivery: delivery)
    }
    override func holdDisplayAwake(_ hold: Bool) { if !harness { super.holdDisplayAwake(hold) } }
    // Build 107 (R1-B): the stand-in is a remote client; what is typed into it goes as REAL key
    // events (the product's DesktopInput.keys), posted to this process only (by pid), where the
    // key recorder logs them; its ⌘V too. Never anywhere else.
    override func isRemoteClient(_ window: DesktopWindows.Info) -> Bool {
        harness ? window.pid == me && window.id == remoteID : super.isRemoteClient(window)
    }
    override func keys(_ strokes: [DesktopKeyStroke], window: DesktopWindows.Info?, delivery: DesktopInput.Delivery) -> Bool {
        guard harness else { return super.keys(strokes, window: window, delivery: delivery) }
        guard let window, window.pid == me, window.id == remoteID else { return false }
        return DesktopInput.keys(strokes, window: window, delivery: .pid)
    }
    override func cursorShape() -> DesktopCursorShape { harness ? .unknown : super.cursorShape() }
    /// No favourites to launch in the harness (nothing outside this process is ever started).
    override func installedApps() -> [DesktopApp] { harness ? [] : super.installedApps() }
    /// Review 2 B2: asked by the session on every watch (a switch on the live capture included):
    /// only this dev host's own windows and its self-test target's; never a display.
    override func allowsWatch(_ target: DesktopTarget, window: DesktopWindows.Info?) -> Bool {
        guard case .window = target, let window else { return false }
        return mine(window.pid) && super.allowsWatch(target, window: window)
    }
    override func bringForward(_ window: DesktopWindows.Info) {
        // Its own two windows: AppKit, kept behind the user's (Accessibility calls into one's own
        // process stall); the self-test's target process: the product's path.
        if window.pid == me, let w = ownWindow(window.id) { DispatchQueue.main.async { if w.isMiniaturized { w.deminiaturize(nil) }; w.orderBack(nil) } }
        else if window.pid == targetPID { super.bringForward(window) }
    }
    // P2, confined like the rest: only its own windows are resized, un-minimized or asked for
    // focus; only TextEdit and Calculator are ever launched; System Settings is never opened; the
    // clipboard is a private named pasteboard, never the user's; no other app's dialogs are reported.
    let board = SystemPasteboard(NSPasteboard(name: NSPasteboard.Name("dev.kitestring.desktop-spike.\(getpid())")))
    override func pasteboard() -> DesktopPasteboard? { board }
    override func setFrame(_ window: DesktopWindows.Info, to frame: CGRect) -> CGRect? {
        guard mine(window.pid) else { return nil }
        // Build 105 (JM with 手机版式): the harness's own windows through AppKit; Accessibility
        // calls into one's own process fail, so 手机版式 could not resize them (fit_failed).
        guard harness, window.pid == me, let w = ownWindow(window.id) else { return super.setFrame(window, to: frame) }
        final class Result: @unchecked Sendable { var frame: CGRect? }
        let result = Result(), done = DispatchSemaphore(value: 0)
        DispatchQueue.main.async {
            // Global top-left points (CG) to AppKit's bottom-left, against the primary screen.
            let top = NSScreen.screens.first?.frame.maxY ?? 0
            w.setFrame(NSRect(x: frame.minX, y: top - frame.maxY, width: frame.width, height: frame.height), display: true)
            w.contentView?.layoutSubtreeIfNeeded()
            self.registry.refreshFocus()
            let f = w.frame
            harnessLog("frame window=\(w.windowNumber) width=\(Int(f.width.rounded())) height=\(Int(f.height.rounded())) us=\(desktopHostMicros())")
            result.frame = CGRect(x: f.minX, y: top - f.maxY, width: f.width, height: f.height)
            done.signal()
        }
        return done.wait(timeout: .now() + 2) == .success ? result.frame : nil
    }
    override func unminimize(_ window: DesktopWindows.Info) {
        // Its own windows through AppKit (Accessibility calls into one's own process stall or trap
        // in the input-source code); the target process's through the product's AX path.
        if window.pid == me, let w = ownWindow(window.id) { DispatchQueue.main.async { if w.isMiniaturized { w.deminiaturize(nil); w.orderBack(nil) } } }
        else if window.pid == targetPID { super.unminimize(window) }
    }
    override func needsFront(_ window: DesktopWindows.Info) -> Bool { false }
    override func macState() -> DesktopMacState { harness ? harnessLock.state : ignoreLock ? .unlocked : super.macState() }
    override func observeMacState(_ changed: @escaping (DesktopMacState?) -> Void) -> AnyObject? {
        if harness { harnessLock.observe(changed); return nil }
        return ignoreLock ? nil : super.observeMacState(changed)
    }
    /// Build 102 (journeys J2): the harness's own pointer, moved by the phone's moves and clicks
    /// (never the Mac's real one, which the owner's mouse moves): nil until the first.
    override func cursorLocation() -> CGPoint? { harness ? harnessCursor.withLock { $0 } : super.cursorLocation() }
    override func focusedTextRect(_ window: DesktopWindows.Info) -> CGRect? {
        // Harness (build 99, P0-5): its own windows' focus from AppKit (AX into its own process stalls).
        if harness, window.pid == me { return registry.focusRect(window.id) }
        return mine(window.pid) ? super.focusedTextRect(window) : nil
    }
    override func textRect(at point: CGPoint, in window: DesktopWindows.Info) -> CGRect? {
        harness && window.pid == me ? nil : mine(window.pid) ? super.textRect(at: point, in: window) : nil
    }
    override func dialogs(watching: DesktopWindows.Info?) -> [DesktopDialog] { [] }
    /// Never unlocks the Mac (docs/DESKTOP.md §5「远程解锁」): `unlock` is not advertised here.
    override func lockScreen() -> DesktopLockScreen? { nil }
    override func open(settings pane: DesktopSettingsPane) -> Bool { false }
    override func launch(bundleID: String, activate: Bool, completion: @escaping (Result<pid_t, DesktopLaunchError>) -> Void) {
        // The harness never starts anything outside this process (review r1: not even on a direct `launch`).
        guard !harness, ["com.apple.TextEdit", "com.apple.calculator"].contains(bundleID) else { completion(.failure(.notFound)); return }
        super.launch(bundleID: bundleID, activate: false, completion: completion)
    }
    override func makeSource(target: DesktopTarget, boxWidth: Int, boxHeight: Int, fps: Int) -> DesktopFrameSource? {
        if case .window(let id) = target, let pid = foreignPID, window(id)?.pid == pid {
            return SCKFrameSource(target: target, boxWidth: boxWidth, boxHeight: boxHeight, fps: fps)
        }
        guard case .window(let id) = target, let (view, size) = ownView(id) else { return nil }
        if useSCK, CGPreflightScreenCaptureAccess() { return SCKFrameSource(target: target, boxWidth: boxWidth, boxHeight: boxHeight, fps: fps) }
        return OwnWindowSource(view: view, size: size, target: target, box: (boxWidth, boxHeight), fps: fps, scale: harness ? registry.scale(id) : 2)
    }
    override func thumbnail(window id: CGWindowID, width: Int, mayCapture: @escaping @Sendable () -> Bool) async -> DesktopThumbnail? {
        if let pid = foreignPID, window(id)?.pid == pid { return await super.thumbnail(window: id, width: width, mayCapture: mayCapture) }
        guard let (view, size) = ownView(id) else { return nil }
        if useSCK, CGPreflightScreenCaptureAccess() { return await super.thumbnail(window: id, width: width, mayCapture: mayCapture) }
        let source = OwnWindowSource(view: view, size: size, target: .window(id), box: (width, 4096), fps: 1)
        // Rendering is AppKit's (main thread); this runs in a task no stop waits for.
        // Asked right before the picture is taken, after the hop to the main thread (review 4 #1).
        guard let pixels = await MainActor.run(body: { mayCapture() ? source.render() : nil }) else { return nil }
        let image = CIImage(cvPixelBuffer: pixels)
        guard let data = NSBitmapImageRep(ciImage: image).representation(using: .jpeg, properties: [.compressionFactor: 0.6]) else { return nil }
        return DesktopThumbnail(jpeg: data, width: source.pixelSize.width, height: source.pixelSize.height)
    }
}

final class DevHost: NSObject, NSApplicationDelegate {
    var hosting: DesktopHosting!
    /// Made before the windows, so they are registered as they are made.
    var environment: DevEnvironment?
    var windows: [NSWindow] = []
    var views: [CGWindowID: TestView] = [:]
    /// Build 108: the foreign throwaway's window list, refreshed off the main thread (Journeys.swift).
    var foreignTimer: DispatchSourceTimer?
    var staticView: StaticView!, busyView: BusyView!

    func makeWindow(_ title: String, _ view: TestView, x: CGFloat) -> NSWindow {
        // Harness: the view fills the whole window (transparent title bar), so its picture is the
        // whole window, as a capture of it would be.
        let style: NSWindow.StyleMask = harness ? [.titled, .miniaturizable, .resizable, .fullSizeContentView] : [.titled, .miniaturizable, .resizable]
        let w = NSWindow(contentRect: NSRect(x: x, y: 80, width: 900, height: 700), styleMask: style, backing: .buffered, defer: false)
        if harness { w.titlebarAppearsTransparent = true; view.frame = NSRect(origin: .zero, size: w.frame.size) }
        w.title = title
        w.contentView = view
        w.isReleasedWhenClosed = false
        // Behind the user's windows: never takes focus or the front (orderBack, the app is not activated).
        w.orderBack(nil)
        windows.append(w)
        views[CGWindowID(w.windowNumber)] = view
        (NSApp.delegate as? DevHost)?.environment?.registry.add(w, view)
        return w
    }

    func applicationDidFinishLaunching(_ note: Notification) {
        if args.contains("--target") { runTarget(); return }
        if args.contains("--overlay-child") { runOverlay(); return }
        // Remote unlock spike (LockProbe.swift): no service, no windows, no marker; quits when done.
        if let dir = kite_desktop_dev.value("--lock-probe") {
            Task { await LockProbe.run(out: dir); exit(0) }
            return
        }
        // Build 108 (ClickBench.swift): off the main thread, whose run loop keeps NSWorkspace current.
        if let n = kite_desktop_dev.value("--click-bench").flatMap(Int.init) {
            Thread.detachNewThread { exit(ClickBench.run(max(1, n)) ? 0 : 1) }
            return
        }
        environment = DevEnvironment()
        staticView = StaticView(frame: NSRect(x: 0, y: 0, width: 900, height: 700))
        busyView = BusyView(frame: NSRect(x: 0, y: 0, width: 900, height: 700))
        let staticWindow = makeWindow("Desktop Spike · static", staticView, x: 40)
        let busyWindow = makeWindow("Desktop Spike · busy", busyView, x: 120)
        if harness { makeHarnessWindows(static: staticWindow, busy: busyWindow) }
        if harness, args.contains("--overlay") { startOverlay() }
        Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            guard let v = self?.staticView else { return }
            let f = DateFormatter(); f.dateFormat = "HH:mm:ss"; v.clock = f.string(from: Date()); v.changed()
        }
        let busy = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] _ in self?.busyView.phase += 1.0 / 60; self?.busyView.changed() }
        RunLoop.main.add(busy, forMode: .common)

        let environment = self.environment ?? DevEnvironment()
        environment.host = self
        hosting = DesktopHosting(stateDirectory: stateDir, environment: environment)
        // The host clock first (build 99): the harness lines the stats up with the phone's log.
        hosting.service.log = { print("\(desktopHostMicros()) \($0)") }
        // Never take over a service that answers (the real App on --real-state): its socket and
        // marker are not ours to touch.
        if hosting.socketAnswers { print("cannot listen: a DesktopService already answers on \(hosting.socketPath)"); cleanUpState(); exit(2) }
        createdMarker = !FileManager.default.fileExists(atPath: hosting.markerPath)
        do { try hosting.enable(); serving = true } catch { print("cannot listen: \(error)"); release(); exit(2) }
        if args.contains("--request-permissions") {
            // Manual step only: shows the system prompts / adds the app to the two lists.
            _ = CGRequestScreenCaptureAccess()
            _ = AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue(): true] as CFDictionary)
        }
        print("DEVHOST READY socket=\(hosting.socketPath) pid=\(getpid()) windows=\(windows.map { $0.windowNumber }) " +
              "screen_recording=\(CGPreflightScreenCaptureAccess()) accessibility=\(AXIsProcessTrusted()) post_events=\(CGPreflightPostEventAccess())")
        if args.contains("--selftest") { Task { await selfTest() } }
        if let dir = harnessDir { pollEncoderHang(dir) }
    }

    /// Build 102 (harness): `DIR/encoder-hang` (seconds) makes the next picture handed to an
    /// encoder wait that long inside the encoder, as the owner's hardware HEVC encoder did for
    /// 120 s; the file is taken when armed.
    func pollEncoderHang(_ dir: String) {
        let timer = Timer(timeInterval: 0.1, repeats: true) { _ in
            let path = dir + "/encoder-hang"
            guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { return }
            try? FileManager.default.removeItem(atPath: path)
            guard let seconds = Double(text.trimmingCharacters(in: .whitespacesAndNewlines)), seconds > 0 else { return }
            DesktopEncoder.testHang = (nil, 1, seconds)
            harnessLog("encoder_hang armed s=\(seconds)")
        }
        RunLoop.main.add(timer, forMode: .common)
    }

    /// Build 101 (P0-A): the harness's click-through overlay process (`--overlay`).
    func startOverlay() {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: Bundle.main.executablePath ?? CommandLine.arguments[0])
        p.arguments = ["--overlay-child", "--parent", "\(getpid())"]
        p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
        do { try p.run(); overlay.set(p.processIdentifier); harnessLog("overlay started pid=\(p.processIdentifier)") }
        catch { harnessLog("overlay failed") }
    }

    /// Harness (--harness): a solid green window, a minimized solid orange one and the hidden
    /// helper (untitled, never shown); their ids to DIR/windows.json; the fake lock polled.
    func makeHarnessWindows(static staticWindow: NSWindow, busy busyWindow: NSWindow) {
        guard let dir = harnessDir else { return }
        let green = makeWindow("Desktop Spike · green", SolidView(frame: NSRect(x: 0, y: 0, width: 900, height: 700), color: NSColor(srgbRed: 0, green: 0.8, blue: 0, alpha: 1)), x: 200)
        let orange = makeWindow("Desktop Spike · minimized", SolidView(frame: NSRect(x: 0, y: 0, width: 900, height: 700), color: NSColor(srgbRed: 1, green: 0.5, blue: 0, alpha: 1)), x: 280)
        // Build 99: the latency target (tap → the other colour on the phone).
        let flip = makeWindow("Desktop Spike · flip", FlipView(frame: NSRect(x: 0, y: 0, width: 900, height: 700)), x: 360)
        // Build 99 (P0-5): the text pad (tap the field → the phone's keyboard; type; tap beside it).
        let text = makeWindow("Desktop Spike · text", TextPadView(frame: NSRect(x: 0, y: 0, width: 900, height: 700)), x: 520)
        // Build 99 (P0-1): a window that starts small (160 × 120, solid purple) and grows to 900 × 700
        // (animated, as a window coming back from the Dock) when DIR/grow appears.
        let grow = makeWindow("Desktop Spike · grow", SolidView(frame: NSRect(x: 0, y: 0, width: 900, height: 700), color: NSColor(srgbRed: 0.5, green: 0, blue: 0.5, alpha: 1)), x: 440)
        grow.contentView?.autoresizingMask = [.width, .height]
        grow.setFrame(NSRect(x: grow.frame.minX, y: grow.frame.maxY - 120, width: 160, height: 120), display: true)
        var grown = false
        Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { _ in
            guard !grown, FileManager.default.fileExists(atPath: dir + "/grow") else { return }
            grown = true
            harnessLog("grow begin us=\(desktopHostMicros())")
            grow.setFrame(NSRect(x: grow.frame.minX, y: grow.frame.maxY - 700, width: 900, height: 700), display: true, animate: true)
            harnessLog("grow end us=\(desktopHostMicros()) size=\(Int(grow.frame.width))x\(Int(grow.frame.height))")
        }
        // The ChatGPT case: an untitled, borderless 500 × 500 window at (0, 580) (top-left points)
        // that is never ordered in. It exists in the window server, so it is in CGWindowList.
        let top = NSScreen.screens.first?.frame.height ?? 1080
        let helper = NSWindow(contentRect: NSRect(x: 0, y: top - 580 - 500, width: 500, height: 500), styleMask: [.borderless], backing: .buffered, defer: false)
        helper.isOpaque = false; helper.backgroundColor = .clear; helper.isReleasedWhenClosed = false
        let helperView = SolidView(frame: NSRect(x: 0, y: 0, width: 500, height: 500), color: .clear)
        helper.contentView = helperView
        windows.append(helper)
        environment?.registry.add(helper, helperView)
        var journey = makeJourneyWindows(dir)
        if args.contains("--noise") {
            let noise = NoiseView(frame: NSRect(x: 0, y: 0, width: 900, height: 700))
            let noiseWindow = makeWindow("Desktop Spike · noise", noise, x: 600)
            Timer.scheduledTimer(withTimeInterval: 1.0 / 60, repeats: true) { _ in noise.changed() }
            journey["noise"] = noiseWindow.windowNumber
        }
        let ids: [String: Int] = journey.merging(["static": staticWindow.windowNumber, "busy": busyWindow.windowNumber, "green": green.windowNumber,
                                  "minimized": orange.windowNumber, "helper": helper.windowNumber, "flip": flip.windowNumber, "grow": grow.windowNumber, "text": text.windowNumber, "pid": Int(getpid())]) { a, _ in a }
        // Minimized once it is on screen (miniaturizing a window just ordered in can be lost); the
        // ids are published after that, so the harness starts with the minimized window minimized.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            orange.miniaturize(nil)
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                harnessLog("minimized window=\(orange.windowNumber) is_miniaturized=\(orange.isMiniaturized)")
                if let data = try? JSONSerialization.data(withJSONObject: ids, options: [.sortedKeys]) {
                    try? data.write(to: URL(fileURLWithPath: dir + "/windows.json.tmp"))
                    rename(dir + "/windows.json.tmp", dir + "/windows.json")
                }
            }
        }
        Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { _ in harnessLock.poll() }
        Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in self?.environment?.registry.refreshFocus() }
        // Build 105 (the J7 repro loop): `DIR/spawn` (a count, taken) makes that many more plain
        // windows; every id made so far goes to DIR/spawned.json (in order), for the loop that
        // closes two per round. `N grow` (build 105, the ⋯ repro loop JM): small windows like `grow`
        // (160 × 120, solid purple) that change size every 2 s (176 × 132 and back), so a phone
        // watching one gets a new `stream` every 2 s, as J7 bad-17's watched window did (there the
        // bad link's encoder steps).
        var spawned: [Int] = []
        var pulsing: [NSWindow] = []
        var pulse = false
        Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { _ in
            pulse.toggle()
            pulsing.removeAll { !$0.isVisible }
            for w in pulsing {
                let size = pulse ? NSSize(width: 176, height: 132) : NSSize(width: 160, height: 120)
                w.setFrame(NSRect(x: w.frame.minX, y: w.frame.maxY - size.height, width: size.width, height: size.height), display: true)
            }
        }
        Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            let path = dir + "/spawn"
            guard let self, let text = try? String(contentsOfFile: path, encoding: .utf8) else { return }
            try? FileManager.default.removeItem(atPath: path)
            let words = text.split(whereSeparator: { $0.isWhitespace })
            let n = max(0, min(20, words.first.flatMap { Int($0) } ?? 0))
            let small = words.dropFirst().first == "grow"
            for _ in 0..<n {
                let k = spawned.count + 1
                if small {
                    let w = self.makeWindow("Desktop Spike · grow \(k)", SolidView(frame: NSRect(x: 0, y: 0, width: 160, height: 120), color: NSColor(srgbRed: 0.5, green: 0, blue: 0.5, alpha: 1)), x: 440 + CGFloat(k % 8) * 30)
                    w.setContentSize(NSSize(width: 160, height: 120))
                    w.contentView?.autoresizingMask = [.width, .height]
                    spawned.append(w.windowNumber)
                    pulsing.append(w)
                    continue
                }
                let hue = CGFloat(k % 12) / 12
                let w = self.makeWindow("Desktop Spike · extra \(k)", SolidView(frame: NSRect(x: 0, y: 0, width: 640, height: 480), color: NSColor(hue: hue, saturation: 0.6, brightness: 0.9, alpha: 1)), x: 120 + CGFloat(k % 8) * 40)
                w.setContentSize(NSSize(width: 640, height: 480))
                spawned.append(w.windowNumber)
            }
            harnessLog("spawn n=\(n) total=\(spawned.count) us=\(desktopHostMicros())")
            if let data = try? JSONSerialization.data(withJSONObject: spawned) {
                try? data.write(to: URL(fileURLWithPath: dir + "/spawned.json.tmp"))
                rename(dir + "/spawned.json.tmp", dir + "/spawned.json")
            }
        }
    }

    /// Stops the service on the main thread; no session path waits for the main thread (the own
    /// windows' registry, review 2 B12), so this always ends.
    func applicationWillTerminate(_ note: Notification) { release() }

    /// Whether this run made the marker (it removes only that) and is listening (its socket).
    var createdMarker = false
    var serving = false
    /// Stops the service and removes what this run created: the socket it listened on, the marker
    /// if it was not there before, and its own state directory. Idempotent.
    func release() {
        guard let hosting else { cleanUpState(); return }
        if serving { hosting.suspend(); serving = false }   // stops the service, removes its socket
        if createdMarker { unlink(hosting.markerPath); createdMarker = false }
        cleanUpState()
    }
    func cleanUpState() {
        guard let ownStateRoot else { return }
        try? FileManager.default.removeItem(atPath: ownStateRoot)
    }

    /// The grant-backed checks (docs/DESKTOP.md §7), on throwaway windows only: a second copy of
    /// this dev host (`--target`) is the window acted on, through the service's own environment
    /// calls (prepareInput, post, text, bringForward, unminimize, setFrame, focusedTextRect), as a
    /// session makes them. The front app and the cursor are given back at the end.
    @MainActor func selfTest() async {
        func diag(_ s: String) { print("DIAG " + s) }
        let env = hosting.service.environment
        let dev = env as? DevEnvironment
        let previousFront = NSWorkspace.shared.frontmostApplication
        let cursor = CGEvent(source: nil)?.location
        func giveBack() {
            if let previousFront, previousFront.processIdentifier != getpid(), previousFront.processIdentifier != dev?.targetPID {
                previousFront.activate()
            }
            if let cursor { CGWarpMouseCursorPosition(cursor) }
        }

        // The target process.
        let config = NSWorkspace.OpenConfiguration()
        config.activates = false
        config.createsNewApplicationInstance = true
        config.arguments = ["--target", "--parent", "\(getpid())"]
        let launched: NSRunningApplication? = await withCheckedContinuation { c in
            NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: config) { app, _ in c.resume(returning: app) }
        }
        guard let targetApp = launched else { print("SELFTEST target: could not start"); print("SELFTEST DONE"); return }
        dev?.targetPID = targetApp.processIdentifier
        defer { targetApp.terminate(); giveBack() }
        func targetWindow() -> DesktopWindows.Info? {
            DesktopWindows.list().first { $0.pid == targetApp.processIdentifier && ($0.title ?? "").hasPrefix("Desktop Spike · target") }
        }
        var window: DesktopWindows.Info?
        for _ in 0..<50 where window == nil { try? await Task.sleep(for: .milliseconds(100)); window = targetWindow() }
        guard var info = window else { print("SELFTEST target: no window"); print("SELFTEST DONE"); return }
        let id = info.id
        func state() -> (clicks: Int, text: Int) {
            let title = DesktopWindows.info(id)?.title ?? ""
            func n(_ key: String) -> Int {
                guard let r = title.range(of: key + "=") else { return -1 }
                return Int(title[r.upperBound...].prefix { $0.isNumber }) ?? -1
            }
            return (n("clicks"), n("text"))
        }
        func counts() -> (scrolls: Int, drags: Int) {
            let title = DesktopWindows.info(id)?.title ?? ""
            func n(_ key: String) -> Int {
                guard let r = title.range(of: key + "=") else { return -1 }
                return Int(title[r.upperBound...].prefix { $0.isNumber }) ?? -1
            }
            return (n("scrolls"), n("drags"))
        }
        func refresh() { if let i = DesktopWindows.info(id) { info = i } }
        // The counter button's centre: (20…240, 20…60) in the content view, under a 28 pt title bar.
        func buttonPoint() -> CGPoint { refresh(); return CGPoint(x: info.frame.minX + 130, y: info.frame.maxY - 700 + 40) }
        func click() async -> Bool {
            let before = state().clicks, at = buttonPoint(), w = info
            let posted = await Task.detached { () -> Bool in
                let click = DesktopInputEvent.click(.left, count: 1, modifiers: [])
                guard env.prepareInput(w, event: click, at: at, delivery: .pid) else { return false }
                env.post(click, at: at, window: w, delivery: .pid)
                return true
            }.value
            try? await Task.sleep(for: .milliseconds(400))
            let after = state().clicks
            if !posted { diag("click not posted: the window could not be made topmost at the point") }
            return posted && after > before
        }
        func type() async -> Bool {
            let before = state().text, w = info
            await Task.detached { env.text("héllo 你好", window: w, delivery: .pid) }.value
            try? await Task.sleep(for: .milliseconds(400))
            return state().text > before
        }
        func frames(_ seconds: Double) async -> Int? {
            guard useSCK, CGPreflightScreenCaptureAccess() else { return nil }
            let s = SCKFrameSource(target: .window(id), boxWidth: 1179, boxHeight: 2556, fps: 30)
            let counter = Counter()
            s.onFrame = { _, _, _ in counter.add() }
            do { try await s.start() } catch { diag("sck start: \(error)"); return -1 }
            try? await Task.sleep(for: .seconds(seconds))
            await s.stop()
            return counter.value
        }
        func axMinimize(_ on: Bool) async {
            let w = info
            await Task.detached {
                guard let e = DesktopWindows.axElement(w) else { return }
                AXUIElementSetAttributeValue(e, kAXMinimizedAttribute as CFString, on ? kCFBooleanTrue : kCFBooleanFalse)
            }.value
            try? await Task.sleep(for: .seconds(1))
            refresh()
        }
        func isMinimized() -> Bool { refresh(); return !info.onScreen }
        func front() -> Bool { NSWorkspace.shared.frontmostApplication?.processIdentifier == targetApp.processIdentifier }
        print("SELFTEST target pid=\(targetApp.processIdentifier) window=\(id)")

        // 1. Behind other windows (it was ordered back): text by process, then a raise-free click
        //    (postToPid, which the product does not use for clicks), then the product's click.
        print("SELFTEST occluded: text_by_pid=\(await type()) sck_frames_2s=\(String(describing: await frames(2))) front=\(front())")
        let rawBefore = state().clicks
        let at = buttonPoint()
        for type in [CGEventType.leftMouseDown, .leftMouseUp] {
            guard let e = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: at, mouseButton: .left) else { continue }
            e.setIntegerValueField(.mouseEventClickState, value: 1)
            e.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: Int64(id))
            e.setIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent, value: Int64(id))
            e.postToPid(targetApp.processIdentifier)
        }
        try? await Task.sleep(for: .milliseconds(400))
        print("SELFTEST raise_free_click(postToPid, window behind): clicked=\(state().clicks > rawBefore)")
        print("SELFTEST occluded: click(activate+raise+HID)=\(await click()) front_after=\(front())")
        giveBack(); try? await Task.sleep(for: .milliseconds(500))
        print("SELFTEST restored(behind again): click=\(await click()) sck_frames_2s=\(String(describing: await frames(2)))")
        giveBack(); try? await Task.sleep(for: .milliseconds(500))

        // P0-2 (build 99): the product's real posting path, both deliveries: a click into the text
        // field, text typed there (ASCII and Chinese), a scroll and a drag on the window; why a
        // refused one was refused (the reason desktop.log would show).
        for delivery in [DesktopInput.Delivery.pid, .hid] {
            giveBack(); try? await Task.sleep(for: .milliseconds(500))
            refresh()
            let w = info
            let field = CGPoint(x: w.frame.minX + 560, y: w.frame.maxY - 700 + 40)
            let middle = CGPoint(x: w.frame.minX + 450, y: w.frame.maxY - 700 + 400)
            let typedBefore = state().text, (s0, d0) = counts()
            let report = await Task.detached { () -> String in
                let click = DesktopInputEvent.click(.left, count: 1, modifiers: [])
                var out: [String] = []
                if env.prepareInput(w, event: click, at: field, delivery: delivery) { env.post(click, at: field, window: w, delivery: delivery); out.append("click=posted") }
                else { out.append("click=refused(\(env.inputRefusal(w, keyboard: false, at: field, delivery: delivery)))") }
                usleep(300_000)
                if env.prepareInput(w, keyboard: true, delivery: delivery), env.isRecipient(w, delivery: delivery) {
                    env.text("abc 你好", window: w, delivery: delivery); out.append("text=posted")
                } else { out.append("text=refused(\(env.inputRefusal(w, keyboard: true, at: nil, delivery: delivery)))") }
                let scroll = DesktopInputEvent.scroll(dx: 0, dy: -40)
                if env.prepareInput(w, event: scroll, at: middle, delivery: delivery) { env.post(scroll, at: middle, window: w, delivery: delivery); out.append("scroll=posted") }
                else { out.append("scroll=refused(\(env.inputRefusal(w, keyboard: false, at: middle, delivery: delivery)))") }
                let down = DesktopInputEvent.down(.left, modifiers: [])
                if env.prepareInput(w, event: down, at: middle, delivery: delivery) {
                    env.post(down, at: middle, window: w, delivery: delivery)
                    for i in 1...5 { usleep(30_000); env.post(.drag(.left, modifiers: []), at: CGPoint(x: middle.x + CGFloat(i * 10), y: middle.y), window: w, delivery: delivery) }
                    env.post(.up(.left, modifiers: []), at: CGPoint(x: middle.x + 50, y: middle.y), window: w, delivery: delivery)
                    out.append("drag=posted")
                } else { out.append("drag=refused(\(env.inputRefusal(w, keyboard: false, at: middle, delivery: delivery)))") }
                return out.joined(separator: " ")
            }.value
            try? await Task.sleep(for: .milliseconds(500))
            let (s1, d1) = counts()
            print("SELFTEST p0_2 delivery=\(delivery == .pid ? "pid" : "hid") \(report) | field_text_delta=\(state().text - typedBefore) (want 6) " +
                  "scrolls_delta=\(s1 - s0) drags_delta=\(d1 - d0) front_after=\(front())")
        }
        giveBack(); try? await Task.sleep(for: .milliseconds(500))

        // 2. Minimized: capture, text by process; the raise-free watch (unminimize only); the P1
        //    watch policy (bringForward); a click on a minimized window.
        await axMinimize(true)
        print("SELFTEST minimized: minimized=\(isMinimized()) sck_frames_2s=\(String(describing: await frames(2))) text_by_pid=\(await type())")
        giveBack(); try? await Task.sleep(for: .milliseconds(500))
        let frontBefore = front()
        let w1 = info
        await Task.detached { env.unminimize(w1) }.value
        try? await Task.sleep(for: .seconds(1))
        print("SELFTEST raise_free_watch(unminimize only): restored=\(!isMinimized()) front_before=\(frontBefore) front_after=\(front())")
        await axMinimize(true)
        let w2 = info
        await Task.detached { env.bringForward(w2) }.value
        try? await Task.sleep(for: .seconds(1))
        print("SELFTEST bring_forward(minimized): restored=\(!isMinimized()) front=\(front())")
        giveBack(); try? await Task.sleep(for: .milliseconds(500))
        await axMinimize(true)
        print("SELFTEST click_minimized: clicked=\(await click()) restored=\(!isMinimized())")
        giveBack(); try? await Task.sleep(for: .milliseconds(500))

        // 3. 手机版式: the phone's size, read back, then the original frame.
        refresh()
        let original = info.frame
        let visible = env.visibleFrame(containing: original) ?? original
        let wanted = DesktopPhoneLayout.frame(requested: CGSize(width: 393, height: 852), original: original, visible: visible)
        let w3 = info
        let got = await Task.detached { env.setFrame(w3, to: wanted) }.value
        let back = await Task.detached { env.setFrame(w3, to: original) }.value
        print("SELFTEST fit: asked \(Int(wanted.width))x\(Int(wanted.height)) got \(got.map { "\(Int($0.width))x\(Int($0.height))" } ?? "nil") " +
              "restored=\(back.map { DesktopWindows.near($0, original) } ?? false)")

        // 4. Focus: the target's field is its first responder.
        refresh()
        let w4 = info
        let rect = await Task.detached { env.focusedTextRect(w4) }.value
        print("SELFTEST focus_rect: \(rect.flatMap { DesktopFocus.normalized($0, in: w4.frame) }.map { "\($0)" } ?? "nil")")

        // 5. A harmless system app: Calculator, only when it is not already running; quit after.
        if NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.calculator").isEmpty {
            let pid: pid_t? = await withCheckedContinuation { c in
                env.launch(bundleID: "com.apple.calculator", activate: false) { r in c.resume(returning: try? r.get()) }
            }
            var appeared = false
            for _ in 0..<50 where !appeared {
                try? await Task.sleep(for: .milliseconds(100))
                appeared = DesktopWindows.list().contains { $0.bundleID == "com.apple.calculator" }
            }
            let frontAfter = NSWorkspace.shared.frontmostApplication?.bundleIdentifier == "com.apple.calculator"
            if let pid { NSRunningApplication(processIdentifier: pid)?.terminate() }
            print("SELFTEST launch(Calculator): launched=\(pid != nil) window_listed=\(appeared) took_front=\(frontAfter) quit=true")
        } else {
            print("SELFTEST launch(Calculator): skipped, it was already running (not touched)")
        }

        // 6. A harmless system dialog: a UserNotificationCenter alert this process asks for;
        //    detected as `system`, then its default button clicked through the product's path.
        let header = "Kitestring Desktop Spike test \(getpid())"
        let answer = Counter()
        let shown = Thread {
            var flags: CFOptionFlags = 0
            CFUserNotificationDisplayAlert(20, kCFUserNotificationPlainAlertLevel, nil, nil, nil, header as CFString,
                                           "A test dialog. It closes by itself." as CFString, "OK" as CFString, "Cancel" as CFString, nil, &flags)
            if flags & 0x3 == kCFUserNotificationDefaultResponse { answer.add() }
        }
        shown.start()
        var dialog: DesktopDialog?
        for _ in 0..<40 where dialog == nil {
            try? await Task.sleep(for: .milliseconds(100))
            dialog = DesktopDialogs.list(watching: nil).first { $0.bundleID == "com.apple.UserNotificationCenter" || $0.app == "UserNotificationCenter" }
        }
        if let dialog {
            // Its default button, found by AX on the dialog whose message is ours only.
            let target = await Task.detached { () -> CGPoint? in
                let app = AXUIElementCreateApplication(dialog.pid)
                AXUIElementSetMessagingTimeout(app, 0.5)
                var value: CFTypeRef?
                guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &value) == .success, let ws = value as? [AXUIElement] else { return nil }
                for w in ws {
                    var kids: CFTypeRef?
                    AXUIElementCopyAttributeValue(w, kAXChildrenAttribute as CFString, &kids)
                    let texts = (kids as? [AXUIElement] ?? []).compactMap { k -> String? in var v: CFTypeRef?; AXUIElementCopyAttributeValue(k, kAXValueAttribute as CFString, &v); return v as? String }
                    guard texts.contains(header) else { continue }
                    var button: CFTypeRef?
                    guard AXUIElementCopyAttributeValue(w, kAXDefaultButtonAttribute as CFString, &button) == .success, let button,
                          let f = DesktopWindows.frame(of: button as! AXUIElement) else { return nil }
                    return CGPoint(x: f.midX, y: f.midY)
                }
                return nil
            }.value
            var clicked = false, posted = false
            if let point = target, let dinfo = DesktopWindows.info(dialog.id) {
                let ok = await Task.detached { () -> Bool in
                    let click = DesktopInputEvent.click(.left, count: 1, modifiers: [])
                    guard DesktopWindows.ensureFront(dinfo, at: point) else { return false }
                    DesktopInput.post(click, at: point, window: dinfo, delivery: .hid)
                    return true
                }.value
                for _ in 0..<20 where answer.value == 0 { try? await Task.sleep(for: .milliseconds(100)) }
                posted = ok
                clicked = ok && answer.value > 0
            }
            print("SELFTEST system_dialog(UserNotificationCenter): detected kind=\(dialog.kind.rawValue) default_button_found=\(target != nil) posted=\(posted) click_accepted=\(clicked)")
        } else {
            print("SELFTEST system_dialog(UserNotificationCenter): not detected")
        }

        // Review 2 proofs, on the target process's own windows only (its sibling window and
        // floating panel are opened on command; see runTarget).
        func command(_ c: String) async {
            DistributedNotificationCenter.default().postNotificationName(Notification.Name("dev.kitestring.desktop-spike.target.\(getpid())"),
                                                                         object: c, userInfo: nil, deliverImmediately: true)
            try? await Task.sleep(for: .milliseconds(700))
        }
        func sibling() -> DesktopWindows.Info? {
            DesktopWindows.list().first { $0.pid == targetApp.processIdentifier && ($0.title ?? "").hasPrefix("Desktop Spike · sibling") }
        }
        refresh()
        // B3 / B10: a sibling window with the very same frame has the focus.
        await command("sibling on")
        if let sib = sibling() {
            let a = info
            let (aRecipient, sibRecipient, aRect, sibRect) = await Task.detached {
                (env.isRecipient(a, delivery: .pid), env.isRecipient(sib, delivery: .pid), env.focusedTextRect(a), env.focusedTextRect(sib))
            }.value
            print("SELFTEST review2_B3 same_frame=\(DesktopWindows.near(a.frame, sib.frame)) watched_is_recipient=\(aRecipient) sibling_is_recipient=\(sibRecipient)")
            print("SELFTEST review2_B10 watched_focus_rect=\(aRect.map { "\($0)" } ?? "nil") sibling_focus_rect=\(sibRect != nil)")
            let typedBefore = state().text
            let made = await Task.detached { env.prepareInput(a, keyboard: true, delivery: .pid) && env.isRecipient(a, delivery: .pid) }.value
            if made { await Task.detached { env.text("x", window: a, delivery: .pid) }.value }
            try? await Task.sleep(for: .milliseconds(400))
            print("SELFTEST review2_B3 made_recipient_then_typed=\(made && state().text > typedBefore)")
        } else { print("SELFTEST review2_B3 sibling: no window") }
        await command("sibling off")
        giveBack(); try? await Task.sleep(for: .milliseconds(300))

        // Build 129: a password sheet attached to the watched window has the focus.
        await command("sheet on")
        do {
            let a = info
            let (recipient, rect, probe) = await Task.detached { () -> (Bool, CGRect?, DesktopFocusProbe?) in
                let f = env.focusProbe(a)
                return (env.isRecipient(a, delivery: .pid), f.rect, f.probe)
            }.value
            let made = await Task.detached { env.prepareInput(a, keyboard: true, delivery: .pid) }.value
            if made { await Task.detached { env.text("xyz", window: a, delivery: .pid) }.value }
            try? await Task.sleep(for: .milliseconds(400))
            let got = DesktopWindows.list().first { $0.id == a.id }?.title ?? ""
            print("SELFTEST b129 sheet: recipient=\(recipient) secure=\(probe?.maybeSecure == true) rect=\(rect != nil) prepared=\(made) title=\(got)")
        }
        await command("sheet off")
        giveBack(); try? await Task.sleep(for: .milliseconds(300))

        // B6: a floating panel of the same app over the watched window's button.
        await command("panel on")
        let panelBefore = state().clicks
        let panelPosted = await click()
        let panelClicks = state().clicks - panelBefore
        await command("panel off")
        giveBack(); try? await Task.sleep(for: .milliseconds(300))
        let clearPosted = await click()
        print("SELFTEST review2_B6 panel_over_button: posted=\(panelPosted) clicks=\(panelClicks) | panel_gone: clicked=\(clearPosted)")
        giveBack(); try? await Task.sleep(for: .milliseconds(300))

        // B1: live retargets between two same-size windows (white text, solid blue): every picture
        // is labelled with the window it shows.
        if useSCK, CGPreflightScreenCaptureAccess() {
            await command("sibling behind")
            refresh()
            if let sib = sibling() {
                let probe = LabelProbe(white: .window(id), blue: .window(sib.id))
                let s = SCKFrameSource(target: .window(id), boxWidth: 900, boxHeight: 900, fps: 30)
                s.onFrame = { pixels, _, label in probe.add(pixels, label) }
                do {
                    try await s.start()
                    for i in 0..<12 {
                        let to: DesktopTarget = i % 2 == 0 ? .window(sib.id) : .window(id)
                        _ = try await s.retarget(to, boxWidth: 900, boxHeight: 900, fps: 30)
                        try? await Task.sleep(for: .milliseconds(250))
                    }
                } catch { diag("retarget: \(error)") }
                await s.stop()
                print("SELFTEST review2_B1 switches=12 \(probe.summary)")
            } else { print("SELFTEST review2_B1 sibling: no window") }
            await command("sibling off")
        } else { print("SELFTEST review2_B1 skipped (needs --sck and Screen Recording)") }

        // Display awake: a real session on this host's own static window holds the assertion
        // while it watches and lets it go when the watch ends.
        if let own = windows.first.map({ CGWindowID($0.windowNumber) }) {
            var fds: [Int32] = [0, 0]
            socketpair(AF_UNIX, SOCK_STREAM, 0, &fds)
            let connection = DesktopConnection(fd: fds[0])
            hosting.service.adopt(connection)
            connection.start()
            let phone = fds[1]
            func say(_ o: [String: Any]) { let d = DesktopWire.control(o); d.withUnsafeBytes { _ = write(phone, $0.baseAddress, $0.count) } }
            let drain = Thread { var b = [UInt8](repeating: 0, count: 1 << 16); while read(phone, &b, b.count) > 0 {} }
            drain.start()
            say(["t": "hello", "v": 1, "codecs": ["h264"]])
            say(["t": "watch", "window_id": own, "width": 800, "height": 800])
            try? await Task.sleep(for: .milliseconds(1200))
            let held = Self.awakeAssertionHeld()
            say(["t": "unwatch"])
            try? await Task.sleep(for: .milliseconds(500))
            let after = Self.awakeAssertionHeld()
            close(phone)
            print("SELFTEST display_awake(session): while_watching=\(held) after_unwatch=\(after) mac_locked=\(DesktopMacState.current().locked)")
        }
        // The assertion itself (the environment's), whatever the lock state.
        env.holdDisplayAwake(true)
        let direct = Self.awakeAssertionHeld()
        env.holdDisplayAwake(false)
        print("SELFTEST display_awake(environment): held=\(direct) released=\(!Self.awakeAssertionHeld())")
        print("SELFTEST DONE")
    }

    /// Whether this process holds the display-awake assertion DesktopService takes.
    static func awakeAssertionHeld() -> Bool {
        var raw: Unmanaged<CFDictionary>?
        guard IOPMCopyAssertionsByProcess(&raw) == kIOReturnSuccess, let all = raw?.takeRetainedValue() as? [NSNumber: [[String: Any]]] else { return false }
        return (all[NSNumber(value: getpid())] ?? []).contains { ($0["AssertName"] as? String)?.hasPrefix("Kitestring") == true }
    }

    /// `--target`: one window that shows its own state in its title; quits with its parent. On
    /// its parent's command (a distributed notification naming the parent's pid) it also shows a
    /// sibling window with the same frame (focused, or behind) and a floating panel over the
    /// counter button: the review 2 proofs, all of them windows of this throwaway process.
    /// Build 101 (P0-A): `--overlay-child --parent PID` (started by `--harness DIR --overlay`), a second process that puts a display-sized,
    /// transparent, click-through window at layer 21 over every display (the shape of Notification
    /// Center's window on a real Mac); quits with its parent. The harness's clicks must still be
    /// taken by the watched window under it (`DesktopHitTest`).
    func runOverlay() {
        for screen in NSScreen.screens {
            let w = NSWindow(contentRect: screen.frame, styleMask: [.borderless], backing: .buffered, defer: false)
            w.level = NSWindow.Level(rawValue: 21)
            w.ignoresMouseEvents = true
            w.isOpaque = false; w.backgroundColor = .clear; w.hasShadow = false; w.alphaValue = 1
            w.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
            w.isReleasedWhenClosed = false
            w.orderFrontRegardless()
            windows.append(w)
        }
        let parent = pid_t(kite_desktop_dev.value("--parent") ?? "") ?? 0
        Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { _ in if parent <= 1 || kill(parent, 0) != 0 { exit(0) } }
    }

    func runTarget() {
        let view = StaticView(frame: NSRect(x: 0, y: 0, width: 900, height: 700))
        let w = makeWindow("Desktop Spike · target · clicks=0 text=0", view, x: 200)
        w.makeFirstResponder(view.field)
        let blue = BlueView(frame: NSRect(x: 0, y: 0, width: 900, height: 700))
        let sib = NSWindow(contentRect: NSRect(x: 200, y: 80, width: 900, height: 700), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        sib.title = "Desktop Spike · sibling"; sib.contentView = blue; sib.isReleasedWhenClosed = false
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 260, height: 80), styleMask: [.titled, .utilityWindow], backing: .buffered, defer: false)
        panel.title = "Desktop Spike · panel"; panel.isFloatingPanel = true; panel.level = .floating; panel.isReleasedWhenClosed = false
        Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { _ in blue.tick += 1; blue.needsDisplay = true }
        // Build 129: a sheet with a password field (what an authorization panel looks like to AX).
        let sheet = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 260, height: 120), styleMask: [.titled], backing: .buffered, defer: false)
        let secret = NSSecureTextField(frame: NSRect(x: 20, y: 40, width: 220, height: 24))
        sheet.contentView?.addSubview(secret)
        let parent = kite_desktop_dev.value("--parent") ?? ""
        DistributedNotificationCenter.default().addObserver(forName: Notification.Name("dev.kitestring.desktop-spike.target.\(parent)"), object: nil, queue: .main) { note in
            switch note.object as? String {
            case "sibling on":
                sib.setFrame(w.frame, display: true); sib.makeKeyAndOrderFront(nil); sib.makeFirstResponder(blue.field)
            case "sibling behind":
                sib.setFrame(w.frame, display: true); sib.order(.below, relativeTo: w.windowNumber)
            case "sibling off": sib.orderOut(nil); w.makeKey()
            case "sheet on": w.makeKeyAndOrderFront(nil); w.beginSheet(sheet); sheet.makeFirstResponder(secret)
            case "sheet off": w.endSheet(sheet)
            case "panel on":
                // Over the counter button (content 20…240 × 20…60, flipped, under the title bar).
                let f = w.frame
                panel.setFrameOrigin(NSPoint(x: f.minX + 10, y: f.maxY - 28 - 90)); panel.orderFront(nil)
            case "panel off": panel.orderOut(nil)
            default: break
            }
        }
        Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { _ in
            let title = "Desktop Spike · target · secret=\(secret.stringValue.count) clicks=\(view.clicks) text=\(view.field.stringValue.count) scrolls=\(view.scrolls) drags=\(view.drags)"
            if w.title != title { w.title = title }
            if let parent = kite_desktop_dev.value("--parent").flatMap(Int32.init), kill(parent, 0) != 0 { NSApp.terminate(nil) }
        }
    }
}

/// Review 2 B1 proof: each captured picture's label against what it shows (white text window or
/// the solid blue one), by the mean luma of the picture.
final class LabelProbe: @unchecked Sendable {
    private let lock = NSLock()
    let white: DesktopTarget, blue: DesktopTarget
    private var counts = (white: 0, blue: 0, wrong: 0, other: 0)
    init(white: DesktopTarget, blue: DesktopTarget) { self.white = white; self.blue = blue }
    func add(_ pixels: CVPixelBuffer, _ label: DesktopTarget) {
        CVPixelBufferLockBaseAddress(pixels, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixels, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddressOfPlane(pixels, 0) else { return }
        let w = CVPixelBufferGetWidthOfPlane(pixels, 0), h = CVPixelBufferGetHeightOfPlane(pixels, 0), row = CVPixelBufferGetBytesPerRowOfPlane(pixels, 0)
        var sum = 0, n = 0
        for y in stride(from: h / 8, to: h - h / 8, by: 7) { for x in stride(from: w / 8, to: w - w / 8, by: 7) { sum += Int(base.load(fromByteOffset: y * row + x, as: UInt8.self)); n += 1 } }
        let luma = n > 0 ? sum / n : 0
        let shows: DesktopTarget? = luma > 150 ? white : luma < 80 ? blue : nil
        lock.withLock {
            if shows == nil { counts.other += 1 } else if shows != label { counts.wrong += 1 }
            else if label == white { counts.white += 1 } else { counts.blue += 1 }
        }
    }
    var summary: String { lock.withLock { "white_ok=\(counts.white) blue_ok=\(counts.blue) mislabelled=\(counts.wrong) unclear=\(counts.other)" } }
}

/// The dev host's own windows and views by window id, for any thread (review 2 B12).
final class OwnWindows: @unchecked Sendable {
    private let lock = NSLock()
    private var views: [CGWindowID: (TestView, CGSize)] = [:]
    private var windows: [CGWindowID: NSWindow] = [:]
    private var scales: [CGWindowID: Double] = [:]
    func add(_ w: NSWindow, _ v: TestView) {
        let id = CGWindowID(w.windowNumber), size = v.bounds.size, scale = Double(w.backingScaleFactor)
        lock.withLock { views[id] = (v, size); windows[id] = w; scales[id] = scale }
        // Build 99 (P0-1): the size a new capture of it renders at follows the window.
        NotificationCenter.default.addObserver(forName: NSWindow.didResizeNotification, object: w, queue: .main) { [weak self, weak v] _ in
            guard let self, let v else { return }
            let size = v.bounds.size
            self.lock.withLock { self.views[id] = (v, size) }
            v.changed()
        }
    }
    func view(_ id: CGWindowID) -> (TestView, CGSize)? { lock.withLock { views[id] } }
    /// Harness (P0-5): each own window's focused text field, global top-left points; refreshed on
    /// the main thread, read from any.
    private var focused: [CGWindowID: CGRect] = [:]
    func focusRect(_ id: CGWindowID) -> CGRect? { lock.withLock { focused[id] } }
    /// Build 103: the text field's frame (global, top-left), focused or not (main thread's last look).
    func fieldRect(_ id: CGWindowID) -> CGRect? { lock.withLock { fields[id] } }
    private var fields: [CGWindowID: CGRect] = [:]
    private var webInputs: [CGWindowID: [CGRect]] = [:]
    func webBackground(at point: CGPoint, in id: CGWindowID) -> Bool {
        lock.withLock {
            guard let inputs = webInputs[id], !inputs.isEmpty else { return false }
            return !inputs.contains { $0.contains(point) }
        }
    }
    func refreshFocus() {
        let all = lock.withLock { windows }
        let top = NSScreen.screens.first?.frame.height ?? 0
        var now: [CGWindowID: CGRect] = [:]
        var inputs: [CGWindowID: [CGRect]] = [:]
        for (id, w) in all {
            if let (view, _) = view(id), let web = view as? WebChatView {
                func global(_ r: CGRect) -> CGRect {
                    let s = w.convertToScreen(web.convert(r, to: nil))
                    return CGRect(x: s.minX, y: top - s.maxY, width: s.width, height: s.height)
                }
                inputs[id] = [JourneyWindows.chatBox, JourneyWindows.textArea].map(global)
                now[id] = web.focusRect.map(global)
                continue
            }
            guard let (view, _) = view(id), !view.field.isHidden else { continue }
            let fieldOnScreen = w.convertToScreen(view.field.convert(view.field.bounds, to: nil))
            lock.withLock { fields[id] = CGRect(x: fieldOnScreen.minX, y: top - fieldOnScreen.maxY, width: fieldOnScreen.width, height: fieldOnScreen.height) }
            let editing = (w.firstResponder as? NSText)?.delegate as? NSTextField === view.field || w.firstResponder === view.field
            guard editing else { continue }
            // Build 103: the field's own frame (it was the view's top-left corner, the field's size).
            let r = w.convertToScreen(view.field.convert(view.field.bounds, to: nil))
            now[id] = CGRect(x: r.minX, y: top - r.maxY, width: r.width, height: r.height)
        }
        lock.withLock { focused = now; webInputs = inputs }
    }
    func window(_ id: CGWindowID) -> NSWindow? { lock.withLock { windows[id] } }
    func scale(_ id: CGWindowID) -> Double { lock.withLock { scales[id] ?? 2 } }

    /// Harness (main thread): an event handed to the window's view, never to macOS; where it
    /// landed (normalized in the window's frame, top-left origin) goes to DIR/events.log.
    func hand(_ event: DesktopInputEvent, at point: CGPoint, to id: CGWindowID) {
        guard let w = window(id), let (view, _) = view(id) else { return }
        let top = NSScreen.screens.first?.frame.height ?? 0
        let f = w.frame
        let x = (point.x - f.minX) / f.width, y = (point.y - (top - f.maxY)) / f.height
        let place = String(format: "x=%.3f y=%.3f", x, y)
        harnessCursor.withLock { $0 = point }
        // The host clock (build 99): the simulator's clock is the same Mac's.
        let us = desktopHostMicros()
        switch event {
        case .click(let button, let count, _), .clickPair(let button, let count, _):
            let inView = view.convert(w.convertPoint(fromScreen: NSPoint(x: point.x, y: top - point.y)), from: nil)
            // Build 102 (journeys): the web page decides its own focus.
            if let web = view as? WebChatView {
                web.click(at: inView, us: us, place: place, button: button.rawValue, count: count) { [weak self] in self?.refreshFocus() }
                return
            }
            let onButton = !view.counter.isHidden && view.counter.frame.contains(inView)
            if let flip = view as? FlipView { flip.flips += 1 }
            // P0-5: a click on the text field focuses it; anywhere else takes the focus away.
            let onField = !view.field.isHidden && view.field.frame.contains(inView)
            if onField { w.makeFirstResponder(view.field) } else if !onButton { w.makeFirstResponder(nil) }
            if onButton { view.tapped() } else { view.taps += 1; view.changed() }
            refreshFocus()
            harnessLog("click window=\(id) \(place) button=\(button.rawValue) count=\(count)\({ if case .clickPair = event { return " pair=1" }; return "" }()) hit=\(onButton ? "button" : onField ? "field" : "view") us=\(us)")
        case .down(let b, _): harnessLog("down window=\(id) \(place) button=\(b.rawValue)")
        case .up(let b, _): harnessLog("up window=\(id) \(place) button=\(b.rawValue)")
        case .drag: break   // many; the press and release say where it went
        case .move: harnessLog("move window=\(id) \(place) us=\(us)")
        case .scroll(_, let dy):
            (view as? ScrollTextView)?.scroll(Double(dy))
            harnessLog("scroll window=\(id) \(place) \(Self.describe(event)) us=\(us)")
        case .key(let code, let modifiers):
            if let web = view as? WebChatView, modifiers.isEmpty { web.key(Int(code), us: us); return }
            // Delete takes the field's last character (P0-5: Backspace reaches the field).
            if code == 51, modifiers.isEmpty, !view.field.stringValue.isEmpty { view.field.stringValue.removeLast(); view.changed() }
            harnessLog("key window=\(id) code=\(code) modifiers=\(modifiers.joined(separator: "+")) us=\(us)")
        }
    }
    /// A scroll's deltas (and, from build 99 on, its phases) for events.log.
    static func describe(_ event: DesktopInputEvent) -> String {
        guard case .scroll(let dx, let dy) = event else { return "" }
        return "dx=\(dx) dy=\(dy)"
    }
    func type(_ text: String, into id: CGWindowID) {
        guard let (view, _) = view(id) else { return }
        if let web = view as? WebChatView { web.type(text); return }
        let us = desktopHostMicros()
        view.field.stringValue += text
        view.changed()
        // The harness's own test strings only (never the product's log): the field's whole value.
        harnessLog("text window=\(id) count=\(text.count) us=\(us) field=\(view.field.stringValue)")
    }
}

final class Counter: @unchecked Sendable {
    private let lock = NSLock(); private var n = 0
    func add() { lock.lock(); n += 1; lock.unlock() }
    var value: Int { lock.lock(); defer { lock.unlock() }; return n }
}

// Build 103 (P0-1) `--probe-focus PID [--at X,Y]`: the product's focus checks on a throwaway
// process the caller started (never anything else): web content exposed as a watch would, then
// the focused element and the element at a point (window-relative fractions), content-free
// (roles and flags only), then exposure restored. Diagnostics.
if let pidText = value("--probe-focus"), let pid = pid_t(pidText) {
    _ = NSApplication.shared
    guard let window = DesktopWindows.list().first(where: { $0.pid == pid }) else { print("no window of \(pid)"); exit(1) }
    print("chromium=\(DesktopFocus.isChromium(pid: pid, bundleID: window.bundleID)) needs_front=\(DesktopApps.needsFront(bundleID: window.bundleID, bundlePath: NSRunningApplication(processIdentifier: pid)?.bundleURL?.path))")
    let before = DesktopFocus.focusedTextProbe(in: window)
    DesktopFocus.watchBegan(pid: pid, bundleID: window.bundleID)
    usleep(800_000)
    print("exposure=\(DesktopFocus.exposure(pid: pid).rawValue)")
    // `--focus-text`: AX focus onto the first text area / field of the throwaway's page (as a click
    // would; hit tests do not answer while the Mac is locked).
    if args.contains("--focus-text") {
        let app = AXUIElementCreateApplication(pid)
        func attr(_ e: AXUIElement, _ a: String) -> CFTypeRef? { var v: CFTypeRef?; return AXUIElementCopyAttributeValue(e, a as CFString, &v) == .success ? v : nil }
        var found: AXUIElement?, webArea = false, seen = 0
        func walk(_ e: AXUIElement, _ depth: Int) {
            guard found == nil, depth < 60, seen < 20_000 else { return }
            seen += 1
            let role = attr(e, "AXRole") as? String
            if role == "AXWebArea" { webArea = true }
            if webArea, role == "AXTextArea" || role == "AXTextField" { found = e; return }
            for c in (attr(e, "AXChildren") as? [AXUIElement]) ?? [] { walk(c, depth + 1) }
        }
        for w in (attr(app, "AXWindows") as? [AXUIElement]) ?? [] { webArea = false; walk(w, 0) }
        print("web_text_found=\(found != nil) web_area=\(webArea) visited=\(seen)")
        if let found { print("focus_set=\(AXUIElementSetAttributeValue(found, "AXFocused" as CFString, kCFBooleanTrue).rawValue)"); usleep(400_000) }
    }
    let focused = DesktopFocus.focusedTextProbe(in: window)
    print("focused_before_watch rect=\(before.rect != nil) \(before.probe?.line ?? "none")")
    print("focused rect=\(focused.rect != nil) \(focused.probe?.line ?? "none")")
    for spec in (value("--at") ?? "0.5,0.9").split(separator: ";") {
        let xy = spec.split(separator: ",").compactMap { Double($0) }
        guard xy.count == 2 else { continue }
        let point = CGPoint(x: window.frame.minX + window.frame.width * xy[0], y: window.frame.minY + window.frame.height * xy[1])
        let hit = DesktopFocus.textElementProbe(at: point, in: window)
        print("hit \(spec) rect=\(hit.rect != nil) \(hit.probe?.line ?? "none")")
    }
    DesktopFocus.watchEnded(pid: pid)
    var v: CFTypeRef?
    AXUIElementCopyAttributeValue(AXUIElementCreateApplication(pid), "AXEnhancedUserInterface" as CFString, &v)
    print("enhanced_after_end=\((v as? Bool).map { "\($0)" } ?? "-")")
    exit(0)
}

// Build 104 (P0-B) `--enhanced-cost PID [--seconds N]`: what AXEnhancedUserInterface costs a
// throwaway Chromium process the caller started (never anything else): the CPU time of PID and
// its child processes over N seconds (default 20) with it off, then on (as a watch sets it), then
// restored and read back. `--state DIR --kill-while-on`: on (recorded in DIR/desktop/enhanced.json
// as a watch would), then this process kills itself (a crashed App); `--enhanced-restore DIR`:
// what the next start does (DesktopHosting init → restoreStale), then the value read back.
// Diagnostics: numbers and booleans only.
func treeCPU(_ root: pid_t) -> UInt64 {
    var info = mach_timebase_info(); mach_timebase_info(&info)
    var pids: [pid_t] = [root], i = 0
    while i < pids.count {
        var kids = [pid_t](repeating: 0, count: 512)
        let n = proc_listchildpids(pids[i], &kids, Int32(kids.count * MemoryLayout<pid_t>.size))
        if n > 0 { pids += kids.prefix(Int(n)).filter { $0 > 0 } }
        i += 1
    }
    var total: UInt64 = 0
    for pid in pids {
        var usage = rusage_info_v2()
        let ok = withUnsafeMutablePointer(to: &usage) { $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V2, $0) } }
        if ok == 0 { total += (usage.ri_user_time + usage.ri_system_time) * UInt64(info.numer) / UInt64(info.denom) }
    }
    return total   // ns
}
func readEnhancedValue(_ pid: pid_t) -> String {
    var v: CFTypeRef?
    let app = AXUIElementCreateApplication(pid)
    AXUIElementSetMessagingTimeout(app, 0.5)
    AXUIElementCopyAttributeValue(app, "AXEnhancedUserInterface" as CFString, &v)
    return (v as? Bool).map { "\($0)" } ?? "-"
}
if let pidText = value("--enhanced-cost"), let pid = pid_t(pidText) {
    _ = NSApplication.shared
    guard let window = DesktopWindows.list().first(where: { $0.pid == pid }) else { print("no window of \(pid)"); exit(1) }
    print("accessibility=\(AXIsProcessTrusted()) chromium=\(DesktopFocus.isChromium(pid: pid, bundleID: window.bundleID)) enhanced_before=\(readEnhancedValue(pid))")
    // Build 104: no journal, no enhancement (Codex b104 r1 #6); without --state a temp one.
    let dir = value("--state") ?? NSTemporaryDirectory() + "kite-enhanced-\(getpid())"
    DesktopFocus.recordPath = dir + "/desktop/enhanced.json"; try? FileManager.default.createDirectory(atPath: dir + "/desktop", withIntermediateDirectories: true)
    if args.contains("--kill-while-on") {
        DesktopFocus.watchBegan(pid: pid, bundleID: window.bundleID)
        print("exposure=\(DesktopFocus.exposure(pid: pid).rawValue) enhanced=\(readEnhancedValue(pid)) recorded=\(DesktopFocus.recordPath.map { FileManager.default.fileExists(atPath: $0) } ?? false)")
        kill(getpid(), SIGKILL)
    }
    let seconds = Double(value("--seconds") ?? "20") ?? 20
    func sample() -> Double {
        let t0 = treeCPU(pid); let w0 = DispatchTime.now().uptimeNanoseconds
        usleep(useconds_t(seconds * 1_000_000))
        return Double(treeCPU(pid) - t0) / Double(DispatchTime.now().uptimeNanoseconds - w0) * 100
    }
    let off = sample()
    DesktopFocus.watchBegan(pid: pid, bundleID: window.bundleID)
    print("exposure=\(DesktopFocus.exposure(pid: pid).rawValue) enhanced=\(readEnhancedValue(pid))")
    usleep(2_000_000)
    let on = sample()
    DesktopFocus.watchEnded(pid: pid)
    usleep(300_000)
    print(String(format: "ENHANCED cost: cpu off %.1f%% on %.1f%% (of one core, the process and its children, %.0f s each) enhanced_after_end=%@", off, on, seconds, readEnhancedValue(pid)))
    exit(0)
}
if let dir = value("--enhanced-restore"), let pidText = value("--pid"), let pid = pid_t(pidText) {
    _ = NSApplication.shared
    print("enhanced_before_restore=\(readEnhancedValue(pid))")
    let hosting = DesktopHosting(stateDirectory: dir, environment: SystemDesktopEnvironment())
    print("restored_stale=\(hosting.restoredStale) enhanced_after_restore=\(readEnhancedValue(pid)) record_left=\(FileManager.default.fileExists(atPath: dir + "/desktop/enhanced.json"))")
    exit(0)
}

// `--list-windows`: the window inventory the phone would be offered (DesktopInventory, build 98),
// metadata only (ids, bundle ids, sizes, states; never titles), then quit. Diagnostics.
if args.contains("--list-windows") {
    print("accessibility=\(AXIsProcessTrusted()) screen_recording=\(CGPreflightScreenCaptureAccess())")
    for w in DesktopWindows.list() {
        print("\(w.id) \(w.bundleID ?? "-") \(Int(w.frame.width))x\(Int(w.frame.height)) on_screen=\(w.onScreen) minimized=\(w.minimized.map { "\($0)" } ?? "-") titled=\(!(w.title ?? "").isEmpty)")
    }
    exit(0)
}

let app = NSApplication.shared
app.setActivationPolicy(.regular)
let delegate = DevHost()
app.delegate = delegate
// SIGTERM (run_checks.sh's pkill) and SIGINT (Ctrl-C in a terminal) quit through
// applicationWillTerminate, which removes the socket and the marker this run created.
var quitSignals: [DispatchSourceSignal] = []
for sig in [SIGTERM, SIGINT] {
    signal(sig, SIG_IGN)
    let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
    source.setEventHandler { NSApp.terminate(nil) }
    source.resume()
    quitSignals.append(source)
}
app.run()
