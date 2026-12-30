import AppKit
import Combine
import SwiftUI
import VibeHostCore

/// 「我的工具」: other Apps the owner works with, opened from one place. They stay their own Apps; only their
/// name, version and whether they run are shown. The list is the owner's file (KiteHelper.toolsFile).
struct MyTool: Codable, Equatable, Identifiable {
    var name: String
    var path: String
    var note: String?
    var id: String { path }
    var file: String { (path as NSString).expandingTildeInPath }
    static func read(_ file: String) -> [MyTool] {
        guard let data = FileManager.default.contents(atPath: file), data.count < 1 << 18, let all = try? JSONDecoder().decode([MyTool].self, from: data) else { return [] }
        var seen: Set<String> = []
        // Apps only: opening an entry never runs a script or a command line.
        return all.filter { !$0.name.isEmpty && $0.file.hasPrefix("/") && $0.file.hasSuffix(".app") && seen.insert($0.file).inserted }.prefix(50).map { $0 }
    }
    static func write(_ tools: [MyTool], to file: String) throws {
        try FileManager.default.createDirectory(atPath: (file as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        let e = JSONEncoder(); e.outputFormatting = [.prettyPrinted, .withoutEscapingSlashes]
        try e.encode(tools).write(to: URL(fileURLWithPath: file), options: .atomic)
    }
    static func at(_ url: URL) -> MyTool { MyTool(name: FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: ""), path: url.path.replacingOccurrences(of: NSHomeDirectory() + "/", with: "~/")) }
}

/// What the owner's toolbox (`~/.local/bin/kite versions`) last found on each Mac: one row per tool, compared with one list.
/// Without that toolbox there is no report and nothing of this shows.
struct ToolReport: Decodable, Equatable {
    struct Cell: Decodable, Equatable { var version: String?; var build: String?; var state: String }
    struct Row: Decodable, Equatable, Identifiable { var id: String, name: String, state: String; var version: String?; var build: String?; var kind: String?; var on: [String: Cell]
        private static let differences: Set<String> = ["missing", "changed", "behind", "builds", "ahead"]
        var differs: Bool { Self.differences.contains(state) || on.values.contains { Self.differences.contains($0.state) } }
        var uncertain: Bool { state == "unknown" || state == "none" || on.values.contains { $0.state == "unknown" } }
        var odd: Bool { differs || uncertain }
        /// "A · B · C 一致", "只装在 C", else which Mac differs and how.
        var line: String {
            let macs = on.filter { $0.value.state != "none" }.keys.sorted(), dot = " · "
            guard odd else { return macs.count == 1 ? String(localized: "只装在 \(macs[0])") : String(localized: "\(macs.joined(separator: dot)) 一致") }
            let details = macs.compactMap { mac -> String? in
                guard let c = on[mac], state == "builds" || c.state != "ok" else { return nil }
                let builds = state == "builds" && c.state == "ok"
                return [mac, builds || c.version == version ? c.build.map { "(\($0))" } ?? "" : c.version ?? "", ToolReportView.word(builds ? "builds" : c.state)].filter { !$0.isEmpty }.joined(separator: " ")
            }.joined(separator: dot)
            return details.isEmpty ? String(localized: "待重新核对") : details
        }
    }
    var schema: String, at: String, state: String, unreachable: [String], rows: [Row]
    var verified: Bool
    var referenceMatched: Bool
    enum CodingKeys: String, CodingKey {
        case schema, at, state, unreachable, rows, verified, referenceMatched = "reference_matched"
    }
    func recent(at now: Date) -> Bool {
        guard let date else { return false }
        return (-60..<7201).contains(now.timeIntervalSince(date))
    }
    func current(at now: Date) -> Bool { verified && referenceMatched && recent(at: now) }
    func warning(at now: Date, rows subset: [Row]? = nil) -> String? {
        guard recent(at: now) else { return String(localized: "待重新核对") }
        let items = subset ?? rows
        let different = referenceMatched ? items.filter(\.differs).count : 0
        let unknown = items.filter(\.uncertain).count
        var lines: [String] = []
        if different > 0 { lines.append(String(localized: "有差异 \(different)")) }
        if unknown > 0 { lines.append(String(localized: "未核实 \(unknown)")) }
        if !current(at: now) && unknown == 0 { lines.append(String(localized: "待重新核对")) }
        return lines.isEmpty ? nil : lines.joined(separator: " · ")
    }
    var macs: [String] { Set(rows.flatMap(\.on.keys)).sorted() }
    var odd: Int { rows.filter(\.odd).count }
    var date: Date? { ISO8601DateFormatter().date(from: at) }
    static var file: String { NSHomeDirectory() + "/.local/state/kite-tools/components.json" }
    static var command: String { NSHomeDirectory() + "/.local/bin/kite" }
    static func read(_ file: String = file, home: String = NSHomeDirectory()) -> ToolReport? {
        decode(ToolVersions.reportFile(file, home: home))
    }
    enum Stored: Equatable {
        case absent, invalid, found(ToolReport)
        var report: ToolReport? { if case let .found(value) = self { return value }; return nil }
    }
    static func stored(_ path: String = file, home: String = NSHomeDirectory()) -> Stored {
        if let value = read(path, home: home) { return .found(value) }
        var s = stat()
        return lstat(path, &s) == -1 && errno == ENOENT ? .absent : .invalid
    }
    private static let most = 1 << 18
    private static func decode(_ values: [String: Any]?) -> ToolReport? {
        guard let values, let data = try? JSONSerialization.data(withJSONObject: values) else { return nil }
        return try? JSONDecoder().decode(Self.self, from: data)
    }
    /// The owner's own regular file that nobody else can change; never a link.
    static func mine(_ path: String, open: mode_t) -> Bool {
        var s = stat()
        return lstat(path, &s) == 0 && s.st_mode & S_IFMT == S_IFREG && s.st_uid == getuid() && s.st_mode & open == 0
    }
    /// Asks every Mac again and takes that run's own answer, never a report that lay there. Reads versions only, installs nothing.
    static func ask(_ command: String = command, limit: TimeInterval = 90, home: String = NSHomeDirectory()) async -> ToolReport? {
        guard usable(command), limit.isFinite, limit > 0, limit <= 600 else { return nil }
        return await Task.detached {
            // Drain stdout and stderr while the process is alive. A single short
            // read followed by waitUntilExit can leave a writer blocked on a full pipe.
            let environment = ["HOME": NSHomeDirectory(), "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LANG": "en_US.UTF-8"]
            guard let r = try? VibeHostCore.command(command, ["versions", "--json"], environment: environment,
                                                    timeout: limit, outputLimit: most),
                  r.exitedNormally, (0...1).contains(r.code) else { return nil }
            // Compare the exit status to the command's claim. Older versions called
            // "ahead" a match. The display still uses our independently checked cells.
            let data = Data(r.out.utf8)
            guard data.count < most, let raw = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let claim = raw["state"] as? String, ["ok", "attention", "unknown"].contains(claim),
                  (r.code == 0) == (claim == "ok") else { return nil }
            return decode(ToolVersions.checked(data, home: home))
        }.value
    }
    static func usable(_ command: String) -> Bool { mine(command, open: 0o022) && access(command, X_OK) == 0 }
    /// One check at a time for all windows: who asks while one runs gets that one's answer.
    @MainActor private static var running: [String: Task<ToolReport?, Never>] = [:]
    @MainActor static func askOnce(_ command: String) async -> ToolReport? {
        if let t = running[command] { return await t.value }
        let t = Task { await ask(command) }
        running[command] = t; defer { running[command] = nil }
        return await t.value
    }
}

/// The lifetime of a comparison is the lifetime of this page, independent of
/// how often the main window redraws while sessions come and go.
@MainActor
final class ToolReportModel: ObservableObject {
    let file: String, command: String, home: String
    @Published private(set) var saved: ToolReport.Stored?
    @Published private(set) var canAsk = false
    @Published private(set) var asking = false
    @Published private(set) var failedAt: Date?
    @Published private(set) var checkedAt = Date()
    private var ticket = UUID()
    var failed: Bool { failedAt != nil }
    var warning: String? {
        failed ? String(localized: "没查到") : saved?.report?.warning(at: Date())
    }
    var historical: Bool { failed || saved?.report?.current(at: Date()) != true }

