import Darwin
import ServiceManagement
import XCTest

/// 本机听写 (LocalDictation.swift, docs/DECISIONS.md 5.19) without launchd or the network: the
/// manifest the runtime carries, every state the window shows, turning it on and off, and the
/// downloader's check and unpacking (from file:// URLs).
final class LocalDictationTests: XCTestCase {
    var root = ""
    override func setUpWithError() throws {
        var template = Array("/tmp/kite-dictation-test.XXXXXX".utf8CString)
        root = String(cString: mkdtemp(&template)!)
    }
    override func tearDownWithError() throws {
        if !root.isEmpty { try? FileManager.default.removeItem(atPath: root) }
    }

    final class FakeAgents: DictationAgentService {
        var statuses: [DictationRole: SMAppService.Status] = [:]
        var calls: [String] = []
        var failRegister = false
        var stuckRole: DictationRole?
        var failUnregister = false
        var failRole: DictationRole?
        var failRestart: DictationRole?
        var approval: DictationRole?
        var missing: DictationRole?
        var enabledWithError: DictationRole?
        func status(_ role: DictationRole) -> SMAppService.Status { statuses[role] ?? .notRegistered }
        func register(_ role: DictationRole) throws {
            if enabledWithError == role {
                statuses[role] = .enabled
                throw NSError(domain: "SMAppServiceErrorDomain", code: 1)
            }
            if approval == role {
                statuses[role] = .requiresApproval
                throw NSError(domain: "SMAppServiceErrorDomain", code: 1)
            }
            if missing == role { statuses[role] = .notFound; return }
            if failRegister || failRole == role { throw NSError(domain: "SMAppServiceErrorDomain", code: 1) }
            calls.append("register \(role.rawValue)"); statuses[role] = .enabled
        }
        func unregister(_ role: DictationRole) throws {
            calls.append("unregister \(role.rawValue)")
            if failUnregister { throw NSError(domain: "TestUnregister", code: 17) }
            if role != stuckRole { statuses[role] = .notRegistered }
        }
        func restart(_ role: DictationRole) -> Bool { calls.append("restart \(role.rawValue)"); return role != failRestart }
        func openSettings() {}
    }
    struct FakeProbe: DictationProbe {
        var answer: (up: Bool, polish: PolishEngine?)?
        var ports: Set<Int> = []
        var ready: Set<DictationRole> = []
        func service() -> (up: Bool, polish: PolishEngine?)? { answer }
        func listening(_ port: Int) -> Bool { ports.contains(port) }
        func engineReady(_ role: DictationRole) -> Bool { ready.contains(role) }
    }
    final class FakeEndpoint: DictationEndpoint {
        var current: String?
        var usesLocal: Bool { current == "local" }
        var configured: Bool { current != nil }
        func useLocal() throws { current = "local" }
        func off() throws { current = nil }
    }

