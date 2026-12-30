import AppKit
import Carbon
import CoreGraphics
import Foundation

/// Build 107 (R1-B): one character as a real key press on the Mac's keyboard layout: its virtual
/// key code and the Shift / Option it needs.
public struct DesktopKeyStroke: Equatable, Sendable {
    public let code: CGKeyCode
    public let shift: Bool
    public let option: Bool
    /// Command held (⌘V of a remote client's paste); never set for a typed character.
    public let command: Bool
    /// The character it types (set on the key events as their Unicode string too; empty for a shortcut).
    public let character: String
    public init(code: CGKeyCode, shift: Bool = false, option: Bool = false, command: Bool = false, character: String) {
        self.code = code; self.shift = shift; self.option = option; self.command = command; self.character = character
    }
}

/// Build 107 (R1-B): the reverse of a keyboard layout — which key (and Shift / Option) types each
/// character — for remote-desktop clients, which forward key codes and modifier state to the other
/// computer and ignore a key event's Unicode string. Built from the layout's `uchr` data with
/// UCKeyTranslate: every key 0…127 without modifiers, with Shift, with Option, with both; the first
/// way found for a character wins in that order (no modifier before Shift before Option), keypad
/// keys are left out (the top row types the same digits), and dead keys (Option-E, then a letter)
/// are left out: they type nothing on their own. Return, Tab and Space are fixed keys. A
/// character with no key here (Chinese, emoji, an accent that needs a dead key) has no stroke:
/// the session pastes it instead.
public struct DesktopKeyLayout: Sendable {
    /// Astra r11: secure keyboard entry is on (Carbon `IsSecureEventInputEnabled`).
    public static func secureInputOn() -> Bool { IsSecureEventInputEnabled() }

    public let id: String
    private let strokes: [String: DesktopKeyStroke]
    /// Astra r1 #17: the key that is ⌘V on this layout, from its Command layer (Dvorak – QWERTY ⌘
    /// types Dvorak but its shortcuts are QWERTY's); nil when none: nothing is pasted then.
    public let pasteKey: CGKeyCode?
    /// Astra r6 (P1): the key that is ⌘C on this layout (the same Command layer); nil when none.
    public let copyKey: CGKeyCode?
    /// Astra r7 (P1): the key that is ⌘X (the same Command layer).
    public let cutKey: CGKeyCode?
    /// Whether `pasteKey` and `copyKey` were read from the layout's Command layer (the phone's
    /// explicit copy and paste use them only then; otherwise the ANSI positions).
    public let commandLayer: Bool

    private init(id: String, strokes: [String: DesktopKeyStroke], exactPaste: CGKeyCode?, exactCopy: CGKeyCode?, exactCut: CGKeyCode?) {
        self.id = id; self.strokes = strokes; self.pasteKey = exactPaste; self.copyKey = exactCopy; self.cutKey = exactCut; self.commandLayer = true
    }

    public init(id: String, strokes: [String: DesktopKeyStroke], pasteKey: CGKeyCode? = nil, copyKey: CGKeyCode? = nil) {
        self.id = id; self.strokes = strokes
        self.pasteKey = pasteKey ?? strokes["v"].flatMap { !$0.shift && !$0.option ? $0.code : nil }
        self.copyKey = copyKey ?? strokes["c"].flatMap { !$0.shift && !$0.option ? $0.code : nil }
        self.cutKey = strokes["x"].flatMap { !$0.shift && !$0.option ? $0.code : nil }
        self.commandLayer = false
    }

    public var count: Int { strokes.count }

    public func stroke(for character: Character) -> DesktopKeyStroke? {
        switch character {
        case "\n", "\r", "\r\n": return DesktopKeyStroke(code: 36, character: "\r")
        case "\t": return DesktopKeyStroke(code: 48, character: "\t")
        default: return strokes[String(character)]
        }
    }

    /// Keypad keys (Carbon kVK_ANSI_Keypad*): never chosen for a character.
    static let keypad: Set<UInt16> = [65, 67, 69, 71, 75, 76, 78, 81, 82, 83, 84, 85, 86, 87, 88, 89, 91, 92]

