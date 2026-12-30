// Remote unlock feasibility spike (docs/DESKTOP.md §7, P3). DEV ONLY, hidden flag `--lock-probe DIR`.
// Answers: with the dev host's grants, can a process in the user's GUI session wake the display,
// see the lock screen, and get one keystroke into its password field?
//
// Hard limits, enforced in code below:
//   - never posts Return / Enter (no key code 36 or 76 exists in this file), so nothing can be submitted;
//   - at most 3 character probes, one character each, each followed at once by a Delete posted the
//     same way; 3 more Deletes at the HID tap only when a probe's evidence leaves doubt;
//   - posts nothing unless the session reports the screen locked right before each probe (never
//     types into the user's windows);
//   - never reads a password, never types anything but the letter "a" and Delete.
// Writes counts, roles, lengths, hashes and luminance only; one downscaled screenshot (lock screen:
// wallpaper, clock, account name) to DIR/lockscreen.png.
import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import IOKit.pwr_mgt
import ScreenCaptureKit

enum LockProbe {
    static func log(_ s: String) { print("LOCKPROBE " + s) }

    static func session() -> [String: Any] { (CGSessionCopyCurrentDictionary() as? [String: Any]) ?? [:] }
    static var locked: Bool { (session()["CGSSessionScreenIsLocked"] as? NSNumber)?.boolValue == true }

