// kvm: control the Cable Matters 201478 KVM and record what macOS sees around switches.
//
//   kvm status              show the KVM's active port (only from the Mac that has the KVM's USB)
//   kvm switch 1|2|toggle   select a port. Exit: 0 done/already there, 1 not sent, 2 sent but
//                           outcome unknown (never retried), 3 KVM not visible, 64 usage.
//   kvm wake                daemon (LaunchAgent local.kvm): once per DarkWake, if a KVM USB device
//                           arrives during it, declare user activity so the display wakes.
//                           Logs only actions, to stdout. KVM_WAKE_IDS overrides the device list.
//   kvm record [--act]      log power, USB, display and adapter events to
//                           ~/Library/Logs/kvm/record-<time>.log; --act adds the wake behaviour.
//
// Port labels: "1" = register value 0, "2" = value 1 (checked against the KVM's LEDs 2026-12-08).

import Foundation
import IOKit
import IOKit.pwr_mgt
import IOKit.ps
import CoreGraphics

let kvmVendor: UInt16 = 0x2109          // VIA Labs (KVM hub/controller)
let kvmCtlProduct: UInt16 = 0x8822      // KVM control device ("USB Billboard Device")

/// USB devices whose arrival during a DarkWake means "the KVM switched back to this Mac".
/// Default: the KVM's VL822 hubs (USB 3 0x0822, USB 2 0x2822, both seen ~0.9 s into the
/// DarkWake) and its control device. Override with KVM_WAKE_IDS="vid:pid,vid:pid" (hex).
let wakeIDs: Set<UInt32> = {
    let def: Set<UInt32> = [0x2109_0822, 0x2109_2822, 0x2109_8822]
    guard let env = ProcessInfo.processInfo.environment["KVM_WAKE_IDS"], !env.isEmpty else { return def }
    var out = Set<UInt32>()
    for item in env.split(separator: ",") {
        let parts = item.trimmingCharacters(in: .whitespaces).split(separator: ":")
        guard parts.count == 2, let v = UInt16(parts[0], radix: 16), let p = UInt16(parts[1], radix: 16) else {
            stderr("kvm: ignoring bad KVM_WAKE_IDS entry \"\(item)\" (want vid:pid in hex)"); continue
        }
        out.insert(UInt32(v) << 16 | UInt32(p))
    }
    return out.isEmpty ? def : out
}()
func isWakeDevice(_ vid: Int, _ pid: Int) -> Bool {
    vid >= 0 && pid >= 0 && wakeIDs.contains(UInt32(truncatingIfNeeded: vid) << 16 | UInt32(truncatingIfNeeded: pid))
}

func stderr(_ s: String) { FileHandle.standardError.write(Data((s + "\n").utf8)) }
func die(_ s: String, _ code: Int32) -> Never { stderr(s); exit(code) }
func hex(_ r: Int32) -> String { String(format: "0x%08x", UInt32(bitPattern: r)) }

/// Calls a C function that fills an error buffer; returns (rc, message).
func withErr(_ body: (UnsafeMutablePointer<CChar>, Int) -> Int32) -> (Int32, String) {
    var buf = [CChar](repeating: 0, count: 256)
    let rc = buf.withUnsafeMutableBufferPointer { body($0.baseAddress!, $0.count) }
    let bytes = buf.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }
    return (rc, String(decoding: bytes, as: UTF8.self))
}

// MARK: - status / switch

func cmdStatus() -> Never {
    var raw: UInt8 = 0
    let (rc, msg) = withErr { kvm_status(kvmVendor, kvmCtlProduct, &raw, $0, $1) }
    guard rc == Int32(KVM_OK) else { die("kvm: \(msg)", rc == Int32(KVM_ABSENT) ? 3 : 1) }
    print("active port: \((raw & 1) + 1)  (raw byte 0x\(String(raw, radix: 16)))")
    exit(0)
}

