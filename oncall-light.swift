// oncall-light — turns a Philips Hue light red while an app is using the microphone,
// then puts the light back the way it was when the call ends.
//
// Build:  swiftc -O oncall-light.swift -o oncall-light     (macOS 14+, Xcode Command Line Tools)
// Test:   ./oncall-light --mic     # prints which apps are using the mic; no Hue settings needed
// Run:    HUE_BRIDGE=192.168.1.20 HUE_KEY=<key> HUE_LIGHT=<light-uuid> ./oncall-light
//
// Optional environment variables:
//   MIC_APPS        comma-separated bundle-ID prefixes that count as "on a call",
//                   e.g. "com.microsoft.teams". Empty (default) = any app using the mic.
//   RED_BRIGHTNESS  0-100, default 100
//   POLL_SECONDS    how often to check, default 2
//   ON_AFTER        seconds of mic use before going red, default 4
//   OFF_AFTER       seconds without mic use before restoring, default 10
//
// Detection uses CoreAudio's per-process "is capturing input" flag (macOS 14+), so audio
// *playing* through a headset doesn't count, and the mic itself is never opened —
// no microphone permission is needed.

import CoreAudio
import Foundation
import ServiceManagement

// MARK: - Core models & pure helpers

struct Config {
    let bridge: String
    let appKey: String
    let lightID: String
    let micApps: [String]
    let redBrightness: Double
    let pollSeconds: Double
    let onAfter: Double
    let offAfter: Double
    let micOnly: Bool

    static func fromProcess(
        environment env: [String: String] = ProcessInfo.processInfo.environment,
        arguments: [String] = CommandLine.arguments
    ) -> Config {
        Config(
            bridge: env["HUE_BRIDGE"] ?? "",
            appKey: env["HUE_KEY"] ?? "",
            lightID: env["HUE_LIGHT"] ?? "",
            micApps: parseMicApps(env["MIC_APPS"] ?? ""),
            redBrightness: Double(env["RED_BRIGHTNESS"] ?? "") ?? 100,
            pollSeconds: Double(env["POLL_SECONDS"] ?? "") ?? 2,
            onAfter: Double(env["ON_AFTER"] ?? "") ?? 4,
            offAfter: Double(env["OFF_AFTER"] ?? "") ?? 10,
            micOnly: arguments.contains("--mic")
        )
    }

    var redPayload: [String: Any] {
        [
            "on": ["on": true],
            "dimming": ["brightness": redBrightness],
            // Bridge clamps this to the bulb's gamut.
            "color": ["xy": ["x": 0.675, "y": 0.322]],
        ]
    }
}

func parseMicApps(_ raw: String) -> [String] {
    raw
        .split(separator: ",")
        .map { $0.trimmingCharacters(in: .whitespaces) }
        .filter { !$0.isEmpty }
}

struct MicUser: Equatable {
    let pid: pid_t
    let bundleID: String
    var label: String { bundleID.isEmpty ? "pid \(pid)" : bundleID }
}

func matchesCallApps(_ user: MicUser, filters: [String]) -> Bool {
    filters.isEmpty || filters.contains { user.bundleID.hasPrefix($0) }
}

struct Snapshot {
    let wasOn: Bool
    /// Brightness + color or color temperature to restore after a call.
    let look: [String: Any]
}

func parseSnapshot(_ light: [String: Any]) -> Snapshot {
    var look: [String: Any] = [:]
    if let brightness = (light["dimming"] as? [String: Any])?["brightness"] as? Double {
        look["dimming"] = ["brightness": brightness]
    }
    let ct = light["color_temperature"] as? [String: Any]
    if let mirek = ct?["mirek"] as? Int, (ct?["mirek_valid"] as? Bool) ?? true {
        // Light was in white/temperature mode.
        look["color_temperature"] = ["mirek": mirek]
    } else if let xy = (light["color"] as? [String: Any])?["xy"] {
        // Light was in color mode.
        look["color"] = ["xy": xy]
    }
    let wasOn = ((light["on"] as? [String: Any])?["on"] as? Bool) ?? false
    return Snapshot(wasOn: wasOn, look: look)
}

/// Returns PUT payloads to restore a light. If it was off, the previous color is restored first
/// and then the light is switched off (so it doesn't come back red next time).
func restorePayloads(_ snap: Snapshot) -> [[String: Any]] {
    var body = snap.look
    body["on"] = ["on": true]
    if snap.wasOn {
        return [body]
    }
    return [body, ["on": ["on": false]]]
}

enum CallAction: Equatable {
    case none
    case turnRed
    case restore
}

struct CallDebouncer {
    let onAfter: TimeInterval
    let offAfter: TimeInterval
    private(set) var busySince: Date?
    private(set) var idleSince: Date?

    init(onAfter: TimeInterval, offAfter: TimeInterval) {
        self.onAfter = onAfter
        self.offAfter = offAfter
    }

