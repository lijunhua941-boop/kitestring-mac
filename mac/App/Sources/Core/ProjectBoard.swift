import AppKit
import Combine
import SwiftUI
import VibeHostCore

/// 「项目」 in the main window: every project of every Mac as one tree with versions and Git, and the chosen one beside it.
@MainActor
final class ProjectBoardModel: ObservableObject {
    @Published var overview = ProjectOverview()
    @Published var loaded = false
    @Published var failed = false
    @Published var logs: [String: ProjectLog] = [:]
    @Published var unread: Set<String> = []
    @Published var load: MacLoad?
    /// The tools' versions on every Mac: the tree's last branch.
    @Published var toolRecord: ToolReport.Stored = .absent
    var tools: ToolReport? { toolRecord.report }
    var hasOtherRows: Bool { !narrowed && (!overview.found.isEmpty || toolRecord != .absent) }
    @Published var undecided = false
    @Published var filter = ProjectOverview.Filter.all
    @Published var search = ""
    @Published var selected: String?
    /// Folds the owner closed; everything else is open (a Mac's window has the room). Low ones start closed.
    @Published private(set) var closed: Set<String>
    private let defaults: UserDefaults
    private var reading = false, working: Set<String> = []
    /// Asked for while a look was under way: one more follows it.
    private var next: (fresh: Bool, working: Set<String>)?
    static let closedKey = "KiteProjectsClosed"
    init(defaults: UserDefaults = .standard) { self.defaults = defaults; closed = Set(defaults.stringArray(forKey: Self.closedKey) ?? []) }

    func refresh(fresh: Bool = false, working: Set<String>) {
        self.working = working
        guard !reading else { next = (fresh || next?.fresh == true, working); return }
        reading = true
        DispatchQueue.global(qos: .userInitiated).async {
            let got = try? KiteHelper.projects(fresh: fresh, working: working), load = try? KiteHelper.load(), tools = ToolReport.stored()
            DispatchQueue.main.async {
                self.reading = false; self.loaded = true; self.failed = got == nil
                if let got, got != self.overview { self.overview = got }
                self.load = load; if tools != self.toolRecord { self.toolRecord = tools }
                if let n = self.next { self.next = nil; self.refresh(fresh: n.fresh, working: n.working) }
            }
        }
    }
    func decide(_ found: ProjectOverview.Found, join owner: String?) {
        DispatchQueue.global(qos: .userInitiated).async {
            let done = (try? KiteHelper.decide(found, join: owner)) != nil
            DispatchQueue.main.async { if done { self.overview.found.removeAll { $0 == found } }; self.undecided = !done; self.refresh(working: self.working) }
        }
    }
    func readLog(_ id: String) {
        DispatchQueue.global(qos: .userInitiated).async {
            let log = try? KiteHelper.projectLog(id)
            DispatchQueue.main.async { if let log { self.logs[id] = log; self.unread.remove(id) } else { self.unread.insert(id) } }
        }
    }
    static func low(_ owner: String) -> String { "\u{1f}low\u{1f}" + owner }
    /// No business can have this name.
    static let toolsKey = "\u{1f}tools"
    static func line(_ owner: String, _ line: String) -> String { owner + "\u{1f}" + line }
    /// While something is looked for, what was found is in view.
    var narrowed: Bool { filter != .all || !search.trimmingCharacters(in: .whitespaces).isEmpty }
    func open(_ key: String, low: Bool = false) -> Binding<Bool> {
        Binding(get: { self.narrowed || self.closed.contains(key) == low }, set: { on in
            guard !self.narrowed else { return }
            if on == low { self.closed.insert(key) } else { self.closed.remove(key) }
            self.keep()
        })
    }
    func all(open: Bool) {
        guard !narrowed else { return }
        let tree = overview.tree()
        closed = open ? Set(tree.map { Self.low($0.owner) } + [Self.low(Self.toolsKey)]) : Set([Self.toolsKey] + tree.flatMap { b in [b.owner] + b.lines.map { Self.line(b.owner, $0.name) } }); keep()
    }
    private func keep() { defaults.set(closed.sorted(), forKey: Self.closedKey) }
}

