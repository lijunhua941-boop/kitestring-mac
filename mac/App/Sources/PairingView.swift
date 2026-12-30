import AppKit
import SwiftUI
import VibeHostCore

/// Step 6 and the menu's 配对 iPhone…: the QR code, a ten-minute countdown, and the device's name
/// once the phone has redeemed the code. Closing the window voids the code, also one still being
/// prepared (PairingModel's generations).
struct PairingView: View {
    @ObservedObject var model: AppModel
    @StateObject private var pairing = PairingModel()

    var body: some View {
        VStack(spacing: 16) {
            if model.removal.removing || model.removal.receipt != nil {
                Text("配对已暂停。请先完成卸载或重新安装助手。")
                    .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
            } else {
                pairingContent
            }
        }
        .padding(28)
        .frame(width: 380)
        .onAppear {
            if model.removal.removing || model.removal.receipt != nil { pairing.cancel(); pairing.phase = .cancelled }
            else { pairing.begin() }
        }
        .onDisappear { pairing.cancel(); model.refresh() }
        .onChange(of: pairing.redeemedCount) { _, _ in model.refresh() }
    }

    @ViewBuilder private var pairingContent: some View {
        switch pairing.phase {
        case .starting:
            ProgressView()
            Text("正在准备配对…")
        case .failed(let failure):
            Image(systemName: "exclamationmark.triangle").font(.largeTitle).foregroundStyle(.orange)
            Text(message(failure)).multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
            HStack {
                // The way out of each failure, next to Retry (D4 应修 8).
                switch failure {
                case .tailscale: Button("打开 Tailscale") { OnboardingChecks.openTailscale() }
                case .remoteLogin: Button("打开共享设置") { OnboardingChecks.openSharing() }
                default: EmptyView()
                }
                Button("重试") { pairing.begin() }.keyboardShortcut(.defaultAction)
            }
        case .waiting(let image, let macName, let remaining):
            Text("用 iPhone 上的 Kitestring 或 Kite Voice 扫描").font(.headline)
            Image(nsImage: image).interpolation(.none).resizable().frame(width: 260, height: 260)
                .accessibilityLabel(Text("配对二维码"))
            Text("Mac：\(macName)").foregroundStyle(.secondary)
            Text("Kitestring：点「扫码配对」。Kite Voice：点「配对 Mac」。")
                .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
            Text("剩余 \(Self.clock(remaining))，只能用一次").monospacedDigit()
            Button("取消") { pairing.cancel() }
        case .redeemed(let device):
            Image(systemName: "checkmark.circle.fill").font(.largeTitle).foregroundStyle(.green)
            Text("已配对：\(device ?? String(localized: "iPhone"))").font(.headline)
            Text("回到 iPhone 继续。").foregroundStyle(.secondary)
        case .expired:
            Text("配对码已过期（10 分钟）。")
            Button("重新生成") { pairing.begin() }
        case .cancelled:
            Text("配对码已作废。")
            Button("重新生成") { pairing.begin() }
        }
    }

    private func message(_ failure: PairingModel.Failure) -> String {
        switch failure {
        case .tailscale: return String(localized: "没有读到这台 Mac 的 Tailscale 地址：打开 Tailscale 并登录后重试。")
        case .remoteLogin(let status): return HelperText.remoteLogin(status)
        case .busy: return String(localized: "另一个配对码已经打开（在终端或「预览」里，可能是 Claude Code 或 Codex 正在替你安装）：直接扫那个二维码，或在那边取消后再试。")
        case .other(let text): return text
        }
    }

    static func clock(_ seconds: Int) -> String { String(format: "%d:%02d", seconds / 60, seconds % 60) }
}
