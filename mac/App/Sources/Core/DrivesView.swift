import AppKit
import SwiftUI
import VibeHostCore

/// Drives plugged into this Mac and shared ones from another, with what is left on them now (docs/DISK.md).
@MainActor final class DrivesModel: ObservableObject {
    struct Row: Equatable, Identifiable { var id: String, name: String, state: String, shared: Bool; var total: Int64?, free: Int64?, path: String? }
    @Published private(set) var rows: [Row] = []
    func follow() async {
        while !Task.isCancelled {
            let next = await Self.read()
            if !Task.isCancelled, next != rows { rows = next }
            try? await Task.sleep(for: .seconds(5))
        }
    }
    nonisolated static func read() async -> [Row] {
        let (here, links) = await Task.detached(priority: .utility) { (ExternalDrives.here(), ExternalDrives.linked()) }.value
        var out = here.map { Row(id: $0.id, name: $0.name, state: $0.state, shared: false, total: $0.total, free: $0.free, path: $0.path) }
        for link in links {
            let space = await ExternalDrives.space(of: link)
            out.append(Row(id: link.path, name: link.name, state: "ready", shared: true, total: space?.total, free: space?.free, path: link.path))
        }
        return out
    }
}
struct DrivesView: View {
    @StateObject private var model = DrivesModel()
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !model.rows.isEmpty { Text("外接硬盘").font(.headline) }
            ForEach(model.rows) { row in
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        Image(systemName: row.shared ? "externaldrive.connected.to.line.below" : "externaldrive").foregroundStyle(.secondary)
                        Text(verbatim: row.name).fontWeight(.medium)
                        Text(verbatim: place(row)).foregroundStyle(row.state == "ready" ? AnyShapeStyle(.secondary) : AnyShapeStyle(.orange))
                        Spacer(minLength: 0)
                        if let free = row.free, let total = row.total { Text("剩 \(size(free))，共 \(size(total))").monospacedDigit() }
                        else if row.state != "ready", let total = row.total { Text(verbatim: size(total)).foregroundStyle(.secondary) }
                        if let path = row.path { Button("在访达中打开") { NSWorkspace.shared.open(URL(fileURLWithPath: path, isDirectory: true)) } }
                    }
                    if let free = row.free, let total = row.total, total > 0 { ProgressView(value: 1 - Double(free) / Double(total)) }
                }.padding(12).background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 10))
            }
        }.task { await model.follow() }
    }
    private func size(_ n: Int64) -> String { ByteCountFormatter.string(fromByteCount: n, countStyle: .file) }
    private func place(_ row: DrivesModel.Row) -> String {
        switch row.state {
        case "locked": return String(localized: "已锁定，输入硬盘密码后才能用")
        case "blank": return String(localized: "还没有格式化")
        case "unmounted": return String(localized: "没有挂载")
        default: return row.shared ? String(localized: "共享盘，已连接") : String(localized: "插在这台 Mac 上")
        }
    }
}
