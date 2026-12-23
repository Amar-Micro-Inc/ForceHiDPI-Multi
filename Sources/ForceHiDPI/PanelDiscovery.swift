import AppKit
import CPrivateAPI
import IOKit

extension PanelSize {
    var dimensions: String { "\(width) × \(height)" }

    // VESA E-EDID 1.3/1.4 base block, first preferred detailed timing.
    // Do not guess from interlaced fields, extension blocks or invalid data.
    static func preferredTiming(_ data: Data) -> Self? {
        guard data.count >= 128 else { return nil }
        let b = Array(data.prefix(128))
        guard b.starts(with: [0, 255, 255, 255, 255, 255, 255, 0]),
              b.reduce(UInt8(0), &+) == 0, b[18] == 1,
              b[19] == 4 || (b[19] == 3 && b[24] & 2 != 0),
              b[54] != 0 || b[55] != 0, b[71] & 0x80 == 0 else { return nil }
        let w = Int(b[56]) + (Int(b[58] & 0xf0) << 4)
        let h = Int(b[59]) + (Int(b[61] & 0xf0) << 4)
        guard w > 0, h > 0 else { return nil }
        return Self(width: w, height: h)
    }

    static func framebuffer(_ record: [String: Any]?) -> Self? {
        guard let w = record?["NativeFormatHorizontalPixels"] as? Int,
              let h = record?["NativeFormatVerticalPixels"] as? Int,
              w > 0, h > 0 else { return nil }
        return Self(width: w, height: h)
    }
}

/// A measurement belongs to one physical connection. A listed mode, an EDID
/// preference or a framebuffer record alone never grants a new route.
struct PanelSnapshot: Equatable {
    enum Evidence: Equatable {
        case driver(PanelSize), edid(PanelSize), framebuffer(PanelSize)
        case conflict([PanelSize]), estimate(PanelSize), unknown

        var description: String {
            switch self {
            case .driver(let size): return "\(size.dimensions) (driver native)"
            case .edid(let size): return "\(size.dimensions) (EDID preferred)"
            case .framebuffer(let size): return "\(size.dimensions) (framebuffer)"
            case .conflict(let sizes): return "Conflicting sizes: " + sizes.map(\.dimensions).joined(separator: ", ")
            case .estimate(let size): return "\(size.dimensions) (estimated from a listed 1× mode)"
            case .unknown: return "Unknown"
            }
        }
    }

    enum Policy: Equatable {
        case fourK, legacy4K, macOS

        var targetSize: PanelSize? { self == .macOS ? nil : .uhd4K }
    }

    let evidence: Evidence
    let refresh: Double?
    let rotation: Double
    let policy: Policy
    // These are candidates for explicit trials only. Never feed them to
    // automatic selection, native routing or the existing 4K fallback.
    let trialSizes: [PanelSize]
    // Captured before mirroring. Synthetic mirror modes must never expand this list.
    var directRates: [Double] = []

    static func capture(native: [PanelSize], preferred: PanelSize?, framebuffer: PanelSize?,
                        fallback4K: Bool, hz: Double?, rotation: Double, mirrored: Bool, estimate: PanelSize? = nil) -> Self {
        // Mirror mode lists and rates can be those of the virtual source.
        // Independent panel metadata is still useful in a read-only report.
        let timings = mirrored ? [] : native
        let sizes = Set(timings + [preferred, framebuffer].compactMap { $0 })
        let evidence: Evidence
        if sizes.count > 1 {
            evidence = .conflict(sizes.sorted { ($0.width, $0.height) < ($1.width, $1.height) })
        } else if let first = timings.first {
            evidence = .driver(first)
        } else if let preferred {
            evidence = .edid(preferred)
        } else if let framebuffer {
            evidence = .framebuffer(framebuffer)
        } else if let estimate, !mirrored {
            evidence = .estimate(estimate)
        } else {
            evidence = .unknown
        }
        let policy: Policy
        // Supplemental evidence cannot add automatic 4K routes.
        let eligible = DisplayManager.supports4K(native: timings.map { ($0.width, $0.height) }, fallback: fallback4K)
        // Preserve working 4K routes even when the supplemental evidence
        // disagrees. Base EDID timings only have 12 bits per dimension.
        if mirrored || !eligible {
            policy = .macOS
        } else if timings.contains(.uhd4K) {
            policy = .fourK
        } else {
            // Preserve the original unflagged 4K fallback. Never describe a
            // current or scaled desktop as evidence of the physical size.
            policy = .legacy4K
        }
        let rate = hz.flatMap { !mirrored && $0.isFinite && $0 > 0 ? $0 : nil }
        // Prefer a driver timing over an adapter or a smaller EDID base timing.
        // A listed 1× mode is only an estimate for an explicit, reversible trial.
        let fallback = framebuffer ?? preferred ?? estimate
        var trials = timings.isEmpty ? [fallback].compactMap { $0 } : timings
        if mirrored || policy != .macOS { trials = [] }
        trials = Set(trials).filter { $0.width > 0 && $0.height > 0 }
            .sorted { ($0.width, $0.height) > ($1.width, $1.height) }
        if rotation == 90 || rotation == 270 {
            trials = trials.map { PanelSize(width: $0.height, height: $0.width) }
        }
        return Self(evidence: evidence, refresh: rate, rotation: rotation.isFinite ? rotation : 0,
                    policy: policy, trialSizes: trials)
    }