/// Hotkey launchers (Tinycast, Raycast...) run us with no terminal, so a failure would be
/// invisible: also post it as a notification. Only on failure, so success stays fast.
func fail(_ s: String, _ code: Int32) -> Never {
    stderr(s)
    if isatty(STDERR_FILENO) == 0 {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        p.arguments = ["-e", "on run argv", "-e", "display notification (item 1 of argv) with title \"kvm\"",
                       "-e", "end run", String(s.dropFirst(s.hasPrefix("kvm: ") ? 5 : 0))]
        try? p.run()                // fire and forget: osascript outlives us, the hotkey returns now
    }
    exit(code)
}

func cmdSwitch(_ arg: String) -> Never {
    let target: Int32
    switch arg { case "1": target = 0; case "2": target = 1; case "toggle": target = -1
    default: die("usage: kvm switch 1|2|toggle", 64) }
    var before: UInt8 = 0, sent: UInt8 = 0
    let (rc, msg) = withErr { kvm_switch(kvmVendor, kvmCtlProduct, target, &before, &sent, $0, $1) }
    switch Int(rc) {
    case Int(KVM_OK):
        print("port \(before + 1) -> \(sent + 1): USB request completed (handoff not verified)"); exit(0)
    case Int(KVM_NOOP):
        print("already on port \(sent + 1)"); exit(0)
    case Int(KVM_UNCERTAIN):
        fail("kvm: sent switch \(before + 1) -> \(sent + 1), outcome unknown: \(msg). Not retrying.", 2)
    case Int(KVM_ABSENT):
        fail("kvm: \(msg)", 3)
    default:
        fail("kvm: not sent: \(msg)", 1)
    }
}

// MARK: - record: logging

let logDir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/kvm")
var logHandle: FileHandle?
let isoFmt: ISO8601DateFormatter = {
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    f.timeZone = .current
    return f
}()
var seq = 0
var quiet = false               // kvm wake: only lines marked important

/// Continuous clock (keeps counting through sleep), in ms.
func monoMs() -> Double { Double(clock_gettime_nsec_np(CLOCK_MONOTONIC)) / 1e6 }

struct Stamp { let wall = Date(); let mono = monoMs() }

func log(_ s: String, at t: Stamp = Stamp(), important: Bool = false) {
    if quiet && !important { return }
    seq += 1
    let line = "\(isoFmt.string(from: t.wall)) mono=\(String(format: "%.1f", t.mono)) #\(seq) \(s)\n"
    logHandle?.write(Data(line.utf8))
    FileHandle.standardOutput.write(Data(line.utf8))
}

func sysctlString(_ name: String) -> String {
    var size = 0
    guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return "<unavailable>" }
    var buf = [UInt8](repeating: 0, count: size + 64)
    var got = buf.count
    guard sysctlbyname(name, &buf, &got, nil, 0) == 0 else { return "<error>" }
    return String(decoding: buf.prefix(min(got, buf.count)).prefix(while: { $0 != 0 }), as: UTF8.self)
}

func rootDomainProp(_ key: String) -> String {
    let rd = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
    guard rd != 0 else { return "-" }
    defer { IOObjectRelease(rd) }
    guard let v = IORegistryEntryCreateCFProperty(rd, key as CFString, kCFAllocatorDefault, 0)?
        .takeRetainedValue() else { return "-" }
    return "\(v)"
}

func powerSummary() -> String {
    guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue() else { return "src=?" }
    let src = (IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() as String?) ?? "?"
    var s = "src=\"\(src)\""
    if let d = IOPSCopyExternalPowerAdapterDetails()?.takeRetainedValue() as? [String: Any] {
        // No serial numbers: they aren't needed to tell adapters apart here.
        let keys = ["Name", "Manufacturer", "Watts", "Current", "Voltage", "FamilyCode", "AdapterID", "Model", "IsWireless"]
        s += " adapter{" + keys.compactMap { k in d[k].map { "\(k)=\($0)" } }.joined(separator: " ") + "}"
    }
    return s
}

