// wifi-guardian — rejoins a known Wi-Fi network when this Mac drops off,
// including with the lid closed.
//
// How it sees networks: on macOS 27 a process without Location Services
// permission gets every SSID redacted — from CoreWLAN, from `system_profiler`,
// and from `ipconfig`. A LaunchAgent cannot obtain that permission. What still
// works is asking CoreWLAN to scan *for a specific name*: that runs a real,
// directed scan and returns a result only when the network is on the air.
// So we probe each saved network by name. The scan is active (it does not
// rely on macOS's own background scanning, which stops with the lid closed).
//
// How it joins: `networksetup -setairportnetwork`, which reuses the password
// macOS already stores for saved networks. It is run under a timeout because
// it has been observed hanging for 17 minutes, and the join is only trusted
// once the link actually comes up.

import CoreWLAN
import Foundation

// MARK: - Configuration (environment, set by the nix-darwin module)

let env = ProcessInfo.processInfo.environment

func envInt(_ key: String, _ fallback: Int) -> Int {
    env["WIFI_GUARDIAN_" + key].flatMap { Int($0) } ?? fallback
}

func envString(_ key: String, _ fallback: String) -> String {
    guard let v = env["WIFI_GUARDIAN_" + key], !v.isEmpty else { return fallback }
    return v
}

let home = NSHomeDirectory()
let ifaceName = envString("IFACE", "en0")
let fastInterval = envInt("FAST_INTERVAL", 15)        // poll cadence while disconnected
let slowInterval = envInt("SLOW_INTERVAL", 60)        // poll cadence while connected
let weakDbm = envInt("WEAK_DBM", -75)                 // at/below this = weak
let minJoinDbm = envInt("MIN_JOIN_DBM", -78)          // live hops never target weaker than this
let hopMarginDbm = 10                                 // a hop must beat the current signal by this much
let cooldownSecs = envInt("COOLDOWN_SECS", 120)       // after a real join failure
let notFoundCooldownSecs = envInt("NOTFOUND_COOLDOWN_SECS", 300)
let hotspotNotFoundCooldownSecs = envInt("HOTSPOT_NOTFOUND_COOLDOWN_SECS", 60)
let joinTimeoutSecs = envInt("JOIN_TIMEOUT_SECS", 45)
let verifyTimeoutSecs = envInt("VERIFY_TIMEOUT_SECS", 30)
let cooldownResetCycles = envInt("COOLDOWN_RESET_CYCLES", 3)
let allowLiveHop = envString("ALLOW_LIVE_HOP", "0") == "1"
let hotspotPattern = envString("HOTSPOT_PATTERN", "iPhone|Hotspot")
let logPath = envString("LOG", "\(home)/.local/var/log/wifi-guardian.log")
let cooldownPath = envString("COOLDOWN_FILE", "\(home)/.local/var/log/wifi-guardian-cooldown.tsv")
let lastSuccessPath = envString("LAST_SUCCESS_FILE", "\(home)/.local/var/log/wifi-guardian-last-success")
let maxLogBytes = 5_000_000

let networksetup = "/usr/sbin/networksetup"
let ipconfig = "/usr/sbin/ipconfig"

let hotspotRegex: NSRegularExpression = {
    if let r = try? NSRegularExpression(pattern: hotspotPattern, options: .caseInsensitive) { return r }
    return try! NSRegularExpression(pattern: "iPhone|Hotspot", options: .caseInsensitive)
}()

func isHotspot(_ ssid: String?) -> Bool {
    guard let ssid else { return false }
    return hotspotRegex.firstMatch(in: ssid, range: NSRange(ssid.startIndex..., in: ssid)) != nil
}

func now() -> Int { Int(Date().timeIntervalSince1970) }

// MARK: - Logging

let stampFormatter: DateFormatter = {
    let f = DateFormatter()
    f.dateFormat = "yyyy-MM-dd HH:mm:ss"
    return f
}()

