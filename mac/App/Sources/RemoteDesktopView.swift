import AppKit
import ApplicationServices
import SwiftUI

/// 远程查看与操作 (docs/DESKTOP.md §3, §6): the switch (off by default), the two macOS grants with
/// a button for each that asks for it or opens its pane, and who is watching right now.
struct RemoteDesktopView: View {
    @ObservedObject var model: RemoteDesktopModel
    private let timer = Timer.publish(every: 2, on: .main, in: .common).autoconnect()

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("远程查看与操作").font(.title3.bold())
            Toggle("允许远程查看与操作", isOn: Binding(get: { model.enabled }, set: { model.setEnabled($0) }))
                .toggleStyle(.switch)
            Text("开启后，已配对的 iPhone 可以查看这台 Mac 的窗口，并点按、滚动和输入文字。不录制，不保存画面。")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if let error = model.error { Text(error).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true) }
            if model.viewers > 0, let title = model.indicator.menuTitle {
                HStack {
                    Image(systemName: "eye.circle.fill").foregroundStyle(.orange)
                    Text(title)
                    Spacer()
                    Button("断开") { model.disconnectAll() }
                }
            }
            Divider()
            Text("系统授权").font(.headline)
            RemoteDesktopGrantRows(model: model)
        }
        .padding(20)
        .frame(width: 480)
        .onAppear { model.refreshGrants() }
        .onReceive(timer) { _ in model.refreshGrants() }
    }
}

/// The two grants with a button for each that asks for it or opens its pane, and 「退出并重新打开」
/// (build 109: also in the setup assistant's optional step).
struct RemoteDesktopGrantRows: View {
    @ObservedObject var model: RemoteDesktopModel

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            grantRow(title: "屏幕录制", detail: "用于查看窗口和画面。", granted: model.grants.screenRecording, pane: .screenRecording) {
                _ = CGRequestScreenCaptureAccess()
            }
            grantRow(title: "辅助功能", detail: "用于点按、滚动和输入；没有它只能查看。", granted: model.grants.accessibility, pane: .accessibility) {
                _ = AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue(): true] as CFDictionary)
            }
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: model.grants.postEvents ? "checkmark.circle.fill" : "exclamationmark.circle")
                    .foregroundStyle(model.grants.postEvents ? .green : .orange)
                VStack(alignment: .leading, spacing: 4) {
                    Text("输入事件投递").bold()
                    if model.grants.postEvents { Text("当前进程可以投递输入事件。") }
                    else if model.grants.accessibility { Text("辅助功能已允许，输入投递尚未生效。请在空闲时退出并重新打开。") }
                    else { Text("未允许") }
                }.fixedSize(horizontal: false, vertical: true)
            }
            if model.captureNeedsRelaunch {
                Text("屏幕录制已允许，但画面仍取不到：退出并重新打开 \(AppInfo.displayName) 后才会生效。")
                    .font(.callout).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            }
            HStack(alignment: .firstTextBaseline) {
                Text("更改授权后，可能需要退出并重新打开 \(AppInfo.displayName) 才会生效。")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                Button("退出并重新打开") { model.relaunchNow() }
            }
        }
    }

    private func grantRow(title: LocalizedStringKey, detail: LocalizedStringKey, granted: Bool, pane: PrivacyPane,
                          request: @escaping () -> Void) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: granted ? "checkmark.circle.fill" : "exclamationmark.circle")
                .foregroundStyle(granted ? .green : .orange)
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(title).bold()
                    Text(granted ? "已允许" : "未允许").foregroundStyle(.secondary)
                }
                Text(detail).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                if !granted {
                    HStack {
                        Button("请求授权") { request(); model.refreshGrants() }
                        Button("打开系统设置") { NSWorkspace.shared.open(pane.url) }
                    }
                }
            }
        }
    }
}
