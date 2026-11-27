import SwiftUI
import AppKit
import Combine
import IOKit.pwr_mgt
import IOKit.ps
import ServiceManagement
import UserNotifications

// MARK: - Models

enum SleepBehavior: String, CaseIterable, Identifiable {
    case sleep, stayAwake
    var id: Self { self }
    /// "Allow Sleep" makes clear the rule doesn't force sleep — it just doesn't prevent it.
    var title: String { self == .sleep ? "Allow Sleep" : "Stay Awake" }
}

/// What will actually happen right now, and which setting decided it.
struct SleepOutcome: Equatable {
    var staysAwake: Bool
    var reason: String
    var detail: String?
}

enum PowerSource: String {
    case adapter = "ac", battery

    var title: String { self == .adapter ? "Power Adapter" : "Battery" }
    var icon: String { self == .adapter ? "powerplug.fill" : "battery.75percent" }
}

struct PowerRule: Equatable {
    var idle: SleepBehavior
    var idleDuration: AwakeDuration = .indefinite
    var lidClosed: SleepBehavior
    var lidDuration: AwakeDuration = .indefinite
}

enum AwakeDuration: Int, CaseIterable, Identifiable {
    case indefinite = 0
    case thirtyMinutes = 1800
    case oneHour = 3600
    case twoHours = 7200
    case fourHours = 14400
    case eightHours = 28800

    var id: Self { self }
    var seconds: Int? { rawValue == 0 ? nil : rawValue }

    var title: String {
        switch self {
        case .indefinite: return "Indefinitely"
        case .thirtyMinutes: return "30 Minutes"
        case .oneHour: return "1 Hour"
        case .twoHours: return "2 Hours"
        case .fourHours: return "4 Hours"
        case .eightHours: return "8 Hours"
        }
    }
}

enum TimerAction: String, CaseIterable, Identifiable {
    case sleep, restart, shutdown
    var id: Self { self }

    var title: String {
        switch self {
        case .sleep: return "Sleep"
        case .restart: return "Restart"
        case .shutdown: return "Shut Down"
        }
    }

    var icon: String {
        switch self {
        case .sleep: return "moon.fill"
        case .restart: return "arrow.clockwise"
        case .shutdown: return "power"
        }
    }

    var sentenceVerb: String {
        switch self {
        case .sleep: return "go to sleep"
        case .restart: return "restart"
        case .shutdown: return "shut down"
        }
    }
}

// MARK: - Formatting

enum Format {
    static func clock(_ totalSeconds: Int) -> String {
        let s = max(0, totalSeconds)
        let h = s / 3600, m = (s % 3600) / 60, sec = s % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, sec) : String(format: "%d:%02d", m, sec)
    }

    static func minutes(_ minutes: Int) -> String {
        let h = minutes / 60, m = minutes % 60
        switch (h, m) {
        case (0, _): return "\(m) Minutes"
        case (1, 0): return "1 Hour"
        case (_, 0): return "\(h) Hours"
        default: return "\(h) hr \(m) min"
        }
    }

    static func time(_ date: Date) -> String {
        date.formatted(date: .omitted, time: .shortened)
    }
}

// MARK: - System readers (fast, synchronous)

enum SystemReader {
    struct Power {
        var source: PowerSource
        var batteryLevel: Int?
        var hasBattery: Bool
    }

    static func power() -> Power {
        guard let snapshot = IOPSCopyPowerSourcesInfo()?.takeRetainedValue() else {
            return Power(source: .adapter, batteryLevel: nil, hasBattery: false)
        }
        let providing = IOPSGetProvidingPowerSourceType(snapshot)?.takeUnretainedValue() as String?
        var level: Int?
        var hasBattery = false
        let list = IOPSCopyPowerSourcesList(snapshot)?.takeRetainedValue() as? [CFTypeRef] ?? []
        for item in list {
            guard let info = IOPSGetPowerSourceDescription(snapshot, item)?.takeUnretainedValue() as? [String: Any],
                  info["Type"] as? String == "InternalBattery" else { continue }
            hasBattery = true
            if let current = info["Current Capacity"] as? Int, let max = info["Max Capacity"] as? Int, max > 0 {
                level = Int((Double(current) / Double(max) * 100).rounded())
            }
        }
        let source: PowerSource = (providing == "Battery Power") ? .battery : .adapter
        return Power(source: source, batteryLevel: level, hasBattery: hasBattery)
    }

    /// `SleepDisabled` is only listed in `pmset -g` under "System-wide power settings".
    static func sleepDisabled() -> Bool {
        let output = Shell.capture("/usr/bin/pmset", ["-g"]).output
        for line in output.components(separatedBy: .newlines) {
            let parts = line.split(whereSeparator: \.isWhitespace)
            if parts.count >= 2, parts[0] == "SleepDisabled" { return parts[1] == "1" }
        }
        return false
    }
}

// MARK: - Shell

enum Shell {
    struct Result { var status: Int32; var output: String; var error: String }

    static func run(_ path: String, _ args: [String]) {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: path)
        proc.arguments = args
        try? proc.run()
    }

    @discardableResult
    static func capture(_ path: String, _ args: [String]) -> Result {
        let proc = Process()
        let out = Pipe(), err = Pipe()
        proc.executableURL = URL(fileURLWithPath: path)
        proc.arguments = args
        proc.standardOutput = out
        proc.standardError = err
        do { try proc.run() } catch { return Result(status: -1, output: "", error: error.localizedDescription) }
        let outData = out.fileHandleForReading.readDataToEndOfFile()
        let errData = err.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        return Result(status: proc.terminationStatus,
                      output: String(decoding: outData, as: UTF8.self),
                      error: String(decoding: errData, as: UTF8.self))
    }

    static func admin(_ command: String) -> Result {
        let escaped = command.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        return capture("/usr/bin/osascript", ["-e", "do shell script \"\(escaped)\" with administrator privileges"])
    }
}

