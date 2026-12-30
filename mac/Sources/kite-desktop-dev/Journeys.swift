// Build 102 (docs/DESKTOP.md §7「用户旅程」): the journey harness's extra throwaway windows, the
// stand-ins for what the owner uses on the Mac. Like the rest of the harness, input never reaches
// macOS: it is handed to these views in this process and logged to DIR/events.log.
//
//   web     a WKWebView page with a chat-style contenteditable box (Return sends it, as ChatGPT's
//           and Codex's do) and a textarea (Return is a new line). The page's DOM holds the text;
//           the picture is drawn from it (WebKit renders out of process, so the view draws the
//           page's state itself).
//   scroll  a long text that scrolls with the phone's scrolls, a text field at the bottom.
//   resize  a text field in a window that changes size (animated) each time DIR/resize appears.
//   chat    build 103 (P0-1, P0-3): the ChatGPT stand-in: a conversation and the composer at the
//           very bottom; its focus answers mimic ChatGPT's AX structure (DevEnvironment.chatID).
import AppKit
import DesktopHostCore
import WebKit

/// Harness: the journeys' windows (built by `DevHost.makeHarnessWindows`).
enum JourneyWindows {
    static let chatBox = NSRect(x: 100, y: 560, width: 700, height: 50)
    static let textArea = NSRect(x: 100, y: 200, width: 700, height: 120)
}

/// Build 103: the ChatGPT stand-in's picture: dark, a few bubbles, the composer at the very bottom.
final class ChatMimicView: TestView {
    override init(frame: NSRect) {
        super.init(frame: frame)
        counter.isHidden = true
        positionComposer()
        field.font = NSFont.systemFont(ofSize: 18)
        field.placeholderString = "Message"
    }
    override func layout() {
        super.layout()
        positionComposer()
    }
    private func positionComposer() {
        let next = NSRect(x: 100, y: bounds.height - 56, width: max(1, bounds.width - 200), height: 40)
        guard field.frame != next else { return }
        field.frame = next
        changed()
    }
    required init?(coder: NSCoder) { fatalError() }
    override func draw(_ dirty: NSRect) {
        NSColor(srgbRed: 0.13, green: 0.13, blue: 0.14, alpha: 1).setFill(); bounds.fill()
        NSColor(srgbRed: 0.25, green: 0.25, blue: 0.27, alpha: 1).setFill()
        for (i, w) in [520.0, 380, 610, 300].enumerated() {
            NSBezierPath(roundedRect: NSRect(x: i % 2 == 0 ? 60 : bounds.width - 60 - w, y: 60 + Double(i) * 110, width: w, height: 70), xRadius: 16, yRadius: 16).fill()
        }
    }
}

final class WebChatView: TestView {
    let web: WKWebView
    /// The page's state (main thread): the box, the textarea, the messages sent, the focused one.
    private(set) var box = "", area = "", sent: [String] = [], focus = "none"
    init(frame: NSRect, id: @escaping () -> CGWindowID) {
        let config = WKWebViewConfiguration()
        // The fixture is hidden for the whole run. Keep its real JS event loop scheduled.
        config.preferences.inactiveSchedulingPolicy = .none
        web = WKWebView(frame: NSRect(origin: .zero, size: frame.size), configuration: config)
        windowID = id
        super.init(frame: frame)
        counter.isHidden = true; field.isHidden = true
        // Laid out and scriptable, never drawn into the picture (see the header).
        web.isHidden = true
        addSubview(web)
        let b = JourneyWindows.chatBox, a = JourneyWindows.textArea
        web.loadHTMLString("""
        <html><body style="margin:0;font:16px -apple-system">
        <textarea id="area" style="position:absolute;left:\(a.minX)px;top:\(a.minY)px;width:\(a.width)px;height:\(a.height)px"></textarea>
        <div id="box" contenteditable="true" style="position:absolute;left:\(b.minX)px;top:\(b.minY)px;width:\(b.width)px;height:\(b.height)px"></div>
        <script>
        let sent = [];
        const box = document.getElementById('box'), area = document.getElementById('area');
        function state() {
          const a = document.activeElement, f = a && (a.id === 'box' || a.id === 'area') ? a.id : 'none';
          return { box: box.textContent, area: area.value, sent: sent, focus: f };
        }
        function focusOn(id) {
          if (id === 'none') { if (document.activeElement) document.activeElement.blur(); return state(); }
          const e = document.getElementById(id); e.focus();
          if (e === area) {
            e.setSelectionRange(e.value.length, e.value.length);
            return { ...state(), caret: e.selectionStart === e.value.length && e.selectionEnd === e.value.length };
          }
          const s = getSelection(); s.selectAllChildren(e); s.collapseToEnd();
          return { ...state(), caret: s.isCollapsed && e.contains(s.focusNode) };
        }
        function typeText(t) {
          const a = document.activeElement, before = state();
          if (a === area) area.value += t; else if (a === box) box.textContent += t; else return state();
          return { ...state(), before: before[before.focus] };
        }
        function key(code) {
          const a = document.activeElement, before = state(), count = sent.length;
          if (code === 36) {
            if (a === box) { const t = box.textContent; if (t.length) sent.push(t); box.textContent = ''; }
            else if (a === area) area.value += '\\n';
          } else if (code === 51) {
            if (a === box) box.textContent = box.textContent.slice(0, -1); else if (a === area) area.value = area.value.slice(0, -1);
          }
          return { ...state(), before: before[before.focus] ?? '', count: count };
        }
        </script></body></html>
        """, baseURL: nil)
    }
    required init?(coder: NSCoder) { fatalError() }
    let windowID: () -> CGWindowID