    /// The modifier combinations tried, in order of preference: (Shift, Option).
    static let levels: [(shift: Bool, option: Bool)] = [(false, false), (true, false), (false, true), (true, true)]

    /// The reverse map from a translate function: (key code, Shift, Option) → (what it types, whether
    /// it is a dead key). Pure (tests feed it a made-up layout).
    /// `command`: what a key types with Command held (the layout's Command layer), for `pasteKey`;
    /// nil: the plain `v` key, when it needs no modifier.
    public static func build(id: String, translate: (UInt16, Bool, Bool) -> (text: String?, dead: Bool),
                             command: ((UInt16) -> String?)? = nil) -> DesktopKeyLayout {
        var map: [String: DesktopKeyStroke] = [:]
        for level in levels {
            for code in UInt16(0)..<128 where !keypad.contains(code) {
                let (text, dead) = translate(code, level.shift, level.option)
                guard !dead, let text, text.count == 1, let scalar = text.unicodeScalars.first else { continue }
                // Control characters (Return, Tab, Escape, Delete, arrows' private-use codes) are not text.
                if scalar.value < 0x20 || scalar.value == 0x7f || (0xF700...0xF8FF).contains(scalar.value) { continue }
                if map[text] == nil { map[text] = DesktopKeyStroke(code: CGKeyCode(code), shift: level.shift, option: level.option, character: text) }
            }
        }
        map[" "] = DesktopKeyStroke(code: 49, character: " ")
        if let command {
            func key(_ letter: String) -> CGKeyCode? {
                (UInt16(0)..<128).first { !keypad.contains($0) && command($0)?.lowercased() == letter }.map { CGKeyCode($0) }
            }
            return DesktopKeyLayout(id: id, strokes: map, exactPaste: key("v"), exactCopy: key("c"), exactCut: key("x"))
        }
        return DesktopKeyLayout(id: id, strokes: map)
    }

    /// UCKeyTranslate over one layout's `uchr` data.
    /// UCKeyTranslate over one layout's `uchr` data (a copy: pure, any thread).
    public static func build(id: String, uchr data: Data, keyboardType: UInt32) -> DesktopKeyLayout {
        data.withUnsafeBytes { raw -> DesktopKeyLayout in
            guard let base = raw.baseAddress else { return DesktopKeyLayout(id: id, strokes: [:]) }
            let layout = base.assumingMemoryBound(to: UCKeyboardLayout.self)
            func translate(_ code: UInt16, _ modifiers: UInt32) -> (text: String?, dead: Bool) {
                var dead: UInt32 = 0, length = 0
                var chars = [UniChar](repeating: 0, count: 8)
                let status = UCKeyTranslate(layout, code, UInt16(kUCKeyActionDown), modifiers, keyboardType, 0, &dead, chars.count, &length, &chars)
                guard status == noErr else { return (nil, false) }
                if dead != 0 { return (nil, true) }
                return (length > 0 ? String(utf16CodeUnits: chars, count: length) : nil, false)
            }
            return build(id: id, translate: { code, shift, option in
                var modifiers: UInt32 = 0
                if shift { modifiers |= UInt32(shiftKey >> 8) }
                if option { modifiers |= UInt32(optionKey >> 8) }
                return translate(code, modifiers)
            }, command: { code in
                let r = translate(code, UInt32(cmdKey >> 8))
                return r.dead ? nil : r.text
            })
        }
    }

    /// What the Text Input Sources APIs give for the current layout (read on the main thread).
    struct Source: Sendable { let id: String; let data: Data; let keyboardType: UInt32 }