func presence() -> String {
    "kvm{" + wakeIDs.sorted().map { id in
        String(format: "%04x:%04x=%d", id >> 16, id & 0xffff, kvm_count(UInt16(id >> 16), UInt16(id & 0xffff)))
    }.joined(separator: " ") + "}"
}

func snapshot(_ why: String, at t: Stamp) {
    if quiet { return }
    log("\(why) | wake=\"\(sysctlString("kern.wakereason"))\" wakeType=\"\(rootDomainProp("Wake Type"))\" "
        + "uuid=\(rootDomainProp("SleepWakeUUID")) lidClosed=\(rootDomainProp("AppleClamshellState")) "
        + "\(powerSummary()) \(presence())", at: t)
}

// MARK: - record: --act state machine (all state touched only on the main run loop)

enum PMState: String { case unknown, sleep, dark, full }
var act = false
var pmState = PMState.unknown
var episode = 0                 // increments on each sleep -> DarkWake transition
var episodeStart = 0.0          // mono ms
var actedEpisode = -1
var lastKVMArrival: Double?     // mono ms
var lastKVMID: UInt32 = 0       // vid<<16|pid of that arrival
var heldID = IOPMAssertionID(0)
var holdGeneration = 0

func tryAct(_ why: String) {
    guard act, pmState == .dark, actedEpisode != episode, let arr = lastKVMArrival,
          arr >= episodeStart - 5000 else { return }       // arrival must belong to this wake
    // Still attached? Filters a hub that blipped in and out (one registry lookup, rare path).
    guard kvm_count(UInt16(lastKVMID >> 16), UInt16(lastKVMID & 0xffff)) != 0 else {   // -1 (lookup error) still acts
        log("SKIP episode=\(episode): \(String(format: "%04x:%04x", lastKVMID >> 16, lastKVMID & 0xffff)) already gone", important: true)
        lastKVMArrival = nil; return
    }
    var id = IOPMAssertionID(0)
    let rc = IOPMAssertionDeclareUserActivity("kvm: KVM switched back" as CFString, kIOPMUserActiveLocal, &id)
    log("ACT episode=\(episode) (\(why)): DeclareUserActivity rc=\(hex(rc)) id=\(id)", important: true)
    guard rc == kIOReturnSuccess, id != 0 else { return }  // not counted: a later arrival may retry
    actedEpisode = episode
    if heldID != 0 && heldID != id { log("ACT release previous id=\(heldID) rc=\(hex(IOPMAssertionRelease(heldID)))", important: true) }
    heldID = id
    holdGeneration += 1
    let gen = holdGeneration
    DispatchQueue.main.asyncAfter(deadline: .now() + 15) {
        guard gen == holdGeneration, heldID == id else { return }
        log("ACT release id=\(id) rc=\(hex(IOPMAssertionRelease(id)))", important: true)
        heldID = 0
    }
}

func capsString(_ c: UInt32) -> String {
    let names: [(UInt32, String)] = [(0x1, "cpu"), (0x2, "video"), (0x4, "audio"), (0x8, "net"), (0x10, "disk"),
                                     (0x20, "push"), (0x40, "bg"), (0x80, "silent"), (0x8000, "EARLY")]
    return "caps=0x\(String(c, radix: 16)) [" + names.filter { c & $0.0 != 0 }.map(\.1).joined(separator: ",") + "]"
}

