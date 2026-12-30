import ServiceManagement
import SwiftUI

struct HomeView: View {
  @ObservedObject var h: Home
  @State private var paste = ""
  @State private var copied = false
  @State private var page = 0
  @State private var confirm = false
  @State private var leave = false
  @State private var manualIPs = (prefs.stringArray(forKey: "tailHints") ?? []).joined(separator: ", ")
  @State private var savedIPs = false
  private let aliases = (try? JSONDecoder().decode([String:String].self,
    from: Data(contentsOf: base.appendingPathComponent("aliases.json")))) ?? [:]
  @State private var checkingScreen: String?
  @State private var screenNote = ""
  @State private var screenBlocked = false
  private struct Edge: Decodable { let From, To, State: String }
  private struct Check: Decodable {
    struct Decision: Decodable { let Allowed: Bool; let Message: String; let Connections: [Edge]? }
    let Error: String?
    let Screen: Decision?
  }
  func screen(_ peer: Peer, check: Bool) {
    guard checkingScreen == nil else { return }
    checkingScreen = peer.ID
    screenNote = ""
    let exe = Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/HomeBridge").path
    DispatchQueue.global().async {
      let (_, data) = run(exe, [check ? "screen-check" : "screen", "--to", peer.ID])
      let response = try? JSONDecoder().decode(Check.self, from: data)
      DispatchQueue.main.async {
        checkingScreen = nil
        screenBlocked = response?.Screen?.Allowed != true
        let result = response?.Screen?.Message ?? response?.Error ?? "暂时无法确认连接状态。"
        let paths = (response?.Screen?.Connections ?? []).map {
          $0.From + " → " + $0.To + ($0.State == "reserved" ? "（窗口已打开或正在连接）" : "")
        }
        screenNote = peer.Name + "  ·  " + result
        if check && !paths.isEmpty { screenNote += "\n当前连接    " + paths.joined(separator: "    ") }
      }
    }
  }
  func settings(_ suffix: String) {
    NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple." + suffix)!)
  }
  var body: some View {
    HStack(spacing: 0) {
      VStack(alignment: .leading, spacing: 20) {
        Image(systemName: "house.and.flag.fill").font(.system(size: 34)).foregroundStyle(.teal)
        Text("Mac Home").font(.title.bold())
        ForEach(0..<4, id: \.self) { i in
          Button {
            page = i
          } label: {
            Label(
              ["我的家庭", "本机共享", "开发与部署", "设置与权限"][i],
              systemImage: ["macmini", "externaldrive", "hammer", "gearshape"][i]
            ).frame(maxWidth: .infinity, alignment: .leading).padding(10).background(
              page == i ? Color.teal.opacity(0.16) : .clear, in: RoundedRectangle(cornerRadius: 9))
          }.buttonStyle(.plain)
        }
        Spacer()
        Text("TAILSCALE").font(.caption.bold()).foregroundStyle(.secondary)
        Text(h.enabled ? h.tailText : "等待加入家庭").font(.callout).foregroundStyle(.secondary)
        if h.enabled {
          ForEach(h.tailIPs.prefix(3), id: \.self) { ip in
            Text(ip).font(.caption.monospaced()).textSelection(.enabled)
          }
        }
        Divider()
        Button("退出 Mac Home") { NSApp.terminate(nil) }.buttonStyle(.plain).foregroundStyle(
          .secondary)
      }.frame(width: 158, alignment: .leading).padding(22).frame(maxHeight: .infinity).background(
        .thinMaterial)
      Divider()
      VStack(alignment: .leading, spacing: 18) {
        HStack {
          VStack(alignment: .leading, spacing: 5) {
            Text(h.name).font(.title2.bold()).lineLimit(1)
            Label(
              h.enabled ? "共享已开启  ·  \(h.peers.count) 台已连接" : "共享已关闭", systemImage: "circle.fill"
            ).font(.caption).foregroundStyle(h.enabled ? Color.teal : .secondary)
          }
          Spacer()
          if h.enabled {
            Button {
              h.error = ""
              h.lastAttempt = [:]
              h.refresh()
            } label: {
              Image(systemName: "arrow.clockwise")
            }.help("刷新设备与磁盘")
          }
          Toggle(
            "加入家庭",
            isOn: Binding(
              get: { h.enabled },
              set: { on in
                if on { if h.code.isEmpty { page = 0 } else { h.start() } } else { h.stop() }
              })
          ).toggleStyle(.switch).disabled(h.code.isEmpty)
        }
        Divider()
        if !h.error.isEmpty {
          HStack {
            Text(h.error).foregroundStyle(.orange)
            Spacer()
            Button("关闭") { h.error = "" }
          }
        }
        ScrollView {
          VStack(alignment: .leading, spacing: 16) {
            if page == 0 {
              family
            } else if page == 1 {
              sharing
            } else if page == 2 {
              DeveloperView(h: h)
            } else {
              options
            }
          }.frame(maxWidth: .infinity, alignment: .leading).padding(3)
        }
      }.padding(25).frame(maxWidth: .infinity, maxHeight: .infinity)
    }.frame(minWidth: 800, minHeight: 570)
      .alert("将这台 Mac 加入受信任的家庭？", isPresented: $confirm) {
        Button("取消", role: .cancel) {}
        Button("开启共享") {
          if paste.isEmpty { h.create() } else { h.join(paste) }
          paste = ""
        }
      } message: {
        Text(
          "只加入自己管理的 Mac。所有家庭成员都能读写和删除你选择共享的文件。首次使用时不共享文件、不允许远程部署应用。加入前请核对「本机共享」和「设置与权限」。")
      }
      .alert("清除本机家庭码？", isPresented: $leave) {
        Button("取消", role: .cancel) {}
        Button("清除", role: .destructive) {
          do {
            try FamilyKey.clear()
            prefs.removeObject(forKey: "localHints")
            prefs.removeObject(forKey: "tailHints")
            manualIPs = ""
            try? fm.removeItem(at: base.appendingPathComponent("members.json"))
            h.code = ""
            page = 0
          } catch { h.error = error.localizedDescription }
        }
      }
  }
  var family: some View {
    VStack(alignment: .leading, spacing: 16) {
      if h.code.isEmpty {
        Image(systemName: "desktopcomputer.and.macbook").font(.system(size: 46)).foregroundStyle(
          .teal
        ).padding(.top, 10)
        Text("让每一台 Mac 都在手边").font(.largeTitle.bold())
        Text("在第一台 Mac 创建家庭。其他 Mac 粘贴同一个家庭码，就能在访达和存储窗口里直接使用彼此的文件。").foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
        Button("创建家庭并开启共享") {
          paste = ""
          confirm = true
        }.buttonStyle(.borderedProminent).controlSize(.large)
        Divider().padding(.vertical, 6)
        Text("已有家庭").font(.headline)
        HStack {
          SecureField("粘贴家庭码", text: $paste).textFieldStyle(.roundedBorder)
          Button("加入家庭") { confirm = true }.disabled(paste.isEmpty)
        }
        Text("首次加入只连接设备。要传文件，在「本机共享」里单独打开共享文件夹。").font(.callout).foregroundStyle(
          .secondary)
      } else {
        HStack {
          Text("家庭设备").font(.title2.bold())
          if !h.ready.isEmpty {
            Button("所有磁盘") { NSWorkspace.shared.open(base.appendingPathComponent("Mounts")) }
          }
          Spacer()
          Button(copied ? "已复制 · 2 分钟后清除" : "复制家庭码") {
            let b = NSPasteboard.general
            b.clearContents()
            b.setString(h.code, forType: .string)
            let n = b.changeCount
            copied = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 120) {
              if b.changeCount == n { b.clearContents() }
              copied = false
            }
          }
        }
        if !h.enabled {
          Text("打开右上角开关，恢复共享与自动挂载。")
        } else if h.peers.isEmpty {
          VStack(spacing: 14) {
            Image(systemName: "antenna.radiowaves.left.and.right").font(.largeTitle)
              .foregroundStyle(.teal)
            Text("等待其他 Mac 加入").font(.headline)
            Text("在另一台 Mac 上打开 Mac Home，粘贴这里复制的家庭码并加入。请允许本地网络访问。").multilineTextAlignment(.center)
              .foregroundStyle(.secondary)
          }.padding(32).frame(maxWidth: .infinity).card()
        }
        if !screenNote.isEmpty {
          HStack(alignment: .top, spacing: 10) {
            Image(systemName: screenBlocked ? "exclamationmark.shield.fill" : "checkmark.shield.fill")
              .foregroundStyle(screenBlocked ? Color.orange : Color.teal)
            Text(screenNote).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            Spacer()
            Button { screenNote = "" } label: { Image(systemName: "xmark") }
              .buttonStyle(.plain).help("收起结果")
          }.card()
        }
        ForEach(h.peers) { p in
          VStack(alignment: .leading, spacing: 13) {
            HStack {
              Image(systemName: "macmini.fill").font(.title)
              VStack(alignment: .leading) {
                Text(aliases[p.ID].map { $0 + "  ·  " + p.Name } ?? p.Name).font(.headline)
                Text("\(p.Route)  ·  \(p.Host)  ·  \(p.MS) ms").font(.caption.monospacedDigit())
                  .foregroundStyle(.teal)
              }
              Spacer()
              if checkingScreen == p.ID { ProgressView().controlSize(.small) }
              Button("检查连接") { screen(p, check: true) }
                .help("检查当前屏幕连接和可能的闭环，不会打开桌面").disabled(checkingScreen != nil)
              Button("控制屏幕") { screen(p, check: false) }
                .help("自动阻止两台或多台 Mac 形成屏幕循环").disabled(checkingScreen != nil)
            }
            ForEach(p.Shares) { s in
              Divider()
              HStack {
                Label(s.Name, systemImage: s.ID == "home" ? "house" : "externaldrive")
                if let space = s.Free {
                  Text("可用 " + ByteCountFormatter.string(fromByteCount: space, countStyle: .file))
                    .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                if h.pending.contains(s.Link) { ProgressView().controlSize(.small) }
                Button(h.ready[s.Link] != nil ? "在访达打开" : "连接并打开") { h.connect(p, s, true) }
                  .disabled(h.pending.contains(s.Link))
              }
            }
          }.card()
        }
        Text("优先使用同网段直连，无法直连时使用 Tailscale。关闭窗口后仍在菜单栏运行。").font(.callout).foregroundStyle(.secondary)
      }
    }
  }
  var sharing: some View {
    VStack(alignment: .leading, spacing: 16) {
      Text("本机共享").font(.title2.bold())
      Text("家庭成员可以读写和删除文件，范围受本机账户与系统权限限制。").foregroundStyle(.secondary)
      Toggle("共享专用文件夹 ~/Kitestring Shared", isOn: $h.exchange).onChange(of: h.exchange) { _, v in
        if v {
          do {
            try fm.createDirectory(at: exchangeURL, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            guard exchangeURL.resolvingSymlinksInPath().path == exchangeURL.standardizedFileURL.path else {
              h.error = "请选择本机的普通目录，不要使用链接。"
              h.exchange = false
              return
            }
          } catch {
            h.error = error.localizedDescription
            h.exchange = false
            return
          }
        }
        prefs.set(v, forKey: "shareExchange")
        h.local = disks(h.external)
        h.send()
      }
      Toggle("共享整个个人目录（包括敏感配置）", isOn: $h.shareHome).onChange(of: h.shareHome) { _, v in
        prefs.set(v, forKey: "shareHome")
        h.local = disks(h.external)
        h.send()
      }
      Toggle("共享内置数据卷（包括其他可读写目录）", isOn: $h.shareData).onChange(of: h.shareData) { _, v in
        prefs.set(v, forKey: "shareData")
        h.local = disks(h.external)
        h.send()
      }
      ForEach(h.enabled ? h.local : disks(h.external)) { s in
        HStack {
          Image(systemName: "externaldrive.fill").font(.title2).foregroundStyle(.teal)
          VStack(alignment: .leading) {
            Text(s.Name).bold()
            Text(s.Path).foregroundStyle(.secondary).font(.caption)
          }
          Spacer()
          Button("打开") { NSWorkspace.shared.open(URL(fileURLWithPath: s.Path)) }
        }.card()
      }
      Toggle("自动共享所有外接盘，包括以后接入的盘", isOn: $h.external).onChange(of: h.external) { _, v in
        prefs.set(v, forKey: "shareExternal")
        h.local = disks(v)
        h.send()
      }
      Text("只读磁盘仍为只读。弹出前先关闭其他 Mac 上正在使用的文件。").foregroundStyle(.secondary)
    }
  }
  var options: some View {
    VStack(alignment: .leading, spacing: 15) {
      Text("连接偏好").font(.title2.bold())
      Toggle(
        "登录时打开 Mac Home",
        isOn: Binding(
          get: { h.login },
          set: { v in
            do {
              if v {
                try SMAppService.mainApp.register()
              } else {
                try SMAppService.mainApp.unregister()
              }
              h.login = SMAppService.mainApp.status == .enabled
              if v && !h.login { settings("LoginItems-Settings.extension") }
            } catch { h.error = error.localizedDescription }
          }))
      Toggle("自动挂载家庭成员的磁盘", isOn: $h.auto).onChange(of: h.auto) { _, v in
        prefs.set(v, forKey: "autoMount")
        h.send()
      }
      Toggle("共享期间防止 Mac 因闲置而睡眠", isOn: $h.awake).onChange(of: h.awake) { _, v in
        prefs.set(v, forKey: "keepAwake")
        h.power()
      }
      Divider()
      Toggle("允许家庭设备向本机部署应用", isOn: $h.deployment).onChange(of: h.deployment) { _, v in
        prefs.set(v, forKey: "allowDeployment")
        h.send()
      }
      Divider()
      Text("异地 Mac").font(.headline)
      Text("每台设备优先走局域网。异地自动发现同账号的在线 Mac，也可补充已配对设备的 Tailscale IPv4，用逗号分隔。")
        .fixedSize(horizontal: false, vertical: true).foregroundStyle(.secondary)
      HStack {
        TextField("可选，例如 100.100.10.8", text: $manualIPs)
          .onChange(of: manualIPs) { _, _ in savedIPs = false }
        Button(savedIPs ? "已保存" : "保存地址") {
          let ips = manualIPs.split(whereSeparator: { $0.isWhitespace || $0 == "," || $0 == "，" }).map(String.init)
          guard ips.allSatisfy(tailAddress) else {
            h.error = "请输入有效的 Tailscale IPv4 地址（100.64.0.0 至 100.127.255.255）。"
            return
          }
          prefs.set(Array(Set(ips)).sorted(), forKey: "tailHints")
          savedIPs = true
          h.error = ""
          h.refresh()
        }
      }
      Text("系统权限").font(.title2.bold())
      Text("仅在需要时允许本地网络和传入连接。共享专用文件夹无需完全磁盘访问。远程命令需要单独设置远程登录，控制屏幕需要单独开启屏幕共享。")
        .fixedSize(horizontal: false, vertical: true).foregroundStyle(.secondary)
      HStack {
        Button("完全磁盘访问") { settings("preference.security?Privacy_AllFiles") }
        Button("本地网络") { settings("preference.security?Privacy_LocalNetwork") }
        Button("远程登录与屏幕共享") { settings("Sharing-Settings.extension") }
      }
      Divider()
      Button("清除本机家庭码", role: .destructive) { leave = true }.disabled(h.enabled || h.code.isEmpty)
      Text("请先关闭共享。更换家庭码时，所有保留的设备都需重新加入。").font(.caption).foregroundStyle(.secondary)
    }
  }
}
extension View {
  func card() -> some View {
    self.padding(16).background(
      Color.secondary.opacity(0.065), in: RoundedRectangle(cornerRadius: 14))
  }
}
final class Delegate: NSObject, NSApplicationDelegate {
  var home: Home!
  var window: NSWindow!
  var item: NSStatusItem!
  func applicationDidFinishLaunching(_ n: Notification) {
    home = Home()
    window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 860, height: 610),
      styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false
    )
    window.title = "Mac Home"
    window.isReleasedWhenClosed = false
    window.contentView = NSHostingView(rootView: HomeView(h: home))
    window.center()
    item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    item.button?.image = NSImage(
      systemSymbolName: "house.fill", accessibilityDescription: "Mac Home")
    item.button?.target = self
    item.button?.action = #selector(show)
    show()
  }
  @objc func show() {
    window.makeKeyAndOrderFront(nil)
    NSApp.activate(ignoringOtherApps: true)
  }
  func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool
  {
    show()
    return true
  }
  func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
    if !home.pending.isEmpty || !unmountAll() {
      home.error = "请等待连接完成或关闭远程文件后再退出。"
      show()
      return .terminateCancel
    }
    return .terminateNow
  }
  func applicationWillTerminate(_ n: Notification) {
    if let p = home.engine, p.isRunning { p.terminate() }
  }
}
@main struct Main: App {
  @NSApplicationDelegateAdaptor(Delegate.self) var delegate
  var body: some Scene { Settings { EmptyView() } }
}
