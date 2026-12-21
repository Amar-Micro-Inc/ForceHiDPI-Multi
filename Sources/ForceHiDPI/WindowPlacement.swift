import AppKit
import ApplicationServices
import OSLog

/// Snapshot window geometry from WindowServer without Accessibility access.
/// Resolve live Accessibility elements only when ready to move windows.
struct WindowPlacement {
    struct Desktop: Equatable {
        let id: CGDirectDisplayID
        let physicalKey: String
        let frame: CGRect
        let visibleFrame: CGRect
    }

    /// A cleared mirror list is not evidence that WindowServer has finished
    /// removing virtual screens. Wait for consistent physical geometry, then
    /// check the result again on a later tick, even if no move was needed.
    struct PhysicalRestore {
        let retired: Set<CGDirectDisplayID>
        let expected: Set<String>
        private var previous: [Desktop] = []
        private var samples = 0
        private var checked = false

        init(retired: Set<CGDirectDisplayID>, expected: Set<String>) {
            self.retired = retired
            self.expected = expected
        }

        mutating func poll(desktops: [Desktop], apply: () -> Bool) -> Bool {
            let ready = !desktops.isEmpty && retired.isDisjoint(with: desktops.map(\.id))
                && expected.isSubset(of: desktops.map(\.physicalKey))
            let layout = ready ? desktops.sorted { $0.id < $1.id } : []
            if layout != previous {
                previous = layout
                samples = 0
                checked = false
            }
            guard ready else { return false }
            samples += 1
            guard samples >= 3 else { return false }
            samples = 1
            let alreadyPlaced = apply()
            defer { checked = true }
            return checked && alreadyPlaced
        }
    }

    struct WindowID: Codable, Hashable {
        let pid: pid_t
        let appLaunchDate: Date
        let windowID: CGWindowID
    }

    struct Position: Codable {
        let physicalKey: String
        let offset: CGPoint
        let size: CGSize
        // Relative to the physical desktop's top left. Older snapshots omit this.
        let usable: CGRect?

        func restoredOrigin(on screen: CGRect, visible: CGRect, currentSize: CGSize) -> CGPoint {
            // Preserve the top-left point as a fraction of the usable desktop.
            // Subtracting window size before scaling magnifies small shifts for
            // nearly full-screen windows. Use the live size only to keep them in bounds.
            let destination = visible.offsetBy(dx: -screen.minX, dy: -screen.minY)
            let source = usable ?? destination  // Older snapshots stored only offsets.

            func distance(_ value: CGFloat, from old: CGFloat, to new: CGFloat, size: CGFloat) -> CGFloat {
                let scaled = old > 0 && old != new ? (value * new / old).rounded() : value
                return min(max(0, scaled), max(0, new - size))
            }

            let x = distance(offset.x - source.minX, from: source.width, to: visible.width, size: currentSize.width)
            let y = distance(offset.y - source.minY, from: source.height, to: visible.height, size: currentSize.height)
            return CGPoint(x: visible.minX + x, y: visible.minY + y)
        }

        func landed(_ frame: CGRect, on desktop: Desktop) -> Bool {
            guard physicalKey == desktop.physicalKey else { return false }
            let goal = restoredOrigin(on: desktop.frame, visible: desktop.visibleFrame, currentSize: frame.size)
            return abs(frame.minX - goal.x) <= 0.5 && abs(frame.minY - goal.y) <= 0.5
        }

        func matches(_ other: Position) -> Bool {
            physicalKey == other.physicalKey &&
                abs(offset.x - other.offset.x) <= 2 && abs(offset.y - other.offset.y) <= 2 &&
                abs(size.width - other.size.width) <= 2 && abs(size.height - other.size.height) <= 2
        }
    }

    struct SavedWindow: Codable {
        let id: WindowID
        let position: Position
        let afterQuit: Position
    }

    // Older builds saved an unversioned array using free-space weighting.
    // A window clamped against an edge can match its quit position even when
    // that old HiDPI position is wrong. Start from live geometry in that case.
    struct SavedLayout: Codable {
        enum Method: String, Codable { case proportionalTopLeft }
        let method: Method
        let windows: [WindowID: SavedWindow]

