import AppKit

/// Floating status card at the bottom centre of the screen with the mouse. Never takes focus.
///
/// Build 59 (User, 2026-11-01): the card is the dictation's face, the way users of other menu-bar
/// dictation tools expect one — it appears when listening, reacts to the voice, can be clicked to
/// finish, then shows the recognition stages and the result before it fades. Its own look, not a
/// copy of any product: a translucent rounded card (not a solid pill), a ring meter that breathes
/// with the voice (not a row of bars), a three-step stage track under the status line, and a check
/// in the ring when the text has landed.
@MainActor
final class HUD {
    enum Style { case busy, success, info, warning, error }

    /// A click on the card while recording (the user is done talking).
    var onTap: (() -> Void)?

    private let panel: NSPanel
    private let backdrop = NSVisualEffectView()
    private let view = HUDView()
    private var hideWork: DispatchWorkItem?
    private var animator: Timer?

    init() {
        // Created now (not deferred to the first order-front), so the first key-down pays no window cost.
        panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 220, height: 44),
                        styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: false)
        panel.isFloatingPanel = true
        panel.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.assistiveTechHighWindow)))
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.hidesOnDeactivate = false
        panel.ignoresMouseEvents = false // a click finishes the recording; the panel never activates the app
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.becomesKeyOnlyIfNeeded = true
        backdrop.material = .hudWindow
        backdrop.blendingMode = .behindWindow
        backdrop.state = .active
        backdrop.wantsLayer = true
        backdrop.layer?.cornerRadius = HUDView.cornerRadius
        backdrop.layer?.cornerCurve = .continuous
        backdrop.layer?.masksToBounds = true
        view.autoresizingMask = [.width, .height]
        view.onTap = { [weak self] in self?.onTap?() }
        backdrop.addSubview(view)
        panel.contentView = backdrop
    }

    /// Whether the mouse is over the visible card and the card takes clicks (a click there is for the
    /// card, not the front app). A result line lets clicks through, so those count as the user's input.
    var containsMouse: Bool { panel.isVisible && !panel.ignoresMouseEvents && panel.frame.contains(NSEvent.mouseLocation) }

    /// The card as drawn now, on a plain dark backing instead of the live blur (for `--hud-demo <dir>`).
    func snapshotPNG() -> Data? {
        let size = panel.frame.size
        let image = NSImage(size: size)
        image.lockFocus()
        NSColor(white: 0.13, alpha: 0.94).setFill()
        NSBezierPath(roundedRect: NSRect(origin: .zero, size: size), xRadius: HUDView.cornerRadius, yRadius: HUDView.cornerRadius).fill()
        view.draw(NSRect(origin: .zero, size: size))
        image.unlockFocus()
        guard let tiff = image.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff) else { return nil }
        return rep.representation(using: .png, properties: [:])
    }

    /// Hover state, for the snapshot only.
    func setHovering(_ on: Bool) { view.hovering = on; view.needsDisplay = true }

    func showRecording() {
        view.mode = .recording
        view.level = 0
        view.elapsed = 0
        view.caption = ""
        view.hovering = false
        present(width: HUDView.recordingWidth, autoHide: nil)
    }

    /// Text recognised so far, shown under the status row while recording.
    func updateCaption(_ text: String) {
        guard view.mode == .recording else { return }
        let grow = view.caption.isEmpty && !text.isEmpty
        view.caption = text
        if grow { present(width: HUDView.captionWidth, height: HUDView.captionHeight, autoHide: nil) } else { view.needsDisplay = true }
    }

    func updateRecording(level: Float, elapsed: TimeInterval) {
        guard view.mode == .recording else { return }
        // Smoothed so the ring breathes instead of flickering.
        view.level = view.level * 0.55 + CGFloat(max(0, min(1, level))) * 0.45
        view.elapsed = elapsed
        view.needsDisplay = true
    }

    /// Recognition in progress: `index` of `total` steps done so far (0 = recognising), with the step's text.
    func showStage(_ index: Int, of total: Int = 3, text: String) {
        if case let .stage(i, n, t) = view.mode, i == index, n == total, t == text { return }
        view.mode = .stage(index, total, text)
        view.caption = ""
        let width = min(max(textWidth(text) + HUDView.textX + 20, 236), 560)
        present(width: width, height: HUDView.stageHeight, autoHide: nil)
    }

    func show(_ text: String, _ style: Style, hideAfter: TimeInterval? = 1.6) {
        view.mode = .message(text, style)
        view.caption = ""
        let width = min(max(textWidth(text) + HUDView.textX + 18, 136), 560)
        // Long messages (e.g. polish doubts) wrap onto more lines instead of being cut off.
        present(width: width, height: max(44, HUDView.messageHeight(text, width: width - HUDView.textX - 18) + 24), autoHide: hideAfter)
    }

    func hide() {
        hideWork?.cancel()
        hideWork = nil
        animator?.invalidate()
        animator = nil
        panel.orderOut(nil)
    }

    private func textWidth(_ text: String) -> CGFloat {
        (text as NSString).size(withAttributes: [.font: HUDView.font]).width
    }

    private func present(width: CGFloat, height: CGFloat = 44, autoHide: TimeInterval?) {
        hideWork?.cancel()
        hideWork = nil
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        panel.setFrame(NSRect(x: visible.midX - width / 2, y: visible.minY + 36, width: width, height: height), display: false)
        // Only the listening card takes clicks; a result line never stands between the user and the app.
        panel.ignoresMouseEvents = view.mode != .recording
        view.frame = backdrop.bounds
        view.layoutContent()
        view.needsDisplay = true
        panel.orderFrontRegardless()
        // The stage track's sweep and the ring's pulse move on their own; recording is driven by the level timer.
        let animated: Bool = switch view.mode { case .stage: true; case .message(_, .busy): true; default: false }
        if animated, animator == nil {
            let timer = Timer(timeInterval: 1 / 30, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { guard let self else { return }; self.view.phase += 1 / 30; self.view.needsDisplay = true }
            }
            RunLoop.main.add(timer, forMode: .common) // keeps moving while the menu is open
            animator = timer
        } else if !animated {
            animator?.invalidate()
            animator = nil
        }
        if let autoHide {
            let work = DispatchWorkItem { [weak self] in self?.hide() }
            hideWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + autoHide, execute: work)
        }
    }
}

