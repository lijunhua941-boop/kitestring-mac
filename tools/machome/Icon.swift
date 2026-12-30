import AppKit

let im = NSImage(size: NSSize(width: 1024, height: 1024))
im.lockFocus()
let rr = NSBezierPath(
  roundedRect: NSRect(x: 62, y: 62, width: 900, height: 900), xRadius: 205, yRadius: 205)
NSGradient(
  starting: NSColor(srgbRed: 0.04, green: 0.16, blue: 0.34, alpha: 1),
  ending: NSColor(srgbRed: 0.01, green: 0.78, blue: 0.71, alpha: 1))!.draw(in: rr, angle: 62)
let roof = NSBezierPath()
roof.move(to: NSPoint(x: 211, y: 531))
roof.line(to: NSPoint(x: 512, y: 784))
roof.line(to: NSPoint(x: 813, y: 531))
roof.lineWidth = 66
roof.lineJoinStyle = .round
roof.lineCapStyle = .round
NSColor.white.setStroke()
roof.stroke()
for y in [253, 406] {
  let r = NSBezierPath(
    roundedRect: NSRect(x: 283, y: y, width: 458, height: 122), xRadius: 42, yRadius: 42)
  NSColor.white.setFill()
  r.fill()
  NSColor(srgbRed: 0.02, green: 0.45, blue: 0.54, alpha: 1).setFill()
  NSBezierPath(ovalIn: NSRect(x: 636, y: y + 39, width: 44, height: 44)).fill()
}
im.unlockFocus()
try! NSBitmapImageRep(data: im.tiffRepresentation!)!.representation(using: .png, properties: [:])!
  .write(to: URL(fileURLWithPath: "Icon.png"))
