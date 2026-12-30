import AppKit
import CPrivateAPI
import CryptoKit
import os

struct DisplaySelector: Hashable, CustomStringConvertible {
    enum Unit: Hashable {
        case serial(UInt32)
        case uuid(UUID)
    }

    let vendorID: UInt32
    let productID: UInt32
    let unit: Unit?

    init(vendorID: UInt32, productID: UInt32, unit: Unit? = nil) {
        self.vendorID = vendorID
        self.productID = productID
        self.unit = unit
    }

    init?(_ value: String) {
        let parts = value.lowercased().split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2 || parts.count == 3 else { return nil }
        func parse(_ part: Substring) -> UInt32? {
            let digits = part.hasPrefix("0x") ? part.dropFirst(2) : part
            guard !digits.isEmpty, digits.utf8.allSatisfy({
                (48...57).contains($0) || (97...102).contains($0)
            }) else { return nil }
            return UInt32(digits, radix: 16)
        }
        guard let vendor = parse(parts[0]), let product = parse(parts[1]) else { return nil }
        var unit: Unit?
        if parts.count == 3 {
            if let serial = parse(parts[2]), serial != 0 {
                unit = .serial(serial)
            } else if let uuid = UUID(uuidString: String(parts[2])) {
                unit = .uuid(uuid)
            } else {
                return nil
            }
        }
        self.init(vendorID: vendor, productID: product, unit: unit)
    }

    func matches(_ target: DisplaySelector) -> Bool {
        vendorID == target.vendorID && productID == target.productID && (unit == nil || unit == target.unit)
    }

    // Unified logs must not expose a panel serial, UUID or custom name.
    var logModel: String { DisplaySelector(vendorID: vendorID, productID: productID).description }

    var description: String {
        let model = "0x\(String(vendorID, radix: 16)):0x\(String(productID, radix: 16))"
        switch unit {
        case .serial(let serial): return model + ":0x" + String(serial, radix: 16)
        case .uuid(let uuid): return model + ":" + uuid.uuidString.lowercased()
        case nil: return model
        }
    }
}

struct DisplayTarget {
    let identity: PanelIdentity
    let panelSize: PanelSize
    let snapshot: PanelSnapshot
    let sharedSelector: Bool
    var displayID: CGDirectDisplayID { identity.id }
    var requiresTrial: Bool { snapshot.policy.targetSize != panelSize }
    var selector: DisplaySelector { identity.selector }
    var vendorID: UInt32 { selector.vendorID }
    var productID: UInt32 { selector.productID }
    var unit: DisplaySelector.Unit? { selector.unit }
    var refreshRate: Double { snapshot.refresh ?? 0 }

    // CoreGraphics has no physical connector path. Reuse the optional
    // framebuffer location used by brightness matching, never guess a port.
    var connection: String? {
        guard let info = FHCreateDisplayInfo(displayID)?.takeRetainedValue() as NSDictionary?,
              let path = info[kIODisplayLocationKey] as? String else { return nil }
        return path.split(separator: "/").suffix(2).joined(separator: "/")
    }

    private(set) var cachedName: String?

    // Compare the physical observations again after a trial or delayed retry.
    // A changing display ID invalidates any retained mode references.
    static func sameConfiguration(_ live: [Self], _ saved: [Self]) -> Bool {
        live.count == saved.count && zip(live, saved).allSatisfy { current, previous in
            current.identity == previous.identity && current.hasCompatibleTiming(with: previous)
        }
    }

    // Treat a changed physical reading like a temporarily missing monitor
    // until the normal dock/wake grace period expires.
    func matchesKeptTiming(_ previous: Self) -> Bool {
        panelSize == previous.panelSize && requiresTrial == previous.requiresTrial &&
            snapshot.rotation == previous.snapshot.rotation &&
            snapshot.refresh?.rounded() == previous.snapshot.refresh?.rounded()
    }

    func canRebind(from old: Self) -> Bool {
        guard selector == old.selector, unit != nil else { return false }
        // Automatic selection can pick either twin, but cannot transfer a
        // retained desktop between indistinguishable physical connections.
        if displayID != old.displayID && (sharedSelector || old.sharedSelector) { return false }
        return hasCompatibleTiming(with: old)
    }

    // Optional metadata can change after a mode restore. Compare the actual
    // target and tolerate refresh rounding without inventing a missing rate.
    private func hasCompatibleTiming(with old: Self) -> Bool {
        guard panelSize == old.panelSize, requiresTrial == old.requiresTrial,
              snapshot.rotation == old.snapshot.rotation else { return false }
        switch (snapshot.refresh, old.snapshot.refresh) {
        case (nil, nil): return true
        case let (hz?, oldHz?): return abs(hz - oldHz) < 1
        default: return false
        }
    }

    func cachingName() -> Self {
        var copy = self
        copy.cachedName = name
        return copy
    }

    var name: String {
        if let cachedName { return cachedName }
        return identity.name
    }
}

extension PanelIdentity {
    var name: String {
        let displayID = id
        if let screen = NSScreen.screens.first(where: {
            ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == displayID
        }) {
            return screen.localizedName
        }
        if let info = FHCreateDisplayInfo(displayID)?.takeRetainedValue() as NSDictionary?,
           let names = info["DisplayProductName"] as? [String: String],
           let key = Bundle.preferredLocalizations(from: Array(names.keys)).first,
           let name = names[key] {
            return name
        }
        return "Display \(DisplaySelector(vendorID: selector.vendorID, productID: selector.productID))"
    }
}

struct VirtualDisplayIdentity: Hashable {
    // Use a separate vendor value so a virtual display cannot impersonate its panel.
    static let vendorID: UInt32 = 0xF0CE
    let productID: UInt32
    let serialNumber: UInt32

    init(target: DisplaySelector) {
        // Keep this encoding stable. Swift's Hasher is seeded per process.
        let model = DisplaySelector(vendorID: target.vendorID, productID: target.productID)
        let digest = SHA256.hash(data: Data("com.force-hidpi.display.v1:\(model)".utf8))
        let productBytes = Array(digest.prefix(2))
        productID = max(1, (UInt32(productBytes[0]) << 8) | UInt32(productBytes[1]))

        if case .serial(let serial) = target.unit {
            serialNumber = serial
        } else {
            let digest = SHA256.hash(data: Data("com.force-hidpi.display.v1:\(target)".utf8))
            serialNumber = max(1, digest.prefix(4).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) })
        }
    }
}