private final class HUDView: NSView {
    enum Mode: Equatable {
        case recording
        case stage(Int, Int, String)
        case message(String, HUD.Style)
    }

    static let cornerRadius: CGFloat = 16
    static let font = NSFont.systemFont(ofSize: 13, weight: .medium)
    static let captionFont = NSFont.systemFont(ofSize: 14, weight: .regular)
    static let hintFont = NSFont.systemFont(ofSize: 11, weight: .regular)
    static let recordingWidth: CGFloat = 248
    static let captionWidth: CGFloat = 460
    static let captionHeight: CGFloat = 66
    static let stageHeight: CGFloat = 50
    /// Where the status text starts: right of the ring.
    static let textX: CGFloat = 50
    static let listening = NSColor(srgbRed: 0.33, green: 0.86, blue: 0.80, alpha: 1)   // teal: listening
    static let working = NSColor(srgbRed: 0.45, green: 0.66, blue: 1.0, alpha: 1)      // blue: recognising
    static let done = NSColor(srgbRed: 0.40, green: 0.85, blue: 0.50, alpha: 1)        // green: landed

    static func messageHeight(_ text: String, width: CGFloat) -> CGFloat {
        ceil((text as NSString).boundingRect(with: NSSize(width: width, height: 600), options: [.usesLineFragmentOrigin], attributes: [.font: font]).height)
    }

    var mode: Mode = .recording
    var level: CGFloat = 0
    var elapsed: TimeInterval = 0
    var caption = ""
    var hovering = false
    /// Seconds of animation, for the stage sweep and the busy ring.
    var phase: TimeInterval = 0
    var onTap: (() -> Void)?
    private var tracking: NSTrackingArea?

    override init(frame: NSRect) {
        super.init(frame: frame)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        if mode == .recording { onTap?() }
    }

    override func mouseEntered(with event: NSEvent) { hovering = true; needsDisplay = true }
    override func mouseExited(with event: NSEvent) { hovering = false; needsDisplay = true }

