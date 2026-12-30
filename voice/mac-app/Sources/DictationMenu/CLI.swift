import AppKit
import DictationMenuCore

/// Headless commands for testing and diagnostics.
enum CLI {
    static func printJSON(_ obj: [String: Any]) {
        let data = (try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])) ?? Data()
        print(String(decoding: data, as: UTF8.self))
    }

    /// Runs an async body to completion from synchronous top-level code.
    static func run(_ body: @escaping @Sendable () async -> Int32) -> Never {
        let done = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var code: Int32 = 0
        Task.detached {
            code = await body()
            done.signal()
        }
        done.wait()
        exit(code)
    }

    /// `--selftest <audio> [--lang zh|auto|en|es] [--no-polish]`: dictate (+ polish) without any UI.
    static func selftest(path: String, lang: String, polish: Bool) -> Never {
        run {
            let client = DictateClient()
            var out: [String: Any] = ["file": path, "lang": lang]
            guard let audio = FileManager.default.contents(atPath: path) else {
                out["error"] = "cannot read file"
                printJSON(out)
                return 2
            }
            out["bytes"] = audio.count
            do {
                let t0 = Date()
                let r = try await client.dictate(audio: audio, lang: lang, app: "org.kitestring.dictationmenu.selftest")
                out["dictate"] = ["text": r.text, "id": r.id ?? NSNull(), "ms": Int(Date().timeIntervalSince(t0) * 1000)] as [String: Any]
                if polish, !r.text.trimmingCharacters(in: .whitespaces).isEmpty {
                    let t1 = Date()
                    do {
                        let p = try await client.polish(text: r.text, lang: lang, id: r.id, app: "org.kitestring.dictationmenu.selftest")
                        out["polish"] = ["text": p?.text ?? NSNull(), "ratio": p?.ratio ?? NSNull(), "shrunk": p?.shrunk ?? false, "ms": Int(Date().timeIntervalSince(t1) * 1000)] as [String: Any]
                    } catch {
                        out["polish"] = ["error": "\(error)"]
                    }
                }
                printJSON(out)
                return 0
            } catch {
                out["error"] = "\(error)"
                printJSON(out)
                return 1
            }
        }
    }

    /// `--check`: permission, service and LaunchAgent status. Note: when run from a terminal, macOS attributes
    /// privacy permissions to the terminal app, so the menu bar app's own view (菜单「权限状态」) is authoritative.
    static func check() -> Never {
        run {
            let healthy = await DictateClient().health()
            let running = NSRunningApplication.runningApplications(withBundleIdentifier: "org.kitestring.dictationmenu")
                .filter { $0.processIdentifier != getpid() }.map { Int($0.processIdentifier) }
            printJSON([
                "microphone": Permissions.describe(Permissions.microphone),
                "accessibility": AXIsProcessTrusted(),
                "service": ["url": "http://127.0.0.1:3005", "healthy": healthy] as [String: Any],
                "launchAgent": ["plist": LaunchAgent.plistURL.path,
                                "installed": FileManager.default.fileExists(atPath: LaunchAgent.plistURL.path),
                                "enabled": LaunchAgent.isEnabled] as [String: Any],
                "runningInstances": running,
                "executable": Bundle.main.executablePath ?? CommandLine.arguments[0],
                "note": "从终端运行时，权限归属于终端应用；以菜单栏 DictationMenu 的「权限状态」为准",
            ])
            return healthy ? 0 : 1
        }
    }

    /// `--hud-demo`: walks the floating card through listening (with a live caption), the three
    /// stages, a done line and a warning, about 12 s in all, then exits. For screenshots; no audio,
    /// no service. The installed DictationMenu may keep running (this never registers the hotkey).
    static func hudDemo(snapshotDir: String? = nil) -> Never {
        MainActor.assumeIsolated {
            let app = NSApplication.shared
            app.setActivationPolicy(.accessory)
            let hud = HUD()
            var t: TimeInterval = 0
            if let snapshotDir {
                // Each state drawn straight to a PNG (no screen needed, e.g. behind the lock screen).
                let dir = URL(fileURLWithPath: snapshotDir)
                try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                @MainActor func save(_ name: String) { try? hud.snapshotPNG()?.write(to: dir.appendingPathComponent(name + ".png")) }
                hud.showRecording()
                for i in 0..<8 { hud.updateRecording(level: i % 2 == 0 ? 0.1 : 0.55, elapsed: 12.3) }
                save("rec")
                hud.setHovering(true); save("rec-hover"); hud.setHovering(false)
                hud.updateCaption("这是边说边识别时显示的最新一行文字，超出宽度时从头截断")
                save("caption")
                hud.showStage(0, text: "识别中…"); save("stage0")
                hud.showStage(1, text: "插入中…"); save("stage1")
                hud.showStage(2, text: "润色中…"); save("stage2")
                hud.show("已润色", .success, hideAfter: nil); save("done")
                hud.show("已复制到剪贴板（输入位置已切换），按 ⌘V 粘贴", .warning, hideAfter: nil); save("warn")
                hud.show("识别失败，录音已保留，可从菜单重试", .error, hideAfter: nil); save("error")
                hud.hide()
                exit(0)
            }
            hud.showRecording()
            hud.onTap = { print("tap") }
            Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { _ in
                MainActor.assumeIsolated {
                    t += 0.05
                    switch t {
                    case ..<3.5:
                        hud.updateRecording(level: Float(0.15 + 0.7 * abs(sin(t * 6.3)) * abs(sin(t * 1.7))), elapsed: t)
                        if t > 2 { hud.updateCaption("这是边说边识别时显示的最新一行文字，超出宽度时从头截断") }
                    case ..<5.5: hud.showStage(0, text: "识别中…")
                    case ..<7: hud.showStage(1, text: "插入中…")
                    case ..<8.5: hud.showStage(2, text: "润色中…")
                    case ..<10: hud.show("已润色", .success, hideAfter: nil)
                    case ..<12: hud.show("已复制到剪贴板（输入位置已切换），按 ⌘V 粘贴", .warning, hideAfter: nil)
                    default: exit(0)
                    }
                }
            }
            app.run()
            exit(0)
        }
    }
}
