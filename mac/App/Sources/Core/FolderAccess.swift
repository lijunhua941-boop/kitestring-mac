import Foundation
import Security

/// Step 5's tick (D1 应修 7). Stored with the App's code signing requirement: TCC keys folder
/// grants to it, so a build signed differently (another identity, an ad hoc build) starts from
/// scratch and the tick goes. When the tick is set, opening the wizard reads the three folders
/// again: granted or denied folders answer without a prompt (only a grant the system has reset,
/// e.g. `tccutil reset`, asks again — the step was done before).
enum FolderAccess {
    static let doneKey = "foldersAuthorized"
    static let identityKey = "foldersAuthorizedRequirement"
    static let folders = ["Documents", "Desktop", "Downloads"]

    /// This process's designated requirement ("identifier … and anchor apple generic …", or a
    /// cdhash for ad hoc builds), nil when unsigned.
    static func signingRequirement() -> String? {
        var code: SecCode?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code else { return nil }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode else { return nil }
        var requirement: SecRequirement?
        guard SecCodeCopyDesignatedRequirement(staticCode, [], &requirement) == errSecSuccess, let requirement else { return nil }
        var text: CFString?
        guard SecRequirementCopyString(requirement, [], &text) == errSecSuccess, let text else { return nil }
        return text as String
    }

    /// The stored tick, cleared when the signature changed.
    static func storedDone(_ defaults: UserDefaults = .standard, requirement: String? = signingRequirement()) -> Bool {
        guard defaults.bool(forKey: doneKey) else { return false }
        if defaults.string(forKey: identityKey) != (requirement ?? "unsigned") {
            defaults.set(false, forKey: doneKey)
            defaults.removeObject(forKey: identityKey)
            return false
        }
        return true
    }
    static func store(_ done: Bool, _ defaults: UserDefaults = .standard, requirement: String? = signingRequirement()) {
        defaults.set(done, forKey: doneKey)
        if done { defaults.set(requirement ?? "unsigned", forKey: identityKey) } else { defaults.removeObject(forKey: identityKey) }
    }
    /// Reads the three folders (this App as the requester).
    static func readAll(home: String = NSHomeDirectory()) -> Bool {
        folders.allSatisfy { (try? FileManager.default.contentsOfDirectory(atPath: home + "/" + $0)) != nil }
    }
}