// MARK: - Power Manager

@MainActor
final class PowerManager: ObservableObject {
    nonisolated static let helperPath = "/etc/sudoers.d/caffeinate-plus"
    private let defaults = UserDefaults.standard

    // Settings
    @Published var awakeDuration: AwakeDuration {
        didSet {
            defaults.set(awakeDuration.rawValue, forKey: "awakeDuration")
            if isAwakeActive { awakeEndDate = awakeDuration.seconds.map { Date().addingTimeInterval(TimeInterval($0)) } }
        }
    }
    @Published var allowDisplaySleep: Bool {
        didSet { defaults.set(allowDisplaySleep, forKey: "allowDisplaySleep"); reconcile() }
    }
    @Published private(set) var awakeIncludesLid: Bool {
        didSet { defaults.set(awakeIncludesLid, forKey: "awakeIncludesLid"); reconcile() }
    }
    @Published var lowBatteryGuard: Bool {
        didSet { defaults.set(lowBatteryGuard, forKey: "lowBatteryGuard"); reconcile() }
    }
    @Published var lowBatteryThreshold: Int {
        didSet { defaults.set(lowBatteryThreshold, forKey: "lowBatteryThreshold"); reconcile() }
    }
    @Published var showCountdownInMenuBar: Bool {
        didSet { defaults.set(showCountdownInMenuBar, forKey: "showCountdownInMenuBar") }
    }
    @Published private(set) var adapterRule: PowerRule { didSet { save(adapterRule, .adapter); reconcile() } }
    @Published private(set) var batteryRule: PowerRule { didSet { save(batteryRule, .battery); reconcile() } }

    // Live state
    @Published private(set) var source: PowerSource
    @Published private(set) var batteryLevel: Int?
    let hasBattery: Bool
    @Published private(set) var sleepDisabled: Bool
    @Published private(set) var helperInstalled: Bool
    @Published private(set) var isChangingLid = false
    @Published private(set) var isAwakeActive = false
    @Published private(set) var awakeEndDate: Date?
    @Published private(set) var ruleEndDates: [String: Date] = [:]
    @Published private(set) var timerAction: TimerAction?
    @Published private(set) var timerEndDate: Date?
    @Published private(set) var launchAtLogin: Bool
    @Published private(set) var statusMessage: String?
    @Published private(set) var now = Date()

    private var timerStartDate: Date?
    private var didSendWarning = false
    private var assertionIDs: [IOPMAssertionID] = []
    private var assertionKey: String?
    private var tickCancellable: AnyCancellable?
    private var statusClearTask: Task<Void, Never>?
    private var observers: [NSObjectProtocol] = []