    /// The focused input's rect in the view (flipped, points), for 跟随焦点 / click_focus.
    var focusRect: NSRect? { focus == "box" ? JourneyWindows.chatBox : focus == "area" ? JourneyWindows.textArea : nil }

    // Only the state returned by this operation can confirm it. A delayed reply measures
    // the delay too. Never use the dispatch time, an old message or a guessed focus.
    private func call(_ js: String, _ done: @escaping ([String: Any], UInt64) -> Void) {
        web.evaluateJavaScript(js) { [weak self] result, error in
            guard let self else { return }
            let at = desktopHostMicros()
            guard error == nil, let o = result as? [String: Any], let box = o["box"] as? String,
                  let area = o["area"] as? String, let sent = o["sent"] as? [String], let focus = o["focus"] as? String else {
                self.focus = "none"
                self.changed()
                done([:], at)
                return
            }
            self.box = box; self.area = area; self.sent = sent; self.focus = focus
            self.changed()
            done(o, at)
        }
    }
    func click(at p: NSPoint, us: UInt64, place: String, button: String, count: Int, refresh: @escaping () -> Void) {
        let hit = JourneyWindows.chatBox.contains(p) ? "box" : JourneyWindows.textArea.contains(p) ? "area" : "none"
        taps += 1
        harnessLog("web_arrived window=\(windowID()) kind=click us=\(us)")
        call("focusOn('\(hit)')") { [weak self] o, at in
            guard let self else { return }
            refresh()
            let input = o["focus"] as? String ?? "unknown"
            let confirmed = input == hit && (hit == "none" || o["caret"] as? Bool == true)
            let result = confirmed ? (input == "none" ? "view" : "field") : "unconfirmed"
            harnessLog("click window=\(self.windowID()) \(place) button=\(button) count=\(count) hit=\(result) input=\(input) us=\(at) dispatched=\(us)")
        }
    }
    func type(_ text: String) {
        let us = desktopHostMicros()
        let quoted = String(data: (try? JSONSerialization.data(withJSONObject: [text])) ?? Data("[\"\"]".utf8), encoding: .utf8) ?? "[\"\"]"
        harnessLog("web_arrived window=\(windowID()) kind=text us=\(us)")
        call("typeText(\(quoted)[0])") { [weak self] o, at in
            guard let self else { return }
            guard let input = o["focus"] as? String, input == "box" || input == "area",
                  let before = o["before"] as? String, let value = o[input] as? String, value == before + text else {
                harnessLog("unconfirmed_text window=\(self.windowID()) us=\(at) dispatched=\(us)")
                return
            }
            let field = value.replacingOccurrences(of: "\n", with: "⏎")
            harnessLog("text window=\(self.windowID()) count=\(text.count) input=\(input) us=\(at) dispatched=\(us) field=\(field)")
        }
    }
    func key(_ code: Int, us: UInt64) {
        harnessLog("web_arrived window=\(windowID()) kind=key us=\(us)")
        call("key(\(code))") { [weak self] o, at in
            guard let self else { return }
            guard let input = o["focus"] as? String, input == "box" || input == "area",
                  let before = o["before"] as? String, let count = o["count"] as? Int else {
                harnessLog("unconfirmed_key window=\(self.windowID()) code=\(code) us=\(at) dispatched=\(us)")
                return
            }
            if code == 36 {
                let chat = input == "box"
                let ok = chat ? !before.isEmpty && self.box.isEmpty && self.sent.count == count + 1 && self.sent.last == before
                              : self.area == before + "\n" && self.sent.count == count
                guard ok else {
                    harnessLog("unconfirmed_return window=\(self.windowID()) input=\(input) us=\(at) dispatched=\(us)")
                    return
                }
                if chat { harnessLog("sent window=\(self.windowID()) n=\(self.sent.count) us=\(at) text=\(before)") }
            }
            harnessLog("key window=\(self.windowID()) code=\(code) modifiers= input=\(input) us=\(at) dispatched=\(us)")
        }
    }