    private static let cacheLock = NSLock()
    nonisolated(unsafe) private static var cache: (layout: DesktopKeyLayout, at: UInt64, gen: Int, seq: Int)?
    nonisolated(unsafe) private static var readSeq = 0
    /// Astra r15 #4: the system's own invalidations only (a read begun before one is never published);
    /// `gen` also moves when a published read finds another layout (keys resolved before are refused).
    nonisolated(unsafe) private static var epoch = 0
    /// A layout read this recently is used as it is (no hop to the main thread).
    public static var freshFor: UInt64 = 1_000_000
    /// Astra r12 #3: bumped on every input-source change (the system's notification, or a read
    /// finding another layout); the cache is dropped with it. A key classified or resolved under
    /// one generation is posted only if it is still the current one.
    nonisolated(unsafe) private static var gen = 0
    nonisolated(unsafe) private static var newestID: String?   // Astra r19: the newest sample's layout
    nonisolated(unsafe) private static var observing = false
    public static var generation: Int {
        startObserving()
        return cacheLock.withLock { gen }
    }
    public static func startObserving() {
        guard cacheLock.withLock({ () -> Bool in if observing { return false }; observing = true; return true }) else { return }
        let name = Notification.Name(kTISNotifySelectedKeyboardInputSourceChanged as String)
        DispatchQueue.main.async {
            _ = DistributedNotificationCenter.default().addObserver(forName: name, object: nil, queue: nil) { _ in
                DesktopKeyLayout.cacheLock.withLock { DesktopKeyLayout.gen += 1; DesktopKeyLayout.epoch += 1; DesktopKeyLayout.cache = nil }
            }
        }
    }

    /// The Mac's current keyboard layout (the layout under an input method such as Pinyin: the
    /// ASCII-capable one); nil when none can be read. Astra r1 #3: the Text Input Sources APIs
    /// are called on the main thread only (their header requires it of UI apps): from another
    /// thread this waits for the main thread at most `mainWait` seconds, never synchronously
    /// (the main thread may itself be waiting for the caller's queue), and then uses the last
    /// layout read (or none). The reverse map is built on the caller's thread, once per layout.
    public static func current(mainWait: Double = 0.15) -> DesktopKeyLayout? {
        startObserving()
        // Astra r13 #2: a cached layout counts only under the generation it was read in; a read
        // that began before an input-source change is never published after it.
        let (cachedAny, startGen, startEpoch) = cacheLock.withLock { (cache, gen, epoch) }
        let cached = cachedAny.flatMap { $0.gen == startGen ? $0 : nil }
        if let cached, desktopHostMicros() &- cached.at < freshFor { return cached.layout }
        // Astra r14 #2: every source read is numbered on the main thread as it is taken (reads are
        // serial there). Astra r16 #1: a read whose caller stopped waiting is still published (in
        // the background), so an observation once made is never lost; exactly one side publishes.
        let box = ReadBox()
        let read = {
            let source = readSource()
            let later = cacheLock.withLock { () -> Bool in
                readSeq += 1; box.seq = readSeq; box.source = source; box.done = true; newestID = source?.id
                // Astra r17 #1: a sample of another layout than the cached one invalidates it at once
                // (and every key resolved under it): nothing uses the old mapping while the new one builds.
                if let source, let c = cache, c.layout.id != source.id { gen += 1; cache = nil }
                return box.abandoned
            }
            if later { DispatchQueue.global(qos: DesktopQoS.control.qosClass).async { _ = publish(box, startEpoch: startEpoch, cached: cached?.layout) } }
        }
        if Thread.isMainThread { read() } else {
            let done = DispatchSemaphore(value: 0)
            DispatchQueue.main.async { read(); done.signal() }
            if done.wait(timeout: .now() + mainWait) != .success {
                let finished = cacheLock.withLock { () -> Bool in if box.done { return true }; box.abandoned = true; return false }
                // Not read in time: only a layout still valid for the generation as it is now.
                if !finished { return currentCached() }
            }
        }
        return publish(box, startEpoch: startEpoch, cached: cached?.layout)
    }

    private final class ReadBox: @unchecked Sendable { var source: Source?; var seq = 0; var done = false; var abandoned = false }

