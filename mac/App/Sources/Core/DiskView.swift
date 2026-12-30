import SwiftUI
import VibeHostCore

/// 「硬盘」 of this Mac (docs/DISK.md): the same list as on the phone, one confirmation. The other Macs' are on the phone.
struct DiskReport: Decodable, Equatable {
    struct Item: Decodable, Equatable, Identifiable { var id: String, rule: String, name: String, path: String; var bytes: Int, used: Int; var action: String, pick: Bool, why: String; var note: String? }
    struct Plan: Decodable, Equatable { var id: String, at: Int, limited: Bool, items: [Item] }
    struct Entry: Decodable, Equatable { struct Outcome: Decodable, Equatable { var state: String }; var at: Int, auto: Bool, freed: Int; var items: [Outcome]; var partial: Bool? }
    var total: Int, free: Int, auto: Bool, running: Bool
    var plan: Plan?, log: [Entry]?, issue: String?, keep: Int?, stopped: [String]?
    var capacityKnown: Bool { total > 0 && free >= 0 && free <= total }
    var checked: Self {
        var result = self
        if !capacityKnown || plan.map({ !$0.valid }) == true {
            result.plan = nil
            result.issue = issue ?? "unknown"
        }
        result.log = log?.filter { $0.freed >= 0 && $0.at > 0 && $0.at < 253402300800 }
        return result
    }
}
private extension DiskReport.Plan {
    var valid: Bool {
        guard !id.isEmpty, at > 0, at < 253402300800, items.count <= 800 else { return false }
        var ids = Set<String>(), bytes = 0
        for item in items {
            guard !item.id.isEmpty, ids.insert(item.id).inserted, item.bytes >= 0, item.bytes <= Int.max - bytes,
                  ["delete", "trash", "erase"].contains(item.action) else { return false }
            bytes += item.bytes
        }
        return true
    }
}
@MainActor final class DiskViewModel: ObservableObject {
    @Published private(set) var report: DiskReport?
    @Published var ticked: Set<String> = []
    @Published var problem: String?
    @Published private(set) var busy = false
    private var shown: String?
    @Published private(set) var stale = false
    private(set) var reading = false
    private var checked = ContinuousClock.now
    var needsRefresh: Bool {
        report?.running == true || (stale && report != nil) || checked.duration(to: .now) >= .seconds(60)
    }
    private var revision = 0
    var canChoose: Bool { !stale && report?.running == false && report?.issue == nil }
    private let ask: ([String: Any]) throws -> Data
    init(ask: @escaping ([String: Any]) throws -> Data = KiteHelper.disk) { self.ask = ask }
    var chosen: [DiskReport.Item] { (report?.plan?.items ?? []).filter { ticked.contains($0.id) } }
    var freed: Int { chosen.filter { $0.action != "trash" }.reduce(0) { $0 + $1.bytes } }
    func rules(advised: Bool) -> [(rule: String, items: [DiskReport.Item])] {
        Dictionary(grouping: (report?.plan?.items ?? []).filter { $0.pick == advised }, by: \.rule).map { (rule: $0.key, items: $0.value) }
            .sorted { ($0.items.reduce(0) { $0 + $1.bytes }, $1.rule) > ($1.items.reduce(0) { $0 + $1.bytes }, $0.rule) }
    }
    func call(_ params: [String: Any]) {
        let read = params["action"] as? String == "status"
        guard !busy, !read || !reading else { return }
        if read { reading = true } else { busy = true }
        revision &+= 1
        let ticket = revision, ask = self.ask
        DispatchQueue.global(qos: .userInitiated).async {
            let reply = Result { try JSONDecoder().decode(DiskReport.self, from: try ask(params)) }
            DispatchQueue.main.async {
                if read { self.reading = false } else { self.busy = false }
                guard ticket == self.revision else { return }
                self.checked = .now
                switch reply {
                case .success(let r): self.stale = false; self.take(r)
                case .failure(let e):
                    self.stale = true
                    if !read { self.problem = hostErrorMessage(e) }
                }
            }
        }
    }
    func take(_ r: DiskReport) {
        report = r.checked
        if let p = report?.plan, p.id != shown { shown = p.id; ticked = Set(p.items.filter(\.pick).map(\.id)) }
    }
    /// What the owner is asked about is what goes, whatever arrives while the question is up.
    struct Offer { var plan: String, ids: [String], freed: Int }
    var offer: Offer? { !canChoose || busy || chosen.isEmpty ? nil : report?.plan.map { Offer(plan: $0.id, ids: chosen.map(\.id), freed: freed) } }
    func clean(_ offer: Offer) { guard canChoose else { return }; call(["action": "clean", "plan": offer.plan, "ids": offer.ids]) }
}
struct DiskView: View {
    @StateObject private var model = DiskViewModel()
    @State private var offer: DiskViewModel.Offer?
    private let timer = Timer.publish(every: 3, on: .main, in: .common).autoconnect()
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("硬盘").font(.title2.bold())
            DrivesView()
            if let r = model.report {
                HStack {
                    if r.capacityKnown && !model.stale { Text("剩 \(size(r.free))，共 \(size(r.total))").font(.headline) }
                    Spacer()
                    if model.stale { Button("重新查看") { model.call(["action": "status"]) } }
                    else if r.running { ProgressView().controlSize(.small); Text("正在后台查看或清理…").foregroundStyle(.secondary) }
                    else { if let ago = BoardText.ago(r.plan?.at) { Text("上次查看：\(ago)").foregroundStyle(.secondary) }; Button("重新查看") { model.call(["action": "scan"]) }.disabled(model.busy) }
                }
                if r.capacityKnown && !model.stale { ProgressView(value: 1 - Double(r.free) / Double(r.total)) }
                if model.stale || !r.capacityKnown || r.issue == "unknown" { Text("暂时无法确认硬盘状态。").foregroundStyle(.orange) }
                else if r.issue == "slow" { Text("清理耗时较长，仍在等待结果。").foregroundStyle(.orange) }
                else if r.issue == "stalled" { Text("任务长时间没有进展，尚未确认完成。").foregroundStyle(.orange) }
                else if r.issue != nil { Text("上次任务未完成，请重新查看硬盘。").foregroundStyle(.orange) }
                if model.canChoose, r.plan != nil {
                    section("建议清理", model.rules(advised: true)); section("由你决定", model.rules(advised: false))
                    Button { offer = model.offer } label: { Text("清理 \(size(model.freed))") }.buttonStyle(.borderedProminent).disabled(model.chosen.isEmpty || model.busy)
                        .confirmationDialog("清理选中的 \(offer?.ids.count ?? 0) 项？", isPresented: Binding(get: { offer != nil }, set: { if !$0 { offer = nil } }), presenting: offer) { offer in Button("清理", role: .destructive) { model.clean(offer) } } message: { offer in Text("约腾出 \(size(offer.freed))，删除后不能恢复。") }
                    if r.plan?.limited == true { Text("没有允许读取「下载」等文件夹，那里没有查看。").font(.caption).foregroundStyle(.secondary) }
                }
                Toggle("每周自动清理能重建的缓存、旧日志和临时文件", isOn: Binding(get: { r.auto }, set: { model.call(["action": "auto", "on": $0]) })).disabled(model.busy || model.stale)
                if let down = r.stopped?.joined(separator: "、"), !down.isEmpty { Text("清理后有服务停了（\(down)），自动清理已关闭。处理好后重新打开。").foregroundStyle(.orange) }
                if let keep = r.keep {
                    Picker("内置硬盘至少留", selection: Binding(get: { keep }, set: { model.call(["action": "keep", "gb": $0]) })) {
                        Text("不设").tag(0)
                        ForEach(Set([50, 100, 200, keep]).subtracting([0]).sorted(), id: \.self) { Text(verbatim: "\($0) GB").tag($0) }
                    }.fixedSize().disabled(model.busy || model.stale)
                    if keep > 0 { Text("剩余不够时每小时检查一次，也会清掉 3 天没用的测试文件和模拟器数据，够了就停。项目文件不会自动删。").font(.caption).foregroundStyle(.secondary) }
                }
                ForEach(Array((r.log ?? []).prefix(5).enumerated()), id: \.offset) { _, e in
                    HStack { Text("腾出 \(size(e.freed))"); if e.partial == true { Text("部分记录").foregroundStyle(.orange) }; if e.auto { Text("自动").foregroundStyle(.secondary) }; Spacer(); Text(verbatim: BoardText.ago(e.at) ?? "").foregroundStyle(.secondary) }.font(.callout)
                }
            } else if model.stale {
                Text("暂时无法确认硬盘状态。")
                Button("重新查看") { model.call(["action": "status"]) }
            } else { ProgressView().controlSize(.small) }
        }
        .onChange(of: model.canChoose) { _, enabled in if !enabled { offer = nil } }
        .onAppear { model.call(["action": "status"]) }
        .onReceive(timer) { _ in if model.needsRefresh { model.call(["action": "status"]) } }
        .alert("提示", isPresented: Binding(get: { model.problem != nil }, set: { if !$0 { model.problem = nil } })) { Button("好") { model.problem = nil } } message: { Text(verbatim: model.problem ?? "") }
    }
    private func size(_ n: Int) -> String { ByteCountFormatter.string(fromByteCount: Int64(n), countStyle: .file) }
    @ViewBuilder private func section(_ title: LocalizedStringKey, _ rules: [(rule: String, items: [DiskReport.Item])]) -> some View {
        if !rules.isEmpty {
            Text(title).font(.headline)
            ForEach(rules, id: \.rule) { g in
                let ids = Set(g.items.map(\.id))
                DisclosureGroup {
                    ForEach(g.items.prefix(100)) { i in
                        HStack { Toggle(isOn: Binding(get: { model.ticked.contains(i.id) }, set: { if $0 { model.ticked.insert(i.id) } else { model.ticked.remove(i.id) } })) { VStack(alignment: .leading) { Text(verbatim: i.name).lineLimit(1).truncationMode(.middle); Text(verbatim: i.path).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle) } }; Spacer(); Text(verbatim: size(i.bytes)).monospacedDigit().foregroundStyle(.secondary) }
                    }
                } label: {
                    HStack { Toggle(isOn: Binding(get: { ids.isSubset(of: model.ticked) }, set: { if $0 { model.ticked.formUnion(ids) } else { model.ticked.subtract(ids) } })) { Text(verbatim: name(g.rule)) }; Spacer(); Text(verbatim: size(g.items.reduce(0) { $0 + $1.bytes })).monospacedDigit() }
                }
            }
        }
    }
    private func name(_ r: String) -> String {
        switch r {
        case "derived": return String(localized: "Xcode 编译缓存"); case "device_support": return String(localized: "旧系统的调试文件")
        case "cache": return String(localized: "下载缓存"); case "log": return String(localized: "旧日志"); case "temp": return String(localized: "临时文件")
        case "trash": return String(localized: "废纸篓"); case "installer": return String(localized: "旧安装包"); case "worktree": return String(localized: "用完的工作副本")
        case "build": return String(localized: "项目的旧构建"); case "simulator": return String(localized: "模拟器里的数据"); case "simulator_gone": return String(localized: "失效的模拟器")
        case "same": return String(localized: "重复的文件"); case "big": return String(localized: "很久没动的大文件")
        default: return String(localized: "其他")
        }
    }
}