    override func draw(_ dirty: NSRect) {
        NSColor(srgbRed: 0.93, green: 0.93, blue: 0.95, alpha: 1).setFill(); bounds.fill()
        let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 16), .foregroundColor: NSColor.black]
        ("Web chat" as NSString).draw(at: NSPoint(x: 100, y: 30), withAttributes: attrs)
        for (i, m) in sent.suffix(4).enumerated() { ("▸ " + m as NSString).draw(at: NSPoint(x: 100, y: 80 + CGFloat(i) * 24), withAttributes: attrs) }
        for (rect, text, name) in [(JourneyWindows.textArea, area, "area"), (JourneyWindows.chatBox, box, "box")] {
            NSColor.white.setFill(); rect.fill()
            (focus == name ? NSColor.systemBlue : NSColor.gray).setStroke()
            let path = NSBezierPath(rect: rect); path.lineWidth = focus == name ? 3 : 1; path.stroke()
            (text as NSString).draw(in: rect.insetBy(dx: 8, dy: 6), withAttributes: attrs)
        }
    }
}

/// A long text that scrolls (the phone's scrolls move it), a text field at the bottom.
final class ScrollTextView: TestView {
    var offset: CGFloat = 0
    override init(frame: NSRect) {
        super.init(frame: frame)
        counter.isHidden = true
        field.frame = NSRect(x: 100, y: 620, width: 700, height: 40)
        field.font = NSFont.systemFont(ofSize: 20)
    }
    required init?(coder: NSCoder) { fatalError() }
    func scroll(_ dy: Double) { offset = max(0, min(6000, offset - CGFloat(dy))); changed() }
    override func draw(_ dirty: NSRect) {
        NSColor(srgbRed: 1, green: 0.97, blue: 0.88, alpha: 1).setFill(); bounds.fill()
        let first = Int(offset / 20)
        for i in 0..<30 {
            let n = first + i
            ("\(n)  scrolling line — 滚动的文字第 \(n) 行" as NSString).draw(at: NSPoint(x: 20, y: 20 + CGFloat(i) * 20 - offset.truncatingRemainder(dividingBy: 20)), withAttributes: staticAttrs)
        }
    }
}

/// A text field in a window that changes size; the field stays in the middle.
final class ResizeView: TestView {
    override init(frame: NSRect) {
        super.init(frame: frame)
        counter.isHidden = true
        layoutField()
        field.font = NSFont.systemFont(ofSize: 20)
    }
    required init?(coder: NSCoder) { fatalError() }
    func layoutField() { field.frame = NSRect(x: bounds.width * 0.1, y: bounds.height / 2 - 20, width: bounds.width * 0.8, height: 40) }
    override func setFrameSize(_ s: NSSize) { super.setFrameSize(s); layoutField() }
    override func draw(_ dirty: NSRect) { NSColor(srgbRed: 0.85, green: 1, blue: 0.85, alpha: 1).setFill(); bounds.fill() }
}

extension DevHost {
    /// Build 102: the journeys' three windows (web, scroll, resize), their ids merged into DIR/windows.json.
    func makeJourneyWindows(_ dir: String) -> [String: Int] {
        var webID: CGWindowID = 0
        let webView = WebChatView(frame: NSRect(x: 0, y: 0, width: 900, height: 700), id: { webID })
        let web = makeWindow("Desktop Spike · web", webView, x: 600)
        webID = CGWindowID(web.windowNumber)
        let scroll = makeWindow("Desktop Spike · scroll", ScrollTextView(frame: NSRect(x: 0, y: 0, width: 900, height: 700)), x: 680)
        let resizeView = ResizeView(frame: NSRect(x: 0, y: 0, width: 900, height: 700))
        let resize = makeWindow("Desktop Spike · resize", resizeView, x: 760)
        resizeView.autoresizingMask = [.width, .height]
        var small = false
        Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { _ in
            guard (try? FileManager.default.removeItem(atPath: dir + "/resize")) != nil else { return }
            small.toggle()
            let size = small ? NSSize(width: 700, height: 520) : NSSize(width: 900, height: 700)
            harnessLog("resize begin us=\(desktopHostMicros()) to=\(Int(size.width))x\(Int(size.height))")
            resize.setFrame(NSRect(x: resize.frame.minX, y: resize.frame.maxY - size.height, width: size.width, height: size.height), display: true, animate: true)
            harnessLog("resize end us=\(desktopHostMicros())")
        }
        let chat = makeWindow("Desktop Spike · chat", ChatMimicView(frame: NSRect(x: 0, y: 0, width: 900, height: 700)), x: 840)
        environment?.chatID = CGWindowID(chat.windowNumber)
        // Build 107 (R1-B): the remote-desktop client stand-in.
        let remote = makeWindow("Desktop Spike · remote", RemoteStandInView(frame: NSRect(x: 0, y: 0, width: 900, height: 600)), x: 920)
        environment?.remoteID = CGWindowID(remote.windowNumber)
        startKeyRecorder(dir)
        if let pid = foreignPID { publishForeign(dir, pid: pid) }
        return ["web": web.windowNumber, "scroll": scroll.windowNumber, "resize": resize.windowNumber, "chat": chat.windowNumber, "remote": remote.windowNumber]
    }

