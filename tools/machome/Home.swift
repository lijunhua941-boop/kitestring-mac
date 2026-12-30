import CryptoKit
import ServiceManagement
import SwiftUI

let fm = FileManager.default
let base = fm.homeDirectoryForCurrentUser.appendingPathComponent(
  "Library/Application Support/MacHome")
let prefs = UserDefaults.standard
func run(_ exe: String, _ args: [String]) -> (Int32, Data) {
  let p = Process()
  let pipe = Pipe()
  p.executableURL = URL(fileURLWithPath: exe)
  p.arguments = args
  p.standardOutput = pipe
  p.standardError = FileHandle.nullDevice
  do {
    try p.run()
    if args == ["status", "--json"] {
      DispatchQueue.global().asyncAfter(deadline: .now() + 4) { if p.isRunning { p.terminate() } }
    }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return (p.terminationStatus, data)
  } catch { return (-1, Data()) }
}
func tailAddress(_ text: String) -> Bool {
  let octets = text.split(separator: ".", omittingEmptySubsequences: false)
  guard octets.count == 4, octets[0] == "100",
        let second = UInt8(octets[1]), (64...127).contains(second) else { return false }
  return octets.allSatisfy { part in
    guard let byte = UInt8(part) else { return false }
    return String(byte) == part
  }
}
func tails() -> ([String], String) {
  let manual = Set((prefs.stringArray(forKey: "tailHints") ?? []).filter(tailAddress))
  for exe in [
    "/Applications/Tailscale.app/Contents/MacOS/Tailscale", "/usr/local/bin/tailscale",
    "/opt/homebrew/bin/tailscale",
  ] where fm.isExecutableFile(atPath: exe) {
    let (rc, d) = run(exe, ["status", "--json"])
    if rc != 0 && exe.hasPrefix("/Applications/") { break }
    guard rc == 0, let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
      let own = j["Self"] as? [String: Any], let id = own["UserID"] as? NSNumber,
      let others = j["Peer"] as? [String: [String: Any]]
    else { continue }
    let ips = others.values.compactMap { peer -> String? in
      guard peer["OS"] as? String == "macOS", peer["Online"] as? Bool == true,
        peer["UserID"] as? NSNumber == id
      else { return nil }
      return (peer["TailscaleIPs"] as? [String])?.first { $0.hasPrefix("100.") }
    }
    let all = manual.union(ips.filter(tailAddress))
    return (Array(all), "可发现地址  ·  \(all.count)")
  }
  return (Array(manual), manual.isEmpty ? "Tailscale 未连接或未找到" : "手动地址  ·  \(manual.count)")
}
struct Share: Codable, Identifiable {
  var ID: String, Name: String, Path: String = "", Link: String = "", Device: Int64 = 0,
    Free: Int64? = nil
  var id: String { self.ID }
}
struct Peer: Decodable, Identifiable {
  var ID: String, Name: String, Route: String, Host: String, MS: Int, Shares: [Share]
  var id: String { self.ID }
  var SSH: Bool?, Screen: Bool?, Deploy: Bool?, Arch: String?, OS: String?, User: String?
}
struct Report: Decodable { var Peers: [Peer], Error: String }
struct Config: Encodable {
  var Key: String, ID: String, Name: String, Shares: [Share], LAN: [String], Tail: [String]
  var User: String, Deploy: Bool, Mounts: [String: String], Login: Bool
}
let exchangeURL = fm.homeDirectoryForCurrentUser.appendingPathComponent("Kitestring Shared", isDirectory: true)