    init() {
        // Read everything synchronously so the first frame is already final (no layout jump on open).
        let d = UserDefaults.standard
        awakeDuration = AwakeDuration(rawValue: d.object(forKey: "awakeDuration") as? Int ?? 7200) ?? .twoHours
        allowDisplaySleep = d.object(forKey: "allowDisplaySleep") as? Bool ?? true
        awakeIncludesLid = d.bool(forKey: "awakeIncludesLid")
        lowBatteryGuard = d.object(forKey: "lowBatteryGuard") as? Bool ?? true
        lowBatteryThreshold = d.object(forKey: "lowBatteryThreshold") as? Int ?? 20
        showCountdownInMenuBar = d.object(forKey: "showCountdownInMenuBar") as? Bool ?? true
        adapterRule = Self.loadRule(.adapter, defaults: d)
        batteryRule = Self.loadRule(.battery, defaults: d)

        let power = SystemReader.power()
        source = power.source
        batteryLevel = power.batteryLevel
        hasBattery = power.hasBattery
        sleepDisabled = SystemReader.sleepDisabled()
        helperInstalled = FileManager.default.fileExists(atPath: Self.helperPath)
        launchAtLogin = SMAppService.mainApp.status == .enabled

        let ws = NSWorkspace.shared.notificationCenter
        observers.append(ws.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.handleWake() }
        })
        observers.append(NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.restoreOnQuit() }
        })

        tickCancellable = Timer.publish(every: 1, tolerance: 0.2, on: .main, in: .common)
            .autoconnect()
            .sink { [weak self] date in self?.tick(date) }

        armRuleTimer(source: .adapter, kind: "idle", behavior: adapterRule.idle, duration: adapterRule.idleDuration)
        armRuleTimer(source: .adapter, kind: "lid", behavior: adapterRule.lidClosed, duration: adapterRule.lidDuration)
        armRuleTimer(source: .battery, kind: "idle", behavior: batteryRule.idle, duration: batteryRule.idleDuration)
        armRuleTimer(source: .battery, kind: "lid", behavior: batteryRule.lidClosed, duration: batteryRule.lidDuration)

        reconcile()

        if !helperInstalled {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
                self?.promptFullPermissionOnLaunch()
            }
        }
    }

    // MARK: Rules

    func rule(for source: PowerSource) -> PowerRule {
        source == .adapter ? adapterRule : batteryRule
    }

    var activeRule: PowerRule { hasBattery ? rule(for: source) : adapterRule }

    var batteryGuardActive: Bool {
        lowBatteryGuard && source == .battery && (batteryLevel ?? 100) <= lowBatteryThreshold
    }

    var wantsIdleAwake: Bool {
        !batteryGuardActive && (isAwakeActive || activeRule.idle == .stayAwake)
    }

    var wantsLidAwake: Bool {
        !batteryGuardActive && (activeRule.lidClosed == .stayAwake || (isAwakeActive && awakeIncludesLid))
    }

    // MARK: Effective outcome (precedence: low battery → Keep Awake → rule for current power source)

    private var activeSource: PowerSource { hasBattery ? source : .adapter }

    var idleOutcome: SleepOutcome {
        if batteryGuardActive {
            return SleepOutcome(staysAwake: false, reason: "low battery (≤ \(lowBatteryThreshold)%)", detail: nil)
        }
        if isAwakeActive {
            return SleepOutcome(staysAwake: true, reason: "Keep Awake", detail: awakeRemaining.map(Format.clock))
        }
        let awake = activeRule.idle == .stayAwake
        return SleepOutcome(staysAwake: awake, reason: "\(activeSource.title) rule",
                            detail: awake ? ruleRemaining(for: activeSource, kind: "idle").map(Format.clock) : nil)
    }

    var lidOutcome: SleepOutcome {
        if batteryGuardActive {
            return SleepOutcome(staysAwake: false, reason: "low battery (≤ \(lowBatteryThreshold)%)", detail: nil)
        }
        let viaKeepAwake = isAwakeActive && awakeIncludesLid
        let viaRule = activeRule.lidClosed == .stayAwake
        if (viaKeepAwake || viaRule) && !helperInstalled {
            return SleepOutcome(staysAwake: false, reason: "missing permission", detail: nil)
        }
        if viaKeepAwake {
            return SleepOutcome(staysAwake: true, reason: "Keep Awake", detail: awakeRemaining.map(Format.clock))
        }
        return SleepOutcome(staysAwake: viaRule, reason: "\(activeSource.title) rule",
                            detail: viaRule ? ruleRemaining(for: activeSource, kind: "lid").map(Format.clock) : nil)
    }

    func setIdleRule(_ behavior: SleepBehavior, for source: PowerSource) {
        if source == .adapter {
            adapterRule.idle = behavior
            armRuleTimer(source: source, kind: "idle", behavior: behavior, duration: adapterRule.idleDuration)
        } else {
            batteryRule.idle = behavior
            armRuleTimer(source: source, kind: "idle", behavior: behavior, duration: batteryRule.idleDuration)
        }
    }

    func setIdleDuration(_ duration: AwakeDuration, for source: PowerSource) {
        if source == .adapter {
            adapterRule.idleDuration = duration
            armRuleTimer(source: source, kind: "idle", behavior: adapterRule.idle, duration: duration)
        } else {
            batteryRule.idleDuration = duration
            armRuleTimer(source: source, kind: "idle", behavior: batteryRule.idle, duration: duration)
        }
    }

    func setLidRule(_ behavior: SleepBehavior, for source: PowerSource) {
        requireLidPermission(if: behavior == .stayAwake) { [weak self] in
            guard let self else { return }
            if source == .adapter {
                self.adapterRule.lidClosed = behavior
                self.armRuleTimer(source: source, kind: "lid", behavior: behavior, duration: self.adapterRule.lidDuration)
            } else {
                self.batteryRule.lidClosed = behavior
                self.armRuleTimer(source: source, kind: "lid", behavior: behavior, duration: self.batteryRule.lidDuration)
            }
        }
    }

    func setLidDuration(_ duration: AwakeDuration, for source: PowerSource) {
        if source == .adapter {
            adapterRule.lidDuration = duration
            armRuleTimer(source: source, kind: "lid", behavior: adapterRule.lidClosed, duration: duration)
        } else {
            batteryRule.lidDuration = duration
            armRuleTimer(source: source, kind: "lid", behavior: batteryRule.lidClosed, duration: duration)
        }
    }

    private func armRuleTimer(source: PowerSource, kind: String, behavior: SleepBehavior, duration: AwakeDuration) {
        let key = "\(source.rawValue).\(kind)"
        if behavior == .stayAwake, let secs = duration.seconds {
            ruleEndDates[key] = Date().addingTimeInterval(TimeInterval(secs))
        } else {
            ruleEndDates.removeValue(forKey: key)
        }
    }

    func ruleRemaining(for source: PowerSource, kind: String) -> Int? {
        guard let end = ruleEndDates["\(source.rawValue).\(kind)"] else { return nil }
        return max(0, Int(end.timeIntervalSince(now).rounded(.up)))
    }

    func setAwakeIncludesLid(_ on: Bool) {
        requireLidPermission(if: on) { [weak self] in self?.awakeIncludesLid = on }
    }

    /// Applies power assertions and the lid setting so the system matches the rules.
    private func reconcile() {
        // Idle sleep: IOKit assertions (no admin needed, released automatically if the app quits).
        let key: String? = wantsIdleAwake ? (allowDisplaySleep ? "system" : "system+display") : nil
        if key != assertionKey {
            releaseAssertions()
            if key != nil {
                var types = ["PreventUserIdleSystemSleep"]
                if !allowDisplaySleep { types.append("PreventUserIdleDisplaySleep") }
                for type in types {
                    var id = IOPMAssertionID(0)
                    if IOPMAssertionCreateWithName(type as CFString, IOPMAssertionLevel(kIOPMAssertionLevelOn),
                                                   "Caffeinate+" as CFString, &id) == kIOReturnSuccess {
                        assertionIDs.append(id)
                    }
                }
            }
            assertionKey = key
        }

        // Lid closed: `pmset disablesleep` (via the password-free helper).
        if helperInstalled, !isChangingLid, wantsLidAwake != sleepDisabled {
            applyLid(wantsLidAwake)
        }
    }

    private func releaseAssertions() {
        assertionIDs.forEach { IOPMAssertionRelease($0) }
        assertionIDs.removeAll()
    }

    private func applyLid(_ disabled: Bool, then completion: (@MainActor () -> Void)? = nil) {
        isChangingLid = true
        Task.detached {
            Shell.capture("/usr/bin/sudo", ["-n", "/usr/bin/pmset", "-a", "disablesleep", disabled ? "1" : "0"])
            let actual = SystemReader.sleepDisabled()
            await MainActor.run {
                self.sleepDisabled = actual
                self.isChangingLid = false
                if actual != disabled { self.setStatus("Couldn't change lid sleep — check Settings → Permissions") }
                completion?()
            }
        }
    }

    // MARK: Lid permission (sudoers helper)

    func promptFullPermissionOnLaunch() {
        guard !helperInstalled else { return }
        NSApp.activate()
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Grant Full Power Permission"
        alert.informativeText = """
        Caffeinate+ needs one-time administrator permission to control lid-closed sleep and scheduled Sleep / Restart / Shut Down without asking for your password again.

        You can remove this permission anytime in Settings.
        """
        alert.addButton(withTitle: "Grant Full Access…")
        alert.addButton(withTitle: "Not Now")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        installHelper()
    }

    private func requireLidPermission(if needed: Bool, then action: @escaping @MainActor () -> Void) {
        guard needed, !helperInstalled else { action(); return }
        NSApp.activate()
        let alert = NSAlert()
        alert.messageText = "Grant Full Power Permission?"
        alert.informativeText = """
        To keep your Mac awake with the lid closed and run scheduled power actions without repeated prompts, Caffeinate+ needs one-time administrator permission.

        You can remove this permission anytime in Settings.
        """
        alert.addButton(withTitle: "Grant…")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        installHelper { ok in if ok { action() } }
    }

    func installHelper(completion: (@MainActor (Bool) -> Void)? = nil) {
        let user = NSUserName()
        let rule = "\(user) ALL=(root) NOPASSWD: /usr/bin/pmset -a disablesleep 0, /usr/bin/pmset -a disablesleep 1, /usr/bin/pmset sleepnow, /sbin/shutdown -h now, /sbin/shutdown -r now\n"
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("caffeinate-plus.sudoers")
        do { try rule.write(to: tmp, atomically: true, encoding: .utf8) } catch {
            setStatus("Couldn't prepare permission file"); completion?(false); return
        }
        let path = tmp.path
        Task.detached {
            let result = Shell.admin("/usr/sbin/visudo -cf '\(path)' && /usr/bin/install -m 0440 -o root -g wheel '\(path)' \(Self.helperPath)")
            try? FileManager.default.removeItem(atPath: path)
            await MainActor.run {
                self.helperInstalled = FileManager.default.fileExists(atPath: Self.helperPath)
                if self.helperInstalled {
                    self.setStatus("Full power permission granted")
                } else {
                    self.setStatus(result.error.contains("-128") ? "Cancelled" : "Couldn't grant full permission")
                }
                completion?(self.helperInstalled)
                self.reconcile()
            }
        }
    }

    func removeHelper() {
        adapterRule.lidClosed = .sleep
        batteryRule.lidClosed = .sleep
        awakeIncludesLid = false
        Task.detached {
            let result = Shell.admin("/usr/bin/pmset -a disablesleep 0; /bin/rm -f \(Self.helperPath)")
            let disabled = SystemReader.sleepDisabled()
            await MainActor.run {
                self.helperInstalled = FileManager.default.fileExists(atPath: Self.helperPath)
                self.sleepDisabled = disabled
                self.setStatus(self.helperInstalled
                               ? (result.error.contains("-128") ? "Cancelled" : "Couldn't remove permission")
                               : "Full power permission removed")
            }
        }
    }

    /// For when sleep was disabled outside Caffeinate+ or restoring normal sleep.
    func restoreSystemSleep() {
        Task.detached { [helperInstalled] in
            let result = helperInstalled
                ? Shell.capture("/usr/bin/sudo", ["-n", "/usr/bin/pmset", "-a", "disablesleep", "0"])
                : Shell.admin("/usr/bin/pmset -a disablesleep 0")
            let disabled = SystemReader.sleepDisabled()
            await MainActor.run {
                self.sleepDisabled = disabled
                if !disabled { self.setStatus("Normal sleep restored") }
                else if result.error.contains("-128") { self.setStatus("Cancelled") }
            }
        }
    }

    private func restoreOnQuit() {
        releaseAssertions()
        if helperInstalled && sleepDisabled {
            Shell.capture("/usr/bin/sudo", ["-n", "/usr/bin/pmset", "-a", "disablesleep", "0"])
        }
    }

    // MARK: Keep Awake

    func setAwake(_ on: Bool) {
        if on && awakeIncludesLid && !helperInstalled {
            // Permission was removed; fall back to idle-only.
            awakeIncludesLid = false
        }
        isAwakeActive = on
        awakeEndDate = on ? awakeDuration.seconds.map { Date().addingTimeInterval(TimeInterval($0)) } : nil
        now = Date()
        reconcile()
        if on {
            setStatus(awakeEndDate.map { "Staying awake until \(Format.time($0))" } ?? "Staying awake indefinitely")
        } else {
            setStatus("Keep Awake turned off")
        }
    }

    var awakeRemaining: Int? {
        awakeEndDate.map { max(0, Int($0.timeIntervalSince(now).rounded(.up))) }
    }

    // MARK: Timer

    var timerRemaining: Int {
        timerEndDate.map { max(0, Int($0.timeIntervalSince(now).rounded(.up))) } ?? 0
    }

    func startTimer(_ action: TimerAction, minutes: Int) {
        let start = Date()
        timerStartDate = start
        timerEndDate = start.addingTimeInterval(TimeInterval(minutes * 60))
        timerAction = action
        didSendWarning = false
        now = start
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
        setStatus("\(action.title) at \(Format.time(timerEndDate!))")
    }

    func cancelTimer() {
        guard let action = timerAction else { return }
        clearTimer()
        setStatus("\(action.title) cancelled")
    }

    private func clearTimer() {
        timerStartDate = nil
        timerEndDate = nil
        timerAction = nil
        didSendWarning = false
    }

    private func perform(_ action: TimerAction) {
        switch action {
        case .sleep:
            if sleepDisabled && helperInstalled {
                applyLid(false) {
                    Shell.run("/usr/bin/sudo", ["-n", "/usr/bin/pmset", "sleepnow"])
                }
            } else if helperInstalled {
                Shell.run("/usr/bin/sudo", ["-n", "/usr/bin/pmset", "sleepnow"])
            } else {
                Shell.run("/usr/bin/pmset", ["sleepnow"])
            }
        case .restart:
            if helperInstalled {
                Task.detached {
                    let r = Shell.capture("/usr/bin/sudo", ["-n", "/sbin/shutdown", "-r", "now"])
                    if r.status != 0 { await MainActor.run { self.runSystemEvents("restart") } }
                }
            } else {
                runSystemEvents("restart")
            }
        case .shutdown:
            if helperInstalled {
                Task.detached {
                    let r = Shell.capture("/usr/bin/sudo", ["-n", "/sbin/shutdown", "-h", "now"])
                    if r.status != 0 { await MainActor.run { self.runSystemEvents("shut down") } }
                }
            } else {
                runSystemEvents("shut down")
            }
        }
    }

    private func runSystemEvents(_ command: String) {
        Task.detached {
            let result = Shell.capture("/usr/bin/osascript", ["-e", "tell application \"System Events\" to \(command)"])
            if result.status != 0 {
                await MainActor.run {
                    self.setStatus("Couldn't \(command) — allow Caffeinate+ in Privacy & Security → Automation", sticky: true)
                }
            }
        }
    }

    // MARK: Tick & wake

    private func tick(_ date: Date) {
        now = date
        let second = Int(date.timeIntervalSince1970)

        if let end = timerEndDate, let action = timerAction {
            let remaining = end.timeIntervalSince(date)
            if remaining <= 60, !didSendWarning, end.timeIntervalSince(timerStartDate ?? end) > 90 {
                didSendWarning = true
                let content = UNMutableNotificationContent()
                content.title = "\(action.title) in 1 Minute"
                content.body = "Your Mac will \(action.sentenceVerb) in 1 minute. Open Caffeinate+ to cancel."
                content.sound = .default
                UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "CaffeinatePlus.warning", content: content, trigger: nil))
            }
            if remaining <= 0 {
                clearTimer()
                perform(action)
            }
        }

        if let end = awakeEndDate, date >= end {
            setAwake(false)
            setStatus("Keep Awake ended")
        }

        for (key, end) in ruleEndDates where date >= end {
            ruleEndDates.removeValue(forKey: key)
            switch key {
            case "ac.idle":
                adapterRule.idle = .sleep
                setStatus("Power Adapter idle stay-awake ended")
            case "ac.lid":
                adapterRule.lidClosed = .sleep
                setStatus("Power Adapter lid stay-awake ended")
            case "battery.idle":
                batteryRule.idle = .sleep
                setStatus("Battery idle stay-awake ended")
            case "battery.lid":
                batteryRule.lidClosed = .sleep
                setStatus("Battery lid stay-awake ended")
            default:
                break
            }
        }

        // Power source / battery: cheap IOKit read every 3 s.
        if second % 3 == 0 {
            let power = SystemReader.power()
            if power.source != source || power.batteryLevel != batteryLevel {
                let changedSource = power.source != source
                source = power.source
                batteryLevel = power.batteryLevel
                if changedSource { setStatus("Now on \(source.title.lowercased())") }
                reconcile()
            }
        }

        // Resync the lid setting in case it was changed elsewhere.
        if second % 15 == 0, !isChangingLid {
            Task.detached(priority: .utility) {
                let disabled = SystemReader.sleepDisabled()
                await MainActor.run {
                    if disabled != self.sleepDisabled { self.sleepDisabled = disabled; self.reconcile() }
                    self.launchAtLogin = SMAppService.mainApp.status == .enabled
                }
            }
        }
    }

    private func handleWake() {
        now = Date()
        if let end = timerEndDate, let action = timerAction, now.timeIntervalSince(end) > 5 {
            clearTimer()
            setStatus("\(action.title) skipped — your Mac was asleep")
        }
        reconcile()

        if !helperInstalled {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
                self?.promptFullPermissionOnLaunch()
            }
        }
    }

    // MARK: Launch at login

    func setLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            setStatus("Couldn't update login item")
        }
        launchAtLogin = SMAppService.mainApp.status == .enabled
    }

    // MARK: Status

    var summary: String {
        if !helperInstalled { return "Full permission required — click Grant above" }
        if batteryGuardActive { return "Battery low — sleeping normally" }
        switch (wantsIdleAwake, wantsLidAwake) {
        case (true, true): return "Staying awake, even with the lid closed"
        case (true, false): return "Staying awake · sleeps when lid is closed"
        case (false, true): return "Stays awake when lid is closed"
        case (false, false): return "Sleeping normally"
        }
    }

    var isKeepingAwake: Bool { wantsIdleAwake || wantsLidAwake }

    var menuBarIcon: String {
        if !helperInstalled { return "exclamationmark.triangle.fill" }
        if timerAction != nil { return "timer" }
        return isKeepingAwake ? "cup.and.saucer.fill" : "cup.and.saucer"
    }

    var menuBarTitle: String? {
        guard showCountdownInMenuBar else { return nil }
        if timerAction != nil { return Format.clock(timerRemaining) }
        if let rem = awakeRemaining { return Format.clock(rem) }
        let activeSource: PowerSource = hasBattery ? source : .adapter
        let soonest = [ruleRemaining(for: activeSource, kind: "idle"),
                       ruleRemaining(for: activeSource, kind: "lid")].compactMap { $0 }.min()
        return soonest.map(Format.clock)
    }

    private func setStatus(_ message: String, sticky: Bool = false) {
        statusMessage = message
        statusClearTask?.cancel()
        guard !sticky else { return }
        statusClearTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled else { return }
            self?.statusMessage = nil
        }
    }

    func quit() {
        NSApp.terminate(nil)
    }

    // MARK: Persistence

    private func save(_ rule: PowerRule, _ source: PowerSource) {
        defaults.set(rule.idle.rawValue, forKey: "rule.\(source.rawValue).idle")
        defaults.set(rule.idleDuration.rawValue, forKey: "rule.\(source.rawValue).idleDuration")
        defaults.set(rule.lidClosed.rawValue, forKey: "rule.\(source.rawValue).lid")
        defaults.set(rule.lidDuration.rawValue, forKey: "rule.\(source.rawValue).lidDuration")
    }

    private static func loadRule(_ source: PowerSource, defaults: UserDefaults) -> PowerRule {
        func value(_ key: String) -> SleepBehavior {
            SleepBehavior(rawValue: defaults.string(forKey: "rule.\(source.rawValue).\(key)") ?? "") ?? .sleep
        }
        func duration(_ key: String) -> AwakeDuration {
            guard let raw = defaults.object(forKey: "rule.\(source.rawValue).\(key)") as? Int,
                  let dur = AwakeDuration(rawValue: raw) else { return .indefinite }
            return dur
        }
        return PowerRule(
            idle: value("idle"),
            idleDuration: duration("idleDuration"),
            lidClosed: value("lid"),
            lidDuration: duration("lidDuration")
        )
    }
}