    /// The read in `box` built (reusing `cached` for the same layout) and settled against the live cache.
    private static func publish(_ box: ReadBox, startEpoch: Int, cached: DesktopKeyLayout?) -> DesktopKeyLayout? {
        guard let source = box.source else { return nil }
        let layout = cached.flatMap { $0.id == source.id ? $0 : nil }
            ?? build(id: source.id, uchr: source.data, keyboardType: source.keyboardType)
        return cacheLock.withLock { () -> DesktopKeyLayout? in
            switch publication(liveEpoch: epoch, startEpoch: startEpoch, cached: cache.map { ($0.seq, $0.layout.id) }, seq: box.seq, newest: readSeq, id: layout.id, newestID: newestID) {
            case .refuse: return nil
            case .keepCached: return cache?.layout
            case .publish(let bump):
                if bump { gen += 1 }
                cache = (layout, desktopHostMicros(), gen, box.seq)
                return layout
            }
        }
    }

    public enum Publication: Equatable { case refuse, keepCached, publish(bump: Bool) }
    /// Astra r13–r16 #2: what a finished read does with the live cache (pure, for the tests).
    /// The system invalidated the layout while the read was under way (`epoch`): neither published
    /// nor used. A newer source read was taken meanwhile (`newest`): this one is old news — the cache
    /// stands if it is that newest read, otherwise nothing is used until the newest is published.
    /// Otherwise published; another layout than the live cache's advances the generation, so keys
    /// resolved under the old one are refused.
    /// Astra r19 (P1 #3): an older read that sampled the same layout as the newest sample is that
    /// layout (two streams reading at once on an unchanged layout are never refused).
    public static func publication(liveEpoch: Int, startEpoch: Int, cached: (seq: Int, id: String)?, seq: Int, newest: Int, id: String, newestID: String? = nil) -> Publication {
        guard liveEpoch == startEpoch else { return .refuse }
        if seq < newest {
            if cached?.seq == newest { return .keepCached }
            if newestID == id { return .publish(bump: cached.map { $0.id != id } ?? false) }
            return .refuse
        }
        return .publish(bump: cached.map { $0.id != id } ?? false)
    }

    /// The cached layout if it belongs to the current generation.
    private static func currentCached() -> DesktopKeyLayout? {
        cacheLock.withLock { cache.flatMap { $0.gen == gen ? $0.layout : nil } }
    }

    /// Main thread only.
    private static func readSource() -> Source? {
        func source() -> TISInputSource? {
            if let s = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(), uchr(s) != nil { return s }
            return TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue()
        }
        guard let s = source(), let data = uchr(s) else { return nil }
        let id = (TISGetInputSourceProperty(s, kTISPropertyInputSourceID).map { Unmanaged<CFString>.fromOpaque($0).takeUnretainedValue() as String }) ?? "?"
        return Source(id: id, data: data, keyboardType: UInt32(LMGetKbdType()))
    }

    /// The layout data copied (it belongs to the input source).
    private static func uchr(_ s: TISInputSource) -> Data? {
        guard let p = TISGetInputSourceProperty(s, kTISPropertyUnicodeKeyLayoutData) else { return nil }
        let d = Unmanaged<CFData>.fromOpaque(p).takeUnretainedValue() as Data
        return Data(d)
    }

    /// A named installed layout (tests: "com.apple.keylayout.US"; main thread); nil when not installed.
    public static func named(_ inputSourceID: String) -> DesktopKeyLayout? {
        let filter = [kTISPropertyInputSourceID as String: inputSourceID] as CFDictionary
        guard let list = TISCreateInputSourceList(filter, true)?.takeRetainedValue() as? [TISInputSource], let s = list.first,
              let data = uchr(s) else { return nil }
        return build(id: inputSourceID, uchr: data, keyboardType: UInt32(LMGetKbdType()))
    }
}

/// Build 107 (R1-C): the shape of the Mac's cursor right after a click, a hint where AX says
/// nothing (another computer's screen in a remote-desktop client, which shows that computer's
/// cursor; an app without AX). An I-beam means the click is over text.
public enum DesktopCursorShape: String, Sendable {
    case iBeam = "ibeam", arrow, other, unknown

    /// Size and hot spot (points) of the system's I-beams and arrow, read once.
    public struct Metrics: Equatable, Sendable {
        public let size: CGSize
        public let hotSpot: CGPoint
        public init(size: CGSize, hotSpot: CGPoint) { self.size = size; self.hotSpot = hotSpot }
    }
    nonisolated(unsafe) private static var known: (ibeams: [Metrics], arrow: Metrics)?
    private static let knownLock = NSLock()

