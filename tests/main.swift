import Foundation

// MARK: - Minimal zero-dependency test harness

var passed = 0
var failed = 0

@MainActor
func expect(_ condition: @autoclosure () -> Bool, _ message: String, file: String = #file, line: Int = #line) {
    if condition() {
        passed += 1
    } else {
        failed += 1
        fputs("FAIL [\(file):\(line)]: \(message)\n", stderr)
    }
}

@MainActor
func test(_ name: String, _ body: () -> Void) {
    let beforeFail = failed
    body()
    let status = failed == beforeFail ? "PASS" : "FAIL"
    print("  [\(status)] \(name)")
}

// MARK: - Unit tests

test("parseMicApps trims whitespace and ignores empty entries") {
    expect(parseMicApps("") == [], "empty string returns empty list")
    expect(parseMicApps("   , ,  ") == [], "whitespace/commas return empty list")
    expect(
        parseMicApps("com.microsoft.teams, us.zoom.xos ,com.hnc.Discord,")
            == ["com.microsoft.teams", "us.zoom.xos", "com.hnc.Discord"],
        "splits and trims comma-separated prefixes"
    )
}

test("MicUser.label falls back to pid when bundleID is empty") {
    expect(MicUser(pid: 42, bundleID: "us.zoom.xos").label == "us.zoom.xos", "uses bundleID when set")
    expect(MicUser(pid: 42, bundleID: "").label == "pid 42", "falls back to pid label")
}

test("matchesCallApps matches any app when filter is empty and prefixes otherwise") {
    let discord = MicUser(pid: 100, bundleID: "com.hnc.Discord.helper.Renderer")
    let zoom = MicUser(pid: 101, bundleID: "us.zoom.xos")
    let unknown = MicUser(pid: 102, bundleID: "")

    expect(matchesCallApps(discord, filters: []), "empty filter matches Discord")
    expect(matchesCallApps(unknown, filters: []), "empty filter matches empty bundleID")
    expect(matchesCallApps(discord, filters: ["com.hnc.Discord"]), "prefix matches helper bundle")
    expect(!matchesCallApps(zoom, filters: ["com.hnc.Discord"]), "non-matching app rejected")
    expect(!matchesCallApps(unknown, filters: ["com.hnc.Discord"]), "empty bundleID rejected when filtered")
    expect(matchesCallApps(zoom, filters: ["com.hnc.Discord", "us.zoom"]), "matches second prefix")
}

test("Config.fromProcess reads defaults and custom env overrides") {
    let defaults = Config.fromProcess(environment: [:], arguments: ["oncall-light"])
    expect(defaults.bridge.isEmpty, "default bridge empty")
    expect(defaults.redBrightness == 100, "default brightness is 100")
    expect(defaults.pollSeconds == 2, "default poll is 2s")
    expect(defaults.onAfter == 4, "default onAfter is 4s")
    expect(defaults.offAfter == 10, "default offAfter is 10s")
    expect(!defaults.micOnly, "default micOnly is false")

    let custom = Config.fromProcess(
        environment: [
            "HUE_BRIDGE": "192.168.1.20",
            "HUE_KEY": "test-key",
            "HUE_LIGHT": "light-1",
            "MIC_APPS": "com.microsoft.teams, us.zoom.xos",
            "RED_BRIGHTNESS": "80",
            "POLL_SECONDS": "1.5",
            "ON_AFTER": "3",
            "OFF_AFTER": "6",
        ],
        arguments: ["oncall-light", "--mic"]
    )
    expect(custom.bridge == "192.168.1.20", "custom bridge")
    expect(custom.appKey == "test-key", "custom appKey")
    expect(custom.lightID == "light-1", "custom lightID")
    expect(custom.micApps == ["com.microsoft.teams", "us.zoom.xos"], "custom micApps")
    expect(custom.redBrightness == 80, "custom brightness")
    expect(custom.pollSeconds == 1.5, "custom pollSeconds")
    expect(custom.onAfter == 3, "custom onAfter")
    expect(custom.offAfter == 6, "custom offAfter")
    expect(custom.micOnly, "micOnly enabled by --mic flag")

    let dimming = custom.redPayload["dimming"] as? [String: Any]
    expect((dimming?["brightness"] as? Double) == 80, "redPayload uses configured brightness")
}

test("parseSnapshot preserves color temperature when mirek_valid is true") {
    let light: [String: Any] = [
        "on": ["on": true],
        "dimming": ["brightness": 79.84],
        "color_temperature": ["mirek": 446, "mirek_valid": true],
        "color": ["xy": ["x": 0.50, "y": 0.41]],
    ]
    let snap = parseSnapshot(light)
    expect(snap.wasOn, "wasOn is true")
    expect(((snap.look["dimming"] as? [String: Any])?["brightness"] as? Double) == 79.84, "brightness captured")
    expect(
        ((snap.look["color_temperature"] as? [String: Any])?["mirek"] as? Int) == 446,
        "mirek captured when valid"
    )
    expect(snap.look["color"] == nil, "xy omitted when mirek is valid")
}

