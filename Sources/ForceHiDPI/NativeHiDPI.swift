import CoreGraphics
import Foundation

/// Physical pixel dimensions, independent of the current desktop and its backing store.
struct PanelSize: Hashable {
    let width: Int
    let height: Int

    static let uhd4K = PanelSize(width: 3840, height: 2160)

    var logicalSize: CGSize { CGSize(width: width, height: height) }

    func millimeters(reported: CGSize) -> CGSize {
        if reported.width > 0 && reported.height > 0 { return reported }
        // Keep the legacy approximate 32-inch width when physical size is
        // unavailable. Truncating to whole mm preserves the 4K descriptor.
        let assumedWidth: CGFloat = 698
        return CGSize(width: assumedWidth, height: (assumedWidth * CGFloat(height) / CGFloat(width)).rounded(.down))
    }
}

/// Logical dimensions alone cannot distinguish a 1× desktop from HiDPI.
struct DesktopMode: Equatable {
    let width: Int
    let height: Int
    let pixelsWide: Int
    let pixelsHigh: Int
    let hz: Double

    static func current(_ id: CGDirectDisplayID) -> Self? {
        CGDisplayCopyDisplayMode(id).map(Self.from)
    }

    static func from(_ mode: CGDisplayMode) -> Self {
        return Self(width: mode.width, height: mode.height, pixelsWide: mode.pixelWidth,
                    pixelsHigh: mode.pixelHeight, hz: mode.refreshRate)
    }

    var size: CGSize { CGSize(width: width, height: height) }

    // Dropping backing density alone leaves the logical workspace intact.
    func isStandard(for panel: PanelSize) -> Bool {
        matches(panel, density: 1)
    }

    func isHiDPI(for panel: PanelSize) -> Bool {
        matches(panel, density: 2)
    }

    private func matches(_ panel: PanelSize, density: Int) -> Bool {
        width == panel.width && height == panel.height &&
            pixelsWide == width * density && pixelsHigh == height * density && abs(hz - 60) < 0.1
    }
}

enum NativeHiDPI {
    // Include non-4K, built-in and unselected displays. They can share resources
    // even when they are not candidates for a native desktop.
    struct Inventory {
        let online: Set<CGDirectDisplayID>
        let active: Set<CGDirectDisplayID>
        let direct: Set<CGDirectDisplayID>

        // A retiring virtual source can outlive its MirrorPair and overlap
        // the next activation. Its disappearance doesn't free a physical
        // connection. Keep the complete inventory for mode safety checks.
        func otherDisplays(excluding targets: [CGDirectDisplayID],
                           vendor: (CGDirectDisplayID) -> UInt32 = CGDisplayVendorNumber) -> Set<CGDirectDisplayID> {
            online.subtracting(targets).filter { vendor($0) != VirtualDisplayIdentity.vendorID }
        }

        static func current(for targets: [DisplayTarget] = []) -> Self? {
            var count: UInt32 = 0
            guard CGGetOnlineDisplayList(0, nil, &count) == .success, count > 0 else { return nil }
            var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
            guard CGGetOnlineDisplayList(count, &ids, &count) == .success else { return nil }
            let online = Set(ids.prefix(Int(count)))
            return Self(online: online, active: online.filter { CGDisplayIsActive($0) != 0 },
                        direct: online.filter { id in
                            // Preserve the milestone’s protection for unselected
                            // 4K desktops without enumerating candidates again.
                            let size = targets.first { $0.displayID == id }?.panelSize ?? .uhd4K
                            return NativeHiDPI.isDirect(id, panel: size)
                        })
        }

        func releasing(_ id: CGDirectDisplayID) -> Self {
            Self(online: online, active: active, direct: direct.subtracting([id]))
        }

        func preserves(_ before: Self) -> Bool {
            online == before.online && active.isSuperset(of: before.active) &&
                direct.isSuperset(of: before.direct)
        }
    }

    // A successful allocation can change the modes offered on every panel.
    // Retry a rejected request only after deliberately releasing a mode.
    enum Attempt { case unavailable, rejected, promoted, abort }

    static func promote(selected: [CGDirectDisplayID], main: CGDirectDisplayID,
                        initial: Inventory, virtualOnly: [CGDirectDisplayID] = [],
                        exchange: (CGDirectDisplayID, CGDirectDisplayID) -> Attempt = { _, _ in .unavailable },
                        attempt: (CGDirectDisplayID) -> Attempt) -> Bool {
        let eligible = selected.filter { initial.active.contains($0) && !initial.direct.contains($0) }
        var pending = eligible.filter { $0 == main } + eligible.filter { $0 != main }
        let direct = virtualOnly.reversed().filter { initial.direct.contains($0) && !selected.contains($0) }
        var donors = direct.filter { $0 != main } + direct.filter { $0 == main }
        while !pending.isEmpty {
            var changed = false
            for id in pending {
                var result = attempt(id)
                // Keep every checked native desktop. If needed, transfer capacity
                // from one unchecked selected panel, restoring it on failure.
                if result == .unavailable || result == .rejected {
                    for donor in donors {
                        let moved = exchange(id, donor)
                        if moved == .abort { return false }
                        if moved == .promoted {
                            donors.removeAll { $0 == donor }
                            result = .promoted
                            break
                        }
                    }
                }
                switch result {
                case .abort: return false
                case .unavailable: continue
                case .rejected: pending.removeAll { $0 == id }
                case .promoted:
                    pending.removeAll { $0 == id }
                    changed = true
                }
                if changed { break }
            }
            if !changed { break }
        }
        return true
    }