    func allowsTrial(size: PanelSize, tuning: DisplayTuning) -> Bool {
        (policy.targetSize == size || trialSizes.contains(size)) && tuning.canRepresent(size)
    }

    var details: String {
        let rate = refresh.map { String(format: "%.2f Hz", $0) } ?? "unknown"
        return "Panel: \(evidence.description)\nPhysical timing: \(rate) · \(String(format: "%.0f", rotation))°"
    }
}

/// Diagnostic evidence only. Neither a timing nor an HDR flag grants permission
/// to change the physical mode. Keep identifiers and raw dictionaries out of reports.
struct PanelCapabilities: Codable, Equatable {
    struct RangeHz: Codable, Equatable {
        let low: Double
        let high: Double

        init?(_ low: Double, _ high: Double) {
            guard low.isFinite, high.isFinite, low > 0, high > low, high < 10_000 else { return nil }
            self.low = low
            self.high = high
        }

        var text: String { "\(formatHz(low))–\(formatHz(high)) Hz" }
    }

    var timingWidth: Int?
    var timingHeight: Int?
    var timings: [Double] = []
    var listed: [Double] = []
    var variable: Bool?
    var variableRange: RangeHz?
    var screenRange: RangeHz?
    var fixedIntervalHz: Double?
    var hdrSupported: Bool?
    var hdrEnabled: Bool?
    var pq: Bool?
    var hlg: Bool?
    var mirrored = false
    var sourceHDR: Bool?
    var sourceHz: Double?
    var reportedHz: Double?
    var currentEDR: Double?
    var potentialEDR: Double?

    static func formatHz(_ hz: Double) -> String {
        hz.formatted(.number.precision(.fractionLength(0...2)))
    }

    // There is no public list of the physical VRR ranges or wire timings.
    // On Apple silicon the optional framebuffer values use 16.16 Hz. Keep
    // these advisory, separate from Quartz rates and never infer active VRR.
    static func decode(_ record: [String: Any]?, size: PanelSize?) -> Self {
        // CFNumber bridges to several Swift integer widths. Reject
        // negative, fractional and out-of-range values before conversion.
        func unsigned(_ value: Any?) -> UInt32? {
            guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
            return UInt32(exactly: number.doubleValue)
        }
        var result = Self()
        guard let record else { return result }
        result.variable = record["SupportsVariableRefreshRate"] as? Bool
        if result.variable == true,
           let min = unsigned(record["MinimumVariableRefreshRate"]),
           let max = unsigned(record["MaximumVariableRefreshRate"]) {
            result.variableRange = RangeHz(Double(min) / 65536, Double(max) / 65536)
        }
        result.pq = record["SupportsPQEOTF"] as? Bool
        result.hlg = record["SupportsHLGEOTF"] as? Bool
        guard let size, let elements = record["TimingElements"] as? [[String: Any]] else { return result }
        var rates = Set<Double>()
        for timing in elements {
            guard timing["IsVirtual"] as? Bool == false, timing["IsInterlaced"] as? Bool == false,
                  let horizontal = timing["HorizontalAttributes"] as? [String: Any],
                  let vertical = timing["VerticalAttributes"] as? [String: Any],
                  unsigned(horizontal["Active"]).map(Int.init) == size.width,
                  unsigned(vertical["Active"]).map(Int.init) == size.height,
                  let raw = unsigned(vertical["PreciseSyncRate"] ?? vertical["SyncRate"]) else { continue }
            let hz = Double(raw) / 65536
            if hz > 0 && hz < 10_000 { rates.insert(hz) }
        }
        result.timingWidth = size.width
        result.timingHeight = size.height
        result.timings = rates.sorted()
        return result
    }

