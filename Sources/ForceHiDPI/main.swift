import AppKit
#if SPARKLE
import Sparkle
#endif
import ColorSync
import Carbon.HIToolbox
import ServiceManagement
import UniformTypeIdentifiers

// launchd redirects stdout to a file, which makes it block-buffered, so log
// lines only appear at exit. Line-buffer it so the log is readable live.
setvbuf(stdout, nil, _IOLBF, 0)

let arguments = Array(CommandLine.arguments.dropFirst())
if arguments == ["--version"] {
    print("ForceHiDPI-Multi \(BuildVersion.version) (\(BuildVersion.build))")
    exit(0)
}
// The original app and its pause wrapper use this exact rendezvous path.
// An existing 0644 file works for its owner. Another login without write
// access must fail closed to avoid competing controllers. Never unlink the
// shared inode, follow links, or pass its descriptor to children.
let lockPath = "/tmp/force-hidpi.lock"
if arguments.first == PauseHold.flag {
    runPauseWrapper(Array(arguments.dropFirst()), lockPath: lockPath)
}

let usage = """
Usage: ForceHiDPI-Multi [--start-inactive] [--hybrid | --virtual-only] [--display VENDOR:PRODUCT[:SERIAL_OR_UUID]]...
       ForceHiDPI-Multi --version
       ForceHiDPI-Multi --list-displays
       ForceHiDPI-Multi --panel-report
       ForceHiDPI-Multi --pause-while COMMAND [ARGS...]

Vendor, product, and serial numbers are hexadecimal. Use --list-displays for complete selectors.
Repeat --display for multiple independent desktops.
Use --hybrid to prefer listed direct HiDPI at 2x / 60 Hz, or --virtual-only to bypass native modes.
Use --start-inactive to open the menu without changing display modes.
Without --display, ForceHiDPI-Multi uses the saved selection or the first external display eligible for automatic selection.
"""
if arguments == ["--help"] || arguments == ["-h"] {
    print(usage)
    exit(0)
}
// Reporting must work alongside a running instance without loading settings
// or attempting to acquire the display lock.
if arguments == ["--panel-report"] {
    guard let panels = PanelObservation.discover() else {
        fputs("Could not enumerate displays.\n", stderr)
        exit(1)
    }
    let records = PanelAttributes.records(includeTimings: true)
    let readings = panels.map {
        PanelCapabilities.read($0.identity, size: $0.selectableTarget?.panelSize, records: $0.ambiguous ? [] : records)
    }
    print(PanelObservation.report(panels, capabilities: readings))
    exit(0)
}
if arguments == ["--list-displays"] {
    DisplayManager.listDisplays()
    exit(0)
}

func parseSelectors(_ arguments: [String]) -> [DisplaySelector] {
    var selectors: [DisplaySelector] = []
    var index = arguments.startIndex
    while index < arguments.endIndex {
        guard arguments[index] == "--display", index + 1 < arguments.endIndex,
              let selector = DisplaySelector(arguments[index + 1]), !selectors.contains(selector) else {
            fputs("force-hidpi-multi: expected a distinct VENDOR:PRODUCT[:SERIAL_OR_UUID] for each --display\n\(usage)\n",
                  stderr)
            exit(64)
        }
        selectors.append(selector)
        index += 2
    }
    return selectors
}
let startInactive = arguments.contains("--start-inactive")
let routingFlags = arguments.filter { $0 == "--hybrid" || $0 == "--virtual-only" }
guard routingFlags.count <= 1, arguments.filter({ $0 == "--start-inactive" }).count <= 1 else {
    fputs(usage + "\n", stderr)
    exit(64)
}
let selectors = parseSelectors(arguments.filter { $0 != "--start-inactive" && !routingFlags.contains($0) })

func instanceFailure(_ message: String, status: Int32) -> Never {
    fputs("force-hidpi-multi: \(message)\n", stderr)
    if Bundle.main.bundleIdentifier == "com.amar.forcehidpi-multi" {
        MainActor.assumeIsolated {
            NSApplication.shared.setActivationPolicy(.accessory)
            let alert = NSAlert()
            alert.messageText = "Couldn’t start ForceHiDPI-Multi"
            alert.informativeText = message
            alert.presentInFront()
        }
    }
    exit(status)
}

// All selected displays share one app lifecycle and preferences writer.
let lockFD = open(lockPath, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK, 0o600)
var lockInfo = stat()
guard lockFD >= 0, fstat(lockFD, &lockInfo) == 0,
      lockInfo.st_mode & S_IFMT == S_IFREG, lockInfo.st_nlink == 1 else {
    instanceFailure("Cannot open the shared display lock. Check whether another login owns it.", status: 1)
}
if flock(lockFD, LOCK_EX | LOCK_NB) != 0 {
    if errno == EWOULDBLOCK {
        instanceFailure("Another instance is already managing displays. Quit it before starting Multi.", status: 0)
    }
    instanceFailure("Couldn’t lock the shared display controller.", status: 1)
}

// Global so it outlives NSApp's weak delegate reference
let appDelegate = MainActor.assumeIsolated { AppDelegate(manager: DisplayManager(selectors: selectors)) }

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
app.delegate = appDelegate

// Clean shutdown on SIGINT/SIGTERM
for sig: Int32 in [SIGINT, SIGTERM] {
    signal(sig, SIG_IGN)
    let source = DispatchSource.makeSignalSource(signal: sig, queue: .global(qos: .utility))
    source.setEventHandler {
        RunLoop.main.perform(inModes: [.common, .modalPanel, .eventTracking]) {
            NSApp.terminate(nil)
        }
    }
    source.resume()
    MainActor.assumeIsolated { appDelegate.retainedSources.append(source) }
}

app.run()

// MARK: - AppDelegate

