import Darwin
import Foundation
import IOKit

/// Drives plugged into this Mac, and shared ones it has mounted from another (docs/DISK.md). Reads the device
/// tree and the mount table only: no file on a drive is opened, so nothing asks for a permission, and a
/// network mount whose Mac is away is never waited for.
public enum ExternalDrives {
    public struct Drive: Codable, Equatable, Identifiable, Sendable {
        public var id: String, name: String
        /// ready | locked (encrypted, its password is still to come) | unmounted | blank (no format macOS knows)
        public var state: String
        public var total: Int64, free: Int64?
        public var path: String?
        public init(id: String, name: String, state: String, total: Int64, free: Int64? = nil, path: String? = nil) {
            self.id = id; self.name = name; self.state = state; self.total = total; self.free = free; self.path = path
        }
    }
    /// A folder of another Mac or server, mounted here.
    public struct Link: Equatable, Identifiable, Sendable {
        public var name: String, path: String, from: String
        public var id: String { path }
    }
    /// What the device tree says about one volume or partition.
    struct Media { var bsd: String, name: String, uuid: String?, content: String, size: Int64, whole: Bool, leaf: Bool, encrypted: Bool, roles: [String], external: Bool }
    struct Mount { var from: String, path: String, type: String }

    /// Mac Home also mounts each Mac's home folder and startup disk: no shared drives.
    static let macHomeFolders: Set<String> = ["个人目录", "内置数据卷", "Kitestring Shared"]
    static let networkTypes: Set<String> = ["webdav", "smbfs", "nfs", "afpfs"]
    /// Parts of a disk that are the system's own and no place for files.
    static let hiddenRoles: Set<String> = ["Preboot", "Recovery", "VM", "Update", "xART", "Hardware", "Prelogin", "Sidecar", "Installer"]
    static let hiddenContent: Set<String> = ["C12A7328-F81F-11D2-BA4B-00A0C93EC93B" /* EFI */, "426F6F74-0000-11AA-AA11-00306543ECAC" /* Apple_Boot */,
                                             "E3C9E316-0B5C-4DB8-817D-F92DF00215AE" /* Microsoft reserved */, "DE94BBA4-06D1-4D40-A16A-BFD50179D6AC" /* Windows recovery */]

