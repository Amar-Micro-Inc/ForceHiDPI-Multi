import CoreGraphics
import Foundation

/// What the user last saw with each combination of connected monitors.
/// A shared monitor can leave and return, so every combination keeps its own
/// arrangement. HDR belongs to one identifiable panel, whatever else is connected.
struct DisplayMemory: Codable, Equatable {
    struct Screen: Codable, Equatable {
        let key: String
        let x: Int
        let y: Int
        let width: Int
        let height: Int

        init(key: String, frame: CGRect) {
            self.key = key
            x = Int(frame.minX)
            y = Int(frame.minY)
            width = Int(frame.width)
            height = Int(frame.height)
        }

        var origin: CGPoint { CGPoint(x: x, y: y) }
    }

    static let limit = 32

    private(set) var layouts: [String: [Screen]] = [:]
    private var recent: [String] = []
    private(set) var hdr: [String: Bool] = [:]

    // One desktop has nothing to arrange. Two desktops sharing a key cannot
    // be told apart, so never guess which saved position belongs to which.
    static func group(_ screens: [Screen]) -> String? {
        let keys = screens.map(\.key).sorted()
        guard keys.count > 1, Set(keys).count == keys.count else { return nil }
        return keys.joined(separator: "|")
    }

    mutating func remember(_ screens: [Screen]) {
        guard let group = Self.group(screens) else { return }
        let sorted = screens.sorted { $0.key < $1.key }
        guard layouts[group] != sorted else { return }
        layouts[group] = sorted
        recent.removeAll { $0 == group }
        recent.append(group)
        for old in recent.dropLast(Self.limit) { layouts[old] = nil }
        recent = recent.suffix(Self.limit)
    }

    mutating func forget(_ screens: [Screen]) {
        guard let group = Self.group(screens) else { return }
        layouts[group] = nil
        recent.removeAll { $0 == group }
    }

    /// Saved origins for exactly these desktops at their saved sizes.
    /// Nil when nothing is saved or nothing needs to move.
    func origins(for live: [Screen]) -> [String: CGPoint]? {
        guard let group = Self.group(live), let saved = layouts[group] else { return nil }
        let sorted = live.sorted { $0.key < $1.key }
        guard saved != sorted, zip(saved, sorted).allSatisfy({ old, now in
            old.width == now.width && old.height == now.height
        }) else { return nil }
        return Dictionary(uniqueKeysWithValues: saved.map { ($0.key, $0.origin) })
    }

    mutating func rememberHDR(_ enabled: Bool, for panel: DisplaySelector) {
        guard panel.unit != nil else { return }
        hdr[panel.description] = enabled
    }

    func savedHDR(for panels: Set<DisplaySelector>) -> [DisplaySelector: Bool] {
        var result: [DisplaySelector: Bool] = [:]
        for panel in panels { result[panel] = hdr[panel.description] }
        return result
    }
}

extension Preferences {
    // Local to this Mac and outside the migrated settings, like other observed display data.
    private static let memoryKey = "displayMemory"

    func displayMemory() -> DisplayMemory {
        let key = Self.memoryKey
        guard let data = readDomain(domain, kCFPreferencesCurrentHost, [key])[key] as? Data,
              let memory = try? PropertyListDecoder().decode(DisplayMemory.self, from: data) else { return DisplayMemory() }
        return memory
    }

    func saveDisplayMemory(_ memory: DisplayMemory) -> Bool {
        guard let data = try? PropertyListEncoder().encode(memory) else { return false }
        return writeDomain(domain, kCFPreferencesCurrentHost, [Self.memoryKey: data]) && displayMemory() == memory
    }
}