enum BoardText {
    static func ago(_ at: Int?, now: Date = Date()) -> String? {
        guard let at, at > 0 else { return nil }
        guard now.timeIntervalSince1970 - Double(at) >= 60 else { return String(localized: "刚刚") }
        let f = RelativeDateTimeFormatter(); f.unitsStyle = .short
        return f.localizedString(for: Date(timeIntervalSince1970: Double(at)), relativeTo: now)
    }
    static func git(_ git: ProjectOverview.Git) -> String? {
        switch git {
        case .unknown: return nil
        case .exempt: return String(localized: "不用 Git")
        case .outside: return String(localized: "没进 Git")
        case .work(let dirty, let ahead):
            return [dirty > 0 ? String(localized: "未提交 \(dirty)") : nil, ahead > 0 ? String(localized: "未推送 \(ahead)") : nil].compactMap { $0 }.joined(separator: " · ")
        case .committed: return String(localized: "已提交")
        case .pushed: return String(localized: "已提交并推送")
        }
    }
    static func color(_ git: ProjectOverview.Git) -> Color {
        switch git { case .outside, .work: return .orange; case .pushed: return .green; default: return .secondary }
    }
    static func filter(_ f: ProjectOverview.Filter) -> String {
        switch f { case .all: return String(localized: "全部"); case .often: return String(localized: "常用"); case .loose: return String(localized: "待收尾") }
    }
    static func machine(_ m: ProjectOverview.Machine?) -> String { m.map { $0.title.isEmpty ? String(localized: "另一台 Mac") : $0.title } ?? String(localized: "另一台 Mac") }
}

struct ProjectBoardView: View {
    @ObservedObject var model: ProjectBoardModel
    let sessions: [SessionSummary]
    let show: (SessionSummary) -> Void
    @State private var asOf = Date()

