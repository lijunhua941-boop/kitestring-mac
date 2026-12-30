import AppKit
import CoreImage
import Foundation
import VibeHostCore

/// One pairing window's state (step 6 and the menu's Pair iPhone…). Creating the session takes a
/// moment (Tailscale, Remote Login, the service); a window closed meanwhile must not leave a live
/// code and the pairing lock behind (SECURITY.md: closing the window voids the code; D1 应修 3,
/// D4 应修 5): every begin() gets a generation, cancel() moves past it, and a session that arrives
/// for an old generation is voided at once. `voidAll()` (App quitting) voids every open one.
@MainActor
final class PairingModel: ObservableObject {
    enum Failure: Equatable { case tailscale, remoteLogin(RemoteLoginStatus), busy, other(String) }
    enum Phase { case starting, failed(Failure), waiting(NSImage, String, Int), redeemed(String?), expired, cancelled }
    @Published var phase = Phase.starting
    @Published var redeemedCount = 0
    private(set) var session: PairingSession?
    private var timer: Timer?
    private(set) var generation = 0
    private let factory: @Sendable () throws -> PairingSession
    private static var open: [ObjectIdentifier: PairingModel] = [:]
    private static var preparing = 0
    private static var removing = false

    /// Includes windows closed while their worker is still preparing a
    /// code. Leave an ongoing pairing untouched and refuse the uninstall.
    static func reserveRemoval() -> Bool {
        guard !removing, preparing == 0, open.isEmpty else { return false }
        removing = true
        return true
    }
    static func endRemoval() { removing = false }

    init(factory: @escaping @Sendable () throws -> PairingSession = { try PairingSession() }) {
        self.factory = factory
    }

    func begin() {
        cancel()
        guard !Self.removing else { phase = .cancelled; return }
        Self.preparing += 1
        generation += 1
        let mine = generation
        phase = .starting
        Self.open[ObjectIdentifier(self)] = self
        let factory = self.factory
        DispatchQueue.global(qos: .userInitiated).async {
            let result: Result<PairingSession, Error> = Result { try factory() }
            DispatchQueue.main.async {
                Self.preparing -= 1
                self.started(result, generation: mine)
            }
        }
    }

    func started(_ result: Result<PairingSession, Error>, generation mine: Int) {
        guard mine == generation else {
            // The window closed (or a newer begin) while this one was being made: void it now.
            if case .success(let late) = result { late.cancel() }
            return
        }
        switch result {
        case .failure(let error):
            switch hostErrorCode(error) {
            case "tailscale": phase = .failed(.tailscale)
            case "remote_login": phase = .failed(.remoteLogin(RemoteLoginStatus(rawValue: hostErrorDetail(error) ?? "") ?? .unconfirmed))
            case "pairing_busy": phase = .failed(.busy)
            default: phase = .failed(.other(HelperText.error(error)))
            }
            Self.open[ObjectIdentifier(self)] = nil
        case .success(let session):
            self.session = session
            guard let image = Self.qr(session.offer.link) else { session.cancel(); finish(); phase = .failed(.other(String(localized: "无法生成二维码"))); return }
            tick(image)
            timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
                Task { @MainActor in self?.tick(image) }
            }
        }
    }

    private func tick(_ image: NSImage) {
        guard let session else { return }
        switch session.poll() {
        case .waiting:
            phase = .waiting(image, session.offer.macName, max(0, Int(session.offer.expiry.timeIntervalSinceNow)))
        case .redeemed(let device):
            finish(); phase = .redeemed(device); redeemedCount += 1
        case .expired: finish(); phase = .expired
        case .cancelled: finish(); phase = .cancelled
        }
    }
    private func finish() {
        timer?.invalidate(); timer = nil; session = nil
        Self.open[ObjectIdentifier(self)] = nil
    }

    /// Voids the code, including one still being made.
    func cancel() {
        generation += 1
        if let session { session.cancel(); finish(); phase = .cancelled }
        Self.open[ObjectIdentifier(self)] = nil
    }

    /// The App is quitting: no code outlives it.
    static func voidAll() { for model in Array(open.values) { model.cancel() } }

    /// The link as a QR code (it holds the single-use key: shown on screen only, never saved).
    static func qr(_ text: String) -> NSImage? {
        guard let filter = CIFilter(name: "CIQRCodeGenerator") else { return nil }
        filter.setValue(Data(text.utf8), forKey: "inputMessage")
        filter.setValue("M", forKey: "inputCorrectionLevel")
        guard let output = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: 8, y: 8)) else { return nil }
        let rep = NSCIImageRep(ciImage: output)
        let image = NSImage(size: rep.size)
        image.addRepresentation(rep)
        return image
    }
}