func rotateLogIfNeeded() {
    let fm = FileManager.default
    guard let size = (try? fm.attributesOfItem(atPath: logPath))?[.size] as? Int,
          size > maxLogBytes else { return }
    let old = logPath + ".1"
    try? fm.removeItem(atPath: old)
    try? fm.moveItem(atPath: logPath, toPath: old)
}

func log(_ message: String) {
    let line = "\(stampFormatter.string(from: Date())) \(message)\n"
    FileHandle.standardOutput.write(line.data(using: .utf8)!)
    let data = line.data(using: .utf8)!
    if let h = FileHandle(forWritingAtPath: logPath) {
        h.seekToEndOfFile()
        h.write(data)
        try? h.close()
    } else {
        FileManager.default.createFile(atPath: logPath, contents: data)
    }
}

/// Logs a message only when it differs from the last one logged under `key`.
/// Long outages used to write the same lines every 15s (a 21 MB log).
var lastLogged: [String: String] = [:]
func logOnChange(_ key: String, _ message: String) {
    guard lastLogged[key] != message else { return }
    lastLogged[key] = message
    if !message.isEmpty { log(message) }   // "" just resets the key
}

// MARK: - Running tools under a timeout

final class OutputBox: @unchecked Sendable { var data = Data() }

struct RunResult {
    let status: Int32
    let output: String
    let timedOut: Bool
}

/// Runs a tool, killing it if it exceeds `timeout` seconds (TERM, then KILL
/// three seconds later).
///
/// Both pipe ends are closed explicitly before returning. Leaving that to
/// Foundation leaked one descriptor per call (measured: 100 calls, 100 open
/// files left); after ~1.5 days the daemon hit its 2560-file limit, no new
/// pipe could be made, every command's output came back empty, and
/// linkIsUp() reported "offline" forever.
func run(_ path: String, _ args: [String], timeout: Int) -> RunResult {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: path)
    p.arguments = args
    let pipe = Pipe()
    let reader = pipe.fileHandleForReading
    let writer = pipe.fileHandleForWriting
    p.standardOutput = pipe
    p.standardError = pipe
    do { try p.run() } catch {
        try? writer.close()
        try? reader.close()
        return RunResult(status: -1, output: "\(error)", timedOut: false)
    }
    // The child holds its own copy; ours must go or the read never sees EOF.
    try? writer.close()
    defer { try? reader.close() }

    let box = OutputBox()
    let readDone = DispatchSemaphore(value: 0)
    DispatchQueue.global().async {
        box.data = reader.readDataToEndOfFile()
        readDone.signal()
    }

    let deadline = Date().addingTimeInterval(TimeInterval(timeout))
    while p.isRunning && Date() < deadline { usleep(200_000) }
    var timedOut = false
    if p.isRunning {
        timedOut = true
        p.terminate()
        let killAt = Date().addingTimeInterval(3)
        while p.isRunning && Date() < killAt { usleep(100_000) }
        if p.isRunning { kill(p.processIdentifier, SIGKILL) }
    }
    p.waitUntilExit()
    _ = readDone.wait(timeout: .now() + 2)
    let out = String(decoding: box.data, as: UTF8.self)
    return RunResult(status: p.terminationStatus, output: out, timedOut: timedOut)
}

// MARK: - Persistent state: cooldowns and last success

/// SSID -> epoch second until which we leave it alone. Stored as "ssid\tepoch"
/// lines so a launchd respawn doesn't re-attack networks that just failed.
var cooldowns: [String: Int] = {
    var c: [String: Int] = [:]
    guard let text = try? String(contentsOfFile: cooldownPath, encoding: .utf8) else { return c }
    let t = now()
    for line in text.split(separator: "\n") {
        let parts = line.split(separator: "\t", omittingEmptySubsequences: false)
        if parts.count == 2, let until = Int(parts[1]), until > t { c[String(parts[0])] = until }
    }
    return c
}()

func saveCooldowns() {
    let text = cooldowns.map { "\($0.key)\t\($0.value)\n" }.joined()
    try? text.write(toFile: cooldownPath, atomically: true, encoding: .utf8)
}

func isCoolingDown(_ ssid: String) -> Bool {
    guard let until = cooldowns[ssid] else { return false }
    return now() < until
}