// MARK: - UI building blocks

struct Card<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 8) { content }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.primary.opacity(0.05)))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Color.primary.opacity(0.07), lineWidth: 0.5))
    }
}

struct IconBadge: View {
    let systemName: String
    var active: Bool
    var color: Color = .accentColor

    var body: some View {
        Image(systemName: systemName)
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(active ? Color.white : Color.primary)
            .frame(width: 26, height: 26)
            .background(Circle().fill(active ? color : Color.primary.opacity(0.1)))
    }
}

/// "When idle  →  [Sleep ▾]" — a single rule line.
struct RuleRow: View {
    let label: String
    let value: SleepBehavior
    let onChange: (SleepBehavior) -> Void

    var body: some View {
        HStack(spacing: 6) {
            Text(label)
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
            Spacer(minLength: 4)
            Image(systemName: "arrow.right")
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(.tertiary)
            Picker(label, selection: Binding(get: { value }, set: onChange)) {
                ForEach(SleepBehavior.allCases) { Text($0.title).tag($0) }
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .controlSize(.small)
            .frame(width: 108)
        }
    }
}

/// "  ↳ For [· 1:59:58]   [2 Hours ▾]" — rule duration picker enabled when Stay Awake is selected.
struct RuleDurationRow: View {
    let enabled: Bool
    let value: AwakeDuration
    let remaining: Int?
    let onChange: (AwakeDuration) -> Void

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "arrow.turn.down.right")
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(.tertiary)
            Text(enabled && remaining != nil ? "For · \(Format.clock(remaining!))" : "For")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .monospacedDigit()
                .lineLimit(1)
            Spacer(minLength: 4)
            Picker("For", selection: Binding(get: { value }, set: onChange)) {
                ForEach(AwakeDuration.allCases) { Text($0.title).tag($0) }
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .controlSize(.small)
            .frame(width: 108)
        }
        .padding(.leading, 10)
        .disabled(!enabled)
        .opacity(enabled ? 1.0 : 0.42)
    }
}