    static func enabled(preferNative: Bool, scaleFactor: Double, refreshRate: Double) -> Bool {
        preferNative && scaleFactor == 2 && refreshRate == 60
    }

    static func isDirect(_ target: DisplayTarget) -> Bool {
        isDirect(target.displayID, panel: target.panelSize)
    }

    private static func isDirect(_ id: CGDirectDisplayID, panel: PanelSize) -> Bool {
        CGDisplayIsActive(id) != 0 && CGDisplayIsInMirrorSet(id) == 0 &&
            DesktopMode.current(id)?.isHiDPI(for: panel) == true
    }

    // Only fall back to SkyLight when public Quartz omits the requested HiDPI mode.
    // On a missing symbol or unknown layout the panel stays a virtual candidate.
    // The private description layout was measured on macOS 27.2.1.
    // Require a matching live record before trusting any other mode index.
    private typealias Count = @convention(c) (UInt32, UnsafeMutablePointer<Int32>) -> Int32
    private typealias Describe = @convention(c) (UInt32, Int32, UnsafeMutableRawPointer, Int32) -> Int32
    private typealias Configure = @convention(c) (CGDisplayConfigRef?, UInt32, Int32) -> Int32

    static func decode(_ words: [UInt32], index: Int32) -> DesktopMode? {
        guard words.count == 54, Int32(exactly: words[0]) == index else { return nil }
        return DesktopMode(width: Int(words[2]), height: Int(words[3]), pixelsWide: Int(words[50]),
                           pixelsHigh: Int(words[51]), hz: Double(words[47]) / 65536)
    }

    static func matchesLiveRecord(_ record: DesktopMode, _ live: DesktopMode) -> Bool {
        record.width == live.width && record.height == live.height &&
            record.pixelsWide == live.pixelsWide && record.pixelsHigh == live.pixelsHigh &&
            abs(record.hz - live.hz) < 0.1
    }

    private static func privateIndex(_ target: DisplayTarget) -> Int32? {
        let id = target.displayID
        guard let count: Count = slFunc("CGSGetNumberOfDisplayModes"),
              let describe: Describe = slFunc("CGSGetDisplayModeDescriptionOfLength"),
              let current = CGDisplayCopyDisplayMode(id) else { return nil }
        let live = DesktopMode.from(current)
        var total: Int32 = 0
        guard count(id, &total) == 0, (1...4096).contains(total) else { return nil }
        func read(_ index: Int32) -> DesktopMode? {
            var words = [UInt32](repeating: 0, count: 54)
            let result = words.withUnsafeMutableBytes { buffer in
                describe(id, index, buffer.baseAddress!, Int32(buffer.count))
            }
            guard result == 0 else { return nil }
            return decode(words, index: index)
        }
        let active = current.ioDisplayModeID
        guard (0..<total).contains(active), let record = read(active),
              matchesLiveRecord(record, live) else { return nil }
        return (0..<total).first { read($0)?.isHiDPI(for: target.panelSize) == true }
    }

    /// The returned closure is used immediately, before changing another display.
    static func request(_ target: DisplayTarget) -> ((CGDisplayConfigRef?) -> Bool)? {
        let id = target.displayID
        let options = [kCGDisplayShowDuplicateLowResolutionModes: true] as CFDictionary
        let modes = CGDisplayCopyAllDisplayModes(id, options) as? [CGDisplayMode]
        if let mode = modes?.first(where: { DesktopMode.from($0).isHiDPI(for: target.panelSize) }) {
            return { CGConfigureDisplayWithDisplayMode($0, id, mode, nil) == .success }
        }
        guard !target.requiresTrial, let configure: Configure = slFunc("CGSConfigureDisplayMode"),
              let index = privateIndex(target) else { return nil }
        return { configure($0, id, index) == 0 }
    }

    // A growing desktop to the left or above the main display must grow
    // outward, otherwise it overlaps the main display.
    static func origin(for frame: CGRect, size: CGSize) -> CGPoint {
        CGPoint(x: frame.maxX <= 0 ? frame.maxX - size.width : frame.minX,
                y: frame.maxY <= 0 ? frame.maxY - size.height : frame.minY)
    }
}

/// Limit automatic mode repairs to one per unchanged group. A new connection
/// or explicit Activate allows another attempt, never a notification loop.
struct ResolutionRepair {
    private var lastGroup: Set<CGDirectDisplayID>?

    mutating func claim(for ids: [CGDirectDisplayID]) -> Bool {
        let group = Set(ids)
        guard !group.isEmpty, group != lastGroup else { return false }
        lastGroup = group
        return true
    }
}