func setCooldown(_ ssid: String, _ secs: Int) {
    cooldowns[ssid] = now() + secs
    saveCooldowns()
}

func clearCooldown(_ ssid: String) {
    guard cooldowns.removeValue(forKey: ssid) != nil else { return }
    saveCooldowns()
}

var lastSuccess: String? = {
    let s = (try? String(contentsOfFile: lastSuccessPath, encoding: .utf8))?
        .trimmingCharacters(in: .whitespacesAndNewlines)
    return (s?.isEmpty ?? true) ? nil : s
}()

func recordLastSuccess(_ ssid: String) {
    guard lastSuccess != ssid else { return }
    lastSuccess = ssid
    try? (ssid + "\n").write(toFile: lastSuccessPath, atomically: true, encoding: .utf8)
}

// MARK: - Wi-Fi

guard let wifi = CWWiFiClient.shared().interface(withName: ifaceName) else {
    FileHandle.standardError.write("wifi-guardian: no Wi-Fi interface \(ifaceName)\n".data(using: .utf8)!)
    exit(1)
}

/// Link state from `ipconfig` — ground truth, and readable without Location
/// Services (only the SSID field is redacted).
func linkIsUp() -> Bool {
    let r = run(ipconfig, ["getsummary", ifaceName], timeout: 10)
    for line in r.output.split(separator: "\n") where line.contains("LinkStatusActive") {
        return line.contains("TRUE")
    }
    return false
}

/// Saved networks in macOS's preferred order (most recently used first).
/// The profile list is readable without Location Services.
func knownNetworks() -> [String] {
    let profiles = wifi.configuration()?.networkProfiles.array as? [CWNetworkProfile] ?? []
    var names = profiles.compactMap { $0.ssid }.filter { !$0.isEmpty }
    if names.isEmpty {
        let r = run(networksetup, ["-listpreferredwirelessnetworks", ifaceName], timeout: 15)
        names = r.output.split(separator: "\n").dropFirst()
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }
    var seen = Set<String>()
    return names.filter { seen.insert($0).inserted }
}

struct Sighting {
    let ssid: String
    let rssi: Int
    let channel: Int?
}

/// Directed scan for one network by name. Returns nil if it isn't on the air.
func probe(_ ssid: String) -> Sighting? {
    for attempt in 0..<2 {
        do {
            let found = try wifi.scanForNetworks(withName: ssid)
            guard let best = found.max(by: { $0.rssiValue < $1.rssiValue }) else { return nil }
            return Sighting(ssid: ssid, rssi: best.rssiValue, channel: best.wlanChannel?.channelNumber)
        } catch {
            // The radio refuses scans while it is mid-association; give it a second.
            if attempt == 0 { sleep(1) }
        }
    }
    return nil
}

func probeAll(_ ssids: [String]) -> [Sighting] {
    ssids.compactMap(probe)
}

/// The current network's name, inferred: CoreWLAN won't name it, but it will
/// tell us the channel, and a directed scan tells us each saved network's
/// channel. Cached until the channel changes or the link drops.
var currentGuess: (ssid: String, channel: Int)?

func currentSSID(_ known: [String]) -> String? {
    guard let ch = wifi.wlanChannel()?.channelNumber else { return nil }
    if let g = currentGuess, g.channel == ch { return g.ssid }
    var order = known
    if let ls = lastSuccess, let i = order.firstIndex(of: ls) {
        order.remove(at: i)
        order.insert(ls, at: 0)
    }
    let rssi = wifi.rssiValue()
    var best: (ssid: String, diff: Int)?
    for ssid in order {
        guard let s = probe(ssid), s.channel == ch else { continue }
        let diff = abs(s.rssi - rssi)
        if diff <= 6 { best = (ssid, diff); break }
        if best == nil || diff < best!.diff { best = (ssid, diff) }
    }
    guard let b = best else { return nil }
    currentGuess = (b.ssid, ch)
    return b.ssid
}

// MARK: - Instant Hotspot

