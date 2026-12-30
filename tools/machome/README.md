# Mac Home 1.2.4

Native SwiftUI app and Go file and deployment service for macOS 14+. The active user owns the process. The app includes a stdio MCP server and a command-line client.

On first use, file shares, deployment, automatic mounts, login startup and sleep prevention are off. Use **本机共享** to opt in to a dedicated **Kitestring Shared** folder. A household has a single trust boundary. Sharing the entire home or a volume grants broad read/write access, including deletion.

## Build and test

The build needs Xcode with Swift 6 and Go 1.27.5 or compatible. Pass a local Apple signing identity for a full build. An ad hoc build is possible without SIGN for development, but the deployment checks require an Apple signing team. No keys or signing identities are included.

```sh
bash build.sh
(cd engine && go vet ./... && go test -race ./...)
python3 mcpcheck.py
```

Quit an existing copy before running network tests. The service uses TCP 49371. SMOKE=1 enables mounting a temporary WebDAV drive and exercising the signed app helper. TEST_MAC_APP takes the absolute path of a signed application whose filename is absent from /Applications. The test installs under a temporary HOME. Optionally set TEST_MAC_APP_NEXT to a second build of the same name, team and identifier to check rollback. The CLI and MCP commands use the running GUI's private Unix socket. Use the bundled user guide for setup.

## Layout

- Home.swift handles enrollment, volumes, Bonjour, Tailscale discovery, power and process lifecycle. Family.swift uses the login keychain.
- View.swift and Developer.swift provide the menu bar, desktop console and deployment view.
- engine/main.go implements two-way TLS using a high-entropy household secret, discovery probes and folder-scoped WebDAV. A per-volume local loopback relay switches upstreams without changing the mount path. Membership has one shared trust level. For a lost device, rotate the code on every remaining machine. Revoke SSH keys separately.
- engine/control.go, install.go and cli.go handle local JSON requests, app staging, SSH and Screen Sharing integration. No password is passed to an agent. Use the native SSH client interactively for its first setup. Closing the app stops application services and leaves system SSH settings unchanged.
- engine/mcp.go adapts the CLI as a local MCP stdio server. Tests and an independent protocol smoke check are included.

## Dependencies and testing notes

[Go x/net/webdav](https://pkg.go.dev/golang.org/x/net/webdav) v0.65.0 is vendored under its included BSD license. The vendored handler supports aborting staged PUT writes and volume quota properties. Do not regenerate vendor without preserving these changes. The original [Taildrive documentation](https://tailscale.com/docs/features/taildrive) and the [MCP tool protocol](https://modelcontextprotocol.io/specification/2025-06-18/server/tools) are useful background.

Local tests exercised native WebDAV read/write/rename/delete, interrupted writes, wrong family code, LAN priority with fallback and recovery in a simulated network, MCP negotiation and CLI actions, signed Kitestring 0.22.2 in a temporary user directory and two signed sample builds for upgrade/rollback. These checks do not certify a physical multi-Mac installation. Verify local network consent, external storage, system permissions and SSH separately. The system may report zero WebDAV volume capacity. Use the space reported in the app. WebDAV is intended for ordinary files, not a faithful APFS replica.

### 1.1.2

Cached LAN addresses for up to 24 recently connected peers. All cached addresses must be on a currently attached subnet and peers still need mutual TLS. Deployment responses include the byte count and SHA-256 of successfully verified archives. The Tailscale status command is bounded so it cannot indefinitely pause local sharing. A read-only permission check opens the Mail or Messages directory without enumerating contents.

### 1.2.4

The GUI, CLI and MCP call the same desktop guard in engine/screen.go. Each bridge publishes its pending destinations before querying live peer state over the existing authenticated transport. The origin resolves the viewer graph using the routing table at each site. A reverse path or an unverified link on the proposed return path blocks a new desktop. Apple Screen Sharing launched independently can bypass the guard. The CLI uses a dedicated instance for each request. Quit it to release any outstanding reservation.

engine/files.go resolves relative paths against mounted shares and returns bounded directory metadata. The GUI allows explicit Tailscale IPv4 hints. LAN preference is determined separately for each peer. Optional local aliases live in ~/Library/Application Support/MacHome/aliases.json as a JSON object keyed by full device IDs. The source distribution contains no household configuration.
