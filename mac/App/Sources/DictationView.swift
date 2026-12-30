import AppKit
import SwiftUI
import VibeHostCore

/// The phone's side of 本机听写: the helper's dictation.json.
struct HelperDictationEndpoint: DictationEndpoint {
    var usesLocal: Bool { KiteHelper.dictationEndpoint == KiteHelper.localDictationBase }
    var configured: Bool { KiteHelper.dictationEndpoint != nil }
    func useLocal() throws { try KiteHelper.useLocalDictation() }
    func off() throws { try KiteHelper.turnOffDictation() }
}

/// 本机听写 (docs/DECISIONS.md 5.19), for the window and the menu: LocalDictation.swift does the work
/// on its own queue; this keeps what the window shows.
@MainActor
final class DictationController: ObservableObject {
    static let shared = DictationController()

    @Published var phase: DictationPhase = .checking
    @Published var phoneUsesThisMac = false
    @Published var runtimeUpdatePending = false
    /// Bytes done and in all while the models download.
    @Published var download: (done: Int64, total: Int64)?
    @Published var downloadStage: DictationDownloader.Stage = .installing
    @Published var working = false
    @Published var error: String?
    /// Still to download, and the free space that needs.
    @Published var pending: (remaining: Int64, needed: Int64) = (0, 0)
    @Published var modelsOnDisk: Int64 = 0

    let layout = DictationLayout.standard(bundlePath: Bundle.main.bundlePath)
    private let agents = SystemDictationAgents(bundleID: Bundle.main.bundleIdentifier ?? "")
    private let queue = DispatchQueue(label: "kitestring.dictation", qos: .userInitiated)
    private var downloader: DictationDownloader?
    private var timer: Timer?
    /// One refresh at a time: a slow probe never piles up behind the 3-second timer.
    private var refreshing = false
    private var removing = false

    private var status: DictationStatus {
        DictationStatus(layout: layout, agents: agents, probe: LoopbackProbe(), appleSilicon: DictationHardware.appleSilicon)
    }
    private var switcher: DictationSwitch { DictationSwitch(status: status, endpoint: HelperDictationEndpoint()) }

    /// At launch: after an App update the processes move to the new runtime; a phone still
    /// waiting for the service (build 109, M3) is pointed at it once it answers.
    func launch() {
        let s = switcher
        queue.async { s.adoptRuntime(); DispatchQueue.main.async { self.refresh(); self.watchPhone() } }
    }

    /// Build 109 (M3): while the phone waits for the service (turned on, not answering yet: the
    /// first start prepares the model for the Neural Engine and can take minutes, or the login
    /// item waits for approval), a refresh every 5 s, for at most 30 minutes; each refresh points
    /// the phone once the service answers. Later launches and window refreshes keep checking.
    private var phoneTimer: Timer?
    func watchPhone() {
        guard phoneTimer == nil, layout.readState()?.phone == true else { return }
        let until = Date().addingTimeInterval(30 * 60)
        let t = Timer(timeInterval: 5, repeats: true) { _ in
            Task { @MainActor in
                let c = DictationController.shared
                if Date() > until || c.layout.readState()?.phone != true { c.phoneTimer?.invalidate(); c.phoneTimer = nil; return }
                c.refresh()
            }
        }
        t.tolerance = 1
        RunLoop.main.add(t, forMode: .common)
        phoneTimer = t
    }

    func refresh() {
        guard !refreshing, !removing else { return }
        refreshing = true
        let s = status, models = layout.models, sw = switcher
        queue.async {
            let phase = s.phase(), pending = s.download()
            sw.pointPhoneIfReady(phase)
            let phone = HelperDictationEndpoint().usesLocal
            let runtimePending = sw.needsRuntimeUpdate
            let size = Self.size(of: models)
            DispatchQueue.main.async {
                self.runtimeUpdatePending = runtimePending
                self.phase = phase; self.pending = pending; self.phoneUsesThisMac = phone; self.modelsOnDisk = size
                self.refreshing = false
            }
        }
    }

    /// While the window is open.
    func startPolling() {
        refresh()
        timer?.invalidate()
        let t = Timer(timeInterval: 3, repeats: true) { _ in Task { @MainActor in DictationController.shared.refresh() } }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }
    func stopPolling() { timer?.invalidate(); timer = nil }