test("parseSnapshot falls back to xy color when mirek_valid is false") {
    let light: [String: Any] = [
        "on": ["on": false],
        "dimming": ["brightness": 50.0],
        "color_temperature": ["mirek": 300, "mirek_valid": false],
        "color": ["xy": ["x": 0.2, "y": 0.6]],
    ]
    let snap = parseSnapshot(light)
    expect(!snap.wasOn, "wasOn is false")
    expect(snap.look["color_temperature"] == nil, "invalid mirek ignored")
    let xy = (snap.look["color"] as? [String: Any])?["xy"] as? [String: Any]
    expect((xy?["x"] as? Double) == 0.2 && (xy?["y"] as? Double) == 0.6, "xy color preserved")
}

test("restorePayloads sends one PUT if light was on and two PUTs if it was off") {
    let onSnap = Snapshot(wasOn: true, look: ["dimming": ["brightness": 80.0], "color_temperature": ["mirek": 400]])
    let onBodies = restorePayloads(onSnap)
    expect(onBodies.count == 1, "single PUT when light was on")
    expect(((onBodies[0]["on"] as? [String: Any])?["on"] as? Bool) == true, "turns on with previous look")
    expect(
        ((onBodies[0]["color_temperature"] as? [String: Any])?["mirek"] as? Int) == 400,
        "preserves color temperature"
    )

    let offSnap = Snapshot(wasOn: false, look: ["color": ["xy": ["x": 0.3, "y": 0.3]]])
    let offBodies = restorePayloads(offSnap)
    expect(offBodies.count == 2, "two PUTs when light was off")
    expect(((offBodies[0]["on"] as? [String: Any])?["on"] as? Bool) == true, "first PUT restores color while on")
    expect(offBodies[0]["color"] != nil, "first PUT includes color")
    expect(((offBodies[1]["on"] as? [String: Any])?["on"] as? Bool) == false, "second PUT switches light off")
}

test("CallDebouncer enforces onAfter, offAfter, cancellation, and retries") {
    var debouncer = CallDebouncer(onAfter: 4, offAfter: 10)
    let t0 = Date(timeIntervalSince1970: 1_000)

    // Brief mic blip (< 4s) must not trigger red.
    expect(debouncer.update(isBusy: true, isRed: false, at: t0) == .none, "t=0 busy starts timer")
    expect(debouncer.update(isBusy: true, isRed: false, at: t0.addingTimeInterval(2)) == .none, "t=2 still < onAfter")
    expect(debouncer.update(isBusy: false, isRed: false, at: t0.addingTimeInterval(3)) == .none, "t=3 idle resets busy")
    expect(debouncer.busySince == nil, "busySince cleared on idle")

    // Sustained call (>= 4s) triggers turnRed and keeps retrying until caller marks isRed = true.
    let t10 = t0.addingTimeInterval(10)
    expect(debouncer.update(isBusy: true, isRed: false, at: t10) == .none, "t=10 busy starts")
    expect(debouncer.update(isBusy: true, isRed: false, at: t10.addingTimeInterval(4)) == .turnRed, "t=14 turns red")
    expect(
        debouncer.update(isBusy: true, isRed: false, at: t10.addingTimeInterval(6)) == .turnRed,
        "retries turnRed while bridge failed (isRed still false)"
    )
    expect(debouncer.update(isBusy: true, isRed: true, at: t10.addingTimeInterval(8)) == .none, "stays red while busy")

    // Brief mute (< 10s) followed by mic resuming must cancel restore countdown.
    let t20 = t0.addingTimeInterval(20)
    expect(debouncer.update(isBusy: false, isRed: true, at: t20) == .none, "t=20 idle starts countdown")
    expect(
        debouncer.update(isBusy: false, isRed: true, at: t20.addingTimeInterval(8)) == .none, "t=28 still < offAfter")
    expect(debouncer.update(isBusy: true, isRed: true, at: t20.addingTimeInterval(9)) == .none, "t=29 mic resumes")
    expect(debouncer.idleSince == nil, "idleSince cleared when mic resumes")

    // Sustained silence (>= 10s) triggers restore.
    let t30 = t0.addingTimeInterval(30)
    expect(debouncer.update(isBusy: false, isRed: true, at: t30) == .none, "t=30 call ends")
    expect(debouncer.update(isBusy: false, isRed: true, at: t30.addingTimeInterval(10)) == .restore, "t=40 restores")
    expect(
        debouncer.update(isBusy: false, isRed: false, at: t30.addingTimeInterval(12)) == .none,
        "stays idle after restore"
    )
}

print("Unit tests: \(passed) assertions passed, \(failed) failed.")
exit(failed == 0 ? 0 : 1)