func handlePM(_ caps: UInt32, token: UInt32, at t: Stamp) {
    let early = caps & 0x8000 != 0
    let next: PMState = caps & 0x1 == 0 ? .sleep : (caps & 0x2 != 0 ? .full : .dark)
    if early {
        snapshot("pm ADVISORY \(capsString(caps)) token=\(token) (predicts \(next.rawValue))", at: t)
        return
    }
    let prev = pmState
    pmState = next
    // Every entry into DarkWake is a new episode: from sleep (the usual switch-back), and from
    // full (the switch-away itself; a quick switch-back can land before the Mac reaches sleep).
    if next == .dark && prev != .dark {
        episode += 1; episodeStart = t.mono
        if prev == .full { lastKVMArrival = nil }             // arrivals while awake don't count
    }
    if next != .dark { lastKVMArrival = nil }
    snapshot("pm \(prev.rawValue)->\(next.rawValue) \(capsString(caps)) token=\(token) episode=\(episode)", at: t)
    if next == .dark { tryAct("dark after kvm arrival") }
}

// MARK: - record: setup

func usbProp(_ o: io_object_t, _ k: String) -> Any? {
    IORegistryEntryCreateCFProperty(o, k as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
}
/// vid<<16|pid if the device is one of the wake devices, else nil.
func usbKVMID(_ o: io_object_t) -> UInt32? {
    let v = (usbProp(o, "idVendor") as? Int) ?? -1, p = (usbProp(o, "idProduct") as? Int) ?? -1
    return isWakeDevice(v, p) ? UInt32(v) << 16 | UInt32(p) : nil
}
func usbDesc(_ o: io_object_t) -> String {
    func p(_ k: String) -> Any? { usbProp(o, k) }
    let vid = (p("idVendor") as? Int) ?? -1, pid = (p("idProduct") as? Int) ?? -1
    let name = (p("USB Product Name") as? String) ?? (p("kUSBProductString") as? String) ?? "?"
    let loc = (p("locationID") as? Int).map { String(format: "0x%08x", $0) } ?? "?"
    var entry: UInt64 = 0; IORegistryEntryGetRegistryEntryID(o, &entry)
    return String(format: "%04x:%04x", vid, pid) + " \"\(name)\" loc=\(loc) entry=\(entry)"
}

var legacyRoot: io_connect_t = 0    // record mode only; the callback needs it to allow sleep
var keep: [Any] = []

/// launchd appends to wake.log forever; keep it small. Runs once at daemon start, and only
/// touches ~/Library/Logs/kvm/wake.log (never some other file stdout happens to point at).
func capOwnLog(maxBytes: off_t = 256 * 1024) {
    let ours = logDir.appendingPathComponent("wake.log").resolvingSymlinksInPath().path
    var st = stat()
    var buf = [CChar](repeating: 0, count: Int(MAXPATHLEN))
    for fd in [STDOUT_FILENO, STDERR_FILENO] {
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG, st.st_size > maxBytes,
              fcntl(fd, F_GETPATH, &buf) != -1,
              URL(fileURLWithPath: String(cString: buf)).resolvingSymlinksInPath().path == ours else { continue }
        if ftruncate(fd, 0) == 0 { lseek(fd, 0, SEEK_SET) }
    }
}

func cmdRecord() -> Never {
    if quiet { capOwnLog() }
    var path = "stdout"
    if !quiet {
        try? FileManager.default.createDirectory(at: logDir, withIntermediateDirectories: true)
        let df = DateFormatter(); df.dateFormat = "yyyyMMdd-HHmmss"
        path = logDir.appendingPathComponent("record-\(df.string(from: Date())).log").path
        FileManager.default.createFile(atPath: path, contents: nil, attributes: [.posixPermissions: 0o600])
        logHandle = FileHandle(forWritingAtPath: path)
        if logHandle == nil { stderr("kvm: can't open \(path); logging to stdout only") }
    }

    let info = ProcessInfo.processInfo
    log("==== kvm \(quiet ? "wake" : "record") start act=\(act) pid=\(getpid()) os=\(info.operatingSystemVersionString) log=\(path) ====", important: true)
    var ready: [String] = [], failed: [String] = []

    // 1. IOPMConnection: DarkWake vs FullWake.
    var conn: IOPMConnection?
    let interests: UInt32 = 0x1F | 0x8000            // kIOPMSleepWakeInterest + early-wake advisory
    let rc = IOPMConnectionCreate((quiet ? "kvm-wake" : "kvm-record") as CFString, interests, &conn)
    if rc == kIOReturnSuccess, let c = conn {
        let r1 = IOPMConnectionSetNotification(c, nil) { _, c, token, caps in
            let t = Stamp()                            // stamp first,
            if token != 0 {                            // ack second (token 0 = no reply expected),
                let ar = IOPMConnectionAcknowledgeEvent(c, token)
                if ar != kIOReturnSuccess { log("pm ack token=\(token) FAILED rc=\(hex(ar))", at: t, important: true) }
            }
            handlePM(caps, token: token, at: t)        // then the slow work.
        }
        let r2 = IOPMConnectionScheduleWithRunLoop(c, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
        if r1 == kIOReturnSuccess && r2 == kIOReturnSuccess { ready.append("pm") }
        else { failed.append("pm(set=\(hex(r1)) schedule=\(hex(r2)))") }
    } else { failed.append("pm(create=\(hex(rc)))") }

    // 2. Legacy system power messages, for timing comparison only.
    var notifier: io_object_t = 0
    var legacyPort: IONotificationPortRef?
    if !quiet { legacyRoot = IORegisterForSystemPower(nil, &legacyPort, { _, _, msg, arg in
        let t = Stamp()
        if msg == 0xE000_0270 || msg == 0xE000_0280 { IOAllowPowerChange(legacyRoot, Int(bitPattern: arg)) }
        let names: [UInt32: String] = [0xE000_0270: "CanSystemSleep", 0xE000_0280: "SystemWillSleep",
                                       0xE000_0290: "SystemWillNotSleep", 0xE000_0300: "SystemHasPoweredOn",
                                       0xE000_0320: "SystemWillPowerOn"]
        log("legacy \(names[msg] ?? String(format: "0x%08x", msg))", at: t)
    }, &notifier)
    if legacyRoot != 0, let lp = legacyPort, let src = IONotificationPortGetRunLoopSource(lp)?.takeUnretainedValue() {
        CFRunLoopAddSource(CFRunLoopGetMain(), src, .defaultMode); ready.append("legacy")
    } else { failed.append("legacy") } }

    // 3. Every USB device arriving/leaving.
    var addIt: io_iterator_t = 0, rmIt: io_iterator_t = 0
    if let usbPort = IONotificationPortCreate(kIOMainPortDefault),
       let src = IONotificationPortGetRunLoopSource(usbPort)?.takeUnretainedValue() {
        CFRunLoopAddSource(CFRunLoopGetMain(), src, .defaultMode)
        let onAdd: IOServiceMatchingCallback = { _, it in
            let t = Stamp()
            while case let o = IOIteratorNext(it), o != 0 {
                let kvmID = usbKVMID(o), isKVM = kvmID != nil
                if !quiet {                                     // wake mode: ids only, keep it cheap
                    log("usb + \(usbDesc(o))\(isKVM ? "  <KVM> state=\(pmState.rawValue) episode=\(episode)" : "")", at: t)
                }
                IOObjectRelease(o)
                if let k = kvmID { lastKVMArrival = t.mono; lastKVMID = k; tryAct("kvm arrival during dark") }
            }
        }
        let onRemove: IOServiceMatchingCallback = { _, it in
            let t = Stamp()
            while case let o = IOIteratorNext(it), o != 0 { if !quiet { log("usb - \(usbDesc(o))", at: t) }; IOObjectRelease(o) }
        }
        let a = IOServiceAddMatchingNotification(usbPort, kIOFirstMatchNotification, IOServiceMatching("IOUSBHostDevice"), onAdd, nil, &addIt)
        let b = IOServiceAddMatchingNotification(usbPort, kIOTerminatedNotification, IOServiceMatching("IOUSBHostDevice"), onRemove, nil, &rmIt)
        if a == KERN_SUCCESS && b == KERN_SUCCESS {
            while case let o = IOIteratorNext(addIt), o != 0 { if !quiet { log("usb = \(usbDesc(o))") }; IOObjectRelease(o) }   // baseline
            while case let o = IOIteratorNext(rmIt), o != 0 { IOObjectRelease(o) }
            ready.append("usb"); keep.append(usbPort)
        } else { failed.append("usb(add=\(a) remove=\(b))") }
    } else { failed.append("usb(port)") }

    // 4. Power source / adapter changes.
    if quiet {} else if let src = IOPSNotificationCreateRunLoopSource({ _ in log("power \(powerSummary())") }, nil)?.takeRetainedValue() {
        CFRunLoopAddSource(CFRunLoopGetMain(), src, .defaultMode); ready.append("power")
    } else { failed.append("power") }

    // 5. Displays (callback runs on the main thread for this process; hop anyway).
    let cg = quiet ? .success : CGDisplayRegisterReconfigurationCallback({ id, flags, _ in
        if flags.contains(.beginConfigurationFlag) { return }
        let t = Stamp()
        var f: [String] = []
        if flags.contains(.addFlag) { f.append("added") }
        if flags.contains(.removeFlag) { f.append("removed") }
        if flags.contains(.enabledFlag) { f.append("enabled") }
        if flags.contains(.disabledFlag) { f.append("disabled") }
        if flags.contains(.setMainFlag) { f.append("main") }
        if flags.contains(.setModeFlag) { f.append("mode") }
        guard !f.isEmpty else { return }
        let builtin = CGDisplayIsBuiltin(id) != 0
        DispatchQueue.main.async { log("display \(id) builtin=\(builtin) \(f.joined(separator: ","))", at: t) }
    }, nil)
    if quiet {} else if cg == .success { ready.append("display") } else { failed.append("display(\(cg.rawValue))") }

    // Orderly shutdown via dispatch sources (no work in a raw signal handler).
    for sig in [SIGINT, SIGTERM] {
        signal(sig, SIG_IGN)
        let s = DispatchSource.makeSignalSource(signal: sig, queue: .main)
        s.setEventHandler {
            if heldID != 0 { log("ACT release on exit rc=\(hex(IOPMAssertionRelease(heldID)))", important: true) }
            log("==== kvm stop ====", important: true)
            try? logHandle?.close()
            exit(0)
        }
        s.resume(); keep.append(s)
    }

    snapshot("start", at: Stamp())
    log("READY \(ready.joined(separator: ","))" + (failed.isEmpty ? "" : "  FAILED \(failed.joined(separator: ","))"), important: true)
    if act && (failed.contains { $0.hasPrefix("pm") || $0.hasPrefix("usb") }) {
        // launchd (KeepAlive) restarts us; wait first so a persistent failure (e.g. the private
        // SPI changed in a macOS update) costs a few log lines an hour, not a respawn loop.
        // Keep the run loop going meanwhile so signals and any registered PM events are still
        // serviced (an unacknowledged PM event would delay system sleep); just never act.
        let backoff = quiet ? 300.0 : 0
        log("wake needs pm and usb observers; exiting\(backoff > 0 ? " in \(Int(backoff)) s" : "")", important: true)
        if backoff == 0 { exit(1) }
        act = false
        DispatchQueue.main.asyncAfter(deadline: .now() + backoff) { exit(1) }
    }
    withExtendedLifetime((conn, notifier, keep)) { CFRunLoopRun() }
    exit(0)
}

// MARK: - main

let args = Array(CommandLine.arguments.dropFirst())
switch (args.first, args.count) {
case ("status", 1): cmdStatus()
case ("switch", 2): cmdSwitch(args[1])
case ("record", 1): cmdRecord()
case ("record", 2) where args[1] == "--act": act = true; cmdRecord()
case ("wake", 1): act = true; quiet = true; cmdRecord()
default: die("usage: kvm status | kvm switch 1|2|toggle | kvm wake | kvm record [--act]", 64)  // 64 = EX_USAGE
}