    func layoutContent() {
        if let tracking { removeTrackingArea(tracking) }
        let t = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways], owner: self, userInfo: nil)
        addTrackingArea(t)
        tracking = t
    }

    override func draw(_ dirtyRect: NSRect) {
        // A hairline on the translucent card so it reads on light and dark backgrounds alike.
        let border = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: Self.cornerRadius, yRadius: Self.cornerRadius)
        NSColor.white.withAlphaComponent(0.12).setStroke()
        border.lineWidth = 1
        border.stroke()

        let hasCaption = mode == .recording && !caption.isEmpty
        let isStage: Bool = if case .stage = mode { true } else { false }
        // The status row sits at the top when something is drawn below it (caption or stage track).
        let rowY: CGFloat = hasCaption ? bounds.maxY - 21 : isStage ? bounds.maxY - 20 : bounds.midY
        let ringCentre = NSPoint(x: 26, y: rowY)

        switch mode {
        case .recording:
            drawListeningRing(at: ringCentre)
            let status = hovering ? "点击结束 · Esc 取消" : (hasCaption ? "正在听" : "正在听…")
            drawStatus(status, at: rowY, color: .white)
            let seconds = Int(elapsed)
            let timer = String(format: "%d:%02d", seconds / 60, seconds % 60) as NSString
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium), .foregroundColor: NSColor.white.withAlphaComponent(0.85),
            ]
            let size = timer.size(withAttributes: attrs)
            timer.draw(at: NSPoint(x: bounds.maxX - 14 - size.width, y: rowY - size.height / 2), withAttributes: attrs)
            if hasCaption {
                let para = NSMutableParagraphStyle()
                para.lineBreakMode = .byTruncatingHead
                let cattrs: [NSAttributedString.Key: Any] = [
                    .font: Self.captionFont, .foregroundColor: NSColor.white.withAlphaComponent(0.92), .paragraphStyle: para,
                ]
                let line = caption as NSString
                let h = line.size(withAttributes: cattrs).height
                line.draw(in: NSRect(x: 16, y: 11, width: bounds.width - 32, height: h), withAttributes: cattrs)
            }

        case let .stage(index, total, text):
            drawProgressRing(at: ringCentre, fraction: (CGFloat(index) + 0.5) / CGFloat(max(1, total)))
            drawStatus(text, at: rowY, color: .white)
            drawStageTrack(index: index, total: total)

        case let .message(text, style):
            switch style {
            case .busy: drawProgressRing(at: ringCentre, fraction: 0.5)
            case .success: drawCheckRing(at: ringCentre)
            default:
                let color: NSColor = switch style { case .warning: .systemOrange; case .error: .systemRed; default: .systemBlue }
                color.setFill()
                NSBezierPath(ovalIn: NSRect(x: ringCentre.x - 4, y: ringCentre.y - 4, width: 8, height: 8)).fill()
            }
            let attrs: [NSAttributedString.Key: Any] = [.font: Self.font, .foregroundColor: NSColor.white]
            let str = text as NSString
            let h = Self.messageHeight(text, width: bounds.width - Self.textX - 18)
            str.draw(with: NSRect(x: Self.textX, y: bounds.midY - h / 2, width: bounds.width - Self.textX - 18, height: h), options: [.usesLineFragmentOrigin], attributes: attrs)
        }
    }

    private func drawStatus(_ text: String, at y: CGFloat, color: NSColor) {
        let attrs: [NSAttributedString.Key: Any] = [.font: Self.font, .foregroundColor: color]
        let size = (text as NSString).size(withAttributes: attrs)
        (text as NSString).draw(at: NSPoint(x: Self.textX, y: y - size.height / 2), withAttributes: attrs)
    }

    /// Listening: a ring whose stroke swells with the voice, a soft halo behind it, a dot breathing inside.
    private func drawListeningRing(at c: NSPoint) {
        let r: CGFloat = 10
        let halo = NSBezierPath(ovalIn: NSRect(x: c.x - r - 4 - level * 6, y: c.y - r - 4 - level * 6, width: (r + 4 + level * 6) * 2, height: (r + 4 + level * 6) * 2))
        Self.listening.withAlphaComponent(0.10 + level * 0.25).setFill()
        halo.fill()
        let ring = NSBezierPath(ovalIn: NSRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2))
        ring.lineWidth = 2 + level * 4
        Self.listening.withAlphaComponent(0.95).setStroke()
        ring.stroke()
        let pulse = 0.7 + 0.3 * CGFloat(abs(sin(elapsed * 2.5)))
        let d: CGFloat = 3.2 * pulse + level * 1.5
        Self.listening.withAlphaComponent(0.95).setFill()
        NSBezierPath(ovalIn: NSRect(x: c.x - d, y: c.y - d, width: d * 2, height: d * 2)).fill()
    }

    /// Working: a faint ring with a blue arc that grows with the step, and a head that circles while waiting.
    private func drawProgressRing(at c: NSPoint, fraction: CGFloat) {
        let r: CGFloat = 10
        let track = NSBezierPath(ovalIn: NSRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2))
        track.lineWidth = 2.5
        NSColor.white.withAlphaComponent(0.18).setStroke()
        track.stroke()
        let arc = NSBezierPath()
        let start: CGFloat = 90
        arc.appendArc(withCenter: c, radius: r, startAngle: start, endAngle: start - 360 * fraction, clockwise: true)
        arc.lineWidth = 2.5
        arc.lineCapStyle = .round
        Self.working.setStroke()
        arc.stroke()
        // The head circles once every 1.2 s so a long step still looks alive.
        let a = (start - 360 * fraction - CGFloat(phase.truncatingRemainder(dividingBy: 1.2)) / 1.2 * 360) * .pi / 180
        let head = NSPoint(x: c.x + cos(a) * r, y: c.y + sin(a) * r)
        Self.working.withAlphaComponent(0.9).setFill()
        NSBezierPath(ovalIn: NSRect(x: head.x - 2.2, y: head.y - 2.2, width: 4.4, height: 4.4)).fill()
    }

    /// Done: a full green ring with a check inside.
    private func drawCheckRing(at c: NSPoint) {
        let r: CGFloat = 10
        let ring = NSBezierPath(ovalIn: NSRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2))
        ring.lineWidth = 2.5
        Self.done.setStroke()
        ring.stroke()
        let check = NSBezierPath()
        check.move(to: NSPoint(x: c.x - 4.5, y: c.y + 0.2))
        check.line(to: NSPoint(x: c.x - 1.2, y: c.y - 3.2))
        check.line(to: NSPoint(x: c.x + 5, y: c.y + 3.6))
        check.lineWidth = 2.2
        check.lineCapStyle = .round
        check.lineJoinStyle = .round
        Self.done.setStroke()
        check.stroke()
    }

    /// Three short bars under the status: done steps solid, the current one with a sweep, the rest faint.
    private func drawStageTrack(index: Int, total: Int) {
        let x0 = Self.textX, x1 = bounds.maxX - 16, gap: CGFloat = 4, y: CGFloat = 11, h: CGFloat = 3
        let w = (x1 - x0 - gap * CGFloat(total - 1)) / CGFloat(total)
        for i in 0..<total {
            let rect = NSRect(x: x0 + CGFloat(i) * (w + gap), y: y, width: w, height: h)
            let bar = NSBezierPath(roundedRect: rect, xRadius: h / 2, yRadius: h / 2)
            if i < index {
                Self.working.withAlphaComponent(0.95).setFill()
                bar.fill()
            } else if i == index {
                Self.working.withAlphaComponent(0.35).setFill()
                bar.fill()
                // A bright band sweeps along the current step, 1.4 s per pass.
                let p = CGFloat(phase.truncatingRemainder(dividingBy: 1.4)) / 1.4
                let band = NSRect(x: rect.minX + (rect.width + 24) * p - 24, y: y, width: 24, height: h)
                NSGraphicsContext.saveGraphicsState()
                bar.addClip()
                Self.working.withAlphaComponent(0.95).setFill()
                NSBezierPath(roundedRect: band, xRadius: h / 2, yRadius: h / 2).fill()
                NSGraphicsContext.restoreGraphicsState()
            } else {
                NSColor.white.withAlphaComponent(0.16).setFill()
                bar.fill()
            }
        }
    }
}
