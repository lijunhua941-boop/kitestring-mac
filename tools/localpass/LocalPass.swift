import AppKit
import SwiftUI

// The signed-in state belongs to the default browser. This application only opens a URL.
// No history, bookmarks, identities, embedded browser or connection to a remote service.
enum Destination {
    static func link(_ input: String) -> URL? {
        let value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.contains("\\"),
              !value.contains(where: { $0.isWhitespace || $0.isNewline }),
              let parts = URLComponents(string: value),
              parts.scheme?.lowercased() == "https", parts.user == nil, parts.password == nil,
              let host = parts.host, !host.isEmpty, let url = parts.url else { return nil }
        return url
    }
}

struct LinkWindow: View {
    @State private var address = ""
    @State private var failure = false
    private var target: URL? { Destination.link(address) }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("LocalPass", systemImage: "safari").font(.title2.bold())
            Text("Use your default browser for sign-in. This window does not save history or read your browser data.")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            TextField("https://example.org", text: $address).textFieldStyle(.roundedBorder)
            if let url = target {
                Text(url.host() ?? "").font(.system(.body, design: .monospaced)).lineLimit(2)
            } else if !address.isEmpty {
                Text("Enter a secure web address without login details.").foregroundStyle(.orange)
            }
            if failure { Text("The browser could not open the link.").foregroundStyle(.red) }
            HStack {
                Button("Clear") { address = ""; failure = false }
                Spacer()
                Button("Open in Browser") {
                    if let url = target {
                        failure = !NSWorkspace.shared.open(url)
                        if !failure { address = "" }
                    }
                }.keyboardShortcut(.defaultAction).disabled(target == nil)
            }
        }
        .padding(24).frame(width: 458)
    }
}

@main struct LocalPassApp: App {
    var body: some Scene {
        Window("LocalPass", id: "main") { LinkWindow() }.windowResizability(.contentSize)
    }
}