// MARK: - Menu bar panel

struct ContentView: View {
    @ObservedObject var manager: PowerManager
    @State private var showingSettings = false

    private let pickerWidth: CGFloat = 108

    private var version: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "—"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            header
            if !manager.helperInstalled {
                permissionWarningCard
            }
            if showingSettings {
                settingsBody
            } else {
                rightNowCard
                keepAwakeCard
                sectionLabel("Rules", hint: "Used when Keep Awake is off")
                rulesCard
                timerCard
            }
            footer
        }
        .padding(12)
        .frame(width: 310)
    }

    private var permissionWarningCard: some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 15))
                .foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 2) {
                Text("Full Permission Required")
                    .font(.system(size: 12, weight: .semibold))
                Text("Grant one-time access so Caffeinate+ never asks for your password again.")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 4)
            Button("Grant…") { manager.installHelper() }
                .controlSize(.small)
                .buttonStyle(.borderedProminent)
                .tint(.orange)
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color.orange.opacity(0.12))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(Color.orange.opacity(0.45), lineWidth: 1)
                )
        )
    }

    private func sectionLabel(_ text: String, hint: String? = nil) -> some View {
        HStack(spacing: 6) {
            Text(text)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)
            if let hint {
                Text(hint)
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(.leading, 4)
        .padding(.bottom, -4)
    }

    // MARK: Right Now

    private var rightNowCard: some View {
        Card {
            HStack(spacing: 6) {
                Text("Right Now")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Label("On \(manager.hasBattery ? manager.source.title : PowerSource.adapter.title)",
                      systemImage: manager.hasBattery ? manager.source.icon : PowerSource.adapter.icon)
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
            }
            outcomeRow(icon: "moon.zzz", label: "When idle", outcome: manager.idleOutcome)
            outcomeRow(icon: "laptopcomputer", label: "Lid closed", outcome: manager.lidOutcome)
        }
    }

    private func outcomeRow(icon: String, label: String, outcome: SleepOutcome) -> some View {
        HStack(spacing: 8) {
            Image(systemName: icon)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .frame(width: 16)
            VStack(alignment: .leading, spacing: 0) {
                Text(label)
                    .font(.system(size: 12))
                Text("by " + outcome.reason + (outcome.detail.map { " · \($0)" } ?? ""))
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .lineLimit(1)
            }
            Spacer(minLength: 6)
            Text(outcome.staysAwake ? "Stays Awake" : "Sleeps")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(outcome.staysAwake ? Color.green : Color.primary)
                .padding(.horizontal, 7)
                .padding(.vertical, 2)
                .background(Capsule().fill(outcome.staysAwake ? Color.green.opacity(0.16) : Color.primary.opacity(0.08)))
                .frame(width: 84, alignment: .trailing)
        }
    }

    // MARK: Header

    private var header: some View {
        HStack {
            if showingSettings {
                Button {
                    showingSettings = false
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 11, weight: .semibold))
                        Text("Settings")
                            .font(.system(size: 13, weight: .bold))
                    }
                }
                .buttonStyle(.borderless)
            } else {
                Text("Caffeinate+")
                    .font(.system(size: 13, weight: .bold))
            }
            Spacer()
            Button {
                showingSettings.toggle()
            } label: {
                Image(systemName: showingSettings ? "xmark.circle.fill" : "gearshape")
                    .font(.system(size: 13))
                    .foregroundStyle(showingSettings ? .secondary : .primary)
            }
            .buttonStyle(.borderless)
            .keyboardShortcut(",")
            .help(showingSettings ? "Back" : "Settings")
        }
        .padding(.horizontal, 4)
    }

    // MARK: Keep Awake

    private var keepAwakeSubtitle: String {
        guard manager.isAwakeActive else { return "Off" }
        if let end = manager.awakeEndDate, let rem = manager.awakeRemaining {
            return "Until \(Format.time(end)) · \(Format.clock(rem)) left"
        }
        return "On indefinitely"
    }

    private var keepAwakeCard: some View {
        Card {
            HStack(spacing: 10) {
                IconBadge(systemName: "cup.and.saucer.fill", active: manager.isAwakeActive, color: .brown)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Keep Awake")
                        .font(.system(size: 13, weight: .semibold))
                    Text(keepAwakeSubtitle)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                        .lineLimit(1)
                }
                Spacer()
                Toggle("Keep Awake", isOn: Binding(get: { manager.isAwakeActive }, set: { manager.setAwake($0) }))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
            }
            Divider()
            HStack(spacing: 6) {
                Text("For")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                Spacer()
                Picker("For", selection: $manager.awakeDuration) {
                    ForEach(AwakeDuration.allCases) { Text($0.title).tag($0) }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .controlSize(.small)
                .frame(width: pickerWidth)
            }
            Divider()
            HStack {
                Text("Allow display sleep")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                Spacer()
                Toggle("Allow display sleep", isOn: $manager.allowDisplaySleep)
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.mini)
            }
            HStack {
                Text("Also when lid is closed")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                Spacer()
                Toggle("Stay awake with lid closed",
                       isOn: Binding(get: { manager.awakeIncludesLid }, set: { manager.setAwakeIncludesLid($0) }))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.mini)
            }
        }
    }

    // MARK: Rules

    private var rulesCard: some View {
        Card {
            ruleGroup(.adapter)
            if manager.hasBattery {
                Divider()
                ruleGroup(.battery)
            }
            if manager.sleepDisabled && !manager.wantsLidAwake && !manager.helperInstalled {
                Divider()
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Text("Sleep is off system-wide")
                        .font(.system(size: 11))
                    Spacer()
                    Button("Restore") { manager.restoreSystemSleep() }
                        .controlSize(.small)
                }
            }
        }
    }

    private func ruleGroup(_ source: PowerSource) -> some View {
        let rule = manager.rule(for: source)
        let isCurrent = manager.source == source || !manager.hasBattery
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: source.icon)
                    .font(.system(size: 11))
                    .frame(width: 16)
                Text("On \(source.title)")
                    .font(.system(size: 12, weight: .semibold))
                if source == .battery, let level = manager.batteryLevel {
                    Text("\(level)%")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                Spacer()
                Text("Now")
                    .font(.system(size: 10, weight: .semibold))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1)
                    .background(Capsule().fill(Color.accentColor.opacity(0.18)))
                    .foregroundStyle(Color.accentColor)
                    .opacity(isCurrent ? 1 : 0)
            }
            RuleRow(label: "When idle", value: rule.idle) { manager.setIdleRule($0, for: source) }
            if rule.idle == .stayAwake {
                RuleDurationRow(
                    enabled: true,
                    value: rule.idleDuration,
                    remaining: manager.ruleRemaining(for: source, kind: "idle")
                ) { manager.setIdleDuration($0, for: source) }
            }
            RuleRow(label: "When lid is closed", value: rule.lidClosed) { manager.setLidRule($0, for: source) }
            if rule.lidClosed == .stayAwake {
                RuleDurationRow(
                    enabled: true,
                    value: rule.lidDuration,
                    remaining: manager.ruleRemaining(for: source, kind: "lid")
                ) { manager.setLidDuration($0, for: source) }
            }
        }
    }

    // MARK: Timer

    private var timerCard: some View {
        Card {
            HStack(spacing: 10) {
                IconBadge(systemName: manager.timerAction?.icon ?? "timer",
                          active: manager.timerAction != nil, color: .orange)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Timer")
                        .font(.system(size: 13, weight: .semibold))
                    Text(timerSubtitle)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                        .lineLimit(1)
                }
                Spacer()
                if manager.timerAction != nil {
                    Button("Cancel") { manager.cancelTimer() }
                        .controlSize(.small)
                        .frame(width: pickerWidth, alignment: .trailing)
                } else {
                    Menu("Start") {
                        ForEach(TimerAction.allCases) { action in
                            Menu(action.title) {
                                ForEach([15, 30, 60, 120, 240], id: \.self) { mins in
                                    Button("In \(Format.minutes(mins))") { manager.startTimer(action, minutes: mins) }
                                }
                            }
                        }
                    }
                    .menuStyle(.button)
                    .controlSize(.small)
                    .frame(width: pickerWidth)
                }
            }
        }
    }

    private var timerSubtitle: String {
        guard let action = manager.timerAction, let end = manager.timerEndDate else {
            return "Off"
        }
        return "\(action.title) at \(Format.time(end)) · \(Format.clock(manager.timerRemaining))"
    }

    // MARK: Inline Settings & About

    private var settingsBody: some View {
        VStack(alignment: .leading, spacing: 10) {
            Card {
                HStack {
                    Text("Open at login")
                        .font(.system(size: 12))
                    Spacer()
                    Toggle("Open at login", isOn: Binding(get: { manager.launchAtLogin }, set: { manager.setLaunchAtLogin($0) }))
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.mini)
                }
                Divider()
                HStack {
                    Text("Show countdown in menu bar")
                        .font(.system(size: 12))
                    Spacer()
                    Toggle("Show countdown in menu bar", isOn: $manager.showCountdownInMenuBar)
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.mini)
                }
            }

            if manager.hasBattery {
                Card {
                    HStack {
                        Text("Sleep when battery is low")
                            .font(.system(size: 12))
                        Spacer()
                        Toggle("Sleep when battery is low", isOn: $manager.lowBatteryGuard)
                            .labelsHidden()
                            .toggleStyle(.switch)
                            .controlSize(.mini)
                    }
                    HStack(spacing: 6) {
                        Text("Battery level")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Picker("Battery level", selection: $manager.lowBatteryThreshold) {
                            ForEach([10, 20, 30, 50], id: \.self) { Text("\($0)%").tag($0) }
                        }
                        .labelsHidden()
                        .pickerStyle(.menu)
                        .controlSize(.small)
                        .frame(width: pickerWidth)
                        .disabled(!manager.lowBatteryGuard)
                    }
                }
            }

            Card {
                HStack(spacing: 8) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Full power access")
                            .font(.system(size: 12, weight: .semibold))
                        Text(manager.helperInstalled ? "Granted (passwordless)" : "Not granted")
                            .font(.system(size: 10))
                            .foregroundStyle(manager.helperInstalled ? Color.secondary : Color.orange)
                    }
                    Spacer()
                    Button(manager.helperInstalled ? "Remove" : "Grant…") {
                        manager.helperInstalled ? manager.removeHelper() : manager.installHelper()
                    }
                    .controlSize(.small)
                }
                Divider()
                Button {
                    NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Battery-Settings.extension")!)
                } label: {
                    HStack {
                        Text("macOS Battery Settings…")
                            .font(.system(size: 12))
                        Spacer()
                        Image(systemName: "arrow.up.forward.square")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                }
                .buttonStyle(.plain)
            }

            Card {
                HStack {
                    Text("Caffeinate+")
                        .font(.system(size: 12, weight: .semibold))
                    Spacer()
                    Text("v\(version)")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                Text("Open-source macOS power & sleep utility")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                Divider()
                Button {
                    NSWorkspace.shared.open(URL(string: "https://github.com/atahansocial/caffeinate-plus")!)
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "link")
                            .font(.system(size: 11))
                        Text("github.com/atahansocial/caffeinate-plus")
                            .font(.system(size: 11))
                        Spacer()
                        Image(systemName: "arrow.up.forward.square")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                    .foregroundStyle(Color.accentColor)
                }
                .buttonStyle(.plain)
            }
        }
    }

    // MARK: Footer

    private var footer: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(!manager.helperInstalled ? Color.orange : (manager.isKeepingAwake ? Color.green : Color.secondary.opacity(0.5)))
                .frame(width: 6, height: 6)
            Text(manager.statusMessage ?? (manager.helperInstalled ? "Caffeinate+ \(version)" : manager.summary))
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 4)
            Button("Quit") { manager.quit() }
                .buttonStyle(.borderless)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .keyboardShortcut("q")
        }
        .padding(.horizontal, 4)
    }
}

// MARK: - App

@main
struct CaffeinatePlusApp: App {
    @StateObject private var manager = PowerManager()

    var body: some Scene {
        MenuBarExtra {
            ContentView(manager: manager)
        } label: {
            Image(systemName: manager.menuBarIcon)
            if let title = manager.menuBarTitle {
                Text(title).monospacedDigit()
            }
        }
        .menuBarExtraStyle(.window)
    }
}