        init(windows: [SavedWindow]) {
            method = .proportionalTopLeft
            self.windows = Dictionary(windows.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        }

        func activationPosition(for id: WindowID, live: Position) -> Position {
            guard let entry = windows[id], entry.id == id,
                  entry.position.physicalKey == live.physicalKey,
                  entry.afterQuit.usable == live.usable,
                  live.matches(entry.afterQuit) else { return live }
            return entry.position
        }
    }

    private struct Window {
        let id: WindowID
        let position: Position
    }

    private static let logger = Logger(subsystem: "com.amar.forcehidpi-multi", category: "WindowPlacement")

    static func report(_ message: String) {
        print(message)
        logger.notice("\(message, privacy: .public)")
    }

    private static let snapshotURL = URL.applicationSupportDirectory
        .appendingPathComponent("ForceHiDPI-Multi/Window Positions.plist")

    private typealias GetWindowID = @convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> AXError

    // Public AX has no WindowServer ID. Match AX elements to WindowServer's geometry without guessing by title
    // or enumeration order. Skip windows whose identity cannot be confirmed.
    private static let getWindowID: GetWindowID? = {
        guard let framework = dlopen("/System/Library/Frameworks/ApplicationServices.framework/Frameworks/HIServices.framework/HIServices", RTLD_NOW),
              let symbol = dlsym(framework, "_AXUIElementGetWindow") else { return nil }
        return unsafeBitCast(symbol, to: GetWindowID.self)
    }()

    private let windows: [Window]

    static var isAllowed: Bool { AXIsProcessTrusted() }

    static func clearSavedLayout() {
        try? FileManager.default.removeItem(at: snapshotURL)
    }

    static func requestAccess() {
        let promptKey = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        _ = AXIsProcessTrustedWithOptions([promptKey: true] as CFDictionary)
    }

    static func capture(physicalIDsByVirtualID: [CGDirectDisplayID: CGDirectDisplayID],
                        reportCapture: Bool = true, onlyOn panel: CGDirectDisplayID? = nil) -> Self? {
        let desktops = currentDesktops(physicalIDsByVirtualID: physicalIDsByVirtualID)
        guard !desktops.isEmpty, Set(physicalIDsByVirtualID.keys).isSubset(of: Set(desktops.map(\.id)))
        else { return nil }
        let visibleWindows = windowFrames(options: [.optionOnScreenOnly, .excludeDesktopElements])
        let apps = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }
        let launchDates = Dictionary(apps.compactMap { app in
            app.launchDate.map { (app.processIdentifier, $0) }
        }, uniquingKeysWith: { first, _ in first })
        let requestedKey = panel.map { physicalKey(for: $0) }
        let positions = visibleWindows.compactMap { number, frame -> Window? in
            guard let date = launchDates[frame.pid], let position = position(of: frame.bounds, on: desktops)
            else { return nil }
            if let requestedKey, position.physicalKey != requestedKey { return nil }
            return Window(id: WindowID(pid: frame.pid, appLaunchDate: date, windowID: number), position: position)
        }
        if reportCapture && !positions.isEmpty {
            report("Captured positions for \(positions.count) visible window(s)")
        }
        return positions.isEmpty ? nil : Self(windows: positions)
    }

    /// During a permission prompt, leave any window the user has since moved alone.
    func keepingWindowsUnmoved(since baseline: Self,
                              physicalIDsByVirtualID: [CGDirectDisplayID: CGDirectDisplayID]) -> Self {
        let current = Self.capture(physicalIDsByVirtualID: physicalIDsByVirtualID, reportCapture: false)
        let currentPositions = Dictionary(uniqueKeysWithValues: (current?.windows ?? []).map { ($0.id, $0.position) })
        let previousPositions = Dictionary(uniqueKeysWithValues: baseline.windows.map { ($0.id, $0.position) })
        return Self(windows: windows.filter { window in
            guard let previous = previousPositions[window.id], let now = currentPositions[window.id] else { return false }
            return now.matches(previous)
        })
    }

