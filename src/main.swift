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

// MARK: - Captive portals
//
// A captive portal leaves the Wi-Fi link up while blocking the internet, so
// linkIsUp() alone calls it "connected". Each connected cycle asks Apple's
// captive-portal probe URL — the same one macOS uses — whether we are really
// online. The first time a network turns out to be captive, the guardian saves
// everything needed to automate that portal's sign-in later: the redirect
// chain, every response header, the page as Safari gets it, the page as
// macOS's sign-in popup gets it (some portals answer that one with WISPr
// auto-login XML), the page's scripts and frames, and an index of its forms.
// It only reads (GETs what a browser would load) and never submits anything.
//
// Some portals don't answer the probe at all: they block its DNS name or drop
// the connection until you sign in. So when the link is up but the probe
// fails outright, the guardian logs why and still looks for a login page:
// Apple's second probe URL, then the router's own web page. A folder is kept
// only if one of them answered.

let portalDir = envString("PORTAL_DIR", "\(home)/.local/var/log/wifi-guardian-portals")
let maxPortalCaptures = envInt("MAX_PORTAL_CAPTURES", 100)
let curl = "/usr/bin/curl"
let probeURL = envString("PROBE_URL", "http://captive.apple.com/hotspot-detect.html")
let cnaUserAgent = "CaptiveNetworkSupport-491.0.1 wispr"
let safariUserAgent: String = {
    let plist = NSDictionary(contentsOfFile: "/Applications/Safari.app/Contents/Info.plist")
    let v = plist?["CFBundleShortVersionString"] as? String ?? "26.0"
    return "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/\(v) Safari/605.1.15"
}()

let altProbeURL = envString("ALT_PROBE_URL", "http://www.apple.com/library/test/success.html")

enum Internet { case online, captive, offline }

/// Whether we're online, behind a portal, or cut off — and, when cut off,
/// curl's own reason (DNS failure, timeout, refused…).
func checkInternet() -> (state: Internet, reason: String) {
    let r = run(curl, ["-sS", "-m", "10", "-H", "Cache-Control: no-cache", "-A", cnaUserAgent, probeURL], timeout: 15)
    if r.status != 0 {
        let why = r.timedOut ? "timed out"
            : r.output.split(separator: "\n").last.map { String($0).trimmingCharacters(in: .whitespaces) } ?? ""
        return (.offline, why.isEmpty ? "curl exit \(r.status)" : why)
    }
    return (r.output.contains("<TITLE>Success</TITLE>") ? .online : .captive, "")
}

/// The router's address on our interface, from DHCP.
func routerIP() -> String? {
    let r = run(ipconfig, ["getoption", ifaceName, "router"], timeout: 10)
    let ip = r.output.trimmingCharacters(in: .whitespacesAndNewlines)
    return r.status == 0 && !ip.isEmpty ? ip : nil
}

func fileSafe(_ s: String) -> String {
    String(s.map { $0.isLetter || $0.isNumber || "._-".contains($0) ? $0 : "_" })
}

let captureStampFormatter: DateFormatter = {
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US_POSIX")
    f.dateFormat = "yyyy-MM-dd'T'HHmmss"
    return f
}()

/// All `attr="…"` values of the given tags, e.g. every <script src>.
func attributeValues(_ html: String, tags: String, attr: String) -> [String] {
    let pattern = "<(?:\(tags))\\b[^>]*?\\s\(attr)\\s*=\\s*[\"']([^\"']+)[\"']"
    guard let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return [] }
    let ns = html as NSString
    return re.matches(in: html, range: NSRange(location: 0, length: ns.length)).map {
        ns.substring(with: $0.range(at: 1)).replacingOccurrences(of: "&amp;", with: "&")
    }
}

/// The raw opening tags of every form control, for a quick read of what a portal asks for.
func formTags(_ html: String) -> [String] {
    guard let re = try? NSRegularExpression(pattern: "<(?:form|input|button|select|textarea)\\b[^>]*>",
                                            options: [.caseInsensitive]) else { return [] }
    let ns = html as NSString
    return re.matches(in: html, range: NSRange(location: 0, length: ns.length)).map {
        ns.substring(with: $0.range).replacingOccurrences(of: "\n", with: " ")
    }
}

/// Fetches a URL the way the portal's page would, following redirects.
/// Returns the final URL, or nil on failure.
func fetch(_ url: String, to file: String, headers: String, jar: String, userAgent: String) -> (url: String, code: String)? {
    let r = run(curl, ["-sS", "-L", "-k", "--max-redirs", "15", "-m", "30", "--max-filesize", "5000000",
                       "-A", userAgent, "-b", jar, "-c", jar, "-D", headers, "-o", file,
                       "-w", "\n%{url_effective}\t%{http_code}", url], timeout: 40)
    guard let last = r.output.split(separator: "\n").last else { return nil }
    let parts = last.split(separator: "\t")
    guard r.status == 0, parts.count == 2 else { return nil }
    return (String(parts[0]), String(parts[1]))
}

func prunePortalCaptures() {
    let fm = FileManager.default
    guard let names = try? fm.contentsOfDirectory(atPath: portalDir) else { return }
    for old in names.sorted().dropLast(maxPortalCaptures) {
        try? fm.removeItem(atPath: "\(portalDir)/\(old)")
    }
}