    /// Build 107 (R1-B): what a remote-desktop client sees of typed text: the key events the
    /// session posts to this process (only to the stand-in, by pid), one `key_raw` line each in
    /// DIR/events.log with the virtual key code and the modifiers, never the characters (Astra r2
    /// #15); a ⌘V line says whether the (private) clipboard held the journey's own test text at
    /// that moment, and a clipboard change whether it is the owner's (the harness's) text back.
    func startKeyRecorder(_ dir: String) {
        guard let env = environment else { return }
        let ownerText = "owner clip ✓", pasteText = "你好"
        env.board.setString(ownerText)
        // Only events marked as the service's own (`DesktopInput.keyMarker`) are recorded and kept
        // from the view; anything else (the Mac's keyboard, another app's synthetic typing such as
        // dictation) passes through untouched and unrecorded. The board is this process's private
        // named pasteboard, never the owner's clipboard; its contents are compared here, in memory.
        _ = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp, .flagsChanged]) { e in
            guard let cg = e.cgEvent, cg.getIntegerValueField(.eventSourceUserData) == DesktopInput.keyMarker else { return e }
            let kind = e.type == .keyDown ? "down" : e.type == .keyUp ? "up" : "flags"
            let f = e.modifierFlags
            var line = "key_raw \(kind) code=\(e.keyCode) shift=\(f.contains(.shift) ? 1 : 0) alt=\(f.contains(.option) ? 1 : 0) cmd=\(f.contains(.command) ? 1 : 0)"
            // The phone may commit the Chinese as one text or a character at a time (each its own
            // write and ⌘V): a part of the test text counts as `test_part`.
            if e.type == .keyDown, f.contains(.command) {
                let b = env.board.string() ?? ""
                let parts = pasteText.map(String.init)
                line += " board=" + (b == pasteText ? "test_text" : parts.firstIndex(of: b).map { "test_part\($0 + 1)" } ?? "other")
            }
            harnessLog(line + " us=\(desktopHostMicros())")
            return nil
        }
        var count = env.board.changeCount
        Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { _ in
            let now = env.board.changeCount
            guard now != count else { return }
            count = now
            harnessLog("board change=\(now) owner=\(env.board.string() == ownerText ? 1 : 0) us=\(desktopHostMicros())")
        }
    }

    /// Build 103: DIR/foreign.json, the foreign throwaway's windows (ids, largest first) once it has
    /// them (polled for 30 s), refreshed while the run lasts.
    /// Build 108: off the main thread (b107's cold first open: ~66 % of the dev host's main thread
    /// was this window listing, and the dev host's picture source starts on the main thread, so the
    /// first watch could miss the phone's no-picture deadline). The file is written only when the
    /// list changed.
    func publishForeign(_ dir: String, pid: pid_t) {
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "dev.kitestring.desktop-spike.foreign", qos: .utility))
        var last: [Int]?
        timer.schedule(deadline: .now(), repeating: 0.5)
        timer.setEventHandler {
            let list = DesktopWindows.list().filter { $0.pid == pid }.sorted { $0.frame.width * $0.frame.height > $1.frame.width * $1.frame.height }
            let ids = list.map { Int($0.id) }
            guard ids != last else { return }
            let o: [String: Any] = ["pid": Int(pid), "windows": ids]
            guard let data = try? JSONSerialization.data(withJSONObject: o, options: [.sortedKeys]) else { return }
            try? data.write(to: URL(fileURLWithPath: dir + "/foreign.json.tmp"))
            rename(dir + "/foreign.json.tmp", dir + "/foreign.json")
            last = ids
        }
        timer.resume()
        foreignTimer = timer
    }
}


/// Build 107 (R1-B): stands in for a remote-desktop client's window (Screen Sharing): a plain
/// picture of "another computer"; the session treats it as a remote client (`remote_client`).
final class RemoteStandInView: TestView {
    override init(frame: NSRect) {
        super.init(frame: frame)
        field.isHidden = true; counter.isHidden = true
    }
    required init?(coder: NSCoder) { fatalError() }
    override func draw(_ dirty: NSRect) {
        NSColor(srgbRed: 0.1, green: 0.2, blue: 0.35, alpha: 1).setFill(); bounds.fill()
        ("remote computer" as NSString).draw(at: NSPoint(x: 40, y: 40), withAttributes: [.font: NSFont.systemFont(ofSize: 36), .foregroundColor: NSColor.white])
    }
}
