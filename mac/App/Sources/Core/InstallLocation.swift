import Foundation

/// Where the App runs from (D1 应修 5). From a disk image or a translocated copy (opened from
/// Downloads without moving), the login item and the helper's marker would record a path that
/// goes away, and Sparkle cannot replace the App on a read-only volume.
enum InstallLocation: Equatable {
    case applications
    case diskImage
    case translocated
    case elsewhere

    static func of(_ bundlePath: String, home: String = NSHomeDirectory()) -> InstallLocation {
        let path = URL(fileURLWithPath: bundlePath).standardizedFileURL.path
        if path.contains("/AppTranslocation/") { return .translocated }
        if path.hasPrefix("/Volumes/") { return .diskImage }
        if path.hasPrefix("/Applications/") || path.hasPrefix(home + "/Applications/") { return .applications }
        return .elsewhere
    }
}