/// Wakes a nearby iPhone's Personal Hotspot the way the Wi-Fi menu does: a
/// sleeping hotspot isn't on the air at all, so no scan can find it. This
/// uses Sharing.framework's private SFRemoteHotspotSession, which talks to
/// sharingd over XPC and needs no entitlement:
///   startBrowsing            -> sharingd reports nearby iPhones (same iCloud
///                               account) via -updatedFoundDeviceList:
///   enableHotspotForDevice:  -> the phone turns its hotspot on; the reply is
///                               (ssid, password, error)
/// Private API, so every step is looked up at runtime and fails soft.
enum InstantHotspot {
    nonisolated(unsafe) static var devices: [NSObject] = []
    nonisolated(unsafe) static var hooked = false
    static let sessionClass: AnyClass? = {
        dlopen("/System/Library/PrivateFrameworks/Sharing.framework/Sharing", RTLD_NOW)
        return NSClassFromString("SFRemoteHotspotSession")
    }()

    /// Hooks -updatedFoundDeviceList: to capture the device list (the
    /// delegate protocol isn't registered at runtime, so this is the reliable
    /// place to observe it). The original implementation still runs.
    static func hook() -> Bool {
        if hooked { return true }
        guard let cls = sessionClass else { return false }
        let sel = NSSelectorFromString("updatedFoundDeviceList:")
        guard let m = class_getInstanceMethod(cls, sel) else { return false }
        typealias Orig = @convention(c) (AnyObject, Selector, AnyObject?) -> Void
        let orig = unsafeBitCast(method_getImplementation(m), to: Orig.self)
        let block: @convention(block) (AnyObject, AnyObject?) -> Void = { me, list in
            if let list = list as? [NSObject] { devices = list }
            orig(me, sel, list)
        }
        method_setImplementation(m, imp_implementationWithBlock(block))
        hooked = true
        return true
    }

    static func pump(until done: () -> Bool, timeout: TimeInterval) {
        let end = Date().addingTimeInterval(timeout)
        while !done() && Date() < end {
            RunLoop.main.run(until: Date().addingTimeInterval(0.25))
        }
    }

    /// Returns the woken hotspot's SSID and password, or nil.
    static func wake() -> (ssid: String, password: String)? {
        guard hook(), let cls = sessionClass as? NSObject.Type else {
            logOnChange("ih", "Instant Hotspot unavailable (Sharing.framework API not found).")
            return nil
        }
        let session = cls.init()
        devices = []
        session.perform(NSSelectorFromString("startBrowsing"))
        defer { session.perform(NSSelectorFromString("stopBrowsing")) }
        pump(until: { !devices.isEmpty }, timeout: 12)

        // Strongest cellular signal first (0-4 bars).
        let ranked = devices.sorted {
            ($0.value(forKey: "signalStrength") as? Int ?? 0) > ($1.value(forKey: "signalStrength") as? Int ?? 0)
        }
        guard let device = ranked.first else {
            logOnChange("ih", "Instant Hotspot: no iPhone nearby.")
            return nil
        }
        let name = device.value(forKey: "deviceName") as? String ?? "iPhone"
        log("Instant Hotspot: asking '\(name)' to turn its hotspot on.")

        let sel = NSSelectorFromString("enableHotspotForDevice:withCompletionHandler:")
        guard let imp = class_getMethodImplementation(cls, sel) else { return nil }
        typealias Enable = @convention(c) (AnyObject, Selector, AnyObject, Any) -> Void
        var result: (String, String)?
        var replied = false
        var failure: String?
        let completion: @convention(block) (AnyObject?, AnyObject?, AnyObject?) -> Void = { ssid, password, error in
            if let ssid = ssid as? String, !ssid.isEmpty {
                result = (ssid, password as? String ?? "")
            } else if let error {
                failure = "\(error)"
            }
            replied = true
        }
        unsafeBitCast(imp, to: Enable.self)(session, sel, device, completion)
        pump(until: { replied }, timeout: 40)

        guard let (ssid, password) = result else {
            log("Instant Hotspot: '\(name)' did not turn on (\(failure ?? (replied ? "no details" : "no reply in 40s"))).")
            return nil
        }
        log("Instant Hotspot: '\(name)' is up as '\(ssid)'.")
        return (ssid, password)
    }
}