    static func mounts() -> [Mount] {
        let n = getfsstat(nil, 0, MNT_NOWAIT)
        guard n > 0 else { return [] }
        let room = Int(n) + 8, list = UnsafeMutablePointer<statfs>.allocate(capacity: room)
        defer { list.deallocate() }
        let got = getfsstat(list, Int32(room * MemoryLayout<statfs>.stride), MNT_NOWAIT)
        guard got > 0 else { return [] }
        func text<T>(_ field: T) -> String { withUnsafeBytes(of: field) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) } }
        return UnsafeBufferPointer(start: list, count: min(Int(got), room)).map { Mount(from: text($0.f_mntfromname), path: text($0.f_mntonname), type: text($0.f_fstypename)) }
    }
    static func media() -> [Media] {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOMedia"), &iterator) == KERN_SUCCESS else { return [] }
        defer { IOObjectRelease(iterator) }
        var out: [Media] = []
        while case let entry = IOIteratorNext(iterator), entry != 0 {
            defer { IOObjectRelease(entry) }
            guard IOObjectConformsTo(entry, "AppleAPFSSnapshot") == 0 else { continue }
            var raw: Unmanaged<CFMutableDictionary>?
            guard IORegistryEntryCreateCFProperties(entry, &raw, kCFAllocatorDefault, 0) == KERN_SUCCESS,
                  let p = raw?.takeRetainedValue() as? [String: Any], let bsd = p["BSD Name"] as? String else { continue }
            let up = IOOptionBits(kIORegistryIterateRecursively | kIORegistryIterateParents)
            let wire = IORegistryEntrySearchCFProperty(entry, kIOServicePlane, "Protocol Characteristics" as CFString, kCFAllocatorDefault, up) as? [String: Any]
            var label = [CChar](repeating: 0, count: 128)
            IORegistryEntryGetName(entry, &label)
            out.append(Media(bsd: bsd, name: p["FullName"] as? String ?? String(decoding: label.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self), uuid: p["UUID"] as? String,
                             content: p["Content"] as? String ?? "", size: (p["Size"] as? NSNumber)?.int64Value ?? 0,
                             whole: p["Whole"] as? Bool == true, leaf: p["Leaf"] as? Bool == true, encrypted: p["Encrypted"] as? Bool == true,
                             roles: p["Role"] as? [String] ?? [], external: wire?["Physical Interconnect Location"] as? String == "External"))
        }
        return out
    }
    static func clean(_ text: String) -> String {
        let off = CharacterSet.controlCharacters.union(.newlines)
        return String(String.UnicodeScalarView(text.unicodeScalars.filter { !off.contains($0) }).prefix(80)).trimmingCharacters(in: .whitespaces)
    }
    static func drives(_ media: [Media], _ mounts: [Mount], space: (String) -> (total: Int64, free: Int64)) -> [Drive] {
        let at = Dictionary(mounts.filter { $0.from.hasPrefix("/dev/") }.map { (String($0.from.dropFirst(5)), $0.path) }, uniquingKeysWith: { a, _ in a })
        return media.compactMap { m -> Drive? in
            guard m.external, m.size > 0, m.roles.allSatisfy({ !hiddenRoles.contains($0) }), !hiddenContent.contains(m.content.uppercased()) else { return nil }
            let id = m.uuid ?? m.bsd
            if let path = at[m.bsd] {
                let s = space(path), known = s.total > 0 && s.free >= 0 && s.free <= s.total
                return Drive(id: id, name: clean((path as NSString).lastPathComponent), state: "ready", total: known ? s.total : m.size, free: known ? s.free : nil, path: path)
            }
            // A disk with partitions or a container is told by what is in it.
            guard m.leaf else { return nil }
            let state = m.encrypted ? "locked" : m.whole && m.content.isEmpty ? "blank" : "unmounted"
            return Drive(id: id, name: clean(m.name), state: state, total: m.size)
        }.sorted { ($0.name, $0.id) < ($1.name, $1.id) }
    }
    static func links(_ mounts: [Mount]) -> [Link] {
        mounts.filter { networkTypes.contains($0.type) }.map { m in
            var name = (m.path as NSString).lastPathComponent
            // Mac Home (tools/machome) names its folders "Mac · volume · tag".
            if m.path.contains("/MacHome/Mounts/") {
                let parts = name.components(separatedBy: " · ")
                if parts.count >= 3 { name = parts.dropFirst().dropLast().joined(separator: " · ") }
                if macHomeFolders.contains(name) { name = "" }
            }
            return Link(name: clean(name), path: m.path, from: m.from)
        }.filter { !$0.name.isEmpty }.sorted { ($0.name, $0.path) < ($1.name, $1.path) }
    }

    public static func here() -> [Drive] { drives(media(), mounts(), space: Disk.space) }
    public static func linked() -> [Link] { links(mounts()) }
    /// What is left on a shared drive, asked of the program that serves it on this Mac. macOS shows a mount
    /// of this kind with no size. Nothing but this Mac itself is ever asked.
    public static func space(of link: Link) async -> (total: Int64, free: Int64)? {
        guard let url = URL(string: link.from), url.scheme == "http", url.host == "127.0.0.1" else { return nil }
        var request = URLRequest(url: url, timeoutInterval: 4)
        request.httpMethod = "PROPFIND"
        request.setValue("0", forHTTPHeaderField: "Depth")
        request.setValue("text/xml", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(#"<?xml version="1.0"?><D:propfind xmlns:D="DAV:"><D:prop><D:quota-available-bytes/><D:quota-used-bytes/></D:prop></D:propfind>"#.utf8)
        let settings = URLSessionConfiguration.ephemeral
        settings.connectionProxyDictionary = [:]
        let session = URLSession(configuration: settings)
        defer { session.finishTasksAndInvalidate() }
        guard let (data, _) = try? await session.data(for: request), data.count < 65536 else { return nil }
        return quota(String(decoding: data, as: UTF8.self))
    }
    static func quota(_ xml: String) -> (total: Int64, free: Int64)? {
        func number(_ tag: String) -> Int64? {
            guard let open = xml.range(of: tag + ">"), let end = xml[open.upperBound...].firstIndex(of: "<") else { return nil }
            return Int64(xml[open.upperBound..<end].trimmingCharacters(in: .whitespaces))
        }
        guard let free = number("quota-available-bytes"), let used = number("quota-used-bytes"), free >= 0, used >= 0 else { return nil }
        let total = free.addingReportingOverflow(used)
        return total.overflow || total.partialValue == 0 ? nil : (total.partialValue, free)
    }
    /// For `machine_status`: numbers and names, no path.
    static func report() -> (drives: [[String: Any]], linked: [String]) {
        let table = mounts()
        return (drives(media(), table, space: Disk.space).prefix(8).map { d in
            var row: [String: Any] = ["id": d.id, "name": d.name, "state": d.state, "total": d.total]
            if let free = d.free { row["free"] = free }
            return row
        }, Array(NSOrderedSet(array: links(table).map(\.name)).array.compactMap { $0 as? String }.prefix(20)))
    }
}

public enum ExternalDrivesProbe {
    public typealias Row = (bsd: String, name: String, content: String, whole: Bool, leaf: Bool, encrypted: Bool, roles: [String], external: Bool)
    public static func drives(_ rows: [Row], mounted: [String: String], free: Int64, total: Int64) -> [ExternalDrives.Drive] {
        ExternalDrives.drives(rows.map { .init(bsd: $0.bsd, name: $0.name, uuid: nil, content: $0.content, size: 500, whole: $0.whole, leaf: $0.leaf, encrypted: $0.encrypted, roles: $0.roles, external: $0.external) },
                              mounted.map { .init(from: "/dev/" + $0.key, path: $0.value, type: "apfs") }, space: { _ in (total, free) })
    }
    public static func links(_ rows: [(path: String, type: String)]) -> [String] { ExternalDrives.links(rows.map { .init(from: "x", path: $0.path, type: $0.type) }).map(\.name) }
    public static func quota(_ xml: String) -> (total: Int64, free: Int64)? { ExternalDrives.quota(xml) }
}