    /// The class of a cursor by its size and hot spot: an exact match of one of the system's
    /// I-beams (horizontal or vertical text), or of the arrow; otherwise `other`. Pure.
    public static func classify(_ m: Metrics, ibeams: [Metrics], arrow: Metrics) -> DesktopCursorShape {
        func near(_ a: Metrics, _ b: Metrics) -> Bool {
            abs(a.size.width - b.size.width) <= 0.5 && abs(a.size.height - b.size.height) <= 0.5
                && abs(a.hotSpot.x - b.hotSpot.x) <= 0.5 && abs(a.hotSpot.y - b.hotSpot.y) <= 0.5
        }
        guard m.size.width > 0, m.size.height > 0 else { return .unknown }
        if ibeams.contains(where: { near(m, $0) }) { return .iBeam }
        if near(m, arrow) { return .arrow }
        return .other
    }

    /// The cursor the Mac shows now (`NSCursor.currentSystem`, any app's), classified. AppKit is
    /// asked on the main thread; from another thread this waits for it at most `mainWait` seconds
    /// (a busy main thread: `unknown`, never a stall of the caller's queue).
    public static func current(mainWait: Double = 0.1) -> DesktopCursorShape {
        guard !Thread.isMainThread else { return readOnMain() }
        final class Box: @unchecked Sendable { var shape = DesktopCursorShape.unknown }
        let box = Box(), done = DispatchSemaphore(value: 0)
        DispatchQueue.main.async { box.shape = readOnMain(); done.signal() }
        return done.wait(timeout: .now() + mainWait) == .success ? box.shape : .unknown
    }

    nonisolated(unsafe) private static var lastImage: (key: Int, image: DesktopCursorImage)?
    /// 0.28.0: the current cursor as a picture (main thread; the last one is kept, so an unchanged
    /// cursor costs a hash of a few KB).
    public static func image() -> DesktopCursorImage? {
        guard let c = NSCursor.currentSystem else { return nil }
        let size = c.image.size, hot = c.hotSpot
        guard size.width > 0, size.height > 0, max(size.width, size.height) <= DesktopCursorImage.maxPoints else { return nil }
        // The sharpest representation there is, at most three pixels a point.
        let reps = c.image.representations.filter { Double($0.pixelsWide) <= size.width * 3 + 1 }
        guard let rep = (reps.isEmpty ? c.image.representations : reps).max(by: { $0.pixelsWide < $1.pixelsWide }),
              let cg = (rep as? NSBitmapImageRep)?.cgImage ?? c.image.cgImage(forProposedRect: nil, context: nil, hints: nil),
              let pixels = cg.dataProvider?.data as Data? else { return nil }
        var hasher = Hasher()
        hasher.combine(pixels); hasher.combine(cg.width); hasher.combine(size.width); hasher.combine(hot.x); hasher.combine(hot.y)
        let key = hasher.finalize()
        if let last = lastImage, last.key == key { return last.image }
        guard let png = NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:]), png.count <= DesktopCursorImage.maxBytes else { return nil }
        let image = DesktopCursorImage(id: String(UInt(bitPattern: key), radix: 36), png: png, width: size.width, height: size.height, hotX: hot.x, hotY: hot.y)
        lastImage = (key, image)
        return image
    }

    private static func readOnMain() -> DesktopCursorShape {
        let reference = knownLock.withLock { () -> (ibeams: [Metrics], arrow: Metrics) in
            if let known { return known }
            func metrics(_ c: NSCursor) -> Metrics { Metrics(size: c.image.size, hotSpot: c.hotSpot) }
            let k = (ibeams: [metrics(NSCursor.iBeam), metrics(NSCursor.iBeamCursorForVerticalLayout)], arrow: metrics(NSCursor.arrow))
            known = k
            return k
        }
        guard let c = NSCursor.currentSystem else { return .unknown }
        return classify(Metrics(size: c.image.size, hotSpot: c.hotSpot), ibeams: reference.ibeams, arrow: reference.arrow)
    }
}