    static func read(_ panel: PanelIdentity, size: PanelSize?, records: [[String: Any]]) -> Self {
        let id = panel.id
        let mirrored = CGDisplayIsInMirrorSet(id) != 0
        let record = PanelAttributes.match(panel.selector, records: records)
        let rotation = CGDisplayRotation(id)
        func oriented(_ size: PanelSize) -> PanelSize {
            rotation == 90 || rotation == 270 ? PanelSize(width: size.height, height: size.width) : size
        }
        let physical = PanelSize.framebuffer(record) ?? size.map(oriented)
        var result = decode(record, size: physical)
        result.mirrored = mirrored
        result.hdrSupported = DisplayManager.panelSupportsHDR(id)
        result.hdrEnabled = DisplayManager.panelHDR(id)
        result.reportedHz = DesktopMode.current(id)?.hz
        let source = CGDisplayMirrorsDisplay(id)
        if source != 0 && source != id {
            result.sourceHDR = DisplayManager.panelHDR(source)
            result.sourceHz = DesktopMode.current(source)?.hz
        }
        if !mirrored, let size = size ?? physical.map(oriented) {
            let options = [kCGDisplayShowDuplicateLowResolutionModes: true] as CFDictionary
            let modes = CGDisplayCopyAllDisplayModes(id, options) as? [CGDisplayMode] ?? []
            result.listed = listedRates(modes.filter { $0.isUsableForDesktopGUI() }.map(DesktopMode.from), size: size)
        }
        // NSScreen represents the drawing surface. In a mirror it describes
        // the source, so never attribute its refresh interval to the panel.
        if let screen = NSScreen.screens.first(where: {
            ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == (source == 0 ? id : source)
        }) {
            if !mirrored, screen.minimumRefreshInterval > 0, screen.maximumRefreshInterval > 0 {
                let low = 1 / screen.maximumRefreshInterval
                let high = 1 / screen.minimumRefreshInterval
                if low == high, high.isFinite, high > 0 { result.fixedIntervalHz = high }
                else { result.screenRange = RangeHz(low, high) }
            }
            result.currentEDR = Double(screen.maximumExtendedDynamicRangeColorComponentValue)
            result.potentialEDR = Double(screen.maximumPotentialExtendedDynamicRangeColorComponentValue)
        }
        return result
    }

    static func listedRates(_ modes: [DesktopMode], size: PanelSize) -> [Double] {
        Set(modes.filter {
            $0.width == size.width && $0.height == size.height &&
                $0.pixelsWide == size.width && $0.pixelsHigh == size.height && $0.hz.isFinite && $0.hz > 0
        }.map(\.hz)).sorted()
    }

    var details: String {
        var lines: [String] = []
        func rates(_ list: [Double]) -> String { list.map(Self.formatHz).joined(separator: ", ") + " Hz" }
        if !listed.isEmpty { lines.append("Listed at 1× · " + rates(listed)) }
        if !timings.isEmpty, let timingWidth, let timingHeight {
            lines.append("Panel timings at \(timingWidth) × \(timingHeight)\n" + rates(timings))
        }
        if let variableRange { lines.append("Variable supported · " + variableRange.text) }
        else if let variable { lines.append(variable ? "Variable refresh supported" : "No variable refresh reported") }
        if let screenRange { lines.append("AppKit range · " + screenRange.text) }
        if let fixedIntervalHz { lines.append("AppKit fixed interval · \(Self.formatHz(fixedIntervalHz)) Hz") }
        if !mirrored, let reportedHz, reportedHz > 0 {
            lines.append("Reported mode · \(Self.formatHz(reportedHz)) Hz")
        }
        if let sourceHz, sourceHz > 0, let reportedHz, reportedHz > 0 {
            lines.append("Mirror source · \(Self.formatHz(sourceHz)) Hz")
            lines.append("macOS target reading · \(Self.formatHz(reportedHz)) Hz")
            if abs(sourceHz - reportedHz) >= 0.2 { lines.append("Refresh rates differ") }
        }
        if variable == true { lines.append("Check fixed or variable mode in System Settings") }
        let state = hdrEnabled.map { $0 ? "on" : "off" } ?? "unknown"
        if hdrSupported == false && hdrEnabled != true { lines.append("Panel HDR unsupported") }
        else if hdrSupported == true || hdrEnabled != nil {
            lines.append("Panel HDR \(state)" + (hdrSupported == true ? " · supported" : ""))
        } else { lines.append("Panel HDR unknown") }
        if let sourceHDR {
            lines.append(sourceHDR ? "Source HDR on" : "Source HDR off")
            if sourceHDR && hdrEnabled == false { lines.append("Panel remains in SDR") }
        }
        let formats = [pq == true ? "PQ" : nil, hlg == true ? "HLG" : nil].compactMap { $0 }
        if !formats.isEmpty { lines.append("Panel supports " + formats.joined(separator: ", ")) }
        if let currentEDR, let potentialEDR {
            lines.append(String(format: "Desktop EDR %.2f× · up to %.2f×", currentEDR, potentialEDR))
        }
        return lines.joined(separator: "\n")
    }
}