    func saveForRelaunch() {
        let desktops = Self.currentDesktops(physicalIDsByVirtualID: [:])
        let frames = Self.windowFrames(options: [.optionOnScreenOnly, .excludeDesktopElements])
        let saved = windows.compactMap { window -> SavedWindow? in
            guard let frame = frames[window.id.windowID], frame.pid == window.id.pid,
                  let desktop = desktops.first(where: { $0.physicalKey == window.position.physicalKey }),
                  window.position.landed(frame.bounds, on: desktop),
                  let baseline = Self.position(of: frame.bounds, on: desktops),
                  baseline.physicalKey == desktop.physicalKey else { return nil }
            return SavedWindow(id: window.id, position: window.position, afterQuit: baseline)
        }
        guard !saved.isEmpty else {
            Self.clearSavedLayout()
            return
        }
        do {
            try FileManager.default.createDirectory(at: Self.snapshotURL.deletingLastPathComponent(),
                                                     withIntermediateDirectories: true)
            let layout = SavedLayout(windows: saved)
            try PropertyListEncoder().encode(layout).write(to: Self.snapshotURL, options: .atomic)
            Self.report("Saved positions for \(saved.count) window(s) for the next launch")
        } catch {
            print("warning: could not save window positions: \(error.localizedDescription)")
        }
    }

    /// Never replay windows that were not captured now.
    func applyingQuitLayout() -> Self {
        guard let data = try? Data(contentsOf: Self.snapshotURL),
              let layout = try? PropertyListDecoder().decode(SavedLayout.self, from: data) else { return self }
        return Self(windows: windows.map { window in
            Window(id: window.id, position: layout.activationPosition(for: window.id, live: window.position))
        })
    }

    func pollAfterDeactivation(_ state: inout PhysicalRestore) -> Bool {
        let desktops = Self.currentDesktops(physicalIDsByVirtualID: [:])
        return state.poll(desktops: desktops) {
            restore(on: desktops, verify: true)
        }
    }

    func restore(physicalIDsByVirtualID: [CGDirectDisplayID: CGDirectDisplayID]) -> Bool {
        guard Self.isAllowed else { return false }
        let desktops = Self.currentDesktops(physicalIDsByVirtualID: physicalIDsByVirtualID)
        guard !desktops.isEmpty, Set(physicalIDsByVirtualID.keys).isSubset(of: Set(desktops.map(\.id)))
        else { return false }
        return restore(on: desktops, verify: false)
    }

    private func restore(on desktops: [Desktop], verify: Bool) -> Bool {
        let frames = Self.windowFrames(options: [.excludeDesktopElements])
        // Most windows already match. Check geometry before asking other
        // processes for AX elements, especially during the verification pass.
        let pending = windows.compactMap { window -> (WindowID, CGPoint)? in
            guard let desktop = desktops.first(where: { $0.physicalKey == window.position.physicalKey }),
                  let frame = frames[window.id.windowID], frame.pid == window.id.pid,
                  !window.position.landed(frame.bounds, on: desktop) else { return nil }
            return (window.id, window.position.restoredOrigin(on: desktop.frame, visible: desktop.visibleFrame,
                                                              currentSize: frame.bounds.size))
        }
        guard !pending.isEmpty else { return true }
        let ids = Set(pending.map { $0.0 })
        let pids = Set(ids.map(\.pid))
        var elements: [WindowID: AXUIElement] = [:]
        for app in NSWorkspace.shared.runningApplications where pids.contains(app.processIdentifier) {
            for element in Self.windows(of: app) {
                if let id = Self.id(of: element, in: app), ids.contains(id) {
                    elements[id] = element
                }
            }
        }

        var moved = 0
        var needsReadback = false
        for (id, goal) in pending {
            guard let element = elements[id] else {
                needsReadback = true
                continue
            }
            guard Self.canMove(element) else { continue }
            needsReadback = true
            var position = goal
            guard let value = AXValueCreate(.cgPoint, &position) else { continue }
            if AXUIElementSetAttributeValue(element, kAXPositionAttribute as CFString, value) == .success {
                moved += 1
            }
        }
        if moved > 0 { Self.report("Restored positions for \(moved) window(s)") }
        return !verify || !needsReadback
    }