    var body: some View {
        HSplitView {
            VStack(spacing: 0) {
                bar
                Divider()
                tree
            }.frame(minWidth: 380, idealWidth: 480, maxWidth: .infinity, maxHeight: .infinity)
            Group {
                if let item = model.overview.items.first(where: { $0.id == model.selected }) { ProjectDetail(model: model, item: item, sessions: sessions, show: show).id(item.id) }
                else { Text("选一个项目，看它的版本、代码和会话。").foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity) }
            }.frame(minWidth: 320, idealWidth: 400, maxWidth: .infinity, maxHeight: .infinity)
        }
        // A TimelineView wrapping a DisclosureGroup inside a macOS List can trap
        // while SwiftUI expands its rows. Keep the clock outside the list.
        .task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(60))
                if !Task.isCancelled, model.tools != nil { asOf = Date() }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in asOf = Date() }
    }
    private var bar: some View {
        HStack(spacing: 10) {
            Picker(selection: $model.filter) {
                ForEach(ProjectOverview.Filter.allCases, id: \.self) { f in Text(verbatim: BoardText.filter(f) + " \(model.overview.tree(f).reduce(0) { $0 + $1.all.count })").tag(f) }
            } label: { EmptyView() }.pickerStyle(.segmented).fixedSize()
            Spacer(minLength: 0)
            TextField("找项目", text: $model.search).textFieldStyle(.roundedBorder).frame(minWidth: 80, maxWidth: 160)
            Group {
            Button { model.all(open: true) } label: { Image(systemName: "rectangle.expand.vertical") }.help(Text("全部展开")).accessibilityLabel(Text("全部展开"))
            Button { model.all(open: false) } label: { Image(systemName: "rectangle.compress.vertical") }.help(Text("全部收起")).accessibilityLabel(Text("全部收起"))
            }.disabled(model.narrowed)
        }.padding(10)
    }
    @ViewBuilder private var tree: some View {
        let businesses = model.overview.tree(model.filter, matching: model.search)
        if businesses.isEmpty && !model.hasOtherRows {
            Text(verbatim: empty).foregroundStyle(.secondary).multilineTextAlignment(.center).padding().frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            List(selection: $model.selected) {
                ForEach(businesses) { b in
                    DisclosureGroup(isExpanded: model.open(b.owner)) {
                        ForEach(b.lines, id: \.name) { line in
                            DisclosureGroup(isExpanded: model.open(ProjectBoardModel.line(b.owner, line.name))) { rows(line.items) } label: { fold(line.name, line.items, bold: false) }
                        }
                        rows(b.rest)
                        if !b.low.isEmpty { DisclosureGroup(isExpanded: model.open(ProjectBoardModel.low(b.owner), low: true)) { rows(b.low) } label: { fold(String(localized: "低频"), b.low, bold: false) } }
                    } label: { fold(b.owner.isEmpty ? String(localized: "其他") : b.owner, b.all, bold: true) }
                }
                if !model.narrowed, !model.overview.found.isEmpty { foundRows }
                if !model.narrowed {
                    if let tools = model.tools { toolRows(tools) }
                    else if model.toolRecord == .invalid {
                        HStack {
                            Text("Mac 工具").fontWeight(.semibold)
                            Spacer()
                            Text("待重新核对").font(.caption.weight(.medium)).foregroundStyle(.orange)
                        }.accessibilityElement(children: .combine)
                    }
                }
            }.listStyle(.inset)
        }
    }
    private var foundRows: some View {
        Section {
            ForEach(model.overview.found) { f in
                HStack(spacing: 8) {
                    VStack(alignment: .leading, spacing: 2) { Text(verbatim: f.name).lineLimit(1); Text(verbatim: (f.path as NSString).abbreviatingWithTildeInPath).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle) }
                    Spacer(minLength: 6)
                    Menu("加入") {
                        ForEach(model.overview.owners, id: \.self) { owner in Button { model.decide(f, join: owner) } label: { Text(verbatim: owner) } }
                        Button("其他") { model.decide(f, join: "") }
                    }.fixedSize()
                    Button("不是项目") { model.decide(f, join: nil) }
                }.padding(.vertical, 3)
            }
            if model.undecided { Text("没能保存，请再试一次。").font(.caption).foregroundStyle(.red) }
        } header: { Text("发现的项目") }
    }
    @ViewBuilder private func toolRows(_ tools: ToolReport) -> some View {
        comparisons(tools, at: max(asOf, Date()))
    }
    private func comparisons(_ tools: ToolReport, at now: Date) -> some View {
        let others = tools.rows.filter { $0.kind != "agent" }
        let historical = !tools.recent(at: now) || !tools.referenceMatched
        return DisclosureGroup(isExpanded: model.open(ProjectBoardModel.toolsKey)) {
            if !tools.current(at: now) {
                Text("版本记录未核实或已过期，以下为上次记录。").font(.caption).foregroundStyle(.secondary)
            }
            ForEach(tools.rows.filter { $0.kind == "agent" }) { ToolBoardRow(row: $0, historical: historical) }
            if !others.isEmpty { DisclosureGroup(isExpanded: model.open(ProjectBoardModel.low(ProjectBoardModel.toolsKey), low: true)) { ForEach(others) { ToolBoardRow(row: $0, historical: historical) } } label: { toolFold(String(localized: "其他工具"), others, warning: tools.warning(at: now, rows: others), bold: false) } }
        } label: {
            VStack(alignment: .leading, spacing: 0) {
                toolFold(String(localized: "Mac 工具"), tools.rows, warning: tools.warning(at: now), bold: true)
                if let date = tools.date { Text("上次核对：\(date.formatted(.relative(presentation: .named)))").font(.caption).foregroundStyle(.secondary) }
            }
        }
    }
    private func toolFold(_ title: String, _ rows: [ToolReport.Row], warning: String?, bold: Bool) -> some View {
        return HStack(spacing: 6) {
            Text(verbatim: title).fontWeight(bold ? .semibold : .medium)
            Text(verbatim: "\(rows.count)").foregroundStyle(.secondary).monospacedDigit()
            Spacer(minLength: 4)
            if let warning { Text(verbatim: warning).font(.caption.weight(.medium)).foregroundStyle(.orange) }
        }.padding(.vertical, 3)
    }
    private var empty: String {
        if !model.loaded { return String(localized: "正在读取…") }
        if model.failed { return String(localized: "项目清单没读到，会自动重试。") }
        if model.overview.items.isEmpty { return String(localized: "还没有项目。在 iPhone 的「项目」里新建或加入，这里会一起显示。") }
        let unread = model.overview.items.filter(\.unread).count
        guard model.filter == .loose, model.search.isEmpty else { return String(localized: "没有找到项目。") }
        return unread > 0 ? String(localized: "还有 \(unread) 个项目没读到 Git 状态，不在这里。") : String(localized: "没有要收尾的。")
    }
    private func rows(_ items: [ProjectOverview.Item]) -> some View {
        ForEach(items) { ProjectBoardRow(item: $0, overview: model.overview, running: running($0).count).tag($0.id) }
    }
    private func running(_ item: ProjectOverview.Item) -> [SessionSummary] { sessions.filter { $0.state == "running" && item.sessions.contains($0.id) } }
    private func fold(_ title: String, _ items: [ProjectOverview.Item], bold: Bool) -> some View {
        let loose = items.filter(\.loose).count
        return HStack(spacing: 6) {
            Text(verbatim: title).fontWeight(bold ? .semibold : .medium)
            Text(verbatim: "\(items.count)").foregroundStyle(.secondary).monospacedDigit()
            Spacer(minLength: 4)
            if loose > 0 { Text("待收尾 \(loose)").font(.caption.weight(.medium)).foregroundStyle(.orange) }
        }.padding(.vertical, 3)
    }
}