struct PanelIdentity: Equatable {
    let id: CGDirectDisplayID
    let selector: DisplaySelector

    static func online() -> [Self]? {
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(0, nil, &count) == .success else { return nil }
        guard count > 0 else { return [] }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetOnlineDisplayList(count, &ids, &count) == .success else { return nil }
        return ids.prefix(Int(count)).compactMap { id in
            let vendor = CGDisplayVendorNumber(id)
            guard CGDisplayIsBuiltin(id) == 0, vendor != VirtualDisplayIdentity.vendorID else { return nil }
            let serial = CGDisplaySerialNumber(id)
            let unit: DisplaySelector.Unit?
            if serial != 0 {
                unit = .serial(serial)
            } else if let uuid = CGDisplayCreateUUIDFromDisplayID(id)?.takeRetainedValue(),
                      let text = CFUUIDCreateString(nil, uuid), let parsed = UUID(uuidString: text as String) {
                unit = .uuid(parsed)
            } else {
                unit = nil
            }
            return Self(id: id, selector: DisplaySelector(vendorID: vendor, productID: CGDisplayModelNumber(id), unit: unit))
        }
    }

    func matches(_ target: DisplayTarget) -> Bool {
        id == target.displayID && selector == target.selector
    }

    func measure(mirrored: Bool, records: [[String: Any]]) -> PanelSnapshot {
        let options = [kCGDisplayShowDuplicateLowResolutionModes: true] as CFDictionary
        let modes = mirrored ? [] : CGDisplayCopyAllDisplayModes(id, options) as? [CGDisplayMode] ?? []
        let native = modes.filter { $0.ioFlags & UInt32(kDisplayModeNativeFlag) != 0 }
        let size = PanelSize.uhd4K
        let fallback = !mirrored && native.isEmpty && (
            (CGDisplayPixelsWide(id) == size.width && CGDisplayPixelsHigh(id) == size.height) ||
            modes.contains { $0.width == size.width && $0.height == size.height &&
                $0.pixelWidth == size.width && $0.pixelHeight == size.height })
        // Quartz has no EDID accessor. Reuse the existing optional per-display
        // dictionary. Absence leaves the driver and matched registry evidence.
        let info = FHCreateDisplayInfo(id)?.takeRetainedValue() as NSDictionary?
        let preferred = (info?[kIODisplayEDIDKey] as? Data).flatMap(PanelSize.preferredTiming)
        // A UUID cannot be compared with a framebuffer serial. Without a
        // serial, a matching model alone cannot establish panel identity.
        let record: [String: Any]?
        if case .serial = selector.unit {
            record = PanelAttributes.match(selector, records: records)
        } else {
            record = nil
        }
        let largest = native.isEmpty && preferred == nil && PanelSize.framebuffer(record) == nil ? modes
            .filter { $0.pixelWidth == $0.width && $0.pixelHeight == $0.height }
            .max { ($0.width, $0.height) < ($1.width, $1.height) } : nil
        var snapshot = PanelSnapshot.capture(native: native.map { PanelSize(width: $0.pixelWidth, height: $0.pixelHeight) },
                                     preferred: preferred, framebuffer: PanelSize.framebuffer(record),
                                     fallback4K: fallback, hz: CGDisplayCopyDisplayMode(id)?.refreshRate,
                                     rotation: CGDisplayRotation(id), mirrored: mirrored,
                                     estimate: largest.map { PanelSize(width: $0.width, height: $0.height) })
        if !mirrored, let size = snapshot.policy.targetSize ?? snapshot.trialSizes.first {
            let usable = modes.filter { $0.isUsableForDesktopGUI() }.map(DesktopMode.from)
            snapshot.directRates = PanelCapabilities.listedRates(usable, size: size)
        }
        return snapshot
    }
}