// MARK: - Joining

/// Joins `ssid` and verifies the link actually came up. networksetup's exit
/// code and its messages (e.g. -3900) are both unreliable, so only the link
/// state decides.
func join(_ s: Sighting, password: String? = nil) -> Bool {
    log("Joining '\(s.ssid)' (\(s.rssi) dBm).")
    var args = ["-setairportnetwork", ifaceName, s.ssid]
    if let password, !password.isEmpty { args.append(password) }
    let r = run(networksetup, args, timeout: joinTimeoutSecs)
    let out = r.output.trimmingCharacters(in: .whitespacesAndNewlines)
    if !out.isEmpty { log("    networksetup: \(out)") }

    if r.timedOut {
        log("Join to '\(s.ssid)' hung for \(joinTimeoutSecs)s. Cooling down for \(cooldownSecs)s.")
        setCooldown(s.ssid, cooldownSecs)
        return false
    }
    if out.lowercased().contains("could not find network") {
        let cd = isHotspot(s.ssid) ? hotspotNotFoundCooldownSecs : notFoundCooldownSecs
        log("'\(s.ssid)' vanished before the join. Retrying in \(cd)s.")
        setCooldown(s.ssid, cd)
        return false
    }

    var waited = 0
    while !linkIsUp() && waited < verifyTimeoutSecs {
        sleep(2)
        waited += 2
    }
    guard linkIsUp() else {
        log("Join to '\(s.ssid)' did not take (no link after \(verifyTimeoutSecs)s). Cooling down for \(cooldownSecs)s.")
        setCooldown(s.ssid, cooldownSecs)
        return false
    }
    log("Joined '\(s.ssid)' (link up after \(waited)s).")
    clearCooldown(s.ssid)
    recordLastSuccess(s.ssid)
    if let ch = wifi.wlanChannel()?.channelNumber { currentGuess = (s.ssid, ch) }
    return true
}

/// Wakes a nearby iPhone's hotspot with Instant Hotspot, waits for it to
/// come on the air, and joins it.
let instantHotspotKey = "Instant Hotspot"

func joinInstantHotspot() -> Bool {
    guard !isCoolingDown(instantHotspotKey) else { return false }
    guard let (ssid, password) = InstantHotspot.wake() else {
        setCooldown(instantHotspotKey, hotspotNotFoundCooldownSecs)
        return false
    }
    // The phone needs a few seconds to bring its access point up.
    var seen: Sighting?
    for _ in 0..<10 {
        if let s = probe(ssid) { seen = s; break }
        sleep(2)
    }
    guard let s = seen else {
        log("Instant Hotspot: '\(ssid)' never appeared on the air.")
        setCooldown(instantHotspotKey, hotspotNotFoundCooldownSecs)
        return false
    }
    if join(s, password: password) { return true }
    setCooldown(instantHotspotKey, hotspotNotFoundCooldownSecs)
    return false
}

/// One reconnect attempt: scan every saved network by name, then join the
/// best one. Hotspots, including waking a sleeping iPhone with Instant
/// Hotspot, are tried only when no saved real Wi-Fi network is in range:
/// trying one while real Wi-Fi is nearby interrupts macOS's own rejoin of
/// that network and burns the phone's battery and data.
func reconnect(_ known: [String]) -> Bool {
    let eligible = known.filter { !isCoolingDown($0) }
    let seen = probeAll(eligible)
    if seen.isEmpty {
        let cooling = known.count - eligible.count
        logOnChange("scan", "No saved network in range (\(eligible.count) checked, \(cooling) cooling down).")
    } else {
        logOnChange("scan", "In range: " + seen.map { "'\($0.ssid)' \($0.rssi) dBm" }.joined(separator: ", "))
    }

    let byStrength = seen.sorted { $0.rssi > $1.rssi }
    let realWifi = byStrength.filter { !isHotspot($0.ssid) }
    let hotspots = byStrength.filter { isHotspot($0.ssid) }

    enum Step { case network(Sighting), instantHotspot }
    let wifiSteps = realWifi.map(Step.network)
    let hotspotSteps = hotspots.map(Step.network) + [.instantHotspot]
    let steps = wifiSteps.isEmpty ? hotspotSteps : wifiSteps

    for step in steps {
        if linkIsUp() {
            log("Link came up on its own — stopping.")
            return true
        }
        switch step {
        case .network(let s): if join(s) { return true }
        case .instantHotspot: if joinInstantHotspot() { return true }
        }
    }
    return false
}