func disks(_ external: Bool) -> [Share] {
  var items = [Share]()
  if prefs.bool(forKey: "shareExchange"),
     let attributes = try? fm.attributesOfItem(atPath: exchangeURL.path),
     attributes[.type] as? FileAttributeType == .typeDirectory,
     exchangeURL.resolvingSymlinksInPath().path == exchangeURL.standardizedFileURL.path {
    items.append(Share(ID: "exchange", Name: "Kitestring Shared", Path: exchangeURL.path))
  }
  if prefs.bool(forKey: "shareHome") {
    items.append(Share(ID: "home", Name: "个人目录", Path: fm.homeDirectoryForCurrentUser.path))
  }
  if prefs.bool(forKey: "shareData") {
    items.append(Share(ID: "data", Name: "内置数据卷", Path: "/System/Volumes/Data"))
  }
  if external {
    let keys: Set<URLResourceKey> = [
      .volumeIsLocalKey, .volumeIsInternalKey, .volumeUUIDStringKey, .volumeNameKey,
      .volumeIsRemovableKey,
    ]
    for u in fm.mountedVolumeURLs(
      includingResourceValuesForKeys: Array(keys), options: .skipHiddenVolumes) ?? []
    where u.path.hasPrefix("/Volumes/") {
      guard let v = try? u.resourceValues(forKeys: keys), v.volumeIsLocal == true,
        v.volumeIsInternal == false || v.volumeIsRemovable == true,
        let attr = try? fm.attributesOfItem(atPath: u.path),
        let dev = attr[.systemNumber] as? NSNumber
      else { continue }
      let uuid = v.volumeUUIDString ?? (u.path + dev.stringValue)
      items.append(
        Share(
          ID: SHA256.hash(data: Data(uuid.utf8)).map { String(format: "%02x", $0) }.joined(),
          Name: v.volumeName ?? u.lastPathComponent, Path: u.path, Device: dev.int64Value))
    }
  }
  return items
}
func mounted() -> [String] {
  let (_, d) = run("/sbin/mount", [])
  return String(decoding: d, as: UTF8.self).components(separatedBy: "\n").filter {
    $0.contains(" (webdav,") && $0.contains(" on " + base.path + "/Mounts/")
  }
}
func unmountAll() -> Bool {
  for row in mounted() {
    guard let r = row.range(of: " on " + base.path + "/Mounts/"),
      let end = row.range(of: " (webdav,")
    else { continue }
    let dest = String(row[row.index(r.lowerBound, offsetBy: 4)..<end.lowerBound])
    if run("/sbin/umount", [dest]).0 != 0 { return false }
    _ = rmdir(dest)
  }
  return true
}
final class Home: NSObject, ObservableObject, NetServiceBrowserDelegate, NetServiceDelegate {
  @Published var code = ""
  @Published var enabled = false
  @Published var peers = [Peer]()
  @Published var local = [Share]()
  @Published var error = ""
  @Published var tailText = "正在查找同账号 Mac"
  @Published var tailIPs = [String]()
  @Published var ready = [String: URL]()
  @Published var pending = Set<String>()
  @Published var exchange = prefs.bool(forKey: "shareExchange")
  @Published var shareHome = prefs.bool(forKey: "shareHome")
  @Published var shareData = prefs.bool(forKey: "shareData")
  @Published var external = prefs.bool(forKey: "shareExternal")
  @Published var auto = prefs.bool(forKey: "autoMount")
  @Published var awake = prefs.bool(forKey: "keepAwake")
  @Published var login = SMAppService.mainApp.status == .enabled
  let name = Host.current().localizedName ?? ProcessInfo.processInfo.hostName
  let id = prefs.string(forKey: "id") ?? UUID().uuidString
  @Published var deployment = prefs.bool(forKey: "allowDeployment")
  var services = [String: NetService](), browser: NetServiceBrowser?, publisher: NetService?
  var engine: Process?, input: Pipe?, buffer = Data(), timer: Timer?, activity: NSObjectProtocol?
  var scanning = false, checking = false
  var lastAttempt = [String: Date]()
  override init() {
    super.init()
    prefs.set(id, forKey: "id")
    do {
      try fm.createDirectory(
        at: base, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
      try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: base.path)
      code = try FamilyKey.read()
    } catch { self.error = error.localizedDescription }
    if prefs.bool(forKey: "active") && code.count == 64 { start() }
  }
  func join(_ value: String) {
    let k = value.lowercased().replacingOccurrences(of: "-", with: "").filter { !$0.isWhitespace }
    guard k.count == 64, k.allSatisfy({ $0.isHexDigit && $0.isASCII }) else {
      error = "请粘贴第一台 Mac 复制的完整家庭码"
      return
    }
    do {
      try FamilyKey.save(k)
      code = k
      start()
    } catch { self.error = error.localizedDescription }
  }
  func create() {
    join(
      SymmetricKey(size: .bits256).withUnsafeBytes {
        $0.map { String(format: "%02x", $0) }.joined()
      })
  }
  func power() {
    if let a = activity {
      ProcessInfo.processInfo.endActivity(a)
      activity = nil
    }
    if enabled && awake {
      activity = ProcessInfo.processInfo.beginActivity(
        options: [.idleSystemSleepDisabled, .automaticTerminationDisabled], reason: "Mac Home 文件共享")
    }
  }
  func start() {
    guard !enabled, code.count == 64 else { return }
    error = ""
    let p = Process()
    let i = Pipe()
    let o = Pipe()
    p.executableURL = Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/HomeBridge")
    p.standardInput = i
    p.standardOutput = o
    o.fileHandleForReading.readabilityHandler = { [weak self, weak p] h in
      let d = h.availableData
      if d.isEmpty {
        h.readabilityHandler = nil
        return
      }
      DispatchQueue.main.async {
        guard let self, let p, self.engine === p else { return }
        self.buffer.append(d)
        while let n = self.buffer.firstIndex(of: 10) {
          let line = self.buffer.prefix(upTo: n)
          self.buffer.removeSubrange(...n)
          if let r = try? JSONDecoder().decode(Report.self, from: line) {
            self.apply(r)
          } else {
            self.error = "无法读取服务状态"
          }
        }
      }
    }
    p.terminationHandler = { [weak self] proc in
      DispatchQueue.main.async {
        guard let self, self.engine === proc else { return }
        self.stop()
        self.error = "服务已停止，请检查端口 49371 是否被占用。"
      }
    }
    do { try p.run() } catch {
      self.error = error.localizedDescription
      return
    }
    engine = p
    input = i
    enabled = true
    prefs.set(true, forKey: "active")
    power()
    let pub = NetService(domain: "local.", type: "_machome._tcp.", name: id, port: 49371)
    publisher = pub
    pub.delegate = self
    pub.publish()
    let b = NetServiceBrowser()
    browser = b
    b.delegate = self
    b.searchForServices(ofType: "_machome._tcp.", inDomain: "local.")
    refresh()
    timer = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] _ in
      self?.refresh()
    }
  }
  func stop() {
    guard pending.isEmpty, unmountAll() else {
      error = "请等待连接完成，并关闭正在使用的远程文件后重试。"
      return
    }
    enabled = false
    prefs.set(false, forKey: "active")
    timer?.invalidate()
    publisher?.stop()
    browser?.stop()
    services.removeAll()
    let p = engine
    engine = nil
    try? input?.fileHandleForWriting.close()
    if p?.isRunning == true { p?.terminate() }
    input = nil
    buffer = Data()
    peers = []
    ready = [:]
    lastAttempt = [:]
    power()
  }
  func netServiceBrowser(_ browser: NetServiceBrowser, didFind s: NetService, moreComing: Bool) {
    guard s.name != id else { return }
    services[s.name] = s
    s.delegate = self
    s.resolve(withTimeout: 5)
  }
  func netServiceBrowser(_ browser: NetServiceBrowser, didRemove s: NetService, moreComing: Bool) {
    services[s.name] = nil
  }
  func netServiceDidResolveAddress(_ sender: NetService) { send() }
  func netService(_ sender: NetService, didNotPublish errorDict: [String: NSNumber]) {
    error = "局域网广播不可用，请检查「本地网络」权限。"
  }
  func refresh() {
    guard enabled else { return }
    if scanning {
      send()
      return
    }
    scanning = true
    local = disks(external)
    send()
    DispatchQueue.global().async {
      let t = tails()
      let rows = mounted()
      DispatchQueue.main.async {
        self.scanning = false
        guard self.enabled else { return }
        self.tailIPs = t.0.sorted()
        self.tailText = t.1
        self.ready = self.ready.filter { _, u in
          let exists = rows.contains { $0.contains(" on " + u.path + " (webdav,") }
          if !exists { _ = rmdir(u.path) }
          return exists
        }
        self.send()
      }
    }
  }
  func send() {
    guard enabled, let input, engine?.isRunning == true else { return }
    var ips = Set(prefs.stringArray(forKey: "localHints") ?? [])
    for s in services.values {
      for a in s.addresses ?? [] {
        var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        let rc = a.withUnsafeBytes { p in
          getnameinfo(
            p.baseAddress!.assumingMemoryBound(to: sockaddr.self), socklen_t(a.count), &host,
            socklen_t(host.count), nil, 0, NI_NUMERICHOST)
        }
        if rc == 0 { ips.insert(String(cString: host)) }
      }
    }
    let c = Config(
      Key: code, ID: id, Name: name, Shares: local, LAN: Array(ips), Tail: tailIPs,
      User: NSUserName(), Deploy: deployment, Mounts: ready.mapValues { $0.path },
      Login: SMAppService.mainApp.status == .enabled)
    if var d = try? JSONEncoder().encode(c) {
      d.append(10)
      try? input.fileHandleForWriting.write(contentsOf: d)
    }
  }
  func apply(_ r: Report) {
    let oldHints = prefs.stringArray(forKey: "localHints") ?? []
    let live = r.Peers.filter { $0.Route == "局域网" }.map { $0.Host }.sorted()
    let latest = Array((live + oldHints.filter { !live.contains($0) }).prefix(24))
    if latest != oldHints { prefs.set(latest, forKey: "localHints") }
    peers = r.Peers.sorted { $0.Name < $1.Name }
    if !r.Error.isEmpty { error = r.Error }
    if auto {
      for p in peers {
        for s in p.Shares where Date().timeIntervalSince(lastAttempt[s.Link] ?? .distantPast) > 55 {
          connect(p, s, false)
        }
      }
    }
  }
  func connect(_ p: Peer, _ s: Share, _ open: Bool) {
    if let url = ready[s.Link] {
      if open { NSWorkspace.shared.open(url) }
      return
    }
    guard !pending.contains(s.Link), s.Link.hasPrefix("http://127.0.0.1:") else { return }
    pending.insert(s.Link)
    lastAttempt[s.Link] = Date()

    let label = String(
      (p.Name + " · " + s.Name).replacingOccurrences(of: "/", with: "-").replacingOccurrences(
        of: ":", with: "-"
      ).prefix(48))
    let tag = SHA256.hash(data: Data((p.ID + "|" + s.ID).utf8)).prefix(4).map {
      String(format: "%02x", $0)
    }.joined()
    let dir = base.appendingPathComponent("Mounts").appendingPathComponent(label + " · " + tag)
    DispatchQueue.global().async {
      let parent = dir.deletingLastPathComponent()
      try? fm.createDirectory(
        at: parent, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
      if mkdir(dir.path, 0o500) != 0 {
        guard rmdir(dir.path) == 0, mkdir(dir.path, 0o500) == 0 else {
          DispatchQueue.main.async {
            self.pending.remove(s.Link)
            self.error = label + " 挂载位置被占用，请在访达推出旧卷后重试。"
          }
          return
        }
      }
      let rc = run("/sbin/mount_webdav", ["-S", "-v", label, s.Link, dir.path]).0
      DispatchQueue.main.async {
        self.pending.remove(s.Link)
        if rc == 0 {
          self.ready[s.Link] = dir
          self.send()
          if open { NSWorkspace.shared.open(dir) }
        } else {
          _ = rmdir(dir.path)
          self.error = label + " 挂载失败，请检查对方权限后重试。"
        }
      }
    }
  }
}