/// A tool: its version, and whether every Mac has it.
private struct ToolBoardRow: View {
    let row: ToolReport.Row
    let historical: Bool
    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(verbatim: row.name).lineLimit(1)
                Spacer(minLength: 6)
                if let v = row.version { Text(verbatim: v).font(.system(.callout, design: .monospaced)).lineLimit(1) }
            }
            Text(verbatim: historical && !row.odd ? String(localized: "待重新核对") : row.line).font(.caption).foregroundStyle(!historical && row.odd ? Color.orange : .secondary).lineLimit(2)
        }.padding(.vertical, 3).accessibilityElement(children: .combine)
    }
}
private struct ProjectBoardRow: View {
    let item: ProjectOverview.Item
    let overview: ProjectOverview
    let running: Int
    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(verbatim: item.name).lineLimit(1)
                if running > 0 { Text("\(running) 个会话").font(.caption.weight(.medium)).foregroundStyle(Color.accentColor) }
                Spacer(minLength: 6)
                if let v = item.version?.text {
                    Text(verbatim: v).font(.system(.callout, design: .monospaced)).lineLimit(1)
                    if item.version?.number != nil, let d = item.version?.declared { Text(verbatim: "→ " + d).font(.system(.callout, design: .monospaced)).foregroundStyle(Color.accentColor).lineLimit(1).help(Text("文件里写的是 \(d)，还没打标签")) }
                    else if let n = item.version?.since, n > 0 { Text(verbatim: "+\(n)").font(.system(.caption, design: .monospaced)).foregroundStyle(.secondary).help(Text("之后又提交 \(n) 次")) }
                } else if item.unmarked { Text("未标版").font(.caption).foregroundStyle(.secondary) }
            }
            standing.font(.caption).lineLimit(1)
        }.padding(.vertical, 3).accessibilityElement(children: .combine)
    }
    private var standing: Text {
        var parts: [Text] = []
        parts.append(Text(verbatim: BoardText.machine(overview.machine(item.shown?.host ?? item.home))).foregroundStyle(.secondary))
        if let c = item.shown {
            if let g = BoardText.git(c.git) { parts.append(Text(verbatim: g).foregroundStyle(BoardText.color(c.git))) }
            if let ago = BoardText.ago(c.commitAt) { parts.append(Text(verbatim: ago).foregroundStyle(.secondary)) }
        }
        return parts.dropFirst().reduce(parts[0]) { $0 + Text(verbatim: " · ").foregroundStyle(.secondary) + $1 }
    }
}