    static func state(_ tag: String) {
        let s = session()
        let keys = ["CGSSessionScreenIsLocked", "kCGSSessionOnConsoleKey", "kCGSessionLoginDoneKey", "CGSSessionScreenLockedTime"]
        let parts = keys.map { "\($0)=\(s[$0].map { "\($0)" } ?? "nil")" }
        log("[\(tag)] session " + parts.joined(separator: " "))
        log("[\(tag)] display main=\(CGMainDisplayID()) asleep=\(CGDisplayIsAsleep(CGMainDisplayID()) != 0) shieldingLevel=\(CGShieldingWindowLevel())")
        let list = (CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]]) ?? []
        // Owner, layer, bounds only; no titles or content.
        let high = list.filter { ($0[kCGWindowLayer as String] as? Int ?? 0) >= 25 }
        log("[\(tag)] on-screen windows=\(list.count), at layer>=25: \(high.count)")
        for w in high.prefix(20) {
            let owner = w[kCGWindowOwnerName as String] as? String ?? "?"
            let layer = w[kCGWindowLayer as String] as? Int ?? 0
            let b = w[kCGWindowBounds as String] as? [String: Any] ?? [:]
            log("[\(tag)]   owner=\(owner) layer=\(layer) bounds=\(b["X"] ?? 0),\(b["Y"] ?? 0) \(b["Width"] ?? 0)x\(b["Height"] ?? 0)")
        }
    }

    /// The system-wide focused element: role, subrole, value length, frame.
    static func focus(_ tag: String) -> CGRect? {
        let system = AXUIElementCreateSystemWide()
        var ref: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(system, kAXFocusedUIElementAttribute as CFString, &ref)
        guard err == .success, let el = ref, CFGetTypeID(el) == AXUIElementGetTypeID() else {
            log("[\(tag)] AX focused element: none (error \(err.rawValue))"); return nil
        }
        let e = el as! AXUIElement
        func str(_ a: String) -> String? { var v: CFTypeRef?; return AXUIElementCopyAttributeValue(e, a as CFString, &v) == .success ? v as? String : nil }
        var pid: pid_t = 0; AXUIElementGetPid(e, &pid)
        let owner = NSRunningApplication(processIdentifier: pid)?.localizedName ?? "pid \(pid)"
        var v: CFTypeRef?
        let valueErr = AXUIElementCopyAttributeValue(e, kAXValueAttribute as CFString, &v)
        let valueLen = (v as? String)?.count
        var n: CFTypeRef?
        let countErr = AXUIElementCopyAttributeValue(e, kAXNumberOfCharactersAttribute as CFString, &n)
        var frame: CGRect?
        var p: CFTypeRef?, sz: CFTypeRef?
        if AXUIElementCopyAttributeValue(e, kAXPositionAttribute as CFString, &p) == .success,
           AXUIElementCopyAttributeValue(e, kAXSizeAttribute as CFString, &sz) == .success {
            var pt = CGPoint.zero, size = CGSize.zero
            AXValueGetValue(p as! AXValue, .cgPoint, &pt); AXValueGetValue(sz as! AXValue, .cgSize, &size)
            frame = CGRect(origin: pt, size: size)
        }
        log("[\(tag)] AX focused owner=\(owner) role=\(str(kAXRoleAttribute) ?? "nil") subrole=\(str(kAXSubroleAttribute) ?? "nil") " +
            "valueLength=\(valueLen.map(String.init) ?? "n/a(err \(valueErr.rawValue))") numberOfCharacters=\((n as? Int).map(String.init) ?? "n/a(err \(countErr.rawValue))") " +
            "frame=\(frame.map { "\(Int($0.minX)),\(Int($0.minY)) \(Int($0.width))x\(Int($0.height))" } ?? "nil")")
        return frame
    }

    struct Shot { let mean: Double; let hash: UInt64; let region: UInt64?; let image: CGImage }

    static func gray(_ image: CGImage, _ w: Int, _ h: Int) -> [UInt8] {
        var px = [UInt8](repeating: 0, count: w * h)
        let ctx = CGContext(data: &px, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w, space: CGColorSpaceCreateDeviceGray(),
                            bitmapInfo: CGImageAlphaInfo.none.rawValue)!
        ctx.interpolationQuality = .medium
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return px
    }
    static func fnv(_ b: [UInt8]) -> UInt64 { b.reduce(14695981039346656037) { ($0 ^ UInt64($1)) &* 1099511628211 } }

    /// The main display through ScreenCaptureKit; `region` (points, top-left origin) hashed apart.
    static func capture(_ tag: String, region: CGRect?) async -> Shot? {
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            guard let display = content.displays.first(where: { $0.displayID == CGMainDisplayID() }) ?? content.displays.first else {
                log("[\(tag)] SCK: no display"); return nil
            }
            let lw = content.windows.filter { $0.owningApplication?.bundleIdentifier == "com.apple.loginwindow" }
            log("[\(tag)] SCK shareable: displays=\(content.displays.count) windows=\(content.windows.count) loginwindow windows=\(lw.count) " +
                lw.map { "[layer \($0.windowLayer) \(Int($0.frame.width))x\(Int($0.frame.height)) onScreen=\($0.isOnScreen)]" }.joined())
            let config = SCStreamConfiguration()
            let scale = CGFloat(CGDisplayPixelsWide(display.displayID)) / CGFloat(max(display.width, 1))
            config.width = Int(CGFloat(display.width) * scale); config.height = Int(CGFloat(display.height) * scale)
            config.showsCursor = false
            let image = try await SCScreenshotManager.captureImage(contentFilter: SCContentFilter(display: display, excludingWindows: []), configuration: config)
            let small = gray(image, 64, 40)
            let mean = Double(small.reduce(0) { $0 + Int($1) }) / Double(small.count)
            var regionHash: UInt64?
            if let r = region {
                let k = CGFloat(image.width) / CGFloat(display.width)
                let crop = CGRect(x: r.minX * k, y: r.minY * k, width: r.width * k, height: r.height * k).integral
                if let c = image.cropping(to: crop) { regionHash = fnv(gray(c, 96, 16)) }
            }
            log("[\(tag)] SCK display \(image.width)x\(image.height) meanLuma=\(String(format: "%.1f", mean)) hash=\(String(fnv(small), radix: 16)) " +
                "regionHash=\(regionHash.map { String($0, radix: 16) } ?? "n/a")")
            // The loginwindow window alone, when SCK lists one.
            if let w = lw.first(where: { $0.isOnScreen && $0.frame.width > 200 }) {
                let wc = SCStreamConfiguration(); wc.width = 320; wc.height = Int(320 * w.frame.height / max(w.frame.width, 1))
                if let wi = try? await SCScreenshotManager.captureImage(contentFilter: SCContentFilter(desktopIndependentWindow: w), configuration: wc) {
                    let g = gray(wi, 64, 40)
                    log("[\(tag)] SCK loginwindow window meanLuma=\(String(format: "%.1f", Double(g.reduce(0) { $0 + Int($1) }) / Double(g.count))) hash=\(String(fnv(g), radix: 16))")
                } else { log("[\(tag)] SCK loginwindow window: capture refused") }
            }
            return Shot(mean: mean, hash: fnv(small), region: regionHash, image: image)
        } catch {
            log("[\(tag)] SCK error: \(error)")
            return nil
        }
    }

    static func save(_ image: CGImage, _ path: String) {
        let w = 640, h = Int(640 * Double(image.height) / Double(image.width))
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        guard let small = ctx.makeImage() else { return }
        let rep = NSBitmapImageRep(cgImage: small)
        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
        log("saved downscaled screenshot \(path) (\(w)x\(h))")
    }

    enum Method: String { case hidKey = "HID tap, key code", sessionKey = "session tap, key code", hidUnicode = "HID tap, unicode string" }
    static let keyA: CGKeyCode = 0, keyDelete: CGKeyCode = 51

    static func post(_ code: CGKeyCode, unicode: String?, tap: CGEventTapLocation) -> Bool {
        precondition(code == keyA || code == keyDelete, "only a and Delete")
        let source = CGEventSource(stateID: .hidSystemState)
        guard let d = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: true),
              let u = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: false) else { return false }
        if let unicode {
            precondition(unicode == "a")
            var chars = Array(unicode.utf16)
            d.keyboardSetUnicodeString(stringLength: chars.count, unicodeString: &chars)
            u.keyboardSetUnicodeString(stringLength: chars.count, unicodeString: &chars)
        }
        d.post(tap: tap); usleep(30_000); u.post(tap: tap)
        return true
    }

    static func run(out: String) async {
        try? FileManager.default.createDirectory(atPath: out, withIntermediateDirectories: true)
        log("macOS \(ProcessInfo.processInfo.operatingSystemVersionString)")
        let sr = CGPreflightScreenCaptureAccess(), ax = AXIsProcessTrusted(), pe = CGPreflightPostEventAccess()
        log("grants screen_recording=\(sr) accessibility=\(ax) post_events=\(pe)")
        guard sr, ax, pe else { log("STOP: a grant is missing; nothing posted"); return }

        // 1. State.
        state("1-before")
        _ = focus("1-before")
        guard locked else { log("STOP: the screen is not locked; nothing is posted (would type into the user's windows)"); return }

        // 2. Wake.
        var assertion: IOPMAssertionID = 0
        let r = IOPMAssertionDeclareUserActivity("Kitestring lock probe" as CFString, kIOPMUserActiveLocal, &assertion)
        log("[2-wake] IOPMAssertionDeclareUserActivity result=\(r) (0 = success)")
        try? await Task.sleep(for: .seconds(2.5))
        state("2-after-wake")
        var shiftUsed = false
        if CGDisplayIsAsleep(CGMainDisplayID()) != 0 {
            // A harmless modifier: Shift down/up (key code 56), no character.
            let s = CGEventSource(stateID: .hidSystemState)
            if let d = CGEvent(keyboardEventSource: s, virtualKey: 56, keyDown: true), let u = CGEvent(keyboardEventSource: s, virtualKey: 56, keyDown: false) {
                d.flags = .maskShift; d.post(tap: .cghidEventTap); usleep(30_000); u.flags = []; u.post(tap: .cghidEventTap)
                shiftUsed = true
            }
            try? await Task.sleep(for: .seconds(2.5))
            state("2-after-shift")
        }
        log("[2-wake] shift wake used=\(shiftUsed) asleep now=\(CGDisplayIsAsleep(CGMainDisplayID()) != 0)")

        // 3. See it.
        let field = focus("3-see")
        guard let base = await capture("3-see", region: field) else {
            log("[3-see] no capture; the key probes still run, judged by AX alone")
            await probes(field: field, base: nil)
            return
        }
        save(base.image, out + "/lockscreen.png")
        try? await Task.sleep(for: .seconds(1.5))
        if let again = await capture("3-see-again", region: field) {
            log("[3-see] changes over time: hash \(again.hash != base.hash ? "changed" : "same"), meanLuma \(String(format: "%.1f → %.1f", base.mean, again.mean))")
        }
        await probes(field: field, base: base)
        IOPMAssertionRelease(assertion)
    }

    static func probes(field: CGRect?, base: Shot?) async {
        var charProbes = 0, doubt = false
        // `--lock-probe-only-hid-key`: the second run, one probe by HID key code on a field already
        // shown (in the first run that key only revealed the field). Shift (no character) reveals it.
        let onlyHID = CommandLine.arguments.contains("--lock-probe-only-hid-key")
        if onlyHID, locked {
            let s = CGEventSource(stateID: .hidSystemState)
            if let d = CGEvent(keyboardEventSource: s, virtualKey: 56, keyDown: true), let u = CGEvent(keyboardEventSource: s, virtualKey: 56, keyDown: false) {
                d.flags = .maskShift; d.post(tap: .cghidEventTap); usleep(30_000); u.flags = []; u.post(tap: .cghidEventTap)
                log("[4] Shift down/up posted at the HID tap to reveal the field")
            }
            try? await Task.sleep(for: .seconds(1.5))
        }
        for method in onlyHID ? [Method.hidKey] : [Method.hidKey, .sessionKey, .hidUnicode] {
            guard locked else { log("[4] STOP before \(method.rawValue): screen no longer locked; nothing more is posted"); break }
            guard charProbes < 3 else { break }
            let tap: CGEventTapLocation = method == .sessionKey ? .cgSessionEventTap : .cghidEventTap
            let unicode: String? = method == .hidUnicode ? "a" : nil
            let before = await capture("4 \(method.rawValue) before", region: field)
            _ = focus("4 \(method.rawValue) before")
            _ = post(keyA, unicode: unicode, tap: tap); charProbes += 1
            try? await Task.sleep(for: .seconds(1.2))
            let typed = await capture("4 \(method.rawValue) after a", region: field)
            _ = focus("4 \(method.rawValue) after a")
            _ = post(keyDelete, unicode: nil, tap: tap)
            try? await Task.sleep(for: .seconds(1.2))
            let deleted = await capture("4 \(method.rawValue) after Delete", region: field)
            _ = focus("4 \(method.rawValue) after Delete")
            func h(_ s: Shot?) -> String { s.map { String($0.region ?? $0.hash, radix: 16) } ?? "n/a" }
            log("[4] \(method.rawValue): region/frame hash before=\(h(before)) afterA=\(h(typed)) afterDelete=\(h(deleted)) " +
                "→ a changed it: \(h(before) != h(typed)), Delete restored it: \(h(before) == h(deleted))")
            if h(before) != h(deleted) || before == nil || deleted == nil { doubt = true }
        }
        // Cleanup when any probe left doubt: three more Deletes at the HID tap (harmless on an
        // empty field), only while locked.
        if doubt && locked {
            for _ in 0..<3 { _ = post(keyDelete, unicode: nil, tap: .cghidEventTap); usleep(150_000) }
            try? await Task.sleep(for: .seconds(1))
            _ = focus("5-final")
            _ = await capture("5-final", region: field)
            log("[5] cleanup: 3 extra Deletes at the HID tap")
        } else { log("[5] cleanup Deletes: none (doubt=\(doubt), locked=\(locked))") }
        log("[5] character probes posted=\(charProbes) (each followed by its Delete); Return/Enter posted=0")
        state("5-final")
        log("DONE")
    }
}