    mutating func update(isBusy: Bool, isRed: Bool, at now: Date) -> CallAction {
        if isBusy {
            idleSince = nil
            if busySince == nil { busySince = now }
        } else {
            busySince = nil
            if idleSince == nil { idleSince = now }
        }

        if !isRed, let since = busySince, now.timeIntervalSince(since) >= onAfter {
            return .turnRed
        }
        if isRed, let since = idleSince, now.timeIntervalSince(since) >= offAfter {
            return .restore
        }
        return .none
    }
}

// MARK: - Microphone detection (CoreAudio process objects)

func audioAddress(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
    AudioObjectPropertyAddress(
        mSelector: selector,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )
}

func readProperty<T>(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector, initial: T) -> T? {
    var addr = audioAddress(selector)
    var value = initial
    var size = UInt32(MemoryLayout<T>.size)
    let status = withUnsafeMutablePointer(to: &value) { pointer in
        AudioObjectGetPropertyData(object, &addr, 0, nil, &size, pointer)
    }
    return status == noErr ? value : nil
}

func audioProcesses() -> [AudioObjectID] {
    let system = AudioObjectID(kAudioObjectSystemObject)
    var addr = audioAddress(kAudioHardwarePropertyProcessObjectList)
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(system, &addr, 0, nil, &size) == noErr, size > 0 else {
        return []
    }
    var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
    guard AudioObjectGetPropertyData(system, &addr, 0, nil, &size, &ids) == noErr else { return [] }
    return ids
}

func micUsers() -> [MicUser] {
    audioProcesses().compactMap { object -> MicUser? in
        guard
            let capturing = readProperty(object, kAudioProcessPropertyIsRunningInput, initial: UInt32(0)),
            capturing != 0
        else { return nil }
        let pid = readProperty(object, kAudioProcessPropertyPID, initial: pid_t(0)) ?? -1
        var bundleID = ""
        if let maybeRef = readProperty(
            object,
            kAudioProcessPropertyBundleID,
            initial: Optional<Unmanaged<CFString>>.none
        ),
            let ref = maybeRef
        {
            bundleID = ref.takeRetainedValue() as String
        }
        return MicUser(pid: pid, bundleID: bundleID)
    }
}

// MARK: - Hue bridge (CLIP v2 API)

/// The bridge serves a self-signed certificate; trust it for the bridge host only.
final class BridgeTrust: NSObject, URLSessionDelegate, Sendable {
    let host: String

    init(host: String) {
        self.host = host
    }

    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        let space = challenge.protectionSpace
        if space.authenticationMethod == NSURLAuthenticationMethodServerTrust,
            space.host == host,
            let trust = space.serverTrust
        {
            completionHandler(.useCredential, URLCredential(trust: trust))
        } else {
            completionHandler(.performDefaultHandling, nil)
        }
    }
}

final class Reply: @unchecked Sendable {
    var json: [String: Any]?
    var problem: String?
}

final class HueClient {
    let bridge: String
    let appKey: String
    let lightID: String
    let session: URLSession
    let log: (String) -> Void
    var lastProblem: String?

    init(bridge: String, appKey: String, lightID: String, log: @escaping (String) -> Void) {
        self.bridge = bridge
        self.appKey = appKey
        self.lightID = lightID
        self.session = URLSession(configuration: .ephemeral, delegate: BridgeTrust(host: bridge), delegateQueue: nil)
        self.log = log
    }

    @discardableResult
    func request(_ method: String, _ body: [String: Any]? = nil) -> [String: Any]? {
        guard let url = URL(string: "https://\(bridge)/clip/v2/resource/light/\(lightID)") else {
            return nil
        }
        var request = URLRequest(url: url, timeoutInterval: 5)
        request.httpMethod = method
        request.setValue(appKey, forHTTPHeaderField: "hue-application-key")
        if let body = body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try? JSONSerialization.data(withJSONObject: body)
        }

        let reply = Reply()
        let done = DispatchSemaphore(value: 0)
        session.dataTask(with: request) { data, response, error in
            defer { done.signal() }
            if let error = error {
                reply.problem = error.localizedDescription
                return
            }
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            let json = data.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]
            if status == 200, let json = json {
                reply.json = json
            } else {
                let errors =
                    (json?["errors"] as? [[String: Any]])?
                    .compactMap { $0["description"] as? String }
                    .joined(separator: "; ") ?? ""
                reply.problem = "HTTP \(status) \(errors)"
            }
        }.resume()
        done.wait()

        // Log each distinct problem once, so being away from home doesn't flood the log.
        if let problem = reply.problem {
            if problem != lastProblem { log("Hue \(method) failed: \(problem)") }
            lastProblem = problem
        } else {
            lastProblem = nil
        }
        return reply.json
    }

    func snapshot() -> Snapshot? {
        guard let light = (request("GET")?["data"] as? [[String: Any]])?.first else { return nil }
        return parseSnapshot(light)
    }

    func restore(_ snap: Snapshot) -> Bool {
        for body in restorePayloads(snap) where request("PUT", body) == nil {
            return false
        }
        return true
    }
}