// Quartz does not expose the physical HDR switch or a virtual-only ICC setter.
// Resolve these individually. Leave colour profiles alone when the setter is
// missing. Physical HDR restoration is confined to a verified activation.
private let skylight: UnsafeMutableRawPointer? = dlopen(
    "/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_NOW)

func slFunc<T>(_ name: String) -> T? {
    guard let sl = skylight, let sym = dlsym(sl, name) else { return nil }
    return unsafeBitCast(sym, to: T.self)
}

private let slBitsPerSample: (@convention(c) (CGDirectDisplayID) -> UInt32)? =
    slFunc("SLDisplayBitsPerSample")
private let slBitsPerPixel: (@convention(c) (CGDirectDisplayID) -> UInt32)? =
    slFunc("SLDisplayBitsPerPixel")
private let slIsHDR: (@convention(c) (CGDirectDisplayID) -> Bool)? =
    slFunc("SLSDisplayIsHDRModeEnabled")
private let slSupportsHDR: (@convention(c) (CGDirectDisplayID) -> Bool)? =
    slFunc("SLSDisplaySupportsHDRMode")
// CGConfigureDisplayMirrorOfDisplay has no HDR option. On Apple silicon the
// observed setter takes a display ID and flag, with no reliable return status.
// macOS may persist the change. Only replay the user's own pre-activation
// value once. If unavailable or rejected, leave the resulting mode to macOS.
private let slRestoreHDR: (@convention(c) (CGDirectDisplayID, Bool) -> Void)? =
    slFunc("SLSDisplaySetHDRModeEnabled")
private let slSetDisplayColorSpace: (@convention(c) (CGDirectDisplayID, CGColorSpace) -> CGError)? =
    slFunc("SLSSetDisplayColorSpace")

/// Whether stdout is a terminal (controls verbose diagnostic output)
private let isTTY = isatty(STDOUT_FILENO) != 0

class DisplayManager {
    var displayNames = DisplayNames()
    private typealias Output = VirtualOutput

    private struct MirrorPair {
        var target: DisplayTarget
        let virtual: CGVirtualDisplay
        var activationHDR: ActivationHDR?
        var output: Output
        var tuning: DisplayTuning

        var virtualID: CGDirectDisplayID { CGDirectDisplayID(virtual.displayID) }
        var isMirroring: Bool {
            CGDisplayMirrorsDisplay(target.displayID) == virtualID ||
                CGDisplayPrimaryDisplay(target.displayID) == virtualID
        }
    }

    var selectors: [DisplaySelector]
    // An empty legacy selection means automatic. Only an explicit opt-out disables it.
    var allDisplaysManagedByOS = false
    var nativeChoices = NativeChoices()
    var allowMissingSelections = false
    private var pairs: [MirrorPair] = []
    private var refreshLayout: AnalysisBaseline?
    private var activeTargets: [DisplayTarget] = []
    private var directIDs = Set<CGDirectDisplayID>()
    private typealias SavedMode = (target: DisplayTarget, mode: CGDisplayMode, origin: CGPoint)
    private var previousModes: [SavedMode] = []
    private var displacedNative: [SavedMode] = []
    private(set) var hybridActive = false
    private var otherDisplays = Set<CGDirectDisplayID>()

    // Physical mirrors are still online. Ignore our own virtual IDs and let
    // rebind handle changes to an existing selected monitor's display ID.
    func shouldReassessNative() -> Bool {
        guard pairs.contains(where: { nativeChoices[$0.target.selector] && $0.tuning.allowsNative }),
              let inventory = NativeHiDPI.Inventory.current(for: activeTargets) else { return false }
        let current = inventory.otherDisplays(excluding: targetIDs + pairs.map(\.virtualID))
        // An addition alone does not free capacity. Remember it so a later
        // removal can trigger a fresh check after mirroring is torn down.
        let removed = !otherDisplays.isSubset(of: current)
        otherDisplays = current
        return removed
    }
    var targetDisplay: DisplayTarget? { activeTargets.first }
    // A missing primary selection must not send its saved DDC brightness to a different panel.
    var brightnessTarget: DisplayTarget? {
        guard let first = selectors.first else { return targetDisplay }
        return activeTargets.first { first.matches($0.selector) }
    }
    var targetIDs: [CGDirectDisplayID] { activeTargets.map(\.displayID) }
    var virtualTargets: [DisplayTarget] { activeTargets.filter { !directIDs.contains($0.displayID) } }
    var routes: [(target: DisplayTarget, native: Bool)] {
        activeTargets.map { ($0, directIDs.contains($0.displayID)) }
    }
    var hasMissingSource: Bool { directIDs.count + pairs.count < activeTargets.count }
    var allDesktopsReady: Bool {
        directIDs.count + pairs.count == activeTargets.count && desktopsReady(for: Set(targetIDs))
    }

    // A user can request a trial during disconnect grace. A departed
    // display cannot be restored, but all remaining routes must be healthy.
    func desktopsReady(for ids: Set<CGDirectDisplayID>) -> Bool {
        let direct = directIDs.intersection(ids)
        let mirrors = pairs.filter { ids.contains($0.target.displayID) }
        guard direct.count + mirrors.count == ids.count,
              direct.allSatisfy({ id in
                  guard let target = activeTargets.first(where: { $0.displayID == id }) else { return false }
                  return NativeHiDPI.isDirect(target)
              }) else { return false }
        for pair in mirrors {
            guard pair.isMirroring, CGDisplayIsActive(pair.virtualID) != 0 else { return false }
            guard CGDisplayIsInHWMirrorSet(pair.target.displayID) != 0,
                  pair.tuning.matches(DesktopMode.current(pair.virtualID), target: pair.target) else { return false }
            if hybridActive {
                if !pair.target.requiresTrial && pair.tuning.allowsNative &&
                    DesktopMode.current(pair.target.displayID)?.isHiDPI(for: pair.target.panelSize) != true {
                    return false
                }
            }
        }
        return true
    }
    var physicalIDsByVirtualID: [CGDirectDisplayID: CGDirectDisplayID] {
        Dictionary(uniqueKeysWithValues: pairs.map { ($0.virtualID, $0.target.displayID) })
    }
    private(set) var lastError: String?

    init(selectors: [DisplaySelector]) {
        self.selectors = selectors
    }

    private func prepareNative(_ targets: [DisplayTarget], nativeChoices: NativeChoices, preferred: Set<Int>?) -> Bool {
        guard var initial = NativeHiDPI.Inventory.current(for: activeTargets) else { return false }
        otherDisplays = initial.otherDisplays(excluding: targetIDs)
        let selected = targets.map(\.displayID)
        // Only explicitly virtual panels can yield an existing native mode.
        let virtualOnly = activeTargets.filter { !$0.requiresTrial && !nativeChoices[$0.selector] }
        let preferredIDs = preferred.map { Set($0.map { selected[$0] }) }
        var rejected = Set<CGDirectDisplayID>()
        func attempt(_ id: CGDirectDisplayID) -> NativeHiDPI.Attempt {
            if rejected.contains(id) { return .rejected }
            guard let before = NativeHiDPI.Inventory.current(for: activeTargets), before.preserves(initial),
                  let target = targets.first(where: { $0.displayID == id }),
                  let oldMode = CGDisplayCopyDisplayMode(id) else { return .abort }
            if before.direct.contains(id) { return .promoted }
            guard CGDisplayIsInMirrorSet(id) == 0, let stage = NativeHiDPI.request(target) else {
                return .unavailable
            }
            let frame = CGDisplayBounds(id)
            let origin = NativeHiDPI.origin(for: frame, size: target.panelSize.logicalSize)
            let applied = updateDisplayConfiguration { config in
                stage(config) && CGConfigureDisplayOrigin(config, id, Int32(origin.x), Int32(origin.y)) == .success
            }
            // A successful Quartz commit alone does not prove the allocation stuck.
            let after = NativeHiDPI.Inventory.current(for: activeTargets)
            if applied, let after, after.preserves(before), after.direct.contains(id) {
                previousModes.append((target, oldMode, frame.origin))
                return .promoted
            }
            log("Native request not granted for \(target.selector.logModel), checking previous layout")
            if after?.preserves(before) != true || DesktopMode.current(id) != DesktopMode.from(oldMode)
                || CGDisplayBounds(id).origin != frame.origin {
                guard samePanel(target), setMode(oldMode, on: id, at: frame.origin),
                      NativeHiDPI.Inventory.current(for: activeTargets)?.preserves(before) == true else { return .abort }
            }
            rejected.insert(id)
            return .rejected
        }
        func exchange(_ candidate: CGDirectDisplayID, _ donor: CGDirectDisplayID) -> NativeHiDPI.Attempt {
            guard targets.contains(where: { $0.displayID == candidate && !$0.requiresTrial }),
                  let target = virtualOnly.first(where: { $0.displayID == donor }), target.unit != nil,
                  let old = CGDisplayCopyDisplayMode(donor), DesktopMode.from(old).isHiDPI(for: target.panelSize),
                  let modes = CGDisplayCopyAllDisplayModes(donor,
                      [kCGDisplayShowDuplicateLowResolutionModes: true] as CFDictionary) as? [CGDisplayMode],
                  let standard = modes.first(where: { DesktopMode.from($0).isStandard(for: target.panelSize) })
            else { return .unavailable }
            guard let before = NativeHiDPI.Inventory.current(for: activeTargets), before.preserves(initial),
                  before.direct.contains(donor), !before.direct.contains(candidate),
                  samePanel(target), let choice = targets.first(where: { $0.displayID == candidate }),
                  samePanel(choice) else { return .abort }

            let saved: SavedMode = (target, old, CGDisplayBounds(donor).origin)
            let protected = before.releasing(donor)
            displacedNative.append(saved)
            let released = setMode(standard, on: donor, at: saved.origin)
            guard released, NativeHiDPI.Inventory.current(for: activeTargets)?.preserves(protected) == true,
                  CGDisplayIsInMirrorSet(donor) == 0, samePanel(target), samePanel(choice) else {
                guard restoreDisplaced(saved, baseline: before) else { return .abort }
                displacedNative.removeLast()
                return .unavailable
            }

            // Only this one panel may lose direct HiDPI. Re-enumerate the
            // preferred mode after the change, never reuse an earlier mode ID.
            initial = protected
            rejected.remove(candidate)
            let result = attempt(candidate)
            if result == .promoted { return .promoted }
            guard restoreDisplaced(saved, baseline: before) else { return .abort }
            displacedNative.removeLast()
            initial = before
            return result
        }

        // An empty preferred set is the recovery pass without new requests.
        // Otherwise cache hits influence order but never exclude checked displays.
        if preferredIDs?.isEmpty != true {
            let order = selected.filter { preferredIDs?.contains($0) == true }
                      + selected.filter { preferredIDs?.contains($0) != true }
            guard NativeHiDPI.promote(selected: order, main: CGMainDisplayID(), initial: initial,
                                      virtualOnly: virtualOnly.map(\.displayID), exchange: exchange,
                                      attempt: attempt) else { return false }
        }
        guard let final = NativeHiDPI.Inventory.current(for: activeTargets), final.preserves(initial),
              previousModes.allSatisfy({ final.direct.contains($0.target.displayID) }) else { return false }
        directIDs = final.direct.intersection(selected)
        for target in targets where directIDs.contains(target.displayID) {
            if let mode = DesktopMode.current(target.displayID) {
                log("\(target.selector.logModel): native \(mode.width)x\(mode.height) logical, " +
                    "\(mode.pixelsWide)x\(mode.pixelsHigh) pixels, \(mode.hz) Hz")
            }
        }
        return true
    }

    private func samePanel(_ target: DisplayTarget) -> Bool {
        PanelIdentity.online()?.contains(where: { $0.matches(target) }) == true
    }

    private func setMode(_ mode: CGDisplayMode, on id: CGDirectDisplayID, at origin: CGPoint) -> Bool {
        updateDisplayConfiguration { config in
            CGConfigureDisplayWithDisplayMode(config, id, mode, nil) == .success &&
                CGConfigureDisplayOrigin(config, id, Int32(origin.x), Int32(origin.y)) == .success
        } && DesktopMode.current(id) == DesktopMode.from(mode) && CGDisplayBounds(id).origin == origin
    }

    private func restoreDisplaced(_ saved: SavedMode, baseline: NativeHiDPI.Inventory? = nil) -> Bool {
        let id = saved.target.displayID
        guard samePanel(saved.target), CGDisplayIsInMirrorSet(id) == 0 else { return false }
        if DesktopMode.current(id) != DesktopMode.from(saved.mode) || CGDisplayBounds(id).origin != saved.origin {
            // During teardown respect subsequent manual changes. Immediate
            // rollback, in contrast, must undo even a partially applied mode.
            guard baseline != nil || DesktopMode.current(id)?.isStandard(for: saved.target.panelSize) == true,
                  setMode(saved.mode, on: id, at: saved.origin) else { return false }
        }
        guard let baseline else { return NativeHiDPI.isDirect(saved.target) }
        return NativeHiDPI.Inventory.current(for: activeTargets)?.preserves(baseline) == true
    }

    private func restoreNative() {
        defer {
            previousModes.removeAll()
            // First free any modes Multi acquired, then return the original
            // panel to its direct mode, including on failed mirror setup.
            for saved in displacedNative.reversed() where !restoreDisplaced(saved) {
                log("warning: could not restore native mode on \(saved.target.selector.logModel)")
            }
            displacedNative.removeAll()
        }
        guard !previousModes.isEmpty else { return }
        let connected = PanelIdentity.online() ?? []
        for entry in previousModes.reversed() {
            let id = entry.target.displayID
            guard NativeHiDPI.isDirect(entry.target), connected.contains(entry.target.identity) else { continue }
            if !setMode(entry.mode, on: id, at: entry.origin) {
                log("warning: could not restore \(entry.target.selector.logModel)")
            }
        }
    }

    // Only the capability sweep must test a single route. A user trial
    // still promises virtual fallback, and only Keep can train its cache.
    @MainActor
    func activateCaptured(_ captured: [DisplayTarget], defaults: DisplayTuning,
                          overrides: [DisplaySelector: DisplayTuning], intent: StartupRouting.Intent) async -> Bool {
        await withCheckedContinuation { continuation in
            activate(defaults: defaults, overrides: overrides, trial: captured, intent: intent) {
                continuation.resume(returning: $0)
            }
        }
    }

    private var pendingCache: (key: String, native: [Int])?

    func commitTrialRoute() {
        guard let pendingCache else { return }
        RouteCache().update(pendingCache.key, native: pendingCache.native)
        self.pendingCache = nil
    }

    // Restore the observed routes independently of preferences and the startup cache.
    @MainActor
    func restoreAfterAnalysis(_ previous: [(target: DisplayTarget, native: Bool)], wasHybrid: Bool,
                              defaults: DisplayTuning, overrides: [DisplaySelector: DisplayTuning]) async -> Bool {
        let targets = previous.map(\.target)
        guard !targets.isEmpty,
              let live = StartupRouting.resolve(targets.map(\.selector), among: selectableDisplays(), allowMissing: false),
              DisplayTarget.sameConfiguration(live, targets),
              targets.allSatisfy({ CGDisplayIsInMirrorSet($0.displayID) == 0 }) else { return false }
        var choices = NativeChoices(defaultValue: false)
        for route in previous { choices[route.target.selector] = route.native }
        let eligible = targets.filter { choices[$0.selector] }
        return await withCheckedContinuation { continuation in
            activateGroup(targets, eligible: eligible, choices: choices, restoringHybrid: wasHybrid,
                          tuning: { overrides[$0.selector] ?? defaults }, preferred: nil) {
                continuation.resume(returning: $0)
            }
        }
    }

    static func panelSupportsHDR(_ id: CGDirectDisplayID) -> Bool? { slSupportsHDR?(id) }
    static func panelHDR(_ id: CGDirectDisplayID) -> Bool? { slIsHDR?(id) }

    var verifiedAnalysisLayout: Bool {
        !activeTargets.isEmpty && allDesktopsReady
    }

    /// Keep selection order independent of which panels need mirrors.
    func activate(defaults: DisplayTuning, overrides: [DisplaySelector: DisplayTuning], trial: [DisplayTarget]? = nil,
                  approval: TrialConfiguration? = nil, intent: StartupRouting.Intent,
                  returningHDR: [DisplaySelector: Bool] = [:],
                  completion: @escaping (Bool) -> Void) {
        lastError = nil
        pendingCache = nil
        let panels = observations()
        // A saved selection spans docks. Resolve only the approved connected
        // subset, then repeat that exact selection for the delayed retry.
        func resolved(_ readings: [PanelObservation]) -> [DisplayTarget]? {
            guard let candidates = self.findTargets(in: readings) else { return nil }
            if let approval { return approval.resolve(among: candidates) }
            return candidates
        }
        guard let live = resolved(panels) else {
            lastError = PanelObservation.mirrorWarning(panels, selectors: selectors) ??
                (selectors.isEmpty ? "No external display available for automatic selection"
                    : "Each selected ID must match exactly one connected external display")
            log("error: \(lastError!)")
            completion(false)
            return
        }

        if let trial, !DisplayTarget.sameConfiguration(live, trial) {
            lastError = "The panel configuration changed before activation"
            completion(false)
            return
        }
        let targets = trial ?? live
        if targets.contains(where: { CGDisplayIsInMirrorSet($0.displayID) != 0 }) {
            lastError = "Turn off existing mirroring for the selected displays first"
            log("error: \(lastError!)")
            completion(false)
            return
        }

        let identities = targets.map { VirtualDisplayIdentity(target: $0.selector) }
        guard Set(identities).count == targets.count else {
            lastError = "Selected panels report conflicting display identities"
            log("error: \(lastError!)")
            completion(false)
            return
        }

        func tuning(_ target: DisplayTarget) -> DisplayTuning { overrides[target.selector] ?? defaults }
        guard targets.allSatisfy({ tuning($0).canRepresent($0.panelSize) }) else {
            lastError = "The requested desktop exceeds the virtual display size limits"
            completion(false)
            return
        }
        // Recheck at the transaction boundary. A reconnect between the
        // menu check and activation must not authorize a different group.
        if trial == nil && (approval != nil || targets.contains(where: { $0.requiresTrial })) {
            guard let approval, approval.policy == TrialConfiguration.policyVersion,
                  TrialConfiguration(targets, choices: nativeChoices, tuning: tuning) == approval else {
                lastError = "Display settings changed. Review them in Manage Displays."
                completion(false)
                return
            }
        }
        // Native preparation and even registering the first virtual source can
        // reset another panel's HDR switch. Keep the original across retries.
        var initialHDR: [CGDirectDisplayID: Bool] = [:]
        for target in targets where CGDisplayIsOnline(target.displayID) != 0 &&
            CGDisplayIsAsleep(target.displayID) == 0 {
            initialHDR[target.displayID] = slIsHDR?(target.displayID)
            // macOS can forget HDR for a monitor that left and came back,
            // especially on another port. Treat that like a reset during setup.
            if let saved = returningHDR[target.selector], initialHDR[target.displayID] != nil,
               target.unit != nil, !target.sharedSelector, slSupportsHDR?(target.displayID) == true {
                initialHDR[target.displayID] = saved
            }
        }
        let eligible = targets.filter { nativeChoices[$0.selector] && tuning($0).allowsNative }
        let key = eligible.isEmpty || intent == .analysis ? nil :
            StartupRouting.profile(targets: targets, choices: nativeChoices, tuning: tuning)
        let cached = key.flatMap { RouteCache().lookup($0, count: eligible.count) }
        let baseline = eligible.isEmpty || intent == .analysis ? nil : NativeHiDPI.Inventory.current(for: targets)
        let attempts = StartupRouting.Attempt.plan(eligible: eligible, direct: baseline?.direct ?? [],
                                                  cached: cached, intent: intent)
        let checkLayout = targets.contains { $0.requiresTrial }
        let before = checkLayout ? AnalysisBaseline.current() : nil
        if checkLayout && before == nil {
            lastError = "Couldn’t read the starting display layout."
            completion(false)
            return
        }

        func retry(_ index: Int, polls: Int = 0) {
            // Quartz retires virtual sources asynchronously. Allow transient
            // inventory changes to settle, but never apply a stale selection.
            DispatchQueue.main.asyncAfter(deadline: .now() + (polls == 0 ? 0.8 : 0.3)) { [weak self] in
                guard let self else { completion(false); return }
                guard let baseline, let live = resolved(self.observations()),
                      DisplayTarget.sameConfiguration(live, targets),
                      live.allSatisfy({ CGDisplayIsInMirrorSet($0.displayID) == 0 }),
                      NativeHiDPI.Inventory.current(for: live)?.preserves(baseline) == true else {
                    if baseline != nil && polls < 5 { retry(index, polls: polls + 1); return }
                    let reason = self.lastError ?? "Display setup failed"
                    let separator = reason.hasSuffix(".") ? " " : ". "
                    self.lastError = reason + separator + "Multi couldn’t verify the original displays before retrying."
                    self.log("error: could not verify original displays before retrying")
                    completion(false)
                    return
                }
                run(index)
            }
        }

        func run(_ index: Int) {
            let attempt = attempts[index]
            let preferred: Set<Int>?
            switch attempt {
            case .native:
                preferred = cached?.isEmpty == true ? nil : cached
            case .existing:
                log("Retrying without new direct mode requests")
                preferred = []
            case .virtual:
                if !eligible.isEmpty { log("Using virtual sources for all selected displays") }
                preferred = nil
            }
            let fallback = attempt == .virtual && !eligible.isEmpty
            if fallback, let baseline {
                self.otherDisplays = baseline.otherDisplays(excluding: targets.map(\.displayID))
            }
            self.activateGroup(targets, eligible: attempt.nativeTargets(eligible), choices: self.nativeChoices,
                               tuning: tuning, preferred: preferred, fallback: fallback,
                               initialHDR: initialHDR, restoreHDR: intent != .analysis) { [weak self] ok in
                guard let self else { completion(false); return }
                var verified = ok
                if ok, let before, AnalysisBaseline.current()?.verifies(before, selected: Set(self.targetIDs),
                                                                        sources: self.physicalIDsByVirtualID) != true {
                    self.deactivate()
                    self.lastError = "The requested desktops did not preserve the display layout"
                    self.log("error: \(self.lastError!)")
                    verified = false
                }
                if verified {
                    self.restoreActivationHDR()
                    if let key {
                        let native = eligible.indices.filter { self.directIDs.contains(eligible[$0].displayID) }
                        if cached != Set(native) || index > 0 {
                            self.pendingCache = (key, native)
                            if trial == nil { self.commitTrialRoute() }
                        }
                    }
                    completion(true)
                    return
                }
                if let key, trial == nil, cached != nil { RouteCache().update(key, native: nil) }
                if index + 1 < attempts.count { retry(index + 1); return }
                if attempts.count > 1 {
                    self.lastError = "Native and all-virtual activation both failed. " +
                        (self.lastError ?? "macOS did not verify the requested desktops.")
                }
                completion(false)
            }
        }
        run(0)
    }

    private func activateGroup(_ targets: [DisplayTarget], eligible: [DisplayTarget], choices: NativeChoices,
                               restoringHybrid: Bool = false, tuning: (DisplayTarget) -> DisplayTuning, preferred: Set<Int>?,
                               fallback: Bool = false, initialHDR: [CGDirectDisplayID: Bool] = [:],
                               restoreHDR: Bool = false, completion: @escaping (Bool) -> Void) {
        lastError = nil
        activeTargets = targets.map { $0.cachingName() }
        hybridActive = restoringHybrid || !eligible.isEmpty
        if hybridActive && !prepareNative(eligible, nativeChoices: choices, preferred: preferred) {
            deactivate()
            lastError = "Display layout changed during native mode selection"
            log("error: \(lastError!)")
            completion(false)
            return
        }
        let mirrored = targets.filter { !directIDs.contains($0.displayID) }
        let origins = mirrored.map { target -> CGPoint in
            let frame = CGDisplayBounds(target.displayID)
            if hybridActive || fallback || target.requiresTrial { return NativeHiDPI.origin(for: frame, size: tuning(target).mode(for: target).size) }
            return selectors.isEmpty ? .zero : frame.origin
        }
        // A mirror can change the panel's reported HDR state, so sample every
        // target before registering any virtual displays.
        guard mirrored.isEmpty || slIsHDR != nil else {
            deactivate()
            lastError = "Cannot determine HDR state for virtual displays"
            log("error: \(lastError!)")
            completion(false)
            return
        }
        let outputs: [Output] = mirrored.map { target in
            Output(panelHDR: initialHDR[target.displayID] ?? (slIsHDR?(target.displayID) == true),
                   compositeSDR: tuning(target).compositeSDR)
        }
        for (target, output) in zip(mirrored, outputs) {
            let identity = VirtualDisplayIdentity(target: target.selector)
            log("Target: 0x\(String(target.displayID, radix: 16)) (\(target.selector.logModel)) " +
                "\(target.panelSize.width)x\(target.panelSize.height) @ \(String(format: "%.2f", target.refreshRate))Hz")
            guard let virtual = createVirtualDisplay(target: target, identity: identity, output: output,
                                                      tuning: tuning(target)) else {
                deactivate()
                lastError = "macOS couldn’t create the virtual desktop for \(displayNames.label(for: target)). Try a lower scale or refresh rate."
                log("error: virtual display setup failed for \(target.selector.logModel)")
                completion(false)
                return
            }
            var pair = MirrorPair(target: target, virtual: virtual, output: output, tuning: tuning(target))
            if restoreHDR, let enabled = initialHDR[target.displayID],
               target.unit != nil, !target.sharedSelector {
                pair.activationHDR = ActivationHDR(enabled: enabled)
            }
            pairs.append(pair)
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self, !activeTargets.isEmpty else { completion(false); return }

            // Separate commits let Quartz establish each mirror set before
            // adding the next. A single commit can merge their physical panels
            // into the first set even though Quartz reports success.
            let configured = zip(pairs, origins).allSatisfy { pair, origin in
                self.configureMirror(pair, origin: origin)
            }
            guard configured else {
                deactivate()
                lastError = "Mirror configuration failed"
                log("error: \(lastError!)")
                completion(false)
                return
            }

            if !allDesktopsReady {
                for pair in pairs { logMirrorMode(pair) }
                deactivate()
                lastError = "macOS did not establish an independent desktop for each selected display"
                log("error: \(lastError!)")
                completion(false)
                return
            }

            for index in pairs.indices {
                let id = pairs[index].target.displayID
                pairs[index].activationHDR?.mirrored(panelHDR: slIsHDR?(id))
            }
            // Let HDR settle independently. A colour mismatch should never
            // tear down otherwise healthy desktops.
            restoreCompositingGamma()
            for pair in pairs {
                logMirrorMode(pair)
                if isTTY {
                    printQualityInfo(label: "Virtual", displayID: pair.virtualID)
                    printQualityInfo(label: "Physical", displayID: pair.target.displayID)
                    printColourDiagnostics(virtualID: pair.virtualID, physicalID: pair.target.displayID)
                }
            }
            refreshLayout = refreshSnapshot()
            guard hybridActive || fallback || activeTargets.contains(where: { $0.requiresTrial }) else { completion(true); return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
                guard let self, !activeTargets.isEmpty else { completion(false); return }
                guard allDesktopsReady, otherDisplays.allSatisfy({ CGDisplayIsOnline($0) != 0 }) else {
                    deactivate()
                    lastError = "Desktops did not retain the requested modes"
                    log("error: \(lastError!)")
                    completion(false)
                    return
                }
                completion(true)
            }
        }
    }

    private func restoreActivationHDR() {
        for index in pairs.indices {
            let pair = pairs[index]
            pairs[index].activationHDR = nil
            let panel = pair.target.displayID
            guard var state = pair.activationHDR, state.resetDuringSetup, pair.isMirroring,
                  CGDisplayIsOnline(panel) != 0, CGDisplayIsAsleep(panel) == 0,
                  CGDisplayMirrorsDisplay(panel) == pair.virtualID,
                  let live = PanelIdentity.online(),
                  live.filter({ $0.selector == pair.target.selector }) == [pair.target.identity],
                  let enabled = state.takeRestore(panelHDR: slIsHDR?(panel),
                                                  sourceHDR: slIsHDR?(pair.virtualID),
                                                  supported: slSupportsHDR?(panel) == true) else { continue }
            guard let slRestoreHDR else {
                log("HDR restoration unavailable for \(pair.target.selector.logModel)")
                continue
            }
            log("Restoring pre-activation HDR on \(pair.target.selector.logModel): \(enabled)")
            slRestoreHDR(panel, enabled)
            // Read back only. Never issue a delayed write over a user change.
            let source = pair.virtualID
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
                guard let self, self.pairs.contains(where: {
                    $0.virtualID == source && $0.target.displayID == panel && $0.isMirroring
                }) else { return }
                self.log("HDR restoration on display \(panel): \(slIsHDR?(panel) == enabled ? "confirmed" : "unconfirmed")")
            }
        }
    }

    private func restoreCompositingGamma() {
        for pair in pairs where pair.output == .sdrWith16BitCompositing && pair.isMirroring &&
            slIsHDR?(pair.target.displayID) == false && !pqGammaCorrectionIsApplied(displayID: pair.virtualID) {
            applyPQGammaCorrection(displayID: pair.virtualID)
        }
    }

    // A mode commit on one source can regenerate every virtual ICC. Always
    // sample the current physical profiles, including user-selected calibrations.
    func reconcileColourProfiles(verifyOnly: Bool) {
        guard !pairs.isEmpty, allDesktopsReady else { return }
        for pair in pairs {
            let panel = pair.target.displayID
            guard pair.output != .nativeHDR, CGDisplayIsOnline(panel) != 0,
                  CGDisplayIsAsleep(panel) == 0, slIsHDR?(panel) == false,
                  pair.output.accepts(sourceHDR: slIsHDR?(pair.virtualID)) else { continue }
            matchColourProfile(physicalID: panel, virtualID: pair.virtualID, verifyOnly: verifyOnly)
        }
        if !verifyOnly { restoreCompositingGamma() }
    }

    /// Reattach panels that re-enumerated while retaining the virtual desktops and their Spaces.
    func rebind(to targets: [DisplayTarget]) -> Bool {
        guard targets.map(\.selector) == activeTargets.map(\.selector) else { return false }
        // A changed native ID needs a fresh mode inventory. Never use an
        // old mode reference on a re-enumerated panel.
        for (old, new) in zip(activeTargets, targets) where directIDs.contains(old.displayID) {
            guard old.displayID == new.displayID, NativeHiDPI.isDirect(new) else { return false }
        }
        let mirrored = targets.filter { !directIDs.contains($0.displayID) }
        guard mirrored.count == pairs.count else { return false }
        var updated = pairs
        for (index, target) in mirrored.enumerated() {
            let old = pairs[index].target
            guard target.selector == old.selector else { return false }
            if target.identity == old.identity && target.snapshot == old.snapshot { continue }
            guard target.canRebind(from: old) else { return false }
            updated[index].target = target
        }
        let changes = updated.filter { !$0.isMirroring }
        if !changes.isEmpty {
            let oldPairs = zip(pairs, updated).compactMap { old, new in
                old.target.displayID == new.target.displayID ? nil : old
            }
            guard removeMirrors(oldPairs),
                  changes.allSatisfy({ configureMirror($0) }) else { return false }
        }
        guard updated.allSatisfy({ $0.isMirroring }) else { return false }
        pairs = updated
        activeTargets = targets.map { $0.cachingName() }
        for pair in changes { logMirrorMode(pair) }
        refreshLayout = refreshSnapshot()
        return allDesktopsReady
    }

    func deactivate() {
        refreshLayout = nil
        pendingCache = nil
        if !removeMirrors(pairs) {
            log("warning: could not clear the mirror configuration before releasing the virtual displays")
        }
        verifiedProfiles.removeAll()
        pairs.removeAll()
        restoreNative()
        activeTargets.removeAll()
        directIDs.removeAll()
        hybridActive = false
        otherDisplays.removeAll()
        lastError = nil
    }

    // System Settings can change the source after activation. Accept only
    // advertised rates at the exact same logical and backing dimensions.
    // Never relax activation, analysis or rollback verification.
    @MainActor
    func observeVirtualRates() {
        let previous = refreshLayout
        let current = refreshSnapshot()
        refreshLayout = current
        for index in pairs.indices {
            let pair = pairs[index]
            guard pair.isMirroring, CGDisplayIsInHWMirrorSet(pair.target.displayID) != 0,
                  CGDisplayIsActive(pair.virtualID) != 0,
                  let next = pair.tuning.alternate(for: DesktopMode.current(pair.virtualID), target: pair.target)
            else { continue }
            pairs[index].tuning = next
            logMirrorMode(pairs[index])
            guard let previous, let current else { continue }
            // Finish processing the screen notification before configuring Quartz.
            DispatchQueue.main.async { [weak self] in
                guard let self, self.refreshLayout == current,
                      self.pairs.contains(where: { $0.virtualID == pair.virtualID }),
                      AnalysisBaseline.current() == current else { return }
                self.restoreRefreshOrigin(pair, previous: previous, current: current)
            }
        }
    }

    private func refreshSnapshot() -> AnalysisBaseline? {
        guard pairs.contains(where: { $0.tuning.advertisedRates(for: $0.target).count > 1 }) else { return nil }
        return AnalysisBaseline.current()
    }

    private func restoreRefreshOrigin(_ pair: MirrorPair, previous: AnalysisBaseline, current: AnalysisBaseline) {
        let id = pair.virtualID
        guard pair.isMirroring, CGDisplayIsInHWMirrorSet(pair.target.displayID) != 0,
              let origin = current.originBeforeRefresh(of: id, target: pair.target.displayID,
                                                       previous: previous) else { return }
        let moved = updateDisplayConfiguration {
            CGConfigureDisplayOrigin($0, id, Int32(origin.x), Int32(origin.y)) == .success
        }
        refreshLayout = refreshSnapshot()
        let restored = moved && pair.isMirroring && CGDisplayBounds(id).origin == origin
        log("Restored desktop position after refresh change: \(restored)")
        logMirrorMode(pair)
    }

    // MARK: - Arrangement

    /// Every desktop macOS draws, keyed by the physical panel behind it.
    func desktops() -> [(id: CGDirectDisplayID, screen: DisplayMemory.Screen)]? {
        guard let active = NativeHiDPI.Inventory.current()?.active else { return nil }
        let sources = physicalIDsByVirtualID
        return active.map { id in
            (id, DisplayMemory.Screen(key: WindowPlacement.physicalKey(for: sources[id] ?? id), frame: CGDisplayBounds(id)))
        }
    }

    /// Move desktops back to a saved arrangement. Call only after every
    /// mirror is verified, never in the transaction that creates a mirror set.
    func arrange(_ origins: [String: CGPoint]) -> Bool {
        guard allDesktopsReady, let desktops = desktops(),
              desktops.allSatisfy({ origins[$0.screen.key] != nil }) else { return false }
        let moved = updateDisplayConfiguration { config in
            desktops.allSatisfy { desktop in
                guard let origin = origins[desktop.screen.key] else { return false }
                return CGConfigureDisplayOrigin(config, desktop.id, Int32(origin.x), Int32(origin.y)) == .success
            }
        }
        refreshLayout = refreshSnapshot()
        log("Restored saved arrangement for \(desktops.count) desktops: \(moved)")
        return moved && allDesktopsReady
    }

    func activeTuning(for selector: DisplaySelector) -> DisplayTuning? {
        pairs.first { $0.target.selector == selector }?.tuning
    }

    // MARK: - Per-display virtual settings

    @MainActor
    func changeTuning(_ tuning: DisplayTuning, for selector: DisplaySelector) async -> Bool {
        guard allDesktopsReady, let index = pairs.firstIndex(where: { $0.target.selector == selector }),
              tuning.canRepresent(pairs[index].target.panelSize)
        else { return false }
        let old = pairs[index].tuning
        guard old != tuning else { return true }
        let target = pairs[index].target
        let output = pairs[index].output
        let desired: Output = output == .nativeHDR ? .nativeHDR :
            (tuning.compositeSDR ? .sdrWith16BitCompositing : .sdr)
        defer { refreshLayout = refreshSnapshot() }
        let frame = CGDisplayBounds(pairs[index].virtualID)
        log("Updating \(selector.logModel) only: \(tuning.scale)x, \(tuning.resolvedRate(for: target)) Hz, \(desired)")

        switch tuning.change(from: old, hdrActive: output == .nativeHDR) {
        case .preferenceOnly:
            pairs[index].tuning = tuning
            return true
        case .updateMode:
            // A policy change can resolve to the same timing (e.g. 75 Hz
            // to Match Starting Rate). Keep the existing, verified source intact.
            if output == desired, old.mode(for: target) == tuning.mode(for: target) {
                pairs[index].tuning = tuning
                return true
            }
        case .replaceSource:
            // maxPixelsWide/High belong to the immutable descriptor. Release only
            // this source before reusing its stable identity at a different size.
            guard removeMirrors([pairs[index]]) else { return false }
            pairs.remove(at: index)
            if await replaceSource(target, at: index, tuning: tuning, output: desired, frame: frame) {
                return true
            }
            let restored = await replaceSource(target, at: index, tuning: old, output: output, frame: frame)
            log("Scale change failed for \(selector.logModel), restored previous source: \(restored)")
            return false
        }

        if await updateSource(at: index, tuning: tuning, output: desired) { return true }
        guard pairs.indices.contains(index), pairs[index].target.selector == selector else { return false }
        let restored = await updateSource(at: index, tuning: old, output: output)
        log("Mode change failed for \(selector.logModel), restored previous settings: \(restored)")
        return false
    }

    @MainActor
    private func updateSource(at index: Int, tuning: DisplayTuning, output: Output) async -> Bool {
        let pair = pairs[index]
        guard pair.isMirroring, FHVirtualDisplayAvailable(output != .sdr) else { return false }
        let previous = refreshSnapshot()
        guard applyModes(to: pair.virtual, target: pair.target, tuning: tuning, output: output) else { return false }
        if pair.output == .sdrWith16BitCompositing && output != .sdrWith16BitCompositing {
            clearPQCorrection(on: pair.virtualID)
        }
        pairs[index].tuning = tuning
        pairs[index].output = output
        try? await Task.sleep(nanoseconds: 800_000_000)
        guard pairs.indices.contains(index), pairs[index].virtualID == pair.virtualID else { return false }
        guard pair.isMirroring, selectVirtualRate(pairs[index]) else { return false }
        if let previous, let current = refreshSnapshot() {
            restoreRefreshOrigin(pairs[index], previous: previous, current: current)
        }
        logMirrorMode(pairs[index])
        guard pair.isMirroring, confirmedHDR(for: pairs[index]) else { return false }
        restoreCompositingGamma()
        return output.accepts(sourceHDR: slIsHDR?(pair.virtualID)) &&
            tuning.matches(DesktopMode.current(pair.virtualID), target: pair.target) && allDesktopsReady
    }

    @MainActor
    private func replaceSource(_ target: DisplayTarget, at index: Int, tuning: DisplayTuning,
                               output: Output, frame: CGRect) async -> Bool {
        try? await Task.sleep(nanoseconds: 600_000_000)
        guard index <= pairs.count, activeTargets.contains(where: { $0.selector == target.selector }),
              samePanel(target), CGDisplayIsInMirrorSet(target.displayID) == 0,
              let source = createVirtualDisplay(target: target, identity: VirtualDisplayIdentity(target: target.selector),
                                                 output: output, tuning: tuning) else { return false }
        let pair = MirrorPair(target: target, virtual: source, output: output, tuning: tuning)
        pairs.insert(pair, at: index)
        try? await Task.sleep(nanoseconds: 500_000_000)
        guard pairs.indices.contains(index), pairs[index].virtualID == pair.virtualID else { return false }
        let origin = NativeHiDPI.origin(for: frame, size: tuning.mode(for: target).size)
        if configureMirror(pair, origin: origin) {
            try? await Task.sleep(nanoseconds: 800_000_000)
            guard pairs.indices.contains(index), pairs[index].virtualID == pair.virtualID else { return false }
            if allDesktopsReady, tuning.matches(DesktopMode.current(pair.virtualID), target: target),
               confirmedHDR(for: pair) {
                restoreCompositingGamma()
                logMirrorMode(pair)
                return true
            }
        }
        _ = removeMirrors([pair])
        pairs.remove(at: index)
        return false
    }

    private func clearPQCorrection(on id: CGDirectDisplayID) {
        guard pqGammaCorrectionIsApplied(displayID: id) else { return }
        CGSetDisplayTransferByFormula(id, 0, 1, 1, 0, 1, 1, 0, 1, 1)
    }

    // Explicit scale and refresh changes only read the physical HDR setting.
    private func confirmedHDR(for pair: MirrorPair) -> Bool {
        pair.output != .nativeHDR || (slIsHDR?(pair.target.displayID) == true &&
            slIsHDR?(pair.virtualID) == true)
    }

    // MARK: - Display enumeration

    func findTargets(in readings: [PanelObservation]? = nil, includeChanges: Bool = false) -> [DisplayTarget]? {
        if allDisplaysManagedByOS && selectors.isEmpty { return nil }
        let panels = readings ?? observations()
        if selectors.isEmpty {
            let automatic = panels.compactMap(\.automaticTarget)
            return StartupRouting.automatic(among: automatic, current: targetDisplay).map { [$0] }
        }
        let candidates = panels.compactMap(\.selectableTarget)
        if allowMissingSelections && !includeChanges && !activeTargets.isEmpty {
            // Preserve Spaces across transient loss. The grace timer will decide
            // whether to rebuild with a smaller group.
            guard let live = StartupRouting.resolve(activeTargets.map(\.selector), among: candidates, allowMissing: false),
                  zip(live, activeTargets).allSatisfy({ current, previous in
                      current.matchesKeptTiming(previous)
                  }) else { return nil }
            return live
        }
        return StartupRouting.resolve(selectors, among: candidates, allowMissing: allowMissingSelections)
    }

    func observations() -> [PanelObservation] {
        // A direct route that lost its mode or rotated needs a fresh physical
        // reading. An owned mirror must retain the pre-switch measurement.
        let reusable = activeTargets.filter { target in
            !directIDs.contains(target.displayID) ||
                (CGDisplayRotation(target.displayID) == target.snapshot.rotation && NativeHiDPI.isDirect(target))
        }
        return PanelObservation.discover(active: reusable, sources: physicalIDsByVirtualID) ?? []
    }

    func selectableDisplays() -> [DisplayTarget] {
        observations().compactMap(\.selectableTarget)
    }

    static func listDisplays() {
        guard let panels = PanelObservation.discover() else { print("Could not enumerate displays."); return }
        if panels.isEmpty { print("No external displays found") }
        for panel in panels {
            let id = panel.identity.id
            let native: String
            if let target = panel.selectableTarget ?? panel.automaticTarget {
                native = NativeHiDPI.isDirect(target) ? "active" :
                    (NativeHiDPI.request(target) == nil ? "not listed" : "listed")
            } else {
                native = panel.mirrored ? "unknown while mirrored" : "unavailable"
            }
            let name = panel.identity.name
            let details = panel.snapshot.details.replacingOccurrences(of: "\n", with: " · ")
            print("\(panel.identity.selector)  \(name)  (display 0x\(String(id, radix: 16)), native HiDPI: \(native)) " +
                  "\(details) · \(panel.reason)")
        }
    }

    // Eligibility stays limited to the original UHD panels. Do not let a
    // scaled mode override a driver-reported native timing.
    static func supports4K(native: [(Int, Int)], fallback: Bool) -> Bool {
        native.isEmpty ? fallback : native.contains { PanelSize(width: $0, height: $1) == .uhd4K }
    }

    // MARK: - Virtual display

    // Quartz cannot add virtual modes. Supply all rates for the same
    // HiDPI surface through the existing optional virtual-display API.
    // WindowServer may remember a different rate even with our choice first.
    private func applyModes(to display: CGVirtualDisplay, target: DisplayTarget,
                            tuning: DisplayTuning, output: Output, single: Bool = false) -> Bool {
        let mode = tuning.mode(for: target)
        let width = UInt32(mode.width), height = UInt32(mode.height)
        func apply(_ rates: [Double]) -> Bool {
            let settings = CGVirtualDisplaySettings()
            settings.hiDPI = 1
            settings.modes = rates.map { hz in
                if output == .sdr {
                    return CGVirtualDisplayMode(width: width, height: height, refreshRate: hz)
                }
                return CGVirtualDisplayMode(width: width, height: height, refreshRate: hz, transferFunction: 1)
            }
            return display.apply(settings)
        }
        let rates = tuning.advertisedRates(for: target)
        guard !single, rates.count > 1 else { return apply([mode.hz]) }
        log("Offering virtual rates \(rates) Hz for \(target.selector.logModel)")
        if apply(rates) { return true }
        log("WindowServer rejected the rate list, retrying the requested rate alone")
        return apply([mode.hz])
    }

    // Wait for the existing source-registration delay. The synchronous
    // mode list immediately after apply can be empty or from the last setup.
    private func selectVirtualRate(_ pair: MirrorPair) -> Bool {
        let target = pair.target
        let tuning = pair.tuning
        guard tuning.advertisedRates(for: target).count > 1 else { return true }
        let id = pair.virtualID
        let options = [kCGDisplayShowDuplicateLowResolutionModes: true] as CFDictionary
        let modes = CGDisplayCopyAllDisplayModes(id, options) as? [CGDisplayMode] ?? []
        let current = DesktopMode.current(id)
        log("Registered virtual rates \(Set(modes.map(\.refreshRate)).sorted()) Hz, current \(String(describing: current))")
        if tuning.matches(current, target: target) { return true }
        if let requested = modes.first(where: { tuning.matches(DesktopMode.from($0), target: target) }),
           updateDisplayConfiguration({ CGConfigureDisplayWithDisplayMode($0, id, requested, nil) == .success }) {
            return true
        }
        log("Could not select the requested virtual rate, reverting to one mode")
        return applyModes(to: pair.virtual, target: target, tuning: tuning, output: pair.output, single: true)
    }

    private func createVirtualDisplay(target: DisplayTarget, identity: VirtualDisplayIdentity, output: Output,
                                      tuning: DisplayTuning) -> CGVirtualDisplay? {
        guard FHVirtualDisplayAvailable(output != .sdr) else {
            log("Virtual display services are unavailable on this version of macOS")
            return nil
        }
        guard tuning.canRepresent(target.panelSize) else { return nil }
        let mode = tuning.mode(for: target)
        let modeW = UInt32(mode.width)
        let modeH = UInt32(mode.height)
        let hz = mode.hz
        let maxPxW = UInt32(mode.pixelsWide)
        let maxPxH = UInt32(mode.pixelsHigh)
        log("  Virtual display mode: \(modeW)x\(modeH)@\(String(format: "%.2f", hz))Hz " +
            "(maxPx \(maxPxW)x\(maxPxH), scale \(tuning.scale)x, panel \(target.refreshRate)Hz)")

        let desc = CGVirtualDisplayDescriptor()
        desc.vendorID = VirtualDisplayIdentity.vendorID
        desc.productID = identity.productID
        desc.serialNumber = identity.serialNumber
        // NSScreen.localizedName is read-only. Only our virtual source can be
        // named at creation. Keep the physical display and its identity intact.
        desc.name = displayNames.virtualName(for: target)
        log("  Requesting virtual display with \(output) settings")
        // Use physical display's reported size for accurate DPI / font rendering
        let physSize = CGDisplayScreenSize(target.displayID)
        desc.sizeInMillimeters = target.panelSize.millimeters(reported: physSize)
        desc.maxPixelsWide = maxPxW
        desc.maxPixelsHigh = maxPxH

        if let primaries = PanelPrimaries.read(for: target) {
            desc.redPrimary = primaries.red
            desc.greenPrimary = primaries.green
            desc.bluePrimary = primaries.blue
            desc.whitePoint = primaries.white
            log("  Colour primaries: using panel chromaticity from IOKit")
        } else {
            // Display P3 fallback (most common gamut for Mac-connected displays)
            desc.redPrimary = CGPoint(x: 0.680, y: 0.320)
            desc.greenPrimary = CGPoint(x: 0.265, y: 0.690)
            desc.bluePrimary = CGPoint(x: 0.150, y: 0.060)
            desc.whitePoint = CGPoint(x: 0.3127, y: 0.3290)
            log("  Colour primaries: Display P3 (default)")
        }
        desc.queue = DispatchQueue(label: "com.force-hidpi.vd")

        guard let vd = CGVirtualDisplay(descriptor: desc) else {
            log("error: CGVirtualDisplay creation failed")
            return nil
        }

        guard applyModes(to: vd, target: target, tuning: tuning, output: output) else {
            log("error: virtual display rejected HiDPI settings")
            return nil
        }
        return vd
    }

    // MARK: - Mirror

    private func configureMirror(_ pair: MirrorPair, origin: CGPoint? = nil) -> Bool {
        guard selectVirtualRate(pair) else { return false }
        return updateDisplayConfiguration { config in
            guard CGConfigureDisplayMirrorOfDisplay(config, pair.target.displayID, pair.virtualID) == .success else {
                return false
            }
            // Move only this source. Moving a second display in the same
            // transaction can lose the mirror. Check the resulting pairing.
            guard let origin else { return true }
            return CGConfigureDisplayOrigin(config, pair.virtualID, Int32(origin.x), Int32(origin.y)) == .success
        }
    }

    private func removeMirrors(_ old: [MirrorPair]) -> Bool {
        let sources = Set(pairs.map(\.virtualID))
        let targets = old.map { $0.target.displayID }.filter { id in
            sources.contains(CGDisplayMirrorsDisplay(id)) || sources.contains(CGDisplayPrimaryDisplay(id))
        }
        guard !targets.isEmpty else { return true }
        return updateDisplayConfiguration { config in
            targets.allSatisfy { CGConfigureDisplayMirrorOfDisplay(config, $0, 0) == .success }
        }
    }

    private func updateDisplayConfiguration(_ configure: (CGDisplayConfigRef?) -> Bool) -> Bool {
        var config: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&config) == .success else { return false }
        guard configure(config) else {
            CGCancelDisplayConfiguration(config)
            return false
        }
        let result = CGCompleteDisplayConfiguration(config, .forSession)
        if result != .success { log("error: display configuration returned CGError \(result.rawValue)") }
        return result == .success
    }

    private func logMirrorMode(_ pair: MirrorPair) {
        let target = pair.target.displayID
        let source = pair.virtualID
        let bounds = CGDisplayBounds(source)
        let hardware = CGDisplayIsInHWMirrorSet(target) != 0
        log("\(pair.target.selector.logModel): physical 0x\(String(target, radix: 16)), " +
            "virtual 0x\(String(source, radix: 16)), origin (\(Int(bounds.minX)), \(Int(bounds.minY))), " +
            "hardware mirror: \(hardware ? "yes" : "no"), " +
            "paired: \(pair.isMirroring ? "yes" : "no"), active virtual: \(CGDisplayIsActive(source) != 0)")
        if !pair.isMirroring {
            log("  Physical bounds: \(CGDisplayBounds(target)), virtual bounds: \(bounds)")
            for id in [target, source] {
                log("  Display \(id): mirror \(CGDisplayMirrorsDisplay(id)), primary \(CGDisplayPrimaryDisplay(id)), hardware \(CGDisplayIsInHWMirrorSet(id))")
            }
        }
        if pair.output == .nativeHDR {
            log("  Native HDR: virtual \(slIsHDR?(source) == true ? "on" : "off"), " +
                "physical \(slIsHDR?(target) == true ? "on" : "off")")
        }
        for (name, id) in [("Virtual", source), ("Physical", target)] {
            if let mode = CGDisplayCopyDisplayMode(id) {
                log("  \(name): \(mode.width)x\(mode.height) logical, \(mode.pixelWidth)x\(mode.pixelHeight) pixels, " +
                    "\(mode.refreshRate > 0 ? String(format: "%.2f Hz", mode.refreshRate) : "refresh rate unavailable")")
            }
        }
    }

    // MARK: - Colour profile matching

    private var verifiedProfiles: [CGDirectDisplayID: CGDirectDisplayID] = [:]

    private func matchColourProfile(physicalID: CGDirectDisplayID, virtualID: CGDirectDisplayID, verifyOnly: Bool) {
        let physCS = CGDisplayCopyColorSpace(physicalID)
        let vdCS = CGDisplayCopyColorSpace(virtualID)

        guard let physical = physCS.copyICCData() as Data?,
              let virtual = vdCS.copyICCData() as Data? else {
            verifiedProfiles[virtualID] = nil
            log("  Could not read ICC for \(physicalID) / \(virtualID)")
            return
        }
        if physical == virtual {
            guard verifiedProfiles[virtualID] != physicalID else { return }
            verifiedProfiles[virtualID] = physicalID
            log("  Verified ICC match for \(physicalID) / \(virtualID)")
            return
        }
        verifiedProfiles[virtualID] = nil
        guard !verifyOnly else {
            log("  ICC data still differs for \(physicalID) / \(virtualID) after settling")
            return
        }

        // Quartz reads ICC data but cannot set this transient source profile.
        // Never change a physical profile. On failure retain the OS choice.
        if let setCS = slSetDisplayColorSpace {
            let err = setCS(virtualID, physCS)
            if err == .success {
                log("  Requested ICC match for \(physicalID) / \(virtualID)")
                return
            }
        }

        log("  warning: could not match colour profiles")
    }

    // MARK: - Diagnostics

    private static let logger = Logger(subsystem: "com.amar.forcehidpi-multi", category: "Display")

    private func log(_ msg: String) {
        Self.logger.notice("\(msg, privacy: .public)")
        print(msg)
    }

    private func printQualityInfo(label: String, displayID: CGDirectDisplayID) {
        let bps = slBitsPerSample?(displayID) ?? 0
        let bpp = slBitsPerPixel?(displayID) ?? 0
        let hdr = slIsHDR?(displayID) ?? false
        let hdrCap = slSupportsHDR?(displayID) ?? false
        log("  \(label) (0x\(String(displayID, radix: 16))): " +
            "\(bps)-bit/sample, \(bpp)-bit/pixel, " +
            "HDR: \(hdr ? "on" : "off")\(hdrCap ? " (supported)" : "")")
    }

    private func printColourDiagnostics(virtualID: CGDirectDisplayID, physicalID: CGDirectDisplayID) {
        let vdCS = CGDisplayCopyColorSpace(virtualID)
        let physCS = CGDisplayCopyColorSpace(physicalID)

        if let name = vdCS.name as String? { print("  Virtual colour space: \(name)") }
        if let name = physCS.name as String? { print("  Physical colour space: \(name)") }

        let vdICC = vdCS.copyICCData() as Data?
        let physICC = physCS.copyICCData() as Data?
        let match = vdICC != nil && physICC != nil && vdICC == physICC
        log("  ICC profiles match: \(match ? "YES" : "NO")")

        let vdSize = CGDisplayScreenSize(virtualID)
        let physSize = CGDisplayScreenSize(physicalID)
        let vdPx = (CGDisplayPixelsWide(virtualID), CGDisplayPixelsHigh(virtualID))
        let physPx = (CGDisplayPixelsWide(physicalID), CGDisplayPixelsHigh(physicalID))

        log("  Virtual:  \(Int(vdSize.width))x\(Int(vdSize.height))mm " +
            "(\(vdPx.0)x\(vdPx.1)px" +
            (vdSize.width > 0 ? ", \(String(format: "%.0f", Double(vdPx.0) / (vdSize.width / 25.4))) PPI" : "") + ")")
        log("  Physical: \(Int(physSize.width))x\(Int(physSize.height))mm " +
            "(\(physPx.0)x\(physPx.1)px" +
            (physSize.width > 0 ? ", \(String(format: "%.0f", Double(physPx.0) / (physSize.width / 25.4))) PPI" : "") + ")")
    }

    // MARK: - PQ gamma correction

    private static let pqTableSize: UInt32 = 256

    /// True when the gamma table currently on the display is the PQ table we
    /// uploaded. Readback can return a resampled table, so a size mismatch
    /// counts as "not ours" and falls through to a re-apply.
    private func pqGammaCorrectionIsApplied(displayID: CGDirectDisplayID) -> Bool {
        let size = Int(Self.pqTableSize)
        var red = [CGGammaValue](repeating: 0, count: size)
        var green = [CGGammaValue](repeating: 0, count: size)
        var blue = [CGGammaValue](repeating: 0, count: size)
        var count: UInt32 = 0
        let err = CGGetDisplayTransferByTable(displayID, Self.pqTableSize, &red, &green, &blue, &count)
        guard err == .success, Int(count) == size else { return false }
        let tolerance: CGGammaValue = 1.0 / 1024.0
        return zip(red, Self.pqGammaTable).allSatisfy { abs($0 - $1) <= tolerance }
    }

    private func applyPQGammaCorrection(displayID: CGDirectDisplayID) {
        let table = Self.pqGammaTable
        CGSetDisplayTransferByTable(displayID, Self.pqTableSize, table, table, table)
    }

    private static let pqGammaTable: [CGGammaValue] = {
        let size = pqTableSize
        var table = [CGGammaValue](repeating: 0, count: Int(size))

        // ST 2084 (PQ) EOTF constants
        let m1 = 0.1593017578125, m2 = 78.84375
        let c1 = 0.8359375, c2 = 18.8515625, c3 = 18.6875

        // The PQ EOTF outputs linear light in [0,1] representing [0,10000] nits.
        // Scale so SDR reference white (100 nits = 0.01 linear) maps to 1.0,
        // then apply 2.2 gamma encoding. The 16-bit compositor precision reduces
        // banding in the EOTF decode; the physical panel receives 10-bit output.
        let sdrScale = 10000.0 / 100.0

        for i in 0..<Int(size) {
            let pq = Double(i) / Double(size - 1)
            let t = pow(pq, 1.0 / m2)
            let den = c2 - c3 * t
            var linear = 0.0
            if den > 0 && t > c1 {
                linear = pow((t - c1) / den, 1.0 / m1)
            }
            let mapped = min(max(linear * sdrScale, 0), 1)
            table[i] = CGGammaValue(pow(mapped, 1.0 / 2.2))
        }
        return table
    }()
}
