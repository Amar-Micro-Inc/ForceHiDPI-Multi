import CoreGraphics
import Foundation

/// A virtual desktop's settings follow the full physical selector, never the transient display ID.
struct DisplayTuning: Equatable, Codable {
    static let scales = [2.0, 2.25, 2.5, 3.0, 3.5, 4.0]
    static let rates = [60.0, 120.0]

    var scale: Double
    var refresh: Double
    var compositeSDR: Bool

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
    }

    var plist: [String: Any] {
        ["scale": scale, "refresh": refresh, "compositeSDR": compositeSDR]
    }

    enum Change { case preferenceOnly, updateMode, replaceSource }

    func change(from old: Self, hdrActive: Bool) -> Change {
        if scale != old.scale { return .replaceSource }
        if refresh != old.refresh || (!hdrActive && compositeSDR != old.compositeSDR) { return .updateMode }
        return .preferenceOnly
    }

    var allowsNative: Bool {
        NativeHiDPI.enabled(preferNative: true, scaleFactor: scale, refreshRate: refresh)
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
        // Avoid beats between a 59.94 Hz panel and a 120 Hz virtual source.
        let panelHz = target.refreshRate > 0 ? target.refreshRate : 60
        let multiple = (refresh / panelHz).rounded()
        let snapped = multiple * panelHz
        let rate = multiple >= 1 && abs(snapped - refresh) < 1 ? snapped : refresh
        return DesktopMode(width: width, height: height, pixelsWide: width * 2, pixelsHigh: height * 2, hz: rate)
    }

    func matches(_ mode: DesktopMode?, target: DisplayTarget) -> Bool {
        guard let mode else { return false }
        let expected = self.mode(for: target)
        return mode.width == expected.width && mode.height == expected.height &&
            mode.pixelsWide == expected.pixelsWide && mode.pixelsHigh == expected.pixelsHigh &&
            abs(mode.hz - expected.hz) < 0.2
    }
}