struct PanelObservation: Equatable {
    let identity: PanelIdentity
    let snapshot: PanelSnapshot
    let mirrored: Bool
    let ambiguous: Bool

    var target: DisplayTarget? {
        ambiguous ? nil : automaticTarget
    }

    // With no saved choice, the legacy route picks a live display by ID.
    // A selector shared by several displays still cannot name one of them.
    var automaticTarget: DisplayTarget? {
        guard let size = snapshot.policy.targetSize else { return nil }
        return DisplayTarget(identity: identity, panelSize: size, snapshot: snapshot, sharedSelector: ambiguous)
    }

    var selectableTarget: DisplayTarget? {
        if let target { return target }
        guard let size = snapshot.trialSizes.first, !ambiguous, identity.selector.unit != nil,
              size.width <= Int(UInt32.max / 2), size.height <= Int(UInt32.max / 2) else { return nil }
        return DisplayTarget(identity: identity, panelSize: size, snapshot: snapshot, sharedSelector: false)
    }

    // Filter by physical identity, never model alone. A still-connected
    // but ambiguous or re-enumerating panel must not be treated as departed.
    static func remaining(_ previous: [DisplayTarget], among readings: [PanelObservation]) -> [DisplayTarget]? {
        var remaining: [DisplayTarget] = []
        for old in previous {
            let matches = readings.filter { $0.identity.selector == old.selector }
            if matches.isEmpty { continue }
            guard matches.count == 1, let live = matches.first?.selectableTarget,
                  DisplayTarget.sameConfiguration([live], [old]) else { return nil }
            remaining.append(old)
        }
        return remaining
    }

    var reason: String {
        if let size = snapshot.trialSizes.first {
            if ambiguous || identity.selector.unit == nil { return "No unique display identifier" }
            return "Manual HiDPI trial at \(size.dimensions)"
        }
        if ambiguous && snapshot.policy != .macOS { return "Automatic only (shared display identifier)" }
        switch snapshot.policy {
        case .fourK: return "4K eligible for Native or Virtual"
        case .legacy4K: return "4K fallback (no native flag)"
        case .macOS:
            if mirrored { return "Physical timing unavailable while mirrored" }
            switch snapshot.evidence {
            case .conflict: return "Conflicting panel data"
            case .unknown, .estimate: return "Native size unavailable"
            case .driver(let size), .edid(let size), .framebuffer(let size):
                return size == .uhd4K ? "4K timing unavailable" : "No independent timing available"
            }
        }
    }

    static func mirrorWarning(_ panels: [Self], selectors: [DisplaySelector]) -> String? {
        let mirrored = panels.contains { panel in
            panel.mirrored && panel.snapshot.policy == .macOS &&
                (selectors.isEmpty || selectors.contains { $0.matches(panel.identity.selector) })
        }
        guard mirrored else { return nil }
        return selectors.isEmpty ? "Turn off existing mirroring to check display eligibility"
            : "Turn off existing mirroring for the selected displays first"
    }

    // Only these typed fields may be shared. Never serialize the identity,
    // raw display dictionaries, paths, connection keys or user-defined names.
    static func report(_ panels: [Self], capabilities: [PanelCapabilities] = []) -> String {
        guard !panels.isEmpty else { return "No external panels detected." }
        return panels.enumerated().map { index, panel in
            let state = panel.mirrored ? "mirrored" : "unmirrored"
            let heading = "Display \(index + 1) · \(state)"
            if capabilities.count == panels.count {
                let reading = capabilities[index]
                if panel.mirrored && panel.snapshot.evidence == .unknown && !reading.timings.isEmpty {
                    return heading + "\nIndependent mode unavailable while mirrored\n" + reading.details
                }
                return heading + "\n" + panel.snapshot.details + "\n" + panel.reason + "\n" + reading.details
            }
            return heading + "\n" + panel.snapshot.details + "\n" + panel.reason
        }.joined(separator: "\n\n")
    }

