import CoreGraphics
import Foundation

/// A virtual desktop's settings follow the full physical selector, never the transient display ID.
struct DisplayTuning: Equatable, Codable {
    static let scales = [2.0, 2.25, 2.5, 3.0, 3.5, 4.0]
    static let rates = [60.0, 75.0, 120.0]

    var scale: Double
    var refresh: Double
    var compositeSDR: Bool
    // Opt in per virtual desktop. Keep a fixed fallback for older settings
    // readers and for connections without a usable pre-mirror rate.
    var matchDisplay = false

    private enum CodingKeys: String, CodingKey { case scale, refresh, compositeSDR, matchDisplay }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        scale = try fields.decode(Double.self, forKey: .scale)
        refresh = try fields.decode(Double.self, forKey: .refresh)
        compositeSDR = try fields.decode(Bool.self, forKey: .compositeSDR)
        matchDisplay = try fields.decodeIfPresent(Bool.self, forKey: .matchDisplay) ?? false
    }

    var refreshKey: String { matchDisplay ? "match" : String(refresh) }

    init(scale: Double, refresh: Double, compositeSDR: Bool) {
        self.scale = scale
        self.refresh = refresh
        self.compositeSDR = compositeSDR
    }

    init?(plist: [String: Any]) {
        guard let scale = plist["scale"] as? Double, Self.scales.contains(scale),
              let refresh = plist["refresh"] as? Double, Self.rates.contains(refresh),
              let composite = plist["compositeSDR"] as? Bool else { return nil }
        self.init(scale: scale, refresh: refresh, compositeSDR: composite)
        if let match = plist["matchDisplay"] {
            guard let flag = match as? Bool else { return nil }
            matchDisplay = flag
        }
    }

    var plist: [String: Any] {
        var values: [String: Any] = ["scale": scale, "refresh": refresh, "compositeSDR": compositeSDR]
        if matchDisplay { values["matchDisplay"] = true }
        return values
    }

    enum Change { case preferenceOnly, updateMode, replaceSource }

    func change(from old: Self, hdrActive: Bool) -> Change {
        if scale != old.scale { return .replaceSource }
        if matchDisplay != old.matchDisplay || refresh != old.refresh || (!hdrActive && compositeSDR != old.compositeSDR) { return .updateMode }
        return .preferenceOnly
    }

    var allowsNative: Bool {
        !matchDisplay && NativeHiDPI.enabled(preferNative: true, scaleFactor: scale, refreshRate: refresh)
    }

    // Both descriptor limits and logical dimensions cross UInt32 API
    // boundaries. Check before multiplying Int dimensions or allocating.
    func canRepresent(_ size: PanelSize) -> Bool {
        guard Self.scales.contains(scale), Self.rates.contains(refresh) else { return false }
        return [size.width, size.height].allSatisfy {
            $0 > 0 && (Double($0) * scale / 2).rounded() <= Double(UInt32.max / 2)
        }
    }

    var fullResolution: Self {
        var result = self
        result.scale = 2
        return result
    }

    func mode(for target: DisplayTarget) -> DesktopMode {
        let width = Int((Double(target.panelSize.width) * scale / 2).rounded())
        let height = Int((Double(target.panelSize.height) * scale / 2).rounded())
        let rate = resolvedRate(for: target)
        return DesktopMode(width: width, height: height, pixelsWide: width * 2, pixelsHigh: height * 2, hz: rate)
    }

    func resolvedRate(for target: DisplayTarget) -> Double {
        // The virtual API takes one fixed frequency. Never drive it from
        // the mirrored source, a momentary VRR frame or the panel maximum.
        if matchDisplay { return target.snapshot.refresh ?? 60 }
        // Avoid beats between a 59.94 Hz panel and a 120 Hz virtual source.
        let panelHz = target.refreshRate > 0 ? target.refreshRate : 60
        let multiple = (refresh / panelHz).rounded()
        let snapped = multiple * panelHz
        return multiple >= 1 && abs(snapped - refresh) < 1 ? snapped : refresh
    }

    // A mirror can renegotiate the monitor mode. Only the live virtual
    // source is a current rate here. The panel snapshot predates activation.
    func refreshTitle(for target: DisplayTarget, active: Bool, sourceHz: Double?) -> String {
        let title = "Virtual Refresh Rate"
        if !active {
            return title + " · " + PanelCapabilities.formatHz(resolvedRate(for: target)) + " Hz on activation"
        }
        guard let sourceHz, sourceHz.isFinite, sourceHz > 0 else { return title }
        return title + " · " + PanelCapabilities.formatHz(sourceHz) + " Hz"
    }

    func trialRates(for target: DisplayTarget) -> String {
        let start = target.snapshot.refresh.map { PanelCapabilities.formatHz($0) + " Hz" } ?? "unknown"
        let rate = PanelCapabilities.formatHz(resolvedRate(for: target))
        return "Starting rate · \(start)\nRequested desktop · \(rate) Hz"
    }

    // Publish only the additional 60/75 Hz choices actually listed for
    // the physical desktop. Keep 120 Hz behind the existing GPU warning.
    func advertisedRates(for target: DisplayTarget) -> [Double] {
        let selected = resolvedRate(for: target)
        let choices = [60.0, 75.0]
        let listed = target.snapshot.directRates
        guard choices.contains(selected.rounded()),
              choices.allSatisfy({ hz in listed.contains { $0.rounded() == hz } }) else { return [selected] }
        return [selected] + choices.filter { $0 != selected.rounded() }
    }

    func alternate(for mode: DesktopMode?, target: DisplayTarget) -> Self? {
        guard let mode, !matches(mode, target: target) else { return nil }
        for hz in advertisedRates(for: target).dropFirst() {
            var candidate = self
            candidate.matchDisplay = false
            candidate.refresh = hz
            if candidate.matches(mode, target: target) { return candidate }
        }
        return nil
    }

    func matches(_ mode: DesktopMode?, target: DisplayTarget) -> Bool {
        guard let mode else { return false }
        let expected = self.mode(for: target)
        return mode.width == expected.width && mode.height == expected.height &&
            mode.pixelsWide == expected.pixelsWide && mode.pixelsHigh == expected.pixelsHigh &&
            abs(mode.hz - expected.hz) < 0.2
    }
}