    private static func position(of frame: CGRect, on desktops: [Desktop]) -> Position? {
        let centre = CGPoint(x: frame.midX, y: frame.midY)
        let desktop = desktops.first { $0.frame.contains(centre) } ?? desktops.max {
            overlap(frame, $0.frame) < overlap(frame, $1.frame)
        }
        guard let desktop, overlap(frame, desktop.frame) > 0 else { return nil }
        return Position(
            physicalKey: desktop.physicalKey,
            offset: CGPoint(x: frame.minX - desktop.frame.minX, y: frame.minY - desktop.frame.minY),
            size: frame.size,
            usable: desktop.visibleFrame.offsetBy(dx: -desktop.frame.minX, dy: -desktop.frame.minY)
        )
    }

    private static func windowFrames(options: CGWindowListOption) -> [CGWindowID: (pid: pid_t, bounds: CGRect)] {
        let windows = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] ?? []
        var result: [CGWindowID: (pid: pid_t, bounds: CGRect)] = [:]
        for window in windows {
            guard window[kCGWindowLayer as String] as? Int == 0,
                  let id = (window[kCGWindowNumber as String] as? NSNumber)?.uint32Value,
                  let pid = (window[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
                  let rawBounds = window[kCGWindowBounds as String] as? [String: Any],
                  let bounds = CGRect(dictionaryRepresentation: rawBounds as CFDictionary),
                  bounds.width > 0, bounds.height > 0 else { continue }
            result[id] = (pid, bounds)
        }
        return result
    }

    private static func currentDesktops(physicalIDsByVirtualID: [CGDirectDisplayID: CGDirectDisplayID]) -> [Desktop] {
        NSScreen.screens.compactMap { screen in
            guard let id = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
            else { return nil }
            let frame = CGDisplayBounds(id)
            let usable = screen.visibleFrame
            // AX and Quartz use a top-left origin. AppKit uses bottom-left.
            let visible = CGRect(x: frame.minX + usable.minX - screen.frame.minX,
                                 y: frame.minY + screen.frame.maxY - usable.maxY,
                                 width: usable.width, height: usable.height)
            let physicalID = physicalIDsByVirtualID[id] ?? id
            return Desktop(id: id, physicalKey: physicalKey(for: physicalID), frame: frame, visibleFrame: visible)
        }
    }

    static func physicalKey(for id: CGDirectDisplayID) -> String {
        let serial = CGDisplaySerialNumber(id)
        if serial != 0 {
            return "serial:\(CGDisplayVendorNumber(id)):\(CGDisplayModelNumber(id)):\(serial)"
        }
        let uuid = CGDisplayCreateUUIDFromDisplayID(id)?.takeRetainedValue()
        return uuid.flatMap { CFUUIDCreateString(nil, $0) }.map { $0 as String } ?? "session:\(id)"
    }

    private static func windows(of app: NSRunningApplication) -> [AXUIElement] {
        let application = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(application, 0.15)
        let windows = attribute(application, kAXWindowsAttribute) as? [AXUIElement] ?? []
        // AX timeouts are per element. Limit window reads and moves as well.
        for window in windows { AXUIElementSetMessagingTimeout(window, 0.15) }
        return windows
    }

    private static func id(of window: AXUIElement, in app: NSRunningApplication) -> WindowID? {
        var windowID: CGWindowID = 0
        guard let launchDate = app.launchDate,
              getWindowID?(window, &windowID) == .success, windowID != 0 else { return nil }
        return WindowID(pid: app.processIdentifier, appLaunchDate: launchDate, windowID: windowID)
    }

    private static func overlap(_ lhs: CGRect, _ rhs: CGRect) -> CGFloat {
        let intersection = lhs.intersection(rhs)
        return intersection.isNull ? 0 : intersection.width * intersection.height
    }

    private static func canMove(_ window: AXUIElement) -> Bool {
        var settable: DarwinBoolean = false
        return AXUIElementIsAttributeSettable(window, kAXPositionAttribute as CFString, &settable) == .success
            && settable.boolValue
            && attribute(window, kAXMinimizedAttribute) as? Bool != true
            && attribute(window, "AXFullScreen") as? Bool != true
    }

    private static func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
        return value
    }
}