    /// Downloads what is missing, then starts the processes and points the phone at them.
    func turnOn() {
        guard !working else { return }
        guard let manifest = status.manifest else {
            error = String(localized: "听写模型清单不可用。请重新安装完整的 App。")
            return
        }
        let need = status.download()
        if need.needed > 0, let free = DictationHardware.freeBytes(at: layout.home), free < need.needed {
            error = String(localized: "磁盘空间不够：下载和解压模型需要约 \(Self.bytes(need.needed)) 可用空间，现在只有 \(Self.bytes(free))。")
            return
        }
        working = true; error = nil
        let loader = DictationDownloader(layout: layout)
        downloader = loader
        downloadStage = .installing
        if need.remaining > 0 { download = (0, need.remaining) }
        queue.async {
            let failure: String?
            do {
                try loader.run(manifest.models, stage: { stage in
                    DispatchQueue.main.async {
                        guard self.downloader === loader, !loader.isCancelled else { return }
                        self.downloadStage = stage
                    }
                }) { done, total in
                    DispatchQueue.main.async {
                        guard self.downloader === loader, !loader.isCancelled else { return }
                        self.download = (done, total)
                    }
                }
                failure = nil
            } catch {
                failure = Self.describe(error)
            }
            DispatchQueue.main.async {
                // Stop offering Cancel and decide whether to start on the same
                // main-actor turn, even if the last progress event was queued.
                guard self.downloader === loader else { return }
                self.working = false; self.download = nil; self.downloader = nil
                guard !loader.isCancelled, failure == nil else {
                    self.error = loader.isCancelled ? nil : failure
                    self.refresh()
                    return
                }
                self.perform { service in
                    try service.enable()
                    DispatchQueue.main.async { self.watchPhone() }
                }
            }
        }
    }

    func cancel() {
        downloader?.cancel()
        download = nil
    }

    func turnOff() {
        perform { try $0.disable() }
    }

    /// Reserve the same serial queue and the UI before uninstalling the
    /// helper. A download cannot slip an enable behind the cleanup.
    func performRemoval(_ work: @escaping (DictationSwitch) -> Void) {
        precondition(!working)
        working = true; removing = true
        let service = switcher
        queue.async { work(service) }
    }

    func endRemoval() {
        removing = false; working = false
        refresh()
    }

    /// Another dictation service already runs on this Mac: the phone may use it.
    func usePhone() {
        perform { try $0.usePhone() }
    }

    func removeModels() {
        perform { try $0.removeModels() }
    }

    func openApproval() { agents.openSettings() }
    func openLogs() {
        try? FileManager.default.createDirectory(atPath: layout.logs, withIntermediateDirectories: true)
        NSWorkspace.shared.open(URL(fileURLWithPath: layout.logs))
    }

    private func perform(_ body: @escaping (DictationSwitch) throws -> Void) {
        guard !working else { return }
        working = true; error = nil
        let s = switcher
        queue.async {
            var message: String?
            do { try body(s) } catch { message = Self.describe(error) }
            DispatchQueue.main.async { self.working = false; self.error = message; self.refresh() }
        }
    }

    nonisolated static func describe(_ error: Error) -> String {
        switch error {
        case DictationError.notReady:
            return String(localized: "听写服务尚未就绪。请检查登录项和服务状态后重试。")
        case DictationError.modelBusy:
            return String(localized: "另一个窗口正在处理听写模型。请稍后重试。")
        case DictationError.modelLocation:
            return String(localized: "听写目录不可用。请确认 models 和 downloads 是可写入的本地文件夹。")
        case DictationError.missingModels:
            return String(localized: "模型文件不完整。请先关闭本机听写，再重新打开以补齐文件。")
        case DictationError.stillRegistered:
            return String(localized: "部分听写进程仍在登录项中。请再试一次，或查看系统设置里的登录项。")
        case DictationError.stillEnabled:
            return String(localized: "请先关闭听写，再删除模型。")
        case DictationError.checksum(let name):
            return String(localized: "\(name) 下载后未通过校验。请重试。若仍有问题，请联系技术支持。")
        case DictationError.unpack(let name), DictationError.missingAfterUnpack(let name):
            return String(localized: "\(name) 没能解压。请再试一次。")
        case is URLError:
            return String(localized: "下载中断了（网络）。再点一次会下载还没完成的模型（已完成的不再下载）。")
        default:
            return String(localized: "没能完成：\(String(describing: error))")
        }
    }

    nonisolated static func bytes(_ n: Int64) -> String { ByteCountFormatter.string(fromByteCount: n, countStyle: .file) }

    nonisolated static func size(of path: String) -> Int64 {
        guard let e = FileManager.default.enumerator(at: URL(fileURLWithPath: path), includingPropertiesForKeys: [.totalFileAllocatedSizeKey]) else { return 0 }
        var total: Int64 = 0
        for case let url as URL in e { total += Int64((try? url.resourceValues(forKeys: [.totalFileAllocatedSizeKey]))?.totalFileAllocatedSize ?? 0) }
        return total
    }
}

