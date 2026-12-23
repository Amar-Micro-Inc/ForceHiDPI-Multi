import CoreGraphics
import Foundation
import IOKit

/// The active ICC can describe the HDR transport gamut. Its matrix columns
/// are also adapted to the profile connection space. Neither is a reliable
/// source of the panel's native xy coordinates for a new virtual display.
struct PanelPrimaries: Equatable {
    let red: CGPoint
    let green: CGPoint
    let blue: CGPoint
    let white: CGPoint

    static func read(for target: DisplayTarget) -> Self? {
        match(target.selector, records: PanelAttributes.records())
    }

    static func match(_ selector: DisplaySelector, records: [[String: Any]]) -> Self? {
        guard let record = PanelAttributes.match(selector, records: records),
              let rgb = record["Chromaticity"] as? [String: Any] else { return nil }

        func point(_ value: Any?) -> CGPoint? {
            guard let fields = value as? [String: Any],
                  let x = fields["X"] as? Int, let y = fields["Y"] as? Int,
                  (1..<65536).contains(x), (1..<65536).contains(y),
                  x + y <= 65536 else { return nil }
            return CGPoint(x: CGFloat(x) / 65536, y: CGFloat(y) / 65536)
        }
        guard let red = point(rgb["Red"]), let green = point(rgb["Green"]),
              let blue = point(rgb["Blue"]), let white = point(record["DefaultWhitePoint"])
        else { return nil }
        // Require a non-degenerate RGB triangle containing the white point.
        func side(_ a: CGPoint, _ b: CGPoint) -> CGFloat {
            (b.x - a.x) * (white.y - a.y) - (b.y - a.y) * (white.x - a.x)
        }
        guard side(red, green) > 0, side(green, blue) > 0, side(blue, red) > 0 else { return nil }
        return Self(red: red, green: green, blue: blue, white: white)
    }
}

// Quartz cannot reliably identify physical geometry or chromaticity while
// mirroring. These optional framebuffer properties may be absent or ambiguous.
// In that case discard the record and use public mode information where safe.
enum PanelAttributes {
    static func records(includeTimings: Bool = false) -> [[String: Any]] {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOMobileFramebufferShim"),
                                           &iterator) == KERN_SUCCESS else { return [] }
        defer { IOObjectRelease(iterator) }
        var records = [[String: Any]]()
        while case let entry = IOIteratorNext(iterator), entry != 0 {
            defer { IOObjectRelease(entry) }
            if var attributes = IORegistryEntryCreateCFProperty(entry, "DisplayAttributes" as CFString,
                                                               kCFAllocatorDefault, 0)?.takeRetainedValue()
                as? [String: Any] {
                // Quartz can list synthetic mirror modes. Only diagnostics need
                // these optional driver timings, never routine hot-plug discovery.
                if includeTimings {
                    attributes["TimingElements"] = IORegistryEntryCreateCFProperty(
                        entry, "TimingElements" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
                }
                records.append(attributes)
            }
        }
        return records
    }

    static func match(_ selector: DisplaySelector, records: [[String: Any]]) -> [String: Any]? {
        let matches = records.filter { record in
            guard let product = record["ProductAttributes"] as? [String: Any],
                  product["LegacyManufacturerID"] as? UInt32 == selector.vendorID,
                  product["ProductID"] as? UInt32 == selector.productID else { return false }
            if case let .serial(number) = selector.unit {
                return product["SerialNumber"] as? UInt32 == number
            }
            return true
        }
        return matches.count == 1 ? matches.first : nil
    }
}
