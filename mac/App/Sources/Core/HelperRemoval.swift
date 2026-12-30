import Foundation
import VibeHostCore

/// Shared by all uninstall windows. A refused inspection is not a list
/// with zero sessions, and an accepted request is not a completion.
struct HelperRemoval {
    struct Helper: Equatable {
        var keysRemoved: Bool
        var remaining: [String]
        var hadTerminalItem: Bool
        var installation: Installer.InstallationStamp?
        var complete: Bool { keysRemoved && remaining.isEmpty }
    }
    struct Receipt: Equatable {
        var helper: Helper
        var loginOff: Bool
        var dictationProblem: String?
        var complete: Bool { helper.complete && loginOff && dictationProblem == nil }
    }
    struct Request {
        var prior: Helper?
        var keepSessions: Bool

        /// A helper refusal leaves app settings untouched. On a retry of
        /// just the app cleanup, never repeat a completed key revocation.
        func execute(uninstall: (Bool) throws -> Helper, retryAfterRemoval: (Bool) throws -> Bool,
                     stopDictation: () -> String?, stopLogin: () -> Bool) throws -> Receipt {
            var helper: Helper
            if let prior, prior.remaining.isEmpty {
                helper = prior
                helper.keysRemoved = try retryAfterRemoval(!prior.keysRemoved)
            } else {
                helper = try uninstall(keepSessions)
                if prior?.hadTerminalItem == true { helper.hadTerminalItem = true }
            }
            let dictationProblem = stopDictation()
            let loginOff = stopLogin()
            return Receipt(helper: helper, loginOff: loginOff, dictationProblem: dictationProblem)
        }
    }

    private(set) var names: [String]?
    private(set) var checking = false
    private(set) var removing = false
    private(set) var error: String?
    private(set) var receipt: Receipt?
    var done: Bool { receipt?.complete == true }
    var filesGone: Bool { receipt?.helper.remaining.isEmpty == true }
    var needsCheck: Bool { names == nil && !filesGone }

    mutating func observe(installed: Bool, stamp: Installer.InstallationStamp? = nil, login: LoginItemState) {
        guard !removing, let helper = receipt?.helper else { return }
        if installed && (filesGone || (stamp != nil && stamp != helper.installation)) {
            self = HelperRemoval()
            return
        }
        if login != .off, receipt?.loginOff == true { receipt?.loginOff = false }
    }
    var keepSessions = false

    mutating func check() -> Bool {
        guard !removing, !checking, !filesGone else { return false }
        checking = true; names = nil; keepSessions = false; error = nil
        return true
    }
    mutating func checked(_ sessions: [String]?, error: String? = nil) {
        guard checking else { return }
        checking = false
        names = error == nil ? sessions : nil
        self.error = error
    }

    var canRemove: Bool {
        guard !checking, !removing, !done else { return false }
        if filesGone { return true }
        guard let names else { return false }
        return names.isEmpty || keepSessions
    }
    mutating func begin(busy: Bool) -> Request? {
        guard !busy, canRemove else { return nil }
        let request = Request(prior: receipt?.helper, keepSessions: keepSessions && names?.isEmpty == false)
        removing = true; error = nil; names = nil; keepSessions = false
        return request
    }
    mutating func finish(_ result: Receipt?, error: String?) {
        guard removing else { return }
        removing = false
        if let result { receipt = result }
        self.error = error
    }
}