struct DictationView: View {
    @ObservedObject var dictation: DictationController

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("本机听写").font(.title3.bold())
            Text("在这台 Mac 上识别 iPhone 的语音输入。录音只在手机和这台 Mac 之间传输，由这台 Mac 上的两个识别引擎（Whisper、Qwen3-ASR）处理；你的词典和改正记录也只留在这台 Mac 上，越用越准。")
                .fixedSize(horizontal: false, vertical: true)
            Text("装了 Claude Code 或 Codex 时，识别结果再用你自己的账户润色（优先用 Claude Code）：这一步的文字会发给 Anthropic 或 OpenAI。")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Divider()
            content
            if dictation.runtimeUpdatePending && dictation.phase != .missingModels && dictation.phase != .incomplete {
                Text("听写组件还没完成更新。请在听写结束后退出并重新打开 App。")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if let error = dictation.error {
                Text(error).foregroundStyle(.red).font(.callout).fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(24)
        .frame(width: 540)
        .onAppear { dictation.startPolling() }
        .onDisappear { dictation.stopPolling() }
    }

    @ViewBuilder private var content: some View {
        switch dictation.phase {
        case .checking:
            ProgressView().controlSize(.small)
        case .otherNotReady:
            Text("另一套听写服务还未就绪。请检查它的识别引擎，旧版服务可先在本机听写一次。")
                .fixedSize(horizontal: false, vertical: true)
        case .missingModels:
            Text("模型文件不完整。请先关闭本机听写，再重新打开以补齐文件。")
                .fixedSize(horizontal: false, vertical: true)
            Button("关闭本机听写") { dictation.turnOff() }.disabled(dictation.working)
        case .incomplete:
            Text("部分听写进程未注册。请先关闭本机听写，再重新打开。")
                .fixedSize(horizontal: false, vertical: true)
            Button("关闭本机听写") { dictation.turnOff() }.disabled(dictation.working)
        case .notBundled:
            Text("这个版本没有带本机听写。")
        case .needsAppleSilicon:
            Text("本机听写需要 Apple 芯片的 Mac。")
        case .otherService:
            Text("这台 Mac 上已经有一套听写服务在运行（不是本 App 启动的），本 App 不另起一套。")
                .fixedSize(horizontal: false, vertical: true)
            if dictation.phoneUsesThisMac {
                Text("手机的语音输入正由它识别。").foregroundStyle(.secondary)
            } else {
                Button("让手机使用它") { dictation.usePhone() }.disabled(dictation.working)
            }
        case .portTaken(let port):
            Text("端口 \(String(port)) 已被别的程序占用，本机听写无法启动。退出那个程序后再打开这个窗口。")
                .fixedSize(horizontal: false, vertical: true)
        case .off(let modelsReady):
            if let progress = dictation.download {
                ProgressView(value: Double(progress.done), total: Double(max(progress.total, 1)))
                Group {
                    if dictation.downloadStage == .installing {
                        Text("正在校验和安装模型…")
                    } else {
                        Text("正在下载模型：\(DictationController.bytes(progress.done)) / \(DictationController.bytes(progress.total))")
                    }
                }.font(.callout).foregroundStyle(.secondary)
                HStack { Spacer(); Button("取消") { dictation.cancel() } }
            } else if dictation.working {
                ProgressView().controlSize(.small)
            } else {
                if modelsReady {
                    Text("模型已下载。")
                } else {
                    Text("打开时会下载约 \(DictationController.bytes(dictation.pending.remaining)) 的识别模型（来自 Hugging Face，逐个校验），放在这台 Mac 的「应用程序支持」文件夹里。")
                        .fixedSize(horizontal: false, vertical: true)
                }
                if DictationHardware.memoryGB < 16 {
                    Text("这台 Mac 的内存是 \(DictationHardware.memoryGB) GB：可以用，长段话会慢一些。")
                        .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                HStack {
                    if dictation.modelsOnDisk > 0 {
                        Button("删除已下载的模型（\(DictationController.bytes(dictation.modelsOnDisk))）", role: .destructive) { dictation.removeModels() }
                    }
                    Spacer()
                    Button("打开本机听写") { dictation.turnOn() }.keyboardShortcut(.defaultAction)
                }
            }
        case .needsApproval:
            Text("请在「系统设置 › 通用 › 登录项」里允许 \(AppName.value) 在后台运行，本机听写才会启动。")
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("打开登录项设置…") { dictation.openApproval() }
                Spacer()
                Button("关闭本机听写") { dictation.turnOff() }.disabled(dictation.working)
            }
        case .starting:
            Text("正在等待听写服务就绪。")
            Text("第一次启动要为神经网络引擎准备模型，可能要几分钟。")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("打开日志文件夹") { dictation.openLogs() }
                Spacer()
                Button("关闭本机听写") { dictation.turnOff() }.disabled(dictation.working)
            }
        case .on(let polish):
            Text("本机听写已开启。")
            if dictation.phoneUsesThisMac {
                Text("手机的语音输入由这台 Mac 识别。").foregroundStyle(.secondary)
            } else {
                Button("让手机使用本机听写") { dictation.usePhone() }.disabled(dictation.working)
            }
            Group {
                switch polish {
                case .claude?: Text("润色：用 Claude Code（你的账户）。")
                case .codex?: Text("润色：用 Codex（你的账户）。")
                case nil: Text("没找到 Claude Code 或 Codex：只识别，不润色。装好并登录其中一个后，关闭再打开本机听写。")
                }
            }
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("打开日志文件夹") { dictation.openLogs() }
                Spacer()
                Button("关闭本机听写") { dictation.turnOff() }.disabled(dictation.working)
            }
        }
    }
}