// MARK: - Background agent registration & main loop

func handleServiceManagementFlags(arguments: [String] = CommandLine.arguments) {
    guard arguments.contains("--register") || arguments.contains("--unregister") else { return }
    let service = SMAppService.agent(plistName: "local.oncall-light.plist")
    do {
        if arguments.contains("--unregister") {
            if service.status != .notRegistered && service.status != .notFound {
                try service.unregister()
            }
            exit(0)
        }
        if service.status == .enabled || service.status == .requiresApproval {
            try? service.unregister()
            Thread.sleep(forTimeInterval: 0.5)
        }
        try service.register()
        let statusName: String
        switch service.status {
        case .enabled: statusName = "enabled"
        case .requiresApproval: statusName = "requires approval in System Settings"
        case .notFound: statusName = "not found"
        case .notRegistered: statusName = "not registered"
        @unknown default: statusName = "unknown"
        }
        print("Background agent registered (\(statusName)).")
        exit(0)
    } catch {
        fputs("SMAppService error: \(error.localizedDescription)\n", stderr)
        exit(1)
    }
}

@MainActor
final class Monitor {
    let config: Config
    let hue: HueClient
    let stamp: DateFormatter
    var debouncer: CallDebouncer
    var saved: Snapshot?
    var lastReport = ""
    var signalSources: [DispatchSourceSignal] = []
    var timer: DispatchSourceTimer?

    init(config: Config) {
        self.config = config
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        self.stamp = formatter
        self.debouncer = CallDebouncer(onAfter: config.onAfter, offAfter: config.offAfter)
        self.hue = HueClient(
            bridge: config.bridge,
            appKey: config.appKey,
            lightID: config.lightID,
            log: { message in
                print("\(formatter.string(from: Date()))  \(message)")
            }
        )
    }

    func log(_ message: String) {
        print("\(stamp.string(from: Date()))  \(message)")
    }

    func tick() {
        let all = micUsers()

        if config.micOnly {
            let report = all.isEmpty ? "(nothing)" : all.map { $0.label }.joined(separator: ", ")
            if report != lastReport { log("Mic in use by: \(report)") }
            lastReport = report
            return
        }

        let users = all.filter { matchesCallApps($0, filters: config.micApps) }
        let action = debouncer.update(isBusy: !users.isEmpty, isRed: saved != nil, at: Date())
        switch action {
        case .none:
            break
        case .turnRed:
            // Bridge unreachable — retry next poll.
            guard let snap = hue.snapshot() else { return }
            if hue.request("PUT", config.redPayload) != nil {
                saved = snap
                log("On a call (\(users.map { $0.label }.joined(separator: ", "))) → red")
            }
        case .restore:
            if let snap = saved, hue.restore(snap) {
                saved = nil
                log("Call ended → light restored")
            }
        }
    }

    func shutdown() {
        if let snap = saved, hue.restore(snap) { log("Stopping → light restored") }
        exit(0)
    }

    func start() -> Never {
        if config.micOnly {
            log("Watching microphone use — start a call to see which app shows up. Ctrl-C to stop.")
        } else if config.bridge.isEmpty || config.appKey.isEmpty || config.lightID.isEmpty {
            fputs("Set HUE_BRIDGE, HUE_KEY and HUE_LIGHT (or run with --mic to test detection).\n", stderr)
            exit(1)
        } else {
            let apps = config.micApps.isEmpty ? "any" : config.micApps.joined(separator: ", ")
            log("Started — light \(config.lightID) on \(config.bridge); call apps: \(apps)")
        }

        signal(SIGTERM, SIG_IGN)
        signal(SIGINT, SIG_IGN)
        signalSources = [SIGTERM, SIGINT].map { sig in
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            source.setEventHandler { [weak self] in
                MainActor.assumeIsolated { self?.shutdown() }
            }
            source.resume()
            return source
        }

        let timerSource = DispatchSource.makeTimerSource(queue: .main)
        timerSource.schedule(deadline: .now(), repeating: config.pollSeconds)
        timerSource.setEventHandler { [weak self] in
            MainActor.assumeIsolated { self?.tick() }
        }
        timerSource.resume()
        self.timer = timerSource
        dispatchMain()
    }
}

func runMain() {
    // Line-buffer stdout so the launchd log updates live.
    setvbuf(stdout, nil, _IOLBF, 0)
    handleServiceManagementFlags()
    let config = Config.fromProcess()
    MainActor.assumeIsolated {
        let monitor = Monitor(config: config)
        monitor.start()
    }
}

#if !TESTING
    private let entryPoint: Void = runMain()
#endif