// MARK: - Main loop

let logDir = (logPath as NSString).deletingLastPathComponent
try? FileManager.default.createDirectory(atPath: logDir, withIntermediateDirectories: true)
rotateLogIfNeeded()
log("wifi-guardian started (fast=\(fastInterval)s, slow=\(slowInterval)s, weak<=\(weakDbm)dBm, iface=\(ifaceName), hotspot-pattern=\(hotspotPattern), live-hop=\(allowLiveHop))")

var failedCycles = 0
var wasUp: Bool?

// Each cycle drains its own autorelease pool: a daemon's endless loop never
// returns to a run loop that would do it, so Foundation objects would pile up.
while true {
    autoreleasepool {
        rotateLogIfNeeded()
        let known = knownNetworks()
        var next = slowInterval

        if !linkIsUp() {
            next = fastInterval
            currentGuess = nil
            if wasUp != false {
                log("Disconnected from Wi-Fi.")
                lastLogged.removeAll()
            }
            wasUp = false

            if reconnect(known) {
                failedCycles = 0
                next = slowInterval
            } else {
                failedCycles += 1
                // Backoff must never become the outage: after a few fruitless
                // cycles, give every network a fresh chance.
                if failedCycles >= cooldownResetCycles && !cooldowns.isEmpty {
                    log("Still offline after \(failedCycles) cycles — clearing all cooldowns.")
                    cooldowns.removeAll()
                    saveCooldowns()
                    failedCycles = 0
                }
            }
        } else {
            failedCycles = 0
            let cur = currentSSID(known)
            if wasUp != true {
                log("Connected to '\(cur ?? "unknown")'.")
                lastLogged.removeAll()
            }
            wasUp = true

            // A network we're using works here: never leave it cooling down.
            if let cur {
                clearCooldown(cur)
                recordLastSuccess(cur)
            }

            let rssi = wifi.rssiValue()
            let weak = rssi != 0 && rssi <= weakDbm
            logOnChange("weak", weak ? "Signal on '\(cur ?? "unknown")' is weak (\(rssi) dBm)." : "")

            // Switching away from a working connection drops it for 5-15s and can
            // kill an SSH/mosh session, so live hops are opt-in.
            if isHotspot(cur) {
                let realWifi = probeAll(known.filter { !isHotspot($0) && !isCoolingDown($0) })
                    .filter { $0.rssi >= minJoinDbm }
                    .sorted { $0.rssi > $1.rssi }
                if let best = realWifi.first {
                    if allowLiveHop {
                        log("On hotspot '\(cur!)' but '\(best.ssid)' is in range — switching (live hop enabled).")
                        _ = join(best)
                    } else {
                        logOnChange("hop", "On hotspot '\(cur!)'; '\(best.ssid)' is also in range. Not switching live (would drop your session).")
                    }
                } else {
                    logOnChange("hop", "")
                }
            } else if weak && allowLiveHop {
                let better = probeAll(known.filter { $0 != cur && !isHotspot($0) && !isCoolingDown($0) })
                    .filter { $0.rssi > rssi + hopMarginDbm }
                    .sorted { $0.rssi > $1.rssi }
                if let best = better.first {
                    log("Hopping: '\(best.ssid)' (\(best.rssi) dBm) is much stronger than '\(cur ?? "unknown")' (\(rssi) dBm).")
                    _ = join(best)
                }
            }
        }

        sleep(UInt32(next))
    }
}