private struct ProjectDetail: View {
    @ObservedObject var model: ProjectBoardModel
    let item: ProjectOverview.Item
    let sessions: [SessionSummary]
    let show: (SessionSummary) -> Void
    @State private var logOpen = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: item.name).font(.title2.bold()).textSelection(.enabled)
                    let place = [item.owner, item.group ?? ""].filter { !$0.isEmpty }.joined(separator: " › ")
                    if !place.isEmpty { Text(verbatim: place).foregroundStyle(.secondary) }
                    if let goal = item.goal { Text(verbatim: goal).fixedSize(horizontal: false, vertical: true) }
                    if item.localOnly { Label("资料不离开主力机", systemImage: "lock").font(.caption).foregroundStyle(.secondary) }
                }
                version
                mine
                if !item.copies.isEmpty { section("代码") { ForEach(item.copies) { copy($0) } } }
                else { Text("还没有哪台 Mac 报告过它的代码。在 iPhone 上打开「项目」，会把别的 Mac 的状态带到这里。").foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
            }.padding(18).frame(maxWidth: .infinity, alignment: .leading)
        }
    }
    @ViewBuilder private var version: some View {
        if let v = item.version, let text = v.text {
            section("版本") {
                Text(verbatim: text).font(.system(.title3, design: .monospaced).weight(.semibold)).textSelection(.enabled)
                if v.number != nil {
                    let since = v.since.map { $0 > 0 ? String(localized: "之后又提交 \($0) 次") : String(localized: "之后没有新提交") }
                    Text(verbatim: [BoardText.ago(v.at).map { String(localized: "标版：\($0)") }, since].compactMap { $0 }.joined(separator: " · ")).font(.callout).foregroundStyle(.secondary)
                    if let d = v.declared { Text("文件里写的是 \(d)，还没打标签").font(.callout).foregroundStyle(.secondary) }
                } else { Text("这是文件里写的版本，还没打过标签").font(.callout).foregroundStyle(.secondary) }
                if let at = v.checkout { Text("当前分支停在 \(at)，还没有最新版的代码").font(.callout).foregroundStyle(.orange) }
                log
            }
        } else if item.unmarked {
            section("版本") {
                Text("未标版").font(.title3.weight(.semibold))
                Text("仓库里还没有版本标签。发布时打一个标签（例如 v1.0.0），这里就会显示。").font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                log
            }
        }
    }
    @ViewBuilder private var log: some View {
        // Read from this Mac's own copy.
        if item.copies.contains(where: { $0.seenAt == nil }) {
            DisclosureGroup("版本和提交记录", isExpanded: $logOpen) {
                if let l = model.logs[item.id] {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(l.versions.prefix(10)) { line(Text(verbatim: $0.text).font(.system(.callout, design: .monospaced)), $0.at) }
                        if !l.versions.isEmpty { Divider() }
                        ForEach(l.commits.prefix(20)) { line(Text(verbatim: $0.text).font(.callout), $0.at) }
                    }.padding(.top, 4)
                } else if model.unread.contains(item.id) { Text("没读到记录。合上再展开会重读。").foregroundStyle(.secondary) }
                else { ProgressView().controlSize(.small) }
            }.onChange(of: logOpen) { _, on in if on { model.readLog(item.id) } }
        }
    }
    private func line(_ text: Text, _ at: Int) -> some View {
        HStack(alignment: .firstTextBaseline) { text.lineLimit(1).truncationMode(.tail); Spacer(minLength: 8); Text(verbatim: BoardText.ago(at) ?? "").font(.caption).foregroundStyle(.secondary).fixedSize() }
    }
    @ViewBuilder private var mine: some View {
        let all = sessions.filter { item.sessions.contains($0.id) && ["running", "exited"].contains($0.state) }
        if !all.isEmpty { section("这台 Mac 上的会话") { ForEach(all) { SessionLine(session: $0, show: show) } } }
    }
    private func copy(_ c: ProjectOverview.Copy) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Text(verbatim: BoardText.machine(model.overview.machine(c.host))).fontWeight(.semibold)
                if c.host == item.home { Text("主力机").font(.caption).padding(.horizontal, 6).padding(.vertical, 1).background(.quaternary, in: Capsule()) }
                Spacer(minLength: 0)
                // What another Mac was like when a phone read it, never as if it were now.
                if let at = c.seenAt { Text("\(BoardText.ago(at) ?? "")读到的").font(.caption).foregroundStyle(.secondary) }
            }
            if let g = BoardText.git(c.git) { Text(verbatim: g).foregroundStyle(BoardText.color(c.git)) }
            if c.behind > 0 { Text("远端还有 \(c.behind) 个提交没拉下来（按上次拉取时算）").font(.callout).foregroundStyle(.orange) }
            if c.remote == false, c.git != .exempt { Text("没有远端仓库").font(.callout).foregroundStyle(.orange) }
            let more = [c.version?.text, c.branch, BoardText.ago(c.commitAt)].compactMap { $0 }.joined(separator: " · ")
            if !more.isEmpty { Text(verbatim: more).font(.callout).foregroundStyle(.secondary).textSelection(.enabled) }
            if let path = c.path {
                Text(verbatim: HelperText.home(path)).font(.system(.caption, design: .monospaced)).foregroundStyle(.secondary).textSelection(.enabled)
                HStack {
                    Button("在访达中显示") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)]) }
                    Button("在终端中打开") { NSWorkspace.shared.open([URL(fileURLWithPath: path)], withApplicationAt: URL(fileURLWithPath: "/System/Applications/Utilities/Terminal.app"), configuration: .init()) }
                }.controlSize(.small)
            }
        }.padding(10).frame(maxWidth: .infinity, alignment: .leading).background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 8))
    }
    private func section(_ title: LocalizedStringKey, @ViewBuilder _ content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 6) { Text(title).font(.headline); content() }
    }
}

