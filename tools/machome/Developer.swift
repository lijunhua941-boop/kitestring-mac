import SwiftUI
import UniformTypeIdentifiers

struct DevResult: Decodable {
  let Name: String, Route: String, Message: String, OK: Bool
}
struct DevResponse: Decodable {
  let Error: String?, Results: [DevResult]?
}
struct DeveloperView: View {
  @ObservedObject var h: Home
  @State var app: URL?
  @State var target = "all"
  @State var busy = false
  @State var results: [DevResult] = []
  @State var task = ""
  @State var confirm = false
  @State var copied = false
  @State var clients = ""
  var executable: String {
    Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/HomeBridge").path
  }
  func invoke(_ command: String) {
    guard let app else { return }
    let exe = executable
    let operation = [command, app.path, "--to", target]
    results = []
    busy = true
    DispatchQueue.global().async {
      let (_, data) = run(exe, operation)
      let response = try? JSONDecoder().decode(DevResponse.self, from: data)
      DispatchQueue.main.async {
        busy = false
        if let values = response?.Results {
          results = values
        } else {
          h.error = response?.Error ?? "无法读取部署结果"
        }
      }
    }
  }
  var body: some View {
    VStack(alignment: .leading, spacing: 13) {
      Text("开发与部署").font(.title2.bold())
      Text("一次构建，分发给选择的 Mac。自动检查签名与架构，更新前保留旧版本。").foregroundStyle(.secondary)
      VStack(alignment: .leading, spacing: 12) {
        HStack {
          Image(systemName: "shippingbox.fill").font(.title2).foregroundStyle(.teal)
          Text(app?.lastPathComponent ?? "选择一个已签名的 .app").lineLimit(1)
          Spacer()
          Button("选择应用…") {
            let panel = NSOpenPanel()
            panel.allowedContentTypes = [.applicationBundle]
            panel.allowsMultipleSelection = false
            panel.canChooseDirectories = false
            if panel.runModal() == .OK {
              app = panel.url
              results = []
            }
          }
        }
        Picker("部署目标", selection: $target) {
          Text("全部已知 Mac（含本机）").tag("all")
          Text(h.name + " · 本机").tag("local")
          ForEach(h.peers) { p in Text(p.Name + " · " + String(p.ID.prefix(6))).tag(p.ID) }
        }
        HStack {
          Button("检查版本") { invoke("version") }
          Button("安装或更新") {
            task = "deploy"
            confirm = true
          }.buttonStyle(.borderedProminent)
          Button("回滚上一版") {
            task = "rollback"
            confirm = true
          }
          if busy {
            ProgressView().controlSize(.small)
            Text("正在处理…")
          }
        }.disabled(app == nil || !h.enabled)
      }.disabled(busy).card()
      if !h.enabled { Text("加入家庭并打开共享后即可部署。").foregroundStyle(.secondary) }
      ForEach(results.indices, id: \.self) { i in
        let r = results[i]
        HStack {
          Image(systemName: r.OK ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
            .foregroundStyle(r.OK ? Color.teal : Color.orange)
          Text(r.Name).bold()
          Text(r.Route).foregroundStyle(.secondary)
          Spacer()
          Text(r.Message).textSelection(.enabled)
        }
      }
      Divider()
      HStack {
        Text("Codex 与 Claude Code").font(.headline)
        Spacer()
        Button("注册 MCP") {
          let exe = executable
          clients = "正在检查客户端…"
          DispatchQueue.global().async {
            let (_, d) = run(exe, ["connect-ai"])
            DispatchQueue.main.async { clients = String(decoding: d, as: UTF8.self) }
          }
        }
        Button(copied ? "已复制" : "复制终端命令") {
          let b = NSPasteboard.general
          b.clearContents()
          b.setString(
            "MH='" + executable.replacingOccurrences(of: "'", with: "'\\''") + "'\n\"$MH\" list",
            forType: .string)
          copied = true
        }
      }
      if !clients.isEmpty { Text(clients).foregroundStyle(.teal) }
      Text("点「注册 MCP」将工具加入本机 Codex 和 Claude Code 的用户配置，重启客户端后生效。").font(.callout)
      Text("用 files 查找文件，用 run 执行命令。screen-check 检查屏幕连接，screen 会自动阻止循环。先复制命令到终端，再用 \"$MH\" help 查看用法。")
        .foregroundStyle(.secondary).textSelection(.enabled)
      ForEach(h.peers) { p in
        HStack {
          VStack(alignment: .leading) {
            Text(p.Name + " · " + String(p.ID.prefix(6))).bold().textSelection(.enabled)
            Text("macOS " + (p.OS ?? "—") + " · " + (p.Arch ?? "—")).foregroundStyle(.secondary)
          }
          Spacer()
          Text(p.SSH == true ? "SSH 可用" : "远程登录未开")
          Text(p.Screen == true ? "屏幕可用" : "屏幕未开")
          Button("复制 SSH 配对命令") {
            let b = NSPasteboard.general
            b.clearContents()
            b.setString(
              "'" + executable.replacingOccurrences(of: "'", with: "'\\''") + "' ssh-setup --to "
                + p.ID.filter { $0.isHexDigit || $0 == "-" }, forType: .string)
          }.disabled(p.SSH != true)
        }.font(.callout)
      }
      Text("远程命令首次使用时，在系统终端对每个目标执行一次 SSH 配对。文件和应用部署不依赖 SSH。").font(.caption).foregroundStyle(
        .secondary)
    }.alert(task == "deploy" ? "安装或更新应用？" : "回滚应用？", isPresented: $confirm) {
      Button("取消", role: .cancel) {}
      Button("继续") { invoke(task) }
    } message: {
      Text(
        (app?.lastPathComponent ?? "") + " · " + (target == "all" ? "所有已知 Mac，包含本机" : target)
          + "。离线设备将报告失败，恢复在线后可重试。")
    }
  }
}