    static func discover(active: [DisplayTarget] = [], sources: [CGDirectDisplayID: CGDirectDisplayID] = [:]) -> [Self]? {
        guard let identities = PanelIdentity.online() else { return nil }
        var records: [[String: Any]]?
        return resolve(identities, active: active, sources: sources, mirror: { id in
            guard CGDisplayIsInMirrorSet(id) != 0 else { return nil }
            let source = CGDisplayMirrorsDisplay(id)
            return source == 0 ? CGDisplayPrimaryDisplay(id) : source
        }, measure: { identity, mirrored in
            if records == nil { records = PanelAttributes.records() }
            return identity.measure(mirrored: mirrored, records: records ?? [])
        })
    }

    // Keep the physical snapshot only for a matching connection and our own
    // mirror. Re-enumerated displays must supply independent evidence again.
    static func resolve(_ identities: [PanelIdentity], active: [DisplayTarget],
                        sources: [CGDirectDisplayID: CGDirectDisplayID],
                        mirror: (CGDirectDisplayID) -> CGDirectDisplayID?,
                        measure: (PanelIdentity, Bool) -> PanelSnapshot) -> [Self] {
        let panels = identities.filter { sources[$0.id] == nil }
        let groups = Dictionary(grouping: panels, by: \.selector)
        return panels.map { identity in
            let source = mirror(identity.id)
            let mirrored = source != nil
            let owned = source.flatMap { sources[$0] } == identity.id
            let ambiguous = groups[identity.selector]?.count != 1
            let saved = active.first(where: identity.matches)
            let snapshot: PanelSnapshot
            // A dock can reuse its ID after dropping the mirror. Sample the
            // now-direct panel before attempting to reattach the old source.
            let stillDirect = !mirrored && !sources.values.contains(identity.id)
            if (stillDirect && !ambiguous) || owned, let captured = saved?.snapshot {
                snapshot = captured
            } else {
                snapshot = measure(identity, mirrored)
            }
            return Self(identity: identity, snapshot: snapshot, mirrored: mirrored, ambiguous: ambiguous)
        }
    }
}

/// User-facing notices track physical monitors. Routing still needs exact
/// Quartz IDs and timing, which can change when macOS renegotiates HDR.
struct MonitorInventory {
    private struct Key: Hashable {
        let selector: DisplaySelector
        let unidentifiedID: CGDirectDisplayID?
    }

    private static func counts(_ panels: [PanelObservation]) -> [Key: Int] {
        Dictionary(panels.map { panel in
            let identity = panel.identity
            let key = Key(selector: identity.selector,
                          unidentifiedID: identity.selector.unit == nil ? identity.id : nil)
            return (key, 1)
        }, uniquingKeysWith: +)
    }

    private var confirmed: [Key: Int]
    private var pending: (counts: [Key: Int], since: ContinuousClock.Instant)?
    var needsCheck: Bool { pending != nil }

    init(_ panels: [PanelObservation] = []) {
        confirmed = Self.counts(panels)
    }

    mutating func changed(_ panels: [PanelObservation], lossGrace: TimeInterval,
                          now: ContinuousClock.Instant = .now) -> Bool {
        let current = Self.counts(panels)
        guard current != confirmed else { pending = nil; return false }
        guard let candidate = pending, candidate.counts == current else {
            pending = (current, now)
            return false
        }
        // Confirm additions on the next sample. For a missing or replaced
        // monitor, allow the same grace as desktop recovery, including wake.
        let missing = confirmed.contains { current[$0.key, default: 0] < $0.value }
        guard candidate.since.duration(to: now) >= .seconds(missing ? lossGrace : 1) else { return false }
        confirmed = current
        pending = nil
        return true
    }
}

/// HDMI can report a display ID before the mode list or wake state settles.
/// Compare physical observations independently of enumeration order.
struct ConnectionReading: Equatable {
    let panels: [PanelObservation]
    let ready: Set<CGDirectDisplayID>

    init(_ readings: [PanelObservation], ready: (CGDirectDisplayID) -> Bool) {
        panels = readings.sorted { $0.identity.id < $1.identity.id }
        self.ready = Set(panels.map(\.identity.id).filter(ready))
    }
}