struct SessionLine: View {
    let session: SessionSummary
    let show: (SessionSummary) -> Void
    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: session.activity == "waiting" ? "hand.raised.fill" : session.state == "running" ? "terminal.fill" : "terminal")
                .foregroundStyle(session.activity == "waiting" ? Color.orange : session.state == "running" ? Color.accentColor : Color.secondary)
            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: "\(String(format: "%02d", session.number)) \(session.title)").lineLimit(1)
                Text(verbatim: [name, state, HelperText.home(session.cwd)].joined(separator: " · ")).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            }
            Spacer(minLength: 6)
            Button("打开") { show(session) }.controlSize(.small).disabled(session.state != "running" && session.state != "exited")
        }.padding(.vertical, 2)
    }
    private var name: String { ["claude": "Claude Code", "codex": "Codex", "agy": "Antigravity", "kimi": "Kimi Code", "minimax": "MiniMax Code"][session.agent] ?? String(localized: "终端") }
    private var state: String {
        if session.state != "running" { return String(localized: "已结束") }
        switch session.activity {
        case "waiting": return String(localized: "等你处理")
        case "working": return String(localized: "正在做")
        case "done": return String(localized: "已完成")
        default: return String(localized: "已打开")
        }
    }
}

/// The Macs: what the owner calls each, this one's load, the others as last read.
struct MachinesView: View {
    @ObservedObject var model: ProjectBoardModel
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(verbatim: "Mac").font(.title2.bold())
            ForEach(model.overview.machines) { mac in card(mac) }
            Text("标签在 iPhone 的「项目」里点一台 Mac 来改。CPU 是最近 2 分钟的平均使用率。别的 Mac 的情况由 iPhone 或工具箱带过来，所以带着时间。").font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }
    private func card(_ mac: ProjectOverview.Machine) -> some View {
        let here = model.overview.items.filter { $0.copies.contains { $0.host == mac.id } }, loose = here.filter { $0.copies.contains { $0.host == mac.id && $0.loose } }
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: mac.isThis ? "desktopcomputer.and.arrow.down" : "desktopcomputer").foregroundStyle(.secondary)
                Text(verbatim: BoardText.machine(mac)).font(.headline)
                if !mac.label.isEmpty, !mac.name.isEmpty { Text(verbatim: mac.name).foregroundStyle(.secondary) }
                Spacer(minLength: 0)
                if mac.isThis { Text("就是这台").font(.caption).foregroundStyle(.secondary) }
                else if let ago = BoardText.ago(mac.seenAt) { Text("\(ago)读到的").font(.caption).foregroundStyle(.secondary) }
                else { Text("还没读到过").font(.caption).foregroundStyle(.secondary) }
            }
            if mac.isThis, let l = model.load {
                HStack(spacing: 14) {
                    meter("CPU", l.cpu.map { "\($0 / 10)%" }, red: l.alerts.contains("cpu"), yellow: (l.cpu ?? 0) >= 700)
                    meter(String(localized: "内存"), l.memory.map { "\($0 / 10)%" }, red: l.alerts.contains("memory") || (l.memory ?? 0) >= 900, yellow: (l.memory ?? 0) >= 800)
                    meter(l.outside == nil ? String(localized: "硬盘剩") : String(localized: "内置剩"), l.diskFree.map { ByteCountFormatter.string(fromByteCount: Int64($0), countStyle: .file) }, red: l.alerts.contains("disk"), yellow: (l.diskFree ?? .max) < 40_000_000_000)
                    if let n = l.outside { meter(String(localized: "外接剩"), ByteCountFormatter.string(fromByteCount: Int64(n), countStyle: .file), red: false, yellow: false) }
                }
            }
            if !here.isEmpty {
                HStack(spacing: 6) {
                    Text("\(here.count) 个项目的代码在这里").foregroundStyle(.secondary)
                    if !loose.isEmpty { Text("待收尾 \(loose.count)").foregroundStyle(.orange) }
                }.font(.callout)
            }
        }.padding(12).frame(maxWidth: .infinity, alignment: .leading).background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 10))
    }
    private func meter(_ name: String, _ value: String?, red: Bool, yellow: Bool) -> some View {
        HStack(spacing: 5) {
            Image(systemName: value == nil ? "minus.circle" : red ? "xmark.circle.fill" : yellow ? "exclamationmark.circle.fill" : "checkmark.circle.fill").foregroundStyle(value == nil ? Color.secondary : red ? .red : yellow ? .orange : .green)
            Text(verbatim: name + " " + (value ?? "—")).monospacedDigit()
        }.accessibilityElement(children: .combine)
    }
}