    /// A runtime folder with a launcher and the given manifest, and the user's folder beside it.
    func layout(manifest: String? = nil, version: String = "v1") throws -> DictationLayout {
        let l = DictationLayout(runtime: root + "/App.app/Contents/Resources/Dictation", home: root + "/support", logs: root + "/logs")
        try FileManager.default.createDirectory(atPath: l.runtime + "/bin", withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: l.runtime + "/bin/kite-dictation", contents: Data("#!/bin/sh\n".utf8), attributes: [.posixPermissions: 0o755])
        try (manifest ?? #"{"models":[{"id":"m","title":"M","url":"file:///nowhere","size":3,"sha256":"x","unpack":"none","file":"m.bin","check":"m.bin"}]}"#)
            .write(toFile: l.manifestPath, atomically: true, encoding: .utf8)
        try version.write(toFile: l.runtime + "/VERSION", atomically: true, encoding: .utf8)
        return l
    }

    private func placeModel(_ l: DictationLayout) throws {
        try FileManager.default.createDirectory(atPath: l.models, withIntermediateDirectories: true)
        try "abc".write(toFile: l.models + "/m.bin", atomically: true, encoding: .utf8)
    }

    func testTheManifestPinsEveryModel() throws {
        let path = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../../voice/service/tools/bundle/manifest.json").standardized.path
        let manifest = try XCTUnwrap(DictationManifest.load(path))
        XCTAssertEqual(manifest.models.prefix(2).map(\.id), ["whisper", "whisper-coreml"])
        XCTAssertEqual(Set(manifest.models.map(\.file)).count, manifest.models.count, "each downloads to its own file")
        for m in manifest.models {
            XCTAssertEqual(m.url.scheme, "https", m.id)
            XCTAssertEqual(m.url.host, "huggingface.co", m.id)
            XCTAssertTrue(m.url.path.contains("/resolve/") && m.url.path.range(of: "/resolve/[0-9a-f]{40}/", options: .regularExpression) != nil, "\(m.id): a fixed commit")
            XCTAssertNotNil(m.sha256.range(of: "^[0-9a-f]{64}$", options: .regularExpression), m.id)
            XCTAssertTrue(["none", "zip", "tar.bz2"].contains(m.unpack), m.id)
            XCTAssertGreaterThan(m.size, 0, m.id)
            XCTAssertFalse(m.check.hasPrefix("/") || m.check.contains(".."), m.id)
        }
        // What asr2/server.py loads: the three networks and the tokenizer folder, in one model folder.
        let qwen = manifest.models.filter { $0.id.hasPrefix("asr2-") }.map(\.check)
        for need in ["conv_frontend.onnx", "encoder.int8.onnx", "decoder.int8.onnx", "tokenizer/vocab.json", "tokenizer/merges.txt"] {
            XCTAssertTrue(qwen.contains { $0.hasPrefix("sherpa-onnx-qwen3-asr-") && $0.hasSuffix("/" + need) }, need)
        }
        // whisper.cpp finds the CoreML encoder beside the model by name.
        XCTAssertTrue(manifest.models[1].check.hasPrefix("ggml-large-v3-turbo-encoder.mlmodelc/"))
        XCTAssertEqual(manifest.models[1].unpackedSizes?["weights/weight.bin"], 1_273_969_152)
        XCTAssertGreaterThan(manifest.totalSize, 3_000_000_000)
    }

    func testEveryPhaseTheWindowShows() throws {
        let agents = FakeAgents()
        var probe = FakeProbe()
        func phase(_ l: DictationLayout, silicon: Bool = true) -> DictationPhase {
            DictationStatus(layout: l, agents: agents, probe: probe, appleSilicon: silicon).phase()
        }
        let missing = DictationLayout(runtime: root + "/none", home: root + "/support", logs: root + "/logs")
        XCTAssertEqual(phase(missing), .notBundled)
        let l = try layout()
        XCTAssertEqual(phase(l, silicon: false), .needsAppleSilicon)
        XCTAssertEqual(phase(l), .off(modelsReady: false))
        // The model in place (a file of its full size).
        try FileManager.default.createDirectory(atPath: l.models, withIntermediateDirectories: true)
        try "abc".write(toFile: l.models + "/m.bin", atomically: true, encoding: .utf8)
        XCTAssertEqual(phase(l), .off(modelsReady: true))
        XCTAssertEqual(DictationStatus(layout: l, agents: agents, probe: probe, appleSilicon: true).download().remaining, 0)
        // Someone else's service on 3005 (DictationMenu's): left alone; a port taken by another program.
        probe.answer = (true, .claude)
        XCTAssertEqual(phase(l), .otherService)
        probe.answer = (false, .claude)
        XCTAssertEqual(phase(l), .otherNotReady)
        probe.answer = nil; probe.ports = [3010]
        XCTAssertEqual(phase(l), .portTaken(3010))
        probe.ports = []
        // Ours: waiting for approval, starting, on (with and without Claude Code).
        agents.statuses = [.whisper: .enabled, .asr2: .requiresApproval, .service: .enabled]
        XCTAssertEqual(phase(l), .needsApproval)
        agents.statuses = [.whisper: .enabled, .asr2: .enabled, .service: .enabled]
        probe.answer = (true, .claude); probe.ports = [3005, 3008, 3010]
        XCTAssertEqual(phase(l), .starting, "the engines do not answer yet")
        probe.ready = [.whisper, .asr2]
        probe.answer = (false, .claude)
        XCTAssertEqual(phase(l), .starting, "an HTTP response alone is not enough")
        probe.answer = (true, .claude)
        XCTAssertEqual(phase(l), .on(polish: .claude))
        probe.answer = (true, .codex)
        XCTAssertEqual(phase(l), .on(polish: .codex))
        probe.answer = (true, nil)
        XCTAssertEqual(phase(l), .on(polish: nil))
        try FileManager.default.removeItem(atPath: l.models + "/m.bin")
        XCTAssertEqual(phase(l), .missingModels)
        try placeModel(l)
        // Half registered (an earlier attempt failed midway) is ours, not someone else's.
        agents.statuses = [.whisper: .enabled]
        XCTAssertEqual(phase(l), .incomplete)
    }

    func testHealthIdentifiesEachEngineAndRequiresRealBooleans() {
        func up(_ json: String) -> Bool? { LoopbackProbe.serviceAnswer(Data(json.utf8))?.up }
        func engine(_ role: DictationRole, _ json: String) -> Bool { LoopbackProbe.engineAnswer(role, Data(json.utf8)) }
        XCTAssertNil(up(#"{"ok":true}"#))
        XCTAssertNil(up(#"{"ok":1,"ready":true,"asr2":true}"#))
        XCTAssertEqual(up(#"{"ok":true,"ready":false,"asr2":true}"#), false)
        XCTAssertEqual(up(#"{"ok":true,"ready":1,"asr2":true}"#), false)
        XCTAssertEqual(up(#"{"ok":true,"ready":null,"asr2":true}"#), false)
        XCTAssertEqual(up(#"{"ok":true,"dependencies":{"whisper":{"status":"ready"}}}"#), true)
        XCTAssertEqual(up(#"{"ok":true,"ready":true,"polishEngine":null}"#), true)
        XCTAssertTrue(engine(.whisper, #"{"status":"ok"}"#))
        XCTAssertFalse(engine(.whisper, "<html>OK</html>"))
        XCTAssertFalse(engine(.whisper, #"{"status":"loading"}"#))
        XCTAssertTrue(engine(.asr2, #"{"engine":"qwen3_asr","ok":true}"#))
        XCTAssertFalse(engine(.asr2, #"{"engine":"qwen3_asr","ok":1}"#))
        XCTAssertFalse(engine(.asr2, #"{"engine":"other","ok":true}"#))
    }

    func testRollbackAndRecheckBeforeChangingPhoneOrModels() throws {
        let l = try layout()
        try placeModel(l)
        let agents = FakeAgents(), phone = FakeEndpoint()
        let s = DictationSwitch(status: DictationStatus(layout: l, agents: agents, probe: FakeProbe(), appleSilicon: true),
                                endpoint: phone)
        agents.failRole = .asr2
        XCTAssertThrowsError(try s.enable())
        XCTAssertEqual(agents.calls, ["register whisper", "unregister whisper"])
        XCTAssertNil(l.readState())
        agents.failRole = nil
        try s.enable()
        XCTAssertThrowsError(try s.usePhone())
        XCTAssertNil(phone.current)
        XCTAssertThrowsError(try s.removeModels())
        try "r2".write(toFile: l.runtime + "/VERSION", atomically: true, encoding: .utf8)
        agents.failRestart = .asr2
        XCTAssertFalse(s.adoptRuntime())
        XCTAssertEqual(l.readState()?.runtime, "v1")
        XCTAssertTrue(s.needsRuntimeUpdate)
        agents.failRestart = nil
        XCTAssertTrue(s.adoptRuntime())
        XCTAssertFalse(s.needsRuntimeUpdate)
        XCTAssertEqual(l.readState(), .init(enabled: true, runtime: "r2", phone: true))
    }

    func testAgentRegistrationVerifiesTheResultAndRollsBackOnlyWhatItAdded() throws {
        let l = try layout()
        try placeModel(l)
        let agents = FakeAgents(), phone = FakeEndpoint()
        let s = DictationSwitch(status: DictationStatus(layout: l, agents: agents, probe: FakeProbe(), appleSilicon: true),
                                endpoint: phone)
        for role in DictationRole.allCases { agents.statuses[role] = .notFound }
        agents.missing = .service
        XCTAssertThrowsError(try s.enable())
        XCTAssertFalse(s.status.registered)
        XCTAssertEqual(agents.calls.suffix(2), ["unregister asr2", "unregister whisper"])
        XCTAssertNil(l.readState())
        agents.missing = nil
        for role in DictationRole.allCases { agents.statuses[role] = .notFound }
        try s.enable()
        XCTAssertTrue(DictationRole.allCases.allSatisfy { agents.status($0) == .enabled })
        agents.statuses[.asr2] = .notFound
        agents.calls = []
        try s.disable()
        XCTAssertEqual(agents.calls, ["unregister service", "unregister whisper"])
        agents.approval = .whisper
        try s.enable()
        XCTAssertEqual(s.status.phase(), .needsApproval)
        XCTAssertEqual(agents.status(.service), .enabled)
        XCTAssertEqual(l.readState()?.phone, true)
        XCTAssertNil(phone.current)
        try s.disable()
        try FileManager.default.removeItem(atPath: l.statePath)
        try FileManager.default.createDirectory(atPath: l.statePath, withIntermediateDirectories: true)
        XCTAssertThrowsError(try s.enable(), "a state write failure rolls back newly added agents")
        XCTAssertFalse(s.status.registered)
    }

    func testPortTakenDuringModelDownloadDoesNotAdoptForeignProcesses() throws {
        let l = try layout()
        try placeModel(l)
        let agents = FakeAgents(), phone = FakeEndpoint()
        for probe in [FakeProbe(answer: (true, .codex)), FakeProbe(answer: (false, nil)), FakeProbe(ports: [3010])] {
            let s = DictationSwitch(status: DictationStatus(layout: l, agents: agents, probe: probe, appleSilicon: true),
                                    endpoint: phone)
            XCTAssertThrowsError(try s.enable())
            XCTAssertTrue(agents.calls.isEmpty)
            XCTAssertNil(l.readState())
            XCTAssertNil(phone.current)
        }
    }

    func testApprovalAndExistingServicesDoNotNeedARestartOrRollback() throws {
        let l = try layout()
        try placeModel(l)
        let agents = FakeAgents(), endpoint = FakeEndpoint()
        let s = DictationSwitch(status: DictationStatus(layout: l, agents: agents, probe: FakeProbe(), appleSilicon: true),
                                endpoint: endpoint)
        agents.statuses[.whisper] = .enabled
        agents.enabledWithError = .service
        XCTAssertThrowsError(try s.enable())
        XCTAssertEqual(agents.status(.whisper), .enabled)
        XCTAssertEqual(agents.status(.service), .notRegistered)
        XCTAssertEqual(agents.status(.asr2), .notRegistered)
        for role in DictationRole.allCases { agents.statuses[role] = .requiresApproval }
        agents.calls = []
        try l.writeState(.init(enabled: true, runtime: "r0", phone: true))
        XCTAssertTrue(s.adoptRuntime())
        XCTAssertEqual(l.readState(), .init(enabled: true, runtime: "v1", phone: true))
        XCTAssertTrue(agents.calls.isEmpty)
        XCTAssertNil(endpoint.current)
    }

    func testExplicitPhoneAssignmentRevalidatesOwnedAndOtherServices() throws {
        let l = try layout()
        try placeModel(l)
        let agents = FakeAgents(), endpoint = FakeEndpoint()
        func owner(_ ready: Bool) -> DictationSwitch {
            let probe = FakeProbe(answer: (ready, .claude), ready: [.whisper, .asr2])
            return DictationSwitch(status: DictationStatus(layout: l, agents: agents, probe: probe, appleSilicon: true),
                                   endpoint: endpoint)
        }
        for active in [false, true] {
            if active { for role in DictationRole.allCases { agents.statuses[role] = .enabled } }
            endpoint.current = nil
            XCTAssertThrowsError(try owner(false).usePhone())
            XCTAssertNil(endpoint.current)
            try owner(true).usePhone()
            XCTAssertEqual(endpoint.current, "local")
        }
    }

    func testTurningItOnAndOff() throws {
        let l = try layout(version: "r1")
        let agents = FakeAgents(), endpoint = FakeEndpoint()
        let s = DictationSwitch(status: DictationStatus(layout: l, agents: agents, probe: FakeProbe(), appleSilicon: true), endpoint: endpoint)
        // Turned off without ever being on (the uninstall does this): no folder appears.
        try s.disable()
        XCTAssertFalse(FileManager.default.fileExists(atPath: l.home))
        try placeModel(l)
        try s.enable()
        XCTAssertEqual(agents.calls, ["register whisper", "register asr2", "register service"])
        // Build 109 (M3): the phone is pointed at it only once it answers.
        XCTAssertNil(endpoint.current, "not answering yet: the phone keeps its own recognition")
        XCTAssertEqual(l.readState(), .init(enabled: true, runtime: "r1", phone: true))
        XCTAssertTrue(s.pointPhoneIfReady(.starting))
        XCTAssertTrue(s.pointPhoneIfReady(.needsApproval))
        XCTAssertNil(endpoint.current)
        XCTAssertTrue(s.pointPhoneIfReady(.on(polish: nil)), "stale ready snapshot cannot override a failed probe")
        XCTAssertNil(endpoint.current)
        let ready = DictationSwitch(status: DictationStatus(layout: l, agents: agents,
            probe: FakeProbe(answer: (true, nil), ready: [.whisper, .asr2]), appleSilicon: true), endpoint: endpoint)
        // Astra r1: chosen another Mac meanwhile: kept, and nothing pending any more.
        endpoint.current = "https://other.example.ts.net"
        XCTAssertFalse(ready.pointPhoneIfReady(.on(polish: nil)))
        XCTAssertEqual(endpoint.current, "https://other.example.ts.net")
        XCTAssertEqual(l.readState(), .init(enabled: true, runtime: "r1"))
        try l.writeState(.init(enabled: true, runtime: "r1", phone: true))
        endpoint.current = nil
        XCTAssertFalse(ready.pointPhoneIfReady(.on(polish: .claude)))
        XCTAssertEqual(endpoint.current, "local")
        XCTAssertEqual(l.readState(), .init(enabled: true, runtime: "r1"))
        // Pointed once: a user who then sends the phone elsewhere is not overruled.
        endpoint.current = "https://other.example.ts.net"
        XCTAssertFalse(s.pointPhoneIfReady(.on(polish: nil)))
        XCTAssertEqual(endpoint.current, "https://other.example.ts.net")
        endpoint.current = "local"
        // Same runtime at the next launch: nothing restarts. A new one (App update): all three.
        agents.calls = []
        XCTAssertFalse(s.adoptRuntime())
        try "r2".write(toFile: l.runtime + "/VERSION", atomically: true, encoding: .utf8)
        XCTAssertTrue(s.adoptRuntime())
        XCTAssertEqual(agents.calls, ["restart whisper", "restart asr2", "restart service"])
        XCTAssertEqual(l.readState(), .init(enabled: true, runtime: "r2"))
        agents.calls = []
        try s.disable()
        XCTAssertEqual(agents.calls, ["unregister service", "unregister asr2", "unregister whisper"])
        XCTAssertNil(endpoint.current)
        XCTAssertEqual(l.readState()?.enabled, false)
        XCTAssertFalse(s.adoptRuntime(), "off: nothing to restart")
        // The phone set to another Mac's service is not ours to clear.
        endpoint.current = "https://other.example.ts.net"
        try s.disable()
        XCTAssertEqual(endpoint.current, "https://other.example.ts.net")
        // Registration refused: the phone is not pointed at a service that will not run.
        agents.failRegister = true; endpoint.current = nil
        XCTAssertThrowsError(try s.enable())
        XCTAssertNil(endpoint.current)
    }

    func testInterruptedArchiveNeverCountsAsInstalledAndCanBeRepaired() throws {
        let fm = FileManager.default, l = try layout()
        let src = root + "/x.mlmodelc", archive = root + "/x.zip", target = l.models + "/x.mlmodelc"
        for folder in [src, target] { try fm.createDirectory(atPath: folder + "/weights", withIntermediateDirectories: true) }
        let header = "/coremldata.bin", blob = "/weights/weight.bin"
        try "old".write(toFile: target + header, atomically: true, encoding: .utf8)
        try "old".write(toFile: target + blob, atomically: true, encoding: .utf8)
        try "new".write(toFile: src + header, atomically: true, encoding: .utf8)
        func pack() throws -> DictationAsset {
            if fm.fileExists(atPath: archive) { try fm.removeItem(atPath: archive) }
            let zip = Process()
            zip.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
            zip.arguments = ["-c", "-k", "--keepParent", src, archive]
            try zip.run(); zip.waitUntilExit()
            XCTAssertEqual(zip.terminationStatus, 0)
            return DictationAsset(id: "test", title: "X", url: URL(fileURLWithPath: archive),
                                  size: Int64(try Data(contentsOf: URL(fileURLWithPath: archive)).count),
                                  sha256: try DictationDownloader.sha256(of: archive), unpack: "zip",
                                  file: "x.zip", check: "x.mlmodelc" + header,
                                  unpackedSizes: ["coremldata.bin": 3, "weights/weight.bin": 11])
        }
        let partial = try pack()
        XCTAssertFalse(l.installed(partial), "a header and truncated weights are insufficient")
        XCTAssertThrowsError(try DictationDownloader(layout: l).run([partial]) { _, _ in }) {
            XCTAssertEqual($0 as? DictationError, .missingAfterUnpack("X"))
        }
        XCTAssertEqual(try String(contentsOfFile: target + header, encoding: .utf8), "old")
        XCTAssertEqual(try String(contentsOfFile: target + blob, encoding: .utf8), "old")
        try "all weights".write(toFile: src + blob, atomically: true, encoding: .utf8)
        let complete = try pack()
        let scratch = l.downloads + "/.extract-x.zip"
        try fm.createDirectory(atPath: scratch, withIntermediateDirectories: true)
        try "unrelated".write(toFile: l.downloads + "/unrelated", atomically: true, encoding: .utf8)
        try DictationDownloader(layout: l).run([complete]) { _, _ in }
        XCTAssertTrue(l.installed(complete))
        XCTAssertEqual(try String(contentsOfFile: target + header, encoding: .utf8), "new")
        XCTAssertFalse(fm.fileExists(atPath: scratch))
        // Simulate the process disappearing after the swap, before housekeeping.
        let leftovers = ["x.zip", "x.zip.part", "x.zip.part.json", ".incoming-" + UUID().uuidString]
        for name in leftovers { try Data([0]).write(to: URL(fileURLWithPath: l.downloads + "/" + name)) }
        try fm.createDirectory(atPath: scratch, withIntermediateDirectories: true)
        try DictationDownloader(layout: l).run([complete]) { _, _ in XCTFail("must not download a complete model again") }
        XCTAssertFalse(fm.fileExists(atPath: scratch))
        for name in leftovers { XCTAssertFalse(fm.fileExists(atPath: l.downloads + "/" + name)) }
        XCTAssertTrue(fm.fileExists(atPath: l.downloads + "/unrelated"))
        try fm.removeItem(atPath: target + blob)
        try fm.createSymbolicLink(atPath: target + blob, withDestinationPath: src + blob)
        XCTAssertFalse(l.installed(complete), "the model needs its own weights")
    }

    func testModelMutationLockAndManifestOwnership() throws {
        let l = try layout()
        let asset = try XCTUnwrap(DictationManifest.load(l.manifestPath)?.models.first)
        let dir = DictationAsset(id: "archive", title: "X", url: asset.url, size: 20, sha256: "x",
                                 unpack: "zip", file: "x.zip", check: "model/check")
        func single(_ check: String) -> DictationAsset {
            DictationAsset(id: "file", title: "Y", url: asset.url, size: 9, sha256: "y",
                           unpack: "none", file: "file", check: check)
        }
        XCTAssertFalse(DictationManifest(models: [dir, single("model/extra")]).valid)
        XCTAssertFalse(DictationManifest(models: [single("../other")]).valid)
        XCTAssertTrue(DictationManifest(models: [dir, single("another/model")]).valid)
        let agents = FakeAgents()
        let s = DictationSwitch(status: DictationStatus(layout: l, agents: agents, probe: FakeProbe(), appleSilicon: true),
                                endpoint: FakeEndpoint())
        try placeModel(l)
        do {
            let fd = try l.lockModels()
            defer { close(fd) }
            XCTAssertThrowsError(try DictationDownloader(layout: l).run([asset]) { _, _ in }) {
                XCTAssertEqual($0 as? DictationError, .modelBusy)
            }
            XCTAssertThrowsError(try s.removeModels()) { XCTAssertEqual($0 as? DictationError, .modelBusy) }
            XCTAssertThrowsError(try s.enable()) { XCTAssertEqual($0 as? DictationError, .modelBusy) }
        }
        XCTAssertTrue(agents.calls.isEmpty)
        XCTAssertNil(l.readState())
        try DictationDownloader(layout: l).run([asset]) { _, _ in }
        try s.removeModels()
        XCTAssertThrowsError(try s.enable()) { XCTAssertEqual($0 as? DictationError, .missingModels) }
        XCTAssertTrue(agents.calls.isEmpty)
        XCTAssertNil(l.readState())
        try placeModel(l)
        try s.enable()
        XCTAssertTrue(s.status.registered)
    }

    func testModelLockAlsoProtectsRuntimeAndPhone() throws {
        let l = try layout()
        let agents = FakeAgents(), phone = FakeEndpoint()
        let s = DictationSwitch(status: DictationStatus(layout: l, agents: agents,
            probe: FakeProbe(answer: (true, nil), ready: [.whisper, .asr2]), appleSilicon: true), endpoint: phone)
        try s.usePhone()
        XCTAssertEqual(phone.current, "local")
        XCTAssertFalse(FileManager.default.fileExists(atPath: l.home))
        phone.current = nil
        try placeModel(l)
        let original = DictationLayout.State(enabled: true, runtime: "old", phone: true)
        try l.writeState(original)
        for role in DictationRole.allCases { agents.statuses[role] = .enabled }
        do {
            let fd = try l.lockModels()
            defer { close(fd) }
            XCTAssertThrowsError(try s.disable()) { XCTAssertEqual($0 as? DictationError, .modelBusy) }
            XCTAssertThrowsError(try s.usePhone()) { XCTAssertEqual($0 as? DictationError, .modelBusy) }
            XCTAssertFalse(s.adoptRuntime())
            XCTAssertTrue(s.pointPhoneIfReady(.on(polish: nil)))
        }
        try FileManager.default.removeItem(atPath: l.models + "/m.bin")
        XCTAssertEqual(s.status.phase(), .missingModels)
        XCTAssertFalse(s.adoptRuntime())
        XCTAssertTrue(s.pointPhoneIfReady(.on(polish: nil)))
        XCTAssertTrue(agents.calls.isEmpty)
        XCTAssertNil(phone.current)
        XCTAssertEqual(l.readState(), original)
        XCTAssertFalse(s.needsRuntimeUpdate)
        try placeModel(l)
        XCTAssertTrue(s.needsRuntimeUpdate)
        agents.failUnregister = true
        XCTAssertThrowsError(try s.disable()) { XCTAssertEqual(($0 as NSError).domain, "TestUnregister") }
        XCTAssertEqual(l.readState(), .init(enabled: true, runtime: "old"))
        XCTAssertEqual(s.status.phase(), .on(polish: nil))
        XCTAssertFalse(s.pointPhoneIfReady(.on(polish: nil)))
        XCTAssertNil(phone.current)
        agents.failUnregister = false
        agents.stuckRole = .whisper
        XCTAssertThrowsError(try s.disable()) { XCTAssertEqual($0 as? DictationError, .stillRegistered) }
        XCTAssertEqual(l.readState(), .init(enabled: true, runtime: "old"))
        XCTAssertEqual(s.status.phase(), .incomplete)
        XCTAssertFalse(s.needsRuntimeUpdate)
        agents.stuckRole = nil
        try s.disable()
        XCTAssertFalse(s.status.registered)
        XCTAssertEqual(l.readState()?.enabled, false)
    }

    func testModelDirectoryAndSingleFileFailurePreserveOldData() throws {
        let fm = FileManager.default, l = try layout()
        let a = try XCTUnwrap(DictationManifest.load(l.manifestPath)?.models.first)
        try fm.createDirectory(atPath: l.home, withIntermediateDirectories: true)
        let other = root + "/other"
        try fm.createDirectory(atPath: other, withIntermediateDirectories: true)
        try fm.createSymbolicLink(atPath: l.models, withDestinationPath: other)
        XCTAssertThrowsError(try DictationDownloader(layout: l).run([a]) { _, _ in }) {
            XCTAssertEqual($0 as? DictationError, .modelLocation)
        }
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: other), [])
        try fm.removeItem(atPath: l.models)
        try placeModel(l)
        XCTAssertThrowsError(try DictationDownloader(layout: l).unpack(a, archive: l.downloads + "/missing"))
        XCTAssertEqual(try String(contentsOfFile: l.models + "/m.bin", encoding: .utf8), "abc")
    }

    func testCachedInstallAndCancellationBeforeAndAfterVerification() throws {
        let l = try layout()
        let fm = FileManager.default
        let original = root + "/source.bin"
        try "abc".write(toFile: original, atomically: true, encoding: .utf8)
        let asset = DictationAsset(id: "test", title: "M", url: URL(fileURLWithPath: original), size: 3,
                                   sha256: try DictationDownloader.sha256(of: original), unpack: "none",
                                   file: "m.bin", check: "m.bin")
        try fm.createDirectory(atPath: l.downloads, withIntermediateDirectories: true)
        try fm.copyItem(atPath: original, toPath: l.downloads + "/m.bin")
        weak var observed: DictationDownloader?
        do {
            let stopped = DictationDownloader(layout: l)
            observed = stopped
            stopped.cancel()
            XCTAssertThrowsError(try stopped.run([asset]) { _, _ in XCTFail("cancelled before run") }) {
                XCTAssertEqual($0 as? DictationError, .cancelled)
            }
            XCTAssertFalse(l.installed(asset))
        }
        XCTAssertNil(observed, "a downloader with no network work must not retain a session")
        var checks = 0
        XCTAssertThrowsError(try DictationDownloader.sha256(of: original) {
            checks += 1
            if checks == 2 { throw DictationError.cancelled }
        }) { XCTAssertEqual($0 as? DictationError, .cancelled) }
        let atHash = DictationDownloader(layout: l)
        XCTAssertThrowsError(try atHash.run([asset], stage: { status in
            XCTAssertEqual(status, .installing)
            atHash.cancel()
        }) { _, _ in XCTFail("already cancelled") }) {
            XCTAssertEqual($0 as? DictationError, .cancelled)
        }
        XCTAssertTrue(fm.fileExists(atPath: l.downloads + "/m.bin"))
        let atEnd = DictationDownloader(layout: l)
        var calls = 0, phases = [DictationDownloader.Stage]()
        XCTAssertThrowsError(try atEnd.run([asset], stage: { phases.append($0) }) { done, total in
            XCTAssertEqual(done, total)
            calls += 1
            atEnd.cancel()
        }) { XCTAssertEqual($0 as? DictationError, .cancelled) }
        XCTAssertEqual(calls, 1)
        XCTAssertTrue(l.installed(asset), "verified files remain for a later explicit retry")
        XCTAssertEqual(phases, [.installing])
        try DictationDownloader(layout: l).run([asset]) { _, _ in XCTFail("installed files are reused") }
    }

    func testDownloaderRejectsWrongSizeAndCachedSymlinks() throws {
        let l = try layout()
        let fm = FileManager.default, source = root + "/source", archive = l.downloads + "/m.bin"
        try "abc".write(toFile: source, atomically: true, encoding: .utf8)
        try fm.createDirectory(atPath: l.downloads, withIntermediateDirectories: true)
        try fm.createSymbolicLink(atPath: archive, withDestinationPath: source)
        let hash = try DictationDownloader.sha256(of: source)
        func asset(_ size: Int64) -> DictationAsset {
            DictationAsset(id: "test", title: "M", url: URL(fileURLWithPath: source), size: size,
                           sha256: hash, unpack: "none", file: "m.bin", check: "m.bin")
        }
        // A matching hash is not enough. The cache link itself is removed and
        // the source remains untouched, even if the second check fails.
        XCTAssertThrowsError(try DictationDownloader(layout: l).run([asset(4)]) { _, _ in }) {
            XCTAssertEqual($0 as? DictationError, .checksum("M"))
        }
        XCTAssertFalse(fm.fileExists(atPath: archive))
        XCTAssertEqual(try String(contentsOfFile: source, encoding: .utf8), "abc")
        try fm.createSymbolicLink(atPath: archive, withDestinationPath: source)
        try DictationDownloader(layout: l).run([asset(3)]) { _, _ in }
        XCTAssertTrue(l.installed(asset(3)))
        XCTAssertEqual(try String(contentsOfFile: source, encoding: .utf8), "abc")
    }

    func testExtractorCancellationAndDeadline() throws {
        let l = try layout()
        for cancel in [true, false] {
            let loader = DictationDownloader(layout: l)
            loader.extractionTimeout = cancel ? 7 : 0.25
            let extractor = Process()
            extractor.executableURL = URL(fileURLWithPath: "/bin/sleep")
            extractor.arguments = ["12"]
            if cancel { DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) { loader.cancel() } }
            let start = DispatchTime.now()
            XCTAssertThrowsError(try loader.runExtractor(extractor, title: "test")) {
                XCTAssertEqual($0 as? DictationError, cancel ? .cancelled : .unpack("test"))
            }
            XCTAssertFalse(extractor.isRunning)
            XCTAssertLessThan(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds, 6_000_000_000)
        }
    }

    func testTheDownloaderChecksAndUnpacks() throws {
        let fm = FileManager.default
        let src = root + "/src"
        try fm.createDirectory(atPath: src + "/enc.mlmodelc", withIntermediateDirectories: true)
        try fm.createDirectory(atPath: src + "/qwen/sub", withIntermediateDirectories: true)
        try "model".write(toFile: src + "/model.bin", atomically: true, encoding: .utf8)
        try "coreml".write(toFile: src + "/enc.mlmodelc/coremldata.bin", atomically: true, encoding: .utf8)
        try "onnx".write(toFile: src + "/qwen/sub/decoder.int8.onnx", atomically: true, encoding: .utf8)
        func run(_ tool: String, _ args: [String], cwd: String) throws {
            let p = Process(); p.executableURL = URL(fileURLWithPath: tool); p.arguments = args
            p.currentDirectoryURL = URL(fileURLWithPath: cwd); try p.run(); p.waitUntilExit()
            XCTAssertEqual(p.terminationStatus, 0, tool)
        }
        try run("/usr/bin/ditto", ["-c", "-k", "--keepParent", "enc.mlmodelc", root + "/enc.zip"], cwd: src)
        try run("/usr/bin/tar", ["-cjf", root + "/qwen.tar.bz2", "qwen"], cwd: src)
        func asset(_ id: String, _ file: String, _ unpack: String, _ check: String, sha: String? = nil) throws -> String {
            let path = file.hasPrefix("/") ? file : root + "/" + file
            let size = (try fm.attributesOfItem(atPath: path)[.size] as! NSNumber).int64Value
            return #"{"id":"\#(id)","title":"\#(id)","url":"\#(URL(fileURLWithPath: path).absoluteString)","size":\#(size),"sha256":"\#(try sha ?? DictationDownloader.sha256(of: path))","unpack":"\#(unpack)","file":"\#((path as NSString).lastPathComponent)","check":"\#(check)"}"#
        }
        let models = [try asset("w", src + "/model.bin", "none", "model.bin"), try asset("c", "enc.zip", "zip", "enc.mlmodelc/coremldata.bin"),
                      try asset("q", "qwen.tar.bz2", "tar.bz2", "qwen/sub/decoder.int8.onnx"),
                      try asset("v", src + "/qwen/sub/decoder.int8.onnx", "none", "qwen2/tokenizer/vocab.json")]
        let l = try layout(manifest: #"{"models":[\#(models.joined(separator: ","))]}"#)
        let manifest = try XCTUnwrap(DictationManifest.load(l.manifestPath))
        var reports: [(Int64, Int64)] = []
        var stages = [DictationDownloader.Stage]()
        let order = [manifest.models[1], manifest.models[0]] + Array(manifest.models.dropFirst(2))
        try DictationDownloader(layout: l).run(order, stage: { stage in
            if stages.count == 1 {
                XCTAssertEqual(stage, .installing, "the first archive is verified before downloading the second")
                XCTAssertFalse(l.installed(order[0]), "staging announced before extracting")
            }
            if stages.count == 2 { XCTAssertTrue(l.installed(order[0])) }
            stages.append(stage)
        }) { reports.append(($0, $1)) }
        XCTAssertEqual(stages, order.flatMap { _ in [DictationDownloader.Stage.downloading, .installing] })
        XCTAssertTrue(manifest.models.allSatisfy(l.installed))
        XCTAssertEqual(try String(contentsOfFile: l.models + "/qwen/sub/decoder.int8.onnx", encoding: .utf8), "onnx")
        XCTAssertEqual(try String(contentsOfFile: l.models + "/qwen2/tokenizer/vocab.json", encoding: .utf8), "onnx", "into its folder")
        XCTAssertFalse(fm.fileExists(atPath: l.downloads), "archives removed")
        XCTAssertEqual(reports.last?.0, manifest.totalSize)
        XCTAssertEqual(DictationStatus(layout: l, agents: FakeAgents(), probe: FakeProbe(), appleSilicon: true).phase(), .off(modelsReady: true))
        // A file that does not match its SHA-256 is not kept, and nothing is unpacked from it.
        try DictationSwitch(status: DictationStatus(layout: l, agents: FakeAgents(), probe: FakeProbe(), appleSilicon: true), endpoint: FakeEndpoint()).removeModels()
        let bad = try layout(manifest: #"{"models":[\#(try asset("q", "qwen.tar.bz2", "tar.bz2", "qwen/sub/decoder.int8.onnx", sha: String(repeating: "0", count: 64)))]}"#)
        XCTAssertThrowsError(try DictationDownloader(layout: bad).run(DictationManifest.load(bad.manifestPath)!.models) { _, _ in }) {
            XCTAssertEqual($0 as? DictationError, .checksum("q"))
        }
        XCTAssertFalse(fm.fileExists(atPath: bad.downloads + "/qwen.tar.bz2"))
        XCTAssertFalse(fm.fileExists(atPath: bad.models + "/qwen"))
    }

    /// Build 109 (M3): turned on while the service already answers (models there, a restart):
    /// the phone is pointed at once; a state file of an earlier version reads as nothing pending.
    func testEnableWhenAlreadyAnsweringAndOldState() throws {
        let l = try layout(version: "r1")
        try placeModel(l)
        let agents = FakeAgents(), endpoint = FakeEndpoint()
        for role in DictationRole.allCases { agents.statuses[role] = .enabled }
        let probe = FakeProbe(answer: (true, .claude), ports: [3005, 3008, 3010], ready: [.whisper, .asr2, .service])
        let s = DictationSwitch(status: DictationStatus(layout: l, agents: agents, probe: probe, appleSilicon: true), endpoint: endpoint)
        try s.enable()
        XCTAssertEqual(endpoint.current, "local")
        XCTAssertEqual(l.readState(), .init(enabled: true, runtime: "r1"))
        try #"{"enabled":true,"runtime":"r0"}"#.write(toFile: l.statePath, atomically: true, encoding: .utf8)
        XCTAssertEqual(l.readState(), .init(enabled: true, runtime: "r0"))
        endpoint.current = nil
        XCTAssertFalse(s.pointPhoneIfReady(.on(polish: nil)), "nothing pending in an old state file")
        XCTAssertNil(endpoint.current)
    }

    /// Build 109 (M1): bytecode an earlier run wrote into the App goes; what the seal lists stays.
    func testBytecodeCleanupKeepsTheSeal() throws {
        let fm = FileManager.default
        let app = root + "/Seal.app", contents = app + "/Contents"
        let lib = contents + "/Resources/Dictation/python/lib/python3.11"
        for dir in [lib + "/__pycache__", lib + "/encodings/__pycache__", lib + "/http/__pycache__", contents + "/_CodeSignature", contents + "/Resources/Other/__pycache__"] {
            try fm.createDirectory(atPath: dir, withIntermediateDirectories: true)
        }
        func touch(_ path: String) { fm.createFile(atPath: path, contents: Data("x".utf8)) }
        touch(lib + "/__pycache__/sealed.cpython-311.pyc")
        touch(lib + "/__pycache__/stray.cpython-311.pyc")
        touch(lib + "/encodings/__pycache__/aliases.cpython-311.pyc")
        touch(lib + "/http/__pycache__/server.cpython-311.pyc")
        touch(lib + "/http/__pycache__/notes.txt")
        touch(lib + "/os.py")
        touch(contents + "/Resources/Other/__pycache__/x.pyc")
        // No seal (a development build): nothing is touched.
        XCTAssertEqual(DictationBytecodeCleanup.run(bundlePath: app), .init())
        let seal: [String: Any] = ["files2": ["Resources/Dictation/python/lib/python3.11/__pycache__/sealed.cpython-311.pyc": ["hash2": Data()],
                                              "Resources/Dictation/python/lib/python3.11/os.py": ["hash2": Data()]]]
        try PropertyListSerialization.data(fromPropertyList: seal, format: .xml, options: 0).write(to: URL(fileURLWithPath: contents + "/_CodeSignature/CodeResources"))
        let result = DictationBytecodeCleanup.run(bundlePath: app)
        XCTAssertEqual(Set(result.removed), ["Resources/Dictation/python/lib/python3.11/__pycache__/stray.cpython-311.pyc",
                                             "Resources/Dictation/python/lib/python3.11/encodings/__pycache__/aliases.cpython-311.pyc",
                                             "Resources/Dictation/python/lib/python3.11/encodings/__pycache__/",
                                             "Resources/Dictation/python/lib/python3.11/http/__pycache__/server.cpython-311.pyc"])
        XCTAssertTrue(result.failed.isEmpty)
        XCTAssertTrue(fm.fileExists(atPath: lib + "/__pycache__/sealed.cpython-311.pyc"), "in the seal")
        XCTAssertTrue(fm.fileExists(atPath: lib + "/http/__pycache__/notes.txt"), "only bytecode goes")
        XCTAssertTrue(fm.fileExists(atPath: lib + "/os.py"))
        XCTAssertTrue(fm.fileExists(atPath: contents + "/Resources/Other/__pycache__/x.pyc"), "only inside the Dictation runtime")
        XCTAssertEqual(DictationBytecodeCleanup.run(bundlePath: app), .init(), "nothing left the second time")
        // Astra r1: Contents/Resources is a link to somewhere else: nothing there is touched.
        let outside = root + "/outside", linked = root + "/Linked.app/Contents"
        try fm.createDirectory(atPath: outside + "/Dictation/lib/__pycache__", withIntermediateDirectories: true)
        touch(outside + "/Dictation/lib/__pycache__/victim.cpython-311.pyc")
        try fm.createDirectory(atPath: linked + "/_CodeSignature", withIntermediateDirectories: true)
        try fm.copyItem(atPath: contents + "/_CodeSignature/CodeResources", toPath: linked + "/_CodeSignature/CodeResources")
        try fm.createSymbolicLink(atPath: linked + "/Resources", withDestinationPath: outside)
        XCTAssertEqual(DictationBytecodeCleanup.run(bundlePath: root + "/Linked.app"), .init())
        XCTAssertTrue(fm.fileExists(atPath: outside + "/Dictation/lib/__pycache__/victim.cpython-311.pyc"), "nothing outside the bundle removed")
        // A link deeper down (a __pycache__ that is a link) is not followed either.
        try fm.createDirectory(atPath: lib + "/deep", withIntermediateDirectories: true)
        try fm.createSymbolicLink(atPath: lib + "/deep/__pycache__", withDestinationPath: outside + "/Dictation/lib/__pycache__")
        _ = DictationBytecodeCleanup.run(bundlePath: app)
        XCTAssertTrue(fm.fileExists(atPath: outside + "/Dictation/lib/__pycache__/victim.cpython-311.pyc"), "a linked cache folder is not followed")
    }

    /// The polish engine from the service's health answer (2026-11-16).
    func testPolishEngineFromHealth() {
        func of(_ json: String) -> PolishEngine? {
            PolishEngine.of(health: try! JSONSerialization.jsonObject(with: Data(json.utf8)) as! [String: Any])
        }
        XCTAssertEqual(of(#"{"ok":true,"dependencies":{"claude":{"status":"ready"}}}"#), .claude, "a service before Codex")
        XCTAssertNil(of(#"{"ok":true,"dependencies":{"claude":{"status":"missing"}}}"#))
        XCTAssertEqual(of(#"{"ok":true,"polishEngine":"codex","dependencies":{"claude":{"status":"unknown"}}}"#), .codex)
        XCTAssertEqual(of(#"{"ok":true,"polishEngine":"claude","dependencies":{"claude":{"status":"failed"}}}"#), .claude)
        XCTAssertNil(of(#"{"ok":true,"polishEngine":null,"dependencies":{"claude":{"status":"missing"}}}"#))
    }

}