    init(file: String = ToolReport.file, command: String = ToolReport.command, home: String = NSHomeDirectory()) {
        self.file = file
        self.command = command
        self.home = home
    }

    func reload() async {
        checkedAt = Date()
        guard !asking, !Task.isCancelled else { return }
        let id = UUID(), path = file, tool = command, base = home
        ticket = id
        let (next, enabled) = await Task.detached(priority: .utility) {
            (ToolReport.stored(path, home: base), ToolReport.usable(tool))
        }.value
        guard !Task.isCancelled, ticket == id, !asking else { return }
        if canAsk != enabled { canAsk = enabled }
        accept(next)
    }
    func accept(_ next: ToolReport.Stored) {
        if let failedAt, let date = next.report?.date, date > failedAt { self.failedAt = nil }
        if saved != next { saved = next }
    }
    func ask() async {
        guard !asking, canAsk else { return }
        asking = true
        ticket = UUID()
        let result = await ToolReport.askOnce(command)
        asking = false
        if let result {
            failedAt = nil
            saved = .found(result)
        } else {
            // A check may have updated the local record but timed out before
            // distributing it. Keep the failure visible until a later report.
            failedAt = Date()
            await reload()
        }
    }
}

struct ToolReportView: View {
    @StateObject private var model: ToolReportModel
    private let interval: Duration
    init(model: ToolReportModel? = nil, interval: Duration = .seconds(60)) {
        _model = StateObject(wrappedValue: model ?? ToolReportModel())
        self.interval = interval
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let report = model.saved?.report {
                let warning = model.warning
                let history = model.historical
                let macs = report.macs
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 8) {
                        Text("各台 Mac 的版本").font(.headline)
                        Label(warning ?? String(localized: "全部一致"), systemImage: warning == nil ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                            .font(.callout).foregroundStyle(warning == nil ? Color.green : .orange)
                        Spacer()
                        if let date = report.date { Text("上次核对：\(date.formatted(.relative(presentation: .named)))").font(.caption).foregroundStyle(.secondary) }
                        Button { Task { await model.ask() } } label: { if model.asking { ProgressView().controlSize(.small) } else { Text("核对") } }.disabled(model.asking || !model.canAsk).accessibilityLabel(Text("核对"))
                    }
                    if history { Text("版本记录未核实或已过期，以下为上次记录。").font(.caption).foregroundStyle(.secondary) }
                    ScrollView(.horizontal) {
                        Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 7) {
                            GridRow { Text(verbatim: ""); ForEach(macs, id: \.self) { Text(verbatim: $0).fontWeight(.semibold) } }.foregroundStyle(.secondary)
                            ForEach(report.rows) { row in
                                GridRow { Text(verbatim: row.name); ForEach(macs, id: \.self) { cell(row, row.on[$0]) } }
                            }
                        }.font(.callout)
                    }
                    if model.failed { Text("没核对成，稍后再试。").font(.callout).foregroundStyle(.red) }
                }.padding(12).frame(maxWidth: .infinity, alignment: .leading).background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 8))
            } else if model.canAsk || model.saved == .invalid {
                HStack(spacing: 8) {
                    Text("各台 Mac 的版本").font(.headline)
                    if model.failed { Text("没核对成，稍后再试。").font(.callout).foregroundStyle(.red) }
                    else { Text("待重新核对").font(.callout).foregroundStyle(.orange) }
                    Spacer()
                    Button { Task { await model.ask() } } label: { if model.asking { ProgressView().controlSize(.small) } else { Text("核对") } }.disabled(model.asking || !model.canAsk).accessibilityLabel(Text("核对"))
                }.padding(12).background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 8))
            }
        }
        .task {
            while !Task.isCancelled {
                await model.reload()
                try? await Task.sleep(for: interval)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await model.reload() }
        }
    }
    @ViewBuilder private func cell(_ row: ToolReport.Row, _ c: ToolReport.Cell?) -> some View {
        let state = c?.state ?? "unknown", builds = state == "ok" && row.state == "builds"
        if state == "none" { Text(verbatim: "—").foregroundStyle(.tertiary) }
        else if state == "ok" && !builds { Text(verbatim: c?.version ?? "✓").monospacedDigit().foregroundStyle(.secondary) }
        else { Text(verbatim: [c?.version, builds || c?.version == row.version && c?.build != row.build ? c?.build.map { "(\($0))" } : nil, builds ? Self.word("builds") : Self.word(state)].compactMap { $0 }.joined(separator: " ")).monospacedDigit().foregroundStyle(.orange) }
    }
    static func word(_ state: String) -> String {
        switch state {
        case "missing": return String(localized: "没有安装")
        case "changed": return String(localized: "文件被改过")
        case "builds": return String(localized: "构建不同")
        case "behind": return String(localized: "落后")
        case "ahead": return String(localized: "更新")
        default: return String(localized: "没查到")
        }
    }
}