@MainActor class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    fileprivate static let appVersion = BuildVersion.version
    private static let runningCopy = RunningCopy.label(
        bundle: Bundle.main.bundleURL, feed: Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") as? String)
    private var statusItem: NSStatusItem!
    private weak var loginMenuItem: NSMenuItem?
    private var removingLegacyAgent = false
    private weak var accessMenuItem: NSMenuItem?
    private var manager: DisplayManager
    private var trialManager: DisplayManager?
    private var trialNotice: String?
    // Manager teardown clears its error, including during recovery of a previous group.
    private var activationFailure: String?
    private var explicitLaunch = false
    private var activationApproval: TrialConfiguration?
    private var previousDesktop: TrialConfiguration?
    private var failedJoin: TrialConfiguration?

    init(manager: DisplayManager) {
        self.manager = manager
        super.init()
    }

    private let brightness = BrightnessController()
    private var brightnessUpHotKey: HotKey?
    private var brightnessDownHotKey: HotKey?
    private var shortcutWindowController: ShortcutWindowController?
    private var isActive = false
    private var isActivating = false {
        didSet {
            if isActivating {
                pendingRebind?.cancel()
                pendingRebind = nil
            }
            if !isActivating && deferredConnectionCheck && !quitAfterRestore {
                deferredConnectionCheck = false
                scheduleConnectionCheck()
            }
        }
    }
    private var deferredConnectionCheck = false
    fileprivate var retainedSources: [Any] = []
    private var bundleRemovalSource: DispatchSourceFileSystemObject?
    private var displayObserver: Any?
    private var profileObserver: Any?
    private var lockObservers: [Any] = []
    private var powerObservers: [Any] = []
    /// Timestamp when activation last completed, used to ignore aftershock
    /// display-change notifications from our own reconfiguration.
    private var activationCompletedAt: Date?
    /// Timestamp of the last sleep, wake, lock or unlock, used to widen the
    /// grace period before a vanished panel counts as a real disconnect.
    private var lastPowerEventAt: Date?
    /// Start of the current grace period. A power event restarts it.
    private var targetLossStartedAt: Date?
    /// When the target was first observed missing, never restarted, so a stream
    /// of power events can't defer the teardown indefinitely.
    private var targetLossFirstSeenAt: Date?
    private var pendingNativeReassessment: DispatchWorkItem?
    private var pendingConnectionCheck: DispatchWorkItem?
    private var lastReading: ConnectionReading?
    private var monitorNames = DisplayNames()
    private var monitorChanged = false
    private var monitorInventory = MonitorInventory()
    private var pendingTargetLossProbe: DispatchWorkItem?

    /// How long the target may stay missing before it counts as unplugged.
    private static let targetLossGrace: TimeInterval = 4.0
    /// The same, shortly after a wake or unlock, where display re-enumeration
    /// takes considerably longer.
    private static let targetLossGraceAfterWake: TimeInterval = 30.0
    /// How long after a wake or unlock the longer grace applies.
    private static let wakeWindow: TimeInterval = 120.0
    /// Gap between re-probes while the target is missing.
    private static let targetLossProbeInterval: TimeInterval = 1.0

    private let preferences = Preferences()
    private var displaySetup = DisplaySetup.pending
    private var saveFailed = false

    /// Brightness step applied per hotkey press (fraction of full range).
    private static let brightnessStep: Float = 0.20

    /// Default hotkeys: ⌃⌘PageUp / ⌃⌘PageDown
    private static let defaultBrightnessUp = HotKey.Combo(
        keyCode: UInt32(kVK_PageUp),
        carbonModifiers: UInt32(controlKey) | UInt32(cmdKey)
    )
    private static let defaultBrightnessDown = HotKey.Combo(
        keyCode: UInt32(kVK_PageDown),
        carbonModifiers: UInt32(controlKey) | UInt32(cmdKey)
    )

    private var management: ManageDisplaysWindow?
    private var analysis: AnalysisSession?
    private var terminateAfterAnalysis = false
    private var pendingStartup: DispatchWorkItem?
    private var startupDeadline: Date?
    private var savedDisplaySelection: [DisplaySelector] = []
    private var preserveWindowPositions = true
    private var isFirstActivation = true
    private static let isBundledApp = Bundle.main.bundleIdentifier == "com.amar.forcehidpi-multi"
    private var defaults = DisplayTuning(scale: 2, refresh: 60, compositeSDR: true)
    private var overrides: [DisplaySelector: DisplayTuning] = [:]
    private var brightnessSetting = BrightnessSetting()
    private var failures = ActivationFailures()
    private var _autoManageWithExternal: Bool = true
    private var _perfLogging: Bool = false
    private var profiler: PerfProfiler?
    /// Set when the user explicitly clicks Deactivate, so the auto-manager
    /// never re-activates over a deliberate choice. Cleared on manual Activate.
    private var manuallyDeactivated = false
    private let appTriggers = AppTriggerWatcher()
    /// HiDPI was turned off because a listed app launched, so bring it back
    /// when the app quits even if auto-activation is off.
    private var suspendedForApp = false
    /// A listed app launched mid-activation; suspend once it completes.
    private var suspendWhenActivated = false
    private var statusMenuOpen = false
    private var menuRebuildPending = false
    private var permissionRequestDeadline: Date?
    private var resolutionRepair = ResolutionRepair()
    private var recovery = DisplayRecovery()
    private var pendingRebind: DispatchWorkItem?
    private var pendingStabilityCheck: DispatchWorkItem?
    /// The last listed app quit while the status menu was open.
    private var releasePendingMenuClose = false
    /// A display change arrived while the status menu was open.
    private var statusItemResetPending = false
    private var pendingSave: DispatchWorkItem?
    private var pendingColourRematch: DispatchWorkItem?
    private var pendingWindowRestore: DispatchWorkItem?
    private var physicalRestoreTimer: Timer?
    private var quitAfterRestore = false
    private var displayMemory = DisplayMemory()
    private var windowMemory = WindowPlacement.Memory()
    private var memoryTimer: Timer?
    /// Managed panels that dropped out. Their saved HDR applies when they return.
    private var departed = Set<DisplaySelector>()
    private var screenLocked = false
    private var lastDisplayChangeAt: Date?
    private var _brightnessUpCombo: HotKey.Combo = defaultBrightnessUp
    private var _brightnessDownCombo: HotKey.Combo = defaultBrightnessDown

    private var autoManageWithExternal: Bool {
        get { _autoManageWithExternal }
        set { _autoManageWithExternal = newValue; savePrefs() }
    }

    private var perfLogging: Bool {
        get { _perfLogging }
        set { _perfLogging = newValue; savePrefs(); syncProfiler() }
    }

    private var perfConfig: PerfProfiler.Config {
        let panel = manager.targetDisplay.map {
            "\($0.panelSize.width)x\($0.panelSize.height)@\($0.vendorID):\($0.productID)"
        }
        let settings = manager.targetDisplay.flatMap { overrides[$0.selector] } ?? defaults
        return PerfProfiler.Config(active: isActive, hdr: settings.compositeSDR, scale: settings.scale,
                                   hz: manager.targetDisplay.map(settings.resolvedRate) ?? settings.refresh, panel: panel)
    }

    /// Starts or stops the sampler to match the preference. Runtime state
    /// changes reach it via `rebuildMenu`, which every state change already
    /// passes through.
    private func syncProfiler() {
        if perfLogging {
            if profiler == nil {
                profiler = PerfProfiler(appVersion: Self.appVersion, config: perfConfig)
            }
            profiler?.start()
        } else {
            profiler?.stop()
            profiler = nil
        }
    }

    var brightnessUpCombo: HotKey.Combo {
        get { _brightnessUpCombo }
        set { _brightnessUpCombo = newValue; savePrefs(); registerHotKeys() }
    }

    var brightnessDownCombo: HotKey.Combo {
        get { _brightnessDownCombo }
        set { _brightnessDownCombo = newValue; savePrefs(); registerHotKeys() }
    }

    private func loadPrefs() {
        displaySetup = preferences.displaySetup()
        if displaySetup == .pending && !preferences.saveDisplaySetup(.pending) {
            NSLog("Could not save pending display confirmation on this Mac")
        }
        let dict = preferences.load()
        monitorNames = preferences.monitorNames()
        displayMemory = preferences.displayMemory()
        manager.displayNames = DisplayNames(dict["displayNames"] as? [String: String] ?? [:])
        if let values = dict["displaySelection"] as? [String] {
            let selection = values.compactMap { DisplaySelector($0) }
            if selection.count == values.count && Set(selection).count == selection.count {
                savedDisplaySelection = selection
                if manager.selectors.isEmpty { manager.selectors = selection }
            }
        }
        manager.allDisplaysManagedByOS = savedDisplaySelection.isEmpty && dict["allDisplaysManagedByOS"] as? Bool == true
        manager.nativeChoices = NativeChoices(
            defaultValue: dict["preferNative"] as? Bool ?? true,
            values: dict["tryNativeByDisplay"] as? [String: Bool] ?? [:],
            launchOverride: routingFlags.first.map { $0 == "--hybrid" })
        if let v = dict["preserveWindowPositions"] as? Bool { preserveWindowPositions = v }
        if let v = dict["hdrMode"] as? Bool { defaults.compositeSDR = v }
        if let v = dict["scaleFactor"] as? Double, DisplayTuning.scales.contains(v) { defaults.scale = v }
        if let v = dict["refreshRate"] as? Double, DisplayTuning.rates.contains(v) { defaults.refresh = v }
        if let values = dict["displayTuning"] as? [String: [String: Any]] {
            for (key, value) in values {
                guard let selector = DisplaySelector(key), let tuning = DisplayTuning(plist: value) else { continue }
                overrides[selector] = tuning
            }
        }
        brightnessSetting.panel = (dict["brightnessPanel"] as? String).flatMap(DisplaySelector.init)
        if let v = dict["brightness"] as? Double { brightnessSetting.level = Float(max(0, min(1, v))) }
        if let v = dict["autoManageWithExternal"] as? Bool { _autoManageWithExternal = v }
        if let v = dict["perfLogging"] as? Bool { _perfLogging = v }
        if let list = dict["triggerApps"] as? [[String: Any]] {
            appTriggers.apps = list.compactMap(TriggerApp.init(plist:))
        }
        if let v = dict["pauseForGames"] as? Bool { appTriggers.pauseForGames = v }
        appTriggers.addNewDefaults(excluding: Set(dict["offeredDefaults"] as? [String] ?? []))
        func shortcut(_ key: String) -> HotKey.Combo? {
            guard let record = dict[key] as? [String: Any],
                  let code = record["keyCode"] as? Int, let keyCode = UInt16(exactly: code),
                  let flags = record["modifiers"] as? Int, let mods = UInt32(exactly: flags),
                  mods != 0 else { return nil }
            return HotKey.Combo(keyCode: UInt32(keyCode), carbonModifiers: mods)
        }
        _brightnessUpCombo = shortcut("brightnessUp") ?? Self.defaultBrightnessUp
        _brightnessDownCombo = shortcut("brightnessDown") ?? Self.defaultBrightnessDown
    }

    private func savePrefs() {
        let dict: [String: Any] = [
            "preferNative": manager.nativeChoices.defaultValue,
            "tryNativeByDisplay": manager.nativeChoices.values,
            "allDisplaysManagedByOS": manager.allDisplaysManagedByOS && savedDisplaySelection.isEmpty,
            "displaySelection": savedDisplaySelection.map(\.description),
            "preserveWindowPositions": preserveWindowPositions,
            "displayNames": manager.displayNames.values,
            "displayTuning": Dictionary(uniqueKeysWithValues: overrides.map { ($0.key.description, $0.value.plist) }),
            "hdrMode": defaults.compositeSDR,
            "scaleFactor": defaults.scale,
            "refreshRate": defaults.refresh,
            "brightness": Double(brightnessSetting.level),
            "brightnessPanel": brightnessSetting.panel?.description ?? "",
            "autoManageWithExternal": _autoManageWithExternal,
            "perfLogging": _perfLogging,
            "triggerApps": appTriggers.apps.map(\.plist),
            "pauseForGames": appTriggers.pauseForGames,
            "offeredDefaults": AppTriggerWatcher.defaultApps.compactMap(\.bundleID),
            "brightnessUp": [
                "keyCode": Int(_brightnessUpCombo.keyCode),
                "modifiers": Int(_brightnessUpCombo.modifiers)
            ],
            "brightnessDown": [
                "keyCode": Int(_brightnessDownCombo.keyCode),
                "modifiers": Int(_brightnessDownCombo.modifiers)
            ]
        ]
        pendingSave?.cancel()
        pendingSave = nil
        if preferences.save(dict) {
            saveFailed = false
        } else if !saveFailed {
            saveFailed = true
            NSLog("ForceHiDPI-Multi could not verify saved settings")
            DispatchQueue.main.async { [weak self] in
                guard self?.saveFailed == true else { return }
                let alert = NSAlert()
                alert.messageText = "Couldn’t save settings on this Mac"
                alert.informativeText = "Your changes are active for this session. They may be lost when you quit."
                alert.presentInFront()
            }
        }
    }

    #if SPARKLE
    private var updates: SPUStandardUpdaterController?
    private var availableRelease: String?
    private weak var updateAction: NSMenuItem?
    private weak var automaticChecks: NSMenuItem?

    private var updateTitle: String {
        availableRelease.map { "Update to \($0)…" } ?? "Check for Updates…"
    }

    @objc private func toggleUpdateChecks(_ sender: NSMenuItem) {
        guard let updater = updates?.updater else { return }
        updater.automaticallyChecksForUpdates.toggle()
        sender.state = updater.automaticallyChecksForUpdates ? .on : .off
    }
    #endif

    func applicationDidFinishLaunching(_ notification: Notification) {
        #if SPARKLE
        updates = SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: self,
                                                userDriverDelegate: nil)
        #endif
        // Before loadPrefs, only explicit --display arguments require every panel.
        explicitLaunch = !manager.selectors.isEmpty || !routingFlags.isEmpty
        manager.allowMissingSelections = manager.selectors.isEmpty
        loadPrefs()
        watchForBundleRemoval()
        if ProcessInfo.processInfo.environment["FORCE_HIDPI_PROFILE"] == "1" { _perfLogging = true }
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        setStatusIcon(.inactive)
        syncProfiler()
        appTriggers.onSettingsChanged = { [weak self] in self?.savePrefs() }
        appTriggers.onTriggerChange = { [weak self] running in self?.handleAppTrigger(running) }
        appTriggers.onHoldRequested = { [weak self] in self?.handleHoldRequest() }
        let initialPanels = manager.observations()
        lastReading = connectionReading(initialPanels)
        monitorInventory = MonitorInventory(initialPanels)
        monitorChanged = !savedDisplaySelection.isEmpty && initialPanels.contains { panel in
            let selector = panel.identity.selector
            return !savedDisplaySelection.contains { $0.matches(selector) } && monitorNames[selector] == nil
        }
        if monitorChanged { setStatusIcon(.inactive) }
        rebuildMenu(readings: initialPanels)
        scheduleConnectionCheck()
        if !discardInterruptedTrial() {
            if startInactive || (manager.allDisplaysManagedByOS && manager.selectors.isEmpty) {
                manuallyDeactivated = true
            } else if appTriggers.isTriggered {
                suspendedForApp = true
            } else if !initialPanels.isEmpty {
                if Self.isBundledApp && displaySetup == .pending && manager.selectors.isEmpty && routingFlags.isEmpty {
                    showManager(firstLaunch: true)
                } else {
                    scheduleStartup()
                }
            }
        }

        // Watch for display connect/disconnect/sleep-wake
        displayObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.handleDisplayChange() }
        }

        // Watch for colour profile changes (Night Shift, True Tone, manual ICC switch)
        profileObserver = DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name(kColorSyncDisplayDeviceProfilesNotification.takeUnretainedValue() as String),
            object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.handleProfileChange() }
        }

        // Sleep, wake and user session changes re-enumerate displays over several
        // seconds. Record when they happen so a panel missing during that
        // window is given longer to come back before it counts as unplugged.
        for name: NSNotification.Name in [
            NSWorkspace.willSleepNotification,
            NSWorkspace.didWakeNotification,
            NSWorkspace.screensDidSleepNotification,
            NSWorkspace.sessionDidResignActiveNotification,
            NSWorkspace.sessionDidBecomeActiveNotification,
            NSWorkspace.screensDidWakeNotification
        ] {
            powerObservers.append(NSWorkspace.shared.notificationCenter.addObserver(
                forName: name, object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.handlePowerEvent()
                    // A dock can generate screen wake events. Only a system wake
                    // clears the automatic failure limit.
                    if name == NSWorkspace.didWakeNotification, let self, self.failures.paused {
                        self.failures = ActivationFailures()
                        if !self.isActive, !self.isActivating, !self.manuallyDeactivated,
                           self.autoManageWithExternal || self.suspendedForApp {
                            self.scheduleStartup()
                        } else {
                            self.rebuildMenu()
                        }
                    }
                    if name == NSWorkspace.screensDidWakeNotification, let self, !self.isActivating {
                        self.scheduleConnectionCheck()
                        if self.isActive && self.targetLossStartedAt == nil {
                            self.refreshBrightnessService()
                            self.scheduleNativeReassessment()
                        } else if !self.isActive && !self.manuallyDeactivated && self.autoManageWithExternal &&
                                    self.manager.findTargets() != nil {
                            self.scheduleStartup()
                        }
                    }
                }
            })
        }
        // NSWorkspace session events cover user switching, not an awake screen
        // locking. These optional notifications only extend the disconnect grace.
        // Sleep, wake and session observers still work if the names disappear.
        for name in ["com.apple.screenIsLocked", "com.apple.screenIsUnlocked"] {
            lockObservers.append(DistributedNotificationCenter.default().addObserver(
                forName: Notification.Name(name), object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.screenLocked = name == "com.apple.screenIsLocked"
                    self?.handlePowerEvent()
                }
            })
        }
        let timer = Timer(timeInterval: 5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.observeSteadyState() }
        }
        timer.tolerance = 1
        memoryTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    // MARK: - Display memory

    /// Sample only what the user can see and nothing is changing. A locked or
    /// sleeping screen keeps the last sample, so a monitor that leaves in the
    /// meantime is compared with what was on it before.
    private func observeSteadyState() {
        guard !quitAfterRestore, !isActivating, !screenLocked, pendingStartup == nil,
              pendingWindowRestore == nil, physicalRestoreTimer == nil, trialManager == nil, analysis == nil,
              activationCompletedAt.map({ Date().timeIntervalSince($0) >= 2 }) ?? true,
              CGDisplayIsAsleep(CGMainDisplayID()) == 0 else { return }
        let quiet = lastDisplayChangeAt.map { Date().timeIntervalSince($0) } ?? .infinity
        guard quiet >= 2 else { return }
        if isActive {
            guard targetLossStartedAt == nil, pendingRebind == nil, manager.allDesktopsReady else { return }
            // A selected monitor that is connected but not yet managed is about
            // to be joined. Where macOS parks it meanwhile is not the user's
            // arrangement, and its windows are about to move again.
            let joining = isJoining
            if !joining { rememberDisplays() }
            guard !joining || quiet >= Self.targetLossGraceAfterWake else { return }
        }
        rememberWindows()
    }

    private func rememberDisplays() {
        var memory = displayMemory
        if let desktops = manager.desktops() { memory.remember(desktops.map(\.screen)) }
        for target in manager.routes.map(\.target) where !target.sharedSelector &&
            CGDisplayIsAsleep(target.displayID) == 0 {
            if let enabled = DisplayManager.panelHDR(target.displayID) {
                memory.rememberHDR(enabled, for: target.selector)
            }
        }
        saveDisplayMemory(memory)
    }

    private func saveDisplayMemory(_ memory: DisplayMemory) {
        guard memory != displayMemory else { return }
        displayMemory = memory
        if !preferences.saveDisplayMemory(memory) {
            NSLog("ForceHiDPI-Multi could not save the display arrangement")
        }
    }

    /// The arrangement last used with exactly these monitors. The mirrors
    /// are already verified, so this is its own transaction.
    private func restoreArrangement() {
        guard let screens = manager.desktops()?.map(\.screen),
              let origins = displayMemory.origins(for: screens), !manager.arrange(origins) else { return }
        // Never repeat an arrangement that macOS did not accept.
        var memory = displayMemory
        memory.forget(screens)
        saveDisplayMemory(memory)
    }

    private func rememberWindows() {
        guard preserveWindowPositions else { windowMemory = .init(); return }
        let mapping = manager.physicalIDsByVirtualID
        guard let panels = WindowPlacement.panels(physicalIDsByVirtualID: mapping) else { return }
        let windows = WindowPlacement.capture(physicalIDsByVirtualID: mapping, reportCapture: false)
        let returning = windowMemory.observe(panels: panels, windows: windows?.positions ?? [:])
        if !returning.isEmpty {
            WindowPlacement.report("Returning \(returning.count) window(s) to a reconnected display")
            restoreWindowPositions(WindowPlacement(returning))
        }
        if windowMemory.needsConfirmation {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.observeSteadyState() }
        }
    }

    /// A selected monitor is connected but Multi has not taken it over yet.
    private var isJoining: Bool {
        let managed = Set(manager.routes.map(\.target.selector))
        return (PanelIdentity.online() ?? []).contains { panel in
            !managed.contains(panel.selector) && manager.selectors.contains { $0.matches(panel.selector) }
        }
    }

    private func noteDepartedPanels() {
        let online = Set((PanelIdentity.online() ?? []).map(\.selector))
        departed.formUnion(manager.routes.map(\.target.selector).filter { !online.contains($0) })
    }

    private func watchForBundleRemoval() {
        guard Self.isBundledApp else { return }
        let path = Bundle.main.bundleURL.resolvingSymlinksInPath().path
        let descriptor = open(path, O_EVTONLY | O_CLOEXEC)
        guard descriptor >= 0 else {
            print("warning: could not watch the running app bundle")
            return
        }

        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: descriptor, eventMask: [.delete, .rename, .revoke], queue: .global(qos: .utility)
        )
        source.setEventHandler { [weak self] in
            // Finder can move the bundle while an alert or menu is open.
            RunLoop.main.perform(inModes: [.common, .modalPanel, .eventTracking]) {
                MainActor.assumeIsolated {
                    guard let self, let source = self.bundleRemovalSource else { return }
                    source.cancel()
                    self.bundleRemovalSource = nil
                    print("App bundle moved or removed; quitting ForceHiDPI-Multi")
                    NSApp.terminate(nil)
                }
            }
        }
        source.setCancelHandler { close(descriptor) }
        bundleRemovalSource = source
        source.resume()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if let analysis {
            analysis.cancelled = true
            terminateAfterAnalysis = true
            return .terminateLater
        }
        if physicalRestoreTimer != nil {
            quitAfterRestore = true
            isActivating = true
            return .terminateLater
        }
        guard isActive, WindowPlacement.isAllowed, let windowPositions = captureWindowPositions()
        else { return .terminateNow }
        quitAfterRestore = true
        isActivating = true
        isActive = false
        deactivateRestoring(windowPositions)
        return .terminateLater
    }

    private func deactivateRestoring(_ snapshot: WindowPlacement?) {
        let mapping = manager.physicalIDsByVirtualID
        var state = WindowPlacement.PhysicalRestore(
            retired: Set(mapping.keys), expected: Set(mapping.values.map { WindowPlacement.physicalKey(for: $0) }))
        appTriggers.noteTeardown()
        manager.deactivate()
        guard let snapshot else { return }
        let started = ProcessInfo.processInfo.systemUptime
        // AppKit waits in a modal run loop during termination, including SIGTERM.
        let timer = Timer(timeInterval: 0.3, repeats: true) { [weak self] timer in
            MainActor.assumeIsolated {
                guard let self else { timer.invalidate(); return }
                let elapsed = ProcessInfo.processInfo.systemUptime - started
                // Do not fight a user repositioning windows during the switch.
                let dragged = CGEventSource.secondsSinceLastEventType(.combinedSessionState,
                                                                      eventType: .leftMouseDragged) < elapsed
                let allowed = !dragged && !self.isActive && self.preserveWindowPositions && WindowPlacement.isAllowed
                let verified = allowed && snapshot.pollAfterDeactivation(&state)
                guard verified || !allowed || elapsed >= 4 else { return }
                timer.invalidate()
                self.physicalRestoreTimer = nil
                if allowed && !verified {
                    WindowPlacement.report("Timed out waiting for physical window positions to settle")
                }
                if self.quitAfterRestore {
                    NSApp.reply(toApplicationShouldTerminate: true)
                }
            }
        }
        physicalRestoreTimer = timer
        RunLoop.main.add(timer, forMode: .modalPanel)
        RunLoop.main.add(timer, forMode: .common)
    }

    func applicationWillTerminate(_ notification: Notification) {
        if pendingSave != nil || saveFailed { savePrefs() }
        bundleRemovalSource?.cancel()
        bundleRemovalSource = nil
        if let obs = displayObserver {
            NotificationCenter.default.removeObserver(obs)
        }
        if let obs = profileObserver {
            DistributedNotificationCenter.default().removeObserver(obs)
        }
        for obs in lockObservers { DistributedNotificationCenter.default().removeObserver(obs) }
        for obs in powerObservers {
            NSWorkspace.shared.notificationCenter.removeObserver(obs)
        }
        cancelTargetLoss()
        pendingColourRematch?.cancel()
        pendingWindowRestore?.cancel()
        pendingStartup?.cancel()
        pendingNativeReassessment?.cancel()
        pendingConnectionCheck?.cancel()
        memoryTimer?.invalidate()
        profiler?.stop()
        trialManager?.deactivate()
        manager.deactivate()
    }

    // MARK: - Display change handling

    private var onlineDisplays: Set<CGDirectDisplayID>? {
        guard let online = NativeHiDPI.Inventory.current()?.online else { return nil }
        return online.filter { CGDisplayVendorNumber($0) != VirtualDisplayIdentity.vendorID }
    }

    // Coalesce login and dock events with a bounded wait for missing panels.
    private func scheduleStartup(readings: [PanelObservation]? = nil) {
        guard !quitAfterRestore, failures.allows(onlineDisplays) else { return }
        pendingStartup?.cancel()
        let deadline = startupDeadline ?? Date().addingTimeInterval(8)
        startupDeadline = deadline
        let panels = readings ?? manager.observations()
        // Saved IDs include monitors at other locations. Wait only for
        // incoming notifications to settle, never for every saved display.
        let delay = min(max(0, deadline.timeIntervalSinceNow), 1)
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            pendingStartup = nil
            startupDeadline = nil
            guard !quitAfterRestore, !isActive, !isActivating, !manuallyDeactivated, failures.allows(onlineDisplays) else { return }
            if appTriggers.isTriggered { suspendedForApp = true; rebuildMenu(); return }
            guard manager.findTargets() != nil else { rebuildMenu(); return }
            activate()
        }
        let first = pendingStartup == nil
        pendingStartup = work
        if first { rebuildMenu(readings: panels) }
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func handleProfileChange() {
        // Our own writes also post notifications. The pending verification
        // reads all profiles again, so these must not reset the retry budget.
        guard isActive, !isActivating, pendingColourRematch == nil else { return }
        scheduleColourRematch()
    }

    private func scheduleColourRematch(pass: Int = 0) {
        pendingColourRematch?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            defer { if pass == 2 || !isActive || isActivating { pendingColourRematch = nil } }
            guard isActive, !isActivating else { return }
            manager.reconcileColourProfiles(verifyOnly: pass == 2)
            if pass < 2 { scheduleColourRematch(pass: pass + 1) }
        }
        pendingColourRematch = work
        DispatchQueue.main.asyncAfter(deadline: .now() + (pass == 0 ? 0.75 : 1.5), execute: work)
    }

    // A monitor outside the selection can change the available native modes.
    // Wait for connection events to settle before rebuilding any virtual Spaces.
    private func scheduleNativeReassessment() {
        pendingNativeReassessment?.cancel()
        guard isActive, autoManageWithExternal else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self, isActive, autoManageWithExternal, !isActivating, targetLossStartedAt == nil else { return }
            guard let current = manager.findTargets() else { beginTargetLoss(); return }
            guard current.map(\.displayID) == manager.targetIDs else { recoverTargets(current); return }
            let oldNotice = trialNotice
            let available = roamingTargets(manager.findTargets(includeChanges: true) ?? [])
            if oldNotice != trialNotice { rebuildMenu() }
            guard !available.isEmpty else { tearDownToInactive(); return }
            if let failedJoin, configuration(available, choices: manager.nativeChoices, settings: overrides) == failedJoin {
                return
            }
            failedJoin = nil
            if available.map(\.displayID) != manager.targetIDs {
                rebuildAutomatically(for: available, reason: "selected displays changed")
            } else if manager.shouldReassessNative() {
                rebuildAutomatically(for: available, reason: "native capacity changed")
            }
        }
        pendingNativeReassessment = work
        DispatchQueue.main.asyncAfter(deadline: .now() + currentTargetLossGrace(), execute: work)
    }

    private func connectionReading(_ panels: [PanelObservation]) -> ConnectionReading {
        ConnectionReading(panels) { CGDisplayIsActive($0) != 0 && CGDisplayIsAsleep($0) == 0 }
    }

    // A switch may swallow the last screen notification, or a dock may
    // publish its real mode list later without sending another notification.
    // Resample at 1, 3 and 7 seconds. Never rebuild for an unchanged reading.
    private func scheduleConnectionCheck(pass: Int = 0) {
        pendingConnectionCheck?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, !quitAfterRestore else { return }
            if pass < 2 { scheduleConnectionCheck(pass: pass + 1) }
            guard !isActivating else { deferredConnectionCheck = true; return }
            let panels = manager.observations()
            let reading = connectionReading(panels)
            if reading != lastReading {
                handleDisplayChange(settled: panels)
            } else if monitorInventory.needsCheck &&
                        monitorInventory.changed(panels, lossGrace: currentTargetLossGrace()) {
                // Confirming a notice alone must not initiate display recovery.
                monitorChanged = true
                management?.refresh(displayGroup(readings: panels))
                setStatusIcon(isActive ? .active : .inactive)
                rebuildMenu(readings: panels)
            }
            // A wake grace period or a change first seen on the last pass
            // may need another sample even without a Quartz notification.
            if pass == 2 && monitorInventory.needsCheck { scheduleConnectionCheck(pass: 2) }
        }
        pendingConnectionCheck = work
        DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(1 << pass), execute: work)
    }

    private func handleDisplayChange(settled: [PanelObservation]? = nil) {
        // Ignore display reconfigurations we triggered ourselves (deactivate/activate cycle).
        // resetStatusItem during our own cycle crashes AppKit (menu is still on the call stack).
        guard !quitAfterRestore else { return }
        lastDisplayChangeAt = Date()
        guard !isActivating else { deferredConnectionCheck = true; return }
        if settled == nil { scheduleConnectionCheck() }
        let canStart = isActive || failures.allows(onlineDisplays)
        if isActive && trialManager == nil && analysis == nil { manager.observeVirtualRates() }
        let readings = settled ?? manager.observations()
        let inCooldown = activationCompletedAt.map { Date().timeIntervalSince($0) < 2.0 } ?? false
        // Revisit suppressed events after the cooldown, including while inactive.
        let reading = connectionReading(readings)
        if monitorInventory.changed(readings, lossGrace: currentTargetLossGrace()) {
            monitorChanged = true
        }
        lastReading = inCooldown ? nil : reading
        management?.refresh(displayGroup(readings: readings))
        if pendingStartup != nil && canStart { scheduleStartup(readings: readings); return }
        scheduleNativeReassessment()

        // Ignore aftershock notifications from our own reconfiguration for 2s
        // after activation completes. findTargets() can return nil transiently
        // during the display system settling, which would cause a spurious deactivate.
        if isActive && !inCooldown {
            if let targets = manager.findTargets(in: readings) {
                let returned = targetLossStartedAt != nil
                let changedIDs = targets.map(\.displayID) != manager.targetIDs
                if changedIDs { resolutionRepair = ResolutionRepair() }
                if returned || changedIDs {
                    cancelTargetLoss()
                    recoverTargets(targets)
                } else if !manager.allDesktopsReady {
                    // HDR renegotiation can temporarily drop HiDPI backing.
                    // Recheck even if no further screen notification arrives.
                    if settled == nil {
                        lastReading = nil
                    } else if resolutionRepair.claim(for: manager.targetIDs) {
                        recoverTargets(targets)
                    }
                } else {
                    scheduleColourRematch()
                    if !brightness.isAvailable { refreshBrightnessService() }
                }
            } else {
                // External display gone, possibly only for a moment. Start the
                // grace period rather than tearing down immediately.
                beginTargetLoss()
            }
        } else if canStart && !isActive && !inCooldown && (autoManageWithExternal || suspendedForApp) && !manuallyDeactivated
                    && !appTriggers.isTriggered && manager.findTargets(in: readings) != nil {
            // A selected display (re)appeared while inactive. Auto-reactivate,
            // unless the user deactivated or this same layout already failed.
            scheduleStartup(readings: readings)
        }
        // Recreate the status item - display reconfiguration invalidates
        // the cached screen coordinates and the menu appears in the wrong place.
        // An app trigger can tear down with the menu open, and removing the
        // status item under menu tracking crashes AppKit, so wait for close.
        if statusMenuOpen {
            statusItemResetPending = true
        } else {
            resetStatusItem(readings: readings)
        }
    }

    /// Sleep, wake, lock and unlock all arm the widened grace period. Sleep and
    /// lock arm it too because there is no ordering guarantee that the wake
    /// notification arrives before the display churn it causes.
    private func handlePowerEvent() {
        analysis?.cancelled = true
        lastPowerEventAt = Date()
        guard isActive, targetLossStartedAt != nil else { return }
        if let targets = manager.findTargets() {
            cancelTargetLoss()
            recoverTargets(targets)
        } else {
            // Restart the clock from here: it kept running across sleep, and
            // display re-enumeration only begins once the machine is awake.
            // `targetLossFirstSeenAt` is left alone so this can't defer the
            // teardown forever on a genuinely unplugged panel.
            targetLossStartedAt = Date()
        }
    }

    /// The panel is back after a spell of being missing.
    ///
    /// It can return under a different `CGDirectDisplayID` (dock or port
    /// re-enumeration), which leaves the virtual display mirrored to an ID that
    /// no longer exists. Re-point the mirror in that case; a full reactivate
    /// would recreate the virtual display and destroy the Spaces this whole
    /// grace period exists to preserve, so it's only the fallback.
    private func recoverTargets(_ targets: [DisplayTarget]) {
        guard pendingRebind == nil else { return }
        if targets.map(\.displayID) == manager.targetIDs && manager.allDesktopsReady {
            reapplyDisplaySettings()
            scheduleNativeReassessment()
            return
        }
        if manager.rebind(to: targets) {
            reapplyDisplaySettings()
            scheduleNativeReassessment()
        } else {
            // The panel was enumerated milliseconds ago and the mirror
            // transaction can fail while it is still settling. Give it one
            // retry before the reactivate, which destroys the Spaces this
            // path exists to preserve.
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                pendingRebind = nil
                guard isActive, !isActivating, !quitAfterRestore else { return }
                guard let retry = manager.findTargets() else { beginTargetLoss(); return }
                cancelTargetLoss()
                if (retry.map(\.displayID) == manager.targetIDs && manager.allDesktopsReady) ||
                    manager.rebind(to: retry) {
                    reapplyDisplaySettings()
                    scheduleNativeReassessment()
                } else {
                    rebuildAutomatically(for: retry, reason: "could not reattach desktops")
                }
            }
            pendingRebind = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: work)
        }
    }

    /// Display sleep/wake can reset colour profiles, and
    /// IORegistry paths shuffle across sleep/wake on some docks, so re-apply
    /// the profile and re-resolve the IOAVService for the (possibly new) target.
    private func reapplyDisplaySettings() {
        scheduleColourRematch()
        refreshBrightnessService()
    }

    private func invalidateBrightness() {
        brightness.invalidate()
        registerHotKeys()
    }

    private func refreshBrightnessService() {
        let wasAvailable = brightness.isAvailable
        guard let target = manager.brightnessTarget else {
            invalidateBrightness()
            if wasAvailable { rebuildMenu() }
            return
        }
        brightness.resolveInBackground(displayID: target.displayID) { [weak self] found in
            guard let self, isActive else { return }
            guard manager.brightnessTarget?.displayID == target.displayID,
                  manager.brightnessTarget?.selector == target.selector,
                  manager.findTargets()?.contains(where: {
                      $0.displayID == target.displayID && $0.selector == target.selector
                  }) == true else {
                invalidateBrightness()
                if wasAvailable { rebuildMenu() }
                return
            }
            if found, let level = brightnessSetting.restored(for: target.selector) {
                brightness.setBrightness(level)
            }
            if found != wasAvailable {
                registerHotKeys()
                rebuildMenu()
            }
        }
    }

    // MARK: - Target loss grace period

    /// Note the target display as missing and start re-probing.
    ///
    /// Wake, unlock and dock re-enumeration all drop the panel out of
    /// `CGGetOnlineDisplayList` for several seconds. Deactivating for one of
    /// those destroys the virtual display, and with it every Space macOS had
    /// on it - the windows are evacuated onto the built-in panel and fresh
    /// Spaces are minted when the virtual display returns under a new ID.
    /// Only a target that stays missing past the grace period is unplugged.
    private func beginTargetLoss() {
        if targetLossStartedAt == nil { invalidateBrightness() }
        guard autoManageWithExternal else { return }
        if targetLossStartedAt == nil {
            targetLossStartedAt = Date()
            targetLossFirstSeenAt = Date()
            scheduleTargetLossProbe()
        }
    }

    private func cancelTargetLoss() {
        pendingTargetLossProbe?.cancel()
        pendingTargetLossProbe = nil
        targetLossStartedAt = nil
        targetLossFirstSeenAt = nil
    }

    private func scheduleTargetLossProbe() {
        pendingTargetLossProbe?.cancel()
        let probe = DispatchWorkItem { [weak self] in self?.probeTargetLoss() }
        pendingTargetLossProbe = probe
        DispatchQueue.main.asyncAfter(
            deadline: .now() + Self.targetLossProbeInterval, execute: probe)
    }

    private func probeTargetLoss() {
        pendingTargetLossProbe = nil
        guard let startedAt = targetLossStartedAt else { return }
        guard !isActivating else { scheduleTargetLossProbe(); return }
        guard isActive, autoManageWithExternal else {
            cancelTargetLoss()
            return
        }

        if let targets = manager.findTargets() {
            // Panel came back on its own; nothing was ever unplugged.
            cancelTargetLoss()
            recoverTargets(targets)
            return
        }

        let expired = Date().timeIntervalSince(startedAt) >= currentTargetLossGrace()
        let cappedOut = targetLossFirstSeenAt.map {
            Date().timeIntervalSince($0) >= Self.wakeWindow
        } ?? false
        guard expired || cappedOut else {
            scheduleTargetLossProbe()
            return
        }

        if manager.allowMissingSelections {
            let remaining = roamingTargets(manager.findTargets(includeChanges: true) ?? [])
            if !remaining.isEmpty {
                cancelTargetLoss()
                rebuildAutomatically(for: remaining, reason: "display loss grace expired")
                return
            }
        }

        // Really gone. Deactivate so HiDPI doesn't keep running on the internal
        // panel. isActive drops before the teardown, which posts a screen
        // parameters change that would otherwise re-enter handleDisplayChange
        // and start a fresh grace period.
        tearDownToInactive()
    }

    private func currentTargetLossGrace() -> TimeInterval {
        guard let event = lastPowerEventAt,
              Date().timeIntervalSince(event) < Self.wakeWindow
        else { return Self.targetLossGrace }
        return Self.targetLossGraceAfterWake
    }

    // MARK: - App triggers

    private func handleAppTrigger(_ running: Bool) {
        if running { analysis?.cancelled = true }
        if running {
            if isActivating {
                suspendWhenActivated = true
            } else if isActive {
                suspendForApp()
            }
            return
        }
        suspendWhenActivated = false
        // Activating swaps the status item's menu, which is unsafe while it is
        // open, e.g. right after Remove on a running app. Finish on close.
        if statusMenuOpen {
            releasePendingMenuClose = true
            return
        }
        // `suspendedForApp` survives a missing panel (mid wake churn) so
        // handleDisplayChange can still resume when it reappears.
        if (suspendedForApp || autoManageWithExternal) && !isActive && !isActivating
            && !manuallyDeactivated && failures.allows(onlineDisplays) && manager.findTargets() != nil {
            activate()
        } else {
            rebuildMenu()
        }
    }

    /// A `--pause-while` wrapper is waiting to launch its game. Unlike an app
    /// trigger this also overrides a manual Activate, since the user asked
    /// for it per launch. Mid-activation, the ack follows the completion.
    private func handleHoldRequest() {
        analysis?.cancelled = true
        if isActivating {
            suspendWhenActivated = true
            return
        }
        if isActive { suspendForApp() }
        appTriggers.acknowledgeHolds()
    }

    /// Like a manual Deactivate, but resumable and without `manuallyDeactivated`.
    private func suspendForApp() {
        suspendedForApp = true
        tearDownToInactive()
    }

    private func tearDownToInactive() {
        cancelTargetLoss()
        isActive = false
        appTriggers.noteTeardown()
        noteDepartedPanels()
        manager.deactivate()
        invalidateBrightness()
        showInactiveStatus()
    }

    // Keeping existing native modes can mean no display change notification.
    private func showInactiveStatus() {
        setStatusIcon(.inactive)
        if statusMenuOpen {
            statusItemResetPending = true
        } else {
            rebuildMenu()
        }
    }

    private func resetStatusItem(readings: [PanelObservation]? = nil) {
        guard !statusMenuOpen else { statusItemResetPending = true; return }
        NSStatusBar.system.removeStatusItem(statusItem)
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        setStatusIcon(isActivating ? .activating : (isActive ? .active : .inactive))
        rebuildMenu(readings: readings)
    }

    // MARK: - Status icon

    private enum IconState { case active, inactive, activating, changed, failed }

    private func setStatusIcon(_ requested: IconState) {
        let state: IconState
        if requested == .activating { state = .activating }
        else if activationFailure != nil { state = .failed }
        else if monitorChanged { state = .changed }
        else { state = requested }
        guard let button = statusItem.button else { return }

        let img = Self.statusImage(state)
        let status: String
        switch state {
        case .failed: status = activationFailure ?? "Activation failed"
        case .active: status = "Active"
        case .inactive: status = displaySetup == .reverted ? Self.unconfirmed : "Inactive"
        case .activating: status = "Activating"
        case .changed: status = DisplayConfirmation.changeTitle
        }
        button.setAccessibilityLabel("ForceHiDPI-Multi")
        button.setAccessibilityValue(status)
        button.toolTip = "ForceHiDPI-Multi — " + status
        button.image = img
        button.title = ""
    }

    private static func statusImage(_ state: IconState) -> NSImage {
        // Template tinting would recolor the status dot too. Outline the
        // symbol so it stays legible even when wallpaper and app appearances differ.
        let size = NSSize(width: state == .changed ? 27 : 22, height: 18)
        let img = NSImage(size: size, flipped: false) { rect in
            let dark = NSAppearance.currentDrawing().bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            let ink: NSColor = dark ? .white : .black
            let edge: NSColor = dark ? .black : .white
            let symbolName = state == .failed ? "exclamationmark.triangle.fill" :
                (state == .changed ? "display.2" : "display")
            if let symbol = NSImage(systemSymbolName: symbolName,
                                    accessibilityDescription: "ForceHiDPI-Multi") {
                let config = NSImage.SymbolConfiguration(pointSize: 14, weight: .regular)
                let configured = symbol.withSymbolConfiguration(config) ?? symbol
                let symbolSize = configured.size
                let origin = NSPoint(x: (rect.width - symbolSize.width) / 2,
                                     y: (rect.height - symbolSize.height) / 2)
                let outline = configured.withSymbolConfiguration(config.applying(.init(paletteColors: [edge]))) ?? configured
                for offset in [NSPoint(x: -0.75, y: 0), NSPoint(x: 0.75, y: 0),
                               NSPoint(x: 0, y: -0.75), NSPoint(x: 0, y: 0.75)] {
                    let point = NSPoint(x: origin.x + offset.x, y: origin.y + offset.y)
                    outline.draw(at: point, from: .zero, operation: .sourceOver, fraction: 0.9)
                }
                // Keep the exclamation mark distinct from the filled triangle.
                let palette = NSImage.SymbolConfiguration(paletteColors: state == .failed ? [edge, ink] : [ink])
                let foreground = configured.withSymbolConfiguration(config.applying(palette)) ?? configured
                foreground.draw(at: origin, from: .zero, operation: .sourceOver, fraction: 1)
            }

            // Status dot in bottom-right corner
            let dotSize: CGFloat = 6
            let dotRect = NSRect(x: rect.width - dotSize - 1, y: 1,
                                 width: dotSize, height: dotSize)
            let dotColour: NSColor
            switch state {
            case .failed:     dotColour = .systemRed
            case .active:     dotColour = .systemGreen
            case .inactive:   dotColour = .systemGray
            case .activating, .changed: dotColour = .systemOrange
            }
            edge.setFill()
            NSBezierPath(ovalIn: dotRect.insetBy(dx: -0.75, dy: -0.75)).fill()
            dotColour.setFill()
            NSBezierPath(ovalIn: dotRect).fill()

            return true
        }
        img.isTemplate = false
        return img
    }

    // MARK: - Menu

    private func panelName(_ target: DisplayTarget) -> String {
        let name = manager.displayNames.label(for: target)
        guard manager.routes.filter({ manager.displayNames.label(for: $0.target) == name }).count > 1 else { return name }
        if case .serial(let serial) = target.unit { return "\(name) (\(serial))" }
        return "\(name) (\(target.selector))"
    }

    private func addTuningControls(to menu: NSMenu, target: DisplayTarget?) {
        let settings = target.flatMap { manager.activeTuning(for: $0.selector) ?? overrides[$0.selector] } ?? defaults
        func item(_ title: String, _ action: Selector, tag: Int = 0, checked: Bool = false) -> NSMenuItem {
            let entry = NSMenuItem(title: title, action: action, keyEquivalent: "")
            entry.target = self
            entry.representedObject = target?.selector.description
            entry.state = checked ? .on : .off
            entry.tag = tag
            entry.isEnabled = !isActivating
            return entry
        }
        let editingNext = target != nil && !isActive
        if !editingNext {
            menu.addItem(item("16-bit Compositing for SDR", #selector(toggleSDR(_:)), checked: settings.compositeSDR))
            let scale = NSMenuItem(title: "Scale Factor", action: nil, keyEquivalent: "")
            let scales = NSMenu()
            for value in DisplayTuning.scales {
                var label = Self.formatScale(value)
                if let target {
                    var preview = settings
                    preview.scale = value
                    let mode = preview.mode(for: target)
                    label += " \(mode.width)×\(mode.height)"
                }
                if value == 2 { label += " (standard)" }
                scales.addItem(item(label, #selector(setScale(_:)), tag: Int(value * 100), checked: value == settings.scale))
            }
            scale.submenu = scales
            menu.addItem(scale)
        }
        let refresh = NSMenuItem(title: "Virtual Refresh Rate", action: nil, keyEquivalent: "")
        let rates = NSMenu()
        if let target {
            let source = manager.physicalIDsByVirtualID.first { $0.value == target.displayID }?.key
            let current = source.flatMap { DesktopMode.current($0)?.hz }
            refresh.title = settings.refreshTitle(for: target, active: isActive, sourceHz: current)
            let rate = target.snapshot.refresh.map { PanelCapabilities.formatHz($0) + " Hz" } ?? "60 Hz fallback"
            let match = item("Match Starting Rate (\(rate))", #selector(matchDisplayRate(_:)), checked: settings.matchDisplay)
            match.toolTip = "Use the monitor’s reported rate at activation. The virtual source runs at a fixed rate."
            rates.addItem(match)
            rates.addItem(.separator())
        }
        for hz in DisplayTuning.rates {
            var label = "\(Int(hz)) Hz"
            if hz == 60 { label += " (default)" }
            if hz == 120 { label += " (high GPU load)" }
            rates.addItem(item(label, #selector(setRefreshRate(_:)), tag: Int(hz), checked: !settings.matchDisplay && hz == settings.refresh))
        }
        refresh.submenu = rates
        menu.addItem(refresh)
        if let target, overrides[target.selector] != nil {
            if editingNext && settings.refreshKey != defaults.refreshKey {
                rates.addItem(.separator())
                rates.addItem(item("Use Default Refresh Rate", #selector(resetRefreshRate(_:))))
            } else if !editingNext {
                menu.addItem(item("Use Shared Defaults", #selector(resetTuning(_:))))
            }
        }
    }

    private static let unconfirmed = "Display setup wasn’t confirmed. Choose Activate to try again."

    private func addDisplayStatus(to menu: NSMenu, available: Bool, panels: [PanelObservation]) {
        menu.addItem(.sectionHeader(title: "ForceHiDPI-Multi"))
        func status(_ title: String, _ color: NSColor, fallback: Bool = false) {
            let row = menu.addItem(withTitle: title, action: nil, keyEquivalent: "")
            row.isEnabled = false
            if fallback { NativeFallback.mark(row) }
            let dot = NSImage(systemSymbolName: "circle.fill", accessibilityDescription: nil)
            row.image = dot?.withSymbolConfiguration(.init(paletteColors: [color]))
        }

        if let activationFailure { status(activationFailure, .systemRed) }
        if monitorChanged {
            let row = menu.addItem(withTitle: DisplayConfirmation.changeTitle, action: isActivating ? nil : #selector(manageDisplays), keyEquivalent: "")
            row.target = self
            row.attributedTitle = NSAttributedString(string: DisplayConfirmation.changeTitle, attributes: [
                .font: NSFont.systemFont(ofSize: NSFont.menuFont(ofSize: 0).pointSize, weight: .bold),
                .foregroundColor: NSColor.systemOrange
            ])
            row.image = NSImage(systemSymbolName: "display.2", accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(paletteColors: [.systemOrange]))
            row.isEnabled = !isActivating
        }
        if pendingStartup != nil {
            status("Waiting for displays…", .systemOrange)
        } else if isActivating {
            return // The power item shows progress.
        } else if isActive {
            guard manager.allDesktopsReady else {
                status("Display modes changed. Deactivate and activate again to restore HiDPI.", .systemOrange)
                return
            }
            let routes = manager.routes
            let allVirtual = routes.allSatisfy { !$0.native } && routes.contains {
                manager.nativeChoices[$0.target.selector] && (overrides[$0.target.selector] ?? defaults).allowsNative
            }
            if allVirtual { status("Using Virtual. To retry Native, choose Deactivate, then Activate.", .systemBlue) }
            for route in routes {
                let label = DisplayRendering.label(for: route.target.displayID, route: route.native ? "Native" : "Virtual")
                var title = "\(panelName(route.target)) — \(label)"
                let fallback = manager.nativeChoices[route.target.selector] && !route.native
                if fallback {
                    let tuning = overrides[route.target.selector] ?? defaults
                    if !tuning.allowsNative { title += " (requires 2× at 60 Hz for native)" }
                }
                if routes.count == 1 && !manager.nativeChoices[route.target.selector] {
                    let target = route.target
                    let settings = overrides[target.selector] ?? defaults
                    let mode = settings.mode(for: target)
                    let depth = settings.compositeSDR ? " 16-bit" : ""
                    let scale = settings.scale > 2 ? " \(Self.formatScale(settings.scale))" : ""
                    title += " (\(mode.width)×\(mode.height)\(depth)\(scale))"
                }
                status(title, route.native ? .systemGreen : .systemBlue, fallback: fallback)
            }
            let missing = manager.selectors.filter { selector in
                !panels.contains { selector.matches($0.identity.selector) }
            }.count
            if missing > 0 {
                status(missing == 1 ? "1 saved display offline" : "\(missing) saved displays offline", .systemGray)
            }
        } else if let trialNotice {
            status(trialNotice, .systemOrange)
        } else if manager.allDisplaysManagedByOS && manager.selectors.isEmpty {
            status("All displays managed by macOS", .systemGray)
        } else if suspendedForApp, appTriggers.isTriggered, let name = appTriggers.runningAppName {
            status("Paused while \(name) is running", .systemGray)
        } else if displaySetup == .reverted && manuallyDeactivated {
            status(Self.unconfirmed, .systemOrange)
        } else if failures.paused {
            status("Automatic activation paused after repeated failures. Choose Activate to retry.", .systemOrange)
        } else if activationFailure == nil {
            let missing = manager.selectors.isEmpty ? "No display available for automatic selection" : "Waiting for the selected displays"
            let warning = available ? nil : PanelObservation.mirrorWarning(panels, selectors: manager.selectors)
            status(available ? "Inactive (display available)" : (warning ?? missing), .systemGray)
        }
        if isActive, let trialNotice { status(trialNotice, .systemOrange) }
        if isActive && recovery.paused {
            status("Repeated display changes. Automatic rebuild paused. Deactivate, then Activate to retry.", .systemOrange)
        }
        if !isActive && !manager.selectors.isEmpty && !panels.isEmpty {
            for selector in manager.selectors {
                let connected = panels.first { selector.matches($0.identity.selector) }
                let name = manager.displayNames[selector] ?? connected?.identity.name ??
                    monitorNames.offlineLabel(selector, aliases: manager.displayNames)
                status(connected == nil ? name + " (offline)" : name, .systemGray)
            }
        }
    }

    private func displaySettingsItem(panels: [PanelObservation]) -> NSMenuItem {
        let item = NSMenuItem(title: "Display Settings", action: nil, keyEquivalent: "")
        item.image = NSImage(systemSymbolName: "gearshape", accessibilityDescription: nil)
        let settings = NSMenu()
        item.submenu = settings
        if isActive {
            // Keep the controls under each panel name without another level of submenus.
            for target in manager.virtualTargets {
                let status = DisplayRendering.label(for: target.displayID, route: "Virtual")
                let header = NSMenuItem.sectionHeader(title: "\(panelName(target)) — \(status)")
                if manager.nativeChoices[target.selector] { NativeFallback.mark(header) }
                settings.addItem(header)
                addTuningControls(to: settings, target: target)
                settings.addItem(.separator())
            }
        } else {
            for target in manager.findTargets(in: panels) ?? [] where target.unit != nil && !target.sharedSelector {
                settings.addItem(.sectionHeader(title: manager.displayNames.label(for: target)))
                addTuningControls(to: settings, target: target)
                settings.addItem(.separator())
            }
            settings.addItem(.sectionHeader(title: "Virtual Display Defaults"))
            addTuningControls(to: settings, target: nil)
            settings.addItem(.separator())
        }
        let physical = settings.addItem(withTitle: "Monitor Refresh Rate and HDR in System Settings…",
                                        action: #selector(openDisplaySettings), keyEquivalent: "")
        physical.target = self
        physical.toolTip = "Deactivate HiDPI first if macOS hides the monitor’s fixed and variable options."
        return item
    }

    private func powerMenuItem(available: Bool) -> NSMenuItem {
        let title: String
        let color: NSColor
        let enabled: Bool
        if isActivating {
            (title, color, enabled) = (analysis == nil ? "Activating…" : "Analyzing…", .systemOrange, false)
        } else if isActive {
            (title, color, enabled) = ("Deactivate", .systemRed, true)
        } else {
            enabled = available
            title = "Activate"
            color = enabled ? .systemGreen : .disabledControlTextColor
        }

        // A nil action keeps automatic menu validation from enabling a busy or unavailable command.
        let item = NSMenuItem(title: title, action: enabled ? #selector(toggleActive) : nil, keyEquivalent: "")
        item.target = self
        item.isEnabled = enabled
        let size = NSFont.menuFont(ofSize: 0).pointSize
        item.attributedTitle = NSAttributedString(string: title, attributes: [
            .font: NSFont.systemFont(ofSize: size, weight: .semibold),
            .foregroundColor: color
        ])
        let symbol = NSImage(systemSymbolName: "power", accessibilityDescription: nil)
        item.image = symbol?.withSymbolConfiguration(.init(paletteColors: [color]))
        return item
    }

    private func rememberMonitorNames(_ panels: [PanelObservation]) {
        var updated = monitorNames
        for panel in panels where !panel.ambiguous && !panel.mirrored {
            let selector = panel.identity.selector
            updated.remember(panel.identity.name, for: selector)
        }
        for route in manager.routes {
            if let name = route.target.cachedName {
                updated.remember(name, for: route.target.selector)
            }
        }
        if updated != monitorNames {
            monitorNames = updated
            if !preferences.saveMonitorNames(updated) { NSLog("Couldn’t save monitor names on this Mac") }
        }
    }

    private func rebuildMenu(readings: [PanelObservation]? = nil) {
        profiler?.update(perfConfig)
        guard !statusMenuOpen else { menuRebuildPending = true; return }
        let menu = NSMenu()

        let panels = isActivating ? [] : (readings ?? manager.observations())
        if !isActivating { rememberMonitorNames(panels) }
        let available = !isActive && manager.findTargets(in: panels) != nil
        addDisplayStatus(to: menu, available: available, panels: panels)
        if menu.numberOfItems > 1 { menu.addItem(.separator()) }
        menu.addItem(powerMenuItem(available: available))

        let choose = NSMenuItem(title: "Manage Displays…", action: isActivating ? nil : #selector(manageDisplays), keyEquivalent: "")
        choose.image = NSImage(systemSymbolName: "display.2", accessibilityDescription: nil)
        choose.target = self
        choose.isEnabled = !isActivating
        menu.addItem(choose)
        if !isActivating && management == nil {
            for panel in panels {
                guard let target = panel.selectableTarget, target.unit != nil, !panel.mirrored,
                      !manager.selectors.contains(where: { $0.matches(target.selector) }),
                      !manager.targetIDs.contains(target.displayID) else { continue }
                let name = manager.displayNames.label(for: target)
                let title = "Try HiDPI on " + name + " (" + target.panelSize.dimensions + ")…"
                let offer = menu.addItem(withTitle: title, action: #selector(tryHiDPI), keyEquivalent: "")
                offer.target = self
                offer.representedObject = target
                offer.image = NSImage(systemSymbolName: "display", accessibilityDescription: nil)
            }
        }

        menu.addItem(.separator())
        menu.addItem(displaySettingsItem(panels: panels))

        // Brightness slider (only shown when the DDC service has been matched)
        if isActive && brightness.isAvailable {
            let identifiable = manager.brightnessTarget?.unit != nil
            let title = identifiable && displayedBrightness == nil ? "Set brightness to enable shortcuts" : "Brightness"
            menu.addItem(.sectionHeader(title: title))
            let sliderItem = NSMenuItem()
            let view = BrightnessSliderView(initial: displayedBrightness) { [weak self] value in
                self?.handleBrightnessSlider(value)
            }
            sliderItem.view = view
            menu.addItem(sliderItem)

            if identifiable {
                let shortcutsTitle = "Brightness Shortcuts: \(brightnessDownCombo.displayString)  \(brightnessUpCombo.displayString)"
                let shortcutsItem = NSMenuItem(title: shortcutsTitle,
                                               action: #selector(openShortcuts),
                                               keyEquivalent: "")
                shortcutsItem.target = self
                menu.addItem(shortcutsItem)
            }
        }

        menu.addItem(.separator())
        let restore = NSMenuItem(title: "Restore Window Positions",
                                 action: #selector(toggleWindowRestore(_:)), keyEquivalent: "")
        restore.target = self
        restore.state = preserveWindowPositions ? .on : .off
        menu.addItem(restore)
        if Self.isBundledApp && preserveWindowPositions {
            let access = menu.addItem(withTitle: "Allow Window Restoration…",
                                      action: #selector(requestWindowAccessIfNeeded), keyEquivalent: "")
            access.target = self
            access.toolTip = "Use Accessibility to move windows back to their original displays."
            access.isHidden = WindowPlacement.isAllowed
            accessMenuItem = access
        }

        // Auto-activate based on external display presence
        let autoManage = NSMenuItem(title: "Activate When Displays Connect",
                                    action: #selector(toggleAutoManage), keyEquivalent: "")
        autoManage.target = self
        autoManage.state = autoManageWithExternal ? .on : .off
        menu.addItem(autoManage)

        // Performance sampling to ~/Library/Logs/force-hidpi/perf-*.jsonl
        let perfItem = NSMenuItem(title: "Performance Logging", action: #selector(togglePerfLogging),
                                  keyEquivalent: "")
        perfItem.target = self
        perfItem.state = perfLogging ? .on : .off
        perfItem.toolTip = "Samples WindowServer CPU, GPU and power every 5s to \(PerfProfiler.logDirectory.path)"
        menu.addItem(perfItem)

        // Start at Login
        let loginItem = NSMenuItem(title: "Start at Login", action: #selector(toggleLoginItem), keyEquivalent: "")
        loginItem.target = self
        menu.addItem(loginItem)
        loginMenuItem = loginItem
        updateLoginMenuItem()

        let pause = appTriggers.makeMenuItem()
        pause.image = NSImage(systemSymbolName: "pause.circle", accessibilityDescription: nil)
        menu.addItem(pause)

        menu.addItem(.separator())

        let version = "\(Self.appVersion) (\(BuildVersion.build))"
        let about = NSMenuItem(title: "About ForceHiDPI-Multi \(version) — \(Self.runningCopy)",
                               action: #selector(showAbout), keyEquivalent: "")
        let path = Self.isBundledApp ? Bundle.main.bundleURL.path : CommandLine.arguments[0]
        about.toolTip = path
        if let upstream = Bundle.main.object(forInfoDictionaryKey: "ForceHiDPIUpstreamVersion") as? String {
            about.toolTip = "\(path)\nVersion \(version) • Developed by Jacques Amar at Amar Micro Inc.\nBased on Force HiDPI \(upstream) by Sam McLeod"
        }
        about.image = NSImage(systemSymbolName: "info.circle", accessibilityDescription: nil)
        about.target = self
        menu.addItem(about)
        #if SPARKLE
        if let updates {
            // Sparkle brings an existing offer forward or rechecks a deferred release.
            let check = menu.addItem(withTitle: updateTitle,
                                     action: #selector(SPUStandardUpdaterController.checkForUpdates(_:)),
                                     keyEquivalent: "")
            check.target = updates
            check.image = NSImage(systemSymbolName: "arrow.down.circle", accessibilityDescription: nil)
            updateAction = check
            let automatic = menu.addItem(withTitle: "Automatically Check for Updates",
                                         action: #selector(toggleUpdateChecks(_:)), keyEquivalent: "")
            automatic.target = self
            automaticChecks = automatic
        }
        #endif
        if let license = Bundle.main.url(forResource: "LICENSE", withExtension: nil) {
            let credits = menu.addItem(withTitle: "Credits and License…",
                                       action: #selector(showLicense(_:)), keyEquivalent: "")
            credits.target = self
            credits.representedObject = license
            credits.image = NSImage(systemSymbolName: "doc.text", accessibilityDescription: nil)
        }
        let background = menu.addItem(withTitle: "Read Sam McLeod’s Firmware Analysis…",
                                      action: #selector(openBlog), keyEquivalent: "")
        background.image = NSImage(systemSymbolName: "book", accessibilityDescription: nil)
        background.target = self

        let quit = NSMenuItem(title: "Quit ForceHiDPI-Multi", action: #selector(doQuit), keyEquivalent: "q")
        quit.target = self
        menu.addItem(quit)

        // macOS 27 can hide images assigned to menu items under the automatic policy.
        // Older SDKs and systems use the standard NSMenuItem image behavior.
        #if compiler(>=6.4)
        if #available(macOS 27.0, *) {
            for item in menu.items where item.image != nil {
                item.preferredImageVisibility = .visible
            }
        }
        #endif

        menu.delegate = self
        statusItem.menu = menu
    }

    // All asynchronous updates defer menu replacement until tracking ends.
    func menuWillOpen(_ menu: NSMenu) {
        #if SPARKLE
        updateAction?.title = updateTitle
        automaticChecks?.state = updates?.updater.automaticallyChecksForUpdates == true ? .on : .off
        #endif
        statusMenuOpen = true
        accessMenuItem?.isHidden = WindowPlacement.isAllowed
        updateLoginMenuItem()
    }

    func menuDidClose(_ menu: NSMenu) {
        statusMenuOpen = false
        let release = releasePendingMenuClose
        let reset = statusItemResetPending
        let rebuild = menuRebuildPending
        menuRebuildPending = false
        releasePendingMenuClose = false
        statusItemResetPending = false
        guard release || reset || rebuild else { return }
        // Let tracking fully unwind before the menu is swapped.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if reset { resetStatusItem() } else if rebuild { rebuildMenu() }
            if release && !appTriggers.isTriggered { handleAppTrigger(false) }
        }
    }

    // MARK: - Actions

    @objc private func manageDisplays() {
        DispatchQueue.main.async { [weak self] in self?.showManager() }
    }

    @objc private func tryHiDPI(_ sender: NSMenuItem) {
        guard let target = sender.representedObject as? DisplayTarget else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, !isActivating, !quitAfterRestore else { return }
            if let management { management.present(); return }
            let readings = manager.observations()
            var group = displayGroup(readings: readings)
            guard let live = readings.compactMap(\.selectableTarget).first(where: { $0.identity == target.identity }),
                  DisplayTarget.sameConfiguration([live], [target]),
                  group.includeForTrial(target.selector) else {
                showManager()
                return
            }
            // Use the panel's detected dimensions at 2×, independently
            // of the low-resolution desktop macOS picked on connection.
            var settings = overrides
            let tuning = (settings[target.selector] ?? defaults).fullResolution
            settings[target.selector] = tuning == defaults ? nil : tuning
            var choices = manager.nativeChoices
            choices.launchOverride = nil
            for row in group.connectedSelection { choices[row.selector] = row.native }
            startTrial(selection: group.selected, connected: group.connectedSelection.map(\.selector),
                       choices: choices, names: manager.displayNames, settings: settings, saveSelection: true)
        }
    }

    private func displayGroup(firstLaunch: Bool = false, readings: [PanelObservation]? = nil) -> DisplayGroup {
        let observations = readings ?? manager.observations()
        let panels = observations.compactMap(\.selectableTarget)
        let sources = manager.physicalIDsByVirtualID
        let main = sources[CGMainDisplayID()] ?? CGMainDisplayID()
        let selected = manager.selectors.map { selector in
            let matches = panels.filter { selector.matches($0.selector) }
            return matches.count == 1 ? matches[0].selector : selector
        }
        let automatic = selected.isEmpty && displaySetup == .accepted && !manager.allDisplaysManagedByOS
            ? StartupRouting.automatic(among: observations.compactMap(\.automaticTarget), current: manager.targetDisplay)?.selector : nil
        var seen = Set<DisplaySelector>()
        let options = (selected + panels.map(\.selector)).filter { seen.insert($0).inserted }
        let names = panels.map(\.name)
        var connections: [CGDirectDisplayID: String] = [:]
        for panel in panels { connections[panel.displayID] = panel.connection }
        let rows = options.map { selector -> ManagedDisplay in
            let panel = panels.first { $0.selector == selector }
            var name = panel?.name ?? monitorNames.offlineLabel(selector, aliases: manager.displayNames)
            if panel != nil && names.filter({ $0 == name }).count > 1 {
                name += " (\(selector.description.split(separator: ":").last?.suffix(6) ?? ""))"
            }
            let manual = panel.map { $0.requiresTrial } ?? false
            var mode = "Offline"
            var nativeFallback = false
            var detail = selector.description
            if let panel {
                let id = panel.displayID
                let source = sources.first { $0.value == id }?.key
                let virtual = source.flatMap { candidate in
                    CGDisplayMirrorsDisplay(id) == candidate || CGDisplayPrimaryDisplay(id) == candidate ? candidate : nil
                }
                let route: String
                if virtual != nil { route = "Virtual" }
                else if NativeHiDPI.isDirect(panel) { route = "Native" }
                else if CGDisplayIsInMirrorSet(id) != 0 { route = "Mirrored" }
                else { route = "Direct" }
                mode = DisplayRendering.label(for: virtual ?? id, route: route)
                nativeFallback = virtual != nil && manager.nativeChoices[selector]
                if let current = DesktopMode.current(virtual ?? id) {
                    let hz = current.hz > 0 ? String(format: " · %.2f Hz", current.hz) : ""
                    detail = "\(current.width) × \(current.height)\(hz)\n\(current.pixelsWide) × \(current.pixelsHigh) backing\n" + detail
                }
                if let observation = observations.first(where: { $0.identity.id == id }) {
                    if manager.targetIDs.contains(id) { detail += "\nBefore activation" }
                    detail += "\n" + observation.snapshot.details + "\n" + observation.reason
                }
                if manual {
                    mode += "\n" + panel.panelSize.dimensions
                    if !manager.targetIDs.contains(id) { mode += " · Manual" }
                }
                if let port = connections[id] { detail += "\n" + port }
            }
            return ManagedDisplay(selector: selector, name: name, connected: panel != nil,
                                  main: panel?.displayID == main, mode: mode, detail: detail,
                                  tuning: overrides[selector] ?? defaults,
                                  use: (firstLaunch && !manual) || selected.contains(selector) || automatic == selector,
                                  custom: manager.displayNames[selector] ?? "",
                                  native: manual && !selected.contains(selector) ? false : manager.nativeChoices[selector],
                                  nativeFallback: nativeFallback, panel: panel)
        }
        let hardware = StartupRouting.analysisKey(panels: panels, connections: connections, sources: Set(sources.keys))
        let primary = panels.first { $0.displayID == main }?.selector.description ?? String(main)
        let key = StartupRouting.digest(hardware + "|" + primary)
        var group = DisplayGroup(rows: rows, configuration: key)
        group.monitorChanged = monitorChanged
        let managed = Set(panels.map(\.displayID)).union(sources.keys)
        for id in (NativeHiDPI.Inventory.current()?.online ?? []).subtracting(managed).sorted() {
            let screen = NSScreen.screens.first {
                ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == id
            }
            let observation = observations.first { $0.identity.id == id }
            let name = screen?.localizedName ?? observation?.identity.name ?? "Display \(id)"
            let reason: String
            if let observation {
                reason = observation.reason + "\n" + observation.snapshot.details
            } else {
                reason = CGDisplayIsBuiltin(id) != 0 ? "Built-in display" : "Unavailable"
            }
            let status = DisplayRendering.label(for: id, route: "macOS")
            group.otherDisplays.append((name + (id == main ? " • Main" : ""), status + "\n" + reason))
        }
        return group
    }

    private func showManager(firstLaunch: Bool = false) {
        if let management { management.refresh(displayGroup()); management.present(); return }
        guard !isActivating else { return }
        let group = displayGroup(firstLaunch: firstLaunch)
        let controller = ManageDisplaysWindow(group: group)
        management = controller
        controller.onClose = { [weak self] in
            guard let self else { return }
            management = nil
            if monitorChanged {
                monitorChanged = false
                setStatusIcon(isActivating ? .activating : (isActive ? .active : .inactive))
            }
            rebuildMenu()
        }
        controller.onApply = { [weak self] draft in
            guard let self, !self.isActivating else { return false }
            let live = self.displayGroup()
            guard draft.configuration == live.configuration else {
                self.management?.refresh(live, message: "Displays changed. Review your choices and apply again.")
                return false
            }
            self.applyDisplays(draft, original: live, firstLaunch: firstLaunch)
            return true
        }
        controller.onAnalyze = { [weak self] draft in self?.confirmAnalysis(draft) }
        controller.onStop = { [weak self] in self?.analysis?.cancelled = true }
        rebuildMenu()
        controller.present()
    }

    private func applyDisplays(_ draft: DisplayGroup, original: DisplayGroup, firstLaunch: Bool) {
        let selection = draft.selected
        let connected = draft.connectedSelection.map(\.selector)
        let targets = manager.selectableDisplays()
        var choices = manager.nativeChoices
        choices.launchOverride = nil
        for row in draft.rows where row.connected { choices[row.selector] = row.native }
        let requested = targets.filter { connected.contains($0.selector) }
        if !requested.isEmpty && eligible(requested, choices: choices).count != requested.count &&
            (requested.contains(where: { $0.requiresTrial }) || displaySetup != .pending ||
             !savedDisplaySelection.isEmpty || isActive) {
            var names = manager.displayNames
            for row in draft.rows where row.connected {
                names[row.selector] = row.custom
            }
            startTrial(selection: selection, connected: connected, choices: choices, names: names,
                       settings: overrides, saveSelection: true)
            return
        }
        let edits = draft.rows.filter { $0.connected && manager.nativeChoices[$0.selector] != $0.native }
        let routingChanged = draft.previewingLayout || edits.contains { selection.isEmpty || $0.use }
        if !edits.isEmpty {
            manager.nativeChoices.launchOverride = nil
            for row in edits { manager.nativeChoices[row.selector] = row.native }
        }
        for row in draft.rows where row.connected { manager.displayNames[row.selector] = row.custom }
        let selectionChanged = selection != original.selected || (firstLaunch && !isActive)
        manager.allDisplaysManagedByOS = selection.isEmpty
        if selectionChanged || manager.selectors.isEmpty || !manager.allowMissingSelections {
            savedDisplaySelection = selection
            manager.selectors = selection
            manager.allowMissingSelections = true
        }
        savePrefs()
        if connected.isEmpty {
            pendingStartup?.cancel()
            pendingStartup = nil
            suspendedForApp = false
            activationFailure = nil
            trialNotice = nil
            if isActive { toggleActive() } else { showInactiveStatus() }
            // An offline selection remains eligible at its own dock.
            manuallyDeactivated = selection.isEmpty
        } else if (selectionChanged || routingChanged) && isActive {
            reactivate(automatic: false)
        } else if !isActive && !appTriggers.isTriggered &&
                    (displaySetup == .pending || selectionChanged || routingChanged || activationFailure != nil) {
            activateFromMenu()
        } else { rebuildMenu() }
    }

    private func confirmAnalysis(_ draft: DisplayGroup) {
        guard !isActivating, let controller = management, controller.window != nil else { return }
        let panels = draft.connectedSelection
        guard !panels.isEmpty else { return }
        let included = Set(panels.map(\.selector))
        guard manager.routes.allSatisfy({ included.contains($0.target.selector) }) else {
            controller.finished("Apply your macOS choices before testing so those displays stay outside the analysis.")
            return
        }
        let session = AnalysisSession(group: panels.map(\.selector), key: draft.analysisKey,
                                      main: panels.first(where: \.main)?.selector,
                                      defaults: defaults, overrides: overrides)
        let alert = NSAlert()
        alert.messageText = "Test \(session.plans.count) display layouts?"
        alert.informativeText = """
        Your screens will go dark and come back on several times. Windows, Spaces and HDR may change. Save your work first.

        Multi will read physical refresh and HDR capabilities before testing Native and Virtual combinations on managed displays using your current scale and refresh settings, then try to restore the starting layout. Displays set to macOS are excluded. You can stop between tests. Nothing is applied permanently.
        """
        alert.addButton(withTitle: "Begin Analysis")
        alert.addButton(withTitle: "Cancel").keyEquivalent = "\u{1b}"
        guard alert.presentInFront() == .alertFirstButtonReturn else { return }
        Task { @MainActor in await self.analyze(session, configuration: draft.configuration) }
    }

    private func analyze(_ session: AnalysisSession, configuration: String) async {
        guard let controller = management else { return }
        guard !isActivating, !appTriggers.isTriggered, !quitAfterRestore, physicalRestoreTimer == nil,
              manager.routes.allSatisfy({ session.group.contains($0.target.selector) }),
              displayGroup().configuration == configuration,
              defaults == session.defaults, overrides == session.overrides,
              !isActive || manager.allDesktopsReady else {
            controller.finished("The display layout changed or Multi is busy. Please try again.")
            return
        }
        let wasActive = isActive
        // Compare physical panels across the entire operation, including restoration.
        let initialHDR = manager.selectableDisplays().compactMap { panel -> (DisplayTarget, Bool)? in
            DisplayManager.panelHDR(panel.displayID).map { (panel, $0) }
        }
        let wasHybrid = manager.hybridActive
        let previous = manager.routes
        let snapshot = captureWindowPositions()
        analysis = session
        isActivating = true
        isActive = false
        pendingStartup?.cancel()
        pendingStartup = nil
        pendingNativeReassessment?.cancel()
        pendingColourRematch?.cancel()
        cancelTargetLoss()
        invalidateBrightness()
        setStatusIcon(.activating)
        rebuildMenu()
        controller.progress("Preparing displays…")
        if wasActive {
            appTriggers.noteTeardown()
            manager.deactivate()
            await AnalysisSession.settle()
        }
        var message: String
        do {
            let result = try await session.run { index, count in
                controller.progress("Testing layout \(index) of \(count)…")
            }
            if session.cancelled { throw AnalysisSession.Failure.cancelled }
            try result.save()
            message = result.best == nil ? "No combination could be verified." :
                "Analysis complete. Use Recommended to preview the best verified layout."
        } catch AnalysisSession.Failure.cancelled {
            message = "Analysis stopped. Previous results kept."
        } catch AnalysisSession.Failure.timeout {
            message = "Analysis timed out. Previous results kept."
        } catch AnalysisSession.Failure.changed {
            message = "Analysis stopped because the starting layout could not be verified."
        } catch {
            message = "Couldn’t save analysis results."
        }
        controller.progress("Restoring displays…")
        if wasActive && !terminateAfterAnalysis && !suspendWhenActivated && !appTriggers.isTriggered {
            isActive = await manager.restoreAfterAnalysis(previous, wasHybrid: wasHybrid, defaults: defaults, overrides: overrides)
            if !isActive || !manager.allDesktopsReady || manager.routes.map(\.native) != previous.map(\.native) {
                message = "Couldn’t restore every previous route. Check the current modes before applying."
            }
        }
        analysis = nil
        isActivating = false
        if suspendWhenActivated || appTriggers.isTriggered {
            suspendWhenActivated = false
            suspendedForApp = wasActive
            appTriggers.noteTeardown()
            if isActive { manager.deactivate(); isActive = false }
            appTriggers.acknowledgeHolds()
        }
        activationCompletedAt = Date()
        if isActive {
            refreshBrightnessService()
            scheduleColourRematch()
            scheduleNativeReassessment()
        }
        restoreWindowPositions(snapshot)
        resetStatusItem()
        let restored = displayGroup()
        if restored.configuration != configuration {
            message = "The display setup changed. Check the current modes before applying."
        }
        let connected = manager.selectableDisplays()
        for (panel, before) in initialHDR {
            guard let current = connected.first(where: { $0.selector == panel.selector && $0.displayID == panel.displayID }),
                  let after = DisplayManager.panelHDR(current.displayID), before != after else { continue }
            message += " HDR turned \(after ? "on" : "off") on \(manager.displayNames.label(for: current))."
        }
        controller.finished(message, group: restored)
        if terminateAfterAnalysis { NSApp.reply(toApplicationShouldTerminate: true) }
    }

    @objc private func toggleWindowRestore(_ sender: NSMenuItem) {
        preserveWindowPositions.toggle()
        if preserveWindowPositions {
            requestWindowAccessIfNeeded()
        } else {
            pendingWindowRestore?.cancel()
            pendingWindowRestore = nil
            permissionRequestDeadline = nil
        }
        savePrefs()
        rebuildMenu()
    }

    private var needsWindowAccess: Bool {
        Self.isBundledApp && preserveWindowPositions && !WindowPlacement.isAllowed
    }

    private func offerWindowAccessOnFirstActivation() {
        guard isFirstActivation else { return }
        isFirstActivation = false
        guard needsWindowAccess, preferences.claimWindowAccessOffer() else { return }

        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = "Enable Window Restoration?"
        alert.informativeText = """
        ForceHiDPI-Multi needs Accessibility access to return windows to their original displays after a switch.

        Choose Not Now to continue without restoring windows. You can choose Allow Window Restoration… from the menu later.
        """
        alert.addButton(withTitle: "Open System Settings")
        alert.addButton(withTitle: "Not Now").keyEquivalent = "\u{1b}"
        if alert.presentInFront() == .alertFirstButtonReturn {
            requestWindowAccessIfNeeded()
        }
    }

    @objc private func requestWindowAccessIfNeeded() {
        guard needsWindowAccess else { return }
        permissionRequestDeadline = Date().addingTimeInterval(60)
        // Request access so a copy removed from the list can appear again.
        // macOS may suppress its own dialog after a previous denial.
        WindowPlacement.requestAccess()
        openSettingsPane("com.apple.preference.security?Privacy_Accessibility")
    }

    private func reportFailure(_ reason: String, alert: Bool) {
        activationFailure = reason
        guard alert else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.windowSettleDelay) { [weak self] in
            guard let self, !self.quitAfterRestore, self.activationFailure == reason,
                  !self.isActivating, !self.appTriggers.isTriggered else { return }
            let alert = NSAlert()
            alert.messageText = "Couldn’t activate HiDPI"
            alert.informativeText = reason
            alert.presentInFront()
        }
    }

    private func activateFromMenu() {
        guard !isActive, !isActivating else { return }
        manuallyDeactivated = false
        failedJoin = nil
        resolutionRepair = ResolutionRepair()
        recovery = DisplayRecovery()
        failures = ActivationFailures()
        activate(automatic: false)
    }

    private func captureWindowPositions(onlyOn panel: CGDirectDisplayID? = nil) -> WindowPlacement? {
        physicalRestoreTimer?.invalidate()
        physicalRestoreTimer = nil
        pendingWindowRestore?.cancel()
        pendingWindowRestore = nil
        let allowed = WindowPlacement.isAllowed
        if allowed { permissionRequestDeadline = nil }
        guard preserveWindowPositions, allowed ||
              (permissionRequestDeadline.map { $0 > Date() } ?? false) else { return nil }
        return WindowPlacement.capture(physicalIDsByVirtualID: manager.physicalIDsByVirtualID, onlyOn: panel)
    }

    private func restoreWindowPositions(_ snapshot: WindowPlacement?, afterActivation: Bool = false) {
        guard let snapshot else { return }
        let deadline = afterActivation ? permissionRequestDeadline : nil
        guard deadline != nil || WindowPlacement.isAllowed else { return }
        scheduleWindowRestore(snapshot, mapping: manager.physicalIDsByVirtualID,
                              afterActivation: afterActivation, attempts: 5, permissionDeadline: deadline)
    }

    private static let windowSettleDelay: TimeInterval = 0.6

    private func scheduleWindowRestore(_ snapshot: WindowPlacement,
                                       mapping: [CGDirectDisplayID: CGDirectDisplayID],
                                       afterActivation: Bool, attempts: Int,
                                       permissionDeadline: Date?, permissionBaseline: WindowPlacement? = nil) {
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            pendingWindowRestore = nil
            guard preserveWindowPositions, manager.physicalIDsByVirtualID == mapping else { return }

            if manager.allDesktopsReady && !WindowPlacement.isAllowed {
                guard let permissionDeadline, Date() < permissionDeadline else {
                    WindowPlacement.report("Window positions were not restored because Accessibility access was unavailable")
                    return
                }
                let baseline = permissionBaseline ?? WindowPlacement.capture(
                    physicalIDsByVirtualID: mapping, reportCapture: false
                )
                scheduleWindowRestore(snapshot, mapping: mapping, afterActivation: afterActivation,
                                      attempts: attempts, permissionDeadline: permissionDeadline,
                                      permissionBaseline: baseline)
                return
            }

            let positions = permissionBaseline.map {
                snapshot.keepingWindowsUnmoved(since: $0, physicalIDsByVirtualID: mapping)
            } ?? snapshot
            if manager.allDesktopsReady && positions.restore(physicalIDsByVirtualID: mapping) {
                if afterActivation {
                    recheckWindowPanels(positions, mapping: mapping)
                }
            } else if attempts > 1 {
                scheduleWindowRestore(snapshot, mapping: mapping, afterActivation: afterActivation,
                                      attempts: attempts - 1, permissionDeadline: permissionDeadline,
                                      permissionBaseline: permissionBaseline)
            } else {
                WindowPlacement.report("Window positions could not be restored to the final display layout")
            }
        }
        pendingWindowRestore = work
        // Let WindowServer publish all screens, then give the system prompt time if needed.
        let delay: TimeInterval = permissionBaseline == nil ? Self.windowSettleDelay : 1.5
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func recheckWindowPanels(_ positions: WindowPlacement,
                                     mapping: [CGDirectDisplayID: CGDirectDisplayID]) {
        let started = ProcessInfo.processInfo.systemUptime
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            pendingWindowRestore = nil
            guard isActive, !isActivating, !quitAfterRestore, preserveWindowPositions,
                  manager.physicalIDsByVirtualID == mapping, manager.allDesktopsReady,
                  CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .leftMouseDragged)
                      >= ProcessInfo.processInfo.systemUptime - started else { return }
            _ = positions.restore(physicalIDsByVirtualID: mapping, wrongPanelOnly: true)
        }
        pendingWindowRestore = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.windowSettleDelay, execute: work)
    }

    private func activate(restoring snapshot: WindowPlacement? = nil, automatic: Bool = true) {
        guard !quitAfterRestore else { return }
        let previous = previousDesktop
        previousDesktop = nil
        let manual = !automatic || explicitLaunch
        if routeTrialIfNeeded(automatic: automatic) {
            restoreWindowPositions(snapshot)
            return
        }
        pendingStartup?.cancel()
        pendingStartup = nil
        startupDeadline = nil
        suspendedForApp = false
        cancelTargetLoss()
        isActivating = true
        let startingDisplays = onlineDisplays
        // A rebuild captures immediately before tearing down its current mirrors.
        // For a new activation, use only the windows visible right now.
        let windowPositions = snapshot ?? captureWindowPositions()
        setStatusIcon(.activating)
        rebuildMenu()
        // A manual Activate takes HDR from System Settings as it is now.
        manager.activate(defaults: defaults, overrides: overrides, approval: activationApproval,
                         intent: manual ? .manual : .automatic,
                         returningHDR: manual ? [:] : displayMemory.savedHDR(for: departed)) { [weak self] success in
            guard let self else { return }
            self.failures.record(success: success, online: startingDisplays ?? self.onlineDisplays ?? [],
                                 automatic: automatic)
            if success {
                self.activationFailure = nil
            } else {
                self.activationFailure = self.manager.lastError ?? "Couldn’t verify the requested desktops."
                self.appTriggers.noteTeardown()
            }
            if !success, let previous, let attempted = self.activationApproval,
               attempted != previous, !self.suspendWhenActivated {
                self.restoreSurvivors(previous, failed: attempted, windows: windowPositions, manual: manual)
                return
            }
            if let reason = self.activationFailure { self.reportFailure(reason, alert: manual) }
            let confirm = success && self.activationApproval == nil &&
                self.manager.routes.allSatisfy { !$0.target.requiresTrial } &&
                self.displaySetup.needsConfirmation &&
                !(self.suspendWhenActivated && self.appTriggers.isTriggered)
            if confirm {
                // An interrupted trial must not repeat at the next login.
                self.rememberDisplaySetup(.reverted)
            }
            let finish = { [weak self] in
                self?.finishActivation(success, confirm: confirm, windowPositions: windowPositions)
            }
            // The modal alert blocks main-queue restores. Let WindowServer settle
            // before presenting it, but never wait for an Accessibility grant.
            if confirm && windowPositions != nil && WindowPlacement.isAllowed {
                DispatchQueue.main.asyncAfter(deadline: .now() + Self.windowSettleDelay) { finish() }
            } else {
                finish()
            }
        }
    }

    private func finishActivation(_ success: Bool, confirm: Bool, windowPositions: WindowPlacement?) {
        var previewed = false
        if confirm {
            let decision = DisplayConfirmation.review(restoreWindows: {
                guard self.preserveWindowPositions, self.manager.allDesktopsReady,
                      !self.suspendWhenActivated, let windowPositions else { return false }
                return windowPositions.restore(physicalIDsByVirtualID: self.manager.physicalIDsByVirtualID)
            }, ask: {
                DisplayConfirmation.ask {
                    self.manager.allDesktopsReady && !self.suspendWhenActivated
                }
            })
            guard case let .keep(restored) = decision else {
                manuallyDeactivated = true
                suspendedForApp = false
                isActive = false
                deactivateRestoring(windowPositions)
                isActivating = false
                suspendWhenActivated = false
                appTriggers.acknowledgeHolds()
                invalidateBrightness()
                showInactiveStatus()
                return
            }
            rememberDisplaySetup(.accepted)
            // Keep any manual adjustments made during the trial.
            previewed = restored
        }
        isActivating = false
        isActive = success
        if success {
            departed.subtract(manager.routes.map(\.target.selector))
            restoreArrangement()
            verifyRecoveryAfterSettling()
            scheduleNativeReassessment()
            scheduleColourRematch()
        }
        activationCompletedAt = Date()
        // The trigger may have ended mid-activation (game killed from
        // Steam); suspending then would only cycle the displays again.
        if suspendWhenActivated {
            suspendWhenActivated = false
            if appTriggers.isTriggered {
                suspendedForApp = true
                if success {
                    suspendForApp()
                    restoreWindowPositions(windowPositions)
                    appTriggers.acknowledgeHolds()
                    return
                }
                appTriggers.acknowledgeHolds()
            }
        }
        invalidateBrightness()
        if success {
            refreshBrightnessService()
            if manager.allowMissingSelections, !manager.selectors.isEmpty,
               let live = configuration(manager.routes.map(\.target), choices: manager.nativeChoices, settings: overrides) {
                do { try remember(live) } catch {
                    trialNotice = "Couldn’t save monitor approval. Review settings before reconnecting."
                }
            }
        }
        if !previewed { restoreWindowPositions(windowPositions, afterActivation: success) }
        management?.refresh(displayGroup())
        setStatusIcon(success ? .active : .inactive)
        rebuildMenu()
        if success && activationFailure == nil { offerWindowAccessOnFirstActivation() }
    }

    private func rememberDisplaySetup(_ state: DisplaySetup) {
        displaySetup = state
        guard !preferences.saveDisplaySetup(state) else { return }
        NSLog("Could not save display confirmation on this Mac")
        DispatchQueue.main.async {
            let alert = NSAlert()
            alert.messageText = "Couldn’t save your display choice"
            alert.informativeText = "Your choice applies to this session. Multi may ask again next time."
            alert.presentInFront()
        }
    }

    @objc private func toggleActive() {
        if isActive {
            activationFailure = nil
            trialNotice = nil
        }
        suspendedForApp = false
        if isActive {
            let windowPositions = captureWindowPositions()
            manuallyDeactivated = true
            cancelTargetLoss()
            isActive = false
            deactivateRestoring(windowPositions)
            invalidateBrightness()
            showInactiveStatus()
        } else {
            activateFromMenu()
        }
    }

    @objc private func toggleAutoManage() {
        autoManageWithExternal.toggle()
        rebuildMenu()
    }

    @objc private func togglePerfLogging() {
        perfLogging.toggle()
        rebuildMenu()
    }

    @objc private func openDisplaySettings() {
        openSettingsPane("com.apple.Displays-Settings.extension")
    }

    private func openSettingsPane(_ pane: String) {
        // Fall back to System Settings if macOS no longer handles a pane URL.
        let workspace = NSWorkspace.shared
        if let url = URL(string: "x-apple.systempreferences:" + pane),
           workspace.open(url) { return }
        if let settings = workspace.urlForApplication(withBundleIdentifier: "com.apple.systempreferences") {
            workspace.openApplication(at: settings, configuration: .init())
        }
    }

    private func changeDisplaySetting(_ title: String, resizing panel: CGDirectDisplayID? = nil,
                                      apply: @escaping @MainActor () async -> Bool) {
        guard isActive, !isActivating, targetLossStartedAt == nil else { return }
        let windows = panel.flatMap { captureWindowPositions(onlyOn: $0) }
        isActivating = true
        pendingColourRematch?.cancel()
        rebuildMenu()
        Task { @MainActor in
            let success = await apply()
            guard !quitAfterRestore else { return }
            management?.refresh(displayGroup())
            isActivating = false
            scheduleColourRematch()
            activationCompletedAt = Date()
            if suspendWhenActivated {
                suspendWhenActivated = false
                if appTriggers.isTriggered {
                    suspendForApp()
                    appTriggers.acknowledgeHolds()
                    return
                }
            }
            // A failed source replacement can also lose its rollback. The
            // selection still exists, even in Virtual Only. Rebuild it once.
            if !success && manager.hasMissingSource, let targets = manager.findTargets() {
                rebuildAutomatically(for: targets, reason: "lost virtual source")
                return
            }
            rebuildMenu()
            restoreWindowPositions(windows)
            if manager.findTargets() == nil { beginTargetLoss() }
            if !success {
                let alert = NSAlert()
                alert.messageText = "Could not change \(title)"
                alert.informativeText = "macOS did not confirm the requested mode. Check Displays for the current settings."
                alert.presentInFront()
            }
        }
    }

    @objc private func toggleSDR(_ sender: NSMenuItem) {
        editTuning(sender, title: "SDR compositing") { $0.compositeSDR.toggle() }
    }

    @objc private func setScale(_ sender: NSMenuItem) {
        editTuning(sender, title: "scale") { $0.scale = Double(sender.tag) / 100 }
    }

    @objc private func setRefreshRate(_ sender: NSMenuItem) {
        editTuning(sender, title: "refresh rate") {
            $0.matchDisplay = false
            $0.refresh = Double(sender.tag)
        }
    }

    @objc private func matchDisplayRate(_ sender: NSMenuItem) {
        editTuning(sender, title: "refresh rate") {
            $0.matchDisplay = true
            $0.refresh = 60
        }
    }

    @objc private func resetRefreshRate(_ sender: NSMenuItem) {
        editTuning(sender, title: "refresh rate") {
            $0.matchDisplay = false
            $0.refresh = defaults.refresh
        }
    }

    @objc private func resetTuning(_ sender: NSMenuItem) {
        editTuning(sender, title: "display settings", reset: true) { $0 = defaults }
    }

    private func editTuning(_ sender: NSMenuItem, title: String, reset: Bool = false,
                            edit: (inout DisplayTuning) -> Void) {
        guard !isActivating else { return }
        let selector = (sender.representedObject as? String).flatMap { DisplaySelector($0) }
        let active = isActive
        let target: DisplayTarget?
        if let selector {
            let candidates = active ? manager.virtualTargets : (manager.findTargets() ?? [])
            guard let panel = candidates.first(where: { $0.selector == selector }),
                  active || (panel.unit != nil && !panel.sharedSelector) else { return }
            target = panel
        } else {
            guard !active, sender.representedObject == nil else { return }
            target = nil
        }
        let old = selector.flatMap { manager.activeTuning(for: $0) ?? overrides[$0] } ?? defaults
        var next = old
        edit(&next)
        guard next != old || reset else { return }
        if next.refreshKey != old.refreshKey {
            if next.matchDisplay {
                guard let target, confirmHighRefreshRate(next.resolvedRate(for: target), matching: true) else { return }
            } else if next.refresh > 60 && !confirmHighRefreshRate(next.refresh) { return }
        }
        guard active == isActive, !isActivating, !quitAfterRestore else { return }
        guard let selector, let target else {
            defaults = next
            savePrefs()
            rebuildMenu()
            return
        }
        if !active {
            // Editing a saved preference never approves a new physical timing.
            // Activation still goes through the normal reversible trial.
            guard manager.findTargets()?.contains(where: { $0.identity == target.identity }) == true,
                  (try? preferences.trialState()?.pending == nil) == true else {
                trialNotice = "Review the display setup before changing its saved rate."
                rebuildMenu()
                return
            }
            overrides[selector] = next == defaults ? nil : next
            savePrefs()
            management?.refresh(displayGroup())
            rebuildMenu()
            return
        }
        changeDisplaySetting(title, resizing: next.scale != old.scale ? target.displayID : nil) {
            guard await self.manager.changeTuning(next, for: selector) else { return false }
            var settings = self.overrides
            settings[selector] = reset || next == self.defaults ? nil : next
            if let panel = self.configuration([target], choices: self.manager.nativeChoices, settings: settings) {
                do {
                    let tuning = Dictionary(uniqueKeysWithValues: settings.map { ($0.key.description, $0.value.plist) })
                    try self.remember(panel, changes: ["displayTuning": tuning])
                } catch {
                    _ = await self.manager.changeTuning(old, for: selector)
                    self.trialNotice = "Couldn’t save the change. Check the current display mode."
                    return false
                }
            } else {
                self.overrides = settings
                self.savePrefs()
                return true
            }
            self.overrides = settings
            return true
        }
    }

    /// The mirror path composites the full backing surface every frame.
    /// Raising the refresh rate can increase WindowServer GPU load.
    /// Make the user opt in.
    private func confirmHighRefreshRate(_ hz: Double, matching: Bool = false) -> Bool {
        let alert = NSAlert()
        let rate = PanelCapabilities.formatHz(hz) + " Hz"
        alert.messageText = matching ? "Use the starting rate at each activation?" : "Switch to \(rate)?"
        let explanation = matching
            ? "The virtual desktop will use a fixed rate (currently \(rate)), even with variable refresh. If the rate is unknown, Multi uses 60 Hz. "
            : "The monitor’s refresh rate is controlled separately by macOS. "
        alert.informativeText = explanation + "Higher virtual rates can increase GPU load."
        alert.alertStyle = .warning
        alert.addButton(withTitle: matching ? "Match Starting Rate" : "Use \(rate)")
        alert.addButton(withTitle: "Cancel")
        return alert.presentInFront() == .alertFirstButtonReturn
    }

    /// Format a scale factor for display, dropping unnecessary trailing zeros.
    private static func formatScale(_ s: Double) -> String {
        s.truncatingRemainder(dividingBy: 1) == 0
            ? "\(Int(s))x"
            : "\(String(format: "%g", s))x"
    }

    private func rebuildAutomatically(for targets: [DisplayTarget], reason: String) {
        let wasPaused = recovery.paused
        guard recovery.claim(targets) else {
            if !wasPaused {
                NSLog("ForceHiDPI-Multi: stopped repeated automatic rebuild (%@)", reason)
                rebuildMenu()
            }
            return
        }
        NSLog("ForceHiDPI-Multi: rebuilding automatically (%@)", reason)
        reactivate(automatic: true)
    }

    // Verify beyond the dock/wake settling window. A timer never initiates
    // another attempt or clears a pause after repeated rebuilds.
    private func verifyRecoveryAfterSettling() {
        pendingStabilityCheck?.cancel()
        guard recovery.needsVerification else { return }
        let check = DispatchWorkItem { [weak self] in
            guard let self, isActive, !isActivating, !quitAfterRestore,
                  targetLossStartedAt == nil, pendingRebind == nil,
                  manager.findTargets()?.map(\.displayID) == manager.targetIDs,
                  manager.allDesktopsReady else { return }
            recovery.verifiedStable()
        }
        pendingStabilityCheck = check
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.targetLossGraceAfterWake, execute: check)
    }

    /// Tear down and re-establish the virtual display with current settings.
    /// Inserts a delay between deactivate and activate so the display system
    /// has time to settle (findTargets relies on accurate display enumeration).
    private func reactivate(automatic: Bool) {
        pendingStabilityCheck?.cancel()
        if !automatic { recovery = DisplayRecovery() }
        previousDesktop = nil
        if manager.allowMissingSelections, !manager.selectors.isEmpty {
            previousDesktop = configuration(manager.routes.map(\.target), choices: manager.nativeChoices, settings: overrides)
        }
        cancelTargetLoss()
        // While a returning monitor waits to be joined, macOS makes it the
        // main display and windows land on the wrong panels. Restore from the
        // last settled sample instead of that interim placement.
        let settled = automatic && isJoining ? windowMemory.windows : [:]
        isActivating = true
        var windowPositions = captureWindowPositions()
        if windowPositions != nil, !settled.isEmpty { windowPositions = WindowPlacement(settled) }
        setStatusIcon(.activating)
        rebuildMenu()
        appTriggers.noteTeardown()
        invalidateBrightness()
        noteDepartedPanels()
        manager.deactivate()
        isActive = false
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
            guard let self else { return }
            // A listed app launched while settling: stay down rather than
            // build the virtual display only to tear it straight back down.
            let stayDown = suspendWhenActivated && appTriggers.isTriggered
            suspendWhenActivated = false
            if stayDown {
                previousDesktop = nil
                isActivating = false
                suspendedForApp = true
                setStatusIcon(.inactive)
                rebuildMenu()
                restoreWindowPositions(windowPositions)
                appTriggers.acknowledgeHolds()
                return
            }
            activate(restoring: windowPositions, automatic: automatic)
        }
    }

    // MARK: - Brightness

    private var displayedBrightness: Float? {
        guard let target = manager.brightnessTarget else { return nil }
        return brightnessSetting.restored(for: target.selector)
    }

    private func handleBrightnessSlider(_ value: Float) {
        guard isActive, brightness.isAvailable, let target = manager.brightnessTarget else { return }
        let wasUnknown = displayedBrightness == nil
        brightnessSetting = BrightnessSetting(panel: target.selector, level: max(0, min(1, value)))
        if wasUnknown, displayedBrightness != nil {
            registerHotKeys()
            rebuildMenu()
        }
        brightness.setBrightness(brightnessSetting.level)
        schedulePrefsSave()
    }

    /// Coalesce preference updates so a slider drag at 60Hz produces one save, not
    /// sixty. 300ms matches the feel of a user "settling" on a value.
    private func schedulePrefsSave() {
        pendingSave?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.savePrefs() }
        pendingSave = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: work)
    }

    private func stepBrightness(by delta: Float) {
        guard isActive, brightness.isAvailable, let target = manager.brightnessTarget else { return }
        guard let new = brightnessSetting.stepped(for: target.selector, by: delta) else { return }
        brightnessSetting = BrightnessSetting(panel: target.selector, level: new)
        brightness.setBrightness(new)
        savePrefs()
        // Reflect the change in any open menu slider immediately.
        if let menu = statusItem?.menu {
            for item in menu.items {
                if let view = item.view as? BrightnessSliderView {
                    view.setValue(new)
                    break
                }
            }
        }
    }

    func registerHotKeys() {
        // Release both registrations before reusing either shortcut.
        brightnessUpHotKey = nil
        brightnessDownHotKey = nil
        guard isActive, brightness.isAvailable, displayedBrightness != nil else { return }
        brightnessUpHotKey = HotKey(combo: _brightnessUpCombo) { [weak self] in
            self?.stepBrightness(by: Self.brightnessStep)
        }
        brightnessDownHotKey = HotKey(combo: _brightnessDownCombo) { [weak self] in
            self?.stepBrightness(by: -Self.brightnessStep)
        }
    }

    @objc private func openShortcuts() {
        if shortcutWindowController == nil {
            shortcutWindowController = ShortcutWindowController(delegate: self)
        }
        shortcutWindowController?.show()
    }

    // MARK: - Login item

    private static let plistName = StandaloneAgent.label + ".plist"
    private static let launchAgentDir = URL.libraryDirectory
        .appendingPathComponent("LaunchAgents")
    private static let plistPath = launchAgentDir.appendingPathComponent(plistName)

    private var legacyLoginItemExists: Bool {
        StandaloneAgent.owns(Self.plistPath)
    }

    private func updateLoginMenuItem() {
        guard let item = loginMenuItem else { return }
        item.toolTip = nil
        item.isEnabled = !removingLegacyAgent
        if Self.isBundledApp && !legacyLoginItemExists {
            let status = SMAppService.mainApp.status
            item.title = status == .requiresApproval ? "Approve Start at Login…" : "Start at Login"
            item.state = status == .enabled ? .on : (status == .requiresApproval ? .mixed : .off)
        } else {
            item.title = Self.isBundledApp ? "Start at Login (Legacy)" : "Start at Login"
            item.state = legacyLoginItemExists ? .on : .off
            if Self.isBundledApp {
                item.toolTip = "Turn off the existing LaunchAgent to use the macOS login item."
            }
        }
    }

    @objc private func toggleLoginItem() {
        guard !removingLegacyAgent else { return }
        if Self.isBundledApp && !legacyLoginItemExists {
            toggleAppLoginItem()
        } else {
            toggleLegacyLoginItem()
        }
    }

    private func toggleAppLoginItem() {
        let service = SMAppService.mainApp
        do {
            switch service.status {
            case .enabled:
                try service.unregister()
            case .requiresApproval:
                SMAppService.openSystemSettingsLoginItems()
            default:
                try service.register()
                savedDisplaySelection = manager.selectors
                savePrefs()
                if service.status == .requiresApproval {
                    SMAppService.openSystemSettingsLoginItems()
                }
            }
        } catch {
            let message = error.localizedDescription
            print("error: could not change Start at Login: \(message)")
            DispatchQueue.main.async {
                let alert = NSAlert()
                alert.messageText = "Could not change Start at Login"
                alert.informativeText = message
                alert.presentInFront()
            }
        }
        updateLoginMenuItem()
    }

    // SMAppService.mainApp needs a bundle. Only the standalone executable
    // can create a legacy agent. The app can remove one for migration.
    private func toggleLegacyLoginItem() {
        do {
            if legacyLoginItemExists {
                try StandaloneAgent.disable(Self.plistPath) { [weak self] unloaded in
                    guard let self else { return }
                    self.removingLegacyAgent = false
                    self.rebuildMenu()
                    if !unloaded {
                        let alert = NSAlert()
                        alert.messageText = "Start at Login is off"
                        alert.informativeText = "The current job may still be running until you log out."
                        alert.presentInFront()
                    }
                }
                removingLegacyAgent = true
            } else if !Self.isBundledApp {
                let binary = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
                let log = URL.libraryDirectory.appendingPathComponent("Logs/force-hidpi-multi.log")
                let agent: [String: Any] = [
                    "Label": StandaloneAgent.label, "ProgramArguments": [binary.path],
                    "KeepAlive": ["SuccessfulExit": false], "ProcessType": "Interactive",
                    "StandardOutPath": log.path, "StandardErrorPath": log.path
                ]
                let data = try PropertyListSerialization.data(fromPropertyList: agent, format: .xml, options: 0)
                for directory in [Self.launchAgentDir, log.deletingLastPathComponent()] {
                    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                }
                try data.write(to: Self.plistPath, options: .withoutOverwriting)
                savedDisplaySelection = manager.selectors
                savePrefs()
            }
        } catch {
            NSAlert(error: error).presentInFront()
        }
        rebuildMenu()
    }

    @objc private func showAbout() {
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        paragraph.paragraphSpacing = 2
        let credits = NSMutableAttributedString()
        if let url = Bundle.main.url(forResource: "AmarLogo", withExtension: "svg"),
           let logo = NSImage(contentsOf: url), logo.size.width > 0 {
            logo.size = NSSize(width: 80, height: 80 * logo.size.height / logo.size.width)
            logo.accessibilityDescription = "Amar Micro Inc."
            let attachment = NSTextAttachment()
            attachment.attachmentCell = NSTextAttachmentCell(imageCell: logo)
            credits.append(NSAttributedString(attachment: attachment))
            credits.append(NSAttributedString(string: "\n"))
        }
        // Match the standard About panel’s compact typography even when the
        // small system font is larger than the panel’s own title.
        credits.append(NSAttributedString(
            string: "\(Self.runningCopy)\nDeveloped by Jacques Amar\nBased on Force HiDPI by Sam McLeod",
            attributes: [.font: NSFont.systemFont(ofSize: min(NSFont.smallSystemFontSize, 13)),
                         .foregroundColor: NSColor.labelColor]))
        credits.addAttribute(.paragraphStyle, value: paragraph, range: NSRange(location: 0, length: credits.length))
        var options: [NSApplication.AboutPanelOptionKey: Any] = [
            .applicationName: "ForceHiDPI-Multi",
            .applicationVersion: Self.appVersion,
            .version: String(BuildVersion.build),
            .credits: credits
        ]
        if let icon = Bundle.main.image(forResource: "ForceHiDPI-Multi.icns") {
            options[.applicationIcon] = icon
        }
        PopupPresentation.showAbout(options: options)
    }

    @objc private func showLicense(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL else { return }
        // The bundled LICENSE has no filename extension. Open it as plain text.
        let workspace = NSWorkspace.shared
        guard let editor = workspace.urlForApplication(toOpen: .plainText) else {
            workspace.activateFileViewerSelecting([url])
            return
        }
        workspace.open([url], withApplicationAt: editor, configuration: .init()) { _, error in
            if error != nil {
                DispatchQueue.main.async { NSWorkspace.shared.activateFileViewerSelecting([url]) }
            }
        }
    }

    @objc private func openBlog() {
        NSWorkspace.shared.open(URL(string: "https://smcleod.net/2026/03/new-apple-silicon-m4-m5-hidpi-limitation-on-4k-external-displays/")!)
    }

    @objc private func doQuit() {
        NSApp.terminate(nil)
    }
}


#if SPARKLE
extension AppDelegate: SPUUpdaterDelegate {
    func updater(_ updater: SPUUpdater, didFindValidUpdate item: SUAppcastItem) {
        availableRelease = item.displayVersionString
    }

    func updaterDidNotFindUpdate(_ updater: SPUUpdater, error: Error) {
        availableRelease = nil
    }

    func updater(_ updater: SPUUpdater, didAbortWithError error: Error) {
        availableRelease = nil
    }

    func updater(_ updater: SPUUpdater, userDidMake choice: SPUUserUpdateChoice,
                 forUpdate item: SUAppcastItem, state: SPUUserUpdateState) {
        if choice != .dismiss { availableRelease = nil }
    }
}
#endif

// MARK: - Reversible display trials

private extension AppDelegate {
    typealias Settings = [DisplaySelector: DisplayTuning]

    func configuration(_ targets: [DisplayTarget], choices: NativeChoices, settings: Settings) -> TrialConfiguration? {
        TrialConfiguration(targets, choices: choices) { settings[$0.selector] ?? defaults }
    }

    func trialStopped(_ message: String, failure: Bool = false) {
        if failure { reportFailure(message, alert: true) }
        trialNotice = failure ? nil : message
        isActivating = false
        setStatusIcon(isActive ? .active : .inactive)
        rebuildMenu()
        NSLog("ForceHiDPI-Multi: %@", message)
    }

    func remember(_ group: TrialConfiguration, changes: [String: Any] = [:]) throws {
        let prior = try preferences.trialState()
        var state = prior ?? TrialState()
        guard state.pending == nil else { throw Preferences.TrialError.staleRecord }
        state.remember(group)
        if state != prior || !changes.isEmpty {
            try preferences.saveTrialState(state, replacing: prior, changes: changes)
        }
    }

    func eligible(_ live: [DisplayTarget], choices: NativeChoices) -> [DisplayTarget] {
        do {
            let state = try preferences.trialState() ?? TrialState()
            let legacy = displaySetup == .accepted ? Set(savedDisplaySelection) : []
            return state.eligible(live, legacy: legacy, choices: choices) { overrides[$0.selector] ?? defaults }
        } catch { return [] }
    }

    func roamingTargets(_ live: [DisplayTarget]) -> [DisplayTarget] {
        guard manager.allowMissingSelections, !manager.selectors.isEmpty else { return live }
        let awake = StartupRouting.awakeCandidates(live, active: Set(manager.targetIDs)) {
            CGDisplayIsAsleep($0) == 0 && CGDisplayIsActive($0) != 0
        }
        let approved = eligible(awake, choices: manager.nativeChoices)
        let changed = awake.filter { candidate in !approved.contains(where: { $0.identity == candidate.identity }) }
        if let target = changed.first {
            let timing = target.snapshot.refresh.map { " at " + PanelCapabilities.formatHz($0) + " Hz" } ?? ""
            trialNotice = "Review the new setup for \(manager.displayNames.label(for: target))\(timing) in Manage Displays."
        } else if failedJoin == nil {
            trialNotice = nil
        }
        return approved
    }

    // Explicit requests can initiate a trial. Dock notifications can only
    // replay kept settings or the existing accepted legacy UHD selection.
    func routeTrialIfNeeded(automatic: Bool) -> Bool {
        activationApproval = nil
        let explicit = explicitLaunch
        explicitLaunch = false
        trialNotice = nil
        guard let live = manager.findTargets() else {
            trialStopped("Waiting for the selected displays.", failure: !automatic || explicit)
            return true
        }
        if manager.selectors.isEmpty {
            if automatic && !explicit && displaySetup != .accepted {
                trialStopped("Choose a monitor in Manage Displays.")
                return true
            }
            return false
        }
        var choices = manager.nativeChoices
        if explicit && choices.launchOverride == nil {
            for target in live where target.requiresTrial { choices[target.selector] = false }
        }
        let automaticSubset = automatic && !explicit && manager.allowMissingSelections
        let targets = automaticSubset ? roamingTargets(live) : live
        guard !targets.isEmpty else {
            trialStopped(trialNotice ?? "Waiting for the selected displays to wake.")
            return true
        }
        let approved = automaticSubset || eligible(targets, choices: choices).count == targets.count
        if approved, let group = configuration(targets, choices: choices, settings: overrides) {
            manager.nativeChoices = choices
            activationApproval = group
            return false
        }
        if automatic && !explicit {
            trialStopped("Display settings need confirmation. Choose Activate to try them.")
            return true
        }
        // Preserve the original first-use confirmation for a new UHD setup.
        if displaySetup == .pending && targets.allSatisfy({ !$0.requiresTrial }) &&
            (try? preferences.trialState()) == nil { return false }
        startTrial(selection: manager.selectors, connected: live.map(\.selector), choices: choices,
                   names: manager.displayNames, settings: overrides, saveSelection: manager.allowMissingSelections)
        return true
    }

    // A dock can offer more individually valid desktops than it can drive
    // together. Try the surviving working subset once, without the newcomer.
    func restoreSurvivors(_ previous: TrialConfiguration, failed: TrialConfiguration, windows: WindowPlacement?, manual: Bool) {
        failedJoin = failed
        Task { @MainActor in
            await AnalysisSession.settle()
            var restored = false
            let candidates = roamingTargets(manager.findTargets(includeChanges: true) ?? [])
            if !quitAfterRestore, !suspendWhenActivated, !appTriggers.isTriggered,
               let survivors = previous.surviving(among: candidates), survivors != failed {
                restored = await withCheckedContinuation { continuation in
                    manager.activate(defaults: defaults, overrides: overrides, approval: survivors, intent: .automatic) {
                        continuation.resume(returning: $0)
                    }
                }
                restored = restored && manager.verifiedAnalysisLayout
            }
            if !restored { manager.deactivate() }
            trialNotice = restored ? "Couldn’t add a monitor. Previous desktops restored." :
                "Couldn’t restore the previous desktops. Check macOS Displays."
            if let reason = activationFailure { reportFailure(reason, alert: manual) }
            finishActivation(restored, confirm: false, windowPositions: windows)
        }
    }

    func startTrial(selection: [DisplaySelector], connected: [DisplaySelector], choices: NativeChoices,
                    names: DisplayNames, settings: Settings, saveSelection: Bool) {
        guard !quitAfterRestore else { trialStopped("Multi is quitting."); return }
        guard !appTriggers.isTriggered else { trialStopped("Display changes are paused for a running app.", failure: true); return }
        guard physicalRestoreTimer == nil else { trialStopped("Wait for window restoration to finish.", failure: true); return }
        let readings = manager.observations()
        guard let targets = StartupRouting.resolve(connected, among: readings.compactMap(\.selectableTarget), allowMissing: false),
              let draft = configuration(targets, choices: choices, settings: settings) else {
            trialStopped("Couldn’t prepare the requested display group. Check connections and desktop sizes.", failure: true)
            return
        }
        let previous: TrialConfiguration?
        if isActive {
            guard let remaining = PanelObservation.remaining(manager.routes.map(\.target), among: readings),
                  manager.desktopsReady(for: Set(remaining.map(\.displayID))) else {
                trialStopped("A display is still changing. Wait for it to settle and try again.", failure: true)
                return
            }
            previous = configuration(remaining, choices: manager.nativeChoices, settings: overrides)
            guard remaining.isEmpty || previous != nil else {
                trialStopped("Couldn’t identify every active display for restoration. Deactivate before trying again.", failure: true)
                return
            }
        } else {
            previous = nil
        }
        let trial = DisplayTrial(draft: draft)
        let prior: TrialState?
        do { prior = try preferences.trialState() } catch {
            trialStopped("Couldn’t read the saved display recovery settings.", failure: true)
            return
        }
        var state = prior ?? TrialState()
        if let previous, !state.accepts(previous), previous.isUHDGroup, displaySetup == .accepted {
            state.remember(previous)
        }
        guard let pending = state.starting(trial, active: previous) else {
            trialStopped("Finish recovering the previous display setup before trying another.", failure: true)
            return
        }
        let alert = NSAlert()
        alert.messageText = "Try this display setup?"
        if monitorChanged {
            let notice = NSTextField(labelWithString: DisplayConfirmation.changeTitle)
            notice.textColor = .systemOrange
            notice.font = .systemFont(ofSize: 17, weight: .bold)
            notice.sizeToFit()
            alert.accessoryView = notice
        }
        alert.informativeText = targets.map { target in
            let tuning = settings[target.selector] ?? defaults
            let mode = tuning.mode(for: target)
            let route = choices[target.selector] && tuning.allowsNative ? "Native with virtual fallback" : "Virtual"
            return "\(names.label(for: target)) · \(route)\n" +
                "Panel · \(target.snapshot.evidence.description) · \(target.snapshot.rotation.formatted())°\n" +
                tuning.trialRates(for: target) + "\n" +
                "\(mode.width) × \(mode.height) desktop · \(mode.pixelsWide) × \(mode.pixelsHigh) backing"
        }.joined(separator: "\n\n") +
            "\n\nMulti asks before saving a new setup, including a different starting rate. " +
            "macOS may change the monitor’s mode when mirroring starts. " +
            "Screens may go dark briefly. Choose Keep within 30 seconds to save."
        alert.addButton(withTitle: "Try Settings")
        alert.addButton(withTitle: "Cancel").keyEquivalent = "\u{1b}"
        pendingStartup?.cancel()
        pendingStartup = nil
        startupDeadline = nil
        isActivating = true
        guard alert.presentInFront() == .alertFirstButtonReturn, !suspendWhenActivated else {
            if suspendWhenActivated {
                suspendWhenActivated = false
                if isActive { suspendForApp() }
                appTriggers.acknowledgeHolds()
            }
            trialStopped("Display trial cancelled.")
            return
        }
        do { try preferences.saveTrialState(pending, replacing: prior) } catch {
            trialStopped("Couldn’t save the recovery record. Displays are unchanged.", failure: true)
            return
        }

        let candidate = DisplayManager(selectors: connected)
        candidate.nativeChoices = choices
        candidate.displayNames = names
        trialManager = candidate
        let windows = captureWindowPositions()
        let oldRoutes = manager.routes
        let hybrid = manager.hybridActive
        cancelTargetLoss()
        pendingNativeReassessment?.cancel()
        pendingColourRematch?.cancel()
        invalidateBrightness()
        setStatusIcon(.activating)
        rebuildMenu()
        if isActive {
            isActive = false
            appTriggers.noteTeardown()
            manager.deactivate()
        }
        Task { @MainActor in
            if !oldRoutes.isEmpty { await AnalysisSession.settle() }
            let baseline = AnalysisBaseline.current()
            var applied = false
            if baseline != nil && !suspendWhenActivated {
                applied = await candidate.activateCaptured(targets, defaults: defaults, overrides: settings, intent: .manual)
                await AnalysisSession.settle()
            }
            @MainActor func ready() -> Bool {
                guard applied, !self.suspendWhenActivated, let baseline,
                      candidate.verifiedAnalysisLayout,
                      let live = candidate.findTargets(), DisplayTarget.sameConfiguration(live, targets),
                      let current = AnalysisBaseline.current() else { return false }
                return current.verifies(baseline, selected: Set(candidate.targetIDs), sources: candidate.physicalIDsByVirtualID)
            }
            let decision = DisplayConfirmation.review(restoreWindows: {
                guard ready(), let windows else { return false }
                return windows.restore(physicalIDsByVirtualID: candidate.physicalIDsByVirtualID)
            }, ask: { DisplayConfirmation.ask(restoringGroup: previous != nil, ready: ready) })
            let valid = ready()
            var failure = candidate.lastError
            if !valid && failure == nil && !suspendWhenActivated { failure = "Couldn’t verify the new desktops." }
            let verified = valid ? configuration(candidate.routes.map(\.target), choices: candidate.nativeChoices,
                                                  settings: settings) : nil
            if let kept = pending.keeping(trial, decision: decision, verified: verified) {
                do {
                    let changes: [String: Any] = saveSelection ? [
                        "displaySelection": selection.map(\.description),
                        "allDisplaysManagedByOS": false,
                        "displayNames": names.values,
                        "tryNativeByDisplay": choices.values,
                        "displayTuning": Dictionary(uniqueKeysWithValues: settings.map { ($0.key.description, $0.value.plist) })
                    ] : [:]
                    try preferences.saveTrialState(kept, replacing: pending, changes: changes)
                    candidate.commitTrialRoute()
                    monitorChanged = false
                    monitorInventory = MonitorInventory(candidate.observations())
                    activationFailure = nil
                    manager = candidate
                    trialManager = nil
                    candidate.selectors = selection
                    candidate.allowMissingSelections = saveSelection
                    overrides = settings
                    if saveSelection { savedDisplaySelection = selection }
                    completeTrial(active: true, windows: nil, message: nil)
                    return
                } catch {
                    failure = "Couldn’t save approval. Restoring previous settings."
                }
            }
            candidate.deactivate()
            trialManager = nil
            await AnalysisSession.settle()
            var restored = false
            let current = manager.selectableDisplays()
            if !suspendWhenActivated, case .restore(let priorGroup) = pending.recovery(among: current),
               let surviving = priorGroup.resolve(among: current) {
                // A monitor may have disappeared during the countdown.
                // Restore only live identities, always with fresh display IDs.
                let routes = surviving.compactMap { target in
                    oldRoutes.first { $0.target.selector == target.selector }.map { (target: target, native: $0.native) }
                }
                restored = await manager.restoreAfterAnalysis(routes, wasHybrid: hybrid, defaults: defaults, overrides: overrides)
                restored = restored && manager.verifiedAnalysisLayout && manager.routes.map(\.native) == routes.map(\.native)
            }
            if !restored { manager.deactivate() }
            finishRecovery(pending, active: restored, windows: windows, failure: failure)
        }
    }

    func finishRecovery(_ pending: TrialState, active: Bool, windows: WindowPlacement?, failure: String?) {
        var errors = [failure].compactMap { $0 }
        let restored = active ? configuration(manager.routes.map(\.target), choices: manager.nativeChoices,
                                               settings: overrides) : nil
        let expected = pending.pending?.previous?.surviving(among: manager.selectableDisplays())
        let verified = active && restored != nil && restored == expected
        if !verified && pending.pending?.previous != nil {
            manager.deactivate()
            if appTriggers.isTriggered || suspendWhenActivated {
                suspendedForApp = true
            } else if expected != nil {
                errors.append("Couldn’t restore the previous group. Displays left to macOS. Check Manage Displays.")
            }
        }
        if let id = pending.pending?.id, let next = pending.recovered(id: id) {
            do { try preferences.saveTrialState(next, replacing: pending) } catch {
                errors.append("Couldn’t verify recovery preferences. Check Manage Displays before retrying.")
            }
        }
        if !errors.isEmpty { reportFailure(errors.joined(separator: " "), alert: true) }
        completeTrial(active: verified, windows: windows, message: errors.isEmpty ? "Display settings reverted." : nil)
    }

    func completeTrial(active: Bool, windows: WindowPlacement?, message: String?) {
        isActivating = false
        isActive = active
        activationCompletedAt = Date()
        trialNotice = message
        management?.refresh(displayGroup())
        suspendWhenActivated = false
        if active {
            manuallyDeactivated = false
            failedJoin = nil
            failures = ActivationFailures()
            resolutionRepair = ResolutionRepair()
            recovery = DisplayRecovery()
            suspendedForApp = false
            refreshBrightnessService()
            scheduleNativeReassessment()
            scheduleColourRematch()
        }
        restoreWindowPositions(windows)
        setStatusIcon(active ? .active : .inactive)
        rebuildMenu()
        if appTriggers.isTriggered && active { suspendForApp() }
        appTriggers.acknowledgeHolds()
        if active && message == nil && activationFailure == nil { offerWindowAccessOnFirstActivation() }
        if let message, !appTriggers.isTriggered, !manager.observations().isEmpty {
            let alert = NSAlert()
            alert.messageText = message
            alert.addButton(withTitle: "OK")
            alert.presentInFront()
        }
    }

    func discardInterruptedTrial() -> Bool {
        let state: TrialState
        do {
            guard let saved = try preferences.trialState() else { return false }
            state = saved
        } catch {
            trialStopped("Couldn’t read display recovery settings. Automatic startup paused.")
            return true
        }
        guard let record = state.pending, let cleared = state.recovered(id: record.id) else { return false }
        // A discarded draft was never written to the selection. Resolve the
        // saved monitors afresh at this dock, not the last dock’s display IDs.
        do { try preferences.saveTrialState(cleared, replacing: state) } catch {
            trialStopped("Couldn’t clear the interrupted trial. Review display settings.")
            return true
        }
        if startInactive || appTriggers.isTriggered || explicitLaunch { return false }
        if record.previous == nil {
            trialNotice = "Interrupted trial discarded."
            return true
        }
        return false
    }
}