/// Saves the portal's login page. `probeFailure` is set when the probe got no
/// answer at all: then other start pages are tried, and nothing is kept if
/// none of them answers either. Returns whether a page was saved.
@discardableResult
func capturePortal(ssid: String?, probeFailure: String? = nil) -> Bool {
    let fm = FileManager.default
    let dir = "\(portalDir)/\(captureStampFormatter.string(from: Date()))-\(fileSafe(ssid ?? "unknown"))"
    let assets = "\(dir)/assets"
    try? fm.createDirectory(atPath: assets, withIntermediateDirectories: true)
    let jar = "\(dir)/cookies.txt"
    var info = ["network: \(ssid ?? "unknown")", "captured: \(Date())", "probe: \(probeURL)"]
    if let probeFailure { info.append("probe failed: \(probeFailure)") }

    let summary = run(ipconfig, ["getsummary", ifaceName], timeout: 10).output
    for line in summary.split(separator: "\n") where line.contains("Router") || line.contains("domain_name_server") {
        info.append("ipconfig: \(line.trimmingCharacters(in: .whitespaces))")
    }

    // What macOS's sign-in popup sees: no redirects followed, so the portal's
    // first answer (often a 302, sometimes WISPr XML) is kept as-is.
    _ = run(curl, ["-sS", "-k", "-m", "20", "-A", cnaUserAgent, "-b", jar, "-c", jar,
                   "-D", "\(dir)/cna.headers", "-o", "\(dir)/cna.html", probeURL], timeout: 25)

    // What Safari sees, through every redirect. page.headers holds each hop.
    // When the probe itself got no answer, try other ways in.
    var starts = [probeURL]
    if probeFailure != nil {
        starts.append(altProbeURL)
        if let router = routerIP() { starts.append("http://\(router)/") }
    }
    var page: (url: String, code: String)?
    for start in starts {
        if let got = fetch(start, to: "\(dir)/page.html", headers: "\(dir)/page.headers",
                           jar: jar, userAgent: safariUserAgent) {
            page = got
            info.append("start: \(start)")
            break
        }
        info.append("start: \(start) — no answer")
    }
    guard let page else {
        if probeFailure != nil {
            try? fm.removeItem(atPath: dir)
            log("No login page found on '\(ssid ?? "unknown")' (tried \(starts.joined(separator: ", "))).")
            return false
        }
        info.append("page: fetch failed")
        try? (info.joined(separator: "\n") + "\n").write(toFile: "\(dir)/info.txt", atomically: true, encoding: .utf8)
        log("Captive portal on '\(ssid ?? "unknown")': could not load the login page; partial capture in \(dir)")
        return false
    }
    info.append("page: \(page.url) (HTTP \(page.code))")
    for file in ["cna.html", "page.html"] {
        if let text = try? String(contentsOfFile: "\(dir)/\(file)", encoding: .utf8), text.contains("WISPAccessGatewayParam") {
            info.append("wispr: YES — this portal offers WISPr auto-login (see \(file))")
            break
        }
    }

    // The page's scripts and frames — what a browser loads next, and where
    // portals usually keep the real form. One level of frames deep.
    var queue: [(html: String, base: String, depth: Int)] = []
    if let html = try? String(contentsOfFile: "\(dir)/page.html", encoding: .utf8) {
        queue.append((html, page.url, 0))
        info.append("")
        info.append("forms on page.html:")
        info.append(contentsOf: formTags(html).map { "  \($0)" })
    }
    var seen = Set<String>()
    var n = 0
    while !queue.isEmpty && n < 30 {
        let item = queue.removeFirst()
        let frames = attributeValues(item.html, tags: "iframe|frame", attr: "src")
        let scripts = attributeValues(item.html, tags: "script", attr: "src")
        for ref in frames + scripts {
            guard n < 30, let abs = URL(string: ref, relativeTo: URL(string: item.base))?.absoluteString,
                  abs.hasPrefix("http"), seen.insert(abs).inserted else { continue }
            n += 1
            let name = String(format: "%02d-", n) + fileSafe(URL(string: abs)?.lastPathComponent ?? "file")
            guard let got = fetch(abs, to: "\(assets)/\(name)", headers: "\(assets)/\(name).headers",
                                  jar: jar, userAgent: safariUserAgent) else {
                info.append("asset \(name): FAILED \(abs)")
                continue
            }
            info.append("asset \(name): \(got.url) (HTTP \(got.code))")
            if frames.contains(ref), item.depth < 1,
               let html = try? String(contentsOfFile: "\(assets)/\(name)", encoding: .utf8) {
                queue.append((html, got.url, item.depth + 1))
                info.append("forms in \(name):")
                info.append(contentsOf: formTags(html).map { "  \($0)" })
            }
        }
    }

    try? (info.joined(separator: "\n") + "\n").write(toFile: "\(dir)/info.txt", atomically: true, encoding: .utf8)
    log("Captive portal on '\(ssid ?? "unknown")': saved the login page to \(dir)")
    prunePortalCaptures()
    return true
}

// MARK: - Main loop

let logDir = (logPath as NSString).deletingLastPathComponent
try? FileManager.default.createDirectory(atPath: logDir, withIntermediateDirectories: true)
rotateLogIfNeeded()
log("wifi-guardian started (fast=\(fastInterval)s, slow=\(slowInterval)s, weak<=\(weakDbm)dBm, iface=\(ifaceName), hotspot-pattern=\(hotspotPattern), live-hop=\(allowLiveHop))")

var failedCycles = 0
var wasUp: Bool?
var internet: Internet?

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
            internet = nil  // a rejoin starts a new portal session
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

            let (net, why) = checkInternet()
            if net != internet {
                switch net {
                case .captive:
                    log("'\(cur ?? "unknown")' is behind a captive portal — saving its login page.")
                    capturePortal(ssid: cur)
                case .online:
                    if internet == .captive { log("Past the captive portal on '\(cur ?? "unknown")' — internet works.") }
                case .offline:
                    log("Wi-Fi is up on '\(cur ?? "unknown")' but the internet is unreachable (\(why)). Looking for a login page.")
                    capturePortal(ssid: cur, probeFailure: why)
                }
                internet = net
            }
            if net != .online { next = fastInterval }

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