struct MyToolsView: View {
    let file: String
    var report = ToolReportView()
    @State private var tools: [MyTool] = []
    @State private var failed = false
    private let timer = Timer.publish(every: 5, on: .main, in: .common).autoconnect()
    @State private var running: Set<String> = []
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack { Text("我的工具").font(.title2.bold()); Spacer(); Button("添加 App…") { add() } }
            Text("把常用的 App 放在一处打开。它们还是各自独立的 App，出了问题不会互相影响。").font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            report
            if tools.isEmpty { Text("还没有添加。").foregroundStyle(.secondary) }
            ForEach(tools) { row($0) }
            if failed { Text("没能保存这份清单。").foregroundStyle(.red) }
        }
        .onAppear { tools = MyTool.read(file); look() }
        .onReceive(timer) { _ in look() }
    }
    private func look() { running = Set(NSWorkspace.shared.runningApplications.compactMap { $0.bundleURL?.resolvingSymlinksInPath().path }) }
    private func row(_ t: MyTool) -> some View {
        let there = FileManager.default.fileExists(atPath: t.file), info = there ? NSDictionary(contentsOfFile: t.file + "/Contents/Info.plist") : nil
        let version = info?["CFBundleShortVersionString"] as? String, on = running.contains(URL(fileURLWithPath: t.file).resolvingSymlinksInPath().path)
        return HStack(spacing: 10) {
            if there { Image(nsImage: NSWorkspace.shared.icon(forFile: t.file)).resizable().frame(width: 32, height: 32).accessibilityHidden(true) } else { Image(systemName: "questionmark.app").font(.title2).frame(width: 32, height: 32).foregroundStyle(.secondary) }
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) { Text(verbatim: t.name).fontWeight(.medium); if let version { Text(verbatim: version).font(.system(.caption, design: .monospaced)).foregroundStyle(.secondary) } }
                if let note = t.note, !note.isEmpty { Text(verbatim: note).font(.caption).foregroundStyle(.secondary) }
            }
            Spacer(minLength: 8)
            Text(there ? on ? "运行中" : "没在运行" : "没有安装").font(.caption).foregroundStyle(on ? Color.green : .secondary)
            Button("打开") { NSWorkspace.shared.openApplication(at: URL(fileURLWithPath: t.file), configuration: .init()) }.disabled(!there)
            Button { save(tools.filter { $0.id != t.id }) } label: { Image(systemName: "minus.circle") }.buttonStyle(.borderless).help(Text("从清单里移走")).accessibilityLabel(Text("从清单里移走"))
        }.padding(10).background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 8))
    }
    private func add() {
        let panel = NSOpenPanel(); panel.directoryURL = URL(fileURLWithPath: "/Applications"); panel.allowedContentTypes = [.applicationBundle]; panel.allowsMultipleSelection = true
        guard panel.runModal() == .OK else { return }
        save(tools + panel.urls.map(MyTool.at).filter { new in !tools.contains { $0.file == new.file } })
    }
    private func save(_ new: [MyTool]) { do { try MyTool.write(new, to: file); tools = new; failed = false } catch { failed = true } }
}
